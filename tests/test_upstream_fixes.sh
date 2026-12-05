#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
bin=${IRONTLA:-./build/irontla}
check() {
  expected=$1
  cfg=$2
  spec=$3
  set +e
  "$bin" -workers 1 -config "$cfg" "$spec" > "${TMPDIR:-/tmp}/irontla-upstream-fixes-$$.log" 2>&1
  rc=$?
  set -e
  if [ "$rc" -ne "$expected" ]; then
    cat "${TMPDIR:-/tmp}/irontla-upstream-fixes-$$.log"
    rm -f "${TMPDIR:-/tmp}/irontla-upstream-fixes-$$.log"
    echo "Expected exit $expected, got $rc for $cfg" >&2
    exit 1
  fi
}
trap 'rm -f "${TMPDIR:-/tmp}/irontla-upstream-fixes-$$.log"' EXIT
check 13 tests/fixtures/StutterEventually.cfg tests/fixtures/StutterEventually.tla
check 0 tests/fixtures/StutterEventuallyFair.cfg tests/fixtures/StutterEventually.tla
check 0 tests/fixtures/UserPercent.cfg tests/fixtures/UserPercent.tla
check 0 tests/fixtures/UpstreamValues.cfg tests/fixtures/UpstreamValues.tla
check 13 tests/fixtures/NestedTemporalBad.cfg tests/fixtures/NestedTemporal.tla
check 0 tests/fixtures/NestedTemporalFair.cfg tests/fixtures/NestedTemporal.tla
check 150 tests/fixtures/ModuleNameMismatch.cfg tests/fixtures/ModuleNameMismatch.tla
if ! rg -q 'Module name does not match file name' "${TMPDIR:-/tmp}/irontla-upstream-fixes-$$.log"; then
  cat "${TMPDIR:-/tmp}/irontla-upstream-fixes-$$.log"
  echo 'Module/file name mismatch must fail semantic loading.' >&2
  exit 1
fi
check 75 tests/fixtures/append_crash/SeqTest.cfg tests/fixtures/append_crash/SeqTest.tla
if ! rg -q 'Type error' "${TMPDIR:-/tmp}/irontla-upstream-fixes-$$.log"; then
  cat "${TMPDIR:-/tmp}/irontla-upstream-fixes-$$.log"
  echo 'Cardinality(sequence) must fail with a type error.' >&2
  exit 1
fi
i=0
while [ "$i" -lt 12 ]; do
  check 0 tests/fixtures/append_crash/AppendQueue.cfg tests/fixtures/append_crash/AppendQueue.tla
  i=$((i + 1))
done
tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/irontla-up-XXXXXX")
trap 'rm -rf "$tmp_dir" "${TMPDIR:-/tmp}/irontla-upstream-fixes-$$.log"' EXIT
cat <<'EOF' > "$tmp_dir/AppendNonSeq.tla"
---------------------------- MODULE AppendNonSeq ----------------------------
EXTENDS Naturals, Sequences
VARIABLES q
vars == <<q>>
Init == q = 1
Next == q' = Append(q, 2)
Spec == Init /\ [][Next]_vars
Inv == TRUE
=============================================================================
EOF
cat <<'EOF' > "$tmp_dir/Common.cfg"
SPECIFICATION Spec
INVARIANT Inv
CHECK_DEADLOCK FALSE
EOF
check 75 "$tmp_dir/Common.cfg" "$tmp_dir/AppendNonSeq.tla"
if ! rg -q 'Type error' "${TMPDIR:-/tmp}/irontla-upstream-fixes-$$.log"; then
  cat "${TMPDIR:-/tmp}/irontla-upstream-fixes-$$.log"
  echo 'Append(non-sequence, v) must fail cleanly with a type error.' >&2
  exit 1
