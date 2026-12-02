<div align="center">

<img src="docs/assets/banner.png" alt="IronTLA: no_std LLVM IR TLA+ Model Checker" width="100%" />

<br />

<p>
  <img src="https://img.shields.io/badge/LLVM_IR-100%25_.ll-ff6b35?style=for-the-badge&logo=llvm&logoColor=white" alt="100% LLVM IR" />
  <img src="https://img.shields.io/badge/no__std-0_libc_symbols-ec4899?style=for-the-badge" alt="no_std 0 libc symbols" />
  <img src="https://img.shields.io/badge/binary-345_KB_LTO-22c55e?style=for-the-badge" alt="345 KB binary" />
  <img src="https://img.shields.io/badge/tests-34%2F34_PASS-8b5cf6?style=for-the-badge" alt="34/34 tests pass" />
  <img src="https://img.shields.io/badge/speedup-up_to_113×-f59e0b?style=for-the-badge" alt="up to 113x speedup" />
  <img src="https://img.shields.io/badge/RAM-up_to_80×_lower-0ea5e9?style=for-the-badge" alt="up to 80x lower RAM" />
  <img src="https://img.shields.io/badge/targets-arm64_|_x86__64_|_riscv64-334155?style=for-the-badge" alt="arm64 x86_64 riscv64" />
</p>

<p>
  <strong>An end-to-end, drop-in replacement for TLA+ / TLC written purely in <code>no_std</code> LLVM IR (<code>.ll</code>)</strong><br />
  Zero C &bull; Zero Rust &bull; Zero libc calls &bull; 35,465 lines of hand-written modern LLVM IR across 17 <code>.ll</code> modules (TLC + SANY + PlusCal + REPL)
</p>

<p>
  <a href="#live-demo">Demo</a> &bull;
  <a href="#benchmarks-vs-official-java-tlc">Benchmarks</a> &bull;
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

## Benchmarks vs Official Java TLC

