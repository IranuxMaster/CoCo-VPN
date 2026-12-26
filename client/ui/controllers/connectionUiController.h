#ifndef CONNECTIONUICONTROLLER_H
#define CONNECTIONUICONTROLLER_H

#include <QObject>
#include <QTimer>

#include "core/controllers/connectionController.h"
#include "core/utils/errorCodes.h"
#include "core/utils/routeModes.h"
#include "core/utils/commonStructs.h"
#include "core/protocols/vpnProtocol.h"
#include "core/controllers/serversController.h"
#include "ui/utils/pressGuard.h"

class ConnectionUiController : public QObject
{
    Q_OBJECT

public:
    Q_PROPERTY(bool isConnected READ isConnected NOTIFY connectionStateChanged)
    Q_PROPERTY(bool isConnectionInProgress READ isConnectionInProgress NOTIFY connectionStateChanged)
    Q_PROPERTY(QString connectionStateText READ connectionStateText NOTIFY connectionStateChanged)

    Q_PROPERTY(bool isTrafficBlocked READ isTrafficBlocked NOTIFY trafficBlockedChanged)
    // CoCo: a reconnect has lasted for some seconds, and the kill switch keeps the internet blocked meanwhile.
    Q_PROPERTY(bool isLongReconnectBlocked READ isLongReconnectBlocked NOTIFY longReconnectBlockedChanged)
    Q_PROPERTY(bool isBesideAmneziaVpn READ isBesideAmneziaVpn NOTIFY besideAmneziaVpnChanged)

    explicit ConnectionUiController(ConnectionController* connectionController,
                                    ServersController* serversController,
                                    QObject *parent = nullptr);

    ~ConnectionUiController() = default;

    bool isConnected() const;
    bool isConnectionInProgress() const;
    QString connectionStateText() const;
    bool isTrafficBlocked() const;
    bool isLongReconnectBlocked() const;
    void setLongReconnectTime(int msec); // for the tests
    bool isBesideAmneziaVpn() const;

public slots:
    void toggleConnection();

    void openConnection();
    void closeConnection();
    // CoCo: the user's answer to openInternetQuestionRequested: disconnects, which opens the internet, and connects.
    void connectAnyway();
    // CoCo: the user wants to end the app, which also opens a blocked internet; then closeQuestionRequested comes first.
    void closeApplication();
    void closeAnyway(); // the user's answer

    bool isRevokeBlockedDuringActiveConnection(const QString &serverId, int containerIndex, const QString &clientId) const;

    ErrorCode getLastConnectionError();
    void onConnectionStateChanged(Vpn::ConnectionState state);

    void onTranslationsUpdated();

signals:
    void connectionStateChanged();
    void trafficBlockedChanged();
    void longReconnectBlockedChanged();
    void besideAmneziaVpnChanged();
    void keptBesideAmneziaVpn(const QString &message);

    void connectionErrorOccurred(ErrorCode errorCode);

    void connectButtonClicked();
    void preparingConfig();
    void prepareConfig();
    void unsupportedConnectDrawerRequested();
    void openInternetQuestionRequested();
    void closeQuestionRequested();
    void closeApplicationRequested();
    void noInstalledContainers();

private:
    Vpn::ConnectionState getCurrentConnectionState();
    void notifyConnectionBlocked(ErrorCode errorCode);
    bool askBeforeOpeningInternet(const QString &serverId);
    void connectWhenOpen();
    void updateLongReconnect();
    void setLongReconnectBlocked(bool isBlocked);

    ConnectionController* m_connectionController;
    ServersController* m_serversController;
    PressGuard m_pressGuard;

    bool m_isConnected = false;
    bool m_isConnectionInProgress = false;
    bool m_isTrafficBlocked = false;
    bool m_isConnectDue = false; // connectAnyway() waits for the end of the block
    bool m_isLongReconnectBlocked = false;
    QTimer m_longReconnectTimer;
    bool m_isBesideAmneziaVpn = false;
    QString m_connectionStateText = tr("Connect");

    Vpn::ConnectionState m_state;
};

#endif
