#!/usr/bin/env bash
# pkg/otter-power's tests: the power policy, against no laptop at all.
#
# makepkg runs this through check() on every build, including
# scripts/build-repo.sh in CI, so it may not have root, a daemon, a battery or a
# network. Everything otter-power reads is a path, and every path is overridable
# (OTTER_POWER_SYSFS, _ETC, _RUN, _CPUFREQ, _PPDCTL), so the whole rule runs
# against a fake sysfs tree and stubs for powerprofilesctl, busctl and logger.
#
# What it proves: the AC/battery rule in both roles (including a server, which
# must never read a battery), the per-boot override and its re-arming, the
# `auto off` escape hatch, the refusal when a second power daemon is present
# (and that the package's own conflicts list names the same daemons), the
# UI/console parity check and its disagreement case, and the udev/unit wiring
# that makes the cable an event. What it cannot prove: that the laptop's profile
# actually changes when the cable moves - that is real hardware, and the report
# says so.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
prog=$here/../otter-power
pkgdir=$here/..
tmp=$(mktemp -d)
pass=0
fail=0
skipped=0

cleanup() { rm -rf -- "$tmp"; }
trap cleanup EXIT

STUB=$tmp/stub
BIN=$tmp/bin
SYS=$tmp/sys
ETC=$tmp/etc
RUN=$tmp/run
CPU=$tmp/cpufreq
RECORD=$tmp/power-driver

mkdir -p "$STUB" "$BIN" "$ETC" "$RUN" "$CPU"

FAILED=""
failed() { FAILED="${FAILED}${FAILED:+ }$1"; }

expect_eq() {
    local what=$1 want=$2 got=$3
    if [[ $want == "$got" ]]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        failed "$what"
        printf 'FAIL %s\n  want: %q\n  got:  %q\n' "$what" "$want" "$got"
    fi
}

expect_in() {
    local what=$1 want=$2 got=$3
    if [[ $got == *"$want"* ]]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        failed "$what"
        printf 'FAIL %s\n  want substring: %q\n  got: %q\n' "$what" "$want" "$got"
    fi
}

expect_not_in() {
    local what=$1 want=$2 got=$3
    if [[ $got != *"$want"* ]]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        failed "$what"
        printf 'FAIL %s\n  must not contain: %q\n  got: %q\n' "$what" "$want" "$got"
    fi
}

# --- the stubs -------------------------------------------------------------

cat >"$BIN/powerprofilesctl" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
st=${STUB_STATE:?}
case ${1:-} in
  get)
      [[ -f $st/get_fails ]] && { echo "Failed to communicate with power-profiles-daemon: timeout" >&2; exit 1; }
      cat "$st/profile"
      ;;
  version) printf 'client: 0.30-stub\ndaemon: 0.30-stub\n' ;;
  list)
      active=$(cat "$st/profile" 2>/dev/null)
      profiles=${STUB_PROFILES:-performance balanced power-saver}
      for p in $profiles; do
          if [[ $p == "${active:-}" ]]; then printf '* %s:\n' "$p"; else printf '  %s:\n' "$p"; fi
          printf '    CpuDriver:\tintel_pstate\n'
      done
      ;;
  set)
      [[ -n ${2:-} ]] || exit 2
      [[ -f $st/set_fails ]] && { echo "Failed to communicate with power-profiles-daemon: timeout" >&2; exit 1; }
      printf '%s\n' "$2" >>"$st/sets"
      # A daemon that takes the value back the way power-profiles-daemon
      # restores its saved profile after it has claimed the bus name: the set
      # lands, and the property reads something else a moment later.
      if [[ -f $st/steal_to ]]; then
          cat "$st/steal_to" >"$st/profile"
          exit 0
      fi
      printf '%s\n' "$2" >"$st/profile"
      ;;
  *) echo "powerprofilesctl stub: unknown command $*" >&2; exit 3 ;;
esac
STUB

cat >"$BIN/busctl" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
st=${STUB_STATE:?}
# busctl --system get-property <svc> <path> <iface> <prop>
[[ -f $st/dbus_unreadable ]] && exit 1
if [[ -f $st/dbus_override ]]; then
    printf 's "%s"\n' "$(cat "$st/dbus_override")"
