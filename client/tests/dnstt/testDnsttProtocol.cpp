#include <QEventLoop>
#include <QTest>
#include <QTimer>

#include <functional>
#include <memory>
#include <utility>

#include "core/protocols/dnsttProtocol.h"

using namespace amnezia;

// What the DNS tunnel does when dnstt-client exits, with a fake in place of the XRay protocol inside it.
struct InnerLog
{
    int starts = 0;
    int stops = 0;
    bool isStarting = false;
    bool isStoppedWhileStarting = false;
    bool isDestroyed = false;
    std::function<void()> duringStart;
};

class FakeInnerProtocol : public VpnProtocol
{
public:
    explicit FakeInnerProtocol(InnerLog &log) : VpnProtocol(QJsonObject()), m_log(log) { m_log.isDestroyed = false; }
    ~FakeInnerProtocol() override { m_log.isDestroyed = true; }

    ErrorCode start() override
    {
        ++m_log.starts;
        m_log.isStarting = true;
        InnerLog &log = m_log;
        if (const auto action = std::exchange(log.duringStart, nullptr)) {
            action();
        }
        log.isStarting = false;
        if (!log.isDestroyed) {
            setConnectionState(Vpn::ConnectionState::Connected);
        }
        return ErrorCode::NoError;
    }

    void stop() override
    {
        ++m_log.stops;
        m_log.isStoppedWhileStarting = m_log.isStoppedWhileStarting || m_log.isStarting;
    }

private:
    InnerLog &m_log;
};

class TestableDnstt : public DnsttProtocol
{
public:
    explicit TestableDnstt(InnerLog &log) : DnsttProtocol(QJsonObject()), m_log(log) { }

    // As after the server's answer
    ErrorCode startInner()
    {
        answer();
        return startInnerProtocol(QJsonObject());
    }
    void answer() { onDnsttClientOutput("2026/01/01 00:00:00 begin stream 0a0b0c0d:3\n"); }
    using DnsttProtocol::onDnsttClientOutput;
    using DnsttProtocol::setServerTimeout;
    using DnsttProtocol::startInnerProtocol;
    using DnsttProtocol::waitForServer;
    void exitClient() { onDnsttClientExited(1); }

protected:
    VpnProtocol *createInnerProtocol(const QJsonObject &) override { return new FakeInnerProtocol(m_log); }

private:
    InnerLog &m_log;
};

class TestDnsttProtocol : public QObject
{
    Q_OBJECT

private:
    // As in the VPN thread: the code under test runs from an event loop.
    void runInThreadLoop(const std::function<void()> &action, int msecAfter = 100)
    {
        QEventLoop threadLoop;
        QTimer::singleShot(0, this, [&] {
            action();
            QTimer::singleShot(msecAfter, &threadLoop, &QEventLoop::quit);
        });
        threadLoop.exec();
    }

private slots:
    void clientExitsWhileTheInnerProtocolStarts()
    {
        InnerLog log;
        TestableDnstt dnstt(log);
        log.duringStart = [&] { dnstt.exitClient(); };
        bool isConnectedShown = false;
        connect(&dnstt, &VpnProtocol::connectionStateChanged, this,
                [&](Vpn::ConnectionState state) { isConnectedShown = isConnectedShown || state == Vpn::ConnectionState::Connected; });

        ErrorCode error = ErrorCode::NoError;
        runInThreadLoop([&] { error = dnstt.startInner(); });

        QVERIFY(!log.isStoppedWhileStarting);
        QCOMPARE(error, ErrorCode::DnsttClientFailed);
        QCOMPARE(dnstt.lastError(), ErrorCode::DnsttClientFailed);
        QVERIFY(!isConnectedShown);
        QVERIFY(log.isDestroyed);
        QCOMPARE(log.stops, 1);
    }

