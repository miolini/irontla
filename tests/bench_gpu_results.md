# IronTLA GPU Mode (MLIR -> SPIR-V / NVPTX / ROCDL) Verification & Benchmarks

## Hardware & Toolchain
- **Host GPU:** Apple M2 Pro (19 GPU cores, Metal 4, unified memory) executing portable **MLIR -> SPIR-V -> Vulkan/MoltenVK (`1.4.341`)** compute shaders.
- **Portable MLIR 23.1.4 Backends Verified from Identical `.mlir`:**
  - **SPIR-V (Vulkan / MoltenVK / Linux / Windows / Intel / AMD / NVIDIA):** `spirv-val` **PASS** (strict `i32` storage-buffer atomics, zero 64-bit atomic dependency).
  - **NVIDIA CUDA (`--gpu-backend=nvptx`):** `sm_80` PTX ISA **PASS**.
  - **AMD ROCm (`--gpu-backend=rocdl`):** `gfx90a` AMDGPU GCN ISA **PASS**.
- **`no_std` CPU Core Preserved:** `build/irontla` still has **`0` undefined libc symbols** across all 6 targets; non-flat specs (e.g. `TwoPhase --gpu`) seamlessly fall back to the `no_std` CPU engine.

## Head-to-Head Results: Java TLC (`-workers 1`) vs IronTLA CPU vs IronTLA GPU (Apple M2 Pro)

| Benchmark | Exit | Distinct | Generated | Depth | Java TLC `-w 1` (ms) | IronTLA CPU `-w 1` (ms) | **GPU Kernel (ms)** | **GPU E2E Warm (ms)** | GPU Cold (ms) | **Throughput (M st/s)** | **Kernel vs Java** | **E2E Warm vs Java** |
| :--- | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `HourClock` | `0` | 12 | 24 | 1 | 936.8 | 5.5 | **9.27** | **96.6** | 203.8 | **0.00** | **101×** | **10×** |
| `DieHard` | `12` | 12 | 73 | — | 930.1 | 9.3 | **27.03** | **97.4** | 246.6 | **0.00** | **34×** | **10×** |
| `CoffeeCan1000` | `0` | 501,500 | 2,000,002 | 1 | 2,862.9 | 1,200.1 | **12.68** | **77.9** | 343.4 | **157.69** | **226×** | **37×** |
| `Grid3D_50 (125K)` | `0` | 125,000 | 735,001 | 148 | 1,554.6 | 164.6 | **35.90** | **94.8** | 366.0 | **20.47** | **43×** | **16×** |
| `Grid3D_100 (1M)` | `0` | 1,000,000 | 5,940,001 | 298 | 4,406.1 | 1,335.1 | **44.86** | **101.3** | 401.0 | **132.42** | **98×** | **43×** |
| `Grid3D_200 (8M)` | `0` | 8,000,000 | 47,760,001 | 598 | ~35,427* | — | **65.39** | **134.7** | 430.1 | **730.36** | **542×** | **263×** |
| `Jump3D_25 (1.0M)` | `0` | 15,625 | 1,018,129 | 25 | 2,270.0 | 645.5 | **26.24** | **110.1** | 381.6 | **38.80** | **87×** | **21×** |
| `Jump3D_120 (125M)` | `0` | 1,728,000 | 124,587,289 | 120 | ~277,780* | — | **37.21** | **102.6** | 382.3 | **3348.31** | **7,465×** | **2,708×** |
| `Jump3DWide_20` | `0` | 8,000 | 1,532,097 | 11 | 3,092.3 | 985.6 | **27.69** | **94.0** | 357.8 | **55.33** | **112×** | **33×** |
| `Jump3DWide_150` | `0` | 3,375,000 | 798,243,337 | 76 | ~1,611,137* | — | **78.04** | **140.8** | 532.3 | **10228.51** | **20,645×** | **11,444×** |

*Projected Java TLC `-workers 1` times for >45M-state runs use the measured identical-spec Java TLC `-workers 1` throughput (`Grid3D_100`: `1,348,118 states/s`, `Jump3D_25`: `448,511 states/s`, `Jump3DWide_20`: `495,453 states/s`).*
