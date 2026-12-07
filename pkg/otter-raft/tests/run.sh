#!/usr/bin/env bash
# pkg/otter-raft's tests: every API interaction against stubbed HTTP responses
# and a stub curl. No network, no Tailscale account, no real credential -
# `makepkg` runs this through check() on every package build.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
cli=$here/../otter-raft
stub=$here/.stubs
root=$here/.run
pass=0
fail=0

cleanup() { rm -rf -- "$stub" "$root"; }
trap cleanup EXIT
cleanup
mkdir -p "$stub" "$root/otter/raft"

# --- the stub API -----------------------------------------------------------
# Reads the 0600 curl config the CLI writes, answers from fixtures named by the
# test, and logs the *argv* separately from the *config*: the point is that the
# client secret and the access token travel only in the config file.
cat >"$stub/curl" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
log_argv() { [[ -n ${STUB_CURL_LOG:-} ]] && printf '%s\n' "$*" >>"$STUB_CURL_LOG"; }
log_config() { [[ -n ${STUB_CONFIG_LOG:-} ]] && cat "$1" >>"$STUB_CONFIG_LOG"; }

conf='' out='' statusfile='' datafile=''
while (($#)); do
    case $1 in
        --config) conf=$2; shift 2 ;;
        --output) out=$2; shift 2 ;;
        --write-out) shift 2 ;; # the CLI only ever asks for %{http_code}
        --data-binary)
            datafile=${2#@}
            shift 2
            ;;
        *) shift ;;
    esac
done
log_argv
[[ -n $conf ]] && log_config "$conf"
[[ -n $datafile && -n ${STUB_REQUEST_LOG:-} ]] && cat "$datafile" >"$STUB_REQUEST_LOG"

