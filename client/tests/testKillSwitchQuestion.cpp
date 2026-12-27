#include <QCloseEvent>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QQuickItem>
#include <QQuickWindow>
#include <QSignalSpy>
#include <QTemporaryDir>
#include <QTest>

#include "amneziaApplication.h"
#include "core/controllers/connectionController.h"
#include "ui/controllers/connectionUiController.h"
#include "ui/controllers/languageUiController.h"
#include "ui/controllers/qml/pageController.h"
#include "ui/controllers/settingsUiController.h"
#include "ui/utils/notificationHandler.h"
#include "version.h"

// The questions before the kill switch is turned off and before the app is closed while the internet is blocked, in the
// real window with the real page, question and translations. Settings go to a temporary folder, and there is no
// background service.
class TestKillSwitchQuestion : public QObject
{
    Q_OBJECT

    struct Texts
    {
        QString title;
        QString text;
        QString keep;
        QString turnOff;
    };

    static Texts textsOf(LanguageSettings::AvailableLanguageEnum language)
    {
        if (language == LanguageSettings::AvailableLanguageEnum::Persian) {
            return { "قطع اضطراری اینترنت خاموش شود؟",
                     "وقتی «قطع اضطراری اینترنت» خاموش است، شرکت اینترنت شما می‌تواند نام سایت‌هایی را که باز می‌کنید ببیند، "
                     "حتی وقتی \u2066VPN\u2069 وصل است.",
                     "روشن بماند", "خاموش شود" };
        }
        return { "Turn KillSwitch off?",
                 "While KillSwitch is off, your internet provider can see the names of the sites you open, even when the VPN is "
                 "connected.",
                 "Keep it on", "Turn off" };
    }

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

    // The visible item with this property, and with this value of it if one is given
    static QQuickItem *itemWith(QQuickItem *parent, const char *property, const QVariant &value = {})
    {
        for (QQuickItem *item : visibleItems(parent)) {
            if (item->property(property).isValid() && (!value.isValid() || item->property(property) == value)) {
                return item;
            }
        }
        return nullptr;
    }

    QQuickItem *page() const
    {
        return itemWith(m_window->contentItem(), "objectName",
                        QString(APP_QML_PAGES_PREFIX) + QStringLiteral("PageSettingsKillSwitch.qml"));
    }
    QQuickItem *killSwitch() const { return itemWith(page(), "checkedIndicatorColor"); }
    QQuickItem *warning() const { return itemWith(page(), "objectName", "killSwitchOffWarning"); }
    QQuickItem *question() const { return itemWith(m_window->contentItem(), "yesButtonText"); }
    QQuickItem *button(const QString &text) const { return itemWith(question(), "text", text); }
    bool isAsked() const { return question()->property("isOpened").toBool(); }

    void click(QQuickItem *item) const
    {
        QVERIFY(item);
        QTest::mouseClick(m_window, Qt::LeftButton, {}, item->mapToScene(item->boundingRect().center()).toPoint());
    }

    // Presses the switch and waits until the question stands still
    void pressAndWaitForQuestion() const
    {
        click(killSwitch());
        QVERIFY2(killSwitch()->property("checked").toBool(), "The switch should not move before the answer");
        QTRY_VERIFY(isAsked());
        QTest::qWait(settleMs);
        QVERIFY(m_settings->isKillSwitchEnabled());
        QVERIFY(killSwitch()->property("checked").toBool());
        QVERIFY(!warning());
    }

    // Each of these is the safe answer.
    void giveAnswer(const QString &answer) const
    {
        if (answer == "the button") {
            click(m_window->activeFocusItem());
        } else if (answer == "Enter") {
            QTest::keyClick(m_window, Qt::Key_Return);
        } else if (answer == "Escape") {
            QTest::keyClick(m_window, Qt::Key_Escape);
        } else {
            QTest::mouseClick(m_window, Qt::LeftButton, {}, { m_window->width() / 2, 20 });
        }
    }

    static Texts closeTextsOf(LanguageSettings::AvailableLanguageEnum language)
    {
        if (language == LanguageSettings::AvailableLanguageEnum::Persian) {
            return { "\u2066CoCo VPN\u2069 بسته شود؟",
                     "«قطع اضطراری اینترنت» اینترنت شما را بسته است. اگر \u2066CoCo VPN\u2069 را ببندید، اینترنت شما بدون "
                     "\u2066VPN\u2069 باز می‌شود.",
                     "می‌مانم", "بستن و باز کردن اینترنت" };
        }
        return { "Close CoCo VPN?",
                 "Your internet is blocked by KillSwitch. If you close CoCo VPN, your internet opens without the VPN.", "Stay",
                 "Close and open the internet" };
    }

