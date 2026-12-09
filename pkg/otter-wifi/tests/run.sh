#!/usr/bin/env bash
# pkg/otter-wifi's tests: the console flow, proven without a radio.
#
# makepkg must not touch a network, a radio or /etc, so every command the
# script talks to is a stub on a temporary PATH (the same shape otter-apps and
# otter-holt tests use). What has to be true here, and what a VM cannot check
# cheaply, is:
#
#   * the passphrase never reaches argv, stdout, stderr or any file but the
#     0600 NetworkManager keyfile;
#   * a refused passphrase is named, not echoed, and the bad profile is dropped;
#   * the scan parse survives duplicate SSIDs, a ':' inside an SSID and an
#     empty list;
#   * `ensure` on a machine that already has a link asks nothing;
#   * a hidden network is reachable by typing its name.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
script=$here/../otter-wifi
tmp=$(mktemp -d)
pass=0
fail=0

cleanup() { rm -rf -- "$tmp"; }
trap cleanup EXIT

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

# --- the stubs --------------------------------------------------------------
#
# One stub per command the script runs. Each reads its behaviour from files in
# $state, so a test says "the radio is up" or "activation fails" by writing one
# file, and the argv every call received is appended to $state/argv.log.

state=$tmp/state
stub_bin=$tmp/bin
mkdir -p "$state" "$stub_bin"

