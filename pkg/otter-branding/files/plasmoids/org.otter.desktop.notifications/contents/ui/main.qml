import QtQuick
import org.kde.plasma.plasmoid
import org.kde.plasma.core as PlasmaCore

// Loads NotificationStyle.qml. The copy in org.otter.desktop is the same file;
// this applet is only how plasmashell runs it. It draws nothing.
PlasmoidItem {
    Plasmoid.status: PlasmaCore.Types.PassiveStatus

    fullRepresentation: Item {
        implicitWidth: 1
        implicitHeight: 1
        opacity: 0

        Loader {
            source: Qt.resolvedUrl("NotificationStyle.qml")
        }
    }
}
