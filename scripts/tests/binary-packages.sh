#!/usr/bin/env bash
# Every ISO build proves that the binaries it installs on other people's behalf
# are the binaries their authors published, not something this tree compiled
# (#182 for the Atlassian CLI, and the same rule for oh-my-posh).
#
# Vicinae is rebuilt on every ISO because its source is the only form it ships
# in, and Charlie pays that bill on every run. That cost must not spread to a
# tool that ships prebuilt: each package below must declare no compiler, and the
# file inside the package it produced must still be the pinned release. The
# second half is the one that cannot be argued with - it compares bytes, so a
# build step added tomorrow fails here instead of in an image.
#
# Runs from scripts/build-iso.sh after scripts/build-repo.sh, when the artifacts
# exist. On its own it still checks the static half and says what it skipped.
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
repo_dir=${REPO_DIR:-$root/repo}

die() {
    printf 'binary-packages: %s\n' "$*" >&2
    exit 1
}

command -v makepkg >/dev/null || die "makepkg not found (the ISO build needs it anyway)"

# The two packages that ship somebody else's executable, and where each one has
# to be named so an image actually carries it: the CLI is on both role lists,
# and the prompt is in the client's desktop list.
#   pkgbase | file in the package | where the package list has to name it
packages=(
    "otter-twg|usr/bin/twg|role"
    "otter-oh-my-posh|usr/bin/oh-my-posh|desktop"
)

# is_installed_by <pkgbase> <role|desktop>
is_installed_by() {
    case $2 in
    role)
        local role
        for role in server client; do
            sed -n "/^${role}_role_packages()/,/^}/p" "$root/pkg/otter-installer/lib/role.sh" |
                grep -qw "$1" || return 1
        done
        ;;
    desktop)
        grep -qx "$1" "$root/pkg/otter-installer/files/desktop.packages" || return 1
        ;;
    *) die "internal: unknown package-list kind '$2'" ;;
    esac
}

checked=0
for entry in "${packages[@]}"; do
    IFS='|' read -r pkgbase binary kind <<<"$entry"
    pkg_dir=$root/pkg/$pkgbase
    pkgbuild=$pkg_dir/PKGBUILD

    [[ -f $pkgbuild ]] || die "pkg/$pkgbase/PKGBUILD is gone: $pkgbase is not buildable"

    # The package's own view of itself: makepkg parses the file, including
    # arrays spread over several lines, so this reads what a build would read.
    srcinfo=$(cd -- "$pkg_dir" && makepkg --printsrcinfo)
    base=$(sed -n 's/^[[:space:]]*pkgbase = //p' <<<"$srcinfo")
    pkgver=$(sed -n 's/^[[:space:]]*pkgver = //p' <<<"$srcinfo")
    [[ $base == "$pkgbase" ]] || die "pkg/$pkgbase builds $base, not $pkgbase"
    [[ -n $pkgver ]] || die "$pkgbase has no pkgver"

    makedepends=$(sed -n 's/^[[:space:]]*makedepends = //p' <<<"$srcinfo")
    if grep -qE '(^| )(go|cargo|rust|cmake|ninja|npm|nodejs|bun|dotnet|gcc|clang)( |$)' <<<"$makedepends"; then
        die "$pkgbase declares a compiler in makedepends ($makedepends): the ISO would build it"
    fi
    if grep -qE '^[[:space:]]*(go build|go install|cargo build|npm (ci|install)|bun build)' "$pkgbuild"; then
        die "$pkgbase runs a build command: the ISO must not compile it"
    fi

    is_installed_by "$pkgbase" "$kind" ||
        die "no ${kind} package list names $pkgbase: nothing would install it"

    shopt -s nullglob
    artifacts=("$repo_dir/${pkgbase}-${pkgver}-"*.pkg.tar.zst)
    if ((${#artifacts[@]} == 0)); then
        printf 'binary-packages: %s is not in %s yet; static checks only (run after scripts/build-repo.sh to compare the bytes)\n' \
            "$pkgbase" "${repo_dir#"$root"/}"
        printf 'binary-packages: %s declares no compiler and the %s list installs it\n' "$pkgbase" "$kind"
        continue
    fi
    ((${#artifacts[@]} == 1)) ||
        die "expected one $pkgbase artifact in $repo_dir, found ${#artifacts[@]}"

    bsdtar -tf "${artifacts[0]}" | grep -qx "$binary" ||
        die "${artifacts[0]##*/} has no $binary"

    pinned=$(sed -n 's/^[[:space:]]*sha256sums = //p' <<<"$srcinfo" | head -n1)
    [[ -n $pinned ]] || die "$pkgbase pins no sha256sum"
    shipped=$(bsdtar -xOf "${artifacts[0]}" "$binary" | sha256sum | cut -d' ' -f1)
    [[ $shipped == "$pinned" ]] ||
        die "${artifacts[0]##*/} ships $binary with sha256 $shipped, not the pinned ${pinned:0:12}…: something rebuilt it"

    printf 'binary-packages: %s %s ships the pinned release binary (sha256 %s…), compiled by nothing\n' \
        "$pkgbase" "$pkgver" "${pinned:0:12}"
    checked=$((checked + 1))
done

printf 'binary-packages: %d pinned binaries verified\n' "$checked"
