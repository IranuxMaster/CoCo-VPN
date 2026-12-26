#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QSignalSpy>
#include <QTest>
#include <QUuid>

#include "core/controllers/connectionController.h"
#include "core/controllers/serversController.h"
#include "core/utils/constants/configKeys.h"
#include "core/utils/containers/containerUtils.h"
#include "secureQSettings.h"
#include "ui/controllers/connectionUiController.h"
#include "vpnConnection.h"

using namespace amnezia;

// Connecting while the kill switch blocks the internet: OpenVPN and IKEv2 cannot start then, so the user is asked, and
// nothing but the user's own answer opens the internet.
namespace
{
    // The connection that was lost and left the block.
    class LostProtocol : public VpnProtocol
    {
    public:
        LostProtocol() : VpnProtocol(QJsonObject()) { }

        ErrorCode start() override
        {
            ++starts;
            emit trafficBlockedChanged(true);
            setConnectionState(Vpn::ConnectionState::Error);
            return ErrorCode::NoError;
        }
        // The app does not ask for this when the internet may be opened.
        bool keepTrafficBlocked() override
        {
            isBlockKept = canKeepBlock;
            return canKeepBlock;
        }
        void stop() override
        {
            openings += isBlockKept ? 0 : 1;
            setConnectionState(Vpn::ConnectionState::Disconnected);
        }

        void stopForReconnect() override { }

        int starts = 0;
        int openings = 0;
        bool canKeepBlock = true;
        bool isBlockKept = false;
    };

    class Connection : public VpnConnection
    {
    public:
        using VpnConnection::VpnConnection;

        bool isAmneziaVpnConnected() const override { return false; }

        // The tunnel of an app that ended while connected, in the service.
        bool isTunnelLeft() const override { return isLeft; }
        bool holdTraffic() override
        {
            steps.append("block");
            return canHold;
        }
        void endLeftTunnel() override
        {
            steps.append("end the tunnel");
            isLeft = false;
        }

        void lose(const QSharedPointer<VpnProtocol> &protocol)
        {
            m_vpnProtocol = protocol;
            connect(protocol.data(), &VpnProtocol::connectionStateChanged, this, &VpnConnection::setConnectionState);
            connect(protocol.data(), &VpnProtocol::trafficBlockedChanged, this, &Connection::setTrafficBlocked);
            setTrafficBlocked(true);
        }

        QStringList steps;
        bool isLeft = false;
        bool canHold = true;
    };

    class Controller : public ConnectionController
    {
    public:
        using ConnectionController::ConnectionController;

        bool isServiceReady() const override { return true; }
    };
} // namespace

class TestBlockedConnect : public QObject
{
    Q_OBJECT

private:
    // What the app does with "prepareConfig", without checking the configuration.
    struct App
    {
        explicit App(SecureQSettings *settings, DockerContainer container)
            : servers(settings), appSettings(settings), connection(&servers, &appSettings),
              controller(&servers, &appSettings, &connection), serversController(&servers), ui(&controller, &serversController),
              question(&ui, &ConnectionUiController::openInternetQuestionRequested),
              prepare(&ui, &ConnectionUiController::prepareConfig),
              open(&controller, &ConnectionController::openConnectionRequested),
              blockChange(&connection, &VpnConnection::trafficBlockedChanged)
        {
            const QString name = ContainerUtils::containerToString(container);
            QJsonObject server;
            server[configKey::hostName] = "192.0.2.10";
            server[configKey::userName] = "root";
            server[configKey::password] = "made-up";
            server[configKey::port] = 22;
            server[configKey::defaultContainer] = name;
            server[configKey::containers] = QJsonArray { QJsonObject { { configKey::container, name } } };
            settings->setValue("Servers/serversList", QJsonDocument(QJsonArray { server }).toJson());
            servers.invalidateCache();

            connect(&ui, &ConnectionUiController::prepareConfig, &ui, [this]() {
                controller.setConnectionState(Vpn::ConnectionState::Preparing);
                if (opensAfterPrepare) {
                    QMetaObject::invokeMethod(&ui, &ConnectionUiController::openConnection, Qt::QueuedConnection);
                }
            });
        }

