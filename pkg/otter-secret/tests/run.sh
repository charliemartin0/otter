#!/usr/bin/env bash
# pkg/otter-secret's tests: the operator surface over the two storage paths.
#
# otter-holt, otter-raft, systemctl and curl are stubs, so this needs no root,
# no kit, no raft and no network - makepkg runs it through check() on every
# build. What a stub cannot prove (that a real kit reloads the token, that
# github.com answers 401, that systemd restarts holt) is proved in a VM; see
# reports/AGEN-29.md.
set -uo pipefail
# The suite never reads the terminal: `makepkg` check() hands it the invoking
# terminal on stdin, and a stray prompt would hang the package build instead of
# failing it. Every value a test stores is piped.
exec </dev/null

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
cli=$here/../otter-secret
work=$(mktemp -d "${TMPDIR:-/tmp}/otter-secret-test.XXXXXXXX")
stub=$work/bin
st=$work/state
pass=0
fail=0

cleanup() { rm -rf -- "$work"; }
trap cleanup EXIT

mkdir -p "$stub" "$st" "$work/secrets"
chmod 700 "$work/secrets"

# --- stubs -----------------------------------------------------------------
# Every stub appends its argv and its environment to the same logs: the point
# of the exercise is that a value never reaches either.

cat >"$stub/otter-holt" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB/argv.log"
env >>"$STUB/env.log"
f=$STUB/holt-token
case ${1:-} in
    aws-config)
        a=$STUB/holt-aws-config
        case ${2:-} in
            --state)
                stored=absent
                [[ -f $a ]] && stored=present
                [[ -n ${STUB_HOLT_AWS_STORED:-} ]] && stored=$STUB_HOLT_AWS_STORED
                container=${STUB_HOLT_CONTAINER:-stopped}
                loaded=no-container
                if [[ -f $a && $container == running ]]; then
                    if [[ -f $STUB/restarted ]]; then loaded=yes; else loaded=${STUB_HOLT_AWS_LOADED_BEFORE:-stale}; fi
                elif [[ ! -f $a ]]; then
                    loaded=absent
                fi
                [[ -n ${STUB_HOLT_AWS_LOADED:-} ]] && loaded=$STUB_HOLT_AWS_LOADED
                printf 'path=%s\n' "$a"
                printf 'stored=%s\n' "$stored"
                printf 'mode=%s\n' "${STUB_HOLT_MODE:-600}"
                printf 'owner=%s\n' "${STUB_HOLT_OWNER:-1000}"
                printf 'agent_uid=1000\n'
                printf 'kit=kit-1\n'
                printf 'unit=%s\n' "${STUB_UNIT:-active}"
                printf 'container=%s\n' "$container"
                printf 'loaded=%s\n' "$loaded"
                ;;
            --remove)
                rm -f -- "$a" "$STUB/restarted"
                printf 'holt: removed %s\n' "$a" >&2
                ;;
            *)
                cat >"$a"
                rm -f -- "$STUB/restarted"
                printf 'holt: stored %s (0600 1000:1000)\n' "$a" >&2
                ;;
        esac
        ;;
    token)
        case ${2:-} in
            --state)
                stored=absent
                [[ -f $f ]] && stored=present
                [[ -n ${STUB_HOLT_STORED:-} ]] && stored=$STUB_HOLT_STORED
                container=${STUB_HOLT_CONTAINER:-stopped}
                loaded=no-container
                if [[ -f $f && $container == running ]]; then
                    if [[ -f $STUB/restarted ]]; then loaded=yes; else loaded=${STUB_HOLT_LOADED_BEFORE:-stale}; fi
                elif [[ ! -f $f ]]; then
                    loaded=absent
                fi
                [[ -n ${STUB_HOLT_LOADED:-} ]] && loaded=$STUB_HOLT_LOADED
                printf 'path=%s\n' "$f"
                printf 'stored=%s\n' "$stored"
                printf 'mode=%s\n' "${STUB_HOLT_MODE:-600}"
                printf 'owner=%s\n' "${STUB_HOLT_OWNER:-1000}"
                printf 'agent_uid=1000\n'
                printf 'kit=kit-1\n'
                printf 'unit=%s\n' "${STUB_UNIT:-active}"
                printf 'container=%s\n' "$container"
                printf 'loaded=%s\n' "$loaded"
                ;;
            --verify)
                live=${STUB_HOLT_LIVE:-ok}
                printf 'live=%s\n' "$live"
                [[ $live == ok ]]
                ;;
            --remove)
                rm -f -- "$f" "$STUB/restarted"
                printf 'holt: removed %s\n' "$f" >&2
                ;;
            *)
                IFS= read -r v || true
                printf '%s\n' "$v" >"$f"
                rm -f -- "$STUB/restarted"
                # The real command reports a size; the contract under test is
                # that otter-secret never repeats it.
                printf 'holt: stored %s (0600 1000:1000, %s bytes)\n' "$f" "${#v}" >&2
                ;;
        esac
        ;;
