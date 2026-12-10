#!/usr/bin/env bash
# Preflight for the ISO build: every `package=version` pin in
# profiles/otter/packages.x86_64 must still resolve against the remote repos the
# profile builds from.
#
# CachyOS and Arch are rolling, so a repo bump deletes the pinned version. Run
# on its own this turns that into a one-minute failure that names the pin and
# the version the repo carries now, instead of a `target not found` buried in a
# pacstrap log.
#
# Repos served from a local file:// path are left out. The distro's own [otter]
# repo is built by scripts/build-repo.sh as part of the ISO build, so on a clean
# checkout it does not exist yet; it cannot drift, and its absence must not hide
# the CachyOS and Arch pins this script exists to check. A broken local repo
# fails the build itself, loudly.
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

# Same rewriting scripts/build-iso.sh does for the build host: the mirrorlists
# live in the profile, not at /etc/pacman.d here.
conf=$work_dir/pacman-build.conf
# Comments are stripped and a repo served from a local file:// path is left out
# with its whole section, so what pacman reads here is only remote repos.
sed "s|^Include = /etc/pacman.d/|Include = ${repo_root}/${profile_dir}/airootfs/etc/pacman.d/|" \
    "$profile_dir/airootfs/etc/pacman.conf" \
    | awk '
        function flush() { if (buffer != "" && !local) printf "%s", buffer; buffer = ""; local = 0 }
        /^[[:space:]]*#/ { next }
        /^[[:space:]]*$/ { next }
        /^\[/ { flush(); buffer = $0 "\n"; next }
        { if (buffer == "") { print; next }
          buffer = buffer $0 "\n"
          if ($0 ~ /^Server *= *file:\/\//) local = 1 }
        END { flush() }
    ' >"$conf"
mapfile -t repos < <(pacman-conf --config "$conf" --repo-list || true)
if (( ${#repos[@]} == 0 )); then
    echo "::error title=pacman.conf::cannot parse the generated pacman.conf ($conf)"
    exit 1
fi
printf 'check-pins: remote repos: %s\n' "${repos[*]}"

if ! pacman -Sy --config "$conf" --noconfirm >"$work_dir/sync.log" 2>&1; then
    {
        echo '## ISO build blocked: repo sync failed'
        echo
        echo 'The build could not read the remote package databases. Last lines of `pacman -Sy`:'
        echo
        echo '```'
        tail -n 20 "$work_dir/sync.log"
        echo '```'
    } | tee -a "$summary"
    echo "::error title=Repo sync::pacman -Sy against the profile's remote repos failed; see the job summary"
    exit 1
fi

mapfile -t packages < <(sed -e 's/#.*//' -e 's/[[:space:]]//g' -e '/^$/d' "$profile_dir/packages.x86_64")

problems=()
pins=()
table_rows=()
for spec in "${packages[@]}"; do
    [[ $spec == *=* ]] || continue
    pins+=("$spec")
    name=${spec%%=*}
    want=${spec#*=}
    # pacman -Si prints one block per repo, highest priority first; the first
    # block is the one pacman would install.
    info=$(pacman -Si --config "$conf" -- "$name" 2>/dev/null || true)
    have=$(awk -F': ' '/^Version/ { print $2; exit }' <<<"$info")
    repo=$(awk -F': ' '/^Repository/ { print $2; exit }' <<<"$info")
    if [[ -z $have ]]; then
        problems+=("$name is pinned to $want but is in no remote repo the profile configures")
        table_rows+=("| $name | $want | missing | pin broken |")
    elif [[ $have != "$want" ]]; then
        problems+=("$name is pinned to $want but [$repo] now carries $have")
        table_rows+=("| $name | $want | $have | pin broken |")
    else
        table_rows+=("| $name | $want | $have | ok |")
        printf 'check-pins: %s %s ok (%s)\n' "$name" "$want" "$repo"
    fi
done

# Resolving the pins as pacman would catches a dependency the repos broke
# underneath them, which a version comparison alone does not.
if (( ${#problems[@]} == 0 && ${#pins[@]} > 0 )); then
    if ! pacman -S --print --print-format '%n %v' --config "$conf" -- "${pins[@]}" \
            >"$work_dir/resolve.txt" 2>"$work_dir/resolve.err"; then
        while IFS= read -r error; do
            problems+=("the resolver rejects the pinned packages: $error")
        done < <(grep -E '^error:' "$work_dir/resolve.err" || true)
        if (( ${#problems[@]} == 0 )); then
            problems+=("the resolver rejects the pinned packages; see $work_dir/resolve.err")
        fi
    fi
fi

# The client role installs its desktop and its device firmware into the target
# at install time, from these same repos
# (pkg/otter-installer/files/{desktop,client-firmware}.packages). A package that
# left the repos would therefore fail on the installed machine, after the disk
# was wiped - resolve each set here instead, where the build can stop.
#
# Two sources, and each list mixes them: remote repos (everything from Arch and
# CachyOS) and the local [otter] repo this build produces from pkg/. The config
# above has [otter] stripped, so remote resolution cannot see those, and asking
# pacman for one would fail on a false alarm. A name built from pkg/ is checked
# differently: the build will produce it, and build-repo.sh fails loudly if its
# PKGBUILD is broken.
local_packages=()
for pkgbuild in "$repo_root"/pkg/*/PKGBUILD; do
    [[ -f $pkgbuild ]] || continue
    name=$(sed -n 's/^pkgname=\([^[:space:]]*\).*/\1/p' "$pkgbuild" | head -n1)
    [[ -n $name ]] && local_packages+=("$name")
done

client_sets=()
check_client_set() {
    local label=$1 list=$2
    local -a entries=() remote=() built=()
    local entry found=0 errfile
    if [[ ! -f $list ]]; then
        return 0
    fi
    mapfile -t entries < <(sed -e 's/#.*//' -e 's/[[:space:]]//g' -e '/^$/d' "$list")
    if (( ${#entries[@]} == 0 )); then
        problems+=("the client $label package list ($list) is empty")
        return 0
    fi
    for entry in "${entries[@]}"; do
        if printf '%s\n' "${local_packages[@]}" | grep -qxF -- "$entry"; then
            built+=("$entry")
        else
            remote+=("$entry")
        fi
    done
    if (( ${#built[@]} > 0 )); then
        printf 'check-pins: client %s, built from pkg/: %s\n' "$label" "${built[*]}"
    fi
    errfile=$work_dir/client-$label-resolve.err
    if (( ${#remote[@]} > 0 )) &&
       ! pacman -S --print --noconfirm --print-format '%n' --config "$conf" -- "${remote[@]}" \
           >"$work_dir/client-$label-resolve.txt" 2>"$errfile"; then
        while IFS= read -r entry; do
            problems+=("the client $label set does not resolve: $entry")
            found=1
        done < <(grep -E '^error:' "$errfile" || true)
        (( found )) || problems+=("the client $label set does not resolve; see $errfile")
    fi
    client_sets+=("${list#"$repo_root/"}: ${#entries[@]} packages")
}

check_client_set desktop "$repo_root/pkg/otter-installer/files/desktop.packages"
check_client_set firmware "$repo_root/pkg/otter-installer/files/client-firmware.packages"
# The server's two lists: the GPU families every server gets (otter#177) and the
# Wi-Fi half (#74). A name that left the repos would fail a server install after
# the disk was wiped, exactly as it would a client's.
check_client_set "server firmware" "$repo_root/pkg/otter-installer/files/server-firmware.packages"
check_client_set "server Wi-Fi firmware" "$repo_root/pkg/otter-installer/files/server-wifi-firmware.packages"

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
    if (( ${#client_sets[@]} > 0 )); then
        echo
        echo "### Client package sets"
        echo
        for entry in "${client_sets[@]}"; do
            printf '\140%s\140: %s, all resolve against the configured repos.\n' \
                "${entry%: *}" "${entry##*: }"
        done
    fi
} >>"$summary"
printf 'check-pins: all pins resolve\n'
for entry in "${client_sets[@]}"; do
    printf 'check-pins: client %s resolves (%s)\n' "${entry%: *}" "${entry##*: }"
done
