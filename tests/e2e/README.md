# tests/e2e — the two-VM harness

This is the acceptance harness the distro is proved with: it boots the live ISO
in QEMU/KVM, installs a role from it, reboots the installed disk, and then
drives the machines at their serial consoles. It exists so a claim about the
distro is a command someone else can re-run, with the evidence on disk.

```sh
make e2e-list                      # scenarios, what each proves, what it needs
make e2e                           # the default scenario: smoke
make e2e SCENARIO=join
make e2e SCENARIO=revoke ISO=out/otter-2026.12.07-x86_64.iso
```

Exit codes: `0` passed, `1` failed, `2` this machine or the inputs cannot run it
(the message names KVM, RAM, disk, ISO or a missing variable), `77` an
interactive scenario was skipped because nobody is there to approve it.

`make e2e-list` prints each scenario, what it proves, and the variables it needs.

## What it needs

- **KVM.** `/dev/kvm` must exist and be read-write. The harness refuses to fall
  back to TCG emulation: an install takes hours that way and proves nothing
  useful.
- `qemu-system-x86_64`, `qemu-img`, and the OVMF firmware (`edk2-ovmf`), because
  the installer writes a UEFI + systemd-boot disk.
- **RAM:** `VM_MEMORY` per VM, `3G` by default (a server install includes the
  kit image build and fits in 3 GB). A scenario's VMs all run at once.
- **Disk:** about 10 GB per VM under `E2E_STATE` (sparse qcow2 grows as it is
  installed), plus the ISO.
- **An ISO.** `make e2e` uses the newest `out/otter-*.iso`; pass `ISO=` (or
  `E2E_ISO=`) to choose another. Build one with `scripts/build-iso.sh`.
- **The scenario's variables** (below). A missing one stops the run before any
  VM starts.

The preflight prints the concrete number it found for each requirement and exits
`2`, so a refusal is fixable without reading the code.

### Variables

| variable | used by | what it is |
| --- | --- | --- |
| `OTTER_TS_SERVER_AUTH_KEY` | every scenario | one Tailscale auth key carrying `tag:raft-server`, typed into the installer |
| `OTTER_TS_OAUTH_CLIENT_ID`, `OTTER_TS_OAUTH_CLIENT_SECRET` | `join`, `revoke` | the scoped OAuth client `otter-raft` mints client keys with (`docs/raft.md`) |
| `OTTER_GITHUB_TOKEN` | `github` | a **fine-grained** GitHub token with `contents: read` on at least one private repository. Typed at the wizard's hidden prompt, registered as a run secret, and scrubbed from every file in the run directory |
| `VM_MEMORY` | all | memory per VM, default `3G` |
| `VM_CPUS` | all | vCPUs per VM, default `4` |
| `E2E_PASSWORD` (or `OTTER_PW`) | all | the admin password the harness types into the installer, default `ottertest123` |
| `E2E_STATE` | all | disks, console sockets and pidfiles, default `~/.capy/work/e2e` |
| `E2E_RUNS` | all | evidence root, default `$E2E_STATE/runs` |
| `PAIR_TIMEOUT` | `pair` | seconds to wait for the pairing approval, default 900 |

A server cannot mint its own first key, so a destroy-and-reinstall needs a fresh
`tag:raft-server` key. A key enrols one node: do not reuse it for a second
server install.

## What each scenario proves

| scenario | VMs | proves |
| --- | --- | --- |
| `smoke` | server | the installer answers every question at the serial console, installs the packages and the kit image, and reboots into the disk; the server comes back with `tag:raft-server`; `otter-status` finds every check ok except the kit it has not been paired with. With a paired disk (after `pair`) the same command exits 0 |
| `join` | server, client | a client installs with an invalid key and continues *without* a tailnet; the server mints one single-use key and the client joins with it; the node carries `tag:raft-client`; the server saw `SSH_CLIENT` from the **guest's own** tailnet address; `otter-raft clients` lists it and the client's `otter-status` exits 0 |
| `revoke` | server, two clients | a second client joins, so the server has two; `otter-raft revoke` removes one from the tailnet and the list; the revoked guest no longer reaches the server as its own address (a probe that still answers as the host is a fail, see below); the other client still answers with its own address |
| `pair` | server | `sudo otter-holt pair` prints a code and a link, waits for one human approval, takes the confirmation, writes the credential and leaves holt running; `otter-status` exits 0. **Interactive:** run unattended it prints `SKIPPED` and exits `77` |
| `github` | server | the first boot's GitHub step (`--redo --step github`) reads a fine-grained token with the echo off and stores it through `otter-secret`; `otter-holt token --prove` passes (`gh auth status` and `git ls-remote` of a private repository inside the kit as the agent user); `otter-secret list` shows the entry and no prefix of the value; a second visit and a second boot do not ask again. **Interactive:** needs one approval. Runs without a tailnet key (the installer leaves the join to the first boot), because it proves the kit's credential seam, not tailnet identity |

Two facts about a shared tailnet shape what `join` and `revoke` assert. First,
`otter-client join` proves the path to the first *online* member carrying
`tag:raft-server`, and with more than one such member the product has no
preference, so the scenario's own server is proved separately, by name, in the
source-identity step. Second, the client's `server` check *warns* (exit 1) when
more than one machine carries the tag; the scenarios tolerate exactly that warn
and fail on any other, and the evidence records which warn was tolerated.
Revoking stale test servers from the tailnet is what turns that exit into 0.

