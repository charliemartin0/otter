# shellcheck shell=bash
# otter-installer: the install's plan and its phase bookkeeping.
#
# The plan and the list of finished phases live *on the target root filesystem*,
# at /.otter-install-state, not in the live environment: the live environment
# is a tmpfs that a reboot erases, and the point of the file is that booting
# the ISO again against the same target can finish an interrupted install
# instead of wiping it. It is also what stops a re-run from erasing a machine
# that already boots.
#
# Since #81 the file names the *partition* the install went into, not only a
# disk: an alongside install is one partition among several on somebody else's
# disk, and a resume must not depend on that disk still being the installer's.
#
# The file holds no secret. The admin password is in
# /root/otter-initial-password on the target (0600), outside the state file, and
# an encrypted root's passphrase is never written anywhere at all: `encrypted=yes`
# records the shape of the plan, `root_partuuid=` the partition the boot entry
# names, and nothing else.

STATE_FILE_NAME=.otter-install-state
STATE_VERSION=4

# Ordered, and the order is the install: partition has to exist before base can
# be pacstrapped into it, packages before their configuration, and the
# bootloader last because it reads the kernel the base phase installed. `done`
# is the summary screen; it is recorded like a phase so a finished install is
# recognised on the next boot from the ISO.
PHASES=(partition base packages configure bootloader 'done')
WORK_PHASES=(partition base packages configure bootloader)

COMPLETED=()
FAILED_PHASE=
INSTALL_STARTED=
STATE_LOADED=0

state_path() {
    printf '%s/%s' "$TARGET" "$STATE_FILE_NAME"
}

# phase_index <phase> -> 1-based position in PHASES
phase_index() {
    local want=$1 i
    for i in "${!PHASES[@]}"; do
        if [[ ${PHASES[$i]} == "$want" ]]; then
            printf '%s' "$((i + 1))"
            return 0
        fi
    done
    return 1
}

phase_known() {
    phase_index "$1" >/dev/null
}

phase_is_done() {
    local want=$1 phase
    for phase in ${COMPLETED[@]+"${COMPLETED[@]}"}; do
        [[ $phase == "$want" ]] && return 0
    done
    return 1
}

# phase_is_work <phase> -> 0 when that phase is one that writes a disk.
#
# The installer uses this to decide whether it may take the console from another
# installer with --takeover: the five work phases must never be interrupted (a
# half-written machine is the one failure this program cannot undo), while an
# empty marker or the summary screen means the other one is only at a question.
# It checks the same WORK_PHASES array the phases run from, so the gate cannot
# drift from the phases it guards (otter#100).
phase_is_work() {
    local want=${1:-} phase
    [[ -n $want ]] || return 1
    for phase in "${WORK_PHASES[@]}"; do
        [[ $want == "$phase" ]] && return 0
    done
    return 1
}

# phase_next -> the first work phase not yet recorded, or nothing when all are
# complete. A resume starts here.
phase_next() {
    local phase
    for phase in "${WORK_PHASES[@]}"; do
        phase_is_done "$phase" || {
            printf '%s' "$phase"
            return 0
        }
    done
    return 0
}

phase_mark_done() {
    phase_is_done "$1" || COMPLETED+=("$1")
    # A phase that just succeeded is no longer the one that failed: a state
    # file from a finished resume must not keep saying failed=<phase>, or the
    # next person reading it thinks the install is still broken.
    [[ ${FAILED_PHASE:-} == "$1" ]] && FAILED_PHASE=
    state_save || warn "cannot record phase '$1' on the target disk: a resume would redo it"
}

# The answers a previous install recorded, in the order the questions ask them.
# Shown before a reinstall takes them, not after.
describe_recorded_plan() {
    printf 'role: %s\n' "${ROLE:-not recorded}"
    printf 'host name: %s\n' "${HOSTNAME:-not recorded}"
    printf 'admin: %s\n' "${ADMIN_USER:-not recorded}"
    if [[ ${TARGET_MODE:-disk} == disk ]]; then
        printf 'target: %s (the whole disk)\n' "${DISK:-not recorded}"
    else
        printf 'target: %s (one partition, beside what is on %s)\n' "${ROOT_PART:-not recorded}" "${DISK:-the disk}"
    fi
}

