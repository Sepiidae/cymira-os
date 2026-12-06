#!/usr/bin/env bash
# Cross-compile the Windows guest agent (src/cym/cym_win.c) with mingw-w64:
# out/bin/cym-agent.exe. Alpine packages mingw-w64 for x86_64 only, so from an
# aarch64 host use `make docker-cym-win`, which runs an amd64 build container.
. "$(dirname "$0")/common.sh"
CC_WIN=${CC_WIN:-x86_64-w64-mingw32-gcc}
if ! command -v "$CC_WIN" >/dev/null; then
  echo "build-cym-win: $CC_WIN not found (Alpine's mingw-w64-gcc is x86_64-only;" \
       "use: make docker-cym-win)" >&2
  exit 1
fi
log "building cym-agent.exe (x86_64 Windows)"
mkdir -p "$OUT/bin"
"$CC_WIN" -std=c11 -Wall -Wextra -Werror -O2 -s -static \
  -o "$OUT/bin/cym-agent.exe" "$ROOT/src/cym/cym_win.c" -lws2_32
