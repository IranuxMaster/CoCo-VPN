#include <QTest>

#include "core/protocols/retryFor.h"

// OpenVPN on Windows: the address of the network adapter can come a moment after "connected".
class TestRetryFor : public QObject
{
    Q_OBJECT

private slots:
    void aStepThatWorksEndsAtOnce()
    {
        RetryFor retry { 3000, 200 };
        int tries = 0;
        QList<bool> ends;
        retry.start([&] { ++tries; return true; }, [&](bool isDone) { ends << isDone; });
        QCOMPARE(tries, 1);
        QCOMPARE(ends, QList<bool> { true });
        QVERIFY(!retry.isWaiting());
    }

    void aStepThatWorksLaterIsNotAFailure()
    {
        RetryFor retry { 5000, 5 };
        int tries = 0;
        QList<bool> ends;
        retry.start([&] { return ++tries == 4; }, [&](bool isDone) { ends << isDone; });
        QVERIFY(ends.isEmpty());
        QTRY_COMPARE(ends, QList<bool> { true });
        QTest::qWait(50);
        QCOMPARE(tries, 4);
        QCOMPARE(ends.size(), 1);
    }

    void aStepThatNeverWorksFailsOnceAfterTheTime()
    {
        RetryFor retry { 100, 10 };
        int tries = 0;
        QList<bool> ends;
        QElapsedTimer clock;
        clock.start();
        retry.start([&] { ++tries; return false; }, [&](bool isDone) { ends << isDone; });
        QTRY_COMPARE(ends, QList<bool> { false });
        QVERIFY(clock.elapsed() >= 100);
        QVERIFY(tries > 1);
        const int triesAtEnd = tries;
        QTest::qWait(50);
        QCOMPARE(tries, triesAtEnd);
        QCOMPARE(ends.size(), 1);
    }

    void aStopEndsItWithoutAResult()
    {
        RetryFor retry { 100, 5 };
        int tries = 0;
        QList<bool> ends;
        retry.start([&] { ++tries; return false; }, [&](bool isDone) { ends << isDone; });
        QVERIFY(retry.isWaiting());
        retry.stop();
        QTest::qWait(150);
        QCOMPARE(tries, 1);
        QVERIFY(ends.isEmpty());
    }

    void aStopDuringTheStepCounts()
    {
        RetryFor retry { 100, 5 };
        QList<bool> ends;
        retry.start([&] { retry.stop(); return true; }, [&](bool isDone) { ends << isDone; });
        QTest::qWait(150);
        QVERIFY(ends.isEmpty());
    }
};

QTEST_GUILESS_MAIN(TestRetryFor)
#include "testRetryFor.moc"
