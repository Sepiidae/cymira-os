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
trying to delegate. So the nucleus is a stock Alpine `linux-virt` kernel
(unpatched) with a userland reduced to busybox init, QEMU and `cym`. It has
no package manager, no login and no services. It's "minimal" by what it does,
not by kernel size.

## Boot sequence

1. Firmware or QEMU loads `vmlinuz` and `nucleus.cpio.gz` (the entire nucleus
   lives in the initramfs, so it's immutable).
2. busybox init runs `rc.nucleus`. That script mounts pseudo-filesystems,
   loads virtio/vsock/9p/ext4 modules and mounts the store
   (`LABEL=cymira-store`) at `/cymira`. It also bind-mounts `/cymira/home` at
   `/home`.
3. init starts `cym portd` (unix socket `/run/cymira/portd.sock` plus vsock port 5554).
4. init starts `cymd`. For each `/cymira/personalities/*/personality.conf`,
   it supervises a QEMU process (KVM if `/dev/kvm` exists, TCG otherwise).
   It probes the guest agent until it answers, then marks the personality
   `up` and publishes its commands as routes.
5. init starts `session` on the console. It waits for the `PRIMARY`
   personality and runs `cym exec $PRIMARY /bin/sh -l`, so the user lands
   directly in that OS.

## The store (`store.img`, ext4)

```
/cymira/kernel/{vmlinuz,guest-boot.cpio.gz}
/cymira/personalities/<name>/{personality.conf,rootfs.img}
/cymira/home/            -> shared by every personality as /home (virtio-9p)
```

## Registry (`/run/cymira`, shared read-only with every personality)

```
portd.sock                         nucleus-local broker socket
personalities/<name>/addr          vsock:CID:5555 | tcp:HOST:PORT
personalities/<name>/{state,priority,type,console.log,qemu.log,monitor.sock}
routes/<cmd>                       name of the personality that provides <cmd>
bin/<cmd> -> /usr/bin/cym          trampolines (last on every personality's PATH)
cymd.log
```

When two personalities provide the same command, the lower `PRIORITY` wins
the route. A personality's own commands always win inside that personality,
because `/run/cymira/bin` is last on its `PATH`.

## `cym` protocol

Every client connects to portd and sends `"CYMR" str(personality)`. portd
replies with one status byte, connects to the target agent and then just
splices bytes. The session protocol runs end to end between client and agent:

```
request := "CYM1" u32 flags u16 rows u16 cols u32 nargs u32 nenv str cwd str args.. str env..
frame   := u8 type u32 len payload
  I stdin (len 0 = EOF)  W winsize  S signal        client -> agent
  O stdout  E stderr  X exit-status (final)         agent  -> client
```

If both ends of the client are a TTY, the agent allocates a pty and forwards
window-size changes. Otherwise it uses pipes and forwards signals to the
remote process group.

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

### Command collisions

When two personalities ship the same command name (`sysctl`, `ls`, `sh`,
...), the lower `PRIORITY` owns the route. Within a personality, its own
binary always wins. To reach a specific one, use `cym exec <name> <cmd>`.

## Illusion techniques (current and planned)

- **Done:** unified hostname, identical `/home` paths, cross-personality
  commands on `PATH`, cwd/TTY/exit-status propagation.
- **Planned:** shared network identity (one IP via a nucleus bridge and NAT),
  unified users/UIDs, a merged process view (`ps` across personalities),
  seamless GUI windows (Wayland + waypipe / SPICE), and containers as
  lightweight personalities.
