#!/usr/bin/env bash
# What every build of otter-launcher proves before the package exists.
#
# The Vicinae compile is the build. These checks are the contract around it:
# the pin, the flags that keep Node out of the runtime, the theme colours, and
# the modules that must stay off. No display, no network, no root.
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
bash -n otter-launcher && ok "otter-launcher parses" || bad "otter-launcher has a syntax error"
grep -q 'launcher.stamp' otter-launcher &&
    grep -q 'already applied' otter-launcher &&
    ok "apply is stamped and idempotent" || bad "apply does not consult a stamp file"
grep -q 'org.kde.plasma.kickoff' otter-launcher &&
    ok "the mark rebind names Kickoff" || bad "apply does not rebind the Kickoff mark"
grep -q 'setForeignShortcut' otter-launcher &&
    ok "Super is bound through kglobalaccel" || bad "apply does not bind Super"

echo "== pin and flags"
grep -q '41e761197ddf9d9b1d415d82094165a4531d117b' PKGBUILD &&
    ok "Vicinae commit is pinned" || bad "PKGBUILD does not pin the Vicinae commit"
grep -q 'TYPESCRIPT_EXTENSIONS=OFF' PKGBUILD &&
    ok "extension host is off" || bad "PKGBUILD builds the TypeScript extension host"
grep -q 'LOCAL_AI=OFF' PKGBUILD &&
    ok "local AI is off" || bad "PKGBUILD builds local transcription"
grep -q 'nodejs' PKGBUILD &&
    bad "PKGBUILD names nodejs" || ok "nodejs is not a dependency"
grep -q '66c4391b4206ab176de5ad2b9c4925ea847e1a9af1a35a94e8dfa8ea1e5a39ed' PKGBUILD &&
    ok "tarball hash is pinned" || bad "PKGBUILD does not pin the tarball hash"

echo "== theme"
theme=files/themes/otter.toml
grep -q 'background = "#14181B"' "$theme" && ok "window background" || bad "window background is not #14181B"
grep -q 'secondary_background = "#101417"' "$theme" && ok "view background" || bad "view background is not #101417"
grep -q 'foreground = "#E9ECEE"' "$theme" && ok "text" || bad "text is not #E9ECEE"
grep -q 'border_focus = "#C98A5E"' "$theme" && ok "focus ring is copper" || bad "focus ring is not copper"
grep -q 'selection = { outline = "#C98A5E" }' "$theme" && ok "grid outline is copper" || bad "grid outline is not copper"
# The active row must not be a copper fill. The identity forbids a large copper fill,
# and Vicinae has no list-row outline key to put copper on instead.
awk '
    /\[colors.list.item.selection\]/ { grab=1; next }
    grab && /\[/ { grab=0 }
    grab && /background = "#2A343B"/ { found=1 }
    END { exit !found }
' "$theme" &&
    ok "active row is graphite, not copper" || bad "active row fill is not the graphite selection"
grep -q 'background = "#C98A5E"' "$theme" &&
    bad "theme uses copper as a fill" || ok "copper is not a fill"

echo "== modules"
cfg=files/vicinae.json
python3 - "$cfg" <<'PY' || fail=1
import json, sys
cfg = json.load(open(sys.argv[1]))
providers = cfg["providers"]
need_off = ("clipboard", "ai", "dictation", "raycast-compat")
bad = [name for name in need_off if providers.get(name, {}).get("enabled") is not False]
if bad:
    print(f"FAIL providers still on: {bad}", file=sys.stderr)
    sys.exit(1)
mon = providers["clipboard"].get("preferences", {}).get("monitoring")
if mon is not False:
    print("FAIL clipboard monitoring is not off", file=sys.stderr)
    sys.exit(1)
if cfg.get("input_server", {}).get("enabled") is not False:
    print("FAIL input server is not off", file=sys.stderr)
    sys.exit(1)
if cfg["theme"]["dark"]["name"] != "otter":
    print("FAIL theme is not otter", file=sys.stderr)
    sys.exit(1)
if cfg["launcher_window"].get("opacity") != 1.0:
    print("FAIL window is not opaque", file=sys.stderr)
    sys.exit(1)
print("ok   clipboard, AI, dictation and the extension host are off")
print("ok   theme import names otter")
PY

echo "== why the README says no"
grep -q 'Node' README.md && grep -q 'TYPESCRIPT_EXTENSIONS' README.md &&
    ok "README says why the extension host is off" || bad "README does not explain the Node cutoff"
grep -q 'klipper' README.md &&
    ok "README leaves clipboard to Plasma" || bad "README does not name Plasma's clipboard"

echo "== client install list"
grep -q '^otter-launcher$' ../otter-installer/files/desktop.packages &&
    ok "a client install pulls otter-launcher" || bad "desktop.packages does not name otter-launcher"

if ((fail)); then
    printf 'otter-launcher tests failed\n' >&2
    exit 1
fi
printf 'otter-launcher tests passed\n'
