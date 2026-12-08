#!/usr/bin/env bash
# Build the Windows personality (opt-in: `make windows`, or from the host
# `make docker-windows WINDOWS_ISO=/path/to/windows.iso`).
#
# Windows can't be redistributed, so this takes a user-supplied install ISO
# (Windows Server 2022/2025 evaluation ISOs on x86_64; Windows 11 client
# ISOs on x86_64 or aarch64, with the TPM/Secure Boot checks bypassed) and
# performs an unattended install into disk.qcow2 under QEMU (install.sh):
#   - every virtio-win driver built for this Windows version and arch (disk,
#     net, serial, fs, rng, balloon, input, gpu, ...), downloaded once
#     into the build cache (~900 MB ISO) unless VIRTIO_WIN_ISO points at one
#   - WinFsp (for virtio-fs /home, docs/WINDOWS.md step 3)
#   - the cym agent (out/bin/cym-agent.exe) as service "cymagent". It is an
#     x86_64 binary on both arches: Windows 11 on Arm runs it under its
#     built-in x64 emulation (Alpine has no aarch64 mingw-w64).
# The guest powers itself off when provisioning is done.
#
# Three steps, all resumable, working in $CACHE/windows-install:
#   1. prepare: setup.iso (autounattend + drivers + agent), NVRAM, empty disk
#   2. install: install.sh boots the Windows ISO (skipped if `installed` exists)
#   3. finish:  compress the disk into the store
# WINDOWS_INSTALL_HOST=1 stops after step 1, so step 2 can run on the host
# (`make docker-windows` does this on macOS, where HVF makes it ~10x faster).
#
# Settings (environment):
#   WINDOWS_ISO=/path.iso          required
#   WINDOWS_IMAGE_INDEX=1          image in install.wim (1 = Server Standard Core
#                                  on Server media; list with `wiminfo`/`dism`)
#   WINDOWS_PRODUCT_KEY=           omit for evaluation media
#   WINDOWS_DRIVER_OS=2k22         virtio-win driver folder: 2k22, 2k25, w11, w10...
#                                  (default w11 on aarch64)
#   WINDOWS_USER=cymira            auto-logon account (an Administrator)
#   WINDOWS_PASSWORD=Cymira-0S     must satisfy Server password complexity
#   WINDOWS_LANG=en-US  WINDOWS_TIMEZONE=UTC
#   WINDOWS_DISK_SIZE=40G
#   WINDOWS_INSTALL_TIMEOUT=14400  seconds (KVM/HVF: ~30 min; TCG: hours)
#   WINDOWS_INSTALL_MEM=4096 WINDOWS_INSTALL_CPUS=4
#   WINDOWS_VNC=:1                 watch the install over VNC (port 5901)
#   WINDOWS_REIMAGE=1              reinstall even if disk.qcow2 exists
#   VIRTIO_WIN_ISO / VIRTIO_WIN_URL, WINFSP_MSI / WINFSP_URL
. "$(dirname "$0")/../../scripts/common.sh"
P=$ROOT/personalities/windows
DEST=$OUT/store/personalities/windows
VIRTIO_WIN_URL=${VIRTIO_WIN_URL:-https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/archive-virtio/virtio-win-0.1.302-1/virtio-win-0.1.302.iso}
WINFSP_URL=${WINFSP_URL:-https://github.com/winfsp/winfsp/releases/download/v2.2/winfsp-2.2.26323.msi}
VIRTIO_WIN_ISO=${VIRTIO_WIN_ISO:-$CACHE/$(basename "$VIRTIO_WIN_URL")}
WINFSP_MSI=${WINFSP_MSI:-$CACHE/$(basename "$WINFSP_URL")}
USER_NAME=${WINDOWS_USER:-cymira}
PASSWORD=${WINDOWS_PASSWORD:-Cymira-0S}

die() { echo "windows: $*" >&2; exit 1; }

case "$ARCH" in
  x86_64)  WARCH=amd64; DARCH=amd64; VARS=edk2-i386-vars.fd; DRIVER_OS=${WINDOWS_DRIVER_OS:-2k22} ;;
  aarch64) WARCH=arm64; DARCH=ARM64; VARS=edk2-arm-vars.fd;  DRIVER_OS=${WINDOWS_DRIVER_OS:-w11} ;;
esac
if [ "${WINDOWS_INSTALL_HOST:-0}" != 1 ]; then
  [ -n "${WINDOWS_ISO:-}" ] || die "set WINDOWS_ISO=/path/to/windows.iso (e.g. a Windows Server 2022 evaluation ISO)"
  [ -f "$WINDOWS_ISO" ] || die "WINDOWS_ISO not found: $WINDOWS_ISO"
