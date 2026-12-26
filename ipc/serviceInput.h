#ifndef SERVICEINPUT_H
#define SERVICEINPUT_H

#include <QByteArray>
#include <QString>

// CoCo: checks of the settings that the app hands to the background service. Only Qt Core and Network, so that the service, the app
// and the unit tests share them.
namespace serviceInput
{
    struct Result
    {
        QByteArray text;    // what to use; empty when the input is refused
        QString refusedFor; // why the input is refused: the name of an option or a fixed text, nothing else of the input

        bool isAccepted() const
        {
            return refusedFor.isEmpty();
        }
    };

    // Reads an OpenVPN profile as OpenVPN does and writes it again in one plain form. Options that only concern the
    // system of the profile's author are left out; an option that is not in the list of known ones refuses the profile.
    Result openVpnConfig(const QString &config);

    // The XRay configuration for the service: only known parts, the service's own logging, no names of files.
    Result xrayConfig(const QString &config);

    // True when the text can stand in a line of the tunnel's settings without starting another one.
    bool isTunnelValue(const QString &value);
}

#endif // SERVICEINPUT_H
