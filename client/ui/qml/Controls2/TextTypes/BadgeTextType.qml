import QtQuick

import Style 1.0

Text {
    // CoCo: names and messages can come from outside the app; the default format would read them as HTML.
    textFormat: Text.PlainText
    // Explicit alignment mirrors with the window; natural alignment does not.
    horizontalAlignment: Text.AlignLeft
    lineHeight: 10 + LanguageUiController.getLineHeightAppend()
    lineHeightMode: Text.FixedHeight

    color: AmneziaStyle.color.midnightBlack
    font.pixelSize: 11
    font.weight: Font.Medium
    font.family: AmneziaStyle.uiFontFamily

    wrapMode: Text.NoWrap
}
