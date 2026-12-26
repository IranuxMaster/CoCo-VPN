#include <QCryptographicHash>
#include <QElapsedTimer>
#include <QEventLoop>
#include <QFile>
#include <QHostAddress>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QNetworkProxy>
#include <QProcess>
#include <QRandomGenerator>
#include <QTcpServer>
#include <QTcpSocket>
#include <QTemporaryDir>
#include <QTest>
#include <QTimer>
#include <QUdpSocket>
#include <QUuid>

#include <algorithm>
#include <memory>

#include <libssh/libssh.h>

#include "utils/testCoreController.h"
#include "core/utils/constants/protocolConstants.h"
#include "core/utils/containers/containerUtils.h"
#include "core/protocols/serverAnswerCheck.h"
#include "core/utils/dnstt/dnsttUtils.h"
#include "secureQSettings.h"
#include "utils/testUtils.h"
#include "vpnConnection.h"

using namespace amnezia;
using namespace amnezia::test;

// CoCo DNS tunnel (docs/plans/D1-dns-tunnel.md): installs the container over SSH the way the app does, then moves
// data through it:
//
//   this test -> SOCKS (xray) -> dnstt-client -> DNS resolver -> container UDP 53 (dnstt-server -> xray) -> this test
//
// The client side runs the real dnstt-client and xray with the arguments and the config the app builds. What it does
// not cover: DnsttProtocol itself (routes, TUN, kill switch), Windows, Android, a delegated domain on the internet.
class TestDnsttTunnel : public QObject
{
    Q_OBJECT

private:
    static constexpr int uploadSize = 64 * 1024;
    static constexpr int downloadSize = 256 * 1024;
    static constexpr int hashSize = 32;
    static constexpr int transferTimeoutMs = 120000;
    // Several times what a working tunnel needs for the first byte.
    static constexpr int refusedTimeoutMs = 25000;

    TestCoreController *m_coreController = nullptr;
    SecureQSettings *m_settings = nullptr;
    QString m_serverId;
    QString m_domain = QStringLiteral("t.coco-ci.example");
    QTemporaryDir m_dir;
    QString m_xrayPath;
    QJsonObject m_clientConfig;
    QStringList m_containerIps;
    std::unique_ptr<QProcess> m_leftClient; // a dnstt-client whose server has started again meanwhile
    int m_leftClientPort = 0;
    QByteArray m_leftClientOutput;
    QUdpSocket m_localDns; // like systemd-resolved: another DNS server, on an address the tunnel does not use

    struct Transfer
    {
        bool complete = false;
        QString peer; // the address the bytes came from, empty when no connection arrived
        qint64 elapsedMs = 0;
    };

    // The two programs on the person's side of the tunnel.
    struct Client
    {
        QProcess dnstt;
        QProcess xray;
        int socksPort = 0;

        ~Client()
        {
            for (QProcess *process : { &xray, &dnstt }) {
                if (process->state() != QProcess::NotRunning) {
                    process->kill();
                    process->waitForFinished(5000);
                }
            }
        }
    };

    static QByteArray randomBytes(int size)
    {
        QByteArray bytes(size, Qt::Uninitialized);
        for (char &c : bytes) {
            c = static_cast<char>(QRandomGenerator::global()->bounded(256));
        }
        return bytes;
    }

    // Where the test server listens: an address of this machine that is not in a private range, because XRay does not
    // let VPN users reach private addresses from the server.
    static QHostAddress targetAddress()
    {
        return QHostAddress(getEnvValue("COCO_TEST_TARGET_ADDRESS"));
    }

    static int freePort()
    {
        QTcpServer server;
        return server.listen(QHostAddress::LocalHost, 0) ? server.serverPort() : -1;
    }

    static bool waitForPort(int port, int timeoutMs)
    {
        QElapsedTimer timer;
        timer.start();
        while (timer.elapsed() < timeoutMs) {
            QTcpSocket probe;
            probe.setProxy(QNetworkProxy::NoProxy);
            probe.connectToHost(QHostAddress::LocalHost, static_cast<quint16>(port));
            if (probe.waitForConnected(500)) {
                return true;
            }
            QTest::qWait(200);
        }
        return false;
    }

    static QString runDocker(const QStringList &arguments)
    {
        QProcess docker;
        docker.start("docker", arguments);
        if (!docker.waitForFinished(60000) || docker.exitCode() != 0) {
            qWarning() << "docker" << arguments.value(0) << "failed:" << docker.readAllStandardError();
            return {};
        }
        return QString::fromUtf8(docker.readAllStandardOutput()).trimmed();
    }

