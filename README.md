<div align="center">

<img src="docs/assets/banner.png" alt="IronTLA: no_std LLVM IR TLA+ Model Checker" width="100%" />

<br />

<p>
  <img src="https://img.shields.io/badge/LLVM_IR-100%25_.ll-ff6b35?style=for-the-badge&logo=llvm&logoColor=white" alt="100% LLVM IR" />
  <img src="https://img.shields.io/badge/no__std-0_libc_symbols-ec4899?style=for-the-badge" alt="no_std 0 libc symbols" />
  <img src="https://img.shields.io/badge/binary-493_KB_LTO-22c55e?style=for-the-badge" alt="493 KB binary" />
  <img src="https://img.shields.io/badge/tlaplus%2FExamples-192%2F192_(100%25)-22c55e?style=for-the-badge" alt="192/192 100% tlaplus Examples error-free" />
  <img src="https://img.shields.io/badge/tests-118%2F118_PASS-8b5cf6?style=for-the-badge" alt="118/118 tests pass" />
  <img src="https://img.shields.io/badge/speedup-up_to_116×-f59e0b?style=for-the-badge" alt="up to 116x speedup" />
  <img src="https://img.shields.io/badge/RAM-up_to_80×_lower-0ea5e9?style=for-the-badge" alt="up to 80x lower RAM" />
  <img src="https://img.shields.io/badge/targets-arm64_|_x86__64_|_riscv64_|_win64-334155?style=for-the-badge" alt="arm64 x86_64 riscv64 win64" />
</p>

<p>
  <strong>An end-to-end, drop-in replacement for TLA+ / TLC written purely in <code>no_std</code> LLVM IR (<code>.ll</code>)</strong><br />
  Zero C &bull; Zero Rust &bull; Zero libc/CRT calls &bull; 53,339 lines of hand-written modern LLVM IR across 19 <code>.ll</code> modules (TLC + SANY + PlusCal + TLATeX + REPL)
</p>

<p>
  <a href="#live-demo">Demo</a> &bull;
  <a href="#benchmarks-java-tlc-vs-warpspec-021-vs-irontla">Benchmarks</a> &bull;
  <a href="#key-performance-highlights">Highlights</a> &bull;
  <a href="#architecture">Architecture</a> &bull;
  <a href="#quick-start">Quick Start</a> &bull;
  <a href="#differential-verification">Verification</a>
</p>

</div>

