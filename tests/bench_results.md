# 3-Way Head-to-Head Benchmark: Java TLC vs warpspec vs IronTLA

## Setup & Methodology
- **Java TLC:** Official `vendor/tla2tools.jar` (`v1.7.4` / `TLC2 Version 2.19`, `2.17 MB`) on Homebrew OpenJDK 25.0.2 (`372 MB` JDK, `-XX:+UseParallelGC`).
- **`warpspec`:** [`praveenperera/warpspec`](https://github.com/praveenperera/warpspec) v0.1.0 built in `--release` (`warpspec` `1.7 MB` + `tla-gpu-gen` `4.1 MB` = `5.8 MB`, links `libSystem` + `libiconv`, requires `cargo`/`rustc` at runtime to AOT-compile each spec into a cached native Rust runner). Measured both **Cold** (per-spec generate + Rust compile + run, with shared driver deps pre-cached) and **Warm** (cached runner execution via `--cache-dir`).
- **IronTLA:** `build/irontla` (`460 KB` standalone pure `no_std` arm64 LLVM IR binary, `0` undefined libc symbols, zero runtime compiler/JVM dependencies).
- **Fairness:** All tools run single-threaded (`-workers 1` / `--threads 1`), `3` runs per benchmark (median wall-clock `ms` and peak RSS `MB` via `/usr/bin/time -l`), verifying exact TLC exit code and distinct-state count.

## Single-Worker Results Across All 12 Golden Benchmarks (`-workers 1` / `--threads 1`)

| Benchmark | Exit | Distinct | Java TLC (ms) | `warpspec` Cold (ms) | `warpspec` Warm (ms) | **IronTLA (ms)** | Iron vs Java | Iron vs `warpspec` (Warm) | Peak RSS (Java / `warpspec` / **IronTLA** MB) |
| :--- | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :---: |
| `hour_clock` | `0` | 12 | 610.7 | 2192 | 12.82 | **5.60** | **109.1x** | **2.3x** | 124.1 / 4.3 / **1.84** |
| `cigarette_smokers` | `0` | 6 | 637.5 | 2349 | 13.28 | **7.00** | **91.1x** | **1.9x** | 125.4 / 4.6 / **1.94** |
| `asynch_interface` | `0` | 12 | 613.2 | 2159 | 12.92 | **5.41** | **113.4x** | **2.4x** | 122.5 / 4.4 / **1.88** |
| `die_hard` | `12` | 14 | 607.8 | 2209 | 13.76 | **5.44** | **111.6x** | **2.5x** | 124.4 / 4.6 / **1.92** |
| `tcommit` | `0` | 34 | 607.4 | 2241 | 13.54 | **5.79** | **104.9x** | **2.3x** | 122.5 / 4.7 / **1.91** |
| `tcommit_deadlock` | `11` | 30 | 611.3 | 2172 | 14.77 | **5.66** | **108.0x** | **2.6x** | 122.8 / 4.7 / **1.94** |
| `dining_philosophers` | `0` | 58 | 695.5 | 2443 | 16.28 | **7.03** | **98.9x** | **2.3x** | 140.3 / 5.2 / **2.77** |
| `missionaries_and_cannibals` | `12` | 61 | 662.5 | 2214 | 16.21 | **6.25** | **106.0x** | **2.6x** | 130.5 / 4.8 / **1.97** |
| `echo` | `0` | 75 | 737.9 | 2500 | 29.03 | **6.52** | **113.2x** | **4.5x** | 150.1 / 6.5 / **2.05** |
| `two_phase` | `0` | 288 | 674.0 | 2571 | 14.84 | **6.83** | **98.7x** | **2.2x** | 128.7 / 7.2 / **2.02** |
| `simplified_paxos` | `0` | 1,207 | 1596.1 | 25267 | 1219.34 | **52.54** | **30.4x** | **23.2x** | 441.2 / 54.4 / **6.80** |
| `inner_fifo` | `0` | 3,864 | 726.1 | 2414 | 22.10 | **12.28** | **59.1x** | **1.8x** | 144.3 / 61.5 / **2.62** |

## Multi-Core Parallel BFS (`-workers 4` / `--threads 4`)

| Benchmark | Java TLC (ms) | `warpspec` Warm (ms) | **IronTLA (ms)** | Iron vs Java | Peak RSS (Java / `warpspec` / **IronTLA** MB) |
| :--- | ---: | ---: | ---: | ---: | :---: |
| `simplified_paxos` | 1158.3 | 1230.97 | **51.08** | **22.7x** | 435.7 / 54.4 / **14.39** |
| `inner_fifo` | 699.8 | 21.63 | **10.13** | **69.1x** | 146.4 / 61.7 / **10.41** |

## Summary & Key Takeaways

- **Spec Compatibility (12 Official `tlaplus/Examples` Specs):** Java TLC **12/12**, **IronTLA 12/12**, `warpspec` **12/12**.
- **IronTLA vs `warpspec` (on the 12 specs `warpspec` supports):**
  - **Cold (first-run end-to-end):** IronTLA takes `126.3 ms` total vs `warpspec`'s `50732 ms` (**402x** faster — IronTLA needs no `rustc` compile step).
  - **Warm (cached native runner):** IronTLA takes `126.3 ms` total vs `warpspec`'s `1398.9 ms` (**2.4x** median speedup).
- **IronTLA vs Java TLC (all 12 specs, `-workers 1`):** `126.3 ms` total vs `8780.0 ms` (**69.5x** overall, **105.4x** median speedup, **64.7x** median peak RSS reduction).
- **Footprint & Dependencies:** IronTLA **`460 KB`** standalone `no_std` binary (`0` undefined libc symbols) vs `warpspec` `5.8 MB` (+ `cargo`/`rustc` toolchain) vs Java TLC `2.17 MB` JAR (+ `372 MB` OpenJDK).
