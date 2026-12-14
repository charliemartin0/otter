#!/usr/bin/env bash
# What every build of otter-launcher proves before the package exists.
#
# The engine arrives as a pinned prebuilt, so the build that matters is no
# longer the compile: these checks are the contract around it. The pin, the
# prebuilt's hash, the flags its build used to keep Node and local AI out of
# the runtime, the theme colours, and the modules that must stay off. No
# display, no network, no root.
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

echo "== pin and prebuilt"
grep -q '41e761197ddf9d9b1d415d82094165a4531d117b' PKGBUILD &&
    ok "Vicinae commit is pinned" || bad "PKGBUILD does not pin the Vicinae commit"
grep -q 'releases/download/vicinae-${_vicinae_ver}-1/' PKGBUILD &&
    grep -q 'vicinae-${_vicinae_ver}-linux-x86_64-otter.tar.gz::' PKGBUILD &&
    ok "the engine comes from the pinned prebuilt" ||
    bad "PKGBUILD does not name the pinned prebuilt"
grep -q 'd6e8db8334579b6fb3040f438d44f3f531185ce507f9d93218f1301ac6f4a1e0' PKGBUILD &&
    ok "prebuilt hash is pinned" || bad "PKGBUILD does not pin the prebuilt hash"
# The ISO job must not compile the engine: no makedepends, no cmake invocation.
grep -qE '^[[:space:]]*(makedepends|cmake )' PKGBUILD &&
    bad "PKGBUILD builds the engine instead of installing the prebuilt" ||
    ok "the ISO does not compile the engine"
grep -q 'nodejs' PKGBUILD &&
    bad "PKGBUILD names nodejs" || ok "nodejs is not a dependency"
engine=../../scripts/build-vicinae-binary.sh
[[ -f $engine ]] && ok "the engine build script is present" ||
    bad "scripts/build-vicinae-binary.sh is missing"
grep -q 'TYPESCRIPT_EXTENSIONS=OFF' "$engine" &&
    ok "extension host is off in the engine build" || bad "the engine build turns the TypeScript extension host on"
grep -q 'LOCAL_AI=OFF' "$engine" &&
    ok "local AI is off in the engine build" || bad "the engine build turns local transcription on"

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

echo "== power"
python3 - "$cfg" <<'PY' || fail=1
import json, sys
cfg = json.load(open(sys.argv[1]))
power = cfg["providers"]["power"]
if power.get("enabled") is not True:
    print("FAIL the power provider is off", file=sys.stderr)
    sys.exit(1)
entries = power.get("entrypoints", {})
required = ("power-off", "reboot", "logout", "lock", "suspend", "hibernate")
missing = [name for name in required if name not in entries]
if missing:
    print(f"FAIL no entrypoint for {missing}", file=sys.stderr)
    sys.exit(1)
# Every entry a person reaches for must carry the words they type. The command
# names cover part of it (Power Off System, Reboot System, Log Out); the alias is
# what adds the rest.
wanted = {
    "power-off": ("shutdown", "power off"),
    "reboot": ("restart",),
    "logout": ("log out", "signout"),
    "lock": ("lock screen",),
    "suspend": ("sleep",),
    "hibernate": ("disk",),
}
for name, words in wanted.items():
    alias = (entries[name].get("alias") or "").lower()
    for word in words:
        if word not in alias:
            print(f"FAIL {name} does not answer to '{word}' (alias: {alias!r})", file=sys.stderr)
            sys.exit(1)
# The three that throw away what the person has open ask first. Vicinae's own
# pref key is `confirm`; leaving it to the builtin default is one upstream
# change away from a power off with no question.
for name in ("power-off", "reboot", "logout"):
    if entries[name].get("preferences", {}).get("confirm") is not True:
        print(f"FAIL {name} does not ask before running", file=sys.stderr)
        sys.exit(1)
# Duplicates and footguns stay out of the group: 'sleep' is the same logind call
# as suspend, and a soft reboot is not an action a launcher should offer.
for name in ("sleep", "soft-reboot"):
    if entries[name].get("enabled") is not False:
        print(f"FAIL {name} is still offered", file=sys.stderr)
        sys.exit(1)
# Hibernate is a machine fact, not a default: the import keeps it off and
# otter-launcher apply turns it on where logind says it works.
if entries["hibernate"].get("enabled") is not False:
    print("FAIL hibernate is offered by the import instead of gated on logind", file=sys.stderr)
    sys.exit(1)
print("ok   the power group: six actions, destructive ones confirm, hibernate gated")
PY

