# shellcheck shell=bash
# otter-installer: the device firmware a role's target needs.
#
# A machine a person sits at needs vendor firmware that no VM ever asks for: its
# Wi-Fi is iwlwifi or one of the rtw/ath/mt families, and the kernel's firmware
# loader wants a blob on disk before it will bring the device up. Linux lists
# linux-firmware as an *optional* dependency of itself, so an installed machine
# gets none of it unless a list names it - which is the gap #79 was found in.
#
# The server is not exempt. Since #74 a server target gets Wi-Fi too
# (files/server-firmware.packages: the five Wi-Fi families and the regulatory
# database, without the GPU and Bluetooth halves), because a server in a
# cupboard with no ethernet socket could otherwise not join the network at all -
# and a machine that cannot reach the network cannot pair, cannot be reached and
# cannot be installed.
#
# What the installer installs follows the machine in front of it, not the role
# (has_wireless_hardware). A server with no radio gets none of the Wi-Fi families
# and no regulatory database - around 250 MiB that would drive nothing - and
# assert_server_firmware fails the install if they turn up anyway. A server with
# a radio still gets all of it, which is the #74 case and the reason this is a
# hardware test and not a role test.
#
# The live image carries none of this (profiles/otter/packages.x86_64 is the
# live environment's own list, and it does carry the Wi-Fi families for the
# install itself).
#
# Each package list is a data file (files/*-firmware.packages) for the same
# reason the desktop's is: the CI preflight resolves it against the same repos
# the install will use, and a name that left the repos would otherwise only fail
# after the disk had been wiped.

# firmware_list <file> <label> -> the list's package names, comments dropped.
firmware_list() {
    local list=$SHARE/$1 label=$2
    [[ -f $list ]] ||
        die "the $label firmware list is missing ($list): this is not a complete otter ISO"
    sed -e 's/#.*//' -e 's/[[:space:]]//g' -e '/^$/d' "$list"
}

firmware_packages() { firmware_list client-firmware.packages client; }

# The server's list is shorter on purpose: see files/server-firmware.packages.
server_firmware_packages() { firmware_list server-firmware.packages server; }

