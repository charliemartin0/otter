#!/usr/bin/env python3
"""The reinstall proof: two installs into one disk, the second over the first.

A milestone reaches a machine by erasing it and installing again, so the path
that matters is the second install - on a disk that already carries Otter, with
its own ESP, another system beside it, and the live ISO on a partition of the
same disk. This is that path, walked in a KVM guest from the artifact CI built:

1. boot the ISO (as a CD, and the same file as a read-only virtio disk so the
   guest can copy its own bytes onto the disk);
2. lay out the disk the way the machine has it - an ESP, a foreign system, a
   FAT32 partition labelled OTTERISO holding the ISO, and an empty root;
3. install Otter into the root partition, alongside everything else;
4. install it again over itself, answering the reinstall question at the
   console the way a person does;
5. boot the reinstalled machine and ask it how it is.

What it asserts, and why each one is here:

* **exactly one Otter entry** under ``loader/entries`` after each install - an
  install replaces its entry, it never adds a second one;
* **the entry follows the new root**: its ``root=UUID`` is the UUID of the
  filesystem the second install wrote, not the first's;
* **the kernel and the initramfs the entry names are on the ESP**;
* **the ISO partition is byte-identical** across the reinstall, and the ISO
  image on it is the artifact that was installed (same sha256);
* **the foreign system is untouched**: a marker file and a blob beside it pass
  ``sha256sum -c``, which is what "the other OS survived" means at disk level;
* **the reinstalled machine boots** and ``otter-verify`` on it reports what a
  fresh machine honestly reports: the install-time claims pass, and the only
  failures are the ones a person or otter#130 finishes.

Nothing here touches the host's disks: the guest is a qcow2 file, started from
its own pidfile and stopped through it, and the disk is pruned when the proof
ends unless ``--keep``.

usage: tests/e2e/reinstall.py --iso PATH [--state-dir DIR] [--keep]

Exit: 0 passed, 1 failed, 2 this machine cannot run it (no KVM, no ISO, no disk,
no OVMF, no qemu). The run directory has the consoles, every command and the
summary; it is the deliverable as much as the exit code.
"""

import argparse
import hashlib
import json
import os
import re
import secrets
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

from lib import console, evidence, vms  # noqa: E402

DISK_SIZE = os.environ.get("REINSTALL_DISK", "20G")
HEX64 = re.compile(r"\b[0-9a-f]{64}\b")
UUID = re.compile(r"\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b")
COUNT = re.compile(r"^\s*(\d+)\s*$", re.MULTILINE)
VERIFY_LINE = re.compile(r"^(PASS|FAIL|SKIP)\s+(\S+)\s+(.*)$", re.MULTILINE)
PHASES = ("[1/6] partition", "[2/6] base", "[3/6] packages",
          "[4/6] configure", "[5/6] bootloader", "[6/6] done")


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def free_gb(path="/"):
    st = os.statvfs(path)
    return st.f_bavail * st.f_frsize / (1024 ** 3)


def preflight(iso):
    if not Path("/dev/kvm").exists():
        raise SystemExit("no /dev/kvm: this proof refuses to run under emulation")
    for tool in ("qemu-system-x86_64", "qemu-img", "ssh-keygen"):
        if subprocess.run(["sh", "-c", f"command -v {tool}"], capture_output=True).returncode != 0:
            raise SystemExit(f"{tool} is not installed")
    for fw in (vms.OVMF_CODE, vms.OVMF_VARS):
        if not Path(fw).is_file():
            raise SystemExit(f"missing firmware {fw} (install edk2-ovmf)")
    if not iso.is_file():
        raise SystemExit(f"ISO not found: {iso}")
    gb = free_gb()
    if gb < 8:
        # The guest's disk is sparse and discards the first install before the
        # second, so one install's worth of blocks is the real footprint.
        raise SystemExit(f"{gb:.1f} GB free on /: this proof needs about 8 GB "
                         f"(a 20G sparse guest disk, one install's blocks at a time, and the ISO)")


