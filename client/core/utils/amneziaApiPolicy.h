#ifndef AMNEZIAAPIPOLICY_H
#define AMNEZIAAPIPOLICY_H

#include <QJsonObject>

#include "core/utils/appUiConfig.h"
#include "core/utils/serverConfigUtils.h"

// CoCo: Amnezia's own services (API gateway, subscriptions, news, ads) are off unless the build sets
// CLIENT_ENABLE_AMNEZIA_API (client/cmake/branding/common.cmake). Self-hosted servers do not depend on this.
namespace amneziaApiPolicy
{

constexpr bool isApiEnabled = CLIENT_ENABLE_AMNEZIA_API != 0;

// A saved server that only works with Amnezia's gateway: it stays in the list, but the user can only remove it.
// The older subscription formats (isLegacyApiSubscription) are refused in every build.
inline bool isBlockedSubscription(serverConfigUtils::ConfigType configType)
{
    return !isApiEnabled && serverConfigUtils::isApiV2Subscription(configType);
}

// For imports, where a service type that this version does not know yet has to be refused too.
inline bool isBlockedConfig(const QJsonObject &serverConfigObject)
{
    return !isApiEnabled && serverConfigUtils::isServerFromApi(serverConfigObject);
}

} // namespace amneziaApiPolicy

#endif // AMNEZIAAPIPOLICY_H
