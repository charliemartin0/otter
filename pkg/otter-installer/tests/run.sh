#!/usr/bin/env bash
# pkg/otter-installer's tests: the decisions this installer can get wrong
# before it touches a disk, against no disk at all.
#
# The installer itself needs root and a disk, which makepkg must not have; what
# is testable without either is the part that is expensive to debug in a VM:
# the firmware-to-layout decision, the two loader entry formats, and the phase
# bookkeeping that decides whether a second run resumes or wipes. makepkg runs
# this through check() on every build, including scripts/build-repo.sh in CI.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
lib=$here/../lib
tmp=$(mktemp -d)
pass=0
fail=0

cleanup() { rm -rf -- "$tmp"; }
trap cleanup EXIT

# shellcheck source=/dev/null
. "$lib/common.sh"
# shellcheck source=/dev/null
. "$lib/state.sh"
# shellcheck source=/dev/null
. "$lib/target.sh"
# shellcheck source=/dev/null
. "$lib/firmware.sh"

# The installer reads its package lists from /usr/share/otter/installer on an
# ISO; the tests read the same files from the source tree.
SHARE=$here/../files

TARGET=$tmp/target
mkdir -p "$TARGET"

expect_eq() {
    local what=$1 want=$2 got=$3
    if [[ $want == "$got" ]]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        printf 'FAIL %s\n  want: %q\n  got:  %q\n' "$what" "$want" "$got"
    fi
}

expect_in() {
    local what=$1 want=$2 got=$3
    if [[ $got == *"$want"* ]]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        printf 'FAIL %s\n  want substring: %q\n  got: %q\n' "$what" "$want" "$got"
    fi
}

expect_rc() {
    local what=$1 want=$2 got=$3
    if [[ $want == "$got" ]]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        printf 'FAIL %s\n  want exit: %s\n  got exit:  %s\n' "$what" "$want" "$got"
    fi
}

# --- firmware --------------------------------------------------------------
expect_eq "firmware: EFI evidence is UEFI" uefi "$(firmware_mode_for yes)"
expect_eq "firmware: no EFI evidence is BIOS" bios "$(firmware_mode_for no)"

( firmware_mode_for maybe ) >/dev/null 2>&1
expect_rc "firmware: an unknown evidence value is refused" 1 $?

expect_in "firmware: the UEFI summary names systemd-boot" "systemd-boot" "$(firmware_summary uefi)"
expect_in "firmware: the BIOS summary names GRUB" "GRUB" "$(firmware_summary bios)"

# --- partitioning ----------------------------------------------------------
expect_eq "layout: UEFI is an ESP then an ext4 root" \
    "1G|ef00|OTTER ESP
0|8300|OTTER root" "$(partition_spec uefi)"
expect_eq "layout: BIOS is a BIOS boot partition then an ext4 root" \
    "1M|ef02|OTTER BIOS boot
0|8300|OTTER root" "$(partition_spec bios)"
expect_eq "layout: UEFI gets partition 2 as the root filesystem" 2 \
    "$(partition_spec uefi | wc -l)"
expect_eq "layout: BIOS gets no EFI system partition" "" "$(partition_spec bios | grep ef00 || true)"

partition_spec dos >/dev/null 2>&1
expect_rc "layout: an unknown firmware mode has no layout" 1 $?

# --- the client's firmware ------------------------------------------------
# #79: an installed client had no Wi-Fi, no GPU firmware and no Bluetooth,
# because linux-firmware is only an optional dependency of the kernel. Nothing
# in a VM notices - virtio needs no firmware - so the list itself is the thing
# that has to be asserted. Written out rather than counted: losing a line has to
# fail by name.
expect_eq "client firmware: the Wi-Fi, GPU and Bluetooth set" \
    "linux-firmware-amdgpu
linux-firmware-atheros
linux-firmware-broadcom
linux-firmware-intel
linux-firmware-mediatek
linux-firmware-nvidia
linux-firmware-other
linux-firmware-realtek
wireless-regdb
bluez
bluez-utils" "$(firmware_packages)"
expect_eq "client firmware: the linux-firmware meta is not pulled in" "" \
    "$(firmware_packages | grep -x linux-firmware || true)"
expect_eq "client firmware: the server's UEFI base list carries none of it" "" \
    "$(base_packages uefi | grep -E '^(linux-firmware|wireless-regdb|bluez)' || true)"
expect_eq "client firmware: the server's BIOS base list carries none of it" "" \
    "$(base_packages bios | grep -E '^(linux-firmware|wireless-regdb|bluez)' || true)"

# --- the two loader entries ------------------------------------------------
uefi_entry=$(boot_entry 7.3.7-2 1111-2222)
expect_in "systemd-boot: kernel on the ESP root" "linux   /vmlinuz-7.3.7-2" "$uefi_entry"
expect_in "systemd-boot: initramfs on the ESP root" "initrd  /initramfs-7.3.7-2.img" "$uefi_entry"
expect_in "systemd-boot: root by UUID" "root=UUID=1111-2222 rw" "$uefi_entry"
expect_in "systemd-boot: serial console for a headless machine" "console=ttyS0,115200n8" "$uefi_entry"

