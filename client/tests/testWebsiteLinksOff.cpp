#include <QAction>
#include <QApplication>
#include <QMenu>
#include <QTest>
#include <QUuid>

#include "secureQSettings.h"
#include "ui/utils/systemTrayNotificationHandler.h"
#include "utils/testCoreController.h"
#include "vpnConnection.h"

// The links to the CoCo website are not part of this build (core/utils/websiteLinksPolicy.h).
class TestWebsiteLinksOff : public QObject
{
    Q_OBJECT

private slots:
    void pagesHideTheLinks()
    {
        // PageSetupWizardConfigSource.qml and PageSetupWizardCredentials.qml show their links by this property.
        QVariant enabled;
        SecureQSettings settings("AmneziaVPN-Test-" + QUuid::createUuid().toString(), "amnezia-client", nullptr, false);
        {
            TestCoreController core(QSharedPointer<VpnConnection>::create(nullptr, nullptr), &settings, nullptr);
            enabled = core.m_languageUiController->property("websiteLinksEnabled");
        }
        settings.clearSettings();
        QVERIFY(enabled.isValid());
        QVERIFY(!enabled.toBool());
    }

    void trayMenuHidesTheLink()
    {
        SystemTrayNotificationHandler tray(nullptr);
        tray.onTranslationsUpdated();

        QStringList visible;
        QStringList hidden;
        for (QWidget *widget : QApplication::topLevelWidgets()) {
            if (const auto *menu = qobject_cast<QMenu *>(widget)) {
                for (const QAction *action : menu->actions()) {
                    if (!action->isSeparator()) {
                        (action->isVisible() ? visible : hidden).append(action->text());
                    }
                }
            }
        }
        QCOMPARE(hidden, QStringList { "Visit Website" });
        QVERIFY(visible.contains("Connect"));
        QCOMPARE(visible.size(), 4); // show, connect, disconnect, quit
    }
};

QTEST_MAIN(TestWebsiteLinksOff)
#include "testWebsiteLinksOff.moc"
