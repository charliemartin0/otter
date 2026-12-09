"""One QEMU/KVM guest: its disk, its firmware variables, its serial socket.

The rules this file exists to enforce:

* a VM is started in its own session and its pid is written to ``<id>.qemu.pid``;
* it is stopped from that pid only, after checking that the pid still is *this*
  VM (qemu with this disk on its command line), never by name pattern;
* every VM's memory comes from ``VM_MEMORY`` (3G by default), so a run cannot
  quietly take more of a shared machine than it was told to.
"""

import json
import os
import signal
import subprocess
import time
from pathlib import Path

OVMF_CODE = os.environ.get("OVMF_CODE", "/usr/share/edk2/x64/OVMF_CODE.4m.fd")
OVMF_VARS = os.environ.get("OVMF_VARS", "/usr/share/edk2/x64/OVMF_VARS.4m.fd")
NETS = {"server": "10.0.2.0/24", "client1": "10.0.3.0/24", "client2": "10.0.4.0/24"}
MACS = {"server": "52:54:00:aa:bb:01", "client1": "52:54:00:aa:bb:02", "client2": "52:54:00:aa:bb:03"}


def memory_size():
    return os.environ.get("VM_MEMORY", "3G")


def memory_bytes(spec):
    spec = spec.strip().lower()
    mult = 1
    if spec.endswith("g"):
        mult, spec = 1024 ** 3, spec[:-1]
    elif spec.endswith("m"):
        mult, spec = 1024 ** 2, spec[:-1]
    try:
        return int(float(spec) * mult)
    except ValueError:
        raise SystemExit(f"VM_MEMORY={os.environ.get('VM_MEMORY')!r} is not a size (try 3G)")


def cpus():
    return os.environ.get("VM_CPUS", "4")


class VM:
    def __init__(self, ident, role, hostname, state_root, run, iso, disk_size):
        self.ident = ident
        self.role = role
        self.hostname = hostname
        self.state_root = Path(state_root)
        self.run = run
        self.iso = iso
        self.disk_size = disk_size
        self.memory = memory_size()
        self.cpus = cpus()
        self.net = NETS.get(ident, NETS["client2"])
        self.mac = MACS.get(ident, MACS["client2"])
        digest = (run.meta.get("iso_sha256") or "unknown-iso")[:12]
        self.prefix = self.state_root / "disks" / digest
        self.prefix.mkdir(parents=True, exist_ok=True)
        self.disk = self.prefix / f"{ident}.qcow2"
        self.vars = self.prefix / f"{ident}-vars.fd"
        self.marker = self.prefix / f"{ident}.installed"
        self.sock = self.state_root / "state" / f"{ident}.console.sock"
        self.pidfile = self.state_root / "state" / f"{ident}.qemu.pid"
        self.sock.parent.mkdir(parents=True, exist_ok=True)
        self.proc = None

    def describe(self):
        return {
            "id": self.ident,
            "role": self.role,
            "hostname": self.hostname,
            "memory": self.memory,
            "cpus": self.cpus,
            "disk": str(self.disk),
            "net": self.net,
        }

    def make_disk(self):
        if not self.disk.exists():
            subprocess.run(["qemu-img", "create", "-f", "qcow2", str(self.disk), self.disk_size],
                           check=True, stdout=subprocess.DEVNULL)
        if not self.vars.exists():
            if not Path(OVMF_VARS).is_file():
                raise SystemExit(f"missing firmware variables template {OVMF_VARS}")
            self.vars.write_bytes(Path(OVMF_VARS).read_bytes())

    def installed(self):
        if not (self.disk.exists() and self.marker.exists()):
            return False
        try:
            data = json.loads(self.marker.read_text())
        except (OSError, ValueError):
            return False
        return data.get("iso_sha256") == self.run.meta.get("iso_sha256")

    def mark_installed(self):
        self.marker.write_text(json.dumps({
            "iso_sha256": self.run.meta.get("iso_sha256"),
            "iso": str(self.iso),
            "role": self.role,
            "hostname": self.hostname,
            "installed_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "disk": str(self.disk),
        }, indent=2) + "\n")

    def forget(self):
        for p in (self.disk, self.vars, self.marker):
            try:
                p.unlink()
            except OSError:
                pass

    def alive(self):
        try:
            pid = int(self.pidfile.read_text().strip())
        except (OSError, ValueError):
            return None
        return pid if self._is_ours(pid) else None

    def _is_ours(self, pid):
        try:
            cmdline = Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0")
        except OSError:
            return False
        text = b" ".join(cmdline).decode("utf-8", "replace")
        return "qemu-system-x86_64" in text and str(self.disk) in text

    def start(self, boot="c", iso=None, no_reboot=False, iso_disk=None):
        pid = self.alive()
        if pid:
            raise SystemExit(f"{self.ident}: already running as pid {pid} ({self.pidfile}); stop it first")
        for stale in (self.pidfile,):
            try:
                stale.unlink()
            except OSError:
                pass
        if self.sock.exists():
            self.sock.unlink()
        self.make_disk()
        cmd = ["qemu-system-x86_64", "-enable-kvm", "-machine", "q35,accel=kvm",
               "-cpu", "host", "-m", self.memory, "-smp", self.cpus,
               "-name", self.ident,
               "-drive", f"if=pflash,format=raw,readonly=on,file={OVMF_CODE}",
               "-drive", f"if=pflash,format=raw,file={self.vars}",
               "-drive", f"file={self.disk},if=virtio,format=qcow2,cache=unsafe,discard=unmap",
               "-device", "virtio-rng-pci",
               "-nic", f"user,model=virtio-net-pci,mac={self.mac},net={self.net}",
               "-display", "none", "-vga", "none", "-monitor", "none",
               "-boot", f"order={boot}", "-serial", f"unix:{self.sock},server=on,wait=off"]
        if no_reboot:
            cmd.append("-no-reboot")
        if iso:
            cmd += ["-cdrom", str(iso)]
        if iso_disk:
            # The same ISO as a plain read-only virtio disk, so a guest can copy
            # its own bytes onto a partition that will later boot it (the
            # reinstall proof needs the medium on the disk, not on a CD).
            cmd += ["-drive", f"file={iso_disk},if=virtio,readonly=on,format=raw"]
        self.run.host(f"qemu {self.ident}: " + " ".join(cmd))
        self.proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                     start_new_session=True)
        self.pidfile.write_text(str(self.proc.pid))
        return self.proc

    def wait_exit(self, timeout=300):
        pid = None
        try:
            pid = int(self.pidfile.read_text().strip())
        except (OSError, ValueError):
            return None
        deadline = time.time() + timeout
        while time.time() < deadline:
            if not self._is_ours(pid):
                try:
                    self.pidfile.unlink()
                except OSError:
                    pass
                if self.proc is not None:
                    try:
                        return self.proc.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        return None
                return 0
            time.sleep(0.5)
        return None

    def stop(self, grace=20):
        pid = self.alive()
        if not pid:
            try:
                self.pidfile.unlink()
            except OSError:
                pass
            self.run.host(f"qemu {self.ident}: not running")
            return
        self.run.host(f"qemu {self.ident}: terminate pid {pid} (from {self.pidfile.name})")
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        deadline = time.time() + grace
        while time.time() < deadline and self._is_ours(pid):
            time.sleep(0.25)
        if self._is_ours(pid):
            self.run.host(f"qemu {self.ident}: SIGKILL after {grace}s")
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            time.sleep(1)
        if self.proc is not None:
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                pass
        try:
            self.pidfile.unlink()
        except OSError:
            pass
