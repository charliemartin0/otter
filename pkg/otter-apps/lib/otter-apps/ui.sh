# shellcheck shell=bash
# otter-apps: the installer's toolkit, the picker, and the run's progress.
#
# The words and prompts are deliberately the same shapes as
# /usr/lib/otter-installer/common.sh: `==>` for a step, a two-space `info`, a
# four-space `detail`, prompts on stderr with the answer in REPLY. A person who
# installed otter recognises this screen; two programs of the same distro must
# not look like two products.

if [[ -t 1 ]] && command -v tput >/dev/null 2>&1 && [[ ${TERM:-dumb} != dumb ]]; then
    B=$(tput bold 2>/dev/null || true)
    N=$(tput sgr0 2>/dev/null || true)
else
    B=
    N=
fi

say() { printf '%s\n' "$*"; }
info() { printf '  %s\n' "$*"; }
detail() { printf '    %s\n' "$*"; }
step() { printf '\n%s==> %s%s\n' "$B" "$*" "$N"; }
warn() { printf '  warning: %s\n' "$*" >&2; }

die() {
    printf '\n%s: %s\n' "$prog" "$*" >&2
    exit 1
}

# ask <prompt> [default] -> REPLY
ask() {
    local prompt=$1 default=${2-} answer=
    if [[ -n $default ]]; then
        printf '%s [%s]: ' "$prompt" "$default" >&2
    else
        printf '%s: ' "$prompt" >&2
    fi
    IFS= read -r answer || die "input ended before the question was answered"
    REPLY=${answer:-$default}
}

# ask_yn <prompt> [y|n] -> 0 for yes
ask_yn() {
    local prompt=$1 default=${2:-n} answer= hint
    if [[ $default == y ]]; then hint='[Y/n]'; else hint='[y/N]'; fi
    printf '%s %s: ' "$prompt" "$hint" >&2
    IFS= read -r answer || die "input ended before the question was answered"
    answer=${answer:-$default}
    [[ $answer == [Yy]* ]]
}

iso_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# human_duration <seconds> -> "12s", "4m12s"
human_duration() {
    local s=$1
    if ((s < 60)); then
        printf '%ds' "$s"
    else
        printf '%dm%ds' "$((s / 60))" "$((s % 60))"
    fi
}

# ---------------------------------------------------------------------------
# The log: one file for every run, appended, with the command line that opened
# it. A failure is diagnosed from this file, so every command a source runs
# writes here, and the screen only ever gets the one-line result.

LOG=${OTTER_APPS_LOG:-/var/log/otter/apps.log}

log_open() {
    install -d -m 0755 -- "${LOG%/*}" 2>/dev/null ||
        die "cannot create ${LOG%/*} (the log lives there; run with sudo, or set OTTER_APPS_LOG)"
    printf '=== %s %s %s (pid %d)\n' "$(iso_now)" "$prog $version" "$*" "$$" >>"$LOG" 2>/dev/null ||
        die "cannot write $LOG (run with sudo, or set OTTER_APPS_LOG)"
}

# log is tolerant of a log it cannot write: `list` and `status` run as a person,
# and the only commands that must reach the log are the ones an install runs.
log() { printf '%s\n' "$*" >>"${LOG:-/dev/null}" 2>/dev/null || true; }

# log_bytes: where the log ends, so one command's output can be told from the
# output before it. A failure is explained from the command's own words rather
# than guessed from its exit code.
log_bytes() { stat -c %s -- "$LOG" 2>/dev/null || printf '0'; }

# log_has_since <offset> <text>: did this command's output say TEXT?
log_has_since() {
    tail -c +"$(($1 + 1))" -- "$LOG" 2>/dev/null | grep -aqF -- "$2"
}

# note: a line a person should see *and* the log should keep.
note() {
    printf '      %s\n' "$*"
    log "note: $*"
}

# logged <command...>: the command and everything it says go to the log, nowhere
# else. The command line matters as much as the output: a failure three items
# into a run is read from this file by someone who was not watching.
logged() {
    printf '+ %s\n' "$*" >>"$LOG"
    "$@" >>"$LOG" 2>&1
}

# ---------------------------------------------------------------------------
# The picker.
#
# One screen of bundles, then one screen per bundle with a toggle per item. Every
# line stays inside 80 columns because a serial console is 80 columns and the
# first boot of a headless machine is one of the places this runs.

# picked <item>: is this item in the selection?
#
# The subscript needs its `$`: `SELECTED[item]` is the one literal key "item",
# a slot every item shares, so one toggle moved the whole catalog at once and
# the picker could only offer all or nothing. A key nobody has set reads as
# zero, which is why the defaults are written with `${SELECTED[$1]:-0}`.
picked() { [[ ${SELECTED[$1]:-0} == 1 ]]; }

render_bundles() {
    local i=1 bundle selected total item titles
    for bundle in "${BUNDLES[@]}"; do
        selected=0
        total=0
        titles=
        while IFS= read -r item; do
            [[ -n $item ]] || continue
            total=$((total + 1))
            if picked "$item"; then selected=$((selected + 1)); fi
            titles+=${titles:+, }$(item_title "$item")
        done < <(bundle_items "$bundle")
        printf '  %d) %-12s %d of %d selected   %s\n' \
            "$i" "$bundle" "$selected" "$total" "$titles"
        i=$((i + 1))
    done
}

render_items() {
    local bundle=$1 i=1 item mark
    while IFS= read -r item; do
        [[ -n $item ]] || continue
        if picked "$item"; then mark='x'; else mark=' '; fi
        printf '  %d) [%s] %-14s %-26s %s\n' \
            "$i" "$mark" "$item" "$(item_title "$item")" "$(item_source_label "$item")"
        i=$((i + 1))
    done < <(bundle_items "$bundle")
}

