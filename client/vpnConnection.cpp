#include "vpnConnection.h"

#include <QDebug>
#include <QEventLoop>
#include <QFile>
#include <QHostInfo>
#include <QJsonObject>
#include <QNetworkInterface>
#include <QObject>
#include <QSharedPointer>
#include <QString>
#include <QStringList>
#include <QThread>
#include <QTimer>
#include <utility>

#include <core/configurators/openVpnConfigurator.h>
#include <core/configurators/wireguardConfigurator.h>

#ifdef AMNEZIA_DESKTOP
    #include "core/utils/ipcClient.h"
    #include <core/protocols/wireGuardProtocol.h>
    #include <core/protocols/xrayProtocol.h>
    #include <QRemoteObjectPendingCallWatcher>
#endif

#ifdef Q_OS_ANDROID
    #include "platforms/android/android_controller.h"

#endif

#if defined(Q_OS_IOS) || defined(MACOS_NE)
    #include "platforms/ios/ios_controller.h"
#endif

#include "core/utils/networkUtilities.h"
#include "core/utils/serverConfigUtils.h"
#include "logger.h"
#include "vpnConnection.h"

using namespace ProtocolUtils;

namespace
{
    // How soon to look again whether the wait that holds back a request has ended.
    constexpr int pendingRetryMsec = 20;
    // The service may end while it is asked, and then no answer comes.
    constexpr int serviceAnswerMsec = 5000;
}

VpnConnection::VpnConnection(SecureServersRepository* serversRepository, SecureAppSettingsRepository* appSettingsRepository, QObject *parent)
    : QObject(parent),
      m_serversRepository(serversRepository),
      m_appSettingsRepository(appSettingsRepository),
      m_checkTimer(this),
      m_pendingTimer(this),
      m_connectionState(Vpn::ConnectionState::Disconnected),
      m_uplinkTimer(this),
      m_amneziaVpnTimer(this)
{
    m_pendingTimer.setSingleShot(true);
    connect(&m_pendingTimer, &QTimer::timeout, this, &VpnConnection::runPending);

    m_uplinkTimer.setInterval(5000);
    connect(&m_uplinkTimer, &QTimer::timeout, this, &VpnConnection::checkUplink);

    m_amneziaVpnTimer.setInterval(5000);
    connect(&m_amneziaVpnTimer, &QTimer::timeout, this, &VpnConnection::requestAmneziaVpnState);

#if defined(Q_OS_IOS) || defined(MACOS_NE)
    m_checkTimer.setInterval(1000);
    connect(IosController::Instance(), &IosController::connectionStateChanged, this, &VpnConnection::setConnectionState);
    connect(IosController::Instance(), &IosController::bytesChanged, this, &VpnConnection::onBytesChanged);
#endif
}

VpnConnection::~VpnConnection()
{
}

void VpnConnection::onBytesChanged(quint64 receivedBytes, quint64 sentBytes)
{
    emit bytesChanged(receivedBytes, sentBytes);
}

void VpnConnection::onKillSwitchModeChanged(bool enabled)
{
#ifdef AMNEZIA_DESKTOP
    IpcClient::withInterface([enabled](QSharedPointer<IpcInterfaceReplica> iface){
        QRemoteObjectPendingReply<bool> reply = iface->refreshKillSwitch(enabled);
        if (reply.waitForFinished() && reply.returnValue())
            qDebug() << "VpnConnection::onKillSwitchModeChanged: Killswitch refreshed";
        else
            qWarning() << "VpnConnection::onKillSwitchModeChanged: Failed to execute remote refreshKillSwitch call";
    });
#endif
}

void VpnConnection::onConnectionStateChanged(Vpn::ConnectionState state)
{
#ifdef AMNEZIA_DESKTOP
    if (!m_serversRepository || !m_appSettingsRepository) {
        qCritical() << "VpnConnection::onConnectionStateChanged: repositories not initialized";
        return;
    }

    const QString defaultServerId = m_serversRepository->defaultServerId();
    DockerContainer container = DockerContainer::None;
    switch (m_serversRepository->serverKind(defaultServerId)) {
    case serverConfigUtils::ConfigType::SelfHostedAdmin: {
        const auto cfg = m_serversRepository->selfHostedAdminConfig(defaultServerId);
        if (cfg.has_value()) {
            container = cfg->defaultContainer;
        }
        break;
    }
    case serverConfigUtils::ConfigType::SelfHostedUser: {
        const auto cfg = m_serversRepository->selfHostedUserConfig(defaultServerId);
        if (cfg.has_value()) {
            container = cfg->defaultContainer;
        }
        break;
    }
    case serverConfigUtils::ConfigType::Native: {
        const auto cfg = m_serversRepository->nativeConfig(defaultServerId);
        if (cfg.has_value()) {
            container = cfg->defaultContainer;
        }
        break;
    }
    case serverConfigUtils::ConfigType::AmneziaPremiumV2:
    case serverConfigUtils::ConfigType::AmneziaFreeV3:
    case serverConfigUtils::ConfigType::ExternalPremium: {
        const auto cfg = m_serversRepository->apiV2Config(defaultServerId);
        if (cfg.has_value()) {
            container = cfg->defaultContainer;
        }
        break;
    }
    case serverConfigUtils::ConfigType::AmneziaPremiumV1:
    case serverConfigUtils::ConfigType::AmneziaFreeV2:
        break;
    case serverConfigUtils::ConfigType::Invalid:
    default:
        break;
    }

    IpcClient::withInterface([&](QSharedPointer<IpcInterfaceReplica> iface) {
        switch (state) {
            case Vpn::ConnectionState::Connected: {
                iface->resetIpStack();

                auto flushDns = iface->flushDns();
                if (flushDns.waitForFinished() && flushDns.returnValue())
                    qDebug() << "VpnConnection::onConnectionStateChanged: Successfully flushed DNS";
                else
                    qWarning() << "VpnConnection::onConnectionStateChanged: Failed to flush DNS";

                if (!ContainerUtils::isAwgContainer(container) && container != DockerContainer::WireGuard) {
                    // The protocol may have replaced those in m_vpnConfiguration.
                    const QStringList dnsServers = m_vpnProtocol->dnsServers();

#ifdef Q_OS_MACOS
                    if (!m_appSettingsRepository->isSitesSplitTunnelingEnabled() || m_appSettingsRepository->routeMode() != amnezia::RouteMode::VpnAllExceptSites) {
                        iface->routeAddList(m_vpnProtocol->vpnGateway(), dnsServers);
                    }
#else
                    iface->routeAddList(m_vpnProtocol->vpnGateway(), dnsServers);
#endif

                    if (m_appSettingsRepository->isSitesSplitTunnelingEnabled()) {
                        iface->routeDeleteList(m_vpnProtocol->vpnGateway(), QStringList() << "0.0.0.0");
                        RouteMode routeMode = m_appSettingsRepository->routeMode();
                        if (routeMode == amnezia::RouteMode::VpnOnlyForwardSites) {
                            QTimer::singleShot(1000, m_vpnProtocol.data(),
                                               [this, routeMode]() {
                                                   if (m_vpnProtocol) {
                                                       addSitesRoutes(m_vpnProtocol->vpnGateway(), routeMode);
                                                   }
                                               });
                        } else if (routeMode == amnezia::RouteMode::VpnAllExceptSites) {
                            iface->routeAddList(m_vpnProtocol->vpnGateway(), QStringList() << "0.0.0.0/1");
                            iface->routeAddList(m_vpnProtocol->vpnGateway(), QStringList() << "128.0.0.0/1");

                            iface->routeAddList(m_vpnProtocol->routeGateway(), QStringList() << remoteAddress());
#ifdef Q_OS_MACOS
                            iface->routeAddList(m_vpnProtocol->routeGateway(), dnsServers);
#endif
                            addSitesRoutes(m_vpnProtocol->routeGateway(), routeMode);
                        }
                    }
                }
            } break;
            case Vpn::ConnectionState::Disconnected:
            case Vpn::ConnectionState::Error: {
                auto flushDns = iface->flushDns();
                if (flushDns.waitForFinished(serviceAnswerMsec) && flushDns.returnValue())
                    qDebug() << "VpnConnection::onConnectionStateChanged: Successfully flushed DNS";
                else
                    qWarning() << "VpnConnection::onConnectionStateChanged: Failed to flush DNS";

                auto clearSavedRoutes = iface->clearSavedRoutes();
                if (clearSavedRoutes.waitForFinished(serviceAnswerMsec) && clearSavedRoutes.returnValue())
                    qDebug() << "VpnConnection::onConnectionStateChanged: Successfully cleared saved routes";
                else
                    qWarning() << "VpnConnection::onConnectionStateChanged: Failed to clear saved routes";
            } break;
            default:
                break;
        }
    });
#endif

#if defined(Q_OS_IOS) || defined(MACOS_NE)
    if (state == Vpn::ConnectionState::Connected ||
        state == Vpn::ConnectionState::Connecting ||
        state == Vpn::ConnectionState::Reconnecting) {
        m_checkTimer.start();
    } else {
        m_checkTimer.stop();
    }
#endif
}

