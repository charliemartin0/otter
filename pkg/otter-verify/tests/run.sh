#!/usr/bin/env bash
# pkg/otter-verify's tests: the report this command gives, against fixture
# machines rather than this one.
#
# The command reads a machine through two seams - OTTER_VERIFY_ROOT for files
# and OTTER_VERIFY_STUBS for the executables - so a test can describe a client
# whose root is LUKS2, a server with a kit, or the machine Charlie is running
# today, and check both the words and the exit code. makepkg runs this through
# check() on every build, including scripts/build-repo.sh in CI.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
prog=$here/../otter-verify
tmp=$(mktemp -d)
pass=0
fail=0

cleanup() { rm -rf -- "$tmp"; }
trap cleanup EXIT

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

expect_eq() {
    local what=$1 want=$2 got=$3
    if [[ $want == "$got" ]]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        printf 'FAIL %s\n  want: %q\n  got:  %q\n' "$what" "$want" "$got"
    fi
}

# one_file <root> <path> <<contents ...  - a machine's file, from a heredoc.
one_file() {
    local root=$1 path=$2
    install -d "$root$(dirname -- "$path")"
    cat >"$root$path"
}

# stub <dir> <name> <<body ...  - an executable that answers for a command.
stub() {
    local dir=$1 name=$2
    install -d "$dir"
    {
        printf '%s\n' '#!/usr/bin/env bash'
        cat
    } >"$dir/$name"
    chmod +x "$dir/$name"
}

verify() {
    local root=$1 stubs=$2
    shift 2
    OTTER_VERIFY_ROOT=$root OTTER_VERIFY_STUBS=$stubs bash "$prog" "$@" 2>&1
}

# --- a milestone client: everything the install claims is true ---------------
#
# Whole-disk layout: the ESP at /boot (systemd-boot, kernel and initramfs at its
# root), a LUKS2 root, the OTTERISO partition at the end, the seven-item app
# catalog, PPD driven by otter-power, a joined tailnet, and the ISO entry that
# names p3 by PARTUUID.
mk_client() {
    local root=$1 stubs=$2
    mkdir -p "$root"
    one_file "$root" /etc/otter/host.conf <<'EOF'
OTTER_ROLE="client"
OTTER_HOSTNAME="otter-client"
OTTER_ADMIN_USER="otter"
EOF
    one_file "$root" /etc/hostname <<<'otter-client'
    one_file "$root" /etc/os-release <<'EOF'
NAME="Otter"
PRETTY_NAME="Otter 0.1.0"
ID=otter
ID_LIKE="cachyos arch"
VERSION="0.1.0"
VERSION_ID="0.1.0"
BUILD_ID=rolling
EOF
    one_file "$root" /usr/lib/otter/version <<'EOF'
OTTER_VERSION="0.1.0"
OTTER_RELEASE="0.1.0-4"
OTTER_BUILD_DATE="2026-12-09T00:00:00Z"
EOF
    one_file "$root" /etc/vconsole.conf <<<'KEYMAP=us'
    one_file "$root" /etc/locale.conf <<<'LANG=en_US.UTF-8'
    one_file "$root" /etc/locale.gen <<'EOF'
#en_US ISO-8859-1
en_US.UTF-8 UTF-8
EOF
    install -d "$root/etc"
    ln -s /usr/share/zoneinfo/UTC "$root/etc/localtime"
    one_file "$root" /etc/xdg/kxkbrc <<<'[Layout]
LayoutList=us
'
    one_file "$root" /proc/cmdline <<<'BOOT_IMAGE=/vmlinuz-linux-cachyos root=/dev/mapper/root rw console=tty0'
    one_file "$root" /boot/vmlinuz-linux-cachyos <<<'kernel'
    one_file "$root" /boot/initramfs-linux-cachyos.img <<<'initramfs'
    one_file "$root" /boot/loader/entries/otter.conf <<'EOF'
title   Otter
linux   /vmlinuz-linux-cachyos
initrd  /initramfs-linux-cachyos.img
options root=/dev/mapper/root rw console=tty0
EOF
    one_file "$root" /boot/loader/entries/otter-iso.conf <<'EOF'
title   Otter installer (ISO on this disk)
linux   /vmlinuz-iso
initrd  /initramfs-iso.img
options archisobasedir=otter arch=x86_64 img_dev=/dev/disk/by-partuuid/33333333-4444-5555-6666-777777777777 img_loop=/otter.iso copytoram=y
EOF
    one_file "$root" /boot/vmlinuz-iso <<<'iso kernel'
    one_file "$root" /boot/initramfs-iso.img <<<'iso initramfs'
    one_file "$root" /etc/otter/holt.conf <<<'OTTER_HOLT_IMAGE="/var/lib/otter/holt/otter-holt:local"'
    install -d "$root/usr/share/otter/apps/packages.d"
    for item in capy helium slack; do
        one_file "$root" "/usr/share/otter/apps/packages.d/$item.toml" <<EOF
name = "$item"
default = true
EOF
    done
    for item in chromium firefox zed proton-vpn-gtk-app; do
        one_file "$root" "/usr/share/otter/apps/packages.d/${item%%-*}.toml" <<EOF
name = "${item%%-*}"
sources = ["repo"]
repo_packages = ["$item"]
default = true
EOF
    done
    one_file "$root" /usr/share/applications/slack.desktop <<<'[Desktop Entry]'
    one_file "$root" /usr/share/applications/capy.desktop <<<'[Desktop Entry]'
    one_file "$root" /usr/share/applications/helium.desktop <<<'[Desktop Entry]'

    stub "$stubs" findmnt <<'STUB'
case $* in
    *"-no SOURCE /boot"*) printf '/dev/nvme0n1p1\n' ;;
    *"-no FSTYPE /boot"*) printf 'vfat\n' ;;
    *"-no SOURCE /"*) printf '/dev/mapper/root\n' ;;
