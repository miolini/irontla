#!/usr/bin/env bash
# Regression for GitHub issue 1, including the reporter's complete model.
set -euo pipefail
cd "$(dirname "$0")/.."
bin="${IRONTLA_BIN:-./build/irontla}"

"$bin" -workers 1 -cleanup -config tests/fixtures/Issue1Scope.cfg tests/fixtures/Issue1Scope.tla
output=$("$bin" -workers 1 -cleanup -config tests/fixtures/chandy_lamport_issue1/spec.cfg tests/fixtures/chandy_lamport_issue1/spec.tla)
printf '%s\n' "$output"
grep -Fq 'Model checking completed. No error has been found.' <<< "$output"
grep -Fq '2399005 states generated, 453177 distinct states found, 0 states left on queue.' <<< "$output"
grep -Fq 'The depth of the complete state graph search is 27.' <<< "$output"
echo 'Issue 1 regression passed.'
