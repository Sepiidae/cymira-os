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
. "$(dirname "$0")/common.sh"
S=$OUT/store
IMG=$OUT/store.img
mkdir -p "$S/kernel" "$S/home/root" "$S/personalities"
cp "$OUT/kernel/vmlinuz" "$OUT/kernel/guest-boot.cpio.gz" "$S/kernel/"
[ -f "$S/home/root/README" ] || cat > "$S/home/root/README" <<'TXT'
Welcome to Cymira OS. This home directory is the same in every personality.
TXT

if [ ! -f "$IMG" ] || [ "${STORE_RESET:-0}" = 1 ]; then
  log "creating store (fresh)"
  rm -f "$IMG"
  mkfs.ext4 -q -F -L cymira-store -d "$S" "$IMG" "${STORE_SIZE:-24G}"
  log "store.img ready ($(du -h "$IMG" | cut -f1) used)"
  exit 0
fi

log "updating store in place (REIMAGE='${REIMAGE:-}')"
e2fsck -fy "$IMG" >/dev/null 2>&1 || true   # clean up after an unclean shutdown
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
      [ "$base" = personality.conf ] || log "  ~ writing $name/$base"
      put "$f" "/personalities/$name/$base"
    fi
  done
done
debugfs -w -f "$cmds" "$IMG" 2>&1 | grep -viE '^debugfs|^(rm|write|mkdir) |Allocated inode|File not found by ext2_lookup' || true
rm -f "$cmds"
e2fsck -fy "$IMG" >/dev/null 2>&1 || true
log "store.img updated ($(du -h "$IMG" | cut -f1) used)"
