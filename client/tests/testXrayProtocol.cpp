#include <QElapsedTimer>
#include <QFile>
#include <QJsonArray>
#include <QJsonDocument>
#include <QMutex>
#include <QPointer>
#include <QRegularExpression>
#include <QRemoteObjectHost>
#include <QScopeGuard>
#include <QSignalSpy>
#include <QTcpServer>
#include <QTcpSocket>
#include <QTest>
#include <QThread>
#include <QTimer>

#include <atomic>

#include "core/protocols/dnsttProtocol.h"
#include "core/protocols/openVpnProtocol.h"
#include "core/protocols/xrayProtocol.h"
#include "ipc.h"
#include "rep_ipc_interface_source.h"
#include "rep_ipc_process_interface_source.h"

using namespace amnezia;

static QStringList logged;

// What the tests choose and what the background service was asked to do.
struct World
{
    std::atomic<bool> isServerThere { true };
    std::atomic<bool> isAnsweredAround { false }; // by addresses that the profile's own rules send around the server
    std::atomic<int> inbounds { 0 };
    std::atomic<bool> isXrayBroken { false };
    std::atomic<bool> isAdapterMissing { false }; // tun2socks never answers
    std::atomic<bool> isAdapterSilent { false }; // tun2socks runs, but says nothing
    std::atomic<bool> isAdapterBroken { false }; // tun2socks ends at once
    std::atomic<int> logLines { 0 }; // that tun2socks writes at once after its start
    std::atomic<int> logReads { 0 };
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
    void setXrayConfig(const QJsonObject &config)
    {
        QMutexLocker lock(&m_mutex);
        m_xrayConfig = config;
    }
    QJsonObject xrayConfig() const
    {
        QMutexLocker lock(&m_mutex);
        return m_xrayConfig;
    }
    int count(const QString &call) const { return static_cast<int>(calls().count(call)); }
    // Whether XRay runs, by the last word about it.
    bool isXrayRunning() const { return calls().lastIndexOf("xrayStart") > calls().lastIndexOf("xrayStop"); }

    void reset()
    {
        isServerThere = true;
        isAnsweredAround = false;
        logLines = logReads = 0;
        isAdapterSilent = false;
        isBlockRefused = isXrayBroken = isAdapterMissing = isAdapterBroken = isAdapterBusy = false;
        QMutexLocker lock(&m_mutex);
        m_calls.clear();
    }

private:
    mutable QMutex m_mutex;
    QStringList m_calls;
    QJsonObject m_xrayConfig;
};

class FakeTun2Socks : public IpcProcessInterfaceSimpleSource
{
public:
    explicit FakeTun2Socks(World &world) : m_world(world) { }

