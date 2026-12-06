# otter-apps: the application picker

A client that can only join the tailnet and SSH is a demo. The machine on the
desk has to be a daily driver for the work the server enables — chat, a browser,
the agent app — and asking a person to remember that Slack is AUR-only is exactly
the tax this product exists to remove.

`otter-apps` is one command that installs the tools a person chose, from a
catalog that ships with the distribution. Every item names its own source, so
nobody has to know which of `pacman`, an AUR helper or flatpak applies.

It runs **at first boot, not in the installer** (plan S5): the network is up,
progress is visible, and a failed download costs nothing. The installer's job
ends at a bootable machine; this is the first thing that machine does, and
`otter-apps` again whenever someone wants more.

## What a person sees

The picker is the installer's toolkit — `==>` for a step, bundles on the left of
each line, every item inside a bundle its own toggle — because two programs of the
same distribution must not look like two products:

```
==> Bundles
  1) essentials   3 of 4 selected   Chromium, Firefox, Helium, Slack
  2) dev          0 of 2 selected   git tooling, Zed
  3) comms        0 of 3 selected   Discord, Element, Signal
  4) media        0 of 2 selected   OBS Studio, VLC
  5) games        0 of 1 selected   Steam

  i install what is selected   q quit without installing
Bundle (number, i, q) [i]:
```

A bundle opens into its items, each with a toggle, and the source each one will
use:

```
==> essentials
  1) [ ] chromium         Chromium                   repo: chromium
  2) [x] firefox          Firefox                    repo: firefox
  3) [x] helium           Helium                     aur: helium-browser-bin
  4) [x] slack            Slack                      aur: slack-desktop

  b back   a all   n none   i install the selection
```

Bundles are a starting point, never a decision: nothing is installed until the
person confirms, and an item can be taken without its neighbours. What starts
selected comes from the catalog (`default = true` on the Essentials items), so
the first screen is already the answer to "what would a daily driver need".

A bundle installs everything it names, so `install --bundle essentials --yes`
takes the optional second browser too; the picker's defaults are the smaller set
a daily driver starts with. Then one install pass, one line per item, and a
summary:

```
==> Installing 3 application(s)
  [1/4] firefox        repo: firefox
        installed (repo: firefox, 12s)
  [2/4] helium         aur: helium-browser-bin
        installed (aur: helium-browser-bin, 2m40s)
  [3/4] chromium       repo: chromium
        already installed; skipped
  [4/4] slack          aur: slack-desktop
        failed after 4m12s: the AUR package slack-desktop did not build
==> Done
  installed    2
  skipped      1
  failed       1
```

## The catalog is data

| On a machine | What it is |
| --- | --- |
| `/usr/share/otter/apps/packages.d/*.toml` | The catalog the package ships, one file per item |
| `/etc/otter/apps.d/*.toml` | Local items, or an override of a shipped item of the same name |
| `/var/lib/otter/apps/installed/`, `failed/` | What the last runs did |
| `/var/log/otter/apps.log` | Every command, and everything it said |

Adding an application is a file. `pkg/otter-apps/packages.d/` in the repository
is the shipped set; `/etc/otter/apps.d/` adds one on a running machine. A file
name that already exists wins in the later directory, so a shipped item can be
corrected locally without touching the package.

The parser reads this subset of TOML and nothing else: `key = "string"`,
`key = ["a", "b"]` on one line or one element per line, and `#` comments. A field
it does not know is an error, not a silent miss — which is what makes a typo in
a catalog fail the ISO build instead of somebody's first boot.

### Fields

| Field | | What it means |
| --- | --- | --- |
| `name` | required | The item's name on the command line, lower-case and dashes. Not necessarily the package name |
| `title` | required | What the picker shows |
| `summary` | required | One line: why someone wants it |
| `bundles` | required | Which groups offer it; a list, so one item can be in two |
| `sources` | required | Ordered: `repo`, `aur`, `flatpak`. The first that works installs the item |
| `repo_packages` | with `repo` | The pacman packages, one install pass for all of them |
| `aur_package` | with `aur` | The AUR package name (`slack-desktop`, not `slack`) |
| `flatpak_app` | with `flatpak` | The Flathub application id (`com.discordapp.Discord`) |
| `requires` | optional | Repositories that must be enabled first, e.g. `["multilib"]` for Steam |
| `arch` | optional | Architectures the item exists for; another machine is told so instead of watching a build fail |
| `default` | optional | `true` pre-selects it in the picker. Defaults to off |

### Example

```toml
# Slack ships in no distribution repository: the AUR repackages Slack's own .deb.
name = "slack"
title = "Slack"
summary = "Team chat. AUR-only on Arch; the build repackages Slack's own .deb."
bundles = ["essentials"]
sources = ["aur"]
aur_package = "slack-desktop"
default = true
```

