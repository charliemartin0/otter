#!/usr/bin/env bash
# pkg/otter-holt's tests: the image's account of itself. This is the decision
# that says whether a rebuild is needed, so a wrong answer here is either silent
# rot (built from inputs nothing ships any more) or a needless 1.1 GB rebuild.
#
# `otter-holt image` is read-only by design, so this needs no root, no podman
# and no network: podman, pacman and the image's labels are stubs, and the build
# context is a fixture. What a stub cannot prove - that a failed build leaves the
# previous image serving - is proved in a VM; see reports/AGEN-25.md.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
holt=$here/../otter-holt
work=$(mktemp -d "${TMPDIR:-/tmp}/otter-holt-test.XXXXXXXX")
pass=0
fail=0

cleanup() { rm -rf -- "$work"; }
trap cleanup EXIT

stub=$work/bin
ctx=$work/context
mkdir -p "$stub" "$ctx"

# --- the packaged build context -------------------------------------------

printf 'FROM scratch\nCOPY otter-credentials /usr/local/bin/otter-credentials\n' >"$ctx/Containerfile"
printf '#!/bin/sh\nexit 0\n' >"$ctx/otter-credentials"
printf '#!/bin/sh\nexec capy "$@"\n' >"$ctx/otter-entrypoint"

# The manifest the image claims for that context, as the build would write it.
manifest_of() {
    local f rel
    for f in "$@" ; do
        rel=${f#"$ctx"/}
        printf '%s=%s\n' "$rel" "$(sha256sum -- "$f" | cut -c1-16)"
    done
}
image_inputs=$(manifest_of "$ctx/Containerfile" "$ctx/otter-credentials" "$ctx/otter-entrypoint" |
    awk -F= '{ printf "%s%s=%s", sep, $1, $2; sep = "," } END { print "" }')
# What the image and the current context hash to: sha256 of the manifest with
# one entry per line, first 8 hex (the same function otter-holt uses).
manifest_sha() { printf '%s
' "$(printf '%s
' "$1" | tr ',' '
')" | sha256sum | cut -c1-8; }
inputs_sha=$(manifest_sha "$image_inputs")

# --- stubs -----------------------------------------------------------------

cat >"$stub/podman" <<'EOF'
#!/usr/bin/env bash
# image inspect / run against the labels in $STUB_LABELS (null = no labels),
# and the kit's ps/exec for `token --prove`: ps says whether a kit runs, exec
# replays fixture files so the classification is the program's, not a stub's.
printf '%s\n' "$*" >>"$STUB_LOG"
case ${1:-} in
    image)
        [[ ${2:-} == inspect ]] || exit 1
        ref=${!#}
        if [[ -n ${STUB_MISSING:-} && $ref == "$STUB_MISSING" ]]; then
            printf 'Error: no such image %s\n' "$ref" >&2
            exit 125
        fi
        id=$STUB_IMAGE_ID
        labels=$STUB_LABELS
        if [[ $ref == *-previous ]]; then
            [[ -n ${STUB_PREVIOUS_ID:-} ]] || { printf 'Error: no such image\n' >&2; exit 125; }
            id=$STUB_PREVIOUS_ID
            labels=${STUB_PREVIOUS_LABELS:-null}
        fi
        printf '%s|%s|%s\n' "$id" "${STUB_EPOCH:-1700000000}" "$labels"
        ;;
    run)
        printf 'capy 0.11.0\n'
        ;;
    ps)
        [[ ${STUB_CONTAINER:-} == up ]] && printf 'kit\n'
        ;;
    exec)
        shift
        while (($#)); do
            case $1 in
                -e) shift 2 ;;
                -*) shift ;;
                *) break ;;
            esac
        done
        [[ ${1:-} == kit ]] && shift
        case ${1:-} in
            gh)
                case ${2:-} in
                    auth) cat "${STUB_GH_STATUS:-/dev/null}"; exit "${STUB_GH_STATUS_RC:-0}" ;;
                    api)
                        case ${3:-} in
                            user/repos*) cat "${STUB_GH_REPOS:-/dev/null}"; exit "${STUB_GH_REPOS_RC:-0}" ;;
                            repos/*) cat "${STUB_GH_REPO:-/dev/null}"; exit "${STUB_GH_REPO_RC:-0}" ;;
                        esac
                        ;;
                esac
                exit 0
                ;;
            git)
                cat "${STUB_LS_REMOTE:-/dev/null}"
                exit "${STUB_LS_REMOTE_RC:-0}"
                ;;
        esac
        exit 0
        ;;
esac
exit 0
EOF

cat >"$stub/systemctl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_LOG"
[[ ${1:-} == is-active ]] && printf '%s\n' "${STUB_UNIT_STATE:-inactive}"
exit 0
EOF

cat >"$stub/pacman" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_LOG"
[[ ${1:-} == -Q ]] && printf 'otter-holt %s\n' "$STUB_HOLT_VERSION"
exit 0
EOF

chmod 0755 "$stub/podman" "$stub/pacman" "$stub/systemctl"
export PATH=$stub:$PATH
export STUB_LOG=$work/calls.log
export STUB_HOLT_VERSION=0.1.0-5
export STUB_IMAGE_ID=sha256:1111111111111111111111111111111111111111111111111111111111111111
export OTTER_HOLT_BUILD_DIR=$ctx
export OTTER_HOLT_CONF=$work/holt.conf

cat >"$work/holt.conf" <<'FIX'
OTTER_AGENT_USER=otter-agent
OTTER_HOLT_KIT=kit-1
OTTER_HOLT_IMAGE=otter-holt:local
FIX

# Labels as the rebuild writes them: version, inputs, built.
labels_for() {
    jq -cn --arg v "$1" --arg i "$2" --arg b "${3:-2026-12-07T10:00:00Z}" \
        '{"io.otter.holt.version": $v, "io.otter.holt.inputs": $i, "io.otter.holt.built": $b}'
}

# --- helpers ---------------------------------------------------------------

ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$*"; }
notok() {
    fail=$((fail + 1))
    printf 'FAIL %s\n' "$*"
    [[ -n ${detail:-} ]] && printf '     %s\n' "$detail"
    detail=
    return 0
}

jq_is() {
    local filter=$1 want=$2 what=$3 got
    got=$(jq -r "$filter" <"$work/out" 2>/dev/null)
    if [[ $got == "$want" ]]; then
        ok "$what"
    else
        detail="jq '$filter' = '$got', wanted '$want'; body: $(tr '\n' ' ' <"$work/out" | cut -c1-260)"
        notok "$what"
    fi
}

has() {
    local needle=$1 what=$2 file=${3:-$work/out}
    if grep -qF -- "$needle" "$file"; then
        ok "$what"
    else
        detail="missing '$needle' in $(basename "$file"): $(tr '\n' '|' <"$file" | cut -c1-260)"
        notok "$what"
    fi
}

hasnt() {
    local needle=$1 what=$2 file=${3:-$work/out}
    if grep -qF -- "$needle" "$file"; then
        detail="found '$needle' in $(basename "$file")"
        notok "$what"
    else
        ok "$what"
    fi
}

image_json() {
    "$holt" image --json >"$work/out" 2>"$work/err"
    local rc=$?
    if (( rc != 0 )); then
        detail="'$holt image --json' exited $rc: $(tr '\n' ' ' <"$work/err" | cut -c1-200)"
        notok "image --json runs"
    fi
    return 0
}

# --- the image matches the packaged inputs --------------------------------

export STUB_LABELS=$(labels_for 0.1.0-5 "$image_inputs")
image_json
jq_is '.present' 'true' "the image is found"
jq_is '.holt_version' '0.1.0-5' "the packaged otter-holt version is reported"
jq_is '.image_version' '0.1.0-5' "the image's version label is reported"
jq_is '.built' '2026-12-07T10:00:00Z' "the image's build date label is reported"
jq_is '.dock_version' 'capy 0.11.0' "the Dock version comes from the image itself"
jq_is '.inputs_changed | length' '0' "nothing is named as changed"
jq_is '.rebuild_required' 'false' "a matching image needs no rebuild"
jq_is '.reason' 'the image matches the packaged build inputs' "and says why"
jq_is '.previous_present' 'false' "no previous image is claimed"

# --- one packaged file changed -------------------------------------------

printf 'FROM scratch\nCOPY otter-credentials /usr/local/bin/x\n' >"$ctx/Containerfile"
export STUB_LABELS=$(labels_for 0.1.0-5 "$image_inputs")
image_json
jq_is '.rebuild_required' 'true' "a changed Containerfile needs a rebuild"
jq_is '.inputs_changed | join(",")' 'Containerfile' "the changed file is named"
jq_is '.reason' 'the packaged build inputs differ from the image' "and the reason is the inputs"

# --- a file the image does not have --------------------------------------

printf 'FROM scratch\nCOPY otter-credentials /usr/local/bin/otter-credentials\n' >"$ctx/Containerfile"
: >"$ctx/otter-extra"
image_json
jq_is '.inputs_changed | join(",")' 'otter-extra' "a new input the image lacks is a change"
rm -f "$ctx/otter-extra"

# --- the image carries no labels (a v0.1 build) --------------------------

export STUB_LABELS=null
image_json
jq_is '.present' 'true' "an unlabelled image is still present"
jq_is '.image_version' 'null' "with no version label"
jq_is '.rebuild_required' 'true' "an unlabelled image needs one rebuild"
jq_is '.reason' 'the image carries no build labels (it was built before Otter recorded them)' "for a stated reason"

# --- no image at all -----------------------------------------------------

export STUB_LABELS=null STUB_MISSING='otter-holt:local'
image_json
jq_is '.present' 'false' "a missing image is absent, not an error"
jq_is '.rebuild_required' 'true' "a missing image needs a rebuild"
jq_is '.reason' 'the image has not been built yet' "and says so"
unset STUB_MISSING

# --- a version-only difference is not a rebuild --------------------------
# A pkgrel bump that changes no image input must not pull 1.1 GB again.

export STUB_LABELS=$(labels_for 0.1.0-4 "$image_inputs")
image_json
jq_is '.rebuild_required' 'false' "a version-only difference needs no rebuild"
jq_is '.version_note' 'the image was built from otter-holt 0.1.0-4; the packaged build inputs have not changed since' "but the drift is stated"
jq_is '.build_tag' "otter-holt:local-0.1.0-5-$inputs_sha" "the next build's tag is named"

# --- the previous image is reported for rollback -------------------------

export STUB_LABELS=$(labels_for 0.1.0-5 "$image_inputs")
export STUB_PREVIOUS_ID=sha256:0000000000000000000000000000000000000000000000000000000000000000
export STUB_PREVIOUS_LABELS=$(labels_for 0.1.0-4 "$image_inputs")
image_json
jq_is '.previous_present' 'true' "a kept previous image is reported"
jq_is '.previous_version' '0.1.0-4' "with its own version"
jq_is '.previous_tag' 'otter-holt:local-previous' "under the fixed rollback name"

jq_is '.inputs_hash | length' '8' "the packaged inputs hash is short and stable"
jq_is '.image_inputs_hash' "$inputs_sha" "and the image's hash is the one the build wrote"

# --- human output ---------------------------------------------------------

"$holt" image >"$work/out" 2>"$work/err"
has 'rebuild  not needed' "the human report says nothing is to be done"
has 'otter-holt:local-previous' "and names the rollback image"

export STUB_LABELS=null
"$holt" image >"$work/out" 2>"$work/err"
has 'rebuild  needed' "the human report asks for a rebuild when the labels are gone"

# --- the manifest is deterministic ---------------------------------------

a=$("$holt" image --json | jq -r '.inputs_hash')
b=$("$holt" image --json | jq -r '.inputs_hash')
[[ $a == "$b" ]] && ok "the same context hashes the same twice" || notok "the same context hashes the same twice"

# --- token --state: what is stored, never the value -----------------------
# The kit's credentials live in a fixture directory; no agent user exists here,
# so the state is "stored, but no kit is running".
creds=$work/kit-creds
mkdir -p "$creds"
chmod 0700 "$creds"
export OTTER_HOLT_CREDENTIALS=$creds
printf 'github_pat_TOKENTEST0123456789abcdef\n' >"$creds/github-token"
chmod 0600 "$creds/github-token"

"$holt" token --state >"$work/out" 2>"$work/err"
rc=$?
[[ $rc == 0 ]] && ok "token --state exits 0" || notok "token --state exits 0"
has 'stored=present' "token --state reports the token present"
has 'mode=600' "token --state reports the file mode"
has 'loaded=no-container' "token --state says no kit is running"
hasnt 'github_pat_TOKENTEST' "token --state never prints the value"
hasnt 'bytes' "token --state never prints a length"

chmod 0644 "$creds/github-token"
"$holt" token --state >"$work/out" 2>"$work/err"
has 'mode=644' "token --state reports a file any user can read"
chmod 0600 "$creds/github-token"

rm -f "$creds/github-token"
"$holt" token --state >"$work/out" 2>"$work/err"
has 'stored=absent' "token --state reports no token"
has 'loaded=absent' "and that nothing holds one"

"$holt" token --state extra >"$work/out" 2>"$work/err"
rc=$?
[[ $rc == 2 ]] && ok "token --state refuses further arguments" || notok "token --state refuses further arguments"

# --- --help: the verb list another program greps -------------------------
# otter-pair refuses to pair unless `otter-holt --help` names `pair-run`, so a
# usage text that cannot be printed is a machine that cannot be paired. This
# test is here because a $VARIABLE in the usage heredoc met `set -u` and took
# `--help` down with it on a fresh install (2026-12-08).

"$holt" --help >"$work/out" 2>"$work/err"
rc=$?
[[ $rc == 0 ]] && ok "--help exits 0" || notok "--help exits 0 (exit $rc: $(tail -n1 "$work/err"))"
has 'pair-run' "--help still names pair-run, which otter-pair greps for"
has 'token' "--help names the token verb"

# --- token --prove: the two commands a broken clone is made of -----------
# The kit is stubbed: `podman ps` reports a running kit and `podman exec`
# replays fixture files, so the classification below is the program's, not a
# stub's. The agent user is this test's own user, because as_agent has to be
# able to resolve one; the credentials directory from the tests above is where
# the token would be, and a fixture stands in for the value.
cat >"$work/holt.conf" <<FIX
OTTER_AGENT_USER=$(id -un)
OTTER_HOLT_KIT=kit-1
OTTER_HOLT_IMAGE=otter-holt:local
FIX
printf 'github_pat_TOKENTEST0123456789abcdef\n' >"$creds/github-token"
chmod 0600 "$creds/github-token"
printf 'github.com\n  ✓ Logged in to github.com account x-access-token (keyring)\n' >"$work/gh-status"
printf 'charliemartin0/otter\n' >"$work/gh-repos"
printf 'true\n' >"$work/gh-repo"
printf 'abc\trefs/heads/main\ndef\trefs/heads/dev\n' >"$work/ls-remote"
export STUB_CONTAINER=up
export STUB_GH_STATUS=$work/gh-status STUB_GH_REPOS=$work/gh-repos \
    STUB_GH_REPO=$work/gh-repo STUB_LS_REMOTE=$work/ls-remote

: >"$STUB_LOG"
"$holt" token --prove >"$work/out" 2>"$work/err"
rc=$?
[[ $rc == 0 ]] && ok "token --prove exits 0 for a working token" || notok "token --prove exits 0 for a working token (exit $rc)"
has 'prove=ok repo=charliemartin0/otter' "it names the repository it proved"
has 'auth status: logged in to github.com as x-access-token' "it reports gh logged in"
has 'charliemartin0/otter (private): git ls-remote read 2 branch(es)' "and the clone the kit's git made"
hasnt 'github_pat_TOKENTEST' "it never prints the value"
has 'gh api user/repos' "the repository is discovered through the kit's own gh" "$STUB_LOG"
has 'git ls-remote --heads https://github.com/charliemartin0/otter' "the clone is tried through the kit's own git" "$STUB_LOG"

: >"$STUB_LOG"
"$holt" token --prove --repo charliemartin0/private >"$work/out" 2>"$work/err"
has 'prove=ok repo=charliemartin0/private' "an explicit --repo is the one proved"
hasnt 'gh api user/repos' "and discovery does not run for it" "$STUB_LOG"

printf 'github.com\n  X Failed to log in to github.com account x-access-token (keyring)\n  - HTTP 401: Bad credentials (https://api.github.com/user)\n' >"$work/gh-status"
: >"$STUB_LOG"
STUB_GH_STATUS_RC=1 "$holt" token --prove >"$work/out" 2>"$work/err"
rc=$?
[[ $rc == 1 ]] && ok "a rejected token fails the proof" || notok "a rejected token fails the proof (exit $rc)"
has 'prove=rejected' "it says the token was rejected"
hasnt 'git ls-remote' "and never reaches the clone attempt" "$STUB_LOG"

printf 'github.com\n  ✓ Logged in to github.com account x-access-token (keyring)\n' >"$work/gh-status"
STUB_CONTAINER= "$holt" token --prove >"$work/out" 2>"$work/err"
rc=$?
[[ $rc == 3 ]] && ok "no running kit is exit 3, like --verify" || notok "no running kit is exit 3, like --verify (exit $rc)"
has 'prove=no-container' "and says why it could not be proved"

: >"$work/gh-repos"
"$holt" token --prove >"$work/out" 2>"$work/err"
rc=$?
[[ $rc == 1 ]] && ok "a token that sees no repository fails" || notok "a token that sees no repository fails (exit $rc)"
has 'prove=no-repo' "and says so"

printf 'false\n' >"$work/gh-repo"
: >"$STUB_LOG"
"$holt" token --prove --repo someone/public >"$work/out" 2>"$work/err"
rc=$?
[[ $rc == 1 ]] && ok "a public repository is refused" || notok "a public repository is refused (exit $rc)"
has 'prove=public repo=someone/public' "because it clones without a credential"
hasnt 'git ls-remote' "so no clone is claimed as proof" "$STUB_LOG"

: >"$work/gh-repo"
"$holt" token --prove --repo someone/private >"$work/out" 2>"$work/err"
rc=$?
[[ $rc == 1 ]] && ok "a repository the token cannot see fails" || notok "a repository the token cannot see fails (exit $rc)"
has 'prove=denied repo=someone/private' "and names it"

printf 'true\n' >"$work/gh-repo"
printf "remote: Repository not found.\nfatal: Authentication failed for 'https://github.com/someone/private/'\n" >"$work/ls-remote"
STUB_LS_REMOTE_RC=128 "$holt" token --prove --repo someone/private >"$work/out" 2>"$work/err"
rc=$?
[[ $rc == 1 ]] && ok "a clone that fails fails the proof" || notok "a clone that fails fails the proof (exit $rc)"
has 'prove=denied repo=someone/private' "even when gh itself is happy"
has 'git ls-remote failed (exit 128)' "and the git refusal is quoted"

# gh prints "as <login>" for a hosts.yml token and "account <login>" for a
# keyring one; the first has no "account" word at all, and a grep for one used
# to kill the whole function under pipefail (found on a VM, 2026-12-08).
printf 'github.com\n  ✓ Logged in to github.com as charliemartin0 (/home/capy/.config/gh/hosts.yml)\n  ✓ Git operations for github.com configured to use https protocol.\n' >"$work/gh-status"
printf 'charliemartin0/otter\n' >"$work/gh-repos"
printf 'true\n' >"$work/gh-repo"
"$holt" token --prove >"$work/out" 2>"$work/err"
rc=$?
[[ $rc == 0 ]] && ok "a hosts.yml login (no 'account' word) still proves" || notok "a hosts.yml login still proves (exit $rc)"
has 'logged in to github.com as charliemartin0' "and the login is named from 'as <login>'"

# The repository pick prefers a private repository over an alphabetically
# earlier public one: `unique` over the two lists did not, and a public
# repository clones without a credential, so it would prove nothing.
pick=$(sed -n "s/^REPO_PICK='\(.*\)'$/\1/p" "$holt")
[[ -n $pick ]] || notok "the repository pick is a named jq program the tests can run"
got=$(printf '%s' '[{"full_name":"a/Public","private":false},{"full_name":"a/private","private":true}]' | jq -r "$pick")
[[ $got == "a/private" ]] && ok "the pick takes a private repository over an earlier public one" ||
    notok "the pick takes a private repository over an earlier public one (got $got)"
got=$(printf '%s' '[{"full_name":"b/Public","private":false},{"full_name":"a/Public","private":false}]' | jq -r "$pick")
[[ $got == "a/Public" ]] && ok "and falls back to the first public one, which is refused later" ||
    notok "and falls back to the first public one (got $got)"

"$holt" token --prove --repo not-a-repo >"$work/out" 2>"$work/err"
rc=$?
[[ $rc == 2 ]] && ok "a --repo without OWNER/REPO is a usage error" || notok "a --repo without OWNER/REPO is a usage error (exit $rc)"

# --- the kit's AWS config: stored, reported, never printed ----------------
# Fake profile text only. A test that needed the real ~/.aws/config could not
# run in CI, and the shape is what is under test: 0600 in the kit's 0700
# directory, the value never printed, and a missing file survived.

AWS_CONFIG='[sso-session example]
sso_start_url = https://example.invalid/start
sso_region = eu-west-1

[profile demo]
sso_session = example
sso_account_id = 000000000000
sso_role_name = ReadOnly
region = eu-west-1'
printf '%s\n' "$AWS_CONFIG" >"$work/aws-config.txt"

rm -f "$creds/aws-config"
"$holt" aws-config <"$work/aws-config.txt" >"$work/out" 2>"$work/err"
rc=$?
[[ $rc == 0 ]] && ok "aws-config stores from stdin" || notok "aws-config stores from stdin (exit $rc: $(tail -n1 "$work/err"))"
[[ -f $creds/aws-config ]] && ok "the config is in the kit's credentials directory" || notok "the config is in the kit's credentials directory"
is "$(stat -c %a "$creds/aws-config" 2>/dev/null)" 600 "the stored config is 0600"
cmp -s "$work/aws-config.txt" "$creds/aws-config" && ok "the stored config is exact" || notok "the stored config is exact"
cat "$work/out" "$work/err" >"$work/all"
has 'stored' "it says what it stored" "$work/all"
hasnt 'example.invalid' "it never prints the start URL" "$work/all"
hasnt '000000000000' "it never prints an account id" "$work/all"

STUB_CONTAINER= "$holt" aws-config --state >"$work/out" 2>"$work/err"
rc=$?
[[ $rc == 0 ]] && ok "aws-config --state exits 0" || notok "aws-config --state exits 0"
has 'stored=present' "aws-config --state reports it stored"
has 'mode=600' "aws-config --state reports the mode"
has 'loaded=no-container' "aws-config --state says no kit is running"
hasnt 'example.invalid' "aws-config --state never prints the start URL"
hasnt '000000000000' "aws-config --state never prints an account id"
hasnt 'bytes' "aws-config --state never prints a length"

chmod 0644 "$creds/aws-config"
"$holt" aws-config --state >"$work/out" 2>"$work/err"
has 'mode=644' "aws-config --state reports a file any user can read"
chmod 0600 "$creds/aws-config"

"$holt" aws-config --state extra >"$work/out" 2>"$work/err"
rc=$?
[[ $rc == 2 ]] && ok "aws-config --state refuses further arguments" || notok "aws-config --state refuses further arguments (exit $rc)"

printf '[not a section\n' | "$holt" aws-config >"$work/out" 2>"$work/err"
rc=$?
[[ $rc == 2 ]] && ok "a file with no [section] header is refused" || notok "a file with no [section] header is refused (exit $rc)"
cat "$work/out" "$work/err" >"$work/all"
has 'not an AWS config' "it says why" "$work/all"
rm -f "$creds/aws-config"

"$holt" aws-config >"$work/out" 2>"$work/err"
rc=$?
is "$rc" 2 "an empty config is refused"
cat "$work/out" "$work/err" >"$work/all"
has 'no config on stdin' "it says nothing was written" "$work/all"
[[ -e $creds/aws-config ]] && notok "nothing was written for the empty value" || ok "nothing was written for the empty value"

"$holt" aws-config <"$work/aws-config.txt" >/dev/null 2>&1
"$holt" aws-config --remove >"$work/out" 2>"$work/err"
rc=$?
[[ $rc == 0 ]] && ok "aws-config --remove exits 0" || notok "aws-config --remove exits 0"
[[ -e $creds/aws-config ]] && notok "the config is gone" || ok "the config is gone"

"$holt" --help >"$work/out" 2>"$work/err"
has 'aws-config' "--help names the AWS config verb"

# --- otter-credentials: the kit writes ~/.aws/config at start ------------
# The script that runs inside the container, against a fixture HOME: this is
# the only place the file mode and the warning on a missing config are real.

creds_script=$here/../image/otter-credentials
khome=$work/kit-home
ksecrets=$work/kit-secrets
mkdir -p "$khome" "$ksecrets"
chmod 0700 "$ksecrets"
printf '%s\n' "$AWS_CONFIG" >"$ksecrets/aws-config"
chmod 0600 "$ksecrets/aws-config"

HOME=$khome OTTER_SECRETS_DIR=$ksecrets bash "$creds_script" sync >"$work/out" 2>"$work/err"
rc=$?
[[ $rc == 0 ]] && ok "sync exits 0 with an AWS config" || notok "sync exits 0 with an AWS config (exit $rc: $(tail -n1 "$work/err"))"
cat "$work/out" "$work/err" >"$work/all"
is "$(stat -c %a "$khome/.aws" 2>/dev/null)" 700 "the kit's ~/.aws is 0700"
is "$(stat -c %a "$khome/.aws/config" 2>/dev/null)" 600 "the kit's ~/.aws/config is 0600"
cmp -s "$ksecrets/aws-config" "$khome/.aws/config" && ok "the kit's copy is the stored config" || notok "the kit's copy is the stored config"
hasnt 'example.invalid' "sync never prints the start URL" "$work/all"
hasnt '000000000000' "sync never prints an account id" "$work/all"

HOME=$khome OTTER_SECRETS_DIR=$ksecrets bash "$creds_script" status >"$work/out" 2>"$work/err"
cat "$work/out" "$work/err" >"$work/all"
has 'aws-config' "status names the AWS config" "$work/all"
has "$khome/.aws/config" "status names where it wrote it" "$work/all"
hasnt 'example.invalid' "status never prints the start URL" "$work/all"
hasnt '000000000000' "status never prints an account id" "$work/all"

rm -f "$ksecrets/aws-config"
HOME=$khome OTTER_SECRETS_DIR=$ksecrets bash "$creds_script" sync >"$work/out" 2>"$work/err"
rc=$?
[[ $rc == 0 ]] && ok "a missing AWS config does not fail sync" || notok "a missing AWS config does not fail sync (exit $rc)"
cat "$work/out" "$work/err" >"$work/all"
has 'no AWS config' "it warns that there is no config" "$work/all"
has 'aws sso login' "it says an SSO profile still needs a login" "$work/all"
[[ -e $khome/.aws/config ]] && notok "the old copy is gone" || ok "the old copy is gone"

printf '[not a section\n' >"$ksecrets/aws-config"
HOME=$khome OTTER_SECRETS_DIR=$ksecrets bash "$creds_script" sync >"$work/out" 2>"$work/err"
rc=$?
[[ $rc == 0 ]] && ok "a malformed AWS config does not fail sync" || notok "a malformed AWS config does not fail sync (exit $rc)"
cat "$work/out" "$work/err" >"$work/all"
has 'not an AWS config' "sync says the stored file is not a config" "$work/all"
[[ -e $khome/.aws/config ]] && notok "nothing was written from it" || ok "nothing was written from it"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
