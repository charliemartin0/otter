# otter-branding

The Otter desktop identity: a graphite UI, one copper accent used only for focus
and selection, and twenty-six public-domain paintings rotating behind everything.

It is built **on** Breeze rather than in front of it. The palette recolours
Breeze's own style, icons and decorations; nothing here patches a Breeze SVG, so
a Plasma upgrade is a non-event.

## What this machine has now

| | |
| --- | --- |
| Global theme | **Otter** (System Settings → Colours & Themes) |
| Colour scheme | **Otter** (dark) and **Otter Light** |
| Icons, style, decoration | Breeze, recoloured by the scheme |
| Fonts | Inter for the interface, JetBrains Mono for the terminal |
| Wallpaper | `/usr/share/wallpapers/Otter` — 26 works, one hour each, random order, read through `/usr/share/backgrounds/otter` |
| Login screen | the **Otter** SDDM theme (`/etc/sddm.conf.d/20-otter-theme.conf`) |
| Lock screen | an **Otter** painting (`/etc/xdg/kscreenlockerrc`) |
| Terminal | **kitty**, with the system-wide config this package ships |
| Shell | **fish**, with the oh-my-posh **1_shell** prompt (`otter-oh-my-posh`) |
| Scrolling | natural (two fingers down moves the content down) |
| Titlebar | minimize, maximize and close, on the right |
| Notifications | Plasma's own daemon. Popup top-right, 5 seconds. Critical stays until dismissed. |

## Applying it

The theme is applied **once**, at first login, by an autostart entry:

```sh
otter-branding apply      # or just log in
otter-branding status     # the stamp, and what this session actually reports
```

`plasma-apply-lookandfeel` overwrites your panel layout, wallpaper and fonts, so
it is never run on a later login. A package upgrade does not re-apply it either:
what you changed since is yours. To take a new package's defaults deliberately,
run `otter-branding apply --force`.

## Notifications

Pinned to **plasma-workspace 6.8.4**. Position and timeout are config
(`plasmanotifyrc`, group `Notifications`): `PopupPosition=3` (TopRight; the
settings class stores the enum index, not the name) and `PopupTimeout=5000`.
Critical notifications stay until dismissed because Plasma's notification
manager forces their timeout to 0. That is the daemon, not a second one.

The look is not config. On 6.8.4 the popup QML is compiled into
`org.kde.plasma.notifications.so`, and `Applet::mainScript()` prefers

```
:/qt/qml/plasma/applet/org/kde/plasma/notifications/NotificationPopup.qml
```

so a package of replacement QML is never loaded. `NotificationStyle.qml` in
this theme restyles the live popups that plugin creates: graphite comes from
the Otter colour scheme, Inter from the UI font, copper `#C98A5E` only on the
close button and the timeout mark, and the large icon tile is hidden. A
passive applet, `org.otter.desktop.notifications`, is how the shell loads that
file. It is not a panel item and it draws nothing. The package test fails if
that 6.8.4 QML path is gone from an installed plugin, so a Plasma minor does
not silently ship a popup the component can no longer see.

`otter-branding apply` writes the position and loads the applet even when the
theme stamp already exists, and only when those keys are unset. A person who
moved the popup keeps that. A fresh login gets it from the package; this does
not restyle System Settings, applet popups, or the panel.

## Changing it, or leaving it

Everything is normal Plasma configuration. Change any part in System Settings and
it stays changed. To go back to stock:

```sh
plasma-apply-lookandfeel -a org.kde.breeze.desktop
plasma-apply-colorscheme BreezeDark
plasma-apply-wallpaperimage /usr/share/wallpapers/Next/contents/images/5120x2880.png
```

and pick **Breeze** in System Settings → Login Screen (SDDM), or remove
`/etc/sddm.conf.d/20-otter-theme.conf`.

## System defaults, not user config

These are shipped as system-wide defaults so a fresh user gets them and a
person who prefers otherwise keeps their choice (the person's own
`~/.config/kdeglobals`, `kwinrc`, `kscreenlockerrc`, `kitty/kitty.conf` or
`fish/config.fish` wins):

- `kdeglobals` — the **Otter** global theme, and kitty as the default terminal;
- `kwinrc` — natural scrolling, and minimize, maximize, close on the right;
- `kscreenlockerrc` — the lock-screen painting;
- `/etc/xdg/kitty/kitty.conf` — the terminal's font and transparency;
- `/etc/fish/config.fish` — the oh-my-posh prompt every interactive fish gets.

## Your own wallpaper folder

Desktop & Wallpaper → Otter → **Folders → Add…**, and point it anywhere you
like. The rotation is Plasma's own slideshow plugin: **60 minutes**, random,
cropped to fill. `SlideInterval` is in seconds if you would rather edit it.

## The artwork

`/usr/share/wallpapers/Otter/credits.md` carries a row per file: title, artist,
date, collection link and licence. All thirty are public domain or CC0 — from
the Metropolitan Museum's Open Access programme and Wikimedia Commons. The
package build checks that the credits and the directory agree one for one.

The mark (`/usr/share/otter/brand/`) is three rounded strokes in copper: a raft.
The wordmark is lowercase `otter`, set in Inter SemiBold and shipped as outlines.
