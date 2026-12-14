# otter-oh-my-posh

[oh-my-posh](https://ohmyposh.dev/) — the prompt engine — as the executable its
author publishes, plus the **1_shell** theme an Otter client starts with.

```console
$ oh-my-posh --version
33.4.2
$ ls /usr/share/oh-my-posh/themes
1_shell.omp.json
```

An Otter client's shell is fish, and fish's prompt is this package:
`/etc/fish/config.fish` (shipped by `otter-branding`) runs

```fish
oh-my-posh init fish --config /usr/share/oh-my-posh/themes/1_shell.omp.json | source
```

in interactive sessions only, so a script that sources the fish configuration
pays nothing for a prompt.

## Nothing is compiled

oh-my-posh is not in the Arch repositories. The AUR's `oh-my-posh-bin` downloads
the same release asset, and a source build would put a Go toolchain on every ISO
run — the bill Vicinae already pays once and `otter-twg` exists to avoid twice
(#182). This package follows `otter-twg`: `build()` is empty, `options` keeps
`!strip` and `!debug` (the executable carries its own theme defaults and init
scripts), and every input is pinned:

| Input | Where it comes from | sha256 |
| --- | --- | --- |
| `posh-linux-amd64` | the `v33.4.2` release asset | `87817a0c…` |
| `checksums.txt` | the same release | `d00d5395…` |
| `themes/1_shell.omp.json` | the repository at tag `v33.4.2` | `a447caf6…` |
| `COPYING` (MIT) | the repository at tag `v33.4.2` | `a5308c4e…` |

`tests/run.sh`, through makepkg's `check()` on every build, fails if the package
declares a compiler or a build command, if any of the four hashes is missing, if
the source binary's hash is not the pinned one, if `--version` is not `33.4.2`,
if the release's own `checksums.txt` names a different binary hash, if the theme
does not parse as the 1_shell diamond layout, or if the client's desktop package
list stops installing this package. `scripts/tests/binary-packages.sh`, run by
every ISO build after the repo is built, extracts `usr/bin/oh-my-posh` from the
artifact and compares it byte for byte with the pin.

## Changing the theme

Themes are installed by this package's build, not fetched at run time. To use a
different one, copy it anywhere and point your own fish at it:

```fish
# ~/.config/fish/config.fish, which is read after the system file
oh-my-posh init fish --config ~/.config/oh-my-posh/mytheme.omp.json | source
```

The system file stays what a fresh account gets; your config wins for you.

## What this package does not do

It writes no configuration, no cache and no prompt into anyone's home
directory, and it needs no network after installation. That is why the theme
ships in the package rather than being downloaded on first use.

## Licence

oh-my-posh is MIT; the licence text is at
`/usr/share/licenses/otter-oh-my-posh/COPYING`, and the 1_shell theme ships
under the same licence as the project it comes from.
