"""Install one role from the live ISO, answering the installer at the console.

A headless ISO boot puts the installer on tty1 *and* on the serial console; tty1
wins the lock and the serial console is told to take over. The prompt list below
is the installer's own question order, one pattern per question, so the run dies
naming the question it was on rather than typing a password into a host-name
prompt.

The installer's Tailscale join needs a hand-minted key for the server role (a
server cannot mint its own first key); a client is installed *without* a tailnet
on purpose, with a syntactically-shaped invalid key, so the only way it reaches
the tailnet is the key the server mints for it.
"""

import re
import time

from . import console, guest

INVALID_KEY = "tskey-auth-kINVALIDCNTRL-" + "A" * 32


def _await(serial, pattern, timeout, phase):
    try:
        return serial.expect(pattern, timeout)
    except TimeoutError as exc:
        raise TimeoutError(f"install phase {phase!r} did not arrive: {exc}") from None


def _takeover(serial, run, ident):
    m = _await(serial, r"Disk \(number or /dev/\.\.\.\) \[|otter-installer exited", 1800, "live console")
    if m.group(0).startswith(b"Disk"):
        serial.note("this console got the installer lock; aborting it so --takeover runs the install here")
        serial.intr()
        _await(serial, r"otter-installer exited", 180)
    else:
        serial.note("headless boot: the tty1 installer holds the lock; taking over on the serial console")
    _await(serial, console.SH, 120, "live root shell")
    serial.run("cat /etc/os-release | head -n2; uname -r", timeout=60)


def _answer(serial, hostname, role, admin, password, auth_key):
    questions = [
        (r"Disk \(number or /dev/\.\.\.\) \[", "1", False, 300),
        (r"Type ERASE to wipe /dev/", "ERASE", False, 120),
        (r"Host name \[", hostname, False, 120),
        (r"Role \(server or client\) \[", role, False, 120),
        (r"Admin user name \[", admin, False, 120),
        (rf"Password for {re.escape(admin)}: ", password, True, 120),
        (r"Repeat password: ", password, True, 120),
        (r"SSH public key \(Enter to skip\): ", "", False, 120),
        (r"Auth key \(hidden; Enter for a URL\): ", auth_key, True, 120),
        (r"Install otter and erase .*\? \[y/N\]: ", "y", False, 300),
    ]
    for pattern, answer, secret, timeout in questions:
        serial.expect(pattern, timeout)
        serial.send(answer, secret=secret)


def _finish_install(serial, role, phase_timeout=3600):
    if role == "server":
        _await(serial, r"step 3/7: otter-holt and otter-raft installed", phase_timeout, "step 3/7 (packages)")
        _await(serial, r"node:\s+", 900, "tailnet node")
        _await(serial, r"tags:\s+", 120, "tailnet tags")
        _await(serial, r"online:\s+", 120, "tailnet online")
        _await(serial, r"Server role, step 4/7", 900, "step 4/7 (kit image)")
        _await(serial, r"step 5/7", phase_timeout, "step 5/7 (holt enabled)")
        _await(serial, r"Pair this server's kit with Capy now\?.*\[y/N\]: ", 900, "pairing question")
        serial.send("n")
    else:
        _await(serial, r"NOT on the tailnet", 1800, "tailnet refusal")
        _await(serial, r"Continue the install without a tailnet join\?.*\[y/N\]: ", 600, "offline continuation")
        serial.send("y")
        _await(serial, r"Client role: discovery, SSH, and Capy", 1200, "client role")


def install(vm, run, password, auth_key=None, admin="otter", fresh=False, iso=None):
    if vm.installed() and not fresh:
        run.note(f"{vm.ident}: disk already installed from this ISO ({vm.disk}); reusing it")
        run.host(f"install {vm.ident}: cached, no install run this time")
        return "cached"
    if fresh and vm.disk.exists():
        vm.stop()
        vm.forget()
        run.note(f"{vm.ident}: E2E_FRESH=1, disk discarded")
    if auth_key is None and vm.role == "server":
        raise SystemExit("the server install needs OTTER_TS_SERVER_AUTH_KEY")
    key = auth_key if vm.role == "server" else INVALID_KEY
    run.host(f"install {vm.ident}: {vm.role} from {iso or vm.iso}, {vm.memory} memory")
    proc = vm.start(boot="d", iso=iso or vm.iso, no_reboot=True)
    serial = console.Serial(vm.sock, run.path(f"install-{vm.ident}.console.log"))
    started = time.time()
    try:
        _takeover(serial, run, vm.ident)
        run.note(f"{vm.ident}: answering the installer")
        serial.send("otter-installer --takeover")
        _answer(serial, vm.hostname, vm.role, admin, password, key)
        _finish_install(serial, vm.role)
        _await(serial, r"Reboot into the installed system now\? \[Y/n\]: ", 900, "reboot question")
        run.note(f"{vm.ident}: installed; rebooting into the disk")
        serial.send("y")
        try:
            while True:
                serial._pump(1.0)
        except EOFError:
            pass
    finally:
        try:
            serial.close(note=False)
        except Exception:
            pass
    rc = vm.wait_exit(600)
    if rc is None:
        raise AssertionError(f"{vm.ident}: the install VM did not exit after the reboot (pid {proc.pid})")
    vm.mark_installed()
    run.host(f"install {vm.ident}: done in {time.time() - started:.0f}s, qemu rc={rc}")
    return "installed"



def boot(vm, run, password, user="otter"):
    if not vm.installed():
        raise AssertionError(f"{vm.ident}: the disk was never installed from this ISO; install it first")
    vm.start(boot="c", iso=None, no_reboot=False)
    session = guest.attach(vm, run, password, user=user)
    res = session.run("cat /etc/hostname 2>/dev/null || hostname; id -un; cat /etc/otter/host.conf", timeout=60)
    if vm.hostname not in res.output:
        raise AssertionError(f"{vm.ident}: booted as something else than {vm.hostname}:\n{res.output}")
    return session