esac
STUB
    stub "$stubs" lsblk <<'STUB'
case $* in
    *"LABEL"*"PARTUUID"*)
        printf 'NAME="nvme0n1p1" LABEL="OTTER-ESP" FSTYPE="vfat" PARTUUID="11111111-2222-3333-4444-555555555555"\n'
        printf 'NAME="nvme0n1p2" LABEL="" FSTYPE="crypto_LUKS" PARTUUID="22222222-3333-4444-5555-666666666666"\n'
        printf 'NAME="nvme0n1p3" LABEL="OTTERISO" FSTYPE="vfat" PARTUUID="33333333-4444-5555-6666-777777777777"\n'
        ;;
    *"/dev/mapper/root"*) printf 'NAME="root" TYPE="crypt" FSTYPE="ext4" PKNAME="nvme0n1p2"\n' ;;
    *"/dev/nvme0n1p2"*) printf 'NAME="nvme0n1p2" TYPE="part" FSTYPE="crypto_LUKS" PKNAME="nvme0n1"\n' ;;
esac
STUB
    stub "$stubs" pacman <<'STUB'
case $1 in
    -Q)
        case $2 in
            otter-client) printf 'otter-client 0.1.0-5\n' ;;
            otter-release) printf 'otter-release 0.1.0-4\n' ;;
            firefox | chromium | zed | proton-vpn-gtk-app) printf '%s 1.0-1\n' "$2" ;;
            *) exit 1 ;;
        esac
        ;;
esac
STUB
    stub "$stubs" systemctl <<'STUB'
case "$1 $2" in
    "is-enabled serial-getty@ttyS0") printf 'disabled\n'; exit 1 ;;
    "is-active holt.service") printf 'inactive\n'; exit 3 ;;
esac
STUB
    stub "$stubs" cryptsetup <<'STUB'
printf 'LUKS header information\nVersion:       2\nCipher name:   aes\n'
STUB
    stub "$stubs" lsinitcpio <<'STUB'
printf 'usr/share/kbd/keymaps/i386/qwerty/us.map.gz\netc/vconsole.conf\n'
STUB
    stub "$stubs" tailscale <<'STUB'
printf '{"BackendState":"Running","Self":{"DNSName":"otter-client.tailnet-name.ts.net."},"Peer":[]}\n'
STUB
    # otter-power's schema 1 object (#124/AGEN-59). A server has no battery
    # object at all, which is its "no battery logic" promise.
    stub "$stubs" otter-power <<'STUB'
