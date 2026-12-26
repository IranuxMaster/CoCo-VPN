#ifndef OPENVPNFIXEDADDRESS_H
#define OPENVPNFIXEDADDRESS_H

#include <QString>

// CoCo: OpenVPN on Windows lets Windows ask its adapter for the tunnel's address by DHCP. After OpenVPN has ended by
// force, that can bring no address in the 30 s that OpenVPN waits. This makes OpenVPN set the address itself (netsh).
// A profile that chooses the way itself, needs DHCP, or is no ordinary tunnel of a client stays as it is.
namespace OpenVpnFixedAddress
{
    QString addTo(const QString &config);
}

#endif // OPENVPNFIXEDADDRESS_H
