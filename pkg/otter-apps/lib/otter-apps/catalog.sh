# shellcheck shell=bash
# otter-apps: the catalog, and the state one run leaves for the next.
#
# The catalog is data - packages.d/*.toml, one file per item - so adding an
# application is a file and not a patch to this program. The parser below reads
# the subset of TOML a catalog needs: `key = "string"`, `key = ["a", "b"]`
# (either on one line or one element per line), `#` comments, and nothing else.
# A key it does not know is an error, because a typo in a catalog must be caught
# by the build or by the first read, never by a silently missing field.
#
# On a machine the shipped catalog is /usr/share/otter/apps/packages.d and
# /etc/otter/apps.d adds to it (same file name = override). OTTER_APPS_CATALOG
# replaces both, which is how the tests and a scratch catalog are run.

CATALOG_SYSTEM=/usr/share/otter/apps/packages.d
CATALOG_LOCAL=/etc/otter/apps.d
STATE=${OTTER_APPS_STATE:-/var/lib/otter/apps}

# Bundles that exist get this order; a bundle a future catalog introduces is
# appended alphabetically, so a new group needs no change here. `dev` is last
# because it is currently one item's group (the editor and the git tools a person
# opts into); the picker shows the daily set first.
BUNDLE_ORDER=(essentials browsers dev)

declare -A ITEM_TITLE=() ITEM_SUMMARY=() ITEM_BUNDLES=() ITEM_SOURCES=()
declare -A ITEM_REPO=() ITEM_AUR=() ITEM_FLATPAK=()
declare -A ITEM_CHANNEL=() ITEM_ASSET=()
declare -A ITEM_ARCH=() ITEM_REQUIRES=() ITEM_DEFAULT=() ITEM_FILE=()
declare -A BUNDLE_ITEMS=()
ITEMS=()
BUNDLES=()

declare -A SELECTED=()

catalog_dirs() {
    local -a dirs=()
    if [[ -n ${OTTER_APPS_CATALOG:-} ]]; then
        IFS=: read -r -a dirs <<<"$OTTER_APPS_CATALOG"
        printf '%s\n' "${dirs[@]}"
        return 0
    fi
    printf '%s\n' "$CATALOG_SYSTEM" "$CATALOG_LOCAL"
}

catalog_error() {
    local file=$1 line=$2
    shift 2
    die "catalog: $file${line:+:$line}: $*"
}

# toml_strip_comment <line> -> the line without a trailing `#` comment, leaving
# a `#` inside a quoted string alone.
toml_strip_comment() {
    local s=$1 out= quote= i c
    for ((i = 0; i < ${#s}; i++)); do
        c=${s:i:1}
        if [[ -n $quote ]]; then
            out+=$c
            [[ $c == "$quote" ]] && quote=
            continue
        fi
        case $c in
            '"' | "'") quote=$c; out+=$c ;;
            '#') break ;;
            *) out+=$c ;;
        esac
    done
    printf '%s' "$out"
}

toml_trim() {
    local s=$1
    s=${s#"${s%%[![:space:]]*}"}
    s=${s%"${s##*[![:space:]]}"}
    printf '%s' "$s"
}

# toml_list <"[ \"a\", \"b\" ]"> -> one element per line
toml_list() {
    local s=$1 element= quote= i c started=0
    for ((i = 0; i < ${#s}; i++)); do
        c=${s:i:1}
        if [[ -n $quote ]]; then
            if [[ $c == "$quote" ]]; then quote=; else element+=$c; fi
            continue
        fi
        case $c in
            '[' | ']')
                ;;
            ',')
                if ((started)); then printf '%s\n' "$(toml_trim "$element")"; fi
                element=
                started=0
                ;;
            '"' | "'")
                quote=$c
                started=1
                ;;
            [[:space:]])
                ;;
            *)
                element+=$c
                started=1
                ;;
        esac
    done
    if ((started)); then printf '%s\n' "$(toml_trim "$element")"; fi
}

