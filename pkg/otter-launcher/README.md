# otter-launcher

The client command palette. Super opens it. The panel mark opens it. Kickoff
stays installed and does not.

The engine is [Vicinae](https://github.com/vicinaehq/vicinae) v0.31.0, commit
`41e761197ddf9d9b1d415d82094165a4531d117b`, installed as a pinned prebuilt
rather than compiled by this package. It is not an AUR dependency, and the ISO
build does not run its cmake: that build was 30-plus minutes of every ISO run.

Upstream publishes its own Linux x86_64 tarball for the tag, but it is built
with `LOCAL_AI=ON` and the extension host at its ON default, so the artifact
this package consumes is our build of the same tag. It comes from a release
asset whose sha256 the PKGBUILD pins, and
`scripts/build-vicinae-binary.sh` is what produced it, run in the ISO job's
own archlinux container by `.github/workflows/vicinae-binary.yml`. Rebuild and
re-pin only when the tag moves.

## What is on

App search, window switch (`wm:switch-windows`), the calculator, and emoji.
Typing a few letters of an installed application launches it. The Power
Management group offers power off, reboot, log out, lock and suspend, plus
hibernate where the machine can actually do it — see [Power](#power).

## Power

The group is Vicinae's own built-in **Power Management** extension, not a set of
shell-outs: `providers.power` is on in `vicinae.json`, and each command asks
logind or the session manager for the action. There is no X11 guess here — no
`shutdown -P now`, no `qdbus` at KSmserver, no `xss-lock` — and no script of ours
in the path, so a command that fails says so in the palette's own toast.

| Entry | What runs | Icon | Asks first |
| --- | --- | --- | --- |
| Power Off System | logind `PowerOff`, what `systemctl poweroff` does | power, red | yes |
| Reboot System | logind `Reboot`, what `systemctl reboot` does | rotate-anti-clockwise, red | yes |
| Log Out | Plasma's own end-session (`org.kde.Shutdown.logout`), which is what the panel's Leave → Log Out runs; logind `TerminateSession` on a session that has no session manager | logout, red | yes |
| Lock Session | logind `LockSession`, what `loginctl lock-session` does; Plasma's KSmserver hands it to `kscreenlocker`, whose painting `otter-branding` sets | lock, accent | no |
| Suspend System | logind `Suspend`, what `systemctl suspend` does | pause, accent | yes |
| Hibernate System | logind `Hibernate`, only where logind says the machine can | hard drive, accent | yes |

Asking is Vicinae's own confirm alert — *Are you sure* / *High-impact operation,
please confirm* — raised once, before the action; the palette closes when it is
confirmed and stays open when it is not. The import pins `preferences.confirm` on
the three that throw away what is open (power off, reboot, log out), so a change
to the builtin's default cannot turn the question off; suspend and hibernate ask
because that is the builtin's default for them, and every one of these is a
per-command preference in Vicinae's settings if a person wants it otherwise.

Search terms are the command names themselves — *power off*, *reboot*, *log
out*, *lock*, *suspend*, *hibernate* — with the package's aliases adding
*shutdown*, *poweroff*, *restart*, *signout*, *lock screen*, *lockscreen*,
*sleep* and *disk*.

**Hibernate is a machine fact.** logind's `CanHibernate` is the only thing that
knows whether swap can hold the image: it answers `yes`, `no`, `na` (the kernel
cannot hibernate at all) or `challenge` (allowed, with authorization). Vicinae's
own capability check calls the same interface but reads *any* reply as a yes, so
the builtin alone would offer a Hibernate that fails with a toast. So the import
ships the entry off, and `otter-launcher apply` asks logind and records the
answer in `~/.config/vicinae/settings.json`
(`providers.power.entrypoints.hibernate.enabled`) — the person's own value wins
over it, and a forced apply only rewrites an answer the last apply wrote.
Nothing in this image creates swap (`docs/install.md`), so on a stock install the
entry does not appear; add a swap device and the next `otter-launcher apply
--force` offers it.

`sleep` is not in the group: it is the same logind `Sleep` call as suspend, so
the palette would list one action twice. `soft-reboot` is off as well — it
restarts userspace only, which is a debugging verb rather than a menu entry.
Both are one `"enabled": true` away in `vicinae.json` if that changes.

## What is off, and why

AI chat, dictation, the extension store, and Raycast-extension compatibility
are off. They are Vicinae's TypeScript extension host, and that host is a
Node/React runtime this distro does not otherwise ship. The prebuilt the
package installs is built with `-DTYPESCRIPT_EXTENSIONS=OFF` and
`-DLOCAL_AI=OFF`, and the package refuses an artifact that carries
`vicinae-inference`, so local dictation cannot sneak back in with a pin
change, and the installed binary does not link or spawn Node to launch an
application. Turning those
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
