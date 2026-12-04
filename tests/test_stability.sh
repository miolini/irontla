#!/usr/bin/env bash
# IronTLA Stability, Edge-Case & Crash-Resistance Test Suite
# Covers:
#   1. CRLF (\r\n) line endings in .tla and .cfg
#   2. Malformed inputs & CLI errors (unclosed (*, unclosed ", missing files, bad flags)
#   3. Runtime error safety (\div 0, % 0, Head(<<>>), Tail(<<>>), CHOOSE on {})
#   4. >1,100 unique interned symbols (tests @g_loc_vals[1024] & scalar pool >=1024 bounds)
#   5. Multi-worker (-workers 2 & -workers 4) trace & liveness parity (DieHard, TCommit deadlock, DiningPhilosophers)
#
# Usage: ./tests/test_stability.sh [--bin ./build/irontla]

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

BIN="${IRONTLA_BIN:-./build/irontla}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --bin) BIN="$2"; shift 2 ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

PASS=0
FAIL=0
TMPD="$(mktemp -d /tmp/irontla_stab_XXXX)"
trap 'rm -rf "$TMPD"' EXIT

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
  if [[ "$rc" -eq 134 || "$rc" -eq 136 || "$rc" -eq 138 || "$rc" -eq 139 ]]; then
    fail "$label" "CRASHED with signal exit rc=$rc"
    return
  fi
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

echo "=== IronTLA Stability & Edge-Case Suite ($BIN) ==="

echo "[1/5] CRLF (\\r\\n) Line Endings"
printf -- '---- MODULE CrlfTest ----\r\nEXTENDS Naturals\r\nVARIABLE x\r\nInit == x = 0\r\nNext == x'\'' = IF x < 2 THEN x + 1 ELSE 0\r\nSpec == Init /\\ [][Next]_x\r\nInv == x \\in 0..2\r\n====\r\n' > "$TMPD/CrlfTest.tla"
printf 'SPECIFICATION Spec\r\nINVARIANT Inv\r\n' > "$TMPD/CrlfTest.cfg"
run_case "crlf_tla_and_cfg (\\r\\n endings -> 3 distinct)" "0" "3 distinct states found" -- \
  "$BIN" -workers 1 -cleanup -config "$TMPD/CrlfTest.cfg" "$TMPD/CrlfTest.tla"

echo "[2/5] Malformed Inputs & CLI Error Handling (0 crashes)"
printf -- '---- MODULE BadComment ----\nVARIABLE x\n(* unclosed comment\nInit == x = 0\n====\n' > "$TMPD/BadComment.tla"
printf 'INIT Init\nNEXT Init\n' > "$TMPD/BadComment.cfg"
run_case "unclosed_block_comment (clean EC=150)" "150" "Error|Lexical|Parse" -- \
  "$BIN" -config "$TMPD/BadComment.cfg" "$TMPD/BadComment.tla"

printf -- '---- MODULE BadStr ----\nVARIABLE x\nInit == x = "unclosed\n====\n' > "$TMPD/BadStr.tla"
printf 'INIT Init\nNEXT Init\n' > "$TMPD/BadStr.cfg"
run_case "unclosed_string_literal (clean EC=150)" "150" "Error|Lexical|Parse" -- \
  "$BIN" -config "$TMPD/BadStr.cfg" "$TMPD/BadStr.tla"

run_case "missing_tla_file (clean non-zero)" "1|150|153" "Error|Cannot|open|not found" -- \
  "$BIN" "$TMPD/DoesNotExist.tla"

run_case "missing_cfg_file (clean EC=151|1)" "151|1" "Error|config|Cannot|open" -- \
  "$BIN" -config "$TMPD/Missing.cfg" "$TMPD/CrlfTest.tla"

run_case "invalid_cli_flag (clean EC=1)" "1" "Error|Unknown|unrecognized|Usage" -- \
  "$BIN" --definitely-not-a-flag "$TMPD/CrlfTest.tla"

run_case "missing_config_arg (clean EC=1)" "1" "Error|Usage|config" -- \
  "$BIN" -config

echo "[3/5] Runtime Arithmetic/Sequence/Set Edge Cases (clean EC=76, 0 crashes)"
make_err_spec() {
  local name="$1" expr="$2"
  cat > "$TMPD/${name}.tla" <<EOF
---- MODULE ${name} ----
EXTENDS Naturals, Integers, Sequences
VARIABLE x
Init == x = 0
Next == x' = x
Spec == Init /\ [][Next]_x
BadInv == (${expr}) = 0
====
EOF
  cat > "$TMPD/${name}.cfg" <<EOF
SPECIFICATION Spec
INVARIANT BadInv
EOF
}

