# The Rune pin

Every Rune application in the distro builds against **one** revision, written in
one file: [`rune-pin.toml`](../rune-pin.toml) at the repo root.

    [dependencies]
    rune = { git = "https://github.com/anomalyco/rune", rev = "2187e016…" }

    [patch.crates-io]
    winit = { git = "https://github.com/anomalyco/rune", rev = "2187e016…" }
    …

A crate that builds a window copies that block **verbatim** into its own
`Cargo.toml`. Nothing else may name a revision:
`scripts/check-rune-pin.sh` fails the build when a second one appears, and
`scripts/build-iso.sh` runs it as the first thing it does, before the package
repo is built. It is deliberately **not** a workflow step: a release check that
depends on a credential someone has to mint is a check that stops being run, and
every ISO run already exercises it. Two Rune revisions in one distro means two
window toolkits and two sets of bugs in the same image.

## Why a patch block at all

Rune's own `[patch.crates-io]` points at patched copies in its `vendor/`
directory (a `wgpu-hal` fix, a `naga` constant-folding fix, a `winit`
Wayland/Windows fix, an `sctk-adwaita` corner-radius fix, and AccessKit
patches). Cargo does not inherit patches from a git dependency, so every
consumer has to re-declare each one against the same revision. The list in
`rune-pin.toml` is exactly Rune's own list, in Rune's documented form
(`crates/rune/README.md`, "Depending on Rune").

## The vendored tree

The tree is not committed — ~300 MB of third-party source, reproducible from the
pin, and a stale copy in git is worse than none:

    scripts/vendor-rune.sh [CRATE_DIR]     # default: pkg/otter-panel-gui

It runs `cargo vendor` from a crate that copies the pin, writes
`.work/rune-vendor/` and prints the `[source]` config a build needs to be
offline (`cargo build --offline --frozen`). Regenerate it whenever the pin is
bumped.

### It cannot build the window at this revision, and here is why

`cargo vendor` produces a tree that **does not compile**: `rune-text` embeds its
bundled fonts out of a sibling crate,

    include_bytes!("../../../rune/assets/Inter-Regular.ttf")

so in a vendored tree - where each crate sits at `<vendor>/rune-text-0.0.1/` -
that path resolves to `<vendor>/rune/assets/`, which does not exist. The build
stops with

    error: couldn't read .../rune-vendor/rune/assets/Inter-Regular.ttf: No such file or directory

This is not specific to the panel: any Rune application built from a vendored
tree hits it. Until the fonts are embedded from inside `rune-text` (an upstream
change, or a fork of one crate), an offline build is not possible, and
`pkg/otter-panel-gui` builds from the pinned git revision instead
(`cargo build --release --locked`). The script stays because it is the right
tool the moment upstream fixes it, and because a vendor tree is still a cheap way
to see the graph.

## Bumping it

1. Read `git show <rev>:Cargo.toml` in Rune and make sure the `[patch.crates-io]`
   crate list has not changed.
2. Change the revision in `rune-pin.toml` **and** in every `Cargo.toml` that
   copied it, in one commit.
3. `scripts/check-rune-pin.sh`, then `scripts/vendor-rune.sh`, then build the
   window and render it headless (`--snap`) before claiming the bump works.

## Who consumes it

| Package | What it builds |
| --- | --- |
| `pkg/otter-panel-gui` | the read-only tailnet panel window (`docs/panel-gui.md`) |

The GUI installer (`pkg/otter-installer-gui`, #114) adopts this pin when it
lands: the panel owns it because the panel is the application that runs.
