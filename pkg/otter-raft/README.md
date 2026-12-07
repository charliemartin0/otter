# otter-raft

The server half of an otter raft: it holds a scoped Tailscale OAuth client and
mints the single-use keys a new client joins with, so nobody has to open the
Tailscale admin console to add a machine. Design: `docs/raft.md` and
`docs/design/server-role.md` D8.

## What the package owns

| Path | What it is |
| --- | --- |
| `/usr/bin/otter-raft` | `rotate-credentials`, `add-client`, `clients`, `revoke`, `credential`, `version` |
| `/usr/share/doc/otter-raft/README.md` | This file |

It owns no credential: `/etc/otter/raft/credentials` (0600 root) is created by
`rotate-credentials` from stdin and belongs to the host, not the package.

## The credential

A Tailscale **OAuth client** with only what these verbs need:

| Scope | Why |
| --- | --- |
| `auth_keys` (Read+Write) | create the single-use `tag:raft-client` join key |
| `devices:core` (Read+Write) | list client devices and delete one on revoke |

Both are restricted to the tag `tag:raft-client`: an auth key minted through
this credential must carry that exact tag. Creating the client is a console
step, once per server — see `docs/raft.md`. The credential is read only from
`/etc/otter/raft/credentials`, never from an argument or the environment, and
is never written to a log.

## Use

    sudo otter-secret set tailscale-oauth # paste client-id:client-secret, hidden
    sudo otter-raft rotate-credentials    # the same storage, without the wrapper
    sudo otter-raft credential            # oauth (default) or pool
    sudo otter-raft add-client --name laptop --ttl 24h
    #  -> otter-client join tskey-auth-…   (printed once; paste on the new machine)
    sudo otter-raft clients
    sudo otter-raft revoke laptop
    sudo otter-raft revoke laptop --yes   # scripts: no prompt

`otter-secret` (`docs/secrets.md`) wraps this: it stores from stdin, proves the
new client by listing the raft, and guards removal. `credential --state` and
`rotate-credentials --remove [--pool]` are the machine-facing halves of that.

`rotate-credentials --pool` stores one long-lived tagged key at
`/etc/otter/raft/pool.key`, and `credential pool` makes `add-client` serve it;
`clients`/`revoke` keep using the OAuth client in either mode. `docs/raft.md`
has the trade-offs.

`clients` shows `HOSTNAME`, `TAILNET IP`, `STATE`, `JOINED` and `LAST SEEN`
for every device carrying `tag:raft-client`; `JOINED` is the node's creation
time, so its age. `revoke` accepts a hostname, MagicDNS name or
node id, refuses a target that does not carry the client tag (so the server
itself cannot be removed with this command), and asks for confirmation unless
`--yes` is given.

## What it deliberately does not do

- No short code and no rendezvous. A code would need a public service the client
  can reach before it is on the tailnet; the handoff is one printed command, one
  paste (v0.2 S1's decision).
- No key pool and no key storage. One key is minted per `add-client`, returned
  once, and forgotten; Tailscale keeps no readable copy either.
- No tailnet policy. The client's tags come from the key; the `ssh` rule that
  lets a client reach the server lives in the tailnet's ACL (docs/raft.md).
- No ADE knowledge. This is the generic layer: `otter-holt` is Capy's, and a
  future `otter-tern` uses the same keys.
