#ifndef DNSSERVERRULE_H
#define DNSSERVERRULE_H

#include <QHostAddress>
#include <QList>

#include "../../../daemon/interfaceconfig.h"

// CoCo: which DNS servers of a connection WindowsFirewall allows on every
// adapter and not in the tunnel only. Without Windows, so that it can be tested
// on every system.
namespace DnsServerRule {
struct Address {
  QHostAddress address;  // the computer's own on an adapter
  int prefixLength = 0;
  bool isTunnel = false;
};

// A server that the connection leaves outside: beyond its address ranges, or
// kept out of the tunnel, as the VPN server itself is. And one on this computer
// or on a network that it is attached to.
inline bool isReachedWithoutTunnel(const QHostAddress& server,
                                   const InterfaceConfig& config,
                                   const QList<Address>& ownAddresses) {
  bool isInRanges = false;
  for (const IPAddress& range : config.m_allowedIPAddressRanges) {
    isInRanges = isInRanges || range.contains(server);
  }
  if (!isInRanges || server.isLoopback() ||
      server == QHostAddress(config.m_serverIpv4AddrIn) ||
      server == QHostAddress(config.m_serverIpv6AddrIn)) {
    return true;
  }
  for (const QString& excluded : config.m_excludedAddresses) {
    if (IPAddress(excluded).contains(server)) {
      return true;
    }
  }
  for (const Address& own : ownAddresses) {
    if (own.address == server ||
        (!own.isTunnel && own.prefixLength > 0 &&
         server.isInSubnet(own.address, own.prefixLength))) {
      return true;
    }
  }
  return false;
}
}  // namespace DnsServerRule

#endif  // DNSSERVERRULE_H
