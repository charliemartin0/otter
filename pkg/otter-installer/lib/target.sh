# shellcheck shell=bash
# otter-installer: everything it does to the target disk.
#
# One GPT disk and one layout per firmware mode:
#
#   UEFI  partition 1 is a 1 GiB FAT32 EFI system partition mounted at /boot
#         (systemd-boot, kernel, initramfs), partition 2 the ext4 root.
#   BIOS  partition 1 is a 1 MiB BIOS boot partition (GRUB's core image),
#         partition 2 the ext4 root with /boot as a directory on it.
#
# Both are GPT, both have the ext4 root labelled otter-root: a resume finds the
# disk by that label rather than by remembering a device name.

# The live medium's own disk is never offered as a target. Always succeeds: a
# caller under 'set -e' must not die because the live medium is a CD-ROM with
# no parent disk (the normal case in a VM).
live_medium_disk() {
    local src pk=
    src=$(findmnt -no SOURCE /run/archiso/bootmnt 2>/dev/null || true)
    if [[ -n $src ]]; then
        pk=$(lsblk -no PKNAME "$src" 2>/dev/null | head -n1 || true)
    fi
    [[ -n $pk ]] && printf '/dev/%s' "$pk"
    return 0
}

# list_target_disks -> one line per whole disk: /dev/vda|12G|QEMU HARDDISK
list_target_disks() {
    local live line NAME SIZE MODEL TYPE
    live=$(live_medium_disk)
    while IFS= read -r line; do
        eval "$line"
        [[ ${TYPE:-} == disk ]] || continue
        [[ -n $live && /dev/$NAME == "$live" ]] && continue
        printf '/dev/%s|%s|%s\n' "$NAME" "${SIZE:-?}" "${MODEL:-?}"
    done < <(lsblk -P -dno NAME,SIZE,MODEL,TYPE)
}

part_path() {
    local disk=$1 n=$2
    if [[ $disk =~ [0-9]$ ]]; then
        printf '%sp%s' "$disk" "$n"
    else
        printf '%s%s' "$disk" "$n"
    fi
}

# disk_is_busy <disk> -> 0 when anything on it is mounted
disk_is_busy() {
    local disk=$1 mounts
    mounts=$(lsblk -no MOUNTPOINT "$disk" "$(part_path "$disk" 1)" "$(part_path "$disk" 2)" 2>/dev/null |
        grep -v '^$' || true)
    [[ -n $mounts ]]
}

# ---------------------------------------------------------------------------
# Firmware. Detection is evidence, not a guess: the kernel exposes
# /sys/firmware/efi only when firmware handed it over through EFI. A UEFI
# machine whose ISO was booted through CSM is a BIOS install, and that is the
# layout its boot will work with.

firmware_mode_for() {
    case $1 in
        yes) printf 'uefi' ;;
        no) printf 'bios' ;;
        *) die "internal: firmware evidence '$1' is neither yes nor no" ;;
    esac
}

firmware_mode() {
    firmware_mode_for "$([[ -d /sys/firmware/efi ]] && echo yes || echo no)"
}

# One line a person at the console can read back.
firmware_summary() {
    case $1 in
        uefi) printf 'UEFI: a 1 GiB EFI system partition with systemd-boot, one ext4 root' ;;
        bios) printf 'BIOS/legacy: GRUB on a 1 MiB BIOS boot partition, one ext4 root' ;;
        *) die "internal: unknown firmware '$1'" ;;
    esac
}

# ---------------------------------------------------------------------------
# Partitioning. The layout per firmware mode is data, so the installer's
# decision and the test that checks it read the same two lines.

# partition_spec <firmware> -> one line per partition: size|type|name
partition_spec() {
    case $1 in
        uefi)
            printf '1G|ef00|OTTER ESP\n'
            printf '0|8300|OTTER root\n'
            ;;
        bios)
            printf '1M|ef02|OTTER BIOS boot\n'
            printf '0|8300|OTTER root\n'
            ;;
        *) return 1 ;;
    esac
}

