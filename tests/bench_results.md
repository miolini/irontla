# 3-Way Head-to-Head Benchmark: Java TLC vs `warpspec 0.3.1` vs IronTLA

## Setup & Methodology
- **Java TLC:** Official `vendor/tla2tools.jar` (`v1.7.4` / `TLC2 Version 2.19`, `2.17 MB`) on Homebrew OpenJDK 25.0.2 (`372 MB` JDK, `-XX:+UseParallelGC`).
- **`warpspec 0.3.1`:** Official prebuilt arm64-darwin release from [`praveenperera/warpspec`](https://github.com/praveenperera/warpspec) (`warpspec` `51.7 MB` + `tla-gpu-gen` `0.0 MB` = `51.7 MB`; links `Metal`, `CoreFoundation`, `Foundation`, `libobjc`, `libiconv`, `libSystem`). Uses `--cpu --cpu-backend auto` (in-process Cranelift JIT when representable in LIR, falling back to C compiler or `rustc` runner). Measured both **Cold** (`--no-cache`, fresh generate + JIT/compile + run) and **Warm** (cached via `--cache-dir`).
- **IronTLA:** `build/irontla` (`1083 KB` standalone pure `no_std` arm64 LLVM IR binary, `0` undefined libc symbols, zero runtime compiler/JIT/JVM dependencies).
- **Fairness:** All tools run on CPU (`-workers 1` / `--cpu --threads 1`, plus `-workers 4` / `--cpu --threads 4` for multi-core), `3` runs per benchmark (median wall-clock `ms` and peak RSS `MB` via `/usr/bin/time -l`), verifying exact TLC exit code and distinct-state count.

## Single-Worker Results Across All 12 Golden Benchmarks (`-workers 1` / `--threads 1`)

| Benchmark | Exit | Distinct | Java TLC (ms) | `warpspec 0.3.1` Cold (ms) | `warpspec 0.3.1` Warm (ms) | **IronTLA (ms)** | Iron vs Java | Iron vs `warpspec` (Warm) | Peak RSS (Java / `warpspec` / **IronTLA** MB) |
| :--- | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :---: |
| `hour_clock` | `0` | 12 | 607.7 | 10.0 | 11.49 | **5.51** | **110.3x** | **2.1x** | 123.5 / 11.7 / **2.19** |
| `cigarette_smokers` | `0` | 6 | 624.5 | 12.3 | 12.37 | **5.37** | **116.3x** | **2.3x** | 125.4 / 12.6 / **2.36** |
| `asynch_interface` | `0` | 12 | 609.5 | 10.6 | 11.36 | **6.09** | **100.1x** | **1.9x** | 124.2 / 11.9 / **2.19** |
| `die_hard` | `12` | 14 | 609.9 | 11.2 | 12.04 | **5.84** | **104.4x** | **2.1x** | 124.8 / 12.2 / **2.33** |
| `tcommit` | `0` | 34 | 614.1 | 10.9 | 12.24 | **4.88** | **125.9x** | **2.5x** | 123.7 / 12.0 / **2.27** |
| `tcommit_deadlock` | `11` | 30 | 600.1 | 11.6 | 11.83 | **5.14** | **116.7x** | **2.3x** | 123.4 / 12.2 / **2.34** |
| `dining_philosophers` | `0` | 58 | 682.0 | 18.4 | 16.59 | **7.76** | **87.9x** | **2.1x** | 140.6 / 13.0 / **3.06** |
| `missionaries_and_cannibals` | `12` | 61 | 649.3 | 14.2 | 15.60 | **6.50** | **99.8x** | **2.4x** | 131.0 / 12.6 / **2.39** |
| `echo` | `0` | 75 | 712.8 | 91.9 | 17.80 | **6.27** | **113.7x** | **2.8x** | 150.9 / 11.9 / **2.53** |
| `two_phase` | `0` | 288 | 638.4 | 15.1 | 16.34 | **7.24** | **88.2x** | **2.3x** | 128.9 / 12.8 / **2.47** |
| `simplified_paxos` | `0` | 1,207 | 1571.2 | 1390.6 | 121.84 | **54.87** | **28.6x** | **2.2x** | 441.6 / 25.3 / **7.25** |
| `inner_fifo` | `0` | 3,864 | 682.7 | 35.9 | 35.52 | **10.64** | **64.2x** | **3.3x** | 146.2 / 13.1 / **3.16** |

## Multi-Core Parallel BFS (`-workers 4` / `--threads 4`)

| Benchmark | Java TLC (ms) | `warpspec 0.3.1` Warm (ms) | **IronTLA (ms)** | Iron vs Java | Iron vs `warpspec` | Peak RSS (Java / `warpspec` / **IronTLA** MB) |
| :--- | ---: | ---: | ---: | ---: | ---: | :---: |
| `simplified_paxos` | 1070.0 | 122.12 | **41.40** | **25.8x** | **2.9x** | 440.2 / 25.3 / **21.89** |
| `inner_fifo` | 676.9 | 37.15 | **9.87** | **68.6x** | **3.8x** | 146.7 / 13.1 / **16.31** |

## Large-Scale Stress Benchmark: `3.1 Chandy-Lamport` (3,500,791 generated / 604,236 distinct, depth 28)

| Workers | Java TLC (ms) | `warpspec 0.3.1` Cold (ms) | `warpspec 0.3.1` Warm (ms) | **IronTLA (ms)** | Iron vs Java | Iron vs `warpspec` (Warm) | Peak RSS (Java / `warpspec` / **IronTLA** MB) |
| :---: | ---: | ---: | ---: | ---: | ---: | ---: | :---: |
| `1` | 191667.3 | 6902.0 | 6314.5 | **4689.4** | **40.87x** | **1.35x** | 2909.5 / 423.1 / **356.1** |
| `4` | 81046.1 | — | 2330.1 | **2583.1** | **31.38x** | **0.90x** | 3042.1 / 437.3 / **362.2** |

## Summary & Key Takeaways

- **Spec Compatibility (12 Official `tlaplus/Examples` Specs):** Java TLC **12/12**, **IronTLA 12/12**, `warpspec 0.3.1` **12/12**.
- **IronTLA vs `warpspec 0.3.1` (on the 12 golden specs `warpspec` supports, `-workers 1`):**
  - **Cold (first-run end-to-end):** IronTLA takes `126.1 ms` total vs `warpspec`'s `1632.7 ms` (**12.9x** faster).
  - **Warm (cached):** IronTLA takes `126.1 ms` total vs `warpspec`'s `295.0 ms` (**2.3x** median speedup).
- **IronTLA vs Java TLC (all 12 golden specs, `-workers 1`):** `126.1 ms` total vs `8602.1 ms` (**68.2x** overall, **102.2x** median speedup, **54.1x** median peak RSS reduction).
- **Footprint & Dependencies:** IronTLA **`1083 KB`** standalone `no_std` binary (`0` undefined libc symbols) vs `warpspec 0.3.1` `51.7 MB` (`warpspec` `51.7 MB` + `tla-gpu-gen` `0.0 MB`, embedded Cranelift JIT + Metal/Foundation + `c`/`rustc` fallback) vs Java TLC `2.17 MB` JAR (+ `372 MB` OpenJDK).
