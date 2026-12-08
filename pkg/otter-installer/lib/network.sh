# shellcheck shell=bash
# otter-installer: the network the install needs.
#
# An otter install fetches `base` and the role's packages from the network
# mirrors, so a machine with no link cannot be installed at all - the live
# image's own [otter] repo is local, the rest is not. Until #83 the live
# environment ran systemd-networkd with one wired DHCP file and nothing else:
# a machine with no ethernet port had no way to reach those mirrors, so the
# install could not even start.
#
# Since #83 the live environment runs NetworkManager (profiles/otter), and the
# one command that brings a Wi-Fi link up is `otter-wifi` (pkg/otter-wifi,
# shared with otter-first-boot so the console flow exists in exactly one place).
# This file is the thin installer-side seam: ask for a network only when there
# is none, hand the connection to the installed machine, and check that what
# goes on the disk cannot leak a passphrase.
#
# The wired path is untouched on purpose: `ensure_network` returns before it
# prints anything when a link is already up, so the three questions and the goal
# of <= 3 prompts stay exactly as they are.

WIFI_SSID=${OTTER_WIFI_SSID:-}
WIFI_USED=0

# The one sentence that has to be true whether or not the person decides to use
# Wi-Fi: what the install is waiting for, and what fixes it.
no_link_message() {
    cat <<'EOF'
no network: this install fetches the base system and the role's packages over
the network, and nothing is written to a disk until that works.

    plug in a cable, or join Wi-Fi:   sudo otter-wifi connect

Run the installer again when the link is up. Nothing on this machine has been
changed.
EOF
}

# network_in_live_env -> 0 when the live environment has a link and DNS
network_in_live_env() {
    command -v otter-wifi >/dev/null 2>&1 || return 1
    otter-wifi status --quiet 2>/dev/null
}

# The unattended path: --wifi SSID plus OTTER_WIFI_PASSPHRASE in the
# environment, the same seam OTTER_ADMIN_PASSWORD and TAILSCALE_AUTHKEY use. The
# passphrase reaches otter-wifi through a 0600 file in the live tmpfs, never
# through argv, and the file is removed whatever happens.
wifi_from_environment() {
    local psk=${OTTER_WIFI_PASSPHRASE:-} file
    [[ -n $WIFI_SSID ]] || WIFI_SSID=${OTTER_WIFI_SSID:-}
    if [[ -z $WIFI_SSID ]]; then
        warn "OTTER_WIFI_PASSPHRASE is set but no network name is: pass --wifi SSID"
        return 1
    fi
    if [[ -z $psk ]]; then
        warn "--wifi $WIFI_SSID needs OTTER_WIFI_PASSPHRASE in the environment"
        return 1
    fi
    install -d -m 0700 "$RUN_DIR"
    file=$RUN_DIR/wifi.passphrase
    (umask 077; printf '%s' "$psk" >"$file") || return 1
    if otter-wifi connect --ssid "$WIFI_SSID" --passphrase-file "$file"; then
        rm -f -- "$file"
        WIFI_USED=1
        return 0
    fi
    rm -f -- "$file"
    return 1
}

# ensure_network -> 0 when the install can fetch packages. Asks for Wi-Fi only
# when there is no link, and never asks anything on a wired machine.
ensure_network() {
    network_in_live_env && return 0

    if ((AUTO)); then
        if [[ -n ${WIFI_SSID:-} ]]; then
            wifi_from_environment || die "$(no_link_message)"
            info "network: up over Wi-Fi, from the environment"
            return 0
        fi
        die "$(no_link_message)"
    fi

    if [[ ! -t 0 ]]; then
        die "$(no_link_message)"
    fi

    say ""
    say "${B}No link${N} - this machine has no wired network."
    say ""
    say "  The install fetches packages over the network, so Wi-Fi is asked for"
    say "  now. It also answers for the installed machine: the connection is"
    say "  carried onto the disk, and that machine comes up on it by itself."
    say ""

    while :; do
        if otter-wifi connect; then
            WIFI_USED=1
            return 0
        fi
        ask "Try Wi-Fi again (y), or stop here (n)" "y"
        [[ $REPLY == [Yy]* ]] || die "$(no_link_message)"
    done
}

# carry_wifi_into_target: the whole point of the exercise. When the install ran
# over Wi-Fi, the profile NetworkManager wrote belongs to the installed machine
# too, so it is copied onto the target with the mode that keeps its passphrase
# private - and with `permissions=` stripped, because that key names the live
# environment's accounts and must not follow the file to another machine.
carry_wifi_into_target() {
    local keyfile name dest dir
    keyfile=$(otter-wifi profile 2>/dev/null) || return 0
    [[ -n $keyfile && -f $keyfile ]] || return 0
    name=$(basename -- "$keyfile")
    dir=$TARGET/etc/NetworkManager/system-connections
    install -d -m 0700 "$dir"
    dest=$dir/$name
    (umask 077; sed -e '/^permissions=/d' -- "$keyfile" >"$dest") ||
        die "cannot copy the Wi-Fi profile into the target ($dest)"
    chmod 0600 "$dest"
    # The installer runs as root on the ISO, where this is a no-op; the package's
    # tests run as a user and must not fail on it.
    ((EUID == 0)) && chown 0:0 "$dest"
    WIFI_USED=1
    return 0
}

# assert_wifi_install: a passphrase on a disk has to be unreadable to everyone
# but root, and a profile that pins the live environment's accounts is a profile
# the installed machine's NetworkManager will silently refuse to use.
assert_wifi_install() {
    local dir=$TARGET/etc/NetworkManager/system-connections f mode
    [[ -d $dir ]] || return 0
    for f in "$dir"/*.nmconnection; do
        [[ -e $f ]] || continue
        mode=$(stat -c %a -- "$f")
        [[ $mode == 600 ]] ||
            die "the Wi-Fi profile ${f#"$TARGET"} is mode $mode, not 600: it carries a passphrase"
        if grep -q '^permissions=' -- "$f"; then
            die "the Wi-Fi profile ${f#"$TARGET"} pins permissions= from the live environment: the installed machine would not use it"
        fi
    done
    return 0
}
