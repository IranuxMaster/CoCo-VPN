#include <QElapsedTimer>
#include <QFile>
#include <QJsonArray>
#include <QJsonDocument>
#include <QMutex>
#include <QRegularExpression>
#include <QRemoteObjectHost>
#include <QSignalSpy>
#include <QTcpServer>
#include <QTcpSocket>
#include <QTest>
#include <QThread>
#include <QTimer>

#include <atomic>

#include "core/protocols/dnsttProtocol.h"
#include "core/protocols/xrayProtocol.h"
#include "ipc.h"
#include "rep_ipc_interface_source.h"
#include "rep_ipc_process_interface_source.h"

using namespace amnezia;

// What the tests choose and what the background service was asked to do.
struct World
{
    std::atomic<bool> isServerThere { true };
    std::atomic<bool> isAnsweredAround { false }; // by addresses that the profile's own rules send around the server
    std::atomic<int> inbounds { 0 };
    std::atomic<bool> isXrayBroken { false };
    std::atomic<bool> isAdapterMissing { false }; // tun2socks never answers
    std::atomic<bool> isAdapterBroken { false }; // tun2socks ends at once
    std::atomic<bool> isAdapterBusy { false }; // the same, but another try may help

    std::atomic<bool> isBlockRefused { false }; // as with the strict kill switch

    void note(const QString &call)
    {
        QMutexLocker lock(&m_mutex);
        m_calls << call;
    }
    QStringList calls() const
    {
        QMutexLocker lock(&m_mutex);
        return m_calls;
    }
    int count(const QString &call) const { return static_cast<int>(calls().count(call)); }
    // Whether XRay runs, by the last word about it.
    bool isXrayRunning() const { return calls().lastIndexOf("xrayStart") > calls().lastIndexOf("xrayStop"); }

    void reset()
    {
        isServerThere = true;
        isAnsweredAround = false;
        isBlockRefused = isXrayBroken = isAdapterMissing = isAdapterBroken = isAdapterBusy = false;
        QMutexLocker lock(&m_mutex);
        m_calls.clear();
    }

private:
    mutable QMutex m_mutex;
    QStringList m_calls;
};

class FakeTun2Socks : public IpcProcessInterfaceSimpleSource
{
public:
    explicit FakeTun2Socks(World &world) : m_world(world) { }

    void start() override
    {
        m_world.note("tun2socks");
        QTimer::singleShot(20, this, [this]() {
            if (m_world.isAdapterBroken || m_world.isAdapterBusy) {
                emit finished(1, QProcess::NormalExit);
            } else {
                emit readyReadStandardError();
            }
        });
    }
    QByteArray readAllStandardError() override { return "[STACK] tun://tun2 <-> socks5://127.0.0.1\n"; }
    QByteArray readAllStandardOutput() override { return m_world.isAdapterBusy ? "resource busy" : ""; }
    QByteArray readAll() override { return {}; }
    void terminate() override { }
    void kill() override { }
    void close() override { }
    void setArguments(const QStringList &) override { }
    void setInputChannelMode(QProcess::InputChannelMode) override { }
    void setNativeArguments(const QString &) override { }
    void setProcessChannelMode(QProcess::ProcessChannelMode) override { }
    void setProgram(int) override { }
    void setWorkingDirectory(const QString &) override { }
    bool waitForFinished() override { return true; }
    bool waitForFinished(int) override { return true; }
    bool waitForStarted() override { return true; }
    bool waitForStarted(int) override { return true; }

private:
    World &m_world;
};

// Stands in for the background service, with XRay's local port inside. That port reports success for every connection
// at once, as XRay does; only what comes after that depends on the server.
class FakeService : public IpcInterfaceSimpleSource
{
public:
    explicit FakeService(World &world) : m_world(world)
    {
        QFile::remove(getIpcServiceUrl());
        m_host.setHostUrl(QUrl("local:" + getIpcServiceUrl()));
        m_host.enableRemoting(this);
        serve(m_socks);
        serve(m_checkSocks);
    }