const QString &VpnConnection::remoteAddress() const
{
    return m_remoteAddress;
}

void VpnConnection::setRepositories(SecureServersRepository* serversRepository, SecureAppSettingsRepository* appSettingsRepository)
{
    m_serversRepository = serversRepository;
    m_appSettingsRepository = appSettingsRepository;

    if (m_serversRepository) {
        connect(m_serversRepository, &SecureServersRepository::defaultServerChanged, this, &VpnConnection::onServerChange);
        connect(m_serversRepository, &SecureServersRepository::serverEdited, this, &VpnConnection::onServerChange);
        connect(m_serversRepository, &SecureServersRepository::serverRemoved, this, &VpnConnection::onServerChange);
    }
}

void VpnConnection::onServerChange()
{
    m_hasServerChange = true;
}

void VpnConnection::addSitesRoutes(const QString &gw, amnezia::RouteMode mode)
{
#ifdef AMNEZIA_DESKTOP
    if (!m_appSettingsRepository) {
        qCritical() << "VpnConnection::addSitesRoutes: repositories not initialized";
        return;
    }

    QStringList ips;
    QStringList sites;
    const QVariantMap &m = m_appSettingsRepository->vpnSites(mode);
    for (auto i = m.constBegin(); i != m.constEnd(); ++i) {
        if (NetworkUtilities::checkIpSubnetFormat(i.key())) {
            ips.append(i.key());
        } else {
            const QStringList siteIps = SecureAppSettingsRepository::siteIpList(i.value());
            for (const QString &ip : siteIps) {
                if (NetworkUtilities::checkIpSubnetFormat(ip)) {
                    ips.append(ip);
                }
            }
            sites.append(i.key());
        }
    }
    ips.removeDuplicates();

    IpcClient::withInterface([&](QSharedPointer<IpcInterfaceReplica> iface) {
        iface->routeAddList(gw, ips);
    });

    auto remainingLookups = QSharedPointer<int>::create(sites.size());
    auto needFlush = QSharedPointer<bool>::create(false);

    // re-resolve domains
    for (const QString &site : sites) {
        const auto &cbResolv = [this, site, gw, mode, ips, remainingLookups, needFlush](const QHostInfo &hostInfo) {
            QStringList resolvedIps;
            for (const QHostAddress &addr : hostInfo.addresses()) {
                if (addr.protocol() == QAbstractSocket::NetworkLayerProtocol::IPv4Protocol) {
                    resolvedIps.append(addr.toString());
                }
            }
            resolvedIps.removeDuplicates();
            qDebug() << "[SplitTunneling] addSitesRoutes resolved" << site << "->" << resolvedIps;

            QStringList newIps;
            for (const QString &ip : resolvedIps) {
                if (!ips.contains(ip)) {
                    IpcClient::withInterface([gw, ip](QSharedPointer<IpcInterfaceReplica> iface) {
                        iface->routeAddList(gw, QStringList() << ip);
                    });
                    newIps.append(ip);
                }
            }

            if (!newIps.isEmpty()) {
                m_appSettingsRepository->addVpnSite(mode, site, newIps);
                *needFlush = true;
            }

            if (--(*remainingLookups) > 0)
                return;

            if (!*needFlush)
                return;

            // Async flush: never waitForFinished() here — that re-enters the event loop and
            // can re-enter this QHostInfo callback until the stack overflows (0xc00000fd).
            IpcClient::withInterface([this](QSharedPointer<IpcInterfaceReplica> iface) {
                QRemoteObjectPendingReply<bool> reply = iface->flushDns();
                auto *watcher = new QRemoteObjectPendingCallWatcher(reply, this);
                QObject::connect(watcher, &QRemoteObjectPendingCallWatcher::finished, this,
                        [](QRemoteObjectPendingCallWatcher *call) {
                            if (call->error() != QRemoteObjectPendingCall::NoError
                                || !call->returnValue().toBool()) {
                                qWarning() << "VpnConnection::addSitesRoutes: Failed to flush DNS";
                            }
                            call->deleteLater();
                        });
            });
        };
        QHostInfo::lookupHost(site, this, cbResolv);
    }
#endif
}

QSharedPointer<VpnProtocol> VpnConnection::vpnProtocol() const
{
    return m_vpnProtocol;
}

