#ifndef VPNCONNECTION_H
#define VPNCONNECTION_H

#include <QObject>
#include <QMetaObject>
#include <QString>
#include <QScopedPointer>
#include <QRemoteObjectNode>
#include <QTimer>

#include <atomic>
#include <functional>

#include "core/protocols/vpnProtocol.h"
#include "core/utils/errorCodes.h"
#include "core/utils/routeModes.h"
#include "core/utils/commonStructs.h"
#include "core/repositories/secureServersRepository.h"
#include "core/repositories/secureAppSettingsRepository.h"

#ifdef AMNEZIA_DESKTOP
#include "core/utils/ipcClient.h"
#endif

#ifdef Q_OS_ANDROID
#include "core/protocols/androidVpnProtocol.h"
#endif

using namespace amnezia;

class VpnConnection : public QObject
{
    Q_OBJECT

public:
    explicit VpnConnection(SecureServersRepository* serversRepository, SecureAppSettingsRepository* appSettingsRepository, QObject* parent = nullptr);
    ~VpnConnection() override;

    static QString bytesPerSecToText(quint64 bytes);

    ErrorCode lastError() const;
    Vpn::ConnectionState connectionState() const;

    QSharedPointer<VpnProtocol> vpnProtocol() const;

    const QString &remoteAddress() const;

    // CoCo: whether this method can connect while the kill switch blocks the internet.
    static bool canStartBlocked(DockerContainer container);
    void addSitesRoutes(const QString &gw, amnezia::RouteMode mode);

#ifdef Q_OS_ANDROID
    void restoreConnection();
#endif

public slots:
    void setRepositories(SecureServersRepository* serversRepository, SecureAppSettingsRepository* appSettingsRepository);
    void connectToVpn(const QString &serverId, DockerContainer container, const QJsonObject &vpnConfiguration);
    void reconnectToVpn();
    void disconnectFromVpn();

    void onKillSwitchModeChanged(bool enabled);
    void disconnectSlots();

    void setConnectionState(Vpn::ConnectionState state);

signals:
    void bytesChanged(quint64 receivedBytes, quint64 sentBytes);
    void connectionStateChanged(Vpn::ConnectionState state);
    void vpnProtocolError(amnezia::ErrorCode error);
    void trafficBlockedChanged(bool blocked);
    // CoCo: AmneziaVPN is connected too, while this connection is up or its traffic is blocked.
    void besideAmneziaVpnChanged(bool isBeside);
    // CoCo: the same, once, when it happens to a connection that is kept because of the kill switch.
    void keptBesideAmneziaVpn();

    void serviceIsNotReady();

protected slots:
    void onBytesChanged(quint64 receivedBytes, quint64 sentBytes);
    virtual void onConnectionStateChanged(Vpn::ConnectionState state);

protected:
    QSharedPointer<VpnProtocol> m_vpnProtocol;
    void createProtocolConnections();
    void setTrafficBlocked(bool blocked);
    void onTrafficRouted();
    void onReconnectNeeded();
    void onServerChange();
    // CoCo: AmneziaVPN shares network adapters with this app, so only one of the two may be connected.
    virtual bool isAmneziaVpnConnected() const;
    virtual bool isKillSwitchEnabled() const;
    virtual bool isTunnelLeft() const;
    virtual void endLeftTunnel();
    virtual bool holdTraffic();
    bool m_isFirstStart = true; // since the app was started
    void onAmneziaVpnState(bool isConnected);
    // CoCo: the network adapter and gateway this computer uses without the VPN, empty when there is none.
    virtual QString uplink() const;
    void checkUplink();
    // CoCo: the background service has ended or is there again.
    void onServiceState(bool isRunning);
    virtual bool blockTraffic();

private:
    SecureServersRepository* m_serversRepository;
    SecureAppSettingsRepository* m_appSettingsRepository;

    QJsonObject m_vpnConfiguration;
    QJsonObject m_routeMode;
    QString m_remoteAddress;

    // Only for iOS for now, check counters
    QTimer m_checkTimer;

    QTimer m_pendingTimer;

#ifdef Q_OS_ANDROID
   AndroidVpnProtocol* androidVpnProtocol = nullptr;
   // Written on this object's thread, read by the UI
   std::atomic<ErrorCode> m_androidError { ErrorCode::AndroidError };

   AndroidVpnProtocol* createDefaultAndroidVpnProtocol();
   void createAndroidConnections();
#endif

   Vpn::ConnectionState m_connectionState;

   // Every operation waits for the service, which runs the event loop, so the next request can arrive in the middle of
   // it. One operation runs at a time and one request waits for its turn; the last request wins.
   enum class Operation { None, Connect, Disconnect, Reconnect, StateChange };
   Operation m_operation = Operation::None;
   Operation m_pendingOperation = Operation::None;
   std::function<void()> m_pendingAction;
   quint64 m_stateNumber = 0;
   bool m_hasFailed = false; // an error was reported since the reconnect began
   // The user changed the servers since the last connect, so a lost connection is not restored by itself.
   bool m_hasServerChange = false;
   bool isBusy() const;
   bool canReconnect() const;
   bool isReconnectWaiting() const;
   void request(Operation operation, const std::function<void()> &action);
   void run(Operation operation, const std::function<void()> &action);
   void runPending();

   void doConnect(const QString &serverId, DockerContainer container, const QJsonObject &vpnConfiguration);
   void doDisconnect();
   void doReconnect();
   void startProtocol();
   void refreshSiteRoutes();
   bool m_isTrafficRouted = false; // onTrafficRouted() has done the work of "Connected" already

   // While a reconnect waits for its server, the network may change without a signal, or have changed during the start.
   QTimer m_uplinkTimer;
   QString m_startUplink; // the one the protocol was started with
   QString m_lastUplink; // the one seen last

   void applyConnectionState(Vpn::ConnectionState state);
   void showState(Vpn::ConnectionState state);
   void onProtocolError(amnezia::ErrorCode error);

   bool m_trafficBlocked = false;

   ErrorCode m_refusal = ErrorCode::NoError; // why no connection was tried; the protocol does not know it
   void refuseConnection(ErrorCode reason);

   // The service can end during a connection, and the protocols do not all notice it. "Shown": the user has the message,
   // and the block is due when the service runs again. "Handled": that is being done.
   enum class ServiceLoss { None, Seen, Shown, Handled };
   ServiceLoss m_serviceLoss = ServiceLoss::None;
   bool m_isServiceWatched = false;
   bool m_isServiceRunning = true;
   void handleServiceLoss();
   void showServiceLoss();
   void blockAfterServiceLoss();
   ErrorCode serviceLossError() const;

   // Asks again and again whether AmneziaVPN has connected meanwhile: Windows does not report it.
   QTimer m_amneziaVpnTimer;
   bool m_isBesideAmneziaVpn = false;
   bool m_hasSkippedReconnect = false;
   void requestAmneziaVpnState();
   void updateAmneziaVpnWatch();
   void setBesideAmneziaVpn(bool isBeside);

   QString m_lastHostName;
   QString m_lastHostAddress;
   void endTrafficBlock();
   void setServerAddress(const QString &hostName, const QString &address);

   void appendSplitTunnelingConfig();
   void appendKillSwitchConfig();
};

#endif // VPNCONNECTION_H
