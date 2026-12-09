# Credentials: three classes, one operator surface

Three kinds of credential live on an Otter machine: the GitHub token each kit
uses, the Tailscale OAuth client the server's raft mints join keys with, and
whatever you add yourself. The kit's AWS CLI config travels the same path as
the token, though it is profile text rather than a secret value. They used to be
set by different commands with different habits, and rotating one meant knowing
which unit to restart. `otter-secret` is the surface over all of them:

```sh
sudo otter-secret set <name>       # store a value, read from stdin
sudo otter-secret rotate <name>    # replace it and prove the consumer took it
sudo otter-secret rm <name>        # remove it, guarded while it is in use
sudo otter-secret list             # what exists, never a value
```

The storage still belongs to the package that owns the consumer - `otter-holt`
holds the kit's token, `otter-raft` holds the raft's credentials - so this tool
reaches that behaviour instead of keeping a second copy of it. `otter-holt token`
and `otter-raft rotate-credentials` keep working and write the same files.

The first boot asks for the kit's `github-token` itself (`docs/first-boot.md`):
it stores the value through `otter-secret set github-token` and then proves it
inside the kit with `otter-holt token --prove` - `gh auth status` and a
`git ls-remote` of a private repository. A token that fails that proof is
removed again, because a token `gh` accepts and a clone does not is exactly the
failure (#80) the step exists to prevent.

## The rule

A credential's **value** only ever travels one way: **stdin**.

| Never | Why |
| --- | --- |
| `otter-secret set github-token ghp_…` | argv is visible in `ps` and `/proc/<pid>/cmdline` for the life of the call, and lands in shell history |
| `OTTER_TOKEN=… otter-secret set …` | the environment is inherited by every child, dumped by `sudo -E`, and read by any process of the same user |
| a value in a file in the repo, a commit, an issue or a log line | it is copied by everything: backups, clones, search indexers |
| a value pasted into a chat or an LLM | it is now in someone else's transcript; treat it as exposed and rotate it |

```sh
read -rs TOKEN && printf '%s\n' "$TOKEN" | sudo otter-secret set github-token
sudo otter-secret set github-token < ~/github-token.txt   # from a file you delete
printf '%s\n' "$VALUE" | sudo otter-secret set my-key
```

At a terminal the prompt hides the echo. A pipe is read for exactly one line: a
second non-empty line is refused rather than silently dropped.

Files are `0600`, owned by the account that has to read them, and replaced by an
atomic rename so a reader never sees a half-written credential. Nothing prints
a value, a prefix of one, or its length - not `set`, not `rotate`, not `rm`, and
certainly not `list`.

## The three classes

| Name | What it is | Where it lives | Consumed by | If it is lost |
| --- | --- | --- | --- | --- |
| `github-token` | The per-server GitHub fine-grained token (`contents: read` on the one repository the agent works in) | `/var/lib/otter/kits/<kit>/credentials/github-token`, `0600` `otter-agent`, in a `0700` directory; mounted read-only into the kit at `/run/secrets/otter/` | `gh` and `git push` inside the kit. `otter-credentials sync` copies it into gh's own `hosts.yml` at container start - the mounted file stays the only durable copy | the kit runs; `gh` and `git push` to GitHub fail and say so. Store it again: `sudo otter-secret set github-token` |
| `aws-config` | The AWS CLI config the kit's shell reads: `sso-session` and `profile` blocks. Profile text, not a credential - the SSO token cache is machine-local, expires, and is **not** part of this | `/var/lib/otter/kits/<kit>/credentials/aws-config`, `0600` `otter-agent`, in a `0700` directory; mounted read-only into the kit at `/run/secrets/otter/` | `aws` inside the kit. `otter-credentials sync` writes it to `~/.aws/config` (`0600`, in a `0700` `~/.aws`) at container start - the mounted file stays the only durable copy | the kit runs; `aws` has no profiles. Store it again: `sudo otter-secret set aws-config < ~/.aws/config`. An SSO profile still needs `aws sso login` on the machine that uses it |
| `tailscale-oauth` | The scoped Tailscale OAuth client, `client-id:client-secret`, that mints and revokes join keys (`auth_keys` + `devices:core`, tagged `tag:raft-client`) | `/etc/otter/raft/credentials`, `0600` root, parsed (never sourced) | `otter-raft add-client`, `clients` and `revoke` | no new client can join and `clients`/`revoke` stop working. Mint a new client in the Tailscale console and `sudo otter-secret rotate tailscale-oauth`; docs/raft.md has the console steps |
| `tailscale-pool` | The fallback to the OAuth client: one long-lived `tag:raft-client` key, used when `raft.conf` says `credential pool` | `/etc/otter/raft/pool.key`, `0600` root | `otter-raft add-client` in pool mode. `clients`/`revoke` still use the OAuth client | pool mode has nothing to hand out. `add-client` says so; store a key again with `sudo otter-secret rotate tailscale-pool`, or `sudo otter-raft credential oauth` |
| `<your-name>` | Anything else: an API key for a script, a password for a backup job | `/etc/otter/secrets/<name>`, `0600` root, directory `0700`; a `.<name>.consumer` neighbour records who reads it | whatever you name with `--consumer`, or nothing | only that consumer. Nothing else on the machine reads it |

The kit token is owned by `otter-agent` and not root because that is the account
the kit's container runs as: it has to be able to read the file, and nobody else
can. That is the documented limit of rootless Podman (root and uid 1000 can read
anything belonging to the machine) - see `docs/design/server-role.md`.

`otter-raft credential` shows which of `oauth`/`pool` is active;
`sudo otter-raft credential oauth|pool` switches.

## `set` and `rotate`

`set` creates or replaces a value. `rotate` is for replacing one, and refuses
when nothing is stored (use `set` for the first one). Both read from stdin, and
both verify before they replace:

- **`github-token`**: the value is checked against `https://api.github.com/user`
  first, from a `0600` curl config so it never reaches curl's argv. A `401`
  means the token is expired, revoked or mistyped: **nothing is changed**. A
  rate limit or an unreachable github.com is a warning, not a refusal - the
  kit's own check after the restart decides, and says so. That check is
  `gh auth status`, which a fine-grained token can pass while still not being
  scoped to the repository an agent clones, so `otter-holt token --prove` adds
  the missing half: it clones (`git ls-remote`) a private repository through
  the kit's credential helper, inside the kit, and refuses the proof when that
  repository is public (it would clone without a credential) or invisible to
  the token. The repository is `--repo OWNER/REPO`, `OTTER_HOLT_PROBE_REPO` in
  `/etc/otter/holt.conf`, or the first private one the token can see.
- **`aws-config`**: shape only: INI text with at least one `[section]` header,
  no larger than 64 KiB. Nothing checks your account, role or region - `aws`
  decides whether a profile works - and nothing can log an SSO session in for
  you. The config is written to `~/.aws/config` in every kit that mounts it, but
  an SSO profile still needs `aws sso login` **on the machine that uses it**,
  because the SSO token cache is machine-local and expires. The cache is not
  synced by this seam and should not be.
- **`tailscale-oauth`**: `otter-raft` exchanges the new client for an access
  token with exactly the scopes and tag it will use, and refuses to replace the
  stored client if that fails.
- **`tailscale-pool`**: shape only (a Tailscale auth key starts `tskey-auth-`).
  A stored key is proven when a client joins with it, not before.
- **your own**: nothing verifies it, because nothing knows what it is for.

### Rotation takes effect live, or it fails loudly

The kit only rewrites its gh copy and `~/.aws/config` at container start, so
`set`/`rotate` of `github-token` or `aws-config` **restarts `holt.service`**,
says so (in-flight kit work ends), and waits for the running kit to show the new
copy - `gh` is made to authenticate with a token, and an AWS config must match
the file the kit wrote. Any of those failing exits non-zero:

```text
otter-secret: the value is stored and holt.service was restarted, but after 120s
the running kit still does not show it (loaded=stale): that is a failed rotation,
not a success. journalctl -u holt.service -n 50
```

```text
otter-secret: the running kit loaded the new value but github.com REJECTED it
(401): it is expired, revoked or mistyped.
```

If the unit is not running (an unpaired server parks at `pairing-needed`), the
value is stored and the tool says when it will be used instead of pretending it
was proved. If the restart itself fails, the message names the manual command.

The raft's credentials are read from disk on every command, so nothing has to be
restarted; `rotate tailscale-oauth` runs `otter-raft clients` afterwards, which
exchanges a token with the new client and reads devices with it. A failure there
is loud and says the rotation failed. A pool key has no live consumer: it is
honest about staying unproven until the next join.

## `list`

```text
NAME              CLASS            SET (UTC)         CONSUMER                                  LOADED
github-token      github-token     2026-12-07 11:20  holt.service (kit kit-1)                  yes
tailscale-oauth   tailscale-oauth  2026-12-07 09:02  otter-raft add-client, clients, revoke    per command
tailscale-pool    tailscale-pool   2026-12-07 09:04  otter-raft add-client (pool mode)         per command
backup-api-key    user            2026-12-07 10:00  (none recorded)                           per command

no values, prefixes or lengths are printed: this list is safe to show.
```

- **SET** is the file's modification time in UTC: when the value last changed.
- **LOADED** is what a *running* unit holds right now. `github-token` is `yes`
  when the kit's gh copy matches the stored file, `STALE (restart)` when the kit
  is running with an older copy, and `no (kit not running)` otherwise. `per
  command` means no long-running unit holds it; the consumer reads the file each
  time it runs.
- Exit `0` means nothing to fix. Exit `1` means a `fix:` line above says what:
  a file other users can read, a token the running kit has not picked up, a
  credential stored but unusable, or pool mode with no pool key.
- Built-ins that are not stored are named in a note rather than a row.

It needs root (the files are `0600` root), but it prints nothing secret, so it
is the command to run when someone asks "what is on this machine?".

## `rm`

Removing a credential that a running service needs is not a quiet operation:

- **`github-token`** while the kit is running: warns that `gh` and `git push` in
  the kit stop working, that the running kit keeps the copy it made at start,
  and that `--force` restarts `holt.service` (which ends in-flight kit work).
  Without `--force` it refuses and exits `1`. With `--force` it removes the
  file, restarts the kit, waits until the kit reports no token, and says what
  the machine looks like now: the kit runs, and `gh`/`git push` fail until one
  is stored again.
- **`tailscale-oauth` / `tailscale-pool`**: removing the authority always warns
  and names what stops working, and always needs `--force`. They are removed by
  `otter-raft rotate-credentials --remove [--pool]`, which owns the files.
- **your own**: straightforward when no consumer is recorded. When one is,
  `rm` names it (and whether it is a running systemd unit) and needs `--force`.

## Where the old commands went

| Old | New | Same file |
| --- | --- | --- |
| `sudo otter-holt token` | `sudo otter-secret set github-token` (or `rotate`) | `/var/lib/otter/kits/<kit>/credentials/github-token` |
| `sudo otter-holt token --remove` | `sudo otter-secret rm github-token` | the same file, now with the restart and the guard |
| `sudo otter-raft rotate-credentials` | `sudo otter-secret set tailscale-oauth` (or `rotate`) | `/etc/otter/raft/credentials` |
| `sudo otter-raft rotate-credentials --pool` | `sudo otter-secret set tailscale-pool` (or `rotate`) | `/etc/otter/raft/pool.key` |

The old verbs are not deprecated: they are the storage layer, and the package
READMEs still document them. What you gain through `otter-secret` is the safety
net around them: verification before replacement, the restart that makes a
rotation real, the guard on removal, and one list.

## Troubleshooting

| What you see | What it means | What to do |
| --- | --- | --- |
| `github.com rejected this value (401)` | the token is expired, revoked or mistyped | mint a fresh fine-grained token and rotate again; the stored one is untouched |
| `could not reach github.com to check the value` | no route from the host | the value is stored; the kit's own check decides, and the rotation says whether it worked |
| `STALE (restart)` in `list` | the kit is running with the gh copy or `~/.aws/config` it made at start | `sudo otter-secret rotate github-token` or `rotate aws-config`, which restarts the kit and checks |
| `loaded=no-container` | no kit container is running (unpaired, stopped, or crashed) | `sudo otter-holt doctor`, `sudo otter-pair` |
| `prove=denied` from `otter-holt token --prove` | the token is valid but cannot clone the repository it was proved against | mint a fine-grained token with `contents: read` on the repositories the agents work in, then `sudo otter-secret rotate github-token` |
| `prove=public` | the repository named for the proof is public, so cloning it needs no credential | prove against a private one: `sudo otter-holt token --prove --repo OWNER/REPO`, or pin `OTTER_HOLT_PROBE_REPO` |
| `prove=no-container` | the kit is not running, so there is nothing to prove the token inside | pair first (`sudo otter-pair`), then `sudo otter-holt token --prove` |
| `the kit image predates the credentials seam` | the image was built before the token path existed | `sudo otter-holt rebuild && sudo systemctl restart holt` |
| `aws-config` is present but `aws` has no profiles | the data is there but the profile names are wrong for that account, or `AWS_PROFILE` names one that is not in the file | inside the kit: `aws configure list-profiles`; a profile that lists but still fails wants `aws sso login` on that machine |
| `aws sso login` works on the server but not in a thread | the SSO token cache lives in the machine that ran the login, and this seam does not sync it | run `aws sso login` in the kit's shell (or on the client that needs it); the profile config itself is already synced |
| `refusing to remove it silently` | a running service needs it | re-run with `--force` if that is what you want |
| `a consumer is recorded for …` | your own credential has a recorded consumer | remove with `--force`, or leave it |

Design context: `docs/raft.md` (the OAuth client and its scopes),
`docs/first-boot.md` (what the first boot does and does not ask for),
`docs/design/server-role.md` (the kit's account, mount and limits).