# otter-power's schema 1 object (#124/AGEN-59). `wanted` is what the rule asks
# for, `manual` a deliberate choice, `auto` whether the AC rule is on at all.
wanted=${POWER_WANTED-${POWER_PROFILE:-balanced}}
[[ $wanted == null ]] && wanted_json=null || wanted_json="\"$wanted\""
manual=${POWER_MANUAL:-null}
[[ $manual == null ]] && manual_json=null || manual_json="\"$manual\""
printf '{"schema":1,"role":"%s","driver":"%s","installed":true,"profile":"%s","wanted":%s,"dbus_profile":"%s","available":["balanced","power-saver","performance"],"auto":%s,"manual":%s,"reason":"%s","power_supply":%s}\n' \
    "${POWER_ROLE:-client}" "${POWER_DRIVER:-power-profiles-daemon}" "${POWER_PROFILE:-balanced}" \
    "$wanted_json" "${POWER_DBUS:-${POWER_PROFILE:-balanced}}" \
    "${POWER_AUTO:-true}" "$manual_json" \
    "${POWER_REASON:-the rule is in force}" "${POWER_SUPPLY:-{\"ac\":true,\"battery\":false}}"
exit "${POWER_RC:-0}"
STUB
    stub "$stubs" podman <<'STUB'
exit 1
STUB
}

root=$tmp/client
stubs=$tmp/client-stubs
mk_client "$root" "$stubs"
out=$(verify "$root" "$stubs")
rc=$?
expect_rc "client: a machine that meets every claim exits 0" 0 "$rc"
expect_in "client: the role line names the package" "PASS role        client on otter-client, otter-client 0.1.0-5" "$out"
expect_in "client: the release files agree" "PASS identity" "$out"
expect_in "client: a LUKS2 root is PASS" "PASS encryption  root is LUKS2 on /dev/nvme0n1p2" "$out"
expect_in "client: one entry, its files on the ESP, no stale loader, the ISO bootable" "PASS bootchain" "$out"
expect_in "client: one keyboard layout in all three places" "PASS keymap" "$out"
expect_in "client: the locale is generated" "PASS locale" "$out"
expect_in "client: a client has no serial console" "PASS serial" "$out"
expect_in "client: the tailnet is joined" "PASS tailnet" "$out"
expect_in "client: pairing is the server's, so SKIP" "SKIP pairing" "$out"
expect_in "client: the kit is the server's, so SKIP" "SKIP kit" "$out"
expect_in "client: every default item is installed" "PASS apps" "$out"
expect_in "client: the power profile matches the role" "PASS power" "$out"
expect_in "client: the summary counts all of them" "10 passed, 0 failed, 2 skipped" "$out"

# --- the machine as it is today: the truth is not all green ----------------
#
# What this check exists for: an installed client whose os-release is the live
# medium's, whose root is not encrypted, whose desktop has no keyboard layout,
# whose cmdline still starts a serial getty, and which is logged out of its
# tailnet. Every one of those is a FAIL with the sentence that says why, and the
# exit code is 1 - a report that passed here would be worthless.
# The client's initramfs after mkinitcpio 42: the keymap is compiled to
# /keymap.bin instead of the maps being copied in. The same fixture machine has
# to stay a PASS, or every ISO whose target installs mkinitcpio 42 reports a
# keymap FAIL on a machine that is correct.
root=$tmp/client42
stubs=$tmp/client42-stubs
mk_client "$root" "$stubs"
stub "$stubs" lsinitcpio <<'STUB'
printf '/keymap.bin\nkeymap.utf8\nearly_cpio\nkernel/x86/boot/vmlinuz\n'
STUB
out=$(verify "$root" "$stubs")
rc=$?
expect_rc "client on mkinitcpio 42: the same machine still exits 0" 0 "$rc"
expect_in "client on mkinitcpio 42: the compiled keymap is a keymap" "PASS keymap" "$out"

# A machine that also boots another system: that OS's entry sits in the same
# menu and names its own root=, and a check that counts every such entry reports
# two Otter entries on a machine that is correct. The reinstall walk's client had
# exactly this shape (otter.conf beside other-os.conf).
root=$tmp/dual
stubs=$tmp/dual-stubs
mk_client "$root" "$stubs"
one_file "$root" /boot/loader/entries/other-os.conf <<'EOF'
title   Another OS
linux   /EFI/other/vmlinuz-linux
initrd  /EFI/other/initramfs-linux.img
options root=PARTUUID=44444444-5555-6666-7777-888888888888 rw
EOF
out=$(verify "$root" "$stubs")
rc=$?
expect_rc "dual boot: another system's entry does not fail the report" 0 "$rc"
expect_in "dual boot: one Otter entry is still one Otter entry" "PASS bootchain" "$out"

