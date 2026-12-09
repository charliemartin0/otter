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
    [[ -n ${STUB_DIAL_MARK:-} ]] && : >"$STUB_DIAL_MARK"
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
        [[ -n ${STUB_DIAL_MARK:-} ]] && : >"$STUB_DIAL_MARK"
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
cat >"$stub/otter-tailnet" <<'EOF'
#!/usr/bin/env bash
# `status --json`, canned. The real verb prints a document *and* exits 1 for
# the error state; STUB_TAILNET_SILENT stands in for a verb that could not
# read anything at all.
[[ ${1:-} == status ]] || exit 0
[[ ${STUB_TAILNET_SILENT:-0} == 1 ]] && exit 1
case ${STUB_TAILNET_STATE:-running} in
    running) printf '%s\n' '{"state":"running","node":"raft-server","ip":"100.64.0.5","tailnet":"tailnet-abc.ts.net","dns_name":"raft-server.tailnet-abc.ts.net"}' ;;
    needs_login) printf '%s\n' '{"state":"needs_login","reason":"logged_out","node":"raft-client","message":"not on a tailnet"}' ;;
    absent) printf '%s\n' '{"state":"absent","message":"tailscale is not installed on this machine"}' ;;
    expired) printf '%s\n' '{"state":"expired","reason":"key_expired","message":"this node key has expired"}' ;;
    error) printf '%s\n' '{"state":"error","message":"tailscaled did not answer on the socket"}'; exit 1 ;;
    nonsense) printf '%s\n' '{"state":"vibrating","node":"raft-client"}' ;;
esac
exit 0
EOF
cat >"$stub/otter-power" <<'EOF'
#!/usr/bin/env bash
# `status --json`, canned. The real verb prints a document *and* exits 1 when
# the daemon and the console disagree, and 2 when a foreign daemon owns the
# profile: a non-zero exit is still an answer.
[[ ${1:-} == status ]] || exit 0
[[ ${STUB_POWER_SILENT:-0} == 1 ]] && exit 1
case ${STUB_POWER_STATE:-client} in
    client) printf '%s\n' '{"schema":1,"version":"0.1.0","role":"client","driver":"power-profiles-daemon","installed":true,"driver_version":"0.30","profile":"balanced","wanted":"balanced","dbus_profile":"balanced","available":["performance","balanced","power-saver"],"auto":true,"manual":null,"reason":"on AC: the client rule wants balanced","power_supply":{"ac":true,"mains":true,"adapter":"online","battery":"BAT0","percent":82,"status":"Charging"},"governor":"powersave","epp":"balance_power","exit":0,"healthy":true}'; exit 0 ;;
    server) printf '%s\n' '{"schema":1,"version":"0.1.0","role":"server","driver":"power-profiles-daemon","installed":true,"driver_version":"0.30","profile":"performance","wanted":"performance","dbus_profile":"performance","available":["performance","balanced"],"auto":true,"manual":null,"reason":"server: the rule wants performance on AC or battery","power_supply":null,"governor":"performance","epp":"performance","exit":0,"healthy":true}'; exit 0 ;;
    disagree) printf '%s\n' '{"schema":1,"version":"0.1.0","role":"client","driver":"power-profiles-daemon","profile":"balanced","wanted":"power-saver","dbus_profile":"power-saver","available":[],"auto":true,"manual":null,"reason":"on battery: the rule wants power-saver but the console reads balanced","power_supply":{"ac":false,"mains":false,"adapter":"offline","battery":"BAT0","percent":40,"status":"Discharging"},"governor":null,"epp":null,"exit":1,"healthy":false}'; exit 1 ;;
    nonsense) printf '%s\n' '{"schema":2,"role":"client"}'; exit 0 ;;
esac
exit 0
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
# The stubs are this machine's Otter commands for the run: the suite must not
# read /usr/bin, where a device that runs Otter really has otter-client,
# otter-holt and otter-update. The seam is the product's (resolve.sh), and it is
# also how a test says "this machine has no otter-update" without racing the
# host's copy.
export OTTER_BIN_DIR=$stub
export OTTER_HOLT_CONF=/nonexistent
OTTER_AGENT_USER=$(id -un)
export OTTER_AGENT_USER
export OTTER_HOLT_STATE=$state
export OTTER_STATUS_PARK_FILE=$state/park
export OTTER_HOLT_IMAGE=otter-holt:local
export OTTER_SYNC_DB=$state/otter.db
: >"$state/otter.db"
# The contract's inputs that would otherwise be the build host's own.
export OTTER_OS_RELEASE=$here/os-release
export OTTER_VERSION_FILE=$here/otter-version
export OTTER_UPTIME_FILE=$here/uptime
export STUB_TAILNET_STATE=running STUB_TAILNET_SILENT=0
export STUB_POWER_STATE=client STUB_POWER_SILENT=0
export STUB_DIAL_MARK=''

