# Noctalia on the client: how much is styling, how much is a different desktop

A plan and a spike, not a product change. Nothing here removes Plasma, SDDM or
the KDE session; the only code this paper proposes is a greeter swap script that
nobody has run on a booting machine yet.

**Read this first: the complaint that started the work is already fixed.**
`bd39b46` (otter#122) landed at 23:20 on 2026-12-08 and selects the SDDM theme,
the lock screen and the look-and-feel — kilobytes of configuration in
`otter-branding`. So the login screen is themed as of tonight, and everything
below is about a *different* question: how much of the Noctalia family's look is
a layer over Plasma and how much is a new desktop. The greeter is now a
preference about which family the login screen belongs to, not a repair.

Measured on this base distro's own repositories (CachyOS + Arch `extra`), against
a real installed client (`otter-client`, ISO `41ac2ce…`, main `9d1746b`), on
2026-12-08.

## 1. Verdict

1. **Noctalia Shell over Otter's existing KWin session works — better than
   expected, but it is not a skin.** Noctalia v5.7.0 connected to KWin 6.8.4 as
   a layer-shell client, bound the KDE virtual-desktop backend, the tray,
   notifications, UPower, idle and PipeWire, and drew its bar. What it cannot
   do on KWin is the lock screen, night light, monitor configuration and any
   window list (KWin advertises neither `ext-session-lock-v1` nor
   `zwlr_foreign_toplevel_management_v1`). So the honest shape is **KWin as the
   compositor with `plasmashell` off and Noctalia as the shell** — a real
   desktop change with Plasma's settings and app integration left behind, at
   17.6 MB compressed. Not "the bar changes".
2. **The cheapest coherent replacement is 33.6 MB compressed against Plasma's
   568 MB.** Umbriel + Noctalia + Greeter + Luciole + the Umbriel portal +
   `xwayland-satellite` is 20 packages, 94.6 MiB installed. It saves ~534 MB
   compressed and ~2.2 GB installed, and gives up System Settings, KDE app
   integration, keyboard/screen-reader integration and the Plasma lock screen.
3. **greetd + Noctalia Greeter is a safe swap, and it is nearly free**: 9
   packages, 3.2 MiB download, 9.6 MiB installed, 3.4 MB compressed, against
   the 5.3 MiB SDDM it replaces. It brings a session picker, remembered last
   session, a default user/session, and autologin through greetd's
   `[initial_session]`. Fingerprint at the login screen is a PAM question, not a
   greeter one (CHA-167 is the sudo stack and is unaffected).
4. **The greeter swap is priced and analysed, not proved.** The 3.4 MB and the
   six-line config are measured; the boot was not. `spike/noctalia-greeter/switch.sh`
   is unrun. §9 says exactly where the VM stalled and what it would take to
   finish — on the *hosts*, not on Noctalia.

## 2. What the family is, as of 2026-12-08

The brief describes Noctalia as Quickshell/Qt6. That is **v4**; v5 is a
different program.

| What | v4 | v5 (current) |
| --- | --- | --- |
| Package | `cachyos/noctalia-shell` 5.6.0 (`cachyos/noctalia-qs`, a Quickshell fork) | `extra/noctalia` 5.7.0 |
| Runtime | Qt6 Quick + Quickshell | native C++ / Wayland / OpenGL ES, **no Qt, no GTK** |
| Config | shell JSON/QML settings | TOML with hot reload, plus GUI-managed overrides |
| Weight | 20.7 MiB download / 45.2 MiB installed | 14.5 MiB download / 38.0 MiB installed |

v5 is documented as a fresh install rather than an upgrade from v4, so a
client that picked v4 tonight would have to be redone. Everything below measures
**v5.7.0**, because that is the current line and the smaller one.

The rest of the family is packaged on this base distro, which is the good news:

| Piece | Package | Version |
| --- | --- | --- |
| Shell | `extra/noctalia` | 5.7.0-1 (released 2026-12-08) |
| Compositor | `extra/umbriel` | 1.0.0-1 (`cachyos/umbriel` is a git snapshot of the same) |
| File manager | `extra/luciole` | 1.1.0-1 |
| Greeter | `extra/noctalia-greeter` | 1.7.2-2, `Depends: greetd`, `wlroots0.20` |
| Portal | `extra/xdg-desktop-portal-umbriel` | InputCapture, ScreenCast, Screenshot, GlobalShortcuts |
| Login daemon | `extra/greetd` | 0.10.3-2 |

No AUR, no fork, no upstream patch: one package set that the mirrors already
serve.

## 3. How the numbers were measured

AGEN-48's method, unchanged, on the real client rather than in a container:

1. Resolve what a candidate adds to **this** installed client:
   `pacman -Sp --print-format '%n %s' <set>` (a transaction list, so nothing
   already present is counted).
2. Download exactly those package files from the same mirrors the installer
   uses, unpack each into one staging root, `tar` the union and compress it with
   `zstd -15`. That is what `mkarchiso`'s squashfs would store for the same file
   set — the figure AGEN-48 validated against a real ISO (`2308 MiB installed →
   568 MB compressed`).
3. Quote installed MiB from `pacman -Si` for the same transaction.

One difference from AGEN-48 that matters for the answer: **these packages are
not on the ISO.** The client's desktop is a network install (`desktop.packages`,
and these add to it), so the ISO delta for all four shapes is the size of a
config file in an `[otter]` package — kilobytes — not megabytes. The number that
should decide anything is the *installed client's* weight, and the download a
fresh install pays.

