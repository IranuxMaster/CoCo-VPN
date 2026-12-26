#ifndef SERVERANSWERCHECK_H
#define SERVERANSWERCHECK_H

#include <QElapsedTimer>
#include <QJsonObject>
#include <QList>
#include <QObject>
#include <QString>
#include <QStringList>
#include <QTcpSocket>
#include <QTimer>

#include <memory>
#include <vector>

// CoCo: finds out whether an XRay server really answers. XRay accepts connections on its local port, and even reports
// success there, before it has reached the server, so only bytes that come after that prove anything. This opens
// connections through the local port to a few targets in turn and is satisfied with the first answer from any of them: a DNS
// answer, a TLS session, or a TLS refusal or error, because those have come through the server too.
//
// What is sent: an ordinary TLS greeting (Qt's own) or an ordinary DNS question for the root name. Names are given to
// the local port as they are and never looked up from this machine.
class ServerAnswerCheck : public QObject
{
    Q_OBJECT
public:
    struct Target
    {
        enum class Greeting { Dns, Tls };

        QString host;
        quint16 port = 0;
        Greeting greeting = Greeting::Tls;

        bool operator==(const Target &other) const
        {
            return host == other.host && port == other.port && greeting == other.greeting;
        }
    };

    struct LocalProxy
    {
        quint16 port = 0;
        QString user;
        QString password;
    };

    // Each time is chosen at random between two limits, so that the attempts have no fixed beat.
    struct Range
    {
        int minMs = 0;
        int maxMs = 0;
    };

    struct Timing
    {
        Range nextStart { 200, 700 }; // between the starts of two connections
        Range retryPause { 700, 2000 }; // before a target is tried again, when its connection has ended
        Range patience { 11000, 15000 }; // how long one connection may stay without an answer
    };

    static constexpr int noLimit = 0;
    static constexpr int maxConnections = 3;
    static constexpr int maxPauseFactor = 15;

    explicit ServerAnswerCheck(const LocalProxy &proxy, const QList<Target> &targets, QObject *parent = nullptr);
    ~ServerAnswerCheck() override;

    void setTiming(const Timing &timing);

    // Ends with exactly one of the two signals, unless stop() comes first. limitMs may be noLimit: then the pauses grow
    // up to maxPauseFactor times (30 s with the usual timing), because the wait can take hours. A new start begins with
    // short ones again.
    void start(int limitMs);
    void stop();
    bool isRunning() const;

    // The site in the profile, which a REALITY server contacts for every connection anyway, and the DNS servers of the
    // connection. No other service is asked.
    static QList<Target> targetsFor(const QJsonObject &xrayConfig, const QStringList &dnsServers);

    static QByteArray dnsQuestion();

    // Makes everything that comes in under this tag go to the server of the profile, before the profile's own rules. Those
    // may send some addresses around the server, and an answer from there would prove nothing. ownInboundTag is the
    // inbound of the user's traffic. False, with the config unchanged, if the profile does not say clearly which of its
    // outbounds is the server.
    static bool routeToServer(QJsonObject &xrayConfig, const QString &inboundTag, const QString &ownInboundTag);

signals:
    void answered();
    void noAnswer();

private:
    struct TargetState
    {
        Target target;
        std::unique_ptr<QTcpSocket> socket;
        QElapsedTimer sinceChange; // since the connection started or ended
        qint64 waitMs = 0; // how long the present state may last
        int attempts = 0; // that have ended
    };

    void startNext();
    void connectTo(TargetState &state);
    void onEnded(QTcpSocket *socket);
    void release(TargetState &state);
    void rest(TargetState &state);
    void finish();
    static int pick(const Range &range);

    LocalProxy m_proxy;
    Timing m_timing;
    std::vector<TargetState> m_targets;
    std::size_t m_next = 0;
    bool m_isRunning = false;
    bool m_isLimited = true;
    QTimer m_startTimer;
    QTimer m_limitTimer;
    QTimer m_answerTimer;
};

#endif // SERVERANSWERCHECK_H
