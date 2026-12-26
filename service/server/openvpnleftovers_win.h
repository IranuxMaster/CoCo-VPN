#ifndef OPENVPNLEFTOVERS_WIN_H
#define OPENVPNLEFTOVERS_WIN_H

/**
 * Removes the routes that an OpenVPN which was ended by force left on its adapter. Windows uses them again beside the
 * new ones at the next connection, and the first pages then wait. Call it right before OpenVPN starts.
 */
namespace OpenVpnLeftovers
{
    void removeRoutes();
}

#endif // OPENVPNLEFTOVERS_WIN_H