esac
exit 0
EOF

cat >"$stub/otter-raft" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB/argv.log"
env >>"$STUB/env.log"
oauth=$STUB/raft-credentials
pool=$STUB/raft-pool.key
case ${1:-} in
    credential)
        [[ ${2:-} == --state ]] || exit 1
        ostate=absent
        [[ -f $oauth ]] && ostate=present
        pstate=absent
        [[ -f $pool ]] && pstate=present
        [[ -n ${STUB_RAFT_OAUTH_STATE:-} ]] && ostate=$STUB_RAFT_OAUTH_STATE
        printf 'mode=%s\n' "${STUB_RAFT_MODE:-oauth}"
        printf 'oauth_path=%s\n' "$oauth"
        printf 'oauth_state=%s\n' "$ostate"
        printf 'oauth_mode=%s\n' "${STUB_RAFT_MODE_BITS:-600}"
        printf 'oauth_owner=%s\n' "${STUB_RAFT_OWNER:-0}"
        printf 'pool_path=%s\n' "$pool"
        printf 'pool_state=%s\n' "$pstate"
        printf 'pool_mode=%s\n' "${STUB_RAFT_MODE_BITS:-600}"
        printf 'pool_owner=%s\n' "${STUB_RAFT_OWNER:-0}"
        ;;
    rotate-credentials)
        poolmode=0 remove=0
        for a in "$@"; do
            [[ $a == --pool ]] && poolmode=1
            [[ $a == --remove ]] && remove=1
        done
        if ((remove)); then
            if ((poolmode)); then rm -f -- "$pool"; else rm -f -- "$oauth"; fi
            printf 'raft: removed\n' >&2
            exit 0
        fi
        IFS= read -r v || true
        if ((poolmode)); then printf '%s\n' "$v" >"$pool"; else printf '%s\n' "$v" >"$oauth"; fi
        printf 'raft: stored (%s bytes)\n' "${#v}" >&2
        ;;
    clients)
        if [[ ${STUB_RAFT_CLIENTS_RC:-0} != 0 ]]; then
            printf 'raft: HTTP 401\n' >&2
            exit "${STUB_RAFT_CLIENTS_RC}"
        fi
        printf 'raft: laptop 100.64.0.2 online\n'
        ;;
esac
exit 0
EOF

cat >"$stub/systemctl" <<'EOF'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >>"$STUB/argv.log"
case ${1:-} in
    is-active) printf '%s\n' "${STUB_UNIT:-active}" ;;
    restart)
        if [[ ${STUB_RESTART_FAILS:-0} == 1 ]]; then
            printf 'Job for holt.service failed\n' >&2
            exit 1
        fi
        : >"$STUB/restarted"
        ;;
esac
exit 0
EOF

