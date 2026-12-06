#!/usr/bin/env bash
# Build the static `cym` binary (agent / portd / client / trampoline).
. "$(dirname "$0")/common.sh"
log "building cym ($ARCH)"
mkdir -p "$OUT/bin"
${CC:-gcc} -Wall -Wextra -Os -static -s -pthread -o "$OUT/bin/cym" "$ROOT/src/cym/cym.c"
