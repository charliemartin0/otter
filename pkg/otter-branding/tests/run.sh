#!/usr/bin/env bash
# What every build of otter-branding proves before the package exists.
#
# This package is mostly data, so the checks are about the data claiming the
# truth: the artwork set matches its credits one for one, every credit names a
# licence and a source link, every JSON/XML file parses, the QML and the layout
# template are structurally sane, the background lists agree with the images on
# disk, and the CLI is a valid bash script.
#
# No network, no display, no root: this runs inside makepkg's check().
set -euo pipefail

startdir=${startdir:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}
cd -- "$startdir"

fail=0
ok() { printf 'ok   %s\n' "$*"; }
bad() {
    printf 'FAIL %s\n' "$*" >&2
    fail=1
}

echo "== cli"
bash -n otter-branding && ok "otter-branding parses" || bad "otter-branding has a syntax error"
grep -q 'readonly look_and_feel=org.otter.desktop' otter-branding &&
    ok "the CLI names the shipped theme" || bad "the CLI does not name org.otter.desktop"
# The apply step must be a no-op after the stamp exists: that is the whole
# contract, so the stamp check is asserted rather than assumed.
grep -q 'stamped_version' otter-branding &&
    grep -q 'already applied' otter-branding &&
    ok "apply is stamped and idempotent" || bad "apply does not consult a stamp file"
# The apply path must not depend on a Qt display: plasma-apply-lookandfeel
# aborts (exit 134) from an autostart on a busy boot, which is why the keys are
# written directly and only the layout goes through D-Bus.
grep -qE '^[^#]*plasma-apply-lookandfeel' otter-branding &&
    bad "apply still calls plasma-apply-lookandfeel" || ok "apply does not need a display"
grep -q 'evaluateScript' otter-branding &&
    ok "the layout is pushed through plasmashell" || bad "apply never applies the panel layout"
grep -q 'kwriteconfig6' otter-branding &&
    ok "the config keys are written with kwriteconfig6" || bad "apply does not write config keys"
grep -q -- '--notify' otter-branding &&
    ok "config writes notify a running session" || bad "kwriteconfig6 is missing --notify"
grep -q 'ensure_notification_config' otter-branding &&
    grep -q 'ensure_notification_style' otter-branding &&
    grep -q 'org.otter.desktop.notifications' otter-branding &&
    ok "notification position and style are applied even when the stamp exists" ||
    bad "apply does not keep notification position and style on a stamped upgrade"
# The terminal moved from Konsole to kitty: a profile written into konsolerc
# would now configure a program the image no longer installs.
grep -q 'konsolerc' otter-branding &&
    bad "the CLI still writes konsolerc: konsole is not in the image" ||
    ok "the CLI writes no Konsole profile"
grep -q "group General --key TerminalApplication" otter-branding &&
    ok "status reads the terminal back from kdeglobals" ||
    bad "status does not report the default terminal"

echo "== theme files"
for path in \
    files/look-and-feel/org.otter.desktop/metadata.json \
    files/look-and-feel/org.otter.desktop/contents/defaults \
    files/look-and-feel/org.otter.desktop/contents/layouts/org.otter.desktop.js \
    files/look-and-feel/org.otter.desktop/contents/splash/Splash.qml \
    files/look-and-feel/org.otter.desktop/contents/notifications/NotificationStyle.qml \
    files/plasmoids/org.otter.desktop.notifications/metadata.json \
    files/plasmoids/org.otter.desktop.notifications/contents/ui/main.qml \
    files/plasmoids/org.otter.desktop.notifications/contents/ui/NotificationStyle.qml \
    files/look-and-feel/org.otter.desktop/contents/splash/images/otter-mark.png \
    files/color-schemes/Otter.colors \
    files/color-schemes/Otter-Light.colors \
    files/fish/config.fish \
    files/kitty/kitty.conf \
    files/sddm-theme/Main.qml \
    files/sddm-theme/Field.qml \
    files/sddm-theme/backgrounds.js \
    files/sddm-theme/metadata.desktop \
    files/sddm-theme/theme.conf \
    files/sddm.conf.d/20-otter-theme.conf \
    files/xdg/kdeglobals \
    files/xdg/kwinrc \
    files/xdg/kscreenlockerrc \
    files/brand/otter-mark.svg \
    files/brand/otter-wordmark.svg \
    files/xdg/autostart/otter-branding.desktop; do
    [[ -s $path ]] && ok "$path" || bad "$path is missing or empty"
done

python3 - <<'PY' || fail=1
import json, sys, xml.etree.ElementTree as ET
from pathlib import Path

bad = []

def check(cond, msg):
    if not cond:
        bad.append(msg)

