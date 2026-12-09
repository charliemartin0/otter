# `otter-panel-gui` — the window

Phase 3 of [#118](https://github.com/charliemartin0/otter/issues/118), on the
contract from phase 1 (`docs/status.md`) and the collector from phase 2
(`docs/panel.md`). One window, read-only, refreshing from the collector's unix
socket every two seconds.

    otter-panel.socket (unix)  ──GET /──►  otter-panel-gui  ──►  one window
                                             │
                                      fixture JSON ──► --snap ──► PNG

## The window

| Region | Shows |
| --- | --- |
| header | the tailnet's five states and their reason (`not on a tailnet`, `logged out`, `key expired`…), the node counts, `last known view` when the collector's inventory is its cache, the fleet's session count labelled `capy-api`, and the `read-only` badge |
| node list | name, role, a status dot plus `offline`/`stale`, tailnet IP, kit version, per-node sessions |
| detail | the selected node's contract: hostname, os and build, tailnet state, power (`balanced - on AC, 82% - on AC: the client rule wants balanced`, or `performance - no battery` on a server, carried from `otter-power` and never re-derived here), kit version and image with its systemd service states, storage, uptime, last seen and age; an `Unreachable` banner with the transport's sentence; and `Not reported by this node, with its reasons` for every field it could not produce |
| footer | the collector's version, host and interval, the socket, and the decision in words: `read-only: this window cannot change a node` |

Two failure states are part of the design, not fallbacks:

- **Collector down**: the banner says so and names the command that starts it
  (`systemctl enable --now otter-panel.service otter-panel.socket`), and a
  failed read **keeps the last view** on screen with the error above it.
- **Not on a tailnet**: the header says `not on a tailnet` with the reason
  (`#102`/`#72`), and the list is labelled `last known view` rather than
  pretending to be current or vanishing.

## Decisions

**G1 — Read-only in v1, as a decision.** No shell, no start/stop, no button that
changes a node, not even a disabled one: a window that can act on every machine
on a tailnet is the most valuable thing in the system to steal. The badge is in
the header and the words are in the footer, so nobody mistakes what it is. A
transition (the "connect this machine" flow) belongs to `otter-tailnet`'s own
surface (#120), which owns every `tailscale` invocation in the distro; this
window renders the state and stops there.

**G2 — The window is never more confident than its data.** Three rules fall out
of that and each has a fixture behind it: a node's sessions read `-` because the
node says `null` (never the fleet's number, which is `scope: "fleet"`); a cached
inventory says `last known view`; an unreachable node keeps its last report with
its age instead of disappearing.

**G3 — One HTTP request, one thread.** The snapshot is fetched with a blocking
`UnixStream` GET on a background thread and handed to the UI with
`AppHandle::update_if`. The first read is synchronous, so the first frame is the
current view instead of an empty one — which is also what makes a headless
`--snap` show the real window.

**G4 — Rune from the distro pin, not from a local checkout.** The crate copies
`[dependencies]`/`[patch.crates-io]` from `rune-pin.toml` verbatim;
`scripts/check-rune-pin.sh` fails when they disagree. Two Rune revisions in one
distro is two window toolkits and two sets of bugs.

## What is proven, and how

Built and rendered on `otter-client` (CachyOS, no display server, no GPU flags)
against the pinned Rune revision:

    cargo build -p otter-panel-gui
    cargo test  -p otter-panel-gui     # 8 passed
    OTTER_PANEL_SOCKET=<fixture socket> otter-panel-gui --snap panel.png
    # --scene stale  selects the first unreachable node   (stale.png)
    # --scene client selects the first client, which has a battery (client-power.png)

The four fixtures are **collector output**, produced by running the real
collector against a canned netmap, a fake transport and a fake Capy page — not
hand-written JSON, so the window is tested against the shape it will actually
receive. Renders: `renders/AGEN-58/pool.png`, `stale.png`, `client-power.png`,
`no-tailnet.png`, `unconfigured.png`, `collector-down.png`.

Power has three states in the pane and all three are rendered and asserted: a
server's `performance - no battery` (null AC and battery are a state, not a gap),
a client's `balanced - on AC, 82%`, and a node whose `otter-status` predates the
block reading `not reported - this node runs an otter-status without the power
block` — unknown, which is not the same as battery-less.

The unit tests cover the parsing and the honest-rendering rules: a full view, an
unreachable node keeping its report/error/age, a machine off the tailnet with a
cached list, no API key as `not configured` with no zero, the formatters, and a
node with no sessions reading `not reported`, the three power states, and an
unknown member from a newer collector or node being ignored rather than costing
the view a node (otter#148's rule: additive inside a known schema).

**Not proven**: a live two-node tailnet, and the real Capy API (this machine has
no key). The window has only ever read the collector's own output through a
stdio socket stand-in for `otter-panel.socket`.

## Packaging is the next commit, on purpose

There is no `PKGBUILD` in this PR. A Rune release build needs the pinned tree
(~300 MB, vendored) and takes minutes, and `scripts/build-repo.sh` builds every
`pkg/*/PKGBUILD` on every ISO build — so shipping one now would add that cost to
every PR before the vendoring story is settled. The package, the vendored tree
in CI and the autostart question (a client starts the panel, or a person does)
are one follow-up.
