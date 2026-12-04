#!/usr/bin/env bash
# Comprehensive parallel differential sweep of ALL runnable models in
# vendor/tla-examples/specifications/: Official Java TLC v1.7.4 vs IronTLA.
#
# Usage:
#   ./tests/test_examples_full.sh [--timeout 10] [--jobs 8] [--only-iron]

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

JAVA_BIN="${JAVA_BIN:-/opt/homebrew/opt/openjdk/bin/java}"
TLC_JAR="${TLC_JAR:-vendor/tla2tools.jar}"
IRON_BIN="${IRONTLA_BIN:-./build/irontla}"
TIMEOUT_SECS=10
JOBS=8
OUT_JSON="tests/examples_sweep.json"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --timeout) TIMEOUT_SECS="$2"; shift 2 ;;
    --jobs) JOBS="$2"; shift 2 ;;
    --bin) IRON_BIN="$2"; shift 2 ;;
    --json) OUT_JSON="$2"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

python3 - "$JAVA_BIN" "$TLC_JAR" "$IRON_BIN" "$TIMEOUT_SECS" "$JOBS" "$OUT_JSON" <<'PYEOF'
import collections
import concurrent.futures
import glob
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

java_bin, tlc_jar, iron_bin, timeout_s, jobs, out_json = (
    sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), int(sys.argv[5]), sys.argv[6]
)

def is_skipped_name(path):
    base = os.path.basename(path)
    if base.startswith("AP"):
        return True
    for suf in ("_proof.tla", "_anim.tla", "_json.tla", "_stats.tla", "_TTrace_", "Apalache"):
        if suf in base:
            return True
    return False

# 1. Discover all (tla, cfg) pairs from manifest.json + directory scan
seen = set()
models = []
model_modes = {}

for mp in sorted(glob.glob("vendor/tla-examples/specifications/**/manifest.json", recursive=True)):
    try:
        d = json.load(open(mp))
    except Exception:
        continue
    for mod in d.get("modules", []):
        tla_rel = mod.get("path", "")
        if not tla_rel or not tla_rel.endswith(".tla"):
            continue
        tla = os.path.normpath(os.path.join("vendor/tla-examples", tla_rel))
        if not os.path.exists(tla) or is_skipped_name(tla):
            continue
        for mdl in mod.get("models", []):
            cfg_rel = mdl.get("path", "")
            if not cfg_rel or not cfg_rel.endswith(".cfg"):
                continue
            cfg = os.path.normpath(os.path.join("vendor/tla-examples", cfg_rel))
            if not os.path.exists(cfg) or is_skipped_name(cfg):
                continue
            mode_val = mdl.get("mode", "")
            if mode_val == "generate":
                model_modes[cfg] = ["-generate", "num=5", "-depth", "20"]
            elif isinstance(mode_val, dict) and "simulate" in mode_val:
                model_modes[cfg] = ["-simulate", "num=5", "-depth", "20"]
            key = (tla, cfg)
            if key not in seen:
                seen.add(key)
                rel = os.path.relpath(cfg, "vendor/tla-examples/specifications")
                models.append((rel[:-4], tla, cfg))

# Also scan for any .cfg that has a matching .tla in the same directory
for cfg in sorted(glob.glob("vendor/tla-examples/specifications/**/*.cfg", recursive=True)):
    cfg = os.path.normpath(cfg)
    if is_skipped_name(cfg):
        continue
    tla = cfg[:-4] + ".tla"
    if not os.path.exists(tla) or is_skipped_name(tla):
        continue
    key = (tla, cfg)
    if key not in seen:
        seen.add(key)
        rel = os.path.relpath(cfg, "vendor/tla-examples/specifications")
        models.append((rel[:-4], tla, cfg))

print(f"Discovered {len(models)} runnable (spec, cfg) models in vendor/tla-examples/specifications/ (jobs={jobs}, timeout={timeout_s}s)")

def parse_distinct(out):
    m = re.findall(r"([\d,]+)\s+distinct states found", out)
    return int(m[-1].replace(",", "")) if m else None

