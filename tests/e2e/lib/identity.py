"""Who the server thinks the client is, which is the only honest reachability test.

QEMU slirp sends guest traffic out through the host, so once a guest drops off
the tailnet a connection to a 100.x address can still succeed - the *host's*
tailscaled answers it. A scenario that only checks an exit status would call that
a pass. So a join is proved by the source address the server saw (``SSH_CLIENT``)
being the guest's own tailnet address, and a revoke is proved by that same probe
either failing or arriving as somebody else.
"""

import json
import re
import time

GUEST_HOSTS = "/tmp/otter-e2e/known_hosts"
REMOTE = "'echo OTTER_USER=$(id -un); echo OTTER_SSH_CLIENT=$SSH_CLIENT'"


def tailscale_state(guest):
    res = guest.run(
        "sudo -n tailscale status --json | jq -c "
        "'{state:(.BackendState//\"\"),tags:(.Self.Tags//[]),ips:(.Self.TailscaleIPs//[]),dns:(.Self.DNSName//\"\")}'",
        timeout=60)
    if res.code != 0:
        return {"state": "", "tags": [], "ips": [], "dns": "", "error": res.output.strip()}
    try:
        state = json.loads(res.output.strip().splitlines()[-1])
    except (ValueError, IndexError):
        return {"state": "", "tags": [], "ips": [], "dns": "", "error": res.output.strip()}
    return state


def own_ip(guest):
    res = guest.run("sudo -n tailscale ip -4 | head -n1", timeout=60)
    for line in res.output.splitlines():
        line = line.strip()
        if re.fullmatch(r"\d{1,3}(?:\.\d{1,3}){3}", line):
            return line
    return ""


def server_target(guest, prefer=None):
    res = guest.run("otter-client find --json | jq -c '.[]'", timeout=120)
    if res.code != 0:
        raise AssertionError(f"otter-client find failed ({res.code}):\n{res.output}")
    rows = []
    for line in res.output.splitlines():
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            rows.append(json.loads(line))
        except ValueError:
            continue
    if not rows:
        raise AssertionError(f"no server carries tag:raft-server in otter-client find:\n{res.output}")
    if prefer:
        matches = [r for r in rows
                   if r.get("host") == prefer or str(r.get("name", "")).split(".")[0] == prefer]
        if not matches:
            raise AssertionError(f"{prefer} is not in otter-client find:\n{res.output}")
        if not matches[0].get("online"):
            raise AssertionError(f"{prefer} is offline in otter-client find:\n{res.output}")
        return matches[0]
    online = [r for r in rows if r.get("online")]
    if not online:
        raise AssertionError(f"no online server in otter-client find:\n{res.output}")
    online.sort(key=lambda r: r.get("name", ""))
    return online[0]


def _parse_probe(res):
    source = ""
    user = ""
    for line in res.output.splitlines():
        if line.startswith("OTTER_SSH_CLIENT="):
            source = line.split("=", 1)[1].strip()
        elif line.startswith("OTTER_USER="):
            user = line.split("=", 1)[1].strip()
    return {
        "exit": res.code,
        "user": user,
        "ssh_client": source,
        "source_ip": source.split()[0] if source.split() else "",
        "output": res.output.strip(),
    }


def probe(guest, target, timeout=40):
    guest.run("mkdir -p /tmp/otter-e2e && chmod 700 /tmp/otter-e2e", timeout=60)
    ssh = (f"timeout {timeout + 10} ssh -o BatchMode=yes -o ConnectTimeout={timeout // 2} "
           "-o ConnectionAttempts=1 -o StrictHostKeyChecking=accept-new "
           f"-o UserKnownHostsFile={GUEST_HOSTS} -o GlobalKnownHostsFile=/dev/null -o LogLevel=ERROR "
           f"root@{target} {REMOTE} 2>&1")
    res = guest.run(ssh, timeout=timeout + 30)
    parsed = _parse_probe(res)
    parsed["transport"] = "openssh"
    if parsed["exit"] == 0 and parsed["source_ip"]:
        return parsed
    ts = (f"timeout {timeout + 15} tailscale ssh root@{target} {REMOTE} 2>&1")
    res2 = guest.run(ts, timeout=timeout + 45)
    parsed2 = _parse_probe(res2)
    parsed2["transport"] = "tailscale-ssh"
    parsed2["openssh"] = {"exit": parsed["exit"], "output": parsed["output"]}
    if parsed2["exit"] == 0 and parsed2["source_ip"]:
        return parsed2
    return parsed2


def assert_own(guest, target):
    state = tailscale_state(guest)
    ip = own_ip(guest)
    seen = probe(guest, target)
    if not ip:
        raise AssertionError(f"the guest reports no tailnet address; state={state}")
    if seen["exit"] != 0:
        raise AssertionError(f"the client could not reach {target} ({seen['transport']} exit {seen['exit']}):\n{seen['output']}")
    if seen["source_ip"] != ip:
        raise AssertionError(
            f"the server saw {seen['ssh_client']!r}, not this guest's own tailnet address {ip}: "
            "the answer came through something else (slirp NAT through the host is the usual cause)")
    return {"own_ip": ip, "seen": seen, "state": state}


def is_joined(guest, tag="tag:raft-client"):
    state = tailscale_state(guest)
    return state.get("state") == "Running" and tag in state.get("tags", [])


def assert_foreign(guest, target, own_ip, host_ip="", timeout=20, attempts=3):
    """Return the probe that proves this guest is no longer the one reaching in.

    A revoked node must either fail to answer or arrive as a different address.
    The host's address is recorded when the host is on the same tailnet, because
    that is what a slirp-NATed answer should look like.
    """
    history = []
    for _ in range(attempts):
        state = tailscale_state(guest)
        seen = probe(guest, target, timeout=timeout)
        history.append(seen)
        if seen["exit"] != 0:
            return {"verdict": "unreachable", "own_ip": own_ip, "seen": seen, "state": state, "host_ip": host_ip}
        if seen["source_ip"] and seen["source_ip"] != own_ip:
            verdict = "foreign"
            if host_ip and seen["source_ip"] == host_ip:
                verdict = "host"
            return {"verdict": verdict, "own_ip": own_ip, "seen": seen, "state": state, "host_ip": host_ip}
        time.sleep(5)
    raise AssertionError(
        f"after revoke, {guest.vm.ident} still reached {target} as its own tailnet address {own_ip}; "
        f"the revoke did not take effect. Probes:\n" + "\n".join(p["output"] for p in history))
