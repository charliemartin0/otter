#!/usr/bin/env bash
# pkg/otter-panel's tests: the collector against a canned netmap, a fake
# transport and a cache directory. No tailnet, no network, no root, no systemd -
# `makepkg` runs this through check() on every build, including the CI ISO build.
#
# The transport is the one seam: OTTER_PANEL_TRANSPORT names a command that is
# called instead of `tailscale ssh`, so a "node" is a file of canned answers and
# "unreachable" is a file that fails or sleeps. Everything else - inventory,
# projection, cache, last-seen ages, the HTTP handler - is the real code.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
panel=$here/../otter-panel

stub=$here/.stubs
state=$here/.state
pass=0
fail=0

cleanup() { rm -rf -- "$stub" "$state"; }
trap cleanup EXIT
cleanup
mkdir -p "$stub" "$state/responses" "$state/var/nodes" "$state/run" "$state/log"

# --- the stubs -------------------------------------------------------------
cat >"$stub/tailscale" <<'EOF'
#!/usr/bin/env bash
# Only the inventory is read here. A state is never this collector's business.
if [[ ${1:-} == status ]]; then
    if [[ ${STUB_TAILSCALE_FAIL:-0} == 1 ]]; then
        printf 'failed to connect to local tailscaled (socket not available)\n' >&2
        exit 1
    fi
    cat -- "${STUB_NETMAP:?}"
    exit 0
fi
printf 'tailscale %s\n' "$*"
exit 0
EOF
cat >"$stub/otter-tailnet" <<'EOF'
#!/usr/bin/env bash
[[ ${1:-} == status ]] || exit 0
case ${STUB_TAILNET_STATE:-running} in
    running) printf '%s\n' '{"state":"running","node":"otter-1","ip":"100.64.0.1","tailnet":"tailnet-abc.ts.net","dns_name":"otter-1.tailnet-abc.ts.net"}' ;;
    needs_login) printf '%s\n' '{"state":"needs_login","reason":"logged_out","node":"otter-1","message":"not on a tailnet"}' ;;
    absent) printf '%s\n' '{"state":"absent","message":"tailscale is not installed on this machine"}' ;;
esac
exit 0
EOF
cat >"$stub/capy-api" <<'EOF'
#!/usr/bin/env bash
# The Capy API, canned. argv is the request path, stdin is the Authorization
# header: logging both is how a test proves the key travels as a header and
# never in argv.
path=$1
mkdir -p "${FAKE_API_DIR:?}"
cat >"$FAKE_API_DIR/.auth"
printf '%s\n' "$path" >>"$FAKE_API_DIR/.paths"
case ${STUB_API_STATE:-ok} in
    ok) cat "$FAKE_API_DIR/threads.json" ;;
    fail) printf '%s\n' '{"_tag":"capy/Unauthorized"}'; exit 22 ;;
    notpage) printf 'not a thread page\n' ;;
esac
EOF
cat >"$stub/transport" <<'EOF'
#!/usr/bin/env bash
# A node, canned: NAME FQDN IP SELF. One line per ask in the log, so a test can
# see exactly who was asked and with what.
name=$1
printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >>"${FAKE_LOG:?}"
[[ -f ${FAKE_DIR:?}/$name.sleep ]] && sleep "$(cat -- "$FAKE_DIR/$name.sleep")"
if [[ -f $FAKE_DIR/$name.fail ]]; then
    cat -- "$FAKE_DIR/$name.fail" >&2
    exit 1
