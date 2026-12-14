# shellcheck shell=bash
# otter-installer: output, prompts and the little shared state.
#
# Sourced by /usr/bin/otter-installer. Prompts write to stderr; the answer
# lands in REPLY, which the caller reads immediately. They deliberately do
# *not* print the answer to stdout for `$(...)` to capture: a command
# substitution forks a child that inherits the installer's lock descriptor, so
# an abandoned prompt would leave a process holding the lock after the installer
# it belongs to was killed (found in a VM, 2026-12-06).

RUN_DIR=/run/otter
TARGET=/mnt

# The keyboard layout, in the one place the installer reads it. It goes to the
# console (vconsole.conf), the desktop (/etc/xdg/kxkbrc, and the X11 keymap the
# SDDM greeter reads) and the initramfs (the mkinitcpio keymap hook), because an
# encrypted root's passphrase is typed in the initramfs layout before any of the
# others exist. `choose_keyboard` (otter-installer) asks for it and defaults to
# the live session's own; nothing writes a layout of its own (otter#121 owns the
# encrypted boot path, CHA-172 the question, CHA-240 the wrong-layout report).
#
# live_keymap -> the layout this live session is typing on, or us.
#
# A person installing a laptop in Europe is typing on whatever layout the live
# ISO booted with, which is not necessarily the one the installed machine should
# have - but it is the only layout the installer can observe, it is what the
# person has already been typing on for the whole install, and it beats a
# constant. /etc/vconsole.conf is the file setlocalectl and the console read.
live_keymap() {
    local k= conf=${OTTER_VCONSOLE_CONF:-/etc/vconsole.conf}
    if [[ -r $conf ]]; then
        k=$(sed -nE 's/^[[:space:]]*KEYMAP="?([A-Za-z0-9_-]+)"?[[:space:]]*$/\1/p' \
            "$conf" | tail -n 1)
    fi
    printf '%s\n' "${k:-us}"
}

# keymap_exists <layout> -> 0 when this image carries that layout
#
# The list is `localectl list-keymaps` (systemd's own view; the target gets the
# keymaps from the same kbd package) and, where localectl cannot answer, the
# image's own keymap files. OTTER_KBD_DIR exists so the tests point it at a
# fixture instead of the live ISO's /usr/share/kbd.
keymap_exists() {
    local layout=$1 dir=${OTTER_KBD_DIR:-/usr/share/kbd/keymaps}
    [[ $layout =~ ^[A-Za-z0-9_+-]+$ ]] || return 1
    if command -v localectl >/dev/null 2>&1 &&
        localectl list-keymaps 2>/dev/null | grep -qxF -- "$layout"; then
        return 0
    fi
    [[ -d $dir ]] || return 1
    [[ -n $(find "$dir" -type f -name "$layout.map*" -print -quit 2>/dev/null) ]]
}

# list_keymaps -> one layout name per line, in the image's own order (nothing
# when localectl cannot answer, which is a live environment without systemd and
# never an ISO this installer runs on).
list_keymaps() {
    command -v localectl >/dev/null 2>&1 || return 0
    localectl list-keymaps 2>/dev/null || true
}

# validate_keymap <layout> -> die with the sentence when the image has none
#
# "The keyboard was wrong" with no way to find the right one is half of what
# CHA-240 reported; the command that lists them is in the message.
validate_keymap() {
    local layout=${1:-}
    [[ -n $layout ]] ||
        die "the keyboard layout cannot be empty: it is what the console, the desktop and the initramfs type with"
    keymap_exists "$layout" && return 0
    die "'$layout' is not a keyboard layout this image carries.
    'localectl list-keymaps' prints every one of them (us, uk, de, fr, ...), and
    the layout goes to the console, the desktop and the initramfs alike."
}

# The value every writer reads. OTTER_KEYBOARD_LAYOUT is a caller's answer (a
# harness, --keymap's environment twin); otherwise it is the live session's own.
KEYBOARD_LAYOUT=${OTTER_KEYBOARD_LAYOUT:-$(live_keymap)}

SHARE=/usr/share/otter/installer

REPLY=

if [[ -t 1 ]] && command -v tput >/dev/null 2>&1 && [[ ${TERM:-dumb} != dumb ]]; then
    B=$(tput bold 2>/dev/null || true)
    N=$(tput sgr0 2>/dev/null || true)
else
    B=
    N=
