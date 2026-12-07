# First boot

An installed Otter server boots to a wizard, on the console, before its login
prompt. It does two things and then gets out of the way:

```
Otter first boot - otter-1

  Two things left: pair this machine with Capy, then choose its apps.
  Both can be done later; this machine boots and answers ssh either way.

  Pairing needs the Capy app on a phone or another computer: a person
  approves this machine there, and nothing else on this machine can.

  Pair this machine with Capy now? [Y/n]:
```

Nothing in the wizard can leave the machine unusable. Pairing is the one step a
human has to approve, and it is now the first thing the machine asks for instead
of the last thing the installer insisted on.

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

## Step 2: the apps

```
  The essentials are a browser, the Capy app and Slack, installed from
  the repositories, the AUR and Capy's releases. This takes a few minutes
  and one failed item does not stop the rest. Choose other bundles later
  by running 'sudo otter-apps'.

  Install the essentials now? [Y/n]:
```

This runs the picker's non-interactive line, `otter-apps install --bundle
essentials --yes`; see [apps.md](apps.md) for the catalog and the sources. One
item failing does not stop the others: the wizard reports it, names the retry
command, and points at `/var/log/otter/apps.log`.

If `otter-apps` is not installed the step says so and skips; nothing else
changes.

## Later: running a step again

Every step is stamped, so a second boot neither re-pairs nor re-offers what is
done. The stamps live in `/var/lib/otter/first-boot/`:

| file | meaning |
| --- | --- |
| `steps/pairing` | this kit was paired |
| `steps/pairing.skipped` | a person said no, at the wizard |
| `steps/apps` | the picker was offered |
| `steps/apps.skipped` | a person said no, at the wizard |
| `done` | nothing left to offer; the console is a plain login prompt |

```
sudo otter-first-boot              run whatever is not done yet
sudo otter-first-boot --redo       offer both steps again
sudo otter-first-boot --step apps  just the picker
sudo otter-first-boot --yes        no questions, defaults (automation)
```

A *failed* pairing is not stamped, so a machine whose network was down on its
first boot is offered pairing again on its next boot. A *skipped* one is, so it
is not asked again; the motd keeps naming the command.

## The manual commands

Nothing the wizard does needs the wizard. These are the same steps by hand:

```bash
sudo otter-pair                       # pair; prints the QR, link and code, retries
sudo otter-pair --status              # the one line: id, kit state, tailnet name
sudo otter-pair --attempts 5          # more fresh codes before giving up
sudo otter-pair --yes                 # answer the local confirmation automatically
sudo otter-apps                       # the interactive picker, for other bundles
sudo otter-apps install --bundle essentials --yes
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
- **The GitHub token** (`sudo otter-secret set github-token < file`, or
  `sudo otter-holt token` for just the storage) is optional and separate:
  a kit with no token runs, and only `gh`/`git push` inside it fail, saying so.
- **`otter-raft add-client`** mints a join key for another machine. The wizard
  does not do it: a second machine is not part of a first boot.
