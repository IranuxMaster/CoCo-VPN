#ifndef TESTUTILS_H
#define TESTUTILS_H

#include <optional>

#include <QString>

#include "core/utils/commonStructs.h"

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

// CoCo: confirms the SSH host key a test server presents, as a user does on first contact.
bool trustTestServer(const ServerCredentials &credentials);

} // namespace amnezia::test

#endif // TESTUTILS_H
