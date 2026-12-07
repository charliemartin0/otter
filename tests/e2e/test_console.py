#!/usr/bin/env python3
"""Tests for the serial-console driver: no QEMU, a real pty, a real bash.

The bug these exist for: the install driver typed a secret the instant it had
written the command line, so the shell could still be reading the *previous*
line, and it then trusted a marker that also appeared in the echoed command.
Nothing asserted that the read prompt had been observed, so a lost secret looked
exactly like a successful one until the installer never started.

    python3 tests/e2e/test_console.py -v

``test_secret_is_sent_only_after_the_shell_asks`` fails against the driver this
fixes; the rest prove that a secret which arrives empty or truncated is an
error, not a silent no-op.
"""

import fcntl
import hashlib
import os
import pty
import re
import select
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

from lib import console, guest, installer  # noqa: E402


class PtyGuest:
    """A bash on a pty, reachable through a UNIX socket like QEMU's serial.

    The socket is the seam ``console.Serial`` attaches to; a thread relays it to
    the pty master, so the driver sees the bytes a guest's serial console would
    produce, through the same line discipline.
    """

    PROMPT = "[root@guest ~]# "

    def __init__(self, root):
        self.root = Path(root)
        self.sock = self.root / "console.sock"
        self.master, self.slave = pty.openpty()
        fcntl.ioctl(self.slave, termios.TIOCSWINSZ, struct.pack("HHHH", 50, 200, 0, 0))
        env = {**os.environ, "PS1": self.PROMPT, "TERM": "dumb", "PROMPT_COMMAND": ""}

        def become_session():
            os.setsid()
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)

        self.proc = subprocess.Popen(
            ["bash", "--norc", "--noprofile", "-i"],
            stdin=self.slave, stdout=self.slave, stderr=self.slave,
            env=env, preexec_fn=become_session, close_fds=True)
        os.close(self.slave)
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.listener.bind(str(self.sock))
        self.listener.listen(1)
        self.conn = None
        self.stopped = threading.Event()
        self.thread = threading.Thread(target=self._relay, daemon=True)
        self.thread.start()

    def _relay(self):
        conn, _ = self.listener.accept()
        self.conn = conn
        try:
            while not self.stopped.is_set():
                ready, _, _ = select.select([conn, self.master], [], [], 0.2)
                for src in ready:
                    data = src.recv(65536) if src is conn else os.read(self.master, 65536)
                    if not data:
                        return
                    if src is conn:
                        os.write(self.master, data)
                    else:
                        conn.sendall(data)
        except OSError:
            return
        finally:
            conn.close()

    def close(self):
        self.stopped.set()
        try:
            self.listener.close()
        except OSError:
            pass
        if self.conn is not None:
            try:
                self.conn.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            self.conn.close()
        self.proc.terminate()
        try:
            self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait(timeout=5)
        try:
            os.close(self.master)
        except OSError:
            pass


class Watched(console.Serial):
    """A Serial that records what was written and what it waited for."""

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.events = []
        self.truncate = 0

    def send(self, line, secret=False, eol="\n"):
        if secret and self.truncate:
            line = line[:-self.truncate]
        self.events.append(("secret" if secret else "line", time.monotonic(),
                            "<hidden>" if secret else line))
        super().send(line, secret=secret, eol=eol)

    def expect(self, pattern, timeout=120):
        match = super().expect(pattern, timeout)
        self.events.append(("saw", time.monotonic(), os.fsdecode(match.group(0))))
        return match


class DriverTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.guest = PtyGuest(self.root)
        self.serial = Watched(self.guest.sock, self.root / "console.log")
        self.addCleanup(self.serial.close, False)
        self.addCleanup(self.guest.close)
        self.serial.expect(console.SH, 30)
        self.serial.run("true", timeout=30)
        if self.serial.events[-1][0] != "saw" or not self.serial.events[-1][2].endswith("# "):
            self.fail(f"the pty guest is not at a shell prompt: {self.serial.events}")
        self.serial.events.clear()

    def shell_digest(self, var):
        res = self.serial.run(f'printf %s "${{{var}}}" | sha256sum', timeout=30)
        self.assertEqual(res.code, 0, res.output)
        found = re.search(r"\b([0-9a-f]{64})\b", res.output)
        self.assertIsNotNone(found, f"no digest in the shell's answer: {res.output!r}")
        return found.group(1)

    def assert_waited_before_secret(self):
        kinds = [event[0] for event in self.serial.events]
        self.assertIn("secret", kinds, f"the driver never typed the secret: {kinds}")
        index = len(kinds) - 1 - kinds[::-1].index("secret")
        self.assertGreater(index, 0, "the secret was the first thing written")
        self.assertEqual(self.serial.events[index - 1][0], "saw",
                         f"the driver typed the secret without waiting for the guest: {kinds}")

    def test_secret_is_sent_only_after_the_shell_asks(self):
        value = "tskey-auth-test-0123456789abcdefghij"
        installer._set_secret(self.serial, "OTTER_TS_SERVER_AUTH_KEY", value)
        self.assert_waited_before_secret()
        self.assertEqual(self.shell_digest("OTTER_TS_SERVER_AUTH_KEY"),
                         hashlib.sha256(value.encode()).hexdigest(),
                         "the guest does not hold the value that was sent")
        self.assertNotIn(value, (self.root / "console.log").read_text(errors="replace"),
                         "the secret reached the transcript")
        stty = self.serial.run("stty -a", timeout=30).output
        self.assertRegex(stty, r"(?:^|\s)echo(?:\s|$)", "the driver left the console with its echo off")

    def test_marker_in_the_echoed_command_is_not_the_prompt(self):
        """A token printed by the command is the only one the driver accepts.

        The command line is echoed with `$TAG` unexpanded; the shell prints the
        expanded token. A driver that matched the echo would send at once.
        """
        installer._set_secret(self.serial, "TOKEN_PROOF", "value-with-a-known-digest")
        echoed = [event for event in self.serial.events if event[0] == "line"]
        self.assertTrue(echoed, "the command line was never sent")
        self.assertIn("$TAG", echoed[0][2], "the prompt token is not shell-generated")
        self.assert_waited_before_secret()

    def test_a_truncated_secret_is_an_error(self):
        self.serial.truncate = 4
        with self.assertRaises(RuntimeError) as caught:
            installer._set_secret(self.serial, "TRUNCATED", "tskey-auth-truncated-value-0001")
        self.assertIn("did not arrive intact", str(caught.exception))

    def test_an_empty_secret_is_refused(self):
        with self.assertRaises(ValueError):
            installer._set_secret(self.serial, "EMPTY_SECRET", "")

    def test_session_secret_var_waits_for_the_prompt(self):
        session = guest.Session(StubVM(), self.serial, StubRun(), "ottertest123")
        value = "tskey-auth-client-0123456789"
        session.secret_var("JOINKEY", value)
        self.assert_waited_before_secret()
        self.assertEqual(self.shell_digest("JOINKEY"), hashlib.sha256(value.encode()).hexdigest())
        self.assertNotIn(value, (self.root / "console.log").read_text(errors="replace"))


class StubVM:
    ident = "guest"


class StubRun:
    def command(self, *_args, **_kwargs):
        pass


if __name__ == "__main__":
    unittest.main()
