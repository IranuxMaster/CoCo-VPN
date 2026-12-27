#include "xrayProtocol.h"

#include "core/protocols/protocolUtils.h"
#include "core/utils/constants/configKeys.h"
#include "core/utils/constants/protocolConstants.h"
#include "core/utils/ipcClient.h"
#include "core/utils/networkUtilities.h"
#include "core/utils/serialization/serialization.h"
#include "ipc.h"
#include "logMask.h"

#include <QCryptographicHash>
#include <QJsonArray>
#include <QJsonDocument>
#include <QTimer>
#include <QJsonObject>
#include <QNetworkInterface>
#include <QtCore/qlogging.h>
#include <QtCore/qobjectdefs.h>
#include <QtCore/qprocess.h>

#include <exception>
#include <tuple>
#include <utility>

namespace
{
    // A working server answers within a few seconds. The same limit as for WireGuard.
    constexpr int firstAnswerTimeoutMs = 30000;
}

// Gives XRay the known address of a server that the profile names, for a start while the traffic is blocked: Windows
// cannot look the name up then. The name itself stays in the profile, because it is also what XRay tells the server.
static void addServerAddress(QJsonObject &xrayConfig, const QString &serverAddress)
{
    if (!NetworkUtilities::checkIPv4Format(serverAddress)) {
        return;
    }
    QStringList names;
    QJsonArray outbounds = xrayConfig.value(QLatin1String("outbounds")).toArray();
    for (qsizetype i = 0; i < outbounds.size(); ++i) {
        QJsonObject outbound = outbounds.at(i).toObject();
        const QJsonObject settings = outbound.value(QLatin1String("settings")).toObject();
        QJsonArray servers = settings.value(QLatin1String("vnext")).toArray();
        if (servers.isEmpty()) {
            servers = settings.value(QLatin1String("servers")).toArray();
        }
        servers.append(settings); // the short form
        bool isNamed = false;
        for (const QJsonValue &server : std::as_const(servers)) {
            const QString name = server.toObject().value(QLatin1String("address")).toString();
            if (!name.isEmpty() && QHostAddress(name).isNull()) {
                isNamed = true;
                names.append(name);
            }
        }
        if (isNamed) {
            QJsonObject stream = outbound.value(QLatin1String("streamSettings")).toObject();
            QJsonObject socket = stream.value(QLatin1String("sockopt")).toObject();
            socket.insert(QLatin1String("domainStrategy"), QLatin1String("UseIPv4"));
            stream.insert(QLatin1String("sockopt"), socket);
            outbound.insert(QLatin1String("streamSettings"), stream);
            outbounds.replace(i, outbound);
        }
    }
    names.removeDuplicates();
    if (names.size() != 1) {
        return; // no name, or no way to tell whose address this is
    }
    QJsonObject dns = xrayConfig.value(QLatin1String("dns")).toObject();
    QJsonObject hosts = dns.value(QLatin1String("hosts")).toObject();
    if (!hosts.contains(names.first())) {
        hosts.insert(names.first(), serverAddress);
    }
    dns.insert(QLatin1String("hosts"), hosts);
    xrayConfig.insert(QLatin1String("dns"), dns);
    xrayConfig.insert(QLatin1String("outbounds"), outbounds);
}

#ifdef Q_OS_MACOS
static const QString tunName = "utun22";
#else
static const QString tunName = "tun2";
#endif

XrayProtocol::XrayProtocol(const QJsonObject &configuration, QObject *parent) : VpnProtocol(configuration, parent)
{
    m_vpnGateway = amnezia::protocols::xray::defaultLocalAddr;
    m_vpnLocalAddress = amnezia::protocols::xray::defaultLocalAddr;
    m_routeGateway = NetworkUtilities::getGatewayAndIface().first;

    m_routeMode = static_cast<amnezia::RouteMode>(configuration.value(amnezia::configKey::splitTunnelType).toInt());
    m_remoteAddress = NetworkUtilities::getIPAddress(m_rawConfig.value(amnezia::configKey::hostName).toString());

    const QString primaryDns = configuration.value(amnezia::configKey::dns1).toString();
    m_dnsServers.push_back(QHostAddress(primaryDns));
    if (primaryDns != amnezia::protocols::dns::amneziaDnsIp) {
        const QString secondaryDns = configuration.value(amnezia::configKey::dns2).toString();
        m_dnsServers.push_back(QHostAddress(secondaryDns));
    }

    QJsonObject xrayConfiguration = configuration.value(ProtocolUtils::key_proto_config_data(Proto::Xray)).toObject();
    if (xrayConfiguration.isEmpty()) {
        xrayConfiguration = configuration.value(ProtocolUtils::key_proto_config_data(Proto::SSXray)).toObject();
    }

    if (xrayConfiguration.isEmpty()) {
        qWarning() << "Xray config wrapper is empty";
        m_xrayConfig = {};
    }

    m_xrayConfig = QJsonDocument::fromJson(xrayConfiguration.value(amnezia::configKey::config).toString().toUtf8()).object();
    if (m_xrayConfig.isEmpty()) {
        qWarning() << "Xray config string is not a valid JSON object";
        m_xrayConfig = {};
    }
}

