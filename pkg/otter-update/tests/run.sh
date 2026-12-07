#!/usr/bin/env bash
# pkg/otter-update's tests: role detection, the pacman transaction, the image
# decision, the order apply runs things in, and every exit code - against
# stubbed pacman, otter-holt and systemctl. No network, no root, no podman.
#
# makepkg runs this through check() on every build, so it has to be hermetic and
# quick. What it cannot test is real podman behaviour: that the build happens
# before the switch, and that a failed build leaves the previous image serving,
# is proved in VMs - see docs/updates.md and reports/AGEN-25.md.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
prog=$here/../otter-update
work=$(mktemp -d "${TMPDIR:-/tmp}/otter-update-test.XXXXXXXX")
pass=0
fail=0

cleanup() { rm -rf -- "$work"; }
trap cleanup EXIT

stub=$work/bin
mkdir -p "$stub"

# --- stubs -----------------------------------------------------------------

cat >"$stub/pacman" <<'EOF'
#!/usr/bin/env bash
# Says whichever operation it was asked for, from the fixtures in $STUB_*.
printf '%s\n' "$*" >>"$STUB_LOG"
op=
print=no
for a in "$@"; do
    case $a in
        -Syu) op=syu ;;
        -Sy) op=sy ;;
        -Su) op=su ;;
        -Sl) op=sl ;;
        -Q) op=q ;;
        --print) print=yes ;;
    esac
done
case $op in
    q) cat "$STUB_INSTALLED" ;;
    sl) awk '{ print "otter " $0 }' "$STUB_OTTER_PKGS" ;;
    su)
        [[ $print == yes ]] || { printf 'error: --print expected\n' >&2; exit 1; }
        cat "$STUB_TRANSACTION"
        ;;
    sy)
        if [[ ${STUB_SYNC_FAIL:-0} == 1 ]]; then
            printf 'error: failed to update otter (no such file or directory)\n' >&2
            printf 'error: failed to synchronise all databases\n' >&2
            exit 1
        fi
        ;;
    syu)
        if [[ ${STUB_UPGRADE_FAIL:-0} == 1 ]]; then
            printf 'error: failed to commit transaction (conflicting files)\n' >&2
            exit 1
        fi
        # The transaction really lands, so the post-apply state is readable -
        # including the release file, which on a real machine the otter-release
        # package rewrites.
        while read -r name ver; do
            [[ -n $name ]] || continue
            if grep -q "^$name " "$STUB_INSTALLED"; then
                sed -i "s/^$name .*/$name $ver/" "$STUB_INSTALLED"
            else
                printf '%s %s\n' "$name" "$ver" >>"$STUB_INSTALLED"
            fi
            if [[ $name == otter-release && -n ${STUB_VERSION_FILE:-} ]]; then
                printf '%s\n' \
                    "# fixture, rewritten by the otter-release package" \
                    'OTTER_VERSION="'"${ver%%-*}"'"' \
                    'OTTER_RELEASE="'"$ver"'"' \
                    'OTTER_BUILD_DATE="2026-12-07T10:00:00Z"' \
                    >"$STUB_VERSION_FILE"
            fi
        done <"$STUB_TRANSACTION"
        ;;
esac
exit 0
EOF

cat >"$stub/pacman-conf" <<'EOF'
#!/usr/bin/env bash
[[ ${1:-} == DBPath ]] && printf '%s\n' "$STUB_DBPATH"
exit 0
EOF

