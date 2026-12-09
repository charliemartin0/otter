#!/usr/bin/env bash
# One Rune revision in the distro, or a red build.
#
# rune-pin.toml at the repo root is the single source of the pin. Every crate
# that builds a Rune application copies its `[dependencies]` and
# `[patch.crates-io]` block verbatim, so the only way this can drift is someone
# typing a different revision - which is exactly what this script refuses.
#
# Run on its own this is a one-second check; CI runs it as a preflight, next to
# the package pins, so a second revision cannot reach `main`.
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd -- "$repo_root"

die() {
    printf 'check-rune-pin: %s\n' "$*" >&2
    exit 1
}

pin=rune-pin.toml
[[ -r $pin ]] || die "$pin is missing: it is the one place the Rune revision is written"

rev=$(sed -nE 's/.*anomalyco\/rune.*rev = "([0-9a-f]{40})".*/\1/p' "$pin" | head -n1)
[[ -n $rev ]] || die "$pin names no 40-character revision for anomalyco/rune"

# The pin must be self-consistent first: one revision, everywhere in the file.
other=$(grep -oE 'rev = "[0-9a-f]{40}"' "$pin" | sort -u | grep -v "rev = \"$rev\"" || true)
if [[ -n $other ]]; then
    die "$pin itself disagrees with $rev: $(printf '%s ' $other)"
fi
patches=$(grep -cE '^[a-z0-9_-]+ = \{ git = "https://github\.com/anomalyco/rune"' "$pin" || true)
((patches >= 10)) || die "$pin looks truncated: $patches lines carry the dependency and its patches"

# Then every other mention in the tree has to agree. A file that names Rune
# with no revision at all is fine (a doc link, a URL); a file that names a
# different revision is the drift this exists to stop.
status=0
while IFS= read -r file; do
    [[ $file == "$pin" ]] && continue
    while IFS= read -r line; do
        [[ -n $line ]] || continue
        found=$( { grep -oE 'rev = "[0-9a-f]{7,40}"' <<<"$line" \
            | sed -E 's/rev = "(.*)"/\1/' | sort -u | tr '\n' ' '; } || true)
        # Every revision named on the line must be the pinned one, or a prefix of it.
        for one in $found; do
            [[ $rev == "$one"* ]] && continue
            printf 'check-rune-pin: %s names Rune revision %s, the pin is %s\n' "$file" "$one" "$rev" >&2
            printf '  %s\n' "$line" >&2
            status=1
        done
    done < <(grep -n 'anomalyco/rune' "$file" 2>/dev/null || true)
done < <(
    if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        git grep --untracked -l 'anomalyco/rune' -- . 2>/dev/null || true
    else
        grep -rl 'anomalyco/rune' --exclude-dir=.work --exclude-dir=target --exclude-dir=repo . 2>/dev/null || true
    fi
)

((status == 0)) || die "a second Rune revision is in the tree: bump $pin and every Cargo.toml that copies it, in one commit"
printf 'check-rune-pin: %s, and nothing else\n' "${rev:0:12}"