partition_disk() {
    local disk=$1 fw=$2 size type name end args=() n=0
    wipefs -a -- "$disk" >/dev/null 2>&1 || true
    sgdisk --zap-all -- "$disk" >/dev/null
    while IFS='|' read -r size type name; do
        n=$((n + 1))
        if [[ $size == 0 ]]; then
            end=0
        else
            end="+$size"
        fi
        args+=(-n "$n:0:$end" -t "$n:$type" -c "$n:$name")
    done < <(partition_spec "$fw")
    sgdisk "${args[@]}" -- "$disk" >/dev/null
    partprobe -- "$disk" 2>/dev/null || true
    udevadm settle
}

format_and_mount() {
    local disk=$1 fw=$2 root esp
    root=$(part_path "$disk" 2)
    [[ -b $root ]] || die "partitioning $disk produced $root: not a block device"

    umount -R -- "$TARGET" 2>/dev/null || true
    mkfs.ext4 -q -F -L otter-root "$root"
    # The type is named rather than detected. udev probes a partition the
    # moment it appears, which is before mkfs has run, and mount's libblkid
    # cache then still says "no filesystem": the mount falls back to trying
    # every type in /proc/filesystems and fails with a squashfs error on a
    # partition that is perfectly good vfat (measured in a VM, 2026-12-07).
    mount -t ext4 -- "$root" "$TARGET"
    install -d -m 0755 "$TARGET/boot"

    if [[ $fw == uefi ]]; then
        esp=$(part_path "$disk" 1)
        [[ -b $esp ]] || die "partitioning $disk produced $esp: not a block device"
        mkfs.fat -F32 -n OTTER_ESP "$esp" >/dev/null
        [[ $(blkid -p -o value -s TYPE "$esp") == vfat ]] ||
            die "mkfs.fat left no FAT filesystem on $esp"
        mount -t vfat -- "$esp" "$TARGET/boot"
    fi
}

# ---------------------------------------------------------------------------
# Finding an existing install on a disk, for --resume. The root filesystem
# carries the label otter-root, so the disk can be found again without a device
# name surviving a reboot.

otter_part_on() {
    local disk=$1 want=$2 part
    while read -r part; do
        [[ -n $part ]] || continue
        [[ $(blkid -o value -s LABEL "$part" 2>/dev/null || true) == "$want" ]] || continue
        printf '%s' "$part"
        return 0
    done < <(lsblk -lnpo NAME,TYPE "$disk" 2>/dev/null | awk '$2 == "part" { print $1 }')
    return 1
}

# mount_existing_install <disk> -> 0 when the disk carries an otter root with a
# readable state file; the target is then mounted and the state loaded.
#
# The ESP is mounted too for a UEFI install, because the bootloader phase reads
# it; a disk whose ESP is missing is a disk this installer cannot finish, and
# saying so here is better than failing inside bootctl.
mount_existing_install() {
    local disk=$1 root esp
    root=$(otter_part_on "$disk" otter-root) || return 1
    [[ -b $root ]] || return 1

    umount -R -- "$TARGET" 2>/dev/null || true
    mount -t ext4 -- "$root" "$TARGET" || return 1
    if ! state_load; then
        umount -- "$TARGET" 2>/dev/null || true
        return 1
    fi

    if [[ $FW == uefi ]]; then
        esp=$(otter_part_on "$disk" OTTER_ESP) || {
            umount -R -- "$TARGET" 2>/dev/null || true
            return 1
        }
        install -d -m 0755 "$TARGET/boot"
        mount -t vfat -- "$esp" "$TARGET/boot" || {
            umount -R -- "$TARGET" 2>/dev/null || true
            return 1
        }
    fi

    DISK=$disk
    return 0
}

# ---------------------------------------------------------------------------
# The base system.