for p in Path("files").rglob("*.json"):
    try:
        json.loads(p.read_text())
    except Exception as e:
        bad.append(f"{p}: {e}")

for p in Path("files").rglob("*.svg"):
    try:
        ET.parse(p)
    except Exception as e:
        bad.append(f"{p}: {e}")

lnf = json.loads(Path("files/look-and-feel/org.otter.desktop/metadata.json").read_text())
check(lnf["KPlugin"]["Id"] == "org.otter.desktop", "look-and-feel Id must be org.otter.desktop")
check(lnf.get("KPackageStructure") == "Plasma/LookAndFeel", "KPackageStructure must be Plasma/LookAndFeel")
check("X-Plasma-APIVersion" in lnf["KPlugin"], "the look-and-feel must declare X-Plasma-APIVersion")

def button_lists(text):
    return {
        line.split("=", 1)[0]: line.split("=", 1)[1]
        for line in text.splitlines()
        if line.startswith("ButtonsOn")
    }

def check_buttons(text, label):
    lists = button_lists(text)
    check(lists.get("ButtonsOnRight") == "IAX",
          f"{label} must set ButtonsOnRight=IAX (minimize, maximize, close)")
    check("ButtonsOnLeft" in lists and lists["ButtonsOnLeft"] == "",
          f"{label} must set ButtonsOnLeft empty")
    for key, value in lists.items():
        check("M" not in value, f"{label} must not add a menu button ({key}={value})")

defaults = Path("files/look-and-feel/org.otter.desktop/contents/defaults").read_text()
check("ColorScheme=Otter" in defaults, "defaults must select the Otter colour scheme")
check("Theme=org.otter.desktop" in defaults, "defaults must select the Otter splash")
check("font=Inter" in defaults, "defaults must set Inter for the UI font")
check("fixed=JetBrains Mono" in defaults, "defaults must set JetBrains Mono for the fixed font")
check_buttons(defaults, "look-and-feel defaults")

layout = Path("files/look-and-feel/org.otter.desktop/contents/layouts/org.otter.desktop.js").read_text()
check("org.kde.slideshow" in layout, "the layout must use the slideshow wallpaper plugin")
check("SlideInterval" in layout and "3600" in layout, "the layout must rotate hourly (3600 s)")
check("SlideshowMode\", 0" in layout.replace("writeConfig(", ""), "the layout must ask for random order")
check('SlidePaths", "/usr/share/backgrounds/otter"' in layout,
      "the slideshow must read /usr/share/backgrounds/otter, not a path inside /usr/share/wallpapers")
check('"/usr/share/wallpapers/Otter/contents/images"' not in layout,
      "a SlidePaths under /usr/share/wallpapers enumerates nothing and falls back")
check("panel.height = 40" in layout, "the panel must be 40px")
check("panel.floating = true" in layout, "the panel must float")
check('location = "top"' in layout, "the panel must sit at the top")
for widget in ("kickoff", "icontasks", "systemtray", "digitalclock"):
    check(widget in layout, f"the panel must carry {widget}")

scheme = Path("files/color-schemes/Otter.colors").read_text()
check("ColorScheme=Otter" in scheme, "the colour scheme must name itself Otter")
check("DecorFocus" not in scheme, "typo guard")
check("DecorationFocus=201,138,94" in scheme, "the accent must be Otter copper (201,138,94)")
pkgbuild = Path("PKGBUILD").read_text()
check("/usr/share/backgrounds/otter" in pkgbuild, "the package must ship the backgrounds symlink")
check(scheme.count("[Colors:") == 8, f"expected 8 colour groups, found {scheme.count('[Colors:')}")

light = Path("files/color-schemes/Otter-Light.colors").read_text()
check("ColorScheme=OtterLight" in light, "the light scheme must name itself OtterLight")

sddm = Path("files/sddm.conf.d/20-otter-theme.conf").read_text()
check("Current=otter" in sddm, "the SDDM drop-in must select the otter theme")
check(not Path("files/sddm.conf.d/10-otter.conf").exists(),
      "the package must not ship the file name the installer writes, or one overwrites the other")
check("LookAndFeelPackage=org.otter.desktop" in defaults,
      "the theme's own defaults must select the Otter global theme")

kdeglobals = Path("files/xdg/kdeglobals").read_text()
check("[KDE]" in kdeglobals and "LookAndFeelPackage=org.otter.desktop" in kdeglobals,
      "the system default must select the Otter global theme")
check("[General]" in kdeglobals and "TerminalApplication=kitty" in kdeglobals,
      "the system default must make kitty the terminal")
