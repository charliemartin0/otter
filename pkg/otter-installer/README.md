# otter-installer

The program the otter live ISO runs on its console. It installs otter onto one
disk, joins the tailnet, applies the machine's role, and records the result in
`/etc/otter/host.conf` on the installed system.

Design: `docs/design/server-role.md` (D1, D2, D6, D8 and "To #6"). The server
steps are `pkg/otter-holt/README.md`'s ordered list, not a re-derivation.

## What it installs

One GPT disk, **UEFI + systemd-boot only**:

| Partition | Filesystem | Mount |
| --- | --- | --- |
| 1 GiB | FAT32 (`OTTER_ESP`) | `/boot` — systemd-boot, kernel, initramfs |
| rest | ext4 (`otter-root`) | `/` |

The profile proves both boot modes (`bios.syslinux`, `uefi.systemd-boot`); v0.1
installs the UEFI one because systemd-boot needs nothing but a FAT32 ESP with
files in it, while a BIOS install would depend on syslinux's ext4 boot-sector
support. An ISO booted in BIOS/legacy mode is told so and stops before touching
anything. No dual-boot, no LVM, no btrfs subvolumes, no encryption (v0.1's
stated risk, not its feature).

The base system is installed with `pacstrap` from the network mirrors the ISO
carries, plus `[otter]` from the ISO itself: `scripts/build-iso.sh` bakes the
repo into the image at `/usr/share/otter/repo`, the installer copies it onto
the target, so `pacman -S otter-holt` works on the installed machine with no
network and the installed `pacman.conf` is the same file the ISO was built
with.

## Network

`systemd-networkd` + `systemd-resolved` on DHCP, for the live environment and
for the installed system: one `/etc/systemd/network/20-wired.network` file, the
same one in both. The live ISO's bring-up is this file and two enabled units;
before it, the live environment had no network stack at all.

The **server** keeps that stack. The **client** switches its target to
`NetworkManager` when the desktop is installed (lib/desktop.sh): a laptop's
wifi, VPNs and the Plasma applet are all NetworkManager's, and a client left on
systemd-networkd would boot with a network applet that can see nothing. DNS
still goes through `systemd-resolved`, which both roles enable, via
`/etc/NetworkManager/conf.d/10-otter.conf` (`dns=systemd-resolved`).

Both roles therefore reach the network at first boot with no address configured
anywhere, which is also what `tailscale up` and, on the server, the first kit
image build need.

## Tailscale

Installed in the target, `tailscaled.service` enabled, and joined **from the
live environment** while the target is still a mount: `tailscaled` runs with
`--state=/mnt/var/lib/tailscale/tailscaled.state`, so the installed machine
boots already on the tailnet and `tailscale status` there is the same node.

Auth is one of two things, and neither is ever stored in a file:

- an auth key pasted at the prompt (hidden input) or supplied in the
  `TAILSCALE_AUTHKEY` environment variable. It reaches `tailscaled` as a command
  argument, is never echoed, and key-shaped text in Tailscale's output is
  redacted before it is printed: `tskey-…` tokens and the key identifier
  Tailscale names in `backend error: invalid key: API key <id> not valid`;
- no key: `tailscale up` prints a login URL, which the person at the console
  opens on any device to approve this machine.

`--advertise-tags=tag:raft-server` (server) or `tag:raft-client` (client) is
attempted; tags are fixed when an auth key is created, so a key without them
fails that specific request. The installer then joins untagged with
`--reset` — the failed attempt has already set `--advertise-tags` on the
backend, and `tailscale up` refuses to change any setting unless every
non-default flag is mentioned again — says so, and records
`OTTER_TAILSCALE_TAG_APPLIED=no` in `host.conf`, design D8's "auth key
permitting".

The tag a node ends up with comes from its auth key, not from the role: a
server key used to install a client produces a node tagged `tag:raft-server`
whatever the console says. When the node's actual tags do not contain the tag
the role expects, the installer says so and names the fix — mint a key carrying
the role's tag, or re-tag the node in the Tailscale admin console.

Failures are classified into sentences a person can act on: the key was
rejected (invalid, expired or used), a previous attempt left settings that
`--reset` has to clear, Tailscale ran out of time waiting for approval, and the
control plane cannot be reached. The classification reads Tailscale's error
lines, never the suggested command line it prints with them, which carries
`--auth-key` and `--timeout` and would otherwise read as a timeout. The installer then stops
unless the person at the console explicitly chooses to continue without a
tailnet; if they do, `host.conf` records `OTTER_TAILSCALE_JOINED=no` rather
than letting the machine look joined.

## Roles

**client** — the tailnet join (`tag:raft-client`), the `otter-client` package
from `[otter]`, `/etc/otter/host.conf`, and the motd a person at the console
reads. It checks that what it just installed is the thing that will boot: the
CLI is executable in the target, `/etc/ssh/ssh_config.d/50-otter.conf` exists,
and the target's `/etc/ssh/ssh_config` actually includes `ssh_config.d` — the
last one is what makes a plain `ssh <server>` bounded instead of hanging.

