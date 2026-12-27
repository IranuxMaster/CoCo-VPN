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
    // For a test: the numbers of the network adapter and of the tunnel's own, -1 for one that is missing.
    void setAdapters(int inetAdapterIndex, int vpnAdapterIndex) { m_testedAdapters = { inetAdapterIndex, vpnAdapterIndex }; }

    void setTrafficHeld(bool isHeld, bool isLost) override;
    bool keepTrafficBlocked() override;
    void leaveTrafficBlock() override;
    bool takeTrafficBlock() override;
    // Asks the service to block all traffic until the next tunnel is set up: in a reconnect, or after a lost connection.
    // False if it does not, for example because the kill switch is off.
    static bool holdTraffic(const QJsonObject &configuration, bool isForReconnect);
    static ErrorCode errorWhileBlocked(ErrorCode error);

private:
    ErrorCode startXray();
    void cleanUp();
    void ignoreLateSignals();
    bool isProtecting() const;
    ErrorCode endAfterFailure(ErrorCode error);
    void fail(ErrorCode error);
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
    bool m_isRouted = false; // the tunnel and its firewall rules are set up
    bool m_isTrafficHeld = false; // the service blocks all traffic, see holdTraffic()
    bool m_isLost = false; // the connection was lost, and the app shows the block
    bool m_isStarted = false;
    bool m_isBlockKept = false; // for a retry with another protocol object
    QScopedPointer<ServerAnswerCheck> m_serverCheck;

    QSharedPointer<IpcProcessInterfaceReplica> m_tun2socksProcess;
    int m_tun2socksRetryCount = 0;
    std::optional<std::pair<int, QProcess::ExitStatus>> m_tun2socksExit;
    bool m_isTun2SocksReady = false;
    std::optional<std::pair<int, int>> m_testedAdapters;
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
