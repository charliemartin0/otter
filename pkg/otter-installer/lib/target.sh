# shellcheck shell=bash
# otter-installer: everything it does to the target disk.
#
# One GPT disk: partition 1 is a FAT32 EFI system partition mounted at /boot,
# partition 2 is the ext4 root. UEFI + systemd-boot only - the profile proves
# both boot modes, and v0.1 picks the one whose layout this installer can
# describe in one paragraph (see README, "Boot mode").

# Disk the live medium itself is on, so it is never offered as a target.
# Always succeeds: a caller under 'set -e' must not die because the live
# medium is a CD-ROM with no parent disk (the normal case in a VM).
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

partition_disk() {
    local disk=$1
    wipefs -a -- "$disk" >/dev/null 2>&1 || true
    sgdisk --zap-all -- "$disk" >/dev/null
    sgdisk -n 1:0:+1G -t 1:ef00 -c 1:'OTTER ESP' \
        -n 2:0:0 -t 2:8300 -c 2:'OTTER root' -- "$disk" >/dev/null
    partprobe -- "$disk" 2>/dev/null || true
    udevadm settle
}

format_and_mount() {
    local disk=$1 esp root
    esp=$(part_path "$disk" 1)
    root=$(part_path "$disk" 2)
    [[ -b $esp && -b $root ]] ||
        die "partitioning $disk produced $esp and $root: not block devices"
    mkfs.fat -F32 -n OTTER_ESP "$esp" >/dev/null
    mkfs.ext4 -q -F -L otter-root "$root"
    umount -R -- "$TARGET" 2>/dev/null || true
    mount -- "$root" "$TARGET"
    install -d -m 0755 "$TARGET/boot"
    mount -- "$esp" "$TARGET/boot"
}

# The distro repo the ISO carries is copied onto the target too, so [otter]
# keeps resolving there: `pacman -S otter-holt` and `pacman -Qkk` work on the
# installed machine with no network, and step 3 installs the package from
# exactly the bytes the ISO booted from.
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
    printf '%s\n' \
        base linux-cachyos mkinitcpio e2fsprogs dosfstools \
        archlinux-keyring cachyos-keyring efibootmgr \
        systemd-sysvcompat sudo nano less openssh tailscale jq \
        otter-release
}

pacstrap_base() {
    local conf
    conf=$(target_pacman_conf)
    stage_repo_into_target
    mapfile -t pkgs < <(base_packages)
    info "installing ${#pkgs[@]} packages from the network (a few minutes)"
    pacstrap -C "$conf" "$TARGET" "${pkgs[@]}"
}

# The installed machine keeps the ISO's pacman sources, with [otter] back on
# the target's own copy of the repo, so the two agree.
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
    local hostname=$1 root_uuid
    root_uuid=$(blkid -s UUID -o value "$(part_path "$DISK" 2)")

    genfstab -U "$TARGET" >>"$TARGET/etc/fstab"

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

    install_pacman_sources

    in_target <<'EOF'
set -euo pipefail
sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen >/dev/null
systemctl enable systemd-networkd.service systemd-resolved.service >/dev/null
systemctl enable fstrim.timer >/dev/null 2>&1 || true
EOF

    printf '%s' "$root_uuid"
}

# CachyOS's linux-cachyos keeps vmlinuz under /usr/lib/modules and ships no
# mkinitcpio preset (profiles/otter/.../customize_airootfs.sh documents this
# for the ISO), so the installed system gets an explicit kernel + initramfs
# pair in /boot, which is what systemd-boot reads.
install_bootloader() {
    local root_uuid=$1 kernel=
    install -m 0644 "$SHARE/mkinitcpio.conf" "$TARGET/etc/mkinitcpio.conf"
    kernel=$(in_target <<'EOF'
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
    [[ -n $kernel ]] || die "no kernel package installed in the target: nothing to boot"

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

    cat >"$TARGET/boot/loader/entries/otter.conf" <<EOF
title   Otter
linux   /vmlinuz-$kernel
initrd  /initramfs-$kernel.img
options root=UUID=$root_uuid rw console=tty0 console=ttyS0,115200n8
EOF

    [[ -f $TARGET/boot/vmlinuz-$kernel && -f $TARGET/boot/initramfs-$kernel.img ]] ||
        die "the kernel or initramfs is missing from $TARGET/boot"
    info "bootloader: systemd-boot on the ESP, entry /boot/loader/entries/otter.conf (kernel $kernel)"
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
