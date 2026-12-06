# otter-client

The client half of an otter raft: find a server by its tailnet identity, and
open an administrative SSH session to it that fails in seconds when the server
is not there. Design: `docs/design/client-role.md`.

## What the package owns

| Path | What it is |
| --- | --- |
| `/usr/bin/otter-client` | `find`, `ssh`, `doctor`, `version` |
| `/etc/ssh/ssh_config.d/50-otter.conf` | The SSH bound for every connection this machine makes: `ConnectTimeout 10`, `ConnectionAttempts 1`, `ServerAliveInterval 15`, `ServerAliveCountMax 3` |
| `/usr/share/doc/otter-client/README.md` | This file |

It owns no host name, no address, no key and no other machine's identity. The
server is whatever carries `tag:raft-server` on the tailnet right now.

## Use

    tailscale status          # the tailnet, by name: the server is in the list
    otter-client find         # members carrying tag:raft-server
    otter-client find --name otter --json
    otter-client ssh          # a session on the first server that is up
    otter-client ssh otter -- uptime
    otter-client ssh otter --tty -- sudo otter-holt doctor
    otter-client doctor       # host.conf, the tailnet, the servers, a bounded probe

`ssh otter` (plain OpenSSH, MagicDNS name) works too, and is bounded by
`50-otter.conf`.

`ssh` takes `--tag`, `--user`, `--transport auto|openssh|tailscale`,
`--timeout SECONDS`, `--batch` (never prompt; needs a key) and `--tty`.
Everything after `--` runs on the server instead of opening a shell.

## Transport

`auto` prefers **Tailscale SSH** — the peer advertises SSH host keys in
`tailscale status --json` — and falls back to **OpenSSH** over the tailnet when
the tailnet policy refuses it, saying so. No key is distributed for the first
path; the second costs a password or a key on the server's admin account.

Two things the VMs measured (2026-12-06), both worth knowing before you debug a
refusal:

- With `tailscale up --ssh` on the server, **tailscaled owns port 22**, so an
  OpenSSH connection is answered by Tailscale's SSH server and the tailnet's
  `ssh` rule — not by the local sshd. The fallback therefore only gets through
  to sshd on a server that does not advertise `--ssh`.
- That rule's `users:` entry picks the account. A raft granted as `root` answers
  `tailscale ssh root@<server>` and refuses the local user with
  `tailnet policy does not permit you to SSH as user "..."`; use `--user root`.

## When the server is off

The member is reported **offline** and nothing is dialled (`exit 255`). If the
control plane still believes the node is up, the connection is bounded by
`ConnectTimeout`, which covers the banner exchange as well as the TCP connect —
the hang this role exists to prevent. `doctor` and `ssh` never prompt for a
password on a machine nobody is watching.

## What it deliberately does not do

- No Capy session. A session runs in Capy's cloud against the **server's kit**;
  open Capy's app or web UI on a machine with a screen and pick that device.
  Pairing is a human's (#7), credentials are #8's, and no Capy traffic goes over
  the tailnet (a v0.1 non-goal).
- No `otter-holt`, no podman, no agent user, no enabled `sshd`.
- No discovery service of its own: the tailnet is the inventory.

`OTTER_CLIENT_STATUS=<file>` makes the CLI read a saved `tailscale status --json`
document instead of asking tailscaled. It exists so the resolution rules can be
tested without a tailnet; nothing else uses it.
