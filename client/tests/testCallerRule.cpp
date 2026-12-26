// Who may use the pipes of the Windows background service (callerrule.h).
#include <QTest>

#include "platforms/windows/daemon/callerrule.h"

using CallerRule::Caller;
using CallerRule::Decision;

class TestCallerRule : public QObject
{
    Q_OBJECT

    static Caller person(quint32 session, const QByteArray &account, bool isSessionInUse)
    {
        Caller caller;
        caller.isLocal = true;
        caller.isKnown = true;
        caller.isSessionInUse = isSessionInUse;
        caller.session = session;
        caller.account = account;
        return caller;
    }

private slots:
    void personAtThePcIsLetInWithoutAdministratorRights()
    {
        QCOMPARE(CallerRule::decide(person(1, "anna", true), {}), Decision::Allowed);
    }

    void accountInTheBackgroundIsRefused()
    {
        QCOMPARE(CallerRule::decide(person(0, "task", false), {}), Decision::OtherSession);
        QCOMPARE(CallerRule::decide(person(0, "task", false), person(1, "anna", true)), Decision::OtherSession);
    }

    void administratorAndSystemAreLetInFromAnySession()
    {
        Caller caller = person(0, "system", false);
        caller.isAdministrator = true;
        QCOMPARE(CallerRule::decide(caller, person(1, "anna", true)), Decision::Allowed);
    }

    void lastPersonIsLetInAfterSwitchingAway()
    {
        QCOMPARE(CallerRule::decide(person(1, "anna", false), person(1, "anna", true)), Decision::Allowed);
        // Another account in the same session, and the same account in the background.
        QCOMPARE(CallerRule::decide(person(1, "ben", false), person(1, "anna", true)), Decision::OtherSession);
        QCOMPARE(CallerRule::decide(person(0, "anna", false), person(1, "anna", true)), Decision::OtherSession);
    }

    void callerFromTheNetworkIsRefusedWhoeverItIs()
    {
        Caller caller = person(1, "anna", true);
        caller.isLocal = false;
        caller.isAdministrator = true;
        QCOMPARE(CallerRule::decide(caller, person(1, "anna", true)), Decision::FromNetwork);
    }

    void callerThatCannotBeReadIsRefused()
    {
        Caller caller = person(1, "anna", true);
        caller.isKnown = false;
        caller.isAdministrator = true;
        QCOMPARE(CallerRule::decide(caller, person(1, "anna", true)), Decision::Unknown);
        // Nobody was let in yet: an unread caller must not match the empty last person.
        Caller unread;
        unread.isLocal = true;
        QCOMPARE(CallerRule::decide(unread, {}), Decision::Unknown);
        unread.isKnown = true;
        QCOMPARE(CallerRule::decide(unread, {}), Decision::Unknown);
    }
};

QTEST_APPLESS_MAIN(TestCallerRule)
#include "testCallerRule.moc"
