#!/bin/sh
# Host-independent test of cym agent/portd/exec/trampoline over unix + TCP.
# Run inside the build container:  docker run --rm -v $PWD:/src cymira-os tests/smoke-cym.sh
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
CYM=$T/cym
gcc -Wall -Wextra -Werror -Os -static -pthread -o "$CYM" "$ROOT/src/cym/cym.c" || exit 1
export CYMIRA_RUN=$T/run CYM_NOPTY=1
mkdir -p $CYMIRA_RUN/personalities/demo $CYMIRA_RUN/routes
echo tcp:127.0.0.1:15555 > $CYMIRA_RUN/personalities/demo/addr
echo up > $CYMIRA_RUN/personalities/demo/state
echo demo > $CYMIRA_RUN/routes/uname
# The personality token, as cymd would deliver it (see "identity" below).
mkdir -p /run/cymira-priv/tokens
printf 'demo\nsecret-token\n' > /run/cymira-token; chmod 600 /run/cymira-token
echo secret-token > /run/cymira-priv/tokens/demo
# -l: the localhost forwarder's machine address (10.0.2.2 in a guest).
$CYM agent -v 0 -t 15555 -a 127.0.0.1 -l 127.0.0.2 2>/dev/null & A=$!
export CYM_POLICY=$T/policy
$CYM portd -v 0 -t 15554 2>/dev/null & P=$!
trap 'kill $A $P 2>/dev/null; rm -rf $T' EXIT
sleep 1
fail=0
check() { # desc expected actual
  if [ "$2" = "$3" ]; then echo "[PASS] $1"; else echo "[FAIL] $1: expected '$2' got '$3'"; fail=1; fi
}
check "ls"            "demo             up         tcp:127.0.0.1:15555" "$($CYM ls)"
check "stdout"        "out" "$($CYM exec demo -- sh -c 'echo out; echo err >&2' 2>/dev/null)"
check "stderr"        "err" "$($CYM exec demo -- sh -c 'echo out; echo err >&2' 2>&1 >/dev/null)"
$CYM exec demo sh -c 'exit 7'; check "exit status" 7 $?
check "stdin"         "HELLO" "$(echo hello | $CYM exec demo tr a-z A-Z)"
check "cwd"           "$T" "$(cd $T && $CYM exec demo pwd)"
ln -s "$CYM" "$T/uname"
check "trampoline"    "$(uname -m)" "$($T/uname -m)"
$CYM exec nope true 2>/dev/null; check "unknown personality" 127 $?
$CYM exec demo sh -c 'kill -TERM $$'; check "signal exit" 143 $?
head -c 3000000 /dev/urandom > $T/big
$CYM exec demo cat < $T/big | cmp -s - $T/big; check "3MB round trip" 0 $?
# Flow control: a big stream whose consumer starts late used to deadlock
# (both ends blocked writing). Each direction now has its own thread.
check "300MB with late consumer" "300000000" "$(head -c 300000000 /dev/zero | timeout 120 $CYM exec demo cat | (sleep 3; wc -c) | tr -d ' ')"
check "portd over tcp" "viatcp" "$(CYMIRA_PORTD=tcp:127.0.0.1:15554 $CYM exec demo echo viatcp)"
# Security: an agent only serves the nucleus. With the default allow-list
# (10.0.2.2, the QEMU host alias), a local peer must be refused.
$CYM agent -v 0 -t 15557 -r none 2>/dev/null & L=$!
sleep 0.5
out=$(CYMIRA_DIRECT=tcp:127.0.0.1:15557 $CYM exec any echo ran 2>/dev/null); rc=$?
check "agent refuses non-nucleus peer" "refused" "$([ "$rc" -ne 0 ] && [ -z "$out" ] && echo refused)"
kill $L 2>/dev/null
# Identity: the agent's local relay vouches for its caller (kernel uid) with
# the personality token; portd passes the identity on; the agent drops to it.
id alice >/dev/null 2>&1 || adduser -D alice 2>/dev/null
chmod 755 $T $CYM
check "identity: root via relay" "root" "$($CYM exec demo id -un)"
check "identity: user via relay" "alice" "$(su alice -s /bin/sh -c "CYMIRA_RUN=$CYMIRA_RUN CYM_NOPTY=1 $CYM exec demo id -un" 2>&1)"
# Policy (#10): portd matches caller personality, target and user; first rule wins.
printf '# test\nallow demo demo root\ndeny demo demo\n' > $CYM_POLICY
check "policy: allowed rule" "root" "$($CYM exec demo id -un)"
check "policy: denied by rule" "denied" "$(su alice -s /bin/sh -c "CYMIRA_RUN=$CYMIRA_RUN CYM_NOPTY=1 $CYM exec demo id -un" 2>&1 | grep -o denied)"
rm -f $CYM_POLICY
check "identity: forged token -> nobody" "nobody" "$(echo bad > /run/cymira-priv/tokens/demo; su alice -s /bin/sh -c "CYMIRA_RUN=$CYMIRA_RUN CYM_NOPTY=1 $CYM exec demo id -un" 2>&1; echo secret-token > /run/cymira-priv/tokens/demo)"
rm -f /run/cymira-token
check "identity: no token -> nobody" "nobody" "$($CYM exec demo id -un)"
echo 'deny anonymous *' > $CYM_POLICY
check "policy: unauthenticated caller denied" "denied" "$($CYM exec demo true 2>&1 | grep -o denied)"
rm -f $CYM_POLICY
check "direct to agent" "direct" "$(CYMIRA_DIRECT=tcp:127.0.0.1:15555 $CYM exec any echo direct)"
# Localhost (roadmap M2): a port another personality serves (registry
# ports/PORT -> owner) is reachable at 127.0.0.1:PORT; our own ports are not.
mkdir -p $CYMIRA_RUN/ports
socat TCP-LISTEN:15580,bind=127.0.0.2,reuseaddr,fork SYSTEM:'echo hi-from-other' & S=$!
echo other > $CYMIRA_RUN/ports/15580
echo demo > $CYMIRA_RUN/ports/15581
sleep 3
check "localhost: other personality's port" "hi-from-other" "$(socat -T 3 - TCP:127.0.0.1:15580 2>&1)"
check "localhost: own port not forwarded" "refused" "$(socat -T 3 - TCP:127.0.0.1:15581 2>&1 | grep -o -i refused | head -1 | tr A-Z a-z)"
rm $CYMIRA_RUN/ports/15580; sleep 3
check "localhost: forward removed with the route" "refused" "$(socat -T 3 - TCP:127.0.0.1:15580 2>&1 | grep -o -i refused | head -1 | tr A-Z a-z)"
kill $S
# On-demand: portd wakes the supervisor through the FIFO and holds the client
# until state is "up" (a stand-in for cymd does the boot here).
OD=$CYMIRA_RUN/personalities/od
mkdir -p $OD && echo tcp:127.0.0.1:15555 > $OD/addr && echo ondemand > $OD/state
: > $OD/ondemand && mkfifo $OD/wake
( read -r _ < $OD/wake; echo booting > $OD/state; sleep 2; echo up > $OD/state ) &
check "on-demand boot" "woke" "$($CYM exec od echo woke)"
# GUI routes: with a screen, a route listed in gui/ goes to the local GUI
# handler (Alpine's opens a RemoteApp window); otherwise it's a plain route.
mkdir -p $CYMIRA_RUN/gui /usr/libexec/cymira
echo demo > $CYMIRA_RUN/routes/guiprog && echo demo > $CYMIRA_RUN/gui/guiprog
ln -s "$CYM" "$T/guiprog"
H=/usr/libexec/cymira/guiapp
[ -e $H ] || { printf '#!/bin/sh\necho "handler $*"\n' > $H; chmod 755 $H; made_h=1; }
check "gui route: handler with a screen" "handler demo guiprog a b" "$(DISPLAY=:0 $T/guiprog a b 2>&1)"
check "gui route: plain route without one" "guiprog: No such file" "$(env -u DISPLAY -u WAYLAND_DISPLAY $T/guiprog 2>&1 | grep -o 'guiprog: No such file')"
check "gui route: CYM_NOGUI forces the route" "guiprog: No such file" "$(DISPLAY=:0 CYM_NOGUI=1 $T/guiprog 2>&1 | grep -o 'guiprog: No such file')"
check "gui route: only for its owner" "" "$(echo other > $CYMIRA_RUN/gui/guiprog; DISPLAY=:0 $T/guiprog 2>&1 | grep handler)"
[ -n "${made_h:-}" ] && rm -f $H
exit $fail
