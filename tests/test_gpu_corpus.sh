#!/usr/bin/env bash
set -euo pipefail

BIN="${BIN:-./build/irontla}"
CORPUS_DIR="$(cd "$(dirname "$0")/gpu_corpus" && pwd)"

if [ ! -x "$BIN" ]; then
  echo "ERROR: $BIN not found. Run 'make' first." >&2
  exit 1
fi

pass=0
fail=0
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/irontla-gpucorpus-XXXXXX")"
trap 'rm -rf "$tmp_dir"' EXIT

echo "=== IronTLA GPU Regression Corpus ($CORPUS_DIR) ==="
for tla in "$CORPUS_DIR"/*.tla; do
  [ -f "$tla" ] || continue
  base="$(basename "$tla" .tla)"
  cfg="$CORPUS_DIR/$base.cfg"
  exp="$CORPUS_DIR/$base.expect"
  if [ ! -f "$cfg" ]; then
    echo "  [FAIL] $base (missing $base.cfg)" >&2
    fail=$((fail + 1))
    continue
  fi

  exp_eligible="true"
  exp_max_bs=""
  exp_distinct=""
  exp_exit=""
  if [ -f "$exp" ]; then
    while IFS='=' read -r k v; do
      k="$(printf '%s' "$k" | tr -d '[:space:]')"
      v="$(printf '%s' "${v%%#*}" | tr -d '[:space:]')"
      [ -z "$k" ] && continue
      case "$k" in
        eligible) exp_eligible="$v" ;;
        max_bitset_states) exp_max_bs="$v" ;;
        distinct) exp_distinct="$v" ;;
        exit) exp_exit="$v" ;;
      esac
    done < "$exp"
  fi

  jout="$tmp_dir/$base.json"
  set +e
  "$BIN" --gpu-report=json -config "$cfg" "$tla" > "$jout"
  jrc=$?
  set -e

  if [ "$exp_eligible" = "true" ]; then
    if [ "$jrc" -ne 0 ] || ! rg -q '"eligible":true' "$jout"; then
      echo "  [FAIL] $base (expected eligible=true/rc=0, got rc=$jrc: $(cat "$jout"))" >&2
      fail=$((fail + 1))
      continue
    fi
  else
    if [ "$jrc" -ne 1 ] || ! rg -q '"eligible":false' "$jout"; then
      echo "  [FAIL] $base (expected eligible=false/rc=1, got rc=$jrc: $(cat "$jout"))" >&2
      fail=$((fail + 1))
      continue
    fi
    echo "  [PASS] $base (ineligible as expected, rc=1)"
    pass=$((pass + 1))
    continue
  fi

  bs="$(sed -n 's/.*"bitset_states":\([0-9][0-9]*\).*/\1/p' "$jout")"
  if [ -n "$exp_max_bs" ] && [ -n "$bs" ] && [ "$bs" -gt "$exp_max_bs" ]; then
    echo "  [FAIL] $base (bitset_states=$bs > max_bitset_states=$exp_max_bs)" >&2
    fail=$((fail + 1))
    continue
  fi

  if [ -x ./build/irontla-gpu-runner ]; then
    glog="$tmp_dir/$base.gpu.log"
    clog="$tmp_dir/$base.cpu.log"
    set +e
    "$BIN" --gpu -config "$cfg" "$tla" > "$glog" 2>&1
    grc=$?
    "$BIN" -config "$cfg" "$tla" > "$clog" 2>&1
    crc=$?
    set -e
    gdist="$(sed -n 's/.*, \([0-9][0-9]*\) distinct states found.*/\1/p' "$glog" | tail -n 1)"
    cdist="$(sed -n 's/.*, \([0-9][0-9]*\) distinct states found.*/\1/p' "$clog" | tail -n 1)"
    if ! rg -q 'GPU kernel time:' "$glog"; then
      echo "  [FAIL] $base (did not execute GPU kernel)" >&2
      fail=$((fail + 1))
      continue
    fi
    if [ "$grc" -ne "$crc" ] || [ "$gdist" != "$cdist" ]; then
      echo "  [FAIL] $base (GPU rc=$grc/distinct=$gdist != CPU rc=$crc/distinct=$cdist)" >&2
      fail=$((fail + 1))
      continue
    fi
    if [ -n "$exp_exit" ] && [ "$grc" -ne "$exp_exit" ]; then
      echo "  [FAIL] $base (expected exit=$exp_exit, got $grc)" >&2
      fail=$((fail + 1))
      continue
    fi
    if [ -n "$exp_distinct" ] && [ "$gdist" != "$exp_distinct" ]; then
      echo "  [FAIL] $base (expected distinct=$exp_distinct, got $gdist)" >&2
      fail=$((fail + 1))
      continue
    fi
    echo "  [PASS] $base (eligible=true, bitset=$bs, distinct=$gdist, GPU==CPU)"
  else
    echo "  [PASS] $base (eligible=true, bitset=$bs, report-only)"
  fi
  pass=$((pass + 1))
done

echo "------------------------------------------------------------"
echo "GPU Corpus Summary: $pass passed, $fail failed."
[ "$fail" -eq 0 ]
