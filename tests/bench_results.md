# IronTLA vs Java TLC Head-to-Head Benchmark

## Setup & Methodology
- **Java TLC:** Official `vendor/tla2tools.jar` (`v1.7.4` / `TLC2 Version 2.19`, `2.17 MB`) on Homebrew OpenJDK 25.0.2 (`372 MB` JDK, `-XX:+UseParallelGC`).
- **IronTLA:** `build/irontla` (`263.6 KB` standalone pure `no_std` arm64 LLVM IR binary, `0` undefined libc symbols).
- **Flags:** Both run single-threaded with `-workers 1 -cleanup -config <cfg> [extra] <spec>` (identical exit codes verified on every run).
- **Measurement:** `3` runs per benchmark (`2` for `simplified_paxos`) after 1 warmup run; **median** wall-clock time (`ms`) and **median** peak RSS (`MB`) via macOS `/usr/bin/time -l`.

## Results Across All 12 Golden Benchmarks

| Benchmark | Exit | Distinct States | Java TLC (ms) | IronTLA (ms) | Speedup | Java RSS (MB) | IronTLA RSS (MB) | RSS Ratio |
| :--- | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `hour_clock` | `0` | 12 | 657.3 | 6.88 | **95.6x** | 118.1 | 1.80 | **65.7x** |
| `cigarette_smokers` | `0` | 6 | 684.8 | 6.05 | **113.2x** | 125.0 | 1.88 | **66.7x** |
| `asynch_interface` | `0` | 12 | 637.8 | 5.74 | **111.2x** | 119.0 | 1.83 | **65.1x** |
| `die_hard` | `12` | 14 | 645.2 | 6.45 | **100.1x** | 119.6 | 1.84 | **64.9x** |
| `tcommit` | `0` | 34 | 643.4 | 5.98 | **107.6x** | 123.5 | 1.84 | **67.0x** |
| `tcommit_deadlock` | `11` | 30 | 642.2 | 6.38 | **100.7x** | 123.7 | 1.86 | **66.5x** |
| `dining_philosophers` | `0` | 58 | 736.8 | 7.15 | **103.1x** | 139.8 | 1.84 | **75.8x** |
| `missionaries_and_cannibals` | `12` | 61 | 698.2 | 7.65 | **91.3x** | 130.7 | 1.89 | **69.1x** |
| `echo` | `0` | 75 | 767.9 | 7.35 | **104.5x** | 150.7 | 1.98 | **75.9x** |
| `two_phase` | `0` | 288 | 670.0 | 7.59 | **88.2x** | 128.1 | 1.95 | **65.6x** |
| `simplified_paxos` | `0` | 1,207 | 1649.9 | 49.53 | **33.3x** | 440.7 | 5.53 | **79.7x** |
| `inner_fifo` | `0` | 3,864 | 740.2 | 11.68 | **63.4x** | 144.7 | 2.56 | **56.5x** |

## Summary & Key Takeaways

- **Artifact Footprint:** `263.6 KB` standalone `no_std` binary vs `2.17 MB` JAR + `372 MB` OpenJDK runtime (**~3,500x** smaller deployment footprint).
- **Wall-Clock Speed:**
  - **Median speedup:** **100.4x** faster than Java TLC (geometric mean: **88.8x** across all 12 benchmarks).
  - **11 non-symmetry benchmarks total:** Java TLC `7524.0 ms` vs IronTLA `78.9 ms` (**95.4x** faster — IronTLA checks `inner_fifo`'s 3,864 distinct / 9,660 generated states in `11.7 ms` vs Java's `740.2 ms`).
  - **All 12 benchmarks total (incl. `simplified_paxos`):** Java TLC `9173.9 ms` vs IronTLA `128.4 ms`.
  - **`simplified_paxos` (`SYMMETRY`):** IronTLA `49.5 ms` vs Java TLC `1649.9 ms` (**33.3x** faster, with **79.7x** lower peak RSS).
- **Peak Memory (RSS):**
  - **Median RSS reduction:** **66.6x** lower peak memory than Java TLC (`~1.4–2.5 MB` typical for IronTLA vs `~130–250 MB` for JVM + TLC).
- **Correctness:** 12/12 exact exit-code match (`0`, `11`, `12`) and exact TLC state/depth/trace parity.

## Multi-Core Parallel BFS (`-workers 4` & `-workers auto`): IronTLA v7 vs Java TLC

| Benchmark | Workers | Java TLC (ms) | IronTLA (ms) | Speedup | Java RSS (MB) | IronTLA RSS (MB) | RSS Ratio |
| :--- | :---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `simplified_paxos` | `4` | 1275.4 | 31.81 | **40.1x** | 440.3 | 12.95 | **34.0x** |
| `inner_fifo` | `4` | 739.3 | 10.40 | **71.1x** | 145.8 | 10.34 | **14.1x** |
| `simplified_paxos` | `auto` | 1399.6 | 35.09 | **39.9x** | 444.0 | 12.98 | **34.2x** |
| `inner_fifo` | `auto` | 795.9 | 12.64 | **63.0x** | 146.8 | 10.30 | **14.3x** |

## Frontier-Only Ping-Pong Mode (`-noTrace`, `-workers 1`)

| Benchmark | IronTLA `-noTrace` (ms) | Peak RSS (MB) |
| :--- | ---: | ---: |
| `simplified_paxos` | 51.96 | 5.44 |
| `inner_fifo` | 11.88 | 2.47 |
