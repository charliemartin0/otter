#!/usr/bin/env bash
# pkg/otter-installer's tests: the decisions this installer can get wrong
# before it touches a disk, against no disk at all.
#
# The installer itself needs root and a disk, which makepkg must not have; what
# is testable without either is the part that is expensive to debug in a VM:
# the firmware-to-layout decision, the two loader entry formats, the phase
# bookkeeping that decides whether a second run resumes or wipes, and - since
# #81 - which devices may be a target at all and what an alongside install
# would write to them. makepkg runs this through check() on every build,
# including scripts/build-repo.sh in CI.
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
. "$lib/crypt.sh"
# shellcheck source=/dev/null
. "$lib/firmware.sh"
# shellcheck source=/dev/null
. "$lib/desktop.sh"
# shellcheck source=/dev/null
. "$lib/describe.sh"

# The installer reads its package lists from /usr/share/otter/installer on an
# ISO; the tests read the same files from the source tree.
SHARE=$here/../files

TARGET=$tmp/target
mkdir -p "$TARGET"
# role.sh's role functions are testable in isolation: its top-level statements
# only name the tailscale socket paths, so a scratch RUN_DIR is enough.
RUN_DIR=$tmp
# shellcheck source=/dev/null
. "$lib/role.sh"
# shellcheck source=/dev/null
. "$lib/network.sh"
# shellcheck source=/dev/null
. "$lib/power.sh"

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

expect_not_in() {
    local what=$1 bad=$2 got=$3
    if [[ $got != *"$bad"* ]]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        printf 'FAIL %s\n  must not contain: %q\n  got: %q\n' "$what" "$bad" "$got"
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

# The loader is a fact a front end renders, so it is derived from the same
# firmware mode the bootloader phase forks on, never assumed by the screen.
expect_eq "firmware: a UEFI install writes systemd-boot" systemd-boot "$(boot_loader_for uefi)"
expect_eq "firmware: a legacy BIOS install writes GRUB" grub "$(boot_loader_for bios)"

( boot_loader_for maybe ) >/dev/null 2>&1
expect_rc "firmware: an unknown mode has no loader" 1 $?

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
expect_eq "client firmware: the Wi-Fi, GPU, Bluetooth and audio-DSP set" \
    "linux-firmware-amdgpu
linux-firmware-atheros
linux-firmware-broadcom
linux-firmware-intel
linux-firmware-mediatek
linux-firmware-nvidia
linux-firmware-other
linux-firmware-realtek
sof-firmware
wireless-regdb
bluez
bluez-utils" "$(firmware_packages)"
expect_eq "client firmware: the linux-firmware meta is not pulled in" "" \
    "$(firmware_packages | grep -x linux-firmware || true)"
expect_eq "client firmware: the server's UEFI base list carries none of it" "" \
    "$(base_packages uefi | grep -E '^(linux-firmware|wireless-regdb|bluez)' || true)"
expect_eq "client firmware: the server's BIOS base list carries none of it" "" \
    "$(base_packages bios | grep -E '^(linux-firmware|wireless-regdb|bluez)' || true)"

# --- the role package sets -------------------------------------------------
# #109: a fresh client had no gh, so the git flow the docs describe could not
# run on the machine we ship. The sets are asserted by name; losing a line has
# to fail by name.
#
# docker-buildx is an optdepend of `docker` and docker-compose is a separate
# package, so pacman installs the engine without either and `docker compose` is
# simply missing on the machine; the two lines are the only place that says
# otherwise, which is what this assertion is for.
expect_eq "role packages: the client's set" \
    "git
ripgrep
fd
otter-client
otter-apps
otter-bookmarks
otter-update
otter-wifi
github-cli
aws-cli-v2
otter-twg
qemu-desktop
edk2-ovmf
docker
docker-buildx
docker-compose" "$(client_role_packages)"
expect_eq "role packages: the server's set" \
    "git
ripgrep
fd
otter-holt
otter-raft
otter-secret
otter-first-boot
otter-apps
otter-bookmarks
otter-update
otter-panel
github-cli
aws-cli-v2
otter-twg
docker
docker-buildx
docker-compose" "$(server_role_packages)"

# --- the terminal and the shell -------------------------------------------
# The desktop's terminal is kitty and its shell is fish: the two names have to
# be in the package list, and konsole - which nothing requires - has to be gone
# from it, or the image installs two terminals and defaults to the old one.
desktop_list=$(desktop_packages)
expect_in "desktop packages: kitty is the terminal" "kitty" "$(printf '%s\n' "$desktop_list" | grep -x kitty)"
expect_in "desktop packages: fish is installed" "fish" "$(printf '%s\n' "$desktop_list" | grep -x fish)"
expect_in "desktop packages: the prompt is installed" "otter-oh-my-posh" \
    "$(printf '%s\n' "$desktop_list" | grep -x otter-oh-my-posh)"
expect_eq "desktop packages: konsole is not installed" "" \
    "$(printf '%s\n' "$desktop_list" | grep -x konsole || true)"
expect_eq "desktop packages: dolphin is still the file manager" "dolphin" \
    "$(printf '%s\n' "$desktop_list" | grep -x dolphin)"

# The account's shell is the one kitty will start. A client gets fish, a server
# keeps bash, and both are written where the assertion can see them.
expect_in "admin user: a client's login shell is fish" "login_shell=/usr/bin/fish" \
    "$(cat "$here/../lib/target.sh")"
expect_in "admin user: the shell is written to /etc/shells" 'grep -qx "$login_shell" /etc/shells' \
    "$(cat "$here/../lib/target.sh")"
expect_in "admin user: the shell comes from one variable" \
    'useradd -m -U -G wheel -s "$login_shell" "$user"' \
    "$(cat "$here/../lib/target.sh")"

# The configure phase refuses a machine whose terminal, shell or prompt did not
# land: these are the assertions, by name.
expect_in "client assert: kitty is executable" "test -x /usr/bin/kitty" "$(cat "$here/../lib/role.sh")"
expect_in "client assert: the login shell is fish" \
    "cut -d: -f7 | grep -qx /usr/bin/fish" "$(cat "$here/../lib/role.sh")"
expect_in "client assert: oh-my-posh is the pinned release" \
    "grep -qx 33.4.2" "$(cat "$here/../lib/role.sh")"
expect_in "client assert: kitty is the default terminal" \
    "grep -qx TerminalApplication=kitty /etc/xdg/kdeglobals" "$(cat "$here/../lib/role.sh")"

# --- the server's firmware (#74, #177) -------------------------------------
# #74: a server is headless, and the installer read that as "no firmware at all"
# - which also meant no Wi-Fi, so a cupboard machine with no ethernet socket
# could not join the network, pair, be reached or be installed. That half is the
# Wi-Fi families and the regulatory database, and it follows the radio.
#
# #177: the same role-shaped reasoning kept the GPU families off a server, and
# the server was the machine whose only display was an RTX 3090: without
# linux-firmware-nvidia nouveau cannot train its DisplayPort link and the
# installed machine boots to a black screen. A role is not a statement about
# hardware, so the GPU families are unconditional and the Wi-Fi half is not.
expect_eq "server firmware: the GPU families, whatever the role is called" \
    "linux-firmware-nvidia
linux-firmware-amdgpu" "$(server_firmware_packages)"
expect_eq "server firmware: the Wi-Fi half, chosen by the radio" \
    "linux-firmware-atheros
linux-firmware-broadcom
linux-firmware-intel
linux-firmware-mediatek
linux-firmware-realtek
wireless-regdb" "$(server_wifi_firmware_packages)"
expect_eq "server firmware: no Bluetooth or leftover package in either list" "" \
    "$(for list in server_firmware_packages server_wifi_firmware_packages; do "$list"; done | grep -E '^(bluez|linux-firmware-other)' || true)"
expect_eq "server firmware: the linux-firmware meta is not pulled in" "" \
    "$(for list in server_firmware_packages server_wifi_firmware_packages; do "$list"; done | grep -x linux-firmware || true)"
expect_eq "server firmware: the server's base list carries no firmware either" "" \
    "$(for fw in uefi bios; do base_packages "$fw"; done | grep -E '^(linux-firmware|wireless-regdb|bluez)' || true)"
# The live medium is the same failure one boot earlier: the console cannot be
# drawn on the card the machine has, so the window has no device to take.
live=$here/../../../profiles/otter/packages.x86_64
expect_eq "live ISO: linux-firmware-nvidia is on the medium" \
    "linux-firmware-nvidia" "$(grep -x linux-firmware-nvidia "$live" || true)"
expect_eq "live ISO: linux-firmware-amdgpu is on the medium" \
    "linux-firmware-amdgpu" "$(grep -x linux-firmware-amdgpu "$live" || true)"

# --- firmware follows the hardware, not the role ---------------------------
# #74 gave every server the Wi-Fi families, a machine with a cable included, and
# no test could catch it: the list is chosen by role before any hardware is
# looked at. The decision is has_wireless_hardware, checked against a fake sysfs
# so the suite does not depend on the machine running it.
sysfs=$tmp/sysfs
mkdir -p "$sysfs"/class/net/ens3 "$sysfs"/bus/pci/devices/0000:00:02.0 \
    "$sysfs"/bus/usb/devices
printf '0x020000\n' >"$sysfs/bus/pci/devices/0000:00:02.0/class"

OTTER_SYSFS=$sysfs has_wireless_hardware
expect_rc "firmware: a wired machine has no wireless hardware" 1 $?

# An Intel card whose firmware is missing is exactly the machine this list
# exists for, and it has no interface: iwlwifi registers one only after the blob
# loads. The bus is what has to be read.
mkdir -p "$sysfs/bus/pci/devices/0000:00:14.3"
printf '0x028000\n' >"$sysfs/bus/pci/devices/0000:00:14.3/class"
OTTER_SYSFS=$sysfs has_wireless_hardware
expect_rc "firmware: a wireless controller with no driver is still a radio" 0 $?
rm -rf "$sysfs/bus/pci/devices/0000:00:14.3"

# A bound radio, and a USB dongle (class e0 subclass 01), are the other two
# shapes a wireless device takes.
mkdir -p "$sysfs/class/net/wlan0/wireless" "$sysfs/bus/usb/devices/1-2"
OTTER_SYSFS=$sysfs has_wireless_hardware
expect_rc "firmware: a bound wireless interface is a radio" 0 $?
rm -rf "$sysfs/class/net/wlan0/wireless"
mkdir -p "$sysfs/class/net/wlan0/phy80211"
OTTER_SYSFS=$sysfs has_wireless_hardware
expect_rc "firmware: an 802.11 phy is a radio without a wireless directory" 0 $?
rm -rf "$sysfs/class/net/wlan0"
printf 'e0\n' >"$sysfs/bus/usb/devices/1-2/bDeviceClass"
printf '01\n' >"$sysfs/bus/usb/devices/1-2/bDeviceSubClass"
OTTER_SYSFS=$sysfs has_wireless_hardware
expect_rc "firmware: a USB wireless controller is a radio" 0 $?
printf 'e0\n' >"$sysfs/bus/usb/devices/1-2/bDeviceClass"
printf '02\n' >"$sysfs/bus/usb/devices/1-2/bDeviceSubClass"
OTTER_SYSFS=$sysfs has_wireless_hardware
expect_rc "firmware: a USB Bluetooth controller is not a Wi-Fi radio" 1 $?
rm -rf "$sysfs/bus/usb/devices/1-2"
OTTER_SYSFS=$sysfs has_wireless_hardware
expect_rc "firmware: the wired machine again, with every radio gone" 1 $?

# And the decision has to be the one the install makes: the server path asks
# the hardware, and its assertion says so in the direction that matters.
grep -q 'if has_wireless_hardware; then' "$here/../lib/firmware.sh"
expect_rc "firmware: a server with no radio skips the Wi-Fi half" 0 $?
# ...and the GPU families are outside that decision: #177 is the server whose
# only display was the card whose firmware the role had ruled out.
expect_in "firmware: the GPU families are installed before the radio decides" \
    "install_firmware server-firmware.packages" \
    "$(sed -n '/^install_server_firmware()/,/if has_wireless_hardware/p' "$here/../lib/firmware.sh")"
expect_in "firmware: the server's assertion checks the GPU families" \
    'for dir in nvidia amdgpu; do' \
    "$(sed -n '/^assert_server_firmware()/,/^}/p' "$here/../lib/firmware.sh")"
expect_in "firmware: and says why on the console" "no wireless hardware on this machine" \
    "$(grep -F 'no wireless hardware on this machine' "$here/../lib/firmware.sh")"
expect_in "firmware: a radio-less server must not carry the Wi-Fi families" \
    "firmware that follows the hardware, not the role" \
    "$(sed -n '/^assert_server_firmware()/,/^}/p' "$here/../lib/firmware.sh")"

# --- the live network gate --------------------------------------------------
# #135: the gate asked `otter-wifi status --quiet`, which needs a radio and
# rejected the flag, so every install took the "no link" path and a wired-only
# machine was asked for Wi-Fi it could not have. The gate is the condition the
# install needs: a default route and a resolver. This environment has no
# wireless interface at all (no otter-wifi, no nmcli), which is the point.
(
    ip() { printf 'default via 10.0.2.2 dev ens2 proto dhcp metric 100\n'; }
    getent() { return 0; }
    network_in_live_env
)
expect_rc "network gate: a wired link with DNS is enough, with no radio" 0 $?
(
    ip() { return 0; }
    getent() { return 0; }
    network_in_live_env
)
expect_rc "network gate: no default route refuses" 1 $?
(
    ip() { printf 'default via 10.0.2.2 dev ens2\n'; }
    getent() { return 1; }
    network_in_live_env
)
expect_rc "network gate: a link with no resolver refuses" 1 $?

# The same two answers with a radio present. A machine with a wireless card and
# no cable is the *normal* case for a desktop, so the gate must not depend on
# the interface type either way: with a route it is satisfied (the Wi-Fi
# association path is otter-wifi's own suite), and with no route it refuses so
# the installer offers the console flow.
radio_bin=$tmp/radio-bin
mkdir -p "$radio_bin"
cat >"$radio_bin/nmcli" <<'STUB'
#!/usr/bin/env bash
[[ $* == *DEVICE,TYPE* ]] && echo "wlan0:wifi"
exit 0
STUB
cat >"$radio_bin/otter-wifi" <<'STUB'
#!/usr/bin/env bash
[[ ${1:-} == status ]] && exit 1
exit 0
STUB
chmod +x "$radio_bin/nmcli" "$radio_bin/otter-wifi"
(
    PATH=$radio_bin:$PATH
    ip() { printf 'default via 10.0.2.2 dev wlan0 proto dhcp\n'; }
    getent() { return 0; }
    network_in_live_env
)
expect_rc "network gate: a radio with a link is also enough" 0 $?
(
    PATH=$radio_bin:$PATH
    ip() { return 0; }
    getent() { return 0; }
    network_in_live_env
)
expect_rc "network gate: a radio with no route still asks for Wi-Fi" 1 $?

# --- the two loader entries ------------------------------------------------
# The console line is role-aware (CHA-163): a laptop with a display must not be
# told to log on a serial port, or systemd starts serial-getty@ttyS0 against a
# device with no terminal and agetty restart-loops every boot.
ROLE=server
uefi_entry=$(boot_entry 7.3.7-2 1111-2222)
expect_in "systemd-boot: kernel on the ESP root" "linux   /vmlinuz-7.3.7-2" "$uefi_entry"
expect_in "systemd-boot: initramfs on the ESP root" "initrd  /initramfs-7.3.7-2.img" "$uefi_entry"
expect_in "systemd-boot: root by UUID" "root=UUID=1111-2222 rw" "$uefi_entry"
expect_in "systemd-boot: serial console for a headless server" "console=ttyS0,115200n8" "$uefi_entry"

grub=$(grub_entry 7.3.7-2 1111-2222)
expect_in "GRUB: menu entry" 'menuentry "Otter"' "$grub"
expect_in "GRUB: kernel under /boot on the root filesystem" "linux /boot/vmlinuz-7.3.7-2" "$grub"
expect_in "GRUB: initramfs under /boot" "initrd /boot/initramfs-7.3.7-2.img" "$grub"
expect_in "GRUB: root by UUID" "root=UUID=1111-2222 rw" "$grub"
expect_in "GRUB: the server keeps its serial console" "console=ttyS0,115200n8" "$grub"

ROLE=client
client_uefi=$(boot_entry 7.3.7-2 1111-2222)
expect_not_in "systemd-boot: a client has no serial console" "console=ttyS0" "$client_uefi"
expect_in "systemd-boot: a client still boots to its display" "console=tty0" "$client_uefi"
client_grub=$(grub_entry 7.3.7-2 1111-2222)
expect_not_in "GRUB: a client has no serial console" "console=ttyS0" "$client_grub"
expect_in "GRUB: a client still boots to its display" "console=tty0" "$client_grub"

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

# --- targets: a disk, a partition, or free space ---------------------------
#
# One lsblk line per device describes a machine; that is all the installer
# reads to decide what a device is, so it is all a test has to answer.
declare -A MACHINE=()
declare -A BYTES=()

LSBLK_OUT='' LSBLK_PKNAME=''; unset OTTER_ARCHISO_RUN

LIVE=
LIVE_PART=

WIPE_PARTITION=0
FW=uefi
ROOT_PART='' ESP_PART='' TARGET_MODE=disk

block_attrs() { printf '%s' "${MACHINE[$1]:-}"; }
device_bytes() { printf '%s' "${BYTES[$1]:-$((30 * 1024 * 1024 * 1024))}"; }
is_block_device() { [[ -n ${MACHINE[$1]:-} ]]; }

# live_medium_disk is the real one: it reads img_dev and lsblk, so the live
# ISO's own disk is found the way the installer finds it. LIVE stands in for
# that answer in the tests that only care whether the guard fires.
lsblk() {
    case " $* " in
        *" -P "*) printf '%s\n' "${LSBLK_OUT:-}" ;;
        *) printf '%s\n' "${LSBLK_PKNAME:-}" ;;
    esac
}

