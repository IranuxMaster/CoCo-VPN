#include <QEventLoop>
#include <QSharedPointer>
#include <QSignalSpy>
#include <QTest>
#include <QTimer>

#include <functional>
#include <utility>

#include "core/protocols/dnsttProtocol.h"
#include "core/protocols/xrayProtocol.h"
#include "core/utils/errorStrings.h"
#include "vpnConnection.h"

using namespace amnezia;

// Requests that arrive while VpnConnection is busy, with a fake protocol. The first cases are about the automatic
// reconnect after a network change or wake-up.
class FakeProtocol : public VpnProtocol
{
public:
    FakeProtocol() : VpnProtocol(QJsonObject()) { }

    ~FakeProtocol() override
    {
        if (isStopping && destroyedWhileStopping) {
            *destroyedWhileStopping = true;
        }
    }

    ErrorCode start() override
    {
        ++starts;
        if (!waits) {
            setConnectionState(Vpn::ConnectionState::Connecting);
        }
        runOnce(duringStart);
        if (startError != ErrorCode::NoError) {
            return startError;
        }
        if (waits) {
            isWaiting = true;
            setConnectionState(Vpn::ConnectionState::Disconnected);
            emit trafficRouted();
            return ErrorCode::NoError;
        }
        if (!answers) {
            emit trafficBlockedChanged(blocks);
        }
        setConnectionState(answers ? Vpn::ConnectionState::Connected : Vpn::ConnectionState::Error);
        return ErrorCode::NoError;
    }

    void stop() override
    {
        ++stops;
        steps << (leavesBlock ? "end the tunnel" : "end the tunnel and open the internet");
        isStopping = true;
        isWaiting = false;
        // OpenVPN and IKEv2 report both states, WireGuard and XRay only the last one.
        if (reportsDisconnecting) {
            setConnectionState(Vpn::ConnectionState::Disconnecting);
        }
        runOnce(duringStop);
        setConnectionState(Vpn::ConnectionState::Disconnected);
        isStopping = false;
    }

    void leaveTrafficBlock() override { leavesBlock = true; }
    bool isWaitingForServer() const override { return isWaiting; }

    QStringList steps; // what has been asked of the service, also by FakeConnection
    bool leavesBlock = false;
    bool answers = true;
    bool waits = false; // the server of a reconnect has not answered yet
    bool isWaiting = false;
    bool blocks = true; // the kill switch is on
    bool reportsDisconnecting = false;
    bool isStopping = false;
    bool *destroyedWhileStopping = nullptr;
    ErrorCode startError = ErrorCode::NoError; // returned only, as XRay does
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
    using VpnConnection::onAmneziaVpnState;
    using VpnConnection::onServerChange;
    using VpnConnection::checkUplink;
    using VpnConnection::onServiceState;

    bool isAmneziaVpnConnected() const override
    {
        if (const auto action = std::exchange(duringTheQuestion, nullptr)) {
            action();
        }
        return otherVpnConnected;
    }
    bool isKillSwitchEnabled() const override { return killSwitch; }
    bool blockTraffic() override
    {
        ++blocks;
        steps << "block";
        if (const auto action = std::exchange(duringTheBlock, nullptr)) {
            action();
        }
        return canBlock;
    }
    void endLeftTunnel() override { steps << "end what is left"; }
    QStringList steps;
    int blocks = 0;
    bool canBlock = true; // the service's answer; no when it blocks by itself (strict)
    std::function<void()> duringTheBlock;
    QString uplink() const override { return network; }

    QString network = "wifi"; // empty when there is none

    bool otherVpnConnected = false;
    bool killSwitch = false;
    mutable std::function<void()> duringTheQuestion; // the service is asked, which runs the event loop

    void use(const QSharedPointer<VpnProtocol> &protocol)
    {
        m_vpnProtocol = protocol;
        connect(protocol.data(), &VpnProtocol::connectionStateChanged, this, &VpnConnection::setConnectionState);
        connect(protocol.data(), &VpnProtocol::trafficBlockedChanged, this, &FakeConnection::setTrafficBlocked);
        connect(protocol.data(), &VpnProtocol::trafficRouted, this, &FakeConnection::onTrafficRouted);
    }

    // With the connections of the real start
    void useAsTheAppDoes(const QSharedPointer<VpnProtocol> &protocol)
    {
        m_vpnProtocol = protocol;
        createProtocolConnections();
    }

