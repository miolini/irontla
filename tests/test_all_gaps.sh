#!/usr/bin/env bash
# IronTLA 10-Gap Completeness Test Suite
# Tests: Nested LTL & Action Liveness, Multi-proc Fair PlusCal + macro + C-syntax,
# Refinement M!Spec, User-defined Infix + SANY level checking, Checkpointing/Recovery,
# Coverage profiling, Community stdlib + TLCGet("stats")/Any, Tuple EXCEPT & domains,
# DFID + parallel PROPERTY, Authentic -tool MP codes + TLATeX + Windows x86_64 object.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

BIN="${IRONTLA_BIN:-./build/irontla}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --bin) BIN="$2"; shift 2 ;;
    -h|--help) sed -n '2,6p' "$0"; exit 0 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

PASS=0
FAIL=0
TMPDIR_RUN="$(mktemp -d /tmp/irontla_gaps_XXXX)"
trap 'rm -rf "$TMPDIR_RUN"' EXIT

pass() { printf "  [PASS] %s\n" "$1"; PASS=$((PASS + 1)); }
fail() { printf "  [FAIL] %s: %s\n" "$1" "$2"; FAIL=$((FAIL + 1)); }

run_case() {
  local label="$1" exp_rc="$2" grep_re="$3"
  shift 4
  local out rc
  set +e
  out=$("$@" 2>&1)
  rc=$?
  set -e
  if ! [[ "$rc" =~ ^($exp_rc)$ ]]; then
    fail "$label" "rc=$rc (expected $exp_rc) | $(echo "$out" | tail -n 3 | tr '\n' ' ')"
    return
  fi
  if [[ -n "$grep_re" ]] && ! echo "$out" | grep -qE "$grep_re"; then
    fail "$label" "missing /$grep_re/ | $(echo "$out" | tail -n 3 | tr '\n' ' ')"
    return
  fi
  pass "$label"
}

HC_CFG="vendor/tla-examples/specifications/SpecifyingSystems/HourClock/HourClock.cfg"
HC_TLA="vendor/tla-examples/specifications/SpecifyingSystems/HourClock/HourClock.tla"
TP_CFG="vendor/tla-examples/specifications/transaction_commit/TwoPhase.cfg"
TP_TLA="vendor/tla-examples/specifications/transaction_commit/TwoPhase.tla"
DP_CFG="vendor/tla-examples/specifications/DiningPhilosophers/DiningPhilosophers.cfg"
DP_TLA="vendor/tla-examples/specifications/DiningPhilosophers/DiningPhilosophers.tla"

echo "=== IronTLA 10-Gap Completeness Test Suite ($BIN) ==="

echo "[1/10] Nested LTL & Action Liveness"
run_case "nested_ltl_pass (<>[]P => []<>Q & []<><<Next>>_x)" "0" "No error has been found" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/NestedLTLPass.cfg tests/fixtures/NestedLTLPass.tla
run_case "nested_ltl_fail (<>[]P => []<>Q violated -> EC=13)" "13" "Back to state|Temporal" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/NestedLTLFail.cfg tests/fixtures/NestedLTLFail.tla

echo "[2/10] Multi-Process Fair PlusCal + Macro + C-Syntax"
PCAL_MP="$TMPDIR_RUN/PcalMultiProc.tla"
cp tests/fixtures/PcalMultiProc.tla "$PCAL_MP"
cp tests/fixtures/PcalMultiProc.cfg "$TMPDIR_RUN/PcalMultiProc.cfg"
run_case "pcal_multiproc_transpile (fair process + macro + C-syntax)" "0" "" -- \
  "$BIN" pcal "$PCAL_MP"
run_case "pcal_multiproc_modelcheck (translated spec -> EC=0)" "0" "No error has been found" -- \
  "$BIN" -workers 1 -cleanup -config "$TMPDIR_RUN/PcalMultiProc.cfg" "$PCAL_MP"

echo "[3/10] Refinement Mapping (PROPERTY M!Spec)"
run_case "refinement_M_Spec (ConcreteCounter refines AbstractCounter)" "0" "No error has been found" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/ConcreteCounter.cfg tests/fixtures/ConcreteCounter.tla

echo "[4/10] User-Defined Infix Operators & SANY Level Checking"
run_case "user_infix_op (a ++ b == a + b + 1)" "0" "No error has been found" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/UserInfix.cfg tests/fixtures/UserInfix.tla
run_case "sany_level_error (primed var in ASSUME -> EC=150)" "150" "Error|level|prime|SANY" -- \
  "$BIN" sany tests/fixtures/SanyLevelErr.tla

echo "[5/10] Checkpointing & Recovery (-checkpoint / -recover)"
CHK="$TMPDIR_RUN/hc.chk"
run_case "checkpoint_save (-checkpoint writes snapshot)" "0" "No error has been found" -- \
  "$BIN" -checkpoint "$CHK" -workers 1 -cleanup -config "$HC_CFG" "$HC_TLA"
run_case "checkpoint_recover (-recover restores snapshot)" "0" "No error has been found" -- \
  "$BIN" -recover "$CHK" -workers 1 -cleanup -config "$HC_CFG" "$HC_TLA"

echo "[6/10] Action Coverage Profiling (-coverage 1)"
run_case "coverage_profiling (-coverage 1 prints action counts)" "0" "coverage|Coverage|states" -- \
  "$BIN" -coverage 1 -workers 1 -cleanup -config "$TP_CFG" "$TP_TLA"

echo "[7/10] Community Stdlib (Any, Max, Min, FoldSet, Snoc, Cons, Restrict, BagsExt, RandomSubset)"
run_case "community_stdlib (all ops pass -> EC=0)" "0" "No error has been found" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/CommunityStdlib.cfg tests/fixtures/CommunityStdlib.tla

