# shellcheck shell=bash
# otter-apps: what each source actually does.
#
# Three shapes, one interface. `source_installed <kind>` asks the system, never a
# state file: a package removed with pacman is pending again, and a package the
# catalog calls installed because it has a marker is a claim, not a fact.
#
# AUR builds run as an unprivileged account, because makepkg refuses to build as
# root and an AUR helper needs root for its own pacman step. That is why the
# picker asks for sudo for everything *except* the build: the split here is
# `pacman -S` as root for the dependencies, `makepkg` as otter-apps-builder, and
# `pacman -U` as root for the result.

BUILDER=${OTTER_APPS_BUILDER:-otter-apps-builder}
PACMAN_LOCK=${OTTER_APPS_PACMAN_LOCK:-/var/lib/pacman/db.lck}
BUILD_HOME=$STATE/builder
AUR_RPC=https://aur.archlinux.org

# ---------------------------------------------------------------------------
# repo: a pacman package, from an official repository or from [otter].

repo_packages() { printf '%s\n' "${ITEM_REPO[$1]}" | sed '/^$/d'; }

# pacman_lock_clear: an interrupted run - a first boot that lost power, a VM that
# was killed, a person who pressed Ctrl-C - leaves pacman's database lock behind,
# and every later install then fails with "unable to lock database": a message
# about a concurrent package manager when the truth is that the last run never
# finished. No pacman owns the lock if no pacman is running.
pacman_lock_clear() {
    [[ -e $PACMAN_LOCK ]] || return 0
    pgrep -x pacman >/dev/null 2>&1 && return 0
    note "clearing pacman's database lock, left behind by an interrupted run"
    log "removing the stale $PACMAN_LOCK (no pacman is running)"
    rm -f -- "$PACMAN_LOCK" 2>/dev/null || true
}

# pacman_reason <offset> <packages>: what pacman actually said, in one line. The
# generic "is it in a repository this machine has?" is wrong for a lock, and a
# wrong reason costs more than no reason.
pacman_reason() {
    local offset=$1 packages=$2
    if log_has_since "$offset" "unable to lock database"; then
        printf "%s" "pacman's database is locked: another package manager is running, or a stale $PACMAN_LOCK is left over"
    elif log_has_since "$offset" "target not found"; then
        printf '%s' "pacman has no package called $packages in an enabled repository"
    elif log_has_since "$offset" "invalid or corrupted package"; then
        printf '%s' "a package signature could not be verified for $packages"
    else
        printf '%s' "pacman could not install $packages (its output is in the log)"
    fi
}

