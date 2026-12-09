# `otter-panel` — every node, one read-only view

Phase 2 of [#118](https://github.com/charliemartin0/otter/issues/118). Phase 1 is
the contract every node answers (`otter-status --json --contract`, `docs/status.md`);
this is the collector that asks all of them and merges the answers; phase 3 is the
window that renders it.

    sudo systemctl enable --now otter-panel.service otter-panel.socket
    curl --unix-socket /run/otter/panel.sock http://localhost/ | jq .

## The shape

    tailscale status --json ──► inventory (tagged members, self)
                 │
                 ├── tailscale ssh root@<node> otter-status --json --contract   (parallel, per-node timeout)
                 │        └─► projected to the contract ──► /var/lib/otter/panel/nodes/<node>.json
                 │
    otter-tailnet status --json ──► header state
                 │
                 └──► /run/otter/panel/snapshot.json ──► otter-panel.socket (unix, GET only)

`otter-panel.service` runs the loop; `otter-panel.socket` accepts connections and
systemd starts `otter-panel@<id>.service` per connection, which answers from the
snapshot file.

## Decisions

**D1 — The contract is the only thing on the wire.** A node is asked one
question, `otter-status --json --contract`, and the answer is projected down to
the contract's twelve members before it is stored. A node that answers with its
whole `--json` (journal lines, hints, details) loses those at the collector, so
the aggregate cannot be coarser than any node chose to be. `tests/run.sh` proves
it with a canned superset answer carrying a session marker and a repository path
that must not appear in the view.

**D1a — Power is carried, not re-derived.** `otter-power` owns the profile and
its reason (#124); the node's contract projects six of its facts and the
collector passes them through untouched, so the window can draw "performance,
no battery" for a server without a second copy of the rule. A node running an
older `otter-status` has no `power` key at all: the view says `null` and the
window says unknown, because an absent answer and a battery-less machine are
different states.

**D2 — The tailnet's *state* has one owner, and it is not this program.** The
header is `otter-tailnet status --json`'s five states, carried as they come
(#120). The netmap is read for a *list* of peers — names, addresses, online —
never to classify a node. A machine whose daemon is stopped must not render as
`absent`, and two classifiers is how that happens.

**D3 — Unreachable is a first-class state.** Per-node output is a cache file with
the last good report, `last_seen` and the current error. A failed pass keeps the
report and the age (`age_seconds`), so a node that drops off reads "last seen 4m
ago" rather than leaving the list. A node leaves the list only when it leaves the
tailnet — and if the netmap itself cannot be read, the cache *is* the list: a
collector that blanked its panel because tailscaled hiccuped would be lying by
omission.

**D4 — Unix socket, not a port.** `ListenStream=/run/otter/panel.sock`, HTTP/1.1,
`GET /` and `GET /healthz`. No TCP port, no TLS, no token, no auth surface to get
wrong. The socket is `0666` because the data is read-only and local; the handler
runs as a `DynamicUser` under `ProtectSystem=strict` and can only read the
snapshot, so "read-only" is enforced by the sandbox as well as by the code.

**D5 — Read-only in v1, as a decision.** No shell, no start/stop, no button that
changes a node. A panel that can act on every machine on a tailnet is the most
valuable thing in the system to steal. Mutation needs its own design and its own
authorization, not a flag here. The view says `collector.read_only: true` so a
consumer cannot mistake what it has.

**D6 — One fan-out function.** Every ask goes through `panel_fetch`, and
`OTTER_PANEL_TRANSPORT` replaces `tailscale ssh` with a command: the tests run the
real collector against files instead of a network, which is the only way to test
"unreachable", "slow" and "speaks a newer schema" without a tailnet.

**D7 — Sessions are the collector's knowledge, not the node's, and they are
fleet-wide.** A node genuinely cannot count its sessions: they run in Capy's
cloud against the kit's device, so its contract says `sessions: null` with that
reason. The collector asks Capy's API (`GET /api/v1/threads?projectId=…`) and
carries the answer as its own object, with `source: "capy-api"` and
`scope: "fleet"`. The scope is in the object because the API lists threads with
a status but **no machine**: `ThreadEncoded` and `SubagentEncoded` have no
device field and there is no devices endpoint, so a per-node count would be an
assumption. The window therefore never prints this number against a node, and
per-node sessions stay `null` with the node's own reason until something on the
node publishes the binding (a kit-side follow-up, not the collector's to
invent). The key is read from a 0600 file at request time and handed to curl on
stdin (`curl -K -`), so it is never in argv, a log, the contract or the window;
no key or no project id is `configured: false` with the reason, which is a
state, not an error and not a zero.

**D8 — A node speaking a newer contract is refused, not guessed.** The view holds
the contract's `schema`; a node answering `schema: 2` keeps its last good report
and carries an error naming the mismatch. Silently reading a document this
program does not understand would be the drift the contract exists to prevent.

## The view

```json
{
  "schema": 1,
  "generated_at": "2026-12-08T23:20:00Z",
  "collector": {"hostname": "otter-1", "version": "0.1.0", "interval_seconds": 15,
                "socket": "/run/otter/panel.sock", "read_only": true},
  "tailnet": {"state": "running", "reason": null, "node": "otter-1",
              "ip": "100.64.0.1", "tailnet": "tailnet-abc.ts.net",
              "dns_name": "otter-1.tailnet-abc.ts.net"},
  "sessions": {"configured": true, "source": "capy-api", "scope": "fleet",
               "project": "proj_…", "as_of": "2026-12-08T23:42:40Z", "stale": false,
               "threads": 5, "working": 1, "waiting": 1, "idle": 2, "failed": 1,
               "approvals_waiting": 1, "needs_you": 2, "error": null,
               "age_seconds": 3},
  "unavailable": {},
  "counts": {"nodes": 4, "online": 3, "reachable": 4, "stale": 0,
             "sessions_known": 0, "sessions_total": 5},
  "nodes": [
    {"key": "otter-1", "name": "otter-1", "fqdn": "otter-1.tailnet-abc.ts.net",
     "ip": "100.64.0.1", "self": true, "online": true, "reachable": true,
     "fetched_at": "2026-12-08T23:20:00Z", "last_seen": "2026-12-08T23:20:00Z",
     "age_seconds": 0, "error": null,
     "report": {"schema": 1, "role": "server", "...": "the node's contract"}}
  ]
}
```

`sessions_known` is the number of nodes whose contract carries a session count.
It is `0` on every machine today, and `sessions_total` is the fleet-wide count
the collector got from Capy, or `null` when it is not configured. They are two
different facts and both are labelled: a node's `sessions` is `null` with its
reason (`docs/status.md`), the fleet's count is `scope: "fleet"`, and the window
renders "not reported" per node rather than borrowing the fleet number.

## What is proven, and what is not

Proven in the package's tests, on this machine, without a tailnet: the inventory
(tagged members plus self, never the untagged NAS or phone), parallel fan-out, the
per-node timeout (two 5-second nodes answered within a 2-second budget, in
parallel), the projection, the cache's last-seen semantics across separate
processes, recovery, the schema-2 refusal, an unreadable netmap, the five tailnet
states, the HTTP handler's answers (200/404/405/503, Content-Length as bytes), and
the units' directives.

Proven for sessions: nine assertions against a canned API page — counts with
archived threads excluded, the key absent from the request line and present as a
`Bearer` header, a 401 falling back to the aged cache, a non-page answer, and no
cache at all still serving the nodes. **Not proven against the real API**: this
machine has no Capy API key, so the endpoint has only been observed rejecting an
unauthenticated request (401), which the error path handles.

Not proven: a real two-node tailnet. This build machine is a logged-out client
(`tailscale status` → `NeedsLogin`), so the fan-out has never dialled a peer over
`tailscale ssh`, and the claim "the panel works on a two-node tailnet" stays
unmade until someone runs it where two Otter nodes exist (`#72`, `#118`).

## Not in this unit

- Mutation of any node (see D5).
- A TCP or web surface: the same view is what a browser surface would consume
  later, but nothing serves it over a network now.
- Multi-tailnet: v1 assumes one tailnet, like `otter-tailnet`.
- The window: `docs/panel-gui.md`, phase 3.
