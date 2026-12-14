#!/usr/bin/env bash
# reinstall-doc.sh - write docs/reinstall.md, or prove it still matches the code.
#
# A milestone's runbook is read by a person sitting in front of a machine that
# is about to be erased, so it cannot be prose that drifted away from the
# installer it describes. The part that has to be exact - the flags, the
# questions, the phases, and the artifact's name and sha256 - is generated from
# the installer itself and from the release record, and `--check` (run in CI)
# fails when the committed file no longer matches.
#
# The rest of the page is written for this machine: what is on its disk now,
# what lives in this home directory and nowhere else, and what to do when the
# machine does not come back up. `--write` measures those; `--check` compares
# only the generated contract, because a backup list is evidence about a
# machine, not a claim about this repository.
#
# usage: scripts/reinstall-doc.sh [--write | --check] [--out FILE]
#                                 [--iso-name NAME --iso-sha256 SHA --iso-size BYTES --run N]
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
out=$repo_root/docs/reinstall.md
mode=check
prog=reinstall-doc

iso_name=''
iso_sha=''
iso_size=''
run=''

die() {
    printf '%s: %s\n' "$prog" "$*" >&2
    exit 1
}

while (($#)); do
    case $1 in
        --write) mode=write ;;
        --check) mode=check ;;
        --out)
            shift
            out=${1:-}
            [[ -n $out ]] || die "--out needs a path"
            ;;
        --iso-name)
            shift
            iso_name=${1:-}
            ;;
        --iso-sha256)
            shift
            iso_sha=${1:-}
            ;;
        --iso-size)
            shift
            iso_size=${1:-}
            ;;
        --run)
            shift
            run=${1:-}
            ;;
        --iso)
            # The artifact itself, measured rather than quoted: the size and the
            # hash are the ISO's own, not a number copied from somewhere.
            shift
            iso_file=${1:-}
            [[ -f ${iso_file:-} ]] || die "--iso needs a file that exists"
            iso_name=$(basename -- "$iso_file")
            iso_size=$(stat -c %s -- "$iso_file")
            iso_sha=$(sha256sum -- "$iso_file" | awk '{print $1}')
            ;;
        -h | --help)
            sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) die "unknown argument '$1' (try --help)" ;;
    esac
    shift
done

# The installer's own usage text, as a person on the console sees it. It is run
# from a temporary install layout, because the script resolves its libraries as
# /usr/bin/otter-installer's sibling - which is the packaged shape, not the
# checkout's.
installer_help() {
    local tmp
    tmp=$(mktemp -d)
    install -d "$tmp/bin" "$tmp/lib"
    ln -s -- "$repo_root/pkg/otter-installer/lib" "$tmp/lib/otter-installer"
    cp -- "$repo_root/pkg/otter-installer/otter-installer" "$tmp/bin/otter-installer"
    HOME=${HOME:-/nonexistent} bash "$tmp/bin/otter-installer" --help 2>/dev/null
    local rc=$?
    rm -rf -- "$tmp"
    return $rc
}

# The questions the installer asks, in the order it asks them: every ask() call
# with a literal prompt. A question the runbook does not quote is a runbook that
# cannot be followed at the console.
installer_questions() {
    local fn file body
    # The order the console sees: the network comes before a disk is offered,
    # and the ESP question only exists when the machine has more than one.
    for fn in confirm_recorded_plan ensure_network choose_admin_password choose_target choose_esp choose_role \
              choose_hostname choose_keyboard choose_encryption luks_read_new_passphrase \
              luks_ask_passphrase; do
        case $fn in
            confirm_recorded_plan) file=$repo_root/pkg/otter-installer/lib/state.sh ;;
            ensure_network) file=$repo_root/pkg/otter-installer/lib/network.sh ;;
            choose_admin_password) file=$repo_root/pkg/otter-installer/lib/target.sh ;;
            luks_read_new_passphrase | luks_ask_passphrase) file=$repo_root/pkg/otter-installer/lib/crypt.sh ;;
            *) file=$repo_root/pkg/otter-installer/otter-installer ;;
        esac
        body=$(sed -n "/^${fn}()/,/^}/p" "$file" 2>/dev/null || true)
        [[ -n $body ]] || continue
        sed -nE 's/.*ask(_secret|_yn|_word)? "([^"]+)".*/\2/p' <<<"$body"
    done | awk '!seen[$0]++'
}

