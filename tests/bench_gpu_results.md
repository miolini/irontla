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
| `HourClock` | `0` | 12 | 24 | 1 | 2,884.5 | 39.3 | **19.09** | **379.6** | 845.4 | **0.00** | **151×** | **8×** |
| `DieHard` | `12` | 12 | 73 | — | 1,646.1 | 15.5 | **22.80** | **184.5** | 449.5 | **0.00** | **72×** | **9×** |
| `CoffeeCan1000` | `0` | 501,500 | 2,000,002 | 1 | 4,690.2 | 1,704.1 | **16.76** | **119.9** | 306.7 | **119.35** | **280×** | **39×** |
| `Grid3D_50 (125K)` | `0` | 125,000 | 735,001 | 148 | 2,444.2 | 237.6 | **48.92** | **148.0** | 343.7 | **15.02** | **50×** | **17×** |
| `Grid3D_100 (1M)` | `0` | 1,000,000 | 5,940,001 | 298 | 6,501.2 | 2,260.5 | **147.46** | **269.7** | 402.2 | **40.28** | **44×** | **24×** |
| `Grid3D_200 (8M)` | `0` | 8,000,000 | 47,760,001 | 598 | ~52,273* | — | **100.82** | **219.2** | 717.4 | **473.70** | **518×** | **238×** |
| `Jump3D_25 (1.0M)` | `0` | 15,625 | 1,018,129 | 25 | 3,411.8 | 841.0 | **43.29** | **145.2** | 402.1 | **23.52** | **79×** | **23×** |
| `Jump3D_120 (125M)` | `0` | 1,728,000 | 124,587,289 | 120 | ~417,493* | — | **54.99** | **157.9** | 370.2 | **2265.77** | **7,593×** | **2,643×** |
| `Jump3DWide_20` | `0` | 8,000 | 1,532,097 | 11 | 4,513.7 | 1,342.5 | **75.89** | **266.5** | 390.3 | **20.19** | **59×** | **17×** |
| `Jump3DWide_150` | `0` | 3,375,000 | 798,243,337 | 76 | ~2,351,706* | — | **117.95** | **295.0** | 691.8 | **6767.70** | **19,938×** | **7,972×** |

*Projected Java TLC `-workers 1` times for >45M-state runs use the measured identical-spec Java TLC `-workers 1` throughput (`Grid3D_100`: `913,672 states/s`, `Jump3D_25`: `298,417 states/s`, `Jump3DWide_20`: `339,432 states/s`).*
