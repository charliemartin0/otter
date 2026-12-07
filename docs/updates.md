# Keeping a machine current

`otter-update` is one command that answers "is anything out of date here" and,
when asked, applies it - including the one step it is easy to forget: the kit
image is rebuilt **after** the packages that build it, so a server never runs a
kit from a definition nothing ships any more.

There are two roles on one machine's side of the tailnet:

| Role | What `apply` does |
| --- | --- |
| `server` | upgrade the packages, then rebuild the kit image if its build inputs changed, then restart the kit |
| `client` | upgrade the packages; there is no kit image here |

The role comes from `/etc/otter/host.conf` (`OTTER_ROLE`), which the installer
writes. A machine with no usable role and an `otter-holt` kit is treated as a
server.

```sh
sudo otter-update check            # anything to do?
sudo otter-update check --json     # the same answer, for otter-status or a script
sudo otter-update apply            # asks, then does it
sudo otter-update apply --yes      # does it without asking
sudo otter-update apply --dry-run  # the transaction and the image decision, changing nothing
```

## What `check` tells you

- The Otter release the machine runs: version, package release and build date
  from `/usr/lib/otter/version`.
- The kit image: its tag, the `otter-holt` release it was built from, its Docker
  ("Dock") version and its build date, from the image's own labels.
- Every package in the update set, with the version it has and the version it
  would get, marked `[otter]` or `[distro]`.
- Whether applying would rebuild the kit image, and if so whether that is because
  a packaged input changed (and which file) or because `otter-holt` itself is in
  the update.
- `notes`: the things a person has to know that the numbers do not carry - a
  repository that could not be reached, a `[otter]` repo that is the ISO's frozen
  copy, a kernel update that wants a reboot.

`check` and `--dry-run` **change nothing**. pacman's sync databases are
downloaded into a temporary directory whose `local` database is a symlink to the
real one, so the answer is a real answer about the real machine and
`/var/lib/pacman` is never written. (This is the same trick `checkupdates` uses.)

## What `apply` does, in this order

1. **Refresh the repositories**, then resolve the transaction. The plan is the
   same one `--dry-run` printed, with the same image decision.
2. **Upgrade the system**: `pacman -Syu`.
3. **Decide about the kit image**, from the *new* packages: `otter-holt image`
   re-reads the packaged build context and compares it with the labels in the
   image the kit currently runs.
4. **Rebuild it only when something the image is built from changed**, and switch
   to the new image only after it builds *and* starts - `otter-holt rebuild`
   does that, and it is where the safety lives (next section).
5. **Restart the kit** if it was running, so `holt.service` runs the new image.
6. **Report in one block**: how many packages moved, what the Otter release is
   now, what the image is now, and what happened to the unit.

`apply --dry-run` prints the same plan and the same image decision and stops.
`--rebuild-image` rebuilds even when the inputs are unchanged; that is the way to
re-resolve the floating Dock and Debian packages inside the kit without waiting
for a package to change.

## The kit image can never be left broken

This is the property the whole design is shaped around.

`otter-holt rebuild` never builds into the tag the kit runs:

1. It builds to `<image>-<otter-holt version>-<inputs hash>`, for example
   `otter-holt:local-0.1.0-5-1a2b3c4d`.
2. It **runs the new image** (`capy --version` inside it). An image that builds
   but cannot start is not allowed to become the kit.
3. Only then does it move `otter-holt:local` to the new image, having first kept
   the image it replaces under the fixed name `otter-holt:local-previous`.
4. Only then does it restart `holt.service`. A running container keeps the image
   it started with, so until that restart the kit is still served by the old
   image; after it, by the new one.

So there are three outcomes and each one is safe:

| Outcome | What the kit runs |
| --- | --- |
| build fails | the previous image, untouched: `otter-holt:local` was never moved |
| build succeeds, the new image cannot start | the previous image, untouched, and the half-built tag is removed |
| build and start succeed, restart fails | the new image, and `apply` exits 5 saying the unit is down (`systemctl status holt`) |

A failed `apply` leaves the system packages upgraded - pacman has no rollback -
but it never leaves a half-built image behind, and the kit keeps serving. Re-run
`sudo otter-update apply` after fixing the cause; it picks the remaining work up.

