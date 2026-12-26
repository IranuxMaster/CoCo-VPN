import QtQuick
import QtQuick.Layouts

import Style 1.0

import "../Controls2"

ColumnLayout {
    id: root

    visible: ConnectionController.isTrafficBlocked
    spacing: 8

    WarningType {
        Layout.fillWidth: true

        textString: qsTr("Your internet is blocked now, because the VPN connection was lost or failed and KillSwitch is on. Connect again, or disconnect to use the internet without the VPN.")
        iconPath: "qrc:/images/controls/alert-circle.svg"
    }

    WarningType {
        objectName: "trafficBlockedCause"

        Layout.fillWidth: true

        visible: ConnectionController.isBesideAmneziaVpn
        textString: qsTr("Likely cause: AmneziaVPN is connected at the same time.")
        iconPath: "qrc:/images/controls/alert-circle.svg"
    }

    BasicButtonType {
        id: disconnectButton
        objectName: "trafficBlockedDisconnectButton"

        Layout.fillWidth: true

        text: qsTr("Disconnect and unblock the internet")

        Keys.onEnterPressed: this.clicked()
        Keys.onReturnPressed: this.clicked()

        onClicked: {
            ConnectionController.closeConnection()
        }
    }
}
