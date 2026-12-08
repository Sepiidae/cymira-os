case ":$PATH:" in *:/run/cymira/bin:*) ;; *) PATH="$PATH:/run/cymira/bin" ;; esac
export PATH
export HOME=/home/root
[ -d "$HOME" ] && cd "$HOME"
PS1='\u@\h:\w\$ '
# The desktop (#8): GUI programs started from any shell here open on it.
# Keyed on the screen, not the socket: the console session starts before
# the compositor does.
if [ -e /dev/dri/card0 ] && [ "$(id -u)" = 0 ]; then
  export XDG_RUNTIME_DIR=/run/user/0
  [ -n "$WAYLAND_DISPLAY" ] || export WAYLAND_DISPLAY=wayland-0
  # X11 apps: labwc's Xwayland, started on the first X client.
  [ -n "$DISPLAY" ] || export DISPLAY=:0
  [ -n "$DBUS_SESSION_BUS_ADDRESS" ] || export DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/0/bus
fi
