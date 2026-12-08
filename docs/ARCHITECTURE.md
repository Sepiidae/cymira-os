# Cymira architecture

## Goal

Several operating systems run on one installation, merged so seamlessly that
the user can't tell there is more than one. The nucleus provides as little as
possible and relies on guest OSes and containers for every real function.

## Mach mapping

| Mach concept | Cymira equivalent |
|---|---|
| microkernel | **nucleus**: stock Linux used only as a hypervisor + IPC fabric |
| OS server (e.g. the BSD server on Mach) | **personality**: a full guest OS (QEMU/KVM VM; containers planned) |
| ports / messages | `cym` wire protocol over virtio-vsock (TCP for guests without vsock) |
| name server / port rights | `cym portd`: brokers every session and is the single place for policy |
| bootstrap server | `cymd`: boots personalities, health-checks them, publishes routes |

### Why Linux and not a real microkernel?

Linux already gives us KVM, virtio, vhost-vsock and 9p. Writing our own
microkernel would mean writing drivers, and drivers are exactly what we're
trying to delegate. So the nucleus is a stock Alpine `linux-lts` kernel
(unpatched) with a userland reduced to busybox init, QEMU and `cym`.
Personalities boot the smaller `linux-virt`. The nucleus needs `linux-lts`
because `linux-virt` lacks drivers that real hardware and some guests need:
without the Arm PMU driver (`CONFIG_ARM_PMUV3`) KVM can't give guests a PMU,
and Windows on Arm crashes at boot without one. Its initramfs keeps only the
modules that `linux-virt` also ships, plus their dependencies; `rc.nucleus`
loads drivers for the devices it finds (modalias coldplug). It has
no package manager, no login and no services. It's "minimal" by what it does,
not by kernel size.

## Boot sequence

1. QEMU (`-kernel`), or UEFI firmware booting `cymira-disk.img`, loads
   `vmlinuz` and `nucleus.cpio.gz`. The entire nucleus lives in the
   initramfs, so it's immutable. On the disk image both sit in one unified
   kernel image (systemd-stub + kernel + initramfs + command line) at
   `\EFI\BOOT\BOOT{AA64,X64}.EFI`, the firmware's removable-media default,
   so no boot manager is needed. The store is GPT partition 2 and is found by
   its label as usual (`scripts/build-disk.sh`).
2. busybox init runs `rc.nucleus`. That script mounts pseudo-filesystems,
   loads virtio/vsock/9p/ext4 modules and mounts the store
   (`LABEL=cymira-store`) at `/cymira`. It also bind-mounts `/cymira/home` at
   `/home`.
