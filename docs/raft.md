# Raft join keys: the server mints, the client joins with one command

An otter **raft** is a server and the clients that administer it over a tailnet.
Adding a client used to mean opening the Tailscale admin console on some other
machine, minting a key there, copying it, and typing it on the new machine. This
is the v0.2 S1 replacement: the **server** holds a scoped Tailscale credential
and mints the key on demand, so the whole job on the new machine is one command
and one paste.

There is deliberately **no short code**. A short code needs a rendezvous the
client can reach *before* it is on the tailnet, and the server is unreachable
before the join by design. The handoff is:

```text
server$  sudo otter-raft add-client --name laptop
         otter-client join tskey-auth-…

laptop$  sudo otter-client join tskey-auth-…
```

Two commands written, one pasted. The key is shown once and stored nowhere.

## Pieces

| Piece | Where | What it does |
| --- | --- | --- |
| Tailscale OAuth client | server, `/etc/otter/raft/credentials` (0600 root) | the authority to mint and revoke `tag:raft-client` keys |
| Pool key (fallback) | server, `/etc/otter/raft/pool.key` (0600 root) | one long-lived `tag:raft-client` key, used when `raft.conf` says `pool` |
| `otter-raft` | server, `/usr/bin` | `add-client`, `clients`, `revoke`, `rotate-credentials` |
| `otter-client join` | every client, `/usr/bin` | consumes a key, asserts the tag it got, proves the path |

Design: `docs/design/server-role.md` D8 (tags come from the key) and the v0.2
plan's S1 decision. The credential is generic: `otter-holt` is Capy's half of
the server role, and a future ADE uses these same keys.

## Create the OAuth client (once per server)

Do this in the Tailscale admin console, as an Owner or Admin:

1. Open **Settings → Trust credentials** and choose **Credential → OAuth**.
2. Select the scopes, **Read + Write** for both:

   | Scope shown in the console | Scope id | Why this tool needs it |
   | --- | --- | --- |
   | Auth keys | `auth_keys` | create the single-use join key |
   | Devices | `devices:core` | list clients and delete one on revoke (`devices:core` includes read) |

3. Select the tag **`tag:raft-client` on the Auth keys scope**. The console
   attaches tags per scope, and only the tag on **Auth keys** permits minting;
   a tag on Devices does nothing for `add-client`. (Tokens can still be issued
   with just the scopes, so `clients` works while `add-client` is refused —
   that asymmetry is the trap below.)
4. **Generate credential**, then copy the **client ID** and **client secret**.
   The secret (`tskey-client-…`) is shown once.

That is the narrowest set that makes `add-client`, `clients` and `revoke` work.

### The tag has to be granted twice (the hour-long trap)

Two independent things must both allow `tag:raft-client`, and Tailscale's error
is the same for either:

1. **Trust credentials → the OAuth client:** the tag is attached to the
   **Auth keys** scope (see step 3). Requesting a token with
   `scope=auth_keys devices:core` and `tags=tag:raft-client` must succeed;
   `otter-raft` always sends exactly that.
2. **The tailnet's `tagOwners`:** the credential must be allowed to hand the
   tag to the devices it creates. If the tag is owned only by Charlie's user,
   a workload credential still cannot mint with it. Give the tag itself
   ownership:

   ```json
   "tagOwners": {
     "tag:raft-client": ["autogroup:admin", "tag:raft-client"],
     "tag:raft-server": ["autogroup:admin", "tag:raft-server"]
   }
   ```

Without either half, `POST /api/v2/tailnet/-/keys` answers
`400 {"message":"requested tags [tag:raft-client] are invalid or not permitted"}`
and so does an OAuth token request that names the tag. The credential still
exchanges a token with `scope=devices:core auth_keys`, so `clients` lists the
tailnet and everything looks healthy — **only minting fails, and it is not a
scope problem**. Fix the Auth keys tag first, then `tagOwners`, then retry the
same command; no client or server reinstall is involved.
One honest limit: `devices:core` is read/write over the tailnet's device list,
so the credential can in principle delete a device that is not a raft client.
`otter-raft revoke` refuses any target that does not carry `tag:raft-client`
(so the server cannot be removed this way), but the credential is still a
server-shaped secret and belongs on the server only.

### Store it on the server

```sh
sudo otter-secret set tailscale-oauth
Tailscale OAuth client (client-id:client-secret, input hidden):
```

