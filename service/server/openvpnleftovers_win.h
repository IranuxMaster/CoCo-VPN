#ifndef OPENVPNLEFTOVERS_WIN_H
#define OPENVPNLEFTOVERS_WIN_H

#include <QString>

/**
 * An OpenVPN that was ended by force leaves its routes. Windows uses them again at the next connection, beside the new
 * ones, and the first pages then wait. Call this right before OpenVPN starts.
 *
 * Removes only routes that a program has set and that are gone after a restart of the computer anyway:
 * - on an OpenVPN adapter that nobody uses now: the pair that takes all traffic, and what has the same next hop
 * - on the other adapters: the route to exactly the server of this configuration, which OpenVPN then sets again.
 *   Only a server that the configuration names by its address.
 *
 * Does nothing while AmneziaVPN is connected.
 */
namespace OpenVpnLeftovers
{
    void removeRoutes(const QString &configPath);
}

#endif // OPENVPNLEFTOVERS_WIN_H