void VpnConnection::disconnectSlots()
{
    if (m_vpnProtocol) {
        m_vpnProtocol->disconnect();
    }
}

ErrorCode VpnConnection::lastError() const
{
#ifdef Q_OS_ANDROID
    return m_androidError;
#endif

    if (m_refusal != ErrorCode::NoError) {
        return m_refusal;
    }

    if (m_vpnProtocol.isNull()) {
        return ErrorCode::InternalError;
    }

    return m_vpnProtocol.data()->lastError();
}

Vpn::ConnectionState VpnConnection::connectionState() const
{
    return m_connectionState;
}

bool VpnConnection::canStartBlocked(DockerContainer container)
{
    return container == DockerContainer::WireGuard || ContainerUtils::isAwgContainer(container)
            || container == DockerContainer::Xray || container == DockerContainer::SSXray
            || container == DockerContainer::Dnstt;
}

void VpnConnection::connectToVpn(const QString &serverId, DockerContainer container, const QJsonObject &vpnConfiguration)
{
    m_hasServerChange = false;
    if (isBusy()) {
        showState(Vpn::ConnectionState::Connecting);
    }
    request(Operation::Connect, [this, serverId, container, vpnConfiguration] { doConnect(serverId, container, vpnConfiguration); });
}

bool VpnConnection::isBusy() const
{
    // Above the first loop level someone waits for the service: one of the operations, or a handler of the protocol.
    return m_operation != Operation::None || m_pendingAction || QThread::currentThread()->loopLevel() > 1;
}

void VpnConnection::request(Operation operation, const std::function<void()> &action)
{
    if (isBusy()) {
        qDebug() << "VpnConnection: a request waits for the running operation";
        m_pendingOperation = operation;
        m_pendingAction = action;
        m_pendingTimer.start(0);
        return;
    }
    run(operation, action);
}

void VpnConnection::run(Operation operation, const std::function<void()> &action)
{
    m_operation = operation;
    action();
    m_operation = Operation::None;
}

// Called by the event loop, so no function of the protocol is on the stack when the operation releases it.
void VpnConnection::runPending()
{
    if (!m_pendingAction) {
        return;
    }
    if (m_operation != Operation::None || QThread::currentThread()->loopLevel() > 1) {
        m_pendingTimer.start(pendingRetryMsec);
        return;
    }
    const auto action = std::exchange(m_pendingAction, nullptr);
    run(m_pendingOperation, action);
}

void VpnConnection::showState(Vpn::ConnectionState state)
{
    if (m_connectionState != state) {
        m_connectionState = state;
        emit connectionStateChanged(state);
    }
}

void VpnConnection::onProtocolError(ErrorCode error)
{
    if (!m_pendingAction) {
        emit vpnProtocolError(error);
    }
}

void VpnConnection::doConnect(const QString &serverId, DockerContainer container, const QJsonObject &vpnConfiguration)
{
    m_refusal = ErrorCode::NoError;
    showState(Vpn::ConnectionState::Connecting);
    if (m_serviceLoss != ServiceLoss::None) {
        // The block comes first, so that a connection which fails now does not end without it.
        if (m_isServiceRunning) {
            blockAfterServiceLoss();
        }
        if (m_pendingAction) {
            return;
        }
        if (m_serviceLoss != ServiceLoss::None) {
            showServiceLoss();
            return;
        }
    }
    const bool isRefused = isAmneziaVpnConnected();
    // The question runs the event loop, so the user may have cancelled meanwhile.
    if (m_pendingAction) {
        return;
    }
    if (isRefused) {
        // A block that a lost connection left stays until the user disconnects.
        if (!m_trafficBlocked && m_vpnProtocol) {
            doDisconnect();
        }
        if (!m_pendingAction) {
            refuseConnection(ErrorCode::AmneziaVpnConnected);
        }
        return;
    }
    setBesideAmneziaVpn(false);

    if (!m_appSettingsRepository || !m_serversRepository) {
        qCritical() << "VpnConnection::connectToVpn: repositories not initialized";
        setConnectionState(Vpn::ConnectionState::Error);
        return;
    }

#ifdef AMNEZIA_DESKTOP
    // Only the user ends a block, by disconnecting (ConnectionUiController::connectAnyway). The strict kill switch keeps
    // the internet closed in any case.
    const bool isBlockForUser = m_trafficBlocked && !m_appSettingsRepository->isStrictKillSwitchEnabled();
    if (isBlockForUser && !canStartBlocked(container)) {
        refuseConnection(ErrorCode::TunnelActivationFailedTrafficBlocked);
        return;
    }
#endif

    qDebug() << QString("Trying to connect to VPN, server id is %1, container is %2, route mode is")
                        .arg(serverId)
                        .arg(ContainerUtils::containerToString(container))
             << m_appSettingsRepository->routeMode();

    setConnectionState(Vpn::ConnectionState::Connecting);

    m_vpnConfiguration = vpnConfiguration;

#ifdef AMNEZIA_DESKTOP
    if (m_vpnProtocol) {
        // A retry from the blocked state must not open the firewall first.
        const bool isBlockKept = m_trafficBlocked && m_appSettingsRepository->isKillSwitchEnabled()
                && canStartBlocked(container) && m_vpnProtocol->keepTrafficBlocked();
        if (!isBlockKept) {
            if (isBlockForUser && m_appSettingsRepository->isKillSwitchEnabled()) {
                refuseConnection(ErrorCode::TunnelActivationFailedTrafficBlocked);
                return;
            }
            setTrafficBlocked(false);
        }
        disconnect(m_vpnProtocol.data(), &VpnProtocol::protocolError, this, &VpnConnection::onProtocolError);
        // The end of the old connection must not replace the "Connecting" of the new one; only its clean-up runs.
        disconnect(m_vpnProtocol.data(), &VpnProtocol::connectionStateChanged, this, &VpnConnection::setConnectionState);
        m_vpnProtocol->stop();
        m_vpnProtocol.reset();
        onConnectionStateChanged(Vpn::ConnectionState::Disconnected);
        // The clean-up runs the event loop, so the user may have cancelled meanwhile.
        if (m_pendingAction) {
            return;
        }
    }
#endif

    const QString hostName = vpnConfiguration.value(configKey::hostName).toString();
    if (m_trafficBlocked && !hostName.isEmpty() && hostName == m_lastHostName) {
        // Names cannot be looked up while traffic is blocked, so a retry goes to the address found before.
        m_remoteAddress = m_lastHostAddress;
    } else {
        m_remoteAddress = NetworkUtilities::getIPAddress(hostName);
        if (!m_remoteAddress.isEmpty()) {
            m_lastHostName = hostName;
            m_lastHostAddress = m_remoteAddress;
        }
    }

#ifdef AMNEZIA_DESKTOP
    // The kill switch of an app that ended while connected still protects the user. This start replaces that tunnel, so
    // it begins like a retry: if it fails, the traffic stays blocked until the user disconnects.
    const bool isFirstStart = std::exchange(m_isFirstStart, false);
    const bool isTakeOver = isFirstStart && !m_trafficBlocked && isKillSwitchEnabled() && isTunnelLeft();
    if (m_trafficBlocked || (isTakeOver && canStartBlocked(container))) {
        setServerAddress(hostName, m_remoteAddress);
    }
    appendKillSwitchConfig();
#endif

    appendSplitTunnelingConfig();

#ifdef AMNEZIA_DESKTOP
    // The service itself replaces a tunnel when WireGuard starts. The other methods read the gateway and the DNS servers of
    // this computer first, and those must not be the ones of the old tunnel.
    if (isFirstStart && container != DockerContainer::WireGuard && !ContainerUtils::isAwgContainer(container)) {
        const bool isBlockNeeded = isTakeOver && !m_appSettingsRepository->isStrictKillSwitchEnabled();
        if (isBlockNeeded && !holdTraffic()) {
            // Without the block, the end of the old tunnel would open the internet.
            m_isFirstStart = true;
            refuseConnection(ErrorCode::TunnelNetworkSetupFailed);
            return;
        }
        endLeftTunnel();
        if (isBlockNeeded && !canStartBlocked(container)) {
            // From here on it is like a lost connection: the next Connect asks the user before it opens the internet.
            setTrafficBlocked(true);
            refuseConnection(ErrorCode::TunnelActivationFailedTrafficBlocked);
            return;
        }
    }
#endif

#if !defined(Q_OS_ANDROID) && !defined(Q_OS_IOS) && !defined(MACOS_NE)
    m_vpnProtocol.reset(VpnProtocol::factory(container, m_vpnConfiguration));
    if (!m_vpnProtocol) {
        setConnectionState(Vpn::ConnectionState::Error);
        return;
    }
    m_vpnProtocol->prepare();
    if (m_trafficBlocked && !m_vpnProtocol->takeTrafficBlock()) {
        if (isBlockForUser) {
            m_vpnProtocol.reset(); // it does not hold the block, so it could not end it either
            refuseConnection(ErrorCode::TunnelActivationFailedTrafficBlocked);
            return;
        }
        endTrafficBlock();
    }
    if (isTakeOver && canStartBlocked(container) && holdTraffic()) {
        m_vpnProtocol->takeTrafficBlock();
    }
#elif defined Q_OS_ANDROID
    androidVpnProtocol = createDefaultAndroidVpnProtocol();
    createAndroidConnections();

    m_vpnProtocol.reset(androidVpnProtocol);
#elif defined Q_OS_IOS || defined(MACOS_NE)
    Proto proto = ContainerUtils::defaultProtocol(container);
    IosController::Instance()->connectVpn(proto, m_vpnConfiguration);
    connect(&m_checkTimer, &QTimer::timeout, IosController::Instance(), &IosController::checkStatus);
    return;
#endif

    createProtocolConnections();

    if (m_pendingAction) {
        return;
    }
    startProtocol();
}

