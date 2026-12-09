# `otter-status` — is this machine working?

One command, role-detected, with exit codes a monitor can use. A **server**
reports its kit, image, pairing, journal, disk and updates; a **client** reports
whether it can see a server, whether the path `otter-client ssh` uses reaches it,
and what identity the server sees. GitHub #48, milestone v0.2 (S4).

    otter-status                 # every check, in words
    otter-status --json          # the same, as one JSON object
    otter-status --json --contract  # the node contract alone, for a collector
    otter-status --check path    # one check, and its own exit code

## Exit codes

| code | meaning |
| --- | --- |
| `0` | **healthy** — every check passed |
| `1` | **degraded** — it works, but something wants attention: an update is available, the client package is stale, the node's tag disagrees with `host.conf`, the unit restarted, a secret is missing, or a check could not be run (no root, no journal access, no sync database) |
| `2` | **broken** — the kit is down or parked, no member carries the server tag, the server is offline, the path the client uses does not answer, or the connection came from an address that is not this node |

`--check NAME` returns that one check's code and nothing else, so a probe is
scriptable:

    otter-status --check kit --json   || systemctl restart holt

`unknown` (a check that could not be run) counts as `1`, never as `0`: a health
command must not report a pass it did not observe.

## Server checks

| check | healthy looks like | how it is read |
| --- | --- | --- |
| `role` | `server (<host>), otter-holt <version>` | `/etc/otter/host.conf`, then the installed package |
| `tailnet` | `Running: <name>.ts.net (100.x.y.z)` | `tailscale status --json` |
| `tag` | `tag:raft-server (the record and the tailnet agree)` | `host.conf` against `Self.Tags` — tags come from the join key, so a mismatch is real |
| `kit` | `active 2h (since …); kit: Up 2 hours` | `systemctl is-active holt`, `/run/otter/holt/status`, `podman ps` as the agent user |
| `image` | `otter-holt:local <id>, Dock <version>, built <date> (Nd old)` | the image in the agent's store |
| `device` | `device_01M…` | `…/kit-1/home/dock/credential.json` |
| `journal` | `no errors from holt since it started`, or a count | `journalctl -u holt -p err -n 5` — the last five are always printed. **Informational**: it never changes the exit code, because the design accepts warnings the journal records (a kit with no GitHub token logs one at every start) |
| `disk` | `<x>% of <n> used on /` | `df`; warns at 90 % or under 2 GiB, broken at 97 % or under 1 GiB |
| `update` | `none (otter-update)` when `otter-update` answers; `otter-update is not installed` when the command is missing (unknown, exit 1); `none (sync databases as of …)` only when it exists but cannot answer | `otter-update check --json` (schema 1: trusted only when `finished` is true, exit 0 current or 10 to apply), else installed otter packages against the pacman sync databases; `finished: false` or exit 2 falls back rather than reporting a pass |

The server picture is complete only as root: the kit's container, image and
pairing credential live in the `otter-agent` user's store. Unprivileged runs say
which checks they could not read and exit `1`.

## Client checks

| check | healthy looks like | how it is read |
| --- | --- | --- |
| `role` | `client (<host>), otter-client <version>` | `/etc/otter/host.conf` |
| `tailnet` | `Running: <name>.ts.net (100.x.y.z)` | `tailscale status --json` — a revoked node reads `NeedsLogin` and names the two commands that fix it |
| `tag` | `tag:raft-client (the record and the tailnet agree)` | as on the server |
| `server` | `<server>.ts.net (online, tag:raft-server)` | the resolver: every member carrying the tag; a recorded preference (`otter-client prefer NAME`) picks one, otherwise the first online one, and several online members warn |
| `path` | `tailscale: root@<server>.ts.net - reachable, tailscale ssh` | the resolver dials **exactly** what `otter-client ssh` would, including the preference (docs/multi-client.md) |
| `identity` | `root from 100.64.0.2 (the server's SSH_CLIENT)` | the same round trip, read from the server's `SSH_CLIENT` |
| `package` | `otter-client 0.1.0-3 (current)` | installed version against the sync databases |

### Why the identity line exists

A QEMU guest's traffic to another tailnet member is NATed through the host's
`tailscaled`, so a guest that is logged out can still *appear* to reach a server
— the host answers. Exit status alone therefore proves nothing about which node
connected. `identity` compares the address the server saw with this node's own
tailnet address: a mismatch is `2`, with the address the server actually saw in
the line. That is the AGEN-20 finding, made part of the product.

