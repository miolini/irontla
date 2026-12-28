<div align="center">

<img src="docs/assets/banner.png" alt="IronTLA: Pure no_std LLVM IR TLA+ Model Checker" width="100%" />

<p>
  <img src="https://img.shields.io/badge/version-v1.6.2-0ea5e9?style=flat-square" alt="Version v1.6.2" />
  <img src="https://img.shields.io/badge/LLVM_IR-100%25_.ll-ff6b35?style=flat-square" alt="100% LLVM IR" />
  <img src="https://img.shields.io/badge/no__std-0_libc_symbols-ec4899?style=flat-square" alt="0 libc symbols" />
  <img src="https://img.shields.io/badge/tlaplus%2FExamples-192%2F192-22c55e?style=flat-square" alt="192/192 tlaplus Examples" />
  <a href="https://github.com/miolini/irontla/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/miolini/irontla/ci.yml?branch=main&style=flat-square&label=CI" alt="CI Status" /></a>
  <a href="https://github.com/sponsors/miolini"><img src="https://img.shields.io/badge/Sponsor-%E2%9D%A4-db61a2?style=flat-square&logo=githubsponsors&logoColor=white" alt="Sponsor miolini on GitHub" /></a>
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
# Build the standalone no_std binary (build/irontla, includes built-in Vulkan GPU support)
make