void VpnConnection::createProtocolConnections()
{
    connect(m_vpnProtocol.data(), &VpnProtocol::protocolError, this, &VpnConnection::onProtocolError);
    connect(m_vpnProtocol.data(), &VpnProtocol::connectionStateChanged, this, &VpnConnection::setConnectionState);
    connect(m_vpnProtocol.data(), &VpnProtocol::trafficBlockedChanged, this, &VpnConnection::setTrafficBlocked);
    connect(m_vpnProtocol.data(), &VpnProtocol::trafficRouted, this, &VpnConnection::onTrafficRouted);
    // Queued: a reconnect stops the protocol, which may be in the middle of a handler.
    connect(m_vpnProtocol.data(), &VpnProtocol::reconnectNeeded, this, &VpnConnection::onReconnectNeeded, Qt::QueuedConnection);
    connect(m_vpnProtocol.data(), SIGNAL(bytesChanged(quint64, quint64)), this, SLOT(onBytesChanged(quint64, quint64)));

#ifdef AMNEZIA_DESKTOP
    IpcClient::withInterface([this](QSharedPointer<IpcInterfaceReplica> rep) {
        connect(rep.data(), &IpcInterfaceReplica::networkChanged, this, &VpnConnection::reconnectToVpn, Qt::QueuedConnection);
        connect(rep.data(), &IpcInterfaceReplica::wakeup, this, &VpnConnection::reconnectToVpn, Qt::QueuedConnection);
#ifdef Q_OS_WIN
        // Directly, because the state of the connection counts at that moment. The replica connects again by itself.
        if (!m_isServiceWatched) {
            m_isServiceWatched = true;
            connect(rep.data(), &QRemoteObjectReplica::stateChanged, this,
                    [this](QRemoteObjectReplica::State state) { onServiceState(state == QRemoteObjectReplica::Valid); });
        }
#endif
    });
#endif
}

// The service has ended, or this app has found it again. Called in the middle of any wait for it, so the work comes later.
void VpnConnection::onServiceState(bool isRunning)
{
    m_isServiceRunning = isRunning;
    const bool isUp = m_connectionState == Vpn::ConnectionState::Connected
            || m_connectionState == Vpn::ConnectionState::Reconnecting || m_trafficBlocked;
    if (!isRunning && m_serviceLoss == ServiceLoss::Handled) {
        m_serviceLoss = ServiceLoss::Shown;
    } else if (!isRunning && m_serviceLoss == ServiceLoss::None && isUp && m_operation != Operation::Disconnect) {
        m_serviceLoss = ServiceLoss::Seen;
    }
    QTimer::singleShot(0, this, &VpnConnection::handleServiceLoss);
}

void VpnConnection::handleServiceLoss()
{
    if (m_serviceLoss == ServiceLoss::None) {
        return;
    }
    if (isBusy()) {
        QTimer::singleShot(pendingRetryMsec, this, &VpnConnection::handleServiceLoss);
        return;
    }
    if (m_serviceLoss == ServiceLoss::Seen) {
        showServiceLoss();
    }
    if (m_isServiceRunning) {
        run(Operation::StateChange, [this] {
            blockAfterServiceLoss();
            if (m_serviceLoss == ServiceLoss::None && !m_pendingAction && isKillSwitchEnabled() && !m_trafficBlocked) {
                refuseConnection(ErrorCode::ServiceStopped); // the message before this one has announced a block
            }
        });
    }
}