XrayProtocol::~XrayProtocol()
{
    qDebug() << "XrayProtocol::~XrayProtocol()";
    // Not stop(), which would end a block that belongs to the reconnect of the DNS tunnel around this protocol. One that
    // was never started has changed nothing, and must not end the block it could not take over either.
    if (m_isStarted) {
        cleanUp();
    }
    setConnectionState(Vpn::ConnectionState::Disconnected);
}

ErrorCode XrayProtocol::start()
{
    qDebug() << "XrayProtocol::start()";

    const ErrorCode error = startXray();
    return error == ErrorCode::NoError ? error : endAfterFailure(error);
}

ErrorCode XrayProtocol::startXray()
{
    m_isStarted = true;
    if (m_xrayConfig.isEmpty()) {
        return ErrorCode::ConnectionConfigInvalid;
    }

    // Inject SOCKS5 auth into the inbound before starting xray.
    // Re-uses existing credentials if the config already has them (e.g. imported config).
    amnezia::serialization::inbounds::InboundCredentials creds;
    QJsonObject xrayConfig;
    try {
        creds = amnezia::serialization::inbounds::EnsureInboundAuth(m_xrayConfig);
        xrayConfig = m_xrayConfig;
        m_isServerChecked = !m_isServerCheckSkipped && addCheckInbound(xrayConfig);
    } catch (const std::exception &e) {
        qCritical() << "EnsureInboundAuth failed:" << e.what();
        return ErrorCode::TunnelNetworkSetupFailed; // no free local port
    }
    if (m_isTrafficHeld) {
        addServerAddress(xrayConfig, m_remoteAddress);
    }
    m_socksUser = creds.username;
    m_socksPassword = creds.password;
    m_socksPort = creds.port;

    // A reconnect may be on another network.
    m_routeGateway = NetworkUtilities::getGatewayAndIface().first;

    QString xrayConfigStr = QJsonDocument(xrayConfig).toJson(QJsonDocument::Compact);
    if (xrayConfigStr.isEmpty()) {
        qCritical() << "Xray config is empty";
        return ErrorCode::XrayExecutableCrashed;
    }

    // Fix fingerprint: old configs may contain "Mozilla/5.0" which xray-core rejects.
    // Replace with the correct default at runtime so stale stored configs still work.
    if (xrayConfigStr.contains("Mozilla/5.0", Qt::CaseInsensitive)) {
        xrayConfigStr.replace("Mozilla/5.0", amnezia::protocols::xray::defaultFingerprint,
                              Qt::CaseInsensitive);
        qDebug() << "XrayProtocol: patched legacy fingerprint to"
                 << amnezia::protocols::xray::defaultFingerprint;
    }

    // Fix inbound listen address: old configs may use "10.33.0.2" which doesn't exist
    // until TUN is created. xray must listen on 127.0.0.1 so tun2socks can connect.
    if (xrayConfigStr.contains(amnezia::protocols::xray::defaultLocalAddr)) {
        xrayConfigStr.replace(amnezia::protocols::xray::defaultLocalAddr,
                              amnezia::protocols::xray::defaultLocalListenAddr);
        qDebug() << "XrayProtocol: patched legacy inbound listen address to 127.0.0.1";
    }

    return IpcClient::withInterface(
            [&](QSharedPointer<IpcInterfaceReplica> iface) {
                allowServerAddress();
                auto xrayStart = iface->xrayStart(xrayConfigStr);
                if (!xrayStart.waitForFinished() || !xrayStart.returnValue()) {
                    qCritical() << "Failed to start xray";
                    return ErrorCode::XrayExecutableCrashed;
                }
                // The first time nothing is changed on this computer before the server has answered. A reconnect sets
                // up the tunnel first, so that no traffic goes around it, and then waits (onRoutingReady).
                if (!m_isReconnecting && m_isServerChecked) {
                    checkServer(firstAnswerTimeoutMs);
                    return ErrorCode::NoError;
                }
                return startTun2Socks();
            },
            []() { return ErrorCode::AmneziaServiceConnectionFailed; });
}