live_medium_disk() { printf '%s' "${LIVE:-}"; }
live_medium_part() { printf '%s' "${LIVE_PART:-}"; }
live_in_ram() { return "${LIVE_RAM:-1}"; }
live_medium_in_ram() { return "${LIVE_RAM:-1}"; }
lsblk() { printf '%s\n' "${LSBLK_OUT:-}"; }

sgdisk() { printf '%s\n' "${SG_TABLE:-}"; return "${SG_RC:-0}"; }
list_target_disks() { printf '/dev/vda|30G|QEMU HARDDISK|%s\n' "${DISK_FREE:-none}"; }
disk_is_busy() { return "${DISK_BUSY:-1}"; }

disk_line() { printf 'NAME="%s" TYPE="disk" SIZE="%s"' "$1" "$2"; }
part_line() {
    printf 'NAME="%s" TYPE="part" SIZE="%s" FSTYPE="%s" LABEL="%s" PARTTYPE="%s" MOUNTPOINT="%s" PKNAME="%s" PARTN="%s"' \
        "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8"
}
# lsblk prints PARTTYPE in lower case; sgdisk prints it in upper. Both are real
# input, and an upper-case-only fixture hid a bug that refused the live ESP.
ESP_TYPE=c12a7328-f81f-11d2-ba4b-00a0c93ec93b

MACHINE[/dev/vda]=$(disk_line vda 30G)
MACHINE[/dev/vda3]=$(part_line vda3 12G '' '' 0FC63DAF-8483-4772-8E79-3D69D8477DE4 '' vda 3)
BYTES[/dev/vda3]=$((12 * 1024 * 1024 * 1024))

target_problem /dev/vda3 >/dev/null 2>&1
expect_rc "target: an empty partition is a target" 0 $?

MACHINE[/dev/vda4]=$(part_line vda4 200G ext4 home 0FC63DAF-8483-4772-8E79-3D69D8477DE4 '' vda 4)
BYTES[/dev/vda4]=$((200 * 1024 * 1024 * 1024))
out=$(target_problem /dev/vda4)
expect_rc "target: a partition with somebody's filesystem on it is refused" 1 $?
expect_in "target: and it names the way through" "--wipe-partition" "$out"
WIPE_PARTITION=1
target_problem /dev/vda4 >/dev/null 2>&1
expect_rc "target: --wipe-partition is the explicit way through" 0 $?
WIPE_PARTITION=0

MACHINE[/dev/vda5]=$(part_line vda5 200G crypto_LUKS '' 0FC63DAF-8483-4772-8E79-3D69D8477DE4 '' vda 5)
out=$(WIPE_PARTITION=1 target_problem /dev/vda5 2>&1)
expect_rc "target: a LUKS container is refused even with --wipe-partition" 1 $?
expect_in "target: and says why" "LUKS" "$out"
WIPE_PARTITION=0

MACHINE[/dev/vda6]=$(part_line vda6 200G ext4 '' 0FC63DAF-8483-4772-8E79-3D69D8477DE4 /mnt vda 6)
BYTES[/dev/vda6]=$((200 * 1024 * 1024 * 1024))
expect_rc "target: a mounted partition is refused" 1 "$(target_problem /dev/vda6 >/dev/null 2>&1; echo $?)"

MACHINE[/dev/vda7]=$(part_line vda7 512M vfat ESP "$ESP_TYPE" '' vda 7)
expect_rc "target: an EFI system partition is not a root filesystem" 1     "$(target_problem /dev/vda7 >/dev/null 2>&1; echo $?)"

MACHINE[/dev/vda8]=$(part_line vda8 4G '' '' 0FC63DAF-8483-4772-8E79-3D69D8477DE4 '' vda 8)
BYTES[/dev/vda8]=$((4 * 1024 * 1024 * 1024))
out=$(target_problem /dev/vda8)
expect_rc "target: a partition below the floor is refused" 1 $?
expect_in "target: and names the floor" "8G" "$out"


LIVE=/dev/sda
LIVE_PART=/dev/sda
MACHINE[/dev/sda1]=$(part_line sda1 20G '' '' 0FC63DAF-8483-4772-8E79-3D69D8477DE4 '' sda 1)
BYTES[/dev/sda1]=$((20 * 1024 * 1024 * 1024))
expect_rc "target: the live medium's own partition is never a target" 1     "$(target_problem /dev/sda1 >/dev/null 2>&1; echo $?)"
LIVE=
LIVE_PART=


MACHINE[/dev/vdb]=$(disk_line vdb 30G)
target_problem /dev/vdb >/dev/null 2>&1
expect_rc "target: a whole disk this installer cannot see is refused" 1 $?
target_problem /dev/vda >/dev/null 2>&1
expect_rc "target: a whole disk in the list is still a target" 0 $?

DISK_BUSY=0
expect_rc "target: a disk with something mounted on it is refused" 1     "$(target_problem /dev/vdb >/dev/null 2>&1; echo $?)"
DISK_BUSY=1

MACHINE[/dev/vdc]=$'NAME="vdc" TYPE="disk"'
expect_rc "target: a device lsblk does not describe is refused" 1     "$(target_problem /dev/vdz >/dev/null 2>&1; echo $?)"

MACHINE[/dev/vdd]=$(part_line vdd 12G '' '' 0FC63DAF-8483-4772-8E79-3D69D8477DE4 '' vdd 1)
out=$(target_problem /dev/vdd1)
expect_rc "target: a device name that is not a block device is refused" 1 $?
expect_in "target: and says what it is not" "not a block device" "$out"

# --- the ESP ---------------------------------------------------------------

LSBLK_OUT=$(part_line vda1 512M vfat ESP "$ESP_TYPE" '' vda 1)$'\n'$(part_line vda3 12G '' '' 0FC63DAF-8483-4772-8E79-3D69D8477DE4 '' vda 3)
expect_eq "esp: only partitions typed as an ESP are offered" "/dev/vda1|512M|vfat|ESP|" "$(esp_candidates)"
is_esp_type c12a7328-f81f-11d2-ba4b-00a0c93ec93b
expect_rc "esp: the type matches in lower case (lsblk)" 0 $?
is_esp_type C12A7328-F81F-11D2-BA4B-00A0C93EC93B
expect_rc "esp: and in upper case (sgdisk)" 0 $?
is_esp_type 0fc63daf-8483-4772-8e79-3d69d8477de4
expect_rc "esp: a Linux filesystem type is not an ESP" 1 $?


LSBLK_OUT=$(part_line sda1 512M vfat ESP "$ESP_TYPE" '' sda 1)
LIVE=/dev/sda
LIVE_PART=/dev/sda
expect_eq "esp: a whole-disk medium's ESP is never offered" "" "$(esp_candidates)"
LIVE=
LIVE_PART=


LSBLK_OUT=$(part_line vda1 512M vfat ESP "$ESP_TYPE" '' vda 1)$'\n'$(part_line vdb1 512M vfat ESP "$ESP_TYPE" '' vdb 1)
expect_eq "esp: a disk can be named to narrow the list" "/dev/vda1|512M|vfat|ESP|" "$(esp_candidates /dev/vda)"

MACHINE[/dev/vda1]=$(part_line vda1 512M vfat ESP "$ESP_TYPE" '' vda 1)
esp_problem /dev/vda1 >/dev/null 2>&1
expect_rc "esp: a typed ESP on another disk is usable" 0 $?

MACHINE[/dev/vda9]=$(part_line vda9 512M vfat data 0FC63DAF-8483-4772-8E79-3D69D8477DE4 '' vda 9)
expect_rc "esp: vfat that is not an ESP is refused" 1 "$(esp_problem /dev/vda9 >/dev/null 2>&1; echo $?)"

ROOT_PART=/dev/vda1
expect_rc "esp: the root partition cannot also be the ESP" 1 "$(esp_problem /dev/vda1 >/dev/null 2>&1; echo $?)"
ROOT_PART=

ESP_PART=
MACHINE[/dev/vda1]=""
expect_rc "esp: an ESP on the live medium is refused" 1 "$(esp_problem /dev/vda1 >/dev/null 2>&1; echo $?)"

# --- free space ------------------------------------------------------------

proof_table() {
    printf 'Disk /dev/vda: 20971520 sectors, 10.0 GiB\n'
    printf 'Sector size (logical): 512 bytes\n'
    printf 'Total free space is %s sectors (20.0 GiB)\n' "${1:-41943040}"
    printf '\n'
    printf 'Number  Start (sector)    End (sector)  Size       Code  Name\n'
    printf '   1            2048         1050623   512.0 MiB   EF00  HOST ESP\n'
    printf '   2         1050624         9439231   4.0 GiB     8300  HOST ROOT\n'
}

SG_TABLE=$(proof_table)
expect_eq "free space: the table's free sectors" 41943040 "$(gpt_free_sectors /dev/vda)"
expect_eq "free space: in bytes" 21474836480 "$(disk_free_bytes /dev/vda)"
expect_eq "free space: and as a person reads it" "20G" "$(disk_free_size /dev/vda)"

SG_TABLE=$(printf 'Disk /dev/vda: 2097152 sectors, 1024.0 MiB\nSector size (logical): 512 bytes\n')
expect_rc "free space: a table with no free line reports none" 1 "$(disk_free_bytes /dev/vda >/dev/null; echo $?)"

SG_TABLE=$(proof_table)
free_space_problem /dev/vda 12G >/dev/null 2>&1
expect_rc "free space: a size that fits is accepted" 0 $?
free_space_problem /dev/vda 24G >/dev/null 2>&1
expect_rc "free space: a size the disk does not have is refused" 1 $?
free_space_problem /dev/vda 40G >/dev/null 2>&1
expect_rc "free space: more than the disk has is refused" 1 $?
free_space_problem /dev/vda 4G >/dev/null 2>&1
expect_rc "free space: below the install floor is refused" 1 $?
out=$(free_space_problem /dev/vda lots)
expect_rc "free space: something that is not a size is refused" 1 $?
expect_in "free space: and the message says what a size looks like" "40G" "$out"

SG_TABLE=
expect_rc "free space: a disk with no GPT table has no free space to offer" 1     "$(free_space_problem /dev/vda 12G >/dev/null 2>&1; echo $?)"

expect_eq "sizes: 40G is binary gigabytes" 42949672960 "$(size_to_bytes 40G)"
expect_eq "sizes: 512M" 536870912 "$(size_to_bytes 512M)"
expect_rc "sizes: 'lots' is not a size" 1 "$(size_to_bytes lots >/dev/null; echo $?)"
expect_eq "sizes: bytes as a person reads them" "5.5G" "$(human_size 5905580032)"
expect_eq "sizes: whole units carry no decimal" "40G" "$(human_size 42949672960)"

# --- the rehearsal that keeps a free-space install additive ----------------

before=$(proof_table)
after=$(printf 'Disk /dev/vda: 20971520 sectors, 10.0 GiB\nSector size (logical): 512 bytes\n\nNumber  Start (sector)    End (sector)  Size       Code  Name\n   1            2048         1050623   512.0 MiB   EF00  HOST ESP\n   2         1050624         9439231   4.0 GiB     8300  HOST ROOT\n   3         9439232        15730687   3.0 GiB     8300  OTTER root\n')
partition_table_is_additive "$before" "$after" 3
expect_rc "free space: one new partition is the only change" 0 $?

moved=$(printf 'Number  Start (sector)    End (sector)  Size       Code  Name\n   1            2048         1050623   512.0 MiB   EF00  HOST ESP\n   2         1050624         9439231   4.0 GiB     8300  HOST ROOT\n   3        15730688        22024191   3.0 GiB     8300  OTTER root\n')
partition_table_is_additive "$moved" "$after" 3
expect_rc "free space: a rehearsal that moves anything is refused" 1 $?

