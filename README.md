# otter
Agent-worker Linux distro: CachyOS-based ISO with server/client roles

## Build and boot the live ISO

Requires `archiso`, `squashfs-tools`, `libisoburn`, `mtools`, `dosfstools`, and
`qemu-system-x86_64` with KVM. Builds run unprivileged.

```sh
scripts/build-iso.sh          # -> out/otter-<date>-x86_64.iso
scripts/run-qemu.sh           # boots the ISO headless, serial console to a log
```

`scripts/build-iso.sh` is idempotent: it clears its work directory, builds the
distro's own packages from `pkg/` into `repo/` (`scripts/build-repo.sh`), builds
the image from `profiles/otter` with that repo baked in, and removes the work
directory afterwards. The profile is
described in `profiles/otter/README.md`.

## Add a client to a raft

The server holds a scoped Tailscale OAuth client and mints one single-use key
per client; the new machine runs one command with it:

```sh
server$ sudo otter-raft add-client --name laptop
laptop$ sudo otter-client join tskey-auth-…
```

See `docs/raft.md` for creating the credential, listing and revoking clients,
and what to do when it is rotated.