# confirm_recorded_plan -> 0 when the record is taken as this run's answers.
#
# A reinstall offers the previous answers and waits; it never takes them on its
# own. The layout may be the same machine, but the keyboard layout, the host
# name or the target may not be, and "it did what I told it last time" is not a
# promise a person can check from the console. --auto has nobody to ask, so it
# keeps the record; that is the only path that does.
confirm_recorded_plan() {
    ((AUTO)) && return 0
    step "Reinstall"
    say "  This target already carries an otter install. Its recorded answers are:"
    describe_recorded_plan | sed 's/^/    /'
    say ""
    if ask_yn "Install again with these answers?" y; then
        return 0
    fi
    say "  The questions follow; the record above is discarded."
    return 1
}

# Written whole rather than appended: a phase list that is rewritten from the
# in-memory array cannot accumulate duplicates when a phase runs twice.
state_save() {
    local path tmp target=${ROOT_PART:-}
    # A version 2-era caller names only the disk; the target it installed into
    # was that disk's partition 2, which is what a reader should see.
    [[ -z $target && -n ${DISK:-} ]] && target=$(part_path "$DISK" 2)
    path=$(state_path)
    tmp=$path.tmp
    {
        printf 'version=%s\n' "$STATE_VERSION"
        printf 'target=%s\n' "$target"
        printf 'target_mode=%s\n' "${TARGET_MODE:-disk}"
        printf 'disk=%s\n' "${DISK:-}"
        printf 'esp=%s\n' "${ESP_PART:-}"
        printf 'firmware=%s\n' "${FW:-}"
        printf 'role=%s\n' "${ROLE:-}"
        printf 'hostname=%s\n' "${HOSTNAME:-}"
        printf 'keyboard=%s\n' "${KEYBOARD_LAYOUT:-}"
        printf 'admin_user=%s\n' "${ADMIN_USER:-}"
        printf 'encrypted=%s\n' "$( (( ${ENCRYPT:-0} )) && printf yes || printf no )"
        printf 'keep_esp=%s\n' "$( (( ${KEEP_ESP:-0} )) && printf yes || printf no )"
        printf 'root_partuuid=%s\n' "${ROOT_PARTUUID:-}"
        printf 'completed=%s\n' "${COMPLETED[*]:-}"
        printf 'failed=%s\n' "${FAILED_PHASE:-}"
        printf 'started=%s\n' "${INSTALL_STARTED:-}"
        printf 'updated=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    } >"$tmp" || return 1
    chmod 0644 "$tmp" || return 1
    mv -f -- "$tmp" "$path"
}

# Reads the file into the installer's globals. Only the keys this file writes
# are read: the state file lives on a disk the installer is about to trust, and
# sourcing it would execute anything that ended up there.
state_load() {
    local path key value
    path=$(state_path)
    # Cleared first: a caller that tried one disk and fell through to another
    # must not read the first disk's identity out of leftover globals.
    ROOT_PART=
    TARGET_MODE=disk
    DISK=
    ESP_PART=
    FW=
    ROLE=
    HOSTNAME=
    # The recorded layout, kept apart from KEYBOARD_LAYOUT: a fresh run's layout
    # is the live session's (or --keymap's) and only a resume adopts the record.
    KEYBOARD_LAYOUT_RECORDED=
    ADMIN_USER=
    ENCRYPT=0
    KEEP_ESP=0
    ROOT_PARTUUID=
    FAILED_PHASE=
    INSTALL_STARTED=
    COMPLETED=()
    STATE_LOADED=0
    [[ -f $path ]] || return 1

    while IFS='=' read -r key value; do
        case $key in
            target) ROOT_PART=$value ;;
            target_mode) TARGET_MODE=$value ;;
            disk) DISK=$value ;;
            esp) ESP_PART=$value ;;
            firmware) FW=$value ;;
            role) ROLE=$value ;;
            hostname) HOSTNAME=$value ;;
            keyboard) KEYBOARD_LAYOUT_RECORDED=$value ;;
            admin_user) ADMIN_USER=$value ;;
            encrypted) [[ $value == yes ]] && ENCRYPT=1 || ENCRYPT=0 ;;
            keep_esp) [[ $value == yes ]] && KEEP_ESP=1 || KEEP_ESP=0 ;;
            root_partuuid) ROOT_PARTUUID=$value ;;
            completed) read -r -a COMPLETED <<<"$value" ;;
            failed) FAILED_PHASE=$value ;;
            started) INSTALL_STARTED=$value ;;
        esac
    done <"$path"

    # A version 2 file (written before an alongside install existed) names
    # only the disk: it was the whole-disk layout, so that is what it is.
    if [[ -z $ROOT_PART ]]; then
        [[ -n $DISK ]] || return 1
        ROOT_PART=$(part_path "$DISK" 2)
        TARGET_MODE=disk
    fi
    case $TARGET_MODE in
        disk | partition | space) ;;
        *) TARGET_MODE=disk ;;
    esac
    [[ -n $DISK && -n $FW && -n $ROLE && -n $HOSTNAME ]] || return 1
    # An empty admin_user cannot name an account: `useradd` refuses it, so a
    # record carrying one was written by a run that never got past `configure`.
    # The installer's default is the only account such a record can mean, so it
    # is adopted (and the next save records it) instead of refusing a resume of
    # a half-finished disk - or, worse, continuing with the empty name and
    # dying in `configure` after the disk had already been written (CHA-237).
    if [[ -z $ADMIN_USER ]]; then
        ADMIN_USER=${ADMIN_USER_ARG:-${OTTER_ADMIN_USER:-otter}}
        warn "the install record carries no administrator name; continuing with '$ADMIN_USER'"
    fi
    STATE_LOADED=1
    return 0
}

