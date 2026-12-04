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
| `HourClock` | `0` | 12 | 24 | 1 | 883.4 | 6.3 | **7.60** | **68.3** | 204.8 | **0.00** | **116×** | **13×** |
| `DieHard` | `12` | 12 | 73 | — | 794.7 | 5.8 | **13.83** | **79.9** | 214.5 | **0.01** | **57×** | **10×** |
| `CoffeeCan1000` | `0` | 501,500 | 2,000,002 | 1 | 2,773.9 | 1,151.7 | **13.40** | **79.0** | 358.5 | **149.22** | **207×** | **35×** |
| `Grid3D_50 (125K)` | `0` | 125,000 | 735,001 | 148 | 1,623.9 | 154.8 | **40.06** | **107.9** | 272.7 | **18.35** | **41×** | **15×** |
| `Grid3D_100 (1M)` | `0` | 1,000,000 | 5,940,001 | 298 | 4,669.7 | 1,688.2 | **56.67** | **118.1** | 273.8 | **104.81** | **82×** | **40×** |
| `Grid3D_200 (8M)` | `0` | 8,000,000 | 47,760,001 | 598 | ~37,546* | — | **73.30** | **130.9** | 253.3 | **651.56** | **512×** | **287×** |
| `Jump3D_25 (1.0M)` | `0` | 15,625 | 1,018,129 | 25 | 2,112.1 | 614.6 | **36.93** | **100.5** | 219.0 | **27.57** | **57×** | **21×** |
| `Jump3D_120 (125M)` | `0` | 1,728,000 | 124,587,289 | 120 | ~258,456* | — | **44.61** | **108.9** | 230.3 | **2792.87** | **5,794×** | **2,373×** |
| `Jump3DWide_20` | `0` | 8,000 | 1,532,097 | 11 | 2,820.3 | 918.7 | **34.58** | **95.7** | 219.0 | **44.31** | **82×** | **29×** |
| `Jump3DWide_150` | `0` | 3,375,000 | 798,243,337 | 76 | ~1,469,431* | — | **89.93** | **147.4** | 264.7 | **8875.98** | **16,339×** | **9,970×** |

*Projected Java TLC `-workers 1` times for >45M-state runs use the measured identical-spec Java TLC `-workers 1` throughput (`Grid3D_100`: `1,272,038 states/s`, `Jump3D_25`: `482,044 states/s`, `Jump3DWide_20`: `543,233 states/s`).*
