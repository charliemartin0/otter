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
# command. Every call is logged, including `up`: the join test asserts that the
# key reaches tailscaled as a file, never in argv.
if [[ -n ${STUB_TAILSCALE_LOG:-} ]]; then
    printf '%s\n' "$*" >>"$STUB_TAILSCALE_LOG"
fi
case ${1:-} in
    status)
        if [[ ${2:-} == --json && -n ${STUB_JOIN_STATUS:-} ]]; then
            cat "$STUB_JOIN_STATUS"
            exit 0
        fi
        ;;
    up)
        if [[ -n ${STUB_UP_MESSAGE:-} ]]; then
            printf '%s\n' "$STUB_UP_MESSAGE" >&2
            exit "${STUB_UP_RC:-1}"
        fi
        printf 'Success.\n'
        exit 0
        ;;
    ping)
        # The last argument is the host; the flags come before it.
        host=''
        for a in "$@"; do host=$a; done
        if [[ -n ${STUB_PING_MAP:-} ]]; then
            while read -r name ms route; do
                if [[ $host == "$name" ]]; then
                    if [[ $route == derp ]]; then
                        printf 'pong from %s (100.64.0.1) via DERP(lhr) in %sms\n' "$name" "$ms"
                    else
                        printf 'pong from %s (100.64.0.1) via 100.64.0.1:41641 in %sms\n' "$name" "$ms"
                    fi
                    exit 0
                fi
            done <"$STUB_PING_MAP"
        fi
        exit 1
        ;;
esac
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
# MagicDNS, without a resolver: the join test maps one name to one address.
cat >"$stub/getent" <<'EOF'
#!/usr/bin/env bash
if [[ ${1:-} == ahostsv4 && -n ${STUB_GETENT_MAP:-} ]]; then
    while read -r name ip; do
        if [[ $2 == "$name" ]]; then
            printf '%s STREAM %s\n' "$ip" "$name"
            exit 0
        fi
    done <"$STUB_GETENT_MAP"
    exit 2
fi
exec /usr/bin/getent "$@"
EOF
chmod 0755 "$stub/tailscale" "$stub/ssh" "$stub/getent"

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

# --- servers: every tagged server, with the tailnet's latency --------------
printf 'otter.tailnet-abc.ts.net 12 direct\n' >"$stub/ping.map"
export STUB_PING_MAP=$stub/ping.map
out=$("$cli" servers 2>&1)
rc=$?
expect_eq "servers: one answered, so exit 0" 0 "$rc"
expect_eq "servers: header plus both servers" 3 "$(printf '%s\n' "$out" | wc -l)"
expect_in "servers: the online server is listed" "otter.tailnet-abc.ts.net" "$out"
expect_in "servers: latency and route come from tailscale ping" "12 ms direct" "$out"
expect_in "servers: an online server was just seen" "now" "$out"
expect_in "servers: an offline one keeps its last-seen stamp" "2026-12-06T17:04:11Z" "$out"
expect_in "servers: the preference column exists" "PREFERRED" "$out"

json=$("$cli" servers --json 2>&1)
expect_eq "servers --json: two servers" 2 "$(printf '%s' "$json" | jq 'length')"
expect_eq "servers --json: latency_ms is a number" 12 \
    "$(printf '%s' "$json" | jq -r '.[] | select(.host == "otter") | .latency_ms')"
expect_eq "servers --json: the route is named" "direct" \
    "$(printf '%s' "$json" | jq -r '.[] | select(.host == "otter") | .route')"
expect_eq "servers --json: an offline server was not dialled" "false" \
    "$(printf '%s' "$json" | jq -r '.[] | select(.host == "otter-2") | .reachable')"
expect_eq "servers --json: last_seen is the tailnet's" "2026-12-06T17:04:11Z" \
    "$(printf '%s' "$json" | jq -r '.[] | select(.host == "otter-2") | .last_seen')"
expect_eq "servers --json: an online server has no stale last_seen" "null" \
    "$(printf '%s' "$json" | jq -r '.[] | select(.host == "otter") | (.last_seen | tostring)')"

log=$stub/ping.log
: >"$log"
STUB_TAILSCALE_LOG=$log "$cli" servers --no-ping >/dev/null 2>&1
expect_eq "servers --no-ping: no ping was sent" 0 "$(grep -c '^ping' "$log" || true)"