# The rule still has to catch a second Otter entry that was renamed: it is ours
# by where its kernel lives, not only by its file name.
root=$tmp/renamed
stubs=$tmp/renamed-stubs
mk_client "$root" "$stubs"
one_file "$root" /boot/loader/entries/second-otter.conf <<'EOF'
title   Otter again
linux   /EFI/otter/215ed8c7-ab63-40db-bc34-a0d6e8c74af3/vmlinuz-linux-cachyos
initrd  /EFI/otter/215ed8c7-ab63-40db-bc34-a0d6e8c74af3/initramfs-linux-cachyos.img
options root=UUID=aaaa rw
EOF
out=$(verify "$root" "$stubs")
rc=$?
expect_rc "renamed: a second entry whose kernel is ours still fails" 1 "$rc"
expect_in "renamed: both entries are named" "2 Otter entries" "$out"

root=$tmp/today
stubs=$tmp/today-stubs
mk_client "$root" "$stubs"
one_file "$root" /etc/os-release <<'EOF'
NAME="Otter"
PRETTY_NAME="Otter 0.1.0 (live)"
ID=otter
VERSION="0.1.0 (v0.1 live image)"
VERSION_ID="0.1.0"
EOF
rm -f "$root/etc/xdg/kxkbrc"
one_file "$root" /proc/cmdline <<<'root=UUID=d7d371e9 rw console=tty0 console=ttyS0,115200n8'
stub "$stubs" findmnt <<'STUB'
case $* in
    *"-no SOURCE /boot"*) printf '/dev/nvme0n1p1\n' ;;
    *"-no FSTYPE /boot"*) printf 'vfat\n' ;;
    *"-no SOURCE /"*) printf '/dev/nvme0n1p4\n' ;;
esac
STUB
stub "$stubs" lsblk <<'STUB'
case $* in
    *"LABEL"*"PARTUUID"*)
        printf 'NAME="nvme0n1p3" LABEL="OTTERISO" FSTYPE="vfat" PARTUUID="33333333-4444-5555-6666-777777777777"\n'
        ;;
    *"/dev/nvme0n1p4"*) printf 'NAME="nvme0n1p4" TYPE="part" FSTYPE="ext4" LABEL="otter-root" PKNAME="nvme0n1"\n' ;;
esac
STUB
stub "$stubs" tailscale <<'STUB'
printf '{"BackendState":"NeedsLogin","Self":{"DNSName":""},"Peer":[]}\n'
STUB
stub "$stubs" lsinitcpio <<'STUB'
printf 'usr/lib/modules/7.3.7-2-cachyos/vmlinuz\n'
STUB
dotfile=$root/boot/loader/entries/otter-d1fb1f0d.conf
mv "$root/boot/loader/entries/otter.conf" "$dotfile"
# Today's ESP still carries the hand-built rescue kernel and Limine.
one_file "$root" /boot/limine.conf <<<'/Omarchy'
one_file "$root" /boot/EFI/otter-prep/shrink.sh <<<'#!/bin/bash'
one_file "$root" /boot/EFI/limine/limine_x64.efi <<<'efi'
out=$(verify "$root" "$stubs")
rc=$?
expect_rc "today: a machine that misses five claims exits 1" 1 "$rc"
expect_in "today: the live identity is named" "PASS" "PASS role"
expect_in "today: os-release says it is a live medium" "still identifies this machine as the live medium" "$out"
expect_in "today: an unencrypted client root FAILs" "root /dev/nvme0n1p4 is not a LUKS2 container" "$out"
expect_in "today: the desktop keyboard is unset" "the desktop layout is unset" "$out"
expect_in "today: the client's serial console FAILs" "still carries console=ttyS0" "$out"
expect_in "today: no tailnet FAILs" "this node is not on a tailnet" "$out"
expect_in "today: the leftover Limine is named" "the ESP still carries" "$out"
expect_in "today: the failures are summarised" "4 passed, 6 failed, 2 skipped" "$out"

