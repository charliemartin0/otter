# First boot

An installed Otter server boots to a wizard, on the console, before its login
prompt. It does four things and then gets out of the way:

```
Otter first boot - otter-1

  Four things left: pair this machine with Capy, give its kit the
  GitHub token agents clone with, choose its apps, and enable the Monkey
  daemon if you want it. All four can be done later; this machine boots
  and answers ssh either way.

  Pairing needs the Capy app on a phone or another computer: a person
  approves this machine there, and nothing else on this machine can.

  Pair this machine with Capy now? [Y/n]:
```

Nothing in the wizard can leave the machine unusable. Pairing is the one step a
human has to approve, and it is now the first thing the machine asks for instead
of the last thing the installer insisted on. The GitHub token is the one step a
person has to bring from outside (it is minted on github.com), and it is asked
for there too, because without it a device thread cannot create its workspace:
the clone is the workspace (#80).

The installer never offers to pair. It finishes on a screen that says what the
first boot will do and how to run it again by hand.

## Step 1: pair

`otter-pair` draws the pairing link as a QR code, prints the URL and the code in
text, and waits:

```
  Pair this machine with Capy

  Scan this code with a phone, or open the link below on any device
  that is already signed in to Capy:

    █████████████████████████████████
    ██ ▄▄▄▄▄ █▀▄ █▄ █▀▄▀▄▄▄█ ▄▄▄▄▄ ██
    ...

    https://capy.ai/settings/devices/link#code=QBLH-TWVF

    Code  QBLH-TWVF

  Approve it there: check the host name and the device name before you
  answer, and never approve a code someone sent you.

  Waiting for the approval… a code is good for 5 minutes; if this one
  expires another is asked for automatically.
```

Approve it in the Capy app (**Settings → Devices → Pair a device**, or by
opening the link), check the host name and device name, and come back to the
console:

```
  A person approved a code for this machine in Capy.
  Accept it here and save the pairing? [Y/n]:
```

Answering **Yes** saves the credential and starts the kit. That question exists
because Dock's own confirmation is an inline Yes/No whose default is *No*: a
bare Enter there refuses the pairing even though the code was approved, which
cost two approvals in the v0.1 acceptance run. This one defaults to Yes.

Then:

```
  paired as otter-1 (device_01M9…Q7FC4X) · kit running · reachable at otter-1.ts.net

  device id  device_01M9…Q7FC4X
  kit        kit running (holt.service)
  address    otter-1.ts.net
```

That line is the whole state of the machine's Capy half: who it is in Capy, that
its kit is up, and the tailnet name another machine reaches it by.

### When pairing fails, and what it means

| what you see | what happened | what to do |
| --- | --- | --- |
| `the code expired (or dock stopped) before it was approved` then `Asking Capy for a fresh code` | nobody approved the code within 5 minutes | nothing: a new code is drawn and printed automatically, three attempts by default |
| `Not paired: 3 codes expired without an approval` | three codes went unapproved | `sudo otter-pair` when someone can approve one |
| `nothing was saved: the pairing was refused here` | the code was approved in Capy but answered **No** at the console | `sudo otter-pair` and answer Yes; the approved device row stays in Capy until it is removed there |
| `api.capy.ai does not resolve` | the machine has no working network or DNS | check `ip -br address`, `ip route`, `resolvectl status`; a VM needs its NAT/slirp interface |
| `another pairing run is already open on this machine` | a second console tried to pair at the same time | wait for the first one, or stop it with Ctrl-C |
| `pairing needs an interactive terminal` | it was run from cron, a service, or an `ssh` without `-t` | run it at the console or with `ssh -t` |

Nothing is written until the pairing is accepted on this machine, so every one
of these leaves the machine exactly as it was. `holt.service` parks at
`pairing-needed` the whole time, which is a healthy state, not a failure:

```
$ systemctl status holt
● holt.service - Otter holt: keeps a Capy dock kit alive
     Active: inactive (dead)
$ cat /run/otter/holt/status
pairing-needed
```

## Step 2: GitHub access

A thread on this server starts by cloning the repository it works in, and the
kit does that clone with one GitHub token it keeps. Nothing on the machine can
mint that token, so the wizard asks for it - hidden, once:

```
  GitHub access

  Agents on this machine clone repositories from the kit, and this is
  the token they clone with. A fine-grained token with 'contents: read'
  on those repositories is enough; it is written 0600 for the kit and
  nowhere else.

  GitHub token (input is not echoed; Enter or "skip" leaves it for later):
```

Mint it on github.com (**Settings → Developer settings → Personal access
tokens → Fine-grained tokens**): scope it to the repositories the agents work
in, and give it **Contents: read** (add **Pull requests: read and write** if
agents are to open PRs, **Metadata: read** is always included). Paste it at the
prompt; it is not echoed and not written anywhere but the kit's credentials
file, `0600` for the agent user.

The step does not take the token's word for it. It stores it through
`otter-secret set github-token` - which checks it against github.com *before*
replacing anything, writes it atomically, and restarts `holt` so the running
container sees it - and then proves it where the failure happened, inside the
kit, as the agent user:

```
  gh        auth status: logged in to github.com as x-access-token
  repo      charliemartin0/otter (private): git ls-remote read 2 branch(es)

  github: verified inside the kit - agents clone with this token
```

That is `sudo otter-holt token --prove`: `gh auth status`, then `git ls-remote`
of a private repository through the kit's own credential helper. The
repository is the first private one the token can see, or `--repo OWNER/REPO`,
or `OTTER_HOLT_PROBE_REPO` from `/etc/otter/holt.conf` when a server should
always prove against the one repository its agents work in.

| what the step says | what it means |
| --- | --- |
| `verified inside the kit` | gh is logged in and the kit cloned a private repository: threads can start |
| `github.com rejected this value (401)` | the token is expired, revoked or mistyped; nothing was stored |
| `that token cannot clone a private repository` | the token is valid but not scoped to a repository the kit can read. It is **removed again** and nothing is stored: that token would fail at the first thread, which is what this step exists to prevent |
| `the kit is not running, so it could not be proved inside it` | pairing was skipped or has not landed. The token is stored and checks out against github.com; `sudo otter-holt token --prove` is the proof once the kit runs |
| `this otter-holt cannot prove the token inside the kit` | the machine has an `otter-holt` older than this step: `sudo pacman -Syu otter-holt`, then `sudo otter-holt token --prove` |

**Skip** (Enter, or typing `skip`) is a real option and a recorded one: nothing
is stored, the console says what will not work, and the motd keeps the command:

```
  github: skipped. Threads on this machine cannot clone a private
  repository until a token is stored. Store one at any time with:

      sudo otter-secret set github-token
```

Once a token is stored the step never asks again: it reads
`otter-holt token --state`, says the kit has one, and stamps itself.
`sudo otter-secret list` shows the entry - never the value - and
`--redo` re-opens the step, where Enter keeps the stored token.

## Step 3: the apps

```
  The essentials are a browser, the Capy app and Slack, installed from
  the repositories, the AUR and Capy's releases. The catalog is the list, so
  this screen and the picker cannot disagree:

  capy           Capy                       appimage: capy.ai/download/linux/x64/appimage
  chromium       Chromium                   repo: chromium
  firefox        Firefox                    repo: firefox
  helium         Helium                     aur: helium-browser-bin, appimage: github.com/imputnet/...
  protonvpn      Proton VPN                 repo: proton-vpn-gtk-app
  slack          Slack                      aur: slack-desktop
  zed            Zed                        repo: zed

  This takes a few minutes, and one failed item does not stop the rest.
  Change the set later with 'sudo otter-apps'.

  Install them now? [Y/n]:
```

The list above is `otter-apps defaults` - the catalog's own default set, printed
from the catalog rather than copied into this program - and the step then runs
`otter-apps install --defaults --yes`; see [apps.md](apps.md) for the catalog and
the sources. One
item failing does not stop the others: the wizard reports it, names the retry
command, and points at `/var/log/otter/apps.log`.

If `otter-apps` is not installed the step says so and skips; nothing else
changes.

## Step 4: the Monkey daemon

The last step offers Monkey, the development ADE Otter carries as
`otter-monkey` (see [monkey.md](monkey.md)). It is a daemon on the server, so
the default is **No**:

```
  Monkey daemon

  Monkey is a development ADE: a daemon (monkeyd) on this machine that
  runs bots in projects, with the omp engine beside it. It runs as the
  'otter' account, keeps its state in that account's home
  (~/.local/share/monkey), and reports through `systemctl status monkeyd`.
  It ships no key: after it starts, `sudo -u otter monkeyd doctor` says
  what the model endpoint still needs.

  Enable the Monkey daemon now? [y/N]:
```

Answering **Yes** runs `sudo otter-monkey-setup`: it links `omp` into
`/home/otter/.bun/bin/omp`, enables linger for `otter`, and enables and
starts the system unit `monkeyd.service` (`User=otter`). Answering No (or
`--yes`, which takes the default) stamps the step skipped and leaves the
package installed and the daemon disabled; `sudo otter-monkey-setup` runs the
same thing by hand whenever someone wants it.

When `otter-monkey` is not installed (an older server upgraded before the
package was in its repo), the step says so and stamps itself, so it is not
asked every boot. Nothing here writes a key or a config: Monkey's engine
credentials are the person's own step, and `monkeyd doctor` names what is
missing.

## Later: running a step again

Every step is stamped, so a second boot neither re-pairs nor re-offers what is
done. The stamps live in `/var/lib/otter/first-boot/`:

| file | meaning |
| --- | --- |
| `steps/pairing` | this kit was paired |
| `steps/pairing.skipped` | a person said no, at the wizard |
| `steps/github` | the kit has a GitHub token (or could not be proved yet, on an unpaired machine) |
| `steps/github.skipped` | a person said no, or `--yes` had no token to give |
| `steps/apps` | the picker was offered |
| `steps/apps.skipped` | a person said no, at the wizard |
| `steps/monkey` | the Monkey daemon step was offered (enabled, or the package is absent) |
| `steps/monkey.skipped` | a person said no to the Monkey daemon |
| `done` | nothing left to offer; the console is a plain login prompt |

```
sudo otter-first-boot                run whatever is not done yet
sudo otter-first-boot --redo         offer all four steps again
sudo otter-first-boot --step github  just the GitHub token
sudo otter-first-boot --step apps    just the picker
sudo otter-first-boot --step monkey  just the Monkey daemon
sudo otter-first-boot --yes          no questions, defaults (automation; the
                                     token step is skipped, because a token
                                     cannot have a default, and Monkey is off)
```

A *failed* pairing is not stamped, so a machine whose network was down on its
first boot is offered pairing again on its next boot. A *skipped* one is, so it
is not asked again; the motd keeps naming the command. The GitHub step follows
the same rule: a token this machine could not verify is not stamped (the step is
offered again), and a skip is, with `sudo otter-secret set github-token` left in
the motd.

## The manual commands

Nothing the wizard does needs the wizard. These are the same steps by hand:

```bash
sudo otter-pair                       # pair; prints the QR, link and code, retries
sudo otter-pair --status              # the one line: id, kit state, tailnet name
sudo otter-pair --attempts 5          # more fresh codes before giving up
sudo otter-pair --yes                 # answer the local confirmation automatically
sudo otter-secret set github-token    # hidden prompt; verified before it replaces
sudo otter-holt token --prove         # gh auth status + git ls-remote, inside the kit
sudo otter-apps                       # the interactive picker, for other bundles
sudo otter-apps install --defaults --yes
sudo otter-monkey-setup               # enable the Monkey daemon (linger, omp link, monkeyd.service)
sudo otter-first-boot --redo
```

Re-pairing after a revoke is the same command: revoking the device in Capy
leaves the old credential on disk, Dock says `credential.json: is not a dock
credential`, the unit parks, and `sudo otter-pair` writes a new one. The old
device row should be removed in Capy's device settings first.

## What the console does

- On a machine whose kernel command line carries `console=ttyS0` (the
  installer writes one), the wizard runs on **ttyS0** and tty1 prints where it
  is. A machine with a serial device and no cable would otherwise hold the
  wizard on a console nobody is watching.
- Both units are ordered *before* their getty, so the login prompt appears
  under the wizard's last screen rather than replacing it.
- Once `done` exists neither unit runs again. `systemctl status
  otter-first-boot` shows what the last run did.

## Not in this step

- **Clients.** A client-role machine's first boot belongs to the client role's
  own unit; this package is the server's.
- **What the token is scoped to.** The wizard proves one private repository;
  it cannot know every repository every later thread will use. A token scoped
  too narrowly passes only if the repository it proves is the one that matters,
  which is why `/etc/otter/holt.conf` can pin `OTTER_HOLT_PROBE_REPO`.
- **`otter-raft add-client`** mints a join key for another machine. The wizard
  does not do it: a second machine is not part of a first boot.