# A question the code asks and this list does not name is the drift the check
# exists for: fail the generator rather than write a runbook that skips it.
assert_questions_known() {
    local asked named
    asked=$(grep -hoE 'ask(_secret|_yn|_word)? "[^"]+"' \
        "$repo_root/pkg/otter-installer/otter-installer" \
        "$repo_root"/pkg/otter-installer/lib/*.sh 2>/dev/null |
        sed -E 's/^ask(_secret|_yn|_word)? "//; s/"$//' | sort -u || true)
    named=$(installer_questions | sort -u)
    local missing
    missing=$(comm -23 <(printf '%s\n' "$asked") <(printf '%s\n' "$named"))
    [[ -z $missing ]] || {
        printf '%s: the installer asks a question this page does not list:\n%s\n' "$prog" "$missing" >&2
        return 1
    }
}

installer_phases() {
    sed -nE 's/^PHASES=\((.*)\)$/\1/p' "$repo_root/pkg/otter-installer/lib/state.sh" |
        tr ' ' '\n' |
        sed "/^'*done'*$/d" |
        tr -d "'" |
        sed '/^$/d'
}

# --- the artifact -----------------------------------------------------------
# Recorded once per milestone by scripts/milestone-artifact.sh, and read back
# here so the page and the release message cannot disagree.

recorded_artifact() {
    [[ -r $out ]] || return 1
    sed -n 's/^<!-- artifact: \(.*\) -->$/\1/p' "$out" | head -n1
}

if [[ -z $iso_name ]]; then
    record=$(recorded_artifact 2>/dev/null || true)
    if [[ -n $record ]]; then
        # Read the recorded values out by name; the page is a file in the tree,
        # and a runbook generator does not execute one.
        iso_name=$(sed -n 's/.* name=\([^ ]*\).*/\1/p' <<<"$record")
        iso_sha=$(sed -n 's/.* sha256=\([^ ]*\).*/\1/p' <<<"$record")
        iso_size=$(sed -n 's/.* size=\([0-9]*\).*/\1/p' <<<"$record")
        run=$(sed -n 's/.* run=\(.*\)$/\1/p' <<<"$record")
    fi
fi

human_size() {
    local bytes=${1:-0}
    awk -v b="$bytes" 'BEGIN {
        split("B K M G", unit, " ");
        i = 1;
        while (b >= 1024 && i < 4) { b /= 1024; i++ }
        printf "%d%s\n", b, unit[i];
    }'
}

# --- the generated contract -------------------------------------------------
#
# Everything between the markers is compared by --check. It holds only facts the
# code or the release record supplies, so a check that passes means the page
# still describes this installer.

contract() {
    local phases
    phases=$(installer_phases | tr '\n' ' ')
    echo '<!-- generated:contract:begin -->'
    echo
    echo '## The artifact'
    echo
    echo '| | |'
    echo '| --- | --- |'
    if [[ -n $iso_name ]]; then
        echo "| ISO | \`$iso_name\` |"
        echo "| size | $iso_size bytes ($(human_size "${iso_size:-0}") MiB) |"
        echo "| sha256 | \`$iso_sha\` |"
        [[ -n $run ]] && echo "| CI run | $run |"
    else
        echo '| ISO | not named yet: this page is regenerated with the milestone artifact (`scripts/milestone-artifact.sh <run-id> --write`) |'
    fi
    echo
    if [[ -n $iso_name ]]; then
        echo 'Check it before you boot it:'
        echo
        echo '```'
        echo "sha256sum $iso_name"
        echo '```'
        echo
    fi
    echo '## What the installer asks'
    echo
    echo 'Most questions have a default that Enter accepts; passwords require an answer. This is the list the'
    echo 'installer prints on the console, in order:'
    echo
    while IFS= read -r question; do
        [[ -n $question ]] && printf -- '- `%s`\n' "$question"
    done < <(installer_questions)
    echo
    echo '## The flags, as `otter-installer --help` prints them'
    echo
    echo '```'
    installer_help | sed -n '/^usage:/,$p' | awk 'NF || seen { print } NF { seen = 1 }'
    echo '```'
    echo
    echo "## The phases it runs: ${phases% }"
    echo
    echo 'A phase that finished is recorded on the target disk, so a failure is'
    echo 'continued with `otter-installer --resume` rather than started again. A'
    echo 'finished install is offered `--force` instead, which is the reinstall.'
    echo
    echo '<!-- generated:contract:end -->'
}

# --- this machine -----------------------------------------------------------

disk_inventory() {
    lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,MOUNTPOINTS 2>/dev/null |
        sed 's/[[:space:]]*$//' |
        awk 'NR == 1 || $3 != "loop"'
}

local_only() {
    local path
    {
        echo '| what | where | size | why it is not on the other side |'
        echo '| --- | --- | --- | --- |'
        for path in "$HOME/Projects/otter" "$HOME/.capy/worktrees" "$HOME/.capy/drive" \
            "$HOME/.ssh" "$HOME/.config/gh" "$HOME/.config/Capy" "$HOME/.config/chromium" \
            "$HOME/.config/mozilla" "$HOME/.config/net.imput.helium"; do
            [[ -e $path ]] || continue
            printf '| `%s` | `%s` | %s | %s |\n' "${path#"$HOME"/}" "$path" \
                "$(du -sh -- "$path" 2>/dev/null | awk '{print $1}')" "$(why "$path")"
        done
        local f
        for f in "$HOME"/*.png "$HOME"/*.stripped; do
            [[ -e $f ]] || continue
            printf '| `%s` | `%s` | %s | a file in the home directory: nothing regenerates it |\n' \
                "${f#"$HOME"/}" "$f" "$(du -sh -- "$f" 2>/dev/null | awk '{print $1}')"
        done
    }
}

why() {
    case $1 in
        */Projects/otter) printf 'the main checkout: unpushed branches and stashes live only here' ;;
        */.capy/worktrees) printf 'one worktree per crew thread: uncommitted work is not in any remote' ;;
        */.capy/drive) printf 'the crew drive: every report, plan and handoff the crew has written' ;;
        */.ssh) printf 'this machine keys; a key that is not backed up is a key to revoke' ;;
        */.config/gh) printf 'gh auth for both GitHub accounts: re-login after the reinstall, do not copy the token' ;;
        */.config/Capy) printf 'the Capy app config and its cache; the AppImage itself is at /opt/capy' ;;
        */.config/net.imput.helium) printf 'browser profile: sessions and passwords if you let it save them; bookmarks have a server copy (otter-bookmarks)' ;;
        */.config/chromium | */.config/mozilla) printf 'browser profile: bookmarks, sessions, passwords if you let it save them' ;;
        *) printf '' ;;
    esac
}

