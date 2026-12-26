#include <QAction>
#include <QApplication>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QMenu>
#include <QSignalSpy>
#include <QTest>
#include <QUuid>

#include "core/utils/containerEnum.h"
#include "core/utils/errorCodes.h"
#include "core/utils/websiteLinksPolicy.h"
#include "secureQSettings.h"
#include "ui/controllers/qml/pageController.h"
#include "ui/controllers/selfhosted/exportUiController.h"
#include "ui/utils/systemTrayNotificationHandler.h"
#include "utils/testCoreController.h"
#include "vpnConnection.h"

// Links to the CoCo website are not part of this build (core/utils/websiteLinksPolicy.h).
class TestWebsiteLinksOff : public QObject
{
    Q_OBJECT

private:
    SecureQSettings *m_settings = nullptr;
    TestCoreController *m_core = nullptr;

    static void verifyNoLink(const QString &text)
    {
        QVERIFY(!text.isEmpty());
        QVERIFY(!text.contains("iranux.site", Qt::CaseInsensitive));
        QVERIFY(!text.contains("دانلود CoCo VPN"));
        QVERIFY(!text.contains("<!--website"));
        QVERIFY(!text.contains("<!--/website"));
    }

private slots:
    void initTestCase()
    {
        m_settings = new SecureQSettings("AmneziaVPN-Test-" + QUuid::createUuid().toString(), "amnezia-client", nullptr, false);
        m_core = new TestCoreController(QSharedPointer<VpnConnection>::create(nullptr, nullptr), m_settings, nullptr);
    }

    void cleanupTestCase()
    {
        delete m_core;
        m_settings->clearSettings();
        delete m_settings;
    }

    void markedPartsFollowTheSwitch()
    {
        const QString text = "a<!--website-->\nb<!--/website-->c<!--website-->d<!--/website-->";
        QCOMPARE(websiteLinksPolicy::resolve(text, true), QString("a\nbcd"));
        QCOMPARE(websiteLinksPolicy::resolve(text, false), QString("ac"));
        QVERIFY(!websiteLinksPolicy::isEnabled);
    }

    void pagesHideTheLinks()
    {
        // The pages show their links by this property.
        const QVariant enabled = m_core->m_languageUiController->property("websiteLinksEnabled");
        QVERIFY(enabled.isValid());
        QVERIFY(!enabled.toBool());

        // An error message is plain text, not a link to the documentation.
        PageController pages(m_core->m_serversController, m_core->m_settingsController);
        QSignalSpy shown(&pages, qOverload<const QString &>(&PageController::showErrorMessage));
        emit pages.showErrorMessage(amnezia::ErrorCode::InternalError);
        QCOMPARE(shown.count(), 1);
        const QString message = shown.first().first().toString();
        QVERIFY(message.startsWith("ErrorCode: "));
        QVERIFY(!message.contains("<a"));
    }

    void sharedAccountsHaveNoLink()
    {
        using amnezia::DockerContainer;
        QJsonArray methods;
        for (const DockerContainer container : { DockerContainer::Awg, DockerContainer::WireGuard, DockerContainer::OpenVpn,
                                                 DockerContainer::Xray, DockerContainer::Ipsec, DockerContainer::None }) {
            methods.append(QJsonObject { { "container", static_cast<int>(container) }, { "name", "Method" }, { "config", "made-up" } });
        }
        const QJsonObject group { { "id", "g1" }, { "name", "Account" }, { "serverName", "Server" }, { "methods", methods } };
        m_settings->setValue("Sharing/accountGroups", QJsonDocument(QJsonArray { group }).toJson(QJsonDocument::Compact));
        ExportUiController sharing(m_core->m_exportController, m_settings, m_core->m_serversRepository);

        const QVariantList accounts { QString("g1") };
        const QString html = sharing.renderAccountsWithTemplates(accounts, {}, true);
        QCOMPARE(html.count("<article class=\"account\""), methods.size());
        QCOMPARE(html.count("<h3>اتصال با CoCo VPN در ویندوز</h3>"), methods.size()); // the guides are there
        QVERIFY(html.contains("<footer"));
        verifyNoLink(html);
        const QString text = sharing.renderAccountsWithTemplates(accounts, {}, false);
        verifyNoLink(text);
        QCOMPARE(text.count("فایل نصب را از کسی که این حساب را به شما داده است بگیرید"), methods.size());

        const QVariantList templates = sharing.shareTemplates();
        QVERIFY(!templates.isEmpty());
        for (const QVariant &item : templates) {
            verifyNoLink(item.toMap().value("body").toString());
            verifyNoLink(sharing.renderShareTemplatePreview(item.toMap().value("id").toString()));
        }
    }

    void trayMenuHidesTheLink()
    {
        // The app has one tray handler at a time, and the core has its own.
        delete m_core;
        m_core = nullptr;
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