retitled=$(printf 'Number  Start (sector)    End (sector)  Size       Code  Name\n   1            2048         1050623   512.0 MiB   EF00  HOST ESP\n   2         1050624         9439231   4.0 GiB     8300  OTTER root\n   3         9439232        15730687   3.0 GiB     8300  OTTER root\n')
partition_table_is_additive "$before" "$retitled" 3
expect_rc "free space: a rehearsal that renames an existing partition is refused" 1 $?

two=$(printf 'Number  Start (sector)    End (sector)  Size       Code  Name\n   1            2048         1050623   512.0 MiB   EF00  HOST ESP\n   2         1050624         9439231   4.0 GiB     8300  HOST ROOT\n   3         9439232        15730687   2.9 GiB     8300  OTTER root\n   4        15730688        22024191   3.0 GiB     8300  OTTER root\n')
partition_table_is_additive "$before" "$two" 3
expect_rc "free space: two new partitions are refused" 1 $?

partition_table_is_additive "$before" "$after" 4
expect_rc "free space: a new partition in the wrong slot is refused" 1 $?

partition_table_is_additive "$before" "$before" 3
expect_rc "free space: no new partition at all is refused" 1 $?

# --- what an alongside install says it will write -------------------------

expect_eq "boot layout: a whole disk puts the kernel on the ESP root" "boot" "$(kern_subdir)"
expect_eq "boot layout: an alongside install keeps it in its own directory" \
    "boot/EFI/otter/1111-2222" "$(TARGET_MODE=partition ROOT_PARTUUID=1111-2222 kern_subdir)"
expect_eq "boot entry: the ESP root for a whole disk" "/" "$(kernel_entry_prefix)"
expect_eq "boot entry: our directory on a shared ESP" "/EFI/otter/1111-2222/" \
    "$(TARGET_MODE=space ROOT_PARTUUID=1111-2222 kernel_entry_prefix)"
expect_eq "boot entry: a whole disk keeps the plain name" "otter.conf" "$(entry_name)"
expect_eq "boot entry: two roots on one ESP do not share a file" "otter-1111-2222.conf" \
    "$(TARGET_MODE=partition ROOT_PARTUUID=1111-2222 entry_name)"

shared=$(TARGET_MODE=partition ROOT_PARTUUID=1111-2222 ROOT_PART=/dev/vda3 ESP_PART=/dev/vda1 \
    boot_entry 7.3.7-2 1111-2222 /EFI/otter/1111-2222/)
expect_in "boot entry: names the kernel in our directory" "linux   /EFI/otter/1111-2222/vmlinuz-7.3.7-2" "$shared"
expect_in "boot entry: and the initramfs beside it" "initrd  /EFI/otter/1111-2222/initramfs-7.3.7-2.img" "$shared"
expect_in "boot entry: root by UUID" "root=UUID=1111-2222 rw" "$shared"

TARGET_MODE=partition ROOT_PART=/dev/vda3 ESP_PART=/dev/vda1 FW=uefi
expect_in "plan: an alongside install names the ESP it adds to" "/dev/vda1" "$(plan_firmware_summary uefi)"
expect_in "plan: and never promises an ESP of its own" "/EFI/otter" "$(plan_firmware_summary uefi)"
TARGET_MODE=disk
expect_in "plan: a whole disk still names its own ESP" "1 GiB EFI system partition" "$(plan_firmware_summary uefi)"

MACHINE[/dev/vda3]=$(part_line vda3 12G '' '' 0FC63DAF-8483-4772-8E79-3D69D8477DE4 '' vda 3)
expect_eq "plan: a partition is described by its size and what is on it" "12G, no filesystem" \
    "$(describe_partition /dev/vda3)"
MACHINE[/dev/vda4]=$(part_line vda4 200G ext4 home 0FC63DAF-8483-4772-8E79-3D69D8477DE4 '' vda 4)
BYTES[/dev/vda4]=$((200 * 1024 * 1024 * 1024))
expect_eq "plan: and its label when it has one" "200G, ext4, label 'home'" "$(describe_partition /dev/vda4)"

# --- a reinstall on a disk that already holds Otter (#128, otter#90) --------
#
# The machine that matters: one disk with the ESP (p1), another system's LUKS
# root (p2), the FAT32 partition holding the live ISO (p3) and the Otter root
# being replaced (p4). The ISO is booted from p3, so the live medium is a
# partition of the disk the install will write - which the old whole-disk
# exclusion turned into "no target at all".
ESP_FOREIGN=0FC63DAF-8483-4772-8E79-3D69D8477DE4
ESP_TYPE_LOWER=c12a7328-f81f-11d2-ba4b-00a0c93ec93b

MACHINE[/dev/nvme0n1]=$(disk_line nvme0n1 953.9G)
MACHINE[/dev/nvme0n1p1]=$(part_line nvme0n1p1 2G vfat '' "$ESP_TYPE_LOWER" '' nvme0n1 1)
MACHINE[/dev/nvme0n1p2]=$(part_line nvme0n1p2 882G crypto_LUKS '' "$ESP_FOREIGN" '' nvme0n1 2)
MACHINE[/dev/nvme0n1p3]=$(part_line nvme0n1p3 2G vfat OTTERISO "$ESP_FOREIGN" '' nvme0n1 3)
MACHINE[/dev/nvme0n1p4]=$(part_line nvme0n1p4 60G ext4 otter-root "$ESP_FOREIGN" '' nvme0n1 4)
BYTES[/dev/nvme0n1p4]=$((60 * 1024 * 1024 * 1024))
LIVE=/dev/nvme0n1
LIVE_PART=/dev/nvme0n1p3
LSBLK_OUT=$(part_line nvme0n1p1 2G vfat '' "$ESP_TYPE_LOWER" '' nvme0n1 1)$'\n'\
$(part_line nvme0n1p2 882G crypto_LUKS '' "$ESP_FOREIGN" '' nvme0n1 2)$'\n'\
$(part_line nvme0n1p3 2G vfat OTTERISO "$ESP_FOREIGN" '' nvme0n1 3)$'\n'\
$(part_line nvme0n1p4 60G ext4 otter-root "$ESP_FOREIGN" '' nvme0n1 4)
list_target_disks() { printf '/dev/nvme0n1|953.9G|Micron 1024GB|none|medium=yes\n'; }

# The ESP on the same disk as the medium is the machine's own ESP: an install
# booted from p3 must offer p1, or an alongside install has no boot partition.
expect_eq "reinstall: the ESP beside the medium's partition is offered" \
    "/dev/nvme0n1p1|2G|vfat||" "$(esp_candidates)"

# The medium itself is refused; the partition beside it is a normal target.
out=$(target_problem /dev/nvme0n1p3)
expect_rc "reinstall: the live medium's own partition is refused" 1 $?
expect_in "reinstall: and says what it is" "live medium" "$out"

target_problem /dev/nvme0n1p4 >/dev/null 2>&1
expect_rc "reinstall: the existing Otter root is a target with no --wipe-partition" 0 $?
expect_eq "reinstall: described by its label, which is the evidence it is ours" \
    "60G, ext4, label 'otter-root'" "$(describe_partition /dev/nvme0n1p4)"

# The whole disk is the reinstall, and it is refused while the session still
# reads its packages from that disk: that is the brick, not a warning.
out=$(target_problem /dev/nvme0n1 2>&1)
expect_rc "reinstall: erasing the disk the ISO is on is refused while the ISO is not in RAM" 1 $?
expect_in "reinstall: and names the way through" "copytoram=y" "$out"
LIVE_RAM=0
out=$(target_problem /dev/nvme0n1 2>&1)
expect_rc "reinstall: with the ISO in RAM the whole disk is a target" 0 $?
LIVE_RAM=

# What the plan screen prints before it writes: every partition, named.
inv=$(disk_erase_inventory /dev/nvme0n1)
expect_in "reinstall: the inventory names the ESP" "/dev/nvme0n1p1|2G|vfat|EFI system partition" "$inv"
expect_in "reinstall: the other system's encryption" "/dev/nvme0n1p2|882G|crypto_LUKS|an encrypted filesystem" "$inv"
expect_in "reinstall: the ISO it booted from" "the installer ISO this session booted from" "$inv"
expect_in "reinstall: and the root being replaced" "/dev/nvme0n1p4|60G|ext4|an Otter root (unencrypted)" "$inv"

# A partition that is not on this disk is not in its inventory.
MACHINE[/dev/sdb1]=$(part_line sdb1 20G ext4 data "$ESP_FOREIGN" '' sdb 1)
LSBLK_OUT="$LSBLK_OUT"$'\n'$(part_line sdb1 20G ext4 data "$ESP_FOREIGN" '' sdb 1)
expect_not_in "reinstall: another disk's partitions are not part of the erasure" "/dev/sdb1" "$(disk_erase_inventory /dev/nvme0n1)"

LIVE=
LIVE_PART=

# --- a shared ESP's own loader and menu ------------------------------------

esp=$(mktemp -d "$tmp/esp.XXXXXX")
esp_has_own_loader "$esp"
expect_rc "shared ESP: an ESP with only our files on it has no loader of its own" 1 $?
mkdir -p "$esp/loader/entries"
printf 'title Otter\n' >"$esp/loader/entries/otter.conf"
esp_has_own_loader "$esp"
expect_rc "shared ESP: our own entry is not another system's loader" 1 $?
printf 'title Arch\n' >"$esp/loader/entries/arch.conf"
esp_has_own_loader "$esp"
expect_rc "shared ESP: another system's entry means its menu is not ours to change" 0 $?
rm -rf "$esp/loader/entries" "$esp/loader/loader.conf"
mkdir -p "$esp/EFI/systemd"
: >"$esp/EFI/systemd/systemd-bootx64.efi"
esp_has_own_loader "$esp"
expect_rc "shared ESP: another system's systemd-boot is not ours to reconfigure" 0 $?
printf 'default arch.conf\n' >"$esp/loader/loader.conf"
esp_has_own_loader "$esp"
expect_rc "shared ESP: an existing loader.conf is left alone" 0 $?

# --- resume finds partitions, and refuses to guess ------------------------

LSBLK_OUT=$(part_line vda2 20G ext4 otter-root 0FC63DAF-8483-4772-8E79-3D69D8477DE4 '' vda 2)$'\n'$(part_line vdb2 20G ext4 otter-root 0FC63DAF-8483-4772-8E79-3D69D8477DE4 '' vdb 2)
expect_eq "resume: every otter root on the machine is a candidate" \
    "/dev/vda2
/dev/vdb2" "$(resume_candidates)"

LSBLK_OUT=$(part_line vda2 20G ext4 otter-root 0FC63DAF-8483-4772-8E79-3D69D8477DE4 '' vda 2)
expect_eq "resume: one otter root among other partitions" "/dev/vda2" "$(resume_candidates)"

# --- the state file, version 3 --------------------------------------------

TARGET_MODE=partition ROOT_PART=/dev/vda3 ESP_PART=/dev/vda1 DISK=/dev/vda
FW=uefi ROLE=client HOSTNAME=desk ADMIN_USER=desk COMPLETED=(partition) FAILED_PHASE=''
INSTALL_STARTED=2026-12-08T00:00:00Z
state_save
expect_in "state: records the partition, not only the disk" "target=/dev/vda3" "$(cat "$TARGET/$STATE_FILE_NAME")"
expect_in "state: records how the target was chosen" "target_mode=partition" "$(cat "$TARGET/$STATE_FILE_NAME")"
expect_in "state: records the shared ESP" "esp=/dev/vda1" "$(cat "$TARGET/$STATE_FILE_NAME")"
expect_in "state: and the disk that partition is on" "disk=/dev/vda" "$(cat "$TARGET/$STATE_FILE_NAME")"

ROOT_PART='' ESP_PART='' TARGET_MODE='' DISK='' FW='' ROLE='' HOSTNAME='' ADMIN_USER='' COMPLETED=()
state_load
expect_rc "state: an alongside install loads back" 0 $?
expect_eq "state: the target comes back" /dev/vda3 "$ROOT_PART"
expect_eq "state: the target mode comes back" partition "$TARGET_MODE"
expect_eq "state: the ESP comes back" /dev/vda1 "$ESP_PART"

# A version 2 file (written before alongside installs existed) is a disk.
printf 'version=2\ndisk=/dev/vdb\nfirmware=uefi\nrole=server\nhostname=otter\nadmin_user=otter\ncompleted=\nfailed=\nstarted=\nupdated=\n' \
    >"$TARGET/$STATE_FILE_NAME"
ROOT_PART='' ESP_PART='' TARGET_MODE='' DISK='' FW='' ROLE='' HOSTNAME='' COMPLETED=()
state_load
expect_rc "state: a version 2 file still loads" 0 $?
expect_eq "state: and is read as a whole-disk install" disk "$TARGET_MODE"
expect_eq "state: whose target is that disk's root partition" /dev/vdb2 "$ROOT_PART"

# A whole-disk v3 file names the partition it installed into.
root_part_copy=$ROOT_PART
DISK=/dev/vdb ROOT_PART='' ESP_PART='' TARGET_MODE=disk
FW=uefi ROLE=server HOSTNAME=otter ADMIN_USER=otter COMPLETED=()
state_save
expect_in "state: a whole-disk install records its root partition" "target=/dev/vdb2" "$(cat "$TARGET/$STATE_FILE_NAME")"
ROOT_PART=$root_part_copy

# --- a reinstall offers the recorded answers, it does not take them ---------
#
# The failure this prevents: he changes the keyboard layout, the machine keeps
# yesterday's answer, and the encrypted root comes up with a passphrase typed on
# the wrong layout. The record is a default to offer, never an answer to take.
ROLE=client HOSTNAME=desk ADMIN_USER=desk TARGET_MODE=partition ROOT_PART=/dev/vda3 DISK=/dev/vda AUTO=0
out=$(printf 'n\n' | confirm_recorded_plan 2>&1)
expect_rc "reinstall: answering 'no' means the questions are asked again" 1 $?
expect_in "reinstall: the record is shown before the question" "role: client" "$out"
expect_in "reinstall: with the target it recorded" "/dev/vda3" "$out"
expect_in "reinstall: and says the record is discarded" "the record above is discarded" "$out"

out=$(printf '\n' | confirm_recorded_plan 2>&1)
expect_rc "reinstall: Enter takes the recorded answers" 0 $?
expect_in "reinstall: the question offers the record as its default" "[Y/n]" "$out"

out=$(AUTO=1 confirm_recorded_plan 2>&1 </dev/null)
expect_rc "reinstall: --auto has nobody to ask and keeps the record" 0 $?
expect_not_in "reinstall: --auto asks nothing" "Install again" "$out"

