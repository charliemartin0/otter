#!/usr/bin/env bash
# otter-first-boot: the offline tests.
#
# No root, no podman, no network and no Capy: `otter-holt`, `systemctl`,
# `tailscale`, `otter-apps` and `otter-pair` are stubs in a temporary PATH, and
# the pairing transcripts are canned files. What that proves is the part a VM
# run cannot repeat on every build:
#
#   - the panel parse, the QR and the text block (URL and code, once);
#   - a fresh code after an expiry, and the same code never offered twice;
#   - dock's inline Yes/No replaced by a prompt whose default is Yes, and the
#     one keystroke that answers dock;
#   - a refusal saving nothing;
#   - an already-paired machine doing nothing;
#   - the wizard's order, its stamps, and a second run doing nothing.
#
# The real pairing needs a human approval in the Capy app; that is a VM run and
# the evidence is in reports/AGEN-S2.md. PKGBUILD's check() runs this, so a
# transcript the parser cannot read fails the ISO build.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
pair=$here/otter-pair
wizard=$here/otter-first-boot
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

pass=0
fail=0

ok() { pass=$((pass + 1)); printf '  ok   %s\n' "$*"; }
no() {
    fail=$((fail + 1))
    printf '  FAIL %s\n' "$*"
    if [[ -r $work/last.out ]]; then sed 's/^/       | /' "$work/last.out"; fi
}

check() {
    local what=$1
    shift
    if "$@"; then ok "$what"; else no "$what"; fi
}

ncheck() {
    local what=$1
    shift
    if "$@"; then no "$what (it succeeded)"; else ok "$what"; fi
}

contains() { grep -qF -- "$2" "$1" 2>/dev/null; }
bare_pair() { grep -qE '^otter-pair( --yes)?$' "$1" 2>/dev/null; }
not_contains() { ! grep -qF -- "$2" "$1" 2>/dev/null; }

# ---------------------------------------------------------------------------
# The machine the stubs believe in

export STUB_DIR=$work/stub
export STUB_CALLS=$work/calls
mkdir -p "$STUB_DIR" "$work/bin"

reset_machine() {
    rm -rf -- "$STUB_DIR" "$work/run" "$work/kit" "$work/state"
    mkdir -p "$STUB_DIR" "$work/bin"
    : >"$STUB_CALLS"
    printf 'active\n' >"$STUB_DIR/kit"
    printf '{"Self":{"DNSName":"otter-1.tail9fa2.ts.net."}}\n' >"$STUB_DIR/ts.json"
    : >"$STUB_DIR/keys"
    printf '0\n' >"$STUB_DIR/attempt"
}

