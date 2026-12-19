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
and what to do when it is rotated. `docs/multi-client.md` is the many-client
shape: listing servers from a client, choosing one, and what a client holds
(no credentials).

## Keep a machine current

```sh
sudo otter-update check     # 0 current, 10 something to apply, 2 could not tell
sudo otter-update apply     # packages first, then the kit image, in one command
```

On a server the kit image is rebuilt after the packages when something it is
built from changed, and the kit moves to it only if the new image builds and
starts; the image it replaced stays behind as `otter-holt:local-previous` for
`otter-holt rollback`. See `docs/updates.md`.

## Credentials

Three kinds of credential live on a machine - each kit's GitHub token, the
raft's Tailscale OAuth client, and anything you add - and one command covers all
of them. Values are read from stdin only and never appear in argv, an
environment variable or `list`'s output.

```sh
sudo otter-secret list                 # what exists, when, who consumes it, never a value
sudo otter-secret set github-token < ~/github-token.txt
sudo otter-secret rotate tailscale-oauth   # verified, then proven live
sudo otter-secret rm my-api-key        # refuses while a running unit needs it
```

A rotation restarts the kit and makes it authenticate with the new value; a
rotation that cannot take effect is a loud failure. See `docs/secrets.md`.

## Bookmarks survive a reinstall

A server holds one copy of a client's browser bookmarks, so erasing and
installing the machine again is not the end of them:

```sh
otter-bookmarks push      # this machine's Helium bookmarks -> the server
otter-bookmarks pull      # the server's copy -> Helium, before it first starts
otter-bookmarks status    # what is here and what the server holds; never a URL
```

Only `Default/Bookmarks` travels: cookies, logins, sessions and saved passwords
stay on the client, the server's copy is 0600 in a 0700 directory, and a pull is
refused while Helium is running because it would be undone when Helium exits.
Bookmarks are user state, not a credential, so they are not in `otter-secret`.
See `docs/bookmarks.md`.

## Is this machine healthy?

```sh
sudo otter-status          # every check for this machine's role, with an exit code
otter-status --json        # the same answer, for a script or a monitor
otter-client ssh           # the client's path to the server, proven by the session
```

`docs/status.md` lists the checks, the exit codes (0 healthy, 1 something to fix,
2 not installed as part of a raft) and the failures worth knowing about.

## Monkey on a server

A server carries Monkey, the development ADE, as `otter-monkey`: the pinned
`monkeyd` daemon and `monkey` window, bun and omp. The daemon is a system unit
(`User=otter`) and stays off until a person enables it - the first boot asks
once, default No:

```sh
sudo otter-first-boot --step monkey   # or: sudo otter-monkey-setup
sudo systemctl status monkeyd
```

See `docs/monkey.md` for the pins, the unit and what is still the person's
step (model credentials).

## The window, and the one Rune revision

The tailnet panel (`pkg/otter-panel-gui`) is a [Rune](https://github.com/anomalyco/rune)
application, and every Rune application in the distro builds against the single
revision written in [`rune-pin.toml`](rune-pin.toml). A crate that builds a
window copies that block verbatim; `scripts/check-rune-pin.sh` fails the build
on a second revision, and CI runs it as a preflight. How to bump it, and how the
vendored tree is made: `docs/rune-pin.md`.

## License

GPL-3.0 — see [LICENSE](LICENSE).
