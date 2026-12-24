#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
bin=${IRONTLA_BIN:-${IRONTLA:-./build/irontla}}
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
HAS_LIVE_GPU=0
set +e
"$bin" --gpu -config tests/gpu_corpus/ZeroInitFail.cfg tests/gpu_corpus/ZeroInitFail.tla > "${TMPDIR:-/tmp}/irontla-upstream-fixes-$$.log" 2>&1
set -e
if grep -Eq 'GPU kernel time:' "${TMPDIR:-/tmp}/irontla-upstream-fixes-$$.log"; then
  HAS_LIVE_GPU=1
fi
check 13 tests/fixtures/StutterEventually.cfg tests/fixtures/StutterEventually.tla
check 0 tests/fixtures/StutterEventuallyFair.cfg tests/fixtures/StutterEventually.tla
check 0 tests/fixtures/UserPercent.cfg tests/fixtures/UserPercent.tla
check 0 tests/fixtures/UpstreamValues.cfg tests/fixtures/UpstreamValues.tla
check 13 tests/fixtures/NestedTemporalBad.cfg tests/fixtures/NestedTemporal.tla
check 0 tests/fixtures/NestedTemporalFair.cfg tests/fixtures/NestedTemporal.tla
check 150 tests/fixtures/ModuleNameMismatch.cfg tests/fixtures/ModuleNameMismatch.tla
if ! grep -Eq 'Module name does not match file name' "${TMPDIR:-/tmp}/irontla-upstream-fixes-$$.log"; then
  cat "${TMPDIR:-/tmp}/irontla-upstream-fixes-$$.log"
  echo 'Module/file name mismatch must fail semantic loading.' >&2
  exit 1
fi
check 75 tests/fixtures/append_crash/SeqTest.cfg tests/fixtures/append_crash/SeqTest.tla
if ! grep -Eq 'Type error' "${TMPDIR:-/tmp}/irontla-upstream-fixes-$$.log"; then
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
if ! grep -Eq 'Type error' "${TMPDIR:-/tmp}/irontla-upstream-fixes-$$.log"; then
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
if ! grep -Eq 'gpu\.module @irontla_gpu' "$tmp_dir/gpu16.mlir"; then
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
Next == (s1 < 3 /\ s1' = s1 + 1 /\ s2' = s2 + 1 /\ s3' = s3 + 1 /\ s4' = s4 + 1 /\ s5' = s5 + 1 /\ s6' = s6 + 1 /\ s7' = s7 + 1 /\ s8' = s8 + 1) \/ UNCHANGED vars
Spec == Init /\ [][Next]_vars
Inv == s1 <= 3
==============================================================================
EOF
if [ "$HAS_LIVE_GPU" -eq 1 ]; then
  "$bin" --gpu -config "$tmp_dir/Common.cfg" "$tmp_dir/Gpu8Unbounded.tla" > "$tmp_dir/gpu8u.log" 2>&1
  if ! grep -Eq 'GPU kernel time:' "$tmp_dir/gpu8u.log" || ! grep -Eq '4 distinct states found' "$tmp_dir/gpu8u.log"; then
    cat "$tmp_dir/gpu8u.log"
    echo 'Unbounded 8-slot safety spec must now run on GPU via dedup=1 CAS hash table (4 distinct states).' >&2
    exit 1
  fi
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
if ! grep -Eq 'GPU Report: ELIGIBLE \(slots=4' "$tmp_dir/gpurep.log"; then
  cat "$tmp_dir/gpurep.log"
  echo '--gpu-report must report ELIGIBLE for combined SPANS + stutter + multi-E + func eq + PROPERTY spec.' >&2
  exit 1
fi
"$bin" --emit-mlir "$tmp_dir/gpufull.mlir" -config "$tmp_dir/GpuFullAppFair.cfg" "$tmp_dir/GpuFullApp.tla" > "$tmp_dir/gpufull.log" 2>&1
if ! grep -Eq 'gpu\.module @irontla_gpu' "$tmp_dir/gpufull.mlir" || ! grep -Eq 'gpu\.func @edges_kernel' "$tmp_dir/gpufull.mlir"; then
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
if ! grep -Eq 'gpu\.module @irontla_gpu' "$tmp_dir/gpuconstr.mlir"; then
  cat "$tmp_dir/gpuconstr.log"
  echo 'CONSTRAINT spec must lower to MLIR GPU.' >&2
  exit 1
fi
if [ "$HAS_LIVE_GPU" -eq 1 ]; then
  set +e
  "$bin" --gpu -config "$tmp_dir/GpuConstr.cfg" "$tmp_dir/GpuConstr.tla" > "$tmp_dir/gpuconstr_run.log" 2>&1
  set -e
  if ! grep -Eq '21 distinct states found' "$tmp_dir/gpuconstr_run.log" || ! grep -Eq 'GPU kernel time:' "$tmp_dir/gpuconstr_run.log"; then
    cat "$tmp_dir/gpuconstr_run.log"
    echo 'GPU CONSTRAINT spec must pass on GPU with 21 distinct states.' >&2
    exit 1
  fi
  "$bin" --gpu -workers 2 -config "$tmp_dir/GpuFullAppFair.cfg" "$tmp_dir/GpuFullApp.tla" > "$tmp_dir/gpulive_ok.log" 2>&1
  if ! grep -Eq '21 distinct states found' "$tmp_dir/gpulive_ok.log"; then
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
cat <<'EOF' > "$tmp_dir/GpuSetProto.tla"
------------------------ MODULE GpuSetProto ------------------------
EXTENDS Naturals, FiniteSets
VARIABLES s, active, done, chosen, card_gt
vars == <<s, active, done, chosen, card_gt>>
Nodes == 1..4
TypeOK == s \in 0..4 /\ active \in SUBSET Nodes /\ done \in SUBSET Nodes /\ chosen \in 0..4 /\ card_gt \in 0..4
Init == s = 0 /\ active = {1} /\ done = {} /\ chosen = 1 /\ card_gt = 3
Activate ==
  /\ s < 4
  /\ (\A k \in 1..3 : k <= s + 3)
  /\ ({1} \subseteq (active \cup {1}))
  /\ \E p \in {j \in Nodes : j > s} :
       /\ p \notin active
       /\ active' = active \cup {p}
       /\ s' = s + 1
       /\ chosen' = CASE s < 2 -> (CHOOSE q \in Nodes : q > s) [] OTHER -> 4
       /\ card_gt' = Cardinality({j \in 1..3 : j > s})
       /\ UNCHANGED done