# A server fixture: everything healthy unless a test says otherwise.
server_ok() {
    export STUB_NO_UNIT=0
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
    export STUB_NO_UNIT=1
    export OTTER_HOST_CONF=$here/host-client.conf
    export OTTER_CLIENT_STATUS=$here/status-client.json
    export STUB_IDENTITY='100.64.0.2 58312 22'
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
expect_in "server: the tailnet name and address" "raft-server.tailnet-abc.ts.net (100.64.0.5)" "$out"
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
mkdir -p "$state/no-bin"
out=$(OTTER_BIN_DIR=$state/no-bin "$status" --check update 2>&1)
rc=$?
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
expect_in "client: the identity the server sees" "root from 100.64.0.2 (the server's SSH_CLIENT)" "$out"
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
    "TailscaleIPs":["100.64.0.6"],"Tags":["tag:raft-server"],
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
out=$(STUB_IDENTITY='100.64.0.3 40000 22' "$status" --check identity 2>&1)
expect_eq "client --check identity: a foreign source address is broken" 2 $?
expect_in "client: names the address the server saw" "100.64.0.3" "$out"
expect_in "client: names this machine's address" "100.64.0.2" "$out"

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
expect_in "otter-resolve: prints the identity" "root from 100.64.0.2" "$out"
expect_missing "otter-resolve: no warning when the identity is this node" "warning" "$out"

json=$("$resolve" --json 2>&1)
expect_eq "otter-resolve --json: parses and says found" "true 2" \
    "$(printf '%s' "$json" | jq -r '"\(.found) \(.matches)"')"

out=$(STUB_IDENTITY='100.64.0.3 40000 22' "$resolve" 2>&1)
expect_in "otter-resolve: warns when the source is not this node" "not this machine's tailnet address" "$out"

out=$("$resolve" --no-probe 2>&1)
expect_in "otter-resolve --no-probe: resolves without dialling" "not probed" "$out"
expect_in "otter-resolve --no-probe: still names the target" "root@raft-server.tailnet-abc.ts.net" "$out"

out=$("$resolve" --tag tag:no-such-thing 2>&1)
expect_eq "otter-resolve: a wrong tag exits 2" 2 $?

# --- the node contract (schema 1) -----------------------------------------
# The part of --json a collector may carry off this machine: counts and states,
# no journal lines and no hints. Held to schema/otter-status.schema.json on both
# roles, and proven to carry nothing the check report carries.
schema=$here/../schema/otter-status.schema.json
contract=$state/contract.json

validate() {
    jq -rn --slurpfile s "$schema" --slurpfile d "$1" -f "$here/schema-check.jq"
}
jqr() { jq -r "$1" "$contract"; }
contract_run() {
    "$status" --json --contract >"$contract" 2>"$state/contract.err"
    printf '%s' "$?"
}

server_ok
expect_eq "contract: a server's contract exits 0" 0 "$(contract_run)"
expect_eq "contract: a server's object validates against the schema" ok "$(validate "$contract")"
expect_eq "contract: the members are exactly the documented ones" \
    "generated_at,hostname,kit,network,os,power,role,schema,sessions,storage,tailscale,unavailable,uptime_seconds" \
    "$(jqr 'keys | join(",")')"
expect_eq "contract: role and hostname" "server raft-server" "$(jqr '"\(.role) \(.hostname)"')"
expect_eq "contract: the os and its build" "Otter 0.1.0 0.1.0-3" "$(jqr '"\(.os.pretty) \(.os.build)"')"
expect_eq "contract: the tailnet, node and address" "running raft-server 100.64.0.5 tailnet-abc.ts.net raft-server.tailnet-abc.ts.net" \
    "$(jqr '"\(.tailscale.state) \(.tailscale.node) \(.tailscale.ip) \(.tailscale.tailnet) \(.tailscale.dns_name)"')"
expect_eq "contract: the kit is present, named and versioned" "true otter-holt:local 0.1.0-5" \
    "$(jqr '"\(.kit.present) \(.kit.image) \(.kit.version)"')"
expect_eq "contract: the kit's service states" "active" "$(jqr '.kit.services.holt')"
expect_eq "contract: sessions are null, not zero" "null" "$(jqr '.sessions')"
expect_eq "contract: and the reason is named" "sessions" "$(jqr '.unavailable | keys | join(",")')"
expect_eq "contract: storage is counts, not paths" "40 12884901888" \
    "$(jqr '"\(.storage.root_used_pct) \(.storage.home_free_bytes)"')"

# #148: an additive member in schema 1, no version bump. A wired machine has to
# say so, because a panel cannot otherwise tell a link that is down from a
# machine with no radio at all. OTTER_STATUS_SYSFS is the seam - the answer
# comes from a fake /sys, never from the host running the test.
wired=$state/sysfs-wired
mkdir -p "$wired/class/net/ens3" "$wired/bus/pci/devices/0000:00:02.0" "$wired/bus/usb/devices"
printf '0x020000\n' >"$wired/bus/pci/devices/0000:00:02.0/class"
radio=$state/sysfs-radio
mkdir -p "$radio/class/net/ens3" "$radio/bus/pci/devices/0000:00:14.3" "$radio/bus/usb/devices"
printf '0x028000\n' >"$radio/bus/pci/devices/0000:00:14.3/class"

out=$(OTTER_STATUS_SYSFS=$wired "$status" --json --contract 2>/dev/null)
expect_eq "contract: a wired machine reports wireless false" "false" \
    "$(printf '%s' "$out" | jq -r '.network.wireless')"
out=$(OTTER_STATUS_SYSFS=$radio "$status" --json --contract 2>/dev/null)
expect_eq "contract: a machine with a radio reports wireless true" "true" \
    "$(printf '%s' "$out" | jq -r '.network.wireless')"
expect_eq "contract: network carries one boolean" "wireless" \
    "$(printf '%s' "$out" | jq -r '.network | keys | join(",")')"
printf '%s' "$out" >"$state/contract-radio.json"
expect_eq "contract: a document with network still validates" ok "$(validate "$state/contract-radio.json")"

# A node built before the member existed sends none, and a strictly-validating
# reader has to accept that document: the member is additive, not required.
jq 'del(.network)' "$state/contract-radio.json" >"$state/contract-old.json"
expect_eq "contract: a document without network still validates" ok "$(validate "$state/contract-old.json")"

expect_eq "contract: uptime in whole seconds" 123456 "$(jqr .uptime_seconds)"
expect_eq "contract: generated_at is RFC 3339 UTC" true \
    "$(jqr '.generated_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")')"