    // As after a failed connection
    void setBlocked(bool isBlocked) const
    {
        auto *connections = m_connection->parent()->findChild<ConnectionController *>();
        QVERIFY(connections);
        emit connections->trafficBlockedChanged(isBlocked);
        QCOMPARE(m_connection->isTrafficBlocked(), isBlocked);
    }

    // "Quit" in the tray menu
    void quitFromTray() const
    {
        auto *tray = m_connection->parent()->findChild<NotificationHandler *>();
        QVERIFY(tray);
        emit tray->closeApplicationRequested();
    }

    static constexpr int settleMs = 400; // the drawer moves for 200 ms

    QQuickWindow *m_window = nullptr;
    SettingsUiController *m_settings = nullptr;
    ConnectionUiController *m_connection = nullptr;

private slots:
    void initTestCase()
    {
        m_window = qobject_cast<QQuickWindow *>(amnApp->qmlEngine()->rootObjects().value(0));
        QVERIFY(m_window);
        m_settings = controller<SettingsUiController>("SettingsController");
        QVERIFY(m_settings);
        m_connection = controller<ConnectionUiController>("ConnectionController");
        QVERIFY(m_connection);
        m_window->show();
        m_window->requestActivate();
        QVERIFY(QTest::qWaitForWindowActive(m_window));
        m_window->resize(m_window->minimumSize());

        emit controller<PageController>("PageController")->goToPage(PageLoader::PageEnum::PageSettingsKillSwitch, false);
        QTRY_VERIFY(page());
        QTRY_VERIFY(killSwitch());
        QTest::qWait(settleMs);
    }

    void init()
    {
        m_settings->toggleKillSwitch(true);
        QVERIFY(killSwitch()->property("checked").toBool());
    }

    void cleanup()
    {
        if (isAsked()) {
            QMetaObject::invokeMethod(question(), "closeTriggered");
        }
        setBlocked(false);
        QTest::qWait(settleMs);
    }

    void asksEveryTime_data()
    {
        QTest::addColumn<LanguageSettings::AvailableLanguageEnum>("language");
        QTest::newRow("English") << LanguageSettings::AvailableLanguageEnum::English;
        QTest::newRow("Persian") << LanguageSettings::AvailableLanguageEnum::Persian;
    }

    void asksEveryTime()
    {
        QFETCH(LanguageSettings::AvailableLanguageEnum, language);
        controller<LanguageUiController>("LanguageUiController")->changeLanguage(language);
        const Texts texts = textsOf(language);

        for (int i = 0; i < 3; ++i) {
            pressAndWaitForQuestion();
            QCOMPARE(question()->property("headerText").toString(), texts.title);
            QCOMPARE(question()->property("descriptionText").toString(), texts.text);
            QVERIFY(button(texts.title));
            QVERIFY(button(texts.text));
            QVERIFY(button(texts.keep)->mapToScene({}).y() < button(texts.turnOff)->mapToScene({}).y());
            click(button(texts.turnOff));
            QTRY_VERIFY(!isAsked());
            QVERIFY(!m_settings->isKillSwitchEnabled());
            QVERIFY(!killSwitch()->property("checked").toBool());
            QVERIFY(warning());
            QCOMPARE(warning()->property("textString").toString(), texts.text);
            QTest::qWait(settleMs);

            // Turning it on asks nothing.
            click(killSwitch());
            QVERIFY(m_settings->isKillSwitchEnabled());
            QVERIFY(killSwitch()->property("checked").toBool());
            QVERIFY(!isAsked());
            QVERIFY(!warning());
            QTest::qWait(settleMs);
        }
    }

    void staysOnUnlessTurnedOff_data()
    {
        QTest::addColumn<QString>("answer");
        for (const char *answer : { "the button", "Enter", "Escape", "a click outside" }) {
            QTest::newRow(answer) << QString(answer);
        }
    }

    void staysOnUnlessTurnedOff()
    {
        QFETCH(QString, answer);
        controller<LanguageUiController>("LanguageUiController")->changeLanguage(LanguageSettings::AvailableLanguageEnum::English);
        const Texts texts = textsOf(LanguageSettings::AvailableLanguageEnum::English);

        for (int i = 0; i < 2; ++i) {
            pressAndWaitForQuestion();
            QCOMPARE(m_window->activeFocusItem(), itemWith(question(), "clickedFunc"));
            QCOMPARE(m_window->activeFocusItem()->property("text").toString(), texts.keep);
            giveAnswer(answer);
            QTRY_VERIFY(!isAsked());
            QTest::qWait(settleMs);
            QVERIFY(page());
            QVERIFY(m_settings->isKillSwitchEnabled());
            QVERIFY(killSwitch()->property("checked").toBool());
            QVERIFY(!warning());
        }
    }

