import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

import Style 1.0

import "../Controls2"
import "../Controls2/TextTypes"

import "../Config"

// Shows a server's SSH host key and asks before it is trusted (SshTrustController).
DrawerType2 {
    id: root

    property var identity: ({})
    // The second step of replacing a saved key.
    property bool isConfirmingReplace: false
    property bool isAnswered: false
    // Drawers close when the window loses focus, which it does when the user goes to compare the key.
    property bool reopenWhenActive: false

    readonly property string identityState: identity.state || ""
    readonly property bool isQuestion: identityState === "unknown" || identityState === "changed"

    function show(newIdentity) {
        if (root.isOpened || root.reopenWhenActive) {
            return
        }
        root.identity = newIdentity
        root.isConfirmingReplace = false
        root.isAnswered = false
        root.openTriggered()
    }

    function fingerprintText(fingerprint, type) {
        return "SHA256:" + fingerprint + (type ? " (" + type + ")" : "")
    }

    onAboutToShow: {
        PageController.showBusyIndicator(false)
    }

    onAboutToHide: {
        if (root.isAnswered) {
            return
        }
        if (root.isQuestion && Qt.application.state !== Qt.ApplicationActive) {
            root.reopenWhenActive = true
            return
        }
        SshTrustController.dismiss()
    }

    Connections {
        target: Qt.application

        function onStateChanged() {
            if (root.reopenWhenActive && Qt.application.state === Qt.ApplicationActive) {
                root.reopenWhenActive = false
                root.openTriggered()
            }
        }
    }

    // Keeps the second tap of a double tap from landing on "Replace", which takes the same place.
    Timer {
        id: replaceDelay
        interval: 1000
    }

    component CodeText: Text {
        // Keys, addresses and commands read left to right in every language.
        LayoutMirroring.enabled: false

        Layout.fillWidth: true
        Layout.leftMargin: 16
        Layout.rightMargin: 16

        horizontalAlignment: Text.AlignLeft
        textFormat: Text.PlainText
        wrapMode: Text.WrapAnywhere

        color: AmneziaStyle.color.paleGray
        font.pixelSize: 14
        font.family: Qt.platform.os === "windows" ? "Consolas" : "monospace"
    }

    expandedStateContent: Item {
        id: container

        // On a small screen the text scrolls: its first sentence and the buttons are always in view.
        readonly property real bottomSpace: 32 + PageController.safeAreaBottomMargin
        implicitHeight: Math.min(content.implicitHeight + buttons.implicitHeight,
                                 root.height - 16 - PageController.safeAreaTopMargin - container.bottomSpace)

        onImplicitHeightChanged: {
            root.expandedHeight = container.implicitHeight + container.bottomSpace
        }

        Connections {
            target: root

            function onAboutToShow() {
                flickable.contentY = 0
            }

            function onIsConfirmingReplaceChanged() {
                flickable.contentY = 0
            }
        }

        FlickableType {
            id: flickable

            anchors.top: parent.top
            anchors.bottom: buttons.top
            contentHeight: content.implicitHeight

            ColumnLayout {
                id: content

                anchors.top: parent.top
                anchors.left: parent.left
                anchors.right: parent.right

                spacing: 8

                Header2TextType {
                    Layout.fillWidth: true
                    Layout.topMargin: 16
                    Layout.rightMargin: 16
                    Layout.leftMargin: 16

                    text: {
                        switch (root.identityState) {
                        case "unknown": return qsTr("Is this your server?")
                        case "changed": return qsTr("The code of this server has changed")
                        default: return qsTr("Server identity")
                        }
                    }
                }

                CodeText {
                    text: root.identity.hostPort || ""
                    color: AmneziaStyle.color.mutedGray
                }

                ParagraphTextType {
                    Layout.fillWidth: true
                    Layout.topMargin: 8
                    Layout.rightMargin: 16
                    Layout.leftMargin: 16

                    // What to do comes first, the code to compare after it.
                    visible: root.isQuestion && !root.isConfirmingReplace
                    text: {
                        if (root.identityState === "changed") {
                            return qsTr("Did you reinstall or rebuild this server? Then a new code is normal and you can save it. If you did not, do not continue. Check with your server provider first: another computer may be answering in place of your server.")
                        }
                        return root.identity.isSavedServer === true
                                ? qsTr("This server is already in the app, but its code has never been checked. Compare the code below with the one in your provider's panel or console. If they are the same, continue. If you cannot compare them, you continue at your own risk: another computer may be answering in place of your server.")
                                : qsTr("If you just created this server, compare the code below with the one in your provider's panel or console. If they are the same, continue. If you cannot compare them, you continue at your own risk: another computer may be answering in place of your server.")
                    }
                }

                ParagraphTextType {
                    Layout.fillWidth: true
                    Layout.topMargin: 8
                    Layout.rightMargin: 16
                    Layout.leftMargin: 16

                    visible: root.identityState !== "unknown"
                    text: qsTr("Saved code (SSH host key fingerprint):")
                }

                CodeText {
                    visible: root.identityState !== "unknown"
                    text: root.fingerprintText(root.identity.savedFingerprint, root.identity.savedType)
                }

                ParagraphTextType {
                    Layout.fillWidth: true
                    Layout.topMargin: 8
                    Layout.rightMargin: 16
                    Layout.leftMargin: 16

                    visible: root.isQuestion
                    text: root.identityState === "changed" ? qsTr("New code (SSH host key fingerprint):")
                                                           : qsTr("Code of this server (SSH host key fingerprint):")
                }

                CodeText {
                    visible: root.isQuestion
                    text: root.fingerprintText(root.identity.newFingerprint, root.identity.newType)
                }

                ParagraphTextType {
                    Layout.fillWidth: true
                    Layout.topMargin: 8
                    Layout.rightMargin: 16
                    Layout.leftMargin: 16

                    visible: root.isQuestion && !root.isConfirmingReplace
                    text: qsTr("Second way to check: run this command in the server's own console. One of the lines it prints must contain the same code:")
                }

                CodeText {
                    visible: root.isQuestion && !root.isConfirmingReplace
                    text: "for f in /etc/ssh/ssh_host_*_key.pub; do ssh-keygen -lf $f; done"
                }

                ParagraphTextType {
                    Layout.fillWidth: true
                    Layout.topMargin: 8
                    Layout.rightMargin: 16
                    Layout.leftMargin: 16

                    visible: root.isQuestion && !root.isConfirmingReplace
                    text: qsTr("Your password or key has not been sent on this connection.")
                }

                ParagraphTextType {
                    Layout.fillWidth: true
                    Layout.topMargin: 8
                    Layout.rightMargin: 16
                    Layout.leftMargin: 16

                    visible: !root.isQuestion
                    text: root.identityState === "carried" ? qsTr("Confirmed by webpack.ir. The server shows the same code.")
                                                           : qsTr("The server shows the same code.")
                }

                ParagraphTextType {
                    Layout.fillWidth: true
                    Layout.topMargin: 8
                    Layout.rightMargin: 16
                    Layout.leftMargin: 16

                    visible: root.isConfirmingReplace
                    text: qsTr("CoCo will trust the new code and send your password or key to this server on the next connection. Replace the saved code?")
                }
            }
        }

        ColumnLayout {
            id: buttons

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom

            spacing: 8

            BasicButtonType {
                Layout.fillWidth: true
                Layout.topMargin: 16
                Layout.rightMargin: 16
                Layout.leftMargin: 16

                visible: root.isQuestion
                enabled: !replaceDelay.running

                text: {
                    if (root.identityState === "changed") {
                        return root.isConfirmingReplace ? qsTr("Replace") : qsTr("Yes, I reinstalled this server")
                    }
                    return root.identity.isSavedServer === true ? qsTr("Continue with this server") : qsTr("Add this server")
                }

                clickedFunc: function() {
                    if (root.identityState === "changed" && !root.isConfirmingReplace) {
                        replaceDelay.start()
                        root.isConfirmingReplace = true
                        return
                    }
                    root.isAnswered = true
                    root.closeTriggered()
                    SshTrustController.accept(root.identity.hostPort, root.identity.newFingerprint)
                }
            }

            BasicButtonType {
                Layout.fillWidth: true
                Layout.rightMargin: 16
                Layout.leftMargin: 16

                defaultColor: AmneziaStyle.color.transparent
                hoveredColor: AmneziaStyle.color.translucentWhite
                pressedColor: AmneziaStyle.color.sheerWhite
                disabledColor: AmneziaStyle.color.mutedGray
                textColor: AmneziaStyle.color.paleGray
                borderWidth: 1

                text: root.isQuestion ? qsTr("Cancel") : qsTr("Close")

                clickedFunc: function() {
                    root.closeTriggered()
                }
            }
        }
    }
}
