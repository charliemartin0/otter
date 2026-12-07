"""Say no before starting: what this machine needs, checked in under a second.

A test harness that starts a 10-minute install and then discovers there is no
KVM wastes the only thing the operator has. Every check here prints the concrete
number it found, so a refusal is fixable without reading the source.
"""

import os
import shutil
import subprocess as sp

from . import vms


def ram_available():
    try:
        with open("/proc/meminfo") as fh:
            for line in fh:
                if line.startswith("MemAvailable:"):
                    return int(line.split()[1]) * 1024
    except OSError:
        pass
    return 0


def qemu_version():
    try:
        out = sp.run(["qemu-system-x86_64", "--version"], capture_output=True, text=True, timeout=10)
        return out.stdout.splitlines()[0] if out.returncode == 0 else "unknown"
    except (OSError, sp.SubprocessError):
        return "unknown"


def iso_default(repo_root):
    out = os.path.join(repo_root, "out")
    if not os.path.isdir(out):
        return None
    candidates = [os.path.join(out, f) for f in os.listdir(out) if f.endswith(".iso")]
    return max(candidates, key=os.path.getmtime) if candidates else None


def resolve_iso(cli_iso, repo_root):
    path = cli_iso or os.environ.get("E2E_ISO") or iso_default(repo_root)
    if not path:
        return None
    return os.path.abspath(os.path.expanduser(path))


def requirements(n_vms, memory):
    return (
        "this harness needs a machine with:\n"
        f"  * KVM: /dev/kvm present and read-write (found: {'yes' if os.access('/dev/kvm', os.R_OK | os.W_OK) else 'no'})\n"
        "  * qemu-system-x86_64 and qemu-img\n"
        "  * OVMF firmware (edk2), for the UEFI boot the installer writes\n"
        f"  * RAM: VM_MEMORY={memory} per VM, {n_vms} VMs, plus the host (3 GB each by default)\n"
        f"  * disk: about 10 GB per VM under the state directory, plus the ISO\n"
        "  * the ISO this run should install: make e2e ISO=/path/to/otter-*.iso"
    )


def check(scenario, iso, state_root):
    vms_spec = scenario.get("vms", [])
    n = len(vms_spec)
    memory = vms.memory_size()
    problems = []

    if not (os.path.exists("/dev/kvm") and os.access("/dev/kvm", os.R_OK | os.W_OK)):
        problems.append("/dev/kvm is missing or not read-write (KVM is required; this harness will not TCG-emulate)")
    for tool in ("qemu-system-x86_64", "qemu-img"):
        if not shutil.which(tool):
            problems.append(f"{tool} is not on PATH")
    for path in (vms.OVMF_CODE, vms.OVMF_VARS):
        if not os.path.isfile(path):
            problems.append(f"OVMF firmware missing: {path} (install the edk2-ovmf package)")
    if not iso:
        problems.append("no ISO: build one with scripts/build-iso.sh, or pass ISO=/path/to/otter-*.iso")
    elif not os.path.isfile(iso):
        problems.append(f"ISO not found: {iso}")
    need_ram = n * vms.memory_bytes(memory) + 2 * 1024 ** 3
    have_ram = ram_available()
    if have_ram and have_ram < need_ram:
        problems.append(f"RAM: {have_ram // 1024**3} GiB available, {need_ram // 1024**3} GiB needed "
                        f"for {n} VM(s) at VM_MEMORY={memory} plus the host")
    os.makedirs(state_root, exist_ok=True)
    free = shutil.disk_usage(state_root).free
    need_disk = n * 10 * 1024 ** 3 + 2 * 1024 ** 3
    if free < need_disk:
        problems.append(f"disk: {free // 1024**3} GiB free under {state_root}, {need_disk // 1024**3} GiB "
                        f"needed for {n} VM(s) (about 10 GiB each)")
    for name in scenario.get("requires", []):
        if not os.environ.get(name):
            problems.append(f"{name} is not set (this scenario cannot run without it)")
    if problems:
        raise PreflightError(problems)
    return {
        "kvm": "yes",
        "qemu": qemu_version(),
        "memory": memory,
        "cpus": vms.cpus(),
        "ram_available": have_ram,
        "disk_free": free,
        "vms": n,
    }


class PreflightError(Exception):
    def __init__(self, problems):
        self.problems = problems
        super().__init__("; ".join(problems))
