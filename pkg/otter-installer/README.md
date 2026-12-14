# otter-installer

The program the otter live ISO runs on its console. It installs otter onto a
whole disk, or into a partition (or a piece of free space) alongside the
machine's existing system, applies the role, records the result in
`/etc/otter/host.conf` on the installed system, and tells the person what the
machine does next.

The person-facing page is `docs/install.md`. This one is for whoever changes the
installer.

Design: `docs/design/server-role.md` (D1, D2, D6, D8 and "To #6"). The server
steps are `pkg/otter-holt/README.md`'s ordered list, not a re-derivation.

## The questions

The default path asks four things on any console, and on a UEFI one a fifth
about encryption whose default depends on the role; every one has a default
Enter accepts:

| Question | Default |
| --- | --- |
| Target (the disk list with each disk's free space, and the erase warning) | the first whole disk, `1` |
| Role | `server` |
| Host name | `otter` (server) / `otter-client` (client) |
| Keyboard layout | the live session's own (`live_keymap`, `us` on a stock ISO) |
| Encrypt the root (UEFI only) | **yes** for a client, **no** for a server |

The default follows the role because the machines differ: a client is a laptop
somebody carries, a server is a headless box where a passphrase at every boot is
hostile and the tailnet is the boundary. `--encrypt` and `--no-encrypt` answer
the question for a script, and an unattended install never asks: `--auto
--encrypt` (with `OTTER_LUKS_PASSPHRASE`) is the only way to encrypt there. A
BIOS console is not asked, and `--encrypt` there refuses: `/boot` is inside the
root filesystem on that layout, so GRUB would have to decrypt the root before
reading its own menu.

A fifth flag, `--keep-esp`, changes the whole-disk shape rather than adding a
question: it keeps partition 1 as the ESP, deletes every other partition, makes
one (optionally LUKS2) root as partition 2 and a 2 GiB `OTTERISO` partition as
partition 3, and removes the previous system's loaders, UKIs and NVRAM entries
from the ESP before writing its own. The new table is rehearsed with `sgdisk
--pretend` and compared against the plan before anything is written. It is a
migration shape, not a conversion: no existing root filesystem is encrypted in
place.

The target question's prompt text has not changed, so an existing console driver
still answers it; a partition name instead of a number is the alongside path,
and a second question (the ESP) appears only for that path.

The admin account is `otter` with a password chosen and confirmed before any
disk write (`--auto` requires `OTTER_ADMIN_PASSWORD`; `--admin-user`, `--admin-password` and
`--ssh-key` override), the role's package set is fixed, and there is no tailnet
key prompt and no pairing. `lib/state.sh` holds the phase bookkeeping;
`otter-installer` holds the questions and the phase bodies.

The target question is the only destructive one and carries its own warning in
place of a second "type ERASE" confirmation: the default is the first disk, and
the plan screen names the target again - with what it will and will not write -
before `partition` runs.

## Targets: a disk, a partition, or free space

`lib/target.sh` holds all three (`TARGET_MODE` = `disk`, `partition`, `space`)
and the rule that separates them: a whole disk is the installer's to
`sgdisk --zap-all`, and anything else is not. An alongside install formats the
partition it was given, and mounts the machine's existing ESP instead of making
one; its loader copy, kernel and initramfs live in `/EFI/otter` on that ESP and
its entry in `/loader/entries/otter-<PARTUUID>.conf`, so another system's loader
and fallback path are untouched. `loader.conf` is the exception: it is written
only when `esp_has_own_loader` finds no systemd-boot menu to join, and a loader
that is not systemd-boot (Limine, GRUB) does not read it, so such a machine's
own boot is unchanged. `docs/install.md` (The EFI system partition) explains why
the kernel must be on FAT at all - otter#89.

Free space is the one place the installer changes a table it does not own, so it
does it through a rehearsal: `sgdisk --pretend` first, compare the table it would
produce with the real one (`partition_table_is_additive`: every existing row
unchanged, exactly one new row in the expected slot), and only then run it. The
real table is compared again afterwards.

Every decision about whether a device may be a target is `target_problem` in the
same file - one lsblk line per device, no writes - and it is re-read by
`assert_partition_ready` immediately before the first `mkfs`, so a partition
that changed while the questions were being answered is refused rather than
formatted.

## The preflight: nothing is written until every answer is known

The partition phase is the one phase that cannot be undone, so every refusal is
read before it: `validate_admin_answer` at the disk question, `validate_answers`
in a resume, and `validate_install_plan` before the plan screen and again at the
top of `phase_partition`. Together they cover

- the admin account (`admin_name_problem`): an empty or invalid name, `root` or
  `otter-agent`, is refused rather than left for `useradd` after the erasure
  (CHA-237). `validate_username`'s returns are explicit for the same reason: a
  bare chain of tests answered with its last one, so every name `getent` did not
  know - the empty one included - was "valid";
- the supplied admin password (`admin_password_problem`): at least 8 characters
  and no line break, which `chpasswd` would read as a second account;
- the root passphrase (`needs_new_passphrase`, `luks_read_new_passphrase`): one
  the run creates is collected and checked here, before `sgdisk`, and the
  partition phase reuses the file instead of asking after the erasure;
- the layout (`disk_layout_problem`, `keeping_esp_problem`,
  `free_space_problem`): the fixed whole-disk layout against the disk's size,
  the takeover's own rehearsal, and the free space the new partition needs;
- the loader (`bootloader_problem`): the firmware the console booted, an ESP
  that can be mounted as FAT, its room, and the live medium's kernel pair for a
  takeover. `assert_boot` still reads the finished disk; this reads the same
  requirements while nothing has been written.

A failure after that is a phase failure (a mirror, a kernel build), and the disk
keeps the phases that finished. Every failing exit path - `die`, a signal, a
phase failure - unmounts the target and closes the mapper it opened
(`cleanup_target`, `luks_close`), and says which device it removed: a mapping
left open keeps the container busy and blocks the retry (CHA-239). A finished
install with `--no-reboot` is the one release that stays mounted, because the
screen says it is.

A `--target` run only resumes the install on the device it named
(`probe_install`, `target_scope_problem`): the search is narrowed to that disk,
and a root that came back from anywhere else is refused instead of continued
(CHA-236).

## What it installs

A GPT disk in the layout the firmware booted under, or - alongside - the
partition you name plus the ESP that exists (lib/target.sh):

| | UEFI | BIOS / legacy |
| --- | --- | --- |
| Partition 1 | 1 GiB FAT32 (`OTTER_ESP`), type `ef00` | 1 MiB BIOS boot partition, type `ef02` |
| Alongside | the existing ESP is used as it is; nothing is created | refused: GRUB's i386-pc install writes the MBR |
| Partition 2 | ext4 root (`otter-root`), mounted at `/`; inside a LUKS2 container with `--encrypt` | ext4 root (`otter-root`), mounted at `/` (never encrypted) |
| `/boot` | the ESP | a directory on the root filesystem |
| Loader | systemd-boot, plus `EFI/BOOT/BOOTX64.EFI` for firmware that loses its NVRAM entry | GRUB `i386-pc` in the BIOS boot partition |

The mode comes from `/sys/firmware/efi`, which the kernel exposes only when the
firmware booted it through EFI. A UEFI machine booted through CSM is a BIOS
install. `assert_boot` re-checks the evidence at the end, so an install cannot
finish with a loader its firmware would not start. No LVM and no btrfs
subvolumes, and no bootloader editing outside what is listed above: an
alongside install never runs `grub-install` or touches another system's menu.

The base system is installed with `pacstrap` from the network mirrors the ISO
carries, plus `[otter]` from the ISO itself: `scripts/build-iso.sh` bakes the
repo into the image at `/usr/share/otter/repo`, the installer copies it onto
the target in the `base` phase and installs it there in the same phase, so the
`packages` phase resolves `otter-holt`/`otter-client`/`desktop.packages` from
the target's own `pacman.conf` with no network.

## Phases, the state file, and resume

Six steps, recorded on the target filesystem at `/.otter-install-state` as each
one finishes:

    partition  base  packages  configure  bootloader  done

`partition` writes the layout, the filesystems and the state file; `base` the
base system and the target's pacman sources; `packages` the role's packages;
`configure` fstab/host name/locale/network/accounts/sshd/kit image/host.conf;
`bootloader` the kernel, the initramfs and the loader; `done` the summary, the
password and the reboot. The file holds the plan (`disk`, `firmware`, `role`,
`hostname`, `admin_user`) and `completed=`, `failed=`, timestamps — never a
secret.

The state file is the difference between a retry and a reinstall. A run against
a disk that carries one reads the plan, mounts the existing filesystems, skips
every recorded phase, and continues at the first one that is missing. That is
`--resume`; a plain re-run does it by itself, and a finished install is reported
rather than overwritten (`--force` overwrites). A failure before `partition`
finished leaves nothing to resume, which is honest: there is nothing on the disk
to keep.

A record only continues a plan of the **same layout**. A run that asks for a
whole-disk takeover (`--keep-esp`) over a record from an install that went into
one partition of that disk is not a resume: the takeover keeps partition 1 and
deletes every other partition, the recorded root among them, so the record is
dropped (`recorded_plan_superseded`, `state_forget`) and the install starts from
`partition`. `--force` is not the answer there — `--auto` takes the record's own
`target_mode` and `keep_esp`, so `--force --keep-esp` would install *beside* the
disk's existing layout instead of taking it over (otter#185).

Every phase is written to be repeatable: `pacman --needed`, `pacstrap` into an
existing root, whole-file writes in `configure_base` (fstab is not appended to),
`getent`-guarded account creation, a kit image build skipped when
`otter-holt:local` is already in the target's agent home, and loaders that can
be installed again. `--phase <name>` re-runs one on purpose, which is how the
tests below check it.

`--auto` takes the same defaults on the same code path with no console reads and
no reboot countdown; `--target` (`--disk` still works), `--free`, `--esp`,
`--wipe-partition`, `--role`, `--hostname`, `--admin-user`, `--admin-password`,
`--ssh-key`, `--encrypt`, `--no-encrypt`, `--no-reboot` are the rest of the interface
(`--help`).

`--auto` with a partition target takes the sole ESP on that partition's disk and
refuses when there are two: guessing which ESP is the machine's is not a default
worth having.

## Encrypted root (`lib/crypt.sh`)

The root filesystem can live inside a LUKS2 container instead of directly on
its partition. The partition phase then writes the header first
(`cryptsetup luksFormat --label otter-root`), opens it as `/dev/mapper/otter`,
and makes the ext4 filesystem on the mapper; the boot phase passes
`cryptdevice=PARTUUID=<root partition>:otter root=/dev/mapper/otter` to both
loaders, and the installed initramfs (with `keyboard keymap` ahead of
`encrypt`) asks for the passphrase on the console before mounting root.

Three invariants the code exists to hold:

- **The passphrase never touches the disk, argv or a transcript.** It is typed
  with `ask_secret` (echo off, one entry), stored 0600 under `RUN_DIR`, handed to
  `cryptsetup` as `--key-file`, and removed as soon as the mapper is open.
  `--auto` reads `OTTER_LUKS_PASSPHRASE`; the state file records
  `encrypted=yes`, never the passphrase.
- **A locked install is found by its container label.** The ext4 label is
  unreadable while the container is closed, so the LUKS2 header carries
  `otter-root` and `otter_root_parts` finds the partition by it. The probe then
  asks for the passphrase once, opens the container and reads
  `/.otter-install-state` inside it.
- **A container with no filesystem inside is an unfinished install, not a
  machine and not somebody else's data.** `is_otter_luks` (type + label) is
  what allows the installer's own container as a target at all;
  `has_root_filesystem` is what tells a half-created container from a
  finished one. `--resume` refuses and names it; a rerun with `--encrypt` opens
  it and creates the filesystem; `--force` is the only path that re-encrypts a
  container that already has a root in it.

`tests/run.sh` pins the two command lines, the hooks line, the state file's
`encrypted=yes`/`root_partuuid=`, the label rule and all three
`prepare_encrypted_root` cases.

## Network

`NetworkManager` + `systemd-resolved`, in the live environment and on both
roles. The live environment needs it because a machine with no ethernet socket
has to associate before it can install anything, and systemd-networkd cannot
associate at all; the client needs it for the desktop's Wi-Fi, VPNs and applet;
and a server is a machine in a cupboard that may have no socket either.
NetworkManager hands DNS to `systemd-resolved` (`conf.d/10-otter.conf`,
`dns=systemd-resolved`), which is also where `tailscaled` puts MagicDNS and
split DNS - so there is one resolver and nothing races for `/etc/resolv.conf`.

Wired, USB and tethered devices need no configuration: NetworkManager's default
is DHCP on any ethernet-like device, so `en*`, `eth*` and `usb*` come up by
themselves. A USB adapter or a phone tether is a normal way to install a machine
with no socket, and before #96 the live profile's glob missed `usb0`.

Wireless is `lib/network.sh` plus `otter-wifi` (its own package, shared with
`otter-first-boot`). The rule the installer follows: **a network is asked for
only when there is none**, so a wired machine keeps exactly the prompts it had. When there is no link, the person gets a numbered scan, a name for a hidden
network, and a passphrase read with the echo off; the connection is then copied
onto the installed machine (`0600`, root, `permissions=` stripped) so that
machine comes up on the same network by itself. A Wi-Fi passphrase lives only in
that keyfile - never in argv, a log, or `/.otter-install-state`.

`otter-installer-gui` uses the same seam, so the window and the console join a
network the same way: `--wifi <ssid>` names it and `OTTER_WIFI_PASSPHRASE`
carries the secret (the window writes it to a 0600 file and passes
`--passphrase-file` to `otter-wifi`, exactly as `wifi_from_environment` does).
`--describe`'s `network` fact is what tells a front end whether the question is
needed at all.

## Tailscale

Installed in the target and `tailscaled.service` enabled, but **not joined
here**. Pairing owns a server's first boot and `otter-client join <key>` owns a
client's join, so the install asks nothing about the tailnet and `host.conf`
records `OTTER_TAILSCALE_JOINED="no"`.

One path stays for automation: a `TAILSCALE_AUTHKEY` in the live environment is
used once by `tailscaled` (never echoed, never written to a file), and a failed
join is reported and does not stop the install. The join still goes through
`lib/role.sh`'s proven machinery: `--advertise-tags` for the role, an untagged
`--reset` retry when the key cannot grant the tag (recording
`OTTER_TAILSCALE_TAG_APPLIED=no`), and a classifier that turns Tailscale's
output into a sentence a person can act on. Key-shaped text in that output is
redacted before it is printed.

The tag a node ends up with comes from its auth key, not from the role: a
server key used to install a client produces a node tagged `tag:raft-server`
whatever the console says. When the node's actual tags do not contain the tag
the role expects, the installer says so and names the fix.

## Roles

**client** — the `otter-client` package from `[otter]`, the desktop from
`files/desktop.packages`, the device firmware from
`files/client-firmware.packages` (`lib/firmware.sh`), `/etc/otter/host.conf`,
and the motd a person at the console reads.

The firmware step is the one a VM cannot justify: virtio needs no firmware, so
every pre-#79 run passed while an installed client on real hardware had no
Wi-Fi. `linux-firmware` is an *optional* dependency of the kernel on Arch, so
the list has to name Arch's per-vendor splits explicitly; `assert_client_firmware`
then resolves the target's own `iwlwifi` firmware names against
`/usr/lib/firmware` (zstd-compressed, so `x.ucode.zst` counts) and checks the
GPU and Wi-Fi families are on disk. `assert_server_firmware` is the other half,
rewritten by #74 and #177. A server target must always carry the two GPU families
(`files/server-firmware.packages`): the server #177 was found on had an RTX 3090
as its only display, and without `linux-firmware-nvidia` nouveau cannot train its
DisplayPort link, so it booted to a black screen - a role is not a statement
about hardware. It must also carry the Wi-Fi families and `regulatory.db` when
the machine has a radio (`files/server-wifi-firmware.packages`) - a headless
machine in a cupboard with no socket joins Wi-Fi or it cannot be reached at all -
and it must not carry either of those without a radio, or a Bluetooth daemon,
which nothing on it pairs with. The files are separate for exactly that reason.
`assert_client_install` checks that what it just installed is the thing that will
boot: the CLI is executable in the target, `/etc/ssh/ssh_config.d/50-otter.conf`
exists, and the target's `/etc/ssh/ssh_config` actually includes
`ssh_config.d` — the last one is what makes a plain `ssh <server>` bounded
instead of hanging.

`lib/desktop.sh` is split along the phase line: `install_client_desktop_packages`
downloads and installs the set (in `packages`), and `configure_client_desktop`
enables `sddm.service` and sets `graphical.target` (in `configure`). The network
stack is no longer part of it: both roles get NetworkManager, configured once by
`configure_network_manager` (lib/network.sh) in the `configure` phase, and a
server gets `networkmanager` and `otter-wifi` installed by
`install_server_network` in `packages` (otter#74). `assert_client_desktop` then checks
the pieces a boot to the desktop needs — `startplasma-wayland`,
`/usr/share/wayland-sessions/plasma.desktop`, `display-manager.service` →
`sddm.service`, `graphical.target`, NetworkManager enabled — and stops with the
missing piece named while the console is still root on the live ISO.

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

**both roles** — the power stack: `power-profiles-daemon`, `python-gobject` (what
`powerprofilesctl` imports) and `otter-power`, installed by `install_power_stack`
in `packages` and asserted by `assert_power_stack` in `configure` (`lib/power.sh`).
The rule itself is `otter-power`'s, by role: a client is balanced on AC and
power-saver on battery, a server is performance always. The installer's job is
the one thing a package cannot enforce on its own — before installing, it looks
on the *target* for tlp, auto-cpufreq, tuned or system76-power and, finding one,
installs neither the driver nor the command, prints which daemon won, and records
it in `/var/lib/otter/power-driver`. One owner of the same state, or a report
saying who has it. `docs/power.md` is the person-facing page.

**server** — `pkg/otter-holt/README.md` steps 1-7 in order, in the phases the
installer now prints:

1. `otter-agent` at uid 1000, subuid/subgid `100000-165535`, linger on (the
   linger file directly: `loginctl` cannot be asked inside a chroot), then the
   admin account at uid ≥ 1001 — the constraint that the agent user exists
   *first* (`configure`);
2. `/var/lib/otter/kits/kit-1/{home,src,credentials}`, `1000:1000`
   (`configure`);
3. `otter-holt`, `otter-raft`, `otter-first-boot`, `otter-apps` and
   `otter-panel` from `[otter]` (the target's own copy of the baked repo)
   (`packages`);
4. the kit image, built as the same uid 1000 with the target's agent home and
   `/var/lib/otter` bind-mounted at the paths the package uses, so the image
   storage and the image land in the target owned `1000:1000` (`configure`;
   skipped when the image is already there, which is what makes a repeated
   `configure` cheap);
5. `holt.service` enabled (not started: it starts at first boot),
   `otter-first-boot.service` / `otter-first-boot-serial.service` enabled, so
   the first boot of the installed machine is the wizard, and
   `otter-panel.service` / `otter-panel.socket` enabled, so the machine answers
   the panel from its first boot (`configure`);
6. **nothing.** Pairing used to be offered here; it is not any more. The
   installed machine pairs at its first boot (`otter-pair`: a QR, the link and
   the code, a fresh code on expiry, one line at the end), where the network is
   up and a failed approval costs nothing;
7. `/etc/otter/host.conf` (`configure`).

The collector is wired but not configured: `otter-panel` is installed and its
loop and socket are enabled, so the machine answers `/run/otter/panel.sock` from
its first boot. The fleet's session count needs a Capy API key, which the
installer does not install - without one the view says `configured: false` with
the reason, never a zero. Mint a key under Settings -> API in the app and follow
the comments in `/etc/otter/panel.conf` (`/etc/otter/panel-capy.key`, 0600, root).

The installer never edits `pkg/otter-holt/`. If the seam is wrong, that is a
change for #7.

## Per-host config

The state file names the partition (`target=`, `target_mode=`, `esp=`) as well
as the disk, because an alongside install is one partition among several on a
disk that is not the installer's, and `encrypted=`/`root_partuuid=` say whether
that partition is a LUKS2 container and how the boot entry names it. A resume
searches partitions for the `otter-root` label and refuses to guess when there
is more than one.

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

`OTTER_TAILSCALE_NAME` is the machine's own host name until it joins the tailnet
(it is the name it will carry there). The last line is a client's one discovery
input, and it is a tag rather than an address: every tailnet member carrying it
is a candidate server.

No host name, address or tailnet name is compiled into the installer beyond the
host name its role default offers.

## A front end over the same phases

The graphical installer (Rune, `pkg/otter-installer-gui`) is a front end, not a
second installer: it asks the questions, then runs this program with the answers
as flags. Two interfaces exist so it never has to decide anything itself.

**`--describe`** prints this machine as one JSON document and exits. It reads
block devices and writes nothing; it needs no console (a front end asks before a
person has answered anything), no root beyond what reading the disks takes, and
none of the live ISO's install tools - `sgdisk`, `pacstrap`, `arch-chroot`,
`genfstab` - so it answers on an installed machine or a CI runner as well as on
the ISO. `--json` is accepted beside it for the family's habit
(`otter-status --json`); the document is JSON either way, and `--json` without
`--describe` is refused rather than ignored.

```
{
  "schema": 1,
  "firmware": "uefi",                     # the mode the install would use
  "bootloader": "systemd-boot",            # what that mode installs: "grub" on legacy BIOS
  "live_medium": "/dev/sdb" | null,        # the medium we booted from, if visible
  "disks": [                               # exactly list_target_disks
    {"dev": "/dev/vda", "size": "30G", "model": "QEMU HARDDISK" | null,
     "free": "20G", "free_bytes": 21474836480,
     "medium": false,                      # this disk carries the live session
     "refusal": null,                      # target_problem's sentence, or null
     "takeover": {                         # the --keep-esp shape on this disk
       "available": true,                  # takeover_refusal says nothing
       "keeps": "/dev/vda1",               # partition 1, the ESP
       "deletes": ["/dev/vda2", "/dev/vda3"],
       "sentence": "…is kept and never formatted…",   # takeover_sentence
       "refusal": null},
     "partitions": [                       # in table order
       {"dev": "/dev/vda1", "size": "1G", "fstype": "vfat", "label": "OTTER_ESP",
        "mountpoint": "", "parttype": "c12a7328-…", "is_esp": true,
        "refusal": null}]}],
  "esp_candidates": [                      # exactly esp_candidates, with
    {"dev": "/dev/vda1", "size": "1G", "fstype": "vfat", "label": "",        # esp_problem
     "mountpoint": "", "refusal": null, "room_refusal": null}],              # and esp_room_problem
  "otter_roots": ["/dev/vda2"],            # partitions labelled otter-root
  "encryption": {
    "supported": true,                     # UEFI, and cryptsetup is in this image
    "refusal": null,                       # encryption_refusal's sentence, or null
    "defaults": {"server": false, "client": true}},  # encryption_default_for_role
  "network": {
    "up": true,                            # network_in_live_env: a route and a resolver
    "refusal": null}                       # no_link_message, or null when up
}
```

`bootloader` is the loader that firmware mode installs - `systemd-boot` on UEFI,
`grub` on a legacy BIOS - so a window names the boot chain instead of asking
about it, and `--describe` on a machine that booted the ISO through CSM says
`grub` while the same machine in UEFI mode says `systemd-boot`.

`takeover` is the confirm screen's paragraph before a disk is erased, and it is
the installer's own: `available` is `takeover_refusal`'s verdict (UEFI, partition
1 is an ESP, something else to replace), `keeps`/`deletes` name the partitions
by the evidence in this same document, and `sentence` is `takeover_sentence`'s
paragraph, which `show_plan` spells out as rows on the console. A window renders
that sentence — it never assembles its own list of what goes — and does not start
an install whose takeover this disk cannot take. The checks that need `sgdisk`,
the live medium and a room measurement stay in `keeping_esp_problem`, which runs
before the first write.

`encryption` is the question a window may not ask twice: `supported` is whether
this install can put its root in a LUKS2 container at all, `refusal` is the
sentence the console dies with when it cannot (a BIOS boot, or a live image
without cryptsetup), and `defaults` is `encryption_default_for_role`'s answer
for each role: the default Enter accepts at the console's own encryption
question. A window greys the question out with the console's words and
pre-selects the console's answer, which is why both come from `lib/crypt.sh`
(`encryption_refusal`, `encryption_default_for_role`) rather than from the front
end.

`network` is the fact only the installer can know and the one that decides
whether an install can start: `ensure_network` runs before the disk question
because `base` and the role's packages come from the mirrors, so a machine with
no link writes nothing. `up` is the same probe the installer settles on, and
`refusal` is `no_link_message` in full when it is false. A window uses it to ask
for Wi-Fi where the console asks for it (otter#185); a front end that ignores the
key is no worse off than before it existed.

The guarantee that matters: **every refusal in this document is the sentence
the installer would print**, not a re-wording. A front end that paraphrases a
refusal is a front end that lies about somebody's disk, so `tests/run.sh` asserts
equality against the function itself - `target_problem`, `esp_problem`,
`esp_room_problem`, `boot_loader`, `takeover_refusal`, `takeover_sentence`,
`encryption_refusal`, `encryption_default_for_role`. The document is additive: a consumer may
ignore keys it does not know, and `schema` moves only when an existing key
changes meaning.

**`--progress-fd N`** writes one JSON line per phase event to file descriptor N
while the install runs, so a front end can follow what it started:

```
{"event":"phase","phase":"partition","state":"start","index":1,"count":6,"seconds":0,"exit":0}
{"event":"phase","phase":"partition","state":"finished","index":1,"count":6,"seconds":12,"exit":0}
{"event":"failed","phase":"configure","state":"failed","index":5,"count":6,"seconds":0,"exit":19}
```

A `finished` line's `seconds` is that phase's own duration; a `failed` line
carries the failing phase and the process's exit status. Without the flag this is
a no-op and the console output is exactly what it was. A caller that closes the
descriptor does not disturb the install: a failed write is ignored.

Both are shape-neutral, which is why they landed before the window: a Calamares
module or a GTK app would consume the same two interfaces, and neither of them
can drift from the phase machine, because neither of them is one.

## Tests

`tests/run.sh` covers what can be wrong before a disk is touched: the
preflight (the admin name and password, the layout floor, the firmware and ESP
requirements, the passphrase collected before the write, the target scope of a
resume, and the cleanup order on the way out), the
firmware-to-layout decision, both loader entry formats (systemd-boot paths are
relative to the ESP, GRUB's to the root filesystem), an encrypted root's
command line and initramfs hooks, the client's firmware
package list by name (a line lost there is a client with no Wi-Fi, and no VM run
would notice), password selection, the default host names, the state
file/phases — including that marking a phase twice records it once and that the
next phase after a partial run is the right one — and, since #81, which devices
may be a target at all, the free-space rehearsal's additive check, and the rule
that decides whether a shared ESP's `loader.conf` is ours to write. A whole
machine is described by one stubbed `block_attrs` line per device, so all of it
runs as an unprivileged user with no disks. It needs no root, no disk and no
network, and `makepkg` runs it through
`check()` on every build, so `scripts/build-repo.sh` (and the ISO job in CI)
runs it.

## The console, and the escape hatch

`/root/.bash_profile` on the live ISO runs `otter-installer` on the console a
person can see: tty1 when there is a display (`/sys/class/graphics/fb0`), the
serial console when there is not, tty1 when there is neither. Both getty
services autologin root, but only one console starts the installer, so a
headless machine is not blocked by an installer sitting unanswered on an
invisible tty1 - the race that used to make `--takeover` mandatory on serial.
The other console is a root shell that names the installer's console. Two
installers can still be started by hand: the second one says an installer is
already running, gives its pid and tty, and stays a root shell. From there `otter-installer --takeover` takes over (refused
once the other one has started a phase), and running `otter-installer` on its
own starts again.

Exiting the installer — Ctrl-D at a question, Ctrl-C during the reboot
countdown, or `--no-reboot` — leaves a root shell on the live ISO: the
documented way to look around, `ip a`, mount the disk, or read
`/run/otter/tailscaled.log`.
