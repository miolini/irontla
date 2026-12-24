#!/usr/bin/env bash
# IronTLA Wave-3 Completeness Test Suite (Gaps #2-#10):
# Nested LTL (<>(P /\ <>Q) & []<>(P /\ []<>Q)), PlusCal procedure/call/return + ||,
# SANY action-level invariant error (EC=150) + TLAPS proof skip, true mid-BFS
# checkpoint/recover, Bitwise/Json/CSV/TLCExt, action-named traces + -generateSpecTE,
# -disktrace, full-spec AOT (@aot_init_native / @aot_next_native), and Win64 COFF.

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
TMPDIR_RUN="$(mktemp -d /tmp/irontla_wave3_XXXX)"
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

DH_CFG="vendor/tla-examples/specifications/DieHard/DieHard.cfg"
DH_TLA="vendor/tla-examples/specifications/DieHard/DieHard.tla"
HC_CFG="vendor/tla-examples/specifications/SpecifyingSystems/HourClock/HourClock.cfg"
HC_TLA="vendor/tla-examples/specifications/SpecifyingSystems/HourClock/HourClock.tla"
TP_CFG="vendor/tla-examples/specifications/transaction_commit/TwoPhase.cfg"
TP_TLA="vendor/tla-examples/specifications/transaction_commit/TwoPhase.tla"

echo "=== IronTLA Wave-3 Completeness Test Suite ($BIN) ==="

echo "[1/8] Nested LTL Modalities (<>(P /\\ <>Q) & []<>(P /\\ []<>Q))"
run_case "wave3_nested_ltl_pass (<>(x=0 /\\ <>(x=1)) & []<>(x=0 /\\ []<>(x=1)))" "0" "No error has been found" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/Wave3LTLPass.cfg tests/fixtures/Wave3LTLPass.tla
run_case "wave3_nested_ltl_fail (<>(x=0 /\\ <>(x=2)) violated -> EC=13)" "13" "Back to state|Temporal" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/Wave3LTLFail.cfg tests/fixtures/Wave3LTLFail.tla

echo "[2/8] PlusCal procedure/call/return + || Parallel Assignment"
PCAL_W3="$TMPDIR_RUN/PcalProc.tla"
cp tests/fixtures/PcalProc.tla "$PCAL_W3"
cp tests/fixtures/PcalProc.cfg "$TMPDIR_RUN/PcalProc.cfg"
run_case "wave3_pcal_proc_transpile (procedure + call + return + ||)" "0" "" -- \
  "$BIN" pcal "$PCAL_W3"
run_case "wave3_pcal_proc_modelcheck (translated spec -> EC=0)" "0" "No error has been found" -- \
  "$BIN" -workers 1 -cleanup -config "$TMPDIR_RUN/PcalProc.cfg" "$PCAL_W3"

echo "[3/8] SANY Action-Level Invariant Error & TLAPS Proof Skip"
run_case "wave3_sany_action_inv (primed invariant -> EC=150)" "150" "Error|level|prime|invariant" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/ActionInvErr.cfg tests/fixtures/ActionInvErr.tla
run_case "wave3_tlaps_skip (THEOREM ... OBVIOUS / BY skipped -> EC=0)" "0" "No error has been found" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/TlapsSkip.cfg tests/fixtures/TlapsSkip.tla

echo "[4/8] True Mid-BFS Checkpoint & Resume (-checkpoint / -recover)"
CHK_W3="$TMPDIR_RUN/tp.chk"
run_case "wave3_checkpoint_save (TwoPhase -checkpoint)" "0" "288 distinct states found" -- \
  "$BIN" -checkpoint "$CHK_W3" -workers 1 -cleanup -config "$TP_CFG" "$TP_TLA"
run_case "wave3_checkpoint_recover (TwoPhase -recover)" "0" "No error has been found" -- \
  "$BIN" -recover "$CHK_W3" -workers 1 -cleanup -config "$TP_CFG" "$TP_TLA"

echo "[5/8] Modern Community Modules (Bitwise, Json, CSV, TLCExt)"
run_case "wave3_modern_modules (Bitwise/Json/CSV/TLCExt -> EC=0)" "0" "No error has been found" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/Wave3Modules.cfg tests/fixtures/Wave3Modules.tla

