#include <QFile>
#include <QJsonDocument>
#include <QJsonObject>
#include <QSignalSpy>
#include <QTest>
#include <QUuid>

#include "utils/testCoreController.h"
#include "core/models/serverDescription.h"
#include "secureQSettings.h"
#include "utils/testUtils.h"
#include "vpnConnection.h"

using namespace amnezia;
using namespace amnezia::test;

// CoCo: writes the settings backup that BackupExportImportTest restores (BACKUP_PATH), from an app that holds real
// servers and changed settings. A separate program, so the restore starts from an app that has never seen the data.
class TestBackupFixture : public QObject
{
    Q_OBJECT

private:
    TestCoreController *m_coreController = nullptr;
    SecureQSettings *m_settings = nullptr;

private slots:
    void initTestCase()
    {
        const QString testOrg = "AmneziaVPN-Test-" + QUuid::createUuid().toString();
        m_settings = new SecureQSettings(testOrg, "amnezia-client", nullptr, false);
        auto vpnConnection = QSharedPointer<VpnConnection>::create(nullptr, nullptr);
        m_coreController = new TestCoreController(vpnConnection, m_settings, nullptr, this);
    }

    void cleanupTestCase()
    {
        m_settings->clearSettings();
        delete m_coreController;
        delete m_settings;
    }

    void writeBackup()
    {
        const QString path = getEnvValue("BACKUP_PATH");
        if (path.isEmpty()) {
            QSKIP("Set BACKUP_PATH");
        }

        const QStringList variables { "THIRD_PARTY_AWG_VPN_KEY", "THIRD_PARTY_XRAY_VPN_KEY", "THIRD_PARTY_WIRE_GUARD_VPN_KEY",
                                      "THIRD_PARTY_OPEN_VPN_KEY", "SELF_HOSTED_ADMIN_EXPORT_ROUND_TRIP_VPN_KEY" };
        for (const QString &variable : variables) {
            const QString key = getEnvValue(variable);
            if (!isEnvValueConfigured(key)) {
                QSKIP(qPrintable("Set " + variable));
            }
            const auto result = m_coreController->m_importCoreController->extractConfigFromData(key);
            QVERIFY2(result.errorCode == ErrorCode::NoError, qPrintable(variable + " should be imported"));
            m_coreController->m_importCoreController->importConfig(result.config);
        }
        QCOMPARE(m_coreController->m_serversRepository->serversCount(), static_cast<int>(variables.size()));

        m_coreController->m_settingsUiController->setPrimaryDns("9.9.9.9");
        m_coreController->m_settingsUiController->setSecondaryDns("149.112.112.112");
        m_coreController->m_allowedDnsController->addDnsList({ "1.1.1.1", "1.0.0.1" }, true);
        m_coreController->m_ipSplitTunnelingController->addSites({ { "example.com", { "192.0.2.1" } } }, true);

        const QByteArray backup = m_coreController->m_settingsController->backupAppConfig();
        const QJsonObject json = QJsonDocument::fromJson(backup).object();
        QVERIFY2(json.contains("Servers/serversList"), "The backup should hold the servers");

        QFile file(path);
        QVERIFY2(file.open(QIODevice::WriteOnly | QIODevice::Truncate), "BACKUP_PATH should be writable");
        QCOMPARE(file.write(backup), static_cast<qint64>(backup.size()));
    }
};

QTEST_MAIN(TestBackupFixture)
#include "testBackupFixture.moc"
