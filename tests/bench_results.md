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
