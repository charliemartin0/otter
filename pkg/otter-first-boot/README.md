# otter-first-boot

What an installed Otter server does the first time it boots, at the console:

1. **pairing** — `otter-pair`: a QR code, the pairing link and the code in text,
   a fresh code if the first one expires, and one line at the end that says what
   the machine is (`paired as otter-1 (device_…) · kit running · reachable at
   otter-1.ts.net`).
2. **github** — the kit's GitHub token, read with the echo off and stored
   through `otter-secret set github-token`, then proved inside the kit with
   `otter-holt token --prove` (`gh auth status` and a `git ls-remote` of a
   private repository). A token that cannot clone a private repository is
   removed again. A device thread's workspace is a clone, so without it a
   paired server cannot run one (#80).
3. **apps** — `otter-apps defaults` (the list, from the catalog), then
   `otter-apps install --defaults --yes`, the picker's
   non-interactive path. `otter-apps` is a separate package; the step skips
   cleanly when it is not installed.
4. **monkey** — the Monkey daemon (`otter-monkey`): asked last with default
   **No**, stamped, and self-skipping when the package is absent. A yes runs
   `otter-monkey-setup` (links omp into `/home/otter/.bun/bin/omp`, enables
   linger for `otter`, enables and starts `monkeyd.service`, a system unit
   with `User=otter`). See `docs/monkey.md`.

None of the steps is required to finish booting. A person who skips pairing, or
whose approval never lands, gets a healthy machine: `holt.service` parks at
`pairing-needed`, `/etc/motd` and `systemctl status holt` both name the command,
and every step can be run again at any time.

```
sudo otter-pair                     pair, or re-pair after a revoke
sudo otter-pair --status            is this machine paired, and how does it look
sudo otter-secret set github-token  store the kit's token (hidden prompt, verified)
sudo otter-first-boot --redo        offer all four steps again
sudo otter-first-boot --step github just the GitHub token
sudo otter-first-boot --step apps   just the picker
sudo otter-first-boot --step monkey just the Monkey daemon
sudo otter-monkey-setup             the Monkey step by hand (idempotent)
```

## Why pairing moved here

It used to be offered at the end of the installer, inside the live ISO. The
v0.1 acceptance run proved that is the worst possible place: a failure costs the
install, and `capy dock` holds the tty in raw mode, so the installer could not
take its own console back. On the installed machine the network is up, the
machine already boots, and a failed approval costs nothing.

## otter-pair

`capy dock`'s first run is the interaction: it asks Capy for a device code,
prints a panel with a QR and the code, waits for a person to approve it in the
Capy app, and then asks its own inline Yes/No question before saving the
credential. Two things about that are wrong for a first boot:

- **Its panel is overwritten by its own spinner.** The QR and the code scroll
  away within a second, so a person has to hunt for the link.
- **Its Yes/No select defaults to No.** A bare Enter refuses the pairing, and
  the credential is not saved even though the code was approved in Capy.

`otter-pair` owns that interaction. It starts the container through
`otter-holt pair-run` (which owns the podman flags: uid mapping, kit state
paths, image name), reads dock's pty transcript, and:

- prints the QR (with `qrencode`) plus the URL and the code **once**, and keeps
  them on screen: dock's own output never reaches the terminal;
- asks `Accept it here and save the pairing? [Y/n]` with Yes as the default, and
  writes the one keystroke dock's prompt understands (`y`/`n`; the prompt emits
  a confirmation on either, and an arrow-and-Enter fallback covers a Dock that
  only moves a cursor);
- on an expired code asks Capy for a **new** one (3 attempts by default,
  `--attempts N`), instead of dying with a message about re-running dock;
- on success stops the pairing container, starts `holt.service`, and prints the
  device id, the kit state and the tailnet name.

`--yes` answers the local question itself, for automation. It does not skip the
approval in Capy: no program on this machine can approve its own code.

The pairing run needs a terminal (`ssh -t` is enough) and root: the state
directory belongs to `otter-agent`, and `otter-holt pair-run` drops to it.

## otter-first-boot

The wizard. It runs the three steps in order and stamps each one it finishes:

| path | meaning |
| --- | --- |
| `/var/lib/otter/first-boot/steps/pairing` | this kit was paired |
| `/var/lib/otter/first-boot/steps/pairing.skipped` | a person said no |
| `/var/lib/otter/first-boot/steps/github` | the kit has a token (or could not be proved yet, with no kit running) |
| `/var/lib/otter/first-boot/steps/github.skipped` | a person said no, or `--yes` had no token to give |
| `/var/lib/otter/first-boot/steps/apps` | the picker was offered |
| `/var/lib/otter/first-boot/steps/apps.skipped` | a person said no |
| `/var/lib/otter/first-boot/steps/monkey` | the Monkey step was offered (enabled, or otter-monkey is absent) |
| `/var/lib/otter/first-boot/steps/monkey.skipped` | a person said no to the Monkey daemon |
| `/var/lib/otter/first-boot/done` | nothing left to offer; the console units stop starting |

