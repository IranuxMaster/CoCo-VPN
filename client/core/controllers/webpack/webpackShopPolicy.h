#ifndef WEBPACKSHOPPOLICY_H
#define WEBPACKSHOPPOLICY_H

#include "core/utils/appUiConfig.h"

namespace webpack
{
    // Whether this build offers buying a server from webpack.ir: CLIENT_ENABLE_WEBPACK_SHOP in
    // client/cmake/branding/common.cmake. When off, nothing in the app leads to the webpack pages and
    // purchases saved by an earlier version are not followed.
    constexpr bool isShopEnabled = CLIENT_ENABLE_WEBPACK_SHOP != 0;
} // namespace webpack

#endif // WEBPACKSHOPPOLICY_H