Complete == active /= {} /\ \E p \in active : active' = active \ {p} /\ done' = done \cup {p} /\ UNCHANGED <<s, chosen, card_gt>>
Reset == active = {} /\ done /= {} /\ active' = {1} /\ done' = {} /\ s' = 0 /\ chosen' = 1 /\ card_gt' = 3
Next == Activate \/ Complete \/ Reset \/ UNCHANGED vars
FairSpec == Init /\ [][Next]_vars /\ WF_vars(Complete) /\ WF_vars(Reset)
UnfairSpec == Init /\ [][Next]_vars
Inv == TypeOK /\ (active \cap done) \subseteq Nodes /\ Cardinality(active) <= 4
Live == [](done /= {} => <>(done = {}))
====================================================================
EOF
cat <<'EOF' > "$tmp_dir/GpuSetProtoFair.cfg"
SPECIFICATION FairSpec
INVARIANT Inv
PROPERTY Live
CHECK_DEADLOCK FALSE
EOF
cat <<'EOF' > "$tmp_dir/GpuSetProtoUnfair.cfg"
SPECIFICATION UnfairSpec
INVARIANT Inv
PROPERTY Live
CHECK_DEADLOCK FALSE
EOF
"$bin" --gpu-report -config "$tmp_dir/GpuSetProtoFair.cfg" "$tmp_dir/GpuSetProto.tla" > "$tmp_dir/gpuset_rep.log" 2>&1
if ! grep -Eq 'GPU Report: ELIGIBLE \(slots=5 \(s:5, active:16, done:16, chosen:5, card_gt:5\), bitset_states=32000\)' "$tmp_dir/gpuset_rep.log"; then
  cat "$tmp_dir/gpuset_rep.log"
  echo 'Set-valued state + \A guard + CASE/CHOOSE + Cardinality + state-dep filter must be GPU ELIGIBLE with tight 2^4 spans.' >&2
  exit 1
fi
if [ "$HAS_LIVE_GPU" -eq 1 ]; then
  "$bin" --gpu -workers 2 -config "$tmp_dir/GpuSetProtoFair.cfg" "$tmp_dir/GpuSetProto.tla" > "$tmp_dir/gpuset_ok.log" 2>&1
  if ! grep -Eq '238 distinct states found' "$tmp_dir/gpuset_ok.log" || ! grep -Eq 'GPU kernel time:' "$tmp_dir/gpuset_ok.log"; then
    cat "$tmp_dir/gpuset_ok.log"
    echo 'GpuSetProto fair spec must pass on GPU with 238 distinct states.' >&2
    exit 1
  fi
  set +e
  "$bin" --gpu -workers 2 -config "$tmp_dir/GpuSetProtoUnfair.cfg" "$tmp_dir/GpuSetProto.tla" > "$tmp_dir/gpuset_fail.log" 2>&1
  gsf_rc=$?
  set -e
  if [ "$gsf_rc" -ne 13 ]; then
    cat "$tmp_dir/gpuset_fail.log"
    echo "GpuSetProto unfair spec must exit 13, got $gsf_rc." >&2
    exit 1
  fi
fi
cat <<'EOF' > "$tmp_dir/GpuCfgValRange.tla"
------------------------ MODULE GpuCfgValRange ------------------------
EXTENDS Naturals, FiniteSets
CONSTANTS N, K_IDLE, K_ACTIVE, S_PLAY, S_STOP
VARIABLES s, mode, label, rem
vars == <<s, mode, label, rem>>
TypeOK == s \in 0..N /\ mode \in {K_IDLE, K_ACTIVE} /\ label \in {S_PLAY, S_STOP} /\ rem \in SUBSET (1..N)
Init == s = 0 /\ mode = K_IDLE /\ label = S_STOP /\ rem = 1..N
Activate == mode = K_IDLE /\ rem /= {} /\ \E p \in rem : rem' = rem \ {p} /\ s' = s + 1 /\ mode' = K_ACTIVE /\ label' = S_PLAY
Finish == mode = K_ACTIVE /\ mode' = K_IDLE /\ label' = S_STOP /\ UNCHANGED <<s, rem>>
Reset == mode = K_IDLE /\ rem = {} /\ rem' = 1..N /\ s' = 0 /\ UNCHANGED <<mode, label>>
Next == Activate \/ Finish \/ Reset \/ UNCHANGED vars
FairSpec == Init /\ [][Next]_vars /\ WF_vars(Finish) /\ WF_vars(Reset)
Inv == TypeOK /\ Cardinality(rem) + s = N
Live == [](mode = K_ACTIVE => <>(mode = K_IDLE))
=======================================================================
EOF
cat <<'EOF' > "$tmp_dir/GpuCfgValRange.cfg"
SPECIFICATION FairSpec
CONSTANTS
  N = 3
  K_IDLE = idle
  K_ACTIVE = active
  S_PLAY = "playing"
  S_STOP = "stopped"
INVARIANT Inv
PROPERTY Live
CHECK_DEADLOCK FALSE
EOF
"$bin" --gpu-report -config "$tmp_dir/GpuCfgValRange.cfg" "$tmp_dir/GpuCfgValRange.tla" > "$tmp_dir/gpucvr_rep.log" 2>&1
if ! grep -Eq 'GPU Report: ELIGIBLE \(slots=4 \(s:4, mode:2, label:2, rem:8\), bitset_states=128\)' "$tmp_dir/gpucvr_rep.log"; then
  cat "$tmp_dir/gpucvr_rep.log"
  echo 'Model-value + string cfg constants + range state var must be GPU ELIGIBLE.' >&2
  exit 1
fi
if [ "$HAS_LIVE_GPU" -eq 1 ]; then
  "$bin" --gpu -workers 2 -config "$tmp_dir/GpuCfgValRange.cfg" "$tmp_dir/GpuCfgValRange.tla" > "$tmp_dir/gpucvr_ok.log" 2>&1
  if ! grep -Eq '15 distinct states found' "$tmp_dir/gpucvr_ok.log" || ! grep -Eq 'GPU kernel time:' "$tmp_dir/gpucvr_ok.log"; then
    cat "$tmp_dir/gpucvr_ok.log"
    echo 'GpuCfgValRange must pass on GPU with exact 15 distinct states.' >&2
    exit 1
  fi
fi
cat <<'EOF' > "$tmp_dir/GpuSevenFixes.tla"
------------------------ MODULE GpuSevenFixes ------------------------
EXTENDS Naturals, FiniteSets
VARIABLES s, flag, flag2, mset, h, pair
vars == <<s, flag, flag2, mset, h, pair>>
Compute(a, b) == a + b
TypeOK == s \in 0..4 /\ flag \in BOOLEAN /\ flag2 \in BOOLEAN /\ mset \in SUBSET (1..3) /\ h \in 0..8
Init == s = 0 /\ flag = ((0 < 2) \/ (0 = 4)) /\ flag2 = ~(0 < 2) /\ mset = {i : i \in 1..3} /\ h = Compute(0, 2) /\ pair = <<0, 0>>
Step ==
  /\ s < 4
  /\ (\E x \in SUBSET {1, 2} : 1 \in x)
  /\ LET t == s + 1 IN
       /\ s' = t
       /\ flag' = ((s < 2) \/ (s = 4))
       /\ flag2' = ~(s < 2)
       /\ mset' = {i : i \in 1..3} \ {1}
       /\ h' = Compute(t, 2)
       /\ pair' = <<t, t>>
Next == Step \/ UNCHANGED vars
Spec == Init /\ [][Next]_vars
Inv == pair[1] = pair[2] /\ h = Compute(s, 2) /\ (flag \/ flag2)
======================================================================
EOF
cat <<'EOF' > "$tmp_dir/GpuSevenFixes.cfg"
SPECIFICATION Spec
INVARIANT Inv
CHECK_DEADLOCK FALSE
SPANS
  pair = 0..4
EOF
"$bin" --gpu-report -config "$tmp_dir/GpuSevenFixes.cfg" "$tmp_dir/GpuSevenFixes.tla" > "$tmp_dir/gpu7_rep.log" 2>&1
if ! grep -Eq 'GPU Report: ELIGIBLE \(slots=7' "$tmp_dir/gpu7_rep.log"; then
  cat "$tmp_dir/gpu7_rep.log"
  echo 'GpuSevenFixes (bool RHS + LET + set map + SUBSET quant + op call + tuple index) must be GPU ELIGIBLE.' >&2
  exit 1
