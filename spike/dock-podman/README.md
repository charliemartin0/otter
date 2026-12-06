# Capy Dock in a rootless Podman container

`capy dock` turns a Linux machine into a Capy device. Capy ships it for glibc
Linux only, and does not document running it in Docker or Podman. This spike
proves it works anyway on CachyOS: a Debian (glibc) image, one non-root user,
one named volume for everything that must outlive the container, and a systemd
user unit that keeps it alive. No step needs `sudo`.

Verdict: **it works**. The evidence for every checklist item is below.

## What is in this folder

| File | What it is |
| - | - |
| `Containerfile` | Debian bookworm-slim, uid/gid 1000 `capy` user, Dock installed into `/opt/capy` (outside `$HOME`, so the volume cannot hide it) |
| `pair.sh` | The one interactive run: pairs the device into the volume, then you Ctrl-C |
| `systemd/capy-dock.service` | User unit that runs the container with `Restart=always` |
| `README.md` | This file, including the evidence from the spike |

## Run it

```bash
cd spike/dock-podman
podman build -t capy-dock:local .

# optional: the host folder whose repositories threads should see
export CAPY_DOCK_SRC=$HOME/.capy/work/dock-spike/src   # default in pair.sh/unit

./pair.sh          # first run only: approve the code in Capy, then Ctrl-C
```

`pair.sh` needs a real terminal: Dock refuses to pair without one so the pairing
code never lands in a service log. The pairing is written to the
`capy-dock-home` volume.

Then keep it running:

```bash
mkdir -p ~/.config/systemd/user
cp systemd/capy-dock.service ~/.config/systemd/user/
loginctl enable-linger "$USER"
systemctl --user daemon-reload
systemctl --user enable --now capy-dock.service
systemctl --user status capy-dock.service
journalctl --user -u capy-dock -f
```

The unit is a plain `podman run` in the foreground with `Restart=always`: if the
Dock process dies, the container exits, `podman run` exits, and systemd starts
the container again from the same volume.

## Why `--userns=keep-id`

Dock writes pairing state, worktrees and thread output under `~/.capy`. With
`--userns=keep-id` the host user's uid is mapped to the container user's, so the
image's `capy` account (uid 1000) *is* you: files it writes in the volume stay
owned by your uid, and the process inside is non-root. Without it, files come
back owned by a shifted uid and Dock cannot write to its own state on the next
start.

## Design notes and traps

- **glibc only.** Dock's Linux builds are glibc; Alpine/musl is refused by the
  installer. Debian slim is the smallest base that carries glibc, git, gh and
  curl without pulling a full desktop.
- **Keep the binary out of `$HOME`.** The volume is mounted at
  `/home/capy/.capy`, so anything installed there is hidden on first start.
  `CAPY_DOCK_HOME` and `CAPY_BIN_DIR` move the install to `/opt/capy`.
- **Installer refuses root.** The build runs it with
  `CAPY_DOCK_ALLOW_ROOT=1`; build-time root is not runtime root, and the
  finished image runs as `capy`.
- **One container, one device.** The device identity lives in
  `~/.capy/dock` inside the volume, which is a different `$HOME` from the host's,
  so the container is its own Capy device. The desktop app on the host stayed
  connected as `omarchy` while the container paired as `capy-dock`: the
  one-device-per-OS-user rule is about `$HOME`, not about the uid.
- **`--hostname`** is set to `capy-dock` so the pairing screen in Capy does not
  show a random container id.
- **Capy reports host hardware, not container limits.** The device shows the
  host's CPU, RAM and model (22 cores, 31 GB, Precision 5690) because Dock
  inspects the machine it can see. Nothing is limited by default; if v0.1 wants
  a worker that cannot eat the host, add `--cpus` and `--memory` to the unit.

## Verification on CachyOS (2026-12-06)

Host: CachyOS Linux, kernel 7.3.6-3-cachyos, rootless `podman 6.2.1`.
Dock 0.11.0, image `capy-dock:local`.

### 1. Dock runs in a glibc container as a non-root user

```
$ podman inspect capy-dock --format '{{.Config.User}}'
1000:1000

$ podman exec capy-dock id
uid=1000(capy) gid=1000(capy) groups=1000(capy)

$ podman exec capy-dock capy dock doctor
◆  release   files match the signed manifest
◆  system    linux x86_64 · node 24.22.3 · capy-dock
◆  state     ~/.capy/dock · private
◆  api       api.capy.ai · answered in 498 ms
◆  tunnel    device-tunnel-production.cloud.capy.ai
◆  pairing   capy-dock in Charlie's workspace
◆  daemon    running
◆  terminal  runs a shell
◆  parser    loads
◆  git       2.39.5
◆  gh        2.23.0 (2023-02-27 Debian 2.23.0+dfsg1-1)
└  11 passed
```

Pairing is the only interactive step. From the pairing terminal:

```
◆  Paired · token saved in ~/.capy/dock, readable only by you
◇  Connected  capy-dock in Charlie's workspace
```

