# shellcheck shell=bash
# otter-installer: everything it does to the target.
#
# A whole disk, and one layout per firmware mode:
#
#   UEFI  partition 1 is a 1 GiB FAT32 EFI system partition mounted at /boot
#         (systemd-boot, kernel, initramfs), partition 2 the ext4 root.
#   BIOS  partition 1 is a 1 MiB BIOS boot partition (GRUB's core image),
#         partition 2 the ext4 root with /boot as a directory on it.
#
# ... or a partition that already exists, or one new partition in a disk's free
# space, which is how Otter gets installed next to a machine's existing system
# instead of over it. Those are "alongside" installs (TARGET_MODE below): the
# partition table is not rewritten, the existing EFI system partition is used
# as it is, and what the install adds outside the new root is its own
# subdirectory on that ESP (ESP_OWN_DIR) plus the two paths systemd-boot reads
# from: /loader/entries/otter-<PARTUUID>.conf, and /loader/loader.conf on an
# ESP where it found no menu to join.
#
# Both are GPT, both have the root labelled otter-root: a resume finds the root
# by that label rather than by remembering a device name. A UEFI install can put
# the root inside a LUKS2 container instead (lib/crypt.sh): the container carries
# the label, the ext4 filesystem inside it carries it too, and the partition
# phase makes the filesystem on the mapper rather than on the partition.

# The device the live session booted from, and the disk that carries it.
#
# Two shapes exist. A USB stick or CD whose whole device is the medium (the ISO
# written to it, or a CD-ROM with no parent disk at all), and a partition on a
# disk that also holds the machine's own systems - which is how Otter has been
# reinstalled: the ISO on its own FAT partition, next to the root it installs.
# An ISO booted from a *file* on a disk is loop-mounted, so findmnt names
# /dev/loopN and the parent disk has to come from img_dev instead (otter#90);
# a copytoram boot has the whole image in RAM and occupies no disk at all.
# Both functions always succeed: a caller under 'set -e' must not die because
# the medium cannot be described (the normal case in a VM).
live_medium_part() {
    local run=${OTTER_ARCHISO_RUN:-/run/archiso} src
    [[ -e $run/copytoram ]] && return 0
    src=$(cat "$run/img_dev" 2>/dev/null || true)
    [[ -n $src ]] || src=$(findmnt -no SOURCE "$run/bootmnt" 2>/dev/null || true)
    [[ -n $src ]] && printf '%s' "$src"
    return 0
}

live_medium_disk() {
    local src pk type
    src=$(live_medium_part)
    [[ -n $src ]] || return 0
    pk=$(lsblk -no PKNAME -- "$src" 2>/dev/null | head -n1 || true)
    if [[ -n $pk ]]; then
        printf '/dev/%s' "$pk"
        return 0
    fi
    # A medium with no parent is its own disk (the ISO dd'd onto a stick): the
    # disk still has to be known, or that stick is offered as an install target.
    type=$(lsblk -no TYPE -- "$src" 2>/dev/null | head -n1 || true)
    [[ $type == disk ]] && printf '%s' "$src"
    return 0
}

