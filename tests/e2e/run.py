#!/usr/bin/env python3
"""Run one e2e scenario on this machine and write down what happened.

    tests/e2e/run.py --list
    tests/e2e/run.py --scenario smoke
    tests/e2e/run.py --scenario join --iso out/otter-2026.12.07-x86_64.iso

Exit: 0 the scenario passed, 1 it failed, 2 this machine or the inputs cannot
run it (KVM, RAM, disk, ISO, a missing variable), 77 an interactive scenario was
skipped because nobody is there to approve it.

The run directory is the deliverable as much as the exit code: commands.log has
every command with its output and exit code, install-<vm>.console.log and
<vm>.console.log are the serial consoles, and summary.txt/run.json say what was
proven. ``make e2e`` is the front door; the variables live in the README.
"""

import argparse
import hashlib
import os
import sys
import time
import traceback
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

from lib import evidence, preflight, scenario as scenarios, steps, vms  # noqa: E402

DISK_SIZES = {"server": "30G", "client": "20G"}


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def parse_args(argv):
    p = argparse.ArgumentParser(description="otter two-VM end-to-end harness")
    p.add_argument("--scenario", "-s", default="smoke", help="scenario name or a .toml file")
    p.add_argument("--iso", help="live ISO to install (default: newest out/*.iso, or E2E_ISO)")
    p.add_argument("--list", action="store_true", help="list the scenarios and exit")
    p.add_argument("--unattended", action="store_true", help="never wait for a person (default when not a tty)")
    p.add_argument("--keep-vms", action="store_true", help="leave the guests running for inspection")
    p.add_argument("--fresh", action="store_true", help="discard the cached installed disks and reinstall")
    p.add_argument("--state-dir", default=os.environ.get("E2E_STATE", "~/.capy/work/e2e"),
                   help="disks, console sockets and pidfiles (default ~/.capy/work/e2e)")
    p.add_argument("--runs-dir", default=os.environ.get("E2E_RUNS"),
                   help="where evidence goes (default <state-dir>/runs)")
    p.add_argument("--password", default=os.environ.get("E2E_PASSWORD") or os.environ.get("OTTER_PW") or "ottertest123")
    return p.parse_args(argv)


def print_list():
    print("scenarios in", scenarios.SCENARIOS)
    print()
    for sc in scenarios.catalogue():
        print(" ", scenarios.summarise(sc))
        for line in sc.get("proves", []):
            print(f"      - {line}")
        if sc.get("requires"):
            print(f"      needs: {', '.join(sc['requires'])}")
        print()


def build_vms(sc, run, iso, state_root):
    out = {}
    for spec in sc["vms"]:
        out[spec["id"]] = vms.VM(
            ident=spec["id"],
            role=spec["role"],
            hostname=spec["hostname"],
            state_root=state_root,
            run=run,
            iso=iso,
            disk_size=spec.get("disk") or DISK_SIZES.get(spec["role"], "20G"),
        )
    return out


def main(argv):
    args = parse_args(argv)
    if args.list:
        print_list()
        return 0

    sc = scenarios.load(args.scenario)
    unattended = args.unattended or not sys.stdin.isatty()
    if sc.get("interactive") and unattended:
        print(f"SKIPPED: {sc['name']} needs a person to approve a pairing code in Capy, and this run is unattended.")
        print("         Run it from a terminal, printed through `make e2e SCENARIO=pair`, while watching the code.")
        return 77

    repo_root = HERE.parents[1]
    iso = preflight.resolve_iso(args.iso, repo_root)
    state_root = Path(os.path.expanduser(args.state_dir))
    try:
        facts = preflight.check(sc, iso, state_root)
    except preflight.PreflightError as exc:
        print(f"e2e: cannot run {sc['name']} on this machine:", file=sys.stderr)
        for problem in exc.problems:
            print(f"  - {problem}", file=sys.stderr)
        print(file=sys.stderr)
        print(preflight.requirements(len(sc.get("vms", [])), vms.memory_size()), file=sys.stderr)
        return 2

    runs_root = Path(os.path.expanduser(args.runs_dir)) if args.runs_dir else state_root / "runs"
    run = evidence.Run(sc, runs_root / f"{sc['name']}-{evidence.stamp()}", meta={
        "iso": str(iso),
        "iso_sha256": sha256(iso),
        "machine": os.uname().nodename,
        "qemu": facts["qemu"],
        "kvm": facts["kvm"],
        "memory": facts["memory"],
        "cpus": facts["cpus"],
        "source": sc.get("source"),
        "vms": [],
    })
    guests = build_vms(sc, run, Path(iso), state_root)
    run.meta["vms"] = [vm.describe() for vm in guests.values()]
    run.write_meta()
    ctx = steps.Context(sc, run, guests, args, args.password)
    ok = False
    failure = ""
    started = time.time()
    try:
        print(f"e2e {sc['name']}: {len(sc['steps'])} steps, iso {Path(iso).name}", flush=True)
        print(f"e2e evidence: {run.dir}", flush=True)
        for i, step in enumerate(sc["steps"], 1):
            label = steps.label_for(step)
            print(f"[{i}/{len(sc['steps'])}] {label} ...", flush=True)
            t0 = time.time()
            try:
                detail = steps.run_step(ctx, step)
            except BaseException as exc:
                run.step(label, "fail", time.time() - t0, str(exc))
                failure = f"{label}: {exc}"
                (run.dir / "failure.txt").write_text(f"{label}\n\n{traceback.format_exc()}\n")
                raise
            print(f"      ok ({time.time() - t0:.1f}s): {detail}", flush=True)
        ok = True
    except KeyboardInterrupt:
        failure = "interrupted"
    except BaseException as exc:
        failure = failure or str(exc)
    finally:
        for vm in reversed(list(guests.values())):
            if args.keep_vms:
                run.host(f"leaving {vm.ident} running at its operator's request")
                continue
            vm.stop()
        elapsed = time.time() - started
        run.write_summary(ok, failure if not ok else "")
    if ok:
        print(f"\nPASS {sc['name']} in {elapsed:.0f}s")
        print(f"evidence {run.dir}")
        return 0
    print(f"\nFAIL {sc['name']} after {elapsed:.0f}s: {failure}", file=sys.stderr)
    print(f"evidence {run.dir} (summary.txt, commands.log, failure.txt)", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
