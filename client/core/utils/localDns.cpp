#include "localDns.h"

#include <QNetworkInterface>

#include "core/utils/constants/protocolConstants.h"

namespace
{
    bool isLocal(const QString &server, const QList<localDns::Network> &networks)
    {
        const QHostAddress address(server);
        // The DNS server that the app installs is always reached through the tunnel.
        if (address.isNull() || address.isLoopback() || server == amnezia::protocols::dns::amneziaDnsIp) {
            return false;
        }
        for (const localDns::Network &network : networks) {
            if (address == network.address) {
                return false; // a DNS server on this computer
            }
        }
        for (const localDns::Network &network : networks) {
            if (network.prefixLength > 0 && address.isInSubnet(network.address, network.prefixLength)) {
                return true;
            }
        }
        return false;
    }
}

QList<localDns::Network> localDns::networks()
{
    QList<Network> networks;
    const QList<QNetworkInterface> adapters = QNetworkInterface::allInterfaces();
    for (const QNetworkInterface &adapter : adapters) {
        if (!adapter.flags().testFlag(QNetworkInterface::IsUp) || adapter.flags().testFlag(QNetworkInterface::IsLoopBack)) {
            continue;
        }
        const QList<QNetworkAddressEntry> entries = adapter.addressEntries();
        for (const QNetworkAddressEntry &entry : entries) {
            networks.append({ entry.ip(), entry.prefixLength() });
        }
    }
    return networks;
}

QPair<QString, QString> localDns::withoutLocalServers(const QPair<QString, QString> &dns, const QList<Network> &networks,
                                                      const QPair<QString, QString> &defaultDns, const QStringList &allowedServers)
{
    const bool isFirstLocal = !allowedServers.contains(dns.first) && isLocal(dns.first, networks);
    const bool isSecondLocal = !allowedServers.contains(dns.second) && isLocal(dns.second, networks);
    if (isFirstLocal) {
        return isSecondLocal || dns.second.isEmpty() ? defaultDns : qMakePair(dns.second, dns.second);
    }
    return isSecondLocal ? qMakePair(dns.first, dns.first) : dns;
}

QStringList localDns::inTunnel(const QStringList &servers, const QList<Network> &networks, const QStringList &allowedServers)
{
    QStringList result;
    for (const QString &server : servers) {
        if (!allowedServers.contains(server) || !isLocal(server, networks)) {
            result.append(server);
        }
    }
    return result;
}
