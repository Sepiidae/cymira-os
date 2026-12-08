#!/usr/bin/env bash
# Boot the Cymira nucleus on "hardware" -- here, QEMU. Works on a macOS host
# (HVF), a Linux host (KVM) or anywhere else (TCG, slow).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT=${CYMIRA_OUT:-$ROOT/out}
ARCH=${CYMIRA_ARCH:-$(file -b "$OUT/bin/cym" | grep -q aarch64 && echo aarch64 || echo x86_64)}
HOST_ARCH=$(uname -m); [ "$HOST_ARCH" = arm64 ] && HOST_ARCH=aarch64

# CYMIRA_DISK=1: boot out/cymira-disk.img through UEFI firmware, like a real
# machine (make docker-disk DISK_CONSOLE=serial), instead of -kernel/-initrd.
if [ "${CYMIRA_DISK:-0}" = 1 ]; then NEED=cymira-disk.img; else NEED="kernel-nucleus/vmlinuz nucleus.cpio.gz store.img"; fi
for f in $NEED; do
  [ -f "$OUT/$f" ] || { echo "missing $OUT/$f -- run 'make docker-build' first" >&2; exit 1; }
done

# One machine per out/: two sessions would write the same store.img (and
# share a host-run Windows). QEMU's image locking doesn't work on macOS, so
# take our own lock: a directory holding the session's PID, stale if that
# process is gone.
LOCK=$OUT/.session.lock
if ! mkdir "$LOCK" 2>/dev/null; then
  other=$(cat "$LOCK/pid" 2>/dev/null)
  if [ -n "$other" ] && kill -0 "$other" 2>/dev/null; then
    echo "run.sh: another Cymira session (pid $other) is using $OUT; shut it down first" >&2
    exit 1
  fi
  rm -rf "$LOCK"; mkdir "$LOCK" || exit 1
fi
echo $$ > "$LOCK/pid"

ACCEL=tcg CPU=max
if [ "$HOST_ARCH" = "$ARCH" ]; then
  case "$(uname -s)" in
    Darwin) ACCEL=hvf CPU=host ;;
    Linux)  [ -w /dev/kvm ] && ACCEL=kvm CPU=host ;;
  esac
fi

case "$ARCH" in
  aarch64) MACHINE=virt; CONSOLE=ttyAMA0
           # Nested virtualisation lets personalities use KVM inside the nucleus.
           [ "${CYMIRA_NESTED:-1}" = 1 ] && [ "$ACCEL" != tcg ] && MACHINE=virt,virtualization=on ;;
  x86_64)  MACHINE=q35; CONSOLE=ttyS0 ;;
esac

# Development: forward these host ports to the machine (CYMIRA_FWD="8080 2222").
FWD=""
for p in ${CYMIRA_FWD:-}; do FWD="$FWD,hostfwd=tcp::$p-:$p"; done
# The desktop (#8): the GUI personality's screen is VNC on the nucleus's
# port 5900. Forward it to localhost only (VNC here has no password), on
# 5910 by default because macOS's own Screen Sharing server may hold 5900.
# Open vnc://localhost:5910. CYMIRA_VNC_PORT=0 turns it off.
VNC_PORT=${CYMIRA_VNC_PORT:-5910}
[ "$VNC_PORT" != 0 ] && FWD="$FWD,hostfwd=tcp:127.0.0.1:$VNC_PORT-:5900"
# The Windows personality's screen, when it's built: vnc://localhost:5912
# (forwarded from its VNC :1 in the nucleus, or served by the host-run VM).
# CYMIRA_WIN_VNC_PORT=0 turns it off.

# The Windows personality (its personality.conf: 8 GiB, 4 vCPUs). Nested
# under HVF (macOS) it crosses two hypervisors and takes ~15 minutes to boot,
# so there the host runs it beside the nucleus (scripts/hostvm.sh, ~1 minute),
# still supervised by cymd (cymira.hostvm). Elsewhere (Linux/KVM, the UEFI disk
# image, real hardware) the nucleus runs it, and grows to make room.
# CYMIRA_HOSTVM=0 forces nesting.
HOSTVM=
export CYMIRA_SESSION=$$
if [ -f "$OUT/store/personalities/windows/disk.qcow2" ]; then
  if [ "$ACCEL" = hvf ] && [ "${CYMIRA_HOSTVM:-1}" = 1 ] && [ "${CYMIRA_DISK:-0}" != 1 ]; then
    HOSTVM=windows
    CID=$(sed -n 's/^CID=\([0-9]*\).*/\1/p' "$OUT/store/personalities/windows/personality.conf")
    FWD="$FWD,guestfwd=tcp:10.0.2.100:$((7000 + CID))-cmd:'$ROOT/scripts/hostvm.sh' windows"
    FWD="$FWD,guestfwd=tcp:10.0.2.100:$((6000 + CID))-cmd:nc -U '$OUT/hostvm/windows/agent.sock'"
    # Its PORTS= (RDP, for RemoteApp windows on the desktop): the nucleus's
    # portroute relays 127.0.0.1:PORT to 10.0.2.100:PORT, and this connects
    # that to the VM's unix socket (never a TCP port on this host).
    for p in $(sed -n 's/^PORTS="*\([0-9 ]*\).*/\1/p' "$OUT/store/personalities/windows/personality.conf"); do
      FWD="$FWD,guestfwd=tcp:10.0.2.100:$p-cmd:nc -U '$OUT/hostvm/windows/port-$p.sock'"
    done
    CYMIRA_CMDLINE="cymira.hostvm=windows ${CYMIRA_CMDLINE:-}"
    MEM=${CYMIRA_MEM:-3072} SMP=${CYMIRA_SMP:-2}
  else
    MEM=${CYMIRA_MEM:-16384} SMP=${CYMIRA_SMP:-6}
    WIN_VNC_PORT=${CYMIRA_WIN_VNC_PORT:-5912}
    [ "$WIN_VNC_PORT" != 0 ] && FWD="$FWD,hostfwd=tcp:127.0.0.1:$WIN_VNC_PORT-:5901"
  fi
