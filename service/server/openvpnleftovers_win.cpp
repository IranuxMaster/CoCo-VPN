#include "openvpnleftovers_win.h"

#include <WinSock2.h>
#include <WS2tcpip.h>
#include <iphlpapi.h>
#include <netioapi.h>

#include <QDebug>
#include <QFile>
#include <QHostAddress>
#include <QProcess>
#include <QRegularExpression>
#include <QSet>
#include <QStringList>

#include <optional>

#include "../client/platforms/windows/daemon/amneziavpnwatch.h"
#include "permanentroutes.h"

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

    // The routes that Windows sets again after a restart. No documented function tells them apart, and the registry list
    // "PersistentRoutes" lacks those made with "route -p ... if" or New-NetRoute. netsh knows all.
    // Returns its answer, or nothing when it gave none.
    std::optional<QString> permanentRoutes()
    {
        wchar_t folder[MAX_PATH];
        const UINT length = GetSystemDirectoryW(folder, MAX_PATH);
        if (length == 0 || length >= MAX_PATH) {
            return std::nullopt;
        }
        QProcess netsh;
        netsh.start(QString::fromWCharArray(folder) + "\\netsh.exe",
                    { "interface", "ipv4", "show", "route", "store=persistent" });
        if (!netsh.waitForFinished(5000) || netsh.exitStatus() != QProcess::NormalExit || netsh.exitCode() != 0) {
            netsh.kill();
            netsh.waitForFinished(1000);
            return std::nullopt;
        }
        return QString::fromLatin1(netsh.readAllStandardOutput());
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
    bool removeOnce(const QSet<quint32> &servers)
    {
        PMIB_IPFORWARD_TABLE2 table = nullptr;
        const DWORD error = GetIpForwardTable2(AF_INET, &table);
        if (error != NO_ERROR) {
            qWarning() << "OpenVpnLeftovers: cannot read the routes, error" << error;
            return false;
        }
        QList<MIB_IPFORWARD_ROW2> routes;
        for (ULONG i = 0; i < table->NumEntries; ++i) {
            // Windows' own routes of an adapter have no next hop, or another origin.
            if (table->Table[i].Protocol == MIB_IPPROTO_NETMGMT && nextHopOf(table->Table[i]) != 0) {
                routes.append(table->Table[i]);
            }
        }
        FreeMibTable(table);

        bool isInUse = false;
        QSet<QPair<ulong, quint32>> ended; // adapter and next hop of an OpenVPN that has ended
        for (const MIB_IPFORWARD_ROW2 &route : routes) {
            if (isHalfOfAll(route)) {
                const Adapter adapter = adapterOf(route);
                isInUse = isInUse || adapter == Adapter::InUse;
                if (adapter == Adapter::Free) {
                    ended.insert({ route.InterfaceIndex, nextHopOf(route) });
                }
            }
        }
        const auto isToServer = [&servers](const MIB_IPFORWARD_ROW2 &route) {
            return route.DestinationPrefix.PrefixLength == 32 && servers.contains(destinationOf(route))
                    && adapterOf(route) == Adapter::Other;
        };
        routes.removeIf([&](const MIB_IPFORWARD_ROW2 &route) {
            return !isToServer(route) && !ended.contains({ route.InterfaceIndex, nextHopOf(route) });
        });
        if (routes.isEmpty()) {
            return isInUse;
        }

        const std::optional<QString> permanent = permanentRoutes();
        for (const MIB_IPFORWARD_ROW2 &route : routes) {
            if (!permanent) {
                qWarning().noquote() << "OpenVpnLeftovers: old route" << (isToServer(route) ? "to the server" : prefixOf(route))
                                     << "not removed, netsh did not say whether it is permanent";
                continue;
            }
            if (PermanentRoutes::names(*permanent, prefixOf(route))) {
                continue;
            }
            const DWORD result = DeleteIpForwardEntry2(&route);
            qDebug().noquote() << "OpenVpnLeftovers: old route" << (isToServer(route) ? "to the server" : prefixOf(route))
                               << (result == NO_ERROR ? "removed" : "not removed, error " + QString::number(result));
        }
        return isInUse && permanent;
    }
}

void OpenVpnLeftovers::removeRoutes(const QString &configPath)
{
    if (AmneziaVpnWatch::isConnected()) {
        qDebug() << "OpenVpnLeftovers: AmneziaVPN is connected, nothing is removed";
        return;
    }
    const QSet<quint32> servers = serversOf(configPath);
    for (int step = 0; step < waitSteps && removeOnce(servers); ++step) {
        Sleep(waitStepMs);
    }
}
