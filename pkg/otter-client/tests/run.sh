#!/usr/bin/env bash
# pkg/otter-client's tests: resolution and transport choice against a saved
# `tailscale status --json` document, with `ssh` and `tailscale` replaced by
# stubs that print their arguments. No tailnet, no network, no root - this is the
# part of the client role a build machine can check, and `makepkg` runs it
# through check() on every package build.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
cli=$here/../otter-client
# The client sources the shared resolver, which is otter-status's file. On a
# build machine that package is not installed, so point at the source tree; the
# installed path is /usr/lib/otter/resolve.sh.
export OTTER_RESOLVE_LIB=${OTTER_RESOLVE_LIB:-$here/../../otter-status/files/resolve.sh}
stub=$here/.stubs
pass=0
fail=0

cleanup() { rm -rf -- "$stub"; }
trap cleanup EXIT
cleanup
mkdir -p "$stub"

cat >"$stub/tailscale" <<'EOF'
#!/usr/bin/env bash
# What it was asked to dial, for the one check that compares the probe with the
# command. The policy test needs it whether the call succeeds or is refused.
if [[ -n ${STUB_TAILSCALE_LOG:-} ]]; then
    printf '%s\n' "$*" >>"$STUB_TAILSCALE_LOG"
fi
if [[ -n ${STUB_TAILSCALE_MESSAGE:-} ]]; then
    printf '%s\n' "$STUB_TAILSCALE_MESSAGE" >&2
    exit "${STUB_TAILSCALE_RC:-1}"
fi
printf 'tailscale %s\n' "$*"
exit "${STUB_TAILSCALE_RC:-0}"
EOF

# Silent on success so `doctor`'s probe (a no-op that also asks the server who
# it sees, so its command carries OTTER_USER=) reads as a key-authenticated
# reachability, and loud about its arguments for the transport tests.
cat >"$stub/ssh" <<'EOF'
#!/usr/bin/env bash
for arg in "$@"; do
    if [[ $arg == *"OTTER_USER="* ]]; then
        if [[ -n ${STUB_SSH_MESSAGE:-} ]]; then
            printf '%s\n' "$STUB_SSH_MESSAGE" >&2
        fi
        exit "${STUB_SSH_RC:-0}"
    fi
done
printf 'ssh %s\n' "$*"
exit "${STUB_SSH_RC:-0}"
EOF
chmod 0755 "$stub/tailscale" "$stub/ssh"

export PATH=$stub:$PATH
export OTTER_CLIENT_STATUS=$here/status.json
export OTTER_HOST_CONF=$here/host.conf

ok() {
    pass=$((pass + 1))
    printf 'ok   %s\n' "$*"
}

no() {
    fail=$((fail + 1))
    printf 'FAIL %s\n' "$*"
}

expect_eq() {
    local what=$1 want=$2 got=$3
    if [[ $want == "$got" ]]; then ok "$what"; else no "$what: want [$want], got [$got]"; fi
}

expect_in() {
    local what=$1 needle=$2 hay=$3
    if [[ $hay == *"$needle"* ]]; then ok "$what"; else no "$what: [$needle] not in: $hay"; fi
}

expect_missing() {
    local what=$1 needle=$2 hay=$3
    if [[ $hay != *"$needle"* ]]; then ok "$what"; else no "$what: [$needle] unexpectedly in: $hay"; fi
}

# --- discovery by tag, the default -----------------------------------------
out=$("$cli" find 2>&1)
expect_eq "find: header plus both tagged servers" 3 "$(printf '%s\n' "$out" | wc -l)"
expect_in "find: the online server is listed" "otter.tailnet-abc.ts.net" "$out"
expect_in "find: the offline server is listed too" "otter-2.tailnet-abc.ts.net" "$out"
expect_in "find: state comes from the tailnet" "offline" "$out"
expect_missing "find: an untagged peer is not a server" "nas" "$out"

