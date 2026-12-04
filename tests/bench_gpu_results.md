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
| `HourClock` | `0` | 12 | 24 | 1 | 992.2 | 21.8 | **16.94** | **288.4** | 363.9 | **0.00** | **59×** | **3×** |
| `DieHard` | `12` | 12 | 73 | — | 1,261.4 | 45.6 | **15.77** | **178.2** | 394.3 | **0.00** | **80×** | **7×** |
| `CoffeeCan1000` | `0` | 501,500 | 2,000,002 | 1 | 5,371.3 | 1,593.9 | **313.95** | **451.2** | 592.3 | **6.37** | **17×** | **12×** |
| `Grid3D_50 (125K)` | `0` | 125,000 | 735,001 | 148 | 2,051.7 | 185.1 | **89.88** | **240.4** | 394.9 | **8.18** | **23×** | **9×** |
| `Grid3D_100 (1M)` | `0` | 1,000,000 | 5,940,001 | 298 | 7,300.3 | 3,046.0 | **96.88** | **337.6** | 812.3 | **61.31** | **75×** | **22×** |
| `Grid3D_200 (8M)` | `0` | 8,000,000 | 47,760,001 | 598 | ~58,698* | — | **84.34** | **305.4** | 414.1 | **566.27** | **696×** | **192×** |
| `Jump3D_25 (1.0M)` | `0` | 15,625 | 1,018,129 | 25 | 3,931.8 | 1,112.4 | **46.91** | **185.2** | 484.3 | **21.70** | **84×** | **21×** |
| `Jump3D_120 (125M)` | `0` | 1,728,000 | 124,587,289 | 120 | ~481,129* | — | **96.08** | **286.1** | 712.9 | **1296.77** | **5,008×** | **1,682×** |
| `Jump3DWide_20` | `0` | 8,000 | 1,532,097 | 11 | 4,390.9 | 1,466.7 | **14.95** | **178.5** | 369.2 | **102.50** | **294×** | **25×** |
| `Jump3DWide_150` | `0` | 3,375,000 | 798,243,337 | 76 | ~2,287,719* | — | **102.59** | **233.1** | 1023.7 | **7780.60** | **22,299×** | **9,813×** |

*Projected Java TLC `-workers 1` times for >45M-state runs use the measured identical-spec Java TLC `-workers 1` throughput (`Grid3D_100`: `813,663 states/s`, `Jump3D_25`: `258,948 states/s`, `Jump3DWide_20`: `348,925 states/s`).*