: >"$stub/ping.map"
out=$("$cli" servers 2>&1)
rc=$?
expect_eq "servers: known servers, none answering, exit 1" 1 "$rc"
expect_in "servers: an online server that does not answer says so" "no answer" "$out"
printf 'otter.tailnet-abc.ts.net 12 direct\n' >"$stub/ping.map"

out=$("$cli" servers --tag tag:no-such-thing 2>&1)
rc=$?
expect_eq "servers --tag <none>: exit 2" 2 "$rc"
expect_in "servers --tag <none>: lists what the tailnet does have" "nas.tailnet-abc.ts.net" "$out"
unset STUB_PING_MAP

# --- prefer: the default server is a name, never an address ----------------
cp "$here/host.conf" "$stub/pref.conf"
out=$(OTTER_HOST_CONF=$stub/pref.conf "$cli" prefer otter 2>&1)
rc=$?
expect_eq "prefer: exit 0" 0 "$rc"
expect_in "prefer: records the canonical MagicDNS name" "preferred server: otter.tailnet-abc.ts.net" "$out"
expect_in "prefer: host.conf gets a name" \
    'OTTER_RAFT_PREFERRED_SERVER="otter.tailnet-abc.ts.net"' "$(cat "$stub/pref.conf")"
out=$(OTTER_HOST_CONF=$stub/pref.conf "$cli" servers 2>&1)
expect_in "servers: the preferred server is marked" \
    "*" "$(printf '%s\n' "$out" | grep '^otter.tailnet-abc.ts.net')"
expect_in "prefer (no name): shows the current default" "preferred server: otter.tailnet-abc.ts.net" \
    "$(OTTER_HOST_CONF=$stub/pref.conf "$cli" prefer 2>&1)"

out=$(OTTER_HOST_CONF=$stub/pref.conf "$cli" prefer 100.64.0.1 2>&1)
rc=$?
expect_eq "prefer: an address is refused" 1 "$rc"
expect_in "prefer: says a server is recorded by name" "never by address" "$out"
expect_missing "prefer: the refused address is not written" "100.64.0.1" "$(cat "$stub/pref.conf")"

out=$(OTTER_HOST_CONF=$stub/pref.conf "$cli" prefer nas 2>&1)
rc=$?
expect_eq "prefer: an untagged host is refused" 1 "$rc"
expect_in "prefer: says no server carries the tag" "no server carrying tag:raft-server" "$out"

cp "$stub/pref.conf" "$stub/pref-bad.conf"
printf 'OTTER_RAFT_PREFERRED_SERVER="100.64.0.1"\n' >>"$stub/pref-bad.conf"
out=$(OTTER_HOST_CONF=$stub/pref-bad.conf "$cli" servers 2>&1)
rc=$?
expect_eq "servers: an address in host.conf is a refusal" 1 "$rc"
expect_in "servers: names the contract" "not a tailnet name" "$out"

OTTER_HOST_CONF=$stub/pref.conf "$cli" prefer --clear >/dev/null 2>&1
expect_missing "prefer --clear: removes the line" "OTTER_RAFT_PREFERRED_SERVER" "$(cat "$stub/pref.conf")"

# --- ssh with several servers: ask, refuse, or use the preference ----------
cat >"$stub/status-many.json" <<'EOF'
{
  "Version": "1.86.2",
  "BackendState": "Running",
  "Self": {"ID": "nSELF", "HostName": "laptop", "DNSName": "laptop.tailnet-abc.ts.net.",
           "Tags": ["tag:raft-client"], "Online": true, "TailscaleIPs": ["100.64.0.2"]},
  "Peer": {
    "nSERVER1": {"ID": "nSERVER1", "HostName": "otter", "DNSName": "otter.tailnet-abc.ts.net.",
                 "Tags": ["tag:raft-server"], "Online": true, "TailscaleIPs": ["100.64.0.1"],
                 "sshHostKeys": ["ssh-ed25519 fixture"]},
    "nSERVER2": {"ID": "nSERVER2", "HostName": "otter-2", "DNSName": "otter-2.tailnet-abc.ts.net.",
                 "Tags": ["tag:raft-server"], "Online": true, "TailscaleIPs": ["100.64.0.3"]},
    "nNAS": {"ID": "nNAS", "HostName": "nas", "DNSName": "nas.tailnet-abc.ts.net.",
             "Online": true, "TailscaleIPs": ["100.64.0.4"]}
  }
}
EOF
out=$(OTTER_CLIENT_STATUS=$stub/status-many.json "$cli" ssh --transport openssh -- uptime 2>&1)
rc=$?
expect_eq "ssh: several online, no preference, no terminal: exit 2" 2 "$rc"
expect_in "ssh: names how many servers carry the tag" "2 servers carry tag:raft-server" "$out"
expect_in "ssh: offers --to" "--to NAME" "$out"
expect_in "ssh: offers a recorded preference" "prefer NAME" "$out"

