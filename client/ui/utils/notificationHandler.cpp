/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include <QDebug>
#include "notificationHandler.h"

#if defined(Q_OS_IOS)
#  include "platforms/ios/iosnotificationhandler.h"
#else
#  include "systemTrayNotificationHandler.h"
#endif


// static
NotificationHandler* NotificationHandler::create(QObject* parent) {
#if defined(Q_OS_IOS)
    return new IOSNotificationHandler(parent);
#else
    return new SystemTrayNotificationHandler(parent);
#endif
}

namespace {
NotificationHandler* s_instance = nullptr;
}  // namespace

// static
NotificationHandler* NotificationHandler::instance() {
    Q_ASSERT(s_instance);
    return s_instance;
}

NotificationHandler::NotificationHandler(QObject* parent) : QObject(parent) {
    Q_ASSERT(!s_instance);
    s_instance = this;
}

NotificationHandler::~NotificationHandler() {
    Q_ASSERT(s_instance == this);
    s_instance = nullptr;
}

void NotificationHandler::setConnectionState(Vpn::ConnectionState state)
{
    if (state != Vpn::ConnectionState::Connected && state != Vpn::ConnectionState::Disconnected) {
        return;
    }

    QString title;
    QString message;

    switch (state) {
    case Vpn::ConnectionState::Connected:
        m_connected = true;

        title = tr("CoCo VPN");
        message = tr("VPN Connected");
        break;

    case Vpn::ConnectionState::Disconnected:
        // While traffic is blocked, that notification has already said more.
        if (m_trafficBlocked) {
            m_connected = false;
        } else if (m_connected) {
            m_connected = false;
            title = tr("CoCo VPN");
            message = tr("VPN Disconnected");
        }
        break;

    default:
        break;
    }

    Q_ASSERT(title.isEmpty() == message.isEmpty());

    if (!title.isEmpty()) {
        notifyInternal(VpnState, title, message, 2000);
    }
}

void NotificationHandler::setTrafficBlocked(bool blocked)
{
    if (m_trafficBlocked == blocked) {
        return;
    }
    m_trafficBlocked = blocked;
    if (blocked) {
        notifyInternal(TrafficBlocked, tr("CoCo VPN"),
                       tr("Your internet is blocked, because the VPN connection was lost or failed. Click here to connect again or disconnect."), 10000);
    }
}

void NotificationHandler::notifyBesideAmneziaVpn(const QString& message)
{
    notifyInternal(BesideAmneziaVpn, tr("CoCo VPN"), message, 10000);
}

void NotificationHandler::onConnectionError(amnezia::ErrorCode error)
{
    QString message;
    switch (error) {
    case amnezia::ErrorCode::TunnelLostNoAnswer:
        message = tr("The VPN connection was lost and the server did not answer. The VPN no longer protects your internet traffic. Connect again, or try another connection method or server.");
        break;
    case amnezia::ErrorCode::ServiceStopped:
        message = tr("CoCo VPN's background service stopped unexpectedly. The VPN is off and your internet is not protected now. Connect again.");
        break;
    case amnezia::ErrorCode::ServiceStoppedKillSwitchOn:
        message = tr("CoCo VPN's background service stopped unexpectedly and the VPN is off. Your internet is not protected until KillSwitch blocks it again. Connect again to bring the VPN back.");
        break;
    default: return;
    }
    // This says more than "VPN Disconnected", which would replace it.
    m_connected = false;
    notifyInternal(ConnectionLost, tr("CoCo VPN"), message, 10000);
}

void NotificationHandler::onTranslationsUpdated()
{
}

void NotificationHandler::unsecuredNetworkNotification(const QString& networkName) {
    qDebug() << "Unsecured network notification shown";


    QString title = tr("CoCo VPN notification");
    QString message = tr("Unsecured network detected: ") + networkName;

    notifyInternal(UnsecuredNetwork, title, message, 2000);
}

void NotificationHandler::notifyInternal(Message type, const QString& title,
                                         const QString& message,
                                         int timerMsec) {
    m_lastMessage = type;

    emit notificationShown(title, message);
    notify(type, title, message, timerMsec);
}

void NotificationHandler::messageClickHandle() {
    qDebug() << "Message clicked";

    if (m_lastMessage == VpnState) {
        qCritical() << "Random message clicked received";
        return;
    }

    emit notificationClicked(m_lastMessage);
    m_lastMessage = VpnState;
}
