#!/usr/bin/env bash
# Build the distro's own packages and publish them as a pacman repo.
#
# makepkg builds every pkg/*/PKGBUILD as the invoking user, repo-add writes the
# database, and the packages plus database land in $repo_dir (default
# <repo>/repo). The ISO build consumes that directory twice: mkarchiso installs
# the packages from it, and scripts/build-iso.sh bakes a copy of it into the
# image at /usr/share/otter/repo, where the [otter] section of the profile's
# pacman.conf points, so the live environment installs from it offline.
#
# Idempotent: a package whose artifact is already in the repo directory is not
# rebuilt. FORCE=1 rebuilds everything; bumping pkgver/pkgrel rebuilds on its
# own because the artifact name changes, and removes the artifact it replaces.
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
repo_name=${REPO_NAME:-otter}
repo_dir=${REPO_DIR:-$repo_root/repo}
build_root=${BUILD_ROOT:-$repo_root/.work/makepkg}
db=$repo_dir/$repo_name.db.tar.gz
force=${FORCE:-0}

die() {
    printf 'build-repo: %s\n' "$*" >&2
    exit 1
}

command -v makepkg >/dev/null || die "makepkg not found (install pacman)"
command -v repo-add >/dev/null || die "repo-add not found (install pacman)"

shopt -s nullglob
pkgbuilds=("$repo_root"/pkg/*/PKGBUILD)
((${#pkgbuilds[@]})) || die "no pkg/*/PKGBUILD found under $repo_root/pkg"

install -d -- "$repo_dir" "$build_root"

artifacts=()
for pkgbuild in "${pkgbuilds[@]}"; do
    pkg_dir=${pkgbuild%/PKGBUILD}
    pkgbase=$(cd -- "$pkg_dir" && makepkg --printsrcinfo | sed -n 's/^pkgbase = //p')
    export PKGDEST=$repo_dir BUILDDIR=$build_root/$pkgbase
    artifact=$(basename -- "$(cd -- "$pkg_dir" && makepkg --packagelist | head -n1)")

    if [[ $force == 1 || ! -f $repo_dir/$artifact ]]; then
        printf 'build-repo: makepkg -s -f (%s)\n' "$pkgbase"
        (cd -- "$pkg_dir" && makepkg -s -f --noconfirm)
    else
        printf 'build-repo: up to date %s\n' "$artifact"
    fi
    artifacts+=("$artifact")
done

# Drop artifacts of earlier versions so the image carries one build of each
# package instead of a history of them.
for stale in "$repo_dir"/*.pkg.tar.zst; do
    keep=0
    for artifact in "${artifacts[@]}"; do
        [[ ${stale##*/} == "$artifact" ]] && keep=1
    done
    ((keep)) || {
        printf 'build-repo: removing stale %s\n' "${stale##*/}"
        rm -f -- "$stale"
    }
done

# Keep the directory to one database set and the current artifacts: a repo that
# was renamed or retired leaves its whole database set behind, and repo-add
# leaves .old backups of every database it rewrites. scripts/build-iso.sh bakes
# this directory into the image, so none of that should be in it.
for leftover in "$repo_dir"/*.db "$repo_dir"/*.db.tar.gz \
    "$repo_dir"/*.files "$repo_dir"/*.files.tar.gz; do
    [[ ${leftover##*/} == "$repo_name".* ]] || rm -f -- "$leftover"
done

db_pkgs=("${artifacts[@]/#/$repo_dir/}")
printf 'build-repo: repo-add %s %s\n' "$db" "${db_pkgs[*]}"
repo-add --quiet -- "$db" "${db_pkgs[@]}"

rm -f -- "$repo_dir"/*.old

printf 'build-repo: %s\n' "$repo_dir"
for artifact in "${artifacts[@]}"; do
    printf '  %-44s %s\n' "$artifact" "$(du -h -- "$repo_dir/$artifact" | cut -f1)"
done
printf '  %-44s %s\n' "${db##*/}" "$(du -h -- "$db" | cut -f1)"
