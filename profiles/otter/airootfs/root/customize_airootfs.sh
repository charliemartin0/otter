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