# 0 when this live session no longer depends on its medium: archiso's copytoram
# copied the ISO into RAM, or what bootmnt serves is a loop device or tmpfs.
# That is the difference between "the disk can be erased" and "it cannot".
live_medium_in_ram() {
    local src fstype
    [[ -d /run/archiso/copytoram ]] && return 0
    src=$(live_medium_part)
    [[ -n $src ]] || return 1
    fstype=$(findmnt -no FSTYPE /run/archiso/bootmnt 2>/dev/null || true)
    [[ $fstype == tmpfs ]] && return 0
    [[ $src == /dev/loop* ]] && return 0
    [[ $src != /dev/* && -d /run/archiso ]] && return 0
    return 1
}

# on_live_medium <dev> -> 0 when that device is the medium itself, or sits on the
# medium's disk while the medium is that whole disk. A partition on the medium's
# *disk* is not on the medium: only the medium's own bytes are the session.
on_live_medium() {
    local dev=$1 med disk
    med=$(live_medium_part)
    [[ -n $med ]] || return 1
    [[ $dev == "$med" ]] && return 0
    disk=$(live_medium_disk)
    if [[ -n $disk && $med == "$disk" ]]; then
        device_attrs "$dev" || return 1
        [[ /dev/$DEV_PKNAME == "$disk" ]] && return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------
# The target. Three kinds, and the difference is what the installer may write:
#
#   disk       a whole disk: erased and laid out as Otter's own (the default
#              path, exactly as it was).
#   partition  a partition that already exists: it becomes Otter's root, and
#              nothing outside it is written except the shared ESP.
#   space      one new partition created in a disk's free space, with every
#              existing partition left at the same start and size.
#
# The last two are alongside installs. They need a UEFI console and an EFI
# system partition that already exists, because the disk's boot record belongs
# to the system that is already there: a BIOS install writes the MBR, so it
# cannot be done alongside.

TARGET_MODE=disk
ROOT_PART=
ROOT_PARTUUID=
ESP_PART=
ISO_PART=
FREE_SIZE=
# --keep-esp: the disk's own ESP (partition 1) survives, every other partition
# is deleted, and the space becomes one root plus a small FAT32 ISO partition at
# the end. This is the migration shape: one Otter root on the whole disk, no
# other system left, and the ESP - the one part of the machine that can brick it
# - reused rather than recreated.
KEEP_ESP=0
ISO_PART_SIZE=${OTTER_ISO_PART_SIZE:-2G}

# The directory this install owns on a shared ESP. A whole-disk install puts
# its kernel at the ESP's root (/boot); an alongside one keeps its loader copy,
# kernel and initramfs under here - one subdirectory per root partition - so
# neither the other system's files nor a second Otter root's are overwritten.
# The loader entry, and loader.conf on an ESP with no menu of its own, are the
# two exceptions: systemd-boot reads those from fixed paths, and both are
# written by install_boot_uefi_alongside.
ESP_OWN_DIR=EFI/otter

# The ESP GUID, so a partition type is matched by what it is rather than by a
# description. lsblk prints PARTTYPE in lower case, sgdisk prints it in upper,
# so the comparison is case-insensitive (is_esp_type).
ESP_GUID=C12A7328-F81F-11D2-BA4B-00A0C93EC93B

is_esp_type() { [[ ${1,,} == "${ESP_GUID,,}" ]]; }

# A root below the first is refused before anything is written; below the
# second it is allowed with a warning. Both are estimates of what the role's
# packages need, not measurements.
MIN_ROOT_BYTES=$((8 * 1024 * 1024 * 1024))
COMFORT_ROOT_BYTES=$((20 * 1024 * 1024 * 1024))
# An ESP needs room for one kernel, one initramfs and one loader copy. Below
# this the bootloader phase would fail with the system already installed into
# the partition, so it is refused while nothing has been written yet.
MIN_ESP_FREE_BYTES=$((100 * 1024 * 1024))

alongside() { [[ $TARGET_MODE != disk ]]; }

# A block device is stubbed in the tests, which run as an unprivileged user
# with no disks (makepkg runs them on every build).
is_block_device() { [[ -b $1 ]]; }

# block_attrs <dev> -> lsblk's own KEY="value" line for that device, or
# nothing. Every field the installer decides on is read from this one call, so
# a test can stub one function and describe a whole machine.
block_attrs() {
    lsblk -P -no NAME,TYPE,SIZE,FSTYPE,LABEL,PARTTYPE,MOUNTPOINT,PKNAME,PARTN -- "$1" 2>/dev/null |
        head -n1
}

# device_attrs <dev> -> DEV_* from block_attrs; fails when lsblk knows nothing.
device_attrs() {
    local line NAME='' TYPE='' SIZE='' FSTYPE='' LABEL='' PARTTYPE='' MOUNTPOINT='' PKNAME='' PARTN=''
    DEV_NAME='' DEV_TYPE='' DEV_SIZE='' DEV_FSTYPE='' DEV_LABEL='' DEV_PARTTYPE='' DEV_MOUNTPOINT='' DEV_PKNAME='' DEV_PARTN=''
    line=$(block_attrs "$1")
    [[ -n $line ]] || return 1
    eval "$line"
    DEV_NAME=${NAME:-}
    DEV_TYPE=${TYPE:-}
    DEV_SIZE=${SIZE:-}
    DEV_FSTYPE=${FSTYPE:-}
    DEV_LABEL=${LABEL:-}
    DEV_PARTTYPE=${PARTTYPE:-}
    DEV_MOUNTPOINT=${MOUNTPOINT:-}
    DEV_PKNAME=${PKNAME:-}
    DEV_PARTN=${PARTN:-}
}

device_bytes() {
    lsblk -bno SIZE -- "$1" 2>/dev/null | head -n1
}

# human_size <bytes> -> 40G / 512M / 900K. One decimal only when it helps.
human_size() {
    local bytes=${1:-0}
    awk -v b="$bytes" 'BEGIN {
        split("B K M G T", unit, " ");
        i = 1;
        while (b >= 1024 && i < 5) { b /= 1024; i++ }
        if (b == int(b)) printf "%d%s\n", b, unit[i];
        else printf "%.1f%s\n", b, unit[i];
    }'
}

# size_to_bytes <40G> -> bytes. sgdisk's suffixes are binary, and so are these.
size_to_bytes() {
    local spec=$1 num unit
    [[ $spec =~ ^([0-9]+)([KMGTkmgt]?)$ ]] || return 1
    num=${BASH_REMATCH[1]}
    unit=${BASH_REMATCH[2]^^}
    case $unit in
        '') printf '%s' "$num" ;;
        K) printf '%s' "$((num * 1024))" ;;
        M) printf '%s' "$((num * 1024 * 1024))" ;;
        G) printf '%s' "$((num * 1024 * 1024 * 1024))" ;;
        T) printf '%s' "$((num * 1024 * 1024 * 1024 * 1024))" ;;
        *) return 1 ;;
    esac
}

disk_in_list() {
    list_target_disks | cut -d'|' -f1 | grep -qxF -- "$1"
}

# list_target_disks -> one line per whole disk:
#   /dev/vda|12G|QEMU HARDDISK|61.2G|medium=no
# The fourth field is the disk's unallocated space ("none" when it has none):
# the number a person needs to know to install alongside rather than over. The
# fifth says whether this disk carries the live session - which is offered only
# when the medium is a partition of it, because a whole disk install there is
# the reinstall that has no other way in (and it is refused while the session
# still reads from that disk: target_problem).
list_target_disks() {
    local live med line NAME SIZE MODEL TYPE free medium
    live=$(live_medium_disk)
    med=$(live_medium_part)
    while IFS= read -r line; do
        eval "$line"
        [[ ${TYPE:-} == disk ]] || continue
        medium=no
        if [[ -n $live && /dev/$NAME == "$live" ]]; then
            # The medium is this whole disk (a stick, a CD): it is not a target.
            [[ -n $med && $med == "$live" ]] && continue
            medium=yes
        fi
        free=$(disk_free_size "/dev/$NAME" || true)
        printf '/dev/%s|%s|%s|%s|medium=%s\n' "$NAME" "${SIZE:-?}" "${MODEL:-?}" "${free:-none}" "$medium"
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
# Reading a disk's table, without writing anything.
#
# sgdisk --print is the only place a GPT says how much unallocated space it
# has, and --pretend is how a change is rehearsed: it applies the change in
# memory and prints the table it would produce, leaving the disk as it was.

gpt_table() { sgdisk --print -- "$1" 2>/dev/null; }

gpt_sector_bytes() {
    gpt_table "$1" | sed -n 's/^Sector size (logical): \([0-9][0-9]*\) bytes$/\1/p' | head -n1
}

# gpt_free_sectors <disk> -> unallocated sectors, when the table reports any.
gpt_free_sectors() {
    gpt_table "$1" | sed -n 's/^Total free space is \([0-9][0-9]*\) sectors.*$/\1/p' | head -n1
}

# disk_free_bytes <disk> -> the unallocated bytes a GPT reports; fails when the
# disk has no GPT table or no free space.
disk_free_bytes() {
    local sectors sector_bytes
    sectors=$(gpt_free_sectors "$1") || return 1
    [[ -n $sectors && $sectors -gt 0 ]] || return 1
    sector_bytes=$(gpt_sector_bytes "$1")
    [[ -n $sector_bytes ]] || sector_bytes=512
    printf '%s' "$((sectors * sector_bytes))"
}

disk_free_size() {
    local bytes
    bytes=$(disk_free_bytes "$1") || return 1
    human_size "$bytes"
}

# esp_candidates [dev...] -> one line per EFI system partition:
# /dev/vda1|512M|vfat|ESP|/boot/efi
#
# With no arguments every partition lsblk reports is considered; with devices
# only their own partitions are. A medium that is a partition of the machine's
# own disk (the ISO on p3, the machine's ESP on p1) does not hide that disk's
# ESP: only the medium's own device, and anything on a whole-disk medium, is
# never offered. That exclusion used to be the whole disk, which is why an
# install booted from the disk it installs to found no ESP at all (otter#90).
esp_candidates() {
    local line NAME='' TYPE='' SIZE='' FSTYPE='' LABEL='' PARTTYPE='' MOUNTPOINT='' PKNAME='' wanted d
    while IFS= read -r line; do
        eval "$line"
        [[ ${TYPE:-} == part ]] || continue
        is_esp_type "${PARTTYPE:-}" || continue
        on_live_medium "/dev/${NAME:-}" && continue
        if (($#)); then
            wanted=0
            for d in "$@"; do
                if [[ /dev/${PKNAME:-} == "$d" || /dev/${NAME:-} == "$d" ]]; then wanted=1; fi
            done
            ((wanted)) || continue
        fi
        printf '/dev/%s|%s|%s|%s|%s\n' "$NAME" "${SIZE:-?}" "${FSTYPE:-?}" "${LABEL:-}" "${MOUNTPOINT:-}"
    done < <(lsblk -P -no NAME,TYPE,SIZE,FSTYPE,LABEL,PARTTYPE,MOUNTPOINT,PKNAME)
}

# esp_for <device> -> the sole ESP on that device's disk (the device may be the
# disk itself or a partition on it), when there is exactly one. A second one,
# or none, is the caller's question to ask.
esp_for() {
    local disk candidates
    if device_attrs "$1" && [[ $DEV_TYPE == part ]]; then
        disk=/dev/$(lsblk -no PKNAME -- "$1" 2>/dev/null | head -n1)
    else
        disk=$1
    fi
    [[ -n $disk ]] || return 1
    candidates=$(esp_candidates "$disk" | cut -d'|' -f1)
    [[ -n $candidates ]] || return 1
    [[ $(wc -l <<<"$candidates") -eq 1 ]] || return 1
    printf '%s' "$candidates"
}

# esp_free_bytes <part> -> bytes free on that filesystem.
#
# Read-only: it is mounted for the measurement and unmounted again, because a
# FAT filesystem says how full it is no other way. A filesystem that cannot be
# mounted read-only (a dirty one) reports nothing rather than being forced.
esp_free_bytes() {
    local part=$1 dir bytes=''
    dir=$(mktemp -d "$RUN_DIR/esp.XXXXXX") || return 1
    if mount -t vfat -o ro -- "$part" "$dir" 2>/dev/null; then
        bytes=$(df -B1 --output=avail -- "$dir" 2>/dev/null | tail -n1 | tr -d ' ')
        umount -- "$dir" 2>/dev/null || true
    fi
    rmdir -- "$dir" 2>/dev/null || true
    [[ -n $bytes ]] || return 1
    printf '%s' "$bytes"
}

# esp_problem <dev> -> the reason it cannot be the ESP of an install, when it
# cannot. The type is read from the partition table, so a vfat partition that
# is not an ESP is still refused: the firmware would not trust it.
esp_problem() {
    local dev=$1
    if [[ $dev != /dev/* ]]; then
        printf '%s is not a device name (it should look like /dev/vda1)\n' "$dev"
        return 1
    fi
    if ! is_block_device "$dev"; then
        printf '%s is not a block device\n' "$dev"
        return 1
    fi
    if ! device_attrs "$dev"; then
        printf '%s cannot be read: lsblk reports nothing for it\n' "$dev"
        return 1
    fi
    if [[ $DEV_TYPE != part ]]; then
        printf '%s is not a partition\n' "$dev"
        return 1
    fi
    if ! is_esp_type "$DEV_PARTTYPE"; then
        printf '%s is not an EFI system partition (its type is not the ESP type)\n' "$dev"
        return 1
    fi
    if on_live_medium "$dev"; then
        printf '%s is on the live medium\n' "$dev"
        return 1
    fi
    if [[ $dev == "${ROOT_PART:-}" ]]; then
        printf '%s is the root partition of this install\n' "$dev"
        return 1
    fi
    return 0
}

# esp_room_problem <dev> -> the reason the ESP cannot hold this install, when
# there is one. Read-only, and silent when it cannot be measured: the
# bootloader phase measures the real thing again with the ESP mounted.
esp_room_problem() {
    local have
    have=$(esp_free_bytes "$1") || return 0
    [[ -n $have ]] || return 0
    ((have >= MIN_ESP_FREE_BYTES)) && return 0
    printf 'it has %s free, and a kernel, an initramfs and a loader need %s' \
        "$(human_size "$have")" "$(human_size "$MIN_ESP_FREE_BYTES")"
    return 1
}

# gpt_partition_summary <disk> -> one line per partition, named by its number and
# what it is, for the plan screen that lists what a takeover deletes.
gpt_partition_summary() {
    local disk=$1 slot size
    while read -r slot; do
        [[ -n $slot ]] || continue
        printf '%s: %s\n' "$(part_path "$disk" "$slot")" "$(describe_partition "$(part_path "$disk" "$slot")")"
    done < <(partition_table_rows "$(gpt_table "$disk")" | awk '$1 > 1 { print $1 }')
}

# describe_partition <dev> -> "12G, no filesystem" / "12G, ext4, label 'data'"
describe_partition() {
    local bytes size what
    device_attrs "$1" || return 1
    bytes=$(device_bytes "$1")
    if [[ -n $bytes ]]; then size=$(human_size "$bytes"); else size=${DEV_SIZE:-?}; fi
    if [[ $DEV_FSTYPE == crypto_LUKS ]]; then
        what="LUKS2 container"
    else
        what=${DEV_FSTYPE:-no filesystem}
    fi
    [[ -n $DEV_LABEL ]] && what="$what, label '$DEV_LABEL'"
    printf '%s, %s' "$size" "$what"
}

# --- the takeover shape: --keep-esp, in the installer's own words -------------
#
# A --keep-esp install is a takeover: partition 1 (the ESP) survives, every
# partition after it goes, and the space becomes one root plus the ISO partition
# at the end. show_plan() prints that as labelled rows, --describe carries the
# same facts and one sentence, and a window quotes the sentence instead of
# paraphrasing the rule. These read only what --describe already reads - the
# firmware mode and each partition's type GUID - so a front end can gate its
# confirm screen on the same rule the console applies before anything is
# written; keeping_esp_problem() adds the checks that need sgdisk, the live
# medium and a measurement of free room on top.

# takeover_refusal <disk> -> why --keep-esp cannot take over that disk, in the
# installer's words, or nothing when it can.
takeover_refusal() {
    local disk=$1 first count=0 dev
    if [[ ${FW:-$(firmware_mode)} != uefi ]]; then
        printf 'a --keep-esp install needs UEFI: the ESP it keeps is an EFI system partition'
        return 0
    fi
    first=$(part_path "$disk" 1)
    if ! device_attrs "$first" 2>/dev/null || ! is_esp_type "${DEV_PARTTYPE:-}"; then
        printf 'partition 1 of %s is not an EFI system partition' "$disk"
        return 0
    fi
    while IFS= read -r dev; do
        if [[ -n $dev ]]; then count=$((count + 1)); fi
    done < <(disk_partitions "$disk")
    if ((count <= 1)); then
        printf '%s has no other partition to replace: install onto a blank disk instead' "$disk"
    fi
    return 0
}

# takeover_keeps <disk> -> the partition a takeover keeps: partition 1, the ESP.
takeover_keeps() { part_path "$1" 1; }

# takeover_deletes <disk> -> one "<dev>|<description>" line per partition a
# takeover deletes, in table order: everything after the partition it keeps.
takeover_deletes() {
    local disk=$1 keeps dev
    keeps=$(takeover_keeps "$disk")
    while IFS= read -r dev; do
        [[ -n $dev ]] || continue
        [[ $dev == "$keeps" ]] && continue
        printf '%s|%s\n' "$dev" "$(describe_partition "$dev")"
    done < <(disk_partitions "$disk")
}

# takeover_sentence <disk> -> the whole takeover as one paragraph, for a confirm
# screen that must not paraphrase it: what survives, what goes, and what
# replaces them. show_plan() spells the same facts out as rows.
takeover_sentence() {
    local disk=$1 keeps goes='' dev desc root iso
    keeps=$(takeover_keeps "$disk")
    root=$(part_path "$disk" 2)
    iso=$(part_path "$disk" 3)
    while IFS='|' read -r dev desc; do
        [[ -n $dev ]] || continue
        goes+="${goes:+, }$dev ($desc)"
    done < <(takeover_deletes "$disk")
    printf '%s (%s) is kept and never formatted. Every other partition on %s is deleted, with everything on it: %s. That space becomes one Otter root at %s and a %s FAT32 OTTERISO partition at %s, at the end of the disk. The kept ESP'"'"'s previous loaders, UKIs and menus are removed, and systemd-boot with exactly one Otter entry is written.' \
        "$keeps" "$(describe_partition "$keeps")" "$disk" "${goes:-nothing}" "$root" "$ISO_PART_SIZE" "$iso"
}

# ---------------------------------------------------------------------------
# What a whole-disk install destroys. A person is about to lose every partition
# on the disk, and "erased completely" is not the same sentence as "this disk
# holds your other system, your Otter root and the ISO you booted from". The
# list is evidence from the table, not a promise, and the plan screen prints it
# before anything is written.

# esp_holds_otter <esp-part> -> 0 when that ESP carries EFI/otter, which is what
# makes an encrypted partition beside it this machine's own root rather than
# somebody else's. Best effort: a filesystem that cannot be mounted read-only
# (a dirty one) answers "not known" rather than being forced.
esp_holds_otter() {
    local part=$1 dir
    dir=$(mktemp -d "${RUN_DIR:-/tmp}/esp-otter.XXXXXX") || return 1
    if mount -t vfat -o ro -- "$part" "$dir" 2>/dev/null; then
        [[ -d $dir/EFI/otter ]]
        local found=$?
        umount -- "$dir" 2>/dev/null || true
        rmdir -- "$dir" 2>/dev/null || true
        return $found
    fi
    rmdir -- "$dir" 2>/dev/null || true
    return 1
}

# partition_role <partition> -> what that partition is, in the words a person
# needs before it is erased.
partition_role() {
    local dev=$1 ours=0
    if is_esp_type "${DEV_PARTTYPE:-}"; then
        printf 'EFI system partition'
        return
    fi
    if [[ $DEV_LABEL == OTTERISO ]]; then
        printf 'the installer ISO%s' "$([[ -n $(live_medium_part) && $dev == "$(live_medium_part)" ]] && printf ' this session booted from')"
        return
    fi
    if [[ $DEV_LABEL == otter-root ]]; then
        printf 'an Otter root (unencrypted)'
        return
    fi
    case $DEV_FSTYPE in
        crypto_LUKS)
            printf 'an encrypted filesystem'
            ;;
        LVM2_member | linux_raid_member | zfs_member)
            printf 'part of another system (%s)' "$DEV_FSTYPE"
            ;;
        swap) printf 'a swap partition' ;;
        '') printf 'no filesystem' ;;
        *)
            if [[ $DEV_LABEL == *[Oo]tter* ]]; then
                printf "an Otter filesystem (label '%s')" "$DEV_LABEL"
            else
                printf 'a %s filesystem%s' "$DEV_FSTYPE" "${DEV_LABEL:+, label '$DEV_LABEL'}"
            fi
            ;;
    esac
}

# disk_erase_inventory <disk> -> one line per partition on it:
#   /dev/nvme0n1p2|882G|crypto_LUKS|an encrypted filesystem
# The third field is the filesystem, for a caller that wants to be terse; the
# fourth is what partition_role says it is.
disk_erase_inventory() {
    local disk=$1 line NAME='' TYPE='' SIZE='' FSTYPE='' LABEL='' PARTTYPE='' MOUNTPOINT='' PKNAME=''
    while IFS= read -r line; do
        eval "$line"
        [[ ${TYPE:-} == part ]] || continue
        [[ ${PKNAME:-} == "${disk##*/}" ]] || continue
        device_attrs "/dev/${NAME:-}" || continue
        printf '%s|%s|%s|%s\n' "/dev/${NAME:-}" "${DEV_SIZE:-?}" "${DEV_FSTYPE:-none}" "$(partition_role "/dev/${NAME:-}")"
    done < <(lsblk -P -no NAME,TYPE,SIZE,FSTYPE,LABEL,PARTTYPE,MOUNTPOINT,PKNAME)
}

# ---------------------------------------------------------------------------
# Whether a device can be a target at all, and why not.
#
# Nothing here writes: it is the same evidence the prompts and the plan screen
# use, and it is re-read immediately before the first write (assert_partition_
# ready) so a partition that changed under us is refused rather than erased.

# target_problem <dev> -> prints the reason and fails when there is one.
target_problem() {
    local dev=$1 live med parent bytes
    if [[ $dev != /dev/* ]]; then
        printf '%s is not a device name (it should look like /dev/vda or /dev/nvme0n1p5)\n' "$dev"
        return 1
    fi
    if ! is_block_device "$dev"; then
        printf '%s is not a block device\n' "$dev"
        return 1
    fi
    if ! device_attrs "$dev"; then
        printf '%s cannot be read: lsblk reports nothing for it\n' "$dev"
        return 1
    fi
    live=$(live_medium_disk)
    med=$(live_medium_part)
    case $DEV_TYPE in
        disk)
            if [[ -n $live && $dev == "$live" && -n $med && $med == "$live" ]]; then
                printf '%s is the live medium itself: it cannot be the install target\n' "$dev"
                return 1
            fi
            if ! disk_in_list "$dev"; then
                printf '%s is not a whole disk this installer can see (a partition, or the live medium?)\n' "$dev"
                return 1
            fi
            if disk_is_busy "$dev"; then
                printf '%s has partitions mounted; refusing to touch it\n' "$dev"
                return 1
            fi
            # Erasing the table of the disk the live session reads from removes
            # the medium mid-install: pacstrap then dies with the disk already
            # gone. That is a refusal, never a warning.
            if [[ -n $live && $dev == "$live" ]] && ! live_medium_in_ram; then
                printf '%s carries this live session (the ISO on %s), and the ISO is not in RAM: erasing the table would remove the medium the install is reading from, part-way through.\n    Boot the ISO with copytoram=y, install from a USB stick, or name the existing partition with --target: a partition target writes nothing outside itself\n' \
                    "$dev" "$(live_medium_part)"
                return 1
            fi
            ;;
        part)
            parent=$DEV_PKNAME
            # Only the medium's own device is refused. A partition beside it on
            # the same disk is a normal target - that is the reinstall that has
            # no USB (otter#90) - because nothing outside the partition is
            # written.
            if on_live_medium "$dev"; then
                printf '%s is the live medium (or is on a medium that is its whole disk): it cannot be the install target\n' "$dev"
                return 1
            fi
            if [[ -n $DEV_MOUNTPOINT ]]; then
                printf '%s is mounted at %s; unmount it first\n' "$dev" "$DEV_MOUNTPOINT"
                return 1
            fi
            if is_esp_type "$DEV_PARTTYPE"; then
                printf '%s is an EFI system partition, not a root filesystem (it is what --esp names)\n' "$dev"
                return 1
            fi
            case $DEV_FSTYPE in
                crypto_LUKS)
                    # Our own container is a legitimate Otter root - a finished
                    # encrypted install, or one that stopped after luksFormat
                    # and before mkfs. Anything else is somebody else's data and
                    # is refused whatever the flags say.
                    if ! is_otter_luks "$dev"; then
                        printf '%s is a LUKS container: encrypted data of some other system, and this installer never destroys one\n' "$dev"
                        return 1
                    fi
                    ;;
                LVM2_member | linux_raid_member | zfs_member | swap)
                    printf "%s is %s, part of another system's storage; refusing to format it\n" "$dev" "$DEV_FSTYPE"
                    return 1
                    ;;
                '')
                    ;;
                *)
                    # Our own label is the one filesystem that is this
                    # installer's to reformat (a --force reinstall); anything
                    # else is somebody's data until the person says otherwise.
                    if [[ $DEV_LABEL != otter-root ]] && ((!WIPE_PARTITION)); then
                        printf '%s already has a %s filesystem on it: the data of another system. Pass --wipe-partition to format it anyway\n' "$dev" "$DEV_FSTYPE"
                        return 1
                    fi
                    ;;
            esac
            bytes=$(device_bytes "$dev")
            if [[ -z $bytes ]]; then
                printf '%s: cannot read its size\n' "$dev"
                return 1
            fi
            if ((bytes < MIN_ROOT_BYTES)); then
                printf '%s is %s, below the %s an install needs\n' "$dev" \
                    "$(human_size "$bytes")" "$(human_size "$MIN_ROOT_BYTES")"
                return 1
            fi
            ;;
        *)
            printf '%s is a %s, not a disk or a partition\n' "$dev" "${DEV_TYPE:-device}"
            return 1
            ;;
    esac
    return 0
}

# free_space_problem <disk> <size> -> the reason the disk's free space cannot
# take a partition of that size, when it cannot.
free_space_problem() {
    local disk=$1 size=$2 bytes have
    if [[ $disk != /dev/* ]] || ! is_block_device "$disk"; then
        printf '%s is not a block device\n' "$disk"
        return 1
    fi
    if ! device_attrs "$disk"; then
        printf '%s cannot be read: lsblk reports nothing for it\n' "$disk"
        return 1
    fi
    if [[ $DEV_TYPE != disk ]]; then
        printf '%s is not a whole disk: free space is a region of a disk\n' "$disk"
        return 1
    fi
    if ! bytes=$(size_to_bytes "$size"); then
        printf "'%s' is not a size (try 40G or 20000M)\n" "$size"
        return 1
    fi
    if ((bytes < MIN_ROOT_BYTES)); then
        printf 'a %s root is below the %s an install needs\n' \
            "$(human_size "$bytes")" "$(human_size "$MIN_ROOT_BYTES")"
        return 1
    fi
    have=$(disk_free_bytes "$disk") || {
        printf '%s has no GPT free space to install into\n' "$disk"
        return 1
    }
    if ((bytes > have)); then
        printf '%s has %s of free space, less than the %s asked for\n' \
            "$disk" "$(human_size "$have")" "$(human_size "$bytes")"
        return 1
    fi
    return 0
}

# partition_table_rows <sgdisk --print output> -> the partition rows only
partition_table_rows() {
    grep -E '^ *[0-9]+ +[0-9]+ +[0-9]+' <<<"$1" || true
}

# partition_table_is_additive <before> <after> <slot> -> 0 when the only
# difference between the two tables is one new partition in <slot>.
#
# This is the whole safety of a free-space install: every existing row has to
# appear unchanged - number, start, end, type code and name - and exactly one
# row may be new.
partition_table_is_additive() {
    local before=$1 after=$2 slot=$3 line new=0 added=''
    while IFS= read -r line; do
        [[ -n $line ]] || continue
        grep -qxF -- "$line" <<<"$after" || return 1
    done < <(partition_table_rows "$before")
    while IFS= read -r line; do
        [[ -n $line ]] || continue
        grep -qxF -- "$line" <<<"$before" && continue
        new=$((new + 1))
        added=$line
    done < <(partition_table_rows "$after")
    ((new == 1)) || return 1
    [[ $(awk '{print $1}' <<<"$added") == "$slot" ]] || return 1
    return 0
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

# firmware_booted_uefi -> the kernel's own evidence, in one place: the mode the
# install uses (firmware_mode) and the check at the end of the bootloader phase
# (assert_boot) read the same fact, so neither can drift from it.
firmware_booted_uefi() { [[ -d /sys/firmware/efi ]]; }

firmware_mode() {
    firmware_mode_for "$(firmware_booted_uefi && echo yes || echo no)"
}

# Which loader an install writes, from the same firmware mode the bootloader
# phase forks on: the ESP gets systemd-boot, a legacy BIOS gets GRUB. A front end
# renders this fact instead of offering a choice the console never asks about.
boot_loader_for() {
    case $1 in
        uefi) printf 'systemd-boot' ;;
        bios) printf 'grub' ;;
        *) die "internal: firmware mode '$1' is neither uefi nor bios" ;;
    esac
}

boot_loader() {
    boot_loader_for "$(firmware_mode)"
}

# One line a person at the console can read back.
firmware_summary() {
    if (( ${ENCRYPT:-0} )); then
        case $1 in
            uefi) printf 'UEFI: a 1 GiB EFI system partition with systemd-boot, one ext4 root inside a LUKS2 container' ;;
            bios) printf 'BIOS/legacy: GRUB on a 1 MiB BIOS boot partition, one ext4 root' ;;
            *) die "internal: unknown firmware '$1'" ;;
        esac
        return
    fi
    case $1 in
        uefi) printf 'UEFI: a 1 GiB EFI system partition with systemd-boot, one ext4 root' ;;
        bios) printf 'BIOS/legacy: GRUB on a 1 MiB BIOS boot partition, one ext4 root' ;;
        *) die "internal: unknown firmware '$1'" ;;
    esac
}

# The same line for the screen, which for an alongside install cannot promise
# an ESP of its own: it uses the one the machine already has.
plan_firmware_summary() {
    local fw=${1:-$FW} enc=''
    (( ${ENCRYPT:-0} )) && enc=' inside a LUKS2 container'
    if alongside; then
        case $fw in
            uefi)
                if [[ -n ${ROOT_PART:-} ]]; then
                    printf 'UEFI: systemd-boot and the kernel in /%s on %s, one ext4 root in %s%s' \
                        "$ESP_OWN_DIR" "${ESP_PART:-the ESP}" "$ROOT_PART" "$enc"
                else
                    printf 'UEFI: systemd-boot and the kernel in /%s on %s, one ext4 root in the new partition%s' \
                        "$ESP_OWN_DIR" "${ESP_PART:-the ESP}" "$enc"
                fi
                ;;
            *) firmware_summary "$fw" ;;
        esac
        return
    fi
    firmware_summary "$fw"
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

# gpt_first_usable / gpt_last_usable <disk> -> the usable sector range the
# table declares. The layout below is computed from these rather than from
# sgdisk's relative sizing, so the rehearsal, the real run and the test can all
# name the same sectors.
gpt_first_usable() {
    gpt_table "$1" | sed -n 's/^First usable sector is \([0-9][0-9]*\),.*$/\1/p' | head -n1
}

gpt_last_usable() {
    gpt_table "$1" | sed -n 's/^.*last usable sector is \([0-9][0-9]*\)$/\1/p' | head -n1
}

# gpt_row <disk> <slot> -> that partition's row from sgdisk --print
gpt_row() {
    partition_table_rows "$(gpt_table "$1")" | awk -v s="$2" '$1 == s'
}

# keep_esp_layout <disk> -> "root_start root_end iso_start iso_end", or a
# sentence on stderr and a failure. Read-only: this is what the checks, the
# plan screen and the rehearsal all read, so the partition phase cannot invent a
# different answer.
keep_esp_layout() {
    local disk=$1 sector first last p1_start p1_end align iso_bytes iso_sectors
    local root_start root_end iso_start iso_end
    sector=$(gpt_sector_bytes "$disk")
    [[ -n $sector ]] || sector=512
    first=$(gpt_first_usable "$disk")
    last=$(gpt_last_usable "$disk")
    [[ -n $first && -n $last ]] || { printf 'cannot read the usable sector range of %s\n' "$disk"; return 1; }
    read -r _ p1_start p1_end _ < <(gpt_row "$disk" 1)
    [[ -n ${p1_end:-} ]] || { printf '%s has no partition 1 to keep\n' "$disk"; return 1; }

    if ! iso_bytes=$(size_to_bytes "$ISO_PART_SIZE"); then
        printf "'%s' is not an ISO partition size (try 2G)\n" "$ISO_PART_SIZE"; return 1
    fi
    align=$((1024 * 1024 / sector))
    ((align > 0)) || align=1
    iso_sectors=$(((iso_bytes + sector - 1) / sector))
    iso_sectors=$(((iso_sectors + align - 1) / align * align))
    root_start=$((((p1_end + 1 + align - 1) / align) * align))
    iso_start=$(((last - iso_sectors + 1) / align * align))
    root_end=$((iso_start - 1))
    if ((root_start <= p1_end || root_end <= root_start)); then
        printf 'partition 1 ends at sector %s and the disk ends at %s: there is no room for a root and a %s ISO partition after it\n' \
            "$p1_end" "$last" "$ISO_PART_SIZE"
        return 1
    fi
    if (((root_end - root_start + 1) * sector < MIN_ROOT_BYTES)); then
        printf 'deleting everything after partition 1 leaves %s for the root, below the %s an install needs\n' \
            "$(human_size "$(((root_end - root_start + 1) * sector))")" "$(human_size "$MIN_ROOT_BYTES")"
        return 1
    fi
    printf '%s %s %s %s\n' "$root_start" "$root_end" "$iso_start" "$((last))"
    return 0
}

# keeping_esp_problem <disk> -> why this disk cannot take a --keep-esp install.
keeping_esp_problem() {
    local disk=$1 p1 problem
    # The firmware, the kept partition and "there is something else to replace"
    # are takeover_refusal's, so the document and the console refuse for the same
    # reason; what is left needs a table, the live medium and a measurement.
    problem=$(takeover_refusal "$disk")
    [[ -z $problem ]] || { printf '%s\n' "$problem"; return 1; }
    device_attrs "$disk" || { printf '%s cannot be read\n' "$disk"; return 1; }
    [[ $DEV_TYPE == disk ]] || { printf '%s is not a whole disk\n' "$disk"; return 1; }
    live_iso_kernel >/dev/null ||
        { printf 'the live medium carries no kernel to put on the ISO partition: boot an image that has one\n'; return 1; }
    esp_room_problem "$(part_path "$disk" 1)" >/dev/null ||
        { printf 'the ESP on %s cannot hold this install: %s\n' "$disk" "$(esp_room_problem "$(part_path "$disk" 1)")"; return 1; }
    keep_esp_layout "$disk" >/dev/null || return 1
    return 0
}

# partition_table_keeping_esp <before> <after> -> 0 when partition 1 is
# untouched and the only rows left are the new 2 and 3. The counterpart of
# partition_table_is_additive for the destructive mode: the rehearsal has to
# prove the ESP survives byte for byte, not just that nothing new appeared.
partition_table_keeping_esp() {
    local before=$1 after=$2 line p1
    p1=$(partition_table_rows "$before" | awk '$1 == 1')
    [[ -n $p1 ]] || return 1
    grep -qxF -- "$p1" <<<"$after" || return 1
    while IFS= read -r line; do
        [[ -n $line ]] || continue
        [[ $(awk '{print $1}' <<<"$line") == 1 ]] && continue
        grep -qxF -- "$line" <<<"$after" && return 1
    done < <(partition_table_rows "$before")
    [[ $(partition_table_rows "$after" | wc -l) -eq 3 ]] || return 1
    [[ -n $(partition_table_rows "$after" | awk '$1 == 2') ]] || return 1
    [[ -n $(partition_table_rows "$after" | awk '$1 == 3') ]] || return 1
    return 0
}

# partition_disk_keeping_esp <disk> -> keep p1, replace everything after it with
# a root (p2) and the ISO partition (p3). Same rehearsal discipline as the
# free-space install: sgdisk --pretend first, compare, then write, compare again.
partition_disk_keeping_esp() {
    local disk=$1 before pretend after root_start root_end iso_start iso_end
    local -a slots=() args=()
    before=$(gpt_table "$disk")
    [[ -n $before ]] || die "cannot read a GPT partition table on $disk: nothing was written"
    read -r root_start root_end iso_start iso_end < <(keep_esp_layout "$disk") ||
        die "$(keep_esp_layout "$disk" 2>&1): nothing was written"

    mapfile -t slots < <(partition_table_rows "$before" | awk '$1 > 1 { print $1 }')
    for slot in "${slots[@]}"; do
        args+=(-d "$slot")
    done
    args+=(-n "2:${root_start}:${root_end}" -t 2:8300 -c 2:"OTTER root")
    args+=(-n "3:${iso_start}:${iso_end}" -t 3:8300 -c 3:OTTERISO)

    if ! pretend=$(sgdisk --pretend "${args[@]}" "$disk" -p 2>&1); then
        printf '%s\n' "$pretend" >&2
        die "sgdisk refuses to lay out $disk: nothing was written"
    fi
    partition_table_keeping_esp "$before" "$pretend" || {
        diff <(partition_table_rows "$before") <(partition_table_rows "$pretend") | sed 's/^/    /' >&2
        die "refusing to repartition $disk: the rehearsal would not keep partition 1 and only add the root and ISO partitions (nothing was written)"
    }

    sgdisk "${args[@]}" -- "$disk" >/dev/null
    partprobe -- "$disk" 2>/dev/null || blockdev --rereadpt "$disk" 2>/dev/null || true
    udevadm settle

    after=$(gpt_table "$disk")
    partition_table_keeping_esp "$before" "$after" ||
        die "the partition table of $disk is not what was rehearsed: stopping before anything is formatted"
    [[ $(partition_table_rows "$after") == "$(partition_table_rows "$pretend")" ]] ||
        die "the partition table of $disk does not match the rehearsal: stopping before anything is formatted"

    ROOT_PART=$(part_path "$disk" 2)
    ISO_PART=$(part_path "$disk" 3)
    info "kept $ESP_PART; $ROOT_PART is the new root and $ISO_PART the ISO partition"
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
    # partprobe is parted's and the live ISO does not carry parted; blockdev is
    # util-linux's and is always there. Either way the kernel's own re-read on
    # close is what usually does it.
    partprobe -- "$disk" 2>/dev/null || blockdev --rereadpt "$disk" 2>/dev/null || true
    udevadm settle
}

# create_partition_in_free_space <disk> <size> -> sets ROOT_PART.
#
# The rehearsal is the safety. sgdisk --pretend applies the exact command in
# memory, and the table it would produce is compared with the real one before
# a byte is written: every existing partition must keep its start, its end, its
# type and its name, and the only new row may be the one asked for. A command
# that would move or renumber anything is refused with the disk untouched.
create_partition_in_free_space() {
    local disk=$1 size=$2 before pretend after slot reason
    before=$(gpt_table "$disk")
    [[ -n $before ]] || die "cannot read a GPT partition table on $disk: nothing was written"
    slot=$(awk '/^ *[0-9]+ +[0-9]+ +[0-9]+/ { if ($1 > m) m = $1 } END { print m + 1 }' <<<"$before")
    ((slot <= 128)) || die "$disk has no free partition slot left (128 are in use): nothing was written"

    # -p last, and not after --: sgdisk applies the print in command-line order,
    # so printing first shows the table as it was and the rehearsal proves
    # nothing (measured against gptfdisk 1.0.10).
    if ! pretend=$(sgdisk --pretend -n "$slot:0:+$size" -t "$slot:8300" -c "$slot:OTTER root" "$disk" -p 2>&1); then
        printf '%s\n' "$pretend" >&2
        die "sgdisk refuses to put $size on $disk: nothing was written"
    fi
    partition_table_is_additive "$before" "$pretend" "$slot" || {
        reason=$(diff <(partition_table_rows "$before") <(partition_table_rows "$pretend") | sed 's/^/    /')
        printf '%s\n' "$reason" >&2
        die "refusing to partition $disk: the new partition would not be the only change (nothing was written)"
    }

    sgdisk -n "$slot:0:+$size" -t "$slot:8300" -c "$slot:OTTER root" -- "$disk" >/dev/null
    partprobe -- "$disk" 2>/dev/null || blockdev --rereadpt "$disk" 2>/dev/null || true
    udevadm settle

    after=$(gpt_table "$disk")
    partition_table_is_additive "$before" "$after" "$slot" ||
        die "the partition table of $disk is not what was rehearsed: stopping before the new partition is formatted"
    ROOT_PART=$(part_path "$disk" "$slot")
    info "created $ROOT_PART ($size) in the free space on $disk; every existing partition is unchanged"
}

# The last check before the first write. Everything the prompt validated is
# re-read here, so a partition that was mounted, filled or swapped since is
# refused instead of formatted.
assert_partition_ready() {
    local problem
    if problem=$(target_problem "$ROOT_PART"); then
        return 0
    fi
    die "refusing to format $ROOT_PART: $problem"
}

format_and_mount() {
    local disk=$1 fw=$2
    ROOT_PART=$(part_path "$disk" 2)
    [[ -b $ROOT_PART ]] || die "partitioning $disk produced $ROOT_PART: not a block device"

    if ((ENCRYPT)); then
        prepare_encrypted_root "$ROOT_PART"
    else
        umount -R -- "$TARGET" 2>/dev/null || true
        mkfs.ext4 -q -F -L otter-root "$ROOT_PART"
        # The type is named rather than detected. udev probes a partition the
        # moment it appears, which is before mkfs has run, and mount's libblkid
        # cache then still says "no filesystem": the mount falls back to trying
        # every type in /proc/filesystems and fails with a squashfs error on a
        # partition that is perfectly good vfat (measured in a VM, 2026-12-07).
        mount -t ext4 -- "$ROOT_PART" "$TARGET"
    fi
    install -d -m 0755 "$TARGET/boot"

    if [[ $fw == uefi ]]; then
        ESP_PART=$(part_path "$disk" 1)
        [[ -b $ESP_PART ]] || die "partitioning $disk produced $ESP_PART: not a block device"
        mkfs.fat -F32 -n OTTER_ESP "$ESP_PART" >/dev/null
        [[ $(blkid -p -o value -s TYPE "$ESP_PART") == vfat ]] ||
            die "mkfs.fat left no FAT filesystem on $ESP_PART"
        mount -t vfat -- "$ESP_PART" "$TARGET/boot"
    fi
}

# format_alongside <firmware> -> the partition phase for a partition target:
# format that partition, mount it, mount the existing ESP, and make our own
# directory on the ESP. Nothing else is written: not the table, not the ESP's
# other files, not its label.
format_alongside() {
    local fw=$1
    if [[ $fw != uefi ]]; then
        die "an alongside install needs UEFI: a BIOS/legacy install writes the disk's
    master boot record, which belongs to the system already on it. Install onto a
    whole disk instead, or boot the ISO in UEFI mode."
    fi
    [[ -n $ROOT_PART && -b $ROOT_PART ]] || die "internal: an alongside install has no root partition"
    [[ -n $ESP_PART && -b $ESP_PART ]] || die "an alongside install needs an existing EFI system partition"
    assert_partition_ready

    if ((ENCRYPT)); then
        prepare_encrypted_root "$ROOT_PART"
    else
        if is_otter_luks "$ROOT_PART" && (( ! ${WIPE_PARTITION:-0} )); then
            die "$ROOT_PART holds an Otter encrypted root. Pass --encrypt to install into it,
    or --wipe-partition to replace it with an unencrypted root. Nothing was changed."
        fi
        umount -R -- "$TARGET" 2>/dev/null || true
        mkfs.ext4 -q -F -L otter-root "$ROOT_PART"
        mount -t ext4 -- "$ROOT_PART" "$TARGET"
    fi
    install -d -m 0755 "$TARGET/boot"
    mount -t vfat -- "$ESP_PART" "$TARGET/boot" ||
        die "cannot mount the EFI system partition $ESP_PART: it is not readable as FAT"
    read_root_partuuid
    install -d -m 0755 "$TARGET/$(kern_subdir)"
}

# format_and_mount_keeping_esp <disk> -> filesystems for the takeover layout:
# the root on p2 (inside LUKS2 when encrypting), the ESP (p1) mounted as it is,
# and a fresh FAT32 ISO partition on p3.
format_and_mount_keeping_esp() {
    local disk=$1
    ESP_PART=$(part_path "$disk" 1)
    [[ -b $ROOT_PART ]] || die "partitioning $disk produced $ROOT_PART: not a block device"
    [[ -b $ESP_PART ]] || die "the ESP $ESP_PART to keep is not a block device"
    [[ -b $ISO_PART ]] || die "partitioning $disk produced $ISO_PART: not a block device"

    if ((ENCRYPT)); then
        prepare_encrypted_root "$ROOT_PART"
    else
        umount -R -- "$TARGET" 2>/dev/null || true
        mkfs.ext4 -q -F -L otter-root "$ROOT_PART"
        mount -t ext4 -- "$ROOT_PART" "$TARGET"
    fi
    install -d -m 0755 "$TARGET/boot"
    mount -t vfat -- "$ESP_PART" "$TARGET/boot" ||
        die "cannot mount the EFI system partition $ESP_PART: it is the partition this install keeps, and it is not readable as FAT"
    mkfs.fat -F32 -n OTTERISO "$ISO_PART" >/dev/null ||
        die "cannot format the ISO partition $ISO_PART"
    info "iso partition: $ISO_PART is $ISO_PART_SIZE of FAT32 labelled OTTERISO"
}

# prepare_target <firmware> -> the partition phase's whole body, per mode.
prepare_target() {
    case $TARGET_MODE in
        disk)
            if ((KEEP_ESP)); then
                partition_disk_keeping_esp "$DISK"
                format_and_mount_keeping_esp "$DISK"
            else
                partition_disk "$DISK" "$1"
                format_and_mount "$DISK" "$1"
            fi
            ;;
        partition)
            format_alongside "$1"
            ;;
        space)
            create_partition_in_free_space "$DISK" "$FREE_SIZE"
            format_alongside "$1"
            ;;
        *) die "internal: unknown target mode '$TARGET_MODE'" ;;
    esac
    # The root partition's PARTUUID is what an encrypted root is named by on the
    # kernel command line and what an alongside install names its ESP files
    # after, so every install reads it once its partition exists.
    read_root_partuuid
}


# ---------------------------------------------------------------------------
# The preflight: every answer and every requirement this install can be
# refused for, read before the first byte of the target is written.
#
# The partition phase is the one phase that cannot be undone. A refusal that
# arrives after it has run leaves a machine with no system and no data, which
# is what happened on the first whole-disk install (CHA-234): the disk was
# erased, and then `configure` refused the account it had been given, the
# bootloader phase found the loader requirements unmet, and a run with
# --encrypt asked for its passphrase after `sgdisk --zap-all`.
#
# So the answers are validated where they are answered, and validate_install_plan
# reads every refusal again at the top of the partition phase. Each function
# below is read-only: the one write in this section is the passphrase file,
# under RUN_DIR.

# The shortest administrator password this installer sets. The generated one is
# 20 characters; a supplied one below this is refused while nothing is written,
# rather than by chpasswd after the disk is gone.
MIN_ADMIN_PASSWORD_LENGTH=8

# admin_name_problem <name> -> why that name cannot be this install's admin
# account, or nothing when it can. Empty is a refusal, not a default: `useradd`
# on it fails, and the run that hit it had already erased the disk (CHA-237).
admin_name_problem() {
    local name=${1:-}
    if [[ -z $name ]]; then
        printf 'the administrator account name is empty: pass one with --admin-user, or use the default'
        return 1
    fi
    if ! validate_username "$name"; then
        printf "'%s' is not a usable account name for the installed machine (lower case letters, digits, '_' and '-', and not 'root' or 'otter-agent')" "$name"
        return 1
    fi
    return 0
}

# admin_password_problem [password] -> why `chpasswd` would not take it, or
# nothing. An empty value is allowed here until password selection takes place.
# `chpasswd` reads one `user:password` line per account: a line break in the
# password is read as a second account, and a password under the floor is
# refused here rather than after the partition table is gone.
admin_password_problem() {
    local pw=${1:-}
    [[ -n $pw ]] || return 0
    if [[ $pw == *$'\n'* || $pw == *$'\r'* ]]; then
        printf 'the administrator password carries a line break, which chpasswd would read as a second account'
        return 1
    fi
    if ((${#pw} < MIN_ADMIN_PASSWORD_LENGTH)); then
        printf 'the administrator password is %d characters; at least %d are required' \
            "${#pw}" "$MIN_ADMIN_PASSWORD_LENGTH"
        return 1
    fi
    return 0
}

# disk_layout_problem <disk> <firmware> -> why a whole-disk install cannot lay
# its fixed layout out on that disk, or nothing. The layout is data
# (partition_spec), so the only thing the disk decides is whether it has the
# sectors for it: a disk that is too small fails inside sgdisk *after*
# --zap-all today.
disk_layout_problem() {
    local disk=$1 fw=$2 bytes need=0 size type name size_bytes
    if ! bytes=$(device_bytes "$disk") || [[ ! $bytes =~ ^[0-9]+$ ]]; then
        printf 'cannot read the size of %s' "$disk"
        return 1
    fi
    while IFS='|' read -r size type name; do
        [[ -n $size ]] || continue
        if [[ $size == 0 ]]; then
            need=$((need + MIN_ROOT_BYTES))
        elif size_bytes=$(size_to_bytes "$size"); then
            need=$((need + size_bytes))
        else
            printf 'the %s layout names an unreadable size: %s' "$fw" "$size"
            return 1
        fi
    done < <(partition_spec "$fw")
    ((need > 0)) || { printf 'the %s layout is empty' "$fw"; return 1; }
    if ((bytes < need)); then
        printf '%s is %s, below the %s this layout needs (its partitions plus a %s root)' \
            "$disk" "$(human_size "$bytes")" "$(human_size "$need")" "$(human_size "$MIN_ROOT_BYTES")"
        return 1
    fi
    return 0
}

# esp_mount_problem <part> -> why that ESP cannot be mounted as FAT, or
# nothing. Read-only (a read-only mount, removed again). An install beside an
# existing system formats its root *and then* mounts the ESP; an ESP that is
# not readable as FAT fails there today, with the root already formatted.
esp_mount_problem() {
    local part=$1 dir
    is_block_device "$part" || { printf '%s is not a block device' "$part"; return 1; }
    dir=$(mktemp -d "${RUN_DIR:-/tmp}/esp.XXXXXX") || return 1
    if mount -t vfat -o ro -- "$part" "$dir" 2>/dev/null; then
        umount -- "$dir" 2>/dev/null || true
        rmdir -- "$dir" 2>/dev/null || true
        return 0
    fi
    rmdir -- "$dir" 2>/dev/null || true
    printf '%s cannot be mounted as FAT: the kernel, the initramfs and the loader entry would have nowhere to go' "$part"
    return 1
}

# bootloader_problem <firmware> -> why this install could not end with a boot
# the firmware would start, or nothing. assert_boot reads the finished disk;
# this reads the same requirements while nothing is written, because a machine
# that cannot boot the result is not a machine to erase first.
bootloader_problem() {
    local fw=$1 problem esp
    case $fw in
        uefi)
            firmware_booted_uefi ||
                { printf 'this console did not boot through UEFI firmware, so a UEFI install cannot write a loader the firmware would start'; return 1; }
            if alongside || (( ${KEEP_ESP:-0} )); then
                esp=${ESP_PART:-}
                if [[ -z $esp ]] && (( ${KEEP_ESP:-0} )); then esp=$(part_path "${DISK:-}" 1); fi
                [[ -n $esp ]] ||
                    { printf 'an install that keeps or shares an existing system needs an EFI system partition, and none was found'; return 1; }
                if ! problem=$(esp_problem "$esp"); then
                    printf '%s\n' "$problem"
                    return 1
                fi
                if ! problem=$(esp_room_problem "$esp"); then
                    printf '%s cannot take this install: %s' "$esp" "$problem"
                    return 1
                fi
                if ! problem=$(esp_mount_problem "$esp"); then
                    printf '%s\n' "$problem"
                    return 1
                fi
            fi
            ;;
        bios)
            if firmware_booted_uefi; then
                printf 'this console booted through UEFI, so a BIOS install would write a loader this firmware does not start'
                return 1
            fi
            ;;
        *)
            printf 'internal: unknown firmware %s' "${fw:-?}"
            return 1
            ;;
    esac
    return 0
}

# validate_admin_answer -> the admin account this run has been given, before
# the disk question. Called as soon as the answers are known (flags, the
# environment, or a record) and again inside validate_answers.
validate_admin_answer() {
    local problem
    if ! problem=$(admin_name_problem "${ADMIN_USER:-}"); then
        die "$problem. Nothing was changed."
    fi
    if ! problem=$(admin_password_problem "${ADMIN_PASSWORD:-}"); then
        die "$problem. Nothing was changed."
    fi
    return 0
}

# validate_answers -> every answer an install needs, including the root
# passphrase for a container this run creates. A resume arrives here with the
# container already open, so needs_new_passphrase is false and nothing is asked.
validate_answers() {
    local problem
    validate_admin_answer
    if (( ${ENCRYPT:-0} )); then
        problem=$(encryption_refusal "${FW:-}")
        [[ -z $problem ]] || die "$problem"
        require_cryptsetup
        if needs_new_passphrase; then
            luks_read_new_passphrase
        fi
    fi
    return 0
}

# validate_install_plan -> every refusal a fresh install can make, read before
# the plan screen and again at the top of the partition phase.
#
# A resume does not come here: its target is already partitioned, mounted and
# waiting at a later phase, so validate_answers is the whole of its preflight.
validate_install_plan() {
    local problem
    validate_answers
    case ${TARGET_MODE:-disk} in
        disk)
            if ! problem=$(target_problem "${DISK:-}"); then
                die "refusing to install onto ${DISK:-?}: $problem. Nothing was changed."
            fi
            if (( ${KEEP_ESP:-0} )); then
                if ! problem=$(keeping_esp_problem "$DISK"); then
                    die "--keep-esp cannot use $DISK: $problem. Nothing was changed."
                fi
            elif ! problem=$(disk_layout_problem "$DISK" "${FW:-}"); then
                die "the layout cannot be written on $DISK: $problem. Nothing was changed."
            fi
            ;;
        partition)
            if ! problem=$(target_problem "${ROOT_PART:-}"); then
                die "refusing to format ${ROOT_PART:-?}: $problem. Nothing was changed."
            fi
            ;;
        space)
            if ! problem=$(free_space_problem "${DISK:-}" "${FREE_SIZE:-}"); then
                die "the free space on ${DISK:-?} cannot take this install: $problem. Nothing was changed."
            fi
            ;;
        *)
            die "internal: unknown target mode '${TARGET_MODE:-}'"
            ;;
    esac
    if ! problem=$(bootloader_problem "${FW:-}"); then
        die "$problem. Nothing was changed."
    fi
    return 0
}

# cleanup_target -> release the target in the only order that works: unmount
# the root (and the ESP under it) before the mapper closes. A mounted
# filesystem keeps /dev/mapper/otter busy, cryptsetup then refuses the close,
# and the next run finds a mapping in use - the failed install that could not
# be retried (CHA-239). Never fails: it runs on the way out of a failure.
#
# The retries are for an interrupt, not for a normal failure: a Ctrl-C or a
# SIGTERM reaches the phase's child (pacstrap, pacman) at the same moment as
# this shell, and that child can take a moment to finish its own interrupt
# handling with files still open under the target. Measured in a KVM guest: one
# attempt can land inside that window, and then the mapper cannot close.
cleanup_target() {
    local try
    for try in 1 2 3 4 5; do
        mountpoint -q "$TARGET" 2>/dev/null || break
        umount -R -- "$TARGET" 2>/dev/null && break
        (( try < 5 )) && sleep 0.5
    done
    luks_close
}


# ---------------------------------------------------------------------------
# Finding an existing install, for --resume. The root filesystem carries the
# label otter-root, so it can be found again without a device name surviving a
# reboot - and since #81 the search is over partitions, not over disks: an
# otter root may be one partition among several, and its disk belongs to
# somebody else.

# otter_root_parts -> one line per partition labelled otter-root:
# /dev/vda2|12G|ext4|/mnt (the last field is its mountpoint, often empty)
# disk_partitions <disk> -> one device path per partition, in table order.
# It reads the same lsblk -P form as the rest of this file, so a front end that
# renders lib/describe.sh's JSON and the console that asks the questions see the
# same rows.
disk_partitions() {
    local line NAME='' TYPE='' PKNAME=''
    while IFS= read -r line; do
        eval "$line"
        [[ ${TYPE:-} == part ]] || continue
        [[ /dev/${PKNAME:-} == "$1" ]] || continue
        printf '/dev/%s\n' "$NAME"
    done < <(lsblk -P -no NAME,TYPE,PKNAME)
}

otter_root_parts() {
    local line NAME='' TYPE='' SIZE='' FSTYPE='' LABEL='' MOUNTPOINT=''
    while IFS= read -r line; do
        eval "$line"
        [[ ${TYPE:-} == part ]] || continue
        [[ ${LABEL:-} == otter-root ]] || continue
        printf '/dev/%s|%s|%s|%s\n' "$NAME" "${SIZE:-?}" "${FSTYPE:-?}" "${MOUNTPOINT:-}"
    done < <(lsblk -P -no NAME,TYPE,SIZE,FSTYPE,LABEL,MOUNTPOINT)
}

# resume_candidates [dev] -> the partitions a resume may continue, one per
# line. With a device, only that device (a partition) or that disk's
# partitions; otherwise every partition on the machine labelled otter-root.
resume_candidates() {
    local part
    if (($#)); then
        if device_attrs "$1" && [[ $DEV_TYPE == part ]]; then
            [[ $DEV_LABEL == otter-root ]] && printf '%s\n' "$1"
            return 0
        fi
        otter_root_parts | cut -d'|' -f1 | while read -r part; do
            [[ /dev/$(lsblk -no PKNAME -- "$part" 2>/dev/null | head -n1) == "$1" ]] && printf '%s\n' "$part"
        done
        return 0
    fi
    otter_root_parts | cut -d'|' -f1
}

# The ESP a resume mounts: the device the state file recorded while it is still
# an EFI system partition, otherwise the one ESP on the install's disk. An
# ambiguity is a refusal, never a guess: the wrong ESP means a boot entry for
# a partition the firmware would not start.
resolve_recorded_esp() {
    local candidates
    if [[ -n ${ESP_PART:-} ]] && device_attrs "$ESP_PART" && is_esp_type "$DEV_PARTTYPE"; then
        return 0
    fi
    candidates=$(esp_candidates "$DISK" | cut -d'|' -f1)
    [[ -n $candidates ]] || return 1
    [[ $(wc -l <<<"$candidates") -eq 1 ]] || return 1
    ESP_PART=$candidates
    warn "the EFI system partition recorded in the state file is gone; using $ESP_PART, the one on $DISK"
    return 0
}

# mount_existing_install <part> -> 0 when that partition carries an otter root
# with a readable state file; the target is then mounted and the state loaded.
#
# The ESP is mounted too for a UEFI install, because the bootloader phase reads
# it; an install whose ESP is missing is one this installer cannot finish, and
# saying so here is better than failing inside the bootloader phase.
PROBE_PROBLEM=

mount_existing_install() {
    local part=$1 disk dev found_encrypted=0 state_encrypted=0
    [[ -b $part ]] || return 1
    disk=$(lsblk -no PKNAME -- "$part" 2>/dev/null | head -n1)
    PROBE_PROBLEM=

    umount -R -- "$TARGET" 2>/dev/null || true
    luks_close

    if is_otter_luks "$part"; then
        found_encrypted=1
        require_cryptsetup
        if ! luks_ask_passphrase "$part"; then
            PROBE_PROBLEM="$part is an Otter encrypted root, and this run has no passphrase for it"
            return 1
        fi
        if ! luks_open "$part"; then
            luks_forget_passphrase
            PROBE_PROBLEM="$part is an Otter encrypted root, and that passphrase did not open it"
            return 1
        fi
        dev=/dev/mapper/$CRYPT_NAME
        if ! has_root_filesystem "$dev"; then
            luks_close
            luks_forget_passphrase
            PROBE_PROBLEM="$part is an Otter encrypted root with no root filesystem inside it: an install that stopped after the container was created and before mkfs"
            return 1
        fi
        ENCRYPT=1
    else
        dev=$part
        ENCRYPT=0
    fi

    if ! mount -t ext4 -- "$dev" "$TARGET"; then
        luks_close
        PROBE_PROBLEM="$part does not carry an ext4 Otter root"
        return 1
    fi
    if ! state_load; then
        umount -- "$TARGET" 2>/dev/null || true
        luks_close
        PROBE_PROBLEM="$part carries no readable Otter install state"
        return 1
    fi
    ((ENCRYPT)) && state_encrypted=1

    # The state file and the device have to agree about encryption. A container
    # whose state says it is not encrypted (or the reverse) is not a plan this
    # run can continue, and guessing which one is right is how a half-finished
    # install becomes a booted machine with the wrong root.
    if ((found_encrypted != state_encrypted)); then
        umount -- "$TARGET" 2>/dev/null || true
        luks_close
        PROBE_PROBLEM="$part and its install state disagree about whether the root is encrypted"
        return 1
    fi

    ROOT_PART=$part
    [[ -n $disk ]] && DISK=/dev/$disk
    read_root_partuuid

    if [[ $FW == uefi ]]; then
        if ! resolve_recorded_esp; then
            warn "no single EFI system partition on ${DISK:-?} to continue from: that disk has none, or more than one"
            umount -R -- "$TARGET" 2>/dev/null || true
            return 1
        fi
        install -d -m 0755 "$TARGET/boot"
        mount -t vfat -- "$ESP_PART" "$TARGET/boot" || {
            umount -R -- "$TARGET" 2>/dev/null || true
            return 1
        }
    fi

    return 0
}

# target_scope_problem <part> -> why the install on that partition is not the
# one this run named as its target, or nothing when it is.
#
# A --target run may only continue the install on the device it named. The
# search is already narrowed by resume_candidates, but narrowing is a filter,
# not a decision: a root that came back from somewhere else is refused here by
# name, because mounting it would continue another disk's install (CHA-236).
target_scope_problem() {
    local part=$1 disk
    [[ -n ${TARGET_ARG:-} ]] || return 0
    if device_attrs "$TARGET_ARG" && [[ $DEV_TYPE == part ]]; then
        [[ $part == "$TARGET_ARG" ]] && return 0
        printf 'the install found is on %s, not on the target partition %s' "$part" "$TARGET_ARG"
        return 1
    fi
    disk=$(lsblk -no PKNAME -- "$part" 2>/dev/null | head -n1)
    if [[ -n $disk ]]; then
        [[ /dev/$disk == "$TARGET_ARG" ]] && return 0
        printf 'the install found is on %s (on /dev/%s), not on the target %s' "$part" "$disk" "$TARGET_ARG"
        return 1
    fi
    printf 'cannot tell which disk %s is on, so it cannot be shown to be the target %s' "$part" "$TARGET_ARG"
    return 1
}

# probe_install -> 0 when exactly one otter root in scope carries a state file;
# $TARGET is then mounted and the state loaded.
#
# The search is over partitions, not disks: an otter root may be one partition
# among several on a disk that belongs to another system. Two otter roots are a
# refusal, not a guess - picking one at random is how a resume would continue
# the wrong machine. With --target the scope is the named device: a root that
# is anywhere else is refused rather than continued.
probe_install() {
    local -a parts=()
    local detail problem
    mapfile -t parts < <(resume_candidates ${TARGET_ARG:+"$TARGET_ARG"})
    ((${#parts[@]})) || return 1
    if ((${#parts[@]} > 1)); then
        detail=$(otter_root_parts | sed 's/^/    /')
        die "$((${#parts[@]})) partitions carry an otter root, so a resume would have to guess:
$detail
    Pass the one to continue with: ${prog:-otter-installer} --resume --target /dev/..."
    fi
    if ! problem=$(target_scope_problem "${parts[0]}"); then
        die "$problem.
    A resume continues only the install on the target you named. Nothing was changed."
    fi
    mount_existing_install "${parts[0]}" || return 1
    # The mounted install decided its own target from the device it was found
    # on; it has to be the same answer this run gave. (mount_existing_install
    # sets DISK from the partition's parent, ROOT_PART from the partition.)
    if ! problem=$(target_scope_problem "${ROOT_PART:-${parts[0]}}"); then
        die "$problem.
    A resume continues only the install on the target you named. Nothing was changed."
    fi
    # The record is only this run's plan when it describes the same layout. A
    # whole-disk --keep-esp run over an install that went into one partition of
    # that disk is a new plan, not a resume: the takeover deletes the partition
    # the record names. Forgetting it here is what lets the window's own command
    # line (--auto --disk … --keep-esp --encrypt, no --force) reach a real
    # install instead of dying on a plan it cannot continue (otter#185).
    if recorded_plan_superseded; then
        say ""
        say "  ${B}Recorded plan superseded${N}"
        say "  The install on this disk went into $ROOT_PART, beside what is on it."
        say "  This run replaces that layout with --keep-esp: partition 1 is kept and"
        say "  every other partition is deleted, so that record cannot be continued."
        say "  It is dropped, and the install starts from the partition phase."
        state_forget
        umount -R -- "$TARGET" 2>/dev/null || true
        luks_close
        return 1
    fi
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
        otter-release otter-tailnet otter-verify
    # The encrypt hook and the binary it runs at boot come from cryptsetup;
    # without it the installed machine could not open its own root.
    if (( ${ENCRYPT:-0} )); then
        printf 'cryptsetup\n'
    fi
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

    # No .network file: since #74 both roles run NetworkManager, which brings up
    # a DHCP connection for an ethernet device on its own (configure_network_manager
    # in lib/network.sh is what enables it, and what a server needs to join Wi-Fi).
    ln -sfn /run/systemd/resolve/stub-resolv.conf "$TARGET/etc/resolv.conf"

    printf 'LANG=en_US.UTF-8\n' >"$TARGET/etc/locale.conf"
    printf 'KEYMAP=%s\n' "$KEYBOARD_LAYOUT" >"$TARGET/etc/vconsole.conf"
    ln -sfn /usr/share/zoneinfo/UTC "$TARGET/etc/localtime"

    # docker.service is here rather than in a role step for the same reason
    # tailscaled is: the package list (lib/role.sh) carries Docker on both roles,
    # and an engine nothing starts answers every `docker` command with "cannot
    # connect to the Docker daemon". Enabled, not started - the first boot owns
    # starting it - and no account is added to the `docker` group, so a person
    # runs `sudo docker`.
    in_target <<'EOF'
set -euo pipefail
sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen >/dev/null
systemctl enable systemd-resolved.service >/dev/null
systemctl enable fstrim.timer >/dev/null 2>&1 || true
systemctl enable tailscaled.service >/dev/null
systemctl enable docker.service >/dev/null
EOF
}

# ---------------------------------------------------------------------------
# Boot. The kernel and initramfs are built for both modes; only the loader and
# its configuration differ.
#
# CachyOS's linux-cachyos keeps vmlinuz under /usr/lib/modules and ships no
# mkinitcpio preset (profiles/otter/.../customize_airootfs.sh documents this
# for the ISO), so the installed system gets an explicit kernel + initramfs
# pair, which both loaders then read.
#
# A whole-disk install keeps that pair at the ESP's root (/boot) and owns the
# ESP. An alongside install keeps it in /boot/EFI/otter on a shared ESP: inside
# our own directory, so nothing else on that partition is replaced.

KERNEL=
KERNEL_DIR= # inside the target: /boot for a whole disk, /boot/EFI/otter/<uuid> alongside
BOOT_ENTRY_WAY= # alongside only: "shared" (the machine's own menu lists Otter) or "firmware"

# The installed machine's kernel command line. A server is headless and is
# driven over serial, so it boots with both consoles. A client has a display and
# no serial port; a `console=ttyS0` there makes systemd's getty generator start
# serial-getty@ttyS0 on a port with no terminal behind it, and agetty
# restart-loops the journal every boot (CHA-163). The live ISO keeps both
# consoles - that is what makes a VM test reachable - and this is only what the
# installed machine boots with.
# boot_console -> the console= parameters of the installed kernel.
#
# The role is a proxy, not evidence: a server is not necessarily headless and a
# laptop is not necessarily on a screen. So the installer also keeps the serial
# console when it is *running* on one - the machine that has no display at all
# boots the ISO over serial, and after the install it has to be readable there
# too, or the passphrase prompt of an encrypted root is invisible.
console_is_serial() {
    local tty
    tty=$(readlink -f /proc/self/fd/0 2>/dev/null || true)
    [[ $tty == /dev/ttyS* || $tty == /dev/hvc* || $tty == /dev/ttyAMA* ]]
}

boot_console() {
    if [[ ${ROLE:-} == server ]] || console_is_serial; then
        printf 'console=tty0 console=ttyS0,115200n8'
    else
        printf 'console=tty0'
    fi
}

kern_subdir() {
    if alongside; then
        printf 'boot/%s/%s' "$ESP_OWN_DIR" "$ROOT_PARTUUID"
    else
        printf 'boot'
    fi
}

# The path a systemd-boot entry uses: relative to the ESP's own root.
kernel_entry_prefix() {
    if alongside; then
        printf '/%s/%s/' "$ESP_OWN_DIR" "$ROOT_PARTUUID"
    else
        printf '/'
    fi
}

# The loader entry's file name. A whole-disk install has the ESP to itself and
# keeps otter.conf; an alongside install names its entry after its own root
# partition, so two Otter roots sharing one ESP keep their own entries.
entry_name() {
    if alongside; then
        printf 'otter-%s.conf' "$ROOT_PARTUUID"
    else
        printf 'otter.conf'
    fi
}

# The root partition's PARTUUID is what an alongside install names its files
# after: it survives a reformat and a rename of the device, and it is what tells
# two roots on one ESP apart.
read_root_partuuid() {
    ROOT_PARTUUID=$(blkid -s PARTUUID -o value -- "$ROOT_PART" 2>/dev/null || true)
    [[ -n $ROOT_PARTUUID ]] ||
        die "cannot read the partition UUID of $ROOT_PART: the boot entry is named by it"
}

# A kernel package's own mkinitcpio preset can be set up to build unified kernel
# images straight onto the ESP (CachyOS and Arch both ship that as an option, and
# a machine that had a UKI boot chain has it enabled). A UKI is a second boot
# entry with its own command line, which for an encrypted root is a command line
# that does not carry cryptdevice= and so cannot boot. This install boots
# vmlinuz + initramfs from the ESP, so the presets are told not to make UKIs and
# anything the packages already wrote is removed.
disable_uki_presets() {
    local preset
    for preset in "$TARGET"/etc/mkinitcpio.d/*.preset; do
        [[ -e $preset ]] || continue
        sed -i -e 's|^\(default_uki=\)|#\1|' -e 's|^\(fallback_uki=\)|#\1|' -- "$preset"
        printf '\ndefault_uki=""\nfallback_uki=""\n' >>"$preset"
    done
    if compgen -G "$TARGET/boot/EFI/Linux/*.efi" >/dev/null; then
        info "esp: removing the unified kernel images the installed packages wrote: this install boots vmlinuz + initramfs"
        rm -f -- "$TARGET"/boot/EFI/Linux/*.efi
    fi
    return 0
}

install_kernel() {
    install_mkinitcpio_conf
    disable_uki_presets
    KERNEL_DIR=$(kern_subdir)
    KERNEL=$(in_target "$KERNEL_DIR" <<'EOF'
set -euo pipefail
kdir=$1
shopt -s nullglob
for moddir in /usr/lib/modules/*/; do
    [[ -f ${moddir}pkgbase ]] || continue
    pkgbase=$(<"${moddir}pkgbase")
    cp -f "${moddir}vmlinuz" "/${kdir}/vmlinuz-${pkgbase}"
    mkinitcpio -k "${moddir}vmlinuz" -c /etc/mkinitcpio.conf \
        -g "/${kdir}/initramfs-${pkgbase}.img" >/dev/null
    printf '%s\n' "$pkgbase"
done
EOF
)
    [[ -n $KERNEL ]] || die "no kernel package installed in the target: nothing to boot"
}

# Does that initramfs carry the keyboard map? An encrypted root's passphrase is
# typed before the root exists, so the keymap has to be inside the initramfs;
# without it a passphrase is typed on whatever layout the boot loader defaulted
# to and the disk cannot be opened. The configure phase wrote vconsole.conf
# before the initramfs was built, so the keymap hook had something to carry.
#
# What the hook leaves behind depends on mkinitcpio: up to 41 it copied the maps
# and /etc/vconsole.conf in, and from 42 it compiles the map to /keymap.bin
# (or /keymap.utf8 for a UTF-8 locale, where it also keeps /keymap.utf8). A
# check that knows only the first shape fails every install from an ISO whose
# target installs mkinitcpio 42, which is why both are here (otter#128's walk).
initramfs_has_keymap() {
    local file=$1 listing
    [[ -r $file ]] || return 1
    command -v lsinitcpio >/dev/null 2>&1 || return 1
    lsinitcpio -l "$file" 2>/dev/null |
        grep -qE 'kbd/keymaps|vconsole\.conf|(^|/)keymap\.(bin|utf8)$'
}

assert_initramfs_keymap() {
    local file=$TARGET/$KERNEL_DIR/initramfs-$KERNEL.img
    initramfs_has_keymap "$file" ||
        die "the initramfs in /$KERNEL_DIR carries no keyboard map: an encrypted root's passphrase would be typed in the boot loader's default layout. The mkinitcpio configuration needs the keyboard and keymap hooks (files/mkinitcpio.conf)."
    info "initramfs: carries the $KEYBOARD_LAYOUT keyboard map"
}

# The systemd-boot entry: its root is the ESP, so the paths are relative to the
# ESP's root - /vmlinuz-<kernel> on a whole-disk install, /EFI/otter/... on a
# shared one.
boot_entry() {
    local kernel=$1 uuid=$2 prefix=${3:-/}
    printf 'title   Otter\n'
    printf 'linux   %svmlinuz-%s\n' "$prefix" "$kernel"
    printf 'initrd  %sinitramfs-%s.img\n' "$prefix" "$kernel"
    printf 'options %s\n' "$(boot_options "$uuid")"
}

# The GRUB entry. Here /boot is a directory on the root filesystem, so GRUB's
# root is that filesystem and the paths carry /boot/ - unlike the systemd-boot
# entry, whose root is the ESP mounted at /boot.
grub_entry() {
    local kernel=$1 uuid=$2
    printf 'menuentry "Otter" {\n'
    printf '    linux /boot/vmlinuz-%s %s\n' "$kernel" "$(boot_options "$uuid")"
    printf '    initrd /boot/initramfs-%s.img\n' "$kernel"
    printf '}\n'
}

# efi_entry_at <esp-part-number> <path fragment> -> 0 when the firmware already
# lists an Otter entry pointing at that loader on that partition of the ESP.
efi_entry_at() {
    local part=$1 fragment=$2
    command -v efibootmgr >/dev/null 2>&1 || return 1
    [[ -d /sys/firmware/efi/efivars ]] || return 1
    efibootmgr -v 2>/dev/null |
        grep -i -- 'Otter' | grep -F -- "HD($part,GPT" | grep -Fi -- "$fragment" >/dev/null
}

install_boot_uefi() {
    local uuid=$1 disk=$2

    if alongside; then
        install_boot_uefi_alongside "$uuid"
        return
    fi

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

    prune_otter_entries "$TARGET/boot" otter.conf
    boot_entry "$KERNEL" "$uuid" >"$TARGET/boot/loader/entries/otter.conf"

    # bootctl inside a chroot deliberately skips EFI variable changes ("Not
    # booted with EFI or running in a container"), so the NVRAM entry is
    # written from the live environment, which really is booted through EFI.
    # The removable-media copy above is the fallback when this cannot work
    # (firmware without NVRAM write support, or a console that is not EFI).
    if command -v efibootmgr >/dev/null 2>&1 && [[ -d /sys/firmware/efi/efivars ]]; then
        if ((KEEP_ESP)); then
            remove_dead_efi_entries "$disk"
            remove_otter_efi_entries
            if efibootmgr -c -d "$disk" -p 1 -L Otter -l '\EFI\systemd\systemd-bootx64.efi' >/dev/null 2>&1; then
                info "bootloader: one firmware boot entry 'Otter' written to NVRAM"
            else
                warn "this firmware refused a boot entry for Otter; the disk still boots through EFI/BOOT/BOOTX64.EFI"
            fi
            [[ $(otter_efi_entry_count) == 1 ]] ||
                warn "the firmware lists $(otter_efi_entry_count) Otter boot entries, not one: check with efibootmgr -v"
        elif efibootmgr 2>/dev/null | grep -qE '^Boot[0-9A-Fa-f]+\*? Otter([[:space:]]|$)'; then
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

# esp_has_own_loader <esp-mountpoint> -> 0 when that ESP already holds a loader
# or a menu of its own, which is what makes loader.conf (its default entry and
# timeout) somebody else's file. An ESP with nothing on it but what this install
# just wrote is fair game.
esp_has_own_loader() {
    local mnt=$1 entry
    [[ -e $mnt/loader/loader.conf ]] && return 0
    [[ -e $mnt/EFI/systemd/systemd-bootx64.efi ]] && return 0
    for entry in "$mnt"/loader/entries/*.conf; do
        [[ -e $entry ]] || continue
        [[ ${entry##*/} == otter*.conf ]] && continue
        return 0
    done
    return 1
}

