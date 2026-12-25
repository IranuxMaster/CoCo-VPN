#ifndef SSHTRUSTSTORE_H
#define SSHTRUSTSTORE_H

#include <optional>

#include <QHash>
#include <QMutex>
#include <QObject>

#include "core/utils/selfhosted/sshHostKey.h"

class SecureQSettings;

// CoCo: the SSH host keys the user has confirmed, per server ("[host]:port").
//
// They are kept apart from the server's own settings on purpose: many operations read a server's
// settings, work over SSH and write that copy back, which would erase a key confirmed in between.
//
// SSH connections run in worker threads too, so reading and report() are thread-safe. Only accept() and
// reload() touch the settings; call them from the GUI thread.
class SshTrustStore : public QObject
{
    Q_OBJECT

public:
    // Without settings the store lives in memory only (tests).
    explicit SshTrustStore(SecureQSettings *settings, QObject *parent = nullptr);
    ~SshTrustStore() override;

    // The store libssh::Client consults. Without one, no server added by hand is trusted.
    static SshTrustStore *instance();
    static void setInstance(SshTrustStore *store);

    std::optional<sshHostKey::Entry> trusted(const QString &hostPort) const;

    // The key a server presented that is not the confirmed one. Kept in memory only.
    std::optional<sshHostKey::Entry> pending(const QString &hostPort) const;
    void report(const QString &hostPort, const sshHostKey::Entry &presented);

    // Asks the user about the pending key, through decisionNeeded.
    void requestDecision(const QString &hostPort);

    // Confirms the pending key, replacing an earlier one. Fails when the pending key is no longer the one
    // the user was shown.
    bool accept(const QString &hostPort, const QString &shownSha256);

    void reload();

signals:
    void decisionNeeded(const QString &hostPort);

private:
    QByteArray serialized() const;

    SecureQSettings *m_settings;
    mutable QMutex m_mutex;
    QHash<QString, sshHostKey::Entry> m_trusted;
    QHash<QString, sshHostKey::Entry> m_pending;
};

#endif // SSHTRUSTSTORE_H
