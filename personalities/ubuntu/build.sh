#!/usr/bin/env bash
# Ubuntu as a container personality: just the official ubuntu-base rootfs.
. "$(dirname "$0")/../../scripts/common.sh"
P=$ROOT/personalities/ubuntu
DEST=$OUT/store/personalities/ubuntu
VER=${UBUNTU_VERSION:-26.04.1}
REL=$(echo "$VER" | cut -d. -f1-2)
case "$ARCH" in aarch64) UARCH=arm64 ;; x86_64) UARCH=amd64 ;; esac
TAR=ubuntu-base-$VER-base-$UARCH.tar.gz
URL=https://cdimage.ubuntu.com/ubuntu-base/releases/$REL/release/$TAR
log "building personality: ubuntu $VER ($ARCH, container)"
mkdir -p "$DEST" "$CACHE"
if [ ! -f "$CACHE/$TAR" ]; then
  log "downloading $URL"
  curl -fL --retry 3 -o "$CACHE/$TAR.part" "$URL"
  mv "$CACHE/$TAR.part" "$CACHE/$TAR"
fi
cp "$CACHE/$TAR" "$DEST/rootfs.tar.gz"
cp "$P/personality.conf" "$DEST/"
