#!/usr/bin/env bash
# Build the Agent Distro live ISO. Needs mkarchiso, squashfs-tools, xorriso,
# mtools, dosfstools and libisoburn on the build host, plus /dev/kvm to test.
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
profile_name=${PROFILE:-agentos}
profile_dir=$repo_root/profiles/$profile_name
out_dir=${OUT_DIR:-$repo_root/out}
work_dir=${WORK_DIR:-$repo_root/.work/$profile_name}

die() {
    printf 'build-iso: %s\n' "$*" >&2
    exit 1
}

command -v mkarchiso >/dev/null || die "mkarchiso not found (install the archiso package)"
[[ -f $profile_dir/profiledef.sh ]] || die "profile not found: $profile_dir"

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

# mkarchiso resolves the profile pacman.conf on the build host, where the
# image's /etc/pacman.d mirrorlists do not exist. Point the Include lines at
# the profile's own copies so the build works on any host.
build_conf=$work_dir/pacman-build.conf
sed "s|^Include = /etc/pacman.d/|Include = ${profile_dir}/airootfs/etc/pacman.d/|" \
    "$profile_dir/airootfs/etc/pacman.conf" >"$build_conf"
pacman-conf --config "$build_conf" >/dev/null \
    || die "cannot parse the generated pacman.conf ($build_conf)"

printf 'build-iso: profile %s -> %s\n' "$profile_name" "$out_dir"
mkarchiso -v -w "$work_dir" -o "$out_dir" -C "$build_conf" "$profile_dir"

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
