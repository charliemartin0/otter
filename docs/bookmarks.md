# Bookmarks: one copy on the server

A reinstall erases the browser profile, and with it every bookmark, because
`docs/reinstall.md` lists the Helium profile as local-only. Bookmarks are the
one part of that profile the product can hold for you: a server keeps one
document, a client pushes its bookmarks up and pulls them back after a reinstall.

This is **user state, not a credential**. It is not in `otter-secret`, it is not
in a kit's credential directory, and nothing mounts it into a container. The
kit's credential seam (`docs/secrets.md`, and the AWS profiles in AGEN-70) is
about values a consumer reads at start; a bookmarks document is something a
person owns and edits, and it lives where that kind of thing lives.

```sh
client$ otter-bookmarks push      # this machine's Helium bookmarks -> the server
client$ otter-bookmarks pull      # the server's copy -> Helium's Default/Bookmarks
client$ otter-bookmarks status    # what is here and what the server holds
```

## One document, and what it is

The document is the browser's own file, byte for byte: Helium is a Chromium
fork, so its bookmarks are the Chromium `Bookmarks` JSON (checksum, `roots` with
`bookmark_bar` and `other`, `version`). Pushing sends that file unmodified and
pulling writes it back unmodified, so there is no export format to drift and no
conversion to get wrong.

**One document per raft, and a later push wins.** There is no merge: two clients
that push bookmarks between them end up with whichever pushed last. That is a
deliberate limit of this unit - a merge engine needs the browser's own change
log, not this file - and `status` is how you see which copy the server holds
before you push or pull.

The file is read from `~/.config/net.imput.helium/Default/Bookmarks`, the profile
of the browser this distro ships. On a machine that only runs Helium, the
`chromium` profile is a stub; it is not read, and Firefox is not supported.
`--profile` (or `OTTER_BOOKMARKS_PROFILE`) names a different user-data
directory, the one that contains `Default/`.

## What a pull touches, and what it does not

A pull writes exactly one file:

| Path | Written by a pull |
| --- | --- |
| `~/.config/net.imput.helium/Default/Bookmarks` | yes, atomically, `0600` |
| `~/.config/net.imput.helium/Default/Bookmarks.pre-pull` | the file this machine had, kept rather than discarded |
| `Cookies`, `Login Data`, `Web Data`, sessions, saved passwords | never read, never written |

The pull is refused while Helium is running, because Helium rewrites
`Default/Bookmarks` from memory when it exits and the pull would be undone at
that moment. `--force` goes ahead anyway when that is what you want.

A fresh machine has no profile until Helium starts, and a pull creates the
profile directory and `Default/` (`0700`) so that it can land the file first:
install Helium, pull, then start it.

## Where the server keeps it

`/var/lib/otter/bookmarks/bookmarks.json`, `0600`, in a `0700` directory. It is
created by the first push, and a directory with any group or other permission is
refused by name (`chmod 0700`) rather than trusted, because the document is a
list of everywhere the account has been.

That is protection against other accounts on the machine, not against root:
anyone with root on the server can read the file, exactly as they can read
anything else on it. It is not encryption at rest and it does not pretend to be.

The three server verbs are the half a client's `push` and `pull` run over SSH:

```sh
server$ sudo otter-bookmarks put < document   # stdin only, never argv
server$ otter-bookmarks get                   # the document on stdout, nothing else
otter-bookmarks stored                        # when, how many bytes, its sha256; never a URL
```

A client reaches them with `otter-client ssh --batch -- otter-bookmarks …`, so
the transport, the account and the server's name are the same ones
`docs/multi-client.md` describes, and a client holds no address and no key of
its own.

## What is refused, and without writing

A push is checked on a copy before the stored document is replaced, because a
push that lands a bad file destroys the only other copy:

| What was pushed | Refusal |
| --- | --- |
| nothing (the file does not exist) | named: Helium has not written one, and `--profile` takes the right directory |
| an empty file | named: an empty document is not stored |
| more than 16 MiB | named, with the limit; a real document is tens to hundreds of KB |
| JSON without `roots.bookmark_bar` and `roots.other` | named: not a Chromium bookmarks document |
| not JSON at all | the same refusal |
| a store directory other users can read | named, with `chmod 0700` |

No command prints a URL from the document. `stored`, `status`, `push` and `pull`
report a size, a time and a truncated sha256, which is enough to see that the two
sides agree and not enough to be a copy. `get` is the exception by design: its
whole job is to put the document on stdout for a client, so redirect it.

Exit codes: `0` done or healthy, `1` refused or failed, `2` usage. `status` exits
`1` when the server holds nothing, this machine holds nothing, or the server
cannot be reached.

## After a reinstall

`docs/reinstall.md` is the page to follow; the sentence it carries is that
bookmarks have a server copy and the rest of the profile does not. In order:

1. install Helium (`otter-apps` offers it, or `sudo pacman -S helium-browser-bin`
   from the AUR step the picker does);
2. `otter-client join …` to put the machine on the tailnet (a client needs this
   to reach the server at all);
3. `otter-bookmarks pull`, before Helium has ever started;
4. start Helium.

If the machine's bookmarks were ahead of the server's copy before it was erased,
`otter-bookmarks push` should have run first. A pull keeps the file the machine
had, but a reinstall does not: that is the one case this command cannot undo.

## What is not proven

The package's tests prove the document checks, the store's permissions, the
push/pull seam through an `otter-client` stub, and that a pull leaves the rest of
the profile byte-identical. **Nobody has yet walked this on two machines over a
tailnet**: a real server's `put` from a real client, and Helium reading the
pulled file after a restart. Until someone does, that is the acceptance item for
this page and for its issue.

## Not in this unit

Firefox and the Chromium profile until Helium works end to end; syncing cookies,
passwords or sessions; a merge of two clients' bookmarks; per-client documents;
and anything that makes this a credential (`otter-secret`, the kit's mount, the
AWS profile seam).
