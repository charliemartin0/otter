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
#
# Any link is enough: what the install needs is a default route and a resolver,
# not a particular kind of interface. This used to ask `otter-wifi status
# --quiet`, which was wrong twice (#135, found by installing a wired-only guest,
# and independently by AGEN-53):
#
#   * `status` requires a wireless device, so a machine with only a cable was
#     told it had no network and asked for Wi-Fi it could not have - a server
#     installed over ethernet, which is the normal case, blocked there;
#   * `--quiet` was not in the option parser, so `otter-wifi` died with
#     "unknown argument" before it ever looked at the link - the check failed on
#     machines with Wi-Fi too.
#
# Both are now tested where they broke: this function against no wireless
# interface at all, and `otter-wifi` with the arguments this function passes.
network_in_live_env() {
    # A route and a resolver are the evidence that this machine can fetch
    # packages; the interface type is not. See the comment above: the probe
    # asked `otter-wifi status --quiet` before, which required a radio.
    ip -4 route show default 2>/dev/null | grep -q . || return 1
    getent ahostsv4 archlinux.org >/dev/null 2>&1 || return 1
    return 0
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

# network_settle -> 0 when a link comes up within the wait. The live console
# starts the installer seconds after boot, before NetworkManager's DHCP lease
# lands on a slow link (qemu's slirp device takes about ten seconds), and the
# old code then told a wired machine it had no network. The wait is what makes
# "a wired machine is asked nothing" true; OTTER_NETWORK_WAIT is the test seam.
network_settle() {
    local wait=${OTTER_NETWORK_WAIT:-20} i
    for ((i = 0; ; i++)); do
        network_in_live_env && return 0
        ((i >= wait)) && return 1
        sleep 1
    done
}

# ensure_network -> 0 when the install can fetch packages. Asks for Wi-Fi only
# when there is no link after the settle wait, and never asks anything on a wired
# machine.
ensure_network() {
    network_settle && return 0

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

# ---------------------------------------------------------------------------
# The installed machine's own network stack, which since #74 is one stack for
# both roles.
#
# Until #74 a server kept systemd-networkd and files/20-wired.network: no cable,
# no network, no install. The client proved NetworkManager on real hardware
# first (a Wi-Fi laptop, otter#101), and the same stack on a server buys the one
# thing a cupboard machine needs - a link with no cable - plus one set of failure
# modes to document and one command (`otter-wifi`) that a person learns on the
# live ISO and finds again on the installed machine.

# The server's network packages. otter-wifi is a role tool, not an optdepend, on
# both roles: a machine whose only way onto the network is wireless has to have
# the command that gets it there, and otter-first-boot only recommends it.
server_network_packages() {
    printf 'networkmanager\n'
    printf 'otter-wifi\n'
}

install_server_network() {
    local -a pkgs=()
    mapfile -t pkgs < <(server_network_packages)
    ((${#pkgs[@]})) || die "the server network package list is empty"

    info "network: ${pkgs[*]} - a server with no ethernet socket can join Wi-Fi"
    in_target <<EOF
set -euo pipefail

# Same reason as the desktop and firmware steps: a fresh keyring that does not
# trust a signing key yet fails as "signature ... is unknown trust".
pacman-key --init >/dev/null 2>&1 || true
pacman-key --populate archlinux cachyos >/dev/null 2>&1 || true

attempt=1
while :; do
    if pacman -S --noconfirm --needed ${pkgs[*]}; then
        break
    fi
    attempt=\$((attempt + 1))
    if (( attempt > 3 )); then
        echo "ERROR: the network packages still fail to install after 3 attempts" >&2
        exit 1
    fi
    echo "  network packages: attempt \$((attempt - 1)) failed; clearing the cache and retrying (\$attempt/3)"
    pacman -Scc --noconfirm >/dev/null 2>&1 || true
    sleep 3
done
pacman -Q ${pkgs[*]}
EOF

    [[ -x $TARGET/usr/bin/nmcli ]] ||
        die "nmcli is not in the server target: nothing would bring a link up at boot"
    [[ -x $TARGET/usr/bin/otter-wifi ]] ||
        die "otter-wifi is not in the server target: a machine with no cable could not join a network"
}

# configure_network_manager: the target's only network stack, whatever its role.
#
# A client needed this from the start (a laptop's Wi-Fi and its Plasma applet are
# NetworkManager's); a server needed it from #74. Wired is unchanged in practice:
# NetworkManager brings up a DHCP connection for an ethernet device on its own,
# which is why no .network file is written any more.
configure_network_manager() {
    in_target <<'EOF'
set -euo pipefail

systemctl disable systemd-networkd.service systemd-networkd.socket >/dev/null 2>&1 || true
rm -f /etc/systemd/network/20-wired.network

install -d -m 0755 /etc/NetworkManager/conf.d
cat >/etc/NetworkManager/conf.d/10-otter.conf <<'CONF'
[main]
# systemd-resolved is enabled on both roles; let NetworkManager hand DNS to it
# instead of racing it for /etc/resolv.conf.
dns=systemd-resolved
CONF

systemctl enable NetworkManager.service >/dev/null
# A resume may re-run this phase after a machine was left half-configured: the
# enabled links are idempotent, the profile directory is not.
install -d -m 0700 /etc/NetworkManager/system-connections
EOF
}
