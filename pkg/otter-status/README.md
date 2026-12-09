# otter-status

One command that says whether this machine works, plus the resolver every other
otter command resolves the server through. Design and the check-by-check table:
`docs/status.md`.

    otter-status                 # every check for this machine's role, in words
    otter-status --json          # one JSON object, for machines
    otter-status --json --contract  # the node contract alone: the wire format
    otter-status --check kit     # one check, and its own exit code

Exit `0` healthy, `1` degraded (it works, something wants attention), `2` broken
(kit down, no server, unreachable). A check that cannot be run is `1`, never `0`.

## What the package owns

| Path | What it is |
| --- | --- |
| `/usr/bin/otter-status` | the command, role-detected |
| `/usr/bin/otter-resolve` | the resolver's answer in words or JSON, for a shell |
| `/usr/lib/otter/resolve.sh` | the one implementation of "where is the server, can I reach it, and as whom" |
| `/usr/share/otter/schema/otter-status.schema.json` | the node contract's schema, for anything that consumes `--contract` |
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

## The node contract

`--json` is two things in one object: the node **contract** and this machine's
**check report**. The contract is the only part that may leave the machine, so
`--json --contract` emits it alone — that is what a collector (`otter-panel`)
asks each node for over the tailnet, and it runs no checks and dials nothing.

| Contract member | What it is |
| --- | --- |
| `schema` | `1`. A consumer that does not know the number does not guess. |
| `role` | `server`, `client`, or `unknown` (a machine not installed as part of a raft). |
| `hostname` | the recorded name from `host.conf`, else the kernel's. |
| `os.pretty`, `os.build` | `PRETTY_NAME`, then the Otter release (`/usr/lib/otter/version`), else `BUILD_ID`. |
| `tailscale.state` | **`otter-tailnet status --json`'s answer, verbatim**: `absent`, `needs_login`, `running`, `expired`, `error` — plus its `reason`, `node`, `ip`, `tailnet`, `dns_name`. This command never classifies the tailnet itself (#120). |
| `kit.present`, `image`, `version`, `services` | the kit unit exists, the image in the agent's store, the `otter-holt` release this machine ships, and systemd's `is-active` answer per unit. A client answers `present: false`. |
| `power.driver`, `profile`, `wanted`, `ac`, `battery`, `reason` | **`otter-power status --json`'s answer, projected**: which daemon owns the profile, what the console reads, what the rule wants, whether the machine is on AC, the battery percent (integer or `null`) and the verb's own one-sentence reason (#124). A server reads no battery, so its `ac` and `battery` are `null` while `profile` still says `performance` — a consumer renders that state rather than an empty cell. `null` (with `unavailable.power`) where the verb is not installed or produced no document. A non-zero exit is an answer too: the verb prints its document and exits 1 when the daemon and the console disagree. |
| `sessions` | Capy session counts. `null` on every machine today: sessions run in Capy's cloud and no node keeps a local record, so the count is `null` and `unavailable.sessions` says why — never a fabricated zero. |
| `storage.root_used_pct`, `home_free_bytes` | counts only: no mount paths beyond `/` and `$HOME`'s filesystem. |
| `network.wireless` | `true` when this machine has a radio, from sysfs: a bound interface with a `wireless` directory or an 802.11 phy, a PCI device of class `0x0280`, or a USB wireless controller. The bus is read rather than the interface list, because a card whose firmware never loaded registers no netdev. Optional in schema 1 (#148): a node built before it sends no member, and `false` is the honest answer for a server with a cable — it is what lets a panel tell "its link is down" from "it has no way onto the network". |
| `uptime_seconds`, `generated_at` | whole seconds, and RFC 3339 UTC. |
| `unavailable` | dotted path -> reason, for every field that is `null`. Empty when nothing was missing. |

Counts and states, never content: no session text, no repository names, no
journal lines, no tokens. The check report (`checks[]`, with its summaries,
hints and journal detail) stays on the machine and is *not* what a collector
carries.

The schema is `schema/otter-status.schema.json` (JSON Schema 2020-12), installed
at `/usr/share/otter/schema/otter-status.schema.json`.

## Tests

`tests/run.sh` runs against a saved `tailscale status --json` document, a
`host.conf` fixture, a kit state directory and stub binaries for
`tailscale`/`otter-tailnet`/`otter-power`/`ssh`/`systemctl`/`podman`/`journalctl`/`pacman`/`df`.
No root, no tailnet, no network — `makepkg` runs it through `check()` on every
build, including the CI ISO build. Both roles' contract objects are validated
against the schema file by `tests/schema-check.jq`, a jq validator (type,
required, additionalProperties, items, enum, pattern, minimum, maximum) so the
tests need no schema library; mutations prove the validator rejects what it
should, and the journal fixture proves no message text reaches the contract.

    cd pkg/otter-status && bash tests/run.sh