void VpnConnection::showServiceLoss()
{
    qWarning() << "The service has ended during a connection";
    m_serviceLoss = ServiceLoss::Shown;
    if (m_vpnProtocol) {
        m_vpnProtocol->disconnect(this); // the message is the last word on this connection
    }
    setTrafficBlocked(false);
    refuseConnection(serviceLossError());
}

// The new service knows nothing of the connection or of a block. With the kill switch on it gets the block that also
// follows a lost connection, and the user goes on from there. The programs and routes of the old tunnel can still be
// there; they end under the block.
void VpnConnection::blockAfterServiceLoss()
{
    m_serviceLoss = ServiceLoss::Handled;
    if (m_appSettingsRepository && m_appSettingsRepository->isSaveLogs()) {
        Logger::setServiceLogsEnabled(true); // the new service writes none until it is told so
    }
    const bool isBlocked = isKillSwitchEnabled() && blockTraffic();
    if (m_serviceLoss != ServiceLoss::Handled) {
        return; // the service has ended again, and its return starts this again
    }
    setTrafficBlocked(isBlocked); // the end of the old tunnel can take a while, and a block needs its notice
    if (m_vpnProtocol) {
        m_vpnProtocol->disconnect(this);
        if (isBlocked) {
            m_vpnProtocol->leaveTrafficBlock();
        }
        m_vpnProtocol->stop();
        m_vpnProtocol.reset();
    }
    endLeftTunnel();
    if (m_serviceLoss == ServiceLoss::Handled) {
        m_serviceLoss = ServiceLoss::None;
    } else {
        setTrafficBlocked(false); // it has ended with the service
    }
}

bool VpnConnection::blockTraffic()
{
#ifdef AMNEZIA_DESKTOP
    return IpcClient::withInterface([](QSharedPointer<IpcInterfaceReplica> iface) -> bool {
        auto reply = iface->blockTraffic(false);
        // Without a shorter limit: a late block that the app does not show would leave the user without a way out.
        return reply.waitForFinished() && reply.returnValue();
    });
#else
    return false;
#endif
}

ErrorCode VpnConnection::serviceLossError() const
{
    return isKillSwitchEnabled() ? ErrorCode::ServiceStoppedKillSwitchOn : ErrorCode::ServiceStopped;
}

void VpnConnection::appendKillSwitchConfig()
{
    if (!m_appSettingsRepository) {
        qCritical() << "VpnConnection::appendKillSwitchConfig: repositories not initialized";
        return;
    }

    m_vpnConfiguration.insert(configKey::killSwitchOption, QVariant(m_appSettingsRepository->isKillSwitchEnabled()).toString());
    m_vpnConfiguration.insert(configKey::allowedDnsServers, QVariant(m_appSettingsRepository->getAllowedDnsServers()).toJsonValue());
}

void VpnConnection::appendSplitTunnelingConfig()
{
    if (!m_appSettingsRepository) {
        qCritical() << "VpnConnection::appendSplitTunnelingConfig: repositories not initialized";
        return;
    }

    bool allowSiteBasedSplitTunneling = true;

    // this block is for old native configs and for old self-hosted configs
    auto protocolName = m_vpnConfiguration.value(configKey::vpnProto).toString();
    if (protocolName == ProtocolUtils::protoToString(Proto::Awg) || protocolName == ProtocolUtils::protoToString(Proto::WireGuard)) {
        allowSiteBasedSplitTunneling = false;
        auto configData = m_vpnConfiguration.value(protocolName + "_config_data").toObject();
        if (configData.value(configKey::allowedIps).isString()) {
            QJsonArray allowedIpsJsonArray = QJsonArray::fromStringList(configData.value(configKey::allowedIps).toString().split(", "));
            configData.insert(configKey::allowedIps, allowedIpsJsonArray);
            m_vpnConfiguration.insert(protocolName + "_config_data", configData);
        } else if (configData.value(configKey::allowedIps).isUndefined()) {
            auto nativeConfig = configData.value(configKey::config).toString();
            auto nativeConfigLines = nativeConfig.split("\n");
            for (auto &line : nativeConfigLines) {
                auto allowedIpsString = line.split("=", Qt::KeepEmptyParts);
                if (allowedIpsString.size() >= 2 && allowedIpsString.first().trimmed() == QStringLiteral("AllowedIPs")) {
                    QJsonArray allowedIpsJsonArray;
                    const QString allowedIps = allowedIpsString.mid(1).join(QStringLiteral("=")).trimmed();
                    for (const QString &allowedIp : allowedIps.split(",", Qt::SkipEmptyParts)) {
                        allowedIpsJsonArray.append(allowedIp.trimmed());
                    }
                    configData.insert(configKey::allowedIps, allowedIpsJsonArray);
                    m_vpnConfiguration.insert(protocolName + "_config_data", configData);
                    break;
                }
            }
        }

        if (configData.value(configKey::persistentKeepAlive).isUndefined()) {
            auto nativeConfig = configData.value(configKey::config).toString();
            auto nativeConfigLines = nativeConfig.split("\n");
            for (auto &line : nativeConfigLines) {
                auto persistentKeepaliveString = line.split("=", Qt::KeepEmptyParts);
                if (persistentKeepaliveString.size() >= 2
                        && persistentKeepaliveString.first().trimmed() == QStringLiteral("PersistentKeepalive")) {
                    configData.insert(configKey::persistentKeepAlive,
                                      persistentKeepaliveString.mid(1).join(QStringLiteral("=")).trimmed());
                    m_vpnConfiguration.insert(protocolName + "_config_data", configData);
                    break;
                }
            }
        }

        QJsonArray allowedIpsJsonArray = configData.value(configKey::allowedIps).toArray();
        if (allowedIpsJsonArray.contains("0.0.0.0/0") && allowedIpsJsonArray.contains("::/0")) {
            allowSiteBasedSplitTunneling = true;
        }
    }

    amnezia::RouteMode routeMode = amnezia::RouteMode::VpnAllSites;
    QJsonArray sitesJsonArray;
    if (m_appSettingsRepository->isSitesSplitTunnelingEnabled()) {
        routeMode = m_appSettingsRepository->routeMode();

        if (allowSiteBasedSplitTunneling) {
            QStringList sites;
            const QVariantMap &m = m_appSettingsRepository->vpnSites(routeMode);
            for (auto i = m.constBegin(); i != m.constEnd(); ++i) {
                if (NetworkUtilities::checkIpSubnetFormat(i.key())) {
                    sites.append(i.key());
                } else {
                    const QStringList siteIps = SecureAppSettingsRepository::siteIpList(i.value());
                    for (const QString &ip : siteIps) {
                        if (NetworkUtilities::checkIpSubnetFormat(ip)) {
                            sites.append(ip);
                        }
                    }
                }
            }
            sites.removeDuplicates();
            for (const auto &site : sites) {
                sitesJsonArray.append(site);
            }

            if (sitesJsonArray.isEmpty()) {
                routeMode = amnezia::RouteMode::VpnAllSites;
            } else if (routeMode == amnezia::RouteMode::VpnOnlyForwardSites) {
                // Allow traffic to Amnezia DNS
                sitesJsonArray.append(m_vpnConfiguration.value(configKey::dns1).toString());
                sitesJsonArray.append(m_vpnConfiguration.value(configKey::dns2).toString());
            }
        }
    }

    m_vpnConfiguration.insert(configKey::splitTunnelType, routeMode);
    m_vpnConfiguration.insert(configKey::splitTunnelSites, sitesJsonArray);

    amnezia::AppsRouteMode appsRouteMode = amnezia::AppsRouteMode::VpnAllApps;
    QJsonArray appsJsonArray;
    if (m_appSettingsRepository->isAppsSplitTunnelingEnabled()) {
        appsRouteMode = m_appSettingsRepository->appsRouteMode();

        auto apps = m_appSettingsRepository->vpnApps(appsRouteMode);
        for (const auto &app : apps) {
            appsJsonArray.append(app.appPath.isEmpty() ? app.packageName : app.appPath);
        }

        if (appsJsonArray.isEmpty()) {
            appsRouteMode = amnezia::AppsRouteMode::VpnAllApps;
        }
    }

    m_vpnConfiguration.insert(configKey::appSplitTunnelType, appsRouteMode);
    m_vpnConfiguration.insert(configKey::splitTunnelApps, appsJsonArray);

    qDebug() << QString("Site split tunneling is %1, route mode is %2")
                        .arg(m_appSettingsRepository->isSitesSplitTunnelingEnabled() ? "enabled" : "disabled")
                        .arg(routeMode);
    qDebug() << QString("App split tunneling is %1, route mode is %2")
                        .arg(m_appSettingsRepository->isAppsSplitTunnelingEnabled() ? "enabled" : "disabled")
                        .arg(appsRouteMode);
}

