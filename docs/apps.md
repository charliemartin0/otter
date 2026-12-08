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
  1) essentials   5 of 5 selected   1Password, Capy, Firefox, Proton VPN, Slack
  2) browsers     3 of 3 selected   Chromium, Firefox, Helium
  3) dev          0 of 2 selected   git tooling, Zed

  i install what is selected   q quit without installing
Bundle (number, i, q) [i]:
```

A bundle opens into its items, each with a toggle, and the source each one will
use:

```
==> essentials
  1) [x] 1password        1Password                  aur: 1password
  2) [x] capy             Capy                       appimage: capy.ai/download/linux/x64/appimage
  3) [x] firefox          Firefox                    repo: firefox
  4) [x] protonvpn        Proton VPN                 repo: proton-vpn-gtk-app
  5) [x] slack            Slack                      aur: slack-desktop

  b back   a all   n none   i install the selection
```

A number toggles that one item and nothing else, which is the whole point of the
screen: the selection is keyed by item name, so taking one row out of a bundle
leaves its neighbours alone. `a` and `n` are shortcuts for the bundle in front of
you, not for the catalog.

Bundles are a starting point, never a decision: nothing is installed until the
person confirms. What is selected when the picker opens is the catalog's own
answer (`default = true`), and that set - the seven items a client ships with,
below - is what `otter-apps defaults` prints and what the first boot installs. So
the first screen is already "the machine you asked for", and a person who wants
one more application opens the bundle it lives in.

One install pass, one line per item, and a summary:

```
==> Installing 4 application(s)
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

## The daily set

What a client starts with is a decision, not an accident of what was easy to
package. The catalog is that decision: seven items, all `default = true`.

| Item | Source | Why it is here |
| --- | --- | --- |
| 1Password | `aur: 1password` | Passwords and passkeys. No repository package, no AppImage, no Flathub build: the AUR builds 1Password's own signed tarball |
| Capy | `appimage` | The agent app, from Capy's own release channel |
| Chromium | `repo: chromium` | The browser for the one site that insists on it |
| Firefox | `repo: firefox` | The browser |
| Helium | `aur: helium-browser-bin` | The private browser; upstream's AppImage is the fallback |
| Proton VPN | `repo: proton-vpn-gtk-app` | The official client, from Arch's own `extra` |
| Slack | `aur: slack-desktop` | Team chat; AUR-only, which is the tax this package removes |

Nothing else ships. An editor and the git tools stay in the catalog's `dev`
bundle, off by default, because a distribution that picks a person's editor has
made a decision that was not its to make: `sudo otter-apps install --bundle dev`
is one command.

The two entries that needed research rather than a guess:

- **1Password** publishes a Linux tarball and its `.deb`/`.rpm` repositories, and
  nothing else that pacman can use: no distro package, no AppImage, no official
  Flathub build. The AUR's `1password` is a package of exactly the vendor's
  tarball (`downloads.1password.com/linux/tar/stable/x86_64/1password-<version>.x64.tar.gz`,
  GPG-signed by `3FEF9748469ADBE15DA7CA80AC2D62742012EA22`) into `/opt/1Password`,
  with a polkit policy for the desktop's system unlock. It is `x86_64` only
  because the tarball is. There is no `latest` URL, so this cannot be an AppImage
  channel that resolves a version: a package is what can compare versions.
