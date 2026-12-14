# otter-installer-gui — the window over the console installer

The graphical installer Charlie asked for: a Rune window that asks the same
questions the console does and then runs **the same program**. It is a front end,
not a second installer.

```
otter-installer-gui                 # the window, inside cage, on the live medium
otter-live-gui                      # the launcher: cage + the window, or the console
otter-installer-gui --snap plan.png # headless render (needs a Vulkan adapter)
```

## What it decides: nothing

Every fact on every screen comes from `otter-installer --describe --json`
(otter#117): the disks, each disk's refusal sentence verbatim, the firmware mode,
the boot chain (`systemd-boot` on UEFI, `grub` on a legacy BIOS), the ESP
candidates, and whether the live environment has a link. The install itself is
that program with flags:

```
otter-installer --auto --disk <disk> --role <role> --hostname <name> \
                --no-reboot --progress-fd 3 --keep-esp --encrypt [--wifi <ssid>]
```

`--wifi` is added only when the window joined a network (see **The link**, below).

`--keep-esp` and `--encrypt` are the disk's takeover and the root's encryption,
both read from the document; neither password is in this line at all (see
below). `--progress-fd 3` is how the phase list is the installer's own phase machine
rather than a parse of prose, and `--no-reboot` keeps the finish screen in the
window instead of on a console nobody is looking at.

The consequence is the rule this package is built around: **a screen that would
have to re-implement a rule does not exist.** The window shows the sentence
`lib/target.sh` prints for a disk it will not touch, and a refused disk cannot be
selected at all.

## Screens (this package, today)

| # | Screen | Source of truth |
|---|--------|-----------------|
| 0 | **Network** — asked first, and **only** when `--describe` says there is no link: the SSID and passphrase, joined with `otter-wifi`, with the installer's own `no_link_message` above the fields and the tool's own output when a join fails | `--describe`'s `network` |
| 1 | **Plan** — every whole disk, its partitions, its refusal, the live medium greyed out, and the `--keep-esp` choice when the installer offers a takeover | `--describe` |
| 2 | **Role** — server or client, the host-name default each role carries, and the root encryption choice (client: on, server: off) or the installer's own refusal | the installer's role defaults and `encryption.defaults` |
| 3 | **Keyboard** — one field, prefilled with the installer's own default (the live session's layout), refused here when `--describe` says this image carries no such layout | `--describe`'s `keyboard` (`layout`, `choices`, `hint`) |
| 4 | **Passphrase** — the LUKS2 passphrase twice, masked by the field itself, compared before the disk is touched, and the screen says which layout the boot prompt will type on | `--describe`'s `encryption` and `MIN_PASSPHRASE_LENGTH`, and the keyboard answer |
| 5 | **Administrator password** — the machine's own account, typed twice and masked, refused against `admin_password_problem`'s rules (8 characters, no line break) before the disk is touched | `lib/target.sh`'s `MIN_ADMIN_PASSWORD_LENGTH`, and `admin_password_problem` |
| 6 | **Confirm** — disk, role, host name, firmware, boot chain, root encryption, that the admin password is set (never the password), and the takeover sentence the install is gated on | `--describe` + the answers |
| 7 | **Installing** — the six phases, pending/running/done with elapsed seconds, the failed phase named with its exit code | `--progress-fd` |
| 8 | **Done / Failed** — reboot (or the phase that stopped), and the installer's own console output | `--progress-fd`, the exit status, and the child's stdout |

Both roles are on the role screen, side by side. They are `grow`n rather than
`w_full`: a full-width child of a row is 100% of the row each, and Rune's base
style sets `flex-shrink: 0`, so two `w_full` cards put the second one — Client —
entirely outside a 1280×800 kiosk window, where there is no pointer and nothing
scrolls. That was otter#185: the client install could not be chosen at all.

The window installs the way the console does, and the whole-disk install it
sends is Charlie's:

```
otter-installer --auto --disk <disk> --role <role> --hostname <name> \
                --no-reboot --progress-fd 3 --keep-esp --encrypt
```

`--keep-esp` is on wherever the document offers a takeover, because a disk whose
partition 1 is an ESP is the one a person is installing over; recreating the ESP
is the explicit other choice. Neither password is **ever** in that argv: the LUKS
passphrase goes to the child as `OTTER_LUKS_PASSPHRASE`, which `crypt.sh` writes
to a 0600 file and hands to `cryptsetup` as `--key-file`, and the administrator
password goes as `OTTER_ADMIN_PASSWORD`, the seam the console's own scripted
install reads (`ADMIN_PASSWORD=${OTTER_ADMIN_PASSWORD:-}`). `cargo test` pins
both facts.

The keyboard screen sets the distro's one `KEYBOARD_LAYOUT` variable and writes
none of the four files itself: a name this image has no map for is refused
against `keyboard.choices` before a disk is touched, and the installer refuses it
again at its own question. A document without the `keyboard` key (an older
installer) asks nothing and sends no `--keymap`, which is the same rule the link
screen follows.

