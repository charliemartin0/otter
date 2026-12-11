#!/usr/bin/env bash
# describe_json - this machine, as the installer sees it, as one JSON document.
#
# A front end (the graphical installer, a harness, a fleet script) shows the
# same facts the console prints, and it must never decide any of them itself.
# So this file serialises; it does not judge. Every fact it prints comes from
# lib/target.sh - the firmware mode, the loader the install writes (boot_loader),
# the disk list (list_target_disks) - and every string a person can act on is
# target_problem's sentence verbatim, an ESP's is esp_problem's /
# esp_room_problem's. If a rule changes there, a window that renders this
# document changes with it.
#
# jq is required, and the live image carries it (packages.x86_64) for
# tailscale's own JSON; require_tools names it when it is missing.
#
# The document is stable and additive: a consumer may ignore keys it does not
# know, and "schema" moves only when an existing key changes meaning.
#
# `network` is the last of the facts a front end cannot decide: the install
# fetches its packages over the mirrors, so `ensure_network` runs before the disk
# question and an install on a machine with no link changes nothing. It carries
# `up` - `network_in_live_env`'s answer, the same probe the installer settles on -
# and, when it is false, `no_link_message`'s sentence, so a window asks for Wi-Fi
# exactly where and exactly when the console does (otter#185).

DESCRIBE_SCHEMA=1

# _describe_partitions <disk> -> one NDJSON object per partition, or nothing.
_describe_partitions() {
    local dev
    while IFS= read -r dev; do
        [[ -n $dev ]] || continue
        device_attrs "$dev" || continue
        local problem=''
        problem=$(target_problem "$dev" 2>/dev/null || true)
        jq -nc \
            --arg dev "$dev" \
            --arg size "${DEV_SIZE:-?}" \
            --arg fstype "${DEV_FSTYPE:-}" \
            --arg label "${DEV_LABEL:-}" \
            --arg mountpoint "${DEV_MOUNTPOINT:-}" \
            --arg parttype "${DEV_PARTTYPE:-}" \
            --arg problem "$problem" \
            --argjson esp "$(if is_esp_type "${DEV_PARTTYPE:-}"; then printf true; else printf false; fi)" \
            '{dev: $dev, size: $size, fstype: $fstype, label: $label,
              mountpoint: $mountpoint, parttype: $parttype, is_esp: $esp,
              refusal: (if $problem == "" then null else $problem end)}'
    done < <(disk_partitions "$1")
}

# _describe_takeover <disk> -> the --keep-esp shape for that disk: what a
# takeover keeps, what it deletes, and the installer's own sentence for a
# confirm screen. `available` is the same rule the console refuses on
# (takeover_refusal), and `sentence` is the paragraph show_plan spells out as
# rows - a window renders it, never rewrites it.
_describe_takeover() {
    local disk=$1 refusal='' keeps='' sentence='' deletes
    refusal=$(takeover_refusal "$disk" 2>/dev/null || true)
    deletes=$(takeover_deletes "$disk" | cut -d'|' -f1 | jq -R -s -c 'split("\n") | map(select(. != ""))')
    if [[ -z $refusal ]]; then
        keeps=$(takeover_keeps "$disk")
        sentence=$(takeover_sentence "$disk" 2>/dev/null || true)
    fi
    jq -nc \
        --arg keeps "$keeps" \
        --arg sentence "$sentence" \
        --arg refusal "$refusal" \
        --argjson deletes "$deletes" \
        '{available: ($refusal == ""),
          keeps: (if $keeps == "" then null else $keeps end),
          deletes: $deletes,
          sentence: (if $sentence == "" then null else $sentence end),
          refusal: (if $refusal == "" then null else $refusal end)}'
}

# _describe_disks -> NDJSON, one object per whole disk the installer can see.
#
# list_target_disks' fifth field says whether the disk carries the live session.
# It is carried as `medium`, because a window must not decide that for itself by
# comparing a device name: a stick is the medium, and a partition of a disk can
# be too.
_describe_disks() {
    local dev size model free medium problem parts have takeover
    while IFS='|' read -r dev size model free medium; do
        [[ -n $dev ]] || continue
        problem=$(target_problem "$dev" 2>/dev/null || true)
        have=$(disk_free_bytes "$dev" 2>/dev/null || true)
        parts=$(_describe_partitions "$dev" | jq -s -c '.')
        takeover=$(_describe_takeover "$dev")
        jq -nc \
            --arg dev "$dev" \
            --arg size "${size:-?}" \
            --arg model "${model}" \
            --arg free "${free:-none}" \
            --arg medium "${medium#medium=}" \
            --argjson free_bytes "${have:-0}" \
            --arg problem "$problem" \
            --argjson partitions "$parts" \
            --argjson takeover "$takeover" \
            '{dev: $dev, size: $size,
              model: (if $model == "" or $model == "?" then null else $model end),
              free: $free,
              medium: ($medium == "yes"),
              free_bytes: $free_bytes,
              refusal: (if $problem == "" then null else $problem end),
              takeover: $takeover,
              partitions: $partitions}'
    done < <(list_target_disks)
}

