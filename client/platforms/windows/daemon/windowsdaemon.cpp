/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include "windowsdaemon.h"

#include <Windows.h>
#include <qassert.h>

#include <QCoreApplication>
#include <QJsonDocument>
#include <QJsonObject>
#include <QJsonValue>
#include <QLocalSocket>
#include <QNetworkInterface>
#include <QScopedValueRollback>
#include <QTextStream>
#include <QtGlobal>
#include <algorithm>
#include <utility>

#include "daemon/daemonerrors.h"
#include "dnsutilswindows.h"
#include "killswitch.h"
#include "leakdetector.h"
#include "logger.h"
#include "platforms/windows/daemon/windowsfirewall.h"
#include "platforms/windows/daemon/windowssplittunnel.h"
#include "windowsfirewall.h"
#include "xray.h"

#include "core/utils/networkUtilities.h"

namespace {
Logger logger("WindowsDaemon");

// CoCo: this version does not offer to choose apps on Windows. The split tunnel
// driver is not loaded, and every app goes through the VPN.
constexpr bool offersAppChoice = false;
}

WindowsDaemon::WindowsDaemon() : Daemon(nullptr) {
  MZ_COUNT_CTOR(WindowsDaemon);
  m_firewallManager = WindowsFirewall::create(this);
  Q_ASSERT(m_firewallManager != nullptr);

  m_wgutils = WireguardUtilsWindows::create(m_firewallManager, this);
  m_dnsutils = new DnsUtilsWindows(this);
  if (offersAppChoice) {
    m_hasSplitTunnelConflict = WindowsSplitTunnel::detectConflict();
    m_splitTunnelManager = WindowsSplitTunnel::create(m_firewallManager);
  }

  connect(m_wgutils.get(), &WireguardUtilsWindows::backendFailure, this,
          &WindowsDaemon::monitorBackendFailure);
  connect(this, &WindowsDaemon::activationFailure, this,
          &WindowsDaemon::handleActivationFailure);
  connect(this, &WindowsDaemon::connected, this, [this](const QString& pubkey) {
    for (const ConnectionState& c : std::as_const(m_connections)) {
      if (c.m_config.m_serverPublicKey == pubkey) {
        m_wgutils->endFirstHandshake(c.m_config);
      }
    }
  });
}

WindowsDaemon::~WindowsDaemon() {
  MZ_COUNT_DTOR(WindowsDaemon);
  logger.debug() << "Daemon released";
}

bool WindowsDaemon::activate(const InterfaceConfig& config) {
  Xray::getInstance().endLeftTunnel();
  KillSwitch::instance()->handOverBlock();
  if (!config.m_killSwitchEnabled) {
    m_firewallManager->endBlock();
  }
  // A failed retry keeps the block that the failure before it left.
  m_blockOnFailure =
      config.m_killSwitchEnabled &&
      (config.m_blockOnFailure || m_firewallManager->isBlockingAll());

  m_allowedDnsServers = config.m_allowedDnsServers;

  openSplitTunnel(config);

  QScopedValueRollback<bool> activating(m_activating, true);
  // A block has replaced the rules of a tunnel that is still up, and only a new
  // interface brings them back.
  if (isTrafficBlocked() && hasTunnel() && !deactivate(false)) {
    emit activationFailure();
    return false;
  }
  if (!Daemon::activate(config)) {
    return false;
  }
  m_firewallManager->endBlock();
  return true;
}

bool WindowsDaemon::deactivate(bool emitSignals) {
  // Only a request from outside ends the block, not the clean-up of a failure.
  // Its rules go when the kill switch is disabled below.
  if (!m_activating) {
    m_firewallManager->endBlock(false);
  }
  return Daemon::deactivate(emitSignals);
}

// The block starts before the tunnel is removed. The activation that follows
// ends it if it succeeds and keeps it if it fails.
bool WindowsDaemon::deactivateForReconnect() {
  // The tunnel may have ended, and left a block, just before this request.
  if (!isKillSwitchActive() && !isTrafficBlocked()) {
    return deactivate();
  }
  QScopedValueRollback<bool> activating(m_activating, true);
  m_firewallManager->blockAll(m_allowedDnsServers);
  return deactivate();
}

// For a new connection that is not one of WireGuard. If traffic is blocked for
// it, the block stays.
bool WindowsDaemon::endLeftTunnel() {
  if (!hasTunnel()) {
    return true;
  }
  logger.info() << "Ending the tunnel of an earlier connection";
  QScopedValueRollback<bool> activating(m_activating, true);
  return deactivate(false);
}

bool WindowsDaemon::isKillSwitchActive() const {
  return std::any_of(
      m_connections.cbegin(), m_connections.cend(),
      [](const ConnectionState& c) { return c.m_config.m_killSwitchEnabled; });
}

// A failed activation must not leave a half-configured tunnel behind: the next
// activation would reuse it, with the previous key. This can run twice for one
// activation, because Daemon::activate() may call itself.
void WindowsDaemon::handleActivationFailure() {
  // Before the clean-up, which would otherwise open the firewall.
  if (m_blockOnFailure) {
    m_firewallManager->blockAll(m_allowedDnsServers);
  }
  if (m_splitTunnelManager) {
    m_splitTunnelManager->stop();
  }
  deactivate(false);
}

bool WindowsDaemon::isTrafficBlocked() const {
  return m_firewallManager->isBlockingAll();
}

// The app that could show the block and end it has quit or crashed.
void WindowsDaemon::clientsGone() {
  // LocalServer ends a block of XRay or the DNS tunnel.
  if (isTrafficBlocked() && !KillSwitch::instance()->isBlockedForTunnel()) {
    logger.info() << "No app is connected. Ending the traffic block.";
    deactivate();
  }
}

