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

from . import identity, installer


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
    if vm.role == "server":
        key = ctx.key(step.get("key", "env:OTTER_TS_SERVER_AUTH_KEY"))
        ctx.run.add_secret(key)
    status = installer.install(vm, ctx.run, ctx.password, auth_key=key,
                               admin=ctx.user, fresh=ctx.args.fresh, iso=vm.iso)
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
    serial.note("pairing: a person approves the code in Capy; this console waits")
    serial.send("sudo otter-holt pair")
    try:
        serial.expect(r"(?:" + r"\[sudo\] password for [^:]*: " + r")", 20)
        serial.send(ctx.password, secret=True)
    except TimeoutError:
        pass
    serial.expect(r"Pair this machine with Capy|Waiting for approval|Code\s+", 300)
    m = serial.expect(r"Code\s+([A-Z0-9]{4}-[A-Z0-9]{4})", 180)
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

    seen = ""
    deadline = time.time() + timeout
    select = re.compile(rb"(?:\xe2\x97\x8b|\xe2\x97\x8f|\xe2\x9d\xaf)[^\n]{0,30}(?:Yes|No)")
    # otter-pair asks `[Y/n]` on stdin once the approval lands; an earlier flow
    # had dock ask with an inline select. Wait for whichever appears and answer
    # that one, instead of waiting for the shape this harness remembers.
    prompt = re.compile(rb"Accept it here and save the pairing\? \[Y/n\]: ")
    already = re.compile(rb"This machine is already paired; nothing to do")
    while time.time() < deadline:
        serial._pump(1.0)
        tail = serial.buf[-3000:]
        if prompt.search(tail):
            seen = "prompt"
            break
        if select.search(tail):
            seen = "select"
            break
        if already.search(tail):
            seen = "already"
            break
    if not seen:
        vm.stop()
        raise AssertionError(f"no approval and no pairing confirmation within {timeout:.0f}s; the VM was powered "
                             f"off from {vm.pidfile.name}. The code was {code}.")
    if seen == "already":
        serial.note("otter-holt pair reports this machine is already paired; the credential is the proof below")
    elif seen == "prompt":
        serial.note("otter-pair asks [Y/n]: Yes is the default")
        serial._write(b"y\r")
    else:
        serial.note("dock's inline select: move left to Yes, then Enter")
        serial._write(b"\x1b[D")
        time.sleep(1.5)
        serial._write(b"\r")
    serial.expect(r"Paired|paired|Connected|Pairing declined|Error|error", 240)
    time.sleep(5)
    serial.intr()
    try:
        serial.expect(r"\[[A-Za-z0-9_.-]+@[A-Za-z0-9_.-]+ [^\]]*\][$#] ", 120)
    except TimeoutError:
        vm.stop()
        raise AssertionError("paired, but dock held the console; the VM was powered off from its pidfile")
    check = guest.run(
        f"OTTER_CRED_MARK={mark}; "
        "sudo -n test -f /var/lib/otter/kits/kit-1/home/dock/credential.json "
        '&& echo "OTTER-CRED-$OTTER_CRED_MARK"',
        timeout=60)
    if f"OTTER-CRED-{mark}" not in check.output:
        raise AssertionError(f"no pairing credential after the confirmation:\n{check.output}")
    ctx.state[f"paired:{vm.ident}"] = True
    return f"paired with code {code}"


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
