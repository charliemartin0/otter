# The desktop identity

The package that makes a fresh Otter client look finished: a graphite UI, one
copper accent, and rotating public-domain fine art behind everything. It ships
as `pkg/otter-branding`, is built on Breeze rather than in front of it, and is
applied **once** at first login so it is a default rather than a trap.

The reasoning — palette, type, the mark, why Breeze, what the museums allow — is
in [docs/design/desktop-identity.md](design/desktop-identity.md).

## What ships

| Path | What it is |
| --- | --- |
| `/usr/share/plasma/look-and-feel/org.otter.desktop/` | the global theme: defaults, the panel layout, the splash |
| `/usr/share/color-schemes/Otter.colors`, `Otter-Light.colors` | the palette, dark and light |
| `/usr/share/wallpapers/Otter/` | 26 public-domain works and their credits |
| `/usr/share/backgrounds/otter` | the folder the slideshow reads (a symlink into the package above) |
| `/usr/share/sddm/themes/otter/` + `/etc/sddm.conf.d/10-otter.conf` | the login screen |
| `/etc/fish/config.fish` | the shell: fish, with the oh-my-posh **1_shell** prompt |
| `/etc/xdg/kitty/kitty.conf` | the terminal: kitty, JetBrains Mono, a hair of transparency |
| `/usr/share/otter/brand/` | the raft mark and the wordmark, SVG and PNG |
| `/usr/bin/otter-branding` | `apply`, `status`, the apply-once logic |
| `/etc/xdg/autostart/otter-branding.desktop` | runs `apply` at every login, a no-op after the first |
| `/usr/share/doc/otter-branding/README.md` | this file, on the machine |

## Applied once, then never again

`plasma-apply-lookandfeel` overwrites the person's panel layout, wallpaper and
fonts, so it must not run every login. `otter-branding apply` runs it once and
writes `~/.config/otter/branding.stamp`:

```
$ otter-branding apply
already applied (version 0.1.0, /home/you/.config/otter/branding.stamp)
```

A package upgrade does **not** re-apply the theme: the person's changes since
first login are theirs. To take a new package's defaults deliberately:

```sh
otter-branding apply --force
```

`otter-branding status` prints the stamp and what the **running session**
actually reports (`LookAndFeelPackage`, `ColorScheme`, `font`, `fixed`, icons,
Plasma style, and the default terminal) read back with `kreadconfig6` — not
what the package intends.

## Going back to plain Breeze

Everything here is normal Plasma configuration, so there is no reset script to
learn. Either:

- **System Settings → Colours & Themes → Global Theme → Breeze**, which returns
  the palette, icons, style, splash and layout together, and then
  **Desktop & Wallpaper** for the image, or
- the four commands, if you would rather be explicit:

```sh
plasma-apply-lookandfeel -a org.kde.breeze.desktop
plasma-apply-colorscheme BreezeDark
plasma-apply-desktoptheme default
plasma-apply-wallpaperimage /usr/share/wallpapers/Next/contents/images/5120x2880.png
```

The login screen is a system setting: pick **Breeze** in
**System Settings → Login Screen (SDDM)**, or delete
`/etc/sddm.conf.d/10-otter.conf`.

## Pointing the slideshow at your own folder

The wallpaper is Plasma's own slideshow plugin, so this is one setting, no code:

- **Desktop & Wallpaper → Otter →** choose **Add…** next to *Folders* and pick
  any folder of images. Your folder replaces the shipped one for that screen.
- or one line, then a session restart:

```sh
kwriteconfig6 --file plasma-org.kde.plasma.desktop-appletsrc \
  --group Containments --group 1 --group Wallpaper --group org.kde.slideshow --group General \
  --key SlidePaths "$HOME/Pictures/art"
```

The shipped rotation is **60 minutes**, **random order**, cropped to fill. To
change the interval search for *Change every* in the same wallpaper panel; the
`SlideInterval` key is in **seconds** (3600).

## Adding a brand colour

The palette lives in two files and nowhere else:

1. `/usr/share/color-schemes/Otter.colors` — every group has `DecorationFocus`,
   `DecorationHover`, `ForegroundLink` and `ForegroundActive` set to copper
   `201,138,94`. Change those four keys in each group to your colour (decimal
   RGB, as shown).
2. `/usr/share/otter/brand/otter-mark.svg` and `otter-mark-ink.svg` — the fill
   value `#C98A5E`, if you want the mark to move with the accent.

Then `plasma-apply-colorscheme Otter` to see it without logging out, and
`cd pkg/otter-branding && python3 tools/brand.py --png` to re-render the mark.
The splash and the login card's focus ring take their colour from the same
value; they are two literal `#C98A5E`s in `Splash.qml` and
`Main.qml`/`Field.qml`. The terminal is no longer part of the identity: kitty
keeps its own colours and the prompt is oh-my-posh's, not a palette this
package ships.

## Where the artwork came from

`/usr/share/wallpapers/Otter/credits.md` lists every file with its title,
artist, date, collection link and licence; a build check asserts the table and
the directory agree one for one. The curation tooling lives in
`pkg/otter-branding/tools/curate/` and is reproducible against the museums'
APIs (the Met's Open Access API and Wikimedia Commons — the Art Institute's
IIIF refuses anonymous clients, which is documented in the design note).

Curation note: crop-to-fill is right for a landscape set, but portrait works
lose their heads at 16:10, so the set is landscape-only and a build check
refuses a portrait file.
