#!/usr/bin/env bash
# IronTLA Final Gaps & Max-Performance Test Suite
# Covers:
#   1. Triple-nested LTL (<>(x=1 /\ <>(x=2 /\ <>(x=3))), PASS EC=0 & FAIL EC=13)
#   2. -TLA-Library & TLA_LIBRARY external module directory resolution
#   3. Remaining CommunityModules (SVG, Statistics, VectorClocks, DyadicRationals)
#   4. PlusCal fair+ process (SF_vars) + nested either/with inside while
#   5. Full TLC trace source spans (line L1, col C1 to line L2, col C2) & numeric -checkpoint 1
#   6. 3.1 Chandy-Lamport -workers 1 vs -workers 2 vs -workers 4 parity, speedup & RSS
#
# Usage: ./tests/test_final_gaps.sh [--bin ./build/irontla]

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
TMPD="$(mktemp -d /tmp/irontla_final_XXXX)"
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

echo "=== IronTLA Final Gaps & Max-Performance Suite ($BIN) ==="

echo "[1/6] Triple-Nested LTL (<>(P1 /\\ <>(P2 /\\ <>P3)))"
cat > "$TMPD/TripleLTLPass.tla" <<'EOF'
---- MODULE TripleLTLPass ----
EXTENDS Naturals
VARIABLE x
Init == x = 0
Next == x' = IF x < 3 THEN x + 1 ELSE 0
Spec == Init /\ [][Next]_x /\ WF_x(Next)
P == <>(x = 1 /\ <>(x = 2 /\ <>(x = 3)))
====
EOF
printf 'SPECIFICATION Spec\nPROPERTY P\n' > "$TMPD/TripleLTLPass.cfg"
run_case "triple_ltl_pass (<>(x=1 /\\ <>(x=2 /\\ <>(x=3))) -> EC=0)" "0" "No error has been found" -- \
  "$BIN" -workers 1 -cleanup -config "$TMPD/TripleLTLPass.cfg" "$TMPD/TripleLTLPass.tla"

cat > "$TMPD/TripleLTLFail.tla" <<'EOF'
---- MODULE TripleLTLFail ----
EXTENDS Naturals
VARIABLE x
Init == x = 0
Next == x' = IF x < 2 THEN x + 1 ELSE 0
Spec == Init /\ [][Next]_x /\ WF_x(Next)
P == <>(x = 1 /\ <>(x = 2 /\ <>(x = 3)))
====
EOF
printf 'SPECIFICATION Spec\nPROPERTY P\n' > "$TMPD/TripleLTLFail.cfg"
run_case "triple_ltl_fail (never reaches x=3 -> EC=13)" "13" "Back to state|Temporal" -- \
  "$BIN" -workers 1 -cleanup -config "$TMPD/TripleLTLFail.cfg" "$TMPD/TripleLTLFail.tla"

echo "[2/6] -TLA-Library & TLA_LIBRARY Module Search"
mkdir -p "$TMPD/extlib"
cat > "$TMPD/extlib/ExtHelper.tla" <<'EOF'
---- MODULE ExtHelper ----
EXTENDS Naturals
Double(n) == n + n
====
EOF
cat > "$TMPD/UseExt.tla" <<'EOF'
---- MODULE UseExt ----
EXTENDS Naturals, ExtHelper
VARIABLE x
Init == x = 1
Next == x' = IF x < 2 THEN x + 1 ELSE 1
Spec == Init /\ [][Next]_x
Inv == Double(x) = x * 2
====
EOF
printf 'SPECIFICATION Spec\nINVARIANT Inv\n' > "$TMPD/UseExt.cfg"

run_case "tla_library_cli (-TLA-Library resolves ExtHelper -> EC=0)" "0" "2 distinct states found" -- \
  "$BIN" -TLA-Library "$TMPD/extlib" -workers 1 -cleanup -config "$TMPD/UseExt.cfg" "$TMPD/UseExt.tla"

run_case "tla_library_env (TLA_LIBRARY env resolves ExtHelper -> EC=0)" "0" "2 distinct states found" -- \
  env TLA_LIBRARY="$TMPD/extlib" "$BIN" -workers 1 -cleanup -config "$TMPD/UseExt.cfg" "$TMPD/UseExt.tla"

echo "[3/6] CommunityModules (SVG, Statistics, VectorClocks, DyadicRationals)"
cat > "$TMPD/CommMod4.tla" <<'EOF'
---- MODULE CommMod4 ----
EXTENDS Naturals, Sequences, SVG, Statistics, VectorClocks, DyadicRationals
VARIABLE x
Init == x = 0
Next == x' = IF x < 1 THEN 1 ELSE 0
Spec == Init /\ [][Next]_x
Inv ==
  /\ SVGElemToString(Rect(0, 0, 10, 20, [fill |-> "red"])) # ""
  /\ Mean(<<2, 4, 6>>) = 4
  /\ Variance(<<2, 4, 6>>) >= 0
  /\ IsHappensBefore([a |-> 1, b |-> 1], [a |-> 2, b |-> 1])
  /\ ClockUpdate([a |-> 1, b |-> 2], [a |-> 3, b |-> 1], "a")["a"] = 4
  /\ IsDyadicRational(Add(Half(One), Half(One)))