### 2. Pairing survives a rebuild and a recreate

Image rebuild, same volume:

```
$ podman build --no-cache -t capy-dock:local .
COMMIT capy-dock:local
--> 2f1df7faa2e9
$ podman run --rm --userns=keep-id -v capy-dock-home:/home/capy/.capy capy-dock:local dock status
◇  Not running  capy-dock in Charlie's workspace
│  device   device_01M95A5TVE18DFH3RWYMKQ0EFV
```

It reports the same device id and never asks to pair again. Container recreate,
same volume:

```
$ systemctl --user stop capy-dock.service && podman ps -a   # no container left
$ systemctl --user start capy-dock.service
$ podman exec capy-dock capy dock status
◆  Connected  capy-dock in Charlie's workspace
│  device   device_01M95A5TVE18DFH3RWYMKQ0EFV
```

The state that matters is in the volume:

```
$ ls ~/.local/share/containers/storage/volumes/capy-dock-home/_data
device  dock  git-shadow  worktrees
$ stat -c '%a %U:%G %n' .../_data/dock/credential.json
600 charlie charlie .../_data/dock/credential.json
```

### 3. systemd restarts it after the Dock process is killed

```
$ systemctl --user show capy-dock.service -p NRestarts
NRestarts=0
$ podman exec capy-dock kill -TERM 1        # the Dock is PID 1 in the container
$ systemctl --user show capy-dock.service -p NRestarts -p ActiveState
ActiveState=active
NRestarts=1
$ journalctl --user -u capy-dock --since '-30s' | grep -E 'Scheduled restart|Started'
capy-dock.service: Main process exited, code=exited, status=130/n/a
capy-dock.service: Scheduled restart job, restart counter is at 1.
Started Capy Dock in rootless Podman.
```

`loginctl show-user charlie -p Linger` → `Linger=yes`, and
`systemctl --user is-enabled capy-dock.service` → `enabled`, so the user manager
and the unit come up at boot without a login. **Not observed:** an actual
`sudo reboot` (needs Charlie's password). Everything a reboot depends on was
verified; the reboot itself was not run.

### 4. The Dock's credential stays in the container

```
$ podman exec capy-dock printenv | grep -Ei 'token|secret|key'   # nothing
$ podman inspect capy-dock --format '{{json .Config.Env}}'        # no secrets
$ gh auth status          # host: still charlie-storeboost, unchanged
$ podman exec capy-dock gh auth status
You are not logged into any GitHub hosts.
```

A test GitHub token written only inside the container
(`~/.capy/dock/gh-token`, mode 600, owned by `capy`): zero host processes carry
it in their environment, and it does not appear anywhere in the host's own
`~/.capy`. A canary exported in a host shell does not reach the container's
environment either; Podman passes only what the unit and image set.

Honest limit: rootless Podman is not a sandbox against its owner. The volume
lives at `~/.local/share/containers/storage/volumes/capy-dock-home/_data`, so
the *same* host user (and root) can read the token file directly. What the
container buys is that the token is not in the host environment, not in the
host's `~/.capy`, not in logs, and not readable by other OS users. A token that
must be hidden from the owner needs a separate account, not a container.

### 5. Capy sees the device, and threads run on it

The device shows as connected:

```
name        capy-dock
os          Debian GNU/Linux 12
connected   true
folders     /home/capy/repos
```

A thread created on it (`AGEN-4`) ran inside the container:

```
$ pwd
/home/capy/.capy/worktrees/jam_01M95A8VP0RFR25J26PNY3ZSAJ
$ id -un
capy
$ hostname
capy-dock
$ ls ~/.capy/worktrees
jam_01M95A8VP0RFR25J26PNY3ZSAJ
```

The workspace root is on the volume, so the host sees it at
`~/.local/share/containers/storage/volumes/capy-dock-home/_data/worktrees/…`.

Git worktrees work on that path inside the container:

```
$ git worktree add -b wt-demo ~/.capy/worktrees/wt-demo master
$ git worktree list
/home/capy/repos/hello-public       7fd1a60 [master]
/home/capy/.capy/worktrees/wt-demo  7fd1a60 [wt-demo]
```

Capy did not *itself* create that worktree, because project `AGEN` has no
repositories attached (`octocat/Hello-World is not a repository of project
AGEN`), so a device thread gets an empty workspace root. That is not a container
limit: a thread on the host device gets the same empty root. Attaching
`charliemartin0/agent-distro` to the project and cloning it into the linked
folder is what turns those roots into real worktrees.

### 6. `capy dock doctor` inside the container

See item 1: 11 checks passed, 0 warnings, with the daemon running and pairing
valid.

## Teardown

```bash
systemctl --user disable --now capy-dock.service
rm ~/.config/systemd/user/capy-dock.service
podman volume rm capy-dock-home
podman rmi capy-dock:local
```

Then revoke the `capy-dock` device in Capy (Settings → Devices → Revoke device).
