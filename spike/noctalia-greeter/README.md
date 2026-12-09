# Noctalia Greeter spike

The cheapest of the three Noctalia shapes, on an installed Otter client: swap
SDDM for `greetd` + Noctalia Greeter. 9 packages, 3.2 MiB download, 9.6 MiB
installed, 3.4 MB compressed, against the 5.3 MiB SDDM it replaces.

The plan, the measured pricings and the KWin findings are in
[`plans/noctalia-client.md`](../../plans/noctalia-client.md).

## What is here

| File | What it is |
| --- | --- |
| `switch.sh` | `swap` installs greetd + the greeter and points greetd at it; `rollback` puts SDDM back. Idempotent, and it never removes SDDM |
| `greetd-config.toml` | the six lines `/etc/greetd/config.toml` becomes |
| `greeter.toml` | optional `/var/lib/noctalia-greeter/greeter.toml`: default user and session, and the clock/power placement matching `docs/desktop-identity.md` |

## Run it

On an installed client:

```sh
sudo ./switch.sh swap
sudo reboot
```

Back out:

```sh
sudo ./switch.sh rollback
sudo reboot
```

## What was proved — and what was not

**The greeter was not booted.** `switch.sh` has never been run end to end; treat
it as a reviewed draft.

Proved in QEMU/KVM from `otter-2026.12.08-x86_64.iso`
(`41ac2cef76df384284f87c66bb725a43a702404d5bf27f7e4dcabb10aead7d69`, CI run
48180682078, main `9d1746b`): the client role installs in 240 s and boots to
SDDM; logging in lands in a Plasma Wayland session with `otter-branding`
applied; the Plasma lock screen engages. The screenshots of those screens existed
and were lost with the spike VM's disk, so they are described in
[`plans/noctalia-client.md`](../../plans/noctalia-client.md) §9 rather than shown.

The greeter boot stalled on the guest, not on Noctalia: the live ISO's `pacman`
cannot sync (0-byte `cachyos.db.sig`, then a full overlay), and on the installed
client `sudo` rejected the correct password while `su` accepted it (probably a
`pam_faillock` lockout from mistyped attempts). Both are written up in §9.


## The two things the VM workaround is for

The live image as built from `9d1746b` cannot install on this VM without help,
for two reasons that are not Noctalia's:

1. `lib/network.sh`'s `network_in_live_env` calls `otter-wifi status --quiet`,
   and `otter-wifi` rejects `--quiet` (`unknown argument '--quiet'`), so the
   installer takes the "no link" path on every machine.
2. That check only accepts a *wireless* device, so a wired-only machine is
   refused even with a default route and working DNS.

Both are filed against the tracker. Until they are fixed, the VM run puts a
`/usr/local/bin/otter-wifi` shim in the live environment (mapping
`status --quiet` to `status`) and adds one `mac80211_hwsim` radio. The run log
says so; nothing on the installed disk is patched.
