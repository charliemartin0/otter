import QtQuick
import org.kde.kirigami as Kirigami
import org.kde.notificationmanager as NotificationManager
import plasma.applet.org.kde.plasma.notifications as Notifications

// Plasma 6.8.4 compiles the notification popup into the applet plugin.
// Applet::mainScript() prefers the qrc below and will not load a package
// override, so this component restyles the live popups that plugin creates.
// A test fails when those paths disappear from the plugin.
Item {
    id: style

    readonly property string plasmaPin: "6.8.4"
    readonly property string popupQmlPath: ":/qt/qml/plasma/applet/org/kde/plasma/notifications/NotificationPopup.qml"
    readonly property string delegateQmlPath: ":/qt/qml/plasma/applet/org/kde/plasma/notifications/delegates/DelegatePopup.qml"
    readonly property color copper: "#C98A5E"
    // Header icons are iconSizes.small. The tile we drop is iconSizes.large.
    readonly property int iconTile: Kirigami.Units.iconSizes.smallMedium

    Timer {
        interval: 80
        repeat: true
        running: true
        onTriggered: style.restyleOpen()
    }

    function restyleOpen() {
        const inst = Notifications.Globals.popupInstantiator
        if (!inst)
            return
        for (let i = 0; i < inst.count; ++i)
            restyle(inst.objectAt(i))
    }

    function restyle(popup) {
        if (!popup)
            return
        let isJob = false
        try {
            isJob = popup.modelInterface.notificationType === NotificationManager.Notifications.JobType
        } catch (e) {
            isJob = false
        }
        const seen = []
        walk(popup, isJob, seen, 0)
        if (popup.contentItem)
            walk(popup.contentItem, isJob, seen, 0)
    }

    function walk(item, isJob, seen, depth) {
        if (!item || depth > 14 || seen.indexOf(item) !== -1)
            return
        seen.push(item)

        if (!isJob && item.source !== undefined && item.implicitWidth > style.iconTile && item.implicitHeight > style.iconTile) {
            item.visible = false
            item.implicitWidth = 0
            item.implicitHeight = 0
        }

        if (item.icon && item.icon.name === "window-close") {
            item.icon.color = style.copper
            try {
                item.Kirigami.Theme.inherit = false
                item.Kirigami.Theme.textColor = style.copper
            } catch (e) {}
        }

        // The timeout mark is a 2px bar. The critical stripe is full height; leave it.
        if (item.color !== undefined && item.implicitHeight > 0 && item.implicitHeight <= 3)
            item.color = style.copper

        if (item.text !== undefined && item.font && item.font.family !== "Inter") {
            const font = item.font
            font.family = "Inter"
            item.font = font
        }

        const kids = item.children || []
        for (let i = 0; i < kids.length; ++i)
            walk(kids[i], isJob, seen, depth + 1)
        if (item.contentItem)
            walk(item.contentItem, isJob, seen, depth + 1)
    }
}