        void block()
        {
            connection.lose(lost);
            blockChange.clear();
        }

        void press(bool isFromTray) { isFromTray ? ui.openConnection() : ui.toggleConnection(); }

        bool isUntouched() const
        {
            return blockChange.isEmpty() && lost->openings == 0 && ui.isTrafficBlocked() && prepare.isEmpty() && open.isEmpty()
                    && !ui.isConnectionInProgress() && !ui.isConnected();
        }

        SecureServersRepository servers;
        SecureAppSettingsRepository appSettings;
        Connection connection;
        Controller controller;
        ServersController serversController;
        ConnectionUiController ui;
        QSharedPointer<LostProtocol> lost = QSharedPointer<LostProtocol>::create();
        QSignalSpy question;
        QSignalSpy prepare;
        QSignalSpy open;
        QSignalSpy blockChange;
        bool opensAfterPrepare = false;
    };

    SecureQSettings *m_settings = nullptr;

private slots:
    void initTestCase()
    {
        m_settings = new SecureQSettings("AmneziaVPN-Test-" + QUuid::createUuid().toString(), "amnezia-client", nullptr, false);
    }

    void init() { m_settings->clearSettings(); }

    void cleanupTestCase()
    {
        m_settings->clearSettings();
        delete m_settings;
    }

    // "Keep blocked", Escape and closing the question call nothing, so this is also what they leave.
    void theQuestionComesFirst_data()
    {
        QTest::addColumn<DockerContainer>("container");
        QTest::addColumn<bool>("isFromTray");
        QTest::newRow("OpenVPN, button") << DockerContainer::OpenVpn << false;
        QTest::newRow("OpenVPN, tray") << DockerContainer::OpenVpn << true;
        QTest::newRow("IKEv2, button") << DockerContainer::Ipsec << false;
        QTest::newRow("IKEv2, tray") << DockerContainer::Ipsec << true;
    }

    void theQuestionComesFirst()
    {
        QFETCH(DockerContainer, container);
        QFETCH(bool, isFromTray);
        App app(m_settings, container);
        app.block();

        app.press(isFromTray);
        QTest::qWait(100);
        QCOMPARE(app.question.count(), 1);
        QVERIFY(app.isUntouched());

        app.press(isFromTray);
        QTest::qWait(100);
        QCOMPARE(app.question.count(), 2);
        QVERIFY(app.isUntouched());
    }

    // Also without the question, for example when the block starts while the configuration is checked.
    void aRequestAloneKeepsTheBlock()
    {
        App app(m_settings, DockerContainer::OpenVpn);
        app.block();

        QCOMPARE(app.controller.openConnection(app.servers.defaultServerId()), ErrorCode::NoError);
        QTRY_COMPARE(app.connection.connectionState(), Vpn::ConnectionState::Error);
        QCOMPARE(app.connection.lastError(), ErrorCode::TunnelActivationFailedTrafficBlocked);
        QVERIFY(app.blockChange.isEmpty());
        QCOMPARE(app.lost->openings, 0);
        QVERIFY(app.ui.isTrafficBlocked());
    }

    void theBlockStartsWhilePreparing()
    {
        App app(m_settings, DockerContainer::OpenVpn);
        app.press(false);
        QCOMPARE(app.prepare.count(), 1);
        QVERIFY(app.ui.isConnectionInProgress());
        app.block();
        // The page shows the question only when nothing is in progress.
        bool isInProgress = true;
        connect(&app.ui, &ConnectionUiController::openInternetQuestionRequested, &app.ui,
                [&]() { isInProgress = app.ui.isConnectionInProgress(); });

        app.ui.openConnection();
        QVERIFY(!isInProgress);
        QCOMPARE(app.question.count(), 1);
        QCOMPARE(app.open.count(), 0);
        QVERIFY(app.ui.isTrafficBlocked());
        QVERIFY(!app.ui.isConnectionInProgress());
    }

