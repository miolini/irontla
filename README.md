<div align="center">

<img src="docs/assets/banner.png" alt="IronTLA — Pure no_std LLVM IR TLA+ Model Checker" width="100%" />

<p>
  <img src="https://img.shields.io/badge/version-v0.18.0-0ea5e9?style=flat-square" alt="Version v0.18.0" />
  <img src="https://img.shields.io/badge/LLVM_IR-100%25_.ll-ff6b35?style=flat-square" alt="100% LLVM IR" />
  <img src="https://img.shields.io/badge/no__std-0_libc_symbols-ec4899?style=flat-square" alt="0 libc symbols" />
  <img src="https://img.shields.io/badge/tlaplus%2FExamples-192%2F192-22c55e?style=flat-square" alt="192/192 tlaplus Examples" />
</p>

<p>
  <strong>A fast, drop-in replacement for TLA+ / TLC written purely in <code>no_std</code> LLVM IR and MLIR.</strong><br />
  Zero C &bull; Zero Rust &bull; Zero libc &bull; Native CPU AOT &bull; Portable MLIR GPU (Metal, Vulkan, CUDA, ROCm)
</p>

<p>
  <a href="#quick-start">Quick Start</a> &bull;
  <a href="#benchmarks">Benchmarks</a> &bull;
  <a href="#features">Features</a> &bull;
  <a href="#cli-flags">CLI Flags</a> &bull;
  <a href="#architecture">Architecture</a> &bull;
  <a href="#verification">Verification</a>
</p>

</div>

---

## Quick Start

Requires LLVM (`llvm-link`, `opt`, `llc`). No C/Rust compiler or JVM required.

```sh
# Build the standalone no_std binary (build/irontla)
make

# Optional: build the portable Vulkan/Metal MLIR GPU runner
make gpu

# Run any TLA+ spec — CPU cores, RAM budget, AOT, disk spill & GPU adapt automatically
./build/irontla -config Spec.cfg Spec.tla
```

---

## Benchmarks

<div align="center">
  <img src="docs/assets/speed_banner.jpg" alt="IronTLA v0.18.0 vs warpspec 0.4.0 & Java TLC Benchmarks (17.3x faster on Grid1B, 3.45x faster on Quorum65M, 2.86x faster on Golden 12, 18,751x on MLIR GPU)" width="100%" />
</div>

<br />

