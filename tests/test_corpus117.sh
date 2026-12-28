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
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/irontla-corpus117-XXXXXX")"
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
  "$BIN" --no-gpu "$@" -workers 1 -deadlock -config "$dir/$mod.cfg" "$dir/$mod.tla" > "$dir/out.log" 2>&1
  local rc=$?
  set -e

  if [ "$rc" -eq "$exp" ]; then
    echo "  [PASS] $name (exit=$rc)"
    PASS=$((PASS + 1))
  else
    echo "  [FAIL] $name: expected exit $exp, got $rc"
    sed 's/^/    /' "$dir/out.log" | head -n 25
    FAIL=$((FAIL + 1))
  fi
}

echo "=== IronTLA Corpus117 Conformance Suite ($BIN) ==="

# ---------------------------------------------------------------------------
# irontla-002 / irontla-026 (#501 / #659): State-level and action parts of PROPERTY
# ---------------------------------------------------------------------------
run_case "002_conj_box_inv" 12 '
---- MODULE M002a ----
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == []TRUE /\ [](x < 2)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "002_if_true_box" 12 '
---- MODULE M002b ----
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == IF TRUE THEN [](x < 2) ELSE []TRUE
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "026_conj_action_prop" 13 '
---- MODULE M026a ----
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == []TRUE /\ [][x'\'' = x]_x
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "026_conj_init_spec" 13 '
---- MODULE M026b ----
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == (x = 1) /\ [][Next]_x
====' 'SPECIFICATION Spec
PROPERTY Prop'

# ---------------------------------------------------------------------------
# irontla-005 (#504): Temporal operators & ~ pushdown
# ---------------------------------------------------------------------------
run_case "005_not_box" 13 '
---- MODULE M005a ----
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x /\ WF_x(Next)
Prop == ~[](x <= 2)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "005_not_dia" 12 '
---- MODULE M005b ----
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x /\ WF_x(Next)
Prop == ~<>(x = 2)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "005_dia_lt" 0 '
---- MODULE M005c ----
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x /\ WF_x(Next)
Prop == (<>(x = 0)) ~> (x = 2)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "005_lt_box" 0 '
---- MODULE M005d ----
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x /\ WF_x(Next)
Prop == (x = 0) ~> [](x = 2)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "005_lt_ae" 0 '
---- MODULE M005e ----
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x /\ WF_x(Next)
Prop == (x = 0) ~> []<>(x = 2)
====' 'SPECIFICATION Spec
PROPERTY Prop'

# ---------------------------------------------------------------------------
# irontla-006 / 027 / 028 / 029 (#505 / #660 / #661 / #662): Pre-search checks
# ---------------------------------------------------------------------------
run_case "027_non_temp_true_prop" 0 '
---- MODULE M027a ----
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == TRUE
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "027_non_temp_1eq1_prop" 0 '
---- MODULE M027b ----
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == 1 = 1
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "027_temp_true_prop" 0 '
---- MODULE M027c ----
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == []TRUE
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "027_dia_true_prop" 0 '
---- MODULE M027d ----
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == <>TRUE
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "027_false_imp_box" 77 '
---- MODULE M027e ----
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == FALSE => [](x < 1)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "027_if_false_else_true" 77 '
---- MODULE M027f ----
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == IF FALSE THEN [](x < 1) ELSE TRUE
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "006_dia_or_true" 77 '
---- MODULE M006h ----
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == <>(x > 5) \/ TRUE
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "028_label_false_not_cf" 151 '
---- MODULE M028a ----
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == L:: FALSE
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "028_or_false_not_cf" 0 '
---- MODULE M028b ----
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == (FALSE /\ TRUE) \/ []TRUE
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "028_let_false_cf" 151 '
---- MODULE M028c ----
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == LET c == FALSE IN c /\ [](x >= 0)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "029_pre_inv_div0_in_init" 75 '
---- MODULE M029a ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x'\'' = x
Inv == (1 \div 0) = 0
====' 'INIT Init
NEXT Next
INVARIANT Inv'

# ---------------------------------------------------------------------------
# irontla-007 (#506): 32-bit int overflow
# ---------------------------------------------------------------------------
run_case "007_lit_ovf" 75 '
---- MODULE M007a ----
EXTENDS Integers
VARIABLE x
Init == x = 2147483648
Next == UNCHANGED x
====' 'INIT Init
NEXT Next'

run_case "007_lit_min_i32" 75 '
---- MODULE M007b ----
EXTENDS Integers
VARIABLE x
Init == x = -2147483648
Next == UNCHANGED x
====' 'INIT Init
NEXT Next'

run_case "007_huge_lit" 75 '
---- MODULE M007c ----
EXTENDS Integers
VARIABLE x
Init == x = 99999999999999999999
Next == UNCHANGED x
====' 'INIT Init
NEXT Next'

# ---------------------------------------------------------------------------
# irontla-009 (#508): Lazy op args in action mode
# ---------------------------------------------------------------------------
run_case "009_unused_action_arg" 0 '
---- MODULE M009 ----
EXTENDS Sequences
VARIABLE x
Op(a, b) == a
Init == x = 0
Next == Op(x'\'' = x + 1 /\ x < 2, <<>>[1] = 1)
====' 'INIT Init
NEXT Next'

# ---------------------------------------------------------------------------
# irontla-010 / 031 (#509 / #664): Disjunct evaluation in Init and Next
# ---------------------------------------------------------------------------
run_case "010_or_eval_all_init" 75 '
---- MODULE M010a ----
EXTENDS Sequences
VARIABLE x
Init == (x = 0 \/ <<>>[1] = 1)
Next == UNCHANGED x
====' 'INIT Init
NEXT Next'

run_case "031_or_eval_all_next" 75 '
---- MODULE M031a ----
EXTENDS Sequences
VARIABLE x
Init == x = 0
Next == (x = 0 \/ <<>>[1] = 1) /\ x'\'' = x
====' 'INIT Init
NEXT Next'

run_case "031_implies_guard_next" 75 '
---- MODULE M031b ----
EXTENDS Sequences
VARIABLE x
Init == x = 0
Next == (x = 0 => <<>>[1] = 1) /\ x'\'' = x
====' 'INIT Init
NEXT Next'

# ---------------------------------------------------------------------------
# irontla-013 / 017 / 033 (#512 / #584 / #666): Eval order
# ---------------------------------------------------------------------------
run_case "013_liveness_pred_before_inv" 75 '
---- MODULE M013 ----
EXTENDS Sequences
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Inv == x < 0
Prop == <>(<<>>[1] = 1)
====' 'SPECIFICATION Spec
INVARIANT Inv
PROPERTY Prop'

run_case "017_false_leadsto_err" 0 '
---- MODULE M017 ----
EXTENDS Sequences
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
C == 1 = 2
Prop == C ~> (<<>>[1] = 1)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "033_inv_before_action_prop" 12 '
---- MODULE M033 ----
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Inv == x = 0
Prop == [][x'\'' = x]_x
====' 'SPECIFICATION Spec
INVARIANT Inv
PROPERTY Prop'

# ---------------------------------------------------------------------------
# irontla-014 / 016 / 023 / 035 / 037 (#513 / #583 / #670 / #668): Sets & bounds
# ---------------------------------------------------------------------------
run_case "014_empty_subseteq_nonset" 75 '
---- MODULE M014 ----
VARIABLE x
Init == x = 0
Next == UNCHANGED x
Inv == {} \subseteq 1
====' 'INIT Init
NEXT Next
INVARIANT Inv'

run_case "016_empty_quant_later_nonset" 75 '
---- MODULE M016 ----
VARIABLE x
Init == x = 0
Next == UNCHANGED x
Inv == \E a \in {}, b \in 1 : TRUE
====' 'INIT Init
NEXT Next
INVARIANT Inv'

run_case "023_in_bool" 75 '
---- MODULE M023 ----
VARIABLE x
Init == x = 0
Next == UNCHANGED x
Inv == 1 \in (2 \in {1})
====' 'INIT Init
NEXT Next
INVARIANT Inv'

run_case "035_in_infset_init" 75 '
---- MODULE M035 ----
EXTENDS Integers
VARIABLE x
Init == x \in Int
Next == UNCHANGED x
====' 'INIT Init
NEXT Next'

run_case "037_filter_evals_pred" 75 '
---- MODULE M037 ----
EXTENDS Sequences
VARIABLE x
Init == x = 0
Next == UNCHANGED x
Inv == 1 \in {y \in {2} : <<>>[1] = 1}
====' 'INIT Init
NEXT Next
INVARIANT Inv'