The GitHub step is skipped rather than answered by `--yes`: a token has no
default, and inventing one would be a credential nobody chose. Interactive, it
prompts with the echo off; Enter and `skip` both leave nothing stored and print
`sudo otter-secret set github-token`, and a stored token is never asked for
again (the step reads `otter-holt token --state` first). `--redo` re-opens it,
where Enter keeps the stored token.

A second boot therefore neither re-pairs nor re-offers the picker. A *failed*
pairing is deliberately not stamped and does not write `done`: the machine boots
normally and the wizard offers pairing again next boot, which is the right
behaviour for a server whose network was not up on its first boot. A failed
*picker* run is stamped: `otter-apps` is idempotent, reports its own per-item
failures, and re-running a failing AUR build on every boot would be worse.

`/etc/motd` on the server keeps naming `sudo otter-pair` whatever happened, so a
machine that reached `done` without pairing still has its one command.

## The console

Two units, both `WantedBy=getty.target` and ordered before their getty, so the
login prompt waits for the wizard and then appears below its last screen:

- `otter-first-boot-serial.service` — `/dev/ttyS0`, only when the kernel command
  line has `console=ttyS0`. A machine with a serial device and no cable would
  otherwise hold the wizard on a console nobody is watching.
- `otter-first-boot.service` — `/dev/tty1`. On a machine whose kernel line
  names a serial console, this one runs nothing and prints where the wizard is:

  ```
  Otter's first-boot wizard runs on the serial console (/dev/ttyS0).

  If you cannot see that console, log in here and run either:

      sudo otter-pair              just the pairing step
      sudo otter-first-boot --redo the whole wizard
  ```

  It is deliberately *not* ordered after the serial unit: systemd waits for a
  oneshot to finish, so `After=` would hold this console's login prompt for the
  whole of a wizard running elsewhere. A lock still stops two wizards from
  running at once.

`ConditionPathExists=!/var/lib/otter/first-boot/done` stops both once the wizard
has finished, so the console is a plain login prompt from the second boot on.

`TimeoutStartSec=infinity`: a person may walk to a phone and back, and systemd's
default 90 s would kill the wizard in the middle of that.

## Traps this package paid for (2026-12-07)

- **Dock refuses to pair without a tty** (`process.stdout.isTTY`), so the
  container is started with `-i -t` and a pipe on stdin. Podman then gives the
  container a pty that starts **0x0**, and dock lays its panel out for a
  terminal that has no width: the URL is wrapped and unreadable. `pair-run`
  therefore runs `stty cols 100 rows 40` inside the container before `capy dock`.
  Measured: without it, `#code=` never appears intact in the transcript at all.
- **Dock's confirmation is a boolean prompt, not a menu.** Its source emits a
  confirm on the keys `y` and `n` (`(t.toLowerCase()==="y"||t.toLowerCase()==="n")`),
  so `y` answers Yes from anywhere in the prompt. The arrow keys of a select do
  nothing: answering `Left`+`Enter` (what the v0.1 acceptance harness tried)
  answers the highlighted **No** and dock prints "Pairing declined".
- **The credential appears only after the local question is answered.** The
  device is approved in Capy first, then dock asks, then it writes
  `credential.json`. Anything that watches for the file and kills the container
  is bypassing the "only if you approved this code yourself" check.
- **`capy dock --dir` is not a command line**: the image's entrypoint is
  `capy`, so the container's arguments start at `dock`. `pair-run` overrides the
  entrypoint with `/bin/sh` to set the terminal size first, then execs
  `capy dock`, which is why the credential sync the image's entrypoint does is
  skipped for the pairing container only.

## Testing

`tests/run.sh` runs the whole program against stub `otter-holt`, `otter-secret`,
`systemctl`, `tailscale`, `otter-apps` and `otter-pair` commands and canned dock
transcripts: the parse, the QR and the text block, a fresh code after an expiry,
the confirmation keystroke, a refusal, an already-paired machine doing nothing,
the GitHub step (stored through `otter-secret`, proved inside the kit, removed
when the proof fails, never printed), and the wizard's stamps and order. `makepkg`'s `check()` runs it, so a transcript the
parser cannot read fails the ISO build.

What that cannot prove is a real approval: that needs a person and the Capy app,
and it is a VM run (see the unit's report).
