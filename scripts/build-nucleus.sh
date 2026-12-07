#!/usr/bin/env bash
# Build the nucleus initramfs: stock Linux userland reduced to init, QEMU,
# kernel modules and `cym`. No package manager, no services, no shell login.
. "$(dirname "$0")/common.sh"
R=$(mktemp -d)
log "building nucleus ($ARCH)"
apk_root "$R" alpine-baselayout busybox busybox-binsh musl kmod socat \
  "qemu-system-$QEMU_ARCH" qemu-img ${NUCLEUS_EXTRA_PKGS:-}
# qemu-img: snapshot rollback (#9) reverts a stopped personality's qcow2
# disk; its libraries are already pulled in by qemu-system.
extract_modules "$R"
install -Dm755 "$OUT/bin/cym" "$R/usr/bin/cym"
# Source too: personalities that can't run our binary (FreeBSD) rebuild from it.
install -Dm644 "$ROOT/src/cym/cym.c" "$R/usr/share/cymira/cym.c"
install -Dm755 "$ROOT/nucleus/share/container-host.sh" "$R/usr/share/cymira/container-host.sh"
install -Dm755 "$ROOT/nucleus/share/cym-ps.sh" "$R/usr/share/cymira/cym-ps.sh"
install -Dm755 "$ROOT/nucleus/share/users-sync.sh" "$R/usr/share/cymira/users-sync.sh"
install -Dm755 "$ROOT/nucleus/share/ports.sh" "$R/usr/share/cymira/ports.sh"
cp -a "$ROOT/nucleus/rootfs/." "$R/"
ln -sf /sbin/init "$R/init"
# The nucleus never needs these; keep it small. Keep only this arch's UEFI
# firmware code (edk2-aarch64-code.fd: bsd-vm/windows-vm on aarch64;
# edk2-x86_64-code.fd: windows-vm on x86_64). NVRAM (vars) templates are
# copied into each personality by its build, never shipped in the nucleus.
rm -rf "$R/etc/apk" "$R/lib/apk" "$R/var/cache/apk" "$R/usr/share/man" "$R/usr/share/doc"
find "$R/usr/share/qemu" -maxdepth 1 \( -name '*.img' -o \( -name 'edk2-*' ! -name "edk2-$QEMU_ARCH-code.fd" \) -o -name 'openbios*' \
  -o -name 'skiboot*' -o -name 'u-boot*' -o -name 'opensbi*' -o -name 'slof*' \
  -o -name 'palcode*' -o -name 'hppa*' -o -name 's390*' -o -name 'qemu_vga.ndrv' \) \
  -exec rm -rf {} + 2>/dev/null || true
log "nucleus rootfs: $(du -sh "$R" | cut -f1)"
mk_cpio "$R" "$OUT/nucleus.cpio.gz"
rm -rf "$R"
log "nucleus initramfs: $(du -h "$OUT/nucleus.cpio.gz" | cut -f1)"
