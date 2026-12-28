#include <QJsonDocument>
#include <QJsonObject>
#include <QTest>
#include <QUuid>

#include "secureQSettings.h"
#include "utils/testCoreController.h"
#include "vpnConnection.h"

using namespace amnezia;

// Restoring a backup may turn the kill switch on, but never off: that is done only at the switch, after its question.
class TestRestoreKillSwitch : public QObject
{
    Q_OBJECT

private:
    static constexpr auto killSwitchKey = "Conf/killSwitchEnabled";

    SecureQSettings m_settings { "AmneziaVPN-Test-" + QUuid::createUuid().toString(), "amnezia-client", nullptr, false };

    QSharedPointer<TestCoreController> startApp()
    {
        return QSharedPointer<TestCoreController>::create(QSharedPointer<VpnConnection>::create(nullptr, nullptr), &m_settings,
                                                          nullptr);
    }

private slots:
    void init() { m_settings.clearSettings(); }
    void cleanupTestCase() { m_settings.clearSettings(); }

    // An invalid value stands for "not there": nobody has touched the switch, or the backup does not name it.
    void onlyTurnsItOn_data()
    {
        QTest::addColumn<QVariant>("onComputer");
        QTest::addColumn<QVariant>("inBackup");
        QTest::addColumn<QString>("platform");
        QTest::addColumn<bool>("expected");

        const QString computer = "Windows";
        QTest::newRow("on, backup on") << QVariant(true) << QVariant(true) << computer << true;
        QTest::newRow("on, backup off") << QVariant(true) << QVariant(false) << computer << true;
        QTest::newRow("on, backup without it") << QVariant(true) << QVariant() << computer << true;
        QTest::newRow("on, backup of a phone") << QVariant(true) << QVariant(false) << "Android" << true;
        QTest::newRow("off, backup on") << QVariant(false) << QVariant(true) << computer << true;
        QTest::newRow("off, backup off") << QVariant(false) << QVariant(false) << computer << false;
        QTest::newRow("off, backup without it") << QVariant(false) << QVariant() << computer << false;
        QTest::newRow("new installation, backup on") << QVariant() << QVariant(true) << computer << true;
        QTest::newRow("new installation, backup off") << QVariant() << QVariant(false) << computer << true;
        QTest::newRow("new installation, backup without it") << QVariant() << QVariant() << computer << true;
    }

    void onlyTurnsItOn()
    {
        QFETCH(QVariant, onComputer);
        QFETCH(QVariant, inBackup);
        QFETCH(QString, platform);
        QFETCH(bool, expected);

        if (onComputer.isValid()) {
            m_settings.setValue(killSwitchKey, onComputer);
        }
        {
            const auto app = startApp();
            QJsonObject backup = QJsonDocument::fromJson(app->m_settingsController->backupAppConfig()).object();
            backup["AppPlatform"] = platform;
            backup.remove(killSwitchKey);
            if (inBackup.isValid()) {
                backup[killSwitchKey] = inBackup.toBool();
            }

            app->m_settingsUiController->restoreAppConfigFromData(QJsonDocument(backup).toJson());

            QCOMPARE(app->m_settingsUiController->isKillSwitchEnabled(), expected);
        }

        QCOMPARE(startApp()->m_settingsUiController->isKillSwitchEnabled(), expected);
    }
};

QTEST_MAIN(TestRestoreKillSwitch)
#include "testRestoreKillSwitch.moc"