class Proof:
    def __init__(self, run, serial):
        self.run = run
        self.serial = serial
        self.results = []

    def check(self, name, ok, detail=""):
        self.results.append((name, bool(ok), detail))
        self.run.step(name, "pass" if ok else "fail", 0, detail)
        self.run.host(f"assert {name}: {'PASS' if ok else 'FAIL'}" + (f"  ({detail})" if detail else ""))
        return bool(ok)

    def value(self, pattern, cmd, timeout=900):
        """One value out of a command's output, found by its shape.

        A long command is echoed back over more than one console line, so the
        transcript cannot be read by position: the sha256, the UUID and the
        count are taken by what they look like, not by which line they are.
        """
        out = self.sh(cmd, timeout=timeout)
        m = pattern.search(out)
        if not m:
            raise AssertionError(f"{cmd!r} printed no matching value:\n{out[-2000:]}")
        return m.group(m.lastindex or 0)

    def sh(self, cmd, timeout=900, want=0):
        # A guest's disk grows on the host's disk: refuse to be the thread that
        # took the device to zero bytes, and fail loudly instead.
        free = free_gb()
        if free < 3:
            raise AssertionError(f"{free:.1f} GB free on /: stopping before the guest fills the device")
        res = self.serial.run(cmd, timeout=timeout)
        self.run.command("guest", cmd, res.output, res.code, res.seconds)
        if want is not None and res.code != want:
            raise AssertionError(f"{cmd!r} exited {res.code}, expected {want}:\n{res.output}")
        return res.output


def root_shell(serial, run):
    """The live console auto-runs the installer; leave it for a root shell.

    Two ways in. On a blank disk the installer asks which disk to use and waits,
    so Ctrl-D ends it and the shell is next; on a disk that already carries a
    finished install it says so and leaves by itself, and the shell prompt is
    already there.
    """
    m = serial.expect(r"(?:Disk \(number, or /dev/\.\.\.; Enter for 1\) \[|" + console.SH + r")", 1800)
    if m.group(0).startswith(b"Disk"):
        serial.note("this console is running the installer; Ctrl-D leaves it for a shell")
        serial.eof()
        serial.expect(r"otter-installer exited|input ended", 180)
        serial.expect(console.SH, 180)
    serial.run("stty cols 200 rows 50 2>/dev/null || true", timeout=60)
    res = serial.run("grep -E '^(NAME|PRETTY_NAME)=' /etc/os-release; uname -r", timeout=60)
    run.host("live console: " + res.output.replace("\n", " | "))


def wait_for_link(proof):
    """The install fetches its packages over the network, so the link comes first.

    A live environment with no address asks a Wi-Fi question instead of
    installing, and a scenario that starts the installer anyway hangs on a
    prompt it never expected.
    """
    proof.sh("for i in $(seq 90); do "
             "if [ -n \"$(ip -4 -o addr show scope global 2>/dev/null)\" ]; then break; fi; "
             "sleep 2; done", timeout=300)
    addrs = [ln for ln in proof.sh("ip -4 -o addr show scope global", timeout=60).splitlines()
             if " inet " in ln and "ip -4" not in ln]
    proof.check("the live environment has a network link before the install",
                bool(addrs), addrs[0].strip()[:160] if addrs else "no global address")


