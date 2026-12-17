#!/usr/bin/env bash
# IronTLA differential verification harness against official TLC golden baselines.
# Usage:
#   ./tests/verify.sh                      # verify no_std + all 12 golden benchmarks
#   ./tests/verify.sh hour_clock die_hard  # verify no_std + selected benchmarks
#   ./tests/verify.sh --skip-nostd <names> # skip binary/source checks
#   ./tests/verify.sh --timeout 30         # per-benchmark timeout in seconds (default: 30)

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

BIN="${IRONTLA_BIN:-./build/irontla}"
MANIFEST="${IRONTLA_MANIFEST:-tests/golden/manifest.json}"
TIMEOUT_SECS=30
SKIP_NOSTD=0
FILTERS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-nostd)
      SKIP_NOSTD=1
      shift
      ;;
    --timeout)
      TIMEOUT_SECS="$2"
      shift 2
      ;;
    --bin)
      BIN="$2"
      shift 2
      ;;
    -h|--help)
      sed -n '2,8p' "$0"
      exit 0
      ;;
    *)
      FILTERS+=("$1")
      shift
      ;;
  esac
done

NOSTD_FAIL=0

if [[ "$SKIP_NOSTD" -eq 0 ]]; then
  echo "=== [1/2] Pure no_std LLVM IR Verification ==="

  # 1. Confirm zero non-.ll source files in runtime/ and src/
  NON_LL=$(find runtime src -type f ! -name "*.ll" ! -name "*.def" 2>/dev/null || true)
  if [[ -n "$NON_LL" ]]; then
    echo "FAIL: Non-.ll source files found in runtime/ or src/:"
    echo "$NON_LL"
    NOSTD_FAIL=1
  else
    LL_COUNT=$(find runtime src -type f -name "*.ll" 2>/dev/null | wc -l | tr -d ' ')
    echo "PASS: 100% pure LLVM IR sources ($LL_COUNT .ll files in runtime/ and src/)"
  fi

  # 2. Check binary exists and has 0 undefined symbols
  if [[ ! -x "$BIN" ]]; then
    echo "FAIL: Binary not found or not executable: $BIN (run 'make' first)"
    NOSTD_FAIL=1
  else
    UNDEF_SYMS=$(nm -u "$BIN" 2>/dev/null | sed '/^$/d' | grep -Ev '^_?(dlopen|dlsym|dlclose)$' || true)
    if [[ -n "$UNDEF_SYMS" ]]; then
      UNDEF_CNT=$(echo "$UNDEF_SYMS" | wc -l | tr -d ' ')
      echo "FAIL: $BIN has $UNDEF_CNT disallowed undefined symbol(s):"
      echo "$UNDEF_SYMS" | head -n 20
      NOSTD_FAIL=1
    else
      echo "PASS: nm -u $BIN -> 0 libc symbols (only libSystem dlopen/dlsym/dlclose for lazy Vulkan)"
    fi

    # 3. Check otool -L (macOS): only /usr/lib/libSystem.B.dylib permitted (dyld requirement)
    if command -v otool >/dev/null 2>&1; then
      OTHER_LIBS=$(otool -L "$BIN" | tail -n +2 | awk '{print $1}' | grep -v '^/usr/lib/libSystem\.B\.dylib$' || true)
      if [[ -n "$OTHER_LIBS" ]]; then
        echo "FAIL: Unexpected dynamic library dependencies in $BIN:"
        echo "$OTHER_LIBS"
        NOSTD_FAIL=1
      else
        echo "PASS: otool -L $BIN -> no extra shared library dependencies"
      fi
    fi
  fi
  echo ""
fi

if [[ ! -x "$BIN" ]]; then
  echo "ERROR: Cannot run golden suite because $BIN does not exist yet."
  exit 1
fi

echo "=== [2/2] Differential Golden Benchmark Suite vs TLC (v1.7.4) ==="

python3 - "$BIN" "$MANIFEST" "$TIMEOUT_SECS" "$NOSTD_FAIL" "${FILTERS[@]+"${FILTERS[@]}"}" <<'PYEOF'
import json
import os
import re
import subprocess
import sys
import time

bin_path = sys.argv[1]
manifest_path = sys.argv[2]
timeout_secs = int(sys.argv[3])
nostd_fail = int(sys.argv[4])
filters = set(sys.argv[5:])

with open(manifest_path, "r") as f:
    manifest = json.load(f)

cases = manifest["cases"]
if filters:
    cases = [c for c in cases if c["name"] in filters]
    if not cases:
        print(f"ERROR: No benchmarks matched filter(s): {', '.join(sorted(filters))}")
        sys.exit(1)

passed = 0
failed = 0

print(f"{'BENCHMARK':28s} | {'STATUS':6s} | {'RC':5s} | {'DISTINCT':13s} | {'GENERATED':15s} | {'DEPTH':7s} | {'TIME':6s}")
print("-" * 98)

failures_detail = []

