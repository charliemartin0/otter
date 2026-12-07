# One server, many clients

An otter raft is one **server** and the **clients** that administer it. v0.1
tested exactly one client because that was the shape it shipped; from v0.2 a
raft with two or three clients is the tested case. Adding the tenth client is
the same command pair as adding the second.

This page is the operator's view. `docs/raft.md` has the credential and key
mechanics; this one is about the shape: what a client is allowed to know, how it
lists and picks a server, and what a revoke does to the clients that remain.

## The contract

A server advertises exactly two things:

1. the tag **`tag:raft-server`** (it comes from the auth key the server joined
   with, not from the role the installer was told), and
2. a **MagicDNS name**, such as `otter.tail5d9112.ts.net`.

That is the whole discovery contract. Nothing else is advertised, and **no otter
file records a server's address**. `otter-client` reads `tailscale status
--json` at run time and asks the tailnet which members carry the tag; the
answer is whatever is true now, so a server that moves, is renamed in MagicDNS,
or is replaced by a new node needs no client edit.

`/etc/otter/host.conf` (written by the installer, owned by the host) records:

```sh
OTTER_RAFT_SERVERS_TAG="tag:raft-server"      # what a server is
OTTER_RAFT_PREFERRED_SERVER="otter.tail…"    # optional; a name, never an address
```

There is deliberately no `OTTER_SERVER_IP`. An address there would be a second
discovery mechanism, and precisely the one that keeps "working" in a test after
a guest has fallen off the tailnet (QEMU NATs a guest's `100.x` traffic through
the host, so the host can answer in the guest's place — see the identity check
below). The CLI enforces the contract rather than only documenting it:

- `otter-client prefer` refuses an address, and `ssh --to` refuses one;
- `otter-client servers`, `ssh` and `doctor` refuse to read a preference that is
  an address, and name the contract when they refuse;
- `doctor` marks a `host.conf` that violates it as a failed check (exit 1).

## Add a second client

On the server, once per client. One key enrols one node (a single-use key is
consumed by the first join), so two clients are two keys:

```sh
server$ sudo otter-raft add-client --name desk
         otter-client join tskey-auth-…

desk$   sudo otter-client join tskey-auth-…
        joined desk.tail5d9112.ts.net (100.64.0.6)  tags: tag:raft-client
        server: otter.tail5d9112.ts.net -> 100.76.229.51
        path: ssh root@otter.tail5d9112.ts.net (tailnet 100.76.229.51) answered a no-op
        ready: otter-client ssh    otter-client doctor
