#ifndef DNSTTPROTOCOL_H
#define DNSTTPROTOCOL_H

#include <QElapsedTimer>
#include <QPointer>
#include <QProcess>
#include <QScopedPointer>
#include <QTcpSocket>
#include <QTimer>

#include "core/utils/dnstt/dnsttUtils.h"
#include "vpnProtocol.h"

// CoCo DNS tunnel on desktop (docs/plans/D1-dns-tunnel.md). It wraps the XRay client instead of changing it:
//   1. picks a DNS resolver and routes its address around the tunnel (so dnstt's own queries never enter the TUN),
//   2. starts dnstt-client (unprivileged) listening on a free 127.0.0.1 port,
//   3. waits until dnstt-client reports that the tunnel's server has answered (its handshake proves the server's key),
//   4. starts an XrayProtocol whose VLESS outbound points at that port and whose "server" is the resolver, so the
//      kill switch and split tunnelling exempt the resolver,
//   5. relays the XRay protocol's state and errors.
// A reconnect does step 4 before step 3, so that no traffic goes around the VPN while it waits for the server.
class DnsttProtocol : public VpnProtocol
{
    Q_OBJECT
public:
    explicit DnsttProtocol(const QJsonObject &configuration, QObject *parent = nullptr);
    ~DnsttProtocol() override;

    ErrorCode start() override;
    void stop() override;
    void stopForReconnect() override;
    bool keepTrafficBlocked() override;
    void leaveTrafficBlock() override;
    bool takeTrafficBlock() override;
    bool isWaitingForServer() const override;

protected:
    // Separate from start() for the tests, which have neither dnstt-client nor the service.
    virtual VpnProtocol *createInnerProtocol(const QJsonObject &configuration);
    ErrorCode startInnerProtocol(const QJsonObject &configuration);
    ErrorCode waitForServer(const QJsonObject &innerConfiguration);
    void onDnsttClientOutput(const QByteArray &output);
    void setServerTimeout(int limitMs);
    void onDnsttClientExited(int exitCode);

private:
    ErrorCode startTunnel();
    void end();
    bool isProtecting() const;
    ErrorCode endAfterFailure(ErrorCode error);
    void fail(ErrorCode error);
    void onInnerTrafficBlocked(bool isBlocked);
    void handleClientFailure();
    void handleServerAnswer();
    void lookForLostSession(const QByteArray &output);
    void handleServerTimeout();
    static bool isHandlerWaiting();
    ErrorCode startDnsttClient(const amnezia::dnstt::Resolver &resolver, int localPort);
    void stopDnsttClient();
    bool addResolverRoute(const QString &ip);
    void removeResolverRoute();
    void allowResolver(const QString &ip);
    void onInnerStateChanged(Vpn::ConnectionState state);

    static QStringList systemDnsServers();
    static int freeLocalPort();

    const QJsonObject m_configuration; // as given; start() may change the DNS servers in m_rawConfig
    QJsonObject m_clientConfig; // XRay client config with the "dnstt" block
    QString m_domain;
    QString m_publicKey;
    QList<amnezia::dnstt::Resolver> m_configResolvers;
    QList<amnezia::dnstt::Resolver> m_resolvers; // with those of the present network

    QScopedPointer<QProcess> m_dnsttProcess;
    QScopedPointer<VpnProtocol> m_xray;
    QString m_routedResolverIp;
    bool m_isFirewallChanged = false; // the resolver is allowed, or the traffic is held
    bool m_isTrafficHeld = false; // the service blocks all traffic, see XrayProtocol::holdTraffic()
    bool m_isLost = false; // the connection was lost, and the app shows the block
    bool m_isBlockKept = false; // for a retry with another protocol object
    bool m_stopping = false;
    bool m_isStartingInner = false;
    bool m_hasClientFailed = false;
    QTimer m_clientFailureTimer;

    bool m_isReconnecting = false;
    bool m_isInnerConnected = false;
    bool m_hasServerAnswered = false;
    bool m_isWaitingForServer = false; // the first connection, before the inner protocol starts
    int m_serverTimeoutMs;
    QJsonObject m_innerConfiguration;
    QByteArray m_clientOutputEnd;
    QScopedPointer<QTcpSocket> m_probe; // the connection dnstt-client opens a stream for
    QTimer m_serverAnswerTimer;
    QElapsedTimer m_reconnectAsked;
    QTimer m_serverTimeoutTimer;
};

#endif // DNSTTPROTOCOL_H