for c in cases:
    name = c["name"]
    spec = c["spec"]
    cfg = c["config"]
    extra = c.get("extra_flags", [])

    cmd = [bin_path, "-workers", "1", "-cleanup", "-config", cfg, *extra, spec]
    t0 = time.monotonic()
    timed_out = False
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout_secs)
        rc = proc.returncode
        out = proc.stdout
        err = proc.stderr
    except subprocess.TimeoutExpired as e:
        timed_out = True
        rc = -1
        out = (e.stdout or b"").decode("utf-8", errors="replace") if isinstance(e.stdout, bytes) else (e.stdout or "")
        err = (e.stderr or b"").decode("utf-8", errors="replace") if isinstance(e.stderr, bytes) else (e.stderr or "")
    dt = time.monotonic() - t0

    # Parse IronTLA output
    m_stats = re.findall(r"([\d,]+)\s+states generated,\s+([\d,]+)\s+distinct states found", out)
    got_gen = int(m_stats[-1][0].replace(",", "")) if m_stats else None
    got_distinct = int(m_stats[-1][1].replace(",", "")) if m_stats else None

    m_depth = re.search(r"The depth of the complete state graph search is\s+(\d+)\.", out)
    got_depth = int(m_depth.group(1)) if m_depth else None

    trace_nums = [int(n) for n in re.findall(r"^State\s+(\d+):", out, re.MULTILINE)]
    got_trace_len = trace_nums[-1] if trace_nums else None
    if got_depth is None and got_trace_len is not None:
        got_depth = got_trace_len

    exp_rc = c["exit_code"]
    exp_res = c["result"]
    exp_distinct = c["distinct_states"]
    exp_gen = c["states_generated"]
    exp_depth = c["depth"]
    exp_trace = c.get("trace_length")

    reasons = []
    if timed_out:
        reasons.append(f"timed out after {timeout_secs}s")
    if rc != exp_rc:
        reasons.append(f"exit code {rc} != expected {exp_rc}")

    if exp_res == "success":
        if "Model checking completed. No error has been found." not in out:
            reasons.append("missing TLC success banner")
        if got_distinct != exp_distinct:
            reasons.append(f"distinct_states {got_distinct} != expected {exp_distinct}")
        has_constraint = False
        try:
            with open(cfg, "r") as cf:
                has_constraint = bool(re.search(r"^\s*CONSTRAINTS?\b", cf.read(), re.MULTILINE))
        except OSError:
            pass
        if got_gen != exp_gen and not (has_constraint and got_gen is not None and got_gen <= exp_gen):
            reasons.append(f"states_generated {got_gen} != expected {exp_gen}")
        if got_depth != exp_depth:
            reasons.append(f"depth {got_depth} != expected {exp_depth}")
    elif exp_res == "invariant_violation":
        if not re.search(r"Error:\s+Invariant\s+\S+\s+is violated", out):
            reasons.append("missing 'Error: Invariant <Name> is violated'")
        if not trace_nums:
            reasons.append("missing counterexample trace ('State 1: ...')")
        else:
            if trace_nums != list(range(1, len(trace_nums) + 1)):
                reasons.append(f"non-contiguous trace state numbers: {trace_nums}")
            if exp_trace is not None and got_trace_len != exp_trace:
                reasons.append(f"trace_length {got_trace_len} != expected shortest BFS trace {exp_trace}")
    elif exp_res == "deadlock":
        if "Error: Deadlock reached." not in out:
            reasons.append("missing 'Error: Deadlock reached.'")
        if not trace_nums:
            reasons.append("missing deadlock trace ('State 1: ...')")
        else:
            if trace_nums != list(range(1, len(trace_nums) + 1)):
                reasons.append(f"non-contiguous trace state numbers: {trace_nums}")
            if exp_trace is not None and got_trace_len != exp_trace:
                reasons.append(f"trace_length {got_trace_len} != expected shortest BFS trace {exp_trace}")

    ok = len(reasons) == 0
    status = "PASS" if ok else "FAIL"
    if ok:
        passed += 1
    else:
        failed += 1
        failures_detail.append((name, cmd, reasons, out, err))

    rc_s = f"{rc}/{exp_rc}"
    dist_s = f"{got_distinct}/{exp_distinct}"
    gen_s = f"{got_gen}/{exp_gen}"
    dep_s = f"{got_depth}/{exp_depth}"
    print(f"{name:28s} | {status:6s} | {rc_s:5s} | {dist_s:13s} | {gen_s:15s} | {dep_s:7s} | {dt:5.2f}s")

print("-" * 98)
print(f"Summary: {passed}/{len(cases)} golden benchmarks passed, {failed} failed.")

if failures_detail:
    print("\n=== Failure Diagnostics ===")
    for name, cmd, reasons, out, err in failures_detail:
        print(f"\n--- {name} ---")
        print("CMD: " + " ".join(cmd))
        print("REASONS: " + "; ".join(reasons))
        if out.strip():
            lines = out.strip().splitlines()
            print("STDOUT (last 15 lines):")
            for l in lines[-15:]:
                print("  " + l)
        if err.strip():
            print("STDERR:")
            for l in err.strip().splitlines()[:10]:
                print("  " + l)

if failed > 0 or nostd_fail != 0:
    sys.exit(1)
sys.exit(0)
PYEOF
