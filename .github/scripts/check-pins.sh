#!/usr/bin/env bash
# Preflight for the ISO build: every `package=version` pin in
# profiles/otter/packages.x86_64 must still resolve against the repos the
# profile builds from.
#
# CachyOS and Arch are rolling, so a repo bump deletes the pinned version. Run
# on its own this turns that into a one-minute failure that names the pin and
# the version the repo carries now, instead of a `target not found` buried in a
# twenty-minute pacstrap log. Runs inside the build container, as root.
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
cd -- "$repo_root"

profile_dir=${PROFILE_DIR:-profiles/${PROFILE:-otter}}
work_dir=${WORK_DIR:-.work/pin-check}
summary=${GITHUB_STEP_SUMMARY:-/dev/null}
remedy='To bump a pin: `pacman -Si <package>` for the version the repos carry
now, update the `package=version` line in <profile>/packages.x86_64, then
rebuild and boot-test with `scripts/build-iso.sh` and `scripts/run-qemu.sh`.
See <profile>/README.md (Pinning).'
remedy=${remedy//<profile>/$profile_dir}

mkdir -p -- "$work_dir"

# Same rewriting scripts/build-iso.sh does: the mirrorlists live in the profile,
# not at /etc/pacman.d on the build host.
conf=$work_dir/pacman-build.conf
sed "s|^Include = /etc/pacman.d/|Include = ${repo_root}/${profile_dir}/airootfs/etc/pacman.d/|" \
    "$profile_dir/airootfs/etc/pacman.conf" >"$conf"
if ! pacman-conf --config "$conf" >/dev/null; then
    echo "::error title=pacman.conf::cannot parse the generated pacman.conf ($conf)"
    exit 1
fi

if ! pacman -Sy --config "$conf" --noconfirm >"$work_dir/sync.log" 2>&1; then
    {
        echo '## ISO build blocked: repo sync failed'
        echo
        echo 'The build could not read the CachyOS/Arch package databases. Last lines of `pacman -Sy`:'
        echo
        echo '```'
        tail -n 20 "$work_dir/sync.log"
        echo '```'
    } | tee -a "$summary"
    echo "::error title=Repo sync::pacman -Sy against the profile's repos failed; see the job summary"
    exit 1
fi

mapfile -t packages < <(sed -e 's/#.*//' -e 's/[[:space:]]//g' -e '/^$/d' "$profile_dir/packages.x86_64")

problems=()
table_rows=()
for spec in "${packages[@]}"; do
    [[ $spec == *=* ]] || continue
    name=${spec%%=*}
    want=${spec#*=}
    # pacman -Si prints one block per repo, highest priority first; the first
    # block is the one pacman would install.
    info=$(pacman -Si --config "$conf" -- "$name" 2>/dev/null || true)
    have=$(awk -F': ' '/^Version/ { print $2; exit }' <<<"$info")
    repo=$(awk -F': ' '/^Repository/ { print $2; exit }' <<<"$info")
    if [[ -z $have ]]; then
        problems+=("$name is pinned to $want but is in no repo the profile configures")
        table_rows+=("| $name | $want | missing | pin broken |")
    elif [[ $have != "$want" ]]; then
        problems+=("$name is pinned to $want but [$repo] now carries $have")
        table_rows+=("| $name | $want | $have | pin broken |")
    else
        table_rows+=("| $name | $want | $have | ok |")
        printf 'check-pins: %s %s ok (%s)\n' "$name" "$want" "$repo"
    fi
done

# Only worth resolving the whole list when each pin still exists: a broken pin
# already explains the failure.
if (( ${#problems[@]} == 0 )); then
    if ! pacman -S --print --print-format '%n %v' --config "$conf" -- "${packages[@]}" \
            >"$work_dir/resolve.txt" 2>"$work_dir/resolve.err"; then
        while IFS= read -r error; do
            problems+=("the resolver rejects the package list: $error")
        done < <(grep -E '^error:' "$work_dir/resolve.err" || true)
        if (( ${#problems[@]} == 0 )); then
            problems+=("the resolver rejects the package list; see $work_dir/resolve.err")
        fi
    fi
fi

if (( ${#problems[@]} > 0 )); then
    {
        echo '## ISO build blocked: package pins no longer match the repos'
        echo
        printf 'The CachyOS/Arch repos moved under `%s/packages.x86_64`, so the image cannot be built from them as pinned:\n' "$profile_dir"
        echo
        printf -- '- %s\n' "${problems[@]}"
        echo
        echo "$remedy"
    } | tee -a "$summary"
    for problem in "${problems[@]}"; do
        echo "::error title=Package pin drift::${problem}"
    done
    exit 1
fi

{
    echo '### Package pins'
    echo
    echo '| package | pinned | repos now have | status |'
    echo '| --- | --- | --- | --- |'
    printf '%s\n' "${table_rows[@]}"
} >>"$summary"
printf 'check-pins: all pins resolve\n'
