# Monkey on a server

[Monkey](https://github.com/charliemartin0/monkey) is a development ADE: a
daemon (`monkeyd`) that runs bots in projects on one machine, a Rune window
(`monkey`) that is a client of that daemon over a local UNIX socket, and an
engine (`omp`) the daemon drives as a subprocess. On an Otter server it is one
package, one system unit, and one first-boot question whose default is No.

## What the package carries

`otter-monkey` (`pkg/otter-monkey`) is installed on the server role so the
first-boot wizard has something to offer; the daemon stays disabled until a
person enables it.

| Path | What it is |
| --- | --- |
| `/usr/bin/monkey`, `/usr/bin/monkeyd` | Monkey's GitHub release `v0.3.0` binaries (tag = commit `d032a808…`), sha256-pinned |
| `/usr/bin/bun` | bun `1.4.5`, the build monkeyd was proven against |
| `/usr/lib/otter-monkey/omp/omp`, `/usr/bin/omp` | omp `19.6.1` (`@oh-my-pi/pi-coding-agent` 19.6.1), the only version monkeyd accepts |
| `/usr/bin/otter-monkey-setup` | links omp into `~otter/.bun/bin`, enables linger for `otter`, enables and starts `monkeyd.service` |
| `/usr/lib/systemd/system/monkeyd.service` | the system unit, `User=otter` |
| `/usr/share/otter/monkey/{VERSION,OMP,BUN,COMMIT}` | the pins, readable without running a binary |

Nothing is compiled at package build time; every input is a published release
artifact checked by sha256 (see the pin block in `pkg/otter-monkey/PKGBUILD`).
The vendor CLIs (`claude`, `codex`, `grok`) are deliberately not in the
package: `monkeyd doctor` reports them missing, and Monkey works on omp.

## The unit

`monkeyd.service` is a **system** unit with `User=otter` and `Group=otter`, not
a user unit in the admin's home - the same decision holt made (design D3): the
file is package-owned, `systemctl status monkeyd` and `journalctl -u monkeyd`
work over plain SSH from the admin account, and the daemon still has the real
`otter` home where git, gh, bun/omp, worktrees and its state live.

- `Wants=network-online.target tailscaled.service`, ordered after both.
- `StartLimitIntervalSec=300`, `StartLimitBurst=12` so a crash loop parks at
  `failed` after about a minute (holt's policy).
- `Restart=on-failure`, `RestartSec=5`.
- `Environment=HOME=/home/otter`, `Environment=PATH=/usr/bin:/bin` (a system
  unit has no login environment).
- Hardening that leaves the engine working: `ProtectSystem=full`,
  `NoNewPrivileges=yes`, `PrivateTmp=yes`, `ProtectKernelTunables=yes`,
  `ProtectKernelModules=yes`, `ProtectControlGroups=yes`,
  `RestrictSUIDSGID=yes`, `LockPersonality=yes`,
  `RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6`,
  `SystemCallArchitectures=native`, `UMask=0077`. Deliberately no
  `MemoryDenyWriteExecute=yes` (bun, omp and Rune need JIT pages) and no
  `ProtectHome=` that hides `/home/otter`.

State lives in the `otter` home (`~/.local/share/monkey`), **never** under
`/var/lib/otter/kits` - that tree refuses foreign files by design, and the kit
is the Capy container's, not Monkey's.

## Turning it on

The package is installed; the daemon is enabled by one question and one
idempotent command:

```console
$ sudo otter-first-boot --step monkey     # asked with the other steps; default No
$ sudo otter-monkey-setup                 # the same thing by hand
```

The wizard's Monkey step runs at the end of the first boot:

- **self-skipping** when `otter-monkey` is absent (an older server upgraded
  before the package was in its repo): it says so and stamps the step, so it
  does not ask every boot;
- **default No**: `--yes` and a bare Enter both leave the daemon disabled;
- **stamped** at `/var/lib/otter/first-boot/steps/monkey` (enabled or offered)
  or `monkey.skipped` (a person said no), so a second boot does not ask again;
  `sudo otter-first-boot --redo --step monkey` re-opens it.

`otter-monkey-setup` does three things, each idempotently:

1. links `/usr/bin/omp` at `/home/otter/.bun/bin/omp` - the path monkeyd checks
   first, because a daemon has no shell startup file to add `~/.bun/bin` to
   `PATH`;
2. enables linger for `otter` (`loginctl enable-linger otter`, or the same flag
   as `/var/lib/systemd/linger/otter` when there is no logind);
3. `systemctl daemon-reload && systemctl enable --now monkeyd.service`.

It ships no key, no config, no signed-in account. Model credentials are the
person's step:

```console
$ sudo -u otter monkeyd doctor
$ sudo -u otter monkeyd config set --base-url URL --model NAME --key-file FILE
```

`~otter/.local/share/monkey` is created by the daemon on first start with
owner-only permissions (`UMask=0077` in the unit).

## The motd row

The server motd carries one line beside `atlassian`, `docker` and `health`:

```
  monkey    sudo systemctl status monkeyd  (Monkey daemon; opt-in during first boot or: sudo otter-monkey-setup)
```

## What is not here yet

- **Remote window and TUI.** Phase 1 is the daemon on the server with its local
  socket (`~otter/.local/share/monkey/monkey.sock`). Reaching it from a laptop
  is Monkey's SSH/UNIX-socket forward recipe; the Otter TUI (`otter-monkey-top`)
  is the next Otter piece once Monkey's `GET /activity` contract lands.
- **Secrets provisioning.** Engine keys are hand-created `0600` files in
  Monkey's state directory until `otter-secret` grows a consumer-owned class.
- **Vendor CLIs.** `claude`, `codex` and `grok` are the person's own installs.

## Upgrades

Monkey is upgraded by `otter-update` (pacman), not by replacing its own
binaries: a new Monkey release means a new `pkgver` and new release hashes in
`pkg/otter-monkey/PKGBUILD`, then a rebuilt ISO and repo. The package's
`check()` runs `pkg/otter-monkey/tests/run.sh` on every build, which checks the
hashes, `monkeyd 0.3.0`, `omp/19.6.1`, the unit's contract and
`otter-monkey-setup` against stubs.