    // Sends random bytes to a server in this process and gets others back, both checked. socksPort 0: no tunnel.
    static Transfer transfer(int socksPort, int timeoutMs)
    {
        Transfer result;
        const QByteArray upload = randomBytes(uploadSize);
        const QByteArray download = randomBytes(downloadSize);

        QTcpServer server;
        server.setProxy(QNetworkProxy::NoProxy);
        if (!server.listen(targetAddress(), 0)) {
            qWarning() << "The test server could not listen:" << server.errorString();
            return result;
        }

        QEventLoop loop;
        QByteArray received;
        QObject::connect(&server, &QTcpServer::newConnection, &loop, [&] {
            QTcpSocket *peer = server.nextPendingConnection();
            result.peer = peer->peerAddress().toString();
            QObject::connect(peer, &QTcpSocket::readyRead, &loop, [&, peer] {
                received += peer->readAll();
                if (received.size() == uploadSize) {
                    peer->write(QCryptographicHash::hash(received, QCryptographicHash::Sha256) + download);
                }
            });
        });

        QTcpSocket client;
        client.setProxy(socksPort > 0 ? QNetworkProxy(QNetworkProxy::Socks5Proxy, "127.0.0.1", static_cast<quint16>(socksPort))
                                      : QNetworkProxy(QNetworkProxy::NoProxy));
        QByteArray reply;
        QObject::connect(&client, &QTcpSocket::connected, &loop, [&] { client.write(upload); });
        QObject::connect(&client, &QTcpSocket::readyRead, &loop, [&] {
            reply += client.readAll();
            if (reply.size() >= hashSize + downloadSize) {
                loop.quit();
            }
        });
        QObject::connect(&client, &QTcpSocket::errorOccurred, &loop, [&] { loop.quit(); });
        QTimer::singleShot(timeoutMs, &loop, &QEventLoop::quit);

        QElapsedTimer timer;
        timer.start();
        client.connectToHost(server.serverAddress(), server.serverPort());
        loop.exec();
        result.elapsedMs = timer.elapsed();
        result.complete = received == upload
                && reply == QCryptographicHash::hash(upload, QCryptographicHash::Sha256) + download;
        return result;
    }

    // What the app asks before it says "Connected" over XRay, here through the real one. The target is in this process.
    static bool isServerAnswering(int socksPort, int limitMs)
    {
        QTcpServer server;
        server.setProxy(QNetworkProxy::NoProxy);
        if (!server.listen(targetAddress(), 0)) {
            qWarning() << "The test server could not listen:" << server.errorString();
            return false;
        }
        QEventLoop loop;
        QObject::connect(&server, &QTcpServer::newConnection, &loop, [&] {
            QTcpSocket *peer = server.nextPendingConnection();
            QObject::connect(peer, &QTcpSocket::readyRead, peer, [peer] { peer->write(peer->readAll()); });
        });

        bool isAnswering = false;
        ServerAnswerCheck check({ static_cast<quint16>(socksPort), {}, {} },
                                { { targetAddress().toString(), server.serverPort(), ServerAnswerCheck::Target::Greeting::Dns } });
        QObject::connect(&check, &ServerAnswerCheck::answered, &loop, [&] {
            isAnswering = true;
            loop.quit();
        });
        QObject::connect(&check, &ServerAnswerCheck::noAnswer, &loop, &QEventLoop::quit);
        check.start(limitMs);
        loop.exec();
        return isAnswering;
    }