    void anAutomaticRetryNeitherAsksNorOpens()
    {
        App app(m_settings, DockerContainer::OpenVpn);
        app.block();

        app.connection.reconnectToVpn();
        QTest::qWait(100);
        QCOMPARE(app.lost->starts, 1);
        QCOMPARE(app.question.count(), 0);
        QVERIFY(app.isUntouched());
    }

    // The background service is not there, so the attempt fails.
    void connectAnywayIsLikeDisconnectAndConnect()
    {
        App app(m_settings, DockerContainer::OpenVpn);
        app.opensAfterPrepare = true;
        app.block();
        QSignalSpy errorSpy(&app.ui, &ConnectionUiController::connectionErrorOccurred);

        app.press(false);
        QCOMPARE(app.question.count(), 1);
        app.ui.connectAnyway();
        QCOMPARE(app.prepare.count(), 0); // the internet is opened by the disconnect, before the start

        QTRY_COMPARE_WITH_TIMEOUT(errorSpy.count(), 1, 30000);
        QCOMPARE(app.lost->openings, 1);
        QCOMPARE(app.blockChange.count(), 1);
        QCOMPARE(app.blockChange.first().first().toBool(), false);
        QCOMPARE(app.question.count(), 1);
        QCOMPARE(app.prepare.count(), 1);
        QCOMPARE(app.open.count(), 1);
        QVERIFY(!app.ui.isTrafficBlocked());
        QVERIFY(!app.ui.isConnected());
        QVERIFY(!app.ui.isConnectionInProgress());
        QVERIFY(errorSpy.first().first().value<ErrorCode>() != ErrorCode::TunnelActivationFailedTrafficBlocked);
    }

    void disconnectingCancelsConnectAnyway()
    {
        App app(m_settings, DockerContainer::OpenVpn);
        app.block();

        app.ui.connectAnyway();
        app.ui.closeConnection();
        QTRY_VERIFY(!app.ui.isTrafficBlocked());
        QTest::qWait(100);
        QCOMPARE(app.prepare.count(), 0);
    }

    // The user chose another server while the question waited.
    void anAnswerThatIsNotNeededOpensNothing()
    {
        App app(m_settings, DockerContainer::Xray);
        app.block();

        app.ui.connectAnyway();
        QTest::qWait(100);
        QCOMPARE(app.prepare.count(), 1);
        QVERIFY(app.blockChange.isEmpty());
        QCOMPARE(app.lost->openings, 0);
        QVERIFY(app.ui.isTrafficBlocked());
    }

    // Nothing is blocked any more, or a connection already starts.
    void aLateAnswer()
    {
        App app(m_settings, DockerContainer::OpenVpn);
        app.ui.connectAnyway();
        QCOMPARE(app.prepare.count(), 1);
        QVERIFY(app.ui.isConnectionInProgress());
        app.ui.connectAnyway();
        QTest::qWait(100);
        QCOMPARE(app.prepare.count(), 1);
        QVERIFY(app.ui.isConnectionInProgress());
    }

    void aLongReconnectSaysThatTheInternetIsBlocked_data()
    {
        QTest::addColumn<DockerContainer>("container");
        QTest::addColumn<bool>("isKillSwitchOn");
        QTest::addColumn<bool>("isShown");
        QTest::newRow("AmneziaWG") << DockerContainer::Awg2 << true << true;
        QTest::newRow("OpenVPN") << DockerContainer::OpenVpn << true << true;
        QTest::newRow("XRay") << DockerContainer::Xray << true << true;
        QTest::newRow("DNS tunnel") << DockerContainer::Dnstt << true << true;
        QTest::newRow("DNS tunnel, kill switch off") << DockerContainer::Dnstt << false << false;
        QTest::newRow("IKEv2") << DockerContainer::Ipsec << true << false;
    }

