#include <QCoreApplication>
#include <QElapsedTimer>
#include <QFileInfo>
#include <QProcess>
#include <QRandomGenerator>
#include <QRegularExpression>
#include <QScopeGuard>
#include <QTcpServer>
#include <QTcpSocket>
#include <QThread>
#include <QNetworkInterface>

#include "core/utils/networkUtilities.h"
#include "ipc.h"
#include "openVpnFixedAddress.h"
#include "serviceInput.h"
#include "openVpnProtocol.h"
#include "core/utils/utilities.h"
#include "core/protocols/protocolUtils.h"
#include "core/protocols/xrayProtocol.h"
#include "version.h"

OpenVpnProtocol::OpenVpnProtocol(const QJsonObject &configuration, QObject *parent) : VpnProtocol(configuration, parent)
{
    readOpenVpnConfiguration(configuration);
    connect(&m_managementServer, &ManagementServer::readyRead, this,
            &OpenVpnProtocol::onReadyReadDataFromManagementServer);
    connect(&m_answerLimit, &OpenVpnAnswerLimit::expired, this, &OpenVpnProtocol::onNoAnswer);
}

OpenVpnProtocol::~OpenVpnProtocol()
{
    OpenVpnProtocol::stop();
    QThread::msleep(200);
}

QString OpenVpnProtocol::defaultConfigFileName()
{
    return defaultConfigPath() + QString("/%1.ovpn").arg(APPLICATION_NAME);
}

QString OpenVpnProtocol::defaultConfigPath()
{
    QString p = QStandardPaths::writableLocation(QStandardPaths::AppDataLocation) + "/config";
    Utils::initializePath(p);

    return p;
}

void OpenVpnProtocol::cleanupResources(bool keepBlocked)
{
    releaseProcess();
    if (m_openVpnProcess || openVpnProcessIsRunning()) {
        // It needs a moment to remove its routes and to close its adapter, which the next connection may use.
        if (!sendTermSignal() || !waitForOpenVpnEnd()) {
            killOpenVpnProcess();
        }
        m_openVpnProcess.reset();
    }
    m_managementServer.stop();
    if (keepBlocked) {
        return;
    }
    m_isTrafficBlocked = false;

#if defined(Q_OS_WIN) || defined(Q_OS_LINUX) || defined(Q_OS_MACOS)
    IpcClient::withInterface([](QSharedPointer<IpcInterfaceReplica> iface) {
        QRemoteObjectPendingReply<bool> reply = iface->disableKillSwitch();
        if (!reply.waitForFinished(1000) && !reply.returnValue()) {
            qWarning() << "OpenVpnProtocol::cleanupResources(): Failed to disable killswitch";
        }
    });
#endif
}

void OpenVpnProtocol::stop()
{
    stopConnection(m_isBlockKept);
}

// The next connection can take over only the block that XRay and the DNS tunnel use, so that one replaces this one.
bool OpenVpnProtocol::keepTrafficBlocked()
{
    m_isBlockKept = m_isTrafficBlocked && XrayProtocol::holdTraffic(m_configData, false);
    return m_isBlockKept;
}

void OpenVpnProtocol::leaveTrafficBlock()
{
    m_isTrafficBlocked = true;
    m_isBlockKept = true;
}

void OpenVpnProtocol::stopForReconnect()
{
    m_answerLimit.stop();
    releaseProcess();
    if (isBlockedAfterLoss() && !m_isTrafficBlocked) {
        // The kill switch has to stay closed until the tunnel is back.
        m_isTrafficBlocked = blockAllTraffic();
    }
    stopConnection(m_isTrafficBlocked);
}

// What the old process still reports must not reach the next connection.
void OpenVpnProtocol::releaseProcess()
{
    ++m_run;
    m_isTunnelUp = false;
    m_isEnding = false;
    m_tunnelRules.stop();
    if (m_openVpnProcess) {
        disconnect(m_openVpnProcess.data(), nullptr, this, nullptr);
    }
}

