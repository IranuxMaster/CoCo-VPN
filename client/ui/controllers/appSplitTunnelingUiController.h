#ifndef APPSPLITTUNNELINGUICONTROLLER_H
#define APPSPLITTUNNELINGUICONTROLLER_H

#include <QObject>
#include <QVector>

#include "core/controllers/appSplitTunnelingController.h"
#include "core/protocols/vpnProtocol.h"
#include "core/utils/errorCodes.h"
#include "core/utils/routeModes.h"
#include "core/utils/commonStructs.h"
#include "ui/models/appSplitTunnelingModel.h"

class AppSplitTunnelingUiController : public QObject
{
    Q_OBJECT

    Q_PROPERTY(int routeMode READ getRouteMode WRITE setRouteMode NOTIFY routeModeChanged)
    // CoCo: why choosing apps does not work now; empty when it works
    Q_PROPERTY(QString unavailableNotice READ unavailableNotice NOTIFY unavailableNoticeChanged)
    Q_PROPERTY(bool isSplitTunnelingEnabled READ isSplitTunnelingEnabled NOTIFY isSplitTunnelingEnabledChanged)

public:
    explicit AppSplitTunnelingUiController(AppSplitTunnelingController* appSplitTunnelingController,
                                          AppSplitTunnelingModel* appSplitTunnelingModel,
                                          QObject *parent = nullptr);

public slots:
    void addApp(const QString &appPath);
    void addApps(QVector<QPair<QString, QString>> apps);
    void removeApp(const int index);
    void toggleSplitTunneling(bool enabled);
    void setRouteMode(int routeMode);

    int getRouteMode() const;
    bool isSplitTunnelingEnabled() const;

    void updateModel();

    QString unavailableNotice() const;
    void refreshState();
    void onConnectionStateChanged(Vpn::ConnectionState state);

signals:
    void routeModeChanged();
    void isSplitTunnelingEnabledChanged();
    void errorOccurred(const QString &errorMessage);
    void finished(const QString &message);
    void unavailableNoticeChanged();
    void unavailableNoticeRaised(const QString &notice);

private:
    AppSplitTunnelingController* m_appSplitTunnelingController;
    AppSplitTunnelingModel* m_appSplitTunnelingModel;

    void setState(AppSplitTunnelingController::State state);

    AppSplitTunnelingController::State m_state = AppSplitTunnelingController::State::Available;
    bool m_isConnected = false;
    bool m_isNoticeShown = false;
};

#endif // APPSPLITTUNNELINGUICONTROLLER_H