    void serve(QTcpServer &server)
    {
        connect(&server, &QTcpServer::newConnection, this, [this, &server]() {
            QTcpSocket *const socket = server.nextPendingConnection();
            connect(socket, &QTcpSocket::disconnected, socket, &QObject::deleteLater);
            connect(socket, &QTcpSocket::readyRead, this, [this, socket, &server]() {
                const int step = socket->property("step").toInt();
                socket->setProperty("step", step + 1);
                socket->readAll();
                if (step == 0) {
                    socket->write(QByteArray::fromHex("0502"));
                } else if (step == 1) {
                    socket->write(QByteArray::fromHex("0100"));
                } else if (step == 2) {
                    socket->write(QByteArray::fromHex("05000001000000000000"));
                } else if (m_world.isServerThere || (m_world.isAnsweredAround && &server == &m_socks)) {
                    socket->write(QByteArray::fromHex("15030300020270")); // a TLS refusal, or bytes for the DNS question
                }
            });
        });
    }

    int createPrivilegedProcess() override
    {
        ++m_processes;
        if (m_world.isAdapterMissing) {
            return m_processes;
        }
        QFile::remove(getIpcProcessUrl(m_processes));
        auto *const host = new QRemoteObjectHost(this);
        host->setHostUrl(QUrl("local:" + getIpcProcessUrl(m_processes)));
        auto *const process = new FakeTun2Socks(m_world);
        process->setParent(host);
        host->enableRemoting(process);
        return m_processes;
    }
    bool xrayStart(const QString &config) override
    {
        m_world.note("xrayStart");
        const QJsonArray inbounds = QJsonDocument::fromJson(config.toUtf8()).object().value("inbounds").toArray();
        m_world.inbounds = static_cast<int>(inbounds.size());
        closePorts();
        const auto listen = [&inbounds](QTcpServer &server, int index) {
            return index >= inbounds.size()
                    || server.listen(QHostAddress::LocalHost, inbounds.at(index).toObject().value("port").toInt());
        };
        return listen(m_socks, 0) && listen(m_checkSocks, 1) && !m_world.isXrayBroken;
    }
    bool xrayStop() override
    {
        m_world.note("xrayStop");
        closePorts();
        return true;
    }
    bool createTun(const QString &, const QString &) override { return done("createTun"); }
    bool deleteTun(const QString &) override { return done("deleteTun"); }
    int routeAddList(const QString &, const QStringList &ips) override
    {
        m_world.note("routeAddList");
        return static_cast<int>(ips.size());
    }
    bool resetKillSwitchAllowedRange(const QStringList ranges) override { return done("allow " + ranges.join(' ')); }
    bool allowDnsTunnel(const QString &) override { return true; }

    bool clearSavedRoutes() override { return true; }
    bool routeDeleteList(const QString &, const QStringList &) override { return true; }
    bool flushDns() override { return true; }
    void resetIpStack() override { }
    bool checkAndInstallDriver() override { return true; }
    QStringList getTapList() override { return {}; }
    void cleanUp() override { }
    void setLogsEnabled(bool) override { }
    void clearLogs() override { }
    bool StartRoutingIpv6() override { return true; }
    bool StopRoutingIpv6() override { return true; }
    bool disableKillSwitch() override { return done("open"); }
    bool disableAllTraffic() override { return true; }
    bool refreshKillSwitch(bool) override { return true; }
    bool addKillSwitchAllowedRange(const QStringList) override { return true; }
    bool blockForReconnect() override
    {
        m_world.note("block");
        return !m_world.isBlockRefused;
    }
    bool enablePeerTraffic(const QJsonObject &) override { return true; }
    bool enableKillSwitch(const QJsonObject &, int) override { return true; }
    bool updateResolvers(const QString &, const QList<QHostAddress> &) override { return true; }
    bool restoreResolvers() override { return true; }
    bool startNetworkCheck(const QString &, const QString &) override { return true; }
    bool stopNetworkCheck() override { return true; }
    bool isAmneziaVpnConnected() override { return false; }
    int appSplitTunnelState() override { return 0; }

private:
    void closePorts()
    {
        m_socks.close();
        m_checkSocks.close();
    }

