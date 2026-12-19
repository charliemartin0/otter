# `otter-monkey-top` — watch what Monkey is working on

A server-role terminal UI that shows the Monkey daemon's state at a glance: the
health header, the bot/thread roster, works in flight, active and recent
dispatches, pending child questions and open asks, routines, and recently
completed issues. It is read-only and consumes Monkey's `GET /activity`
snapshot endpoint (activity contract version 1, `docs/activity.md` in
`charliemartin0/monkey`).

```sh
otter-monkey-top                                              # default socket, 1 s poll
otter-monkey-top --socket /var/lib/otter/monkey/monkey.sock   # --state install
otter-monkey-top --interval-ms 2000                           # slower poll
```

The package is `otter-monkey-top` (in the server role's package list, see
`pkg/otter-installer/lib/role.sh`), source in `pkg/otter-monkey-top/`, and the
detailed README ships at `/usr/share/doc/otter-monkey-top/README.md`.

## Where it looks

Monkey's daemon listens on `<state>/monkey.sock` where `<state>` defaults to
`$MONKEY_STATE`, else `$XDG_DATA_HOME/monkey`, else `~/.local/share/monkey`
(`monkeyd::default_state_root` in `crates/monkeyd/src/lib.rs`, and its usage
text). `otter-monkey-top` follows the same order, then appends `monkey.sock`:

1. `--socket PATH` (also `-s PATH`, `--socket=PATH`)
2. `$OTTER_MONKEY_SOCKET`, then `$MONKEY_SOCKET` (socket path directly)
3. `$MONKEY_STATE/monkey.sock`
4. `$XDG_DATA_HOME/monkey/monkey.sock`
5. `~/.local/share/monkey/monkey.sock`
6. `monkey-state/monkey.sock`

A server placement that runs `monkeyd --state /var/lib/otter/monkey` (the
documented server state root) therefore uses
`--socket /var/lib/otter/monkey/monkey.sock`. The socket is `0600` in a `0700`
state root, so run the TUI as the user that runs the daemon.

## What it shows

| Tab | Key | Content |
|-----|-----|---------|
| Health | `1` | `monkeyd` version, uptime, live turns, selected engine, managed flag, `omp_version_status`, probe TTL, config error, every engine's cached status/version/detail, plus section counts |
| Roster | `2` | bots in roster order (root first), each thread's project, status, unread count and open asks |
| Works | `3` | live turns in flight: conversation vs dispatch, flags, context %, text, thinking blocks, progress steps/tool/activity, tools with status, duration, exit code and tail |
| Dispatches | `4` | per bot: total, active and recent dispatches (state, time, duration, branch, cost, issue, assignment, summary, reason, progress, pull, applied); bounded by `per_bot_limit` |
| Inbox | `5` | pending child questions, open escalations, open asks (detail, options, proposal) |
| Routines | `6` | `run_history_stored=false` notice, routines (schedule, enabled, due, last run, next due), recent wakes |
| Done | `7` | recently completed issues newest first, with assignee and pull request |

Keys: `1`–`7` jump to a view, Tab / Shift-Tab cycle, Up/Down (`k`/`j`) and
PgUp/PgDn/Home/End scroll, `r` polls now, `p`/Space pauses or resumes polling,
`?`/`h` toggles help, `q`/Esc/Ctrl-C quits.

## When Monkey is down

The daemon being stopped, the socket missing, an HTTP error or bad JSON all
show a **DISCONNECTED** screen naming the socket and the error, and the TUI
keeps retrying every interval. If a good snapshot had arrived before the
outage, its views stay visible under a `disconnected (showing last good
snapshot)` header. The terminal is restored on quit, on error and on panic.

## Polling cost

One `GET /activity` per interval (default 1 s), the contract's intended poll.
The route takes no query parameters, changes no state, spawns no subprocess or
engine, and uses the daemon's cached engine probes (60 s TTL). Nothing is
written to disk.