cat >"$stub/otter-holt" <<'EOF'
#!/usr/bin/env bash
printf 'holt %s\n' "$*" >>"$STUB_HOLT_LOG"
case ${1:-} in
    image)
        if [[ ${STUB_HOLT_LEGACY:-0} == 1 ]]; then
            printf 'otter-holt: unknown verb: image\n' >&2
            exit 2
        fi
        cat "$STUB_IMAGE_JSON"
        ;;
    rebuild)
        printf 'holt: building otter-holt:local-test\n'
        rc=${STUB_REBUILD_RC:-0}
        # 0 switched and restarted, 5 switched but the unit did not come back:
        # both leave the new image in place, which is what the caller reads.
        if { (( rc == 0 )) || (( rc == 5 )); } && [[ -n ${STUB_IMAGE_AFTER:-} ]]; then
            cp -- "$STUB_IMAGE_AFTER" "$STUB_IMAGE_JSON"
        fi
        exit "$rc"
        ;;
esac
exit 0
EOF

cat >"$stub/systemctl" <<'EOF'
#!/usr/bin/env bash
[[ ${1:-} == is-active ]] && printf '%s\n' "${STUB_UNIT_ACTIVE:-inactive}"
exit 0
EOF

chmod 0755 "$stub"/pacman "$stub"/pacman-conf "$stub"/otter-holt "$stub"/systemctl
export PATH=$stub:$PATH

# --- fixtures --------------------------------------------------------------

export STUB_LOG=$work/pacman.log
export STUB_HOLT_LOG=$work/holt.log
export STUB_INSTALLED=$work/installed
export STUB_TRANSACTION=$work/transaction
export STUB_OTTER_PKGS=$work/otter-pkgs
export STUB_IMAGE_JSON=$work/image.json
export STUB_DBPATH=$work/dbpath
export STUB_VERSION_FILE=$work/version
mkdir -p "$STUB_DBPATH/local"

# The installed machine: the ISO's Otter packages, plus a couple of distro ones.
cat >"$STUB_INSTALLED" <<'FIX'
bash 5.3.003-1
otter-holt 0.1.0-4
otter-release 0.1.0-1
otter-client 0.1.0-3
tar 1.35-2
FIX

cat >"$STUB_OTTER_PKGS" <<'FIX'
otter-holt 0.1.0-5
otter-release 0.1.0-2
otter-client 0.1.0-3
otter-update 0.1.0-1
FIX

cat >"$work/version" <<'FIX'
# fixture
OTTER_VERSION="0.1.0"
OTTER_RELEASE="0.1.0-1"
OTTER_BUILD_DATE="2026-12-05T20:00:00Z"
FIX

cat >"$work/pacman.conf" <<'FIX'
[options]
HoldPkg = pacman glibc

[otter]
SigLevel = Optional
Server = http://10.0.2.2:8099

[core]
Include = /etc/pacman.d/mirrorlist
FIX

cat >"$work/host-server.conf" <<'FIX'
OTTER_ROLE="server"
OTTER_HOSTNAME="raft-server"
FIX

cat >"$work/host-client.conf" <<'FIX'
OTTER_ROLE="client"
OTTER_HOSTNAME="raft-client"
FIX

# An image that matches its packaged inputs: no rebuild needed.
cat >"$STUB_IMAGE_JSON" <<'FIX'
{"tag":"otter-holt:local","present":true,"image_id":"sha256:1111111111111111111111111111111111111111111111111111111111111111","holt_version":"0.1.0-4","image_version":"0.1.0-4","built":"2026-12-05T22:10:00Z","created":"2026-12-05T22:10:00Z","dock_version":"0.11.0","inputs_hash":"aaaaaaaa","image_inputs_hash":"aaaaaaaa","inputs_changed":[],"rebuild_required":false,"reason":"the image matches the packaged build inputs","version_note":null,"build_tag":"otter-holt:local-0.1.0-4-aaaaaaaa","previous_tag":"otter-holt:local-previous","previous_present":false,"previous_id":null,"previous_version":null}
FIX