3. init starts `cym portd` (unix socket `/run/cymira/portd.sock` plus vsock port 5554).
4. init starts `cymd`. For each `/cymira/personalities/*/personality.conf`,
   it supervises a QEMU process (KVM if `/dev/kvm` exists, TCG otherwise).
   It probes the guest agent until it answers (directly, `CYMIRA_DIRECT`,
   running the personality's `PROBE` command, default `true`), then marks the
   personality `up` and publishes its commands as routes. On-demand
   personalities (`ONDEMAND=1`, e.g. Windows) are not booted here; see below.
5. init starts `session` on the console. It waits for the `PRIMARY`
   personality and runs `cym exec $PRIMARY /bin/sh -l`, so the user lands
   directly in that OS.

## Personality types

| `TYPE` | Boot | Agent |
|---|---|---|
| `linux-vm` | nucleus kernel + `guest-boot` initramfs, rootfs on virtio-blk | `cym agent`, vsock |
| `bsd-vm` | the guest's own loader (UEFI on aarch64) | `cym agent -t`, TCP via hostfwd |
| `windows-vm` | UEFI (`edk2-<arch>-code.fd` + the personality's `efivars.fd` NVRAM), Hyper-V enlightenments under KVM | `cym-agent.exe` (`src/cym/cym_win.c`) service, TCP via hostfwd |

A TCP agent is reached at `127.0.0.1:(6000+CID)` in the nucleus, forwarded
by QEMU slirp to guest port 5555.

### Routes allowlist and on-demand boot

- `ROUTES="a b.exe"` in `personality.conf` publishes exactly these commands
  (lower-cased, `.exe` stripped) instead of listing the guest's `PATH`.
- `ONDEMAND=1` (requires `ROUTES`): `cymd` publishes the routes at startup,
  sets the state to `ondemand`, creates `personalities/NAME/ondemand` and the
  FIFO `personalities/NAME/wake`, and blocks reading the FIFO. When a client
  asks portd for that personality and it isn't `up`, portd writes to the FIFO
  and holds the client (before sending the status byte, up to 900 s) until the
  state reads `up`. The first command therefore just takes as long as the
  boot. When the VM powers off, `cymd` goes back to `ondemand`. The wire
  protocol is unchanged. (Suspend-when-idle is not implemented yet.)
- `GUI_ROUTES="notepad mspaint"`: windowed programs. They are routes too,
  and `cymd` also writes `gui/<cmd>` (the owner). The trampoline in `cym.c`
  hands a GUI route to the caller's local handler,
  `/usr/libexec/cymira/guiapp OWNER CMD ARGS...`, when the caller has a
  screen (`DISPLAY` or `WAYLAND_DISPLAY` set), the handler exists, and
  `CYM_NOGUI` is unset. Otherwise it's an ordinary route. Alpine's handler
  opens a Windows program as a RemoteApp window (docs/WINDOWS.md).
- `PORTS="3389"`: TCP ports a guest serves that can't be asked for them
  (Windows has no `ports.sh`). `portroute` routes them while it is `up`,
  bound to the nucleus's loopback only (see Port routes).

### Nucleus kernel command-line options

| Option | Effect |
|---|---|
| `cymira.accel=tcg\|kvm` | Force the personalities' accelerator. `run.sh` passes `tcg` when the nucleus itself is emulated, because x86 TCG emulates SVM, so `/dev/kvm` appears but nested KVM crashes. |
| `cymira.hostvm=NAME[,NAME]` | The host runs these personalities beside the nucleus (macOS only, set by `run.sh`: see [WINDOWS.md](WINDOWS.md#on-macos-windows-runs-beside-the-nucleus)). `cymd` still supervises them over two QEMU guestfwds. |
| `cymira.wait=N` | Seconds the console waits for the primary personality before it falls back to a nucleus shell (default 900). The fallback prints the tails of `cymd.log`, `qemu.log` and `console.log`. |

### Agent authentication

Agents execute requests as root, so they serve **only the nucleus**, checked
on every accepted connection with no shared secrets:

| Transport | Accepted peer | Why it can't be forged from inside the guest |
|---|---|---|
| vsock | CID 2 (the host) | the guest kernel sets the source CID |
| TCP | `10.0.2.2` (allow-list via `-a`) | QEMU's slirp host alias; hostforwarded connections arrive from it, and guest users can't originate from it |
| unix (nucleus agent) | uid 0 (`SO_PEERCRED` / `getpeereid`) | kernel-verified credentials |

### Users and identity

Users are machine-wide. `cym useradd NAME` (root only) appends to
`/cymira/users.db` in the store and creates `/home/NAME`. The distributed
`users-sync.sh` then creates the user with the **same UID/GID** in every
personality, using the native tool (busybox `adduser`, FreeBSD `pw`, shadow
`useradd`). `cymd` re-syncs whenever a personality comes up.

Identity is stamped by trusted parties, never asserted by clients, like a
Mach kernel stamping the sender's credentials on a message:

1. A client inside a personality connects to its **local relay**
   (`/run/cymira-relay.sock`, served by that personality's agent). The relay
   learns the caller's uid from the kernel (`SO_PEERCRED` / `getpeereid`).
2. The relay authenticates to portd with the personality's **token**
   (`CYMA` name, token, user). `cymd` creates a fresh token each time the
   personality comes up and delivers it over the root-only nucleus→agent
   channel to `/run/cymira-token` (mode 600). The nucleus keeps its copy in
   `/run/cymira-priv`, which is not shared with guests.
3. portd accepts the user only with a valid token. A nucleus-local unix
   client is known by its kernel uid. **Anyone else is `nobody`.**
4. portd prefixes the request with `CYMU user`, and the target agent runs the
   command as that user (`initgroups`/`setgid`/`setuid`). Root in any
   personality is root of the machine, so `cym exec nucleus ...` works for
   root only.

The nucleus also keeps agents current. It distributes `cym` and its source
in `/run/cymira/lib`. Alpine copies the binary at boot, containers
bind-mount it, and natively built agents (FreeBSD) are recompiled and
restarted by `cymd` over the root channel when the source changed.

### Policy (which personality may call which)

portd checks every session against `/cymira/policy` in the store (linked as
`/run/cymira-priv/policy`, never shared with guests; re-read on each session,
so edits apply at once). Like Mach port rights, a personality reaches another
only if the policy grants it:

```
# allow|deny FROM TO [USER]      fnmatch patterns, first match wins,
deny  windows  nucleus           # no match: allowed
allow *        freebsd  root
deny  *        freebsd
```

`FROM` is the personality whose relay authenticated with its token,
`nucleus` for nucleus-local clients, or `anonymous` for anyone else. Container
personalities share their host's relay, so they call as the host (e.g.
`alpine`). `USER` is the identity portd will stamp. A denied client gets
status 2 and `access to personality 'X' denied by policy`.

### Snapshots

`cym snapshot list|create|rollback|delete NAME [TAG]` (root only, runs in the
nucleus) keeps internal snapshots inside a personality's qcow2 disk in the
store. `create` is live: the guest is asked to `sync`, then QEMU's monitor
takes a disk-only snapshot (`snapshot_blkdev_internal disk0 TAG`); the VM
keeps running. A full VM-state `savevm` is impossible while 9p shares are
mounted (they block migration), so a rollback reboots. `rollback` creates
`$RUN/personalities/NAME/hold` (cymd then keeps the personality down after
QEMU exits), shuts the guest down cleanly, reverts the disk with
`qemu-img snapshot -a` and removes the hold, and cymd boots it again.
Rolling back the primary personality ends the console session, so it needs
`CYMIRA_FORCE=1`. `/home` is shared and is not part of any snapshot.
Containers live on their host's disk: snapshot the host.

### Port routes (one network identity)

Outbound, every personality is already NATed through the nucleus, so it
shares the machine's address. Inbound, `portroute` (a nucleus service) does
for ports what `cymd` does for commands. Every 5 s it asks each VM
personality which TCP ports it serves on the wildcard address (via the
distributed `ports.sh`: `/proc/net/tcp` on Linux, `sockstat` on FreeBSD).
It then adds or removes a QEMU `hostfwd` through that VM's monitor, so
`machine:PORT` reaches whichever OS is listening. The first claimant keeps
a port, and nucleus/agent ports are reserved. Routes are listed in
`/run/cymira/ports/PORT`. Containers share their host's network namespace,
so their servers route through the host VM. Loopback-only listeners stay
private.

Windows can't run `ports.sh`, so it declares its ports (`PORTS=3389`, RDP,
for RemoteApp windows; `cymd` writes `personalities/NAME/ports`). Declared
routes are private to the machine. They are bound to the nucleus's
`127.0.0.1` (`hostfwd_add n0 tcp:127.0.0.1:PORT-:PORT`), never its outside
interface. Guests reach them at `10.0.2.2:PORT` (slirp maps the gateway to
the nucleus's loopback) and at `127.0.0.1:PORT` through their forwarder. When
the macOS host runs the VM (`personalities/NAME/hostvm`), there is no monitor
in the nucleus. Instead `portroute` runs
`socat TCP-LISTEN:PORT,bind=127.0.0.1 TCP:10.0.2.100:PORT`, and `run.sh`
connects that guestfwd to the VM's unix socket `out/hostvm/NAME/port-PORT.sock`
(mode 0700 directory, as for the agent). How to undo each route is kept in
`/run/cymira-priv/portroute/PORT`.

One loopback, too: each guest agent forks a small forwarder that watches
`/run/cymira/ports` and listens on `127.0.0.1:PORT` for every port **another**
personality serves, relaying to the machine address (`10.0.2.2:PORT`). So
`curl localhost:8080` in Alpine reaches a server running in FreeBSD. The
forwarder never takes a port that is already bound locally (no
`SO_REUSEADDR`), skips the personality's own ports (it knows its name from
`/run/cymira-token`), and drops a forward when the route goes away. Container
agents and the nucleus agent run with `-l none`: containers share their
host's loopback, and the nucleus has the routes themselves.

From inside a personality the machine is `10.0.2.2`. In development,
`CYMIRA_FWD="8080 2222" make run` forwards those ports from the
workstation to the machine.

### The desktop (GUI)

One personality owns the machine's screen: the one whose `personality.conf`
says `GUI=1` (Alpine, the primary). `cymd` gives it a 2D `virtio-gpu-pci`,
`virtio-keyboard-pci` and `virtio-tablet-pci`, and QEMU serves that screen
over its built-in VNC on the nucleus's `:0` (port 5900, reserved in
`portroute`). The nucleus gains only QEMU's virtio-gpu module (156 KB); it
never runs a graphics stack. Real hardware will instead hand the GPU to the
GUI personality over VFIO (needs the `linux-lts` nucleus kernel, #12).

Inside Alpine, init runs `/etc/cymira/desktop`: `udevd` (libinput ignores
input devices udev hasn't classified, such as QEMU's tablet), `seatd`, and the labwc
compositor (wlroots, CPU rendering via pixman because the virtio-gpu is
2D-only). On top of labwc runs an Xfce desktop without xfce4-session: the
panel (menu, launchers, window list via libxfce4windowing, clock; its layout
is the system xfconf channel in `/etc/xdg/xfce4/xfconf`), Thunar,
xfce4-terminal and the Xfce settings tools, with `swaybg` painting the
background. A D-Bus session bus (xfconf needs it) listens at
`/run/user/0/bus`. Xwayland (started on demand by labwc) runs X11 apps. The Wayland socket is
`/run/user/0/wayland-0` and the X11 one `/tmp/.X11-unix/X0`; root's shells get
`WAYLAND_DISPLAY`, `DISPLAY` and `DBUS_SESSION_BUS_ADDRESS` from
`/etc/profile.d/cymira.sh`, so GUI programs started from the console open on
the desktop. `cym exec` forwards `DISPLAY`, `WAYLAND_DISPLAY` and
`XDG_RUNTIME_DIR`, and the Ubuntu container bind-mounts both socket
directories, so its GUI apps (Wayland or X11) open there too. Without a screen (`GUI=0`), the launcher just idles.
Log: `/var/log/desktop.log` in Alpine.

In development `run.sh` forwards the VNC port to the host's localhost only
(it has no password), on 5910 (`CYMIRA_VNC_PORT`; `0` turns it off).
`tests/vnc.py` is a small client the acceptance test uses to capture the
screen (`out/desktop.png`).

Windows programs appear as their own windows through RDP RemoteApp. Alpine
ships FreeRDP's `xfreerdp3`, which runs under Xwayland. A GUI route
(`notepad`) run from a shell with a screen, or from its menu entry, goes to
`/usr/libexec/cymira/guiapp`; `gui-menu` keeps the menu entries in
`$XDG_RUNTIME_DIR/cymira-apps/applications`. See docs/WINDOWS.md, "RemoteApp
windows". Nothing RDP-related runs in the nucleus: it only routes port 3389.

Next (#8): FreeBSD apps over waypipe carried by `cym` (a separate VM can't
share the sockets).

### Transport fallback

Linux agents listen on vsock 5555 **and** TCP 5555. If the nucleus kernel has
no `vhost_vsock` (Alpine's x86_64 `linux-virt` doesn't ship it), `cymd`
switches that personality to the TCP transport through a hostfwd, as it does
for FreeBSD.

## The store (`store.img`, ext4)

```
/cymira/kernel/{vmlinuz,guest-boot.cpio.gz}
/cymira/personalities/<name>/{personality.conf,rootfs.qcow2|disk.qcow2,...}
/cymira/home/            -> shared by every personality as /home (virtio-9p)
/cymira/users.db         machine-wide users (cym useradd)
/cymira/policy           portd session policy (nucleus-only)
```

## Registry (`/run/cymira`, shared read-only with every personality)

```
portd.sock                         nucleus-local broker socket
personalities/<name>/addr          vsock:CID:5555 | tcp:HOST:PORT
personalities/<name>/{state,priority,type,console.log,qemu.log,monitor.sock}
                                   state: booting|provisioning|up|stopped|ondemand|unsupported
personalities/<name>/{ondemand,wake}  on-demand marker + wake-up FIFO (ONDEMAND=1)
personalities/<name>/ports         declared ports (PORTS=), routed by portroute
personalities/<name>/hostvm        marker: the macOS host runs this VM (cymira.hostvm)
routes/<cmd>                       name of the personality that provides <cmd>
gui/<cmd>                          owner of a GUI route (GUI_ROUTES=; see guiapp)
bin/<cmd> -> /usr/bin/cym          trampolines (last on every personality's PATH)
cymd.log
```

When two personalities provide the same command, the lower `PRIORITY` wins
the route. A personality's own commands always win inside that personality,
because `/run/cymira/bin` is last on its `PATH`.

## `cym` protocol

Every client connects to portd and sends `"CYMR" str(personality)`. portd
replies with one status byte (0 ok, 1 unknown/unreachable, 2 denied by
policy), connects to the target agent and then just
splices bytes. The session protocol runs end to end between client and agent:

```
request := "CYM1" u32 flags u16 rows u16 cols u32 nargs u32 nenv str cwd str args.. str env..
frame   := u8 type u32 len payload
  I stdin (len 0 = EOF)  W winsize  S signal        client -> agent
  O stdout  E stderr  X exit-status (final)         agent  -> client
```

Each end runs the two directions independently. The client has a thread
pumping stdin into `I` frames while the main thread reads output, and frame
writes share a lock. The agent has a thread feeding the child's stdin while
the main thread, the only writer to the connection, drains its output. A
child that doesn't read its input therefore can't stall its output, and a
slow consumer can't deadlock the session.

If both ends of the client are a TTY, the agent allocates a pty and forwards
window-size changes. Otherwise it uses pipes and forwards signals to the
remote process group.

The Windows agent (`src/cym/cym_win.c`) implements the same protocol with
ConPTY, `CreateProcessW` (argv re-quoted per `CommandLineToArgvW` rules) and a
Job Object per session. SIGINT becomes Ctrl-C, other signals terminate the
job with exit status 128+n. `/home/...` cwds map to `C:\home\...`, anything
else to the profile directory (with a warning on stderr). Only `TERM`, `LANG`,
`LC_ALL`, `COLORTERM` and `CYMIRA_SESSION` cross over from the client env.
Exit codes above 255 are truncated to the low byte (non-zero never becomes 0),
and NTSTATUS crash codes map to 128 + the matching POSIX signal. Details are in
the file's header comment and `docs/WINDOWS.md`.

The client tries portd at `$CYMIRA_PORTD`, then the unix socket, then
`vsock:2:5554` (the nucleus as seen from a guest), then `tcp:10.0.2.2:5554`.
The unix socket is visible inside guests over 9p but can't be connected to.
`tcp:10.0.2.2:5554` is the QEMU slirp gateway, forwarded to portd's
loopback-only TCP listener. Guests without vsock (FreeBSD) run their agent
on TCP 5555, which the nucleus reaches through a hostfwd at
`127.0.0.1:(6000+CID)`. Guests can only reach each other through portd. That's
intentional: it's where per-personality policy will live.

## Personality types

| TYPE | Boot | Agent | Shared FS | Example |
|---|---|---|---|---|
| `linux-vm` | direct kernel + `guest-boot` initramfs | vsock | virtio-9p | Alpine |
| `bsd-vm` | UEFI (aarch64) / BIOS (x86_64) from its own disk; `cidata` seed ISO | TCP | p9fs (FreeBSD 15+) | FreeBSD 15.1 |
| `container` | bubblewrap inside a host Linux personality (`HOST=`) | vsock port 5600+CID in the host, or hostfwd | bind mounts of the host's `/home`, `/run/cymira` | Ubuntu 26.04 (ubuntu-base) |
| `windows-vm` | UEFI, on demand | TCP | (virtio-fs, planned) | see docs/WINDOWS.md |

### Container personalities

The nucleus runs no container runtime. `cymd` asks the host personality to
run `/run/cymira/lib/container-host.sh`, which the nucleus distributes:
- `create` streams the rootfs tarball over `cym exec` stdin, then syncs and
  writes a `.complete` marker.
- `run` executes `bwrap` with the shared `/home` and registry, the
  distributed `cym` bound at `/usr/bin/cym`, hostname `cymira`, and private
  PID/IPC/UTS namespaces. It shares the host's network.

That `cym exec` session *is* the container's lifetime. vsock isn't
network-namespaced, so the container's agent binds a vsock port inside the
host guest, and the nucleus connects to it directly.

### The nucleus personality and machine shutdown

The nucleus runs its own agent on `unix:/run/cymira/nucleus.sock`, registered
as personality `nucleus` (no routes). Personalities ship `poweroff`, `reboot`
and `halt` wrappers in `/usr/local/sbin` that run `cym exec nucleus <cmd>`, so
those commands act on the whole machine, as they would on one OS. The
nucleus's `shutdown` then:
1. marks `/run/cymira/shutting-down`, so `cymd` stops restarting personalities
2. runs each personality's `SHUTDOWN` command through its agent
3. waits for the VMs to exit, falls back to ACPI and then kill
4. syncs and unmounts the store

### Command collisions

When two personalities ship the same command name (`sysctl`, `ls`, `sh`,
...), the lower `PRIORITY` owns the route. Within a personality, its own
binary always wins. To reach a specific one, use `cym exec <name> <cmd>`.

## Illusion techniques (current and planned)

- **Done:** unified hostname, identical `/home` paths, cross-personality
  commands on `PATH`, cwd/TTY/exit-status propagation.
- **Planned:** shared network identity (one IP via a nucleus bridge and NAT),
  unified users/UIDs, a merged process view (`ps` across personalities),
  seamless GUI windows (a Wayland desktop in the primary personality, now
  running; waypipe from the others), and containers as lightweight
  personalities.
