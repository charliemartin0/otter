# shellcheck shell=bash
# otter-installer: the client role's device firmware.
#
# A machine a person sits at needs vendor firmware that no VM ever asks for: its
# Wi-Fi is iwlwifi or one of the rtw/ath/mt families, and the kernel's firmware
# loader wants a blob on disk before it will bring the device up. Linux lists
# linux-firmware as an *optional* dependency of itself, so an installed client
# gets none of it unless this list names it - which is the gap #79 was found in.
#
# Client only. The server's target is wired and headless and gets none of this;
# server_assert_no_firmware below is the assertion that it stayed that way. The
# live image carries none of it either (profiles/otter/packages.x86_64), and
# firmware alone would not give the live environment Wi-Fi anyway: it runs
# systemd-networkd with no NetworkManager and no iwd, which is the separate
# decision #79 describes.
#
# The package list is a data file (files/client-firmware.packages) for the same
# reason the desktop's is: the CI preflight resolves it against the same repos
# the install will use, and a name that left the repos would otherwise only fail
# after the disk had been wiped.

firmware_packages() {
    local list=$SHARE/client-firmware.packages
    [[ -f $list ]] ||
        die "the client firmware list is missing ($list): this is not a complete otter ISO"
    sed -e 's/#.*//' -e 's/[[:space:]]//g' -e '/^$/d' "$list"
}

install_client_firmware() {
    local -a pkgs=()
    mapfile -t pkgs < <(firmware_packages)
    ((${#pkgs[@]})) || die "the client firmware list $SHARE/client-firmware.packages is empty"

    info "${#pkgs[@]} packages: Wi-Fi, GPU and Bluetooth firmware, not the linux-firmware meta"
    in_target <<EOF
set -euo pipefail

# The same reason the desktop step populates the keyring again: a package signed
# by a key this fresh keyring does not trust yet fails as "signature ... is
# unknown trust", which reads like a broken mirror.
pacman-key --init >/dev/null 2>&1 || true
pacman-key --populate archlinux cachyos >/dev/null 2>&1 || true

# One corrupt download must not cost an install whose disk is already wiped.
attempt=1
while :; do
    if pacman -S --noconfirm --needed ${pkgs[*]}; then
        break
    fi
    attempt=\$((attempt + 1))
    if (( attempt > 3 )); then
        echo "ERROR: the firmware packages still fail to install after 3 attempts" >&2
        exit 1
    fi
    echo "  firmware packages: attempt \$((attempt - 1)) failed; clearing the cache and retrying (\$attempt/3)"
    pacman -Scc --noconfirm >/dev/null 2>&1 || true
    sleep 3
done
pacman -Q ${pkgs[*]}
EOF

    assert_client_firmware
}

# Runs inside the target, before the reboot, where the console still names the
# missing piece: a client that boots to a desktop with no Wi-Fi is the failure
# this unit exists to make impossible.
#
# The check that matters is the filesystem, not the package database: what
# iwlwifi needs is a file, and Arch ships firmware zstd-compressed, so a name
# resolves through either /usr/lib/firmware/<name> or <name>.zst.
assert_client_firmware() {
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

for dir in i915 xe nvidia amdgpu; do
    family "$dir" ||
        fail "the target has no $dir firmware: that GPU would run unaccelerated"
done
for dir in brcm mediatek rtw89 ath10k; do
    family "$dir" ||
        fail "the target has no $dir firmware: that Wi-Fi family would not come up"
done

[[ -x /usr/bin/bluetoothctl ]] ||
    fail "bluetoothctl is missing: a client with Bluetooth could not pair from a console"
[[ -f /usr/lib/systemd/system/bluetooth.service ]] ||
    fail "bluetooth.service is missing: the Bluetooth daemon could never start"

# The kernel's own list, resolved against the disk. Not every name is a file any
# current linux-firmware ships (iwlwifi-6000-6 and the c107 set are gone
# upstream), so the bar is the family plus at least one resolution, not every
# name; the counts are printed for the install record and the VM evidence.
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

# The other half of the decision: a server is a wired, headless machine, so
# none of the client list may reach its target. Checked by name against what the
# target actually has installed, so a package pulled in by something else is
# caught too.
server_assert_no_firmware() {
    local present pkg
    present=$(in_target_sh 'pacman -Qq') ||
        die "cannot list the server target's installed packages"
    for pkg in $(firmware_packages); do
        if printf '%s\n' "$present" | grep -qxF -- "$pkg"; then
            die "the server target has $pkg installed: firmware is a client-only step"
        fi
    done
    info "server target: no Wi-Fi, GPU or Bluetooth firmware (a wired headless machine needs none)"
}
