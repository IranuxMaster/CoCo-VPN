#ifndef OPENVPNANSWERLIMIT_H
#define OPENVPNANSWERLIMIT_H

#include <QElapsedTimer>
#include <QObject>
#include <QString>
#include <QTimer>

// CoCo: OpenVPN itself never gives up on a server that does not answer. This ends the first connection, but only after
// every address of the config had its full time.
class OpenVpnAnswerLimit : public QObject
{
    Q_OBJECT

public:
    struct Times
    {
        int secondMsec = 1000;
        int trySeconds = 60; // how long OpenVPN waits for one handshake
        int tcpTrySeconds = 120; // and for one TCP connection, before it goes to the next address
        int waitSeconds = 300; // the most for all addresses together
        int routeSeconds = 40; // from the server's settings to the network adapter and its routes on Windows
    };

    explicit OpenVpnAnswerLimit(const Times &times, QObject *parent = nullptr);

    // Reads how many addresses the config has and how long OpenVPN gives each of them.
    void setConfig(const QString &config);

    // A line of OpenVPN's management interface. The time starts with the first one.
    void readLine(const QString &line);
    void stop();

    int waitSeconds() const;
    // Also with a server that answers, but never to the end.
    int totalSeconds() const;

signals:
    void expired();

private:
    void updateTimer();

    const Times m_times;
    QTimer m_timer;
    QElapsedTimer m_clock;
    int m_configNumber = 0;
    int m_addressCount = 1;
    int m_handshakeSeconds = 0;
    int m_connectSeconds = 0; // 0 without TCP
    int m_retrySeconds = 1; // OpenVPN's pause before the next address
    int m_signInSeconds = 0; // more time that the server asked for, such as to confirm on a phone
    QString m_state;
    qint64 m_answerDeadline = 0;
    bool m_isStopped = false;
};

#endif // OPENVPNANSWERLIMIT_H
