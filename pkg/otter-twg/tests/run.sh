#!/usr/bin/env bash
# otter-twg: what every build proves before the package exists.
#
# This package ships an executable Atlassian published, so the contract is
# negative and specific: nothing here compiles, and the file is still the
# release the hash names. makepkg's check() runs this on every build, which in
# this repo means the ISO build (#182).
#
# No root, no network, no pacman. Given the source binary as $1 (which check()
# always passes) it also runs it; without one it says so and checks the
# PKGBUILD alone, so the file is testable by hand.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
pkgbuild=$here/PKGBUILD
binary=${1:-}

fail=0
ok() { printf 'ok   %s\n' "$*"; }
bad() {
    printf 'FAIL %s\n' "$*" >&2
    fail=1
}

# The pinned values, read the way makepkg reads them: the PKGBUILD is pure
# assignments above build().
read_pkgbuild() {
    bash -c 'set -u; . "$1"; printf "%s\n%s\n%s\n" "${pkgver}" "${sha256sums[0]}" "${options[*]:-}"' _ "$pkgbuild"
}
mapfile -t pinned < <(read_pkgbuild)
pkgver=${pinned[0]:-}
pinned_sha=${pinned[1]:-}
options=${pinned[2]:-}

echo "== the package does not build anything"
[[ -n $pkgver ]] && ok "PKGBUILD parses (pkgver $pkgver)" || bad "PKGBUILD does not parse"
grep -qE '^[[:space:]]*makedepends=' "$pkgbuild" &&
    bad "PKGBUILD declares makedepends: a compiler here is the bug" ||
    ok "no makedepends"
grep -nE '\b(go build|go install|cargo build|npm (ci|install)|bun build|make -C|cmake -S)' "$pkgbuild" &&
    bad "PKGBUILD runs a build command" ||
    ok "no build command in the PKGBUILD"
grep -qw '!strip' <<<"$options" && ok "options keep !strip" || bad "options drop !strip: stripping corrupts the payload"
grep -qw '!debug' <<<"$options" && ok "options keep !debug" || bad "options drop !debug"

echo "== the pin is a release, not a branch"
grep -qF 'twg-linux-x64-v${pkgver}' "$pkgbuild" &&
    ok "the source URL is versioned by pkgver ($pkgver)" || bad "the source URL is not versioned by pkgver"
grep -qE '^[0-9a-f]{64}$' <<<"$pinned_sha" &&
    ok "the binary hash is pinned (${pinned_sha:0:12}…)" || bad "sha256sums does not pin a binary hash"
grep -qE '_twg_license_commit=[0-9a-f]{40}' "$pkgbuild" &&
    ok "the license is pinned by commit" || bad "the license is not pinned by commit"

echo "== the shipped file is the pinned release"
if [[ -z $binary ]]; then
    ok "no source binary given: skipped the hash and version checks"
elif [[ ! -f $binary ]]; then
    bad "the source binary $binary does not exist"
else
    actual=$(sha256sum -- "$binary" | cut -d' ' -f1)
    [[ $actual == "$pinned_sha" ]] &&
        ok "the source binary is the pinned release" ||
        bad "the source binary is $actual, not the pinned ${pinned_sha:0:12}…"

    run=$(mktemp -d)
    cp -- "$binary" "$run/twg"
    chmod 0755 "$run/twg"
    reported=$("$run/twg" --version 2>&1)
    [[ $reported == "$pkgver" ]] &&
        ok "twg --version answers $pkgver" ||
        bad "twg --version answered '$reported', not $pkgver"
    "$run/twg" help >/dev/null 2>&1 &&
        ok "twg help runs with no login and no config" ||
        bad "twg help needs a login or a config it should not need"
    rm -rf -- "$run"
fi

exit "$fail"
