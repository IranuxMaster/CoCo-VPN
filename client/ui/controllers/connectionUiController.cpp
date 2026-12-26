#include "connectionUiController.h"

#if defined(Q_OS_ANDROID) || defined(Q_OS_IOS) || defined(MACOS_NE)
    #include <QGuiApplication>
#else
    #include <QApplication>
#endif

#include "amneziaApplication.h"
#include "core/controllers/serversController.h"
#include "core/models/containerConfig.h"
#include "core/utils/containerEnum.h"

namespace
{
    // An ordinary reconnect is over by then.
    constexpr int longReconnectMs = 10000;
}

ConnectionUiController::ConnectionUiController(ConnectionController* connectionController,
                                                ServersController* serversController,
                                                QObject *parent)
    : QObject(parent),
      m_connectionController(connectionController),
      m_serversController(serversController),
      m_pressGuard(qApp)
{
    connect(m_connectionController, &ConnectionController::connectionStateChanged, this, &ConnectionUiController::onConnectionStateChanged);

    connect(m_connectionController, &ConnectionController::trafficBlockedChanged, this, [this](bool blocked) {
        m_isTrafficBlocked = blocked;
        emit trafficBlockedChanged();
        connectWhenOpen();
    });

    connect(m_connectionController, &ConnectionController::besideAmneziaVpnChanged, this, [this](bool isBeside) {
        m_isBesideAmneziaVpn = isBeside;
        emit besideAmneziaVpnChanged();
    });

    connect(m_connectionController, &ConnectionController::keptBesideAmneziaVpn, this, [this]() {
        emit keptBesideAmneziaVpn(tr("AmneziaVPN has connected too. Two VPNs do not work properly at the same time. CoCo VPN stayed connected, so that your internet is not left unprotected. Disconnect one of the two."));
    });

    m_longReconnectTimer.setSingleShot(true);
    m_longReconnectTimer.setInterval(longReconnectMs);
    connect(&m_longReconnectTimer, &QTimer::timeout, this, [this]() {
        setLongReconnectBlocked(m_connectionController->isBlockedWhileReconnecting());
    });

    // CoCo: disconnecting is so quick that the second click of a double click would connect again.
    connect(this, &ConnectionUiController::connectButtonClicked, this, [this]() {
        if (m_pressGuard.accept()) {
            QMetaObject::invokeMethod(this, &ConnectionUiController::toggleConnection, Qt::QueuedConnection);
        }
    });

    m_state = Vpn::ConnectionState::Disconnected;
}

void ConnectionUiController::openConnection()
{
    const QString serverId = m_serversController->getDefaultServerId();
    if (serverId.isEmpty()) {
        m_connectionController->setConnectionState(Vpn::ConnectionState::Disconnected);
        return;
    }

    // The tray menu comes here directly.
    if (askBeforeOpeningInternet(serverId)) {
        return;
    }

    ErrorCode errorCode = m_connectionController->openConnection(serverId);

    if (errorCode != ErrorCode::NoError) {
        notifyConnectionBlocked(errorCode);
        return;
    }
}

void ConnectionUiController::closeConnection()
{
    m_isConnectDue = false;
    m_connectionController->closeConnection();
}

// OpenVPN and IKEv2 cannot start while the kill switch blocks the internet, and only the user may open it.
bool ConnectionUiController::askBeforeOpeningInternet(const QString &serverId)
{
    if (!m_isTrafficBlocked || m_connectionController->canStartBlocked(serverId)) {
        return false;
    }
    if (m_state == Vpn::ConnectionState::Preparing) {
        m_connectionController->setConnectionState(Vpn::ConnectionState::Disconnected);
    }
    emit openInternetQuestionRequested();
    return true;
}

void ConnectionUiController::connectAnyway()
{
    if (isConnected() || isConnectionInProgress()) {
        return;
    }
    // The default server may have changed since the question.
    if (m_isTrafficBlocked && !m_connectionController->canStartBlocked(m_serversController->getDefaultServerId())) {
        closeConnection();
        m_isConnectDue = true;
    } else {
        toggleConnection();
    }
}

void ConnectionUiController::closeApplication()
{
    if (m_isTrafficBlocked || m_isLongReconnectBlocked) {
        emit closeQuestionRequested();
    } else {
        emit closeApplicationRequested();
    }
}

void ConnectionUiController::closeAnyway()
{
    emit closeApplicationRequested();
}

void ConnectionUiController::connectWhenOpen()
{
    if (m_isConnectDue && !m_isTrafficBlocked && m_state == Vpn::ConnectionState::Disconnected) {
        m_isConnectDue = false;
        QMetaObject::invokeMethod(this, &ConnectionUiController::toggleConnection, Qt::QueuedConnection);
    }
}

ErrorCode ConnectionUiController::getLastConnectionError()
{
    return m_connectionController->lastConnectionError();
}

