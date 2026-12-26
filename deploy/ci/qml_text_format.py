#!/usr/bin/env python3
"""Checks that the app's pages show text as plain text, unless the text is the app's own.

    qml_text_format.py [--self-test]

Qt guesses the format of a Text element that does not name one. Every element therefore names it, and every place that
does not use plain text is listed here with the reason. A new page with rich text fails until it is added.
Qt's own controls (a tooltip, a menu item, a button) guess too and have no format to set. Their text must be fixed, or
they must draw it with an element of their own (contentItem). The same holds for the app's components made of such a
control without a contentItem.
"""
import re
import sys
from collections import Counter
from pathlib import Path

QML = Path(__file__).resolve().parents[2] / "client" / "ui" / "qml"

# file, format and how often it stands there; why its text cannot come from outside the app
ALLOWED = {
    ("Controls2/BaseHeaderType.qml", "RichText"): (1, "a link that the page itself passes"),
    ("Controls2/PopupType.qml", "StyledText"): (1, "only PageController's own link to an error's page, and no other tag"),
    ("Pages2/PageServiceSftpSettings.qml", "RichText"): (1, "fixed text with links"),
    ("Pages2/PageServiceTorWebsiteSettings.qml", "RichText"): (1, "fixed text with a link"),
    ("Pages2/PageSetupWizardProtocolSettings.qml", "MarkdownText"): (1, "the app's description of a method"),
    ("Pages2/PageSetupWizardViewConfig.qml", "RichText"): (1, "the app's warning; lines of the file are escaped in "
                                                              "ImportController::checkForMaliciousStrings"),
    ("Pages2/PageWebpackShop.qml", "RichText"): (1, "fixed text with a link"),
    ("Components/TermsAndPrivacyText.qml", "RichText"): (1, "fixed text with links"),
    # Pages of Amnezia's subscriptions, which cannot be opened (CLIENT_ENABLE_AMNEZIA_API is 0)
    ("Pages2/PageSettingsApiServerInfo.qml", "RichText"): (1, "off in CoCo"),
    ("Pages2/PageSettingsNewsDetail.qml", "RichText"): (1, "off in CoCo"),
    ("Pages2/PageSetupWizardApiPremiumInfo.qml", "StyledText"): (1, "off in CoCo"),
    ("Pages2/PageSetupWizardApiServicesList.qml", "RichText"): (1, "off in CoCo"),
}
ELEMENT = re.compile(r"(?<![\w.])(Text|TextEdit|TextArea|Label)\s*\{")
CONTROLS = (r"ToolTip|Menu|MenuItem|MenuBarItem|Action|GroupBox|Dialog|CheckBox|RadioButton|Switch|"
            r"(?:Abstract|Delay|Round|Tab|Tool)?Button|(?:Check|Item|Radio|Swipe|Switch)Delegate")
FIXED = r'(?:qsTr\(\s*" *"\s*\)|" *")[ \t]*(?:$|[;})]|\n(?!\s*[-+?.*|&\[(]))'  # one string, after without_comments
FORMAT = re.compile(r"\b(AutoText|RichText|StyledText|MarkdownText)\b")


def without_comments(source: str) -> str:
    """The same text with comments and strings blanked, so that braces and names in them do not count."""
    def blank(match):
        if match.group()[0] in "\"'":
            return '"' + " " * (len(match.group()) - 2) + '"'
        return re.sub(r"[^\n]", " ", match.group())

    return re.sub(r'"(?:\\.|[^"\\\n])*"|\'(?:\\.|[^\'\\\n])*\'|//[^\n]*|/\*.*?\*/', blank, source, flags=re.S)


def own_properties(source: str, start: int) -> str:
    """What stands directly in the element whose brace is before start, without the elements inside it."""
    depth, own = 1, []
    for char in source[start:]:
        depth += (char == "{") - (char == "}")
        if depth == 0:
            break
        if depth == 1:
            own.append(char)
    return "".join(own)


def is_bare_control(source: str) -> bool:
    """Whether the file is a component made of one of Qt's controls that still draws its text by itself."""
    source = without_comments(source)
    root = re.search(r"(\w+)\s*\{", source)
    return bool(re.fullmatch(CONTROLS, root.group(1))) and not re.search(r"\bcontentItem\s*:", own_properties(source, root.end()))


