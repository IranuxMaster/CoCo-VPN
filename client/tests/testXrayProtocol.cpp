#include <QElapsedTimer>
#include <QFile>
#include <QJsonArray>
#include <QJsonDocument>
#include <QMutex>
#include <QPointer>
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

    // Later the name could be looked up only through the tunnel, which needs the server. "hostName" of an imported profile
    // can be another host than the server.
    void withTheKillSwitchTheServerKeepsItsAddress_data()
    {
        QTest::addColumn<bool>("isBlockRefused");
        QTest::newRow("ordinary") << false;
        QTest::newRow("strict") << true;
    }

    void withTheKillSwitchTheServerKeepsItsAddress()
    {
        QFETCH(bool, isBlockRefused);
        m_world.isBlockRefused = isBlockRefused;
        XrayProtocol xray(configuration("site.example", true, "localhost"));
        const auto hosts = [this]() { return m_world.xrayConfig()["dns"].toObject()["hosts"].toObject(); };
        const QJsonObject expected { { "localhost", "127.0.0.1" } };
        QCOMPARE(xray.start(), ErrorCode::NoError);
        QCOMPARE(hosts(), expected);
        QTRY_VERIFY_WITH_TIMEOUT(xray.isConnected(), 20000);
        xray.stopForReconnect();
        QCOMPARE(xray.start(), ErrorCode::NoError);
        QCOMPARE(hosts(), expected);
        xray.stop();
    }

    // The app gives the retry "hostName" as an address, so the server's own address has to come from the connection before.
    void aRetryWhileBlockedKnowsTheServersAddress()
    {
        {
            // In capitals, so that no other test has given this name an address. "hostName" is the same name, as in the app.
            QJsonObject config = configuration("site.example", true, "LocalHost");
            config["hostName"] = "LocalHost";
            XrayProtocol lost(config);
            QCOMPARE(lost.start(), ErrorCode::NoError);
            QTRY_VERIFY_WITH_TIMEOUT(lost.isConnected(), 20000);
            endAdapterProgram();
            QTRY_COMPARE_WITH_TIMEOUT(lost.connectionState(), Vpn::ConnectionState::Error, 10000);
            QVERIFY(lost.keepTrafficBlocked());
            lost.stop();
        }
        // The app gives a retry the address in place of the name; the profile still holds the name.
        QJsonObject config = configuration("site.example", true, "LocalHost");
        config["hostName"] = "192.0.2.99";
        XrayProtocol retry(config);
        QVERIFY(retry.takeTrafficBlock());
        QCOMPARE(retry.start(), ErrorCode::NoError);
        QCOMPARE(m_world.xrayConfig()["dns"].toObject()["hosts"].toObject()["LocalHost"].toString(), "127.0.0.1");
        retry.stop();
    }

    void aRetryWhileBlockedWithANewNameGetsTheAppsAddress()
    {
        XrayProtocol retry(configuration("site.example", true, "server.invalid"));
        QVERIFY(retry.takeTrafficBlock());
        QCOMPARE(retry.start(), ErrorCode::NoError);
        QCOMPARE(m_world.xrayConfig()["dns"].toObject()["hosts"].toObject()["server.invalid"].toString(), "192.0.2.10");
        retry.stop();
    }

    void aProfileWithItsOwnAddress_data()
    {
        QTest::addColumn<QString>("strategy");
        QTest::addColumn<QString>("used");
        QTest::addColumn<QString>("address");
        QTest::newRow("used by XRay") << "UseIPv6" << "UseIPv6" << "192.0.2.77";
        QTest::newRow("not used by XRay") << "AsIs" << "UseIPv4" << "127.0.0.1";
    }

    void aProfileWithItsOwnAddress()
    {
        QFETCH(QString, strategy);
        QFETCH(QString, used);
        QFETCH(QString, address);
        QJsonObject config = configuration("site.example", true, "localhost");
        QJsonObject data = config["xray_config_data"].toObject();
        QJsonObject profile = QJsonDocument::fromJson(data["config"].toString().toUtf8()).object();
        profile["dns"] = QJsonObject { { "hosts", QJsonObject { { "localhost", "192.0.2.77" } } } };
        QJsonArray outbounds = profile["outbounds"].toArray();
        QJsonObject outbound = outbounds[0].toObject();
        QJsonObject stream = outbound["streamSettings"].toObject();
        stream["sockopt"] = QJsonObject { { "domainStrategy", strategy } };
        outbound["streamSettings"] = stream;
        outbounds[0] = outbound;
        profile["outbounds"] = outbounds;
        data["config"] = QString::fromUtf8(QJsonDocument(profile).toJson());
        config["xray_config_data"] = data;

        XrayProtocol xray(config);
        QCOMPARE(xray.start(), ErrorCode::NoError);
        const QJsonObject started = m_world.xrayConfig();
        QCOMPARE(started["dns"].toObject()["hosts"].toObject()["localhost"].toString(), address);
        QCOMPARE(started["outbounds"].toArray()[0].toObject()["streamSettings"].toObject()["sockopt"].toObject()["domainStrategy"].toString(),
                 used);
        xray.stop();
    }

    void withoutTheKillSwitchXrayLooksTheNameUp()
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
