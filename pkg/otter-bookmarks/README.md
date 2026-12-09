# otter-bookmarks

The server holds one copy of a client's browser bookmarks, so erasing and
installing the machine again is not the end of them. The reference for a person
is [`docs/bookmarks.md`](../../docs/bookmarks.md); this file is what the package
owns.

## What the package owns

| Path | What it is |
| --- | --- |
| `/usr/bin/otter-bookmarks` | the commands below |
| `/usr/share/doc/otter-bookmarks/README.md` | this file |
| `/var/lib/otter/bookmarks/` | the server's copy, created at runtime: `bookmarks.json` `0600` in a `0700` directory |

Nothing else. A pull writes `Default/Bookmarks` inside the browser profile of
the account that ran it, and keeps the previous file beside it as
`Bookmarks.pre-pull`. Both are that account's files, not this package's.

## Use

    client$ otter-bookmarks push      # this machine's Helium bookmarks -> the server
    client$ otter-bookmarks pull      # the server's copy -> Helium's Default/Bookmarks
    client$ otter-bookmarks status    # what is here and what the server holds; never a URL

    server$ otter-bookmarks put < document   # the half a push runs, over ssh
    server$ otter-bookmarks get               # the half a pull runs, to stdout
    server$ otter-bookmarks stored            # when, how big, and its sha256

On a client the three verbs reach the server through
`otter-client ssh --batch -- otter-bookmarks …`, so a client needs no server
address: it is the same discovery and transport every other command uses.

## What it will not do

- **It is not a credential.** A bookmarks document is user state, not a secret
  the kit mounts: it is not in `otter-secret`, not in a kit's credential
  directory, and nothing mounts it. `docs/bookmarks.md` says why.
- **It does not sync the profile.** Cookies, `Login Data`, `Web Data`, the
  session files and saved passwords are never read, written or sent. Only
  `Default/Bookmarks`.
- **It does not merge.** One document, and a later push wins. A pull keeps the
  file this machine had as `Bookmarks.pre-pull` rather than discarding it.
- **It does not run the browser.** A pull while Helium is running is refused,
  because Helium writes `Default/Bookmarks` back from memory when it exits and
  the pull would be undone; `--force` is the way past it.

## Exit codes

`0` done or healthy, `1` refused or failed, `2` usage.

## Tests

`makepkg` runs `tests/run.sh` through `check()`: a fixed fake document in a
temporary directory, an `otter-client` stub that runs the real server verbs
against a store of the test's choosing, and a `pgrep` stub that says whether the
browser is running. No root, no network, no tailnet, no real profile. What a
stub cannot prove - Helium reading a pulled file, a real server over the tailnet
- is named in `docs/bookmarks.md` as unverified until someone walks it.
