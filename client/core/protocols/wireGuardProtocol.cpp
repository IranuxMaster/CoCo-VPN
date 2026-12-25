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
    // A working server answers within a few seconds, and the tunnel asks again every five.
    constexpr int answerTimeoutMsec = 30000;
}

WireguardProtocol::WireguardProtocol(const QJsonObject &configuration, QObject *parent)
    : VpnProtocol(configuration, parent)
{
    m_impl.reset(new LocalSocketController());
    connect(m_impl.get(), &ControllerImpl::connected, this,
            [this](const QString &pubkey, const QDateTime &connectionTimestamp) {
                m_answerTimer.stop();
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
                    m_answerTimer.stop();
                }
                setConnectionState(Vpn::ConnectionState::Disconnected);
            });
    connect(m_impl.get(), &ControllerImpl::activationFailed, this, [this](bool blocked, bool noAnswer) {
        m_answerTimer.stop();
        emit trafficBlockedChanged(blocked);
        if (noAnswer) {
            setLastError(blocked ? ErrorCode::TunnelNoAnswerTrafficBlocked : ErrorCode::TunnelNoAnswer);
        } else {
            setLastError(blocked ? ErrorCode::TunnelActivationFailedTrafficBlocked : ErrorCode::TunnelActivationFailed);
        }
    });

    m_answerTimer.setSingleShot(true);
    m_answerTimer.setInterval(answerTimeoutMsec);
    connect(&m_answerTimer, &QTimer::timeout, this, [this]() { m_impl->failActivation(); });
    m_impl->initialize(nullptr, nullptr);
}

WireguardProtocol::~WireguardProtocol()
{
    WireguardProtocol::stop();
    QThread::msleep(200);
}

void WireguardProtocol::stop()
{
    m_answerTimer.stop();
    if (m_keepTrafficBlocked) {
        return;
    }
    stopMzImpl();
    return;
}

void WireguardProtocol::stopForReconnect()
{
    m_answerTimer.stop();
    m_impl->deactivate(true);
}

void WireguardProtocol::keepTrafficBlocked()
{
    m_keepTrafficBlocked = true;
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
    m_answerTimer.start();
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