# --- the page ---------------------------------------------------------------

render() {
    cat <<'EOF'
<!-- generated by scripts/reinstall-doc.sh; do not edit by hand.
     scripts/reinstall-doc.sh --check fails in CI when the flags, the questions,
     the phases or the artifact below no longer match this tree. -->
EOF
    if [[ -n $iso_name ]]; then
        echo "<!-- artifact: name=$iso_name sha256=$iso_sha size=$iso_size run=$run -->"
    fi
    cat <<'EOF'

# Reinstalling Otter

One page, written for the person at the machine. A milestone is installed by
erasing this disk and installing onto it again, so the page starts with what
will be lost, then how to boot, what the installer asks, and what a finished
machine looks like.

> **Record (2026-12-09, merged as `abda732`):** this page and `otter-verify`
> landed on green CI and the generated-page check, **not** on a walked
> reinstall. Nobody has yet installed twice into a guest with this code, so the
> acceptance item for this page is a real reinstall: an install over an existing
> Otter, exactly one Otter entry on the ESP, the ISO partition intact, and
> `otter-verify` green on the result. This paragraph is replaced when that proof
> exists — it is not a caveat to live with.

EOF
    contract
    cat <<'EOF'

## Before you touch anything: back up what is only here

The install erases every partition on the disk: the ESP, the other operating
system beside Otter, Otter's own root and the FAT32 partition that holds this
ISO. Nothing below is copied anywhere for you, and none of it is recoverable
from the new system.

Measured on this machine when this page was written:

EOF
    local_only
    cat <<'EOF'

**Bookmarks are the one exception in that table.** Helium's bookmarks have a
copy on the server, so a reinstall can get them back: once the new machine is
on the tailnet, `otter-bookmarks pull` writes the server's copy into
`~/.config/net.imput.helium/Default/Bookmarks` before Helium has ever started.
Sessions, cookies, saved passwords and the Chromium and Firefox profiles are
still only here, and a pull never touches them. Push first
(`otter-bookmarks push`) if this machine's bookmarks are ahead of the server's
copy; `docs/bookmarks.md` has the commands, the store and the refusals.

The two that are easy to miss:

- **A branch that only exists here.** `git -C ~/Projects/otter branch -vv` marks
  a branch with no upstream as local-only, and the crew's worktrees under
  `~/.capy/worktrees` share that repository: an uncommitted file in one of them
  is nowhere else. Push or copy every one before the reinstall, not after.
- **The Capy app itself.** It lives at `/opt/capy/capy.AppImage`, on the
  partition being wiped, and its download is the only way back. Keep the
  download page open on another machine, and the `~/.config/Capy` directory if
  you want its settings back.

The GUI auth that has to be redone rather than copied: `gh auth login` for both
accounts, `tailscale up` for the tailnet (the key comes from the server), and
the Capy app's own sign-in.

## What this wipes

This machine, as the installer will see it:

```
EOF
    disk_inventory
    cat <<'EOF'
```

The milestone layout it leaves behind is one disk with three partitions, and
nothing else:

| partition | size | what it is |
| --- | --- | --- |
| `p1` | 1 GiB | the EFI system partition: systemd-boot, the kernel and the initramfs, `EFI/otter`. Unencrypted by necessity — the firmware reads it |
| `p2` | the rest | the root filesystem, inside a LUKS2 container: everything else, including `/boot`'s contents after the loader |
| `p3` | 2 GiB | FAT32, label `OTTERISO`: this release's ISO, so the *next* reinstall needs no USB stick |

The encrypted root and the trailing ISO partition are `otter#121` and
`otter#130`; this page is regenerated when they land, and the partition numbers
come from that code, not from this table.

The ESP boots through **systemd-boot, and only systemd-boot** (Charlie,
2026-12-09). An entry is a file: `/loader/entries/otter.conf` names the kernel
and the initramfs on the ESP, and an install rewrites that one file rather than
adding a second. There is no hand-edited menu to get wrong, and `otter-verify`
fails a machine that still carries a second loader or a rescue kernel.

## Boot the installer

Two ways in, and the first one is the milestone's:

**The disk's own ISO (no USB).** Reboot and pick the ISO entry in the
firmware's boot menu (the one whose media is the FAT32 partition, not the
installed root's entry). It boots with `copytoram=y`, so the
whole live session is in RAM before the installer starts. That is what makes it
safe to erase the disk the ISO is on: the installer refuses a whole-disk install
from a medium it is still reading from, and the refusal names `copytoram=y`.

**A USB stick (the recovery path, and the first install).** Write the ISO and
check it:

```
sudo dd if=otter-<version>-x86_64.iso of=/dev/sdX bs=4M oflag=sync status=progress
sync && sha256sum -c SHA256SUMS     # against the sha256 at the top of this page
```

Boot the stick in UEFI mode (the firmware menu: F12 on this machine). BIOS mode
cannot install beside anything, and the whole-disk path here assumes UEFI.

## Answer the questions

The installer starts by itself on `tty1` and on the serial console. The
questions, their defaults and the flags that replace them are the generated
section above; the three things worth thinking about:

- **The target.** Choose the whole disk, and read the erasure list it prints
  before it writes: it names every partition on it and what each one was. A
  partition answer installs beside what is there instead; that path still works
  and is what the current machine is.
- **The role.** `client` for this laptop. The server role is a different machine.
- **The passphrase.** The encrypted root's passphrase is asked by the installer
  and typed again at every boot. It is not recoverable: no key file, no
  recovery key in this milestone. Write it down before the install, not after.

On a disk that already carries an Otter install, `--force` is not a silent
"same again": it prints the answers the last install recorded (role, host name,
admin, target) and asks. Enter takes them; anything else discards the record and
asks every question, so a changed keyboard layout or host name is an answer
this run gets, not one it inherits. `--auto` is the only path that keeps the
record without asking, because it has nobody to ask.

The plan screen waits ten seconds before it touches the disk; Ctrl-C there stops
with everything unchanged.

## While it runs

Five recorded phases (partition, base, packages, configure, bootloader), each
printed as it starts, then a summary screen. The admin password is chosen before
disk writes and kept at `/root/otter-initial-password` (root only) for resume.
The machine reboots into itself; the ISO is not needed again.

## When it does not come back

The ESP is rewritten by the install, so there is no old bootloader to fall
back to. Work through these in order; each one is a command, not a guess.

**1. The machine is at the firmware's boot menu.** Pick `Otter`. If the menu
does not list it, the firmware's NVRAM entry is gone (a firmware update or a
CMOS reset loses it) - boot the ISO instead and go to step 3.