# The pair container: replays $STUB_DIR/scenario.<n> line by line.
#
#   sleep:SEC   wait
#   read:       wait for one byte on stdin (the answer to dock's Yes/No) and
#               record it
#   writecred:  what dock does when the pairing is saved
#   anything    printed with \033-style escapes interpreted
cat >"$work/bin/otter-holt" <<'STUB'
#!/usr/bin/env bash
case ${1:-} in
    --help)
        printf 'usage: otter-holt <verb>\n\n  run       unit ExecStart\n  pair-run  the pair container\n'
        exit 0
        ;;
    token)
        printf 'otter-holt %s\n' "$*" >>"$STUB_CALLS"
        case ${2:-} in
            --state)
                [[ -e $STUB_DIR/token ]] && stored=present || stored=absent
                printf 'path=%s/github-token\nkit=kit-1\ndir_mode=700\nunit=active\ncontainer=running\n' "$OTTER_HOLT_STATE/credentials"
                printf 'stored=%s\nloaded=%s\n' "$stored" "$stored"
                ;;
            --prove)
                if [[ -r $STUB_DIR/prove.out ]]; then
                    cat "$STUB_DIR/prove.out"
                else
                    printf '  gh        auth status: logged in to github.com as x-access-token\n'
                    printf '  repo      charliemartin0/otter (private): git ls-remote read 2 branch(es)\n'
                    printf 'prove=ok repo=charliemartin0/otter\n'
                fi
                exit "${PROVE_EXIT:-0}"
                ;;
            --remove)
                rm -f -- "$STUB_DIR/token"
                exit 0
                ;;
            *) exit 2 ;;
        esac
        exit 0
        ;;
    pair-run)
        if [[ ${2:-} == --stop ]]; then printf 'stop\n' >>"$STUB_CALLS"; exit 0; fi
        printf 'pair-run\n' >>"$STUB_CALLS"
        n=$(cat "$STUB_DIR/attempt"); n=$((n + 1)); printf '%s\n' "$n" >"$STUB_DIR/attempt"
        scenario=$STUB_DIR/scenario.$n
        [[ -r $scenario ]] || { printf 'stub: no scenario.%s\n' "$n" >&2; exit 1; }
        # The scenario on fd 3, so `read:` can read the keystroke from stdin,
        # which is the pipe pair-run was started on.
        exec 3<"$scenario"
        while IFS= read -r line <&3; do
            case $line in
                sleep:*) sleep "${line#sleep:}" ;;
                read:*)
                    IFS= read -rn1 -t 15 c || c=timeout
                    printf 'key=%s\n' "$c" >>"$STUB_DIR/keys"
                    ;;
                writecred:*)
                    install -d -m 0700 -- "$OTTER_HOLT_STATE/dock"
                    printf '{"version":1,"deviceId":"device_01TESTCARD","orgId":"org_test","token":"tok"}\n' \
                        >"$OTTER_HOLT_STATE/dock/credential.json"
                    ;;
                *) printf '%b\n' "$line" ;;
            esac
        done
        exec 3<&-
        exit "${STUB_EXIT:-0}"
        ;;
    *) exit 2 ;;
esac
STUB

cat >"$work/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >>"$STUB_CALLS"
case ${1:-} in
    is-active) cat "$STUB_DIR/kit" ;;
    start) : ;;
    *) : ;;
esac
exit 0
STUB

cat >"$work/bin/tailscale" <<'STUB'
#!/usr/bin/env bash
case ${1:-} in
    status) cat "$STUB_DIR/ts.json" ;;
    *) : ;;
esac
exit 0
STUB

cat >"$work/bin/otter-apps" <<'STUB'
#!/usr/bin/env bash
printf 'otter-apps %s\n' "$*" >>"$STUB_CALLS"
printf 'stub otter-apps: %s\n' "$*"
exit "${APPS_EXIT:-0}"
STUB

cat >"$work/bin/otter-secret" <<'STUB'
#!/usr/bin/env bash
printf 'otter-secret %s\n' "$*" >>"$STUB_CALLS"
# The one line the wizard pipes in. Kept in the run directory so the test can
# assert it arrived - this is a fixture token, never a real credential.
value=$(head -n1)
printf '%s\n' "$value" >"$STUB_DIR/secret-value"
chmod 600 "$STUB_DIR/secret-value"
printf 'verified: github.com accepts this value\n'
if [[ ${SECRET_EXIT:-0} == 0 ]]; then : >"$STUB_DIR/token"; fi
exit "${SECRET_EXIT:-0}"
STUB

cat >"$work/bin/otter-monkey-setup" <<'STUB'
#!/usr/bin/env bash
printf 'otter-monkey-setup %s\n' "$*" >>"$STUB_CALLS"
printf 'monkey: monkeyd enabled for otter (active)\n'
exit "${MONKEY_SETUP_EXIT:-0}"
STUB

cat >"$work/bin/monkeyd" <<'STUB'
#!/usr/bin/env bash
printf 'monkeyd 0.3.0\n'
STUB

