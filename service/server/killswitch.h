#ifndef KILLSWITCH_H
#define KILLSWITCH_H

#include <QJsonObject>
#include <QSharedPointer>
#include <QTimer>

#include "secureQSettings.h"

class KillSwitch : public QObject
{
    Q_OBJECT
public:
    static KillSwitch *instance();
    bool init();
    bool refresh(bool enabled);
    bool disableKillSwitch();
    bool disableAllTraffic();
    bool blockAfterFailure();
    bool enablePeerTraffic(const QJsonObject &configStr);
    bool enableKillSwitch(const QJsonObject &configStr, int vpnAdapterIndex);
    bool resetAllowedRange(const QStringList &ranges);
    bool addAllowedRange(const QStringList &ranges);
    // CoCo: lets dnstt-client reach its resolver, until disableKillSwitch().
    bool allowDnsTunnel(const QString &resolverIp);
    // CoCo: blocks everything except the service itself, for XRay and the DNS tunnel, until enablePeerTraffic() has added
    // the rules of the next tunnel or disableKillSwitch() opens the firewall. For a reconnect there is also a time limit. A
    // block after a lost connection has none, because the app shows it to the user.
    // False if nothing was changed: with the strict kill switch, and on other systems than Windows.
    bool blockTraffic(bool isForReconnect);
    bool isBlockedForTunnel() const { return m_isBlockedForTunnel; }
    // The WireGuard service takes such a block over.
    void handOverBlock();
    // No app is connected to the service any more, so nobody could show or end a block.
    void clientsGone();
    bool isStrictKillSwitchEnabled();

private:
    KillSwitch(QObject* parent);
    void endTunnelBlock();
    QStringList m_allowedRanges;
    bool m_isBlockedAfterFailure = false;
    QSharedPointer<SecureQSettings> m_appSettigns;
    bool m_isBlockedForTunnel = false; // the block of blockTraffic() is in place
    QTimer m_reconnectBlockTimer;

};

#endif // KILLSWITCH_H