    void startClient(Client &client, const QString &publicKey)
    {
        const dnstt::Resolver resolver = dnstt::parseResolver(getEnvValue("COCO_TEST_DNS_RESOLVER"));
        QVERIFY2(resolver.isValid(), "COCO_TEST_DNS_RESOLVER should be a resolver, for example udp:127.0.0.1:5300");

        const int tunnelPort = freePort();
        QVERIFY(tunnelPort > 0);
        client.dnstt.setProcessChannelMode(QProcess::ForwardedChannels);
        client.dnstt.start(getEnvValue("COCO_TEST_DNSTT_CLIENT"),
                           dnstt::clientArguments(resolver, publicKey, m_domain, tunnelPort));
        QVERIFY2(client.dnstt.waitForStarted(), "dnstt-client should start");

        QJsonObject config = dnstt::xrayConfigForLocalPort(m_clientConfig, tunnelPort);
        QVERIFY2(!config.isEmpty(), "The client config should have a VLESS outbound");
        client.socksPort = freePort();
        QVERIFY(client.socksPort > 0);
        QJsonArray inbounds = config.value("inbounds").toArray();
        QCOMPARE(inbounds.size(), 1);
        QJsonObject inbound = inbounds.at(0).toObject();
        inbound["port"] = client.socksPort;
        inbounds[0] = inbound;
        config["inbounds"] = inbounds;

        const QString configPath = m_dir.filePath(QString("client-%1.json").arg(client.socksPort));
        QFile file(configPath);
        QVERIFY(file.open(QIODevice::WriteOnly));
        file.write(QJsonDocument(config).toJson());
        file.close();

        client.xray.setProcessChannelMode(QProcess::ForwardedChannels);
        client.xray.start(m_xrayPath, { "run", "-config", configPath });
        QVERIFY2(client.xray.waitForStarted(), "xray should start");
        QVERIFY2(waitForPort(client.socksPort, 15000), "xray should listen on its SOCKS port");
    }

    // One full transfer that has to come out of the container.
    void verifyTunnelWorks(const QString &publicKey)
    {
        Client client;
        startClient(client, publicKey);
        if (QTest::currentTestFailed()) {
            return;
        }
        const Transfer result = transfer(client.socksPort, transferTimeoutMs);
        qInfo().noquote() << QString("DNS tunnel: %1 bytes up, %2 bytes down, complete=%3, %4 ms, from the container=%5")
                                     .arg(uploadSize).arg(downloadSize).arg(result.complete).arg(result.elapsedMs)
                                     .arg(m_containerIps.contains(result.peer));
        QVERIFY2(result.complete, "The data should arrive unchanged in both directions");
        QVERIFY2(m_containerIps.contains(result.peer), "The connection should come from the tunnel's container");
    }

    // Opens a connection to the client that was left running, and returns all it has written so far.
    QByteArray askLeftClient()
    {
        QTcpSocket probe;
        probe.setProxy(QNetworkProxy::NoProxy);
        probe.connectToHost(QHostAddress::LocalHost, static_cast<quint16>(m_leftClientPort));
        probe.waitForConnected(500);
        QTest::qWait(1000);
        m_leftClientOutput += m_leftClient->readAll();
        return m_leftClientOutput;
    }

    QString publicKey() const
    {
        return m_clientConfig.value(QLatin1String(protocols::dnstt::block)).toObject()
                .value(QLatin1String(protocols::dnstt::publicKey)).toString();
    }

private slots:
    void initTestCase()
    {
        const QString testOrg = "AmneziaVPN-Test-" + QUuid::createUuid().toString();
        m_settings = new SecureQSettings(testOrg, "amnezia-client", nullptr, false);
        auto vpnConnection = QSharedPointer<VpnConnection>::create(nullptr, nullptr);
        m_coreController = new TestCoreController(vpnConnection, m_settings, nullptr, this);
        ssh_init();

        for (const char *variable : { "SELF_HOSTED_SERVER_HOST_NAME", "SELF_HOSTED_SERVER_USER_NAME", "SELF_HOSTED_SERVER_PASSWORD",
                                      "COCO_TEST_DNSTT_CLIENT", "COCO_TEST_DNS_RESOLVER", "COCO_TEST_TARGET_ADDRESS",
                                      "COCO_TEST_SERVER_ADDRESS" }) {
            if (getEnvValue(variable).isEmpty()) {
                QSKIP(qPrintable(QString("Set ") + variable));
            }
        }

        ServerCredentials credentials;
        credentials.hostName = getEnvValue("SELF_HOSTED_SERVER_HOST_NAME");
        credentials.userName = getEnvValue("SELF_HOSTED_SERVER_USER_NAME");
        credentials.secretData = getEnvValue("SELF_HOSTED_SERVER_PASSWORD");
        credentials.port = getEnvValue("SELF_HOSTED_SERVER_SSH_PORT").toInt();
        QVERIFY(credentials.isValid());
        QVERIFY2(trustTestServer(credentials), "The test server should present a host key");

        m_coreController->m_installController->addEmptyServer(credentials);
        m_serverId = m_coreController->m_serversRepository->defaultServerId();
        QVERIFY(!m_serverId.isEmpty());

        QVERIFY2(m_localDns.bind(QHostAddress("127.0.0.101"), 53, QAbstractSocket::DontShareAddress),
                 qPrintable(m_localDns.errorString()));
    }