- **Proton VPN** ships official Linux clients, and **Arch packages them**: `extra`
  carries `proton-vpn-gtk-app` (the GTK app from Proton's own repository) and
  `proton-vpn-cli`. The AUR route people remember is gone - `protonvpn-gui` and
  `proton-vpn-gnome-desktop` are not in the AUR at all any more, and what is left
  there (`protonvpn-cli-community`) is a community client the AUR flags out of
  date. So this is a `repo` item, not an `aur` one. What it brings is worth
  knowing before the install runs: `proton-vpn-daemon` (split tunnelling,
  `wireguard-tools`), and `python-proton-keyring-linux`, which depends on
  `gnome-keyring`'s `org.freedesktop.secrets` - the official client's login
  keyring, on a desktop that otherwise runs KDE's. That is the price of the
  official app, not a choice the catalog makes.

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
| `sources` | required | Ordered: `repo`, `aur`, `flatpak`, `appimage`. The first that works installs the item |
| `repo_packages` | with `repo` | The pacman packages, one install pass for all of them |
| `aur_package` | with `aur` | The AUR package name (`slack-desktop`, not `slack`) |
| `flatpak_app` | with `flatpak` | The Flathub application id (`org.example.Chat`) |
| `appimage_channel` | with `appimage` | Where the release comes from: a manifest, a GitHub release page, or a download endpoint |
| `appimage_asset` | with a GitHub `appimage` | The asset name with the tag in it (`helium-{tag}-x86_64.AppImage`) |
| `requires` | optional | Repositories that must be enabled first, e.g. `["multilib"]` for a 32-bit game |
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
# A repository item with a flatpak fallback: the same shape Signal had, kept as
# the example of a two-source chain now that the shipped catalog is the daily set.
name = "chat"
title = "Chat"
summary = "Private messaging, from the repository, with Flathub as the fallback."
bundles = ["essentials"]
sources = ["repo", "flatpak"]
repo_packages = ["chat-desktop"]
flatpak_app = "org.example.Chat"
```

`sources` is ordered and every entry is tried in turn: a fallback is a second
element, not a second mechanism. A failing source is written to the log with its
reason, and the next one runs. Once an item is installed, though, the source that
provides it is the one that owns it: a fallback never installs a second copy of
something pacman already has.

### Bundles

`essentials`, `browsers`, `dev` — the order the picker shows them in. A bundle is
only a set of items that name it: a catalog that introduces `audio` gets it
appended alphabetically, with no change to the program. An item may name two
bundles, and Firefox does: it is the browser a person starts with *and* the first
of the browser shelf.

| Bundle | Items | What the name promises |
| --- | --- | --- |
| `essentials` | 1Password, Capy, Firefox, Proton VPN, Slack | the machine is a daily driver: passwords, the agent app, a browser, chat, a VPN |
| `browsers` | Chromium, Firefox, Helium | the three browsers a client ships with, as a shelf to take from |
| `dev` | git tooling, Zed | what a person opts into; nothing here is default |

## Running it without a person

Every non-interactive path works over SSH and in a headless VM. Nothing asks a
question when `--yes` is given or when there is no terminal to ask on:

```
sudo otter-apps install --defaults --yes       # the daily set
sudo otter-apps install --bundle browsers --yes
sudo otter-apps install slack helium
sudo otter-apps list
otter-apps defaults                            # what --defaults opens
otter-apps status
```

**The first-boot wizard's one line** is:

```
sudo otter-apps install --defaults --yes
```

and the list it prints above that line is `otter-apps defaults`: the wizard holds
no copy of it, so a pruned or added item cannot leave a welcome screen describing
a machine that no longer exists.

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

`requires` is checked first: an item that lives in `multilib` - which CachyOS
enables and a plain Arch install does not - would otherwise fail with pacman's
"target not found", which reads like a typo instead of a repository to enable.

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

### `appimage`

The release channel is the source of truth, in whichever of three shapes it
comes:

| Channel | Example | How the version is read |
| --- | --- | --- |
| An electron-builder manifest | `…/stable/latest-linux.yml` | `version:` and the first `url:` in the file |
| A GitHub release page | `…/releases/latest` | the tag GitHub redirects to; the asset name is `appimage_asset` with `{tag}` filled in |
| A download endpoint | `capy.ai/download/linux/x64/appimage` | the file the redirect lands on: `capy-0.11.0-x86_64.AppImage` names `0.11.0` |

Whatever the file is called, it is installed as `/opt/<item>/<item>.AppImage`,
with four neighbours that are the whole point of doing this properly:

| Path | What it is |
| --- | --- |
| `/opt/<item>/version` | The release installed, so a re-run compares instead of downloading 166 MB again |
| `/opt/<item>/<item>.png` | The image's own icon, extracted from the image |
| `/usr/local/bin/<item>` | A symlink to the image, so the desktop entry survives an upgrade |
| `/usr/share/applications/<item>.desktop` | `Exec=/usr/local/bin/<item> %U`, the icon by absolute path, `Terminal=false` |

`fuse2` is installed if it is missing: a type-2 AppImage mounts itself through
FUSE, and a machine that has never had one fails on the first launch with a
`dlopen` error instead of an explanation.

**A re-run is a no-op only if the release is the same.** The channel is resolved
(one HEAD request, or one small manifest) and compared with
`/opt/<item>/version`; an equal version means no download, a different one means
the file is replaced in place. That is the one place where "already installed" is
not simply "the file is there", and it is what makes `otter-apps install capy`
mean "bring it to the release Capy publishes" without meaning "download it every
time". A channel that cannot be reached leaves the installed file alone.

`otter-apps status` prints the same comparison as a line — `0.11.0 installed,
0.12.0 on the channel` — so "a newer release exists" is answerable without
installing anything.

### The items that are not simply a repository package

Capy and Helium have an AppImage path; 1Password and Proton VPN, which have no
such path, are described in **The daily set** above.

**Capy** has no AUR package and no distribution package, and its own docs say so:
the Linux choices are a `.deb`, an AppImage and a tarball. The catalog names the
canonical endpoint, `https://capy.ai/download/linux/x64/appimage`, which redirects
to `https://downloads.capy.ai/stable/capy-<version>-x86_64.AppImage`. The version is
read from that redirect, never guessed, and the release channel also publishes
`latest-linux.yml` with a sha512 if someone wants to verify a download by hand.
The app updates itself; the catalog's check exists so `status` can say when the
file here is older than the release, and so `install` can replace it deliberately.

**Helium** is the AUR's `helium-browser-bin` — a real package, so it updates with
`pacman -Syu` — with an AppImage as the fallback for the day that build breaks.
The fallback is upstream's own AppImage (`imputnet/helium-linux` publishes
`helium-<tag>-x86_64.AppImage` and recommends it), not the pkgforge build plan S5
named: helium-linux warns that unlisted packaging is not officially maintained,
and an unofficial build as the fallback for an official app is the wrong trade.
The item is `x86_64` only because the asset name is.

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
  `flatpak update`, which this program does not wrap. An AppImage item is the
  one exception, and only because the file it installed is its own to replace.
- **It does not configure applications.** No dotfiles, no accounts, no themes:
  an application that starts is the whole promise.

## Testing

`pkg/otter-apps/tests/run.sh` runs the whole program against stub `pacman`,
`flatpak`, `git`, `makepkg` and `runuser` commands in a temporary `PATH`: the
catalog parse, bundle expansion, the skip for what is installed, the per-item
failure, the fallback ordering and the state a failed run leaves. `makepkg`'s
`check()` runs it, so a broken catalog fails the ISO build.

The picker is driven through a pty the way a person drives it - numbers for one
item, `a` and `n` for a bundle, `b` back, `i` install, `y` confirm - on a
five-item scratch catalog, so the assertions are the test's own numbering. Three
things are checked every time: the selection the screen showed, the packages the
stubs recorded, and that the two are the same set. That is the test that was
missing when one number press selected twelve of thirteen applications.

What that cannot prove is a real install: that is a VM, and the evidence is in
`reports/AGEN-21.md`.