## Rolling back

The image, when the new one turns out to be worse than the old one:

```sh
sudo otter-holt rollback     # otter-holt:local <-> otter-holt:local-previous, then restart the unit
```

That is a tag swap, not a build: `rollback` twice returns to where you started,
and `otter-holt image` shows which release is which. One successful rebuild
always leaves exactly one previous image, so the way back exists from the moment
a new image first serves.

The packages, when an upgrade broke something: pacman keeps the old artifacts in
`/var/cache/pacman/pkg`, so

```sh
sudo pacman -U /var/cache/pacman/pkg/otter-holt-0.1.0-4-any.pkg.tar.zst
sudo otter-update apply        # rebuild the image from the restored package if the old one is gone
```

## `check --json`

One JSON document on stdout, and nothing else. Human-readable text goes to
stderr. The shape is versioned: `schema` is `1`, and a field is never given a new
meaning within a schema version - a new field is additive.

```json
{
  "schema": 1,
  "generated_at": "2026-12-07T10:11:12Z",
  "hostname": "raft-server",
  "role": "server",
  "up_to_date": false,
  "finished": true,
  "current": {
    "version": "0.1.0",
    "release": "0.1.0-1",
    "build_date": "2026-12-05T20:00:00Z"
  },
  "available": {
    "version": "0.1.0",
    "release": "0.1.0-2",
    "build_date": null,
    "count": 2,
    "otter_count": 2,
    "distro_count": 0,
    "packages": [
      { "name": "otter-holt", "current": "0.1.0-4", "available": "0.1.0-5", "repo": "otter" },
      { "name": "otter-release", "current": "0.1.0-1", "available": "0.1.0-2", "repo": "otter" }
    ]
  },
  "image_rebuild_required": true,
  "image_version": {
    "tag": "otter-holt:local",
    "version": "0.1.0-4",
    "build_date": "2026-12-05T22:10:00Z",
    "image_id": "sha256:3f2a…",
    "dock": "capy 0.11.0"
  },
  "image_changes": ["Containerfile"],
  "image": { "...": "the otter-holt image document, below" },
  "source": {
    "otter_server": "http://10.0.2.2:8099",
    "otter_is_local_copy": false
  },
  "notes": []
}
```

| Field | Meaning |
| --- | --- |
| `role` | `server`, `client`, or `unknown` when `host.conf` has no role |
| `up_to_date` | nothing to apply: no package in the transaction and no image rebuild |
| `finished` | the answer is complete. `false` when a database could not be refreshed, the transaction would not resolve, or the image could not be read - `check` then exits 2 |
| `current.*` | the running release, from `/usr/lib/otter/version` (or `os-release` on a machine that predates it) |
| `available.version` / `.release` | the Otter release that would be running after `apply` - the `otter-release` package in the transaction, or the current one if that package is not moving |
| `available.build_date` | `null` until applied: the release's build date arrives with the package |
| `available.count` | packages in the transaction (upgrades and new dependencies) |
| `available.packages[].current` | installed version, or `-` for a package that would be new |
| `image_rebuild_required` | applying would rebuild the kit image |
| `image_version` | the image the kit runs now; `null` on a client or before the first build |
| `image_changes` | the packaged image inputs that differ from the image |
| `image` | `otter-holt image --json`, unchanged, for anything this summary drops |
| `source.otter_is_local_copy` | `[otter]` points at a path on this machine, which never receives new packages |
| `notes` | sentences; every one is also printed by the human `check` |

`otter-status` consumes `up_to_date`, `available`, `image_rebuild_required` and
`image_version`; `finished` and `notes` are what it needs to say "cannot tell"
instead of "fine".

## Exit codes

`check`:

| Code | Meaning |
| --- | --- |
| 0 | current: nothing to apply |
| 10 | something to apply (non-zero, so `if ! otter-update check; then …; fi` works) |
| 2 | could not tell: a repository was unreachable, the transaction would not resolve, or the image could not be read |

`apply`:

| Code | Meaning | What was changed |
| --- | --- | --- |
| 0 | done | everything, or nothing because there was nothing to do |
| 2 | failed | the upgrade failed, or the update set was not known: the image was not touched |
| 3 | partial | the packages were upgraded, the kit image was **not** switched; the kit keeps serving the image it had |
| 4 | declined | nothing (no `--yes` and no terminal, or the answer was not yes) |
| 5 | partial | the image was switched, but `holt.service` did not come back; `systemctl status holt` |

10 rather than 1 is deliberate: `1` is what a shell reports for a command that
could not run, and a script wants to tell "updates are waiting" apart from "the
check broke".

## Versions live in two files, and both are read, not guessed

| What | Where | Written by |
| --- | --- | --- |
| the running system | `/usr/lib/otter/version` (`OTTER_VERSION`, `OTTER_RELEASE`, `OTTER_BUILD_DATE`) | the `otter-release` package, from its own `pkgver`/`pkgrel` |
| the kit image | image labels `io.otter.holt.version`, `io.otter.holt.inputs`, `io.otter.holt.built` | `otter-holt rebuild`, from the package it builds |

`otter-holt image --json` turns the labels into a document - present, image id,
the release it was built from, its build date, its Dock version, the inputs hash,
which inputs changed, whether a rebuild is required and why, the tag the next
build would use, and the previous image kept for rollback:

```sh
sudo otter-holt image            # the same thing in four lines a person reads
sudo otter-holt image --json     # what otter-update and otter-status read
```

`otter-holt doctor` reports the image age and points at `rebuild` when it is
stale; it does not decide about updates.

## Where packages come from, and the trap on an installed machine

The ISO bakes its own package repository into the image at
`/usr/share/otter/repo`, and the installer copies it to the installed machine so
`[otter]` keeps resolving offline. That copy is a **snapshot**: it never receives
a new package. A machine left on it will report "up to date" for ever, which is
exactly the silent rot this command exists to end - so `check` says so:

```
  note  the [otter] repo is a local copy (file:///usr/share/otter/repo): Otter
        packages never update from it. Point [otter] at the distro's package
        server - see docs/updates.md
```

Point `[otter]` in `/etc/pacman.conf` at the repository the release publishes,
then `sudo pacman -Syu` once by hand to prove it resolves:

```ini
[otter]
SigLevel = Optional
Server = http://<the distro's package server>
```

`otter-update` uses whatever `[otter]` is configured: it never rewrites pacman's
configuration. Distro packages (`[cachyos]`, `[core]`, `[extra]`) come from the
mirrorlists as usual.

## What this does not do

- **No reboot.** A kernel or initramfs update lands on disk and wants a reboot;
  `check` says so in a note, and nothing here reboots a machine out from under
  whatever is running on the kit.
- **No AUR, no flatpak.** `otter-apps` owns applications; this owns the system
  packages and the kit image.
- **No Dock pinning.** The kit image resolves Dock's stable channel and Debian
  packages at build time, so a rebuild can move them. That is visible as the
  Dock version in `check` and in `otter-holt doctor`, and a version that turns
  out worse is one `otter-holt rollback` away.
- **No client kit.** A client runs no container: `apply` there is packages only.
- **No image pruning beyond the previous one.** A kit image is about 1.1 GB. The
  current image and the one it replaced are kept; older build tags are removed
  after a successful switch.

## When it goes wrong

| What you see | What it means |
| --- | --- |
| `check` exits 2 and a note names a repository | that repository could not be read; nothing was changed. Fix the network or the `[otter]` URL |
| `apply` exits 3 and says `NOT switched` | the packages went in, the image build did not. The reason is above the summary (usually a real build error). The kit is still serving. Fix and re-run |
| `apply` exits 5 | the image switched but `holt.service` is not active: `systemctl status holt`, `journalctl -u holt`, `sudo otter-holt doctor` |
| `apply` exits 4 | it asked and nobody said yes; nothing was changed |
| `otter-holt rebuild` says "nothing to rebuild" | the image already matches the packaged inputs. `--force` builds anyway |
| a `.pacnew` appears for `holt.conf` | an upgrade changed a default; the machine's value is still in `holt.conf` |
