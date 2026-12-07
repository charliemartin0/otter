#!/usr/bin/env bash
# otter-apps: the offline tests.
#
# No root, no network and no pacman: every command a source runs is a stub in a
# temporary PATH, which records what it was asked to do. What that proves is the
# part a VM run cannot cheaply repeat on every build - the catalog parse, bundle
# expansion, the skip for what is already installed, the per-item failure, and
# what a failed run leaves behind. The real installs are proven in a VM; see
# docs/apps.md.
#
# PKGBUILD's check() runs this, so a catalog file that does not parse fails the
# ISO build instead of the first boot.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
app=$here/otter-apps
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
not_contains() { ! grep -qF -- "$2" "$1" 2>/dev/null; }

# ---------------------------------------------------------------------------
# The stubs. STUB_DIR holds what the stubs believe about the machine.

export STUB_DIR=$work/stub
export STUB_CALLS=$work/calls
mkdir -p "$STUB_DIR" "$work/bin"
reset_machine() {
    : >"$STUB_CALLS"
    : >"$STUB_DIR/installed.pacman"
    : >"$STUB_DIR/installed.flatpak"
    printf 'core\nextra\nmultilib\n' >"$STUB_DIR/repos"
    rm -f -- "$STUB_DIR/last-pkg" "$STUB_DIR/broken.aur" "$STUB_DIR/missing.aur" "$STUB_DIR/empty.aur"
}
reset_machine

cat >"$work/bin/pacman" <<'STUB'
#!/usr/bin/env bash
printf 'pacman %s\n' "$*" >>"$STUB_CALLS"
cmd=$1
shift
installed=$STUB_DIR/installed.pacman
case $cmd in
    -Qq)
        rc=0
        for p in "$@"; do
            [[ $p == -* ]] && continue
            grep -qxF -- "$p" "$installed" 2>/dev/null || rc=1
        done
        exit $rc
        ;;
    -T)
        rc=0
        for p in "$@"; do
            [[ $p == -* ]] && continue
            if ! grep -qxF -- "$p" "$installed" 2>/dev/null; then
                printf '%s\n' "$p"
                rc=127
            fi
        done
        exit $rc
        ;;
    -Sy) exit 0 ;;
    -S)
        if [[ -n ${STUB_LOCKED:-} ]]; then
            printf 'error: failed to init transaction (unable to lock database)\n' >&2
            printf 'error: could not lock database: File exists\n' >&2
            exit 1
        fi
        for p in "$@"; do
            [[ $p == -* ]] && continue
            case " ${STUB_REPO_FAIL:-} " in
                *" $p "*) exit 1 ;;
            esac
            grep -qxF -- "$p" "$installed" 2>/dev/null || printf '%s\n' "$p" >>"$installed"
        done
        exit 0
        ;;
    -U)
        if [[ -r $STUB_DIR/last-pkg ]]; then
            cat "$STUB_DIR/last-pkg" >>"$installed"
        fi
        exit 0
        ;;
esac
exit 0
STUB

cat >"$work/bin/pacman-conf" <<'STUB'
#!/usr/bin/env bash
[[ ${1:-} == --repo-list ]] && cat "$STUB_DIR/repos"
exit 0
STUB

