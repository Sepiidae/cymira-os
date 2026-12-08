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
# x86_64: an amd64 build container; passes /dev/kvm through when the host has it.
make docker-windows WINDOWS_ISO=~/Downloads/SERVER_2022_EVAL_x64FRE_en-us.iso
make run    # x86_64 nucleus; Windows boots the first time you run `cmd`, `pwsh`...

# aarch64 (Windows 11 on Arm, e.g. on an Apple Silicon Mac). The arch is
# guessed from "arm64" in the ISO name (or set WINDOWS_ARCH=aarch64). Index 3 =
# Pro on consumer media; the key is Microsoft's generic (non-activating) Pro
# install key, which you can replace with your own.
make docker-windows WINDOWS_ISO=~/Desktop/Windows11_Client_arm64_en-us_26300_9457.iso \
  WINDOWS_IMAGE_INDEX=3 WINDOWS_PRODUCT_KEY=VK7JG-NPHTM-C97JM-9MPGT-3V66T
make run   # with Windows built, run.sh gives the nucleus 8 GiB (CYMIRA_MEM)
```

`docker-windows` runs in three resumable steps (`build.sh`): prepare the
setup media in the build container, install (`personalities/windows/install.sh`),
and compress the disk into the store. On macOS, when Homebrew's
`qemu-system-<arch>` can run the guest natively, the install step runs **on
the host with HVF** (about half an hour) instead of under TCG in the
container (many hours); `WINDOWS_INSTALL_HOST=0` keeps it in the container.
`WINDOWS_VNC=127.0.0.1:1` shows the install on `vnc://localhost:5901`.

