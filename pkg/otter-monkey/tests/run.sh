#!/usr/bin/env bash
# otter-monkey: what every build proves before the package exists.
#
# No root, no network, no pacman, no systemd. Given the downloaded release
# binaries as $1 (monkey), $2 (monkeyd) and $3 (omp) - which check() always
# passes - this also checks their hashes and runs the two that answer --version;
# without them it checks the PKGBUILD, the unit and otter-monkey-setup alone,
# so the file is testable by hand.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
pkgbuild=$here/PKGBUILD
unitfile=$here/monkeyd.service
setup=$here/otter-monkey-setup
monkey_bin=${1:-}
monkeyd_bin=${2:-}
omp_bin=${3:-}
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

pass=0
fail=0

ok() { pass=$((pass + 1)); printf '  ok   %s\n' "$*"; }
bad() { fail=$((fail + 1)); printf '  FAIL %s\n' "$*" >&2; }
check() {
    local what=$1
    shift
    if "$@"; then ok "$what"; else bad "$what"; fi
}
contains() { grep -qF -- "$2" "$1" 2>/dev/null; }
not_contains() { ! grep -qF -- "$2" "$1" 2>/dev/null; }
ncheck() {
    local what=$1
    shift
    if "$@"; then bad "$what (it succeeded)"; else ok "$what"; fi
}
eq() {
    local what=$1 want=$2 got=$3
    if [[ $want == "$got" ]]; then ok "$what"; else bad "$what (want '$want', got '$got')"; fi
}

