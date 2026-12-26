#ifndef XRAYPROTOCOL_H
#define XRAYPROTOCOL_H

#include "QProcess"
#include <QtCore/qsharedpointer.h>
#include <QHostAddress>
#include <QList>
#include <QScopedPointer>

#include <optional>
#include <utility>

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
    // How long tun2socks may take to make the network adapter. The first time Windows installs its driver.
    void setAdapterTimeout(int limitMs);

private:
    void cleanUp();
    void allowServerAddress();
    void onRoutingReady();
    bool addCheckInbound(QJsonObject &xrayConfig);
    void checkServer(int limitMs);
    ErrorCode setupRouting();
    ErrorCode startTun2Socks();
    void readTun2SocksLog();
    bool logTun2Socks(const QString &text);
    void onTun2SocksReady();
    void onTun2SocksEnded(int exitCode, QProcess::ExitStatus exitStatus);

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
    std::optional<std::pair<int, QProcess::ExitStatus>> m_tun2socksExit;
    bool m_isTun2SocksReady = false;
    int m_adapterTimeoutMs = 60000;
    bool m_isLogReadRunning = false;
    bool m_isLogReadDue = false;
    QString m_logEnd; // of tun2socks, a line that is not complete yet
    static constexpr int maxLogLineLength = 4096;
    quint64 m_tunnelNumber = 0; // tells a late signal or retry that its tunnel has been stopped or replaced
    static constexpr int maxTun2SocksRetries = 5;
    static constexpr int tun2socksRetryDelayMs = 400;
};

#endif // XRAYPROTOCOL_H