Measured on **Mac mini (`arm64`, Apple M2 Pro 12-Core, 32 GB RAM)** comparing **IronTLA `v0.18.0`** against **Java TLC `v1.7.4`**, **[`tlz 0.6.0`](https://github.com/nevindra/tlz)**, and **[`warpspec 0.4.0`](https://github.com/praveenperera/warpspec)**, with exact distinct-state parity.

| Benchmark | Distinct States | Mode | Java TLC `v1.7.4` | `tlz 0.6.0` | `warpspec 0.4.0` | **IronTLA `v0.18.0`** | **Speedup (IronTLA vs …)** |
| :--- | ---: | :--- | ---: | ---: | ---: | ---: | :--- |
| **Golden 12 specs** (total) | 6 – 3,864 | 1T Warm | 8,602 ms | 201.6 ms¹ | 359.0 ms | **125.5 ms** (`2.5–7.3 MB`) | **68.5×** TLC &bull; **1.61×** tlz &bull; **2.86×** WS |
| **`3.1 Chandy-Lamport`** (`SYMMETRY` + liveness) | 604,236 | 1T | 191.7 s | 41.5 s² | 6.73 s | **5.25 s** (`356 MB`) | **36.5×** TLC &bull; **7.90×** tlz &bull; **1.28×** WS |
| **`3.1 Chandy-Lamport`** (`SYMMETRY` + liveness) | 604,236 | 4T | 81.0 s | 14.0 s² | 3.13 s | **2.55 s** (`359 MB`) | **31.8×** TLC &bull; **5.49×** tlz &bull; **1.23×** WS |
| **`AtomicLog` `Singleton`** | 1,554,534 | 12T Cold / Warm | — | 9.99 s / 10.4 s³ | 772 ms / 440 ms | **617 ms** / **118 ms** | **88.6×** tlz &bull; **3.74×** WS (warm) |
| **`AtomicLog` `Singleton`** | 1,554,534 | Metal GPU | — | CPU-only | Fails (`rc=1`) | **168 ms** (`rc=0`) | Runs natively on Metal |
| **`AtomicLog` `Quorum65M`** (64-bit) | 65,606,927 | 12T Warm | — | `> 180 s`³ | 6.30 s (`1.19 GB`) | **2.36 s** (`1.52 GB`) | **`> 76×`** tlz &bull; **2.67×** WS |
| **`AtomicLog` `Quorum65M`** (`--compact`) | 65,606,927 | 12T Warm | — | — | 7.27 s (`8.31 GB`) | **2.11 s** (`999 MB`) | **3.45×** WS (`8.3×` less RAM) |
| **`AtomicLog` `Quorum65M`** (`--fp128`) | 65,606,927 | 12T Warm | — | — | 5.59 s (`2.22 GB`) | **2.74 s** (`2.53 GB`) | **2.04×** WS |
| **`Grid1B`** | 1,000,000,000 | 12T | — | `> 180 s`⁴ | 416.8 s (`10.89 GB`) | **24.13 s** (`8.03 GB`) | **`> 7.4×`** tlz &bull; **17.27×** WS |
| **`AtomicLog_13B`** (depth 40, `82.6B` gen) | 13,657,895,013 | 0-flag Auto GPU+CPU+SSD | — | — | — | **3h 00m** (32 GB RAM, exact 64b) | Fits 32 GB RAM, 0 flags |
| **`Jump3DWide_150`** (`798M` gen) | 3,375,000 | MLIR GPU | 1,463 s (`24m 23s`) | CPU-only | — | **78.0 ms** (`10.23B st/s`) | **18,751×** TLC |

<sub>`tlz 0.6.0` (official `tlz-macos-aarch64` + `zig 0.17.1`): ¹ Default mode (`12/12`, `11.6–13.9 MB` RSS); `-compiled` compiled `11/12` (`echo` declines `PrintT`) in `209.6 ms` warm (`2.1–13.7 MB` RSS, `6.7–11.3 s` cold compile/spec). ² `-compiled` declines (`@@` at `spec.tla:161`), ran interpreted (`117` / `140 MB` RSS). ³ `-compiled` fails `rc=150` (`FiniteSetsExt.tla:12`), ran interpreted (`275 MB` RSS; `Quorum65M` timed out at `180 s`). ⁴ `tlz -compiled` compiled in `12.39 s` and exceeded the `180 s` timeout (`~8.0 GB` RSS; no `--compact` mode); IronTLA & `warpspec` ran with `--compact`.</sub>

Full logs and methodology: [`tests/bench_results.md`](tests/bench_results.md) &bull; [`tests/bench_gpu_results.md`](tests/bench_gpu_results.md).

---

## Features

- **Autonomous, Zero-Flag Execution** — Probes host CPU cores, RAM, free disk, and GPU at startup. Automatically promotes large specs to native CPU AOT or MLIR GPU, reserves 25% RAM for the OS, and spills/compresses frontiers to disk when needed.
- **Native CPU AOT & 100B+ Scale** — Compiles TLA+ specs directly to native machine code (`build/aot_runtime.o` + piped `opt -O2 | llc -O2`) with 1-bit/state dense bitmaps, `--compact` (16/24/32-bit), portable collision-free `--fp128`, parallel `Init`, TLC-formatted violating-state output, and 2-level LSM (`L0`+`L1` + `F_NOCACHE`) SSD disk-dedup.
- **Portable MLIR GPU Backend** — Lowers flat-state and packed-state specs to MLIR `gpu` dialect targeting **Vulkan / Metal (MoltenVK)**, **NVIDIA CUDA (`nvptx`)**, and **AMD ROCm (`rocdl`)**, with hybrid GPU-BFS + CPU Tarjan SCC liveness and `--gpu-report --json` diagnostics.
- **SIMD Everywhere (`arm64` NEON, `x86-64-v3` AVX2/BMI2, `riscv64` RVV)** — 32-way AVX2 SwissTable (`vpcmpeqb` + `vpmovmskb` + `tzcnt` + `blsr`), 256-bit `rt_memcpy`/`rt_memset`/`rt_memcmp`/`rt_strlen`, AVX2 RLE compression, `alwaysinline` `pause` spin-waits, and 64B cache-line alignment.
- **Complete Drop-In TLA+ Toolchain** — Includes `tlc2.TLC`, `sany`, `pcal` (PlusCal P & C syntax), `tlatex`, interactive `repl`, `CommunityModules`, Tarjan SCC liveness/fairness (`WF`/`SF`), and a native CDCL(T) Apalache-compatible `--smt` bounded model checker.

---

## CLI Flags

IronTLA accepts standard TLC flags plus native AOT / GPU / memory controls:

| Flag | Description |
| :--- | :--- |
| `-config <file>` | TLC `.cfg` file (defaults to `<Spec>.cfg`) |
| `-workers <N\|auto>` | Worker count (`auto` detects host CPUs) |
| `-deadlock` / `-depth <N>` | Disable deadlock check / bound search depth |
| `-noTrace` / `-difftrace` | Reclaim explored states / diff-only counterexample traces |
| `-checkpoint <min\|dir>` / `-recover <dir>` | Periodic or explicit binary checkpoint & resume |
| `--aot-cpu` / `--no-aot` | Force native CPU AOT / stay in bytecode interpreter |
| `--compact` / `--fp128` / `--no-dense-bitmap` | Choose compact, 128-bit collision-free, or hash dedup mode |
| `--max-ram <MB\|GB>` / `--disk-dedup <dir>` | Cap RAM budget / force 2-level LSM external SSD dedup |
| `--gpu` / `--no-gpu` / `--gpu-report [--json]` | Force GPU / force CPU / inspect GPU eligibility & blockers |
| `sany` / `pcal` / `tlatex` / `repl` / `--smt` | Drop-in companion tools & bounded SMT model checker |

---

## Architecture

```mermaid
flowchart LR
    Spec[".tla / .cfg"] --> Front["lexer.ll + parser.ll + pcal.ll"]
    Front --> Eval["eval.ll + value.ll<br/>Bytecode VM & Streaming BFS"]
    Front --> AOT["aot_cpu.ll + gpu_mlir.ll<br/>Native CPU AOT & MLIR GPU"]
    Eval --> Check["checker.ll<br/>SwissTable + Symmetry + Liveness"]
    AOT --> RT["runtime/*.ll<br/>0-libc Syscalls & Lock-Free BFS"]
    Check --> RT
```

### Supported Targets (`make all-targets`)

All targets build with **0 undefined libc/CRT symbols**:

| Target | Output | ISA / ABI |
| :--- | :--- | :--- |
| `arm64-darwin` | `build/irontla` | Apple Silicon Mach-O, NEON, raw `svc #0x80` |
| `x86_64-darwin` | `build/irontla-x86_64-darwin` | macOS x86-64-v3 (AVX2/BMI2), raw `syscall` |
| `arm64-linux` | `build/irontla-arm64-linux` | Static ELF AArch64 (NEON/LSE), raw `svc #0` |
| `x86_64-linux` | `build/irontla-x86_64-linux` | Static ELF x86-64-v3 (AVX2/BMI2), raw `syscall` |
| `riscv64-linux` | `build/irontla-riscv64-linux` | Static ELF RV64GC + Zba/Zbb/RVV, raw `ecall` |
| `x86_64-windows` | `build/irontla-x86_64-windows.exe` | PE32+ Win64 x86-64-v3 (`kernel32.dll` only, 0 CRT) |
| `arm64-windows` | `build/irontla-arm64-windows.exe` | PE32+ Windows ARM64 NEON (`kernel32.dll` only, 0 CRT) |
| `gpu` (`make gpu`) | `build/irontla-gpu-runner` | MLIR → SPIR-V (Vulkan/Metal), NVPTX (CUDA), ROCDL (ROCm) |

---

## Verification

**192 / 192** runnable models in [`tlaplus/Examples`](https://github.com/tlaplus/Examples) pass with **0 crashes, 0 OOMs, and 0 state-count divergences** (`183` full completions + `9` bounded `-depth` verifications).

```sh
make verify-ir          # Verify all 24 LLVM IR modules via llvm-as
make test-runtime       # Self-contained no_std runtime tests
make all-targets        # Cross-compile & verify 0 libc/CRT symbols across all 6 targets
make test-gpu-corpus    # 24/24 differential GPU-vs-CPU parity corpus
./tests/verify.sh       # 12/12 golden differential benchmarks vs Java TLC
./tests/test_stability.sh # 19/19 edge-case, error-handling & multi-worker tests
```

See [`PROGRESS.md`](PROGRESS.md) for the full changelog and validation history, [`tests/gpu_corpus/README.md`](tests/gpu_corpus/README.md) for GPU corpus details, and [`docs/upstream-issue1-sweep.md`](docs/upstream-issue1-sweep.md) for upstream model sweeps.