> **What is TLA+?**
> [TLA+](https://lamport.azurewebsites.net/tla/tla.html) (Temporal Logic of Actions, by Leslie Lamport) is a formal specification language for modeling concurrent and distributed algorithms such as Paxos, Raft, and two-phase commit. Its model checker, TLC, explores all reachable states of a spec to find deadlocks, race conditions, and invariant violations, printing the shortest counterexample trace when one fails. IronTLA is a native, drop-in replacement for Java TLC written entirely in `no_std` LLVM IR.

---

## Live Demo

<div align="center">
  <img src="docs/assets/terminal_demo.png" alt="IronTLA Terminal Demo: SimplifiedFastPaxos, DieHard Trace, and AOT Emission" width="100%" />
</div>

---

## Benchmarks: Java TLC vs `warpspec 0.2.1` vs IronTLA

All benchmarks run 3-way head-to-head against official **`tla2tools.jar` v1.7.4** (`TLC2 Version 2.19`, OpenJDK 25.0.2) and **[`warpspec`](https://github.com/praveenperera/warpspec) v0.2.1** (Cranelift JIT + C/Rust fallback, both cold first-run and warm cached) on 12 unmodified specs from [`tlaplus/Examples`](https://github.com/tlaplus/Examples) plus `3.1 Chandy-Lamport` (`3.5M` generated / `604,236` distinct states) on Apple Silicon (`arm64`), verifying **100% exact exit codes and distinct state counts**.

All 3 tools pass **12/12** golden benchmarks — and **IronTLA beats BOTH Java TLC and `warpspec 0.2.1` (even warm cached Cranelift JIT) on 12/12 specs in BOTH wall-clock speed AND peak RSS**.

<div align="center">
  <img src="docs/assets/benchmarks.png" alt="3-Way Benchmarks: Java TLC v1.7.4 vs warpspec 0.2.1 vs IronTLA (Wall-Clock Time, Peak RSS, and Chandy-Lamport Stress)" width="100%" />
</div>

### Single-Worker (`-workers 1` / `--cpu --threads 1`, median of 3 runs)

| Benchmark | Exit | Distinct | Java TLC (ms) | `warpspec 0.2.1` Cold (ms) | `warpspec 0.2.1` Warm (ms) | **IronTLA (ms)** | Iron vs Java | Iron vs `warpspec` (Warm) | Peak RSS (Java / `warpspec` / **IronTLA** MB) |
| :--- | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :---: |
| `hour_clock` | `0` | 12 | 710.2 | 30.7 | 16.61 | **6.09** | **116.7×** | **2.7×** | 120.3 / 10.1 / **1.89** |
| `cigarette_smokers` | `0` | 6 | 674.3 | 39.1 | 21.27 | **6.87** | **98.2×** | **3.1×** | 121.2 / 11.0 / **1.98** |
| `asynch_interface` | `0` | 12 | 663.7 | 33.6 | 19.67 | **6.30** | **105.3×** | **3.1×** | 120.3 / 10.5 / **1.91** |
| `die_hard` | `12` | 14 | 664.3 | 37.6 | 21.53 | **6.23** | **106.6×** | **3.5×** | 124.2 / 11.5 / **1.95** |
| `tcommit` | `0` | 34 | 648.4 | 44.9 | 21.77 | **6.28** | **103.2×** | **3.5×** | 123.0 / 11.7 / **1.94** |
| `tcommit_deadlock` | `11` | 30 | 637.5 | 42.8 | 24.80 | **7.30** | **87.3×** | **3.4×** | 123.0 / 12.8 / **1.98** |
| `dining_philosophers` | `0` | 58 | 729.7 | 97.3 | 40.60 | **9.14** | **79.8×** | **4.4×** | 140.6 / 23.6 / **2.86** |
| `missionaries_and_cannibals` | `12` | 61 | 731.1 | 41.2 | 23.18 | **7.56** | **96.7×** | **3.1×** | 130.5 / 12.4 / **2.02** |
| `echo` | `0` | 75 | 804.6 | 105.5 | 35.21 | **9.20** | **87.4×** | **3.8×** | 149.1 / 18.7 / **2.09** |
| `two_phase` | `0` | 288 | 804.9 | 43.2 | 21.75 | **7.82** | **102.9×** | **2.8×** | 127.8 / 14.3 / **2.05** |
| `simplified_paxos` | `0` | 1,207 | 1,718.7 | 2,246.1 | 725.88 | **60.87** | **28.2×** | **11.9×** | 439.9 / 265.8 / **6.91** |
| `inner_fifo` | `0` | 3,864 | 736.6 | 54.8 | 27.62 | **12.32** | **59.8×** | **2.2×** | 146.2 / 23.3 / **2.66** |
| **Total (all 12 specs)** | — | — | **9,524.2** | **2,816.7** | **999.9** | **146.0** | **65.2×** | **6.8×** | — |

### Multi-Core (`-workers 4` / `--threads 4`) & Large-Scale Stress (`3.1 Chandy-Lamport`)

| Benchmark | Workers | Java TLC (ms) | `warpspec 0.2.1` Warm (ms) | **IronTLA (ms)** | Iron vs Java | Iron vs `warpspec` | Peak RSS (Java / `warpspec` / **IronTLA** MB) |
| :--- | :---: | ---: | ---: | ---: | ---: | ---: | :---: |
| `simplified_paxos` | `4` | 1,193.5 | 722.27 | **46.59** | **25.6×** | **15.5×** | 435.2 / 266.1 / **22.50** |
| `inner_fifo` | `4` | 733.1 | 31.08 | **56.29** | **13.0×** | 0.6× | 146.1 / 23.4 / **17.69** |
| `3.1 Chandy-Lamport` (`3.5M` gen / `604,236` distinct) | `1` | 245,019.1 | `TIMEOUT` | **5,741.9** | **42.7×** | — | 3,085.6 / — / **453.8** |
| `3.1 Chandy-Lamport` (`3.5M` gen / `604,236` distinct) | `4` | 198,061.3 | `TIMEOUT` | **4,347.3** | **45.6×** | — | 3,008.0 / — / **464.3** |

> **Takeaways & Footprint:**
> - **12 Golden Specs:** **146.0 ms** total vs `warpspec 0.2.1` **2,816.7 ms** cold (**19.3×** faster) and **999.9 ms** warm (**6.8×** total, **3.3×** median; `simplified_paxos`: **11.9×** faster, **38.5×** lower RSS), and vs Java TLC **9,524.2 ms** (**65.2×** overall, **97.4×** median, **63.3×** lower RSS).
> - **Large-Scale Stress (`3.1 Chandy-Lamport`):** **42.7×** faster than Java TLC at `-workers 1` (**45.6×** at `-workers 4`) with **6.5×–6.8× lower peak RSS**; `warpspec 0.2.1` timed out in `tla-gpu-gen` codegen (`>7m42s`, `>3.2 GB` RAM).
> - **Binary size:** `493 KB` standalone `no_std` binary (`0` libc symbols) vs `warpspec 0.2.1` `29.2 MB` (`warpspec` `20.7 MB` + `tla-gpu-gen` `8.5 MB`) vs `2.17 MB` `tla2tools.jar` + `372 MB` OpenJDK. Full methodology and raw logs are in [`tests/bench_results.md`](tests/bench_results.md).

---

## Key Performance Highlights

| Subsystem | Design |
| :--- | :--- |
| **Whole-Program LLVM LTO** | `llvm-link` → `opt -passes='internalize,default<O3>'` → `llc -O3` (NEON / AVX2+BMI2+POPCNT / RV64GC+Zba+Zbb+V) → `no_std` link (**0 undefined libc/CRT symbols** across all 6 targets, incl. Win64 COFF `kernel32`-only). |
| **16-Way SIMD SwissTable** | 1-byte control metadata probed 16 slots at a time via `<16 x i8>` SIMD (`87.5%` load factor: NEON on arm64, AVX2 `vpmovmskb` on x86_64, RVV `vmseq.vx` on riscv64) with `@llvm.prefetch.p0` 8 entries ahead. |
| **Load-Time Bytecode VM** | Compiles hot predicates, guards, and `\A`/`\E` quantifiers (`BC_FORALL`/`BC_EXISTS`, `BC_LOAD_LOCAL_FIELD`) into compact linear bytecode over a flat `sym_id`-indexed local register file. |
| **Zero-Copy Streaming BFS & DFID** | `@eval_next_cb` mutates a stack-allocated working `%State` with undo-save and streams candidates straight into `%FpSet`, plus `-dfid <N>`, true mid-BFS binary `-checkpoint`/`-recover` (full `%FpSet` + frontier `%Val` codec), and `-disktrace <path>` `mmap` trace store. |
| **Scalar Pools & Record Hash-Consing** | Static canonical pools for `Bool`, small `Int`, `Str`, `ModelVal` + lock-free 4096-slot `MAP_SHARED` hash-consing for canonical-scalar `VAL_RECORD`s (1-cycle pointer equality & zero-copy sharing). |
| **Factored Product-Group Symmetry** | Union-find decomposition `G = G0 × G1`, `%Val.flags` model-free subtree pruning, `<4 x i64>` SIMD per-element orbit cache (NEON / AVX2 `vpaddq` / RVV `vadd.vv`), plus O(\|state\|) canonical first-appearance fallback for `\|G\| > 256`. |
| **Persistent Multi-Core Pool** | Raw OS `fork`/`clone` (and Win32 `CreateThread`/`CreateEventA`) + barrier-grown `MAP_SHARED` lock-free `%FpSet` (`@fp_set_grow_shared`, 2M initial slots -> grows 2× at level barriers) + parallel transition-graph pass (`@checker_graph_pass_par`, **1.80×** speedup on `Chandy-Lamport` with `PROPERTY`) + Darwin `ulock`/Linux `futex`/Win32 `Event` barriers. |
| **Nested LTL, Liveness & Refinement** | Tarjan SCC liveness checking (`<>`, `[]<>`, `<>[]`, `~>`, `[](P => <>Q)`, `(<>[]P) => ([]<>Q)`, `[](P => (Q ~> R))`, arbitrary `K`-stage nested `<>(P0 /\ <>(P1 /\ ...))`, `[]<>(P /\ []<>Q)`, quantified `\A e \in S : <temporal>`, `WF`/`SF` as `PROPERTY`, action liveness `[]<><<A>>_v`, `<>[] [A]_v`), fail-loud `EC=75` on unsupported temporal `PROPERTY` nodes, full TLC trace spans (`<ActionName line L1, col C1 to line L2, col C2 of module Mod>`), `-generateSpecTE`, and refinement mapping (`PROPERTY M!Spec`). |
| **Full Drop-In TLA+ Toolchain** | Multi-process `fair`/`fair+` (`SF_`) PlusCal + `procedure`/`call`/`return` + `||` + nested `either`/`with` in `while` + C-syntax `goto` + in-place replacement, `-TLA-Library` / `TLA_LIBRARY`, numeric `-checkpoint <minutes>`, SANY level/arity/action-inv checks (`EC=150`), TLAPS skip, `CommunityModules` (`SVG`, `Statistics`, `VectorClocks`, `DyadicRationals`, `Bitwise`, `Json`, `CSV`, `TLCExt`, `IOUtils`, `Reals`, `TLCGet("stats")`, `Any`, `Randomization`, `BagsExt`, `SequencesExt`, `FiniteSetsExt`, `Functions`, `Graphs`, `Relations`), companion tools (`tlc2.TLC`, `sany`, `pcal`, `tlatex`, `repl`), multi-platform CI, and `--aot <out.ll>`. |

---

## Architecture

```mermaid
flowchart LR
    Input[".tla & .cfg Specs"] --> Lexer["lexer.ll<br/>Layout-Sensitive Lexer"]
    Lexer --> Parser["parser.ll<br/>Pratt + Junction Parser"]
    Parser --> Eval["eval.ll<br/>Bytecode VM + Streaming @eval_next_cb"]
    Parser --> Codegen["codegen.ll<br/>--aot Spec-to-LLVM-IR"]
    Eval <--> Value["value.ll<br/>Scalar Pools + Hash-Consing + Bitsets"]
    Eval --> Checker["checker.ll<br/>SwissTable + Factored Symmetry + Futex Pool"]
    Checker --> Runtime["runtime/sys_*.ll<br/>Raw Syscalls: arm64 / x86_64 / riscv64 / win64 (0 libc)"]
```

<details>
<summary><strong>Module Breakdown (19 pure <code>.ll</code> files, 53,339 lines)</strong></summary>

<br />

| Module | Lines | Responsibility |
| :--- | ---: | :--- |
| [`runtime/sys_arm64_darwin.ll`](runtime/sys_arm64_darwin.ll) | 333 | Raw macOS arm64 `svc #0x80` syscalls, `cntvct_el0` `@sys_time_ms`, `@sys_get_envp`, `ulock_wait`/`ulock_wake_all`, `sysctl`, and `_start` |
| [`runtime/sys_x86_64_darwin.ll`](runtime/sys_x86_64_darwin.ll) | 337 | Raw macOS x86_64 `syscall` (`0x2000000 + nr`, `~{flags}` clobber, `SYS_gettimeofday` `@sys_time_ms`, `@sys_get_envp`, `SYS_ulock_*`, `SYS_sysctl`) and Mach-O `_start` |
| [`runtime/sys_x86_64_linux.ll`](runtime/sys_x86_64_linux.ll) | 322 | Raw Linux x86_64 `syscall` (`MAP_NORESERVE`, `clock_gettime` `@sys_time_ms`, `@sys_get_envp`, `futex`, `sched_getaffinity`+`ctpop`, `exit_group`) and static ELF `_start` trampoline |
| [`runtime/sys_riscv64_linux.ll`](runtime/sys_riscv64_linux.ll) | 322 | Raw Linux riscv64 `ecall` (`MAP_NORESERVE`, `clock_gettime` `@sys_time_ms`, `@sys_get_envp`, `clone(SIGCHLD)`, `futex`, `sched_getaffinity`+`ctpop`, Zihintpause) and static ELF `_start` trampoline |
| [`runtime/sys_x86_64_windows.ll`](runtime/sys_x86_64_windows.ll) | 526 | Win64 `no_std` backend (`x86_64-pc-windows-msvc`, 0 CRT/libc): strictly 22 `kernel32.dll` Win32 APIs (incl. `CreateThread`, `CreateEventA`, `GetTickCount64`), Event-backed `@sys_ulock_*`, `@start` CLI parser, and native `@__chkstk` |
| [`runtime/mem.ll`](runtime/mem.ll) | 609 | `mmap`-backed auto-chaining `%Arena` (256 MB demand chunks past 16 GB), overflow-safe growable `%Buf`, `@sys_getenv`, and `"no-builtins"` memory/string primitives |
| [`runtime/io.ll`](runtime/io.ll) | 329 | Buffered stdout/stderr writer, `i64`/`u64` formatting, file reader, and `str_to_i64` |
| [`runtime/hash.ll`](runtime/hash.ll) | 1,185 | FNV-1a + SplitMix64 hashing, 16-way SIMD SwissTable `%FpSet`, disk-backed `@fp_set_init_file`, barrier-grown shared `%FpSet` (`@fp_set_grow_shared`), lock-free atomic `%FpSet`, prefetch-pipelined batch inserts, and string interning |
| [`src/abi.ll`](src/abi.ll) | 309 | Shared zero-padding LLVM IR struct layouts, enum constants, and size verification |
| [`src/lexer.ll`](src/lexer.ll) | 2,030 | TLA+ & `.cfg` tokenizer (nested `(* *)` comments, CRLF `\r\n`, multi-module `.tla` boundaries, layout-sensitive `/\` and `\/`, digit-prefixed identifiers, backslash & parenthesized infix ops `(+)`, `(-)`, `++`/`--`/`&`/`|`/`^^`/`\oplus`, postfix `^+`/`^*`) |
| [`src/parser.ll`](src/parser.ll) | 5,022 | Recursive-descent + precedence-climbing TLA+ & `.cfg` parser (`%AstSpan` `@ast_get_span`, `col_stack[64]` & 512-level expr depth guards, multi-module `.tla` sibling parsing, speculative named `THEOREM` defs, junction-to-infix `=>`/`<=>` inside `\A`/`\E`, `[Module]`-scoped `.cfg` overrides, unaligned junction bullets, parameterized `INSTANCE`, TLAPS proof skip) + `@sany_check_module` & `@sany_check_invariants` (`EC=150`) |
| [`src/pcal.ll`](src/pcal.ll) | 2,662 | PlusCal P-syntax & C-syntax (`{ ... }`) transpiler (`@pcal_transpile`, multi-process `process`/`fair`/`fair+`, `procedure`/`call`/`return`, `||` parallel assignment, nested `either`/`with` in `while`, C-syntax `goto`, `macro`, in-place `BEGIN/END TRANSLATION` replacement) |
| [`src/tlatex.ll`](src/tlatex.ll) | 318 | TLATeX LaTeX pretty-printer (`@tlatex_render`) emitting standalone math-mode `.tex` directly via raw syscalls |
| [`src/value.ll`](src/value.ll) | 4,793 | Canonical TLA+ dynamic values, static scalar pools, lock-free `MAP_SHARED` `VAL_RECORD` hash-consing, O(1) incremental commutative hashing, `i64` bitsets, zero-alloc LUT symmetry hashing, and null-safe pointer-sharing deep copy |
| [`src/eval.ll`](src/eval.ll) | 18,436 | Expression & action-property evaluator, `RECURSIVE` ops, higher-order & call-by-name action args, `1..n` canonical `VAL_SEQ` (incl. `[1..n -> C]`), sibling/sub-module/enclosing-module `INSTANCE` lookup, `ENV_FLAG_SUBST` & recursive-function `LET` action bindings, lazy `UNION`/`FUNC_SET`/`MODULE_REF` & 1-arg set-membership ops, `M!L` / `Op!k` / `Op!:` subexpression fallback, spec-dir relative file lookup, `CommunityModules`/`Apalache` (`CausalOrder`, `AntiFunction`, `IsStronglyConnected`, `Transpose`, `IsTreeWithRoot`, `FunAsSeq`, `Gen`, `SVG`, `Statistics`, `VectorClocks`, `DyadicRationals`, `Bitwise`, `Json`, `CSV`, `TLCExt`, ...), `TLCGet("config"\|"stats"\|"revision")`, bytecode VM, streaming `@eval_next_cb`, and `@eval_repl` |
| [`src/checker.ll`](src/checker.ll) | 11,559 | Zero-copy streaming BFS, `-dfid <N>`, parallel transition-graph pass (`@checker_graph_pass_par`), recursive `PROPERTY` expander & Tarjan SCC liveness (arbitrary `K`-stage nested `<>` chains, modes `1..18`, `WF`/`SF` as `PROPERTY`, state-level `[]P` optimization), refinement `M!Spec`, successor-level `VIEW` evaluation, true mid-BFS & numeric `-checkpoint`/`-recover`, `-disktrace <path>`, full TLC trace spans + `-generateSpecTE`, `-coverage <N>`, factored symmetry, barrier-grown shared `%FpSet` worker pool, `-simulate`/`-generate` (`@checker_get_mode`), `-difftrace`, `-continue`, `-dump dot`, `MP.java` `-tool` codes, `-diskfp`, `-noTrace` |
| [`src/codegen.ll`](src/codegen.ll) | 1,272 | Portable AOT spec-to-LLVM-IR compiler (`--aot <out.ll>`) emitting native `@aot_init_native` & `@aot_next_native` LLVM IR directly via raw syscalls |
| [`src/main.ll`](src/main.ll) | 2,294 | TLC-compatible CLI + companion subcommands (`tlc2.TLC`, `sany`, `pcal`, `tlatex`, `repl`), `-generate` mode, sibling multi-module lookup, `@main_get_spec_dir`, `-TLA-Library`/`TLA_LIBRARY`, `-generateSpecTE`, `-disktrace`, SANY invariant check, top-level module/file name validation, and exact TLC exit codes (`0`, `1`, `10`, `11`, `12`, `13`, `14`, `75–77`, `150–152`) |
| [`runtime/test_main.ll`](runtime/test_main.ll) | 681 | Self-contained `no_std` runtime test suite (syscalls, auto-chaining arenas, SwissTable, disk-backed & barrier-grown shared `%FpSet`, 4× fork atomics, batch prefetch, futex/`ulock`, `@sys_time_ms`, `@sys_getenv`, `sys_ncpu`) |

</details>

### Multi-Architecture Targets (`make all-targets`)

| Target | Binary | Size | Undef | Format | Verification & Target-Specific ISA / SIMD |
| :--- | :--- | ---: | :---: | :--- | :--- |
| `arm64-darwin` | `build/irontla` | 493 KB | **0** | Mach-O arm64 | **192/192 (100.0%) `tlaplus/Examples` error-free** (`0` crashes, `0` divergences, `0` parse/eval errors) + **118/118 regression PASS** across all 9 suites; NEON SwissTable + `<4 x i64>` orbit SIMD |
| `x86_64-darwin` | `build/irontla-x86_64-darwin` | 509 KB | **0** | Mach-O x86_64 | 0 undefined symbols verified (`make all-targets`, `test-runtime`, `test_stability.sh` 19/19, `Chandy-Lamport` `-workers 2`); AVX2/BMI2/POPCNT |
| `x86_64-linux` | `build/irontla-x86_64-linux` | 514 KB | **0** | Static ELF x86-64 | Static ELF verified; AVX2 `vpaddq`/`vpmovmskb`, `tzcntl`, `popcntl`, `pause`, `MAP_NORESERVE`, raw `syscall` |
| `riscv64-linux` | `build/irontla-riscv64-linux` | 414 KB | **0** | Static ELF RV64GC+V | Static ELF verified; RVV `vset*vli`/`vmseq.vx`/`vadd.vv`, `sh*add`, `ctz`/`cpop`, `MAP_NORESERVE`, raw `ecall` |
| `riscv64-linux-gc` | `build/irontla-riscv64-linux-gc` | 414 KB | **0** | Static ELF RV64GC | Static ELF verified; `sh*add`, `ctz`/`cpop`, raw `ecall`, **0 RVV instructions** |
| `x86_64-windows` | `build/irontla-x86_64-windows.obj` | 529 KB | **0 CRT** | Win64 COFF x86-64 | Win64 COFF verified; strictly 22 `kernel32.dll` Win32 imports (incl. `CreateThread`/`CreateEventA`/`GetTickCount64`, 0 CRT/libc, native `@__chkstk`), AVX2/BMI2/POPCNT |

For full ABI specs, memory layouts, and syscall conventions, see:
- [`docs/architecture.md`](docs/architecture.md): Struct layouts, GEP indices, and cross-module ABI
- [`research/llvm_nostd.md`](research/llvm_nostd.md): macOS arm64 `no_std` LLVM IR & raw syscall reference
- [`research/cli_spec.md`](research/cli_spec.md): TLC CLI flags, exit codes, and IronTLA extensions
- [`research/tla_spec.md`](research/tla_spec.md): TLA+ grammar, semantics, and standard module notes

---

## Quick Start

**Requirements:** Homebrew LLVM (`/opt/homebrew/opt/llvm/bin/{llvm-as,llvm-link,opt,llc}` + `ld.lld` for Linux ELFs) and Xcode Command Line Tools (`/usr/bin/clang` for macOS Mach-O).

```sh
# 1. Build default arm64-darwin LTO binary (build/irontla, 493 KB)
make

# 2. Build & verify 0 undefined libc/CRT symbols across ALL 6 targets (arm64, x86_64, riscv64, win64)
make all-targets

# Or build a specific target:
make TARGET=x86_64-darwin     # Mach-O x86_64 (AVX2/BMI2/POPCNT)
make TARGET=x86_64-linux      # Static ELF x86-64-v3 (AVX2/BMI2/POPCNT)
make TARGET=riscv64-linux     # Static ELF RV64GC+Zba+Zbb+V
make TARGET=riscv64-linux-gc  # Static ELF RV64GC+Zba+Zbb (no RVV)
make TARGET=x86_64-windows    # Win64 COFF x86-64-v3 (0 CRT, kernel32-only)

# 3. Run runtime self-tests (arm64-darwin or x86_64-darwin via Rosetta 2)
make test-runtime
make test-runtime TARGET=x86_64-darwin

# 4. Model-check a TLA+ spec (drop-in TLC CLI)
./build/irontla -config MySpec.cfg MySpec.tla

# Multi-core parallel BFS, frontier-only low-RAM mode, or portable AOT LLVM IR emission
./build/irontla -workers auto -config MySpec.cfg MySpec.tla
./build/irontla -noTrace -config MySpec.cfg MySpec.tla
./build/irontla --aot /tmp/myspec_aot.ll -config MySpec.cfg MySpec.tla
```

### Common CLI Flags

| Flag | Description |
| :--- | :--- |
| `-config <file>` | Path to TLC `.cfg` file (defaults to `<Spec>.cfg`) |
| `-workers <N\|auto>` | Number of BFS workers (`auto` detects host CPUs via `SYS_sysctl`) |
| `-deadlock` | Disable deadlock checking (overrides `CHECK_DEADLOCK TRUE`) |
| `-depth <N>` / `-dfid <N>` | Bound simulation/BFS depth or run depth-first iterative deepening (`-dfid <N>`) |
| `-checkpoint <min\|path>` / `-recover <path>` | Periodic or explicit binary BFS checkpoint save & recovery |
| `-TLA-Library <dir1:dir2:...>` | Additional search directories for `EXTENDS`/`INSTANCE` modules (also honors `TLA_LIBRARY` env var) |
| `-coverage <N>` | Print per-action disjunct firing counts (`The coverage statistics: ...`) |
| `-noTrace` | Frontier-only ping-pong state arenas (reclaims explored states each level) |
| `-diskfp <path>` / `-disktrace <path>` | Disk-backed `mmap` SwissTable fingerprint set & disk-backed trace store |
| `-generateSpecTE` | Emit `<Module>_TTrace.tla` counterexample trace-exploration spec on violation |
| `-simulate` / `-generate` | Random trace simulation & TLC `-generate` mode (`num=N`, `file=...`, `-depth D`, `-seed S`; exposed via `TLCGet("config").mode`) |
| `-difftrace` / `-continue` / `-tool` | Diff-only traces, continue-after-error, and authentic `MP.java` Toolbox `@!@!@STARTMSG` codes |
| `-dump dot <file>` | Export reachable state graph to Graphviz `.dot` |
| `--aot <out.ll>` | Emit standalone target-agnostic specialized LLVM IR `.ll` module (`@aot_init_native`/`@aot_next_native`) |
| `tlc2.TLC` / `sany` / `pcal` / `tlatex` / `repl` | Drop-in companion subcommands (TLC, SANY level checker, PlusCal transpiler, TLATeX LaTeX renderer, interactive REPL) |

---

## Differential & Drop-In Verification (192/192 `tlaplus/Examples` 100% + 118/118 Regression PASS)

Across all **192** runnable models in [`tlaplus/Examples`](https://github.com/tlaplus/Examples), IronTLA runs **192/192 (100.0%) error-free** with **0 crashes**, **0 state-count divergences**, **0 parse errors**, and **0 eval errors**: **87/87 (100.0%)** fast differential passes vs Java TLC v1.7.4 (`<=10s`), **21** IronTLA-only `CommunityModules` passes, **37** TLC-skipped completions `<=15s` (including **28** exact `manifest.json` `distinctStates` matches and `ewd998/EWD998ChanTrace` `rc=0` with `POSTCONDITION TraceAccepted`), and **47** huge/multi-minute specs exploring cleanly `>15s`. Details are in [`PROGRESS.md`](PROGRESS.md).

Reproduce the full `tlaplus/Examples` differential sweep (`tests/test_examples_full.sh`), the **12/12** golden suite (`tests/verify.sh`), the **25/25** drop-in suite (`tests/test_dropin.sh`), the **22/22** 10-gap suite (`tests/test_all_gaps.sh`), the **25/25** Wave-3 suite (`tests/test_wave3.sh`), the **19/19** stability suite (`tests/test_stability.sh`), the **13/13** final-gaps & parallel-scaling suite (`tests/test_final_gaps.sh`), the **2/2** liveness OOM suite (`tests/test_liveness_oom.sh`), and the head-to-head 3-way benchmark suite (`tests/bench.sh`):

```sh
mkdir -p vendor
curl -L -o vendor/tla2tools.jar \
  https://github.com/tlaplus/tlaplus/releases/download/v1.7.4/tla2tools.jar
git clone --depth 1 https://github.com/tlaplus/Examples.git vendor/tla-examples

./tests/test_examples_full.sh
./tests/verify.sh
./tests/test_dropin.sh
./tests/test_all_gaps.sh
./tests/test_wave3.sh
./tests/test_stability.sh
./tests/test_final_gaps.sh
./tests/test_liveness_oom.sh
./tests/bench.sh
```

## Recent TLC Parity Work

IronTLA now retains each `RECURSIVE` declaration's declared arity and checks it against the operator definition during semantic analysis. A missing arity suffix is represented as an invalid declaration, so it cannot silently pass when the operator body is evaluated. Counterexample attribution also searches inside named operator calls before falling back to the wrapper name, helping traces identify the specific action that produced a transition.

Liveness graph and SCC storage use a dedicated arena sized from the state and edge counts. Allocation failure or an unsupported size produces a liveness diagnostic and exit code 152. The reported 16 million state crash model has not yet been supplied for end to end verification. Trace labels include the concrete action name and full source span (`line L1, col C1 to line L2, col C2 of module Mod` via `@ast_get_span`). See [PROGRESS.md](PROGRESS.md) for validation details.

### Lambda scope in higher order operators

Lambdas passed to operators retain their defining environment, including when forwarded to a built in operator. This fixes the captured parameter shadowing reported in [issue 1](https://github.com/miolini/irontla/issues/1). See [PROGRESS.md](PROGRESS.md) for validation details.

### Chandy Lamport model check

The upstream [Chandy Lamport example](https://github.com/kevburnsjr/tla-plus/tree/main/distributed-algorithms/3.1%20Chandy-Lamport) completed with its supplied invariant, temporal property, and symmetry configuration on commit `edff453`. IronTLA reported 453,177 distinct states and no error. Java SANY completed semantic analysis. TLC random simulation reports an `EXCEPT` exception for this model while IronTLA reports no error, so the difference remains unresolved. A subsequent exhaustive Java TLC 2.19 run also completed with the same generated and distinct state counts and depth; TLC warned about symmetry with liveness and an out-of-domain EXCEPT. See [PROGRESS.md](PROGRESS.md) for the exact files, command conditions, and comparison limitations.

Run `bash tests/test_issue1.sh` to check both the reduced lambda scope regression and the full reported model, including its generated and distinct state counts and search depth.

`EXCEPT` now reports an evaluation error when applied to a nonfunction value; an out of domain key on a function leaves the function unchanged.

### Additional upstream models

A 27-model sweep of the issue reporter’s repository now matches TLC's verdict in every case where TLC completed within 30 seconds; three further TLC runs timed out, and `library` completed in a separate four-worker TLC run. IronTLA now reports the `wire` temporal violation, supports nested quantified liveness for `library`, rejects the `async.tla` module/file mismatch as TLC does, and parses the `%%` operator used by several models. `leftpad`, `tortoise_and_hare`, and `recycler` match TLC on distinct-state counts. Generated counts differ on some early-error runs and are documented with the results. See [the sweep results](docs/upstream-issue1-sweep.md) for commands, outcomes, and limits.

Run `bash tests/test_upstream_fixes.sh` for nested quantified liveness, stuttering, module/file name validation, the `%%` operator, and sequence regressions. The Append report's supplied predicate uses `Cardinality(q)` on a sequence, which is not a valid finite-set cardinality call; the checker now returns a type error instead of exploring an unbounded sequence. The idiomatic bounded sequence version with `Len(q)` passes 12 repeated runs. See [PROGRESS.md](PROGRESS.md) and the [upstream sweep](docs/upstream-issue1-sweep.md) for exact results.

Function-backed sequences are accepted by concatenation, `Head`, and `Tail`; chained Cartesian products produce flat tuples while explicit parentheses preserve nesting.