# install_firmware <file> <label> <what it buys> -> the target, with retries.
#
# One step for both roles: a server's Wi-Fi firmware fails on a corrupt mirror
# exactly the way a client's does, and the retry is what keeps a download from
# costing an install whose disk is already wiped.
install_firmware() {
    local file=$1 label=$2 summary=$3
    local -a pkgs=()
    mapfile -t pkgs < <(firmware_list "$file" "$label")
    ((${#pkgs[@]})) || die "the $label firmware list $SHARE/$file is empty"

    info "${#pkgs[@]} packages: $summary"
    in_target <<EOF
set -euo pipefail

# The same reason the desktop step populates the keyring again: a package signed
# by a key this fresh keyring does not trust yet fails as "signature ... is
# unknown trust", which reads like a broken mirror.
pacman-key --init >/dev/null 2>&1 || true
pacman-key --populate archlinux cachyos >/dev/null 2>&1 || true

attempt=1
while :; do
    if pacman -S --noconfirm --needed ${pkgs[*]}; then
        break
    fi
    attempt=\$((attempt + 1))
    if (( attempt > 3 )); then
        echo "ERROR: the $label firmware packages still fail to install after 3 attempts" >&2
        exit 1
    fi
    echo "  $label firmware: attempt \$((attempt - 1)) failed; clearing the cache and retrying (\$attempt/3)"
    pacman -Scc --noconfirm >/dev/null 2>&1 || true
    sleep 3
done
pacman -Q ${pkgs[*]}
EOF
}

# has_wireless_hardware -> 0 when this machine has a radio to load firmware onto.
#
# The bus is the evidence, not the interface name. A wireless interface only
# appears in /sys/class/net once its driver has loaded the firmware it asks for,
# so a machine whose card is present and whose blob is missing - the exact
# machine this list exists for - has no wlan0 to find and would be mistaken for a
# wired one. /sys/bus/pci carries the device either way: class 0x0280 is a
# network controller that is wireless, 0x0200 is a cable. The bind check comes
# first anyway because it is cheapest and it is what a running radio looks like,
# and the USB branch covers the Realtek and MediaTek dongles (wireless
# controllers are class e0 subclass 01).
#
# OTTER_SYSFS is the test seam: the suite builds fake trees and never reads the
# machine's own hardware.
has_wireless_hardware() {
    local root=${OTTER_SYSFS:-/sys} dev
    for dev in "$root"/class/net/*; do
        [[ -d $dev/wireless || -e $dev/phy80211 ]] && return 0
    done
    for dev in "$root"/bus/pci/devices/*; do
        [[ -r $dev/class ]] || continue
        [[ $(<"$dev/class") == 0x0280* ]] && return 0
    done
    for dev in "$root"/bus/usb/devices/*; do
        [[ -r $dev/bDeviceClass && -r $dev/bDeviceSubClass ]] || continue
        [[ $(<"$dev/bDeviceClass") == e0 && $(<"$dev/bDeviceSubClass") == 01 ]] && return 0
    done
    return 1
}

install_client_firmware() {
    install_firmware client-firmware.packages client \
        "Wi-Fi, GPU and Bluetooth firmware, not the linux-firmware meta"
    assert_client_firmware
}

# A server's firmware is the Wi-Fi half, and it is installed after the role's
# packages because otter-wifi and NetworkManager have to be there for the
# assertion below to mean anything.
#
# Skipped whole on a server with no radio: the five families are ~250 MiB that
# would load onto nothing, and a headless machine with a cable should not carry
# them because its role is called server. The assertion still runs, and on this
# path it checks that they stayed out.
install_server_firmware() {
    if ! has_wireless_hardware; then
        info "server firmware: no wireless hardware on this machine (no radio on the bus, no wireless interface), so the Wi-Fi families and the regulatory database are not installed"
        assert_server_firmware
        return 0
    fi
    install_firmware server-firmware.packages server \
        "the Wi-Fi families and the regulatory database, no GPU or Bluetooth firmware"
    assert_server_firmware
}

# The shared half of the two assertions: what the kernel's own iwlwifi asks for,
# resolved against the disk. Not every name is a file any current linux-firmware
# ships (iwlwifi-6000-6 and the c107 set are gone upstream), so the bar is the
# family plus at least one resolution, not every name; the counts are printed
# for the install record and the VM evidence.
#
# Written once because both roles now need Wi-Fi, and a check that drifted
# between them would be exactly the bug the assertion exists to catch.
assert_wifi_firmware() {
    in_target <<'EOF'
set -euo pipefail
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 3; }

have() { [[ -e /usr/lib/firmware/$1 || -e /usr/lib/firmware/$1.zst ]]; }
family() { [[ -d /usr/lib/firmware/$1 ]] && [[ -n $(ls -A "/usr/lib/firmware/$1" 2>/dev/null) ]]; }

[[ -d /usr/lib/firmware ]] ||
    fail "the target has no /usr/lib/firmware: no firmware package was installed"
[[ -n $(ls -1 /usr/lib/firmware/iwlwifi-*.ucode* 2>/dev/null) ]] ||
    fail "no iwlwifi firmware in the target: an Intel Wi-Fi card would come up with no device"
have regulatory.db ||
    fail "regulatory.db is missing: cfg80211 would refuse to transmit until a domain is set by hand"
for dir in brcm mediatek rtw89 ath10k; do
    family "$dir" ||
        fail "the target has no $dir firmware: that Wi-Fi family would not come up"
done

ver=$(ls -1 /usr/lib/modules 2>/dev/null | head -n1)
[[ -n $ver ]] || fail "the target has no kernel modules: linux-cachyos did not install"
requested=$(modinfo -k "$ver" -F firmware iwlwifi 2>/dev/null | sort -u || true)
[[ -n $requested ]] ||
    fail "the target's iwlwifi module asks for no firmware: the module or kmod is missing"
resolved=0 total=0
for fw in $requested; do
    total=$((total + 1))
    if have "$fw"; then resolved=$((resolved + 1)); fi
done
(( resolved > 0 )) ||
    fail "iwlwifi asks for ${total} firmware blobs and the target carries none of them"
printf '  firmware: %d of %d blobs the target iwlwifi asks for are on disk, %d iwlwifi .ucode files, %s\n' \
    "$resolved" "$total" "$(ls -1 /usr/lib/firmware/iwlwifi-*.ucode* 2>/dev/null | wc -l)" \
    "$(du -sh /usr/lib/firmware 2>/dev/null | cut -f1) of firmware"
EOF
}

# Runs inside the target, before the reboot, where the console still names the
# missing piece: a client that boots to a desktop with no Wi-Fi is the failure
# this unit exists to make impossible.
#
# The check that matters is the filesystem, not the package database: what
# iwlwifi needs is a file, and Arch ships firmware zstd-compressed, so a name
# resolves through either /usr/lib/firmware/<name> or <name>.zst.
assert_client_firmware() {
    assert_wifi_firmware
    in_target <<'EOF'
set -euo pipefail
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 3; }
family() { [[ -d /usr/lib/firmware/$1 ]] && [[ -n $(ls -A "/usr/lib/firmware/$1" 2>/dev/null) ]]; }

for dir in i915 xe nvidia amdgpu; do
    family "$dir" ||
        fail "the target has no $dir firmware: that GPU would run unaccelerated"
done

[[ -x /usr/bin/bluetoothctl ]] ||
    fail "bluetoothctl is missing: a client with Bluetooth could not pair from a console"
[[ -f /usr/lib/systemd/system/bluetooth.service ]] ||
    fail "bluetooth.service is missing: the Bluetooth daemon could never start"
EOF
}

# The server's half of the decision, rewritten by #74: a headless machine gets
# the Wi-Fi firmware it needs and none of the Bluetooth or GPU halves it does
# not, and the network stack that makes the firmware usable has to be there.
#
# Since #74's premise was checked against real hardware, the Wi-Fi half follows
# the radio: with one, it has to have arrived; without one, it has to be absent,
# which is the half of "firmware follows hardware" a role test could never state.
assert_server_firmware() {
    local wifi=no
    has_wireless_hardware && wifi=yes
    if [[ $wifi == yes ]]; then
        assert_wifi_firmware
    fi
    in_target <<EOF
set -euo pipefail
fail() { printf 'ERROR: %s\n' "\$*" >&2; exit 3; }

# Firmware with nothing to drive it would be a dead weight, and a wired server
# never notices: these three are what turn a Wi-Fi blob into a link.
[[ -x /usr/bin/nmcli ]] ||
    fail "nmcli is missing from the server target: nothing would bring a link up"
[[ -f /usr/lib/systemd/system/NetworkManager.service ]] ||
    fail "NetworkManager.service is missing from the server target: a link would not come up at boot"
[[ -x /usr/bin/otter-wifi ]] ||
    fail "otter-wifi is missing from the server target: a machine with no cable could not join a wireless network"

present=\$(pacman -Qq)
if [[ $wifi == yes ]]; then
    for pkg in linux-firmware-atheros linux-firmware-broadcom linux-firmware-intel linux-firmware-mediatek linux-firmware-realtek wireless-regdb; do
        printf '%s\n' "\$present" | grep -qxF -- "\$pkg" ||
            fail "this machine has a wireless device and the server target has no \$pkg: that radio would come up with no firmware"
    done
else
    for pkg in linux-firmware-atheros linux-firmware-broadcom linux-firmware-intel linux-firmware-mediatek linux-firmware-realtek wireless-regdb; do
        if printf '%s\n' "\$present" | grep -qxF -- "\$pkg"; then
            fail "this machine has no wireless device and the server target has \$pkg installed: firmware that follows the hardware, not the role"
        fi
    done
fi

# The client's extras, by name against what the target actually has installed,
# so a package pulled in by something else is caught too: a server is headless
# and has no business carrying a Bluetooth daemon.
for pkg in bluez bluez-utils; do
    if printf '%s\n' "\$present" | grep -qxF -- "\$pkg"; then
        fail "the server target has \$pkg installed: Bluetooth is a client's feature"
    fi
done
EOF
    if [[ $wifi == yes ]]; then
        info "server target: Wi-Fi firmware, NetworkManager and otter-wifi (no Bluetooth, no GPU firmware)"
    else
        info "server target: no wireless hardware, so no Wi-Fi firmware; NetworkManager and otter-wifi are there for a cable"
    fi
}