else
    printf 's "%s"\n' "$(cat "$st/profile" 2>/dev/null)"
fi
STUB

cat >"$BIN/logger" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${STUB_STATE:?}/logger"
STUB

chmod +x "$BIN/powerprofilesctl" "$BIN/busctl" "$BIN/logger"

# --- the fake machine ------------------------------------------------------

# Every path otter-power reads is named here, including the driver's command:
# the suite decides what answers, never the build host. That is not tidiness -
# PPD got installed on the first machine this ran on for real, and the three
# no-driver tests below started asserting the *host's* daemon because they had
# hidden the stub behind PATH instead of removing it.
op() {
    PATH=$BIN:/usr/bin:/bin STUB_STATE=$STUB OTTER_POWER_SYSFS=$SYS \
        OTTER_POWER_ETC=$ETC OTTER_POWER_RUN=$RUN OTTER_POWER_CPUFREQ=$CPU \
        OTTER_POWER_DRIVER_RECORD=$RECORD OTTER_POWER_PPDCTL=$BIN/powerprofilesctl \
        bash "$prog" "$@"
}

# A machine with no driver at all: the command is a path that does not exist,
# so "not installed" is a fact about this test and not about whatever the build
# host happens to have in /usr/bin.
op_without_driver() {
    PATH=$BIN:/usr/bin:/bin STUB_STATE=$STUB OTTER_POWER_SYSFS=$SYS \
        OTTER_POWER_ETC=$ETC OTTER_POWER_RUN=$RUN OTTER_POWER_CPUFREQ=$CPU \
        OTTER_POWER_DRIVER_RECORD=$RECORD \
        OTTER_POWER_PPDCTL=$tmp/no-such-driver/powerprofilesctl bash "$prog" "$@"
}

write_host_conf() {
    cat >"$ETC/host.conf" <<EOF
# written by otter-installer
OTTER_ROLE="$1"
OTTER_HOSTNAME="otter-$1"
EOF
}

reset_machine() {
    rm -rf "$SYS" "$ETC" "$RUN" "$CPU" "$STUB"
    mkdir -p "$SYS" "$ETC" "$RUN" "$CPU" "$STUB"
    rm -f "$RECORD"
    printf 'powersave\n' >"$CPU/scaling_governor"
    printf 'balance_performance\n' >"$CPU/energy_performance_preference"
    printf 'balanced\n' >"$STUB/profile"
    : >"$STUB/sets"
    : >"$STUB/logger"
    write_host_conf client
}

add_ac() {  # add_ac <online>
    mkdir -p "$SYS/AC"
    printf 'Mains\n' >"$SYS/AC/type"
    printf '%s\n' "$1" >"$SYS/AC/online"
}

add_usb() {  # add_usb <online>
    mkdir -p "$SYS/ucsi-source-psy-USBC000:001"
    printf 'USB\n' >"$SYS/ucsi-source-psy-USBC000:001/type"
    printf '%s\n' "$1" >"$SYS/ucsi-source-psy-USBC000:001/online"
}

add_battery() {  # add_battery <percent> <status>
    mkdir -p "$SYS/BAT0"
    printf 'Battery\n' >"$SYS/BAT0/type"
    printf '%s\n' "$1" >"$SYS/BAT0/capacity"
    printf '%s\n' "$2" >"$SYS/BAT0/status"
}

sets_called() { cat "$STUB/sets" 2>/dev/null; }

# --- the rule --------------------------------------------------------------

# A client on AC: balanced, and the change is journalled with its reason. The
# stub starts on power-saver so there is a real move to make.
reset_machine
add_ac 1
add_battery 80 Charging
printf 'power-saver\n' >"$STUB/profile"
out=$(op apply 2>&1)
expect_eq 'client on AC: apply exits 0' 0 "$?"
expect_eq 'client on AC: profile is balanced' balanced "$(cat "$STUB/profile")"
expect_in 'client on AC: the reason is journalled' 'client role on AC' "$(cat "$STUB/logger")"

# Applying again is a no-op: no second set call, no second journal line.
op apply >/dev/null 2>&1
expect_eq 'client on AC: a second apply sets nothing' 1 "$(grep -c . "$STUB/sets")"