# --- a LUKS1 root is not this milestone's encryption -----------------------
root=$tmp/luks1
stubs=$tmp/luks1-stubs
mk_client "$root" "$stubs"
stub "$stubs" cryptsetup <<'STUB'
printf 'LUKS header information\nVersion:       1\n'
STUB
out=$(verify "$root" "$stubs" --check encryption)
expect_rc "luks1: the check alone exits 1" 1 $?
expect_in "luks1: the version is named" "root is LUKS1 on /dev/nvme0n1p2: this milestone requires LUKS2" "$out"

# A LUKS version that cannot be read is still an encrypted root: the check
# exists to catch a plain filesystem, and it caught nothing.
root=$tmp/luksunknown
stubs=$tmp/luksunknown-stubs
mk_client "$root" "$stubs"
rm -f "$stubs/cryptsetup"
out=$(verify "$root" "$stubs" --check encryption)
expect_rc "luks-unknown: an unreadable header still passes the encryption claim" 0 $?
expect_in "luks-unknown: and names the gap" "its LUKS version was not read" "$out"

# --- the power policy is graded on its fields, not its exit code ----------
#
# A first boot legitimately reports exit 1 while the rule settles: the fields are
# what matter, and the reason goes into the sentence instead of a FAIL.
root=$tmp/power
stubs=$tmp/power-stubs
mk_client "$root" "$stubs"
out=$(POWER_DBUS=performance verify "$root" "$stubs" --check power)
expect_rc "power: the applet disagreeing with the console exits 1" 1 $?
expect_in "power: and names both answers" "the console reports 'balanced' and the desktop applet shows 'performance'" "$out"

out=$(POWER_DRIVER=tlp verify "$root" "$stubs" --check power)
expect_rc "power: a second power daemon exits 1" 1 $?
expect_in "power: and names it" "driven by 'tlp'" "$out"

out=$(POWER_RC=1 POWER_REASON="the rule has not been applied yet" verify "$root" "$stubs" --check power)
expect_rc "power: a degraded command whose fields agree is a PASS" 0 $?
expect_in "power: carrying otter-power's own reason" "reports degraded until it settles: the rule has not been applied yet" "$out"

out=$(POWER_PROFILE=null POWER_WANTED=balanced verify "$root" "$stubs" --check power)
expect_rc "power: no active profile exits 1" 1 $?
expect_in "power: and names the missing piece" "powerprofilesctl cannot see it" "$out"

# A chosen profile is not a broken one: a manual override and a rule turned off
# on purpose both pass, and each says which it was.
out=$(POWER_PROFILE=performance POWER_WANTED=performance POWER_MANUAL=performance POWER_AUTO=false verify "$root" "$stubs" --check power)
expect_rc "power: a manual override passes" 0 $?
expect_in "power: and is named as a choice" "set by hand (otter-power set)" "$out"

out=$(POWER_AUTO=false POWER_WANTED=null verify "$root" "$stubs" --check power)
expect_rc "power: the rule turned off on purpose passes" 0 $?
expect_in "power: and says so" "the AC rule is off on purpose" "$out"

out=$(POWER_AUTO=true POWER_WANTED=null verify "$root" "$stubs" --check power)
expect_rc "power: a rule that wants nothing explains nothing, so it fails" 1 $?
expect_in "power: and names the gap" "neither a role default nor a choice explains the profile" "$out"

out=$(POWER_PROFILE=performance POWER_WANTED=balanced verify "$root" "$stubs" --check power)
expect_rc "power: a rule that has not taken exits 1" 1 $?
expect_in "power: and names both sides" "the rule asks for 'balanced' and the daemon shows 'performance'" "$out"

out=$(POWER_ROLE=server POWER_PROFILE=power-saver POWER_WANTED=power-saver POWER_MANUAL=power-saver POWER_AUTO=false POWER_SUPPLY=null verify "$root" "$stubs" --check power)
expect_rc "server: a manual override on a server passes" 0 $?
expect_in "server: and is named" "set by hand" "$out"