# ---------------------------------------------------------------------------
# irontla-018 / 030 / 032 / 024 (#585 / #663 / #665 / #640): Lazy funcs & sets
# ---------------------------------------------------------------------------
run_case "018_lazy_fc_in_tuple" 0 '
---- MODULE M018a ----
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Inv == <<1, [i \in {1} |-> <<>>[x]]>>[1] = 1
====' 'INIT Init
NEXT Next
INVARIANT Inv'

run_case "018_domain_in_tuple" 0 '
---- MODULE M018b ----
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Inv == DOMAIN <<1, [i \in {1} |-> <<>>[x]]>>[2] = {1}
====' 'INIT Init
NEXT Next
INVARIANT Inv'

run_case "018_len_forces_tuple" 75 '
---- MODULE M018c ----
EXTENDS Sequences
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Inv == Len(<<1, [i \in {1} |-> <<>>[x]]>>) = 2
====' 'INIT Init
NEXT Next
INVARIANT Inv'

run_case "030_tuple_elem_err" 75 '
---- MODULE M030a ----
VARIABLE x
Init == x = 0
Next == UNCHANGED x
Inv == <<<<1>>[2], 1>>[2] = 1
====' 'INIT Init
NEXT Next
INVARIANT Inv'

run_case "030_domain_fd_err" 75 '
---- MODULE M030b ----
VARIABLE x
Init == x = 0
Next == UNCHANGED x
Inv == DOMAIN [y \in {1} |-> <<1>>[2]] = {1}
====' 'INIT Init
NEXT Next
INVARIANT Inv'

run_case "032_inf_func_in_set" 0 '
---- MODULE M032a ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == UNCHANGED x
Inv == {[y \in Int |-> 1]} # {}
====' 'INIT Init
NEXT Next
INVARIANT Inv'

run_case "032_inf_func_let" 0 '
---- MODULE M032b ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == UNCHANGED x
Inv == LET f == [y \in Nat |-> y] IN f[3] = 3
====' 'INIT Init
NEXT Next
INVARIANT Inv'

run_case "032_inf_filter_in_set" 0 '
---- MODULE M032c ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == UNCHANGED x
Inv == \E s \in {{n \in Nat : n > 3}} : 4 \in s
====' 'INIT Init
NEXT Next
INVARIANT Inv'

run_case "024_inf_set_in_state" 75 '
---- MODULE M024a ----
EXTENDS Integers
VARIABLE x
Init == x = Int
Next == UNCHANGED x
====' 'INIT Init
NEXT Next'

run_case "024_inf_set_in_tuple_state" 75 '
---- MODULE M024b ----
EXTENDS Integers
VARIABLE x
Init == x = <<Int>>
Next == UNCHANGED x
====' 'INIT Init
NEXT Next'

# ---------------------------------------------------------------------------
# irontla-019 / 020 / 021 / 036 / 039 (#586 / #587 / #588 / #669 / #672)
# ---------------------------------------------------------------------------
run_case "019_labelled_box_in_liveness" 12 '
---- MODULE M019 ----
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == L:: [](x < 2)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "020_subset_action_bound" 0 '
---- MODULE M020 ----
VARIABLE x
Init == x = {}
Next == \E s \in SUBSET (1..4) : x'\'' = s /\ s = {1, 2}
====' 'INIT Init
NEXT Next'

run_case "021_unchanged_let" 0 '
---- MODULE M021 ----
VARIABLE x
Init == x = 0
Next == UNCHANGED (LET y == x IN y)
====' 'INIT Init
NEXT Next'

run_case "036_lazy_inf_cross_rec_func" 0 '
---- MODULE M036 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == UNCHANGED x
Inv1 == <<1, 2>> \in (Int \X Int)
Inv2 == [a |-> 1] \in [a : Int]
Inv3 == [i \in {1} |-> 2] \in [{1} -> Int]
Inv4 == [p \in ({} \X Int) |-> 1] = <<>>
====' 'INIT Init
NEXT Next
INVARIANT Inv1 Inv2 Inv3 Inv4'

run_case "039_labelled_let_op" 0 '
---- MODULE M039 ----
VARIABLE x
Init == x = 0
Next == UNCHANGED x
Inv == LET P == TRUE IN L:: P
====' 'INIT Init
NEXT Next
INVARIANT Inv'

# ---------------------------------------------------------------------------
# irontla-025 / 034 / 038 (#658 / #667 / #671): Stuttering & fairness errors
# ---------------------------------------------------------------------------
run_case "025_single_state_stuttering" 13 '
---- MODULE M025 ----
VARIABLE x
Init == x = 0
Next == x = 0 /\ x'\'' = 1
Spec == Init /\ [][Next]_x
Prop == <>(x = 1)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "034_fairness_err_propagated" 75 '
---- MODULE M034 ----
EXTENDS Sequences
VARIABLE x
Init == x = 0
Next == x'\'' = x
A == x'\'' = x /\ <<>>[1] = 1
Spec == Init /\ [][Next]_x /\ WF_x(A)
Prop == []<>(x = 1)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "038_fairness_unassigned_err" 75 '
---- MODULE M038 ----
VARIABLE x, y
Init == x = 0 /\ y = 0
Next == x'\'' = x /\ y'\'' = y
A == x'\'' = x
Spec == Init /\ [][Next]_<<x, y>> /\ WF_<<x, y>>(A)
Prop == []<>(x = 1)
====' 'SPECIFICATION Spec
PROPERTY Prop'

# ---------------------------------------------------------------------------
# irontla-040 (#692): Unneeded state predicates in nested temporal properties
# ---------------------------------------------------------------------------
run_case "040_box_p_leadsto_err" 0 '
---- MODULE M040a ----
EXTENDS Integers, Sequences
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
P == Head(<<>>) = x
Prop == [](x > 5) ~> P
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "040_box_p_imp_dia_err" 0 '
---- MODULE M040b ----
EXTENDS Integers, Sequences
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
P == Head(<<>>) = x
Prop == [](x > 5) => <>P
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "040_lt_lt_always_true_rhs" 0 '
---- MODULE M040c ----
EXTENDS Integers, Sequences
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
P == Head(<<>>) = x
Q == x >= 0
Prop == ((x = 1) ~> P) ~> Q
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "040_box_imp_lt" 0 '
---- MODULE M040d ----
EXTENDS Integers, Sequences
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
P == Head(<<>>) = x
Q == x >= 0
Prop == [](P => <>FALSE) ~> Q
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "040_box_true_leadsto_err" 75 '
---- MODULE M040e ----
EXTENDS Integers, Sequences
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
P == Head(<<>>) = x
Prop == [](x >= 0) ~> P
====' 'SPECIFICATION Spec
PROPERTY Prop'

# ---------------------------------------------------------------------------
# v1.1.1 additions: remaining model-checker-hardening variants
# ---------------------------------------------------------------------------
run_case "002_v9_quant_state_box" 13 '
---- MODULE M002v9 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == \A q \in {1} : x = q /\ [](x < 9)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "002_v10_if_state_box" 12 '
---- MODULE M002v10 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == IF TRUE THEN x = 1 /\ [](x < 9) ELSE TRUE
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "013_v5_leadsto_rhs_err" 75 '
---- MODULE M013v5 ----
EXTENDS Integers, Sequences
VARIABLE x
Init == x = 0
Next == x < 3 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Inv == x < 2
Prop == (x = 0) ~> (<<1>>[x + 1] = 2)
====' 'SPECIFICATION Spec
INVARIANT Inv
PROPERTY Prop'

run_case "023_v12_union_inf_incomp" 75 '
---- MODULE M023v12 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == UNCHANGED x
Spec == Init /\ [][Next]_x
Inv == 1 \in UNION {Int, {1}}
====' 'SPECIFICATION Spec
INVARIANT Inv'

run_case "026_v9_if_false_false" 12 '
---- MODULE M026v9 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == IF FALSE THEN <>FALSE ELSE FALSE
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "026_v12_labelled_box" 12 '
---- MODULE M026v12 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == L :: [](x = 0)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "028_v2_call_false" 151 '
---- MODULE M028v2 ----
EXTENDS Integers
VARIABLE x
F(v) == FALSE
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == F(x)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "028_v4_call_false_conj" 151 '
---- MODULE M028v4 ----
EXTENDS Integers
VARIABLE x
F(v) == FALSE
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == F(x) /\ [](x < 9)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "028_v5_lbl_box_false" 12 '
---- MODULE M028v5 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == L :: ([](x >= 0) /\ FALSE)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "034_v6_ea_act_err" 75 '
---- MODULE M034v6 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == <>[][<<1>>[2] = 1]_x
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "034_v7_ea_act_err_step" 75 '
---- MODULE M034v7 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == <>[][x'\'' = <<1>>[x + 1]]_x
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "034_v8_ea_act_sub_err" 75 '
---- MODULE M034v8 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == <>[][x'\'' = x]_(<<1>>[2])
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "034_v9_ae_act_err" 75 '
---- MODULE M034v9 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == []<><<<<1>>[2] = 1>>_x
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "034_v10_ae_act_err_step" 75 '
---- MODULE M034v10 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == []<><<x'\'' = <<1>>[x + 1]>>_x
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "034_v13_wf_act_err" 75 '
---- MODULE M034v13 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x /\ WF_x(<<1>>[2] = 1 /\ x'\'' = x + 1)
Prop == <>(x = 0)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "037_cup" 75 '
---- MODULE M037cup ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Inv == x \in {x} \cup {<<1>>[2]}
====' 'SPECIFICATION Spec
INVARIANT Inv'

