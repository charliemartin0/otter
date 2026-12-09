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
the boot chain (`systemd-boot` on UEFI, `grub` on a legacy BIOS) and the ESP
candidates. The install itself is that program with flags:

```
otter-installer --auto --disk <disk> --role <role> --hostname <name> \
                --no-reboot --progress-fd 3 --keep-esp --encrypt
```

`--keep-esp` and `--encrypt` are the disk's takeover and the root's encryption,
both read from the document; the passphrase is not in this line at all (see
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
| 1 | **Plan** — every whole disk, its partitions, its refusal, the live medium greyed out, and the `--keep-esp` choice when the installer offers a takeover | `--describe` |
| 2 | **Role** — server or client, the host-name default each role carries, and the root encryption choice (client: on, server: off) or the installer's own refusal | the installer's role defaults and `encryption.defaults` |
| 3 | **Passphrase** — the LUKS2 passphrase twice, masked by the field itself, compared before the disk is touched | `--describe`'s `encryption` and `MIN_PASSPHRASE_LENGTH` |
| 4 | **Confirm** — disk, role, host name, firmware, boot chain, root encryption, and the takeover sentence the install is gated on | `--describe` + the answers |
| 5 | **Installing** — the six phases, pending/running/done with elapsed seconds, the failed phase named with its exit code | `--progress-fd` |
| 6 | **Done / Failed** — reboot (or the phase that stopped), and the installer's own console output, which is where the generated admin password is | `--progress-fd`, the exit status, and the child's stdout |

The window installs the way the console does, and the whole-disk install it
sends is Charlie's:

```
otter-installer --auto --disk <disk> --role <role> --hostname <name> \
                --no-reboot --progress-fd 3 --keep-esp --encrypt
```

`--keep-esp` is on wherever the document offers a takeover, because a disk whose
partition 1 is an ESP is the one a person is installing over; recreating the ESP
is the explicit other choice. The passphrase is **never** in that argv: it goes
to the child as `OTTER_LUKS_PASSPHRASE`, which `crypt.sh` writes to a 0600 file
and hands to `cryptsetup` as `--key-file`. `cargo test` pins both facts.

Deliberately not here yet, and named so nobody assumes otherwise: the **keyboard
layout** screen (CHA-172; it will set `KEYBOARD_LAYOUT`, AGEN-60's one variable,
and write none of the three files itself), the **host-name field** (the role's
default is sent today; the editable field is a later change), and the **tailnet**
step (CHA-180; it consumes `otter-tailnet`, never `tailscale`). There is no
Wi-Fi UI on purpose: tty2 is the shell escape, and the network is joined there.

The passphrase is typed again at every boot, on the us keymap; the passphrase
screen says so in one line. The admin password is not a field here - the
installer generates it, prints it in its own summary, and the Done screen shows
that summary verbatim.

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
a takeover disk), the passphrase reaches the child in its environment and never
in argv, the install does not start without the installer's own takeover
sentence, the flow walks plan → role → passphrase → confirm and back, progress
events build the phase list (including a phase a newer installer adds), and a
failure names its phase and exit code.

`pkg/otter-installer-gui/tests/describe.json` is a **real capture** from
`otter-installer --describe --json` on the machine this package was written on:
one disk, refused, because it is the running system's disk. The flow tests append
one blank disk to that same document rather than inventing a second shape.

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