fi
cat <<'EOF' > "$tmp_dir/GpuSlots20.tla"
---- MODULE GpuSlots20 ----
EXTENDS Naturals
VARIABLES s1, s2, s3, s4, s5, s6, s7, s8, s9, s10, s11, s12, s13, s14, s15, s16, s17, s18, s19, s20
vars == <<s1, s2, s3, s4, s5, s6, s7, s8, s9, s10, s11, s12, s13, s14, s15, s16, s17, s18, s19, s20>>
TypeOK == s1 \in 0..1 /\ s2 \in 0..1 /\ s3 \in 0..1 /\ s4 \in 0..1 /\ s5 \in 0..1 /\ s6 \in 0..1 /\ s7 \in 0..1 /\ s8 \in 0..1 /\ s9 \in 0..1 /\ s10 \in 0..1 /\ s11 \in 0..1 /\ s12 \in 0..1 /\ s13 \in 0..1 /\ s14 \in 0..1 /\ s15 \in 0..1 /\ s16 \in 0..1 /\ s17 \in 0..1 /\ s18 \in 0..1 /\ s19 \in 0..1 /\ s20 \in 0..1
Init == s1 = 0 /\ s2 = 0 /\ s3 = 0 /\ s4 = 0 /\ s5 = 0 /\ s6 = 0 /\ s7 = 0 /\ s8 = 0 /\ s9 = 0 /\ s10 = 0 /\ s11 = 0 /\ s12 = 0 /\ s13 = 0 /\ s14 = 0 /\ s15 = 0 /\ s16 = 0 /\ s17 = 0 /\ s18 = 0 /\ s19 = 0 /\ s20 = 0
Next == (s1 = 0 /\ s1' = 1 /\ UNCHANGED <<s2, s3, s4, s5, s6, s7, s8, s9, s10, s11, s12, s13, s14, s15, s16, s17, s18, s19, s20>>) \/ (s20 = 0 /\ s20' = 1 /\ UNCHANGED <<s1, s2, s3, s4, s5, s6, s7, s8, s9, s10, s11, s12, s13, s14, s15, s16, s17, s18, s19>>) \/ UNCHANGED vars
Spec == Init /\ [][Next]_vars
Inv == TypeOK
====
EOF
"$bin" --gpu-report -config "$tmp_dir/Common.cfg" "$tmp_dir/GpuSlots20.tla" > "$tmp_dir/gpu20_rep.log" 2>&1
if ! grep -Eq 'GPU Report: ELIGIBLE \(slots=20' "$tmp_dir/gpu20_rep.log"; then
  cat "$tmp_dir/gpu20_rep.log"
  echo '20-slot bounded spec must be GPU ELIGIBLE (32-slot cap).' >&2
  exit 1
fi
if [ "$HAS_LIVE_GPU" -eq 1 ]; then
  "$bin" --gpu -config "$tmp_dir/GpuSevenFixes.cfg" "$tmp_dir/GpuSevenFixes.tla" > "$tmp_dir/gpu7_ok.log" 2>&1
  if ! grep -Eq '5 distinct states found' "$tmp_dir/gpu7_ok.log" || ! grep -Eq 'GPU kernel time:' "$tmp_dir/gpu7_ok.log"; then
    cat "$tmp_dir/gpu7_ok.log"
    echo 'GpuSevenFixes must pass on GPU with 5 distinct states.' >&2
    exit 1
  fi
  "$bin" --gpu -config "$tmp_dir/Common.cfg" "$tmp_dir/GpuSlots20.tla" > "$tmp_dir/gpu20_ok.log" 2>&1
  if ! grep -Eq '4 distinct states found' "$tmp_dir/gpu20_ok.log" || ! grep -Eq 'GPU kernel time:' "$tmp_dir/gpu20_ok.log"; then
    cat "$tmp_dir/gpu20_ok.log"
    echo 'GpuSlots20 must pass on GPU with 4 distinct states.' >&2
    exit 1
  fi
fi

# 9. Four GPU gaps (041edb6 -> next): nested user-op calls with multi-slot func/set args,
#    tuple-set indexing in Inv/Next + hybrid GPU+CPU liveness, arithmetic in set maps,
#    and automatic span inference (boolean vars -> span 2, Inv v <= C -> 0..C+1).
cat <<'EOF' > "$tmp_dir/GpuNestedOp.tla"
---- MODULE GpuNestedOp ----
EXTENDS Naturals, FiniteSets
VARIABLES progress, watched, h
Helper(p) == {k \in 1..2 : p[k] > 0}
Other(p, w) == IF 1 \in w THEN p[1] ELSE p[2]
ComputeHead(p, w) == IF Helper(p) = {} THEN 0 ELSE Other(p, w)
TypeOK == progress \in [1..2 -> 0..2] /\ watched \in SUBSET (1..2) /\ h \in 0..2
Init == progress = [k \in 1..2 |-> k - 1] /\ watched = {2} /\ h = ComputeHead(progress, watched)
Step == \E k \in 1..2 : progress[k] < 2 /\ progress' = [progress EXCEPT ![k] = @ + 1] /\ watched' = watched \cup {k} /\ h' = ComputeHead(progress', watched')
Next == Step \/ UNCHANGED <<progress, watched, h>>
Inv == h = ComputeHead(progress, watched)
====
EOF
cat <<'EOF' > "$tmp_dir/GpuNestedOp.cfg"
INIT Init
NEXT Next
INVARIANT TypeOK
INVARIANT Inv
CHECK_DEADLOCK FALSE
EOF
"$bin" --gpu-report -config "$tmp_dir/GpuNestedOp.cfg" "$tmp_dir/GpuNestedOp.tla" > "$tmp_dir/gpunop_rep.log" 2>&1
if ! grep -Eq 'GPU Report: ELIGIBLE|GPU eligible: YES' "$tmp_dir/gpunop_rep.log"; then
  cat "$tmp_dir/gpunop_rep.log"
  echo 'GpuNestedOp must be GPU ELIGIBLE.' >&2
  exit 1
fi

cat <<'EOF' > "$tmp_dir/GpuTupleSet.tla"
---- MODULE GpuTupleSet ----
EXTENDS Naturals, FiniteSets
VARIABLES s, delivered
vars == <<s, delivered>>
TypeOK == s \in 0..2 /\ delivered \in SUBSET ((1..2) \X (1..2))
Init == s = 0 /\ delivered = {}
Add == s < 2 /\ s' = s + 1 /\ delivered' = delivered \cup {<<s + 1, s + 1>>}
Drop == \E d \in delivered : d[1] = 2 /\ s' = s /\ delivered' = delivered \ {<<d[1], d[2]>>}
Next == Add \/ Drop \/ UNCHANGED vars
Spec == Init /\ [][Next]_vars /\ WF_vars(Add)
Inv == \A d \in delivered : d[1] = d[2]
Live == <>(s = 2)
====
EOF
cat <<'EOF' > "$tmp_dir/GpuTupleSet.cfg"
SPECIFICATION Spec
INVARIANT TypeOK
INVARIANT Inv
PROPERTY Live
CHECK_DEADLOCK FALSE
EOF
"$bin" --gpu-report -config "$tmp_dir/GpuTupleSet.cfg" "$tmp_dir/GpuTupleSet.tla" > "$tmp_dir/gputup_rep.log" 2>&1
if ! grep -Eq 'GPU Report: ELIGIBLE \(slots=2 \(s:3, delivered:16\)' "$tmp_dir/gputup_rep.log"; then
  cat "$tmp_dir/gputup_rep.log"
  echo 'GpuTupleSet must be GPU ELIGIBLE with delivered:16.' >&2
  exit 1
