# otter-apps

The applications a person uses every day, from a catalog that ships with otter:
one picker at first boot, bundles that expand into one toggle per item, and one
install pass with a failure per item instead of a failure per run. Design and
the full story: `docs/apps.md` in the repository.

## What the package owns

| Path | What it is |
| --- | --- |
| `/usr/bin/otter-apps` | `list`, `defaults`, `install`, `status`, the picker, `version` |
| `/usr/lib/otter-apps/*.sh` | The picker, the catalog parser, and the sources |
| `/usr/share/otter/apps/packages.d/*.toml` | The catalog: one file per item |
| `/usr/share/doc/otter-apps/README.md` | This file |

It owns no application's own configuration. What it installs is the
distribution's business afterwards: `pacman -Syu` updates a repository or AUR
item, and flatpak updates a flatpak.

## Use

    otter-apps                     # the picker (sudo)
    otter-apps list                # the catalog and what is installed
    otter-apps status              # installed, pending, last failure
    otter-apps defaults            # the daily set, one line per item
    sudo otter-apps install --defaults --yes
    sudo otter-apps install --bundle dev slack

`install` without `--yes` asks for confirmation, and refuses when there is no
terminal to ask on. That is the shape a first-boot caller uses:

    sudo otter-apps install --defaults --yes

Re-running is safe: an item the machine already has is skipped, and a run that
was interrupted continues from where it stopped. A failure is reported at the
end with its reason and the path of the log, and everything else still installs.

## Adding an application

A file, not a patch. Drop a `.toml` into `/etc/otter/apps.d/` (it overrides a
shipped item of the same name) or into `pkg/otter-apps/packages.d/` in the
repository for everyone:

```toml
name = "slack"
title = "Slack"
summary = "Team chat. AUR-only on Arch."
bundles = ["essentials"]
sources = ["aur"]
aur_package = "slack-desktop"
default = true
```

The source is data: `repo` with `repo_packages`, `aur` with `aur_package`,
`flatpak` with `flatpak_app`, or `appimage` with `appimage_channel` (and
`appimage_asset` when the channel is a GitHub release page). More than one source
is a fallback chain, tried in order. `otter-apps list` shows what the catalog parsed,
so a mistake is visible without installing anything.

## The log

Every command the program runs, and everything it said, goes to
`/var/log/otter/apps.log`. A failed run prints that path; `otter-apps status`
names the most recent failure and its reason.
