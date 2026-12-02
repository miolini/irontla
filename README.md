# IronTLA

An end-to-end, drop-in replacement for **TLA+ / TLC** implemented **100% in `no_std` LLVM IR (`.ll`)** — zero C, zero Rust, zero libc calls.

- **18,328 lines** of hand-written modern LLVM IR (opaque `ptr`, `arm64-apple-macosx14.0.0`)
- **106 KB** standalone Mach-O binary (`nm -u build/irontla` = **0 undefined symbols**)
- **12/12 PASS** against official TLA+ `tlc2.TLC` v1.7.4 (`TLC2 Version 2.19`) across real specs from [`tlaplus/Examples`](https://github.com/tlaplus/Examples)
- **94.4× median speedup** and **68.1× median peak RSS reduction** vs Java TLC (single-threaded)

---

## Architecture

| Module | Lines | Responsibility |
| :--- | ---: | :--- |
| [`runtime/sys.ll`](runtime/sys.ll) | 141 | Raw macOS arm64 `svc #0x80` syscalls (`read`, `write`, `open`, `close`, `fstat64`, `lseek`, `mmap`, `munmap`, `exit`) and `_start` entry point |
| [`runtime/mem.ll`](runtime/mem.ll) | 433 | `mmap`-backed bump `%Arena`, growable `%Buf`, and `"no-builtins"` memory/string primitives |
| [`runtime/io.ll`](runtime/io.ll) | 332 | Buffered stdout/stderr writer, `i64`/`u64` formatting, file reader, and `str_to_i64` |
| [`runtime/hash.ll`](runtime/hash.ll) | 579 | FNV-1a + SplitMix64 hashing, open-addressing 64-bit `%FpSet`, and global string interning table |
| [`src/abi.ll`](src/abi.ll) | 310 | Shared zero-padding LLVM IR struct layouts, enum constants, and size verification |
| [`src/lexer.ll`](src/lexer.ll) | 1,768 | TLA+ & `.cfg` tokenizer (nested `(* *)` comments, layout-sensitive `/\` and `\/` junction lists) |
| [`src/parser.ll`](src/parser.ll) | 3,368 | Recursive-descent + precedence-climbing TLA+ module & `.cfg` parser (`EXTENDS`, `INSTANCE ... WITH`, `LET`, `EXCEPT`, `LAMBDA`, `SYMMETRY`, etc.) |
| [`src/value.ll`](src/value.ll) | 2,467 | Canonical TLA+ dynamic values (`Bool`, `Int64`, `Str`/`ModelVal`, `Set`, `Seq`, `Record`, `Func`, `Interval`), structural equality, 64-bit fingerprinting, pretty-printing, and symmetry permutation helpers |
| [`src/eval.ll`](src/eval.ll) | 6,344 | Expression evaluator, standard library (`Naturals`, `Integers`, `Sequences`, `FiniteSets`, `TLC`, `Bags`), lazy infinite-set membership, recursive functions, `ENABLED`, and nondeterministic `Init`/`Next` state enumerator |
| [`src/checker.ll`](src/checker.ll) | 1,062 | BFS state-space explorer, 64-bit fingerprint deduplication, symmetry group reduction, parent-index counterexample trace reconstruction, invariant/deadlock/constraint checking |
| [`src/main.ll`](src/main.ll) | 1,237 | TLC-compatible CLI (`-config`, `-deadlock`, `-workers`, `-nowarning`, `-terse`, `-depth`, `-cleanup`, `-metadir`) and exit codes (`0`, `1`, `10`, `11`, `12`, `14`, `75–77`, `150–151`) |

See [`docs/architecture.md`](docs/architecture.md) and [`research/llvm_nostd.md`](research/llvm_nostd.md) for the full ABI, memory layouts, and `no_std` toolchain details.

---

## Building & Running (macOS arm64)

Requirements: Xcode Command Line Tools (`/usr/bin/clang`), optionally Homebrew LLVM (`llvm-as`) for IR verification.

```sh
# Build build/irontla (100% .ll -> 106 KB binary)
make

# Verify LLVM IR syntax and confirm 0 undefined libc symbols
make verify-ir
make check-nostd

# Run the no_std runtime self-test suite (syscalls, file I/O, arena, interner, 150k FpSet inserts)
make test-runtime

# Run IronTLA on a TLA+ spec
./build/irontla -config MySpec.cfg MySpec.tla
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

### Benchmark Results (Apple Silicon arm64, `-workers 1 -cleanup`, median of 3 runs)

| Benchmark | Exit | Distinct States | Java TLC (ms) | IronTLA (ms) | Speedup | Java RSS (MB) | IronTLA RSS (MB) | RSS Ratio |
| :--- | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `hour_clock` | `0` | 12 | 625.7 | 5.77 | **108.4×** | 123.4 | 1.61 | **76.7×** |
| `cigarette_smokers` | `0` | 6 | 646.7 | 6.26 | **103.2×** | 122.9 | 1.67 | **73.5×** |
| `asynch_interface` | `0` | 12 | 633.6 | 5.77 | **109.8×** | 123.8 | 1.62 | **76.2×** |
| `die_hard` | `12` | 14 | 635.9 | 5.71 | **111.3×** | 124.3 | 1.66 | **75.1×** |
| `tcommit` | `0` | 34 | 625.1 | 6.74 | **92.8×** | 122.7 | 1.77 | **69.5×** |
| `tcommit_deadlock` | `11` | 30 | 637.7 | 6.73 | **94.8×** | 123.7 | 1.75 | **70.7×** |
| `dining_philosophers` | `0` | 58 | 718.8 | 6.94 | **103.6×** | 140.9 | 2.17 | **64.9×** |
| `missionaries_and_cannibals` | `12` | 61 | 686.8 | 7.31 | **94.0×** | 130.3 | 2.73 | **47.6×** |
| `echo` | `0` | 75 | 761.7 | 8.22 | **92.7×** | 150.0 | 2.25 | **66.7×** |
| `two_phase` | `0` | 288 | 673.5 | 8.52 | **79.0×** | 128.3 | 3.66 | **35.1×** |
| `simplified_paxos` | `0` | 1,207 | 1699.8 | 7868.81 | **0.2×** | 442.5 | 251.34 | **1.8×** |
| `inner_fifo` | `0` | 3,864 | 728.8 | 17.94 | **40.6×** | 143.5 | 16.09 | **8.9×** |

Full benchmark methodology and details are recorded in [`tests/bench_results.md`](tests/bench_results.md).