// A local port of its own for the check, whose connections always go to the server. Nobody else knows its password.
// False if the profile does not say which outbound is the server.
bool XrayProtocol::addCheckInbound(QJsonObject &xrayConfig)
{
    const int ownPort = amnezia::serialization::inbounds::GetInboundCredentials(xrayConfig).port;
    QString ownTag;
    for (const QJsonValue &inbound : xrayConfig.value(QLatin1String("inbounds")).toArray()) {
        if (inbound.toObject().value(QLatin1String("port")).toInt() == ownPort) {
            ownTag = inbound.toObject().value(QLatin1String("tag")).toString();
        }
    }

    const QString tag = QStringLiteral("answer-check");
    QJsonObject changed = xrayConfig;
    if (!ServerAnswerCheck::routeToServer(changed, tag, ownTag)) {
        qWarning() << "XrayProtocol: the server check is skipped, the profile does not say which outbound is the server";
        return false;
    }
    const auto creds = amnezia::serialization::inbounds::AddLocalInbound(changed, tag);
    m_checkProxy = { static_cast<quint16>(creds.port), creds.username, creds.password };
    xrayConfig = changed;
    return true;
}

// With the strict kill switch everything is blocked until the tunnel is set up, but the server is asked before that.
void XrayProtocol::allowServerAddress()
{
#ifndef Q_OS_WIN // the firewall there lets through what the service sends, and XRay runs inside it
    // Around the DNS tunnel DnsttProtocol does this.
    if (m_isServerCheckSkipped || !NetworkUtilities::checkIPv4Format(m_remoteAddress)) {
        return;
    }
    IpcClient::withInterface([this](QSharedPointer<IpcInterfaceReplica> iface) {
        auto reply = iface->resetKillSwitchAllowedRange(QStringList(m_remoteAddress));
        if (!reply.waitForFinished() || !reply.returnValue()) {
            qWarning() << "Failed to allow the address of the server";
        }
    });
#endif
}

void XrayProtocol::stop()
{
    qDebug() << "XrayProtocol::stop()";

    m_isTrafficHeld = m_isTrafficHeld && m_isBlockKept;
    cleanUp();
    setConnectionState(Vpn::ConnectionState::Disconnected);
}

// Undoes everything a start may have done, however far it came.
void XrayProtocol::cleanUp()
{
    m_isReconnecting = false;
    m_isRouted = false;
    m_tun2socksRetryCount = 0;
    ignoreLateSignals();

    IpcClient::withInterface([this](QSharedPointer<IpcInterfaceReplica> iface) {
        if (!m_isTrafficHeld) {
            auto disableKillSwitch = iface->disableKillSwitch();
            if (!disableKillSwitch.waitForFinished() || !disableKillSwitch.returnValue())
                qWarning() << "Failed to disable killswitch";
        }

        auto StartRoutingIpv6 = iface->StartRoutingIpv6();
        if (!StartRoutingIpv6.waitForFinished() || !StartRoutingIpv6.returnValue())
            qWarning() << "Failed to start routing ipv6";

        auto restoreResolvers = iface->restoreResolvers();
        if (!restoreResolvers.waitForFinished() || !restoreResolvers.returnValue())
            qWarning() << "Failed to restore resolvers";

        auto deleteTun = iface->deleteTun(tunName);
        if (!deleteTun.waitForFinished() || !deleteTun.returnValue())
            qWarning() << "Failed to delete tun";

        auto xrayStop = iface->xrayStop();
        if (!xrayStop.waitForFinished() || !xrayStop.returnValue())
            qWarning() << "Failed to stop xray";
    });

    if (m_tun2socksProcess) {
        m_tun2socksProcess->blockSignals(true);

#ifndef Q_OS_WIN
        m_tun2socksProcess->terminate();
        auto waitForFinished = m_tun2socksProcess->waitForFinished(1000);
        if (!waitForFinished.waitForFinished() || !waitForFinished.returnValue()) {
            qWarning() << "Failed to terminate tun2socks. Killing the process...";
            m_tun2socksProcess->kill();
        }
#else
        // terminate does not do anything useful on Windows
        // so just kill the process
        m_tun2socksProcess->kill();
#endif

        m_tun2socksProcess->close();
        m_tun2socksProcess.reset();
    }
}

