# otter-branding

The Otter desktop identity: a graphite UI, one copper accent used only for focus
and selection, and thirty public-domain paintings rotating behind everything.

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
| Wallpaper | `/usr/share/wallpapers/Otter` — 30 works, one hour each, random order, read through `/usr/share/backgrounds/otter` |
| Login screen | the **Otter** SDDM theme (`/etc/sddm.conf.d/20-otter-theme.conf`) |
| Lock screen | an **Otter** painting (`/etc/xdg/kscreenlockerrc`) |
| Terminal | Konsole profile and colour scheme **Otter** |
| Scrolling | natural (two fingers down moves the content down) |
| Titlebar | minimize, maximize and close, on the right |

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

Three things are shipped as `/etc/xdg` defaults so a fresh user gets them and a
person who prefers otherwise keeps their choice (the person's own
`~/.config/kdeglobals`, `kwinrc` or `kscreenlockerrc` wins):

- `kdeglobals` — the **Otter** global theme;
- `kwinrc` — natural scrolling, and minimize, maximize, close on the right;
- `kscreenlockerrc` — the lock-screen painting.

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
