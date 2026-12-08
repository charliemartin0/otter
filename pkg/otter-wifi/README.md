# otter-wifi

Puts a machine on a Wi-Fi network from a console, with line input only.

It exists because two places need exactly the same thing and must not drift:

- the **live environment**, where the install fetches its packages over the
  network, so a machine with no ethernet socket cannot be installed until it
  associates (`otter-installer`'s `lib/network.sh` calls it);
- the **installed machine's first boot**, where pairing needs `api.capy.ai` and
  the kit needs a network, and where a machine that came up without a link must
  be fixable at the console (`otter-first-boot` calls it).

## Commands

```
otter-wifi status        link state; exit 0 only when a default route exists
                         and a name resolves
otter-wifi connect       scan, pick a number (or type a hidden network's name),
                         enter the passphrase, verify DHCP and DNS
otter-wifi ensure        connect only if there is no link yet - a wired machine
                         is asked nothing, and nothing is printed
otter-wifi profile       the NetworkManager keyfile of the active Wi-Fi profile,
                         which is what the installer copies onto the target
```

`connect` also takes `--ssid NAME`, `--hidden yes|no` and `--passphrase-file F`
for the unattended path. The passphrase never comes from argv.

## The passphrase

- Read with the terminal's echo **off before the prompt is printed** (`read -s`
  alone leaves a window where bytes already typed are echoed).
- Written into exactly one place: NetworkManager's own keyfile under
  `/etc/NetworkManager/system-connections/`, mode 0600, root. That file is the
  profile the installed machine then reuses.
- Never on a command line: `nmcli device wifi connect … password` is not used,
  because argv is readable by every user through `/proc`. The keyfile is written
  first and the profile is activated by id.
- A refused passphrase is named as a refusal, never echoed, and the profile that
  failed is deleted with it. A retry asks again with a **fresh random tag** in
  the prompt (`[OTTER-WIFI-7f3a]`), so a console driver can wait for something
  only this program prints and can never satisfy itself with its own echo.

## Tests

`tests/run.sh` runs in `makepkg check()` with no radio, no network and no root:
every command is a stub on a temporary `PATH`. It proves the scan parse
(duplicate SSIDs, a `:` inside an SSID, an empty list), the menu, the hidden
name path, the 0600 keyfile, that the passphrase reaches neither argv nor the
transcript, that a refusal deletes the profile, and - under `script(1)` for a
real pty - that echo is turned off before the prompt and back on after it.

Association itself is proven in a KVM guest against a real WPA2 access point on
`mac80211_hwsim` radios (`tests/e2e`); a card, its firmware, its regulatory
domain and WPA3 are the hardware's business and are checked on real hardware.