# _describe_esps -> NDJSON, one object per ESP on the machine, with the reasons
# it cannot be used (if any) already rendered as the installer words them.
_describe_esps() {
    local dev size fstype label mountpoint problem room
    while IFS='|' read -r dev size fstype label mountpoint; do
        [[ -n $dev ]] || continue
        problem=$(esp_problem "$dev" 2>/dev/null || true)
        room=$(esp_room_problem "$dev" 2>/dev/null || true)
        jq -nc \
            --arg dev "$dev" \
            --arg size "${size:-?}" \
            --arg fstype "${fstype:-?}" \
            --arg label "${label:-}" \
            --arg mountpoint "${mountpoint:-}" \
            --arg problem "$problem" \
            --arg room "$room" \
            '{dev: $dev, size: $size, fstype: $fstype, label: $label,
              mountpoint: $mountpoint,
              refusal: (if $problem == "" then null else $problem end),
              room_refusal: (if $room == "" then null else $room end)}'
    done < <(esp_candidates)
}

# describe_json -> the whole document on stdout, formatted for a person to read
# in a terminal and still a single JSON value for a program to parse.
#
# `encryption` is the same shape as everything else here: the capability comes
# from encryption_refusal (crypt.sh), so a window that greys out the question
# shows the console's own sentence, and the two defaults come from
# encryption_default_for_role, so a window pre-selects what the console would.
describe_json() {
    local firmware loader live disks esps roots refused=''
    local enc_server=false enc_client=false
    local net_up=false net_refusal=''
    local kb_layout kb_live kb_choices
    firmware=$(firmware_mode)
    loader=$(boot_loader)
    live=$(live_medium_disk || true)
    refused=$(encryption_refusal "$firmware" 2>/dev/null || true)
    # The link, as `ensure_network` itself sees it: an install fetches `base` and
    # the role's packages from the mirrors, so a machine with no route and no
    # resolver cannot start one at all. A window that shows this fact can ask for
    # Wi-Fi before the disk question, which is where the console asks it; the
    # sentence is `no_link_message`'s own.
    if network_in_live_env; then
        net_up=true
    else
        net_refusal=$(no_link_message 2>/dev/null || true)
    fi
    if [[ $(encryption_default_for_role server) == y ]]; then enc_server=true; fi
    if [[ $(encryption_default_for_role client) == y ]]; then enc_client=true; fi
    # The keyboard layout: the question's default (the live session's own, or
    # OTTER_KEYBOARD_LAYOUT), and every layout this image carries so a window can
    # say "no such layout" from data instead of inventing the list. An image
    # without localectl answers nothing and the window then checks nothing.
    kb_layout=$KEYBOARD_LAYOUT
    kb_live=$(live_keymap)
    kb_choices=$(list_keymaps | jq -R -s -c 'split("\n") | map(select(. != ""))')
    disks=$(_describe_disks | jq -s -c '.')
    esps=$(_describe_esps | jq -s -c '.')
    roots=$(otter_root_parts | cut -d'|' -f1 | jq -R -s -c 'split("\n") | map(select(. != ""))')
    jq -n \
        --argjson schema "$DESCRIBE_SCHEMA" \
        --arg firmware "$firmware" \
        --arg bootloader "$loader" \
        --arg live "$live" \
        --argjson disks "$disks" \
        --argjson esps "$esps" \
        --argjson roots "$roots" \
        --arg refused "$refused" \
        --argjson enc_server "$enc_server" \
        --argjson enc_client "$enc_client" \
        --argjson net_up "$net_up" \
        --arg net_refusal "$net_refusal" \
        --arg kb_layout "$kb_layout" \
        --arg kb_live "$kb_live" \
        --argjson kb_choices "$kb_choices" \
        '{schema: $schema,
          firmware: $firmware,
          bootloader: $bootloader,
          live_medium: (if $live == "" then null else $live end),
          disks: $disks,
          esp_candidates: $esps,
          otter_roots: $roots,
          encryption: {
            supported: ($refused == ""),
            refusal: (if $refused == "" then null else $refused end),
            defaults: {server: $enc_server, client: $enc_client}},
          network: {
            up: $net_up,
            refusal: (if $net_refusal == "" then null else $net_refusal end)},
          keyboard: {
            layout: $kb_layout,
            live: $kb_live,
            choices: $kb_choices,
            hint: "the layout the console, the desktop and the initramfs type with; localectl list-keymaps prints every one this image carries"}}'
}