#ifdef Q_OS_ANDROID
void VpnConnection::restoreConnection()
{
    createAndroidConnections();

    m_vpnProtocol.reset(androidVpnProtocol);

    createProtocolConnections();
}

void VpnConnection::createAndroidConnections()
{
    androidVpnProtocol = createDefaultAndroidVpnProtocol();

    connect(AndroidController::instance(), &AndroidController::connectionStateChanged, androidVpnProtocol,
            &AndroidVpnProtocol::setConnectionState);
    m_androidError = ErrorCode::AndroidError;
    connect(AndroidController::instance(), &AndroidController::connectionFailed, androidVpnProtocol,
            [this, protocol = androidVpnProtocol](ErrorCode error) {
                m_androidError = error;
                protocol->setLastError(error);
            });
    connect(AndroidController::instance(), &AndroidController::statisticsUpdated, androidVpnProtocol, &AndroidVpnProtocol::setBytesChanged);
}

AndroidVpnProtocol *VpnConnection::createDefaultAndroidVpnProtocol()
{
    return new AndroidVpnProtocol(m_vpnConfiguration);
}
#endif

QString VpnConnection::bytesPerSecToText(quint64 bytes)
{
    double mbps = bytes * 8 / 1e6;
    return QString("%1 %2").arg(QString::number(mbps, 'f', 2)).arg(tr("Mbps")); // Mbit/s
}

bool VpnConnection::canReconnect() const
{
    // A lost connection that left traffic blocked is tried again, until the user disconnects. The user interface turns
    // "Error" into "Disconnected" after showing the message.
    const bool isLost = m_trafficBlocked && !m_hasServerChange
            && (m_connectionState == Vpn::ConnectionState::Error || m_connectionState == Vpn::ConnectionState::Disconnected);
    return m_connectionState == Vpn::ConnectionState::Connected || isLost || isReconnectWaiting();
}

// The tunnel is up, but its server has not answered since the reconnect.
bool VpnConnection::isReconnectWaiting() const
{
    return m_connectionState == Vpn::ConnectionState::Reconnecting && m_vpnProtocol && m_vpnProtocol->isWaitingForServer();
}

QString VpnConnection::uplink() const
{
#ifdef AMNEZIA_DESKTOP
    const auto [gateway, adapter] = NetworkUtilities::getGatewayAndIface();
    if (gateway.isEmpty() || !adapter.isValid() || (m_vpnProtocol && gateway == m_vpnProtocol->vpnGateway())) {
        return {};
    }
    // Without another network the route found may be the one through this very connection.
    const auto addresses = adapter.addressEntries();
    for (const QNetworkAddressEntry &entry : addresses) {
        if (m_vpnProtocol && entry.ip().toString() == m_vpnProtocol->vpnLocalAddress()) {
            return {};
        }
    }
    return QStringLiteral("%1 %2").arg(QString::number(adapter.index()), gateway);
#else
    return {};
#endif
}

// XRay stays on the adapter it was started with, and the DNS tunnel on the resolver, so a reconnect that began on another
// network, or before there was one, would wait for ever.
void VpnConnection::checkUplink()
{
    if (m_connectionState != Vpn::ConnectionState::Reconnecting) {
        m_uplinkTimer.stop();
        return;
    }
    // After a skipped reconnect AmneziaVPN decides when to go on (onAmneziaVpnState).
    if (isBusy() || !isReconnectWaiting() || m_hasSkippedReconnect) {
        return;
    }
    const QString current = uplink();
    const bool isSteady = current == m_lastUplink;
    m_lastUplink = current;
    if (current.isEmpty()) {
        m_startUplink.clear(); // routes are lost with the network, so its return counts as a change
    } else if (isSteady && current != m_startUplink) {
        qDebug() << "The network has changed while the reconnect waits for the server";
        reconnectToVpn();
    }
}

void VpnConnection::reconnectToVpn() {
    if (m_vpnProtocol.isNull() || m_serviceLoss != ServiceLoss::None)
        return;

    if (isBusy()) {
        // The network has changed while a handler of the protocol waits: the signal comes only once, so look again.
        if (m_operation == Operation::None && !m_pendingAction && canReconnect()) {
            QTimer::singleShot(pendingRetryMsec, this, &VpnConnection::reconnectToVpn);
        }
        return;
    }

    if (!canReconnect()) {
        qWarning() << QString("Reconnect triggered on %1 during inappropriate state: %2; ignoring slot")
                              .arg(QMetaEnum::fromType<Vpn::ConnectionState>().valueToKey(m_connectionState));
        return;
    }

    bool isBeside = false;
    // The question runs the event loop, so requests that arrive meanwhile have to wait.
    run(Operation::StateChange, [this, &isBeside] { isBeside = isAmneziaVpnConnected(); });
    if (m_pendingAction || m_vpnProtocol.isNull() || !canReconnect()) {
        return;
    }
    if (isBeside) {
        qWarning() << "Reconnect skipped: AmneziaVPN is connected";
        m_hasSkippedReconnect = true;
        onAmneziaVpnState(true);
        return;
    }
    setBesideAmneziaVpn(false);
    m_refusal = ErrorCode::NoError;

    qDebug() << "Reconnect triggered. Reconnecting to the server";

    run(Operation::Reconnect, [this] { doReconnect(); });
}