# A takeover keeps the machine's ESP and makes it Otter's. The promise that
# there is no other OS left on the disk is only true if its loaders, its UKIs and
# its menus go with the partitions, so this removes the paths this installer
# knows: Limine, rEFInd, GRUB, systemd-boot, the removable-media fallback, the
# UKIs under EFI/Linux, the previous Otter's own directory, and every loader
# entry (our own is written after this). Anything else on the ESP - a Windows
# loader, a vendor tool - is not this installer's to delete and stays.
clean_esp_for_takeover() {
    local mnt=$1 path
    for path in EFI/otter EFI/limine EFI/refind EFI/GRUB EFI/systemd EFI/BOOT EFI/Linux loader; do
        [[ -e $mnt/$path ]] || continue
        info "esp: removing /$path from $ESP_PART (the system it belonged to is being replaced)"
        rm -rf -- "$mnt/$path"
    done
    # Every vendor directory, not only the loaders this installer knows by name.
    # A takeover deletes every partition on this disk except the ESP, so a loader
    # left in /EFI/<vendor> names an operating system that no longer exists - and
    # the firmware or systemd-boot will offer it, which is the "second option that
    # points at nothing" this shape exists to remove. systemd-boot writes
    # EFI/systemd and EFI/BOOT back itself, right after this.
    for path in "$mnt"/EFI/*; do
        [[ -e $path ]] || continue
        info "esp: removing /${path#"$mnt"/} from $ESP_PART (its operating system is being deleted)"
        rm -rf -- "$path"
    done
    # Loose files at the root of the ESP: the previous loader's config, the
    # copies a rescue run leaves beside it, its own kernel pair, and the
    # directory a pre-install rescue writes. systemd-boot lists the kernel at the
    # ESP root, so a stray pair would sit next to ours in the menu.
    for path in "$mnt"/limine.conf "$mnt"/limine.conf.* "$mnt"/vmlinuz-*                 "$mnt"/initramfs-*.img "$mnt"/EFI/otter-prep; do
        [[ -e $path ]] || continue
        info "esp: removing /${path#"$mnt"/} from $ESP_PART (a leftover, not a loader this install keeps)"
        rm -rf -- "$path"
    done
    return 0
}

# An entry this installer wrote on an ESP it shares with an earlier Otter
# install points at a root partition that no longer exists: an alongside
# reinstall into a reformatted partition gets a new PARTUUID, and the takeover
# deletes its own partitions outright. The entry that replaced it goes in the
# same directory, so anything else named otter-*.conf is last time's and goes.
prune_otter_entries() {
    local mnt=$1 keep=$2 entry
    for entry in "$mnt"/loader/entries/otter-*.conf; do
        [[ -e $entry ]] || continue
        [[ ${entry##*/} == "$keep" ]] && continue
        info "bootloader: dropping the previous Otter entry /loader/entries/${entry##*/}"
        rm -f -- "$entry"
    done
    return 0
}

