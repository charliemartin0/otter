# The desktop identity (design)

GitHub #46, milestone v0.2, shift S5. This is the reasoning behind
`pkg/otter-branding`: the package that makes a fresh client look finished
instead of looking like a fresh install, and how it is judged — from
screenshots, not from prose.

## The central decision: the art carries the colour

A big accent colour and a gradient wallpaper fight rotating fine art. The
desktop has to look correct next to a Vermeer and next to a Kandinsky.

So the UI is **neutral graphite, almost monochrome**, and the brand lives in
typography, restraint, and one copper accent used sparingly — focus rings,
selection outlines, the terminal cursor, the launcher mark. Never a large fill.
When the wallpaper changes, nothing clashes, because the UI asserts no hue of
its own.

## Palette

Dark (`Otter.colors`), with a light variant (`Otter-Light.colors`) shipped
alongside for anyone who prefers it:

| Role | Hex | Use |
| --- | --- | --- |
| Window bg | `#14181B` | window background |
| View bg | `#101417` | lists, terminal-adjacent surfaces |
| Alternate | `#1A1F23` | alternating rows |
| Button | `#1D2429` | buttons, inactive tabs |
| Text | `#E9ECEE` | primary |
| Dim text | `#9AA6AD` | secondary |
| Inactive text | `#79858C` | disabled |
| Border / separator | `#232B31` | 1px lines, panel outline |
| Selection | `#2A343B` | row selection fill |
| **Accent (Otter copper)** | `#C98A5E` | focus ring, active tab underline, cursor, selection outline |
| Positive | `#7EA98A` | success |
| Neutral | `#CDB37E` | warning |
| Negative | `#C4796F` | error |

Copper, not teal: an otter is riverbank and fur, and warm metal reads quiet and
expensive next to oil paintings, where teal-on-dark reads "developer tool
cliché". The palette is deliberately low-saturation so the artwork supplies the
vivid colour.

## Type

- UI: **Inter** 10pt (`inter-font`), semibold for headers.
- Fixed width: **JetBrains Mono** (`ttf-jetbrains-mono`), the terminal's font.
- Wordmark: lowercase `otter` in Inter SemiBold, -2% tracking, shipped as
  outlines so no viewer needs the font. Lowercase because the product is a
  companion, not a corporation.

## The mark

No illustration, no mascot. **The raft**: three horizontal rounded strokes,
100 / 78 / 56 percent width, stacked with even gaps, one colour, on transparent.
It reads as a platform on water, it is the name of the layer that holds the
machines, and it survives at 16px. `tools/brand.py` draws it; the SVG is the
source of truth and the PNGs are checked in for the splash, the launcher and the
login screen.

## Breeze, recoloured — not replaced

| Layer | Choice | Why |
| --- | --- | --- |
| Window decoration, Plasma style, icons | **Breeze**, recoloured by our colour scheme | Keeps contrast rules and accessibility intact. Klassy and Kvantum are AUR-only and pinned to Plasma minors: exactly the dependency this package must not have. |
| Global theme | our own `org.otter.desktop` look-and-feel | Store themes break across Plasma minors because they patch internals and ship pinned SVGs. |
| SDDM | our own QML theme (~250 lines) | Taking someone else's theme means running their code at the login screen. |
| Splash | our own QML | Same reason, and it is 80 lines. |

We recolour Breeze's SVGs through the palette; we never patch them. That is
what makes a Plasma minor upgrade a non-event for this package.

## Layout: one bar, nothing else

A floating 40px panel at the top, `lengthMode: fit` so it reads as a bar rather
than a strip of wallpaper: launcher (mark only) · icons-only task manager ·
spacer · system tray · digital clock (time only; date on hover). No desktop
icons, no widgets, no global menu by default — the global menu degrades badly
on Electron and Chromium apps, which is exactly what this desktop runs.

## Wallpaper: rotating fine art

- **26 works**, public domain or CC0, all landscape, at most 2560x1600, JPEG
  quality 88, about 10 MB in total, from the Met's Open Access API and
  Wikimedia Commons' PD files. Every file has a row in
  `/usr/share/wallpapers/Otter/credits.md` with title, artist, date, collection
  link and licence, and a build check asserts the credits and the directory
  agree one for one.
- Curation is tonal on purpose: water, rivers, night, harbours and quiet
  landscapes. High-chroma poster art fights a graphite UI, so it is not in the
  set, and neither is a portrait-orientation work: crop-to-fill at 16:10 cuts
  its head off.
- Rotation: Plasma's `org.kde.slideshow` plugin, `SlideInterval` 3600 seconds
  (the key is in seconds — verified against the plugin's `config/main.xml`),
  `SlideshowMode` 0 (random), `FillMode` 2 (crop).
- **No native dimming.** Plasma 6.8's image/slideshow plugins expose
  `Color`, `Blur`, `FillMode`, `DynamicMode` and no brightness control, so the
  shipped files carry an **8% corner vignette** (inside the 10% budget) and the
  letterbox colour is the palette's view background. A bright painting
  therefore never swallows white panel text at the edges.
- A quiet alternative ships too: `#101417` as a plain colour, one click away.

### What the sources actually allow (2026-12-07)

- **The Met**: `/public/collection/v1/search` was **retired on 2026-10-01**;
  enumeration is `/public/collection/v1.1/search` with `limit`/`offset`. Object
  records are still `/public/collection/v1/objects/<id>`. The API starts
  answering **403 for the whole client** after a burst of roughly a thousand
  object lookups, so the tool that built this set caches every response on disk
  and spaces requests half a second apart.
- **The Art Institute of Chicago**: the search API is open, but the IIIF image
  endpoint refuses anonymous requests — `403 Request blocked by IIIF allowlist
  policy` — so its works could not be shipped without registering a client. The
  tooling documents it and does not use it.
- **Wikimedia Commons**: the MediaWiki API serves PD files with
  `extmetadata`, no key. Used as the supplement for works the Met does not hold.

## Login, boot, terminal

- **SDDM**: full-bleed artwork from the shipped set, 45% black scrim, one 360px
  card, round avatar, Inter, copper focus ring, clock top-centre. If no last
  user is recorded (a fresh install), the card also asks for a user name
  instead of presenting a password box for nobody.
- **Splash**: graphite, the raft mark, one thin copper progress line.
- **kitty**: JetBrains Mono 11pt, 0.98 opacity, no window-close question. The
  ANSI palette is kitty's own; the prompt is oh-my-posh's `1_shell`, so the
  terminal is the one surface whose colours this package does not derive from
  the brand.
- **GTK / Electron / Chromium**: `breeze-gtk` plus `kde-gtk-config`, so Slack,
  Helium and the Capy AppImage are themed like everything else instead of being
  grey rectangles. This is the detail that separates "riced" from "finished".

## Applied once, never again

`plasma-apply-lookandfeel` overwrites the user's own settings: panel layout,
wallpaper, fonts. So it runs **once**, from an autostart entry, and
`otter-branding apply` writes `~/.config/otter/branding.stamp`. After that it is
a no-op — a package upgrade does not re-apply it either, because that would
throw away whatever the person has set since. `--force` is the escape hatch, and
switching back to plain Breeze is a normal System Settings operation, documented
in `docs/desktop-identity.md`.