void OpenVpnProtocol::stopConnection(bool keepBlocked)
{
    qDebug() << "OpenVpnProtocol::stop()";
    m_answerLimit.stop();

    const bool wasActive = m_connectionState == Vpn::ConnectionState::Preparing
            || m_connectionState == Vpn::ConnectionState::Connecting
            || m_connectionState == Vpn::ConnectionState::Connected
            || m_connectionState == Vpn::ConnectionState::Reconnecting;

    if (wasActive) {
        setConnectionState(Vpn::ConnectionState::Disconnecting);
    }

    cleanupResources(keepBlocked);

    if (wasActive || m_connectionState == Vpn::ConnectionState::Disconnecting) {
        setConnectionState(Vpn::ConnectionState::Disconnected);
    }
}

ErrorCode OpenVpnProtocol::prepare()
{
    return IpcClient::withInterface([](QSharedPointer<IpcInterfaceReplica> iface) {
        QRemoteObjectPendingReply<QStringList> listReply = iface->getTapList();
        if (!listReply.waitForFinished(1000)) {
            return ErrorCode::InternalError;
        }

        QStringList list = listReply.returnValue();
        if (list.empty()) {
            QRemoteObjectPendingReply<bool> installReply = iface->checkAndInstallDriver();
            if (!installReply.waitForFinished() || !installReply.returnValue()) {
                return ErrorCode::OpenVpnTapAdapterError;
            }
        }

        return ErrorCode::NoError;
    }, [] () {
        return ErrorCode::AmneziaServiceConnectionFailed;
    });
}

bool OpenVpnProtocol::waitForOpenVpnEnd()
{
    if (!m_openVpnProcess) {
        return true;
    }
    if (!m_openVpnProcess->isReplicaValid()) {
        // The service that has started it is gone and tells nothing more, so this looks for the program itself.
        const QString program = QFileInfo(Utils::openVpnExecPath()).fileName();
        QElapsedTimer timer;
        timer.start();
        while (Utils::processIsRunning(program)) {
            if (timer.hasExpired(3000)) {
                return false;
            }
            QThread::msleep(50);
        }
        return true;
    }
    QRemoteObjectPendingReply<bool> reply = m_openVpnProcess->waitForFinished(3000);
    return reply.waitForFinished(5000) && reply.returnValue();
}

void OpenVpnProtocol::killOpenVpnProcess()
{
    if (m_openVpnProcess) {
        m_openVpnProcess->close();
    }
}

void OpenVpnProtocol::readOpenVpnConfiguration(const QJsonObject &configuration)
{
    if (configuration.contains(ProtocolUtils::key_proto_config_data(Proto::OpenVpn))) {
        m_configData = configuration;
        QJsonObject jConfig = configuration.value(ProtocolUtils::key_proto_config_data(Proto::OpenVpn)).toObject();

        QString config = jConfig.value(configKey::config).toString();
#ifdef Q_OS_WIN
        config = OpenVpnFixedAddress::addTo(config);
        config = OpenVpnFixedAddress::askTunnelFirst(config, m_configData);
#endif
        m_configFile.open();
        m_configFile.write(config.toUtf8());
        m_configFile.close();
        m_configFileName = m_configFile.fileName();
        qDebug().noquote() << QString("Set config data") << m_configFileName;
    }
}

bool OpenVpnProtocol::openVpnProcessIsRunning() const
{
    return Utils::processIsRunning("openvpn");
}

void OpenVpnProtocol::disconnectFromManagementServer()
{
    m_managementServer.stop();
}

QString OpenVpnProtocol::configPath() const
{
    return m_configFileName;
}

void OpenVpnProtocol::sendManagementCommand(const QString &command)
{
    QIODevice *device = dynamic_cast<QIODevice *>(m_managementServer.socket().data());
    if (device) {
        QTextStream stream(device);
        stream << command << Qt::endl;
    }
}

uint OpenVpnProtocol::selectMgmtPort()
{
    for (int i = 0; i < 100; ++i) {
        quint32 port = QRandomGenerator::global()->generate();
        port = (double)(65000 - 15001) * port / UINT32_MAX + 15001;

        QTcpServer s;
        bool ok = s.listen(QHostAddress::LocalHost, port);
        if (ok)
            return port;
    }
    return m_managementPort;
}

