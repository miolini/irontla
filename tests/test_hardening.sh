#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

BIN="${IRONTLA_BIN:-${IRONTLA:-./build/irontla}}"
if [ "${1:-}" = "--bin" ] && [ -n "${2:-}" ]; then
  BIN="$2"
fi

if [ ! -x "$BIN" ]; then
  echo "Error: IronTLA binary not found at $BIN" >&2
  exit 1
fi

PASS=0
FAIL=0
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/irontla-hardening-XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

run_case() {
  local name="$1"
  local exp="$2"
  local tla="$3"
  local cfg="$4"
  shift 4
  local mod
  mod="$(printf '%s\n' "$tla" | sed -n 's/.*MODULE \([A-Za-z0-9_]*\).*/\1/p' | head -n 1)"
  [ -n "$mod" ] || mod="Spec"
  local dir="$TMP_DIR/$name"
  mkdir -p "$dir"
  printf '%s\n' "$tla" > "$dir/$mod.tla"
  printf '%s\n' "$cfg" > "$dir/$mod.cfg"

  set +e
  "$BIN" "$@" -workers 1 -deadlock -config "$dir/$mod.cfg" "$dir/$mod.tla" > "$dir/out.log" 2>&1
  local rc=$?
  set -e

  if [ "$rc" -eq "$exp" ]; then
    echo "  [PASS] $name (exit=$rc)"
    PASS=$((PASS + 1))
  else
    echo "  [FAIL] $name: expected exit $exp, got $rc"
    tail -n 10 "$dir/out.log" | sed 's/^/    /'
    FAIL=$((FAIL + 1))
  fi
}

echo "=== IronTLA Hardening & Semantic Parity Suite ($BIN) ==="

echo "[1/6] Crash Safety (default + --no-gpu)"
APPEND_TLA=$'---- MODULE AppendNonSeq ----\nEXTENDS Naturals, Sequences\nVARIABLE q\nInit == q = 1\nNext == q\' = Append(q, 2)\nInv == TRUE\n===='
APPEND_CFG=$'INIT Init\nNEXT Next\nINVARIANT Inv'
run_case "append_nonseq_default" 75 "$APPEND_TLA" "$APPEND_CFG"
run_case "append_nonseq_nogpu"   75 "$APPEND_TLA" "$APPEND_CFG" --no-gpu

SUBSEQ_TLA=$'---- MODULE SubSeqNonSeq ----\nEXTENDS Integers, Sequences\nVARIABLE x\nInit == x = 0\nNext == x\' = x\nInv == SubSeq(42, 1, 1) = <<>>\n===='
STD_CFG=$'INIT Init\nNEXT Next\nINVARIANT Inv'
run_case "subseq_nonseq_default" 75 "$SUBSEQ_TLA" "$STD_CFG"
run_case "subseq_nonseq_nogpu"   75 "$SUBSEQ_TLA" "$STD_CFG" --no-gpu

SELSEQ_TLA=$'---- MODULE SelSeqNonSeq ----\nEXTENDS Integers, Sequences\nVARIABLE x\nInit == x = 0\nNext == x\' = x\nInv == SelectSeq(42, LAMBDA a : TRUE) = <<>>\n===='
run_case "selseq_nonseq_default" 75 "$SELSEQ_TLA" "$STD_CFG"
run_case "selseq_nonseq_nogpu"   75 "$SELSEQ_TLA" "$STD_CFG" --no-gpu

