#!/usr/bin/env bash
# A package that depends on another one from this repo is built with --nodeps
# (the dependency does not exist in a pacman repo yet). --nodeps switches
# dependency resolution off for the whole build, so `-s` installs nothing and a
# makedepend the build needs stays missing -- which is how the ISO job failed on
# otter-launcher and its cmake. scripts/build-repo.sh installs those itself.
#
# This runs build-repo.sh against a two-package stub tree: makepkg, repo-add and
# pacman are stubs, so it needs no pacman, no root and no network. It fails if
# the --nodeps package builds without its makedepends being installed, or if the
# package this repo provides is asked for from the repositories.
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

fail() {
    printf 'build-repo-deps: %s\n' "$*" >&2
    exit 1
}

mkdir -p -- "$tmp/tree/scripts" "$tmp/tree/pkg/bar" "$tmp/tree/pkg/foo" "$tmp/bin"
cp -- "$root/scripts/build-repo.sh" "$tmp/tree/scripts/build-repo.sh"
chmod +x "$tmp/tree/scripts/build-repo.sh"

# bar is provided by this repo and foo depends on it, so foo is the --nodeps
# case. cmake and ninja are the makedepends it builds against.
cat >"$tmp/tree/pkg/bar/PKGBUILD" <<'PKGBUILD'
pkgname=bar
pkgver=1
pkgrel=1
arch=('any')
PKGBUILD
cat >"$tmp/tree/pkg/foo/PKGBUILD" <<'PKGBUILD'
pkgname=foo
pkgver=1
pkgrel=1
arch=('any')
depends=('bar')
makedepends=('cmake' 'ninja')
PKGBUILD

# The stubs. makepkg answers --printsrcinfo from the PKGBUILD it is run in,
# --packagelist with the artifact name, and a build call with the artifact.
cat >"$tmp/bin/makepkg" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
source ./PKGBUILD
name=$pkgname
case "${1:-}" in
    --printsrcinfo)
        printf 'pkgbase = %s\n' "$name"
        printf '\tpkgver = %s\n\tpkgrel = %s\n\tarch = %s\n' "$pkgver" "$pkgrel" "${arch[0]}"
        printf '\tpkgname = %s\n' "$name"
        for dep in ${depends[@]+"${depends[@]}"}; do printf '\tdepends = %s\n' "$dep"; done
        for dep in ${makedepends[@]+"${makedepends[@]}"}; do printf '\tmakedepends = %s\n' "$dep"; done
        ;;
    --packagelist)
        printf '%s/%s-%s-%s-%s.pkg.tar.zst\n' "${PKGDEST:-.}" "$name" "$pkgver" "$pkgrel" "${arch[0]}"
        ;;
    *)
        printf 'build-repo-deps: makepkg %s (%s)\n' "$*" "$name" >&2
        printf '%s\n' "$*" >>"$MAKEPKG_LOG"
        install -d -- "${PKGDEST:-.}"
        : >"${PKGDEST:-.}/$name-$pkgver-$pkgrel-${arch[0]}.pkg.tar.zst"
        ;;
esac
STUB
cat >"$tmp/bin/repo-add" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
db=${@: -1}
for arg in "$@"; do [[ $arg == *.db.tar.gz ]] && db=$arg; done
: >"$db"
STUB
cat >"$tmp/bin/pacman" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
tool=${1:?}
shift
case $tool in
    -T)
        [[ $1 == -- ]] && shift
        missing=0
        for spec in "$@"; do
            if ! grep -qxF -- "${spec%%[<>=]*}" "$PACMAN_STATE"; then
                printf '%s\n' "$spec"
                missing=1
            fi
        done
        ((missing)) && exit 127
        ;;
    -S)
        printf 'build-repo-deps: pacman %s\n' "$*" >>"$PACMAN_LOG"
        for arg in "$@"; do
            [[ $arg == -* || $arg == -- ]] && continue
            grep -qxF -- "${arg%%[<>=]*}" "$PACMAN_STATE" ||
                printf '%s\n' "${arg%%[<>=]*}" >>"$PACMAN_STATE"
        done
        ;;
    *)
        printf 'build-repo-deps: unexpected pacman call %s\n' "$tool $*" >&2
        exit 1
        ;;
esac
STUB
# build-repo.sh installs as root when it can and through sudo otherwise; the
# stub keeps this a non-root run.
cat >"$tmp/bin/sudo" <<'STUB'
#!/usr/bin/env bash
exec "$@"
STUB
chmod +x "$tmp/bin"/*

: >"$tmp/pacman-state"
: >"$tmp/pacman.log"
: >"$tmp/makepkg.log"

env PATH="$tmp/bin:$PATH" \
    REPO_DIR="$tmp/repo" BUILD_ROOT="$tmp/work" \
    PACMAN_STATE="$tmp/pacman-state" PACMAN_LOG="$tmp/pacman.log" \
    MAKEPKG_LOG="$tmp/makepkg.log" \
    bash "$tmp/tree/scripts/build-repo.sh" >"$tmp/out" 2>&1 ||
    { cat "$tmp/out" >&2; fail "build-repo.sh failed"; }

grep -qx -- '-s -f --noconfirm --nodeps' <(grep -o -- '.*' "$tmp/makepkg.log" | grep -- '--nodeps') ||
    fail "foo did not build with --nodeps (the intra-repo dependency case this covers)"
grep -q -- '--asdeps -- cmake ninja' "$tmp/pacman.log" ||
    fail "foo's makedepends were not installed (--nodeps means makepkg -s will not)"
if grep -q -- ' bar' "$tmp/pacman.log"; then
    fail "the package this repo provides (bar) was asked for from the repositories"
fi
grep -qx 'cmake' "$tmp/pacman-state" || fail "cmake is not installed"
grep -qx 'bar' "$tmp/pacman-state" && fail "bar was installed from the repositories"

printf 'build-repo-deps: a --nodeps package installs its external build dependencies\n'
