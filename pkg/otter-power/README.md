# otter-power

The one verb that owns this machine's power profile.

Otter ships to two machines with opposite needs: a laptop that should be quiet
and cool on battery, and a home server that should stay out of its own way.
`otter-power` is the policy between the role and the driver: **one driver**
(`power-profiles-daemon`, which Plasma's power applet and `powerprofilesctl`
already speak), **one rule by role**, and a `status` that says *why* the profile
is what it is. GitHub #124, milestone v0.2.

    otter-power status [--json]
    otter-power set <performance|balanced|power-saver>
    otter-power auto on|off

## The rule, by role

| role | on AC | on battery | reasoned from |
| --- | --- | --- | --- |
| client | `balanced` | `power-saver` | `/etc/otter/host.conf`'s `OTTER_ROLE` |
| server | `performance` | `performance` | the same line — and no battery is read at all |

A client with no AC adapter device (a desktop) is treated as mains and stays
`balanced`. A machine whose `host.conf` has no role gets **no** rule: `status`
says so and exits `1` rather than inventing a policy.

The switch is an event. `/usr/lib/udev/rules.d/60-otter-power.rules` runs
`otter-power apply` on a `change` to a `Mains` or `USB` power supply, so a cable
moved takes effect on the event rather than up to a poll later.

The daemon never moves the **profile** on a battery event: its introspection says
`ActiveProfile` changes automatically only for a *hold*. Its CPU driver does
react to the cable *below* the profile — observed on the laptop this was written
on, `energy_performance_preference` reads `balance_performance` on AC and
`balance_power` on battery while `ActiveProfile` stays `balanced` — which is why
`status` prints the EPP next to the profile instead of hiding it. So the profile
is ours to move and the driver's own bias stays where it belongs, but "the daemon
does nothing on battery" would be the wrong lesson to take from it.

## Overriding it

- `otter-power set power-saver` — **this boot**. It sets the profile through the
  daemon (so the applet agrees immediately) and records an override in
  `/run/otter/power/manual`, which is tmpfs: the next boot applies the rule
  again. The rule deliberately stops moving the profile while the override is
  in force, or the next cable move would undo a person's explicit choice
  seconds later. `otter-power auto on` clears it and re-applies the rule.
- `otter-power auto off` — **permanently**. The rule never touches the profile
  again; the applet, `powerprofilesctl` and `otter-power set` decide, and
  `status` reports what they chose. It writes `OTTER_POWER_AUTO="off"` in
  `/etc/otter/power.conf` and needs root, because it is machine policy.
  `otter-power auto on` turns it back on, clears any override, and applies the
  rule immediately.

Neither verb is a new install question: `otter-installer` asks nothing and both
roles get the same defaults.

## Why not a second daemon

`tlp`, `auto-cpufreq`, `tuned(-ppd)`, `tlp-pd` and `system76-power` set
governors, EPP or the whole profile API themselves. Two of them and "what
profile is this machine on" has two answers — the UI/console disagreement this
distro keeps filing. So:

- the package **conflicts** with every one of them, and depends on
  `power-profiles-daemon`;
- `otter-installer` checks the target before installing and, finding one,
  installs **neither** `power-profiles-daemon` nor this package, prints which
  daemon won, and records it in `/var/lib/otter/power-driver`;
- at run time `status` reports the foreign daemon (`driver: tlp`), says the
  profile is not readable, and exits `2`; `set` refuses and names it. `apply`
  does nothing at all.

`cachyos-settings` is not one of these: it has no power daemon, and its
`game-performance` script *calls* `powerprofilesctl`, i.e. it is a consumer of
this driver, not a rival.

## The three must agree

`powerprofilesctl get`, the D-Bus `ActiveProfile` property that Plasma's power
applet draws (`powerdevil_powerprofileaction.so`, `libbatterymonitorplugin.so`),
and `otter-power status` are read on every `status` run, not just in tests:
`status --json` carries `profile`, `dbus_profile` and the console's own value,
and a disagreement between the first two is exit `1` with a `disagree:` line.
A second daemon answering one path and not the other is exactly the case that
makes a window and a console disagree, and it is cheap to catch here.

## Two defects this package exists for

Both were found by reading the real packages, not by testing, and both are the
kind of thing that reads as "the feature is broken" instead of "the plumbing is
wrong". They are why the drop-in and the installer's package list look the way
they do.

**A server would never have started the daemon.** `power-profiles-daemon` 0.30's
own unit is:

    [Unit]
    After=multi-user.target display-manager.target
    [Install]
    WantedBy=graphical.target

A client reaches `graphical.target` through SDDM, so upstream's enablement works
there. A server's final target is `multi-user.target` and it has no display
manager, so `graphical.target` is never reached, the daemon never starts, and the
machine keeps whatever governor the kernel booted with — while `otter-power
status` reports "not running" and nothing else is wrong. Adding the unit to
`multi-user.target.wants` *without* touching the ordering is worse than doing
nothing: `After=multi-user.target` plus being *wanted by* `multi-user.target` is
an ordering cycle. Hence `50-otter.conf`, which resets `After=` (an empty
assignment is the only way to remove an ordering in a drop-in) and orders after
`upower.service` instead, plus the package-owned `multi-user.target.wants` link.