echo "== hibernate gate against a stub logind"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
stubs=$tmp/bin
mkdir -p "$stubs"
printf '#!/usr/bin/env bash\nexit 0\n' >"$stubs/vicinae"
printf '# logind answering CanHibernate, the one call the launcher makes of it.\n' >"$stubs/busctl"
cat >>"$stubs/busctl" <<'EOF'
if [[ ${*: -1} == CanHibernate ]]; then
    printf 's "%s"\n' "${STUB_CAN_HIBERNATE:-na}"
    exit 0
fi
exit 1
EOF
chmod +x "$stubs/vicinae" "$stubs/busctl"

apply_in() { # <home> <can-hibernate> [apply flags...]
    local home=$1 answer=$2
    shift 2
    env -u DBUS_SESSION_BUS_ADDRESS -u XDG_CURRENT_DESKTOP \
        HOME=$home XDG_CONFIG_HOME=$home/.config XDG_DATA_HOME=$home/.local/share \
        PATH=$stubs:/usr/bin:/bin STUB_CAN_HIBERNATE=$answer \
        bash "$startdir/otter-launcher" apply "$@"
}
hibernate_entry() { # <home> prints true/false, or nothing when the key is absent
    python3 - "$home/.config/vicinae/settings.json" <<'PY'
import json, sys
try:
    data = json.load(open(sys.argv[1]))
except FileNotFoundError:
    print("missing")
    sys.exit(0)
entry = data.get("providers", {}).get("power", {}).get("entrypoints", {}).get("hibernate", {})
print(entry.get("enabled", "absent"))
PY
}
stamped() { # <home> prints the hibernate answer the stamp recorded
    sed -n 's/^hibernate=//p' "$1/.config/otter/launcher.stamp" 2>/dev/null
}
imports_head() { # <home> prints the first path in settings.json's imports
    python3 - "$1/.config/vicinae/settings.json" <<'PY'
import json, sys
print((json.load(open(sys.argv[1])).get("imports") or ["missing"])[0])
PY
}

home=$tmp/one
mkdir -p "$home"
apply_in "$home" na >/dev/null || bad "apply failed on a machine logind says cannot hibernate"
[[ $(hibernate_entry "$home") == False ]] &&
    ok "no swap: hibernate is not offered" ||
    bad "hibernate is offered on a machine logind says cannot"
[[ $(imports_head "$home") == /* ]] &&
    ok "the packaged defaults are imported into settings.json" ||
    bad "settings.json does not import the packaged defaults"
[[ $(stamped "$home") == off ]] && ok "the stamp records the hibernate answer" ||
    bad "the stamp does not record the hibernate answer"
apply_in "$home" yes --force >/dev/null || bad "forced apply failed"
[[ $(hibernate_entry "$home") == True ]] &&
    ok "swap added: a forced apply offers hibernate" ||
    bad "a forced apply did not pick up logind's new answer"

home=$tmp/two
mkdir -p "$home/.config/vicinae"
printf '{"providers": {"power": {"entrypoints": {"hibernate": {"enabled": true}}}}}\n' \
    >"$home/.config/vicinae/settings.json"
apply_in "$home" na >/dev/null || bad "apply failed over a person's own settings"
[[ $(hibernate_entry "$home") == True ]] &&
    ok "a person's own answer is left alone" ||
    bad "apply overwrote the person's own hibernate setting"
status_out=$(env -u DBUS_SESSION_BUS_ADDRESS -u XDG_CURRENT_DESKTOP HOME="$home" \
    XDG_CONFIG_HOME="$home/.config" PATH=$stubs:/usr/bin:/bin STUB_CAN_HIBERNATE=na \
    bash "$startdir/otter-launcher" status 2>&1)
grep -q 'hibernate not offered' <<<"$status_out" &&
    ok "status says hibernate is not offered" || bad "status does not report the hibernate answer"

echo "== why the README says no"
grep -q 'Node' README.md && grep -q 'TYPESCRIPT_EXTENSIONS' README.md &&
    ok "README says why the extension host is off" || bad "README does not explain the Node cutoff"
grep -q 'klipper' README.md &&
    ok "README leaves clipboard to Plasma" || bad "README does not name Plasma's clipboard"
for action in 'Power Off' 'Reboot' 'Log Out' 'Lock' 'Suspend' 'Hibernate' 'CanHibernate'; do
    grep -q "$action" README.md || bad "README does not document $action"
done
grep -q 'CanHibernate' README.md &&
    ok "README documents the six power actions and the hibernate gate" ||
    bad "README does not document the power group"

echo "== client install list"
grep -q '^otter-launcher$' ../otter-installer/files/desktop.packages &&
    ok "a client install pulls otter-launcher" || bad "desktop.packages does not name otter-launcher"

if ((fail)); then
    printf 'otter-launcher tests failed\n' >&2
    exit 1
fi
printf 'otter-launcher tests passed\n'