# The cable moves. This is the event path's decision, made against sysfs.
add_ac 0
add_battery 55 Discharging
op apply >/dev/null 2>&1
expect_eq 'client on battery: profile is power-saver' power-saver "$(cat "$STUB/profile")"
expect_in 'client on battery: the reason names the battery' 'on battery' "$(cat "$STUB/logger" | tail -1)"

# A USB-C adapter is an adapter: this laptop exposes three of them.
reset_machine
add_usb 1
add_battery 55 Discharging
op apply >/dev/null 2>&1
expect_eq 'client on a USB-C source: profile is balanced' balanced "$(cat "$STUB/profile")"

# A battery and no adapter device: the battery's own state is the evidence.
reset_machine
add_battery 42 Discharging
op apply >/dev/null 2>&1
expect_eq 'client, no adapter device, discharging: power-saver' power-saver "$(cat "$STUB/profile")"
reset_machine
add_battery 42 Charging
op apply >/dev/null 2>&1
expect_eq 'client, no adapter device, charging: balanced' balanced "$(cat "$STUB/profile")"

# A desktop client: no adapter, no battery, and the rule does not invent power.
reset_machine
op apply >/dev/null 2>&1
expect_eq 'client with no power supply at all: balanced' balanced "$(cat "$STUB/profile")"

# A server: performance always, even on a nearly-flat battery, and the battery
# is never read - its capacity file is a directory here, so a read that
# happened would show up as an error rather than as a quiet wrong answer.
reset_machine
write_host_conf server
add_ac 0
add_battery 3 Discharging
mkdir -p "$SYS/BAT0/capacity.d" && rm -f "$SYS/BAT0/capacity" && mkdir -p "$SYS/BAT0/capacity"
out=$(op apply 2>&1)
expect_eq 'server: apply exits 0' 0 "$?"
expect_eq 'server: profile is performance on a flat battery' performance "$(cat "$STUB/profile")"
expect_in 'server: the reason says no battery logic runs' 'no battery logic' "$(cat "$STUB/logger" | tail -1)"
out=$(op status --json 2>&1)
expect_eq 'server: status exits 0 once the driver agrees' 0 "$?"
expect_eq 'server: power_supply is null' null "$(printf '%s' "$out" | jq -c '.power_supply')"
expect_eq 'server: wanted is performance' performance "$(printf '%s' "$out" | jq -r '.wanted')"

# The live image and a broken install have no role: no rule, and status says so.
reset_machine
rm -f "$ETC/host.conf"
out=$(op status --json 2>&1)
expect_eq 'no role: status is degraded' 1 "$?"
expect_eq 'no role: wanted is null' null "$(printf '%s' "$out" | jq -r '.wanted')"
expect_in 'no role: the reason names host.conf' 'no role in' "$(printf '%s' "$out" | jq -r '.reason')"
op apply >/dev/null 2>&1
expect_eq 'no role: apply sets nothing' 0 "$(wc -l <"$STUB/sets")"

# --- the override and the escape hatch -------------------------------------

reset_machine
add_ac 1
add_battery 70 Charging
printf 'balanced\n' >"$STUB/profile"
op set power-saver >/dev/null 2>&1
expect_eq 'set: the driver is asked for the profile' power-saver "$(cat "$STUB/profile")"
expect_eq 'set: the per-boot override is recorded' power-saver "$(cat "$RUN/manual")"
# The cable moves while the override is in force: the rule must not undo a
# person's explicit choice seconds later.
add_ac 0
add_battery 50 Discharging
op apply >/dev/null 2>&1
expect_eq 'override: a cable move does not stomp it' power-saver "$(cat "$STUB/profile")"
out=$(op status --json 2>&1)
expect_eq 'override: status reports the manual value' power-saver "$(printf '%s' "$out" | jq -r '.manual')"
expect_in 'override: the reason says the rule is not applying' 'manual override' "$(printf '%s' "$out" | jq -r '.reason')"
expect_eq 'override: status is healthy, it is a deliberate choice' 0 "$?"