# --- discovery as JSON -----------------------------------------------------
json=$("$cli" find --json 2>&1)
expect_eq "find --json: two servers" 2 "$(printf '%s' "$json" | jq 'length')"
expect_eq "find --json: everything carries the tag" "true" \
    "$(printf '%s' "$json" | jq 'all(.tags | index("tag:raft-server"))')"
expect_eq "find --json: ssh capability read from sshHostKeys" "true" \
    "$(printf '%s' "$json" | jq -r '.[] | select(.host == "otter") | .tailscale_ssh')"

# --- discovery by name -----------------------------------------------------
out=$("$cli" find --name otter 2>&1)
expect_eq "find --name otter: one row, matched by short name" 2 "$(printf '%s\n' "$out" | wc -l)"
expect_missing "find --name otter: not otter-2" "otter-2" "$out"

out=$("$cli" find --name otter.tailnet-abc.ts.net. 2>&1)
expect_eq "find --name <fqdn with trailing dot>: one row" 2 "$(printf '%s\n' "$out" | wc -l)"

out=$("$cli" find --name otter-2 --json 2>&1)
expect_eq "find --name otter-2: offline is still discoverable" "false" \
    "$(printf '%s' "$out" | jq -r '.[0].online')"

# --- a wrong tag diagnoses itself ------------------------------------------
out=$("$cli" find --tag tag:no-such-thing 2>&1)
rc=$?
expect_eq "find --tag <none>: exit 2" 2 "$rc"
expect_in "find --tag <none>: names the tag" "tag:no-such-thing" "$out"
expect_in "find --tag <none>: lists what the tailnet does have" "nas.tailnet-abc.ts.net" "$out"
expect_missing "find --tag <none>: no stray space before the full stop" "' " "$out"

# --- a host that is not in the tailnet -------------------------------------
out=$("$cli" find --name no-such-host 2>&1)
rc=$?
expect_eq "find --name <unknown>: exit 2" 2 "$rc"

# --- ssh: transport auto prefers Tailscale SSH when the peer advertises it --
out=$("$cli" ssh --name otter -- uptime 2>&1)
expect_in "ssh: auto on an sshHostKeys peer uses tailscale ssh as root" "tailscale ssh root@otter.tailnet-abc.ts.net uptime" "$out"

out=$("$cli" ssh --name otter --user alice -- uptime 2>&1)
expect_in "ssh: --user overrides the tailscale account" "tailscale ssh alice@otter.tailnet-abc.ts.net uptime" "$out"

# --- ssh: openssh when asked, with the bound on the command line ------------
out=$("$cli" ssh --name otter --transport openssh --batch -- uptime 2>&1)
expect_in "ssh --transport openssh: the real ssh, by MagicDNS name" "ssh " "$out"
expect_in "ssh: ConnectTimeout is on the command line" "-o ConnectTimeout=10" "$out"
expect_in "ssh: BatchMode only when asked" "-o BatchMode=yes" "$out"
expect_in "ssh: the remote command survives" "uptime" "$out"

out=$("$cli" ssh --name otter --transport openssh -- uptime 2>&1)
expect_missing "ssh: BatchMode is not set by default (a password must work)" "BatchMode" "$out"

out=$("$cli" ssh --name otter --transport openssh --tty -l charlie -- uptime 2>&1)
expect_in "ssh: --tty reaches ssh" " -t " "$out"
expect_in "ssh: -l reaches ssh" "-l charlie" "$out"

# --- ssh: a peer that is offline is never dialled ---------------------------
out=$("$cli" ssh --name otter-2 2>&1)
rc=$?
expect_eq "ssh <offline>: exit 255, like ssh's own connection failure" 255 "$rc"
expect_in "ssh <offline>: says offline" "offline in the tailnet" "$out"
expect_in "ssh <offline>: says when it was last seen" "last seen 2026-12-06T17:04:11Z" "$out"
expect_missing "ssh <offline>: nothing was dialled" "ssh otter-2" "$out"