run_case "037_diff" 75 '
---- MODULE M037diff ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Inv == x \notin {5} \ {<<1>>[2]}
====' 'SPECIFICATION Spec
INVARIANT Inv'

run_case "037_cap" 75 '
---- MODULE M037cap ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Inv == x \notin {5} \cap {<<1>>[2]}
====' 'SPECIFICATION Spec
INVARIANT Inv'

run_case "037_union" 75 '
---- MODULE M037union ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Inv == x \in UNION {{x}, {<<1>>[2]}}
====' 'SPECIFICATION Spec
INVARIANT Inv'

run_case "037_subset" 75 '
---- MODULE M037subset ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Inv == {} \in SUBSET {<<1>>[2]}
====' 'SPECIFICATION Spec
INVARIANT Inv'

run_case "037_cross" 75 '
---- MODULE M037cross ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Inv == <<9, 1>> \notin {1} \X {<<1>>[2]}
====' 'SPECIFICATION Spec
INVARIANT Inv'

run_case "037_recset" 75 '
---- MODULE M037recset ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Inv == [a |-> 9, b |-> 1] \notin [a : {1}, b : {<<1>>[2]}]
====' 'SPECIFICATION Spec
INVARIANT Inv'

run_case "037_funcset" 75 '
---- MODULE M037funcset ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Inv == <<>> \notin [{1} -> {<<1>>[2]}]
====' 'SPECIFICATION Spec
INVARIANT Inv'

run_case "041_assume_nonconst" 150 '
---- MODULE M041a ----
EXTENDS Integers
VARIABLE x
ASSUME TRUE \/ x = 0
Init == x = 0
Next == UNCHANGED x
Spec == Init /\ [][Next]_x
====' 'SPECIFICATION Spec'

run_case "041_assume_unused_param" 0 '
---- MODULE M041b ----
EXTENDS Integers
VARIABLE x
A(v) == TRUE
ASSUME A(x)
Init == x = 0
Next == UNCHANGED x
Spec == Init /\ [][Next]_x
====' 'SPECIFICATION Spec'

run_case "042_unassigned_subscript" 75 '
---- MODULE M042 ----
EXTENDS Integers
VARIABLES x, y
Init == x = 0 /\ y = 0
Next == x < 2 /\ x'\'' = x + 1 /\ UNCHANGED y
Spec == Init /\ [][Next]_<<x, y>>
Prop == SF_<<x, y>>(x < 2 /\ x'\'' = x + 1)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "043_unneeded_fairness" 0 '
---- MODULE M043 ----
EXTENDS Integers, Sequences
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x /\ WF_x(<<1>>[x + 1] = 1 /\ x'\'' = x + 1)
Prop == [](x >= 0)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "044_incomp_unneeded" 0 '
---- MODULE M044 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == UNCHANGED x
Spec == Init /\ [][Next]_x
Inv == 1 \in {1} \cup UNION {Int, {1}}
====' 'SPECIFICATION Spec
INVARIANT Inv'

run_case "045_except_lazy" 0 '
---- MODULE M045 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == UNCHANGED x
Spec == Init /\ [][Next]_x
Inv == <<1, [a |-> [i \in {1} |-> i], b |-> 0]>>[1] = 1 /\ [[i \in {1} |-> i] EXCEPT ![1] = 2][1] = 2
====' 'SPECIFICATION Spec
INVARIANT Inv'

run_case "046_primed_op_in" 0 '
---- MODULE M046 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
P == x
Next == P'\'' \in {1}
Spec == Init /\ [][Next]_x
Inv == x \in {0, 1}
====' 'SPECIFICATION Spec
INVARIANT Inv'

run_case "005_v15_dia_or_dia" 13 '
---- MODULE M005v15 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == <>(x = 1) \/ <>(x = 7)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "005_v16_box_or_dia" 13 '
---- MODULE M005v16 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == [](x < 2) \/ <>(x = 7)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "005_v17_ae_imp_dia" 0 '
---- MODULE M005v17 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == []<>(x = 2) => <>(x = 1)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "005_v18_ea_ae_leadsto" 13 '
---- MODULE M005v18 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == <>[]<>(x = 2) ~> (x = 1)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "005_v19_exists_box" 12 '
---- MODULE M005v19 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == \E q \in {1, 2} : [](x < q)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "005_v20_box_wf_implies" 0 '
---- MODULE M005v20 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == []WF_x(x'\'' = x + 1) => <>(x = 2)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "010_v6_act_quant_guard" 0 '
---- MODULE M010v6 ----
EXTENDS Integers, Sequences
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1 /\ \E i \in {0, 1} : (i = 0 \/ <<1>>[2] = i)
Spec == Init /\ [][Next]_x
====' 'SPECIFICATION Spec'

run_case "010_v7_init_quant_short_circuit" 0 '
---- MODULE M010v7 ----
EXTENDS Integers, Sequences
VARIABLE x
Init == x = 0 /\ (\E i \in {1, 2} : <<1>>[i] = 1)
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
====' 'SPECIFICATION Spec'

run_case "016_v11_hoisted_exists_bad_bound" 75 '
---- MODULE M016v11 ----
EXTENDS Integers, Sequences
VARIABLE x
Init == x = 0
Next == (x < 2 /\ x'\'' = x + 1) \/ (\E a \in {}, b \in <<1>>[2] : x'\'' = a)
Spec == Init /\ [][Next]_x
====' 'SPECIFICATION Spec'

run_case "020_v9_exists_subset_stream" 0 '
---- MODULE M020v9 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x'\'' = 0
Spec == Init /\ [][Next]_x
Inv == \E s \in SUBSET (1..24) : s = {}
====' 'SPECIFICATION Spec
INVARIANT Inv'

run_case "021_v6_unchanged_let" 75 '
---- MODULE M021v6 ----
EXTENDS Integers
VARIABLE x
V(a) == LET b == a IN <<b>>
Init == x = 0
Next == UNCHANGED V(x) /\ x'\'' = x
Spec == Init /\ [][Next]_x
====' 'SPECIFICATION Spec'

run_case "030_v4_domain_bad_func_aot" 75 '
---- MODULE M030v4 ----
EXTENDS Integers, Sequences
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Inv == 1 \in DOMAIN [y \in {1} |-> <<1>>[2]]
====' 'SPECIFICATION Spec
INVARIANT Inv'

run_case "030_v14_record_domain_bad_func_aot" 75 '
---- MODULE M030v14 ----
EXTENDS Integers, Sequences
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Inv == [a |-> DOMAIN [i \in {1} |-> <<1>>[2]], b |-> 5].b = 5
====' 'SPECIFICATION Spec
INVARIANT Inv'

run_case "030_v16_card_nested_lazy_func" 75 '
---- MODULE M030v16 ----
EXTENDS Integers, Sequences, FiniteSets
VARIABLE x
F == [i \in {1} |-> <<1>>[2]]
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Inv == Cardinality({{<<F>>}}) = 1
====' 'SPECIFICATION Spec
INVARIANT Inv'

run_case "031_v10_act_let_short_circuit" 75 '
---- MODULE M031v10 ----
EXTENDS Integers, Sequences
VARIABLE x
Init == x = 0
Next == x < 2 /\ (LET g == x < 5 \/ <<1>>[2] = 1 IN g) /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
====' 'SPECIFICATION Spec'

run_case "036_v4_undef_isfiniteset" 150 '
---- MODULE M036v4 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Inv == IsFiniteSet({} \X Int)
====' 'SPECIFICATION Spec
INVARIANT Inv'

run_case "040_v11_ea_leadsto_rhs_err" 75 '
---- MODULE M040v11 ----
EXTENDS Integers, Sequences
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == (<>[](x = 7)) ~> (Head(<<>>) = x)
====' 'SPECIFICATION Spec
PROPERTY Prop'