# `auto on` re-arms the rule and applies it now.
op auto on >/dev/null 2>&1
expect_eq 'auto on: the override is cleared' '' "$(cat "$RUN/manual" 2>/dev/null)"
expect_eq 'auto on: the rule is applied immediately' power-saver "$(cat "$STUB/profile")"

# `set` refuses what the driver does not offer, and never reaches the driver.
reset_machine
add_ac 1
out=$(op set turbo 2>&1)
expect_eq 'set: an unknown profile is refused' 2 "$?"
expect_in 'set: the refusal names the three profiles' 'performance, balanced and power-saver' "$out"
expect_eq 'set: nothing was asked of the driver' 0 "$(wc -l <"$STUB/sets")"
out=$(STUB_PROFILES='balanced power-saver' op set performance 2>&1)
expect_eq 'set: a profile the driver does not list is refused' 2 "$?"
expect_in 'set: that refusal lists what is offered' 'it offers balanced, power-saver' "$out"

# A machine where the unit has not created /run/otter/power: the profile still
# changes, and the person is told the rule will re-apply. It never lies about
# having recorded something it did not.
reset_machine
add_ac 1
mkdir -p "$RUN"
chmod 0555 "$RUN"
out=$(op set performance 2>&1)
chmod 0755 "$RUN"
expect_eq 'set: an unrecordable override still sets the profile' performance "$(cat "$STUB/profile")"
expect_in 'set: and says the rule will re-apply' 'could not be recorded' "$out"

# With the rule off nothing is going to move the profile again, so there is no
# override to record.
reset_machine
add_ac 1
op auto off >/dev/null 2>&1
rm -f "$RUN/manual"
op set performance >/dev/null 2>&1
expect_eq 'set with auto off: the profile is set' performance "$(cat "$STUB/profile")"
expect_eq 'set with auto off: no override is recorded' '' "$(cat "$RUN/manual" 2>/dev/null)"

# A driver that stops answering is reported, not swallowed: the unit that runs
# apply is the only thing that would notice.
reset_machine
add_ac 0
add_battery 30 Discharging
: >"$STUB/set_fails"
out=$(op apply 2>&1)
expect_eq 'apply: a driver that refuses fails the apply' 1 "$?"
expect_in 'apply: and says which call failed' "could not set 'power-saver'" "$out"
rm -f "$STUB/set_fails"

# --- the escape hatch ------------------------------------------------------

reset_machine
add_ac 0
add_battery 40 Discharging
printf 'performance\n' >"$STUB/profile"
op auto off >/dev/null 2>&1
expect_eq 'auto off: the policy file is written' 'OTTER_POWER_AUTO="off"' "$(cat "$ETC/power.conf")"
op apply >/dev/null 2>&1
expect_eq 'auto off: apply touches nothing' 0 "$(wc -l <"$STUB/sets")"
out=$(op status --json 2>&1)
expect_eq 'auto off: status is healthy, nothing is owed' 0 "$?"
expect_eq 'auto off: wanted is null' null "$(printf '%s' "$out" | jq -r '.wanted')"
expect_in 'auto off: the reason says the rule is off' 'the AC rule is off' "$(printf '%s' "$out" | jq -r '.reason')"
# Editing the file by hand is the same thing, and the default when absent is on.
op auto on >/dev/null 2>&1
expect_eq 'auto on: the policy file says on' 'OTTER_POWER_AUTO="on"' "$(cat "$ETC/power.conf")"
rm -f "$ETC/power.conf"
out=$(op status --json 2>&1)
expect_eq 'auto: a missing policy file means on' true "$(printf '%s' "$out" | jq -r '.auto')"