out=$(OTTER_CLIENT_STATUS=$stub/status-many.json OTTER_HOST_CONF=$stub/pref.conf "$cli" ssh --transport openssh -- uptime 2>&1)
expect_in "ssh: with no preference left, still refuses rather than choosing" "2 servers carry" "$out"

OTTER_HOST_CONF=$stub/pref.conf "$cli" prefer otter-2 >/dev/null 2>&1
out=$(OTTER_CLIENT_STATUS=$stub/status-many.json OTTER_HOST_CONF=$stub/pref.conf "$cli" ssh --transport openssh -- uptime 2>&1)
expect_in "ssh: the preference picks among several" "otter-2.tailnet-abc.ts.net uptime" "$out"

out=$("$cli" ssh --to otter --transport openssh -- uptime 2>&1)
expect_in "ssh --to: dials the named server" "otter.tailnet-abc.ts.net uptime" "$out"
out=$("$cli" ssh --to 100.64.0.1 2>&1)
rc=$?
expect_eq "ssh --to: an address is refused" 1 "$rc"
expect_in "ssh --to: says a name is required" "never an address" "$out"
out=$("$cli" ssh --to nas 2>&1)
rc=$?
expect_eq "ssh --to: a host without the server tag exits 2" 2 "$rc"
expect_in "ssh --to: the diagnosis lists the tag" "tag:raft-server" "$out"

# --- doctor: bounded, non-interactive, honest about sessions ---------------
out=$("$cli" doctor 2>&1)
expect_in "doctor: the role from host.conf" "client" "$out"
expect_in "doctor: the discovery tag" "tag:raft-server" "$out"
expect_in "doctor: an sshHostKeys peer is probed over Tailscale SSH" "reachable, tailscale ssh" "$out"
expect_in "doctor: states the discovery contract" "tag plus optional name; never an address" "$out"
expect_in "doctor: no preference is none" "none" "$out"
expect_in "doctor: says sessions are not this machine's" "Capy sessions run in Capy's cloud" "$out"

out=$(OTTER_HOST_CONF=$stub/pref-bad.conf "$cli" doctor 2>&1)
rc=$?
expect_eq "doctor: an address in host.conf is a failed contract" 1 "$rc"
expect_in "doctor: names the contract violation" "violates the discovery contract" "$out"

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


# --- join: consume a server-minted key, assert the tag, prove the path -----
# The join asks tailscaled directly, so these tests stop using the saved
# document above and let the stub answer `tailscale status --json`.
unset OTTER_CLIENT_STATUS

cat >"$stub/join-status.json" <<'EOF'
{
  "BackendState": "Running",
  "Self": {
    "DNSName": "otter-client.tailnet-abc.ts.net.",
    "TailscaleIPs": ["100.102.1.61"],
    "Tags": ["tag:raft-client"],
    "Online": true
  },
  "Peer": {
    "nodekey:server": {
      "DNSName": "otter.tailnet-abc.ts.net.",
      "HostName": "otter",
      "Online": true,
      "Tags": ["tag:raft-server"],
      "TailscaleIPs": ["100.76.229.51"]
    }
  }
}
EOF
printf 'otter.tailnet-abc.ts.net 100.76.229.51\n' >"$stub/getent.map"
sed 's/OTTER_TAILSCALE_JOINED="yes"/OTTER_TAILSCALE_JOINED="no"/' \
    "$here/host.conf" >"$stub/host.conf"