```toml
# Signal is in extra, which updates with the rest of the system; Flathub is the
# fallback if this machine's mirror does not have it.
name = "signal"
title = "Signal"
summary = "Private messaging, from the repository, with Flathub as the fallback."
bundles = ["comms"]
sources = ["repo", "flatpak"]
repo_packages = ["signal-desktop"]
flatpak_app = "org.signal.Signal"
```

`sources` is ordered and every entry is tried in turn: a fallback is a second
element, not a second mechanism. A failing source is written to the log with its
reason, and the next one runs.

### Bundles

`essentials`, `dev`, `comms`, `media`, `games` — the order the picker shows them
in. A bundle is only a set of items that name it: a catalog that introduces
`audio` gets it appended alphabetically, with no change to the program.

## Running it without a person

Every non-interactive path works over SSH and in a headless VM. Nothing asks a
question when `--yes` is given or when there is no terminal to ask on:

```
sudo otter-apps install --bundle essentials --yes
sudo otter-apps install slack helium
sudo otter-apps list
otter-apps status
```

**The first-boot wizard's one line** is:

```
sudo otter-apps install --bundle essentials --yes
```

It exits 0 when every item installed (or was already there), and 1 when at least
one failed — after every item was tried — with the failures named on stdout and
the log path printed. A caller that wants to ignore a broken AUR build can,
because the rest of the run already happened.

The picker itself needs a terminal (it asks questions); `install` needs `--yes`
when stdin is not one.

## Sources

### `repo`

`pacman -S --needed --noconfirm` for the item's packages, from any enabled
repository — including the distribution's own `[otter]`. `--needed` is what makes
a second run a no-op, so this source is idempotent by construction.

If pacman says a target is not found, the database is refreshed once (`pacman
-Sy`) and the same command runs again: a fresh install carries the ISO's
database, which can be older than the mirror. A package that is genuinely gone
still fails, in pacman's own words, in the log.

`requires` is checked first: Steam is in `multilib`, which CachyOS enables and a
plain Arch install does not, and without the check the failure reads like a typo
instead of a repository to enable.

### `aur`

The AUR tree is cloned fresh (`git clone --depth 1`), its `.SRCINFO` read for
`depends` and `makedepends`, those installed from the repositories as root, and
the package built with `makepkg` **as an unprivileged account**
(`otter-apps-builder`, home in `/var/lib/otter/apps/builder`) because makepkg
refuses to build as root — then installed with `pacman -U`.

That split is deliberate. An AUR helper such as `paru` or `yay` would do the same
work, but it needs root for its own pacman step and would ask for a password (or
hang) on a headless first boot. Resolving the dependencies explicitly costs
twenty lines and keeps the picker's privilege model to three commands: `pacman
-S` as root, `makepkg` as nobody, `pacman -U` as root.

An AUR dependency (a dependency that is itself only in the AUR) is a failure with
a reason, not a silent gap: the catalog carries what it carries.

### `flatpak`

`flatpak` is installed if the machine does not have it, the `flathub` remote is
added if it is missing, and the application is installed with `-y
--noninteractive` — an unanswered prompt on a first boot is a hang, not a
question.

## What "installed" means

The system is the authority, never a state file. An item is installed when pacman
has its package (`pacman -Qq`), or flatpak lists its application id. That is why
a package removed by hand is pending again on the next run, and why a re-run of a
completed selection is a genuine no-op rather than a claim.

`/var/lib/otter/apps/installed/<item>` records where it came from and when — for
`status` and for a person reading the machine later — and
`/var/lib/otter/apps/failed/<item>` records the last failure with its reason.
Nothing reads the first to decide what to do.

## When a build breaks

An AUR build breaking is normal: the AUR is not a repository, and a package that
repackages someone's `.deb` breaks whenever that vendor changes something. So:

- every item is installed independently; one failure does not end the run,
- the failure is recorded with its reason and reported at the end, with the rest
  of the run intact,
- the full output — the command line and everything it printed — is in
  `/var/log/otter/apps.log`, and a failed run prints that path,
- `otter-apps status` names the most recent failure and how to retry it just by
  running `install` again.

A machine that installed two of three items is a working machine; a picker that
aborted on the third would be a broken first boot.

## What this does not do

- **It does not sequence first boot.** Another unit's wizard calls it as its last
  step; this package ships the command, the catalog and the one-liner above.
- **It does not update anything.** Item updates belong to `pacman -Syu` and
  `flatpak update`, which this program does not wrap.
- **It does not configure applications.** No dotfiles, no accounts, no themes:
  an application that starts is the whole promise.

## Testing

`pkg/otter-apps/tests/run.sh` runs the whole program against stub `pacman`,
`flatpak`, `git`, `makepkg` and `runuser` commands in a temporary `PATH`: the
catalog parse, bundle expansion, the skip for what is installed, the per-item
failure, the fallback ordering and the state a failed run leaves. `makepkg`'s
`check()` runs it, so a broken catalog fails the ISO build.

What that cannot prove is a real install: that is a VM, and the evidence is in
`reports/AGEN-21.md`.
