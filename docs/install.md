# Installing Otter

The Otter live ISO boots to a text installer on tty1 and on the serial console.
On the default path it asks **three questions**, installs in five named phases,
and ends on a screen that says what the machine does on its first boot.

The installer runs from the live environment and writes into a target disk
mounted at `/mnt`. It never installs itself onto the machine: the installed
system boots on its own, and the ISO is only needed again for a repair.

It starts on the console a person can see: **tty1 when the machine has a
display, the serial console when it has none** (and tty1 if it has neither).
The other console is a root shell and says where the installer is running; from
there `otter-installer` installs on that console, and `otter-installer
--takeover` takes over from one that has not started writing the disk.

## The three questions

| Question | Default (Enter accepts) |
| --- | --- |
| **Disk** | the first whole disk the installer can see, offered as `1` |
| **Role** | `server` |
| **Host name** | `otter` for a server, `otter-client` for a client |

The disk question carries the warning, because it is the one that cannot be
undone:

    ==> Target disk

      Everything on the disk you choose is erased: the partition table, any
      other operating system, every file on it. There is no undo.

        1) /dev/vda   32G  QEMU HARDDISK

      Disk (number, or /dev/...; Enter for 1):

There is no second "type ERASE" prompt: the default Enter accepts is the first
disk, and the summary printed immediately afterwards names the disk again before
anything is written. The live medium's own disk is never offered, and a disk
with anything mounted is refused.

The role decides what the machine is:

- **server** - the always-on machine that hosts a Capy worker (holt and a kit).
  It installs `otter-holt`, `otter-raft`, `otter-secret`, `otter-first-boot`,
  `otter-apps` and `otter-update`, builds the kit image, and boots headless
  (`multi-user.target`).
