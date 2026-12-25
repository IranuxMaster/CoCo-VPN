#ifndef TESTUTILS_H
#define TESTUTILS_H

#include <optional>

#include <QString>

class SecureServersRepository;

namespace amnezia::test
{

QString getEnvValue(const QString &key);

bool isEnvValueConfigured(const QString &value);

// Logs whether the env var is set and its length, never its value: test logs are public,
// and values made during a run are not masked the way GitHub Actions secrets are.
void logEnvValueState(const QString &key);

std::optional<QString> serverDescription(SecureServersRepository *repo, const QString &serverId);
std::optional<QString> serverDescriptionAt(SecureServersRepository *repo, int index);

} // namespace amnezia::test

#endif // TESTUTILS_H
