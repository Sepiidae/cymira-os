#!/usr/bin/env bash
# Build the Windows personality (opt-in: `make windows`, or from the host
# `make docker-windows WINDOWS_ISO=/path/to/windows.iso`).
#
# Windows can't be redistributed, so this takes a user-supplied install ISO
# (Windows Server 2022/2025 evaluation ISOs work; Server Core needs no TPM)
# and performs an unattended install into disk.qcow2 under QEMU:
#   - virtio-win drivers (viostor, netkvm, vioserial, viofs), downloaded once
#     into the build cache (~900 MB ISO) unless VIRTIO_WIN_ISO points at one
#   - WinFsp (for virtio-fs /home, docs/WINDOWS.md step 3)
#   - the cym agent (out/bin/cym-agent.exe) as service "cymagent"
# The guest powers itself off when provisioning is done.
#
# Settings (environment):
#   WINDOWS_ISO=/path.iso          required
#   WINDOWS_IMAGE_INDEX=1          image in install.wim (1 = Server Standard Core
#                                  on Server media; list with `wiminfo`/`dism`)
#   WINDOWS_PRODUCT_KEY=           omit for evaluation media
#   WINDOWS_DRIVER_OS=2k22         virtio-win driver folder: 2k22, 2k25, w11, w10...
#   WINDOWS_USER=cymira            auto-logon account (an Administrator)
#   WINDOWS_PASSWORD=Cymira-0S     must satisfy Server password complexity
#   WINDOWS_LANG=en-US  WINDOWS_TIMEZONE=UTC
#   WINDOWS_DISK_SIZE=40G
#   WINDOWS_INSTALL_TIMEOUT=14400  seconds (KVM: ~15 min; TCG: hours)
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
DRIVER_OS=${WINDOWS_DRIVER_OS:-2k22}
USER_NAME=${WINDOWS_USER:-cymira}
PASSWORD=${WINDOWS_PASSWORD:-Cymira-0S}

die() { echo "windows: $*" >&2; exit 1; }

case "$ARCH" in
  x86_64) WARCH=amd64 ;;
  *) die "only x86_64 Windows guests are supported so far (aarch64 is docs/WINDOWS.md step 5)" ;;
