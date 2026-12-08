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

cat >"$work/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >>"$STUB_CALLS"
out= url= want_format=0
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
    case ${args[i]} in
        -w) want_format=1 ;;
        -o) out=${args[i + 1]} ;;
        http*) url=${args[i]} ;;
    esac
done
case $url in
    *nope*) exit 22 ;;
esac
if ((want_format)); then
    case $url in
        */releases/latest)
            printf '%s\n' "${url%/releases/latest}/releases/tag/2.0.0"
            ;;
        */one)
            printf '%s\n' "https://downloads.example/stable/one-1.0.0-x86_64.AppImage"
            ;;
        */two)
            printf '%s\n' "https://downloads.example/stable/two-2.0.0-x86_64.AppImage"
            ;;
        *)
            printf '%s\n' "${STUB_FINAL_URL:-https://downloads.example/stable/capy-1.2.3-x86_64.AppImage}"
            ;;
    esac
    exit 0
fi
cat >"$out" <<'APP'
#!/usr/bin/env bash
# An image whose icon is a top-level symlink into the icon theme, like Capy's:
# extracting the glob alone yields the link, not what it points at.
case ${2:-} in
    .DirIcon) ;;
    usr/share/icons/*)
        mkdir -p squashfs-root/usr/share/icons/hicolor/512x512/apps
        printf 'PNG' >squashfs-root/usr/share/icons/hicolor/512x512/apps/app.png
        ;;
    *.png)
        ln -sf usr/share/icons/hicolor/512x512/apps/app.png squashfs-root/app.png
        ;;
esac
exit 0
APP
chmod 0755 "$out"
exit 0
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
        OTTER_APPS_OPT=$work/prefix/opt \
        OTTER_APPS_BIN=$work/prefix/local/bin \
        OTTER_APPS_DESKTOP=$work/prefix/applications \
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
    rm -rf -- "$work/state" "$work/log" "$work/prefix"
    reset_machine
}

# ---------------------------------------------------------------------------
printf '\notter-apps tests\n'

printf '\n catalog\n'
CATALOG=$here/packages.d
check "the shipped catalog parses" run_app list
check "it reports its item count" contains "$work/last.out" "9 items in "
check "every bundle is offered" contains "$work/last.out" "essentials"
check "and the browser shelf" contains "$work/last.out" "browsers"
check "an installed item is recognised" contains "$work/last.out" "pending"
check "1Password is the AUR's signed tarball" contains "$work/last.out" "aur: 1password"
check "Proton VPN is extra's own package" contains "$work/last.out" "repo: proton-vpn-gtk-app"

# The daily set as data: the first boot's list comes from here, not from a
# sentence in another program.
check "defaults prints the daily set" run_app defaults
check "which starts with the Capy app" contains "$work/last.out" "capy"
check "and carries the password manager" contains "$work/last.out" "1password"
check "and the VPN" contains "$work/last.out" "protonvpn"
check "and the three browsers" contains "$work/last.out" "helium"
check "but not what a person opts into" not_contains "$work/last.out" "zed"
check "nor the git tools" not_contains "$work/last.out" "git-tooling"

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
record_before=$(stat -c %y "$work/state/installed/firefox")
check "a second run succeeds" run_app install --bundle essentials --yes
check "and leaves the record it already had" bash -c "[[ \$(stat -c %y '$work/state/installed/firefox') == '$record_before' ]]"
check "with the source still in it" contains "$work/state/installed/firefox" "repo: firefox"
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
printf '\n appimage\n'
wipe_state
ai=$(scratch appimage)
cat >"$ai/capy.toml" <<'EOF'
name = "capy"
title = "Capy"
summary = "The agent app, from its own release channel."
bundles = ["essentials"]
sources = ["appimage"]
appimage_channel = "https://capy.ai/download/linux/x64/appimage"
arch = ["x86_64"]
default = true
EOF
CATALOG=$ai
check "an AppImage installs" run_app install --bundle essentials --yes
check "the file is under /opt by its item name" test -x "$work/prefix/opt/capy/capy.AppImage"
check "the version came from the channel's redirect" bash -c "[[ \$(cat '$work/prefix/opt/capy/version') == 1.2.3 ]]"
check "a stable name leads to it" test -L "$work/prefix/local/bin/capy"
check "the desktop entry names that name" contains "$work/prefix/applications/capy.desktop" "Exec=$work/prefix/local/bin/capy %U"
check "the desktop entry leaks no other app" not_contains "$work/prefix/applications/capy.desktop" "firefox"
check "the desktop entry has the image's icon" contains "$work/prefix/applications/capy.desktop" "Icon=$work/prefix/opt/capy/capy.png"
check "and the icon was extracted from the image" test -r "$work/prefix/opt/capy/capy.png"
check "the run reports the version" contains "$work/last.out" "installed (appimage 1.2.3"

calls_before=$(wc -l <"$STUB_CALLS")
check "the same release again is a no-op" run_app install --bundle essentials --yes
check "and says so" contains "$work/last.out" "already installed; skipped"
tail -n "+$((calls_before + 1))" "$STUB_CALLS" >"$work/new.calls"
check "and downloads nothing" not_contains "$work/new.calls" "curl -fL"

export STUB_FINAL_URL=https://downloads.example/stable/capy-1.3.0-x86_64.AppImage
check "a newer release replaces the file" run_app install --bundle essentials --yes
unset STUB_FINAL_URL
check "the new version is installed" bash -c "[[ \$(cat '$work/prefix/opt/capy/version') == 1.3.0 ]]"
check "and the run says so" contains "$work/last.out" "installed (appimage 1.3.0"

wipe_state
pair=$(scratch two-channels)
cat >"$pair/one.toml" <<'EOF'
name = "one"
title = "One"
summary = "First channel."
bundles = ["scratch"]
sources = ["appimage"]
appimage_channel = "https://downloads.example/one"
arch = ["x86_64"]
EOF
cat >"$pair/two.toml" <<'EOF'
name = "two"
title = "Two"
summary = "Second channel, a different version."
bundles = ["scratch"]
sources = ["appimage"]
appimage_channel = "https://downloads.example/two"
arch = ["x86_64"]
EOF
CATALOG=$pair
check "two channels install" run_app install --bundle scratch --yes
printf '0.9.0\n' >"$work/prefix/opt/one/version"
printf '1.9.0\n' >"$work/prefix/opt/two/version"
check "status runs" run_app status
check "each item keeps its own new version" contains "$work/last.out" "one            0.9.0 installed, 1.0.0 on the channel"
check "and the second its own" contains "$work/last.out" "two            1.9.0 installed, 2.0.0 on the channel"

wipe_state
dead=$(scratch deadchannel)
cat >"$dead/capy.toml" <<'EOF'
name = "capy"
title = "Capy"
summary = "A channel that is not there."
bundles = ["essentials"]
sources = ["appimage", "repo"]
repo_packages = ["capy-pkg"]
appimage_channel = "https://capy.ai/download/linux/x64/nope"
arch = ["x86_64"]
EOF
CATALOG=$dead
check "a dead channel falls through to the next source" run_app install --bundle essentials --yes
check "the fallback installed" contains "$STUB_DIR/installed.pacman" "capy-pkg"
check "and the failure is in the log" contains "$work/log/apps.log" "could not reach the download channel"

wipe_state
two=$(scratch two-sources)
cat >"$two/helium.toml" <<'EOF'
name = "helium"
title = "Helium"
summary = "AUR, with the official AppImage as the fallback."
bundles = ["essentials"]
sources = ["aur", "appimage"]
aur_package = "helium-browser-bin"
appimage_channel = "https://github.com/example/helium/releases/latest"
appimage_asset = "helium-{tag}-x86_64.AppImage"
arch = ["x86_64"]
EOF
CATALOG=$two
printf 'helium-browser-bin\n' >"$STUB_DIR/missing.aur"
check "a failing AUR build falls back to the AppImage" run_app install --bundle essentials --yes
check "the AppImage is there" test -x "$work/prefix/opt/helium/helium.AppImage"
check "the GitHub tag became the version" bash -c "[[ \$(cat '$work/prefix/opt/helium/version') == 2.0.0 ]]"
check "and the run reports it" contains "$work/last.out" "installed (appimage"

wipe_state
printf 'helium-browser-bin\n' >>"$STUB_DIR/installed.pacman"
calls_before=$(wc -l <"$STUB_CALLS")
check "an installed package is not replaced by a fallback" run_app install --bundle essentials --yes
check "and nothing is downloaded for it" not_contains "$STUB_CALLS" "curl -fL"

# The picker needs a terminal; where there is a pty to borrow, drive it the way
# a person would: open a bundle, toggle items by number, go back, install,
# confirm. The selection is asserted from the "Ready to install" list - what the
# person was shown - and against the packages the stubs recorded, so a selection
# that is drawn one way and installed another fails here.
if command -v script >/dev/null 2>&1; then
    printf '\n picker\n'
    wipe_state
    CATALOG=$here/packages.d
    cat >"$work/pick" <<EOF
#!/usr/bin/env bash
export PATH=$work/bin:\$PATH
export OTTER_APPS_LIB=$here/lib/otter-apps
export OTTER_APPS_CATALOG=\${PICK_CATALOG:-$here/packages.d}
export OTTER_APPS_STATE=$work/state
export OTTER_APPS_LOG=$work/log/apps.log
export OTTER_APPS_LOCK=$work/apps.lock
export OTTER_APPS_OPT=$work/prefix/opt
export OTTER_APPS_BIN=$work/prefix/local/bin
export OTTER_APPS_DESKTOP=$work/prefix/applications
export OTTER_APPS_NO_ROOT_CHECK=1
exec $app picker
EOF
    chmod 0755 "$work/pick"

    # A five-item scratch catalog: the numbers these tests type belong to the
    # test, not to a shipping catalog that gains and loses items.
    five=$(scratch five)
    for name in one two three four five; do
        cat >"$five/$name.toml" <<EOF
name = "$name"
title = "Item $name"
summary = "The $name item."
bundles = ["five"]
sources = ["repo"]
repo_packages = ["pkg-$name"]
EOF
    done

    # run_picker <keys>: one session, keys as a printf format ('1\n2\nb...').
    run_picker() {
        wipe_state
        printf '%b' "$1" | PICK_CATALOG=$five script -qec "$work/pick" /dev/null >"$work/last.out" 2>&1
    }

    # shown: the items the picker said it would install, one per line. The pty
    # hands back CRLF, so the carriage returns go before anything is matched.
    shown() {
        tr -d '\r' <"$work/last.out" |
            sed -n '/^==> Ready to install$/,/^Install /p' |
            sed -n 's/^  \([a-z0-9][a-z0-9-]*\) .*/\1/p' | LC_ALL=C sort
    }
    installed() { LC_ALL=C sort "$STUB_DIR/installed.pacman"; }

    run_picker '1\n2\nb\ni\ny\n'
    check "one toggle of five selects one item" test "$(shown)" = "four"
    check "and the bundle line counts it" contains "$work/last.out" "1 of 5 selected"
    check "and the install is that one item" test "$(installed)" = "pkg-four"

    run_picker '1\n2\n1\n4\n1\n5\nb\ni\ny\n'
    check "three toggles select three of five" test "$(shown)" = "$(printf 'four\nthree\ntwo')"
    check "and the install is those three" test "$(installed)" = "$(printf 'pkg-four\npkg-three\npkg-two')"
    check "the installed set is exactly what was shown" \
        test "$(installed)" = "$(shown | sed 's/^/pkg-/')"

    run_picker '1\na\n3\nb\ni\ny\n'
    check "deselecting one after select-all leaves four" test "$(shown)" = "$(printf 'five\nfour\nthree\ntwo')"
    check "and the deselected item stays out" not_contains "$STUB_DIR/installed.pacman" "pkg-one"

    run_picker '1\na\nb\ni\ny\n'
    check "select all still installs all five" test "$(installed)" = "$(printf 'pkg-five\npkg-four\npkg-one\npkg-three\npkg-two')"

    run_picker '1\nn\nb\ni\nq\n'
    check "an empty selection is refused, not installed" contains "$work/last.out" "nothing is selected"
    check "and nothing is installed" test -z "$(installed)"

    # The shipped catalog: the picker opens with the daily set selected - the
    # items a client starts with, which is what `default = true` means - and
    # nothing a person has to opt into.
    wipe_state
    printf 'i\ny\n' | script -qec "$work/pick" /dev/null >"$work/last.out" 2>&1
    check "the picker opens on the daily set" contains "$work/last.out" "essentials   5 of 5 selected"
    check "with the browser shelf too" contains "$work/last.out" "browsers     3 of 3 selected"
    check "and the dev pair left out" contains "$work/last.out" "dev          0 of 2 selected"
    check "the selection was the seven" contains "$work/last.out" "Install 7 application(s)?"
    for pkg in 1password chromium firefox helium-browser-bin proton-vpn-gtk-app slack-desktop; do
        check "installing the daily set: $pkg" contains "$STUB_DIR/installed.pacman" "$pkg"
    done
    check "and nothing a person opts into" not_contains "$STUB_DIR/installed.pacman" "zed"
    check "nor the git tools" not_contains "$STUB_DIR/installed.pacman" "ripgrep"

    # A bundle still adds its own items to what is already selected: `a` in dev
    # is the two the daily set does not carry.
    wipe_state
    printf '3\na\ni\ny\n' | script -qec "$work/pick" /dev/null >"$work/last.out" 2>&1
    check "the picker installs the bundle it was given" contains "$work/last.out" "Ready to install"
    check "and installs all of it" contains "$STUB_DIR/installed.pacman" "ripgrep"
    check "and the editor" contains "$STUB_DIR/installed.pacman" "zed"
    check "on top of the daily set" contains "$work/last.out" "Install 9 application(s)?"
fi

printf '\n'
if ((fail)); then
    printf 'otter-apps tests: %d failed, %d passed\n' "$fail" "$pass"
    exit 1
fi
printf 'otter-apps tests: %d passed\n' "$pass"
