#ifndef SSHTRUSTUICONTROLLER_H
#define SSHTRUSTUICONTROLLER_H

#include <QObject>
#include <QVariantMap>

#include "core/controllers/serversController.h"
#include "core/utils/commonStructs.h"
#include "core/utils/errorCodes.h"
#include "core/utils/selfhosted/sshTrustStore.h"

// CoCo: puts the questions about a server's SSH host key on screen (HostKeyDrawer.qml).
class SshTrustUiController : public QObject
{
    Q_OBJECT

public:
    explicit SshTrustUiController(SshTrustStore *trustStore, ServersController *serversController, QObject *parent = nullptr);

public slots:
    // Contacts a saved server, without signing in, and shows what is known about its key.
    void check(const QString &serverId);

    // The answers of the drawer. shownFingerprint is the one that was on screen.
    void accept(const QString &hostPort, const QString &shownFingerprint);
    void dismiss();

signals:
    // state: "unknown" (first contact), "changed", "trusted" or "carried" (confirmed by webpack.ir).
    void identityShown(const QVariantMap &identity);
    void accepted();
    void dismissed();
    void messageShown(const QString &message);
    void errorOccurred(amnezia::ErrorCode errorCode);
    void busyChanged(bool busy);

private:
    void showQuestion(const QString &hostPort);
    void showCheckResult(const amnezia::ServerCredentials &credentials, amnezia::ErrorCode errorCode);
    bool isSavedServer(const QString &hostPort) const;

    SshTrustStore *m_trustStore;
    ServersController *m_serversController;
    bool m_isChecking = false;
};

#endif // SSHTRUSTUICONTROLLER_H
