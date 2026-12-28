#!/usr/bin/env bash
set -euo pipefail

BIN="${IRONTLA_BIN:-./build/irontla}"
if [ "${1:-}" = "--bin" ] && [ -n "${2:-}" ]; then
  BIN="$2"
fi
PASS=0
FAIL=0

pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

echo "=== IronTLA Pure no_std LLVM IR + MLIR GPU Apalache SMT Test Suite ==="

# 1. EinsteinRiddle via apalache-mc drop-in CLI (CPU CDCL(T))
set +e
OUT=$($BIN apalache-mc check --init=Init --inv=FindSolution --length=0 --run-dir=/tmp/apa_out vendor/tla-examples/specifications/EinsteinRiddle/Einstein.tla 2>&1)
RC=$?
set -e
if [ "$RC" -eq 12 ] \
  && echo "$OUT" | grep -q "Error: Invariant FindSolution is violated." \
  && echo "$OUT" | grep -q 'nationality = <<"norwegian", "dane", "brit", "german", "swede">>' \
  && echo "$OUT" | grep -q 'pets = <<"cat", "horse", "bird", "fish", "dog">>'; then
  pass "EinsteinRiddle CPU CDCL(T) via apalache-mc check (RC=12, German owns fish)"
else
  fail "EinsteinRiddle CPU CDCL(T) (RC=$RC)"
  echo "$OUT"
fi

# 2. EinsteinRiddle via apalache-mc --gpu (built-in Vulkan/MLIR GPU or irontla-gpu-runner)
if [ "$(uname -s)" = "Darwin" ] || [ -x "./build/irontla-gpu-runner" ]; then
  set +e
  OUT=$($BIN apalache-mc check --gpu --init=Init --inv=FindSolution --length=0 vendor/tla-examples/specifications/EinsteinRiddle/Einstein.tla 2>&1)
  RC=$?
  set -e
  if [ "$RC" -eq 12 ] \
    && echo "$OUT" | grep -q 'pets = <<"cat", "horse", "bird", "fish", "dog">>'; then
    pass "EinsteinRiddle GPU SMT (--gpu + CDCL(T), RC=12)"
  else
    fail "EinsteinRiddle GPU SMT (RC=$RC)"
    echo "$OUT"
  fi
else
  pass "EinsteinRiddle GPU SMT (skipped: no Vulkan runner on host)"
fi

# 3. DieHard SAT at length=6 (exact 7-state solution, big=4, small=3)
set +e
OUT=$($BIN --smt --length=6 vendor/tla-examples/specifications/DieHard/DieHard.tla 2>&1)
RC=$?
set -e
if [ "$RC" -eq 12 ] \
  && echo "$OUT" | grep -q "Error: Invariant NotSolved is violated." \
  && echo "$OUT" | grep -q "State 7: <Action>" \
  && echo "$OUT" | grep -q "/\\\\ big = 4"; then
  pass "DieHard SAT at length=6 (RC=12, exact 7-state trace, big=4)"
else
  fail "DieHard SAT at length=6 (RC=$RC)"
  echo "$OUT"
fi

# 4. DieHard UNSAT at length=5 (proves no <=5-step solution exists)
set +e
OUT=$($BIN --smt --length=5 vendor/tla-examples/specifications/DieHard/DieHard.tla 2>&1)
RC=$?
set -e
if [ "$RC" -eq 0 ] && echo "$OUT" | grep -q "No error has been found."; then
  pass "DieHard UNSAT at length=5 (RC=0, proves shortest solution is 6 steps)"
else
  fail "DieHard UNSAT at length=5 (RC=$RC)"
  echo "$OUT"
fi

# 5. HourClock UNSAT via apalache-mc check --config=...
set +e
OUT=$($BIN apalache-mc check --length=5 --config=vendor/tla-examples/specifications/SpecifyingSystems/HourClock/HourClock.cfg vendor/tla-examples/specifications/SpecifyingSystems/HourClock/HourClock.tla 2>&1)
RC=$?
set -e
if [ "$RC" -eq 0 ] && echo "$OUT" | grep -q "Checked up to len=5"; then
  pass "HourClock UNSAT via apalache-mc check --config (RC=0)"
else
  fail "HourClock UNSAT (RC=$RC)"
  echo "$OUT"
fi

# 6. TCommit UNSAT at length=4 (functions + EXCEPT + \A/\E)
set +e
OUT=$($BIN --smt --length=4 vendor/tla-examples/specifications/transaction_commit/TCommit.tla 2>&1)
RC=$?
set -e
if [ "$RC" -eq 0 ] && echo "$OUT" | grep -q "No error has been found."; then
  pass "TCommit UNSAT at length=4 (RC=0, functions + EXCEPT)"
else
  fail "TCommit UNSAT at length=4 (RC=$RC)"
  echo "$OUT"