DISK=/dev/vda ROLE=server HOSTNAME=otter ADMIN_USER=server-admin TARGET_MODE=disk
out=$(describe_recorded_plan)
expect_in "reinstall: a whole-disk install says so" "the whole disk" "$out"
TARGET_MODE=partition ROOT_PART=/dev/vda5
expect_in "reinstall: a partition install names the partition" "/dev/vda5" "$(describe_recorded_plan)"
AUTO=0

# --- the keyboard has to be in the initramfs as well (boot-blocking) -------
#
# The installer writes one layout to the console and the desktop, and the
# mkinitcpio hooks have to carry it into the initramfs: that is where the
# encrypted root's passphrase is typed.
pkgdir=$here/..
grep -qF 'block keyboard keymap filesystems)' "$pkgdir/files/mkinitcpio.conf"
expect_rc "keymap: the initramfs hooks carry keyboard and keymap" 0 $?
grep -qF 'KEYMAP=%s' "$pkgdir/lib/target.sh" && grep -qF '"$KEYBOARD_LAYOUT"' "$pkgdir/lib/target.sh"
expect_rc "keymap: vconsole.conf is written from the one layout variable" 0 $?
grep -q 'LayoutList=%s' "$pkgdir/lib/desktop.sh"
expect_rc "keymap: the desktop layout is written from the same variable" 0 $?
grep -q '^KEYBOARD_LAYOUT=\$' "$pkgdir/lib/common.sh"
expect_rc "keymap: the variable is defined once" 0 $?
grep -q 'assert_initramfs_keymap' "$pkgdir/otter-installer"
expect_rc "keymap: the bootloader phase asserts the initramfs carries it" 0 $?
grep -qF 'LayoutList=$KEYBOARD_LAYOUT' "$pkgdir/lib/desktop.sh" &&
    grep -qF 'XkbLayout" "$KEYBOARD_LAYOUT"' "$pkgdir/lib/desktop.sh"
expect_rc "keymap: the desktop's own assertion follows the answered layout" 0 $?
grep -qF '00-keyboard.conf' "$pkgdir/lib/desktop.sh"
expect_rc "keymap: the X11 greeter's layout is written too (it does not read kxkbrc)" 0 $?

# --- the question, and the layouts this image carries ----------------------
#
# The layout is the one thing whose wrong default cannot be seen until a
# passphrase will not type or a login will not go in (CHA-240). What is testable
# without a live ISO: the default comes from the live session, an image that has
# no such layout is refused with a sentence naming the list, and
# OTTER_KEYBOARD_LAYOUT is the caller's answer.
vc=$tmp/vconsole.conf
printf 'KEYMAP=uk\n' >"$vc"
OTTER_VCONSOLE_CONF=$vc
expect_eq "keymap: the default is the live session's own layout" uk "$(live_keymap)"
OTTER_VCONSOLE_CONF=$tmp/none
expect_eq "keymap: a live session with no vconsole.conf is us" us "$(live_keymap)"
OTTER_VCONSOLE_CONF=
# Sourced fresh, because the env var is read where the value is defined.
expect_eq "keymap: OTTER_KEYBOARD_LAYOUT is the caller's answer" de \
    "$(OTTER_KEYBOARD_LAYOUT=de ${BASH:-bash} -c ". $lib/common.sh; printf %s \"\$KEYBOARD_LAYOUT\"")"

# A stubbed localectl, so the answer does not depend on this host's kbd package.
keys=$tmp/keys
mkdir -p "$keys"
printf 'us\nuk\nde\n' >"$keys/keymaps.txt"
cat >"$keys/localectl" <<'STUB'
#!/usr/bin/env bash
[[ ${1:-} == list-keymaps ]] && { cat "${KEYMAP_LIST:?}"; exit 0; }
exit 1
STUB
chmod +x "$keys/localectl"
PATH=$keys:$PATH
export KEYMAP_LIST=$keys/keymaps.txt
expect_eq "keymap: a layout the image carries is accepted" 0 \
    "$(keymap_exists us >/dev/null 2>&1; echo $?)"
keymap_exists qwerty-nonsense >/dev/null 2>&1
expect_rc "keymap: one it does not carry is refused" 1 $?
out=$( ( validate_keymap qwerty-nonsense ) 2>&1 )
expect_rc "keymap: the refusal exits 1" 1 $?
expect_in "keymap: and names the command that lists them" "localectl list-keymaps" "$out"
expect_in "keymap: and quotes the layout that was typed" "qwerty-nonsense" "$out"
out=$( ( validate_keymap ) 2>&1 )
expect_in "keymap: an empty layout is refused" "cannot be empty" "$out"

km=$tmp/keymap-bin
mkdir -p "$km"
cat >"$km/lsinitcpio" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "${KEYMAP_LISTING:-}"
STUB
chmod +x "$km/lsinitcpio"
img=$tmp/initramfs.img
printf 'not a real initramfs\n' >"$img"
PATH=$km:$PATH
export KEYMAP_LISTING='usr/share/kbd/keymaps/i386/qwerty/us.map.gz'
initramfs_has_keymap "$img"
expect_rc "keymap: a listing with the keymaps passes" 0 $?
# mkinitcpio 42 compiles the map instead of copying it, so the same initramfs
# lists /keymap.bin. Both shapes are a keymap, and an ISO whose target installs
# 42 fails the install at the bootloader phase if only the first is known.
export KEYMAP_LISTING='/keymap.bin'
initramfs_has_keymap "$img"
expect_rc "keymap: mkinitcpio 42's compiled /keymap.bin passes" 0 $?
export KEYMAP_LISTING='/keymap.utf8'
initramfs_has_keymap "$img"
expect_rc "keymap: mkinitcpio 42's UTF-8 /keymap.utf8 passes" 0 $?
export KEYMAP_LISTING='usr/lib/modules/7.3.7-2-cachyos/vmlinuz'
( initramfs_has_keymap "$img" ) >/dev/null 2>&1
expect_rc "keymap: a listing without them fails" 1 $?
initramfs_has_keymap "$tmp/nonexistent.img"
expect_rc "keymap: an initramfs that is not there is not a pass" 1 $?
PATH=${PATH#"$km:"}
unset KEYMAP_LISTING

# --- the package ships what the installer sources ---------------------------
#
# The installer sources lib/*.sh by name at startup. A file that is in the tree
# but not in the package is every install from that ISO dead on the first line,
# before a disk is touched, which is what power.sh was on 2026-12-09.
pkgdir=$here/..
grep -qF '"$startdir"/lib/*.sh' "$pkgdir/PKGBUILD" &&
    grep -qF 'usr/lib/otter-installer/${helper##*/}' "$pkgdir/PKGBUILD" &&
    grep -qF 'usr/lib/otter-installer/*.sh' "$pkgdir/PKGBUILD"
expect_rc "package: every lib/*.sh is installed and syntax-checked, by glob not by list" 0 $?
missing=
for sourced in $(sed -n 's/^\. "\$libdir\/\([^"]*\)"$/\1/p' "$pkgdir/otter-installer"); do
    [[ -f $pkgdir/lib/$sourced ]] || missing="$missing $sourced"
done
[[ -z $missing ]]
expect_rc "package: every lib the installer sources is in lib/${missing:+ (missing:$missing)}" 0 $?

# --- the network the install needs (lib/network.sh) -------------------------
#
# everything that does not need a console: a machine with a link is asked
# nothing, the scripted path never prompts, a refusal names the remedy, and the
# Wi-Fi profile that goes onto the disk cannot be readable by anyone but root or
# pin the live environment's accounts.
# shellcheck source=/dev/null
. "$lib/network.sh"

net=$tmp/net
net_bin=$tmp/netbin
# The settle wait is real seconds on a live console; the tests do not wait.
OTTER_NETWORK_WAIT=0
export OTTER_NETWORK_WAIT
mkdir -p "$net" "$net_bin"
cat >"$net_bin/otter-wifi" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$NET/argv.log"
case $1 in
    status) [[ -e $NET/link ]] && exit 0; exit 1 ;;
    profile) [[ -e $NET/profile ]] && cat "$NET/profile" ;;
    connect) [[ -e $NET/connect_fails ]] && exit 1; exit 0 ;;
esac
exit 0
STUB
chmod +x "$net_bin/otter-wifi"
# #135: the live-network gate is a route plus a resolver, so it is these two
# commands that decide it now - not `otter-wifi`, whose status needs a radio.
cat >"$net_bin/ip" <<'STUB'
#!/usr/bin/env bash
[[ -e $NET/link ]] && echo "default via 10.0.2.2 dev ens2 proto dhcp metric 100"
exit 0
STUB
chmod +x "$net_bin/ip"
cat >"$net_bin/getent" <<'STUB'
#!/usr/bin/env bash
[[ -e $NET/link ]] || exit 1
echo "1.2.3.4  STREAM archlinux.org"
STUB
chmod +x "$net_bin/getent"
PATH=$net_bin:$PATH
NET=$net
export PATH NET
RUN_DIR=$tmp/run
mkdir -p "$RUN_DIR"

# The link probe is a default route, not a Wi-Fi question: otter-wifi reports
# Wi-Fi only, and asking it made every wired machine read as offline (#126).
cat >"$net_bin/ip" <<'STUB'
#!/usr/bin/env bash
[[ -e $NET/link ]] || exit 0
case "$*" in
    *"route show default"*) echo "default via 10.0.2.2 dev enp0s1 proto dhcp metric 100" ;;
esac
STUB
chmod +x "$net_bin/ip"
touch "$net/link"
( network_in_live_env )
expect_rc "network: a default route is a link" 0 $?
rm -f "$net/link"
( network_in_live_env )
expect_rc "network: no route is no link" 1 $?

AUTO=0
touch "$net/link"
out=$(ensure_network 2>&1)
expect_eq "network: a machine with a link is asked nothing" "" "$out"
expect_eq "network: and exits 0" 0 $?

rm -f "$net/link"
AUTO=1
WIFI_SSID=''
( ensure_network ) >"$tmp/out" 2>&1
expect_rc "network: unattended with no link and no --wifi stops" 1 $?
expect_in "network: and names the remedy" "sudo otter-wifi connect" "$(cat "$tmp/out")"
expect_not_in "network: and does not call the console flow" "connect" "$(cat "$net/argv.log" 2>/dev/null || true)"

: >"$net/argv.log"
WIFI_SSID=home OTTER_WIFI_PASSPHRASE='unit-test-passphrase'
( ensure_network ) >"$tmp/out" 2>&1
expect_rc "network: unattended with --wifi joins" 0 $?
expect_in "network: the passphrase goes through a file, not argv" \
    "--passphrase-file $RUN_DIR/wifi.passphrase" "$(cat "$net/argv.log")"
expect_not_in "network: the passphrase is not in argv" "unit-test-passphrase" "$(cat "$net/argv.log")"
if [[ -e $RUN_DIR/wifi.passphrase ]]; then
    fail=$((fail + 1)); printf 'FAIL network: the passphrase file was left behind\n'
else
    pass=$((pass + 1))
fi
OTTER_WIFI_PASSPHRASE=''

# The profile is carried onto the disk, 0600, without the live environment's
# permissions= line.
mkdir -p "$net"
cat >"$net/home.nmconnection" <<'KEYFILE'
[connection]
id=home
type=wifi
permissions=user:root:;
[wifi]
ssid=home
[wifi-security]
key-mgmt=wpa-psk
psk=unit-test-passphrase
KEYFILE
chmod 0600 "$net/home.nmconnection"
touch "$net/profile_ok"
printf '%s' "$net/home.nmconnection" >"$net/profile"
carry_wifi_into_target
expect_eq "network: the profile is on the target" 0 $?
carried=$TARGET/etc/NetworkManager/system-connections/home.nmconnection
expect_eq "network: with mode 0600" 600 "$(stat -c %a "$carried" 2>/dev/null)"
expect_eq "network: and no permissions= line" "" "$(grep '^permissions=' "$carried" 2>/dev/null || true)"
expect_rc "network: the carried profile passes the assertion" 0 "$(assert_wifi_install; echo $?)"

chmod 0644 "$carried"
( assert_wifi_install ) >"$tmp/out" 2>&1
expect_rc "network: a world-readable profile fails the install" 1 $?
expect_in "network: and says why" "carries a passphrase" "$(cat "$tmp/out")"

# --- the installed machine's network stack, one for both roles (#74) -------
#
# The server kept systemd-networkd and one wired DHCP file, which is the whole
# reason it had no Wi-Fi: no cable, no network, no install. Both roles now run
# the stack the live environment already proved on hardware.
pkg=$here/..
expect_eq "server network: NetworkManager and the Wi-Fi command" \
    "networkmanager otter-wifi" "$(server_network_packages | tr '\n' ' ' | sed 's/ $//')"

grep -q 'install_server_network' "$pkg/otter-installer"
expect_rc "server network: the installer runs it for a server" 0 $?
grep -q 'install_server_firmware' "$pkg/otter-installer"
expect_rc "server firmware: the installer installs it for a server" 0 $?
grep -q 'configure_network_manager' "$pkg/otter-installer"
expect_rc "network: the configure phase sets up NetworkManager for every role" 0 $?
grep -q '20-wired' "$pkg/lib/target.sh"
expect_rc "network: no .network file is written into the target any more" 1 $?
grep -q 'server_assert_no_firmware' "$pkg/otter-installer" "$pkg/lib/firmware.sh"
expect_rc "server firmware: the old no-firmware assertion is gone" 1 $?
grep -q 'otter-wifi' "$pkg/lib/role.sh"
expect_rc "network: both roles get the Wi-Fi command" 0 $?

chmod 0600 "$carried"
printf 'permissions=user:root:;\n' >>"$carried"
( assert_wifi_install ) >"$tmp/out" 2>&1
expect_rc "network: a profile pinning live permissions fails the install" 1 $?
expect_in "network: and names the reason" "pins permissions=" "$(cat "$tmp/out")"
rm -rf "$TARGET/etc/NetworkManager"

# --- one power daemon, or a report of which one won (#124) ------------------
#
# The rule this file proves is the distro's oldest one: one owner per piece of
# state. A target that already runs tlp or auto-cpufreq must not also get
# power-profiles-daemon, and the installer must say which daemon won instead of
# leaving a machine with two.

expect_eq "power: the stack is the driver, its importer and the policy command" \
    "power-profiles-daemon python-gobject otter-power" "$(power_packages | tr '\n' ' ' | sed 's/ $//')"

polit=$tmp/power-target
rm -rf "$polit"
mkdir -p "$polit"/usr/bin "$polit"/usr/lib/systemd/system "$polit"/etc/systemd/system
expect_eq "power: an empty target has no owner yet" "" "$(power_conflict "$polit")"

