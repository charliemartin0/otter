# otter-monkey-top — what Monkey is doing right now

A read-only [ratatui](https://ratatui.rs) terminal UI over Monkey's
`GET /activity` snapshot (activity contract version 1, `docs/activity.md` in
`charliemartin0/monkey`). It runs on the server console or over SSH, and it is
a terminal application only: no Rune, no wgpu, no seat — ratatui + crossterm,
one HTTP/1.1 `GET /activity` per poll over `monkeyd`'s unix socket.

```sh
otter-monkey-top                                  # default socket, 1 s poll
otter-monkey-top --socket /var/lib/otter/monkey/monkey.sock
OTTER_MONKEY_SOCKET=/run/monkey.sock otter-monkey-top
otter-monkey-top --interval-ms 250                # poll faster (100..=600000 ms)
```

## Where the socket is

The default follows Monkey's own `default_state_root()` in `crates/monkeyd/src/lib.rs`
(and its `monkeyd --help`): `$MONKEY_STATE`, else `$XDG_DATA_HOME/monkey`, else
`~/.local/share/monkey`, with `monkey.sock` inside — so an unprivileged Monkey
running as the login user is found at `~/.local/share/monkey/monkey.sock`
without any flags.

Resolution order:

1. `--socket PATH` (`-s`, or `--socket=PATH`)
2. `$OTTER_MONKEY_SOCKET`, then `$MONKEY_SOCKET` (a socket path directly)
3. `$MONKEY_STATE/monkey.sock`
4. `$XDG_DATA_HOME/monkey/monkey.sock`
5. `~/.local/share/monkey/monkey.sock`
6. `monkey-state/monkey.sock` (Monkey's last-resort relative state root)

Monkey's docs note that a server install may run `monkeyd --state
/var/lib/otter/monkey`; in that case point the TUI at
`/var/lib/otter/monkey/monkey.sock` with `--socket` or
`$OTTER_MONKEY_SOCKET`. The socket is mode `0600` in a `0700` state root, so
run `otter-monkey-top` as the account that owns it (the daemon's user).

## Views

Seven tabs, `1`–`7` or Tab / Shift-Tab, scrolled with Up/Down (`k`/`j`),
PgUp/PgDn, Home/End:

| # | View | What it shows |
|---|------|---------------|
| 1 | **Health** | `monkeyd` version, uptime, live turn count, selected engine, managed/probe TTL/config error, every engine's cached probe status + version + detail, and an at-a-glance count of the other sections |
| 2 | **Roster** | every bot (root first) and its threads: project, status (`working`/`waiting`/`idle`), unread + unread count, open asks |
| 3 | **Works** | live turns in flight (conversation and dispatch): status, streaming/settled/pending-async flags, context %, text, thinking and thinking blocks with durations, progress (steps, last tool, last activity), per-tool list with status, duration, exit code and tail; tool totals |
| 4 | **Dispatches** | per bot: total, active and recent rows bounded by `per_bot_limit`; each with state, time, duration, branch, cost, applied flag, issue, assignment, result summary, failure reason, live progress and pull request |
| 5 | **Inbox** | pending child questions (parent/origin bot, dispatch, thread), open escalations (`child-escalation-*`), and every open ask with detail, options, bot/project/thread and bot proposal |
| 6 | **Routines** | the `run_history_stored=false` notice and the daemon's own note, each routine (project, schedule, enabled, due, last run, next due, prompt) and recent routine wake entries |
| 7 | **Done** | recently completed issues across projects: completion time, title, qualified id, project, assignee, pull request |

A sticky header shows the connection state (`connected` / `disconnected` /
`disconnected (showing last good snapshot)`), socket path, paused flag, and
when connected the daemon version, uptime, live turns and selected engine.

Keys: `r` poll `/activity` now; `p` or Space pause/resume polling; `?` or `h`
help; `q`, Esc or Ctrl-C quit. The layout is readable at 80x24 and comfortable
at 120x40; tiny terminals drop the tabs and footer rather than panicking.

## Failure behaviour

- Polls `GET /activity` every `--interval-ms` (default 1000 ms).
- A missing socket, refused connection, HTTP error, truncated response or bad
  JSON is a visible **DISCONNECTED** state naming the socket and the error; the
  TUI keeps retrying and never exits.
- After an outage it keeps rendering the last good snapshot, marked
  `disconnected (showing last good snapshot)`, so the screen does not blank
  when the daemon restarts.
- The terminal is restored (raw mode off, alternate screen left) on `q`/Esc/
  Ctrl-C, on errors and through a panic hook.
- Unknown JSON keys are ignored and missing optional fields default to empty
  (`Snapshot` is fully `#[serde(default)]`); a document whose root is not a
  JSON object is rejected as bad JSON.

## Read-only and bounded

The only request it ever sends is `GET /activity`. It never calls any mutating
route, spawns nothing, and writes no file. Polling at 1 s matches the contract's
intended consumer; `GET /activity` runs no `gh` subprocess and no engine
process, and engine probes are cached in the daemon for 60 s.

## Build and test

```sh
cd pkg/otter-monkey-top
cargo test --locked
cargo clippy --all-targets -- -D warnings
cargo fmt --check
```

Tests (32):

- `tests/client.rs` (9): the HTTP/1.1 unix-socket client against a stub daemon
  on a real socket — populated and empty fixtures, missing `Content-Length`,
  short body, non-200, truncated response, missing socket, server closing
  without answering — plus socket-path resolution for every env variable.
- `tests/render.rs` (21): ratatui `TestBackend` renders of every tab at 80x24
  and 120x40 over `tests/fixtures/empty.json` and `populated.json` (shaped from
  `docs/activity.md`), a bounded 25-row dispatch list that scrolls to the end,
  unknown keys and a minimal document, the disconnected state, the
  last-good-snapshot outage state, tiny terminals down to 0x0, help overlay,
  keyboard navigation and quit keys.
- `app/main.rs` (2): argument parsing.

`tests/fixtures/*.json` are hand-built snapshots following contract version 1
(`charliemartin0/monkey` `docs/activity.md`, byte-identical to the shared
contract in the Otter workspace); no daemon is needed to run the tests.

## Package

`pkg/otter-monkey-top/PKGBUILD` builds the release binary with `--locked`,
runs `cargo test --release --locked` in `check()`, and installs
`/usr/bin/otter-monkey-top` plus this README under
`/usr/share/doc/otter-monkey-top/`. It is on the server role's package list
(`pkg/otter-installer/lib/role.sh`, `server_role_packages`). The docs are in
`docs/monkey-top.md`.