    bool done(const QString &call)
    {
        m_world.note(call);
        return true;
    }

    World &m_world;
    QRemoteObjectHost m_host;
    QTcpServer m_socks; // for the user's traffic
    QTcpServer m_checkSocks; // for the check, always through the server
    int m_processes = 0;
};

// The DNS tunnel with the real XRay protocol inside, but without dnstt-client.
class TestableDnstt : public DnsttProtocol
{
public:
    using DnsttProtocol::DnsttProtocol;
    using DnsttProtocol::startInnerProtocol;
    void answer() { onDnsttClientOutput("2026/01/01 00:00:00 begin stream 0a0b0c0d:3\n"); }
};

// The real XrayProtocol with a stand-in for the background service, which lives in its own thread because the protocol
// waits for it.
class TestXrayProtocol : public QObject
{
    Q_OBJECT

private:
    World m_world;
    QThread m_thread;
    QObject m_context;
    FakeService *m_service = nullptr;

    static QJsonObject configuration(const QString &siteName, bool isKillSwitchOn = false)
    {
        const QJsonObject xray {
            { "inbounds", QJsonArray { QJsonObject { { "protocol", "socks" }, { "listen", "0.0.0.0" }, { "port", 1 } } } },
            { "outbounds",
              QJsonArray { QJsonObject {
                      { "protocol", "vless" },
                      { "streamSettings",
                        QJsonObject { { "realitySettings", QJsonObject { { "serverName", siteName } } } } } } } }
        };
        return { { "killSwitchOption", QVariant(isKillSwitchOn).toString() },
                 { "hostName", "192.0.2.10" },
                 { "dns1", "192.0.2.53" },
                 { "dns2", "192.0.2.54" },
                 { "xray_config_data", QJsonObject { { "config", QString::fromUtf8(QJsonDocument(xray).toJson()) } } } };
    }

    QStringList firewallCallsAfter(qsizetype index) const
    {
        QStringList calls = m_world.calls().mid(index);
        calls.removeIf([](const QString &call) {
            return !QStringList { "block", "open", "deleteTun", "createTun" }.contains(call);
        });
        return calls;
    }

private slots:
    void initTestCase()
    {
        m_thread.start();
        m_context.moveToThread(&m_thread);
        QMetaObject::invokeMethod(&m_context, [this]() { m_service = new FakeService(m_world); }, Qt::BlockingQueuedConnection);
    }

    void init() { m_world.reset(); }

    void cleanupTestCase()
    {
        QThread *const testThread = QThread::currentThread();
        QMetaObject::invokeMethod(&m_context, [this, testThread]() {
            delete m_service;
            m_context.moveToThread(testThread);
        }, Qt::BlockingQueuedConnection);
        m_thread.quit();
        m_thread.wait();
    }

    void connectedAfterTheAnswer_data()
    {
        QTest::addColumn<QString>("siteName");
        QTest::newRow("site and DNS servers") << "site.example";
        QTest::newRow("no site") << "";
        QTest::newRow("an address instead of a site") << "198.51.100.7";
    }

    void connectedAfterTheAnswer()
    {
        QFETCH(QString, siteName);
        m_world.isServerThere = false;
        XrayProtocol xray(configuration(siteName));

        QCOMPARE(xray.start(), ErrorCode::NoError);
        QTest::qWait(1000);
        QVERIFY(xray.isWaitingForServer());
        QVERIFY(!xray.isConnected());
        QVERIFY(m_world.isXrayRunning());
        QCOMPARE(m_world.count("tun2socks"), 0); // this computer still uses its network as before
        QCOMPARE(m_world.count("routeAddList"), 0);

        m_world.isServerThere = true;
        QTRY_VERIFY_WITH_TIMEOUT(xray.isConnected(), 20000);
        QCOMPARE(m_world.count("tun2socks"), 1);
        QVERIFY(m_world.count("routeAddList") > 0);
        QVERIFY(!xray.isWaitingForServer());
        xray.stop();
        QVERIFY(!m_world.isXrayRunning());
    }