check("TerminalService=kitty.desktop" in kdeglobals,
      "Plasma launches the terminal by service: TerminalService must name kitty.desktop")
check("TerminalApplication=konsole" not in kdeglobals and "TerminalService=konsole" not in kdeglobals,
      "the system default must not still point at konsole")
check("TerminalApplication=kitty" in defaults and "TerminalService=kitty.desktop" in defaults,
      "the theme's own defaults must set the terminal, or first login never applies it")

fish = Path("files/fish/config.fish").read_text()
check("oh-my-posh init fish" in fish, "the fish config must initialise oh-my-posh")
check("/usr/share/oh-my-posh/themes/1_shell.omp.json" in fish,
      "the fish config must point at the 1_shell theme otter-oh-my-posh installs")
check("status is-interactive" in fish,
      "the prompt must be interactive-only: a script sourcing this file must not pay for it")

kitty = Path("files/kitty/kitty.conf").read_text()
check("font_family JetBrains Mono" in kitty, "kitty must use the fixed font the theme ships")
check(not [l for l in kitty.splitlines() if l.strip().startswith("shell")],
      "kitty.conf must not force a shell: kitty runs the account's login shell")

lock = Path("files/xdg/kscreenlockerrc").read_text()
check("[Greeter]" in lock and "WallpaperPlugin=org.kde.image" in lock,
      "the lock screen must use the image wallpaper plugin")
check("/usr/share/wallpapers/Otter/contents/images/" in lock,
      "the lock screen must use an Otter painting, not Breeze's default")
check("PreviewImage=" in lock, "the lock screen KCM reads PreviewImage for its thumbnail")

kwin = Path("files/xdg/kwinrc").read_text()
check("[Input]" in kwin and "NaturalScroll=true" in kwin,
      "natural scrolling must be the system default")
check_buttons(kwin, "system kwinrc")
check("[Colors:Selection]" in light, "the light scheme needs a selection group")

sddm = Path("files/sddm-theme/Main.qml").read_text()
check("sddm.login(" in sddm, "the login theme must call sddm.login")
check("opacity: 0.45" in sddm, "the login scrim must be 45%")
check("width: 360" in sddm, "the login card must be 360px wide")
check("/usr/share/wallpapers/Otter" not in sddm, "artwork paths belong in backgrounds.js")
check("import \"backgrounds.js\"" in sddm, "the login theme must import the generated artwork list")

meta = Path("files/sddm-theme/metadata.desktop").read_text()
check("QtVersion=6" in meta, "the SDDM theme must declare QtVersion=6 or SDDM runs the Qt5 greeter")
check("Type=sddm-theme" in meta, "the SDDM theme must declare Type=sddm-theme")
check("Theme-API=2.0" in meta, "the SDDM theme must declare Theme-API=2.0")

splash = Path("files/look-and-feel/org.otter.desktop/contents/splash/Splash.qml").read_text()
check("property int stage" in splash, "the splash must consume the stage property")
check("#C98A5E" in splash, "the splash progress line must be copper")
check("#101417" in splash, "the splash background must be the view colour")

if bad:
    print("\n".join("FAIL " + b for b in bad), file=sys.stderr)
    sys.exit(1)
print("ok   JSON, SVG, defaults, layout, schemes, QML")
PY

echo "== notifications"
# Plasma 6.8.4 compiles the popup into the applet plugin. The component names
# the qrc it was written against. When that plugin is installed, the path has
# to still be in it: a Plasma minor that drops the file must fail here rather
# than ship a popup this package can no longer restyle. The ISO builder does
# not install plasma-workspace (see the PKGBUILD), so the live check runs only
# where the plugin is present.
python3 - <<'PY' || fail=1
from pathlib import Path
import sys

bad = []
def check(cond, msg):
    if not cond:
        bad.append(msg)

style = Path("files/look-and-feel/org.otter.desktop/contents/notifications/NotificationStyle.qml").read_text()
bundled = Path("files/plasmoids/org.otter.desktop.notifications/contents/ui/NotificationStyle.qml").read_text()
check(style == bundled, "the look-and-feel component and the plasmoid fallback must be the same file")
check('plasmaPin: "6.8.4"' in style, "the component must pin plasma-workspace 6.8.4")
popup = ":/qt/qml/plasma/applet/org/kde/plasma/notifications/NotificationPopup.qml"
delegate = ":/qt/qml/plasma/applet/org/kde/plasma/notifications/delegates/DelegatePopup.qml"
check(popup in style, "the component must name NotificationPopup.qml")
check(delegate in style, "the component must name DelegatePopup.qml")
check("#C98A5E" in style, "copper is only declared on the component that paints the close and the timeout mark")