else
  MEM=${CYMIRA_MEM:-3072} SMP=${CYMIRA_SMP:-2}
fi

# Nested KVM inside an emulated (TCG) nucleus is unreliable: emulate there too.
[ "$ACCEL" = tcg ] && CYMIRA_CMDLINE="cymira.accel=tcg ${CYMIRA_CMDLINE:-}"

if [ "${CYMIRA_DISK:-0}" = 1 ]; then
  # The disk carries its own kernel command line (in the UKI).
  # edk2 (stable202408) hangs at EL2 under HVF: no nested virtualization
  # there, so personalities are emulated (slower) in this mode on macOS.
  if [ "$ACCEL" = hvf ] && [ "$MACHINE" != virt ]; then
    echo "run.sh: UEFI + HVF: disabling nested virtualization" >&2
    MACHINE=virt
  fi
  FW=""
  for d in "$OUT/firmware" "$(dirname "$(command -v "qemu-system-$ARCH")")/../share/qemu" /usr/share/qemu; do
    [ -f "$d/edk2-$ARCH-code.fd" ] && { FW=$d/edk2-$ARCH-code.fd; break; }
  done
  [ -n "$FW" ] || { echo "no edk2-$ARCH-code.fd UEFI firmware found" >&2; exit 1; }
  if [ "$ARCH" = aarch64 ]; then BOOT=(-bios "$FW")
  else BOOT=(-drive "if=pflash,format=raw,readonly=on,file=$FW"); fi
  BOOT+=(-drive "file=$OUT/cymira-disk.img,if=virtio,format=raw,cache=writeback")
else
  BOOT=(-kernel "$OUT/kernel-nucleus/vmlinuz" -initrd "$OUT/nucleus.cpio.gz"
        -append "console=$CONSOLE quiet ${CYMIRA_CMDLINE:-}"
        -drive "file=$OUT/store.img,if=virtio,format=raw,cache=writeback")
fi

QEMU_ARGS=(-M "$MACHINE" -accel "$ACCEL" -cpu "$CPU" -m "$MEM" -smp "$SMP"
  "${BOOT[@]}"
  -nic "user,model=virtio-net-pci$FWD"
  -device virtio-rng-pci
  -nographic)
if [ -z "$HOSTVM" ]; then
  # exec keeps our PID, so the lock stays held by the running QEMU.
  set -x
  # shellcheck disable=SC2086
  exec "qemu-system-$ARCH" "${QEMU_ARGS[@]}" ${CYMIRA_QEMU_ARGS:-}
fi
# A host-run personality is powered off with the machine (normally the
# nucleus's shutdown already asked it to; this covers Ctrl-a x, a crash, or
# run.sh being killed, e.g. its terminal closing). QEMU runs in the background
# so that a signal runs the cleanup at once (bash defers traps while a
# foreground child runs); stdin is passed on explicitly, since a background
# command's stdin is otherwise /dev/null.
cleanup() {
  [ -n "${qpid:-}" ] && kill "$qpid" 2>/dev/null && wait "$qpid" 2>/dev/null
  rm -rf "$LOCK"
  # Detached: powering Windows off takes up to a minute, and whoever stopped
  # us may not wait that long (tests/boot.py sends SIGKILL after 5 s).
  nohup "$ROOT/scripts/hostvm.sh" --stop "$HOSTVM" </dev/null >/dev/null 2>&1 &
}
trap cleanup EXIT
trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM
set -x
# shellcheck disable=SC2086
"qemu-system-$ARCH" "${QEMU_ARGS[@]}" ${CYMIRA_QEMU_ARGS:-} <&0 &
qpid=$!
set +x
wait "$qpid"; rc=$?
qpid=
exit $rc