# --- a server is graded on its own claims --------------------------------
#
# Encryption is deliberately SKIP, apps are SKIP, and the kit and pairing are
# the two checks that only mean anything there.
root=$tmp/server
stubs=$tmp/server-stubs
mk_client "$root" "$stubs"
one_file "$root" /etc/otter/host.conf <<'EOF'
OTTER_ROLE="server"
OTTER_HOSTNAME="otter"
OTTER_ADMIN_USER="otter"
EOF
one_file "$root" /proc/cmdline <<<'root=/dev/sda2 rw console=tty0 console=ttyS0,115200n8'
one_file "$root" /etc/otter/holt.conf <<<'OTTER_HOLT_IMAGE="otter-holt:local"'
stub "$stubs" pacman <<'STUB'
case $1 in
    -Q)
        case $2 in
            otter-holt) printf 'otter-holt 0.1.0-6\n' ;;
            otter-release) printf 'otter-release 0.1.0-4\n' ;;
            *) exit 1 ;;
        esac
        ;;
esac
STUB
stub "$stubs" systemctl <<'STUB'
case "$1 $2" in
    "is-enabled serial-getty@ttyS0") printf 'enabled\n'; exit 0 ;;
    "is-active holt.service") printf 'active\n'; exit 0 ;;
esac
STUB
stub "$stubs" otter-pair <<'STUB'
printf 'paired as otter (device_01M9) · kit running · reachable at otter.tailnet-name.ts.net\n'
exit 0
STUB
stub "$stubs" podman <<'STUB'
exit 0
STUB
out=$(POWER_ROLE=server POWER_PROFILE=performance POWER_SUPPLY=null verify "$root" "$stubs")
rc=$?
expect_rc "server: a healthy server exits 0" 0 "$rc"
expect_in "server: a server's root is deliberately unencrypted" "SKIP encryption" "$out"
expect_in "server: the serial console is the way in" "PASS serial" "$out"
expect_in "server: the kit is active with its image" "PASS kit" "$out"
expect_in "server: pairing is proven" "PASS pairing" "$out"
expect_in "server: the default app set is a client's" "SKIP apps" "$out"
expect_in "server: the server's default profile is performance" "PASS power" "$out"

# A client's default profile on a server is a FAIL: one role, one default.
out=$(POWER_ROLE=server POWER_PROFILE=balanced POWER_WANTED=balanced POWER_SUPPLY=null verify "$root" "$stubs" --check power)
expect_rc "server: a client profile rule on a server exits 1" 1 $?
expect_in "server: and names the default it expects" "this server's default is performance" "$out"

out=$(POWER_ROLE=server POWER_PROFILE=performance POWER_SUPPLY='{"battery":true}' verify "$root" "$stubs" --check power)
expect_rc "server: a battery on a server exits 1" 1 $?
expect_in "server: and says why it matters" "a mains-powered box has no battery logic" "$out"

# A server whose kit is down is not healthy, and says which part failed.
stub "$stubs" systemctl <<'STUB'
case "$1 $2" in
    "is-enabled serial-getty@ttyS0") printf 'enabled\n'; exit 0 ;;
    "is-active holt.service") printf 'failed\n'; exit 1 ;;
esac
STUB
out=$(verify "$root" "$stubs" --check kit)
expect_rc "server: a failed kit exits 1" 1 $?
expect_in "server: and names the service state" "holt.service is failed, not active" "$out"

# --- the way in is one command, and its interface is stable ---------------
out=$(bash "$prog" --list 2>&1)
expect_in "interface: --list names every check" "bootchain" "$out"
expect_eq "interface: --list is the check order" \
    "role identity encryption bootchain keymap locale serial tailnet pairing kit apps power" \
    "$(printf '%s ' $out | sed 's/ $//')"
out=$(verify "$tmp/client" "$tmp/client-stubs" --check nope)
expect_rc "interface: an unknown check is a usage error" 2 $?
expect_in "interface: and says what the names are" "try --list" "$out"
out=$(verify "$tmp/client" "$tmp/client-stubs" --check keymap)
expect_rc "interface: one check exits on its own verdict" 0 $?
expect_eq "interface: one check prints one line" 1 "$(grep -c '^PASS\|^FAIL\|^SKIP' <<<"$out")"

printf '\n%s: %d passed, %d failed\n' "$(basename "$0")" "$pass" "$fail"
((fail == 0))
