#!/usr/bin/env bash
# Run a personality's VM on the host, beside the nucleus, instead of nested
# inside it. Used on macOS (HVF), where a nested guest crosses two hypervisors:
# Windows takes ~15 minutes to boot nested and about one minute here. Linux
# hosts and real hardware never use this; there the nucleus runs it (KVM).
#
#   hostvm.sh NAME          start NAME (or attach to it if it's running) and
#                           stay until it exits. Run by the nucleus's QEMU
#                           through a guestfwd (see run.sh) when cymd boots NAME:
#                           stdin/stdout are that connection. The guest's serial
#                           console is streamed over it, then one final line
#                           "cymira-hostvm-rc=N" (QEMU's exit status), so cymd
#                           supervises it exactly like a VM it runs itself.
#   hostvm.sh --stop NAME   power NAME off (ACPI, then kill after 60 s), if
#                           the session in $CYMIRA_SESSION started it. run.sh
#                           calls this when the machine exits.
#
# State lives in $OUT/hostvm/NAME (mode 0700): the live disk and NVRAM, seeded
# once from the build output (an APFS clone, so instant), console.log,
# qemu.log, monitor.sock, agent.sock, and port-N.sock for each port in the
# personality's PORTS= (Windows: 3389, RDP for RemoteApp windows). The agent
# runs as SYSTEM and trusts whatever reaches its port, and RDP logs in as an
# Administrator, so they're forwarded to these unix sockets, never to a TCP
# port other local users (or the network) could open. run.sh connects each
# one to the nucleus with a guestfwd. build-store.sh removes this directory
# when the personality is reimaged.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT=${CYMIRA_OUT:-$ROOT/out}
stop=0
[ "${1:-}" = --stop ] && { stop=1; shift; }
NAME=${1:?usage: hostvm.sh [--stop] NAME}
SRC=$OUT/store/personalities/$NAME
W=$OUT/hostvm/$NAME
umask 077
mkdir -p "$W" && chmod 700 "$W"

running() { [ -f "$W/qemu.pid" ] && kill -0 "$(cat "$W/qemu.pid")" 2>/dev/null; }
monitor() { nc -U -w 2 "$W/monitor.sock" >/dev/null 2>&1; }

if [ $stop = 1 ]; then
  running || exit 0
  [ "$(cat "$W/session" 2>/dev/null)" = "${CYMIRA_SESSION:-}" ] || exit 0
  echo "hostvm: powering off $NAME" >&2
  echo system_powerdown | monitor
  for _ in $(seq 60); do running || exit 0; sleep 1; done
  kill "$(cat "$W/qemu.pid")" 2>/dev/null
  exit 0
fi

exec 2>>"$W/qemu.log" </dev/null
DISK=disk.qcow2 DISK_FORMAT=qcow2 MEM=4096 CPUS=2 EXTRA_ARGS= TYPE= PORTS=
# shellcheck disable=SC1091
. "$SRC/personality.conf"

if ! running; then
  if [ ! -f "$W/$DISK" ]; then
    for f in "$DISK" efivars.fd; do
      [ -f "$SRC/$f" ] || continue
      cp -c "$SRC/$f" "$W/$f" 2>/dev/null || cp "$SRC/$f" "$W/$f"
    done
  fi
  ARCH=$(uname -m); [ "$ARCH" = arm64 ] && ARCH=aarch64
  QEMU=qemu-system-$ARCH
  FW=
  for d in "$(dirname "$(command -v "$QEMU")")/../share/qemu" /usr/share/qemu; do
    [ -f "$d/edk2-$ARCH-code.fd" ] && { FW=$d/edk2-$ARCH-code.fd; break; }
  done
  case "$(uname -s)" in Darwin) accel=hvf ;; *) accel=kvm ;; esac
  case "$ARCH" in
    aarch64) machine=virt,gic-version=3; display=ramfb ;;
    x86_64)  machine=q35;                display=VGA ;;
  esac
  # Its screen: vnc://localhost:5912. A port in use (another session) only
  # costs the screen, never the personality.
  vnc= port=${CYMIRA_WIN_VNC_PORT:-5912}
  if [ "$port" != 0 ]; then
    if nc -z 127.0.0.1 "$port" 2>/dev/null; then echo "port $port in use: no VNC screen" >&2
    else vnc="-vnc 127.0.0.1:$((port - 5900))"; fi
  fi
  rm -f "$W/agent.sock" "$W/monitor.sock" "$W"/port-*.sock
  fwd="hostfwd=unix:$W/agent.sock-:5555"
  for p in $PORTS; do fwd="$fwd,hostfwd=unix:$W/port-$p.sock-:$p"; done
  : > "$W/console.log"
  echo "== $(date) starting $NAME ($accel, ${MEM}M, $CPUS CPUs)" >&2
  # shellcheck disable=SC2086
  "$QEMU" -name "cymira-hostvm-$NAME" -nodefaults -M "$machine" -accel $accel -cpu host \
    -m "$MEM" -smp "$CPUS" -display none -no-reboot \
    -netdev "user,id=n0,$fwd" -device virtio-net-pci,netdev=n0 \
    -device virtio-rng-pci \
    -drive "file=$W/$DISK,if=virtio,format=$DISK_FORMAT,cache=writeback" \
    -drive "if=pflash,format=raw,readonly=on,file=$FW" \
    -drive "if=pflash,format=raw,file=$W/efivars.fd" \
    -rtc base=localtime -device $display $vnc \
    -serial "file:$W/console.log" -monitor "unix:$W/monitor.sock,server,nowait" \
    $EXTRA_ARGS &
  echo $! > "$W/qemu.pid"
  echo "${CYMIRA_SESSION:-}" > "$W/session"
fi

tail -n +1 -f "$W/console.log" &
tailpid=$!
pid=$(cat "$W/qemu.pid")
if wait "$pid" 2>/dev/null; then rc=0; else rc=$?; fi
# Not our child (another connection started it): poll until it exits.
while kill -0 "$pid" 2>/dev/null; do sleep 2; done
[ "$rc" = 127 ] && rc=0
sleep 1; kill $tailpid 2>/dev/null; wait $tailpid 2>/dev/null
echo "== $(date) $NAME exited (rc=$rc)" >&2
printf '\ncymira-hostvm-rc=%s\n' "$rc"