## 4. The pricings

Baseline, from AGEN-48 and unchanged: the client's KDE session closure is
**571.3 MiB download / 2308.5 MiB installed / ≈568 MB compressed**.

| Shape | Packages added | Download | Installed | zstd-15 (medium) | What it replaces |
| --- | --- | --- | --- | --- | --- |
| **Greeter only**: `greetd noctalia-greeter` | 9 | 3.2 MiB | 9.6 MiB | **3.4 MB** | SDDM (5.3 MiB installed, ≈2 MB compressed) |
| **Shell over KWin**: `noctalia` + its 3 missing libs | 4 | 15.7 MiB | 46.4 MiB | **17.6 MB** | `plasmashell` only (kept installed) |
| **Full swap**: `umbriel noctalia noctalia-greeter luciole greetd xdg-desktop-portal-umbriel xwayland-satellite` | 20 | 30.2 MiB | 94.6 MiB | **33.6 MB** | the whole 568 MB KDE closure |
| Full swap + a desktop's small tools (`foot grim slurp wl-clipboard cliphist brightnessctl power-profiles-daemon xdg-desktop-portal-gtk`) | 30 | 31.8 MiB | 99.1 MiB | **≈35 MB** | as above |

The four packages the shell-over-KWin shape adds are `noctalia`, `sdbus-cpp`,
`tomlplusplus`, `libical` — everything else (Wayland, EGL, PipeWire, PAM,
polkit, fonts) Plasma already put on the machine. That is why the shell costs
less than the compositor does: Umbriel brings `wlroots0.20`, `libliftoff`,
`seatd`, `wayland-protocols` and `xcb-util-errors` with it.

Cost of the login screen on its own, in the shape that matters: **+9.6 MiB
installed, −5.3 MiB of SDDM, net ≈ +4 MiB installed and +1.4 MB on the medium.**
Too small to be the argument for or against it.

## 5. Question 1 — can Noctalia layer over KWin?

Measured, twice: the protocols KWin actually advertises, and what Noctalia did
with them.

### What KWin 6.8.4 offers (`wayland-info` against the running session)

| Noctalia needs | KWin advertises | Result |
| --- | --- | --- |
| `zwlr_layer_shell_v1` (panels) | yes, v5 | bar, launcher and panels draw |
| workspaces | no `ext-workspace-v1`, but `org_kde_plasma_virtual_desktop_management` v4 | Noctalia has a **`kwin-plasma-vd` backend**; switching works |
| `ext-session-lock-v1` (lock screen) | **absent** (KWin has only `kde_lockscreen_overlay_v1`) | Noctalia's lock screen cannot engage |
| `zwlr_foreign_toplevel_management_v1` (taskbar, dock "running apps") | **absent** | no window list; the taskbar widget and dock cannot enumerate windows |
| output management | no `wlr-output-management`, but `kde_output_management_v2` v22 | Noctalia reports none; resolution/rotation UI is not available |
| gamma control (night light) | absent | night light unavailable |
| idle | `ext_idle_notifier_v1` v2, `org_kde_kwin_idle` | idle/screensaver logic works |
| clipboard | `ext_data_control_manager_v1` (no `wlr-data-control`) | clipboard history works |
| tray | StatusNotifier watcher (Plasma's) | tray items appear |
| notifications | Plasma's `NotificationWatcher` | Noctalia listens on it |

### What it said when it ran (Noctalia v5.7.0, live Plasma session, isolated XDG dirs)

```
[app] shell globals layer-shell=yes ext-workspace=no kde-vd=yes dwl-ipc=no
      session-lock=no gamma-control=no output-management=no output-power=no
[workspace] workspace backend=kwin-plasma-vd
[tray] tray using external StatusNotifierWatcher
[app] listening on KDE Plasma notifications via NotificationWatcher
[upower] battery 78% state=2 (on battery)
[gamma] compositor does not support gamma control        <-- the only warning
```

No crash, no fallback path, no missing-library failure: it started, drew, and
bound what KWin has. That is the answer to "can it layer": **yes for the bar,
launcher, control centre and notifications; no for the lock screen, night light,
monitor configuration and window lists.**

### The consequence nobody should skip

Running Noctalia *next to* `plasmashell` gives two panels, two session menus and
two notification consumers on one screen. So "shell over KWin" is really **KWin
without `plasmashell`**: the compositor, its HDR/VRR/tearing support, its Xwayland
and `xdg-desktop-portal-kde` stay, and the desktop shell — wallpaper, panel,
launcher, notifications, lock — becomes Noctalia's. That keeps the acceptance
criterion's letter (`Type=wayland`, `Desktop=KDE` can still be declared by the
session file) and loses:

- the Plasma lock screen (Noctalia cannot lock on KWin, and `kscreenlocker` is
  part of `plasmashell`'s stack — the worker that ships `kscreenlockerrc` tonight
  would have nothing to draw it),
- System Settings as a coherent place (the KCMs are still installed but the
  application is `systemsettings`, which needs `plasmashell`'s services for
  several pages; the ones that matter — display, network, audio — are exactly the
  ones Noctalia replaces *except* display),
- Plasma's notification history, per-app notification rules, and DnD integration
  with Dolphin,
- a single owner for the tray: with `plasmashell` gone Noctalia has to host the
  StatusNotifier watcher itself. It has the code path ("tray using external
  StatusNotifierWatcher" is the *other* path); whether it takes over cleanly is
  **unverified** — this is the first thing a spike of this shape must check.

## 6. Question 2 — the smallest coherent replacement, and what is lost

The set in §4 (20 packages) is coherent: Umbriel runs the session, Noctalia is
the shell, Luciole is the file manager *and* the file-chooser portal, greetd +
Noctalia Greeter is the login screen, `xwayland-satellite` keeps X11 apps
working. Add `foot` for a terminal and `grim`/`slurp` for screenshots and it is
still under 35 MB compressed.

What Otter would be giving up, concretely:

| Lost | Detail |
| --- | --- |
| System Settings | no KCM host; Noctalia's control centre covers audio, Bluetooth, brightness, network, power, night light, but **not display configuration** (Umbriel configures outputs from `config.toml`) |
| KDE apps | Dolphin, Kate, Konsole, KRunner, KIO network places (`kio-extras`); Luciole replaces the file manager, `foot` the terminal, **nothing in this set replaces a text editor** |
| Chromium / Slack | file dialogs still work — Luciole ships `org.freedesktop.impl.portal.desktop.luciole` with `FileChooser`; screen share and screenshots come from the Umbriel portal; notifications and tray from Noctalia (tray host unverified, see §5). Global menu was already off by design (`docs/desktop-identity.md`) |
| Accessibility | KDE's `kaccess` (sticky keys, bounce keys, slow keys), KWin's zoom, and the AT-SPI path Plasma provides. A native shell has no equivalent; Orca is not installed today either, so this is a *regression against Plasma's defaults*, not against what the image ships |
| Lock/screensaver | Umbriel implements session locking (1.0.0 release notes), so this one is replaced, not lost — but it is the newest code in the stack |
| Printing, KDE Connect, bluedevil | already absent today (`docs/client-desktop.md` lists them as one command away); under Umbriel they stay absent |

Kept in every shape: PipeWire + WirePlumber, NetworkManager, Mesa + Vulkan,
device firmware, Tailscale, Capy Dock, `otter-client`, `otter-update`.

## 7. Question 3 — greetd + Noctalia Greeter instead of SDDM

**Safe**, and the smallest of the three changes. What it is:

- `noctalia-greeter-session` starts a **bundled `wlroots0.20` compositor** and the
  greeter UI inside it; it is not a general-purpose compositor and does not need
  SDDM, X11 or a second login manager.
- Configuration is six lines of `/etc/greetd/config.toml` (the package ships
  `noctalia-greeter-print-greetd-config` that prints exactly that block), plus
  optional `/var/lib/noctalia-greeter/greeter.toml` for defaults.
- The session list is read from `/usr/share/wayland-sessions` — Plasma's session
  and, later, Umbriel's would both appear, so the picker is real.
- It remembers the last session (`sync.toml [session].last`), and
  `[user].default` / `[session].default` pin a starting point.

| Requirement | How it is met |
| --- | --- |
| **Autologin** | greetd's `[initial_session]` (`command`, `user`) starts a session without the greeter, exactly as SDDM's `Autologin` does. It bypasses the greeter entirely, so it is a policy choice, not a greeter feature |
| **Fingerprint (CHA-167)** | CHA-167 is `fprintd` + `pam_fprintd` for **sudo**, so the display manager does not touch it. At the login screen the greeter supports it through PAM: `[auth].allow_empty_password` lets an empty submission start `fprintd` (documented: it does **not** make password and fingerprint run in parallel). The stock `pam.d/greetd` needs `pam_fprintd` added in the same place SDDM would |
| **Session picker** | yes, plus remembered last session and a pinned default |
| **Boot to GUI** | `greetd.service` carries `Alias=display-manager.service` and is enabled in place of `sddm.service`; `graphical.target` is unchanged |
| **Rollback** | `systemctl disable --now greetd; systemctl enable --now sddm` — both packages can stay installed |

Risks worth naming: greetd runs the greeter as the `greeter` user, so the
appearance sync path (Otter wallpaper/palette on the login screen) wants
`polkit` and `noctalia` present; VT switching and multi-monitor pins are
greeter configuration (`[output].*`); and an upgrade of `wlroots0.20` or the
greeter can change the login screen without any Otter change — the same class of
risk `otter-branding` avoids by owning its SDDM theme.

## 8. Question 4 — maturity, stated plainly

| Project | Created | Releases | Stars | Open issues |
| --- | --- | --- | --- | --- |
| Noctalia | 2025-07 | v5.4.1 → v5.5.0 → v5.6.0 → v5.7.0, roughly every 1–3 weeks | 12.5k | 647 |
| Umbriel | **2026-08-02** | **v1.0.0 published 2026-12-08** (today) | 2.2k | 256 |
| Luciole | **2026-10-29** | v1.0.0 (2026-12-03), v1.1.0 (today) | 1.7k | 113 |
| Noctalia Greeter | 2026-05 | v1.7.2 (2026-12-02) | 721 | 59 |

What a user hits in the first week, in the full-swap shape:

- **No display settings.** Resolution, rotation and scaling are a TOML file;
  there is no GUI. On a laptop that docks, that is felt on day one.
- **Half of System Settings is a search away from nothing**: the KCMs are gone or
  orphaned. Network/audio/Bluetooth/power move into the control centre, which is
  a different mental model and its own set of open issues.
- **The taskbar is new code.** Umbriel is four months old; the release notes for
  1.0.0 are a feature list, not a stability claim. X11 apps need
  `xwayland-satellite` or `xorg-xwayland`; screen sharing depends on the Umbriel
  portal, which is a third package to keep in step.
- **Luciole is explicitly "still in development"** in its own documentation. It
  is pleasant and fast; it is not seven years of Dolphin.
- **Noctalia v5 is a rewrite** — v4 settings do not migrate, the plugin catalog
  (Luau) is young, and 647 open issues is a lot of surface for a shell that owns
  notifications, tray, wallpaper, lock and launcher at once.

Maintenance cost for Otter, honestly: the *packaging* is the distributions'
problem (these are Arch/CachyOS packages, not AUR), so we would carry config and
integration, not source. The recurring work is: a greeter config and its
appearance sync, a session file, a portal dependency that changes with the
compositor, and a client-desktop doc that stops being true. The expensive part
is not code — it is that every one of these four projects can change the
client's most visible surfaces (login, bar, lock) in a package upgrade we do not
gate.

## 9. The spike: what was built, and where the boot stopped

**The greeter was never booted. `spike/noctalia-greeter/switch.sh` has never been
run on a real machine.** That is the headline of this section, and the next
thread should treat the script as a reviewed draft, not a tested one.

What *was* proved, in QEMU/KVM from the CI ISO (`otter-2026.12.08-x86_64.iso`,
`41ac2cef…`, run 48180682078, main `9d1746b`), driving the guest over the serial
console and photographing it through QEMU's QMP `screendump`:

- the client role installs from that ISO in **240 s**, 486 packages, and the
  disk boots to SDDM;
- SDDM's login screen is the stock Breeze theme on that ISO (pre-#122), i.e. the
  screen the complaint was about;
- the account, its password and the login work: logging in at SDDM lands in a
  Plasma Wayland session with **`otter-branding` applied** — the Otter panel,
  the rotating fine-art wallpaper;
- the Plasma lock screen (`Meta+L`) engages.

Three of those screenshots existed and **do not survive**: they were written to
the spike VM's disk on `otter-client`, which was wiped for the encrypted
reinstall before they were copied into the drive. Treat them as evidence that
was seen and described, not as artefacts.

The boot of the greeter stalled on two host-side failures, neither of which is
Noctalia:

1. **In the live ISO**, `pacman -Sy` fails: the image ships
   `cachyos.db.sig` at **0 bytes**, and after populating the keyring a re-sync
   then fails with `Failure writing output to destination` — the live overlay
   runs out of space while writing the databases. Installing `mesa greetd
   noctalia-greeter` into the live environment therefore never got far enough to
   start `greetd`.
2. **On the installed client**, `sudo` rejected the correct password while `su`
   and SDDM accepted the same password in the same session. Most likely cause is
   a `pam_faillock` lockout from three earlier mistyped entries at the same
   prompt (which then rejects the right password too); a real PAM defect in
   `otter-installer`'s account creation is the other possibility. Unresolved —
   the next thread should run `faillock --user otter` and `pacman -Q sudo` on an
   installed client before believing either.

Finishing it is therefore small and entirely host-side: either fix the two
network/ISO defects below and install the greeter on a client over a working
link, or try the same with `su` instead of `sudo` on an installed machine. The
package set, the six-line config and the rollback are all ready in
`spike/noctalia-greeter/`.

### Defects this spike ran into (all filed)

1. **`otter-wifi status --quiet` does not exist.** `lib/network.sh`
   `network_in_live_env` runs `otter-wifi status --quiet`; the binary answers
   `otter-wifi: unknown argument '--quiet'` and exits 1, so **every** install
   takes the "no link" path. Verified in the live ISO. A one-argument fix, but
   until it lands the installer asks for Wi-Fi on every machine.
2. **That check only looks for a *wireless* device** (`nmcli … awk '$2 == "wifi"'`),
   so a wired-only machine is told "this machine has no wired network" even with
   a default route and working DNS — and `otter-wifi connect` cannot bring up a
   link because there is no radio. A desktop with ethernet cannot install at
   all. The unit test stubs `otter-wifi`, which is why it never saw this. A
   sibling thread hit the same wall installing tonight, which is what makes this
   a release blocker rather than one VM's bad luck.
3. **The CI ISO ships an empty `cachyos.db.sig`**, and its live overlay runs out
   of space while re-syncing. An image that cannot install a package is a
   release blocker.

The spike shimmed 1 and 2 in the live environment only
(`/usr/local/bin/otter-wifi` mapping `status --quiet` to `status`, plus one
`mac80211_hwsim` radio so the wireless-device test passes on a wired link). The
run log says so; nothing on an installed disk was patched.

Screenshots belong in `renders/AGEN-53/` in the captain drive — **that directory
is empty because the images died with the disk**, and the lesson is recorded in
the crew rules: copy renders out as they are taken, not at the end.


## 10. Recommendation

1. **Ship no session change now.** `bd39b46` (otter#122) already selects the SDDM
   theme, the lock screen and the look-and-feel — that was CHA-164, and it costs
   kilobytes. The login screen is themed as of tonight; the DM question is now
   about identity with the family, not about an unthemed screen.
2. **Fix the two live-image network defects above** (a one-line call and a
   wired-or-wireless check). They block installs today and they are not
   Noctalia's problem.
3. **When Charlie wants the family, take the greeter first.** +9.6 MiB, no
   session change, reversible with two systemctl commands, and it is the only one
   of the three that is finished code today (greeter v1.7.2, four months of
   releases, packaged in `extra`).
4. **Shell-over-KWin only as an explicit "KWin without plasmashell" spike**, and
   only after checking one thing this paper could not: that Noctalia hosts the
   StatusNotifier watcher when `plasmashell` is not there. If it does not, the
   shape costs a tray.
5. **Revisit the full swap when Umbriel has a year on it.** At 33.6 MB against
   568 MB the size argument is already won many times over; the cost is the
   settings and app-integration surface, and that gets cheaper for Otter with
   every Umbriel release, not more expensive.