: >"$polit/usr/bin/tlp"
chmod 0755 "$polit/usr/bin/tlp"
expect_eq "power: a tlp binary is detected" "tlp" "$(power_conflict "$polit")"
rm -f "$polit/usr/bin/tlp"
: >"$polit/usr/lib/systemd/system/auto-cpufreq.service"
expect_eq "power: an auto-cpufreq unit is detected" "auto-cpufreq" "$(power_conflict "$polit")"
rm -f "$polit/usr/lib/systemd/system/auto-cpufreq.service"
: >"$polit/etc/systemd/system/tuned.service"
expect_eq "power: a tuned unit dropped in /etc is detected" "tuned" "$(power_conflict "$polit")"

# The record survives the install, so a later status can name the winner even
# when its binary is not on that PATH.
TARGET=$polit power_record tlp
expect_eq "power: the winner is recorded on the target" "tlp" \
    "$(cat "$polit/var/lib/otter/power-driver")"
TARGET=$polit power_record none
expect_eq "power: installing this stack clears the record" "none" \
    "$(cat "$polit/var/lib/otter/power-driver")"

# Skipping is allowed; a second owner is not. Both directions are asserted,
# because skipping our side while something already installed ours is the exact
# bug the check exists to prevent.
( TARGET=$polit assert_power_stack ) >"$tmp/out" 2>&1
expect_rc "power: a foreign daemon on the target is reported, not fatal" 0 $?
expect_in "power: and the report names it" "tuned owns power profiles" "$(cat "$tmp/out")"
: >"$polit/usr/bin/otter-power"
chmod 0755 "$polit/usr/bin/otter-power"
( TARGET=$polit assert_power_stack ) >"$tmp/out" 2>&1
expect_rc "power: two owners is a failed install" 1 $?
expect_in "power: and says why" "two owners" "$(cat "$tmp/out")"
rm -f "$polit/usr/bin/otter-power"

# A clean target with the stack installed has to pass, and the enablement links
# are the part that decides whether a server starts the driver at all.
rm -rf "$polit"
mkdir -p "$polit"/usr/bin "$polit"/usr/lib/udev/rules.d \
    "$polit"/usr/lib/systemd/system/power-profiles-daemon.service.d \
    "$polit"/usr/lib/systemd/system/multi-user.target.wants \
    "$polit"/usr/lib/systemd/system/power-profiles-daemon.service.wants
for f in usr/bin/otter-power usr/bin/powerprofilesctl usr/lib/udev/rules.d/60-otter-power.rules \
         usr/lib/systemd/system/otter-power.service \
         usr/lib/systemd/system/power-profiles-daemon.service.d/50-otter.conf; do
    : >"$polit/$f"
done
ln -s ../power-profiles-daemon.service \
    "$polit/usr/lib/systemd/system/multi-user.target.wants/power-profiles-daemon.service"
ln -s ../otter-power.service \
    "$polit/usr/lib/systemd/system/power-profiles-daemon.service.wants/otter-power.service"
( TARGET=$polit assert_power_stack ) >"$tmp/out" 2>&1
expect_rc "power: a complete target passes the assertion" 0 $?
rm "$polit/usr/lib/systemd/system/multi-user.target.wants/power-profiles-daemon.service"
( TARGET=$polit assert_power_stack ) >"$tmp/out" 2>&1
expect_rc "power: a server that would never start the driver fails the install" 1 $?
expect_in "power: and names graphical.target as the reason" "never reaches graphical.target" "$(cat "$tmp/out")"

# The stack is installed from one place, not bolted onto the role lists: a
# second list is how a client and a server end up with different drivers.
grep -q 'install_power_stack' "$pkg/otter-installer"
expect_rc "power: the packages phase installs the stack" 0 $?
grep -q 'assert_power_stack' "$pkg/otter-installer"
expect_rc "power: the configure phase asserts it" 0 $?
grep -q 'power-profiles-daemon' "$pkg/lib/role.sh"
expect_rc "power: the role package lists do not carry the driver" 1 $?


# --- an encrypted root -----------------------------------------------------
# lib/crypt.sh: what the boot entry says, what the initramfs carries, and the
# two facts that stop a half-created container being taken for a machine.
expect_eq "encrypt: a client's fourth question offers yes" y "$(encryption_default_for_role client)"
expect_eq "encrypt: a server's offers no" n "$(encryption_default_for_role server)"
expect_eq "encrypt: an unknown role falls back to no" n "$(encryption_default_for_role other)"
expect_eq "encrypt: the initramfs types before it decrypts" \
    "base udev autodetect keyboard keymap modconf block encrypt filesystems" "$(crypt_hooks)"
expect_in "encrypt: encrypt runs after block and before filesystems" \
    "block encrypt filesystems" "HOOKS=($(crypt_hooks))"

ENCRYPT=1 ROOT_PARTUUID=aaaa-bbbb
entry=$(boot_entry 7.3.7-2 '')
expect_in "encrypt: the loader entry names the container by PARTUUID" \
    "cryptdevice=PARTUUID=aaaa-bbbb:otter" "$entry"
expect_in "encrypt: and mounts the opened mapper as /" "root=/dev/mapper/otter rw" "$entry"
expect_in "encrypt: the serial console is still there" "console=ttyS0,115200n8" "$entry"
expect_not_in "encrypt: no plain root=UUID survives" "root=UUID=" "$entry"
grub=$(grub_entry 7.3.7-2 '')
expect_in "encrypt: GRUB gets the same cryptdevice" "cryptdevice=PARTUUID=aaaa-bbbb:otter" "$grub"

mkdir -p "$TARGET/etc"
install_mkinitcpio_conf
expect_in "encrypt: the initramfs configuration carries the encrypt hook" \
    "HOOKS=(base udev autodetect keyboard keymap modconf block encrypt filesystems)" \
    "$(cat "$TARGET/etc/mkinitcpio.conf")"
ENCRYPT=0 ROOT_PARTUUID=
install_mkinitcpio_conf
expect_eq "encrypt: an unencrypted install keeps the shipped hooks" \
    "HOOKS=(base udev autodetect modconf block keyboard keymap filesystems)" \
    "$(grep '^HOOKS=' "$TARGET/etc/mkinitcpio.conf")"

# The state file says whether the root is encrypted; it never says with what.
DISK=/dev/vda FW=uefi ROLE=server HOSTNAME=otter ADMIN_USER=otter
ENCRYPT=1 ROOT_PARTUUID=aaaa-bbbb COMPLETED=() FAILED_PHASE='' INSTALL_STARTED=
state_save
expect_in "state: records that the root is encrypted" "encrypted=yes" \
    "$(cat "$TARGET/$STATE_FILE_NAME")"
expect_in "state: records the root partition's PARTUUID" "root_partuuid=aaaa-bbbb" \
    "$(cat "$TARGET/$STATE_FILE_NAME")"
expect_eq "state: never the passphrase" "" \
    "$(grep -i 'passphrase' "$TARGET/$STATE_FILE_NAME" || true)"
ENCRYPT=0 ROOT_PARTUUID=
state_load
expect_eq "state: an encrypted plan loads back as encrypted" 1 "$ENCRYPT"
expect_eq "state: and keeps its PARTUUID" aaaa-bbbb "$ROOT_PARTUUID"

# A LUKS container is ours only by its label: the type alone is somebody
# else's encrypted data.
MACHINE[/dev/vda6]=$(part_line vda6 100G crypto_LUKS otter-root 0FC63DAF-8483-4772-8E79-3D69D8477DE4 '' vda 6)
BYTES[/dev/vda6]=$((100 * 1024 * 1024 * 1024))
is_otter_luks /dev/vda6
expect_rc "encrypt: a container labelled otter-root is this installer's" 0 $?
is_otter_luks /dev/vda5
expect_rc "encrypt: a container with another label is not" 1 $?
WIPE_PARTITION=0
target_problem /dev/vda6 >/dev/null 2>&1
expect_rc "target: this installer's encrypted root is a target, not a stranger" 0 $?
out=$(WIPE_PARTITION=1 target_problem /dev/vda5 2>&1)
expect_rc "target: another system's LUKS container is still refused" 1 $?
expect_in "target: and says why" "never destroys one" "$out"

# The three cases of the partition phase, with the disk stubbed out.
umount() { return 0; }
mount() { return 0; }
mkfs.ext4() { printf 'mkfs\n' >>"$tmp/luks.log"; }
luks_ask_passphrase() { return 0; }
luks_read_new_passphrase() { return 0; }
luks_open() { CRYPT_OPEN=1; return 0; }
luks_close() { CRYPT_OPEN=0; return 0; }
luks_forget_passphrase() { LUKS_PASSPHRASE_FILE=; return 0; }
luks_format() { printf 'format\n' >>"$tmp/luks.log"; }
read_root_partuuid() { ROOT_PARTUUID=aaaa-bbbb; }
FW=uefi TARGET=$tmp/target

is_otter_luks() { return 0; }
has_root_filesystem() { return 1; }
: >"$tmp/luks.log"
FORCE=0
( prepare_encrypted_root /dev/vda6 ) >"$tmp/out" 2>&1
expect_rc "encrypt: an empty Otter container finishes instead of starting over" 0 $?
expect_eq "encrypt: the filesystem is created in the existing container" "mkfs" \
    "$(cat "$tmp/luks.log")"
expect_in "encrypt: and the console says what it found" "no root filesystem inside" "$(cat "$tmp/out")"
expect_not_in "encrypt: nothing is formatted again" "format" "$(cat "$tmp/luks.log")"

has_root_filesystem() { return 0; }
: >"$tmp/luks.log"
( prepare_encrypted_root /dev/vda6 ) >"$tmp/out" 2>&1
expect_rc "encrypt: a container that already holds a root is refused" 1 $?
expect_in "encrypt: and names --force" "--force" "$(cat "$tmp/out")"
expect_eq "encrypt: and touches nothing" "" "$(cat "$tmp/luks.log")"

FORCE=1
: >"$tmp/luks.log"
( prepare_encrypted_root /dev/vda6 ) >/dev/null 2>&1
expect_eq "encrypt: --force creates the container and the filesystem again" \
    "format
mkfs" "$(cat "$tmp/luks.log")"
FORCE=0

unset -f umount mount mkfs.ext4 luks_ask_passphrase luks_read_new_passphrase \
    luks_open luks_close luks_forget_passphrase luks_format read_root_partuuid \
    is_otter_luks has_root_filesystem

# `unset -f` on a stub removes crypt.sh's own function with it, and the tests
# below ask target_problem for a refusal, which reads is_otter_luks. Put the
# real definitions back, keeping the state the encryption tests left behind.
crypt_state=$(declare -p CRYPT_NAME CRYPT_LABEL ENCRYPT CRYPT_OPEN ROOT_PARTUUID \
    LUKS_PASSPHRASE_FILE MIN_PASSPHRASE_LENGTH)
. "$lib/crypt.sh"
eval "$crypt_state"
unset crypt_state


# --- taking over a disk, keeping its ESP ------------------------------------
# The migration shape: p1 survives, everything else becomes one root plus an ISO
# partition at the end. The rehearsal is what makes it safe to write.
SG_TABLE=$(cat <<'TABLE'
Disk /dev/vda: 83886080 sectors, 40.0 GiB
Sector size (logical/physical): 512/512 bytes
Disk identifier (GUID): 11111111-2222-3333-4444-555555555555
First usable sector is 2048, last usable sector is 83886046
Partitions will be aligned on 2048-sector boundaries

Number  Start (sector)    End (sector)  Size       Code  Name
   1            2048         1050623   512.0 MiB   EF00  ESP
   2         1050624        22020095   10.0 GiB    8300  omarchy
   3        22020096        26214399   2.0 GiB     8300  OTTERISO
   4        26214400        83884031   27.5 GiB    8300  OTTER root
TABLE
)
read -r k_root_start k_root_end k_iso_start k_iso_end <<<"$(keep_esp_layout /dev/vda)"
expect_eq "keep-esp: the layout keeps partition 1 untouched" 1 \
    "$(awk -v s="$k_root_start" 'BEGIN { print (s > 1050623) ? 1 : 0 }')"
expect_eq "keep-esp: the ISO partition ends at the disk's last usable sector" 83886046 "$k_iso_end"
expect_eq "keep-esp: the root ends before the ISO partition starts" 1 \
    "$(awk -v r="$k_root_end" -v i="$k_iso_start" 'BEGIN { print (r < i) ? 1 : 0 }')"
expect_eq "keep-esp: the ISO partition is at least the size asked for" 1 \
    "$(awk -v i="$k_iso_start" -v e="$k_iso_end" 'BEGIN { print ((e - i + 1) * 512 >= 2 * 1024 * 1024 * 1024) ? 1 : 0 }')"

SG_TABLE=$(cat <<'TABLE'
Disk /dev/vda: 41945088 sectors, 20.0 GiB
Sector size (logical/physical): 512/512 bytes
First usable sector is 2048, last usable sector is 41945054

Number  Start (sector)    End (sector)  Size       Code  Name
   1            2048        41943040   20.0 GiB    EF00  ESP
TABLE
)
keep_esp_layout /dev/vda >/dev/null 2>&1
expect_rc "keep-esp: a disk with nothing after the ESP is refused" 1 $?

BEFORE=$(cat <<'TABLE'
   1            2048         1050623   512.0 MiB   EF00  ESP
   2         1050624        22020095   10.0 GiB    8300  omarchy
   4        26214400        83884031   27.5 GiB    8300  OTTER root
TABLE
)
AFTER=$(cat <<'TABLE'
   1            2048         1050623   512.0 MiB   EF00  ESP
   2         1050624        79689727   37.0 GiB    8300  OTTER root
   3        79689728        83886046   2.0 GiB     8300  OTTERISO
TABLE
)
partition_table_keeping_esp "$BEFORE" "$AFTER"
expect_rc "keep-esp: the rehearsal keeps p1 and replaces the rest" 0 $?
MOVED=$(sed 's/^   1            2048         1050623/   1            4096         1050623/' <<<"$AFTER")
partition_table_keeping_esp "$BEFORE" "$MOVED" >/dev/null 2>&1
expect_rc "keep-esp: a rehearsal that moves partition 1 is refused" 1 $?
STILL=$(printf '%s\n' "$AFTER" '   4        83884032        83886046   1.0 MiB     8300  leftover')
partition_table_keeping_esp "$BEFORE" "$STILL" >/dev/null 2>&1
expect_rc "keep-esp: a rehearsal that leaves an old partition is refused" 1 $?

