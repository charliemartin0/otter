# otter-secret

One operator surface for every credential a machine keeps: `set`, `rotate`,
`rm` and `list`. The reference is [`docs/secrets.md`](../../docs/secrets.md);
this file is what the package owns.

## What the package owns

| Path | What it is |
| --- | --- |
| `/usr/bin/otter-secret` | the commands below |
| `/usr/share/doc/otter-secret/README.md` | this file |

It owns no credential. The kit's GitHub token and its AWS CLI config belong to
`otter-holt`, the raft's OAuth client and pool key to `otter-raft`; both are
reached through their own commands, so there is one storage path per class and
no second copy. A
credential of your own lives at `/etc/otter/secrets/<name>`, which this package
creates on demand and never ships.

## Use

    sudo otter-secret list                          # names, classes, times, consumers, never a value
    sudo otter-secret set github-token < token.txt  # checked against github.com first
    sudo otter-secret set aws-config < ~/.aws/config  # profiles only, never an SSO cache
    sudo otter-secret rotate github-token           # restarts holt and proves it
    sudo otter-secret set tailscale-oauth           # client-id:client-secret, hidden
    sudo otter-secret set my-api-key --consumer backup.timer
    sudo otter-secret rm my-api-key                 # refuses while a consumer is recorded
    sudo otter-secret rm github-token --force       # ... and restarts the kit

The value is read from stdin and only from stdin: never an argument (argv is
visible in `ps`), never an environment variable, never a log line. At a terminal
the echo is off; a pipe must hold one non-empty line.

Exit codes: `0` done or healthy, `1` refused or unproven, `2` usage.

## What it does on top of the storage

- **Verification before replacement.** A GitHub token is checked against
  `api.github.com/user` from a `0600` curl config; a `401` refuses without
  touching the stored value. The raft already exchanges its client for a token
  before replacing it.
- **Rotation that takes effect.** The kit only rewrites its gh config at
  container start, so `set`/`rotate github-token` restarts `holt.service`, says
  so, waits for the running kit to show the new copy and makes the kit's `gh`
  authenticate. A failure is non-zero and names the next command.
- **Removal with a guard.** `rm` of a credential a running service needs warns,
  names what stops working and requires `--force`; with it, the tool restarts
  the consumer and reports the state the machine is left in.
- **A list that is safe to show.** No value, no prefix, no length.

## Tests

`makepkg` runs `tests/run.sh` through `check()`: `otter-holt`, `otter-raft`,
`systemctl` and `curl` are stubs, so no root, no kit, no raft, no network and no
secret are involved. The claims a stub cannot make - a kit reloading the token,
github.com answering `401`, systemd restarting `holt` - are proved in a VM; see
`reports/AGEN-29.md` in the captain drive.