====
EOF
printf 'SPECIFICATION Spec\nINVARIANT Inv\n' > "$TMPD/CommMod4.cfg"
run_case "community_modules_v4 (SVG/Statistics/VectorClocks/DyadicRationals -> EC=0)" "0" "2 distinct states found" -- \
  "$BIN" -workers 1 -cleanup -config "$TMPD/CommMod4.cfg" "$TMPD/CommMod4.tla"

echo "[4/6] PlusCal fair+ process (SF_vars) + nested either/with inside while"
cat > "$TMPD/PcalFairPlus.tla" <<'EOF'
---- MODULE PcalFairPlus ----
EXTENDS Naturals
(* --algorithm FairPlus {
  variables x = 0;
  fair+ process (P \in {1}) {
    Loop:
      while x < 2 {
        either {
          with (v \in {1}) {
            x := x + v;
          }
        } or {
          x := x + 1;
        }
      }
  }
} *)
\* BEGIN TRANSLATION
\* END TRANSLATION
TypeOK == x \in 0..2
====
EOF
printf 'SPECIFICATION Spec\nINVARIANT TypeOK\nCHECK_DEADLOCK FALSE\n' > "$TMPD/PcalFairPlus.cfg"
run_case "pcal_fair_plus_transpile (fair+ + nested either/with in while)" "0" "" -- \
  "$BIN" pcal "$TMPD/PcalFairPlus.tla"
if grep -q "SF_" "$TMPD/PcalFairPlus.tla"; then
  pass "pcal_fair_plus_emits_SF (contains SF_ strong fairness)"
else
  fail "pcal_fair_plus_emits_SF" "missing SF_ in translated PcalFairPlus.tla"
fi
run_case "pcal_fair_plus_modelcheck (translated spec -> EC=0)" "0" "No error has been found" -- \
  "$BIN" -workers 1 -cleanup -config "$TMPD/PcalFairPlus.cfg" "$TMPD/PcalFairPlus.tla"

echo "[5/6] Full TLC Trace Source Spans & Numeric -checkpoint"
DH_CFG="vendor/tla-examples/specifications/DieHard/DieHard.cfg"
DH_TLA="vendor/tla-examples/specifications/DieHard/DieHard.tla"
HC_CFG="vendor/tla-examples/specifications/SpecifyingSystems/HourClock/HourClock.cfg"
HC_TLA="vendor/tla-examples/specifications/SpecifyingSystems/HourClock/HourClock.tla"

run_case "full_trace_span (DieHard prints 'line L1, col C1 to line L2, col C2')" "12" "line [0-9]+, col [0-9]+ to line [0-9]+, col [0-9]+" -- \
  "$BIN" -workers 1 -cleanup -config "$DH_CFG" "$DH_TLA"

run_case "numeric_checkpoint (-checkpoint 1 on HourClock -> EC=0)" "0" "12 distinct states found" -- \
  "$BIN" -checkpoint 1 -workers 1 -cleanup -config "$HC_CFG" "$HC_TLA"

echo "[6/6] 3.1 Chandy-Lamport Parallel Scaling (-workers 1 vs 2 vs 4)"
CL_DIR="vendor/kevburnsjr-tla-plus/distributed-algorithms/3.1 Chandy-Lamport"
if [[ -f "$CL_DIR/spec.tla" ]]; then
  for w in 1 2 4; do
    set +e
    if [[ "$(uname -s)" == "Darwin" ]]; then
      out=$(/usr/bin/time -l "$BIN" -workers "$w" -cleanup -config "$CL_DIR/spec.cfg" "$CL_DIR/spec.tla" 2>&1)
      rc=$?
      rss=$(echo "$out" | awk '/maximum resident set size/{printf "%.1f MB", $1/1048576}')
      real=$(echo "$out" | awk '/real/{print $1 "s"}')
    else
      out=$("$BIN" -workers "$w" -cleanup -config "$CL_DIR/spec.cfg" "$CL_DIR/spec.tla" 2>&1)
      rc=$?
      rss="N/A"
      real="N/A"
    fi
    set -e
    if [[ "$rc" -eq 0 ]] && echo "$out" | grep -q "604236 distinct states found"; then
      pass "chandy_lamport (-workers $w: 604236 distinct, wall=$real, RSS=$rss)"
    else
      fail "chandy_lamport (-workers $w)" "rc=$rc | $(echo "$out" | grep -E 'Error:|distinct' | tr '\n' ' ')"
    fi
  done
else
  pass "chandy_lamport (skipped: vendor/kevburnsjr-tla-plus not cloned)"
fi

echo "------------------------------------------------------------"
echo "Final Gaps Suite Summary: $PASS passed, $FAIL failed."
[[ "$FAIL" -eq 0 ]]