cat >"$stub/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB/argv.log"
env >>"$STUB/env.log"
conf=
while (($#)); do
    case $1 in
        --config) conf=$2; shift 2 ;;
        *) shift ;;
    esac
done
[[ -n $conf ]] && { cat -- "$conf" >>"$STUB/curl.conf"; stat -c %a -- "$conf" >>"$STUB/curl.mode"; }
printf '%s' "${STUB_GITHUB_CODE:-200}"
exit 0
EOF

chmod 0755 "$stub/otter-holt" "$stub/otter-raft" "$stub/systemctl" "$stub/curl"
export PATH=$stub:$PATH
export STUB=$st
export STUB_GITHUB_CODE=200
export OTTER_SECRET_ALLOW_NONROOT=1
export OTTER_SECRET_DIR=$work/secrets
export OTTER_SECRET_GITHUB_API=https://api.github.com

# A value long enough that a length or a prefix would be recognisable in output.
GHNEW='github_pat_TESTVALUE_0123456789abcdefABCDEF'
GHOLD='github_pat_OLDVALUE_9876543210fedcbaFEDCBA'
USER1='S3cr3t-Value-For-The-Test-0123456789'
USER2='Replaced-Value-For-The-Test-abcdefghij'

# --- helpers ---------------------------------------------------------------

ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$*"; }
notok() {
    fail=$((fail + 1))
    printf 'FAIL %s\n' "$*"
    [[ -n ${detail:-} ]] && printf '     %s\n' "$detail"
    detail=
    return 0
}

has() {
    local needle=$1 what=$2 file=${3:-$work/all}
    if grep -qF -- "$needle" "$file"; then ok "$what"; else
        detail="missing '$needle' in $(basename "$file"): $(tr '\n' '|' <"$file" | cut -c1-260)"
        notok "$what"
    fi
}

hasnt() {
    local needle=$1 what=$2 file=${3:-$work/all}
    if grep -qF -- "$needle" "$file"; then
        notok "$what"
        detail="found '$needle' in $(basename "$file")"
    else
        ok "$what"
    fi
}

is() {
    local got=$1 want=$2 what=$3
    if [[ $got == "$want" ]]; then ok "$what"; else
        notok "$what"
        detail="got '$got', wanted '$want'"
    fi
}

runfail() { # what wanted-rc command...
    local what=$1 want=$2
    shift 2
    "$@" >"$work/out" 2>"$work/err"
    rc=$?
    cat "$work/out" "$work/err" >"$work/all"
    is "$rc" "$want" "$what exits $want"
}