Deliberately not here yet, and named so nobody assumes otherwise: the
**host-name field** (the role's default is sent today; the editable field is a
later change) and the **tailnet** step (CHA-180; it consumes `otter-tailnet`,
never `tailscale`).

## The link

An install fetches `base` and the role's packages from the mirrors, so
`ensure_network` runs before the disk question and an install with no link
changes nothing. Until otter#185 the window had no Wi-Fi question at all, on the
reasoning that tty2 is the escape hatch — which left the one machine with no
ethernet port, a laptop, unable to install: the console asks for Wi-Fi and works,
the window stopped at `ensure_network`'s sentence. tty2 is an escape, not an
install path.

So the window asks where the console asks, and only when the console would:

- `--describe` carries `network: {up, refusal}`. `up` is `network_in_live_env`'s
  answer — a default route and a name that resolves — and `refusal` is nothing
  when there is a link, `no_link_message`'s own paragraph when there is not. The
  window shows that sentence; it does not write its own.
- A document without the key (an installer older than it) asks nothing: no fact,
  no question. A machine with a cable is asked nothing either, and its flow is
  still the steps it always was.
- **Join** runs `otter-wifi connect --ssid <name> --passphrase-file <0600 file>`
  — the console's tool, on a thread of its own, because a scan, an activation and
  a DNS answer take long enough that a frozen kiosk reads as a broken image. The
  passphrase is written to a 0600 file in a 0700 directory and removed whatever
  the outcome; it is never argv (`/proc` shows argv to every user on the box) and
  never the progress stream. `otter-wifi` returns 0 only once a name resolves,
  so the screen's "joined" is evidence, not a field being non-empty.
- The same two values then go to the installer the way a scripted console
  install sends them: `--wifi <ssid>` and `OTTER_WIFI_PASSPHRASE` in its
  environment (`wifi_from_environment`). If the link is still up, that seam is
  never used; if it dropped between the join and the install, the installer
  rejoins instead of stopping. The passphrase is cleared from the window as soon
  as the child has it, like the LUKS one. The profile `otter-wifi` wrote is the
  one `carry_wifi_into_target` copies onto the installed machine, so the laptop
  comes up on that network by itself.

The passphrase is typed again at every boot, on the us keymap; the passphrase
screen says so in one line.

## The administrator password

The machine's administrator account is the one a person signs in with, and sudo
asks for it. The window asks for it on its own screen, twice, masked.
The field's rules are `lib/target.sh`'s `admin_password_problem`
applied before a disk is touched: at least `MIN_ADMIN_PASSWORD_LENGTH` (8)
characters, no line break (`chpasswd` reads `user:password` lines, so a break
would be a second account), and both fields the same.

It reaches the child in its environment as `OTTER_ADMIN_PASSWORD` and never in
argv, where `/proc` shows a process's arguments to every user on the box. The
window clears it as soon as the child has it, and the confirm screen says the
password is set without ever redrawing it. The installer's end summary does not
print it either.

The window does not yet detect a **resume** before asking. If the installer
finds an existing recorded password on the target, it retains that password
and refuses a different answer. If configure has not recorded one yet, it uses
the answer supplied by the window.

## On the live medium

The live session has no display server, so the window runs inside **cage** as a
kiosk compositor: one window, no decorations, nothing to switch to.
`otter-gui.service` binds it to tty1 and conflicts with `getty@tty1.service`, so
the console installer cannot start underneath it.

- **`otter.gui=0`** on the kernel command line (add it to the boot entry, or type
  it at the menu) gives the console installer on tty1 instead. The unit carries
  `ConditionKernelCommandLine=!otter.gui=0`; the console path is unchanged.
- **tty2** is the escape hatch: getty autologins root there, so **Ctrl+Alt+F2**
  gives a shell with the installer's log. `.bash_profile` recognises the window
  and says so instead of claiming the installer is running on a console.
- **If the window cannot start** — no seat, no display device, no Vulkan ICD —
  `otter-live-gui` falls back to the console installer on the same tty. A live
  medium whose window cannot draw must still be able to install a machine.
- **A headless machine** never sees the window: the profile's console choice
  sends the console installer to the serial console, which is why that logic is
  still one place (`.bash_profile`).

### The seat, and which display it picks (otter#175)

cage asks libseat for a seat **before** it opens a DRM device, and libseat finds
one through seatd's socket or a logind session. A system unit on a live medium
has no logind session — so the first live boot with this package printed
`No backend was able to open a seat`, `cage exit 1`, and the console fallback,
while the screen above it was full of GPU lines that were never the cause. The
fix is three parts, and all three are needed:

- **`seatd` is a dependency** of this package and `otter-gui.service` carries
  `Wants=seatd.service` and `After=… seatd.service` (`Wants=`, not `Requires=`:
  a window that cannot reach its seat must still reach the console fallback).
  `otter-live-gui` also starts the daemon itself when the socket is missing, so a
  hand-run from tty2 works, and waits for `/run/seatd.sock` before cage.