fi

cat <<'EOF' > "$tmp_dir/GpuSetMapArith.tla"
---- MODULE GpuSetMapArith ----
EXTENDS Naturals, FiniteSets
VARIABLES s, f
Init == s = 0 /\ f = {i * 2 : i \in 1..3}
Next == s < 3 /\ s' = s + 1 /\ f' = {i * 2 : i \in 1..3}
Inv == s <= 3 /\ Cardinality({i * 2 : i \in 1..3}) = 3 /\ Cardinality(f) = 3 /\ (4 \in f)
====
EOF
cat <<'EOF' > "$tmp_dir/GpuSetMapArith.cfg"
INIT Init
NEXT Next
INVARIANT Inv
CHECK_DEADLOCK FALSE
EOF
"$bin" --gpu-report -config "$tmp_dir/GpuSetMapArith.cfg" "$tmp_dir/GpuSetMapArith.tla" > "$tmp_dir/gpusma_rep.log" 2>&1
if ! grep -Eq 'GPU Report: ELIGIBLE \(slots=2 \(s:5, f:8\)' "$tmp_dir/gpusma_rep.log"; then
  cat "$tmp_dir/gpusma_rep.log"
  echo 'GpuSetMapArith must be GPU ELIGIBLE with s:5, f:8.' >&2
  exit 1
fi

