# otter-monkey

Monkey, the development ADE, as an Otter server carries it: the `monkeyd`
daemon and the `monkey` window from Monkey's own GitHub release, with the exact
`bun` and `omp` engine monkeyd was proven against.

```console
$ monkeyd --version
monkeyd 0.3.0
$ omp --version
omp/19.6.1
$ bun --version
1.4.5
```

## The pins

| What | Where it comes from | How it is pinned |
| --- | --- | --- |
| `monkey`, `monkeyd` | GitHub release `v0.3.0` of `charliemartin0/monkey` (tag = commit `d032a808…`) | asset sha256, the release's own `SHA256SUMS`, matching GitHub's asset digests |
| `omp` | `can1357/oh-my-pi` release `v19.6.1`, asset `omp-linux-x64` (`@oh-my-pi/pi-coding-agent` 19.6.1) | asset sha256 from `SHA256SUMS.txt` |
| `bun` | `oven-sh/bun` release `bun-v1.4.5`, `bun-linux-x64.zip` | zip sha256 from `SHASUMS256.txt` |

Everything is a published artifact; `build()` is empty on purpose and
`tests/run.sh` fails if a compiler or build command appears. The hashes are the
publishers' own, so a re-published release fails the ISO build instead of
silently changing the bytes an image carries.

`omp` has to be exactly **19.6.1**: monkeyd answers `omp --version` and accepts
only `omp/19.6.1`. It is installed as `/usr/bin/omp`, and
`otter-monkey-setup` links it at `/home/otter/.bun/bin/omp`, the path monkeyd
checks first (a daemon has no shell startup file to add `~/.bun/bin` to `PATH`).
The vendor CLIs (`claude`, `codex`, `grok`) are deliberately **not** in the
package; doctor reports them missing and Monkey keeps working on omp.

## What the package owns

| Path | What it is |
| --- | --- |
| `/usr/bin/monkeyd` | the daemon |
| `/usr/bin/monkey` | the Rune window (a client of the daemon's local socket) |
| `/usr/bin/bun` | bun 1.4.5 |
| `/usr/lib/otter-monkey/omp/omp` + `/usr/bin/omp` | omp 19.6.1 |
| `/usr/bin/otter-monkey-setup` | links omp into the otter home, enables linger, enables and starts `monkeyd.service` |
| `/usr/lib/systemd/system/monkeyd.service` | the system unit, `User=otter` |
| `/usr/share/otter/monkey/{VERSION,OMP,BUN,COMMIT}` | the pins, readable without running a binary |
| `/usr/share/licenses/otter-monkey/`, `/usr/share/doc/otter-monkey/` | licence texts (GPL-3.0-or-later, MIT) and this file |

## The unit

`monkeyd.service` is a **system** unit with `User=otter`/`Group=otter`, not a
user unit in someone's home: the file is package-owned, `systemctl status
monkeyd` and `journalctl -u monkeyd` work over plain SSH, and the daemon still
has the real `otter` home (git, gh, bun/omp, worktrees). The decision is the
same one holt made (design D3), and the unit follows holt's restart policy:

- `Wants=network-online.target tailscaled.service`, `After=` both;
- `StartLimitIntervalSec=300` / `StartLimitBurst=12` so a crash loop parks at
  `failed` after about a minute instead of spinning forever;
- `Restart=on-failure`, `RestartSec=5`;
- `Environment=HOME=/home/otter` and `PATH=/usr/bin:/bin` (no login
  environment in a system unit);
- hardening that leaves the engine working: `ProtectSystem=full`,
  `NoNewPrivileges=yes`, `PrivateTmp=yes`, `ProtectKernelTunables=yes`,
  `ProtectKernelModules=yes`, `ProtectControlGroups=yes`,
  `RestrictSUIDSGID=yes`, `LockPersonality=yes`,
  `RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6`,
  `SystemCallArchitectures=native`, `UMask=0077`. Deliberately **no**
  `MemoryDenyWriteExecute=yes` (bun/omp/Rune need JIT pages) and no
  `ProtectHome=` that hides `/home`.

State lives in the `otter` home (`~otter/.local/share/monkey`), never under
`/var/lib/otter/kits` — that tree refuses foreign files by design.

## Turning it on

The package is installed on a server so the first-boot wizard has it to offer,
but the daemon stays **disabled** until a person says yes:

```console
$ sudo otter-first-boot --step monkey     # asked with the other first-boot steps; default No
$ sudo otter-monkey-setup                 # the same by hand, any time
```

`otter-monkey-setup` is idempotent and does three things: ensures
`/home/otter/.bun/bin/omp` points at `/usr/bin/omp`, enables linger for
`otter` (`loginctl enable-linger otter`, or the equivalent file), and runs
`systemctl enable --now monkeyd.service`.

## No credentials

The package ships no key, no config and no signed-in account. Model credentials
are the person's own step:

```console
$ sudo -u otter monkeyd doctor            # what works and what to fix next
$ sudo -u otter monkeyd config set --base-url URL --model NAME --key-file FILE
```

The key file is a `0600` file the person creates; `monkeyd doctor` and the
window report what is missing without printing a value.

## Removing it

`sudo pacman -Rns otter-monkey` removes the binaries, bun, omp and the unit.
The unit is stopped by pacman; linger for `otter` and `/home/otter/.bun/bin/omp`
(and Monkey's state under `/home/otter/.local/share/monkey`) are the admin's and
stay until they remove them.
