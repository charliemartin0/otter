#!/usr/bin/env bash
# The launcher's order, proven without a GPU.
#
# The bug this covers: on a live boot the window never appeared. cage asked
# libseat for a seat, libseat had neither a seatd socket nor a logind session,
# and it exited before it opened a DRM device at all - so the GPU lines above it
# on the console (a nouveau DisplayPort link that would not train, a second
# device whose init failed) were never the cause. The launcher now makes a seat
# exist, waits briefly for a card, and tells wlroots which card to use: the one
# the kernel console is drawn on, because that is the display a person can see.
#
# A live medium is the one thing this device cannot be, so the launcher takes its
# paths from the environment and this runs the real file against a fixture tree:
# a /sys, a /dev/dri, a seatd socket and a cage that fails on request. Every case
# below asserts on what the launcher did - which card cage was given, in which
# order, and what was printed when the window could not run.
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
launcher=$here/../files/otter-live-gui
unit=$here/../files/otter-gui.service
pkgbuild=$here/../PKGBUILD
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

failures=0
ok() { printf 'ok   %s\n' "$*"; }
bad() {
    printf 'FAIL %s\n' "$*"
    failures=$((failures + 1))
}
check() {
    local what=$1
    shift
    if "$@"; then ok "$what"; else bad "$what"; fi
}

# --- the fixture -----------------------------------------------------------

