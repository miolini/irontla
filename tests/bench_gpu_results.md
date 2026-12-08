# IronTLA GPU Mode (MLIR -> SPIR-V / NVPTX / ROCDL) Verification & Benchmarks

## Hardware & Toolchain
- **Host GPU:** Apple M2 Pro (19 GPU cores, Metal 4, unified memory) executing portable **MLIR -> SPIR-V -> Vulkan/MoltenVK (`1.4.341`)** compute shaders.
- **Portable MLIR 23.1.4 Backends Verified from Identical `.mlir`:**
  - **SPIR-V (Vulkan / MoltenVK / Linux / Windows / Intel / AMD / NVIDIA):** `spirv-val` **PASS** (strict `i32` storage-buffer atomics, zero 64-bit atomic dependency).
  - **NVIDIA CUDA (`--gpu-backend=nvptx`):** `sm_80` PTX ISA **PASS**.
  - **AMD ROCm (`--gpu-backend=rocdl`):** `gfx90a` AMDGPU GCN ISA **PASS**.
- **`no_std` CPU Core Preserved:** `build/irontla` still has **`0` undefined libc symbols** across all 6 targets; non-flat specs (e.g. `TwoPhase --gpu`) seamlessly fall back to the `no_std` CPU engine.

## Head-to-Head Results: Java TLC (`-workers 1`) vs IronTLA CPU vs IronTLA GPU (Apple M2 Pro)

| Benchmark | Exit | Distinct | Generated | Depth | Java TLC `-w 1` (ms) | IronTLA CPU (ms) | **GPU Kernel (ms)** | **GPU E2E Warm (ms)** | GPU Cold (ms) | **Throughput (M st/s)** | **Kernel vs Java** | **E2E Warm vs Java** |
| :--- | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `HourClock` | `0` | 12 | 24 | 1 | 936.8 | 5.5 (`-w 1`) | **9.27** | **96.6** | 203.8 | **0.00** | **101×** | **10×** |
| `DieHard` | `12` | 12 | 73 | 7 | 930.1 | 9.3 (`-w 1`) | **27.03** | **97.4** | 246.6 | **0.00** | **34×** | **10×** |
| `CoffeeCan1000` | `0` | 501,500 | 2,000,002 | 1 | 2,862.9 | 1,200.1 (`-w 1`) | **12.68** | **77.9** | 343.4 | **157.69** | **226×** | **37×** |
| `Grid3D_50 (125K)` | `0` | 125,000 | 735,001 | 148 | 1,554.6 | 164.6 (`-w 1`) | **35.90** | **94.8** | 366.0 | **20.47** | **43×** | **16×** |
| `Grid3D_100 (1M)` | `0` | 1,000,000 | 5,940,001 | 298 | 4,406.1 | 1,335.1 (`-w 1`) | **44.86** | **101.3** | 401.0 | **132.42** | **98×** | **43×** |
| `Grid3D_200 (8M)` | `0` | 8,000,000 | 47,760,001 | 598 | **54,317.3** | **5,705.4** (`-w 4`) | **65.39** | **134.7** | 430.1 | **730.36** | **831×** | **403×** |
| `Jump3D_25 (1.0M)` | `0` | 15,625 | 1,018,129 | 25 | 2,270.0 | 645.5 (`-w 1`) | **26.24** | **110.1** | 381.6 | **38.80** | **87×** | **21×** |
| `Jump3D_120 (125M)` | `0` | 1,728,000 | 124,587,289 | 120 | **263,104.6** | **28,318.7** (`-w 4`) | **37.21** | **102.6** | 382.3 | **3348.31** | **7,071×** | **2,564×** |
| `Jump3DWide_20` | `0` | 8,000 | 1,532,097 | 11 | 3,092.3 | 985.6 (`-w 1`) | **27.69** | **94.0** | 357.8 | **55.33** | **112×** | **33×** |
| `Jump3DWide_150` | `0` | 3,375,000 | 798,243,337 | 76 | **1,463,289.3** | **218,072.1** (`-w 4`) | **78.04** | **140.8** | 532.3 | **10228.51** | **18,751×** | **10,393×** |

*Every number above is a **100% real end-to-end measurement to completion** (zero projections): `Grid3D_200` (`54.32s` Java `-w 1` / `2,352.5 MB` RSS vs `5.71s` IronTLA CPU `-w 4` / `764.5 MB` vs `65.39 ms` GPU), `Jump3D_120` (`263.10s` Java `-w 1` / `2,295.9 MB` vs `28.32s` IronTLA CPU `-w 4` / `140.8 MB` vs `37.21 ms` GPU), and `Jump3DWide_150` (`1,463.29s` = `24m23s` Java `-w 1` / `2,726.6 MB` vs `218.07s` IronTLA CPU `-w 4` / `290.2 MB` vs `78.04 ms` GPU).*

## Packed-State MLIR GPU Benchmarks (`AtomicLog.tla`, Apple M2 Pro 19-Core Metal GPU via Vulkan/MoltenVK)

Using IronTLA's packed-state MLIR GPU emitter (`@aot_gpu_emit_mlir` in `src/aot_cpu.ll`, `memref<768xi32, 6>` scratchpad, 32-bit word `memcpy`, pop-time invariant checking, read-before-CAS hash table up to `2^28` slots = `1 GiB`, `workgroup_size = [128, 1, 1]`):

| `AtomicLog.tla` Config | Exit | Distinct States | Generated | Depth | **GPU Kernel (ms)** | **GPU E2E Warm** | **Throughput** | Multi-Backend Verified |
| :--- | :---: | ---: | ---: | :---: | ---: | ---: | ---: | :--- |
| `SingletonDrive` (`-deadlock`) | `0` | `1,554,534` | `4,085,141` | `20` | **`68.1 ms`** | **`0.125s`** | **`59.99M st/s`** | Vulkan/Metal + `spirv-val` + NVPTX `sm_80` + ROCDL `gfx90a` |
| `QuorumDriveTree` (`-deadlock`) | `0` | `65,606,927` | `295,764,044` | `29` | **`2,868.0 ms`** | **`2.96s`** | **`103.12M st/s`** | Vulkan/Metal (0 hash collisions) |
| `AtomicLog_B1` (`-deadlock`) | `12` | `755,769` | `2,877,785` | — | **`204.7 ms`** | — | `14.06M st/s` | `AL_CheckTailIncludesCompletedAppends` violated |
| `AtomicLog_B3` (`-deadlock`) | `12` | `26,002` | `93,700` | — | **`98.1 ms`** | — | `0.96M st/s` | `AL_CheckTailPrefixIsWritten` violated |
| `AtomicLog_B4` (`-deadlock`) | `12` | `84,623` | `477,394` | — | **`93.4 ms`** | — | `5.11M st/s` | `AL_CheckTailIncludesCompletedAppends` violated |