    // Its own rules send some addresses around the server.
    void answersAroundTheServerDoNotCount()
    {
        m_world.isServerThere = false;
        m_world.isAnsweredAround = true;
        XrayProtocol xray(configuration("site.example"));
        QCOMPARE(xray.start(), ErrorCode::NoError);
        QTest::qWait(3000);
        QVERIFY(xray.isWaitingForServer());
        QCOMPARE(m_world.inbounds, 2);

        m_world.isServerThere = true;
        QTRY_VERIFY_WITH_TIMEOUT(xray.isConnected(), 20000);
        xray.stop();

        // Every start makes one port for the check, not one more.
        QCOMPARE(xray.start(), ErrorCode::NoError);
        QCOMPARE(m_world.inbounds, 2);
        xray.stop();
    }

    // Such a profile connects without the check, the first time and in a reconnect.
    void aProfileThatDoesNotSayWhichIsTheServer()
    {
        m_world.isServerThere = false;
        QJsonObject config = configuration("site.example");
        QJsonObject xrayConfig =
                QJsonDocument::fromJson(config["xray_config_data"].toObject()["config"].toString().toUtf8()).object();
        xrayConfig["outbounds"] = QJsonArray { QJsonObject { { "protocol", "freedom" } } };
        config["xray_config_data"] = QJsonObject { { "config", QString::fromUtf8(QJsonDocument(xrayConfig).toJson()) } };

        XrayProtocol xray(config);
        QTest::ignoreMessage(QtWarningMsg, QRegularExpression("the server check is skipped"));
        QCOMPARE(xray.start(), ErrorCode::NoError);
        QVERIFY(!xray.isWaitingForServer());
        QTRY_VERIFY_WITH_TIMEOUT(xray.isConnected(), 5000);
        QCOMPARE(m_world.inbounds, 1);

        xray.stopForReconnect();
        QTest::ignoreMessage(QtWarningMsg, QRegularExpression("the server check is skipped"));
        QCOMPARE(xray.start(), ErrorCode::NoError);
        QTRY_VERIFY_WITH_TIMEOUT(xray.isConnected(), 5000);
        QVERIFY(!xray.isWaitingForServer());
        xray.stop();
    }

    void aServerThatDoesNotAnswer()
    {
        m_world.isServerThere = false;
        XrayProtocol xray(configuration("site.example"));
        QElapsedTimer time;
        time.start();

        QCOMPARE(xray.start(), ErrorCode::NoError);
        QTRY_COMPARE_WITH_TIMEOUT(xray.connectionState(), Vpn::ConnectionState::Error, 40000);

        QVERIFY(time.elapsed() >= 29000);
        QCOMPARE(xray.lastError(), ErrorCode::TunnelNoAnswer);
        QVERIFY(!m_world.isXrayRunning());
        QCOMPARE(m_world.count("tun2socks"), 0);
    }

    void cancelWhileWaiting()
    {
        m_world.isServerThere = false;
        XrayProtocol xray(configuration("site.example"));
        QCOMPARE(xray.start(), ErrorCode::NoError);
        QTest::qWait(300);

        xray.stop();
        m_world.isServerThere = true;
        QTest::qWait(1000);

        QCOMPARE(xray.connectionState(), Vpn::ConnectionState::Disconnected);
        QVERIFY(!m_world.isXrayRunning());
        QCOMPARE(m_world.count("tun2socks"), 0);
    }

    void xrayThatDoesNotStart()
    {
        m_world.isXrayBroken = true;
        XrayProtocol xray(configuration("site.example"));
        QCOMPARE(xray.start(), ErrorCode::XrayExecutableCrashed);
        QVERIFY(!m_world.isXrayRunning());
    }