On aarch64 the agent is still the x86_64 `cym-agent.exe` (Alpine has no
aarch64 mingw-w64); Windows 11 on Arm runs it under its built-in x64
emulation. The guest gets `-M virt,gic-version=3` (Windows on Arm needs a
GICv3), `ramfb`, and during the install USB mass storage for both DVDs (Windows
PE has inbox USB drivers but can't see virtio until viostor is loaded).
QEMU's USB storage is slow (a few MB/s), so on aarch64 copying the image
takes about two hours even with HVF; edk2 on `virt` has no AHCI driver to boot
from a faster DVD. Don't press keys in a VNC viewer during Setup: the focused
button on its progress screen is Cancel.

`personalities/windows/build.sh` documents its knobs: `WINDOWS_IMAGE_INDEX`
(edition inside `install.wim`, default 1 = Server Standard Core on Server
media), `WINDOWS_PRODUCT_KEY` (omit for evaluation media),
`WINDOWS_DRIVER_OS` (virtio-win folder, default `2k22`), `WINDOWS_PASSWORD`,
`WINDOWS_VNC=:1` (watch the install), `WINDOWS_DISK_SIZE`, `WINDOWS_REIMAGE=1`.
The build downloads virtio-win (~900 MB, pinned 0.1.302) and WinFsp (2.2) into
`out/cache` once. The store needs room: `docker-windows` defaults
`STORE_SIZE=64G`, and `build-store.sh` grows an existing, smaller
`store.img` to `STORE_SIZE` in place (`resize2fs`; it never shrinks).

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
`cymira\{stage,setup}.cmd`, `cymira\cym-agent.exe`, `cymira\winfsp.msi` and
every virtio-win driver built for the target Windows version and arch (12 on
Windows 11 ARM64: viostor, NetKVM, vioscsi, vioserial, viofs, viorng, Balloon,
vioinput, viogpudo, viomem, viosock, pvpanic) in `cymira\drivers\`, extracted
with `xorriso`. Windows binds only those whose device exists, so a device
added later works without new drivers. QEMU boots the Windows ISO (OVMF,
pflash NVRAM, virtio-blk disk with `bootindex=0`; the monitor presses Enter
for a minute to get past "Press any key to boot from CD"). Setup finds
`autounattend.xml` on the second DVD; the drive letter isn't known, so
driver paths list `D:`-`G:`. In the specialize pass `stage.cmd` (found
on `D:`-`I:`) registers `setup.cmd` as `SetupComplete.cmd`, which Windows runs
once as SYSTEM (on build 26300, *before* OOBE). It provisions, then schedules
`finish.cmd` as a one-shot SYSTEM task at the first logon (the auto-logon
after OOBE). Not `FirstLogonCommands`: build 26300 didn't run them. The
unattend `<Group>` isn't applied either: the user and the computer are both
named `cymira`, so the bare name resolves to the machine (`net localgroup`
fails the same way); `finish.cmd` adds the user via its `LocalUser` object.
`setup.cmd`:

- `pnputil /add-driver ...\drivers\*.inf /subdirs /install`
- WinFsp MSI (for virtio-fs, step 3); creates `C:\home`
- UTF-8 system code pages (ACP/OEMCP/MACCP = 65001): needs the reboot that
  the shutdown provides, and makes both pipes and ConPTY UTF-8
- copies the agent to `C:\cymira`, `sc create cymagent ... start= auto` with
  restart-on-failure, firewall rule for TCP 5555
- `finish.cmd`: Administrators membership, then reports success to `install.sh` (`curl` to `10.0.2.100:5000`, a QEMU
  `guestfwd` that writes `provisioned` in the work dir), then `shutdown /s`.
  QEMU exiting **with** that marker is the build's "done" signal; exiting
  without it (Setup failed, timeout of 4 h, kill) is a failure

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
MEM=8192
CPUS=4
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
  - injects `virtio-win` drivers: `viostor` and `netkvm` during Setup, all the
    others (`pnputil`) in `setup.cmd`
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

Windows gets 8 GB RAM and 4 vCPUs, and its disk image is 64 GB. When the
nucleus runs it (Linux hosts, real hardware), `scripts/run.sh` gives the nucleus
16 GB and 6 vCPUs (`CYMIRA_MEM`, `CYMIRA_SMP` override).

- `cymd` boots it **on demand** on the first route use.
- Suspend via QEMU snapshot save/restore instead of shutting down.

#### On macOS, Windows runs beside the nucleus

Nested under HVF (HVF, then KVM in the nucleus) every trap crosses two
hypervisors, and Windows takes about 15 minutes to reach its desktop. So on
macOS `run.sh` runs it on the host instead, beside the nucleus, where it boots
in under a minute. It is still a personality like any other: same routes,
on-demand boot, agent, shutdown and exit codes. Linux hosts, the UEFI disk
image (`CYMIRA_DISK=1`) and real hardware keep it in the nucleus;
`CYMIRA_HOSTVM=0` forces that on macOS too.

- `run.sh` passes `cymira.hostvm=windows` to the nucleus and adds two QEMU
  guestfwds. When `cymd` boots Windows it connects to `10.0.2.100:7005`, which
  runs `scripts/hostvm.sh windows` on the host. That starts Windows under HVF
  (or attaches to it if it's running) and keeps the connection open while it
  runs, streaming its serial console and finally `cymira-hostvm-rc=N`, so
  `cymd` supervises it as if it ran the VM itself.
- The agent is reached at `10.0.2.100:6005`, which connects to the VM's agent
  forwarded to a unix socket, `out/hostvm/windows/agent.sock`. The agent runs
  as SYSTEM and trusts whatever reaches its port, so no TCP port is opened on
  the host: the directory is mode 0700, so only your user can reach it.
- State lives in `out/hostvm/windows/` (disk, NVRAM, `console.log`,
  `qemu.log`, `monitor.sock`), seeded once from the build output (an APFS clone).
  It is separate from the copy in `store.img`, which the nucleus would use.
  `REIMAGE=windows` or `STORE_RESET=1` resets it.
- The screen is served by the host VM directly on `vnc://localhost:5912`.
- Ports in `PORTS=` (RDP, 3389) are forwarded the same way as the agent:
  `out/hostvm/windows/port-3389.sock`, and a guestfwd `10.0.2.100:3389`
  that `portroute` in the nucleus relays `127.0.0.1:3389` to.
- When the machine exits (`poweroff`, Ctrl-a x, a crash), `run.sh` powers Windows
  off (`hostvm.sh --stop`). Two sessions of one `out/` share the VM.
- Not yet: `cym snapshot windows` (the monitor isn't in the nucleus) and
  `/home` (not shared with Windows anywhere yet, step 3).

### RemoteApp windows

Windows programs show up as their own windows on Cymira's desktop (Alpine's
labwc session), not inside a Windows desktop. They use RDP RemoteApp (RAIL)
through FreeRDP's `xfreerdp3`, the only FreeRDP client that supports RemoteApp
(the SDL and Wayland clients don't), running under Xwayland. Wayland/waypipe
doesn't apply because Windows has no Wayland. All of the RDP client side lives
in Alpine. The nucleus only routes a port.

Using it: run `notepad` (or `mspaint`, or `notepad C:\\path\\file.txt`) in any
desktop or console shell, or pick Notepad from the Applications menu. The first
use boots Windows. Like `start` on Windows, the command returns once the window
is launched. `CYM_NOGUI=1 notepad` runs it the old way, as a console route
(the program then runs invisibly as SYSTEM). `cmd`, `powershell` and other
console routes are unchanged.

On an existing build, refresh the Windows descriptor and the Alpine disk (it
gains `freerdp`). No Windows reinstall is needed:
`cp personalities/windows/personality.conf out/store/personalities/windows/`
(or `make windows`, which keeps the installed disk), then
`make nucleus personalities store REIMAGE=alpine` in the build container.

How it fits together:

| Piece | Where | What it does |
|---|---|---|
| `GUI_ROUTES="notepad mspaint"` | `personalities/windows/personality.conf`, cymd | Routes like any other, plus `$RUN/gui/<cmd>` naming the owner. |
| GUI handoff | `cym.c` trampoline (`gui_handoff`) | With `DISPLAY`/`WAYLAND_DISPLAY` set, no `CYM_NOGUI`, and an executable `/usr/libexec/cymira/guiapp`, exec `guiapp OWNER CMD ARGS...` instead of relaying. Client side only, so `cym_win.c` is untouched. Personalities without a handler (FreeBSD, the nucleus, containers) keep the plain route. |
| `PORTS=3389` | personality.conf, cymd, `portroute` | RDP is routed while Windows is up, bound to the nucleus's loopback only. Alpine reaches it at `127.0.0.1:3389` through its agent's forwarder ("one loopback"). |
| macOS host mode | `scripts/hostvm.sh`, `scripts/run.sh`, `portroute` | The host VM forwards 3389 to `out/hostvm/windows/port-3389.sock` (0700 directory, like `agent.sock`). `run.sh` adds `guestfwd 10.0.2.100:3389 -> nc -U` that socket. `portroute` in the nucleus relays `127.0.0.1:3389` to it with socat. No TCP port is opened on the Mac. |
| Nested mode (Linux, hardware) | `portroute` | `hostfwd_add n0 tcp:127.0.0.1:3389-:3389` through Windows' QEMU monitor. |
| `guiapp` | Alpine `/usr/libexec/cymira/guiapp` | Opens one RemoteApp connection per desktop and user (`xfreerdp3 /app:program:<cmd>`). While that connection is up, further programs are started inside its session instead (see below). |
| `windows-rail.ps1` | Alpine `/usr/share/cymira/` | Piped to `powershell` through the agent (SYSTEM). Mode `connect`: enables RDP and RemoteApp (idempotent) and sets the one-time password. Mode `run`: starts a program in the RemoteApp session. |
| Menu entries | Alpine `/usr/libexec/cymira/gui-menu` (labwc autostart) | Every 10 s, syncs `$XDG_RUNTIME_DIR/cymira-apps/applications/cymira-<cmd>.desktop` with `$RUN/gui`. That directory is first in `XDG_DATA_DIRS`. `Exec=<cmd>`, so the menu goes through the same route. |
| Start menu | `gui-menu`, `guiapp --list`/`--app`, `windows-rail.ps1 apps` | Windows' Start menu as a "Windows" submenu: see below. |
| Fresh installs | `setup.cmd`, `finish.cmd` | Same RDP and RemoteApp settings at install time. `finish.cmd` turns auto-logon off after the first logon. |

Windows side (applied by `guiapp` to already installed disks, and by
`setup.cmd` to new ones):
- `fDenyTSConnections=0`; NLA stays on (`UserAuthentication=1`); the
  "Remote Desktop" firewall group (`@FirewallAPI.dll,-28752`, locale-independent)
  is enabled; TermService is started.
- RemoteApp for any program: the policy `fAllowUnlistedRemotePrograms=1`
  (`HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services`) and
  `TSAppAllowList\fDisabledAllowList=1`. Windows 11 Pro (a client SKU) does
  serve RemoteApp sessions with these settings. It allows one session per
  user, and one remote session in total.
- **Auto-logon off.** If the user has a session at the console, the RDP
  connection takes it over as a full desktop instead of RemoteApp windows.
  The first `connect` turns `AutoAdminLogon` off and logs that console session
  off once. The Windows VNC screen then shows the lock screen, and the agent
  (a service) doesn't care.

One connection, several windows: Windows 11 allows one session per user, so a
second RDP connection would replace the first. `guiapp` keeps one
`xfreerdp3` per desktop and user (pid in
`$XDG_RUNTIME_DIR/cymira-rail-<uid>/windows/`). While it runs, a new program
is started inside its session. `windows-rail.ps1 run` checks that
`rdpshell.exe` (the RemoteApp shell) runs for the user. It then registers a
one-shot scheduled task with an interactive principal for that user, which
runs in the user's session, and RAIL shows its window. The task runs
`cmd /c start "" <program>`, like the Run box: Store apps such as Paint are
only aliases in the user's WindowsApps folder, on no system PATH, so running
the name directly fails. `cmd` exits at once, so deleting the task can't touch
the program. If the session is
gone, `guiapp` opens a new connection. Launches are serialised with `flock`.

**Credentials.** The RDP account is the install's auto-logon user
(`DefaultUserName`, normally `cymira`, an Administrator). Before each new
connection, `guiapp` generates a random 32-character password, and
`windows-rail.ps1` (running as SYSTEM through the agent) sets it on that
account. `xfreerdp3` reads it with `/args-from:stdin`. The password is never
on a command line on either side (the script and its variables go over the
agent's stdin), never written to disk, and it's useless once the next
connection rotates it. This adds no privilege: anyone who may run `cmd` in
Windows (portd policy) is already SYSTEM there through the agent. The build's
`WINDOWS_PASSWORD` stays valid only until the first RemoteApp connection.
Rejected alternatives: storing that password in Alpine (a long-lived secret
in a user-visible place), and a FreeRDP `.rdp` file or `/p:` on the command
line (visible in `ps`). The certificate is Windows' self-signed one and isn't
checked (`/cert:ignore`): the connection never leaves the machine (Alpine
loopback, then the nucleus loopback or unix socket, then Windows).

So there is no fixed Windows password to remember. To log in on Windows' own
screen (VNC, `vnc://localhost:5912`), set one first, e.g.
`cym exec windows net user cymira <password>`; it lasts until the next new
RemoteApp connection rotates it. Auto-logon is off (a logged-on console
session would turn RemoteApp connections into full desktops).

Limitations: arguments go in `/app:...,cmd:` for the first window, so they
can't contain commas there. No path translation. Each window gets
`WM_CLASS` = the command. Icons are generic theme icons. Only root's desktop
session has the display variables (as for every GUI program here). Packaged
(Store) apps such as the new Notepad and Paint run as RemoteApps (verified:
Notepad and Paint, in either order, in one connection) but may take a few
seconds to open their first window. Every window of a connection gets the
`WM_CLASS` of the program that opened it (one `xfreerdp3` per desktop).

#### Windows' Start menu in the desktop menu

The Xfce Applications menu has a **Windows** submenu holding Windows' Start
menu apps (about 70 on a fresh Windows 11), with their own icons. Picking one
opens it as a RemoteApp window; if Windows is down, it boots on demand first.

- `windows-rail.ps1 apps`, as SYSTEM through the agent, lists the RDP user's
  Start menu without anyone being logged on. Store apps come from the user's
  packages (`Get-AppxPackage -User <SID>`: the user and computer are both
  named `cymira`, so the name is ambiguous); their names are read from each
  package's `resources.pri` and their icons from the manifest's logo PNGs.
  Classic programs come from the Start menu shortcuts (localized names
  through the shell, icons from their targets), and the rest from
  `Get-StartApps`. (`Get-StartApps` alone shows only the caller's apps, and
  SYSTEM may not schedule a task as a logged-off user.)
- `guiapp windows --list` caches the result on Alpine's disk:
  `/var/lib/cymira/apps/windows/apps.tsv` (`KEY<TAB>NAME<TAB>LAUNCH`, where
  KEY is a checksum of LAUNCH) and `icons/KEY.png` (48 px). So the menu is
  there before Windows boots.
- `gui-menu` refreshes the cache when Windows comes up (never booting it just
  for this), and hourly while it's up. It writes one
  `cymira-start-windows-KEY.desktop` per app (`Categories=X-Cymira-Windows`,
  placed in the submenu by `/etc/xdg/menus/applications-merged/cymira-windows.menu`).
  `Exec` carries only the key, `guiapp windows --app KEY`, because launch
  strings hold backslashes and quotes that desktop-entry quoting mangles.
- LAUNCH is `shell:AppsFolder\<AUMID>` or a `.lnk` path. Inside an open
  connection it goes to `start` (see above). As a new connection's first
  program it goes to `explorer.exe <LAUNCH>`, which opens either kind.
- Not mirrored: Start menu folders (the list is flat), pinned items and their
  layout.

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
5. [x] aarch64 Windows (Windows 11 on Arm client media; x64 agent under
   emulation; native ARM64 agent needs an aarch64 mingw-w64/llvm-mingw).
6. [x] RemoteApp GUI windows (`GUI_ROUTES`, `PORTS=3389`, Alpine's `guiapp`;
   see [RemoteApp windows](#remoteapp-windows)). Verified on macOS (host-run
   Windows): `tests/boot.py`'s RemoteApp checks pass. Not yet run with Windows
   nested in the nucleus (Linux hosts).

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

Done since: a real Windows 11 Pro ARM64 install, booted both on the macOS host
(`scripts/hostvm.sh`) and nested in a `linux-lts` nucleus, and `tests/boot.py`
with Windows (all Windows checks pass except "windows hostname unified": the
agent's ConPTY output carries screen-clear and title escapes). Not done:
x86_64 nucleus boot, x86_64 Windows.

## Open questions and known gaps

- Which Windows edition to standardise on (Server Core vs IoT LTSC vs 11 client)?
  On aarch64 only Windows 11 client (and Insider) media exist, so it's 11 Pro there.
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