# Run any TLA+ spec (CPU cores, RAM budget, AOT, disk spill & GPU adapt automatically)
./build/irontla -config Spec.cfg Spec.tla
```

---

## Benchmarks

<div align="center">
  <img src="docs/assets/speed_banner.jpg" alt="IronTLA v0.18.1 vs tlz 0.6.0, warpspec 0.4.0 & Java TLC Benchmarks (68.5x faster CPU than Java TLC, 17.3x faster than warpspec 0.4.0 on Grid1B, 1.76x faster than tlz 0.6.0 on Grid100M, 18,751x on MLIR GPU)" width="100%" />
</div>

<br />

Measured on **Mac mini (`arm64`, Apple M2 Pro 12-Core, 32 GB RAM)** with **exact distinct-state parity**, strictly matching thread count, `-deadlock`, cache state (cold vs. warm), and deduplication tier per row.

### Interleaved 3-Way CPU (`IronTLA v0.18.0` vs. `warpspec 0.4.0` vs. `tlz 0.6.0` + `zig 0.17.1`)

Tools are rotated (`A, B, C`) in 3 interleaved rounds under identical host load (note: host had background load avg `~31` during this session, so absolute times reflect shared CPU while ratios are apples-to-apples).

| Benchmark | Distinct | Mode (identical across tools) | `tlz 0.6.0` | `warpspec 0.4.0` | **IronTLA `v0.18.0`** | **IronTLA vs. …** |
| :--- | ---: | :--- | ---: | ---: | ---: | :--- |
| **`3.1 Chandy-Lamport`** | 604,236 | 4T Warm, `SYMMETRY` + liveness, 64-bit | 8.44 s (`141 MB`)¹ | 3.70 s (`428 MB`) | **3.20 s** (`359 MB`) | **2.64×** tlz &bull; **1.16×** WS |
| **`AtomicLog` `Singleton`** | 1,554,534 | 12T Warm, `-deadlock`, 64-bit | 8,866 ms (`279 MB`)² | 873 ms (`104 MB`) | **243 ms** (`71 MB`) | **36.5×** tlz &bull; **3.59×** WS |
| **`Grid100M_set`** (`0..499² × 0..399`) | 100,000,000 | 12T Cold, `-deadlock`, dense bitmap | 11.06 s | 4.74 s (`47 MB`) | **2.75 s** (`41 MB`) | **4.03×** tlz &bull; **1.73×** WS |
| **`Grid100M_set`** (`0..499² × 0..399`) | 100,000,000 | 12T Warm, `-deadlock`, dense bitmap | 2.68 s (`18 MB`) | 4.41 s (`39 MB`) | **1.53 s** (`21 MB`) | **1.76×** tlz &bull; **2.89×** WS |

<sub>¹ `tlz -compiled` declines (`@@` at `spec.tla:161`), auto-falling back to its interpreter. ² `tlz -compiled` fails (`FiniteSetsExt.tla:12`), auto-falling back to its interpreter. On `Grid100M_set`, all three tools compile to native code and use 1-bit/state dense bitmaps (5 interleaved warm rounds; IronTLA `v0.18.1` runs `844 ms` at 1T and `1.53 s` median / `1.37 s` min at 12T). On **Golden 12** (1T Warm, `12/12` exit-code parity, separate prior runs), IronTLA took **125.5 ms** vs. `tlz` `201.6 ms` (default, **1.61×**) vs. `warpspec` `359.0 ms` (**2.86×**) vs. Java TLC `v1.7.4` `8,602 ms` (**68.5×**).</sub>

### Large-Scale & Mode-Matched CPU (`IronTLA v0.18.0` vs. `warpspec 0.4.0`, idle host)

| Benchmark | Distinct | Mode (identical across tools) | `warpspec 0.4.0` | **IronTLA `v0.18.0`** | **Speedup** |
| :--- | ---: | :--- | ---: | ---: | :--- |
| **`3.1 Chandy-Lamport`** | 604,236 | 1T / 4T Warm, `SYMMETRY` + liveness | 6.73 s / 3.13 s | **5.25 s** / **2.55 s** | **1.28×** / **1.23×** |
| **`AtomicLog` `Quorum65M`** | 65,606,927 | 12T Warm, 64-bit | 6.30 s (`1.19 GB`) | **2.36 s** (`1.52 GB`) | **2.67×**³ |
| **`AtomicLog` `Quorum65M`** | 65,606,927 | 12T Warm, `--compact` | 7.27 s (`8.31 GB`) | **2.11 s** (`999 MB`) | **3.45×** (`8.3×` less RAM) |
| **`AtomicLog` `Quorum65M`** | 65,606,927 | 12T Warm, `--fp128` | 5.59 s (`2.22 GB`) | **2.74 s** (`2.53 GB`) | **2.04×** |
| **`Grid1B`** (`0..999³`) | 1,000,000,000 | 12T Warm, `--compact` | 416.8 s (`10.89 GB`) | **24.13 s** (`8.03 GB`) | **17.27×**⁴ |

<sub>³ `tlz 0.6.0` is omitted from `--compact`/`--fp128` rows (unsupported); on `Quorum65M` 64-bit, `tlz -compiled` fails `rc=150` and its interpreter timed out at `180 s`. ⁴ `tlz 0.6.0` has no `--compact` mode; in 64-bit mode on 32 GB RAM, both IronTLA and `tlz -compiled` exceeded `180 s`.</sub>

### GPU & Out-of-Core Highlights

- **`AtomicLog` `Singleton` (`1.55M` distinct, Metal GPU):** IronTLA **`168 ms`** (`rc=0`) &bull; `warpspec 0.4.0 --gpu` fails (`rc=1`) &bull; `tlz 0.6.0` is CPU-only.
- **`Jump3DWide_150` (`3.38M` distinct, `798M` gen):** IronTLA MLIR GPU **`78.0 ms`** (`10.23B st/s`) vs. Java TLC CPU `1,463 s` (`24m 23s`, **18,751×**).
- **`AtomicLog_13B` (`13.66B` distinct, `82.6B` gen, depth 40):** IronTLA 0-flag auto GPU+CPU+SSD **`3h 00m`** (32 GB RAM, exact 64-bit).

Full logs and methodology: [`tests/bench_results.md`](tests/bench_results.md) &bull; [`tests/bench_gpu_results.md`](tests/bench_gpu_results.md).

---

## Features

- **Autonomous, Zero-Flag Execution:** Probes host CPU cores, RAM, free disk, and GPU at startup. Automatically promotes large specs to native CPU AOT or MLIR GPU, reserves 25% RAM for the OS, and spills/compresses frontiers to disk when needed.
- **Native CPU AOT & 100B+ Scale:** Compiles TLA+ specs directly to native machine code (embedded `aot_runtime.o` + piped `opt -O2 | llc -O2`) with 1-bit/state dense bitmaps, `--compact` (16/24/32-bit), portable collision-free `--fp128`, parallel `Init`, TLC-formatted violating-state output, and 2-level LSM (`L0`+`L1` + `F_NOCACHE`) SSD disk-dedup.
- **Portable MLIR GPU Backend:** Lowers flat-state and packed-state specs to MLIR `gpu` dialect targeting **Vulkan / Metal (MoltenVK)**, **NVIDIA CUDA (`nvptx`)**, and **AMD ROCm (`rocdl`)**, with hybrid GPU-BFS + CPU Tarjan SCC liveness and `--gpu-report --json` diagnostics.
- **SIMD Everywhere (`arm64` NEON, `x86-64` runtime `cpuid` dispatch v1/v2/v3, `riscv64` RVV):** 32-way AVX2 SwissTable and 256-bit `rt_memcpy`/`rt_memset`/`rt_memcmp`/`rt_strlen` on `x86-64-v3`, SSE4.2/POPCNT on `x86-64-v2`, SSE2 on baseline `x86-64`, `alwaysinline` `pause` spin-waits, and 64B cache-line alignment.
- **Complete Drop-In TLA+ Toolchain:** Includes `tlc2.TLC`, `sany`, `pcal` (PlusCal P & C syntax), `tlatex`, interactive `repl`, `CommunityModules`, Tarjan SCC liveness/fairness (`WF`/`SF`), general LTL tableau checking, and a native CDCL(T) Apalache-compatible `--smt` bounded model checker.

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
| `--gpu` / `--no-gpu` / `--gpu-report [--json]` | Force GPU (exits `150` if ineligible or runner missing; no CPU fallback) / force CPU / inspect eligibility |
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
| `x86_64-darwin` | `build/irontla-x86_64-darwin` | macOS x86-64 runtime `cpuid` dispatch (`v1` SSE2 / `v2` SSE4.2 / `v3` AVX2), raw `syscall` |
| `arm64-linux` | `build/irontla-arm64-linux` | Static ELF AArch64 (NEON/LSE), raw `svc #0` |
| `x86_64-linux` | `build/irontla-x86_64-linux` | Static ELF x86-64 runtime `cpuid` dispatch (`v1` SSE2 / `v2` SSE4.2 / `v3` AVX2), raw `syscall` |
| `riscv64-linux` | `build/irontla-riscv64-linux` | Static ELF RV64GC + Zba/Zbb/RVV, raw `ecall` |
| `x86_64-windows` | `build/irontla-x86_64-windows.exe` | PE32+ Win64 x86-64 runtime `cpuid` dispatch (`v1`/`v2`/`v3`, `kernel32.dll` only, 0 CRT) |
| `arm64-windows` | `build/irontla-arm64-windows.exe` | PE32+ Windows ARM64 NEON (`kernel32.dll` only, 0 CRT) |
| `gpu` | Built into `irontla` on macOS, Windows, and Linux (`x86_64` & `arm64`) | Dynamic Vulkan 1.1+ (`vkGetInstanceProcAddr`, no `-lvulkan` at link time); MLIR -> SPIR-V / NVPTX / ROCDL |