    void start() override
    {
        m_world.note("tun2socks");
        QTimer::singleShot(20, this, [this]() {
            if (m_world.isAdapterSilent) {
                return;
            }
            if (m_world.isAdapterBroken || m_world.isAdapterBusy) {
                emit readyReadStandardError();
                emit readyReadStandardError();
                emit finished(1, QProcess::NormalExit);
            } else {
                emit readyReadStandardError();
                for (int i = 0; i < m_world.logLines; ++i) {
                    emit readyReadStandardError();
                }
            }
        });
    }
    QByteArray readAllStandardError() override
    {
        ++m_world.logReads;
        if (m_world.isAdapterBroken) {
            static const QByteArrayList lines { "first li", "ne\n[TCP] a connection\nsecond line\nthe reason" };
            return lines.value(m_reads++);
        }
        if (m_world.isAdapterBusy) {
            return {};
        }
        return m_reads++ == 0 ? "[STACK] tun://tun2 <-> socks5://127.0.0.1\n" : "[TCP] a connection\n";
    }
    QByteArray readAllStandardOutput() override { return m_world.isAdapterBusy ? "resource busy" : ""; }
    QByteArray readAll() override { return {}; }
    void terminate() override { }
    void kill() override { }
    void close() override { }
    void setArguments(const QStringList &) override { }
    bool setOpenVpnConfig(const QString &, int) override { return false; }
    void setInputChannelMode(QProcess::InputChannelMode) override { }
    void setProcessChannelMode(QProcess::ProcessChannelMode) override { }
    void setProgram(int) override { }
    bool waitForFinished() override { return true; }
    bool waitForFinished(int) override { return true; }
    bool waitForStarted() override { return true; }
    bool waitForStarted(int) override { return true; }

private:
    World &m_world;
    int m_reads = 0;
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
        m_adapterProgram = process;
        host->enableRemoting(process);
        return m_processes;
    }
    void endAdapterProgram()
    {
        if (m_adapterProgram) {
            emit m_adapterProgram->finished(1, QProcess::NormalExit);
        }
    }
    bool xrayStart(const QString &config) override
    {
        m_world.note("xrayStart");
        m_world.setXrayConfig(QJsonDocument::fromJson(config.toUtf8()).object());
        const QJsonArray inbounds = QJsonDocument::fromJson(config.toUtf8()).object().value("inbounds").toArray();
        m_world.inbounds = static_cast<int>(inbounds.size());
        closePorts();
        const auto listen = [&inbounds](QTcpServer &server, int index) {
            return index >= inbounds.size()
                    || server.listen(QHostAddress::LocalHost, inbounds.at(index).toObject().value("port").toInt());
        };
        return listen(m_socks, 0) && listen(m_checkSocks, 1) && !m_world.isXrayBroken;
    }
    bool isTunnelLeft() override { return false; }
    bool endLeftTunnel() override { return true; }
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
    bool blockTraffic(bool isForReconnect) override
    {
        m_world.note(isForReconnect ? "block" : "block without limit");
        return !m_world.isBlockRefused;
    }
    bool enablePeerTraffic(const QJsonObject &config) override
    {
        m_world.note(QString("rules of the tunnel, network adapter %1").arg(config["inetAdapterIndex"].toInt()));
        return true;
    }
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
    QPointer<FakeTun2Socks> m_adapterProgram; // the last one
};

// The DNS tunnel with the real XRay protocol inside, but without dnstt-client.
class TestableDnstt : public DnsttProtocol
{
public:
    using DnsttProtocol::DnsttProtocol;
    using DnsttProtocol::setServerTimeout;
    using DnsttProtocol::startInnerProtocol;
    using DnsttProtocol::waitForServer;
    void answer() { onDnsttClientOutput("2026/01/01 00:00:00 begin stream 0a0b0c0d:3\n"); }
    void exitClient() { onDnsttClientExited(1); }
    void setAdapterTimeout(int limitMs) { m_adapterTimeoutMs = limitMs; }

protected:
    VpnProtocol *createInnerProtocol(const QJsonObject &configuration) override
    {
        VpnProtocol *const inner = DnsttProtocol::createInnerProtocol(configuration);
        if (m_adapterTimeoutMs > 0) {
            static_cast<XrayProtocol *>(inner)->setAdapterTimeout(m_adapterTimeoutMs);
        }
        return inner;
    }

private:
    int m_adapterTimeoutMs = 0;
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

    static QJsonObject configuration(const QString &siteName, bool isKillSwitchOn = false,
                                     const QString &server = "192.0.2.10")
    {
        const QJsonObject xray {
            { "inbounds", QJsonArray { QJsonObject { { "protocol", "socks" }, { "listen", "0.0.0.0" }, { "port", 1 } } } },
            { "outbounds",
              QJsonArray { QJsonObject {
                      { "protocol", "vless" },
                      { "settings", QJsonObject { { "vnext", QJsonArray { QJsonObject { { "address", server } } } } } },
                      { "streamSettings",
                        QJsonObject { { "realitySettings", QJsonObject { { "serverName", siteName } } } } } } } }
        };
        return { { "killSwitchOption", QVariant(isKillSwitchOn).toString() },
                 { "hostName", "192.0.2.10" },
                 { "dns1", "192.0.2.53" },
                 { "dns2", "192.0.2.54" },
                 { "xray_config_data", QJsonObject { { "config", QString::fromUtf8(QJsonDocument(xray).toJson()) } } } };
    }

