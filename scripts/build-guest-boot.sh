#!/usr/bin/env bash
# Tiny early-boot initramfs shared by every Linux guest personality:
# static busybox + the handful of modules needed to find the root disk.
. "$(dirname "$0")/common.sh"
KVER=$(cat "$OUT/kernel/version")
K=$(mktemp -d); extract_modules "$K"
D=$(mktemp -d)
log "building guest-boot initramfs"
mkdir -p "$D"/{bin,dev,proc,sys,newroot,lib/modules}
cp /bin/busybox.static "$D/bin/busybox"
: > "$D/modules.order"
for m in $EARLY_MODULES; do
  modprobe -d "$K" -S "$KVER" --show-depends "$m" 2>/dev/null | awk '$1=="insmod"{print $2}'
done | awk '!seen[$0]++' | while read -r path; do
  rel=${path#"$K"}
  dst="$D/lib/modules/$(basename "${rel%.gz}")"
  case "$path" in *.gz) gunzip -c "$path" > "$dst" ;; *.zst) zstd -dqc "$path" > "$dst" ;; *) cp "$path" "$dst" ;; esac
  echo "/lib/modules/$(basename "$dst")" >> "$D/modules.order"
done
install -m755 "$ROOT/guest-boot/init" "$D/init"
mk_cpio "$D" "$OUT/kernel/guest-boot.cpio.gz"
rm -rf "$D" "$K"
