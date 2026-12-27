#include <QCoreApplication>
#include <QFileInfo>
#include <QProcess>
#include <QTcpSocket>
#include <QThread>

#include "wireGuardProtocol.h"
#include "core/utils/networkUtilities.h"

#include "mozilla/localsocketcontroller.h"

namespace
{
    // Creating the network adapter can take long on a slow PC. Also ends the wait when the service never got the request.
    constexpr int serviceTimeoutMsec = 90000;
    // A working server answers within a few seconds, and the tunnel asks again every five.
    constexpr int answerTimeoutMsec = 30000;
    constexpr int endTimeoutMsec = 20000;
}

WireguardProtocol::WireguardProtocol(const QJsonObject &configuration, QObject *parent)
    : VpnProtocol(configuration, parent)
{
    m_impl.reset(new LocalSocketController());
    connect(m_impl.get(), &ControllerImpl::connected, this,
            [this](const QString &pubkey, const QDateTime &connectionTimestamp) {
                stopWaiting();
                m_wasConnected = true;
                setConnectionState(Vpn::ConnectionState::Connected);
            });
    connect(m_impl.get(), &ControllerImpl::statusUpdated, this,
            [this](const QString& serverIpv4Gateway,
                   const QString& deviceIpv4Address, uint64_t txBytes,
                   uint64_t rxBytes) {
                const QString previousGateway = m_vpnGateway;
                const QString previousLocal = m_vpnLocalAddress;

                if (!serverIpv4Gateway.isEmpty()) {
                    m_vpnGateway = serverIpv4Gateway;
                }
                if (!deviceIpv4Address.isEmpty()) {
                    m_vpnLocalAddress = deviceIpv4Address;
                }

                if ((!m_vpnGateway.isEmpty() && m_vpnGateway != previousGateway) ||
                    (!m_vpnLocalAddress.isEmpty() && m_vpnLocalAddress != previousLocal)) {
                    emit tunnelAddressesUpdated(m_vpnGateway, m_vpnLocalAddress);
                }
            });

    connect(m_impl.get(), &ControllerImpl::disconnected, this,
            [this]() {
                // During a reconnect this is the end of the old tunnel, and the timer belongs to the new one.
                if (!isDisconnected()) {
                    stopWaiting();
                }
                setConnectionState(Vpn::ConnectionState::Disconnected);
            });
    connect(m_impl.get(), &ControllerImpl::activationFailed, this, [this](bool blocked, bool noAnswer) {
        stopWaiting();
        emit trafficBlockedChanged(blocked);
        if (noAnswer && m_wasConnected && !blocked) {
            // A reconnect with the kill switch off: the user may believe that the VPN still protects them.
            setLastError(ErrorCode::TunnelLostNoAnswer);
        } else if (noAnswer) {
            setLastError(blocked ? ErrorCode::TunnelNoAnswerTrafficBlocked : ErrorCode::TunnelNoAnswer);
        } else {
            setLastError(blocked ? ErrorCode::TunnelActivationFailedTrafficBlocked : ErrorCode::TunnelActivationFailed);
        }
    });

    connect(m_impl.get(), &ControllerImpl::activated, this, [this]() {
        if (m_wait == Wait::Service || m_wait == Wait::Server) {
            waitFor(Wait::Server);
        } else if (m_wait == Wait::None && m_connectionState == Vpn::ConnectionState::Error) {
            // The user has already seen an error, so this tunnel must not stay.
            m_impl->failActivation();
        }
    });

    m_waitTimer.setSingleShot(true);
    connect(&m_waitTimer, &QTimer::timeout, this, &WireguardProtocol::onWaitTimeout);
    m_impl->initialize(nullptr, nullptr);
}

WireguardProtocol::~WireguardProtocol()
{
    WireguardProtocol::stop();
    QThread::msleep(200);
}

void WireguardProtocol::waitFor(Wait wait)
{
    m_wait = wait;
    switch (wait) {
    case Wait::None: m_waitTimer.stop(); break;
    case Wait::Service: m_waitTimer.start(serviceTimeoutMsec); break;
    case Wait::Server: m_waitTimer.start(answerTimeoutMsec); break;
    case Wait::End: m_waitTimer.start(endTimeoutMsec); break;
    }
}

void WireguardProtocol::stopWaiting()
{
    waitFor(Wait::None);
}

void WireguardProtocol::onWaitTimeout()
{
    if (m_wait == Wait::End) {
        // The service does not react. It still has the request, so it ends the tunnel when it reacts again.
        stopWaiting();
        setLastError(ErrorCode::TunnelActivationFailed);
        return;
    }
    waitFor(Wait::End);
    m_impl->failActivation();
}

void WireguardProtocol::stop()
{
    stopWaiting();
    if (m_keepTrafficBlocked) {
        return;
    }
    stopMzImpl();
    return;
}

void WireguardProtocol::stopForReconnect()
{
    stopWaiting();
    m_impl->deactivate(true);
}

bool WireguardProtocol::keepTrafficBlocked()
{
    m_keepTrafficBlocked = true;
    return true;
}

ErrorCode WireguardProtocol::startMzImpl()
{
    QString protocolName = m_rawConfig.value("protocol").toString();
    QJsonObject vpnConfigData = m_rawConfig.value(protocolName + "_config_data").toObject();
    vpnConfigData[configKey::hostName] = NetworkUtilities::getIPAddress(vpnConfigData.value(configKey::hostName).toString());
    m_rawConfig.insert(protocolName + "_config_data", vpnConfigData);
    m_rawConfig[configKey::hostName] = NetworkUtilities::getIPAddress(m_rawConfig[configKey::hostName].toString());

    m_rawConfig["blockOnFailure"] = m_wasConnected;
#ifdef Q_OS_WIN
    // Only the Windows service knows how to end an unanswered activation.
    waitFor(Wait::Service);
#endif
    m_impl->activate(m_rawConfig);
    return ErrorCode::NoError;
}

ErrorCode WireguardProtocol::stopMzImpl()
{
    m_impl->deactivate();
    return ErrorCode::NoError;
}


ErrorCode WireguardProtocol::start()
{
    return startMzImpl();
}
