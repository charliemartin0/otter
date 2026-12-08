"""The step implementations a scenario names by ``do =``.

Everything that touches a guest's shell goes through here and lands in the run
directory. Steps share state through ``Context``: the minted key never leaves
memory (the console transcript is scrubbed at the end), and the server's MagicDNS
name is captured while it is reachable so the post-revoke probe targets the same
name instead of quietly failing to resolve.
"""

import json
import os
import re
import subprocess
import time
import uuid
from pathlib import Path

from . import console, guest as guestlib, identity, installer


class Context:
    def __init__(self, scenario, run, vms, args, password, user="otter"):
        self.scenario = scenario
        self.run = run
        self.vms = vms
        self.args = args
        self.password = password
        self.user = user
        self.sessions = {}
        self.keys = {}
        self.state = {}

    def vm(self, ident):
        try:
            return self.vms[ident]
        except KeyError:
            raise SystemExit(f"scenario names vm {ident!r}, which it does not define") from None

    def session(self, vm):
        if vm.ident not in self.sessions:
            raise AssertionError(f"{vm.ident}: no logged-in session (is there a boot step?)")
        return self.sessions[vm.ident]

    def key(self, ref):
        if not ref:
            raise SystemExit("a join step needs a key")
        if ref.startswith("mint:"):
            name = ref.split(":", 1)[1]
            if name not in self.keys:
                raise AssertionError(f"no minted key for {name!r}; a mint_client_key step must run first")
            return self.keys[name]
        if ref.startswith("env:"):
            value = os.environ.get(ref.split(":", 1)[1], "")
            if not value:
                raise SystemExit(f"{ref} is not set")
            return value
        return ref

    def host_ip(self):
        try:
            out = subprocess.run(["tailscale", "ip", "-4"], capture_output=True, text=True, timeout=10)
            return out.stdout.strip().splitlines()[0] if out.returncode == 0 and out.stdout.strip() else ""
        except (OSError, subprocess.SubprocessError):
            return ""


def _need_env(name):
    value = os.environ.get(name, "")
    if not value:
        raise SystemExit(f"{name} is not set; this scenario cannot run without it")
    return value


def step_install(ctx, step):
    vm = ctx.vm(step["vm"])
    key = None
    no_key = bool(step.get("allow_no_key"))
    if vm.role == "server":
        ref = step.get("key", "env:OTTER_TS_SERVER_AUTH_KEY")
        if no_key:
            # Still use a key that happens to be in the environment, but do not
            # require one: the installer is happy to leave the tailnet for the
            # first boot.
            key = os.environ.get(ref.split(":", 1)[-1]) or None
        else:
            key = ctx.key(ref)
        if key:
            ctx.run.add_secret(key)
    status = installer.install(vm, ctx.run, ctx.password, auth_key=key,
                               admin=ctx.user, fresh=ctx.args.fresh, iso=vm.iso,
                               require_key=not no_key)
    return status


def step_boot(ctx, step):
    vm = ctx.vm(step["vm"])
    ctx.sessions[vm.ident] = installer.boot(vm, ctx.run, ctx.password, user=ctx.user)
    return f"booted {vm.hostname}"


def step_run(ctx, step):
    vm = ctx.vm(step["vm"])
    res = ctx.session(vm).run(step["cmd"], sudo=step.get("sudo", False),
                              timeout=step.get("timeout", 600))
    if "expect_exit" in step and res.code != step["expect_exit"]:
        raise AssertionError(f"{vm.ident}$ {step['cmd']} exited {res.code}, expected {step['expect_exit']}:\n{res.output}")
    if step.get("save"):
        ctx.state[step["save"]] = res.output
    return f"exit {res.code}"


def step_sleep(ctx, step):
    time.sleep(float(step.get("seconds", 5)))
    return f"slept {step.get('seconds', 5)}s"


def step_set_raft_credential(ctx, step):
    vm = ctx.vm(step["vm"])
    client_id = _need_env("OTTER_TS_OAUTH_CLIENT_ID")
    secret = _need_env("OTTER_TS_OAUTH_CLIENT_SECRET")
    value = f"{client_id}:{secret}"
    ctx.run.add_secret(secret)
    ctx.run.add_secret(value)
    guest = ctx.session(vm)
    guest.secret_var("RAFTCRED", value)
    guest.run("printf '%s\\n' \"$RAFTCRED\" | sudo -n otter-raft rotate-credentials",
              timeout=180, check=True)
    guest.run("unset RAFTCRED")
    mode = guest.run("sudo -n otter-raft credential", timeout=60, check=True)
    if "oauth" not in mode.output:
        raise AssertionError(f"otter-raft is not in oauth mode:\n{mode.output}")
    return "minting mode oauth"