Paste **one line**, `client-id:client-secret`, and press Enter. The input is not
echoed; it is read from stdin, never from argv or an environment variable. The
credential is exchanged for a token first and only then replaces the stored one,
so a typo leaves the working credential in place, and the command goes on to
prove the new client can list the raft's devices. `sudo otter-raft
rotate-credentials` is the same storage without that wrapper, and
`docs/secrets.md` is the surface over every credential a machine keeps. It creates
`/etc/otter/raft/credentials`, mode 0600 root, from a temporary file written in
the same directory and renamed.

The file is shell-shaped but is parsed, not sourced:

```sh
TS_OAUTH_CLIENT_ID="…"
TS_OAUTH_CLIENT_SECRET="tskey-client-…"
```

Keep it out of backups and configuration management. To rotate, create a new
OAuth client, run `sudo otter-secret rotate tailscale-oauth`, confirm the old one
is gone from **Trust credentials**, and delete the old client there.

## First client

On the server:

```sh
sudo otter-raft add-client --name laptop
```

It mints one key with `tag:raft-client`, `reusable: false`, `ephemeral: false`,
`preauthorized: true`, and a 24-hour lifetime (override with `--ttl 7d`; the
ceiling is Tailscale's 90 days). It prints exactly one line containing the key,
inside the command the new machine runs. Nothing on the server stores the key;
Tailscale returns it only in that one response.

On the new machine — installed as a client, whether or not it has joined a
tailnet yet:

```sh
sudo otter-client join tskey-auth-…
```

`join` does four things, and fails with the real cause at any step:

1. **Joins** with `tailscale up --reset --auth-key=file:…`, so the key never
   appears in `ps`. It waits for the backend to reach `Running`.
2. **Asserts the tag** by reading `tailscale status --json` *after* the join.
   Tags come from the auth key, not from the command: a key minted for the
   wrong role produces a node the ACLs treat as that role (the v0.1 acceptance
   measured exactly that). A wrong tag is an error, not a warning.
3. **Finds the server** by `tag:raft-server` (or `OTTER_RAFT_SERVERS_TAG` in
   `/etc/otter/host.conf`) and resolves it through **MagicDNS** — never an
   address from a file.
4. **Proves the path** with `ssh -o BatchMode=yes root@<server> true`, the same
   account `otter-client ssh` dials (#35/#37). If the tailnet's policy allows
   the `ssh` rule but not raw `tcp:22`, it falls back to
   `tailscale ssh root@<server> true` and says which transport answered.

A successful join ends with the endpoint it settled on:

```text
joined laptop.tail5d9112.ts.net (100.102.1.61)  tags: tag:raft-client
server: otter.tail5d9112.ts.net -> 100.76.229.51
path: ssh root@otter.tail5d9112.ts.net (tailnet 100.76.229.51) answered a no-op
ready: otter-client ssh    otter-client doctor
```

`join` updates `OTTER_TAILSCALE_JOINED="yes"` in `/etc/otter/host.conf` so
`otter-client doctor` tells the truth afterwards. The key is single-use: the
next join needs a new one.

### The tailnet policy this assumes

The client's tag and the server's tag are the identity; the ACL decides the
path. The raft's policy needs an SSH rule (or a `tcp:22` grant) that lets
`tag:raft-client` reach `tag:raft-server` as `root`:

```json
"ssh": [
  {
    "action": "accept",
    "src":    ["tag:raft-client", "tag:raft-server"],
    "dst":    ["tag:raft-server"],
    "users":  ["root"]
  }
]
```

Without it the client joins the tailnet and `join` fails at the path proof with
"the tailnet's policy does not permit …" — the machine is on the tailnet, only
the way in is closed. `otter-client join` cannot change the ACL, and says so.

## Second and later clients

The same pair of commands, one key each. One key enrols one node whatever its
`reusable` flag says (measured three times in v0.1), so `add-client` mints one
key per client and never hands out a shared one.

```sh
sudo otter-raft add-client --name desk --ttl 1h
sudo otter-raft clients
```

`clients` lists every tailnet device carrying `tag:raft-client`:

```text
HOSTNAME                     TAILNET IP       STATE    JOINED               LAST SEEN
desk.tail5d9112.ts.net       100.64.0.6       offline  2026-12-04T09:00:00Z 2026-12-05T10:00:00Z
laptop.tail5d9112.ts.net     100.102.1.61     online   2026-12-06T19:00:00Z 2026-12-06T20:00:00Z
```

`STATE` is the control plane's `connectedToControl`, `JOINED` is the node's
creation time (how old its enrolment is) and `LAST SEEN` is what Tailscale last
recorded; an offline client is still a member of the raft.

On the client side, `otter-client servers` lists the servers that carry the
tag with reachability, latency and last seen, `otter-client prefer` records a
default server by name, and `otter-client ssh --to NAME` reaches one. Revoking
one client leaves the others working; docs/multi-client.md is the shape.

## Revoking a client

```sh
sudo otter-raft revoke laptop
Revoke client 'laptop' (100.102.1.61, online) from the tailnet?
It loses tailnet access at once and must join again with a new key. [y/N]
```

It accepts a hostname, MagicDNS name or node id, refuses targets without the
`tag:raft-client` tag, and asks for confirmation (use `--yes` in a script).
Deleting the device invalidates its node key: the machine disappears from the
tailnet immediately and cannot reach the server. To bring it back, mint a new
key and run `otter-client join` again.

A client that is merely *offline* is not revoked; revoke is for a machine that
should no longer be in the raft (lost, reinstalled, retired).

## When the credential expires, is rotated or is revoked

An OAuth client does not expire — it is a long-lived trust credential, unlike
the 90-day API tokens — so there is no scheduled breakage. The things that do
happen:

| What happened | What still works | What to do |
| --- | --- | --- |
| The OAuth client secret was rotated in the console | every joined client; the nodes' own keys are independent | create/keep the new secret, run `otter-secret rotate tailscale-oauth` with it |
| The OAuth client was deleted or lost its scopes/tag | every joined client | create a new OAuth client, `otter-secret rotate tailscale-oauth`, delete the old one |
| The credential file is missing or unreadable | every joined client | `otter-secret set tailscale-oauth` |
| Tailscale returns 401/403 from `add-client`, `clients` or `revoke` | every joined client | read the message: it names the client, scopes and tag; fix the credential and rotate |
| `400 requested tags … are invalid or not permitted` | the tag is not on the credential's **Auth keys** scope, or `tagOwners` does not let the credential assign it (see "the tag has to be granted twice") | fix both halves; no reinstall |

The failure is contained: `add-client`/`clients`/`revoke` are the only commands
that use the credential. A server whose credential is broken can still be
reached by its clients; it just cannot add or remove one until the credential
is fixed.

`otter-secret rotate tailscale-oauth` (and `rotate-credentials` under it)
verifies the new client against the token endpoint before replacing the file, so
a wrong secret never takes the working one away, and then proves the stored
client by listing the raft. `docs/secrets.md` has the full rotation story.

## Troubleshooting

| Symptom on `otter-client join` | Cause | Fix |
| --- | --- | --- |
| `the key has expired` | past the `--ttl` | mint a new key: `sudo otter-raft add-client` |
| `rejected the key as not valid` / `consumed by the first join` | single-use key already spent, or revoked | mint a new key |
| `carries [tag:raft-server], not tag:raft-client` | the key was minted for the wrong role | revoke the node in the console, mint a client key on the server |
| `the tailnet's policy does not permit root@…` | ACL has no `ssh` rule / `tcp:22` grant for the raft | fix the tailnet ACL (above) |
| `MagicDNS does not resolve …` | client's resolver not using `100.100.100.100`, or the server's MagicDNS name is not set | `tailscale status`, `resolvectl status`, check `accept-dns` |
| `no machine carries tag:raft-server` | the server has not joined, or its own key lacked the tag | check `otter-client find` on the client; re-tag/rejoin the server |
| `the only server … is offline` | the server is down | start it; nothing was dialled |
| `backend state 'NeedsLogin'` | the key was refused or the control plane did not answer | `sudo tailscale status` for the control plane's reason |

