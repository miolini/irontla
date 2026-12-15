<div align="center">

<img src="docs/assets/banner.png" alt="IronTLA: no_std LLVM IR TLA+ Model Checker" width="100%" />

<br />

<p>
  <img src="https://img.shields.io/badge/version-v0.18.0-0ea5e9?style=for-the-badge" alt="Version v0.18.0" />
  <img src="https://img.shields.io/badge/LLVM_IR-100%25_.ll-ff6b35?style=for-the-badge&logo=llvm&logoColor=white" alt="100% LLVM IR" />
  <img src="https://img.shields.io/badge/no__std-0_libc_symbols-ec4899?style=for-the-badge" alt="no_std 0 libc symbols" />
  <img src="https://img.shields.io/badge/binary-559_KB_LTO-22c55e?style=for-the-badge" alt="559 KB binary" />
  <img src="https://img.shields.io/badge/tlaplus%2FExamples-192%2F192_(100%25)-22c55e?style=for-the-badge" alt="192/192 100% tlaplus Examples error-free" />
  <img src="https://img.shields.io/badge/tests-118%2F118_PASS-8b5cf6?style=for-the-badge" alt="118/118 tests pass" />
  <img src="https://img.shields.io/badge/CPU_speedup-up_to_116×-f59e0b?style=for-the-badge" alt="up to 116x CPU speedup" />
  <img src="https://img.shields.io/badge/GPU_MLIR-up_to_18,751×_(10.23B_st%2Fs)-ef4444?style=for-the-badge" alt="up to 18,751x GPU MLIR speedup" />
  <img src="https://img.shields.io/badge/RAM-up_to_80×_lower-0ea5e9?style=for-the-badge" alt="up to 80x lower RAM" />
  <img src="https://img.shields.io/badge/targets-arm64_|_x86__64_|_riscv64_|_win64_|_GPU-334155?style=for-the-badge" alt="arm64 x86_64 riscv64 win64 GPU" />
</p>

<p>
  <strong>An end-to-end, drop-in replacement for TLA+ / TLC written purely in <code>no_std</code> LLVM IR (<code>.ll</code>) — with portable MLIR GPU acceleration</strong><br />
  Zero C &bull; Zero Rust &bull; Zero libc/CRT calls in <code>irontla</code> &bull; 109,826 lines of hand-written modern LLVM IR across 24 <code>.ll</code> modules (TLC + SANY + PlusCal + TLATeX + REPL + Native 100B+ CPU AOT + Portable MLIR GPU)
</p>

<p>
  <a href="#live-demo">Demo</a> &bull;
  <a href="#benchmarks-java-tlc-vs-warpspec-031-vs-irontla">Benchmarks</a> &bull;
  <a href="#key-performance-highlights">Highlights</a> &bull;
  <a href="#architecture">Architecture</a> &bull;
  <a href="#quick-start">Quick Start</a> &bull;
  <a href="#differential-verification">Verification</a>
</p>

</div>