cat <<'EOF' > "$tmp_dir/GpuAutoSpan.tla"
---- MODULE GpuAutoSpan ----
EXTENDS Naturals
VARIABLES s, b1, b2, b3, b4, b5, b6, b7, b8
Init == s = 0 /\ b1 = FALSE /\ b2 = FALSE /\ b3 = FALSE /\ b4 = FALSE /\ b5 = FALSE /\ b6 = FALSE /\ b7 = FALSE /\ b8 = FALSE
Next ==
  \/ (s < 5 /\ s' = s + 1 /\ b1' = ~b1 /\ UNCHANGED <<b2, b3, b4, b5, b6, b7, b8>>)
  \/ (b2' = TRUE /\ UNCHANGED <<s, b1, b3, b4, b5, b6, b7, b8>>)
  \/ UNCHANGED <<s, b1, b2, b3, b4, b5, b6, b7, b8>>
Inv == s <= 5
====
EOF
cat <<'EOF' > "$tmp_dir/GpuAutoSpan.cfg"
INIT Init
NEXT Next
INVARIANT Inv
CHECK_DEADLOCK FALSE
EOF
"$bin" --gpu-report -config "$tmp_dir/GpuAutoSpan.cfg" "$tmp_dir/GpuAutoSpan.tla" > "$tmp_dir/gpuas_rep.log" 2>&1
if ! grep -Eq 'GPU Report: ELIGIBLE \(slots=9 \(s:7, b1:2, b2:2' "$tmp_dir/gpuas_rep.log"; then
  cat "$tmp_dir/gpuas_rep.log"
  echo 'GpuAutoSpan must auto-infer s:7 and boolean spans :2 without TypeOK/SPAN.' >&2
  exit 1
fi

if [ "$HAS_LIVE_GPU" -eq 1 ]; then
  "$bin" --gpu -config "$tmp_dir/GpuNestedOp.cfg" "$tmp_dir/GpuNestedOp.tla" > "$tmp_dir/gpunop_ok.log" 2>&1
  if ! grep -Eq '6 distinct states found' "$tmp_dir/gpunop_ok.log" || ! grep -Eq 'GPU kernel time:' "$tmp_dir/gpunop_ok.log"; then
    cat "$tmp_dir/gpunop_ok.log"
    echo 'GpuNestedOp must pass on GPU with 6 distinct states.' >&2
    exit 1
  fi
  "$bin" --gpu -config "$tmp_dir/GpuTupleSet.cfg" "$tmp_dir/GpuTupleSet.tla" > "$tmp_dir/gputup_ok.log" 2>&1
  if ! grep -Eq '4 distinct states found' "$tmp_dir/gputup_ok.log" || ! grep -Eq 'GPU kernel time:' "$tmp_dir/gputup_ok.log"; then
    cat "$tmp_dir/gputup_ok.log"
    echo 'GpuTupleSet must pass hybrid GPU+CPU liveness with 4 distinct states.' >&2
    exit 1
  fi
  "$bin" --gpu -config "$tmp_dir/GpuSetMapArith.cfg" "$tmp_dir/GpuSetMapArith.tla" > "$tmp_dir/gpusma_ok.log" 2>&1
  if ! grep -Eq '4 distinct states found' "$tmp_dir/gpusma_ok.log" || ! grep -Eq 'GPU kernel time:' "$tmp_dir/gpusma_ok.log"; then
    cat "$tmp_dir/gpusma_ok.log"
    echo 'GpuSetMapArith must pass on GPU with 4 distinct states.' >&2
    exit 1
  fi
  "$bin" --gpu -config "$tmp_dir/GpuAutoSpan.cfg" "$tmp_dir/GpuAutoSpan.tla" > "$tmp_dir/gpuas_ok.log" 2>&1
  if ! grep -Eq '12 distinct states found' "$tmp_dir/gpuas_ok.log" || ! grep -Eq 'GPU kernel time:' "$tmp_dir/gpuas_ok.log"; then
    cat "$tmp_dir/gpuas_ok.log"
    echo 'GpuAutoSpan must pass on GPU with 12 distinct states.' >&2
    exit 1
  fi
fi

# 10. Tuple/set literals with state vars, full set-map arithmetic/tuple/membership,
#     constant-only & quantified Inv span inference, and [default] span markers.
cat <<'EOF' > "$tmp_dir/GpuTupVarEmpty.tla"
---- MODULE GpuTupVarEmpty ----
EXTENDS Naturals
VARIABLES s, d
Init == s = 0 /\ d = {}
Step == s < 3 /\ s' = s + 1 /\ d' = d \cup {<<s, 1>>}
Next == Step \/ UNCHANGED <<s, d>>
Inv == s <= 3
====
EOF
cat <<'EOF' > "$tmp_dir/GpuTupVarEmpty.cfg"
INIT Init
NEXT Next
INVARIANT Inv
CHECK_DEADLOCK FALSE
EOF
"$bin" --gpu-report -config "$tmp_dir/GpuTupVarEmpty.cfg" "$tmp_dir/GpuTupVarEmpty.tla" > "$tmp_dir/gputve_rep.log" 2>&1
if ! grep -Eq 'GPU Report: ELIGIBLE \(slots=2 \(s:5, d:32\)' "$tmp_dir/gputve_rep.log"; then
  cat "$tmp_dir/gputve_rep.log"
  echo 'GpuTupVarEmpty must expand {<<s, 1>>} over s range and be GPU ELIGIBLE.' >&2
  exit 1
fi

cat <<'EOF' > "$tmp_dir/GpuSetMapFull.tla"
---- MODULE GpuSetMapFull ----
EXTENDS Naturals
VARIABLES s, f, g, h
Init == s = 0 /\ f = {i * 2 : i \in {1, 3, 5}} /\ g = {<<i, i * 2>> : i \in 1..3} /\ h = 0
Next == s < 2 /\ s' = s + 1 /\ h' \in {i * 2 : i \in 1..3} /\ UNCHANGED <<f, g>>
Inv == (6 \in f) /\ (\A d \in g : d[2] = d[1] * 2) /\ s <= 2
====
EOF
cat <<'EOF' > "$tmp_dir/GpuSetMapFull.cfg"
INIT Init
NEXT Next
INVARIANT Inv
CHECK_DEADLOCK FALSE
EOF
"$bin" --gpu-report -config "$tmp_dir/GpuSetMapFull.cfg" "$tmp_dir/GpuSetMapFull.tla" > "$tmp_dir/gpusmf_rep.log" 2>&1
if ! grep -Eq 'GPU Report: ELIGIBLE \(slots=4 \(s:4, f:8, g:8, h:16\[default\]\)' "$tmp_dir/gpusmf_rep.log"; then
  cat "$tmp_dir/gpusmf_rep.log"
  echo 'GpuSetMapFull must be GPU ELIGIBLE with f:8, g:8, h:16[default].' >&2
  exit 1
fi

cat <<'EOF' > "$tmp_dir/GpuSpanProbe.tla"
---- MODULE GpuSpanProbe ----
EXTENDS Naturals
VARIABLES fixed, mode, arr, dyn_if, unb
Init == fixed = 0 /\ mode = "idle" /\ arr = [k \in 1..2 |-> 0] /\ dyn_if = 0 /\ unb = 0
Step ==
  \/ (mode = "idle" /\ mode' = "run" /\ UNCHANGED <<fixed, arr, dyn_if, unb>>)
  \/ (mode = "run" /\ mode' = "done" /\ arr' = [arr EXCEPT ![1] = IF @ < 3 THEN @ + 1 ELSE @] /\ dyn_if' = (IF dyn_if < 2 THEN dyn_if + 1 ELSE dyn_if) /\ unb' = unb + 1 /\ UNCHANGED fixed)
  \/ UNCHANGED <<fixed, mode, arr, dyn_if, unb>>
Next == Step
Inv == \A k \in 1..2 : arr[k] <= 3
====
EOF
cat <<'EOF' > "$tmp_dir/GpuSpanProbe.cfg"
INIT Init
NEXT Next
INVARIANT Inv
CHECK_DEADLOCK FALSE
EOF
"$bin" --gpu-report -config "$tmp_dir/GpuSpanProbe.cfg" "$tmp_dir/GpuSpanProbe.tla" > "$tmp_dir/gpusp_rep.log" 2>&1
if ! grep -Eq 'GPU Report: ELIGIBLE \(slots=6 \(fixed:1, mode:3, arr:5, arr:5, dyn_if:3, unb:16\[default\]\)' "$tmp_dir/gpusp_rep.log"; then
  cat "$tmp_dir/gpusp_rep.log"
  echo 'GpuSpanProbe must infer fixed:1, mode:3, arr:5, arr:5, dyn_if:3 and tag unb:16[default].' >&2
  exit 1
fi

# 11. Runtime-built tuple indexing in Inv/liveness + guard-bounded counter & multi-slot Init span propagation.
cat <<'EOF' > "$tmp_dir/GpuTupInvLive.tla"
---- MODULE GpuTupInvLive ----
EXTENDS Naturals
VARIABLES s, d
vars == <<s, d>>
Init == s = 0 /\ d = {}
Step == s < 3 /\ s' = s + 1 /\ d' = d \cup {<<s, s>>}
Next == Step \/ UNCHANGED vars
Spec == Init /\ [][Next]_vars /\ WF_vars(Step)
Inv == \A x \in d : x[1] = x[2]
Live == <>(s = 3)
====
EOF
cat <<'EOF' > "$tmp_dir/GpuTupInvLive.cfg"
SPECIFICATION Spec
INVARIANT Inv
PROPERTY Live
CHECK_DEADLOCK FALSE
EOF
"$bin" --gpu-report -config "$tmp_dir/GpuTupInvLive.cfg" "$tmp_dir/GpuTupInvLive.tla" > "$tmp_dir/gputil_rep.log" 2>&1
if ! grep -Eq 'GPU Report: ELIGIBLE \(slots=2 \(s:4, d:16\)' "$tmp_dir/gputil_rep.log"; then
  cat "$tmp_dir/gputil_rep.log"
  echo 'GpuTupInvLive must infer s:4, d:16 and lower \A x \in d : x[1] = x[2].' >&2
  exit 1
fi

cat <<'EOF' > "$tmp_dir/GpuInitSpan.tla"
---- MODULE GpuInitSpan ----
EXTENDS Naturals
VARIABLES nextId, gOf, done
Init == nextId = 0 /\ gOf = [i \in 1..2 |-> 0] /\ done = FALSE
Alloc(i) == nextId < 3 /\ nextId' = nextId + 1 /\ gOf' = [gOf EXCEPT ![i] = nextId] /\ done' = TRUE
Next == (\E i \in 1..2 : Alloc(i)) \/ UNCHANGED <<nextId, gOf, done>>
Inv == \A i \in 1..2 : gOf[i] <= nextId
====
EOF
cat <<'EOF' > "$tmp_dir/GpuInitSpan.cfg"
INIT Init
NEXT Next
INVARIANT Inv
CHECK_DEADLOCK FALSE
EOF
"$bin" --gpu-report -config "$tmp_dir/GpuInitSpan.cfg" "$tmp_dir/GpuInitSpan.tla" > "$tmp_dir/gpuis_rep.log" 2>&1
if ! grep -Eq 'GPU Report: ELIGIBLE \(slots=4 \(nextId:4, gOf:4, gOf:4, done:2\)' "$tmp_dir/gpuis_rep.log"; then
  cat "$tmp_dir/gpuis_rep.log"
  echo 'GpuInitSpan must infer nextId:4, gOf:4, gOf:4, done:2 without TypeOK.' >&2
  exit 1
fi

# 12. Tuple component produced by function application f[s] indexed in invariant + hybrid liveness.
cat <<'EOF' > "$tmp_dir/GpuTupFapp.tla"
---- MODULE GpuTupFapp ----
EXTENDS Naturals
VARIABLES s, f, d
vars == <<s, f, d>>
Init == s = 0 /\ f = [k \in 0..2 |-> k] /\ d = {}
Step == s < 3 /\ s' = s + 1 /\ f' = [f EXCEPT ![0] = 2] /\ d' = d \cup {<<f[s], 1>>}
Next == Step \/ UNCHANGED vars
Spec == Init /\ [][Next]_vars /\ WF_vars(Step)
Inv == \A x \in d : x[1] <= 2 /\ x[2] = 1
Live == <>(s = 3)
====
EOF
cat <<'EOF' > "$tmp_dir/GpuTupFapp.cfg"
SPECIFICATION Spec
INVARIANT Inv
PROPERTY Live
CHECK_DEADLOCK FALSE
EOF
"$bin" --gpu-report -config "$tmp_dir/GpuTupFapp.cfg" "$tmp_dir/GpuTupFapp.tla" > "$tmp_dir/gputfa_rep.log" 2>&1
if ! grep -Eq 'GPU Report: ELIGIBLE \(slots=5 \(s:4, f:3, f:3, f:3, d:8\)' "$tmp_dir/gputfa_rep.log"; then
  cat "$tmp_dir/gputfa_rep.log"
  echo 'GpuTupFapp must infer s:4, f:3, d:8 and lower <<f[s], 1>> + Inv x[1].' >&2
  exit 1
fi

# 13. Quantified tuple mixing function application and bound var (\E p \in 1..2 : d' = d \cup {<<f[s], p>>}) + LET.
cat <<'EOF' > "$tmp_dir/GpuTupQuantFapp.tla"
---- MODULE GpuTupQuantFapp ----
EXTENDS Naturals
VARIABLES s, f, d
vars == <<s, f, d>>
Init == s = 0 /\ f = [k \in 0..2 |-> k + 1] /\ d = {}
Step == s < 3 /\ \E p \in 1..2 : LET v == f[s] IN s' = s + 1 /\ f' = f /\ d' = d \cup {<<v, p>>}
Next == Step \/ UNCHANGED vars
Spec == Init /\ [][Next]_vars /\ WF_vars(Step)
Inv == \A x \in d : x[1] >= 1 /\ x[1] <= 3 /\ x[2] >= 1 /\ x[2] <= 2
Live == <>(s = 3)
====
EOF
cat <<'EOF' > "$tmp_dir/GpuTupQuantFapp.cfg"
SPECIFICATION Spec
INVARIANT Inv
PROPERTY Live
CHECK_DEADLOCK FALSE
EOF
"$bin" --gpu-report -config "$tmp_dir/GpuTupQuantFapp.cfg" "$tmp_dir/GpuTupQuantFapp.tla" > "$tmp_dir/gputqfa_rep.log" 2>&1
if ! grep -Eq 'GPU Report: ELIGIBLE \(slots=5 \(s:4, f:3, f:3, f:3, d:64\)' "$tmp_dir/gputqfa_rep.log"; then
  cat "$tmp_dir/gputqfa_rep.log"
  echo 'GpuTupQuantFapp must infer s:4, f:3, d:64 and lower <<f[s], p>> + Inv x[1].' >&2
  exit 1
fi

# 14. Mixed model-value set + sentinel (Producers \cup {NONE}), parameterized action Deliver(i, p),
#     TypeOK in .cfg, Inv == \A d \in delivered : d[1] = d[2], and hybrid GPU+CPU liveness.
cat <<'EOF' > "$tmp_dir/GpuMixedModel.tla"
---- MODULE GpuMixedModel ----
EXTENDS Naturals
CONSTANTS Producers, NONE
VARIABLES owner, delivered
vars == <<owner, delivered>>
TypeOK == owner \in [1..2 -> Producers \cup {NONE}]
Init == owner = [i \in 1..2 |-> NONE] /\ delivered = {}
Produce(i, p) == owner[i] = NONE /\ owner' = [owner EXCEPT ![i] = p] /\ delivered' = delivered
Deliver(i, p) == owner[i] = p /\ owner' = owner /\ delivered' = delivered \cup {<<owner[i], p>>}
Next == (\E i \in 1..2, p \in Producers : Produce(i, p) \/ Deliver(i, p)) \/ UNCHANGED vars
Spec == Init /\ [][Next]_vars /\ WF_vars(\E i \in 1..2, p \in Producers : Produce(i, p))
Inv == \A d \in delivered : d[1] = d[2]
Live == <>(owner[1] /= NONE)
====
EOF
cat <<'EOF' > "$tmp_dir/GpuMixedModel.cfg"
CONSTANT Producers = {p1, p2}
CONSTANT NONE = none
SPECIFICATION Spec
INVARIANT TypeOK
INVARIANT Inv
PROPERTY Live
CHECK_DEADLOCK FALSE
EOF
"$bin" --gpu-report -config "$tmp_dir/GpuMixedModel.cfg" "$tmp_dir/GpuMixedModel.tla" > "$tmp_dir/gpumm_rep.log" 2>&1
if ! grep -Eq 'GPU Report: ELIGIBLE \(slots=3 \(owner:3, owner:3, delivered:64\)' "$tmp_dir/gpumm_rep.log"; then
  cat "$tmp_dir/gpumm_rep.log"
  echo 'GpuMixedModel must be GPU ELIGIBLE with owner:3, delivered:64.' >&2
  exit 1
fi

if [ "$HAS_LIVE_GPU" -eq 1 ]; then
  "$bin" --gpu -config "$tmp_dir/GpuTupVarEmpty.cfg" "$tmp_dir/GpuTupVarEmpty.tla" > "$tmp_dir/gputve_ok.log" 2>&1
  if ! grep -Eq '4 distinct states found' "$tmp_dir/gputve_ok.log" || ! grep -Eq 'GPU kernel time:' "$tmp_dir/gputve_ok.log"; then
    cat "$tmp_dir/gputve_ok.log"
    echo 'GpuTupVarEmpty must pass on GPU with 4 distinct states.' >&2
    exit 1
  fi
  "$bin" --gpu -config "$tmp_dir/GpuSetMapFull.cfg" "$tmp_dir/GpuSetMapFull.tla" > "$tmp_dir/gpusmf_ok.log" 2>&1
  if ! grep -Eq '7 distinct states found' "$tmp_dir/gpusmf_ok.log" || ! grep -Eq 'GPU kernel time:' "$tmp_dir/gpusmf_ok.log"; then
    cat "$tmp_dir/gpusmf_ok.log"
    echo 'GpuSetMapFull must pass on GPU with 7 distinct states.' >&2
    exit 1
  fi
  "$bin" --gpu -config "$tmp_dir/GpuSpanProbe.cfg" "$tmp_dir/GpuSpanProbe.tla" > "$tmp_dir/gpusp_ok.log" 2>&1
  if ! grep -Eq '3 distinct states found' "$tmp_dir/gpusp_ok.log" || ! grep -Eq 'GPU kernel time:' "$tmp_dir/gpusp_ok.log"; then
    cat "$tmp_dir/gpusp_ok.log"
    echo 'GpuSpanProbe must pass on GPU with 3 distinct states.' >&2
    exit 1
  fi
  "$bin" --gpu -config "$tmp_dir/GpuTupInvLive.cfg" "$tmp_dir/GpuTupInvLive.tla" > "$tmp_dir/gputil_ok.log" 2>&1
  if ! grep -Eq '4 distinct states found' "$tmp_dir/gputil_ok.log" || ! grep -Eq 'GPU kernel time:' "$tmp_dir/gputil_ok.log"; then
    cat "$tmp_dir/gputil_ok.log"
    echo 'GpuTupInvLive must pass hybrid GPU+CPU liveness with 4 distinct states.' >&2
    exit 1
  fi
  "$bin" --gpu -config "$tmp_dir/GpuInitSpan.cfg" "$tmp_dir/GpuInitSpan.tla" > "$tmp_dir/gpuis_ok.log" 2>&1
  if ! grep -Eq '8 distinct states found' "$tmp_dir/gpuis_ok.log" || ! grep -Eq 'GPU kernel time:' "$tmp_dir/gpuis_ok.log"; then
    cat "$tmp_dir/gpuis_ok.log"
    echo 'GpuInitSpan must pass on GPU with 8 distinct states.' >&2
    exit 1
  fi
  "$bin" --gpu -config "$tmp_dir/GpuTupFapp.cfg" "$tmp_dir/GpuTupFapp.tla" > "$tmp_dir/gputfa_ok.log" 2>&1
  if ! grep -Eq '4 distinct states found' "$tmp_dir/gputfa_ok.log" || ! grep -Eq 'GPU kernel time:' "$tmp_dir/gputfa_ok.log"; then
    cat "$tmp_dir/gputfa_ok.log"
    echo 'GpuTupFapp must pass hybrid GPU+CPU liveness with 4 distinct states.' >&2
    exit 1
  fi
  "$bin" --gpu -config "$tmp_dir/GpuTupQuantFapp.cfg" "$tmp_dir/GpuTupQuantFapp.tla" > "$tmp_dir/gputqfa_ok.log" 2>&1
  if ! grep -Eq '15 distinct states found' "$tmp_dir/gputqfa_ok.log" || ! grep -Eq 'GPU kernel time:' "$tmp_dir/gputqfa_ok.log"; then
    cat "$tmp_dir/gputqfa_ok.log"
    echo 'GpuTupQuantFapp must pass hybrid GPU+CPU liveness with 15 distinct states.' >&2
    exit 1
  fi
  "$bin" --gpu -config "$tmp_dir/GpuMixedModel.cfg" "$tmp_dir/GpuMixedModel.tla" > "$tmp_dir/gpumm_ok.log" 2>&1
  if ! grep -Eq '21 distinct states found' "$tmp_dir/gpumm_ok.log" || ! grep -Eq 'GPU kernel time:' "$tmp_dir/gpumm_ok.log"; then
    cat "$tmp_dir/gpumm_ok.log"
    echo 'GpuMixedModel must pass hybrid GPU+CPU liveness with 21 distinct states.' >&2
    exit 1
  fi
fi

# 33. Parameterized operator scan must not clobber in-context scan_call ranges (Item A)
cat <<'EOF' > "$tmp_dir/GpuItemA.tla"
---- MODULE GpuItemA ----
EXTENDS Naturals
CONSTANTS Producers, NoProducer
VARIABLES routes, inflight, delivered
Init == routes = [i \in 1..2 |-> NoProducer] /\ inflight = {} /\ delivered = {}
SetRoute(p, i) == routes' = [routes EXCEPT ![i] = p] /\ UNCHANGED <<inflight, delivered>>
Send(p, i) == inflight' = inflight \cup {<<p, i>>} /\ UNCHANGED <<routes, delivered>>
Deliver(p, i) ==
  /\ <<p, i>> \in inflight
  /\ routes[i] /= NoProducer
  /\ delivered' = delivered \cup {<<routes[i], p>>}
  /\ inflight' = inflight \ {<<p, i>>}
  /\ routes' = routes
Next == \E p \in Producers, i \in 1..2 : SetRoute(p, i) \/ Send(p, i) \/ Deliver(p, i)
Inv == \A d \in delivered : d[1] = d[2]
====
EOF
cat <<'EOF' > "$tmp_dir/GpuItemA.cfg"
CONSTANT Producers = {p1, p2}
CONSTANT NoProducer = none
INIT Init
NEXT Next
INVARIANT Inv
CHECK_DEADLOCK FALSE
EOF
"$bin" --gpu-report -config "$tmp_dir/GpuItemA.cfg" "$tmp_dir/GpuItemA.tla" > "$tmp_dir/gpuia_rep.log" 2>&1
if ! grep -Eq 'GPU Report: ELIGIBLE \(slots=4 \(routes:3, routes:3, inflight:16, delivered:64\), bitset_states=9216\)' "$tmp_dir/gpuia_rep.log"; then
  cat "$tmp_dir/gpuia_rep.log"
  echo 'GpuItemA must be GPU ELIGIBLE with routes:3, inflight:16, delivered:64.' >&2
  exit 1
fi
"$bin" --gpu-report=json -config "$tmp_dir/GpuItemA.cfg" "$tmp_dir/GpuItemA.tla" > "$tmp_dir/gpuia_rep.json"
if ! grep -Eq '"eligible":true.*"bitset_states":9216.*"name":"routes\[0\]","span":3,"defaulted":false.*"blockers":\[\]' "$tmp_dir/gpuia_rep.json"; then
  cat "$tmp_dir/gpuia_rep.json"
  echo 'GpuItemA --gpu-report=json output mismatch.' >&2
  exit 1
fi

# 34. Parameterized Write/Evict must keep tight spans without blobs:65536 blowup (Item B)
cat <<'EOF' > "$tmp_dir/GpuItemB.tla"
---- MODULE GpuItemB ----
EXTENDS Naturals, FiniteSets
CONSTANTS Pieces, Blobs
VARIABLES pieceBlob, blobs, used
Init == pieceBlob = [p \in Pieces |-> 0] /\ blobs = {} /\ used = {}
Write(p, b) ==
  /\ b \notin used
  /\ pieceBlob' = [pieceBlob EXCEPT ![p] = b]
  /\ blobs' = blobs \cup {b}
  /\ used' = used \cup {b}
Evict(p) ==
  /\ pieceBlob[p] # 0
  /\ blobs' = blobs \ {pieceBlob[p]}
  /\ pieceBlob' = [pieceBlob EXCEPT ![p] = 0]
  /\ used' = used
Next ==
  \/ \E p \in Pieces, b \in Blobs : Write(p, b)
  \/ \E p \in Pieces : Evict(p)
Inv == \A p \in Pieces : pieceBlob[p] = 0 \/ pieceBlob[p] \in used
====
EOF
cat <<'EOF' > "$tmp_dir/GpuItemB.cfg"
CONSTANTS
  Pieces = {1, 2, 3}
  Blobs = {1, 2, 3, 4}
INIT Init
NEXT Next
INVARIANT Inv
CHECK_DEADLOCK FALSE
EOF
"$bin" --gpu-report -config "$tmp_dir/GpuItemB.cfg" "$tmp_dir/GpuItemB.tla" > "$tmp_dir/gpuib_rep.log" 2>&1
if ! grep -Eq 'GPU Report: ELIGIBLE \(slots=5 \(pieceBlob:5, pieceBlob:5, pieceBlob:5, blobs:16, used:16\), bitset_states=32000\)' "$tmp_dir/gpuib_rep.log"; then
  cat "$tmp_dir/gpuib_rep.log"
  echo 'GpuItemB must be GPU ELIGIBLE with pieceBlob:5, blobs:16, used:16.' >&2
  exit 1
fi
if [ "$HAS_LIVE_GPU" -eq 1 ]; then
  "$bin" --gpu -config "$tmp_dir/GpuItemB.cfg" "$tmp_dir/GpuItemB.tla" > "$tmp_dir/gpuib_ok.log" 2>&1
  if ! grep -Eq '786 distinct states found' "$tmp_dir/gpuib_ok.log" || ! grep -Eq 'GPU kernel time:' "$tmp_dir/gpuib_ok.log"; then
    cat "$tmp_dir/gpuib_ok.log"
    echo 'GpuItemB must pass on GPU with 786 distinct states.' >&2
    exit 1
  fi
fi

# 35. Multi-blocker --gpu-report and --gpu-report=json / -json (Item C)
cat <<'EOF' > "$tmp_dir/GpuMultiBlk.tla"
---- MODULE GpuMultiBlk ----
EXTENDS Naturals, Sequences
VARIABLES x, y
Init == x = 0 /\ y = 0
Act1 == x < 3 /\ x' = Len(<<x, y>>) /\ y' = y
Act2 == y < 3 /\ y' = Head(<<1, 2>>) /\ x' = x
Next == Act1 \/ Act2
Inv == Tail(<<1, 2>>) = <<2>>
====
EOF
cat <<'EOF' > "$tmp_dir/GpuMultiBlk.cfg"
INIT Init
NEXT Next
INVARIANT Inv
EOF
set +e
"$bin" --gpu-report -config "$tmp_dir/GpuMultiBlk.cfg" "$tmp_dir/GpuMultiBlk.tla" > "$tmp_dir/gpumb_rep.log" 2>&1
mb_rc=$?
"$bin" --gpu-report -json -config "$tmp_dir/GpuMultiBlk.cfg" "$tmp_dir/GpuMultiBlk.tla" > "$tmp_dir/gpumb_rep.json"
mb_jrc=$?
set -e
if [ "$mb_rc" -ne 1 ] || [ "$mb_jrc" -ne 1 ]; then
  echo "GpuMultiBlk must exit 1 (got plain=$mb_rc json=$mb_jrc)." >&2
  exit 1
fi
if ! grep -Eq 'Blocker 1: unsupported operator call in Act1 at line 5' "$tmp_dir/gpumb_rep.log" || \
   ! grep -Eq 'Blocker 2: unsupported operator call in Act2 at line 6' "$tmp_dir/gpumb_rep.log" || \
   ! grep -Eq 'Blocker 3: unsupported operator call in Inv at line 8' "$tmp_dir/gpumb_rep.log"; then
  cat "$tmp_dir/gpumb_rep.log"
  echo 'GpuMultiBlk plain --gpu-report must list all 3 blockers.' >&2
  exit 1
fi
if ! grep -Eq '"eligible":false.*"operator":"Act1","line":5.*"operator":"Act2","line":6.*"operator":"Inv","line":8' "$tmp_dir/gpumb_rep.json"; then
  cat "$tmp_dir/gpumb_rep.json"
  echo 'GpuMultiBlk --gpu-report -json must list all 3 blockers in JSON.' >&2
  exit 1
fi

# 36. Fixed-domain function of sets (per-element bitmasks + hybrid GPU+CPU liveness)
cat <<'EOF' > "$tmp_dir/GpuFuncSet.tla"
---- MODULE GpuFuncSet ----
EXTENDS Naturals, FiniteSets
VARIABLES s, f
Init == s = 1 /\ f = [i \in 1..2 |-> {}]
Add == s \in 1..2 /\ f' = [f EXCEPT ![s] = @ \cup {1, 2}] /\ s' = IF s = 1 THEN 2 ELSE 1
Rem == 1 \in f[s] /\ f' = [f EXCEPT ![s] = @ \ {1}] /\ s' = s
ChkEq == f[s] = {2} /\ f' = [f EXCEPT ![s] = {}] /\ s' = s
Next == Add \/ Rem \/ ChkEq
Inv == f \in [1..2 -> SUBSET (1..2)] /\ Cardinality(f[s]) <= 2 /\ (\A x \in f[s] : x \in 1..2)
Spec == Init /\ [][Next]_<<s, f>> /\ WF_<<s, f>>(Add)
Live == <>(f[1] = {1, 2})
====
EOF
cat <<'EOF' > "$tmp_dir/GpuFuncSet.cfg"
SPECIFICATION Spec
INVARIANT Inv
PROPERTY Live
CHECK_DEADLOCK FALSE
EOF
"$bin" --gpu-report=json -config "$tmp_dir/GpuFuncSet.cfg" "$tmp_dir/GpuFuncSet.tla" > "$tmp_dir/gpufs_rep.json"
if ! grep -Eq '"eligible":true.*"bitset_states":32.*"name":"f\[0\]","span":4,"defaulted":false.*"name":"f\[1\]","span":4,"defaulted":false.*"blockers":\[\]' "$tmp_dir/gpufs_rep.json"; then
  cat "$tmp_dir/gpufs_rep.json"
  echo 'GpuFuncSet must be GPU ELIGIBLE with f[0]:4, f[1]:4.' >&2
  exit 1
fi
if [ "$HAS_LIVE_GPU" -eq 1 ]; then
  "$bin" --gpu -config "$tmp_dir/GpuFuncSet.cfg" "$tmp_dir/GpuFuncSet.tla" > "$tmp_dir/gpufs_ok.log" 2>&1
  if ! grep -Eq '7 distinct states found' "$tmp_dir/gpufs_ok.log" || ! grep -Eq 'GPU kernel time:' "$tmp_dir/gpufs_ok.log"; then
    cat "$tmp_dir/gpufs_ok.log"
    echo 'GpuFuncSet must pass hybrid GPU+CPU liveness with 7 distinct states.' >&2
    exit 1
  fi
fi

# 37. Guard-bounded nested IF and multi-slot function EXCEPT counter span inference
cat <<'EOF' > "$tmp_dir/GpuGuardIf.tla"
---- MODULE GpuGuardIf ----
EXTENDS Naturals
VARIABLES waitT, waitT2, waitF, mode
Init == waitT = 0 /\ waitT2 = 0 /\ waitF = [i \in 1..2 |-> 0] /\ mode = 0
Tick ==
  /\ waitT' = IF waitT < 3 THEN waitT + 1 ELSE waitT
  /\ waitT2' = IF mode = 1 THEN 0 ELSE IF waitT2 < 3 THEN waitT2 + 1 ELSE waitT2
  /\ waitF' = [waitF EXCEPT ![1] = IF @ < 3 THEN @ + 1 ELSE @]
  /\ mode' = IF mode = 0 THEN 1 ELSE 0
Reset == waitT' = 0 /\ waitT2' = 0 /\ waitF' = [i \in 1..2 |-> 0] /\ mode' = 0
Next == Tick \/ Reset
====
EOF
cat <<'EOF' > "$tmp_dir/GpuGuardIf.cfg"
INIT Init
NEXT Next
CHECK_DEADLOCK FALSE
EOF
"$bin" --gpu-report=json -config "$tmp_dir/GpuGuardIf.cfg" "$tmp_dir/GpuGuardIf.tla" > "$tmp_dir/gpugif_rep.json"
if ! grep -Eq '"eligible":true.*"bitset_states":512.*"name":"waitT","span":4,"defaulted":false.*"name":"waitT2","span":4,"defaulted":false.*"name":"waitF\[0\]","span":4,"defaulted":false.*"name":"waitF\[1\]","span":4,"defaulted":false' "$tmp_dir/gpugif_rep.json"; then
  cat "$tmp_dir/gpugif_rep.json"
  echo 'GpuGuardIf must infer span 4 (defaulted:false) for waitT, waitT2, waitF[0], waitF[1].' >&2
  exit 1
fi
if [ "$HAS_LIVE_GPU" -eq 1 ]; then
  "$bin" --gpu -config "$tmp_dir/GpuGuardIf.cfg" "$tmp_dir/GpuGuardIf.tla" > "$tmp_dir/gpugif_ok.log" 2>&1
  if ! grep -Eq '5 distinct states found' "$tmp_dir/gpugif_ok.log" || ! grep -Eq 'GPU kernel time:' "$tmp_dir/gpugif_ok.log"; then
    cat "$tmp_dir/gpugif_ok.log"
    echo 'GpuGuardIf must pass on GPU with 5 distinct states.' >&2
    exit 1
  fi
fi

echo 'Upstream fixes regressions passed.'
