#!/usr/bin/env bash
# Assemble the Cymira store disk: kernels, personalities, shared home.
. "$(dirname "$0")/common.sh"
S=$OUT/store
log "assembling store"
mkdir -p "$S/kernel" "$S/home/root" "$S/personalities"
cp "$OUT/kernel/vmlinuz" "$OUT/kernel/guest-boot.cpio.gz" "$S/kernel/"
[ -f "$S/home/root/README" ] || cat > "$S/home/root/README" <<'TXT'
Welcome to Cymira OS. This home directory is the same in every personality.
TXT
rm -f "$OUT/store.img"
mkfs.ext4 -q -F -L cymira-store -d "$S" "$OUT/store.img" "${STORE_SIZE:-24G}"
log "store.img ready ($(du -h "$OUT/store.img" | cut -f1) used)"