void WindowsDaemon::prepareActivation(const InterfaceConfig& config, int inetAdapterIndex) {
  // Before creating the interface we need to check which adapter
  // routes to the server endpoint
  if (inetAdapterIndex == 0) {
      auto serveraddr = QHostAddress(config.m_serverIpv4AddrIn);
      m_inetAdapterIndex = NetworkUtilities::AdapterIndexTo(serveraddr);
  } else {
      m_inetAdapterIndex = inetAdapterIndex;
  }
}

// The other VPN app may be gone since the service started.
void WindowsDaemon::openSplitTunnel(const InterfaceConfig& config) {
  if (!offersAppChoice || m_splitTunnelManager ||
      config.m_vpnDisabledApps.isEmpty()) {
    return;
  }
  m_hasSplitTunnelConflict = WindowsSplitTunnel::detectConflict();
  if (!m_hasSplitTunnelConflict) {
    m_splitTunnelManager = WindowsSplitTunnel::create(m_firewallManager);
  }
}

int WindowsDaemon::appSplitTunnelState() const {
  if (!offersAppChoice) {
    return Unavailable;
  }
  if (m_splitTunnelManager) {
    return Available;
  }
  if (WindowsSplitTunnel::detectConflict()) {
    return TakenByOtherVpn;
  }
  // A conflict that has ended: the next connection tries again.
  return m_hasSplitTunnelConflict ? Available : Unavailable;
}

void WindowsDaemon::activateSplitTunnel(const InterfaceConfig& config, int vpnAdapterIndex) {
    openSplitTunnel(config);
    if (m_splitTunnelManager == nullptr) {
        if (config.m_vpnDisabledApps.length() > 0) {
            logger.warning() << "Apps cannot be kept out of the VPN now";
        }
        return;
    }

  if (config.m_vpnDisabledApps.length() > 0) {
      if (!m_splitTunnelManager->start(m_inetAdapterIndex, vpnAdapterIndex)) {
          logger.error() << "Failed to start split tunnel";
          emit backendFailure(DaemonError::ERROR_SPLIT_TUNNEL_START_FAILURE);
          return;
      }
      if (!m_splitTunnelManager->excludeApps(config.m_vpnDisabledApps)) {
          logger.error() << "Failed to apply split tunnel app exclusions";
          emit backendFailure(DaemonError::ERROR_SPLIT_TUNNEL_EXCLUDE_FAILURE);
          return;
      }
      if (!m_splitTunnelManager->isRunning()) {
          logger.error() << "Split tunnel did not reach running state";
          emit backendFailure(DaemonError::ERROR_SPLIT_TUNNEL_START_FAILURE);
      }
  } else {
      m_splitTunnelManager->stop();
  }
}

bool WindowsDaemon::run(Op op, const InterfaceConfig& config) {
  // Before the checks below: they must not keep a tunnel from being torn down.
  if (op == Down) {
    if (m_splitTunnelManager) {
      m_splitTunnelManager->stop();
    }
    return true;
  }

  if (!m_splitTunnelManager) {
    if (config.m_vpnDisabledApps.length() > 0) {
      // CoCo: connect all the same, with every app in the VPN. The app asks
      // for appSplitTunnelState() and tells the user.
      logger.warning() << "Apps cannot be kept out of the VPN now";
    }
    return true;
  }

  if (config.m_vpnDisabledApps.length() > 0) {
    if (!m_splitTunnelManager->start(m_inetAdapterIndex)) {
      logger.error() << "Split tunnel start failed";
      emit backendFailure(DaemonError::ERROR_SPLIT_TUNNEL_START_FAILURE);
      return false;
    };
    if (!m_splitTunnelManager->excludeApps(config.m_vpnDisabledApps)) {
      logger.error() << "Split tunnel app exclusion failed";
      emit backendFailure(DaemonError::ERROR_SPLIT_TUNNEL_EXCLUDE_FAILURE);
      return false;
    };
    // Now the driver should be running (State == 4)
    if (!m_splitTunnelManager->isRunning()) {
      logger.error() << "Split tunnel did not reach running state";
      emit backendFailure(DaemonError::ERROR_SPLIT_TUNNEL_START_FAILURE);
      return false;
    }
    return true;
  }
  m_splitTunnelManager->stop();

  return true;
}

void WindowsDaemon::monitorBackendFailure() {
  logger.warning() << "Tunnel service is down";

  emit backendFailure();

  // CoCo: activate() returns before the first handshake. Until then the end of
  // the tunnel is a failed activation as well. With the kill switch on it is
  // treated the same way after that, too.
  const bool wasConnected = hasHandshake();
  if (!m_activating && !m_connections.isEmpty() &&
      (!wasConnected || isKillSwitchActive())) {
    m_blockOnFailure = m_blockOnFailure || wasConnected;
    loseActivation();
    return;
  }

  deactivate();
}

void WindowsDaemon::failActivation() {
  if (m_activating || hasHandshake()) {
    return;
  }
  if (m_connections.isEmpty()) {
    // The activation never arrived. The app still waits for an answer.
    logger.warning() << "There is no activation to end";
    emit activationLost(false);
    return;
  }
  logger.warning() << "The server did not answer in time";
  loseActivation(true);
}

void WindowsDaemon::loseActivation(bool noAnswer) {
  {
    QScopedValueRollback<bool> activating(m_activating, true);
    handleActivationFailure();
  }
  emit activationLost(noAnswer);
}

bool WindowsDaemon::hasHandshake() const {
  return std::any_of(
      m_connections.cbegin(), m_connections.cend(),
      [](const ConnectionState& c) { return c.m_date.isValid(); });
}