# A leak is a shape, not a number (otter#88).
#
# `list` prints a UTC timestamp in its SET column, so "does the output contain
# the digits of the value's length" is a question the clock answers: USER1 is
# 36 bytes long, and b1185b1's run failed because it happened at 14:36:05Z.
# What is worth asserting is that the value, a prefix of it, or its length
# beside a word that names a length is absent. A bare digit run is not a leak.
leaks_value() { # FILE VALUE -> 0 when the output shows it
    local file=$1 value=$2 len=${#2}
    grep -qF -- "$value" "$file" && return 0
    grep -qF -- "${value:0:12}" "$file" && return 0
    grep -qiE -- "(^|[^[:alnum:]_])(lengths?|len|size|bytes?|chars?|characters?)[^[:alnum:]]{0,3}${len}([^[:alnum:]]|$)" "$file" && return 0
    grep -qiE -- "(^|[^[:alnum:]])${len}[[:space:]]*(bytes?|chars?|characters?)([^[:alnum:]]|$)" "$file" && return 0
    return 1
}

assert_no_leak() { # WHAT FILE VALUE
    local what=$1 file=$2 value=$3
    if leaks_value "$file" "$value"; then
        detail="the output renders '$value', a prefix of it, or its length: $(tr '\n' '|' <"$file" | cut -c1-260)"
        notok "$what"
    else
        ok "$what"
    fi
}

# --- a credential of your own: set from stdin ------------------------------

printf '%s\n' "$USER1" | "$cli" set example-api >"$work/out" 2>"$work/err"
rc=$?
cat "$work/out" "$work/err" >"$work/all"
is "$rc" 0 "set user secret exits 0"
is "$(stat -c %a "$work/secrets/example-api")" 600 "the value is stored in a 0600 file"
is "$(stat -c %a "$work/secrets")" 700 "the secret directory is 0700"
is "$(cat "$work/secrets/example-api")" "$USER1" "the stored value is exact"
has 'stored' 'set says what it stored'
hasnt "$USER1" 'set never prints the value'

# Nothing on the storage path saw the value in argv or in its environment.
if [[ -f $st/argv.log ]]; then
    hasnt "$USER1" 'the value is not in any child argv' "$st/argv.log"
else
    ok "no external command was needed to store a value"
fi
hasnt "$USER1" 'the value is not in any child environment' "$st/env.log"

# argv is refused, not read.
runfail 'set with the value as an argument' 2 "$cli" set example-api "$USER1"
has 'never from an argument' 'set says argv is refused'
is "$(cat "$work/secrets/example-api")" "$USER1" 'the refused set changed nothing'

# More than one line is refused rather than silently truncated.
printf '%s\nsecond-line\n' "$USER1" | "$cli" set two-lines >"$work/out" 2>"$work/err"
rc=$?
cat "$work/out" "$work/err" >"$work/all"
is "$rc" 2 "a multi-line value is refused"
has 'more than one line' 'it says why'
[[ -e $work/secrets/two-lines ]] && notok 'nothing was written for the refused value' || ok 'nothing was written for the refused value'

# An empty value is refused.
printf '\n' | "$cli" set empty >"$work/out" 2>"$work/err"
rc=$?
is "$rc" 2 "an empty value is refused"

# Control characters are refused.
printf 'ab\tcd\n' | "$cli" set control >"$work/out" 2>"$work/err"
rc=$?
is "$rc" 2 "a control character is refused"

# Names: reserved built-ins cannot be shadowed, and a name has to be usable.
runfail 'a name with a slash and no user/ prefix' 2 "$cli" set 'nested/thing'
runfail 'a reserved name under user/' 2 "$cli" set user/github-token
runfail 'an unknown verb' 2 "$cli" frobnicate

# A consumer is recorded and shown.
printf '%s\n' "$USER2" | "$cli" set with-consumer --consumer 'backup-script' >"$work/out" 2>"$work/err"
rc=$?
is "$rc" 0 "set --consumer exits 0"
is "$(cat "$work/secrets/.with-consumer.consumer")" 'backup-script' 'the consumer record is written'

# --- list: names and metadata, never a value ------------------------------

# The failing shape, reproduced: a SET column that renders the digits the old
# assertion grepped for. This run's list output says "2026-12-08 14:36", and it
# has to pass - b1185b1 failed on exactly that coincidence.
touch -d '2026-12-08 14:36:05' "$work/secrets/example-api" "$work/secrets/with-consumer"

"$cli" list >"$work/out" 2>"$work/err"
rc=$?
cat "$work/out" "$work/err" >"$work/all"
is "$rc" 0 "list exits 0 with healthy credentials"
has 'example-api' 'list shows the name'
has 'user' 'list shows the class'
has 'backup-script' 'list shows the recorded consumer'
has '(none recorded)' 'list says when no consumer is recorded'
has 'no values, prefixes or lengths are printed' 'list states the safety rule'
assert_no_leak 'list never prints the first value, a prefix of it, or a length' "$work/all" "$USER1"
assert_no_leak 'list never prints the second value, a prefix of it, or a length' "$work/all" "$USER2"
hasnt ' bytes' 'list never prints a byte count'

# --- the leak assertion itself, both ways ----------------------------------
# A test that cannot fail proves nothing, so leaks_value is exercised against
# outputs it must reject and against the one that must not be a rejection: the
# timestamp in a SET column. This is what keeps a bare-digit grep out of here.

fixture=$work/fixture
printf 'example-api  user  2026-12-08 14:36  (none recorded)  per command\n' >"$fixture"
if leaks_value "$fixture" "$USER1"; then
    detail="$(cat "$fixture")"
    notok 'a timestamp that happens to contain 36 is not a length'
else
    ok 'a timestamp that happens to contain 36 is not a length'
fi

printf 'example-api  user  %s\n' "$USER1" >"$fixture"
if leaks_value "$fixture" "$USER1"; then
    ok 'the assertion fails for an output that prints the value'
else
    notok 'the assertion fails for an output that prints the value'
fi

printf 'example-api  user  %s\n' "${USER1:0:12}" >"$fixture"
if leaks_value "$fixture" "$USER1"; then
    ok 'the assertion fails for an output that prints a prefix of the value'
else
    notok 'the assertion fails for an output that prints a prefix of the value'
fi

printf 'example-api  user  length %s\n' "${#USER1}" >"$fixture"
if leaks_value "$fixture" "$USER1"; then
    ok 'the assertion fails for an output that prints the length'
else
    detail="$(cat "$fixture")"
    notok 'the assertion fails for an output that prints the length'
fi

printf 'example-api  user  %s bytes\n' "${#USER1}" >"$fixture"
if leaks_value "$fixture" "$USER1"; then
    ok 'the assertion fails for an output that counts the bytes'
else
    detail="$(cat "$fixture")"
    notok 'the assertion fails for an output that counts the bytes'
fi

# --- rotate -----------------------------------------------------------------

runfail 'rotate of a credential that does not exist' 1 "$cli" rotate not-there
has 'nothing to rotate' 'rotate says to use set first'

printf '%s\n' "$USER2" | "$cli" rotate example-api >"$work/out" 2>"$work/err"
rc=$?
cat "$work/out" "$work/err" >"$work/all"
is "$rc" 0 "rotate user secret exits 0"
is "$(cat "$work/secrets/example-api")" "$USER2" 'rotate replaced the value'
has 'replaced' 'rotate says it replaced the value'

# --- rm: a value nothing runs on is removed without a flag ----------------

runfail 'rm of a credential that does not exist' 1 "$cli" rm not-there
runfail 'rm without a name' 2 "$cli" rm
"$cli" rm example-api >"$work/out" 2>"$work/err"
rc=$?
cat "$work/out" "$work/err" >"$work/all"
is "$rc" 0 "rm of an unconsumed value needs no --force"
[[ -e $work/secrets/example-api ]] && notok 'the file is gone' || ok 'the file is gone'

runfail 'rm of a value with a recorded consumer, no --force' 1 "$cli" rm with-consumer
has 'backup-script' 'the refusal names the consumer'
contains=$(cat "$work/secrets/with-consumer" 2>/dev/null || true)
is "$contains" "$USER2" 'the refused rm left the value alone'
"$cli" rm with-consumer --force >"$work/out" 2>"$work/err"
rc=$?
is "$rc" 0 "rm --force removes it"
[[ -e $work/secrets/with-consumer ]] && notok 'the value is gone' || ok 'the value is gone'
[[ -e $work/secrets/.with-consumer.consumer ]] && notok 'the consumer record is gone' || ok 'the consumer record is gone'

# --- the kit's GitHub token: holt stores it, otter-secret rotates it ------

# Seed the old value through holt, the way a machine that stored it before
# this tool existed looks.
printf '%s\n' "$GHOLD" >"$st/holt-token"
: >"$st/restarted"
export STUB_HOLT_CONTAINER=running

printf '%s\n' "$GHNEW" | STUB_GITHUB_CODE=401 "$cli" set github-token >"$work/out" 2>"$work/err"
rc=$?
cat "$work/out" "$work/err" >"$work/all"
is "$rc" 1 "set refuses a 401 from github.com"
has 'rejected' 'it names the rejection'
has 'Nothing was changed' 'it says the stored value is untouched'
is "$(cat "$st/holt-token")" "$GHOLD" 'the old token is still stored'

# The verification itself: the value reached curl through a 0600 config, never
# through argv.
has "$GHNEW" 'the value reached curl through its config file' "$st/curl.conf"
is "$(tail -n1 "$st/curl.mode")" 600 'the curl config is 0600'
hasnt "$GHNEW" 'the value is not in curl argv' "$st/argv.log"
hasnt "$GHNEW" 'the value is not in any child environment' "$st/env.log"

# A good rotation: verified, stored, the unit restarted, the kit made to
# authenticate with the new value.
printf '%s\n' "$GHNEW" | "$cli" rotate github-token >"$work/out" 2>"$work/err"
rc=$?
cat "$work/out" "$work/err" >"$work/all"
is "$rc" 0 "rotate github-token exits 0"
has 'verified: github.com accepts this value' 'the new value is verified before it replaces the old'
is "$(cat "$st/holt-token")" "$GHNEW" 'holt stored the new value'
has 'restarting holt.service' 'the tool says it restarts the unit'
grep -q 'systemctl restart holt.service' "$st/argv.log" && ok 'it really asked systemd to restart' || notok 'it really asked systemd to restart'
has 'verified: the running kit authenticated' 'the kit is made to prove the new value'
hasnt "$GHNEW" 'rotate never prints the value'

# A rotation the kit cannot take effect is a loud failure.
printf '%s\n' "$GHOLD" | STUB_HOLT_LIVE=rejected "$cli" rotate github-token >"$work/out" 2>"$work/err"
rc=$?
cat "$work/out" "$work/err" >"$work/all"
is "$rc" 1 "a kit that loads a rejected value fails loudly"
has 'REJECTED' 'and says the kit was rejected'

# A restart that fails is a loud failure too.
printf '%s\n' "$GHNEW" | STUB_RESTART_FAILS=1 "$cli" rotate github-token >"$work/out" 2>"$work/err"
rc=$?
cat "$work/out" "$work/err" >"$work/all"
is "$rc" 1 "a failed unit restart fails the rotation"
has 'did not restart' 'and says the kit still holds the old value until it does'

# A kit that is not running: the value is stored and the tool says so instead
# of pretending it was proved.
printf '%s\n' "$GHNEW" | STUB_UNIT=inactive "$cli" rotate github-token >"$work/out" 2>"$work/err"
rc=$?
cat "$work/out" "$work/err" >"$work/all"
is "$rc" 0 "rotating while no kit runs is not a failure"
has 'no running kit holds an old value' 'and says when the value will be used'

# list shows the kit class and never the value.
export STUB_UNIT=active STUB_HOLT_LIVE=ok STUB_HOLT_LOADED=yes
"$cli" list >"$work/out" 2>"$work/err"
rc=$?
cat "$work/out" "$work/err" >"$work/all"
is "$rc" 0 "list exits 0 with a stored kit token"
has 'github-token' 'list shows the kit credential'
has 'holt.service (kit kit-1)' 'list names the consumer'
has 'yes' 'list says the running kit holds it'
hasnt "$GHNEW" 'list never prints the kit token'
hasnt "${GHNEW:0:12}" 'list never prints a prefix of it'

# --- rm of a kit token: guarded while the kit runs ------------------------

# Put the running state back: holt stored the value, the kit has not restarted.
unset STUB_HOLT_LOADED
printf '%s\n' "$GHNEW" >"$st/holt-token"
rm -f "$st/restarted"
runfail 'rm of a kit token while the kit runs, no --force' 1 "$cli" rm github-token
has 'gh and git push to GitHub' 'the refusal names what stops working'
has '--force' 'the refusal asks for --force'
[[ -f $st/holt-token ]] && ok 'the refused rm left the token alone' || notok 'the refused rm left the token alone'

"$cli" rm github-token --force >"$work/out" 2>"$work/err"
rc=$?
cat "$work/out" "$work/err" >"$work/all"
is "$rc" 0 "rm --force removes the kit token"
[[ -f $st/holt-token ]] && notok 'the token file is gone' || ok 'the token file is gone'
has 'removed: github-token' 'it says what the machine looks like now'

# Not running: no flag needed.
printf '%s\n' "$GHNEW" >"$st/holt-token"
STUB_UNIT=inactive STUB_HOLT_CONTAINER=stopped "$cli" rm github-token >"$work/out" 2>"$work/err"
rc=$?
cat "$work/out" "$work/err" >"$work/all"
is "$rc" 0 "rm of a kit token nothing holds needs no --force"
has 'nothing had to be restarted' 'and says so'

# --- the kit's AWS config: otter-holt stores it, otter-secret rotates it ---
# Fake profile text, and no network: a config is not verified because there is
# nothing to verify it against. It carries profiles, and an SSO profile still
# needs `aws sso login` on the machine that uses it.

AWSOLD='[default]
region = eu-west-1

[profile demo]
sso_session = example
sso_account_id = 000000000000
sso_role_name = ReadOnly'
AWSNEW='[sso-session example]
sso_start_url = https://example.invalid/start
sso_region = eu-west-1

[profile demo]
sso_session = example
sso_account_id = 000000000000
sso_role_name = ReadOnly
region = eu-west-1'

runfail 'aws-config is reserved, so user/ cannot shadow it' 2 "$cli" set user/aws-config

printf '%s\n' "$AWSOLD" >"$st/holt-aws-config"
: >"$st/restarted"
printf '%s\n' "$AWSNEW" | "$cli" set aws-config >"$work/out" 2>"$work/err"
rc=$?
cat "$work/out" "$work/err" >"$work/all"
is "$rc" 0 "set aws-config exits 0"
is "$(cat "$st/holt-aws-config")" "$AWSNEW" 'holt stored the config'
has 'restarting holt.service' 'the tool says it restarts the unit'
grep -q 'systemctl restart holt.service' "$st/argv.log" && ok 'it really asked systemd to restart' || notok 'it really asked systemd to restart'
has 'verified: the running kit' 'the tool waits for the kit to show the new copy'
hasnt 'example.invalid' 'set never prints the start URL'
hasnt '000000000000' 'set never prints an account id'
hasnt 'example.invalid' 'the config is not in any child argv' "$st/argv.log"
hasnt 'example.invalid' 'the config is not in any child environment' "$st/env.log"

"$cli" list >"$work/out" 2>"$work/err"
rc=$?
cat "$work/out" "$work/err" >"$work/all"
is "$rc" 0 "list exits 0 with a stored AWS config"
has 'aws-config' 'list shows the AWS config'
has 'holt.service (kit kit-1)' 'list names the kit as its consumer'
has 'yes' 'list says the running kit holds it'
hasnt 'example.invalid' 'list never prints the start URL'
hasnt '000000000000' 'list never prints an account id'

rm -f "$st/holt-aws-config"
runfail 'rotate of aws-config that does not exist' 1 "$cli" rotate aws-config
has 'nothing to rotate' 'rotate says to store it first'

# --- rm of the kit's AWS config: guarded while the kit runs ---------------

printf '%s\n' "$AWSNEW" >"$st/holt-aws-config"
rm -f "$st/restarted"
runfail 'rm of aws-config while the kit runs, no --force' 1 "$cli" rm aws-config
has 'aws inside it uses these profiles' 'the refusal names what stops working'
has '--force' 'the refusal asks for --force'
[[ -f $st/holt-aws-config ]] && ok 'the refused rm left the config alone' || notok 'the refused rm left the config alone'

"$cli" rm aws-config --force >"$work/out" 2>"$work/err"
rc=$?
cat "$work/out" "$work/err" >"$work/all"
is "$rc" 0 "rm --force removes the AWS config"
[[ -f $st/holt-aws-config ]] && notok 'the config file is gone' || ok 'the config file is gone'
has 'removed: aws-config' 'it says what the machine looks like now'
runfail 'a second rm of aws-config' 1 "$cli" rm aws-config --force

# --- the raft's credentials -----------------------------------------------

printf '%s\n' 'kid123:tskey-client-SECRET-0123456789' | "$cli" set tailscale-oauth >"$work/out" 2>"$work/err"
rc=$?
cat "$work/out" "$work/err" >"$work/all"
is "$rc" 0 "set tailscale-oauth exits 0"
has 'verified: otter-raft exchanged a token' 'the raft proves the new credential before it is called done'
hasnt 'tskey-client-SECRET-0123456789' 'set never prints the client secret'
is "$(cat "$st/raft-credentials")" 'kid123:tskey-client-SECRET-0123456789' 'raft stored it'

runfail '--consumer on a fixed class' 2 bash -c "printf 'x\n' | '$cli' set tailscale-oauth --consumer thing"

printf '%s\n' 'kid123:tskey-client-SECRET-0123456789' | STUB_RAFT_CLIENTS_RC=1 "$cli" rotate tailscale-oauth >"$work/out" 2>"$work/err"
rc=$?
cat "$work/out" "$work/err" >"$work/all"
is "$rc" 1 "a raft that cannot use the new credential is a loud failure"
has 'could not use it' 'and says the rotation failed'

printf '%s\n' 'tskey-auth-POOLKEY-0123456789' | "$cli" set tailscale-pool >"$work/out" 2>"$work/err"
rc=$?
cat "$work/out" "$work/err" >"$work/all"
is "$rc" 0 "set tailscale-pool exits 0"
has 'next' 'the pool key is honest that a join is what proves it'

"$cli" list >"$work/out" 2>"$work/err"
rc=$?
cat "$work/out" "$work/err" >"$work/all"
has 'tailscale-oauth' 'list shows the raft credential'
has 'tailscale-pool' 'list shows the pool key'
has 'otter-raft add-client, clients, revoke' 'list names their consumer'

runfail 'rm of the raft credential without --force' 1 "$cli" rm tailscale-oauth
has 'stops' 'the refusal names what stops working'
"$cli" rm tailscale-oauth --force >"$work/out" 2>"$work/err"
rc=$?
cat "$work/out" "$work/err" >"$work/all"
is "$rc" 0 "rm of the raft credential with --force"
[[ -f $st/raft-credentials ]] && notok 'the raft credential is gone' || ok 'the raft credential is gone'
runfail 'a second rm' 1 "$cli" rm tailscale-oauth --force

# --- list flags a file other users can read --------------------------------

printf '%s\n' "$USER1" | "$cli" set loose >/dev/null 2>&1
chmod 644 "$work/secrets/loose"
"$cli" list >"$work/out" 2>"$work/err"
rc=$?
cat "$work/out" "$work/err" >"$work/all"
is "$rc" 1 "list exits 1 when a stored file is group/world readable"
has 'fix:' 'and names the fix'
has 'loose is mode 644' 'with the file and its mode'

# --- no root, no runtime: a machine with neither package -------------------

rm -rf "$work/secrets"
if PATH=/usr/bin:/bin "$cli" list >"$work/out" 2>"$work/err"; then
    cat "$work/out" "$work/err" >"$work/all"
    ok "list runs on a machine with neither otter-holt nor otter-raft"
else
    cat "$work/out" "$work/err" >"$work/all"
    detail="$(cat "$work/err")"
    notok "list runs on a machine with neither otter-holt nor otter-raft"
fi
has 'no credentials on this machine' 'and says there are none'

printf '\n%d passed, %d failed\n' "$pass" "$fail"
((fail == 0))
