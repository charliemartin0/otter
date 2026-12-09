# otter archiso profile

Builds the Otter live ISO: a CachyOS-based image whose console runs
`otter-installer` on tty1 and on the serial console. It is built with mkarchiso
from `pacman` repos: `[otter]` for the distro's own packages, `[cachyos]` for
the CachyOS kernel and packages, then Arch `[core]`/`[extra]`.

- `airootfs/etc/pacman.conf` — repo list, used both by mkarchiso and as the
  image's pacman config. Its mirrorlists ship next to it in
  `airootfs/etc/pacman.d/`, so the image carries the same sources it was built
  from.
- `packages.x86_64` — install list. Boot-critical packages are version-pinned.
- `airootfs/root/customize_airootfs.sh` — builds the initramfs for the
  CachyOS kernel. Its package keeps `vmlinuz` in `/usr/lib/modules` and ships
  no mkinitcpio preset, so the archiso boot files are created here.
- `airootfs/etc/mkinitcpio.conf.d/archiso.conf` — the archiso initramfs hooks.
- `syslinux/`, `efiboot/` — BIOS and UEFI boot menus, pointing at
  `vmlinuz-linux-cachyos` / `initramfs-linux-cachyos.img`.
- `airootfs/etc/NetworkManager/conf.d/10-otter.conf` and the
  `multi-user.target.wants` links next to it — the live environment's network:
  NetworkManager (with its `wpa_supplicant` backend) handing DNS to
  systemd-resolved, and `en*`/`eth*`/`usb*` devices on DHCP with nothing typed.
- `airootfs/root/.bash_profile` — runs `otter-installer` on the console. Exit
  the installer and the console is a root shell: the documented escape hatch.

## The live console: installer, network and the escape hatch

Booting the ISO lands in `otter-installer` (package `otter-installer`), on tty1
and on the serial console, so a machine with no display reaches it too. Both
consoles autologin root and both try to run it; the second one says another
installer is already running, and `otter-installer --takeover` takes over from
there. Exiting the installer (Ctrl-D at any question) leaves a root shell on the
live ISO, which is also how you inspect a failed run: `ip -br address`,
`lsblk`, `/run/otter/tailscaled.log`, `otter-installer --help`.

The installer partitions one disk (UEFI + systemd-boot only), installs the base
system with `pacstrap` from the network mirrors this ISO carries, joins the
tailnet, applies the server or client role and writes `/etc/otter/host.conf` on
the installed machine. Its README is `pkg/otter-installer/README.md`; the
server steps it follows are `pkg/otter-holt/README.md`'s ordered list.

**This is the first ISO with a network stack**, and since #83 that stack is
NetworkManager rather than systemd-networkd: it is the only thing that can
associate to a Wi-Fi network, and a machine with no ethernet socket has to be on
a network before it can install anything. `networkmanager` brings
`wpa_supplicant`; `systemd-resolved` stays the resolver and NetworkManager hands
DNS to it (`airootfs/etc/NetworkManager/conf.d/10-otter.conf`), so the image
resolves names the same way an installed machine does.

The image carries the firmware the machine being installed needs - the five
Wi-Fi families, `wireless-regdb`, and since otter#177 the two GPU families whose
absence stops a card from scanning out at all (`linux-firmware-nvidia`,
`linux-firmware-amdgpu`) - because the machine that boots the ISO is the machine
that will draw its screen. The Wi-Fi half adds about 250 MiB of
already-compressed blobs and the GPU half about 128 MiB more. That is the
measured price of a live environment that can associate and draw, and the reason
the default build does not also carry an offline copy of everything an install
downloads.