join_log=$stub/ts-join.log
join_key=tskey-auth-TESTJOINKEY
: >"$join_log"
out=$(OTTER_HOST_CONF=$stub/host.conf STUB_TAILSCALE_LOG=$join_log \
    STUB_JOIN_STATUS=$stub/join-status.json STUB_GETENT_MAP=$stub/getent.map \
    STUB_SSH_RC=0 "$cli" join "$join_key" 2>&1)
rc=$?
expect_eq "join: exit 0" 0 "$rc"
expect_in "join: names the node and the tag it really carries" \
    "joined otter-client.tailnet-abc.ts.net (100.102.1.61)  tags: tag:raft-client" "$out"
expect_in "join: resolves the server by MagicDNS" \
    "server: otter.tailnet-abc.ts.net -> 100.76.229.51" "$out"
expect_in "join: proves the path as root over the tailnet" \
    "path: ssh root@otter.tailnet-abc.ts.net (tailnet 100.76.229.51) answered a no-op" "$out"
expect_missing "join: never echoes the key" "$join_key" "$out"
expect_missing "join: the key never reaches tailscale's argv" "$join_key" "$(cat "$join_log")"
expect_in "join: hands tailscaled a file, not the key" "--auth-key=file:" "$(cat "$join_log")"
expect_in "join: clears stale settings" "--reset" "$(cat "$join_log")"
expect_in "join: records the join in host.conf for doctor" \
    'OTTER_TAILSCALE_JOINED="yes"' "$(cat "$stub/host.conf")"
expect_missing "join: writes the key nowhere" "$join_key" \
    "$(find "$stub" -type f -maxdepth 1 -name 'auth-key' -exec cat {} + 2>/dev/null)"

out=$(OTTER_HOST_CONF=$stub/host.conf STUB_TAILSCALE_LOG=$join_log \
    STUB_JOIN_STATUS=$stub/join-status.json STUB_GETENT_MAP=$stub/getent.map \
    STUB_SSH_RC=0 "$cli" join "$join_key" --name my-client 2>&1)
expect_in "join: --name becomes tailscale's hostname" "--hostname=my-client" "$(cat "$join_log")"

# --- join: every failure names its real cause ------------------------------
out=$(STUB_UP_RC=1 STUB_UP_MESSAGE="backend error: invalid key: API key kABC123DEF not valid" \
    "$cli" join "$join_key" 2>&1)
rc=$?
expect_eq "join: a spent key exits non-zero" 1 "$rc"
expect_in "join: says a single-use key is consumed" "consumed by the first join" "$out"
expect_missing "join: masks the key identifier Tailscale prints" "kABC123DEF" "$out"

out=$(STUB_UP_RC=1 STUB_UP_MESSAGE="backend error: invalid key: API key kABC123DEF expired" \
    "$cli" join "$join_key" 2>&1)
expect_in "join: an expired key says expired" "expired" "$out"
expect_missing "join: an expired key's identifier is masked" "kABC123DEF" "$out"

cat >"$stub/join-wrong-tag.json" <<'EOF'
{
  "BackendState": "Running",
  "Self": {
    "DNSName": "otter-client.tailnet-abc.ts.net.",
    "TailscaleIPs": ["100.102.1.61"],
    "Tags": ["tag:raft-server"],
    "Online": true
  },
  "Peer": {"nodekey:server": {"DNSName": "otter.tailnet-abc.ts.net.", "HostName": "otter",
    "Online": true, "Tags": ["tag:raft-server"], "TailscaleIPs": ["100.76.229.51"]}}
}
EOF
out=$(OTTER_HOST_CONF=$stub/host.conf STUB_JOIN_STATUS=$stub/join-wrong-tag.json \
    STUB_GETENT_MAP=$stub/getent.map "$cli" join "$join_key" 2>&1)
rc=$?
expect_eq "join: a node with the wrong tag fails" 1 "$rc"
expect_in "join: reports the tags it actually got" "carries [tag:raft-server], not tag:raft-client" "$out"
expect_in "join: points at the server mint" "otter-raft add-client" "$out"

