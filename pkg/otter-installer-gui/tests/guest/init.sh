#!/bin/bash
# The guest's init: mount what a session needs, then hand the console to cage.
#
# This is the KVM harness's PID 1 (the kernel's `rdinit=/opt/otter-init`). It
# exists to prove one thing - that the installer's window renders on a machine
# with no GPU - so it starts no service manager, no network and no login.
#
# **busybox mounts, not util-linux's `mount`.** util-linux's mount refuses with
# "must be superuser to use mount" when it runs as PID 1 of a bare initramfs on
# this kernel (7.3.7-arch1-1), while busybox's `mount` does the same syscall and
# succeeds - so the capability is there and the wrapper is what gives up. That is
# worth knowing before anybody debugs the guest's init again.
set -u

MB=/usr/bin/busybox

printf 'otter-gui-guest: pid=%s uid=%s euid=%s\n' "$$" "$(id -u)" "$EUID" >/dev/console

mkdir -p /proc /sys /dev /run /tmp /dev/shm /dev/pts
"$MB" mount -t proc proc /proc || echo "guest: /proc failed" >/dev/console
"$MB" mount -t sysfs sysfs /sys || echo "guest: /sys failed" >/dev/console
"$MB" mount -t devtmpfs devtmpfs /dev || echo "guest: /dev failed" >/dev/console
"$MB" mount -t devpts devpts /dev/pts 2>/dev/null
"$MB" mount -t tmpfs tmpfs /run 2>/dev/null
"$MB" mount -t tmpfs tmpfs /tmp 2>/dev/null
"$MB" mount -t tmpfs tmpfs /dev/shm 2>/dev/null

# systemd normally provides these; this guest starts none, and the installer's
# lib uses `read < <(...)` - process substitution needs /dev/fd.
ln -sfn /proc/self/fd /dev/fd
ln -sfn /proc/self/fd/0 /dev/stdin
ln -sfn /proc/self/fd/1 /dev/stdout
ln -sfn /proc/self/fd/2 /dev/stderr

export PATH=/usr/local/sbin:/usr/local/bin:/usr/bin:/usr/sbin:/bin:/sbin
export HOME=/root
export XDG_RUNTIME_DIR=/run/otter-gui
export XDG_SESSION_TYPE=wayland
export XDG_CURRENT_DESKTOP=Otter
# No GPU in the guest: lavapipe for Rune's wgpu, and wlroots' own software path.
export WLR_RENDERER_ALLOW_SOFTWARE=1
export WLR_LIBINPUT_NO_DEVICES=1
export LIBGL_ALWAYS_SOFTWARE=1
export OTTER_INSTALLER=/usr/bin/otter-installer
mkdir -p "$XDG_RUNTIME_DIR"
chmod 700 "$XDG_RUNTIME_DIR"
dmesg -n 1 2>/dev/null || true

# The root is the initramfs (see run.sh), so the DRM and block drivers are loaded
# here from the module tree the image carries - there is no guest initramfs of
# its own.
modprobe virtio_pci 2>/dev/null || true
modprobe virtio_blk 2>/dev/null || true
modprobe virtio_gpu 2>/dev/null || true
sleep 1
printf 'guest: dri=%s block=%s\n' "$(ls /dev/dri 2>/dev/null | tr '\n' ' ')" "$(ls /dev/vd* 2>/dev/null | tr '\n' ' ')" >/dev/console

# cage needs a seat. On the live medium logind provides one; this guest starts no
# service manager, so seatd is the seat, and libseat is told to use it.
SEATD_SOCK=/run/seatd.sock /usr/bin/seatd -g root >/dev/console 2>&1 &
for _ in 1 2 3 4 5 6 7 8 9 10; do
    [[ -S /run/seatd.sock ]] && break
    sleep 0.2
done
export LIBSEAT_BACKEND=seatd SEATD_SOCK=/run/seatd.sock

# One disk in the guest is somebody else's: mounted here, so the installer must
# refuse it in its own words and the picture has a refusal to show.
mkdir -p /mnt/hold
if "$MB" mount -t ext4 /dev/vdb /mnt/hold 2>/dev/null; then
    printf 'guest: /dev/vdb mounted at /mnt/hold; the installer must refuse it\n' >/dev/console
fi

# The window needs a console to own: tty1 is the one the kernel gave us.
exec </dev/tty1 >/dev/tty1 2>&1
echo "otter-gui-guest: starting cage on /dev/tty1"
cage -- /usr/bin/otter-installer-gui
echo "otter-gui-guest: cage exited $?"
# Park rather than reboot: the screendump is taken from the host, and the console
# keeps its last words for whoever reads the log.
while :; do sleep 3600; done