    void clientExitsWhileAHandlerWaits()
    {
        InnerLog log;
        TestableDnstt dnstt(log);
        bool isReleasedEarly = false;

        runInThreadLoop([&] {
            QCOMPARE(dnstt.startInner(), ErrorCode::NoError);
            QEventLoop wait;
            QTimer::singleShot(0, this, [&] { dnstt.exitClient(); });
            QTimer::singleShot(100, &wait, &QEventLoop::quit);
            wait.exec();
            isReleasedEarly = log.isDestroyed || log.stops > 0;
        }, 200);

        QVERIFY(!isReleasedEarly);
        QVERIFY(log.isDestroyed);
        QCOMPARE(dnstt.lastError(), ErrorCode::DnsttClientFailed);
        QCOMPARE(dnstt.connectionState(), Vpn::ConnectionState::Error);
    }

    void stopBeforeTheFailureIsHandled()
    {
        InnerLog log;
        TestableDnstt dnstt(log);

        runInThreadLoop([&] {
            QCOMPARE(dnstt.startInner(), ErrorCode::NoError);
            dnstt.exitClient();
            dnstt.stop();
        });

        QCOMPARE(dnstt.lastError(), ErrorCode::NoError);
        QCOMPARE(dnstt.connectionState(), Vpn::ConnectionState::Disconnected);
    }

    void releaseBeforeTheFailureIsHandled()
    {
        InnerLog log;
        auto dnstt = std::make_unique<TestableDnstt>(log);

        runInThreadLoop([&] {
            QCOMPARE(dnstt->startInner(), ErrorCode::NoError);
            dnstt->exitClient();
            dnstt.reset();
        });

        QCOMPARE(log.stops, 1);
        QVERIFY(log.isDestroyed);
    }

    void clientExitsWhileConnected()
    {
        InnerLog log;
        TestableDnstt dnstt(log);

        runInThreadLoop([&] {
            QCOMPARE(dnstt.startInner(), ErrorCode::NoError);
            QCOMPARE(dnstt.connectionState(), Vpn::ConnectionState::Connected);
            dnstt.exitClient();
        });

        QCOMPARE(log.stops, 1);
        QCOMPARE(dnstt.lastError(), ErrorCode::DnsttClientFailed);
    }

    void theInnerProtocolWaitsForTheServer()
    {
        InnerLog log;
        TestableDnstt dnstt(log);
        int startsBefore = -1;

        runInThreadLoop([&] {
            QCOMPARE(dnstt.waitForServer(QJsonObject()), ErrorCode::NoError);
            dnstt.onDnsttClientOutput("begin session 0a0b0c0d\n");
            QTimer::singleShot(50, this, [&] {
                startsBefore = log.starts;
                // The line in two parts
                dnstt.onDnsttClientOutput("begin st");
                dnstt.onDnsttClientOutput("ream 0a0b0c0d:3\n");
            });
        }, 200);

        QCOMPARE(startsBefore, 0);
        QCOMPARE(log.starts, 1);
        QCOMPARE(dnstt.connectionState(), Vpn::ConnectionState::Connected);
    }

    void aServerThatDoesNotAnswer()
    {
        InnerLog log;
        TestableDnstt dnstt(log);
        dnstt.setServerTimeout(50);

        runInThreadLoop([&] { QCOMPARE(dnstt.waitForServer(QJsonObject()), ErrorCode::NoError); }, 200);

        QCOMPARE(log.starts, 0);
        QCOMPARE(dnstt.lastError(), ErrorCode::TunnelNoAnswer);
        QCOMPARE(dnstt.connectionState(), Vpn::ConnectionState::Error);
    }

    void stopWhileWaitingForTheServer()
    {
        InnerLog log;
        TestableDnstt dnstt(log);
        dnstt.setServerTimeout(50);

        runInThreadLoop([&] {
            QCOMPARE(dnstt.waitForServer(QJsonObject()), ErrorCode::NoError);
            dnstt.stop();
            dnstt.answer();
        }, 200);

        QCOMPARE(log.starts, 0);
        QCOMPARE(dnstt.lastError(), ErrorCode::NoError);
    }

