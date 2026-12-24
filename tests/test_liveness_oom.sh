#!/usr/bin/env bash
# Build a checker with a deliberately small liveness arena, then verify that
# CSR and SCC allocation failures are reported without a crash.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/irontla-live-oom.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
cp -R "$root/src" "$root/runtime" "$root/gpu" "$root/scripts" "$root/VERSION" "$root/Makefile" "$tmp/"
python3 - "$tmp/src/checker.ll" <<'PY'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
s = path.read_text()
old = 'call i32 @arena_init(ptr %live_arena, i64 %live_bytes)'
assert s.count(old) == 1
path.write_text(s.replace(old, 'call i32 @arena_init(ptr %live_arena, i64 1)'))
PY
HOST_OS="$(uname -s)"
HOST_ARCH="$(uname -m)"
if [[ "$HOST_OS" == "Darwin" ]]; then
  L_TARGET="arm64-darwin"
  L_BIN="$tmp/build/irontla"
  [[ "$HOST_ARCH" == "x86_64" ]] && L_TARGET="x86_64-darwin" && L_BIN="$tmp/build/irontla-x86_64-darwin"
  make -s -C "$tmp" -j2 TARGET="$L_TARGET" >"$tmp/build.log" 2>&1 || { cat "$tmp/build.log"; exit 1; }
else
  L_TARGET="x86_64-linux"
  L_BIN="$tmp/build/irontla-x86_64-linux"
  [[ "$HOST_ARCH" == "aarch64" || "$HOST_ARCH" == "arm64" ]] && L_TARGET="arm64-linux" && L_BIN="$tmp/build/irontla-arm64-linux"
  LLVM_BIN_ARG="${LLVM_BIN:-/usr/bin}"
  LD_LLD_ARG="${LD_LLD:-$(command -v ld.lld || echo /usr/bin/ld.lld)}"
  LLVM_BIN="$LLVM_BIN_ARG" LD_LLD="$LD_LLD_ARG" make -s -C "$tmp" -j2 TARGET="$L_TARGET" >"$tmp/build.log" 2>&1 || { cat "$tmp/build.log"; exit 1; }
fi
for n in 500 1000; do
  cat >"$tmp/model.cfg" <<CFG
SPECIFICATION Spec
CONSTANT N = $n
PROPERTY Progress
CHECK_DEADLOCK FALSE
CFG
  set +e
  output=$("$L_BIN" -workers 1 -cleanup -config "$tmp/model.cfg" "$root/tests/fixtures/LargeLive.tla" 2>&1)
  rc=$?
  set -e
  if [[ $rc -ne 152 ]] || ! grep -q "Liveness graph memory allocation failed (states: $n, edges: $n, requested bytes:" <<<"$output"; then
    printf 'FAIL N=%s rc=%s\n%s\n' "$n" "$rc" "$output" >&2
    exit 1
  fi
  printf 'PASS liveness allocation failure N=%s\n' "$n"
done