All benchmarks run head-to-head against official **`tla2tools.jar` v1.7.4** (`TLC2 Version 2.19`, OpenJDK 25.0.2) on 12 unmodified specs from [`tlaplus/Examples`](https://github.com/tlaplus/Examples) on Apple Silicon (`arm64`), verifying **100% exact exit codes, state counts, depths, and shortest BFS counterexample traces**.

<div align="center">
  <img src="docs/assets/benchmarks.png" alt="IronTLA vs Java TLC Wall-Clock Time and Peak RSS Benchmarks" width="100%" />
</div>

### Single-Worker Results (`-workers 1 -cleanup`, median of 3 runs)

| Benchmark | Exit | Distinct States | Java TLC (ms) | **IronTLA (ms)** | **Speedup** | Java RSS (MB) | **IronTLA RSS (MB)** | **Memory Ratio** |
| :--- | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `hour_clock` | `0` | 12 | 657.3 | **6.88** | **95.6×** | 118.1 | **1.80** | **65.7×** |
| `cigarette_smokers` | `0` | 6 | 684.8 | **6.05** | **113.2×** | 125.0 | **1.88** | **66.7×** |
| `asynch_interface` | `0` | 12 | 637.8 | **5.74** | **111.2×** | 119.0 | **1.83** | **65.1×** |
| `die_hard` | `12` | 14 | 645.2 | **6.45** | **100.1×** | 119.6 | **1.84** | **64.9×** |
| `tcommit` | `0` | 34 | 643.4 | **5.98** | **107.6×** | 123.5 | **1.84** | **67.0×** |
| `tcommit_deadlock` | `11` | 30 | 642.2 | **6.38** | **100.7×** | 123.7 | **1.86** | **66.5×** |
| `dining_philosophers` | `0` | 58 | 736.8 | **7.15** | **103.1×** | 139.8 | **1.84** | **75.8×** |
| `missionaries_and_cannibals` | `12` | 61 | 698.2 | **7.65** | **91.3×** | 130.7 | **1.89** | **69.1×** |
| `echo` | `0` | 75 | 767.9 | **7.35** | **104.5×** | 150.7 | **1.98** | **75.9×** |
| `two_phase` | `0` | 288 | 670.0 | **7.59** | **88.2×** | 128.1 | **1.95** | **65.6×** |
| `simplified_paxos` | `0` | 1,207 | 1,649.9 | **49.53** | **33.3×** | 440.7 | **5.53** | **79.7×** |
| `inner_fifo` | `0` | 3,864 | 740.2 | **11.68** | **63.4×** | 144.7 | **2.56** | **56.5×** |
| **Total (all 12 specs)** | - | - | **9,173.9** | **128.4** | **71.4×** | - | - | - |

### Multi-Core (`-workers 4`, `-workers auto`) & Frontier-Only (`-noTrace`)

| Benchmark | Mode | Java TLC (ms) | **IronTLA (ms)** | **Speedup** | Java RSS (MB) | **IronTLA RSS (MB)** | **Memory Ratio** |
| :--- | :---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `simplified_paxos` | `-workers 4` | 1,275.4 | **31.81** | **40.1×** | 440.3 | **12.95** | **34.0×** |
| `inner_fifo` | `-workers 4` | 739.3 | **10.40** | **71.1×** | 145.8 | **10.34** | **14.1×** |
| `simplified_paxos` | `-workers auto` | 1,399.6 | **35.09** | **39.9×** | 444.0 | **12.98** | **34.2×** |
| `inner_fifo` | `-workers auto` | 795.9 | **12.64** | **63.0×** | 146.8 | **10.30** | **14.3×** |
| `simplified_paxos` | `-noTrace` | - | **51.96** | - | 440.7 | **5.44** | **81.0×** |
| `inner_fifo` | `-noTrace` | - | **11.88** | - | 144.7 | **2.47** | **58.6×** |

> **Footprint:** `264 KB` standalone native binary vs `2.17 MB` `tla2tools.jar` + `372 MB` OpenJDK (**~1,400× smaller**). Full methodology and raw logs are in [`tests/bench_results.md`](tests/bench_results.md).

---

## Key Performance Highlights

| Subsystem | Design |
| :--- | :--- |
| **Whole-Program LLVM LTO** | `llvm-link` → `opt -passes='internalize,default<O3>'` → `llc -O3` (NEON / AVX2+BMI2+POPCNT / RV64GC+Zba+Zbb+V) → `no_std` link (**0 undefined libc symbols** across all 5 targets). |
| **16-Way SIMD SwissTable** | 1-byte control metadata probed 16 slots at a time via `<16 x i8>` SIMD (`87.5%` load factor: NEON on arm64, AVX2 `vpmovmskb` on x86_64, RVV `vmseq.vx` on riscv64) with `@llvm.prefetch.p0` 8 entries ahead. |
| **Load-Time Bytecode VM** | Compiles hot predicates, guards, and `\A`/`\E` quantifiers (`BC_FORALL`/`BC_EXISTS`, `BC_LOAD_LOCAL_FIELD`) into compact linear bytecode over a flat `sym_id`-indexed local register file. |
| **Zero-Copy Streaming BFS** | `@eval_next_cb` mutates a stack-allocated working `%State` with undo-save and streams candidates straight into `%FpSet`, avoiding `%StateList` allocations and cloning on duplicates. |
| **Scalar Pools & Record Hash-Consing** | Static canonical pools for `Bool`, small `Int`, `Str`, `ModelVal` + lock-free 4096-slot `MAP_SHARED` hash-consing for canonical-scalar `VAL_RECORD`s (1-cycle pointer equality & zero-copy sharing). |
| **Factored Product-Group Symmetry** | Union-find decomposition `G = G0 × G1`, `%Val.flags` model-free subtree pruning, `<4 x i64>` SIMD per-element orbit cache (NEON / AVX2 `vpaddq` / RVV `vadd.vv`), plus O(\|state\|) canonical first-appearance fallback for `\|G\| > 256`. |
| **Persistent Multi-Core Pool** | Raw OS `fork`/`clone` + `MAP_SHARED` lock-free `cmpxchg` `%FpSet` + Darwin `ulock`/Linux `futex` barriers, lazy fork (`frontier >= 64`), guided self-scheduling, and `sysctl`/`sched_getaffinity` CPU detection. |
| **Temporal Liveness & Action Properties** | Tarjan SCC liveness checking (`<>`, `[]<>`, `<>[]`, `~>`) with `WF_v(A)`/`SF_v(A)` fairness and lasso counterexample traces (`EC=13`), plus action safety properties (`[][A]_v`). |
| **Full Drop-In TLA+ Toolchain** | Extended `.cfg` (`ACTION_CONSTRAINT`, `VIEW`, `ALIAS`, `POSTCONDITION`), TLC modes (`-simulate`, `-difftrace`, `-continue`, `-dump dot`, `-tool`, `-diskfp`, `-noTrace`), `RECURSIVE` ops, community stdlib (`TLCGet`, `SequencesExt`, `FiniteSetsExt`, `Functions`), companion tools (`tlc2.TLC`, `sany`, `pcal`, `repl`), and portable `--aot <out.ll>`. |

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
    Checker --> Runtime["runtime/sys_*.ll<br/>Raw Syscalls: arm64 / x86_64 / riscv64 (0 libc)"]
```

<details>
<summary><strong>Module Breakdown (17 pure <code>.ll</code> files, 35,465 lines)</strong></summary>

<br />

| Module | Lines | Responsibility |
| :--- | ---: | :--- |
| [`runtime/sys_arm64_darwin.ll`](runtime/sys_arm64_darwin.ll) | 302 | Raw macOS arm64 `svc #0x80` syscalls (`read`, `write`, `open`, `close`, `fstat64`, `ftruncate`, `lseek`, `mmap`, `mmap_shared`, `mmap_file`, `munmap`, `fork`, `wait4`, `sysctl`, `ulock_wait`/`ulock_wake_all`, `exit`) and `_start` |
| [`runtime/sys_x86_64_darwin.ll`](runtime/sys_x86_64_darwin.ll) | 297 | Raw macOS x86_64 `syscall` (`0x2000000 + nr`, `ftruncate`, `mmap_file`, `pause`, Darwin `fork` `rdx != 0`, `SYS_ulock_*`, `SYS_sysctl`) and Mach-O `_start` |
| [`runtime/sys_x86_64_linux.ll`](runtime/sys_x86_64_linux.ll) | 285 | Raw Linux x86_64 `syscall` (`openat`, `fstat`, `ftruncate`, `mmap`, `mmap_file`, `fork`, `wait4`, `futex`, `sched_getaffinity`+`ctpop`, `pause`, `exit_group`) and static ELF `_start` trampoline |
| [`runtime/sys_riscv64_linux.ll`](runtime/sys_riscv64_linux.ll) | 285 | Raw Linux riscv64 `ecall` (`openat`, `fstat`, `ftruncate`, `mmap`, `mmap_file`, `clone(SIGCHLD)`, `wait4`, `futex`, `sched_getaffinity`+`ctpop`, Zihintpause `.insn 0x0100000f`, `exit_group`) and static ELF `_start` trampoline |
| [`runtime/mem.ll`](runtime/mem.ll) | 430 | `mmap`-backed bump `%Arena`, growable `%Buf`, and `"no-builtins"` memory/string primitives |
| [`runtime/io.ll`](runtime/io.ll) | 329 | Buffered stdout/stderr writer, `i64`/`u64` formatting, file reader, and `str_to_i64` |
| [`runtime/hash.ll`](runtime/hash.ll) | 1,090 | FNV-1a + SplitMix64 hashing, 16-way SIMD SwissTable `%FpSet`, disk-backed `@fp_set_init_file`, lock-free atomic `%FpSet`, prefetch-pipelined batch inserts, and string interning |
| [`src/abi.ll`](src/abi.ll) | 309 | Shared zero-padding LLVM IR struct layouts, enum constants, and size verification |
| [`src/lexer.ll`](src/lexer.ll) | 1,787 | TLA+ & `.cfg` tokenizer (nested `(* *)` comments, nested sub-modules, layout-sensitive `/\` and `\/` junction lists) |
| [`src/parser.ll`](src/parser.ll) | 3,927 | Recursive-descent + precedence-climbing TLA+ & `.cfg` parser (`ACTION_CONSTRAINT`, `VIEW`, `ALIAS`, `POSTCONDITION`, parameterized `INSTANCE`, chained `A!B!Op`, nested modules) + standalone `@sany_check_module` |
| [`src/pcal.ll`](src/pcal.ll) | 1,588 | PlusCal P-syntax transpiler (`@pcal_transpile`, `--algorithm` / `--fair algorithm`) emitting model-checkable TLA+ via raw syscalls |
| [`src/value.ll`](src/value.ll) | 4,663 | Canonical TLA+ dynamic values, static scalar pools, lock-free `MAP_SHARED` `VAL_RECORD` hash-consing, O(1) incremental commutative hashing, `i64` bitsets, zero-alloc LUT symmetry hashing, and pointer-sharing deep copy |
| [`src/eval.ll`](src/eval.ll) | 11,048 | Expression & action-property evaluator (`@eval_action_prop`), `RECURSIVE` ops, community stdlib (`TLCGet`, `SequencesExt`, `FiniteSetsExt`, `Functions`), bytecode compiler & stack VM, streaming `@eval_next_cb`, and interactive `@eval_repl` |
| [`src/checker.ll`](src/checker.ll) | 5,912 | Zero-copy streaming BFS, Tarjan SCC temporal liveness (`<>`, `[]<>`, `<>[]`, `~>`, `WF`/`SF`, lasso traces `EC=13`), action safety (`[][A]_v`), factored symmetry + `<4 x i64>` orbit cache, persistent futex worker pool, `-simulate`, `-difftrace`, `-continue`, `-dump dot`, `-tool`, `-diskfp`, `-noTrace` |
| [`src/codegen.ll`](src/codegen.ll) | 967 | Portable AOT spec-to-LLVM-IR compiler (`--aot <out.ll>`) emitting target-agnostic specialized `.ll` modules directly via raw syscalls |
| [`src/main.ll`](src/main.ll) | 1,645 | TLC-compatible CLI + companion subcommands (`tlc2.TLC`, `sany`, `pcal`, `repl`) and exact TLC exit codes (`0`, `1`, `10`, `11`, `12`, `13`, `14`, `75–77`, `150–151`) |
| [`runtime/test_main.ll`](runtime/test_main.ll) | 601 | Self-contained `no_std` runtime test suite (syscalls, arenas, SwissTable, disk-backed `%FpSet`, 4× fork atomics, batch prefetch, futex/`ulock`, `sys_ncpu`) |

</details>

### Multi-Architecture Targets (`make all-targets`)

| Target | Binary | Size | Undef | Format | Verification & Target-Specific ISA / SIMD |
| :--- | :--- | ---: | :---: | :--- | :--- |
| `arm64-darwin` | `build/irontla` | 345 KB | **0** | Mach-O arm64 | **34/34 PASS live** (12/12 golden + 22/22 drop-in); NEON SwissTable + `<4 x i64>` orbit SIMD |
| `x86_64-darwin` | `build/irontla-x86_64-darwin` | 346 KB | **0** | Mach-O x86_64 | **34/34 PASS live** (Rosetta 2, incl. `-workers 4`); AVX2/BMI2/POPCNT |
| `x86_64-linux` | `build/irontla-x86_64-linux` | 345 KB | **0** | Static ELF x86-64 | Static ELF verified; AVX2 `vpaddq`/`vpmovmskb`, `tzcntl`, `popcntl`, `pause`, raw `syscall` |
| `riscv64-linux` | `build/irontla-riscv64-linux` | 242 KB | **0** | Static ELF RV64GC+V | Static ELF verified; RVV `vset*vli`/`vmseq.vx`/`vadd.vv`, `sh*add`, `ctz`/`cpop`, raw `ecall` |
| `riscv64-linux-gc` | `build/irontla-riscv64-linux-gc` | 243 KB | **0** | Static ELF RV64GC | Static ELF verified; `sh*add`, `ctz`/`cpop`, raw `ecall`, **0 RVV instructions** |

For full ABI specs, memory layouts, and syscall conventions, see:
- [`docs/architecture.md`](docs/architecture.md): Struct layouts, GEP indices, and cross-module ABI
- [`research/llvm_nostd.md`](research/llvm_nostd.md): macOS arm64 `no_std` LLVM IR & raw syscall reference
- [`research/cli_spec.md`](research/cli_spec.md): TLC CLI flags, exit codes, and IronTLA extensions
- [`research/tla_spec.md`](research/tla_spec.md): TLA+ grammar, semantics, and standard module notes

---

## Quick Start

**Requirements:** Homebrew LLVM (`/opt/homebrew/opt/llvm/bin/{llvm-as,llvm-link,opt,llc}` + `ld.lld` for Linux ELFs) and Xcode Command Line Tools (`/usr/bin/clang` for macOS Mach-O).

```sh
# 1. Build default arm64-darwin LTO binary (build/irontla, 264 KB)
make

# 2. Build & verify 0 undefined symbols across ALL 5 targets (arm64, x86_64, riscv64)
make all-targets

# Or build a specific target:
make TARGET=x86_64-darwin     # Mach-O x86_64 (AVX2/BMI2/POPCNT)
make TARGET=x86_64-linux      # Static ELF x86-64-v3 (AVX2/BMI2/POPCNT)
make TARGET=riscv64-linux     # Static ELF RV64GC+Zba+Zbb+V
make TARGET=riscv64-linux-gc  # Static ELF RV64GC+Zba+Zbb (no RVV)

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
| `-depth <N>` | Bound BFS search depth to `N` |
| `-noTrace` | Frontier-only ping-pong state arenas (reclaims explored states each level) |
| `-diskfp <path>` | Disk-backed `mmap` SwissTable fingerprint set (`@fp_set_init_file`) |
| `-simulate` | Random trace simulation (`-num N`, `-depth D`, `-seed S`) |
| `-difftrace` / `-continue` / `-tool` | Diff-only traces, continue-after-error, and Toolbox `@!@!@STARTMSG` mode |
| `-dump dot <file>` | Export reachable state graph to Graphviz `.dot` |
| `--aot <out.ll>` | Emit standalone target-agnostic specialized LLVM IR `.ll` module |
| `tlc2.TLC` / `sany` / `pcal` / `repl` | Drop-in companion subcommands (TLC, SANY checker, PlusCal transpiler, interactive REPL) |

---

## Differential & Drop-In Verification (34/34 PASS)

Reproduce both the **12/12** official TLA+ golden suite (`tests/verify.sh`), the **22/22** drop-in feature suite (`tests/test_dropin.sh`: liveness/fairness, action properties, `.cfg` directives, CLI modes, `RECURSIVE`/stdlib, `sany`/`pcal`/`repl`/`tlc2.TLC`), and the head-to-head benchmark suite (`tests/bench.sh`):

```sh
mkdir -p vendor
curl -L -o vendor/tla2tools.jar \
  https://github.com/tlaplus/tlaplus/releases/download/v1.7.4/tla2tools.jar
git clone --depth 1 https://github.com/tlaplus/Examples.git vendor/tla-examples

./tests/verify.sh
./tests/test_dropin.sh
./tests/bench.sh
```