// Only for the connection that asked: after a disconnect or in another reconnect the request is out of date. The
// protocol asks again if it was just a busy moment.
void VpnConnection::onReconnectNeeded()
{
    if (!isBusy() && m_connectionState == Vpn::ConnectionState::Connected) {
        reconnectToVpn();
    }
}

void VpnConnection::startProtocol()
{
    const ErrorCode error = m_vpnProtocol->start();
    if (error == ErrorCode::NoError) {
        return;
    }
    // The page reads its message from the protocol, and some protocols only return the reason.
    if (m_vpnProtocol->lastError() != error) {
        m_vpnProtocol->setLastError(error);
    }
    if (m_connectionState != Vpn::ConnectionState::Error) {
        setConnectionState(Vpn::ConnectionState::Error);
    }
    onProtocolError(error);
}

void VpnConnection::doReconnect()
{
    m_hasFailed = false;
    const bool wasWaiting = isReconnectWaiting();
    setConnectionState(Vpn::ConnectionState::Reconnecting);
    m_vpnProtocol->stopForReconnect();
    if (wasWaiting) {
        // The protocol was not "Connected", so its stop reports nothing, but the routes are there.
        onConnectionStateChanged(Vpn::ConnectionState::Disconnected);
    }
    m_startUplink = uplink();
    m_lastUplink = m_startUplink;
    m_uplinkTimer.start();
    if (m_pendingAction || m_hasFailed) {
        return;
    }
    startProtocol();
}

bool VpnConnection::isAmneziaVpnConnected() const
{
#ifdef Q_OS_WIN
    return IpcClient::withInterface([](QSharedPointer<IpcInterfaceReplica> iface) -> bool {
        QRemoteObjectPendingReply<bool> reply = iface->isAmneziaVpnConnected();
        return reply.waitForFinished(2000) && reply.returnValue();
    });
#else
    return false;
#endif
}

// Whether the service still has a tunnel of XRay, the DNS tunnel or WireGuard. Asked before the first start only: later it could be the end of this app's own.
// No answer counts as yes, so that the start begins with the block.
bool VpnConnection::isTunnelLeft() const
{
#ifdef Q_OS_WIN
    return IpcClient::withInterface([](QSharedPointer<IpcInterfaceReplica> iface) -> bool {
        QRemoteObjectPendingReply<bool> reply = iface->isTunnelLeft();
        return !reply.waitForFinished(2000) || reply.returnValue();
    });
#else
    return false;
#endif
}

// The service does what it is asked in order, so without an answer in time the old tunnel still ends before the new one starts.
void VpnConnection::endLeftTunnel()
{
#ifdef Q_OS_WIN
    IpcClient::withInterface([](QSharedPointer<IpcInterfaceReplica> iface) {
        QRemoteObjectPendingReply<bool> reply = iface->endLeftTunnel();
        if (!reply.waitForFinished(10000) || !reply.returnValue()) {
            qWarning() << "VpnConnection::endLeftTunnel: no answer yet, or a tunnel is still there";
        }
    });
#endif
}

bool VpnConnection::holdTraffic()
{
#ifdef AMNEZIA_DESKTOP
    return XrayProtocol::holdTraffic(m_vpnConfiguration, false);
#else
    return false;
#endif
}

bool VpnConnection::isKillSwitchEnabled() const
{
    return m_appSettingsRepository && m_appSettingsRepository->isKillSwitchEnabled();
}

void VpnConnection::refuseConnection(ErrorCode reason)
{
    m_refusal = reason;
    setConnectionState(Vpn::ConnectionState::Error);
}

void VpnConnection::requestAmneziaVpnState()
{
#ifdef Q_OS_WIN
    IpcClient::withInterface([this](QSharedPointer<IpcInterfaceReplica> iface) {
        auto *watcher = new QRemoteObjectPendingCallWatcher(iface->isAmneziaVpnConnected(), this);
        connect(watcher, &QRemoteObjectPendingCallWatcher::finished, this, [this](QRemoteObjectPendingCallWatcher *call) {
            if (call->error() == QRemoteObjectPendingCall::NoError) {
                onAmneziaVpnState(call->returnValue().toBool());
            }
            call->deleteLater();
        });
    });
#endif
}

void VpnConnection::updateAmneziaVpnWatch()
{
    if (m_connectionState == Vpn::ConnectionState::Disconnected && !m_trafficBlocked) {
        setBesideAmneziaVpn(false);
    }
#ifdef Q_OS_WIN
    // Also while a start or a reconnect waits for its server.
    const bool isNeeded = m_connectionState == Vpn::ConnectionState::Connected
            || m_connectionState == Vpn::ConnectionState::Connecting
            || m_connectionState == Vpn::ConnectionState::Reconnecting || m_trafficBlocked;
    if (isNeeded != m_amneziaVpnTimer.isActive()) {
        isNeeded ? m_amneziaVpnTimer.start() : m_amneziaVpnTimer.stop();
    }
#endif
}

void VpnConnection::setBesideAmneziaVpn(bool isBeside)
{
    if (!isBeside) {
        m_hasSkippedReconnect = false;
    }
    if (m_isBesideAmneziaVpn != isBeside) {
        m_isBesideAmneziaVpn = isBeside;
        emit besideAmneziaVpnChanged(isBeside);
    }
}

void VpnConnection::onAmneziaVpnState(bool isConnected)
{
    const bool isUp = m_connectionState == Vpn::ConnectionState::Connected || isReconnectWaiting();
    const bool isStarting = m_connectionState == Vpn::ConnectionState::Connecting && !m_trafficBlocked && m_vpnProtocol
            && m_vpnProtocol->isWaitingForServer();
    // The timer asks again, so a busy moment is simply passed over.
    if (isBusy() || m_vpnProtocol.isNull() || (!isUp && !isStarting && !m_trafficBlocked)) {
        return;
    }

    if (!isConnected) {
        const bool isReconnectDue = m_hasSkippedReconnect;
        setBesideAmneziaVpn(false);
        if (isReconnectDue) {
            reconnectToVpn();
        }
        return;
    }

    // A first connection protects nothing yet while it waits for its server, so the kill switch does not matter there.
    if (isStarting || (isUp && !isKillSwitchEnabled())) {
        run(Operation::Disconnect, [this, isStarting] {
            doDisconnect();
            if (!m_pendingAction) {
                refuseConnection(isStarting ? ErrorCode::AmneziaVpnConnected : ErrorCode::DisconnectedForAmneziaVpn);
            }
        });
        return;
    }

    // Ending the connection would open the internet, which the kill switch promises not to do.
    const bool isNew = !m_isBesideAmneziaVpn;
    setBesideAmneziaVpn(true);
    if (isNew && isUp) {
        emit keptBesideAmneziaVpn();
    }
}

