# otter-tailnet

The one program that talks to `tailscaled`. Everything else in Otter — the
graphical installer's tailnet panel, the first-boot wizard, the control panel —
renders the five states this program reports and acts by calling its verbs. A
second `tailscale status` parser somewhere else is a second set of lies about
somebody's network, which is why this exists as a package rather than as a
function in whichever UI needed it first.

```
otter-tailnet status   [--json]
otter-tailnet up       [--authkey-file F] [--login-server URL] [--hostname N]
                       [--advertise-tags T] [--advertise-routes R]
                       [--accept-routes] [--ssh] [--timeout SECS] [--json]
otter-tailnet down     [--json]
otter-tailnet netcheck [--json]
```

## The five states

| state | means | what a UI shows |
| --- | --- | --- |
| `absent` | `tailscale` or `tailscaled` is not installed | "the tailnet client is not on this machine" |
| `needs_login` | not on a tailnet; `reason` is `logged_out`, `stopped` or `starting` | a Connect button, and `auth_url` when tailscaled has one |
| `running` | on a tailnet: `node`, `ip`, `tailnet`, `dns_name` | the machine's identity |
| `expired` | the node's key expired | "log in again, or join with a fresh auth key" |
| `error` | tailscaled said something a person can act on | its own sentence, unedited |

`status` **starts `tailscaled`** when it is not running: a fresh machine has the
unit enabled but not started, and a panel that reports `absent` because nobody
started the daemon is a panel that lies.

## Why an auth key never touches argv

`up --authkey-file FILE` passes `--auth-key=file:FILE` to tailscale, which reads
the file itself. The key never appears in this program's command line (visible in
`ps`), in its output, or in a log line, and the tests assert a key-shaped string
does not reach stdout.

## The interactive flow a GUI follows

`up --json` is one JSON event per line, so a window reads the URL the moment
tailscaled produces it instead of scraping a stream:

```
{"event":"auth_url","url":"https://login.tailscale.com/a/…"}
{"event":"state","state":"running","node":"otter-client","ip":"100.x.y.z","tailnet":"…ts.net"}
```

`netcheck --json` is meant to run **before** anyone types: `udp: false` is the
sentence "your network blocks the direct path", which is worth knowing before a
login fails rather than after.

## Tests

`bash tests/run.sh` — 34 assertions against a stubbed `tailscale` and
`systemctl`, no root, no daemon, no tailnet. Every fixture is a real
`tailscale status --json` shape from 1.106.4. `makepkg` runs it through
`check()` on every build.
