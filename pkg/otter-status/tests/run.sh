#!/usr/bin/env bash
# pkg/otter-status's tests: the resolver and the status command against a
# stubbed machine. A saved `tailscale status --json` document, a host.conf, a
# kit state directory, and stub binaries for tailscale/ssh/systemctl/podman/
# journalctl/pacman/df. No tailnet, no root, no network, and nothing on this
# machine is touched - `makepkg` runs this through check() on every build.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
status=$here/../files/otter-status
resolve=$here/../files/otter-resolve
export OTTER_RESOLVE_LIB=$here/../files/resolve.sh

stub=$here/.stubs
state=$here/.state
pass=0
fail=0

cleanup() {
    rm -rf -- "$stub" "$state"
}
trap cleanup EXIT
cleanup
mkdir -p "$stub" "$state/dock"

# --- the stubs -------------------------------------------------------------
cat >"$stub/tailscale" <<'EOF'
#!/usr/bin/env bash
if [[ -n ${STUB_TAILSCALE_MESSAGE:-} ]]; then
    printf '%s\n' "$STUB_TAILSCALE_MESSAGE" >&2
    exit "${STUB_TAILSCALE_RC:-1}"
fi
if [[ ${1:-} == ssh ]]; then
    # The probe's one round trip: what a healthy server reports back.
    if [[ -n ${STUB_IDENTITY:-} ]]; then
        printf 'OTTER_USER=%s\n' "${STUB_IDENTITY_USER:-root}"
        printf 'OTTER_SSH_CLIENT=%s\n' "$STUB_IDENTITY"
        printf 'OTTER_SSH_CONNECTION=%s\n' "$STUB_IDENTITY"
    fi
    exit 0
fi
printf 'tailscale %s\n' "$*"
EOF
cat >"$stub/ssh" <<'EOF'
#!/usr/bin/env bash
for arg in "$@"; do
    if [[ $arg == *"OTTER_USER="* ]]; then
        if [[ -n ${STUB_SSH_MESSAGE:-} ]]; then
            printf '%s\n' "$STUB_SSH_MESSAGE" >&2
        fi
        if [[ -n ${STUB_IDENTITY:-} ]]; then
            printf 'OTTER_USER=%s\n' "${STUB_IDENTITY_USER:-root}"
            printf 'OTTER_SSH_CLIENT=%s\n' "$STUB_IDENTITY"
        fi
        exit "${STUB_SSH_RC:-0}"
    fi
done
printf 'ssh %s\n' "$*"
exit "${STUB_SSH_RC:-0}"
EOF
cat >"$stub/systemctl" <<'EOF'
#!/usr/bin/env bash
case ${1:-} in
    cat) [[ ${STUB_NO_UNIT:-0} == 1 ]] && exit 1; exit 0 ;;
    is-active)
        [[ ${STUB_ACTIVE:-active} == active ]] && { echo active; exit 0; }
        echo "${STUB_ACTIVE:-inactive}"
        exit 3
        ;;
    show)
        case ${4:-} in
            ActiveEnterTimestamp) printf '%s\n' "${STUB_SINCE:-Mon 2026-12-07 09:48:38 UTC}" ;;
            NRestarts) printf '%s\n' "${STUB_RESTARTS:-0}" ;;
            *) printf '\n' ;;
        esac
        ;;
    *) exit 0 ;;
esac
EOF
cat >"$stub/podman" <<'EOF'
#!/usr/bin/env bash
case "$*" in
    ps*)
        [[ -n ${STUB_KIT_STATUS:-} ]] && printf '%s\n' "$STUB_KIT_STATUS"
        exit 0
        ;;
    *"image inspect"*)
        [[ -z ${STUB_IMAGE_ID:-} ]] && exit 125
        printf '%s %s\n' "${STUB_IMAGE_CREATED:-1765000000}" "$STUB_IMAGE_ID"
        exit 0
        ;;
    *dock-version*)
        printf '%s\n' "${STUB_DOCK_VERSION:-0.11.0}"
        exit 0
        ;;
    *) exit 0 ;;