# Additional FuzzTLA cross-suite parity tests (v1.2.0)
run_case "tlc_014_double_not_box" 0 '
---- MODULE MTlc014 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == (x < 3 /\ x'\'' = x + 1) \/ UNCHANGED x
Spec == Init /\ [][Next]_x
Prop == [](~(~([](x >= 0))))
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "tlc_029_v2_choose_no_witness" 75 '
---- MODULE MTlc029v2 ----
EXTENDS Integers
VARIABLES x, b
Init == x = 0 /\ b = FALSE
Next == x'\'' = (CHOOSE k \in {1} : FALSE) /\ b'\'' = b
Spec == Init /\ [][Next]_<<x, b>>
====' 'SPECIFICATION Spec'

run_case "tlc_029_v2_choose_no_witness_aot" 75 '
---- MODULE MTlc029v2Aot ----
EXTENDS Integers
VARIABLES x, b
Init == x = 0 /\ b = FALSE
Next == x'\'' = (CHOOSE k \in {1} : FALSE) /\ b'\'' = b
Spec == Init /\ [][Next]_<<x, b>>
====' 'SPECIFICATION Spec' --aot-cpu

run_case "everystate_003_dia_not_dia" 0 '
---- MODULE MEv003 ----
VARIABLE b
Init == b \in {TRUE, FALSE}
Next == b'\'' = FALSE
Spec == Init /\ [][Next]_b
Prop == <>~<>(<<CASE b -> FALSE>>_b)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "manyan_010_let_temporal" 13 '
---- MODULE MM010 ----
EXTENDS Naturals
VARIABLE x
Init == x = 0
Next == x < 3 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
P == [](LET c == 1 IN <>(x = 3))
====' 'SPECIFICATION Spec
PROPERTY P'

run_case "manyan_017_v6_box_imp_box_err" 0 '
---- MODULE MM017v6 ----
EXTENDS Integers, Sequences
VARIABLES x, b
Init == x = 0 /\ b = FALSE
Next == x < 2 /\ x'\'' = x + 1 /\ b'\'' = FALSE
Spec == Init /\ [][Next]_<<x, b>>
Prop == []b => [](Head(<<>>) = x)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "manyan_020_v9_nat_to_empty" 0 '
---- MODULE MM020v9 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x'\'' = IF \A f \in [Nat -> {}] : FALSE THEN 1 ELSE 2
Spec == Init /\ [][Next]_x
====' 'SPECIFICATION Spec'

run_case "manyan_043_v6_inv_nat_to_empty" 0 '
---- MODULE MM043v6 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Inv == \A f \in [Nat -> {}] : FALSE
====' 'SPECIFICATION Spec
INVARIANT Inv'

run_case "tlx_008_enabled_prime" 12 '
---- MODULE MTlx008 ----
VARIABLES b, c
Init == b = FALSE /\ c = FALSE
Next == b = FALSE /\ b'\'' = TRUE /\ c'\'' = (ENABLED b)'\''
Inv == c = FALSE
====' 'INIT Init
NEXT Next
INVARIANT Inv'

run_case "tlx_009_isfiniteset_inf_funcs" 0 '
---- MODULE MTlx009 ----
EXTENDS Integers, FiniteSets
VARIABLE x
Init == x = {IsFiniteSet({[i \in Int |-> 1], [i \in {1} |-> 1]})}
Next == x'\'' = {IsFiniteSet({[i \in Int |-> 1], [i \in Int |-> 2]})}
====' 'INIT Init
NEXT Next'

run_case "ttla_008_empty_forall_prop" 77 '
---- MODULE MTtla008 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == \A q \in {} : x > 5
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "ttla_014_v2_box_not_dia" 12 '
---- MODULE MTtla014v2 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x'\'' = <<1, 2>>[x + 1]
Spec == Init /\ [][Next]_x
Prop == []~<>(x >= 1)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "warpspec_007_v3_box_not_dia_before_err" 12 '
---- MODULE MW007v3 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 3 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == [](~<>(x = 0))
Inv == IF x = 2 THEN <<1>>[2] = 1 ELSE TRUE
====' 'SPECIFICATION Spec
PROPERTY Prop
INVARIANT Inv'

# ---------------------------------------------------------------------------
# v1.2.1 regressions: LTL tableau lasso trace, ~> ordering, non-const LET,
# missing RECURSIVE, labeled pre-checks, Pick/Quant/If const-false, GPU CHOOSE
# ---------------------------------------------------------------------------
run_case "tableau_lasso_trace" 13 '
---- MODULE MLassoTrace ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x'\'' = (x + 1) % 3
Spec == Init /\ [][Next]_x
Prop == <>(x = 99)
====' 'SPECIFICATION Spec
PROPERTY Prop'
if grep -q "Back to state" "$TMP_DIR/tableau_lasso_trace/out.log"; then
  echo "  [PASS] tableau_lasso_trace_output (Back to state present)"
  PASS=$((PASS + 1))
else
  echo "  [FAIL] tableau_lasso_trace_output: missing Back to state"
  FAIL=$((FAIL + 1))
fi

run_case "tlx_028_leadsto_let_atom" 0 '
---- MODULE MTlx028 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x'\'' = 1 - x
Spec == Init /\ [][Next]_x /\ WF_x(Next)
P == x = 0
Q == x = 1
Prop == LET y == Q IN (<>P ~> y) ~> y
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "manyan_016_v6_dia_false_and_box_err" 13 '
---- MODULE MManyan016v6 ----
EXTENDS Integers, Sequences
VARIABLE x
Init == x = 0
Next == x < 10 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == <>(FALSE /\ [](Head(<<>>) = x))
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "manyan_023_v3_missing_recursive" 150 '
---- MODULE MManyan023v3 ----
EXTENDS Integers
VARIABLE x
F(n) == IF n = 0 THEN 0 ELSE F(n - 1)
Init == x = F(2)
Next == UNCHANGED x
====' 'INIT Init
NEXT Next'

run_case "everystate_008_v8_labeled_init_prop" 13 '
---- MODULE MEverystate008v8 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == lbl :: (x = 1)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "everystate_013_v3_labeled_let_false" 13 '
---- MODULE MEverystate013v3 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == lbl :: (LET y == x IN FALSE)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "everystate_013_v4_labeled_never_false" 13 '
---- MODULE MEverystate013v4 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Never(v) == FALSE
Prop == lbl :: Never(x)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "everystate_013_v7_labeled_literal_false" 151 '
---- MODULE MEverystate013v7 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == lbl :: FALSE
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "everystate_019_call_temporal" 13 '
---- MODULE MEverystate019 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Wrap(p) == <>p
Prop == Wrap(x = 5)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "tla_rs_024_v6_param_let_false" 151 '
---- MODULE MTlaRs024v6 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == LET N(v) == FALSE IN N(x)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "tlx_011_pick_param_false" 151 '
---- MODULE MTlx011 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Pick(a, b) == b
Prop == Pick(x, FALSE)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "ttla_016_labeled_tautology" 77 '
---- MODULE MTtla016 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == lbl :: (\A q \in {} : <>(x > 5))
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "warpspec_018_v8_labeled_box_and_false" 12 '
---- MODULE MWarpspec018v8 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == lbl :: ([](x >= 0) /\ FALSE)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "const_false_empty_exists_if" 12 '
---- MODULE MConstFalseExIf ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == [](IF 1 = 1 THEN (\E q \in {} : x > 0) ELSE TRUE)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "const_false_nonempty_forall" 151 '
---- MODULE MConstFalseForall ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == \A q \in {1, 2} : (x >= 0 /\ FALSE)
====' 'SPECIFICATION Spec
PROPERTY Prop'

# ---------------------------------------------------------------------------
# v1.3.0 regressions: eval depth 2048, 1024-state tableau + canonical 0-arg ops,
# signed checker_ast_has_dia, @g_ltl_must_eval IF conds, SANY temporal arith &
# label-in-EXCEPT, labeled op FALSE vs direct labeled FALSE, QUANT dom err
# ---------------------------------------------------------------------------
run_case "tlc_performance_001_deep_fold" 0 '
---- MODULE MTlcPerf001 ----
EXTENDS Integers, Sequences
RECURSIVE Fold(_, _, _)
Fold(Op(_, _), acc, seq) ==
    IF seq = <<>> THEN acc
    ELSE Fold(Op, Op(acc, Head(seq)), Tail(seq))
VARIABLE x
Init == x = 0
Next == UNCHANGED x
Keep(a, b) == [field2 |-> a]["field2"]
Inv == Fold(Keep, [field1 |-> x], [i \in 1..220 |-> ""]).field1 >= x
Spec == Init /\ [][Next]_x
====' 'SPECIFICATION Spec
INVARIANT Inv'