    // The network adapter belongs to tun2socks.
    void anAdapterThatDoesNotStart()
    {
        m_world.isAdapterBroken = true;
        XrayProtocol xray(configuration("site.example"));
        QCOMPARE(xray.start(), ErrorCode::NoError);
        QTRY_COMPARE_WITH_TIMEOUT(xray.connectionState(), Vpn::ConnectionState::Error, 10000);
        QCOMPARE(xray.lastError(), ErrorCode::Tun2SockExecutableCrashed);
        QVERIFY(!m_world.isXrayRunning());
    }

    // In a reconnect the adapter is started by start() itself, which returns the error.
    void anAdapterThatIsMissingInAReconnect()
    {
        XrayProtocol xray(configuration("site.example"));
        xray.stopForReconnect();
        m_world.isAdapterMissing = true;
        QCOMPARE(xray.start(), ErrorCode::AmneziaServiceConnectionFailed); // after half a minute
        QVERIFY(!m_world.isXrayRunning());
        QVERIFY(!xray.isWaitingForServer());
    }

    void noRetryOfTheAdapterAfterAStop()
    {
        m_world.isAdapterBusy = true;
        XrayProtocol xray(configuration("site.example"));
        QCOMPARE(xray.start(), ErrorCode::NoError);
        QTRY_COMPARE_WITH_TIMEOUT(m_world.count("tun2socks"), 1, 10000);
        QTest::qWait(100); // it has ended, and the next try is due soon

        xray.stop();
        m_world.isAdapterBusy = false;
        QTest::qWait(2000);

        QCOMPARE(m_world.count("tun2socks"), 1);
        QCOMPARE(xray.connectionState(), Vpn::ConnectionState::Disconnected);
        QVERIFY(!m_world.isXrayRunning());
    }

    // No traffic may go around the VPN meanwhile, so the tunnel comes first and "Connected" last.
    void aReconnectSetsUpTheTunnelFirst()
    {
        XrayProtocol xray(configuration("site.example"));
        QCOMPARE(xray.start(), ErrorCode::NoError);
        QTRY_VERIFY_WITH_TIMEOUT(xray.isConnected(), 20000);

        m_world.isServerThere = false;
        QSignalSpy routed(&xray, &VpnProtocol::trafficRouted);
        xray.stopForReconnect();
        QCOMPARE(xray.start(), ErrorCode::NoError);
        QTRY_COMPARE_WITH_TIMEOUT(routed.count(), 1, 10000);
        QCOMPARE(m_world.count("createTun"), 2);
        QTest::qWait(1000);
        QVERIFY(xray.isWaitingForServer());
        QVERIFY(!xray.isConnected());

        m_world.isServerThere = true;
        QTRY_VERIFY_WITH_TIMEOUT(xray.isConnected(), 20000);
        QCOMPARE(m_world.count("tun2socks"), 2);
    }

    void aReconnectHoldsTheTraffic_data()
    {
        QTest::addColumn<bool>("isKillSwitchOn");
        QTest::addColumn<bool>("isBlockRefused");
        QTest::addColumn<QStringList>("firewallCalls");
        QTest::newRow("kill switch on") << true << false << QStringList { "block", "deleteTun", "createTun" };
        QTest::newRow("kill switch off") << false << false << QStringList { "open", "deleteTun", "createTun" };
        QTest::newRow("the service refuses") << true << true << QStringList { "block", "open", "deleteTun", "createTun" };
    }

    void aReconnectHoldsTheTraffic()
    {
        QFETCH(bool, isKillSwitchOn);
        QFETCH(bool, isBlockRefused);
        QFETCH(QStringList, firewallCalls);
        m_world.isBlockRefused = isBlockRefused;
        XrayProtocol xray(configuration("site.example", isKillSwitchOn));
        QCOMPARE(xray.start(), ErrorCode::NoError);
        QTRY_VERIFY_WITH_TIMEOUT(xray.isConnected(), 20000);

        // A second reconnect may come before the server has answered the first.
        m_world.isServerThere = false;
        for (int i = 0; i < 2; ++i) {
            const qsizetype before = m_world.calls().size();
            QSignalSpy routed(&xray, &VpnProtocol::trafficRouted);
            xray.stopForReconnect();
            QCOMPARE(xray.start(), ErrorCode::NoError);
            QTRY_COMPARE_WITH_TIMEOUT(routed.count(), 1, 10000);
            QCOMPARE(firewallCallsAfter(before), firewallCalls);
        }

        const qsizetype before = m_world.calls().size();
        xray.stop();
        QCOMPARE(firewallCallsAfter(before).first(), "open");
    }