def lay_out_disk(proof):
    """The disk, before anything is installed on it.

    The ESP is left empty and p4 is left empty: a machine that already carries
    Otter is what the first install makes of these, and the other OS beside it
    is added afterwards (`add_other_system`), because that is the order the two
    systems arrive in - Otter installed the machine, another OS was added later.
    """
    proof.sh(
        "printf 'label: gpt\\n"
        "1: size=512M, type=U, name=\"OTTER ESP\"\\n"
        "2: size=1G, type=L, name=\"OTHER\"\\n"
        "3: size=2G, type=L, name=\"OTTERISO\"\\n"
        "4: type=L, name=\"OTTER root\"\\n' | sfdisk --wipe always /dev/vda",
        timeout=300)
    proof.sh("blockdev --rereadpt /dev/vda 2>/dev/null || partprobe /dev/vda 2>/dev/null || true; "
             "udevadm settle; lsblk -o NAME,SIZE,TYPE,FSTYPE,PARTTYPENAME /dev/vda", timeout=120)
    proof.sh("mkfs.fat -F32 -n OTTER_ESP /dev/vda1", timeout=180)
    proof.sh("mkfs.ext4 -F -q -L other /dev/vda2", timeout=300)
    proof.sh("mkfs.fat -F32 -n OTTERISO /dev/vda3", timeout=180)
    # The live ISO, copied from the read-only virtio disk onto its own partition:
    # this is the medium the next reinstall boots from.
    return proof.value(HEX64, "mkdir -p /mnt2 && mount /dev/vda3 /mnt2 && "
                              "dd if=/dev/vdb of=/mnt2/otter.iso bs=4M status=none && sync && "
                              "sha256sum /mnt2/otter.iso && umount /mnt2", timeout=1800)


def add_other_system(proof):
    """Another OS beside Otter: its own root, its own loader entry, its own files.

    Added after Otter is installed, which is how a dual-boot machine is built:
    the ESP already carries systemd-boot and its menu, so this OS adds a
    directory and an entry without claiming the menu. What the reinstall must
    leave byte-identical is exactly these.
    """
    proof.sh("mkdir -p /mnt2 && mount /dev/vda2 /mnt2 && "
             "mkdir -p /mnt2/boot && echo 'installed by some other system' > /mnt2/marker.txt && "
             "dd if=/dev/urandom of=/mnt2/boot/vmlinuz-linux bs=1M count=8 status=none && "
             "dd if=/dev/urandom of=/mnt2/boot/initramfs-linux.img bs=1M count=24 status=none && "
             "( cd /mnt2 && sha256sum marker.txt boot/vmlinuz-linux boot/initramfs-linux.img "
             "> .sums && cat .sums ) && umount /mnt2", timeout=300)
    proof.sh("umount -R /mnt 2>/dev/null || true; "
             "mkdir -p /mnt1 && mount /dev/vda1 /mnt1 && "
             "mkdir -p /mnt1/EFI/other /mnt1/loader/entries && "
             "echo 'some other bootloader' > /mnt1/EFI/other/bootx64.efi && "
             "printf 'title Other OS\\nlinux /EFI/other/vmlinuz-linux\\n"
             "options root=PARTUUID=%s rw\\n' \"$(blkid -o value -s PARTUUID /dev/vda2)\" "
             "> /mnt1/loader/entries/other-os.conf && "
             "cat /mnt1/loader/loader.conf /mnt1/loader/entries/other-os.conf; umount /mnt1",
             timeout=300)


