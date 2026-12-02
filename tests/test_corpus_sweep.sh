#!/usr/bin/env bash
# Differential sweep of official tlaplus/Examples specs: Java TLC vs IronTLA.
# Discovers self-contained .tla/.cfg pairs with small/medium state spaces (<=5s timeout).
# Usage: ./tests/test_corpus_sweep.sh [--timeout 5] [--max 40]

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

JAVA_BIN="${JAVA_BIN:-/opt/homebrew/opt/openjdk/bin/java}"
TLC_JAR="${TLC_JAR:-vendor/tla2tools.jar}"
IRON_BIN="${IRONTLA_BIN:-./build/irontla}"
TIMEOUT_SECS=5
MAX_SPECS=40

while [[ $# -gt 0 ]]; do
  case "$1" in
    --timeout) TIMEOUT_SECS="$2"; shift 2 ;;
    --max) MAX_SPECS="$2"; shift 2 ;;
    --bin) IRON_BIN="$2"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

python3 - "$JAVA_BIN" "$TLC_JAR" "$IRON_BIN" "$TIMEOUT_SECS" "$MAX_SPECS" <<'PYEOF'
import glob, json, os, re, shutil, subprocess, sys, tempfile, time

java_bin, tlc_jar, iron_bin, timeout_s, max_specs = (
    sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), int(sys.argv[5])
)

# Collect candidate (name, tla, cfg) from manifest.json files across vendor/tla-examples
golden_specs = set()
if os.path.exists("tests/golden/manifest.json"):
    gm = json.load(open("tests/golden/manifest.json"))
    for c in gm["cases"]:
        golden_specs.add((os.path.normpath(c["spec"]), os.path.normpath(c["config"])))

cands = []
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
        if not os.path.exists(tla):
            continue
        # Skip Apalache-only specs (AP*.tla) and proof-only files
        base = os.path.basename(tla)
        if base.startswith("AP") or "_proof" in base or "_anim" in base or "_json" in base:
            continue
        for mdl in mod.get("models", []):
            cfg_rel = mdl.get("path", "")
            if not cfg_rel or not cfg_rel.endswith(".cfg"):
                continue
            cfg = os.path.normpath(os.path.join("vendor/tla-examples", cfg_rel))
            if not os.path.exists(cfg):
                continue
            dist = mdl.get("distinctStates")
            if dist is not None:
                try:
                    if int(dist) > 15000:
                        continue
                except Exception:
                    pass
            if (tla, cfg) in golden_specs:
                continue
            label = f"{os.path.basename(os.path.dirname(tla))}/{os.path.splitext(os.path.basename(cfg))[0]}"
            cands.append((label, tla, cfg))

cands = cands[:max_specs]
print(f"Sweeping {len(cands)} additional official tlaplus/Examples models (timeout={timeout_s}s each)...")
print(f"{'MODEL':42s} | {'STATUS':10s} | {'RC':5s} | {'DISTINCT':13s} | {'IRON ms':8s}")
print("-" * 90)

exact_pass = 0
tlc_skip = 0
mismatches = []

def parse_distinct(out):
    m = re.findall(r"([\d,]+)\s+distinct states found", out)
    return int(m[-1].replace(",", "")) if m else None

for label, tla, cfg in cands:
    # 1. Run Java TLC first (skip if TLC itself fails to parse e.g. missing TLAPS/CommunityModules or times out)
    md = tempfile.mkdtemp(prefix="sweep_tlc_")
    try:
        p_tlc = subprocess.run(
            [java_bin, "-XX:+UseParallelGC", "-cp", tlc_jar, "tlc2.TLC",
             "-workers", "1", "-cleanup", "-metadir", md, "-config", cfg, tla],
            capture_output=True, text=True, timeout=timeout_s
        )
        tlc_rc = p_tlc.returncode
        tlc_dist = parse_distinct(p_tlc.stdout)
    except subprocess.TimeoutExpired:
        tlc_skip += 1
        continue
    finally:
        shutil.rmtree(md, ignore_errors=True)

    if tlc_rc not in (0, 11, 12, 13):
        tlc_skip += 1
        continue

    # 2. Run IronTLA
    t0 = time.perf_counter()
    try:
        p_ir = subprocess.run(
            [iron_bin, "-workers", "1", "-cleanup", "-config", cfg, tla],
            capture_output=True, text=True, timeout=timeout_s
        )
        ir_rc = p_ir.returncode
        ir_out = p_ir.stdout
        ir_err = p_ir.stderr
        ir_dist = parse_distinct(ir_out)
    except subprocess.TimeoutExpired:
        ir_rc = -1
        ir_out = ""
        ir_err = "TIMEOUT"
        ir_dist = None
    ir_ms = (time.perf_counter() - t0) * 1000.0

    ok = (ir_rc == tlc_rc) and (tlc_rc != 0 or ir_dist == tlc_dist)
    status = "PASS" if ok else "DIFF"
    if ok:
        exact_pass += 1
    else:
        err_snip = (ir_err.strip().splitlines()[-1] if ir_err.strip() else (ir_out.strip().splitlines()[-1] if ir_out.strip() else ""))
        mismatches.append((label, tlc_rc, ir_rc, tlc_dist, ir_dist, err_snip[:100]))

    print(f"{label:42s} | {status:10s} | {ir_rc:2d}/{tlc_rc:2d} | {str(ir_dist):>6s}/{str(tlc_dist):<6s} | {ir_ms:6.1f}ms")

tested = exact_pass + len(mismatches)
print("-" * 90)
print(f"Corpus Sweep Summary: {exact_pass}/{tested} additional official specs PASS exact TLC parity ({tlc_skip} skipped due to TLC timeout/TLAPS).")
if mismatches:
    print("\nTop discrepancies:")
    for label, trc, irc, td, id_, snip in mismatches[:12]:
        print(f"  - {label}: rc={irc}/{trc}, distinct={id_}/{td} | {snip}")
PYEOF