run_case "trace_names_taken_action" "12" "State 2: <FetchPiece line 7(, col [0-9]+ to line [0-9]+, col [0-9]+)? of module NamedAction>" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/NamedAction.cfg tests/fixtures/NamedAction.tla

echo "[6/8] Action-Named Counterexample Traces & -generateSpecTE"
run_case "wave3_action_named_trace (DieHard trace shows action + line)" "12" "State 2: <.*line [0-9]+|State 2: <[A-Za-z]" -- \
  "$BIN" -workers 1 -cleanup -config "$DH_CFG" "$DH_TLA"
TE_DIR="$TMPDIR_RUN/te_run"
mkdir -p "$TE_DIR"
cp "$DH_TLA" "$DH_CFG" "$TE_DIR/"
run_case "wave3_generate_spec_te (-generateSpecTE writes _TTrace.tla)" "12" "Invariant NotSolved is violated" -- \
  "$BIN" -generateSpecTE -workers 1 -cleanup -config "$TE_DIR/DieHard.cfg" "$TE_DIR/DieHard.tla"
if ls "$TE_DIR"/*TTrace*.tla >/dev/null 2>&1 || ls ./*TTrace*.tla >/dev/null 2>&1; then
  pass "wave3_spec_te_file (generated _TTrace.tla exists)"
  rm -f ./*TTrace*.tla
else
  fail "wave3_spec_te_file" "no *_TTrace*.tla file generated"
fi

echo "[7/8] Disk-Backed Trace Store (-disktrace)"
DT_FILE="$TMPDIR_RUN/dh.trace"
run_case "wave3_disktrace (-disktrace on DieHard -> EC=12 + trace)" "12" "State 7:" -- \
  "$BIN" -disktrace "$DT_FILE" -workers 1 -cleanup -config "$DH_CFG" "$DH_TLA"

echo "[8/8] Full-Spec AOT (@aot_init_native / @aot_next_native) & Win64 Multi-Core COFF"
LLVM_AS="${LLVM_AS:-$(command -v "${LLVM_BIN:-/opt/homebrew/opt/llvm/bin}/llvm-as" 2>/dev/null || command -v llvm-as)}"
LLC="${LLC:-$(command -v "${LLVM_BIN:-/opt/homebrew/opt/llvm/bin}/llc" 2>/dev/null || command -v llc)}"
LLVM_NM="${LLVM_NM:-$(command -v "${LLVM_BIN:-/opt/homebrew/opt/llvm/bin}/llvm-nm" 2>/dev/null || command -v llvm-nm)}"
AOT_HC="$TMPDIR_RUN/hc_aot.ll"
run_case "wave3_aot_emit (--aot HourClock)" "0" "" -- \
  "$BIN" --aot "$AOT_HC" -config "$HC_CFG" "$HC_TLA"
if grep -q "@aot_init_native" "$AOT_HC" && grep -q "@aot_next_native" "$AOT_HC"; then
  "$LLVM_AS" "$AOT_HC" -o /dev/null && \
  "$LLC" -O3 -mtriple=arm64-apple-macosx14.0.0 -filetype=obj "$AOT_HC" -o "$TMPDIR_RUN/hc_aot.o" && \
  pass "wave3_aot_native_ir (@aot_init_native & @aot_next_native pass llvm-as + llc)" || \
  fail "wave3_aot_native_ir" "llvm-as/llc failed on $AOT_HC"
else
  fail "wave3_aot_native_ir" "missing @aot_init_native or @aot_next_native in $AOT_HC"
fi

WIN_EXE="build/irontla-x86_64-windows.exe"
WIN_OBJ="build/irontla-x86_64-windows.obj"
WIN_DISPATCH_OBJS=(build/x86_64-windows.dispatch.o build/x86_64-windows.v1.o build/x86_64-windows.v2.o build/x86_64-windows.v3.o)
WIN_ALLOW='^(__imp_)?(irontla_entry_v[123]|irontla_x86_64_isa_level|irontla_x86_isa_level|GetStdHandle|WriteFile|ReadFile|CreateFileA|CloseHandle|GetFileSizeEx|SetFilePointerEx|SetEndOfFile|VirtualAlloc|VirtualFree|AddVectoredExceptionHandler|CreateFileMappingA|MapViewOfFile|UnmapViewOfFile|ExitProcess|GetSystemInfo|SwitchToThread|WaitOnAddress|WakeByAddressAll|GetCommandLineA|CreateThread|WaitForSingleObject|CreateEventA|SetEvent|ResetEvent|GetTickCount64|GlobalMemoryStatusEx|LoadLibraryA|GetProcAddress|FreeLibrary|CreateDirectoryA|DeleteFileA|MoveFileExA|Sleep|QueryPerformanceCounter|QueryPerformanceFrequency|CreateProcessA|GetExitCodeProcess|GetTempPathA|__chkstk|_fltused)$'
if [[ -f "$WIN_EXE" && -f "${WIN_DISPATCH_OBJS[0]}" ]]; then
  CRT_SYMS=$("$LLVM_NM" -u "${WIN_DISPATCH_OBJS[@]}" 2>/dev/null | awk '/:$/ || /^$/ {next} {print $NF}' | grep -vE "$WIN_ALLOW" || true)
  if [[ -z "$CRT_SYMS" ]]; then
    pass "wave3_win64_multicore_obj (0 CRT/libc symbols, multi-tier Win32 kernel32 only)"
  else
    fail "wave3_win64_multicore_obj" "unexpected symbols: $CRT_SYMS"
  fi
elif [[ -f "$WIN_OBJ" ]]; then
  CRT_SYMS=$("$LLVM_NM" -u "$WIN_OBJ" 2>/dev/null | awk '{print $NF}' | sed '/^$/d' | grep -vE "$WIN_ALLOW" || true)
  if [[ -z "$CRT_SYMS" ]]; then
    pass "wave3_win64_multicore_obj (0 CRT/libc symbols, Win32 kernel32 only)"
  else
    fail "wave3_win64_multicore_obj" "unexpected symbols: $CRT_SYMS"
  fi
else
  fail "wave3_win64_multicore_obj" "$WIN_EXE / $WIN_OBJ not found"
fi

echo "[9/9] Temporal Soundness & Box-Implies-Diamond / Quantified Liveness Regressions"
run_case "wave3_dead_leaves_playing_fail ([](~sourceAlive => <>(status /= playing)) -> EC=13)" "13" "Back to state|Temporal" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/DeadLeavesPlayingFail.cfg tests/fixtures/DeadLeavesPlayingFail.tla
run_case "wave3_dead_leaves_playing_pass (with WF_vars(Stop) -> EC=0)" "0" "No error has been found" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/DeadLeavesPlayingPass.cfg tests/fixtures/DeadLeavesPlayingPass.tla
run_case "wave3_fatal_handled_fail (\\A e \\in Fatal : [](e \\in posted => <>(e \\in handled)) -> EC=13)" "13" "Back to state|Temporal" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/FatalHandledFail.cfg tests/fixtures/FatalHandledFail.tla
run_case "wave3_fatal_handled_pass (with WF -> EC=0)" "0" "No error has been found" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/FatalHandledPass.cfg tests/fixtures/FatalHandledPass.tla
run_case "wave3_unsupported_temporal_fails_loudly (general LTL tableau checks \E y : []<>P -> EC=13)" "13" "Temporal properties BadProp were violated" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/UnsupportedTemporal.cfg tests/fixtures/UnsupportedTemporal.tla

echo "[10/10] RECURSIVE Arity Check, Leaf Action Trace Naming, & 110k-State Liveness Stress Test"
run_case "wave3_rec_arity_error (RECURSIVE SumCount vs SumCount(S) -> EC=150)" "150" "different arity than its RECURSIVE declaration" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/RecArity.cfg tests/fixtures/RecArity.tla
run_case "wave3_multi_action_trace (State 2 reports <StepB line ...>, not <Next>)" "12" "State 2: <StepB line " -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/MultiActionTrace.cfg tests/fixtures/MultiActionTrace.tla
run_case "wave3_large_liveness_110k (110,000 distinct states + Tarjan SCC WF -> EC=0)" "0" "110000 distinct states found" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/LargeLiveness.cfg tests/fixtures/LargeLiveness.tla

echo "------------------------------------------------------------"
echo "Wave-3 Suite Summary: $PASS passed, $FAIL failed."
[[ "$FAIL" -eq 0 ]]
