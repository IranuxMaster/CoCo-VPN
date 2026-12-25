#ifndef OPENVPNPROTOCOL_H
#define OPENVPNPROTOCOL_H

#include <QObject>
#include <QString>
#include <QTimer>

#include "core/utils/managementServer.h"
#include "openVpnAnswerLimit.h"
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
    bool sendTermSignal();
    void readOpenVpnConfiguration(const QJsonObject &configuration);
    void disconnectFromManagementServer();
    void killOpenVpnProcess();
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

    // CoCo: the first connection ends when no server answers, and every one when OpenVPN fails.
    void onNoAnswer();
    void endWithError(ErrorCode error);
    bool blockAllTraffic();
    bool isUp() const;
    bool isBlockedAfterLoss() const;
    OpenVpnAnswerLimit m_answerLimit { OpenVpnAnswerLimit::Times() };
    bool m_wasConnected = false;
    bool m_isTrafficBlocked = false; // by the kill switch, after an error

    QSharedPointer<IpcProcessInterfaceReplica> m_openVpnProcess;
};

#endif // OPENVPNPROTOCOL_H
