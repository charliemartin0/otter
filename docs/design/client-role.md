# The client role (design)

GitHub #9, milestone v0.1. It completes the half of the role that #6 stubbed
(`pkg/otter-installer`), and it inherits the server's shape from
`docs/design/server-role.md` rather than inventing a second one: a package under
`pkg/`, an installer step that installs it into the target, and per-host state
in `/etc/otter/host.conf`.

The client is the machine a person sits at. It carries no agent, no holt and no
kit. What it does is find a server by **identity on the tailnet** and open an
**administrative SSH session** to it that fails in seconds when the server is
not there — and it says plainly what Capy sessions can and cannot be started
from a headless console.

## What exists on disk after the role is applied

| Path | Owner | What it is |
| --- | --- | --- |
| `/usr/bin/otter-client` | package | `find`, `ssh`, `doctor` — discovery and the bounded session |
| `/etc/ssh/ssh_config.d/50-otter.conf` | package | The SSH bound: `ConnectTimeout 10`, `ConnectionAttempts 1`, `ServerAliveInterval 15`, `ServerAliveCountMax 3`. Names no host |
| `/usr/share/doc/otter-client/README.md` | package | The same story as this file, for the machine |
| `/etc/otter/host.conf` | installer | `OTTER_ROLE=client`, this machine's tailnet name and tag, and `OTTER_RAFT_SERVERS_TAG` — the one discovery input |
| `/etc/motd` | installer | The four commands a person at the console actually wants |

Deliberately absent: any address, any server host name, any key for another
machine, and any enabled `sshd`. A client is a leaf; nothing logs into it in
v0.1.

## Decisions

### C1 — Discovery reads the tailnet, and prefers the tag

**Options.** (a) A configured host name in `host.conf`. (b) MagicDNS only:
`ssh <name>` and let DNS do the work. (c) Ask the tailnet what carries
`tag:raft-server` and use the answer.

(a) is what #1 forbids. (b) is real discovery for the *name* path and is why
plain `ssh <magic-dns-name>` works with no config — but it cannot answer "which
machine is my server", which is the question a new client actually has, and it
bakes in exactly one name. **(c) is the design:** `tailscale status --json` is
the tailnet's own inventory, and `tag:raft-server` is the convention D8 already
sets. The CLI resolves the tag to a **member** and never to a fixed address; a
second server in v0.5 is another tagged node, not a client change.

The name path is kept as a first-class option (`find --name`, `ssh <host>`)
because a person who knows the name should not have to remember a tag, and
because it is the path that works even when the tag was never applied — a key
created without tags joins untagged, which #6 records as
`OTTER_TAILSCALE_TAG_APPLIED=no`. `find` lists tags per member so that failure
is visible instead of mysterious.

**More than one match.** v0.1 has one server, but the resolution rule does not
assume it: prefer members that are online, take the first by name among those,
and say which one was used and how many matched. Zero matches is an error that
lists the members the tailnet *does* have, so a wrong tag diagnoses itself.
### C2 — SSH: Tailscale's own, as `root@`, is v0.1's one path

#9's brief says to prefer Tailscale's identity-based SSH over distributing keys,
because the tailnet is the trust boundary in this design. It is better for
exactly that reason: no `authorized_keys` to hand out, no key to rotate when a
client is replaced, and the policy that already decides who sees what decides
who may log in.

**The one path v0.1 ships and documents is `tailscale ssh root@<node>`.** The
server's `tailscale up` carries `--ssh` (one line in
`pkg/otter-installer/lib/role.sh`, in #9 because it is what makes the acceptance
item true), the tailnet's `ssh` rule grants the raft as `root`, and
`otter-client ssh` emits exactly that command — `root@` is the CLI's default for
the Tailscale transport, so the CLI and this document cannot disagree. Measured
on two VMs (2026-12-06):

    [charlie@otter-client /]$ tailscale ssh root@otter-2 'id -un; cat /etc/otter/host.conf'
    root
    OTTER_ROLE="server"

**Why OpenSSH is not that path.** `tailscale up --ssh` makes tailscaled answer
port 22 for tailnet connections; the local sshd never sees an `ssh <name>` from
another tailnet member, and the rule's `users:` entry — not sshd's own accounts
— decides which account the session becomes. So the local user is refused:

    [charlie@otter-client /]$ ssh otter-2 'hostname'
    tailscale: tailnet policy does not permit you to SSH as user "charlie"
    Connection closed by 100.64.120.36 port 22

The package still ships `/etc/ssh/ssh_config.d/50-otter.conf` (bounded
`ConnectTimeout`, keepalives) and `otter-client ssh --transport openssh`, because
they are what works against a server joined **without** `--ssh` — and because
`--ssh` is one flag the installer could stop passing. It is a fallback with a
stated precondition, not a second supported path: the docs say so, and the client
says which it used.