def run_one(item):
    label, tla, cfg = item
    mode_flags = model_modes.get(cfg, [])
    # Run Java TLC first
    md = tempfile.mkdtemp(prefix="fsweep_tlc_")
    tlc_rc, tlc_dist, tlc_note = None, None, ""
    try:
        p = subprocess.run(
            [java_bin, "-XX:+UseParallelGC", "-cp", tlc_jar, "tlc2.TLC",
             "-workers", "1", *mode_flags, "-cleanup", "-metadir", md, "-config", cfg, tla],
            capture_output=True, text=True, timeout=timeout_s
        )
        tlc_rc = p.returncode
        tlc_dist = parse_distinct(p.stdout)
        if tlc_rc not in (0, 11, 12, 13):
            comb = p.stdout + "\n" + p.stderr
            if "TLAPS" in comb:
                tlc_note = "needs_TLAPS"
            elif "Cannot find source file for module" in comb:
                m = re.search(r"Cannot find source file for module (\S+)", comb)
                tlc_note = f"needs_mod:{m.group(1)}" if m else "missing_mod"
            else:
                tlc_note = f"tlc_err_{tlc_rc}"
    except subprocess.TimeoutExpired:
        tlc_rc = -1
        tlc_note = "tlc_timeout"
    finally:
        shutil.rmtree(md, ignore_errors=True)

    # Always run IronTLA if Java TLC succeeded/violated OR if Java TLC timed out?
    # For fast, accurate differential parity: test IronTLA on all models where Java TLC completed in <= timeout_s
    # (and also test IronTLA on needs_mod models that are stdlib/community modules IronTLA has built-in!).
    run_iron = (tlc_rc in (0, 11, 12, 13)) or tlc_note.startswith("needs_mod:")
    ir_rc, ir_dist, ir_ms, ir_err = None, None, 0.0, ""
    if run_iron:
        t0 = time.perf_counter()
        try:
            p2 = subprocess.run(
                [iron_bin, "-workers", "1", *mode_flags, "-cleanup", "-config", cfg, tla],
                capture_output=True, text=True, timeout=timeout_s
            )
            ir_rc = p2.returncode
            ir_dist = parse_distinct(p2.stdout)
            err_lines = [l.strip() for l in (p2.stderr + "\n" + p2.stdout).splitlines() if "Error:" in l or "SANY" in l or "Unsupported" in l or "Undefined" in l or "Parse" in l or "Lexical" in l]
            ir_err = err_lines[-1][:140] if err_lines else (p2.stderr.strip().splitlines()[-1][:140] if p2.stderr.strip() else "")
        except subprocess.TimeoutExpired:
            ir_rc = -1
            ir_err = "IRON_TIMEOUT"
        ir_ms = (time.perf_counter() - t0) * 1000.0

    # Classify
    if tlc_rc not in (0, 11, 12, 13):
        if run_iron and ir_rc in (0, 11, 12, 13):
            verdict = "IRON_ONLY_OK"
        else:
            verdict = "TLC_SKIP"
    else:
        is_rand = ("Random" in label) or bool(mode_flags)
        ok = (ir_rc == tlc_rc) and (tlc_rc != 0 or is_rand or ir_dist == tlc_dist)
        verdict = "PASS" if ok else "FAIL"

    return {
        "label": label, "tla": tla, "cfg": cfg,
        "verdict": verdict,
        "tlc_rc": tlc_rc, "tlc_dist": tlc_dist, "tlc_note": tlc_note,
        "ir_rc": ir_rc, "ir_dist": ir_dist, "ir_ms": round(ir_ms, 1), "ir_err": ir_err,
    }

t_start = time.perf_counter()
with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as ex:
    rows = list(ex.map(run_one, models))
elapsed = time.perf_counter() - t_start

passed = [r for r in rows if r["verdict"] == "PASS"]
failed = [r for r in rows if r["verdict"] == "FAIL"]
iron_only = [r for r in rows if r["verdict"] == "IRON_ONLY_OK"]
skipped = [r for r in rows if r["verdict"] == "TLC_SKIP"]

with open(out_json, "w") as f:
    json.dump({
        "total_discovered": len(rows),
        "tlc_completed": len(passed) + len(failed),
        "passed": len(passed),
        "failed": len(failed),
        "iron_only_ok": len(iron_only),
        "tlc_skipped": len(skipped),
        "elapsed_s": round(elapsed, 1),
        "rows": rows,
    }, f, indent=2)
    f.write("\n")

print(f"\n=== FULL CORPUS SWEEP COMPLETE in {elapsed:.1f}s ===")
print(f"Discovered:    {len(rows)}")
print(f"TLC completed: {len(passed) + len(failed)}  -->  IronTLA PASS: {len(passed)}/{len(passed)+len(failed)} ({100.0*len(passed)/max(1,len(passed)+len(failed)):.1f}%), FAIL: {len(failed)}")
print(f"IronTLA-only:  {len(iron_only)} (specs where TLC lacked CommunityModules but IronTLA ran cleanly)")
print(f"TLC skipped:   {len(skipped)} (timeout={sum(1 for r in skipped if r['tlc_note']=='tlc_timeout')}, TLAPS={sum(1 for r in skipped if r['tlc_note']=='needs_TLAPS')}, other={sum(1 for r in skipped if r['tlc_note'] not in ('tlc_timeout','needs_TLAPS'))})")

# Categorize failures
def cat_fail(r):
    e = r["ir_err"]
    rc = r["ir_rc"]
    if rc == -1: return "TIMEOUT"
    if rc < 0 or rc == 139 or rc == 134: return f"CRASH(rc={rc})"
    if rc == 150 or "Lexical" in e or "Parse" in e or "SANY" in e: return "PARSER/LEXER"
    if rc == 151 or "Configuration" in e or "bind constants" in e: return "CONFIG/BIND"
    if rc == 75 or rc == 76 or "Undefined" in e or "Unsupported" in e or "Failed to evaluate" in e: return "EVAL"
    if r["ir_rc"] != r["tlc_rc"]: return f"RC_MISMATCH({rc}!={r['tlc_rc']})"
    return "DISTINCT_MISMATCH"

by_cat = collections.defaultdict(list)
for r in failed:
    by_cat[cat_fail(r)].append(r)

print("\n=== FAILURE BREAKDOWN BY CATEGORY ===")
for cat, items in sorted(by_cat.items(), key=lambda kv: -len(kv[1])):
    print(f"\n[{cat}] ({len(items)} models):")
    for r in items:
        print(f"  - {r['label']:48s} | rc={r['ir_rc']}/{r['tlc_rc']} dist={r['ir_dist']}/{r['tlc_dist']} | {r['ir_err']}")
PYEOF
