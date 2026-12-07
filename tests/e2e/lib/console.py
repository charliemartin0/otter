"""The serial console of a QEMU guest, as a place to type and read.

The guest tty has ICRNL off, so every line is sent with LF. The console is a
UNIX socket, so attaching and detaching never disturbs a running VM: a scenario
can log in, run a command, and come back after a reboot.

Two things are deliberately hidden from the transcript: a secret is typed with
``secret=True`` (the log says input happened, never what it was), and the exit
code of every command is read back through a marker the shell prints, so a test
can assert on it rather than on a paragraph of output.
"""

import hashlib
import os
import re
import select
import socket
import time
import uuid

SH = r"\[[A-Za-z0-9_.-]+@[A-Za-z0-9_.-]+ [^\]]*\][$#] "
LOGIN = r"[A-Za-z0-9_.-]+ login: "
PASSWORD = r"(?:password for [^:]*: |Password: |\[sudo\] password for [^:]*: )"
DRIVER = re.compile(r"\[\[driver[^\]]*\]\]")
RC = re.compile(r"__OTTER_RC=(\d+)")


class Result:
    def __init__(self, output, code, seconds=0.0):
        self.output = output
        self.code = code
        self.seconds = seconds

    def line(self, marker):
        for raw in reversed(self.output.splitlines()):
            if marker in raw:
                return raw.split(marker, 1)[1].strip()
        return ""

    def expect(self, pattern, what=""):
        m = re.search(pattern, self.output, re.MULTILINE)
        if not m:
            raise AssertionError(f"{what or pattern!r} not found in output:\n{self.output}")
        return m

    def __repr__(self):
        return f"<Result exit={self.code} {len(self.output)} bytes>"