# The same image after a rebuild: new id, new version.
cat >"$work/image-after.json" <<'FIX'
{"tag":"otter-holt:local","present":true,"image_id":"sha256:2222222222222222222222222222222222222222222222222222222222222222","holt_version":"0.1.0-5","image_version":"0.1.0-5","built":"2026-12-07T10:00:00Z","created":"2026-12-07T10:00:00Z","dock_version":"0.11.0","inputs_hash":"bbbbbbbb","image_inputs_hash":"bbbbbbbb","inputs_changed":[],"rebuild_required":false,"reason":"the image matches the packaged build inputs","version_note":null,"build_tag":"otter-holt:local-0.1.0-5-bbbbbbbb","previous_tag":"otter-holt:local-previous","previous_present":true,"previous_id":"sha256:1111111111111111111111111111111111111111111111111111111111111111","previous_version":"0.1.0-4"}
FIX

export OTTER_UPDATE_HOST_CONF=$work/host-server.conf
export OTTER_UPDATE_PACMAN_CONF=$work/pacman.conf
export OTTER_UPDATE_VERSION_FILE=$work/version
export OTTER_UPDATE_HOLT=$stub/otter-holt
export OTTER_UPDATE_SYSTEMCTL=$stub/systemctl
export OTTER_UPDATE_PACMAN=$stub/pacman
# apply() needs root for real pacman, podman and systemctl; the stubs replace
# all three, and the tool gains no privilege from being told so.
export OTTER_UPDATE_TEST_UNPRIVILEGED=1

# --- helpers ---------------------------------------------------------------

ok() {
    pass=$((pass + 1))
    printf 'ok   %s\n' "$*"
}

notok() {
    fail=$((fail + 1))
    printf 'FAIL %s\n' "$*"
    [[ -n ${detail:-} ]] && printf '     %s\n' "$detail"
    detail=
    return 0
}

# expect_rc <wanted> <what> -- command...
expect_rc() {
    local want=$1 what=$2
    shift 3
    "$@" >"$work/out" 2>"$work/err"
    local rc=$?
    if (( rc == want )); then
        ok "$what (exit $rc)"
    else
        detail="wanted exit $want, got $rc; stderr: $(tr '\n' ' ' <"$work/err" | cut -c1-200)"
        notok "$what"
    fi
}

has() {
    local needle=$1 what=$2 file=${3:-$work/out}
    if grep -qF -- "$needle" "$file"; then
        ok "$what"
    else
        detail="missing '$needle' in $(basename "$file"): $(tr '\n' '|' <"$file" | cut -c1-300)"
        notok "$what"
    fi
}

lacks() {
    local needle=$1 what=$2 file=${3:-$work/out}
    if grep -qF -- "$needle" "$file"; then
        detail="unexpected '$needle' in $(basename "$file"): $(tr '\n' '|' <"$file" | cut -c1-300)"
        notok "$what"
    else
        ok "$what"
    fi
}

jq_is() {
    local filter=$1 want=$2 what=$3
    local got
    got=$(jq -r "$filter" <"$work/out" 2>/dev/null)
    if [[ $got == "$want" ]]; then
        ok "$what"
    else
        detail="jq '$filter' = '$got', wanted '$want'; body: $(tr '\n' ' ' <"$work/out" | cut -c1-300)"
        notok "$what"
    fi
}

reset_calls() { : >"$STUB_LOG"; : >"$STUB_HOLT_LOG"; }
no_package_fixture() {
    cp -- "$work/image-original.json" "$STUB_IMAGE_JSON"
    : >"$STUB_TRANSACTION"
}
restore_machine() {
    cat >"$STUB_INSTALLED" <<'FIX'
bash 5.3.003-1
otter-holt 0.1.0-4
otter-release 0.1.0-1
otter-client 0.1.0-3
tar 1.35-2
FIX
    cp -- "$work/image-original.json" "$STUB_IMAGE_JSON"
    : >"$STUB_TRANSACTION"
}
cp -- "$STUB_IMAGE_JSON" "$work/image-original.json"

# An update set that includes otter-holt (so the image rebuild is chained) and
# a distro package.
upgrade_fixture() {
    cat >"$STUB_TRANSACTION" <<'FIX'
otter-holt 0.1.0-5
otter-release 0.1.0-2
tar 1.35-3
FIX
}

