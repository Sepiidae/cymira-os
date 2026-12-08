#!/usr/bin/env bash
# Run the unattended Windows install prepared by build.sh in WORKDIR:
#   install.sh WORKDIR WINDOWS_ISO
# WORKDIR holds setup.iso, efivars.fd, disk.qcow2 and install.conf (ARCH=...).
# On success it creates WORKDIR/installed; build.sh then compresses the disk
# into the store.
#
# Runs inside the build container (KVM or TCG) and, unlike the other build
# scripts, also on a macOS host (HVF): installing Windows under TCG takes
# hours, while `make docker-windows` on an Apple Silicon Mac uses
# Homebrew's qemu with HVF and finishes in about half an hour.
set -euo pipefail
W=$(cd "${1:?usage: install.sh WORKDIR WINDOWS_ISO}" && pwd)
ISO=${2:?usage: install.sh WORKDIR WINDOWS_ISO}
[ -f "$ISO" ] || { echo "install.sh: no such ISO: $ISO" >&2; exit 1; }
# shellcheck disable=SC1091
. "$W/install.conf"     # ARCH=x86_64|aarch64
log() { printf '\033[1;36m==>\033[0m %s\n' "$*" >&2; }

HOST_ARCH=$(uname -m); [ "$HOST_ARCH" = arm64 ] && HOST_ARCH=aarch64
QEMU=qemu-system-$ARCH
command -v "$QEMU" >/dev/null || { echo "install.sh: $QEMU not found" >&2; exit 1; }
FW=
for d in "$(dirname "$(command -v "$QEMU")")/../share/qemu" /usr/share/qemu; do
  [ -f "$d/edk2-$ARCH-code.fd" ] && { FW=$d/edk2-$ARCH-code.fd; break; }
done
[ -n "$FW" ] || { echo "install.sh: no edk2-$ARCH-code.fd firmware" >&2; exit 1; }

accel=tcg cpu=max
if [ "$HOST_ARCH" = "$ARCH" ]; then
  case "$(uname -s)" in
    Darwin) accel=hvf cpu=host ;;
    Linux)  [ -w /dev/kvm ] && accel=kvm cpu=host ;;
  esac
fi
[ "$accel" = kvm ] && [ "$ARCH" = x86_64 ] && cpu=host,hv_relaxed,hv_vapic,hv_spinlocks=0x1fff,hv_time
[ "$accel" = tcg ] && log "windows: no hardware acceleration, installing under TCG (this takes hours)"

display="-display none"
[ -n "${WINDOWS_VNC:-}" ] && display="-display none -vnc $WINDOWS_VNC"

# Disk first in boot order: empty on the first boot, so the firmware falls
# through to the DVD; afterwards Windows boots from disk through every reboot.
case "$ARCH" in
  x86_64)
    # shellcheck disable=SC2054
    args=(-M q35
      -drive if=pflash,format=raw,readonly=on,file="$FW"
      -drive if=pflash,format=raw,file="$W/efivars.fd"
      -device virtio-blk-pci,drive=hd,bootindex=0
      -device ide-cd,drive=win,bus=ide.0,bootindex=1
      -device ide-cd,drive=setup,bus=ide.1
      -device VGA) ;;
  aarch64)
    # Windows on Arm needs GICv3. There is no IDE on virt: both DVDs are USB
    # mass storage, which Windows PE drives with inbox drivers (it can't see
    # virtio devices until it has loaded viostor from the setup DVD).
    # shellcheck disable=SC2054
    args=(-M virt,gic-version=3
      -drive if=pflash,format=raw,readonly=on,file="$FW"
      -drive if=pflash,format=raw,file="$W/efivars.fd"
      -device virtio-blk-pci,drive=hd,bootindex=0
      -device qemu-xhci,id=xhci
      -device usb-storage,bus=xhci.0,drive=win,bootindex=1
      -device usb-storage,bus=xhci.0,drive=setup
      -device usb-kbd,bus=xhci.0 -device usb-tablet,bus=xhci.0
      -device ramfb) ;;
esac

log "windows: unattended install ($ARCH, $accel; timeout ${WINDOWS_INSTALL_TIMEOUT:-14400}s)"
rm -f "$W/monitor.sock" "$W/installed" "$W/provisioned" "$W/serial.log"
# shellcheck disable=SC2086
timeout "${WINDOWS_INSTALL_TIMEOUT:-14400}" "$QEMU" \
  -name cymira-windows-install -nodefaults -accel $accel -cpu $cpu \
  -m "${WINDOWS_INSTALL_MEM:-4096}" -smp "${WINDOWS_INSTALL_CPUS:-4}" \
  -drive file="$W/disk.qcow2",if=none,id=hd,format=qcow2,cache=unsafe \
  -drive file="$ISO",if=none,id=win,media=cdrom,readonly=on \
  -drive file="$W/setup.iso",if=none,id=setup,media=cdrom,readonly=on \
  "${args[@]}" \
  -netdev "user,id=n0,guestfwd=tcp:10.0.2.100:5000-cmd:sh -c 'cat > \"$W/provisioned\"'" \
  -device virtio-net-pci,netdev=n0 \
  -device virtio-rng-pci $display -rtc base=localtime \
  -serial file:"$W/serial.log" \
  -monitor unix:"$W/monitor.sock",server,nowait &
qemu=$!
trap 'kill $qemu 2>/dev/null; exit 1' INT TERM
# Windows DVDs wait a few seconds for "Press any key to boot from CD or DVD".
# Press Enter until 25 s after the firmware starts a boot option (edk2 logs
# "BdsDxe: starting Boot..." on the serial port), or for 30 s if it never
# says so (the prompt can take >10 s over slow USB). Not much longer: once
# Setup is up (boot.wim takes a minute to load), it takes a stray Enter as a click on
# its "Support" link and stops behind a dialog.
monitor() {
  if command -v socat >/dev/null; then socat -t 1 - "UNIX-CONNECT:$W/monitor.sock"
  else nc -w 1 -U "$W/monitor.sock"; fi
}
stop=30 seen=0
for i in $(seq 90); do
  [ $seen = 0 ] && grep -q "starting Boot" "$W/serial.log" 2>/dev/null && { seen=1; stop=$((i + 25)); }
  [ "$i" -gt "$stop" ] && break
  [ -S "$W/monitor.sock" ] && echo "sendkey ret" | monitor >/dev/null 2>&1 || true
  sleep 1
done
# Success needs a positive signal: setup.cmd's last step, just before it
# powers the VM off, sends "cymira-provisioned" to 10.0.2.100:5000, which the
# guestfwd above writes to $W/provisioned (libslirp splits the cmd: like a
# shell would but doesn't run one, hence the sh -c). QEMU exiting without it (Setup
# failed and rebooted into nothing, timeout, kill, crash) is a failure, even
# with status 0. (Polling the monitor for the power-off instead is unreliable:
# QEMU's monitor socket can stop accepting after many short connections.)
rc=0; wait $qemu || rc=$?
if grep -q cymira-provisioned "$W/provisioned" 2>/dev/null; then
  touch "$W/installed"
  log "windows: install complete"
  exit 0
fi
echo "install.sh: QEMU exited (rc=$rc) without the guest reporting that provisioning" \
     "finished: install failed, timed out or was interrupted; rerun with WINDOWS_VNC=:1 to watch" >&2
exit 1
