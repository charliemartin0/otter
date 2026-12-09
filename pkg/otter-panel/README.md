# otter-panel

The collector: what every Otter node on this tailnet says about itself, merged
into one read-only object and served on a **unix socket**. Phase 2 of
[#118](https://github.com/charliemartin0/otter/issues/118). Design:
`docs/panel.md`.

    otter-panel snapshot     # one pass now: collect, cache, print the view
    otter-panel collect      # the daemon loop (otter-panel.service)
    otter-panel http         # one connection on stdin/stdout; systemd's job

## What the package owns

| Path | What it is |
| --- | --- |
| `/usr/bin/otter-panel` | the collector, the loop and the socket handler |
| `/usr/lib/systemd/system/otter-panel.service` | the loop: a pass every `OTTER_PANEL_INTERVAL` seconds |
| `/usr/lib/systemd/system/otter-panel.socket` | `ListenStream=/run/otter/panel.sock`, `Accept=yes` |
| `/usr/lib/systemd/system/otter-panel@.service` | one unprivileged handler per connection |
| `/etc/otter/panel.conf` | settings, all of them optional (`backup=`, so edits survive) |
| `/usr/share/doc/otter-panel/README.md` | this file |

Enable both halves; the socket starts the handler, the service fills the cache:

    sudo systemctl enable --now otter-panel.service otter-panel.socket
    curl --unix-socket /run/otter/panel.sock http://localhost/ | jq .

## How a pass works

1. **Inventory.** `tailscale status --json` lists the tailnet's members; the ones
   carrying `OTTER_PANEL_TAGS` (default `tag:raft-server tag:raft-client`) are
   Otter nodes, and the collector itself is one of them. An untagged member — a
   NAS, a phone — is not the panel's business and is never polled. The netmap is
   a *list*: this program never reads a node's tailnet state from it.
2. **Fan-out.** Every node is asked one question, in parallel, with a per-node
   timeout: `otter-status --json --contract` over `tailscale ssh` as `root` (the
   raft's documented path). The collector's own node is asked locally.
3. **Projection.** The answer is reduced to the contract's twelve members and
   stored. A node that answers with its whole `--json` (checks, hints, journal
   lines) has those dropped here: nothing a node did not choose to publish
   reaches the aggregate. `power` — the profile, the AC reading, the battery
   percent and `otter-power`'s reason — is carried with the rest and never
   re-derived here; a node whose `otter-status` predates it sends no such key, so
   its `power` is `null` (unknown), which is not the same as a machine with no
   battery. `network.wireless` — whether the machine has a radio at all — is
   carried the same way (otter#151), so the window can tell "its link is down"
   from "it has no way onto the network". An unknown member inside a known
   schema is the opposite case and is *tolerated*: the projection drops it, the
   node stays healthy and keeps everything the collector understands (otter#148's
   rule — the contract is additive, so a newer node must never cost the view a
   node).
4. **Cache.** One file per node under `/var/lib/otter/panel/nodes/`, holding the
   last good report, `last_seen` and the current error. The cache is what makes a
   dropped node render as "last seen 4m ago" instead of disappearing.
5. **View.** `$.generated_at`, `$.tailnet` (the five states, from
   `otter-tailnet status --json`), `$.counts`, and `$.nodes[]` with `name`,
   `fqdn`, `ip`, `self`, `online`, `reachable`, `error`, `last_seen`,
   `age_seconds` and `report` (the node's contract, or `null` if it has never
   answered). `$.unavailable` says why the inventory or the tailnet state is
   missing.

6. **Sessions**, from Capy's own API. A node cannot count them (`sessions: null`
   with its reason, in every node's contract), so the collector asks Capy and
   labels the number as its own: `$.sessions` is `{configured, source:
   "capy-api", scope: "fleet", project, as_of, threads, working, waiting, idle,
   failed, approvals_waiting, needs_you, stale, error, age_seconds}`. It is
   **fleet-wide**: the API lists threads with a status but no machine, so this
   count is never printed against a node. Cached like a node report — a failed
   read keeps the last count and ages it. No key, or no project id, is
   `configured: false` with the reason, never an error and never a zero.

The snapshot is written to `/run/otter/panel/snapshot.json` and served by the
socket handler. If the collector has not completed a pass yet, the socket answers
`503` with a reason rather than an empty panel.

## The socket

HTTP/1.1 over a unix socket, `GET` only, two endpoints:

| Path | What it answers |
| --- | --- |
| `/` | the merged view, as above |
| `/healthz` | `{"ok": …, "snapshot_age_seconds": …}` — `ok` when the last pass is under four intervals old |

A `POST` is `405`, anything else is `404`. The socket is mode `0666`: it is
local, it is read-only, and a read-only local socket has no auth surface to get
wrong. The handler runs as a systemd `DynamicUser` and can only read the
snapshot, so the read-only promise is enforced by the sandbox too.

## Read-only, by decision

There is no shell, no start/stop, no "restart the kit", no button that changes a
node. That is v1's decision, not an omission: a panel that can act on every
machine on a tailnet is the most valuable thing in the system to steal, and this
version does not need to be it. Anything that mutates must be a new design with
its own authorization — not a flag on this one.

## Configuration

`/etc/otter/panel.conf` is a systemd `EnvironmentFile`; every setting has a
default in the program, so an empty file is a working machine. See the file's
comments for `OTTER_PANEL_TAGS`, `OTTER_PANEL_INTERVAL`, `OTTER_PANEL_TIMEOUT`,
`OTTER_PANEL_STATE`, `OTTER_PANEL_RUN`, `OTTER_PANEL_SOCKET` and
`OTTER_PANEL_SSH_USER`. `OTTER_PANEL_TRANSPORT` is a test seam: it replaces
`tailscale ssh` with a command, which is how the tests run without a tailnet.

For the sessions count: `OTTER_PANEL_CAPY_API` (default
`https://api.capy.ai`), `OTTER_PANEL_CAPY_KEY_FILE` (default
`/etc/otter/panel-capy.key`, mode 0600) and `OTTER_PANEL_CAPY_PROJECT` (the
project the threads belong to). The key is read at request time and written to
curl on **stdin** (`curl -K -`), so it never appears in a command line, a log, a
contract or the window.

## The key is not in argv

    sudo install -o root -g root -m 0600 /dev/stdin /etc/otter/panel-capy.key

then paste the key (`capy_…`, minted under **Settings → API**) and Ctrl-D. A
`ps` on the collector shows the URL and the project, never the key: the header
travels on curl's config pipe.

## Not reached over a network

The collector is unix-socket only. It opens no TCP port, listens on none, and
there is no remote access to it: the machine that holds the tag-scoped tailnet
credential is the machine that runs it.

## Tests

`tests/run.sh` runs against a canned `tailscale status --json`, a canned
`otter-tailnet`, and a fake transport (`OTTER_PANEL_TRANSPORT`) whose "nodes" are
files of canned answers — so "unreachable" is a file that fails and "slow" is a
file that sleeps. No tailnet, no network, no root, no systemd; `makepkg` runs it
through `check()` on every build.

It covers: the inventory (tagged nodes and self, never the NAS), parallel
fan-out with a per-node timeout, the projection (a superset answer loses its
journal text), the cache (a failed node keeps its last report and its age, and
clears on recovery), a node speaking a newer contract schema, an unreadable
netmap (the cache is the list, not a blank panel), the five tailnet states, the
sessions count (fleet scope, archived threads excluded, the key absent from the
request line and present as a bearer header, a 401 falling back to the aged
cache, a non-page answer, and no cache at all still serving nodes), the HTTP
handler's four answers, and the units' directives.

    cd pkg/otter-panel && bash tests/run.sh
