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

    expandedStateContent: ColumnLayout {
        id: content

        anchors.top: parent.top
        anchors.left: parent.left
        anchors.right: parent.right

        spacing: 8

        onImplicitHeightChanged: {
            root.expandedHeight = content.implicitHeight + 32 + PageController.safeAreaBottomMargin
        }

        Header2TextType {
            Layout.fillWidth: true
            Layout.topMargin: 16
            Layout.rightMargin: 16
            Layout.leftMargin: 16

            text: {
                switch (root.identityState) {
                case "unknown": return qsTr("Confirm the server's identity")
                case "changed": return qsTr("The server's identity has changed")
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

            visible: root.identityState === "changed"
            text: qsTr("Accept this only if you reinstalled the server or replaced its SSH keys yourself. If you did not, do not continue: someone may be intercepting the connection.")
        }

        ParagraphTextType {
            Layout.fillWidth: true
            Layout.topMargin: 8
            Layout.rightMargin: 16
            Layout.leftMargin: 16

            visible: root.identityState !== "unknown"
            text: qsTr("Saved SSH host key fingerprint:")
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
            text: root.identityState === "changed" ? qsTr("New SSH host key fingerprint:")
                                                   : qsTr("The key of this server is not confirmed yet. Its SSH host key fingerprint is:")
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

            visible: root.identityState === "unknown" && root.identity.isSavedServer === true
            text: qsTr("This server is already in the app, but its key was never confirmed. On a network you do not trust, compare the fingerprint before you continue.")
        }

        ParagraphTextType {
            Layout.fillWidth: true
            Layout.topMargin: 8
            Layout.rightMargin: 16
            Layout.leftMargin: 16

            visible: root.isQuestion && !root.isConfirmingReplace
            text: qsTr("No password or key has been sent on this connection. To check the fingerprint, run this in the server's own console and compare:")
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

            visible: !root.isQuestion
            text: root.identityState === "carried" ? qsTr("Confirmed by webpack.ir. The server presents this key.")
                                                   : qsTr("The server presents this key.")
        }

        ParagraphTextType {
            Layout.fillWidth: true
            Layout.topMargin: 8
            Layout.rightMargin: 16
            Layout.leftMargin: 16

            visible: root.isConfirmingReplace
            text: qsTr("CoCo will trust the new key and send your password or key to this server on the next connection. Replace the saved key?")
        }

        BasicButtonType {
            Layout.fillWidth: true
            Layout.topMargin: 16
            Layout.rightMargin: 16
            Layout.leftMargin: 16

            visible: root.isQuestion
            enabled: !replaceDelay.running

            text: {
                if (root.identityState === "changed") {
                    return root.isConfirmingReplace ? qsTr("Replace") : qsTr("I replaced the key myself")
                }
                return qsTr("Trust this server")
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