    void clientExitsWhileWaitingForTheServer()
    {
        InnerLog log;
        TestableDnstt dnstt(log);

        runInThreadLoop([&] {
            QCOMPARE(dnstt.waitForServer(QJsonObject()), ErrorCode::NoError);
            dnstt.exitClient();
        });

        QCOMPARE(log.starts, 0);
        QCOMPARE(dnstt.lastError(), ErrorCode::DnsttClientFailed);
    }

    // The tunnel is up first and "Connected" comes with the answer, without a limit.
    void aReconnectSaysConnectedLast()
    {
        InnerLog log;
        TestableDnstt dnstt(log);
        dnstt.setServerTimeout(20);
        int routed = 0;
        connect(&dnstt, &VpnProtocol::trafficRouted, this, [&] { ++routed; });
        bool isWaiting = false;
        bool isConnectedEarly = false;

        runInThreadLoop([&] {
            QCOMPARE(dnstt.startInner(), ErrorCode::NoError);
            dnstt.stopForReconnect();
            dnstt.start(); // fails without a config, but begins as in the app
            QCOMPARE(dnstt.startInnerProtocol(QJsonObject()), ErrorCode::NoError);
            QTimer::singleShot(100, this, [&] {
                isWaiting = dnstt.isWaitingForServer();
                isConnectedEarly = dnstt.connectionState() == Vpn::ConnectionState::Connected;
                dnstt.answer();
            });
        }, 250);

        QCOMPARE(routed, 1);
        QVERIFY(isWaiting);
        QVERIFY(!isConnectedEarly);
        QCOMPARE(dnstt.connectionState(), Vpn::ConnectionState::Connected);
        QVERIFY(!dnstt.isWaitingForServer());
    }

    void aLostSessionAsksForAReconnect_data()
    {
        QTest::addColumn<QByteArrayList>("output");
        QTest::addColumn<int>("asked");
        const QByteArray start = "2026/01/01 00:00:00 handle: session 0a0b0c0d opening stream: ";
        QTest::newRow("lost") << QByteArrayList { start + "io: read/write on closed pipe\n" } << 1;
        QTest::newRow("in two parts") << QByteArrayList { start.left(50), start.mid(50) + "io: read/write on closed pipe\n" } << 1;
        QTest::newRow("many lines") << QByteArrayList { start + "EOF\n" + start + "EOF\n", start + "EOF\n" } << 1;
        QTest::newRow("only slow") << QByteArrayList { start + "timeout\n" } << 0;
        QTest::newRow("slow, in two parts") << QByteArrayList { start + "time", "out\n" } << 0;
        QTest::newRow("slow, then lost") << QByteArrayList { start + "timeout\r\n" + start + "EOF\r\n" } << 1;
        QTest::newRow("a stream as usual") << QByteArrayList { "begin stream 0a0b0c0d:5\nend stream 0a0b0c0d:5\n" } << 0;
    }

    void aLostSessionAsksForAReconnect()
    {
        QFETCH(QByteArrayList, output);
        QFETCH(int, asked);
        InnerLog log;
        TestableDnstt dnstt(log);
        int count = 0;
        connect(&dnstt, &VpnProtocol::reconnectNeeded, this, [&] { ++count; });

        runInThreadLoop([&] {
            for (const QByteArray &part : std::as_const(output)) {
                dnstt.onDnsttClientOutput(part); // means nothing before the server's first answer
            }
            QCOMPARE(count, 0);
            QCOMPARE(dnstt.startInner(), ErrorCode::NoError);
            for (const QByteArray &part : std::as_const(output)) {
                dnstt.onDnsttClientOutput(part);
            }
        });

        QCOMPARE(count, asked);
        QCOMPARE(dnstt.connectionState(), Vpn::ConnectionState::Connected);
        QCOMPARE(log.stops, 0);
    }
};

QTEST_MAIN(TestDnsttProtocol)
#include "testDnsttProtocol.moc"
