# shellcheck shell=bash
# Shared settings for Cymira build scripts. Runs inside the build container.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT=${CYMIRA_OUT:-$ROOT/out}
ARCH=${CYMIRA_ARCH:-$(uname -m)}
ALPINE_BRANCH=${ALPINE_BRANCH:-v3.23}
ALPINE_MIRROR=${ALPINE_MIRROR:-https://dl-cdn.alpinelinux.org/alpine}
CACHE=${CYMIRA_CACHE:-$OUT/cache}

case "$ARCH" in
  aarch64|arm64) ARCH=aarch64; QEMU_ARCH=aarch64; CONSOLE=ttyAMA0 ;;
  x86_64|amd64)  ARCH=x86_64;  QEMU_ARCH=x86_64;  CONSOLE=ttyS0 ;;
  *) echo "unsupported arch: $ARCH" >&2; exit 1 ;;
esac

mkdir -p "$OUT" "$CACHE"

log() { printf '\033[1;36m==>\033[0m %s\n' "$*" >&2; }

# apk_root DIR PKG... : install Alpine packages into a fresh root directory.
apk_root() {
  local dir=$1; shift
  mkdir -p "$dir/etc/apk/keys"
  cp -a /etc/apk/keys/. "$dir/etc/apk/keys/" 2>/dev/null || true
  printf '%s/%s/main\n%s/%s/community\n' \
    "$ALPINE_MIRROR" "$ALPINE_BRANCH" "$ALPINE_MIRROR" "$ALPINE_BRANCH" > "$dir/etc/apk/repositories"
  # shellcheck disable=SC2086
  apk add --quiet --root "$dir" --initdb --arch "$ARCH" ${APK_FLAGS:-} \
    --repositories-file "$dir/etc/apk/repositories" \
    --keys-dir "$dir/etc/apk/keys" \
    "$@"
}

# mk_cpio DIR OUTFILE : pack a directory as a gzip'd newc initramfs.
mk_cpio() {
  (cd "$1" && find . -print0 | cpio --null -o -H newc --owner=0:0 --quiet) | gzip -9 > "$2"
}

# extract_modules DIR [KERNELDIR] : unpack a kernel's module tree
# (lib/modules/...) into DIR; KERNELDIR defaults to the guest kernel.
extract_modules() { mkdir -p "$1" && tar -C "$1" -xzf "${2:-$OUT/kernel}/modules.tar.gz"; }

# Kernel modules every Cymira Linux kernel (nucleus or guest) loads early.
EARLY_MODULES="virtio_blk virtio_net virtio_mmio virtio_rng ext4 vsock vmw_vsock_virtio_transport \
9pnet_virtio 9p overlay squashfs loop"