run_case "tlc_performance_003_nested_ltl" 0 '
---- MODULE MTlcPerf003 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == (x < 5 /\ x'\'' = x + 1) \/ UNCHANGED x
Spec == Init /\ [][Next]_x
P == x >= 0
G == []P \/ (P /\ <>~P)
NotG == <>~P /\ (~P \/ []P)
R == []G \/ [][]G \/ (G /\ <>NotG)
Prop == <>R
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "tlx_028_repro_quant_leadsto" 0 '
---- MODULE MTlx028Repro ----
EXTENDS Integers, Sequences
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
P == Head(<<>>) = x
Q == x >= 0
Prop == (\A q \in {1, 2, 3} : <>P ~> Q) ~> Q
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "manyan_010_v7_neg_let_dia" 12 '
---- MODULE MManyan010v7 ----
EXTENDS Naturals
VARIABLE x
Q == <>(x = 3)
Init == x = 0
Next == x < 3 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
P == ~(LET c == 1 IN <>(x = 3))
====' 'SPECIFICATION Spec
PROPERTY P'

run_case "manyan_030_v2_safety_or_false" 12 '
---- MODULE MManyan030v2 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 3 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == (x = 1 /\ [](x = 0 \/ <<1>>[x] = 1)) \/ FALSE
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "manyan_038_v9_labeled_op_false" 151 '
---- MODULE MManyan038v9 ----
EXTENDS Integers
VARIABLE x
P == L :: FALSE
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == [](x >= 0) /\ P
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "irontla_028_v11_direct_lbl_false" 13 '
---- MODULE MIrontla028v11 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == [](x < 9) /\ L :: FALSE
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "warpspec_008_if_cond_mod0" 75 '
---- MODULE MWarpspec008 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x'\'' = x
Spec == Init /\ [][Next]_x
Prop == (IF 1 = x % x THEN <>FALSE ELSE FALSE) ~> FALSE
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "sany_001_temp_arith" 150 '
---- MODULE MSany001 ----
EXTENDS Integers
VARIABLE exprValue
Init == exprValue = ((<>TRUE) % 1)
Next == UNCHANGED exprValue
====' 'INIT Init
NEXT Next'

run_case "sany_002_label_in_except" 150 '
---- MODULE MSany002 ----
VARIABLE x
Init == x = [[a |-> 0] EXCEPT !["a"] = (inside :: 1)]
Next == UNCHANGED x
====' 'INIT Init
NEXT Next'

run_case "tlc_030_prop_quant_dom_err" 75 '
---- MODULE MTlc030 ----
EXTENDS Integers, Sequences
VARIABLE x
Init == x \in {}
Next == x'\'' = x
Spec == Init /\ [][Next]_x
Prop == \A q \in Head(<<>>) : q = 0
====' 'SPECIFICATION Spec
PROPERTY Prop'

if [ "$(uname -s)" = "Darwin" ] && { [ -f /opt/homebrew/lib/libMoltenVK.dylib ] || [ -f /opt/homebrew/lib/libvulkan.dylib ] || [ -f /usr/local/lib/libMoltenVK.dylib ]; }; then
  gdir="$TMP_DIR/gpu_choose_err"
  mkdir -p "$gdir"
  cat > "$gdir/GpuChooseErr.tla" <<'GEOF'
---- MODULE GpuChooseErr ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x' = (CHOOSE y \in {1, 2} : y > 5)
Inv == x >= 0
====
GEOF
  cat > "$gdir/GpuChooseErr.cfg" <<'GEOF'
INIT Init
NEXT Next
INVARIANT Inv
GEOF
  set +e
  "$BIN" --gpu -workers 1 -deadlock -config "$gdir/GpuChooseErr.cfg" "$gdir/GpuChooseErr.tla" > "$gdir/out.log" 2>&1
  grc=$?
  set -e
  if [ "$grc" -eq 75 ]; then
    echo "  [PASS] gpu_choose_err (exit=$grc)"
    PASS=$((PASS + 1))
  else
    echo "  [FAIL] gpu_choose_err: expected exit 75, got $grc"
    cat "$gdir/out.log"
    FAIL=$((FAIL + 1))
  fi

  cat > "$gdir/GpuDiv0.tla" <<'GEOF'
---- MODULE GpuDiv0 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x' = 1 \div x
Inv == x >= 0
====
GEOF
  cat > "$gdir/GpuDiv0.cfg" <<'GEOF'
INIT Init
NEXT Next
INVARIANT Inv
GEOF
  set +e
  "$BIN" --gpu -workers 1 -deadlock -config "$gdir/GpuDiv0.cfg" "$gdir/GpuDiv0.tla" > "$gdir/div0.log" 2>&1
  drc=$?
  set -e
  if [ "$drc" -eq 75 ]; then
    echo "  [PASS] gpu_div0_err (exit=$drc)"
    PASS=$((PASS + 1))
  else
    echo "  [FAIL] gpu_div0_err: expected exit 75, got $drc"
    cat "$gdir/div0.log"
    FAIL=$((FAIL + 1))
  fi

  cat > "$gdir/GpuMod0.tla" <<'GEOF'
---- MODULE GpuMod0 ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x' = 1 % x
Inv == x >= 0
====
GEOF
  cat > "$gdir/GpuMod0.cfg" <<'GEOF'
INIT Init
NEXT Next
INVARIANT Inv
GEOF
  set +e
  "$BIN" --gpu -workers 1 -deadlock -config "$gdir/GpuMod0.cfg" "$gdir/GpuMod0.tla" > "$gdir/mod0.log" 2>&1
  mrc=$?
  set -e
  if [ "$mrc" -eq 75 ]; then
    echo "  [PASS] gpu_mod0_err (exit=$mrc)"
    PASS=$((PASS + 1))
  else
    echo "  [FAIL] gpu_mod0_err: expected exit 75, got $mrc"
    cat "$gdir/mod0.log"
    FAIL=$((FAIL + 1))
  fi

  cat > "$gdir/GpuRace.tla" <<'GEOF'
---- MODULE GpuRace ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x' = (x + 1) % 4
Inv == x < 4
====
GEOF
  cat > "$gdir/GpuRace.cfg" <<'GEOF'
INIT Init
NEXT Next
INVARIANT Inv
GEOF
  race_pids=""
  race_ok=1
  for ri in 1 2 3 4; do
    "$BIN" --gpu -workers 1 -config "$gdir/GpuRace.cfg" "$gdir/GpuRace.tla" > "$gdir/race_$ri.log" 2>&1 &
    race_pids="$race_pids $!"
  done
  for rp in $race_pids; do
    wait "$rp" || race_ok=0
  done
  if [ "$race_ok" -eq 1 ]; then
    echo "  [PASS] gpu_concurrent_4way (exit=0)"
    PASS=$((PASS + 1))
  else
    echo "  [FAIL] gpu_concurrent_4way"
    cat "$gdir"/race_*.log
    FAIL=$((FAIL + 1))
  fi
fi

# v1.4.0 regressions
run_case "manyan_009_box_sf" 75 '
---- MODULE MBoxSf ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x'\'' = (x + 1) % 3
Spec == Init /\ [][Next]_x
Prop == []SF_x(x'\'' = (x + 1) % 3)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "manyan_015_leadsto_prime_rhs" 75 '
---- MODULE MLtPrime ----
VARIABLE x
Init == x \in BOOLEAN
Next == x'\'' \in BOOLEAN
Spec == Init /\ [][Next]_x
OpU(P(_)) == P(1) /\ FALSE
L(p) == x
Prop == OpU(L) ~> []<><<x'\'' # x>>_x
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "tla_rs_008_sf_subscript_err" 75 '
---- MODULE MSfSubErr ----
EXTENDS Integers, Sequences
VARIABLE x
Init == x = 0
Next == x'\'' = (x + 1) % 3
Spec == Init /\ [][Next]_x
Prop == SF_(<<10, 20>>[x + 3])(FALSE)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "tlx_030_unused_overflow_lit" 75 '
---- MODULE MLitOvf ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x'\'' = (x + 1) % 3
Spec == Init /\ [][Next]_x
Big == 2147483648
Inv == FALSE
====' 'SPECIFICATION Spec
INVARIANT Inv'

run_case "manyan_038_const_expr_conj_prop" 13 '
---- MODULE MConstConj ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x'\'' = (x + 1) % 3
Spec == Init /\ [][Next]_x
Prop == 1 < 1 /\ [](x >= 0)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "everystate_002_true_leadsto_box_lt" 0 '
---- MODULE MTrueLt ----
EXTENDS Integers, Sequences
VARIABLES x, b
Init == x = 0 /\ b = FALSE
Next == x'\'' = (x + 1) % 3 /\ b'\'' = FALSE
Spec == Init /\ [][Next]_<<x, b>>
Prop == TRUE ~> ([]b ~> (Head(<<>>) = x))
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "tla_rs_011_box_imp_dia_err" 75 '
---- MODULE MBoxImpDiaErr ----
EXTENDS Integers, Sequences
VARIABLES x, b
Init == x = 0 /\ b = FALSE
Next == x'\'' = (x + 1) % 3 /\ b'\'' = FALSE
Spec == Init /\ [][Next]_<<x, b>>
Prop == [](b => <>(<<TRUE>>[x + 2] = TRUE))
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "ttla_005_dia_lt_false_before_inv" 75 '
---- MODULE MDiaLtErr ----
EXTENDS Integers, Sequences
VARIABLE x
Init == x \in {0, 10}
Next == x'\'' = (x + 1) % 3
Spec == Init /\ [][Next]_x
Inv == x # 1
P == <<1>>[x] = 1
Prop == <>(P ~> FALSE)
====' 'SPECIFICATION Spec
INVARIANT Inv
PROPERTY Prop'

