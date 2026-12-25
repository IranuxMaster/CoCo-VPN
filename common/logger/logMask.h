#ifndef LOGMASK_H
#define LOGMASK_H

#include <QRegularExpression>
#include <QString>

namespace logMask
{
    // Removes ids, keys, share links and proxy logins from text written by other programs (xray, tun2socks) before it
    // goes to a log.
    // The Android copy is maskAccessData() in client/android/utils/src/main/kotlin/LogMask.kt: keep them the same.
    inline QString maskAccessData(QString text)
    {
        static const QString mask = QStringLiteral("***");
        static const QRegularExpression shareLink(QStringLiteral(R"(\b(vpn|vless|vmess|trojan|ss|ssd)://[^\s"']+)"),
                                                  QRegularExpression::CaseInsensitiveOption);
        static const QRegularExpression urlUser(QStringLiteral(R"((://)[^/\s"'@]+@)"));
        static const QRegularExpression uuid(
                QStringLiteral(R"(\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b)"),
                QRegularExpression::CaseInsensitiveOption);
        // Standard base64 of 32 bytes (WireGuard), then hex and URL-safe base64 of 16 bytes or more in one run.
        static const QRegularExpression base64Key(QStringLiteral(R"((?<![A-Za-z0-9+/])[A-Za-z0-9+/]{43}=)"));
        static const QRegularExpression longKey(QStringLiteral(R"((?<![A-Za-z0-9_-])[A-Za-z0-9_-]{32,}={0,2})"));

        text.replace(shareLink, QStringLiteral("\\1://") + mask);
        text.replace(urlUser, QStringLiteral("\\1") + mask + QLatin1Char('@'));
        text.replace(uuid, mask);
        text.replace(base64Key, mask);
        text.replace(longKey, mask);
        return text;
    }
}

#endif // LOGMASK_H