def step_mint_client_key(ctx, step):
    vm = ctx.vm(step["vm"])
    name = step.get("name") or step["vm"]
    guest = ctx.session(vm)
    target = step.get("for")
    if target and target in ctx.sessions and identity.is_joined(ctx.sessions[target]):
        ctx.run.note(f"{target} is already joined; not spending another key on {name}")
        return f"{target} already joined, no key minted"
    res = guest.run(f"sudo -n otter-raft add-client --name {name} --ttl 24h", timeout=240)
    ctx.run.add_secret(_extract_key(res.output) or "")
    if res.code != 0:
        raise AssertionError(f"add-client exited {res.code}:\n{res.output}")
    key = _extract_key(res.output)
    if not key:
        raise AssertionError(f"add-client printed no key:\n{res.output}")
    ctx.keys[name] = key
    ctx.run.note(f"minted one single-use key for {name}; it stays in memory and is scrubbed from the evidence")
    return f"key for {name} minted (not printed)"


def _extract_key(text):
    m = re.search(r"tskey-auth-[A-Za-z0-9_.-]+", text)
    return m.group(0) if m else ""


def step_join_client(ctx, step):
    vm = ctx.vm(step["vm"])
    guest = ctx.session(vm)
    if identity.is_joined(guest) and not step.get("force"):
        ctx.run.note(f"{vm.ident} is already on the tailnet with tag:raft-client; skipping a second join")
        return "already joined (cached disk)"
    key = ctx.key(step.get("key", "mint:" + vm.ident))
    ctx.run.add_secret(key)
    guest.secret_var("JOINKEY", key)
    res = guest.run("sudo -n otter-client join \"$JOINKEY\"", timeout=step.get("timeout", 900))
    guest.run("unset JOINKEY")
    if res.code != 0:
        raise AssertionError(f"otter-client join exited {res.code}:\n{res.output}")
    if "tag:raft-client" not in res.output:
        raise AssertionError(f"the join did not report tag:raft-client:\n{res.output}")
    guest.run("ps -ef | grep '[t]skey-auth' || echo no-key-in-argv", timeout=60)
    server_name = ctx.vms["server"].hostname if "server" in ctx.vms else ""
    if server_name:
        identity.server_target(guest, server_name)
        chosen = res.line("server:")
        if server_name not in chosen:
            ctx.run.note(f"otter-client join proved the path to {chosen!r}, not to {server_name}; "
                         "the source-identity step asserts this raft's own server")
    return "joined with the server-minted key"


def step_assert_tags(ctx, step):
    vm = ctx.vm(step["vm"])
    want = step.get("tag", "tag:raft-client")
    state = identity.tailscale_state(ctx.session(vm))
    ctx.state[f"tailnet:{vm.ident}"] = state
    if state.get("state") != "Running":
        raise AssertionError(f"{vm.ident}: tailscale backend state is {state.get('state')!r}, not Running")
    if want not in state.get("tags", []):
        raise AssertionError(f"{vm.ident}: the node carries {state.get('tags')}, not {want} (tags come from the key)")
    return f"{want}, backend Running"


def step_assert_source_identity(ctx, step):
    vm = ctx.vm(step["vm"])
    guest = ctx.session(vm)
    target = ctx.state.get("server_fqdn")
    if not target:
        prefer = ctx.vms["server"].hostname if "server" in ctx.vms else None
        row = identity.server_target(guest, prefer)
        target = row["name"]
        ctx.state["server_fqdn"] = target
        ctx.state["server_name"] = row.get("host", "")
    ctx.run.note(f"server for {vm.ident}: {target}")
    expect = step.get("expect", "own")
    if expect == "own":
        proof = identity.assert_own(guest, target)
        ctx.state[f"client_ip:{vm.ident}"] = proof["own_ip"]
        ctx.run.note(json.dumps({"source_identity": "own", "vm": vm.ident, **proof}, indent=2))
        return f"server saw this guest's own {proof['own_ip']}"
    own = ctx.state.get(f"client_ip:{vm.ident}", "")
    if not own:
        raise AssertionError(f"{vm.ident}: no recorded tailnet address from before the revoke")
    proof = identity.assert_foreign(guest, target, own, host_ip=ctx.host_ip(),
                                   timeout=step.get("timeout", 40))
    ctx.run.note(json.dumps({"source_identity": "after-revoke", "vm": vm.ident, **proof}, indent=2))
    return f"revoked guest {proof['verdict']} (own address {own} no longer arrives)"