cat >"$work/bin/flatpak" <<'STUB'
#!/usr/bin/env bash
printf 'flatpak %s\n' "$*" >>"$STUB_CALLS"
case ${1:-} in
    list) cat "$STUB_DIR/installed.flatpak" 2>/dev/null ;;
    install)
        last=${!#}
        grep -qxF -- "$last" "$STUB_DIR/installed.flatpak" 2>/dev/null ||
            printf '%s\n' "$last" >>"$STUB_DIR/installed.flatpak"
        ;;
esac
exit 0
STUB

cat >"$work/bin/git" <<'STUB'
#!/usr/bin/env bash
printf 'git %s\n' "$*" >>"$STUB_CALLS"
[[ ${1:-} == clone ]] || exit 0
url=${*: -2:1}
dir=${*: -1}
pkg=$(basename -- "$url" .git)
if grep -qxF -- "$pkg" "$STUB_DIR/empty.aur" 2>/dev/null; then
    # The AUR serves an empty repository for a name it does not have.
    mkdir -p -- "$dir/.git"
    printf 'warning: You appear to have cloned an empty repository.\n' >&2
    exit 0
fi
if grep -qxF -- "$pkg" "$STUB_DIR/missing.aur" 2>/dev/null; then
    printf "fatal: repository '%s' not found\n" "$url" >&2
    exit 128
fi
mkdir -p -- "$dir"
cat >"$dir/.SRCINFO" <<EOF
pkgbase = $pkg
	arch = x86_64
	depends = gtk3
	makedepends = cmake
EOF
printf 'pkgname=%s\n' "$pkg" >"$dir/PKGBUILD"
exit 0
STUB

cat >"$work/bin/makepkg" <<'STUB'
#!/usr/bin/env bash
printf 'makepkg %s\n' "$*" >>"$STUB_CALLS"
dir=
while (($#)); do
    case $1 in
        --dir) dir=$2; shift 2 ;;
        *) shift ;;
    esac
done
pkg=$(basename -- "${dir:-.}")
if grep -qxF -- "$pkg" "$STUB_DIR/broken.aur" 2>/dev/null; then
    printf '==> ERROR: A failure occurred in build().\n' >&2
    exit 4
fi
printf '%s\n' "$pkg" >"$STUB_DIR/last-pkg"
: >"$dir/$pkg-1-x86_64.pkg.tar.zst"
exit 0
STUB

cat >"$work/bin/runuser" <<'STUB'
#!/usr/bin/env bash
printf 'runuser %s\n' "$*" >>"$STUB_CALLS"
while (($#)); do
    case $1 in
        -u) shift 2 ;;
        --) shift; break ;;
        *) break ;;
    esac
done
exec "$@"
STUB

cat >"$work/bin/useradd" <<'STUB'
#!/usr/bin/env bash
printf 'useradd %s\n' "$*" >>"$STUB_CALLS"
exit 0
STUB

