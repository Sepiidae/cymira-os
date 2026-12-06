#!/usr/bin/env bash
# One-time: seed GitHub issues from the roadmap. Requires `gh auth login`.
set -euo pipefail
REPO=${REPO:-Sepiidae/cymira-os}
gh label create milestone:M1 --repo "$REPO" --color 1f77b4 --force >/dev/null
gh label create milestone:M2 --repo "$REPO" --color 2ca02c --force >/dev/null
gh label create milestone:M3 --repo "$REPO" --color d62728 --force >/dev/null
issue() { # LABEL TITLE BODY
  if gh issue list --repo "$REPO" --state all --search "in:title \"$2\"" --json title -q '.[].title' | grep -qxF "$2"; then
    echo "exists: $2"; return; fi
  gh issue create --repo "$REPO" --label "$1" --title "$2" --body "$3"
}
issue milestone:M1 "FreeBSD personality" "TYPE=bsd-vm: FreeBSD 15.1 BASIC-CLOUDINIT image, nuageinit provisioning compiles cym natively, TCP agent via hostfwd, /home over p9fs. Acceptance: from the Alpine session, \`freebsd-version\` and \`pkg --version\` run transparently; tests/boot.py covers it."
issue milestone:M1 "Verify x86_64 nucleus boots" "Build with PLATFORM=linux/amd64 and boot (q35 + SeaBIOS for -kernel, OVMF for bsd-vm). Add CI for both arches."
issue milestone:M1 "Windows personality (docs/WINDOWS.md)" "Implement docs/WINDOWS.md steps 1-3: TYPE=windows-vm, ROUTES allowlist, ONDEMAND boot, cym_win.c agent (ConPTY, Job Objects), autounattend build from a user-supplied ISO. Branch: windows-personality."
issue milestone:M1 "Container personalities" "TYPE=container: OCI rootfs run by crun, either inside a Linux personality or by the nucleus. Cheap tier for Wine, distro userlands, etc."
issue milestone:M2 "Single network identity" "Replace per-guest slirp with a nucleus bridge cym0 + NAT so every personality shares one external IP."
issue milestone:M2 "Unified users and UIDs" "Same users/UIDs in every personality; agent executes as the calling user, not root."
issue milestone:M2 "Merged process view" "ps/kill across personalities (cym ps), so processes from all OSes appear in one list."
issue milestone:M2 "Seamless GUI windows" "Wayland compositor in the primary personality, waypipe from Linux personalities, RDP RemoteApp for Windows."
issue milestone:M2 "Snapshots and rollback" "qcow2 overlays for personalities, cym snapshot/rollback."
issue milestone:M3 "portd policy" "Per-personality allow/deny of which personality may invoke which, enforced in portd."
issue milestone:M3 "Flow control in cym protocol" "Agent blocks writing to the connection while not reading; add windowing to avoid head-of-line blocking on large bidirectional streams."
issue milestone:M3 "Bare-metal boot" "EFI stub boot of the nucleus, store on a real disk partition."
issue milestone:M3 "e2fsprogs: mke2fs -d fails on sparse files with data past 2 GiB" "Workaround: compressed qcow2 for FreeBSD. Track upstream (1.47.3) and remove workaround or move store population elsewhere."
