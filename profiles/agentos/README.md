# agentos archiso profile

Builds the Agent Distro live ISO: a CachyOS-based image that boots to a root
shell on the console (and on a serial console). It is built with mkarchiso from
`pacman` repos: `[cachyos]` for the CachyOS kernel and packages, then Arch
`[core]`/`[extra]`.

- `airootfs/etc/pacman.conf` — repo list, used both by mkarchiso and as the
  image's pacman config. Its mirrorlists ship next to it in
  `airootfs/etc/pacman.d/`, so the image carries the same sources it was built
  from.
- `packages.x86_64` — install list. Boot-critical packages are version-pinned.
- `airootfs/root/customize_airootfs.sh` — builds the initramfs for the
  CachyOS kernel. Its package keeps `vmlinuz` in `/usr/lib/modules` and ships
  no mkinitcpio preset, so the archiso boot files are created here.
- `airootfs/etc/mkinitcpio.conf.d/archiso.conf` — the archiso initramfs hooks.
- `syslinux/`, `efiboot/` — BIOS and UEFI boot menus, pointing at
  `vmlinuz-linux-cachyos` / `initramfs-linux-cachyos.img`.

## Pinning

`linux-cachyos` and `mkinitcpio-archiso` are pinned to exact versions in
`packages.x86_64`; a repo bump fails the build with `target not found` instead
of producing an ISO that does not boot. To bump a pin, get the new version with
`pacman -Si linux-cachyos` (or `mkinitcpio-archiso`), update the `pkg=version`
line, then rebuild and boot-test with `scripts/build-iso.sh` and
`scripts/run-qemu.sh`. Each build writes the full resolved package list next to
the ISO as `out/agentos-<date>-x86_64.pkgs.txt`.