// Before the first wait for the service, which runs the event loop: the server may answer just then.
void XrayProtocol::ignoreLateSignals()
{
    ++m_tunnelNumber;
    if (m_serverCheck) {
        m_serverCheck->stop();
    }
}

void XrayProtocol::stopForReconnect()
{
    if (isConnected()) {
        m_isLost = false;
    }
    ignoreLateSignals();
    m_isTrafficHeld = isProtecting() && holdTraffic(m_rawConfig, !m_isLost);
    cleanUp();
    setConnectionState(Vpn::ConnectionState::Disconnected);
    m_isReconnecting = true;
}

// Whether the user's traffic goes through the tunnel or is held for it. Not before the first connection.
bool XrayProtocol::isProtecting() const
{
    return m_isRouted || m_isReconnecting || m_isTrafficHeld;
}

// With the kill switch on, the traffic of a connection that was up stays blocked. Returns the error to show.
ErrorCode XrayProtocol::endAfterFailure(ErrorCode error)
{
    ignoreLateSignals();
    m_isTrafficHeld = isProtecting() && holdTraffic(m_rawConfig, false);
    m_isLost = m_isTrafficHeld;
    cleanUp();
    emit trafficBlockedChanged(m_isTrafficHeld);
    return m_isTrafficHeld ? errorWhileBlocked(error) : error;
}

ErrorCode XrayProtocol::errorWhileBlocked(ErrorCode error)
{
    const bool isNoAnswer = error == ErrorCode::TunnelNoAnswer || error == ErrorCode::TunnelNoAnswerTrafficBlocked;
    return isNoAnswer ? ErrorCode::TunnelNoAnswerTrafficBlocked : ErrorCode::TunnelActivationFailedTrafficBlocked;
}

void XrayProtocol::fail(ErrorCode error)
{
    const ErrorCode shownError = endAfterFailure(error);
    setConnectionState(Vpn::ConnectionState::Disconnected);
    setLastError(shownError);
}

void XrayProtocol::setTrafficHeld(bool isHeld, bool isLost)
{
    m_isTrafficHeld = isHeld;
    m_isLost = isLost;
}

bool XrayProtocol::keepTrafficBlocked()
{
    m_isBlockKept = m_isTrafficHeld;
    return m_isBlockKept;
}

void XrayProtocol::leaveTrafficBlock()
{
    m_isTrafficHeld = true;
    m_isBlockKept = true;
}

bool XrayProtocol::takeTrafficBlock()
{
    m_isTrafficHeld = holdTraffic(m_rawConfig, false);
    m_isLost = m_isTrafficHeld;
    return m_isTrafficHeld;
}

bool XrayProtocol::holdTraffic(const QJsonObject &configuration, bool isForReconnect)
{
    if (!QVariant(configuration.value(configKey::killSwitchOption).toString()).toBool()) {
        return false;
    }
    return IpcClient::withInterface(
            [isForReconnect](QSharedPointer<IpcInterfaceReplica> iface) {
                auto reply = iface->blockTraffic(isForReconnect);
                return reply.waitForFinished() && reply.returnValue();
            },
            []() { return false; });
}

bool XrayProtocol::isWaitingForServer() const
{
    return m_serverCheck && m_serverCheck->isRunning();
}

void XrayProtocol::skipServerCheck()
{
    m_isServerCheckSkipped = true;
}

void XrayProtocol::onRoutingReady()
{
    m_isRouted = true;
    m_isTrafficHeld = false; // the firewall rules of the tunnel have replaced the block
    if (!m_isReconnecting || !m_isServerChecked) {
        m_isReconnecting = false;
        setConnectionState(Vpn::ConnectionState::Connected);
        return;
    }
    emit trafficRouted();
    // The routes wait for the service, and the tunnel may have failed meanwhile.
    if (m_isReconnecting) {
        checkServer(ServerAnswerCheck::noLimit);
    }
}

