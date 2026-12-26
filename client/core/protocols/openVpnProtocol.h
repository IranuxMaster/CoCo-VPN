#ifndef OPENVPNPROTOCOL_H
#define OPENVPNPROTOCOL_H

#include <QObject>
#include <QString>
#include <QTimer>

#include "core/utils/managementServer.h"
#include "openVpnAnswerLimit.h"
#include "retryFor.h"
#include "vpnProtocol.h"

#include "core/utils/ipcClient.h"

class OpenVpnProtocol : public VpnProtocol
{
    Q_OBJECT

public:
    explicit OpenVpnProtocol(const QJsonObject& configuration, QObject* parent = nullptr);
    virtual ~OpenVpnProtocol() override;

    ErrorCode start() override;
    void stop() override;
    // CoCo: a retry from the blocked state must not open the firewall first.
    void stopForReconnect() override;
    bool keepTrafficBlocked() override;
    void leaveTrafficBlock() override;

    ErrorCode prepare() override;
    static QString defaultConfigFileName();
    static QString defaultConfigPath();

protected slots:
    void onReadyReadDataFromManagementServer();

private:
    void cleanupResources(bool keepBlocked);
    void stopConnection(bool keepBlocked);
    QString configPath() const;
    bool openVpnProcessIsRunning() const;
    ErrorCode sendConfig(int managementPort);
    bool sendTermSignal();
    void readOpenVpnConfiguration(const QJsonObject &configuration);
    void disconnectFromManagementServer();
    void killOpenVpnProcess();
    bool waitForOpenVpnEnd();
    void sendByteCount();
    void sendInitialData();
    void sendManagementCommand(const QString& command);

    const QString m_managementHost = "127.0.0.1";
    const unsigned int m_managementPort = 57775;

    ManagementServer m_managementServer;
    QString m_configFileName;
    QJsonObject m_configData;
    QTemporaryFile m_configFile;

    uint selectMgmtPort();

private:
    void updateRouteGateway(QString line);
    void updateVpnGateway(const QString &line);
    bool applyTunnelRules();
    bool isKillSwitchOn() const;

    // CoCo: the first connection ends when no server answers, and every one when OpenVPN fails.
    void onNoAnswer();
    void setTunnelRules();
    void onTunnelRules(bool isDone);
    ErrorCode startOpenVpn();
    void releaseProcess();
    void endLater(ErrorCode error);
    void endWithError(ErrorCode error, int run);
    ErrorCode endReason() const;
    bool blockAllTraffic();
    bool writeServerAddress(const QString &hostName, const QString &address);
    bool isUp() const;
    bool isActive() const;
    bool isBlockedAfterLoss() const;
    OpenVpnAnswerLimit m_answerLimit { OpenVpnAnswerLimit::Times() };
    RetryFor m_tunnelRules { 3000, 200 };
    bool m_wasConnected = false;
    bool m_isTrafficBlocked = false; // by the kill switch, after a loss
    bool m_isBlockKept = false; // for a retry with another protocol
    bool m_hasTunnelRules = false; // for this run
    bool m_isSettingRules = false;
    bool m_isTunnelUp = false; // as OpenVPN reports it
    bool m_isEnding = false; // with an error
    int m_run = 0; // changes with every start and stop
    QString m_serverAddress;

    QSharedPointer<IpcProcessInterfaceReplica> m_openVpnProcess;
};

#endif // OPENVPNPROTOCOL_H
