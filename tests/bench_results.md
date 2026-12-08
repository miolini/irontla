# 3-Way Head-to-Head Benchmark: Java TLC vs `warpspec 0.2.1` vs IronTLA

## Setup & Methodology
- **Java TLC:** Official `vendor/tla2tools.jar` (`v1.7.4` / `TLC2 Version 2.19`, `2.17 MB`) on Homebrew OpenJDK 25.0.2 (`372 MB` JDK, `-XX:+UseParallelGC`).
- **`warpspec 0.2.1`:** Official prebuilt arm64-darwin release from [`praveenperera/warpspec`](https://github.com/praveenperera/warpspec) (`warpspec` `20.7 MB` + `tla-gpu-gen` `8.5 MB` = `29.2 MB`; links `Metal`, `CoreFoundation`, `Foundation`, `libobjc`, `libiconv`, `libSystem`). Uses `--cpu --cpu-backend auto` (in-process Cranelift JIT when representable in LIR, falling back to C compiler or `rustc` runner). Measured both **Cold** (`--no-cache`, fresh generate + JIT/compile + run) and **Warm** (cached via `--cache-dir`).
- **IronTLA:** `build/irontla` (`477 KB` standalone pure `no_std` arm64 LLVM IR binary, `0` undefined libc symbols, zero runtime compiler/JIT/JVM dependencies).
- **Fairness:** All tools run on CPU (`-workers 1` / `--cpu --threads 1`, plus `-workers 4` / `--cpu --threads 4` for multi-core), `3` runs per benchmark (median wall-clock `ms` and peak RSS `MB` via `/usr/bin/time -l`), verifying exact TLC exit code and distinct-state count.

## Single-Worker Results Across All 12 Golden Benchmarks (`-workers 1` / `--threads 1`)

| Benchmark | Exit | Distinct | Java TLC (ms) | `warpspec 0.2.1` Cold (ms) | `warpspec 0.2.1` Warm (ms) | **IronTLA (ms)** | Iron vs Java | Iron vs `warpspec` (Warm) | Peak RSS (Java / `warpspec` / **IronTLA** MB) |
| :--- | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :---: |
| `hour_clock` | `0` | 12 | 710.2 | 30.7 | 16.61 | **6.09** | **116.7x** | **2.7x** | 120.3 / 10.1 / **1.89** |
| `cigarette_smokers` | `0` | 6 | 674.3 | 39.1 | 21.27 | **6.87** | **98.2x** | **3.1x** | 121.2 / 11.0 / **1.98** |
| `asynch_interface` | `0` | 12 | 663.7 | 33.6 | 19.67 | **6.30** | **105.3x** | **3.1x** | 120.3 / 10.5 / **1.91** |
| `die_hard` | `12` | 14 | 664.3 | 37.6 | 21.53 | **6.23** | **106.6x** | **3.5x** | 124.2 / 11.5 / **1.95** |
| `tcommit` | `0` | 34 | 648.4 | 44.9 | 21.77 | **6.28** | **103.2x** | **3.5x** | 123.0 / 11.7 / **1.94** |
| `tcommit_deadlock` | `11` | 30 | 637.5 | 42.8 | 24.80 | **7.30** | **87.3x** | **3.4x** | 123.0 / 12.8 / **1.98** |
| `dining_philosophers` | `0` | 58 | 729.7 | 97.3 | 40.60 | **9.14** | **79.8x** | **4.4x** | 140.6 / 23.6 / **2.86** |
| `missionaries_and_cannibals` | `12` | 61 | 731.1 | 41.2 | 23.18 | **7.56** | **96.7x** | **3.1x** | 130.5 / 12.4 / **2.02** |
| `echo` | `0` | 75 | 804.6 | 105.5 | 35.21 | **9.20** | **87.4x** | **3.8x** | 149.1 / 18.7 / **2.09** |
| `two_phase` | `0` | 288 | 804.9 | 43.2 | 21.75 | **7.82** | **102.9x** | **2.8x** | 127.8 / 14.3 / **2.05** |
| `simplified_paxos` | `0` | 1,207 | 1718.7 | 2246.1 | 725.88 | **60.87** | **28.2x** | **11.9x** | 439.9 / 265.8 / **6.91** |
| `inner_fifo` | `0` | 3,864 | 736.6 | 54.8 | 27.62 | **12.32** | **59.8x** | **2.2x** | 146.2 / 23.3 / **2.66** |

## Multi-Core Parallel BFS (`-workers 4` / `--threads 4`)

| Benchmark | Java TLC (ms) | `warpspec 0.2.1` Warm (ms) | **IronTLA (ms)** | Iron vs Java | Iron vs `warpspec` | Peak RSS (Java / `warpspec` / **IronTLA** MB) |
| :--- | ---: | ---: | ---: | ---: | ---: | :---: |
| `simplified_paxos` | 1193.5 | 722.27 | **46.59** | **25.6x** | **15.5x** | 435.2 / 266.1 / **22.50** |
| `inner_fifo` | 733.1 | 31.08 | **56.29** | **13.0x** | **0.6x** | 146.1 / 23.4 / **17.69** |

## Large-Scale Stress Benchmark: `3.1 Chandy-Lamport` (3,500,791 generated / 604,236 distinct, depth 28)

| Workers | Java TLC (ms) | `warpspec 0.2.1` Cold (ms) | `warpspec 0.2.1` Warm (ms) | **IronTLA (ms)** | Iron vs Java | Iron vs `warpspec` (Warm) | Peak RSS (Java / `warpspec` / **IronTLA** MB) |
| :---: | ---: | ---: | ---: | ---: | ---: | ---: | :---: |
| `1` | 245019.1 | TIMEOUT | — | **5741.9** | **42.67x** | — | 3085.6 / — / **453.8** |
| `4` | 198061.3 | TIMEOUT | — | **4347.3** | **45.56x** | — | 3008.0 / — / **464.3** |

- **`warpspec 0.2.1` on `3.1 Chandy-Lamport`:** `TIMEOUT` — `tla-gpu-gen codegen hung >60s (observed >7m42s, >3.2 GB RAM without finishing codegen)`

## Summary & Key Takeaways

- **Spec Compatibility (12 Official `tlaplus/Examples` Specs):** Java TLC **12/12**, **IronTLA 12/12**, `warpspec 0.2.1` **12/12**.
- **IronTLA vs `warpspec 0.2.1` (on the 12 golden specs `warpspec` supports, `-workers 1`):**
  - **Cold (first-run end-to-end):** IronTLA takes `146.0 ms` total vs `warpspec`'s `2816.7 ms` (**19.3x** faster).
  - **Warm (cached):** IronTLA takes `146.0 ms` total vs `warpspec`'s `999.9 ms` (**3.3x** median speedup).
- **IronTLA vs Java TLC (all 12 golden specs, `-workers 1`):** `146.0 ms` total vs `9524.2 ms` (**65.2x** overall, **97.4x** median speedup, **63.3x** median peak RSS reduction).
- **Footprint & Dependencies:** IronTLA **`477 KB`** standalone `no_std` binary (`0` undefined libc symbols) vs `warpspec 0.2.1` `29.2 MB` (`warpspec` `20.7 MB` + `tla-gpu-gen` `8.5 MB`, embedded Cranelift JIT + Metal/Foundation + `c`/`rustc` fallback) vs Java TLC `2.17 MB` JAR (+ `372 MB` OpenJDK).

## Large-Scale Real-World Benchmark: `AtomicLog.tla` (`Vanlightly/log-drive-specs`, Apple M2 Pro 12-Core, 32 GB RAM)

Measured head-to-head on Jack Vanlightly's [`AtomicLog.tla`](https://github.com/Vanlightly/log-drive-specs) using IronTLA's pure `no_std` LLVM IR **Native Packed-State CPU AOT Compiler** (`src/aot_cpu.ll` + `runtime/aot_bfs_runtime.ll`, packing states to `56–64 B` with lock-free read-before-CAS deduplication) vs `warpspec 0.2.1` (Cranelift JIT):

| `AtomicLog.tla` Config | Distinct States | Generated | Depth | Mode | `warpspec 0.2.1` | **IronTLA (`--aot-cpu`)** | Speedup vs `warpspec` |
| :--- | ---: | ---: | :---: | :--- | ---: | ---: | ---: |
| `SingletonDrive` (`-deadlock`) | `1,554,534` | `4,089,061` | `20` | 1T Warm | `0.61s` | **`0.37s`** (`366ms` search) | **1.65x faster** |
| `SingletonDrive` (`-deadlock`) | `1,554,534` | `4,089,061` | `20` | 12T Warm | `0.11s` | **`0.09s`** (`81ms` search) | **1.22x faster** |
| `SingletonDrive` (`-deadlock`) | `1,554,534` | `4,089,061` | `20` | 12T Cold | — | **`0.53s`** (`94ms` search) | — |
| `QuorumDriveTree` (`-deadlock`) | `65,606,927` | `295,847,264` | `29` | 12T Cold | `4.37s` | **`3.41s`** (`2.73s` search, `108.5M st/s`) | **1.28x faster** |
| `QuorumDriveTree` (`-deadlock`) | `65,606,927` | `295,847,264` | `29` | 12T Warm | `4.82s` | **`2.73s`** (`2.70s` search, `109.5M st/s`) | **1.77x faster** |
| `QuorumDriveTree` (`-deadlock`, `--compact --fp-bits 28 --shards 8`) | `65,606,927` | `295,764,044` | `29` | 12T Warm (`v0.3.0`) | `4.82s` | **`1.75s`** (`1.72s` search, **`172.0M st/s`**, `1.58 GB` RSS) | **2.75x faster** |
| `QuorumDriveTree` (`-deadlock`, zero-flag default) | `65,606,927` | `295,764,044` | `29` | Auto-adaptive (no flags) | `4.82s` | **`2.50s`** search (**`118.4M st/s`**, auto 12T + AOT) | **1.93x faster** |
| **`Grid1B` (1.00B distinct, `--compact --fp-bits 31 --shards 8`)** | **`1,000,000,000`** | **`2,997,000,001`** | `2998` | **12T Cold (`v0.3.0`)** | — | **`17.44s`** (**`16.90s`** search, **`177.4M st/s`**, `8.63 GB` RSS) | **8.63 B/state, 0 swaps** |

- **Bug-Reproducing & Ultra-Large Config Parity:**
  - `AtomicLog_B1.cfg`: `AL_CheckTailIncludesCompletedAppends` violated in `54ms` (`2,451,488` gen / `677,747` distinct).
  - `AtomicLog_B3.cfg`: `AL_CheckTailPrefixIsWritten` violated in `11ms` (`48,712` gen / `20,394` distinct).
  - `AtomicLog_B4.cfg`: `AL_CheckTailIncludesCompletedAppends` violated in `9ms` (`158,381` gen / `50,179` distinct).
  - `AtomicLog_2.5B.cfg` (`Instances={i1,i2}`, `-depth 15`, `--compact --fp-bits 30`): `287,580,118` gen / `68,443,438` distinct in `5.63s` (`51.0M st/s`).
  - `AtomicLog_13B.cfg` (`QuorumOverStrippedDriveTree`, `-depth 15`, `--compact --fp-bits 30`): `59,991,865` gen / `11,978,328` distinct in `1.61s` (`37.2M st/s`).