void XrayProtocol::checkServer(int limitMs)
{
    // Both addresses, also where only the first one is used: that may be a private one, which many servers refuse.
    const QStringList dnsServers { m_rawConfig.value(amnezia::configKey::dns1).toString(),
                                   m_rawConfig.value(amnezia::configKey::dns2).toString() };
    const QList<ServerAnswerCheck::Target> targets = ServerAnswerCheck::targetsFor(m_xrayConfig, dnsServers);

    // May run from a signal of the previous check.
    if (m_serverCheck) {
        m_serverCheck.take()->deleteLater();
    }
    m_serverCheck.reset(new ServerAnswerCheck(m_checkProxy, targets));

    connect(m_serverCheck.data(), &ServerAnswerCheck::answered, this, [this]() {
        qDebug() << "XrayProtocol: the server has answered";
        if (m_isReconnecting) {
            m_isReconnecting = false;
            setConnectionState(Vpn::ConnectionState::Connected);
        } else if (ErrorCode err = startTun2Socks(); err != ErrorCode::NoError) {
            fail(err);
        }
    });
    connect(m_serverCheck.data(), &ServerAnswerCheck::noAnswer, this, [this]() {
        qWarning() << "XrayProtocol: the server has not answered";
        fail(ErrorCode::TunnelNoAnswer);
    });

    qDebug() << "XrayProtocol: waiting for an answer of the server, targets:" << targets.size();
    m_serverCheck->start(limitMs);
}

ErrorCode XrayProtocol::startTun2Socks()
{
    const quint64 number = ++m_tunnelNumber;
    m_isLogReadRunning = false;
    m_isLogReadDue = false;
    m_logEnd.clear();
    m_tun2socksExit.reset();
    m_isTun2SocksReady = false;
    m_tun2socksProcess = IpcClient::CreatePrivilegedProcess();
    if (!m_tun2socksProcess || !m_tun2socksProcess->waitForSource()) {
        return ErrorCode::AmneziaServiceConnectionFailed;
    }

    const QString proxyUrl = QString("socks5://%1:%2@127.0.0.1:%3").arg(m_socksUser, m_socksPassword, QString::number(m_socksPort));

    m_tun2socksProcess->setProgram(PermittedProcess::Tun2Socks);
    m_tun2socksProcess->setArguments({ "-device", QString("tun://%1").arg(tunName), "-proxy", proxyUrl });

    connect(
            m_tun2socksProcess.data(), &IpcProcessInterfaceReplica::readyReadStandardError, this, 
            [this, number]() {
                if (number == m_tunnelNumber) { // the signal is queued, so it can arrive after the stop
                    readTun2SocksLog();
                }
            },
            Qt::QueuedConnection);

    connect(
            m_tun2socksProcess.data(), &IpcProcessInterfaceReplica::finished, this,
            [this, number](int exitCode, QProcess::ExitStatus exitStatus) {
                if (number != m_tunnelNumber) {
                    return; // stopped meanwhile
                }
                // Its last lines first, which often say why it ended; then onTun2SocksEnded().
                m_tun2socksExit = { exitCode, exitStatus };
                readTun2SocksLog();
            },
            Qt::QueuedConnection);

    // It may hang before it has made the network adapter, and would leave the app at "Connecting..." for good.
    QTimer::singleShot(m_adapterTimeoutMs, this, [this, number]() {
        if (number != m_tunnelNumber || m_isTun2SocksReady || m_tun2socksExit) {
            return;
        }
        qCritical() << "Tun2socks has not made the network adapter";
        fail(ErrorCode::Tun2SockExecutableCrashed);
    });

    m_tun2socksProcess->start();
    return ErrorCode::NoError;
}

void XrayProtocol::setAdapterTimeout(int limitMs)
{
    m_adapterTimeoutMs = limitMs;
}

// tun2socks writes a line for each connection. Waiting here for the reply would run the event loop, in which the next
// line would wait again, and under heavy traffic the stack would overflow. So there is one read at a time, without a
// wait; lines that come meanwhile are read together after it.
void XrayProtocol::readTun2SocksLog()
{
    if (m_isLogReadRunning) {
        m_isLogReadDue = true;
        return;
    }
    m_isLogReadRunning = true;
    m_isLogReadDue = false;

    const quint64 number = m_tunnelNumber;
    auto *const watcher = new QRemoteObjectPendingCallWatcher(m_tun2socksProcess->readAllStandardError());
    connect(watcher, &QRemoteObjectPendingCallWatcher::finished, watcher, &QObject::deleteLater);
    connect(watcher, &QRemoteObjectPendingCallWatcher::finished, this, [this, number](QRemoteObjectPendingCallWatcher *call) {
        if (number != m_tunnelNumber) {
            return;
        }
        m_isLogReadRunning = false;
        bool isReady = false;
        if (call->error() == QRemoteObjectPendingCall::NoError) {
            isReady = logTun2Socks(QString::fromUtf8(call->returnValue().toByteArray()));
        } else {
            qWarning() << "Failed to read output from tun2socks";
        }

        // The rest comes last: it waits for the service and may end the tunnel.
        if (m_isLogReadDue) {
            readTun2SocksLog();
        } else if (m_tun2socksExit) {
            logTun2Socks("\n"); // a last line without its end
            onTun2SocksEnded(m_tun2socksExit->first, m_tun2socksExit->second);
            return;
        }
        if (isReady) {
            onTun2SocksReady();
        }
    });
}