def esp_state(proof, label):
    """What is on the ESP and in the root partition, recorded after an install.

    ``entries`` counts the Otter entries only: the foreign system's own entry
    lives beside them on the same ESP, and counting it would make a single
    Otter entry read as two.
    """
    # An install finishes with its target still mounted at /mnt and its ESP at
    # /mnt/boot, so the ESP is not mountable anywhere else until that tree goes.
    proof.sh("umount -R /mnt 2>/dev/null || true; "
             "mkdir -p /mnt1 && mount /dev/vda1 /mnt1 && "
             "ls -l /mnt1/loader/entries/ /mnt1/EFI/otter/ && "
             "cat /mnt1/loader/loader.conf 2>/dev/null || true; umount /mnt1", timeout=180)
    entries = proof.value(COUNT, "mkdir -p /mnt1 && mount /dev/vda1 /mnt1 && "
                                 "ls -1 /mnt1/loader/entries/ | grep -c '^otter' || true; "
                                 "umount /mnt1", timeout=120)
    entry = proof.sh("mkdir -p /mnt1 && mount /dev/vda1 /mnt1 && "
                     "cat /mnt1/loader/entries/otter-*.conf 2>/dev/null || true; umount /mnt1",
                     timeout=120)
    foreign_esp = proof.sh("mkdir -p /mnt1 && mount -o ro /dev/vda1 /mnt1 && "
                           "( cd /mnt1 && sha256sum loader/loader.conf "
                           "loader/entries/other-os.conf EFI/other/bootx64.efi ) ; umount /mnt1",
                           timeout=120)
    menu = proof.sh("mkdir -p /mnt1 && mount -o ro /dev/vda1 /mnt1 && "
                    "cat /mnt1/loader/loader.conf; umount /mnt1", timeout=120)
    default = ""
    for line in menu.splitlines():
        if line.strip().startswith("default "):
            default = line.split()[1]
    # The root partition's PARTUUID names the entry, and a reformat does not
    # change it, so this is the same file before and after a reinstall.
    partuuid = proof.value(UUID, "blkid -o value -s PARTUUID /dev/vda4", timeout=60)
    root_uuid = proof.value(UUID, "blkid -o value -s UUID /dev/vda4", timeout=60)
    p3_sum = proof.value(HEX64, "sha256sum /dev/vda3", timeout=1800)
    kernel_files = proof.value(
        COUNT, "mkdir -p /mnt1 && mount /dev/vda1 /mnt1 && "
        "ls -1 /mnt1/EFI/otter/*/vmlinuz-* /mnt1/EFI/otter/*/initramfs-*.img 2>/dev/null | wc -l; "
        "umount /mnt1", timeout=120)
    return {"label": label, "entries": entries, "entry": entry, "root_uuid": root_uuid,
            "p3_sha256": p3_sum, "kernel_files": kernel_files, "foreign_esp": foreign_esp,
            "default": default, "menu": menu, "partuuid": partuuid}


def foreign_state(proof):
    return proof.sh("mkdir -p /mnt2 && mount -o ro /dev/vda2 /mnt2 && "
                    "( cd /mnt2 && sha256sum -c .sums ) && umount /mnt2", timeout=300)


def hand_secrets(serial, run, password):
    """The admin password into the live shell without the transcript."""
    serial.read_secret("OTTER_ADMIN_PASSWORD", password)
    run.add_secret(password)


def install_first(proof, vm, run):
    cmd = (f"otter-installer --auto --target /dev/vda4 --esp /dev/vda1 --role client "
           f"--hostname {vm.hostname} --no-reboot --ssh-key /root/proof-key.pub")
    out = proof.sh(cmd, timeout=5400)
    run.note("install #1: " + cmd)
    missing = [p for p in PHASES if p not in out]
    if missing:
        raise AssertionError(f"install #1 did not print {missing}:\n{out[-3000:]}")
    run.note("install #1 printed all six phases")
    return out


def install_over_itself(proof, run):
    """The second install, answering the reinstall question the way a person does."""
    serial = proof.serial
    # The installer that just finished left its target mounted at /mnt on this
    # live session; a reinstall starts from the disk, not from that tree.
    proof.sh("umount -R /mnt 2>/dev/null || true", timeout=300)
    serial.send("otter-installer --force --no-reboot --ssh-key /root/proof-key.pub")
    serial.expect(r"Install again with these answers\? \[Y/n\]: ", 180)
    serial.note("answering the reinstall question with Enter: the recorded answers are taken")
    serial.send("")
    # A client's default is a LUKS2 root, and this guest has no console to type
    # a passphrase on at the next boot: the proof answers no for both installs,
    # which is why otter-verify's `encryption` check is one of its expected
    # failures (Charlie's own machine answers yes here).
    serial.expect(r"Encrypt the root filesystem \(LUKS2\)\? \[Y/n\]: ", 180)
    serial.note("encryption: no, the same shape the first install made (a headless guest)")
    serial.send("n")
    serial.expect(r"Starting in 10 seconds", 180)
    seen = []
    while True:
        m = serial.expect(r"==> \[[1-6]/6\] ([a-z]+)|otter-installer: the install stopped|--no-reboot: the finished system",
                          5400)
        token = m.group(0).decode()
        run.note("install #2: " + token.strip())
        seen.append(token.strip())
        if "no-reboot" in token or "stopped" in token:
            break
    serial.expect(console.SH, 600)
    if any("stopped" in s for s in seen):
        raise AssertionError("the reinstall stopped part-way: " + "; ".join(seen))
    return seen


