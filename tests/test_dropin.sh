#!/usr/bin/env bash
# IronTLA Drop-In Feature Test Suite (Liveness, Action Props, .cfg directives,
# TLC CLI modes, RECURSIVE + Community stdlib, and SANY/PlusCal/REPL subcommands).
#
# Usage:
#   ./tests/test_dropin.sh [--bin ./build/irontla]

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

if [[ ! -x "$BIN" ]]; then
  echo "ERROR: $BIN not found or not executable." >&2
  exit 1
fi

PASS=0
FAIL=0
TMPDIR_RUN="$(mktemp -d /tmp/irontla_dropin_XXXX)"
trap 'rm -rf "$TMPDIR_RUN"' EXIT

pass() {
  printf "  [PASS] %s\n" "$1"
  PASS=$((PASS + 1))
}

fail() {
  printf "  [FAIL] %s: %s\n" "$1" "$2"
  FAIL=$((FAIL + 1))
}

run_case() {
  # run_case <label> <expected_rc_regex> <stdout_grep_regex> -- <cmd...>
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
    fail "$label" "output missing /$grep_re/ | $(echo "$out" | tail -n 3 | tr '\n' ' ')"
    return
  fi
  pass "$label"
}

echo "=== IronTLA Drop-In Feature Test Suite ($BIN) ==="

echo "[1/6] Temporal Liveness & Fairness"
run_case "liveness_fail ([]<> violated -> EC=13 + lasso)" "13" "Back to state" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/LivenessFail.cfg tests/fixtures/LivenessFail.tla

run_case "liveness_wf_pass ([]<> and ~> with WF -> EC=0)" "0" "No error has been found" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/LivenessWF.cfg tests/fixtures/LivenessWF.tla

echo "[2/6] Action Properties ([][A]_v)"
run_case "action_prop_pass ([][x' >= x]_x -> EC=0)" "0" "No error has been found" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/ActionPropPass.cfg tests/fixtures/ActionPropPass.tla

run_case "action_prop_fail ([][x' >= x]_x violated -> EC=12|13)" "12|13" "violated|Error:" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/ActionPropFail.cfg tests/fixtures/ActionPropFail.tla

echo "[3/6] Extended .cfg Directives (ACTION_CONSTRAINT, VIEW, ALIAS, POSTCONDITION)"
run_case "cfg_action_constraint (prunes x'=2 -> 6 distinct)" "0" "6 distinct states found" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/CfgActionConstraint.cfg tests/fixtures/CfgDirectives.tla

run_case "cfg_view (projects onto x -> 3 distinct)" "0" "3 distinct states found" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/CfgView.cfg tests/fixtures/CfgDirectives.tla

run_case "cfg_alias (formats trace via AliasRec -> EC=12)" "12" "x_val|sum" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/CfgAlias.cfg tests/fixtures/CfgDirectives.tla

run_case "cfg_postcondition_pass (TRUE -> EC=0)" "0" "No error has been found" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/CfgPostPass.cfg tests/fixtures/CfgDirectives.tla

run_case "cfg_postcondition_fail (FALSE -> EC=10)" "10" "Postcondition|Assumption|Error:" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/CfgPostFail.cfg tests/fixtures/CfgDirectives.tla

echo "[4/6] TLC Execution Modes & CLI Flags"
HC_CFG="vendor/tla-examples/specifications/SpecifyingSystems/HourClock/HourClock.cfg"
HC_TLA="vendor/tla-examples/specifications/SpecifyingSystems/HourClock/HourClock.tla"
DH_CFG="vendor/tla-examples/specifications/DieHard/DieHard.cfg"
DH_TLA="vendor/tla-examples/specifications/DieHard/DieHard.tla"

run_case "cli_simulate (-simulate -num 5 -depth 10 -seed 42)" "0" "Simulation traces run: 5" -- \
  "$BIN" -simulate -num 5 -depth 10 -seed 42 -config "$HC_CFG" "$HC_TLA"

run_case "cli_difftrace (-difftrace on DieHard -> EC=12)" "12" "State 1:" -- \
  "$BIN" -difftrace -workers 1 -cleanup -config "$DH_CFG" "$DH_TLA"

run_case "cli_continue (-continue on DieHard explores full graph)" "12" "14 distinct states|distinct states found" -- \
  "$BIN" -continue -workers 1 -cleanup -config "$DH_CFG" "$DH_TLA"

