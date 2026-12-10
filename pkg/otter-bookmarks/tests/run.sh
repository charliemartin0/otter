#!/usr/bin/env bash
# pkg/otter-bookmarks's tests: the document, the store, and the client's three
# verbs, proven without a browser, a tailnet or a server.
#
# makepkg must not read a real profile, open a network or need root, so the
# document here is a fixed fake with example.invalid addresses and the server is
# a directory in $tmp. What has to be true, and what a VM cannot check cheaply:
#
#   * the store is 0600 in a 0700 directory, and a 0755 one is refused by name;
#   * a push of an empty, oversized or non-bookmarks document is refused and
#     leaves the stored copy exactly as it was;
#   * a client's push travels through `otter-client ssh --batch` and the server
#     stores the same bytes;
#   * a pull writes Default/Bookmarks and nothing else - Cookies, Login Data,
#     Web Data and a session file are byte-identical afterwards;
#   * the previous file survives a pull as Bookmarks.pre-pull;
#   * a pull is refused while Helium runs, and --force is the way past it;
#   * no command prints a URL from the document, except `get`, whose job is to
#     put the document on stdout for the client.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
script=$here/../otter-bookmarks
tmp=$(mktemp -d)
state=$tmp/state
mkdir -p "$state"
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

expect_ne() {
    local what=$1 bad=$2 got=$3
    if [[ $bad != "$got" ]]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        printf 'FAIL %s\n  must not be: %q\n' "$what" "$bad"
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

expect_not_in() {
    local what=$1 bad=$2 got=$3
    if [[ $got != *"$bad"* ]]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        printf 'FAIL %s\n  must not contain: %q\n  got: %q\n' "$what" "$bad" "$got"
    fi
}

sha() { sha256sum -- "$1" | cut -d' ' -f1; }

# --- the fixed fake ---------------------------------------------------------
#
# Shaped like the document Helium writes - checksum, roots with a bookmark bar
# and the other bookmarks, version - and holding one URL at example.invalid,
# which is a reserved name and not anybody's page.

fake_doc() {
    cat <<'JSON'
{"checksum":"a1b2c3d4","roots":{"bookmark_bar":{"children":[{"date_added":"13300000000000000","guid":"00000000-0000-4000-8000-000000000001","id":"1","name":"Fake page","type":"url","url":"https://example.invalid/one"}],"date_added":"13300000000000000","date_modified":"13300000000000000","guid":"00000000-0000-4000-8000-000000000002","id":"0","name":"Bookmarks bar","type":"folder"},"other":{"children":[],"date_added":"13300000000000000","date_modified":"13300000000000000","guid":"00000000-0000-4000-8000-000000000003","id":"2","name":"Other bookmarks","type":"folder"}},"version":1}
JSON
}

fake_doc_2() {
    cat <<'JSON'
{"checksum":"e5f60718","roots":{"bookmark_bar":{"children":[{"date_added":"13300000000000000","guid":"00000000-0000-4000-8000-000000000011","id":"1","name":"Second fake page","type":"url","url":"https://example.invalid/two"}],"date_added":"13300000000000000","date_modified":"13300000000000000","guid":"00000000-0000-4000-8000-000000000012","id":"0","name":"Bookmarks bar","type":"folder"},"other":{"children":[],"date_added":"13300000000000000","date_modified":"13300000000000000","guid":"00000000-0000-4000-8000-000000000013","id":"2","name":"Other bookmarks","type":"folder"}},"version":1}
JSON
}

# --- the stubs --------------------------------------------------------------
#
# `otter-client` is the seam between the two halves of the command: the stub
# insists on the argv the CLI is documented to use, then runs the real script's
# server verb with a store of the test's choosing. Nothing is dialled.

bin=$tmp/bin
mkdir -p "$bin"
server=$tmp/server

cat >"$bin/otter-client" <<STUB
#!/usr/bin/env bash
# A client's push/pull dials the server with exactly this shape.
if [[ \${1:-} != ssh || \${2:-} != --batch || \${3:-} != -- || \${4:-} != otter-bookmarks ]]; then
    printf 'stub otter-client: unexpected argv: %s\n' "\$*" >&2
    exit 99
fi
printf '%s\n' "\${5:-}" >>"$state/remote-verbs"
shift 4
export OTTER_BOOKMARKS_STORE="$server"
exec bash "$script" "\$@"
STUB
chmod +x "$bin/otter-client"

# pgrep answers from a file, so a test says whether the browser is running.
cat >"$bin/pgrep" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$state/pgrep-argv"
[[ -f $state/helium-running ]]
STUB
chmod +x "$bin/pgrep"

export PATH="$bin:$PATH"

profile=$tmp/config/net.imput.helium
mkdir -p "$profile/Default"
fake=$tmp/fake.json
fake_doc >"$fake"
fake2=$tmp/fake2.json
fake_doc_2 >"$fake2"

run_server() { OTTER_BOOKMARKS_STORE="$server" bash "$script" "$@"; }
run_client() {
    OTTER_BOOKMARKS_PROFILE="$profile" OTTER_BOOKMARKS_STORE="$tmp/unused" \
        bash "$script" "$@"
}

# --- the server's store -----------------------------------------------------

out=$(run_server put <"$fake" 2>&1)
rc=$?
expect_eq "put: exit 0" "0" "$rc"
expect_in "put: says what it stored" "stored $(wc -c <"$fake") bytes" "$out"
expect_not_in "put: prints no URL" "example.invalid" "$out"
expect_eq "put: the store directory is 0700" "700" "$(stat -c %a "$server")"
expect_eq "put: the document is 0600" "600" "$(stat -c %a "$server/bookmarks.json")"
expect_eq "put: the stored bytes are the pushed bytes" "$(sha "$fake")" "$(sha "$server/bookmarks.json")"

run_server get >"$tmp/get.json" 2>"$tmp/get.err"
expect_eq "get: stdout is the document and nothing else" "$(sha "$fake")" "$(sha "$tmp/get.json")"
expect_eq "get: stderr is empty" "" "$(cat "$tmp/get.err")"

out=$(run_server stored 2>&1)
expect_in "stored: names the size" "$(wc -c <"$fake") bytes" "$out"
expect_in "stored: names a sha256" "sha256 $(sha "$fake" | cut -c1-12)" "$out"
expect_not_in "stored: prints no URL" "example.invalid" "$out"

# --- what a push must not do ------------------------------------------------

before=$(sha "$server/bookmarks.json")

out=$(run_server put </dev/null 2>&1)
rc=$?
expect_eq "put: an empty document is refused" "1" "$rc"
expect_in "put: an empty document is named" "the document is empty" "$out"
expect_eq "put: an empty document changes nothing" "$before" "$(sha "$server/bookmarks.json")"

printf '%s' '{"roots":{}}' >"$tmp/no-roots.json"
out=$(run_server put <"$tmp/no-roots.json" 2>&1)
rc=$?
expect_eq "put: a JSON object without the roots is refused" "1" "$rc"
expect_in "put: the refusal says what it expected" "not a Chromium bookmarks document" "$out"
expect_eq "put: a wrong-shaped document changes nothing" "$before" "$(sha "$server/bookmarks.json")"

printf '%s' 'this is not json at all' >"$tmp/not-json"
out=$(run_server put <"$tmp/not-json" 2>&1)
rc=$?
expect_eq "put: a file that is not JSON is refused" "1" "$rc"
expect_eq "put: a file that is not JSON changes nothing" "$before" "$(sha "$server/bookmarks.json")"

# Past the limit: a real document with 16 MiB of padding after it.
{ printf '{"roots":{"bookmark_bar":{},"other":{}},"pad":"'; head -c 16777216 /dev/zero | tr '\0' 'a'; printf '"}'; } >"$tmp/huge.json"
out=$(run_server put <"$tmp/huge.json" 2>&1)
rc=$?
expect_eq "put: an oversized document is refused" "1" "$rc"
expect_in "put: the limit is named" "past the 16777216-byte limit" "$out"
expect_eq "put: an oversized document changes nothing" "$before" "$(sha "$server/bookmarks.json")"

# A store other users can read is not a store.
rm -rf "$server"
mkdir -p "$server"
chmod 0755 "$server"
out=$(run_server put <"$fake" 2>&1)
rc=$?
expect_eq "put: a 0755 store is refused" "1" "$rc"
expect_in "put: the world-readable store is named with the fix" "chmod 0700" "$out"
expect_eq "put: a refused store writes nothing" "no" "$([[ -e $server/bookmarks.json ]] && echo yes || echo no)"
rm -rf "$server"

out=$(run_server stored 2>&1)
rc=$?
expect_eq "stored: an empty store is refused" "1" "$rc"
expect_in "stored: an empty store says so" "no bookmarks document is stored" "$out"

out=$(run_server get 2>&1)
rc=$?
expect_eq "get: an empty store is refused" "1" "$rc"

# --- the client's push ------------------------------------------------------

out=$(run_client push 2>&1)
rc=$?
expect_eq "push: no bookmarks file is refused" "1" "$rc"
expect_in "push: says Helium has not written one" "does not exist" "$out"
expect_eq "push: nothing reached the server" "no" "$([[ -e $server/bookmarks.json ]] && echo yes || echo no)"

cp "$fake" "$profile/Default/Bookmarks"
out=$(run_client push 2>&1)
rc=$?
expect_eq "push: exit 0" "0" "$rc"
expect_in "push: says what left this machine" "pushed $(wc -c <"$fake") bytes" "$out"
expect_not_in "push: prints no URL" "example.invalid" "$out"
expect_eq "push: the server holds the same bytes" "$(sha "$fake")" "$(sha "$server/bookmarks.json")"
expect_eq "push: the server's copy is 0600" "600" "$(stat -c %a "$server/bookmarks.json")"
expect_in "push: the client dialled the put verb" "put" "$(cat "$state/remote-verbs")"

before=$(sha "$server/bookmarks.json")
printf 'not a bookmarks document' >"$profile/Default/Bookmarks"
out=$(run_client push 2>&1)
rc=$?
expect_eq "push: a non-bookmarks file is refused" "1" "$rc"
expect_in "push: the client names the shape" "not a Chromium bookmarks document" "$out"
expect_eq "push: a refused push leaves the server's copy alone" "$before" "$(sha "$server/bookmarks.json")"

# --- the client's pull ------------------------------------------------------

# Everything else in a profile: it must survive a pull byte for byte.
printf 'sqlite-not-really\n' >"$profile/Default/Cookies"
printf 'sqlite-not-really\n' >"$profile/Default/Login Data"
printf 'web-data\n' >"$profile/Default/Web Data"
mkdir -p "$profile/Sessions"
printf 'session\n' >"$profile/Sessions/Session_1"
cp "$fake" "$profile/Default/Bookmarks"
run_server put <"$fake2" >/dev/null 2>&1
cp "$profile/Default/Cookies" "$tmp/cookies.before"
cp "$profile/Default/Login Data" "$tmp/logins.before"
cp "$profile/Default/Web Data" "$tmp/webdata.before"
cp "$profile/Sessions/Session_1" "$tmp/session.before"
cp "$profile/Default/Bookmarks" "$tmp/local.before"

out=$(run_client pull 2>&1)
rc=$?
expect_eq "pull: exit 0" "0" "$rc"
expect_not_in "pull: prints no URL" "example.invalid" "$out"
expect_in "pull: says what a pull does not touch" "cookies, logins, sessions and passwords were not touched" "$out"
expect_eq "pull: Default/Bookmarks is the server's copy" "$(sha "$fake2")" "$(sha "$profile/Default/Bookmarks")"
expect_eq "pull: the new file is 0600" "600" "$(stat -c %a "$profile/Default/Bookmarks")"
expect_eq "pull: the file this machine had is kept" "$(sha "$tmp/local.before")" "$(sha "$profile/Default/Bookmarks.pre-pull")"
expect_eq "pull: the kept file is 0600" "600" "$(stat -c %a "$profile/Default/Bookmarks.pre-pull")"
expect_eq "pull: Cookies are untouched" "$(sha "$tmp/cookies.before")" "$(sha "$profile/Default/Cookies")"
expect_eq "pull: Login Data is untouched" "$(sha "$tmp/logins.before")" "$(sha "$profile/Default/Login Data")"
expect_eq "pull: Web Data is untouched" "$(sha "$tmp/webdata.before")" "$(sha "$profile/Default/Web Data")"
expect_eq "pull: the session file is untouched" "$(sha "$tmp/session.before")" "$(sha "$profile/Sessions/Session_1")"
expect_in "pull: the client dialled the get verb" "get" "$(cat "$state/remote-verbs")"

# A running Helium is the one case where a pull is pointless.
touch "$state/helium-running"
before=$(sha "$profile/Default/Bookmarks")
out=$(run_client pull 2>&1)
rc=$?
expect_eq "pull: refused while Helium runs" "1" "$rc"
expect_in "pull: says why, and the way past it" "pass --force" "$out"
expect_eq "pull: a refused pull leaves the file alone" "$before" "$(sha "$profile/Default/Bookmarks")"
expect_in "pull: asks pgrep about helium" "-x helium" "$(cat "$state/pgrep-argv")"

out=$(run_client pull --force 2>&1)
rc=$?
expect_eq "pull: --force goes ahead" "0" "$rc"
expect_eq "pull: --force wrote the server's copy" "$(sha "$fake2")" "$(sha "$profile/Default/Bookmarks")"
rm -f "$state/helium-running"

# A fresh install: no profile at all until the pull makes one.
fresh=$tmp/fresh
out=$(OTTER_BOOKMARKS_PROFILE="$fresh" OTTER_BOOKMARKS_STORE="$tmp/unused" bash "$script" pull 2>&1)
rc=$?
expect_eq "pull: a machine with no profile yet is pulled into" "0" "$rc"
expect_eq "pull: the profile directory is created 0700" "700" "$(stat -c %a "$fresh")"
expect_eq "pull: the Default directory is created 0700" "700" "$(stat -c %a "$fresh/Default")"
expect_eq "pull: the new machine has the bookmarks" "$(sha "$fake2")" "$(sha "$fresh/Default/Bookmarks")"

# And --profile is the same thing as the environment variable.
out=$(OTTER_BOOKMARKS_STORE="$tmp/unused" bash "$script" status --profile "$fresh" 2>&1)
rc=$?
expect_eq "status: exit 0 when both sides hold a document" "0" "$rc"
expect_in "status: names the profile it read" "profile  $fresh" "$out"
expect_in "status: names what is here" "here     $(wc -c <"$fake2") bytes" "$out"
expect_in "status: names what the server holds" "server   " "$out"
expect_not_in "status: prints no URL" "example.invalid" "$out"

# Nothing stored on the server: the server line is the refusal, not the copy.
mv -f "$server/bookmarks.json" "$tmp/stashed.json"
out=$(OTTER_BOOKMARKS_PROFILE="$fresh" OTTER_BOOKMARKS_STORE="$tmp/unused" bash "$script" status 2>&1)
rc=$?
expect_eq "status: exit 1 when the server holds nothing" "1" "$rc"
expect_in "status: names the empty store" "no bookmarks document is stored" "$out"
mv -f "$tmp/stashed.json" "$server/bookmarks.json"

# A server copy with no bookmarks file on this machine: not healthy either.
out=$(OTTER_BOOKMARKS_PROFILE="$tmp/empty" OTTER_BOOKMARKS_STORE="$tmp/unused" bash "$script" status 2>&1)
rc=$?
expect_eq "status: exit 1 when this machine has no bookmarks file" "1" "$rc"
expect_in "status: says Helium has not written one" "Helium has not written one" "$out"
expect_not_in "status: prints no URL" "example.invalid" "$out"

# --- usage ------------------------------------------------------------------

out=$(bash "$script" 2>&1)
rc=$?
expect_eq "usage: no verb is exit 2" "2" "$rc"
expect_in "usage: prints the usage text" "usage: otter-bookmarks" "$out"

out=$(bash "$script" pull push 2>&1)
rc=$?
expect_eq "usage: two verbs are refused" "1" "$rc"

out=$(bash "$script" push --frobnicate 2>&1)
rc=$?
expect_eq "usage: an unknown option is refused" "1" "$rc"

out=$(bash "$script" --help 2>&1)
rc=$?
expect_eq "usage: --help is exit 0" "0" "$rc"
expect_in "usage: --help names what a pull may touch" "Default/Bookmarks, and nothing else" "$out"

# --- the verdict ------------------------------------------------------------

printf '\n%s passed, %s failed\n' "$pass" "$fail"
((fail == 0))
