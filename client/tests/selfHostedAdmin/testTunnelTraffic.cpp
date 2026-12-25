#include <QElapsedTimer>
#include <QEventLoop>
#include <QHostAddress>
#include <QNetworkProxy>
#include <QProcess>
#include <QRandomGenerator>
#include <QRegularExpression>
#include <QTcpServer>
#include <QTcpSocket>
#include <QTest>
#include <QTimer>
#include <QUuid>

#include <libssh/libssh.h>

#include "utils/testCoreController.h"
#include "core/protocols/protocolUtils.h"
#include "core/utils/containers/containerUtils.h"
#include "secureQSettings.h"
#include "utils/testUtils.h"
#include "vpnConnection.h"

using namespace amnezia;
using namespace amnezia::test;

// Installs each VPN container over SSH the way the app does, connects with the config the app exports for other
// clients, and downloads through the tunnel:
//
//   curl and a stock VPN client in their own container -> the app's container on the server -> this test
//
// The client container starts from the method's server image, which holds the client program too. What it does not
// cover: the app's own client side (routes, DNS, kill switch) and a server on another machine.
class TestTunnelTraffic : public QObject
{
    Q_OBJECT

private:
    static constexpr int downloadSize = 256 * 1024;
    static constexpr int connectTimeoutMs = 90000;
    // The word "amnezia" lets the clean-up between tests find a container that was left behind.
    static constexpr char clientName[] = "amnezia-ci-client";
    // Where the exported XRay config listens
    static constexpr char socksProxy[] = "127.0.0.1:10808";

    struct Download
    {
        bool complete = false;
        QString peer; // the address the request came from, empty when none arrived
    };

    TestCoreController *m_coreController = nullptr;
    SecureQSettings *m_settings = nullptr;
    QString m_serverId;
    QTcpServer m_target;
    QByteArray m_content;
    QString m_lastPeer;

    // Runs docker while the test's own server keeps answering. Never prints the input: it holds keys.
    static bool runDocker(const QStringList &arguments, QByteArray *output = nullptr, const QByteArray &input = {},
                          int timeoutMs = 60000)
    {
        QProcess docker;
        QEventLoop loop;
        connect(&docker, &QProcess::finished, &loop, &QEventLoop::quit);
        connect(&docker, &QProcess::errorOccurred, &loop, &QEventLoop::quit);
        QTimer::singleShot(timeoutMs, &loop, &QEventLoop::quit);
        docker.start("docker", arguments);
        if (!docker.waitForStarted()) {
            return false;
        }
        docker.write(input);
        docker.closeWriteChannel();
        loop.exec();
        if (docker.state() != QProcess::NotRunning) {
            docker.kill();
            docker.waitForFinished(5000);
            return false;
        }
        if (output) {
            *output = docker.readAllStandardOutput();
        }
        return docker.exitStatus() == QProcess::NormalExit && docker.exitCode() == 0;
    }

    static bool inClient(const QString &command, QByteArray *output = nullptr, const QByteArray &input = {})
    {
        return runDocker({ "exec", "-i", clientName, "sh", "-c", command }, output, input);
    }

    static QString dockerText(const QStringList &arguments)
    {
        QByteArray output;
        return runDocker(arguments, &output) ? QString::fromUtf8(output).trimmed() : QString();
    }

    Download download(bool throughSocks)
    {
        m_lastPeer.clear();
        QByteArray body;
        const QString proxy = throughSocks ? QString("--socks5 %1 ").arg(socksProxy) : QString();
        inClient(QString("curl -s --max-time 20 %1http://%2:%3/")
                         .arg(proxy, m_target.serverAddress().toString())
                         .arg(m_target.serverPort()),
                 &body);
        return { body == m_content, m_lastPeer };
    }

    int portForContainer(DockerContainer container) const
    {
        const Proto proto = ContainerUtils::defaultProtocol(container);
        if (container == DockerContainer::Awg2) {
            return ProtocolUtils::getPortForInstall(proto);
        }
        return container == DockerContainer::Xray ? 8443 : ProtocolUtils::defaultPort(proto);
    }

    ExportController::ExportResult exportConfig(DockerContainer container)
    {
        const QString name = "TunnelTraffic Test Client";
        auto *exporter = m_coreController->m_exportController;
        switch (container) {
        case DockerContainer::Awg2: return exporter->generateAwgConfig(m_serverId, static_cast<int>(container), name);
        case DockerContainer::WireGuard: return exporter->generateWireGuardConfig(m_serverId, name);
        case DockerContainer::OpenVpn: return exporter->generateOpenVpnConfig(m_serverId, name);
        default: return exporter->generateXrayConfig(m_serverId, name);
        }
    }

    // The exported config with the server's address as a container sees it, without the lines that only work on a
    // whole system: DNS needs resolvconf, IPv6 is off in containers, and one OpenVPN option is for Windows.
    static QString configForClient(QString config, const QString &serverAddress)
    {
        // Not every mention: the XRay config also listens on an address, which can be the same one.
        const QString host = QRegularExpression::escape(getEnvValue("SELF_HOSTED_SERVER_HOST_NAME"));
        config.replace(QRegularExpression("(remote |Endpoint = |\"address\": ?\")" + host), "\\1" + serverAddress);
        config.remove(QRegularExpression("^(DNS = .*|block-outside-dns)$", QRegularExpression::MultilineOption));
        config.replace("AllowedIPs = 0.0.0.0/0, ::/0", "AllowedIPs = 0.0.0.0/0");
        return config;
    }