# --- ssh: the tag path picks the server that is up -------------------------
out=$("$cli" ssh --tag tag:raft-server --transport openssh -- uptime 2>&1)
expect_in "ssh <tag>: resolves the online member" "otter.tailnet-abc.ts.net uptime" "$out"
expect_missing "ssh <tag>: not the offline member" "otter-2" "$out"

# --- doctor: bounded, non-interactive, honest about sessions ---------------
out=$("$cli" doctor 2>&1)
expect_in "doctor: the role from host.conf" "client" "$out"
expect_in "doctor: the discovery tag" "tag:raft-server" "$out"
expect_in "doctor: an sshHostKeys peer is probed over Tailscale SSH" "reachable, tailscale ssh" "$out"
expect_in "doctor: says sessions are not this machine's" "Capy sessions run in Capy's cloud" "$out"

# --- doctor's probe classifies what came back, and never exits non-zero ----
out=$(STUB_TAILSCALE_RC=255 STUB_TAILSCALE_MESSAGE="tailscale ssh: tailnet policy does not permit you to SSH to this node" STUB_SSH_RC=255 STUB_SSH_MESSAGE="ssh: connect to host otter port 22: Connection timed out" "$cli" doctor 2>&1)
expect_in "doctor: a timed-out probe reads as unreachable" "unreachable" "$out"
expect_missing "doctor: an unreachable server is not an error exit" "otter-client:" "$out"

out=$(STUB_TAILSCALE_RC=255 STUB_TAILSCALE_MESSAGE="tailscale ssh: tailnet policy does not permit you to SSH to this node" STUB_SSH_RC=255 STUB_SSH_MESSAGE="charlie@otter: Permission denied (publickey,password)." "$cli" doctor 2>&1)
expect_in "doctor: a password-only server reads as reachable" "reachable, wants a password" "$out"

out=$(STUB_TAILSCALE_RC=255 STUB_TAILSCALE_MESSAGE="tailscale ssh: tailnet policy does not permit you to SSH to this node" "$cli" doctor 2>&1)
expect_in "doctor: a policy refusal falls back to the OpenSSH probe" "reachable, key authentication" "$out"

# --- doctor probes the account `ssh` emits (#35) ---------------------------
# One stub answers whatever account it is handed, so every check above passes
# even when the probe dials a different user from the session. The probe must
# dial what `ssh` emits - root@<node> unless --user says otherwise - or doctor
# reports a server the command reaches as unreachable.
log=$stub/tailscale.log
: >"$log"
STUB_TAILSCALE_LOG=$log "$cli" doctor >/dev/null 2>&1
probed=$(awk '$1 == "ssh" { print $2; exit }' "$log")
emitted=$(printf '%s\n' "$("$cli" ssh --name otter -- uptime 2>&1)" |
    sed -nE 's/^tailscale ssh ([^ ]+) .*/\1/p')
expect_eq "doctor: the probe dials the account ssh emits, and both are root@<node>" \
    "root@otter.tailnet-abc.ts.net $emitted" "$probed $emitted"

# --- host.conf is optional, and the convention still applies ---------------
json=$(OTTER_HOST_CONF=/nonexistent "$cli" find --json 2>&1)
expect_eq "find: with no host.conf, the default tag is still tag:raft-server" 2 \
    "$(printf '%s' "$json" | jq 'length')"

# --- a tailnet with nothing in it is a diagnosis, not a stack trace --------
out=$(OTTER_CLIENT_STATUS=/dev/null "$cli" find 2>&1)
rc=$?
expect_eq "find on an empty tailnet: exit 2" 2 "$rc"
expect_in "find on an empty tailnet: says so" "none: is any machine on the tailnet" "$out"

printf '\n%s: %d passed, %d failed\n' "$(basename "$0")" "$pass" "$fail"
((fail == 0))