# The ESP cleanup removes the loaders this installer knows and nothing else.
esp_tree=$tmp/esp
mkdir -p "$esp_tree"/{EFI/limine,EFI/Linux,EFI/otter,EFI/Microsoft,EFI/vendor,EFI/otter-prep,loader/entries}
printf 'x\n' >"$esp_tree/limine.conf"
printf 'x\n' >"$esp_tree/limine.conf.before-installer"
printf 'x\n' >"$esp_tree/vmlinuz-stray"
printf 'x\n' >"$esp_tree/initramfs-stray.img"
printf 'x\n' >"$esp_tree/EFI/otter-prep/vmlinuz-linux"
printf 'x\n' >"$esp_tree/EFI/Microsoft/BOOTMGR.EFI"
printf 'x\n' >"$esp_tree/EFI/vendor/tool.efi"
printf 'x\n' >"$esp_tree/loader/entries/old.conf"
ESP_PART=/dev/vda1
( clean_esp_for_takeover "$esp_tree" ) >/dev/null 2>&1
expect_eq "keep-esp: Limine, UKIs, the old Otter dir and menus are gone" "" \
    "$(find "$esp_tree" -mindepth 1 -maxdepth 2 \( -name limine -o -name Linux -o -name otter -o -name 'otter-prep' -o -name loader -o -name 'limine.conf*' -o -name 'vmlinuz-*' -o -name 'initramfs-*' \) 2>/dev/null)"
# A takeover deletes every partition but the ESP, so a loader in /EFI/<vendor>
# belongs to an operating system that no longer exists: the firmware or
# systemd-boot would still offer it, and a menu option that leads nowhere is the
# bug this shape removes.
# bootctl makes an empty /EFI/Linux itself; only files in it are UKIs.
mkdir -p "$esp_tree/EFI/Linux"
expect_eq "keep-esp: an empty EFI/Linux is bootctl's, not a leftover UKI" "" \
    "$(find "$esp_tree/EFI/Linux" -name '*.efi' -print 2>/dev/null)"
expect_eq "keep-esp: another system's loader goes with its operating system" "" \
    "$(cat "$esp_tree/EFI/Microsoft/BOOTMGR.EFI" 2>/dev/null)"
expect_eq "keep-esp: an unknown vendor tool goes too" "" \
    "$(cat "$esp_tree/EFI/vendor/tool.efi" 2>/dev/null)"
printf 'x\n' >"$esp_tree/not-a-loader.txt"
expect_eq "keep-esp: a file outside /EFI is still left alone" "x" \
    "$(cat "$esp_tree/not-a-loader.txt" 2>/dev/null)"

# A reinstall replaces the entry it wrote last time rather than adding to it.
entries=$tmp/entries
mkdir -p "$entries/loader/entries"
printf 'x\n' >"$entries/loader/entries/otter-1111-2222.conf"
printf 'x\n' >"$entries/loader/entries/otter-3333-4444.conf"
printf 'x\n' >"$entries/loader/entries/otter.conf"
printf 'x\n' >"$entries/loader/entries/windows.conf"
prune_otter_entries "$entries" otter.conf >/dev/null 2>&1
expect_eq "boot entries: the previous Otter entries are dropped, the new one and other systems' stay" \
    "otter.conf windows.conf" \
    "$(ls "$entries/loader/entries" | sort | tr '\n' ' ' | sed 's/ $//')"

# The live medium's own disk is found through img_dev even when the ISO is a
# loop-mounted file on one of its partitions (otter#90).
archiso=$tmp/archiso
mkdir -p "$archiso"
printf '/dev/vda3' >"$archiso/img_dev"
out=$( ( unset -f live_medium_disk live_medium_part live_medium_in_ram
         . "$lib/target.sh"
         lsblk() { case " $* " in *" -P "*) return 0 ;; *) printf 'vda\n' ;; esac; }
         OTTER_ARCHISO_RUN=$archiso live_medium_disk ) )
expect_eq "live medium: an ISO on a partition is found by img_dev" "/dev/vda" "$out"
: >"$archiso/copytoram"
out=$(OTTER_ARCHISO_RUN=$archiso LSBLK_PKNAME=vda live_medium_disk)
expect_eq "live medium: a copytoram boot occupies no disk" "" "$out"
rm -f "$archiso/copytoram" "$archiso/img_dev"

# --- the installer entry says where the image keeps its root (boot-blocking)
#
# archisobasedir names the image's own directory. This profile's ISO keeps the
# kernel, the initramfs and the squashfs under otter/, upstream archiso under
# arch/, and an entry naming the wrong one mounts the ISO and then finds no root
# filesystem in it: a rescue shell instead of an installer.
out=$(iso_basedir /run/archiso/bootmnt /run/archiso/bootmnt/otter/boot/x86_64/vmlinuz-linux-cachyos)
expect_eq "iso entry: the basedir is the image's own directory" "otter" "$out"
out=$(iso_basedir /run/archiso/bootmnt /run/archiso/bootmnt/boot/x86_64/vmlinuz-linux)
expect_eq "iso entry: an upstream image's basedir" "boot" "$out"
out=$(iso_basedir /run/archiso/bootmnt /run/archiso/bootmnt/vmlinuz-linux)
expect_eq "iso entry: a kernel on the medium's root falls back to arch" "arch" "$out"
out=$(iso_basedir /run/archiso/bootmnt /elsewhere/otter/boot/x86_64/vmlinuz-linux)
expect_eq "iso entry: a path outside the medium falls back to arch" "arch" "$out"

# The state file records the takeover shape for a resume.
DISK=/dev/vda FW=uefi ROLE=server HOSTNAME=otter ADMIN_USER=otter
ENCRYPT=1 KEEP_ESP=1 ROOT_PARTUUID=aaaa-bbbb COMPLETED=() FAILED_PHASE='' INSTALL_STARTED=
state_save
expect_in "state: records the takeover shape" "keep_esp=yes" "$(cat "$TARGET/$STATE_FILE_NAME")"
ENCRYPT=0 KEEP_ESP=0 ROOT_PARTUUID=
state_load
expect_eq "state: a takeover plan loads back as one" 1 "$KEEP_ESP"
KEEP_ESP=0

# A record that describes a different layout of the disk is not this run's plan.
# `--keep-esp` keeps partition 1 and deletes every other partition, including the
# one an alongside install went into, so a run that asks for the takeover must not
# die on "--keep-esp was planned without" - and --force is not the answer, because
# --auto's --force keeps the record's own target_mode and keep_esp and would
# install beside the disk instead of taking it over (otter#185).
TARGET_MODE=partition ROOT_PART=/dev/vda3 KEEP_ESP=0 KEEP_ESP_ARG=0
recorded_plan_superseded
expect_rc "record: an alongside record is kept by a run that asks for nothing" 1 $?
KEEP_ESP_ARG=1
recorded_plan_superseded
expect_rc "record: a --keep-esp run over an alongside record supersedes it" 0 $?
TARGET_MODE=disk ROOT_PART=/dev/vda2
recorded_plan_superseded
expect_rc "record: a whole-disk record is the same layout, so --keep-esp resumes it" 1 $?
TARGET_MODE=space
recorded_plan_superseded
expect_rc "record: a free-space record is superseded too" 0 $?

# Forgetting the record puts this run's own answers back and takes the file off
# the disk, so the next probe does not find it and no phase is skipped.
DISK=/dev/vda TARGET_MODE=partition ROOT_PART=/dev/vda3 FW=uefi ROLE=server HOSTNAME=otter
ADMIN_USER=otter COMPLETED=(partition base) FAILED_PHASE=configure INSTALL_STARTED=2026-12-10T00:00:00Z
KEEP_ESP=0 KEEP_ESP_ARG=1 ROLE_ARG=client HOSTNAME_ARG=otter-client ADMIN_USER_ARG=otter
state_save
expect_eq "record: the file is on the target before state_forget" "yes" \
    "$([[ -f $TARGET/$STATE_FILE_NAME ]] && printf yes || printf no)"
state_forget
expect_eq "record: state_forget removes the file" "no" \
    "$([[ -f $TARGET/$STATE_FILE_NAME ]] && printf yes || printf no)"
expect_eq "record: the run is a whole-disk install again" "disk" "$TARGET_MODE"
expect_eq "record: no partition target is carried over" "" "$ROOT_PART"
expect_eq "record: the disk is chosen again from the command line" "" "$DISK"
expect_eq "record: the firmware is this console's, not the record's" "" "$FW"
expect_eq "record: the run's role stands instead of the record's" "client" "$ROLE"
expect_eq "record: and its host name" "otter-client" "$HOSTNAME"
expect_eq "record: --keep-esp is what the run asked for, not what the record said" "1" "$KEEP_ESP"
expect_eq "record: no phase is marked done, so the install runs from the start" "" "${COMPLETED[*]:-}"
expect_eq "record: and no failure is carried over" "" "$FAILED_PHASE"


# --- the preflight: every refusal before the first write --------------------
#
# The failure these prevent: the disk is erased, and only then does the run
# refuse an answer it was given. Each test reads the check itself, so deleting
# the check makes its test fail rather than pass silently (CHA-235, CHA-237).

# The admin name. Empty is a refusal, never a reach for the default: `useradd`
# rejects the empty name, and the run that reached it had already erased a disk.
out=$(admin_name_problem '' 2>&1);
expect_rc "preflight: an empty admin name is refused" 1 $?
expect_in "preflight: and says the name is empty" "empty" "$out"
admin_name_problem otter-designer >/dev/null 2>&1
expect_rc "preflight: a usable admin name passes" 0 $?
out=$(admin_name_problem 'Not A Name' 2>&1)
expect_rc "preflight: a name useradd would refuse is refused" 1 $?
expect_in "preflight: and names the shape it needs" "lower case" "$out"
for reserved in root otter-agent; do
    ( admin_name_problem "$reserved" ) >/dev/null 2>&1
    expect_rc "preflight: the reserved name '$reserved' is refused" 1 $?
done

# The password. chpasswd reads one `user:password` line per account, so a line
# break is a second account, and a short one is refused at the console instead
# of by chpasswd with the root filesystem already written.
admin_password_problem '' >/dev/null 2>&1
expect_rc "preflight: no password means the generated one" 0 $?
admin_password_problem 'ottertest123' >/dev/null 2>&1
expect_rc "preflight: a supplied password passes" 0 $?
out=$(admin_password_problem 'short' 2>&1)
expect_rc "preflight: a password below the floor is refused" 1 $?
expect_in "preflight: and says how long" "at least 8" "$out"
out=$(admin_password_problem $'long\nenough' 2>&1)
expect_rc "preflight: a password with a line break is refused" 1 $?
expect_in "preflight: and says why" "second account" "$out"

# The answers as a whole, called before the disk question and again in the
# resume path.
out=$( ( ADMIN_USER= ADMIN_PASSWORD=; validate_admin_answer ) 2>&1 )
expect_rc "preflight: the empty admin answer stops the run" 1 $?
expect_in "preflight: with nothing changed on any disk" "Nothing was changed" "$out"
( ADMIN_USER=otter-designer ADMIN_PASSWORD=ottertest123; validate_admin_answer ) >/dev/null 2>&1
expect_rc "preflight: usable answers pass" 0 $?

# The whole-disk layout: the partitions are data, so the disk only has to be
# big enough for them. A 4G disk used to be erased and then refused by sgdisk.
( device_bytes() { printf '%s' $((20 * 1024 * 1024 * 1024)); }; disk_layout_problem /dev/vda uefi ) >/dev/null 2>&1
expect_rc "preflight: a 20G disk takes the UEFI layout" 0 $?
( device_bytes() { printf '%s' $((20 * 1024 * 1024 * 1024)); }; disk_layout_problem /dev/vda bios ) >/dev/null 2>&1
expect_rc "preflight: and the BIOS layout" 0 $?
out=$( ( device_bytes() { printf '%s' $((4 * 1024 * 1024 * 1024)); }; disk_layout_problem /dev/vda uefi ) 2>&1 )
expect_rc "preflight: a disk below the layout is refused" 1 $?
expect_in "preflight: and says what it needs" "below the" "$out"
out=$( ( device_bytes() { printf ''; }; disk_layout_problem /dev/vda uefi ) 2>&1 )
expect_rc "preflight: a disk whose size cannot be read is refused" 1 $?
expect_in "preflight: and says so" "cannot read the size" "$out"

# The boot requirements assert_boot enforces at the end, read here before the
# erasure: the firmware the console booted, and an ESP this install can mount.
( firmware_booted_uefi() { return 0; }; TARGET_MODE=disk KEEP_ESP=0; bootloader_problem uefi ) >/dev/null 2>&1
expect_rc "preflight: a UEFI install on a UEFI console passes" 0 $?
out=$( ( firmware_booted_uefi() { return 1; }; TARGET_MODE=disk KEEP_ESP=0; bootloader_problem uefi ) 2>&1 )
expect_rc "preflight: a UEFI install on a BIOS console is refused" 1 $?
expect_in "preflight: and names the firmware" "did not boot through UEFI" "$out"
( firmware_booted_uefi() { return 1; }; TARGET_MODE=disk KEEP_ESP=0; bootloader_problem bios ) >/dev/null 2>&1
expect_rc "preflight: a BIOS install on a BIOS console passes" 0 $?
out=$( ( firmware_booted_uefi() { return 0; }; TARGET_MODE=disk KEEP_ESP=0; bootloader_problem bios ) 2>&1 )
expect_rc "preflight: a BIOS install on a UEFI console is refused" 1 $?
expect_in "preflight: and says the loader would not start" "does not start" "$out"

out=$( ( is_block_device() { return 0; }; mount() { return 1; }; RUN_DIR=$tmp; esp_mount_problem /dev/vda1 ) 2>&1 )
expect_rc "preflight: an ESP that cannot be mounted as FAT is refused" 1 $?
expect_in "preflight: and says the boot files would have nowhere to go" "nowhere to go" "$out"
( is_block_device() { return 0; }; mount() { return 0; }; umount() { return 0; }; RUN_DIR=$tmp; esp_mount_problem /dev/vda1 ) >/dev/null 2>&1
expect_rc "preflight: a readable ESP passes" 0 $?

# The bootloader check has to ask about the ESP, not only the firmware.
out=$( ( TARGET_MODE=partition ESP_PART=/dev/vda1
         :
         firmware_booted_uefi() { return 0; }
         esp_problem() { return 0; }
         esp_room_problem() { return 0; }
         esp_mount_problem() { printf 'the ESP is not readable as FAT'; return 1; }
         bootloader_problem uefi ) 2>&1 )
expect_rc "preflight: bootloader_problem carries the ESP's refusal" 1 $?
expect_in "preflight: with the ESP's own sentence" "not readable as FAT" "$out"

# validate_install_plan is the one gate the partition phase reads. Each answer
# it refuses stops before target_problem, the layout, the ESP or the partition.
( TARGET_MODE=disk DISK=/dev/vda FW=uefi ENCRYPT=0 KEEP_ESP=0 ADMIN_USER= ADMIN_PASSWORD=
  target_problem() { return 0; }; disk_layout_problem() { return 0; }; bootloader_problem() { return 0; }
  validate_install_plan ) >/dev/null 2>&1
expect_rc "preflight: validate_install_plan refuses the empty admin answer" 1 $?
( TARGET_MODE=disk DISK=/dev/vda FW=uefi ENCRYPT=0 KEEP_ESP=0 ADMIN_USER=otter-designer ADMIN_PASSWORD=short
  target_problem() { return 0; }; disk_layout_problem() { return 0; }; bootloader_problem() { return 0; }
  validate_install_plan ) >/dev/null 2>&1
