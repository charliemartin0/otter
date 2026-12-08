#!/usr/bin/env bash
# pkg/otter-tailnet's tests: the five states and the verbs, against a stubbed
# tailscaled. No root, no daemon, no tailnet.
#
# What this pins is the mapping, because that is what a window renders: the
# window must never decide that "Logged out" means something, and the console
# must never pretend a dead daemon is "absent". Each fixture below is a real
# `tailscale status --json` shape taken from 1.106.4.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
prog=$here/../otter-tailnet
tmp=$(mktemp -d)
pass=0
fail=0
cleanup() { rm -rf -- "$tmp"; }
trap cleanup EXIT

expect_eq() {
    local what=$1 want=$2 got=$3
    if [[ $want == "$got" ]]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        printf 'FAIL %s\n  want: %q\n  got:  %q\n' "$what" "$want" "$got"
    fi
}

expect_in() {
    local what=$1 want=$2 got=$3
    if [[ $got == *"$want"* ]]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        printf 'FAIL %s\n  want substring: %q\n  got: %q\n' "$what" "$want" "$got"
    fi
}

expect_rc() {
    local what=$1 want=$2 got=$3
    if [[ $want == "$got" ]]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        printf 'FAIL %s\n  want rc: %s\n  got rc:  %s\n' "$what" "$want" "$got"
    fi
}

bin=$tmp/bin
mkdir -p "$bin"

cat >"$bin/tailscale" <<'EOS'
#!/usr/bin/env bash
d=$STUB_DIR
args=()
for a in "$@"; do [[ $a == --socket=* ]] || args+=("$a"); done
case ${args[0]:-} in
status)
    if [[ -f $d/seq ]]; then
        n=$(($(<"$d/seq") + 1))
        printf '%s' "$n" >"$d/seq"
        f=$d/status.$n.json
        while ((n > 1)) && [[ ! -f $f ]]; do
            n=$((n - 1))
            f=$d/status.$n.json
        done
    else
        f=$d/status.json
    fi
    [[ -f $f ]] && cat "$f"
    [[ -f $d/status.rc ]] && exit "$(<"$d/status.rc")"
    exit 0
    ;;
up)
    printf '%s\n' "${args[*]}" >>"$d/up.calls"
    [[ -f $d/up.rc ]] && exit "$(<"$d/up.rc")"
    exit 0
    ;;
down)
    printf 'down\n' >>"$d/down.calls"
    exit 0
    ;;
netcheck)
    cat "$d/netcheck.txt" 2>/dev/null
    exit 0
    ;;
esac
exit 0
EOS

cat >"$bin/systemctl" <<'EOS'
#!/usr/bin/env bash
d=$STUB_DIR
case ${1:-} in
is-active) [[ -f $d/active ]] && exit 0 || exit 1 ;;
start) printf 'start %s\n' "${*:2}" >>"$d/systemctl.calls"; touch "$d/active"; exit 0 ;;
status) printf 'tailscaled.service - Tailscale node agent\n'; exit 0 ;;
list-unit-files) exit 0 ;;
esac
exit 0
EOS
chmod +x "$bin/tailscale" "$bin/systemctl"

run() {
    PATH="$bin:$PATH" STUB_DIR="$tmp" OTTER_TAILNET_POLL=0.05 \
        bash "$prog" --socket "$tmp/no.sock" "$@"
}

reset() {
    rm -f "$tmp"/status*.json "$tmp"/status.rc "$tmp"/seq "$tmp"/active \
        "$tmp"/up.calls "$tmp"/down.calls "$tmp"/systemctl.calls "$tmp"/netcheck.txt
}