# --- check: current --------------------------------------------------------

restore_machine
reset_calls
expect_rc 0 "check on a current machine exits 0" -- "$prog" check
has 'up to date' "the report says up to date"
has 'Otter 0.1.0 (release 0.1.0-1, built 2026-12-05T20:00:00Z)' "the system version comes from /usr/lib/otter/version"
has 'kit image  unchanged' "no image step is claimed when nothing changes"
lacks 'something to apply' "nothing is claimed to apply"

expect_rc 0 "check --json on a current machine exits 0" -- "$prog" check --json
jq_is '.schema' '1' "the document carries its schema number"
jq_is '.up_to_date' 'true' "up_to_date is true"
jq_is '.finished' 'true' "finished is true"
jq_is '.role' 'server' "the role comes from host.conf"
jq_is '.current.release' '0.1.0-1' "current.release is the installed release"
jq_is '.available.count' '0' "available.count is 0"
jq_is '.image_rebuild_required' 'false' "image_rebuild_required is false"
jq_is '.image_version.tag' 'otter-holt:local' "image_version names the tag"
jq_is '.image_version.version' '0.1.0-4' "image_version.version is the image's label"
jq_is '.image_version.build_date' '2026-12-05T22:10:00Z' "image_version carries the build date"
jq_is '.source.otter_server' 'http://10.0.2.2:8099' "the [otter] source is reported"
jq_is '.source.otter_is_local_copy' 'false' "a network source is not called a local copy"
jq_is '.notes | length' '0' "no notes on a clean check"

# --- check: updates available ---------------------------------------------

restore_machine
upgrade_fixture
reset_calls
expect_rc 10 "check exits 10 when packages are available" -- "$prog" check
has '3 update(s) (2 from [otter], 1 from the distro)' "the update set is counted by repo"
has 'otter-holt                 0.1.0-4      -> 0.1.0-5' "our packages are listed with from->to"
has 'kit image  would be rebuilt' "the chained image rebuild is named"
has 'otter-holt is in this update' "and why"

expect_rc 10 "check --json exits 10 too" -- "$prog" check --json
jq_is '.up_to_date' 'false' "up_to_date is false"
jq_is '.available.count' '3' "available.count is the transaction size"
jq_is '.available.release' '0.1.0-2' "available.release is the Otter release that would land"
jq_is '.available.version' '0.1.0' "available.version is its pkgver"
jq_is '.available.packages[0].repo' 'otter' "packages carry their repo"
jq_is '.image_rebuild_required' 'true' "the rebuild is chained when otter-holt is in the set"
jq_is '.image_version.version' '0.1.0-4' "image_version is what is running now"

# --- check: a client has no image step ------------------------------------

restore_machine
upgrade_fixture
reset_calls
export OTTER_UPDATE_HOST_CONF=$work/host-client.conf
expect_rc 10 "a client with updates exits 10" -- "$prog" check --json
jq_is '.role' 'client' "role is client"
jq_is '.image_rebuild_required' 'false' "a client never rebuilds an image"
jq_is '.image_version' 'null' "a client has no image_version"
jq_is '.notes | map(select(contains("client role"))) | length' '1' "the client role is explained"
export OTTER_UPDATE_HOST_CONF=$work/host-server.conf

# --- check: image inputs changed without a package ------------------------
# A hand-edited Containerfile is a rebuild reason even when pacman has nothing.

restore_machine
reset_calls
jq '.rebuild_required = true | .reason = "the packaged build inputs differ from the image" | .inputs_changed = ["Containerfile"]' \
    "$work/image-original.json" >"$STUB_IMAGE_JSON"
expect_rc 10 "changed image inputs alone make check exit 10" -- "$prog" check
has 'build inputs changed: Containerfile' "the changed file is named"
has 'the kit image'"'"'s packaged inputs no longer match' "and explained"