The GPU families are not an acceleration feature on the live medium: a console
that cannot be drawn is a black screen (otter#177). `linux-firmware-nvidia` is
what lets `nouveau` train a DisplayPort link on an NVIDIA card, and the amdgpu
blobs are what let a Radeon initialise instead of failing `early_init` and taking
the console with it. The Intel family stays off the live medium: `i915` and `xe`
bring a panel up without their blobs and lose acceleration, not the display, and
that package is 150 MiB.

`en*`, `eth*` and `usb*` devices come up on DHCP with no command typed (a USB
adapter or a tethered phone is a normal way to install a machine with no
socket), and a wireless device is configured by `otter-wifi`, the console flow
the installer and an installed machine's first boot share.

The live environment also carries `podman` and `tailscale`, because the join and
(for a server) the kit image build happen *in the live environment* while the
target is still a mount, writing into the target's own state directories. The
installed machine owns the results and does not depend on the live environment
having done it that way.

**The live environment installs over Wi-Fi as well as wired.** It carries
NetworkManager (with its `wpa_supplicant` backend), the five Wi-Fi firmware
families (intel, atheros, broadcom, mediatek, realtek) and `wireless-regdb` in
`packages.x86_64`, and `otter-wifi` is the console flow that associates a
machine with no ethernet socket. That decision cost the image its slimness - the
ISO is about 831 MB with the firmware, against 567 MB before - and it is what
makes a socketless machine installable at all (otter#83, otter#96). A USB
network adapter or a tethered phone needs nothing: the live DHCP profile matches
`en*`, `eth*` and `usb*`, so `usb0` comes up by itself.

## The distro's own packages

The distro's own packages are PKGBUILDs under `pkg/`, built with `makepkg` and
published as a pacman repo by `scripts/build-repo.sh`. The image installs them
from `[otter]` like any other repo, so nothing about them is special-cased into
the ISO build.

### `otter-release`

`pkg/otter-release/PKGBUILD` is the first one. It carries the image's identity:

```
NAME="Otter"
ID=otter
ID_LIKE="cachyos arch"
VERSION_ID="0.1.0"
```

It ships `/etc/os-release` and nothing else — no dependencies, so it costs the
image 313 bytes and still exercises the whole path (build → repo → pacstrap →
installed artifact on the booted ISO). systemd picks it up at boot: the console
greets `Welcome to Otter 0.1.0!` instead of the base distro's name.

The package's identity is the *installed* one: `PRETTY_NAME="Otter 0.1.0"`,
never `(live)`. What makes a medium live is the medium, so
`airootfs/root/customize_airootfs.sh` appends the marker after pacstrap
(`Otter 0.1.0 (live)` on the ISO's console), and the package's own build fails
if `(live)` appears in the file it installs (CHA-162). A package ships what
every machine has; every machine but the ISO is not a live medium.

`/etc/os-release` rather than `/usr/lib/os-release` on purpose: os-release
consumers read `/etc` first, and `filesystem` owns `/usr/lib/os-release`, so
this package owns the distro's identity without fighting a base package over a
file. The upstream file stays where it is, which is also honest — the image
really is built from CachyOS and Arch packages (`ID_LIKE` says so).

`pkgver` is the distro version and the only place it is written: the PKGBUILD
generates `/etc/os-release` from it and fails the build if `ID` or `VERSION_ID`
does not come out right, so the file cannot drift from the package version.
mkarchiso appends the image's own `IMAGE_ID`/`IMAGE_VERSION` to that file while
building, which is image metadata rather than distro identity — it does not
change what the package installs.

### Building the repo

```
scripts/build-repo.sh          # makepkg -s every pkg/*/PKGBUILD, then repo-add
```

Output goes to `repo/` (gitignored, never committed):

```
repo/otter.db.tar.gz                          the pacman database
repo/otter-release-0.1.0-1-any.pkg.tar.zst    the package
```

The script is idempotent: a package whose artifact is already in `repo/` is not
rebuilt (`FORCE=1` rebuilds everything), and artifacts of superseded versions
are removed so the image carries one build of each package.
`scripts/build-iso.sh` runs it before every ISO build, so a clean checkout
builds end to end with one command.

### Bumping a package

1. Edit `pkg/<package>/PKGBUILD` — for `otter-release`, `pkgver` is the new
   distro version and `pkgrel` resets to `1` (bump only `pkgrel` for a change to
   the package that does not change the version).
2. `scripts/build-repo.sh` — the new artifact name means it rebuilds and
   `repo-add` replaces the entry for that package name.
3. `scripts/build-iso.sh` and boot the ISO with `scripts/run-qemu.sh`.

A version bump is deliberate: it is one reviewed line in the PKGBUILD, and it
is what `VERSION_ID` in the image reports.

### How the repo reaches the image, and why offline

`[otter]` serves `file:///usr/share/otter/repo` — a directory baked into the
image's squashfs. `scripts/build-iso.sh` stages a copy of this profile in its
work directory, copies `repo/` into `airootfs/usr/share/otter/repo` there, and
runs mkarchiso on that copy, so the profile in git stays clean. The build host
gets the same section pointed at `<repo>/repo` by rewriting that one `Server`
line, which is why the shipped `pacman.conf` is still the only pacman config in
the profile.

A baked-in directory is the honest v0.1 answer. The live environment has no
credentials to reach anything and the repo must resolve while the network is
still coming up, so `[otter]` resolves from the medium; the installer also
copies it onto the installed machine, so the target's `[otter]` keeps resolving
with no network at all.
`pacman -Sy` on the booted ISO therefore refreshes `otter` from the image
itself, and `pacman -Si otter-release` reports it from the `otter` repo.

When the repo becomes a hosted HTTPS one (v0.2), this section keeps its shape
and loses the rewrite: `Server = https://<host>/otter/x86_64`, published from
`repo/` by whatever builds it. Everything else — package layout, database name,
`packages.x86_64` entry — stays the same.

### Signatures

`[otter]` sets `SigLevel = Optional`. The repo is unsigned in v0.1: a signing
key committed to this repository would be the wrong design, and there is no
hosting yet to hold a private key, so packages from `[otter]` are verified by
SHA-256 only (`pacman -Qi otter-release` reports `Validated By : SHA-256 Sum`).
The relaxation is scoped to that one section — `[cachyos]`, `[core]` and
`[extra]` have no `SigLevel` of their own and inherit the `[options]` default of
`Required DatabaseOptional`, so their packages still have to be PGP-signed
(`pacman -Qi htop` reports `Validated By : MD5 Sum SHA-256 Sum Signature`). The
boot test proves the scoping both ways: the same unsigned package from the same
local server installs from `[otter]` and is refused when the same repo is
declared in a section without the relaxation.

The tradeoff: an unsigned local repo means those packages are trusted because
they are inside the ISO, so the ISO's own integrity is what protects them
(sha256 is printed by `build-iso.sh`; signing the ISO itself is a later step).
v0.2 should sign `repo/` with a dedicated key, ship the public half in an
`otter-keyring` package the image installs, and drop this line back to the
default — with the private key held by the publisher, never by this repo.

## Pinning

`linux-cachyos` and `mkinitcpio-archiso` are pinned to exact versions in
`packages.x86_64`; a repo bump fails the build with `target not found` instead
of producing an ISO that does not boot. To bump a pin, get the new version with
`pacman -Si linux-cachyos` (or `mkinitcpio-archiso`), update the `pkg=version`
line, then rebuild and boot-test with `scripts/build-iso.sh` and
`scripts/run-qemu.sh`. Each build writes the full resolved package list next to
the ISO as `out/otter-<date>-x86_64.pkgs.txt`.

## Naming

The distro and its ISO are **otter**, and every layer name follows from that:
the profile directory, the hostname, the ISO file and volume label
(`OTTER_<YYYYMM>`), the syslinux/EFI menu entries and `os-release`
(`NAME`/`PRETTY_NAME` `Otter`) all carry it. The always-on container daemon on
a server is **holt** (an otter's den) and the worker agents it keeps running
are **kits** (young otters); the group of hosts and clients holding together
over the tailnet is a **raft**. Distro packages use the `otter-*` namespace
(starting with `otter-release`) and the personal pacman repo section is
`[otter]`. These names are decided — do not rename any of them; the server
role's names are defined and used in `docs/design/server-role.md`.
