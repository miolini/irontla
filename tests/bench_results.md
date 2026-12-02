# IronTLA vs Java TLC Head-to-Head Benchmark

## Setup & Methodology
- **Java TLC:** Official `vendor/tla2tools.jar` (`v1.7.4` / `TLC2 Version 2.19`, `2.17 MB`) on Homebrew OpenJDK 25.0.2 (`372 MB` JDK, `-XX:+UseParallelGC`).
- **IronTLA:** `build/irontla` (`106.2 KB` standalone pure `no_std` arm64 LLVM IR binary, `0` undefined libc symbols).
- **Flags:** Both run single-threaded with `-workers 1 -cleanup -config <cfg> [extra] <spec>` (identical exit codes verified on every run).
- **Measurement:** `3` runs per benchmark (`2` for `simplified_paxos`) after 1 warmup run; **median** wall-clock time (`ms`) and **median** peak RSS (`MB`) via macOS `/usr/bin/time -l`.

## Results Across All 12 Golden Benchmarks

| Benchmark | Exit | Distinct States | Java TLC (ms) | IronTLA (ms) | Speedup | Java RSS (MB) | IronTLA RSS (MB) | RSS Ratio |
| :--- | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `hour_clock` | `0` | 12 | 625.7 | 5.77 | **108.4x** | 123.4 | 1.61 | **76.7x** |
| `cigarette_smokers` | `0` | 6 | 646.7 | 6.26 | **103.2x** | 122.9 | 1.67 | **73.5x** |
| `asynch_interface` | `0` | 12 | 633.6 | 5.77 | **109.8x** | 123.8 | 1.62 | **76.2x** |
| `die_hard` | `12` | 14 | 635.9 | 5.71 | **111.3x** | 124.3 | 1.66 | **75.1x** |
| `tcommit` | `0` | 34 | 625.1 | 6.74 | **92.8x** | 122.7 | 1.77 | **69.5x** |
| `tcommit_deadlock` | `11` | 30 | 637.7 | 6.73 | **94.8x** | 123.7 | 1.75 | **70.7x** |
| `dining_philosophers` | `0` | 58 | 718.8 | 6.94 | **103.6x** | 140.9 | 2.17 | **64.9x** |
| `missionaries_and_cannibals` | `12` | 61 | 686.8 | 7.31 | **94.0x** | 130.3 | 2.73 | **47.6x** |
| `echo` | `0` | 75 | 761.7 | 8.22 | **92.7x** | 150.0 | 2.25 | **66.7x** |
| `two_phase` | `0` | 288 | 673.5 | 8.52 | **79.0x** | 128.3 | 3.66 | **35.1x** |
| `simplified_paxos` | `0` | 1,207 | 1699.8 | 7868.81 | **0.2x** | 442.5 | 251.34 | **1.8x** |
| `inner_fifo` | `0` | 3,864 | 728.8 | 17.94 | **40.6x** | 143.5 | 16.09 | **8.9x** |

## Summary & Key Takeaways

- **Artifact Footprint:** `106.2 KB` standalone `no_std` binary vs `2.17 MB` JAR + `372 MB` OpenJDK runtime (**~3,500x** smaller deployment footprint).
- **Wall-Clock Speed:**
  - **Median speedup:** **94.4x** faster than Java TLC (geometric mean: **54.9x** across all 12 benchmarks).
  - **11 non-symmetry benchmarks total:** Java TLC `7374.2 ms` vs IronTLA `85.9 ms` (**85.8x** faster — IronTLA checks `inner_fifo`'s 3,864 distinct / 9,660 generated states in `17.9 ms` vs Java's `728.8 ms`).
  - **All 12 benchmarks total (incl. `simplified_paxos`):** Java TLC `9074.0 ms` vs IronTLA `7954.7 ms`.
  - **`simplified_paxos` (`SYMMETRY`):** IronTLA is currently slower (`7869 ms` vs Java `1700 ms`) because it evaluates all 144 symmetry permutations per generated state (`13,290 * 144 ≈ 1.9M` state permutes) rather than caching/short-circuiting symmetry orbits or pre-evaluating `Message`.
- **Peak Memory (RSS):**
  - **Median RSS reduction:** **68.1x** lower peak memory than Java TLC (`~1.4–2.5 MB` typical for IronTLA vs `~130–250 MB` for JVM + TLC).
- **Correctness:** 12/12 exact exit-code match (`0`, `11`, `12`) and exact TLC state/depth/trace parity.
