#ifndef TUNNELSETTINGS_H
#define TUNNELSETTINGS_H

#include <QByteArray>
#include <QString>

// The settings that the background service on Windows gives to the tunnel service, and how the two find each other.
// Only the format is here; the memory they share is in platforms/windows/daemon/tunnelsettingssection.
namespace tunnelSettings
{
    constexpr qsizetype maxSize = 64 * 1024;

    QString createId();
    bool isValidId(const QString &id);

    QString serviceCommand(const QString &executable, const QString &id);

    // Both return an empty value for settings that no tunnel can start with.
    QByteArray pack(const QString &settings);
    QString unpack(const QByteArray &data); // the data may be longer than what was packed
}

#endif // TUNNELSETTINGS_H