# --- the set that does not stick (CHA-241) ---------------------------------
#
# The daemon restores the profile it saved in /var/lib/power-profiles-daemon
# after it claims its bus name, which is the moment otter-power.service runs: a
# boot can end on a profile nobody asked for with nothing in the journal. --settle
# is what closes that window, and it has to say so when it closes nothing.
reset_machine
add_ac 0
add_battery 40 Discharging
op apply --settle 1 >/dev/null 2>&1
expect_eq "settle: a set the daemon keeps settles" 0 $?
expect_eq "settle: and it is one set, not two" 1 "$(wc -l <"$STUB/sets")"
# Back to a machine the rule has something to do on, so the set is attempted:
# a machine already on the wanted profile is not touched at all.
printf 'balanced\n' >"$STUB/profile"
: >"$STUB/sets"
: >"$STUB/logger"
printf 'performance\n' >"$STUB/steal_to"
out=$(op apply --settle 1 2>&1)
expect_eq "settle: a set the daemon takes back fails the apply" 1 $?
expect_in "settle: and names what the daemon shows instead" "the daemon shows 'performance'" "$out"
expect_eq "settle: it asks twice before giving up" 2 "$(wc -l <"$STUB/sets")"
expect_in "settle: and logs the drift, which is the evidence a boot never had" \
    "moved off" "$(cat "$STUB/logger")"
rm -f "$STUB/steal_to"
# Without --settle the apply is what udev runs: one ask, no waiting, no blocking
# of the event queue.
reset_machine
add_ac 0
add_battery 40 Discharging
printf 'performance\n' >"$STUB/steal_to"
op apply >/dev/null 2>&1
# one ask, no retry: the set landed and was taken back, and udev's child does
# not wait to find out.
expect_eq "apply: without --settle it does not wait and does not retry" 1 "$(wc -l <"$STUB/sets")"
rm -f "$STUB/steal_to"
# A machine already on the profile the rule asks for is not touched at all.
reset_machine
add_ac 0
add_battery 40 Discharging
printf 'power-saver\n' >"$STUB/profile"
op apply --settle 1 >/dev/null 2>&1
expect_eq "settle: nothing to do means no set and no wait" 0 "$(wc -l <"$STUB/sets")"

# --- one owner of the state ------------------------------------------------

# A fake tlp on PATH is the issue's own case: the installer must not end up with
# two power daemons, and at run time the command refuses rather than fighting.
reset_machine
add_ac 1
printf '#!/bin/sh\nexit 0\n' >"$BIN/tlp"
chmod +x "$BIN/tlp"
out=$(op status 2>&1)
expect_eq 'conflict: status is broken' 2 "$?"
expect_in 'conflict: the driver line names tlp' 'tlp (owns power profiles' "$out"
out=$(op status --json 2>&1)
expect_eq 'conflict: the driver field is tlp' tlp "$(printf '%s' "$out" | jq -r '.driver')"
expect_eq 'conflict: no profile is claimed' null "$(printf '%s' "$out" | jq -r '.profile')"
expect_eq 'conflict: nothing can be healthy' false "$(printf '%s' "$out" | jq -r '.healthy')"
out=$(op set balanced 2>&1)
expect_eq 'conflict: set refuses' 2 "$?"
expect_in 'conflict: set names the owner' 'tlp owns power profiles' "$out"
op apply >/dev/null 2>&1
expect_eq 'conflict: apply asks the driver for nothing' 0 "$(wc -l <"$STUB/sets")"
rm -f "$BIN/tlp"

# The installer's record is the same fact when the binary is not on this PATH.
reset_machine
add_ac 1
printf 'auto-cpufreq\n' >"$RECORD"
out=$(op status --json 2>&1)
expect_eq 'recorded conflict: reported as the driver' auto-cpufreq "$(printf '%s' "$out" | jq -r '.driver')"

# The package refuses the same set the command knows about, so a chroot install
# cannot create two owners either.
conflicts=$(sed -nE "s/^conflicts=\((.*)\)$/\1/p" "$pkgdir/PKGBUILD")
for daemon in tlp auto-cpufreq tuned tuned-ppd tlp-pd system76-power; do
    expect_in "package conflicts name $daemon" "'$daemon'" "$conflicts"
done
# The driver and its importer are installed by the installer, not by makepkg:
# a build host must not need a power daemon to compile one shell file (the same
# rule otter-wifi gives for NetworkManager). The package names both, and the
# installer's own test asserts it installs all three.
optdeps=$(awk '/^optdepends=\(/{f=1} f{print} f&&/\)$/{exit}' "$pkgdir/PKGBUILD")
expect_in 'package names the driver it drives' 'power-profiles-daemon' "$optdeps"
expect_in 'package names powerprofilesctl own importer' 'python-gobject: what powerprofilesctl imports' "$optdeps"