echo "[2/6] Strict Type Safety (Interpreter + Bytecode VM)"
check_inv() {
  local name="$1"
  local exp="$2"
  local inv="$3"
  local tla
  tla=$(printf -- '---- MODULE T ----\nEXTENDS Integers, Sequences, FiniteSets\nVARIABLE x\nInit == x = 0\nNext == x'\'' = x\nInv == %s\n====\n' "$inv")
  run_case "$name" "$exp" "$tla" "$STD_CFG" --no-gpu
}

check_inv "type_add_str"      75 '(1 + "a") = 1'
check_inv "type_lt_bool"      75 'TRUE < 2'
check_inv "type_iff_int"      75 '1 <=> 2'
check_inv "type_not_int"      75 '~5'
check_inv "type_neg_bool"     75 '-TRUE = 0'
check_inv "type_dotdot_str"   75 '1 \in "a".."b"'
check_inv "type_len_int"      75 'Len(42) = 0'
check_inv "type_len_str_ok"    0 'Len("abc") = 3'
check_inv "type_head_int"     75 'Head(42) = 0'
check_inv "type_tail_int"     75 'Tail(42) = <<>>'
check_inv "type_isfin_int"    75 'IsFiniteSet(42)'
check_inv "type_isfin_nat_ok"  0 '~IsFiniteSet(Nat)'
check_inv "type_in_nonset"    75 '1 \in 42'
check_inv "type_notin_nonset" 75 '1 \notin 42'
check_inv "type_cup_int"      75 '(1 \cup {2}) = {2}'
check_inv "type_cap_int"      75 '(1 \cap {2}) = {}'
check_inv "type_diff_int"     75 '(1 \ {2}) = {}'
check_inv "type_diff_rhs"     75 '({} \ 42) = {}'
check_inv "type_cross_int"    75 '(1 \X {2}) = {}'
check_inv "type_subseteq_int" 75 '1 \subseteq {2}'
check_inv "type_subseteq_rhs" 75 '{} \subseteq 42'
check_inv "type_subset_int"   75 '(SUBSET 42) = {}'
check_inv "type_union_int"    75 '(UNION 42) = {}'
check_inv "type_bc_in_nonset" 75 'x >= 0 /\ (1 \in 42)'

echo "[3/6] 32-bit Integer Overflow & Power Checks (#506)"
check_inv "ovf_0pow0"     75 'x^0 = 1'
check_inv "ovf_negpow"    75 '2^(-1) = 0'
check_inv "ovf_pow31"     75 '2^31 > 0'
check_inv "ovf_add"       75 '2147483647 + 1 > 0'
check_inv "ovf_sub"       75 '-2147483648 - 1 < 0'
check_inv "ovf_mul2"      75 '2147483647 * 2 > 0'
check_inv "ovf_mul_sq"    75 '1000000 * 1000000 > 0'
check_inv "ovf_neg_min"   75 '-(-2147483648) > 0'
check_inv "ovf_min_valid"  75 '-2147483648 = -2147483648'
check_inv "ovf_bc_add"    75 'x >= 0 /\ (2147483647 + 1 > 0)'

echo "[4/6] Constant-Level Invariant/Property Pre-Checks (#505)"
PROP_CFG=$'SPECIFICATION Spec\nPROPERTY Prop'
check_prop() {
  local name="$1"
  local exp="$2"
  local prop="$3"
  local spec_extra="${4:-}"
  local tla
  tla=$(printf -- '---- MODULE P ----\nEXTENDS Integers\nVARIABLE x\nInit == x = 0\nNext == x < 2 /\\ x'\'' = x + 1\nSpec == Init /\\ [][Next]_x%s\nProp == %s\n====\n' "$spec_extra" "$prop")
  run_case "$name" "$exp" "$tla" "$PROP_CFG" --no-gpu
}

check_inv  "c505_inv_false"     151 'FALSE'
check_inv  "c505_inv_1gt2"      151 '1 > 2'
check_prop "c505_prop_false"    151 'FALSE'
check_prop "c505_prop_1eq2"     151 '1 = 2'
check_prop "c505_prop_conj_f"   151 '[]TRUE /\ FALSE'
check_prop "c505_prop_true"       0 'TRUE'
check_prop "c505_prop_1eq1"       0 '1 = 1'
check_prop "c505_prop_empty_fa"  77 '\A q \in {} : []FALSE'

echo "[5/6] Nested Temporal Properties (#504)"
FAIR=' /\ WF_x(Next)'
check_prop "t504_dia_dia_pass"   0 '<>(<>(x = 2))'        "$FAIR"
check_prop "t504_box_box_pass"   0 '[]([](x < 5))'        "$FAIR"
check_prop "t504_dia_lt_pass"    0 '<>(x = 0 ~> x = 2)'   "$FAIR"
check_prop "t504_dia_lt_fail"   13 '<>(x = 0 ~> x = 2)'   ''
check_prop "t504_lt_lt_pass"     0 '(x = 0 ~> x = 1) ~> x = 2' "$FAIR"
check_prop "t504_lt_lt_fail"    13 '(x = 0 ~> x = 1) ~> x = 2' ''
check_prop "t504_box_lt_pass"    0 '[](x < 5) ~> x = 2'   "$FAIR"
check_prop "t504_box_lt_fail"   13 '[](x < 5) ~> x = 2'   ''
check_prop "t504_box_dia_box"    0 '[](<>([](x = 2)))'    "$FAIR"
check_prop "t504_dia_box_dia"    0 '<>[]<>(x = 2)'        "$FAIR"
check_prop "t504_dia_dia_false" 13 '<>(<>FALSE)'          "$FAIR"

echo "[6/6] AOT CPU Parity on gpu_corpus + Large Benchmark Models"
aot_pass=0
aot_fail=0
for cfg in tests/gpu_corpus/*.cfg; do
  base="${cfg%.cfg}"
  tla="$base.tla"
  [ -f "$tla" ] || continue
  name="$(basename "$base")"
  set +e
  oi=$("$BIN" --no-aot --no-gpu -workers 1 -config "$cfg" "$tla" 2>&1)
  rci=$?
  oa=$("$BIN" --aot-cpu --no-gpu -workers 1 -config "$cfg" "$tla" 2>&1)
  rca=$?
  set -e
  di=$(printf '%s\n' "$oi" | grep -oE '[0-9]+ distinct states found' | tail -n 1 || true)
  da=$(printf '%s\n' "$oa" | grep -oE '[0-9]+ distinct states found' | tail -n 1 || true)
  if [ "$rci" -ne "$rca" ] || [ "$di" != "$da" ]; then
    echo "  [FAIL] aot_parity_$name: interp(rc=$rci, $di) vs aot(rc=$rca, $da)"
    aot_fail=$((aot_fail + 1))
    FAIL=$((FAIL + 1))
  else
    aot_pass=$((aot_pass + 1))
  fi
done
if [ "$aot_fail" -eq 0 ]; then
  echo "  [PASS] aot_corpus_parity ($aot_pass/$aot_pass exact match)"
  PASS=$((PASS + 1))
fi

if [ -f vendor/tla-examples/specifications/CoffeeCan/CoffeeCan1000Beans.cfg ]; then
  set +e
  cc_out=$("$BIN" --no-gpu -workers 4 -config vendor/tla-examples/specifications/CoffeeCan/CoffeeCan1000Beans.cfg vendor/tla-examples/specifications/CoffeeCan/CoffeeCan.tla 2>&1)
  cc_rc=$?
  set -e
  if [ "$cc_rc" -eq 0 ] && printf '%s\n' "$cc_out" | grep -q '501500 distinct states found'; then
    echo "  [PASS] CoffeeCan1000 (501500 distinct states, exit=0)"
    PASS=$((PASS + 1))
  else
    echo "  [FAIL] CoffeeCan1000 (rc=$cc_rc)"
    printf '%s\n' "$cc_out" | tail -n 10 | sed 's/^/    /'
    FAIL=$((FAIL + 1))
  fi
fi

if [ -f vendor/tla-examples/specifications/dag-consensus/TLCSailfish1.cfg ]; then
  set +e
  sf_out=$("$BIN" --no-gpu -workers 4 -config vendor/tla-examples/specifications/dag-consensus/TLCSailfish1.cfg vendor/tla-examples/specifications/dag-consensus/TLCSailfish1.tla 2>&1)
  sf_rc=$?
  set -e
  if [ "$sf_rc" -eq 0 ] && printf '%s\n' "$sf_out" | grep -q '109604 distinct states found'; then
    echo "  [PASS] TLCSailfish1 (109604 distinct states, exit=0)"
    PASS=$((PASS + 1))
  else
    echo "  [FAIL] TLCSailfish1 (rc=$sf_rc)"
    printf '%s\n' "$sf_out" | tail -n 10 | sed 's/^/    /'
    FAIL=$((FAIL + 1))
  fi
fi

echo "[7/7] Wave 2: Built-In Type/Crash Safety, Func-as-Seq, AOT Arithmetic, Lazy Subseteq"
run_case "bi_atat_nonfn" 75 $'---- MODULE M ----\nEXTENDS TLC\nVARIABLE x\nInit == x = (42 @@ (1 :> 2))\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_sortseq_nonseq" 75 $'---- MODULE M ----\nEXTENDS Sequences, TLC\nVARIABLE x\nInit == x = SortSeq(42, <)\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_front_nonseq" 75 $'---- MODULE M ----\nEXTENDS SequencesExt\nVARIABLE x\nInit == x = Front(42)\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_last_nonseq" 75 $'---- MODULE M ----\nEXTENDS SequencesExt\nVARIABLE x\nInit == x = Last(42)\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_reverse_nonseq" 75 $'---- MODULE M ----\nEXTENDS SequencesExt\nVARIABLE x\nInit == x = Reverse(42)\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_toset_nonseq" 75 $'---- MODULE M ----\nEXTENDS SequencesExt\nVARIABLE x\nInit == x = ToSet(42)\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_cons_nonseq" 75 $'---- MODULE M ----\nEXTENDS SequencesExt\nVARIABLE x\nInit == x = Cons(1, 42)\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_removeat_nonseq" 75 $'---- MODULE M ----\nEXTENDS SequencesExt\nVARIABLE x\nInit == x = RemoveAt(42, 1)\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_range_nonfn" 75 $'---- MODULE M ----\nEXTENDS Functions\nVARIABLE x\nInit == x = Range(42)\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_foldfn_nonfn" 75 $'---- MODULE M ----\nEXTENDS Functions\nVARIABLE x\nInit == x = FoldFunction(LAMBDA a,b: a+b, 0, 42)\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_bagcard_nonfn" 75 $'---- MODULE M ----\nEXTENDS Bags\nVARIABLE x\nInit == x = BagCardinality(42)\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_antifn_nonfn" 75 $'---- MODULE M ----\nEXTENDS Functions\nVARIABLE x\nInit == x = AntiFunction(42)\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_isinj_nonfn" 75 $'---- MODULE M ----\nEXTENDS Functions\nVARIABLE x\nInit == x = IsInjective(42)\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_bagplus_nonfn" 75 $'---- MODULE M ----\nEXTENDS Bags, TLC\nVARIABLE x\nInit == x = (42 (+) (1 :> 1))\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_bagminus_nonfn" 75 $'---- MODULE M ----\nEXTENDS Bags, TLC\nVARIABLE x\nInit == x = (42 (-) (1 :> 1))\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_bagadd_nonfn" 75 $'---- MODULE M ----\nEXTENDS BagsExt\nVARIABLE x\nInit == x = BagAdd(42, 1)\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_apafoldseq_nonseq" 75 $'---- MODULE M ----\nEXTENDS Apalache\nVARIABLE x\nInit == x = ApaFoldSeqLeft(LAMBDA a,b: a+b, 0, 42)\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_causal_nonseq" 75 $'---- MODULE M ----\nEXTENDS VectorClocks\nVARIABLE x\nInit == x = CausalOrder(42, LAMBDA a: a, LAMBDA a: 1, LAMBDA a: a)\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_sum_nonset" 75 $'---- MODULE M ----\nEXTENDS FiniteSetsExt\nVARIABLE x\nInit == x = Sum(42)\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_perms_nonset" 75 $'---- MODULE M ----\nEXTENDS TLC\nVARIABLE x\nInit == x = Permutations(42)\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_ksubsets_nonset" 75 $'---- MODULE M ----\nEXTENDS FiniteSetsExt\nVARIABLE x\nInit == x = Ksubsets(42, 1)\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_foldset_nonset" 75 $'---- MODULE M ----\nEXTENDS FiniteSetsExt\nVARIABLE x\nInit == x = FoldSet(LAMBDA a,b: a+b, 0, 42)\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_reduceset_nonset" 75 $'---- MODULE M ----\nEXTENDS FiniteSetsExt\nVARIABLE x\nInit == x = ReduceSet(LAMBDA a,b: a+b, 42, 0)\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_settobag_nonset" 75 $'---- MODULE M ----\nEXTENDS Bags\nVARIABLE x\nInit == x = SetToBag(42)\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_copiesin_nonfn" 75 $'---- MODULE M ----\nEXTENDS Bags\nVARIABLE x\nInit == x = CopiesIn(1, 42)\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "bi_isprefix_nonseq" 75 $'---- MODULE M ----\nEXTENDS SequencesExt\nVARIABLE x\nInit == x = IsPrefix(42, <<>>)\nNext == UNCHANGED x\n====' $'INIT Init\nNEXT Next' --no-gpu
run_case "func_as_seq_ops" 0 $'---- MODULE M ----\nEXTENDS Naturals, Sequences\nVARIABLE f\nInit == f = [i \\in 1..2 |-> i * 10]\nNext == UNCHANGED f\nInv == Len(f) = 2 /\\ Head(f) = 10 /\\ Tail(f) = <<20>> /\\ Append(f, 30) = <<10, 20, 30>> /\\ (f \\o <<30>>) = <<10, 20, 30>>\n====' $'INIT Init\nNEXT Next\nINVARIANT Inv' --no-gpu
run_case "bc_quant_nonset_w1" 75 $'---- MODULE M ----\nEXTENDS Naturals\nVARIABLE x\nInit == x = 42\nNext == UNCHANGED x\nInv == \\A y \\in x : FALSE\n====' $'INIT Init\nNEXT Next\nINVARIANT Inv' --no-gpu
run_case "bc_quant_nonset_aot" 75 $'---- MODULE M ----\nEXTENDS Naturals\nVARIABLE x\nInit == x = 42\nNext == UNCHANGED x\nInv == \\A y \\in x : FALSE\n====' $'INIT Init\nNEXT Next\nINVARIANT Inv' --aot-cpu --no-gpu
run_case "aot_dyn_div0" 75 $'---- MODULE M ----\nEXTENDS Integers\nVARIABLE x\nInit == x = 0\nNext == x\' = 10 \\div x\n====' $'INIT Init\nNEXT Next' --aot-cpu --no-gpu
run_case "aot_dyn_mod0" 75 $'---- MODULE M ----\nEXTENDS Integers\nVARIABLE x\nInit == x = 0\nNext == x\' = 10 % x\n====' $'INIT Init\nNEXT Next' --aot-cpu --no-gpu
run_case "aot_ovf_add" 75 $'---- MODULE M ----\nEXTENDS Integers\nVARIABLE x\nInit == x = 2147483647\nNext == x = 2147483647 /\\ x\' = x + 1\n====' $'INIT Init\nNEXT Next' --aot-cpu --no-gpu
run_case "aot_ovf_mul" 75 $'---- MODULE M ----\nEXTENDS Integers\nVARIABLE x\nInit == x = 100000\nNext == x = 100000 /\\ x\' = x * 100000\n====' $'INIT Init\nNEXT Next' --aot-cpu --no-gpu
run_case "lazy_subseteq_recset_ok" 0 $'---- MODULE M ----\nEXTENDS Integers\nVARIABLE s\nBoxes == [ content : {1}, age : Int ]\nInit == s = {}\nNext == UNCHANGED s\nInv == s \\subseteq Boxes\n====' $'INIT Init\nNEXT Next\nINVARIANT Inv' --no-gpu
run_case "lazy_subseteq_nonset_err" 75 $'---- MODULE M ----\nEXTENDS Integers\nVARIABLE s\nInit == s = {}\nNext == UNCHANGED s\nInv == s \\subseteq 42\n====' $'INIT Init\nNEXT Next\nINVARIANT Inv' --no-gpu

for pair in \
  "LearnProofs/MCFindHighest|742 distinct states found" \
  "Majority/MCMajority|2733 distinct states found" \
  "MisraReachability/MCReachable|8 distinct states found" \
  "Paxos/MCPaxos|25 distinct states found" \
  "SpecifyingSystems/TLC/MCAlternatingBit|240 distinct states found" \
  "TransitiveClosure/TransitiveClosure|0 distinct states found"
do
  rel="${pair%|*}"
  want="${pair#*|}"
  cfg="vendor/tla-examples/specifications/${rel}.cfg"
  tla="vendor/tla-examples/specifications/${rel}.tla"
  if [ -f "$cfg" ] && [ -f "$tla" ]; then
    set +e
    ex_out=$("$BIN" --no-gpu -workers 1 -config "$cfg" "$tla" 2>&1)
    ex_rc=$?
    set -e
    if [ "$ex_rc" -eq 0 ] && printf '%s\n' "$ex_out" | grep -q "$want"; then
      echo "  [PASS] example_${rel##*/} ($want, exit=0)"
      PASS=$((PASS + 1))
    else
      echo "  [FAIL] example_${rel##*/} (rc=$ex_rc)"
      printf '%s\n' "$ex_out" | tail -n 10 | sed 's/^/    /'
      FAIL=$((FAIL + 1))
    fi
  fi
done

echo "------------------------------------------------------------"
echo "Hardening Suite Summary: $PASS passed, $FAIL failed."
[ "$FAIL" -eq 0 ]