fi

# 7. AsynchInterface UNSAT at length=5
set +e
OUT=$($BIN --smt --length=5 vendor/tla-examples/specifications/SpecifyingSystems/AsynchronousInterface/AsynchInterface.tla 2>&1)
RC=$?
set -e
if [ "$RC" -eq 0 ] && echo "$OUT" | grep -q "No error has been found."; then
  pass "AsynchInterface UNSAT at length=5 (RC=0)"
else
  fail "AsynchInterface UNSAT at length=5 (RC=$RC)"
  echo "$OUT"
fi

# 8. --emit-smt SMT-LIB2 export
SMT2="/tmp/irontla_smt_test_$$.smt2"
set +e
OUT=$($BIN --smt --length=3 --emit-smt "$SMT2" vendor/tla-examples/specifications/SpecifyingSystems/HourClock/HourClock.tla 2>&1)
RC=$?
set -e
if [ "$RC" -eq 0 ] && [ -f "$SMT2" ] \
  && grep -q "(set-logic QF_LIA)" "$SMT2" \
  && grep -q "(declare-const hr_0 Int)" "$SMT2" \
  && grep -q "(check-sat)" "$SMT2"; then
  pass "--emit-smt produces valid SMT-LIB2 file"
else
  fail "--emit-smt export (RC=$RC)"
  echo "$OUT"
fi
rm -f "$SMT2"

# 9. Apalache := operator and standard module built-ins (MkSeq, ApaFoldSet, Skolem, Expand, Guess)
TMPDIR="/tmp/irontla_apa_test_$$"
mkdir -p "$TMPDIR"
cat > "$TMPDIR/ApaSyntax.tla" <<'EOF'
---- MODULE ApaSyntax ----
EXTENDS Naturals, Sequences, Apalache
VARIABLE x
Init == x := 0
Next == x' := IF x < 3 THEN x + 1 ELSE 0
Inv == /\ x \in 0..3
       /\ Len(MkSeq(3, LAMBDA i : i)) = 3
       /\ ApaFoldSet(LAMBDA a, b : a + b, 0, {1, 2, 3}) = 6
       /\ Skolem(TRUE)
       /\ Expand({1, 2}) = {1, 2}
       /\ ConstCardinality(TRUE)
       /\ Guess({42}) = 42
====
EOF
cat > "$TMPDIR/ApaSyntax.cfg" <<'EOF'
INIT Init
NEXT Next
INVARIANT Inv
EOF
set +e
OUT=$($BIN "$TMPDIR/ApaSyntax.tla" 2>&1)
RC=$?
set -e
if [ "$RC" -eq 0 ] && echo "$OUT" | grep -q "4 distinct states found"; then
  pass "Apalache := operator + standard module built-ins (MkSeq, ApaFoldSet, Skolem, Expand, ConstCardinality, Guess)"
else
  fail "Apalache syntax/built-ins (RC=$RC)"
  echo "$OUT"
fi

# Test 6: SMT BMC integer comparison & \in domain inference soundness
cat > "$TMPDIR/SmtCntViol.tla" <<'EOF'
---- MODULE SmtCntViol ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x < 5 /\ x' = x + 1
Inv == x < 3
====
EOF
cat > "$TMPDIR/SmtCntViol.cfg" <<'EOF'
INIT Init
NEXT Next
INVARIANT Inv
CHECK_DEADLOCK FALSE
EOF
set +e
OUT=$($BIN --smt -config "$TMPDIR/SmtCntViol.cfg" "$TMPDIR/SmtCntViol.tla" 2>&1)
RC=$?
set -e
if [ "$RC" -eq 12 ]; then
  pass "SMT BMC catches counter invariant violation (x < 3) with RC=12"
else
  fail "SMT BMC counter violation expected RC=12, got RC=$RC"
  echo "$OUT"
fi

cat > "$TMPDIR/SmtInSet.tla" <<'EOF'
---- MODULE SmtInSet ----
EXTENDS Integers
VARIABLE x
Init == x = 0
Next == x' \in 0..4 /\ x' = x + 1
Inv == x < 3
====
EOF
cat > "$TMPDIR/SmtInSet.cfg" <<'EOF'
INIT Init
NEXT Next
INVARIANT Inv
CHECK_DEADLOCK FALSE
EOF
set +e
OUT=$($BIN --smt -config "$TMPDIR/SmtInSet.cfg" "$TMPDIR/SmtInSet.tla" 2>&1)
RC=$?
set -e
if [ "$RC" -eq 12 ]; then
  pass "SMT BMC catches x' \\in 0..4 invariant violation with RC=12"
else
  fail "SMT BMC x' \\in 0..4 expected RC=12, got RC=$RC"
  echo "$OUT"
fi

rm -rf "$TMPDIR"

echo "=== SMT Suite Summary: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
