# IronTLA

An end-to-end, drop-in replacement for **TLA+ / TLC** implemented **100% in `no_std` LLVM IR (`.ll`)** — zero C, zero Rust, zero libc calls.

- **29,229 lines** of hand-written modern LLVM IR across **13 `.ll` files** (opaque `ptr`, `arm64-apple-macosx14.0.0`)
- **264 KB** standalone whole-program LTO Mach-O binary (`nm -u build/irontla` = **0 undefined symbols**)
- **12/12 PASS** against official TLA+ `tlc2.TLC` v1.7.4 (`TLC2 Version 2.19`) across real specs from [`tlaplus/Examples`](https://github.com/tlaplus/Examples) (`-workers 1`, `-workers 4`, `-workers auto`, `-noTrace`, and `--aot`)
- **100.4× median speedup** (**71.4× total wall-clock speedup**, **88.8× geomean**) and **66.6× median peak RSS reduction** vs Java TLC — beating Java TLC on **12/12 benchmarks** in both speed and memory (`simplified_paxos`: **33.3× faster** single-threaded, **40.1× faster** with `-workers 4`, **79.7× less RAM**)

---

## Architecture

| Module | Lines | Responsibility |
| :--- | ---: | :--- |
| [`runtime/sys.ll`](runtime/sys.ll) | 282 | Raw macOS arm64 `svc #0x80` syscalls (`read`, `write`, `open`, `close`, `fstat64`, `lseek`, `mmap`, `mmap_shared`, `munmap`, `fork`, `wait4`, `sysctl`/`sys_ncpu`, `ulock_wait`/`ulock_wake_all`, `exit`) and `_start` entry point |
| [`runtime/mem.ll`](runtime/mem.ll) | 433 | `mmap`-backed bump `%Arena`, growable `%Buf`, and `"no-builtins"` memory/string primitives |
| [`runtime/io.ll`](runtime/io.ll) | 332 | Buffered stdout/stderr writer, `i64`/`u64` formatting, file reader, and `str_to_i64` |
| [`runtime/hash.ll`](runtime/hash.ll) | 1,039 | FNV-1a + SplitMix64 hashing, **NEON 16-way SwissTable `%FpSet`** (87.5% load factor), lock-free atomic `%FpSet`, prefetch-pipelined batch inserts, and global string interning |
| [`src/abi.ll`](src/abi.ll) | 310 | Shared zero-padding LLVM IR struct layouts, enum constants, and size verification |
| [`src/lexer.ll`](src/lexer.ll) | 1,768 | TLA+ & `.cfg` tokenizer (nested `(* *)` comments, layout-sensitive `/\` and `\/` junction lists) |
| [`src/parser.ll`](src/parser.ll) | 3,368 | Recursive-descent + precedence-climbing TLA+ module & `.cfg` parser (`EXTENDS`, `INSTANCE ... WITH`, `LET`, `EXCEPT`, `LAMBDA`, `SYMMETRY`, etc.) |
| [`src/value.ll`](src/value.ll) | 4,664 | Canonical TLA+ dynamic values, static scalar pools (`Bool`, small `Int64`, `Str`, `ModelVal`), lock-free `MAP_SHARED` `VAL_RECORD` hash-consing, O(1) incremental commutative hashing, `i64` bitset set ops, zero-alloc LUT/model-only symmetry hashing, and pointer-sharing deep copy |
| [`src/eval.ll`](src/eval.ll) | 10,326 | Expression evaluator, load-time symbol/operator resolution, **linear bytecode compiler & stack VM** (incl. `BC_FORALL`/`BC_EXISTS`), flat indexed local registers, per-state/pure 0-arg op caching, quantifier+filter fusion, and zero-copy streaming `@eval_next_cb` |
| [`src/checker.ll`](src/checker.ll) | 3,832 | Zero-copy streaming BFS explorer, factored product-group symmetry + NEON `<2 x i64>` orbit hash cache, canonical first-appearance symmetry fallback (`|G| > 256`), persistent `-workers N`/`auto` pool with Darwin futex barriers & guided self-scheduling, and `-noTrace` ping-pong arenas |
| [`src/codegen.ll`](src/codegen.ll) | 968 | AOT spec-to-LLVM-IR compiler (`--aot <out.ll>`) emitting standalone specialized `.ll` modules directly via raw syscalls |
| [`src/main.ll`](src/main.ll) | 1,335 | TLC-compatible CLI (`-config`, `-deadlock`, `-workers N|auto`, `-noTrace`, `--aot <out.ll>`, `-nowarning`, `-terse`, `-depth`, `-cleanup`, `-metadir`) and exit codes (`0`, `1`, `10`, `11`, `12`, `14`, `75–77`, `150–151`) |
| [`runtime/test_main.ll`](runtime/test_main.ll) | 572 | Self-contained `no_std` runtime test suite (syscalls, arenas, SwissTable, 4× fork atomics, batch prefetch, Darwin `ulock`, `sys_ncpu`) |

### Key v1–v7 Performance Highlights

- **Whole-Program LLVM IR LTO**: `llvm-link` -> `opt -passes='internalize,default<O3>'` -> `llc -O3 -mcpu=native` -> `clang -nostdlib -lSystem -e _start`.
- **NEON 16-Way SwissTable & Prefetch-Pipelined Batch `%FpSet`**: 1-byte control tags probed 16-wide via `<16 x i8>` SIMD with `@llvm.prefetch.p0` 8 entries ahead.
- **Load-Time Bytecode Compiler & Stack VM**: Compiles hot predicates, guards, and `\A`/`\E` quantifiers (`BC_FORALL`/`BC_EXISTS`) into linear bytecode with a flat `sym_id`-indexed local register file.
- **Zero-Copy Streaming BFS (`@eval_next_cb`)**: Mutates a stack-allocated working `%State` with undo-save and streams candidates directly into `%FpSet` deduplication — zero `%StateList` allocations and zero cloning on duplicate/pruned branches.
- **Canonical Scalar Pools & Lock-Free `MAP_SHARED` Record Hash-Consing**: Static global pools for `Bool`, small `Int`, `Str`, and `ModelVal`, plus a lock-free 4096-slot `MAP_SHARED` hash-consing table for canonical-scalar `VAL_RECORD`s (1-cycle pointer equality and zero-copy pointer sharing).
- **Factored Product-Group Symmetry + NEON Orbit Cache**: Decomposes `G = G0 × G1` symmetry groups, skips model-free subtrees via `%Val.flags`, caches per-element orbit vectors with `<2 x i64>` NEON accumulation, and falls back to O(|state|) canonical first-appearance relabeling for `|G| > 256`.
- **Persistent Multi-Core Worker Pool (`-workers N` / `-workers auto`)**: Lazy `fork()` on levels with `frontier >= 64`, Darwin `SYS_ulock_wait`/`SYS_ulock_wake` futex barriers, guided self-scheduling, and dynamic `W_eff` scaling.
- **Memory & AOT Modes**: `-noTrace` alternates ping-pong state arenas per BFS level to reclaim explored frontiers; `--aot <out.ll>` compiles loaded specs to standalone LLVM IR.

See [`docs/architecture.md`](docs/architecture.md) and [`research/llvm_nostd.md`](research/llvm_nostd.md) for the full ABI, memory layouts, and `no_std` toolchain details.

---

## Building & Running (macOS arm64)

Requirements: Xcode Command Line Tools (`/usr/bin/clang`) and Homebrew LLVM (`/opt/homebrew/opt/llvm/bin/{llvm-as,llvm-link,opt,llc}`).

```sh
# Build whole-program LTO build/irontla (100% .ll -> 264 KB binary)
make

# Verify LLVM IR syntax and confirm 0 undefined libc symbols
make verify-ir
make check-nostd

# Run the no_std runtime self-test suite (syscalls, SwissTable, 4x fork atomics, Darwin ulock)
make test-runtime

# Run IronTLA on a TLA+ spec (single-worker, multi-core, frontier-only, or AOT emit)
./build/irontla -config MySpec.cfg MySpec.tla
./build/irontla -workers auto -config MySpec.cfg MySpec.tla
./build/irontla -noTrace -config MySpec.cfg MySpec.tla
./build/irontla --aot /tmp/myspec_aot.ll -config MySpec.cfg MySpec.tla
```

---

## Differential Verification & Benchmarks vs Official TLC

The golden verification (`tests/verify.sh`) and head-to-head benchmark (`tests/bench.sh`) scripts compare `build/irontla` against official `tla2tools.jar` v1.7.4 on 12 specs from `tlaplus/Examples`. Populate `vendor/` locally to re-run them:

```sh
mkdir -p vendor
curl -L -o vendor/tla2tools.jar \
  https://github.com/tlaplus/tlaplus/releases/download/v1.7.4/tla2tools.jar
git clone --depth 1 https://github.com/tlaplus/Examples.git vendor/tla-examples

./tests/verify.sh
./tests/bench.sh
```

### Single-Worker Benchmark Results (`-workers 1 -cleanup`, Apple Silicon arm64, median of 3 runs)

| Benchmark | Exit | Distinct | Java TLC (ms) | IronTLA v0 (ms) | **IronTLA v7 (ms)** | **Speedup vs Java** | Java RSS (MB) | **v7 RSS (MB)** | **RSS Ratio** |
| :--- | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `hour_clock` | `0` | 12 | 657.3 | 5.77 | **6.88** | **95.6×** | 118.1 | **1.80** | **65.7×** |
| `cigarette_smokers` | `0` | 6 | 684.8 | 6.26 | **6.05** | **113.2×** | 125.0 | **1.88** | **66.7×** |
| `asynch_interface` | `0` | 12 | 637.8 | 5.77 | **5.74** | **111.2×** | 119.0 | **1.83** | **65.1×** |
| `die_hard` | `12` | 14 | 645.2 | 5.71 | **6.45** | **100.1×** | 119.6 | **1.84** | **64.9×** |
| `tcommit` | `0` | 34 | 643.4 | 6.74 | **5.98** | **107.6×** | 123.5 | **1.84** | **67.0×** |
| `tcommit_deadlock` | `11` | 30 | 642.2 | 6.73 | **6.38** | **100.7×** | 123.7 | **1.86** | **66.5×** |
| `dining_philosophers` | `0` | 58 | 736.8 | 6.94 | **7.15** | **103.1×** | 139.8 | **1.84** | **75.8×** |
| `missionaries_and_cannibals` | `12` | 61 | 698.2 | 7.31 | **7.65** | **91.3×** | 130.7 | **1.89** | **69.1×** |
| `echo` | `0` | 75 | 767.9 | 8.22 | **7.35** | **104.5×** | 150.7 | **1.98** | **75.9×** |
| `two_phase` | `0` | 288 | 670.0 | 8.52 | **7.59** | **88.2×** | 128.1 | **1.95** | **65.6×** |
| `simplified_paxos` | `0` | 1,207 | 1,649.9 | 7,868.81 | **49.53** | **33.3×** | 440.7 | **5.53** | **79.7×** |
| `inner_fifo` | `0` | 3,864 | 740.2 | 17.94 | **11.68** | **63.4×** | 144.7 | **2.56** | **56.5×** |
| **Total (all 12)** | — | — | **9,173.9** | 7,954.7 | **128.4** | **71.4×** | — | — | — |

### Multi-Core (`-workers 4`, `-workers auto`) & `-noTrace` Results

| Benchmark | Mode | Java TLC (ms) | **IronTLA v7 (ms)** | **Speedup vs Java** | Java RSS (MB) | **v7 RSS (MB)** | **RSS Ratio** |
| :--- | :---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `simplified_paxos` | `-workers 4` | 1,275.4 | **31.81** | **40.1×** | 440.3 | **12.95** | **34.0×** |
| `inner_fifo` | `-workers 4` | 739.3 | **10.40** | **71.1×** | 145.8 | **10.34** | **14.1×** |
| `simplified_paxos` | `-workers auto` | 1,399.6 | **35.09** | **39.9×** | 444.0 | **12.98** | **34.2×** |
| `inner_fifo` | `-workers auto` | 795.9 | **12.64** | **63.0×** | 146.8 | **10.30** | **14.3×** |
| `simplified_paxos` | `-noTrace` | — | **51.96** | — | 440.7 | **5.44** | **81.0×** |
| `inner_fifo` | `-noTrace` | — | **11.88** | — | 144.7 | **2.47** | **58.6×** |

Full v0 → v7 progression, methodology, and details are recorded in [`tests/bench_results.md`](tests/bench_results.md).