    void cleanupTestCase()
    {
        if (!m_serverId.isEmpty()) {
            m_coreController->m_installController->removeAllContainers(m_serverId);
        }
        ssh_finalize();
        m_settings->clearSettings();
        delete m_coreController;
        delete m_settings;
    }

    void refusesBusyPort_data()
    {
        QTest::addColumn<QString>("addressPrefix");
        QTest::newRow("found by the script") << "";
        // An IPv6 socket on the same address: the script does not count it, but Docker cannot start the container.
        QTest::newRow("found by Docker") << "::ffff:";
    }

    // Another DNS server where the tunnel has to listen: the install says so and leaves no container behind.
    void refusesBusyPort()
    {
        QFETCH(QString, addressPrefix);
        QProcess other;
        const QString program = QStringLiteral(
                "import socket, sys\n"
                "address = sys.argv[1]\n"
                "s = socket.socket(socket.AF_INET6 if ':' in address else socket.AF_INET, socket.SOCK_DGRAM)\n"
                "s.bind((address, 53))\n"
                "print('ready', flush=True)\n"
                "sys.stdin.read()\n");
        other.start("/usr/bin/python3", { "-c", program, addressPrefix + getEnvValue("COCO_TEST_SERVER_ADDRESS") });
        QVERIFY2(other.waitForReadyRead(10000) && other.readAllStandardOutput().startsWith("ready"),
                 other.readAllStandardError().constData());

        m_coreController->m_installController->setDnsttInstallHints(m_domain, QString());
        bool wasInstalled = false;
        const ErrorCode error = m_coreController->m_installController->installContainer(
                m_serverId, DockerContainer::Dnstt, 53, TransportProto::Udp, wasInstalled);
        QCOMPARE(error, ErrorCode::ServerFixedPortBusyError);
        QVERIFY(!wasInstalled);

        const auto server = m_coreController->m_serversRepository->selfHostedAdminConfig(m_serverId);
        QVERIFY(server.has_value());
        QVERIFY(!server->containers.contains(DockerContainer::Dnstt));
        // The header line shows that docker answered.
        const QString name = ContainerUtils::containerToString(DockerContainer::Dnstt);
        QCOMPARE(runDocker({ "ps", "-a", "--filter", "name=" + name, "--format", "table {{.Names}}" }), QString("NAMES"));
        QCOMPARE(other.state(), QProcess::Running);
        other.closeWriteChannel();
        QVERIFY(other.waitForFinished(5000));
    }

    void installsContainer()
    {
        QCOMPARE(m_localDns.state(), QAbstractSocket::BoundState);
        m_coreController->m_installController->setDnsttInstallHints(m_domain, QString());
        bool wasInstalled = false;
        const ErrorCode error = m_coreController->m_installController->installContainer(
                m_serverId, DockerContainer::Dnstt, 53, TransportProto::Udp, wasInstalled);
        QCOMPARE(error, ErrorCode::NoError);
        QVERIFY(wasInstalled);

        const auto server = m_coreController->m_serversRepository->selfHostedAdminConfig(m_serverId);
        QVERIFY(server.has_value());
        const ContainerConfig container = server->containerConfig(DockerContainer::Dnstt);
        m_clientConfig = QJsonDocument::fromJson(container.protocolConfig.nativeConfig().toUtf8()).object();
        QCOMPARE(m_clientConfig.value(QLatin1String(protocols::dnstt::block)).toObject()
                         .value(QLatin1String(protocols::dnstt::domain)).toString(), m_domain);
        QVERIFY(dnstt::isValidPublicKey(publicKey()));

        const QString name = ContainerUtils::containerToString(DockerContainer::Dnstt);
        m_containerIps = runDocker({ "inspect", "-f", "{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}", name })
                                 .split(' ', Qt::SkipEmptyParts);
        QVERIFY(!m_containerIps.isEmpty());
        QCOMPARE(runDocker({ "inspect", "-f", "{{range .HostConfig.PortBindings}}{{range .}}{{.HostIp}}:{{.HostPort}} {{end}}{{end}}", name }),
                 getEnvValue("COCO_TEST_SERVER_ADDRESS") + ":53");

        // The client runs the same XRay release as the server.
        m_xrayPath = m_dir.filePath("xray");
        runDocker({ "cp", name + ":/usr/bin/xray", m_xrayPath });
        QVERIFY(QFile::exists(m_xrayPath));
    }

