#include "appSplitTunnelingUiController.h"

#include <QFileInfo>

#include "core/utils/errorCodes.h"
#include "core/utils/routeModes.h"
#include "core/utils/commonStructs.h"

AppSplitTunnelingUiController::AppSplitTunnelingUiController(AppSplitTunnelingController* appSplitTunnelingController,
                                                              AppSplitTunnelingModel* appSplitTunnelingModel,
                                                              QObject *parent)
    : QObject(parent),
      m_appSplitTunnelingController(appSplitTunnelingController),
      m_appSplitTunnelingModel(appSplitTunnelingModel)
{
    m_appSplitTunnelingModel->updateModel(m_appSplitTunnelingController->getApps());
}

void AppSplitTunnelingUiController::addApp(const QString &appPath)
{
    amnezia::InstalledAppInfo appInfo { "", "", appPath };
    if (!appPath.isEmpty()) {
        QFileInfo fileInfo(appPath);
        appInfo.appName = fileInfo.fileName();
    }

    if (m_appSplitTunnelingController->addApp(appInfo)) {
        emit finished(tr("Application added: %1").arg(appInfo.appName));
    } else {
        emit errorOccurred(tr("The application has already been added"));
    }
}

void AppSplitTunnelingUiController::addApps(QVector<QPair<QString, QString>> apps)
{
    for (const auto &app : apps) {
        amnezia::InstalledAppInfo appInfo { app.first, app.second, "" };
        m_appSplitTunnelingController->addApp(appInfo);
    }
    emit finished(tr("The selected applications have been added"));
}

void AppSplitTunnelingUiController::removeApp(const int index)
{
    auto modelIndex = m_appSplitTunnelingModel->index(index);
    auto appPath = m_appSplitTunnelingModel->data(modelIndex, AppSplitTunnelingModel::Roles::AppPathRole).toString();
    m_appSplitTunnelingController->removeApp(index);

    QFileInfo fileInfo(appPath);
    emit finished(tr("Application removed: %1").arg(fileInfo.fileName()));
}

void AppSplitTunnelingUiController::toggleSplitTunneling(bool enabled)
{
    m_appSplitTunnelingController->toggleSplitTunneling(enabled);
    emit isSplitTunnelingEnabledChanged();
}

void AppSplitTunnelingUiController::setRouteMode(int routeMode)
{
    m_appSplitTunnelingController->setRouteMode(static_cast<amnezia::AppsRouteMode>(routeMode));
    emit routeModeChanged();
}

int AppSplitTunnelingUiController::getRouteMode() const
{
    return static_cast<int>(m_appSplitTunnelingController->getRouteMode());
}

bool AppSplitTunnelingUiController::isSplitTunnelingEnabled() const
{
    return m_appSplitTunnelingController->isSplitTunnelingEnabled();
}

void AppSplitTunnelingUiController::updateModel()
{
    m_appSplitTunnelingModel->updateModel(m_appSplitTunnelingController->getApps());
}

QString AppSplitTunnelingUiController::unavailableNotice() const
{
    switch (m_state) {
    case AppSplitTunnelingController::State::Available: return QString();
    case AppSplitTunnelingController::State::TakenByOtherVpn:
        return m_isConnected
                ? tr("Choosing apps does not work right now, because another VPN app on this computer (AmneziaVPN or Mullvad) is using this part of Windows. You are connected and all apps go through the VPN. To use this option, remove that app.")
                : tr("Choosing apps does not work right now, because another VPN app on this computer (AmneziaVPN or Mullvad) is using this part of Windows. When you connect, all apps go through the VPN. To use this option, remove that app.");
    case AppSplitTunnelingController::State::Unavailable: break;
    }
    return m_isConnected ? tr("Choosing apps is not available in this version. You are connected and all apps go through the VPN.")
                         : tr("Choosing apps is not available in this version. When you connect, all apps go through the VPN.");
}

void AppSplitTunnelingUiController::refreshState()
{
    m_appSplitTunnelingController->requestState(this, [this](AppSplitTunnelingController::State state) { setState(state); });
}

void AppSplitTunnelingUiController::onConnectionStateChanged(Vpn::ConnectionState state)
{
    const bool isConnected = state == Vpn::ConnectionState::Connected;
    if (m_isConnected == isConnected) {
        return;
    }
    m_isConnected = isConnected;
    emit unavailableNoticeChanged();
    if (isConnected && isSplitTunnelingEnabled() && !m_appSplitTunnelingController->getApps().isEmpty()) {
        refreshState();
    }
}

void AppSplitTunnelingUiController::setState(AppSplitTunnelingController::State state)
{
    if (m_state != state) {
        m_state = state;
        emit unavailableNoticeChanged();
    }

    if (state == AppSplitTunnelingController::State::Available) {
        m_isNoticeShown = false;
    } else if (m_isConnected && !m_isNoticeShown && isSplitTunnelingEnabled() && !m_appSplitTunnelingController->getApps().isEmpty()) {
        m_isNoticeShown = true;
        emit unavailableNoticeRaised(unavailableNotice());
    }
}
