# shellcheck shell=bash
# otter-installer: the power stack - one driver, and the check that refuses a
# second one.
#
# The issue this file exists for (otter#124) is one owner of a piece of state.
# Otter ships power-profiles-daemon because Plasma, `powerprofilesctl` and the
# laptops it installs on expect it, and because CachyOS's own game-performance
# script drives it. tlp, auto-cpufreq, tuned and system76-power each own the
# same governors and EPP behind that API's back; a machine with one of them and
# PPD installed has two answers to "what profile is this", and that disagreement
# is the bug the distro keeps filing.
#
# So the installer detects first and reports which daemon won, instead of adding
# a second owner. The detection looks at the target disk, never the live
# environment: the ISO having tlp would say nothing about the machine being
# installed.

# The power stack. Both roles get the driver: a client needs it to be what the
# applet and the console read, and a server needs it because "performance always"
# has to be visible through the same interface, not through a governor written
# by hand. python-gobject is here because `powerprofilesctl` is a Python script
# and the daemon package only suggests its importer.
power_packages() {
    printf '%s\n' power-profiles-daemon python-gobject otter-power
}

# power_conflict <target root> -> the daemon that already owns power profiles
# there, or nothing.
#
# Both shapes are checked: the unit a daemon runs as, and the command a person
# would type. A package can be present without its unit enabled, and a unit can
# be dropped in /etc without the package manager's copy, and either one means
# the state has a second owner.
power_conflict() {
    local root=${1:-$TARGET} d
    for d in tlp auto-cpufreq tuned system76-power; do
        if [[ -e $root/usr/lib/systemd/system/$d.service ||
              -e $root/etc/systemd/system/$d.service ]]; then
            printf '%s\n' "$d"
            return 0
        fi
        if [[ -x $root/usr/bin/$d ]]; then
            printf '%s\n' "$d"
            return 0
        fi
    done
    return 0
}

# power_record <daemon|none> -> /var/lib/otter/power-driver on the target
#
# The record is what a later `otter-power status` reads when the loser of this
# decision is not on its PATH, and it is written on both paths so it can never
# be stale: "none" means this stack was installed.
power_record() {
    install -d -m 0755 "$TARGET/var/lib/otter"
    printf '%s\n' "${1:-none}" >"$TARGET/var/lib/otter/power-driver"
}

# install_power_stack: the driver, the policy command, or a report and a skip.
install_power_stack() {
    local winner pkgs=()
    winner=$(power_conflict "$TARGET")
    if [[ -n $winner ]]; then
        power_record "$winner"
        say "power:      $winner already owns power profiles on this machine."
        say "            power-profiles-daemon and otter-power are NOT installed:"
        say "            one owner of the same state, so the machine cannot"
        say "            disagree with itself about its own profile."
        say "            Recorded in /var/lib/otter/power-driver. To move to the"
        say "            Otter stack, remove $winner and install otter-power."
        return 0
    fi
    power_record none
    mapfile -t pkgs < <(power_packages)
    in_target <<EOF
set -euo pipefail
pacman -S --noconfirm --needed ${pkgs[*]}
pacman -Q ${pkgs[*]}
EOF
    info "power packages: ${pkgs[*]} (the driver, its CLI's Python importer, and the policy command)"
}

# assert_power_stack: what has to be true on the target for the policy to run.
#
# The enablement is checked as files, not through `systemctl enable`: the package
# ships its own wants links, so a chroot needs no enabling step, and a link is
# the thing that actually decides whether a server without a display manager
# starts the driver at all.
assert_power_stack() {
    local winner f
    winner=$(power_conflict "$TARGET")
    if [[ -n $winner ]]; then
        # The refusal has to be symmetric: skipping our side while something
        # else already installed ours would leave exactly the two owners this
        # check exists to prevent.
        [[ ! -e $TARGET/usr/lib/systemd/system/power-profiles-daemon.service ]] ||
            die "$winner and power-profiles-daemon are both installed: this machine would have two owners of its power profile"
        [[ ! -e $TARGET/usr/bin/otter-power ]] ||
            die "$winner and otter-power are both installed: this machine would have two owners of its power profile"
        info "power: $winner owns power profiles here; no second daemon was added"
        return 0
    fi
    for f in usr/bin/otter-power \
             usr/bin/powerprofilesctl \
             usr/lib/udev/rules.d/60-otter-power.rules \
             usr/lib/systemd/system/otter-power.service \
             usr/lib/systemd/system/power-profiles-daemon.service.d/50-otter.conf; do
        [[ -e $TARGET/$f ]] ||
            die "$f is missing from the target: the power policy would not work on the installed machine"
    done
    [[ -L $TARGET/usr/lib/systemd/system/multi-user.target.wants/power-profiles-daemon.service ]] ||
        die "power-profiles-daemon is not scheduled at boot (multi-user.target.wants link missing): a server never reaches graphical.target, so the driver would not start and the machine would keep the kernel's default governor"
    [[ -L $TARGET/usr/lib/systemd/system/power-profiles-daemon.service.wants/otter-power.service ]] ||
        die "otter-power.service is not pulled in by power-profiles-daemon.service: the role's profile would never be applied"
    info "power: power-profiles-daemon and otter-power installed; the driver starts at multi-user and applies the role's profile with it"
}
