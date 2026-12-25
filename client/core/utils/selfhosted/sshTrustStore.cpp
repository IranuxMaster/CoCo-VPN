#include "sshTrustStore.h"

#include <atomic>

#include <QJsonDocument>
#include <QJsonObject>
#include <QMutexLocker>

#include "secureQSettings.h"

namespace
{
    std::atomic<SshTrustStore *> s_instance { nullptr };

    QString settingsKey()
    {
        return QStringLiteral("Servers/sshKnownHosts");
    }
} // namespace

SshTrustStore::SshTrustStore(SecureQSettings *settings, QObject *parent) : QObject(parent), m_settings(settings)
{
    reload();
}

SshTrustStore::~SshTrustStore()
{
    SshTrustStore *self = this;
    s_instance.compare_exchange_strong(self, nullptr);
}

SshTrustStore *SshTrustStore::instance()
{
    return s_instance.load();
}

void SshTrustStore::setInstance(SshTrustStore *store)
{
    s_instance.store(store);
}

std::optional<sshHostKey::Entry> SshTrustStore::trusted(const QString &hostPort) const
{
    QMutexLocker locker(&m_mutex);
    const auto it = m_trusted.constFind(hostPort);
    return it == m_trusted.constEnd() ? std::nullopt : std::make_optional(it.value());
}

std::optional<sshHostKey::Entry> SshTrustStore::pending(const QString &hostPort) const
{
    QMutexLocker locker(&m_mutex);
    const auto it = m_pending.constFind(hostPort);
    return it == m_pending.constEnd() ? std::nullopt : std::make_optional(it.value());
}

void SshTrustStore::report(const QString &hostPort, const sshHostKey::Entry &presented)
{
    if (!sshHostKey::isValidFingerprint(presented.sha256)) {
        return;
    }
    QMutexLocker locker(&m_mutex);
    m_pending.insert(hostPort, presented);
}

void SshTrustStore::requestDecision(const QString &hostPort)
{
    emit decisionNeeded(hostPort);
}

bool SshTrustStore::accept(const QString &hostPort, const QString &shownSha256)
{
    QByteArray json;
    {
        QMutexLocker locker(&m_mutex);
        const auto it = m_pending.constFind(hostPort);
        if (it == m_pending.constEnd() || it.value().sha256 != shownSha256) {
            return false;
        }
        m_trusted.insert(hostPort, it.value());
        m_pending.erase(it);
        json = serialized();
    }
    if (m_settings) {
        // A string, not a QByteArray, so that it survives a settings backup unchanged.
        m_settings->setValue(settingsKey(), QString::fromUtf8(json));
    }
    return true;
}

void SshTrustStore::reload()
{
    QHash<QString, sshHostKey::Entry> loaded;
    if (m_settings) {
        const QJsonObject stored = QJsonDocument::fromJson(m_settings->value(settingsKey()).toString().toUtf8()).object();
        for (auto it = stored.constBegin(); it != stored.constEnd(); ++it) {
            const QJsonObject json = it.value().toObject();
            const sshHostKey::Entry entry { sshHostKey::normalizeFingerprint(json.value(QLatin1String("sha256")).toString()),
                                            json.value(QLatin1String("type")).toString() };
            if (sshHostKey::isValidFingerprint(entry.sha256)) {
                loaded.insert(it.key(), entry);
            }
        }
    }
    QMutexLocker locker(&m_mutex);
    m_trusted = loaded;
    m_pending.clear();
}

QByteArray SshTrustStore::serialized() const
{
    QJsonObject json;
    for (auto it = m_trusted.constBegin(); it != m_trusted.constEnd(); ++it) {
        json.insert(it.key(), QJsonObject { { "sha256", it.value().sha256 }, { "type", it.value().keyType } });
    }
    return QJsonDocument(json).toJson(QJsonDocument::Compact);
}
