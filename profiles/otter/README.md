# otter archiso profile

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
  no mkinitcpio preset, so the archiso boot files are created here. It also
  writes the image's `/etc/os-release` identity.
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
the ISO as `out/otter-<date>-x86_64.pkgs.txt`.

## Naming

The distro and its ISO are **otter**, and every layer name follows from that:
the profile directory, the hostname, the ISO file and volume label
(`OTTER_<YYYYMM>`), the syslinux/EFI menu entries and `os-release`
(`NAME`/`PRETTY_NAME` `Otter`) all carry it. The always-on container daemon on
a server is **barnacle** and the client that talks to it is **plover**; distro
packages use the `otter-*` namespace (starting with `otter-release`) and the
personal pacman repo section is `[otter]`. Those names are decided — do not
rename any of them.
