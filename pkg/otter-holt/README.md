# otter-holt

The Capy-shaped half of Otter's server role: one systemd unit, one container
image build context, one CLI and one config file, on top of the generic agent
layer the installer creates. Design: `docs/design/server-role.md` (PR #20).

## What the package owns

| Path | What it is |
| --- | --- |
| `/usr/lib/systemd/system/holt.service` | System unit, `User=otter-agent`, `Restart=always`, `RestartSec=5` |
| `/usr/bin/otter-holt` | `run`, `pair`, `rebuild`, `doctor` |
| `/etc/otter/holt.conf` | `EnvironmentFile` for the unit, `backup=` (so edits survive as `.pacnew`) |
| `/usr/share/otter/holt/Containerfile` | Image build context for `capy-dock`-shaped kit image (Debian bookworm-slim, uid 1000 `capy`, Dock under `/opt/capy`) |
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
6. Offer pairing — `otter-holt pair` in the installer's TTY — or print
   `sudo otter-holt pair` and move on. Skipping is fine: the unit parks in
   `pairing-needed` instead of crash-looping.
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
- `pair` must run as root and needs a real TTY; it drops to `otter-agent` with
  `runuser`, so the account stays `nologin`. Nothing about the pairing code is
  logged.
- `rebuild` is pairing-neutral: the state lives in the bind directory, so an
  image rebuild and `systemctl restart holt` never re-pair.
- `doctor` is the local workup: config, agent user, unit state, status marker,
  pairing credential and its device id, the three kit directories, the
  container, the image age and the resolved Dock version, linger, and
  `capy dock doctor` inside the running container. It also states the same-uid
  limit in plain words.

`systemctl status holt` and `journalctl -u holt` are the primary signals; the
unit is quiet in steady state.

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