# case_dir <name>: a fresh root with the stubs this launcher calls.
case_dir() {
    local dir=$work/$1
    mkdir -p "$dir"/sys/class/drm "$dir"/sys/class/graphics "$dir"/sys/devices \
        "$dir"/dri "$dir"/bin "$dir"/runtime
    cat >"$dir"/bin/cage <<'STUB'
#!/usr/bin/env bash
printf 'cage dev=%s args=%s\n' "${WLR_DRM_DEVICES:-unset}" "$*" >>"$CASE_LOG"
plan=$CASE_PLAN
code=0
if [[ -s $plan ]]; then
    code=$(head -n1 "$plan")
    tail -n +2 "$plan" >"$plan.next"
    mv "$plan.next" "$plan"
fi
exit "$code"
STUB
    cat >"$dir"/bin/systemctl <<'STUB'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >>"$CASE_LOG"
STUB
    cat >"$dir"/bin/otter-installer <<'STUB'
#!/usr/bin/env bash
printf 'console installer\n'
exit "${CASE_INSTALLER_STATUS:-0}"
STUB
    chmod +x "$dir"/bin/*
    : >"$dir"/cage-plan
    : >"$dir"/launcher.log
    : >"$dir"/input
    printf '%s\n' "$dir"
}

# add_card <case> <cardN> <device> <driver> [boot_vga]
add_card() {
    local dir=$1 card=$2 device=$3 driver=$4 boot_vga=${5:-0}
    mkdir -p "$dir/sys/devices/$device" "$dir/sys/bus/$driver"
    ln -sfn "$dir/sys/bus/$driver" "$dir/sys/devices/$device/driver"
    printf '%s\n' "$boot_vga" >"$dir/sys/devices/$device/boot_vga"
    mkdir -p "$dir/sys/class/drm/$card"
    ln -sfn "$dir/sys/devices/$device" "$dir/sys/class/drm/$card/device"
    : >"$dir/dri/$card"
}

add_connector() {
    local dir=$1 card=$2 connector=$3 status=$4
    mkdir -p "$dir/sys/class/drm/$card-$connector"
    printf '%s\n' "$status" >"$dir/sys/class/drm/$card-$connector/status"
}

# set_console_card <case> <device>: the kernel console (fb0) is on this device.
set_console_card() {
    local dir=$1 device=$2
    mkdir -p "$dir/sys/class/graphics/fb0"
    ln -sfn "$dir/sys/devices/$device" "$dir/sys/class/graphics/fb0/device"
}

# run_launcher <case> [extra env...]: the real launcher, hermetic, on the fixture.
run_launcher() {
    local dir=$1
    shift
    env -i \
        HOME="$dir" \
        PATH="$dir/bin:/usr/bin:/bin" \
        XDG_RUNTIME_DIR="$dir/runtime" \
        CASE_LOG="$dir/launcher.log" \
        CASE_PLAN="$dir/cage-plan" \
        OTTER_GUI_SYSFS="$dir/sys" \
        OTTER_GUI_DRM="$dir/dri" \
        OTTER_GUI_SEATD_SOCKET="$dir/seatd.sock" \
        OTTER_GUI_SEAT_WAIT_TICKS=2 \
        OTTER_GUI_DRM_WAIT_TICKS=3 \
        "$@" \
        bash "$launcher" <"$dir/input" >"$dir/out" 2>&1
    # The success path ends in an interactive shell, so the status is the shell's,
    # not the launcher's; every assertion below reads the log or the output.
    return 0
}

has() {
    local dir=$1 needle=$2
    grep -Fq -- "$needle" "$dir/out"
}
hasnt() {
    local dir=$1 needle=$2
    ! grep -Fq -- "$needle" "$dir/out"
}
cage_calls() { grep -c '^cage ' "$1/launcher.log"; }
cage_devs() { grep '^cage ' "$1/launcher.log" | sed -e 's/^cage dev=//' -e 's/ args=.*//'; }

# The sentence the console fallback is: the same one on every path.
fallback_sentence='Falling back to the console installer on this console.'

# A real unix socket, without needing a socket tool: systemd-socket-activate
# creates and listens on one, which is what libseat checks for.
with_socket() {
    local path=$1 activator='' candidate
    # Not a tool a distro guarantees on PATH: on Arch it is in /usr/sbin, which a
    # build user's PATH may not carry.
    for candidate in "$(command -v systemd-socket-activate 2>/dev/null)" \
        /usr/sbin/systemd-socket-activate /usr/bin/systemd-socket-activate; do
        if [[ -x $candidate ]]; then
            activator=$candidate
            break
        fi
    done
    [[ -n $activator ]] || return 1
    "$activator" --listen="$path" /bin/sleep 60 >/dev/null 2>&1 &
    SOCKET_PID=$!
    local tick
    for ((tick = 0; tick < 30; tick++)); do
        [[ -S $path ]] && return 0
        sleep 0.1
    done
    return 1
}
stop_socket() {
    [[ -n ${SOCKET_PID:-} ]] && kill "$SOCKET_PID" 2>/dev/null
    SOCKET_PID=''
}

# --- the cases -------------------------------------------------------------

# 1. The 3090 shape: the console is on the firmware framebuffer, the discrete
#    card is boot_vga with a connector whose link never trained, and a second
#    card is present with a monitor on it. The window goes to the card that is
#    actually drawing the text, not to boot_vga.
dir=$(case_dir console-framebuffer)
add_card "$dir" card0 nvidia0 nouveau 1
add_connector "$dir" card0 DP-1 connected
add_card "$dir" card1 amdgpu0 amdgpu 0
add_connector "$dir" card1 HDMI-A-1 connected
add_card "$dir" card2 simpledrm0 simpledrm 0
set_console_card "$dir" simpledrm0
: >"$dir/seatd.sock" # not a socket: this case is about the display order
run_launcher "$dir"
check 'console framebuffer: the window went to the console card, not boot_vga' \
    test "$(cage_devs "$dir")" = "$dir/dri/card2"
check 'console framebuffer: one attempt only' test "$(cage_calls "$dir")" = 1
check 'console framebuffer: no fallback when cage ran' \
    bash -c '! grep -Fq "$0" "$1"' "$fallback_sentence" "$dir/out"

# 2. A seat: seatd is up, and the launcher says so instead of leaving the journal
#    to name a GPU. cage is never started without one.
dir=$(case_dir seat-present)
add_card "$dir" card0 i9150 i915 1
add_connector "$dir" card0 eDP-1 connected
set_console_card "$dir" i9150
if with_socket "$dir/seatd.sock"; then
    run_launcher "$dir"
    check 'seat: a live seatd socket is reported' has "$dir" "seatd is up at $dir/seatd.sock"
    check 'seat: the window still started' test "$(cage_calls "$dir")" = 1
    stop_socket
else
    bad 'seat: systemd-socket-activate is missing, so the socket case could not run'
fi

# 3. No seatd: the launcher starts the daemon, and says what libseat is left with
#    when it cannot. This is the state the failing live boot was in.
dir=$(case_dir seat-missing)
add_card "$dir" card0 i9150 i915 1
add_connector "$dir" card0 eDP-1 connected
set_console_card "$dir" i9150
run_launcher "$dir"
check 'seat: the missing seatd is named' has "$dir" "no seatd at $dir/seatd.sock"
check 'seat: libseat can only try a logind session' has "$dir" 'libseat can only try a logind session'
check 'seat: the daemon is started for a hand-run' \
    grep -Fq 'systemctl start seatd.service' "$dir/launcher.log"
check 'seat: the window still started' test "$(cage_calls "$dir")" = 1

# 4. A card that cannot modeset does not take the working one with it: cage exits
#    non-zero on the console card, and the next card is tried. No fallback.
dir=$(case_dir retry)
add_card "$dir" card0 nouveau0 nouveau 1
add_connector "$dir" card0 DP-1 connected
add_card "$dir" card1 simpledrm0 simpledrm 0
set_console_card "$dir" simpledrm0
printf '1\n0\n' >"$dir/cage-plan"
run_launcher "$dir"
check 'retry: two attempts, in order' test "$(cage_devs "$dir" | tr '\n' ' ')" = "$dir/dri/card1 $dir/dri/card0 "
check 'retry: the failure names the card' has "$dir" "cage exit 1 on $dir/dri/card1"
check 'retry: a working second card means no fallback' \
    bash -c '! grep -Fq "$0" "$1"' "$fallback_sentence" "$dir/out"

# 5. Every card refuses: the console fallback, with the sentence unchanged, and
#    the console installer actually runs.
dir=$(case_dir all-fail)
add_card "$dir" card0 nouveau0 nouveau 1
add_connector "$dir" card0 DP-1 connected
add_card "$dir" card1 amdgpu0 amdgpu 0
add_connector "$dir" card1 HDMI-A-1 disconnected
printf '1\n1\n' >"$dir/cage-plan"
run_launcher "$dir"
check 'fallback: the window failure is what was printed' \
    has "$dir" 'the window could not run (cage exit 1).'
check 'fallback: the sentence is unchanged' has "$dir" "$fallback_sentence"
check 'fallback: the console installer took over' has "$dir" 'console installer'
check 'fallback: an exit leaves a root shell on tty1' has "$dir" 'You are in a root shell on the live ISO.'
check 'fallback: every card was tried' test "$(cage_calls "$dir")" = 2

# 6. No DRM device at all: wait briefly for one, then fall back with the same
#    sentence. A machine whose driver never publishes a card still installs.
dir=$(case_dir no-device)
set_console_card "$dir" nothing0
run_launcher "$dir"
check 'no device: it waited and said so' has "$dir" 'no display device appeared in'
check 'no device: the sentence is unchanged' has "$dir" "$fallback_sentence"
check 'no device: cage was never called' test "$(cage_calls "$dir")" = 0
check 'no device: the console installer took over' has "$dir" 'console installer'
check 'no device: an exit leaves a root shell on tty1' has "$dir" 'You are in a root shell on the live ISO.'

dir=$(case_dir console-fails)
printf 'echo shell-ready\nexit\n' >"$dir/input"
run_launcher "$dir" CASE_INSTALLER_STATUS=7
check 'console failure: status is reported' has "$dir" 'console installer exited with status 7'
check 'console failure: the shell accepts commands' has "$dir" 'shell-ready'

# 7. A framebuffer with no connectors is still the display when it is the
#    console, and simpledrm is not filtered out for having no render node.
dir=$(case_dir simpledrm-only)
add_card "$dir" card0 simpledrm0 simpledrm 0
set_console_card "$dir" simpledrm0
run_launcher "$dir"
check 'simpledrm: the only card is used' test "$(cage_devs "$dir")" = "$dir/dri/card0"

# 8. The properties the fix rests on, in the files that carry them: the window
#    still yields tty1 to the console at `otter.gui=0`, and the seat is a
#    dependency and a want, not something a person has to start.
check 'unit: otter.gui=0 still skips the window' \
    grep -Fq 'ConditionKernelCommandLine=!otter.gui=0' "$unit"
check 'unit: the unit wants seatd' grep -Fq 'Wants=seatd.service' "$unit"
check 'unit: the unit starts after seatd' grep -q '^After=.*seatd.service' "$unit"
check 'package: seatd is a dependency' grep -q "'seatd'" "$pkgbuild"
check 'package: the launcher test runs in check()' \
    grep -Fq 'tests/launcher-test.sh' "$pkgbuild"

# --- the verdict -----------------------------------------------------------

if ((failures > 0)); then
    printf '\n%d launcher check(s) failed\n' "$failures"
    exit 1
fi
printf '\nall launcher checks passed\n'
