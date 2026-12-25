#include "sshTrustUiController.h"

#include <QFutureWatcher>
#include <QtConcurrent>

#include "core/utils/selfhosted/sshSession.h"

using namespace amnezia;

SshTrustUiController::SshTrustUiController(SshTrustStore *trustStore, ServersController *serversController, QObject *parent)
    : QObject(parent), m_trustStore(trustStore), m_serversController(serversController)
{
    // Queued: the connection that raised the question, often in a worker thread, returns first.
    connect(m_trustStore, &SshTrustStore::decisionNeeded, this, &SshTrustUiController::showQuestion, Qt::QueuedConnection);
}

void SshTrustUiController::check(const QString &serverId)
{
    const ServerCredentials credentials = m_serversController->getServerCredentials(serverId);
    if (m_isChecking || !credentials.isValid()) {
        return;
    }

    m_isChecking = true;
    emit busyChanged(true);
    auto *watcher = new QFutureWatcher<ErrorCode>(this);
    connect(watcher, &QFutureWatcher<ErrorCode>::finished, this, [this, watcher, credentials]() {
        const ErrorCode errorCode = watcher->result();
        watcher->deleteLater();
        m_isChecking = false;
        emit busyChanged(false);
        showCheckResult(credentials, errorCode);
    });
    watcher->setFuture(QtConcurrent::run([credentials]() {
        SshSession sshSession;
        return sshSession.checkHostKey(credentials);
    }));
}

void SshTrustUiController::showCheckResult(const ServerCredentials &credentials, ErrorCode errorCode)
{
    const QString hostPort = sshHostKey::hostPortKey(credentials.hostName, credentials.port);
    if (errorCode == ErrorCode::SshHostKeyUnknownError) {
        return; // the connection has already asked, through decisionNeeded
    }
    if (errorCode == ErrorCode::SshHostKeyChangedError) {
        showQuestion(hostPort);
        return;
    }
    if (errorCode != ErrorCode::NoError) {
        emit errorOccurred(errorCode);
        return;
    }

    QVariantMap identity { { "hostPort", hostPort } };
    if (!credentials.hostKeySha256.isEmpty()) {
        identity["state"] = QStringLiteral("carried");
        identity["savedFingerprint"] = sshHostKey::normalizeFingerprint(credentials.hostKeySha256);
    } else if (const auto trusted = m_trustStore->trusted(hostPort)) {
        identity["state"] = QStringLiteral("trusted");
        identity["savedFingerprint"] = trusted->sha256;
        identity["savedType"] = trusted->keyType;
    } else {
        return;
    }
    emit identityShown(identity);
}

void SshTrustUiController::showQuestion(const QString &hostPort)
{
    const auto pending = m_trustStore->pending(hostPort);
    if (!pending) {
        return; // answered in the meantime
    }

    const auto trusted = m_trustStore->trusted(hostPort);
    QVariantMap identity { { "hostPort", hostPort },
                           { "state", trusted ? QStringLiteral("changed") : QStringLiteral("unknown") },
                           { "newFingerprint", pending->sha256 },
                           { "newType", pending->keyType },
                           { "isSavedServer", isSavedServer(hostPort) } };
    if (trusted) {
        identity["savedFingerprint"] = trusted->sha256;
        identity["savedType"] = trusted->keyType;
    }
    emit identityShown(identity);
}

void SshTrustUiController::accept(const QString &hostPort, const QString &shownFingerprint)
{
    if (!m_trustStore->accept(hostPort, shownFingerprint)) {
        emit messageShown(tr("The server presented a different key while you were deciding. Nothing was saved. Try again."));
        emit dismissed();
        return;
    }
    emit messageShown(tr("Server identity saved. If an action was stopped, start it again."));
    emit accepted();
}

void SshTrustUiController::dismiss()
{
    emit dismissed();
}

bool SshTrustUiController::isSavedServer(const QString &hostPort) const
{
    for (int i = 0; i < m_serversController->getServersCount(); ++i) {
        const ServerCredentials credentials = m_serversController->getServerCredentials(m_serversController->getServerId(i));
        if (credentials.isValid() && sshHostKey::hostPortKey(credentials.hostName, credentials.port) == hostPort) {
            return true;
        }
    }
    return false;
}
