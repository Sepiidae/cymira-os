#!/bin/sh
# Create the machine's users (from the nucleus's /run/cymira/users) in this
# personality with identical UIDs/GIDs, using the platform's own tools.
# Run by cymd as root when a personality comes up and after `cym useradd`.
DB=/run/cymira/users
[ -f "$DB" ] || exit 0
while IFS=: read -r name uid gid gecos; do
  case "$name" in ''|\#*) continue ;; esac
  id "$name" >/dev/null 2>&1 && continue
  if command -v pw >/dev/null 2>&1; then                      # FreeBSD
    pw groupshow "$name" >/dev/null 2>&1 || pw groupadd "$name" -g "$gid"
    pw useradd "$name" -u "$uid" -g "$gid" -d "/home/$name" -s /bin/sh -c "$gecos"
  elif command -v useradd >/dev/null 2>&1; then               # shadow (Ubuntu, ...)
    getent group "$name" >/dev/null 2>&1 || groupadd -g "$gid" "$name"
    useradd -u "$uid" -g "$gid" -d "/home/$name" -M -s /bin/sh -c "$gecos" "$name"
  else                                                        # busybox (Alpine)
    grep -q "^$name:" /etc/group || addgroup -g "$gid" "$name"
    adduser -D -H -u "$uid" -G "$name" -h "/home/$name" -s /bin/sh -g "$gecos" "$name"
  fi
done < "$DB"
