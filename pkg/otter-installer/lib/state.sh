# shellcheck shell=bash
# otter-installer: the install's plan and its phase bookkeeping.
#
# The plan and the list of finished phases live *on the target disk*, at
# /.otter-install-state, not in the live environment: the live environment is
# a tmpfs that a reboot erases, and the point of the file is that booting the
# ISO again against the same disk can finish an interrupted install instead of
# wiping it. It is also what stops a re-run from erasing a machine that already
# boots.
#
# The file holds no secret. The admin password is in
# /root/otter-initial-password on the target (0600), outside the state file.

STATE_FILE_NAME=.otter-install-state
STATE_VERSION=2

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

# Written whole rather than appended: a phase list that is rewritten from the
# in-memory array cannot accumulate duplicates when a phase runs twice.
state_save() {
    local path tmp
    path=$(state_path)
    tmp=$path.tmp
    {
        printf 'version=%s\n' "$STATE_VERSION"
        printf 'disk=%s\n' "${DISK:-}"
        printf 'firmware=%s\n' "${FW:-}"
        printf 'role=%s\n' "${ROLE:-}"
        printf 'hostname=%s\n' "${HOSTNAME:-}"
        printf 'admin_user=%s\n' "${ADMIN_USER:-}"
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
    DISK=
    FW=
    ROLE=
    HOSTNAME=
    ADMIN_USER=
    FAILED_PHASE=
    INSTALL_STARTED=
    COMPLETED=()
    STATE_LOADED=0
    [[ -f $path ]] || return 1

    while IFS='=' read -r key value; do
        case $key in
            disk) DISK=$value ;;
            firmware) FW=$value ;;
            role) ROLE=$value ;;
            hostname) HOSTNAME=$value ;;
            admin_user) ADMIN_USER=$value ;;
            completed) read -r -a COMPLETED <<<"$value" ;;
            failed) FAILED_PHASE=$value ;;
            started) INSTALL_STARTED=$value ;;
        esac
    done <"$path"

    [[ -n $DISK && -n $FW && -n $ROLE && -n $HOSTNAME ]] || return 1
    STATE_LOADED=1
    return 0
}

state_drop() {
    rm -f -- "$(state_path)" "$(state_path).tmp" 2>/dev/null || true
}
