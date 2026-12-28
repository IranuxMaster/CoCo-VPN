#ifndef PERMANENTROUTES_H
#define PERMANENTROUTES_H

#include <QRegularExpression>
#include <QString>

namespace PermanentRoutes
{
    enum class Answer { Permanent, NotPermanent, Unknown };

    // Whether a list of routes from netsh names this prefix ("10.0.0.0/8"). The words, columns and marks around it
    // depend on the language of Windows, so the prefix counts wherever it stands: better one old route too many than one
    // of the user's own routes removed.
    inline bool names(const QString &list, const QString &prefix)
    {
        const QRegularExpression whole("(?<![0-9.])" + QRegularExpression::escape(prefix) + "(?![0-9])");
        return list.contains(whole);
    }

    // What netsh's lists say about a route that Windows uses now. When the active list does not name it, netsh writes
    // prefixes in another way than we do, and its absence from the permanent list means nothing.
    inline Answer ask(const QString &activeList, const QString &permanentList, const QString &prefix)
    {
        if (names(permanentList, prefix)) {
            return Answer::Permanent;
        }
        return names(activeList, prefix) ? Answer::NotPermanent : Answer::Unknown;
    }
}

#endif // PERMANENTROUTES_H
