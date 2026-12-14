#!/usr/bin/env bash
# otter-oh-my-posh: what every build proves before the package exists.
#
# This package ships an executable Jan De Dobbeleer publishes and a theme from
# the same tag, so the contract is the same negative one otter-twg has: nothing
# here compiles, the file is still the release the hash names, and the theme is
# the 1_shell theme the fish configuration points at.
#
# No root, no network, no pacman. Given $srcdir as $1 (which check() always
# passes) it also runs the binary and reads the theme; without it the PKGBUILD
# alone is checked, so the file is testable by hand.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
pkgbuild=$here/PKGBUILD
srcdir=${1:-}

fail=0
ok() { printf 'ok   %s\n' "$*"; }
bad() {
    printf 'FAIL %s\n' "$*" >&2
    fail=1
}

# The pinned values, read the way makepkg reads them: the PKGBUILD is pure
# assignments above build().
read_vars() {
    bash -c '. "$1"; printf "%s\n%s\n%s\n%s\n%s\n%s\n" \
        "${pkgver}" "${theme}" "${sha256sums[0]}" "${sha256sums[2]}" "${options[*]:-}" \
        "${#sha256sums[@]}"' _ "$pkgbuild"
}
mapfile -t pinned < <(read_vars)
pkgver=${pinned[0]:-}
theme=${pinned[1]:-}
binary_sha=${pinned[2]:-}
theme_sha=${pinned[3]:-}
options=${pinned[4]:-}
pinned_count=${pinned[5]:-0}

echo "== the package does not build anything"
[[ -n $pkgver ]] && ok "PKGBUILD parses (pkgver $pkgver)" || bad "PKGBUILD does not parse"
grep -qE '^[[:space:]]*makedepends=' "$pkgbuild" &&
    bad "PKGBUILD declares makedepends: a compiler here is the bug" ||
    ok "no makedepends"
grep -nE '\b(go build|go install|cargo build|npm (ci|install)|bun build|make -C|cmake -S)' "$pkgbuild" &&
    bad "PKGBUILD runs a build command" ||
    ok "no build command in the PKGBUILD"
grep -qw '!strip' <<<"$options" && ok "options keep !strip" || bad "options drop !strip"
grep -qw '!debug' <<<"$options" && ok "options keep !debug" || bad "options drop !debug"

echo "== the pin is a release, not a branch"
grep -qF 'v${pkgver}' "$pkgbuild" &&
    ok "every source is versioned by pkgver ($pkgver)" ||
    bad "the sources are not versioned by pkgver"
grep -qF '_omp_raw="${_omp_repo}/raw/${_omp_tag}"' "$pkgbuild" &&
    ok "the theme and the licence are pinned to the same tag" ||
    bad "the theme or the licence is not pinned to the tag"
grep -qE '^[0-9a-f]{64}$' <<<"$binary_sha" &&
    ok "the binary hash is pinned (${binary_sha:0:12}…)" ||
    bad "sha256sums does not pin a binary hash"
[[ $pinned_count -eq 4 ]] &&
    ok "all four inputs are pinned by sha256" ||
    bad "not every input has a pinned sha256 (expected 4)"
grep -q 'usr/share/oh-my-posh/themes/' "$pkgbuild" &&
    ok "the theme installs where the fish configuration reads it" ||
    bad "the PKGBUILD does not install the theme under /usr/share/oh-my-posh/themes"

echo "== the shipped files are the pinned release"
if [[ -z $srcdir ]]; then
    ok "no srcdir given: skipped the hash, version and theme checks"
else
    binary=$srcdir/posh-linux-amd64
    manifest=$srcdir/checksums.txt
    json=$srcdir/${theme}.omp.json

    if [[ ! -f $binary ]]; then
        bad "the source binary $binary does not exist"
    else
        actual=$(sha256sum -- "$binary" | cut -d' ' -f1)
        [[ $actual == "$binary_sha" ]] &&
            ok "the source binary is the pinned release" ||
            bad "the source binary is $actual, not the pinned ${binary_sha:0:12}…"

        # makepkg leaves a downloaded source at 0644, and the package installs
        # it 0755: run a copy, which is the same thing package() ships.
        run=$(mktemp -d)
        cp -- "$binary" "$run/oh-my-posh"
        chmod 0755 "$run/oh-my-posh"
        reported=$("$run/oh-my-posh" --version 2>&1 | tr -d '[:space:]')
        rm -rf -- "$run"
        [[ $reported == "$pkgver" ]] &&
            ok "oh-my-posh --version answers $pkgver" ||
            bad "oh-my-posh --version answered '$reported', not $pkgver"
    fi

    # The release's own manifest is the second opinion on the binary: a hash
    # taken from the file alone proves nothing if the file was replaced together
    # with the pin, and this one comes from the release itself.
    if [[ -f $manifest ]]; then
        from_release=$(sed -n 's/^\([0-9a-f]\{64\}\)[[:space:]]\+posh-linux-amd64$/\1/p' "$manifest")
        [[ $from_release == "$binary_sha" ]] &&
            ok "the release's checksums.txt names the same binary hash" ||
            bad "checksums.txt names '${from_release:-nothing}', not the pinned ${binary_sha:0:12}…"
    else
        bad "the release manifest $manifest is missing"
    fi

    if [[ ! -f $json ]]; then
        bad "the theme $json is missing"
    else
        sha=$(sha256sum -- "$json" | cut -d' ' -f1)
        [[ $sha == "$theme_sha" ]] &&
            ok "the theme is the pinned 1_shell (sha256 ${theme_sha:0:12}…)" ||
            bad "the theme is $sha, not the pinned ${theme_sha:0:12}…"

        python3 - "$json" <<'PY' || fail=1
import json, sys
from pathlib import Path

path = Path(sys.argv[1])
try:
    theme = json.loads(path.read_text())
except Exception as e:  # any failure is a broken theme
    print(f"FAIL the theme is not valid JSON: {e}")
    raise SystemExit(1)

problems = []
if not isinstance(theme.get("blocks"), list) or not theme["blocks"]:
    problems.append("no blocks: not an oh-my-posh theme")
styles = {seg.get("style") for block in theme.get("blocks", []) for seg in block.get("segments", [])}
if "diamond" not in styles:
    problems.append("no diamond segment: this is not the 1_shell layout")
if "$schema" not in theme:
    problems.append("no $schema key")
if problems:
    for p in problems:
        print(f"FAIL {p}")
    raise SystemExit(1)
print("ok   the theme parses and is the 1_shell diamond layout")
PY
    fi
fi

# A prompt every shell reads, from a package no role installs, is not what was
# asked for.
desktop_list=$here/../otter-installer/files/desktop.packages
grep -qx 'otter-oh-my-posh' "$desktop_list" &&
    ok "the client desktop package list names otter-oh-my-posh" ||
    bad "the client desktop package list does not name otter-oh-my-posh"

exit "$fail"
