/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#ifndef WINDOWSDAEMON_H
#define WINDOWSDAEMON_H

#include <qpointer.h>

#include "daemon/daemon.h"
#include "dnsutilswindows.h"
#include "windowsfirewall.h"
#include "windowssplittunnel.h"
#include "windowstunnelservice.h"
#include "wireguardutilswindows.h"

// CoCo: tunnel.dll expects "AmneziaWGTunnel$" and the tunnel's name (WireguardUtilsWindows::s_interfaceName).
#define TUNNEL_SERVICE_NAME L"AmneziaWGTunnel$CoCoVPN"

class WindowsDaemon final : public Daemon {
  Q_DISABLE_COPY_MOVE(WindowsDaemon)

 public:
  WindowsDaemon();
  ~WindowsDaemon();

  bool activate(const InterfaceConfig& config) override;
  bool deactivate(bool emitSignals = true) override;
  bool deactivateForReconnect() override;
  void failActivation() override;
  bool isTrafficBlocked() const override;
  bool hasTunnel() const { return !m_connections.isEmpty(); }
  void clientsGone() override;
  int appSplitTunnelState() const override;

  void prepareActivation(const InterfaceConfig& config, int inetAdapterIndex = 0) override;
  void activateSplitTunnel(const InterfaceConfig& config, int vpnAdapterIndex = 0) override;

 protected:
  bool run(Op op, const InterfaceConfig& config) override;
  WireguardUtils* wgutils() const override { return m_wgutils.get(); }
  DnsUtils* dnsutils() override { return m_dnsutils; }

 private:
  void monitorBackendFailure();
  void handleActivationFailure();
  void loseActivation(bool noAnswer = false);
  bool hasHandshake() const;
  bool isKillSwitchActive() const;
  void openSplitTunnel(const InterfaceConfig& config);

 private:
  enum State {
    Active,
    Inactive,
  };

  int m_inetAdapterIndex = -1;
  bool m_activating = false;
  bool m_blockOnFailure = false;
  bool m_hasSplitTunnelConflict = false;
  QStringList m_allowedDnsServers;

  std::unique_ptr<WireguardUtilsWindows> m_wgutils;
  DnsUtilsWindows* m_dnsutils = nullptr;
  std::unique_ptr<WindowsSplitTunnel> m_splitTunnelManager;
  QPointer<WindowsFirewall> m_firewallManager;
};

#endif  // WINDOWSDAEMON_H