logged_out='{"BackendState":"NeedsLogin","AuthURL":"","Self":{"HostName":"otter-client","TailscaleIPs":null},"CurrentTailnet":null,"MagicDNSSuffix":""}'
waiting='{"BackendState":"NeedsLogin","AuthURL":"https://login.tailscale.com/a/abc123","Self":{"HostName":"otter-client"},"CurrentTailnet":null,"MagicDNSSuffix":""}'
running='{"BackendState":"Running","Self":{"HostName":"otter-client","DNSName":"otter-client.tailnet-abc.ts.net.","TailscaleIPs":["100.64.0.9"]},"CurrentTailnet":{"Name":"tailnet-abc.ts.net"},"MagicDNSSuffix":"tailnet-abc.ts.net"}'
expired='{"BackendState":"NeedsLogin","AuthURL":"","Self":{"HostName":"otter-client","Expired":true}}'
stopped='{"BackendState":"Stopped","Self":{"HostName":"otter-client"}}'

# --- status -----------------------------------------------------------------

# A machine without the binaries: a PATH farm of every tool except tailscale and
# tailscaled, so `command -v` answers the truth instead of a mocked one.
farm=$tmp/farm
mkdir -p "$farm"
for f in /usr/bin/*; do
    ln -sf "$f" "$farm/$(basename "$f")" 2>/dev/null || true
done
rm -f "$farm/tailscale" "$farm/tailscaled"
reset
out=$(PATH="$farm" bash "$prog" --socket "$tmp/no.sock" status --json 2>/dev/null)
expect_eq "status: no tailscale on the machine is the absent state" "absent" "$(jq -r '.state' <<<"$out")"
expect_in "status: and says so in a sentence" "not installed" "$(jq -r '.message' <<<"$out")"

reset
touch "$tmp/active"
printf '%s' "$logged_out" >"$tmp/status.json"
out=$(run status --json)
expect_eq "status: logged out is needs_login" "needs_login" "$(jq -r '.state' <<<"$out")"
expect_eq "status: and the reason is logged_out" "logged_out" "$(jq -r '.reason' <<<"$out")"
expect_eq "status: no auth_url when tailscaled has none" "null" "$(jq -r '.auth_url' <<<"$out")"

printf '%s' "$waiting" >"$tmp/status.json"
out=$(run status --json)
expect_eq "status: a pending login carries the approval URL" "https://login.tailscale.com/a/abc123" \
    "$(jq -r '.auth_url' <<<"$out")"

printf '%s' "$running" >"$tmp/status.json"
out=$(run status --json)
expect_eq "status: running names the node" "otter-client" "$(jq -r '.node' <<<"$out")"
expect_eq "status: and its tailnet address" "100.64.0.9" "$(jq -r '.ip' <<<"$out")"
expect_eq "status: and the tailnet" "tailnet-abc.ts.net" "$(jq -r '.tailnet' <<<"$out")"
expect_eq "status: and the MagicDNS name without the trailing dot" "otter-client.tailnet-abc.ts.net" \
    "$(jq -r '.dns_name' <<<"$out")"

printf '%s' "$expired" >"$tmp/status.json"
out=$(run status --json)
expect_eq "status: an expired key is its own state" "expired" "$(jq -r '.state' <<<"$out")"

printf '%s' "$stopped" >"$tmp/status.json"
out=$(run status --json)
expect_eq "status: a stopped connection is needs_login, not an error" "needs_login" "$(jq -r '.state' <<<"$out")"
expect_eq "status: and says it is stopped" "stopped" "$(jq -r '.reason' <<<"$out")"

# A daemon that is enabled but not started is started, not reported as absent.
reset
printf '%s' "$running" >"$tmp/status.json"
out=$(run status --json)
expect_in "status: an inactive daemon is started" "start" "$(cat "$tmp/systemctl.calls" 2>/dev/null)"
expect_eq "status: and the state is what it reported after that" "running" "$(jq -r '.state' <<<"$out")"

# A daemon that answers nothing is an error with a sentence, never a success.
reset
touch "$tmp/active"
out=$(run status --json)
expect_eq "status: a silent daemon is an error" "error" "$(jq -r '.state' <<<"$out")"
expect_in "status: and says the daemon did not answer" "did not answer" "$(jq -r '.message' <<<"$out")"

# --- down -------------------------------------------------------------------

reset
touch "$tmp/active"
printf '%s' "$stopped" >"$tmp/status.json"
out=$(run down --json)
expect_in "down: it calls tailscale down" "down" "$(cat "$tmp/down.calls" 2>/dev/null)"
expect_eq "down: and reports the state that follows" "needs_login" "$(jq -r '.state' <<<"$out")"

# --- netcheck ---------------------------------------------------------------

reset
cat >"$tmp/netcheck.txt" <<'EOF'
Report:
	* Time: 2026-12-08 23:12:29.812762735Z
	* UDP: true
	* IPv4: yes, 203.0.113.7:40797
	* IPv6: no, but OS has support
	* MappingVariesByDestIP: false
	* Nearest DERP: London
EOF
out=$(PATH="$bin:$PATH" STUB_DIR="$tmp" bash "$prog" netcheck --json)
expect_rc "netcheck: a reachable network exits 0" 0 $?
expect_eq "netcheck: UDP is reported as a boolean" "true" "$(jq -r '.udp' <<<"$out")"
expect_eq "netcheck: the DERP region is named" "London" "$(jq -r '.derp' <<<"$out")"

cat >"$tmp/netcheck.txt" <<'EOF'
Report:
	* Time: 2026-12-08 23:12:29.812762735Z
	* UDP: false
EOF
out=$(PATH="$bin:$PATH" STUB_DIR="$tmp" bash "$prog" netcheck --json)
expect_rc "netcheck: blocked UDP exits non-zero" 1 $?
expect_eq "netcheck: and says UDP is false" "false" "$(jq -r '.udp' <<<"$out")"

# --- up ---------------------------------------------------------------------

# The login flow a GUI follows: the URL as its own event, then the running state.
reset
touch "$tmp/active"
: >"$tmp/seq"
printf '%s' "$waiting" >"$tmp/status.1.json"
printf '%s' "$running" >"$tmp/status.2.json"
out=$(run up --json --timeout 5)
expect_rc "up: returns 0 when the node comes up" 0 $?
expect_in "up: emits the approval URL as its own event" '"event":"auth_url"' "$(tr -d ' \n' <<<"$out")"
expect_in "up: and the URL itself" "https://login.tailscale.com/a/abc123" "$out"
expect_in "up: and then the running state" '"state":"running"' "$(tr -d ' \n' <<<"$out")"

# A refused auth key is named, and the key itself never appears anywhere.
reset
touch "$tmp/active"
printf '%s' "$logged_out" >"$tmp/status.json"
printf '1' >"$tmp/up.rc"
keyfile=$tmp/authkey
printf 'tskey-auth-NOTAREALKEY0000000000\n' >"$keyfile"
chmod 600 "$keyfile"
out=$(run up --json --authkey-file "$keyfile" --timeout 5 2>&1)
expect_rc "up: a refused login is a non-zero exit" 1 $?
expect_in "up: tailscale is told to read the key from a file, not argv" "--auth-key=file:$keyfile" \
    "$(cat "$tmp/up.calls" 2>/dev/null)"
expect_in "up: the failure is reported as an error event" '"event":"error"' "$(tr -d ' \n' <<<"$out")"
if [[ $out == *"NOTAREALKEY"* ]]; then
    fail=$((fail + 1))
    printf 'FAIL up: the auth key reached the output\n'
else
    pass=$((pass + 1))
fi

# --- arguments --------------------------------------------------------------

PATH="$bin:$PATH" STUB_DIR="$tmp" bash "$prog" --help >/dev/null 2>&1
expect_rc "usage: --help exits 0" 0 $?
PATH="$bin:$PATH" STUB_DIR="$tmp" bash "$prog" bogus >/dev/null 2>&1
expect_rc "usage: an unknown command is refused" 2 $?

printf '\n%s: %d passed, %d failed\n' "$(basename "$0")" "$pass" "$fail"
((fail == 0))