url=$(sed -nE 's/^url = "(.*)"$/\1/p' "$conf" | head -n1)
code=200
body='{}'
case $url in
    */oauth/token)
        code=${STUB_TOKEN_STATUS:-200}
        body=${STUB_TOKEN_BODY:-'{"access_token":"tskey-ACCESS-TOKEN","token_type":"Bearer","expires_in":3600}'}
        ;;
    */tailnet/-/keys)
        code=${STUB_KEY_STATUS:-200}
        if [[ -n ${STUB_KEY_BODY:-} ]]; then body=$(cat "$STUB_KEY_BODY"); fi
        ;;
    */tailnet/-/devices*)
        code=${STUB_DEVICES_STATUS:-200}
        if [[ -n ${STUB_DEVICES:-} ]]; then body=$(cat "$STUB_DEVICES"); fi
        ;;
    */device/*)
        code=${STUB_DELETE_STATUS:-200}
        if [[ -n ${STUB_DELETE_LOG:-} ]]; then printf '%s\n' "$url" >>"$STUB_DELETE_LOG"; fi
        body='{}'
        ;;
esac
if [[ -n $out ]]; then printf '%s' "$body" >"$out"; else printf '%s' "$body"; fi
printf '%s' "$code"
exit 0
EOF
chmod 0755 "$stub/curl"

export PATH=$stub:$PATH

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

reset_logs() {
    : >"$root/argv.log"
    : >"$root/config.log"
    : >"$root/request.log"
    : >"$root/delete.log"
    export STUB_CURL_LOG=$root/argv.log STUB_CONFIG_LOG=$root/config.log
    export STUB_REQUEST_LOG=$root/request.log STUB_DELETE_LOG=$root/delete.log
    unset STUB_TOKEN_STATUS STUB_TOKEN_BODY STUB_KEY_STATUS \
        STUB_DEVICES_STATUS STUB_DELETE_STATUS
}

DEVICES=$root/devices.json
cat >"$DEVICES" <<'EOF'
{"devices":[
  {"id":"12345","nodeId":"nLAPTOP","hostname":"laptop","name":"laptop.tailnet-abc.ts.net",
   "addresses":["100.64.0.5"],"connectedToControl":true,
   "created":"2026-12-06T19:55:00.123456789Z",
   "lastSeen":"2026-12-06T20:00:00Z","tags":["tag:raft-client"]},
  {"id":"67890","nodeId":"nDESK","hostname":"desk","name":"desk.tailnet-abc.ts.net",
   "addresses":["100.64.0.6"],"connectedToControl":false,
   "created":"2026-12-05T09:00:00Z",
   "lastSeen":"2026-12-05T10:00:00Z","tags":["tag:raft-client"]},
  {"id":"11111","nodeId":"nOTTER","hostname":"otter-1","name":"otter-1.tailnet-abc.ts.net",
   "addresses":["100.76.229.51"],"connectedToControl":true,
   "lastSeen":"2026-12-06T21:00:00Z","tags":["tag:raft-server"]}
]}
EOF

CRED=$root/otter/raft/credentials
CONF=$root/otter/raft/raft.conf
POOL=$root/otter/raft/pool.key
SECRET=tskey-client-TESTSECRET123
POOLKEY=tskey-auth-POOLKEY123
export OTTER_RAFT_CONF=$CONF OTTER_RAFT_POOL_KEY=$POOL
reset_logs

# --- no credential ---------------------------------------------------------
export OTTER_RAFT_CREDENTIALS=$root/missing/credentials
out=$("$cli" clients 2>&1)
rc=$?
expect_eq "clients: no credential exits non-zero" 1 "$rc"
expect_in "clients: says how to store one" "rotate-credentials" "$out"

# --- rotate-credentials ----------------------------------------------------
export OTTER_RAFT_CREDENTIALS=$CRED
reset_logs
out=$(printf '%s\n' "kid123:$SECRET" | "$cli" rotate-credentials 2>&1)
rc=$?
expect_eq "rotate: exit 0" 0 "$rc"
expect_eq "rotate: stored the client id" "kid123" \
    "$(sed -nE 's/^TS_OAUTH_CLIENT_ID="(.*)"$/\1/p' "$CRED")"
expect_eq "rotate: stored the secret" "$SECRET" \
    "$(sed -nE 's/^TS_OAUTH_CLIENT_SECRET="(.*)"$/\1/p' "$CRED")"
expect_eq "rotate: mode 600" 600 "$(stat -c %a "$CRED")"
expect_missing "rotate: the secret never reaches curl's argv" "$SECRET" "$(cat "$root/argv.log")"
expect_missing "rotate: the client id never reaches curl's argv" "kid123" "$(cat "$root/argv.log")"
expect_in "rotate: the secret reaches curl through its config" "client_secret=$SECRET" "$(cat "$root/config.log")"
expect_in "rotate: the token endpoint is the one documented" "api.tailscale.com/api/v2/oauth/token" \
    "$(cat "$root/config.log")"
expect_in "rotate: requests exactly the credential's scopes" "scope=auth_keys devices:core" \
    "$(cat "$root/config.log")"
expect_in "rotate: requests the client tag with the token" "tags=tag:raft-client" \
    "$(cat "$root/config.log")"

# --- a bad credential must not replace a good one --------------------------
before=$(sha256sum "$CRED" | cut -d' ' -f1)
reset_logs
export STUB_TOKEN_STATUS=401
out=$(printf '%s\n' "kid123:tskey-client-WRONG" | "$cli" rotate-credentials 2>&1)
rc=$?
expect_eq "rotate: a rejected credential exits non-zero" 1 "$rc"
expect_in "rotate: names the rejection" "HTTP 401" "$out"
expect_eq "rotate: the stored credential is unchanged" "$before" "$(sha256sum "$CRED" | cut -d' ' -f1)"
unset STUB_TOKEN_STATUS

# --- credential file shape -------------------------------------------------
chmod 0644 "$CRED"
out=$("$cli" clients 2>&1)
rc=$?
expect_eq "clients: a group/world-readable credential is refused" 1 "$rc"
expect_in "clients: says the mode" "not 0600" "$out"
chmod 0600 "$CRED"

# --- add-client ------------------------------------------------------------
cat >"$root/key.json" <<'EOF'
{"id":"kTESTKEY","key":"tskey-auth-TESTKEY123","keyType":"auth","expirySeconds":86400,
 "created":"2026-12-06T21:00:00Z","expires":"2026-12-07T21:00:00Z","invalid":false}
EOF
reset_logs
export STUB_KEY_BODY=$root/key.json
out=$("$cli" add-client 2>&1)
rc=$?
expect_eq "add-client: exit 0" 0 "$rc"
expect_eq "add-client: the key is printed exactly once" 1 "$(grep -c 'tskey-auth-TESTKEY123' <<<"$out")"
expect_in "add-client: the copy-paste line is ready to run" "otter-client join tskey-auth-TESTKEY123" "$out"
expect_in "add-client: says it is shown once" "shown once" "$out"
expect_eq "add-client: the request is not reusable" "false" \
    "$(jq -r '.capabilities.devices.create.reusable' "$root/request.log")"
expect_eq "add-client: the request is not ephemeral" "false" \
    "$(jq -r '.capabilities.devices.create.ephemeral' "$root/request.log")"
expect_eq "add-client: the request is preauthorised" "true" \
    "$(jq -r '.capabilities.devices.create.preauthorized' "$root/request.log")"
expect_eq "add-client: the key carries the client tag" "tag:raft-client" \
    "$(jq -r '.capabilities.devices.create.tags[0]' "$root/request.log")"
expect_eq "add-client: default ttl is 24h" 86400 \
    "$(jq -r '.expirySeconds' "$root/request.log")"
expect_eq "add-client: unnamed description" "otter raft client" \
    "$(jq -r '.description' "$root/request.log")"
expect_missing "add-client: no key material reaches curl's argv" "TESTKEY123" "$(cat "$root/argv.log")"

reset_logs
export STUB_KEY_BODY=$root/key.json
out=$("$cli" add-client --name laptop --ttl 7d 2>&1)
expect_eq "add-client: --ttl 7d is 604800 s" 604800 \
    "$(jq -r '.expirySeconds' "$root/request.log")"
expect_eq "add-client: --name reaches the description" "otter raft client laptop" \
    "$(jq -r '.description' "$root/request.log")"

reset_logs
out=$("$cli" add-client --ttl 100d 2>&1)
rc=$?
expect_eq "add-client: a ttl over 90 days is refused" 1 "$rc"
expect_in "add-client: names Tailscale's limit" "90-day" "$out"
expect_eq "add-client: an invalid ttl dials nothing" 0 "$(wc -c <"$root/argv.log")"

out=$("$cli" add-client --name 'bad name' 2>&1)
rc=$?
expect_eq "add-client: a name outside the charset is refused" 1 "$rc"

# --- a refused mint --------------------------------------------------------
printf '%s' '{"message":"requested tags [tag:raft-client] are not permitted"}' >"$root/denied.json"
reset_logs
export STUB_KEY_STATUS=403 STUB_KEY_BODY=$root/denied.json
out=$("$cli" add-client 2>&1)
rc=$?
expect_eq "add-client: a 403 exits non-zero" 1 "$rc"
expect_in "add-client: carries Tailscale's message" "not permitted" "$out"
expect_missing "add-client: no key is printed on failure" "otter-client join" "$out"

# --- clients ---------------------------------------------------------------
reset_logs
export STUB_DEVICES=$DEVICES
out=$("$cli" clients 2>&1)
expect_eq "clients: header plus the two tagged devices" 3 "$(printf '%s\n' "$out" | wc -l)"
expect_in "clients: desk is listed (offline)" "desk" "$out"
expect_in "clients: laptop is listed (online)" "laptop" "$out"
expect_in "clients: shows the tailnet IP" "100.64.0.5" "$out"
expect_in "clients: shows offline" "offline" "$out"
expect_in "clients: header names the joined time" "JOINED" "$out"
expect_in "clients: shows when the client joined, without nanoseconds" "2026-12-06T19:55:00Z" "$out"
expect_missing "clients: the server is not a client" "otter-1" "$out"

printf '%s' '{"devices":[]}' >"$root/none.json"
export STUB_DEVICES=$root/none.json
out=$("$cli" clients 2>&1)
expect_in "clients: an empty raft says so" "no devices carry tag:raft-client" "$out"

# --- revoke ----------------------------------------------------------------
export STUB_DEVICES=$DEVICES
reset_logs
out=$("$cli" revoke laptop --yes 2>&1)
rc=$?
expect_eq "revoke: exit 0" 0 "$rc"
expect_in "revoke: names the device" "revoked laptop" "$out"
expect_eq "revoke: deleted the right node id" 1 "$(grep -c '/device/12345$' "$root/delete.log")"

reset_logs
out=$("$cli" revoke otter-1 --yes 2>&1)
rc=$?
expect_eq "revoke: refuses a device without the client tag" 2 "$rc"
expect_in "revoke: explains the tag filter" "no raft client matches otter-1" "$out"
expect_eq "revoke: refused target is not dialled" 0 "$(wc -c <"$root/delete.log")"

cat >"$root/dup.json" <<'EOF'
{"devices":[
 {"id":"1","nodeId":"n1","hostname":"dup","name":"dup.tailnet-abc.ts.net",
  "addresses":["100.64.0.7"],"connectedToControl":true,"lastSeen":"2026-12-06T20:00:00Z","tags":["tag:raft-client"]},
 {"id":"2","nodeId":"n2","hostname":"dup","name":"dup-2.tailnet-abc.ts.net",
  "addresses":["100.64.0.8"],"connectedToControl":true,"lastSeen":"2026-12-06T20:00:00Z","tags":["tag:raft-client"]}
]}
EOF
export STUB_DEVICES=$root/dup.json
reset_logs
out=$("$cli" revoke dup --yes 2>&1)
rc=$?
expect_eq "revoke: an ambiguous name exits 2" 2 "$rc"
expect_in "revoke: asks for a node id" "more than one client" "$out"
expect_eq "revoke: ambiguous target is not dialled" 0 "$(wc -c <"$root/delete.log")"

export STUB_DEVICES=$DEVICES
reset_logs
# </dev/null: the refusal is the command finding no answer on stdin, and under
# `makepkg` check() stdin is the invoking terminal - without the redirect this
# test sits at the prompt forever.
out=$("$cli" revoke laptop </dev/null 2>&1)
rc=$?
expect_eq "revoke: refuses an unconfirmed revoke" 1 "$rc"
expect_in "revoke: says to pass --yes" "--yes" "$out"
expect_eq "revoke: unconfirmed delete is not dialled" 0 "$(wc -c <"$root/delete.log")"


# --- pool mode: the documented fallback ------------------------------------
printf '%s\n' "$POOLKEY" >"$POOL"
chmod 0600 "$POOL"
reset_logs
out=$("$cli" credential 2>&1)
expect_in "credential: defaults to oauth" "mode: oauth" "$out"

out=$("$cli" credential pool 2>&1)
rc=$?
expect_eq "credential pool: exit 0" 0 "$rc"
expect_in "credential pool: records the mode" 'RAFT_CREDENTIAL="pool"' "$(cat "$CONF")"

reset_logs
out=$("$cli" add-client --name desk 2>&1)
rc=$?
expect_eq "add-client pool: exit 0" 0 "$rc"
expect_in "add-client pool: serves the stored long-lived key" "otter-client join $POOLKEY" "$out"
expect_in "add-client pool: says it is long lived" "long lived" "$out"
expect_eq "add-client pool: calls no API" 0 "$(wc -c <"$root/argv.log")"

out=$("$cli" add-client --ttl 7d 2>&1)
expect_in "add-client pool: warns that ttl is fixed in the console" "ignored" "$out"

reset_logs
export STUB_DEVICES=$DEVICES
out=$("$cli" clients 2>&1)
expect_in "clients in pool mode: still uses devices:core" "laptop" "$out"

out=$("$cli" credential 2>&1)
expect_in "credential: shows the active mode" "mode: pool" "$out"

out=$("$cli" credential oauth 2>&1)
expect_in "credential oauth: switches back" 'RAFT_CREDENTIAL="oauth"' "$(cat "$CONF")"

out=$("$cli" credential nonsense 2>&1)
rc=$?
expect_eq "credential: refuses an unknown mode" 1 "$rc"

rm -f -- "$POOL"
"$cli" credential oauth >/dev/null 2>&1
out=$("$cli" credential pool 2>&1)
rc=$?
expect_eq "credential pool: refuses without a pool key" 1 "$rc"
expect_in "credential pool: says how to store one" "rotate-credentials --pool" "$out"
expect_in "credential pool: mode was not changed" 'RAFT_CREDENTIAL="oauth"' "$(cat "$CONF")"

reset_logs
out=$(printf '%s\n' "$POOLKEY" | "$cli" rotate-credentials --pool 2>&1)
rc=$?
expect_eq "rotate --pool: exit 0" 0 "$rc"
expect_eq "rotate --pool: stores the key" "$POOLKEY" "$(cat "$POOL")"
expect_eq "rotate --pool: mode 600" 600 "$(stat -c %a "$POOL")"
expect_missing "rotate --pool: the key never reaches curl's argv" "$POOLKEY" "$(cat "$root/argv.log")"

out=$(printf '%s\n' 'not-a-key' | "$cli" rotate-credentials --pool 2>&1)
rc=$?
expect_eq "rotate --pool: refuses a non-key" 1 "$rc"
expect_eq "rotate --pool: the stored key is unchanged" "$POOLKEY" "$(cat "$POOL")"

# --- state: what is stored and how it is owned, never the value -----------
reset_logs
out=$("$cli" credential --state 2>&1)
rc=$?
expect_eq "state: exit 0" 0 "$rc"
expect_in "state: names the mode" "mode=oauth" "$out"
expect_in "state: names the oauth path" "oauth_path=$CRED" "$out"
expect_in "state: reports the oauth credential present" "oauth_state=present" "$out"
expect_in "state: reports its mode" "oauth_mode=600" "$out"
expect_in "state: names the pool path" "pool_path=$POOL" "$out"
expect_in "state: reports the pool key present" "pool_state=present" "$out"
expect_missing "state: never prints the client secret" "$SECRET" "$out"
expect_missing "state: never prints a prefix of it" "${SECRET:0:14}" "$out"
expect_missing "state: never prints the pool key" "$POOLKEY" "$out"

# --- remove: the package owns the file and says what stops working --------
cp -- "$CRED" "$root/cred.bak"
out=$("$cli" rotate-credentials --remove 2>&1)
rc=$?
expect_eq "remove: exit 0" 0 "$rc"
expect_eq "remove: the credential is gone" "gone" "$([[ -e $CRED ]] && echo there || echo gone)"
expect_in "remove: names what stops working" "add-client" "$out"
out=$("$cli" credential --state 2>&1)
expect_in "remove: state reports it absent" "oauth_state=absent" "$out"
out=$("$cli" rotate-credentials --remove 2>&1)
rc=$?
expect_eq "remove: a second remove fails" 1 "$rc"
cp -- "$root/cred.bak" "$CRED"
chmod 0600 "$CRED"

out=$("$cli" rotate-credentials --pool --remove 2>&1)
rc=$?
expect_eq "remove --pool: exit 0" 0 "$rc"
expect_eq "remove --pool: the pool key is gone" "gone" "$([[ -e $POOL ]] && echo there || echo gone)"
expect_in "remove --pool: says what stops working" "pool" "$out"
expect_in "remove: the credential survived" "oauth_state=present" "$("$cli" credential --state 2>&1)"

# --- help / version --------------------------------------------------------
out=$("$cli" version)
expect_in "version: names the package and version" "otter-raft 0.1.0" "$out"
out=$("$cli" help)
expect_in "help: lists revoke" "revoke <name|node-id>" "$out"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
((fail == 0))