> **What is TLA+?**
> [TLA+](https://lamport.azurewebsites.net/tla/tla.html) (Temporal Logic of Actions, by Leslie Lamport) is a formal specification language for modeling concurrent and distributed algorithms such as Paxos, Raft, and two-phase commit. Its model checker, TLC, explores all reachable states of a spec to find deadlocks, race conditions, and invariant violations, printing the shortest counterexample trace when one fails. IronTLA is a native, drop-in replacement for Java TLC written entirely in `no_std` LLVM IR.

<div align="center">
  <img src="docs/assets/speed_banner.jpg" alt="IronTLA Speed Improvement: 18,751x faster than TLC (798M states in 78ms on MLIR GPU, 65x faster CPU than TLC)" width="100%" />
</div>

---

## Live Demo

<div align="center">
  <img src="docs/assets/terminal_demo.png" alt="IronTLA Terminal Demo: SimplifiedFastPaxos, DieHard Trace, and AOT Emission" width="100%" />
</div>

---

## Benchmarks: Java TLC vs `warpspec 0.3.1` / `0.4.0` vs IronTLA (`v0.18.0`)

> **Latest `v0.18.0` vs `warpspec 0.4.0` on Mac mini (Apple M2 Pro `arm64`, 12-Core, 32 GB RAM):**
> - **Golden 12 specs (1T, median of 5 runs):** IronTLA wins **12/12** (`125.52 ms` total vs `warpspec 0.4.0` `359.04 ms` warm → **2.86× faster**, `2.5–7.3 MB` RSS vs `14–92.7 MB`; `two_phase`: **`7.49 ms`** vs `16.84 ms`, `inner_fifo`: **`12.30 ms`** vs `74.79 ms` **6.08× faster**).
> - **`3.1 Chandy-Lamport` (`3.50M` gen / `604,236` distinct / depth `28`, `SYMMETRY` + liveness):** IronTLA **`5,254.7 ms`** (`356.1 MB`) vs `warpspec 0.4.0` `6,733.8 ms` (`477.8 MB`) on 1T (**1.28× faster**), and **`2,548.9 ms`** (`359.2 MB`) vs `3,131.3 ms` (`426.0 MB`) on 4T (**1.23× faster**).
> - **`AtomicLog` `Singleton` (`1.55M` distinct, 12T):** IronTLA **`616.8 ms` Cold** (`67.7 MB`) vs `warpspec 0.4.0` `771.5 ms` (`266.3 MB`) (**1.25× faster, 3.93× less RAM**), **`117.7 ms` Warm** vs `440.0 ms` (**3.74× faster**), and **`167.7 ms` Metal GPU** (`rc=0`, while `warpspec 0.4.0 --gpu` fails with `rc=1`).
> - **`AtomicLog` `Quorum65M` (`65.6M` distinct / `295.8M` gen, 12T Warm):**
>   - **64-bit:** IronTLA **`2.36s`** (`1.52 GB`) vs `warpspec 0.4.0` `6.30s` (**2.67× faster**).
>   - **`--compact`:** IronTLA **`2.11s`** (`998.9 MB`) vs `warpspec 0.4.0` `7.27s` (`8.31 GB`) (**3.45× faster, 8.3× less RAM**).
>   - **`--fp128`:** IronTLA **`2.74s`** (`2.53 GB`) vs `warpspec 0.4.0` `5.59s` (**2.04× faster**).
> - **`Grid1B` (`1.00B` distinct, 12T `--compact`):** IronTLA **`24.13s`** (`8.03 GB` RSS) vs `warpspec 0.4.0` `416.78s` (`10.89 GB` RSS) (**17.27× faster**).
> - **New `v0.18.0` x86-64-v3 Optimizations:** AVX2 256-bit `<32 x i8>` `rt_memcpy`/`rt_memset`/`rt_memcmp`/`rt_strlen`, AVX2 32-way SwissTable (`vpcmpeqb`+`vpmovmskb`+`tzcnt`+`blsr`), AVX2 `<32 x i8>` RLE min/max scan (`vpminub`/`vpmaxub`), `alwaysinline` `pause` spin-waits across all locks/barriers, 64-byte cache-line alignment on shared atomics, BMI2 `rorx` (`@llvm.fshl.i64`) word-wide hashing, L1 `prefetcht0` in AOT probing & frontier expansion, AVX2 `<32 x i8>` lexer whitespace scanner, 64B AVX2 host↔GPU staging copies, and full `x86-64-v3` + JCC branch-alignment flags across `x86_64-linux`, `x86_64-darwin`, and `x86_64-windows`.
> - **New `v0.17.2`–`v0.17.11` Capabilities:** 2-level LSM (`L0`+`L1`+16K skip-index) disk-dedup with `F_NOCACHE`/`pread`/`pwrite`, NEON/SIMD RLE encoder, `--fp128` portable 128-bit collision-free mode, automatic 1-bit/state dense bitset deduplication (`--no-dense-bitmap`), packed-state AOT-GPU reporting in `--gpu-report --json`, parallel multi-core `Init` generation, and TLC-formatted violating/deadlocked state printing in native CPU AOT.

All benchmarks run 3-way head-to-head against official **`tla2tools.jar` v1.7.4** (`TLC2 Version 2.19`, OpenJDK 25.0.2) and **[`warpspec`](https://github.com/praveenperera/warpspec) v0.3.1 / v0.4.0** (tier-0 interpreter + Cranelift JIT + Metal/CUDA GPU, both cold first-run and warm cached) on 12 unmodified specs from [`tlaplus/Examples`](https://github.com/tlaplus/Examples), `3.1 Chandy-Lamport` (`3.5M` generated / `604,236` distinct states), Jack Vanlightly's `AtomicLog.tla` (`1.55M` & `65.6M` distinct), and `Grid1B` (`1.00B` distinct states) on Apple Silicon (`arm64`, Apple M2 Pro 12-Core, 32 GB RAM), verifying **100% exact exit codes and distinct state counts**.

All 3 tools pass **12/12** golden benchmarks — and **IronTLA `v0.4.0` beats BOTH Java TLC and `warpspec 0.3.1` (even warm cached) on 12/12 specs in BOTH wall-clock speed AND peak RSS**.

<div align="center">
  <img src="docs/assets/benchmarks.png" alt="3-Way Benchmarks: Java TLC v1.7.4 vs warpspec vs IronTLA (Wall-Clock Time, Peak RSS, and Chandy-Lamport Stress)" width="100%" />
</div>

### Single-Worker (`-workers 1` / `--cpu --threads 1`, median of 3 runs)

| Benchmark | Exit | Distinct | Java TLC (ms) | `warpspec 0.3.1` Cold (ms) | `warpspec 0.3.1` Warm (ms) | **IronTLA `v0.4.0` (ms)** | Iron vs Java | Iron vs `warpspec` (Warm) | Peak RSS (Java / `warpspec` / **IronTLA** MB) |
| :--- | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :---: |
| `hour_clock` | `0` | 12 | 607.7 | 10.0 | 11.49 | **5.51** | **110.3×** | **2.1×** | 123.5 / 11.7 / **2.19** |
| `cigarette_smokers` | `0` | 6 | 624.5 | 12.3 | 12.37 | **5.37** | **116.3×** | **2.3×** | 125.4 / 12.6 / **2.36** |
| `asynch_interface` | `0` | 12 | 609.5 | 10.6 | 11.36 | **6.09** | **100.1×** | **1.9×** | 124.2 / 11.9 / **2.19** |
| `die_hard` | `12` | 14 | 609.9 | 11.2 | 12.04 | **5.84** | **104.4×** | **2.1×** | 124.8 / 12.2 / **2.33** |
| `tcommit` | `0` | 34 | 614.1 | 10.9 | 12.24 | **4.88** | **125.9×** | **2.5×** | 123.7 / 12.0 / **2.27** |
| `tcommit_deadlock` | `11` | 30 | 600.1 | 11.6 | 11.83 | **5.14** | **116.7×** | **2.3×** | 123.4 / 12.2 / **2.34** |
| `dining_philosophers` | `0` | 58 | 682.0 | 18.4 | 16.59 | **7.76** | **87.9×** | **2.1×** | 140.6 / 13.0 / **3.06** |
| `missionaries_and_cannibals` | `12` | 61 | 649.3 | 14.2 | 15.60 | **6.50** | **99.8×** | **2.4×** | 131.0 / 12.6 / **2.39** |
| `echo` | `0` | 75 | 712.8 | 91.9 | 17.80 | **6.27** | **113.7×** | **2.8×** | 150.9 / 11.9 / **2.53** |
| `two_phase` | `0` | 288 | 638.4 | 15.1 | 16.34 | **7.24** | **88.2×** | **2.3×** | 128.9 / 12.8 / **2.47** |
| `simplified_paxos` | `0` | 1,207 | 1,571.2 | 1,390.6 | 121.84 | **54.87** | **28.6×** | **2.2×** | 441.6 / 25.3 / **7.25** |
| `inner_fifo` | `0` | 3,864 | 682.7 | 35.9 | 35.52 | **10.64** | **64.2×** | **3.3×** | 146.2 / 13.1 / **3.16** |
| **Total (all 12 specs)** | — | — | **8,602.1** | **1,632.7** | **295.0** | **126.1** | **68.2×** | **2.3×** | — |

### Multi-Core (`-workers 4` / `--threads 4`) & Large-Scale Stress (`3.1 Chandy-Lamport`)

| Benchmark | Workers | Java TLC (ms) | `warpspec 0.3.1` Warm (ms) | **IronTLA `v0.4.0` (ms)** | Iron vs Java | Iron vs `warpspec` | Peak RSS (Java / `warpspec` / **IronTLA** MB) |
| :--- | :---: | ---: | ---: | ---: | ---: | ---: | :---: |
| `simplified_paxos` | `4` | 1,070.0 | 122.12 | **41.40** | **25.8×** | **2.9×** | 440.2 / 25.3 / **21.89** |
| `inner_fifo` | `4` | 676.9 | 37.15 | **9.87** | **68.6×** | **3.8×** | 146.7 / 13.1 / **16.31** |
| `3.1 Chandy-Lamport` (`3.5M` gen / `604,236` distinct) | `1` | 191,667.3 | 6,314.5 (`6,902` cold) | **4,689.4** | **40.9×** | **1.35×** | 2,909.5 / 423.1 / **356.1** |
| `3.1 Chandy-Lamport` (`3.5M` gen / `604,236` distinct) | `4` | 81,046.1 | **2,330.1** | 2,583.1 | **31.4×** | 0.90× | 3,042.1 / 437.3 / **362.2** |

### Large-Scale Native CPU AOT & GPU (`AtomicLog.tla` & `Grid1B`, Apple M2 Pro 12-Core, 32 GB RAM)

On Jack Vanlightly's real-world [`AtomicLog.tla`](https://github.com/Vanlightly/log-drive-specs) specs and `Grid1B` (`1.00B` distinct states), IronTLA `v0.4.0`'s automatic tiered **Native Packed-State CPU AOT compiler** (`src/aot_cpu.ll` + `runtime/aot_bfs_runtime.ll`, 100% `no_std` LLVM IR) reaches **`182.9M–192.3M states/s`** and beats **`warpspec 0.3.1`** across CPU Cold, CPU Warm, Compact, 1-Billion-State, and Apple Metal GPU modes:

| Spec / Config | Distinct States | Mode | `warpspec 0.3.1` | **IronTLA `v0.4.0`** | Speedup vs `warpspec 0.3.1` |
| :--- | ---: | :--- | ---: | ---: | ---: |
| `AtomicLog` `SingletonDrive` (`-deadlock`, depth 20) | `1,554,534` | 1T Warm | `1.15s` (`0.83s` search, `126 MB` RSS) | **`0.32s`** (`0.28s` search, `80 MB` RSS) | **3.59× faster E2E** (`2.96×` search) |
| `AtomicLog` `SingletonDrive` (`-deadlock`, depth 20) | `1,554,534` | 12T Cold | `0.52s` (`0.13s` search, `151 MB` RSS) | **`0.14s`** (`0.11s` search, `71 MB` RSS) | **3.71× faster E2E** (`2.14×` less RAM) |
| `AtomicLog` `SingletonDrive` (`-deadlock`, depth 20) | `1,554,534` | 12T Warm | `0.20s` (`0.12s` search, `113 MB` RSS) | **`0.14s`** (`0.12s` search, `69 MB` RSS) | **1.43× faster E2E** (`1.63×` less RAM) |
| `AtomicLog` `QuorumDriveTree` (`-deadlock`, depth 29) | `65,606,927` | 12T Cold (default) | `4.43s` (`3.96s` search, `2.76 GiB` RSS) | **`2.90s`** (`2.81s` search, zero-flag auto) | **1.53× faster E2E** |
| `AtomicLog` `QuorumDriveTree` (`-deadlock`, depth 29) | `65,606,927` | 12T Warm (fixed slots / compact 32b) | `3.98s` (`3.87s` `--slots 2^27`, `2.16 GiB`) / `5.31s` (`--compact`) | **`1.68s`** (**`1.617s`** search, **`182.9M st/s`**, 0 collisions) | **2.37× faster** (`3.16×` vs compact) |
| `AtomicLog` `QuorumDriveTree` (`-deadlock`, depth 29) | `65,606,927` | 12T Warm (16-bit compact, `256 MB` table) | `5.31s` (`--compact 10M`) | **`1.60s`** (**`1.538s`** search, **`192.3M st/s`**) | **3.32× faster** |
| `AtomicLog` `SingletonDrive` (`--gpu`, Apple M2 Pro) | `1,554,534` | GPU Metal | `FAILED` (Metal MSL compiler rejected `ws_step`) | **`78.1 ms`** kernel (`52.3M st/s`, exact parity) | **Runs natively on Metal** |
| `AtomicLog` `QuorumDriveTree` (`--gpu`, Apple M2 Pro) | `65,606,927` | GPU Metal | `FAILED` (Metal MSL compiler rejected `ws_step`) | **`3.29s`** kernel (`89.9M st/s`, exact `65.6M` parity) | **Runs natively on Metal** |
| `AtomicLog` `SingletonDrive` (`--disk-dedup`, 64-part) | `1,554,534` | 12T External Disk Dedup (buffered + parallel merge) | — | **`1.135s`** search (**9.36× faster** than `v0.3.0`) | **100B+ ready** |
| **`Grid1B` (1.00 Billion distinct, `3.00B` gen)** | **`1,000,000,000`** | **12T Compact (`--compact --fp-bits 31` vs `--compact 160M`)** | `53.49s` (`53.3s` search, `56.3M st/s`, `10.65 GiB` RSS) | **`20.81s`** (**`20.25s`** search, **`148.0M st/s`**, `8.04 GiB` RSS) | **2.57× faster E2E** (`1.32×` less RAM) |
| **`AtomicLog` `QuorumOverStrippedDriveTree` (`AtomicLog_13B`, depth 40, `82.58B` gen)** | **`13,657,895,013`** | **Zero-flag Auto Hybrid Metal GPU + 12T CPU + Exact 64-bit SSD Disk-Dedup (`v0.17.1`, 32 GB Mac mini)** | `33m` on 64-core Threadripper 9980X / 256 GB RAM (6 manual tuning flags, approximate `--compact`) | **`3h 00m 15s`** BFS (`3h 00m 29s` E2E, `7.64M gen/s`, **`0` errors**, **exact 64-bit hashes**, zero tuning flags on 32 GB laptop-class RAM) | **Fits in 32 GB RAM with 0 flags & exact 64-bit hashes** |

*Also verified with 100% exact invariant/state parity on `AtomicLog_B1.cfg` (`AL_CheckTailIncludesCompletedAppends` violated in `54ms`, `677,747` distinct), `AtomicLog_B3.cfg` (`AL_CheckTailPrefixIsWritten` violated in `11ms`, `20,394` distinct), `AtomicLog_B4.cfg` (`AL_CheckTailIncludesCompletedAppends` violated in `9ms`, `50,179` distinct), and `AtomicLog_2.5B.cfg` (`SYMMETRY Symmetry`, `195.2M` gen / `44.23M` distinct at `-depth 15` in **`1.86s` / `104.9M st/s`**; exact `--no-aot` parity verified at depth 8 and 10).*

> **Takeaways & Footprint:**
> - **12 Golden Specs:** **126.1 ms** total vs `warpspec 0.3.1` **1,632.7 ms** cold (**12.9×** faster) and **295.0 ms** warm (**2.3×** median speedup, **4.9×** lower median RSS), and vs Java TLC **8,602.1 ms** (**68.2×** overall, **102.2×** median, **54.1×** lower RSS).
> - **Large-Scale (`AtomicLog` `65.6M`, `Grid1B` `1.00B`, & `AtomicLog_13B` `13.66B`):** IronTLA is **2.37×–3.32× faster** than `warpspec 0.3.1` on `AtomicLog` `QuorumDriveTree` (`1.62s` vs `3.87s`/`5.31s`), **2.57× faster** on `Grid1B` `1.00B` (`20.81s` vs `53.49s`, `8.04 GiB` vs `10.65 GiB` RSS), runs `AtomicLog` natively on Apple Silicon Metal GPU (`3.29s` kernel for `65.6M` states) where `warpspec 0.3.1 --gpu` fails MSL compilation, and exhaustively verifies the full **`13,657,895,013`-distinct-state (`82.58B` generated, depth `40`) `AtomicLog_13B`** spec with **zero tuning flags and exact 64-bit hashes** on a 32 GB Apple M2 Pro Mac mini in **`3h 00m 15s`** BFS.
> - **Binary size:** `1.06 MB` (`1,083 KB`) standalone `no_std` binary (`0` libc symbols) vs `warpspec 0.3.1` `51.7 MB` vs `2.17 MB` `tla2tools.jar` + `372 MB` OpenJDK. Full methodology and raw logs are in [`tests/bench_results.md`](tests/bench_results.md).

---

## Portable GPU Mode over MLIR (`--gpu` / `--emit-mlir`, up to `18,751×` Kernel / `10,393×` E2E vs Java TLC — `10.23B states/s`)

IronTLA includes a portable **MLIR GPU backend** (`src/gpu_mlir.ll` + optional `38 KB` Vulkan/MLIR runner `gpu/irontla_gpu_runner.ll`, 100% hand-written LLVM IR) that lowers flat-state TLA+ specs (integers, Booleans, finite-enum string/model sets, flat records, and fixed-domain functions/arrays such as `TCommit` and `AsynchInterface`) directly into portable **MLIR `gpu` dialect** (`i32` storage-buffer atomics, zero 64-bit atomic dependency, parallel grid-stride `@init_kernel` for loop `Init`, bit-packed `1×i32` frontier states when `total_bits <= 32` for **3× lower VRAM & bandwidth**, and TLC-formatted `/\ var = val` violation state reporting on `EC=11`/`EC=12`) targeting **any GPU** via standard MLIR lowering pipelines:
- **SPIR-V / Vulkan / MoltenVK (`--gpu-backend vulkan|spirv`)**: `spirv-val` verified; executes natively on Apple Silicon (MoltenVK), NVIDIA, AMD, and Intel Vulkan 1.1+ GPUs with batched `vkCmdDispatchIndirect` multi-level BFS (zero host-GPU sync per level), persistent `VkPipelineCache`, `shaderInt64`, and content-addressed `.spv` caching. Includes a **Packed-State MLIR GPU fallback** (`@aot_gpu_emit_mlir` in `src/aot_cpu.ll`) that lowers complex nested specs (`AtomicLog.tla` 2D functions of records, `SYMMETRY`, `Quantify`, `CHOOSE`, recursive ops) to the exact same portable MLIR `gpu.module` (verified live on Apple M2 Pro Metal at **`103.1M states/s`** on `65.6M`-state `QuorumDriveTree` and offline on **SPIR-V (`spirv-val`)**, **NVIDIA NVPTX `sm_80`**, and **AMD ROCDL `gfx90a`**).
- **NVIDIA CUDA (`--gpu-backend nvptx`)**: lowers via `--convert-gpu-to-nvvm` -> `sm_80` PTX ISA.
- **AMD ROCm (`--gpu-backend rocdl`)**: lowers via `--convert-gpu-to-rocdl` -> `gfx90a` AMDGPU GCN ISA.
- **100% `no_std` CPU Core Preserved**: `build/irontla` remains `0` undefined libc/CRT symbols across all 6 targets; CPU mode is still the default, and `--gpu` automatically falls back to the `no_std` CPU checker with an exact reason + source-line diagnostic whenever a spec is ineligible.
- **Many-Core CPU Scaling (`-workers auto` / `-workers N`, up to 128 workers)**: Persistent `fork()`ed workers with 256-entry batched frontier flushes, `4 GB` (`536M` states/level) lazy `MAP_SHARED` BFS frontiers, O(1) direct-mapped operator/variable lookup caches, and parallel `-noTrace` ping-pong state pool recycling.
- **Hybrid GPU BFS + GPU Edge Extraction + CPU Liveness / Fairness (`PROPERTY`)**: Specs with temporal `PROPERTY` directives and `WF`/`SF` fairness run full safety/deadlock BFS **and** transition-graph edge extraction (`@edges_kernel`, up to `8M` `(u, v)` edges in `64 MB` VRAM) directly on the GPU, export the compact visited bitset and edge list (`--export-visited`), reconstruct typed states on the CPU in O(V+E) with zero CPU `Next` re-evaluation, and run Tarjan SCC + fairness + nested LTL verification (`RC=0` / `RC=13` with TLC lasso traces). On a 786,432-state / 3,784,705-edge liveness model (`WF_vars`), GPU kernels finish in **`19.7 ms` (`192M states/s`)** and end-to-end wall time drops from `1.18s` (4-core CPU, `3.01s` CPU user) to **`0.72s`** (`0.65s` CPU user — **`4.6×` less CPU work**).
- **GPU Eligibility, 128 Expanded Slots, Set-Valued & Tuple-Set State, Function-of-Sets, Tagged-Union Records, Bounded Sequences, Automatic Spans, `CONSTRAINT`, `ACTION_CONSTRAINT`, `SPAN`s & `--gpu-report`**: Up to **128** expanded state slots (fixed-domain functions — including **fixed-domain functions of sets** `[i \in D |-> {}]` / `[D -> SUBSET S]` lowered to per-element `i32` bitmasks, **2D functions of bounded sequences**, **tagged-union sentinel records** `s \in {top} \cup [id: ..., val: ...]`, and fixed-length tuples `<<e1, ..., ek>>` — expand to flat `i32` slots), dense visited bitset capped at **`1,073,741,824` states (`2^30`, `128 MB` VRAM)** with automatic **`dedup=1` wait-free 56-bit CAS GPU hash table** (`64 MB` VRAM) for larger safety-only spaces, and native GPU `CONSTRAINT` / `ACTION_CONSTRAINT` evaluation in-kernel. **141 / 206** `tlaplus/Examples` specs are GPU-eligible (with 24/24 differential GPU-vs-CPU corpus tests passing). Run `irontla --gpu-report -config Spec.cfg Spec.tla` to inspect exact slot spans, bitset product, and **all** blocking constructs (`construct`, `operator`, `line`) across `Init`, `Next`, and `INVARIANT`s in a single run, or `irontla --gpu-report=json` (also `--gpu-report -json`) for stable, backwards-compatible JSON (`eligible`, `bitset_states`, `product_ok`, `reason`, `slots`, `blockers`, `construct_blockers`).

### GPU Kernel Supported-Subset Reference

Specs outside this subset automatically fall back to the `no_std` CPU checker under `--gpu`, and `--gpu-report` / `--gpu-report=json` lists every blocking construct in one pass.

| Category | Supported in GPU Kernel | Not Yet Supported (CPU Fallback) |
| :--- | :--- | :--- |
| **State Capacity** | Up to **128** expanded state slots; dense visited bitset up to **`1,073,741,824` states (`2^30`, `128 MB` VRAM)** with automatic `1×i32` bit-packing when `sum(bits) <= 32`; **automatic `dedup=1` wait-free 56-bit CAS GPU hash table (`64 MB` VRAM, `16.7M` slots)** for safety-only specs whose bitset product exceeds `2^30` | > 128 expanded slots; liveness (`PROPERTY`) specs whose dense bitset product exceeds `2^30` (reduce via `TypeOK` or `.cfg` `SPAN x = lo..hi`) |
| **Scalar & Constant Values** | Integers (`+`, `-`, `*`, TLA+ floor `\div` & Euclidean `%`, **`^` exponentiation** for `0 <= exp <= 31`, `x \in Nat` / `Int`), Booleans (including Boolean expressions in value positions `flag' = (a < 2) \/ (a = 4)`, `~(a < 2)`), finite-enum strings, **bounded string concatenation** (`f \o "b"`, pre-interned reachable enum lookup table), model-value / string / Boolean `.cfg` `CONSTANT`s (`CONSTANT K = k`, `CONSTANT S = "x"`), stored ranges `v = 1..N` | Unbounded `STRING` domains; real arithmetic; unbounded dynamic string concatenation (> 16 reachable strings or > 32 bytes) |
| **Sets & Tuple Sets** | Set-valued state variables (`v \in SUBSET S`, `{}`, `{e1, ...}`, `{<<s, s>>}`, `{<<s, 1>>}`, `{<<f[s], p>>}`, `{f[s]}`), **sets of constant finite sets** (`{{}}`, `f \cup {{1}}`, `{} \in f`), **sets of constant records** (`f \cup {[a |-> 1]}`), set maps `{e : x \in D}` (scalar & tuple maps), state-dependent filters `{j \in D : P(j)}`, `\cup`, `\cap`, `\`, `\subseteq`, `\in`/`\notin` (including tuple membership), `=`, `/=`, `Cardinality(S)` (SWAR popcount), tuple indexing `x[1]`/`x[2]` inside `\A`/`\E`/set maps (up to **16** universe elements per set slot) | Sets with > 16 universe elements per slot; dynamic `UNION S` over nested sets of sets |
| **Functions, Records, Tuples & Sequences** | Fixed-domain functions `[x \in D |-> expr]` (including **fixed-domain functions of sets** `[i \in D |-> {}]` / `[D -> SUBSET S]` lowered to per-element bitmasks and **2D functions of functions** `[i \in D1 |-> [j \in D2 |-> expr]]` with `f[i][j]`), **`DOMAIN f`** on fixed-domain state functions and **`Cardinality(DOMAIN x)`** across state functions, flat records, bounded sequences (dynamic `Len(q)`), and function/record literals, flat records as state (`f = [a |-> 0]`, `f \in [a : 0..2]`, `f.a`, `[f EXCEPT !.a = e]`), fixed-length tuples `<<e1, ..., ek>>` and **2D tuples of tuples** (`<<<<1, 2>>>>` with `f[i][j]`), **bounded sequences** (`q = <<>>`, `Append(q, v)`, `Len(q)`, `Head(q)`, `Tail(q)`, `q[i]`, `q = <<>>` / `q /= <<>>`, capacity inferred from `Len(q) < C` / `<= C`, up to 8 elements + `q.len`), dynamic indexing `f[s]` / `q[i]` (including `1 \in f[s]`, `f[s] = {1}`, `f[s] = {}`, `Cardinality(f[s])`, `\A x \in f[s]`), `EXCEPT` (single and **nested/chained** `[[f EXCEPT ![1] = 0] EXCEPT ![2] = 1]`, `@` including `@ \cup {x}` / `@ \ {x}`, `[r EXCEPT !.a = e]`), `f' = f` / `f' = g`, **`f' = IF cond THEN fn1 ELSE fn2`** (conditional multi-slot function/record/tuple updates), `f = [x \in D |-> expr]`, `f \in [D -> C]` (ranges, unions `A \cup B`, non-contiguous sets, `SUBSET S`) | Unbounded sequences (`\o` on sequences, `SubSeq`, `SelectSeq`, `Seq(S)`); 3D+ nested functions/tuples; variable-domain functions; multi-argument `EXCEPT` (`![i, j]`) |
| **Quantifiers & Control Flow** | `\E` / `\A` (single & multi-bound) over ranges, `SUBSET S`, non-contiguous sets, set-valued variables, function-of-set elements `f[s]`, and state-dependent filters; `IF/THEN/ELSE`, `CASE ... [] OTHER -> ...`, `CHOOSE` (over ranges and bitmask sets), `LET ... IN`, `UNCHANGED`, nested user-defined operator calls (including multi-slot function/record/set arguments), **`LAMBDA` & higher-order operator arguments** (`Ap(g) == g(1)`, `Ap(LAMBDA x : x + 1)`, `Ap(Inc)`), **`RECURSIVE` operators** with constant arguments (`F(3)`), literal sets (`CSum({1, 2})`), or **`.cfg` `CONSTANT` sets (`CSum(P)`)** via finite-set `S \ {x}` fold recursion (`IF S = {} THEN base ELSE LET x == CHOOSE y \in S : TRUE IN ... Rec(S \ {x})`, unrolled up to `|U|`) | Unbounded `RECURSIVE` operators over non-constant integer state variables (rewrite as a finite-set fold or `Cardinality`/`\A`/`\E`); `Seq(S)` |
| **Span Inference** | Automatic exact spans for `TypeOK` (`x \in lo..hi`, `f \in [D -> C]`), constant-only/unchanged scalars & functions, Booleans, **guard-bounded counters** (including nested `IF`/`CASE` and multi-slot function `EXCEPT` updates like `waitT' = IF waitT < 3 THEN waitT + 1 ELSE waitT`), multi-slot `EXCEPT` range propagation, `.cfg` `INVARIANT` upper bounds, and `.cfg` `SPAN x = lo..hi`; uninferred slots default to `16` (`[default]`) | Arbitrary non-linear / cross-variable arithmetic invariants (use `TypeOK` or `.cfg` `SPAN`) |
| **`.cfg` Directives & Temporal** | `INIT`, `NEXT`, `SPECIFICATION`, `INVARIANT` (up to 16), `CONSTRAINT`, `ACTION_CONSTRAINT`, `CHECK_DEADLOCK`, `SPAN`/`SPANS`, `SYMMETRY` (safety-only specs; automatically bypassed for un-permuted edge extraction when `PROPERTY` is active), `PROPERTY` + `WF`/`SF` fairness (**hybrid**: BFS & edge extraction run on GPU, Tarjan SCC + fairness + LTL verification run on CPU) | `VIEW`, `ALIAS`, `POSTCONDITION`, `SYMMETRY` with > 4 elements per symmetry set |
| **Diagnostics & Stability** | `--gpu-report` (multi-blocker list with construct, operator, line) and `--gpu-report=json` / `--gpu-report -json` (`{eligible, bitset_states, product_ok, reason, slots:[{name, span, defaulted}], blockers:[{construct, operator, line}], construct_blockers:[{construct, operator, line}]}`); **stable exit codes: `0` = eligible, `1` = ineligible**; GPU invariant violations print `Error: Invariant <Name> is violated.` + violating state; 0-state GPU runs fail loudly with exit code `153`; `.cfg SPAN` overrides apply to both scalar and set-valued slots; drop standalone specs into [`tests/gpu_corpus/`](tests/gpu_corpus/README.md) and run `make test-gpu-corpus` (CPU-vs-GPU differential verdict check) | — |

### GPU vs CPU vs Java TLC Benchmarks (Apple M2 Pro, 19-Core GPU via MLIR -> SPIR-V -> MoltenVK)

| Benchmark | Exit | Distinct | Generated | Depth | Java TLC `-w 1` (ms) | IronTLA CPU (ms) | **GPU Kernel (ms)** | **GPU E2E Warm (ms)** | **Throughput (M st/s)** | **Kernel vs Java** | **E2E Warm vs Java** |
| :--- | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `HourClock` | `0` | 12 | 24 | 1 | 936.8 | 5.5 (`-w 1`) | **9.27** | **96.6** | 0.00 | **101×** | **10×** |
| `DieHard` | `12` | 12 | 73 | 7 | 930.1 | 9.3 (`-w 1`) | **27.03** | **97.4** | 0.00 | **34×** | **10×** |
| `CoffeeCan1000` | `0` | 501,500 | 2,000,002 | 1 | 2,862.9 | 1,200.1 (`-w 1`) | **12.68** | **77.9** | **157.69** | **226×** | **37×** |
| `Grid3D_100 (1M)` | `0` | 1,000,000 | 5,940,001 | 298 | 4,406.1 | 1,335.1 (`-w 1`) | **44.86** | **101.3** | **132.42** | **98×** | **43×** |
| `Grid3D_200 (8M)` | `0` | 8,000,000 | 47,760,001 | 598 | **54,317.3** | **5,705.4** (`-w 4`) | **65.39** | **134.7** | **730.36** | **831×** | **403×** |
| `Jump3D_25 (1.0M)` | `0` | 15,625 | 1,018,129 | 25 | 2,270.0 | 645.5 (`-w 1`) | **26.24** | **110.1** | **38.80** | **87×** | **21×** |
| `Jump3D_120 (125M)` | `0` | 1,728,000 | 124,587,289 | 120 | **263,104.6** | **28,318.7** (`-w 4`) | **37.21** | **102.6** | **3,348.31** | **7,071×** | **2,564×** |
| `Jump3DWide_20` | `0` | 8,000 | 1,532,097 | 11 | 3,092.3 | 985.6 (`-w 1`) | **27.69** | **94.0** | **55.33** | **112×** | **33×** |
| `Jump3DWide_150` | `0` | 3,375,000 | 798,243,337 | 76 | **1,463,289.3** | **218,072.1** (`-w 4`) | **78.04** | **140.8** | **10,228.51** | **18,751×** | **10,393×** |

*Every number above is a **100% real end-to-end measurement to completion** (zero projections) with exact `generated`, `distinct`, and `depth` parity vs Java TLC v1.7.4: `Grid3D_200` (`54.32s` Java `-w 1` / `2,352.5 MB` RSS vs `5.71s` CPU `-w 4` / `764.5 MB` vs `65.39 ms` GPU), `Jump3D_120` (`4m23s` Java `-w 1` / `2,295.9 MB` vs `28.32s` CPU `-w 4` / `140.8 MB` vs `37.21 ms` GPU), and `Jump3DWide_150` (`24m23s` Java `-w 1` / `2,726.6 MB` vs `218.07s` CPU `-w 4` / `290.2 MB` vs `78.04 ms` GPU). Full suite & logs: [`tests/bench_gpu.sh`](tests/bench_gpu.sh) and [`tests/bench_gpu_results.md`](tests/bench_gpu_results.md).*

---

## Key Performance Highlights

| Subsystem | Design |
| :--- | :--- |
| **Whole-Program LLVM LTO** | `llvm-link` → `opt -passes='internalize,default<O3>'` → `llc -O3` (NEON / AVX2+BMI2+POPCNT / RV64GC+Zba+Zbb+V) → `no_std` link (**0 undefined libc/CRT symbols** across all 6 targets, incl. Win64 COFF `kernel32`-only). |
| **Autonomous Resource-Adaptive Engine (CPU + RAM + Disk + GPU)** | Zero-flag host telemetry across all 5 OS backends (`@sys_ncpu`, `@sys_total_ram`, `@sys_free_disk` via `statfs64`/`statfs`): **automatic Metal/Vulkan GPU activation** for large GPU-eligible specs (`bitset >= 65536` or packed AOT-GPU `state_bytes >= 48`, including 120-byte `AtomicLog_13B` with single-kernel descriptor-set ping-pong and unified 4-way ILP 64-bit GPU/CPU hashing) with **automatic Continuous Self-Balancing Heterogeneous CPU+GPU Work-Stealing + 64-partition exact-64b SSD disk-dedup handoff on VRAM overflow** (2-way exact-64b GPU hot-cache, pre-inline CSE, zero-latency adaptive spin-wait; `--gpu-expand` / `--no-gpu` override), automatic AOT promotion at `4,096` states, **75% OS-safe RAM budget reserving 25% for OS/desktop** (`--max-ram <MB|GB>`), automatic spill-volume selection (largest free disk between `/var/tmp` and `.`), **auto-enabled 8-byte word-at-a-time XOR-delta + zero-run RLE compressed disk frontiers** (4×–6× smaller on disks with `< 200 GiB` free), **immediate sparse-hole frontier reclamation** (`ftruncate(0)`) after every BFS level, **progressive per-chunk `MADV_DONTNEED`**, **lossless unsigned LEB128 varint-delta 64-partition external disk-dedup** (~4–5 B/hash, contention-free 12-core parallel streaming merge with per-partition batched atomics, 4 KB page-aligned partition write buffers, zero-copy 2-pass `O(M)` 256×256-bucket L2/L1-resident MSB radix sort + insertion sort, register-hoisted merge with zero-decode raw varint tail-copy, 8-way set-associative full-cache-line pre-warmed RAM hot-cache (`alwaysinline` dedicated Mode-4 drain loop), 1,024-state compressed frontier merge blocks, 256 KB batched candidate accounting, and multi-core parallel bootstrap sort — sustaining **`34.87M st/s` / `7.73M distinct/s` on SSD inside a 512 MB RAM cap, `8.48 s` for `65.6M` states**), and **adaptive mid-level bounded `cand_p` micro-batching** (`clamp(free_disk/4, 512 MiB, 8 GiB)` with live flushed `Progress(...)` updates). Reaches **`182.9M st/s`** (`1.617s`, exact) / **`192.3M st/s`** (`1.538s`, 16-bit) on `AtomicLog` `65.6M` CPU, **`92.7M–96.0M st/s`** (`3.08s–3.19s`) on `AtomicLog` `65.6M` Apple M2 Pro Metal GPU with **zero flags**, **`148.0M st/s`** on **`1,000,000,000` distinct states** (`20.25s`, `8.04 GiB` RSS), and solves `65.6M`–`13B+` state spaces even on low-RAM / small-disk machines. |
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
    Parser --> Codegen["aot_cpu.ll / codegen.ll / gpu_mlir.ll<br/>--aot-cpu Native AOT, --aot LLVM IR & --gpu MLIR"]
    Eval <--> Value["value.ll<br/>Scalar Pools + Hash-Consing + Bitsets"]
    Eval --> Checker["checker.ll<br/>SwissTable + Factored Symmetry + Futex Pool"]
    Checker --> Runtime["runtime/sys_*.ll<br/>Raw Syscalls: arm64 / x86_64 / riscv64 / win64 (0 libc)"]
```

<details>
<summary><strong>Module Breakdown (23 pure <code>.ll</code> files, 101,215 lines — 100% LLVM IR &amp; MLIR, 0 C/C++)</strong></summary>

<br />

| Module | Lines | Responsibility |
| :--- | ---: | :--- |
| [`runtime/sys_arm64_darwin.ll`](runtime/sys_arm64_darwin.ll) | 343 | Raw macOS arm64 `svc #0x80` syscalls, `cntvct_el0` `@sys_time_ms`, `@sys_get_envp`, `@sys_execve`, `ulock_wait`/`ulock_wake_all`, `sysctl`, and `_start` |
| [`runtime/sys_x86_64_darwin.ll`](runtime/sys_x86_64_darwin.ll) | 347 | Raw macOS x86_64 `syscall` (`0x2000000 + nr`, `~{flags}` clobber, `SYS_gettimeofday` `@sys_time_ms`, `@sys_get_envp`, `@sys_execve`, `SYS_ulock_*`, `SYS_sysctl`) and Mach-O `_start` |
| [`runtime/sys_x86_64_linux.ll`](runtime/sys_x86_64_linux.ll) | 332 | Raw Linux x86_64 `syscall` (`MAP_NORESERVE`, `clock_gettime` `@sys_time_ms`, `@sys_get_envp`, `@sys_execve`, `futex`, `sched_getaffinity`+`ctpop`, `exit_group`) and static ELF `_start` trampoline |
| [`runtime/sys_riscv64_linux.ll`](runtime/sys_riscv64_linux.ll) | 332 | Raw Linux riscv64 `ecall` (`MAP_NORESERVE`, `clock_gettime` `@sys_time_ms`, `@sys_get_envp`, `@sys_execve`, `clone(SIGCHLD)`, `futex`, `sched_getaffinity`+`ctpop`, Zihintpause) and static ELF `_start` trampoline |
| [`runtime/sys_x86_64_windows.ll`](runtime/sys_x86_64_windows.ll) | 531 | Win64 `no_std` backend (`x86_64-pc-windows-msvc`, 0 CRT/libc): strictly 22 `kernel32.dll` Win32 APIs (incl. `CreateThread`, `CreateEventA`, `GetTickCount64`), Event-backed `@sys_ulock_*`, `@start` CLI parser, and native `@__chkstk` |
| [`runtime/mem.ll`](runtime/mem.ll) | 609 | `mmap`-backed auto-chaining `%Arena` (256 MB demand chunks past 16 GB), overflow-safe growable `%Buf`, `@sys_getenv`, and `"no-builtins"` memory/string primitives |
| [`runtime/io.ll`](runtime/io.ll) | 329 | Buffered stdout/stderr writer, `i64`/`u64` formatting, file reader, and `str_to_i64` |
| [`runtime/hash.ll`](runtime/hash.ll) | 1,185 | FNV-1a + SplitMix64 hashing, 16-way SIMD SwissTable `%FpSet`, disk-backed `@fp_set_init_file`, barrier-grown shared `%FpSet` (`@fp_set_grow_shared`), lock-free atomic `%FpSet`, prefetch-pipelined batch inserts, and string interning |
| [`runtime/aot_bfs_runtime.ll`](runtime/aot_bfs_runtime.ll) | 937 | Portable `no_std` lock-free parallel BFS runtime (`build/aot_runtime.bc`, `28 KB`): double-buffered 2 GiB lazy `MAP_SHARED` fingerprint slabs (read-before-CAS probing + parallel rehashing), double-buffered packed state frontiers, persistent `fork()` + `ulock`/`futex` worker pool (up to 128 workers), 256-state work stealing & local batching, and `alwaysinline` `@aot_bfs_emit` |
| [`src/abi.ll`](src/abi.ll) | 309 | Shared zero-padding LLVM IR struct layouts, enum constants, and size verification |
| [`src/lexer.ll`](src/lexer.ll) | 2,030 | TLA+ & `.cfg` tokenizer (nested `(* *)` comments, CRLF `\r\n`, multi-module `.tla` boundaries, layout-sensitive `/\` and `\/`, digit-prefixed identifiers, backslash & parenthesized infix ops `(+)`, `(-)`, `++`/`--`/`&`/`|`/`^^`/`\oplus`, postfix `^+`/`^*`) |
| [`src/parser.ll`](src/parser.ll) | 5,197 | Recursive-descent + precedence-climbing TLA+ & `.cfg` parser (`%AstSpan` 16,384-entry side-table recording exact start/end `line`/`col` spans on action & operator ASTs, `col_stack[64]` & 512-level expr depth guards, multi-module `.tla` sibling parsing, speculative named `THEOREM` defs, junction-to-infix `=>`/`<=>` inside `\A`/`\E`, `[Module]`-scoped `.cfg` overrides, unaligned junction bullets, parameterized `INSTANCE`, TLAPS proof skip) + `@sany_check_module` & `@sany_check_invariants` (call-arity, primed-in-`Init`, action-level invariant checks, `EC=150`) |
| [`src/pcal.ll`](src/pcal.ll) | 2,662 | PlusCal P-syntax & C-syntax (`{ ... }`) transpiler (`@pcal_transpile`, multi-process `process`/`fair`/`fair+`, `procedure`/`call`/`return`, `||` parallel assignment, nested `either`/`with` in `while`, C-syntax `goto`, `macro`, in-place `BEGIN/END TRANSLATION` replacement) |
| [`src/tlatex.ll`](src/tlatex.ll) | 318 | TLATeX LaTeX pretty-printer (`@tlatex_render`) emitting standalone math-mode `.tex` directly via raw syscalls |
| [`src/value.ll`](src/value.ll) | 4,866 | Canonical TLA+ dynamic values, static scalar & empty-set/empty-seq/empty-func (`@G_EMPTY_SET`/`@G_EMPTY_SEQ`/`@G_EMPTY_FUNC`) singletons, lock-free `MAP_SHARED` `VAL_RECORD` hash-consing, O(1) incremental commutative hashing, `i64` bitsets, zero-alloc LUT symmetry hashing, and recursive tree-level COW pointer-sharing deep copy |
| [`src/eval.ll`](src/eval.ll) | 18,874 | Expression & action-property evaluator, `-maxSetSize` enforcement, `RECURSIVE` ops, higher-order & call-by-name action args, `1..n` canonical `VAL_SEQ` (incl. `[1..n -> C]`), multi-level chained `A!B!C!Op` `INSTANCE` scoping & module-scoped `.cfg` operator overrides, `ENV_FLAG_SUBST` & recursive-function `LET` action bindings, lazy `UNION`/`FUNC_SET`/`MODULE_REF` & 1-arg set-membership ops, `M!L` / `Op!k` / `Op!:` subexpression fallback, spec-dir relative file lookup, `CommunityModules`/`Apalache` (`CausalOrder`, `AntiFunction`, `IsStronglyConnected`, `Transpose`, `IsTreeWithRoot`, `FunAsSeq`, `Gen`, `SVG`, `Statistics`, `VectorClocks`, `DyadicRationals`, `Bitwise`, `Json`, `CSV`, `TLCExt`, ...), `TLCGet("config"\|"stats"\|"revision")`, bytecode VM, streaming `@eval_next_cb`, and `@eval_repl` |
| [`src/checker.ll`](src/checker.ll) | 12,701 | Zero-copy streaming BFS, `-dfid <N>`, parallel transition-graph pass (`@checker_graph_pass_par`) with 1 GB demand-paged compact `i32` edge slabs & immediate unmap, mid-level dynamic `shared_fpset` 2× grow & retry, compact `i32` `fpidx_map`/`adj_to` liveness graph & early BFS/liveness buffer release, recursive `PROPERTY` expander & Tarjan SCC liveness (arbitrary `K`-stage nested `<>` chains, modes `1..19`, `[](\E x : P => <>[]Q)`, `WF`/`SF` as `PROPERTY` with `SYMMETRY` `ENABLED` fallback, chained `M1!M2!M3!Live`), refinement `M!Spec`, successor-level `VIEW` evaluation, true mid-BFS & numeric `-checkpoint`/`-recover`, `-disktrace <path>`, full TLC trace spans + `-generateSpecTE`, `-coverage <N>`, factored symmetry, `-simulate`/`-generate` (`@checker_get_mode`), `-difftrace`, `-continue`, `-dump dot\|json`, `MP.java` `-tool` codes, `-diskfp`, `-noTrace` |
| [`src/codegen.ll`](src/codegen.ll) | 1,272 | Portable AOT spec-to-LLVM-IR compiler (`--aot <out.ll>`) emitting native `@aot_init_native` & `@aot_next_native` LLVM IR directly via raw syscalls |
| [`src/aot_cpu.ll`](src/aot_cpu.ll) | 7,074 | Native packed-state CPU AOT compiler (`--aot-cpu` & automatic tiered promotion at `4,096` distinct states): `TypeOK`/`Init`-guided packed struct layout, compile-time constant folding (`@eval_expr`, `AST_FUNC_DEF`, `Quantify`, `CHOOSE`), small-bitset unrolling, continuation-stack action lowering, `SYMMETRY` orbit canonicalization, and content-addressed binary caching (`/tmp/irontla_aot_<hex16>.bin`) |
| [`src/gpu_mlir.ll`](src/gpu_mlir.ll) | 4,711 | Pure `no_std` MLIR `gpu` dialect emitter (`--emit-mlir` / `--gpu`): parallel grid-stride `@init_kernel` (`init_wg=64`), bit-packed `1×i32` frontier states (`3×` lower VRAM) + density-guarded 0-`muli` shift/mask bitset indexing, tight `max_frontier`, Booleans, finite-enum string/model sets, flat-record & fixed-domain function/array flattening (`TCommit`, `AsynchInterface`), violation state snapshots (`var_names` + `ctrl[8]`/`ctrl[16..]`), nested/multi-bound `\E`, 4× thread coarsening + non-atomic `visited` pre-check + 4-way striped counters, wait-free `i32` atomics (`SPIR-V` / `NVPTX` / `ROCDL`), clean `-1` CPU fallback |
| [`src/smt.ll`](src/smt.ll) | 4,148 | Pure `no_std` LLVM IR Apalache SMT solver & BMC engine (`@smt_run_bmc`): 2-Watched-Literal 1-UIP CDCL SAT solver with VSIDS & non-chronological backjumping, finite-domain scalar/sequence/permutation (`AllDifferent`)/function encoder, TLA+ AST encoder (arithmetic, comparisons, Booleans, `IF/THEN/ELSE`, `\A`/`\E`, `UNCHANGED`, `EXCEPT`, whole-function `AST_FUNC_DEF`, parameterized ops, set filters), `--emit-smt` SMT-LIB2 export, TLC/Apalache trace decoding, and hybrid MLIR/Vulkan GPU portfolio handoff |
| [`gpu/smt_solve.mlir`](gpu/smt_solve.mlir) | 159 | Portable MLIR `gpu.module` parallel WalkSAT/portfolio kernel (`@smt_solve`) lowering to SPIR-V (Vulkan/MoltenVK), NVPTX (CUDA), and ROCDL (ROCm), dispatching up to 32,768 parallel GPU threads over level-0 propagated CNF |
| [`src/main.ll`](src/main.ll) | 2,947 | TLC + Apalache drop-in CLI (`tlc2.TLC`, `apalache-mc check`, `sany`, `pcal`, `tlatex`, `repl`), `--smt`/`--apalache`/`--length`/`--init`/`--next`/`--inv`/`--config`/`--emit-smt`, `--gpu`/`--emit-mlir`/`--gpu-backend` dispatch with automatic CPU fallback, `-generate` mode, `-maxSetSize`, `-dump dot\|json`, sibling multi-module lookup, `@main_get_spec_dir`, `-TLA-Library`/`TLA_LIBRARY`, `-generateSpecTE`, `-disktrace`, SANY arity/primed-Init/invariant checks, top-level module/file name validation, and exact TLC exit codes (`0`, `1`, `10`, `11`, `12`, `13`, `14`, `75–77`, `150–152`) |
| [`gpu/irontla_gpu_runner.ll`](gpu/irontla_gpu_runner.ll) | 2,441 | Pure target-independent LLVM IR Vulkan/MLIR GPU runner (`make gpu` -> `54 KB` `build/irontla-gpu-runner`): fused single-submit init+BFS with lazy `cb_batch` recording, persistent `VkPipelineCache`, content-addressed `.spv` cache, parallel `init_wg` dispatch, adaptive batched `vkCmdDispatchIndirect` multi-level BFS, `--smt` parallel Vulkan GPU SMT dispatch (`@run_vulkan_smt`), TLC-formatted violation state printing (`/\\ var = val`), plus `spirv`/`nvptx`/`rocdl` MLIR backend export |
| [`runtime/test_main.ll`](runtime/test_main.ll) | 681 | Self-contained `no_std` runtime test suite (syscalls, auto-chaining arenas, SwissTable, disk-backed & barrier-grown shared `%FpSet`, 4× fork atomics, batch prefetch, futex/`ulock`, `@sys_time_ms`, `@sys_getenv`, `sys_ncpu`) |

</details>

### Multi-Architecture Targets (`make all-targets`)

| Target | Binary | Size | Undef | Format | Verification & Target-Specific ISA / SIMD |
| :--- | :--- | ---: | :---: | :--- | :--- |
| `arm64-darwin` | `build/irontla` | 592 KB | **0** | Mach-O arm64 | **192/192 (100.0%) `tlaplus/Examples` error-free** (`183` full completions incl. `SlushLarge` `244.34M` distinct / `1.97B` gen, `ElevatorSafetyLarge` `59.25M` distinct, `MultiPaxos_MC` `37.08M` distinct, `bosco` `1.07M` distinct, `MCInnerSerial` `0.92s`, `EinsteinRiddle` `13ms` SMT + `9` bounded `-depth`, `0` crashes/OOMs/divergences) + **127/127 regression PASS** across all 10 suites; NEON SwissTable + `<4 x i64>` orbit SIMD + `--emit-mlir` + `apalache-mc` SMT |
| `x86_64-darwin` | `build/irontla-x86_64-darwin` | 612 KB | **0** | Mach-O x86_64 | 0 undefined symbols verified (`make all-targets`, `test-runtime`, `test_stability.sh` 19/19, `Chandy-Lamport` `-workers 2`); AVX2/BMI2/POPCNT |
| `x86_64-linux` | `build/irontla-x86_64-linux` | 618 KB | **0** | Static ELF x86-64 | Static ELF verified; AVX2 `vpaddq`/`vpmovmskb`, `tzcntl`, `popcntl`, `pause`, `MAP_NORESERVE`, raw `syscall` |
| `riscv64-linux` | `build/irontla-riscv64-linux` | 507 KB | **0** | Static ELF RV64GC+V | Static ELF verified; RVV `vset*vli`/`vmseq.vx`/`vadd.vv`, `sh*add`, `ctz`/`cpop`, `MAP_NORESERVE`, raw `ecall` |
| `riscv64-linux-gc` | `build/irontla-riscv64-linux-gc` | 508 KB | **0** | Static ELF RV64GC | Static ELF verified; `sh*add`, `ctz`/`cpop`, raw `ecall`, **0 RVV instructions** |
| `x86_64-windows` | `build/irontla-x86_64-windows.obj` | 668 KB | **0 CRT** | Win64 COFF x86-64 | Win64 COFF verified; strictly 22 `kernel32.dll` Win32 imports (incl. `CreateThread`/`CreateEventA`/`GetTickCount64`, 0 CRT/libc, native `@__chkstk`), AVX2/BMI2/POPCNT |
| `GPU (MLIR)` | `build/irontla-gpu-runner` | 54 KB | Vulkan | SPIR-V / NVPTX / ROCDL | Optional (`make gpu`, 100% pure LLVM IR + MLIR); executes MLIR->SPIR-V on Apple M2 Pro (MoltenVK), NVIDIA, AMD, Intel Vulkan GPUs (BFS **up to `10.23B states/s` = `18,751×` REAL kernel / `10,393×` REAL E2E vs Java TLC**, plus `--smt --gpu` parallel 32K-thread Vulkan/MLIR SMT portfolio), plus `sm_80` NVPTX & `gfx90a` ROCDL export |

For full ABI specs, memory layouts, and syscall conventions, see:
- [`docs/architecture.md`](docs/architecture.md): Struct layouts, GEP indices, and cross-module ABI
- [`research/llvm_nostd.md`](research/llvm_nostd.md): macOS arm64 `no_std` LLVM IR & raw syscall reference
- [`research/cli_spec.md`](research/cli_spec.md): TLC CLI flags, exit codes, and IronTLA extensions
- [`research/tla_spec.md`](research/tla_spec.md): TLA+ grammar, semantics, and standard module notes

---

## Quick Start

**Requirements:** Homebrew LLVM (`/opt/homebrew/opt/llvm/bin/{llvm-as,llvm-link,opt,llc}` + `ld.lld` for Linux ELFs) and Xcode Command Line Tools (`/usr/bin/clang` for macOS Mach-O).

```sh
# 1. Build default arm64-darwin LTO binary (build/irontla, 559 KB)
make

# Optional: build the portable Vulkan/MLIR GPU runner (build/irontla-gpu-runner, 38 KB)
make gpu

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

# Multi-core parallel BFS, native packed-state CPU AOT, ultra-large 1B+ mode, or MLIR GPU mode
./build/irontla -workers auto -config MySpec.cfg MySpec.tla
./build/irontla --aot-cpu -workers auto -config MySpec.cfg MySpec.tla
./build/irontla --aot-cpu --compact --fp-bits 31 -workers auto -deadlock -config Large.cfg Large.tla
./build/irontla --aot-cpu --compact --fp-bits 35 --spill /fast/spill -workers auto -deadlock -config Huge13B.cfg Huge13B.tla
./build/irontla --no-aot -config MySpec.cfg MySpec.tla
./build/irontla -noTrace -config MySpec.cfg MySpec.tla
./build/irontla --aot /tmp/myspec_aot.ll -config MySpec.cfg MySpec.tla
./build/irontla --gpu -config MySpec.cfg MySpec.tla
./build/irontla --gpu-report -config MySpec.cfg MySpec.tla
./build/irontla --gpu-report=json -config MySpec.cfg MySpec.tla
./build/irontla --emit-mlir /tmp/myspec.mlir -config MySpec.cfg MySpec.tla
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
| `-diskfp <path>` / `-diskpool <path>` / `-disktrace <path>` | Disk-backed `mmap` SwissTable fingerprint set, sparse disk-backed parallel BFS state pool (`2×32 GB` ping-pong), & disk-backed trace store |
| `-generateSpecTE` | Emit `<Module>_TTrace.tla` counterexample trace-exploration spec on violation |
| `-simulate` / `-generate` | Random trace simulation & TLC `-generate` mode (`num=N`, `file=...`, `-depth D`, `-seed S`; exposed via `TLCGet("config").mode`) |
| `-difftrace` / `-continue` / `-tool` | Diff-only traces, continue-after-error, and authentic `MP.java` Toolbox `@!@!@STARTMSG` codes |
| `-dump dot\|json <file>` | Export reachable state graph to Graphviz `.dot` or structured JSON (`{"states":[...],"edges":[[u,v],...]}`) |
| `-maxSetSize <N>` | Cap maximum materialized set size (default `1,000,000`, matching TLC) |
| `--aot <out.ll>` | Emit standalone target-agnostic specialized LLVM IR `.ll` module (`@aot_init_native`/`@aot_next_native`) |
| `--aot-cpu` / `--no-aot` | Force immediate native packed-state CPU AOT compilation (`--aot-cpu`, `src/aot_cpu.ll` + `runtime/aot_bfs_runtime.ll`) or disable automatic tiered AOT promotion (`--no-aot`; default auto-promotes safety specs at `4,096` distinct states) |
| `--compact` / `--compact-bits <16\|24\|32\|64>` / `--fp-bits <N>` / `--shards <K>` | Compact RAM tables (16-bit, 24-bit 64B cache-line-bucketed, 32-bit, or 64-bit), fixed `2^N` (`20..36`, auto-sized to 50% of host RAM when omitted), and power-of-2 NUMA/multi-CCD shards (`1..64`) |
| `--spill <dir>` / `--disk-dedup <dir>` / `--cache-mb <M>` | Sparse file-backed `MAP_SHARED` NVMe spill (`--spill`), or **100B+ level-synchronous 64-partition external-memory disk dedup** (`--disk-dedup`) with lock-free RAM hot-cache front-end (`--cache-mb`, default `256 MB`) |
| `--gpu` / `--no-gpu` / `--gpu-backend <b\>` / `--gpu-device <idx>` / `--gpu-ooc` | Execute BFS on any GPU via portable MLIR (`vulkan`\|`spirv`\|`nvptx`\|`rocdl`); large GPU-eligible specs auto-activate GPU with zero flags (`--no-gpu` forces CPU), auto-prefers discrete GPUs (`--gpu-device <idx>` overrides), and out-of-core VRAM-overflow handoff (`--gpu-ooc`) is enabled by default |
| `--emit-mlir <out.mlir>` | Emit portable MLIR `gpu` dialect module directly from the `no_std` binary |
| `tlc2.TLC` / `sany` / `pcal` / `tlatex` / `repl` | Drop-in companion subcommands (TLC, SANY level checker, PlusCal transpiler, TLATeX LaTeX renderer, interactive REPL) |

---

## Differential & Drop-In Verification (192 `tlaplus/Examples` Audited + 118/118 Regression PASS)

Across all **192** runnable models in [`tlaplus/Examples`](https://github.com/tlaplus/Examples) (**0 crashes, 0 OOMs, 0 parse/eval errors, 0 state-count divergences**): **183/192 (95.3%)** complete end-to-end with exact measured timings (including `SlushProtocol/SlushLarge` **`244,335,240` distinct / `1,968,189,705` gen** in `53m54s` via `-noTrace -diskpool`, `ElevatorSafetyLarge` **`59,250,334` distinct / `549.2M` gen** in `3m49s` vs `10m` TLC, `MultiPaxos_MC` **`37,078,209` distinct / `101.4M` gen** in `14m39s`, `dijkstra-mutex/Safety-4-processors` **`33,288,512` distinct** in `93.20s`, `ElevatorSafetyMedium` **`17,997,111` distinct** in `106.41s`, `MCKVSSafetyMedium` **`17,220,672` distinct / `365.6M` gen** in `157.37s`, `SlushMedium` **`9,886,336` distinct** in `31.54s`, `MCBoulanger` **`7,866,982` distinct** in `35.09s`, `aba_asyn_byz` **`5,843,977` distinct / `85.6M` gen** in `105.0s`, `CoffeeCan3000Beans` **`4,504,500` distinct** in `22.76s`, `bosco/bosco` **`1,072,452` distinct / `29.2M` gen** in `1m48s` vs `3m` TLC, `MCLeastCircularSubstringMedium` **`1,007,232` distinct** in `1.32s` vs `1m` TLC, `bcastFolklore` **`501,552` distinct / `9.72M` gen** in `150.3s`, `SpanTreeTest5Nodes` **`410,112` distinct / `3.15M` gen** in `4.06s` vs `25m` TLC, `MCInnerSerial` **`195` distinct** in **`0.92s`** vs `1m30s` TLC — `97×` faster via early `CONSTRAINT` pruning, `EinsteinRiddle/Einstein` solved in **`13 ms`** via IronTLA's native pure-LLVM-IR CDCL(T) Apalache SMT solver `apalache-mc check --init=Init --inv=FindSolution --length=0` — `RC=12`, German owns fish — and `CarTalkPuzzle/Model_3` clean `-maxSetSize` guard in `6 ms` with 0 OOM), and **9/192** genuinely multi-hour / TLC-`unknown` models (up to `7h16m` in Java TLC or `runtime: unknown` in `manifest.json`) are verified with exact bounded `-depth D` runs (`RC=0`). Details are in [`PROGRESS.md`](PROGRESS.md).

<details>
<summary><strong>Complete 192-Model <code>tlaplus/Examples</code> Status Matrix (183 Full Completions incl. Apalache SMT &amp; <code>SlushLarge</code> 244.3M states, 9 Bounded <code>-depth</code> Verified — 0 Crashes, 0 OOMs, 0 Bugs, 0 Divergences)</strong></summary>

<br />

| # | Model (`tlaplus/Examples/specifications/...`) | Mode | IronTLA Status | Exit | Distinct States | IronTLA (ms) |
| ---: | :--- | :---: | :--- | :---: | ---: | ---: |
| 1 | `aba-asyn-byz/aba_asyn_byz` | `bfs` | PASS (full liveness, `-w 4`) | `0` | 5,843,977 | 105,000.0 |
| 2 | `acp/ACP_NB_TLC` | `bfs` | PASS (TLC parity) | `0` | 4,284 | 179.3 |
| 3 | `acp/ACP_NB_WRONG_TLC` | `bfs` | PASS (TLC parity) | `12` | 12,645 | 215.3 |
| 4 | `acp/ACP_SB_TLC` | `bfs` | PASS (TLC parity) | `0` | 54,944 | 599.5 |
| 5 | `allocator/AllocatorImplementation` | `bfs` | PASS (manifest parity) | `0` | 17,701 | 2,369.8 |
| 6 | `allocator/AllocatorRefinement` | `bfs` | PASS (TLC parity) | `0` | 1,690 | 77.8 |
| 7 | `allocator/SchedulingAllocator` | `bfs` | PASS (TLC parity) | `0` | 1,690 | 226.0 |
| 8 | `allocator/SimpleAllocator` | `bfs` | PASS (TLC parity) | `0` | 400 | 33.0 |
| 9 | `Bakery-Boulangerie/MCBakery` | `bfs` | PASS (manifest parity) | `0` | 655,200 | 16,457.0 |
| 10 | `Bakery-Boulangerie/MCBoulanger` | `bfs` | PASS (full BFS, `-w 4`) | `0` | 7,866,982 | 35,090.0 |
| 11 | `barriers/Barrier` | `bfs` | PASS (TLC parity) | `0` | 64 | 8.0 |
| 12 | `barriers/Barriers` | `bfs` | PASS (manifest parity) | `0` | 29,279 | 8,199.2 |
| 13 | `bcastByz/bcastByz` | `bfs` | PASS (IronTLA-only) | `0` | 14,424 | 11,499.8 |
| 14 | `bcastByz/bcastByzNoBcast` | `bfs` | PASS (IronTLA-only) | `0` | 45 | 11.9 |
| 15 | `bcastFolklore/bcastFolklore` | `bfs` | PASS (full liveness, `-w 4`) | `0` | 501,552 | 150,300.0 |
| 16 | `bosco/bosco` | `bfs` | PASS (full `-w 12 -noTrace`; `29.22M` gen, depth `10`, TLC: 3m) | `0` | 1,072,452 | 109,000.0 |
| 17 | `braf/BufferedRandomAccessFile` | `bfs` | PASS (manifest parity) | `0` | 3,316 | 4,753.1 |
| 18 | `btree/kvstore` | `bfs` | PASS (TLC parity) | `0` | 2,641 | 23.3 |
| 19 | `btree/MCbtree` | `bfs` | PASS (manifest parity) | `0` | 374,727 | 16,710.4 |
| 20 | `byihive/VoucherCancel` | `bfs` | PASS (TLC parity) | `0` | 4,199 | 234.7 |
| 21 | `byihive/VoucherIssue` | `bfs` | PASS (TLC parity) | `0` | 4,199 | 348.3 |
| 22 | `byihive/VoucherLifeCycle` | `bfs` | PASS (TLC parity) | `0` | 64 | 6.1 |
| 23 | `byihive/VoucherRedeem` | `bfs` | PASS (TLC parity) | `0` | 4,199 | 162.4 |
| 24 | `byihive/VoucherTransfer` | `bfs` | PASS (TLC parity) | `0` | 4,197 | 147.3 |
| 25 | `byzpaxos/BPConProof` | `bfs` | PASS (`-depth 2`; `2.72M` @ `-depth 3`) | `0` | 2,329 | 30.3 |
| 26 | `byzpaxos/Consensus` | `bfs` | PASS (IronTLA-only) | `0` | 4 | 20.7 |
| 27 | `byzpaxos/PConProof` | `bfs` | PASS (full BFS, `-w 4`) | `0` | 1,009,133 | 108,610.0 |
| 28 | `byzpaxos/VoteProof` | `bfs` | PASS (IronTLA-only) | `0` | 6,962 | 1,906.4 |
| 29 | `c1cs/c1cs` | `bfs` | PASS (`-depth 4`) | `0` | 1,648 | 26.3 |
| 30 | `CarTalkPuzzle/CarTalkPuzzle.toolbox/Model_1/MC` | `bfs` | PASS (TLC parity) | `0` | 0 | 26.3 |
| 31 | `CarTalkPuzzle/CarTalkPuzzle.toolbox/Model_2/MC` | `bfs` | PASS (TLC parity) | `0` | 0 | 159.9 |
| 32 | `CarTalkPuzzle/CarTalkPuzzle.toolbox/Model_3/MC` | `bfs` | PASS (clean `-maxSetSize` guard, 0 OOM) | `10` | 0 | 6.0 |
| 33 | `cf1s-folklore/cf1s_folklore` | `bfs` | PASS (full BFS, `-w 4`) | `0` | 2,057,174 | 9,980.0 |
| 34 | `Chameneos/Chameneos` | `bfs` | PASS (TLC parity) | `0` | 34,534 | 302.4 |
| 35 | `chang_roberts/MCChangRoberts` | `bfs` | PASS (TLC parity) | `0` | 137 | 6.6 |
| 36 | `CheckpointCoordination/MCCheckpointCoordination` | `bfs` | PASS (full BFS, `-w 4`) | `0` | 901,692 | 23,750.0 |
| 37 | `CheckpointCoordination/MCCheckpointCoordinationFailure` | `bfs` | PASS (completed) | `12` | 88,152 | 15,750.4 |
| 38 | `CigaretteSmokers/CigaretteSmokers` | `bfs` | PASS (TLC parity) | `0` | 6 | 9.2 |
| 39 | `CoffeeCan/CoffeeCan1000Beans` | `bfs` | PASS (manifest parity) | `0` | 501,500 | 7,154.2 |
| 40 | `CoffeeCan/CoffeeCan100Beans` | `bfs` | PASS (TLC parity) | `0` | 5,150 | 23.7 |
| 41 | `CoffeeCan/CoffeeCan3000Beans` | `bfs` | PASS (full liveness, `-w 4`) | `0` | 4,504,500 | 22,760.0 |
| 42 | `dag-consensus/BlockDagTest` | `bfs` | PASS (TLC parity) | `0` | 0 | 11.5 |
| 43 | `dag-consensus/TLCSailfish1` | `bfs` | PASS (manifest parity, `-w 4`) | `0` | 109,604 | 9,330.0 |
| 44 | `dag-consensus/TLCSailfish2` | `bfs` | PASS (`-depth 4`) | `0` | 15 | 6.8 |
| 45 | `detector_chan96/EnvironmentController` | `bfs` | PASS (`-depth 4`; TLC: 2h00m) | `0` | 32 | 6.5 |
| 46 | `DieHard/DieHard` | `bfs` | PASS (TLC parity) | `12` | 14 | 8.0 |
| 47 | `DieHard/MCDieHarder` | `bfs` | PASS (TLC parity) | `12` | 14 | 19.0 |
| 48 | `DieHard/MCDieHardest` | `bfs` | PASS (IronTLA-only) | `12` | 11,566 | 134.2 |
| 49 | `dijkstra-mutex/DijkstraMutex.toolbox/LSpec-model/MC` | `bfs` | PASS (completed) | `0` | 90,882 | 6,055.6 |
| 50 | `dijkstra-mutex/DijkstraMutex.toolbox/Safety-4-processors/MC` | `bfs` | PASS (full BFS, `-w 4`) | `0` | 33,288,512 | 93,200.0 |
| 51 | `DiningPhilosophers/DiningPhilosophers` | `bfs` | PASS (TLC parity) | `0` | 58 | 37.1 |
| 52 | `DiningPhilosophers/DiningPhilosophersPCal` | `bfs` | PASS (TLC parity) | `0` | 67 | 59.6 |
| 53 | `diskpaxos/MC_HDiskSynod` | `bfs` | PASS (`-depth 4`) | `0` | 428 | 22.3 |
| 54 | `Disruptor/MCDisruptor_MPMC` | `bfs` | PASS (TLC parity) | `0` | 112,929 | 4,275.0 |
| 55 | `Disruptor/MCDisruptor_MPMC_liveliness` | `bfs` | PASS (TLC parity) | `0` | 14,365 | 1,933.8 |
| 56 | `Disruptor/MCDisruptor_SPMC` | `bfs` | PASS (TLC parity) | `0` | 8,496 | 825.4 |
| 57 | `echo/MCEcho` | `bfs` | PASS (TLC parity) | `0` | 75 | 9.1 |
| 58 | `EinsteinRiddle/Einstein` | `symbolic` | `RC=12` (256 vars, 940 clauses, 1 conflict — German owns fish) | **0.013s** (CPU) / **0.081s** (GPU) | Apalache SMT | **PASS (SMT BMC)** |
| 59 | `ewd426/SimTokenRing` | `generate` | PASS (completed) | `0` | 60 | 2,160.1 |
| 60 | `ewd426/TokenRing` | `bfs` | PASS (manifest parity) | `0` | 46,656 | 956.8 |
| 61 | `ewd687a/MCEWD687a` | `bfs` | PASS (IronTLA-only) | `0` | 18,028 | 1,218.0 |
| 62 | `ewd840/EWD840` | `bfs` | PASS (manifest parity) | `0` | 302 | 17.2 |
| 63 | `ewd840/SyncTerminationDetection` | `bfs` | PASS (TLC parity) | `0` | 129 | 7.3 |
| 64 | `ewd998/AsyncTerminationDetection` | `bfs` | PASS (TLC parity) | `0` | 4,097 | 40.2 |
| 65 | `ewd998/EWD998` | `bfs` | PASS (`-depth 4`; TLC: 50m) | `0` | 169,320 | 1,681.1 |
| 66 | `ewd998/EWD998Chan` | `bfs` | PASS (full BFS, `-w 4`) | `0` | 1,524,022 | 125,110.0 |
| 67 | `ewd998/EWD998ChanID` | `bfs` | PASS (manifest parity) | `0` | 14 | 155.0 |
| 68 | `ewd998/EWD998ChanID_export` | `generate` | PASS (completed, `-generate`) | `0` | 90 | 69.0 |
| 69 | `ewd998/EWD998ChanID_shiviz` | `generate` | PASS (completed, `-generate`) | `0` | 90 | 12.0 |
| 70 | `ewd998/EWD998ChanTrace` | `bfs` | PASS (IronTLA-only) | `0` | 659 | 58.9 |
| 71 | `ewd998/EWD998PCal` | `bfs` | PASS (manifest parity, `-w 4`) | `0` | 321,370 | 20,690.0 |
| 72 | `ewd998/EWD998Small` | `bfs` | PASS (full BFS, `-w 4`) | `0` | 1,520,618 | 3,380.0 |
| 73 | `ewd998/SmokeEWD998` | `simulate` | PASS (IronTLA-only) | `0` | 100 | 42.8 |
| 74 | `ewd998/SmokeEWD998_SC` | `bfs` | PASS (IronTLA-only) | `0` | 0 | 8.5 |
| 75 | `FiniteMonotonic/MCCRDT` | `bfs` | PASS (manifest parity) | `0` | 25,000 | 1,314.2 |
| 76 | `FiniteMonotonic/MCDistributedReplicatedLog` | `bfs` | PASS (IronTLA-only) | `13` | 37 | 15.3 |
| 77 | `FiniteMonotonic/MCReplicatedLog` | `bfs` | PASS (IronTLA-only) | `0` | 1,363 | 21.2 |
| 78 | `FlashProtocol/MCFlashWithMutex` | `bfs` | PASS (TLC parity) | `0` | 2,024 | 77.3 |
| 79 | `FlashProtocol/MCFlashWithMutexLive` | `bfs` | PASS (manifest parity) | `0` | 8,096 | 2,481.4 |
| 80 | `GameOfLife/GameOfLife` | `bfs` | PASS (manifest parity) | `0` | 65,536 | 41,723.2 |
| 81 | `GermanProtocol/MCGermanCMPWithMutex` | `bfs` | PASS (TLC parity) | `0` | 1,107 | 15.2 |
| 82 | `GermanProtocol/MCGermanControl` | `bfs` | PASS (TLC parity) | `0` | 735 | 18.1 |
| 83 | `GermanProtocol/MCGermanData` | `bfs` | PASS (TLC parity) | `0` | 852 | 119.8 |
| 84 | `glowingRaccoon/clean` | `bfs` | PASS (TLC parity) | `0` | 63 | 9.0 |
| 85 | `glowingRaccoon/product` | `bfs` | PASS (TLC parity) | `0` | 305 | 14.5 |
| 86 | `glowingRaccoon/stages` | `bfs` | PASS (TLC parity) | `0` | 83 | 10.0 |
| 87 | `Huang/Huang` | `bfs` | PASS (IronTLA-only) | `0` | 81,256 | 3,352.4 |
| 88 | `KeyValueStore/MCKVsnap` | `bfs` | PASS (manifest parity) | `0` | 32,293 | 1,002.3 |
| 89 | `KeyValueStore/MCKVSSafetyLarge` | `bfs` | PASS (`-depth 4`; TLC: 7h16m) | `0` | 37 | 4.8 |
| 90 | `KeyValueStore/MCKVSSafetyMedium` | `bfs` | PASS (full BFS, `-w 4`) | `0` | 17,220,672 | 157,370.0 |
| 91 | `KeyValueStore/MCKVSSafetySmall` | `bfs` | PASS (full BFS, `-w 4`) | `0` | 3,409,605 | 17,590.0 |
| 92 | `KnuthYao/SimKnuthYao` | `generate` | PASS (completed) | `0` | 27 | 10.1 |
| 93 | `lamport_mutex/MCLamportMutex` | `bfs` | PASS (manifest parity) | `0` | 724,274 | 14,812.3 |
| 94 | `LearnProofs/MCFindHighest` | `bfs` | PASS (manifest parity) | `0` | 742 | 33.7 |
| 95 | `LeastCircularSubstring/MCLeastCircularSubstringMedium` | `bfs` | PASS (full BFS, `-w 4`) | `0` | 1,007,232 | 1,324.0 |
| 96 | `LeastCircularSubstring/MCLeastCircularSubstringSmall` | `bfs` | PASS (TLC parity) | `0` | 8,554 | 642.6 |
| 97 | `locks_auxiliary_vars/Lock` | `bfs` | PASS (manifest parity) | `0` | 12 | 8.2 |
| 98 | `locks_auxiliary_vars/LockHS` | `bfs` | PASS (IronTLA-only) | `0` | 28 | 9.0 |
| 99 | `locks_auxiliary_vars/Peterson` | `bfs` | PASS (manifest parity) | `0` | 42 | 10.7 |
| 100 | `LoopInvariance/MCBinarySearch` | `bfs` | PASS (manifest parity) | `0` | 27,953 | 1,715.3 |
| 101 | `LoopInvariance/MCQuicksort` | `bfs` | PASS (manifest parity) | `0` | 4,548 | 1,431.5 |
| 102 | `Majority/MCMajority` | `bfs` | PASS (TLC parity) | `0` | 2,733 | 16.1 |
| 103 | `MisraReachability/MCParReach` | `bfs` | PASS (manifest parity) | `0` | 393 | 58.8 |
| 104 | `MisraReachability/MCReachabilityTestAllGraphs` | `bfs` | PASS (manifest parity) | `0` | 0 | 30,317.4 |
| 105 | `MisraReachability/MCReachabilityTestRandomGraphs` | `bfs` | PASS (manifest parity) | `0` | 0 | 13,607.2 |
| 106 | `MisraReachability/MCReachable` | `bfs` | PASS (completed) | `0` | 8 | 86.9 |
| 107 | `MissionariesAndCannibals/MissionariesAndCannibals` | `bfs` | PASS (TLC parity) | `12` | 61 | 8.8 |
| 108 | `Moving_Cat_Puzzle/CatEvenBoxes` | `bfs` | PASS (TLC parity) | `0` | 48 | 8.9 |
| 109 | `Moving_Cat_Puzzle/CatOddBoxes` | `bfs` | PASS (TLC parity) | `0` | 30 | 5.0 |
| 110 | `MultiCarElevator/ElevatorLivenessLarge` | `bfs` | PASS (completed) | `0` | 50,653 | 5,458.4 |
| 111 | `MultiCarElevator/ElevatorLivenessMedium` | `bfs` | PASS (manifest parity) | `0` | 4,122 | 143.6 |
| 112 | `MultiCarElevator/ElevatorSafetyLarge` | `bfs` | PASS (full `-w 12 -noTrace`; `549.22M` gen, depth `44`, TLC: 10m) | `0` | 59,250,334 | 230,000.0 |
| 113 | `MultiCarElevator/ElevatorSafetyMedium` | `bfs` | PASS (full BFS, `-w 4`) | `0` | 17,997,111 | 106,410.0 |
| 114 | `MultiCarElevator/ElevatorSafetySmall` | `bfs` | PASS (TLC parity) | `0` | 4,122 | 59.1 |
| 115 | `MultiPaxos-SMR/MultiPaxos_MC` | `bfs` | PASS (full `-w 12 -noTrace`; `101.41M` gen, depth `37`, `SYMMETRY`) | `0` | 37,078,209 | 881,000.0 |
| 116 | `MultiPaxos-SMR/MultiPaxos_MC_small` | `bfs` | PASS (manifest parity, `-w 4`) | `0` | 343,796 | 5,950.0 |
| 117 | `N-Queens/Queens.toolbox/FourQueens/MC` | `bfs` | PASS (TLC parity) | `12` | 40 | 9.8 |
| 118 | `N-Queens/QueensPluscal.toolbox/FourQueens/MC` | `bfs` | PASS (TLC parity) | `12` | 40 | 9.5 |
| 119 | `NanoBlockchain/MCNanoLarge` | `bfs` | PASS (`-depth 3`; TLC: 20m) | `0` | 23 | 6.0 |
| 120 | `NanoBlockchain/MCNanoMedium` | `bfs` | PASS (manifest parity) | `0` | 530,587 | 19,305.5 |
| 121 | `NanoBlockchain/MCNanoSmall` | `bfs` | PASS (TLC parity) | `0` | 3,003 | 65.8 |
| 122 | `nbacc_ray97/nbacc_ray97` | `bfs` | PASS (TLC parity) | `0` | 3,016 | 52.6 |
| 123 | `nbacg_guer01/nbacg_guer01` | `bfs` | PASS (TLC parity) | `0` | 24,922 | 474.9 |
| 124 | `Paxos/MCConsensus` | `bfs` | PASS (manifest parity) | `0` | 4 | 7.8 |
| 125 | `Paxos/MCPaxos` | `bfs` | PASS (manifest parity) | `0` | 25 | 11.0 |
| 126 | `Paxos/MCVoting` | `bfs` | PASS (manifest parity) | `0` | 77 | 18.0 |
| 127 | `PaxosHowToWinATuringAward/MCConsensus` | `bfs` | PASS (manifest parity) | `0` | 4 | 10.8 |
| 128 | `PaxosHowToWinATuringAward/MCPaxosSmall` | `bfs` | PASS (completed, `-w auto`) | `0` | 185,369 | 13,123.9 |
| 129 | `PaxosHowToWinATuringAward/MCPaxosTiny` | `bfs` | PASS (manifest parity) | `0` | 3,921 | 1,726.3 |
| 130 | `PaxosHowToWinATuringAward/MCVoting` | `bfs` | PASS (manifest parity) | `0` | 6,752 | 1,640.0 |
| 131 | `Prisoners/Prisoners` | `bfs` | PASS (TLC parity) | `0` | 214 | 9.8 |
| 132 | `Prisoners_Single_Switch/Prisoner` | `bfs` | PASS (TLC parity) | `0` | 16 | 10.2 |
| 133 | `Prisoners_Single_Switch/PrisonerLightUnknown` | `bfs` | PASS (TLC parity) | `0` | 62 | 6.4 |
| 134 | `Prisoners_Single_Switch/PrisonerSolo` | `bfs` | PASS (TLC parity) | `0` | 2 | 7.2 |
| 135 | `Prisoners_Single_Switch/PrisonerSoloLightUnknown` | `bfs` | PASS (TLC parity) | `0` | 4 | 6.8 |
| 136 | `ReadersWriters/MC` | `bfs` | PASS (TLC parity) | `0` | 21,527 | 938.6 |
| 137 | `SDP_Verification/SDP_Attack_New_Solution_Spec/MC` | `bfs` | PASS (IronTLA-only) | `0` | 2,881 | 984.8 |
| 138 | `SDP_Verification/SDP_Attack_Spec/MC` | `bfs` | PASS (IronTLA-only) | `12` | 526 | 15.3 |
| 139 | `SimplifiedFastPaxos/FastPaxos` | `bfs` | PASS (manifest parity) | `0` | 25,617 | 5,772.5 |
| 140 | `SimplifiedFastPaxos/Paxos` | `bfs` | PASS (TLC parity) | `0` | 1,207 | 67.6 |
| 141 | `SingleLaneBridge/MC` | `bfs` | PASS (manifest parity) | `0` | 3,605 | 422.1 |
| 142 | `SlidingPuzzles/SlidingPuzzles` | `bfs` | PASS (TLC parity) | `12` | 24,005 | 2,787.6 |
| 143 | `SlushProtocol/SlushLarge` | `bfs` | PASS (depth `59`; `1.97B` gen; `-diskpool`) | `0` | 244,335,240 | 3,234,000.0 |
| 144 | `SlushProtocol/SlushMedium` | `bfs` | PASS (full BFS, `-w 4`) | `0` | 9,886,336 | 31,540.0 |
| 145 | `SlushProtocol/SlushSmall` | `bfs` | PASS (manifest parity) | `0` | 274,678 | 6,468.2 |
| 146 | `spanning/MC_spanning` | `bfs` | PASS (TLC parity) | `12` | 5 | 13.5 |
| 147 | `SpanningTree/SpanTree` | `bfs` | PASS (TLC parity) | `0` | 1,236 | 33.8 |
| 148 | `SpanningTree/SpanTreeRandom` | `bfs` | PASS (completed) | `0` | 48,072 | 4,260.8 |
| 149 | `SpanningTree/SpanTreeTest4Nodes` | `bfs` | PASS (TLC parity) | `0` | 3,984 | 186.1 |
| 150 | `SpanningTree/SpanTreeTest5Nodes` | `bfs` | PASS (full liveness, `-w 4`; TLC: 25m) | `0` | 410,112 | 4,058.0 |
| 151 | `SpecificationRefinement/abstract` | `bfs` | PASS (TLC parity) | `0` | 4 | 7.9 |
| 152 | `SpecificationRefinement/bad` | `bfs` | PASS (TLC parity) | `13` | 12 | 6.2 |
| 153 | `SpecificationRefinement/good` | `bfs` | PASS (TLC parity) | `0` | 9 | 6.7 |
| 154 | `SpecifyingSystems/AdvancedExamples/MCInnerSequential` | `bfs` | PASS (TLC parity) | `0` | 3,528 | 47.1 |
| 155 | `SpecifyingSystems/AdvancedExamples/MCInnerSerial` | `bfs` | PASS (full `-w 12`; `1,230` gen, depth `5`, liveness, TLC: 1m30s — **97× faster**) | `0` | 195 | 925.0 |
| 156 | `SpecifyingSystems/AsynchronousInterface/AsynchInterface` | `bfs` | PASS (TLC parity) | `0` | 12 | 7.3 |
| 157 | `SpecifyingSystems/AsynchronousInterface/Channel` | `bfs` | PASS (TLC parity) | `0` | 12 | 5.9 |
| 158 | `SpecifyingSystems/AsynchronousInterface/PrintValues` | `bfs` | PASS (TLC parity) | `0` | 0 | 7.2 |
| 159 | `SpecifyingSystems/CachingMemory/MCInternalMemory` | `bfs` | PASS (TLC parity) | `0` | 4,408 | 22.2 |
| 160 | `SpecifyingSystems/CachingMemory/MCWriteThroughCache` | `bfs` | PASS (TLC parity) | `0` | 5,196 | 191.9 |
| 161 | `SpecifyingSystems/FIFO/MCInnerFIFO` | `bfs` | PASS (TLC parity) | `0` | 3,864 | 18.5 |
| 162 | `SpecifyingSystems/HourClock/HourClock` | `bfs` | PASS (TLC parity) | `0` | 12 | 9.9 |
| 163 | `SpecifyingSystems/HourClock/HourClock2` | `bfs` | PASS (TLC parity) | `0` | 12 | 6.4 |
| 164 | `SpecifyingSystems/Liveness/LiveHourClock` | `bfs` | PASS (TLC parity) | `0` | 12 | 6.2 |
| 165 | `SpecifyingSystems/Liveness/MCLiveInternalMemory` | `bfs` | PASS (TLC parity) | `0` | 4,408 | 74.3 |
| 166 | `SpecifyingSystems/Liveness/MCLiveWriteThroughCache` | `bfs` | PASS (TLC parity) | `0` | 5,196 | 716.6 |
| 167 | `SpecifyingSystems/RealTime/MCRealTimeHourClock` | `bfs` | PASS (TLC parity) | `13` | 216 | 9.8 |
| 168 | `SpecifyingSystems/SimpleMath/SimpleMath` | `bfs` | PASS (TLC parity) | `0` | 0 | 5.9 |
| 169 | `SpecifyingSystems/TLC/ABCorrectness` | `bfs` | PASS (TLC parity) | `0` | 20 | 12.6 |
| 170 | `SpecifyingSystems/TLC/MCAlternatingBit` | `bfs` | PASS (TLC parity) | `0` | 240 | 11.1 |
| 171 | `StaleViewShrink/StaleShrink` | `bfs` | PASS (TLC parity) | `0` | 16,848 | 62.7 |
| 172 | `StaleViewShrink/StaleShrinkV3Cascade` | `bfs` | PASS (TLC parity) | `12` | 32,551 | 171.2 |
| 173 | `StaleViewShrink/StaleShrinkV6TooShort` | `bfs` | PASS (TLC parity) | `12` | 2,132 | 17.7 |
| 174 | `StaleViewShrink/StaleShrinkV6Wait2x` | `bfs` | PASS (TLC parity) | `0` | 43,348 | 360.7 |
| 175 | `Stones/Stones` | `bfs` | PASS (TLC parity) | `0` | 0 | 28.2 |
| 176 | `sums_even/MC_sums_even` | `bfs` | PASS (manifest parity) | `0` | 0 | 75.1 |
| 177 | `tcp/IndInv_apa` | `bfs` | PASS (IronTLA-only) | `0` | 0 | 6.5 |
| 178 | `tcp/MCtcp` | `bfs` | PASS (IronTLA-only) | `0` | 1,182 | 27.3 |
| 179 | `TeachingConcurrency/Simple` | `bfs` | PASS (manifest parity) | `0` | 723 | 12.3 |
| 180 | `TeachingConcurrency/SimpleRegular` | `bfs` | PASS (manifest parity) | `0` | 277,726 | 9,910.3 |
| 181 | `TLC/TestGraphs` | `bfs` | PASS (manifest parity) | `0` | 2,590 | 49.7 |
| 182 | `TLC/TestMCReachability` | `bfs` | PASS (`-depth 10`; unbounded counter) | `0` | 30 | 6.4 |
| 183 | `tower_of_hanoi/Hanoi.toolbox/Model_1/MC` | `bfs` | PASS (TLC parity) | `12` | 233 | 36.4 |
| 184 | `transaction_commit/2PCwithBTM` | `bfs` | PASS (TLC parity) | `0` | 1,245 | 13.9 |
| 185 | `transaction_commit/PaxosCommit` | `bfs` | PASS (manifest parity, `-w 4`) | `0` | 1,321,761 | 26,190.0 |
| 186 | `transaction_commit/TCommit` | `bfs` | PASS (TLC parity) | `0` | 34 | 9.7 |
| 187 | `transaction_commit/TwoPhase` | `bfs` | PASS (TLC parity) | `0` | 288 | 10.1 |
| 188 | `TransitiveClosure/TransitiveClosure` | `bfs` | PASS (TLC parity) | `0` | 0 | 5,406.2 |
| 189 | `TwoPhase/MCTwoPhase` | `bfs` | PASS (manifest parity) | `0` | 4 | 6.9 |
| 190 | `YoYo/MCYoYoNoPruning` | `bfs` | PASS (IronTLA-only) | `0` | 60 | 9.9 |
| 191 | `YoYo/MCYoYoPruning` | `bfs` | PASS (IronTLA-only) | `0` | 102 | 11.0 |
| 192 | `YoYo/YoYoAllGraphs` | `bfs` | PASS (IronTLA-only) | `0` | 26,731 | 2,674.5 |

</details>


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

The upstream [Chandy Lamport example](https://github.com/kevburnsjr/tla-plus/tree/main/distributed-algorithms/3.1%20Chandy-Lamport) completed with its supplied invariant, temporal property, and symmetry configuration, matching exhaustive Java TLC 2.19 on generated (`2,399,005`), distinct (`453,177`), and depth (`27`). The earlier Java TLC `-simulate` exception was root-caused as an upstream Java TLC 2.19 `SimulationWorker` + Liveness `NullPointerException` bug (removing `PROPERTIES` makes Java TLC `-simulate` pass cleanly with 0 errors). See [PROGRESS.md](PROGRESS.md) for details.

Run `bash tests/test_issue1.sh` to check both the reduced lambda scope regression and the full reported model, including its generated and distinct state counts and search depth.

`EXCEPT` now reports an evaluation error when applied to a nonfunction value; an out of domain key on a function leaves the function unchanged.

### Additional upstream models

A 27-model sweep of the issue reporter’s repository matches TLC's verdict across all completed runs, including four-worker completions of `library`, `atomic.cfg` (`1,305,215` distinct, `4.3×` faster than Java TLC), and `simple.cfg` (`374,514` distinct, `3.1×` faster than Java TLC). `cache` (`2,552` gen / `599` dist) and `knapsack` (`8,112` gen / `2,280` dist) now match Java TLC on BOTH distinct and generated counts, and `map_reduce` reports its matching `EC=13` temporal violation with zero spurious primed-variable diagnostics. See [the sweep results](docs/upstream-issue1-sweep.md) for full details.

Run `bash tests/test_upstream_fixes.sh` for nested quantified liveness, stuttering, module/file name validation, the `%%` operator, and sequence regressions. The Append report's supplied predicate uses `Cardinality(q)` on a sequence, which is not a valid finite-set cardinality call; the checker now returns a type error instead of exploring an unbounded sequence. The idiomatic bounded sequence version with `Len(q)` passes 12 repeated runs. See [PROGRESS.md](PROGRESS.md) and the [upstream sweep](docs/upstream-issue1-sweep.md) for exact results.

Function-backed sequences are accepted by concatenation, `Head`, and `Tail`; chained Cartesian products produce flat tuples while explicit parentheses preserve nesting.
