# otter-launcher

The client command palette. Super opens it. The panel mark opens it. Kickoff
stays installed and does not.

The engine is [Vicinae](https://github.com/vicinaehq/vicinae) v0.31.0, commit
`41e761197ddf9d9b1d415d82094165a4531d117b`, built by this package. It is not an
AUR dependency. The AUR PKGBUILDs were the reference for the build flags, not
a package this distro installs.

## What is on

App search, window switch (`wm:switch-windows`), the calculator, and emoji.
Typing a few letters of an installed application launches it.

## What is off, and why

AI chat, dictation, the extension store, and Raycast-extension compatibility
are off. They are Vicinae's TypeScript extension host, and that host is a
Node/React runtime this distro does not otherwise ship. The package builds
with `-DTYPESCRIPT_EXTENSIONS=OFF` and `-DLOCAL_AI=OFF`, so the installed
binary does not link or spawn Node to launch an application. Turning those
modules on means rebuilding with the extension host and accepting Node as a
runtime dependency. Do not paper over that by installing `nodejs` and hoping.

Clipboard history stays Plasma's (`klipper`). This package sets Vicinae's
clipboard provider off and its monitoring preference off, and it does not
start Vicinae's input server. The server still logs that it activated a
data-control clipboard server; that is the Wayland clipboard transport it
links, not a second history. If a future Vicinae starts watching the
clipboard despite `monitoring: false`, that is the break to watch for.

## Theme

`/usr/share/vicinae/themes/otter.toml`, selected by the import at
`/usr/share/otter-launcher/vicinae.json`. Vicinae reads
`~/.config/vicinae/settings.json` and merges imports underneath it, so a key
the person has written wins and an upgrade of the import does not wipe it.

The surfaces are the desktop identity: window `#14181B`, view `#101417`, text
`#E9ECEE`. Copper `#C98A5E` is the input focus ring, the window border, and
the grid selection outline (emoji). Vicinae has no list-row outline key. The
active row is therefore the graphite selection fill `#2A343B`, not a copper
fill and not an outline. Setting the row background to copper would be a large
fill, which the identity forbids. A Vicinae upgrade that renames those theme
keys, or stops inheriting `vicinae-dark`, silently falls back to their default
look. That is the break to watch for.

The window is drawn opaque (`opacity` 1, material `none`) so the measured
colours are the theme, not the wallpaper showing through.

## Bindings

`otter-launcher apply` runs once from autostart, after branding has laid the
panel out, and stamps `~/.config/otter/launcher.stamp`. It:

- points Vicinae at the Otter theme and the module set above
- takes Super off Kickoff and gives it to the palette
- leaves Alt+F1, and the Application Menu entry, opening Kickoff
  (`plasmawindowed org.kde.plasma.kickoff`)
- replaces the Kickoff widget in its existing slot with a button that runs
  `vicinae toggle`, using the raft mark

It does not move the other panel widgets. `otter-branding apply --force`
puts Kickoff back; `otter-launcher apply --force` puts the palette back.

Plasma does not speak Vicinae's Wayland hotkey protocol, so Super is a
kglobalaccel binding, not Vicinae's own grabber. If a future Vicinae starts
grabbing Super itself, the two bindings will fight. Leave
`global_shortcuts.toggle` unset.