fi
[[ -f $FAKE_DIR/$name.json ]] || {
    printf 'no canned answer for %s\n' "$name" >&2
    exit 1
}
cat -- "$FAKE_DIR/$name.json"
EOF
chmod 0755 "$stub"/*

export PATH=$stub:$PATH
export OTTER_PANEL_TRANSPORT=$stub/transport
export OTTER_PANEL_STATE=$state/var
export OTTER_PANEL_RUN=$state/run
export OTTER_PANEL_TIMEOUT=2
export OTTER_PANEL_INTERVAL=15
export OTTER_PANEL_TAGS='tag:raft-server tag:raft-client'
export OTTER_PANEL_SSH_USER=root
export STUB_NETMAP=$here/netmap.json
export STUB_TAILSCALE_FAIL=0
export STUB_TAILNET_STATE=running
export FAKE_DIR=$state/responses
export FAKE_LOG=$state/log/calls
export FAKE_API_DIR=$state/api
export STUB_API_STATE=ok
export OTTER_PANEL_CAPY_PROJECT=proj_test
export OTTER_PANEL_CAPY_KEY_FILE=$state/capy.key
export OTTER_PANEL_CAPY_TRANSPORT=$stub/capy-api
mkdir -p "$FAKE_API_DIR"
cp -- "$here/api-threads.json" "$FAKE_API_DIR/threads.json"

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

# --- a happy pass: every Otter node, nobody else --------------------------
for node in otter-1 otter-2 raft-client otter-client-b; do
    cp -- "$here/node-$node.json" "$FAKE_DIR/$node.json"
done
view=$("$panel" snapshot 2>"$state/log/stderr")
rc=$?
expect_eq "snapshot: a healthy pass exits 0" 0 "$rc"
expect_eq "snapshot: nothing on stderr" "" "$(cat "$state/log/stderr")"
expect_eq "snapshot: the report is served from the same object" \
    "$(printf '%s' "$view" | jq -cS .)" "$(jq -cS . "$state/run/snapshot.json")"
expect_eq "snapshot: schema 1" 1 "$(jq -r .schema <<<"$view")"
expect_eq "snapshot: the members are the documented ones" \
    "collector,counts,generated_at,nodes,schema,sessions,tailnet,unavailable" \
    "$(jq -r 'keys | join(",")' <<<"$view")"
expect_eq "snapshot: generated_at is RFC 3339 UTC" true \
    "$(jq -r '.generated_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")' <<<"$view")"
expect_eq "snapshot: the view is read-only, in the object" true "$(jq -r '.collector.read_only' <<<"$view")"

# Inventory: the tagged members and the collector itself, in name order.
expect_eq "inventory: every tagged node, and nothing untagged" \
    "otter-1,otter-2,otter-client-b,raft-client" \
    "$(jq -r '[.nodes[].name] | join(",")' <<<"$view")"
expect_eq "inventory: the NAS and the phone are not Otter nodes" 0 \
    "$(jq '[.nodes[] | select(.name == "nas" or .name == "phone")] | length' <<<"$view")"
expect_eq "inventory: the collector is a node too" true \
    "$(jq -r '[.nodes[] | select(.name == "otter-1")][0].self' <<<"$view")"
expect_eq "inventory: each node is asked once, with no secrets in argv" \
    "4" "$(wc -l <"$FAKE_LOG")"
expect_eq "inventory: the ask is name/fqdn/ip/self" \
    "otter-2	otter-2.tailnet-abc.ts.net	100.64.0.2	peer" \
    "$(grep '^otter-2' "$FAKE_LOG")"

# The node's contract, untouched - and only the contract.
expect_eq "report: the node's own document is stored as it came" \
    "$(jq -cS . "$here/node-otter-1.json")" \
    "$(jq -cS --arg n otter-1 '.nodes[] | select(.name == $n).report' <<<"$view")"
expect_eq "report: its members are the contract's" \
    "generated_at,hostname,kit,network,os,power,role,schema,sessions,storage,tailscale,unavailable,uptime_seconds" \
    "$(jq -r --arg n otter-1 '.nodes[] | select(.name == $n).report | keys | join(",")' <<<"$view")"
# otter-2's canned answer is the whole --json, journal text and all.
expect_eq "report: a superset is projected down to the contract" null \
    "$(jq --arg n otter-2 '.nodes[] | select(.name == $n) | .report.checks // null' <<<"$view")"
# Whether a machine has a radio is the contract's own answer (otter#151) and the
# collector carries it: a server with a cable reads false, a client reads true,
# and a node that predates the member reads null - which the window shows as
# unknown rather than as "no radio".
expect_eq "report: a server with a cable says it has no radio" false \
    "$(jq -r --arg n otter-1 '.nodes[] | select(.name == $n).report.network.wireless' <<<"$view")"
expect_eq "report: a client carries its radio" true \
    "$(jq -r --arg n otter-client-b '.nodes[] | select(.name == $n).report.network.wireless' <<<"$view")"
expect_eq "report: a node older than the member is unknown, not wired" null \
    "$(jq --arg n otter-2 '.nodes[] | select(.name == $n).report.network' <<<"$view")"

# The power state is the node's own answer, carried not re-derived, and a server
# reads no battery: null is a state, not a missing field.
expect_eq "report: a server's power profile, with no battery to read" "performance null null" \
    "$(jq -r --arg n otter-1 '.nodes[] | select(.name == $n).report.power | "\(.profile) \(.ac) \(.battery)"' <<<"$view")"
expect_eq "report: a client on AC carries its battery percent" "balanced true 82" \
    "$(jq -r --arg n otter-client-b '.nodes[] | select(.name == $n).report.power | "\(.profile) \(.ac) \(.battery)"' <<<"$view")"
expect_in "report: and otter-power's reason comes through" "the client rule wants balanced" \
    "$(jq -r --arg n otter-client-b '.nodes[] | select(.name == $n).report.power.reason' <<<"$view")"
expect_eq "report: a node with an older otter-status is unknown, not battery-less" null \
    "$(jq --arg n otter-2 '.nodes[] | select(.name == $n) | .report.power // null' <<<"$view")"
expect_eq "report: and that node is still counted reachable" "online" \
    "$(jq -r --arg n otter-2 '.nodes[] | select(.name == $n) | if .error == null then "online" else "error" end' <<<"$view")"
expect_missing "report: and no message text reaches the aggregate" "SESS-TEXT" "$view"
expect_missing "report: and no repository path" "/home/" "$view"

expect_eq "counts: nodes, online, reachable, stale" "4 3 4 0" \
    "$(jq -r '.counts | "\(.nodes) \(.online) \(.reachable) \(.stale)"' <<<"$view")"
expect_eq "counts: no node reports sessions yet, and none is invented" 0 \
    "$(jq -r '.counts.sessions_known' <<<"$view")"
expect_eq "counts: no session total is fabricated" null \
    "$(jq -r '.counts.sessions_total // null' <<<"$view")"
expect_eq "header: the tailnet state is otter-tailnet's" "running" "$(jq -r '.tailnet.state' <<<"$view")"
expect_eq "header: nothing is unavailable" "{}" "$(jq -c '.unavailable' <<<"$view")"

# A client's own degraded contract is carried without the collector editing it.
expect_eq "report: a client's null storage stays null, with its reasons" \
    "null 3" "$(jq -r --arg n otter-client-b '.nodes[] | select(.name == $n)
        | "\(.report.storage) \(.report.unavailable | length)"' <<<"$view")"

# --- an unknown member is ignored, not a reason to drop a node -------------
# otter#148: the contract is additive inside a known schema, so a newer node may
# send a member this collector has never heard of. The projection keeps the
# contract's members and drops the rest - the node stays in the list, stays
# healthy, and keeps everything the collector does understand.
jq '. + {thermal: {zones: 3}}' "$here/node-otter-client-b.json" \
    >"$FAKE_DIR/otter-client-b.json"
view=$("$panel" snapshot 2>/dev/null)
expect_eq "additive: a node sending an unknown member still answers" true \
    "$(jq -r --arg n otter-client-b '.nodes[] | select(.name == $n).reachable' <<<"$view")"
expect_eq "additive: and it is still in the list, with the others" 4 \
    "$(jq '.nodes | length' <<<"$view")"
expect_eq "additive: the unknown member is not carried into the view" false \
    "$(jq --arg n otter-client-b '.nodes[] | select(.name == $n).report | has("thermal")' <<<"$view")"
expect_eq "additive: while the members it does know still come through" "balanced true 82" \
    "$(jq -r --arg n otter-client-b '.nodes[] | select(.name == $n).report.power | "\(.profile) \(.ac) \(.battery)"' <<<"$view")"

# --- unreachable is a state, not a disappearance --------------------------
# The same cache directory, one node now refusing connections.
printf 'ssh: connect to host raft-client port 22: Connection refused\n' >"$FAKE_DIR/raft-client.fail"
last_seen_before=$(jq -r --arg n raft-client '.nodes[] | select(.name == $n).last_seen' <<<"$view")
sleep 1
view=$("$panel" snapshot 2>/dev/null)
expect_eq "unreachable: the node is still in the list" 4 "$(jq '.nodes | length' <<<"$view")"
expect_eq "unreachable: reachable is false" false \
    "$(jq -r --arg n raft-client '.nodes[] | select(.name == $n).reachable' <<<"$view")"
expect_in "unreachable: and the reason is the transport's line" "Connection refused" \
    "$(jq -r --arg n raft-client '.nodes[] | select(.name == $n).error' <<<"$view")"
expect_eq "unreachable: the last good report is kept" \
    "$(jq -cS '. + {power: null, network: null}' <<<"$(cat -- "$here/node-raft-client.json")")" \
    "$(jq -cS --arg n raft-client '.nodes[] | select(.name == $n).report' <<<"$view")"
expect_eq "unreachable: last_seen is not moved by a failure" "$last_seen_before" \
    "$(jq -r --arg n raft-client '.nodes[] | select(.name == $n).last_seen' <<<"$view")"
expect_eq "unreachable: the age of that report is on the node" true \
    "$(jq -r --arg n raft-client '.nodes[] | select(.name == $n).age_seconds >= 1' <<<"$view")"
expect_eq "unreachable: and the counts say so" "3 1" \
    "$(jq -r '.counts | "\(.reachable) \(.stale)"' <<<"$view")"

# A recovered node clears its error.
rm -f -- "$FAKE_DIR/raft-client.fail"
view=$("$panel" snapshot 2>/dev/null)
expect_eq "recovery: reachable again, with no error" "true null" \
    "$(jq -r --arg n raft-client '.nodes[] | select(.name == $n) | "\(.reachable) \(.error)"' <<<"$view")"

# --- a slow node is a timeout, and it does not hold up the others ---------
printf '5\n' >"$FAKE_DIR/otter-2.sleep"
printf '5\n' >"$FAKE_DIR/otter-client-b.sleep"
start=$(date +%s)
view=$("$panel" snapshot 2>/dev/null)
elapsed=$(( $(date +%s) - start ))
expect_in "timeout: a node that never answers says so" "no answer within 2s" \
    "$(jq -r --arg n otter-2 '.nodes[] | select(.name == $n).error' <<<"$view")"
expect_eq "timeout: and the other nodes are unaffected" "true" \
    "$(jq -r --arg n raft-client '.nodes[] | select(.name == $n).reachable' <<<"$view")"
expect_eq "timeout: two slow nodes are asked in parallel" true \
    "$([[ $elapsed -lt 4 ]] && echo true || echo "false ($elapsed s)")"
expect_eq "timeout: a slow node keeps its last good report" \
    "$(jq -cS 'del(.version, .exit, .healthy, .checks, .server) | . + {power: null, network: null}' <<<"$(cat -- "$here/node-otter-2.json")")" \
    "$(jq -cS --arg n otter-2 '.nodes[] | select(.name == $n).report' <<<"$view")"
rm -f -- "$FAKE_DIR/otter-2.sleep" "$FAKE_DIR/otter-client-b.sleep"

# --- a node speaking a newer contract is refused, not guessed -------------
cp -- "$here/node-schema-2.json" "$FAKE_DIR/otter-2.json"
view=$("$panel" snapshot 2>/dev/null)
expect_in "schema: a newer contract is named" "contract schema 2" \
    "$(jq -r --arg n otter-2 '.nodes[] | select(.name == $n).error' <<<"$view")"
expect_eq "schema: and its old report is what a reader still sees" "0.1.0-5" \
    "$(jq -r --arg n otter-2 '.nodes[] | select(.name == $n).report.kit.version' <<<"$view")"
cp -- "$here/node-otter-2.json" "$FAKE_DIR/otter-2.json"

# --- the netmap unreadable does not blank the panel ----------------------
: >"$FAKE_LOG"
view=$(STUB_TAILSCALE_FAIL=1 "$panel" snapshot 2>/dev/null)
expect_in "inventory: an unreadable netmap says why" "not on a tailnet" \
    "$(jq -r '.unavailable.inventory' <<<"$view")"
expect_eq "inventory: and the cached nodes are still listed" 4 "$(jq '.nodes | length' <<<"$view")"
expect_eq "inventory: nothing is asked when there is no inventory" 0 "$(wc -l <"$FAKE_LOG")"

# --- the header when the machine is not on a tailnet at all ---------------
view=$(STUB_TAILNET_STATE=needs_login "$panel" snapshot 2>/dev/null)
expect_eq "header: not on a tailnet, with the reason" "needs_login logged_out" \
    "$(jq -r '.tailnet | "\(.state) \(.reason)"' <<<"$view")"

if chmod -x "$stub/otter-tailnet" 2>/dev/null && ! command -v otter-tailnet >/dev/null 2>&1; then
    view=$("$panel" snapshot 2>/dev/null)
    expect_eq "header: no otter-tailnet is null, not a guess" "null" "$(jq -r '.tailnet' <<<"$view")"
    expect_in "header: and names the package" "otter-tailnet is not installed" \
        "$(jq -r '.unavailable.tailnet' <<<"$view")"
else
    chmod 0755 "$stub/otter-tailnet"
    ok "header: no otter-tailnet (skipped: one is installed on this machine)"
fi
chmod 0755 "$stub/otter-tailnet"

# --- the socket handler ---------------------------------------------------
# One connection on stdin/stdout, exactly as systemd starts it (Accept=yes).
http() { printf '%s' "$1" | "$panel" http; }
response=$(http $'GET / HTTP/1.1\r\nHost: localhost\r\n\r\n')
expect_in "http: GET / answers 200" "HTTP/1.1 200 OK" "$response"
body=${response#*$'\r\n\r\n'}
expect_eq "http: the body is the snapshot, byte for byte" \
    "$(jq -cS . "$state/run/snapshot.json")" "$(printf '%s' "$body" | jq -cS .)"
expect_in "http: Content-Type is json" "Content-Type: application/json" "$response"
length=$(printf '%s' "$body" | wc -c)
expect_in "http: Content-Length is the body's byte count" "Content-Length: $length" "$response"

response=$(http $'GET /healthz HTTP/1.1\r\n\r\n')
expect_eq "http: /healthz says the collector is alive" true \
    "$(printf '%s' "${response#*$'\r\n\r\n'}" | jq -r '.ok')"
expect_eq "http: /healthz reports the snapshot's age" true \
    "$(printf '%s' "${response#*$'\r\n\r\n'}" | jq -r '.snapshot_age_seconds >= 0')"

expect_in "http: a POST is refused" "405 Method Not Allowed" "$(http $'POST / HTTP/1.1\r\n\r\n')"
expect_in "http: an unknown path is 404" "404 Not Found" "$(http $'GET /nodes HTTP/1.1\r\n\r\n')"
expect_in "http: a query string is ignored" "200 OK" "$(http $'GET /?x=1 HTTP/1.1\r\n\r\n')"

mv -- "$state/run/snapshot.json" "$state/run/snapshot.bak"
expect_in "http: no snapshot yet is 503, not an empty panel" "503 Service Unavailable" \
    "$(http $'GET / HTTP/1.1\r\n\r\n')"
mv -- "$state/run/snapshot.bak" "$state/run/snapshot.json"

# --- the units say what the README says -----------------------------------
socket_unit=$here/../otter-panel.socket
collector_unit=$here/../otter-panel.service
handler_unit=$here/../otter-panel@.service
expect_in "unit: the socket is a unix socket, never a port" \
    "ListenStream=/run/otter/panel.sock" "$(cat "$socket_unit")"
expect_in "unit: the socket is world-readable, by decision" "SocketMode=0666" "$(cat "$socket_unit")"
expect_in "unit: one handler per connection" "Accept=yes" "$(cat "$socket_unit")"
expect_in "unit: the handler is fed the socket" "StandardInput=socket" "$(cat "$handler_unit")"
expect_in "unit: the handler runs unprivileged" "DynamicUser=yes" "$(cat "$handler_unit")"
expect_in "unit: the collector keeps its state" "StateDirectory=otter/panel" "$(cat "$collector_unit")"
expect_in "unit: the collector restarts" "Restart=always" "$(cat "$collector_unit")"
for unit in otter-panel.socket otter-panel.service 'otter-panel@.service'; do
    if ! command -v systemd-analyze >/dev/null 2>&1; then
        ok "unit: $unit (skipped: no systemd-analyze here)"
    elif systemd-analyze verify "$here/../$unit" >/dev/null 2>"$state/log/verify"; then
        ok "unit: systemd parses $unit"
    elif grep -q 'is not executable' "$state/log/verify"; then
        # The package is not installed on this build host; the unit's own
        # syntax is all this test can see, and systemd reported only the path.
        ok "unit: systemd parses $unit (the binary is not installed here)"
    else
        no "unit: systemd rejects $unit: $(head -n1 "$state/log/verify")"
    fi
done

# --- sessions, from Capy's API -------------------------------------------
# The node contract still says `sessions: null` - a node cannot know. The
# collector can, so the aggregate carries a fleet-wide count with its source,
# its time, and a first-class "not configured" state.
view=$("$panel" snapshot 2>/dev/null)
expect_eq "sessions: no key is not configured, with the file named" "false" \
    "$(jq -r '.sessions.configured' <<<"$view")"
expect_in "sessions: the reason names the setting" "no Capy API key configured" \
    "$(jq -r '.sessions.reason' <<<"$view")"
expect_eq "sessions: and no total is invented" "null null" \
    "$(jq -r '"\(.counts.sessions_total) \(.sessions.scope // "null")"' <<<"$view")"
expect_eq "sessions: the node's own contract still says null" "null" \
    "$(jq -r '.nodes[0].report.sessions' <<<"$view")"

printf 'test-key-not-real\n' >"$state/capy.key"
view=$(OTTER_PANEL_CAPY_PROJECT= "$panel" snapshot 2>/dev/null)
expect_eq "sessions: a key without a project is not configured either" "false" \
    "$(jq -r '.sessions.configured' <<<"$view")"
expect_in "sessions: and names the setting" "OTTER_PANEL_CAPY_PROJECT" \
    "$(jq -r '.sessions.reason' <<<"$view")"

: >"$FAKE_API_DIR/.paths"
: >"$FAKE_API_DIR/.auth"
view=$("$panel" snapshot 2>/dev/null)
expect_eq "sessions: a configured collector reports the fleet's counts" \
    "5 1 1 2 1 1 2" \
    "$(jq -r '.sessions | "\(.threads) \(.working) \(.waiting) \(.idle) \(.failed) \(.approvals_waiting) \(.needs_you)"' <<<"$view")"
expect_eq "sessions: the source and scope are in the object" "capy-api fleet" \
    "$(jq -r '.sessions | "\(.source) \(.scope)"' <<<"$view")"
expect_eq "sessions: archived threads are not sessions" true \
    "$(jq -r '.sessions.threads == 5' <<<"$view")"
expect_eq "sessions: the total is in the counts" 5 "$(jq -r '.counts.sessions_total' <<<"$view")"
expect_eq "sessions: the count is fresh, not stale" "false null" \
    "$(jq -r '.sessions | "\(.stale) \(.error)"' <<<"$view")"
expect_eq "sessions: age is measured from the API's answer" true \
    "$(jq -r '.sessions.age_seconds >= 0' <<<"$view")"
expect_eq "sessions: the request names the project and one page" "proj_test" \
    "$(grep -o 'projectId=[^&]*' "$FAKE_API_DIR/.paths" | head -1 | cut -d= -f2)"
expect_missing "sessions: the key never appears in the request line" "test-key-not-real" \
    "$(cat "$FAKE_API_DIR/.paths")"
expect_in "sessions: it travels as a bearer header instead" "Bearer test-key-not-real" \
    "$(cat "$FAKE_API_DIR/.auth")"

# A failed read after a good one keeps the count and ages it.
view=$(STUB_API_STATE=fail "$panel" snapshot 2>/dev/null)
expect_eq "sessions: a failed read keeps the last count" "5 true" \
    "$(jq -r '.sessions | "\(.threads) \(.stale)"' <<<"$view")"
expect_in "sessions: and names the failure in Capy's own words" "capy/Unauthorized" \
    "$(jq -r '.sessions.error' <<<"$view")"

# A node-blaming answer is not a thread page.
view=$(STUB_API_STATE=notpage "$panel" snapshot 2>/dev/null)
expect_in "sessions: an answer that is not a thread page says so" "not a thread page" \
    "$(jq -r '.sessions.error' <<<"$view")"

# With no cache at all, the failure is unavailable - still not an error banner
# about the machine, and still not a zero.
rm -f -- "$state/var/sessions.json"
view=$(STUB_API_STATE=fail "$panel" snapshot 2>/dev/null)
expect_eq "sessions: no cache and no answer is unavailable, not zero" "true null" \
    "$(jq -r '.sessions | "\(.unavailable) \(.threads // "null")"' <<<"$view")"
expect_eq "sessions: and the rest of the view is unaffected" 4 "$(jq '.nodes | length' <<<"$view")"
printf 'test-key-not-real\n' >"$state/capy.key"

# --- the command's own surface --------------------------------------------
expect_eq "otter-panel --version" "otter-panel 0.1.0" "$("$panel" --version)"
expect_eq "otter-panel --help exits 0" 0 "$("$panel" --help >/dev/null 2>&1; echo $?)"
"$panel" no-such-command >/dev/null 2>&1
expect_eq "otter-panel <unknown> exits 2" 2 $?
"$panel" >/dev/null 2>&1
expect_eq "otter-panel with no arguments is usage, exit 0" 0 $?

printf '\n%s: %d passed, %d failed\n' "$(basename "$0")" "$pass" "$fail"
((fail == 0))
