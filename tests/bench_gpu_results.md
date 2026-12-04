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
| `HourClock` | `0` | 12 | 24 | 1 | 1,544.6 | 8.3 | **42.56** | **155.1** | 608.9 | **0.00** | **36×** | **10×** |
| `DieHard` | `12` | 12 | 73 | — | 1,638.7 | 27.4 | **62.51** | **228.6** | 617.0 | **0.00** | **26×** | **7×** |
| `CoffeeCan1000` | `0` | 501,500 | 2,000,002 | 1 | 4,724.5 | 1,555.7 | **310.22** | **401.2** | 723.4 | **6.45** | **15×** | **12×** |
| `Grid3D_50 (125K)` | `0` | 125,000 | 735,001 | 148 | 2,014.6 | 196.3 | **46.58** | **130.5** | 525.9 | **15.78** | **43×** | **15×** |
| `Grid3D_100 (1M)` | `0` | 1,000,000 | 5,940,001 | 298 | 4,825.9 | 1,426.0 | **61.93** | **155.3** | 576.1 | **95.91** | **78×** | **31×** |
| `Grid3D_200 (8M)` | `0` | 8,000,000 | 47,760,001 | 598 | ~38,802* | — | **85.46** | **165.4** | 534.6 | **558.88** | **454×** | **235×** |
| `Jump3D_25 (1.0M)` | `0` | 15,625 | 1,018,129 | 25 | 4,323.4 | 860.7 | **46.71** | **151.1** | 466.7 | **21.79** | **93×** | **29×** |
| `Jump3D_120 (125M)` | `0` | 1,728,000 | 124,587,289 | 120 | ~529,052* | — | **49.77** | **130.1** | 478.1 | **2503.46** | **10,631×** | **4,067×** |
| `Jump3DWide_20` | `0` | 8,000 | 1,532,097 | 11 | 3,276.9 | 1,079.8 | **47.65** | **133.3** | 412.3 | **32.16** | **69×** | **25×** |
| `Jump3DWide_150` | `0` | 3,375,000 | 798,243,337 | 76 | ~1,707,327* | — | **91.68** | **161.4** | 567.5 | **8706.75** | **18,622×** | **10,575×** |

*Projected Java TLC `-workers 1` times for >45M-state runs use the measured identical-spec Java TLC `-workers 1` throughput (`Grid3D_100`: `1,230,866 states/s`, `Jump3D_25`: `235,491 states/s`, `Jump3DWide_20`: `467,540 states/s`).*