void OpenVpnProtocol::updateRouteGateway(QString line)
{
    if (line.contains("net_route_v4_best_gw")) {
        QStringList params = line.split(" ");
        if (params.size() == 6) {
            m_routeGateway = params.at(3);
        }
    } else {
        line = line.split("ROUTE_GATEWAY", Qt::SkipEmptyParts).at(1);
        if (!line.contains("/"))
            return;
        m_routeGateway = line.split("/", Qt::SkipEmptyParts).first();
        m_routeGateway.replace(" ", "");
    }
    qDebug() << "Set VPN route gateway" << m_routeGateway;
}

ErrorCode OpenVpnProtocol::start()
{
    const ErrorCode error = startOpenVpn();
    if (error == ErrorCode::NoError || !m_isTrafficBlocked) {
        return error;
    }
    // Asked for again, because a failed step in the service can have opened the firewall.
    const int run = m_run;
    const bool isBlocked = blockAllTraffic();
    if (run != m_run) {
        return error;
    }
    m_isTrafficBlocked = isBlocked;
    emit trafficBlockedChanged(isBlocked);
    return isBlocked ? ErrorCode::TunnelActivationFailedTrafficBlocked : error;
}

ErrorCode OpenVpnProtocol::startOpenVpn()
{
    cleanupResources(m_isTrafficBlocked);

    if (!QFileInfo::exists(configPath())) {
        return ErrorCode::OpenVpnConfigMissing;
    }

#ifdef AMNEZIA_DESKTOP
    const ErrorCode res = IpcClient::withInterface([&](QSharedPointer<IpcInterfaceReplica> iface) {
        const QString hostName = m_configData.value(amnezia::configKey::hostName).toString();
        if (hostName.isEmpty()) {
            return ErrorCode::ConnectionConfigInvalid;
        }
        // Names cannot be looked up while traffic is blocked, so a retry goes to the address found before.
        const QString ip = m_isTrafficBlocked && !m_serverAddress.isEmpty() ? m_serverAddress : NetworkUtilities::getIPAddress(hostName);
        if (ip.isEmpty()) {
            return ErrorCode::ServerAddressNotFound;
        }
        m_serverAddress = ip;
        if (m_isTrafficBlocked && !writeServerAddress(hostName, ip)) {
            return ErrorCode::OpenVpnConfigMissing;
        }
        QRemoteObjectPendingReply<bool> reply = iface->addKillSwitchAllowedRange(QStringList(ip));
        if (!reply.waitForFinished(1000)) {
            return ErrorCode::AmneziaServiceConnectionFailed;
        }
        if (!reply.returnValue()) {
            return ErrorCode::TunnelNetworkSetupFailed;
        }
        return ErrorCode::NoError;
    });
    if (res != ErrorCode::NoError) {
        return res;
    }
#endif

    // Detect default gateway
#ifdef Q_OS_MAC
    QProcess p;
    p.setProcessChannelMode(QProcess::MergedChannels);

    p.start("route",
            QStringList() << "-n"
                          << "get"
                          << "default");
    p.waitForFinished();
    QString s = p.readAll();

    QRegularExpression rx(R"(gateway:\s*(\d+\.\d+\.\d+\.\d+))");
    QRegularExpressionMatch match = rx.match(s);
    if (match.hasMatch()) {
        m_routeGateway = match.captured(1);
        qDebug() << "Set VPN route gateway" << m_routeGateway;
    } else {
        qWarning() << "Unable to set VPN route gateway, output:\n" << s;
    }
#endif

#ifdef Q_OS_WIN
    // In "all except sites" mode the config uses redirect-gateway !ipv4, so OpenVPN
    // never reports net_route_v4_best_gw and m_routeGateway would stay empty
    const QString winGateway = NetworkUtilities::getGatewayAndIface().first;
    if (!winGateway.isEmpty()) {
        m_routeGateway = winGateway;
        qDebug() << "Set VPN route gateway" << m_routeGateway;
    } else {
        qWarning() << "Unable to detect physical default gateway";
    }
#endif

    uint mgmtPort = selectMgmtPort();
    qDebug() << "OpenVpnProtocol::start mgmt port selected:" << mgmtPort;

    if (!m_managementServer.start(m_managementHost, mgmtPort)) {
        return ErrorCode::OpenVpnManagementServerError;
    }

    setConnectionState(Vpn::ConnectionState::Connecting);

    if (!m_wasConnected) {
        m_answerLimit.setConfig(m_configData.value(ProtocolUtils::key_proto_config_data(Proto::OpenVpn))
                                        .toObject()
                                        .value(configKey::config)
                                        .toString());
    }

    m_hasTunnelRules = false;
    m_openVpnProcess = IpcClient::CreatePrivilegedProcess();

    if (!m_openVpnProcess) {
        return ErrorCode::AmneziaServiceConnectionFailed;
    }

    m_openVpnProcess->setProgram(PermittedProcess::OpenVPN);
#ifdef Q_OS_WIN
    const ErrorCode configError = sendConfig(mgmtPort);
    if (configError != ErrorCode::NoError) {
        return configError;
    }
#else
    QStringList arguments({
            "--config", configPath(), "--verb", "3", "--management", m_managementHost, QString::number(mgmtPort),
            "--management-client" /*, "--log", vpnLogFileNamePath */
    });
    m_openVpnProcess->setArguments(arguments);
#endif

    connect(m_openVpnProcess.data(), &IpcProcessInterfaceReplica::errorOccurred, this, [this](QProcess::ProcessError error) {
        qDebug() << "PrivilegedProcess errorOccurred" << error;
        if (error == QProcess::FailedToStart) {
            // No "finished" follows, so nothing else would end the wait.
            endLater(ErrorCode::OpenVpnExecutableMissing);
        } else if (error == QProcess::WriteError) {
            // The service has no configuration that it could use.
            endLater(ErrorCode::TunnelActivationFailed);
        }
    });

    connect(m_openVpnProcess.data(), &IpcProcessInterfaceReplica::stateChanged,
            [&](QProcess::ProcessState newState) { qDebug() << "PrivilegedProcess stateChanged" << newState; });

    connect(m_openVpnProcess.data(), &IpcProcessInterfaceReplica::finished, this,
            [this]() {
                if (isActive()) {
                    endLater(endReason()); // nobody has asked for the end, so the page has to say why
                    return;
                }
                setConnectionState(Vpn::ConnectionState::Disconnected);
            });

    m_openVpnProcess->start();

    return ErrorCode::NoError;
}

