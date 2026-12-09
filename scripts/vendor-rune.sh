#!/usr/bin/env bash
# Materialise the pinned Rune tree, so a Rune package can build offline (and so
# CI can build it without cloning GitHub eight times per package).
#
#   scripts/vendor-rune.sh [CRATE_DIR]        # default: pkg/otter-panel-gui
#
# CRATE_DIR must be a crate whose Cargo.toml copies rune-pin.toml verbatim;
# that is what makes `cargo vendor` see the whole graph - Rune plus every crate
# its `[patch.crates-io]` block replaces. The output is
# `.work/rune-vendor/` (or $VENDOR_DIR) with a `.cargo/config.toml` beside it
# that redirects crates-io and the git source to the vendored copies, so
# `cargo build --offline --frozen` works with no network.
#
# The tree is not committed: it is ~300 MB of third-party source, it is
# reproducible from rune-pin.toml, and a stale copy in git is worse than none.
# Regenerate it whenever the pin is bumped.
#
# Known limit at the pinned revision: the vendored tree does not build, because
# rune-text includes its bundled fonts from a sibling crate
# (`../../../rune/assets/...`) and vendoring flattens the crates apart. See
# "It cannot build the window at this revision" in docs/rune-pin.md.
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd -- "$repo_root"

die() {
    printf 'vendor-rune: %s\n' "$*" >&2
    exit 1
}

pin=rune-pin.toml
crate_dir=${1:-pkg/otter-panel-gui}
out=${VENDOR_DIR:-$repo_root/.work/rune-vendor}

[[ -r $pin ]] || die "$pin is missing: it is the one place the Rune revision is written"
[[ -f $crate_dir/Cargo.toml ]] || die "$crate_dir/Cargo.toml is missing"
grep -q 'anomalyco/rune' "$crate_dir/Cargo.toml" ||
    die "$crate_dir does not depend on Rune: pass a crate that copies $pin"
command -v cargo >/dev/null || die "cargo is not installed (pacman -S rust)"

scripts/check-rune-pin.sh >/dev/null || die "the tree carries a second Rune revision; fix that first"

rev=$(sed -nE 's/.*anomalyco\/rune.*rev = "([0-9a-f]{40})".*/\1/p' "$pin" | head -n1)
printf 'vendor-rune: rune %s into %s\n' "${rev:0:12}" "$out"

rm -rf -- "$out"
mkdir -p -- "$out"
(
    cd -- "$crate_dir"
    cargo vendor --locked --versioned-dirs -- "$out"
) >"$out/../rune-vendor.config.toml" ||
    die "cargo vendor failed (the crates are reachable?)"

# The config cargo vendor prints is the one every build needs; keep it where a
# package can install it and print where it is.
printf 'vendor-rune: %s (%s)\n' "$out" "$(du -sh -- "$out" | cut -f1)"
printf 'vendor-rune: source config: %s\n' "$out/../rune-vendor.config.toml"
printf '  copy it to %s/.cargo/config.toml, or pass --config, to build offline\n' "$crate_dir"
