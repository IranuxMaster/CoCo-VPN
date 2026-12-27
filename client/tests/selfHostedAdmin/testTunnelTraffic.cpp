#include <QDateTime>
#include <QElapsedTimer>
#include <QEventLoop>
#include <QHostAddress>
#include <QNetworkProxy>
#include <QProcess>
#include <QRandomGenerator>
#include <QRegularExpression>
#include <QSignalSpy>
#include <QTemporaryDir>
#include <QTcpServer>
#include <QTcpSocket>
#include <QTest>
#include <QTimeZone>
#include <QTimer>
#include <QUuid>

#include <libssh/libssh.h>

#include "utils/testCoreController.h"
#include "core/protocols/protocolUtils.h"
#include "core/utils/containers/containerUtils.h"
#include "core/utils/constants/configKeys.h"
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
// For OpenVPN it also checks the server's list of removed accounts: when the list ends, the server refuses everyone.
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

    // Runs a command in the folder of the OpenVPN server's keys.
    static bool inOpenVpnServer(const QString &command, QByteArray *output = nullptr)
    {
        return runDocker({ "exec", "-i", ContainerUtils::containerToString(DockerContainer::OpenVpn), "bash", "-c",
                           "cd /opt/amnezia/openvpn && " + command },
                         output);
    }

    // When the server's list of removed accounts ends, or its CA with "x509 -in ca.crt -noout -enddate"
    static QDateTime openVpnServerEndDate(const QString &opensslArguments = "crl -in crl.pem -noout -nextupdate")
    {
        QByteArray output;
        inOpenVpnServer("openssl " + opensslArguments, &output);
        QDateTime date = QDateTime::fromString(QString::fromLatin1(output.mid(output.indexOf('=') + 1)).simplified(),
                                               "MMM d HH:mm:ss yyyy 'GMT'");
        date.setTimeZone(QTimeZone::UTC);
        return date;
    }

    // What the server answers to this account: "accepted" or "refused". Makes no tunnel, so it can run beside other
    // connections. Anything that ends the client by itself is not a refusal and is returned as "failed".
    static QString openVpnServerAnswer(const QString &config)
    {
        QByteArray answer;
        inClient("umask 077; cat > /tmp/check.conf; openvpn --config /tmp/check.conf --dev null --ifconfig-noexec "
                 "--route-noexec > /tmp/check.log 2>&1 & pid=$!; answer=refused; "
                 "for i in 1 2 3 4 5 6 7 8 9 10 11 12; do sleep 1; "
                 "grep -q 'Initialization Sequence Completed' /tmp/check.log && answer=accepted && break; done; "
                 "kill $pid 2> /dev/null || answer=failed; echo $answer",
                 &answer, config.toUtf8());
        if (answer.trimmed() == "failed") {
            inClient("tail -n 20 /tmp/check.log > /tmp/client.log");
        }
        return QString::fromLatin1(answer).trimmed();
    }

    // What a server with the given files answers to an account some days from now: both programs of this machine run
    // with a shifted clock. The files are the ones of the app's server.
    static QString openVpnAnswerAfterDays(int days, const QMap<QString, QByteArray> &serverFiles, QString clientConfig)
    {
        QTemporaryDir folder;
        clientConfig.replace(QRegularExpression("^remote .*$", QRegularExpression::MultilineOption), "remote 127.0.0.1 31194");
        QMap<QString, QByteArray> files = serverFiles;
        files["client.conf"] = clientConfig.toUtf8();
        for (auto file = files.cbegin(); file != files.cend(); ++file) {
            QFile target(folder.filePath(file.key()));
            if (!target.open(QIODevice::WriteOnly) || target.write(file.value()) != file.value().size()) {
                return "the files could not be written";
            }
        }

        QProcessEnvironment environment = QProcessEnvironment::systemEnvironment();
        // The system's program has to use the system's OpenSSL, not the one LD_LIBRARY_PATH gives this test.
        environment.remove("LD_LIBRARY_PATH");
        environment.insert("LD_PRELOAD", "/usr/lib/x86_64-linux-gnu/faketime/libfaketime.so.1");
        environment.insert("FAKETIME", QString("+%1d").arg(days));
        QProcess server, client;
        for (QProcess *process : { &server, &client }) {
            process->setProcessEnvironment(environment);
            process->setWorkingDirectory(folder.path());
            process->setProcessChannelMode(QProcess::MergedChannels);
        }
        const QStringList noTunnel { "--dev", "null", "--ifconfig-noexec", "--route-noexec", "--verb", "3" };
        server.start("openvpn", QStringList { "--tls-server", "--local", "127.0.0.1", "--port", "31194", "--dh", "dh.pem", "--ca", "ca.crt",
                                              "--cert", "AmneziaReq.crt", "--key", "AmneziaReq.key", "--tls-auth", "ta.key", "0",
                                              "--auth", "SHA512", "--cipher", "AES-256-GCM", "--crl-verify", "crl.pem" }
                                        + noTunnel);
        client.start("openvpn", QStringList { "--config", "client.conf" } + noTunnel);

        QString answer = "no answer";
        QByteArray log;
        QElapsedTimer timer;
        timer.start();
        while (answer == "no answer" && server.state() != QProcess::NotRunning && timer.elapsed() < 20000) {
            QTest::qWait(200);
            log += server.readAll();
            for (const QString &possible : { "Peer Connection Initiated", "CRL has expired", "certificate revoked", "certificate has expired" }) {
                if (log.contains(possible.toUtf8())) {
                    answer = possible;
                    break;
                }
            }
        }
        for (QProcess *process : { &client, &server }) {
            process->kill();
            process->waitForFinished(5000);
        }
        if (answer == "no answer") {
            qInfo().noquote() << "The server's log:\n" + log + "\nThe client's log:\n" + client.readAll();
        }
        return answer;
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

        if (container == DockerContainer::OpenVpn) {
            QVERIFY2(openVpnServerEndDate() >= openVpnServerEndDate("x509 -in ca.crt -noout -enddate"),
                     "After the installation the revocation list should be valid as long as the server's CA");
        }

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

    void keepsTheOpenVpnRevocationListValid()
    {
        // The server that the test before this one installed
        const DockerContainer container = DockerContainer::OpenVpn;
        const QString name = ContainerUtils::containerToString(container);
        const QDateTime caEnd = openVpnServerEndDate("x509 -in ca.crt -noout -enddate");
        QVERIFY(caEnd > QDateTime::currentDateTimeUtc().addYears(5));
        QByteArray serverProcess;
        QVERIFY(inOpenVpnServer("pidof openvpn", &serverProcess));

        const QString gateway = dockerText({ "network", "inspect", "bridge", "-f", "{{(index .IPAM.Config 0).Gateway}}" });
        QVERIFY(runDocker({ "run", "-d", "--privileged", "--name", clientName, "--entrypoint", "tail", name, "-f", "/dev/null" }));
        const auto newAccount = [&](QString *clientId = nullptr) {
            const auto exported = exportConfig(container);
            if (clientId) {
                *clientId = exported.clientId;
            }
            return exported.errorCode == ErrorCode::NoError ? configForClient(exported.config, gateway) : QString();
        };
        const auto list = [] {
            QByteArray content;
            inOpenVpnServer("cat crl.pem", &content);
            return content;
        };

        // The list as the app leaves it, then the one that easy-rsa makes when nobody names a number of days
        const QByteArray listNow = list();
        QVERIFY2(openVpnServerEndDate() >= caEnd, "The list should be valid as long as the server's CA");
        QVERIFY(inOpenVpnServer("easyrsa gen-crl && cat pki/crl.pem > crl.pem"));
        const QByteArray list180Days = list();
        QVERIFY2(openVpnServerEndDate() < QDateTime::currentDateTimeUtc().addDays(181), "This should be the list of an older server");

        // Adding an account renews such a list, too.
        const QString first = newAccount();
        QVERIFY(!first.isEmpty());
        QVERIFY2(openVpnServerEndDate() >= caEnd, "Adding an account should renew the list");
        QCOMPARE(openVpnServerAnswer(first), "accepted");
        // This connection stays through everything that follows.
        QVERIFY(inClient("cp /tmp/check.conf /tmp/stays.conf; openvpn --config /tmp/stays.conf --dev null --ifconfig-noexec "
                         "--route-noexec --daemon --log /tmp/client.log; sleep 5; grep -q 'Initialization Sequence Completed' /tmp/client.log"));

        // A list that has ended: nobody gets in until an account is added.
        QVERIFY(inOpenVpnServer("printf '[ca]\\ndefault_ca=d\\n[d]\\ndatabase=pki/index.txt\\ndefault_md=sha256\\n"
                                "private_key=pki/private/ca.key\\ncertificate=pki/ca.crt\\n' > /tmp/ended.cnf && "
                                "openssl ca -config /tmp/ended.cnf -gencrl -crlsec 1 -out crl.pem && sleep 2"));
        QVERIFY2(openVpnServerAnswer(first) == "refused", "The control: a list that has ended should shut everyone out");
        QString secondId;
        const QString second = newAccount(&secondId);
        QVERIFY(!second.isEmpty());
        QCOMPARE(openVpnServerAnswer(first), "accepted");
        QCOMPARE(openVpnServerAnswer(second), "accepted");

        // Removing an account renews the list, and the account stays out after the next renewal.
        QJsonArray clients;
        const auto connection = connect(m_coreController->m_usersController, &UsersController::clientsUpdated, this,
                                        [&clients](const QJsonArray &updated) { clients = updated; });
        QCOMPARE(m_coreController->m_usersController->updateClients(m_serverId, container), ErrorCode::NoError);
        int row = -1;
        for (int i = 0; i < clients.size(); ++i) {
            if (clients.at(i).toObject().value(configKey::clientId).toString() == secondId) {
                row = i;
            }
        }
        QVERIFY(row >= 0);
        QVERIFY(inOpenVpnServer("easyrsa gen-crl && cat pki/crl.pem > crl.pem"));
        QCOMPARE(m_coreController->m_usersController->revokeClient(m_serverId, row, container), ErrorCode::NoError);
        disconnect(connection);
        QVERIFY2(openVpnServerEndDate() >= caEnd, "Removing an account should renew the list");
        QCOMPARE(openVpnServerAnswer(second), "refused");
        QVERIFY(!newAccount().isEmpty());
        QVERIFY2(openVpnServerAnswer(second) == "refused", "A removed account should stay out after the list is renewed");
        QCOMPARE(openVpnServerAnswer(first), "accepted");

        // The running server read all these lists by itself, and nobody was disconnected.
        QByteArray serverProcessNow;
        QVERIFY(inOpenVpnServer("pidof openvpn", &serverProcessNow));
        QCOMPARE(serverProcessNow, serverProcess);
        QVERIFY2(inClient("[ $(grep -c 'Initialization Sequence Completed' /tmp/client.log) = 1 ] && ! grep -qE 'SIGUSR1|SIGTERM|[Ee]xiting' /tmp/client.log"),
                 "The connection that was open should not have been interrupted");

        // The same server and accounts with the clock moved past day 180
        QMap<QString, QByteArray> files;
        for (const char *file : { "ca.crt", "AmneziaReq.crt", "AmneziaReq.key", "dh.pem", "ta.key", "crl.pem" }) {
            QVERIFY(inOpenVpnServer(QString("cat ") + file, &files[file]));
        }
        QCOMPARE(openVpnAnswerAfterDays(181, files, first), "Peer Connection Initiated");
        QCOMPARE(openVpnAnswerAfterDays(800, files, first), "Peer Connection Initiated");
        QCOMPARE(openVpnAnswerAfterDays(181, files, second), "certificate revoked");
        files["crl.pem"] = listNow;
        QCOMPARE(openVpnAnswerAfterDays(181, files, first), "Peer Connection Initiated");
        files["crl.pem"] = list180Days;
        QCOMPARE(openVpnAnswerAfterDays(179, files, first), "Peer Connection Initiated");
        QCOMPARE(openVpnAnswerAfterDays(181, files, first), "CRL has expired");
    }

    void renewsAnOldOpenVpnRevocationListWithTheAccountList()
    {
        // The server of the tests before this one, which has removed an account
        const DockerContainer container = DockerContainer::OpenVpn;
        const QDateTime caEnd = openVpnServerEndDate("x509 -in ca.crt -noout -enddate");
        QVERIFY(caEnd > QDateTime::currentDateTimeUtc().addYears(5));
        const QString gateway = dockerText({ "network", "inspect", "bridge", "-f", "{{(index .IPAM.Config 0).Gateway}}" });
        QVERIFY(runDocker({ "run", "-d", "--privileged", "--name", clientName, "--entrypoint", "tail",
                            ContainerUtils::containerToString(container), "-f", "/dev/null" }));
        const auto exported = exportConfig(container);
        QCOMPARE(exported.errorCode, ErrorCode::NoError);
        const QString account = configForClient(exported.config, gateway);

        QSignalSpy accounts(m_coreController->m_usersController, &UsersController::clientsUpdated);
        const auto readAccounts = [&] {
            accounts.clear();
            return m_coreController->m_usersController->updateClients(m_serverId, container) == ErrorCode::NoError
                    && accounts.size() == 1 && !accounts.first().first().toJsonArray().isEmpty();
        };
        const auto removedAccounts = [] {
            QByteArray output;
            inOpenVpnServer("openssl crl -in crl.pem -noout -text | grep 'Serial Number:' | sort", &output);
            return output;
        };
        const QByteArray removed = removedAccounts();
        QVERIFY2(!removed.isEmpty(), "The list should hold the account that the test before this one removed");

        // The list of a server set up by an older version, and one that has ended
        QVERIFY(inOpenVpnServer("easyrsa gen-crl && cat pki/crl.pem > crl.pem"));
        QVERIFY(openVpnServerEndDate() < QDateTime::currentDateTimeUtc().addDays(181));
        QVERIFY(readAccounts());
        QVERIFY2(openVpnServerEndDate() >= caEnd, "Reading the accounts should renew the list");
        QCOMPARE(removedAccounts(), removed);

        QVERIFY(inOpenVpnServer("printf '[ca]\\ndefault_ca=d\\n[d]\\ndatabase=pki/index.txt\\ndefault_md=sha256\\n"
                                "private_key=pki/private/ca.key\\ncertificate=pki/ca.crt\\n' > /tmp/ended.cnf && "
                                "openssl ca -config /tmp/ended.cnf -gencrl -crlsec 1 -out crl.pem && sleep 2"));
        QVERIFY2(openVpnServerAnswer(account) == "refused", "The control: a list that has ended should shut everyone out");
        QVERIFY(readAccounts());
        QCOMPARE(openVpnServerAnswer(account), "accepted");
        QCOMPARE(removedAccounts(), removed);

        // A list file that is missing or cannot be read
        for (const char *damage : { "rm crl.pem", "echo broken > crl.pem" }) {
            QVERIFY(inOpenVpnServer(damage));
            QVERIFY(!openVpnServerEndDate().isValid());
            // A running server goes on with the list it has when the file is gone. A broken file shuts everyone out.
            QCOMPARE(openVpnServerAnswer(account), QString(damage).startsWith("rm") ? "accepted" : "refused");
            QVERIFY(readAccounts());
            QVERIFY2(openVpnServerEndDate() >= caEnd, "Reading the accounts should bring the list back");
            QCOMPARE(openVpnServerAnswer(account), "accepted");
            QCOMPARE(removedAccounts(), removed);
        }

        // A list that is valid for years stays as it is.
        QByteArray before, after;
        QVERIFY(inOpenVpnServer("sha256sum crl.pem pki/crl.pem", &before));
        QVERIFY(readAccounts());
        QVERIFY(inOpenVpnServer("sha256sum crl.pem pki/crl.pem", &after));
        QCOMPARE(after, before);

        // A list that cannot be renewed: the accounts are shown all the same, and the server keeps what it has.
        QVERIFY(inOpenVpnServer("easyrsa gen-crl && cat pki/crl.pem > crl.pem && sha256sum crl.pem > /tmp/list.sum && "
                                "mv pki/private/ca.key /tmp/ca.key"));
        const bool isRead = readAccounts();
        QVERIFY(inOpenVpnServer("mv /tmp/ca.key pki/private/ca.key"));
        QVERIFY(isRead);
        QVERIFY(inOpenVpnServer("sha256sum -c /tmp/list.sum"));
        QVERIFY(readAccounts());
        QVERIFY(openVpnServerEndDate() >= caEnd);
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