// The service checks the text and starts OpenVPN from its own copy.
ErrorCode OpenVpnProtocol::sendConfig(int managementPort)
{
    QFile file(configPath());
    if (!file.open(QIODevice::ReadOnly)) {
        return ErrorCode::OpenVpnConfigMissing;
    }
    const QString config = QString::fromUtf8(file.readAll());
    const serviceInput::Result result = serviceInput::openVpnConfig(config);
    if (!result.isAccepted()) {
        qWarning() << "The OpenVPN profile is refused because of" << result.refusedFor;
        return ErrorCode::OpenVpnConfigNotAllowed;
    }
    QRemoteObjectPendingReply<bool> reply = m_openVpnProcess->setOpenVpnConfig(config, managementPort);
    if (!reply.waitForFinished(5000)) {
        return ErrorCode::AmneziaServiceConnectionFailed;
    }
    return reply.returnValue() ? ErrorCode::NoError : ErrorCode::TunnelActivationFailed;
}

bool OpenVpnProtocol::sendTermSignal()
{
    return m_managementServer.writeCommand("signal SIGTERM");
}

void OpenVpnProtocol::sendByteCount()
{
    m_managementServer.writeCommand("bytecount 1");
}

void OpenVpnProtocol::sendInitialData()
{
    m_managementServer.writeCommand("state on");
    m_managementServer.writeCommand("log on");
}

