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

private:
    void cleanUp();
    void allowServerAddress();
    void onRoutingReady();
    bool addCheckInbound(QJsonObject &xrayConfig);
    void checkServer(int limitMs);
    ErrorCode setupRouting();
    ErrorCode startTun2Socks();
    void readTun2SocksLog();
    void handleTun2SocksLog(const QString &text);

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
    QScopedPointer<ServerAnswerCheck> m_serverCheck;

    QSharedPointer<IpcProcessInterfaceReplica> m_tun2socksProcess;
    int m_tun2socksRetryCount = 0;
    bool m_isLogReadRunning = false;
    bool m_isLogReadDue = false;
    quint64 m_tunnelNumber = 0; // tells a late signal or retry that its tunnel has been stopped or replaced
    static constexpr int maxTun2SocksRetries = 5;
    static constexpr int tun2socksRetryDelayMs = 400;
};

#endif // XRAYPROTOCOL_H
