#!/bin/sh
# Runs inside a Linux *host* personality on behalf of the nucleus (cymd).
# Distributed by the nucleus at /run/cymira/lib/container-host.sh, so hosts
# need nothing but bubblewrap.
#   container-host.sh exists NAME
#   container-host.sh create NAME   < rootfs.tar.gz
#   container-host.sh run NAME PORT  (foreground; the container lives as long as this)
set -e
BASE=/var/lib/cymira/containers
cmd=$1 name=$2
case "$name" in ''|*/*|.*) echo "bad container name" >&2; exit 2 ;; esac
R=$BASE/$name/rootfs

case "$cmd" in
  exists)
    [ -e "$BASE/$name/.complete" ] ;;
  create)
    rm -rf "$BASE/$name.new"
    mkdir -p "$BASE/$name.new" "$BASE/$name"
    tar -xzf - -C "$BASE/$name.new" --numeric-owner
    sync    # durable before it counts as created (ext4 delalloc + power loss)
    rm -rf "$R"
    mv "$BASE/$name.new" "$R"
    : > "$BASE/$name/.complete"
    sync
    echo "container $name: rootfs unpacked" ;;
  run)
    port=$3
    command -v bwrap >/dev/null || apk add -q bubblewrap
    mkdir -p "$R/home" "$R/run/cymira" "$R/tmp"
    # The host's display (#8): Wayland and X11 sockets, so GUI apps in the
    # container open on the desktop like the host's own.
    gui=
    for d in /run/user/0 /tmp/.X11-unix; do
      [ -d "$d" ] && gui="$gui --bind $d $d"
    done
    # Same identity, same /home, same registry as every other personality.
    # No network namespace: the container shares its host's network.
    # /tmp must be 1777 like a real one: apt verifies signatures as _apt.
    exec bwrap \
      --bind "$R" / \
      --dev /dev --proc /proc \
      --perms 1777 --tmpfs /tmp \
      --bind /home /home \
      --ro-bind /run/cymira /run/cymira \
      --ro-bind /run/cymira/lib/cym /usr/bin/cym \
      --ro-bind /etc/resolv.conf /etc/resolv.conf \
      $gui \
      --unshare-pid --unshare-ipc --unshare-uts --hostname cymira \
      --die-with-parent --new-session \
      --clearenv \
      --setenv PATH /usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/run/cymira/bin \
      --setenv HOME /home/root \
      /usr/bin/cym agent -v "$port" -t "$port" -l none ;;   # host's netns: its agent forwards localhost
  *)
    echo "usage: container-host.sh exists|create|run NAME [PORT]" >&2; exit 2 ;;
esac