void OpenVpnProtocol::onReadyReadDataFromManagementServer()
{
    for (;;) {
        QString line = m_managementServer.readLine().simplified();

        if (line.isEmpty()) {
            return;
        }

        if (!line.contains(">BYTECOUNT") && !line.startsWith(">PASSWORD") && !line.startsWith(">NEED-")) {
            qDebug().noquote() << line;
        }

        if (!m_wasConnected) {
            m_answerLimit.readLine(line);
        }

        if (line.contains(">INFO:OpenVPN Management Interface")) {
            sendInitialData();
        } else if (line.startsWith(">STATE")) {
            if (m_connectionState == Vpn::ConnectionState::Error) {
                // OpenVPN can report its end after the error, which must stay on the page.
                continue;
            }
            if (line.contains("CONNECTED,SUCCESS")) {
                if (!isActive() || m_isEnding) {
                    continue; // the user has disconnected meanwhile, or an error is about to be shown
                }
                // The tunnel's own address, also when the server has not pushed one: IPv4, else IPv6.
                const QString address = line.section(',', 3, 3).isEmpty() ? line.section(',', 8, 8) : line.section(',', 3, 3);
                if (!m_hasTunnelRules && !address.isEmpty()) {
                    m_vpnLocalAddress = address;
                }
                if (m_vpnGateway.isEmpty()
                    && m_configData.value(configKey::splitTunnelType).toInt() == RouteMode::VpnAllExceptSites) {
                    // The app sets the routes into the tunnel itself in this mode, and there is no gateway for them.
                    endLater(ErrorCode::TunnelNetworkSetupFailed);
                    continue;
                }
                m_isTunnelUp = true;
                setTunnelRules();
                continue;
            } else if (line.section(',', 1, 1) == "CONNECTED") {
                // "ERROR" or "ROUTE_ERROR": the tunnel is up, but some traffic may go around it.
                endLater(ErrorCode::TunnelNetworkSetupFailed);
                continue;
            } else if (line.contains("EXITING,SIGTER")) {
                // openVpnStateSigTermHandler();
                if (isActive()) {
                    continue; // it ends by itself, and "finished" follows
                }
                setConnectionState(Vpn::ConnectionState::Disconnecting);
                continue;
            } else if (line.contains("RECONNECTING")) {
                m_isTunnelUp = false;
                m_tunnelRules.stop();
                setConnectionState(Vpn::ConnectionState::Reconnecting);
                continue;
            }
        }

        if (line.contains("ROUTE_GATEWAY") || line.contains("net_route_v4_best_gw")) {
            updateRouteGateway(line);
        }

        // Not after the end: it would open what the kill switch has blocked, or the other way round.
        if (line.contains("PUSH: Received control message") && isActive()) {
            updateVpnGateway(line);
        }

        if (line.contains("FATAL")) {
            if (line.contains("tap-windows6 adapters on this system are currently in use or disabled")) {
                endLater(ErrorCode::OpenVpnAdaptersInUseError);
            } else {
                endLater(endReason());
            }
            return;
        }

        QByteArray data(line.toStdString().c_str());
        if (data.contains(">BYTECOUNT:")) {
            int beg = data.lastIndexOf(">BYTECOUNT:");
            int end = data.indexOf("\n", beg);

            beg += sizeof(">BYTECOUNT:") - 1;
            QList<QByteArray> count = data.mid(beg, end - beg + 1).split(',');

            quint64 r = static_cast<quint64>(count.at(0).trimmed().toULongLong());
            quint64 s = static_cast<quint64>(count.at(1).trimmed().toULongLong());

            setBytesChanged(r, s);
        }
    }
}

// On a slow computer the adapter can get its address a moment after OpenVPN has connected.
void OpenVpnProtocol::setTunnelRules()
{
    if (!m_isTunnelUp) {
        return;
    }
    if (m_isSettingRules) {
        // The service is still busy with those that "PUSH" asked for.
        QTimer::singleShot(100, this, &OpenVpnProtocol::setTunnelRules);
        return;
    }
    m_tunnelRules.start([this] { return m_hasTunnelRules || applyTunnelRules(); },
                        [this](bool isDone) { onTunnelRules(isDone); });
}

