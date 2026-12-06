#!/usr/bin/env bash
# Build the Alpine Linux personality disk image.
. "$(dirname "$0")/../../scripts/common.sh"
P=$ROOT/personalities/alpine
DEST=$OUT/store/personalities/alpine
R=$(mktemp -d)
log "building personality: alpine ($ARCH)"
apk_root "$R" alpine-baselayout busybox busybox-binsh alpine-keys alpine-release apk-tools \
  kmod libc-utils ca-certificates-bundle bubblewrap
extract_modules "$R"
install -Dm755 "$OUT/bin/cym" "$R/usr/bin/cym"
cp -a "$P/rootfs/." "$R/"
sed -i 's/^root:[^:]*:/root::/' "$R/etc/shadow"
cp "$R/etc/apk/repositories" "$R/etc/apk/repositories" 2>/dev/null || true
mkdir -p "$DEST"
cp "$P/personality.conf" "$DEST/"
rm -f "$DEST/rootfs.img"
mkfs.ext4 -q -F -L alpine -d "$R" "$DEST/rootfs.img" "${ALPINE_DISK_SIZE:-2G}"
rm -rf "$R"