def step_assert_clients_list(ctx, step):
    vm = ctx.vm(step["vm"])
    guest = ctx.session(vm)
    want = step.get("contains")
    absent = step.get("not_contains")
    deadline = time.time() + float(step.get("timeout", 60))
    last = ""
    while True:
        res = guest.run("sudo -n otter-raft clients", timeout=180)
        last = res.output
        ok = True
        if want and want not in last:
            ok = False
        if absent and absent in last:
            ok = False
        if ok or time.time() > deadline:
            break
        time.sleep(5)
    if want and want not in last:
        raise AssertionError(f"{want!r} is not in otter-raft clients:\n{last}")
    if absent and absent in last:
        raise AssertionError(f"{absent!r} is still in otter-raft clients:\n{last}")
    ctx.state[f"clients:{vm.ident}"] = last
    return "list matches" if want else f"no {absent}"


def step_revoke_client(ctx, step):
    vm = ctx.vm(step["vm"])
    name = step["name"]
    guest = ctx.session(vm)
    res = guest.run(f"sudo -n otter-raft revoke {name} --yes", timeout=240, check=True)
    if name not in res.output and "revoked" not in res.output.lower():
        ctx.run.note("revoke output did not name the client; the list assertion that follows is the proof")
    return f"revoked {name}"


def step_assert_revoked(ctx, step):
    vm = ctx.vm(step["vm"])
    guest = ctx.session(vm)
    own = ctx.state.get(f"client_ip:{vm.ident}", "")
    target = ctx.state.get("server_fqdn", "")
    if not own or not target:
        raise AssertionError("no pre-revoke address/name recorded; the positive step must run before the revoke")
    proof = identity.assert_foreign(guest, target, own, host_ip=ctx.host_ip(),
                                   timeout=step.get("timeout", 40))
    state = proof["state"]
    route = guest.run("ip -4 route show table all | grep -c '100\\.' || true", timeout=60)
    ctx.run.note(json.dumps({
        "vm": vm.ident,
        "verdict": proof["verdict"],
        "own_ip_before": own,
        "host_ip": proof["host_ip"],
        "tailnet_state_after": state,
        "hundred_routes": route.output.strip(),
    }, indent=2))
    if state.get("state") == "Running" and proof["verdict"] == "own":
        raise AssertionError(f"{vm.ident} still reaches the server as its own address; the revoke did not take")
    return f"gone: probe {proof['verdict']}"