// OpenVPN has connected, and the firewall rules for its tunnel are set or could not be.
void OpenVpnProtocol::onTunnelRules(bool isDone)
{
    if (!isActive()) {
        return; // the user has disconnected meanwhile
    }
    if (!isDone && isKillSwitchOn()) {
        // Without them the kill switch is either open or still closed for the tunnel too.
        endLater(ErrorCode::TunnelNetworkSetupFailed);
        return;
    }
    sendByteCount();
    stopTimeoutTimer();
    m_wasConnected = true;
    m_isTrafficBlocked = false;
    setConnectionState(Vpn::ConnectionState::Connected);
}

void OpenVpnProtocol::onNoAnswer()
{
    if (!m_wasConnected) {
        endWithError(ErrorCode::TunnelNoAnswer, m_run);
    }
}

// Later, because the stop releases the process that reports the error.
void OpenVpnProtocol::endLater(ErrorCode error)
{
    m_isEnding = true;
    m_tunnelRules.stop();
    const int run = m_run;
    QTimer::singleShot(0, this, [this, error, run] { endWithError(error, run); });
}

void OpenVpnProtocol::endWithError(ErrorCode error, int run)
{
    if (run != m_run) {
        return; // that connection has ended meanwhile
    }
    m_isEnding = true;
    m_isTunnelUp = false;
    m_tunnelRules.stop();
    // The stop below releases the process, so it must not run inside one of this protocol's own waits.
    if (QThread::currentThread()->loopLevel() > 1) {
        QTimer::singleShot(20, this, [this, error, run] { endWithError(error, run); });
        return;
    }
    if (!isActive()) {
        return;
    }
    qWarning() << "OpenVpnProtocol: the connection ends with an error" << error;
    if (m_openVpnProcess) {
        // Its end is no news after the error.
        disconnect(m_openVpnProcess.data(), &IpcProcessInterfaceReplica::finished, this, nullptr);
    }
    // The user has seen "Connected" before, so with the kill switch on nothing may go out without the VPN now, until the
    // user disconnects.
    const bool isBlocked = isBlockedAfterLoss() && blockAllTraffic();
    if (run != m_run || !isActive()) {
        return; // the user has disconnected meanwhile, which also ended the block
    }
    m_isTrafficBlocked = isBlocked;
    // First, so that its notification is not replaced by "VPN Disconnected".
    emit trafficBlockedChanged(isBlocked);
    stopConnection(isBlocked);
    setLastError(isBlocked ? ErrorCode::TunnelActivationFailedTrafficBlocked : error);
}

bool OpenVpnProtocol::isUp() const
{
    return m_connectionState == Vpn::ConnectionState::Connected || m_connectionState == Vpn::ConnectionState::Reconnecting;
}

bool OpenVpnProtocol::isActive() const
{
    return m_connectionState == Vpn::ConnectionState::Connecting || isUp();
}

// When OpenVPN ends without naming a reason that the user can act on.
ErrorCode OpenVpnProtocol::endReason() const
{
    return isUp() ? ErrorCode::OpenVpnUnknownError : ErrorCode::TunnelActivationFailed;
}

bool OpenVpnProtocol::isBlockedAfterLoss() const
{
    return m_wasConnected && isKillSwitchOn();
}

bool OpenVpnProtocol::isKillSwitchOn() const
{
    return QVariant(m_configData.value(configKey::killSwitchOption).toString()).toBool();
}

bool OpenVpnProtocol::blockAllTraffic()
{
    return IpcClient::withInterface([](QSharedPointer<IpcInterfaceReplica> iface) {
        QRemoteObjectPendingReply<bool> reply = iface->disableAllTraffic();
        if (reply.waitForFinished(10000)) {
            return reply.returnValue();
        }
        // A service that is only slow still does it, and until then the rules of the connection hold.
        return iface->isReplicaValid();
    }, [] {
        return false;
    });
}

