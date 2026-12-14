# The client desktop: KDE Plasma in the Otter client image

The client role installs a working desktop. The server role does not: its target
stays on `multi-user.target` with no display manager. Both come from the same
ISO and the same installer; the role is the only switch.

This page is the practical half. The design decisions are in
[`client-role.md`](design/client-role.md) and the v0.2 plan's S5; the package
list is
[`pkg/otter-installer/files/desktop.packages`](../pkg/otter-installer/files/desktop.packages),
which is data so CI can resolve it against the same repos the install uses.

## What the client role installs

| Piece | What it is |
| --- | --- |
| **KDE Plasma on Wayland** | `plasma-desktop`, `plasma-workspace`, `kwin`; the Wayland session is selected by default |
| **SDDM** | the display manager, enabled on the client only; it starts the session at boot |
| **Konsole, Luciole, Kate** | a terminal, a file manager, a text editor |
| **NetworkManager + plasma-nm** | the client's network stack; the Plasma applet and settings page drive the same daemon |
| **PipeWire + WirePlumber** | audio, with the PulseAudio and ALSA compatibility layers |
| **Mesa, vulkan-radeon, vulkan-intel** | the graphics stack: Mesa's drivers plus hardware Vulkan for AMD and Intel |
| **Device firmware** | `linux-firmware-intel`/`-nvidia`/`-amdgpu`/`-atheros`/`-broadcom`/`-mediatek`/`-realtek`/`-other`, `sof-firmware`, `wireless-regdb` and `bluez`/`bluez-utils`: the blobs the kernel loads for Wi-Fi, graphics, Intel SOF audio and Bluetooth, from `files/client-firmware.packages`; see [install.md](install.md#device-firmware-client-role) |
| **xdg-desktop-portal-kde** | the portal desktop applications use for file pickers, screen sharing and notifications |
| **Noto + DejaVu fonts** | Latin text and the emoji font Plasma pulls in; `pacman -S noto-fonts-cjk` adds CJK |
| **otter-branding** | the Otter global theme, panel layout and splash, the SDDM screen, and the rotating public-domain wallpaper set; it applies once at first login and never overwrites later changes |
| **otter-launcher** | the command palette (Vicinae, Otter theme). Super and the panel mark open it; Kickoff stays installed. Applies once at first login, after branding. Its Power Management group offers power off, reboot, log out, lock and suspend — and hibernate only where logind says the machine can |

Everything comes from the network mirrors the base system already installs
from, so the live ISO stays at its ~567 MB. The client's installed system grows
by roughly 1 GB of desktop plus ~469 MiB of device firmware; the server's does
not grow at all.

Deliberately absent, and one command away each: a browser and chat clients (the
app picker, `otter-apps`, owns those), CUPS and `print-manager` printing, and
the KDE Bluetooth applet (`bluedevil`) - `bluez` and `bluez-utils` are
installed and `bluetooth.service` is enabled, so a client pairs from a console
with `bluetoothctl` today and from the panel once `bluedevil` is in the
desktop list.

## The file manager is Luciole

Folders open in **Luciole** (`extra/luciole`, MIT), a native Wayland file
manager with no Qt or KIO behind it. Dolphin is not installed: nothing in
Plasma requires it, and `kio-extras` stays because the KDE applications that
are here (Kate, the settings pages) still use KIO.

The handler is explicit rather than "whichever desktop file advertises
`inode/directory`": `/etc/xdg/mimeapps.list`, shipped by `otter-branding`,
names `dev.noctalia.luciole.desktop` for folders and for the archive formats
Luciole browses. A person's own `~/.config/mimeapps.list` wins over it, which
is what `xdg-mime default` and System Settings → Applications → File
Associations write.

Three consequences worth knowing:

- **Open and Save dialogs are unchanged.** They come from
  `xdg-desktop-portal-kde`, which draws its own KIO-based chooser and never
  needed Dolphin. Luciole also ships a FileChooser portal backend
  (`/usr/share/xdg-desktop-portal/portals/luciole.portal`); it is installed but
  not selected, because KDE's portal claims every interface with `UseIn=KDE`,
  file chooser included. Selecting it means a `portals.conf` entry and
  replacing the chooser for *every* application, not just the file manager's.
- **"Show in folder" still works.** That path is the
  `org.freedesktop.FileManager1` D-Bus name, which Dolphin provided and Luciole
  provides now (`dev.noctalia.luciole.FileManager1.service`).
- **There is no `Meta+E`.** Dolphin's desktop file carried
  `X-KDE-Shortcuts=Meta+E`; Luciole's carries nothing, so the key does nothing
  on a client. Open Luciole from the launcher, or bind it in System Settings →
  Shortcuts.

## The greeter is X11, the session is Wayland

SDDM's default and stable greeter runs on X11, which is why `sddm` brings
`xorg-server` with it. The session it logs you into is Plasma on Wayland, which
is the desktop that matters here. SDDM's Wayland greeter is marked experimental
upstream and needs a second compositor for the login screen alone; this image
does not take that risk for the screen in front of the login box.

SDDM is configured in `/etc/sddm.conf.d/10-otter.conf` (`DisplayServer=x11`).
`/var/lib/sddm/state.conf` preselects `plasma.desktop` (the Wayland session), so
a fresh machine does not fall into the X11 session on its second boot.

## From the login screen to a joined client

1. The machine boots to SDDM. Log in as the admin account the installer created.
2. Plasma starts. Open **Konsole** from the launcher.
3. Join the tailnet. One command:

   ```sh
   sudo otter-client join <key>       # the join-token unit (S1); on an image built before it:
   sudo tailscale up --authkey=<key> --hostname=<this-machine> --advertise-tags=tag:raft-client
   ```

   The installer asks for this key during the install and joins then, so a
   normally installed client is already joined; this is the path when the
   install was completed without a tailnet (the installer offers that when the
   join fails) or for a machine installed before the key existed.
4. Check it:

   ```sh
   tailscale status        # this machine, by name, on the tailnet
   otter-client find       # servers carrying tag:raft-server
   otter-client ssh        # a bounded session on the first one that is up
   ```

The desktop itself needs no configuration: `otter-client find` and
`otter-client ssh` run from Konsole as they do from a text console, and
`/etc/ssh/ssh_config.d/50-otter.conf` bounds ssh for every application.

## When SDDM does not start

The failure is visible, not silent: the machine boots to a text login on
`tty1` instead of the greeter. Get a console:

- `Ctrl+Alt+F2` if the screen is stuck on a black or flickering greeter; or
- the text login you already have.

Log in as the admin account and work through this in order:

```sh
systemctl status sddm            # failed, or inactive because it never started
journalctl -u sddm -b --no-pager # the reason: a missing driver, a config typo, no /dev/dri
sudo systemctl start sddm        # try it by hand; the error is now on this console
systemctl get-default            # must be graphical.target
ls /usr/share/wayland-sessions   # plasma.desktop must be there
```

`otter-status` is the one-command version of this once the status unit (S4)
lands; on an image without it, `otter-client doctor` answers the client half
(the tailnet and the server path), and the commands above answer the display
half. Nothing in the desktop is load-bearing for the client's job: from a text
console the machine still finds servers and opens its bounded session.

If you need a working session without SDDM at all, log in on `tty1` and run
`startplasma-wayland` — it starts Plasma on the first free virtual terminal,
owned by your logged-in session.

## Hyprland, if you want the omarchy feel

Hyprland is **documented, not maintained by us**. Otter ships no Hyprland
configuration, no keybindings, no status bar and no session file of its own; you
install it and bring your own configuration, exactly as on any other Arch
machine. It will not be the default, and the desktop's support story stays
Plasma.

```sh
sudo pacman -S hyprland kitty waybar   # or your own choices
```

Then log out, and at SDDM choose **Hyprland** from the session menu (the
package ships `/usr/share/wayland-sessions/hyprland.desktop`; SDDM reads it on
its own). Your configuration lives in `~/.config/hypr/hyprland.conf`; Hyprland
creates a starter file on first run, and the upstream wiki is the reference. To
go back, pick **Plasma** in the same menu; the preselected default is unchanged.

Anything Hyprland-specific you configure - portals, screen sharing, the
screenshot tool, the bar - is yours. `xdg-desktop-portal-kde` is installed and
works under Hyprland for file pickers; screen sharing needs a portal Hyprland
supports, which is `xdg-desktop-portal-hyprland`, a package you add yourself.

## The bolt-on path: your own Arch or CachyOS machine

The cheapest daily driver is the desktop you already run. You do not need the
Otter ISO to be an Otter client:

1. Keep the desktop you have - KDE, Hyprland, anything. Otter does not touch it.
2. Install the client package. Until the v0.2 hosted repository exists, it is
   the `otter-client` package in the ISO's own repo: on an Otter machine it is
   already installed; otherwise take `otter-client-*.pkg.tar.zst` from
   `/usr/share/otter/repo` on any Otter ISO and `pacman -U` it.
3. Join and check, from any terminal:

   ```sh
   sudo otter-client join <key>    # the join-token unit (S1)
   otter-client find
   otter-client ssh
   ```

The role is the same one the installer writes: `OTTER_ROLE=client` in
`/etc/otter/host.conf`, the tailnet name, and `OTTER_RAFT_SERVERS_TAG`. If you
are installing by hand rather than through the installer, create that file with
those three values (see [`design/client-role.md`](design/client-role.md)) and
`/etc/ssh/ssh_config.d/50-otter.conf` arrives with the package.

## What a virtual machine cannot prove

The desktop was proved in a KVM guest: the session starts, PipeWire and
WirePlumber run with a sink, the graphics stack renders through Mesa, and
NetworkManager reports the connection the Plasma applet shows. Two things are
hardware questions by construction and stay unverified here:

- **Suspend/resume.** A VM has no real S3; `powerdevil` is installed and logind
  handles the lid and suspend keys, but only a laptop can prove resume.
- **Audio output.** PipeWire plays to a sink in the guest; whether sound leaves
  the machine depends on the hardware's codec, which QEMU does not emulate
  faithfully.
- **Wi-Fi and GPU acceleration.** The firmware a real card loads can be proved
  present in the guest (see [install.md](install.md#device-firmware-client-role)),
  but a VM has no radio and no vendor GPU: association, channels, throughput and
  clocks are hardware questions.