cat >"$work/bin/otter-pair" <<'STUB'
#!/usr/bin/env bash
printf 'otter-pair %s\n' "$*" >>"$STUB_CALLS"
case ${1:-} in
    --status) printf 'paired as otter-1 (device_01TESTCARD) · kit running · reachable at otter-1.tail9fa2.ts.net\n' ;;
    *)
        if [[ ${PAIR_EXIT:-0} == 0 ]]; then
            install -d -m 0700 -- "$OTTER_HOLT_STATE/dock"
            printf '{"version":1,"deviceId":"device_01TESTCARD"}\n' >"$OTTER_HOLT_STATE/dock/credential.json"
        fi
        exit "${PAIR_EXIT:-0}"
        ;;
esac
STUB

chmod +x "$work/bin/"*

export PATH=$work/bin:$PATH
export OTTER_PAIR_ASSUME_ROOT=1
export OTTER_FIRST_BOOT_ASSUME_ROOT=1
export OTTER_PAIR_RUN_DIR=$work/run
export OTTER_FIRST_BOOT_STATE=$work/state
export OTTER_HOLT_STATE=$work/kit
export OTTER_PAIR_CONF=$work/no-such-holt.conf
export OTTER_FIRST_BOOT_CONF=$work/no-such-holt.conf

run_pair() { OTTER_PAIR_ATTEMPTS=${1:-3} "$pair" "${@:2}" >"$work/last.out" 2>&1; }
run_wizard() { "$wizard" "$@" >"$work/last.out" 2>&1; }
run_monkey_step() {
    local input=$1
    shift
    printf '%s\n' "$input" | "$wizard" --step monkey "$@" >"$work/last.out" 2>&1
}
# Interactive: a pty for /dev/tty, so the prompt otter-pair asks is the real one.
run_tty() {
    local input=$1
    shift
    # script -e: the exit status is the child's, not script's own.
    printf '%s' "$input" | script -q -e -c "$(printf '%q ' "$@")" /dev/null >"$work/last.out" 2>&1
}