- **client** - a machine a person sits at. It installs KDE Plasma on Wayland,
  SDDM, PipeWire, Mesa, NetworkManager and the device firmware a real machine
  needs (Wi-Fi, GPU, Bluetooth; see [Device firmware](#device-firmware-client-role)),
  plus `otter-client`, the `otter-apps` picker and `otter-update`.

The host name is `/etc/hostname` and the name the machine gets on the tailnet
(MagicDNS). No address is ever configured anywhere.

## What is derived, not asked

- **The admin account** is `otter`. A 20-character password is generated, shown
  once on the final screen, and written to `/root/otter-initial-password` on the
  installed machine (mode 0600, root only) so a later root console or rescue can
  read it. Change it with `passwd` and delete that file.
  `--admin-user` and `--admin-password` (or `OTTER_ADMIN_PASSWORD`) override
  them; `--ssh-key FILE` installs a public key and refuses SSH passwords.
- **The tailnet is not joined at install time** and no key is asked for. Pairing
  owns a server's first boot, and `sudo otter-client join <key>` owns a client's
  tailnet join; the installer records `OTTER_TAILSCALE_JOINED="no"` in
  `/etc/otter/host.conf` and names the command on its final screen.
  For a scripted install, `TAILSCALE_AUTHKEY` in the live environment is used
  once (never echoed, never written to a file); a failed join is reported and
  does not stop the install.
- **No package question.** The role's package set is fixed, and its content is
  in the packages, not in the installer: `files/desktop.packages` and
  `files/client-firmware.packages` for a client's desktop and firmware, the
  `[otter]` packages for both roles.
- **No pairing.** The installed server pairs at its first boot; see
  [first-boot.md](first-boot.md).
- **The bootloader** follows the firmware the ISO booted under (see below).

## The phases

Every run installs in the same six steps, and each one is printed as it starts:

    ==>[1/6] partition - the partition table and the filesystems
    ==>[2/6] base - the base system and its package sources
    ==>[3/6] packages - the role packages
    ==>[4/6] configure - accounts, services and this host's identity
    ==>[5/6] bootloader - the kernel, the initramfs and the loader
    ==>[6/6] done - the summary

| Phase | What it does |
| --- | --- |
| `partition` | GPT layout for the firmware mode, filesystems, mount at `/mnt` (and the ESP at `/mnt/boot`), and the install state file |
| `base` | `pacman -Sy`, `pacstrap` of the base system, the `[otter]` repo staged onto the target, and the target's own pacman sources |
| `packages` | the role's packages: `otter-holt`/`otter-raft`/`otter-first-boot`/`otter-apps` on a server; the desktop set, the device firmware and `otter-client` on a client |
| `configure` | `/etc/fstab`, host name, locale and time zone, network stack, accounts (the agent user before the admin), sshd, the kit image, this host's `host.conf` and motd, the tailnet join when a key was supplied |
| `bootloader` | kernel and initramfs into `/boot`, then systemd-boot on the ESP or GRUB on the BIOS boot partition, with the entry and assertions |
| `done` | the summary, the initial password, what the machine does next, and the reboot |

Each finished phase is recorded on the target disk in `/.otter-install-state`:

    version=2
    disk=/dev/vda
    firmware=uefi
    role=server
    hostname=otter
    admin_user=otter
    completed=partition base packages configure bootloader done
    failed=
    started=2026-12-07T11:02:10Z
    updated=2026-12-07T11:09:44Z

The file holds no secret. It is what makes resume possible and what stops a
second run from wiping a machine that already boots.

## Device firmware (client role)

A real machine does not run on the kernel alone: its Wi-Fi, graphics and
Bluetooth each need a vendor blob from `/usr/lib/firmware` before the kernel
will bring them up. On Arch `linux-firmware` is only an **optional** dependency
of the kernel, so nothing installs it by accident - an installed client without
it boots to a desktop with no Wi-Fi and, on some machines, no accelerated
graphics. No VM run ever noticed, because virtio needs no firmware; a laptop
does. That is otter#79.

A client's `packages` phase therefore installs
[`files/client-firmware.packages`](../pkg/otter-installer/files/client-firmware.packages),
Arch's per-vendor splits rather than the `linux-firmware` meta package:

| Package | What a machine loads from it | Installed |
| --- | --- | --- |
| `linux-firmware-intel` | `iwlwifi` (Intel Wi-Fi, Wi-Fi 7 included), `i915` and `xe` GPU firmware | 142 MiB |
| `linux-firmware-nvidia` | the GSP firmware `nouveau` loads on NVIDIA GPUs | 104 MiB |
| `linux-firmware-amdgpu` | Radeon GPUs | 28 MiB |
| `linux-firmware-atheros` | Qualcomm Atheros Wi-Fi and Bluetooth (`ath10k`, `ath11k`, `qca`) | 53 MiB |
| `linux-firmware-broadcom` | `brcmfmac` Wi-Fi, cypress, `bnx2` ethernet | 13 MiB |
| `linux-firmware-mediatek` | MediaTek and Ralink Wi-Fi (`mt76`, `rt2x00`) | 37 MiB |
| `linux-firmware-realtek` | Realtek Wi-Fi (`rtw88`, `rtw89`), `rtlwifi`, `rtl_nic` | 9 MiB |
| `linux-firmware-other` | unsorted leftovers: DVB tuners, ISH, assorted devices | 21 MiB |
| `wireless-regdb` | the per-country channel and power limits `cfg80211` reads before it transmits (brings `iw`) | 0.3 MiB |
| `bluez`, `bluez-utils` | the Bluetooth daemon, enabled at boot, and `bluetoothctl`/`btmgmt`/`btmon` | 6 MiB |

That is **about 414 MiB installed and 396 MiB downloaded** per client, on top of
the desktop. The meta package it replaces is 419 MiB, so the split is not about
the size: the list says what a client is for, one family can be dropped without
arguing with a meta package, and a **server installs none of it** - it is a
wired, headless machine with no firmware work to do, and the installer fails the
install if a server target ever gets one of these packages.

The installer does not stop at installing packages: it resolves the firmware
names the *target's own* `iwlwifi` module asks kmod for against
`/usr/lib/firmware` (Arch ships them zstd-compressed, so `x.ucode` resolves
through `x.ucode.zst`), checks the GPU and Wi-Fi families are on disk, and fails
in the `packages` phase - while the console can still name the gap - if any of
it is missing.

What this proves is that the machine *has* what its hardware asks for. Whether a
card then associates, or a GPU reaches full clocks, is the card's and the
driver's business: no VM can answer it, and the answer arrives on real hardware.

Two things are deliberately not here:

- **Installing over Wi-Fi.** The live environment runs `systemd-networkd` with
  no NetworkManager and no `iwd`, and carries no firmware of its own, so a
  laptop with no ethernet port needs a USB dongle or a phone tether to install.
  Fixing that is a live-image decision (add `iwd` plus the Wi-Fi firmware
  families), not a firmware one; it is the second half of otter#79.
- **The KDE Bluetooth applet.** `bluedevil` is not in the desktop set, so a
  client's Bluetooth is usable from a console (`bluetoothctl`) and not from the
  panel. Adding it is a one-line change to `files/desktop.packages`.

## Resume

If a phase fails, the installer says which one and leaves the disk as the
finished phases left it:

    otter-installer: the install stopped in phase 'packages' (exit 1).
    The disk keeps everything the finished phases wrote; nothing else was changed.
    Fix the cause, then continue from here with:  otter-installer --resume
    (No reboot is needed: the live environment is still here.)

`otter-installer --resume` (or simply running `otter-installer` again, or
booting the ISO again and letting `/root/.bash_profile` start it) finds the
disk by the `otter-root` filesystem label, reads the state file, and continues
at the first phase that is not recorded. Finished phases are skipped and the
disk is **not** wiped:

    ==> Resuming
      An install is already started on /dev/vda, so nothing is wiped.
      firmware    UEFI: a 1 GiB EFI system partition with systemd-boot, one ext4 root
      role        server
      host name   otter
      admin       otter
      finished    partition base
      failed      packages
      continues   packages

      skip partition: already finished on this disk
      skip base: already finished on this disk
    ==>[3/6] packages - the role packages

A resume asks nothing: the disk, role and host name come from the state file.
Passing `--role`, `--hostname` or `--admin-user` with a value the install was
not planned with is refused, because a resume continues one plan rather than
editing it. Use `--force` to start again from scratch.

If the disk already carries a **finished** install, the installer reports it and
changes nothing:

    ==> Already installed
      disk         /dev/vda
      firmware     UEFI ...
      finished     2026-12-07T11:09:44Z
      Nothing was changed. Boot the installed machine, or install again from
      scratch (wiping it) with:  otter-installer --force

### What resume will not recover

- **A failure in the `partition` phase itself, before the state file is
  written.** There is nothing on the disk yet to continue from, so the next run
  starts from the beginning (and wipes, which is what it was doing anyway).
- **A disk that was repartitioned, formatted or wiped by something else.** The
  state file lives on the root filesystem it describes; if that filesystem is
  gone, the disk is not resumable.
- **The live environment's own state.** `/run/otter` is a tmpfs: a key file
  passed with `--ssh-key` does not survive a reboot of the live ISO. If the
  `configure` phase is the one being retried, pass it again.
- **A different firmware mode.** An install made under UEFI cannot be finished
  from a BIOS boot (or the reverse); the installer refuses rather than leaving a
  disk with no loader its firmware can start.
- **Anything outside the disk.** A tailnet key that expired, a network that is
  still broken, a missing mirror: the resume retries the phase with whatever is
  true now.

### Idempotency

Every phase can run again without harm, which is what makes resume safe:

- `pacstrap` and `pacman -S --needed` install what is missing and leave what is
  there;
- `configure_base` rewrites `/etc/fstab` whole (it does not append), and every
  other file it writes is written whole;
- the admin account is created only when absent, and its password comes from
  `/root/otter-initial-password`, so a repeat sets the same one;
- the kit image build is skipped when `otter-holt:local` is already in the
  target's agent home;
- `bootctl install` / `grub-install` and their entries are rewritten.

`otter-installer --phase <name>` re-runs one recorded phase on purpose, which is
how the idempotency of a finished phase is tested:

    otter-installer --phase bootloader

## Unattended installs: --auto

`otter-installer --auto` is the same program on the same code path with the
answers taken from the defaults instead of the console:

    otter-installer --auto                     # first disk, server, otter
    otter-installer --auto --disk /dev/nvme0n1 --role client --hostname desk

`--auto` never reads stdin. There is no prompt and no reboot countdown: the
machine reboots as soon as the summary is printed. `--no-reboot` keeps it in the
live shell instead.

Exit status is 0 when the install finished (or when a finished install was
reported and nothing was changed), non-zero with the failing phase named
otherwise. A fleet script retries the phase that failed rather than the whole
install:

    OTTER_ADMIN_PASSWORD="$(cat /run/secrets/otter-admin)" \
        otter-installer --auto --disk /dev/vda --role server --hostname otter-7 \
        || otter-installer --auto --resume

Use `OTTER_ADMIN_PASSWORD` rather than `--admin-password`: argv is visible in
`ps` and lands in a shell history. It is a secret, so set it in the environment
of the installing process only, and delete `/root/otter-initial-password` on the
installed machine once the password has been stored properly.

## UEFI and BIOS

The ISO itself carries both boot modes (`bios.syslinux` and
`uefi.systemd-boot`) and the installer installs into whichever one booted it.
The mode is evidence, not a guess: the kernel exposes `/sys/firmware/efi` only
when the firmware handed the kernel over through EFI. A UEFI machine whose ISO
was booted in legacy/CSM mode is a BIOS install, and gets the layout that its
boot will work with.

| | UEFI | BIOS / legacy |
| --- | --- | --- |
| Partition 1 | 1 GiB FAT32 ESP (`OTTER_ESP`), type `ef00` | 1 MiB BIOS boot partition, type `ef02` |
| Partition 2 | ext4 root (`otter-root`) | ext4 root (`otter-root`) |
| Mount | root at `/`, ESP at `/boot` | root at `/`, `/boot` a directory |
| Loader | systemd-boot (`bootctl install`) plus the removable-media copy at `EFI/BOOT/BOOTX64.EFI` for firmware that loses its NVRAM entry | GRUB `i386-pc` in the BIOS boot partition and `/boot/grub` |
| Entry | `/boot/loader/entries/otter.conf` | `/boot/grub/grub.cfg` |
| Packages | `efibootmgr` | `grub` |

The kernel and initramfs are built the same way in both modes
(`/boot/vmlinuz-<pkgbase>`, `/boot/initramfs-<pkgbase>.img`, from CachyOS's
`linux-cachyos`, which ships no mkinitcpio preset), and both entries pass
`console=tty0 console=ttyS0,115200n8` so a headless machine is reachable on
serial.

The `bootloader` phase asserts what it installed: the kernel and initramfs
exist, the loader's own files exist, partition 1 is a BIOS boot partition in
BIOS mode, and the console still reports the firmware mode the install was
planned with. A BIOS install on a disk with no BIOS boot partition, or an EFI
install on an ESP with no loader, fails at install time instead of at boot.

## Recovery

- **Lost the initial password.** Mount the installed disk from the live ISO and
  read `/root/otter-initial-password`:

      mount /dev/vda2 /mnt && cat /mnt/root/otter-initial-password

- **A phase failed and you rebooted.** Boot the ISO again (UEFI entry or legacy,
  the same mode as the install) and run `otter-installer --resume`.
- **The bootloader is wrong or missing.** `otter-installer --phase bootloader`
  re-runs the kernel/initramfs/loader step from the state file.
- **Start over.** `otter-installer --force` wipes the disk and installs again.

## See also

- [first-boot.md](first-boot.md) - the server's first-boot wizard and pairing
- [client-desktop.md](client-desktop.md) - the client's desktop and the join
- [raft.md](raft.md) - the server minting a client's join key
- `pkg/otter-installer/README.md` - the installer's own notes for developers
