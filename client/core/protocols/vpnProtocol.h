#ifndef VPNPROTOCOL_H
#define VPNPROTOCOL_H

#include <QObject>
#include <QString>
#include <QJsonObject>
#include <QtQml/qqml.h>

#include "core/utils/errorCodes.h"
#include "core/utils/routeModes.h"
#include "core/utils/commonStructs.h"
#include "core/utils/containerEnum.h"
#include "core/utils/containers/containerUtils.h"
#include "core/utils/protocolEnum.h"

using namespace amnezia;

class QTimer;

//todo change name
namespace Vpn
{
    Q_NAMESPACE
    enum ConnectionState {
        Unknown,
        Disconnected,
        Preparing,
        Connecting,
        Connected,
        Disconnecting,
        Reconnecting,
        Error
    };
    Q_ENUM_NS(ConnectionState)

    static void declareQmlVpnConnectionStateEnum() {
        qmlRegisterUncreatableMetaObject(
            Vpn::staticMetaObject,
            "ConnectionState",
            1, 0,
            "ConnectionState",
            "Error: only enums"
            );
    }
}

class VpnProtocol : public QObject
{
    Q_OBJECT

public:
    explicit VpnProtocol(const QJsonObject& configuration, QObject* parent = nullptr);
    virtual ~VpnProtocol() override = default;

    static QString textConnectionState(Vpn::ConnectionState connectionState);

    virtual ErrorCode prepare() { return ErrorCode::NoError; }

    virtual bool isConnected() const;
    virtual bool isDisconnected() const;
    virtual ErrorCode start() = 0;
    virtual void stop() = 0;
    // CoCo: a stop that start() follows at once, so a kill switch can stay closed in between.
    virtual void stopForReconnect() { stop(); }

    // CoCo: the service blocks all traffic until a new tunnel is set up, so the next clean-up leaves the firewall alone.
    // For a protocol inside another one, which has asked the service for the block.
    // isLost: the block follows a lost connection, and the app shows it.
    virtual void setTrafficHeld(bool isHeld, bool isLost)
    {
        Q_UNUSED(isHeld)
        Q_UNUSED(isLost)
    }

    // CoCo: the next stop() leaves the traffic block of a failed connection in place, for a retry. False if it cannot.
    virtual bool keepTrafficBlocked() { return false; }

    // CoCo: the service blocks all traffic by a request of the app itself, so stop() and the destructor leave the firewall
    // alone. A protocol whose stop() never touches it has nothing to do.
    virtual void leaveTrafficBlock() { }

    // CoCo: such a retry begins with traffic blocked, and only the tunnel or the user ends that. False if it cannot.
    virtual bool takeTrafficBlock() { return false; }

    // CoCo: everything is set up as far as it can be, and only an answer of the server is missing. A first connection
    // has a time limit for it. A reconnect waits for as long as it takes, and a further network change starts it again.
    virtual bool isWaitingForServer() const { return false; }

    Vpn::ConnectionState connectionState() const;
    ErrorCode lastError() const;
    QString textConnectionState() const;
    void setLastError(ErrorCode lastError);

    QString routeGateway() const;
    QString vpnGateway() const;
    QString vpnLocalAddress() const;
    // CoCo: the DNS servers of this connection, "dns1" and "dns2" of its configuration.
    QStringList dnsServers() const;

    static VpnProtocol* factory(amnezia::DockerContainer container, const QJsonObject &configuration);

signals:
    void bytesChanged(quint64 receivedBytes, quint64 sentBytes);
    void connectionStateChanged(Vpn::ConnectionState state);
    void timeoutTimerEvent();
    void protocolError(amnezia::ErrorCode e);
    void trafficBlockedChanged(bool blocked);
    // CoCo: a reconnect has set up the tunnel, but the server has not answered yet, so "Connected" comes later.
    void trafficRouted();
    // CoCo: the protocol runs on but cannot carry traffic again by itself, so it has to be started again.
    void reconnectNeeded();
    void tunnelAddressesUpdated(const QString& gateway, const QString& localAddress);

public slots:
    virtual void onTimeout(); // todo: remove?

    void setBytesChanged(quint64 receivedBytes, quint64 sentBytes);
    void setConnectionState(Vpn::ConnectionState state);

protected:
    void startTimeoutTimer();
    void stopTimeoutTimer();

    Vpn::ConnectionState m_connectionState;

    QString m_routeGateway;
    QString m_vpnLocalAddress;
    QString m_vpnGateway;

    QJsonObject m_rawConfig;

private:
    QTimer* m_timeoutTimer;
    ErrorCode m_lastError;
    quint64 m_receivedBytes;
    quint64 m_sentBytes;
};

#endif // VPNPROTOCOL_H
