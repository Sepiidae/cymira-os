# Cymira OS

Cymira is a Mach-style operating system that merges several operating systems
into one installation. You sit at one shell on one machine (`root@cymira`),
and commands, files and services from **every** installed OS are available
there. You don't need to know which OS a program belongs to.

It works the way Mach ran Unix as a *server* on a microkernel. Cymira's
**nucleus** is deliberately tiny and does almost nothing itself. Each real
OS runs as a **personality** (a QEMU/KVM guest, with containers planned), and
a small message layer stitches them together.

```
            ┌──────────── what the user sees: one machine, "cymira" ──────────────┐
            │  $ apk add htop      # Alpine tool                                  │
            │  $ pkg install tmux  # FreeBSD tool, same shell, same $HOME         │
            └────────────────────────────────────────────────────────────────────┘
   ┌─────────────────────┐ ┌─────────────────────┐ ┌─────────────────────┐
   │ personality: alpine │ │ personality: freebsd│ │ personality: ...    │
   │  cym agent (vsock)  │ │  cym agent (tcp)    │ │  (containers, ...)  │
   └─────────▲───────────┘ └─────────▲───────────┘ └─────────▲───────────┘
             │ virtio-vsock / virtio-net / virtio-9p (/home, /run/cymira)
   ┌─────────┴───────────────────────┴───────────────────────┴───────────┐
   │ nucleus: Linux (Alpine linux-lts) + busybox init + QEMU + `cym`       │
   │   cym portd  - port broker (Mach name server / port rights)           │
   │   cymd       - personality supervisor, publishes command routes       │
   └───────────────────────────────────────────────────────────────────────┘
                     hardware (or QEMU/HVF/KVM during development)
```

## Status

Early, but two real operating systems already run as one machine on arm64.
`make docker-build && make run` boots the nucleus. It starts **Alpine Linux**,
**FreeBSD 15.1** and an **Ubuntu 26.04** container under nested KVM and drops you into a shell (in Alpine,
the primary personality) within seconds. From that shell, `freebsd-version`,
`pkg` and the other 780 or so FreeBSD commands just work, in pipelines with
Linux commands and in the same `/home`. Inside FreeBSD, Alpine's commands
work too. See [docs/ROADMAP.md](docs/ROADMAP.md) and the GitHub issues for
what's next.

```
root@cymira:~# uname -sr; freebsd-version | tr a-z A-Z
Linux 6.18.66-0-virt
15.1-RELEASE-P8
```

The first boot after a build provisions FreeBSD (about 4 min: it compiles
the agent natively, then reboots). Later boots take about 30 s.

## Quick start

Requirements: Docker (or Rancher Desktop / Podman) for building. QEMU on the
host gives fast boots; otherwise QEMU inside the container (TCG) also works.

```sh
make docker-build          # builds out/{kernel/vmlinuz,nucleus.cpio.gz,store.img}
make run                   # boots Cymira on the host QEMU (HVF on macOS, KVM on Linux)
# or, with no host QEMU:
make docker-run            # boots inside the container (TCG; slow but portable)

tests/boot.py              # automated boot + acceptance checks

make docker-disk DISK_CONSOLE=serial   # out/cymira-disk.img: GPT, ESP + store
CYMIRA_DISK=1 make run     # boot it through UEFI firmware, like real hardware
```

`cymira-disk.img` boots on any UEFI machine of the same architecture (write it
to a disk with `dd`). It holds one unified kernel image (kernel + nucleus +
command line) at `\EFI\BOOT\BOOT{AA64,X64}.EFI` and the store partition. The
default console is the screen (`DISK_CONSOLE=tty0`). On real hardware the
stock `linux-lts` kernel loads drivers for whatever devices it finds.

`store.img` holds the machine's state (personality disks, `/home`), and
rebuilds update it in place. `make docker-build REIMAGE=alpine` rebuilds one
personality's disk. `STORE_RESET=1` starts over. `PERSONALITIES="alpine"`
limits which personalities are built.

A Windows personality is opt-in, because you supply the install ISO:
`make docker-windows WINDOWS_ISO=/path/to/windows.iso` (x86_64 Server/11, or Windows 11 on Arm; see
[docs/WINDOWS.md](docs/WINDOWS.md); implemented but not yet boot-tested). It
boots on demand, the first time you run one of its commands (`cmd`, `pwsh`...).

The desktop (Xfce on labwc, running in Alpine) is served over VNC: while Cymira runs,
open `vnc://localhost:5910` (on macOS, Finder > Go > Connect to Server, or
any VNC viewer). GUI programs (Wayland or X11) started from Alpine's shells or the Ubuntu
container open there. `shutdown -h now`, like `poweroff`, stops the whole
machine.

To exit QEMU, press `Ctrl-a x`. To build the other architecture, use
`make docker-build PLATFORM=linux/amd64` (or `linux/arm64`). The nucleus
always matches the container's architecture.

## Inside Cymira

```sh
cym ls                     # personalities and their state
cym exec alpine uname -a   # run something in a specific personality
cym which apk              # which personality provides a command
cym ps                     # every process on the machine, machine-global PIDs
cym kill 4000123           # signal a process wherever it runs
cym useradd alice          # one user, same UID in every OS (root only)
cym snapshot create freebsd clean    # live disk snapshot (root only)
cym snapshot rollback freebsd clean  # revert it; the OS reboots into it
ls /run/cymira/bin         # commands reachable from other personalities
```

`/home` is the same directory in every personality. Commands that the current
personality doesn't have resolve through `/run/cymira/bin` (last on `PATH`) to
whichever personality provides them. stdio, the TTY, window size, signals,
the working directory and the exit status all carry across.

## Layout

| Path | What it is |
|------|------------|
| `src/cym/cym.c` | `cym`: guest agent, port broker, client, trampoline (one static binary) |
| `src/cym/cym_win.c` | `cym-agent.exe`: the guest agent for Windows personalities (same protocol) |
| `nucleus/rootfs/` | nucleus overlay: inittab, `rc.nucleus`, `cymd` supervisor, console session |
| `guest-boot/init` | tiny early-boot initramfs shared by Linux guest personalities |
| `personalities/<name>/` | personality descriptor + build script + rootfs overlay |
| `scripts/` | build scripts (run inside the container) and `run.sh` |
| `tests/` | `boot.py` boot/acceptance harness |
| `docs/` | architecture and roadmap |
| `Dockerfile` | multi-arch (arm64/x86_64) build + run environment |

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the design, and
[AGENTS.md](AGENTS.md) if you are an AI agent or contributor working here.
