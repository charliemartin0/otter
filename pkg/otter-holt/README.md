# otter-holt

The Capy-shaped half of Otter's server role: one systemd unit, one container
image build context, one CLI and one config file, on top of the generic agent
layer the installer creates. Design: `docs/design/server-role.md` (PR #20).

## What the package owns

| Path | What it is |
| --- | --- |
| `/usr/lib/systemd/system/holt.service` | System unit, `User=otter-agent`, `Restart=always`, `RestartSec=5` |
| `/usr/bin/otter-holt` | `run`, `pair`, `pair-run`, `rebuild`, `rollback`, `image`, `token`, `aws-config`, `doctor` |
| `/etc/otter/holt.conf` | `EnvironmentFile` for the unit, `backup=` (so edits survive as `.pacnew`) |
| `/usr/share/otter/holt/Containerfile` | Image build context for `capy-dock`-shaped kit image (Debian bookworm-slim, uid 1000 `capy`, Dock under `/opt/capy`) |
| `/usr/share/otter/holt/otter-credentials` | Goes into the image at `/usr/local/bin/otter-credentials`: turns the mounted token and AWS config into gh's and aws's config, and reports what the kit can see |
| `/usr/share/otter/holt/otter-entrypoint` | Goes into the image as `ENTRYPOINT`: runs the sync above, then `exec capy "$@"` |
| `/usr/share/doc/otter-holt/README.md` | This file |

What it deliberately does **not** own, and never creates: the `otter-agent`
user or its subuid range, `/var/lib/otter-agent`, `/var/lib/otter/kits/**`,
linger, or `/etc/otter/host.conf`. Those are the installer's, so
`pacman -Rns otter-holt` leaves a working machine and `pacman -S otter-tern`
later is a real ADE swap (D2).

## What the installer (#6) must do first, in this order

1. `useradd -u 1000 -U -m -d /var/lib/otter-agent -s /usr/bin/nologin otter-agent`
   — fail loudly if uid 1000 is taken, and create the admin account with uid
   ≥ 1001 *after* this. Then
   `usermod -v 100000-165535 -w 100000-165535 otter-agent`
   (check for a collision with another user's range) and
   `loginctl enable-linger otter-agent`.
2. `install -d -m 0755 /var/lib/otter/kits`, then
   `install -d -o 1000 -g 1000 -m 0700 /var/lib/otter/kits/kit-1/home`,
   `... -m 0755 .../kit-1/src`,
   `... -m 0700 .../kit-1/credentials`.
3. Install this package from `[otter]`: `pacman -S otter-holt` (or `-U` the
   artifact when the repo is staged on the image).
4. Build the image, with the network up (after the Tailscale step):
   `otter-holt rebuild`.
5. `systemctl enable holt.service` in the target. Do not start it before either
   step 4 or the pairing step ran.
6. Pairing. **Not in the installer**: the installed system pairs at its first
   boot, where the network is up and a failed approval costs nothing (`otter-pair`,
   from `otter-first-boot`). Skipping is fine: the unit parks in
   `pairing-needed` instead of crash-looping, and `sudo otter-pair` is the
   command for later.
7. Record `role=server`, the Tailscale name and `tag:raft-server` in
   `/etc/otter/host.conf`.

Order that must not change: agent user at uid 1000 before the admin account;
image built before the unit is started; network up before step 4.

## How it behaves

- `run` is `ExecStart`. No pairing credential ⇒ it writes `pairing-needed` to
  `/run/otter/holt/status`, logs one line and exits 0. The unit ends up
  `inactive`, not `failed`, and consumes no restart budget
  (`RestartPreventExitStatus=0`). A crash still reaches `Restart=always` and is
  restarted after 5 s.
- A credential that exists but whose device Capy no longer accepts is caught by
  dock's own words: it exits 1 printing
  `…/.capy/dock/credential.json: is not a dock credential` (observed in a VM),
  and `run` parks the unit the same way instead of restarting forever.
- A crash loop ends up `failed` rather than spinning: systemd's defaults (5
  starts in 10 s) never trip at `RestartSec=5`, so the unit sets
  `StartLimitIntervalSec=300` / `StartLimitBurst=12` itself — about a minute of
  continuous failure parks it, and the counter resets once it has been up
  longer than the interval.
- `pair` runs `otter-pair`, which owns the whole interaction: the QR, the link
  and the code, a fresh code when one expires, a confirmation whose default is
  Yes, and the one-line success block. Both need root and a real TTY, and drop
  to `otter-agent` with `runuser`, so the account stays `nologin`; nothing
  about the pairing code is logged. `pair-run` is the container half (dock on
  this terminal, through a sized pty) and `pair-run --stop` removes the pairing
  container; neither is meant to be typed at, and `pair` is the documented
  command. Dock's own confirmation is an **inline Yes/No whose default is No**:
  plain Enter refuses, and dock prints `Pairing declined; nothing was saved` —
  two approvals in the #11 acceptance run were lost that way. `otter-pair`
  replaces it with `[Y/n]` and answers dock with the `y` key its prompt takes.
- `rebuild` is pairing-neutral: the state lives in the bind directory, so an
  image rebuild and `systemctl restart holt` never re-pair.
- `otter-status` (the `otter-status` package, pulled in as a dependency) is the
  one command to answer "is this server working?" with an exit code: kit state
  and uptime, image build date, paired device, the last five journal errors,
  disk, and whether an update is available. `doctor` below is the deeper workup
  of the same machine, including the credentials seam.
- `rebuild` is also the reason a kit is never left without a working image. It
  builds to `<image>-<otter-holt release>-<inputs hash>`, runs the new image
  before trusting it, keeps the image it replaces as `<image>-previous`, and
  only then moves `<image>` and restarts the unit. A failed build therefore
  leaves the old image serving and the tag unmoved; nothing to rebuild when the
  image already matches the packaged inputs (`--force` builds anyway).
  `rollback` swaps `<image>` and `<image>-previous`, so a worse image is
  undone without a build. Operator documentation: `docs/updates.md`.
- `doctor` is the local workup: config, agent user, unit state, status marker,
  pairing credential and its device id, the three kit directories, the kit's
  GitHub token (host file and, inside the running container, `gh auth status`),
  its AWS config, the container, the image age and the resolved Dock version,
  linger, and
  `capy dock doctor` inside the running container. It also states the same-uid
  limit in plain words.

`systemctl status holt` and `journalctl -u holt` are the primary signals; the
unit is quiet in steady state.

## The kit's GitHub token (#8)

One GitHub fine-grained token per kit: stored once on the server, mounted into
that kit and into nothing else. The contract is `docs/design/server-role.md`
§ "To #8 — the credential seam"; this is the package's implementation of it.

| Where | What | Who writes it |
| --- | --- | --- |
| `$OTTER_HOLT_CREDENTIALS/github-token` on the host | the token, `0600`, owned by `otter-agent`, in the kit's `0700` credentials directory | `otter-secret set github-token`, which runs `otter-holt token` |
| `/run/secrets/otter/` in the kit | that same directory, mounted **read-only** | `run` (`-v …:/run/secrets/otter:ro`), and `pair` and the probe, which share its flags |
| `~/.config/gh/hosts.yml` in the kit | gh's own config file for `github.com`, `0600`, written from the token at container start, gone with the container | `otter-credentials sync`, first thing in `otter-entrypoint` |
| `/etc/gitconfig` in the image | `credential.https://github.com.helper = !/usr/bin/gh auth git-credential`, plus `url.insteadOf` for the ssh URLs repositories print | the Containerfile, at build time |

### Storing, rotating, removing

The token is read from **stdin**, never from an argument: argv is visible in
`ps` to every user on the host for the life of the call.

```sh
sudo otter-secret set github-token < ~/github-token.txt   # from a file
sudo otter-secret rotate github-token                     # verified, restarted, proved
sudo otter-holt token < ~/github-token.txt                # the storage on its own
sudo otter-holt token --state                             # what is stored, no value
sudo otter-holt token --verify                            # does github.com accept it (in the kit)
sudo otter-holt token --prove                             # gh auth status + git ls-remote, in the kit
```

`--prove` is the one that matches how a broken kit fails (#80): a device
thread's workspace is a clone. It runs both commands inside the running kit, as
the agent user — `gh auth status`, then `git ls-remote --heads` of a *private*
repository through the kit's own credential helper — and prints two lines and a
verdict (`prove=ok repo=OWNER/REPO`, or `prove=rejected`, `denied`, `public`,
`no-repo`, `unreachable`, `no-container`, `failed`). The repository is
`--repo OWNER/REPO`, `OTTER_HOLT_PROBE_REPO` in `holt.conf`, or the first
private one the token can see; a public repository is refused because it clones
without a credential and would prove nothing. It never prints the value, and it
is what the first boot's GitHub step runs (`docs/first-boot.md`).

`otter-secret` is the operator surface (`docs/secrets.md`): it checks a new
token against github.com before it replaces the stored one, restarts `holt`, and
makes the kit's `gh` prove it. `otter-holt token` remains the storage layer and
prints the path, mode and byte count, never the value.

`token` refuses to write anywhere except the kit's own credentials directory,
and refuses that directory if it is not `0700` and owned by `otter-agent` — a
mistyped `OTTER_HOLT_CREDENTIALS` cannot publish a token. It writes with
`umask 077` to a dotfile beside the target and renames it, so a running kit
never has the directory open on a half-written token. It prints the path, the
mode and the byte count, never the value.

**Rotation** is `sudo otter-secret rotate github-token`, which restarts `holt`
itself: the kit's `hosts.yml` is written at container start, so a restart is
what makes the new token the one gh and git use, and the tool waits for the kit
to show it. Rebuild the image for nothing — rotation never touches a layer.
**Removing** it is `sudo otter-secret rm github-token --force` while the kit is
running (the kit keeps the copy it made at start until it restarts, and that
copy is inside the container, never on the host). `otter-holt token --remove` is
the storage half.

### What a shell in the worktree gets

- `gh auth status`, `gh repo view`, `gh pr create …` — the token; `gh auth
  status` names the token's real account, because gh asks GitHub whose token it
  is.
- `git push`, `git clone`, `git fetch` over **https**, in any directory: the
  repository-level helper answers from the same `hosts.yml`.
- `git@github.com:owner/repo` URLs, because `/etc/gitconfig` rewrites them to
  https. The image has no ssh key and no agent, so https is the only transport
  a kit has; the rewrite is what keeps a pasted ssh URL from failing.

### Absent, empty, invalid: the kit still starts

That is the acceptance path, and it is deliberate rather than incidental:

| State on the server | The kit | `otter-holt doctor` |
| --- | --- | --- |
| no `github-token`, or an empty file | starts and runs; `run` logs one line before the container and `otter-entrypoint` one after | `github-token  none stored: the kit runs, and gh and git push to GitHub fail` + the command that stores one |
| present, `0600`, owned by the agent | starts; `gh auth status` in the kit reports the account | `github-token  600 otter-agent:otter-agent 93 bytes, stored …` and `github  gh auth status: logged in to github.com (…)` |
| present but `0644`, or owned by someone else | starts; the kit may or may not read it | a problem, with the mode that is wrong and the command that rewrites it |
| present but not one token line | starts; `otter-credentials` says so in the journal | a problem: `NOT A TOKEN …` |
| present and well-formed but GitHub rejects it (revoked, wrong scope) | starts; `gh` and `git` fail with a 401 | `github  github.com REJECTED the token (401) …` and how to store a fresh one |
| present but the host cannot reach github.com | starts | says so and says that this is the network, not the token |

Nothing in this seam gates a start: `run` parks only for pairing, and the
entrypoint never fails on credentials. "Why did the kit stop pushing?" is
answered by `journalctl -u holt` (two lines, one from each side) and by
`otter-holt doctor`, without reading a log inside the container.

### Isolation, stated exactly

- The kit sees `/run/secrets/otter/` read-only and nothing else of the host:
  not the host's `~/.config/gh`, not `/var/lib/otter/` (its own `home/` and
  `src/` are the only other mounts), not another kit's credentials directory.
- The token is **not an environment variable anywhere**: the seam adds no
  environment variable at all — gh's own default config directory is used — so
  `podman inspect` and `ps e` show the image's own `PATH`/`HOME`/`LANG` and
  nothing that mentions GitHub. That is why `holt.conf` never gets a token and
  the container is not run with `--env`, and why the design forbids a unit
  `Environment=` line.
- It is **not an image layer**: no build step reads a token, so `podman save`,
  the image store, and every kit built from the same image carry none.
- The copy inside the kit is `~/.config/gh/hosts.yml`, mode `0600`, inside the
  container: it dies with the container and lives nowhere on the host.
- `otter-credentials` and `doctor` never print the token, not even masked. A
  bare `gh auth status` **does**: the gh 2.23 in this image prints the token's
  first 34 characters before masking the rest (observed in a VM). Those 34
  characters do not authenticate anything, but they are the token's own id —
  keep `gh auth status` output out of issues and logs, and quote
  `otter-holt doctor` instead.
- What this does **not** buy: rootless Podman is not a sandbox against uid 1000
  or root. The agent user can read its own token, and root can read every kit's
  — single-admin server, stated so nobody rediscovers it as a surprise. What it
  does buy is no token in the host environment, no token in the host's `~/.capy`
  or `~/.config/gh`, and nothing readable by any other OS user.

### Why `hosts.yml` says `user: x-access-token`

gh's config wants a username beside the token, and a token does not say who owns
it without a network call, which a container start may not be able to make.
`x-access-token` is GitHub's documented username for a token-as-password
(`https://x-access-token:<token>@github.com/…`) and works for fine-grained and
classic PATs, so git's helper sends it as the username and the token as the
password. `gh` itself resolves the account name over the API and prints the
real one — observed in a VM: `✓ Logged in to github.com as charliemartin0`.
Nothing here invents an identity: every API call returns what the token itself
is permitted.

### What this seam is not: model keys

It carries that kit's GitHub token and its AWS CLI config, and model keys are
not here and cannot be added here. Model keys live in **Capy's web app**, where
a session gets them from Capy, not from the server. The reason is not tidiness:
the whole directory is mounted into the kit, so another file in it is another
secret every process in that container can read, on a host where rootless
Podman fences neither the agent uid nor root. `otter-holt doctor` reports any
other file in the directory by name, as a problem.

## The kit's AWS CLI config

The same seam carries the AWS CLI profile config, one file per kit:

| Where | What | Who writes it |
| --- | --- | --- |
| `$OTTER_HOLT_CREDENTIALS/aws-config` on the host | profile text (`[default]`, `[profile x]`, `[sso-session x]`), `0600`, owned by `otter-agent`, in the kit's `0700` directory | `otter-secret set aws-config`, which runs `otter-holt aws-config` |
| `~/.aws/config` in the kit | that same text, `0600` in a `0700` `~/.aws`, written at container start, gone with the container | `otter-credentials sync` |
| `~/.aws/sso/cache/` in the kit | **not synced.** The SSO token cache is machine-local and expires | `aws sso login`, in the machine that uses it |

```sh
sudo otter-secret set aws-config < ~/.aws/config   # multi-line, read from stdin
sudo otter-secret rotate aws-config                # restarts holt, waits for the kit's copy
sudo otter-holt aws-config < ~/.aws/config         # the storage on its own
sudo otter-holt aws-config --state                 # stored, mode, owner, and whether the kit has this copy
sudo otter-holt aws-config --remove                # forget it
```

What the file is for is deciding **which** account and role `aws` uses. What
it is not is a login: an SSO profile still needs `aws sso login` on the
machine that runs the command, because the token that login writes lives in
`~/.aws/sso/cache` on that machine and expires. Syncing that cache is out of
scope on purpose - a copy of a short-lived token on the server, mounted into
every kit, is a much larger blast radius than a profile name.

The file is shape-checked only (INI text with a `[section]` header, at most
64 KiB) and CRLF is stripped on the way in. Nothing here verifies an account,
role or region, and nothing here talks to AWS. Absent is survivable: the kit
starts, `aws` has no profiles, `otter-credentials sync` warns once in the
journal and `doctor` names the command that stores one.

There is no per-command verification for the same reason: whether it works is
`aws sts get-caller-identity`, which needs a login this seam does not carry.
Rotation therefore restarts `holt` and waits until the kit's `~/.aws/config`
hashes equal to the stored file; that is the whole contract.

## Research tools in the kit image (#10)

The kit is where an agent does its work, so the image carries the tools a
research session needs: search file contents, convert documents, read PDFs, and
load a page in a real browser. All four run as uid 1000, the same user the
container already runs as.

| Tool | Version in the image | What it is for |
| --- | --- | --- |
| `rg` | ripgrep 13.0.0 (Debian) | search file contents, fast, respects `.gitignore` |
| `pandoc` | 3.14 (upstream static, sha256-pinned) | convert between Markdown, HTML, DOCX, ODT, EPUB, reST, LaTeX source |
| `pdftotext`, `pdftoppm`, `pdfinfo`, `pdffonts`, `pdftohtml` | poppler 22.12.0 (Debian) | read a PDF's text, render its pages, inspect its metadata and fonts |
| `playwright` + `chrome-headless-shell` | Playwright 1.65.2 on Node.js 22.20.0 | load a page headlessly, run its JavaScript, screenshot or print it |

```js
// /home/capy/repos/page.js — NODE_PATH is set, so this needs no npm install
const { chromium } = require('playwright');
const browser = await chromium.launch();          // headless shell, no X needed
const page = await browser.newPage();
await page.goto('https://example.com');
console.log(await page.title());
await page.pdf({ path: 'page.pdf' });
await browser.close();
```

`playwright` is also on `PATH` (`playwright --version`, `playwright open`).

**Limits, stated rather than discovered.** There is no X server and no headed
browser: `chromium.launch({ headless: false })` fails, by design, because a
headed Chromium would add a further ~170 MB of mesa/llvm/xvfb for a capability
an agent on a headless server cannot use. There is no TeX either, so
`pandoc -o out.pdf` fails; `pandoc -o out.docx`, `-o out.html`, `-o out.epub`
and `-t latex` do not. Playwright, Node and pandoc are pinned in the
Containerfile (`--build-arg PLAYWRIGHT_VERSION=…`, `NODE_VERSION=…`,
`PANDOC_VERSION=…`, with pandoc's tarball digest checked at build time), and the browser lives
under `/opt/ms-playwright`, which the kit user cannot write to: an agent that
needs another browser engine downloads it into the writable state directory
instead (`PLAYWRIGHT_BROWSERS_PATH=$HOME/.cache/ms-playwright playwright install firefox`).

**What it costs.** The image goes from 413 MB to 1.13 GB, on a server that builds
and stores it once per rebuild. The costs, measured as layer deltas on the
shipped Containerfile:

| Part | Size |
| --- | --- |
| pandoc 3.14, the static upstream build (its readers and writers are embedded) | 170 MB |
| poppler-utils and its libraries | 27 MB |
| Node.js 22.20.0, bundled C++ headers removed | 138 MB |
| Playwright 1.65.2 + chrome-headless-shell + ffmpeg | 319 MB |
| shared libraries (18 MB) and the page's font packs (52 MB) | 70 MB |
| **total, 413 MB → 1.13 GB** | **+721 MB** |

Pandoc comes from upstream rather than from Debian because bookworm ships
2.17 from 2022 and the upstream static 3.14 costs no more on disk — its layer is
170 MB where the Debian package's was 173 MB, and the whole image is 3.4 MB
smaller than the 1.14 GB #25 shipped — so the current release buys
four years of format fixes for nothing. Both architecture tarballs are pinned by
sha256 in the Containerfile and verified after download, so a re-uploaded or
truncated tarball fails the build instead of landing in an image.

The font packs are `fonts-unifont`, `fonts-wqy-zenhei`, `fonts-ipafont-gothic`,
`fonts-noto-color-emoji` and `fonts-liberation`; without them a page renders
CJK and emoji as empty boxes, which looks exactly like a broken browser.

Two things keep that from being larger. The browser libraries are the exact set
`ldd` reports for `chrome-headless-shell` — the build fails on an unresolved
library — rather than `playwright install-deps`, which installs the *headed*
Chromium's set and adds roughly 170 MB of mesa, llvm, z3 and Xvfb that the
headless shell never links; WebGL still works through the SwiftShader that ships
inside the browser. And `playwright install --only-shell chromium` fetches the
headless shell alone, where the default `playwright install chromium` also
fetches a complete Chromium (another ~170 MB) that nothing in the kit would
use.

## If the system-unit shape fights systemd (D3 fallback)

The spike proved a **user unit** plus linger. If, on a given base, rootless
Podman behind a system unit cannot get a working `/run/user/1000` (a broken or
absent user session bus, a cgroup delegation that refuses), the fallback is the
spike's shape with these paths unchanged:

1. `install -d -o otter-agent -g otter-agent -m 0755 /var/lib/otter-agent/.config/systemd/user`
2. Write the same unit content there as `holt.service`, minus `User=`/`Group=`
   (the user manager runs it as the agent user anyway), with
   `WantedBy=default.target`.
3. `runuser -u otter-agent -- systemctl --user daemon-reload` and
   `... enable --now holt.service`; `loginctl enable-linger otter-agent` is
   already done by step 1 of the installer.
4. `doctor` needs to use `--user` for state and `journalctl --user -u holt`;
   everything else — config, paths, image, CLI verbs — is identical.

Observed on CachyOS 7.3.7-2-cachyos with systemd 262 and Podman 6.2.1 in a
QEMU/KVM VM: the system unit works, but three details have to be right, and
this unit now carries all three.

1. `Environment=XDG_RUNTIME_DIR=/run/user/%U` expands `%U` to **0** in a
   system unit, so podman looked for `/run/user/0` and both the pre-start
   `podman rm` and the `ExecStop` `podman stop` failed. The path is literal
   `/run/user/1000` (the uid D1 pins).
2. Rootless podman needs its own cgroup subtree: without `Delegate=yes` it
   failed with `error opening namespace handles: Permission denied` under the
   system unit's root-owned cgroup.
3. `ExecStop` needs the `-` prefix: a unit that parks before it ever started a
   container has nothing to stop, and a failing `ExecStop` turned the park into
   `failed` instead of `inactive`.

If a future base still fights this, the user-unit shape above remains the
fallback. The exact run, with journal lines, is in PR #21 and issue #7.
