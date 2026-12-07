#!/usr/bin/env bash
# Boot the Cymira nucleus on "hardware" -- here, QEMU. Works on a macOS host
# (HVF), a Linux host (KVM) or anywhere else (TCG, slow).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT=${CYMIRA_OUT:-$ROOT/out}
MEM=${CYMIRA_MEM:-3072}
SMP=${CYMIRA_SMP:-2}
ARCH=${CYMIRA_ARCH:-$(file -b "$OUT/bin/cym" | grep -q aarch64 && echo aarch64 || echo x86_64)}
HOST_ARCH=$(uname -m); [ "$HOST_ARCH" = arm64 ] && HOST_ARCH=aarch64

# CYMIRA_DISK=1: boot out/cymira-disk.img through UEFI firmware, like a real
# machine (make docker-disk DISK_CONSOLE=serial), instead of -kernel/-initrd.
if [ "${CYMIRA_DISK:-0}" = 1 ]; then NEED=cymira-disk.img; else NEED="kernel/vmlinuz nucleus.cpio.gz store.img"; fi
for f in $NEED; do
  [ -f "$OUT/$f" ] || { echo "missing $OUT/$f -- run 'make docker-build' first" >&2; exit 1; }
done

ACCEL=tcg CPU=max
if [ "$HOST_ARCH" = "$ARCH" ]; then
  case "$(uname -s)" in
    Darwin) ACCEL=hvf CPU=host ;;
    Linux)  [ -w /dev/kvm ] && ACCEL=kvm CPU=host ;;
  esac
fi

case "$ARCH" in
  aarch64) MACHINE=virt; CONSOLE=ttyAMA0
           # Nested virtualisation lets personalities use KVM inside the nucleus.
           [ "${CYMIRA_NESTED:-1}" = 1 ] && [ "$ACCEL" != tcg ] && MACHINE=virt,virtualization=on ;;
  x86_64)  MACHINE=q35; CONSOLE=ttyS0 ;;
esac

# Development: forward these host ports to the machine (CYMIRA_FWD="8080 2222").
FWD=""
for p in ${CYMIRA_FWD:-}; do FWD="$FWD,hostfwd=tcp::$p-:$p"; done

# Nested KVM inside an emulated (TCG) nucleus is unreliable: emulate there too.
[ "$ACCEL" = tcg ] && CYMIRA_CMDLINE="cymira.accel=tcg ${CYMIRA_CMDLINE:-}"

if [ "${CYMIRA_DISK:-0}" = 1 ]; then
  # The disk carries its own kernel command line (in the UKI).
  # edk2 (stable202408) hangs at EL2 under HVF: no nested virtualization
  # there, so personalities are emulated (slower) in this mode on macOS.
  if [ "$ACCEL" = hvf ] && [ "$MACHINE" != virt ]; then
    echo "run.sh: UEFI + HVF: disabling nested virtualization" >&2
    MACHINE=virt
  fi
  FW=""
  for d in "$OUT/firmware" "$(dirname "$(command -v "qemu-system-$ARCH")")/../share/qemu" /usr/share/qemu; do
    [ -f "$d/edk2-$ARCH-code.fd" ] && { FW=$d/edk2-$ARCH-code.fd; break; }
  done
  [ -n "$FW" ] || { echo "no edk2-$ARCH-code.fd UEFI firmware found" >&2; exit 1; }
  if [ "$ARCH" = aarch64 ]; then BOOT=(-bios "$FW")
  else BOOT=(-drive "if=pflash,format=raw,readonly=on,file=$FW"); fi
  BOOT+=(-drive "file=$OUT/cymira-disk.img,if=virtio,format=raw,cache=writeback")
else
  BOOT=(-kernel "$OUT/kernel/vmlinuz" -initrd "$OUT/nucleus.cpio.gz"
        -append "console=$CONSOLE quiet ${CYMIRA_CMDLINE:-}"
        -drive "file=$OUT/store.img,if=virtio,format=raw,cache=writeback")
fi

set -x
exec "qemu-system-$ARCH" -M "$MACHINE" -accel "$ACCEL" -cpu "$CPU" -m "$MEM" -smp "$SMP" \
  "${BOOT[@]}" \
  -nic "user,model=virtio-net-pci$FWD" \
  -device virtio-rng-pci \
  -nographic ${CYMIRA_QEMU_ARGS:-}
