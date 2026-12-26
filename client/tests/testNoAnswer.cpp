#include <QFile>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLocalServer>
#include <QLocalSocket>
#include <QTest>

#include "core/protocols/wireGuardProtocol.h"
#include "ui/utils/notificationHandler.h"

using namespace amnezia;

// What the user is told when a WireGuard server does not answer.
class FakeNotifications : public NotificationHandler
{
public:
    FakeNotifications() : NotificationHandler(nullptr) { }

    QStringList messages;

protected:
    void notify(Message, const QString &, const QString &message, int) override { messages.append(message); }
};

class TestNoAnswer : public QObject
{
    Q_OBJECT

private:
    // Where the app looks for the background service on Linux when none is installed.
    const QString m_path = "/tmp/amneziavpn.socket";
    QLocalServer m_service;
    QLocalSocket *m_app = nullptr;

    void send(const QJsonObject &message)
    {
        m_app->write(QJsonDocument(message).toJson(QJsonDocument::Compact) + '\n');
    }

private slots:
    void initTestCase()
    {
        if (QFile::exists("/var/run/amneziavpn/daemon.socket")) {
            QFAIL("A real background service is running");
        }
        QLocalServer::removeServer(m_path);
        QVERIFY2(m_service.listen(m_path), qPrintable(m_service.errorString()));
    }

    void theErrorSaysWhatHappenedToTheInternet_data()
    {
        QTest::addColumn<bool>("wasConnected");
        QTest::addColumn<bool>("trafficBlocked");
        QTest::addColumn<int>("error");
        QTest::newRow("first connection") << false << false << int(ErrorCode::TunnelNoAnswer);
        QTest::newRow("lost, kill switch off") << true << false << int(ErrorCode::TunnelLostNoAnswer);
        QTest::newRow("lost, kill switch on") << true << true << int(ErrorCode::TunnelNoAnswerTrafficBlocked);
    }

    void theErrorSaysWhatHappenedToTheInternet()
    {
        QFETCH(bool, wasConnected);
        QFETCH(bool, trafficBlocked);
        QFETCH(int, error);

        WireguardProtocol protocol { QJsonObject() };
        QVERIFY(m_service.waitForNewConnection(5000));
        m_app = m_service.nextPendingConnection();
        send({ { "type", "status" }, { "connected", false } });
        if (wasConnected) {
            send({ { "type", "connected" }, { "pubkey", "key" } });
            QTRY_COMPARE(protocol.connectionState(), Vpn::ConnectionState::Connected);
        }

        send({ { "type", "activationFailed" }, { "trafficBlocked", trafficBlocked }, { "noAnswer", true } });

        QTRY_COMPARE(protocol.connectionState(), Vpn::ConnectionState::Error);
        QCOMPARE(int(protocol.lastError()), error);
    }

    // The order of the app: connected, the error, and the "Disconnected" that the user interface sends after it.
    void aLostConnectionIsNotifiedOnce()
    {
        FakeNotifications notifications;
        notifications.setConnectionState(Vpn::ConnectionState::Connected);
        notifications.messages.clear();

        notifications.onConnectionError(ErrorCode::TunnelLostNoAnswer);
        notifications.setConnectionState(Vpn::ConnectionState::Disconnected);

        QCOMPARE(notifications.messages,
                 QStringList { "The VPN connection was lost and the server did not answer. The VPN no longer protects your internet traffic. Connect again, or try another connection method or server." });
    }

    void theEndOfTheServiceIsNotifiedOnce()
    {
        for (const ErrorCode error : { ErrorCode::ServiceStopped, ErrorCode::ServiceStoppedKillSwitchOn }) {
            FakeNotifications notifications;
            notifications.setConnectionState(Vpn::ConnectionState::Connected);
            notifications.messages.clear();

            notifications.onConnectionError(error);
            notifications.setConnectionState(Vpn::ConnectionState::Disconnected);

            QCOMPARE(notifications.messages.size(), 1);
            QVERIFY(notifications.messages.first().startsWith("CoCo VPN's background service stopped unexpectedly"));
            QCOMPARE(notifications.messages.first().contains("KillSwitch"), error == ErrorCode::ServiceStoppedKillSwitchOn);
        }
    }

    void aFailedFirstConnectionIsNotNotified()
    {
        FakeNotifications notifications;

        notifications.onConnectionError(ErrorCode::TunnelNoAnswer);
        notifications.setConnectionState(Vpn::ConnectionState::Disconnected);

        QVERIFY(notifications.messages.isEmpty());
    }
};

QTEST_GUILESS_MAIN(TestNoAnswer)
#include "testNoAnswer.moc"
