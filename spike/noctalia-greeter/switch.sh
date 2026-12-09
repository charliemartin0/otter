#!/bin/sh
# Swap an installed Otter client's display manager from SDDM to greetd with the
# Noctalia Greeter, or put SDDM back. Both packages stay installed, so this is
# reversible with no network.
#
#   sudo ./switch.sh swap
#   sudo ./switch.sh rollback
#
# Design and the measurements behind it: plans/noctalia-client.md.
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
GREETER_CONFIG=/etc/greetd/config.toml
STATE_DIR=/var/lib/noctalia-greeter

die() { echo "error: $*" >&2; exit 1; }
[[ $(id -u) -eq 0 ]] || die "run me as root (sudo $0 $*)"

case ${1:-} in
swap)
    echo "installing greetd and noctalia-greeter"
    pacman -S --needed --noconfirm greetd noctalia-greeter

    # The package's sysusers and tmpfiles entries create `greeter` and the state
    # directory; do it again here so a machine that installed with --noscriptlet
    # is still correct.
    systemd-sysusers /usr/lib/sysusers.d/greetd.conf >/dev/null 2>&1 || true
    systemd-tmpfiles --create /etc/tmpfiles.d/noctalia-greeter.conf >/dev/null 2>&1 ||
        systemd-tmpfiles --create /usr/lib/tmpfiles.d/noctalia-greeter.conf >/dev/null 2>&1 || true
    install -d -m 0750 -o greeter -g greeter "$STATE_DIR"

    # greetd's greeter config. A backup is kept once, so a second run is safe.
    if [[ -f $GREETER_CONFIG && ! -f $GREETER_CONFIG.otter.bak ]]; then
        cp -a "$GREETER_CONFIG" "$GREETER_CONFIG.otter.bak"
    fi
    install -m 0644 "$HERE/greetd-config.toml" "$GREETER_CONFIG"

    # Declarative defaults, unless the machine already has them.
    if [[ ! -f $STATE_DIR/greeter.toml ]]; then
        install -m 0640 -o greeter -g greeter "$HERE/greeter.toml" "$STATE_DIR/greeter.toml"
    fi

    # SDDM goes quiet but stays installed; greetd takes the display-manager
    # alias. graphical.target is unchanged.
    systemctl disable sddm.service >/dev/null 2>&1 || true
    systemctl enable greetd.service >/dev/null
    systemctl set-default graphical.target >/dev/null

    cat <<'DONE'

greetd is the display manager now. Reboot to see it:

    systemctl reboot

Roll back with:  sudo ./switch.sh rollback
DONE
    ;;
rollback)
    systemctl disable --now greetd.service >/dev/null 2>&1 || true
    systemctl enable sddm.service >/dev/null
    systemctl set-default graphical.target >/dev/null
    if [[ -f $GREETER_CONFIG.otter.bak ]]; then
        echo "greetd's greeter config was rewritten; the original is at $GREETER_CONFIG.otter.bak"
    fi
    cat <<'DONE'

SDDM is the display manager again. Reboot to see it:

    systemctl reboot
DONE
    ;;
*)
    die "usage: $0 swap|rollback"
    ;;
esac
