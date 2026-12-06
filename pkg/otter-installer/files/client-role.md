# The client role

This machine is an otter **client**: it is on the tailnet, it has an admin
account, and that is all v0.1 builds. The rest of the role is GitHub #9.

## What the installer did

- joined the tailnet with the tag recorded in `/etc/otter/host.conf`
  (`OTTER_TAILSCALE_TAG`, `tag:raft-client`);
- wrote `/etc/otter/host.conf` with the role, the host name and the MagicDNS
  name, and no address of any other machine;
- installed `tailscale` (enabled), `openssh` (installed, **not** enabled) and
  `systemd-networkd`/`systemd-resolved` on DHCP.

## What #9 adds, and must not need from this installer

- **Discovery**: find servers by `tag:raft-server` through the Tailscale API or
  MagicDNS, never by a configured address. The convention is in design D8.
- **SSH** to the server's admin account over the tailnet. Nothing here enables
  sshd on the client; enable it if the box should be reachable, but #9's
  acceptance is about the *server* being reachable.
- **Capy's client** (desktop app or browser) for sessions. Sessions ride Capy's
  cloud, not the tailnet.

## What this role deliberately does not have

No holt, no kit, no agent user, no podman: those are the server role's, and
`/etc/otter/host.conf` is what tells the two apart.
