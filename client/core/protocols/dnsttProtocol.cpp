#include "dnsttProtocol.h"

#include <QCoreApplication>
#include <QFile>
#include <QFileInfo>
#include <QHostAddress>
#include <QJsonArray>
#include <QJsonDocument>
#include <QNetworkInterface>
#include <QTcpServer>
#include <QTcpSocket>
#include <QThread>

#include <algorithm>
#include <utility>

#include "core/protocols/protocolUtils.h"
#include "core/protocols/xrayProtocol.h"
#include "core/utils/constants/configKeys.h"
#include "core/utils/constants/protocolConstants.h"
#include "core/utils/ipcClient.h"
#include "core/utils/networkUtilities.h"
#include "core/utils/utilities.h"
#include "logger.h"

#ifdef Q_OS_WIN
    #include <winsock2.h>
    #include <ws2tcpip.h>
    #include <iphlpapi.h>
#endif

namespace
{
    Logger logger("DnsttProtocol");

    constexpr int clientListenTimeoutMs = 10000;
    constexpr int clientFailureRetryMs = 20;
    // Twice what the handshake may take. With every DNS answer one second late it needs less than two seconds.
    constexpr int serverTimeoutMs = 60000;
    // dnstt-client writes this for the first connection to its local port, but not before the handshake with the server.
    constexpr char serverAnswerMark[] = "begin stream";
    constexpr int reconnectAskIntervalMs = 5000;
}

using namespace amnezia;

DnsttProtocol::DnsttProtocol(const QJsonObject &configuration, QObject *parent)
    : VpnProtocol(configuration, parent), m_configuration(configuration), m_serverTimeoutMs(serverTimeoutMs)
{
    m_serverAnswerTimer.setSingleShot(true);
    connect(&m_serverAnswerTimer, &QTimer::timeout, this, &DnsttProtocol::handleServerAnswer);
    m_serverTimeoutTimer.setSingleShot(true);
    connect(&m_serverTimeoutTimer, &QTimer::timeout, this, &DnsttProtocol::handleServerTimeout);
    m_clientFailureTimer.setSingleShot(true);
    connect(&m_clientFailureTimer, &QTimer::timeout, this, &DnsttProtocol::handleClientFailure);

    m_vpnGateway = protocols::xray::defaultLocalAddr;
    m_vpnLocalAddress = protocols::xray::defaultLocalAddr;

    const QJsonObject configData = configuration.value(ProtocolUtils::key_proto_config_data(Proto::Dnstt)).toObject();
    m_clientConfig = QJsonDocument::fromJson(configData.value(configKey::config).toString().toUtf8()).object();

    const QJsonObject block = m_clientConfig.value(QLatin1String(protocols::dnstt::block)).toObject();
    m_domain = dnstt::normalizeTunnelDomain(block.value(QLatin1String(protocols::dnstt::domain)).toString());
    m_publicKey = block.value(QLatin1String(protocols::dnstt::publicKey)).toString().trimmed().toLower();

    for (const QJsonValue &v : block.value(QLatin1String(protocols::dnstt::resolvers)).toArray()) {
        const dnstt::Resolver r = dnstt::parseResolver(v.toString());
        if (r.isValid()) {
            m_configResolvers.append(r);
        }
    }
}

DnsttProtocol::~DnsttProtocol()
{
    DnsttProtocol::stop();
}

ErrorCode DnsttProtocol::start()
{
    const ErrorCode error = startTunnel();
    return error != ErrorCode::NoError && m_isTrafficHeld ? endAfterFailure(error) : error;
}