# The disk carries its own installer: partition 3 is a FAT32 volume labelled
# OTTERISO and the ISO file lives on it as /otter.iso. systemd-boot cannot read
# inside an ISO, so the menu entry starts a kernel and an initramfs from the ESP
# and hands the kernel the ISO's partition: archiso's hook loop-mounts the file
# and the installer runs from the disk. The pair is copied from the live medium
# this install is running from, which is the same image.
#
# The ISO file itself is not on a USB medium - the stick is the image, not a
# file inside it - so it is copied when one is named in OTTER_ISO_SOURCE (a file
# or a block device holding the image) or found on the live medium's mount, and
# the entry is written either way: a later copy to /otter.iso is all it needs.
# live_iso_kernel -> "vmlinuz-... initramfs-...", the kernel pair on the live
# medium. Not a fixed name: the profile names them after the kernel package
# (vmlinuz-linux-cachyos here), and an image built with another kernel would
# otherwise get a menu entry pointing at nothing.
live_iso_kernel() {
    local src=${OTTER_LIVE_MEDIA:-/run/archiso/bootmnt} k i
    # The image keeps them under its install directory (boot/x86_64/ here, but
    # otter/boot/x86_64/ on the ISO this profile builds), so search from the
    # medium's root rather than from one fixed path.
    k=$(find "$src" -maxdepth 4 -type f -name 'vmlinuz-*' -print -quit 2>/dev/null || true)
    i=$(find "$src" -maxdepth 4 -type f -name 'initramfs-*.img' -print -quit 2>/dev/null || true)
    [[ -n $k && -n $i ]] || return 1
    printf '%s %s\n' "$k" "$i"
}

