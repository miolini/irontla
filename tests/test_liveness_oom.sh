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
make -s -C "$tmp" -j2 >"$tmp/build.log" 2>&1 || { cat "$tmp/build.log"; exit 1; }
for n in 500 1000; do
  cat >"$tmp/model.cfg" <<CFG
SPECIFICATION Spec
CONSTANT N = $n
PROPERTY Progress
CHECK_DEADLOCK FALSE
CFG
  set +e
  output=$("$tmp/build/irontla" -workers 1 -cleanup -config "$tmp/model.cfg" "$root/tests/fixtures/LargeLive.tla" 2>&1)
  rc=$?
  set -e
  if [[ $rc -ne 152 ]] || ! grep -q "Liveness graph memory allocation failed (states: $n, edges: $n, requested bytes:" <<<"$output"; then
    printf 'FAIL N=%s rc=%s\n%s\n' "$n" "$rc" "$output" >&2
    exit 1
  fi
  printf 'PASS liveness allocation failure N=%s\n' "$n"
done
