#!/usr/bin/env bash
# Assemble the Cymira store disk: kernels, personalities, shared home.
#
# The store is the machine's persistent state, so an existing store.img is
# updated in place, not recreated:
#   - kernel/ and every personality.conf are refreshed
#   - personalities missing from the store are added
#   - existing personality disks and /home are left alone, unless the
#     personality is named in REIMAGE="alpine freebsd"
# STORE_RESET=1 recreates the store from scratch (all state is lost).
#
# Files over 2 GiB (the Windows disk) can't go through debugfs or mkfs.ext4 -d:
# e2fsprogs 1.47.3 writes garbage past the 2 GiB mark. They are copied through
# a loop mount (kernel ext4) instead, which needs a privileged container
# (`make docker-windows` runs one); without one the build fails rather than
# corrupt the store.
. "$(dirname "$0")/common.sh"
S=$OUT/store
IMG=$OUT/store.img
mkdir -p "$S/kernel" "$S/home/root" "$S/personalities"
cp "$OUT/kernel/vmlinuz" "$OUT/kernel/guest-boot.cpio.gz" "$S/kernel/"
[ -f "$S/home/root/README" ] || cat > "$S/home/root/README" <<'TXT'
Welcome to Cymira OS. This home directory is the same in every personality.
TXT

BIG=$((2 * 1024 * 1024 * 1024))
big=()   # "SRC DST" pairs to copy through a loop mount
is_big() { [ "$(stat -c %s "$1")" -gt "$BIG" ]; }
loop_copy() {
  [ ${#big[@]} -gt 0 ] || return 0
  m=$(mktemp -d)
  if ! mount -o loop "$IMG" "$m" 2>/dev/null; then
    rmdir "$m"
    echo "build-store: can't loop-mount the store to write files over 2 GiB" \
         "(${big[*]%% *}); rerun in a privileged container (docker run --privileged)" >&2
    exit 1
  fi
  for pair in "${big[@]}"; do
    src=${pair%% *} dst=$m${pair#* }
    log "  ~ copying $(du -h "$src" | cut -f1) ${pair#* } (loop mount)"
    cp "$src" "$dst.part" && mv "$dst.part" "$dst" || { umount "$m"; exit 1; }
  done
  umount "$m"; rmdir "$m"
}

if [ ! -f "$IMG" ] || [ "${STORE_RESET:-0}" = 1 ]; then
  log "creating store (fresh)"
  rm -f "$IMG"
  rm -rf "$OUT/hostvm"   # host-run personalities' state (scripts/hostvm.sh)
  # mkfs -d writes every file, but those over 2 GiB are rewritten below.
  mkfs.ext4 -q -F -L cymira-store -d "$S" "$IMG" "${STORE_SIZE:-24G}"
  for f in "$S"/personalities/*/*; do
    is_big "$f" && big+=("$f ${f#"$S"}")
  done
  loop_copy
  log "store.img ready ($(du -h "$IMG" | cut -f1) used)"
  exit 0
fi

log "updating store in place (REIMAGE='${REIMAGE:-}')"
e2fsck -fy "$IMG" >/dev/null 2>&1 || true   # clean up after an unclean shutdown
# STORE_SIZE larger than the existing image (e.g. 64G for Windows): grow it
# in place. Never shrinks.
if [ -n "${STORE_SIZE:-}" ]; then
  want=$(numfmt --from=iec "${STORE_SIZE%B}")
  if [ "$want" -gt "$(stat -c %s "$IMG")" ]; then
    log "growing store to $STORE_SIZE"
    truncate -s "$want" "$IMG"
    resize2fs "$IMG" >/dev/null 2>&1
  fi
fi
exists() { debugfs -R "stat $1" "$IMG" 2>&1 | grep -q '^Inode:'; }
cmds=$(mktemp)
put() { # SRC DST : replace one file
  printf 'rm %s\nwrite %s %s\n' "$2" "$1" "$2" >> "$cmds"
}
for f in vmlinuz guest-boot.cpio.gz; do put "$S/kernel/$f" "/kernel/$f"; done
for d in "$S"/personalities/*/; do
  name=$(basename "$d")
  reimage=0
  case " ${REIMAGE:-} " in *" $name "*) reimage=1 ;; esac
  # A host-run personality (macOS, scripts/hostvm.sh) keeps its live disk
  # outside the store; reimaging resets that copy too.
  [ "$reimage" = 1 ] && [ -d "$OUT/hostvm/$name" ] && { log "  - resetting host-run $name"; rm -rf "$OUT/hostvm/$name"; }
  if ! exists "/personalities/$name"; then
    log "  + adding personality $name"
    printf 'mkdir /personalities/%s\n' "$name" >> "$cmds"
    reimage=1
  fi
  for f in "$d"*; do
    base=$(basename "$f")
    # New files (e.g. a disk renamed by a format change) are always written;
    # existing disks only with REIMAGE, so personality state survives rebuilds.
    if [ "$base" = personality.conf ] || [ "$reimage" = 1 ] ||
       ! exists "/personalities/$name/$base"; then
      if is_big "$f"; then
        big+=("$f /personalities/$name/$base")
      else
        [ "$base" = personality.conf ] || log "  ~ writing $name/$base"
        put "$f" "/personalities/$name/$base"
      fi
    fi
  done
done
debugfs -w -f "$cmds" "$IMG" 2>&1 | grep -viE '^debugfs|^(rm|write|mkdir) |Allocated inode|File not found by ext2_lookup' || true
rm -f "$cmds"
loop_copy
e2fsck -fy "$IMG" >/dev/null 2>&1 || true
log "store.img updated ($(du -h "$IMG" | cut -f1) used)"
