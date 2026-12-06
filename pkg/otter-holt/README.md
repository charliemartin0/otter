# otter-holt

The Capy-shaped half of Otter's server role: one systemd unit, one container
image build context, one CLI and one config file, on top of the generic agent
layer the installer creates. Design: `docs/design/server-role.md` (PR #20).

## What the package owns

| Path | What it is |
| --- | --- |
| `/usr/lib/systemd/system/holt.service` | System unit, `User=otter-agent`, `Restart=always`, `RestartSec=5` |
| `/usr/bin/otter-holt` | `run`, `pair`, `rebuild`, `doctor` |
| `/etc/otter/holt.conf` | `EnvironmentFile` for the unit, `backup=` (so edits survive as `.pacnew`) |
| `/usr/share/otter/holt/Containerfile` | Image build context for `capy-dock`-shaped kit image (Debian bookworm-slim, uid 1000 `capy`, Dock under `/opt/capy`) |
| `/usr/share/doc/otter-holt/README.md` | This file |

What it deliberately does **not** own, and never creates: the `otter-agent`
user or its subuid range, `/var/lib/otter-agent`, `/var/lib/otter/kits/**`,
linger, or `/etc/otter/host.conf`. Those are the installer's, so
`pacman -Rns otter-holt` leaves a working machine and `pacman -S otter-tern`
later is a real ADE swap (D2).

## What the installer (#6) must do first, in this order

1. `useradd -u 1000 -U -m -d /var/lib/otter-agent -s /usr/bin/nologin otter-agent`
   — fail loudly if uid 1000 is taken, and create the admin account with uid
   ≥ 1001 *after* this. Then
   `usermod -v 100000-165535 -w 100000-165535 otter-agent`
   (check for a collision with another user's range) and
   `loginctl enable-linger otter-agent`.
2. `install -d -m 0755 /var/lib/otter/kits`, then
   `install -d -o 1000 -g 1000 -m 0700 /var/lib/otter/kits/kit-1/home`,
   `... -m 0755 .../kit-1/src`,
   `... -m 0700 .../kit-1/credentials`.
3. Install this package from `[otter]`: `pacman -S otter-holt` (or `-U` the
   artifact when the repo is staged on the image).
4. Build the image, with the network up (after the Tailscale step):
   `otter-holt rebuild`.
5. `systemctl enable holt.service` in the target. Do not start it before either
   step 4 or the pairing step ran.
6. Offer pairing — `otter-holt pair` in the installer's TTY — or print
   `sudo otter-holt pair` and move on. Skipping is fine: the unit parks in
   `pairing-needed` instead of crash-looping.
7. Record `role=server`, the Tailscale name and `tag:raft-server` in
   `/etc/otter/host.conf`.

Order that must not change: agent user at uid 1000 before the admin account;
image built before the unit is started; network up before step 4.

## How it behaves

- `run` is `ExecStart`. No pairing credential ⇒ it writes `pairing-needed` to
  `/run/otter/holt/status`, logs one line and exits 0. The unit ends up
  `inactive`, not `failed`, and consumes no restart budget
  (`RestartPreventExitStatus=0`). A crash still reaches `Restart=always` and is
  restarted after 5 s.
- A credential that exists but whose device Capy no longer accepts is caught by
  dock's own words: it exits 1 printing
  `…/.capy/dock/credential.json: is not a dock credential` (observed in a VM),
  and `run` parks the unit the same way instead of restarting forever.
- A crash loop ends up `failed` rather than spinning: systemd's defaults (5
  starts in 10 s) never trip at `RestartSec=5`, so the unit sets
  `StartLimitIntervalSec=300` / `StartLimitBurst=12` itself — about a minute of
  continuous failure parks it, and the counter resets once it has been up
  longer than the interval.
- `pair` must run as root and needs a real TTY; it drops to `otter-agent` with
  `runuser`, so the account stays `nologin`. Nothing about the pairing code is
  logged.
- `rebuild` is pairing-neutral: the state lives in the bind directory, so an
  image rebuild and `systemctl restart holt` never re-pair.
- `doctor` is the local workup: config, agent user, unit state, status marker,
  pairing credential and its device id, the three kit directories, the
  container, the image age and the resolved Dock version, linger, and
  `capy dock doctor` inside the running container. It also states the same-uid
  limit in plain words.

`systemctl status holt` and `journalctl -u holt` are the primary signals; the
unit is quiet in steady state.

## If the system-unit shape fights systemd (D3 fallback)

The spike proved a **user unit** plus linger. If, on a given base, rootless
Podman behind a system unit cannot get a working `/run/user/1000` (a broken or
absent user session bus, a cgroup delegation that refuses), the fallback is the
spike's shape with these paths unchanged:

1. `install -d -o otter-agent -g otter-agent -m 0755 /var/lib/otter-agent/.config/systemd/user`
2. Write the same unit content there as `holt.service`, minus `User=`/`Group=`
   (the user manager runs it as the agent user anyway), with
   `WantedBy=default.target`.
3. `runuser -u otter-agent -- systemctl --user daemon-reload` and
   `... enable --now holt.service`; `loginctl enable-linger otter-agent` is
   already done by step 1 of the installer.
4. `doctor` needs to use `--user` for state and `journalctl --user -u holt`;
   everything else — config, paths, image, CLI verbs — is identical.

Observed on CachyOS 7.3.7-2-cachyos with systemd 262 and Podman 6.2.1 in a
QEMU/KVM VM: the system unit works, but three details have to be right, and
this unit now carries all three.

1. `Environment=XDG_RUNTIME_DIR=/run/user/%U` expands `%U` to **0** in a
   system unit, so podman looked for `/run/user/0` and both the pre-start
   `podman rm` and the `ExecStop` `podman stop` failed. The path is literal
   `/run/user/1000` (the uid D1 pins).
2. Rootless podman needs its own cgroup subtree: without `Delegate=yes` it
   failed with `error opening namespace handles: Permission denied` under the
   system unit's root-owned cgroup.
3. `ExecStop` needs the `-` prefix: a unit that parks before it ever started a
   container has nothing to stop, and a failing `ExecStop` turned the park into
   `failed` instead of `inactive`.

If a future base still fights this, the user-unit shape above remains the
fallback. The exact run, with journal lines, is in PR #21 and issue #7.
