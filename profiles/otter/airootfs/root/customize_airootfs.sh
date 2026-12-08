#!/usr/bin/env bash
# Runs inside the airootfs chroot after all packages are installed.
set -euo pipefail

# The CachyOS kernel package keeps vmlinuz under /usr/lib/modules and ships no
# mkinitcpio preset, so the initramfs the archiso boot path needs is not built
# by the kernel's pacman hook. Build it explicitly for every installed kernel.
shopt -s nullglob
for moddir in /usr/lib/modules/*/; do
    [[ -f "${moddir}pkgbase" ]] || continue
    pkgbase=$(<"${moddir}pkgbase")
    install -d -m 0755 /boot
    install -m 0644 "${moddir}vmlinuz" "/boot/vmlinuz-${pkgbase}"
    mkinitcpio -k "${moddir}vmlinuz" \
        -c /etc/mkinitcpio.conf.d/archiso.conf \
        -g "/boot/initramfs-${pkgbase}.img"
done

# The medium says it is one; the package says what an installed machine is
# (CHA-162). otter-release ships "/etc/os-release" with the neutral identity,
# and this hook runs after pacstrap, so the live marker cannot be overwritten
# by the package it describes. mkarchiso appends IMAGE_ID/IMAGE_VERSION later,
# which is why only the two human-readable lines are touched.
live_version=$(sed -n 's/^VERSION_ID="\(.*\)"$/\1/p' /etc/os-release)
[[ -n $live_version ]] ||
    { echo "ERROR: /etc/os-release has no VERSION_ID to mark this medium live with" >&2; exit 1; }
sed -i -e "s|^PRETTY_NAME=.*|PRETTY_NAME=\"Otter ${live_version} (live)\"|" \
    -e "s|^VERSION=.*|VERSION=\"${live_version} (live image)\"|" /etc/os-release
grep -qxF "PRETTY_NAME=\"Otter ${live_version} (live)\"" /etc/os-release ||
    { echo "ERROR: the live medium still does not identify as live" >&2; exit 1; }