// Writes what tun2socks says into the app's log, without the lines about the user's connections. Several lines may come
// at once and the last one may be cut; its beginning is kept for the next time. True if tun2socks has said it is ready.
bool XrayProtocol::logTun2Socks(const QString &text)
{
    QStringList lines = (m_logEnd + text).split('\n');
    m_logEnd = lines.takeLast().left(maxLogLineLength);

    bool isReady = false;
    for (const QString &line : std::as_const(lines)) {
        if (!line.contains("[TCP]") && !line.contains("[UDP]") && !line.trimmed().isEmpty()) {
            qDebug() << "[tun2socks]:" << logMask::maskAccessData(line);
        }
        isReady = isReady || (line.contains("[STACK] tun://") && line.contains("<-> socks5://"));
    }
    return isReady;
}

void XrayProtocol::onTun2SocksReady()
{
    m_isTun2SocksReady = true;
    const quint64 number = m_tunnelNumber;
    const ErrorCode res = setupRouting();
    if (number != m_tunnelNumber) {
        // tun2socks ended meanwhile, which has been reported, but some routes and rules came after that.
        endAfterFailure(ErrorCode::NoError);
    } else if (m_tun2socksExit) {
        return; // onTun2SocksEnded() starts it again or reports it
    } else if (res != ErrorCode::NoError) {
        fail(res);
    } else {
        onRoutingReady();
    }
}

void XrayProtocol::onTun2SocksEnded(int exitCode, QProcess::ExitStatus exitStatus)
{
    const quint64 number = m_tunnelNumber;
    // Check stdout for "resource busy" — the TUN device was not yet released
    // by the previous tun2socks instance. Retry after a short delay.
    bool resourceBusy = false;
    if (const auto process = m_tun2socksProcess) {
        auto readOut = process->readAllStandardOutput();
        if (readOut.waitForFinished()) {
            resourceBusy = readOut.returnValue().contains("resource busy");
        }
    }
    if (number != m_tunnelNumber) {
        return;
    }

    if (resourceBusy && m_tun2socksRetryCount < maxTun2SocksRetries) {
        m_tun2socksRetryCount++;
        qWarning() << QString("Tun2socks: TUN resource busy, retrying (%1/%2) in %3ms...")
                          .arg(m_tun2socksRetryCount)
                          .arg(maxTun2SocksRetries)
                          .arg(tun2socksRetryDelayMs);
        QTimer::singleShot(tun2socksRetryDelayMs, this, [this, number]() {
            if (number != m_tunnelNumber) {
                return; // stopped meanwhile, and XRay with it
            }
            if (ErrorCode err = startTun2Socks(); err != ErrorCode::NoError) {
                fail(err);
            }
        });
        return;
    }

    m_tun2socksRetryCount = 0;

    if (exitStatus == QProcess::ExitStatus::CrashExit) {
        qCritical() << "Tun2socks process crashed!";
    } else {
        qCritical() << QString("Tun2socks process was closed with %1 exit code").arg(exitCode);
    }
    fail(ErrorCode::Tun2SockExecutableCrashed);
}

