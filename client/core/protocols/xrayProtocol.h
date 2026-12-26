#ifndef XRAYPROTOCOL_H
#define XRAYPROTOCOL_H

#include "QProcess"
#include <QtCore/qsharedpointer.h>
#include <QHostAddress>
#include <QList>
#include <QScopedPointer>

#include "core/utils/errorCodes.h"
#include "core/utils/routeModes.h"
#include "core/utils/commonStructs.h"
#include "core/utils/ipcClient.h"
#include "serverAnswerCheck.h"
#include "vpnProtocol.h"

class XrayProtocol : public VpnProtocol
{
public:
    XrayProtocol(const QJsonObject &configuration, QObject *parent = nullptr);
    virtual ~XrayProtocol() override;

    ErrorCode start() override;
    void stop() override;
    void stopForReconnect() override;
    bool isWaitingForServer() const override;

    // For the DNS tunnel, which knows by itself whether its server answers.
    void skipServerCheck();

    void setTrafficHeld(bool isHeld) override;
    // Asks the service to block all traffic until the next tunnel is set up. False if it does not, for example because
    // the kill switch is off.
    static bool holdTraffic(const QJsonObject &configuration);

private:
    ErrorCode startXray();
    void cleanUp();
    void allowServerAddress();
    void onRoutingReady();
    bool addCheckInbound(QJsonObject &xrayConfig);
    void checkServer(int limitMs);
    ErrorCode setupRouting();
    ErrorCode startTun2Socks();

    QJsonObject m_xrayConfig;
    amnezia::RouteMode m_routeMode;
    QList<QHostAddress> m_dnsServers;
    QString m_remoteAddress;

    QString m_socksUser;
    QString m_socksPassword;
    int m_socksPort = 10808;
    ServerAnswerCheck::LocalProxy m_checkProxy;

    bool m_isServerCheckSkipped = false;
    bool m_isServerChecked = false; // whether this start has a check
    bool m_isReconnecting = false;
    bool m_isRouted = false; // the tunnel and its firewall rules are set up
    bool m_isTrafficHeld = false;
    QScopedPointer<ServerAnswerCheck> m_serverCheck;

    QSharedPointer<IpcProcessInterfaceReplica> m_tun2socksProcess;
    int m_tun2socksRetryCount = 0;
    quint64 m_tunnelNumber = 0; // tells a late signal or retry that its tunnel has been stopped or replaced
    static constexpr int maxTun2SocksRetries = 5;
    static constexpr int tun2socksRetryDelayMs = 400;
};

#endif // XRAYPROTOCOL_H
