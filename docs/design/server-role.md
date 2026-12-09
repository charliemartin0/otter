# The server role: holt (design)

Draft for GitHub #7, milestone v0.1. Design only — no code in this PR, and
nothing here has been implemented. It builds on the merged spike
(`spike/dock-podman/`, PR #12) rather than re-deriving it, and stays inside the
v0.1 boundary: one agent, one server, one client, no ADE picker, VM-only.

Naming (decided): distro **otter**, personal pacman repo `[otter]`, packages
`otter-*`. The always-on server daemon is **holt** (an otter's den); the worker
agent containers it keeps alive are **kits** (young otters); the group of hosts
and clients that hold on to each other over the tailnet is a **raft**.

## Summary

The server role turns an installed otter machine into a home for exactly one
Capy worker. It is three things layered on each other:

1. A **generic agent layer**, created once by the installer (#6): a dedicated
   OS user `otter-agent` (uid/gid 1000, non-login), a state root
   `/var/lib/otter/kits/<kit>/` owned by that user, and rootless Podman
   available to it. Nothing in this layer knows about Capy.
2. A **swappable ADE package** `otter-holt`: the systemd unit `holt.service`,
   the image build context (Containerfile), a small CLI
   `/usr/bin/otter-holt` (`run`, `pair`, `rebuild`, `doctor`), and one config
   file `/etc/otter/holt.conf`. Swapping in `otter-tern` later means a
   different unit + image + CLI package on the *same* layer 1.
3. A **kit**: the running worker — one container, built at install time from
   the shipped Containerfile, running `capy dock` non-root as uid 1000 with
   all mutable state (device pairing, worktrees) in a bind directory that
   survives reboot, image rebuild and package swap.

The shape is the spike's shape: glibc image, `--userns=keep-id`, binary under
`/opt/capy`, device identity in `$HOME/.capy/dock` inside mounted state. Two
deliberate deltas from the spike, both argued below: a **system unit** with
`User=otter-agent` instead of a user unit, and **bind directories** under
`/var/lib/otter/kits/` instead of a named podman volume.

The honest headline risks: rootless Podman does not fence the kit's own token
from the same uid or from root, and the first pairing needs a human with a
browser; both are designed for, neither is solvable in v0.1.

## What exists on disk after the role is applied

From a fresh otter install (ISO boots → installer #6 applies the server role),
the machine carries, in addition to a base otter install, a Tailscale join, and
an admin account:

| Path / object | Owner | What it is | Who creates it |
| --- | --- | --- | --- |
| `otter-agent` user, uid/gid 1000 | — | Dedicated non-login account, its own group, no other groups, shell `/usr/bin/nologin`, subuid/subgid range `100000–165535` | installer (#6) |
| `/var/lib/otter-agent/` | 1000:1000 | `$HOME` of the agent user: Podman image storage and per-user config | installer |
| `/var/lib/otter/kits/` | root 0755 | Parent of kit state; root-owned so the agent cannot rename its own state root | installer |
| `/var/lib/otter/kits/kit-1/home/` | 1000:1000, 0700 | The kit's `$HOME/.capy`: device identity (`dock/credential.json`), daemon state, `worktrees/`. Mounted into the container at `/home/capy/.capy` (rw) | installer |
| `/var/lib/otter/kits/kit-1/src/` | 1000:1000 | Linked clones (`--dir /home/capy/repos`); optional, may be empty | installer |
| `/var/lib/otter/kits/kit-1/credentials/` | 1000:1000, 0700 | Per-kit host credentials for #8 (e.g. `github-token`, mode 0600). Mounted read-only at `/run/secrets/otter/` | #8's mechanism; directory itself installer |
| `/usr/bin/otter-holt` | package | CLI: `run` (unit ExecStart wrapper), `pair` (interactive pairing), `rebuild` (rebuild image), `doctor` (health check) | package `otter-holt` |
| `/usr/lib/systemd/system/holt.service` | package | System unit, `User=otter-agent`, `Restart=always`, enabled | package |
| `/etc/otter/holt.conf` | package | EnvironmentFile read by the unit: user, kit name, image tag, state paths, optional CPU/memory caps | package (`.pacnew` on edits) |
| `/usr/share/otter/holt/Containerfile` | package | Image build context (spike's Containerfile, plus `#10`'s research tools when that lands) | package |
| image `otter-holt:local` | — | Debian glibc image, uid 1000 `capy` user, Dock under `/opt/capy`; built **on the server at install time** as the agent user | built by `otter-holt rebuild` |
| `/run/otter/holt/status` | runtime | Health marker written by the wrapper: absent = normal; `pairing-needed` = parked | holt at runtime |
| `/etc/otter/host.conf` | #6 | Per-host record: role, Tailscale name/tag, admin account. #7 only reads it | installer (#6) |

The kit's device identity lives in `kit-1/home/dock/` — the container is its
own Capy device, exactly as the spike proved (`device_…` id, `credential.json`
mode 600). The human admin account has uid ≥ 1001 and is the only SSH-capable
account; `otter-agent` cannot log in at all.

`/etc/otter/holt.conf` defaults:

    OTTER_AGENT_USER=otter-agent
    OTTER_HOLT_KIT=kit-1
    OTTER_HOLT_IMAGE=otter-holt:local
    OTTER_HOLT_STATE=/var/lib/otter/kits/kit-1/home
    OTTER_HOLT_REPOS=/var/lib/otter/kits/kit-1/src
    OTTER_HOLT_CREDENTIALS=/var/lib/otter/kits/kit-1/credentials
    OTTER_HOLT_CPUS=
    OTTER_HOLT_MEMORY=

The unit (as exercised in a QEMU/KVM VM by otter#21; the shipped file is this
plus its comments):

    [Unit]
    Description=Otter holt: keeps a Capy dock kit alive
    Wants=network-online.target
    After=network-online.target tailscaled.service
    StartLimitIntervalSec=300
    StartLimitBurst=12

    [Service]
    User=otter-agent
    Group=otter-agent
    EnvironmentFile=/etc/otter/holt.conf
    Environment=XDG_RUNTIME_DIR=/run/user/1000
    ExecStartPre=+/usr/bin/install -d -m 0755 /run/otter
    ExecStartPre=+/usr/bin/install -d -o otter-agent -g otter-agent -m 0755 /run/otter/holt
    ExecStartPre=-/usr/bin/podman rm -f kit
    ExecStart=/usr/bin/otter-holt run
    ExecStop=-/usr/bin/podman stop -t 10 kit
    Restart=always
    RestartSec=5
    RestartPreventExitStatus=0
    Delegate=yes
    TimeoutStartSec=300

    [Install]
    WantedBy=multi-user.target

## Decisions

Each fork below states the options worth arguing. Small choices are not
ceremonialised.

### D1 — The agent account: one dedicated, non-login user, pinned to uid 1000

**Options.** A shared login account (how the spike ran: Charlie's own uid, a
user unit, no dedicated account) vs a dedicated `otter-agent` user. The
dedicated user is forced by the product: Capy's docs say a shared server needs a
dedicated account for the dock, the acceptance criteria want `podman ps` to
show the container as "the agent user", and v0.4's multi-agent future needs a
uid that is not anyone's login.

**Uid 1000, and why.** `--userns=keep-id` maps the invoking host uid to the
same uid inside, and the image's non-root account is uid 1000. The spike proved
the combination works when the host uid *is* 1000; a different host uid shifts
the image's uid-1000 files into the subordinate range and breaks the
image-user/volume-ownership match. So: the installer creates `otter-agent`
first, taking uid/gid 1000, and the admin account afterwards (uid ≥ 1001).
Podman ≥ 5 also accepts `--userns=keep-id:uid=1000` to keep a non-1000 host uid
mapped to the image user; that variant is *not* spike-proven and is the
fallback if Charlie wants uid 1000 for the admin (`omarchy`'s Charlie is
already uid 1000, so this matters on real hardware in v0.2).

**The rest.** Home `/var/lib/otter-agent` (server machine: not `/home`, nothing
interactive), subuid/subgid `100000–165535` (required by rootless Podman; must
not overlap another user's range — installer's job to check), no supplementary
groups — not wheel, not docker. No password, SSH refused by `nologin`.
Subcommand `pair` reaches the agent user via `runuser` from root, so the
account never needs a login.

### D2 — Packaging: base layer in the installer, everything Capy-shaped in `otter-holt`

**Options.** (a) Two packages: a generic `otter-agent` package (sysusers.d,
dirtree) plus per-ADE packages. (b) One package `otter-holt` plus role glue in
the installer. (c) Everything in the installer, no package.

**Recommendation: (b).** The generic layer is *system identity* — a UID, a home
directory, linger, pods of state directories — and pacman's contract is files
under `/usr` and `/etc`, not user rows in `/etc/passwd`: a package that creates
a user can never cleanly remove it, and two ADEs would both want to own it.
That layer belongs to the installer (#6), which already runs as root and
already owns per-host system state. The ADE package then contains everything
swappable — unit, Containerfile, CLI, config — and `pacman -Rns otter-holt` +
`pacman -S otter-tern` is a real, if manual, ADE swap in v0.2+. Option (a)
builds the abstraction before the second consumer exists; revisit at v0.4
multi-agent. Option (c) makes updates impossible without running the
installer again.

What is *not* in the package: the agent user, the state directories, linger,
`/etc/otter/host.conf` — all installer-owned, because an installed system
should survive removing the ADE package.

The package ships in `[otter]` like every other distro package. It is **not**
added to the live profile's `packages.x86_64` — the live environment has no
use for it; the installer installs it into the target system from the same
`[otter]` repo (how the repo reaches the installed system is #6's problem).

### D3 — System unit with `User=`, not a user unit with linger (but linger anyway)

**Options.** The spike's shape — a **user unit** in
`~/.config/systemd/user/` plus `loginctl enable-linger` — is proven to a
reboot. A **system unit** in `/usr/lib/systemd/system/` with
`User=otter-agent` matches how servers are normally managed but was not
exercised by the spike.

**Recommendation: system unit, now proven — with three details the naive
sketch gets wrong.** Package-owned file (user units live in a home
directory a package must not touch); `systemctl status holt` and
`journalctl -u holt` work over plain SSH from the admin account, which is
exactly the acceptance verification in #7; per-user unit management for a
`nologin` user otherwise needs `machinectl shell` or
`runuser -u otter-agent -- systemctl --user`, i.e. the CLI would have to wrap
everything. Linger is still enabled — rootless Podman behind a system unit
needs `/run/user/1000` to exist, and linger creates it at boot without a
login.

This was the design's flagged-unproven delta, and the first VM attempt
(otter#21, `renders/AGEN-10/serial-run1.txt`) failed exactly there, surfacing
three details the indicative unit above now carries because each one fails
quietly if missed:

1. **`%U` expands to 0 here, not 1000.** In a system unit the specifier
   resolves against the manager's user (root), not the `User=` account, so
   the draft's `Environment=XDG_RUNTIME_DIR=/run/user/%U` showed
   `systemctl show -p Environment` → `/run/user/0`, sending every `podman`
   call to `lstat /run/user/0: no such file or directory`. The path is
   literal, `/run/user/1000`.
2. **`Delegate=yes` is required.** Without a delegated cgroup subtree the
   container fails with `error opening namespace handles: Permission denied`
   — rootless Podman cannot create the container's cgroup under a root-owned
   system unit cgroup without it.
3. **`ExecStop` carries the `-` prefix.** A unit that parks before ever
   starting a container has nothing to stop; an unprefixed failing `ExecStop`
   turns the park into `failed` instead of `inactive`, hiding the
   `pairing-needed` state behind a crash state.

With those three, the system unit works in a real VM boot and the user-unit
fallback was never needed. The rejected alternative, for the record: the
spike's user unit in `~/.config/systemd/user/` plus linger, proven to a
reboot but needing per-user wrappering for a `nologin` account.

### D4 — Kit state: bind directories under `/var/lib/otter/kits/`, not a named volume

**Options.** The spike used a named volume (`capy-dock-home`), which survives
reboot and rebuild and lives wherever the user's container storage lives. A
plain bind directory with the same ownership has identical semantics — same
uid 1000 owner, same contents, same mountpoint inside the container — and the
spike already bind-mounted its `src` directory, so bind mounts per se are
proven on this device.

**Recommendation: bind directory.** A stable, root-visible path that #8 can
drop a token next to, that `otter-holt doctor` can check directly (pairing
file presence) without shelling into container storage internals, that an
admin can back up and inspect, and that does not silently depend on where
Podman keeps volumes. `chown 1000:1000, chmod 0700` per-kit directory; parent
root-owned (D-table above). The named-volume fallback is a config change
(`OTTER_HOLT_STATE` naming a volume), so this decision is cheap to reverse.

### D5 — The image: built on the server at install time

**Options.** (a) Build at install from the package's Containerfile.
(b) Bake the image into the ISO/`[otter]` repo. (c) Pull from a registry.

**Recommendation: build at install.** Against (b): the ISO artifact is already
~451 MB of a 0.5–2 GB plan allowance — carrying a ~1 GB Debian image makes CI
storage the binding constraint, and a baked image stales with every Dock
release. Against (c): there is no registry, no publishing pipeline, and the
repo is private (publishing the image publicly would be fine — the image holds
no secrets — but publishing *infrastructure* is v0.2 work). For (a): the
installed system has network by then anyway (Tailscale just joined), the build
is one `podman build` as the agent user taking a few minutes, and image rebuilds
are pairing-neutral, which the spike proved outright (`--no-cache` rebuild, same
device id, no re-pair).

The Containerfile pins the base image by digest
(`docker.io/library/debian:bookworm-slim@sha256:…`); the Capy dock installer
inside floats to current stable (Dock self-updates anyway — the spike's image
held 0.11.0), recorded as an image label for provenance. Drift in Debian
packages and Dock version at build time is accepted; trade-off stated in
Risks.

**Image updates are v0.1-manual:** after a package upgrade changes the
Containerfile, the admin runs `sudo otter-holt rebuild && sudo systemctl
restart holt`. Nothing auto-rebuilds. A pacman hook or an image-freshness check
in the wrapper is v0.2+.

### D6 — Pairing: guided, at install, by a human who is already standing there

Dock's first run needs an interactive terminal and a code approved in Capy's
web app; the spike proved it refuses to pair otherwise. This cannot be
automated and the design does not pretend otherwise.

**Options.** Pair inside the installer (it already has a root TTY and the
human's attention) vs pair later over SSH on first boot.

**Recommendation: pair during the installer's last step, with
`sudo otter-holt pair` available forever after** for re-pairing. The
installer already asks interactive questions; this is one more, with a
skip option. If skipped, the service parks in `pairing-needed` (D7) and the
console/motd says the one command to run later.

The flow the human actually experiences on a headless server:

```mermaid
sequenceDiagram
    participant H as Human at console (installer TTY)
    participant I as Installer (#6)
    participant W as otter-holt pair
    participant D as capy dock (in container, same TTY)
    participant C as capy.ai on phone/laptop

    I->>H: "Pair the server now? (y/n)"
    I->>W: run, as root, dropping to otter-agent via runuser
    W->>H: "Open capy.ai/settings/devices → Pair a device on any device"
    W->>D: podman run -it ... otter-holt:local dock (same TTY)
    D->>H: pairing link + QR + code
    H->>C: type code, check hostname/org/name, approve
    C-->>D: device approved
    D->>H: "Paired · Connected" — press Ctrl-C
    W->>D: podman run ... capy dock status (non-interactive probe)
    W->>H: "kit-1 paired as <device id>; starting holt.service"
    W->>W: clear /run/otter/holt/status, systemctl start holt
```

What the installer must pre-arrange for this to work: agent user, state
directories, image built (D5), unit enabled, `loginctl enable-linger` done.
What it must print if skipped: `sudo otter-holt pair` — that is the entire
recovery story.

**Re-pairing.** Wiped kit state or a device revoked in Capy's settings remove
the pairing credential the same way, and the stored device id stops
authenticating. The recovery is identical: run `sudo otter-pair`, approve a
new code, and the kit becomes a *new* device — Capy pairs devices, not files.
Worktrees from the wiped volume are gone: git history survives in the
remotes, open thread state does not. The old device should be revoked in
Capy's device settings; the doctor prints that reminder whenever it sees a
dead device id.

**Amended by v0.2 S2 (2026-12-07): pairing moves to first boot.** The
recommendation above (pair inside the installer) was the wrong call, and the
v0.1 acceptance run is the evidence: a pairing failure cost the install, and
`capy dock` holds the tty in raw mode, so the installer could not take its
console back — that run paired by hand afterwards. The installer now stops
offering, and the installed machine pairs at its first boot, where the network
is up and a failed approval costs nothing. `otter-pair` replaces what `otter-holt
pair` did with a QR, the link and the code in text, a fresh code when one
expires (rather than dying), and a confirmation whose default is Yes — Dock's
own inline Yes/No defaults to No, which lost two approvals in that run. The
success line is `paired as <host> (<device>) · kit <state> · reachable at
<tailnet name>`. The park in D7 is unchanged, and it is what makes a skip
harmless. Details: `docs/first-boot.md`.

### D7 — The run gate: park on "pairing needed", restart on crash, never loop

**Options.** The spike's raw unit (`ExecStart=podman run`, `Restart=always`)
crash-restarts cleanly, but an unpaired dock exits asking for a TTY, so a
fresh server would restart forever — and the VM showed systemd's default
start limits never stop it, precisely what #7's last acceptance item
forbids.

**Recommendation: a wrapper gate.** `/usr/bin/otter-holt run` checks the
pairing state before `exec`'ing the podman run: if the pairing credential
(`$OTTER_HOLT_STATE/dock/credential.json`) is absent, *or* dock just reported
it unusable, it writes `pairing-needed` to `/run/otter/holt/status`, logs one
line (`holt: waiting for pairing — run 'sudo otter-pair'`), and exits 0.
Exit 0 parks the unit in `inactive` (distinct from `failed`, and distinct
from admin-stopped, which the admin did on purpose and does not want a status
marker for) — which takes `RestartPreventExitStatus=0`, because
`Restart=always` otherwise restarts even clean exits and would turn the park
into a loop; the pairing code never lands in a log because dock never gets
far enough to print one.

Park conditions, both measured in the VM (otter#21,
`renders/AGEN-10/key-evidence.txt`):

- **absent credential** — wiped state directory; file-absence is checked
  directly on the host state path (possible because D4 made it a plain path).
  The gate parks at zero restarts: `ActiveState=inactive`, `Result=success`,
  `NRestarts=0`, still that way 35 s later.
- **unusable credential** — revoked device: dock exits with
  `/home/capy/.capy/dock/credential.json: is not a dock credential`, and that
  exact string is the wrapper's first match (`the only copy: the container
  runs --rm`, so the wrapper captures dock's output). A revoked kit parks
  instead of crash-looping — `NRestarts=0`, 30 s later still `inactive`,
  no `failed` state.

**The crash half, and why the gate is not the loop protection.** A starter
draft claimed "systemd's own rate limit" catches a genuine rapid crash-loop;
that is false at `RestartSec=5`. The default `StartLimitBurst=5` starts per
`StartLimitIntervalSec=10` can never trip when restarts are 5 s apart — a VM
run watched the counter reach 9 and keep going — so the unit sets
`StartLimitIntervalSec=300`/`StartLimitBurst=12` explicitly, and the loop ends
at the twelfth start with `Result=start-limit-hit` and `ActiveState=failed`.
The two layers have distinct jobs: the *gate* handles the common cases
(unpaired, revoked) at zero restarts with an actionable instruction, and the
*start limit* is the backstop that parks a genuinely pathological kit after
about a minute of continuous failure. Any non-pairing, non-zero container
exit still reaches systemd and restarts after 5 s (`Restart=always`).

### D8 — Discovery surface for the client (#9): identity, not addresses

The kit exposes **no listening service** on the tailnet. Capy sessions ride
Capy's cloud to the device; the tailnet carries only SSH admin and discovery
(#1's constraint). What the server advertises is therefore pure Tailscale
metadata, all set by the installer (#6):

- **MagicDNS name**: the host's own hostname (`Otter`) — the same string the
  container's `--hostname` uses, so the Capy device list and the tailnet show
  one name.
- **Tag `tag:raft-server`**: the tag family the raft discovery story uses — a
  future `tag:raft-client` marks the other side. A client finds servers by
  querying the tailnet for `tag:raft-server` — no address is ever configured,
  and a second server in v0.5 needs no client change. But the tag is **minted
  into the auth key, not chosen by the role**: the installer passes
  `--advertise-tags=tag:raft-server`, and Tailscale ignores it if the key
  was not created with that tag — worse, a key *minted with* a tag applies
  that tag whatever the installer asked. A client-role install joining with
  a `tag:raft-server` key came out `tags: tag:raft-server` and had its
  requested `tag:raft-client` refused (`requested tags [tag:raft-client] are
  invalid or not permitted`), so the tailnet believed it was a server
  (measured: `renders/AGEN-11/tagged-server-install-serial.log`,
  `tagged-client-retry-serial.log`). Operational consequence, plainly: **a
  key must be minted with the tag matching the node's role, or the ACLs will
  treat the node as the other role**. And one key enrolls one node even when
  its "reusable" flag is set — three reusable keys, three enrolments, every
  reuse attempt measured failing with the control plane's `invalid key: API
  key … not valid` (the installer reports it as "invalid, expired or already
  used") — so the doc promises no key reuse, and the installer should warn
  when the joined node's actual tags do not match the role it installed
  (that warning lands with #6's installer).
- **SSH**: one rule decides, and it lives in the tailnet. `tailscale up
  --ssh` — which #9 brought into v0.1 and the installer now passes — makes
  tailscaled answer port 22 for tailnet connections, and the rule's
  `users:` entry, not sshd's accounts, decides which account a session
  becomes; the v0.1 path measured across both VMs is
  `tailscale ssh root@<node>` (`renders/AGEN-15`,
  `docs/design/client-role.md` C2). Local sshd stays admin-only (key auth,
  set by #6; `otter-agent` is `nologin`) as the fallback for a server joined
  *without* `--ssh`. Either way, reaching a tagged server at all is tailnet
  policy, not installed state: **a tagged device has no user identity**, so
  a member's device needs an explicit `ssh` rule (or `tcp:22` grant)
  naming the account — our two-VM tailnet grants the raft as `root`
  (`renders/AGEN-11`, and the AGEN-15 measurement above rides on it). A
  fresh tailnet without such a rule strands the server, and nothing
  installed on the server can fix that from inside.

The server-side health command line for the client story:
`tailscale ssh root@<magic-dns-name> 'otter-holt doctor'` (the v0.1 path
above; the session is already root, so no `sudo`) plus Capy's own device
online/offline state.

### D9 — Resource limits: config knobs exist, default off

The spike noted Capy reports host hardware for a containerised kit and fences
nothing: a kit can eat the whole server. The unit's podman run passes
`--cpus=$OTTER_HOLT_CPUS` and `--memory=$OTTER_HOLT_MEMORY` **only when the
variables are non-empty**. Default in v0.1: off — a home server exists to be
used, the spike ran unfenced, and a wrong default is worse than a documented
switch. This was one of the open questions; it is now decided — default off,
set at install if the server is shared (see "Decisions taken during
implementation" below).

### D10 — One kit, but the names don't paint us in

v0.1 ships exactly one kit at a fixed path (`kit-1`) and a single
`holt.service`. The state root is already kit-namespaced
(`/var/lib/otter/kits/<kit>/`) and the config names the kit, so v0.4's
multi-agent work is a template unit `holt@<kit>.service` plus per-kit configs —
no directory scheme change, no migration. Making it a template on day one is
deferred because it complicates the unit and the pairing UX for a single-agent
milestone.

## Interfaces handed to the other issues

### To #6 — the installer's server-role step

In order, after the admin account exists:

1. `useradd -u 1000 -U -m -d /var/lib/otter-agent -s /usr/bin/nologin otter-agent`
   (fail loudly if 1000 is taken; check subuid ranges for collisions),
   then `usermod -v 100000-165535 -w 100000-165535 otter-agent`,
   then `loginctl enable-linger otter-agent`.
2. Create `/var/lib/otter/kits/` (root 0755), then
   `/var/lib/otter/kits/kit-1/{home,src,credentials}` owned `1000:1000`
   (`home` and `credentials` 0700).
3. Install `otter-holt` into the target system from `[otter]`.
4. Build the image: `otter-holt rebuild` (as the agent user, network required —
   this belongs after the network/Tailscale step).
5. `systemctl enable holt.service` in the target.
6. Offer the guided pairing (D6); on skip, print the one-liner.
7. Record `role=server`, Tailscale name and `tag:raft-server` in
   `/etc/otter/host.conf`.

Constraints handed back to #6: don't reorder the admin-account creation after
the agent's (uid 1000, D1), and Tailscale must be up before step 4 — **joined
with an auth key minted with the tag matching the role being installed**
(`tag:raft-server` for this role), because the tag comes from the key, not
from the installer's `--advertise-tags` (D8). After the join, verify the
node's actual `tailscale status` tags against the role and warn on mismatch
— a node tagged as the other role is invisible to the wrong half of the
raft's ACLs. **Constraint on the retry path:** a join whose `--advertise-tags`
was refused leaves the flag in the node's stored state, and a later
`tailscale up` refuses to change anything unless every non-default flag is
restated — the retry must start from `tailscale up --reset` (otter#28),
or it reports a settings conflict instead of joining. Do not promise key
reuse even for keys with the reusable flag set: every enrolment measured
spent its key.

### To #8 — the credential seam

- Contract: one host directory per kit, `OTTER_HOLT_CREDENTIALS`
  (`/var/lib/otter/kits/kit-1/credentials/`, 0700, owner 1000:1000). #8 owns
  *what* lands there and how; holt owns mounting it.
- The unit mounts that directory **read-only** at `/run/secrets/otter/` in the
  container. The image wires git/gh to read from there (e.g. `GH_CONFIG_DIR`
  pointing at the mounted gh hosts file / git credential helper reading the
  token file) — the exact in-container wiring is #8's to design.
- Rotation = rewrite the file, `systemctl restart holt`. Nothing else.
- Optional by contract: no file, or an empty one, and the kit **still starts**,
  warns, and `otter-holt doctor` (which execs `capy dock doctor` in the
  container) reports it — that is #8's acceptance path.
- Never a unit `Environment=` line: the spike proved the container env can be
  kept clean, and `podman inspect` shows environment to the same user.
- Model keys never touch the server; they stay in Capy's web app (#8's
  constraint, restated as the boundary of this seam).

### To #9 — the client's finding surface

Everything the client needs is in D8: MagicDNS name, `tag:raft-server`, and
the tailnet `ssh` rule that lets a member device reach a tagged server at
all — the v0.1 path is `tailscale ssh root@<name>`, with sshd the
admin-only fallback for a server joined without `--ssh`. That rule is
policy on the tailnet, not anything the server installs. Discovery rests
entirely on the server's join key having carried `tag:raft-server` (D8: the
tag comes from the key), so the client's tag queries — and any ACLs built on
them — only hold if the server was enrolled with the right key. Nothing about
the kit is addressable over the tailnet, and Capy sessions do not traverse it.

### To #10 — the research tools

They are image contents: they go in the same Containerfile holt ships. No
packaging, service or state change in this design when #10 lands — only a
bigger image label.

## Lifecycle and failure behaviour

```mermaid
flowchart TD
    B[boot: multi-user.target] --> G[otter-holt run gate]
    G -->|"credential absent (wiped) or revoked\n(dock: is not a dock credential)"| P["write /run/otter/holt/status=pairing-needed\nexit 0, RestartPreventExitStatus=0\nunit inactive (parked), NRestarts=0\ndoctor: run 'sudo otter-pair'"]
    G -->|paired| R[podman run ... capy dock as uid 1000]
    R -->|exit 0 admin stop| S[unit inactive, no marker]
    R -->|crash, exit != 0| X[systemd restarts, RestartSec=5]
    X -->|12 starts in 300 s| F["Result=start-limit-hit, ActiveState=failed — visible, not spinning"]
```

| Event | Behaviour | Evidence |
| --- | --- | --- |
| Boot | unit starts from `multi-user.target`; linger provides `/run/user/1000` without a login | user-unit variant through a real reboot (spike); system unit + literal `XDG_RUNTIME_DIR` + `Delegate=yes` in the QEMU VM (otter#21) |
| Dock process killed | container exits non-zero, systemd restarts in 5 s, same state dir, no re-pair | proven (`NRestarts=1`, spike); crash-loop half in the VM: 12th start ends `Result=start-limit-hit` (otter#21) |
| Container recreated | state dir mounted at `/home/capy/.capy` re-pairs instantly, same device id | proven |
| Image rebuilt | pairing and worktrees unaffected | proven (`--no-cache`, spike); `otter-holt rebuild` exit 0, Dock 0.11.0 recorded (VM, otter#21) |
| Package upgrade | new Containerfile; admin runs `otter-holt rebuild` + restart; manual by design in v0.1 | rebuild measured in the VM; upgrade-flow UX still manual by design |
| Volume wiped / device revoked | park conditions both measured: absent file, and dock's `credential.json: is not a dock credential` for a revoked device — `inactive`, `NRestarts=0`, no loop; re-pair creates a *new* device id; doctor prints "revoke the old device" | VM measured (otter#21), on top of Capy's documented revocation flow |
| Second kit (v0.4) | template unit `holt@<kit>`, new state dir per kit; paths and config already namespaced | not built, deliberately |

**Health/signalling, smallest honest set.** Primary signal: the device's
online/offline state in Capy (that is what a session cares about). Local:
`systemctl is-active holt` and the `/run/otter/holt/status` marker;
`otter-holt doctor` for the full workup (unit state, image present, pairing
file, `#8` credential present, then in-container `capy dock doctor` — 11 checks
in the spike). Logs: `journalctl -u holt`, which stays quiet in steady state
and never contains a pairing code. No push alerting in v0.1 — parked and
failed states are visible on next login and doctor explains both.

## Decisions taken during implementation

These four started as open questions for Charlie. #7's implementation shipped
on all four provisional answers, and every VM run since (AGEN-10, AGEN-11,
AGEN-15) exercised a system built on them — so they are decisions now,
recorded with what shipped, why, and what changing each would cost.

1. **Admin account uid — the agent keeps uid/gid 1000; the admin is ≥ 1001.**
   Reason: `--userns=keep-id` onto the image's uid-1000 account is the
   spike-proven mapping, and the unproven `keep-id:uid=` fallback was never
   needed. Cost of changing now: not a renumber-in-place; it takes a
   reinstall with swapped uids, or re-proving the `keep-id:uid=` variant and
   rebuilding the unit around a different agent uid.
2. **Agent username — `otter-agent`** (dedicated, `nologin`, subuids
   100000–165535), created by the installer, exercised by every run since
   AGEN-10. Reason: generic across ADEs — `otter-tern` installs on the same
   account — and self-describing in `ps` and Capy's device screens. Cost of
   changing now: a rename across the user, state paths, unit, CLI and docs —
   one rename PR plus a reinstall on every server.
3. **Resource fencing — off by default, knobs proven.** `OTTER_HOLT_CPUS` /
   `OTTER_HOLT_MEMORY` ship empty; the caps were exercised (1 CPU / 512 MiB
   on a probe container) in the AGEN-10 run. Reason: a home server exists to
   be used whole, and a wrong default fences builds mysteriously. Cost of
   changing now: a one-line edit to `pkg/otter-holt/holt.conf` defaults
   (plus a `pkgrel` bump, so the repo supersedes the old artifact).
4. **Image drift — float, with two pins.** The Dock install rides the
   `stable` channel at build time and bookworm packages float; the base
   digest is pinned and the resolved Dock version is recorded in the image.
   Reason: Dock self-updates anyway, and no run has been hurt by drift. The
   exception, added with the research tools (#10): **pandoc is version-pinned
   from upstream** (`PANDOC_VERSION` in the Containerfile, digest-checked),
   because bookworm's 2.17 predates what the tools need. Cost of changing
   now: pin a version per stream and make upgrades deliberate rebuilds —
   or, for pandoc, bump one `ARG` and its digests.

## Risks and security posture, stated honestly

- **The same-uid limit, verbatim from the spike.** Rootless Podman is not a
  sandbox against its owner. The kit's pairing credential and the `#8` GitHub
  token are readable by host uid 1000 (the agent user, which only holt uses)
  and by root. What the container buys: the token is not in the host
  environment, not in the host's `~/.capy`, not in logs, and not readable by
  other OS users. A secret that must be hidden from the owner needs a separate
  machine, and the agent user is dedicated and non-login, so there is no
  *other* actor at that uid.
- **Disk encryption is opt-in, UEFI-only, and real (CHA-140).** `--encrypt`
  (or the fourth question) puts the root filesystem - `/var/lib/otter/kits`
  included - inside a LUKS2 container whose passphrase is typed at each boot.
  The threat it removes: a powered-off machine's disk read by someone else,
  which is exactly the stolen-home-server case. What it does not remove: a
  machine that is *running* is unlocked, so boot or root access on a live
  server still yields the pairing credential and the GitHub token. A BIOS
  console is refused rather than given an unproven GRUB-unlocks-LUKS2 path.
- **Unfenced kit.** Capy shows host hardware, not container limits; CPU/RAM/
  disk are unfenced by default (D9) and network egress is unrestricted in
  v0.1. Threads run with the agent user's permissions inside the container —
  exactly what a dedicated non-login uid 1000 with nothing else reachable is
  for.
- **Root on the host reads everything.** Including kit pairing state and the
  `#8` token. Treated as trusted here (single-admin server); stated so nobody
  rediscovers it as a surprise.
- **Capy cloud dependency** (#1's risk): sessions, device online-ness, and
  pairing approval all depend on capy.ai. Local restart/recovery behaviour
  never does.
- **Image build needs network at install** and pulls a base from `docker.io`
  and packages from Debian mirrors. Offline installs and hermetic builds are
  explicitly out of scope for v0.1.
- **Pairing is a human step.** The design removes every avoidable repetition
  of it (volume-instead-of-image, rebuild-neutral pairing) but the first pair
  and every re-pair after a wipe/revocation needs a person with a browser.
  That is Capy's security design working as intended, not a defect to engineer
  around.

### What the spike and the VM proved vs what is still open

Proven by the spike (PR #12, extended by the reboot verification): glibc
container, non-root uid 1000, `--userns=keep-id`, binary under `/opt/capy`
beyond the volume, volume state surviving rebuild + recreate + reboot, systemd
restart on kill, linger boot, env/log hygiene, container-as-own-device,
`dock doctor` in-container.

Proven by the implementation's QEMU VM run (otter#21, evidence in
`renders/AGEN-10/` of the captain drive): the **system unit** (D3) with its
three necessary details (literal `XDG_RUNTIME_DIR=/run/user/1000`,
`Delegate=yes`, `-` prefixed `ExecStop`); the **bind-directory kit state**
(D4) end to end — gate reads the pairing file from it, containers write to
it; the **revoked-credential park** (D7) via dock's
`is not a dock credential` string; the **explicit start limit** (D7) —
defaults provably never trip at `RestartSec=5`; the **D3 + D9 container
checks** on the unit's own kit (uid 1000, keep-id, `--cpus`/`--memory`
knobs), `otter-holt rebuild` (exit 0, Dock version recorded), `pair`
refusing a non-TTY with an actionable message (exit 2), and the in-container
`capy dock doctor` from the host `doctor`.

Still open — the first verification steps that remain for #11 or whoever
extends the role:

1. **Interactive pairing via `runuser` from a non-login agent account** in
   the installer's TTY, with a person approving the code in Capy's web app —
   the VM proved the refusal path (no TTY → clear message, exit 2) and the
   `runuser`-to-agent mechanics, but no human has approved a real pairing on
   an otter install yet.
2. `--userns=keep-id:uid=` availability/behaviour, only if the uid-1000
   decision above is ever reversed.
3. **Reboot of the system-unit shape** — the VM runs were live boots of a
   verification ISO, not a reboot cycle of the system unit; the spike's
   reboot proof covered the user-unit shape. Low risk, worth one boot loop
   in #11.

## Deferred to v0.2+ (with reasons)

- **Registry-published image** — publishing infra does not exist; build-at-
  install removes the need.
- **Disk encryption on BIOS installs** — a separate unencrypted `/boot`
  partition would let GRUB read its menu without unlocking the root; not built
  or proven yet, so a BIOS console refuses `--encrypt`.
- **Tailscale-managed SSH** — promising, untested here, no v0.1 value over
  plain sshd.
- **Multi-kit `holt@<kit>.service` templates** — v0.4 milestone; namespaced
  paths already (D10).
- **Automatic image rebuild** (pacman hook or preflight freshness check) —
  manual is safer while the image is young.
- **Resource fencing on by default, network egress rules, `/dev/kvm` passthrough
  for kits that run VMs** — none needed by the v0.1 acceptance list.
- **Backup/restore of kit state dirs** — the story is "re-pair and reclone";
  worth revisiting when threads hold irreplaceable local state.
