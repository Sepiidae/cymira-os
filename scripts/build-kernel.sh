#!/usr/bin/env bash
# Fetch the stock Alpine kernels + modules. Cymira does not patch kernels.
#   out/kernel/          linux-virt: every Linux guest personality (small,
#                        virtio-only)
#   out/kernel-nucleus/  linux-lts (NUCLEUS_KERNEL): the nucleus, which hosts
#                        KVM. linux-virt lacks the Arm PMU driver
#                        (CONFIG_ARM_PMUV3), so KVM in the nucleus could give
#                        guests no PMU, and Windows on Arm doesn't boot
#                        without one. build-nucleus.sh keeps only the modules
#                        the nucleus needs from it.
. "$(dirname "$0")/common.sh"

# fetch_kernel FLAVOR DIR
fetch_kernel() {
  local flavor=$1 K=$2 tmp
  # The module tree is kept as a tarball: build outputs may live on a
  # case-insensitive filesystem (macOS) and Linux has e.g. xt_DSCP vs xt_dscp.
  # Trees from before kernel-nucleus/ existed have no flavor file: linux-virt.
  [ -f "$K/vmlinuz" ] && [ ! -f "$K/flavor" ] && [ "$flavor" = virt ] && echo virt > "$K/flavor"
  if [ -f "$K/vmlinuz" ] && [ -f "$K/modules.tar.gz" ] && [ "$(cat "$K/flavor" 2>/dev/null)" = "$flavor" ]; then
    log "kernel: linux-$flavor cached"; return
  fi
  log "fetching linux-$flavor ($ARCH)"
  rm -rf "$K" && mkdir -p "$K"
  tmp=$(mktemp -d)
  APK_FLAGS=--no-scripts apk_root "$tmp" "linux-$flavor"
  cp "$tmp/boot/vmlinuz-$flavor" "$K/vmlinuz"
  tar -C "$tmp" -czf "$K/modules.tar.gz" lib/modules
  basename "$(ls -d "$tmp"/lib/modules/*)" > "$K/version"
  echo "$flavor" > "$K/flavor"
  rm -rf "$tmp"
  log "kernel linux-$flavor $(cat "$K/version")"
}
fetch_kernel virt "$OUT/kernel"
fetch_kernel "${NUCLEUS_KERNEL:-lts}" "$OUT/kernel-nucleus"