# --- the three agree -------------------------------------------------------

# powerprofilesctl, the D-Bus property the Plasma applet draws, and this
# command's own answer. The test fails if any two disagree.
reset_machine
add_ac 0
add_battery 60 Discharging
printf 'power-saver\n' >"$STUB/profile"
out=$(op status --json 2>&1)
expect_eq 'parity: status is healthy' 0 "$?"
expect_eq 'parity: console profile' power-saver "$(printf '%s' "$out" | jq -r '.profile')"
expect_eq 'parity: the D-Bus property the applet reads' power-saver \
    "$(printf '%s' "$out" | jq -r '.dbus_profile')"
expect_eq 'parity: available profiles come from the daemon' \
    'performance,balanced,power-saver' "$(printf '%s' "$out" | jq -r '.available | join(",")')"

# A second daemon answering one path and not the other: the case a window and a
# console disagree about, caught as a check instead of as a bug report.
printf 'balanced\n' >"$STUB/dbus_override"
out=$(op status 2>&1)
expect_eq 'parity: a disagreement is degraded' 1 "$?"
expect_in 'parity: the line names both values' 'powerprofilesctl says power-saver' "$out"
expect_in 'parity: and what the applet reads' 'says balanced' "$out"
rm -f "$STUB/dbus_override"

# A bus that cannot be read is not a pass: unknown counts as degraded.
: >"$STUB/dbus_unreadable"
out=$(op status 2>&1)
expect_eq 'parity: an unreadable bus is degraded' 1 "$?"
expect_in 'parity: and says the check did not run' 'could not be read' "$out"
rm -f "$STUB/dbus_unreadable"

# The rule asks for something the driver is not showing: that is the whole
# point of the status line, so it must not report healthy.
reset_machine
add_ac 0
add_battery 50 Discharging
printf 'balanced\n' >"$STUB/profile"
out=$(op status --json 2>&1)
expect_eq 'drift: the rule is not applied yet, so status is degraded' 1 "$?"
expect_eq 'drift: wanted is still named' power-saver "$(printf '%s' "$out" | jq -r '.wanted')"
expect_eq 'drift: the exit field matches the code' 1 "$(printf '%s' "$out" | jq -r '.exit')"

# --- no working driver -----------------------------------------------------

reset_machine
add_ac 1
out=$(op_without_driver status 2>&1)
expect_eq 'no driver: status is broken' 2 "$?"
expect_in 'no driver: names the missing package' 'power-profiles-daemon is not installed' "$out"
out=$(op_without_driver set balanced 2>&1)
expect_eq 'no driver: set refuses' 2 "$?"

# The other half of the same lesson: with a driver answering, the suite must
# still be talking to the stub. The stub's version is its own, so a host daemon
# cannot satisfy this by accident.
reset_machine
add_ac 1
out=$(op status --json 2>&1)
expect_eq 'the suite talks to its own stub, not a host driver' 0.30-stub \
    "$(printf '%s' "$out" | jq -r '.driver_version')"

# Installed but not answering is a different sentence, and also broken.
reset_machine
add_ac 1
: >"$STUB/get_fails"
out=$(op status 2>&1)
expect_eq 'driver silent: status is broken' 2 "$?"
expect_in 'driver silent: names the unit to check' 'power-profiles-daemon.service running' "$out"

# --- the JSON contract (schema 1) ------------------------------------------
#
# otter-verify asserts a reinstalled machine against this object, so the field
# set is a contract: it may gain fields, never lose or rename one, and the doc
# table has to name every field that is emitted. Both halves are checked here,
# because a contract that drifts from its table is worse than no table.

reset_machine
add_ac 1
add_battery 70 Charging
out=$(op status --json 2>&1)
expect_eq 'json: schema 1' 1 "$(printf '%s' "$out" | jq -r '.schema')"
expect_eq 'json: exactly these top-level fields' \
    'auto available dbus_profile driver driver_version epp exit governor healthy installed manual power_supply profile reason role schema version wanted' \
    "$(printf '%s' "$out" | jq -r 'keys | join(" ")')"
