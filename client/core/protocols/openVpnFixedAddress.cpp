#include "openVpnFixedAddress.h"

#include <QJsonArray>
#include <QRegularExpression>
#include <QVariant>

#include "core/utils/constants/configKeys.h"
#include "core/utils/routeModes.h"

namespace
{
    // Whether a line of the profile starts with this option. OpenVPN also takes the dashes of its command line there.
    bool hasOption(const QString &config, const QString &option)
    {
        const QRegularExpression line("^[ \\t]*(--)?" + option + "(?=\\s|$)", QRegularExpression::MultilineOption);
        return line.match(config).hasMatch();
    }
}

QString OpenVpnFixedAddress::addTo(const QString &config)
{
    // Without a server that sends the address, or with an adapter of another kind, OpenVPN may have none to set.
    const bool isTunnelOfClient = hasOption(config, "(client|pull)") && hasOption(config, "dev[ \\t]+tun\\S*")
            && !hasOption(config, "dev-type[ \\t]+tap");
    // OpenVPN refuses to start with one of these and a fixed address.
    const bool needsDhcp = hasOption(config, "dhcp-option[ \\t]+(NTP|NBT|NBS|NBDD|DISABLE-NBT)");
    if (!isTunnelOfClient || needsDhcp || hasOption(config, "(ip-win32|ifconfig-noexec)")) {
        return config;
    }

    QString result = config + "\nip-win32 netsh\n";
    if (!hasOption(config, "route-delay")) {
        // Without this OpenVPN sets the routes at once, and does not wait for the adapter as it does with DHCP.
        result += "route-delay 1 30\n";
    }
    return result;
}

QString OpenVpnFixedAddress::askTunnelFirst(const QString &config, const QJsonObject &connection)
{
    using namespace amnezia;
    if (connection.value(configKey::splitTunnelType).toInt() != RouteMode::VpnAllSites) {
        return config; // a DNS server outside the tunnel may be in use
    }
    const bool isDnsInTunnelOnly = QVariant(connection.value(configKey::killSwitchOption).toString()).toBool()
            && connection.value(configKey::allowedDnsServers).toArray().isEmpty();
    const bool hasDns = hasOption(config, "(dhcp-option[ \\t]+DNS6?|dns[ \\t]+server)");
    if ((!hasDns && !isDnsInTunnelOnly) || hasOption(config, "(setenv[ \\t]+opt[ \\t]+)?block-outside-dns")
            || hasOption(config, "pull-filter[ \\t]+ignore[ \\t]+\"?block-outside-dns\"?")) {
        return config;
    }
    return config + "\nblock-outside-dns\n";
}
