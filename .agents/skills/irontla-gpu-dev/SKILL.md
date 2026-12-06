---
name: irontla-gpu-dev
description: >-
  Workflow, parity verification checklist, and AST/slot-tag reference for
  implementing or debugging IronTLA GPU MLIR lowering (src/gpu_mlir.ll),
  hybrid GPU+CPU liveness decoding (src/checker.ll), --gpu-report diagnostics,
  and tests/gpu_corpus/ regressions. Use when modifying GPU eligibility,
  span inference, MLIR emission, or GPU regression tests.
---

# IronTLA GPU MLIR Development Runbook

## Standard Workflow

1. **Reproduce with a minimal probe**:
   Create a small self-contained `.tla` + `.cfg` and run:
   ```sh
   ./build/irontla --gpu --gpu-report=json -config Probe.cfg Probe.tla
   ```
   Check `eligible`, `product_ok`, `slots[*].defaulted`, and `construct_blockers`.

2. **Implement in pure `no_std` LLVM IR / MLIR**:
   - Lowering & diagnostics live in `src/gpu_mlir.ll`.
   - Hybrid GPU BFS + CPU liveness state reconstruction lives in `src/checker.ll`.
   - Keep `--gpu-report=json` keys (`eligible`, `bitset_states`, `product_ok`, `reason`, `slots`, `blockers`, `construct_blockers`) and exit codes (`0` = eligible, `1` = ineligible) strictly backwards-compatible.

3. **Always verify exact GPU == CPU parity (never rely on `eligible: true` alone)**:
   - Run both `./build/irontla --gpu` and `./build/irontla` (CPU) on the probe with an invariant that exercises the computed value.
   - Verify identical generated states, distinct states, search depth, and exit code.
   - If counts diverge, inspect `/tmp/irontla_gpu_spec.mlir` directly.

4. **Add a regression spec to `tests/gpu_corpus/`**:
   Add `Name.tla`, `Name.cfg`, and `Name.expect` (`eligible`, `max_bitset_states`, `distinct`, `exit`).

5. **Run the full verification matrix before committing**:
   ```sh
   make test-gpu-corpus && bash tests/test_upstream_fixes.sh && make all-targets && make test-runtime && make verify-ir
   ```
   Confirm `0` undefined libc/CRT symbols across all 6 targets and `22/22` IR modules verified.

## Critical AST & Slot-Tag Gotchas

- **Parser AST node kinds** (`src/parser.ll`):
  - `3` = `AST_STR`, `4` = `AST_IDENT`, `5` = `AST_PRIME`, `6` = `AST_AT` (not `38`), `10` = `AST_UNOP` (`UOP_DOMAIN = 5`), `11` = `AST_BINOP` (`AND=1, OR=2, EQ=5, EXP=16, IN=18, CONCAT=25`), `23` = `AST_SET_ENUM`, `26` = `AST_TUPLE`, `30` = `AST_RECORD`, `31` = `AST_REC_SET`, `32` = `AST_FIELD`, `34` = `AST_FUNC_DEF`, `36` = `AST_FUNC_APP`, `37` = `AST_EXCEPT`, `40` = `AST_CALL`, `42` = `AST_OP_DEF` (also `LAMBDA`, with `op_or_sym = 0`).
- **Record `EXCEPT` paths**: `!.a` in `[f EXCEPT !.a = e]` is parsed as `AST_STR (3)` (not `AST_FIELD (32)`).
- **Slot `fld_sym` conventions**:
  - `0` = plain scalar or set-valued variable
  - `> 0` = interned record field symbol
  - `-1..-16` = 1D/2D flattened function or tuple element (`-(k + 1)`)
  - `-100` = bounded sequence length (`q.len`)
  - Every loop scanning function element slots (`fld_sym < 0`) **must** also guard `fld_sym > -100`.
- **Hybrid liveness decoding (`src/checker.ll`)**:
  - `@gpu_find_slot_val` returns `0` when a slot is missing. Always use `@gpu_find_slot_idx` (returns `-1` on miss) to check whether a slot exists.
- **Scratch slots**: Slot `32` is used for temporary set universes during expression/call lowering (e.g., `RECURSIVE` set folds); never zero `@g_gpu_slot_set_cnt[32]` while a live caller still references slot `32`.