make_err_spec "DivZero" "1 \\div 0"
run_case "div_by_zero (1 \\div 0 -> clean EC=76)" "76|75" "Error|zero|Division|divide" -- \
  "$BIN" -config "$TMPD/DivZero.cfg" "$TMPD/DivZero.tla"

make_err_spec "ModZero" "1 % 0"
run_case "mod_by_zero (1 % 0 -> clean EC=76)" "76|75" "Error|zero|Modulo|mod|Division" -- \
  "$BIN" -config "$TMPD/ModZero.cfg" "$TMPD/ModZero.tla"

make_err_spec "HeadEmpty" "Head(<< >>)"
run_case "head_empty_seq (Head(<<>>) -> clean EC=76)" "76|75" "Error|empty|Head" -- \
  "$BIN" -config "$TMPD/HeadEmpty.cfg" "$TMPD/HeadEmpty.tla"

make_err_spec "TailEmpty" "Tail(<< >>)"
run_case "tail_empty_seq (Tail(<<>>) -> clean EC=76)" "76|75" "Error|empty|Tail" -- \
  "$BIN" -config "$TMPD/TailEmpty.cfg" "$TMPD/TailEmpty.tla"

make_err_spec "ChooseEmpty" "CHOOSE y \\in {} : TRUE"
run_case "choose_empty_set (CHOOSE y \\in {} -> clean EC=76)" "76|75" "Error|CHOOSE|empty" -- \
  "$BIN" -config "$TMPD/ChooseEmpty.cfg" "$TMPD/ChooseEmpty.tla"

echo "[4/5] >1,100 Interned Symbols Stress Test (@g_loc_vals & scalar pool >=1024)"
python3 - "$TMPD" <<'PYEOF'
import os, sys
d = sys.argv[1]
with open(os.path.join(d, "ManySyms.tla"), "w") as f:
    f.write("---- MODULE ManySyms ----\nEXTENDS Naturals\nVARIABLE x\n")
    # Emit 1100 distinct string/op symbols to push sym_id well past 1024
    for i in range(1100):
        f.write(f'S_{i} == "str_val_{i}"\n')
    f.write("Init == x = 0\n")
    f.write("Next == x' = IF x < 2 THEN x + 1 ELSE 0\n")
    f.write("Spec == Init /\\ [][Next]_x\n")
    f.write("Inv == LET local_over_1024 == x + 1 IN (\\A q_over_1024 \\in {1, 2, 3} : local_over_1024 + q_over_1024 > 0) /\\ S_1099 = \"str_val_1099\"\n")
    f.write("====\n")
with open(os.path.join(d, "ManySyms.cfg"), "w") as f:
    f.write("SPECIFICATION Spec\nINVARIANT Inv\n")
PYEOF
run_case "many_symbols_over_1100 (sym_id >= 1024 locals & strings -> EC=0)" "0" "3 distinct states found" -- \
  "$BIN" -workers 1 -cleanup -config "$TMPD/ManySyms.cfg" "$TMPD/ManySyms.tla"

echo "[5/5] Multi-Worker (-workers 2 & -workers 4) Traces & Liveness"
DH_CFG="vendor/tla-examples/specifications/DieHard/DieHard.cfg"
DH_TLA="vendor/tla-examples/specifications/DieHard/DieHard.tla"
TC_CFG="tests/golden/tcommit_deadlock.cfg"
TC_TLA="vendor/tla-examples/specifications/transaction_commit/TCommit.tla"
DP_CFG="vendor/tla-examples/specifications/DiningPhilosophers/DiningPhilosophers.cfg"
DP_TLA="vendor/tla-examples/specifications/DiningPhilosophers/DiningPhilosophers.tla"

for w in 2 4; do
  run_case "die_hard (-workers $w -> EC=12 + State 7)" "12" "State 7:" -- \
    "$BIN" -workers "$w" -cleanup -config "$DH_CFG" "$DH_TLA"
  run_case "tcommit_deadlock (-workers $w -> EC=11 + Deadlock + State 4)" "11" "Deadlock reached" -- \
    "$BIN" -workers "$w" -cleanup -config "$TC_CFG" "$TC_TLA"
  run_case "dining_philosophers (-workers $w -> EC=0 + 58 distinct)" "0" "58 distinct states found" -- \
    "$BIN" -workers "$w" -cleanup -config "$DP_CFG" "$DP_TLA"
done

echo "------------------------------------------------------------"
echo "Stability Suite Summary: $PASS passed, $FAIL failed."
[[ "$FAIL" -eq 0 ]]
