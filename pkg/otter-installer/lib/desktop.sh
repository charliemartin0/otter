# shellcheck shell=bash
# otter-installer: the client role's desktop.
#
# The client is the machine a person sits at, so its target gets a graphical
# session; the server's does not, by construction (lib/target.sh and
# lib/role.sh install nothing desktop-shaped, and server_multi_user below is
# the assertion that it stayed that way). Design: docs/client-desktop.md.
#
# Everything here happens inside the target through in_target. The package
# list is a data file (files/desktop.packages) rather than a bash array so the
# CI preflight can resolve it against the same repos the install will use; a
# typo there would otherwise only fail after the disk was wiped.

desktop_packages() {
    local list=$SHARE/desktop.packages
    [[ -f $list ]] ||
        die "the desktop package list is missing ($list): this is not a complete otter ISO"
    sed -e 's/#.*//' -e 's/[[:space:]]//g' -e '/^$/d' "$list"
}

install_client_desktop_packages() {
    local -a pkgs=()
    mapfile -t pkgs < <(desktop_packages)
    ((${#pkgs[@]})) || die "the desktop package list $SHARE/desktop.packages is empty"

    info "${#pkgs[@]} packages: KDE Plasma, SDDM, PipeWire, Mesa, NetworkManager"
    in_target <<EOF
set -euo pipefail

# The target's keyring comes from the base pacstrap. Populate it again before
# the largest download of the install: a package signed by a key the fresh
# keyring does not trust yet fails the transaction, and the message is
# "signature ... is unknown trust", which reads like a broken mirror.
pacman-key --init >/dev/null 2>&1 || true
pacman-key --populate archlinux cachyos >/dev/null 2>&1 || true

# One corrupt download must not cost the whole install: retrying is safe
# because --needed makes the second attempt skip whatever already landed, and
# clearing the cache between attempts forces the bad file to be fetched again.
attempt=1
while :; do
    if pacman -S --noconfirm --needed ${pkgs[*]}; then
        break
    fi
    attempt=\$((attempt + 1))
    if (( attempt > 3 )); then
        echo "ERROR: the desktop packages still fail to install after 3 attempts" >&2
        exit 1
    fi
    echo "  desktop packages: attempt \$((attempt - 1)) failed; clearing the cache and retrying (\$attempt/3)"
    pacman -Scc --noconfirm >/dev/null 2>&1 || true
    sleep 3
done
pacman -Q ${pkgs[*]}
EOF
}

# The desktop's service configuration, split from its packages so the phases
# name what they do: `packages` downloads and installs, `configure` makes the
# machine boot into it.
configure_client_desktop() {
    in_target "$KEYBOARD_LAYOUT" <<'EOF'
set -euo pipefail
KEYBOARD_LAYOUT=$1

# The desktop's keyboard layout, from the same variable the console and the
# initramfs read: three places, one layout (otter-verify checks they agree).
install -d -m 0755 /etc/xdg
printf '[Layout]\nLayoutList=%s\nUse=true\n' "$KEYBOARD_LAYOUT" >/etc/xdg/kxkbrc

# And a fourth place, because this installer puts the greeter on X11 (below):
# an X11 keyboard takes its layout from X, not from kxkbrc. Without this file,
# a person who chose uk types their password at the SDDM login screen on the
# ISO's us layout and cannot log in - the machine boots, and looks broken.
# This is the file `localectl set-x11-keymap` writes; kxkbrc is what Plasma
# reads once the session is up, so both are needed and neither replaces the
# other.
install -d -m 0755 /etc/X11/xorg.conf.d
cat >/etc/X11/xorg.conf.d/00-keyboard.conf <<CONF
# Written by otter-installer: the same layout as /etc/vconsole.conf and
# /etc/xdg/kxkbrc. Change it with 'localectl set-x11-keymap', or reinstall.
Section "InputClass"
        Identifier "system-keyboard"
        MatchIsKeyboard "on"
        Option "XkbLayout" "$KEYBOARD_LAYOUT"
EndSection
CONF

# NetworkManager owns the client's network - but it is not the client's alone:
# configure_network_manager (lib/network.sh) configures it for both roles since
# #74, so what is left here is what only a desktop has.

# Bluetooth hardware is on every laptop, and bluez is on the client's firmware
# list (lib/firmware.sh) for that reason: the daemon has to start, or a client
# with a radio and its firmware still could not pair anything. bluez-utils
# carries bluetoothctl, the console side of it; the KDE applet (bluedevil) is
# not in the desktop set.
systemctl enable bluetooth.service >/dev/null

# SDDM starts at boot and starts Plasma on Wayland. Its greeter stays on X11:
# sddm's Wayland greeter is marked experimental and needs a second compositor
# (weston or kwin as kiosk) for the login screen alone, while the session the
# person then uses is Plasma on Wayland either way.
#
# This is the greeter's own file, and its name must never collide with
# otter-branding's 20-otter-theme.conf: they used to share 10-otter.conf, and
# this later write silently replaced the theme selection, so the Otter login
# theme was installed and never used (#110).
install -d -m 0755 /etc/sddm.conf.d
cat >/etc/sddm.conf.d/10-otter-greeter.conf <<'CONF'
[General]
DisplayServer=x11
Numlock=on
CONF

# Preselect the Wayland session. SDDM otherwise remembers the last session and
# lists Wayland and X11 sessions side by side, so a fresh machine could land in
# the X11 session on its second boot.
install -d -m 0755 -o sddm -g sddm /var/lib/sddm 2>/dev/null ||
    install -d -m 0755 /var/lib/sddm
cat >/var/lib/sddm/state.conf <<'CONF'
[Last]
Session=plasma.desktop
CONF
chown sddm:sddm /var/lib/sddm/state.conf 2>/dev/null || true

systemctl enable sddm.service >/dev/null
systemctl set-default graphical.target >/dev/null
EOF

    assert_client_desktop
    info "desktop: SDDM starts at boot, Plasma runs on Wayland (graphical.target)"
    info "network: NetworkManager, with plasma-nm as the applet and settings page"
}

# Runs inside the target. Everything a boot to the desktop depends on is a hard
# failure here, where the console is still root on the live ISO and the message
# can name the missing piece, instead of a black screen after the reboot.
assert_client_desktop() {
    in_target "$KEYBOARD_LAYOUT" <<'EOF'
set -euo pipefail
KEYBOARD_LAYOUT=$1
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 3; }

[[ -x /usr/bin/startplasma-wayland ]] ||
    fail "startplasma-wayland is not in the target: the Plasma session is not installed"
[[ -f /usr/share/wayland-sessions/plasma.desktop ]] ||
    fail "/usr/share/wayland-sessions/plasma.desktop is missing: SDDM would list no Wayland session"
[[ -f /usr/share/xsessions/plasmax11.desktop ]] ||
    printf '  note: the Plasma X11 session file is absent (only the Wayland one is listed)\n'
pacman -Q sddm plasma-desktop plasma-workspace pipewire wireplumber plasma-nm luciole >/dev/null ||
    fail "one of sddm, plasma-desktop, plasma-workspace, pipewire, wireplumber, plasma-nm, luciole is not installed"
if pacman -Q dolphin >/dev/null 2>&1; then
    fail "dolphin is installed: the client's file manager is Luciole, and nothing in this list should bring Dolphin back"
fi
# The file manager has to be the one a folder opens in, and that is two files
# agreeing: otter-branding's /etc/xdg/mimeapps.list names Luciole's desktop
# file. Without it, inode/directory resolves to whichever installed desktop
# file advertises it - on this client, kate or zed, a text editor.
[[ -f /usr/share/applications/dev.noctalia.luciole.desktop ]] ||
    fail "Luciole's desktop file is missing: the default handler would name a file that does not exist"
grep -qs '^inode/directory=dev.noctalia.luciole.desktop$' /etc/xdg/mimeapps.list ||
    fail "/etc/xdg/mimeapps.list does not name dev.noctalia.luciole.desktop for inode/directory: a folder would not open in the file manager"
[[ -L /etc/systemd/system/display-manager.service ]] ||
    fail "display-manager.service is not enabled: the machine would boot to a text console"
[[ $(readlink -f /etc/systemd/system/display-manager.service) == /usr/lib/systemd/system/sddm.service ]] ||
    fail "display-manager.service points at $(readlink -f /etc/systemd/system/display-manager.service), not sddm.service"
[[ $(systemctl get-default) == graphical.target ]] ||
    fail "the default systemd target is $(systemctl get-default), not graphical.target"
systemctl is-enabled NetworkManager.service >/dev/null ||
    fail "NetworkManager.service is not enabled: the desktop would boot without a network applet's backend"
systemctl is-enabled bluetooth.service >/dev/null ||
    fail "bluetooth.service is not enabled: a client with Bluetooth hardware would have no daemon"

# The branding is only real if the installed configs select it. These are the
# exact keys SDDM, Plasma and the lock screen read, checked on the target
# before the reboot rather than on a screenshot after it (#110).
grep -qsE '^Current=otter$' /etc/sddm.conf.d/*.conf ||
    fail "no SDDM drop-in selects the otter theme: the login screen would be Breeze"
grep -qs '^LookAndFeelPackage=org.otter.desktop$' /etc/xdg/kdeglobals ||
    fail "LookAndFeelPackage is not org.otter.desktop: Plasma would start on Breeze"
grep -qs '^WallpaperPlugin=org.kde.image$' /etc/xdg/kscreenlockerrc ||
    fail "the lock screen has no Otter wallpaper: it would fall back to Breeze's"
grep -qs '/usr/share/wallpapers/Otter/' /etc/xdg/kscreenlockerrc ||
    fail "the lock-screen config does not name an Otter painting"
grep -qs '^NaturalScroll=true$' /etc/xdg/kwinrc ||
    fail "natural scrolling is not the system default"
# The layout is the one the question was answered with, not a constant: this
# asserted the literal 'us' until CHA-240, so every install on any other layout
# died here and was reported as a broken desktop.
grep -qsF "LayoutList=$KEYBOARD_LAYOUT" /etc/xdg/kxkbrc ||
    fail "the desktop keyboard layout in /etc/xdg/kxkbrc is not $KEYBOARD_LAYOUT: the console and the desktop would type different characters"
# And the greeter's own copy: an X11 login screen does not read kxkbrc.
grep -qsF "XkbLayout\" \"$KEYBOARD_LAYOUT\"" /etc/X11/xorg.conf.d/00-keyboard.conf ||
    fail "the X11 keyboard layout is not $KEYBOARD_LAYOUT: the SDDM login screen would type on another layout than the session"
EOF
}

# The server role's side of the same decision: its target is a headless machine
# and must not carry a display manager, whatever a later package might do. The
# installer sets the target explicitly rather than trusting systemd's preset.
server_multi_user() {
    in_target <<'EOF'
set -euo pipefail
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 3; }

systemctl set-default multi-user.target >/dev/null
[[ $(systemctl get-default) == multi-user.target ]] ||
    fail "the server target's default target is $(systemctl get-default), not multi-user.target"
[[ ! -e /etc/systemd/system/display-manager.service ]] ||
    fail "display-manager.service is enabled on the server target"
for pkg in sddm plasma-desktop plasma-workspace kwin; do
    if pacman -Q "$pkg" >/dev/null 2>&1; then
        fail "the server target has $pkg installed: the desktop is a client-only step"
    fi
done
EOF
    info "server target: multi-user.target, no display manager"
}