cat >"$stub_bin/nmcli" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STATE/argv.log"
case "$*" in
    *"device status"*)
        [[ -e $STATE/no_device ]] && exit 0
        if [[ $* == *DEVICE,TYPE,STATE* ]]; then
            [[ -e $STATE/connected ]] && echo "wlan0:wifi:connected" || echo "wlan0:wifi:disconnected"
        else
            echo "wlan0:wifi"
        fi
        ;;
    *"device show"*)
        [[ -e $STATE/connected ]] && echo "GENERAL.CONNECTION:home"
        ;;
    *"wifi list"*)
        [[ -e $STATE/scan_empty ]] && exit 0
        cat "$STATE/scan.txt" 2>/dev/null || true
        ;;
    *"connection delete"*)
        rm -f -- "$OTTER_WIFI_NM_DIR"/*.nmconnection 2>/dev/null || true
        ;;
    *"connection up"*)
        if [[ -e $STATE/up_fails ]]; then
            echo "Error: Connection activation failed." >&2
            exit 4
        fi
        touch "$STATE/connected"
        ;;
esac
exit 0
STUB
chmod +x "$stub_bin/nmcli"

cat >"$stub_bin/ip" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "ip $*" >>"$STATE/argv.log"
[[ -e $STATE/route ]] || exit 0
echo "default via 10.0.2.2 dev wlan0 proto dhcp metric 600"
STUB
chmod +x "$stub_bin/ip"

cat >"$stub_bin/getent" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "getent $*" >>"$STATE/argv.log"
[[ -e $STATE/dns ]] || exit 1
echo "1.2.3.4  STREAM archlinux.org"
STUB
chmod +x "$stub_bin/getent"

cat >"$stub_bin/journalctl" <<'STUB'
#!/usr/bin/env bash
cat "$STATE/journal.txt" 2>/dev/null || true
STUB
chmod +x "$stub_bin/journalctl"

# A fake /sys and a fake kernel log, so "this machine has no radio" is a fact
# of the test and not of the machine running it: OTTER_WIFI_SYSFS and
# OTTER_WIFI_KERNEL_LOG are the seams the script reads them through.
sysfs=$tmp/sysfs
reset_state() {
    rm -rf -- "$state" "$sysfs"
    mkdir -p -- "$state" "$sysfs/class/net/ens3" "$sysfs/bus/pci/devices" "$sysfs/bus/usb/devices"
    : >"$state/kernel.txt"
    printf 'home:WPA2:80\nhome:WPA2:70\ncafe\\:wifi:WPA2:55\nopen-net::40\n' >"$state/scan.txt"
}

# A wireless controller on the PCI bus: class 0x0280, which is what a card has
# before any firmware loads.
add_radio() {
    mkdir -p "$sysfs/bus/pci/devices/0000:00:14.3"
    printf '0x028000\n' >"$sysfs/bus/pci/devices/0000:00:14.3/class"
}

# kernel_says <line> -> one more line in this machine's kernel log.
kernel_says() { printf '%s\n' "$1" >>"$state/kernel.txt"; }

# run [args...] with input on stdin; sets $out and $rc
out=
rc=0
run() {
    local input=${INPUT-}
    out=$(printf '%s\n' "$input" |
        env PATH="$stub_bin:$PATH" STATE="$state" OTTER_WIFI_NM_DIR="$state/nm" \
            OTTER_WIFI_ATTEMPTS=${ATTEMPTS:-3} OTTER_WIFI_SYSFS="$sysfs" \
            OTTER_WIFI_KERNEL_LOG="$state/kernel.txt" bash "$script" "$@" 2>&1)
    rc=$?
}

# The 0600 keyfile is the only place the passphrase may live. Read it where a
# test is about the keyfile's content, never everywhere: "the passphrase is not
# printed" has to mean stdout and stderr only.
keyfile_text() {
    cat "$state"/nm/*.nmconnection 2>/dev/null || true
}

# --- status -----------------------------------------------------------------
reset_state
touch "$state/no_device"
run status
expect_eq "status: no device is a failure" 1 $rc
expect_in "status: no device names the cause" "no Wi-Fi device" "$out"
# The machine with a card but no driver or firmware is the one a person has to
# be told about in words they can act on: this IS the message Charlie's
# wireless-only desktop would print if its card did not bind.
expect_in "status: no device names the driver-or-firmware cause" "(driver or firmware missing)" "$out"

# --- the message names the blob, not two causes -----------------------------
# A card whose firmware never loads registers no interface, so this machine looks
# exactly like one with no card from nmcli's side, and the old message left the
# person to guess between a driver and a blob. The kernel asked for a named
# file: the package that ships it is the answer, and the blob's path says which.
reset_state
add_radio
touch "$state/no_device"
kernel_says 'iwlwifi 0000:00:14.3: Direct firmware load for iwlwifi-so-a0-gf-a0-89.ucode failed with error -2'
run status
expect_eq "no radio: a firmware card is still a failure" 1 $rc
expect_in "no radio: names the firmware cause" "its firmware will not load" "$out"
expect_in "no radio: names the blob the kernel asked for" "iwlwifi-so-a0-gf-a0-89.ucode" "$out"
expect_in "no radio: names the package that ships it" "linux-firmware-intel" "$out"
expect_in "no radio: and the command that fixes it" "pacman -S linux-firmware-intel" "$out"

# Every Wi-Fi family the server list carries maps to the package Arch ships it
# in, so the sentence is true for a card that is not an Intel one.
for case in 'ath10k/QCA6174/hw3.0/firmware-6.bin:linux-firmware-atheros' \
    'rtw89/rtw8852b_fw-1.bin:linux-firmware-realtek' \
    'brcm/brcmfmac43602-pcie.bin:linux-firmware-broadcom' \
    'mt76/mt7921/MT7921_ROM_PATCH.bin:linux-firmware-mediatek'; do
    blob=${case%%:*}
    pkg=${case##*:}
    reset_state
    add_radio
    touch "$state/no_device"
    kernel_says "kernel 0000:02:00.0: Direct firmware load for $blob failed with error -2"
    run status
    expect_in "no radio: $blob is named" "$blob" "$out"
    expect_in "no radio: $blob maps to $pkg" "$pkg" "$out"
done

# A card with no driver at all has no firmware failure in the log, and saying
# "install firmware" there would send the person to the wrong fix.
reset_state
add_radio
touch "$state/no_device"
run status
expect_eq "no radio: a card with no driver is a failure" 1 $rc
expect_in "no radio: names the unbound card" "no driver is bound to it" "$out"
expect_not_in "no radio: and does not blame firmware it never asked for" "pacman -S" "$out"

# A machine with no Wi-Fi card still has firmware failures in its log - a GPU,
# a Bluetooth radio - and blaming one of those for the missing network would be
# worse than the old wording.
reset_state
touch "$state/no_device"
kernel_says 'i915 0000:00:02.0: Direct firmware load for i915/kbl_dmc_ver1_04.bin failed with error -2'
run status
expect_in "no radio: another device's firmware failure is not blamed" "(driver or firmware missing)" "$out"
expect_not_in "no radio: and no package is offered" "pacman -S" "$out"

# --quiet stays silent on every one of those paths: the installer's gate reads
# the exit status and nothing else.
reset_state
add_radio
touch "$state/no_device"
kernel_says 'iwlwifi 0000:00:14.3: Direct firmware load for iwlwifi-so-a0-gf-a0-89.ucode failed with error -2'
run status --quiet
expect_eq "no radio --quiet: still a failure" 1 $rc
expect_eq "no radio --quiet: says nothing" "" "$out"

# A radio that is present but unassociated is a different fault, and must not
# be mistaken for the missing-driver one: the fix is "join a network", not
# "install firmware".
reset_state
touch "$state/connected"
run status
expect_eq "status: a radio with no link is a failure" 1 $rc
expect_in "status: and calls it a link problem" "no link" "$out"
expect_not_in "status: and does not blame the driver" "no wireless interface" "$out"

reset_state
touch "$state/route" "$state/dns" "$state/connected"
run status
expect_eq "status: a link with DNS is success" 0 $rc
expect_in "status: names the profile" "home" "$out"

reset_state
touch "$state/route" "$state/connected"
run status
expect_eq "status: a link without DNS is a failure" 1 $rc
expect_in "status: names DNS" "no name resolves" "$out"

# --- status --quiet ---------------------------------------------------------
# #135: the installer's live-network check passed `--quiet`, which the option
# parser rejected as an unknown argument, so the check failed on every machine
# - Wi-Fi or not. The flag has to be *accepted* (no "unknown argument"), silent,
# and still carry the answer in the exit status.
reset_state
touch "$state/no_device"
run status --quiet
expect_eq "status --quiet: no device is still a failure" 1 $rc
expect_eq "status --quiet: says nothing when it fails" "" "$out"
expect_not_in "status --quiet: is not an unknown argument" "unknown argument" "$out"

reset_state
touch "$state/route" "$state/dns" "$state/connected"
run status --quiet
expect_eq "status --quiet: a link with DNS is success" 0 $rc
expect_eq "status --quiet: says nothing when it succeeds" "" "$out"

# --- ensure on a machine that already has a link asks nothing ----------------
reset_state
touch "$state/route" "$state/dns" "$state/connected"
run ensure
expect_eq "ensure: an existing link exits 0" 0 $rc
expect_not_in "ensure: asks nothing when a link exists" "Network (number" "$out"
expect_not_in "ensure: does not scan when a link exists" "wifi list" "$(cat "$state/argv.log" 2>/dev/null || true)"

# --- connect, unattended, from a passphrase file ----------------------------
reset_state
printf 'correct-horse\n' >"$state/psk"
chmod 0600 "$state/psk"
touch "$state/route" "$state/dns"
run connect --ssid home --passphrase-file "$state/psk"
expect_eq "connect: a good passphrase exits 0" 0 $rc
expect_in "connect: says it connected" 'connected to "home"' "$out"
[[ -f $state/nm/home.nmconnection ]]
expect_eq "connect: the keyfile exists" 0 $?
expect_eq "connect: the keyfile is 0600" "600" "$(stat -c %a "$state/nm/home.nmconnection")"
expect_in "connect: the keyfile carries an autoconnecting infrastructure profile" "autoconnect=true" "$(keyfile_text)"
expect_in "connect: the keyfile is wpa-psk" "key-mgmt=wpa-psk" "$(keyfile_text)"

argvlog=$(cat "$state/argv.log")
expect_not_in "connect: the passphrase never reaches argv" "correct-horse" "$argvlog"
expect_in "connect: nmcli was asked to activate the profile" "connection up id home" "$argvlog"

# --- a refused passphrase is named, not echoed, and the profile is dropped ---
reset_state
printf 'wrong-passphrase-value\n' >"$state/psk"
chmod 0600 "$state/psk"
touch "$state/up_fails" "$state/route" "$state/dns"
printf 'supplicant: 4-Way Handshake failed\n' >"$state/journal.txt"
run connect --ssid home --passphrase-file "$state/psk"
expect_eq "bad psk: the attempt fails" 1 $rc
expect_in "bad psk: names the refusal" "refused" "$out"
expect_not_in "bad psk: never echoes the passphrase" "wrong-passphrase-value" "$out"
expect_not_in "bad psk: never puts it in argv" "wrong-passphrase-value" "$(cat "$state/argv.log")"
expect_in "bad psk: the bad profile is deleted" "connection delete id home" "$(cat "$state/argv.log")"
if [[ -e $state/nm/home.nmconnection ]]; then
    fail=$((fail + 1)); printf 'FAIL bad psk: the keyfile was left behind\n'
else
    pass=$((pass + 1))
fi

# --- a hidden network, typed by name ----------------------------------------
reset_state
printf 'secret-psk\n' >"$state/psk"
chmod 0600 "$state/psk"
touch "$state/route" "$state/dns"
run connect --ssid hidden-house --hidden yes --passphrase-file "$state/psk"
expect_eq "hidden: a typed name connects" 0 $rc
expect_in "hidden: the keyfile marks it hidden" "hidden=true" "$(keyfile_text)"
expect_not_in "hidden: the passphrase is not printed" "secret-psk" "$out"

# --- the interactive menu ---------------------------------------------------
reset_state
touch "$state/route" "$state/dns"
INPUT=$'1\nhomepass' ATTEMPTS=1 run connect
expect_eq "menu: Enter picks the listed network" 0 $rc
expect_in "menu: the list is numbered" "1) home" "$out"
expect_in "menu: duplicates are collapsed" "1) home" "$out"
expect_eq "menu: three networks, not four" "3" "$(printf '%s\n' "$out" | grep -cE '^   [0-9]+\) ')"
expect_in "menu: an SSID with a colon is listed whole" "cafe:wifi" "$out"
expect_in "menu: a passphrase was asked for with a per-call tag" "OTTER-WIFI-" "$out"

# --- an empty scan falls back to a typed name -------------------------------
reset_state
touch "$state/scan_empty" "$state/route" "$state/dns"
INPUT=$'typed-network\nsome-psk' ATTEMPTS=1 run connect
expect_eq "empty scan: a typed name still connects" 0 $rc
expect_in "empty scan: says the list is empty" "No network was found" "$out"
expect_in "empty scan: the typed name is marked hidden" "hidden=true" "$(keyfile_text)"

# --- a passphrase prompt turns echo off before it prints --------------------
# Under `script` the child gets a pty, which is what a console is and what the
# piped tests above are not: only then does the script call stty at all, and
# only with a pty can the order (echo off, then the prompt) be observed. The
# stub records every stty call, so nothing here touches a real terminal.
reset_state
touch "$state/route" "$state/dns"
cat >"$stub_bin/stty" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "stty $*" >>"$STATE/argv.log"
exit 0
STUB
chmod +x "$stub_bin/stty"
: >"$state/argv.log"
if command -v script >/dev/null 2>&1; then
    # Typed the way a console driver types it: the number first, then the
    # passphrase only once the product has printed its prompt. Feeding both at
    # once would test the pty's own echo, not ours.
    { printf '1\n'; sleep 3; printf 'homepass\n'; } |
        script -qec "env PATH='$stub_bin:$PATH' STATE='$state' OTTER_WIFI_NM_DIR='$state/nm' OTTER_WIFI_ATTEMPTS=1 bash '$script' connect" /dev/null \
            >"$state/pty.out" 2>&1
    expect_eq "secret prompt: echo is turned off exactly once" 1 "$(grep -cx 'stty -echo' "$state/argv.log")"
    expect_eq "secret prompt: echo is turned back on" 1 "$(grep -cx 'stty echo' "$state/argv.log")"
    expect_in "secret prompt: the tag is printed by the product" "OTTER-WIFI-" "$(cat "$state/pty.out")"
    expect_not_in "secret prompt: the passphrase is not in the pty transcript" "homepass" "$(cat "$state/pty.out")"
else
    printf 'note: no script(1) on this host, skipping the pty echo test\n'
fi

printf '%d passed, %d failed\n' "$pass" "$fail"
((fail == 0))