esac
[ -n "${WINDOWS_ISO:-}" ] || die "set WINDOWS_ISO=/path/to/windows.iso (e.g. a Windows Server 2022 evaluation ISO)"
[ -f "$WINDOWS_ISO" ] || die "WINDOWS_ISO not found: $WINDOWS_ISO"
case "$PASSWORD$USER_NAME" in *[\&\<\>\|\"]*) die "WINDOWS_USER/WINDOWS_PASSWORD may not contain & < > | \"" ;; esac

log "building personality: windows ($ARCH, drivers $DRIVER_OS)"
mkdir -p "$DEST" "$CACHE"
cp "$P/personality.conf" "$DEST/"
if [ -f "$DEST/disk.qcow2" ] && [ "${WINDOWS_REIMAGE:-0}" != 1 ]; then
  log "windows: $DEST/disk.qcow2 exists; keeping it (WINDOWS_REIMAGE=1 to reinstall)"
  exit 0
fi

[ -f "$OUT/bin/cym-agent.exe" ] || "$ROOT/scripts/build-cym-win.sh"
fetch() { # URL FILE
  [ -f "$2" ] && return
  log "downloading $1"
  curl -fL --retry 3 -o "$2.part" "$1"
  mv "$2.part" "$2"
}
fetch "$VIRTIO_WIN_URL" "$VIRTIO_WIN_ISO"
fetch "$WINFSP_URL" "$WINFSP_MSI"

W=$(mktemp -d "$CACHE/windows-build.XXXXXX")
trap 'rm -rf "$W"' EXIT
M=$W/media
mkdir -p "$M/cymira/drivers"

# Only the drivers we need, for our Windows version, from the virtio-win ISO.
for d in viostor NetKVM vioserial viofs; do
  xorriso -osirrox on -indev "$VIRTIO_WIN_ISO" -extract "/$d/$DRIVER_OS/$WARCH" "$M/cymira/drivers/$d" \
    >/dev/null 2>&1 || true
  ls "$M/cymira/drivers/$d/"*.inf >/dev/null 2>&1 || {
    echo "windows: no $d driver for '$DRIVER_OS/$WARCH' in $VIRTIO_WIN_ISO. Available:" >&2
    xorriso -indev "$VIRTIO_WIN_ISO" -ls "/$d/*" 2>/dev/null >&2 || true
    die "set WINDOWS_DRIVER_OS to one of the folders above"
  }
done
chmod -R u+w "$M"

key=
[ -n "${WINDOWS_PRODUCT_KEY:-}" ] &&
  key="<ProductKey><Key>$WINDOWS_PRODUCT_KEY</Key><WillShowUI>OnError</WillShowUI></ProductKey>"
sed -e "s|@ARCH@|$WARCH|g" -e "s|@LANG@|${WINDOWS_LANG:-en-US}|g" \
    -e "s|@IMAGE_INDEX@|${WINDOWS_IMAGE_INDEX:-1}|g" -e "s|<!--@PRODUCT_KEY@-->|$key|" \
    -e "s|@TIMEZONE@|${WINDOWS_TIMEZONE:-UTC}|g" -e "s|@USER@|$USER_NAME|g" \
    -e "s|@PASSWORD@|$PASSWORD|g" "$P/autounattend.xml" > "$M/autounattend.xml"
sed 's/$/\r/' "$P/setup.cmd" > "$M/cymira/setup.cmd"   # cmd.exe wants CRLF
cp "$OUT/bin/cym-agent.exe" "$M/cymira/"
cp "$WINFSP_MSI" "$M/cymira/winfsp.msi"
xorriso -as mkisofs -quiet -V CYMIRA -J -joliet-long -r -o "$W/setup.iso" "$M"

# UEFI NVRAM for this personality; cymd boots it with the same firmware.
cp /usr/share/qemu/edk2-i386-vars.fd "$W/efivars.fd"
qemu-img create -q -f qcow2 "$W/disk.qcow2" "${WINDOWS_DISK_SIZE:-40G}"

if [ -e /dev/kvm ]; then accel=kvm; cpu=host,hv_relaxed,hv_vapic,hv_spinlocks=0x1fff,hv_time
else accel=tcg; cpu=max; log "windows: no /dev/kvm, installing under TCG (this takes hours)"; fi
display="-display none"
[ -n "${WINDOWS_VNC:-}" ] && display="-display none -vnc $WINDOWS_VNC"

log "windows: unattended install (timeout ${WINDOWS_INSTALL_TIMEOUT:-14400}s)"
# Disk first in boot order: empty on the first boot, so OVMF falls through to
# the DVD; afterwards Windows boots from disk through every Setup reboot.
# shellcheck disable=SC2086
timeout "${WINDOWS_INSTALL_TIMEOUT:-14400}" qemu-system-x86_64 \
  -name cymira-windows-install -nodefaults -M q35 -accel $accel -cpu $cpu \
  -m "${WINDOWS_INSTALL_MEM:-4096}" -smp "${WINDOWS_INSTALL_CPUS:-2}" \
  -drive if=pflash,format=raw,readonly=on,file=/usr/share/qemu/edk2-x86_64-code.fd \
  -drive if=pflash,format=raw,file="$W/efivars.fd" \
  -drive file="$W/disk.qcow2",if=none,id=hd,format=qcow2,cache=unsafe \
  -device virtio-blk-pci,drive=hd,bootindex=0 \
  -drive file="$WINDOWS_ISO",if=none,id=win,media=cdrom,readonly=on \
  -device ide-cd,drive=win,bus=ide.0,bootindex=1 \
  -drive file="$W/setup.iso",if=none,id=setup,media=cdrom,readonly=on \
  -device ide-cd,drive=setup,bus=ide.1 \
  -netdev user,id=n0 -device virtio-net-pci,netdev=n0 \
  -device virtio-rng-pci -device VGA $display -rtc base=localtime \
  -monitor unix:"$W/monitor.sock",server,nowait &
qemu=$!
# Windows DVDs wait for "Press any key to boot from CD or DVD": press Enter
# for the first minute (keys are ignored once Setup is running).
for _ in $(seq 60); do
  [ -S "$W/monitor.sock" ] && echo "sendkey ret" | socat - "UNIX-CONNECT:$W/monitor.sock" >/dev/null 2>&1
  sleep 1
done
wait $qemu || die "install failed or timed out (rc=$?); rerun with WINDOWS_VNC=:1 to watch"

log "windows: install complete; compressing disk"
qemu-img convert -c -O qcow2 "$W/disk.qcow2" "$DEST/disk.qcow2.part"
mv "$DEST/disk.qcow2.part" "$DEST/disk.qcow2"
cp "$W/efivars.fd" "$DEST/efivars.fd"
log "windows: $(du -h "$DEST/disk.qcow2" | cut -f1) disk; rebuild the store with STORE_SIZE=64G or more"
