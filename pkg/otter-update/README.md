# otter-update

One command to keep an Otter machine current: the packages first, then the kit
image - rebuilt only when something it is built from changed, and switched only
after the new image builds and starts.

**The operator documentation, including the `--json` contract and every exit
code, is [`docs/updates.md`](../../docs/updates.md).** This file is the
package's own notes: what it owns, and what it deliberately leaves alone.

## What the package owns

| Path | What it is |
| --- | --- |
| `/usr/bin/otter-update` | `check` and `apply` |
| `/usr/share/doc/otter-update/README.md` | this file |

That is all. It writes no configuration and no state of its own:

- the **role** comes from `/etc/otter/host.conf` (installer-owned),
- the **package sources** come from `/etc/pacman.conf` and are never rewritten,
- the **kit image** belongs to `otter-holt` - this package decides *when* to
  rebuild it and calls `otter-holt rebuild`, which owns *how*.

A client has no `otter-holt`, so it is an `optdepends`, not a dependency: on a
client `apply` is packages only.

## Where the answer comes from

`check` never writes `/var/lib/pacman`: it downloads the sync databases into a
temporary `DBPath` whose `local` database is a symlink to the real one, so pacman
resolves the upgrade exactly as `apply` will and the machine is untouched. The
image side is `otter-holt image --json` - the package that builds the image is
the package that reports what is in it.

## Dependencies

`bash`, `pacman`, `jq` (the JSON document and the image's labels), `coreutils`
(the temporary database, `sha256sum`). No podman, no root for `check`.

## Tests

`tests/run.sh`, run by `makepkg check()` on every build (and therefore by CI's
ISO build). Stubbed `pacman`, `otter-holt` and `systemctl`; no network, no root,
no podman. It covers the two bugs this design exists to prevent: a failed
database refresh being read as "nothing to do", and an image that must be
rebuilt before a kit is allowed to change.

What a stub cannot prove - that a failed build leaves the previous image
serving - is proved on a VM; see `reports/AGEN-25.md` in the crew drive.