void ConnectionUiController::onConnectionStateChanged(Vpn::ConnectionState state)
{
    m_state = state;

    m_isConnected = false;
    m_connectionStateText = tr("Connecting...");
    switch (state) {
    case Vpn::ConnectionState::Connected: {
        amnApp->networkManager()->clearConnectionCache();

        m_isConnectionInProgress = false;
        m_isConnected = true;
        m_connectionStateText = tr("Connected");
        break;
    }
    case Vpn::ConnectionState::Connecting: {
        m_isConnectionInProgress = true;
        break;
    }
    case Vpn::ConnectionState::Reconnecting: {
        m_isConnectionInProgress = true;
        m_connectionStateText = tr("Reconnecting...");
        break;
    }
    case Vpn::ConnectionState::Disconnected: {
        m_isConnectionInProgress = false;
        m_connectionStateText = tr("Connect");
        break;
    }
    case Vpn::ConnectionState::Disconnecting: {
        m_isConnectionInProgress = true;
        m_connectionStateText = tr("Disconnecting...");
        break;
    }
    case Vpn::ConnectionState::Preparing: {
        m_isConnectionInProgress = true;
        m_connectionStateText = tr("Preparing...");
        break;
    }
    case Vpn::ConnectionState::Error: {
        m_isConnectionInProgress = false;
        m_connectionStateText = tr("Connect");
        emit connectionErrorOccurred(getLastConnectionError());
        break;
    }
    case Vpn::ConnectionState::Unknown: {
        m_isConnectionInProgress = false;
        m_connectionStateText = tr("Connect");
        emit connectionErrorOccurred(getLastConnectionError());
        break;
    }
    }
    emit connectionStateChanged();
    updateLongReconnect();
    connectWhenOpen();
}

void ConnectionUiController::onTranslationsUpdated()
{
    onConnectionStateChanged(getCurrentConnectionState());
}

Vpn::ConnectionState ConnectionUiController::getCurrentConnectionState()
{
    return m_state;
}

QString ConnectionUiController::connectionStateText() const
{
    return m_connectionStateText;
}

bool ConnectionUiController::isBesideAmneziaVpn() const
{
    return m_isBesideAmneziaVpn;
}

bool ConnectionUiController::isLongReconnectBlocked() const
{
    return m_isLongReconnectBlocked;
}

void ConnectionUiController::setLongReconnectTime(int msec)
{
    m_longReconnectTimer.setInterval(msec);
}

// "Reconnecting" may be reported again, for example after a further network change. The time then goes on.
void ConnectionUiController::updateLongReconnect()
{
    if (m_state != Vpn::ConnectionState::Reconnecting) {
        m_longReconnectTimer.stop();
        setLongReconnectBlocked(false);
    } else if (!m_longReconnectTimer.isActive() && !m_isLongReconnectBlocked) {
        m_longReconnectTimer.start();
    }
}

void ConnectionUiController::setLongReconnectBlocked(bool isBlocked)
{
    if (m_isLongReconnectBlocked != isBlocked) {
        m_isLongReconnectBlocked = isBlocked;
        emit longReconnectBlockedChanged();
    }
}

bool ConnectionUiController::isTrafficBlocked() const
{
    return m_isTrafficBlocked;
}

void ConnectionUiController::toggleConnection()
{
    if (m_state == Vpn::ConnectionState::Preparing) {
        emit preparingConfig();
        return;
    }

    if (isConnectionInProgress()) {
        closeConnection();
    } else if (isConnected()) {
        closeConnection();
    } else {
        const QString serverId = m_serversController->getDefaultServerId();
        if (serverId.isEmpty()) {
            return;
        }

        if (askBeforeOpeningInternet(serverId)) {
            return;
        }

        const ErrorCode errorCode = m_connectionController->isConnectionSupported(serverId);
        if (errorCode != ErrorCode::NoError) {
            notifyConnectionBlocked(errorCode);
            return;
        }

        emit prepareConfig();
    }
}

void ConnectionUiController::notifyConnectionBlocked(ErrorCode errorCode)
{
    if (errorCode == ErrorCode::LegacyApiV1NotSupportedError || errorCode == ErrorCode::AmneziaApiDisabledError) {
        emit unsupportedConnectDrawerRequested();
        return;
    }

    if (errorCode == ErrorCode::NoInstalledContainersError) {
        emit noInstalledContainers();
        return;
    }

    emit connectionErrorOccurred(errorCode);
}

bool ConnectionUiController::isConnectionInProgress() const
{
    return m_isConnectionInProgress;
}

bool ConnectionUiController::isConnected() const
{
    return m_isConnected;
}

bool ConnectionUiController::isRevokeBlockedDuringActiveConnection(const QString &serverId, int containerIndex,
                                                                   const QString &clientId) const
{
    if (clientId.isEmpty() || (!isConnected() && !isConnectionInProgress())) {
        return false;
    }

    if (m_serversController->getDefaultServerId() != serverId) {
        return false;
    }

    if (static_cast<int>(m_serversController->getDefaultContainer(serverId)) != containerIndex) {
        return false;
    }

    const auto adminConfig = m_serversController->selfHostedAdminConfig(serverId);
    if (!adminConfig.has_value()) {
        return false;
    }

    const QString connectionClientId =
            adminConfig->containerConfig(static_cast<DockerContainer>(containerIndex)).protocolConfig.clientId();
    if (connectionClientId.isEmpty()) {
        return false;
    }

    return connectionClientId == clientId || connectionClientId.contains(clientId);
}
