# otter-panel-gui

The window for the read-only panel: every Otter node on this tailnet, what each
one says about itself, and the fleet's session count. Phase 3 of
[#118](https://github.com/charliemartin0/otter/issues/118). Design:
`docs/panel-gui.md`.

    sudo pacman -S otter-panel-gui        # from [otter]
    OTTER_PANEL_SOCKET=/run/otter/panel.sock otter-panel-gui

    # from a checkout, against the pinned Rune revision
    cargo build --release
    OTTER_PANEL_SOCKET=/run/otter/panel.sock ./target/release/otter-panel-gui

    # what the proof looked like: a fixture on a unix socket, rendered headless
    ./target/release/otter-panel-gui --snap panel.png

## The package, and why it is not on the ISO

`pkg/otter-panel-gui/PKGBUILD` ships the binary, the desktop entry and this
README. It is **not** part of the ISO's package set: `scripts/build-repo.sh` skips
it by name, because a Rune release build is minutes of work for a window the
image does not install — the panel is a post-install convenience a person adds
when they want it. Do not add it to `profiles/otter/packages.x86_64` or to the
`not_in_iso` list's exemptions for tidiness. The installer's window is the
opposite case: it runs at install time and has to be on the medium, which is why
its package is built into the repo.

Building it takes about ten minutes from cold (Rune plus 466 crates, release), which
is why it is not built for the ISO. The release binary deliberately has no Rune
agent tooling: `--snap` is a debug-build affordance, so the packaged window opens
a window and nothing else.

The Rune revision is not written in this package: it is `rune-pin.toml` at the
repo root, copied verbatim into `Cargo.toml`, checked by
`scripts/check-rune-pin.sh` in `prepare()` (and by `scripts/build-iso.sh`, which
refuses a tree with a second one before it builds anything). `Cargo.lock` is
committed: this is a binary, so the graph it was tested against is the graph it
is packaged from, and it is what lets `scripts/vendor-rune.sh` vendor the locked
tree (`cargo vendor --locked`) and the build run `--offline`.

## What it is

One window, two panes, no server of its own. It reads one object — `GET /` on
the collector's unix socket (`otter-panel.socket`) — every two seconds, off the
UI thread, and re-renders from it:

- **Header**: the tailnet's five states from `otter-tailnet` (via the
  collector), honestly including `not on a tailnet` with its reason and
  `last known view` when the collector's inventory is its own cache; the counts;
  and the fleet's session count, labelled `capy-api`, which is **fleet-wide**
  and never printed against a node.
- **Node list**: name, role, online/offline/stale, tailnet IP, kit version, and
  per-node sessions — which read `-` because a node cannot count its own
  (its contract says `null` with the reason, and the detail pane shows that
  reason).
- **Detail**: the node's contract — os and build, tailnet state, power and whether
  it has a radio (`wireless`/`wired`), kit image and
  service states, storage, uptime, last seen and age — plus an `Unreachable`
  banner carrying the transport's own sentence when the node stopped answering,
  and every field the node could not report with its reason.
- **Collector down**: a banner naming the command that starts it, not an empty
  window.

A failed read keeps the last view on screen and shows the error: the window must
not blank because the collector restarted, exactly as the collector must not
blank because a node dropped.

## Read-only, by decision

There is no shell, no start/stop, no "restart the kit", no button anywhere that
changes a node — not a disabled one, not a future one. A window that can act on
every machine on a tailnet is the most valuable thing in the system to steal,
and v1 does not need to be it. The header and the footer both say so, and the
only thing this program writes is its own state. The tailnet banner is the
place a *transition* will live, and that belongs to `otter-tailnet`'s own
surface (#120), which owns every `tailscale` invocation in the distro.

## Rune, and the pin

This crate copies the `[dependencies]` and `[patch.crates-io]` block from
[`rune-pin.toml`](../../rune-pin.toml) verbatim — the one Rune revision the
distro builds against. `scripts/check-rune-pin.sh` fails when they disagree;
`docs/rune-pin.md` explains the patch block and how to bump it.

It is a Rune application in the smallest shape Rune documents: `AppSpec`, a
`view` function, `AppHandle::update_if` from a background thread, and the
headless CLI (`--snap`) that comes with a debug build — which is how the renders
in `renders/AGEN-58/` were made, with no display server and no GPU flags.

## Tests

    cargo test            # offline once the pin's tree is vendored

Six unit tests, against four **collector-produced** fixtures in
`tests/fixtures/` (a canned netmap, a fake transport and a fake Capy page; the
JSON is the collector's own output, not hand-written): a full view with its
nodes and fleet sessions; an unreachable node keeping its report, error and
age; a machine off the tailnet with `needs_login` and a cached list; no API key
reading as `not configured` with no fabricated zero; the age/size formatters;
and a node report with no sessions reading as `not reported by this node`.

## Packaging is deliberately not in this PR

There is no `PKGBUILD` yet, and that is a choice: a Rune release build needs the
pinned tree (vendored, ~300 MB) and adds minutes to every ISO build, and
`scripts/build-repo.sh` builds every `pkg/*/PKGBUILD` on every PR. The package,
the vendored tree in CI, and the autostart question ("does a client start the
panel, or does a person?") are one follow-up, not something to slip in with a
window.