## One resolver

`/usr/lib/otter/resolve.sh` is the only implementation of "where is the server,
can I reach it, and as whom". `otter-client ssh`, `otter-client doctor`,
`otter-status` and `otter-resolve` all source it, so a probe cannot check a
different account or transport from the one a session dials. otter#35 was exactly
that disagreement.

    otter-resolve            # the resolver's answer, in words
    otter-resolve --json     # and as JSON

Exit: `0` the path answers, `1` the server is found but nothing answers, `2`
nothing in the tailnet matches.

## The three most likely failures

### 1. `kit  bad  parked at 'pairing-needed': the kit is not running`

The kit has no usable pairing credential: it was never paired, or its device was
revoked in Capy. Fix it at a console with a person and a browser:

    sudo otter-holt pair

The command prints a code and a link; approve the device in
<https://capy.ai/settings/devices> (**Pair a device**), confirm **Yes** in the
terminal, and the unit starts itself. `otter-holt doctor` names the same step.

### 2. `path  bad  unreachable: no answer within 10s` (client)

The server is off, or the tailnet is: `tailnet` says which. Check the machine is
powered on, then `otter-client find` for what the tailnet does have. If the
server is up and `tailscale status` shows it online, the path is the ACL — the
raft's `ssh` rule must permit `root` for `tag:raft-client`, and the node must
carry the right tag (`otter-status --check tag`).

### 3. `tag  warn  host.conf says tag:raft-server, the tailnet says tag:raft-client`

Tags come from the auth key, not from the role that installed the machine, so a
server joined with a client-tagged key is treated as a client by every ACL. Fix
the key: mint a new one with the right tag and re-join with `--reset`
(`otter-client join <key>`, `sudo otter-holt pair` for the kit's own device).

## Reading the JSON

One `--json` run carries two things.

**The node contract** is what this machine says about itself: `schema`, `role`,
`hostname`, `os`, `tailscale`, `kit`, `power`, `sessions`, `storage`,
`uptime_seconds`, `generated_at` and `unavailable`. It is counts and states, never content, and it
is the only part that may leave the machine. `--json --contract` emits it alone
and runs no checks, which is the shape a collector fetches from every node over
the tailnet (`otter-panel`). The shape is fixed by
`pkg/otter-status/schema/otter-status.schema.json` and validated on both roles
by the package's tests. A field a machine cannot produce is `null` **and** named
in `unavailable` with the reason, so a consumer can tell "none" from "cannot
count" — `sessions` is the standing example: a session runs in Capy's cloud
against the kit's device, no node keeps a local session record, and a health
command must not phone home with the kit's credential to count them.

`power` is carried, never re-derived: `otter-power status --json` owns the
profile and the reason, and the contract projects six of its facts (`driver`,
`profile`, `wanted`, `ac`, `battery` percent, `reason`) so a panel can show the
machine's power state without a second implementation of the rule (#124). A
server reads no battery at all — `ac` and `battery` are `null`, `profile` is
still `performance` — and a consumer has to render that rather than a blank
cell. Until `otter-power` is installed the block is `null` with the reason in
`unavailable.power`.

**This machine's check report** is local detail: `version`, `exit`, `healthy`,
`checks[]` (`name`, `status`, `summary`, `hint`, `detail`) and, on a client,
`server` — the resolver's whole answer, including `identity.own_node`. `detail`
is where the last five journal errors, the update list and the resolver's
diagnosis live, so this half stays on the machine and is never the thing a
collector carries.

    otter-status --json | jq -r '.exit, (.checks[] | "\(.name) \(.status) \(.summary)")'
    otter-status --json | jq '.checks[] | select(.status != "ok")'
    otter-status --json --contract | jq -r '"\(.role) \(.hostname) \(.tailscale.state) \(.kit.version)"'

## What this does not do

- It does not sync package databases (`pacman -Sy`) or check the network
  otherwise; `update` reads the databases the machine already has and says how
  old they are.
- It does not pair anything or start a kit. Health reporting stays read-only.
- It does not measure a Capy session: sessions run in Capy's cloud against the
  server's kit, and this command's job is the machine, the kit and the path.
