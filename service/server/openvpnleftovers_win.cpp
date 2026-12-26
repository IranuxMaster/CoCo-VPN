#include "openvpnleftovers_win.h"

#include <WinSock2.h>
#include <WS2tcpip.h>
#include <iphlpapi.h>
#include <netioapi.h>

#include <QDebug>
#include <QString>

namespace
{
    // The adapter needs a moment to be free after its OpenVPN has ended.
    constexpr int waitStepMs = 100;
    constexpr int waitSteps = 10;

    enum class Adapter { NotOpenVpn, InUse, Free };

    // Another VPN app can share this driver, and while its OpenVPN runs the adapter is connected.
    Adapter adapterOf(const MIB_IPFORWARD_ROW2 &route)
    {
        MIB_IF_ROW2 adapter = {};
        adapter.InterfaceLuid = route.InterfaceLuid;
        if (GetIfEntry2(&adapter) != NO_ERROR
            || !QString::fromWCharArray(adapter.Description).startsWith("TAP-Windows Adapter")) {
            return Adapter::NotOpenVpn;
        }
        return adapter.MediaConnectState == MediaConnectStateDisconnected ? Adapter::Free : Adapter::InUse;
    }

    // Set by a program and with a next hop. Windows' own routes of an adapter are neither.
    bool isSetByProgram(const MIB_IPFORWARD_ROW2 &route)
    {
        return route.Protocol == MIB_IPPROTO_NETMGMT && route.NextHop.Ipv4.sin_addr.s_addr != INADDR_ANY;
    }
}

void OpenVpnLeftovers::removeRoutes()
{
    int removed = 0;
    int failed = 0;
    int inUse = 0;
    for (int step = 0; step < waitSteps; ++step) {
        if (step > 0) {
            Sleep(waitStepMs);
        }
        PMIB_IPFORWARD_TABLE2 routes = nullptr;
        const DWORD error = GetIpForwardTable2(AF_INET, &routes);
        if (error != NO_ERROR) {
            qWarning() << "OpenVpnLeftovers: cannot read the routes, error" << error;
            return;
        }
        failed = 0;
        inUse = 0;
        for (ULONG i = 0; i < routes->NumEntries; ++i) {
            const MIB_IPFORWARD_ROW2 &route = routes->Table[i];
            if (!isSetByProgram(route)) {
                continue;
            }
            const Adapter adapter = adapterOf(route);
            if (adapter == Adapter::InUse) {
                ++inUse;
            } else if (adapter == Adapter::Free) {
                ++(DeleteIpForwardEntry2(&route) == NO_ERROR ? removed : failed);
            }
        }
        FreeMibTable(routes);
        if (inUse == 0) {
            break;
        }
    }
    if (removed || failed || inUse) {
        qDebug() << "OpenVpnLeftovers: old routes removed:" << removed << "not removed:" << failed
                 << "on an adapter in use:" << inUse;
    }
}