restore_machine
reset_calls
expect_rc 10 "--rebuild-image forces the image step into the plan" -- "$prog" check --json --rebuild-image
jq_is '.image_rebuild_required' 'true' "--rebuild-image marks the rebuild"

# --- check: the sources could not be reached ------------------------------

restore_machine
upgrade_fixture
reset_calls
export STUB_SYNC_FAIL=1
expect_rc 2 "a failed database refresh exits 2" -- "$prog" check --json
jq_is '.finished' 'false' "finished is false when the answer is incomplete"
jq_is '.notes | map(select(contains("could not be fully refreshed"))) | length' '1' "the failure is a note"
unset STUB_SYNC_FAIL

restore_machine
reset_calls
export STUB_SYNC_FAIL=1
expect_rc 2 "and apply refuses to act on an unknown set" -- "$prog" apply --yes
has 'refusing to apply' "apply says why"
unset STUB_SYNC_FAIL
lacks '-Syu' "nothing was upgraded" "$STUB_LOG"

# --- the [otter] repo is the ISO's baked copy -----------------------------

restore_machine
reset_calls
cp -- "$work/pacman.conf" "$work/pacman-local.conf"
sed -i 's|^Server = .*|Server = file:///usr/share/otter/repo|' "$work/pacman-local.conf"
export OTTER_UPDATE_PACMAN_CONF=$work/pacman-local.conf
expect_rc 0 "a machine on the ISO's local repo still checks" -- "$prog" check --json
jq_is '.source.otter_is_local_copy' 'true' "the local copy is reported as such"
jq_is '.notes | map(select(contains("local copy"))) | length' '1' "and explained in words"
export OTTER_UPDATE_PACMAN_CONF=$work/pacman.conf

# --- apply --dry-run changes nothing --------------------------------------

restore_machine
upgrade_fixture
reset_calls
expect_rc 0 "apply --dry-run exits 0" -- "$prog" apply --dry-run
has 'pacman -Syu        3 package(s)' "the transaction is named"
has 'the kit image would be rebuilt' "and the image step"
has 'nothing was changed' "and says nothing was changed"
lacks '-Syu' "pacman was not asked to upgrade" "$STUB_LOG"
lacks 'rebuild' "the image was not built" "$STUB_HOLT_LOG"
[[ $(awk '$1 == "otter-holt" { print $2 }' "$STUB_INSTALLED") == 0.1.0-4 ]] &&
    ok "the installed otter-holt did not move" || notok "the installed otter-holt did not move"

# --- apply without --yes does not run ------------------------------------

restore_machine
upgrade_fixture
reset_calls
expect_rc 4 "apply without --yes and without a terminal declines" -- "$prog" apply
lacks '-Syu' "nothing was upgraded" "$STUB_LOG"
lacks 'rebuild' "no image build" "$STUB_HOLT_LOG"

# --- apply: the order and the outcome ------------------------------------

restore_machine
upgrade_fixture
reset_calls
export STUB_IMAGE_AFTER=$work/image-after.json
expect_rc 0 "apply --yes applies everything and exits 0" -- "$prog" apply --yes
has '3 package(s) upgraded; now Otter 0.1.0 (release 0.1.0-2)' "the post-state is reported"
has 'is now otter-holt 0.1.0-5 (Dock 0.11.0)' "the new image is reported"
has 'the previous image is kept as otter-holt:local-previous' "the old image is said to be kept"
[[ $(awk '$1 == "otter-holt" { print $2 }' "$STUB_INSTALLED") == 0.1.0-5 ]] &&
    ok "otter-holt really upgraded" || notok "otter-holt really upgraded"
# The order is the property: the image is built from the *new* packages.
upgraded_line=$(grep -n -- '-Syu' "$STUB_LOG" | cut -d: -f1)
rebuild_line=$(grep -n -- 'rebuild' "$STUB_HOLT_LOG" | cut -d: -f1)
if [[ -n $upgraded_line && -n $rebuild_line ]]; then
    ok "the upgrade ran before the image rebuild"