selected_count() {
    local n=0 item
    for item in "${ITEMS[@]}"; do
        if picked "$item"; then n=$((n + 1)); fi
    done
    printf '%s' "$n"
}

selection() {
    local item
    for item in "${ITEMS[@]}"; do
        if picked "$item"; then printf '%s\n' "$item"; fi
    done
}

# pick_bundle <bundle>: toggle items until the person goes back.
pick_bundle() {
    local bundle=$1 pick item
    local -a items=()
    mapfile -t items < <(bundle_items "$bundle")

    while :; do
        step "$bundle"
        say "  Every item is its own toggle, so a bundle is a starting point and"
        say "  not a decision. The source is what the install actually does."
        say ""
        render_items "$bundle"
        say ""
        say "  b back   a all   n none   i install the selection"
        ask "Toggle (number, b, a, n, i)" b
        pick=$REPLY
        case $pick in
            b | B | '') return 0 ;;
            a | A)
                for item in "${items[@]}"; do SELECTED[$item]=1; done
                ;;
            n | N)
                for item in "${items[@]}"; do SELECTED[$item]=0; done
                ;;
            i | I) return 1 ;;
            *[!0-9]*)
                warn "answer with an item's number, or b, a, n, i"
                ;;
            *)
                if ((pick >= 1 && pick <= ${#items[@]})); then
                    item=${items[pick - 1]}
                    if picked "$item"; then
                        SELECTED[$item]=0
                    else
                        SELECTED[$item]=1
                    fi
                else
                    warn "there is no item $pick in $bundle"
                fi
                ;;
        esac
    done
}

picker() {
    local pick bundle i=1

    for i in "${ITEMS[@]}"; do
        if [[ ${ITEM_DEFAULT[$i]} == yes ]]; then SELECTED[$i]=1; else SELECTED[$i]=0; fi
    done

    say ""
    say "${B}Otter applications${N}"
    say "The tools you use every day, each one from the source that actually"
    say "has it: a pacman repository, the AUR, a flatpak, or an AppImage."
    say "Nothing is installed until you say so, and a re-run skips whatever"
    say "is already here."

    while :; do
        step "Bundles"
        render_bundles
        say ""
        say "  i install what is selected   q quit without installing"
        say ""
        ask "Bundle (number, i, q)" i
        pick=$REPLY
        case $pick in
            q | Q) return 0 ;;
            i | I | '')
                if (($(selected_count) == 0)); then
                    warn "nothing is selected: open a bundle and toggle an item"
                    continue
                fi
                return 0
                ;;
            *[!0-9]*)
                warn "answer with a number, i or q"
                ;;
            *)
                if ((pick >= 1 && pick <= ${#BUNDLES[@]})); then
                    bundle=${BUNDLES[pick - 1]}
                    if ! pick_bundle "$bundle"; then
                        if (($(selected_count) == 0)); then
                            warn "nothing is selected: toggle an item first"
                            continue
                        fi
                        return 0
                    fi
                else
                    warn "there is no bundle $pick"
                fi
                ;;
        esac
    done
}

# ---------------------------------------------------------------------------
# The install pass and its report.

item_running() {
    printf '  [%d/%d] %-14s %s\n' "$1" "$2" "$3" "$4"
}

item_result() { printf '        %s\n' "$*"; }

# install_queue [item...]: one pass, one line per item, a failure per item.
# Returns non-zero when at least one item failed, after every item was tried.
install_queue() {
    local -a queue=("$@")
    local total=${#queue[@]} n=0 item label started elapsed reason
    local installed=0 skipped=0 failed=0
    local -a failed_items=() failed_reasons=()

    ((${#queue[@]})) || {
        say "  Nothing to install: the selection is empty."
        return 0
    }

    step "Installing $total application(s)"
    pacman_lock_clear
    for item in "${queue[@]}"; do
        n=$((n + 1))
        label=$(item_source_label "$item")
        started=$SECONDS
        log "--- $item ($label)"

        if ! item_supported "$item"; then
            item_running "$n" "$total" "$item" "$label"
            item_result "not published for $(uname -m); skipped"
            skipped=$((skipped + 1))
            continue
        fi

        if item_installed "$item" && ! item_update_pending "$item"; then
            item_running "$n" "$total" "$item" "$label"
            item_result "already installed; skipped"
            record_skipped "$item" "${ITEM_INSTALLED_SOURCE:-}"
            skipped=$((skipped + 1))
            continue
        fi

        item_running "$n" "$total" "$item" "$label"
        FAIL_REASON=
        ITEM_DETAIL=
        if install_item "$item"; then
            elapsed=$((SECONDS - started))
            item_result "installed ($ITEM_DETAIL, $(human_duration "$elapsed"))"
            installed=$((installed + 1))
        else
            elapsed=$((SECONDS - started))
            reason=$FAIL_REASON
            item_result "failed after $(human_duration "$elapsed"): $reason"
            failed=$((failed + 1))
            failed_items+=("$item")
            failed_reasons+=("$reason")
            record_failed "$item" "$reason"
        fi
    done

    step "Done"
    printf '  %-12s %d\n' "installed" "$installed"
    printf '  %-12s %d\n' "skipped" "$skipped"
    printf '  %-12s %d\n' "failed" "$failed"

    if ((failed)); then
        say ""
        say "  These did not install; the rest of the run did:"
        local i
        for i in "${!failed_items[@]}"; do
            printf '    %-14s %s\n' "${failed_items[$i]}" "${failed_reasons[$i]}"
        done
        say ""
        say "  The full output of every command is in:"
        say "    $LOG"
        return 1
    fi
    return 0
}
