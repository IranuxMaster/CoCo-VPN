/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#ifndef AMNEZIAVPNWATCH_H
#define AMNEZIAVPNWATCH_H

// CoCo: AmneziaVPN can be installed beside CoCo. Both use the same network
// adapters and firewall layers, so only one of them may be connected at a time.
// Looks only; never changes anything of AmneziaVPN.
class AmneziaVpnWatch final {
 public:
  // Whether AmneziaVPN has a tunnel up or is starting one. Not recognised:
  // IKEv2, which Windows itself runs.
  static bool isConnected();
};

#endif  // AMNEZIAVPNWATCH_H