esac
EOF
cat >"$stub/journalctl" <<'EOF'
#!/usr/bin/env bash
[[ ${STUB_JOURNAL_RC:-0} == 0 ]] || exit "$STUB_JOURNAL_RC"
[[ -n ${STUB_JOURNAL:-} ]] && printf '%s\n' "$STUB_JOURNAL"
exit 0
EOF
cat >"$stub/pacman" <<'EOF'
#!/usr/bin/env bash
case ${1:-} in
    -Q)
        if [[ -n ${2:-} && ${2:-} != -* ]]; then
            case $2 in
                otter-holt) echo "otter-holt ${STUB_HOLT_VERSION:-0.1.0-5}" ;;
                otter-client) echo "otter-client ${STUB_CLIENT_VERSION:-0.1.0-3}" ;;
                otter-status) echo "otter-status ${STUB_STATUS_VERSION:-0.1.0-1}" ;;
                *) echo "error: package '$2' was not found" >&2; exit 1 ;;
            esac
            exit 0
        fi
        echo "otter-client ${STUB_CLIENT_VERSION:-0.1.0-3}"
        echo "otter-holt ${STUB_HOLT_VERSION:-0.1.0-5}"
        echo "otter-status ${STUB_STATUS_VERSION:-0.1.0-1}"
        echo "bash 5.2.037-1"
        exit 0
        ;;
    -Si)
        case ${2:-} in
            otter-holt) [[ -n ${STUB_REPO_HOLT:-} ]] && echo "Version         : $STUB_REPO_HOLT" ;;
            otter-client) [[ -n ${STUB_REPO_CLIENT:-} ]] && echo "Version         : $STUB_REPO_CLIENT" ;;
            otter-status) [[ -n ${STUB_REPO_STATUS:-} ]] && echo "Version         : $STUB_REPO_STATUS" ;;
        esac
        exit 0
        ;;
    *) exit 0 ;;
