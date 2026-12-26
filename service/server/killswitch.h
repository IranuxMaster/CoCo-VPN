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
    bool enablePeerTraffic(const QJsonObject &configStr);
    bool enableKillSwitch(const QJsonObject &configStr, int vpnAdapterIndex);
    bool resetAllowedRange(const QStringList &ranges);
    bool addAllowedRange(const QStringList &ranges);
    // CoCo: lets dnstt-client reach its resolver, until disableKillSwitch().
    bool allowDnsTunnel(const QString &resolverIp);
    // CoCo: blocks everything except the service itself while a tunnel is replaced, until enablePeerTraffic() has added the
    // rules of the new one or disableKillSwitch() opens the firewall. It ends by itself if neither comes, for example
    // because the app has gone. False if nothing was changed: with the strict kill switch, and on other systems than Windows.
    bool blockForReconnect();
    bool isStrictKillSwitchEnabled();

private:
    KillSwitch(QObject* parent);
    void endReconnectBlock();
    QStringList m_allowedRanges;
    QSharedPointer<SecureQSettings> m_appSettigns;
    QTimer m_reconnectBlockTimer; // runs while the block of blockForReconnect() is in place

};

#endif // KILLSWITCH_H