fi
cat <<'EOF' > "$tmp_dir/Gpu16Bounded.tla"
---------------------------- MODULE Gpu16Bounded ----------------------------
EXTENDS Naturals
VARIABLES s1, s2, s3, s4, s5, s6, s7, s8, s9, s10, s11, s12, s13, s14, s15, s16
vars == <<s1, s2, s3, s4, s5, s6, s7, s8, s9, s10, s11, s12, s13, s14, s15, s16>>
TypeOK == s1 \in 0..1 /\ s2 \in 0..1 /\ s3 \in 0..1 /\ s4 \in 0..1 /\ s5 \in 0..1 /\ s6 \in 0..1 /\ s7 \in 0..1 /\ s8 \in 0..1 /\ s9 \in 0..1 /\ s10 \in 0..1 /\ s11 \in 0..1 /\ s12 \in 0..1 /\ s13 \in 0..1 /\ s14 \in 0..1 /\ s15 \in 0..1 /\ s16 \in 0..1
Init == s1 = 0 /\ s2 = 0 /\ s3 = 0 /\ s4 = 0 /\ s5 = 0 /\ s6 = 0 /\ s7 = 0 /\ s8 = 0 /\ s9 = 0 /\ s10 = 0 /\ s11 = 0 /\ s12 = 0 /\ s13 = 0 /\ s14 = 0 /\ s15 = 0 /\ s16 = 0
Next == (s1 < 1 /\ s1' = s1 + 1 /\ UNCHANGED <<s2, s3, s4, s5, s6, s7, s8, s9, s10, s11, s12, s13, s14, s15, s16>>) \/ UNCHANGED vars
Spec == Init /\ [][Next]_vars
Inv == s1 <= 1
=============================================================================
EOF
"$bin" --emit-mlir "$tmp_dir/gpu16.mlir" -config "$tmp_dir/Common.cfg" "$tmp_dir/Gpu16Bounded.tla" > "$tmp_dir/gpu16.log" 2>&1
if ! rg -q 'gpu\.module @irontla_gpu' "$tmp_dir/gpu16.mlir"; then
  cat "$tmp_dir/gpu16.log"
  echo '16-slot bounded spec must lower to MLIR GPU kernel.' >&2
  exit 1
fi
cat <<'EOF' > "$tmp_dir/Gpu8Unbounded.tla"
---------------------------- MODULE Gpu8Unbounded ----------------------------
EXTENDS Naturals
VARIABLES s1, s2, s3, s4, s5, s6, s7, s8
vars == <<s1, s2, s3, s4, s5, s6, s7, s8>>
Init == s1 = 0 /\ s2 = 0 /\ s3 = 0 /\ s4 = 0 /\ s5 = 0 /\ s6 = 0 /\ s7 = 0 /\ s8 = 0
Next == (s1 < 3 /\ s1' = s1 + 1 /\ UNCHANGED <<s2, s3, s4, s5, s6, s7, s8>>) \/ UNCHANGED vars
Spec == Init /\ [][Next]_vars
Inv == s1 <= 3
==============================================================================
EOF
"$bin" --gpu -config "$tmp_dir/Common.cfg" "$tmp_dir/Gpu8Unbounded.tla" > "$tmp_dir/gpu8u.log" 2>&1
if ! rg -q 'dense bitset product > 1,073,741,824' "$tmp_dir/gpu8u.log" || ! rg -q 's1:16' "$tmp_dir/gpu8u.log"; then
  cat "$tmp_dir/gpu8u.log"
  echo 'Unbounded 8-slot GPU fallback must report per-slot spans and dense bitset cap.' >&2
  exit 1
fi
cat <<'EOF' > "$tmp_dir/GpuFullApp.tla"
---------------------------- MODULE GpuFullApp ----------------------------
EXTENDS Naturals
VARIABLES s, f, playing
vars == <<s, f, playing>>
Init == s = 0 /\ f = [x \in {1, 2} |-> 0] /\ playing = 0
Step(e, p) == s' = p /\ f' = [f EXCEPT ![e] = p] /\ playing' = 1
Stop == playing = 1 /\ playing' = 0 /\ s' = s /\ f' = f
NoOp == s' = s /\ f' = f /\ playing' = playing
Next == (\E e, p \in {1, 2} : Step(e, p)) \/ Stop \/ NoOp
SpecFair == Init /\ [][Next]_vars /\ WF_vars(Step(1, 1))
SpecUnfair == Init /\ [][Next]_vars
Inv == ~(f = [x \in {1, 2} |-> 3])
Live == [](s > 0 => <>(playing = 1))
===========================================================================
EOF
cat <<'EOF' > "$tmp_dir/GpuFullAppFair.cfg"
SPECIFICATION SpecFair
INVARIANT Inv
PROPERTY Live
CHECK_DEADLOCK FALSE
SPANS
  s = 0..2
  f = 0..2
  playing = 0..1
EOF
cat <<'EOF' > "$tmp_dir/GpuFullAppUnfair.cfg"
SPECIFICATION SpecUnfair
INVARIANT Inv
PROPERTY Live
CHECK_DEADLOCK FALSE
SPANS
  s = 0..2
  f = 0..2
  playing = 0..1
EOF
"$bin" --gpu-report -config "$tmp_dir/GpuFullAppFair.cfg" "$tmp_dir/GpuFullApp.tla" > "$tmp_dir/gpurep.log" 2>&1
if ! rg -q 'GPU Report: ELIGIBLE \(slots=4' "$tmp_dir/gpurep.log"; then
  cat "$tmp_dir/gpurep.log"
  echo '--gpu-report must report ELIGIBLE for combined SPANS + stutter + multi-E + func eq + PROPERTY spec.' >&2
  exit 1
fi
"$bin" --emit-mlir "$tmp_dir/gpufull.mlir" -config "$tmp_dir/GpuFullAppFair.cfg" "$tmp_dir/GpuFullApp.tla" > "$tmp_dir/gpufull.log" 2>&1
if ! rg -q 'gpu\.module @irontla_gpu' "$tmp_dir/gpufull.mlir" || ! rg -q 'gpu\.func @edges_kernel' "$tmp_dir/gpufull.mlir"; then
  cat "$tmp_dir/gpufull.log"
  echo 'Combined SPANS + stutter + multi-E + func eq + PROPERTY spec must lower to MLIR GPU with @edges_kernel.' >&2
  exit 1
fi
cat <<'EOF' > "$tmp_dir/GpuConstr.tla"
---------------------------- MODULE GpuConstr ----------------------------
EXTENDS Naturals
VARIABLES x, y
Init == x = 0 /\ y = 0
Next == (x < 9 /\ x' = x + 1 /\ y' = y) \/ (y < 9 /\ y' = y + 1 /\ x' = x)
Bound == x + y <= 5
Inv == x + y <= 5
==========================================================================
EOF
cat <<'EOF' > "$tmp_dir/GpuConstr.cfg"
INIT Init
NEXT Next
CONSTRAINT Bound
INVARIANT Inv
CHECK_DEADLOCK FALSE
EOF
"$bin" --emit-mlir "$tmp_dir/gpuconstr.mlir" -config "$tmp_dir/GpuConstr.cfg" "$tmp_dir/GpuConstr.tla" > "$tmp_dir/gpuconstr.log" 2>&1
if ! rg -q 'gpu\.module @irontla_gpu' "$tmp_dir/gpuconstr.mlir"; then
  cat "$tmp_dir/gpuconstr.log"
  echo 'CONSTRAINT spec must lower to MLIR GPU.' >&2
  exit 1
fi
if [ -x ./build/irontla-gpu-runner ]; then
  "$bin" --gpu -config "$tmp_dir/GpuConstr.cfg" "$tmp_dir/GpuConstr.tla" > "$tmp_dir/gpuconstr_run.log" 2>&1
  if ! rg -q '21 distinct states found' "$tmp_dir/gpuconstr_run.log" || ! rg -q 'GPU kernel time:' "$tmp_dir/gpuconstr_run.log"; then
    cat "$tmp_dir/gpuconstr_run.log"
    echo 'GPU CONSTRAINT spec must pass on GPU with 21 distinct states.' >&2
    exit 1
  fi
  "$bin" --gpu -workers 2 -config "$tmp_dir/GpuFullAppFair.cfg" "$tmp_dir/GpuFullApp.tla" > "$tmp_dir/gpulive_ok.log" 2>&1
  if ! rg -q '21 distinct states found' "$tmp_dir/gpulive_ok.log"; then
    cat "$tmp_dir/gpulive_ok.log"
    echo 'Hybrid GPU BFS + CPU liveness fair spec must pass with 21 distinct states.' >&2
    exit 1
  fi
  set +e
  "$bin" --gpu -workers 2 -config "$tmp_dir/GpuFullAppUnfair.cfg" "$tmp_dir/GpuFullApp.tla" > "$tmp_dir/gpulive_fail.log" 2>&1
  glf_rc=$?
  set -e
  if [ "$glf_rc" -ne 13 ]; then
    cat "$tmp_dir/gpulive_fail.log"
    echo "Hybrid GPU BFS + CPU liveness unfair spec must exit 13, got $glf_rc." >&2
    exit 1
  fi
fi
echo 'Upstream fixes regressions passed.'
