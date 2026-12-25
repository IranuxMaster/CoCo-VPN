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
    explicit FakeProtocol(int *finalStops) : VpnProtocol(QJsonObject()), m_finalStops(finalStops) { }

    ~FakeProtocol() override
    {
        // As in the real protocols: a last stop, unless the connection says that it already ran.
        if (!m_isStopped) {
            ++*m_finalStops;
        }
    }

    ErrorCode start() override
    {
        ++starts;
        setConnectionState(Vpn::ConnectionState::Connecting);
        setConnectionState(Vpn::ConnectionState::Connected);
        return ErrorCode::NoError;
    }

    void stop() override
    {
        ++stops;
        // OpenVPN and IKEv2 report both states, WireGuard and XRay only the last one.
        if (reportsDisconnecting) {
            setConnectionState(Vpn::ConnectionState::Disconnecting);
        }
        setConnectionState(Vpn::ConnectionState::Disconnected);
        if (duringStop) {
            const auto action = std::exchange(duringStop, nullptr);
            action();
        }
    }

    bool reportsDisconnecting = false;
    int starts = 0;
    int stops = 0;
    std::function<void()> duringStop;

private:
    int *m_finalStops;
};

class FakeConnection : public VpnConnection
{
public:
    FakeConnection() : VpnConnection(nullptr, nullptr) { }

    void use(const QSharedPointer<FakeProtocol> &protocol)
    {
        m_vpnProtocol = protocol;
        connect(protocol.data(), &VpnProtocol::connectionStateChanged, this, &VpnConnection::setConnectionState);
    }
};

class TestReconnect : public QObject
{
    Q_OBJECT

private slots:
    void startsAgainAfterTheStop_data()
    {
        QTest::addColumn<bool>("reportsDisconnecting");
        QTest::newRow("stop reports only the end") << false;
        QTest::newRow("stop reports both states") << true;
    }

    void startsAgainAfterTheStop()
    {
        QFETCH(bool, reportsDisconnecting);
        int finalStops = 0;
        FakeConnection connection;
        const auto protocol = QSharedPointer<FakeProtocol>::create(&finalStops);
        protocol->reportsDisconnecting = reportsDisconnecting;
        connection.use(protocol);
        protocol->start();
        QCOMPARE(connection.connectionState(), Vpn::ConnectionState::Connected);

        connection.reconnectToVpn();

        QCOMPARE(protocol->stops, 1);
        QCOMPARE(protocol->starts, 2);
        QCOMPARE(connection.connectionState(), Vpn::ConnectionState::Connected);
    }

    void staysOffWhenTheUserDisconnectsMeanwhile()
    {
        int finalStops = 0;
        FakeConnection connection;
        const auto protocol = QSharedPointer<FakeProtocol>::create(&finalStops);
        connection.use(protocol);
        protocol->start();
        protocol->duringStop = [&] { connection.disconnectFromVpn(); };

        connection.reconnectToVpn();

        QCOMPARE(protocol->starts, 1);
        QCOMPARE(connection.connectionState(), Vpn::ConnectionState::Disconnected);
    }

    // The old protocol must not touch the connection that replaced it, neither by its signals nor by a late stop.
    void leavesTheNextConnectionAlone()
    {
        int finalStops = 0;
        FakeConnection connection;
        auto oldProtocol = QSharedPointer<FakeProtocol>::create(&finalStops);
        FakeProtocol *const old = oldProtocol.data();
        const auto next = QSharedPointer<FakeProtocol>::create(&finalStops);
        connection.use(oldProtocol);
        oldProtocol.reset();
        old->start();
        old->duringStop = [&] {
            connection.disconnectFromVpn();
            connection.use(next);
            next->start();
            old->setConnectionState(Vpn::ConnectionState::Error);
        };

        connection.reconnectToVpn();

        QCOMPARE(finalStops, 0);
        QCOMPARE(next->starts, 1);
        QCOMPARE(next->stops, 0);
        QCOMPARE(connection.connectionState(), Vpn::ConnectionState::Connected);
    }
};

QTEST_MAIN(TestReconnect)
#include "testReconnect.moc"
