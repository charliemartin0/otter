# shellcheck shell=bash
# otter-installer: the device firmware a role's target needs.
#
# A machine a person sits at needs vendor firmware that no VM ever asks for: its
# Wi-Fi is iwlwifi or one of the rtw/ath/mt families, and the kernel's firmware
# loader wants a blob on disk before it will bring the device up. Linux lists
# linux-firmware as an *optional* dependency of itself, so an installed machine
# gets none of it unless a list names it - which is the gap #79 was found in.
#
# The server is not exempt, and its two lists answer two different questions.
#
# The GPU families (files/server-firmware.packages: nvidia and amdgpu) are
# unconditional, because the role cannot tell you whether the machine has a
# display: the server this was found on had an RTX 3090 as its only one, and
# without linux-firmware-nvidia nouveau could not train its DisplayPort link and
# the installed machine booted to a black screen (otter#177). A Radeon that
# cannot load its blobs fails early_init, and a failed second card must not take
# the console with it either.
#
# The Wi-Fi half (files/server-wifi-firmware.packages: the five Wi-Fi families and
# the regulatory database) follows the machine, not the role
# (has_wireless_hardware). Since #74 a server target can join a wireless network,
# because a server in a cupboard with no ethernet socket otherwise cannot pair,
# cannot be reached and cannot be installed. A server with no radio gets none of
# those five - around 250 MiB that would drive nothing - and assert_server_firmware
# fails the install if they turn up anyway.
#
# The live image carries its own list (profiles/otter/packages.x86_64), and since
# otter#177 that list has the two GPU families too: the live console draws the
# only screen on a machine whose card needs them before it can scan out.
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

# A server installs two lists, and the difference between them is what the two
# files document: the GPU families are unconditional, the Wi-Fi half is not.
server_firmware_packages() { firmware_list server-firmware.packages server; }

server_wifi_firmware_packages() { firmware_list server-wifi-firmware.packages server; }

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

# A server's firmware, installed after the role's packages because otter-wifi and
# NetworkManager have to be there for the assertion below to mean anything.
#
# The GPU families always: a server is a machine, and this one's only display was
# an RTX 3090 whose nouveau could not scan out without linux-firmware-nvidia
# (otter#177). The Wi-Fi half only on a machine with a radio, because those five
# families are ~250 MiB that would load onto nothing on a box with a cable.
install_server_firmware() {
    install_firmware server-firmware.packages server \
        "GPU firmware (nvidia, amdgpu) whatever the role: a server can be the machine whose only display is a card that needs it"
    if has_wireless_hardware; then
        install_firmware server-wifi-firmware.packages server \
            "the Wi-Fi families and the regulatory database"
    else
        info "server firmware: no wireless hardware on this machine (no radio on the bus, no wireless interface), so the Wi-Fi families and the regulatory database are not installed"
    fi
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

# The server's half of the decision, rewritten twice: #74 made a server's Wi-Fi
# follow the radio instead of the role, and #177 stopped reading the role as a
# statement about graphics. A machine's GPU firmware is unconditional, because the
# failure it prevents is a black screen on first boot and no console can name it.
#
# The Wi-Fi half still follows the radio: with one, it has to have arrived;
# without one, it has to be absent, which is the half of "firmware follows
# hardware" a role test could never state.
assert_server_firmware() {
    local wifi=no
    has_wireless_hardware && wifi=yes
    if [[ $wifi == yes ]]; then
        assert_wifi_firmware
    fi
    in_target <<EOF
set -euo pipefail
fail() { printf 'ERROR: %s\n' "\$*" >&2; exit 3; }

# The GPU families are never conditional, so the check for them is the same
# whether the machine has a radio or not. A directory is the evidence: pacman's
# database would say the package is there, and what nouveau and amdgpu read is
# the file (zstd-compressed, so the family directory is the bar, as on a client).
family() { [[ -d /usr/lib/firmware/\$1 ]] && [[ -n \$(ls -A "/usr/lib/firmware/\$1" 2>/dev/null) ]]; }
for dir in nvidia amdgpu; do
    family "\$dir" ||
        fail "the server target has no \$dir firmware: a card of that family cannot initialise, and a machine whose only display is that card boots to a black screen"
done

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
# so a package pulled in by something else is caught too: nothing on a server
# pairs anything.
for pkg in bluez bluez-utils; do
    if printf '%s\n' "\$present" | grep -qxF -- "\$pkg"; then
        fail "the server target has \$pkg installed: Bluetooth is a client's feature"
    fi
done
EOF
    if [[ $wifi == yes ]]; then
        info "server target: GPU firmware (nvidia, amdgpu), Wi-Fi firmware, NetworkManager and otter-wifi (no Bluetooth)"
    else
        info "server target: GPU firmware (nvidia, amdgpu); no wireless hardware, so no Wi-Fi firmware; NetworkManager and otter-wifi are there for a cable"
    fi
}
