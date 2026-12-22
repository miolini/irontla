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

run_case "027_temp_true_prop" 77 '
---- MODULE M027c ----
VARIABLE x
Init == x = 0
Next == x < 2 /\ x'\'' = x + 1
Spec == Init /\ [][Next]_x
Prop == []TRUE
====' 'SPECIFICATION Spec
PROPERTY Prop'

run_case "028_label_false_not_cf" 13 '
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

run_case "007_lit_min_i32" 0 '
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
run_case "019_labelled_box_in_liveness" 13 '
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

echo "------------------------------------------------------------"
echo "Corpus117 Suite Summary: $PASS passed, $FAIL failed."
[ "$FAIL" -eq 0 ]