ErrorCode DnsttProtocol::startTunnel()
{
    m_stopping = false;
    m_hasClientFailed = false;

    // Read at every start, because a reconnect may be on another network. Resolvers named in the config come first
    // (operator's choice), then the network's own and the public ones.
    m_routeGateway = NetworkUtilities::getGatewayAndIface().first;
    m_resolvers = m_configResolvers;
    m_resolvers.append(dnstt::defaultResolvers(systemDnsServers()));

    if (!dnstt::isValidTunnelDomain(m_domain) || !dnstt::isValidPublicKey(m_publicKey)) {
        logger.error() << "DNS tunnel config has no valid domain or public key";
        return ErrorCode::ConnectionConfigInvalid;
    }
    if (!QFileInfo::exists(Utils::executable(QStringLiteral("dnstt-client"), true))) {
        return ErrorCode::DnsttClientExecutableMissing;
    }
    if (m_resolvers.isEmpty()) {
        return ErrorCode::DnsttResolverUnreachable;
    }

    if (!m_isReconnecting) {
        setConnectionState(Vpn::ConnectionState::Connecting);
    }

    // The first resolver is used. dnstt cannot tell whether a resolver passes the tunnel until traffic flows, so a
    // resolver that fails is changed in the config (the "resolvers" list) rather than guessed here.
    const dnstt::Resolver resolver = m_resolvers.first();
    logger.info() << "DNS tunnel via resolver" << dnstt::resolverToSpec(resolver);

    m_rawConfig = dnstt::withDnsServersApartFrom(resolver.ip, m_configuration);
    if (m_rawConfig != m_configuration) {
        logger.info() << "The resolver is also a DNS server of the connection, which now uses" << dnsServers().join(", ");
    }

    if (!addResolverRoute(resolver.ip)) {
        logger.warning() << "Could not add the route for the DNS resolver; continuing";
    }

    allowResolver(resolver.ip);

    const int localPort = freeLocalPort();
    if (localPort <= 0) {
        removeResolverRoute();
        return ErrorCode::DnsttClientFailed;
    }

    if (ErrorCode e = startDnsttClient(resolver, localPort); e != ErrorCode::NoError) {
        removeResolverRoute();
        return e;
    }

    const QJsonObject xrayConfig = dnstt::xrayConfigForLocalPort(m_clientConfig, localPort);
    if (xrayConfig.isEmpty()) {
        stopDnsttClient();
        removeResolverRoute();
        return ErrorCode::ConnectionConfigInvalid;
    }

    // The inner XRay protocol sees the resolver as its server: XrayProtocol exempts that address from the kill switch
    // and the Windows split tunnel.
    QJsonObject innerConfiguration = m_rawConfig;
    innerConfiguration.remove(ProtocolUtils::key_proto_config_data(Proto::Dnstt));
    innerConfiguration.insert(ProtocolUtils::key_proto_config_data(Proto::Xray),
                              QJsonObject { { configKey::config,
                                              QString::fromUtf8(QJsonDocument(xrayConfig).toJson(QJsonDocument::Compact)) } });
    innerConfiguration[configKey::hostName] = resolver.ip;

    return m_isReconnecting ? startInnerProtocol(innerConfiguration) : waitForServer(innerConfiguration);
}

// The first time nothing is changed on this computer before the server has answered, except that the resolver gets a
// route and may be reached with the strict kill switch.
ErrorCode DnsttProtocol::waitForServer(const QJsonObject &innerConfiguration)
{
    if (m_hasServerAnswered) {
        return startInnerProtocol(innerConfiguration);
    }
    m_innerConfiguration = innerConfiguration;
    m_isWaitingForServer = true;
    m_serverTimeoutTimer.start(m_serverTimeoutMs);
    return ErrorCode::NoError;
}

void DnsttProtocol::setServerTimeout(int limitMs)
{
    m_serverTimeoutMs = limitMs;
}

void DnsttProtocol::onDnsttClientOutput(const QByteArray &output)
{
    if (m_stopping) {
        return;
    }
    if (m_hasServerAnswered) {
        lookForLostSession(output);
        return;
    }
    m_clientOutputEnd += output;
    if (!m_clientOutputEnd.contains(serverAnswerMark)) {
        m_clientOutputEnd = m_clientOutputEnd.right(static_cast<int>(sizeof(serverAnswerMark))); // it may come in two parts
        return;
    }
    m_clientOutputEnd.clear();
    m_hasServerAnswered = true;
    m_serverTimeoutTimer.stop();
    logger.info() << "The DNS tunnel server has answered";
    m_serverAnswerTimer.start(0);
}

