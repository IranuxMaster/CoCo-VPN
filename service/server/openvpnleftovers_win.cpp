#include "openvpnleftovers_win.h"

#include <WinSock2.h>
#include <WS2tcpip.h>
#include <iphlpapi.h>
#include <netioapi.h>

#include <QDebug>
#include <QFile>
#include <QHostAddress>
#include <QRegularExpression>
#include <QSet>
#include <QSettings>
#include <QStringList>

#include "../client/platforms/windows/daemon/amneziavpnwatch.h"

namespace
{
    // The adapter needs a moment to be free after its OpenVPN has ended.
    constexpr int waitStepMs = 100;
    constexpr int waitSteps = 10;

    enum class Adapter { Other, InUse, Free };

    // Another VPN app can share this driver, and while its OpenVPN runs the adapter is connected.
    Adapter adapterOf(const MIB_IPFORWARD_ROW2 &route)
    {
        MIB_IF_ROW2 adapter = {};
        adapter.InterfaceIndex = route.InterfaceIndex;
        if (GetIfEntry2(&adapter) != NO_ERROR
            || !QString::fromWCharArray(adapter.Description).startsWith("TAP-Windows Adapter")) {
            return Adapter::Other;
        }
        return adapter.MediaConnectState == MediaConnectStateDisconnected ? Adapter::Free : Adapter::InUse;
    }

    quint32 destinationOf(const MIB_IPFORWARD_ROW2 &route)
    {
        return ntohl(route.DestinationPrefix.Prefix.Ipv4.sin_addr.s_addr);
    }

    quint32 nextHopOf(const MIB_IPFORWARD_ROW2 &route)
    {
        return ntohl(route.NextHop.Ipv4.sin_addr.s_addr);
    }

    // 0.0.0.0/1 and 128.0.0.0/1, with which OpenVPN takes all traffic
    bool isHalfOfAll(const MIB_IPFORWARD_ROW2 &route)
    {
        return route.DestinationPrefix.PrefixLength == 1;
    }

    QString prefixOf(const MIB_IPFORWARD_ROW2 &route)
    {
        return QHostAddress(destinationOf(route)).toString() + '/' + QString::number(route.DestinationPrefix.PrefixLength);
    }

    // "route -p" keeps them here as "destination,mask,next hop,metric".
    QStringList persistentRoutes()
    {
        QSettings settings("HKEY_LOCAL_MACHINE\\SYSTEM\\CurrentControlSet\\Services\\Tcpip\\Parameters\\PersistentRoutes",
                           QSettings::NativeFormat);
        return settings.childKeys();
    }

    bool isPersistent(const MIB_IPFORWARD_ROW2 &route, const QStringList &persistent)
    {
        const int length = route.DestinationPrefix.PrefixLength;
        const quint32 mask = length == 0 ? 0 : 0xffffffffu << (32 - length);
        const QString start = QStringList({ QHostAddress(destinationOf(route)).toString(), QHostAddress(mask).toString(),
                                            QHostAddress(nextHopOf(route)).toString(), QString() }).join(',');
        for (const QString &entry : persistent) {
            if (entry.startsWith(start)) {
                return true;
            }
        }
        return false;
    }

    QSet<quint32> serversOf(const QString &configPath)
    {
        QSet<quint32> servers;
        QFile file(configPath);
        if (!file.open(QIODevice::ReadOnly)) {
            return servers;
        }
        // The service writes the values in quotes (serviceInput::openVpnConfig).
        static const QRegularExpression remote("^\\s*remote\\s+\"?(\\d+\\.\\d+\\.\\d+\\.\\d+)\"?(?=\\s|$)",
                                               QRegularExpression::MultilineOption);
        auto matches = remote.globalMatch(QString::fromUtf8(file.readAll()));
        while (matches.hasNext()) {
            const QHostAddress address(matches.next().captured(1));
            if (!address.isNull()) {
                servers.insert(address.toIPv4Address());
            }
        }
        return servers;
    }

    // One pass over the routes. Returns whether old routes may be on an adapter that is still in use.
    bool removeOnce(const QSet<quint32> &servers, const QStringList &persistent)
    {
        PMIB_IPFORWARD_TABLE2 table = nullptr;
        const DWORD error = GetIpForwardTable2(AF_INET, &table);
        if (error != NO_ERROR) {
            qWarning() << "OpenVpnLeftovers: cannot read the routes, error" << error;
            return false;
        }
        QList<MIB_IPFORWARD_ROW2> routes;
        for (ULONG i = 0; i < table->NumEntries; ++i) {
            const MIB_IPFORWARD_ROW2 &route = table->Table[i];
            // Windows' own routes of an adapter have no next hop, or another origin.
            if (route.Protocol == MIB_IPPROTO_NETMGMT && nextHopOf(route) != 0 && !isPersistent(route, persistent)) {
                routes.append(route);
            }
        }
        FreeMibTable(table);

        bool isInUse = false;
        QSet<QPair<ulong, quint32>> old; // adapter and next hop of an ended OpenVPN
        for (const MIB_IPFORWARD_ROW2 &route : routes) {
            if (isHalfOfAll(route)) {
                const Adapter adapter = adapterOf(route);
                isInUse = isInUse || adapter == Adapter::InUse;
                if (adapter == Adapter::Free) {
                    old.insert({ route.InterfaceIndex, nextHopOf(route) });
                }
            }
        }
        for (const MIB_IPFORWARD_ROW2 &route : routes) {
            const bool isToServer = route.DestinationPrefix.PrefixLength == 32 && servers.contains(destinationOf(route))
                    && adapterOf(route) == Adapter::Other;
            if (!isToServer && !old.contains({ route.InterfaceIndex, nextHopOf(route) })) {
                continue;
            }
            const DWORD result = DeleteIpForwardEntry2(&route);
            qDebug().noquote() << "OpenVpnLeftovers: old route" << (isToServer ? "to the server" : prefixOf(route))
                               << (result == NO_ERROR ? "removed" : "not removed, error " + QString::number(result));
        }
        return isInUse;
    }
}

void OpenVpnLeftovers::removeRoutes(const QString &configPath)
{
    if (AmneziaVpnWatch::isConnected()) {
        qDebug() << "OpenVpnLeftovers: AmneziaVPN is connected, nothing is removed";
        return;
    }
    const QSet<quint32> servers = serversOf(configPath);
    const QStringList persistent = persistentRoutes();
    for (int step = 0; step < waitSteps && removeOnce(servers, persistent); ++step) {
        Sleep(waitStepMs);
    }
}
