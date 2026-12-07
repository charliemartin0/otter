// Otter splash: graphite, the raft mark, one thin copper line.
// The stage property is driven by the splash engine (0..6).
import QtQuick 2.15

Rectangle {
    id: root
    color: "#101417"

    property int stage

    Image {
        id: mark
        anchors.centerIn: parent
        source: "images/otter-mark.png"
        sourceSize.width: 120
        sourceSize.height: 120
        fillMode: Image.PreserveAspectFit
        asynchronous: false
        opacity: 0

        NumberAnimation on opacity {
            to: 1
            duration: 450
            easing.type: Easing.OutCubic
            running: true
        }
    }

    Rectangle {
        id: track
        anchors {
            top: mark.bottom
            topMargin: 40
            horizontalCenter: parent.horizontalCenter
        }
        width: 168
        height: 2
        radius: 1
        color: "#232B31"

        Rectangle {
            height: parent.height
            radius: parent.radius
            color: "#C98A5E"
            width: Math.round(track.width * Math.min(Math.max(root.stage, 0), 6) / 6)
            opacity: root.stage >= 6 ? 0 : 1

            Behavior on width {
                NumberAnimation {
                    duration: 260
                    easing.type: Easing.OutCubic
                }
            }

            Behavior on opacity {
                NumberAnimation {
                    duration: 400
                }
            }
        }
    }

    Text {
        anchors {
            bottom: parent.bottom
            bottomMargin: 48
            horizontalCenter: parent.horizontalCenter
        }
        text: "otter"
        color: "#4A565E"
        font.family: "Inter"
        font.pixelSize: 15
        font.weight: Font.Medium
        font.letterSpacing: -0.3
    }
}
