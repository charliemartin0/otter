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
| detail | the selected node's contract: hostname, os and build, tailnet state, power (`balanced - on AC, 82% - on AC: the client rule wants balanced`, or `performance - no battery` on a server, carried from `otter-power` and never re-derived here), network in one word (`wireless` or `wired`, from `network.wireless` — the contract reads the bus, not the interface list, so a card with no firmware still counts as a radio, and `wired` is what tells "its link is down" from "it has no way onto the network"), kit version and image with its systemd service states, storage, uptime, last seen and age; an `Unreachable` banner with the transport's sentence; and `Not reported by this node, with its reasons` for every field it could not produce |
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
node with no sessions reading `not reported`, the three power states, `wireless`/`wired`/unknown for
the radio, and an
unknown member from a newer collector or node being ignored rather than costing
the view a node (otter#148's rule: additive inside a known schema).

**Not proven**: a live two-node tailnet, and the real Capy API (this machine has
no key). The window has only ever read the collector's own output through a
stdio socket stand-in for `otter-panel.socket`.

## Packaging, and why it is not on the ISO

`pkg/otter-panel-gui/PKGBUILD` ships the window. The two GUIs are not the same
cost: the installer's window must be on the medium because it runs at install
time, so its vendored Rune build is worth paying for on every ISO run; this one
is a post-install convenience a person installs from `[otter]` when they want the
panel. `scripts/build-repo.sh` therefore skips `otter-panel-gui` by name, and
that is the one place the exclusion lives — adding the package to
`profiles/otter/packages.x86_64` would not make it built, and adding it to
`not_in_iso`'s exemptions would put minutes on every ISO run.

Its own CI job is the other half of the split: a panel-only change must not cost
an ISO build. That job is a `.github/workflows/` edit, which needs a token with
the `workflow` scope — the same one that was missing for the pin check — so it is
the one piece of this PR that is written down but not pushed:

```yaml
name: panel gui
on:
  push: { paths: ['pkg/otter-panel-gui/**', 'rune-pin.toml'] }
  pull_request: { paths: ['pkg/otter-panel-gui/**', 'rune-pin.toml'] }
jobs:
  build:
    runs-on: ubuntu-latest
    container: archlinux:latest
    steps:
      - run: pacman -Syu --noconfirm --needed git base-devel rust
      - uses: actions/checkout@v4
      - run: scripts/check-rune-pin.sh
      - run: cd pkg/otter-panel-gui && sudo -u builder makepkg -f --noconfirm --nodeps
```

**Measured on this device** (`makepkg -f --noconfirm --nodeps`, x86_64, 2026-12-09):

| Step | Time |
| --- | --- |
| `prepare()` — the pin check | instant |
| `build()` — `cargo build --release --locked` from cold (Rune + 466 crates) | **~10 minutes** |
| `check()` — `cargo test --locked`, 8 tests | part of the same run |
| package | 16.5 MB `.pkg.tar.zst` (44 MB installed), `otter-panel-gui-0.1.0-1-x86_64` |

That is the number the split is about: ten minutes on every ISO run for a window
the image never installs, which is exactly what `not_in_iso` prevents.

Two facts a packager needs and a guess would have got wrong:

- The release binary links only `libc`, `libm` and `libgcc_s`; Vulkan, GL,
  fontconfig and xkbcommon are **loaded at run time** (`ldd` shows nothing else,
  so `depends` is a runtime statement, not a linkage one).
- The packaged binary has **no agent tooling**: Rune's `--snap`/`--tree` family
  exists only with `feature = "tooling"` or a debug build, so a release window
  opens a real window and `--snap` is ignored. Renders are therefore a debug-build
  proof; the package is proven by its contents, `ldd` and `cargo test` in
  `check()`.
- **A `cargo vendor` tree cannot build this crate** — see `docs/rune-pin.md`; the
  package fetches the pinned revision instead (`--locked`, offline users need the
  upstream font fix first).