expect_rc "preflight: validate_install_plan refuses the short password" 1 $?
out=$( ( TARGET_MODE=disk DISK=/dev/vda FW=uefi ENCRYPT=0 KEEP_ESP=0 ADMIN_USER=otter-designer ADMIN_PASSWORD=ottertest123
         target_problem() { printf 'it has partitions mounted'; return 1; }
         disk_layout_problem() { return 0; }; bootloader_problem() { return 0; }
         validate_install_plan ) 2>&1 )
expect_rc "preflight: a target that cannot be written stops the run" 1 $?
expect_in "preflight: with target_problem's sentence" "partitions mounted" "$out"
out=$( ( TARGET_MODE=space DISK=/dev/vda FREE_SIZE=4G FW=uefi ENCRYPT=0 ADMIN_USER=otter-designer ADMIN_PASSWORD=ottertest123
         free_space_problem() { printf 'the disk has no free space to install into'; return 1; }
         bootloader_problem() { return 0; }
         validate_install_plan ) 2>&1 )
expect_rc "preflight: a free-space install is checked before the table changes" 1 $?
expect_in "preflight: with free_space_problem's sentence" "no free space" "$out"
( TARGET_MODE=disk DISK=/dev/vda FW=uefi ENCRYPT=0 KEEP_ESP=0 ADMIN_USER=otter-designer ADMIN_PASSWORD=ottertest123
  target_problem() { return 0; }; disk_layout_problem() { return 0; }; bootloader_problem() { return 0; }
  validate_install_plan ) >/dev/null 2>&1
expect_rc "preflight: a plan with nothing wrong passes" 0 $?

# And the phase reads it before it writes, not after.
order=$(awk '/^phase_partition\(\)/,/^}/ {
    if ($0 ~ /validate_install_plan/) print "check"
    if ($0 ~ /WROTE_DISK=1/) print "write"
    if ($0 ~ /prepare_target/) print "partition"
}' "$here/../otter-installer")
expect_eq "preflight: the partition phase validates before the first write" "check
write
partition" "$order"

order=$(awk '/^main\(\)/,/^}/ {
    if ($0 ~ /validate_admin_answer/) print "check"
    if ($0 ~ /choose_target/) print "question"
}' "$here/../otter-installer" | uniq)
expect_eq "preflight: the admin answer is checked before the disk question" "check
question" "$order"

# --- a resume only continues the install on the target it was given ---------
#
# The search is over partitions, and a device name does not survive a reboot:
# the scope is the device this run named, and a root found anywhere else is a
# refusal instead of a continued install on the wrong disk (CHA-236).

( TARGET_ARG=/dev/vda
  device_attrs() { return 1; }
  lsblk() { case "${*: -1}" in /dev/vda*) printf 'vda\n' ;; *) printf 'vdb\n' ;; esac; }
  target_scope_problem /dev/vda2 ) >/dev/null 2>&1
expect_rc "resume: a root on the named disk is in scope" 0 $?
out=$( ( TARGET_ARG=/dev/vda
         device_attrs() { return 1; }
         lsblk() { printf 'vdb\n'; }
         target_scope_problem /dev/vdb2 ) 2>&1 )
expect_rc "resume: a root on another disk is out of scope" 1 $?
expect_in "resume: and says where it is" "not on the target" "$out"
( TARGET_ARG=/dev/vda3
  device_attrs() { [[ $1 == /dev/vda3 ]] && DEV_TYPE=part
                  [[ $1 == /dev/vda4 ]] && DEV_TYPE=part
                  return 0; }
  target_scope_problem /dev/vda3 ) >/dev/null 2>&1
expect_rc "resume: the named partition is in scope" 0 $?
( TARGET_ARG=/dev/vda3
  device_attrs() { DEV_TYPE=part; return 0; }
  target_scope_problem /dev/vda4 ) >/dev/null 2>&1
expect_rc "resume: another partition is out of scope" 1 $?

# probe_install refuses, and never mounts, a root that came back off-target.
: >"$tmp/probe-mounted"
out=$( ( TARGET_ARG=/dev/vda
         resume_candidates() { printf '/dev/vdb2\n'; }
         target_scope_problem() { printf 'the install found is on /dev/vdb2, not on the target /dev/vda'; return 1; }
         mount_existing_install() { printf 'mounted\n' >>"$tmp/probe-mounted"; return 0; }
         probe_install ) 2>&1 )
expect_rc "resume: an off-target root refuses the resume" 1 $?
expect_in "resume: and names the target it was given" "not on the target /dev/vda" "$out"
expect_eq "resume: and nothing is mounted" "" "$(cat "$tmp/probe-mounted")"

# The same holds after the mount: the install that was mounted is the one that
# has to be on the target the run named.
out=$( ( TARGET_ARG=/dev/vda
         device_attrs() { return 1; }
         lsblk() { case "${*: -1}" in /dev/vda*) printf 'vda\n' ;; *) printf 'vdb\n' ;; esac; }
         resume_candidates() { printf '/dev/vda2\n'; }
         mount_existing_install() { ROOT_PART=/dev/vdb2; DISK=/dev/vdb; return 0; }
         KEEP_ESP_ARG=0
         probe_install ) 2>&1 )
expect_rc "resume: a mount that settled on another disk is refused" 1 $?
expect_in "resume: and says where it landed" "not on the target" "$out"

# --- a failed run closes what it opened ------------------------------------
#
# The mapping stayed open after a failure and blocked the retry. The target is
# unmounted first - a mounted filesystem keeps the mapper busy - and the close
# names the device it removed (CHA-239).

log=$tmp/cleanup.log
: >"$log"
( mountpoint() { return 0; }
  umount() { printf 'umount\n' >>"$log"; }
  luks_close() { printf 'close\n' >>"$log"; }
  TARGET=/mnt cleanup_target )
expect_eq "cleanup: the target is unmounted before the mapper closes" "umount
close" "$(cat "$log")"
: >"$log"
( mountpoint() { return 1; }
  umount() { printf 'umount\n' >>"$log"; }
  luks_close() { printf 'close\n' >>"$log"; }
  TARGET=/mnt cleanup_target )
expect_eq "cleanup: an unmounted target only closes the mapper" "close" "$(cat "$log")"

cryptbin=$tmp/cryptbin
install -d "$cryptbin"
printf '#!/bin/sh\nexit 0\n' >"$cryptbin/cryptsetup"
chmod 0755 "$cryptbin/cryptsetup"
out=$( ( PATH=$cryptbin:$PATH; CRYPT_OPEN=1; luks_close; printf '\nopen=%s' "$CRYPT_OPEN" ) 2>&1 )
expect_in "cleanup: the closed mapper is named" "closed and removed /dev/mapper/otter" "$out"
expect_in "cleanup: and the run no longer holds it" "open=0" "$out"
printf '#!/bin/sh\nexit 1\n' >"$cryptbin/cryptsetup"
out=$( ( PATH=$cryptbin:$PATH; CRYPT_OPEN=1; luks_close; printf '\nopen=%s' "$CRYPT_OPEN" ) 2>&1 )
expect_in "cleanup: a close that fails keeps the fact and names the command" "cryptsetup close otter" "$out"
expect_in "cleanup: and the mapper is still this run's to close" "open=1" "$out"

# An interrupt signals the phase's child too, and it can still hold the target
# for a moment: the release retries instead of giving up on the first EBUSY.
: >"$log"
: >"$tmp/umount.tries"
( mountpoint() { return 0; }
  umount() {
      local n
      n=$(($(cat "$tmp/umount.tries" 2>/dev/null || echo 0) + 1))
      printf '%s\n' "$n" >"$tmp/umount.tries"
      printf 'umount%s\n' "$n" >>"$log"
      (( n >= 2 ))
  }
  luks_close() { printf 'close\n' >>"$log"; }
  TARGET=/mnt cleanup_target )
expect_eq "cleanup: an unmount that first finds the target busy is retried" "umount1
umount2
close" "$(cat "$log")"

# And the close itself is retried for the same window.
retrybin=$tmp/cryptretry
install -d "$retrybin"
cat >"$retrybin/cryptsetup" <<'STUB'
#!/bin/sh
n=$(($(cat "$CRYPT_TRIES" 2>/dev/null || echo 0) + 1))
printf '%s' "$n" >"$CRYPT_TRIES"
[ "$n" -ge 3 ]
STUB
chmod 0755 "$retrybin/cryptsetup"
out=$( ( export CRYPT_TRIES=$tmp/crypt.tries; : >"$CRYPT_TRIES"; PATH=$retrybin:$PATH
         CRYPT_OPEN=1; luks_close
         printf '\nopen=%s tries=%s' "$CRYPT_OPEN" "$(cat "$CRYPT_TRIES")" ) 2>&1 )
expect_in "cleanup: a close that is busy is retried until it takes" "closed and removed /dev/mapper/otter" "$out"
expect_in "cleanup: and it took three attempts" "open=0 tries=3" "$out"

# on_exit is the path every failure and signal takes; it must run the release.
expect_in "cleanup: on_exit releases the target on the way out" "cleanup_target" \
    "$(awk '/^on_exit\(\)/,/^}/' "$here/../otter-installer")"

# The passphrase for a new container is collected before the write, and the
# partition phase reuses it instead of asking a second time.
( ENCRYPT=0; needs_new_passphrase ) >/dev/null 2>&1
expect_rc "encrypt: no container means no new passphrase" 1 $?
( ENCRYPT=1 TARGET_MODE=disk; luks_mapping_open() { return 1; }; needs_new_passphrase ) >/dev/null 2>&1
expect_rc "encrypt: a whole-disk run creates a new container" 0 $?
( ENCRYPT=1 TARGET_MODE=disk; luks_mapping_open() { return 0; }; needs_new_passphrase ) >/dev/null 2>&1
expect_rc "encrypt: a resumed container is already open, so nothing is asked" 1 $?
( ENCRYPT=1 TARGET_MODE=partition ROOT_PART=/dev/vda6
  luks_mapping_open() { return 1; }; is_otter_luks() { return 0; }
  needs_new_passphrase ) >/dev/null 2>&1
expect_rc "encrypt: an existing Otter container is opened with its own passphrase" 1 $?

pf=$tmp/luks.passphrase
printf 'existing-passphrase' >"$pf"
( AUTO=1 OTTER_LUKS_PASSPHRASE= LUKS_PASSPHRASE_FILE=$pf; luks_read_new_passphrase ) >/dev/null 2>&1
expect_rc "encrypt: a passphrase the preflight stored is reused, not asked for" 0 $?

# A record that carries no admin name is repaired with the default rather than
# resumed with an empty account (it cannot have been created: useradd refuses
# the empty name).
printf 'version=4\ntarget=/dev/vdb2\ntarget_mode=disk\ndisk=/dev/vdb\nesp=\nfirmware=uefi\nrole=server\nhostname=otter\nadmin_user=\nencrypted=no\nkeep_esp=no\nroot_partuuid=\ncompleted=base\nfailed=configure\nstarted=\nupdated=\n' \
    >"$TARGET/$STATE_FILE_NAME"
ROOT_PART='' TARGET_MODE='' DISK='' ESP_PART='' FW='' ROLE='' HOSTNAME='' ADMIN_USER='' COMPLETED=()
state_load 2>"$tmp/state.err"
expect_rc "state: a record with no admin name still loads" 0 $?
expect_eq "state: and adopts the installer's default account" otter "$ADMIN_USER"
expect_in "state: saying so" "no administrator name" "$(cat "$tmp/state.err")"


# A kernel package's preset can build UKIs onto the ESP; a UKI is a second boot
# entry whose command line has no cryptdevice=, so an encrypted install must not
# leave one there.
mkdir -p "$TARGET/etc/mkinitcpio.d" "$TARGET/boot/EFI/Linux"
printf 'ALL_config="/etc/mkinitcpio.conf"\ndefault_uki="/boot/EFI/Linux/otter.efi"\nfallback_uki="/boot/EFI/Linux/otter-fallback.efi"\n' \
    >"$TARGET/etc/mkinitcpio.d/linux-test.preset"
printf 'a uki the packages wrote\n' >"$TARGET/boot/EFI/Linux/otter.efi"
disable_uki_presets >/dev/null 2>&1
expect_eq "encrypt: the preset no longer builds UKIs" "" \
    "$(grep -E '^default_uki="/' "$TARGET/etc/mkinitcpio.d/linux-test.preset")"
expect_in "encrypt: and the preset ends with UKIs turned off" \
    'default_uki=""' "$(cat "$TARGET/etc/mkinitcpio.d/linux-test.preset")"
expect_eq "encrypt: a UKI the packages already wrote is removed" "" \
    "$(find "$TARGET/boot/EFI/Linux" -name '*.efi' -print 2>/dev/null)"
rm -rf "$TARGET/etc/mkinitcpio.d" "$TARGET/boot/EFI"

# The serial console follows the console the install ran on, not the role: a
# client installed over serial has to keep the serial console at boot, or the
# passphrase prompt of its encrypted root is on a screen it does not have.
ROLE=client
( exec 0</dev/null; console_is_serial )
expect_rc "console: an install on /dev/null is not a serial console" 1 $?
expect_eq "console: a client on a screen gets tty0 only" "console=tty0" "$(boot_console)"
ROLE=server
expect_eq "console: a server keeps both consoles" "console=tty0 console=ttyS0,115200n8" "$(boot_console)"
ROLE=

# --- the takeover phase gate (otter#100) ------------------------------------
#
# --takeover may take the console from another installer, and it may kill it
# when that one is blocked at a question. It must never do that during a phase
# that writes a disk, so the gate is checked against every phase name there is.
for phase in partition base packages configure bootloader; do
    ( phase_is_work "$phase" )
    expect_rc "takeover: never takes the console during '$phase'" 0 $?
done
for phase in '' done summary; do
    ( phase_is_work "$phase" )
    expect_rc "takeover: a question or a finished run ('${phase:-no marker}') is not a work phase" 1 $?
done

# Why the escalation exists, proven rather than assumed: a holder that does not
# die of SIGTERM keeps the lock, so the polite ask alone can never release it,
# and only SIGKILL does. (In the guest the holder is a shell blocked in the
# `read` of its own question; that a live bash may or may not deliver TERM there
# is exactly why the escalation cannot rely on it.)
(
    exec 9>"$tmp/takeover.lock"
    flock -n 9 || exit 0
    trap '' TERM
    while :; do sleep 0.2; done
) &
holder=$!
sleep 0.4
kill -TERM "$holder" 2>/dev/null || true
sleep 0.5
if kill -0 "$holder" 2>/dev/null; then
    pass=$((pass + 1))
else
    fail=$((fail + 1))
    printf 'FAIL takeover: SIGTERM ended the lock holder; the escalation premise is wrong\n'