readme = Path("README.md").read_text()
check("6.8.4" in readme and "NotificationPopup.qml" in readme, "the README must pin the Plasma version and the popup QML path")

defaults = Path("files/look-and-feel/org.otter.desktop/contents/defaults").read_text()
check("PopupPosition=3" in defaults, "defaults must set PopupPosition to TopRight (enum index 3)")
check("PopupTimeout=5000" in defaults, "defaults must set a 5 second popup timeout")
check("TopRight" in defaults, "defaults must say that index 3 is TopRight")

plugin = Path("/usr/lib/qt6/plugins/plasma/applets/org.kde.plasma.notifications.so")
if plugin.is_file():
    blob = plugin.read_bytes()
    for needle in (b"NotificationPopup.qml", b"DelegatePopup.qml", b"HeadingButtons.qml", b"Icon.qml"):
        check(needle in blob, f"{plugin} no longer contains {needle.decode()}; the 6.8.4 popup this component restyles is gone")
    check(b":/qt/qml/plasma/applet/org/kde/plasma/notifications/" in blob,
          f"{plugin} no longer contains the notification qrc prefix")
else:
    print("skip live notification QML path (plasma-workspace plugin not installed)")

if bad:
    print("\n".join("FAIL " + b for b in bad), file=sys.stderr)
    sys.exit(1)
print("ok   notification popup pinned to plasma-workspace 6.8.4")
PY

echo "== artwork"
python3 - <<'PY' || fail=1
import re, struct, sys
from pathlib import Path


def dimensions(path):
    """Width and height from a JPEG frame header, without an image library:
    this runs in makepkg's check(), where Pillow is not a dependency."""
    data = path.read_bytes()
    i = 2
    while i < len(data) - 9:
        if data[i] != 0xFF:
            i += 1
            continue
        marker = data[i + 1]
        if marker in (0xD8, 0x01) or 0xD0 <= marker <= 0xD7:  # standalone
            i += 2
            continue
        if marker == 0xDA:  # start of scan: the frame header came earlier
            break
        length = struct.unpack(">H", data[i + 2:i + 4])[0]
        if marker in (0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7,
                      0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF):
            height, width = struct.unpack(">HH", data[i + 5:i + 9])
            return width, height
        i += 2 + length
    raise ValueError(f"{path.name}: no JPEG frame header")


root = Path("files/wallpapers/Otter")
images = sorted((root / "contents/images").glob("*.jpg"))
credits = (root / "credits.md").read_text()

rows = []
for line in credits.splitlines():
    if not line.startswith("| ") or line.startswith("| file ") or set(line) <= set("| -"):
        continue
    cells = [c.strip() for c in line.strip().strip("|").split("|")]
    if cells and cells[0].endswith(".jpg"):
        rows.append(cells)

bad = []
names = {p.name for p in images}
listed = {c[0] for c in rows}
if len(images) != 26:
    bad.append(f"expected 26 shipped works, found {len(images)}")
if names != listed:
    bad.append(f"credits.md and the images disagree: {sorted(names ^ listed)[:4]}")
# The set is landscape-only: crop-to-fill at 16:10 cuts a portrait work's head
# off, which is why the portraits were dropped rather than letterboxed.
for p in images:
    try:
        width, height = dimensions(p)
    except (ValueError, struct.error) as e:
        bad.append(str(e))
        continue
    if height > width:
        bad.append(f"{p.name} is portrait ({width}x{height}); the set is landscape-only")
for cells in rows:
    if len(cells) < 6:
        bad.append(f"credit row for {cells[0]} has {len(cells)} cells, expected 6")
        continue
    _, title, artist, date, link, licence = cells[:6]
    if not title or not artist or not date:
        bad.append(f"{cells[0]}: title, artist and date are required")
    if not re.match(r"^https://", link):
        bad.append(f"{cells[0]}: collection link must be an https URL")
    if "Public domain" not in licence and "CC0" not in licence:
        bad.append(f"{cells[0]}: licence must be public domain or CC0, got {licence!r}")

for js in (root.parent.parent / "sddm-theme/backgrounds.js",):
    text = js.read_text()
    listed_paths = set(re.findall(r'"([^"]+\.jpg)"', text))
    expected = {f"/usr/share/wallpapers/Otter/contents/images/{n}" for n in names}
    if listed_paths != expected:
        bad.append(f"{js.name} does not list exactly the shipped works")

if bad:
    print("\n".join("FAIL " + b for b in bad), file=sys.stderr)
    sys.exit(1)
print(f"ok   {len(images)} works credited one for one")
PY

if ((fail)); then
    echo "tests: failed" >&2
    exit 1
fi
echo "tests: ok"
