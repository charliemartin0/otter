"""A logged-in shell on an installed guest, and the two file-based conventions
the tests rely on.

Every command goes through :meth:`Session.run`, which records it in the run
directory. ``sudo`` is primed once per session and then used with ``-n`` so a
test that forgets to prime it fails loudly instead of hanging on a password
prompt. Secrets never travel on a command line: they are typed into a shell
variable with ``read -rs`` and consumed from there.
"""

import re
import time

from . import console


class Session:
    def __init__(self, vm, serial, run, password, user="otter"):
        self.vm = vm
        self.serial = serial
        self.evidence = run
        self.password = password
        self.user = user

    def run(self, cmd, sudo=False, timeout=600, check=None):
        line = ("sudo -n " + cmd) if sudo else cmd
        res = self.serial.run(line, password=self.password, timeout=timeout)
        self.evidence.command(self.vm.ident, line, res.output, res.code, res.seconds)
        if check is True:
            if res.code != 0:
                raise AssertionError(f"{self.vm.ident}$ {line} exited {res.code}:\n{res.output}")
        elif isinstance(check, int) and res.code != check:
            raise AssertionError(f"{self.vm.ident}$ {line} exited {res.code}, expected {check}:\n{res.output}")
        return res

    def secret_var(self, var, value):
        """Set a secret in the guest's shell, verified, off the transcript."""
        self.serial.read_secret(var, value)

    def sudo_prime(self):
        self.serial.send("sudo -v")
        while True:
            m = self.serial.expect(r"(?:" + console.PASSWORD + r"|" + console.SH + ")", 60)
            if m.group(0).endswith(b": "):
                self.serial.send(self.password, secret=True)
                continue
            return

    def apply(self, cmd, password=None, timeout=300):
        """Type into a foreground program and return its raw output."""
        res = self.serial.run(cmd, password=password or self.password, timeout=timeout)
        return res

    def close(self):
        try:
            self.serial.close()
        except Exception:
            pass

    def reboot(self, timeout=900, luks_passphrase=None):
        self.serial.note(f"driver asks {self.vm.ident} to reboot")
        self.serial.send("sudo reboot")
        try:
            self.serial.expect(console.PASSWORD, 20)
            self.serial.send(self.password, secret=True)
        except TimeoutError:
            pass
        self.serial.close(note=False)
        serial = console.Serial(self.vm.sock, self.evidence.path(f"{self.vm.ident}.console.log"))
        # Wait for the machine, not for the socket: qemu keeps the chardev open
        # across a guest reboot, so an EOF wait never returns (found at $14:12).
        serial.expect(re.escape(self.vm.hostname) + r" login: ", timeout)
        serial.send(self.user)
        serial.expect(console.PASSWORD, 60)
        serial.send(self.password, secret=True)
        serial.expect(console.SH, 240)
        return _shell(self.vm, serial, self.evidence, self.password, self.user)


WIZARD_YESNO = r"(?:Pair this machine with Capy now\? |Install the essentials now\? )"
WIZARD_TOKEN = r"GitHub token \(input is not echoed[^)]*\): "
WIZARD = rf"(?:{WIZARD_YESNO}|{WIZARD_TOKEN})"
# The same questions as plain text, for telling a console log apart from a
# second boot that asked again.
WIZARD_ASKED = ("Pair this machine with Capy now?", "Install the essentials now?",
                "GitHub token (input is not echoed")


def login(vm, serial, run, password, user="otter", timeout=900, luks_passphrase=None):
    """Reach a logged-in shell, declining whatever first boot asks on the way.

    A fresh install runs the first-boot wizard on the serial console before the
    login prompt, so a test that only looked for `login:` would sit through it.
    Declining both questions leaves pairing and the apps for the scenario. An
    encrypted root asks for its passphrase in the initramfs first.
    """
    if luks_passphrase:
        serial.expect(r"(?:A password is required to access|Enter passphrase for)", timeout)
        serial.note("the initramfs asked for the root passphrase")
        serial.send(luks_passphrase, secret=True)
    for _ in range(4):
        m = serial.expect(rf"(?:{re.escape(vm.hostname)} login: |{console.SH}|{WIZARD})", timeout)
        if m.group(0).endswith(b"? "):
            serial.note(f"first boot asked {m.group(0).decode().strip()!r}; answering no")
            serial.send("n")
            continue
        if re.search(WIZARD_TOKEN, m.group(0).decode()):
            serial.note("first boot asked for the kit's GitHub token; answering with Enter (skip)")
            time.sleep(0.5)
            serial.send("")
            continue
        break
    if m.group(0).endswith(b"login: "):
        serial.send(user)
        serial.expect(console.PASSWORD, 60)
        serial.send(password, secret=True)
        serial.expect(console.SH, 240)
    return _shell(vm, serial, run, password, user)


def _shell(vm, serial, run, password, user="otter"):
    """The two conventional settings every scenario relies on, then a session."""
    time.sleep(0.5)
    serial.send("stty cols 200 rows 50 2>/dev/null || true")
    serial.expect(console.SH, 60)
    serial.send("cd /")
    serial.expect(console.SH, 60)
    session = Session(vm, serial, run, password, user=user)
    session.sudo_prime()
    return session


def attach(vm, run, password, user="otter", luks_passphrase=None):
    serial = console.Serial(vm.sock, run.path(f"{vm.ident}.console.log"))
    try:
        serial.send("")
        return login(vm, serial, run, password, user=user, luks_passphrase=luks_passphrase)
    except Exception:
        serial.close()
        raise
