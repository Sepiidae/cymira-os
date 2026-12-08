#!/usr/bin/env bash
# Build the nucleus initramfs: stock Linux userland reduced to init, QEMU,
# kernel modules and `cym`. No package manager, no services, no shell login.
. "$(dirname "$0")/common.sh"
R=$(mktemp -d)
log "building nucleus ($ARCH)"
apk_root "$R" alpine-baselayout busybox busybox-binsh musl kmod socat \
  "qemu-system-$QEMU_ARCH" qemu-img qemu-hw-display-virtio-gpu-pci ${NUCLEUS_EXTRA_PKGS:-}
# qemu-img: snapshot rollback (#9) reverts a stopped personality's qcow2
# disk; its libraries are already pulled in by qemu-system.
# qemu-hw-display-virtio-gpu-pci (156 KB, 2D only, no mesa): the screen of
# the GUI=1 personality (#8), served over QEMU's built-in VNC. The nucleus
# never runs a graphics stack itself.
# The nucleus kernel (linux-lts) ships ~3600 modules. Keep only those that
# the guest kernel (linux-virt, what the nucleus used to run) also provides,
# as a module or built in, plus their dependencies: the same capabilities,
# without 100 MB of hardware drivers.
KN=$OUT/kernel-nucleus KVER=$(cat "$OUT/kernel-nucleus/version")
extract_modules "$R" "$KN"
V=$(mktemp -d); extract_modules "$V"
want=$( { find "$V/lib/modules" -name '*.ko*' | sed 's|.*/||; s|\.ko.*||'
          sed 's|.*/||; s|\.ko$||' "$V"/lib/modules/*/modules.builtin; } | tr - _ | sort -u)
rm -rf "$V"
keep=$(mktemp)
for m in $want; do
  # Names linux-lts doesn't have (or has built in) print no insmod lines.
  modprobe -d "$R" -S "$KVER" --show-depends "$m" 2>/dev/null | awk '$1=="insmod"{print $2}' || true
done | sort -u > "$keep"
find "$R/lib/modules/$KVER/kernel" -name '*.ko*' | sort | comm -23 - "$keep" | xargs rm -f
find "$R/lib/modules/$KVER/kernel" -type d -empty -delete
depmod -b "$R" "$KVER"
log "nucleus kernel: $(cat "$KN/flavor") $KVER, $(wc -l < "$keep") modules kept"
rm -f "$keep"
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