# The image's own directory under the medium, which is what archisobasedir has
# to name: an initramfs told the wrong one mounts the ISO and then finds no root
# filesystem in it ("no root file system image found", dropped to a rescue
# shell). This profile's ISO keeps everything under otter/, upstream archiso
# under arch/, so it is read from where the kernel pair was found.
iso_basedir() {
    local source=$1 k=$2 rel
    rel=${k#"$source"/}
    if [[ $rel == "$k" || $rel != */* ]]; then
        printf 'arch\n'
        return 0
    fi
    printf '%s\n' "${rel%%/*}"
}

install_iso_boot_entry() {
    local mnt=$TARGET/boot source=${OTTER_LIVE_MEDIA:-/run/archiso/bootmnt} iso_uuid entry isofile mount size have
    local pair k i basedir
    [[ -n ${ISO_PART:-} ]] || return 0
    [[ -b $ISO_PART ]] || return 0

    if ! pair=$(live_iso_kernel); then
        die "the live medium has no kernel pair under $source/boot: the ISO partition $ISO_PART would get a menu entry that starts nothing"
    fi
    k=${pair% *}
    i=${pair#* }
    basedir=$(iso_basedir "$source" "$k")
    [[ -d $source/$basedir ]] ||
        die "the live medium has no /$basedir: the installer entry would point the initramfs at a directory that is not in the image"
    iso_uuid=$(blkid -s PARTUUID -o value "$ISO_PART" 2>/dev/null || true)
    if [[ -z $iso_uuid ]]; then
        warn "cannot read $ISO_PART's PARTUUID: the ISO partition gets no boot entry"
        return 0
    fi

    install -d -m 0755 "$mnt/$ESP_OWN_DIR/iso"
    install -m 0644 "$k" "$mnt/$ESP_OWN_DIR/iso/${k##*/}"
    install -m 0644 "$i" "$mnt/$ESP_OWN_DIR/iso/${i##*/}"
    entry=$mnt/loader/entries/otter-iso.conf
    install -d -m 0755 "$mnt/loader/entries"
    {
        printf 'title   Otter installer (this disk)\n'
        printf 'linux   /%s/iso/%s\n' "$ESP_OWN_DIR" "${k##*/}"
        printf 'initrd  /%s/iso/%s\n' "$ESP_OWN_DIR" "${i##*/}"
        printf 'options archisobasedir=%s img_dev=/dev/disk/by-partuuid/%s img_loop=/otter.iso cow_spacesize=1G console=tty0 console=ttyS0,115200n8\n' "$basedir" "$iso_uuid"
    } >"$entry"
    info "bootloader: entry /loader/entries/otter-iso.conf boots the ISO on $ISO_PART"

    isofile=${OTTER_ISO_SOURCE:-}
    if [[ -z $isofile ]]; then
        isofile=$(find "$source" -maxdepth 1 -type f -name '*.iso' -print -quit 2>/dev/null || true)
    fi
    if [[ -z $isofile ]]; then
        warn "no ISO file to put on $ISO_PART: copy one there as /otter.iso and the entry above boots it"
        return 0
    fi
    [[ -e $isofile ]] || { warn "$isofile does not exist: $ISO_PART holds no ISO yet"; return 0; }
    mount=$(mktemp -d)
    if ! mount "$ISO_PART" "$mount" 2>/dev/null; then
        rmdir "$mount"
        warn "cannot mount $ISO_PART: no ISO copied, the entry is still there"
        return 0
    fi
    # Numbers only: esp_free_bytes prints nothing when it cannot mount, and an
    # empty or non-numeric operand aborts the arithmetic, which reads as a
    # product crash in the middle of the last phase.
    have=$(esp_free_bytes "$ISO_PART" 2>/dev/null || true)
    [[ $have =~ ^[0-9]+$ ]] || have=0
    size=$(stat -c %s -- "$isofile" 2>/dev/null || true)
    [[ $size =~ ^[0-9]+$ ]] || size=0
    if (( size > have )); then
        warn "$isofile ($(human_size "$size")) does not fit on $ISO_PART ($(human_size "$have") free)"
    elif dd if="$isofile" of="$mount/otter.iso" bs=4M status=none; then
        sync
        size=$(stat -c %s "$mount/otter.iso" 2>/dev/null || echo 0)
        info "iso partition: $isofile copied to $ISO_PART as /otter.iso ($(human_size "$size"))"
    else
        warn "copying $isofile to $ISO_PART failed: the entry is there, the file is not"
    fi
    umount "$mount" 2>/dev/null || true
    rmdir "$mount" 2>/dev/null || true
    return 0
}

# dead_efi_entry_ids <disk> -> "ID:label" for every firmware entry that names
# this disk's GPT GUID, minus Otter's own.
#
# A takeover rewrites the partition table, so an entry whose device path carries
# this disk's GPT GUID now points at a partition that is gone: the previous boot
# loader's, another operating system's, a rescue run's. Deleting them is what
# makes "one boot path" true rather than a menu with options that lead nowhere.
# An entry for another *disk* is not this install's business and stays.
dead_efi_entry_ids() {
    local disk=$1 guid
    command -v efibootmgr >/dev/null 2>&1 || return 0
    [[ -d /sys/firmware/efi/efivars ]] || return 0
    guid=$(sgdisk -p "$disk" 2>/dev/null | sed -n 's/^Disk identifier (GUID): //p' | head -n1 | tr 'A-F' 'a-f')
    [[ -n $guid ]] || return 0
    efibootmgr -v 2>/dev/null |
        awk -v guid="$guid" 'BEGIN { IGNORECASE = 1 }
            /^Boot[0-9A-Fa-f]{4}/ && index(tolower($0), "hd(") && index(tolower($0), guid) {
                id = substr($1, 5, 4)
                $1 = ""
                sub(/^[*[:space:]]+/, "")
                sub(/[[:space:]]+HD\(.*$/, "")
                printf "%s:%s\n", id, $0
            }' |
        grep -v '^[0-9A-Fa-f]*:Otter$' || true
}

remove_dead_efi_entries() {
    local disk=$1 entry id label
    while IFS= read -r entry; do
        [[ -n $entry ]] || continue
        id=${entry%%:*}
        label=${entry#*:}
        info "firmware: removing boot entry '$label' ($id): its partition is being deleted"
        efibootmgr -b "$id" -B >/dev/null 2>&1 || true
    done < <(dead_efi_entry_ids "$disk")
    return 0
}

otter_efi_entry_count() {
    command -v efibootmgr >/dev/null 2>&1 || return 0
    [[ -d /sys/firmware/efi/efivars ]] || return 0
    efibootmgr 2>/dev/null | grep -cE '^Boot[0-9A-Fa-f]+\*? Otter([[:space:]]|$)' || true
}

# A takeover ends with exactly one Otter entry. The old ones point at a loader
# that has just been deleted, so removing them loses nothing; another OS's entry
# is left alone (it points at a partition this install deleted, but deleting
# firmware entries is not this installer's business).
remove_otter_efi_entries() {
    local ids id
    command -v efibootmgr >/dev/null 2>&1 || return 0
    [[ -d /sys/firmware/efi/efivars ]] || return 0
    ids=$(efibootmgr 2>/dev/null | sed -n 's/^Boot\([0-9A-Fa-f]\{4\}\)\*\{0,1\} Otter\([[:space:]].*\)\{0,1\}$/\1/p')
    for id in $ids; do
        efibootmgr -b "$id" -B >/dev/null 2>&1 || true
    done
    return 0
}

# UEFI on an ESP that belongs to the machine's existing system.
#
# At most four things are added to that partition: our own systemd-boot copy
# and loader.conf, both only when esp_has_own_loader finds no menu to join; and
# the kernel, initramfs and loader entry, which live where systemd-boot reads
# them - ESP_OWN_DIR for the kernel, /loader/entries/ for the entry. EFI/systemd
# (another system's loader) and EFI/BOOT (its firmware fallback) are never
# touched.
#
# loader.conf is therefore the one file outside ESP_OWN_DIR that another
# system's boot could depend on, and it is written only when no systemd-boot
# menu was found. A machine whose loader is not systemd-boot (Limine, GRUB)
# does not read it, so its own boot is unchanged - but that is detection by
# elimination, not by name; otter#89 carries the evidence and the gap.
install_boot_uefi_alongside() {
    local uuid=$1 esp_disk esp_num loader entry name path shared=1
    esp_disk=$(lsblk -no PKNAME -- "$ESP_PART" 2>/dev/null | head -n1)
    esp_num=$(lsblk -no PARTN -- "$ESP_PART" 2>/dev/null | head -n1)
    [[ -n $esp_disk && -n $esp_num ]] || die "cannot tell which partition $ESP_PART is: refusing to write a boot entry"
    [[ -n ${ROOT_PARTUUID:-} ]] || read_root_partuuid

    name=$(entry_name)
    loader=$TARGET/boot/$ESP_OWN_DIR/systemd-bootx64.efi
    entry=$TARGET/boot/loader/entries/$name
    esp_has_own_loader "$TARGET/boot" || shared=0

    # Whose menu is this ESP? If another system already boots a systemd-boot
    # from it, that menu reads /loader/entries, so our entry appears in it, and
    # nothing else is needed: no loader copy, no loader.conf (its default entry
    # and timeout are its owner's), and no firmware entry - an "Otter" firmware
    # entry that lands in a menu whose default is the other system would be a
    # lie.
    install -d -m 0755 "$TARGET/boot/loader/entries" "$TARGET/$(kern_subdir)"
    prune_otter_entries "$TARGET/boot" "$name"
    boot_entry "$KERNEL" "$uuid" "$(kernel_entry_prefix)" >"$entry"
    if ((shared)); then
        BOOT_ENTRY_WAY=shared
        info "bootloader: the machine's own boot menu now lists Otter; its default entry is unchanged"
        info "bootloader: entry /loader/entries/$name on $ESP_PART (kernel $KERNEL)"
        return
    fi

    # No loader of its own: ours becomes the way in, so it gets its own copy, a
    # config that starts Otter, and a firmware boot entry that starts it.
    [[ -f $TARGET/usr/lib/systemd/boot/efi/systemd-bootx64.efi ]] ||
        die "systemd's own EFI loader is not in the target: nothing the firmware could start"
    BOOT_ENTRY_WAY=firmware
    install -d -m 0755 "$TARGET/boot/$ESP_OWN_DIR"
    install -m 0644 "$TARGET/usr/lib/systemd/boot/efi/systemd-bootx64.efi" "$loader"
    printf 'default %s\ntimeout 3\neditor no\n' "$name" >"$TARGET/boot/loader/loader.conf"
    info "bootloader: no other loader on $ESP_PART, so this ESP starts Otter"

    path='\EFI\otter\systemd-bootx64.efi'
    if command -v efibootmgr >/dev/null 2>&1 && [[ -d /sys/firmware/efi/efivars ]]; then
        if efi_entry_at "$esp_num" 'otter\systemd-bootx64.efi'; then
            info "bootloader: the firmware's own boot entry for Otter is already there"
        elif efibootmgr -c -d "/dev/$esp_disk" -p "$esp_num" -L Otter -l "$path" >/dev/null 2>&1; then
            info "bootloader: firmware boot entry 'Otter' written to NVRAM"
        else
            warn "this firmware refused a boot entry for Otter. The install is complete; the machine can be pointed at $path on $ESP_PART by hand:"
            warn "  efibootmgr -c -d /dev/$esp_disk -p $esp_num -L Otter -l '$path'"
        fi
    else
        warn "no efibootmgr or no EFI variables on this console: nothing can add Otter to the firmware's boot menu from here.
  The install is complete; add it by hand with: efibootmgr -c -d /dev/$esp_disk -p $esp_num -L Otter -l '$path'"
    fi
    info "bootloader: systemd-boot in /$ESP_OWN_DIR on $ESP_PART, entry /loader/entries/$name (kernel $KERNEL)"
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
    [[ -f $TARGET/$KERNEL_DIR/vmlinuz-$KERNEL ]] ||
        die "the kernel is missing from /$KERNEL_DIR: nothing to boot"
    [[ -f $TARGET/$KERNEL_DIR/initramfs-$KERNEL.img ]] ||
        die "the initramfs is missing from /$KERNEL_DIR: the machine would not reach its root"
    case $fw in
        uefi)
            if alongside; then
                [[ -f $TARGET/boot/loader/entries/$(entry_name) ]] ||
                    die "/loader/entries/$(entry_name) is missing from the ESP: nothing would list the entry"
                # Whose loader lists it matters: ours must be the file the
                # firmware entry points at, and on a machine that already has a
                # systemd-boot there is no copy of ours at all - the assertion
                # is that a loader which reads /loader/entries is there.
                if [[ ${BOOT_ENTRY_WAY:-} == firmware ]]; then
                    [[ -f $TARGET/boot/$ESP_OWN_DIR/systemd-bootx64.efi ]] ||
                        die "systemd-boot is not in /$ESP_OWN_DIR on the ESP: the firmware would find nothing to start"
                elif ! esp_has_own_loader "$TARGET/boot"; then
                    die "no systemd-boot on $ESP_PART reads /loader/entries: the entry would be listed by nothing"
                fi
                device_attrs "$ESP_PART" && is_esp_type "$DEV_PARTTYPE" ||
                    die "$ESP_PART is not an EFI system partition"
                firmware_booted_uefi ||
                    die "the install recorded UEFI but this console is not running under UEFI: refusing to leave a machine whose firmware would not start what was installed"
            else
                [[ -f $TARGET/boot/EFI/systemd/systemd-bootx64.efi ]] ||
                    die "systemd-boot is not on the ESP: bootctl install did not finish"
                [[ -f $TARGET/boot/loader/entries/otter.conf ]] ||
                    die "/boot/loader/entries/otter.conf is missing: the firmware would find no entry"
                # C12A7328-F81F-11D2-BA4B-00A0C93EC93B is the EFI system
                # partition type; the GUID, not its description, so the check
                # does not depend on how sgdisk words it.
                sgdisk -i 1 "$DISK" 2>/dev/null | grep -qi 'C12A7328-F81F-11D2-BA4B-00A0C93EC93B' ||
                    die "partition 1 of $DISK is not an EFI system partition"
                firmware_booted_uefi ||
                    die "the install recorded UEFI but this console is not running under UEFI: refusing to leave a disk with no loader the firmware can start"
                if ((KEEP_ESP)); then
                    [[ -f $TARGET/boot/loader/entries/otter-iso.conf ]] ||
                        die "/loader/entries/otter-iso.conf is missing: the disk would not boot the installer on $ISO_PART"
                    grep -qF "img_dev=/dev/disk/by-partuuid/" -- "$TARGET/boot/loader/entries/otter-iso.conf" ||
                        die "the ISO entry does not name the partition it boots: it would look for the ISO on the wrong disk"
                    local iso_kernel iso_initrd
                    iso_kernel=$(sed -n 's/^linux *//p' "$TARGET/boot/loader/entries/otter-iso.conf" | head -n1)
                    iso_initrd=$(sed -n 's/^initrd *//p' "$TARGET/boot/loader/entries/otter-iso.conf" | head -n1)
                    [[ -f $TARGET/boot/$iso_kernel && -f $TARGET/boot/$iso_initrd ]] ||
                        die "the ISO entry names $iso_kernel and $iso_initrd, which are not on the ESP: the menu entry would start nothing"
                    # One Otter entry that starts this install, one that starts
                    # the installer on the disk: nothing else named otter-*.
                    local entries
                    entries=$(find "$TARGET/boot/loader/entries" -maxdepth 1 -name 'otter*.conf' -printf '%f\n' | sort | tr '\n' ' ')
                    [[ $entries == "otter-iso.conf otter.conf " || $entries == "otter.conf otter-iso.conf " ]] ||
                        die "the ESP lists unexpected Otter entries ($entries): a reinstall must replace the one it wrote, not add to it"
                    [[ ! -e $TARGET/boot/EFI/limine && ! -e $TARGET/boot/limine.conf ]] ||
                        die "the previous system's Limine is still on the ESP: a takeover must leave no other loader behind"
                    # /EFI/otter is this install's own directory now (it holds the
                    # ISO entry's kernel), so the check is that nothing from the
                    # previous install survived inside it.
                    [[ -z $(find "$TARGET/boot/EFI/otter" -mindepth 1 -maxdepth 1 ! -name iso -print -quit 2>/dev/null) ]] ||
                        die "files from the previous Otter install are still in /EFI/otter: the takeover must replace them"
                    # bootctl creates an empty /EFI/Linux for its UKI tooling, so
                    # the question is whether anything is inside it, not whether
                    # the directory exists.
                    [[ -z $(find "$TARGET/boot/EFI/Linux" -name '*.efi' -print -quit 2>/dev/null) ]] ||
                        die "UKIs are still on the ESP: the previous system's kernels must be removed"
                    [[ $(otter_efi_entry_count) -le 1 ]] ||
                        die "the firmware lists more than one Otter boot entry after a takeover"
                    local dead
                    dead=$(dead_efi_entry_ids "$DISK")
                    [[ -z $dead ]] ||
                        die "the firmware still lists boot entries for partitions this install deleted ($(tr '\n' ' ' <<<"$dead")): the menu would offer systems that are gone"
                    local stray
                    # EFI/Linux is bootctl's own empty directory (checked above
                    # for UKIs), so it is not a leftover loader.
                    stray=$(find "$TARGET/boot/EFI" -mindepth 1 -maxdepth 1 \
                        ! -name systemd ! -name BOOT ! -name otter ! -name Linux -printf '%f ' 2>/dev/null)
                    [[ -z $stray ]] ||
                        die "the ESP still holds /EFI/$stray, a loader whose operating system this disk no longer has"
                fi
            fi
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
            if firmware_booted_uefi; then
                die "the install recorded BIOS but this console is running under UEFI: the disk would not be what the firmware starts"
            fi
            ;;
        *) die "internal: unknown firmware '$fw'" ;;
    esac

    if ((ENCRYPT)); then
        local entry
        case $fw in
            uefi)
                if alongside; then
                    entry=$TARGET/boot/loader/entries/$(entry_name)
                else
                    entry=$TARGET/boot/loader/entries/otter.conf
                fi
                ;;
            bios) entry=$TARGET/boot/grub/grub.cfg ;;
        esac
        grep -qF "cryptdevice=PARTUUID=$ROOT_PARTUUID:$CRYPT_NAME" -- "$entry" ||
            die "the loader entry does not name the encrypted root's container: the machine would not ask for a passphrase and would fail to mount /"
        grep -qF "root=/dev/mapper/$CRYPT_NAME" -- "$entry" ||
            die "the loader entry does not mount the opened container as /: the machine would not reach its root"
        luks_mapping_open ||
            die "the root container is not open: the bootloader phase was written against a root that is not there"
        if command -v lsinitcpio >/dev/null 2>&1; then
            local listing keymap
            listing=$(lsinitcpio "$TARGET/$KERNEL_DIR/initramfs-$KERNEL.img" 2>/dev/null || true)
            grep -q 'cryptsetup' <<<"$listing" ||
                die "the initramfs has no cryptsetup: the machine could not open its root at boot"
            keymap=$(sed -n 's/^KEYMAP=//p' "$TARGET/etc/vconsole.conf" 2>/dev/null | head -n1)
            [[ -n $keymap ]] ||
                die "the installed system has no KEYMAP: the passphrase prompt would use whatever layout the initramfs defaults to"
            # Two shapes: mkinitcpio's keymap hook compiles the map with
            # loadkeys and ships /keymap.bin, older hooks copy
            # /usr/share/kbd/keymaps/.../<KEYMAP>.map(.gz). Either is a keymap a
            # passphrase can be typed through; neither means the prompt uses
            # whatever layout the console defaults to.
            initramfs_has_keymap "$TARGET/$KERNEL_DIR/initramfs-$KERNEL.img" ||
                die "the initramfs carries no keymap (/keymap.bin or /${keymap}.map): a passphrase typed in another layout would not open the root"
        fi
    fi
}

