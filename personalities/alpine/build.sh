#!/usr/bin/env bash
# Build the Alpine Linux personality disk image.
. "$(dirname "$0")/../../scripts/common.sh"
P=$ROOT/personalities/alpine
DEST=$OUT/store/personalities/alpine
R=$(mktemp -d)
log "building personality: alpine ($ARCH)"
apk_root "$R" alpine-baselayout busybox busybox-binsh alpine-keys alpine-release apk-tools \
  kmod libc-utils ca-certificates-bundle bubblewrap \
  labwc seatd eudev foot font-dejavu grim xdpyinfo xwininfo freerdp \
  xfce4-panel xfce4-settings xfce4-terminal thunar adwaita-icon-theme dbus swaybg
# The desktop (#8): labwc (wlroots) on the virtio-gpu the nucleus gives a GUI=1
# personality. seatd hands it the DRM/input devices. eudev classifies them
# for libinput (libudev-zero doesn't recognise QEMU's tablet, so the mouse
# was ignored). grim takes screenshots; xdpyinfo and xwininfo check X11 (Xwayland).
# Xfce on top of labwc: panel, terminal, Thunar, settings (xfconf needs a
# D-Bus session bus); swaybg paints the background. freerdp: xfreerdp3 shows
# Windows programs as their own windows (RemoteApp; /usr/libexec/cymira/guiapp).
extract_modules "$R"
install -Dm755 "$OUT/bin/cym" "$R/usr/bin/cym"
cp -a "$P/rootfs/." "$R/"
sed -i 's/^root:[^:]*:/root::/' "$R/etc/shadow"
cp "$R/etc/apk/repositories" "$R/etc/apk/repositories" 2>/dev/null || true
mkdir -p "$DEST"
cp "$P/personality.conf" "$DEST/"
rm -f "$DEST/rootfs.img" "$DEST/rootfs.qcow2"
# qcow2, so the nucleus can snapshot it live (cym snapshot).
T=$(mktemp -d)
mkfs.ext4 -q -F -L alpine -d "$R" "$T/rootfs.img" "${ALPINE_DISK_SIZE:-4G}"
qemu-img convert -O qcow2 "$T/rootfs.img" "$DEST/rootfs.qcow2"
rm -rf "$T"
rm -rf "$R"