    // Without the tunnel the same transfer works but does not come from the container, so the address is a real proof.
    void directTransferIsToldApart()
    {
        QVERIFY(!m_containerIps.isEmpty());
        const Transfer result = transfer(0, 10000);
        QVERIFY(result.complete);
        QVERIFY(!m_containerIps.contains(result.peer));
    }

    void movesDataThroughTheTunnel()
    {
        QVERIFY(!m_clientConfig.isEmpty());
        verifyTunnelWorks(publicKey());
    }

    // The client does not notice a server that starts again until minutes later. The other cases run meanwhile;
    // theClientSaysThatItsSessionIsLost() looks at the end.
    void theServerStartsAgain()
    {
        QVERIFY(!m_clientConfig.isEmpty());
        const dnstt::Resolver resolver = dnstt::parseResolver(getEnvValue("COCO_TEST_DNS_RESOLVER"));
        m_leftClientPort = freePort();
        QVERIFY(m_leftClientPort > 0);
        m_leftClient = std::make_unique<QProcess>();
        m_leftClient->setProcessChannelMode(QProcess::MergedChannels);
        m_leftClient->start(getEnvValue("COCO_TEST_DNSTT_CLIENT"),
                            dnstt::clientArguments(resolver, publicKey(), m_domain, m_leftClientPort));
        QVERIFY2(m_leftClient->waitForStarted(), "dnstt-client should start");
        QTRY_VERIFY2_WITH_TIMEOUT(askLeftClient().contains("begin stream"), "The server should answer", refusedTimeoutMs);

        const QString name = ContainerUtils::containerToString(DockerContainer::Dnstt);
        const QString before = runDocker({ "exec", name, "pidof", "dnstt-server" });
        QVERIFY(!before.isEmpty());
        runDocker({ "exec", name, "killall", "dnstt-server" });
        QTest::qWait(5000); // start.sh starts it again after two seconds
        const QString after = runDocker({ "exec", name, "pidof", "dnstt-server" });
        QVERIFY(!after.isEmpty() && after != before);
        verifyTunnelWorks(publicKey());
    }

    void theServerCheckFindsTheServer()
    {
        QVERIFY(!m_clientConfig.isEmpty());
        Client client;
        startClient(client, publicKey());
        if (QTest::currentTestFailed()) {
            return;
        }
        QVERIFY(isServerAnswering(client.socksPort, refusedTimeoutMs));
    }

    // DnsttProtocol waits a minute for the line dnstt-client writes after its handshake. A slow resolver must fit into
    // half of that.
    void theHandshakeFitsWithSlowAnswers()
    {
        QVERIFY(!m_clientConfig.isEmpty());
        constexpr int delayMs = 1000;
        constexpr int handshakeLimitMs = 30000;
        const dnstt::Resolver resolver = dnstt::parseResolver(getEnvValue("COCO_TEST_DNS_RESOLVER"));
        const QHostAddress resolverAddress(resolver.ip);
        const auto resolverPort = static_cast<quint16>(resolver.address.section(':', -1).toUInt());
        QVERIFY(!resolverAddress.isNull() && resolverPort > 0);

        // A resolver that holds back every answer
        QUdpSocket front;
        QUdpSocket back;
        QVERIFY(front.bind(QHostAddress::LocalHost));
        QVERIFY(back.bind(QHostAddress::LocalHost));
        QHostAddress askerAddress;
        quint16 askerPort = 0;
        connect(&front, &QUdpSocket::readyRead, this, [&] {
            while (front.hasPendingDatagrams()) {
                QByteArray question(static_cast<int>(front.pendingDatagramSize()), Qt::Uninitialized);
                front.readDatagram(question.data(), question.size(), &askerAddress, &askerPort);
                back.writeDatagram(question, resolverAddress, resolverPort);
            }
        });
        connect(&back, &QUdpSocket::readyRead, this, [&] {
            while (back.hasPendingDatagrams()) {
                QByteArray answer(static_cast<int>(back.pendingDatagramSize()), Qt::Uninitialized);
                back.readDatagram(answer.data(), answer.size());
                QTimer::singleShot(delayMs, &front, [&, answer] { front.writeDatagram(answer, askerAddress, askerPort); });
            }
        });

        const int tunnelPort = freePort();
        QVERIFY(tunnelPort > 0);
        const dnstt::Resolver slowResolver = dnstt::parseResolver(QStringLiteral("udp:127.0.0.1:%1").arg(front.localPort()));
        QVERIFY(slowResolver.isValid());
        Client client;
        client.dnstt.setProcessChannelMode(QProcess::MergedChannels);
        client.dnstt.start(getEnvValue("COCO_TEST_DNSTT_CLIENT"),
                           dnstt::clientArguments(slowResolver, publicKey(), m_domain, tunnelPort));
        QVERIFY2(client.dnstt.waitForStarted(), "dnstt-client should start");

        QElapsedTimer timer;
        timer.start();
        QTcpSocket probe;
        probe.setProxy(QNetworkProxy::NoProxy);
        QByteArray output;
        while (!output.contains("begin stream") && timer.elapsed() < handshakeLimitMs) {
            if (probe.state() == QAbstractSocket::UnconnectedState) {
                probe.connectToHost(QHostAddress::LocalHost, static_cast<quint16>(tunnelPort));
            }
            QTest::qWait(50);
            output += client.dnstt.readAll();
        }
        qInfo().noquote() << QString("DNS tunnel handshake with answers %1 ms late: %2 ms").arg(delayMs).arg(timer.elapsed());
        QVERIFY2(output.contains("begin stream"), output.constData());
        QVERIFY2(timer.elapsed() >= delayMs, "The answers should have been held back");
    }