repo_installed() {
    local name=$1
    local -a packages=()
    mapfile -t packages < <(repo_packages "$name")
    ((${#packages[@]})) || return 1
    pacman -Qq -- "${packages[@]}" >/dev/null 2>&1
}

repo_install() {
    local name=$1 repo
    local -a packages=()
    mapfile -t packages < <(repo_packages "$name")

    while IFS= read -r repo; do
        [[ -n $repo ]] || continue
        if ! pacman-conf --repo-list 2>/dev/null | grep -qxF "$repo"; then
            FAIL_REASON="needs the '$repo' repository, which is not enabled in /etc/pacman.conf (see docs/apps.md)"
            return 1
        fi
    done < <(printf '%s\n' "${ITEM_REQUIRES[$name]}")

    local offset
    offset=$(log_bytes)

    # --needed is what makes a second run a no-op: pacman skips what it already
    # has, so this command is idempotent by itself.
    if logged pacman -S --needed --noconfirm -- "${packages[@]}"; then
        ITEM_DETAIL="repo: ${packages[*]}"
        return 0
    fi

    # The database a fresh install carries can be older than the mirror. One
    # refresh, then the same command again: a repository that has the package is
    # worth a retry, and a package that is genuinely gone still fails, with
    # pacman's own words in the log.
    log "repo: refreshing the database and retrying ${packages[*]}"
    logged pacman -Sy --noconfirm || true
    if logged pacman -S --needed --noconfirm -- "${packages[@]}"; then
        ITEM_DETAIL="repo: ${packages[*]}"
        return 0
    fi
    FAIL_REASON=$(pacman_reason "$offset" "${packages[*]}")
    return 1
}

# ---------------------------------------------------------------------------
# aur: built from the AUR's git tree by makepkg, as an unprivileged account.

aur_installed() {
    local name=$1 package=${ITEM_AUR[$1]:-}
    [[ -n $package ]] || return 1
    pacman -Qq -- "$package" >/dev/null 2>&1
}

ensure_builder() {
    getent passwd "$BUILDER" >/dev/null && return 0
    log "creating the build account $BUILDER in $BUILD_HOME"
    install -d -m 0755 -- "$STATE" || return 1
    useradd --create-home --home-dir "$BUILD_HOME" --shell /usr/bin/bash "$BUILDER" >>"$LOG" 2>&1
}

# aur_deps <srcinfo> <field...>: the dependency names, without version
# constraints, that the field lists carry.
aur_deps() {
    local srcinfo=$1 field
    shift
    local -a fields=("$@")
    for field in "${fields[@]}"; do
        awk -F' = ' -v want="$field" '
            { key = $1; gsub(/^[ \t]+/, "", key) }
            key == want { name = $2; sub(/[<>=].*/, "", name); print name }
        ' "$srcinfo"
    done | sed '/^$/d' | LC_ALL=C sort -u
}

aur_install() {
    local name=$1 package=${ITEM_AUR[$1]:-} src arch
    local -a depends=() makedepends=() missing=() artifacts=()

    [[ -n $package ]] || {
        FAIL_REASON="the catalog names no AUR package for $name"
        return 1
    }

    # base-devel is makepkg's own toolchain and git fetches the tree; both are
    # prerequisites of any AUR build, not of this item.
    local offset
    offset=$(log_bytes)
    if ! logged pacman -S --needed --noconfirm --asdeps base-devel git; then
        FAIL_REASON=$(pacman_reason "$offset" "base-devel, git")
        return 1
    fi
    if ! ensure_builder; then
        FAIL_REASON="could not create the unprivileged build account $BUILDER"
        return 1
    fi

    # Always from a fresh tree: a stale clone is a stale PKGBUILD, and the point
    # of re-running is to install what the AUR serves now.
    src=$STATE/build/$package
    rm -rf -- "$src"
    if ! logged git clone --quiet --depth 1 "$AUR_RPC/$package.git" "$src"; then
        FAIL_REASON="the AUR has no package named $package"
        return 1
    fi
    # An AUR name that does not exist does not fail the clone: the AUR serves an
    # empty repository and git says so on stderr. That is a typo in the catalog or
    # a package the AUR dropped, and it should read that way.
    if [[ ! -r $src/.SRCINFO ]]; then
        if find "$src" -mindepth 1 -maxdepth 1 ! -name .git | grep -q .; then
            FAIL_REASON="$package has files but no .SRCINFO, so its dependencies cannot be read"
        else
            FAIL_REASON="the AUR has no package named $package (its repository is empty)"
        fi
        return 1
    fi

    mapfile -t depends < <(aur_deps "$src/.SRCINFO" depends)
    mapfile -t makedepends < <(aur_deps "$src/.SRCINFO" makedepends)
    mapfile -t missing < <(awk -F' = ' '$1 == "arch" { print $2 }' "$src/.SRCINFO" | LC_ALL=C sort -u)

    if ((${#missing[@]})) && ! printf '%s\n' "${missing[@]}" | grep -qxF "$(uname -m)"; then
        FAIL_REASON="$package builds for ${missing[*]}, and this machine is $(uname -m)"
        return 1
    fi

    # Runtime dependencies first, from the repositories: an AUR dependency the
    # repository does not carry is a real gap, and pacman's refusal names it.
    offset=$(log_bytes)
    if ((${#depends[@]})) && ! logged pacman -S --needed --noconfirm -- "${depends[@]}"; then
        FAIL_REASON="$package needs ${depends[*]}: $(pacman_reason "$offset" "${depends[*]}")"
        return 1
    fi
    if ((${#makedepends[@]})) &&
        ! logged pacman -S --needed --noconfirm --asdeps -- "${makedepends[@]}"; then
        FAIL_REASON="$package needs ${makedepends[*]} to build: $(pacman_reason "$offset" "${makedepends[*]}")"
        return 1
    fi

    chown -R "$BUILDER" -- "$src" 2>/dev/null || true

    # --nodeps: the dependencies above are installed; makepkg's own resolver
    # would need root to install anything it found missing. --force: a re-run
    # must produce the package, not reuse a previous build directory.
    if ! logged runuser -u "$BUILDER" -- env HOME="$BUILD_HOME" \
        makepkg --dir "$src" --force --nodeps --noconfirm; then
        FAIL_REASON="the AUR package $package did not build (makepkg's output is in the log)"
        return 1
    fi

    mapfile -t artifacts < <(find "$src" -maxdepth 1 -name '*.pkg.tar.zst' -type f | LC_ALL=C sort)
    ((${#artifacts[@]})) ||
        {
            FAIL_REASON="$package built without leaving a package file"
            return 1
        }
    if ! logged pacman -U --noconfirm --needed -- "${artifacts[@]}"; then
        FAIL_REASON="the package $package built but pacman refused to install it"
        return 1
    fi

    ITEM_DETAIL="aur: $package"
    return 0
}

# ---------------------------------------------------------------------------
# flatpak: Flathub, added if the machine has never had it.

flatpak_installed() {
    local app=${ITEM_FLATPAK[$1]:-}
    [[ -n $app ]] || return 1
    command -v flatpak >/dev/null 2>&1 || return 1
    flatpak list --app --columns=application 2>/dev/null | grep -qxF "$app"
}

flatpak_install() {
    local name=$1 app=${ITEM_FLATPAK[$1]:-}
    [[ -n $app ]] || {
        FAIL_REASON="the catalog names no flatpak application for $name"
        return 1
    }

    if ! command -v flatpak >/dev/null 2>&1; then
        if ! logged pacman -S --needed --noconfirm -- flatpak; then
            FAIL_REASON="could not install flatpak, which this item needs"
            return 1
        fi
    fi
    if ! logged flatpak remote-add --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo; then
        FAIL_REASON="could not add the flathub remote (see the log)"
        return 1
    fi
    # -y and --noninteractive: an unanswered prompt on a headless first boot is
    # a hang, not a question.
    if ! logged flatpak install -y --noninteractive flathub "$app"; then
        FAIL_REASON="flatpak could not install $app from flathub"
        return 1
    fi
    ITEM_DETAIL="flatpak: $app"
    return 0
}

# ---------------------------------------------------------------------------
# The one interface the pass uses.

# item_supported <name>: a catalog item may name the architectures it exists
# for; a machine of another one is told so instead of watching a build fail.
item_supported() {
    local name=$1 machine
    local -a archs=()
    mapfile -t archs < <(printf '%s\n' "${ITEM_ARCH[$name]}" | sed '/^$/d')
    ((${#archs[@]})) || return 0
    machine=$(uname -m)
    printf '%s\n' "${archs[@]}" | grep -qxF "$machine"
}

source_installed() {
    local kind=$1 name=$2
    case $kind in
        repo) repo_installed "$name" ;;
        aur) aur_installed "$name" ;;
        flatpak) flatpak_installed "$name" ;;
        *) return 1 ;;
    esac
}

source_install() {
    local kind=$1 name=$2
    case $kind in
        repo) repo_install "$name" ;;
        aur) aur_install "$name" ;;
        flatpak) flatpak_install "$name" ;;
        *)
            FAIL_REASON="the catalog names the source '$kind', and this program does not have it"
            return 1
            ;;
    esac
}

# item_installed <name>: 0 when the system already has the item, whichever of its
# sources put it there. Sets ITEM_INSTALLED_SOURCE.
item_installed() {
    local name=$1 kind
    ITEM_INSTALLED_SOURCE=
    while IFS= read -r kind; do
        [[ -n $kind ]] || continue
        if source_installed "$kind" "$name"; then
            ITEM_INSTALLED_SOURCE=$kind
            return 0
        fi
    done < <(printf '%s\n' "${ITEM_SOURCES[$name]}")
    return 1
}

# install_item <name>: the sources in the catalog's order, the first that works
# winning, every failure kept in the log. Sets ITEM_DETAIL on success and
# FAIL_REASON (the last source's reason) on failure.
install_item() {
    local name=$1 kind last= tried=0
    local -a kinds=()

    if ! item_supported "$name"; then
        FAIL_REASON="$name is not published for $(uname -m)"
        return 1
    fi

    mapfile -t kinds < <(printf '%s\n' "${ITEM_SOURCES[$name]}" | sed '/^$/d')
    for kind in "${kinds[@]}"; do
        tried=$((tried + 1))
        log "source $kind: $name"
        FAIL_REASON=
        if source_install "$kind" "$name"; then
            record_installed "$name" "$kind" "$ITEM_DETAIL"
            return 0
        fi
        last=$FAIL_REASON
        log "source $kind failed for $name: $FAIL_REASON"
        if ((tried < ${#kinds[@]})); then
            note "$kind failed: $last"
            note "trying the next source the catalog names"
        fi
    done

    FAIL_REASON=$last
    return 1
}