    // The block ends with the reconnect, however that ends.
    void theTrafficIsReleasedAfterAFailure_data()
    {
        QTest::addColumn<int>("failure");
        QTest::newRow("XRay does not start") << 0;
        QTest::newRow("the adapter does not start") << 1;
        QTest::newRow("the user stops it") << 2;
    }

    void theTrafficIsReleasedAfterAFailure()
    {
        QFETCH(int, failure);
        XrayProtocol xray(configuration("site.example", true));
        QCOMPARE(xray.start(), ErrorCode::NoError);
        QTRY_VERIFY_WITH_TIMEOUT(xray.isConnected(), 20000);
        xray.stopForReconnect();
        const qsizetype before = m_world.calls().size();
        QCOMPARE(m_world.calls().count("open"), 0);

        if (failure == 0) {
            m_world.isXrayBroken = true;
            QCOMPARE(xray.start(), ErrorCode::XrayExecutableCrashed);
        } else if (failure == 1) {
            m_world.isAdapterBroken = true;
            QCOMPARE(xray.start(), ErrorCode::NoError);
            QTRY_COMPARE_WITH_TIMEOUT(xray.connectionState(), Vpn::ConnectionState::Error, 10000);
        } else {
            xray.stop();
        }
        QVERIFY(firewallCallsAfter(before).contains("open"));
    }

    void theDnsTunnelHoldsTheTraffic_data()
    {
        QTest::addColumn<bool>("isKillSwitchOn");
        QTest::addColumn<bool>("isStoppedByUser");
        QTest::newRow("then a failed start") << true << false;
        QTest::newRow("then the user stops it") << true << true;
        QTest::newRow("kill switch off") << false << true;
    }

    void theDnsTunnelHoldsTheTraffic()
    {
        QFETCH(bool, isKillSwitchOn);
        QFETCH(bool, isStoppedByUser);
        const QJsonObject config = configuration("site.example", isKillSwitchOn);
        TestableDnstt dnstt(config);
        dnstt.answer();
        QCOMPARE(dnstt.startInnerProtocol(config), ErrorCode::NoError);
        QTRY_VERIFY_WITH_TIMEOUT(dnstt.isConnected(), 10000);

        qsizetype before = m_world.calls().size();
        dnstt.stopForReconnect();
        const QStringList stopCalls = firewallCallsAfter(before);
        QCOMPARE(stopCalls.first(), isKillSwitchOn ? "block" : "open");
        QCOMPARE(stopCalls.contains("open"), !isKillSwitchOn);

        before = m_world.calls().size();
        if (isStoppedByUser) {
            dnstt.stop();
        } else {
            QCOMPARE(dnstt.start(), ErrorCode::ConnectionConfigInvalid);
        }
        QCOMPARE(firewallCallsAfter(before), isKillSwitchOn ? QStringList { "open" } : QStringList {});
    }

    // Before the tunnel is up, the strict kill switch blocks everything else.
    void theServerIsAllowedBeforeItIsAsked()
    {
#ifdef Q_OS_WIN
        QSKIP("The firewall allows the service itself there");
#endif
        XrayProtocol xray(configuration("site.example"));
        QCOMPARE(xray.start(), ErrorCode::NoError);
        const QStringList calls = m_world.calls();
        QVERIFY(calls.contains("allow 192.0.2.10"));
        QVERIFY(calls.indexOf("allow 192.0.2.10") < calls.indexOf("xrayStart"));
    }
};

QTEST_MAIN(TestXrayProtocol)
#include "testXrayProtocol.moc"
