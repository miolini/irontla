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
echo 'Upstream fixes regressions passed.'