fi

say() { printf '%s\n' "$*"; }
info() { printf '  %s\n' "$*"; }
detail() { printf '    %s\n' "$*"; }
step() { printf '\n%s==> %s%s\n' "$B" "$*" "$N"; }
warn() { printf '  warning: %s\n' "$*" >&2; }

die() {
    printf '\notter-installer: %s\n' "$*" >&2
    exit 1
}

# ask <prompt> [default] -> REPLY
ask() {
    local prompt=$1 default=${2-} answer=
    if [[ -n $default ]]; then
        printf '%s [%s]: ' "$prompt" "$default" >&2
    else
        printf '%s: ' "$prompt" >&2
    fi
    IFS= read -r answer || die "input ended before the question was answered"
    REPLY=${answer:-$default}
}

# ask_secret <prompt> -> REPLY; never echoed, never logged.
#
# Echo goes off *before* the prompt is printed. `read -s` turns it off when it
# starts reading, which leaves a window in which bytes already on the line are
# echoed by the tty: an auth key typed at a serial console reached the
# transcript that way (measured in a VM, 2026-12-06).
ask_secret() {
    local prompt=$1 answer='' tty_off=0
    if [[ -t 0 ]] && stty -echo 2>/dev/null; then
        tty_off=1
    fi
    printf '%s' "$prompt" >&2
    if ! IFS= read -rs answer; then
        if ((tty_off)); then stty echo 2>/dev/null; fi
        die "input ended before the question was answered"
    fi
    if ((tty_off)); then
        stty echo 2>/dev/null
    fi
    printf '\n' >&2
    REPLY=$answer
}

# ask_yn <prompt> [y|n] -> 0 for yes
ask_yn() {
    local prompt=$1 default=${2:-n} answer="" hint
    if [[ $default == y ]]; then hint='[Y/n]'; else hint='[y/N]'; fi
    printf '%s %s: ' "$prompt" "$hint" >&2
    IFS= read -r answer || die "input ended before the question was answered"
    answer=${answer:-$default}
    [[ $answer == [Yy]* ]]
}

# ask_word <prompt> <word> -> 0 when the word was typed exactly
ask_word() {
    local prompt=$1 word=$2 answer=
    printf '%s: ' "$prompt" >&2
    IFS= read -r answer || die "input ended before the question was answered"
    [[ $answer == "$word" ]]
}

# The host name each role is offered at the prompt, and the one --auto takes.
default_hostname_for() {
    case $1 in
        server) printf 'otter' ;;
        client) printf 'otter-client' ;;
        *) die "internal: no default host name for role '$1'" ;;
    esac
}

validate_hostname() {
    local name=$1
    [[ ${#name} -le 63 ]] || return 1
    [[ $name =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$ ]]
}

# validate_username <name> -> 0 when `useradd` here would accept it.
#
# The returns are explicit: without them the function answered with the status
# of its *last* test, so every name getent did not know - the empty name, an
# upper-case one, `root` itself - was "valid", and the failure only arrived from
# `useradd` in the configure phase, after the disk had been written (CHA-237).
validate_username() {
    local name=$1
    [[ ${#name} -le 32 ]] || return 1
    [[ $name =~ ^[a-z_][a-z0-9_-]*$ ]] || return 1
    [[ $name != root && $name != otter-agent ]] || return 1
    ! getent passwd "$name" >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# A front end's progress.
#
# The graphical installer (and any harness that wants to watch one) passes
# --progress-fd N and reads one JSON object per line: which phase started or
# finished, which of how many it is, and how long the last one took. It is a
# pipe to the caller, never a file and never a log: nothing secret can reach it
# and a caller that is not there cannot block the install (a failed write on a
# closed fd is ignored, and the console output is unaffected).
#
# Without --progress-fd this is a no-op, so the console path keeps exactly the
# output it always had.
progress_emit() {
    local event=$1 phase=${2:-} state=${3:-} index=${4:-0} count=${5:-0} seconds=${6:-0} rc=${7:-0}
    [[ -n ${PROGRESS_FD:-} ]] || return 0
    printf '{"event":"%s","phase":"%s","state":"%s","index":%s,"count":%s,"seconds":%s,"exit":%s}\n' \
        "$event" "$phase" "$state" "$index" "$count" "$seconds" "$rc" \
        >&"$PROGRESS_FD" 2>/dev/null || true
    return 0
}
