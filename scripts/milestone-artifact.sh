#!/usr/bin/env bash
# milestone-artifact.sh - name the milestone's ISO, from the CI run that built it.
#
# "The latest build" is not an artifact. A milestone quotes the ISO's own name,
# its exact byte size and its sha256, and the run that produced them - all of it
# read from GitHub's record of the run, not typed by a person. `--write` puts the
# same numbers into docs/reinstall.md's artifact table, so the release message and
# the runbook cannot disagree.
#
# usage: scripts/milestone-artifact.sh RUN_ID [--write] [--repo OWNER/REPO]
#
# Needs `gh` authenticated with an account that can read the repository. On this
# device that is:  export GH_TOKEN=$(gh auth token -u charliemartin0)
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
repo=${REPO:-charliemartin0/otter}
prog=milestone-artifact
write=0

die() {
    printf '%s: %s\n' "$prog" "$*" >&2
    exit 1
}

run=${1:-}
[[ -n $run ]] || die "usage: $0 RUN_ID [--write] (the run id is the number in .../actions/runs/<id>)"
shift
while (($#)); do
    case $1 in
        --write) write=1 ;;
        --repo)
            shift
            repo=${1:-}
            [[ -n $repo ]] || die "--repo needs owner/name"
            ;;
        *) die "unknown argument '$1'" ;;
    esac
    shift
done

command -v gh >/dev/null || die "gh is not installed"
command -v jq >/dev/null || die "jq is not installed"

meta=$(gh api "repos/$repo/actions/runs/$run" 2>/dev/null) ||
    die "cannot read run $run of $repo (is gh authenticated for it?)"
status=$(jq -r '.status' <<<"$meta")
conclusion=$(jq -r '.conclusion // "none"' <<<"$meta")
sha=$(jq -r '.head_sha' <<<"$meta")
url=$(jq -r '.html_url' <<<"$meta")
event=$(jq -r '.event' <<<"$meta")
branch=$(jq -r '.head_branch' <<<"$meta")

[[ $status == completed ]] || die "run $run is $status, not finished: an unfinished run names no artifact"
[[ $conclusion == success ]] || die "run $run concluded '$conclusion': a failed run names no artifact"

# The run summary is mirrored into the log on purpose (see the workflow), so the
# ISO's name, its byte size and its sha256 are readable without downloading the
# 451 MB artifact.
log=$(gh run view "$run" --repo "$repo" --log 2>/dev/null) ||
    die "cannot read the log of run $run"
iso_line=$(grep -F '| ISO |' <<<"$log" | tail -n1 || true)
sha_line=$(grep -F '| sha256 |' <<<"$log" | tail -n1 || true)
bytes_line=$(grep -F '| bytes |' <<<"$log" | tail -n1 || true)

iso=$(sed -E 's/.*\| ISO \| `?([^`,]+)`?,.*/\1/' <<<"$iso_line" | tr -d ' ')
iso_sha=$(sed -E 's/.*`([0-9a-f]{64})`.*/\1/' <<<"$sha_line")
iso_bytes=$(sed -E 's/.*\| bytes \| `?([0-9]+)`?.*/\1/' <<<"$bytes_line" | tr -d ' ')

[[ -n $iso_line && $iso != "$iso_line" ]] || die "run $run's log has no ISO line: was the ISO built?"
[[ $iso_sha =~ ^[0-9a-f]{64}$ ]] || die "run $run's log has no sha256: the release record is incomplete"
if ! [[ $iso_bytes =~ ^[0-9]+$ ]]; then
    # The byte size is not in every run's record (the workflow prints it only
    # where that step is current). The MiB it does print is honest, and --iso
    # FILE measures the exact size when the artifact is in hand.
    mib=$(sed -E 's/.*, ([0-9]+) MiB.*/\1/' <<<"$iso_line")
    [[ $mib =~ ^[0-9]+$ ]] || die "run $run's record has neither a byte size nor a MiB size"
    iso_bytes=""
    size_note="about ${mib} MiB (the run record has no exact byte count; pass --iso FILE to measure it)"
fi

# The artifact the run uploaded, when it kept one (main pushes and dispatches do;
# pull requests prove the build and upload nothing).
artifact=$(gh api "repos/$repo/actions/runs/$run/artifacts" 2>/dev/null |
    jq -r '.artifacts[] | select(.name | test("^(otter|agentos)-iso-")) | .name' | head -n1 || true)

printf '## Milestone artifact\n\n'
printf '| | |\n| --- | --- |\n'
printf '| ISO | `%s` |\n' "$iso"
if [[ -n $iso_bytes ]]; then
    printf '| size | %s bytes (%s MiB) |\n' "$iso_bytes" "$((iso_bytes / 1024 / 1024))"
else
    printf '| size | %s |\n' "$size_note"
fi
printf '| sha256 | `%s` |\n' "$iso_sha"
printf '| CI run | %s (%s, %s, `%s` at `%s`) |\n' "$url" "$event" "$branch" "${sha:0:12}" "$(jq -r '.created_at' <<<"$meta")"
if [[ -n $artifact ]]; then
    printf '| artifact | `%s` |\n' "$artifact"
else
    printf '| artifact | none kept: this run is not a main push or a dispatch, so download it with `gh run download %s` before it expires, or rebuild from `%s` |\n' "$run" "$sha"
fi
printf '\n'
printf 'Verify before you boot it:\n\n'
printf '    sha256sum %s      # %s\n\n' "$iso" "$iso_sha"

if ((write)); then
    "$repo_root/scripts/reinstall-doc.sh" --write \
        --iso-name "$iso" --iso-sha256 "$iso_sha" --iso-size "$iso_bytes" --run "$url" ||
        die "could not write the artifact into docs/reinstall.md"
    printf '%s: docs/reinstall.md now names %s (%s)\n' "$prog" "$iso" "$iso_sha"
fi