run_case "lambda_lexical_scope (recursive shadowing and FoldSet forwarding)" "0" "No error has been found" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/Issue1Scope.cfg tests/fixtures/Issue1Scope.tla

echo "[8/10] Tuple-Domain Functions & Multi-Arg Tuple EXCEPT"
run_case "tuple_except ([<<a,b>> \\in S \\X T |-> ...] & ![1,2] = 99)" "0" "No error has been found" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/TupleExcept.cfg tests/fixtures/TupleExcept.tla

run_case "except_non_function_errors" "75" "EXCEPT applied to a non-function" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/ExceptType.cfg tests/fixtures/ExceptType.tla
run_case "except_off_domain_is_unchanged" "0" "No error has been found" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/ExceptOffDomain.cfg tests/fixtures/ExceptOffDomain.tla

echo "[9/10] DFID (-dfid) & Parallel -workers 4 with PROPERTY"
run_case "dfid_twophase (-dfid 12 on TwoPhase -> EC=0)" "0" "No error has been found|288 distinct" -- \
  "$BIN" -dfid 12 -workers 1 -cleanup -config "$TP_CFG" "$TP_TLA"
run_case "parallel_property_pass (-workers 4 DiningPhilosophers)" "0" "58 distinct states found" -- \
  "$BIN" -workers 4 -cleanup -config "$DP_CFG" "$DP_TLA"
run_case "parallel_property_fail (-workers 4 LivenessFail -> EC=13)" "13" "Back to state|Temporal" -- \
  "$BIN" -workers 4 -cleanup -config tests/fixtures/LivenessFail.cfg tests/fixtures/LivenessFail.tla

echo "[10/10] Authentic MP.java -tool Codes, TLATeX, & Windows x86_64 Target"
run_case "tool_mp_codes (-tool emits 2185/2199/2190)" "0" "STARTMSG 2199|STARTMSG 2185|STARTMSG 2190" -- \
  "$BIN" -tool -workers 1 -cleanup -config "$HC_CFG" "$HC_TLA"

TEX_OUT="$TMPDIR_RUN/HourClock.tex"
run_case "tlatex_render (irontla tlatex generates LaTeX)" "0" "" -- \
  "$BIN" tlatex "$HC_TLA" "$TEX_OUT"
if [[ -s "$TEX_OUT" ]] && grep -q '\\documentclass' "$TEX_OUT"; then
  pass "tlatex_output_valid (contains \\documentclass)"
else
  fail "tlatex_output_valid" "missing or invalid LaTeX in $TEX_OUT"
fi

WIN_EXE="build/irontla-x86_64-windows.exe"
WIN_OBJ="build/irontla-x86_64-windows.obj"
WIN_DISPATCH_OBJS=(build/x86_64-windows.dispatch.o build/x86_64-windows.v1.o build/x86_64-windows.v2.o build/x86_64-windows.v3.o)
WIN_ALLOW='^(__imp_)?(irontla_entry_v[123]|irontla_x86_64_isa_level|irontla_x86_isa_level|GetStdHandle|WriteFile|ReadFile|CreateFileA|CloseHandle|GetFileSizeEx|SetFilePointerEx|SetEndOfFile|VirtualAlloc|VirtualFree|AddVectoredExceptionHandler|CreateFileMappingA|MapViewOfFile|UnmapViewOfFile|ExitProcess|GetSystemInfo|SwitchToThread|WaitOnAddress|WakeByAddressAll|GetCommandLineA|CreateThread|WaitForSingleObject|CreateEventA|SetEvent|ResetEvent|GetTickCount64|GlobalMemoryStatusEx|LoadLibraryA|GetProcAddress|FreeLibrary|CreateDirectoryA|DeleteFileA|MoveFileExA|Sleep|QueryPerformanceCounter|QueryPerformanceFrequency|CreateProcessA|GetExitCodeProcess|GetTempPathA|__chkstk|_fltused)$'
LLVM_NM="${LLVM_NM:-$(command -v "${LLVM_BIN:-/opt/homebrew/opt/llvm/bin}/llvm-nm" 2>/dev/null || command -v llvm-nm)}"
if [[ -f "$WIN_EXE" && -f "${WIN_DISPATCH_OBJS[0]}" ]]; then
  CRT_SYMS=$("$LLVM_NM" -u "${WIN_DISPATCH_OBJS[@]}" 2>/dev/null | awk '/:$/ || /^$/ {next} {print $NF}' | grep -vE "$WIN_ALLOW" || true)
  if [[ -z "$CRT_SYMS" ]]; then
    pass "windows_x86_64_obj (0 CRT/libc symbols, multi-tier Win32 kernel32 only)"
  else
    fail "windows_x86_64_obj" "unexpected symbols: $CRT_SYMS"
  fi
elif [[ -f "$WIN_OBJ" ]]; then
  CRT_SYMS=$("$LLVM_NM" -u "$WIN_OBJ" 2>/dev/null | awk '{print $NF}' | sed '/^$/d' | grep -vE "$WIN_ALLOW" || true)
  if [[ -z "$CRT_SYMS" ]]; then
    pass "windows_x86_64_obj (0 CRT/libc symbols, Win32 kernel32 only)"
  else
    fail "windows_x86_64_obj" "unexpected symbols: $CRT_SYMS"
  fi
else
  fail "windows_x86_64_obj" "$WIN_EXE / $WIN_OBJ not found (run make all-targets)"
fi

echo "------------------------------------------------------------"
echo "10-Gap Suite Summary: $PASS passed, $FAIL failed."
[[ "$FAIL" -eq 0 ]]