run_case "tla_rs_006_if_else_dia_err" 75 '
---- MODULE MIfElseDiaErr ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x'\'' = (x + 1) % 3
Spec == Init /\ [][Next]_x
Prop == IF x = 0 THEN <>(x = 2) ELSE <>(<<TRUE>>[x] = TRUE)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "tlc_016_instance_functions" 150 '
---- MODULE MInstFn ----
EXTENDS Naturals
F == INSTANCE Functions
VARIABLE x
Init == x = 0
Next == x'\'' = (IF F!IsInjective([b \in {TRUE, FALSE} |-> FALSE]) THEN <<1>> ELSE <<2>>)[1]
Spec == Init /\ [][Next]_x
====' 'SPECIFICATION Spec'

# v1.5.0 regressions
run_case "everystate_012_op_unused_state_arg" 0 '
---- MODULE MUnusedStateArg ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x'\'' = (x + 1) % 3
Spec == Init /\ [][Next]_x
Op(P(_)) == FALSE
L(p) == x
Prop == Op(L) ~> []<><<x'\'' # x>>_x
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "manyan_038_named_const_conj" 151 '
---- MODULE MNamedConstConj ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x'\'' = (x + 1) % 3
Spec == Init /\ [][Next]_x
Never == 1 < 1
Prop == Never /\ [](x >= 0)
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "tlx_028_dia_p_leadsto_true" 0 '
---- MODULE MDiaPLtTrue ----
EXTENDS Integers, Sequences
VARIABLE x
Init == x = 0
Next == x'\'' = (x + 1) % 3
Spec == Init /\ [][Next]_x
P == Head(<<>>) = x
Q == x >= 0
Prop == <>P ~> Q
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "ttla_027_ae_after_inv" 12 '
---- MODULE MAeAfterInv ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Inv == x < 2
Prop == []<>(<<1>>[x + 1] = 2)
====' 'SPECIFICATION Spec
INVARIANT Inv
PROPERTY Prop'

run_case "ttla_005_lt_false_lt_false" 75 '
---- MODULE MLtFalseLtFalse ----
EXTENDS Integers, Sequences
VARIABLE x
Init == x \in {0, 10}
Next == x'\'' = (x + 1) % 3
Spec == Init /\ [][Next]_x
Inv == x # 1
P == <<1>>[x] = 1
Prop == (P ~> FALSE) ~> FALSE
====' 'SPECIFICATION Spec
INVARIANT Inv
PROPERTY Prop'

run_case "warpspec_010_colon_gt_no_tlc" 150 '
---- MODULE MColonGtNoTlc ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x'\'' = x
Inv == {(1 :> 1)} = {}
====' 'INIT Init
NEXT Next
INVARIANT Inv'

if [ "$(uname -s)" = "Darwin" ] && { [ -f /opt/homebrew/lib/libMoltenVK.dylib ] || [ -f /opt/homebrew/lib/libvulkan.dylib ] || [ -f /usr/local/lib/libMoltenVK.dylib ]; }; then
  gdir2="$TMP_DIR/gpu_v150"
  mkdir -p "$gdir2"
  cat > "$gdir2/GpuAssumeFalse.tla" <<'GEOF'
---- MODULE GpuAssumeFalse ----
EXTENDS Integers
ASSUME 1 = 2
VARIABLE x
Init == x = 0
Next == x' = (x + 1) % 3
Inv == x < 3
====
GEOF
  cat > "$gdir2/GpuAssumeFalse.cfg" <<'GEOF'
INIT Init
NEXT Next
INVARIANT Inv
GEOF
  set +e
  "$BIN" --gpu -workers 1 -config "$gdir2/GpuAssumeFalse.cfg" "$gdir2/GpuAssumeFalse.tla" > "$gdir2/assume.log" 2>&1
  arc=$?
  set -e
  if [ "$arc" -eq 10 ]; then
    echo "  [PASS] gpu_assume_false (exit=$arc)"
    PASS=$((PASS + 1))
  else
    echo "  [FAIL] gpu_assume_false: expected exit 10, got $arc"
    cat "$gdir2/assume.log"
    FAIL=$((FAIL + 1))
  fi

  cat > "$gdir2/GpuLazyLetHead.tla" <<'GEOF'