# ---------------------------------------------------------------------------
printf '\n the PKGBUILD\n'
# Read the pins the way makepkg reads them: the file is assignments above
# build().
mapfile -t pinned < <(bash -c '
    set -u
    . "$1"
    printf "%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n" \
        "${pkgver}" "${_monkey_ver}" "${_monkey_commit}" "${_bun_ver}" "${_omp_ver}" \
        "${options[*]:-}" "${#source[@]}" "$(IFS=,; printf "%s" "${sha256sums[*]}")" "${#sha256sums[@]}"
' _ "$pkgbuild")
pkgver=${pinned[0]:-}
monkey_ver=${pinned[1]:-}
monkey_commit=${pinned[2]:-}
bun_ver=${pinned[3]:-}
omp_ver=${pinned[4]:-}
options=${pinned[5]:-}
source_count=${pinned[6]:-0}
sums_csv=${pinned[7]:-}
sums_count=${pinned[8]:-0}

[[ -n $pkgver ]] && ok "PKGBUILD parses (pkgver $pkgver)" || bad "PKGBUILD does not parse"
eq "pkgver is the pinned Monkey release" "$monkey_ver" "$pkgver"
grep -qE '^[[:space:]]*makedepends=' "$pkgbuild" &&
    bad "PKGBUILD declares makedepends: a compiler here is the bug" ||
    ok "no makedepends"
grep -nE '\b(go build|go install|cargo build|npm (ci|install)|bun build|bun install|make -C|cmake -S)' "$pkgbuild" &&
    bad "PKGBUILD runs a build command" ||
    ok "no build command in the PKGBUILD"
body=$(sed -n '/^build() {/,/^}/p' "$pkgbuild")
eq "build() is empty on purpose" ":" "$(sed -n '2p' <<<"$body" | tr -d '[:space:]')"
grep -qw '!strip' <<<"$options" && ok "options keep !strip" || bad "options drop !strip"
grep -qw '!debug' <<<"$options" && ok "options keep !debug" || bad "options drop !debug"

printf '\n the pins are releases, not branches\n'
grep -qF '_monkey_url="https://github.com/charliemartin0/monkey/releases/download/v${_monkey_ver}"' "$pkgbuild" &&
    ok "the Monkey release URL is versioned by the pinned tag" || bad "the Monkey release URL is not versioned"
grep -qF '"monkey-${pkgver}::${_monkey_url}/monkey"' "$pkgbuild" &&
    ok "monkey comes from the release asset" || bad "monkey source is not the release asset"
grep -qF '"monkeyd-${pkgver}::${_monkey_url}/monkeyd"' "$pkgbuild" &&
    ok "monkeyd comes from the release asset" || bad "monkeyd source is not the release asset"
grep -qE '^_monkey_commit=[0-9a-f]{40}$' "$pkgbuild" &&
    ok "the Monkey commit is pinned ($monkey_commit)" || bad "the Monkey commit is not pinned"
grep -qF 'raw.githubusercontent.com/charliemartin0/monkey/${_monkey_commit}/LICENSE' "$pkgbuild" &&
    ok "the licence is pinned by commit" || bad "the licence is not pinned by commit"
eq "bun pin" "1.4.5" "$bun_ver"
eq "omp pin" "19.6.1" "$omp_ver"
grep -qF '_omp_url="https://github.com/can1357/oh-my-pi/releases/download/v${_omp_ver}"' "$pkgbuild" &&
    ok "the omp release URL is versioned by the pinned tag" || bad "the omp release URL is not versioned"
grep -qF 'omp-${_omp_ver}-linux-x64::${_omp_url}/omp-linux-x64' "$pkgbuild" &&
    ok "omp comes from the versioned oh-my-pi release asset" || bad "omp source is not the versioned release asset"
grep -qF '_bun_url="https://github.com/oven-sh/bun/releases/download/bun-v${_bun_ver}"' "$pkgbuild" &&
    ok "the bun release URL is versioned by the pinned tag" || bad "the bun release URL is not versioned"
grep -qF 'bun-${_bun_ver}-linux-x64.zip::${_bun_url}/bun-linux-x64.zip' "$pkgbuild" &&
    ok "bun comes from the versioned bun release asset" || bad "bun source is not the versioned release asset"
eq "one sha256 per source" "$source_count" "$sums_count"
all64=1
while IFS= read -r sum; do
    [[ $sum =~ ^[0-9a-f]{64}$ ]] || all64=0
done < <(tr ',' '\n' <<<"$sums_csv")
((all64)) && ok "every sha256sum is a pinned 64-hex hash" || bad "a sha256sum is not a 64-hex hash (a placeholder was left?)"

printf '\n the package layout\n'
grep -qF 'install -Dm0755 "$srcdir/monkey-${pkgver}" "$pkgdir/usr/bin/monkey"' "$pkgbuild" &&
    ok "monkey installs to /usr/bin/monkey" || bad "monkey is not installed to /usr/bin/monkey"
grep -qF 'install -Dm0755 "$srcdir/monkeyd-${pkgver}" "$pkgdir/usr/bin/monkeyd"' "$pkgbuild" &&
    ok "monkeyd installs to /usr/bin/monkeyd" || bad "monkeyd is not installed to /usr/bin/monkeyd"
grep -qF '"$pkgdir/usr/lib/systemd/system/monkeyd.service"' "$pkgbuild" &&
    ok "the unit is package-owned in /usr/lib/systemd/system" || bad "the unit is not installed to /usr/lib/systemd/system"
grep -qF '"$pkgdir/usr/bin/otter-monkey-setup"' "$pkgbuild" &&
    ok "otter-monkey-setup is package-owned" || bad "otter-monkey-setup is not installed"
grep -qE 'systemctl[^"]*enable' "$pkgbuild" &&
    bad "the package enables a service in install code: the wizard step owns that" ||
    ok "the package installs the unit disabled"

printf '\n monkeyd.service\n'
unit_get() { sed -n "s/^$1=//p" "$unitfile" | head -n1; }
[[ -f $unitfile ]] || bad "monkeyd.service is missing"
eq "unit description names monkeyd" "Otter Monkey: the Monkey daemon (monkeyd)" "$(unit_get Description)"
wants=$(unit_get Wants)
[[ " $wants " == *" network-online.target "* ]] && ok "Wants names network-online.target" || bad "Wants lacks network-online.target"
[[ " $wants " == *" tailscaled.service "* ]] && ok "Wants names tailscaled.service" || bad "Wants lacks tailscaled.service"
after=$(unit_get After)
[[ " $after " == *" tailscaled.service "* && " $after " == *" network-online.target "* ]] &&
    ok "After orders on network-online.target and tailscaled.service" || bad "After lacks the network ordering"
eq "StartLimitIntervalSec" "300" "$(unit_get StartLimitIntervalSec)"
eq "StartLimitBurst" "12" "$(unit_get StartLimitBurst)"
eq "runs as User=otter" "otter" "$(unit_get User)"
eq "runs as Group=otter" "otter" "$(unit_get Group)"
eq "Restart" "on-failure" "$(unit_get Restart)"
eq "RestartSec" "5" "$(unit_get RestartSec)"
eq "ExecStart" "/usr/bin/monkeyd serve" "$(unit_get ExecStart)"
eq "UMask" "0077" "$(unit_get UMask)"
contains "$unitfile" "Environment=HOME=/home/otter" && ok "HOME is the otter home" || bad "HOME is not set for the service"
contains "$unitfile" "Environment=PATH=/usr/bin:/bin" && ok "PATH carries /usr/bin for bun/omp/git/gh" || bad "PATH is not set for the service"
contains "$unitfile" "ProtectSystem=full" && ok "ProtectSystem=full" || bad "ProtectSystem=full is missing"
for directive in NoNewPrivileges=yes PrivateTmp=yes ProtectKernelTunables=yes ProtectKernelModules=yes \
    ProtectControlGroups=yes RestrictSUIDSGID=yes LockPersonality=yes SystemCallArchitectures=native; do
    contains "$unitfile" "$directive" || bad "hardening missing: $directive"
done
contains "$unitfile" "RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6" &&
    ok "address families leave the local socket and IP networking" || bad "RestrictAddressFamilies is not set"
grep -qE '^MemoryDenyWriteExecute=yes' "$unitfile" &&
    bad "MemoryDenyWriteExecute=yes breaks bun/omp JIT" ||
    ok "no MemoryDenyWriteExecute (bun and omp need JIT pages)"
grep -qE '^ProtectHome=(yes|tmpfs)' "$unitfile" &&
    bad "ProtectHome hides the otter home the daemon's state and credentials live in" ||
    ok "the otter home stays visible"
grep -qE '^User=otter-agent' "$unitfile" && bad "monkeyd runs as the wrong user" || ok "not otter-agent's"
grep -qE '^WantedBy=default\.target' "$unitfile" &&
    bad "WantedBy=default.target is a user unit" ||
    ok "WantedBy=multi-user.target: a system unit"

printf '\n otter-monkey-setup\n'
bash -n "$setup" && ok "otter-monkey-setup parses" || bad "otter-monkey-setup has a syntax error"
contains "$setup" "/.bun/bin/omp" && ok "links omp where monkeyd finds it" || bad "does not link ~/.bun/bin/omp"
contains "$setup" "enable-linger" && ok "enables linger for otter" || bad "does not enable linger"
contains "$setup" "systemctl enable --now" && ok "enables monkeyd.service" || bad "does not enable monkeyd.service"
contains "$setup" "monkey.sock" && bad "otter-monkey-setup unexpectedly touches the socket" || ok "creates no state of its own"

# The setup script against a fake machine: its own home, its own linger dir, and
# loginctl/systemctl/getent stubs in a temporary PATH.
export STUB_DIR=$work/stub
export STUB_CALLS=$work/calls
mkdir -p "$STUB_DIR" "$work/bin" "$work/home"
printf 'otter:x:1001:1001::%s:/bin/bash\n' "$work/home" >"$STUB_DIR/passwd"
: >"$STUB_CALLS"
cat >"$work/bin/loginctl" <<'STUB'
#!/usr/bin/env bash
printf 'loginctl %s\n' "$*" >>"$STUB_CALLS"
[[ -n ${STUB_LOGINCTL_FAIL:-} ]] && exit 1
exit 0
STUB
cat >"$work/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >>"$STUB_CALLS"
[[ ${1:-} == is-active ]] && echo active
exit 0
STUB
cat >"$work/bin/getent" <<'STUB'
#!/usr/bin/env bash
[[ ${1:-} == passwd ]] && cat "$STUB_DIR/passwd"
exit 0
STUB
chmod +x "$work/bin/loginctl" "$work/bin/systemctl" "$work/bin/getent"
cat >"$work/omp" <<'STUB'
#!/usr/bin/env bash
printf 'omp/19.6.1\n'
STUB
cat >"$work/monkeyd" <<'STUB'
#!/usr/bin/env bash
printf 'monkeyd 0.3.0\n'
STUB
chmod +x "$work/omp" "$work/monkeyd"

run_setup() {
    env PATH="$work/bin:/usr/bin:/bin" \
        OTTER_MONKEY_SETUP_ASSUME_ROOT=1 \
        OTTER_MONKEY_LINGER_DIR="$work/linger" \
        OTTER_MONKEY_OMP="$work/omp" \
        OTTER_MONKEY_MONKEYD="$work/monkeyd" \
        "$setup" "$@" >"$work/last.out" 2>&1
}

check "a first run succeeds" run_setup
check "it creates ~otter/.bun/bin/omp" test -L "$work/home/.bun/bin/omp"
check "which points at /usr/bin/omp (here the pinned omp)" test "$(readlink "$work/home/.bun/bin/omp")" = "$work/omp"
check "linger is enabled through loginctl" grep -qxF 'loginctl enable-linger otter' "$STUB_CALLS"
check "the unit is enabled and started" grep -qxF 'systemctl enable --now monkeyd.service' "$STUB_CALLS"
check "the unit is reloaded first" grep -qxF 'systemctl daemon-reload' "$STUB_CALLS"
check "it says what it did" contains "$work/last.out" "monkeyd enabled for otter"
check "no linger file is written when loginctl works" test ! -e "$work/linger/otter"

: >"$STUB_CALLS"
check "a second run is idempotent" run_setup
check "and enables the same unit once more" grep -qxF 'systemctl enable --now monkeyd.service' "$STUB_CALLS"
check "the link is still the pinned omp" test "$(readlink "$work/home/.bun/bin/omp")" = "$work/omp"

: >"$STUB_CALLS"
rm -rf -- "$work/linger"
export STUB_LOGINCTL_FAIL=1
check "without logind the linger flag is written as a file" run_setup
unset STUB_LOGINCTL_FAIL
check "which is how loginctl records it" test -e "$work/linger/otter"
check "and the unit is still enabled" grep -qxF 'systemctl enable --now monkeyd.service' "$STUB_CALLS"

# An existing wrong file is replaced by the link, not appended to.
rm -f -- "$work/home/.bun/bin/omp"
printf 'not a link\n' >"$work/home/.bun/bin/omp"
check "a stale omp file is replaced by the link" run_setup
check "and the result is the pinned omp" test "$(readlink "$work/home/.bun/bin/omp")" = "$work/omp"

# Failures stop before touching anything.
: >"$STUB_DIR/passwd"
ncheck "a missing otter user fails" run_setup
grep -q "does not exist" "$work/last.out" && ok "and names the user" || bad "and does not name the user"
printf 'otter:x:1001:1001::%s:/bin/bash\n' "$work/home" >"$STUB_DIR/passwd"
env PATH="$work/bin:/usr/bin:/bin" OTTER_MONKEY_SETUP_ASSUME_ROOT=1 \
    OTTER_MONKEY_LINGER_DIR="$work/linger" OTTER_MONKEY_OMP="$work/no-omp" \
    OTTER_MONKEY_MONKEYD="$work/monkeyd" "$setup" >"$work/last.out" 2>&1
check "a missing omp fails" test $? -ne 0
env PATH="$work/bin:/usr/bin:/bin" OTTER_MONKEY_SETUP_ASSUME_ROOT=1 \
    OTTER_MONKEY_LINGER_DIR="$work/linger" OTTER_MONKEY_OMP="$work/omp" \
    OTTER_MONKEY_MONKEYD="$work/no-monkeyd" "$setup" >"$work/last.out" 2>&1
check "a missing monkeyd fails" test $? -ne 0

printf '\n the downloaded release binaries\n'
if [[ -z $monkey_bin && -z $monkeyd_bin && -z $omp_bin ]]; then
    ok "no source binaries given: skipped the hash and version checks"
else
    mapfile -t sums < <(tr ',' '\n' <<<"$sums_csv")
    for pair in "monkey:$monkey_bin:${sums[0]:-}" "monkeyd:$monkeyd_bin:${sums[1]:-}" "omp:$omp_bin:${sums[2]:-}"; do
        name=${pair%%:*}
        rest=${pair#*:}
        file=${rest%%:*}
        want=${rest#*:}
        if [[ -z $file ]]; then
            bad "no $name source binary was given"
            continue
        elif [[ ! -f $file ]]; then
            bad "the $name source binary $file does not exist"
            continue
        fi
        actual=$(sha256sum -- "$file" | cut -d' ' -f1)
        [[ $actual == "$want" ]] &&
            ok "$name is the pinned release (${want:0:12}…)" ||
            bad "$name is $actual, not the pinned ${want:0:12}…"
    done
    if [[ -f $monkeyd_bin ]]; then
        run=$(mktemp -d)
        cp -- "$monkeyd_bin" "$run/monkeyd"
        chmod 0755 "$run/monkeyd"
        reported=$("$run/monkeyd" --version 2>/dev/null | head -n1)
        eq "monkeyd --version answers monkeyd $pkgver" "monkeyd $pkgver" "$reported"
        rm -rf -- "$run"
    fi
    if [[ -f $omp_bin ]]; then
        run=$(mktemp -d)
        cp -- "$omp_bin" "$run/omp"
        chmod 0755 "$run/omp"
        reported=$(timeout 20 "$run/omp" --version 2>/dev/null | head -n1)
        eq "omp --version answers omp/$omp_ver" "omp/$omp_ver" "$reported"
        rm -rf -- "$run"
    fi
fi

printf '\n%s passed, %s failed\n' "$pass" "$fail"
((fail == 0))