    void aLongReconnectSaysThatTheInternetIsBlocked()
    {
        QFETCH(DockerContainer, container);
        QFETCH(bool, isKillSwitchOn);
        QFETCH(bool, isShown);
        App app(m_settings, container);
        app.appSettings.setKillSwitchEnabled(isKillSwitchOn);
        app.ui.setLongReconnectTime(300);
        QSignalSpy change(&app.ui, &ConnectionUiController::longReconnectBlockedChanged);
        disconnect(&app.controller, nullptr, &app.connection, nullptr); // nothing really starts
        app.ui.openConnection();
        QCOMPARE(app.open.count(), 1);

        // A short one, then a long one that begins again in between
        app.ui.onConnectionStateChanged(Vpn::ConnectionState::Reconnecting);
        QTest::qWait(100);
        app.ui.onConnectionStateChanged(Vpn::ConnectionState::Disconnected);
        QTest::qWait(400);
        QCOMPARE(change.count(), 0);

        app.ui.onConnectionStateChanged(Vpn::ConnectionState::Reconnecting);
        QTest::qWait(200);
        app.ui.onConnectionStateChanged(Vpn::ConnectionState::Reconnecting);
        QVERIFY(!app.ui.isLongReconnectBlocked());
        QTest::qWait(200);
        QCOMPARE(app.ui.isLongReconnectBlocked(), isShown);

        QSignalSpy closeRequest(&app.controller, &ConnectionController::closeConnectionRequested);
        app.ui.toggleConnection(); // one press ends it
        QCOMPARE(closeRequest.count(), 1);
        app.ui.onConnectionStateChanged(Vpn::ConnectionState::Disconnected);
        QVERIFY(!app.ui.isLongReconnectBlocked());
        QCOMPARE(change.count(), isShown ? 2 : 0);
    }

    void aLeftTunnelBecomesABlock_data()
    {
        QTest::addColumn<DockerContainer>("container");
        QTest::newRow("OpenVPN") << DockerContainer::OpenVpn;
        QTest::newRow("IKEv2") << DockerContainer::Ipsec;
    }

    void aLeftTunnelBecomesABlock()
    {
        QFETCH(DockerContainer, container);
        App app(m_settings, container);
        app.appSettings.setKillSwitchEnabled(true);
        app.connection.isLeft = true;
        const auto connectAndWait = [&]() {
            QCOMPARE(app.controller.openConnection(app.servers.defaultServerId()), ErrorCode::NoError);
            QTRY_COMPARE(app.connection.connectionState(), Vpn::ConnectionState::Error);
        };

        // Without the block the tunnel stays, and the next request tries again.
        app.connection.canHold = false;
        connectAndWait();
        QCOMPARE(app.connection.lastError(), ErrorCode::TunnelNetworkSetupFailed);
        QCOMPARE(app.connection.steps, QStringList { "block" });
        QVERIFY(!app.ui.isTrafficBlocked());

        app.connection.canHold = true;
        app.connection.steps.clear();
        connectAndWait();
        QTRY_COMPARE(app.connection.lastError(), ErrorCode::TunnelActivationFailedTrafficBlocked);
        QCOMPARE(app.connection.steps, QStringList({ "block", "end the tunnel" })); // and no start
        QVERIFY(app.ui.isTrafficBlocked());
        QTRY_VERIFY(!app.ui.isConnectionInProgress());

        app.press(false);
        QCOMPARE(app.question.count(), 1);
        QCOMPARE(app.prepare.count(), 0);
        QVERIFY(app.ui.isTrafficBlocked());

        app.ui.connectAnyway();
        QTRY_VERIFY(!app.ui.isTrafficBlocked());
        QTRY_COMPARE(app.prepare.count(), container == DockerContainer::OpenVpn ? 1 : 0); // no IKEv2 on Linux
    }

