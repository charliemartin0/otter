# Installing Otter

The Otter live ISO boots to a text installer on tty1 and on the serial console.
On the default path it asks **three questions** - the disk, the role and the
host name - plus, on a UEFI console, one about encrypting the root whose default
depends on the role. It installs in five named phases and ends on a screen that
says what the machine does on its first boot.

The default target is a whole disk, which is erased and laid out as Otter's own.
A machine that already runs something - the laptop you actually use - can take
Otter **alongside** it instead: point the installer at a partition (or at some
of a disk's free space) and nothing outside that partition is written. See
[Installing alongside an existing system](#installing-alongside-an-existing-system).

The installer runs from the live environment and writes into a target filesystem
mounted at `/mnt`. It never installs itself onto the machine: the installed
system boots on its own, and the ISO is only needed again for a repair.

It starts on the console a person can see: **tty1 when the machine has a
display, the serial console when it has none** (and tty1 if it has neither).
The other console is a root shell and says where the installer is running; from
there `otter-installer` installs on that console, and `otter-installer
--takeover` takes over from one that has not started writing the disk.

## The questions

| Question | Default (Enter accepts) |
| --- | --- |
| **Disk** | the first whole disk the installer can see, offered as `1` |
| **Role** | `server` |
| **Host name** | `otter` for a server, `otter-client` for a client |
| **Keyboard layout** | the **live session's own** layout (`us` on a stock ISO) |
| **Encrypt the root** (UEFI consoles only) | **yes** on a client, **no** on a server |

The keyboard layout is asked because the machine must boot on the layout the
person can type: it is written to the console (`KEYMAP` in `vconsole.conf`), the
desktop (`LayoutList` in `/etc/xdg/kxkbrc`), the X11 greeter
(`/etc/X11/xorg.conf.d/00-keyboard.conf`, which the SDDM login screen reads
instead of kxkbrc), and the initramfs (`/keymap.bin`, where an encrypted root's
passphrase is typed) - four copies of one answer, and `otter-verify` checks that
the first three agree. `localectl list-keymaps` prints every layout the image
carries, and the question refuses one it does not (a typo must not become a
machine whose passphrase nobody can type). `--keymap NAME` answers it without a
console, and `--auto` takes the live session's layout, which is what
`OTTER_KEYBOARD_LAYOUT` overrides for a harness.

The encryption question is asked last, because it names the partition
(`/dev/vda2`, or the partition an alongside install was given) and the plan
screen repeats it. Its default follows the role:

| Role | Default | Why |
| --- | --- | --- |
| client | **yes** | a laptop somebody carries is the machine that gets lost or stolen |
| server | **no** | a passphrase at every boot of a headless box is hostile, and its boundary is the tailnet |

`--encrypt` and `--no-encrypt` answer it without a console, and `--auto` never
asks at all (only `--encrypt` turns encryption on there). A BIOS/legacy console
is not asked: on that layout `/boot` is inside the root filesystem, so the
loader would have to decrypt the root before it could read its own menu, and
`--encrypt` there refuses rather than leaving a disk that might not boot. Boot
the ISO in UEFI mode for an encrypted root. See [Encrypted root](#encrypted-root).

The disk question carries the warning, because a whole disk cannot be undone:

    ==> Target disk

      Everything on the disk you choose is erased: the partition table, any
      other operating system, every file on it. There is no undo.

        1) /dev/vda        32G  QEMU HARDDISK          free: 20G
        2) /dev/nvme0n1     1T  SAMSUNG                free: none

      To keep what is already on this machine, answer with a partition
      (/dev/nvme0n1p5), or "<disk> <size>" to make one in a disk's free
      space ("/dev/nvme0n1 40G"). Only that partition is written.

      Disk (number, or /dev/...; Enter for 1):

There is no second "type ERASE" prompt: the default Enter accepts is the first
disk, and the summary printed immediately afterwards names the disk again before
anything is written. The live medium's own disk is never offered, and a disk
with anything mounted is refused. The `free:` column is how much unallocated
space each disk has, which is what an alongside install would use.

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
  them; `--ssh-key FILE` installs a public key and refuses SSH passwords. The
  account name must be a usable one and a supplied password at least 8
  characters with no line break: both are refused before the disk question, so
  a run that cannot create the account never reaches a disk.
- **The tailnet is not joined at install time** and no key is asked for. Pairing
  owns a server's first boot, and `sudo otter-client join <key>` owns a client's
  tailnet join; the installer records `OTTER_TAILSCALE_JOINED="no"` in
  `/etc/otter/host.conf` and names the command on its final screen.
  For a scripted install, `TAILSCALE_AUTHKEY` in the live environment is used
  once (never echoed, never written to a file); a failed join is reported and
  does not stop the install.
- **The network is a question only when there is none.** A machine that already
  has a link - a cable, a USB adapter, a tether - is asked nothing extra by the
  network step; the installer waits about twenty seconds for a lease before it
  decides there is none, because a live console starts before DHCP has landed.
  A machine that really has no link is
  asked for a Wi-Fi network before any disk is offered for wiping, because the
  packages come over it; the passphrase is never echoed, and it is stored only
  in the NetworkManager profile that goes onto the disk (0600 root). Nothing
  about the network goes into `/.otter-install-state`.
- **No package question.** The role's package set is fixed, and its content is
  in the packages, not in the installer: `files/desktop.packages` and
  `files/client-firmware.packages` for a client's desktop and firmware, the
  `[otter]` packages for both roles.
- **No pairing.** The installed server pairs at its first boot; see
  [first-boot.md](first-boot.md).
- **The keyboard layout is one value in four places**, asked once:
  `KEYMAP` in `vconsole.conf`, `LayoutList` in `/etc/xdg/kxkbrc`,
  `XkbLayout` in `/etc/X11/xorg.conf.d/00-keyboard.conf` (the greeter is X11),
  and the keymaps inside the initramfs (the `keyboard` and `keymap` hooks in
  `files/mkinitcpio.conf`). The initramfs is where an encrypted root's
  passphrase is typed, so the installer asserts the map is in it before it
  finishes, and the configure phase asserts the desktop and the greeter got the
  same layout - it refuses to leave a machine whose disk nobody could open or
  whose login screen types on another layout.
- **The bootloader** follows the firmware the ISO booted under (see below).

## Encrypted root

A UEFI install can put the root filesystem inside a **LUKS2** container: the
fourth question, or `--encrypt` / `--no-encrypt`. The question's default follows
the role (on for a client, off for a server - see
[the questions](#the-questions)), and both roles are offered it: a home server is
the machine with the most to lose, but it is also the one nobody sits in front
of to type a passphrase.

What happens to the disk:

    /dev/vda1  1 GiB FAT32 ESP   the kernel and initramfs, unencrypted
    /dev/vda2  LUKS2 container   the ext4 root filesystem inside it

The ESP cannot be encrypted: the firmware, the loader and the kernel have to be
readable before anybody can type a passphrase. Everything else - `/home`,
`/var/lib/otter/kits`, the admin account, the generated password file - is on
the encrypted root.

At boot the kernel's `encrypt` hook asks for the passphrase on the console
before the root is mounted, once per boot. The kernel command line is
`cryptdevice=PARTUUID=<root partition>:otter root=/dev/mapper/otter`, so the
container is named by its partition UUID rather than by a device name. The
installed initramfs carries `keyboard` and `keymap` ahead of `encrypt`, so a
passphrase can be typed on a keyboard the initramfs has brought up.

The passphrase is asked for **once** at the console with echo off, is handed
to `cryptsetup` through a 0600 file in the live environment's tmpfs (never
argv, so it is not in `ps`), and is removed as soon as the container is open.
It is not written to the disk, the state file or a log. An `--auto` install
takes it from `OTTER_LUKS_PASSPHRASE`, and never prompts.

Things worth knowing before choosing it:

- **A forgotten passphrase is the data.** There is no recovery key, no TPM
  seal and no key on the ESP: the passphrase is the only way in. Keep a copy
  somewhere that is not the machine.
- **No swap and no hibernation.** The layout has no swap; that is unchanged by
  encryption and means the machine suspends to RAM only.
- **An alongside install encrypts only its own new partition.** The existing
  system, its ESP and its boot loader are untouched, exactly as an unencrypted
  alongside install leaves them.
- **The initramfs asks once.** There is no second-stage prompt and no keyfile
  in the initramfs. A machine that has to boot unattended cannot use this yet.
- **BIOS consoles are refused**, for the reason in [UEFI and BIOS](#uefi-and-bios).

## Installing alongside an existing system

The default path takes a whole disk and erases it. A machine that already runs
something gets the other path: name a **partition**, and Otter is installed into
it while everything else - the other operating systems, their files, their boot
entries - stays exactly as it was.

    otter-installer --target /dev/nvme0n1p5

or, at the question, answer with the partition instead of a number:

    Disk (number, or /dev/...; Enter for 1): /dev/nvme0n1p5

An alongside install is a **UEFI** install. It uses the EFI system partition the
machine already boots from, because a new one would mean editing a partition
table that belongs to the system already there. A BIOS/legacy console can only
take a whole disk: a BIOS install writes the disk's master boot record, and that
record is the existing system's.

### What it writes, and what it does not

The plan screen says it before anything happens. For a partition target (shown
with encryption on):

    ==> Plan
      installs into /dev/nvme0n1p5 (40G, no filesystem), formatted ext4
                   and labelled otter-root: it becomes this machine's Otter root
      encrypted    /dev/nvme0n1p5: LUKS2, the passphrase is typed at every boot
                   only that partition is encrypted: the ESP, the existing
                   system and its boot loader are not touched
      partition    the table on /dev/nvme0n1 is not changed: no partition is created,
                   resized, moved or renumbered
      esp          /dev/nvme0n1p1 (300M free) is used as it is, never formatted:
                   adds /EFI/otter (one subdirectory of its own) and one
                   loader entry; a firmware entry 'Otter' only when this ESP
                   has no loader of its own to list the entry in
      not touched  any other partition, on this disk or any other; your existing
                   boot loader, its menu entries and its default entry; the live medium
      firmware     UEFI: systemd-boot and the kernel in /EFI/otter on /dev/nvme0n1p1,
                   one ext4 root in /dev/nvme0n1p5
      ...

With `--free 40G` instead of a partition, the plan says what the table gains:

      installs into one new 40G partition in the free space on /dev/nvme0n1,
                   formatted ext4 and labelled otter-root
      partition    the table on /dev/nvme0n1 gains that one partition; every existing
                   partition keeps its number, its start and its size

Nothing is written before that screen, and its ten-second Ctrl-C window stops
the run with every disk unchanged. (A whole-disk install keeps its shorter
five-second window: it is the default path and nothing about it changed.)

### Taking over a disk and keeping its ESP

`--keep-esp` is the shape for a machine that already boots something and should
stop booting it while keeping its EFI system partition: the disk that runs
omarchy, taken over by Otter without a second disk and without a partition
editor. It keeps partition 1, consumes everything else and leaves room at the
end:

| Partition | What it becomes |
| --- | --- |
| 1 | kept as it is: the existing ESP, never formatted |
| 2 | everything else as one root, ext4 labelled `otter-root`, inside a LUKS2 container when `--encrypt` |
| 3 | 2 GiB FAT32 labelled `OTTERISO`, type `8300`, at the end of the disk |

Partition 3 is the disk's own copy of the installer, and the menu is given an
entry that starts it: systemd-boot cannot read inside an ISO, so
`/EFI/otter/iso/vmlinuz-linux` and `initramfs-linux.img` are copied to the ESP
from the live medium and `/loader/entries/otter-iso.conf` boots the kernel with

    archisobasedir=arch img_dev=/dev/disk/by-partuuid/<p3> img_loop=/otter.iso

so the file at `/otter.iso` on partition 3 is loop-mounted and the installer
runs from this disk with no USB stick. The ISO file itself is not on a USB
medium (the stick *is* the image, not a file inside it), so it is copied when
one is named - `OTTER_ISO_SOURCE=<file or block device>` for the installer, or a
`*.iso` file on the live medium's mount - and the entry is written either way: a
later `cp otter.iso /mnt/p3/otter.iso` is all it needs. Nothing about that
changes where the machine boots: `otter.conf` is still the default entry, and
the ISO entry is the second line of the menu.

The plan screen lists every partition it is about to delete, by number and by
what is on it, so the ten-second window is spent reading that list rather than a
summary of it. Partition 3 holds the installer that travels with the machine:
the ISO file can live there and be re-run from the boot menu without a USB
stick. It is written last, after the root exists, so a run that fails earlier
leaves a disk with no ISO partition rather than a stale one.

The ESP is cleaned before Otter writes to it: `EFI/limine`, `EFI/refind`,
`EFI/GRUB`, `EFI/systemd`, `EFI/BOOT`, `EFI/Linux`, `EFI/otter`, `loader/`,
`limine.conf` and the `.efi` files that belong to those loaders are removed,
along with every Otter firmware entry NVRAM holds, and then - and only then -
systemd-boot, the kernel, the initramfs and exactly one `Otter` firmware entry
are written. A takeover also removes every `/EFI/<vendor>` directory on the ESP,
because it deleted every operating system on that disk - a Windows loader whose
Windows partition is gone is exactly the second menu option that points at
nothing. Nothing outside `/EFI` is touched, except the previous loaders' own files at the
root of the ESP (`limine.conf`, its `.before-installer` copies and a stray
kernel pair). An ESP shared with an earlier Otter install also loses that
install's `loader/entries/otter-*.conf`: a reinstall into a reformatted
partition gets a new PARTUUID, so last time's entry names a root that no longer
exists. Anything on the ESP that is not one of those paths is left alone,
including another operating system's own loader in its own directory.

Nothing is written until a rehearsal agrees with the plan: `sgdisk --pretend`
writes the new table to a scratch copy, and the installer refuses unless
partition 1 is unchanged in number, start and size, every other old partition is
gone, and the new rows are exactly the root and the ISO partition. The firmware's
own boot entries for this disk go too, except the one Otter writes: an entry
whose device path names a partition the takeover deleted is a menu option that
leads nowhere, whatever operating system it belonged to. A disk whose
partitions would not fit, or whose partition 1 is not an ESP, is refused before
that.

A resume reads the shape back from the install state file (`keep_esp=yes`), so
`--resume` finishes the takeover it started; passing `--keep-esp` at a resume of
a different shape is refused rather than silently ignored.

**What it cannot do.** Otter does not convert a root filesystem into a LUKS2
container in place: there is no shrink-then-encrypt path, and `--keep-esp`
always creates its root from scratch, so the existing system's files are gone
when the run starts, not encrypted. Copy what you need off the machine first.
`/boot` also stays on the unencrypted ESP, because the kernel has to be readable
before anybody can type a passphrase; the room that costs is the same room an
unencrypted install uses. See [Encrypted root](#encrypted-root).

### The EFI system partition

Otter adds these to the ESP and nothing else:

| Path on the ESP | What it is |
| --- | --- |
| `/EFI/otter/systemd-bootx64.efi` | Otter's own loader, in its own directory |
| `/EFI/otter/<partition-uuid>/vmlinuz-<kernel>`, `initramfs-<kernel>.img` | this install's kernel and initramfs, one directory per Otter root so two roots on one ESP cannot overwrite each other |
| `/loader/entries/otter-<partition-uuid>.conf` | the entry that starts them |
| `/loader/loader.conf` | only on an ESP where Otter found no menu of its own to join: the default entry and timeout of Otter's own loader |

`EFI/systemd` (another system's loader) and `EFI/BOOT` (its firmware fallback)
are never written. `loader/loader.conf` is written only on an ESP that already
belongs to nobody's systemd-boot menu - the one file outside `/EFI/otter` that a
bootloader other than the one Otter installed could read. On a machine whose
loader is not systemd-boot nothing reads it, so that machine's own boot is
unchanged; see the paragraph on FAT below.

Otter ends up in one of two boot menus, and the installer says which one when it
finishes:

- **The machine already boots a systemd-boot from that ESP** (Arch, CachyOS and
  most systemd-boot distros): the entry joins that menu, `loader.conf` is left
  alone, its default entry is unchanged, and nothing is added to the firmware.
  Reboot and pick *Otter* in the menu you already use.
- **The ESP has no systemd-boot of its own** (a GRUB, rEFInd or Limine system, or
  an ESP that has never been used): Otter installs its own loader at
  `/EFI/otter/systemd-bootx64.efi`, makes its own entry the default of its own
  menu, and writes the firmware boot entry `Otter` pointing at it, so the
  machine's boot menu (F12, F11 or whatever it offers) starts Otter directly.

**The kernel and initramfs have to be on FAT.** Whatever starts them has to be
able to read the filesystem they are stored on, and the bootloaders Arch and
CachyOS package can read very little. Limine 12.11.3 as Arch ships it carries
drivers for FAT and ISO9660 only - `strings -a /usr/share/limine/BOOTX64.EFI |
grep -ciE 'ext2|ext4'` returns 0 - so a kernel on ext4 panics with `Failed to
open kernel with path '...'` whatever path syntax the entry uses. That is why
this install keeps its kernel and initramfs on the ESP and never on the ext4
root. An alongside install on an ESP that belongs to another bootloader
therefore has two shapes: Otter's own systemd-boot copy under `EFI/otter`,
started from its own firmware entry; or the existing loader's menu with an entry
that points at a kernel on FAT - the ESP, or a FAT partition. A Limine ESP gets
the first shape, because Limine's own menu (`/limine.conf` at the ESP root) is
not one Otter recognises and can join: Limine's menu and its default entry are
untouched, and Otter appears in the firmware boot menu instead. The measurement
and the four panicking path spellings are on otter#89.

If the firmware refuses that entry, the install still finishes and says so on
the console, with the exact command to add it by hand:

    efibootmgr -c -d /dev/nvme0n1 -p 1 -L Otter -l '\EFI\otter\systemd-bootx64.efi'

The ESP needs **100 MiB free** for the kernel, the initramfs and the loader.
That is measured before the plan screen (read-only) and again before the kernel
is written; an ESP with less is refused rather than filled. A 100 MB ESP that a
Windows install filled is the usual case: free space on it, or name a second ESP
with `--esp /dev/...`.

### Which partitions may be a target

Refused, before anything is written:

| Partition | Why |
| --- | --- |
| anything with a filesystem on it | that is another system's data; `--wipe-partition` says you mean it |
| LUKS, LVM, RAID, swap, ZFS | another system's storage, never destroyed even with `--wipe-partition` (a LUKS2 container labelled `otter-root` is this installer's own, and is a target) |
| a mounted partition | something is using it |
| an EFI system partition | that is the boot partition, not a root filesystem |
| one on the live medium | that is the ISO you are running from |
| under 8 GiB | too small for the base system and the role's packages |
| free space that is not free, or not on a GPT disk | there is nothing to install into |

A partition between 8 and 20 GiB installs and is warned about: a desktop client
wants 20 GiB or more.

### Installing into free space

`--free SIZE` (with a disk as the target) creates one partition of that size in
the disk's unallocated space. It is the safest of the three: the only change is
one new partition.

That is not a promise, it is a check. `sgdisk --pretend` rehearses the exact
command in memory first, and the table it would produce is compared with the
real one: every existing partition must keep its number, its start, its end, its
type and its name, and exactly one new partition may appear. Only then is the
command run, and the real table is compared again afterwards. A command that
would move, resize or renumber anything is refused with the disk untouched.

The partition goes in the first free region large enough. Two adjacent free
gaps are not merged: if the disk's free space is fragmented, name a size that
fits one region, or create the partition yourself and use `--target`.

### Undoing it

Nothing outside the new partition and the ESP paths above was written, so
undoing it is deleting what was added: remove the partition (or the files on
it), delete `/EFI/otter` and `/loader/entries/otter*.conf` from the ESP, and
drop the firmware entry:

    efibootmgr -v                    # find the BootNNNN line whose label is Otter
    efibootmgr -b NNNN -B            # delete that entry

The other system's bootloader was never touched, so nothing else needs undoing.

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
| `partition` | the filesystems and the mount at `/mnt` (and the ESP at `/mnt/boot`), and the install state file: a whole-disk install writes a GPT layout first, an alongside install formats the partition it was given (or creates one in free space) and changes nothing else; an encrypted install writes the LUKS2 header first and makes the filesystem inside the mapping |
| `base` | `pacman -Sy`, `pacstrap` of the base system, the `[otter]` repo staged onto the target, and the target's own pacman sources |
| `packages` | the role's packages: `otter-holt`/`otter-raft`/`otter-first-boot`/`otter-apps` on a server; the desktop set, the device firmware and `otter-client` on a client; and, on both, the power stack (`power-profiles-daemon` and `otter-power`) unless another power daemon already owns the machine, in which case the install reports which one won instead ([power](power.md)), and Docker (see [Docker on both roles](#docker-on-both-roles)) |
| `configure` | `/etc/fstab`, host name, locale and time zone, network stack, accounts (the agent user before the admin), sshd, the kit image, this host's `host.conf` and motd, the role's power policy, the tailnet join when a key was supplied |
| `bootloader` | kernel and initramfs into `/boot`, then systemd-boot on the ESP or GRUB on the BIOS boot partition, with the entry and assertions |
| `done` | the summary, the initial password, what the machine does next, and the reboot |

Each finished phase is recorded on the target disk in `/.otter-install-state`:

    version=4
    target=/dev/vda2
    target_mode=disk
    disk=/dev/vda
    esp=/dev/vda1
    firmware=uefi
    role=server
    hostname=otter
    admin_user=otter
    encrypted=yes
    root_partuuid=8f0c2a51-...
    completed=partition base packages configure bootloader done
    failed=
    started=2026-12-07T11:02:10Z
    updated=2026-12-07T11:09:44Z

`target` is the partition the install actually lives in and `target_mode` is
how it was chosen (`disk`, `partition` or `space`); `disk` is the disk that
partition is on and `esp` the EFI system partition it adds its loader to, and
`encrypted=yes` says the root filesystem is inside a LUKS2 container on it
(`root_partuuid` names that partition on the kernel command line). An
alongside install is one partition among several, and the file says which one
rather than assuming the disk is the installer's. The file holds no secret. It
is what makes resume possible and what stops a second run from wiping a machine
that already boots.

### Docker on both roles

Both roles install `docker`, `docker-buildx` and `docker-compose`, the same way
they install `git`, `gh` and `aws`: on the role's own package list in
[`lib/role.sh`](../pkg/otter-installer/lib/role.sh), which is the one list both
installer surfaces read. The engine package does not depend on buildx (an
optdepend of it) or on docker-compose (a package of its own), so the list names
both, and `docker compose` and `docker buildx` exist on a fresh machine rather
than being the first thing missing.

`docker.service` is enabled in the `configure` phase, next to
`tailscaled.service`: enabled, not started, so the first boot starts it and an
install never talks to a daemon that is not up yet. Nobody is added to the
`docker` group - membership of that group is root, and the installer adds no
supplementary group to any account - so the command is `sudo docker ps`.

Docker is a tool on the machine, not the kit's runtime: `otter-holt` still
builds and runs its image with rootless podman (design D1).

## The terminal and the shell (client role)

A client's terminal is **kitty** and its shell is **fish**, with the
**oh-my-posh** prompt engine and its `1_shell` theme. All three are in the
client's desktop package set (`files/desktop.packages`); the server role installs
none of them, because a server is reached over SSH or `tailscale ssh` and its
console is where a person debugs a POSIX shell.

| What | Where it comes from | What it does |
| --- | --- | --- |
| `kitty` | `extra` | the terminal; Plasma opens it for every "open a terminal" |
| `fish` | `extra` | the admin account's login shell |
| `otter-oh-my-posh` | `[otter]`, a pinned release binary | `oh-my-posh` plus `/usr/share/oh-my-posh/themes/1_shell.omp.json` |
| `/etc/xdg/kitty/kitty.conf` | `otter-branding` | JetBrains Mono, 11pt, 0.98 opacity |
| `/etc/fish/config.fish` | `otter-branding` | the prompt, in interactive sessions only |
| `kdeglobals` `[General]` | `otter-branding` | `TerminalApplication=kitty`, `TerminalService=kitty.desktop` |

Three things are worth knowing:

- **The login shell is the account's, not kitty's setting.** The installer
  creates the admin with `-s /usr/bin/fish` and lists `/usr/bin/fish` in
  `/etc/shells`, so `chsh` works and kitty - which runs `$SHELL` - starts fish.
  A client whose account got the old shell is stopped by the configure phase's
  assertion, not discovered later by a person looking at a bash prompt.
- **Autosuggestions and completion need no plugin.** They are built into fish
  and on by default: history suggestions appear as you type, `Ctrl-F` (or the
  right arrow) accepts one, and Tab completes from fish's own completion set.
  Nothing in this image installs or configures a completion package for it.
- **Konsole is not installed.** Nothing required it (`pacman -Qi konsole` lists
  no required-by), and the image no longer ships an Otter Konsole profile. The
  one thing that misses it is Kate's embedded terminal view, which needs
  KonsolePart: `pacman -S konsole` brings that panel back, and it does not
  change the default terminal.

Going back is two commands on the installed machine: `chsh -s /bin/bash` for the
shell, and `sudo pacman -S konsole` (then set it in System Settings → Default
Applications → Terminal emulator) for the terminal.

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
| `sof-firmware` | the Intel SOF DSP's blobs and topologies: the sound card a Meteor Lake laptop's speakers sit behind (otter#169) | 55 MiB |
| `wireless-regdb` | the per-country channel and power limits `cfg80211` reads before it transmits (brings `iw`) | 0.3 MiB |
| `bluez`, `bluez-utils` | the Bluetooth daemon, enabled at boot, and `bluetoothctl`/`btmgmt`/`btmon` | 6 MiB |

That is **about 469 MiB installed and 398 MiB downloaded** per client, on top of
the desktop. The meta package it replaces is 419 MiB, so the split is not about
the size: the list says what a client is for, and one family can be dropped without
arguing with a meta package.

`sof-firmware` is the one entry that is not a `linux-firmware` split. An Intel
laptop from Broadwell onward drives its speakers through the Sound Open Firmware
DSP, not plain HDA: the kernel asks for `intel/sof-ipc4/<platform>/sof-*.ri` and
a topology file, and registers no sound card until it has both.
`linux-firmware-intel` does not carry them, and nothing makes the package
mandatory, so a client installed without it boots with a `Dummy Output` sink and
no audio at all (otter#169). The UCM configuration that describes the codecs
arrives anyway: `alsa-ucm-conf` is a hard dependency of `alsa-lib`, which
`pipewire-alsa` installs.

A **server installs two lists**, and the difference between them is the two bugs
that taught us where a role stops being information (otter#74, otter#177).

**Every server gets the GPU families**
([`files/server-firmware.packages`](../pkg/otter-installer/files/server-firmware.packages)):
`linux-firmware-nvidia` and `linux-firmware-amdgpu`. A role is not a statement
about hardware. The server otter#177 was found on had an RTX 3090 as its only
display, and without `linux-firmware-nvidia` nouveau cannot train its DisplayPort
link, so the installed machine booted to a black screen — the same absence the
live medium showed as `DP link training failed, ret -1` before the installer
window had a card to draw on. A second Radeon that cannot load its blobs fails
`early_init`, and a failed second card must not take the console with it either.

**The Wi-Fi half follows the radio**
([`files/server-wifi-firmware.packages`](../pkg/otter-installer/files/server-wifi-firmware.packages)):
`linux-firmware-intel`, `-atheros`, `-broadcom`, `-mediatek`, `-realtek` and
`wireless-regdb`, installed only when the machine has a radio. A server is not
exempt from the network — a machine in a cupboard with no ethernet socket has to
join Wi-Fi, or it cannot pair, cannot be reached and cannot be installed — but the
five families are ~250 MiB that would load onto nothing on a box with a cable.
`linux-firmware-intel` carries the `i915`/`xe` GPU blobs as well; that is the price
of Intel Wi-Fi, not a mistake. `assert_server_firmware` fails the install if the
GPU families are missing, if the Wi-Fi half is missing on a machine with a radio,
if it is present on one without, or if a Bluetooth daemon, which nothing on a
server pairs with, reached the target.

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

- **Installing over Wi-Fi.** The live environment runs NetworkManager with its
  `wpa_supplicant` backend and carries the Wi-Fi firmware families (Intel,
  Atheros, Broadcom, MediaTek, Realtek) plus the regulatory database, so a
  machine with no ethernet socket associates from the console. The installer
  asks for the network **only when there is no link**: it lists the networks it
  can see, takes a number or a hidden network's name, and reads the passphrase
  with the terminal's echo off. That connection is then carried onto the disk -
  the NetworkManager profile the install used is copied into the target, mode
  0600 root - so the installed machine comes up on the same network by itself
  and its first boot has a link to pair over.

  A USB network adapter or a tethered phone needs nothing at all: the live DHCP
  profile matches `en* eth* usb*`, so `enx<mac>`, `enp0s20f0u1` and `usb0`
  come up by themselves.

  What no VM can answer is whether *your* card's driver, firmware blob,
  regulatory domain or WPA3 mode work. The image proves the software path; the
  card proves itself on real hardware.

- **A server with no cable.** Both roles run NetworkManager, so the same
  `otter-wifi` command works on an installed server as on the live ISO: it scans,
  takes a number, and reads the passphrase with echo off. A server installed over
  Wi-Fi comes up on that network by itself, because the installer carries the
  profile onto the disk whichever role it installs. There is no `.network` file
  to hand-edit any more: NetworkManager brings up a DHCP connection for an
  ethernet device on its own, and the motd of an installed server names the
  command:

        sudo otter-wifi connect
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
root filesystem by the `otter-root` label - the *partition*, not the disk -
reads the state file, and continues at the first phase that is not recorded.
An encrypted install's container carries that label too, so the resume asks
for its passphrase once, opens it, and then reads the state file inside.
Finished phases are skipped and the target is **not** wiped:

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

If more than one partition on the machine carries an `otter-root` label, the
installer refuses to guess and lists them; name the one to continue with:

    otter-installer --resume --target /dev/nvme0n1p5

A resume asks nothing else: the target, role and host name come from the state
file.
Passing `--role`, `--hostname` or `--admin-user` with a value the install was
not planned with is refused, because a resume continues one plan rather than
editing it. Use `--force` to start again from scratch: it shows the recorded
answers (role, host name, admin, target) and asks, so a reinstall does not
silently keep a layout or a name it was told last time.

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
- **A failure between `luksFormat` and `mkfs`.** The container exists and is
  labelled `otter-root`, but there is no filesystem inside it and so no state
  file: nothing in it is finished and nothing can be resumed. The next run says
  exactly that - `--resume` refuses and names the container - and a plain run
  with `--encrypt` opens it with its existing passphrase and creates the
  filesystem in it. A container that already has a root filesystem in it is
  never formatted again without `--force`.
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
- `bootctl install` / `grub-install` and their entries are rewritten;
- the LUKS2 container is opened once and the filesystem on the mapping is
  written whole, so a resumed `partition` phase finds its own container rather
  than creating a second one.

`otter-installer --phase <name>` re-runs one recorded phase on purpose, which is
how the idempotency of a finished phase is tested:

    otter-installer --phase bootloader

## Unattended installs: --auto

`otter-installer --auto` is the same program on the same code path with the
answers taken from the defaults instead of the console:

    otter-installer --auto                     # first disk, server, otter
    otter-installer --auto --target /dev/nvme0n1 --role client --hostname desk
    otter-installer --auto --target /dev/nvme0n1p5 --esp /dev/nvme0n1p1 --role client
    otter-installer --auto --encrypt           # a LUKS2 root; passphrase from the environment
    otter-installer --auto --no-encrypt        # never ask, never encrypt (the default)
    otter-installer --auto --keep-esp --encrypt # take over a disk and keep its ESP

`--keep-esp` takes over the whole disk while keeping partition 1 as the ESP; it
is a whole-disk install, so it takes `--target <disk>`, not a partition. The
passphrase still comes from `OTTER_LUKS_PASSPHRASE`, as with any `--auto
--encrypt` run.

`--disk` is the old name of `--target` and still works.

An alongside install needs the ESP named when the machine has more than one:
`--auto` will not guess between two EFI system partitions. On a machine with a
single one it is used automatically.

`--auto` never reads stdin. There is no prompt and no reboot countdown: the
machine reboots as soon as the summary is printed. `--no-reboot` keeps it in the
live shell instead.

An encrypted `--auto` install takes the root passphrase from
`OTTER_LUKS_PASSPHRASE` in the live environment - never argv, because argv is in
`ps`. It is used to write the LUKS2 header and is not stored on the target, in
the state file or in a transcript; a run without the variable refuses before
anything is written.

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

Every answer is validated before the first byte is written: the account, the
password, the encrypted root's passphrase, the layout and the loader
requirements. A failure after that point is a phase failure, and the failing
exit path unmounts the target and closes the LUKS mapping it opened, naming the
device, so a retry does not find `/dev/mapper/otter` still in use.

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
| Partition 2 | ext4 root (`otter-root`); inside a LUKS2 container when `--encrypt` | ext4 root (`otter-root`) |
| Mount | root at `/`, ESP at `/boot` | root at `/`, `/boot` a directory |
| Loader | systemd-boot (`bootctl install`) plus the removable-media copy at `EFI/BOOT/BOOTX64.EFI` for firmware that loses its NVRAM entry | GRUB `i386-pc` in the BIOS boot partition and `/boot/grub` |
| Entry | `/boot/loader/entries/otter.conf` | `/boot/grub/grub.cfg` |
| Packages | `efibootmgr` | `grub` |

A `--keep-esp` takeover is the whole-disk UEFI column with the first two rows
replaced by the shape above (kept ESP, one root, an ISO partition at the end),
its loader in `/EFI/otter` like an alongside install, and the previous system's
loaders and UKIs removed from the ESP first. The kernel and initramfs still go
on the ESP, which is why `/boot` is not encrypted there either.

An alongside install is the UEFI column with two differences: it does not
create partition 1 (it uses the ESP that exists, and adds `/EFI/otter` to it
rather than `/boot`'s root), and the loader entry points at
`/EFI/otter/vmlinuz-<pkgbase>` instead of `/vmlinuz-<pkgbase>`. A BIOS console
cannot do an alongside install at all: GRUB's `i386-pc` install writes the MBR.
It cannot encrypt its root either: `/boot` is inside the root filesystem there,
so GRUB would have to unlock the LUKS2 container before it could read its own
menu, and this installer refuses `--encrypt` on a BIOS console instead of
shipping that unproven path.

The kernel and initramfs are built the same way in both modes
(`/boot/vmlinuz-<pkgbase>`, `/boot/initramfs-<pkgbase>.img`, from CachyOS's
`linux-cachyos`, which ships no mkinitcpio preset), and the console line is
role-aware: a **server** passes `console=tty0 console=ttyS0,115200n8` so a
headless machine is reachable on serial, while a **client** passes only
`console=tty0`. A client is a laptop with a display and no serial port, and a
`console=ttyS0` there makes systemd start `serial-getty@ttyS0` against a port
with nothing behind it, which agetty then restart-loops every boot. The live
ISO keeps both consoles on purpose — that is what makes a VM test reachable.

The `bootloader` phase asserts what it installed: the kernel and initramfs
exist, the loader's own files exist, partition 1 is a BIOS boot partition in
BIOS mode, and the console still reports the firmware mode the install was
planned with. A BIOS install on a disk with no BIOS boot partition, or an EFI
install on an ESP with no loader, fails at install time instead of at boot.

## Recovery

- **Lost the initial password.** Mount the installed root from the live ISO and
  read `/root/otter-initial-password` (the partition is the one the install
  reported, `/dev/vda2` for a whole-disk install). An encrypted root is opened
  first:

      cryptsetup open /dev/vda2 otter
      mount /dev/mapper/otter /mnt && cat /mnt/root/otter-initial-password

- **Which partition is Otter's?** `blkid -L otter-root` prints it, wherever it
  was installed. An encrypted install prints two devices once it is open: the
  container (the partition) and the ext4 filesystem inside it (`/dev/mapper/otter`).
  The partition is the one to `cryptsetup open`.

- **A phase failed and you rebooted.** Boot the ISO again (UEFI entry or legacy,
  the same mode as the install) and run `otter-installer --resume`.
- **The bootloader is wrong or missing.** `otter-installer --phase bootloader`
  re-runs the kernel/initramfs/loader step from the state file.
- **The ESP has no working entry (the machine drops to the firmware menu, or to
  a `systemd-boot` screen that lists nothing).** The disk is fine; only the
  entry is missing. Boot the live medium - the stick you installed from, or the
  disk's own installer on partition 3 - and rebuild it from the installed system:

      lsblk -f                                  # find the ESP and the Otter root
      cryptsetup open /dev/vda2 otter           # encrypted root only
      mount /dev/mapper/otter /mnt              # or /dev/vda2 when unencrypted
      mount /dev/vda1 /mnt/boot                 # the ESP
      arch-chroot /mnt
      bootctl install                           # rewrites EFI/systemd + EFI/BOOT
      bootctl list                             # one entry named Otter
      exit

  If `bootctl list` is empty, the entry file is what is missing:

      printf 'title   Otter\nlinux   /vmlinuz-linux-cachyos\ninitrd  /initramfs-linux-cachyos.img\noptions root=UUID=<root-uuid> rw console=tty0 console=ttyS0,115200n8\n' \
          >/mnt/boot/loader/entries/otter.conf

  (`ls /mnt/boot/vmlinuz-*` names the kernel; `blkid -s UUID -o value` the root.
  With encryption the options are
  `cryptdevice=PARTUUID=<root-partuuid>:otter root=/dev/mapper/otter`.) Then add
  the firmware entry, from the live environment rather than the chroot:

      efibootmgr -c -d /dev/vda -p 1 -L Otter -l '\EFI\systemd\systemd-bootx64.efi'

  A machine that still boots but shows the previous system's menu means the
  takeover did not finish its bootloader phase: `otter-installer --resume`
  completes it, and refuses if the disk no longer matches the recorded plan.

- **Start over.** `otter-installer --force` installs again from scratch: a whole
  disk is wiped, an alongside install formats only its own partition. It offers
  the previous install's recorded answers and asks before it uses them;
  `--target` still names the target on the command line.

## See also

- [first-boot.md](first-boot.md) - the server's first-boot wizard and pairing
- [client-desktop.md](client-desktop.md) - the client's desktop and the join
- [raft.md](raft.md) - the server minting a client's join key
- [power.md](power.md) - the power profile by role, and how to change it
- `pkg/otter-installer/README.md` - the installer's own notes for developers
