# shellcheck shell=bash
# The live ISO's console program is the installer, on tty1 and on the serial
# console (both agetty services autologin root), so a headless machine reaches
# it too. Two consoles cannot both install: the second one says an installer is
# already running and stays a shell, and `otter-installer --takeover` takes
# over from there.
#
# Exiting the installer leaves this root shell. That is the documented escape
# hatch: look around, `ip a`, mount the target, read /run/otter/tailscaled.log,
# or run otter-installer again.
if [[ -t 0 ]] && command -v otter-installer >/dev/null 2>&1; then
    otter-installer
    printf '\notter-installer exited. You are in a root shell on the live ISO.\n'
    printf 'Run otter-installer to try again, or poweroff/reboot.\n'
fi