void DnsttProtocol::lookForLostSession(const QByteArray &output)
{
    m_clientOutputEnd += output;
    const int end = static_cast<int>(m_clientOutputEnd.lastIndexOf('\n')) + 1;
    const QList<QByteArray> lines = m_clientOutputEnd.left(end).split('\n');
    m_clientOutputEnd = m_clientOutputEnd.mid(end); // a line may come in two parts
    if (std::none_of(lines.cbegin(), lines.cend(), dnstt::isSessionLost)) {
        return;
    }
    // Asked again if nothing came of it, for example because the app was busy.
    if (!m_reconnectAsked.isValid() || m_reconnectAsked.hasExpired(reconnectAskIntervalMs)) {
        m_reconnectAsked.start();
        logger.warning() << "The DNS tunnel server has been silent for too long; the tunnel has to start again";
        emit reconnectNeeded();
    }
}

// Called by the event loop, because the start below may release dnstt-client's process, whose signal brought the answer.
void DnsttProtocol::handleServerAnswer()
{
    if (m_stopping || m_hasClientFailed) {
        return;
    }
    if (m_isStartingInner || isHandlerWaiting()) {
        m_serverAnswerTimer.start(clientFailureRetryMs);
        return;
    }
    m_probe.reset();
    if (m_isWaitingForServer) {
        m_isWaitingForServer = false;
        startInnerProtocol(std::exchange(m_innerConfiguration, {})); // reports its own error
    } else if (m_isInnerConnected) {
        m_isReconnecting = false;
        setConnectionState(Vpn::ConnectionState::Connected);
    }
}

void DnsttProtocol::handleServerTimeout()
{
    if (!m_isWaitingForServer || m_stopping) {
        return;
    }
    if (isHandlerWaiting()) {
        m_serverTimeoutTimer.start(clientFailureRetryMs);
        return;
    }
    logger.warning() << "The DNS tunnel server has not answered";
    fail(ErrorCode::TunnelNoAnswer);
}

bool DnsttProtocol::isHandlerWaiting()
{
    return QThread::currentThread()->loopLevel() > 1;
}

void DnsttProtocol::stopForReconnect()
{
    if (isConnected()) {
        m_isLost = false;
    }
    if (m_xray) {
        m_xray->disconnect(this); // it may fail while the service is asked
    }
    m_isTrafficHeld = isProtecting() && XrayProtocol::holdTraffic(m_rawConfig, !m_isLost);
    m_isFirewallChanged = m_isFirewallChanged || m_isTrafficHeld;
    end();
    m_isReconnecting = true;
}

bool DnsttProtocol::isWaitingForServer() const
{
    return m_isWaitingForServer || (m_isReconnecting && m_isInnerConnected);
}

VpnProtocol *DnsttProtocol::createInnerProtocol(const QJsonObject &configuration)
{
    auto *const xray = new XrayProtocol(configuration);
    xray->skipServerCheck();
    return xray;
}

ErrorCode DnsttProtocol::startInnerProtocol(const QJsonObject &configuration)
{
    m_xray.reset(createInnerProtocol(configuration));
    connect(m_xray.data(), &VpnProtocol::connectionStateChanged, this, &DnsttProtocol::onInnerStateChanged);
    connect(m_xray.data(), &VpnProtocol::bytesChanged, this, &VpnProtocol::setBytesChanged);
    connect(m_xray.data(), &VpnProtocol::protocolError, this, &VpnProtocol::protocolError);
    connect(m_xray.data(), &VpnProtocol::trafficBlockedChanged, this, &DnsttProtocol::onInnerTrafficBlocked);
    m_xray->setTrafficHeld(m_isTrafficHeld, m_isLost);

    // The start waits for the service, which runs the event loop, so dnstt-client can exit in the middle of it.
    m_isStartingInner = true;
    ErrorCode e = m_xray->start();
    m_isStartingInner = false;
    if (e == ErrorCode::NoError && m_hasClientFailed) {
        e = ErrorCode::DnsttClientFailed;
    }
    if (e != ErrorCode::NoError) {
        fail(e); // the page reads its message from here
        return lastError();
    }
    return e;
}

