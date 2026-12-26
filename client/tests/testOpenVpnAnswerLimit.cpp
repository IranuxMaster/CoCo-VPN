#include <QElapsedTimer>
#include <QSignalSpy>
#include <QTest>

#include "core/protocols/openVpnAnswerLimit.h"

// How long the first OpenVPN connection waits for a server.
class TestOpenVpnAnswerLimit : public QObject
{
    Q_OBJECT

private:
    // One second of the real limit is 5 ms here, so a try takes 300 ms.
    static OpenVpnAnswerLimit::Times fastTimes()
    {
        OpenVpnAnswerLimit::Times times;
        times.secondMsec = 5;
        return times;
    }

    static QString state(const char *name) { return QString(">STATE:1766700000,%1,,,,,,").arg(name); }

private slots:
    void theTimeFollowsTheConfig_data()
    {
        QTest::addColumn<QString>("config");
        QTest::addColumn<int>("seconds");
        QTest::newRow("one address") << "client\nproto udp\nremote 192.0.2.1 1194\n" << 60;
        QTest::newRow("one address, TCP") << "proto tcp-client\nremote 192.0.2.1 443\n" << 60;
        QTest::newRow("two addresses") << "remote 192.0.2.1 1194\r\nremote 192.0.2.2 1194\r\n" << 121;
        QTest::newRow("two addresses, long pause") << "connect-retry 60\nremote 192.0.2.1 1194\nremote 192.0.2.2 1194\n" << 180;
        QTest::newRow("two addresses, TCP") << "remote 192.0.2.1 443 tcp\nremote 192.0.2.2 443 tcp\n" << 241;
        QTest::newRow("two addresses, own TCP time") << "connect-timeout 10\nproto tcp\nremote 192.0.2.1 1\nremote 192.0.2.2 1\n" << 121;
        QTest::newRow("two addresses, TCP time of one")
                << "<connection>\nremote 192.0.2.1 443 tcp\n</connection>\n"
                   "<connection>\nremote 192.0.2.2 443 tcp\nconnect-timeout 10\n</connection>\n"
                << 241;
        QTest::newRow("longer handshake") << "hand-window 90\nremote 192.0.2.1 1194\n" << 90;
        QTest::newRow("shorter handshake") << "hand-window 5\nremote 192.0.2.1 1194\n" << 60;
        QTest::newRow("comment") << "# remote 192.0.2.9 1194\nremote 192.0.2.1 1194\n" << 60;
        QTest::newRow("very many addresses") << QString("remote 192.0.2.1 1194\n").repeated(50) << 300;
        QTest::newRow("nonsense") << "hand-window 2000000000\nremote 192.0.2.1 1194\n" << 300;
        QTest::newRow("no address") << "client\n" << 60;
    }

    void theTimeFollowsTheConfig()
    {
        QFETCH(QString, config);
        OpenVpnAnswerLimit limit { OpenVpnAnswerLimit::Times() };
        limit.setConfig(config);
        QTEST(limit.waitSeconds(), "seconds");
    }

    void aSilentServerEndsTheWait()
    {
        OpenVpnAnswerLimit limit { fastTimes() };
        QSignalSpy expired(&limit, &OpenVpnAnswerLimit::expired);
        limit.setConfig("remote 192.0.2.1 1194\n");

        // Installing the network adapter comes before OpenVPN and does not count.
        QTest::qWait(400);
        QCOMPARE(expired.count(), 0);

        QElapsedTimer clock;
        clock.start();
        limit.readLine(">INFO:OpenVPN Management Interface Version 5");
        limit.readLine(state("WAIT"));
        QVERIFY(expired.wait(3000));
        QVERIFY2(clock.elapsed() >= 290, qPrintable(QString::number(clock.elapsed())));

        limit.readLine(state("RECONNECTING"));
        QTest::qWait(400);
        QCOMPARE(expired.count(), 1);
    }

    void aConnectionEndsTheLimit()
    {
        OpenVpnAnswerLimit limit { fastTimes() };
        QSignalSpy expired(&limit, &OpenVpnAnswerLimit::expired);
        limit.setConfig("remote 192.0.2.1 1194\n");
        for (const char *name : { "WAIT", "AUTH", "GET_CONFIG", "ASSIGN_IP", "CONNECTED" }) {
            limit.readLine(state(name));
        }
        // OpenVPN's own reconnect later is not the first connection.
        limit.readLine(state("RECONNECTING"));
        limit.readLine(state("WAIT"));
        QTest::qWait(500);
        QCOMPARE(expired.count(), 0);
    }

