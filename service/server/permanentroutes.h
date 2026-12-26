#ifndef PERMANENTROUTES_H
#define PERMANENTROUTES_H

#include <QRegularExpression>
#include <QString>

namespace PermanentRoutes
{
    // Whether netsh's list of permanent routes names this prefix ("10.0.0.0/8"). The words, columns and marks around it
    // depend on the language of Windows, so the prefix counts wherever it stands: better one old route too many than one
    // of the user's own routes removed.
    inline bool names(const QString &netshAnswer, const QString &prefix)
    {
        const QRegularExpression whole("(?<![0-9.])" + QRegularExpression::escape(prefix) + "(?![0-9])");
        return netshAnswer.contains(whole);
    }
}

#endif // PERMANENTROUTES_H
