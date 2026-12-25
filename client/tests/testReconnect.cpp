#include <QSharedPointer>
#include <QTest>

#include <functional>
#include <utility>

#include "vpnConnection.h"

using namespace amnezia;

// Automatic reconnect after a network change or wake-up (VpnConnection::reconnectToVpn), with a fake protocol.
class FakeProtocol : public VpnProtocol
{
public:
    FakeProtocol() : VpnProtocol(QJsonObject()) { }

    ErrorCode start() override
    {
        ++starts;
        setConnectionState(Vpn::ConnectionState::Connecting);
        runOnce(duringStart);
        if (!answers) {
            emit trafficBlockedChanged(blocks);
        }
        setConnectionState(answers ? Vpn::ConnectionState::Connected : Vpn::ConnectionState::Error);
        return ErrorCode::NoError;
    }

    void stop() override
    {
        ++stops;
        isStopping = true;
        // OpenVPN and IKEv2 report both states, WireGuard and XRay only the last one.
        if (reportsDisconnecting) {
            setConnectionState(Vpn::ConnectionState::Disconnecting);
        }
        runOnce(duringStop);
        setConnectionState(Vpn::ConnectionState::Disconnected);
        isStopping = false;
    }

    bool answers = true;
    bool blocks = true; // the kill switch is on
    bool reportsDisconnecting = false;
    bool isStopping = false;
    int starts = 0;
    int stops = 0;
    // What the user does while the real protocol waits for the service, which runs the event loop.
    std::function<void()> duringStart;
    std::function<void()> duringStop;

private:
    static void runOnce(std::function<void()> &callback)
    {
        if (const auto action = std::exchange(callback, nullptr)) {
            action();
        }
    }
};

class FakeConnection : public VpnConnection
{
public:
    FakeConnection() : VpnConnection(nullptr, nullptr) { }
    using VpnConnection::onServerChange;

    void use(const QSharedPointer<FakeProtocol> &protocol)
    {
        m_vpnProtocol = protocol;
        connect(protocol.data(), &VpnProtocol::connectionStateChanged, this, &VpnConnection::setConnectionState);
        connect(protocol.data(), &VpnProtocol::trafficBlockedChanged, this, &FakeConnection::setTrafficBlocked);
    }
};

class TestReconnect : public QObject
{
    Q_OBJECT

private:
    QSharedPointer<FakeProtocol> m_protocol;
    QScopedPointer<FakeConnection> m_connection;

private slots:
    void init()
    {
        m_protocol = QSharedPointer<FakeProtocol>::create();
        m_connection.reset(new FakeConnection);
        m_connection->use(m_protocol);
        m_protocol->start();
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Connected);
    }

    void startsAgainAfterTheStop_data()
    {
        QTest::addColumn<bool>("reportsDisconnecting");
        QTest::newRow("stop reports only the end") << false;
        QTest::newRow("stop reports both states") << true;
    }

    void startsAgainAfterTheStop()
    {
        QFETCH(bool, reportsDisconnecting);
        m_protocol->reportsDisconnecting = reportsDisconnecting;

        m_connection->reconnectToVpn();

        QCOMPARE(m_protocol->stops, 1);
        QCOMPARE(m_protocol->starts, 2);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Connected);
    }

    // The user has seen the error, so nothing may start behind it.
    void failureDuringTheStop()
    {
        m_protocol->duringStop = [&] { m_protocol->setConnectionState(Vpn::ConnectionState::Error); };

        m_connection->reconnectToVpn();

        QCOMPARE(m_protocol->starts, 1);
    }

    void aLostReconnectIsTriedAgain_data()
    {
        QTest::addColumn<bool>("messageShown");
        QTest::newRow("at once") << false;
        QTest::newRow("after the user interface showed the message") << true;
    }

    void aLostReconnectIsTriedAgain()
    {
        QFETCH(bool, messageShown);
        m_protocol->answers = false;
        m_connection->reconnectToVpn();
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Error);
        if (messageShown) {
            m_connection->setConnectionState(Vpn::ConnectionState::Disconnected);
        }

        m_connection->reconnectToVpn(); // the next network change, still without an answer
        QCOMPARE(m_protocol->starts, 3);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Error);

        m_protocol->answers = true;
        m_connection->reconnectToVpn();
        QCOMPARE(m_protocol->starts, 4);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Connected);
    }

    // With an open internet the user has seen the message and goes on without the VPN.
    void noRetryWithoutABlock()
    {
        m_protocol->answers = false;
        m_protocol->blocks = false;
        m_connection->reconnectToVpn();

        m_connection->reconnectToVpn();

        QCOMPARE(m_protocol->starts, 2);
    }

    void noRetryAfterAServerChange()
    {
        m_protocol->answers = false;
        m_connection->reconnectToVpn();
        m_connection->onServerChange();

        m_connection->reconnectToVpn();

        QCOMPARE(m_protocol->starts, 2);
    }

    void noRetryAfterADisconnect()
    {
        m_protocol->answers = false;
        m_connection->reconnectToVpn();
        m_connection->disconnectFromVpn();

        m_connection->reconnectToVpn();

        QCOMPARE(m_protocol->starts, 2);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Disconnected);
    }

    void disconnectDuringTheStop()
    {
        int stopsInside = 0;
        m_protocol->duringStop = [&] {
            m_connection->disconnectFromVpn();
            stopsInside = m_protocol->stops;
        };

        m_connection->reconnectToVpn();

        QCOMPARE(stopsInside, 1); // the stop is not entered a second time while it runs
        QCOMPARE(m_protocol->starts, 1);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Disconnected);
        QVERIFY(m_connection->vpnProtocol().isNull());
    }

    void disconnectDuringTheStart()
    {
        m_protocol->duringStart = [&] { m_connection->disconnectFromVpn(); };

        m_connection->reconnectToVpn();

        QCOMPARE(m_protocol->starts, 2);
        QCOMPARE(m_protocol->stops, 2);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Disconnected);
        QVERIFY(m_connection->vpnProtocol().isNull());
    }

    // Without repositories a new connection ends at once with "Error", which shows when it was tried.
    void connectDuringTheStop()
    {
        bool isEarly = false;
        const auto watch = connect(m_connection.data(), &VpnConnection::connectionStateChanged, this, [&](Vpn::ConnectionState state) {
            isEarly = isEarly || (state == Vpn::ConnectionState::Error && m_protocol->isStopping);
        });
        m_protocol->duringStop = [&] { m_connection->connectToVpn(QString(), DockerContainer::None, QJsonObject()); };

        m_connection->reconnectToVpn();
        disconnect(watch);

        QVERIFY(!isEarly); // the new connection waits until the old one has stopped
        QCOMPARE(m_protocol->starts, 1);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Error);
    }

    void theLastRequestWins()
    {
        m_protocol->duringStop = [&] {
            m_connection->connectToVpn(QString(), DockerContainer::None, QJsonObject());
            m_connection->disconnectFromVpn();
        };

        m_connection->reconnectToVpn();

        QCOMPARE(m_protocol->starts, 1);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Disconnected);
    }
};

QTEST_MAIN(TestReconnect)
#include "testReconnect.moc"
