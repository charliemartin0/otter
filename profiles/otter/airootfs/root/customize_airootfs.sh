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

# The Arch `filesystem` package ships the base distribution's identity, and
# mkarchiso appends IMAGE_ID/IMAGE_VERSION to it before this script runs. The
# image identifies itself as Otter; those two build-time lines are kept.
image_id=$(sed -n 's/^IMAGE_ID=//p' /etc/os-release)
image_version=$(sed -n 's/^IMAGE_VERSION=//p' /etc/os-release)
cat >/etc/os-release <<EOF
NAME="Otter"
PRETTY_NAME="Otter"
ID=otter
ID_LIKE=arch
HOME_URL="https://github.com/charliemartin0/otter"
IMAGE_ID=$image_id
IMAGE_VERSION=$image_version
EOF
