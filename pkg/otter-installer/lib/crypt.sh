# shellcheck shell=bash
# otter-installer: an encrypted root.
#
# A UEFI install can put its root filesystem inside a LUKS2 container instead of
# directly on the partition: `cryptsetup luksFormat` the root partition, create
# the ext4 filesystem inside /dev/mapper/otter, and boot with
# `cryptdevice=PARTUUID=<partition>:otter root=/dev/mapper/otter`, so the
# kernel's encrypt hook asks for the passphrase on the console before root is
# mounted. The ESP stays unencrypted because the kernel has to be readable
# before anybody can type a passphrase.
#
# The container carries the label otter-root. That label is how a *locked*
# install is found again: the ext4 label inside is invisible until the container
# is opened, and a resume has to find the partition before it can ask for the
# passphrase. The same label is what tells this installer's container from
# another system's LUKS partition, which is never formatted - not even with
# --wipe-partition.
#
# The passphrase is typed with the terminal's echo off (common.sh:ask_secret),
# written to a 0600 file under RUN_DIR and handed to cryptsetup as --key-file:
# never argv, never the state file, never a transcript. --auto takes it from
# OTTER_LUKS_PASSPHRASE, the same seam as OTTER_ADMIN_PASSWORD.
#
# Interruption: luksFormat creates the container before mkfs creates the
# filesystem inside it. A run that stops between the two leaves a container
# with an empty header - no filesystem, no state file, nothing to boot. Nothing
# may treat that as a finished install, and nothing may put this installer's
# own container on the "somebody's encrypted data" side either. Those two facts
# are is_otter_luks and has_root_filesystem, and every path that could reuse a
# container reads them first.

CRYPT_NAME=otter
CRYPT_LABEL=otter-root
ENCRYPT=0
CRYPT_OPEN=0
ROOT_PARTUUID=
LUKS_PASSPHRASE_FILE=
MIN_PASSPHRASE_LENGTH=8

# root_device -> the device the root filesystem is on: the mapper when the root
# is encrypted, the partition itself otherwise. Everything that mounts or reads
# the root goes through this, so no caller has to remember which shape it has.
root_device() {
    if ((ENCRYPT)); then
        printf '/dev/mapper/%s' "$CRYPT_NAME"
    else
        printf '%s' "${ROOT_PART:-}"
    fi
}

# is_otter_luks <dev> -> 0 when that partition holds a LUKS container this
# installer created, recognised by its label rather than by its device name.
is_otter_luks() {
    device_attrs "$1" || return 1
    [[ $DEV_FSTYPE == crypto_LUKS && $DEV_LABEL == "$CRYPT_LABEL" ]]
}

luks_mapping_open() { [[ -e /dev/mapper/$CRYPT_NAME ]]; }

cryptsetup_refusal() {
    printf '%s' "the live environment is missing cryptsetup, which an encrypted root needs (this is not a complete otter ISO)"
}

require_cryptsetup() {
    command -v cryptsetup >/dev/null 2>&1 || die "$(cryptsetup_refusal)"
}

# encryption_refusal [firmware] -> why this install cannot put its root inside a
# LUKS2 container, in the installer's own words; nothing when it can. One rule
# with three readers - choose_encryption's die message, prepare_encrypted_root's
# guard, and --describe's document - so a window cannot offer what the console
# refuses, and the two can never drift apart on the wording either.
encryption_refusal() {
    local fw=${1:-${FW:-}}
    if [[ $fw != uefi ]]; then
        printf '%s\n' "an encrypted root needs a UEFI install: this console booted in BIOS/legacy mode,
    where /boot is inside the root filesystem and the boot loader would have to
    decrypt the LUKS2 container before it could read its own menu - a path this
    installer has not proven. Reboot the ISO in UEFI mode, or install without
    --encrypt. Nothing was changed."
        return 0
    fi
    command -v cryptsetup >/dev/null 2>&1 || cryptsetup_refusal
}