# toml_read <file>: sets PARSED[key] for every key, arrays newline-joined.
declare -A PARSED=()
toml_read() {
    local file=$1 line text key value pending_key= pending= line_no=0 in_array=0
    PARSED=()

    while IFS= read -r line || [[ -n $line ]]; do
        line_no=$((line_no + 1))
        text=$(toml_trim "$(toml_strip_comment "$line")")

        if ((in_array)); then
            pending+=" $text"
            if [[ $text == *']'* ]]; then
                in_array=0
                PARSED[$pending_key]=$(toml_list "$pending")
                pending=
            fi
            continue
        fi

        [[ -n $text ]] || continue

        if [[ $text =~ ^([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
            key=${BASH_REMATCH[1]}
            value=$(toml_trim "${BASH_REMATCH[2]}")
        else
            catalog_error "$file" "$line_no" "expected 'key = value', found '$text'"
        fi

        if [[ $value == '['* ]]; then
            if [[ $value == *']'* ]]; then
                PARSED[$key]=$(toml_list "$value")
            else
                in_array=1
                pending_key=$key
                pending=$value
            fi
        elif [[ $value == '"'* || $value == "'"* ]]; then
            value=${value#[\"\']}
            value=${value%[\"\']}
            PARSED[$key]=$value
        elif [[ -z $value ]]; then
            catalog_error "$file" "$line_no" "'$key' has no value"
        else
            PARSED[$key]=$value
        fi
    done <"$file"

    if ((in_array)); then
        catalog_error "$file" "$line_no" "the array '$pending_key' is never closed"
    fi
}

declare -A KNOWN_FIELDS=(
    [name]=1 [title]=1 [summary]=1 [bundles]=1 [sources]=1
    [repo_packages]=1 [aur_package]=1 [flatpak_app]=1
    [appimage_channel]=1 [appimage_asset]=1
    [arch]=1 [requires]=1 [default]=1
)

catalog_commit() {
    local file=$1 name title summary field kind
    local -a bundles=() sources=() archs=() requires=() packages=()

    for field in "${!PARSED[@]}"; do
        [[ -n ${KNOWN_FIELDS[$field]:-} ]] ||
            catalog_error "$file" "" "'$field' is not a catalog field (see docs/apps.md)"
    done

    name=${PARSED[name]:-}
    [[ -n $name ]] || catalog_error "$file" "" "every item needs a name"
    [[ $name =~ ^[a-z0-9][a-z0-9-]*$ ]] ||
        catalog_error "$file" "" "the name '$name' must be lower-case letters, digits and dashes"

    title=${PARSED[title]:-}
    [[ -n $title ]] || catalog_error "$file" "" "'$name' needs a title (what the picker shows)"
    summary=${PARSED[summary]:-}
    [[ -n $summary ]] || catalog_error "$file" "" "'$name' needs a summary (one line, why someone wants it)"

    mapfile -t bundles < <(printf '%s\n' "${PARSED[bundles]:-}" | sed '/^$/d')
    ((${#bundles[@]})) || catalog_error "$file" "" "'$name' needs at least one bundle"
    for field in "${bundles[@]}"; do
        [[ -n $field ]] || catalog_error "$file" "" "'$name' has an empty entry in bundles"
    done

    mapfile -t sources < <(printf '%s\n' "${PARSED[sources]:-}" | sed '/^$/d')
    ((${#sources[@]})) || catalog_error "$file" "" "'$name' needs at least one source"
    for kind in "${sources[@]}"; do
        case $kind in
            repo | aur | flatpak | appimage) ;;
            *) catalog_error "$file" "" "'$name' names the source '$kind'; sources are repo, aur, flatpak, appimage" ;;
        esac
        case $kind in
            repo)
                mapfile -t packages < <(printf '%s\n' "${PARSED[repo_packages]:-}" | sed '/^$/d')
                ((${#packages[@]})) ||
                    catalog_error "$file" "" "'$name' is a repo item, so it needs repo_packages"
                ;;
            aur)
                [[ -n ${PARSED[aur_package]:-} ]] ||
                    catalog_error "$file" "" "'$name' is an aur item, so it needs aur_package"
                ;;
            flatpak)
                [[ -n ${PARSED[flatpak_app]:-} ]] ||
                    catalog_error "$file" "" "'$name' is a flatpak item, so it needs flatpak_app"
                ;;
            appimage)
                [[ -n ${PARSED[appimage_channel]:-} ]] ||
                    catalog_error "$file" "" "'$name' is an appimage item, so it needs appimage_channel"
                ;;
        esac
    done

    mapfile -t archs < <(printf '%s\n' "${PARSED[arch]:-}" | sed '/^$/d')
    for kind in "${archs[@]}"; do
        [[ -n $kind ]] || catalog_error "$file" "" "'$name' has an empty entry in arch"
    done
    mapfile -t requires < <(printf '%s\n' "${PARSED[requires]:-}" | sed '/^$/d')
    for kind in "${requires[@]}"; do
        [[ -n $kind ]] || catalog_error "$file" "" "'$name' has an empty entry in requires"
    done

    case ${PARSED[default]:-no} in
        yes | no | true | false) ;;
        *) catalog_error "$file" "" "'$name' default is '${PARSED[default]}'; use yes or no" ;;
    esac

    if [[ -z ${ITEM_TITLE[$name]:-} ]]; then
        ITEMS+=("$name")
    fi

    ITEM_TITLE[$name]=$title
    ITEM_SUMMARY[$name]=$summary
    ITEM_BUNDLES[$name]=$(printf '%s\n' "${bundles[@]}")
    ITEM_SOURCES[$name]=$(printf '%s\n' "${sources[@]}")
    ITEM_REPO[$name]=${PARSED[repo_packages]:-}
    ITEM_AUR[$name]=${PARSED[aur_package]:-}
    ITEM_FLATPAK[$name]=${PARSED[flatpak_app]:-}
    ITEM_CHANNEL[$name]=${PARSED[appimage_channel]:-}
    ITEM_ASSET[$name]=${PARSED[appimage_asset]:-}
    ITEM_ARCH[$name]=$(printf '%s\n' "${archs[@]}")
    ITEM_REQUIRES[$name]=$(printf '%s\n' "${requires[@]}")
    case ${PARSED[default]:-no} in
        yes | true) ITEM_DEFAULT[$name]=yes ;;
        *) ITEM_DEFAULT[$name]=no ;;
    esac
    ITEM_FILE[$name]=$file
}

catalog_bundles() {
    local -A seen=()
    local item bundle
    local -a rest=()
    BUNDLES=()
    for item in "${ITEMS[@]}"; do
        while IFS= read -r bundle; do
            [[ -n $bundle ]] || continue
            seen[$bundle]=1
            BUNDLE_ITEMS[$bundle]+="$item"$'\n'
        done < <(printf '%s\n' "${ITEM_BUNDLES[$item]}")
    done
    for bundle in "${BUNDLE_ORDER[@]}"; do
        [[ -n ${seen[$bundle]:-} ]] && BUNDLES+=("$bundle")
    done
    for bundle in "${!seen[@]}"; do
        [[ -n ${BUNDLE_ITEMS[$bundle]:-} ]] || continue
        case " ${BUNDLES[*]} " in
            *" $bundle "*) ;;
            *) rest+=("$bundle") ;;
        esac
    done
    if ((${#rest[@]})); then
        mapfile -t rest < <(printf '%s\n' "${rest[@]}" | LC_ALL=C sort)
        BUNDLES+=("${rest[@]}")
    fi
}

# One list per overridden file: a later catalog directory replaces the item of
# the same name, which is how /etc/otter/apps.d fixes a shipped entry without
# touching the package.
catalog_load() {
    local dir file
    local -A files=()
    local -a dirs=()

    mapfile -t dirs < <(catalog_dirs)
    for dir in "${dirs[@]}"; do
        [[ -d $dir ]] || continue
        while IFS= read -r file; do
            [[ -n $file ]] || continue
            toml_read "$file"
            catalog_commit "$file"
        done < <(find "$dir" -maxdepth 1 -name '*.toml' -type f 2>/dev/null | LC_ALL=C sort)
    done

    ((${#ITEMS[@]})) ||
        die "no catalog found (looked in: $(catalog_dirs | tr '\n' ' ')).
    A machine gets one from the otter-apps package; a test or a scratch catalog
    sets OTTER_APPS_CATALOG to a directory of *.toml files."

    mapfile -t ITEMS < <(printf '%s\n' "${ITEMS[@]}" | LC_ALL=C sort)
    catalog_bundles
}

item_known() { [[ -n ${ITEM_TITLE[$1]:-} ]]; }

item_title() { printf '%s' "${ITEM_TITLE[$1]}"; }

# item_source_label <name> -> "repo: firefox", "aur: slack-desktop appimage: ..."
item_source_label() {
    local name=$1 kind out=
    while IFS= read -r kind; do
        [[ -n $kind ]] || continue
        out+=${out:+, }$(source_label "$kind" "$name")
    done < <(printf '%s\n' "${ITEM_SOURCES[$name]}")
    printf '%s' "$out"
}

source_label() {
    local kind=$1 name=$2
    case $kind in
        repo)
            local packages
            packages=$(printf '%s\n' "${ITEM_REPO[$name]}" | paste -sd, - | sed 's/,/, /g')
            printf 'repo: %s' "$packages"
            ;;
        aur) printf 'aur: %s' "${ITEM_AUR[$name]}" ;;
        flatpak) printf 'flatpak: %s' "${ITEM_FLATPAK[$name]}" ;;
        appimage) printf 'appimage: %s' "${ITEM_CHANNEL[$name]#*://}" ;;
    esac
}

bundle_items() {
    local items=${BUNDLE_ITEMS[$1]:-}
    [[ -n $items ]] || return 0
    # BUNDLE_ITEMS ends with a newline per item, so printing it with one more
    # would hand a caller a final empty line - and `mapfile -t` then has an
    # element that is the empty string, which no associative array will take as
    # a key.
    printf '%s\n' "${items%$'\n'}"
}

# bundle_known <name>: the picker needs it to reject a typo instead of
# installing nothing.
bundle_known() { [[ -n ${BUNDLE_ITEMS[$1]:-} ]]; }

# validate_items <name...>: die on a name the catalog does not have, naming the
# catalog's own spelling when one is close.
validate_items() {
    local item name
    local -a unknown=()
    for item in "$@"; do
        if ! item_known "$item"; then unknown+=("$item"); fi
    done
    ((${#unknown[@]})) || return 0
    printf '%s: no such catalog item: %s\n' "$prog" "${unknown[*]}" >&2
    printf 'The catalog has: %s\n' "$(printf '%s\n' "${ITEMS[@]}" | paste -sd' ' -)" >&2
    exit 2
}

# ---------------------------------------------------------------------------
# State. The file records what a run did; the system is still the authority on
# whether something is installed (see source_installed), so a package removed
# with pacman is pending again on the next run rather than believed.

state_installed_file() { printf '%s/installed/%s' "$STATE" "$1"; }
state_failed_file() { printf '%s/failed/%s' "$STATE" "$1"; }

record_installed() {
    local name=$1 source=$2 detail=${3:-}
    install -d -m 0755 -- "$STATE/installed" 2>/dev/null || return 0
    printf '%s\t%s\t%s\n' "$source" "$detail" "$(iso_now)" >"$(state_installed_file "$name")" 2>/dev/null || true
    rm -f -- "$(state_failed_file "$name")" 2>/dev/null || true
}

# record_skipped <name> <source>: a skip is no work, so the record an item
# already has stands - rewriting it every run would turn "nothing happened" into
# a state change, and lose the version the AppImage one carries. A stale failure
# for an item the system now has is dropped, because it is no longer true.
record_skipped() {
    local name=$1 source=$2
    rm -f -- "$(state_failed_file "$name")" 2>/dev/null || true
    [[ -r $(state_installed_file "$name") ]] && return 0
    record_installed "$name" "$source" "already present"
}

record_failed() {
    local name=$1 reason=$2
    install -d -m 0755 -- "$STATE/failed" 2>/dev/null || return 0
    {
        printf '%s\n' "$reason"
        printf 'at %s\n' "$(iso_now)"
        printf 'log %s\n' "$LOG"
    } >"$(state_failed_file "$name")" 2>/dev/null || true
}

recorded_state() {
    local file
    file=$(state_installed_file "$1")
    [[ -r $file ]] || return 1
    cut -f1,2 -- "$file"
}

last_failure() {
    local file
    [[ -d $STATE/failed ]] || return 1
    file=$(find "$STATE/failed" -maxdepth 1 -type f -printf '%T@ %p\n' 2>/dev/null |
        LC_ALL=C sort -n | tail -n1 | cut -d' ' -f2-)
    [[ -n $file ]] || return 1
    printf '%s\n' "$file"
}
