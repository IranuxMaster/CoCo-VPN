#ifndef OPENVPNFIXEDADDRESS_H
#define OPENVPNFIXEDADDRESS_H

#include <QJsonObject>
#include <QString>

// CoCo: OpenVPN on Windows lets Windows ask its adapter for the tunnel's address by DHCP. After OpenVPN has ended by
// force, that can bring no address in the 30 s that OpenVPN waits. This makes OpenVPN set the address itself (netsh).
// A profile that chooses the way itself, needs DHCP, or is no ordinary tunnel of a client stays as it is.
namespace OpenVpnFixedAddress
{
    QString addTo(const QString &config);

    // CoCo: Windows asks only the tunnel's DNS servers, as with the profiles of the servers that CoCo installs. Not with
    // a list of sites. A profile that names no DNS server gets the line only with the kill switch on and no DNS server
    // allowed outside the tunnel: the VPN server may still send one. OpenVPN undoes this when it ends normally.
    // connection: the settings that the app hands to the protocol.
    QString askTunnelFirst(const QString &config, const QJsonObject &connection);
}

#endif // OPENVPNFIXEDADDRESS_H