    // "Stay" calls nothing, so the state after the question is also what it leaves.
    void closingAsksWhileTheInternetIsBlocked()
    {
        App app(m_settings, DockerContainer::Xray);
        QSignalSpy closeQuestion(&app.ui, &ConnectionUiController::closeQuestionRequested);
        QSignalSpy close(&app.ui, &ConnectionUiController::closeApplicationRequested);

        app.ui.closeApplication();
        QCOMPARE(closeQuestion.count(), 0);
        QCOMPARE(close.count(), 1);

        app.block();
        for (int i = 1; i <= 2; ++i) {
            app.ui.closeApplication();
            QTest::qWait(100);
            QCOMPARE(closeQuestion.count(), i);
            QCOMPARE(close.count(), 1);
            QVERIFY(app.isUntouched());
        }

        app.ui.closeAnyway();
        QCOMPARE(closeQuestion.count(), 2);
        QCOMPARE(close.count(), 2);

        app.ui.closeConnection();
        QTRY_VERIFY(!app.ui.isTrafficBlocked());
        app.ui.closeApplication();
        QCOMPARE(closeQuestion.count(), 2);
        QCOMPARE(close.count(), 3);
    }

    void noQuestion_data()
    {
        QTest::addColumn<DockerContainer>("container");
        QTest::addColumn<bool>("isBlocked");
        QTest::addColumn<bool>("isStrict");
        QTest::newRow("OpenVPN, not blocked") << DockerContainer::OpenVpn << false << false;
        QTest::newRow("OpenVPN, strict kill switch") << DockerContainer::OpenVpn << true << true;
        QTest::newRow("WireGuard") << DockerContainer::WireGuard << true << false;
        QTest::newRow("AmneziaWG") << DockerContainer::Awg2 << true << false;
        QTest::newRow("XRay") << DockerContainer::Xray << true << false;
        QTest::newRow("DNS tunnel") << DockerContainer::Dnstt << true << false;
    }

    void noQuestion()
    {
        QFETCH(DockerContainer, container);
        QFETCH(bool, isBlocked);
        QFETCH(bool, isStrict);
        App app(m_settings, container);
        app.appSettings.setStrictKillSwitchEnabled(isStrict);
        if (isBlocked) {
            app.block();
        }

        app.press(true); // the button would refuse the DNS tunnel on Linux
        QCOMPARE(app.question.count(), 0);
        QCOMPARE(app.open.count(), 1);
        QCOMPARE(app.ui.isTrafficBlocked(), isBlocked);
    }

    void aBlockThatCannotBeTakenOverStays_data()
    {
        QTest::addColumn<bool>("canKeepBlock");
        // The new connection asks the background service for the block, and the service is not there.
        QTest::newRow("the new connection cannot take it") << true;
        QTest::newRow("the lost connection cannot leave it") << false;
    }

    void aBlockThatCannotBeTakenOverStays()
    {
        QFETCH(bool, canKeepBlock);
        App app(m_settings, DockerContainer::Xray);
        app.lost->canKeepBlock = canKeepBlock;
        app.block();

        QCOMPARE(app.controller.openConnection(app.servers.defaultServerId()), ErrorCode::NoError);
        QTRY_COMPARE(app.connection.connectionState(), Vpn::ConnectionState::Error);
        QCOMPARE(app.connection.lastError(), ErrorCode::TunnelActivationFailedTrafficBlocked);
        QCOMPARE(app.lost->openings, 0);
        QVERIFY(app.ui.isTrafficBlocked());

        app.ui.closeConnection();
        QTRY_VERIFY(!app.ui.isTrafficBlocked());
        QTRY_VERIFY(!app.ui.isConnectionInProgress());
    }
};

QTEST_MAIN(TestBlockedConnect)
#include "testBlockedConnect.moc"