The client's desktop is the first client step, before the tailnet join:
`lib/desktop.sh` installs `files/desktop.packages` into the target (KDE Plasma
on Wayland, SDDM, PipeWire, Mesa, NetworkManager, and `otter-branding` for the
Otter identity), enables `sddm.service`, sets
`graphical.target`, and switches the target's network to NetworkManager. It
then asserts the pieces a boot to the desktop needs —
`startplasma-wayland`, `/usr/share/wayland-sessions/plasma.desktop`,
`display-manager.service` → `sddm.service`, `graphical.target`,
NetworkManager enabled — and stops with the missing piece named while the
console is still root on the live ISO.

The package list is data, not an array in the script, so
`.github/scripts/check-pins.sh` resolves it against the same repos an install
will use: a package that left the repos fails the ISO build, rather than the
install on a machine whose disk is already wiped. `docs/client-desktop.md` is
the person-facing page.

The **server** has the mirror-image assertion: `server_multi_user` in
`lib/desktop.sh` sets `multi-user.target` explicitly and fails the install if
`display-manager.service` exists or `sddm`, `plasma-desktop`, `plasma-workspace`
or `kwin` is installed in its target.

Design and the decisions behind it: `docs/design/client-role.md`.

The server role's `tailscale up` carries `--ssh` so a client can use Tailscale's
own identity-based SSH; the server's sshd stays (admin account only) for the
tailnet whose policy does not grant it.

**server** — `pkg/otter-holt/README.md` steps 1-7 in order:

1. `otter-agent` at uid 1000, subuid/subgid `100000-165535`, linger on (the
   linger file directly: `loginctl` cannot be asked inside a chroot), then the
   admin account at uid ≥ 1001 — the constraint that the agent user exists
   *first*;
2. `/var/lib/otter/kits/kit-1/{home,src,credentials}`, `1000:1000`;
3. `otter-holt`, `otter-raft` and `otter-first-boot` from `[otter]` (the
   target's own copy of the baked repo);
4. the kit image, built after the tailnet is up. The live environment builds it
   as the same uid 1000 with the target's agent home and `/var/lib/otter`
   bind-mounted at the paths the package uses, so the image storage and the
   image land in the target owned `1000:1000`;
5. `holt.service` enabled (not started: it starts at first boot), and
   `otter-first-boot.service` / `otter-first-boot-serial.service` enabled, so
   the first boot of the installed machine is the wizard;
6. **nothing.** Pairing used to be offered here; it is not any more. The
   installed machine pairs at its first boot (`otter-pair`: a QR, the link and
   the code, a fresh code on expiry, one line at the end), where the network is
   up and a failed approval costs nothing. The install ends on a screen that
   says that and stops. Whatever happens next - a skip, an approval that never
   lands - leaves a machine that boots, answers ssh and parks `holt.service` at
   `pairing-needed` with `sudo otter-pair` in the motd;
7. `/etc/otter/host.conf`.

The installer never edits `pkg/otter-holt/`. If the seam is wrong, that is a
change for #7.

## Per-host config

`/etc/otter/host.conf` on the installed machine, 0644, shell-sourceable and a
valid systemd `EnvironmentFile`:

    OTTER_ROLE=server|client
    OTTER_HOSTNAME=<host name>
    OTTER_TAILSCALE_NAME=<MagicDNS name>
    OTTER_TAILSCALE_TAG=tag:raft-server|tag:raft-client
    OTTER_TAILSCALE_JOINED=yes|no
    OTTER_TAILSCALE_TAG_APPLIED=yes|no
    OTTER_ADMIN_USER=<admin account>
    OTTER_TAILSCALE_STATE=/var/lib/tailscale/tailscaled.state
    OTTER_INSTALLED_AT=<UTC timestamp>
    OTTER_RAFT_SERVERS_TAG=tag:raft-server     # clients only

The last line is a client's one discovery input, and it is a tag rather than an
address: every tailnet member carrying it is a candidate server.

No host name, address or tailnet name is compiled into the installer beyond the
default host name `otter` it offers at the prompt.

## The console, and the escape hatch

`/root/.bash_profile` on the live ISO runs `otter-installer` on tty1 and on the
serial console, so a headless machine reaches it. Two consoles can both try:
the second one says an installer is already running, gives its pid and tty, and
stays a root shell. From there `otter-installer --takeover` takes over (refused
once the other one has started writing a disk), and running `otter-installer`
on its own starts again.

Exiting the installer — Ctrl-D at any question, or a "q" answer where one is
allowed — leaves a root shell on the live ISO: the documented way to look
around, `ip a`, mount the disk, or read the tailscaled log.

## Verification (on this host, never on the development machine)

    scripts/build-iso.sh
    # install: OVMF firmware, one empty target disk, user-mode networking
    qemu-system-x86_64 -enable-kvm -m 4G \
        -drive if=pflash,format=raw,readonly=on,file=/usr/share/edk2/x64/OVMF_CODE.4m.fd \
        -drive if=pflash,format=raw,file=ovmf-vars.fd \
        -drive file=target.qcow2,if=virtio \
        -cdrom out/otter-*.iso -boot d -serial unix:serial.sock,server,nowait
    # then boot the same disk with the same OVMF vars and no CD-ROM

The run behind AGEN-11 (issue #6) did exactly this: install, reboot from the
installed disk, `tailscale status`, `cat /etc/otter/host.conf`, and a
deliberately rejected auth key to prove the failure message. Serial logs:
`renders/AGEN-11/` in the captain drive.
