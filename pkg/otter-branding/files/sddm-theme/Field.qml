// One text field for the Otter login card: 44px, 8px radius, a copper border
// when it holds focus, Inter inside.
import QtQuick

Rectangle {
    id: field

    property string placeholder: ""
    property alias text: input.text
    property alias echoMode: input.echoMode
    property alias textInput: input
    signal accepted()

    height: 44
    radius: 8
    color: "#101417"
    border.width: 1
    border.color: input.activeFocus ? "#C98A5E" : "#232B31"

    TextInput {
        id: input
        anchors.fill: parent
        anchors.leftMargin: 14
        anchors.rightMargin: 14
        verticalAlignment: TextInput.AlignVCenter
        color: "#E9ECEE"
        font.family: "Inter"
        font.pixelSize: 15
        selectionColor: "#2A343B"
        selectedTextColor: "#E9ECEE"

        Keys.onReturnPressed: field.accepted()
        Keys.onEnterPressed: field.accepted()
    }

    Text {
        anchors.verticalCenter: parent.verticalCenter
        x: 14
        visible: input.text.length === 0
        color: "#79858C"
        font.family: "Inter"
        font.pixelSize: 15
        text: field.placeholder
    }
}