# Room check for a shared ESP, re-measured at the moment it matters: the plan
# screen measured it before anything was written, and this is the same measure
# with the ESP actually mounted. The kernel and the initramfs are the big files,
# so this runs before they are copied.
assert_esp_room() {
    local need have
    alongside || return 0
    need=$MIN_ESP_FREE_BYTES
    have=$(df -B1 --output=avail -- "$TARGET/boot" 2>/dev/null | tail -n1 | tr -d ' ')
    [[ -n $have ]] || return 0
    if ((have < need)); then
        die "$ESP_PART has $(human_size "$have") free, less than the $(human_size "$need") a kernel, an initramfs and a loader need.
    The install is complete up to this phase; free space on the ESP (or delete
    another system's old kernels there), then continue with: otter-installer --resume"
    fi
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

preserve_resume_password() {
    if [[ -s $(initial_password_file) ]]; then
        if [[ -n ${ADMIN_PASSWORD:-} && $ADMIN_PASSWORD != "$(<"$(initial_password_file)")" ]]; then
            die "this install already has a different administrator password recorded. Resume with the original password; to change it, use passwd after installation."
        fi
        ADMIN_PASSWORD=
    fi
}

choose_admin_password() {
    local first confirm problem
    [[ -n ${ADMIN_PASSWORD:-} ]] && return 0
    if (( ${1:-0} )) && [[ -s $(initial_password_file) ]]; then
        return 0
    fi
    if ((AUTO)); then
        die "--auto needs an administrator password in OTTER_ADMIN_PASSWORD before installation can continue"
    fi
    while :; do
        ask_secret "Choose an administrator password: "
        first=$REPLY
        if [[ -z $first ]]; then
            warn "the administrator password cannot be empty"
            continue
        fi
        if ! problem=$(admin_password_problem "$first"); then
            warn "$problem"
            continue
        fi
        ask_secret "Confirm administrator password: "
        confirm=$REPLY
        if [[ $first != "$confirm" ]]; then
            warn "the passwords do not match; try again"
            continue
        fi
        ADMIN_PASSWORD=$first
        return 0
    done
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
        die "no administrator password is available; supply OTTER_ADMIN_PASSWORD or choose one at the console"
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

    # A client carries qemu-desktop (#111). The kvm group is what makes
    # /dev/kvm usable without sudo; systemd's sysusers creates it at boot, but
    # the target has not booted yet, so make it here if it is absent.
    if [[ ${ROLE:-} == client ]]; then
        arch-chroot "$TARGET" sh -c '
            getent group kvm >/dev/null || groupadd --system kvm
            usermod -aG kvm "$1"' sh "$user" ||
            die "cannot add $user to the kvm group: /dev/kvm would need sudo"
    fi

    if [[ -n $keyfile ]]; then
        uid=$(awk -F: -v u="$user" '$1 == u { print $3 }' "$TARGET/etc/passwd")
        gid=$(awk -F: -v u="$user" '$1 == u { print $4 }' "$TARGET/etc/passwd")
        install -d -o "$uid" -g "$gid" -m 0700 "$TARGET/home/$user/.ssh"
        install -o "$uid" -g "$gid" -m 0600 "$keyfile" "$TARGET/home/$user/.ssh/authorized_keys"
    fi
    local groups="wheel (sudo)"
    [[ ${ROLE:-} == client ]] && groups+=", kvm (/dev/kvm)"
    info "admin: $user uid $(awk -F: -v u="$user" '$1 == u { print $3 }' "$TARGET/etc/passwd"), $groups, root password locked"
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