def problems(name: str, source: str, components: list = ()) -> list:
    """components: the names of the app's components that is_bare_control finds."""
    source = without_comments(source)
    found = []
    for element in ELEMENT.finditer(source):
        if not re.search(r"\btextFormat\s*:", own_properties(source, element.end())):
            line = source.count("\n", 0, element.start()) + 1
            found.append(f"{name}:{line}: {element.group(1)} without textFormat")
    for control in re.finditer(rf"(?<![\w.])({'|'.join([CONTROLS, *components])})\s*\{{", source):
        own = own_properties(source, control.end())
        if re.search(r"\bcontentItem\s*:", own):
            continue
        text = re.search(r"(?<![\w.])(?:text|title)\s*:\s*", own)
        if text and not re.match(FIXED, own[text.end():]):
            line = source.count("\n", 0, control.start()) + 1
            found.append(f"{name}:{line}: {control.group(1)} with a text that is not fixed and without its own contentItem")
    for tip in re.finditer(r"\bToolTip\s*\.\s*(?:text\s*[:=]|show\s*\()\s*", source):
        if not re.match(FIXED, source[tip.end():]):
            found.append(f"{name}:{source.count(chr(10), 0, tip.start()) + 1}: a tooltip's text is not fixed")
    for text_format, count in Counter(FORMAT.findall(source)).items():
        allowed = ALLOWED.get((name, text_format), (0, ""))[0]
        if count != allowed:
            found.append(f"{name}: {text_format} stands here {count} times, allowed: {allowed}")
    return found


def self_test():
    assert problems("a.qml", "Text { text: name }") == ["a.qml:1: Text without textFormat"]
    assert problems("a.qml", "contentItem: Label {\n Item { textFormat: Text.PlainText } }")
    assert problems("a.qml", "Text { textFormat: Text.RichText }")
    assert problems("a.qml", "ParagraphTextType { textFormat: Text.AutoText }")
    assert problems("Pages2/PageWebpackShop.qml", "X { a: Text.RichText; b: Text.RichText }")
    assert not problems("a.qml", 'Text { text: "}" // Text.RichText {\n textFormat: Text.PlainText }')
    assert not problems("a.qml", "ParagraphTextType { text: name }")
    for control in ("ToolTip", "MenuItem", "Button", "CheckBox", "ItemDelegate"):
        assert problems("a.qml", f"Item {{ {control} {{ text: name }} }}"), control
        assert problems("a.qml", f"Item {{ {control} {{\n text: qsTr(\"Name\")\n + name }} }}"), control
        assert is_bare_control(f"import QtQuick\n{control} {{ id: root; Text {{ contentItem: x }} }}"), control
        assert not is_bare_control(f"{control} {{ contentItem: ParagraphTextType {{ text: name }} }}"), control
        assert not problems("a.qml", f"Item {{ {control} {{ text: qsTr(\"Name\") }} }}"), control
        assert not problems("a.qml", f"{control} {{ contentItem: ParagraphTextType {{ text: name }} }}"), control
    assert problems("a.qml", "Item { CardType { text: name } }", ["CardType"])
    assert not problems("a.qml", 'Item { CardType { text: "UDP" } }', ["CardType"])
    assert problems("a.qml", "Item { ToolTip.text: name }")
    assert problems("a.qml", "Item { onClicked: ToolTip.show(name) }")
    assert problems("a.qml", 'Item { ToolTip.text: qsTr("Name: %1").arg(name) }')
    assert not problems("a.qml", 'Item {\n ToolTip.text: qsTr("Name")\n ToolTip.delay: 500 }')


def main() -> int:
    self_test()
    if sys.argv[1:] == ["--self-test"]:
        return 0
    files = {file: file.read_text(encoding="utf-8") for file in sorted(QML.rglob("*.qml"))}
    components = [file.stem for file, source in files.items() if is_bare_control(source)]
    found = [problem for file, source in files.items()
             for problem in problems(file.relative_to(QML).as_posix(), source, components)]
    found += [f"{name}: listed for {text_format}, but not found; remove it from the list" for name, text_format in ALLOWED
              if not re.search(rf"\b{text_format}\b", without_comments(files[QML / name]))]
    if found:
        print("\n".join(found))
        print("Use Text.PlainText. If the text is the app's own and needs a format, add it to ALLOWED in this script.")
        return 1
    print(f"ok   {len(files)} QML files show text from outside the app as plain text")
    return 0


if __name__ == "__main__":
    sys.exit(main())
