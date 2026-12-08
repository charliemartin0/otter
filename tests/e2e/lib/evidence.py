"""One run directory, and the discipline that goes in it.

Every scenario writes what it did: the host actions, each guest command with its
output and exit code, each VM's serial console, and a machine-readable summary.
Secrets are redacted on the way in and again over the whole directory on the way
out, so a run can be read, attached to an issue and archived without a key in it.
"""

import json
import os
import re
import shutil
import time
from datetime import datetime, timezone
from pathlib import Path

TSKEY = re.compile(r"tskey-[A-Za-z0-9_.-]+")
APIKEY = re.compile(r"(API key )[A-Za-z0-9_.-]+")
# A GitHub token, fine-grained (github_pat_…) or classic (ghp_, gho_, …): the
# github scenario types one at the first boot's hidden prompt, and a console log
# is evidence, not a place to keep a credential.
GHTOKEN = re.compile(r"github_pat_[A-Za-z0-9_]+|gh[pousr]_[A-Za-z0-9]+")


def utcnow():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def stamp():
    return datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")


def redact(text, secrets=()):
    text = TSKEY.sub("tskey-REDACTED", text)
    text = APIKEY.sub(r"\1REDACTED", text)
    text = GHTOKEN.sub("github-token-REDACTED", text)
    for value in secrets:
        if value and len(value) >= 8:
            text = text.replace(value, "<redacted-secret>")
    return text


class Run:
    def __init__(self, scenario, root, meta=None):
        self.scenario = scenario
        self.dir = Path(root)
        self.dir.mkdir(parents=True, exist_ok=True)
        self.started = utcnow()
        self.started_epoch = time.time()
        self.meta = {"scenario": scenario.get("name"), "started": self.started, **(meta or {})}
        self.steps = []
        self.secrets = []
        self._commands = open(self.dir / "commands.log", "a", buffering=1)
        self.write_meta()
        self.host(f"run directory {self.dir}")

    def path(self, name):
        return self.dir / name

    def add_secret(self, value):
        if value and value not in self.secrets:
            self.secrets.append(value)

    def host(self, line, output=None, code=None, seconds=None):
        self._record("host", line, output, code, seconds)

    def command(self, vm, cmd, output, code, seconds):
        self._record(vm, cmd, output, code, seconds)

    def note(self, line):
        self._commands.write(f"{utcnow()}  --  {redact(line, self.secrets)}\n")

    def _record(self, who, line, output, code, seconds):
        row = [f"{utcnow()}  {who}$ {redact(line, self.secrets)}"]
        if output:
            row.append(redact(output.rstrip(), self.secrets))
        if code is not None:
            row.append(f"--- exit {code}" + (f" ({seconds:.1f}s)" if seconds is not None else ""))
        self._commands.write("\n".join(row) + "\n\n")

    def step(self, name, status, seconds, detail=""):
        self.steps.append({"step": name, "status": status, "seconds": round(seconds, 1), "detail": redact(detail, self.secrets)})
        self.write_meta()

    def write_meta(self):
        self.meta["steps"] = self.steps
        tmp = self.dir / "run.json.tmp"
        tmp.write_text(json.dumps(self.meta, indent=2) + "\n")
        os.replace(tmp, self.dir / "run.json")

    def write_summary(self, ok, detail=""):
        lines = [
            f"scenario   {self.meta.get('scenario')}",
            f"result     {'PASS' if ok else 'FAIL'}",
            f"started    {self.started}",
            f"finished   {utcnow()}",
            f"duration   {time.time() - self.started_epoch:.0f}s",
            f"iso        {self.meta.get('iso', '?')}",
            f"iso sha256 {self.meta.get('iso_sha256', '?')}",
            f"kvm        {self.meta.get('kvm', '?')}",
        ]
        if detail:
            lines += ["", detail]
        lines += ["", "steps:"]
        for s in self.steps:
            lines.append(f"  {s['status']:<6} {s['seconds']:>7.1f}s  {s['step']}" + (f"  ({s['detail']})" if s["detail"] else ""))
        lines += ["", "evidence:"]
        for p in sorted(self.dir.rglob("*")):
            if p.is_file():
                lines.append(f"  {p.relative_to(self.dir)}  ({p.stat().st_size} bytes)")
        text = "\n".join(lines) + "\n"
        (self.dir / "summary.txt").write_text(redact(text, self.secrets))
        self.finish(ok)

    def finish(self, ok):
        self.meta["result"] = "pass" if ok else "fail"
        self.meta["finished"] = utcnow()
        self.meta["seconds"] = round(time.time() - self.started_epoch, 1)
        self.write_meta()
        self._commands.close()
        self.scrub()

    def scrub(self):
        for p in self.dir.rglob("*"):
            if not p.is_file():
                continue
            try:
                data = p.read_text(errors="replace")
            except OSError:
                continue
            cleaned = redact(data, self.secrets)
            if cleaned != data:
                p.write_text(cleaned)

    def collect(self, source, name):
        target = self.dir / name
        if Path(source) != target and Path(source).is_file():
            shutil.copy2(source, target)