    void refusesWrongServerKey()
    {
        QVERIFY(!m_clientConfig.isEmpty());
        QString wrongKey = publicKey();
        wrongKey[10] = wrongKey.at(10) == QLatin1Char('0') ? QLatin1Char('1') : QLatin1Char('0');
        {
            Client client;
            startClient(client, wrongKey);
            if (QTest::currentTestFailed()) {
                return;
            }
            const Transfer result = transfer(client.socksPort, refusedTimeoutMs);
            QVERIFY(!result.complete);
            QVERIFY2(result.peer.isEmpty(), "No connection should get through with another server's key");
        }
        // The server is still fine: only the key made the difference.
        verifyTunnelWorks(publicKey());
    }

    // The app connects again when it reads this. Another wording in a new version of the client has to fail here.
    // The line does not come from a tunnel that is only slow. Measured on 2026-12-26, a busy tunnel for 330 s each with
    // 100, 30, 10 and 4 DNS packets a second, delayed by 0.2, 0.5, 1 and 1.5 s: never, while "opening stream: timeout",
    // which isSessionLost() passes over, came 0, 3, 3 and 9 times.
    void theClientSaysThatItsSessionIsLost()
    {
        QVERIFY(m_leftClient);
        constexpr int noticedLimitMs = 270000; // four minutes and a little
        QElapsedTimer timer;
        timer.start();
        bool isLost = false;
        while (!isLost && timer.elapsed() < noticedLimitMs) {
            const QList<QByteArray> lines = askLeftClient().split('\n');
            isLost = std::any_of(lines.cbegin(), lines.cend(), dnstt::isSessionLost);
            QTest::qWait(1000);
        }
        qInfo().noquote() << QString("DNS tunnel: a lost session seen %1 ms into this case").arg(timer.elapsed());
        QVERIFY2(isLost, m_leftClientOutput.right(2000).constData());
        QCOMPARE(m_leftClient->state(), QProcess::Running);
        m_leftClient->kill();
        m_leftClient->waitForFinished(5000);
        verifyTunnelWorks(publicKey());
    }

    void stopsWithTheContainer()
    {
        QVERIFY(!m_clientConfig.isEmpty());
        QCOMPARE(m_coreController->m_installController->removeAllContainers(m_serverId), ErrorCode::NoError);

        Client client;
        startClient(client, publicKey());
        if (QTest::currentTestFailed()) {
            return;
        }
        const Transfer result = transfer(client.socksPort, refusedTimeoutMs);
        QVERIFY(!result.complete);
        QVERIFY2(result.peer.isEmpty(), "Nothing should get through once the container is gone");
        QVERIFY2(!isServerAnswering(client.socksPort, refusedTimeoutMs), "XRay's own port is not the server");
    }
};

QTEST_MAIN(TestDnsttTunnel)
#include "testDnsttTunnel.moc"
