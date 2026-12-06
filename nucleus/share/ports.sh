#!/bin/sh
# Print the TCP ports this personality serves to the outside world, one per
# line (wildcard listeners only; loopback-only listeners stay private).
if [ -r /proc/net/tcp ]; then                                   # Linux
  for p in $(cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | awk '
      NR > 1 && $4 == "0A" {
        split($2, a, ":")
        if (a[1] ~ /^0+$/) print a[2]     # 0.0.0.0 / :: only
      }'); do
    printf '%d\n' "0x$p"
  done | sort -un
elif command -v sockstat >/dev/null 2>&1; then                  # FreeBSD
  sockstat -46lq -P tcp 2>/dev/null | awk '
    { l = $6; if (l ~ /^\*:[0-9]+$/) { sub(/^\*:/, "", l); print l } }' | sort -un
fi
