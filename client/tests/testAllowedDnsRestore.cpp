#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QTemporaryFile>
#include <QTest>
#include <QUuid>

#include "secureQSettings.h"
#include "ui/models/allowedDnsModel.h"
#include "utils/testCoreController.h"
#include "vpnConnection.h"

using namespace amnezia;

// The page of the allowed DNS servers shows and edits the list in force, also after a restored backup or a reset.
class TestAllowedDnsRestore : public QObject
{
    Q_OBJECT

private:
    static constexpr auto listKey = "Conf/allowedDnsServers";
    const QStringList m_oldList { "192.0.2.1", "192.0.2.2" };
    const QStringList m_backupList { "198.51.100.1", "198.51.100.2" };

    SecureQSettings m_settings { "AmneziaVPN-Test-" + QUuid::createUuid().toString(), "amnezia-client", nullptr, false };
    QSharedPointer<TestCoreController> m_app;

    QStringList shown() const
    {
        QStringList list;
        for (int row = 0; row < m_app->m_allowedDnsModel->rowCount(); ++row) {
            list << m_app->m_allowedDnsModel->data(m_app->m_allowedDnsModel->index(row), AllowedDnsModel::IpRole).toString();
        }
        return list;
    }

    QStringList saved() const { return m_settings.value(listKey).toStringList(); }

    void restore(const QStringList *list)
    {
        QJsonObject backup = QJsonDocument::fromJson(m_app->m_settingsController->backupAppConfig()).object();
        backup.remove(listKey);
        if (list) {
            backup[listKey] = QJsonArray::fromStringList(*list);
        }
        m_app->m_settingsUiController->restoreAppConfigFromData(QJsonDocument(backup).toJson());
    }

private slots:
    void init()
    {
        m_settings.clearSettings();
        m_settings.setValue(listKey, m_oldList);
        m_app = QSharedPointer<TestCoreController>::create(QSharedPointer<VpnConnection>::create(nullptr, nullptr), &m_settings,
                                                           nullptr);
        QCOMPARE(shown(), m_oldList);
    }

    void cleanup()
    {
        m_app.reset();
        m_settings.clearSettings();
    }

    void addsToTheRestoredList()
    {
        restore(&m_backupList);
        QCOMPARE(shown(), m_backupList);
        QCOMPARE(saved(), m_backupList);
        QVERIFY(m_app->m_allowedDnsUiController->isListFromBackup());

        m_app->m_allowedDnsUiController->addDns("203.0.113.1");
        QVERIFY(!m_app->m_allowedDnsUiController->isListFromBackup());
        QCOMPARE(saved(), m_backupList + QStringList { "203.0.113.1" });
        QCOMPARE(shown(), saved());
    }

    void removesFromTheRestoredList()
    {
        restore(&m_backupList);
        m_app->m_allowedDnsUiController->removeDns(0);
        QCOMPARE(saved(), m_backupList.mid(1));
        QCOMPARE(shown(), saved());
    }

    void importsIntoTheRestoredList()
    {
        restore(&m_backupList);
        QTemporaryFile file;
        QVERIFY(file.open());
        file.write(R"(["203.0.113.1"])");
        file.close();
        m_app->m_allowedDnsUiController->importDns(file.fileName(), false);
        QCOMPARE(saved(), m_backupList + QStringList { "203.0.113.1" });
        QCOMPARE(shown(), saved());
    }

    void aBackupWithoutAListChangesNothing()
    {
        restore(nullptr);
        QCOMPARE(shown(), m_oldList);
        QCOMPARE(saved(), m_oldList);
        QVERIFY(!m_app->m_allowedDnsUiController->isListFromBackup());
    }

    void aResetEmptiesTheList()
    {
        m_app->m_settingsUiController->clearSettings();
        QCOMPARE(shown(), QStringList());
        m_app->m_allowedDnsUiController->addDns("203.0.113.1");
        QCOMPARE(saved(), QStringList { "203.0.113.1" });
        QCOMPARE(shown(), saved());
    }
};

QTEST_MAIN(TestAllowedDnsRestore)
#include "testAllowedDnsRestore.moc"
