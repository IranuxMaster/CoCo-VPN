#ifndef WIREGUARDPROTOCOL_H
#define WIREGUARDPROTOCOL_H

#include <QObject>
#include <QProcess>
#include <QString>
#include <QTemporaryFile>
#include <QTimer>

#include "vpnProtocol.h"

#include "mozilla/controllerimpl.h"

class WireguardProtocol : public VpnProtocol
{
    Q_OBJECT

public:
    explicit WireguardProtocol(const QJsonObject& configuration, QObject* parent = nullptr);
    virtual ~WireguardProtocol() override;

    ErrorCode start() override;
    void stop() override;
    void stopForReconnect() override;
    bool keepTrafficBlocked() override;
    void leaveTrafficBlock() override { m_keepTrafficBlocked = true; }
    bool takeTrafficBlock() override { return true; } // the service does it by itself

    ErrorCode startMzImpl();
    ErrorCode stopMzImpl();

private:

    QScopedPointer<ControllerImpl> m_impl;
    // What a started connection waits for, one after the other. Each wait has a time limit.
    enum class Wait {
        None,
        Service, // the service brings the tunnel up
        Server,  // the server's first answer
        End      // the service ends the attempt and reports it
    };
    void waitFor(Wait wait);
    void stopWaiting();
    void onWaitTimeout();

    Wait m_wait = Wait::None;
    QTimer m_waitTimer;
    bool m_wasConnected = false;
    bool m_keepTrafficBlocked = false;
};

#endif // WIREGUARDPROTOCOL_H