# The distro repo the ISO carries is copied onto the target too, so [otter]
# keeps resolving there: `pacman -S otter-holt` and `pacman -Qkk` work on the
# installed machine with no network, and the packages install from exactly the
# bytes the ISO booted from.
stage_repo_into_target() {
    [[ -d /usr/share/otter/repo ]] || die "/usr/share/otter/repo is missing: this is not an otter ISO"
    install -d -m 0755 "$TARGET/usr/share/otter/repo"
    cp -a /usr/share/otter/repo/. "$TARGET/usr/share/otter/repo/"
}

# pacstrap runs pacman with --root, so its [otter] server path has to be a host
# path; the shipped /etc/pacman.conf keeps the target's own path.
target_pacman_conf() {
    local conf=$RUN_DIR/pacman-target.conf
    sed -e "s|^Server = file:///usr/share/otter/repo|Server = file://$TARGET/usr/share/otter/repo|" \
        /etc/pacman.conf >"$conf"
    grep -q "^Server = file://$TARGET/usr/share/otter/repo" "$conf" ||
        die "cannot point [otter] at $TARGET in a copy of /etc/pacman.conf"
    printf '%s' "$conf"
}

refresh_live_db() {
    pacman -Sy --noconfirm >/dev/null ||
        die "cannot reach the package mirrors (pacman -Sy failed): the base system installs from them"
}

base_packages() {
    local fw=$1
    printf '%s\n' \
        base linux-cachyos mkinitcpio e2fsprogs dosfstools \
        archlinux-keyring cachyos-keyring \
        systemd-sysvcompat sudo nano less openssh tailscale jq \
        otter-release
    case $fw in
        uefi) printf 'efibootmgr\n' ;;
        bios) printf 'grub\n' ;;
        *) die "internal: no base package list for firmware '$fw'" ;;
    esac
}

pacstrap_base() {
    local fw=$1 conf
    local -a pkgs=()
    conf=$(target_pacman_conf)
    stage_repo_into_target
    mapfile -t pkgs < <(base_packages "$fw")
    info "installing ${#pkgs[@]} packages from the network (a few minutes)"
    pacstrap -C "$conf" "$TARGET" "${pkgs[@]}"
}

# The installed machine keeps the ISO's pacman sources, with [otter] back on
# the target's own copy of the repo, so the two agree. This runs in the base
# phase because the packages phase installs otter-holt, otter-client and the
# desktop from the target's own pacman.conf: without it those names are
# "target not found" on a disk that has already been wiped.
install_pacman_sources() {
    install -m 0644 /etc/pacman.conf "$TARGET/etc/pacman.conf"
    install -d -m 0755 "$TARGET/etc/pacman.d"
    install -m 0644 /etc/pacman.d/mirrorlist "$TARGET/etc/pacman.d/mirrorlist"
    if [[ -f /etc/pacman.d/cachyos-mirrorlist ]]; then
        install -m 0644 /etc/pacman.d/cachyos-mirrorlist "$TARGET/etc/pacman.d/cachyos-mirrorlist"
    fi
}

# Run a script from stdin inside the target. Extra args land as $1.. in it.
#
# The script is written under the target's /root and then named by its path
# *inside* the chroot: arch-chroot hands the argument straight to chroot(1), so
# passing the host path ($TARGET/root/...) would exec a path that does not
# exist inside the new root and fail with "No such file or directory".
in_target() {
    local host_script=$TARGET/root/.otter-installer-stage.sh
    local chroot_script=/root/.otter-installer-stage.sh
    local rc=0
    {
        printf '%s\n' '#!/usr/bin/env bash'
        cat
    } >"$host_script" || return 1
    chmod 0755 "$host_script"
    arch-chroot "$TARGET" "$chroot_script" "$@" || rc=$?
    rm -f -- "$host_script"
    return $rc
}

# Run one line inside the target (never reads the console: the heredoc form
# above owns stdin, so a bare `in_target cmd` would swallow the next question).
in_target_sh() {
    local host_script=$TARGET/root/.otter-installer-stage.sh rc=0
    printf '%s\n' '#!/usr/bin/env bash' 'set -euo pipefail' "$1" >"$host_script"
    chmod 0755 "$host_script"
    arch-chroot "$TARGET" /root/.otter-installer-stage.sh || rc=$?
    rm -f -- "$host_script"
    return $rc
}