**2. The machine boots, but the Otter entry leads nowhere (a blank screen, a
kernel panic, "not a valid kernel image").** The entry is a file, and the
files it names are the claim:

```
mount /dev/nvme0n1p1 /boot            # the ESP
ls /boot/loader/entries/              # otter.conf (the root) and otter-iso.conf
cat /boot/loader/entries/otter.conf   # linux/initrd lines, paths on the ESP
ls -l /boot/vmlinuz-* /boot/initramfs-*.img /boot/EFI/otter/iso/
```

Two entries is correct: `otter.conf` starts the installed root, `otter-iso.conf`
boots the ISO on p3 and is the reinstall's way in. Exactly one entry may name a
`root=` device; the ISO entry names `img_loop=` instead.

If the kernel or the initramfs is missing, the install was interrupted between
building them and writing the entry. Boot the ISO and re-run that one phase:

```
otter-installer --phase bootloader
```

**3. Nothing boots at all, and the disk's own ISO entry is gone too.** Boot a
USB stick with the same ISO (the recovery path), then either continue the
interrupted install or rebuild the boot chain:

```
otter-installer --resume          # continues the recorded plan
otter-installer --phase bootloader  # rebuilds kernel, initramfs and the entry
bootctl --esp-path=/boot install    # only if systemd-boot itself is missing
efibootmgr -c -d /dev/nvme0n1 -p 1 -L Otter \
    -l '\EFI\systemd\systemd-bootx64.efi'   # only if the firmware entry is gone
```