luks_passphrase_file() {
    printf '%s/luks.passphrase' "$RUN_DIR"
}

luks_forget_passphrase() {
    rm -f -- "${LUKS_PASSPHRASE_FILE:-}" 2>/dev/null || true
    # A resumed run may have stored the passphrase without the global surviving
    # a function boundary; the path is fixed, so remove it too.
    rm -f -- "$(luks_passphrase_file)" 2>/dev/null || true
    LUKS_PASSPHRASE_FILE=
    return 0
}

luks_store_passphrase() {
    local value=$1 file
    install -d -m 0700 "$RUN_DIR" || die "cannot create $RUN_DIR"
    file=$(luks_passphrase_file)
    (umask 077; printf '%s' "$value" >"$file") ||
        die "cannot write the passphrase file $file"
    chmod 0600 "$file" 2>/dev/null || true
    LUKS_PASSPHRASE_FILE=$file
}

# encryption_default_for_role <role> -> the answer the fourth question offers.
# A client is a laptop somebody carries, so the question defaults to yes; a
# server is a headless box in a cupboard, where a passphrase at every boot is
# hostile and the tailnet is the boundary, so it defaults to no.
encryption_default_for_role() {
    case $1 in
        client) printf 'y' ;;
        server) printf 'n' ;;
        *) printf 'n' ;;
    esac
}

# needs_new_passphrase -> 0 when the container this run is about to create has
# no passphrase yet. A resumed install has the mapper open already, and a
# partition target that already carries an Otter container is opened with the
# passphrase it has (prepare_encrypted_root asks for it before it writes), so
# neither is a new container.
needs_new_passphrase() {
    (( ${ENCRYPT:-0} )) || return 1
    luks_mapping_open && return 1
    if [[ ${TARGET_MODE:-disk} == partition && -n ${ROOT_PART:-} ]] && is_otter_luks "$ROOT_PART"; then
        return 1
    fi
    return 0
}