fi
case "$PASSWORD$USER_NAME" in *[\&\<\>\|\"]*) die "WINDOWS_USER/WINDOWS_PASSWORD may not contain & < > | \"" ;; esac

log "building personality: windows ($ARCH, drivers $DRIVER_OS)"
mkdir -p "$DEST" "$CACHE"
cp "$P/personality.conf" "$DEST/"
if [ -f "$DEST/disk.qcow2" ] && [ "${WINDOWS_REIMAGE:-0}" != 1 ]; then
  log "windows: $DEST/disk.qcow2 exists; keeping it (WINDOWS_REIMAGE=1 to reinstall)"
  exit 0
fi

W=$CACHE/windows-install
[ "${WINDOWS_REIMAGE:-0}" = 1 ] && rm -rf "$W"
if [ -f "$W/installed" ]; then
  log "windows: install already done in $W; finishing"
else
[ -f "$OUT/bin/cym-agent.exe" ] || "$ROOT/scripts/build-cym-win.sh"
fetch() { # URL FILE
  [ -f "$2" ] && return
  log "downloading $1"
  curl -fL --retry 3 -o "$2.part" "$1"
  mv "$2.part" "$2"
}
fetch "$VIRTIO_WIN_URL" "$VIRTIO_WIN_ISO"
fetch "$WINFSP_URL" "$WINFSP_MSI"

rm -rf "$W"; mkdir -p "$W"
M=$W/media
mkdir -p "$M/cymira/drivers"

# Every driver the virtio-win ISO has for our Windows version and arch (a few
# MB): Windows binds only those whose device exists, and a device added later
# (virtio-gpu, balloon, vsock, ...) then just works. viostor and NetKVM are
# required: Setup can't see the disk or network without them.
for d in $(xorriso -indev "$VIRTIO_WIN_ISO" -ls / 2>/dev/null | sed -n "s/^'\(.*\)'$/\1/p"); do
  xorriso -osirrox on -indev "$VIRTIO_WIN_ISO" -extract "/$d/$DRIVER_OS/$DARCH" "$M/cymira/drivers/$d" \
    >/dev/null 2>&1 || true
  ls "$M/cymira/drivers/$d/"*.inf >/dev/null 2>&1 || rm -rf "${M:?}/cymira/drivers/${d:?}"
done
for d in viostor NetKVM; do
  [ -d "$M/cymira/drivers/$d" ] || {
    echo "windows: no $d driver for '$DRIVER_OS/$DARCH' in $VIRTIO_WIN_ISO. Available:" >&2
    xorriso -indev "$VIRTIO_WIN_ISO" -ls "/$d/*" 2>/dev/null >&2 || true
    die "set WINDOWS_DRIVER_OS to one of the folders above"
  }
done
log "windows: virtio drivers: $(ls "$M/cymira/drivers" | tr '\n' ' ')"
chmod -R u+w "$M"

key=
[ -n "${WINDOWS_PRODUCT_KEY:-}" ] &&
  key="<ProductKey><Key>$WINDOWS_PRODUCT_KEY</Key><WillShowUI>OnError</WillShowUI></ProductKey>"
sed -e "s|@ARCH@|$WARCH|g" -e "s|@LANG@|${WINDOWS_LANG:-en-US}|g" \
    -e "s|@IMAGE_INDEX@|${WINDOWS_IMAGE_INDEX:-1}|g" -e "s|<!--@PRODUCT_KEY@-->|$key|" \
    -e "s|@TIMEZONE@|${WINDOWS_TIMEZONE:-UTC}|g" -e "s|@USER@|$USER_NAME|g" \
    -e "s|@PASSWORD@|$PASSWORD|g" "$P/autounattend.xml" > "$M/autounattend.xml"
for f in setup.cmd stage.cmd finish.cmd; do   # cmd.exe wants CRLF
  sed -e "s|@USER@|$USER_NAME|g" -e 's/$/\r/' "$P/$f" > "$M/cymira/$f"
done
cp "$OUT/bin/cym-agent.exe" "$M/cymira/"
cp "$WINFSP_MSI" "$M/cymira/winfsp.msi"
xorriso -as mkisofs -quiet -V CYMIRA -J -joliet-long -r -o "$W/setup.iso" "$M"
rm -rf "$M"

# UEFI NVRAM for this personality; cymd boots it with the same firmware.
cp "/usr/share/qemu/$VARS" "$W/efivars.fd"
qemu-img create -q -f qcow2 "$W/disk.qcow2" "${WINDOWS_DISK_SIZE:-64G}"
echo "ARCH=$ARCH" > "$W/install.conf"

if [ "${WINDOWS_INSTALL_HOST:-0}" = 1 ]; then
  log "windows: install media ready in $W; run personalities/windows/install.sh there next"
  exit 0
fi
"$P/install.sh" "$W" "$WINDOWS_ISO"
fi

log "windows: compressing disk into the store"
qemu-img convert -c -O qcow2 "$W/disk.qcow2" "$DEST/disk.qcow2.part"
mv "$DEST/disk.qcow2.part" "$DEST/disk.qcow2"
cp "$W/efivars.fd" "$DEST/efivars.fd"
rm -rf "$W"
log "windows: $(du -h "$DEST/disk.qcow2" | cut -f1) disk (the store grows to STORE_SIZE, 64G by default for docker-windows)"
