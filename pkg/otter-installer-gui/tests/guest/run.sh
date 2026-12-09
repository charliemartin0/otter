#!/usr/bin/env bash
# A KVM guest that boots the installer window and takes a picture of it.
#
# Why a guest: the window has to be seen drawing on a machine that is not this
# one - a real kernel, a real DRM device, cage on the console, lavapipe for wgpu
# - and a screendump of the guest's own scanout is the only evidence that cannot
# be confused with a render of a mock-up.
#
#   tests/guest/run.sh <otter-installer-gui> [out.png]
#
# The guest is a minimal Arch root laid down with `pacman --root` (this device has
# no container runtime), handed to the kernel as the initramfs itself: the whole
# root is unpacked into RAM and `/opt/otter-init` runs as PID 1. There is no
# guest initramfs of its own, which is also why the init script modprobes the
# virtio drivers from the module tree the image carries.
#
# The disks are the point of the plan screen: one blank 32 GiB target and one
# blank 1 GiB disk, both described by the installer itself.
#
# Everything it writes goes under $GUEST_WORK (default ~/.capy/work/gui-guest), a
# ~900 MB initramfs and a 3 GiB root; delete the directory when the picture is
# taken. Needs: qemu-system-x86_64 with /dev/kvm, fakeroot, cpio, zstd, ffmpeg.
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd -- "$here/../../../.." && pwd)
window=${1:?usage: run.sh <otter-installer-gui> [out.png]}
out=${2:-$here/plan-window-kvm.png}
work=${GUEST_WORK:-$HOME/.capy/work/gui-guest}
root=$work/root

die() {
    printf 'guest: %s\n' "$*" >&2
    exit 1
}

[[ -x $window ]] || die "$window is not executable"
command -v qemu-system-x86_64 >/dev/null || die "qemu-system-x86_64 is missing"
[[ -w /dev/kvm ]] || die "/dev/kvm is not writable"

mkdir -p "$work"

# 1. The root, once. `--noscriptlet` because pacman's scriptlets want a real
#    chroot, which an unprivileged `--root` install does not have; nothing this
#    guest runs is installed by one. jq is not optional: otter-installer's
#    --describe reads its document with it.
if [[ ! -x $root/usr/bin/cage ]]; then
    printf 'guest: laying down %s (pacman --root, no scriptlets)\n' "$root"
    mkdir -p "$root/var/lib/pacman" "$root/var/cache/pacman/pkg"
    fakeroot pacman --root "$root" --dbpath "$root/var/lib/pacman" \
        --cachedir "$root/var/cache/pacman/pkg" --noconfirm -Sy
    fakeroot pacman --root "$root" --dbpath "$root/var/lib/pacman" \
        --cachedir "$root/var/cache/pacman/pkg" --noconfirm --noscriptlet \
        -S --needed base linux cage seatd mesa vulkan-icd-loader vulkan-swrast \
        fontconfig freetype2 harfbuzz ttf-dejavu util-linux busybox jq
    rm -rf "$root/var/cache/pacman/pkg"/*
fi

# 2. The installer and the window: the same files the packages ship, so the guest
#    runs the thing under review.
install -Dm0755 "$window" "$root/usr/bin/otter-installer-gui"
install -Dm0755 "$repo/pkg/otter-installer/otter-installer" "$root/usr/bin/otter-installer"
install -d "$root/usr/lib/otter-installer"
install -m0644 "$repo"/pkg/otter-installer/lib/*.sh "$root/usr/lib/otter-installer/"
install -Dm0755 "$here/init.sh" "$root/opt/otter-init"

# 3. The root as an initramfs: the kernel unpacks it and runs /opt/otter-init.
printf 'guest: packing the initramfs\n'
rm -f "$work/initramfs.cpio.zst"
(cd "$root" && find . -print0 | cpio --null -o -H newc --quiet 2>/dev/null) |
    zstd -3 -T0 -q -o "$work/initramfs.cpio.zst"
install -m0644 "$root/usr/lib/modules/"*/vmlinuz "$work/vmlinuz"

# 4. Two blank disks for the plan screen to choose between.
for spec in "target 32G" "small 1G"; do
    set -- $spec
    if [[ ! -f $work/$1.img ]]; then
        truncate -s "$2" "$work/$1.img"
    fi
done
# The small disk carries a filesystem, so the plan screen has one disk it may
# install on and one the installer refuses in its own words - which is the part
# of the contract the picture exists to show.
if ! blkid -p -o value -s TYPE "$work/small.img" 2>/dev/null | grep -q .; then
    mkfs.ext4 -q -F "$work/small.img"
fi

# 5. Boot it. The display is VNC so the screendump is of the guest's own scanout;
#    the serial log is where a failure explains itself.
rm -f "$work/serial.log" "$work/monitor.sock" "$work/qemu.pid" "$work/shot.ppm"
qemu-system-x86_64 \
    -enable-kvm -M q35 -cpu host -smp 2 -m 4096 \
    -kernel "$work/vmlinuz" -initrd "$work/initramfs.cpio.zst" \
    -append "rdinit=/opt/otter-init console=ttyS0 loglevel=4" \
    -drive file="$work/target.img",format=raw,if=virtio \
    -drive file="$work/small.img",format=raw,if=virtio \
    -device virtio-vga -display "vnc=127.0.0.1:5" \
    -serial "file:$work/serial.log" \
    -monitor "unix:$work/monitor.sock,server,nowait" \
    -daemonize -pidfile "$work/qemu.pid"

cleanup() {
    if [[ -f $work/qemu.pid ]]; then
        kill "$(cat "$work/qemu.pid")" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# 6. Wait for the window, then photograph the guest's display. lavapipe on two
#    vCPUs takes seconds per frame budget, so the wait is generous.
sleep "${GUEST_WAIT:-35}"

python3 - "$work/monitor.sock" "$work/shot.ppm" <<'PY'
import socket, sys, time
sock, ppm = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.connect(sock)
time.sleep(0.4)
s.recv(65536)
s.sendall(("screendump %s\n" % ppm).encode())
time.sleep(3)
s.close()
PY

[[ -s $work/shot.ppm ]] || die "the guest produced no screendump (see $work/serial.log)"
ffmpeg -y -loglevel error -i "$work/shot.ppm" "$out"
printf 'guest: screendump %s (%s)\n' "$out" "$(du -h "$out" | cut -f1)"