    void aLateAnswerGetsItsTime()
    {
        OpenVpnAnswerLimit limit { fastTimes() };
        QSignalSpy expired(&limit, &OpenVpnAnswerLimit::expired);
        limit.setConfig("remote 192.0.2.1 1194\n");
        limit.readLine(state("WAIT"));
        QTest::qWait(200);
        limit.readLine(state("AUTH"));
        QTest::qWait(200); // 400 ms, more than the first limit
        QCOMPARE(expired.count(), 0);
        limit.readLine(state("CONNECTED"));
        QTest::qWait(400);
        QCOMPARE(expired.count(), 0);
    }

    // Each step of a slow connection comes in time, but later than the time of the first answer.
    void aSlowConnectionGetsItsTime()
    {
        OpenVpnAnswerLimit limit { fastTimes() };
        QSignalSpy expired(&limit, &OpenVpnAnswerLimit::expired);
        limit.setConfig("remote 192.0.2.1 1194\n");
        limit.readLine(state("WAIT"));
        for (const char *name : { "AUTH", "GET_CONFIG", "ASSIGN_IP" }) {
            QTest::qWait(150);
            limit.readLine(state(name));
        }
        QTest::qWait(100);
        QCOMPARE(expired.count(), 0);
        limit.readLine(state("CONNECTED"));
        QTest::qWait(500);
        QCOMPARE(expired.count(), 0);
    }

    // The server asks for more time, for example until the user confirms on a phone.
    void aSlowSignInGetsTheTimeTheServerAsksFor()
    {
        OpenVpnAnswerLimit limit { fastTimes() };
        QSignalSpy expired(&limit, &OpenVpnAnswerLimit::expired);
        limit.setConfig("remote 192.0.2.1 1194\n");
        limit.readLine(state("WAIT"));
        limit.readLine(state("GET_CONFIG"));
        limit.readLine(">STATE:1766700000,AUTH_PENDING,timeout 180,,,,,");
        QTest::qWait(700); // the server's 180 seconds are 900 ms here
        QCOMPARE(expired.count(), 0);
        QVERIFY(expired.wait(1000));
    }

    // Answers once and falls silent, again and again.
    void halfAnswersDoNotMakeTheWaitEndless()
    {
        OpenVpnAnswerLimit limit { fastTimes() };
        QSignalSpy expired(&limit, &OpenVpnAnswerLimit::expired);
        limit.setConfig("remote 192.0.2.1 1194\n");
        QElapsedTimer clock;
        clock.start();
        while (expired.isEmpty() && clock.elapsed() < 5000) {
            limit.readLine(state("WAIT"));
            limit.readLine(state("AUTH"));
            limit.readLine(state("RECONNECTING"));
            QTest::qWait(50);
        }
        QCOMPARE(expired.count(), 1);
        QVERIFY2(clock.elapsed() < 2000, qPrintable(QString::number(clock.elapsed())));
    }

    void aSecondAddressGetsItsTurn()
    {
        OpenVpnAnswerLimit limit { fastTimes() };
        QSignalSpy expired(&limit, &OpenVpnAnswerLimit::expired);
        limit.setConfig("remote 192.0.2.1 1194\nremote 192.0.2.2 1194\n");
        limit.readLine(state("WAIT"));
        QTest::qWait(400);
        limit.readLine(state("RECONNECTING"));
        limit.readLine(state("WAIT"));
        QCOMPARE(expired.count(), 0);
        limit.readLine(state("AUTH"));
        limit.readLine(state("CONNECTED"));
        QTest::qWait(500);
        QCOMPARE(expired.count(), 0);
    }

    void aNewStartHasItsOwnTime()
    {
        OpenVpnAnswerLimit limit { fastTimes() };
        QSignalSpy expired(&limit, &OpenVpnAnswerLimit::expired);
        limit.setConfig("remote 192.0.2.1 1194\n");
        limit.readLine(state("WAIT"));
        limit.stop();
        QTest::qWait(400);
        QCOMPARE(expired.count(), 0);
        limit.setConfig("remote 192.0.2.1 1194\n");
        limit.readLine(state("WAIT"));
        QVERIFY(expired.wait(3000));
    }
};

QTEST_GUILESS_MAIN(TestOpenVpnAnswerLimit)
#include "testOpenVpnAnswerLimit.moc"