---- MODULE GpuLazyLetHead ----
EXTENDS Naturals, Sequences
VARIABLE q
Init == q = <<>>
Next ==
  \/ (Len(q) < 2 /\ q' = Append(q, 1))
  \/ (LET r == Head(q) IN Len(q) > 0 /\ r = 1 /\ q' = Tail(q))
Inv == Len(q) <= 2
====
GEOF
  cat > "$gdir2/GpuLazyLetHead.cfg" <<'GEOF'
INIT Init
NEXT Next
INVARIANT Inv
GEOF
  set +e
  "$BIN" --gpu -workers 1 -config "$gdir2/GpuLazyLetHead.cfg" "$gdir2/GpuLazyLetHead.tla" > "$gdir2/lazylet.log" 2>&1
  lrc=$?
  set -e
  if [ "$lrc" -eq 0 ] && grep -Fq "3 distinct states found" "$gdir2/lazylet.log"; then
    echo "  [PASS] gpu_lazy_let_head (exit=$lrc)"
    PASS=$((PASS + 1))
  else
    echo "  [FAIL] gpu_lazy_let_head: expected exit 0 and 3 distinct states, got $lrc"
    cat "$gdir2/lazylet.log"
    FAIL=$((FAIL + 1))
  fi
fi

# v1.6.0 regression suite: GPU MLIR guards, interval streaming, temporal const-level, AOT parity
v16dir="$TMP_DIR/v16_regressions"
mkdir -p "$v16dir"

# 1. GPU --gpu-report on deep recursive operator + tuple bound (must exit 1 cleanly, no crash)
cat > "$v16dir/GpuRecFold.tla" <<'GEOF'
---- MODULE GpuRecFold ----
EXTENDS Integers
RECURSIVE Fact(_)
Fact(n) == IF n <= 0 THEN 1 ELSE n + Fact(n - 1)
VARIABLE x
Init == x \in 0..2
Next == \E <<a, b>> \in {<<0, 1>>} : x' = Fact(a + 35 + b) % 3
Inv == x >= 0
====
GEOF
cat > "$v16dir/GpuRecFold.cfg" <<'GEOF'
INIT Init
NEXT Next
INVARIANT Inv
GEOF
set +e
"$BIN" --gpu-report --no-aot -config "$v16dir/GpuRecFold.cfg" "$v16dir/GpuRecFold.tla" > "$v16dir/gpurec.log" 2>&1
grrc=$?
set -e
if [ "$grrc" -eq 1 ]; then
  echo "  [PASS] v16_gpu_report_rec_fold (exit=$grrc)"
  PASS=$((PASS + 1))
else
  echo "  [FAIL] v16_gpu_report_rec_fold: expected exit 1, got $grrc"
  cat "$v16dir/gpurec.log"
  FAIL=$((FAIL + 1))
fi

# 2. Interpreter large finite VAL_INTERVAL streaming (CHOOSE + early-exit \A)
cat > "$v16dir/IntervalStream.tla" <<'GEOF'
---- MODULE IntervalStream ----
EXTENDS Integers
VARIABLE x
Init == x = CHOOSE y \in 0..1000000000 : y = 5
Next == UNCHANGED x
Inv == ~(\A y \in 0..1000000000 : y < 3) /\ (x = 5)
====
GEOF
cat > "$v16dir/IntervalStream.cfg" <<'GEOF'
INIT Init
NEXT Next
INVARIANT Inv
CHECK_DEADLOCK FALSE
GEOF
set +e
"$BIN" --no-aot --no-gpu -config "$v16dir/IntervalStream.cfg" "$v16dir/IntervalStream.tla" > "$v16dir/ivstream.log" 2>&1
ivrc=$?
set -e
if [ "$ivrc" -eq 0 ] && grep -Fq "1 distinct state" "$v16dir/ivstream.log"; then
  echo "  [PASS] v16_interval_streaming (exit=$ivrc)"
  PASS=$((PASS + 1))
else
  echo "  [FAIL] v16_interval_streaming: expected exit 0, got $ivrc"
  cat "$v16dir/ivstream.log"
  FAIL=$((FAIL + 1))
fi

# 3. Temporal const-level conformance with unused param & unused LET
cat > "$v16dir/TemporalUnused.tla" <<'GEOF'
---- MODULE TemporalUnused ----
EXTENDS Integers
VARIABLE x
Op(a, b) == a = 0
Init == x = 0
Next == x' = (x + 1) % 2
Spec == Init /\ [][Next]_x /\ WF_x(Next)
Prop == LET unused == x' IN Op(x, x') ~> (x = 1)
====
GEOF
cat > "$v16dir/TemporalUnused.cfg" <<'GEOF'
SPECIFICATION Spec
PROPERTY Prop
GEOF
set +e
"$BIN" --no-aot --no-gpu -config "$v16dir/TemporalUnused.cfg" "$v16dir/TemporalUnused.tla" > "$v16dir/tempu.log" 2>&1
turc=$?
set -e
if [ "$turc" -eq 0 ]; then
  echo "  [PASS] v16_temporal_unused_param_let (exit=$turc)"
  PASS=$((PASS + 1))
else
  echo "  [FAIL] v16_temporal_unused_param_let: expected exit 0, got $turc"
  cat "$v16dir/tempu.log"
  FAIL=$((FAIL + 1))
fi

# 4a. AOT parity: CASE without OTHER + invariant error-first (rc=75)
cat > "$v16dir/AotCaseErr.tla" <<'GEOF'
---- MODULE AotCaseErr ----
EXTENDS Integers
VARIABLE x
Init == x \in {TRUE, FALSE}
Next == UNCHANGED x
Inv == CASE x -> FALSE
====
GEOF
cat > "$v16dir/AotCaseErr.cfg" <<'GEOF'
INIT Init
NEXT Next
INVARIANT Inv
CHECK_DEADLOCK FALSE
GEOF
set +e
"$BIN" --aot-cpu --no-gpu -config "$v16dir/AotCaseErr.cfg" "$v16dir/AotCaseErr.tla" > "$v16dir/aotcase.log" 2>&1
acrc=$?
set -e
if [ "$acrc" -eq 75 ]; then
  echo "  [PASS] v16_aot_case_error_first (exit=$acrc)"
  PASS=$((PASS + 1))
else
  echo "  [FAIL] v16_aot_case_error_first: expected exit 75, got $acrc"
  cat "$v16dir/aotcase.log"
  FAIL=$((FAIL + 1))
fi

# 4b. AOT parity: invariant violation before arithmetic error on later state (rc=12)
cat > "$v16dir/AotInvBeforeErr.tla" <<'GEOF'
---- MODULE AotInvBeforeErr ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == (x = 0 /\ x' = 1) \/ (x = 1 /\ (1 \div 0 = 0) /\ x' = 2)
Inv == x = 0
====
GEOF
cat > "$v16dir/AotInvBeforeErr.cfg" <<'GEOF'
INIT Init
NEXT Next
INVARIANT Inv
CHECK_DEADLOCK FALSE
GEOF
set +e
"$BIN" --aot-cpu --no-gpu -config "$v16dir/AotInvBeforeErr.cfg" "$v16dir/AotInvBeforeErr.tla" > "$v16dir/aotinv.log" 2>&1
airc=$?
set -e
if [ "$airc" -eq 12 ]; then
  echo "  [PASS] v16_aot_inv_before_arith_err (exit=$airc)"
  PASS=$((PASS + 1))
else
  echo "  [FAIL] v16_aot_inv_before_arith_err: expected exit 12, got $airc"
  cat "$v16dir/aotinv.log"
  FAIL=$((FAIL + 1))
fi

# 4c. AOT parity: UNCHANGED on non-variable + primed var inside guard (rc=75)
cat > "$v16dir/AotPrimeGuard.tla" <<'GEOF'
---- MODULE AotPrimeGuard ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == (x' = 1 => x' = 1) /\ UNCHANGED 1
Inv == x >= 0
====
GEOF
cat > "$v16dir/AotPrimeGuard.cfg" <<'GEOF'
INIT Init
NEXT Next
INVARIANT Inv
CHECK_DEADLOCK FALSE
GEOF
set +e
"$BIN" --aot-cpu --no-gpu -config "$v16dir/AotPrimeGuard.cfg" "$v16dir/AotPrimeGuard.tla" > "$v16dir/aotpg.log" 2>&1
aprc=$?
set -e
if [ "$aprc" -eq 75 ]; then
  echo "  [PASS] v16_aot_prime_guard_unchanged (exit=$aprc)"
  PASS=$((PASS + 1))
else
  echo "  [FAIL] v16_aot_prime_guard_unchanged: expected exit 75, got $aprc"
  cat "$v16dir/aotpg.log"
  FAIL=$((FAIL + 1))
fi

# v1.6.1 regressions: multi-worker VIEW graph pass, checkpoint/recover, GPU/AOT cfg guards, string seq ops
v161dir="$TMP_DIR/v161_regressions"
mkdir -p "$v161dir"

# 1. Multi-worker -dump dot with VIEW must match -workers 1 edge count
cat > "$v161dir/DumpView.tla" <<'GEOF'
---- MODULE DumpView ----
EXTENDS Naturals
VARIABLES x, y
Init == x = 0 /\ y = 0
Next == x < 2 /\ x' = x + 1 /\ y' = (y + 1) % 3
V == x
Inv == x <= 2
====
GEOF
cat > "$v161dir/DumpView.cfg" <<'GEOF'
INIT Init
NEXT Next
VIEW V
INVARIANT Inv
CHECK_DEADLOCK FALSE
GEOF
set +e
"$BIN" --no-aot --no-gpu -workers 1 -dump dot "$v161dir/g1.dot" -config "$v161dir/DumpView.cfg" "$v161dir/DumpView.tla" > "$v161dir/dv1.log" 2>&1
"$BIN" --no-aot --no-gpu -workers 4 -dump dot "$v161dir/g4.dot" -config "$v161dir/DumpView.cfg" "$v161dir/DumpView.tla" > "$v161dir/dv4.log" 2>&1
e1_cnt=$(grep -c ' -> ' "$v161dir/g1.dot" || true)
e4_cnt=$(grep -c ' -> ' "$v161dir/g4.dot" || true)
set -e
if [ "$e1_cnt" -eq 2 ] && [ "$e4_cnt" -eq 2 ]; then
  echo "  [PASS] v161_par_view_dump_dot (edges=$e4_cnt)"
  PASS=$((PASS + 1))
else
  echo "  [FAIL] v161_par_view_dump_dot: w1=$e1_cnt w4=$e4_cnt"
  FAIL=$((FAIL + 1))
fi

# 2. Checkpoint + Recover across all %Val tags (int, bool, str, set, seq, record, func)
cat > "$v161dir/CkptAll.tla" <<'GEOF'
---- MODULE CkptAll ----
EXTENDS Naturals, Sequences
VARIABLES x, b, s, st, q, r, f
Init == x = 0 /\ b = TRUE /\ s = "hi" /\ st = {1, 2} /\ q = <<1, 2>> /\ r = [a |-> 1] /\ f = [i \in 1..2 |-> i]
Next == x < 10 /\ x' = x + 1 /\ b' = ~b /\ UNCHANGED <<s, st, q, r, f>>
Inv == x <= 10 /\ r.a = 1 /\ f[2] = 2 /\ Len(q) = 2 /\ 1 \in st
====
GEOF
cat > "$v161dir/CkptAll.cfg" <<'GEOF'
INIT Init
NEXT Next
INVARIANT Inv
CHECK_DEADLOCK FALSE
GEOF
set +e
"$BIN" --no-aot --no-gpu -depth 4 -checkpoint "$v161dir/ck.bin" -config "$v161dir/CkptAll.cfg" "$v161dir/CkptAll.tla" > "$v161dir/ck1.log" 2>&1
ck1_rc=$?
"$BIN" --no-aot --no-gpu -recover "$v161dir/ck.bin" -config "$v161dir/CkptAll.cfg" "$v161dir/CkptAll.tla" > "$v161dir/ck2.log" 2>&1
ck2_rc=$?
set -e
if [ "$ck1_rc" -eq 0 ] && [ "$ck2_rc" -eq 0 ] && grep -Fq "11 distinct states found" "$v161dir/ck2.log"; then
  echo "  [PASS] v161_checkpoint_recover_all_vals (exit=$ck2_rc)"
  PASS=$((PASS + 1))
else
  echo "  [FAIL] v161_checkpoint_recover_all_vals: ck1=$ck1_rc ck2=$ck2_rc"
  cat "$v161dir/ck2.log"
  FAIL=$((FAIL + 1))
fi

# 3. POSTCONDITION and ALIAS across default, --aot-cpu, and --gpu
cat > "$v161dir/PostF.tla" <<'GEOF'
---- MODULE PostF ----
EXTENDS Naturals
VARIABLE x
Init == x = 0
Next == x < 2 /\ x' = x + 1
Post == FALSE
====
GEOF
cat > "$v161dir/PostF.cfg" <<'GEOF'
INIT Init
NEXT Next
POSTCONDITION Post
CHECK_DEADLOCK FALSE
GEOF
set +e
"$BIN" --aot-cpu --no-gpu -config "$v161dir/PostF.cfg" "$v161dir/PostF.tla" > "$v161dir/postaot.log" 2>&1
pa_rc=$?
"$BIN" --gpu -config "$v161dir/PostF.cfg" "$v161dir/PostF.tla" > "$v161dir/postgpu.log" 2>&1
pg_rc=$?
set -e
if [ "$pa_rc" -eq 10 ] && [ "$pg_rc" -eq 150 ]; then
  echo "  [PASS] v161_postcondition_aot_gpu_guard (aot=$pa_rc, gpu=$pg_rc)"
  PASS=$((PASS + 1))
else
  echo "  [FAIL] v161_postcondition_aot_gpu_guard: expected aot=10 gpu=150, got aot=$pa_rc gpu=$pg_rc"
  FAIL=$((FAIL + 1))
fi

cat > "$v161dir/AliasT.tla" <<'GEOF'
---- MODULE AliasT ----
EXTENDS Naturals
VARIABLE x
Init == x = 0
Next == x < 2 /\ x' = x + 1
Inv == x < 2
Al == [x |-> x, doubled |-> x * 2]
====
GEOF
cat > "$v161dir/AliasT.cfg" <<'GEOF'
INIT Init
NEXT Next
INVARIANT Inv
ALIAS Al
CHECK_DEADLOCK FALSE
GEOF
set +e
"$BIN" --aot-cpu --no-gpu -config "$v161dir/AliasT.cfg" "$v161dir/AliasT.tla" > "$v161dir/aliasaot.log" 2>&1
ala_rc=$?
"$BIN" --gpu -config "$v161dir/AliasT.cfg" "$v161dir/AliasT.tla" > "$v161dir/aliasgpu.log" 2>&1
alg_rc=$?
set -e
if [ "$ala_rc" -eq 12 ] && grep -Fq "doubled" "$v161dir/aliasaot.log" && [ "$alg_rc" -eq 150 ]; then
  echo "  [PASS] v161_alias_aot_gpu_guard (aot=$ala_rc, gpu=$alg_rc)"
  PASS=$((PASS + 1))
else
  echo "  [FAIL] v161_alias_aot_gpu_guard: expected aot=12(doubled) gpu=150, got aot=$ala_rc gpu=$alg_rc"
  FAIL=$((FAIL + 1))
fi

# 4. String Head, Tail, SubSeq TLC parity
cat > "$v161dir/StrSeq.tla" <<'GEOF'
---- MODULE StrSeq ----
EXTENDS Naturals, Sequences
VARIABLE s
Init == s = "abcd"
Next == s' = s
Inv == Head(s) = "a" /\ Tail(s) = "bcd" /\ SubSeq(s, 2, 3) = "bc" /\ SubSeq(s, 3, 2) = ""
====
GEOF
cat > "$v161dir/StrSeq.cfg" <<'GEOF'
INIT Init
NEXT Next
INVARIANT Inv
CHECK_DEADLOCK FALSE
GEOF
set +e
"$BIN" --no-aot --no-gpu -config "$v161dir/StrSeq.cfg" "$v161dir/StrSeq.tla" > "$v161dir/strseq.log" 2>&1
ss_rc=$?
set -e
if [ "$ss_rc" -eq 0 ]; then
  echo "  [PASS] v161_string_head_tail_subseq (exit=$ss_rc)"
  PASS=$((PASS + 1))
else
  echo "  [FAIL] v161_string_head_tail_subseq: expected 0, got $ss_rc"
  cat "$v161dir/strseq.log"
  FAIL=$((FAIL + 1))
fi

# ---------------------------------------------------------------------------
# v1.6.2 additions: Issue #5 fair cycle liveness counterexample traces
# ---------------------------------------------------------------------------
v162dir="$TMP_DIR/v162_issue5"
mkdir -p "$v162dir"

cat > "$v162dir/FairCycle.tla" <<'GEOF'
---- MODULE FairCycle ----
VARIABLE busy
Init == busy = FALSE
Observe == busy = FALSE /\ busy' = TRUE
Reconcile == busy = TRUE /\ busy' = FALSE
Stuck == busy = FALSE /\ busy' = FALSE
NextStops == Observe \/ Reconcile \/ Stuck
SpecStops == Init /\ [][NextStops]_busy /\ WF_busy(Observe) /\ WF_busy(Reconcile)
Prop == <>[](busy = FALSE)
====
GEOF
cat > "$v162dir/Stops.cfg" <<'GEOF'
SPECIFICATION SpecStops
PROPERTY Prop
GEOF

for mode in "w1" "w4" "gpu"; do
  set +e
  case "$mode" in
    w1)  "$BIN" --no-aot --no-gpu -workers 1 -config "$v162dir/Stops.cfg" "$v162dir/FairCycle.tla" > "$v162dir/$mode.log" 2>&1; rc=$? ;;
    w4)  "$BIN" --no-aot --no-gpu -workers 4 -config "$v162dir/Stops.cfg" "$v162dir/FairCycle.tla" > "$v162dir/$mode.log" 2>&1; rc=$? ;;
    gpu) "$BIN" --gpu -config "$v162dir/Stops.cfg" "$v162dir/FairCycle.tla" > "$v162dir/$mode.log" 2>&1; rc=$? ;;
  esac
  set -e
  if [ "$mode" = "gpu" ] && [ "$rc" -eq 150 ] && grep -Fq "Vulkan GPU runtime not available" "$v162dir/$mode.log"; then
    echo "  [SKIP] v162_fair_cycle_gpu (no Vulkan runtime)"
    continue
  fi
  if [ "$rc" -eq 13 ] \
     && grep -Fq "State 2: <Observe " "$v162dir/$mode.log" \
     && grep -Fq "busy = TRUE" "$v162dir/$mode.log" \
     && grep -Fq "Back to state 1: <Reconcile " "$v162dir/$mode.log"; then
    echo "  [PASS] v162_fair_cycle_$mode (exit=$rc)"
    PASS=$((PASS + 1))
  else
    echo "  [FAIL] v162_fair_cycle_$mode: expected exit=13 with Observe+Reconcile cycle, got $rc"
    cat "$v162dir/$mode.log"
    FAIL=$((FAIL + 1))
  fi