A systemd-boot install also writes `/boot/EFI/BOOT/BOOTX64.EFI`, the
removable-media path: a machine whose NVRAM entry was lost still boots the
disk through that file, so firmware that offers "removable device" is a way in.

**4. It boots to the passphrase prompt and the passphrase is rejected.** The
initramfs types in its own keyboard layout, not the desktop's. Boot the ISO,
mount the installed root at `/mnt`, and ask which of the three places disagrees:

```
cryptsetup open /dev/nvme0n1p2 otter   # the passphrase, then:
mount /dev/mapper/otter /mnt
OTTER_VERIFY_ROOT=/mnt otter-verify --check keymap
```

Then re-run the install (which writes one layout to all three places), or, once
the layout files are right, `otter-installer --phase bootloader` rebuilds the
initramfs that carries it.

A machine that needed a rescue shell to get through any of this is a defect in
this page, not in the person following it: file it against
`charliemartin0/otter`.

## After the reboot: what a finished machine looks like

- The KDE login screen, branded Otter; log in as the admin account.
- No serial getty looping in the journal (`console=tty0` only, `otter#108`).
- `otter-verify` runs, and every line is `PASS` except the ones that wait for a
  person: the tailnet join and the app set.

```
sudo otter-verify
```

The twelve checks it makes: role, release identity, encryption, the boot chain
(one Otter entry whose kernel and initramfs are on the ESP, no stale second
loader and no rescue kernel, the ISO partition bootable by PARTUUID), the keyboard in three
places, locale, the serial console, the tailnet, pairing, the kit, the default
apps, and the power profile. `SKIP` means the check does not apply to this role;
`FAIL` exits non-zero and names what to do.

Then join the tailnet, with the key the server prints:

```
sudo otter-client join <key>       # on a server: sudo otter-raft add-client
otter-client find
sudo otter-apps install --defaults --yes
sudo otter-verify                  # now the tailnet line is PASS too
```
EOF
}

assert_questions_known || exit 1
tmp=$(mktemp)
trap 'rm -f -- "$tmp"' EXIT
render >"$tmp"

if [[ $mode == write ]]; then
    install -d "$(dirname -- "$out")"
    mv -- "$tmp" "$out"
    trap - EXIT
    printf '%s: wrote %s\n' "$prog" "$out"
    exit 0
fi

[[ -r $out ]] || die "$out does not exist: run '$0 --write' first"
contract_of() {
    sed -n '/<!-- generated:contract:begin -->/,/<!-- generated:contract:end -->/p' "$1"
}
if diff -u <(contract_of "$out") <(contract_of "$tmp") >/tmp/reinstall-doc.diff 2>&1; then
    printf '%s: %s matches the installer\n' "$prog" "${out#"$repo_root"/}"
    exit 0
fi
cat /tmp/reinstall-doc.diff >&2
printf '%s: %s no longer matches this tree: run scripts/reinstall-doc.sh --write\n' "$prog" "$out" >&2
exit 1
