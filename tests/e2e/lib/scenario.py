"""Scenarios are data: a TOML file names the guests and the steps in order.

Four scenarios ship, and a larger one is composed from a smaller one with
``extends`` (``revoke`` is ``join`` plus a second client), so adding a case
cannot drift into a copy of the code that already ran. The runner owns the step
implementations; a scenario only says which ones, on which guest, with what
parameters.
"""

import tomllib
from pathlib import Path

SCENARIOS = Path(__file__).resolve().parent.parent / "scenarios"
KNOWN_STEPS = {
    "install", "boot", "run", "sleep",
    "set_raft_credential", "mint_client_key", "join_client",
    "assert_tags", "assert_source_identity", "assert_clients_list",
    "assert_revoked", "revoke_client", "status", "pair",
    "github", "reboot",
}


def files():
    return sorted(SCENARIOS.glob("*.toml"))


def _read(path):
    return tomllib.loads(Path(path).read_text())


def load(name):
    path = Path(name)
    if not path.exists():
        path = SCENARIOS / f"{name}.toml"
    if not path.exists():
        raise SystemExit(f"no scenario {name!r} (try --list)")
    data = _read(path)
    base = {}
    if data.get("extends"):
        base = load(data["extends"])
    merged = {
        "name": data.get("name", path.stem),
        "summary": data.get("summary", base.get("summary", "")),
        "proves": list(data.get("proves", base.get("proves", []))),
        "interactive": data.get("interactive", base.get("interactive", False)),
        "requires": list(data.get("requires", base.get("requires", []))),
        "vms": list(base.get("vms", [])) + list(data.get("vms", [])),
        "steps": list(base.get("steps", [])) + list(data.get("steps", [])),
        "source": str(path),
    }
    seen = set()
    for vm in merged["vms"]:
        for key in ("id", "role", "hostname"):
            if key not in vm:
                raise SystemExit(f"{path}: a [[vms]] entry is missing {key!r}")
        if vm["id"] in seen:
            raise SystemExit(f"{path}: duplicate vm id {vm['id']!r}")
        seen.add(vm["id"])
    for i, step in enumerate(merged["steps"], 1):
        do = step.get("do")
        if do not in KNOWN_STEPS:
            raise SystemExit(f"{path}: step {i} has unknown do={do!r}")
        if "vm" in step and step["vm"] not in seen:
            raise SystemExit(f"{path}: step {i} ({do}) names vm {step['vm']!r}, which no [[vms]] entry defines")
    return merged


def catalogue():
    out = []
    for path in files():
        try:
            out.append(load(path.stem))
        except SystemExit as exc:
            out.append({"name": path.stem, "summary": f"invalid: {exc}", "vms": [], "steps": [], "interactive": False})
    return out


def summarise(scenario):
    vms = ", ".join(f"{v['id']}({v['role']})" for v in scenario.get("vms", []))
    flag = "interactive" if scenario.get("interactive") else "unattended"
    return f"{scenario['name']:<8} {flag:<12} vms: {vms or '-':<38} {scenario.get('summary', '')}"
