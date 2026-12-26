#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QQuickItem>
#include <QQuickWindow>
#include <QTemporaryDir>
#include <QTest>

#include "amneziaApplication.h"
#include "ui/controllers/allowedDnsUiController.h"
#include "ui/controllers/languageUiController.h"
#include "ui/controllers/qml/pageController.h"
#include "ui/controllers/settingsUiController.h"
#include "version.h"

// The page of the allowed DNS servers after a restored backup, in the real window. Settings go to a temporary folder, and
// there is no background service.
class TestAllowedDnsPage : public QObject
{
    Q_OBJECT

    template<typename T>
    static T *controller(const char *name)
    {
        return qobject_cast<T *>(amnApp->qmlEngine()->rootContext()->contextProperty(name).value<QObject *>());
    }

    static QList<QQuickItem *> visibleItems(QQuickItem *parent)
    {
        QList<QQuickItem *> items;
        for (QQuickItem *item : parent->childItems()) {
            if (item->isVisible()) {
                items << item << visibleItems(item);
            }
        }
        return items;
    }

    // The visible item on the page with this value of the property
    QQuickItem *itemWith(const char *property, const QString &value) const
    {
        for (QQuickItem *item : visibleItems(m_window->contentItem())) {
            if (item->property(property).toString() == value) {
                return item;
            }
        }
        return nullptr;
    }

    QQuickItem *notice() const { return itemWith("objectName", "listFromBackupNotice"); }

    void openPage() const
    {
        emit controller<PageController>("PageController")->goToPage(PageLoader::PageEnum::PageSettingsKillSwitchExceptions, false);
        QTRY_VERIFY(itemWith("objectName",
                             QString(APP_QML_PAGES_PREFIX) + QStringLiteral("PageSettingsKillSwitchExceptions.qml")));
    }

    QQuickWindow *m_window = nullptr;

private slots:
    void initTestCase()
    {
        m_window = qobject_cast<QQuickWindow *>(amnApp->qmlEngine()->rootObjects().value(0));
        QVERIFY(m_window);
        m_window->show();
        m_window->requestActivate();
        QVERIFY(QTest::qWaitForWindowActive(m_window));
        m_window->resize(m_window->minimumSize());
    }

    void saysThatTheListCameFromTheBackup_data()
    {
        QTest::addColumn<LanguageSettings::AvailableLanguageEnum>("language");
        QTest::addColumn<QString>("text");
        QTest::newRow("English") << LanguageSettings::AvailableLanguageEnum::English
                                 << "This list came from the backup you restored. Requests to these servers can go outside the VPN.";
        QTest::newRow("Persian") << LanguageSettings::AvailableLanguageEnum::Persian
                                 << "این فهرست از فایل پشتیبانی که بازیابی کردید آمده است. درخواست‌ها به این سرورها می‌توانند بیرون از "
                                    "\u2066VPN\u2069 بروند.";
    }

    void saysThatTheListCameFromTheBackup()
    {
        QFETCH(LanguageSettings::AvailableLanguageEnum, language);
        QFETCH(QString, text);
        controller<LanguageUiController>("LanguageUiController")->changeLanguage(language);
        auto *list = controller<AllowedDnsUiController>("AllowedDnsController");
        while (controller<AllowedDnsModel>("AllowedDnsModel")->rowCount() > 0) {
            list->removeDns(0);
        }
        list->addDns("192.0.2.1");
        openPage();
        QTRY_VERIFY(itemWith("text", "192.0.2.1"));
        QVERIFY(!notice());

        const QJsonObject backup { { "Conf/allowedDnsServers", QJsonArray { "198.51.100.1", "198.51.100.2" } } };
        controller<SettingsUiController>("SettingsController")->restoreAppConfigFromData(QJsonDocument(backup).toJson());
        QTRY_VERIFY(!itemWith("text", "192.0.2.1")); // the app goes to its first page
        openPage();
        QTRY_VERIFY(itemWith("text", "198.51.100.1"));
        QVERIFY(itemWith("text", "198.51.100.2"));
        QVERIFY(!itemWith("text", "192.0.2.1"));
        QVERIFY(notice());
        QCOMPARE(notice()->property("textString").toString(), text);
        QTest::qWait(500);
        QVERIFY(notice()->mapToScene({}).x() >= 0);
        QVERIFY(notice()->mapToScene({ notice()->width(), 0 }).x() <= m_window->width());
        if (qEnvironmentVariableIsSet("COCO_TEST_PICTURES")) {
            m_window->grabWindow().save(qEnvironmentVariable("COCO_TEST_PICTURES") + "/" + QTest::currentDataTag() + ".png");
        }

        list->removeDns(0);
        QTRY_VERIFY(!itemWith("text", "198.51.100.1"));
        QVERIFY(itemWith("text", "198.51.100.2"));
        QVERIFY(!notice());
    }
};

int main(int argc, char *argv[])
{
    QTemporaryDir folder;
    for (const char *name : { "HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME" }) {
        qputenv(name, folder.path().toUtf8());
    }

    AmneziaApplication app(argc, argv);
    app.registerTypes();
    app.setApplicationName(APPLICATION_NAME);
    app.setOrganizationName(ORGANIZATION_NAME);
    app.loadFonts();
    app.init();

    TestAllowedDnsPage test;
    QTEST_SET_MAIN_SOURCE_PATH
    return QTest::qExec(&test, argc, argv);
}

#include "testAllowedDnsPage.moc"