cat >"$stub/join-needs-login.json" <<'EOF'
{"BackendState": "NeedsLogin", "Self": {"DNSName": "", "TailscaleIPs": [], "Tags": []}, "Peer": {}}
EOF
out=$(OTTER_HOST_CONF=$stub/host.conf STUB_JOIN_STATUS=$stub/join-needs-login.json \
    "$cli" join "$join_key" 2>&1)
rc=$?
expect_eq "join: a backend that is not Running fails" 1 "$rc"
expect_in "join: reports the backend state" "backend state 'NeedsLogin'" "$out"

cat >"$stub/join-no-server.json" <<'EOF'
{
  "BackendState": "Running",
  "Self": {"DNSName": "otter-client.tailnet-abc.ts.net.", "TailscaleIPs": ["100.102.1.61"],
           "Tags": ["tag:raft-client"], "Online": true},
  "Peer": {"nodekey:laptop": {"DNSName": "laptop.tailnet-abc.ts.net.", "HostName": "laptop",
    "Online": true, "Tags": ["tag:raft-client"], "TailscaleIPs": ["100.64.0.5"]}}
}
EOF
out=$(OTTER_HOST_CONF=$stub/host.conf STUB_JOIN_STATUS=$stub/join-no-server.json \
    "$cli" join "$join_key" 2>&1)
rc=$?
expect_eq "join: a tailnet with no server fails" 1 "$rc"
expect_in "join: names the missing tag" "no machine carries tag:raft-server" "$out"

cat >"$stub/join-offline.json" <<'EOF'
{
  "BackendState": "Running",
  "Self": {"DNSName": "otter-client.tailnet-abc.ts.net.", "TailscaleIPs": ["100.102.1.61"],
           "Tags": ["tag:raft-client"], "Online": true},
  "Peer": {"nodekey:server": {"DNSName": "otter.tailnet-abc.ts.net.", "HostName": "otter",
    "Online": false, "Tags": ["tag:raft-server"], "TailscaleIPs": ["100.76.229.51"]}}
}
EOF
out=$(OTTER_HOST_CONF=$stub/host.conf STUB_JOIN_STATUS=$stub/join-offline.json \
    "$cli" join "$join_key" 2>&1)
rc=$?
expect_eq "join: an offline server fails" 1 "$rc"
expect_in "join: says the server is offline" "is offline" "$out"

: >"$stub/getent.empty"
out=$(OTTER_HOST_CONF=$stub/host.conf STUB_JOIN_STATUS=$stub/join-status.json \
    STUB_GETENT_MAP=$stub/getent.empty "$cli" join "$join_key" 2>&1)
rc=$?
expect_eq "join: a MagicDNS failure fails" 1 "$rc"
expect_in "join: names MagicDNS and the resolver" "MagicDNS does not resolve" "$out"

out=$(OTTER_HOST_CONF=$stub/host.conf STUB_JOIN_STATUS=$stub/join-status.json \
    STUB_GETENT_MAP=$stub/getent.map STUB_SSH_RC=255 \
    STUB_SSH_MESSAGE='tailscale: tailnet policy does not permit you to SSH as user "root"' \
    STUB_TAILSCALE_RC=255 \
    STUB_TAILSCALE_MESSAGE='tailscale: tailnet policy does not permit you to SSH as user "root"' \
    "$cli" join "$join_key" 2>&1)
rc=$?
expect_eq "join: a policy refusal fails the path proof" 1 "$rc"
expect_in "join: names the ACL" "tailnet's policy does not permit root@otter.tailnet-abc.ts.net" "$out"
expect_in "join: says the client is still on the tailnet" "is on the tailnet" "$out"

: >"$join_log"
out=$(STUB_TAILSCALE_LOG=$join_log "$cli" join nonsense 2>&1)
rc=$?
expect_eq "join: a value that is not a key is refused" 1 "$rc"
expect_in "join: names the key shape" "tskey-auth-" "$out"
expect_eq "join: a refused key changes nothing" 0 "$(wc -c <"$join_log")"

out=$("$cli" join 2>&1)
rc=$?
expect_eq "join: no key is a usage error" 1 "$rc"
expect_in "join: says where the key comes from" "otter-raft add-client" "$out"

printf '\n%s: %d passed, %d failed\n' "$(basename "$0")" "$pass" "$fail"
((fail == 0))
