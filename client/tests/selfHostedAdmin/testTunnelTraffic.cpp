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
#include "core/utils/selfhosted/sshSession.h"
#include "logger.h"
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
//
// Every install also sets up the server's firewall, so each method moves its data with those rules in place. The extra
// rule of setup_host_firewall.sh is for kernels older than the ones listed there: this test needs such a server.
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
    // The comment on the extra rule of setup_host_firewall.sh
    static constexpr char firewallRule[] = "cocovpn-ipv4-options";
    // sudo looks here before /usr/sbin
    static constexpr char brokenIptables[] = "/usr/local/sbin/iptables";

    struct Download
    {
        bool complete = false;
        QString peer; // the address the request came from, empty when none arrived
    };

    TestCoreController *m_coreController = nullptr;
    SecureQSettings *m_settings = nullptr;
    ServerCredentials m_credentials;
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

    // Runs one command on the server over a new SSH connection.
    bool onServer(const QString &command, QString *output = nullptr) const
    {
        SshSession session;
        QString text;
        const ErrorCode error = session.runScript(m_credentials, command, [&text](const QString &data, libssh::Client &) {
            text += data;
            return ErrorCode::NoError;
        });
        if (output) {
            *output = text;
        }
        return error == ErrorCode::NoError;
    }

    // -1 when the server could not be asked
    int firewallRuleCount() const
    {
        QString rules;
        if (!onServer("sudo iptables -t raw -S PREROUTING", &rules) || !rules.contains("-P PREROUTING")) {
            return -1;
        }
        return rules.count(firewallRule);
    }

    bool removeFirewallRule() const
    {
        return onServer(QString("sudo iptables -t raw -S PREROUTING | grep %1 | sed 's/^-A/-D/' | "
                                "while read -r rule; do echo \"$rule\" | xargs sudo iptables -t raw; done")
                                .arg(firewallRule))
                && firewallRuleCount() == 0;
    }

    // Packets the extra rule has dropped so far, -1 when it is not there
    qint64 firewallRulePackets() const
    {
        QString line;
        if (!onServer(QString("sudo iptables -t raw -nvxL PREROUTING | grep %1").arg(firewallRule), &line)) {
            return -1;
        }
        bool ok = false;
        const qint64 packets = line.simplified().section(' ', 0, 0).toLongLong(&ok);
        return ok ? packets : -1;
    }

    // Whether the server's SSH port answers a TCP connection, whose packets may carry an IPv4 option that means nothing
    bool sshPortAnswers(bool withIpOptions) const
    {
        QString output;
        const QString option = withIpOptions ? "s.setsockopt(socket.IPPROTO_IP, socket.IP_OPTIONS, bytes([1, 1, 1, 0])); " : "";
        const bool ran = onServer(QString("python3 -c 'import socket; s = socket.socket(); s.settimeout(4); %1"
                                          "print(\"result\", s.connect_ex((\"127.0.0.1\", %2)))'")
                                          .arg(option)
                                          .arg(m_credentials.port),
                                  &output);
        if (!ran || !output.contains("result ")) {
            QTest::qFail("The connection could not be tried", __FILE__, __LINE__);
        }
        return output.contains("result 0");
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

        m_credentials.hostName = getEnvValue("SELF_HOSTED_SERVER_HOST_NAME");
        m_credentials.userName = getEnvValue("SELF_HOSTED_SERVER_USER_NAME");
        m_credentials.secretData = getEnvValue("SELF_HOSTED_SERVER_PASSWORD");
        m_credentials.port = getEnvValue("SELF_HOSTED_SERVER_SSH_PORT").toInt();
        QVERIFY(m_credentials.isValid());

        QVERIFY2(trustTestServer(m_credentials), "The test server should present a host key");
        m_coreController->m_installController->addEmptyServer(m_credentials);
        m_serverId = m_coreController->m_serversRepository->defaultServerId();
        QVERIFY(!m_serverId.isEmpty());

        // Earlier tests installed on this server too; the first install here has to add the rule itself.
        QVERIFY(removeFirewallRule());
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
        if (!m_serverId.isEmpty()) {
            onServer(QString("sudo rm -f ") + brokenIptables);
        }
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
        QVERIFY(wasInstalled);
        // Asked over a new SSH connection. The first install adds the rule, the later ones must not add another.
        QCOMPARE(firewallRuleCount(), 1);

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
        // Still there after the traffic, and the server still opens a new SSH connection.
        QCOMPARE(firewallRuleCount(), 1);
    }

    void dropsOnlyPacketsWithIpOptions()
    {
        QCOMPARE(firewallRuleCount(), 1); // from the installs before this one
        const qint64 before = firewallRulePackets();
        QVERIFY(before >= 0);

        QVERIFY(sshPortAnswers(false));
        QCOMPARE(firewallRulePackets(), before);

        QVERIFY(!sshPortAnswers(true));
        const qint64 after = firewallRulePackets();
        qInfo().noquote() << QString("The rule dropped %1 packets").arg(after - before);
        QVERIFY(after > before);

        // Without the rule the same connection works, so it was the rule that stopped it.
        QVERIFY(removeFirewallRule());
        QVERIFY(sshPortAnswers(true));
    }

    void installsWhenTheFirewallRuleCannotBeAdded()
    {
        QVERIFY2(qEnvironmentVariableIsSet("COCO_TEST_APP_LOG"), "Set COCO_TEST_APP_LOG: this test reads the app's log");
        const QString message = "The extra firewall rule was not added to the server";
        const auto messageCount = Logger::getLogFile().count(message);
        QCOMPARE(messageCount, 0); // the installs before this one added it or found it

        QVERIFY(removeFirewallRule());
        // An iptables that refuses this one rule, as on a server without the kernel module for it
        QVERIFY(onServer(QString("printf '%s\\n' '#!/bin/sh' 'case \"$*\" in *%1*) exit 1 ;; esac' "
                                 "'exec /usr/sbin/iptables \"$@\"' | sudo tee %2 > /dev/null; sudo chmod 755 %2")
                                 .arg(firewallRule, brokenIptables)));

        bool wasInstalled = false;
        const ErrorCode error = m_coreController->m_installController->installContainer(
                m_serverId, DockerContainer::Dns, 53, TransportProto::Udp, wasInstalled);
        QCOMPARE(error, ErrorCode::NoError);
        QVERIFY(wasInstalled);
        QCOMPARE(firewallRuleCount(), 0);
        QCOMPARE(Logger::getLogFile().count(message), 1);
    }
};

QTEST_MAIN(TestTunnelTraffic)
#include "testTunnelTraffic.moc"
