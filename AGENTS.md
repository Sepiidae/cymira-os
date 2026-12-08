# AGENTS.md

Guidance for AI agents (and humans) working on Cymira OS.

## What this project is
A Mach-style OS. A minimal Linux **nucleus** runs whole operating systems as
**personalities** (QEMU/KVM guests) and merges them so the user sees one
machine. Read `README.md`, then `docs/ARCHITECTURE.md`, before changing anything.

## Principles (please don't violate these)
1. **The nucleus stays minimal.** If a feature can live in a personality or a
   container, put it there. The nucleus is busybox + QEMU + `cym`. Adding a
   package to `scripts/build-nucleus.sh` needs a reason in the PR.
2. **The kernel is stock.** The nucleus runs Alpine's `linux-lts`, the personalities
   `linux-virt`, both unmodified. No kernel patches.
3. **Keep the illusion.** Anything the user can see (hostname, paths, PATH,
   prompts, exit codes) must look identical whichever personality it comes from.
4. **One small binary for IPC.** `src/cym/cym.c` is dependency-free C99 + POSIX
   and must stay portable to FreeBSD (no Linux-only calls outside `#ifdef __linux__`).
   Windows gets its own agent, `src/cym/cym_win.c` (mingw-w64, same wire
   protocol); never add `#ifdef _WIN32` to `cym.c`. A protocol change must
   land in both files.
5. **Both arches.** Everything must build for `aarch64` and `x86_64`.

## Build and test
```sh
make docker-build              # all artifacts into ./out (arch = container arch)
make docker-build PLATFORM=linux/amd64
make run                       # interactive boot (Ctrl-a x quits)
tests/boot.py                  # automated boot + acceptance checks (must pass)
tests/boot.py 'cmd' 'cmd2'     # boot and run ad-hoc commands in the session
CYMIRA_QUICK=nucleus tests/boot.py   # nucleus only (no KVM: what arm64 CI runs)
make docker-disk DISK_CONSOLE=serial && CYMIRA_DISK=1 CYMIRA_QUICK=1 tests/boot.py
                               # UEFI-bootable disk image, booted via firmware
make docker-cym-win            # out/bin/cym-agent.exe (amd64 container: mingw is x86_64-only)
make docker-windows WINDOWS_ISO=/path.iso   # opt-in Windows personality (docs/WINDOWS.md)
```
Rebuilds keep state: `store.img` is updated in place with `debugfs`. Use
`REIMAGE=<name>` to replace a personality's disk, or `STORE_RESET=1` to wipe
everything. The nucleus publishes its `cym` binary and source in
`/run/cymira/lib/`, and personalities update their agent from there at boot.
So changing `cym.c` doesn't require reimaging.

Build scripts run **inside the container** (they use `apk --root`, `mkfs.ext4 -d`).
`out/` may be on a case-insensitive filesystem (macOS). Never extract the kernel
module tree there; use `extract_modules` from `scripts/common.sh` into a temp dir.

## Debugging a boot
- From the session shell: `cat /run/cymira/cymd.log`,
  `cat /run/cymira/personalities/<name>/{state,console.log,qemu.log}`
- If the primary personality fails, the console falls back to a nucleus shell.
- Guest serial consoles are logged to `console.log`. The QEMU monitor is at `monitor.sock`.
- On macOS, Windows runs on the host beside the nucleus (`scripts/hostvm.sh`, see
  `docs/WINDOWS.md`): its logs and monitor are in `out/hostvm/windows/`.

## Adding a personality
1. Create `personalities/<name>/` with `personality.conf` (unique `CID`,
   `PRIORITY`, `TYPE`; optional `AGENT=tcp`, `ROUTES=` allowlist, `ONDEMAND=1`,
   `PROBE=` readiness command) and a `build.sh` that writes
   `$OUT/store/personalities/<name>/{personality.conf,<disk>}`.
2. The guest must run `cym agent` (vsock 5555, or `-t` TCP), mount `cymhome`
   at `/home`, mount `cymrun` read-only at `/run/cymira`, set hostname
   `cymira`, and append `/run/cymira/bin` to the end of `PATH`.
   Set `GUI=1` only on the one personality that owns the screen (Alpine).
3. Add its build to the `personalities` target in the `Makefile` (or an opt-in
   target, like `windows`, if it needs user-supplied media), and extend
   `tests/boot.py` (skipping the checks when an opt-in personality isn't built).

## Workflow
- Track work in GitHub issues (`Sepiidae/cymira-os`); reference them in commits.
- Small commits. `tests/boot.py` must pass before pushing.
- Update `docs/` when behaviour changes.