state_drop() {
    rm -f -- "$(state_path)" "$(state_path).tmp" 2>/dev/null || true
}

# recorded_plan_superseded -> 0 when the record just loaded describes a different
# layout than this run asks for, so it is not this run's plan.
#
# `--keep-esp` replaces a disk's whole layout: partition 1 stays and every other
# partition - including the one an alongside install went into - is deleted. A
# record from such an alongside install therefore cannot be continued, and
# refusing on it would hide the takeover the person asked for. `--force` is not
# the answer either: `--auto` takes the record's answers as they are, so a
# `--force --keep-esp` run would install *beside* the disk's existing layout
# instead of taking it over (its `target_mode` and `keep_esp` both come back from
# the file). So the record is dropped and the run is a fresh install.
recorded_plan_superseded() {
    ((KEEP_ESP_ARG)) || return 1
    [[ ${TARGET_MODE:-disk} != disk ]] || return 1
    return 0
}

# state_forget -> drop the loaded record, and put this run's own answers back.
#
# The counterpart of state_load for a record that is not this run's plan: the
# file goes (so the next probe does not find it), and every global it filled in
# returns to what the command line said, or to the question that has not been
# asked yet.
state_forget() {
    state_drop
    ROOT_PART=
    TARGET_MODE=disk
    DISK=
    ESP_PART=
    FW=
    ROLE=${ROLE_ARG:-}
    HOSTNAME=${HOSTNAME_ARG:-}
    ADMIN_USER=${ADMIN_USER_ARG:-${OTTER_ADMIN_USER:-otter}}
    ENCRYPT=0
    KEEP_ESP=$KEEP_ESP_ARG
    ROOT_PARTUUID=
    FAILED_PHASE=
    INSTALL_STARTED=
    COMPLETED=()
    STATE_LOADED=0
}
