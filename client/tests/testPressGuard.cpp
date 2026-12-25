#include <QCoreApplication>
#include <QKeyEvent>
#include <QMouseEvent>
#include <QTest>

#include "ui/utils/pressGuard.h"

// Stands in for the button: asks the guard while it handles the event.
class Button : public QObject
{
public:
    explicit Button(PressGuard &guard) : m_guard(guard) { }

    int accepted = 0;

    bool event(QEvent *event) override
    {
        if (event->type() == QEvent::MouseButtonRelease || event->type() == QEvent::KeyPress) {
            accepted += m_guard.accept();
            return true;
        }
        return QObject::event(event);
    }

private:
    PressGuard &m_guard;
};

class TestPressGuard : public QObject
{
    Q_OBJECT

private:
    static void click(Button &button, quint64 time)
    {
        QMouseEvent event(QEvent::MouseButtonRelease, QPointF(), QPointF(), Qt::LeftButton, Qt::NoButton, Qt::NoModifier);
        event.setTimestamp(time);
        QCoreApplication::sendEvent(&button, &event);
    }

private slots:
    void ignoresTheSecondClickOfADoubleClick()
    {
        PressGuard guard(qApp);
        Button button(guard);
        click(button, 10000);
        QCOMPARE(button.accepted, 1);
        click(button, 10000);
        click(button, 10499);
        QCOMPARE(button.accepted, 1);
    }

    void acceptsEveryLaterPress()
    {
        PressGuard guard(qApp);
        Button button(guard);
        click(button, 10000);
        click(button, 10500);
        click(button, 11000);
        QCOMPARE(button.accepted, 3);
    }

    // Someone who keeps clicking must still get through.
    void anIgnoredPressDoesNotStartTheTimeAgain()
    {
        PressGuard guard(qApp);
        Button button(guard);
        click(button, 10000);
        click(button, 10400);
        click(button, 10600);
        QCOMPARE(button.accepted, 2);
    }

    // The app was busy and handles both clicks at once, but the person waited in between.
    void aSlowAppStillAcceptsALaterPress()
    {
        PressGuard guard(qApp);
        Button button(guard);
        click(button, 10000);
        click(button, 10700);
        QCOMPARE(button.accepted, 2);
    }

    // The app was busy after the first click of a double click.
    void aSlowAppStillIgnoresADoubleClick()
    {
        PressGuard guard(qApp);
        Button button(guard);
        click(button, 10000);
        QTest::qWait(PressGuard::ignoredMsec + 100);
        click(button, 10200);
        QCOMPARE(button.accepted, 1);
    }

    void keysCount()
    {
        PressGuard guard(qApp);
        Button button(guard);
        QKeyEvent event(QEvent::KeyPress, Qt::Key_Return, Qt::NoModifier);
        event.setTimestamp(10000);
        QCoreApplication::sendEvent(&button, &event);
        event.setTimestamp(10300);
        QCoreApplication::sendEvent(&button, &event);
        QCOMPARE(button.accepted, 1);
        event.setTimestamp(10900);
        QCoreApplication::sendEvent(&button, &event);
        QCOMPARE(button.accepted, 2);
    }

    // A screen reader or a gamepad presses without an event, also some time after a click elsewhere.
    void aPressWithoutAnEventCountsFromNow()
    {
        PressGuard guard(qApp);
        Button button(guard);
        click(button, 10000);
        QCoreApplication::processEvents();
        QVERIFY(!guard.accept());
        QTest::qWait(PressGuard::ignoredMsec + 100);
        QVERIFY(guard.accept());
        QVERIFY(!guard.accept());
    }

    // Some events carry no time: Qt gives 0. Two of them say nothing about the time in between.
    void anEventWithoutATimeCountsFromNow()
    {
        PressGuard guard(qApp);
        Button button(guard);
        click(button, 0);
        click(button, 0);
        QCOMPARE(button.accepted, 1);
        QTest::qWait(PressGuard::ignoredMsec + 100);
        click(button, 0);
        QCOMPARE(button.accepted, 2);
        click(button, 10000);
        QCOMPARE(button.accepted, 2);
        QTest::qWait(PressGuard::ignoredMsec + 100);
        click(button, 10000);
        QCOMPARE(button.accepted, 3);
    }

    void aClockThatStartsOverDoesNotBlockTheButton()
    {
        PressGuard guard(qApp);
        Button button(guard);
        click(button, 4294967290);
        click(button, 700);
        QCOMPARE(button.accepted, 2);
    }
};

QTEST_MAIN(TestPressGuard)
#include "testPressGuard.moc"
