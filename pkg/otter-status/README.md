# otter-status

One command that says whether this machine works, plus the resolver every other
otter command resolves the server through. Design and the check-by-check table:
`docs/status.md`.

    otter-status                 # every check for this machine's role, in words
    otter-status --json          # one JSON object, for machines
    otter-status --check kit     # one check, and its own exit code

Exit `0` healthy, `1` degraded (it works, something wants attention), `2` broken
(kit down, no server, unreachable). A check that cannot be run is `1`, never `0`.

## What the package owns

| Path | What it is |
| --- | --- |
| `/usr/bin/otter-status` | the command, role-detected |
| `/usr/bin/otter-resolve` | the resolver's answer in words or JSON, for a shell |
| `/usr/lib/otter/resolve.sh` | the one implementation of "where is the server, can I reach it, and as whom" |
| `/usr/share/doc/otter-status/README.md` | this file |

`otter-client` depends on this package because `ssh` and `doctor` source
`/usr/lib/otter/resolve.sh`; `otter-holt` depends on it because a server has to
be able to answer "am I healthy?". One resolver, so three commands cannot
disagree about the path to the server — that disagreement was otter#35.

## The resolver

    otter-resolve                # server, transport, account, reachability, identity
    otter-resolve --json         # the same as one object
    otter-resolve --no-probe     # resolve only, do not dial
    otter-resolve --tag TAG --name HOST --user USER --timeout SECONDS

It reads `/etc/otter/host.conf` for this machine's record and the server tag, and
`tailscale status --json` for the tailnet. It dials the transport a session would
use: Tailscale's own SSH as `root` when the peer advertises it, OpenSSH as this
machine's user otherwise (unless `--user`). The probe is a no-op that also reports
who the far side thinks it is talking to, from `SSH_CLIENT`.

Exit: `0` the path answers, `1` the server is found but nothing answers, `2`
nothing in the tailnet matches (or the tailnet is unreadable).

## Tests

`tests/run.sh` runs against a saved `tailscale status --json` document, a
`host.conf` fixture, a kit state directory and stub binaries for
`tailscale`/`ssh`/`systemctl`/`podman`/`journalctl`/`pacman`/`df`. No root, no
tailnet, no network — `makepkg` runs it through `check()` on every build,
including the CI ISO build.

    cd pkg/otter-status && bash tests/run.sh