expect_eq "contract: no check report in the contract" "null null" \
    "$(jqr '"\(.checks // "null") \(.exit // "null")"')"

# The same machine, whole --json: a superset, and the schema accepts it too.
server_ok
"$status" --json >"$state/full.json" 2>/dev/null
expect_eq "contract: --json is the contract plus the checks, and valid" "ok" "$(validate "$state/full.json")"
expect_eq "contract: --json keeps the check report" 9 "$(jq '.checks | length' "$state/full.json")"

# What must never leave the node: the journal line (message text) and the path
# in it. The local report carries both; the contract carries neither.
server_ok
export STUB_JOURNAL='1796640000.000000 raft-server holt[1]: Error: SESS-TEXT in /home/charlie/Projects/private-repo'
"$status" --json >"$state/full.json" 2>/dev/null
contract_run >/dev/null
expect_in "contract: the local report carries the journal line" "SESS-TEXT" "$(cat "$state/full.json")"
expect_missing "contract: the contract carries no message text" "SESS-TEXT" "$(cat "$contract")"
expect_missing "contract: and no repository path" "/home/charlie/Projects/private-repo" "$(cat "$contract")"
unset STUB_JOURNAL

# A client: the same object, the kit honestly absent.
client_ok
expect_eq "contract: a client's contract exits 0" 0 "$(contract_run)"
expect_eq "contract: a client's object validates against the schema" ok "$(validate "$contract")"
expect_eq "contract: a client role and hostname" "client raft-client" "$(jqr '"\(.role) \(.hostname)"')"
expect_eq "contract: a client has no kit, and no service states" "false {}" "$(jqr '"\(.kit.present) \(.kit.services | tojson)"')"
expect_eq "contract: a client's tailnet is still reported" "running" "$(jqr '.tailscale.state')"

# --- the tailnet field is otter-tailnet's answer, verbatim ----------------
# Five states and nothing else (#120/#123). The verb owns the transition; the
# contract carries its document and never classifies the tailnet a second time.
server_ok
STUB_TAILNET_STATE=needs_login contract_run >/dev/null
expect_eq "contract tailnet: needs_login with the reason" "needs_login logged_out" \
    "$(jqr '"\(.tailscale.state) \(.tailscale.reason)"')"
expect_eq "contract tailnet: no address while logged out" "null" "$(jqr '.tailscale.ip')"

STUB_TAILNET_STATE=expired contract_run >/dev/null
expect_eq "contract tailnet: expired is its own state" "expired" "$(jqr '.tailscale.state')"

STUB_TAILNET_STATE=absent contract_run >/dev/null
expect_eq "contract tailnet: absent is a state, not an error" "absent" "$(jqr '.tailscale.state')"

# The real verb prints the error document and exits 1. That is still an answer.
export STUB_TAILNET_STATE=error
expect_eq "contract tailnet: error exits 0, it is a state" 0 "$(contract_run)"
expect_eq "contract tailnet: and the state is carried" "error" "$(jqr '.tailscale.state')"
expect_eq "contract tailnet: the error document still validates" ok "$(validate "$contract")"

STUB_TAILNET_SILENT=1 contract_run >/dev/null
expect_eq "contract tailnet: a verb that answers nothing is null, not guessed" "null" "$(jqr '.tailscale')"
expect_in "contract tailnet: and says why" "produced no document" "$(jqr '.unavailable.tailscale')"

STUB_TAILNET_STATE=nonsense contract_run >/dev/null
expect_eq "contract tailnet: a state outside the five is refused" "null" "$(jqr '.tailscale')"
expect_in "contract tailnet: and names it" "outside the five" "$(jqr '.unavailable.tailscale')"

# The local tailscale document says logged out; the verb says running. The
# contract follows the verb, because it is the one owner of the state.
client_ok
export OTTER_CLIENT_STATUS=$state/loggedout.json
STUB_TAILNET_STATE=running contract_run >/dev/null
expect_eq "contract tailnet: the verb wins over the local document" "running" "$(jqr '.tailscale.state')"
export OTTER_CLIENT_STATUS=$here/status-client.json

# A machine without the verb answers null with the reason: never a state this
# file derived from `tailscale status` itself.
if chmod -x "$stub/otter-tailnet" 2>/dev/null && ! command -v otter-tailnet >/dev/null 2>&1; then
    contract_run >/dev/null
    expect_eq "contract tailnet: no otter-tailnet is null" "null" "$(jqr '.tailscale')"
    expect_in "contract tailnet: and names the package" "otter-tailnet is not installed" "$(jqr '.unavailable.tailscale')"
else
    chmod 0755 "$stub/otter-tailnet"
    ok "contract tailnet: no otter-tailnet (skipped: one is installed on this machine)"
fi
chmod 0755 "$stub/otter-tailnet"

# --- the power field is otter-power's answer ------------------------------
# A server reads no battery at all: its `ac` and `battery` are null and its
# profile is still performance. That is the state the window has to render, so
# it is asserted here rather than hoped for.
server_ok
export STUB_POWER_STATE=server
contract_run >/dev/null
expect_eq "contract power: a server has a profile and no battery" "performance null null" \
    "$(jqr '"\(.power.profile) \(.power.ac) \(.power.battery)"')"
expect_eq "contract power: the driver and the reason come through" "power-profiles-daemon" \
    "$(jqr '.power.driver')"
expect_in "contract power: with otter-power's own reason" "server:" "$(jqr '.power.reason')"
expect_eq "contract power: and the server object still validates" ok "$(validate "$contract")"

export STUB_POWER_STATE=client
client_ok
contract_run >/dev/null
expect_eq "contract power: a client on AC, with a battery percent" "balanced true 82" \
    "$(jqr '"\(.power.profile) \(.power.ac) \(.power.battery)"')"
expect_eq "contract power: wanted is the rule's answer" "balanced" "$(jqr '.power.wanted')"

# The real verb exits 1 when the daemon and the console disagree. Still an answer.
export STUB_POWER_STATE=disagree
contract_run >/dev/null
expect_eq "contract power: a disagreement is carried, not dropped" "balanced power-saver" \
    "$(jqr '"\(.power.profile) \(.power.wanted)"')"
expect_in "contract power: the disagreement reason is the verb's" "the console reads balanced" \
    "$(jqr '.power.reason')"

export STUB_POWER_STATE=nonsense
contract_run >/dev/null
expect_eq "contract power: a schema this command does not know is null" "null" "$(jqr '.power')"
expect_in "contract power: and names it" "schema" "$(jqr '.unavailable.power')"

export STUB_POWER_SILENT=1
contract_run >/dev/null
expect_eq "contract power: a silent verb is null, not guessed" "null" "$(jqr '.power')"
expect_in "contract power: and says why" "produced no document" "$(jqr '.unavailable.power')"

client_ok
if chmod -x "$stub/otter-power" 2>/dev/null && ! command -v otter-power >/dev/null 2>&1; then
    contract_run >/dev/null
    expect_eq "contract power: no otter-power is null" "null" "$(jqr '.power')"
    expect_in "contract power: and names the package" "otter-power is not installed" "$(jqr '.unavailable.power')"
else
    chmod 0755 "$stub/otter-power"
    ok "contract power: no otter-power (skipped: one is installed on this machine)"
fi
chmod 0755 "$stub/otter-power"
export STUB_POWER_STATE=client STUB_POWER_SILENT=0

# --- the contract runs nothing -------------------------------------------
# A collector polls this every few seconds; contract mode must not read the
# journal or dial the server from inside a health poll.
client_ok
export STUB_DIAL_MARK=$state/dialled
rm -f "$STUB_DIAL_MARK"
contract_run >/dev/null
expect_missing "contract: --contract dials nothing" "dialled" "$(ls "$state" 2>/dev/null)"
"$status" --json >/dev/null 2>&1
expect_in "contract: while --json still dials the server path" "dialled" "$(ls "$state" 2>/dev/null)"
rm -f "$STUB_DIAL_MARK"
unset STUB_DIAL_MARK

out=$("$status" --json --contract --check path 2>&1)
expect_eq "contract: --contract --check is a usage error" 2 $?
expect_in "contract: and says which flag to use" "use --json --check path" "$out"

# --- and the validator is not vacuous ------------------------------------
# A schema test that accepts anything is worse than no test: mutate the
# contract and require the schema to reject each mutation.
server_ok
contract_run >/dev/null
mutation() {
    local what=$1 filter=$2 want=$3
    jq "$filter" "$contract" >"$state/bad.json"
    local got
    got=$(validate "$state/bad.json" | tr '\n' ' ')
    if [[ $want == invalid ]]; then
        if [[ $got == *invalid* ]]; then ok "schema: rejects $what"; else no "schema: accepted $what"; fi
    else
        if [[ $got == "ok " ]]; then ok "schema: accepts $what"; else no "schema: rejected $what: $got"; fi
    fi
}
mutation "a missing required member" 'del(.role)' invalid
mutation "a role outside the enum" '.role = "router"' invalid
mutation "a string where a count belongs" '.storage.root_used_pct = "40"' invalid
mutation "a schema version from the future" '.schema = 2' invalid
mutation "a service state that is not one" '.kit.services.holt = "on"' invalid
mutation "an extra top-level member" '.surprise = 1' invalid
mutation "a timestamp that is not RFC 3339" '.generated_at = "yesterday"' invalid
mutation "a tailnet address outside 100.64/10" '.tailscale.ip = "10.0.0.1"' invalid
mutation "a session count without a source" '.sessions = {"threads":1,"working":0,"idle":1,"approvals_waiting":0}' valid
mutation "a battery percent that is not a number" '.power.battery = "82"' invalid
mutation "a power block missing its reason" 'del(.power.reason)' invalid
mutation "an AC reading that is not a boolean" '.power.ac = "yes"' invalid
mutation "a kit that is absent" '.kit = {"present":false,"image":null,"version":null,"services":{}}' valid

# --- a machine with no role at all ---------------------------------------
export OTTER_HOST_CONF=$here/.no-such-host-conf
mkdir -p "$state/no-bin"
export OTTER_BIN_DIR=$state/no-bin
export OTTER_CLIENT_STATUS=$here/status-client.json
out=$("$status" 2>&1)
expect_eq "unknown role: exit 2" 2 $?
expect_in "unknown role: says was not installed as part of a raft" "not installed as part of a raft" "$out"
if [[ -r /etc/otter/host.conf ]]; then
    ok "unknown role: the contract (skipped: this machine has a real /etc/otter/host.conf)"
else
    contract_run >/dev/null
    expect_eq "unknown role: the contract still validates" ok "$(validate "$contract")"
    expect_eq "unknown role: and says unknown" unknown "$(jqr '.role')"
fi

printf '\n%s: %d passed, %d failed\n' "$(basename "$0")" "$pass" "$fail"
((fail == 0))