On the server, `sudo otter-raft clients` failing with 401/403 is a credential
problem (see the table above), not a tailnet problem.

## Fallback: one long-lived pool key (`credential pool`)

The OAuth path is the default. An operator who will not store an OAuth client
can use one long-lived `tag:raft-client` key, minted in the console once per
server, and every client joins with it. The **client** UX is identical
(`otter-client join <key>`), so only the server's backing changes.

1. In the Tailscale console, create a **reusable** auth key tagged
   `tag:raft-client` and copy it.
2. On the server, store it (read from stdin, 0600, never argv):

   ```sh
   sudo otter-secret set tailscale-pool
   Tailscale pool auth key (tag tag:raft-client, input hidden):
   ```

   (`sudo otter-raft rotate-credentials --pool` writes the same file without
   the `otter-secret` wrapper.)

   It lands at `/etc/otter/raft/pool.key`.
3. Switch the server:

   ```sh
   sudo otter-raft credential pool
   sudo otter-raft credential            # mode: pool
   ```

`add-client` now prints the stored key instead of minting one. `clients` and
`revoke` still go through the OAuth client's `devices:core` scope, so
`/etc/otter/raft/credentials` has to be stored in pool mode too — the two
credentials do different jobs.

```sh
sudo otter-raft credential oauth   # switch back; the default
```

Honest costs of pool mode:

- the key is long-lived and **readable from the file**, so "printed once"
  becomes "the same key for every client until you rotate it"; a leak is a
  re-enrolment, and revoking one client does not invalidate the key;
- Tailscale's own UI decides whether a reusable key really enrols many nodes.
  v0.1 measured one key enrolling one node even when marked reusable
  (`API key … not valid` on the second use); if that is still true on this
  tailnet, the pool exhausts after one client and OAuth is the only path that
  scales. `add-client` cannot detect that for you: the second join fails on the
  client with "not valid", and the fix is to mint a new pool key.

## Security notes

- The key is a bearer secret until it is spent. `add-client` prints it once,
  inside the pasted command, and writes it to no file; `join` passes it to
  tailscaled as a 0600 file (`--auth-key=file:`) and deletes it on exit.
- The OAuth client secret is read only from `/etc/otter/raft/credentials`
  (0600 root), travels to the API in a 0600 curl config (never argv), and is
  never logged. Access tokens are requested with exactly the credential's
  scopes and tag (`scope=auth_keys devices:core`, `tags=tag:raft-client`) so a
  misconfigured credential fails at the token boundary with a clear error. Error paths redact `tskey-…` and Tailscale's `API key <id>`.
- The credential mints only `tag:raft-client` keys and cannot move a node into
  the server role.
- Revoke is the only destructive verb; it is tag-filtered and confirmed.