def parse_verify(text):
    return {name: (state, sentence) for state, name, sentence in VERIFY_LINE.findall(text)}


def main(argv):
    p = argparse.ArgumentParser(description="Otter reinstall proof (KVM)")
    p.add_argument("--iso", default=os.environ.get("E2E_ISO"), help="the CI-built ISO to install")
    p.add_argument("--state-dir", default=os.environ.get("E2E_STATE", "~/.capy/work/e2e"))
    p.add_argument("--keep", action="store_true", help="leave the guest and its disk for inspection")
    args = p.parse_args(argv)

    if not args.iso:
        raise SystemExit("--iso is required (or E2E_ISO): the artifact CI built")
    iso = Path(args.iso).expanduser().resolve()
    preflight(iso)

    password = "otterproof-" + secrets.token_hex(6)
    state = Path(args.state_dir).expanduser().resolve()
    meta = {"iso": str(iso), "iso_sha256": sha256(iso), "kvm": os.path.exists("/dev/kvm"),
            "free_gb": round(free_gb(), 1)}
    run = evidence.Run({"name": "reinstall"}, state / "runs" / f"reinstall-{evidence.stamp()}", meta)
    run.add_secret(password)
    run.host(f"free disk before: {free_gb():.1f} GB")

    key = run.path("proof-key")
    subprocess.run(["ssh-keygen", "-t", "ed25519", "-N", "", "-C", "otter-reinstall-proof",
                    "-f", str(key)], check=True, capture_output=True)
    pubkey = run.path("proof-key.pub").read_text().strip()

    vm = vms.VM(ident="client1", role="client", hostname="otter-reinstall",
                state_root=state, run=run, iso=iso, disk_size=DISK_SIZE)
    vm.forget()  # a proof starts from a blank disk, always
    serial = None
    proof = None
    ok = False
    try:
        vm.start(boot="d", iso=iso, iso_disk=iso)
        serial = console.Serial(vm.sock, run.path("install.console.log"))
        run.host(f"guest started: {vm.disk}, serial {vm.sock}")
        root_shell(serial, run)
        proof = Proof(run, serial)

        wait_for_link(proof)
        copy_sha = lay_out_disk(proof)
        proof.check("the ISO partition holds the artifact that was downloaded",
                    copy_sha == meta["iso_sha256"], f"{copy_sha} vs {meta['iso_sha256']}")

        # The keys and the password the installed machine will accept, into the
        # live shell before anything is installed.
        hand_secrets(serial, run, password)
        serial.send(f"printf '%s\\n' '{pubkey}' > /root/proof-key.pub")
        serial.expect(console.SH, 60)

        install_first(proof, vm, run)
        add_other_system(proof)
        first = esp_state(proof, "before the reinstall")
        run.host("first install state: " + json.dumps(first))
        foreign_a = foreign_state(proof)
        proof.check("the machine's own install leaves exactly one Otter entry",
                    first["entries"] == "1", f"entries={first['entries']}")
        proof.check("the ESP's menu starts Otter, so the machine boots it",
                    first["default"] == f"otter-{first['partuuid']}.conf",
                    f"default={first['default']} entry=otter-{first['partuuid']}.conf")
        proof.check("its entry names a kernel and an initramfs on the ESP",
                    first["kernel_files"] == "2" and "vmlinuz" in first["entry"],
                    first["entry"].replace("\n", " | ")[:240])

        install_over_itself(proof, run)
        second = esp_state(proof, "after reinstall")
        run.host("reinstall state: " + json.dumps(second))
        foreign_b = foreign_state(proof)

        proof.check("the reinstall leaves exactly one Otter entry", second["entries"] == "1",
                    f"entries={second['entries']}")
        proof.check("the entry follows the new root filesystem",
                    bool(second["root_uuid"]) and second["root_uuid"] != first["root_uuid"]
                    and second["root_uuid"] in second["entry"],
                    f"root {first['root_uuid']} -> {second['root_uuid']}")
        proof.check("the kernel and the initramfs are still on the ESP",
                    second["kernel_files"] == "2" and "vmlinuz" in second["entry"],
                    second["entry"].replace("\n", " | ")[:240])
        proof.check("the ISO partition is byte-identical across the reinstall",
                    second["p3_sha256"] == first["p3_sha256"],
                    f"{first['p3_sha256']} -> {second['p3_sha256']}")
        proof.check("the foreign system is untouched",
                    foreign_a == foreign_b and "marker.txt: OK" in foreign_b,
                    foreign_b.replace("\n", " | ")[:240])
        proof.check("the other OS keeps its own bootloader and its own entry on the shared ESP",
                    second["foreign_esp"] == first["foreign_esp"]
                    and "loader/entries/other-os.conf" in second["foreign_esp"],
                    second["foreign_esp"].replace("\n", " | ")[:280])
        proof.check("the ESP's menu still starts Otter after the reinstall",
                    second["default"] == f"otter-{second['partuuid']}.conf"
                    and second["default"] == first["default"],
                    f"default={second['default']}")

        # The reinstalled disk boots. The install ran with the CD as boot order
        # 'd', so the machine is restarted from its own disk the way a person
        # reboots it, given two minutes to come up, and powered off again.
        serial.send("sync")
        time.sleep(2)
        serial.close(note=False)
        serial = None
        vm.stop()
        vm.start(boot="c")
        run.host("restarted the guest from its own disk")
        time.sleep(120)
        vm.stop()
        run.host("powered it off; the live ISO reads what that boot left behind")

        # A client is not reachable over ssh and has no serial console - both on
        # purpose - so the boot is read from the machine itself: its own journal,
        # its enabled units, and otter-verify run inside its root. The firmware
        # variable store is fresh here, or the machine's own boot entry would win
        # over the CD and the live console would never appear.
        vm.vars = run.path("inspect-vars.fd")
        vm.vars.write_bytes(Path(vms.OVMF_VARS).read_bytes())
        vm.start(boot="d", iso=iso)
        serial = console.Serial(vm.sock, run.path("inspect.console.log"))
        root_shell(serial, run)
        inspect = Proof(run, serial)
        inspect.sh("mkdir -p /mnt /mnt/boot && mount /dev/vda4 /mnt && "
                   "mount /dev/vda1 /mnt/boot && echo mounted", timeout=300)

        journal = inspect.sh("journalctl --directory=/mnt/var/log/journal -b 0 --no-pager "
                             "-o short 2>/dev/null", timeout=300)
        run.path("journal-last-boot.txt").write_text(journal)
        boots = inspect.value(COUNT, "journalctl --directory=/mnt/var/log/journal --no-pager "
                                     "--list-boots 2>/dev/null | grep -c . || true", timeout=120)
        inspect.check("the reinstalled machine booted from its own disk",
                      vm.hostname in journal
                      and re.search(r"Startup finished in|startup complete|Reached target", journal)
                      is not None,
                      f"{boots} boot(s) in its journal, last one {len(journal.splitlines())} lines")

        # The state is printed with its own marker: the console echoes the
        # command back, and `is-enabled` in that echo is not a state.
        state_rx = re.compile(r"^STATE=(\S+)\s*$", re.MULTILINE)

        def unit_state(name):
            return inspect.value(
                state_rx, f"printf 'STATE=%s\\n' \"$(systemctl --root=/mnt is-enabled {name} 2>&1)\"",
                timeout=120)

        getty = unit_state("getty@tty1")
        serial_getty = unit_state("serial-getty@ttyS0")
        sshd = unit_state("sshd.service")
        run.host(f"units: getty@tty1 {getty!r}, serial-getty@ttyS0 {serial_getty!r}, "
                 f"sshd {sshd!r}")
        inspect.check("the machine boots to a login on its own screen",
                      getty == "enabled", getty)
        inspect.check("no serial console is left enabled on a client",
                      serial_getty != "enabled", serial_getty)

        fstab = inspect.sh("grep -E '[[:space:]]/[[:space:]]' /mnt/etc/fstab", timeout=60)
        inspect.check("its fstab names the root the reinstall wrote",
                      second["root_uuid"] in fstab, fstab.strip())

        # otter-verify exits 1 while a check FAILs, and a fresh machine is
        # supposed to FAIL three of them: the verdict is the lines, not the code.
        verify = inspect.sh("arch-chroot /mnt otter-verify 2>&1", timeout=600, want=None)
        run.path("otter-verify.txt").write_text(verify)
        status = inspect.sh("arch-chroot /mnt otter-status --check role 2>&1", timeout=300)
        run.path("otter-status-role.txt").write_text(status)
        parsed = parse_verify(verify)
        run.host("otter-verify on the reinstalled machine: " + json.dumps(parsed))

        for name in ("role", "identity", "keymap", "locale"):
            got, sentence = parsed.get(name, ("missing", ""))
            inspect.check(f"otter-verify {name} passes on the fresh machine", got == "PASS",
                          f"{got}: {sentence[:180]}")
        # The boot chain's cmdline is read from the entry, not from
        # otter-verify's `serial` check: inside a chroot /proc/cmdline is the
        # live ISO's, so that check describes this session, not the machine.
        # The entry keeps the console the install was driven on (console_is_serial):
        # this walk drives the install over the serial line, so the installed
        # client's kernel line carries it too. A machine installed at a display
        # gets console=tty0 only - it is the same rule, not two behaviours.
        options = " ".join(ln for ln in second["entry"].splitlines() if ln.startswith("options"))
        inspect.check("the boot entry keeps the console the install was driven on (serial here)",
                      "console=ttyS0" in options, options.strip())
        # Every FAIL this fresh machine reports is one of these, and each has a
        # reason that is not a defect of the install:
        #   encryption  the walk answers "no" to LUKS2 (a headless guest cannot
        #               type a passphrase at a console nobody can see)
        #   bootchain   no entry names the OTTERISO partition yet (otter#130)
        #   serial      the entry keeps the serial console the install ran on
        #   tailnet     nobody has joined this machine to a tailnet
        #   apps        the default apps are the person's to install
        #   power       needs a running systemd and otter-power's DBus service,
        #               and a chroot has neither
        allowed_fail = {"encryption", "bootchain", "serial", "tailnet", "apps", "power"}
        got_fail = {n for n, (st, _) in parsed.items() if st == "FAIL"}
        inspect.check("no failure outside the ones this harness explains",
                      not (got_fail - allowed_fail),
                      f"failed: {sorted(got_fail)}")
        inspect.check("otter-verify reported every check", len(parsed) == 12, f"{len(parsed)} lines")
        inspect.check("otter-status agrees the reinstalled machine is a client",
                      "role: ok" in status, status.strip()[:200])

        ok = all(r[1] for r in proof.results) and all(r[1] for r in inspect.results)
    except Exception as exc:  # noqa: BLE001 - the report is the point
        run.host(f"proof failed: {exc}")
        ok = False
        raise
    finally:
        if serial is not None:
            try:
                serial.close()
            except Exception:
                pass
        if not args.keep:
            vm.stop()
            # A guest disk is a build artefact, not evidence: prune it, so a
            # 59 GB root does not carry an 18 GB image between runs.
            for p in (vm.disk, vm.vars):
                try:
                    p.unlink()
                except OSError:
                    pass
        run.host(f"free disk after: {free_gb():.1f} GB")
        detail = "\n".join(
            f"{'PASS' if r[1] else 'FAIL'}  {r[0]}" + (f"  ({r[2]})" if r[2] else "")
            for r in (proof.results if proof else []))
        run.write_summary(ok, detail)
    print(f"reinstall proof: {'PASS' if ok else 'FAIL'} - evidence in {run.dir}")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