# ---------------------------------------------------------------------------
# A transcript shaped like dock's: the panel, then the confirmation, then the
# save. QBLH-TWVF is a real code from a probe run (2026-12-07), escapes and all.
panel() {
    local code=$1
    cat <<EOF
\\033[90m│\\033[39m  \\033[2mScan the code, or open\\033[22m                                \\033[90m│\\033[39m
\\033[90m│\\033[39m  \\033[1m\\033[36mhttps://capy.ai/settings/devices/link#code=${code}\\033[39m\\033[22m  \\033[90m│\\033[39m
\\033[90m│\\033[39m  \\033[2mCode\\033[22m  \\033[1m\\033[36m${code}\\033[39m\\033[22m
\\033[35m◒\\033[39m  Waiting for approval
EOF
}

reset_machine
panel AAAA-BBBB >"$STUB_DIR/scenario.1"
cat >>"$STUB_DIR/scenario.1" <<EOF
\\033[2mDevice device_01TESTCARD. Continue only if you approved this code yourself.\\033[22m
\\033[36m│\\033[39m  \\033[2m○\\033[22m \\033[2mYes\\033[22m \\033[2m/\\033[22m \\033[32m●\\033[39m No
read:
writecred:
\\033[32m◇\\033[39m  Paired \\033[2m· token saved in ~/.capy/dock, readable only by you\\033[22m
sleep:1
EOF
check "a code is drawn: URL and code in text" run_pair 1 --yes
check "the QR is drawn too (block glyphs)" contains "$work/last.out" "█"
check "the URL reaches the terminal" contains "$work/last.out" "https://capy.ai/settings/devices/link#code=AAAA-BBBB"
check "the code is printed on its own line" contains "$work/last.out" "Code  AAAA-BBBB"
check "one keystroke answered dock, and it was y" grep -qx 'key=y' "$STUB_DIR/keys"
check "the kit was started" contains "$STUB_CALLS" "systemctl start holt.service"
check "the pair container was stopped" contains "$STUB_CALLS" "stop"
check "the success line carries id, kit state and tailnet name" \
    grep -qE '^  paired as [a-z0-9.-]+ \(device_01TESTCARD\) · kit running · reachable at otter-1\.tail9fa2\.ts\.net$' "$work/last.out"

# ---------------------------------------------------------------------------
# An expired code is replaced by a fresh one, and only then paired.
reset_machine
panel AAAA-AAAA >"$STUB_DIR/scenario.1"
printf '\\033[31m■\\033[39m  Pairing expired. Run capy dock again for a fresh code.\n' >>"$STUB_DIR/scenario.1"
panel CCCC-DDDD >"$STUB_DIR/scenario.2"
cat >>"$STUB_DIR/scenario.2" <<EOF
Continue only if you approved this code yourself.
read:
writecred:
Paired · token saved in ~/.capy/dock
sleep:1
EOF
check "an expiry retries and pairs on the second code" run_pair 3 --yes
check "the first code was printed" contains "$work/last.out" "AAAA-AAAA"
check "the second code is a different one" contains "$work/last.out" "CCCC-DDDD"
check "it says it is asking again" contains "$work/last.out" "fresh code (attempt 2 of 3)"

# ---------------------------------------------------------------------------
# Every attempt expiring is a failure with the one command to run later.
reset_machine
for i in 1 2 3; do
    panel "E0E0-000$i" >"$STUB_DIR/scenario.$i"
    printf 'Pairing expired. Run capy dock again for a fresh code.\n' >>"$STUB_DIR/scenario.$i"
done
ncheck "three expired codes is a failure" run_pair 3 --yes
check "the failure names the number of codes" contains "$work/last.out" "3 codes expired without an approval"
check "the failure names the command" contains "$work/last.out" "sudo otter-pair"
ncheck "nothing was paired" test -e "$OTTER_HOLT_STATE/dock/credential.json"

# ---------------------------------------------------------------------------
# A refusal at the prompt saves nothing and says so.
reset_machine
panel GGGG-HHHH >"$STUB_DIR/scenario.1"
cat >>"$STUB_DIR/scenario.1" <<EOF
Continue only if you approved this code yourself.
read:
Pairing declined; nothing was saved. Device device_01TESTCARD stays listed.
EOF
if run_tty $'n\n' "$pair"; then
    no "an answered No is a failure"
else
    ok "an answered No is a failure"
fi
check "the prompt has Yes as its default" contains "$work/last.out" "Accept it here and save the pairing? [Y/n]"
check "the refusal reached dock as n" grep -qx 'key=n' "$STUB_DIR/keys"
check "the refusal is reported in words" contains "$work/last.out" "nothing was saved"
ncheck "a refusal wrote no credential" test -e "$OTTER_HOLT_STATE/dock/credential.json"

# ---------------------------------------------------------------------------
# An already-paired machine does nothing at all.
reset_machine
install -d -m 0700 -- "$OTTER_HOLT_STATE/dock"
printf '{"version":1,"deviceId":"device_01ALREADY"}\n' >"$OTTER_HOLT_STATE/dock/credential.json"
check "a paired machine exits 0" run_pair 1
check "it says so" contains "$work/last.out" "already paired"
check "it never started a pair container" not_contains "$STUB_CALLS" "pair-run"
check "--status prints the one line" run_pair 1 --status
check "--status names the stored device" contains "$work/last.out" "device_01ALREADY"

# ---------------------------------------------------------------------------
# The wizard: pairing, the GitHub token, then the picker, then stamps.
reset_machine
check "the wizard runs all three steps" run_wizard --yes
check "pairing ran" bare_pair "$STUB_CALLS"
check "the picker got the documented one line" \
    contains "$STUB_CALLS" "otter-apps install --defaults --yes"
check "the wizard printed the catalog's own list" contains "$STUB_CALLS" "otter-apps defaults"
check "before it installed that list" \
    test "$(grep -n 'otter-apps defaults' "$STUB_CALLS" | head -n1 | cut -d: -f1)" -lt "$(grep -n 'otter-apps install' "$STUB_CALLS" | head -n1 | cut -d: -f1)"
check "the pairing step is stamped" test -e "$work/state/steps/pairing"
check "the token step is stamped skipped without an answer" test -e "$work/state/steps/github.skipped"
check "the apps step is stamped" test -e "$work/state/steps/apps"
check "the Monkey step defaults to No and is stamped skipped" test -e "$work/state/steps/monkey.skipped"
check "and the daemon was not enabled" not_contains "$STUB_CALLS" "otter-monkey-setup"
check "the wizard is done" test -e "$work/state/done"
check "pairing came before the token step" \
    test "$(grep -nE '^otter-pair( --yes)?$' "$STUB_CALLS" | cut -d: -f1)" -lt "$(grep -n 'otter-holt token --state' "$STUB_CALLS" | head -n1 | cut -d: -f1)"
check "the token step came before the picker" \
    test "$(grep -n 'otter-holt token --state' "$STUB_CALLS" | head -n1 | cut -d: -f1)" -lt "$(grep -n 'otter-apps install' "$STUB_CALLS" | cut -d: -f1)"
check "--yes stores no token and names the command" contains "$work/last.out" "sudo otter-secret set github-token"

: >"$STUB_CALLS"
check "a second run is a no-op" run_wizard --yes
ncheck "and does not pair again" bare_pair "$STUB_CALLS"
check "and does not install again" not_contains "$STUB_CALLS" "otter-apps install"
check "and does not ask for a token again" not_contains "$STUB_CALLS" "token --prove"
ncheck "and stores nothing" grep -q 'otter-secret set' "$STUB_CALLS"

# --redo offers a finished step again, and only that step.
: >"$STUB_CALLS"
check "--redo offers the picker again" run_wizard --yes --redo --step apps
check "which installs again" contains "$STUB_CALLS" "otter-apps install --defaults --yes"
ncheck "--redo on the picker alone does not pair" bare_pair "$STUB_CALLS"

# ---------------------------------------------------------------------------
# The Monkey daemon step: default No, stamped, self-skipping when pkg absent.
reset_machine
check "the Monkey step is offered with default No" run_wizard --yes --step monkey
check "with --yes it enables nothing" not_contains "$STUB_CALLS" "otter-monkey-setup"
check "and says the command to enable it later" contains "$work/last.out" "sudo otter-monkey-setup"
check "the skip is stamped" test -e "$work/state/steps/monkey.skipped"
: >"$STUB_CALLS"
check "a skipped Monkey step is not asked again" run_wizard --yes --step monkey
check "which says so" contains "$work/last.out" "skipped earlier"
check "and enables nothing" not_contains "$STUB_CALLS" "otter-monkey-setup"

reset_machine
check "answering yes enables the Monkey daemon" run_monkey_step y
check "through otter-monkey-setup" contains "$STUB_CALLS" "otter-monkey-setup"
check "the step is stamped done" test -e "$work/state/steps/monkey"
ncheck "and not stamped skipped" test -e "$work/state/steps/monkey.skipped"
check "the result is said out loud" contains "$work/last.out" "monkey: daemon enabled"
: >"$STUB_CALLS"
check "a second run does nothing" run_monkey_step y
check "and says it was offered already" contains "$work/last.out" "offered already"
ncheck "and does not enable anything again" grep -q 'otter-monkey-setup' "$STUB_CALLS"

reset_machine
check "answering no stamps skipped" run_monkey_step n
check "and leaves the daemon disabled" not_contains "$STUB_CALLS" "otter-monkey-setup"
check "with the command to enable it later" contains "$work/last.out" "sudo otter-monkey-setup"
check "the skip is stamped" test -e "$work/state/steps/monkey.skipped"

reset_machine
MONKEY_SETUP_EXIT=1 run_monkey_step y
check "a failed setup fails the wizard" test $? -ne 0
check "and names the retry command" contains "$work/last.out" "sudo otter-monkey-setup"
check "the step is stamped offered either way" test -e "$work/state/steps/monkey"

reset_machine
: >"$STUB_CALLS"
check "--redo offers the Monkey step again" run_monkey_step y --redo
check "which enables it" contains "$STUB_CALLS" "otter-monkey-setup"

# otter-monkey absent is a clean skip, stamped, not a broken boot.
reset_machine
nobin=$work/nobin-monkey
install -d -- "$nobin"
for entry in /usr/bin/* /usr/local/bin/* "$work"/bin/*; do
    case ${entry##*/} in otter-monkey-setup | monkeyd) continue ;; esac
    ln -sf -- "$entry" "$nobin/" 2>/dev/null
done
check "a machine without otter-monkey skips the Monkey step" \
    env PATH="$nobin" "$wizard" --yes --step monkey >"$work/last.out" 2>&1
check "which is said out loud" contains "$work/last.out" "otter-monkey is not installed"
check "and stamped so it is not offered every boot" test -e "$work/state/steps/monkey"

# ---------------------------------------------------------------------------
# The GitHub step: the token a device thread's clone uses (#80).
#
# stdin is a pipe here, so there is no tty for `read -s` to quieten: what these
# assert is that the program itself never prints the value, and that a token
# which cannot clone a private repository is not left stored.
TOKEN_FIXTURE=github_pat_TESTTESTTEST0123456789
TOKEN_FIXTURE_2=github_pat_TESTTESTTEST9876543210

run_step_github() {
    local input=$1
    shift
    printf '%s\n' "$input" | "$wizard" --step github "$@" >"$work/last.out" 2>&1
}

reset_machine
check "a pasted token is stored through otter-secret" run_step_github "$TOKEN_FIXTURE"
check "the wizard pipes the token in, never as an argument" \
    test "$(cat "$STUB_DIR/secret-value" 2>/dev/null)" = "$TOKEN_FIXTURE"
check "the prompt says the input is not echoed" contains "$work/last.out" "input is not echoed"
check "the token is proved inside the kit" contains "$STUB_CALLS" "token --prove"
check "the proof names the kit's proof, not the host's" contains "$work/last.out" "git ls-remote read 2 branch(es)"
check "the verdict is said out loud" contains "$work/last.out" "verified inside the kit"
check "the value is never printed" not_contains "$work/last.out" "$TOKEN_FIXTURE"
check "and it is stored" test -e "$STUB_DIR/token"
check "the step is stamped done" test -e "$work/state/steps/github"
ncheck "and not stamped skipped" test -e "$work/state/steps/github.skipped"

# A second boot does not ask again once a token is stored.
: >"$STUB_CALLS"
check "a stored token is reported, not asked for" run_step_github ""
check "which is said in words" contains "$work/last.out" "already has a token"
ncheck "and otter-secret is not called" grep -q 'otter-secret set' "$STUB_CALLS"

# --redo re-opens the step, and Enter keeps what is stored.
check "--redo offers the token again" run_step_github "$TOKEN_FIXTURE_2" --redo
check "which replaces the stored value" test "$(cat "$STUB_DIR/secret-value")" = "$TOKEN_FIXTURE_2"

# Skipping prints the one command and says what will not work until it is run.
reset_machine
check "an empty answer skips the step" run_step_github ""
check "it names the exact command" contains "$work/last.out" "sudo otter-secret set github-token"
check "it says what breaks until then" contains "$work/last.out" "cannot clone a private"
check "nothing was stored" ncheck "nothing was stored" test -e "$STUB_DIR/token"
check "the skip is stamped" test -e "$work/state/steps/github.skipped"
check "a skipped step is not asked again" run_step_github ""
check "which says so" contains "$work/last.out" "skipped earlier"

# A token github.com refuses is not stored.
reset_machine
SECRET_EXIT=1 run_step_github "$TOKEN_FIXTURE"
ncheck "a refused token fails the step" test -e "$work/state/steps/github"
check "the refusal is explained" contains "$work/last.out" "the token was not accepted"
check "the value is not printed on the failure path either" not_contains "$work/last.out" "$TOKEN_FIXTURE"
ncheck "and nothing is left stored" test -e "$STUB_DIR/token"

# A token gh accepts but that cannot read a private repository is the exact
# failure this step exists to prevent: it does not stay stored.
reset_machine
printf '  gh        auth status: logged in to github.com as x-access-token\n  repo      charliemartin0/otter: git ls-remote failed (exit 128): fatal: Authentication failed\nprove=denied repo=charliemartin0/otter\n' >"$STUB_DIR/prove.out"
PROVE_EXIT=1 run_step_github "$TOKEN_FIXTURE"
check "the reason is printed" contains "$work/last.out" "Authentication failed"
check "the token is taken back out" contains "$STUB_CALLS" "token --remove"
ncheck "and is not stored" test -e "$STUB_DIR/token"
check "the step is not stamped, so it is offered again" ncheck "not stamped" test -e "$work/state/steps/github"

# An unpaired machine cannot prove it yet: the token stays, and the proof waits.
reset_machine
printf '  kit       no kit container is running, so the token cannot be proved inside it\nprove=no-container\n' >"$STUB_DIR/prove.out"
PROVE_EXIT=3 run_step_github "$TOKEN_FIXTURE"
check "the pending proof is said plainly" contains "$work/last.out" "could not be proved inside it"
check "the token is kept for when the kit runs" test -e "$STUB_DIR/token"
check "the step is stamped" test -e "$work/state/steps/github"

# ---------------------------------------------------------------------------
# A failed pairing leaves the machine usable, offered again next boot.
reset_machine
PAIR_EXIT=1 run_wizard --yes >"$work/last.out" 2>&1
ncheck "a failed pairing fails the wizard" test $? -eq 0
check "the recovery line is printed" contains "$work/last.out" "sudo otter-pair"
check "the picker still ran" contains "$STUB_CALLS" "otter-apps install --defaults --yes"
ncheck "the pairing step is not stamped" test -e "$work/state/steps/pairing"
ncheck "so the wizard runs again next boot" test -e "$work/state/done"

# ---------------------------------------------------------------------------
# An explicit skip is a decision: no nagging, and the picker still runs.
reset_machine
mkdir -p "$work/state/steps"
: >"$work/state/steps/pairing.skipped"
check "a skipped pairing does not stop the wizard" run_wizard --yes
check "the picker ran" contains "$STUB_CALLS" "otter-apps install --defaults --yes"
check "and the wizard finished" test -e "$work/state/done"
check "the skip is mentioned" contains "$work/last.out" "skipped earlier"

# ---------------------------------------------------------------------------
# otter-apps missing is a clean skip, not a broken boot.
reset_machine
# A machine without otter-apps still finishes, and says so. This test host is an
# Otter client, so /usr/bin holds the real package and simply moving the stub
# aside would run that instead - the lookup needs a PATH that carries everything
# in /usr/bin except otter-apps.
nobin=$work/nobin
install -d -- "$nobin"
for entry in /usr/bin/* /usr/local/bin/* "$work"/bin/*; do
    [[ ${entry##*/} == otter-apps ]] && continue
    ln -sf -- "$entry" "$nobin/" 2>/dev/null
done
check "a machine without otter-apps still finishes" \
    env PATH="$nobin" "$wizard" --yes --step apps >"$work/last.out" 2>&1
check "which is said out loud" contains "$work/last.out" "otter-apps is not installed"
check "and stamped so it is not offered every boot" test -e "$work/state/steps/apps"

# ---------------------------------------------------------------------------
printf '\n%s passed, %s failed\n' "$pass" "$fail"
((fail == 0))