    void theKeyboardAsksToo()
    {
        killSwitch()->forceActiveFocus();
        QTest::keyClick(m_window, Qt::Key_Space);
        QVERIFY(killSwitch()->property("checked").toBool());
        QTRY_VERIFY(isAsked());
        QVERIFY(m_settings->isKillSwitchEnabled());
    }

    void closingAsksWhileBlocked_data() { asksEveryTime_data(); }

    void closingAsksWhileBlocked()
    {
        QFETCH(LanguageSettings::AvailableLanguageEnum, language);
        controller<LanguageUiController>("LanguageUiController")->changeLanguage(language);
        const Texts texts = closeTextsOf(language);
        QSignalSpy close(m_connection, &ConnectionUiController::closeApplicationRequested);
        setBlocked(true);

        // Twice in a row, and with the window hidden
        m_window->hide();
        QTest::qWait(settleMs);
        quitFromTray();
        quitFromTray();
        QTRY_VERIFY(m_window->isVisible() && m_window->isActive());
        QTRY_VERIFY(isAsked());
        quitFromTray();
        QTest::qWait(settleMs);
        QVERIFY(isAsked());
        QCOMPARE(question()->property("headerText").toString(), texts.title);
        QCOMPARE(question()->property("descriptionText").toString(), texts.text);
        QVERIFY(button(texts.keep)->mapToScene({}).y() < button(texts.turnOff)->mapToScene({}).y());
        QCOMPARE(close.count(), 0);

        click(button(texts.turnOff));
        QTRY_VERIFY(!isAsked());
        QCOMPARE(close.count(), 1);
        m_window->show(); // the test goes on after the app has closed its window
        QVERIFY(QTest::qWaitForWindowActive(m_window));
    }

    void stayingChangesNothing_data() { staysOnUnlessTurnedOff_data(); }

    void stayingChangesNothing()
    {
        QFETCH(QString, answer);
        controller<LanguageUiController>("LanguageUiController")->changeLanguage(LanguageSettings::AvailableLanguageEnum::English);
        const Texts texts = closeTextsOf(LanguageSettings::AvailableLanguageEnum::English);
        QSignalSpy close(m_connection, &ConnectionUiController::closeApplicationRequested);
        setBlocked(true);

        for (int i = 0; i < 2; ++i) {
            if (i == 0) {
                quitFromTray();
            } else {
                amnApp->forceQuit(); // "Close window" in the taskbar
            }
            QTRY_VERIFY(isAsked());
            QTest::qWait(settleMs);
            QCOMPARE(m_window->activeFocusItem(), itemWith(question(), "clickedFunc"));
            QCOMPARE(m_window->activeFocusItem()->property("text").toString(), texts.keep);
            giveAnswer(answer);
            QTRY_VERIFY(!isAsked());
            QTest::qWait(settleMs);
            QCOMPARE(close.count(), 0);
            QVERIFY(m_window->isVisible());
            QVERIFY(page());
            QVERIFY(m_connection->isTrafficBlocked());
        }
    }

    // On Windows the close event of the same request came after forceQuit and hid the window with the question in it.
    // osSignalHandler.cpp keeps the request from Qt now. Should such an event come all the same, nothing closes, and the
    // question is there when the user opens the window.
    void aCloseEventAfterTheQuestionClosesNothing()
    {
        QSignalSpy close(m_connection, &ConnectionUiController::closeApplicationRequested);
        setBlocked(true);

        QMetaObject::invokeMethod(amnApp, "forceQuit", Qt::QueuedConnection);
        QCoreApplication::postEvent(m_window, new QCloseEvent);
        QTRY_VERIFY(!m_window->isVisible());
        QTest::qWait(settleMs);
        QVERIFY(!m_window->isVisible());
        QCOMPARE(close.count(), 0);
        QVERIFY(m_connection->isTrafficBlocked());

        emit controller<PageController>("PageController")->raiseMainWindow(); // a click on the tray icon
        QTRY_VERIFY(m_window->isVisible() && isAsked());
        QTest::qWait(settleMs);
        QVERIFY(isAsked());
        giveAnswer("Escape");
        QTRY_VERIFY(!isAsked());
        QCOMPARE(close.count(), 0);
        QVERIFY(m_connection->isTrafficBlocked());
    }

    void closingAsksNothingOtherwise()
    {
        QSignalSpy close(m_connection, &ConnectionUiController::closeApplicationRequested);
        quitFromTray();
        QCOMPARE(close.count(), 1);
        QTest::qWait(settleMs);
        QVERIFY(!isAsked());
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

    TestKillSwitchQuestion test;
    QTEST_SET_MAIN_SOURCE_PATH
    return QTest::qExec(&test, argc, argv);
}

#include "testKillSwitchQuestion.moc"
