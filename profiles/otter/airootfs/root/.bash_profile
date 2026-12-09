# shellcheck shell=bash
# The live ISO's console program is the installer. Both agetty services
# autologin root (tty1 and ttyS0), so this profile runs for either - but the
# installer takes the disk lock, and only one console may have it.
#
# Only the console a person can actually see starts it, decided before the
# installer runs rather than by a race between the two ttys:
#
#   with a display      tty1 (the serial console stays a shell)
#   without one         the serial console (a headless machine has nothing else)
#   neither             tty1, so there is always one
#
# The losing console is told where the installer is running and how to take
# over. The installer itself still refuses a takeover once a phase is writing
# the disk.
#
# Exiting the installer leaves this root shell. That is the documented escape
# hatch: look around, `ip a`, mount the target, read /run/otter/tailscaled.log,
# or run otter-installer again.
installer_console() {
    if [[ -e /sys/class/graphics/fb0 ]]; then
        printf '/dev/tty1'
    elif [[ -e /dev/ttyS0 ]]; then
        printf '/dev/ttyS0'
    else
        printf '/dev/tty1'
    fi
}

if [[ -t 0 ]] && command -v otter-installer >/dev/null 2>&1; then
    this=$(tty 2>/dev/null || true)
    want=$(installer_console)
    if [[ $this == "$want" ]]; then
        otter-installer
        printf '\notter-installer exited. You are in a root shell on the live ISO.\n'
        printf 'Run otter-installer to try again, or poweroff/reboot.\n'
    elif systemctl is-active --quiet otter-gui.service 2>/dev/null; then
        # The window holds tty1 - cage takes the console, so the display is not a
        # console anybody can type into. This one still installs: the window and
        # this shell run the same program over the same disk.
        printf '\nThe installer window is on the display, on %s (this console is %s).\n' "$want" "${this:-unknown}"
        printf 'Run `otter-installer` here to install from this console instead.\n'
        printf 'The window keeps its log on tty2: Ctrl+Alt+F2.\n'
    else
        printf '\nThe installer runs on %s (this console is %s).\n' "$want" "${this:-unknown}"
        printf 'Run `otter-installer` here to install from this console instead,\n'
        printf 'or `otter-installer --takeover` if it is running here and stopped.\n'
    fi
fi