expect_eq 'json: and these under power_supply' 'ac adapter battery mains percent status' \
    "$(printf '%s' "$out" | jq -r '.power_supply | keys | join(" ")')"
doc=$(cat "$pkgdir/README.md")
for field in $(printf '%s' "$out" | jq -r 'keys | .[]'); do
    expect_in "json: $field is documented" "\`$field\`" "$doc"
done
supply_doc=$(printf '%s\n' "$doc" | grep '^| `power_supply`')
for field in $(printf '%s' "$out" | jq -r '.power_supply | keys | .[]'); do
    expect_in "json: power_supply.$field is in the documented shape" "$field" "$supply_doc"
done
# `reason` is the point of the object: a verifier that gets a blank one learns
# nothing about a machine that is not doing what its role asks.
expect_eq 'json: the reason is never empty' false "$(printf '%s' "$out" | jq -r '.reason == ""')"

# --- with a live driver, where there is one --------------------------------
#
# Everything above stubs the driver, which is what makes it a test at all. This
# case is the opposite and exists because of a real failure: the first machine
# this suite ran on had power-profiles-daemon installed, and three tests that
# had hidden the stub behind PATH were asserting the host's daemon instead of
# the fake one. So the suite names its own driver everywhere else, and here it
# deliberately reads the machine's.
#
# It is read-only - no `set`, no `apply` - because check() must never change the
# profile of the host that built the package. Where there is no daemon (CI) it
# skips and says so rather than counting a pass it did not observe.
live=
if command -v powerprofilesctl >/dev/null 2>&1; then
    live=$(powerprofilesctl get 2>/dev/null || true)
fi
if [[ -z $live ]]; then
    skipped=$((skipped + 1))
    printf 'SKIP live driver: no power-profiles-daemon answering on this host (CI): the stubs above are the test here\n'
else
    reset_machine
    add_ac 1
    add_battery 70 Charging
    out=$(PATH=/usr/bin:/bin STUB_STATE=$STUB OTTER_POWER_SYSFS=$SYS OTTER_POWER_ETC=$ETC \
        OTTER_POWER_RUN=$RUN OTTER_POWER_CPUFREQ=$CPU OTTER_POWER_DRIVER_RECORD=$RECORD \
        bash "$prog" status --json 2>/dev/null)
    expect_eq 'live driver: it is the one in charge' power-profiles-daemon \
        "$(printf '%s' "$out" | jq -r '.driver')"
    expect_eq 'live driver: a real version is read' true \
        "$(printf '%s' "$out" | jq -r '.driver_version != null')"
    expect_eq 'live driver: a real active profile is read' true \
        "$(printf '%s' "$out" | jq -r '.profile != null')"
    expect_eq 'live driver: the console and the applet read the same value' \
        "$(printf '%s' "$out" | jq -r '.profile')" \
        "$(printf '%s' "$out" | jq -r '.dbus_profile')"
    expect_eq 'live driver: it offers balanced' true \
        "$(printf '%s' "$out" | jq -r '(.available | index("balanced")) != null')"
fi

# --- the wiring that makes the cable an event ------------------------------

rules=$(cat "$pkgdir/files/60-otter-power.rules")
expect_in 'udev: matches the power_supply subsystem' 'SUBSYSTEM=="power_supply"' "$rules"
expect_in 'udev: matches the Mains adapter' 'ATTR{type}=="Mains"' "$rules"
expect_in 'udev: matches a USB-C adapter' 'ATTR{type}=="USB"' "$rules"
expect_in 'udev: runs otter-power from an absolute path' 'RUN+="/usr/bin/otter-power apply"' "$rules"
expect_in 'udev: fires on change' 'ACTION=="change"' "$rules"
expect_not_in 'udev: does not also fire on the boot coldplug' 'ACTION=="add"' "$rules"
expect_eq 'udev: one rule per adapter type' 2 "$(printf '%s\n' "$rules" | grep -c 'RUN+=')"

unit=$(cat "$pkgdir/files/otter-power.service")
expect_in 'unit: applies the rule' 'ExecStart=/usr/bin/otter-power apply' "$unit"
expect_in 'unit: and waits for the daemon to have finished restoring its own state' \
    'ExecStart=/usr/bin/otter-power apply --settle' "$unit"