grub=$(grub_entry 7.3.7-2 1111-2222)
expect_in "GRUB: menu entry" 'menuentry "Otter"' "$grub"
expect_in "GRUB: kernel under /boot on the root filesystem" "linux /boot/vmlinuz-7.3.7-2" "$grub"
expect_in "GRUB: initramfs under /boot" "initrd /boot/initramfs-7.3.7-2.img" "$grub"
expect_in "GRUB: root by UUID" "root=UUID=1111-2222 rw" "$grub"

# --- generated credentials -------------------------------------------------
password=$(generate_password)
expect_eq "password: 20 characters" 20 "${#password}"
expect_eq "password: letters and digits only" "" "$(printf '%s' "$password" | tr -d 'A-Za-z0-9')"
[[ $password != "$(generate_password)" ]] && pass=$((pass + 1)) || {
    fail=$((fail + 1))
    printf 'FAIL password: two generations differ\n'
}

# --- default host names ----------------------------------------------------
expect_eq "hostname: a server is otter" otter "$(default_hostname_for server)"
expect_eq "hostname: a client is otter-client" otter-client "$(default_hostname_for client)"

# --- the state file --------------------------------------------------------
DISK=/dev/vda FW=uefi ROLE=server HOSTNAME=otter ADMIN_USER=otter
COMPLETED=() FAILED_PHASE='' INSTALL_STARTED=2026-12-07T00:00:00Z
state_save
expect_rc "state: written on the target" 0 $?
[[ -f $TARGET/$STATE_FILE_NAME ]] && pass=$((pass + 1)) || {
    fail=$((fail + 1))
    printf 'FAIL state: file is at %s\n' "$TARGET/$STATE_FILE_NAME"
}

expect_eq "state: no password is kept in the state file" "" \
    "$(grep -iE 'password|secret' "$TARGET/$STATE_FILE_NAME" || true)"
expect_in "state: records the firmware" "firmware=uefi" "$(cat "$TARGET/$STATE_FILE_NAME")"
expect_in "state: records the disk" "disk=/dev/vda" "$(cat "$TARGET/$STATE_FILE_NAME")"

# A fresh read, as a resume would do it.
DISK='' FW='' ROLE='' HOSTNAME='' ADMIN_USER='' COMPLETED=()
state_load
rc=$?
expect_rc "state: loads back" 0 $rc
expect_eq "state: the role comes back" server "$ROLE"
expect_eq "state: the host name comes back" otter "$HOSTNAME"
expect_eq "state: the firmware comes back" uefi "$FW"

# A truncated file is not a plan.
printf 'version=2\ndisk=/dev/vda\n' >"$TARGET/$STATE_FILE_NAME"
state_load
expect_rc "state: an incomplete file is refused" 1 $?
state_save

# --- phases ----------------------------------------------------------------
expect_eq "phases: six named steps" "partition base packages configure bootloader done" "${PHASES[*]}"
expect_eq "phases: partition is first" 1 "$(phase_index partition)"
expect_eq "phases: bootloader is fifth" 5 "$(phase_index bootloader)"

COMPLETED=() FAILED_PHASE='' DISK=/dev/vda FW=uefi ROLE=server HOSTNAME=otter ADMIN_USER=otter
expect_eq "phases: a fresh plan starts at partition" partition "$(phase_next)"

phase_mark_done partition
expect_eq "phases: after partition, base is next" base "$(phase_next)"

# Marking the same phase twice must not duplicate it or move the next one.
phase_mark_done partition
expect_eq "phases: a repeated phase is recorded once" "partition" "${COMPLETED[*]}"

phase_mark_done base
phase_mark_done packages
phase_mark_done configure
expect_eq "phases: bootloader is the last work phase" bootloader "$(phase_next)"
phase_mark_done bootloader
expect_eq "phases: nothing is left to run" "" "$(phase_next)"

expect_eq "phases: the completed list is on the disk" "completed=partition base packages configure bootloader" \
    "$(grep '^completed=' "$TARGET/$STATE_FILE_NAME")"
state_load
expect_eq "phases: a reload keeps the completed list" "partition base packages configure bootloader" \
    "${COMPLETED[*]}"

FAILED_PHASE=packages
state_save
state_load
expect_eq "phases: the failed phase is recorded" packages "$FAILED_PHASE"

# Finishing that phase on a resume clears it.
phase_mark_done packages
expect_eq "phases: a phase that then succeeds is no longer failed" "" "$FAILED_PHASE"
expect_eq "phases: the cleared failure is on the disk" "failed=" \
    "$(grep '^failed=' "$TARGET/$STATE_FILE_NAME")"

# --- atomic writes ---------------------------------------------------------
state_save
expect_eq "state: no temporary file is left behind" "" \
    "$(find "$TARGET" -maxdepth 1 -name '*.tmp*' -printf '%f\n')"

printf '\n%s: %d passed, %d failed\n' "$(basename "$0")" "$pass" "$fail"
(( fail == 0 ))
