#!/usr/bin/env bash
# Build the pinned Vicinae engine, once, for pkg/otter-launcher to install.
#
# The ISO build must never compile Vicinae: the source build is the 30-plus
# minutes the medium spends on a single dependency. This script produces the
# binary tarball that PKGBUILD downloads from a release asset, and
# .github/workflows/vicinae-binary.yml runs it unchanged in the same archlinux
# container the ISO job builds its packages in. Rebuild it only when the pin
# below moves.
#
# Upstream publishes its own Linux x86_64 tarball for the tag, but its release
# workflow configures LOCAL_AI=ON and leaves TYPESCRIPT_EXTENSIONS at its ON
# default, so that tarball ships the Node extension host (vicinae-server) and
# whisper dictation (vicinae-inference). This distro turns both off, so the
# consumed artifact has to come from this script with these flags.
#
# Usage: scripts/build-vicinae-binary.sh [out-dir]
set -euo pipefail

# Pinned revision. Tag v0.31.0 is commit 41e7611; the tarball hash is the AUR's
# for that tag (the build does not call the AUR).
_vicinae_ver=0.31.0
_vicinae_commit=41e761197ddf9d9b1d415d82094165a4531d117b
_tarball_sha256=66c4391b4206ab176de5ad2b9c4925ea847e1a9af1a35a94e8dfa8ea1e5a39ed

out_dir=${1:-$PWD/out}
work=${VICINAE_BUILD_DIR:-$(mktemp -d)}
if [[ -z ${VICINAE_BUILD_DIR:-} ]]; then
    trap 'rm -rf -- "$work"' EXIT
fi

for tool in cmake ninja curl sha256sum tar; do
    command -v "$tool" >/dev/null || {
        printf 'build-vicinae-binary: %s not found\n' "$tool" >&2
        exit 1
    }
done

install -d -- "$work/src" "$work/build" "$work/stage" "$out_dir"

curl -fsSL -o "$work/vicinae.tar.gz" \
    "https://github.com/vicinaehq/vicinae/archive/refs/tags/v${_vicinae_ver}.tar.gz"
printf '%s  %s\n' "$_tarball_sha256" "$work/vicinae.tar.gz" | sha256sum -c --
tar xzf "$work/vicinae.tar.gz" -C "$work/src" --strip-components=1

# TYPESCRIPT_EXTENSIONS pulls a Node/React extension host (AI chat, the store,
# Raycast-extension compatibility). LOCAL_AI pulls whisper. Neither is a v1
# module. Glaze and JKQTMathText are fetched by upstream's CMake at the
# revisions it pins; that is a build-time fetch, not one the ISO pays.
cmake -G Ninja -S "$work/src" -B "$work/build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX=/usr \
    -DTYPESCRIPT_EXTENSIONS=OFF \
    -DINSTALL_NODE_MODULES=OFF \
    -DLOCAL_AI=OFF \
    -DLTO=OFF \
    -DBUILD_TESTS=OFF \
    -DUSE_SYSTEM_CMARK_GFM=OFF \
    -DUSE_SYSTEM_GLAZE=OFF \
    -DUSE_SYSTEM_LAYER_SHELL=ON \
    -DUSE_SYSTEM_KF6=ON \
    -DUSE_SYSTEM_QT_KEYCHAIN=ON \
    -DVICINAE_PROVENANCE=otter \
    -DVICINAE_GIT_TAG="v${_vicinae_ver}" \
    -DVICINAE_GIT_COMMIT_HASH="${_vicinae_commit:0:7}"
cmake --build "$work/build"

DESTDIR="$work/stage" cmake --install "$work/build"

artifact="vicinae-${_vicinae_ver}-linux-x86_64-otter.tar.gz"
# Stable metadata so the same tree yields the same tarball: PKGBUILD pins the
# hash and the ISO job fetches exactly this file.
tar --sort=name --mtime='UTC 1970-01-01' --owner=0 --group=0 --numeric-owner \
    -C "$work/stage" -cf - usr | gzip -9n >"$out_dir/$artifact"

printf '%s\n' "$(sha256sum "$out_dir/$artifact" | cut -d' ' -f1)  $artifact"
