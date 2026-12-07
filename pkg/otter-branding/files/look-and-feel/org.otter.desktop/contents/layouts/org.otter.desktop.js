// Otter desktop layout, for plasmashell's scripting interface.
//
// `otter-branding apply` sends this file to the running plasmashell over D-Bus
// (org.kde.plasmashell /PlasmaShell evaluateScript). It is applied once, at
// first login, and every value here is a normal Plasma setting the person can
// change afterwards in System Settings: this file only decides the default.
//
// It removes whatever panels exist so re-running it does not stack bars.

var desktops = desktopsForActivity(currentActivity());
for (var i = 0; i < desktops.length; i++) {
    var desktop = desktops[i];
    desktop.wallpaperPlugin = "org.kde.slideshow";
    desktop.currentConfigGroup = ["Wallpaper", "org.kde.slideshow", "General"];
    desktop.writeConfig("SlidePaths", "/usr/share/backgrounds/otter");
    desktop.writeConfig("SlideInterval", 3600); // seconds: one hour
    desktop.writeConfig("SlideshowMode", 0); // random
    desktop.writeConfig("FillMode", 2); // crop to fill
    desktop.writeConfig("Color", "16,20,23");
}

var existing = panels();
for (var p = 0; p < existing.length; p++) {
    existing[p].remove();
}

var panel = new Panel
panel.location = "top"
panel.height = 40
panel.floating = true
panel.alignment = "center"
panel.hiding = "none"
// "fill" spans the screen: on a 2560-wide display a contents-fitted bar shrinks
// to a ~500px pill with the tray jammed against its edge, and the tray needs the
// room. A full-width 40px bar is the quiet strip the design asks for.
panel.lengthMode = "fill"

// Left to right: launcher · icons-only tasks · spacer · tray · clock. The
// launcher keeps Plasma's own start mark: Kickoff 6 draws `start-here-kde` and
// ignores the `Icon` / `customButtonImage` keys (tested on 6.8.4), so a branded
// start button needs an icon-theme override rather than an applet setting.
panel.addWidget("org.kde.plasma.kickoff")

panel.addWidget("org.kde.plasma.icontasks")
panel.addWidget("org.kde.plasma.marginsseparator")
panel.addWidget("org.kde.plasma.systemtray")

// Time only; the date is the digital clock's tooltip.
var clock = panel.addWidget("org.kde.plasma.digitalclock")
clock.currentConfigGroup = ["Appearance"]
clock.writeConfig("showDate", false)
clock.writeConfig("showSeconds", false)
clock.reloadConfig()

// No global menu by default: it degrades badly on the Electron and Chromium
// apps this desktop exists for (Slack, Helium, the Capy app). Adding it back is
// one click in the panel's Add Widgets dialog.
