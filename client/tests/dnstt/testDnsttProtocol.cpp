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

    ErrorCode startInner() { return startInnerProtocol(QJsonObject()); }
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
};

QTEST_MAIN(TestDnsttProtocol)
#include "testDnsttProtocol.moc"
