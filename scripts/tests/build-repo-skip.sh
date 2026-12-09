#!/usr/bin/env bash
# otter-panel-gui is a package the repo offers and the ISO does not build.
# scripts/build-repo.sh skips it because a Rune release build is minutes of
# work for a window the image does not install. This fails if that skip is
# removed, or if the package is added to the ISO set.
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)

listed=$(LIST_ONLY=1 "$root/scripts/build-repo.sh")
if printf '%s\n' "$listed" | grep -qx 'otter-panel-gui'; then
    printf 'build-repo-skip: otter-panel-gui was listed; the ISO must not build it\n' >&2
    exit 1
fi
if ! printf '%s\n' "$listed" | grep -qx 'otter-panel'; then
    printf 'build-repo-skip: otter-panel (the collector) disappeared from the build\n' >&2
    exit 1
fi
if grep -vE '^[[:space:]]*#' "$root/profiles/otter/packages.x86_64" \
    | grep -qE '^[[:space:]]*otter-panel-gui([[:space:]]|$)'; then
    printf 'build-repo-skip: otter-panel-gui is in the ISO package set\n' >&2
    exit 1
fi
grep -q 'a Rune release build is not paid on every ISO run' "$root/scripts/build-repo.sh"
printf 'build-repo-skip: otter-panel-gui is not built for the ISO\n'
