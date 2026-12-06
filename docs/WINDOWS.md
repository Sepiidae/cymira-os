# Windows personality: design plan

Status: **proposed, not started** (2026-12-06). Read `AGENTS.md`, `README.md`
and `docs/ARCHITECTURE.md` first. The FreeBSD personality (`personalities/freebsd/`,
`TYPE=bsd-vm`, `AGENT=tcp`) is the closest existing model; copy its patterns.

## Summary

Windows becomes a third VM type, `TYPE=windows-vm`. The nucleus side is
mostly configuration. The hard parts are the guest agent (Windows isn't POSIX)
and keeping the illusion (paths, command names, exit codes).

## How it maps onto the project principles

| Principle | Impact |
|---|---|
| 1. Minimal nucleus | Needs `virtiofsd` (Windows has no 9p client). Possibly `swtpm` if Windows 11 client is used; avoid by using Server Core / IoT LTSC. FreeRDP for GUI lives in a Linux personality, never the nucleus. |
| 2. Stock kernel | Unaffected. |
| 3. Illusion | Hardest part: path translation, route allowlist, exit-code mapping, UTF-8. |
| 4. `cym.c` stays C99+POSIX | Don't port it. Write a separate `src/cym/cym_win.c` agent that speaks the same wire protocol. |
| 5. Both arches | x86_64 first; Windows 11 on ARM runs under QEMU/KVM on aarch64, validate second. |

## Design

### Personality descriptor

```sh
NAME=windows
TYPE=windows-vm        # UEFI guest (OVMF on x86_64, AAVMF on aarch64)
DISK=disk.qcow2
DISK_FORMAT=qcow2
MEM=4096
CPUS=2
CID=5
AGENT=tcp              # same hostfwd as FreeBSD: 127.0.0.1:(6000+CID)
PRIORITY=90            # loses every collision (sort, find, more, hostname...)
ROUTES="powershell pwsh cmd winget notepad"   # new: allowlist of published commands
ONDEMAND=1             # new: boot on first route use, suspend when idle
```

### Build (`personalities/windows/build.sh`)

- Windows can't be redistributed, so the build takes a **user-supplied ISO**
  (e.g. `WINDOWS_ISO=/path/to.iso`; Server evaluation ISOs work).
- Unattended install via `autounattend.xml`, which:
  - sets the computer name to `cymira`
  - injects `virtio-win` drivers: `viostor`, `netkvm`, `vioserial`, `viofs`
  - installs WinFsp and the `cym` agent as a Windows service
  - creates an auto-logon user
- Output: `$OUT/store/personalities/windows/{personality.conf,disk.qcow2}`.
- **Opt-in** in the `Makefile`; not part of the default `personalities`
  target. `tests/boot.py` must skip Windows checks when it isn't built.
- Prefer Windows Server Core or IoT Enterprise LTSC: smaller, no TPM
  requirement, and most routed use is CLI.

### Guest agent: `src/cym/cym_win.c`

Separate file, agent side only, cross-compiled with mingw-w64 in the Docker
build. Implements the existing protocol (see `docs/ARCHITECTURE.md`:
`CYM1` request, `I/W/S` and `O/E/X` frames).

| Agent job | POSIX (cym.c) | Windows (cym_win.c) |
|---|---|---|
| pty | `posix_openpt` | ConPTY (`CreatePseudoConsole`); `W` frames -> `ResizePseudoConsole` |
| spawn | `fork` + `exec` | `CreateProcessW`; re-quote argv per `CommandLineToArgvW` rules |
| process group / signals | `kill(-pgid)` | Job Object per session. SIGINT -> `GenerateConsoleCtrlEvent`; SIGTERM/SIGKILL -> `TerminateJobObject` |
| I/O multiplexing | `poll` | threads or IOCP |
| exit status | 0-255 | truncate to 0-255; map NTSTATUS crash codes (0xC0000000+) to 128+n |

Other rules:
- Force UTF-8 (`SetConsoleOutputCP(65001)`, `SetConsoleCP(65001)`).
- Pass ConPTY VT output through untouched. Don't rewrite line endings.
- Don't forward Linux `PATH`/`HOME` etc. from the client env; filter the
  environment to safe variables (`TERM`, `LANG`, user-set ones).

Rejected alternatives: `#ifdef _WIN32` throughout `cym.c` (violates principle 4
in spirit, unreadable); Cygwin build (large runtime, flaky native console apps
under Cygwin ptys).

### Shared `/home`

- Windows has no virtio-9p client. Use **virtio-fs**: `viofs` + WinFsp in the
  guest, `virtiofsd` in the nucleus (justify in the PR: Windows can't do 9p).
- Consider moving the Linux guests to virtio-fs too (faster), so there is one
  sharing mechanism.
- Mount the share at **`C:\home`** (WinFsp supports directory mount points).

### Path translation (illusion)

- Agent translates cwd: `/home/u/p` <-> `C:\home\u\p`.
- cwd outside `/home`: fall back to the user profile dir and warn on stderr.
- Argument translation **off by default** (maybe an opt-in flag later);
  guessing which args are paths causes subtle bugs.

### Command routes

- Never publish all of `System32`. Publish only the `ROUTES=` allowlist plus
  whatever the user installs via winget.
- Strip `.exe`, match case-insensitively.
- Result: `pwsh -c Get-Process` works from the Alpine shell.

### Reverse direction (Windows -> Linux/BSD commands), phase 2

- Needs a Windows `cym` client and shim `.exe` trampolines (one per routed
  name, scoop-shim style) in `C:\cymira\bin`, appended last on `PATH`.
- Registry access: read-only `cymrun` over virtio-fs, or ask portd directly.

### Resource cost

Windows wants ~4 GB RAM, 20+ GB disk, and boots in tens of seconds.
- `cymd` boots it **on demand** on the first route use.
- Suspend via QEMU snapshot save/restore instead of shutting down.

### GUI, later

- Wayland/waypipe (planned for Linux) doesn't apply: Windows has no Wayland.
- Use **RDP RemoteApp**: FreeRDP `/app` (RAIL) mode shows individual Windows
  app windows seamlessly (as WinApps does). FreeRDP runs in the Linux GUI
  personality and connects to Windows through portd.

### Cheaper tier: Wine container

Many "I need one `.exe`" cases could be served by a Wine container personality
(`TYPE=container`, already planned): no licence, about 1 s start. The real
Windows VM covers what Wine can't. Routes and priorities let both coexist.

## Implementation order

1. `TYPE=windows-vm` in `nucleus/rootfs/usr/libexec/cymira/cymd`: UEFI firmware,
   TCP agent, on-demand start. x86_64 Server Core guest. Opt-in `Makefile` target.
2. `src/cym/cym_win.c` agent (ConPTY, Job Objects, cwd translation, exit-code
   mapping) plus `ROUTES=` allowlist support in `cymd`.
3. Move `/home` to virtio-fs; mount at `C:\home`.
4. Windows -> other-OS trampolines.
5. aarch64 Windows.
6. RemoteApp GUI windows, once a GUI personality exists.

Each step: extend `tests/boot.py` (skipping if Windows isn't built), update
`docs/ARCHITECTURE.md` for behaviour changes, and track it in a
`Sepiidae/cymira-os` issue.

## Open questions

- Which Windows edition to standardise on (Server Core vs IoT LTSC vs 11 client)?
- Run sessions as the auto-logon user or as a per-request user once unified
  UIDs exist?
- Snapshot suspend: who triggers it (idle timer in `cymd`)?
