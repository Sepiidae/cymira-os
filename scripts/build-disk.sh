#!/usr/bin/env bash
# A firmware-bootable Cymira disk (#12): GPT with
#   1. an EFI system partition holding one unified kernel image (UKI: the
#      stock kernel + the nucleus initramfs + the command line), installed as
#      the removable-media default \EFI\BOOT\BOOT{AA64,X64}.EFI, so any UEFI
#      firmware boots it without a boot manager;
#   2. the store (a copy of store.img), found by its ext4 label as usual.
# Write it to a disk (dd) or boot it in QEMU: CYMIRA_DISK=1 make run.
#
# DISK_CONSOLE=serial|tty0 picks the primary console (the one the session
# runs on): tty0 (screen) for a real machine, serial for QEMU -nographic.
. "$(dirname "$0")/common.sh"
die() { log "error: $*"; exit 1; }
for f in kernel-nucleus/vmlinuz nucleus.cpio.gz store.img; do
  [ -f "$OUT/$f" ] || die "missing $OUT/$f (make all first)"
done
case "$ARCH" in
  aarch64) EFI=BOOTAA64.EFI STUB=linuxaa64.efi.stub SERIAL=ttyAMA0 ;;
  x86_64)  EFI=BOOTX64.EFI  STUB=linuxx64.efi.stub  SERIAL=ttyS0 ;;
esac
case "${DISK_CONSOLE:-tty0}" in
  tty0)   CONSOLES="console=$SERIAL console=tty0" ;;   # last one is /dev/console
  serial) CONSOLES="console=tty0 console=$SERIAL" ;;
  *) die "DISK_CONSOLE must be tty0 or serial" ;;
esac
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

log "disk: unified kernel image ($ARCH, primary console ${DISK_CONSOLE:-tty0})"
ukify build --linux "$OUT/kernel-nucleus/vmlinuz" --initrd "$OUT/nucleus.cpio.gz" \
  --cmdline "$CONSOLES quiet ${DISK_CMDLINE:-}" \
  --uname "$(cat "$OUT/kernel/version")" \
  --stub "/usr/lib/systemd/boot/efi/$STUB" --output "$T/cymira.efi" >/dev/null
ESP_MB=$(( ($(stat -c %s "$T/cymira.efi") / 1048576) * 2 + 64 ))
truncate -s "${ESP_MB}M" "$T/esp.img"
mkfs.vfat -F 32 -n CYMIRA-EFI "$T/esp.img" >/dev/null
mmd -i "$T/esp.img" ::/EFI ::/EFI/BOOT
mcopy -i "$T/esp.img" "$T/cymira.efi" "::/EFI/BOOT/$EFI"

STORE_BYTES=$(stat -c %s "$OUT/store.img")
DISK=$OUT/cymira-disk.img
rm -f "$DISK"
# 1 MiB GPT + alignment, ESP, store, 1 MiB for the backup GPT.
truncate -s $(( (1 + ESP_MB) * 1048576 + STORE_BYTES + 1048576 )) "$DISK"
# (not sgdisk -q: with it, sgdisk 1.0.10 silently writes no partitions)
sgdisk -n "1:2048:+${ESP_MB}M" -t 1:ef00 -c 1:EFI \
       -n "2:0:+$((STORE_BYTES / 1024))K" -t 2:8300 -c 2:cymira-store "$DISK" >/dev/null ||
  die "partitioning failed"
start=$(sgdisk -i 2 "$DISK" | awk '/^First sector/ {print $3}')
case "$start" in ''|*[!0-9]*|0) die "no store partition on $DISK" ;; esac
dd if="$T/esp.img" of="$DISK" bs=1M seek=1 conv=notrunc status=none
log "disk: copying the store ($(du -h "$OUT/store.img" | cut -f1) used) to partition 2"
dd if="$OUT/store.img" of="$DISK" bs=4M oflag=seek_bytes seek=$((start * 512)) \
  conv=notrunc,sparse status=none
# The UEFI firmware this was tested with, for `CYMIRA_DISK=1 make run`.
mkdir -p "$OUT/firmware"
cp "/usr/share/qemu/edk2-$ARCH-code.fd" "$OUT/firmware/"
log "disk: $DISK ($(du -h "$DISK" | cut -f1) used, ESP ${ESP_MB}M)"
