#!/usr/bin/env bash
# Build the Otter live ISO. Needs mkarchiso, squashfs-tools, xorriso,
# mtools, dosfstools and libisoburn on the build host, plus /dev/kvm to test.
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
profile_name=${PROFILE:-otter}
profile_dir=$repo_root/profiles/$profile_name
out_dir=${OUT_DIR:-$repo_root/out}
work_dir=${WORK_DIR:-$repo_root/.work/$profile_name}

die() {
    printf 'build-iso: %s\n' "$*" >&2
    exit 1
}

# One Rune revision, checked before anything else. The pin is a preflight of the
# release, not of a workflow: a check that depends on a credential someone has to
# mint is a check that stops being run, and every ISO run is already the gate
# that matters (docs/rune-pin.md).
"$repo_root/scripts/check-rune-pin.sh"
# The panel window is pinned from otter-desktop and is not an ISO package.
# Fail here, before mkarchiso, if the skip in build-repo.sh is gone.
bash "$repo_root/scripts/tests/build-repo-skip.sh"
# A package built with --nodeps gets no dependency resolution from makepkg, so
# build-repo.sh has to install its build tools itself. Fail here, in seconds and
# with no pacman, rather than an hour into mkarchiso.
bash "$repo_root/scripts/tests/build-repo-deps.sh"

command -v mkarchiso >/dev/null || die "mkarchiso not found (install the archiso package)"
[[ -f $profile_dir/profiledef.sh ]] || die "profile not found: $profile_dir"

# The reinstall runbook a milestone ships is generated from this tree; a build
# that would ship a page describing a different installer is a build to stop.
# (The ISO workflow cannot carry this step itself yet: the token that pushes to
# this repository has no `workflow` scope.)
bash "$repo_root/scripts/reinstall-doc.sh" --check ||
    die "docs/reinstall.md no longer matches the installer: run scripts/reinstall-doc.sh --write"

# mkarchiso wants an empty work directory, so a rerun always starts clean.
# Unprivileged builds leave files owned by the subuid-mapped root, which the
# plain user cannot delete; remove them through the same mapping.
clean_work_dir() {
    [[ -e $work_dir ]] || return 0
    rm -rf -- "$work_dir" 2>/dev/null && return 0
    unshare --map-auto --map-root-user -- rm -rf -- "$work_dir"
}

clean_work_dir
mkdir -p -- "$work_dir" "$out_dir"

# The image carries the distro's own pacman repo ([otter] in the profile's
# pacman.conf) so it can install those packages with no network. Build the repo,
# then stage a copy of the profile with the repo inside its airootfs, so the
# profile in the source tree stays clean.
repo_dir=${REPO_DIR:-$repo_root/repo}
"$repo_root/scripts/build-repo.sh"
# The pinned binaries are the packages whose whole point is that nothing
# compiled them (#182): otter-twg for Atlassian's CLI, otter-oh-my-posh for the
# prompt. For each, the file in the artifact has to be the pinned release, byte
# for byte, before mkarchiso carries it into an image.
bash "$repo_root/scripts/tests/binary-packages.sh"
staged_profile=$work_dir/profile
cp -a -- "$profile_dir" "$staged_profile"
install -d -m 0755 -- "$staged_profile/airootfs/usr/share/otter/repo"
cp -a -- "$repo_dir/." "$staged_profile/airootfs/usr/share/otter/repo/"

# mkarchiso resolves the profile pacman.conf on the build host, where the image's
# /etc/pacman.d mirrorlists do not exist and /usr/share/otter/repo is not where
# the build host keeps the repo. Point both at their build-host counterparts, so
# one shipped pacman.conf serves the build and the image.
build_conf=$work_dir/pacman-build.conf
sed -e "s|^Include = /etc/pacman.d/|Include = ${profile_dir}/airootfs/etc/pacman.d/|" \
    -e "s|^Server = file:///usr/share/otter/repo|Server = file://${repo_dir}|" \
    "$profile_dir/airootfs/etc/pacman.conf" >"$build_conf"
pacman-conf --config "$build_conf" >/dev/null \
    || die "cannot parse the generated pacman.conf ($build_conf)"

printf 'build-iso: profile %s -> %s\n' "$profile_name" "$out_dir"
mkarchiso -v -w "$work_dir" -o "$out_dir" -C "$build_conf" "$staged_profile"

iso=$(find "$out_dir" -maxdepth 1 -name "${profile_name}-*.iso" -newer "$build_conf" -printf '%T@ %p\n' \
    | sort -n | tail -1 | cut -d' ' -f2-)
[[ -n $iso && -f $iso ]] || die "mkarchiso finished but no ISO was produced in $out_dir"

# Keep the resolved package list next to the ISO: it records the exact repo
# state the image was built from.
pkglist=$work_dir/iso/${profile_name}/pkglist.x86_64.txt
[[ -f $pkglist ]] && cp -- "$pkglist" "${iso%.iso}.pkgs.txt"

if [[ ${KEEP_WORK:-0} == 1 ]]; then
    printf 'build-iso: kept work directory %s\n' "$work_dir"
else
    clean_work_dir
fi

printf 'build-iso: %s (%s)\n' "$iso" "$(du -h -- "$iso" | cut -f1)"
sha256sum -- "$iso"
