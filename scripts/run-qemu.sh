#!/usr/bin/env bash
# Boot a built ISO headlessly in QEMU/KVM and drive its serial console.
# Usage: scripts/run-qemu.sh [iso]   (defaults to the newest out/agentos-*.iso)
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
iso=${1:-$(find "$repo_root/out" -maxdepth 1 -name 'agentos-*.iso' -printf '%T@ %p\n' \
    | sort -n | tail -1 | cut -d' ' -f2-)}
[[ -n ${iso:-} && -f $iso ]] || {
    printf 'run-qemu: no ISO found; run scripts/build-iso.sh first\n' >&2
    exit 1
}
command -v qemu-system-x86_64 >/dev/null || {
    printf 'run-qemu: qemu-system-x86_64 not found\n' >&2
    exit 1
}
[[ -w /dev/kvm ]] || {
    printf 'run-qemu: /dev/kvm is not writable; KVM is required\n' >&2
    exit 1
}

log=${LOG:-${iso%.iso}.serial.log}
printf 'run-qemu: %s -> %s\n' "$iso" "$log"

(
    sleep "${BOOT_WAIT:-25}"
    printf 'uname -r\r'
    sleep 3
    printf 'cat /etc/os-release\r'
    sleep 3
    printf 'poweroff -f\r'
    sleep 10
) | qemu-system-x86_64 \
    -enable-kvm \
    -m "${MEM:-4G}" \
    -cdrom "$iso" \
    -boot d \
    -nographic \
    -no-reboot \
    2>&1 | tee "$log"