fi
kill -KILL "$holder" 2>/dev/null || true
wait "$holder" 2>/dev/null || true
# The holder's own child (the sleep in its loop) inherits the descriptor, so the
# lock is only free once that child is gone too.
sleep 1
if flock -n "$tmp/takeover.lock" /bin/true 2>/dev/null; then
    pass=$((pass + 1))
else
    fail=$((fail + 1))
    printf 'FAIL takeover: the lock was not released after SIGKILL\n'
fi

# --- the front end's view: --describe and --progress-fd --------------------
#
# A window must show exactly what the console would decide, so these pin the
# serialiser to the rules rather than to a copy of them: every refusal in the
# document is target_problem's own sentence, the ESP list is esp_candidates',
# and the JSON stays parseable. A front end that paraphrases a refusal is a
# front end that lies about somebody's disk, which is why the assertion is an
# equality against the function, not a substring against a wording someone
# "tidied up".

MACHINE[/dev/vda]=$(disk_line vda 1T)
MACHINE[/dev/vda1]=$(part_line vda1 512M vfat ESP "$ESP_TYPE" '' vda 1)
MACHINE[/dev/vda2]=$(part_line vda2 900G crypto_LUKS '' 0FC63DAF-8483-4772-8E79-3D69D8477DE4 '' vda 2)
MACHINE[/dev/vda3]=$(part_line vda3 40G ext4 otter-root 0FC63DAF-8483-4772-8E79-3D69D8477DE4 '' vda 3)
MACHINE[/dev/vda4]=$(part_line vda4 12G '' '' 0FC63DAF-8483-4772-8E79-3D69D8477DE4 '' vda 4)
BYTES[/dev/vda2]=$((900 * 1024 * 1024 * 1024))
BYTES[/dev/vda3]=$((40 * 1024 * 1024 * 1024))
LSBLK_OUT=$(printf '%s\n' \
    "$(disk_line vda 1T)" \
    "$(part_line vda1 512M vfat ESP "$ESP_TYPE" '' vda 1)" \
    "$(part_line vda2 900G crypto_LUKS '' 0FC63DAF-8483-4772-8E79-3D69D8477DE4 '' vda 2)" \
    "$(part_line vda3 40G ext4 otter-root 0FC63DAF-8483-4772-8E79-3D69D8477DE4 '' vda 3)" \
    "$(part_line vda4 12G '' '' 0FC63DAF-8483-4772-8E79-3D69D8477DE4 '' vda 4)")
DISK_FREE=500G
disk_free_bytes() { printf '%s' $((500 * 1024 * 1024 * 1024)); }

# A command's interface is tested by running the real command (CREW: a stub that
# accepts anything proves nothing), so build the installed layout the package
# ships - bin/ plus lib/otter-installer/ - and run the plan's invocation in it.
# This also pins that --describe needs no console, no root and none of the
# install tools: it reads devices and prints, so it must work on a machine that
# is not the live ISO.
inst=$tmp/inst
install -d "$inst/bin" "$inst/lib/otter-installer"
install -m 0755 "$here/../otter-installer" "$inst/bin/otter-installer"
install -m 0644 "$lib"/*.sh "$inst/lib/otter-installer/"

"$inst/bin/otter-installer" --describe --json >"$tmp/describe.json" 2>"$tmp/describe.err"
expect_rc "describe: the plan's invocation, --describe --json, exits 0" 0 $?
expect_eq "describe: the real command prints the document" "1" \
    "$(jq -r '.schema' "$tmp/describe.json" 2>/dev/null)"
expect_eq "describe: and it names the loader the install would write" "$(boot_loader)" \
    "$(jq -r '.bootloader' "$tmp/describe.json" 2>/dev/null)"

"$inst/bin/otter-installer" --json >/dev/null 2>"$tmp/json.err"
expect_rc "describe: --json on its own is refused, not ignored" 1 $?
expect_in "describe: and the refusal says why" "--json is only meaningful with --describe" \
    "$(cat "$tmp/json.err")"

# The disk list is stubbed explicitly here: the document must be a function of
# list_target_disks, not of the machine this suite happens to run on.
list_target_disks() { printf '/dev/vda|1T|QEMU HARDDISK|500G|medium=no\n'; }
json=$(describe_json)
expect_eq "describe: a known model is carried as itself" "QEMU HARDDISK" \
    "$(jq -r '.disks[0].model' <<<"$json")"
expect_eq "describe: a disk that is not the medium says so" "false" \
    "$(jq -r '.disks[0].medium' <<<"$json")"
# The console table prints "?" when lsblk knows no model, and a JSON document must
# not: a window that prints a question mark where a model belongs is a window
# showing a table's placeholder.
list_target_disks() { printf '/dev/vda|1T||500G|medium=no\n'; }
json_nomodel=$(describe_json)
list_target_disks() { printf '/dev/vda|1T|QEMU HARDDISK|500G|medium=no\n'; }
expect_eq "describe: an unknown model is null, not the table's placeholder" "null" \
    "$(jq -r '.disks[0].model' <<<"$json_nomodel")"

expect_eq "describe: the document parses" "ok" "$(jq -e . >/dev/null 2>&1 <<<"$json" && printf ok)"
expect_eq "describe: it names its schema" "1" "$(jq -r '.schema' <<<"$json")"
expect_eq "describe: the firmware mode the install would use" "uefi" "$(jq -r '.firmware' <<<"$json")"
expect_eq "describe: the loader the install would write is boot_loader" \
    "$(boot_loader)" "$(jq -r '.bootloader' <<<"$json")"
# The link is the one fact a window cannot read for itself and the one that
# decides whether an install can start at all: `ensure_network` runs before the
# disk question and writes nothing without a route and a resolver. The document
# carries the probe's own answer, and the console's sentence when it is no - so
# the window asks for Wi-Fi where and when the console does (otter#185).
net_up=$(jq -r '.network.up' <<<"$json")
expect_eq "describe: the live link is a yes/no, not an absent key" "yes" \
    "$([[ $net_up == true || $net_up == false ]] && printf yes || printf no)"
if [[ $net_up == true ]]; then
    expect_eq "describe: a link means nothing to quote" "null" "$(jq -r '.network.refusal' <<<"$json")"
else
    expect_eq "describe: no link quotes no_link_message" \
        "$(no_link_message)" "$(jq -r '.network.refusal' <<<"$json")"
fi
expect_eq "describe: one whole disk" "1" "$(jq -r '.disks | length' <<<"$json")"
expect_eq "describe: an untouched disk carries no refusal" "null" "$(jq -r '.disks[0].refusal' <<<"$json")"
expect_eq "describe: the disk's free space in bytes" "536870912000" "$(jq -r '.disks[0].free_bytes' <<<"$json")"
expect_eq "describe: four partitions" "4" "$(jq -r '.disks[0].partitions | length' <<<"$json")"
expect_eq "describe: a partition's refusal is target_problem's sentence" \
    "$(target_problem /dev/vda2 2>&1)" \
    "$(jq -r '.disks[0].partitions[] | select(.dev == "/dev/vda2") | .refusal' <<<"$json")"
expect_in "describe: and it is the LUKS refusal" "LUKS" \
    "$(jq -r '.disks[0].partitions[] | select(.dev == "/dev/vda2") | .refusal' <<<"$json")"
expect_eq "describe: the ESP is marked as one" "true" \
    "$(jq -r '.disks[0].partitions[] | select(.dev == "/dev/vda1") | .is_esp' <<<"$json")"
expect_eq "describe: an installable partition carries no refusal" "null" \
    "$(jq -r '.disks[0].partitions[] | select(.dev == "/dev/vda3") | .refusal' <<<"$json")"
expect_eq "describe: the machine's otter roots are named" "/dev/vda3" \
    "$(jq -r '.otter_roots | join(",")' <<<"$json")"
expect_eq "describe: the ESP candidates are esp_candidates'" "/dev/vda1" \
    "$(jq -r '.esp_candidates[0].dev' <<<"$json")"
expect_eq "describe: and carry no refusal of their own" "null" \
    "$(jq -r '.esp_candidates[0].refusal' <<<"$json")"
# A --keep-esp install is a takeover, and the confirm screen a person reads
# before a disk is erased may only quote it: the sentence and the kept/deleted
# partitions come from lib/target.sh, which is also what the console refuses on.
expect_eq "describe: a takeover is available on this disk" "true" \
    "$(jq -r '.disks[0].takeover.available' <<<"$json")"
expect_eq "describe: and it keeps partition 1, the ESP" "/dev/vda1" \
    "$(jq -r '.disks[0].takeover.keeps' <<<"$json")"
expect_eq "describe: and names every partition it deletes" "/dev/vda2 /dev/vda3 /dev/vda4" \
    "$(jq -r '.disks[0].takeover.deletes | join(" ")' <<<"$json")"
expect_eq "describe: the confirm sentence is takeover_sentence's own" \
    "$(takeover_sentence /dev/vda)" \
    "$(jq -r '.disks[0].takeover.sentence' <<<"$json")"
expect_eq "describe: the sentence opens with the partition it keeps" "true" \
    "$(jq -r '.disks[0].takeover.sentence | startswith("/dev/vda1 (")' <<<"$json")"
expect_in "describe: and says it is never formatted" "is kept and never formatted" \
    "$(jq -r '.disks[0].takeover.sentence' <<<"$json")"
expect_in "describe: and what replaces the disk" "systemd-boot with exactly one Otter entry" \
    "$(jq -r '.disks[0].takeover.sentence' <<<"$json")"
expect_eq "describe: an available takeover carries no refusal" "null" \
    "$(jq -r '.disks[0].takeover.refusal' <<<"$json")"

# The same disk with partition 1 not an ESP: the console would refuse
# --keep-esp there, so the document has to as well, and with the same sentence.
MACHINE[/dev/vda1]=$(part_line vda1 512M ext4 junk 0FC63DAF-8483-4772-8E79-3D69D8477DE4 '' vda 1)
json_noesp=$(describe_json)
refusal_noesp=$(takeover_refusal /dev/vda)
MACHINE[/dev/vda1]=$(part_line vda1 512M vfat ESP "$ESP_TYPE" '' vda 1)
expect_eq "describe: a disk whose partition 1 is not an ESP has no takeover" "false" \
    "$(jq -r '.disks[0].takeover.available' <<<"$json_noesp")"
expect_eq "describe: and carries the installer's refusal instead of a sentence" \
    "$refusal_noesp" \
    "$(jq -r '.disks[0].takeover.refusal' <<<"$json_noesp")"
expect_eq "describe: with no sentence to quote" "null" \
    "$(jq -r '.disks[0].takeover.sentence' <<<"$json_noesp")"

# The encryption question is a capability plus the two role defaults, and neither
# is a second copy of a rule: the refusal is encryption_refusal's sentence (the
# one choose_encryption and prepare_encrypted_root die with) and the defaults
# are encryption_default_for_role's. A stub cryptsetup on PATH keeps the answer
# off this machine's package list.
encbin=$tmp/encbin
install -d "$encbin"
printf '#!/bin/sh\nexit 0\n' >"$encbin/cryptsetup"
chmod 0755 "$encbin/cryptsetup"
json_uefi=$( ( PATH=$encbin:$PATH; firmware_mode() { printf 'uefi'; }; describe_json ) )
expect_eq "describe: a UEFI install can put its root in a LUKS2 container" "true" \
    "$(jq -r '.encryption.supported' <<<"$json_uefi")"
expect_eq "describe: so there is nothing to refuse" "null" \
    "$(jq -r '.encryption.refusal' <<<"$json_uefi")"
expect_eq "describe: a client encrypts by default, a server does not" "true false" \
    "$(jq -r '[.encryption.defaults.client, .encryption.defaults.server] | join(" ")' <<<"$json_uefi")"

# Flip the role default and the document has to follow it, or the defaults are a
# copy rather than the rule.
json_roleflip=$( ( PATH=$encbin:$PATH; firmware_mode() { printf 'uefi'; }
    encryption_default_for_role() { case $1 in server) printf y ;; *) printf n ;; esac; }
    describe_json ) )
expect_eq "describe: the defaults are encryption_default_for_role's" "false true" \
    "$(jq -r '[.encryption.defaults.client, .encryption.defaults.server] | join(" ")' <<<"$json_roleflip")"

json_bios=$( ( PATH=$encbin:$PATH; firmware_mode() { printf 'bios'; }; describe_json ) )
expect_eq "describe: a legacy BIOS install cannot encrypt its root" "false" \
    "$(jq -r '.encryption.supported' <<<"$json_bios")"
expect_eq "describe: and the document carries the console's own refusal" \
    "$(encryption_refusal bios)" \
    "$(jq -r '.encryption.refusal' <<<"$json_bios")"
expect_in "describe: which is the UEFI sentence, not a placeholder" "needs a UEFI install" \
    "$(jq -r '.encryption.refusal' <<<"$json_bios")"
expect_eq "describe: a live image without cryptsetup refuses it too, in require_cryptsetup's words" \
    "$( ( command() { [[ $1 == -v && $2 == cryptsetup ]] && return 1; builtin command "$@"; }
        encryption_refusal uefi ) )" \
    "$(jq -r '.encryption.refusal' \
        <<<"$( ( PATH=$encbin:$PATH; firmware_mode() { printf 'uefi'; }
                command() { [[ $1 == -v && $2 == cryptsetup ]] && return 1; builtin command "$@"; }
                describe_json ) )")"

expect_eq "describe: disk_partitions follows the table's order" "/dev/vda1 /dev/vda2 /dev/vda3 /dev/vda4" \
    "$(disk_partitions /dev/vda | tr '\n' ' ' | sed 's/ $//')"

# --progress-fd: one JSON line per event, in order, and nothing at all when no
# front end asked for it.
pfile=$tmp/progress.jsonl
exec 3>"$pfile"
PROGRESS_FD=3
progress_emit phase partition start 1 6 0
progress_emit phase partition finished 1 6 12
progress_emit failed bootloader failed 6 6 0 3
exec 3>&-
PROGRESS_FD=

expect_eq "progress: one line per event" "3" "$(wc -l <"$pfile")"
expect_eq "progress: the document parses" "ok" "$(jq -e -c . "$pfile" >/dev/null 2>&1 && printf ok)"
expect_eq "progress: the first line names the phase and its place" "partition|start|1|6" \
    "$(sed -n 1p "$pfile" | jq -r '[.phase, .state, .index, .count] | join("|")')"
expect_eq "progress: a finished phase carries its seconds" "12" \
    "$(sed -n 2p "$pfile" | jq -r '.seconds')"
expect_eq "progress: a failure carries the exit status" "3" \
    "$(sed -n 3p "$pfile" | jq -r '.exit')"
expect_eq "progress: without --progress-fd it writes nothing" "" \
    "$(progress_emit phase base start 2 6 0 2>&1)"

printf '\n%s: %d passed, %d failed\n' "$(basename "$0")" "$pass" "$fail"
(( fail == 0 ))