void DnsttProtocol::stop()
{
    m_isTrafficHeld = m_isTrafficHeld && m_isBlockKept;
    end();
}

void DnsttProtocol::end()
{
    m_stopping = true;
    m_isReconnecting = false;
    m_isInnerConnected = false;
    m_hasServerAnswered = false;
    m_isWaitingForServer = false;
    m_innerConfiguration = {};
    m_clientOutputEnd.clear();
    m_reconnectAsked.invalidate();
    m_probe.reset();
    m_serverAnswerTimer.stop();
    m_serverTimeoutTimer.stop();
    m_hasClientFailed = false;
    m_clientFailureTimer.stop();
    if (m_xray) {
        m_xray->disconnect(this);
        if (m_isTrafficHeld) {
            m_xray->setTrafficHeld(true, m_isLost); // its end below must not open the firewall
        } else {
            m_xray->stop();
        }
        m_xray.reset();
    }
    stopDnsttClient();
    removeResolverRoute();
    if (m_connectionState != Vpn::ConnectionState::Disconnected && m_connectionState != Vpn::ConnectionState::Error) {
        setConnectionState(Vpn::ConnectionState::Disconnected);
    }
}

// Whether the user's traffic goes through the tunnel or is held for it. Not before the first connection.
bool DnsttProtocol::isProtecting() const
{
    return m_isInnerConnected || m_isReconnecting || m_isTrafficHeld;
}

// As in XrayProtocol
ErrorCode DnsttProtocol::endAfterFailure(ErrorCode error)
{
    m_isTrafficHeld = isProtecting() && XrayProtocol::holdTraffic(m_rawConfig, false);
    m_isLost = m_isTrafficHeld;
    m_isFirewallChanged = m_isFirewallChanged || m_isTrafficHeld;
    end();
    emit trafficBlockedChanged(m_isTrafficHeld);
    return m_isTrafficHeld ? XrayProtocol::errorWhileBlocked(error) : error;
}

bool DnsttProtocol::keepTrafficBlocked()
{
    m_isBlockKept = m_isTrafficHeld;
    return m_isBlockKept;
}

void DnsttProtocol::leaveTrafficBlock()
{
    m_isTrafficHeld = true;
    m_isBlockKept = true;
}

bool DnsttProtocol::takeTrafficBlock()
{
    m_isTrafficHeld = XrayProtocol::holdTraffic(m_rawConfig, false);
    m_isLost = m_isTrafficHeld;
    m_isFirewallChanged = m_isTrafficHeld;
    return m_isTrafficHeld;
}

void DnsttProtocol::fail(ErrorCode error)
{
    setLastError(endAfterFailure(error));
}

// The inner protocol has failed by itself and asked the service already.
void DnsttProtocol::onInnerTrafficBlocked(bool isBlocked)
{
    m_isTrafficHeld = isBlocked;
    m_isLost = isBlocked;
    m_isFirewallChanged = m_isFirewallChanged || isBlocked;
    emit trafficBlockedChanged(isBlocked);
}

void DnsttProtocol::onInnerStateChanged(Vpn::ConnectionState state)
{
    if (state == Vpn::ConnectionState::Error && m_xray) {
        // An answer of the server that comes now changes nothing.
        m_isInnerConnected = false;
        m_isReconnecting = false;
        setLastError(m_xray->lastError());
        return;
    }
    if (state == Vpn::ConnectionState::Connected && m_hasClientFailed) {
        return; // nothing carries the traffic any more; the failure is reported next
    }
    if (state == Vpn::ConnectionState::Connected) {
        m_isInnerConnected = true;
        m_isTrafficHeld = false; // the firewall rules of the tunnel have replaced the block
        if (!m_hasServerAnswered) {
            emit trafficRouted(); // handleServerAnswer() reports "Connected"
            return;
        }
        m_isReconnecting = false;
    }
    setConnectionState(state);
}

void DnsttProtocol::onDnsttClientExited(int exitCode)
{
    if (m_stopping) {
        return;
    }
    logger.error() << "dnstt-client exited, code" << exitCode;
    m_hasClientFailed = true;
    if (!m_isStartingInner) {
        m_clientFailureTimer.start(0);
    }
}