def step_status(ctx, step):
    vm = ctx.vm(step["vm"])
    guest = ctx.session(vm)
    res = guest.run(
        "sudo -n otter-status --json > /tmp/otter-status.json 2>/tmp/otter-status.err; "
        "rc=$?; jq -c '[.checks[]|{name,status,summary}]' /tmp/otter-status.json 2>/dev/null || cat /tmp/otter-status.err; "
        "echo OTTER_STATUS_RC=$rc",
        timeout=step.get("timeout", 300))
    code_line = res.line("OTTER_STATUS_RC=")
    rc = int(code_line) if code_line else -1
    ctx.state[f"status:{vm.ident}"] = res.output
    checks = {}
    for raw in res.output.splitlines():
        raw = raw.strip()
        if not raw.startswith("["):
            continue
        try:
            for row in json.loads(raw):
                checks[row["name"]] = row
        except (ValueError, KeyError, TypeError):
            continue
    summary = ", ".join(f"{k}={v['status']}" for k, v in checks.items())
    ctx.run.note(f"{vm.ident}: otter-status exit {rc}: {summary}")

    if "expect_exit" in step and rc != step["expect_exit"]:
        raise AssertionError(f"{vm.ident}: otter-status exited {rc}, expected {step['expect_exit']}\n{res.output}")
    for name in step.get("checks_ok", []):
        got = checks.get(name, {}).get("status")
        if got != "ok":
            raise AssertionError(f"{vm.ident}: check {name!r} is {got!r}, not ok\n{res.output}")
    allowed = set(step.get("allow_warn", []))
    if allowed:
        unexpected = [k for k, v in checks.items() if v["status"] != "ok" and k not in allowed]
        warned = [k for k in allowed if checks.get(k, {}).get("status") != "ok"]
        if unexpected:
            raise AssertionError(f"{vm.ident}: checks {unexpected} are not ok ({summary})\n{res.output}")
        want = 1 if warned else 0
        if rc != want:
            raise AssertionError(f"{vm.ident}: otter-status exited {rc}, expected {want} ({summary})\n{res.output}")
        if warned:
            detail = "; ".join(f"{k}: {checks[k]['summary']}" for k in warned)
            ctx.run.note(f"{vm.ident}: tolerated a warn from {warned}: {detail}")
            return f"exit {rc}, tolerated warn: {detail}"
    if step.get("allow_unpaired"):
        if rc == 0:
            return "healthy"
        kit = checks.get("kit", {})
        device = checks.get("device", {})
        parked = kit.get("status") == "bad" and re.search(r"parked|holt is inactive", kit.get("summary", ""))
        unpaired = device.get("status") in ("unknown", "bad") and "not paired" in device.get("summary", "")
        others = [k for k, v in checks.items() if k not in ("kit", "device") and v["status"] != "ok"]
        if not (parked and unpaired and not others):
            raise AssertionError(f"{vm.ident}: otter-status exited {rc} for something other than an unpaired kit "
                                 f"({summary})\n{res.output}")
        return f"exit {rc}: everything ok except the unpaired kit (holt parked, no credential)"
    return f"exit {rc}"


def step_pair(ctx, step):
    vm = ctx.vm(step["vm"])
    guest = ctx.session(vm)
    serial = guest.serial
    # The console echoes the line it is sent, so a marker written literally in
    # the command matches its own echo and a fresh disk reads as cached. The
    # marker is built from a shell variable: the transcript holds the variable
    # name, only the shell's own output holds the value.
    mark = uuid.uuid4().hex[:8]
    paired = guest.run(
        f"OTTER_CACHED_MARK={mark}; "
        "sudo -n test -f /var/lib/otter/kits/kit-1/home/dock/credential.json "
        '&& echo "OTTER-CACHED-$OTTER_CACHED_MARK"',
        timeout=60)
    if f"OTTER-CACHED-{mark}" in paired.output:
        ctx.state[f"paired:{vm.ident}"] = True
        return "already paired (cached disk)"
    timeout = float(step.get("timeout", os.environ.get("PAIR_TIMEOUT", "900")))
    serial.note("pairing: a person approves the code in Capy; --yes answers otter-pair's own [Y/n]")
    # --yes answers otter-pair's local confirmation, not the Capy approval: no
    # program on this machine can approve its own code. Answering the prompt by
    # keystroke is what a previous run got wrong (the console tty has ICRNL off,
    # so `y\r` never ended the read and a real approval sat unread).
    serial.send("sudo otter-holt pair --yes")
    try:
        serial.expect(r"(?:" + r"\[sudo\] password for [^:]*: " + r")", 20)
        serial.send(ctx.password, secret=True)
    except TimeoutError:
        pass
    # `Code  <bold>XXXX-XXXX<reset>`: the bold is in the byte stream, so the
    # pattern steps over the escape sequences. One expect, not "Code" followed
    # by the code: the first marker consumes the word the second waits for, and
    # a real approval ($13:27, code TGSK-CQMN) was lost to exactly that.
    m = serial.expect(r"Code\s+(?:\x1b\[[0-9;]*m)*([A-Z0-9]{4}-[A-Z0-9]{4})", 300)
    code = m.group(1).decode()
    link = ""
    with open(serial.logpath, "rb") as fh:
        recent = fh.read()[-8000:].decode("utf-8", "replace")
    links = re.findall(r"https://capy\.ai/settings/devices/link#code=[A-Z0-9-]+", recent)
    if links:
        link = links[-1]
    ctx.run.note(f"PAIRING CODE {code}" + (f" at {link}" if link else ""))
    print(f"\n>>> APPROVAL NEEDED: pair this machine in Capy with code {code}", flush=True)
    if link:
        print(f">>> {link}", flush=True)

    # Wait for an outcome, and announce any fresh code otter-pair draws when one
    # expires - an approval is the one thing this harness cannot retry cheaply.
    seen = {code}
    code_rx = re.compile(rb"Code\s+(?:\x1b\[[0-9;]*m)*([A-Z0-9]{4}-[A-Z0-9]{4})")
    outcome = re.compile(rb"paired as|already paired|Pairing declined|nothing was saved|"
                         rb"codes expired|cannot be approved")
    declared = re.compile(rb"Pairing declined|nothing was saved|codes expired|cannot be approved")
    deadline = time.time() + timeout
    detail = b""
    while time.time() < deadline:
        serial._pump(1.0)
        for fresh in code_rx.findall(serial.buf[-4000:]):
            fresh = fresh.decode()
            if fresh not in seen:
                seen.add(fresh)
                ctx.run.note(f"PAIRING CODE {fresh} (a previous code expired)")
                print(f"\n>>> NEW CODE {fresh} (the previous one expired)", flush=True)
        found = outcome.search(serial.buf[-3000:])
        if found:
            detail = found.group(0)
            break
    if not detail:
        vm.stop()
        raise AssertionError(f"no approval and no pairing outcome within {timeout:.0f}s; the VM was powered "
                             f"off from {vm.pidfile.name}. The last code was {sorted(seen)[-1]}.")
    if declared.search(detail):
        vm.stop()
        raise AssertionError(f"otter-pair gave up: {detail.decode(errors='replace')}")
    serial.expect(console.SH, 120)
    check = guest.run(
        f"OTTER_CRED_MARK={mark}; "
        "sudo -n test -f /var/lib/otter/kits/kit-1/home/dock/credential.json "
        '&& echo "OTTER-CRED-$OTTER_CRED_MARK"',
        timeout=60)
    if f"OTTER-CRED-{mark}" not in check.output:
        raise AssertionError(f"no pairing credential after the confirmation:\n{check.output}")
    ctx.state[f"paired:{vm.ident}"] = True
    return f"paired with code {code}"