**`powerprofilesctl` can be installed and still be a traceback.** The CLI is a
Python script (`from gi.repository import Gio, GLib`) and the daemon package lists
`python-gobject` only as an **optdepends**. So `powerprofilesctl get` on a machine
that installed just `power-profiles-daemon` prints `ModuleNotFoundError: No module
named 'gi'`, the daemon runs fine, and every check that shells out to the CLI
fails for a reason that has nothing to do with power. That is why
`otter-installer`'s `lib/power.sh` installs `power-profiles-daemon
python-gobject otter-power` as one list, and why `status` says "is
power-profiles-daemon installed" rather than "the driver is broken".

## The JSON contract

`status --json` is **schema 1** and is offered to anything that wants to assert a
machine's power state — `otter-verify` after a reinstall is the first consumer.
Within schema 1 a field is never removed or renamed; a field that cannot be read
is `null` with `reason` saying why, never an omitted key.

| field | type | meaning |
| --- | --- | --- |
| `schema` | number | `1` |
| `version` | string | the `otter-power` package version that produced this |
| `role` | string or null | `client`, `server`, or null when `/etc/otter/host.conf` has no usable `OTTER_ROLE` |
| `driver` | string or null | `power-profiles-daemon`, the foreign daemon that owns power profiles, or null when there is no working driver |
| `installed` | boolean | `powerprofilesctl` exists on this machine |
| `driver_version` | string or null | the daemon's own version, from `powerprofilesctl version` |
| `profile` | string or null | the active profile the console reads (`powerprofilesctl get`) |
| `wanted` | string or null | what the role's rule asks for, after the override and `auto` are applied; null when nothing is owed |
| `dbus_profile` | string or null | the D-Bus `ActiveProfile` property — the value the Plasma applet draws |
| `available` | array of strings | the profiles the daemon offers, in its order; empty when it cannot be asked |
| `auto` | boolean | the AC/battery rule is on |
| `manual` | string or null | the per-boot override, if one was recorded |
| `reason` | string | one sentence saying *why* the profile is what it is; never empty |
| `power_supply` | object or null | `{ac, mains, adapter, battery, percent, status}` on a client; `null` on a server, which does not read a battery at all |
| `governor` | string or null | `scaling_governor` of cpu0 |
| `epp` | string or null | `energy_performance_preference` of cpu0 |
| `exit` | number | the same 0/1/2 `status` returns |
| `healthy` | boolean | `exit == 0` |

`power_supply.ac` is the boolean the rule works from; `adapter` is the raw
sysfs answer (`online`, `offline`, `none`) and `mains` is `ac` with the
battery-status fallback applied, so a machine that hides its adapter is still
explainable.

A verifier should assert, per role:

- `role` matches the install, and `driver` is `power-profiles-daemon` (**not**
  a foreign daemon, and not null — a reinstall that pulled in tlp fails here);
- `auto` is true unless a person turned it off;
- `wanted` is what the role asks for: a client on AC `balanced` / on battery
  `power-saver`, a server `performance`;
- `profile` equals `dbus_profile` (UI and console agree — the disagreement this
  command exists to catch);
- on a server, `power_supply` is `null`, which is the "no battery logic" promise
  made machine-checkable.

Do not assert `exit == 0`: a machine whose rule has not been applied yet (first
boot, driver started a second ago, a manual override in force) is honestly `1`,
and a verifier that demands `0` will report a working machine as broken. Assert
`exit != 2` and the fields above.

## Files

    /usr/bin/otter-power
    /usr/lib/udev/rules.d/60-otter-power.rules
    /usr/lib/systemd/system/otter-power.service
    /usr/lib/systemd/system/power-profiles-daemon.service.d/50-otter.conf
    /usr/lib/systemd/system/multi-user.target.wants/power-profiles-daemon.service
    /usr/lib/systemd/system/power-profiles-daemon.service.wants/otter-power.service
    /etc/otter/power.conf            (backup: a person's setting)
    /run/otter/power/manual          (this boot's override, created by the unit)

The package ships its own enablement links. A chroot install — which is what
`otter-installer` does — needs no `systemctl enable`, and a server that never
reaches `graphical.target` still starts the driver: upstream's unit is
`WantedBy=graphical.target` with `After=multi-user.target`, which is a machine
that finishes booting and never runs it. `50-otter.conf` resets that ordering
(the only way to remove one in a drop-in) and the `multi-user.target.wants` link
puts it on the boot path. Applying the rule *before* the daemon exists would
fail silently, which is the one outcome a power policy may not have, so
`otter-power.service` is pulled in by `power-profiles-daemon.service` itself
rather than by a target.

## Exit codes and `--json`

`status` follows `otter-status`: `0` healthy, `1` degraded (the rule asks for a
profile the daemon is not showing, the UI and console disagree, or no role is
recorded), `2` broken or misuse (no working driver, another daemon in charge,
bad argument).

`--json` is one object, schema 1 — the contract table above — offered to the
control panel as an optional field rather than added to `otter-status --json`
(that contract is #118's):

```json
{
  "schema": 1, "version": "0.1.0", "role": "client",
  "driver": "power-profiles-daemon", "installed": true, "driver_version": "0.30",
  "profile": "power-saver", "wanted": "power-saver", "dbus_profile": "power-saver",
  "available": ["performance", "balanced", "power-saver"],
  "auto": true, "manual": null,
  "reason": "client role on battery: the rule asks for power-saver",
  "power_supply": {"ac": false, "adapter": "offline", "battery": true,
                   "percent": 55, "status": "Discharging"},
  "governor": "powersave", "epp": "balance_performance",
  "exit": 0, "healthy": true
}
```

`power_supply` is `null` on a server: nothing about that profile depends on a
battery, and a field that is read but never used is how a "no battery logic"
promise rots. `role`, `driver`, `profile`, `wanted`, `dbus_profile`, `manual`,
`governor` and `epp` are `null` when they genuinely are absent.

## Tests

`tests/run.sh` runs in `makepkg check()` with no root, no daemon, no laptop: a
fake `/sys/class/power_supply`, stubs for `powerprofilesctl`, `busctl` and
`logger`, and every path the command reads overridable through
`OTTER_POWER_SYSFS`, `OTTER_POWER_ETC`, `OTTER_POWER_RUN`, `OTTER_POWER_CPUFREQ`
and `OTTER_POWER_PPDCTL`. It proves the AC/battery rule in both roles, that a
server never reads a battery, the per-boot override and its re-arming, the
`auto off` escape hatch, the refusal when a fake `tlp` is present (and the
package's own conflict list against the same names), the UI/console parity check
including the disagreement case, and the unit/udev wiring.

**The suite names its own driver, and never the host's.** That is a lesson with a
date on it: the first machine this ran on for real had
`power-profiles-daemon` installed, and three "no driver" cases that had hidden the
stub behind `PATH` started asserting the host's live daemon instead — 126 passed,
3 failed, on a machine where the package was fine. So `OTTER_POWER_PPDCTL` is
always set, the absent-driver cases point it at a path that does not exist, the
stub's version is `0.30-stub` so a host daemon cannot satisfy a test by accident,
and one case asserts the stub is what answered.

The last case runs the **opposite** way: where the host has a live daemon it reads
it (read-only — `check()` must never change the profile of the machine that built
the package) and asserts that `status` sees it and that the console and the D-Bus
property agree; where there is none, as in CI, it prints a `SKIP` line and is
counted as skipped rather than as a pass it did not observe.

The real hardware path — a cable moved on a laptop, with the profile actually
changing — is proven on Charlie's machine, not in this test.

## When it is not the profile the rule asks for

The rule runs at boot (`otter-power.service`) and on a power-supply `change`
event (the udev rule). Anything else that moves the profile — the Plasma applet,
a script, `powerprofilesctl`, another daemon — moves the *same* state, and with
the rule on, that is a disagreement: `otter-power status` exits `1` and says
which is which, and `otter-verify` prints

    FAIL power   the rule asks for 'power-saver' and the daemon shows 'performance':
                 the rule took at boot and something outside otter-power moved the
                 profile since; otter-power apply puts it back now

`otter-power apply` is the fix, and it is not a compromise: it is what the rule
itself does. A choice a person wants to keep is `otter-power set <profile>` (this
boot) or `otter-power auto off` (until they turn it back on).

This is a measured case, not a hypothetical. On a client installed whole-disk on
2026-12-11 the boot apply did nothing because the profile was already correct,
and the machine read `performance` with the rule asking `power-saver` for the
rest of the session: no journal line, no re-assert, and a verify failure that
read like a broken rule (CHA-241). Two things came out of it:

- **`apply --settle SECONDS`** (the boot unit uses `--settle 15`). The daemon
  claims its bus name *before* it finishes restoring the profile it saved in
  `/var/lib/power-profiles-daemon/state.ini`, so a set issued the instant the
  name appears can be taken back by the daemon a moment later, with nothing in
  the journal. `--settle` watches `ActiveProfile` for the bounded window, asks
  once more if it moved, and then *reports* a daemon that will not hold the value
  instead of waiting forever. The udev path stays a single ask: a `RUN` child
  must never block the event queue.
- **The sentence.** "the rule has not taken" described the symptom and hid the
  cause. `status` and `otter-verify` now say that something outside otter-power
  moved the profile since boot, and name the command that puts it back.

## What it deliberately does not do

- No suspend, hibernate, lid-close or idle policy: that is the next unit, and it
  consumes this one's event source.
- No fan curves, undervolting, `thermald` tuning or manual per-core EPP: PPD and
  the CPU driver own those.
- No GPU power switching.
- It does not add a `power` block to `otter-status --json`: #118 owns that
  contract, and this package offers its object instead.