configure_base() {
    local hostname=$1

    # Written whole, not appended: the configure phase runs again on a resume,
    # and two genfstab runs appending to one file give the machine duplicate
    # root mounts.
    genfstab -U "$TARGET" >"$TARGET/etc/fstab"

    printf '%s\n' "$hostname" >"$TARGET/etc/hostname"
    cat >"$TARGET/etc/hosts" <<EOF
127.0.0.1        localhost
::1              localhost
127.0.1.1        $hostname.localdomain $hostname
EOF

    install -m 0644 "$SHARE/20-wired.network" "$TARGET/etc/systemd/network/20-wired.network"
    ln -sfn /run/systemd/resolve/stub-resolv.conf "$TARGET/etc/resolv.conf"

    printf 'LANG=en_US.UTF-8\n' >"$TARGET/etc/locale.conf"
    printf 'KEYMAP=us\n' >"$TARGET/etc/vconsole.conf"
    ln -sfn /usr/share/zoneinfo/UTC "$TARGET/etc/localtime"

    in_target <<'EOF'
set -euo pipefail
sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen >/dev/null
systemctl enable systemd-networkd.service systemd-resolved.service >/dev/null
systemctl enable fstrim.timer >/dev/null 2>&1 || true
systemctl enable tailscaled.service >/dev/null
EOF
}

# ---------------------------------------------------------------------------
# Boot. The kernel and initramfs are built for both modes; only the loader and
# its configuration differ.
#
# CachyOS's linux-cachyos keeps vmlinuz under /usr/lib/modules and ships no
# mkinitcpio preset (profiles/otter/.../customize_airootfs.sh documents this
# for the ISO), so the installed system gets an explicit kernel + initramfs
# pair in /boot, which both loaders then read.

KERNEL=
BOOT_CONSOLE='console=tty0 console=ttyS0,115200n8'