TOKEN_PROMPT = r"GitHub token \(input is not echoed[^)]*\): "


def step_github(ctx, step):
    """Drive the wizard's GitHub step and prove what it proved, from the guest.

    The token comes from OTTER_GITHUB_TOKEN and is typed only after the wizard's
    own prompt is on the console, so what reaches the tty is what the program's
    ``read -s`` is waiting for. It is registered as a run secret, so every line
    of the evidence is scrubbed of it — a console log is evidence, not a place to
    keep a credential.

    The step is re-opened with ``--redo``: a real first boot asks it once, and a
    person who skipped it (or a harness that declined it to get a login) comes
    back with exactly this. Everything after the prompt is asserted from the
    guest's own shell, not from the wizard's claims: --state, --prove,
    otter-secret list, and gh/git inside the kit as the agent user.
    """
    vm = ctx.vm(step["vm"])
    guest = ctx.session(vm)
    serial = guest.serial
    token = _need_env("OTTER_GITHUB_TOKEN")
    ctx.run.add_secret(token)
    timeout = int(step.get("timeout", 600))

    serial.note("wizard: re-opening the GitHub step as a second visit does (--redo --step github)")
    serial.send("sudo -n otter-first-boot --redo --step github")
    serial.expect(TOKEN_PROMPT, 180)
    # read -s turns the tty echo off when the read starts; typing only after the
    # prompt is on the console is what makes "the value is not echoed" a real
    # claim rather than a race the harness happened to win.
    time.sleep(0.5)
    serial.send(token, secret=True)
    serial.expect(r"github: verified inside the kit", timeout)
    serial.expect(console.SH, 60)

    prove = guest.run("sudo -n otter-holt token --prove", timeout=300)
    m = re.search(r"prove=ok repo=(\S+)", prove.output)
    if not m:
        raise AssertionError(f"{vm.ident}: otter-holt token --prove did not pass:\n{prove.output}")
    repo = m.group(1)

    state = guest.run("sudo -n otter-holt token --state", timeout=120)
    for want in ("stored=present", "loaded=yes", "mode=600", "dir_mode=700"):
        if want not in state.output:
            raise AssertionError(f"{vm.ident}: token --state does not say {want}:\n{state.output}")

    listing = guest.run("sudo -n otter-secret list", timeout=120)
    if "github-token" not in listing.output:
        raise AssertionError(f"{vm.ident}: otter-secret list does not show the github-token:\n{listing.output}")
    if token[:12] in listing.output:
        raise AssertionError(f"{vm.ident}: otter-secret list printed a prefix of the token")

    # The guest echoes the command it is sent, so the uid is the last line that
    # is nothing but digits, not "the output".
    raw = guest.run("id -u otter-agent", timeout=60).output
    uid = next((line.strip() for line in reversed(raw.splitlines()) if line.strip().isdigit()), "")
    if not uid:
        raise AssertionError(f"{vm.ident}: otter-agent has no uid: {raw!r}")
    as_agent = f"sudo -n env XDG_RUNTIME_DIR=/run/user/{uid} runuser -u otter-agent --"

    gh = guest.run(f"{as_agent} podman exec kit gh auth status", timeout=180)
    if "Logged in to github.com" not in gh.output:
        raise AssertionError(f"{vm.ident}: gh is not logged in inside the kit as the agent user:\n{gh.output}")

    lsr = guest.run(f"{as_agent} podman exec kit git ls-remote --heads https://github.com/{repo}", timeout=300)
    refs = [ln for ln in lsr.output.splitlines() if "\trefs/heads/" in ln]
    if not refs:
        raise AssertionError(f"{vm.ident}: git ls-remote read no heads from {repo} inside the kit:\n{lsr.output}")

    again = guest.run("sudo -n otter-first-boot --step github", timeout=120)
    if "already has a token" not in again.output:
        raise AssertionError(f"{vm.ident}: a stored token was not recognised as stored:\n{again.output}")
    return f"prove=ok {repo} ({len(refs)} refs), gh logged in as the agent user, list shows the entry"