    // What happens while the real connection waits for the service after a new state.
    std::function<void()> duringStateChange;
    QList<Vpn::ConnectionState> handledStates;

protected:
    void onConnectionStateChanged(Vpn::ConnectionState state) override
    {
        VpnConnection::onConnectionStateChanged(state);
        handledStates << state;
        if (const auto action = std::exchange(duringStateChange, nullptr)) {
            action();
        }
    }
};

class TestReconnect : public QObject
{
    Q_OBJECT

private:
    QSharedPointer<FakeProtocol> m_protocol;
    QScopedPointer<FakeConnection> m_connection;

    // Hands the protocol over to the connection alone, as in the app.
    FakeProtocol *releaseProtocol()
    {
        FakeProtocol *const protocol = m_protocol.data();
        m_protocol.reset();
        return protocol;
    }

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

    // The server of a reconnect may stay away for long: the routes are there, the state is "Reconnecting", and a further
    // network change starts again.
    void aReconnectWaitsForTheServer()
    {
        m_protocol->waits = true;
        m_connection->handledStates.clear();

        m_connection->reconnectToVpn();
        QCOMPARE(m_protocol->starts, 2);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Reconnecting);
        QVERIFY(m_connection->handledStates.contains(Vpn::ConnectionState::Connected));

        m_connection->reconnectToVpn();
        QCOMPARE(m_protocol->stops, 2);
        QCOMPARE(m_protocol->starts, 3);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Reconnecting);

        m_protocol->isWaiting = false;
        m_protocol->setConnectionState(Vpn::ConnectionState::Connected);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Connected);
    }

    // XRay keeps the network it was started with.
    void theNetworkChangesWhileAReconnectWaits()
    {
        m_protocol->waits = true;
        m_protocol->duringStart = [&] { m_connection->network = "cable"; }; // too early for a reconnect of its own
        m_connection->reconnectToVpn();
        QCOMPARE(m_protocol->starts, 2);

        m_connection->checkUplink();
        QCOMPARE(m_protocol->starts, 2); // it may be gone the next moment
        m_connection->checkUplink();
        QCOMPARE(m_protocol->starts, 3);
        m_connection->checkUplink();
        m_connection->checkUplink();
        QCOMPARE(m_protocol->starts, 3); // no change since
    }

    void theNetworkComesBackWhileAReconnectWaits()
    {
        m_protocol->waits = true;
        m_connection->network.clear();
        m_connection->reconnectToVpn();
        m_connection->checkUplink();
        m_connection->checkUplink();
        QCOMPARE(m_protocol->starts, 2);

        for (int starts = 3; starts < 5; ++starts) {
            m_connection->network = "wifi"; // also the same one as before
            m_connection->checkUplink();
            m_connection->checkUplink();
            QCOMPARE(m_protocol->starts, starts);
            m_connection->network.clear();
            m_connection->checkUplink();
        }
    }

    void anUnsteadyNetworkIsLeftAlone()
    {
        m_protocol->waits = true;
        m_connection->reconnectToVpn();
        for (int i = 0; i < 6; ++i) {
            m_connection->network = i % 2 ? "wifi" : "cable";
            m_connection->checkUplink();
        }
        QCOMPARE(m_protocol->starts, 2);
    }

    void aNetworkChangeOfAConnectionThatWorks()
    {
        m_connection->reconnectToVpn();
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Connected);
        m_connection->network = "cable";
        m_connection->checkUplink();
        m_connection->checkUplink();
        QCOMPARE(m_protocol->starts, 2);
    }

    // The routes of the wait are removed before the next try, and set once per try.
    void theRoutesOfAWaitingReconnect()
    {
        m_protocol->waits = true;
        m_connection->reconnectToVpn();
        m_connection->handledStates.clear();

        m_connection->reconnectToVpn();
        QCOMPARE(m_connection->handledStates.count(Vpn::ConnectionState::Disconnected), 1);
        QVERIFY(m_connection->handledStates.indexOf(Vpn::ConnectionState::Disconnected)
                < m_connection->handledStates.indexOf(Vpn::ConnectionState::Connected));

        m_protocol->isWaiting = false;
        m_protocol->setConnectionState(Vpn::ConnectionState::Connected);
        QCOMPARE(m_connection->handledStates.count(Vpn::ConnectionState::Connected), 1);
    }

    // The DNS tunnel's server was silent for too long.
    void theProtocolAsksForAReconnect()
    {
        const auto protocol = QSharedPointer<FakeProtocol>::create();
        FakeConnection connection;
        connection.useAsTheAppDoes(protocol);
        protocol->start();
        QCOMPARE(connection.connectionState(), Vpn::ConnectionState::Connected);

        protocol->waits = true;
        emit protocol->reconnectNeeded();
        QCOMPARE(protocol->stops, 0); // not inside the protocol's handler
        QTRY_COMPARE(protocol->starts, 2);
        QCOMPARE(protocol->stops, 1);
        QCOMPARE(connection.connectionState(), Vpn::ConnectionState::Reconnecting);

        // Late requests start nothing: in the reconnect that waits, in one that is being set up, and after the end.
        emit protocol->reconnectNeeded();
        QTest::qWait(50);
        QCOMPARE(protocol->starts, 2);

        protocol->isWaiting = false;
        protocol->setConnectionState(Vpn::ConnectionState::Connected);
        protocol->duringStart = [&] {
            emit protocol->reconnectNeeded();
            QTest::qWait(50);
        };
        emit protocol->reconnectNeeded();
        emit protocol->reconnectNeeded();
        QTRY_COMPARE(protocol->starts, 3);
        QTest::qWait(600); // longer than the pause before another try
        QCOMPARE(protocol->starts, 3);
        QCOMPARE(protocol->stops, 2);

        protocol->isWaiting = false;
        protocol->setConnectionState(Vpn::ConnectionState::Connected);
        emit protocol->reconnectNeeded();
        connection.disconnectFromVpn();
        QTest::qWait(600);
        QCOMPARE(protocol->starts, 3);
        QCOMPARE(connection.connectionState(), Vpn::ConnectionState::Disconnected);
    }

    void disconnectWhileAReconnectWaits()
    {
        m_protocol->waits = true;
        m_connection->reconnectToVpn();

        m_connection->disconnectFromVpn();

        QCOMPARE(m_protocol->stops, 2);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Disconnected);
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
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Disconnecting);
        QTRY_COMPARE(m_connection->connectionState(), Vpn::ConnectionState::Disconnected);
        QVERIFY(m_connection->vpnProtocol().isNull());
    }

    void disconnectDuringTheStart()
    {
        m_protocol->duringStart = [&] { m_connection->disconnectFromVpn(); };

        m_connection->reconnectToVpn();

        QTRY_COMPARE(m_connection->connectionState(), Vpn::ConnectionState::Disconnected);
        QCOMPARE(m_protocol->starts, 2);
        QCOMPARE(m_protocol->stops, 2);
        QVERIFY(m_connection->vpnProtocol().isNull());
    }

    // The page asks for the reason as soon as it sees "Error".
    void aFailedStartNamesItsReason_data()
    {
        QTest::addColumn<QSharedPointer<VpnProtocol>>("protocol");
        QTest::addColumn<ErrorCode>("reason");

        const auto fake = QSharedPointer<FakeProtocol>::create();
        fake->startError = ErrorCode::AmneziaServiceConnectionFailed;
        QTest::newRow("any protocol") << QSharedPointer<VpnProtocol>(fake) << ErrorCode::AmneziaServiceConnectionFailed;
        // Real protocols whose config is damaged: the start fails before it asks the service for anything.
        QTest::newRow("XRay") << QSharedPointer<VpnProtocol>(new XrayProtocol(QJsonObject())) << ErrorCode::ConnectionConfigInvalid;
        QTest::newRow("DNS tunnel") << QSharedPointer<VpnProtocol>(new DnsttProtocol(QJsonObject())) << ErrorCode::ConnectionConfigInvalid;
    }

    void aFailedStartNamesItsReason()
    {
        QFETCH(QSharedPointer<VpnProtocol>, protocol);
        QFETCH(ErrorCode, reason);
        m_connection->use(protocol);
        QList<ErrorCode> shown;
        connect(m_connection.data(), &VpnConnection::connectionStateChanged, this, [&](Vpn::ConnectionState state) {
            if (state == Vpn::ConnectionState::Error) {
                shown.append(m_connection->lastError());
            }
        });

        m_connection->reconnectToVpn();

        QCOMPARE(shown, QList<ErrorCode> { reason }); // one message, with the reason
        QVERIFY(errorString(reason) != errorString(ErrorCode::NoError));
        QVERIFY(errorString(reason) != errorString(ErrorCode::InternalError));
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

        QTRY_COMPARE(m_connection->connectionState(), Vpn::ConnectionState::Error);
        disconnect(watch);
        QVERIFY(!isEarly); // the new connection waits until the old one has stopped
        QCOMPARE(m_protocol->starts, 1);
    }

    // The page must not offer "Connect" in the middle of a reconnect.
    void statesDuringAReconnect()
    {
        m_protocol->reportsDisconnecting = true;
        QList<Vpn::ConnectionState> states;
        const auto watch = connect(m_connection.data(), &VpnConnection::connectionStateChanged, this,
                                   [&](Vpn::ConnectionState state) { states << state; });

        m_connection->reconnectToVpn();
        disconnect(watch);

        const QList<Vpn::ConnectionState> expected { Vpn::ConnectionState::Reconnecting, Vpn::ConnectionState::Connecting,
                                                     Vpn::ConnectionState::Connected };
        QCOMPARE(states, expected);
    }

    void disconnectTwice()
    {
        bool isDestroyedEarly = false;
        int stopsInside = 0;
        FakeProtocol *const protocol = releaseProtocol();
        protocol->destroyedWhileStopping = &isDestroyedEarly;
        protocol->duringStop = [&, protocol] {
            m_connection->disconnectFromVpn();
            stopsInside = isDestroyedEarly ? -1 : protocol->stops;
        };

        m_connection->disconnectFromVpn();

        QVERIFY(!isDestroyedEarly);
        QCOMPARE(stopsInside, 1);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Disconnected);
        QVERIFY(m_connection->vpnProtocol().isNull());
    }

    void connectDuringADisconnect()
    {
        QList<Vpn::ConnectionState> states;
        bool isEarly = false;
        const auto watch = connect(m_connection.data(), &VpnConnection::connectionStateChanged, this, [&](Vpn::ConnectionState state) {
            states << state;
            isEarly = isEarly || (state == Vpn::ConnectionState::Error && m_protocol->isStopping);
        });
        m_protocol->duringStop = [&] { m_connection->connectToVpn(QString(), DockerContainer::None, QJsonObject()); };

        m_connection->disconnectFromVpn();

        QTRY_COMPARE(m_connection->connectionState(), Vpn::ConnectionState::Error);
        disconnect(watch);
        QVERIFY(!isEarly);
        const QList<Vpn::ConnectionState> expected { Vpn::ConnectionState::Disconnecting, Vpn::ConnectionState::Connecting,
                                                     Vpn::ConnectionState::Error };
        QCOMPARE(states, expected);
    }

    void connectAndCancelDuringADisconnect()
    {
        m_protocol->duringStop = [&] {
            m_connection->connectToVpn(QString(), DockerContainer::None, QJsonObject());
            m_connection->disconnectFromVpn();
        };

        m_connection->disconnectFromVpn();

        QCOMPARE(m_protocol->stops, 1);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Disconnected);
    }

    // The protocol is still inside its own signal, so it must not be released yet.
    void disconnectDuringAStateChange()
    {
        FakeProtocol *const protocol = releaseProtocol();
        protocol->setConnectionState(Vpn::ConnectionState::Connecting);
        m_connection->duringStateChange = [&] { m_connection->disconnectFromVpn(); };

        protocol->setConnectionState(Vpn::ConnectionState::Connected);

        QVERIFY(!m_connection->vpnProtocol().isNull());
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Disconnecting);
        QTRY_VERIFY(m_connection->vpnProtocol().isNull());
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Disconnected);
    }

    void failureDuringAStateChange()
    {
        m_protocol->setConnectionState(Vpn::ConnectionState::Connecting);
        m_connection->duringStateChange = [&] { m_protocol->setConnectionState(Vpn::ConnectionState::Error); };

        m_protocol->setConnectionState(Vpn::ConnectionState::Connected);

        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Error);
    }

    // XRay and the DNS tunnel also wait for the service in handlers that no request started.
    void disconnectWhileAHandlerWaits()
    {
        bool isReleasedEarly = false;
        QEventLoop threadLoop;
        QTimer::singleShot(0, this, [&] {
            QEventLoop wait;
            QTimer::singleShot(0, this, [&] { m_connection->disconnectFromVpn(); });
            QTimer::singleShot(100, &wait, &QEventLoop::quit);
            wait.exec();
            isReleasedEarly = m_connection->vpnProtocol().isNull() || m_protocol->stops > 0;
            QTimer::singleShot(200, &threadLoop, &QEventLoop::quit);
        });
        threadLoop.exec();

        QVERIFY(!isReleasedEarly);
        QCOMPARE(m_protocol->stops, 1);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Disconnected);
    }

    // The network reports a change only once.
    void reconnectWhileAHandlerWaits()
    {
        int startsInside = 0;
        QEventLoop threadLoop;
        QTimer::singleShot(0, this, [&] {
            QEventLoop wait;
            QTimer::singleShot(0, this, [&] { m_connection->reconnectToVpn(); });
            QTimer::singleShot(100, &wait, &QEventLoop::quit);
            wait.exec();
            startsInside = m_protocol->starts;
            QTimer::singleShot(200, &threadLoop, &QEventLoop::quit);
        });
        threadLoop.exec();

        QCOMPARE(startsInside, 1);
        QCOMPARE(m_protocol->starts, 2);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Connected);
    }

    void theLastRequestWins()
    {
        m_protocol->duringStop = [&] {
            m_connection->connectToVpn(QString(), DockerContainer::None, QJsonObject());
            m_connection->disconnectFromVpn();
        };

        m_connection->reconnectToVpn();

        QTRY_COMPARE(m_connection->connectionState(), Vpn::ConnectionState::Disconnected);
        QCOMPARE(m_protocol->starts, 1);
    }

    // AmneziaVPN is connected: only one of the two apps may be.
    void noConnectionBesideAnotherVpn()
    {
        m_connection->disconnectFromVpn();
        m_connection->otherVpnConnected = true;

        m_connection->connectToVpn(QString(), DockerContainer::None, QJsonObject());

        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Error);
        QCOMPARE(m_connection->lastError(), ErrorCode::AmneziaVpnConnected);

        m_connection->otherVpnConnected = false;
        m_connection->connectToVpn(QString(), DockerContainer::None, QJsonObject());
        QVERIFY(m_connection->lastError() != ErrorCode::AmneziaVpnConnected);
    }

    void cancelDuringTheQuestion()
    {
        m_connection->disconnectFromVpn();
        m_connection->otherVpnConnected = true;
        m_connection->duringTheQuestion = [&] { m_connection->disconnectFromVpn(); };

        m_connection->connectToVpn(QString(), DockerContainer::None, QJsonObject());

        QTRY_COMPARE(m_connection->connectionState(), Vpn::ConnectionState::Disconnected);
    }

    void aRefusalKeepsTheBlock()
    {
        m_protocol->answers = false;
        m_connection->reconnectToVpn();
        QSignalSpy blocked(m_connection.data(), &VpnConnection::trafficBlockedChanged);
        QSignalSpy beside(m_connection.data(), &VpnConnection::besideAmneziaVpnChanged);
        m_connection->otherVpnConnected = true;

        m_connection->reconnectToVpn();
        m_connection->reconnectToVpn(); // the next network change
        QCOMPARE(beside.count(), 1);
        m_connection->connectToVpn(QString(), DockerContainer::None, QJsonObject());

        QCOMPARE(m_connection->lastError(), ErrorCode::AmneziaVpnConnected);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Error);
        QCOMPARE(m_protocol->starts, 2);
        QCOMPARE(m_protocol->stops, 1);
        QCOMPARE(blocked.count(), 0);
    }

    void aConnectionWithoutKillSwitchGivesWay()
    {
        QSignalSpy kept(m_connection.data(), &VpnConnection::keptBesideAmneziaVpn);

        m_connection->onAmneziaVpnState(true);

        QCOMPARE(m_protocol->stops, 1);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Error);
        QCOMPARE(m_connection->lastError(), ErrorCode::DisconnectedForAmneziaVpn);
        QCOMPARE(kept.count(), 0);
    }

    void aWaitingReconnectGivesWayToo()
    {
        m_protocol->waits = true;
        m_connection->reconnectToVpn();
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Reconnecting);

        m_connection->onAmneziaVpnState(true);

        QCOMPARE(m_protocol->stops, 2);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Error);
        QCOMPARE(m_connection->lastError(), ErrorCode::DisconnectedForAmneziaVpn);
    }

    // Nothing is protected yet, so the kill switch makes no difference.
    void aFirstConnectionThatWaitsGivesWay_data()
    {
        QTest::addColumn<bool>("killSwitch");
        QTest::newRow("kill switch off") << false;
        QTest::newRow("kill switch on") << true;
    }

    void aFirstConnectionThatWaitsGivesWay()
    {
        QFETCH(bool, killSwitch);
        m_connection->killSwitch = killSwitch;
        m_protocol->setConnectionState(Vpn::ConnectionState::Connecting);

        m_connection->onAmneziaVpnState(true);
        QCOMPARE(m_protocol->stops, 0); // this protocol does not say that it waits

        m_protocol->isWaiting = true;
        m_connection->onAmneziaVpnState(false);
        QCOMPARE(m_protocol->stops, 0);
        m_connection->onAmneziaVpnState(true);

        QCOMPARE(m_protocol->stops, 1);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Error);
        QCOMPARE(m_connection->lastError(), ErrorCode::AmneziaVpnConnected);
    }

    // Ending this connection would open the internet. The user is told once.
    void aConnectionWithKillSwitchIsKept()
    {
        m_connection->killSwitch = true;
        m_connection->otherVpnConnected = true;
        QSignalSpy kept(m_connection.data(), &VpnConnection::keptBesideAmneziaVpn);

        m_connection->onAmneziaVpnState(true);
        m_connection->onAmneziaVpnState(true);
        m_connection->reconnectToVpn();
        m_connection->reconnectToVpn();

        QCOMPARE(kept.count(), 1);
        QCOMPARE(m_protocol->starts, 1);
        QCOMPARE(m_protocol->stops, 0);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Connected);

        // AmneziaVPN has disconnected: the reconnect that was skipped runs now, and later ones as before.
        m_connection->otherVpnConnected = false;
        m_connection->onAmneziaVpnState(false);
        QCOMPARE(m_protocol->starts, 2);
        m_connection->onAmneziaVpnState(false);
        QCOMPARE(m_protocol->starts, 2);
        m_connection->reconnectToVpn();
        QCOMPARE(m_protocol->starts, 3);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Connected);
    }

    void aTunnelThatEndsBesideAnotherVpn()
    {
        m_connection->killSwitch = true;
        m_connection->otherVpnConnected = true;
        QSignalSpy beside(m_connection.data(), &VpnConnection::besideAmneziaVpnChanged);
        m_connection->onAmneziaVpnState(true);

        emit m_protocol->trafficBlockedChanged(true);
        m_protocol->setConnectionState(Vpn::ConnectionState::Error);
        m_connection->setConnectionState(Vpn::ConnectionState::Disconnected); // the user interface showed the message
        m_connection->onAmneziaVpnState(true);
        QCOMPARE(beside.count(), 1); // the notice still names the likely cause
        QCOMPARE(m_protocol->starts, 1);

        m_connection->disconnectFromVpn(); // the notice's button
        QCOMPARE(beside.count(), 2);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Disconnected);
    }

    void theServiceEndsDuringAConnection_data()
    {
        QTest::addColumn<bool>("waitsForServer");
        QTest::addColumn<bool>("killSwitch");
        QTest::addColumn<int>("error");
        QTest::newRow("connected, kill switch off") << false << false << int(ErrorCode::ServiceStopped);
        QTest::newRow("connected, kill switch on") << false << true << int(ErrorCode::ServiceStoppedKillSwitchOn);
        QTest::newRow("reconnecting, kill switch on") << true << true << int(ErrorCode::ServiceStoppedKillSwitchOn);
    }

    void theServiceEndsDuringAConnection()
    {
        QFETCH(bool, waitsForServer);
        QFETCH(bool, killSwitch);
        QFETCH(int, error);
        m_connection->killSwitch = killSwitch;
        if (waitsForServer) {
            m_protocol->waits = true;
            m_connection->reconnectToVpn();
            QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Reconnecting);
        }

        m_connection->onServiceState(false);
        QTRY_COMPARE(m_connection->connectionState(), Vpn::ConnectionState::Error);
        QCOMPARE(int(m_connection->lastError()), error);

        // What the old protocol still reports does not replace the message, and the network change starts nothing.
        const int starts = m_protocol->starts;
        m_protocol->setConnectionState(Vpn::ConnectionState::Disconnected);
        m_connection->reconnectToVpn();
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Error);
        QCOMPARE(m_protocol->starts, starts);
    }

    // WireGuard notices the end by itself, and the end of the service is seen while that is being handled.
    void theServiceEndsWhileItIsAsked()
    {
        m_connection->duringStateChange = [&] { m_connection->onServiceState(false); };
        m_protocol->setConnectionState(Vpn::ConnectionState::Disconnected);

        QTRY_COMPARE(m_connection->connectionState(), Vpn::ConnectionState::Error);
        QCOMPARE(m_connection->lastError(), ErrorCode::ServiceStopped);
    }

    // A connection or the notice of a block was there; the new service knows of neither.
    void theServiceIsBack_data()
    {
        QTest::addColumn<bool>("killSwitch");
        QTest::addColumn<bool>("isLost");
        QTest::addColumn<bool>("isBlocked");
        QTest::newRow("connected") << true << false << true;
        QTest::newRow("connected, kill switch off") << false << false << false;
        QTest::newRow("a block was shown") << true << true << true;
    }

    void theServiceIsBack()
    {
        QFETCH(bool, killSwitch);
        QFETCH(bool, isLost);
        QFETCH(bool, isBlocked);
        m_connection->killSwitch = killSwitch;
        QSignalSpy blocked(m_connection.data(), &VpnConnection::trafficBlockedChanged);
        if (isLost) {
            emit m_protocol->trafficBlockedChanged(true);
            m_protocol->setConnectionState(Vpn::ConnectionState::Error);
            m_connection->setConnectionState(Vpn::ConnectionState::Disconnected); // the user interface showed the message
            blocked.clear();
        }

        m_connection->onServiceState(false);
        QTRY_COMPARE(m_connection->connectionState(), Vpn::ConnectionState::Error);
        QCOMPARE(m_connection->blocks, 0);
        QCOMPARE(blocked.count(), isLost ? 1 : 0); // the notice goes, because it is no longer true
        blocked.clear();
        m_connection->setConnectionState(Vpn::ConnectionState::Disconnected);

        // The network change that the new service reports comes first and must not connect.
        m_connection->onServiceState(true);
        m_connection->reconnectToVpn();
        QTRY_COMPARE(m_protocol->stops, 1);
        QCOMPARE(m_connection->blocks, isBlocked ? 1 : 0);
        QCOMPARE(blocked.count(), isBlocked ? 1 : 0);
        m_connection->reconnectToVpn();
        QTest::qWait(50);
        QCOMPARE(m_protocol->starts, 1);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Disconnected);

        m_connection->disconnectFromVpn(); // the notice's button
        QCOMPARE(blocked.count(), isBlocked ? 2 : 0);
    }

    // Both happen while the app still waits for an answer of the old service.
    void theServiceEndsAndIsBackAtOnce()
    {
        m_connection->killSwitch = true;
        QSignalSpy blocked(m_connection.data(), &VpnConnection::trafficBlockedChanged);
        m_connection->duringStateChange = [&] {
            m_connection->onServiceState(false);
            m_connection->onServiceState(true);
        };
        m_protocol->setConnectionState(Vpn::ConnectionState::Disconnected);

        QTRY_COMPARE(blocked.count(), 1);
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Error);
        QCOMPARE(m_connection->lastError(), ErrorCode::ServiceStoppedKillSwitchOn);
    }

    void theServiceEndsAgainDuringTheBlock()
    {
        m_connection->killSwitch = true;
        QSignalSpy blocked(m_connection.data(), &VpnConnection::trafficBlockedChanged);
        m_connection->duringTheBlock = [&] {
            m_connection->onServiceState(false);
            m_connection->canBlock = false;
        };
        m_connection->onServiceState(false);
        m_connection->onServiceState(true);
        QTRY_COMPARE(m_connection->blocks, 1);
        QTest::qWait(50);
        QCOMPARE(blocked.count(), 0);
        QCOMPARE(m_protocol->stops, 0); // only under a block

        m_connection->canBlock = true;
        m_connection->onServiceState(true);
        QTRY_COMPARE(blocked.count(), 1);
        QCOMPARE(m_connection->blocks, 2);
        QCOMPARE(m_protocol->steps, QStringList("end the tunnel"));
    }

    void theOldTunnelEndsUnderTheBlock_data()
    {
        QTest::addColumn<bool>("killSwitch");
        QTest::addColumn<bool>("canBlock");
        QTest::addColumn<QStringList>("steps");
        const QStringList withoutBlock { "end the tunnel and open the internet", "end what is left" };
        QTest::newRow("kill switch on") << true << true
                                        << QStringList { "block", "show the block", "end the tunnel", "end what is left" };
        QTest::newRow("kill switch off") << false << true << withoutBlock;
        QTest::newRow("the block fails") << true << false << (QStringList("block") + withoutBlock);
    }

    void theOldTunnelEndsUnderTheBlock()
    {
        QFETCH(bool, killSwitch);
        QFETCH(bool, canBlock);
        QFETCH(QStringList, steps);
        m_connection->killSwitch = killSwitch;
        m_connection->canBlock = canBlock;
        QStringList &done = m_connection->steps;
        connect(m_connection.data(), &VpnConnection::trafficBlockedChanged, this,
                [&](bool isBlocked) { done << (isBlocked ? "show the block" : "hide the block"); });
        // The network change that the new service reports must not start anything in the middle either.
        m_protocol->duringStop = [&] {
            done << m_protocol->steps;
            m_connection->reconnectToVpn();
        };
        const int starts = m_protocol->starts;

        m_connection->onServiceState(false);
        QTRY_COMPARE(m_connection->connectionState(), Vpn::ConnectionState::Error);
        m_connection->setConnectionState(Vpn::ConnectionState::Disconnected); // the user interface showed the message
        m_connection->onServiceState(true);
        QTRY_COMPARE(done, steps);
        QTest::qWait(50);
        QCOMPARE(done, steps);
        QCOMPARE(m_protocol->starts, starts);

        // Without the announced block the app says that nothing protects the internet.
        const bool isBlockMissing = killSwitch && !canBlock;
        QCOMPARE(m_connection->connectionState(), isBlockMissing ? Vpn::ConnectionState::Error : Vpn::ConnectionState::Disconnected);
        if (isBlockMissing) {
            QCOMPARE(m_connection->lastError(), ErrorCode::ServiceStopped);
        }
    }

    // The block that was just shown has ended with the service. Its return starts from the beginning.
    void theServiceEndsAgainWhileTheOldTunnelEnds()
    {
        m_connection->killSwitch = true;
        QSignalSpy blocked(m_connection.data(), &VpnConnection::trafficBlockedChanged);
        m_protocol->duringStop = [&] { m_connection->onServiceState(false); };
        m_connection->onServiceState(false);
        m_connection->onServiceState(true);
        QTRY_COMPARE(m_protocol->stops, 1);
        QTRY_COMPARE(blocked.count(), 2);
        QCOMPARE(blocked.last().first().toBool(), false);

        m_connection->onServiceState(true);
        QTRY_COMPARE(blocked.count(), 3);
        QCOMPARE(blocked.last().first().toBool(), true);
        QCOMPARE(m_connection->blocks, 2);

        m_connection->disconnectFromVpn(); // the notice's button
        QTRY_COMPARE(blocked.count(), 4);
        QCOMPARE(blocked.last().first().toBool(), false);
    }

    // The connection cannot start, but the block still comes when the service is back.
    void connectBeforeTheServiceIsBack()
    {
        m_connection->killSwitch = true;
        QSignalSpy blocked(m_connection.data(), &VpnConnection::trafficBlockedChanged);
        m_connection->onServiceState(false);
        QTRY_COMPARE(m_connection->connectionState(), Vpn::ConnectionState::Error);
        m_connection->setConnectionState(Vpn::ConnectionState::Disconnected);

        m_connection->connectToVpn("server", DockerContainer::Awg2, QJsonObject());
        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Error);
        QCOMPARE(m_connection->lastError(), ErrorCode::ServiceStoppedKillSwitchOn);
        QCOMPARE(m_connection->blocks, 0);

        m_connection->onServiceState(true);
        QTRY_COMPARE(blocked.count(), 1);
    }

    // The same from a shown block, which has ended with the service, before the app has shown the message.
    void connectAsTheServiceEnds()
    {
        m_connection->killSwitch = true;
        emit m_protocol->trafficBlockedChanged(true);
        m_protocol->setConnectionState(Vpn::ConnectionState::Error);
        QSignalSpy blocked(m_connection.data(), &VpnConnection::trafficBlockedChanged);

        m_connection->onServiceState(false);
        m_connection->connectToVpn("server", DockerContainer::Awg2, QJsonObject());
        QCOMPARE(m_connection->lastError(), ErrorCode::ServiceStoppedKillSwitchOn);
        QCOMPARE(blocked.count(), 1);
        m_connection->onServiceState(true);
        QTRY_COMPARE(blocked.count(), 2);
    }

    void disconnectBeforeTheServiceIsBack()
    {
        m_connection->killSwitch = true;
        m_connection->onServiceState(false);
        QTRY_COMPARE(m_connection->connectionState(), Vpn::ConnectionState::Error);
        m_connection->disconnectFromVpn();
        m_connection->onServiceState(true);
        QTest::qWait(100);
        QCOMPARE(m_connection->blocks, 0);
    }

    void theServiceEndsWithoutAConnection()
    {
        QSignalSpy state(m_connection.data(), &VpnConnection::connectionStateChanged);
        m_protocol->duringStop = [&] { m_connection->onServiceState(false); };
        m_connection->disconnectFromVpn();
        m_connection->onServiceState(false);
        QTest::qWait(100);

        QCOMPARE(m_connection->connectionState(), Vpn::ConnectionState::Disconnected);
        for (const auto &change : state) {
            QVERIFY(change.first().value<Vpn::ConnectionState>() != Vpn::ConnectionState::Error);
        }
    }
};

QTEST_MAIN(TestReconnect)
#include "testReconnect.moc"