# luks_read_new_passphrase: the passphrase for a container this run is about to
# create. One entry, echo off - the same thing cryptsetup itself asks for;
# --auto reads OTTER_LUKS_PASSPHRASE, because there is no console to type at.
#
# It is collected by the preflight before the disk is touched, and idempotent:
# the partition phase finds the file the preflight stored and does not ask a
# second time. Collecting it here is what keeps a too-short --auto passphrase
# from being discovered after partition_disk has already run (CHA-235).
luks_read_new_passphrase() {
    local first
    if [[ -n ${LUKS_PASSPHRASE_FILE:-} && -s $LUKS_PASSPHRASE_FILE ]]; then
        return 0
    fi
    if (( ${AUTO:-0} )); then
        first=${OTTER_LUKS_PASSPHRASE:-}
        [[ -n $first ]] ||
            die "--auto with --encrypt needs the root passphrase in OTTER_LUKS_PASSPHRASE (never in argv: it is a secret and ps shows a command line)"
        ((${#first} >= MIN_PASSPHRASE_LENGTH)) ||
            die "OTTER_LUKS_PASSPHRASE is shorter than $MIN_PASSPHRASE_LENGTH characters"
    else
        while :; do
            ask_secret "Root encryption passphrase: "
            first=$REPLY
            ((${#first} >= MIN_PASSPHRASE_LENGTH)) && break
            warn "the passphrase must be at least $MIN_PASSPHRASE_LENGTH characters"
        done
    fi
    luks_store_passphrase "$first"
}

# luks_ask_passphrase <part> -> one prompt for a container that already exists.
# A wrong passphrase is the caller's to report; this only collects it.
luks_ask_passphrase() {
    local part=$1 value
    if (( ${AUTO:-0} )); then
        value=${OTTER_LUKS_PASSPHRASE:-}
        [[ -n $value ]] ||
            die "this run found the Otter encrypted root on $part, and --auto needs OTTER_LUKS_PASSPHRASE to open it"
    else
        printf 'The encrypted Otter root is on %s.\n' "$part" >&2
        ask_secret "Passphrase for the encrypted root: "
        value=$REPLY
    fi
    luks_store_passphrase "$value"
}

# luks_format <part>: write a fresh LUKS2 header. --batch-mode is what keeps
# this unattended: the confirmation it suppresses is the person's, and the plan
# screen is where they gave it.
luks_format() {
    local part=$1
    [[ -n ${LUKS_PASSPHRASE_FILE:-} && -s $LUKS_PASSPHRASE_FILE ]] ||
        die "internal: luks_format has no passphrase file"
    local err why=''
    err=$(mktemp "${TMPDIR:-/tmp}/otter-luks.XXXXXX" 2>/dev/null || printf '/dev/null')
    if ! cryptsetup luksFormat --type luks2 --batch-mode --label "$CRYPT_LABEL" \
        --key-file "$LUKS_PASSPHRASE_FILE" -- "$part" >/dev/null 2>"$err"; then
        why=$(tail -n 3 "$err" 2>/dev/null | tr '\n' ' ')
        [[ $err == /dev/null ]] || rm -f -- "$err"
        die "cryptsetup could not create the encrypted root on $part${why:+: $why}"
    fi
    [[ $err == /dev/null ]] || rm -f -- "$err"
}

# luks_open <part> -> open the container as /dev/mapper/otter, with the
# passphrase file the caller stored. Fails (leaving nothing open) on a wrong
# passphrase.
luks_open() {
    local part=$1
    [[ -n ${LUKS_PASSPHRASE_FILE:-} && -s $LUKS_PASSPHRASE_FILE ]] || return 1
    if luks_mapping_open; then
        cryptsetup close "$CRYPT_NAME" 2>/dev/null || return 1
        CRYPT_OPEN=0
    fi
    cryptsetup open --key-file "$LUKS_PASSPHRASE_FILE" -- "$part" "$CRYPT_NAME" >/dev/null 2>&1 || return 1
    udevadm settle 2>/dev/null || true
    CRYPT_OPEN=1
}

# luks_close: close the mapping if *this* run opened it. Called from the
# partition phase before a fresh header is written, from the reboot path, and
# from every failing exit path (cleanup_target): a mapping left open keeps the
# container's block device in use, so the next run cannot open it again.
#
# It says what it closed, because "the mapper is gone" is the difference between
# a retry that works and one that fails on a device still in use (CHA-239).
# Never fails: it runs where a failure would mask the real one.
luks_close() {
    ((CRYPT_OPEN)) || return 0
    local try
    # A close can lose a race with the child an interrupt has just signalled:
    # it still holds the filesystem open, so retry for a moment before saying
    # the mapping survived (cleanup_target explains the window).
    for try in 1 2 3 4 5; do
        if cryptsetup close "$CRYPT_NAME" 2>/dev/null; then
            CRYPT_OPEN=0
            udevadm settle 2>/dev/null || true
            info "encrypt: closed and removed /dev/mapper/$CRYPT_NAME"
            return 0
        fi
        (( try < 5 )) || break
        udevadm settle 2>/dev/null || true
        sleep 0.5
    done
    warn "/dev/mapper/$CRYPT_NAME is still open: something is using it (often a filesystem still mounted through it). Unmount it and run: cryptsetup close $CRYPT_NAME"
    return 0
}

# has_root_filesystem <dev> -> 0 when something on that device is a filesystem.
# blkid -p probes the device directly, so the answer does not depend on udev
# having caught up with a mapping that was created a moment ago.
has_root_filesystem() {
    [[ -n $(blkid -p -o value -s TYPE -- "$1" 2>/dev/null || true) ]]
}

# prepare_encrypted_root <part> -> the partition phase's root filesystem, for
# an encrypted install. Three cases, each one a sentence on the console:
#
#   a blank partition                  luksFormat it with the passphrase just
#                                      typed, open it, mkfs inside it;
#   this installer's empty container   open it with its existing passphrase and
#                                      create the filesystem in it - a run that
#                                      stopped after luksFormat and before mkfs
#                                      finishes rather than starting again;
#   this installer's set-up root       refuse: there is a root filesystem in
#                                      there. --force is the one way past, and
#                                      it re-encrypts with a new passphrase.
prepare_encrypted_root() {
    local part=$1 dev
    require_cryptsetup
    [[ ${FW:-} == uefi ]] || die "$(encryption_refusal "${FW:-}")"
    dev=/dev/mapper/$CRYPT_NAME

    umount -R -- "$TARGET" 2>/dev/null || true
    luks_close

    if is_otter_luks "$part"; then
        info "encrypt: $part already carries an Otter LUKS2 container"
        luks_ask_passphrase "$part"
        if ! luks_open "$part"; then
            luks_forget_passphrase
            die "that passphrase did not open the Otter container on $part: nothing was changed"
        fi
        if has_root_filesystem "$dev"; then
            if (( ${FORCE:-0} )); then
                info "encrypt: --force discards the root filesystem inside it and creates the container again"
                luks_close
                rm -f -- "$(luks_passphrase_file)"
                luks_read_new_passphrase
                luks_format "$part"
                luks_open "$part" ||
                    die "the container on $part was created but could not be opened again"
            else
                luks_close
                luks_forget_passphrase
                die "$part already carries an Otter encrypted root with a filesystem inside it.
    Nothing was changed. Continue that install with '${prog:-otter-installer} --resume',
    or install over it with '${prog:-otter-installer} --force'."
            fi
        else
            info "encrypt: it has no root filesystem inside, so this run creates one (an earlier run stopped before mkfs)"
        fi
    else
        luks_read_new_passphrase
        luks_format "$part"
        luks_open "$part" ||
            die "the LUKS2 container was created on $part but could not be opened again: nothing was installed into it"
    fi

    mkfs.ext4 -q -F -L otter-root "$dev"
    mount -t ext4 -- "$dev" "$TARGET"
    luks_forget_passphrase
    [[ -n ${ROOT_PARTUUID:-} ]] || read_root_partuuid
}

# boot_options <fs-uuid> -> the kernel command line for the root filesystem.
# An encrypted root names its container by PARTUUID (the partition's, which
# survives a reformat and a rename) and lets the encrypt hook map it to the
# name root= then mounts.
boot_options() {
    local uuid=$1
    if ((ENCRYPT)); then
        printf 'cryptdevice=PARTUUID=%s:%s root=/dev/mapper/%s rw %s' \
            "$ROOT_PARTUUID" "$CRYPT_NAME" "$CRYPT_NAME" "$(boot_console)"
    else
        printf 'root=UUID=%s rw %s' "$uuid" "$(boot_console)"
    fi
}

# The mkinitcpio HOOKS line for an encrypted root. keyboard and keymap come
# before encrypt because the passphrase is typed on a keyboard that has to be
# in the initramfs already; encrypt comes after block because the container is
# a block device the hook has to be able to see.
crypt_hooks() {
    printf 'base udev autodetect keyboard keymap modconf block encrypt filesystems'
}

# install_mkinitcpio_conf: the shipped configuration, with the encrypt hook and
# its keyboard when this install encrypts its root.
install_mkinitcpio_conf() {
    if ((ENCRYPT)); then
        sed -e "s|^HOOKS=.*|HOOKS=($(crypt_hooks))|" \
            "$SHARE/mkinitcpio.conf" >"$TARGET/etc/mkinitcpio.conf" ||
            die "cannot write /etc/mkinitcpio.conf for the encrypted root"
        grep -q '^HOOKS=(.* encrypt ' "$TARGET/etc/mkinitcpio.conf" ||
            die "the encrypted root's initramfs configuration has no encrypt hook"
    else
        install -m 0644 "$SHARE/mkinitcpio.conf" "$TARGET/etc/mkinitcpio.conf"
    fi
}
