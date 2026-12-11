# Power profiles

Otter ships to two machines with opposite needs: a laptop that should be quiet
and cool on battery, and a home server that should stay out of its own way. This
is the smallest surface that makes the machine feel considered — one driver, one
rule by role, and a status line that says *why* the profile is what it is.
GitHub #124, milestone v0.2.

```sh
otter-power status                 # the profile, and the reason for it
otter-power status --json          # the same, for a script or a panel
otter-power set power-saver        # override it for this boot
otter-power auto off               # leave the profile to whoever sets it (root)
```

## The driver

`power-profiles-daemon` (PPD) is the only owner of the profile state. It is what
Plasma's power applet draws, what `powerprofilesctl` talks to, and what CachyOS's
own `game-performance` script calls. `otter-power` never sets a governor behind
it; it decides which profile PPD should be showing and asks PPD to show it.

The alternative — tlp, auto-cpufreq, tuned, system76-power — each own the same
governors and EPP themselves, so two of them installed is a machine with two
answers to "what profile is this". The package therefore **conflicts** with all
of them, and the installer checks the target first: finding one, it installs
neither PPD nor `otter-power`, prints which daemon won, and records it in
`/var/lib/otter/power-driver`. `cachyos-settings` is not one of them — it ships
no power daemon and only calls `powerprofilesctl`.

## The rule, by role

| role | on AC | on battery |
| --- | --- | --- |
| `client` | `balanced` | `power-saver` |
| `server` | `performance` | `performance` (no battery is read at all) |

The role is `OTTER_ROLE` in `/etc/otter/host.conf`, which the installer writes.
The defaults are automatic: there is no install question, and both overrides are
commands.

A client with no adapter device is read from its battery (discharging means
battery); a client with neither adapter nor battery is treated as mains. A
machine with no role recorded gets no rule, and `status` says so and exits `1`
rather than inventing one.

The switch is an **event**: a udev rule on `power_supply` (`Mains` and `USB`
adapters) runs `otter-power apply`, so pulling the cable changes the profile on
the event, not up to a poll later. PPD does not move `ActiveProfile` on a battery
event by itself — only a *hold* does that — so the profile is this rule's to move.
Its CPU driver does bias EPP below the profile (on a laptop, `balance_performance`
on AC and `balance_power` on battery while the profile reads `balanced`), which is
why `status` shows the EPP next to the profile rather than hiding it.

## Changing it

| what you want | command | lasts |
| --- | --- | --- |
| this profile now, and don't argue | `otter-power set <profile>` | this boot (the rule resumes at reboot) |
| the rule back on, now | `otter-power auto on` | until you turn it off again |
| no rule at all, ever | `sudo otter-power auto off` | until you turn it on again |
| one profile from a script | `powerprofilesctl set <profile>` | until the next power event — the rule is still on |

`set` also changes the profile through PPD, so Plasma's applet shows the new
value immediately — they are the same state, not two. It needs no password: PPD's
polkit action allows an active session to switch profiles, which is the same
permission the applet uses.

`auto off` needs root because it is machine policy, and it writes
`OTTER_POWER_AUTO="off"` in `/etc/otter/power.conf`; that file is the whole of
the policy's configuration.

## Knowing why

```
$ otter-power status
driver:   power-profiles-daemon 0.30 (running)
profile:  power-saver
wanted:   power-saver
why:      client role on battery: the rule asks for power-saver
profiles: performance balanced power-saver
supply:   AC unplugged, battery 55% (Discharging)
governor: powersave
epp:      balance_performance
policy:   auto on
exit 0: healthy
```

`why` is one sentence, always: the rule, the override, the conflict, or the
missing role. `wanted` is what the policy asks for and `profile` what PPD
reports, so "the rule says power-saver but the machine is on balanced" is
visible instead of mysterious.

`status` also reads the D-Bus `ActiveProfile` property itself — the one Plasma's
applet draws — and compares it with what `powerprofilesctl` reports. A second
daemon answering one path and not the other is exactly how a window and a
console end up disagreeing, so a disagreement is a `disagree:` line and exit `1`,
not a bug report three weeks later.

| exit | meaning |
| --- | --- |
| `0` | the machine is doing what its role asks |
| `1` | degraded: the rule asks for a profile the daemon is not showing, the UI and console disagree (or that could not be checked), or no role is recorded |
| `2` | broken: no working driver, another daemon owns power profiles, or a bad argument |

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

## What this does not cover

Suspend, hibernate, lid-close and idle policy are the next unit, and they consume
this one's event source. Fan curves, undervolting, `thermald` tuning, per-core
EPP and GPU power switching are PPD's and the CPU driver's business, not this
command's.
