# Compatibility work plan

## Objective

Match IronTLA's verdicts and state-space behavior with the 27 same-named models in `kevburnsjr/tla-plus` at commit `2d362c6dd9386f8f5a73492627e2f2768ad027fc`, while preserving the existing golden, drop-in, Wave-3, and gap suites.

## Current status

- All 23 one-worker TLC runs that completed within 30 seconds had matching IronTLA verdicts. TLC's four-worker `library` run also completed successfully and matched IronTLA's verdict and distinct-state count.
- The reported Append crash no longer reproduces: the invalid `Cardinality(sequence)` model fails with a type error, and a corrected `Len` plus `Append` model passes 12 repeated runs.
- Nested quantified liveness, implicit stuttering for the upstream `wire` case, constants-only model configuration behavior, and module/file name validation are covered by fixes and regressions.
- The main regression suites (**118/118 PASS** across 9 suites) and the full 192-model `tlaplus/Examples` deep audit (**172/192** full exhaustive completions up to `33.29M` distinct states, **16/192** multi-hour/unbounded models bounded-verified `RC=0`, **4/192** Apalache-SMT / combinatorial-`Init` specs; **0 crashes, 0 bugs, 0 divergences**) pass on macOS arm64; `3.1 Chandy-Lamport` (`3.5M` gen / `604,236` distinct) passes across `-workers 1` (`355.8 MB` RSS) and `-workers 4` (`365.4 MB` RSS / `4.04s`). Portable MLIR GPU mode (`--gpu` / `--emit-mlir`, `src/gpu_mlir.ll` + `gpu/irontla_gpu_runner.ll`, 100% LLVM IR & MLIR with zero C/C++) is verified across Vulkan/SPIR-V (Apple M2 Pro up to `10.23B states/s` = **`18,751×` REAL kernel / `10,393×` REAL E2E warm** vs Java TLC `-w 1` `24m23s`, zero projections), NVIDIA NVPTX (`sm_80`), and AMD ROCDL (`gfx90a`), with automatic CPU fallback and `0` undefined libc symbols preserved in `build/irontla`. Full results are recorded in `PROGRESS.md`, `tests/bench_gpu_results.md`, and `docs/upstream-issue1-sweep.md`.

## Remaining work

1. Get completed TLC comparisons for `pantopic/config-bus/spec.cfg`, `atomic.cfg`, and `simple.cfg`; the first timed out in both tools, while TLC timed out on the latter two.
2. Reconcile generated and partial distinct-state counts for `cache`, `message_queue`, `map_reduce`, and `knapsack` where the latest comparison shows a difference. For early exits, first compare complete reachable graphs or explain traversal-dependent partial counts.
3. Investigate the `Primed variable not assigned` diagnostic IronTLA prints after the matching `map_reduce` temporal-property violation.
4. `lamport/twophase/twophase.cfg` references a missing `TCommit.tla`; both TLC and IronTLA exit 150 on the checked-out repository. Recheck if the repository later supplies the missing module.

## Verification loop

After compatibility changes, run `make`, `sh tests/test_upstream_fixes.sh`, `bash tests/verify.sh`, `bash tests/test_issue1.sh`, `bash tests/test_dropin.sh`, `bash tests/test_wave3.sh`, `bash tests/test_all_gaps.sh`, and `bash tests/test_liveness_oom.sh`. Then refresh the full pinned repository sweep and update `PROGRESS.md`, `README.md`, and `docs/upstream-issue1-sweep.md` with measured results.