install_kernel() {
    install -m 0644 "$SHARE/mkinitcpio.conf" "$TARGET/etc/mkinitcpio.conf"
    KERNEL=$(in_target <<'EOF'
set -euo pipefail
shopt -s nullglob
for moddir in /usr/lib/modules/*/; do
    [[ -f ${moddir}pkgbase ]] || continue
    pkgbase=$(<"${moddir}pkgbase")
    cp -f "${moddir}vmlinuz" "/boot/vmlinuz-${pkgbase}"
    mkinitcpio -k "${moddir}vmlinuz" -c /etc/mkinitcpio.conf \
        -g "/boot/initramfs-${pkgbase}.img" >/dev/null
    printf '%s\n' "$pkgbase"
done
EOF
)
    [[ -n $KERNEL ]] || die "no kernel package installed in the target: nothing to boot"
}

# The systemd-boot entry, on the ESP: its root is the ESP itself.
boot_entry() {
    local kernel=$1 uuid=$2
    printf 'title   Otter\n'
    printf 'linux   /vmlinuz-%s\n' "$kernel"
    printf 'initrd  /initramfs-%s.img\n' "$kernel"
    printf 'options root=UUID=%s rw %s\n' "$uuid" "$BOOT_CONSOLE"
}

# The GRUB entry. Here /boot is a directory on the root filesystem, so GRUB's
# root is that filesystem and the paths carry /boot/ - unlike the systemd-boot
# entry, whose root is the ESP mounted at /boot.
grub_entry() {
    local kernel=$1 uuid=$2
    printf 'menuentry "Otter" {\n'
    printf '    linux /boot/vmlinuz-%s root=UUID=%s rw %s\n' "$kernel" "$uuid" "$BOOT_CONSOLE"
    printf '    initrd /boot/initramfs-%s.img\n' "$kernel"
    printf '}\n'
}

install_boot_uefi() {
    local uuid=$1 disk=$2

    in_target <<'EOF'
set -euo pipefail
bootctl --esp-path=/boot install
install -d -m 0755 /boot/loader/entries
printf 'default otter.conf\ntimeout 3\neditor no\n' >/boot/loader/loader.conf
# Some firmware falls back to the removable-media path when the NVRAM entry is
# missing or lost; a copy there keeps the disk bootable on its own.
if [[ -f /boot/EFI/systemd/systemd-bootx64.efi && ! -f /boot/EFI/BOOT/BOOTX64.EFI ]]; then
    install -d -m 0755 /boot/EFI/BOOT
    cp -f /boot/EFI/systemd/systemd-bootx64.efi /boot/EFI/BOOT/BOOTX64.EFI
fi
EOF

    boot_entry "$KERNEL" "$uuid" >"$TARGET/boot/loader/entries/otter.conf"

    # bootctl inside a chroot deliberately skips EFI variable changes ("Not
    # booted with EFI or running in a container"), so the NVRAM entry is
    # written from the live environment, which really is booted through EFI.
    # The removable-media copy above is the fallback when this cannot work
    # (firmware without NVRAM write support, or a console that is not EFI).
    if command -v efibootmgr >/dev/null 2>&1 && [[ -d /sys/firmware/efi/efivars ]]; then
        if efibootmgr 2>/dev/null | grep -qE '^Boot[0-9A-Fa-f]+\*? Otter([[:space:]]|$)'; then
            info "bootloader: the firmware's own boot entry for Otter is already there"
        elif efibootmgr -c -d "$disk" -p 1 -L Otter -l '\EFI\systemd\systemd-bootx64.efi' >/dev/null 2>&1; then
            info "bootloader: firmware boot entry 'Otter' written to NVRAM"
        else
            warn "the firmware refused a boot entry; $disk still boots through EFI/BOOT/BOOTX64.EFI (the removable-media path)"
        fi
    else
        warn "no efibootmgr or no EFI variables on this console: the disk boots through its removable-media entry"
    fi
    info "bootloader: systemd-boot on the ESP, entry /boot/loader/entries/otter.conf (kernel $KERNEL)"
}

install_boot_bios() {
    local uuid=$1 disk=$2

    # grub-install writes core.img into the BIOS boot partition and the modules
    # under /boot/grub. --recheck re-reads the device map, which matters when a
    # resume sees a different device node for the same disk.
    in_target "$disk" <<'EOF'
set -euo pipefail
disk=$1
grub-install --target=i386-pc --recheck --boot-directory=/boot -- "$disk" >/dev/null
install -d -m 0755 /boot/grub
EOF

    {
        printf 'set default=0\n'
        printf 'set timeout=3\n'
        printf '\n'
        printf 'insmod part_gpt\n'
        printf 'insmod ext2\n'
        printf '\n'
        grub_entry "$KERNEL" "$uuid"
    } >"$TARGET/boot/grub/grub.cfg"
    info "bootloader: GRUB (i386-pc) on $disk, entry /boot/grub/grub.cfg (kernel $KERNEL)"
}

assert_boot() {
    local fw=$1
    [[ -f $TARGET/boot/vmlinuz-$KERNEL ]] ||
        die "the kernel is missing from $TARGET/boot: nothing to boot"
    [[ -f $TARGET/boot/initramfs-$KERNEL.img ]] ||
        die "the initramfs is missing from $TARGET/boot: the machine would not reach its root"
    case $fw in
        uefi)
            [[ -f $TARGET/boot/EFI/systemd/systemd-bootx64.efi ]] ||
                die "systemd-boot is not on the ESP: bootctl install did not finish"
            [[ -f $TARGET/boot/loader/entries/otter.conf ]] ||
                die "/boot/loader/entries/otter.conf is missing: the firmware would find no entry"
            # C12A7328-F81F-11D2-BA4B-00A0C93EC93B is the EFI system partition
            # type; the GUID, not its description, so the check does not depend
            # on how sgdisk words it.
            sgdisk -i 1 "$DISK" 2>/dev/null | grep -qi 'C12A7328-F81F-11D2-BA4B-00A0C93EC93B' ||
                die "partition 1 of $DISK is not an EFI system partition"
            [[ -d /sys/firmware/efi ]] ||
                die "the install recorded UEFI but this console is not running under UEFI: refusing to leave a disk with no loader the firmware can start"
            ;;
        bios)
            [[ -f $TARGET/boot/grub/grub.cfg ]] ||
                die "/boot/grub/grub.cfg is missing: GRUB would start with no menu"
            [[ -f $TARGET/boot/grub/i386-pc/normal.mod ]] ||
                die "/boot/grub/i386-pc/normal.mod is missing: grub-install did not copy its modules"
            # 21686148-6449-6E6F-744E-656564454649 is the BIOS boot partition
            # type, by GUID rather than by sgdisk's wording for it.
            sgdisk -i 1 "$DISK" 2>/dev/null | grep -qi '21686148-6449-6E6F-744E-656564454649' ||
                die "partition 1 of $DISK is not a BIOS boot partition: GRUB has nowhere to put its core image"
            [[ ! -d /sys/firmware/efi ]] ||
                die "the install recorded BIOS but this console is running under UEFI: the disk would not be what the firmware starts"
            ;;
        *) die "internal: unknown firmware '$fw'" ;;
    esac
}

# ---------------------------------------------------------------------------
# Accounts. The agent user takes uid 1000 *before* the admin account exists
# (design D1, and the ordering constraint in pkg/otter-holt/README.md).

create_agent_user() {
    in_target <<'EOF'
set -euo pipefail
if getent passwd otter-agent >/dev/null; then
    echo "otter-agent already exists; leaving it alone"
    exit 0
fi
if getent passwd 1000 >/dev/null; then
    echo "ERROR: uid 1000 is already taken by $(getent passwd 1000 | cut -d: -f1)" >&2
    echo "       the agent user must have uid 1000 (design D1); this base image is wrong" >&2
    exit 3
fi
if getent group 1000 >/dev/null; then
    echo "ERROR: gid 1000 is already taken by $(getent group 1000 | cut -d: -f1)" >&2
    exit 3
fi

# The subordinate range rootless Podman maps into. Two users holding
# overlapping ranges break each other's containers, so check before taking it.
while IFS=: read -r name start count; do
    [[ -n ${name:-} && $name != otter-agent ]] || continue
    [[ $count =~ ^[0-9]+$ ]] || continue
    first=$start
    last=$((start + count - 1))
    if (( first <= 165535 && last >= 100000 )); then
        echo "ERROR: /etc/subuid range of $name ($first-$last) overlaps 100000-165535" >&2
        exit 4
    fi
done </etc/subuid

useradd -u 1000 -U -m -d /var/lib/otter-agent -s /usr/bin/nologin otter-agent
usermod -v 100000-165535 -w 100000-165535 otter-agent

# loginctl cannot be asked inside a chroot (no logind running); the linger flag
# it writes is this file, and logind creates /run/user/1000 from it at first
# boot, which rootless Podman behind the system unit needs (design D3).
install -d -m 0755 /var/lib/systemd/linger
: >/var/lib/systemd/linger/otter-agent

getent passwd otter-agent
grep '^otter-agent:' /etc/subuid /etc/subgid
EOF
    info "agent user: otter-agent uid 1000, subuid/subgid 100000-165535, linger on, nologin"
}

create_kit_dirs() {
    in_target <<'EOF'
set -euo pipefail
install -d -m 0755 /var/lib/otter/kits
install -d -o 1000 -g 1000 -m 0700 /var/lib/otter/kits/kit-1/home
install -d -o 1000 -g 1000 -m 0755 /var/lib/otter/kits/kit-1/src
install -d -o 1000 -g 1000 -m 0700 /var/lib/otter/kits/kit-1/credentials
stat -c '%U:%G %a %n' /var/lib/otter/kits /var/lib/otter/kits/kit-1 /var/lib/otter/kits/kit-1/*
EOF
    info "kit state: /var/lib/otter/kits/kit-1/{home,src,credentials} owned 1000:1000"
}

# A readable, typeable password for the admin account nobody was asked about.
# 20 characters from an alphabet with no look-alikes or shell metacharacters.
generate_password() {
    openssl rand -base64 64 | tr -dc 'A-Za-z0-9' | cut -c1-20
}

initial_password_file() {
    printf '%s/root/otter-initial-password' "$TARGET"
}

# The password is recorded on the installed machine (0600, root only) rather
# than in the state file: a resume reads it back and sets the same password
# again instead of inventing a second one, which is what makes the configure
# phase safe to repeat.
record_initial_password() {
    local file pw
    file=$(initial_password_file)
    if [[ -n ${ADMIN_PASSWORD:-} ]]; then
        pw=$ADMIN_PASSWORD
    elif [[ -s $file ]]; then
        pw=$(<"$file")
    else
        pw=$(generate_password)
    fi
    install -d -m 0700 "$TARGET/root"
    printf '%s\n' "$pw" >"$file"
    chmod 0600 "$file"
    printf '%s' "$pw"
}

# create_admin_user <name> <password> <min-uid> [ssh-public-key-file]
#
# min-uid is 1001 on a server, where otter-agent holds uid 1000 (design D1), and
# 1000 on a client, which has no agent user and keeps the ordinary first-user
# uid.
create_admin_user() {
    local user=$1 password=$2 min_uid=$3 keyfile=${4-} uid gid
    validate_username "$user" || die "'$user' is not a usable account name for this machine"

    in_target "$user" "$min_uid" <<'EOF'
set -euo pipefail
user=$1
min_uid=$2
if ! getent passwd "$user" >/dev/null; then
    useradd -m -U -G wheel -s /bin/bash "$user"
fi
if (( $(id -u "$user") < min_uid )); then
    echo "ERROR: admin $user got uid $(id -u "$user"), below the minimum $min_uid for this role" >&2
    exit 3
fi
# No password on root: the admin account is the way in, locally and over SSH.
passwd -l root >/dev/null
EOF

    printf '%s:%s\n' "$user" "$password" | arch-chroot "$TARGET" chpasswd ||
        die "cannot set the password for $user"

    # Arch ships the wheel line commented out in /etc/sudoers, so the admin
    # would not be able to sudo at all. A drop-in, not an edit of the package's
    # file, and visudo checks it before it is trusted.
    install -d -m 0750 "$TARGET/etc/sudoers.d"
    printf '%%wheel ALL=(ALL:ALL) ALL\n' >"$TARGET/etc/sudoers.d/10-wheel"
    chmod 0440 "$TARGET/etc/sudoers.d/10-wheel"
    in_target_sh 'visudo -cf /etc/sudoers >/dev/null' ||
        die "the sudoers drop-in for wheel does not validate"

    if [[ -n $keyfile ]]; then
        uid=$(awk -F: -v u="$user" '$1 == u { print $3 }' "$TARGET/etc/passwd")
        gid=$(awk -F: -v u="$user" '$1 == u { print $4 }' "$TARGET/etc/passwd")
        install -d -o "$uid" -g "$gid" -m 0700 "$TARGET/home/$user/.ssh"
        install -o "$uid" -g "$gid" -m 0600 "$keyfile" "$TARGET/home/$user/.ssh/authorized_keys"
    fi
    info "admin: $user uid $(awk -F: -v u="$user" '$1 == u { print $3 }' "$TARGET/etc/passwd"), wheel (sudo), root password locked"
}

configure_sshd() {
    local password_auth=$1
    install -d -m 0755 "$TARGET/etc/ssh/sshd_config.d"
    install -m 0644 "$SHARE/sshd-otter.conf" "$TARGET/etc/ssh/sshd_config.d/10-otter.conf"
    sed -i "s/^PasswordAuthentication .*/PasswordAuthentication $password_auth/" \
        "$TARGET/etc/ssh/sshd_config.d/10-otter.conf"
    in_target_sh 'systemctl enable sshd.service >/dev/null'
    info "sshd: enabled for the admin account, root login refused, password auth $password_auth"
}