// Called by the event loop. Above the first loop level a handler of the inner XRay protocol waits for the service, and
// releasing the protocol under it would crash.
void DnsttProtocol::handleClientFailure()
{
    if (!m_hasClientFailed || m_stopping) {
        return;
    }
    if (m_isStartingInner || isHandlerWaiting()) {
        m_clientFailureTimer.start(clientFailureRetryMs);
        return;
    }
    fail(ErrorCode::DnsttClientFailed);
}

ErrorCode DnsttProtocol::startDnsttClient(const dnstt::Resolver &resolver, int localPort)
{
    const QString program = Utils::executable(QStringLiteral("dnstt-client"), true);
#ifdef Q_OS_WIN
    // What an app that ended while connected has left. The tunnel first, because it needs this program.
    IpcClient::withInterface([](QSharedPointer<IpcInterfaceReplica> iface) { iface->xrayStop().waitForFinished(); });
    Utils::killProcessByName(program);
#endif
    m_dnsttProcess.reset(new QProcess());
    m_dnsttProcess->setProgram(program);
    m_dnsttProcess->setArguments(dnstt::clientArguments(resolver, m_publicKey, m_domain, localPort));
    m_dnsttProcess->setProcessChannelMode(QProcess::MergedChannels);

    connect(m_dnsttProcess.data(), &QProcess::readyRead, this, [this]() {
        // dnstt-client logs sessions and errors; it never prints keys or traffic.
        const QByteArray output = m_dnsttProcess->readAll();
        const QString out = QString::fromUtf8(output).trimmed();
        if (!out.isEmpty()) {
            logger.info() << "[dnstt-client]" << out;
        }
        onDnsttClientOutput(output);
    });
    connect(m_dnsttProcess.data(), &QProcess::finished, this, [this](int exitCode, QProcess::ExitStatus) {
        onDnsttClientExited(exitCode);
    });

    m_dnsttProcess->start();
    if (!m_dnsttProcess->waitForStarted(3000)) {
        logger.error() << "dnstt-client did not start:" << m_dnsttProcess->errorString();
        m_dnsttProcess.reset();
        return ErrorCode::DnsttClientFailed;
    }

    // Wait until it accepts on the local port (it listens at once; the tunnel itself opens with the first stream). The
    // connection stays open until the server has answered, because dnstt-client reports that for a connection.
    for (int waited = 0; waited < clientListenTimeoutMs; waited += 200) {
        m_probe.reset(new QTcpSocket);
        m_probe->connectToHost(QHostAddress::LocalHost, static_cast<quint16>(localPort));
        if (m_probe->waitForConnected(200)) {
            return ErrorCode::NoError;
        }
        if (m_dnsttProcess->state() == QProcess::NotRunning) {
            break;
        }
        QThread::msleep(200);
    }
    logger.error() << "dnstt-client is not listening on the local port";
    m_probe.reset();
    stopDnsttClient();
    return ErrorCode::DnsttClientFailed;
}

void DnsttProtocol::stopDnsttClient()
{
    if (!m_dnsttProcess) {
        return;
    }
    m_dnsttProcess->disconnect(this);
    if (m_dnsttProcess->state() != QProcess::NotRunning) {
        m_dnsttProcess->kill();
        m_dnsttProcess->waitForFinished(2000);
    }
    m_dnsttProcess.reset();
}

bool DnsttProtocol::addResolverRoute(const QString &ip)
{
    if (m_routeGateway.isEmpty() || ip.isEmpty() || QHostAddress(ip).isLoopback()) {
        return false;
    }
    return IpcClient::withInterface(
            [&](QSharedPointer<IpcInterfaceReplica> iface) {
                auto reply = iface->routeAddList(m_routeGateway, QStringList { ip });
                if (!reply.waitForFinished() || reply.returnValue() != 1) {
                    return false;
                }
                m_routedResolverIp = ip;
                return true;
            },
            []() { return false; });
}

