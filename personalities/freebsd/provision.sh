#!/bin/sh
# Cymira FreeBSD personality: first-boot provisioning (run by nuageinit).
# The build appends cym.c as a here-document at @CYM_SOURCE@.
exec > /var/log/cymira-provision.log 2>&1
set -x

# 1. Build the port agent natively with the base system's clang.
mkdir -p /usr/local/src/cym
cat > /usr/local/src/cym/cym.c <<'CYM_EOF'
@CYM_SOURCE@
CYM_EOF
cc -O2 -Wall -pthread -o /usr/bin/cym /usr/local/src/cym/cym.c || exit 1

# 2. One machine identity, and the same /home as every other personality.
sysrc hostname=cymira
hostname cymira
sysrc ifconfig_DEFAULT="SYNCDHCP"
sysrc kld_list+=virtio_p9fs
kldload -n virtio_p9fs
if [ -L /home ]; then rm /home; fi
mkdir -p /home /run/cymira
grep -q cymhome /etc/fstab || cat >> /etc/fstab <<'FSTAB'
cymhome	/home		p9fs	rw,late	0	0
cymrun	/run/cymira	p9fs	ro,late	0	0
FSTAB
mount /home; mount /run/cymira
mkdir -p /home/root

# 3. Make the shell feel like every other personality.
cat >> /etc/profile <<'PROFILE'
# --- cymira ---
PATH="$PATH:/run/cymira/bin"; export PATH
CYMIRA_PORTD=tcp:10.0.2.2:5554; export CYMIRA_PORTD
HOME=/home/root; export HOME
[ -d "$HOME" ] && cd "$HOME"
PS1='\u@\h:\w\$ '
PROFILE

# 4. The agent, supervised by daemon(8).
cat > /usr/local/etc/rc.d/cymira <<'RC'
#!/bin/sh
# PROVIDE: cymira
# REQUIRE: NETWORKING mountlate
# KEYWORD: shutdown
. /etc/rc.subr
name=cymira
rcvar=cymira_enable
pidfile=/var/run/${name}.pid
command=/usr/sbin/daemon
start_precmd=cymira_update
# Rebuild the agent natively when the nucleus distributes a newer source.
cymira_update() {
  src=/run/cymira/lib/cym.c
  [ -f $src ] || return 0
  cmp -s $src /usr/local/src/cym/cym.c && return 0
  cp $src /usr/local/src/cym/cym-new.c &&
    cc -O2 -Wall -pthread -o /usr/bin/cym.new /usr/local/src/cym/cym-new.c &&
    mv /usr/bin/cym.new /usr/bin/cym && mv /usr/local/src/cym/cym-new.c /usr/local/src/cym/cym.c
  return 0
}
command_args="-r -P ${pidfile} -o /var/log/cymira.log /usr/bin/env \
  PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin:/run/cymira/bin \
  CYMIRA_PORTD=tcp:10.0.2.2:5554 HOME=/home/root /usr/bin/cym agent -v 0 -t 5555"
load_rc_config $name
run_rc_command "$1"
RC
chmod +x /usr/local/etc/rc.d/cymira
sysrc cymira_enable=YES
service cymira start
echo "cymira: provisioning complete"
