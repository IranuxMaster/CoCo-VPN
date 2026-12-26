#include <QFile>
#include <QJsonDocument>
#include <QJsonObject>
#include <QRemoteObjectHost>
#include <QTest>
#include <QThread>
#include <QUuid>

#include <atomic>

#include "ipc.h"
#include "rep_ipc_interface_source.h"
#include "secureQSettings.h"
#include "utils/testCoreController.h"
#include "vpnConnection.h"

using namespace amnezia;

// Stands in for the background service and counts what it is told about the strict kill switch.
class FakeService : public IpcInterfaceSimpleSource
{
public:
    FakeService()
    {
        QFile::remove(getIpcServiceUrl());
        m_host.setHostUrl(QUrl("local:" + getIpcServiceUrl()));
        m_host.enableRemoting(this);
    }

    std::atomic_int turnedOn = 0;
    std::atomic_int turnedOff = 0;

    bool refreshKillSwitch(bool enabled) override
    {
        ++(enabled ? turnedOn : turnedOff);
        return true;
    }

    int createPrivilegedProcess() override { return 0; }
    int routeAddList(const QString &, const QStringList &) override { return 0; }
    bool clearSavedRoutes() override { return true; }
    bool routeDeleteList(const QString &, const QStringList &) override { return true; }
    bool flushDns() override { return true; }
    void resetIpStack() override { }
    bool checkAndInstallDriver() override { return true; }
    QStringList getTapList() override { return {}; }
    void cleanUp() override { }
    void setLogsEnabled(bool) override { }
    void clearLogs() override { }
    bool createTun(const QString &, const QString &) override { return true; }
    bool deleteTun(const QString &) override { return true; }
    bool StartRoutingIpv6() override { return true; }
    bool StopRoutingIpv6() override { return true; }
    bool disableKillSwitch() override { return true; }
    bool disableAllTraffic() override { return true; }
    bool addKillSwitchAllowedRange(const QStringList) override { return true; }
    bool resetKillSwitchAllowedRange(const QStringList) override { return true; }
    bool allowDnsTunnel(const QString &) override { return true; }
    bool blockTraffic(bool) override { return true; }
    bool enablePeerTraffic(const QJsonObject &) override { return true; }
    bool enableKillSwitch(const QJsonObject &, int) override { return true; }
    bool updateResolvers(const QString &, const QList<QHostAddress> &) override { return true; }
    bool restoreResolvers() override { return true; }
    bool xrayStart(const QString &) override { return true; }
    bool xrayStop() override { return true; }
    bool isTunnelLeft() override { return false; }
    bool endLeftTunnel() override { return true; }
    bool startNetworkCheck(const QString &, const QString &) override { return true; }
    bool stopNetworkCheck() override { return true; }
    bool isAmneziaVpnConnected() override { return false; }
    int appSplitTunnelState() override { return 0; }

private:
    QRemoteObjectHost m_host;
};

// The settings page does not offer the strict kill switch, so nothing else may turn it on: not a backup, and not the
// settings of an earlier version, which could take it over from a backup.
class TestStrictOptionOff : public QObject
{
    Q_OBJECT

private:
    static constexpr auto strictKey = "Conf/strictKillSwitchEnabled";

    QThread m_thread; // of the service: the app waits for its answers
    QObject m_context;
    FakeService *m_service = nullptr;

    SecureQSettings m_settings { "AmneziaVPN-Test-" + QUuid::createUuid().toString(), "amnezia-client", nullptr, false };

    QSharedPointer<TestCoreController> startApp()
    {
        return QSharedPointer<TestCoreController>::create(QSharedPointer<VpnConnection>::create(nullptr, nullptr), &m_settings,
                                                          nullptr);
    }

private slots:
    void initTestCase()
    {
        m_thread.start();
        m_context.moveToThread(&m_thread);
        QMetaObject::invokeMethod(&m_context, [this]() { m_service = new FakeService; }, Qt::BlockingQueuedConnection);
    }

    void init()
    {
        m_settings.clearSettings();
        m_service->turnedOn = 0;
        m_service->turnedOff = 0;
    }

    void cleanupTestCase()
    {
        m_settings.clearSettings();
        QThread *const testThread = QThread::currentThread();
        QMetaObject::invokeMethod(&m_context, [this, testThread]() {
            delete m_service;
            m_context.moveToThread(testThread);
        }, Qt::BlockingQueuedConnection);
        m_thread.quit();
        m_thread.wait();
    }

    void aBackupDoesNotTurnItOn_data()
    {
        QTest::addColumn<bool>("isKillSwitchOn");
        QTest::addColumn<bool>("isKillSwitchOnInBackup");
        QTest::newRow("kill switch on") << true << true;
        QTest::newRow("kill switch off") << false << false;
        QTest::newRow("kill switch on, off in the backup") << true << false;
    }

    void aBackupDoesNotTurnItOn()
    {
        QFETCH(bool, isKillSwitchOn);
        QFETCH(bool, isKillSwitchOnInBackup);
        m_settings.setValue("Conf/killSwitchEnabled", isKillSwitchOn);
        const auto app = startApp();
        QJsonObject backup = QJsonDocument::fromJson(app->m_settingsController->backupAppConfig()).object();
        backup[strictKey] = true;
        backup["Conf/killSwitchEnabled"] = isKillSwitchOnInBackup;

        app->m_settingsUiController->restoreAppConfigFromData(QJsonDocument(backup).toJson());

        QVERIFY(!app->m_settingsUiController->isStrictKillSwitchEnabled());
        QCOMPARE(app->m_settingsUiController->isKillSwitchEnabled(), isKillSwitchOn);

        // The app tells the service about the option when the kill switch is turned on.
        app->m_settingsUiController->toggleKillSwitch(true);
        QTRY_COMPARE(m_service->turnedOff, 1);
        QCOMPARE(m_service->turnedOn, 0);
    }

    void theStartTurnsItOff_data()
    {
        QTest::addColumn<bool>("isKillSwitchOn");
        QTest::newRow("kill switch on") << true;
        QTest::newRow("kill switch off") << false;
    }

    void theStartTurnsItOff()
    {
        QFETCH(bool, isKillSwitchOn);
        m_settings.setValue(strictKey, true);
        m_settings.setValue("Conf/killSwitchEnabled", isKillSwitchOn);

        const auto app = startApp();

        QVERIFY(!app->m_settingsUiController->isStrictKillSwitchEnabled());
        QVERIFY(!m_settings.value(strictKey).toBool());
        QCOMPARE(app->m_settingsUiController->isKillSwitchEnabled(), isKillSwitchOn);
        QTRY_COMPARE(m_service->turnedOff, 1);
        QCOMPARE(m_service->turnedOn, 0);
    }

    void theServiceIsNotToldWithoutNeed()
    {
        const auto app = startApp();
        QTest::qWait(1500);
        QCOMPARE(m_service->turnedOff, 0);
        QCOMPARE(m_service->turnedOn, 0);
    }
};

QTEST_MAIN(TestStrictOptionOff)
#include "testStrictOptionOff.moc"