```

The key carries `tag:raft-client`, the join asserts that the node really came
out with that tag, and the path proof runs before the command claims success.
`--name` only describes the key; the node's own hostname is its tailnet name.

A third client is the same pair again. Nothing on the server changes between
clients, and nothing on the first client changes when the second joins.

The server can see the result:

```sh
server$ sudo otter-raft clients
HOSTNAME                     TAILNET IP       STATE    JOINED               LAST SEEN
desk                         100.64.0.6       online   2026-12-07T11:40:12Z 2026-12-07T11:42:01Z
laptop                       100.102.1.61     online   2026-12-07T11:31:08Z 2026-12-07T11:42:03Z
```

`JOINED` is the node's creation time in the tailnet — how young its key is —
and `LAST SEEN` is the control plane's view, which is the only one that exists
for a client that is currently off.

## List the servers (a client's view)

```sh
laptop$ otter-client servers
HOST                            STATE    SSH         LATENCY      LAST SEEN              PREFERRED
otter.tail5d9112.ts.net         online   tailscale   12 ms direct now                    *
otter-2.tail5d9112.ts.net       offline  openssh     -            2026-12-06T17:04:11Z  -
```

- **reachability** is the tailnet's `Online` plus a Tailscale-level ping; an
  online server that does not answer is shown as `no answer`, not as healthy;
- **latency** is one `tailscale ping` to each online server (bounded, 3 s by
  default) and the route it took — `direct` or `derp`; offline servers are never
  dialled and keep the last-seen stamp the control plane recorded;
- **last seen** is printed for offline members; an online one is here now.
- `--json` returns the same rows for a script:

  ```json
  [{"name":"otter.tail5d9112.ts.net","host":"otter","online":true,
    "reachable":true,"latency_ms":12,"route":"direct","last_seen":null,
    "tags":["tag:raft-server"],"tailscale_ssh":true,"preferred":true}]
  ```

Exit codes are a health answer: `0` at least one server answered, `1` servers
exist but none answered, `2` nothing in the tailnet carries the tag.
`--no-ping` skips measurement (faster, and what the selection prompt uses).

`otter-client find` remains the plain member list. `servers` is the same
discovery with the fleet fields a person needs; both use `/usr/lib/otter/resolve.sh`,
not a second implementation.

## Pick a server

`otter-client ssh` chooses the server in this order:

1. **`--to NAME`** — the named server, which must carry the servers tag;
2. **the recorded preference** (`OTTER_RAFT_PREFERRED_SERVER`), when it is one
   of the servers the tailnet currently shows;
3. **the only online server** — the v0.1 behaviour, unchanged for a one-server
   raft;
4. **a question**, when several are online and this is a terminal;
5. **a refusal** (exit 2, with the list and both fixes), when several are online
   and stdin is not a terminal — a script must never pick a server by accident.

```sh
laptop$ otter-client ssh                          # preference, or the only one, or a prompt
laptop$ otter-client ssh --to otter -- uptime     # one session on a named server
laptop$ otter-client prefer otter.tail5d9112.ts.net
preferred server: otter.tail5d9112.ts.net  (tag:raft-server, a name, never an address)
laptop$ otter-client prefer                       # show it
laptop$ otter-client prefer --clear               # back to the tailnet's answer
```

A preference is a **name**, so a rename in MagicDNS means one `prefer` call, not
a package change or a config-file address. If the preferred server is offline,
`ssh` reports it offline rather than silently using another server — a raft with
several servers is still a choice a person makes.

`ssh HOST` (a bare argument, or `--name HOST`) keeps the old escape hatch: it
dials any tailnet member by name, tagged server or not. `--to` is the one that
means "one of the raft's servers".

## Revoke one client; the others keep working

On the server:

```sh
server$ sudo otter-raft revoke laptop
Revoke client 'laptop' (100.102.1.61, online) from the tailnet?
It loses tailnet access at once and must join again with a new key. [y/N] y
revoked laptop (100.102.1.61) from the tailnet: its node key is invalidated and it can no longer reach the raft
server$ sudo otter-raft clients
HOSTNAME                     TAILNET IP       STATE    JOINED               LAST SEEN
desk                         100.64.0.6       online   2026-12-07T11:40:12Z 2026-12-07T11:42:20Z
```

`revoke` removes **one node**, by name or node id, and refuses a target that
does not carry `tag:raft-client` (so the server cannot be deleted this way).
The other clients are different nodes with their own node keys: their tailnet
identity and their SSH path are untouched, and `otter-client servers` on them
still shows the server. Measured in the v0.2 proof: after B was revoked, C's
`otter-client ssh --to` still answered and the server logged C's own tailnet
address.

On the revoked client, `tailscale status` reports `NeedsLogin` and
`otter-status` names the two commands that recover it: mint a new key on the
server and `sudo otter-client join <key>`. It is not a lockout; it is a new
enrolment.

## A client holds no credentials

A client that joins with a server-minted key gets **no credentials**:

| What is on a client after a join | Secret? |
| --- | --- |
| `/etc/otter/host.conf` — role, tailnet name, tag, optional preference | no: names and a tag |
| `/var/lib/tailscale/tailscaled.state` — the node's tailnet identity | the node's own private key, 0600 root: the identity `tag:raft-client` names, not a credential to anything else; it cannot mint keys, list devices or reach a server outside the ACL |
| `tailscale`/`otter-client` binaries, package files, systemd units | no |
| environment, shell history, the admin user's home | no tokens; the join reads the key from a 0600 temporary file and deletes it |

Concretely, a joined client has **no** `~/.config/gh/hosts.yml`, no
`GH_TOKEN`/`GITHUB_TOKEN`, no `/etc/otter/raft/` (that is the server's OAuth
client), and no SSH private key of its own for the raft — Tailscale SSH
authenticates the session by tailnet identity, and the `ssh` rule maps
`tag:raft-client` to `root` on `tag:raft-server`. **No credential is stored on
a client.** The one key-shaped file is the node's own tailnet private key, which
is not a credential to any service: it is the local identity the ACL already
scopes to `tag:raft-client`, and the server, not the client, holds every token.
The inventory is in the proof for #43: `find` for key-shaped files, `env`,
`gh auth status`, and the contents of `/etc/otter` and `/etc/otter/raft` on a
client.

The one documented exception is **opt-in, per machine**: a client whose owner
wants git work to happen *on that client* rather than on the server can give it
its own GitHub identity, exactly as any Arch machine would:

```sh
client$ gh auth login        # or: a token through the same 0600 stdin path
```

That is a credential the person puts there, not one the raft installs, and the
default answer to "which keys does a client need?" is **zero**. Work that needs
a repository happens on the server, where the token already is; the client's job
is the console, the tailnet path and the reachability you can test.

## Proving reachability honestly

A QEMU guest's tailnet traffic is NATed through the host once it leaves the
tailnet, so a logged-out client can still get an answer from a server when the
*host* is on the tailnet. `otter-client doctor` and `otter-status` therefore
print the address the server saw (`SSH_CLIENT`) and compare it with this node's
own tailnet address; a mismatch is a failure, not a pass. For the same reason,
`ssh --to` refuses an address: an address is exactly what a NATed test can
follow while the identity is wrong, which is why the contract keeps addresses
out of the files.

`otter-client servers` reports `reachable` only when a ping came back; an
offline member keeps `reachable: false` and its last-seen stamp, because nothing
was dialled. `otter-status --check path` remains the single server's end-to-end
check, including the identity line.
