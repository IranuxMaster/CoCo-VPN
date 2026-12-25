#ifndef APPSPLITTUNNELINGCONTROLLER_H
#define APPSPLITTUNNELINGCONTROLLER_H

#include <QObject>
#include <QVector>

#include <functional>

#include "core/utils/routeModes.h"
#include "core/utils/commonStructs.h"
#include "core/repositories/secureAppSettingsRepository.h"

class AppSplitTunnelingController
{
public:
    // CoCo: whether apps can be kept out of the VPN on this PC (Daemon::AppSplitTunnelState)
    enum class State {
        Available = 0,
        TakenByOtherVpn = 1,
        Unavailable = 2,
    };

    explicit AppSplitTunnelingController(SecureAppSettingsRepository* appSettingsRepository);

    bool addApp(const amnezia::InstalledAppInfo &appInfo);
    void removeApp(int index);
    void clearAppsList();
    void setRouteMode(AppsRouteMode routeMode);
    void toggleSplitTunneling(bool enabled);

    AppsRouteMode getRouteMode() const;
    bool isSplitTunnelingEnabled() const;
    QVector<amnezia::InstalledAppInfo> getApps() const;

    // Asks the service without waiting. The answer comes later, unless the service is away or the context is gone.
    void requestState(QObject *context, const std::function<void(State)> &callback) const;

private:
    SecureAppSettingsRepository* m_appSettingsRepository;
    AppsRouteMode m_currentRouteMode;
    QVector<amnezia::InstalledAppInfo> m_apps;
};

#endif // APPSPLITTUNNELINGCONTROLLER_H

