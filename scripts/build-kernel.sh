#!/usr/bin/env bash
# Fetch the Alpine linux-virt kernel + modules. Cymira does not patch the
# kernel: the nucleus is a stock, minimal Linux configured as a hypervisor.
. "$(dirname "$0")/common.sh"
K=$OUT/kernel
# The module tree is kept as a tarball: build outputs may live on a
# case-insensitive filesystem (macOS) and Linux has e.g. xt_DSCP vs xt_dscp.
if [ -f "$K/vmlinuz" ] && [ -f "$K/modules.tar.gz" ]; then log "kernel: cached"; exit 0; fi
log "fetching linux-virt ($ARCH)"
rm -rf "$K" && mkdir -p "$K"
tmp=$(mktemp -d)
APK_FLAGS=--no-scripts apk_root "$tmp" linux-virt
cp "$tmp/boot/vmlinuz-virt" "$K/vmlinuz"
tar -C "$tmp" -czf "$K/modules.tar.gz" lib/modules
basename "$(ls -d "$tmp"/lib/modules/*)" > "$K/version"
rm -rf "$tmp"
log "kernel $(cat "$K/version")"