expect_in 'udev: the event path does not wait (it must not block the event queue)' \
    'RUN+="/usr/bin/otter-power apply"' "$rules"
expect_in 'unit: runs after the driver' 'After=power-profiles-daemon.service' "$unit"
expect_in 'unit: starts with the driver, not with a target' \
    'WantedBy=power-profiles-daemon.service' "$unit"
expect_in 'unit: restarts with the driver' 'PartOf=power-profiles-daemon.service' "$unit"
expect_in 'unit: creates the override file writable for the desktop user' \
    'ExecStartPre=/usr/bin/install -m 0666 /dev/null /run/otter/power/manual' "$unit"
expect_not_in 'unit: does not use RuntimeDirectory, which a oneshot removes' \
    'RuntimeDirectory=otter' "$unit"

dropin=$(cat "$pkgdir/files/50-otter.conf")
expect_eq 'drop-in: resets upstream ordering with an empty After' 1 \
    "$(printf '%s\n' "$dropin" | grep -cx 'After=')"
expect_eq 'drop-in: orders after upower instead' 1 \
    "$(printf '%s\n' "$dropin" | grep -cx 'After=upower.service')"

# The package ships its own enablement, so a chroot install needs no
# `systemctl enable` and a server without graphical.target still starts PPD.
expect_in 'package: enables the driver on every role' \
    'multi-user.target.wants/power-profiles-daemon.service' "$(cat "$pkgdir/PKGBUILD")"
expect_in 'package: pulls the policy unit in with the driver' \
    'power-profiles-daemon.service.wants/otter-power.service' "$(cat "$pkgdir/PKGBUILD")"
expect_in 'package: installs the udev rule' 'usr/lib/udev/rules.d/60-otter-power.rules' \
    "$(cat "$pkgdir/PKGBUILD")"
expect_in 'package: the policy file is a backup' "backup=('etc/otter/power.conf')" \
    "$(cat "$pkgdir/PKGBUILD")"

# systemd is the judge of the unit file, where it exists: a directive this
# systemd does not know is a unit that silently does not do what it says. The
# root is a stand-in for the installed machine (this runs on a host without the
# daemon), and only otter-power.service is verified - power-profiles-daemon's own
# unit needs its own binary and socket to load, which is upstream's business.
if command -v systemd-analyze >/dev/null 2>&1; then
    root=$tmp/root
    mkdir -p "$root/usr/bin" "$root/usr/lib/systemd/system/power-profiles-daemon.service.d"
    for exe in otter-power install; do
        printf '#!/bin/sh\nexit 0\n' >"$root/usr/bin/$exe"
        chmod +x "$root/usr/bin/$exe"
    done
    cp "$pkgdir/files/otter-power.service" "$root/usr/lib/systemd/system/"
    cp "$pkgdir/files/50-otter.conf" \
        "$root/usr/lib/systemd/system/power-profiles-daemon.service.d/"
    cat >"$root/usr/lib/systemd/system/power-profiles-daemon.service" <<'EOF'
[Unit]
Description=Power Profiles daemon
Conflicts=tuned.service tlp.service auto-cpufreq.service system76-power.service
After=multi-user.target display-manager.target
[Service]
Type=dbus
BusName=org.freedesktop.UPower.PowerProfiles
ExecStart=/usr/lib/power-profiles-daemon
[Install]
WantedBy=graphical.target
EOF
    out=$(systemd-analyze verify --root="$root" --man=no otter-power.service 2>&1)
    expect_eq 'systemd: it accepts otter-power.service' 0 "$?"
    expect_eq 'systemd: and says nothing about it' '' "$out"
fi

# --- the report ------------------------------------------------------------

if ((fail)); then
    printf 'otter-power: %d passed, %d failed\n' "$pass" "$fail"
    printf 'failed: %s\n' "$FAILED"
    exit 1
fi
if ((skipped)); then
    printf 'otter-power: %d checks passed, %d skipped\n' "$pass" "$skipped"
else
    printf 'otter-power: %d checks passed\n' "$pass"
fi