class Serial:
    def __init__(self, path, log_path):
        self.path = str(path)
        self.logpath = str(log_path)
        self.fh = open(self.logpath, "ab", buffering=0)
        self.sock = None
        last = None
        for _ in range(300):
            try:
                s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                s.connect(self.path)
                self.sock = s
                break
            except OSError as exc:
                last = exc
                time.sleep(0.2)
        if self.sock is None:
            raise RuntimeError(f"could not attach to serial console {self.path}: {last}")
        self.buf = b""

    def _write(self, data):
        self.sock.sendall(data)

    def _pump(self, timeout):
        ready, _, _ = select.select([self.sock], [], [], timeout)
        if not ready:
            return False
        chunk = self.sock.recv(65536)
        if not chunk:
            raise EOFError("serial console closed")
        self.buf += chunk
        self.fh.write(chunk)
        return True

    def _size(self):
        try:
            return os.path.getsize(self.logpath)
        except OSError:
            return 0

    def _slice(self, start):
        with open(self.logpath, "rb") as fh:
            fh.seek(start)
            raw = fh.read()
        text = raw.decode("utf-8", "replace")
        text = re.sub(r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b\[[0-9;?]*[a-zA-Z]|\x1b[=>]|\x1b\(B|\r", "", text)
        return "\n".join(ln for ln in text.splitlines() if not DRIVER.search(ln))

    def expect(self, pattern, timeout=120):
        rx = re.compile(pattern.encode() if isinstance(pattern, str) else pattern)
        deadline = time.time() + timeout
        while True:
            m = rx.search(self.buf)
            if m:
                self.buf = self.buf[m.end():]
                return m
            if time.time() > deadline:
                tail = self.buf[-4000:].decode("utf-8", "replace")
                raise TimeoutError(f"timed out after {timeout}s waiting for {pattern!r}\n"
                                   f"--- console tail ---\n{tail}")
            self._pump(min(1.0, max(0.05, deadline - time.time())))

    def note(self, text):
        self.fh.write(("\n[[driver]] " + text + "\n").encode())

    def intr(self):
        self.fh.write(b"\n[[driver sends ^C]]\n")
        self._write(b"\x03")

    def eof(self):
        """Ctrl-D: end the program waiting on this console without killing it."""
        self.fh.write(b"\n[[driver sends ^D]]\n")
        self._write(b"\x04")

    def send(self, line, secret=False, eol="\n"):
        self.fh.write(b"\n[[driver sends hidden input]]\n" if secret
                      else ("\n[[driver sends]] " + line.replace("\n", "\\n") + "\n").encode())
        self._write((line + eol).encode())

    def read_secret(self, var, value, timeout=120):
        """Set a shell variable from a secret, typed only once the shell reads it.

        Two things this gets right that a plain ``send`` does not. The tty echo
        is turned off by the command line before it blocks, and the value is
        typed only after the shell has printed a per-call token: so the secret
        cannot be echoed into the transcript and cannot overtake the ``read``.
        The token is expanded by the shell, so the literal copy in the echoed
        command (``$TAG``) never matches the copy the shell prints.

        The variable is read back as a sha256, so a secret that arrived empty or
        truncated raises here instead of leaving the installer without its key.
        """
        if not value:
            raise ValueError(f"{var}: refusing to set an empty secret")
        token = uuid.uuid4().hex[:12]
        digest = hashlib.sha256(value.encode()).hexdigest()
        self.send(
            f"stty -echo; TAG={token}; printf 'OTTER-READ-%s\\n' \"$TAG\"; "
            f"IFS= read -r {var}; stty echo; export {var}; "
            f"if [ -z \"${{{var}}}\" ]; then printf 'OTTER-SECRET-%s-EMPTY\\n' \"$TAG\"; "
            f"else printf 'OTTER-SECRET-%s=%s\\n' \"$TAG\" "
            f"\"$(printf %s \"${{{var}}}\" | sha256sum | cut -d' ' -f1)\"; fi"
        )
        self.expect(rf"OTTER-READ-{token}", timeout)
        self.send(value, secret=True)
        m = self.expect(rf"OTTER-SECRET-{token}-EMPTY|OTTER-SECRET-{token}=([0-9a-f]{{64}})", timeout)
        if m.group(0).endswith(b"-EMPTY"):
            raise RuntimeError(f"{var}: the guest read an empty value; the secret did not take")
        got = m.group(1).decode()
        if got != digest:
            raise RuntimeError(f"{var}: the guest holds sha256 {got}, not {digest}; "
                               "the secret did not arrive intact")
        self.expect(SH, timeout)

    def _until_prompt(self, password, timeout):
        deadline = time.time() + timeout
        while True:
            m = self.expect(r"(?:" + PASSWORD + r"|" + SH + ")", max(1, deadline - time.time()))
            if m.group(0).endswith(b": "):
                if password is None:
                    raise RuntimeError("the guest asked for a password and none was supplied")
                self.send(password, secret=True)
                continue
            return

    def run(self, cmd, password=None, timeout=300):
        started = time.time()
        start = self._size()
        self.send(cmd)
        self._until_prompt(password, timeout)
        out = self._slice(start)
        mark = self._size()
        self.send("printf '__OTTER_RC=%d\\n' \"$?\"")
        self._until_prompt(password, 30)
        tail = self._slice(mark)
        m = RC.search(tail)
        code = int(m.group(1)) if m else -1
        out = self._clean(out, cmd)
        return Result(out, code, time.time() - started)

    def timed(self, cmd, password=None, timeout=900):
        started = time.time()
        out = self.run("time " + cmd, password=password, timeout=timeout)
        return out, time.time() - started

    def _clean(self, text, cmd):
        lines = text.splitlines()
        if lines and cmd in lines[0]:
            lines = lines[1:]
        while lines and re.search(SH + r"$", lines[-1]):
            lines[-1] = re.sub(SH + r"$", "", lines[-1])
            if lines[-1]:
                break
            lines.pop()
        return "\n".join(lines).strip("\n")

    def close(self, note=True):
        if self.sock is not None:
            self.sock.close()
            self.sock = None
        if not self.fh.closed:
            if note:
                self.fh.write(b"\n[[driver detached; the VM keeps running]]\n")
            self.fh.close()
