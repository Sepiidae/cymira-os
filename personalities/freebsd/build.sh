#!/usr/bin/env bash
# Build the FreeBSD personality: official BASIC-CLOUDINIT VM image + a cidata
# seed ISO whose user-data provisions the Cymira agent on first boot.
. "$(dirname "$0")/../../scripts/common.sh"
P=$ROOT/personalities/freebsd
DEST=$OUT/store/personalities/freebsd
FBSD_VER=${FREEBSD_VERSION:-15.1}
case "$ARCH" in
  aarch64) FARCH=aarch64; IMG=FreeBSD-$FBSD_VER-RELEASE-arm64-aarch64-BASIC-CLOUDINIT-ufs.qcow2 ;;
  x86_64)  FARCH=amd64;   IMG=FreeBSD-$FBSD_VER-RELEASE-amd64-BASIC-CLOUDINIT-ufs.qcow2 ;;
esac
URL=https://download.freebsd.org/releases/VM-IMAGES/$FBSD_VER-RELEASE/$FARCH/Latest/$IMG.xz
log "building personality: freebsd $FBSD_VER ($ARCH)"
mkdir -p "$DEST" "$CACHE"
# Cache a *compressed* qcow2: ~3x smaller, and it stays under 2 GiB, which
# matters because mke2fs -d (e2fsprogs 1.47.3) fails on sparse files with data
# past 2 GiB. QEMU writes to compressed images fine (new clusters are plain).
CIMG=$CACHE/${IMG%.qcow2}-c.qcow2
if [ ! -f "$CIMG" ]; then
  log "downloading $URL"
  curl -fL --retry 3 -o "$CACHE/$IMG.xz.part" "$URL"
  xz -dcT0 "$CACHE/$IMG.xz.part" > "$CACHE/$IMG"
  rm -f "$CACHE/$IMG.xz.part"
  qemu-img convert -c -O qcow2 "$CACHE/$IMG" "$CIMG.part"
  rm -f "$CACHE/$IMG"
  mv "$CIMG.part" "$CIMG"
fi
if [ ! -f "$DEST/disk.qcow2" ] || [ "${FREEBSD_REIMAGE:-0}" = 1 ]; then
  cp "$CIMG" "$DEST/disk.qcow2"
  qemu-img resize -q "$DEST/disk.qcow2" "${FREEBSD_DISK_SIZE:-12G}"
fi
cp "$P/personality.conf" "$DEST/"

seed=$(mktemp -d)
printf 'instance-id: cymira-freebsd\nlocal-hostname: cymira\n' > "$seed/meta-data"
awk -v src="$ROOT/src/cym/cym.c" '
  $0 == "@CYM_SOURCE@" { while ((getline l < src) > 0) print l; next } { print }
' "$P/provision.sh" > "$seed/user-data"
xorriso -as mkisofs -quiet -V cidata -J -r -o "$DEST/seed.iso" "$seed"
rm -rf "$seed"