### Why the source-identity assertion exists

QEMU's slirp network sends guest traffic out through the host, so once a guest
loses its tailnet the host's own `tailscaled` can still answer a connection to a
`100.x` address. A test that only checks an exit status would call that a pass
in both directions. The harness therefore asserts, from the server's side, that
the session arrived from **the guest's own tailnet IP** (the `SSH_CLIENT` sshd
sets, compared with `tailscale ip -4` inside the guest), in the positive case
too. After a revoke it accepts only "unreachable" or "arrived as somebody else";
it records the host's own tailnet address when there is one, because that is what
a slirp-NATed answer looks like.

The `join` and `revoke` scenarios both run this assertion, and `revoke` re-runs
it for the client that was *not* revoked.

## Where the evidence lands

Each run gets `$E2E_RUNS/<scenario>-<UTC>` (printed at start and end):

| file | what it is |
| --- | --- |
| `summary.txt` | pass/fail, duration, each step with its time, the files below |
| `run.json` | the same, machine-readable: ISO and its sha256, QEMU version, VM specs, steps |
| `commands.log` | every host action and every guest command with its output and exit code |
| `install-<vm>.console.log` | the serial console of each install, from the live ISO |
| `<vm>.console.log` | the serial console of each installed machine (raw, with driver notes) |
| `failure.txt` | the step and traceback, when the run failed |
| `screenshots/` | a scenario with a display would put images here; the shipped ones are serial-only |

Keys and OAuth secrets never reach the evidence: the harness types them into a
shell variable with `read -rs`, records only that input happened, and scrubs
`tskey-…`, `API key <id>` and the OAuth values out of every file when the run
ends. The one copy that is real for a moment is the minted key on the server's
console; the scrub removes it before the run directory is finished.

Failed steps print their phase, and the console log has the last screenful, so a
truncated run says whether it died at the bootloader, in pacstrap or in the kit
image build.

## Installed disks are cached per ISO

Disks live under `E2E_STATE/disks/<iso-sha256-prefix>/` with an `.installed`
marker recording the ISO, role and hostname. A second run of the same scenario
reuses them (a boot takes seconds instead of an install taking minutes), and a
new ISO or `--fresh` reinstalls. A client already joined with the right tag is
not joined again and no key is minted for it, so a cached run does not spend
keys; the evidence says so in place of the join step. VMs are stopped at the end of every run —
`--keep-vms` (via `E2E_ARGS=--keep-vms`) leaves them running for inspection, and
even then the next run stops them by pidfile before reusing a disk.

## Safe by construction

- **Stopped by pidfile only.** Each VM writes `<id>.qemu.pid`; the harness stops
  that pid after checking `/proc/<pid>/cmdline` still names this VM's disk.
  There is no `pkill`, `killall` or name-pattern anywhere: several threads share
  this machine and one thread's cleanup must not truncate another's run.
- **The operator's `~/.ssh` is never touched.** Test SSH runs inside the guests
  against `/tmp/otter-e2e/known_hosts` with `GlobalKnownHostsFile=/dev/null`.
  `otter-client join`'s own probe uses a temporary file too.
- **No host changes.** Every command runs in a guest. The host only runs qemu,
  `qemu-img` and `sha256sum`.
- **Memory is bounded.** Every VM takes `VM_MEMORY` (3 GB default), so a
  scenario's appetite is on its face before it starts.

## Adding a scenario

Scenarios are TOML data, not copies of another scenario:

```toml
name = "update"
summary = "one line, shown by make e2e-list"
proves = ["a claim this scenario demonstrates"]
requires = ["OTTER_TS_SERVER_AUTH_KEY"]
extends = "smoke"          # optional: reuse its vms and steps, then add

[[vms]]
id = "server"
role = "server"
hostname = "otter-server"

[[steps]]
do = "run"
vm = "server"
cmd = "sudo -n otter-update check"
expect_exit = 0
```

`do =` names a step implementation in `lib/steps.py`; the runner is the only
place a step is written. `extends` composes a larger scenario from a smaller one
(`revoke` is `join` plus a second client), so a case cannot drift into a copy of
the flow that already ran. `make e2e-list` validates every file it lists.

## The driver has tests

The serial-console driver is the one part of the harness that no ISO build can
exercise, and a lost secret in it used to look like a successful step until the
installer never started (issue #67). `tests/e2e/test_console.py` runs a real
bash on a pty behind a UNIX socket, the same shape a guest's console has, and
asserts the protocol rather than a timer:

```sh
python3 tests/e2e/test_console.py -v
```

The tests fail if a secret is written before the guest printed its read prompt,
if a secret arrives empty or truncated without an error, or if the value lands
in the console transcript. CI builds the ISO and has no KVM, so this is the
command to run before touching `lib/console.py`.

## CI does not run this

GitHub's runners have no `/dev/kvm`, so the workflow in
`.github/workflows/iso-build.yml` builds the ISO and nothing else. **A green PR
check means the ISO built, not that the e2e passed.** The e2e runs on a machine
with KVM, and its result is the run directory plus the summary pasted into the
report or the issue.
