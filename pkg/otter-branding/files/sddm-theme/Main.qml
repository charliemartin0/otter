// Otter login screen. Our own code, small enough to audit in one sitting:
// a full-bleed painting from the shipped set, a 45% scrim, one 360px card,
// Inter, and a copper focus ring. No third-party theme code runs here.
import QtQuick
import "backgrounds.js" as Wallpapers

Rectangle {
    id: root

    width: 1600
    height: 900
    color: "#101417"

    readonly property string artwork: Wallpapers.list.length > 0
        ? Wallpapers.list[Math.floor(Math.random() * Wallpapers.list.length)]
        : ""
    // A fresh install has no last user yet, so the card falls back to asking
    // for a name instead of presenting a password box for nobody.
    readonly property bool askName: userModel.lastUser.length === 0
    property string message: ""
    property bool busy: false
    property int sessionIndex: sessionModel.lastIndex

    Image {
        id: backdrop
        anchors.fill: parent
        source: root.artwork
        fillMode: Image.PreserveAspectCrop
        asynchronous: false
        cache: false
    }

    Rectangle {
        anchors.fill: parent
        color: "#000000"
        opacity: 0.45
    }

    Column {
        anchors {
            top: parent.top
            topMargin: 72
            horizontalCenter: parent.horizontalCenter
        }
        spacing: 6

        Text {
            id: clock
            anchors.horizontalCenter: parent.horizontalCenter
            color: "#E9ECEE"
            font.family: "Inter"
            font.pixelSize: 56
            font.weight: Font.Light
            text: Qt.formatDateTime(new Date(), "HH:mm")

            Timer {
                interval: 10000
                running: true
                repeat: true
                onTriggered: clock.text = Qt.formatDateTime(new Date(), "HH:mm")
            }
        }

        Text {
            anchors.horizontalCenter: parent.horizontalCenter
            color: "#9AA6AD"
            font.family: "Inter"
            font.pixelSize: 14
            text: Qt.formatDateTime(new Date(), "dddd d MMMM")
        }
    }

    Rectangle {
        id: card
        width: 360
        height: content.implicitHeight + 64
        anchors.centerIn: parent
        radius: 16
        color: Qt.rgba(20 / 255, 24 / 255, 27 / 255, 0.88)
        border.width: 1
        border.color: "#232B31"

        Column {
            id: content
            anchors {
                left: parent.left
                right: parent.right
                top: parent.top
                topMargin: 32
                leftMargin: 32
                rightMargin: 32
            }
            spacing: 18

            Rectangle {
                anchors.horizontalCenter: parent.horizontalCenter
                width: 64
                height: 64
                radius: 32
                color: "#1D2429"
                border.width: 1
                border.color: "#2A343B"

                Image {
                    anchors.centerIn: parent
                    width: 30
                    height: 30
                    source: "images/otter-mark.png"
                    fillMode: Image.PreserveAspectFit
                }
            }

            Text {
                width: parent.width
                horizontalAlignment: Text.AlignHCenter
                color: "#E9ECEE"
                font.family: "Inter"
                font.pixelSize: 20
                font.weight: Font.DemiBold
                text: root.askName ? "Otter" : userModel.lastUser
                elide: Text.ElideRight
            }

            Field {
                id: nameField
                width: parent.width
                visible: root.askName
                placeholder: "User name"
            }

            Field {
                id: passwordField
                width: parent.width
                placeholder: "Password"
                echoMode: TextInput.Password
                onAccepted: root.login()
            }

            Text {
                width: parent.width
                color: "#C4796F"
                font.family: "Inter"
                font.pixelSize: 13
                wrapMode: Text.WordWrap
                text: root.message
                visible: root.message.length > 0
            }

            Rectangle {
                id: signIn
                width: parent.width
                height: 40
                radius: 8
                color: buttonArea.containsMouse ? "#242C32" : "#1D2429"
                border.width: 1
                border.color: "#2A343B"

                Text {
                    anchors.centerIn: parent
                    color: root.busy ? "#79858C" : "#E9ECEE"
                    font.family: "Inter"
                    font.pixelSize: 14
                    font.weight: Font.Medium
                    text: root.busy ? "Signing in…" : "Sign in"
                }

                MouseArea {
                    id: buttonArea
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: root.login()
                }
            }

            Item {
                width: parent.width
                height: 20

                Row {
                    anchors.left: parent.left
                    anchors.verticalCenter: parent.verticalCenter
                    spacing: 16

                    Item {
                        width: 132
                        height: 20

                        ListView {
                            id: sessionList
                            anchors.fill: parent
                            model: sessionModel
                            currentIndex: root.sessionIndex
                            interactive: false
                            clip: true

                            delegate: Text {
                                x: 0
                                y: 0
                                visible: index === root.sessionIndex
                                color: sessionArea.containsMouse ? "#E9ECEE" : "#9AA6AD"
                                font.family: "Inter"
                                font.pixelSize: 13
                                text: name
                            }
                        }

                        MouseArea {
                            id: sessionArea
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: {
                                if (sessionList.count > 1)
                                    root.sessionIndex = (root.sessionIndex + 1) % sessionList.count
                            }
                        }
                    }

                    Item { width: 1; height: 1 }

                    Text {
                        anchors.verticalCenter: parent.verticalCenter
                        color: powerArea.containsMouse ? "#E9ECEE" : "#9AA6AD"
                        font.family: "Inter"
                        font.pixelSize: 13
                        text: "Shut down"
                        visible: sddm.canPowerOff

                        MouseArea {
                            id: powerArea
                            anchors.fill: parent
                            anchors.margins: -6
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: sddm.powerOff()
                        }
                    }
                }
            }
        }
    }

    Component.onCompleted: passwordField.textInput.forceActiveFocus()

    function login() {
        if (root.busy)
            return
        var user = root.askName ? nameField.text : userModel.lastUser
        if (user.length === 0 || passwordField.text.length === 0) {
            root.message = "Enter a user name and password"
            return
        }
        root.busy = true
        root.message = ""
        sddm.login(user, passwordField.text, root.sessionIndex)
    }

    Connections {
        target: sddm

        function onLoginFailed(reason) {
            root.busy = false
            root.message = reason && reason.length > 0 ? reason : "Wrong password, try again"
            passwordField.text = ""
            passwordField.textInput.forceActiveFocus()
        }

        function onLoginSucceeded() {
            root.message = ""
        }

        function onInformationMessage(message) {
            root.message = message
        }
    }
}
