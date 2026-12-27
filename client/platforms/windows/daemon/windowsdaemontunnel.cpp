/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include "windowsdaemontunnel.h"

#include <Windows.h>

#include <QCoreApplication>

//#include "commandlineparser.h"
#include "core/utils/constants.h"
#include "core/utils/tunnelSettings.h"
#include "leakdetector.h"
#include "logger.h"
#include "platforms/windows/daemon/tunnelsettingssection.h"
#include "platforms/windows/daemon/wireguardutilswindows.h"
#include "platforms/windows/windowsutils.h"

namespace {
Logger logger("WindowsDaemonTunnel");
}  // namespace

WindowsDaemonTunnel::WindowsDaemonTunnel() {
  MZ_COUNT_CTOR(WindowsDaemonTunnel);
}

WindowsDaemonTunnel::~WindowsDaemonTunnel() {
  MZ_COUNT_DTOR(WindowsDaemonTunnel);
}

int WindowsDaemonTunnel::run(QStringList& tokens) {
  Q_ASSERT(!tokens.isEmpty());

  logger.debug() << "Tunnel daemon service is starting";

  QCoreApplication::setApplicationName("CoCo VPN Tunnel");
  QCoreApplication::setApplicationVersion(Constants::versionString());

  if (tokens.length() != 2) {
    logger.error() << "Expected 1 parameter only: the id of the settings.";
    return 1;
  }
  if (!tunnelSettings::isValidId(tokens.at(1))) {
    logger.error() << "The id of the settings is not valid";
    return 1;
  }
  const QString config =
      tunnelSettings::unpack(TunnelSettingsSection::read(tokens.at(1)));
  if (config.isEmpty()) {
    logger.error() << "The tunnel settings are not usable";
    return 1;
  }

  // This process will be used by the wireguard tunnel. No need to call
  // FreeLibrary.
  HMODULE tunnelLib = LoadLibrary(TEXT("tunnel.dll"));
  if (!tunnelLib) {
    WindowsUtils::windowsLog("Failed to load tunnel.dll");
    return 1;
  }

  typedef bool WireGuardTunnelService(const ushort* settings,
                                      const ushort* name);

  WireGuardTunnelService* tunnelProc = (WireGuardTunnelService*)GetProcAddress(
      tunnelLib, "WireGuardTunnelService");
  if (!tunnelProc) {
    WindowsUtils::windowsLog("Failed to get WireGuardTunnelService function");
    return 1;
  }
  auto name = WireguardUtilsWindows::s_interfaceName();
  if (!tunnelProc(config.utf16(), name.utf16())) {
    logger.error() << "Failed to activate the tunnel service";
    return 1;
  }

  return 0;
}

//static Command::RegistrationProxy<WindowsDaemonTunnel>
//    s_commandWindowsDaemonTunnel;
