# Roadmap

GitHub issues are the source of truth; this file is a summary.

## M0: nucleus boots a personality ✅
- [x] Multi-arch build container (arm64 / x86_64)
- [x] Nucleus initramfs: Alpine linux-virt + busybox init + QEMU + `cym`
- [x] Alpine Linux personality (VM, vsock agent, 9p home/registry)
- [x] `cym` agent / portd / exec / trampoline, routes published by `cymd`
- [x] Console lands directly in the primary personality
- [x] `tests/boot.py` acceptance harness

## M1: two operating systems, one machine
- [x] FreeBSD 15.1 personality (TCP agent via hostfwd; `cym` compiled natively on first boot; /home over p9fs)
- [ ] Windows personality: see docs/WINDOWS.md (branch `windows-personality`)
- [x] Preserve personality state across rebuilds (in-place store update; agents self-update from /run/cymira/lib)
- [ ] Verify the x86_64 nucleus boots (q35 + SeaBIOS) and CI covers both arches
- [ ] Container personalities (OCI rootfs run by crun inside a Linux personality, or by the nucleus)

## M2: deepen the illusion
- [ ] Single network identity: nucleus bridge `cym0` + NAT instead of per-guest slirp
- [ ] Unified users/UIDs across personalities; the agent runs commands as the calling user
- [ ] Merged process view: `ps`/`kill` across personalities
- [ ] Seamless GUI: Wayland compositor in the primary personality + waypipe from the others
- [ ] Persist personality changes (`apk add` survives reboot: done, because rootfs is a disk image) and snapshot/rollback via qcow2

## M3: hardening
- [ ] portd policy: which personality may call which
- [ ] Flow control in the `cym` protocol (avoid head-of-line blocking on big bidirectional streams)
- [ ] Bare-metal boot (EFI stub + store on a real disk)