done

cat > "$v162dir/ThreeCycle.tla" <<'GEOF'
---- MODULE ThreeCycle ----
VARIABLE s
Init == s = 0
Step1 == s = 0 /\ s' = 1
Step2 == s = 1 /\ s' = 2
Step3 == s = 2 /\ s' = 0
Stall == s = 0 /\ s' = 0
Next == Step1 \/ Step2 \/ Step3 \/ Stall
Spec == Init /\ [][Next]_s /\ WF_s(Step1) /\ WF_s(Step2) /\ WF_s(Step3)
Prop == <>[](s = 0)
====
GEOF
cat > "$v162dir/ThreeCycle.cfg" <<'GEOF'
SPECIFICATION Spec
PROPERTY Prop
GEOF
set +e
"$BIN" --no-aot --no-gpu -workers 1 -config "$v162dir/ThreeCycle.cfg" "$v162dir/ThreeCycle.tla" > "$v162dir/three.log" 2>&1
tc_rc=$?
set -e
if [ "$tc_rc" -eq 13 ] \
   && grep -Fq "State 2: <Step1 " "$v162dir/three.log" \
   && grep -Fq "State 3: <Step2 " "$v162dir/three.log" \
   && grep -Fq "Back to state 1: <Step3 " "$v162dir/three.log"; then
  echo "  [PASS] v162_three_state_fair_cycle (exit=$tc_rc)"
  PASS=$((PASS + 1))
else
  echo "  [FAIL] v162_three_state_fair_cycle: expected exit=13 with Step1/Step2/Step3 cycle, got $tc_rc"
  cat "$v162dir/three.log"
  FAIL=$((FAIL + 1))
fi

echo "------------------------------------------------------------"
echo "Corpus117 Suite Summary: $PASS passed, $FAIL failed."
[ "$FAIL" -eq 0 ]