void VpnConnection::disconnectFromVpn()
{
    if (isBusy()) {
        showState(Vpn::ConnectionState::Disconnecting);
    }
    if (m_operation == Operation::Disconnect) {
        // The running one does it. A connection asked for in between is cancelled.
        qDebug() << "VpnConnection: a repeated disconnect joins the running one";
        m_pendingAction = nullptr;
        return;
    }
    request(Operation::Disconnect, [this] { doDisconnect(); });
}

void VpnConnection::doDisconnect()
{
    m_serviceLoss = ServiceLoss::None;
#if defined(Q_OS_IOS) || defined(MACOS_NE)
    // iOS/macOS NE use IosController directly; m_vpnProtocol is not set there.
    IosController::Instance()->disconnectVpn();
    disconnect(&m_checkTimer, &QTimer::timeout, IosController::Instance(), &IosController::checkStatus);
#endif

    if (m_vpnProtocol.isNull()) {
        setConnectionState(Vpn::ConnectionState::Disconnected);
        endTrafficBlock(); // last, as below
        return;
    }

    setConnectionState(Vpn::ConnectionState::Disconnecting);

#ifdef Q_OS_ANDROID
    auto *const connection = new QMetaObject::Connection;
    *connection = connect(AndroidController::instance(), &AndroidController::vpnStateChanged, this,
                          [this, connection](AndroidController::ConnectionState state) {
                              if (state == AndroidController::ConnectionState::DISCONNECTED) {
                                  setConnectionState(Vpn::ConnectionState::Disconnected);
                                  disconnect(*connection);
                                  delete connection;
                              }
                          });
#endif

    m_vpnProtocol->stop();

#if !defined(Q_OS_ANDROID) && !defined(AMNEZIA_DESKTOP)
    m_vpnProtocol->deleteLater();
#endif

    m_vpnProtocol = nullptr;
    setTrafficBlocked(false);

#ifdef AMNEZIA_DESKTOP
    // A protocol that was already stopped reports nothing more.
    if (m_connectionState == Vpn::ConnectionState::Disconnecting || m_pendingAction) {
        setConnectionState(Vpn::ConnectionState::Disconnected);
    }
#endif
}

// For a block that no protocol object has any more, or that the strict kill switch keeps in its own way.
void VpnConnection::endTrafficBlock()
{
#ifdef AMNEZIA_DESKTOP
    if (m_trafficBlocked) {
        IpcClient::withInterface([](QSharedPointer<IpcInterfaceReplica> iface) {
            auto reply = iface->disableKillSwitch();
            if (!reply.waitForFinished() || !reply.returnValue()) {
                qWarning() << "VpnConnection::endTrafficBlock: Failed to end the block";
            }
        });
    }
#endif
    setTrafficBlocked(false);
}

void VpnConnection::setServerAddress(const QString &hostName, const QString &address)
{
    if (hostName.isEmpty() || address.isEmpty()) {
        return;
    }
    for (auto it = m_vpnConfiguration.begin(); it != m_vpnConfiguration.end(); ++it) {
        QJsonObject protocolConfig = it.value().toObject();
        if (protocolConfig.value(configKey::hostName).toString() == hostName) {
            protocolConfig.insert(configKey::hostName, address);
            it.value() = protocolConfig;
        }
    }
    m_vpnConfiguration.insert(configKey::hostName, address);
}

void VpnConnection::setTrafficBlocked(bool blocked)
{
    if (m_trafficBlocked != blocked) {
        m_trafficBlocked = blocked;
        updateAmneziaVpnWatch();
        emit trafficBlockedChanged(blocked);
    }
}

void VpnConnection::setConnectionState(Vpn::ConnectionState state) {
    if (m_operation == Operation::None) {
        // The clean-up below waits for the service too.
        run(Operation::StateChange, [this, state] { applyConnectionState(state); });
    } else {
        applyConnectionState(state);
    }
}

// The routes of "Connected" are needed from here on: without them the sites of split tunnelling would go around the VPN
// while the reconnect waits for the server.
void VpnConnection::onTrafficRouted()
{
    const auto setRoutes = [this] {
        onConnectionStateChanged(Vpn::ConnectionState::Connected);
        m_isTrafficRouted = true;
    };
    if (m_operation == Operation::None) {
        run(Operation::StateChange, setRoutes);
    } else {
        setRoutes();
    }
}

// Names of sites could not be looked up through the tunnel before its server answered.
void VpnConnection::refreshSiteRoutes()
{
#ifdef AMNEZIA_DESKTOP
    if (m_vpnProtocol && m_appSettingsRepository && m_appSettingsRepository->isSitesSplitTunnelingEnabled()) {
        const RouteMode mode = m_appSettingsRepository->routeMode();
        addSitesRoutes(mode == RouteMode::VpnOnlyForwardSites ? m_vpnProtocol->vpnGateway() : m_vpnProtocol->routeGateway(), mode);
    }
#endif
}

void VpnConnection::applyConnectionState(Vpn::ConnectionState state)
{
    if (state == Vpn::ConnectionState::Error) {
        m_hasFailed = true;
    }

    // The stop in a reconnect is not the end of the connection.
    const bool isHidden = (state == Vpn::Disconnected && m_connectionState == Vpn::Reconnecting)
            || (m_operation == Operation::Reconnect && (state == Vpn::Disconnecting || state == Vpn::Disconnected));
    if (!isHidden) {
        ++m_stateNumber;
    }
    const quint64 number = m_stateNumber;

    const bool isRouted = std::exchange(m_isTrafficRouted, false);
    if (isRouted && state == Vpn::ConnectionState::Connected) {
        refreshSiteRoutes();
    } else {
        onConnectionStateChanged(state);
    }

    // A newer state may have arrived meanwhile. An error stays the last word: the page shows its message.
    if (isHidden || (number != m_stateNumber && state != Vpn::Error))
        return;

    if (state == Vpn::Connected)
        setTrafficBlocked(false);

    // A request that waits already shows its own state.
    if (m_pendingAction)
        return;

    m_connectionState = state;
    updateAmneziaVpnWatch();
    emit connectionStateChanged(state);
}
