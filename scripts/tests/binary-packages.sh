#!/usr/bin/env bash
# Every ISO build proves that the CLI it installs for Atlassian is the binary
# Atlassian published, not something this tree compiled (#182).
#
# Vicinae is rebuilt on every ISO because its source is the only form it ships
# in, and Charlie pays that bill on every run. That cost must not spread to a
# CLI that ships prebuilt: this package's PKGBUILD must declare no compiler, and
# the file inside the package it produced must still be the pinned release. The
# second half is the one that cannot be argued with - it compares bytes, so a
# build step added tomorrow fails here instead of in an image.
#
# Runs from scripts/build-iso.sh after scripts/build-repo.sh, when the artifact
# exists. On its own it still checks the static half and says what it skipped.
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
pkg_dir=$root/pkg/otter-twg
pkgbuild=$pkg_dir/PKGBUILD
repo_dir=${REPO_DIR:-$root/repo}

die() {
    printf 'binary-packages: %s\n' "$*" >&2
    exit 1
}

[[ -f $pkgbuild ]] || die "pkg/otter-twg/PKGBUILD is gone: otter-twg is not buildable"

# The package's own view of itself: makepkg parses the file, including arrays
# spread over several lines, so this reads what a build would read.
command -v makepkg >/dev/null || die "makepkg not found (the ISO build needs it anyway)"
srcinfo=$(cd -- "$pkg_dir" && makepkg --printsrcinfo)
pkgbase=$(sed -n 's/^[[:space:]]*pkgbase = //p' <<<"$srcinfo")
pkgver=$(sed -n 's/^[[:space:]]*pkgver = //p' <<<"$srcinfo")
[[ $pkgbase == otter-twg ]] || die "pkg/otter-twg builds $pkgbase, not otter-twg"
[[ -n $pkgver ]] || die "otter-twg has no pkgver"

makedepends=$(sed -n 's/^[[:space:]]*makedepends = //p' <<<"$srcinfo")
if grep -qE '(^| )(go|cargo|rust|cmake|ninja|npm|nodejs|bun|dotnet|gcc|clang)( |$)' <<<"$makedepends"; then
    die "otter-twg declares a compiler in makedepends ($makedepends): the ISO would build the CLI"
fi
if grep -qE '^[[:space:]]*(go build|go install|cargo build|npm (ci|install)|bun build)' "$pkgbuild"; then
    die "otter-twg runs a build command: the ISO must not compile the CLI"
fi

# Both roles install it. A package nobody installs is not what was asked for.
for role in server client; do
    sed -n "/^${role}_role_packages()/,/^}/p" "$root/pkg/otter-installer/lib/role.sh" |
        grep -qw otter-twg ||
        die "the ${role} role package list does not name otter-twg"
done

shopt -s nullglob
artifacts=("$repo_dir/otter-twg-${pkgver}-"*.pkg.tar.zst)
if ((${#artifacts[@]} == 0)); then
    printf 'binary-packages: %s is not in %s yet; static checks only (run after scripts/build-repo.sh to compare the bytes)\n' \
        "$pkgbase" "${repo_dir#"$root"/}"
    printf 'binary-packages: %s declares no compiler and both roles install it\n' "$pkgbase"
    exit 0
fi
((${#artifacts[@]} == 1)) || die "expected one otter-twg artifact in $repo_dir, found ${#artifacts[@]}"

bsdtar -tf "${artifacts[0]}" | grep -qx 'usr/bin/twg' ||
    die "${artifacts[0]##*/} has no usr/bin/twg"

pinned=$(sed -n 's/^[[:space:]]*sha256sums = //p' <<<"$srcinfo" | head -n1)
[[ -n $pinned ]] || die "otter-twg pins no sha256sum"
shipped=$(bsdtar -xOf "${artifacts[0]}" usr/bin/twg | sha256sum | cut -d' ' -f1)
[[ $shipped == "$pinned" ]] ||
    die "${artifacts[0]##*/} ships usr/bin/twg with sha256 $shipped, not the pinned ${pinned:0:12}…: something rebuilt it"

printf 'binary-packages: otter-twg %s ships the pinned release binary (sha256 %s…), compiled by nothing\n' \
    "$pkgver" "${pinned:0:12}"