// With the strict kill switch, or in a reconnect, everything is blocked until the tunnel is set up, but dnstt-client asks
// the resolver before. Windows allows the program, whatever the address.
void DnsttProtocol::allowResolver(const QString &ip)
{
#ifdef Q_OS_WIN
    const bool isPossible = !ip.isEmpty();
#else
    const bool isPossible = NetworkUtilities::checkIPv4Format(ip);
#endif
    if (!isPossible || QHostAddress(ip).isLoopback()) {
        return;
    }
    IpcClient::withInterface([&](QSharedPointer<IpcInterfaceReplica> iface) {
        m_isFirewallChanged = true;
        auto reply = iface->allowDnsTunnel(ip);
        if (!reply.waitForFinished() || !reply.returnValue()) {
            logger.warning() << "Could not allow the DNS resolver in the firewall; continuing";
        }
    });
}

// Undoes allowResolver(), unless the traffic is held for a reconnect, and addResolverRoute().
void DnsttProtocol::removeResolverRoute()
{
    if (!m_isTrafficHeld && std::exchange(m_isFirewallChanged, false)) {
        IpcClient::withInterface([](QSharedPointer<IpcInterfaceReplica> iface) {
            auto reply = iface->disableKillSwitch();
            if (!reply.waitForFinished() || !reply.returnValue()) {
                logger.warning() << "Could not reset the firewall";
            }
        });
    }
    if (m_routedResolverIp.isEmpty()) {
        return;
    }
    const QString ip = m_routedResolverIp;
    m_routedResolverIp.clear();
    IpcClient::withInterface([&](QSharedPointer<IpcInterfaceReplica> iface) {
        auto reply = iface->routeDeleteList(m_routeGateway, QStringList { ip });
        reply.waitForFinished();
    });
}

int DnsttProtocol::freeLocalPort()
{
    QTcpServer server;
    if (!server.listen(QHostAddress::LocalHost, 0)) {
        return -1;
    }
    const int port = server.serverPort();
    server.close();
    return port;
}

QStringList DnsttProtocol::systemDnsServers()
{
    QStringList servers;
#ifdef Q_OS_WIN
    // The DNS servers of the adapter that holds the default route (the ISP's or the router's resolver).
    const int ifaceIndex = NetworkUtilities::getGatewayAndIface().second.index();
    ULONG size = 15000;
    QByteArray buffer(static_cast<int>(size), 0);
    ULONG flags = GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_FRIENDLY_NAME;
    ULONG result = GetAdaptersAddresses(AF_UNSPEC, flags, nullptr,
                                        reinterpret_cast<PIP_ADAPTER_ADDRESSES>(buffer.data()), &size);
    if (result == ERROR_BUFFER_OVERFLOW) {
        buffer.resize(static_cast<int>(size));
        result = GetAdaptersAddresses(AF_UNSPEC, flags, nullptr,
                                      reinterpret_cast<PIP_ADAPTER_ADDRESSES>(buffer.data()), &size);
    }
    if (result != NO_ERROR) {
        return servers;
    }
    for (auto *a = reinterpret_cast<PIP_ADAPTER_ADDRESSES>(buffer.data()); a; a = a->Next) {
        if (ifaceIndex > 0 && static_cast<int>(a->IfIndex) != ifaceIndex) {
            continue;
        }
        for (auto *dns = a->FirstDnsServerAddress; dns; dns = dns->Next) {
            const QHostAddress address(dns->Address.lpSockaddr);
            // IPv6 site-local fec0:: placeholders and loopback are not real resolvers.
            if (!address.isNull() && !address.isLoopback() && !address.toString().startsWith(QLatin1String("fec0:"))) {
                servers.append(address.toString());
            }
        }
    }
#else
    QFile resolvConf(QStringLiteral("/etc/resolv.conf"));
    if (resolvConf.open(QIODevice::ReadOnly)) {
        for (const QByteArray &line : resolvConf.readAll().split('\n')) {
            const QList<QByteArray> parts = line.simplified().split(' ');
            if (parts.size() >= 2 && parts.at(0) == "nameserver") {
                const QHostAddress address(QString::fromLatin1(parts.at(1)));
                if (!address.isNull() && !address.isLoopback()) {
                    servers.append(address.toString());
                }
            }
        }
    }
#endif
    return servers;
}
