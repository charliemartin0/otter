# otter-client

The client half of an otter raft: find a server by its tailnet identity, and
open an administrative SSH session to it that fails in seconds when the server
is not there. Design: `docs/design/client-role.md`.

## What the package owns

| Path | What it is |
| --- | --- |
| `/usr/bin/otter-client` | `find`, `servers`, `prefer`, `join`, `ssh`, `doctor`, `version` |
| `/usr/lib/otter/resolve.sh` | **not owned here** — the shared resolver from `otter-status`; `ssh` and `doctor` source it, so the probe and the session cannot disagree |
| `/etc/ssh/ssh_config.d/50-otter.conf` | The SSH bound for every connection this machine makes: `ConnectTimeout 10`, `ConnectionAttempts 1`, `ServerAliveInterval 15`, `ServerAliveCountMax 3` |
| `/usr/share/doc/otter-client/README.md` | This file |

It owns no host name, no address, no key and no other machine's identity. The
server is whatever carries `tag:raft-server` on the tailnet right now.

## Use

    tailscale status          # the tailnet, by name: the server is in the list
    otter-client join KEY     # consume a key the server minted (root)
    otter-client find         # members carrying tag:raft-server
    otter-client find --name otter --json
    otter-client servers      # every tagged server: reachability, latency, last seen
    otter-client servers --json
    otter-client prefer NAME  # record a default server by MagicDNS name
    otter-client ssh          # the preferred / only / chosen server
    otter-client ssh --to otter -- uptime
    otter-client ssh otter --tty -- sudo otter-holt doctor
    otter-client doctor       # host.conf, the tailnet, the servers, a bounded probe
    otter-status              # the whole machine, with an exit code for monitoring
    otter-resolve             # the resolver's answer alone: server, path, identity

`ssh otter` (plain OpenSSH, MagicDNS name) works too, and is bounded by
`50-otter.conf`.

`ssh` takes `--to NAME`, `--tag`, `--user`, `--transport auto|openssh|tailscale`,
`--timeout SECONDS`, `--batch` (never prompt; needs a key) and `--tty`.
Everything after `--` runs on the server instead of opening a shell.

With several servers online, `ssh` uses the recorded preference, then asks (on a
terminal) or refuses with the list and the two fixes (a script). `prefer NAME`
records the default as a MagicDNS name in `/etc/otter/host.conf`;
`prefer --clear` removes it. An address is refused in both `prefer` and
`ssh --to`: the discovery contract is a tag plus a name, never an address.

`join` is the other half of the server's `otter-raft add-client`: it joins the
tailnet with the single-use key, asserts the node actually carries
`tag:raft-client` (tags come from the key, not from this command), resolves the
server by MagicDNS, and proves the SSH path with a no-op. It never writes the
key anywhere; docs/raft.md has the whole flow and its failure modes.

## Transport

**v0.1's one path is Tailscale's own SSH as `root@`**: the server's `tailscale up
--ssh` advertises it, the tailnet's `ssh` rule grants the raft as `root`, and
`otter-client ssh` emits exactly `tailscale ssh root@<node>` (`--user` asks for
another account). No key is distributed.

    otter-client ssh otter -- uptime        # tailscale ssh root@otter …
    otter-client ssh otter --user alice -- uptime

OpenSSH is a fallback with a stated precondition, not a second path. With
`--ssh` on the server, tailscaled owns port 22: an OpenSSH connection is answered
by Tailscale's SSH server and the rule's `users:` entry, so sshd never sees it —

    $ ssh otter 'hostname'
    tailscale: tailnet policy does not permit you to SSH as user "charlie"

`--transport openssh` and `/etc/ssh/ssh_config.d/50-otter.conf` are for a server
joined **without** `--ssh`, where sshd answers and the admin account is the way
in. `auto` prefers Tailscale SSH when the peer advertises it and says which it
used. The docs and the CLI name the same path; they cannot disagree.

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

## The resolver

`find`, `ssh` and `doctor` resolve "where is the server, can I reach it, and as
whom" through `/usr/lib/otter/resolve.sh`, which `otter-status` ships and which
`otter-status` and `otter-resolve` use too. There is no second implementation:
otter#35 was `doctor` probing a different account from the one `ssh` dialled, and
the class of bug that creates is why the wizard exists in one file.

The probe and the session therefore dial the same transport, the same account and
the same target. `doctor` also prints the identity the server saw
(`SSH_CLIENT`), which is the only honest proof of *which* node connected.

`OTTER_CLIENT_STATUS=<file>` makes the CLI read a saved `tailscale status --json`
document instead of asking tailscaled. It exists so the resolution rules can be
tested without a tailnet; nothing else uses it.
