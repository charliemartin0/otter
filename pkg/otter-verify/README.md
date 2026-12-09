# otter-verify

One command that checks the claims an Otter install makes, on the machine the
install made them on. It is the answer to "did the install work?" that does not
depend on the person who walked it remembering what they saw.

    otter-verify                 # every check for this machine's role
    otter-verify --list          # the check names, in order
    otter-verify --check encryption  # one check, and its own exit code
    sudo otter-verify            # the checks that read a block device or the kit's store

Exit `0` when every check passed or did not apply, `1` when any check failed,
`2` on a usage error. `SKIP` is a check that does not apply to this role or
cannot be measured here (no root, a milestone that has not landed yet) — never
a check that failed.

## What it grades

| check | what it means on this machine |
| --- | --- |
| `role` | `/etc/otter/host.conf` names one role, and that role's own package is installed |
| `identity` | `/etc/os-release` is Otter, not the live medium, and agrees with `/usr/lib/otter/version` |
| `encryption` | a client's root is a LUKS2 container; a server's is deliberately not (SKIP) |
| `bootchain` | exactly one Otter entry under `loader/entries` whose kernel and initramfs are on the ESP, no `EFI/limine`/`limine.conf` or rescue kernel left over, and an entry that names the `OTTERISO` partition by PARTUUID |
| `keymap` | one keyboard layout in the console, the desktop and the initramfs |
| `locale` | `LANG` is set, generated in `locale.gen`, and the time zone exists |
| `serial` | a server boots with `console=ttyS0`; a client does not |
| `tailnet` | `tailscaled` is running and this node is on a tailnet |
| `pairing` | a server's kit is paired with Capy (SKIP on a client) |
| `kit` | `holt.service` is active and its image is in the store (SKIP on a client) |
| `apps` | every default item in the app catalog is installed (SKIP on a server) |
| `power` | the role's profile is in force through `power-profiles-daemon` — or a deliberate choice (`manual`, or the AC rule off) explains it |

It is read-only: it mounts nothing and writes nothing. A check that cannot see
the evidence says so in its own sentence rather than guessing — an unreadable
LUKS header is "a LUKS container, version not read (run as root)", not a PASS
that hides the gap.

## Why it is allowed to fail

A verification that only passes on a perfect machine verifies nothing. An
unencrypted client, a machine that never joined a tailnet and an initramfs
without a keyboard map are FAILs with the sentence that says what to do about
them, because those are exactly the states a reinstall is meant to end. The
report is useful on a broken machine: it names the break.

## Tests

`pkg/otter-verify/tests/run.sh` builds fixture machines under a temporary root
(`OTTER_VERIFY_ROOT`) and answers `lsblk`, `findmnt`, `pacman`, `tailscale` and
friends through stubs (`OTTER_VERIFY_STUBS`): a milestone client whose every
claim is true, the client as it is today, a LUKS1 root, a healthy server and a
server whose kit failed. No root, no disk, no network.
