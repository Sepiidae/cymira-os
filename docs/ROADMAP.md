# Roadmap

GitHub issues are the source of truth; this file is a summary.

## M0: nucleus boots a personality ✅
- [x] Multi-arch build container (arm64 / x86_64)
- [x] Nucleus initramfs: Alpine linux-lts + busybox init + QEMU + `cym`
- [x] Alpine Linux personality (VM, vsock agent, 9p home/registry)
- [x] `cym` agent / portd / exec / trampoline, routes published by `cymd`
- [x] Console lands directly in the primary personality
- [x] `tests/boot.py` acceptance harness

## M1: two operating systems, one machine
- [x] FreeBSD 15.1 personality (TCP agent via hostfwd; `cym` compiled natively on first boot; /home over p9fs)
- [ ] Windows personality: see docs/WINDOWS.md (branch `windows-personality`)
- [x] Preserve personality state across rebuilds (in-place store update; agents self-update from /run/cymira/lib)
- [x] x86_64 nucleus boots to the Alpine session (verified under full TCG on an arm64 Mac; vsock->TCP fallback; `cymira.accel`)
- [ ] CI green on both arches (workflow in `.github/workflows/ci.yml`)
- [x] Container personalities: bubblewrap inside a host Linux personality; Ubuntu 26.04 from ubuntu-base
- [x] Machine-level poweroff/reboot from any personality; orderly shutdown of every personality

## M1.5: Windows personality (opt-in, docs/WINDOWS.md)
- [x] `TYPE=windows-vm` in cymd (UEFI/OVMF, Hyper-V enlightenments, TCP agent), `ROUTES=` allowlist, `ONDEMAND=1` boot on first use (implemented, not boot-tested)
- [x] `personalities/windows`: unattended install from a user-supplied ISO, virtio-win drivers, WinFsp, agent service; `make docker-windows` (implemented, not boot-tested)
- [x] `src/cym/cym_win.c` agent: ConPTY, Job Objects, cwd/exit-code mapping (cross-compiles; protocol smoke test under wine, see WINDOWS.md)
- [ ] Boot-test with a real Windows Server ISO under KVM; extend `tests/boot.py` checks as needed
- [ ] `/home` over virtio-fs (`virtiofsd` in the nucleus) mounted at `C:\home`
- [ ] Suspend the on-demand VM when idle (snapshot save/restore)
- [ ] Windows -> other-OS trampolines; aarch64 Windows; RemoteApp GUI

## M2: deepen the illusion
- [x] Single network identity: shared NAT outbound; port routes (`portroute`) make any personality's server reachable at machine:PORT
- [x] Cross-personality `localhost` (a server in FreeBSD reachable at 127.0.0.1 from Alpine): agent-side loopback forwarder
- [x] Unified users/UIDs (`cym useradd`); identity stamped by guest relays + per-personality tokens; agents drop privileges
- [x] Merged process view: `cym ps` / `cym kill` with machine-global PIDs (CID*1000000+pid)
- [ ] Seamless GUI (#8): Wayland compositor in the primary personality + waypipe from the others
  - [x] Desktop: labwc in Alpine on a virtio-gpu, served over VNC by the nucleus (`GUI=1`)
  - [x] Xfce panel, terminal, Thunar and settings on labwc; X11 apps via Xwayland
  - [x] Ubuntu container apps on the desktop (shared Wayland and X11 sockets)
  - [ ] FreeBSD apps via waypipe over `cym`
  - [ ] Bare metal: GPU to the GUI personality via VFIO (with #12)
- [x] Persist personality changes (`apk add` survives reboot) and `cym snapshot` create/list/rollback/delete (qcow2 internal snapshots, live create)

## M3: hardening
- [x] portd policy: which personality may call which (`/cymira/policy`)
- [x] Flow control: each direction has its own thread in client and agent (no more deadlock on big bidirectional streams)
- [x] Firmware boot: `make docker-disk` builds a GPT disk (ESP with a UKI + store partition), booted via UEFI in CI
- [ ] Bare metal on real hardware: a hardware kernel flavour (`linux-lts`) with storage/NIC drivers, store on an existing disk partition
