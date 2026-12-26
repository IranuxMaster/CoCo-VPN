#ifndef LOCALDNS_H
#define LOCALDNS_H

#include <QHostAddress>
#include <QList>
#include <QPair>
#include <QString>
#include <QStringList>

// The kill switch keeps the tunnel's DNS questions inside the tunnel, and a DNS server on the computer's own network (a
// home router) cannot be reached from there.
namespace localDns
{
    struct Network
    {
        QHostAddress address; // the computer's own address there
        int prefixLength = 0;
    };

    // The networks that the computer is connected to now.
    QList<Network> networks();

    // The pair without the servers on these networks: the other server of the pair takes their place, or else the
    // default pair. The servers that the user allowed for the kill switch stay.
    QPair<QString, QString> withoutLocalServers(const QPair<QString, QString> &dns, const QList<Network> &networks,
                                                const QPair<QString, QString> &defaultDns, const QStringList &allowedServers);

    // The servers without those that withoutLocalServers() has left on these networks because the user allowed them: they
    // are reached there, not through the tunnel.
    QStringList inTunnel(const QStringList &servers, const QList<Network> &networks, const QStringList &allowedServers);
}

#endif // LOCALDNS_H
