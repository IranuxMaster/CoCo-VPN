#ifndef WEBSITELINKSPOLICY_H
#define WEBSITELINKSPOLICY_H

#include <QRegularExpression>
#include <QString>

#include "core/utils/appUiConfig.h"

// CoCo: links to the CoCo website, in the app and in the files and texts it shares, are there only if the build sets
// CLIENT_ENABLE_WEBSITE_LINKS (client/cmake/branding/common.cmake).
namespace websiteLinksPolicy
{

constexpr bool isEnabled = CLIENT_ENABLE_WEBSITE_LINKS != 0;

// Shared texts mark what needs the website: <!--website-->...<!--/website-->. Keeps or removes those parts, and always
// removes the marks. Only for CoCo's own texts, never for what the user wrote.
inline QString resolve(const QString &text, bool enabled = isEnabled)
{
    static const QRegularExpression part(QStringLiteral("<!--website-->(.*?)<!--/website-->"),
                                         QRegularExpression::DotMatchesEverythingOption);
    QString result = text;
    return result.replace(part, enabled ? QStringLiteral("\\1") : QString());
}

} // namespace websiteLinksPolicy

#endif // WEBSITELINKSPOLICY_H