// OpenVPN cannot look up the server's name either while traffic is blocked.
bool OpenVpnProtocol::writeServerAddress(const QString &hostName, const QString &address)
{
    QFile file(configPath());
    if (!file.open(QIODevice::ReadOnly)) {
        return false;
    }
    QString config = QString::fromUtf8(file.readAll());
    file.close();
    const QRegularExpression remote("^(\\s*remote\\s+)" + QRegularExpression::escape(hostName) + "(?=\\s|$)",
                                    QRegularExpression::MultilineOption);
    config.replace(remote, "\\1" + address);
    return file.open(QIODevice::WriteOnly | QIODevice::Truncate) && file.write(config.toUtf8()) >= 0;
}

// Finds the tunnel's adapter by its address, which Windows can set later than OpenVPN reports it.
bool OpenVpnProtocol::applyTunnelRules()
{
#ifdef Q_OS_WIN
    if (m_isSettingRules) {
        return false; // the waits below run the event loop
    }
    m_isSettingRules = true;
    const auto isDone = qScopeGuard([this] { m_isSettingRules = false; });
    const int run = m_run;
    return IpcClient::withInterface([&](QSharedPointer<IpcInterfaceReplica> iface) {
        int adapterIndex = -1;
        for (const QNetworkInterface &adapter : QNetworkInterface::allInterfaces()) {
            for (const QNetworkAddressEntry &entry : adapter.addressEntries()) {
                if (m_vpnLocalAddress == entry.ip().toString()) {
                    adapterIndex = adapter.index();
                }
            }
        }
        if (adapterIndex < 0) {
            return false;
        }
        m_hasTunnelRules = false; // when the service refuses the new ones, the old ones are gone too
        if (isKillSwitchOn()) {
            QRemoteObjectPendingReply<bool> killSwitch = iface->enableKillSwitch(m_configData, adapterIndex);
            if (!killSwitch.waitForFinished(10000) || !killSwitch.returnValue()) {
                qWarning() << "OpenVpnProtocol::applyTunnelRules(): Failed to enable killswitch";
                return false;
            }
            if (run != m_run) {
                return false;
            }
        }
        m_configData.insert("vpnAdapterIndex", adapterIndex);
        m_configData.insert("vpnGateway", m_vpnGateway);
        m_configData.insert("vpnServer", m_serverAddress);
        QRemoteObjectPendingReply<bool> peerTraffic = iface->enablePeerTraffic(m_configData);
        if (!peerTraffic.waitForFinished(10000) || !peerTraffic.returnValue()) {
            qWarning() << "OpenVpnProtocol::applyTunnelRules(): Failed to enable peer traffic";
            return false;
        }
        m_hasTunnelRules = run == m_run;
        return m_hasTunnelRules;
    }, [] {
        return false;
    });
#else
    return true;
#endif
}

void OpenVpnProtocol::updateVpnGateway(const QString &line)
{
    // line looks like
    // PUSH: Received control message: 'PUSH_REPLY,route 10.8.0.1,topology net30,ping 10,ping-restart
    // 120,ifconfig 10.8.0.6 10.8.0.5,peer-id 0,cipher AES-256-GCM'
    QStringList params = line.split(",");
    for (const QString &l : params) {
        if (l.startsWith("ifconfig ")) { // not "ifconfig-ipv6"
            if (l.split(" ").size() == 3) {
                m_vpnLocalAddress = l.split(" ").at(1);
                m_vpnGateway = l.split(" ").at(2);
#ifdef Q_OS_WIN
                QThread::msleep(300);
                applyTunnelRules();
#endif
#if defined(Q_OS_LINUX) || defined(Q_OS_MACOS)
                // killSwitch toggle
                if (isKillSwitchOn()) {
                    m_configData.insert("vpnServer", m_serverAddress);
                    IpcClient::withInterface([&](QSharedPointer<IpcInterfaceReplica> iface) {
                        QRemoteObjectPendingReply<bool> reply = iface->enableKillSwitch(m_configData, 0);
                        if (!reply.waitForFinished(1000) || !reply.returnValue()) {
                            qWarning() << "OpenVpnProtocol::updateVpnGateway(): Failed to enable killswitch";
                        }
                    });
                }
#endif
                qDebug() << QString("Set vpn local address %1, gw %2").arg(m_vpnLocalAddress).arg(vpnGateway());
            }
        }
    }
}
