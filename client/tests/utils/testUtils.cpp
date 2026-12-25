#include "utils/testUtils.h"

#include <QByteArray>
#include <QDebug>
#include <QDir>
#include <QFile>

#include "core/repositories/secureServersRepository.h"
#include "core/utils/selfhosted/sshSession.h"
#include "core/utils/selfhosted/sshTrustStore.h"
#include "core/utils/serverConfigUtils.h"

namespace amnezia::test
{

QString getEnvValue(const QString &key)
{
    const QByteArray keyUtf8 = key.toUtf8();
    if (qEnvironmentVariableIsSet(keyUtf8.constData())) {
        return qEnvironmentVariable(keyUtf8.constData());
    }

    return QString();
}

void logEnvValueState(const QString &key)
{
    const QString value = getEnvValue(key);
    qInfo().noquote() << QString("%1: configured=%2 length=%3")
                             .arg(key,
                                  isEnvValueConfigured(value) ? "yes" : "no",
                                  QString::number(value.size()));
}

bool saveForOtherPrograms(const QString &fileName, const QString &content)
{
    const QString dir = getEnvValue("COCO_TEST_EXPORT_DIR");
    if (dir.isEmpty()) {
        return true;
    }
    QFile file(QDir(dir).filePath(fileName));
    if (!file.open(QIODevice::WriteOnly | QIODevice::Truncate)) {
        return false;
    }
    file.write(content.toUtf8());
    file.close();
    return file.error() == QFileDevice::NoError;
}

bool isEnvValueConfigured(const QString &value)
{
    const QString trimmed = value.trimmed();
    if (trimmed.isEmpty()) {
        return false;
    }
    if (trimmed.endsWith(QStringLiteral("_config_string"))) {
        return false;
    }
    return true;
}

std::optional<QString> serverDescription(SecureServersRepository *repo, const QString &serverId)
{
    switch (repo->serverKind(serverId)) {
    case serverConfigUtils::ConfigType::SelfHostedAdmin: {
        const auto cfg = repo->selfHostedAdminConfig(serverId);
        return cfg ? std::optional<QString>(cfg->description) : std::nullopt;
    }
    case serverConfigUtils::ConfigType::SelfHostedUser: {
        const auto cfg = repo->selfHostedUserConfig(serverId);
        return cfg ? std::optional<QString>(cfg->description) : std::nullopt;
    }
    case serverConfigUtils::ConfigType::Native: {
        const auto cfg = repo->nativeConfig(serverId);
        return cfg ? std::optional<QString>(cfg->description) : std::nullopt;
    }
    case serverConfigUtils::ConfigType::AmneziaPremiumV2: {
        const auto cfg = repo->apiV2Config(serverId);
        return cfg ? std::optional<QString>(cfg->description) : std::nullopt;
    }
    default:
        return std::nullopt;
    }
}

std::optional<QString> serverDescriptionAt(SecureServersRepository *repo, int index)
{
    return serverDescription(repo, repo->serverIdAt(index));
}

bool trustTestServer(const ServerCredentials &credentials)
{
    SshTrustStore *store = SshTrustStore::instance();
    if (!store) {
        return false;
    }
    SshSession session;
    if (session.checkHostKey(credentials) == ErrorCode::NoError) {
        return true;
    }
    const QString hostPort = sshHostKey::hostPortKey(credentials.hostName, credentials.port);
    const auto pending = store->pending(hostPort);
    return pending && store->accept(hostPort, pending->sha256);
}

} // namespace amnezia::test