- **The launcher tells wlroots which card to use.** wlroots takes the `boot_vga`
  device as primary unless `WLR_DRM_DEVICES` says otherwise, which on a machine
  whose screen is drawn by the firmware framebuffer (`simpledrm`) — because the
  discrete card could not train its DisplayPort link, or a second card's init
  failed — is the wrong card. The card the kernel console is on (matched through
  `/sys/class/graphics/fb0/device`) goes first, cards with a connected connector
  next, anything left last, one card per cage attempt.
- **A card that refuses does not take the working one with it**: cage exiting
  non-zero on one device means the next device is tried, and only when every
  device has refused does the fallback sentence print.

What a real 3090 boot still has to confirm is the part no test here can: that
cage, seatd and wlroots' software renderer actually scan out on `simpledrm`, and
that seatd grants the VT on tty1. `tests/launcher-test.sh` proves the order and
the fallback, not the pixels.

The window works with **no GPU**: `vulkan-swrast` (lavapipe) is a dependency, and
`WLR_RENDERER_ALLOW_SOFTWARE=1` lets wlroots fall back to its software renderer.
It is slow — ~23 fps at 1280×800 on the CPU — which is exactly why the phase
screen has an indeterminate bar and the log on tty2 rather than an animation.

## Rune: one pin, never vendored

`Cargo.toml` carries the block from `rune-pin.toml` **verbatim** (rev
`2187e016578420bcee6db41774311ba6d845c461`, plus all nine `[patch.crates-io]`
entries — Cargo does not inherit patches from a git dependency). `rune-pin.toml`
is the one source; `scripts/check-rune-pin.sh` (otter#139) fails the build if a
second revision appears anywhere in the tree. Do not edit this crate's pin on its
own: bump the pin file and re-copy the block.

`Cargo.lock` is committed and the package builds `--locked` from the pinned git
revision. **It does not vendor.** `cargo vendor` cannot build this revision:
`rune-text` embeds its fonts with `include_bytes!` pointing at a sibling crate
path, which a vendored tree breaks (AGEN-58 measured it). A vendored tree that
does not build is not a pin, so the network is part of this build and the pin
plus `Cargo.lock` are what make it reproducible.

A release build of Rune is heavy (~2½ minutes wall, ~27 minutes CPU, several GB
of `target/`). Build with `CARGO_TARGET_DIR` pointed somewhere disposable and
delete it afterwards — a Rune cache filled this device's root filesystem once.

## Tests

`cargo test --release` covers the rules that can be wrong without a disk: the
`--describe` document parses and carries the boot chain, the encryption defaults
and the takeover sentence, a refused disk cannot be selected, the flags sent to
the installer are exactly the decisions (`--keep-esp --encrypt` for a client on
a takeover disk), the LUKS passphrase and the administrator password reach the
child in its environment and never in argv, a password the installer would
refuse stops the screen that asks for it, a resume sends no password at all, the
install does not start without the installer's own takeover sentence, the flow
walks plan → role → keyboard → passphrase → administrator password → confirm and
back, progress events build the phase list (including a phase a newer installer
adds), and a failure names its phase and exit code.

The link has its own tests: the document carries `network`, a machine with no
link starts on the network screen and a machine with one is asked nothing and
keeps its link-free flow, a document without the key asks nothing, the Wi-Fi passphrase
reaches the child as `OTTER_WIFI_PASSPHRASE` and never argv, `--wifi` is added
only after a join rather than from a typed field, and the join's own output is
kept as its last lines.

`pkg/otter-installer-gui/tests/describe.json` is a **real capture** from
`otter-installer --describe --json` on the machine this package was written on:
one disk, refused, because it is the running system's disk, and `network.up` true
because it had a link. The flow tests append one blank disk to that same document
rather than inventing a second shape, and take the link away from a copy of it.

The package's `check()` runs the same suite in the ISO build, so a broken window
fails the medium rather than shipping on it.

`tests/launcher-test.sh` runs the packaged `otter-live-gui` itself against a
fixture `/sys`, `/dev/dri`, seatd socket and a cage whose exit code the test
chooses, through the launcher's own environment seams
(`OTTER_GUI_SYSFS`, `OTTER_GUI_DRM`, `OTTER_GUI_SEATD_SOCKET`,
`OTTER_GUI_DRM_WAIT_TICKS`, `OTTER_GUI_SEAT_WAIT_TICKS`). It pins the order (seat,
then the console's card, then cage, then the unchanged fallback sentence), the
retry past a card that refuses, the wait for a device that is not there yet, and
that `otter.gui=0` still skips the window. `check()` runs it too.

## A picture, not a claim

The window is proven on a KVM guest with `qemu`'s `screendump` — a real boot of a
real kernel, cage on virtio-gpu, the plan screen rendered through lavapipe. See
`tests/guest/` for the harness and the render it produced.