esac
EOF
cat >"$stub/otter-update" <<'EOF'
#!/usr/bin/env bash
# A real one exits 2 when it cannot tell; no test gets the seam by accident.
[[ -n ${STUB_UPDATE_JSON:-} && ${1:-} == check ]] || exit 2
printf '%s\n' "$STUB_UPDATE_JSON"
exit "${STUB_UPDATE_RC:-0}"
EOF
cat >"$stub/df" <<'EOF'
#!/usr/bin/env bash
# -P -B1 <path>: a fixed 40%-used 20 GiB root, or STUB_DF_PCT.
pct=${STUB_DF_PCT:-40}
total=21474836480
used=$((total * pct / 100))
avail=$((total - used))
printf 'Filesystem 1B-blocks Used Available Capacity Mounted on\n'
printf '/dev/vda2 %s %s %s %s%% /\n' "$total" "$used" "$avail" "$pct"
EOF
chmod 0755 "$stub"/*

export PATH=$stub:$PATH
export OTTER_HOLT_CONF=/nonexistent
OTTER_AGENT_USER=$(id -un)
export OTTER_AGENT_USER
export OTTER_HOLT_STATE=$state
export OTTER_STATUS_PARK_FILE=$state/park
export OTTER_HOLT_IMAGE=otter-holt:local
export OTTER_SYNC_DB=$state/otter.db
: >"$state/otter.db"

# A server fixture: everything healthy unless a test says otherwise.
server_ok() {
    export OTTER_HOST_CONF=$here/host-server.conf
    export OTTER_CLIENT_STATUS=$here/status-server.json
    export STUB_ACTIVE=active
    export STUB_SINCE='Mon 2026-12-07 09:48:38 UTC'
    export STUB_RESTARTS=0
    export STUB_KIT_STATUS='Up 12 minutes'
    export STUB_IMAGE_ID=sha256:27d82a1ed8c2deadbeef
    export STUB_IMAGE_CREATED=1796637300
    export STUB_DOCK_VERSION=0.11.0
    export STUB_JOURNAL=''
    export STUB_DF_PCT=40
    export STUB_REPO_HOLT=''
    export STUB_REPO_CLIENT=''
    export STUB_REPO_STATUS=''
    export STUB_UPDATE_JSON='' STUB_UPDATE_RC=''
    rm -f "$state/park"
    printf '{"deviceId":"device_01M96HZX2WGMC4Q7FC4XFTD160"}\n' >"$state/dock/credential.json"
    chmod 0644 "$state/dock/credential.json"
}

client_ok() {
    export OTTER_HOST_CONF=$here/host-client.conf
    export OTTER_CLIENT_STATUS=$here/status-client.json
    export STUB_IDENTITY='100.110.81.59 58312 22'
    export STUB_IDENTITY_USER=root
    export STUB_TAILSCALE_MESSAGE=''
    export STUB_SSH_MESSAGE=''
    export STUB_SSH_RC=0
    export STUB_REPO_CLIENT=0.1.0-3
}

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

# --- a healthy server: exit 0, every field present ------------------------
server_ok
out=$("$status" 2>&1)
rc=$?
expect_eq "server: the whole report exits 0" 0 "$rc"
expect_in "server: role names the machine and otter-holt" "server (raft-server)" "$out"
expect_in "server: the tailnet name and address" "raft-server.tailnet-abc.ts.net (100.126.3.61)" "$out"
expect_in "server: the record and the tailnet agree on the tag" "tag:raft-server (the record and the tailnet agree)" "$out"
expect_in "server: the kit is active with a running container" "kit: Up 12 minutes" "$out"
expect_in "server: the image, Dock version and build date" "Dock 0.11.0, built 2026-12-07 09:55 UTC" "$out"
expect_in "server: the paired device id" "device_01M96HZX2WGMC4Q7FC4XFTD160" "$out"
expect_in "server: the disk line" "40% of 20.0GiB used on /" "$out"
expect_missing "server: no hints when healthy" "hint" "$out"

json=$("$status" --json 2>&1)
expect_eq "server --json: exit inside the document" 0 "$(printf '%s' "$json" | jq -r '.exit')"
expect_eq "server --json: role" server "$(printf '%s' "$json" | jq -r '.role')"
expect_eq "server --json: nine checks" 9 "$(printf '%s' "$json" | jq '.checks | length')"
expect_eq "server --json: every check carries a status" true \
    "$(printf '%s' "$json" | jq 'all(.checks[]; (.status == "ok" or .status == "warn" or .status == "bad" or .status == "unknown"))')"
expect_eq "server --json: the names are the documented ones" \
    "role,tailnet,tag,kit,image,device,journal,disk,update" \
    "$(printf '%s' "$json" | jq -r '[.checks[].name] | join(",")')"

# --- a parked kit is broken, and says the one command that fixes it -------
server_ok
export STUB_ACTIVE=inactive
printf 'pairing-needed\n' >"$state/park"
out=$("$status" 2>&1)
rc=$?
expect_eq "server: a parked kit exits 2" 2 "$rc"
expect_in "server: names the park marker" "parked at 'pairing-needed'" "$out"
expect_in "server: names the fix" "sudo otter-holt pair" "$out"
out=$("$status" --check kit 2>&1)
expect_eq "server --check kit: called the check's own code" 2 $?

# --- a stopped kit is broken, and --check refuses to be a happy exit ------
server_ok
export STUB_ACTIVE=inactive
out=$("$status" --check kit 2>&1)
expect_eq "server --check kit (inactive): exit 2" 2 $?
expect_in "server --check kit (inactive): says nothing is running" "the kit is not running" "$out"

# --- a failed unit names the journal --------------------------------------
server_ok
export STUB_ACTIVE=failed
out=$("$status" --check kit 2>&1)
expect_eq "server --check kit (failed): exit 2" 2 $?
expect_in "server --check kit (failed): names journalctl" "journalctl -u holt" "$out"

# --- an update available is degraded, not broken --------------------------
server_ok
export STUB_REPO_STATUS=0.1.0-2
out=$("$status" --check update 2>&1)
expect_eq "server --check update: one check, exit 1" 1 $?
expect_in "server: names the versions" "otter-status 0.1.0-1 -> 0.1.0-2" "$out"
out=$("$status" 2>&1)
expect_eq "server: the whole report degrades to 1" 1 $?
json=$("$status" --json 2>&1)
expect_eq "server --json: exit 1 and healthy false" "1 false" \
    "$(printf '%s' "$json" | jq -r '"\(.exit) \(.healthy)"')"

# --- otter-update's own document is the answer when it can give one ------
server_ok
export STUB_UPDATE_JSON='{"schema":1,"finished":true,"up_to_date":false,
  "image_rebuild_required":true,
  "available":{"packages":[{"name":"otter-status","current":"0.1.0-1","available":"0.1.0-2","repo":"otter"}]}}'
export STUB_UPDATE_RC=10
out=$("$status" --check update 2>&1)
expect_eq "server --check update: otter-update reports, exit 1" 1 $?
expect_in "server: names the package and both versions" "otter-status 0.1.0-1 -> 0.1.0-2" "$out"
expect_in "server: points at otter-update apply" "sudo otter-update apply" "$out"
expect_in "server: says the image is rebuilt too" "rebuilds the kit image" "$out"

server_ok
export STUB_UPDATE_JSON='{"schema":1,"finished":true,"up_to_date":true,"available":{"packages":[]}}'
export STUB_UPDATE_RC=0
out=$("$status" --check update 2>&1)
expect_eq "server --check update: current per otter-update, exit 0" 0 $?
expect_in "server: names the seam it trusted" "none (otter-update)" "$out"

server_ok
export STUB_UPDATE_JSON='{"schema":1,"finished":true,"up_to_date":false,"image_rebuild_required":true,"available":{"packages":[]}}'
export STUB_UPDATE_RC=10
out=$("$status" --check update 2>&1)
expect_eq "server --check update: an image-only difference degrades" 1 $?
expect_in "server: says the image is stale" "kit image is out of date" "$out"

server_ok
export STUB_UPDATE_JSON='{"schema":1,"finished":false,"up_to_date":false,"available":{"packages":[]}}'
export STUB_UPDATE_RC=10
export STUB_REPO_STATUS=0.1.0-2
out=$("$status" --check update 2>&1)
expect_eq "server --check update: finished false is not trusted" 1 $?
expect_in "server: falls back to the sync databases" "newer version in the sync databases" "$out"

# --- no sync database cannot answer, and unknown is never healthy -------
server_ok
out=$(OTTER_SYNC_DB=/nonexistent "$status" --check update 2>&1)
expect_eq "server --check update: no sync database degrades" 1 $?
expect_in "server: says what to do about it" "pacman -Sy" "$out"

# --- a machine without otter-update cannot check, and says so -----------
server_ok
mv "$stub/otter-update" "$state/otter-update.hidden"
out=$("$status" --check update 2>&1)
rc=$?
mv "$state/otter-update.hidden" "$stub/otter-update"
expect_eq "server --check update: a missing otter-update is unknown, not healthy" 1 "$rc"
expect_in "server --check update: names the missing package" "otter-update is not installed" "$out"
expect_in "server --check update: names the fix" "pacman -S otter-update" "$out"

# --- a node whose tags disagree with the record is degraded ---------------
server_ok
out=$(OTTER_CLIENT_STATUS=$here/status-client.json "$status" --check tag 2>&1)
expect_eq "server --check tag: a mismatched tag is degraded" 1 $?
expect_in "server --check tag: names both" "the tailnet says tag:raft-client" "$out"

# --- an unprivileged server run says what it could not read --------------
server_ok
out=$(OTTER_AGENT_USER=otter-agent "$status" 2>&1)
expect_eq "server: as a plain user, the checks that need root degrade" 1 $?
expect_in "server: says why" "sudo otter-status" "$out"

# --- journal errors since the unit started are degraded ------------------
server_ok
export STUB_JOURNAL='1796640000.000000 raft-server holt[1]: kit: connection reset'
out=$("$status" --check journal 2>&1)
expect_eq "server --check journal: the journal informs, it does not fail the machine" 0 $?
expect_in "server: shows the line" "connection reset" "$out"

# --- a full disk is broken ------------------------------------------------
server_ok
out=$(STUB_DF_PCT=98 "$status" --check disk 2>&1)
expect_eq "server --check disk: 98% is broken" 2 $?
expect_in "server --check disk: says what to free" "pacman -Sc" "$out"

# --- a healthy client: exit 0, names the server and the identity ---------
client_ok
out=$("$status" 2>&1)
rc=$?
expect_eq "client: the whole report exits 0" 0 "$rc"
expect_in "client: the server the tag resolves to" "raft-server.tailnet-abc.ts.net (online" "$out"
expect_in "client: the path ssh uses" "tailscale: root@raft-server.tailnet-abc.ts.net" "$out"
expect_in "client: the identity the server sees" "root from 100.110.81.59 (the server's SSH_CLIENT)" "$out"
expect_in "client: the client package is current" "otter-client 0.1.0-3 (current)" "$out"

json=$("$status" --json 2>&1)
expect_eq "client --json: seven checks" 7 "$(printf '%s' "$json" | jq '.checks | length')"
expect_eq "client --json: the server object is the resolver's answer" \
    "raft-server.tailnet-abc.ts.net root tailscale true" \
    "$(printf '%s' "$json" | jq -r '"\(.server.server) \(.server.account) \(.server.transport) \(.server.reachable)"')"
expect_eq "client --json: the identity is this node's own" true \
    "$(printf '%s' "$json" | jq -r '.server.identity.own_node')"

# --- a recorded preference chooses the server the status checks -----------
client_ok
jq '.Peer.nServer2 = {"ID":"nServer2","HostName":"raft-server-2",
    "DNSName":"raft-server-2.tailnet-abc.ts.net.","OS":"linux","Online":true,
    "TailscaleIPs":["100.126.3.62"],"Tags":["tag:raft-server"],
    "SSH_HostKeys":["ssh-ed25519 AAAA"],"LastSeen":"2026-12-07T09:40:00Z"}' \
    "$here/status-client.json" >"$state/status-many.json"
cp "$here/host-client.conf" "$state/pref.conf"
printf 'OTTER_RAFT_PREFERRED_SERVER="raft-server-2.tailnet-abc.ts.net"\n' >>"$state/pref.conf"
out=$(OTTER_HOST_CONF=$state/pref.conf OTTER_CLIENT_STATUS=$state/status-many.json \
    "$status" --json 2>&1)
expect_eq "client: a preference picks among several servers" \
    "raft-server-2.tailnet-abc.ts.net" \
    "$(printf '%s' "$out" | jq -r '.server.server')"

# --- a connection the server saw from another address is broken ----------
client_ok
out=$(STUB_IDENTITY='100.81.90.45 40000 22' "$status" --check identity 2>&1)
expect_eq "client --check identity: a foreign source address is broken" 2 $?
expect_in "client: names the address the server saw" "100.81.90.45" "$out"
expect_in "client: names this machine's address" "100.110.81.59" "$out"

# --- a password-only path is reachable, but its identity is unknown ------
client_ok
out=$(STUB_SSH_RC=255 STUB_SSH_MESSAGE='root@raft-server: Permission denied (publickey,password).' \
    STUB_TAILSCALE_RC=255 STUB_TAILSCALE_MESSAGE='tailscale ssh: tailnet policy does not permit you to SSH to this node' \
    "$status" --check path 2>&1)
expect_eq "client --check path: a password prompt is still a reachable path" 0 $?
expect_in "client: says the password is what is missing" "wants a password" "$out"
out=$(STUB_SSH_RC=255 STUB_SSH_MESSAGE='root@raft-server: Permission denied (publickey,password).' \
    STUB_TAILSCALE_RC=255 STUB_TAILSCALE_MESSAGE='tailscale ssh: tailnet policy does not permit you to SSH to this node' \
    "$status" --check identity 2>&1)
expect_eq "client --check identity: unknown identity degrades" 1 $?

# --- an unreachable server is broken -------------------------------------
client_ok
out=$(STUB_SSH_RC=255 STUB_SSH_MESSAGE='ssh: connect to host raft-server port 22: Connection timed out' \
    STUB_TAILSCALE_RC=255 STUB_TAILSCALE_MESSAGE='tailscale ssh: tailnet policy does not permit you to SSH to this node' \
    "$status" 2>&1)
rc=$?
expect_eq "client: an unreachable path exits 2" 2 "$rc"
expect_in "client: says it is unreachable" "unreachable" "$out"
expect_in "client: names the command a person would try" "otter-client ssh raft-server" "$out"

# --- a server that is offline in the tailnet is broken -------------------
client_ok
sed 's/"Online": true,\(.*\)"nServer1"/"Online": false,\1"nServer1"/' "$here/status-client.json" >"$state/offline.json"
python3 - "$here/status-client.json" "$state/offline.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
doc["Peer"]["nServer1"]["Online"] = False
json.dump(doc, open(sys.argv[2], "w"))
PY
out=$(OTTER_CLIENT_STATUS=$state/offline.json "$status" --check server 2>&1)
expect_eq "client --check server: an offline server is broken" 2 $?
expect_in "client: says offline, never dialled" "is offline in the tailnet" "$out"

# --- a tailnet with no server is broken ----------------------------------
client_ok
out=$(OTTER_CLIENT_STATUS=$here/status-server.json "$status" --check server 2>&1)
expect_eq "client --check server: no member carries the tag" 2 $?
expect_in "client: names the tag" "no member carries tag:raft-server" "$out"

# --- a client that is logged out is broken, with the join instructions ---
client_ok
python3 - "$here/status-client.json" "$state/loggedout.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
doc["BackendState"] = "NeedsLogin"
doc["Peer"] = {}
json.dump(doc, open(sys.argv[2], "w"))
PY
out=$(OTTER_CLIENT_STATUS=$state/loggedout.json "$status" --check tailnet 2>&1)
expect_eq "client --check tailnet: logged out is broken" 2 $?
expect_in "client: names the two commands that fix it" "otter-client join" "$out"
out=$(OTTER_CLIENT_STATUS=$state/loggedout.json "$status" --check server 2>&1)
expect_eq "client --check server: nothing is resolved while logged out" 1 $?
expect_in "client: says why it did not resolve" "not on a tailnet" "$out"

# --- a stale client package is degraded ----------------------------------
client_ok
out=$(STUB_REPO_CLIENT=0.1.0-4 "$status" --check package 2>&1)
expect_eq "client --check package: a newer package degrades" 1 $?
expect_in "client: names the versions" "otter-client 0.1.0-3 -> 0.1.0-4" "$out"

# --- --check is exact: unknown names are a usage failure -----------------
client_ok
out=$("$status" --check no-such-check 2>&1)
expect_eq "status --check <unknown>: exit 2" 2 $?
expect_in "status --check <unknown>: lists what exists" "path" "$out"

json=$("$status" --json --check path 2>&1)
expect_eq "status --json --check: one object, one check" "path ok" \
    "$(printf '%s' "$json" | jq -r '"\(.checks[0].name) \(.checks[0].status)"')"

# --- otter-resolve: the same answer, for a shell -------------------------
client_ok
out=$("$resolve" 2>&1)
expect_eq "otter-resolve: exit 0 on a reachable path" 0 $?
expect_in "otter-resolve: names the target" "root@raft-server.tailnet-abc.ts.net" "$out"
expect_in "otter-resolve: prints the identity" "root from 100.110.81.59" "$out"
expect_missing "otter-resolve: no warning when the identity is this node" "warning" "$out"

json=$("$resolve" --json 2>&1)
expect_eq "otter-resolve --json: parses and says found" "true 2" \
    "$(printf '%s' "$json" | jq -r '"\(.found) \(.matches)"')"

out=$(STUB_IDENTITY='100.81.90.45 40000 22' "$resolve" 2>&1)
expect_in "otter-resolve: warns when the source is not this node" "not this machine's tailnet address" "$out"

out=$("$resolve" --no-probe 2>&1)
expect_in "otter-resolve --no-probe: resolves without dialling" "not probed" "$out"
expect_in "otter-resolve --no-probe: still names the target" "root@raft-server.tailnet-abc.ts.net" "$out"

out=$("$resolve" --tag tag:no-such-thing 2>&1)
expect_eq "otter-resolve: a wrong tag exits 2" 2 $?

# --- a machine with no role at all ---------------------------------------
export OTTER_HOST_CONF=$here/.no-such-host-conf
export OTTER_CLIENT_STATUS=$here/status-client.json
out=$("$status" 2>&1)
expect_eq "unknown role: exit 2" 2 $?
expect_in "unknown role: says was not installed as part of a raft" "not installed as part of a raft" "$out"

printf '\n%s: %d passed, %d failed\n' "$(basename "$0")" "$pass" "$fail"
((fail == 0))
