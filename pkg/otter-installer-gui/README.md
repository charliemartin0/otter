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
otter-installer --auto --disk <dev> --role <role> --hostname <host> \
                --no-reboot --progress-fd 3
```

`--progress-fd 3` is how the phase list is the installer's own phase machine
rather than a parse of prose, and `--no-reboot` keeps the finish screen in the
window instead of on a console nobody is looking at.

The consequence is the rule this package is built around: **a screen that would
have to re-implement a rule does not exist.** The window shows the sentence
`lib/target.sh` prints for a disk it will not touch, and a refused disk cannot be
selected at all.

## Screens (this package, today)

| # | Screen | Source of truth |
|---|--------|-----------------|
| 1 | **Plan** — every whole disk, its partitions, its refusal, the live medium greyed out | `--describe` |
| 2 | **Role** — server or client, with the host-name default each role carries | the installer's role defaults |
| 3 | **Confirm** — disk, role, host name, firmware, boot chain and ESP, and the erase sentence | `--describe` + the answers |
| 4 | **Installing** — the six phases, pending/running/done with elapsed seconds, the failed phase named with its exit code | `--progress-fd` |
| 5 | **Done / Failed** — reboot, or the phase that stopped and what the retry will do | `--progress-fd` + the exit status |

Deliberately not here yet, and named so nobody assumes otherwise: the **keyboard
layout** screen (CHA-172; it will set `KEYBOARD_LAYOUT`, AGEN-60's one variable,
and write none of the three files itself), the **host-name field** (it needs the
same typed-input primitive as the layout test field, and Rune has no text element
in the pinned revision — the buffer is drawn by hand), and the **tailnet** step
(CHA-180; it consumes `otter-tailnet`, never `tailscale`).

## On the live medium

The live session has no display server and no seat manager, so the window runs
inside **cage** as a kiosk compositor: one window, no decorations, nothing to
switch to. `otter-gui.service` binds it to tty1 and conflicts with
`getty@tty1.service`, so the console installer cannot start underneath it.

- **`otter.gui=0`** on the kernel command line (add it to the boot entry, or type
  it at the menu) gives the console installer on tty1 instead. The unit carries
  `ConditionKernelCommandLine=!otter.gui=0`; the console path is unchanged.
- **tty2** is the escape hatch: getty autologins root there, so **Ctrl+Alt+F2**
  gives a shell with the installer's log. `.bash_profile` recognises the window
  and says so instead of claiming the installer is running on a console.
- **If the window cannot start** — no KMS device, no Vulkan ICD — `otter-live-gui`
  falls back to the console installer on the same tty. A live medium whose window
  cannot draw must still be able to install a machine.
- **A headless machine** never sees the window: the profile's console choice
  sends the console installer to the serial console, which is why that logic is
  still one place (`.bash_profile`).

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
`--describe` document parses and carries the boot chain, a refused disk cannot be
selected, the flags sent to the installer are exactly the decisions, the flow
walks plan → role → confirm, progress events build the phase list (including a
phase a newer installer adds), and a failure names its phase and exit code.

`pkg/otter-installer-gui/tests/describe.json` is a **real capture** from
`otter-installer --describe --json` on the machine this package was written on:
one disk, refused, because it is the running system's disk. The flow tests append
one blank disk to that same document rather than inventing a second shape.

The package's `check()` runs the same suite in the ISO build, so a broken window
fails the medium rather than shipping on it.

## A picture, not a claim

The window is proven on a KVM guest with `qemu`'s `screendump` — a real boot of a
real kernel, cage on virtio-gpu, the plan screen rendered through lavapipe. See
`tests/guest/` for the harness and the render it produced.
