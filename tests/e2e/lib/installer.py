"""Install one role from the live ISO, answering the installer at the console.

The installer asks the disk, the role and the host name, and on a UEFI console
a fourth question about encrypting the root; every one has a default, so a
scenario answers them in that order and nothing else. `--takeover` is how this console gets the install: on a headless VM the
serial console runs the installer itself, and on a VM with a display tty1 does,
so the driver leaves any running installer for a shell and starts its own.

The Tailscale join is not a question any more. A server that must be on the
tailnet gets the key through the live environment's `TAILSCALE_AUTHKEY`, typed
after `stty -echo` so it never reaches the transcript; a client is installed
without a key at all, so the only way it reaches the tailnet is the one the
server mints for it, after boot.
"""

import re
import time

from . import console, guest

DISK_PROMPT = r"Disk \(number, or /dev/\.\.\.; Enter for 1\) \["
ENCRYPT_PROMPT = r"Encrypt the root filesystem \(LUKS2\)\? \["
PASSPHRASE_PROMPT = r"Root encryption passphrase: "
REPEAT_PROMPT = r"Repeat the passphrase: "
OPEN_PROMPT = r"Passphrase for the encrypted root on \S+: "


def _await(serial, pattern, timeout, phase):
    try:
        return serial.expect(pattern, timeout)
    except TimeoutError as exc:
        raise TimeoutError(f"install phase {phase!r} did not arrive: {exc}") from None


def _root_shell(serial, run):
    """Bring this console to a root shell, whatever is running on it."""
    m = _await(serial, r"(?:" + DISK_PROMPT + r"|" + console.SH + r")", 1800, "live console")
    if m.group(0).startswith(b"Disk"):
        serial.note("this console is running the installer; leaving it for a shell that can hand over both secrets")
        serial.eof()
        _await(serial, r"otter-installer exited|input ended", 180, "installer exit")
    _await(serial, console.SH, 180, "live root shell")
    serial.run("cat /etc/os-release | head -n2; uname -r", timeout=60)


def _set_secret(serial, var, value):
    """Hand one secret to the live environment, verified at the console.

    The console driver types it only while the shell is inside `read` and reads
    the variable back as a digest, so a secret that did not take raises here
    rather than leaving the installer to run without its key or admin password.
    """
    serial.read_secret(var, value)


def _set_env(serial, key=None, admin_password=None):
    """Hand the installer its two secrets through the live environment.

    The installer generates the admin password when it is given nothing, so the
    harness supplies one it can log in with; `OTTER_ADMIN_PASSWORD` is the
    documented way, and typed after `stty -echo` it never reaches the
    transcript. A client role gets no tailnet key at all.
    """
    if admin_password:
        _set_secret(serial, "OTTER_ADMIN_PASSWORD", admin_password)
        serial.note("OTTER_ADMIN_PASSWORD is in the live environment; the installer reads it, it is never written")
    if key:
        _set_secret(serial, "TAILSCALE_AUTHKEY", key)
        serial.note("TAILSCALE_AUTHKEY is in the live environment; the installer reads it, it is never written")


def _answer(serial, hostname, role, encrypt=False, luks_passphrase=None, keymap="us"):
    questions = [
        (DISK_PROMPT, "1", False, 300),
        (r"Role \(server or client\) \[", role, False, 120),
        (r"Host name \[", hostname, False, 120),
        # Cha-172/CHA-240: the layout question sits between the host name and
        # encryption. A prompt the harness does not know neither matches nor is
        # answered, so the run would hang to its timeout instead of failing.
        (r"Keyboard layout \[", keymap, False, 120),
        (ENCRYPT_PROMPT, "y" if encrypt else "n", False, 120),
    ]
    if encrypt:
        questions += [
            (PASSPHRASE_PROMPT, luks_passphrase, True, 600),
            (REPEAT_PROMPT, luks_passphrase, True, 60),
        ]
    for pattern, answer, secret, timeout in questions:
        serial.expect(pattern, timeout)
        serial.send(answer, secret=secret)


def _finish_install(serial, phase_timeout=3600):
    for phase in ("[1/6] partition", "[2/6] base", "[3/6] packages",
                  "[4/6] configure", "[5/6] bootloader", "[6/6] done"):
        _await(serial, re.escape(phase), phase_timeout, phase)
    _await(serial, r"Rebooting in 30 seconds|Rebooting now", 300, "reboot")


def install(vm, run, password, auth_key=None, admin="otter", fresh=False, iso=None, require_key=True,
            encrypt=False, luks_passphrase=None):
    if vm.installed() and not fresh:
        run.note(f"{vm.ident}: disk already installed from this ISO ({vm.disk}); reusing it")
        run.host(f"install {vm.ident}: cached, no install run this time")
        return "cached"
    if fresh and vm.disk.exists():
        vm.stop()
        vm.forget()
        run.note(f"{vm.ident}: E2E_FRESH=1, disk discarded")
    if vm.role == "server" and not auth_key:
        if require_key:
            raise SystemExit("the server install needs OTTER_TS_SERVER_AUTH_KEY")
        # The installer supports this on purpose: it leaves the machine off the
        # tailnet and says so, and the first boot owns the join. A scenario that
        # proves something other than tailnet identity can run this way.
        run.note(f"{vm.ident}: installing without a tailnet key; the installer leaves the machine off the tailnet")
    run.host(f"install {vm.ident}: {vm.role} from {iso or vm.iso}, {vm.memory} memory")
    proc = vm.start(boot="d", iso=iso or vm.iso, no_reboot=True)
    serial = console.Serial(vm.sock, run.path(f"install-{vm.ident}.console.log"))
    started = time.time()
    try:
        _root_shell(serial, run)
        _set_env(serial, key=auth_key if vm.role == "server" else None, admin_password=password)
        run.note(f"{vm.ident}: answering the installer")
        serial.send("otter-installer --takeover")
        if encrypt and not luks_passphrase:
            raise SystemExit("an encrypted install needs a luks_passphrase to type at the console")
        _answer(serial, vm.hostname, vm.role, encrypt=encrypt, luks_passphrase=luks_passphrase)
        _finish_install(serial)
        run.note(f"{vm.ident}: installed; the installer is rebooting the machine")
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


def boot(vm, run, password, user="otter", luks_passphrase=None):
    if not vm.installed():
        raise AssertionError(f"{vm.ident}: the disk was never installed from this ISO; install it first")
    vm.start(boot="c", iso=None, no_reboot=False)
    session = guest.attach(vm, run, password, user=user, luks_passphrase=luks_passphrase)
    res = session.run("cat /etc/hostname 2>/dev/null || hostname; id -un; cat /etc/otter/host.conf", timeout=60)
    if vm.hostname not in res.output:
        raise AssertionError(f"{vm.ident}: booted as something else than {vm.hostname}:\n{res.output}")
    return session
