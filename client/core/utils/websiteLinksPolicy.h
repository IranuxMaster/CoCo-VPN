#ifndef WEBSITELINKSPOLICY_H
#define WEBSITELINKSPOLICY_H

#include "core/utils/appUiConfig.h"

// CoCo: the links to the CoCo website and its hosting page on the pages for adding a connection and in the tray menu are
// shown only if the build sets CLIENT_ENABLE_WEBSITE_LINKS (client/cmake/branding/common.cmake).
namespace websiteLinksPolicy
{

constexpr bool isEnabled = CLIENT_ENABLE_WEBSITE_LINKS != 0;

} // namespace websiteLinksPolicy

#endif // WEBSITELINKSPOLICY_H