DOT_FILE="$TMPDIR_RUN/hc.dot"
run_case "cli_dump_dot (-dump dot writes Graphviz digraph)" "0" "No error has been found" -- \
  "$BIN" -dump dot "$DOT_FILE" -workers 1 -cleanup -config "$HC_CFG" "$HC_TLA"
if [[ -s "$DOT_FILE" ]] && grep -q "digraph" "$DOT_FILE"; then
  pass "cli_dump_dot_file (valid non-empty digraph)"
else
  fail "cli_dump_dot_file" "missing or invalid digraph in $DOT_FILE"
fi

run_case "cli_tool (-tool emits @!@!@STARTMSG / @!@!@ENDMSG)" "0" "@!@!@STARTMSG" -- \
  "$BIN" -tool -workers 1 -cleanup -config "$HC_CFG" "$HC_TLA"

FP_FILE="$TMPDIR_RUN/hc.fp"
run_case "cli_diskfp (-diskfp mmap-backed SwissTable -> 12 distinct)" "0" "12 distinct states found" -- \
  "$BIN" -diskfp "$FP_FILE" -workers 1 -cleanup -config "$HC_CFG" "$HC_TLA"

run_case "recursive_missing_arity (rejected during model checking)" "150" "Definition of SumCount has different arity" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/RecArity.cfg tests/fixtures/RecArity.tla
sed -e 's/MODULE RecArity /MODULE RecArityMismatch /' -e 's/RECURSIVE SumCount$/RECURSIVE SumCount(_, _)/' tests/fixtures/RecArity.tla > "$TMPDIR_RUN/RecArityMismatch.tla"
run_case "recursive_mismatched_arity" "150" "Definition of SumCount has different arity" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/RecArity.cfg "$TMPDIR_RUN/RecArityMismatch.tla"

run_case "recursive_missing_arity_sany" "150" "Definition of SumCount has different arity" -- \
  "$BIN" sany tests/fixtures/RecArity.tla

echo "[5/6] RECURSIVE Operators, TLCGet, & Community Stdlib"
run_case "recursive_stdlib (Fact(5)=120, TLCGet, SequencesExt, FiniteSetsExt, Functions)" "0" "3 distinct states found" -- \
  "$BIN" -workers 1 -cleanup -config tests/fixtures/RecursiveStdlib.cfg tests/fixtures/RecursiveStdlib.tla

echo "[6/6] Companion CLI Subcommands (tlc2.TLC, sany, pcal, repl)"
run_case "subcmd_tlc2_TLC (drop-in tlc2.TLC prefix)" "0" "12 distinct states found" -- \
  "$BIN" tlc2.TLC -workers 1 -cleanup -config "$HC_CFG" "$HC_TLA"

run_case "subcmd_sany (semantic checker on HourClock)" "0" "Semantic|SANY|OK|module|HourClock" -- \
  "$BIN" sany "$HC_TLA"

PCAL_COPY="$TMPDIR_RUN/PcalCounter.tla"
cp tests/fixtures/PcalCounter.tla "$PCAL_COPY"
cp tests/fixtures/PcalCounter.cfg "$TMPDIR_RUN/PcalCounter.cfg"
run_case "subcmd_pcal_transpile (PlusCal -> TLA+)" "0" "" -- \
  "$BIN" pcal "$PCAL_COPY"
run_case "subcmd_pcal_modelcheck (model-check translated PlusCal spec)" "0" "No error has been found" -- \
  "$BIN" -workers 1 -cleanup -config "$TMPDIR_RUN/PcalCounter.cfg" "$PCAL_COPY"

set +e
REPL_OUT=$(printf "1 + 2 * 3\nquit\n" | "$BIN" repl 2>&1)
REPL_RC=$?
set -e
if [[ "$REPL_RC" -eq 0 ]] && echo "$REPL_OUT" | grep -q "7"; then
  pass "subcmd_repl (1 + 2 * 3 -> 7)"
else
  fail "subcmd_repl" "rc=$REPL_RC | out=$(echo "$REPL_OUT" | tr '\n' ' ')"
fi

echo "------------------------------------------------------------"
echo "Drop-in Suite Summary: $PASS passed, $FAIL failed."
[[ "$FAIL" -eq 0 ]]