    // As if somebody ended tun2socks
    void endAdapterProgram()
    {
        QMetaObject::invokeMethod(&m_context, [this]() { m_service->endAdapterProgram(); }, Qt::BlockingQueuedConnection);
    }

    QStringList firewallCallsAfter(qsizetype index) const
    {
        QStringList calls = m_world.calls().mid(index);
        calls.removeIf([](const QString &call) {
            return !QStringList { "block", "block without limit", "open", "deleteTun", "createTun" }.contains(call);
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
        logged.clear();
        const QtMessageHandler before = qInstallMessageHandler([](QtMsgType, const QMessageLogContext &, const QString &text) {
            logged << text; // only from this thread: the stand-in for the service logs nothing
        });
        const auto restore = qScopeGuard([before]() { qInstallMessageHandler(before); });
        XrayProtocol xray(configuration("site.example"));
        QCOMPARE(xray.start(), ErrorCode::NoError);
        QTRY_COMPARE_WITH_TIMEOUT(xray.connectionState(), Vpn::ConnectionState::Error, 10000);
        QCOMPARE(xray.lastError(), ErrorCode::Tun2SockExecutableCrashed);
        QVERIFY(!m_world.isXrayRunning());

        // The lines of tun2socks are in the log, whole and up to the last one, but not those about the user's connections.
        QCOMPARE(logged.filter("[tun2socks]"),
                 QStringList({ "[tun2socks]: \"first line\"", "[tun2socks]: \"second line\"", "[tun2socks]: \"the reason\"" }));
        QVERIFY(logged.filter("a connection").isEmpty());
    }

    void anAdapterThatNeverComes()
    {
        m_world.isAdapterSilent = true;
        XrayProtocol xray(configuration("site.example"));
        xray.setAdapterTimeout(1000);
        QCOMPARE(xray.start(), ErrorCode::NoError);
        QTRY_COMPARE_WITH_TIMEOUT(xray.connectionState(), Vpn::ConnectionState::Error, 10000);
        QCOMPARE(xray.lastError(), ErrorCode::Tun2SockExecutableCrashed);
        QCOMPARE(m_world.count("tun2socks"), 1);
        QVERIFY(!m_world.isXrayRunning());

        // The limit of one start does not end the next one.
        m_world.isAdapterSilent = false;
        QCOMPARE(xray.start(), ErrorCode::NoError);
        QTRY_VERIFY_WITH_TIMEOUT(xray.isConnected(), 20000);
        QTest::qWait(1500);
        QVERIFY(xray.isConnected());
        xray.stop();
    }

    void anAdapterThatStartsAtTheSecondTry()
    {
        m_world.isAdapterBusy = true;
        XrayProtocol xray(configuration("site.example"));
        QCOMPARE(xray.start(), ErrorCode::NoError);
        QTRY_COMPARE_WITH_TIMEOUT(m_world.count("tun2socks"), 1, 10000);
        QTest::qWait(100);
        m_world.isAdapterBusy = false;
        QTRY_VERIFY_WITH_TIMEOUT(xray.isConnected(), 5000);
        QCOMPARE(m_world.count("tun2socks"), 2);
        xray.stop();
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

    // tun2socks writes a line for each connection of the user. A wait for each of them, one inside the other, would use
    // up the stack.
    void manyLinesOfTheAdapterAtOnce()
    {
        m_world.logLines = 300;
        XrayProtocol xray(configuration("site.example"));
        int deepest = 0;
        QTimer watch;
        connect(&watch, &QTimer::timeout, this, [&deepest]() { deepest = qMax(deepest, QThread::currentThread()->loopLevel()); });
        watch.start(0);

        QCOMPARE(xray.start(), ErrorCode::NoError);
        QTRY_VERIFY_WITH_TIMEOUT(xray.isConnected(), 20000);
        QTest::qWait(1000);

        QVERIFY(xray.isConnected());
        QVERIFY(m_world.logReads >= 2); // the lines after the first one are read too
        QVERIFY2(deepest <= 5, qPrintable(QString("%1 event loops inside each other").arg(deepest)));
        xray.stop();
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

    // The connection was up before, so the user decides when the internet comes back.
    void theTrafficStaysHeldAfterAFailedReconnect_data()
    {
        QTest::addColumn<int>("failure");
        QTest::newRow("XRay does not start") << 0;
        QTest::newRow("the adapter does not start") << 1;
    }

    void theTrafficStaysHeldAfterAFailedReconnect()
    {
        QFETCH(int, failure);
        XrayProtocol xray(configuration("site.example", true));
        QCOMPARE(xray.start(), ErrorCode::NoError);
        QTRY_VERIFY_WITH_TIMEOUT(xray.isConnected(), 20000);
        xray.stopForReconnect();
        const qsizetype before = m_world.calls().size();
        bool isBlocked = false;
        connect(&xray, &VpnProtocol::trafficBlockedChanged, this, [&isBlocked](bool blocked) { isBlocked = blocked; });
        if (failure == 0) {
            m_world.isXrayBroken = true;
            QCOMPARE(xray.start(), ErrorCode::TunnelActivationFailedTrafficBlocked);
        } else {
            m_world.isAdapterBroken = true;
            QCOMPARE(xray.start(), ErrorCode::NoError);
            QTRY_COMPARE_WITH_TIMEOUT(xray.connectionState(), Vpn::ConnectionState::Error, 10000);
            QCOMPARE(xray.lastError(), ErrorCode::TunnelActivationFailedTrafficBlocked);
        }
        QVERIFY(isBlocked);
        QCOMPARE(firewallCallsAfter(before), QStringList({ "block without limit", "deleteTun" }));
        QVERIFY(!m_world.isXrayRunning());

        xray.stop();
        QCOMPARE(firewallCallsAfter(before).last(2), QStringList({ "open", "deleteTun" }));
    }

    // The service keeps the block of a reconnect for as long as it takes, so a start that hangs has to end here.
    void anAdapterThatNeverComesInAReconnect_data()
    {
        QTest::addColumn<bool>("isDnsTunnel");
        QTest::newRow("XRay") << false;
        QTest::newRow("DNS tunnel") << true;
    }

    void anAdapterThatNeverComesInAReconnect()
    {
        QFETCH(bool, isDnsTunnel);
        const QJsonObject config = configuration("site.example", true);
        XrayProtocol xray(config);
        TestableDnstt dnstt(config);
        VpnProtocol &protocol = isDnsTunnel ? static_cast<VpnProtocol &>(dnstt) : xray;
        xray.setAdapterTimeout(1000);
        dnstt.setAdapterTimeout(1000);
        const auto start = [&]() { return isDnsTunnel ? dnstt.startInnerProtocol(config) : xray.start(); };
        dnstt.answer();
        QCOMPARE(start(), ErrorCode::NoError);
        QTRY_VERIFY_WITH_TIMEOUT(protocol.isConnected(), 20000);

        bool isBlocked = false;
        connect(&protocol, &VpnProtocol::trafficBlockedChanged, this, [&isBlocked](bool blocked) { isBlocked = blocked; });
        const qsizetype before = m_world.calls().size();
        m_world.isAdapterSilent = true;
        protocol.stopForReconnect();
        QCOMPARE(start(), ErrorCode::NoError);
        QTRY_COMPARE_WITH_TIMEOUT(protocol.connectionState(), Vpn::ConnectionState::Error, 10000);
        QCOMPARE(protocol.lastError(), ErrorCode::TunnelActivationFailedTrafficBlocked);
        QVERIFY(isBlocked);
        QVERIFY(!firewallCallsAfter(before).contains("open"));
        QVERIFY(!m_world.isXrayRunning());

        protocol.stop();
        QVERIFY(firewallCallsAfter(before).contains("open"));
    }

    void aReconnectBeforeTheNetworkIsBack_data()
    {
        QTest::addColumn<int>("vpnAdapterIndex");
        QTest::newRow("the adapter of the tunnel is there") << 7;
        QTest::newRow("it is missing too") << -1;
    }

    // Only the rules of the new tunnel end the block, so they must go in without a network adapter too.
    void aReconnectBeforeTheNetworkIsBack()
    {
        QFETCH(int, vpnAdapterIndex);
        XrayProtocol xray(configuration("site.example", true));
        xray.setAdapters(3, 7);
        QCOMPARE(xray.start(), ErrorCode::NoError);
        QTRY_VERIFY_WITH_TIMEOUT(xray.isConnected(), 20000);
        QCOMPARE(m_world.count("rules of the tunnel, network adapter 3"), 1);

        bool isBlocked = false;
        connect(&xray, &VpnProtocol::trafficBlockedChanged, this, [&isBlocked](bool blocked) { isBlocked = blocked; });
        QSignalSpy routed(&xray, &VpnProtocol::trafficRouted);
        const qsizetype before = m_world.calls().size();
        m_world.isServerThere = false;
        xray.setAdapters(-1, vpnAdapterIndex);
        xray.stopForReconnect();
        QCOMPARE(xray.start(), ErrorCode::NoError);
        if (vpnAdapterIndex == -1) {
            QTRY_COMPARE_WITH_TIMEOUT(xray.connectionState(), Vpn::ConnectionState::Error, 10000);
            QCOMPARE(xray.lastError(), ErrorCode::TunnelActivationFailedTrafficBlocked);
            QVERIFY(isBlocked);
            QCOMPARE(m_world.count("rules of the tunnel, network adapter -1"), 0);
            QCOMPARE(firewallCallsAfter(before), QStringList({ "block", "deleteTun", "createTun", "block without limit", "deleteTun" }));
        } else {
            QTRY_COMPARE_WITH_TIMEOUT(routed.count(), 1, 10000);
            QTest::qWait(500);
            QCOMPARE(m_world.count("rules of the tunnel, network adapter -1"), 1);
            QVERIFY(xray.isWaitingForServer());
            QVERIFY(xray.connectionState() != Vpn::ConnectionState::Error);
            QVERIFY(!isBlocked);
        }
        QVERIFY(!firewallCallsAfter(before).contains("open"));
        xray.stop();
        QVERIFY(firewallCallsAfter(before).contains("open"));
    }

    void aLostTunnel_data()
    {
        QTest::addColumn<bool>("isKillSwitchOn");
        QTest::addColumn<bool>("isBlockRefused");
        QTest::addColumn<QStringList>("firewallCalls");
        QTest::newRow("kill switch on") << true << false << QStringList { "block without limit", "deleteTun" };
        QTest::newRow("kill switch off") << false << false << QStringList { "open", "deleteTun" };
        QTest::newRow("the service refuses") << true << true << QStringList { "block without limit", "open", "deleteTun" };
    }

    // The user connects again while the app shows the block: another object, which starts like a first connection.
    void aRetryStaysBlocked_data()
    {
        QTest::addColumn<bool>("isServerThere");
        QTest::newRow("the server answers") << true;
        QTest::newRow("the server does not answer") << false;
    }

    void aRetryStaysBlocked()
    {
        QFETCH(bool, isServerThere);
        const qsizetype before = m_world.calls().size();
        {
            XrayProtocol lost(configuration("site.example", true));
            QCOMPARE(lost.start(), ErrorCode::NoError);
            QTRY_VERIFY_WITH_TIMEOUT(lost.isConnected(), 20000);
            endAdapterProgram();
            QTRY_COMPARE_WITH_TIMEOUT(lost.connectionState(), Vpn::ConnectionState::Error, 10000);
            QVERIFY(lost.keepTrafficBlocked());
            lost.stop();
        }

        m_world.isServerThere = isServerThere;
        XrayProtocol retry(configuration("site.example", true, "server.example"));
        QVERIFY(retry.takeTrafficBlock());
        QCOMPARE(retry.start(), ErrorCode::NoError);
        QCOMPARE(m_world.xrayConfig()["dns"].toObject()["hosts"].toObject()["server.example"].toString(), "192.0.2.10");
        if (isServerThere) {
            QTRY_VERIFY_WITH_TIMEOUT(retry.isConnected(), 20000);
        } else {
            QTRY_COMPARE_WITH_TIMEOUT(retry.connectionState(), Vpn::ConnectionState::Error, 40000);
            QCOMPARE(retry.lastError(), ErrorCode::TunnelNoAnswerTrafficBlocked);
        }
        QVERIFY(!firewallCallsAfter(before).contains("open"));
        retry.stop();
        QVERIFY(firewallCallsAfter(before).contains("open"));
    }

    // The app gives such an object up without starting it, and the block has to outlive that.
    void aBlockThatIsNotTakenOverStays()
    {
        m_world.isBlockRefused = true;
        const qsizetype before = m_world.calls().size();
        {
            XrayProtocol xray(configuration("site.example", true));
            QVERIFY(!xray.takeTrafficBlock());
            TestableDnstt dnsTunnel(configuration("site.example", true));
            QVERIFY(!dnsTunnel.takeTrafficBlock());
        }
        QVERIFY(!firewallCallsAfter(before).contains("open"));
    }

    // After the service has ended and is back, the app asks for the block first and then ends the old tunnel.
    void theEndLeavesTheBlockOfTheApp_data()
    {
        QTest::addColumn<bool>("isBlocked");
        QTest::newRow("blocked") << true;
        QTest::newRow("kill switch off") << false;
    }

    void theEndLeavesTheBlockOfTheApp()
    {
        QFETCH(bool, isBlocked);
        const QJsonObject config = configuration("site.example", isBlocked);
        const auto end = [isBlocked](VpnProtocol &protocol) {
            if (isBlocked) {
                protocol.leaveTrafficBlock();
            }
            protocol.stop();
        };
        qsizetype before = 0;
        {
            XrayProtocol xray(config);
            QCOMPARE(xray.start(), ErrorCode::NoError);
            QTRY_VERIFY_WITH_TIMEOUT(xray.isConnected(), 20000);
            before = m_world.calls().size();
            end(xray);
            QVERIFY(!m_world.isXrayRunning());
        }
        QCOMPARE(firewallCallsAfter(before).contains("open"), !isBlocked);
        {
            TestableDnstt dnsTunnel(config);
            QCOMPARE(dnsTunnel.waitForServer(config), ErrorCode::NoError);
            dnsTunnel.answer();
            QTRY_VERIFY_WITH_TIMEOUT(dnsTunnel.isConnected(), 20000);
            before = m_world.calls().size();
            end(dnsTunnel);
            QVERIFY(!m_world.isXrayRunning());
        }
        QCOMPARE(firewallCallsAfter(before).contains("open"), !isBlocked);
        before = m_world.calls().size();
        {
            OpenVpnProtocol openVpn(config);
            end(openVpn);
        }
        QCOMPARE(firewallCallsAfter(before).contains("open"), !isBlocked);
    }

    void aRetryOfTheDnsTunnelStaysBlocked()
    {
        const QJsonObject config = configuration("site.example", true);
        TestableDnstt retry(config);
        retry.setServerTimeout(50);
        const qsizetype before = m_world.calls().size();
        QVERIFY(retry.takeTrafficBlock());
        QCOMPARE(retry.waitForServer(config), ErrorCode::NoError);
        QTRY_COMPARE_WITH_TIMEOUT(retry.connectionState(), Vpn::ConnectionState::Error, 10000);
        QCOMPARE(retry.lastError(), ErrorCode::TunnelNoAnswerTrafficBlocked);
        QVERIFY(!firewallCallsAfter(before).contains("open"));

        // And another try with one more object
        QVERIFY(retry.keepTrafficBlocked());
        retry.stop();
        QVERIFY(!firewallCallsAfter(before).contains("open"));
        TestableDnstt last(config);
        QVERIFY(last.takeTrafficBlock());
        last.stop();
        QCOMPARE(firewallCallsAfter(before).last(), "open");
    }

    void onlyABlockedStartKnowsTheAddress()
    {
        XrayProtocol xray(configuration("site.example", false, "server.example"));
        QCOMPARE(xray.start(), ErrorCode::NoError);
        QVERIFY(!m_world.xrayConfig().contains("dns"));
        QTRY_VERIFY_WITH_TIMEOUT(xray.isConnected(), 20000);
        xray.stopForReconnect();
        QCOMPARE(xray.start(), ErrorCode::NoError);
        QVERIFY(!m_world.xrayConfig().contains("dns"));
        xray.stop();
        QVERIFY(!xray.keepTrafficBlocked());
    }

    // The program of the network adapter ends while everything works.
    void aLostTunnel()
    {
        QFETCH(bool, isKillSwitchOn);
        QFETCH(bool, isBlockRefused);
        QFETCH(QStringList, firewallCalls);
        const bool isHeld = isKillSwitchOn && !isBlockRefused;
        m_world.isBlockRefused = isBlockRefused;
        XrayProtocol xray(configuration("site.example", isKillSwitchOn));
        bool isBlocked = false;
        connect(&xray, &VpnProtocol::trafficBlockedChanged, this, [&isBlocked](bool blocked) { isBlocked = blocked; });
        QCOMPARE(xray.start(), ErrorCode::NoError);
        QTRY_VERIFY_WITH_TIMEOUT(xray.isConnected(), 20000);

        const qsizetype before = m_world.calls().size();
        endAdapterProgram();
        QTRY_COMPARE_WITH_TIMEOUT(xray.connectionState(), Vpn::ConnectionState::Error, 10000);
        QCOMPARE(xray.lastError(),
                 isHeld ? ErrorCode::TunnelActivationFailedTrafficBlocked : ErrorCode::Tun2SockExecutableCrashed);
        QCOMPARE(isBlocked, isHeld);
        QCOMPARE(firewallCallsAfter(before), firewallCalls);
        if (!isHeld) {
            return;
        }

        // The computer wakes up, or its network has changed.
        xray.stopForReconnect();
        QCOMPARE(xray.start(), ErrorCode::NoError);
        QTRY_VERIFY_WITH_TIMEOUT(xray.isConnected(), 20000);
        QVERIFY(!firewallCallsAfter(before).contains("open"));
        xray.stop();
        QCOMPARE(firewallCallsAfter(before).last(2), QStringList({ "open", "deleteTun" }));
    }

    void aLostDnsTunnel_data()
    {
        QTest::addColumn<bool>("isAdapterProgram");
        QTest::newRow("the program of the adapter ends") << true;
        QTest::newRow("dnstt-client ends") << false;
    }

    void aLostDnsTunnel()
    {
        QFETCH(bool, isAdapterProgram);
        const QJsonObject config = configuration("site.example", true);
        TestableDnstt dnstt(config);
        bool isBlocked = false;
        connect(&dnstt, &VpnProtocol::trafficBlockedChanged, this, [&isBlocked](bool blocked) { isBlocked = blocked; });
        dnstt.answer();
        QCOMPARE(dnstt.startInnerProtocol(config), ErrorCode::NoError);
        QTRY_VERIFY_WITH_TIMEOUT(dnstt.isConnected(), 10000);

        const qsizetype before = m_world.calls().size();
        isAdapterProgram ? endAdapterProgram() : dnstt.exitClient();
        QTRY_COMPARE_WITH_TIMEOUT(dnstt.connectionState(), Vpn::ConnectionState::Error, 10000);
        QCOMPARE(dnstt.lastError(), ErrorCode::TunnelActivationFailedTrafficBlocked);
        QVERIFY(isBlocked);
        QVERIFY(!firewallCallsAfter(before).contains("open"));
        QCOMPARE(firewallCallsAfter(before).first(), "block without limit");

        // A retry that fails stays blocked too.
        dnstt.stopForReconnect();
        QCOMPARE(dnstt.start(), ErrorCode::TunnelActivationFailedTrafficBlocked);
        QVERIFY(isBlocked);
        QVERIFY(!firewallCallsAfter(before).contains("open"));
        dnstt.stop();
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
            QCOMPARE(dnstt.start(), ErrorCode::TunnelActivationFailedTrafficBlocked);
            QCOMPARE(firewallCallsAfter(before), QStringList { "block without limit" });
            dnstt.stop();
        }
        QCOMPARE(firewallCallsAfter(before).contains("open"), isKillSwitchOn);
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