---

## Verification

The [macOS CI job](.github/workflows/ci.yml) uses the self-hosted `miolini-macos-arm64` runner when `miolini` pushes to `main` in `miolini/irontla`. The Mac needs Homebrew LLVM and lld under `/opt/homebrew/opt`. Its 90-minute budget includes live GPU tests when Vulkan is available. Pull requests and other pushes use GitHub-hosted `macos-15` with a 30-minute limit. If the local runner is offline, owner pushes wait for it to reconnect.

**192 / 192** runnable models in [`tlaplus/Examples`](https://github.com/tlaplus/Examples) pass with **0 crashes, 0 OOMs, and 0 state-count divergences** (`183` full completions + `9` bounded `-depth` verifications), and **391 / 391** `tlaplus/fuzztla` `irontla` regression tests pass.

```sh
make verify-ir          # Verify all 37 LLVM IR modules via llvm-as
make test-runtime       # Self-contained no_std runtime tests
make all-targets        # Cross-compile & verify 0 libc/CRT symbols across all 8 targets
make test-gpu-corpus    # 26/26 differential GPU-vs-CPU parity corpus
./tests/verify.sh       # 12/12 golden differential benchmarks vs Java TLC
./tests/test_stability.sh # 19/19 edge-case, error-handling & multi-worker tests
```

See [`PROGRESS.md`](PROGRESS.md) for the full changelog and validation history, [`tests/gpu_corpus/README.md`](tests/gpu_corpus/README.md) for GPU corpus details, and [`docs/upstream-issue1-sweep.md`](docs/upstream-issue1-sweep.md) for upstream model sweeps.