    static QString startCommand(DockerContainer container)
    {
        switch (container) {
        case DockerContainer::Awg2: return "awg-quick up /tmp/client.conf > /tmp/client.log 2>&1";
        case DockerContainer::WireGuard: return "wg-quick up /tmp/client.conf > /tmp/client.log 2>&1";
        case DockerContainer::OpenVpn:
            return "mkdir -p /dev/net; [ -c /dev/net/tun ] || mknod /dev/net/tun c 10 200; "
                   "openvpn --config /tmp/client.conf --daemon --log /tmp/client.log";
        default: return "xray run -config /tmp/client.conf -format json > /tmp/client.log 2>&1 &";
        }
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
                                      "COCO_TEST_TARGET_ADDRESS" }) {
            if (getEnvValue(variable).isEmpty()) {
                QSKIP(qPrintable(QString("Set ") + variable));
            }
        }

        // An address of this machine outside the private ranges, which XRay closes to VPN users.
        m_target.setProxy(QNetworkProxy::NoProxy);
        QVERIFY2(m_target.listen(QHostAddress(getEnvValue("COCO_TEST_TARGET_ADDRESS")), 0), qPrintable(m_target.errorString()));
        connect(&m_target, &QTcpServer::newConnection, this, [this] {
            while (QTcpSocket *peer = m_target.nextPendingConnection()) {
                connect(peer, &QTcpSocket::disconnected, peer, &QObject::deleteLater);
                connect(peer, &QTcpSocket::readyRead, this, [this, peer] {
                    if (!peer->peek(4096).contains("\r\n\r\n")) {
                        return;
                    }
                    peer->readAll();
                    m_lastPeer = peer->peerAddress().toString();
                    peer->write("HTTP/1.0 200 OK\r\nContent-Length: " + QByteArray::number(m_content.size()) + "\r\n\r\n" + m_content);
                    peer->disconnectFromHost();
                });
            }
        });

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

    void init()
    {
        m_content.resize(downloadSize);
        for (char &c : m_content) {
            c = static_cast<char>(QRandomGenerator::global()->bounded(256));
        }
    }

    void cleanup()
    {
        if (QTest::currentTestFailed()) {
            QByteArray log;
            inClient("tail -n 40 /tmp/client.log", &log);
            qInfo().noquote() << "The VPN client's log:\n" + log;
        }
        runDocker({ "rm", "-f", clientName });
    }

    void movesDataThroughTheTunnel_data()
    {
        QTest::addColumn<int>("containerIndex");

        QTest::newRow("awg2") << static_cast<int>(DockerContainer::Awg2);
        QTest::newRow("wireguard") << static_cast<int>(DockerContainer::WireGuard);
        QTest::newRow("openvpn") << static_cast<int>(DockerContainer::OpenVpn);
        QTest::newRow("xray") << static_cast<int>(DockerContainer::Xray);
    }

    void movesDataThroughTheTunnel()
    {
        QFETCH(int, containerIndex);
        const auto container = static_cast<DockerContainer>(containerIndex);
        const bool throughSocks = container == DockerContainer::Xray;

        bool wasInstalled = false;
        const ErrorCode error = m_coreController->m_installController->installContainer(
                m_serverId, container, portForContainer(container),
                ProtocolUtils::defaultTransportProto(ContainerUtils::defaultProtocol(container)), wasInstalled);
        QCOMPARE(error, ErrorCode::NoError);

        const auto exported = exportConfig(container);
        QCOMPARE(exported.errorCode, ErrorCode::NoError);
        QVERIFY(!exported.config.isEmpty());
        QVERIFY(saveForOtherPrograms("traffic_" + QString::fromLatin1(QTest::currentDataTag()) + ".native", exported.config));

        const QString name = ContainerUtils::containerToString(container);
        const QStringList serverIps =
                dockerText({ "inspect", "-f", "{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}", name })
                        .split(' ', Qt::SkipEmptyParts);
        QVERIFY(!serverIps.isEmpty());
        const QString gateway = dockerText({ "network", "inspect", "bridge", "-f", "{{(index .IPAM.Config 0).Gateway}}" });
        QVERIFY(!gateway.isEmpty());

        QVERIFY(runDocker({ "run", "-d", "--privileged", "--name", clientName, "--entrypoint", "tail", name, "-f", "/dev/null" }));
        QVERIFY(inClient("umask 077; cat > /tmp/client.conf", nullptr, configForClient(exported.config, gateway).toUtf8()));

        // Without the tunnel the same download works but comes from another address, so the address is a real proof.
        const Download direct = download(false);
        QVERIFY2(direct.complete, "The client's container should reach the test's server");
        QVERIFY(!serverIps.contains(direct.peer));

        QVERIFY2(inClient(startCommand(container)), "The VPN client should start");
        QElapsedTimer timer;
        timer.start();
        Download tunnelled;
        do {
            QTest::qWait(1000);
            tunnelled = download(throughSocks);
        } while (!(tunnelled.complete && serverIps.contains(tunnelled.peer)) && timer.elapsed() < connectTimeoutMs);

        qInfo().noquote() << QString("%1: %2 bytes, complete=%3, from the server's container=%4, %5 ms after the start")
                                     .arg(name).arg(downloadSize).arg(tunnelled.complete)
                                     .arg(serverIps.contains(tunnelled.peer)).arg(timer.elapsed());
        QVERIFY2(tunnelled.complete, "The data should arrive unchanged");
        QVERIFY2(serverIps.contains(tunnelled.peer), "The connection should come from the server's container");
    }
};

QTEST_MAIN(TestTunnelTraffic)
#include "testTunnelTraffic.moc"
