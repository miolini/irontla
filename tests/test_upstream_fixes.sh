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
echo 'Upstream fixes regressions passed.'
