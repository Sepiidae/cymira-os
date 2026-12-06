# Windows personality: design plan

Status (2026-12-06): steps 1 and 2 below are **implemented but not
boot-tested**. Nobody has run an install with a real Windows ISO yet, so
expect fixes in `autounattend.xml`/`setup.cmd`, the firmware/QEMU arguments
and the agent once someone does. What has been verified is listed under
[Verification](#verification). Read `AGENTS.md`, `README.md` and
`docs/ARCHITECTURE.md` first. The FreeBSD personality (`personalities/freebsd/`,
`TYPE=bsd-vm`, `AGENT=tcp`) is the closest existing model.

## Using it

```sh
# x86_64 only. Always runs an amd64 build container (mingw-w64 is x86_64-only
# in Alpine); passes /dev/kvm through when the host has it.
make docker-windows WINDOWS_ISO=~/Downloads/SERVER_2022_EVAL_x64FRE_en-us.iso
make run    # x86_64 nucleus; Windows boots the first time you run `cmd`, `pwsh`...
```

`personalities/windows/build.sh` documents its knobs: `WINDOWS_IMAGE_INDEX`
(edition inside `install.wim`, default 1 = Server Standard Core on Server
media), `WINDOWS_PRODUCT_KEY` (omit for evaluation media),
`WINDOWS_DRIVER_OS` (virtio-win folder, default `2k22`), `WINDOWS_PASSWORD`,
`WINDOWS_VNC=:1` (watch the install), `WINDOWS_DISK_SIZE`, `WINDOWS_REIMAGE=1`.
The build downloads virtio-win (~900 MB, pinned 0.1.302) and WinFsp (2.2) into
`out/cache` once. The store needs room: `docker-windows` defaults
`STORE_SIZE=64G`.

## As built

| Piece | Where | Notes |
|---|---|---|
| `TYPE=windows-vm` | `nucleus/rootfs/usr/libexec/cymira/cymd` | pflash `edk2-<arch>-code.fd` (kept in the nucleus by `build-nucleus.sh`) + the personality's own `efivars.fd` (made by the build from `edk2-i386-vars.fd`; without it cymd falls back to `-bios`). Hyper-V enlightenments under KVM on x86_64, `-rtc base=localtime`, a VGA (x86_64) / ramfb (aarch64) device. TCP agent through the existing hostfwd `127.0.0.1:(6000+CID)`. |
| `ROUTES=` | cymd `route_names` | Allowlist replaces the `ls $PATH` scan; lower-cased, `.exe` stripped. Works for any personality type. |
| `ONDEMAND=1` | cymd + portd (`ondemand_wait` in `cym.c`) | See below. |
| `PROBE=` | cymd | Readiness command; Windows uses `cmd /c exit 0` (no `true`). |
| Install | `personalities/windows/{build.sh,autounattend.xml,setup.cmd}` | See below. |
| Agent | `src/cym/cym_win.c`, `scripts/build-cym-win.sh` | `out/bin/cym-agent.exe`, statically linked (UCRT; Windows 10 / Server 2016+). |
| Tests | `tests/boot.py` | Windows checks run only if `out/store/personalities/windows/disk.qcow2` exists. |

### On-demand boot: design

Minimal and protocol-neutral; the client never knows:

1. `cymd` sees `ONDEMAND=1` (it requires `ROUTES`, since the guest can't be
   asked for its commands while it's off). It publishes the routes, writes
   state `ondemand`, creates the marker `personalities/NAME/ondemand` and the
   FIFO `personalities/NAME/wake`, and blocks in `read < wake`.
2. A user runs `cmd /c ver`. The trampoline asks portd for `windows`. portd
   sees the marker and a state other than `up`, so it writes a byte to the FIFO
   (non-blocking; `ENXIO` just means cymd is already booting it), then polls
   the state once a second **before** sending its status byte. The client
   simply waits. portd gives up after 900 s or as soon as the client hangs up.
3. `cymd` boots QEMU. Its readiness probe connects straight to the agent
   (`CYMIRA_DIRECT=tcp:127.0.0.1:6005`, a new client env var), so it doesn't
   queue behind portd. On success the state becomes `up` and portd relays the
   waiting session.
4. When Windows powers off, `cymd` returns to step 1 instead of restarting it.

Rejected: having the client trigger the boot (guests can't write the
read-only registry, and every client would need the logic); a separate wake
daemon (more moving parts than a FIFO). Not done yet: suspend when idle (open
question below), and telling the user "booting windows..." while they wait
(the protocol has no message for it; the status byte is a single byte).

### Install: design

`build.sh` makes a small `CYMIRA` ISO holding `autounattend.xml`,
`cymira\setup.cmd`, `cymira\cym-agent.exe`, `cymira\winfsp.msi` and only the
four needed driver folders, `cymira\drivers\{viostor,NetKVM,vioserial,viofs}`,
extracted from virtio-win with `xorriso`. QEMU boots the Windows ISO (OVMF,
pflash NVRAM, virtio-blk disk with `bootindex=0`; the monitor presses Enter
for a minute to get past "Press any key to boot from CD"). Setup finds
`autounattend.xml` on the second DVD; the drive letter isn't known, so
driver paths list `D:`-`G:` and the first-logon command searches `D:`-`I:`.
`setup.cmd` then runs once:

- `pnputil /add-driver ...\drivers\*.inf /subdirs /install`
- WinFsp MSI (for virtio-fs, step 3); creates `C:\home`
- UTF-8 system code pages (ACP/OEMCP/MACCP = 65001): needs the reboot that
  the shutdown provides, and makes both pipes and ConPTY UTF-8
- copies the agent to `C:\cymira`, `sc create cymagent ... start= auto` with
  restart-on-failure, firewall rule for TCP 5555
- `shutdown /s`; QEMU exiting is the build's "done" signal (timeout 4 h)

Then the disk is compressed (`qemu-img convert -c`) into the store.

**Service wrapper:** `cym-agent.exe --service` is itself an SCM service (no
srvany/nssm). It runs as **LocalSystem**, the Windows counterpart of the
`root` that the other personalities' agents run as. The auto-logon user
(`cymira`, an Administrator) exists for the future RemoteApp GUI, not for the
agent. Consequence: commands see `%USERPROFILE%` =
`C:\Windows\system32\config\systemprofile`, and per-user installs (e.g.
winget's per-user packages) land in that profile.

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

1. [x] `TYPE=windows-vm` in `nucleus/rootfs/usr/libexec/cymira/cymd`: UEFI firmware,
   TCP agent, on-demand start. x86_64 Server Core guest. Opt-in `Makefile` target.
   *(implemented, not boot-tested)*
2. [x] `src/cym/cym_win.c` agent (ConPTY, Job Objects, cwd translation, exit-code
   mapping) plus `ROUTES=` allowlist support in `cymd`. *(compiles cleanly with
   `-Wall -Wextra -Werror`; not run on real Windows)*
3. Move `/home` to virtio-fs; mount at `C:\home`. (WinFsp, the `viofs` driver
   and `C:\home` are already installed; `virtiofsd` in the nucleus and the
   `VirtIO-FS` service/mount point are not.) Until then `C:\home` is an empty
   local directory, so every cwd falls back to the profile dir with a warning.
4. Windows -> other-OS trampolines.
5. aarch64 Windows.
6. RemoteApp GUI windows, once a GUI personality exists.

Each step: extend `tests/boot.py` (skipping if Windows isn't built), update
`docs/ARCHITECTURE.md` for behaviour changes, and track it in a
`Sepiidae/cymira-os` issue.

## Verification

Done (2026-12-06, on an arm64 Mac, Docker):
- `scripts/build-cym-win.sh` in the amd64 build image (mingw-w64 GCC 15.2):
  compiles with `-Wall -Wextra -Werror`, no warnings; PE32+ console binary,
  imports only KERNEL32, ADVAPI32, WS2_32 and the UCRT. ConPTY is resolved at
  runtime, so the binary also loads on pre-1809 Windows.
- `tests/smoke-cym.sh` (cym.c): all checks pass, including the new
  direct-to-agent and on-demand-wake (FIFO + state polling) checks.
- `sh -n` / `busybox sh -n` on `cymd`; `route_names` normalisation
  (`PowerShell.EXE` -> `powershell`); `bash -n` on the build scripts;
  `xmllint` on `autounattend.xml`; `make -n docker-windows`.
- Protocol smoke test: `cym-agent.exe -t 15555` under **wine 10.19** (amd64
  container, emulated) driven by the Linux `cym` client with
  `CYMIRA_DIRECT=tcp:127.0.0.1:15555`. Passed: `cmd /c echo` (stdout),
  `cmd /c "exit 7"` -> 7, stderr redirect, unknown program -> 127 with
  "command not found", stdin piped into `findstr`, Linux `HOME` not forwarded,
  cwd fallback warning, argv quoting (`'a b' 'c"d' 'e\'` arrives as
  `"a b" "c\"d" e\`), and a pty session under `script(1)` (ConPTY path,
  wine reports ConPTY available). Not covered by wine: Ctrl-C delivery, Job
  Object kill on hang-up, the `--service` mode, NTSTATUS mapping. Wine isn't
  Windows, so treat this as a wire-protocol check only.

Not done: an actual Windows install or boot, `tests/boot.py` with Windows,
the arm64-nucleus default build end to end (the nucleus firmware filter
changed; `build-nucleus.sh` was not re-run), x86_64 nucleus boot.

## Open questions and known gaps

- Which Windows edition to standardise on (Server Core vs IoT LTSC vs 11 client)?
- Run sessions as the auto-logon user or as a per-request user once unified
  UIDs exist?
- Snapshot suspend: who triggers it (idle timer in `cymd`)?
- `cmd /c "..."` strings follow cmd.exe's own quoting rules, not
  `CommandLineToArgvW`; the agent quotes for the latter. `.bat`/`.cmd` files
  need `cmd /c` explicitly (CreateProcessW won't run them by name).
- The stderr warning about the cwd fallback appears on every command until
  `/home` is shared (step 3).
- In pipe mode, Ctrl-C delivery temporarily attaches the agent to the child's
  hidden console (serialised by a lock). When run in the foreground for
  debugging (not `--service`), the agent re-attaches to its parent's console
  afterwards but its own stderr may be lost.
- `pwsh` and `winget` are in the default `ROUTES` but aren't installed on
  Server Core; they return 127 until the user installs them.
- `mke2fs -d` had trouble with sparse files > 2 GiB (see the FreeBSD build);
  the compressed Windows qcow2 is several GB. If `make store` fails, that's
  the first suspect.