def step_reboot(ctx, step):
    """Power-cycle the guest and assert the first boot does not ask again.

    A cold boot (stop, start, attach) rather than `reboot` from inside: the
    attach path is the one every other step uses, and the reboot-in-place path
    has to fight qemu's chardev across the guest's reset. The wizard holds the
    serial console with ``Before=serial-getty@ttyS0``, so a second boot that
    asked anything would print the question before the login prompt - that is
    what the console log between the two is checked for.
    """
    vm = ctx.vm(step["vm"])
    guest = ctx.session(vm)
    log = Path(guest.serial.logpath)
    before = log.stat().st_size if log.exists() else 0
    guest.serial.close(note=False)
    vm.stop()
    vm.start(boot="c", iso=None, no_reboot=False)
    ctx.sessions[vm.ident] = guestlib.attach(vm, ctx.run, ctx.password, user=ctx.user)
    text = log.read_text(errors="replace")[before:]
    asked = [ask for ask in guestlib.WIZARD_ASKED if ask in text]
    if asked:
        raise AssertionError(f"{vm.ident}: a second boot asked {asked[0]!r} again")
    return "power-cycled; the first boot did not ask again"


STEPS = {
    "install": step_install,
    "boot": step_boot,
    "run": step_run,
    "sleep": step_sleep,
    "set_raft_credential": step_set_raft_credential,
    "mint_client_key": step_mint_client_key,
    "join_client": step_join_client,
    "assert_tags": step_assert_tags,
    "assert_source_identity": step_assert_source_identity,
    "assert_clients_list": step_assert_clients_list,
    "assert_revoked": step_assert_revoked,
    "revoke_client": step_revoke_client,
    "status": step_status,
    "pair": step_pair,
    "github": step_github,
    "reboot": step_reboot,
}


def label_for(step):
    label = step.get("do", "?")
    if step.get("vm"):
        label = f"{step['vm']}:{label}"
    if step.get("do") == "run" and step.get("cmd"):
        label += f" `{step['cmd']}`"
    return label


def run_step(ctx, step):
    started = time.time()
    detail = STEPS[step["do"]](ctx, step)
    ctx.run.step(label_for(step), "ok", time.time() - started, detail)
    return detail
