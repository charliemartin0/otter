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

# Packages the repo offers and the ISO does not build.
#
# otter-panel-gui: the window lives in charliemartin0/otter-desktop. Its
# PKGBUILD pins a tag of that repo and compiles Rune from the pinned git
# revision, which is minutes and hundreds of crates. The image does not
# install the window, so paying that build on every ISO run would make the
# required check a GUI compile the medium never ships. Build it with makepkg
# in pkg/otter-panel-gui when you want the package. Do not add it to
# profiles/otter/packages.x86_64. scripts/tests/build-repo-skip.sh fails if
# this skip disappears.
skip_bases=(otter-panel-gui)
filtered=()
for pkgbuild in "${pkgbuilds[@]}"; do
    base=$(basename -- "${pkgbuild%/PKGBUILD}")
    skip=0
    for name in "${skip_bases[@]}"; do
        [[ $base == "$name" ]] && skip=1
    done
    if ((skip)); then
        printf 'build-repo: skipping %s (not in the ISO set; a Rune release build is not paid on every ISO run)\n' "$base"
        continue
    fi
    filtered+=("$pkgbuild")
done
pkgbuilds=("${filtered[@]}")
((${#pkgbuilds[@]})) || die "every package was skipped"

if [[ ${LIST_ONLY:-0} == 1 ]]; then
    for pkgbuild in "${pkgbuilds[@]}"; do
        basename -- "${pkgbuild%/PKGBUILD}"
    done
    exit 0
fi

install -d -- "$repo_dir" "$build_root"

# Which packages this repo itself provides. A package that depends on one of
# them cannot have that dependency installed at build time: `makepkg -s` asks
# pacman, and [otter] only becomes a repository after this script runs. Such a
# package builds with --nodeps and the dependency is resolved from the finished
# repo at install time (the ISO build's pacstrap is the real check).
declare -A repo_pkgnames=()
declare -A srcinfo_of=()
for pkgbuild in "${pkgbuilds[@]}"; do
    pkg_dir=${pkgbuild%/PKGBUILD}
    srcinfo_of[$pkg_dir]=$(cd -- "$pkg_dir" && makepkg --printsrcinfo)
    while read -r name; do
        [[ -n $name ]] && repo_pkgnames[$name]=1
    done < <(sed -nE 's/^[[:space:]]*pkgname = //p' <<<"${srcinfo_of[$pkg_dir]}")
done

# `--nodeps` turns dependency resolution off for the whole build, so `-s` cannot
# help the one package that needed it: makepkg skips its depends and makedepends
# alike, and the build stops on the first thing it expected -- a Rust package on
# "cargo: command not found", otter-launcher on its cmake (which is how the ISO
# job failed). Install what this repo does not provide itself, the set `-s`
# resolves for every other package, and look first, so a host that already has
# them needs no privilege at all. Roots get pacman called directly; anyone else
# needs sudo, the same demand `-s` makes.
install_external_deps() {
    local srcinfo=$1 pkgbase=$2 dep name
    local -a want=() missing=() bare=() unsat=() run=()
    while read -r dep; do
        name=${dep%%[<>=]*}
        [[ -n $name && -z ${repo_pkgnames[$name]:-} ]] && want+=("$dep")
    done < <(sed -nE 's/^[[:space:]]*(depends|makedepends) = //p' <<<"$srcinfo")
    ((${#want[@]})) || return 0
    while read -r dep; do
        [[ -n $dep ]] && missing+=("$dep")
    done < <(pacman -T -- "${want[@]}")
    ((${#missing[@]})) || return 0
    if ((EUID != 0)); then
        command -v sudo >/dev/null ||
            die "$pkgbase needs ${missing[*]}, which are not installed, and installing them needs root"
        run=(sudo)
    fi
    # pacman -S takes package names, not dependency specs; the constraints are
    # checked again below.
    for dep in "${missing[@]}"; do bare+=("${dep%%[<>=]*}"); done
    printf 'build-repo: installing %s for %s (--nodeps means makepkg will not)\n' \
        "${missing[*]}" "$pkgbase"
    "${run[@]}" pacman -S --noconfirm --needed --asdeps -- "${bare[@]}" ||
        die "could not install ${missing[*]} for $pkgbase"
    while read -r dep; do
        [[ -n $dep ]] && unsat+=("$dep")
    done < <(pacman -T -- "${missing[@]}")
    ((${#unsat[@]})) || return 0
    die "installed ${bare[*]} but the repositories cannot satisfy ${unsat[*]} for $pkgbase"
}

artifacts=()
for pkgbuild in "${pkgbuilds[@]}"; do
    pkg_dir=${pkgbuild%/PKGBUILD}
    srcinfo=${srcinfo_of[$pkg_dir]}
    pkgbase=$(sed -n 's/^pkgbase = //p' <<<"$srcinfo")
    export PKGDEST=$repo_dir BUILDDIR=$build_root/$pkgbase
    artifact=$(basename -- "$(cd -- "$pkg_dir" && makepkg --packagelist | head -n1)")

    if [[ $force == 1 || ! -f $repo_dir/$artifact ]]; then
        args=(-s -f --noconfirm)
        intra=()
        while read -r dep; do
            dep=${dep%%[<>=]*}
            [[ -n ${repo_pkgnames[$dep]:-} ]] && intra+=("$dep")
        done < <(sed -nE 's/^[[:space:]]*depends = //p' <<<"$srcinfo")
        if ((${#intra[@]})); then
            args+=(--nodeps)
            printf 'build-repo: %s depends on %s from this repo; building with --nodeps\n' \
                "$pkgbase" "${intra[*]}"
            install_external_deps "$srcinfo" "$pkgbase"
        fi
        printf 'build-repo: makepkg %s (%s)\n' "${args[*]}" "$pkgbase"
        (cd -- "$pkg_dir" && makepkg "${args[@]}")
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