else
    detail="-Syu at '$upgraded_line', rebuild at '$rebuild_line'"
    notok "the upgrade ran before the image rebuild"
fi
unset STUB_IMAGE_AFTER

# --- apply: a failed image build must not switch -------------------------

restore_machine
upgrade_fixture
reset_calls
export STUB_REBUILD_RC=3
expect_rc 3 "a failed image rebuild exits 3" -- "$prog" apply --yes
has 'NOT switched' "the report says the image was not switched"
has 'still serves the image it served before' "and that the kit keeps serving"
has '3 package(s) upgraded' "the system half is still reported as done"
jq -e '.image_id == "sha256:1111111111111111111111111111111111111111111111111111111111111111"' \
    <"$STUB_IMAGE_JSON" >/dev/null &&
    ok "the image the kit points at is unchanged" || notok "the image the kit points at is unchanged"
unset STUB_REBUILD_RC

# A rebuild that switches the image but cannot bring the unit back.
restore_machine
upgrade_fixture
reset_calls
export STUB_REBUILD_RC=5 STUB_IMAGE_AFTER=$work/image-after.json
expect_rc 5 "an image switched but a unit that will not restart exits 5" -- "$prog" apply --yes
has 'is now otter-holt 0.1.0-5' "the switch itself is reported"
unset STUB_REBUILD_RC STUB_IMAGE_AFTER

# --- apply: a failed upgrade never reaches the image ----------------------

restore_machine
upgrade_fixture
reset_calls
export STUB_UPGRADE_FAIL=1
expect_rc 2 "a failed upgrade exits 2" -- "$prog" apply --yes
has 'the kit image was not touched' "and says the kit was untouched" "$work/err"
lacks 'rebuild' "no image build ran" "$STUB_HOLT_LOG"
unset STUB_UPGRADE_FAIL

# --- apply on a client runs the system half only -------------------------

restore_machine
upgrade_fixture
reset_calls
export OTTER_UPDATE_HOST_CONF=$work/host-client.conf
expect_rc 0 "apply --yes on a client exits 0" -- "$prog" apply --yes
lacks 'rebuild' "a client never rebuilds an image" "$STUB_HOLT_LOG"
lacks 'kit      ' "and never mentions a kit image"
export OTTER_UPDATE_HOST_CONF=$work/host-server.conf

# --- apply with nothing to do --------------------------------------------

restore_machine
reset_calls
expect_rc 0 "apply on a current machine exits 0" -- "$prog" apply --yes
has 'nothing to apply' "and says so"
lacks '-Syu' "without running pacman" "$STUB_LOG"

# --- the upgrade path from a machine whose otter-holt predates 'image' ----
# The update carries the new verb, and the rebuild is the update's job, so this
# must be a note plus a chained rebuild - never "cannot tell".

restore_machine
upgrade_fixture
reset_calls
export STUB_HOLT_LEGACY=1
expect_rc 10 "an otter-holt without 'image' still checks, and still wants the update" -- "$prog" check --json
jq_is '.finished' 'true' "the check is still a finished answer"
jq_is '.image_rebuild_required' 'true' "the rebuild is chained from the package update"
jq_is '.image_version' 'null' "no image version is invented"
jq_is '.notes | map(select(contains("predates image reporting"))) | length' '1' "and the reason is stated"

restore_machine
reset_calls
expect_rc 0 "with nothing pending it reports current, with the note" -- "$prog" check
has 'predates image reporting' "the note is in the human report"
unset STUB_HOLT_LEGACY

# --- an image otter-holt cannot describe is not silently 'current' --------

restore_machine
reset_calls
printf 'not json\n' >"$STUB_IMAGE_JSON"
expect_rc 2 "an unreadable image report exits 2" -- "$prog" check
has 'could not report the image' "and is named"

restore_machine

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