chmod 0755 "$work/bin"/*

# ---------------------------------------------------------------------------
# The environment each run gets. The OTTER_APPS_* seams exist for exactly this:
# a state directory, a log, a lock and a catalog inside the temporary tree.

run_app() {
    PATH=$work/bin:$PATH \
        OTTER_APPS_LIB=$here/lib/otter-apps \
        OTTER_APPS_CATALOG=${CATALOG:-$here/packages.d} \
        OTTER_APPS_STATE=$work/state \
        OTTER_APPS_LOG=$work/log/apps.log \
        OTTER_APPS_LOCK=$work/apps.lock \
        OTTER_APPS_PACMAN_LOCK=$work/pacman.lck \
        OTTER_APPS_NO_ROOT_CHECK=1 \
        "$app" "$@" >"$work/last.out" 2>&1
}

# scratch <name>: a catalog directory in the temporary tree; the caller sets
# CATALOG to what it printed.
scratch() {
    local dir=$work/catalog-$1
    mkdir -p -- "$dir"
    printf '%s' "$dir"
}

wipe_state() {
    rm -rf -- "$work/state" "$work/log"
    reset_machine
}

# ---------------------------------------------------------------------------
printf '\notter-apps tests\n'

printf '\n catalog\n'
CATALOG=$here/packages.d
check "the shipped catalog parses" run_app list
check "it reports its item count" contains "$work/last.out" "12 items in "
check "every bundle is offered" contains "$work/last.out" "essentials"
check "an installed item is recognised" contains "$work/last.out" "pending"

bad=$(scratch bad-field)
cat >"$bad/typo.toml" <<'EOF'
name = "typo"
title = "Typo"
summary = "A field the parser does not know."
bundles = ["dev"]
sources = ["repo"]
repo_packages = ["typo"]
unknown_field = "x"
EOF
CATALOG=$bad
ncheck "an unknown field fails the catalog" run_app list
check "and the failure names the file" contains "$work/last.out" "bad-field/typo.toml"

bad=$(scratch bad-source)
cat >"$bad/item.toml" <<'EOF'
name = "item"
title = "Item"
summary = "A source that does not exist."
bundles = ["dev"]
sources = ["snap"]
EOF
CATALOG=$bad
ncheck "an unknown source fails the catalog" run_app list
check "and names the source" contains "$work/last.out" "snap"

bad=$(scratch missing-field)
cat >"$bad/item.toml" <<'EOF'
name = "item"
title = "Item"
summary = "A repo item with no packages."
bundles = ["dev"]
sources = ["repo"]
EOF
CATALOG=$bad
ncheck "a source without its field fails the catalog" run_app list
check "and says which field" contains "$work/last.out" "repo_packages"

printf '\n install\n'
wipe_state
CATALOG=$here/packages.d
check "essentials installs" run_app install --bundle essentials --yes
check "firefox came from a repository" contains "$STUB_CALLS" "pacman -S --needed --noconfirm -- firefox"
check "slack was cloned from the AUR" contains "$STUB_CALLS" "git clone --quiet --depth 1 https://aur.archlinux.org/slack-desktop.git"
check "slack's dependencies were installed first" contains "$STUB_CALLS" "pacman -S --needed --noconfirm -- gtk3"
check "the build ran as the unprivileged account" contains "$STUB_CALLS" "runuser -u otter-apps-builder"
check "and the result was installed" contains "$STUB_CALLS" "pacman -U --noconfirm --needed --"
check "the run reports what it did" contains "$work/last.out" "installed (aur: slack-desktop"
check "the log holds the commands" contains "$work/log/apps.log" "pacman -S --needed --noconfirm -- firefox"

calls_before=$(wc -l <"$STUB_CALLS")
check "a second run succeeds" run_app install --bundle essentials --yes
check "and skips what is here" contains "$work/last.out" "already installed; skipped"
tail -n "+$((calls_before + 1))" "$STUB_CALLS" >"$work/new.calls"
check "and runs no install command" not_contains "$work/new.calls" "pacman -S --needed --noconfirm -- firefox"
check "and rebuilds nothing" not_contains "$work/new.calls" "makepkg"

printf '\n failure isolation\n'
wipe_state
printf 'broken-pkg\n' >"$STUB_DIR/broken.aur"
printf 'ghost-pkg\n' >"$STUB_DIR/missing.aur"
bad=$(scratch isolate)
cat >"$bad/alpha.toml" <<'EOF'
name = "alpha"
title = "Alpha"
summary = "Installs, and must still install when its neighbour fails."
bundles = ["scratch"]
sources = ["repo"]
repo_packages = ["alpha-pkg"]
EOF
cat >"$bad/broken.toml" <<'EOF'
name = "broken"
title = "Broken"
summary = "A build that fails."
bundles = ["scratch"]
sources = ["aur"]
aur_package = "broken-pkg"
EOF
cat >"$bad/ghost.toml" <<'EOF'
name = "ghost"
title = "Ghost"
summary = "A package the AUR does not have."
bundles = ["scratch"]
sources = ["aur"]
aur_package = "ghost-pkg"
EOF
CATALOG=$bad
ncheck "the run fails when an item fails" run_app install --bundle scratch --yes
check "alpha still installed" contains "$STUB_DIR/installed.pacman" "alpha-pkg"
check "the build failure is on screen" contains "$work/last.out" "did not build"
check "the missing package is on screen" contains "$work/last.out" "the AUR has no package"
check "the log path is printed" contains "$work/last.out" "$work/log/apps.log"
check "the failure is recorded" test -r "$work/state/failed/broken"
check "and so is the other one" test -r "$work/state/failed/ghost"
check "the success is recorded" test -r "$work/state/installed/alpha"
check "the reason is in the record" contains "$work/state/failed/broken" "did not build"

printf '\n status\n'
CATALOG=$bad
ncheck "status exits non-zero after a failure" run_app status
check "status names the most recent failure" contains "$work/last.out" "the AUR has no package named ghost-pkg"
check "status names the item that failed" contains "$work/last.out" "ghost"
check "status counts what is installed" contains "$work/last.out" "1 of 3"


wipe_state
printf 'empty-pkg\n' >"$STUB_DIR/empty.aur"
empty=$(scratch empty)
cat >"$empty/item.toml" <<'EOF'
name = "item"
title = "Item"
summary = "A name the AUR does not have: its clone is an empty repository."
bundles = ["scratch"]
sources = ["aur"]
aur_package = "empty-pkg"
EOF
CATALOG=$empty
ncheck "an AUR name that does not exist fails" run_app install --bundle scratch --yes
check "and says the AUR has no such package" contains "$work/last.out" "the AUR has no package named empty-pkg"

printf '\n fallback and prerequisites\n'
wipe_state
fb=$(scratch fallback)
cat >"$fb/two.toml" <<'EOF'
name = "two"
title = "Two"
summary = "A repository source that fails, and a flatpak that does not."
bundles = ["scratch"]
sources = ["repo", "flatpak"]
repo_packages = ["two-pkg"]
flatpak_app = "org.example.Two"
EOF
CATALOG=$fb
STUB_REPO_FAIL=two-pkg check "the second source takes over" run_app install --bundle scratch --yes
check "the flatpak was installed" contains "$STUB_DIR/installed.flatpak" "org.example.Two"
check "the fallback is on screen" contains "$work/last.out" "flatpak: org.example.Two"

wipe_state
ml=$(scratch multilib)
cat >"$ml/steam.toml" <<'EOF'
name = "steam"
title = "Steam"
summary = "Needs multilib."
bundles = ["games"]
sources = ["repo"]
repo_packages = ["steam"]
requires = ["multilib"]
arch = ["x86_64"]
EOF
printf 'core\nextra\n' >"$STUB_DIR/repos"
CATALOG=$ml
ncheck "steam without multilib fails" run_app install --bundle games --yes
check "and says which repository" contains "$work/last.out" "multilib"
check "and attempts nothing from it" not_contains "$STUB_CALLS" "pacman -S --needed --noconfirm -- steam"

wipe_state
ar=$(scratch arch)
cat >"$ar/other.toml" <<'EOF'
name = "other"
title = "Other"
summary = "A build for another architecture."
bundles = ["dev"]
sources = ["repo"]
repo_packages = ["other-pkg"]
arch = ["aarch64"]
EOF
CATALOG=$ar
check "an item for another architecture is skipped" run_app install --bundle dev --yes
check "and the run still succeeds" contains "$work/last.out" "not published for"
check "and nothing was installed" not_contains "$STUB_CALLS" "pacman -S --needed --noconfirm -- other-pkg"

printf '\n interrupted runs\n'
wipe_state
printf 'stale' >"$work/pacman.lck"
CATALOG=$here/packages.d
check "a stale pacman lock does not wedge the run" run_app install zed --yes
check "it was cleared and said so" contains "$work/last.out" "clearing pacman's database lock"
check "the lock is gone" test ! -e "$work/pacman.lck"
check "and the item installed" contains "$STUB_DIR/installed.pacman" "zed"

wipe_state
CATALOG=$here/packages.d
export STUB_LOCKED=1
ncheck "a lock that is really held fails the item" run_app install zed --yes
unset STUB_LOCKED
check "and the reason names the lock" contains "$work/last.out" "database is locked"

# The picker needs a terminal; where there is a pty to borrow, drive it the way
# a person would: open a bundle, select all of it, install, confirm.
if command -v script >/dev/null 2>&1; then
    printf '\n picker\n'
    wipe_state
    CATALOG=$here/packages.d
    cat >"$work/pick" <<EOF
#!/usr/bin/env bash
export PATH=$work/bin:\$PATH
export OTTER_APPS_LIB=$here/lib/otter-apps
export OTTER_APPS_CATALOG=$here/packages.d
export OTTER_APPS_STATE=$work/state
export OTTER_APPS_LOG=$work/log/apps.log
export OTTER_APPS_LOCK=$work/apps.lock
export OTTER_APPS_NO_ROOT_CHECK=1
exec $app picker
EOF
    chmod 0755 "$work/pick"
    printf '2\na\ni\ny\n' | script -qec "$work/pick" /dev/null >"$work/last.out" 2>&1
    check "the picker installs the bundle it was given" contains "$work/last.out" "Ready to install"
    check "and installs all of it" contains "$STUB_DIR/installed.pacman" "ripgrep"
    check "and the editor" contains "$STUB_DIR/installed.pacman" "zed"
fi

printf '\n'
if ((fail)); then
    printf 'otter-apps tests: %d failed, %d passed\n' "$fail" "$pass"
    exit 1
fi
printf 'otter-apps tests: %d passed\n' "$pass"
