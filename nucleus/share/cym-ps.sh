#!/bin/sh
# cym ps / cym kill: one process table for the whole machine.
# Machine-global PIDs: CID * 1000000 + local pid, so a PID names a process
# no matter which personality runs it. Works from any personality (POSIX sh).
#   cym ps [-a]          (-a: include kernel threads)
#   cym kill [-SIG] GPID...
RUN=${CYMIRA_RUN:-/run/cymira}

cid_of() { # personality -> CID (from its addr or its conf-derived id file)
  cat "$RUN/personalities/$1/cid" 2>/dev/null
}

# Prints "pid user command" lines for the personality it runs in.
LISTER='
if [ -d /proc/1 ] && [ -r /proc/1/cmdline ]; then
  for d in /proc/[0-9]*; do
    pid=${d#/proc/}
    cmd=$(tr "\000" " " < $d/cmdline 2>/dev/null)
    if [ -z "$cmd" ]; then
      [ "$ALL" = 1 ] || continue
      cmd="[$(cat $d/comm 2>/dev/null)]"
    fi
    uid=$(awk "/^Uid:/{print \$2}" $d/status 2>/dev/null)
    user=$(awk -F: -v u="$uid" "\$3==u{print \$1; exit}" /etc/passwd 2>/dev/null)
    echo "$pid ${user:-$uid} $cmd"
  done
else
  ps -axww -o pid= -o user= -o command= 2>/dev/null
fi'

do_ps() {
  ALL=0; [ "$1" = -a ] && ALL=1
  printf '%10s  %-8s  %s\n' PID USER COMMAND
  for P in "$RUN"/personalities/*/; do
    name=$(basename "$P")
    [ "$(cat "$P/state" 2>/dev/null)" = up ] || continue
    # The nucleus is the machine's "kernel": hidden unless -a.
    [ "$name" = nucleus ] && [ "$ALL" != 1 ] && continue
    cid=$(cid_of "$name"); [ -n "$cid" ] || continue
    CYM_NOPTY=1 cym exec "$name" env ALL=$ALL sh -c "$LISTER" </dev/null 2>/dev/null |
      awk -v cid="$cid" '$1 ~ /^[0-9]+$/ {
        pid=$1; user=$2; $1=""; $2=""; sub(/^  */, "")
        printf "%10d  %-8s  %s\n", cid * 1000000 + pid, user, $0 }'
  done | sort -n
}

do_kill() {
  sig=TERM
  case "$1" in -*) sig=${1#-}; shift ;; esac
  [ $# -gt 0 ] || { echo "usage: cym kill [-SIG] GPID..." >&2; exit 2; }
  rc=0
  for g in "$@"; do
    case "$g" in *[!0-9]*|'') echo "cym kill: bad pid $g" >&2; rc=1; continue ;; esac
    cid=$((g / 1000000)) pid=$((g % 1000000)) target=
    for P in "$RUN"/personalities/*/; do
      [ "$(cid_of "$(basename "$P")")" = "$cid" ] && target=$(basename "$P")
    done
    if [ -z "$target" ]; then echo "cym kill: no such process $g" >&2; rc=1; continue; fi
    CYM_NOPTY=1 cym exec "$target" kill -s "$sig" "$pid" </dev/null || rc=1
  done
  exit $rc
}

case "$1" in
  ps) shift; do_ps "$@" ;;
  kill) shift; do_kill "$@" ;;
  *) echo "usage: cym ps [-a] | cym kill [-SIG] GPID..." >&2; exit 2 ;;
esac