ErrorCode XrayProtocol::setupRouting()
{
    return IpcClient::withInterface(
            [this](QSharedPointer<IpcInterfaceReplica> iface) -> ErrorCode {
                // Only the firewall rules on Windows are made for certain adapters.
                bool isForAdapters = m_testedAdapters.has_value();
                int inetAdapterIndex = -1;
#ifdef Q_OS_WIN
                isForAdapters = true;
                inetAdapterIndex = NetworkUtilities::AdapterIndexTo(QHostAddress(m_remoteAddress));
#endif
                auto createTun = iface->createTun(tunName, amnezia::protocols::xray::defaultLocalAddr);
                if (!createTun.waitForFinished() || !createTun.returnValue()) {
                    qCritical() << "Failed to assign IP address for TUN";
                    return ErrorCode::TunnelNetworkSetupFailed;
                }

                auto updateResolvers = iface->updateResolvers(tunName, m_dnsServers);
                if (!updateResolvers.waitForFinished() || !updateResolvers.returnValue()) {
                    qCritical() << "Failed to set DNS resolvers for TUN";
                    return ErrorCode::TunnelNetworkSetupFailed;
                }

                int vpnAdapterIndex = 0;
#ifdef Q_OS_WIN
                vpnAdapterIndex = -1;
                QList<QNetworkInterface> netInterfaces = QNetworkInterface::allInterfaces();
                for (auto &netInterface : netInterfaces) {
                    for (auto &address : netInterface.addressEntries()) {
                        if (m_vpnLocalAddress == address.ip().toString())
                            vpnAdapterIndex = netInterface.index();
                    }
                }
#endif
                if (m_testedAdapters) {
                    std::tie(inetAdapterIndex, vpnAdapterIndex) = *m_testedAdapters;
                }
                const bool killSwitchEnabled = QVariant(m_rawConfig.value(configKey::killSwitchOption).toString()).toBool();
                if (killSwitchEnabled) {
                    if (vpnAdapterIndex != -1) {
                        QJsonObject config = m_rawConfig;
                        config.insert("vpnServer", m_remoteAddress);
                        config.insert("isDnsTunnel", m_isServerCheckSkipped);

                        auto enableKillSwitch = IpcClient::Interface()->enableKillSwitch(config, vpnAdapterIndex);
                        if (!enableKillSwitch.waitForFinished() || !enableKillSwitch.returnValue()) {
                            qCritical() << "Failed to enable killswitch";
                            return ErrorCode::TunnelNetworkSetupFailed;
                        }
                    } else
                        qWarning() << "Failed to get vpnAdapterIndex. Killswitch disabled";
                }

                if (m_routeMode == amnezia::RouteMode::VpnAllSites) {
                    static const QStringList subnets = { "1.0.0.0/8",  "2.0.0.0/7",  "4.0.0.0/6",  "8.0.0.0/5",
                                                         "16.0.0.0/4", "32.0.0.0/3", "64.0.0.0/2", "128.0.0.0/1" };

                    auto routeAddList = iface->routeAddList(m_vpnGateway, subnets);
                    if (!routeAddList.waitForFinished() || routeAddList.returnValue() != subnets.count()) {
                        qCritical() << "Failed to set routes for TUN";
                        return ErrorCode::TunnelNetworkSetupFailed;
                    }
                }

                auto StopRoutingIpv6 = iface->StopRoutingIpv6();
                if (!StopRoutingIpv6.waitForFinished() || !StopRoutingIpv6.returnValue()) {
                    qCritical() << "Failed to disable IPv6 routing";
                    return ErrorCode::TunnelNetworkSetupFailed;
                }

                // A reconnect can start before the network is back. Only the tunnel's own rules end the block, and they do not
                // need the other adapter.
                if (!isForAdapters) {
                    return ErrorCode::NoError;
                }
                if (vpnAdapterIndex != -1 && (inetAdapterIndex != -1 || m_isTrafficHeld)) {
                    QJsonObject config = m_rawConfig;
                    config.insert("inetAdapterIndex", inetAdapterIndex);
                    config.insert("vpnAdapterIndex", vpnAdapterIndex);
                    config.insert("vpnGateway", m_vpnGateway);
                    config.insert("vpnServer", m_remoteAddress);
                    config.insert("isDnsTunnel", m_isServerCheckSkipped);

                    auto enablePeerTraffic = iface->enablePeerTraffic(config);
                    if (!enablePeerTraffic.waitForFinished() || !enablePeerTraffic.returnValue()) {
                        qCritical() << "Failed to enable peer traffic";
                        return ErrorCode::TunnelNetworkSetupFailed;
                    }
                } else {
                    qWarning() << "Failed to get adapter indexes. Split-tunneling disabled";
                    if (m_isTrafficHeld) {
                        return ErrorCode::TunnelNetworkSetupFailed; // the block would stay
                    }
                }
                return ErrorCode::NoError;
            },
            []() { return ErrorCode::AmneziaServiceConnectionFailed; });
}