`--user` overrides the account on either transport; `--transport` forces one.

**Open question for v0.2 — identity from the tailnet, or sshd's own accounts.**
Both work; they cost different things, and v0.1 does not settle it.

- *Tailnet identity (what ships).* The ACL says who may log in, and `users:`
  names the account, so the raft's grant is `root` and every session is a root
  shell on the server. No key or password crosses the wire, and a client that is
  replaced needs nothing. The cost: the admin account is not the one you log in
  as, `authorized_keys` and sshd's own account model stop mattering, and a rule
  written carelessly hands out root.
- *sshd's own accounts.* Drop `--ssh` from the server: sshd answers port 22
  again, the admin account (with a key, per #6's config) is the way in, and the
  tailnet is then only the transport, not the authorisation. The cost: a key or
  a password has to exist on both sides, which is the class of handling this
  design set out to avoid, and #8's credential story grows.

A hybrid (both advertised, the admin account granted in the rule) is possible
but needs the rule's `users:` to name the admin instead of `root`, which is a
tailnet-policy change, not a client one.

### C3 — Unreachable fails, it does not hang

The acceptance item is specific and it is the hard one, because Tailscale makes
the naive check lie: with the server powered off, its node stays in the tailnet
as *offline*, and a `dial()` can still be accepted locally and forwarded into
the relay. OpenSSH then sees a successful `connect()` and waits for a banner
that never comes.

Three bounds, in the order they fire:

1. **Before dialling:** the resolved member's `Online` flag is checked, and an
   offline server is reported as offline with nothing dialled (`exit 255`, the
   code ssh uses for a connection failure). This is the common case — the
   server is simply off — and it costs one `tailscale status`.
2. **The connect, including the banner exchange:** `ConnectTimeout 10` in
   `50-otter.conf`, which OpenSSH applies to `ssh_exchange_identification` as
   well as `connect()`. This is what bounds the case the offline flag cannot
   catch: a node the control plane still believes is up.
3. **An established session outliving its server:** `ServerAliveInterval 15`
   × `ServerAliveCountMax 3`, i.e. a dead session ends in ~45 s instead of
   sitting in a terminal forever.

`BatchMode` is **not** set globally: this client logs into a server that may
take a password, and `BatchMode=yes` in a system config would remove the only
way in. It is a flag (`--batch`) for scripts, and `doctor`'s probe uses it
because a health check must never prompt — "Permission denied (publickey,
password)" still proves the host answered, and the probe classifies it that way
rather than as a failure.

### C4 — A package, not installer-owned files

D2's rule is that the installer owns system identity and per-host state, and
packages own files under `/usr` and `/etc`. `otter-client` is the second kind:
identical on every client, updatable with pacman, and swappable. It is a package
in `[otter]`, installed into the target by the installer's client step, and it is
**not** in the live profile's package list — the live environment has no use for
it, exactly as with `otter-holt`.

The shell CLI is the right size for v0.1: three verbs, no daemon, no state, and
`bash -n` in the `package()` function catches the class of error a serial
console cannot show you.

`OTTER_RAFT_SERVERS_TAG` goes in `host.conf` rather than being compiled in,
because it is identity — the same kind of value as `OTTER_TAILSCALE_TAG` — and
because a raft that names its servers differently should be a file edit, not a
package rebuild. The code's fallback is `tag:raft-server`, so a hand-built
client with no `host.conf` still finds the server.

### C5 — Capy's client on a headless client: reachability, not a session

The acceptance item is "Capy's client (desktop app or browser) is available for
sessions", and on a headless client the honest version of that is narrower than
it sounds:

- A Capy session runs in Capy's cloud and lands on the **server's kit device**.
  The tailnet carries SSH and discovery only (a #1 constraint). Neither the app
  nor the web client needs the tailnet, and this role does not route anything
  over it.
- The client machine has no browser and no desktop in v0.1. "Available for
  sessions" from a console therefore means: the person can prove, from this
  machine, that the server is up and administrable — and then open Capy's app or
  web UI on whatever machine has a screen, where the server's device appears.
- Pairing a kit needs a human at a browser (#7); starting a session needs the
  person in Capy. **Nothing here pretends otherwise**, and nothing automates it.

What is delivered, and tested: `otter-client ssh -- sudo otter-holt doctor`
reaches the server's own health command over the tailnet, and `otter-client
doctor` reports the same reachability without a prompt. That is the client half
of #11's end-to-end check.

## What #9 does not change

No holt, no kit, no agent user, no podman on the client. No `sshd` enabled on
the client. No address anywhere. No change to `pkg/otter-holt`. Multiple clients
and multiple servers remain v0.5.
