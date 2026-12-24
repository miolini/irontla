; =============================================================================
; IronTLA Portable MLIR GPU Runner — Pure Target-Independent 64-bit LLVM IR
; =============================================================================
; Compiles portable MLIR `gpu.module` kernels emitted by IronTLA (`--emit-mlir`
; / `--gpu`) via LLVM/MLIR 23+ into:
;   - SPIR-V (Vulkan 1.1+ / MoltenVK on Apple Silicon, NVIDIA, AMD, Intel)
;   - NVPTX PTX (NVIDIA CUDA sm_80+)
;   - ROCDL AMDGPU ISA (AMD ROCm gfx90a+)
;
; Executes adaptive batched `vkCmdDispatchIndirect` multi-level BFS on any
; Vulkan 1.1+ GPU with persistent `VkPipelineCache`, GPU-side `vkCmdFillBuffer`
; zeroing, parallel `init_wg` dispatch, and content-addressed `.spv` caching in
; `/tmp/irontla_gpu_cache/`.
; =============================================================================

; -----------------------------------------------------------------------------
; Struct Definitions (Standard 64-bit Vulkan 1.1+ C ABI & Runner Metadata)
; -----------------------------------------------------------------------------
%GpuMeta = type {
  i64,        ; 0: nvars
  i64,        ; 1: packed_words
  i64,        ; 2: init_wg
  i64,        ; 3: dedup
  i64,        ; 4: visited_words
  i64,        ; 5: max_frontier
  i64,        ; 6: has_inv
  i64,        ; 7: check_deadlock
  [2048 x i8], ; 8: var_names (comma-separated)
  [512 x i8], ; 9: inv_names (comma-separated)
  i64         ; 10: single_step (1 = reuse bfs_step_ab/prepare_next_ab via descriptor-set ping-pong!)
}

%GpuBuf = type {
  ptr, ; 0: VkBuffer
  ptr, ; 1: VkDeviceMemory
  i64, ; 2: VkDeviceSize
  ptr  ; 3: mapped
}

%Timeval = type { i64, i32, i32 }

%VkApplicationInfo = type { i32, ptr, ptr, i32, ptr, i32, i32 }
%VkInstanceCreateInfo = type { i32, ptr, i32, ptr, i32, ptr, i32, ptr }
%VkExtensionProperties = type { [256 x i8], i32 }
%VkExtent3D = type { i32, i32, i32 }
%VkQueueFamilyProperties = type { i32, i32, i32, %VkExtent3D }
%VkMemoryType = type { i32, i32 }
%VkMemoryHeap = type { i64, i32 }
%VkPhysicalDeviceMemoryProperties = type { i32, [32 x %VkMemoryType], i32, [16 x %VkMemoryHeap] }
%VkPhysicalDeviceLimits = type {
  i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, i64, i64,
  i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, i32,
  i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, i32,
  i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, i32,
  [3 x i32], i32, [3 x i32], i32, i32, i32, i32, i32, float, float,
  i32, [2 x i32], [2 x float], i32, i64, i64, i64, i64, i32, i32,
  i32, i32, float, float, i32, i32, i32, i32, i32, i32, i32, i32,
  i32, i32, i32, i32, i32, i32, i32, i32, float, i32, i32, i32, i32,
  [2 x float], [2 x float], float, float, i32, i32, i64, i64, i64
}
%VkPhysicalDeviceSparseProperties = type { i32, i32, i32, i32, i32 }
%VkPhysicalDeviceProperties = type {
  i32, i32, i32, i32, i32,
  [256 x i8], ; 5: deviceName
  [16 x i8],
  %VkPhysicalDeviceLimits,
  %VkPhysicalDeviceSparseProperties
}
%VkDeviceQueueCreateInfo = type { i32, ptr, i32, i32, i32, ptr }
%VkDeviceCreateInfo = type { i32, ptr, i32, i32, ptr, i32, ptr, i32, ptr, ptr }
%VkBufferCreateInfo = type { i32, ptr, i32, i32, i64, i32, i32, i32, ptr }
%VkMemoryRequirements = type { i64, i64, i32 }
%VkMemoryAllocateInfo = type { i32, ptr, i64, i32 }
%VkShaderModuleCreateInfo = type { i32, ptr, i32, i32, i64, ptr }
%VkDescriptorSetLayoutBinding = type { i32, i32, i32, i32, ptr }
%VkDescriptorSetLayoutCreateInfo = type { i32, ptr, i32, i32, ptr }
%VkPipelineLayoutCreateInfo = type { i32, ptr, i32, i32, ptr, i32, ptr }
%VkPipelineCacheCreateInfo = type { i32, ptr, i32, i32, i64, ptr }
%VkPipelineShaderStageCreateInfo = type { i32, ptr, i32, i32, ptr, ptr, ptr }
%VkComputePipelineCreateInfo = type { i32, ptr, i32, %VkPipelineShaderStageCreateInfo, ptr, ptr, i32 }
%VkDescriptorPoolSize = type { i32, i32 }
%VkDescriptorPoolCreateInfo = type { i32, ptr, i32, i32, i32, ptr }
%VkDescriptorSetAllocateInfo = type { i32, ptr, ptr, i32, ptr }
%VkDescriptorBufferInfo = type { ptr, i64, i64 }
%VkWriteDescriptorSet = type { i32, ptr, ptr, i32, i32, i32, i32, ptr, ptr, ptr }
%VkCommandPoolCreateInfo = type { i32, ptr, i32, i32 }
%VkCommandBufferAllocateInfo = type { i32, ptr, ptr, i32, i32 }
%VkCommandBufferBeginInfo = type { i32, ptr, i32, ptr }
%VkMemoryBarrier = type { i32, ptr, i32, i32 }
%VkSubmitInfo = type { i32, ptr, i32, ptr, ptr, i32, ptr, i32, ptr }

; -----------------------------------------------------------------------------
; External POSIX & Vulkan 1.1+ Declarations
; -----------------------------------------------------------------------------
declare i32  @llvm.cttz.i32(i32, i1)
declare ptr @g_malloc(i64)
declare ptr @g_calloc(i64, i64)
declare void @g_free(ptr)
; AVX2 256-bit (<32 x i8> x2 = 64B cache-line) host<->GPU staging copy for x86_64/arm64
define internal void @gpu_fast_copy(ptr %dst, ptr %src, i64 %n) {
entry:
  %cmp0 = icmp sle i64 %n, 0
  br i1 %cmp0, label %done, label %v64_chk
v64_chk:
  %i64 = phi i64 [ 0, %entry ], [ %i64_n, %v64_body ]
  %e64 = add i64 %i64, 64
  %ok64 = icmp sle i64 %e64, %n
  br i1 %ok64, label %v64_body, label %tail_chk
v64_body:
  %s0 = getelementptr inbounds i8, ptr %src, i64 %i64
  %d0 = getelementptr inbounds i8, ptr %dst, i64 %i64
  %o32 = add i64 %i64, 32
  %s1 = getelementptr inbounds i8, ptr %src, i64 %o32
  %d1 = getelementptr inbounds i8, ptr %dst, i64 %o32
  %w0 = load <32 x i8>, ptr %s0, align 1
  %w1 = load <32 x i8>, ptr %s1, align 1
  store <32 x i8> %w0, ptr %d0, align 1
  store <32 x i8> %w1, ptr %d1, align 1
  %i64_n = add nuw nsw i64 %i64, 64
  br label %v64_chk
tail_chk:
  %rem = sub i64 %n, %i64
  %has_rem = icmp sgt i64 %rem, 0
  br i1 %has_rem, label %do_tail, label %done
do_tail:
  %st = getelementptr inbounds i8, ptr %src, i64 %i64
  %dt = getelementptr inbounds i8, ptr %dst, i64 %i64
  call ptr @g_memcpy(ptr %dt, ptr %st, i64 %rem)
  br label %done
done:
  ret void
}

declare ptr @g_memcpy(ptr, ptr, i64)
declare ptr @g_memset(ptr, i32, i64)
declare i64 @g_strlen(ptr)
declare i32 @g_strcmp(ptr, ptr)
declare i32 @g_strncmp(ptr, ptr, i64)
declare ptr @g_strstr(ptr, ptr)
declare ptr @g_strchr(ptr, i32)
declare ptr @g_strtok(ptr, ptr)
declare i64 @g_atoll(ptr)
declare i32 @g_fflush(ptr)
declare ptr @g_fopen(ptr, ptr)
declare i32 @g_fseek(ptr, i64, i32)
declare i64 @g_ftell(ptr)
declare void @g_rewind(ptr)
declare i64 @g_fread(ptr, i64, i64, ptr)
declare i64 @g_fwrite(ptr, i64, i64, ptr)
declare i32 @g_fputs(ptr, ptr)
declare i32 @g_fputc(i32, ptr)
declare i64 @g_strtol(ptr, ptr, i32)
declare i32 @g_fclose(ptr)
declare i32 @g_system(ptr)
declare i32 @g_access(ptr, i32)
declare i32 @g_mkdir(ptr, i16)
declare i32 @g_rename(ptr, ptr)
declare i32 @g_unlink(ptr)
declare i64 @g_write(i32, ptr, i64)
declare i32 @g_open_rw(ptr)
declare i32 @g_close(i32)
declare ptr @g_mmap_file(i32, i64)
declare i32 @g_munmap(ptr, i64)
declare i32 @g_usleep(i32)
declare i64 @g_time_us()
declare ptr @g_cache_dir()

declare void @gf_print_cstr(ptr)
declare void @gf_print_stats(i64, i64)
declare void @gf_print_depth(i32)
declare void @gf_print_gpu_tm(double, double, ptr)
declare void @gf_print_inv_nm(i32, ptr)
declare void @gf_print_viol_var(i32, ptr, i32)
declare void @gf_print_viol_var_fb(i64, i32)
declare void @gf_print_smt_log(i32, ptr, double, ptr)
declare void @gf_print_labeled_path(ptr, ptr)
declare void @gf_fmt_s_s(ptr, i64, ptr, ptr)
declare void @gf_fmt_cache_hex(ptr, i64, ptr, i64, ptr)
declare void @gf_fmt_cache_hex_nonce(ptr, i64, ptr, i64, i64, ptr)
@g_gpu_tmp_seq = internal global i64 0, align 8

define internal i64 @gr_next_nonce(ptr %salt_ptr) {
entry:
  %us = call i64 @g_time_us()
  %seq = atomicrmw add ptr @g_gpu_tmp_seq, i64 1 monotonic, align 8
  %pi = ptrtoint ptr %salt_ptr to i64
  %h0 = xor i64 %us, -3750763034362895579
  %h1 = mul i64 %h0, 1099511628211
  %h2 = xor i64 %h1, %seq
  %h3 = mul i64 %h2, 1099511628211
  %h4 = xor i64 %h3, %pi
  %h5 = mul i64 %h4, 1099511628211
  ret i64 %h5
}
declare void @gf_fprint_cas_z(ptr, i32, i32)
declare void @gf_fmt_cmd_spv1(ptr, i64, ptr, ptr, ptr)
declare void @gf_fmt_cmd_spv2(ptr, i64, ptr, ptr, ptr)
declare void @gf_fmt_cmd_nvptx(ptr, i64, ptr, ptr, ptr)
declare void @gf_fmt_cmd_roc1(ptr, i64, ptr, ptr, ptr)
declare void @gf_fmt_cmd_roc2(ptr, i64, ptr, ptr, ptr, ptr)

@.s_ext_spv     = private unnamed_addr constant [5 x i8]  c".spv\00"
@.s_ext_spv_m1  = private unnamed_addr constant [10 x i8] c".spv.mlir\00"
@.s_ext_spv_m2  = private unnamed_addr constant [15 x i8] c".spv.only.mlir\00"
@.s_ext_spv_tmp = private unnamed_addr constant [9 x i8]  c".spv.tmp\00"
@.s_ext_vkc     = private unnamed_addr constant [9 x i8]  c".vkcache\00"
@.s_ext_vkc_tmp = private unnamed_addr constant [13 x i8] c".vkcache.tmp\00"
@.s_ext_ptx     = private unnamed_addr constant [10 x i8] c".ptx.mlir\00"
@.s_ext_roc_m1  = private unnamed_addr constant [12 x i8] c".rocdl.mlir\00"
@.s_ext_roc_m2  = private unnamed_addr constant [17 x i8] c".rocdl.body.mlir\00"
@.s_ext_roc_s   = private unnamed_addr constant [10 x i8] c".amdgcn.s\00"
@.s_pfx_hb      = private unnamed_addr constant [28 x i8] c"/opt/homebrew/opt/llvm/bin/\00"
@.s_pfx_ul      = private unnamed_addr constant [25 x i8] c"/usr/local/opt/llvm/bin/\00"
@.s_pfx_empty   = private unnamed_addr constant [1 x i8]  c"\00"
@.s_pfx_nvptx   = private unnamed_addr constant [49 x i8] c"Compiled portable MLIR -> NVIDIA NVPTX (sm_80): \00"
@.s_pfx_rocdl   = private unnamed_addr constant [54 x i8] c"Compiled portable MLIR -> AMD ROCDL/AMDGPU (gfx90a): \00"
@.s_pfx_spirv   = private unnamed_addr constant [35 x i8] c"Compiled portable MLIR -> SPIR-V: \00"

declare i32  @vkEnumerateInstanceExtensionProperties(ptr, ptr, ptr)
declare i32  @vkCreateInstance(ptr, ptr, ptr)
declare void @vkDestroyInstance(ptr, ptr)
declare i32  @vkEnumeratePhysicalDevices(ptr, ptr, ptr)
declare void @vkGetPhysicalDeviceProperties(ptr, ptr)
declare void @vkGetPhysicalDeviceFeatures(ptr, ptr)
declare void @vkGetPhysicalDeviceMemoryProperties(ptr, ptr)
declare void @vkGetPhysicalDeviceQueueFamilyProperties(ptr, ptr, ptr)
declare i32  @vkEnumerateDeviceExtensionProperties(ptr, ptr, ptr, ptr)
declare i32  @vkCreateDevice(ptr, ptr, ptr, ptr)
declare void @vkDestroyDevice(ptr, ptr)
declare void @vkGetDeviceQueue(ptr, i32, i32, ptr)
declare i32  @vkCreateBuffer(ptr, ptr, ptr, ptr)
declare void @vkDestroyBuffer(ptr, ptr, ptr)
declare void @vkGetBufferMemoryRequirements(ptr, ptr, ptr)
declare i32  @vkAllocateMemory(ptr, ptr, ptr, ptr)
declare void @vkFreeMemory(ptr, ptr, ptr)
declare i32  @vkBindBufferMemory(ptr, ptr, ptr, i64)
declare i32  @vkMapMemory(ptr, ptr, i64, i64, i32, ptr)
declare void @vkUnmapMemory(ptr, ptr)
declare i32  @vkCreateShaderModule(ptr, ptr, ptr, ptr)
declare void @vkDestroyShaderModule(ptr, ptr, ptr)
declare i32  @vkCreateDescriptorSetLayout(ptr, ptr, ptr, ptr)
declare void @vkDestroyDescriptorSetLayout(ptr, ptr, ptr)
declare i32  @vkCreatePipelineLayout(ptr, ptr, ptr, ptr)
declare void @vkDestroyPipelineLayout(ptr, ptr, ptr)
declare i32  @vkCreatePipelineCache(ptr, ptr, ptr, ptr)
declare void @vkDestroyPipelineCache(ptr, ptr, ptr)
declare i32  @vkGetPipelineCacheData(ptr, ptr, ptr, ptr)
declare i32  @vkCreateComputePipelines(ptr, ptr, i32, ptr, ptr, ptr)
declare void @vkDestroyPipeline(ptr, ptr, ptr)
declare i32  @vkCreateDescriptorPool(ptr, ptr, ptr, ptr)
declare void @vkDestroyDescriptorPool(ptr, ptr, ptr)
declare i32  @vkAllocateDescriptorSets(ptr, ptr, ptr)
declare void @vkUpdateDescriptorSets(ptr, i32, ptr, i32, ptr)
declare i32  @vkCreateCommandPool(ptr, ptr, ptr, ptr)
declare void @vkDestroyCommandPool(ptr, ptr, ptr)
declare i32  @vkAllocateCommandBuffers(ptr, ptr, ptr)
declare i32  @vkBeginCommandBuffer(ptr, ptr)
declare i32  @vkEndCommandBuffer(ptr)
declare void @vkCmdFillBuffer(ptr, ptr, i64, i64, i32)
declare void @vkCmdPipelineBarrier(ptr, i32, i32, i32, i32, ptr, i32, ptr, i32, ptr)
declare void @vkCmdBindPipeline(ptr, i32, ptr)
declare void @vkCmdBindDescriptorSets(ptr, i32, ptr, i32, i32, ptr, i32, ptr)
declare void @vkCmdDispatch(ptr, i32, i32, i32)
declare void @vkCmdDispatchIndirect(ptr, ptr, i64)
declare i32  @vkQueueSubmit(ptr, i32, ptr, ptr)
declare i32  @vkQueueWaitIdle(ptr)

; -----------------------------------------------------------------------------
; String Constants
; -----------------------------------------------------------------------------
@.s_cache_dir     = private unnamed_addr constant [23 x i8] c"/tmp/irontla_gpu_cache\00"
@.s_rb            = private unnamed_addr constant [3 x i8]  c"rb\00"
@.s_wb            = private unnamed_addr constant [3 x i8]  c"wb\00"
@.s_meta          = private unnamed_addr constant [17 x i8] c"IRONTLA_GPU_META\00"
@.s_delim         = private unnamed_addr constant [3 x i8]  c" \09\00"
@.s_k_nvars       = private unnamed_addr constant [7 x i8]  c"nvars=\00"
@.s_k_packed      = private unnamed_addr constant [14 x i8] c"packed_words=\00"
@.s_k_initwg      = private unnamed_addr constant [9 x i8]  c"init_wg=\00"
@.s_k_dedup       = private unnamed_addr constant [7 x i8]  c"dedup=\00"
@.s_k_hash        = private unnamed_addr constant [5 x i8]  c"hash\00"
@.s_k_bitset      = private unnamed_addr constant [7 x i8]  c"bitset\00"
@.s_k_vis         = private unnamed_addr constant [15 x i8] c"visited_words=\00"
@.s_k_maxf        = private unnamed_addr constant [14 x i8] c"max_frontier=\00"
@.s_k_inv         = private unnamed_addr constant [9 x i8]  c"has_inv=\00"
@.s_k_dl          = private unnamed_addr constant [16 x i8] c"check_deadlock=\00"
@.s_k_vnames      = private unnamed_addr constant [11 x i8] c"var_names=\00"
@.s_k_inames      = private unnamed_addr constant [11 x i8] c"inv_names=\00"
@.s_k_sstep       = private unnamed_addr constant [13 x i8] c"single_step=\00"
@.s_viol_hdr      = private unnamed_addr constant [32 x i8] c"Error: The violating state is:\0A\00"
@.s_viol_var      = private unnamed_addr constant [14 x i8] c"/\5C %.*s = %d\0A\00"
@.s_viol_var_fb   = private unnamed_addr constant [15 x i8] c"/\5C v%lld = %d\0A\00"
@.s_hb_tool       = private unnamed_addr constant [30 x i8] c"/opt/homebrew/opt/llvm/bin/%s\00"
@.s_ul_tool       = private unnamed_addr constant [27 x i8] c"/usr/local/opt/llvm/bin/%s\00"
@.s_s_fmt         = private unnamed_addr constant [3 x i8]  c"%s\00"
@.s_mlir_opt      = private unnamed_addr constant [9 x i8]  c"mlir-opt\00"
@.s_mlir_tr       = private unnamed_addr constant [15 x i8] c"mlir-translate\00"
@.s_llc           = private unnamed_addr constant [4 x i8]  c"llc\00"
@.s_spirv_mod     = private unnamed_addr constant [13 x i8] c"spirv.module\00"
@.s_spv_umin      = private unnamed_addr constant [18 x i8] c"spirv.AtomicUMin \00"
@.s_spv_cas       = private unnamed_addr constant [93 x i8] c"spirv.AtomicCompareExchange <Device> <AcquireRelease|UniformMemory> <Acquire|UniformMemory> \00"
@.s_spv_cas_q     = private unnamed_addr constant [93 x i8] c"spirv.AtomicCompareExchange \22Device\22 \22AcquireRelease|UniformMemory\22 \22Acquire|UniformMemory\22 \00"
@.s_spv_ptr       = private unnamed_addr constant [14 x i8] c" : !spirv.ptr\00"
@.s_spv_cz_fmt    = private unnamed_addr constant [43 x i8] c"      %%cas_z_%d = spirv.Constant 0 : i32\0A\00"
@.s_spv_cz_arg    = private unnamed_addr constant [13 x i8] c", %%cas_z_%d\00"
@.s_gpu_mod       = private unnamed_addr constant [11 x i8] c"gpu.module\00"
@.s_attrs         = private unnamed_addr constant [11 x i8] c"attributes\00"
@.s_mod_pfx       = private unnamed_addr constant [8 x i8]  c"module \00"
@.s_spv_path      = private unnamed_addr constant [15 x i8] c"%s/%016llx.spv\00"
@.s_spv_m1        = private unnamed_addr constant [20 x i8] c"%s/%016llx.spv.mlir\00"
@.s_spv_m2        = private unnamed_addr constant [25 x i8] c"%s/%016llx.spv.only.mlir\00"
@.s_spv_tmp       = private unnamed_addr constant [19 x i8] c"%s/%016llx.spv.tmp\00"
@.s_vkc_path      = private unnamed_addr constant [19 x i8] c"%s/%016llx.vkcache\00"
@.s_vkc_tmp       = private unnamed_addr constant [23 x i8] c"%s/%016llx.vkcache.tmp\00"
@.s_ptx_path      = private unnamed_addr constant [20 x i8] c"%s/%016llx.ptx.mlir\00"
@.s_roc_m1        = private unnamed_addr constant [22 x i8] c"%s/%016llx.rocdl.mlir\00"
@.s_roc_m2        = private unnamed_addr constant [27 x i8] c"%s/%016llx.rocdl.body.mlir\00"
@.s_roc_s         = private unnamed_addr constant [20 x i8] c"%s/%016llx.amdgcn.s\00"
@.s_cmd_spv1      = private unnamed_addr constant [593 x i8] c"if grep -q 'func.func @' \22%s\22; then \22%s\22 \22%s\22 --pass-pipeline=\22builtin.module(gpu.module(lift-cf-to-scf,canonicalize,cse,inline,symbol-dce,canonicalize,cse))\22 | sed -e 's/func\\.func @/gpu.func @/g' -e 's/) attributes {/) kernel attributes {/g' -e 's/^\\([[:space:]]*\\)return$/\\1gpu.return/g' | \22%s\22 --pass-pipeline=\22builtin.module(gpu.module(map-memref-spirv-storage-class),convert-gpu-to-spirv,spirv.module(spirv-lower-abi-attrs,spirv-update-vce))\22 -o \22%s\22; else \22%s\22 \22%s\22 --pass-pipeline=\22builtin.module(convert-gpu-to-spirv,spirv.module(spirv-lower-abi-attrs,spirv-update-vce))\22 -o \22%s\22; fi\00"
@.s_cmd_spv2      = private unnamed_addr constant [57 x i8] c"\22%s\22 --no-implicit-module --serialize-spirv \22%s\22 -o \22%s\22\00"
@.s_cmd_nvptx     = private unnamed_addr constant [499 x i8] c"if grep -q 'func.func @' \22%s\22; then \22%s\22 \22%s\22 --pass-pipeline=\22builtin.module(gpu.module(lift-cf-to-scf,inline,symbol-dce,canonicalize,cse))\22 | sed -e 's/func\\.func @/gpu.func @/g' -e 's/) attributes {/) kernel attributes {/g' -e 's/^\\([[:space:]]*\\)return$/\\1gpu.return/g' -e 's/, 6>/>/g'; else cat \22%s\22; fi | \22%s\22 --pass-pipeline=\22builtin.module(nvvm-attach-target{chip=sm_80},convert-scf-to-cf,gpu.module(convert-gpu-to-nvvm,reconcile-unrealized-casts),gpu-module-to-binary{format=isa})\22 -o \22%s\22\00"
@.s_cmd_roc1      = private unnamed_addr constant [439 x i8] c"if grep -q 'func.func @' \22%s\22; then \22%s\22 \22%s\22 --pass-pipeline=\22builtin.module(gpu.module(lift-cf-to-scf,inline,symbol-dce,canonicalize,cse))\22 | sed -e 's/func\\.func @/gpu.func @/g' -e 's/) attributes {/) kernel attributes {/g' -e 's/^\\([[:space:]]*\\)return$/\\1gpu.return/g' -e 's/, 6>/, 5>/g'; else cat \22%s\22; fi | \22%s\22 --pass-pipeline=\22builtin.module(convert-scf-to-cf,gpu.module(convert-gpu-to-rocdl,reconcile-unrealized-casts))\22 -o \22%s\22\00"
@.s_cmd_roc2      = private unnamed_addr constant [94 x i8] c"\22%s\22 --no-implicit-module --mlir-to-llvmir \22%s\22 | \22%s\22 -O3 -march=amdgcn -mcpu=gfx90a -o \22%s\22\00"
@.s_app_name      = private unnamed_addr constant [12 x i8] c"IronTLA-GPU\00"
@.s_ext_port_enum = private unnamed_addr constant [31 x i8] c"VK_KHR_portability_enumeration\00"
@.s_ext_port_sub  = private unnamed_addr constant [26 x i8] c"VK_KHR_portability_subset\00"
@.s_ep0           = private unnamed_addr constant [12 x i8] c"init_kernel\00"
@.s_ep1           = private unnamed_addr constant [12 x i8] c"bfs_step_ab\00"
@.s_ep2           = private unnamed_addr constant [16 x i8] c"prepare_next_ab\00"
@.s_ep3           = private unnamed_addr constant [12 x i8] c"bfs_step_ba\00"
@.s_ep4           = private unnamed_addr constant [16 x i8] c"prepare_next_ba\00"
@.s_ep_edges      = private unnamed_addr constant [13 x i8] c"edges_kernel\00"
@.s_flag_be       = private unnamed_addr constant [10 x i8] c"--backend\00"
@.s_flag_be_eq    = private unnamed_addr constant [11 x i8] c"--backend=\00"
@.s_flag_expv     = private unnamed_addr constant [17 x i8] c"--export-visited\00"
@.s_wb_ev         = private unnamed_addr constant [3 x i8]  c"wb\00"
@g_export_vis_path = internal global ptr null, align 8
@g_gpu_dev_idx    = internal global i32 -1, align 4
@g_gpu_ooc        = internal global i32 0, align 4
@.s_flag_dev      = private unnamed_addr constant [9 x i8]  c"--device\00"
@.s_flag_ooc      = private unnamed_addr constant [6 x i8]  c"--ooc\00"
@.s_flag_smt      = private unnamed_addr constant [6 x i8]  c"--smt\00"
@.s_flag_expd     = private unnamed_addr constant [16 x i8] c"--expand-daemon\00"
@.s_smt_entry     = private unnamed_addr constant [10 x i8] c"smt_solve\00"
@.s_smt_log       = private unnamed_addr constant [77 x i8] c"IronTLA GPU SMT (Vulkan/MLIR): %d threads on %s in %.2f ms (witness=%s)\0A\00\00\00\00\00"
@.s_smt_sat       = private unnamed_addr constant [4 x i8]  c"SAT\00"
@.s_smt_none      = private unnamed_addr constant [13 x i8] c"CDCL-handoff\00"
@.s_wb_mode       = private unnamed_addr constant [3 x i8]  c"wb\00"
@.s_be_vulkan     = private unnamed_addr constant [7 x i8]  c"vulkan\00"
@.s_be_nvptx      = private unnamed_addr constant [6 x i8]  c"nvptx\00"
@.s_be_rocdl      = private unnamed_addr constant [6 x i8]  c"rocdl\00"
@.s_be_spirv      = private unnamed_addr constant [6 x i8]  c"spirv\00"

@.s_msg_nvptx     = private unnamed_addr constant [52 x i8] c"Compiled portable MLIR -> NVIDIA NVPTX (sm_80): %s\0A\00"
@.s_msg_rocdl     = private unnamed_addr constant [57 x i8] c"Compiled portable MLIR -> AMD ROCDL/AMDGPU (gfx90a): %s\0A\00"
@.s_msg_spirv     = private unnamed_addr constant [38 x i8] c"Compiled portable MLIR -> SPIR-V: %s\0A\00"
@.s_msg_ok        = private unnamed_addr constant [52 x i8] c"Model checking completed. No error has been found.\0A\00"
@.s_msg_inv       = private unnamed_addr constant [31 x i8] c"Error: Invariant is violated.\0A\00"
@.s_msg_inv_nm    = private unnamed_addr constant [36 x i8] c"Error: Invariant %.*s is violated.\0A\00"
@.s_msg_dl        = private unnamed_addr constant [26 x i8] c"Error: Deadlock reached.\0A\00"
@.s_err_rt        = private unnamed_addr constant [58 x i8] c"Error: Runtime error in GPU kernel (CHOOSE failed).\0A\00\00\00\00\00\00"
@.s_msg_stats     = private unnamed_addr constant [76 x i8] c"%llu states generated, %llu distinct states found, 0 states left on queue.\0A\00"
@.s_msg_depth     = private unnamed_addr constant [53 x i8] c"The depth of the complete state graph search is %u.\0A\00"
@.s_msg_gpu_tm    = private unnamed_addr constant [61 x i8] c"GPU kernel time: %.3f ms (%.2fM states/s) [Vulkan/MLIR: %s]\0A\00"

@.s_err_usage     = private unnamed_addr constant [76 x i8] c"Usage: irontla-gpu-runner <spec.mlir> [--backend vulkan|spirv|nvptx|rocdl]\0A\00"
@.s_err_read      = private unnamed_addr constant [31 x i8] c"Error: cannot read MLIR file.\0A\00"
@.s_err_spv       = private unnamed_addr constant [39 x i8] c"Error: MLIR -> SPIR-V lowering failed\0A\00"
@.s_err_nvptx     = private unnamed_addr constant [36 x i8] c"Error: MLIR NVPTX lowering failed.\0A\00"
@.s_err_rocdl     = private unnamed_addr constant [36 x i8] c"Error: MLIR ROCDL lowering failed.\0A\00"
@.s_err_vk        = private unnamed_addr constant [26 x i8] c"Error: Vulkan API failed\0A\00"
@.s_err_nodev     = private unnamed_addr constant [37 x i8] c"Error: no Vulkan GPU devices found.\0A\00"
@.s_err_ovf       = private unnamed_addr constant [68 x i8] c"[IronTLA] GPU in-VRAM frontier capacity reached; switching to OOC.\0A\00"
@.s_err_zero      = private unnamed_addr constant [83 x i8] c"Error: GPU explored 0 distinct states (Init unsatisfiable or out of slot bounds).\0A\00"
@.s_err_exp       = private unnamed_addr constant [42 x i8] c"Error: failed to export GPU visited set.\0A\00"

; -----------------------------------------------------------------------------
; Helpers
; -----------------------------------------------------------------------------
define internal void @err_msg(ptr %s) {
entry:
  %n = call i64 @g_strlen(ptr %s)
  call i64 @g_write(i32 2, ptr %s, i64 %n)
  ret void
}

define internal double @now_ms() {
entry:
  %us = call i64 @g_time_us()
  %d = uitofp i64 %us to double
  %res = fdiv double %d, 1.000000e+03
  ret double %res
}

define internal i64 @fnv1a_64(ptr %data, i64 %len) {
entry:
  %has = icmp sgt i64 %len, 0
  br i1 %has, label %loop, label %done
loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %loop ]
  %h = phi i64 [ -3750763034362895579, %entry ], [ %nh, %loop ]
  %p = getelementptr inbounds i8, ptr %data, i64 %i
  %b = load i8, ptr %p, align 1
  %b64 = zext i8 %b to i64
  %x = xor i64 %h, %b64
  %nh = mul i64 %x, 1099511628211
  %ni = add i64 %i, 1
  %more = icmp slt i64 %ni, %len
  br i1 %more, label %loop, label %done
done:
  %res = phi i64 [ -3750763034362895579, %entry ], [ %nh, %loop ]
  ret i64 %res
}

define internal ptr @read_entire_file(ptr %path, ptr %out_len) {
entry:
  %f = call ptr @g_fopen(ptr %path, ptr @.s_rb)
  %ok = icmp ne ptr %f, null
  br i1 %ok, label %seek, label %fail
seek:
  %sr = call i32 @g_fseek(ptr %f, i64 0, i32 2)
  %sok = icmp eq i32 %sr, 0
  br i1 %sok, label %tell, label %fail_c
tell:
  %sz = call i64 @g_ftell(ptr %f)
  %sz_ge = icmp sge i64 %sz, 0
  %sz_lt = icmp slt i64 %sz, 9223372036854759424
  %szok = and i1 %sz_ge, %sz_lt
  br i1 %szok, label %alloc, label %fail_c
alloc:
  call void @g_rewind(ptr %f)
  %sz1 = add i64 %sz, 1
  %buf = call ptr @g_malloc(i64 %sz1)
  %bok = icmp ne ptr %buf, null
  br i1 %bok, label %do_read, label %fail_c
do_read:
  %n = call i64 @g_fread(ptr %buf, i64 1, i64 %sz, ptr %f)
  call i32 @g_fclose(ptr %f)
  %np = getelementptr inbounds i8, ptr %buf, i64 %n
  store i8 0, ptr %np, align 1
  store i64 %n, ptr %out_len, align 8
  ret ptr %buf
fail_c:
  call i32 @g_fclose(ptr %f)
  br label %fail
fail:
  store i64 0, ptr %out_len, align 8
  ret ptr null
}

define internal i32 @parse_meta(ptr %src, ptr %m) {
entry:
  %p0 = getelementptr inbounds %GpuMeta, ptr %m, i32 0, i32 0
  %p1 = getelementptr inbounds %GpuMeta, ptr %m, i32 0, i32 1
  %p2 = getelementptr inbounds %GpuMeta, ptr %m, i32 0, i32 2
  %p3 = getelementptr inbounds %GpuMeta, ptr %m, i32 0, i32 3
  %p4 = getelementptr inbounds %GpuMeta, ptr %m, i32 0, i32 4
  %p5 = getelementptr inbounds %GpuMeta, ptr %m, i32 0, i32 5
  %p6 = getelementptr inbounds %GpuMeta, ptr %m, i32 0, i32 6
  %p7 = getelementptr inbounds %GpuMeta, ptr %m, i32 0, i32 7
  store i64 1, ptr %p0, align 8
  store i64 0, ptr %p1, align 8
  store i64 1, ptr %p2, align 8
  store i64 0, ptr %p3, align 8
  store i64 1048576, ptr %p4, align 8
  store i64 1048576, ptr %p5, align 8
  store i64 0, ptr %p6, align 8
  store i64 1, ptr %p7, align 8
  %p8 = getelementptr inbounds %GpuMeta, ptr %m, i32 0, i32 8, i64 0
  store i8 0, ptr %p8, align 1
  %p9 = getelementptr inbounds %GpuMeta, ptr %m, i32 0, i32 9, i64 0
  store i8 0, ptr %p9, align 1
  %p10 = getelementptr inbounds %GpuMeta, ptr %m, i32 0, i32 10
  store i64 0, ptr %p10, align 8

  %hdr = call ptr @g_strstr(ptr %src, ptr @.s_meta)
  %has_hdr = icmp ne ptr %hdr, null
  br i1 %has_hdr, label %copy_line, label %fixup

copy_line:
  %line = alloca [1024 x i8], align 1
  %nl = call ptr @g_strchr(ptr %hdr, i32 10)
  %has_nl = icmp ne ptr %nl, null
  br i1 %has_nl, label %len_nl, label %len_end
len_nl:
  %nl_i = ptrtoint ptr %nl to i64
  %hd_i = ptrtoint ptr %hdr to i64
  %l1 = sub i64 %nl_i, %hd_i
  br label %len_m
len_end:
  %l2 = call i64 @g_strlen(ptr %hdr)
  br label %len_m
len_m:
  %lraw = phi i64 [ %l1, %len_nl ], [ %l2, %len_end ]
  %too = icmp sge i64 %lraw, 1024
  %luse = select i1 %too, i64 1023, i64 %lraw
  call ptr @g_memcpy(ptr %line, ptr %hdr, i64 %luse)
  %endp = getelementptr inbounds i8, ptr %line, i64 %luse
  store i8 0, ptr %endp, align 1

  %t0 = call ptr @g_strtok(ptr %line, ptr @.s_delim)
  br label %tok_loop

tok_loop:
  %tok = phi ptr [ %t0, %len_m ], [ %tn, %tok_next ]
  %tok_ok = icmp ne ptr %tok, null
  br i1 %tok_ok, label %c_nvars, label %fixup

c_nvars:
  %c0 = call i32 @g_strncmp(ptr %tok, ptr @.s_k_nvars, i64 6)
  %m0 = icmp eq i32 %c0, 0
  br i1 %m0, label %s_nvars, label %c_packed
s_nvars:
  %v0p = getelementptr inbounds i8, ptr %tok, i64 6
  %v0 = call i64 @g_atoll(ptr %v0p)
  store i64 %v0, ptr %p0, align 8
  br label %tok_next

c_packed:
  %c1 = call i32 @g_strncmp(ptr %tok, ptr @.s_k_packed, i64 13)
  %m1 = icmp eq i32 %c1, 0
  br i1 %m1, label %s_packed, label %c_initwg
s_packed:
  %v1p = getelementptr inbounds i8, ptr %tok, i64 13
  %v1 = call i64 @g_atoll(ptr %v1p)
  store i64 %v1, ptr %p1, align 8
  br label %tok_next

c_initwg:
  %c2 = call i32 @g_strncmp(ptr %tok, ptr @.s_k_initwg, i64 8)
  %m2 = icmp eq i32 %c2, 0
  br i1 %m2, label %s_initwg, label %c_dedup
s_initwg:
  %v2p = getelementptr inbounds i8, ptr %tok, i64 8
  %v2 = call i64 @g_atoll(ptr %v2p)
  store i64 %v2, ptr %p2, align 8
  br label %tok_next

c_dedup:
  %c3 = call i32 @g_strncmp(ptr %tok, ptr @.s_k_dedup, i64 6)
  %m3 = icmp eq i32 %c3, 0
  br i1 %m3, label %s_dedup, label %c_vis
s_dedup:
  %v3p = getelementptr inbounds i8, ptr %tok, i64 6
  %ch = call i32 @g_strcmp(ptr %v3p, ptr @.s_k_hash)
  %ih = icmp eq i32 %ch, 0
  br i1 %ih, label %s_d1, label %s_d_chk
s_d1:
  store i64 1, ptr %p3, align 8
  br label %tok_next
s_d_chk:
  %cb = call i32 @g_strcmp(ptr %v3p, ptr @.s_k_bitset)
  %ib = icmp eq i32 %cb, 0
  br i1 %ib, label %s_d0, label %s_dn
s_d0:
  store i64 0, ptr %p3, align 8
  br label %tok_next
s_dn:
  %v3 = call i64 @g_atoll(ptr %v3p)
  store i64 %v3, ptr %p3, align 8
  br label %tok_next

c_vis:
  %c_ss = call i32 @g_strncmp(ptr %tok, ptr @.s_k_sstep, i64 12)
  %m_ss = icmp eq i32 %c_ss, 0
  br i1 %m_ss, label %s_sstep, label %c_vis_real
s_sstep:
  %vssp = getelementptr inbounds i8, ptr %tok, i64 12
  %vss = call i64 @g_atoll(ptr %vssp)
  store i64 %vss, ptr %p10, align 8
  br label %tok_next
c_vis_real:
  %c4 = call i32 @g_strncmp(ptr %tok, ptr @.s_k_vis, i64 14)
  %m4 = icmp eq i32 %c4, 0
  br i1 %m4, label %s_vis, label %c_maxf
s_vis:
  %v4p = getelementptr inbounds i8, ptr %tok, i64 14
  %v4 = call i64 @g_atoll(ptr %v4p)
  store i64 %v4, ptr %p4, align 8
  br label %tok_next

c_maxf:
  %c5 = call i32 @g_strncmp(ptr %tok, ptr @.s_k_maxf, i64 13)
  %m5 = icmp eq i32 %c5, 0
  br i1 %m5, label %s_maxf, label %c_inv
s_maxf:
  %v5p = getelementptr inbounds i8, ptr %tok, i64 13
  %v5 = call i64 @g_atoll(ptr %v5p)
  store i64 %v5, ptr %p5, align 8
  br label %tok_next

c_inv:
  %c6 = call i32 @g_strncmp(ptr %tok, ptr @.s_k_inv, i64 8)
  %m6 = icmp eq i32 %c6, 0
  br i1 %m6, label %s_inv, label %c_dl
s_inv:
  %v6p = getelementptr inbounds i8, ptr %tok, i64 8
  %v6 = call i64 @g_atoll(ptr %v6p)
  store i64 %v6, ptr %p6, align 8
  br label %tok_next

c_dl:
  %c7 = call i32 @g_strncmp(ptr %tok, ptr @.s_k_dl, i64 15)
  %m7 = icmp eq i32 %c7, 0
  br i1 %m7, label %s_dl, label %c_vnames
s_dl:
  %v7p = getelementptr inbounds i8, ptr %tok, i64 15
  %v7 = call i64 @g_atoll(ptr %v7p)
  store i64 %v7, ptr %p7, align 8
  br label %tok_next

c_vnames:
  %c8 = call i32 @g_strncmp(ptr %tok, ptr @.s_k_vnames, i64 10)
  %m8 = icmp eq i32 %c8, 0
  br i1 %m8, label %s_vnames, label %c_inames
s_vnames:
  %v8p = getelementptr inbounds i8, ptr %tok, i64 10
  %v8len0 = call i64 @g_strlen(ptr %v8p)
  %v8too = icmp sge i64 %v8len0, 2048
  %v8len = select i1 %v8too, i64 2047, i64 %v8len0
  call ptr @g_memcpy(ptr %p8, ptr %v8p, i64 %v8len)
  %v8end = getelementptr inbounds i8, ptr %p8, i64 %v8len
  store i8 0, ptr %v8end, align 1
  br label %tok_next

c_inames:
  %c9 = call i32 @g_strncmp(ptr %tok, ptr @.s_k_inames, i64 10)
  %m9 = icmp eq i32 %c9, 0
  br i1 %m9, label %s_inames, label %tok_next
s_inames:
  %v9p = getelementptr inbounds i8, ptr %tok, i64 10
  %v9len0 = call i64 @g_strlen(ptr %v9p)
  %v9too = icmp sge i64 %v9len0, 512
  %v9len = select i1 %v9too, i64 511, i64 %v9len0
  call ptr @g_memcpy(ptr %p9, ptr %v9p, i64 %v9len)
  %v9end = getelementptr inbounds i8, ptr %p9, i64 %v9len
  store i8 0, ptr %v9end, align 1
  br label %tok_next

tok_next:
  %tn = call ptr @g_strtok(ptr null, ptr @.s_delim)
  br label %tok_loop

fixup:
  %nv = load i64, ptr %p0, align 8
  %nv_ok = icmp sge i64 %nv, 1
  %nv_f = select i1 %nv_ok, i64 %nv, i64 1
  store i64 %nv_f, ptr %p0, align 8

  %pw = load i64, ptr %p1, align 8
  %pw_ok = icmp sgt i64 %pw, 0
  %pw_f = select i1 %pw_ok, i64 %pw, i64 %nv_f
  store i64 %pw_f, ptr %p1, align 8

  %iw = load i64, ptr %p2, align 8
  %iw_ok = icmp sge i64 %iw, 1
  %iw_f = select i1 %iw_ok, i64 %iw, i64 1
  store i64 %iw_f, ptr %p2, align 8

  %vw = load i64, ptr %p4, align 8
  %vw_ok = icmp sge i64 %vw, 64
  %vw_f = select i1 %vw_ok, i64 %vw, i64 64
  store i64 %vw_f, ptr %p4, align 8

  %mf = load i64, ptr %p5, align 8
  %mf_ok = icmp sge i64 %mf, 64
  %mf_f = select i1 %mf_ok, i64 %mf, i64 64
  store i64 %mf_f, ptr %p5, align 8
  ret i32 0
}

define internal ptr @find_tool(ptr %name, ptr %buf, i64 %bsz) {
entry:
  call void @gf_fmt_s_s(ptr %buf, i64 %bsz, ptr @.s_pfx_hb, ptr %name)
  %a1 = call i32 @g_access(ptr %buf, i32 1)
  %ok1 = icmp eq i32 %a1, 0
  br i1 %ok1, label %ret_buf, label %try2
try2:
  call void @gf_fmt_s_s(ptr %buf, i64 %bsz, ptr @.s_pfx_ul, ptr %name)
  %a2 = call i32 @g_access(ptr %buf, i32 1)
  %ok2 = icmp eq i32 %a2, 0
  br i1 %ok2, label %ret_buf, label %try3
try3:
  call void @gf_fmt_s_s(ptr %buf, i64 %bsz, ptr @.s_pfx_empty, ptr %name)
  br label %ret_buf
ret_buf:
  ret ptr %buf
}

; Extract brace-balanced `spirv.module ... { ... }` block
define internal i32 @extract_spirv_module(ptr %in_path, ptr %out_path) {
entry:
  %len_p = alloca i64, align 8
  %buf = call ptr @read_entire_file(ptr %in_path, ptr %len_p)
  %bok = icmp ne ptr %buf, null
  br i1 %bok, label %find_s, label %fail
find_s:
  %s = call ptr @g_strstr(ptr %buf, ptr @.s_spirv_mod)
  %sok = icmp ne ptr %s, null
  br i1 %sok, label %find_o, label %fail_f
find_o:
  %o = call ptr @g_strchr(ptr %s, i32 123)
  %ook = icmp ne ptr %o, null
  br i1 %ook, label %scan, label %fail_f
scan:
  %p = phi ptr [ %o, %find_o ], [ %pn, %scan_cont ]
  %d = phi i32 [ 0, %find_o ], [ %dn, %scan_cont ]
  %c = load i8, ptr %p, align 1
  %cz = icmp eq i8 %c, 0
  br i1 %cz, label %fail_f, label %chk_b
chk_b:
  %is_o = icmp eq i8 %c, 123
  %is_c = icmp eq i8 %c, 125
  %d1 = add i32 %d, 1
  %d2 = sub i32 %d, 1
  %dt = select i1 %is_o, i32 %d1, i32 %d
  %dn = select i1 %is_c, i32 %d2, i32 %dt
  %z0 = icmp eq i32 %dn, 0
  %hit = and i1 %is_c, %z0
  %pn = getelementptr inbounds i8, ptr %p, i64 1
  br i1 %hit, label %write_out, label %scan_cont
scan_cont:
  br label %scan
write_out:
  %f = call ptr @g_fopen(ptr %out_path, ptr @.s_wb)
  %fok = icmp ne ptr %f, null
  br i1 %fok, label %do_w, label %fail_f
do_w:
  ; Write spirv.module block, rewriting spirv.AtomicUMin -> spirv.AtomicCompareExchange(..., 0) for dedup=1 CAS hash table
  store i8 0, ptr %pn, align 1
  br label %rw_loop
rw_loop:
  %rw_cur = phi ptr [ %s, %do_w ], [ %rw_next, %rw_hit ]
  %rw_id  = phi i32 [ 0, %do_w ], [ %rw_nid, %rw_hit ]
  %rw_pos = call ptr @g_strstr(ptr %rw_cur, ptr @.s_spv_umin)
  %rw_has = icmp ne ptr %rw_pos, null
  br i1 %rw_has, label %rw_find_ls, label %rw_tail
rw_find_ls:
  br label %rw_ls_l
rw_ls_l:
  %ls_p = phi ptr [ %rw_pos, %rw_find_ls ], [ %ls_prev, %rw_ls_back ]
  %ls_at_s = icmp ule ptr %ls_p, %rw_cur
  br i1 %ls_at_s, label %rw_ls_done, label %rw_ls_chk
rw_ls_chk:
  %ls_prev = getelementptr inbounds i8, ptr %ls_p, i64 -1
  %ls_ch = load i8, ptr %ls_prev, align 1
  %ls_nl = icmp eq i8 %ls_ch, 10
  br i1 %ls_nl, label %rw_ls_done, label %rw_ls_back
rw_ls_back:
  br label %rw_ls_l
rw_ls_done:
  %rw_attr = getelementptr inbounds i8, ptr %rw_pos, i64 17
  %rw_ac = load i8, ptr %rw_attr, align 1
  %rw_is_q = icmp eq i8 %rw_ac, 34
  %rw_cas_str = select i1 %rw_is_q, ptr @.s_spv_cas_q, ptr @.s_spv_cas
  %rw_after = call ptr @g_strchr(ptr %rw_attr, i32 37)
  %rw_aok = icmp ne ptr %rw_after, null
  br i1 %rw_aok, label %rw_find_col, label %rw_tail
rw_find_col:
  %rw_col = call ptr @g_strstr(ptr %rw_after, ptr @.s_spv_ptr)
  %rw_cok = icmp ne ptr %rw_col, null
  br i1 %rw_cok, label %rw_hit, label %rw_tail
rw_hit:
  %len1 = sub i64 0, 0
  %ls_i = ptrtoint ptr %ls_p to i64
  %cur_i = ptrtoint ptr %rw_cur to i64
  %pos_i = ptrtoint ptr %rw_pos to i64
  %aft_i = ptrtoint ptr %rw_after to i64
  %col_i = ptrtoint ptr %rw_col to i64
  %pre_len = sub i64 %ls_i, %cur_i
  %ind_len = sub i64 %pos_i, %ls_i
  %arg_len = sub i64 %col_i, %aft_i
  call i64 @g_fwrite(ptr %rw_cur, i64 1, i64 %pre_len, ptr %f)
  call void @gf_fprint_cas_z(ptr %f, i32 %rw_id, i32 0)
  call i64 @g_fwrite(ptr %ls_p, i64 1, i64 %ind_len, ptr %f)
  call i64 @g_fwrite(ptr %rw_cas_str, i64 1, i64 92, ptr %f)
  call i64 @g_fwrite(ptr %rw_after, i64 1, i64 %arg_len, ptr %f)
  call void @gf_fprint_cas_z(ptr %f, i32 %rw_id, i32 1)
  %rw_next = getelementptr inbounds i8, ptr %rw_col, i64 0
  %rw_nid = add i32 %rw_id, 1
  br label %rw_loop
rw_tail:
  %ei = ptrtoint ptr %pn to i64
  %ti = ptrtoint ptr %rw_cur to i64
  %tlen = sub i64 %ei, %ti
  call i64 @g_fwrite(ptr %rw_cur, i64 1, i64 %tlen, ptr %f)
  call i32 @g_fputc(i32 10, ptr %f)
  call i32 @g_fclose(ptr %f)
  call void @g_free(ptr %buf)
  ret i32 0
fail_f:
  call void @g_free(ptr %buf)
  br label %fail
fail:
  ret i32 -1
}

; Extract `gpu.module @irontla_gpu [attributes {...}] { ... }` wrapped as `module { ... }`
define internal i32 @extract_rocdl_module(ptr %in_path, ptr %out_path) {
entry:
  %len_p = alloca i64, align 8
  %buf = call ptr @read_entire_file(ptr %in_path, ptr %len_p)
  %bok = icmp ne ptr %buf, null
  br i1 %bok, label %find_s, label %fail
find_s:
  %s = call ptr @g_strstr(ptr %buf, ptr @.s_gpu_mod)
  %sok = icmp ne ptr %s, null
  br i1 %sok, label %find_o, label %fail_f
find_o:
  %o0 = call ptr @g_strchr(ptr %s, i32 123)
  %ook = icmp ne ptr %o0, null
  br i1 %ook, label %chk_attr, label %fail_f
chk_attr:
  %at = call ptr @g_strstr(ptr %s, ptr @.s_attrs)
  %has_at = icmp ne ptr %at, null
  %at_i = ptrtoint ptr %at to i64
  %o0_i = ptrtoint ptr %o0 to i64
  %at_lt = icmp ult i64 %at_i, %o0_i
  %skip_at = and i1 %has_at, %at_lt
  br i1 %skip_at, label %skip_loop, label %have_open
skip_loop:
  %ap = phi ptr [ %o0, %chk_attr ], [ %apn, %skip_cont ]
  %ad = phi i32 [ 0, %chk_attr ], [ %adn, %skip_cont ]
  %ac = load i8, ptr %ap, align 1
  %az = icmp eq i8 %ac, 0
  br i1 %az, label %fail_f, label %skip_b
skip_b:
  %ao = icmp eq i8 %ac, 123
  %acl = icmp eq i8 %ac, 125
  %ad1 = add i32 %ad, 1
  %ad2 = sub i32 %ad, 1
  %adt = select i1 %ao, i32 %ad1, i32 %ad
  %adn = select i1 %acl, i32 %ad2, i32 %adt
  %az0 = icmp eq i32 %adn, 0
  %ahit = and i1 %acl, %az0
  %apn = getelementptr inbounds i8, ptr %ap, i64 1
  br i1 %ahit, label %find_o2, label %skip_cont
skip_cont:
  br label %skip_loop
find_o2:
  %o1 = call ptr @g_strchr(ptr %apn, i32 123)
  %o1ok = icmp ne ptr %o1, null
  br i1 %o1ok, label %have_open, label %fail_f
have_open:
  %open = phi ptr [ %o0, %chk_attr ], [ %o1, %find_o2 ]
  br label %scan
scan:
  %p = phi ptr [ %open, %have_open ], [ %pn, %scan_cont ]
  %d = phi i32 [ 0, %have_open ], [ %dn, %scan_cont ]
  %c = load i8, ptr %p, align 1
  %cz = icmp eq i8 %c, 0
  br i1 %cz, label %fail_f, label %chk_b
chk_b:
  %is_o = icmp eq i8 %c, 123
  %is_c = icmp eq i8 %c, 125
  %d1 = add i32 %d, 1
  %d2 = sub i32 %d, 1
  %dt = select i1 %is_o, i32 %d1, i32 %d
  %dn = select i1 %is_c, i32 %d2, i32 %dt
  %z0 = icmp eq i32 %dn, 0
  %hit = and i1 %is_c, %z0
  %pn = getelementptr inbounds i8, ptr %p, i64 1
  br i1 %hit, label %write_out, label %scan_cont
scan_cont:
  br label %scan
write_out:
  %f = call ptr @g_fopen(ptr %out_path, ptr @.s_wb)
  %fok = icmp ne ptr %f, null
  br i1 %fok, label %do_w, label %fail_f
do_w:
  call i32 @g_fputs(ptr @.s_mod_pfx, ptr %f)
  %ei = ptrtoint ptr %pn to i64
  %oi = ptrtoint ptr %open to i64
  %wlen = sub i64 %ei, %oi
  call i64 @g_fwrite(ptr %open, i64 1, i64 %wlen, ptr %f)
  call i32 @g_fputc(i32 10, ptr %f)
  call i32 @g_fclose(ptr %f)
  call void @g_free(ptr %buf)
  ret i32 0
fail_f:
  call void @g_free(ptr %buf)
  br label %fail
fail:
  ret i32 -1
}

define internal i32 @compile_mlir_to_spv(ptr %mlir_path, i64 %hash, ptr %spv_path, i64 %spv_sz) {
entry:
  %cdir = call ptr @g_cache_dir()
  call i32 @g_mkdir(ptr %cdir, i16 493)
  call void @gf_fmt_cache_hex(ptr %spv_path, i64 %spv_sz, ptr %cdir, i64 %hash, ptr @.s_ext_spv)
  %hit = call i32 @g_access(ptr %spv_path, i32 4)
  %is_hit = icmp eq i32 %hit, 0
  br i1 %is_hit, label %ret_ok, label %compile
compile:
  %mopt = alloca [256 x i8], align 1
  %mtr  = alloca [256 x i8], align 1
  %m1   = alloca [512 x i8], align 1
  %m2   = alloca [512 x i8], align 1
  %tmp  = alloca [512 x i8], align 1
  %cmd  = alloca [2048 x i8], align 1
  %spv_nonce = call i64 @gr_next_nonce(ptr %m1)
  call ptr @find_tool(ptr @.s_mlir_opt, ptr %mopt, i64 256)
  call ptr @find_tool(ptr @.s_mlir_tr, ptr %mtr, i64 256)
  call void @gf_fmt_cache_hex_nonce(ptr %m1, i64 512, ptr %cdir, i64 %hash, i64 %spv_nonce, ptr @.s_ext_spv_m1)
  call void @gf_fmt_cache_hex_nonce(ptr %m2, i64 512, ptr %cdir, i64 %hash, i64 %spv_nonce, ptr @.s_ext_spv_m2)
  call void @gf_fmt_cache_hex_nonce(ptr %tmp, i64 512, ptr %cdir, i64 %hash, i64 %spv_nonce, ptr @.s_ext_spv_tmp)
  call void @gf_fmt_cmd_spv1(ptr %cmd, i64 2048, ptr %mlir_path, ptr %mopt, ptr %m1)
  %r1 = call i32 @g_system(ptr %cmd)
  %ok1 = icmp eq i32 %r1, 0
  br i1 %ok1, label %ext, label %fail
ext:
  %r2 = call i32 @extract_spirv_module(ptr %m1, ptr %m2)
  %ok2 = icmp eq i32 %r2, 0
  br i1 %ok2, label %ser, label %fail
ser:
  call void @gf_fmt_cmd_spv2(ptr %cmd, i64 2048, ptr %mtr, ptr %m2, ptr %tmp)
  %r3 = call i32 @g_system(ptr %cmd)
  %ok3 = icmp eq i32 %r3, 0
  br i1 %ok3, label %fin, label %fail
fin:
  call i32 @g_rename(ptr %tmp, ptr %spv_path)
  call i32 @g_unlink(ptr %m1)
  call i32 @g_unlink(ptr %m2)
  call i32 @g_unlink(ptr %tmp)
  br label %ret_ok
ret_ok:
  ret i32 0
fail:
  call i32 @g_unlink(ptr %m1)
  call i32 @g_unlink(ptr %m2)
  call i32 @g_unlink(ptr %tmp)
  call void @err_msg(ptr @.s_err_spv)
  ret i32 -1
}

define internal i32 @compile_nvptx_backend(ptr %mlir_path, i64 %hash) {
entry:
  %cdir = call ptr @g_cache_dir()
  call i32 @g_mkdir(ptr %cdir, i16 493)
  %mopt = alloca [256 x i8], align 1
  %out  = alloca [512 x i8], align 1
  %cmd  = alloca [2048 x i8], align 1
  call ptr @find_tool(ptr @.s_mlir_opt, ptr %mopt, i64 256)
  call void @gf_fmt_cache_hex(ptr %out, i64 512, ptr %cdir, i64 %hash, ptr @.s_ext_ptx)
  call void @gf_fmt_cmd_nvptx(ptr %cmd, i64 2048, ptr %mlir_path, ptr %mopt, ptr %out)
  %r = call i32 @g_system(ptr %cmd)
  %ok = icmp eq i32 %r, 0
  br i1 %ok, label %done, label %fail
done:
  call void @gf_print_labeled_path(ptr @.s_pfx_nvptx, ptr %out)
  ret i32 0
fail:
  call void @err_msg(ptr @.s_err_nvptx)
  ret i32 1
}

define internal i32 @compile_rocdl_backend(ptr %mlir_path, i64 %hash) {
entry:
  %cdir = call ptr @g_cache_dir()
  call i32 @g_mkdir(ptr %cdir, i16 493)
  %mopt = alloca [256 x i8], align 1
  %mtr  = alloca [256 x i8], align 1
  %llc  = alloca [256 x i8], align 1
  %r1   = alloca [512 x i8], align 1
  %r2   = alloca [512 x i8], align 1
  %outs = alloca [512 x i8], align 1
  %cmd  = alloca [2048 x i8], align 1
  %roc_nonce = call i64 @gr_next_nonce(ptr %r1)
  call ptr @find_tool(ptr @.s_mlir_opt, ptr %mopt, i64 256)
  call ptr @find_tool(ptr @.s_mlir_tr, ptr %mtr, i64 256)
  call ptr @find_tool(ptr @.s_llc, ptr %llc, i64 256)
  call void @gf_fmt_cache_hex_nonce(ptr %r1, i64 512, ptr %cdir, i64 %hash, i64 %roc_nonce, ptr @.s_ext_roc_m1)
  call void @gf_fmt_cache_hex_nonce(ptr %r2, i64 512, ptr %cdir, i64 %hash, i64 %roc_nonce, ptr @.s_ext_roc_m2)
  call void @gf_fmt_cache_hex(ptr %outs, i64 512, ptr %cdir, i64 %hash, ptr @.s_ext_roc_s)
  call void @gf_fmt_cmd_roc1(ptr %cmd, i64 2048, ptr %mlir_path, ptr %mopt, ptr %r1)
  %c1 = call i32 @g_system(ptr %cmd)
  %ok1 = icmp eq i32 %c1, 0
  br i1 %ok1, label %ext, label %fail
ext:
  %c2 = call i32 @extract_rocdl_module(ptr %r1, ptr %r2)
  %ok2 = icmp eq i32 %c2, 0
  br i1 %ok2, label %gen, label %fail
gen:
  call void @gf_fmt_cmd_roc2(ptr %cmd, i64 2048, ptr %mtr, ptr %r2, ptr %llc, ptr %outs)
  %c3 = call i32 @g_system(ptr %cmd)
  %ok3 = icmp eq i32 %c3, 0
  br i1 %ok3, label %done, label %fail
done:
  call i32 @g_unlink(ptr %r1)
  call i32 @g_unlink(ptr %r2)
  call void @gf_print_labeled_path(ptr @.s_pfx_rocdl, ptr %outs)
  ret i32 0
fail:
  call void @err_msg(ptr @.s_err_rocdl)
  ret i32 1
}

; -----------------------------------------------------------------------------
; Vulkan 1.1+ Memory & Compute Helpers
; -----------------------------------------------------------------------------
define internal i32 @find_mem_type(ptr %mp, i32 %bits, i32 %want) {
entry:
  %cnt_p = getelementptr inbounds %VkPhysicalDeviceMemoryProperties, ptr %mp, i32 0, i32 0
  %cnt = load i32, ptr %cnt_p, align 4
  %has = icmp ugt i32 %cnt, 0
  br i1 %has, label %loop, label %none
loop:
  %i = phi i32 [ 0, %entry ], [ %ni, %next ]
  %bit = shl i32 1, %i
  %has_b = and i32 %bits, %bit
  %b_ok = icmp ne i32 %has_b, 0
  br i1 %b_ok, label %chk_f, label %next
chk_f:
  %i64 = zext i32 %i to i64
  %fp = getelementptr inbounds %VkPhysicalDeviceMemoryProperties, ptr %mp, i32 0, i32 1, i64 %i64, i32 0
  %fl = load i32, ptr %fp, align 4
  %m = and i32 %fl, %want
  %ok = icmp eq i32 %m, %want
  br i1 %ok, label %found, label %next
found:
  ret i32 %i
next:
  %ni = add i32 %i, 1
  %more = icmp ult i32 %ni, %cnt
  br i1 %more, label %loop, label %none
none:
  ret i32 -1
}

define internal i32 @create_buf(ptr %dev, ptr %mp, i64 %sz, i32 %usage, i32 %host_vis, ptr %out) {
entry:
  call ptr @g_memset(ptr %out, i32 0, i64 32)
  %p_sz = getelementptr inbounds %GpuBuf, ptr %out, i32 0, i32 2
  store i64 %sz, ptr %p_sz, align 8
  %bci = alloca %VkBufferCreateInfo, align 8
  call ptr @g_memset(ptr %bci, i32 0, i64 56)
  %b_st = getelementptr inbounds %VkBufferCreateInfo, ptr %bci, i32 0, i32 0
  %b_sz = getelementptr inbounds %VkBufferCreateInfo, ptr %bci, i32 0, i32 4
  %b_us = getelementptr inbounds %VkBufferCreateInfo, ptr %bci, i32 0, i32 5
  store i32 12, ptr %b_st, align 4       ; VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO
  store i64 %sz, ptr %b_sz, align 8
  store i32 %usage, ptr %b_us, align 4
  %p_buf = getelementptr inbounds %GpuBuf, ptr %out, i32 0, i32 0
  %r0 = call i32 @vkCreateBuffer(ptr %dev, ptr %bci, ptr null, ptr %p_buf)
  %ok0 = icmp eq i32 %r0, 0
  br i1 %ok0, label %req, label %fail
req:
  %buf = load ptr, ptr %p_buf, align 8
  %mr = alloca %VkMemoryRequirements, align 8
  call void @vkGetBufferMemoryRequirements(ptr %dev, ptr %buf, ptr %mr)
  %mr_sz_p = getelementptr inbounds %VkMemoryRequirements, ptr %mr, i32 0, i32 0
  %mr_bt_p = getelementptr inbounds %VkMemoryRequirements, ptr %mr, i32 0, i32 2
  %mr_sz = load i64, ptr %mr_sz_p, align 8
  %mr_bt = load i32, ptr %mr_bt_p, align 4
  %hv = icmp ne i32 %host_vis, 0
  br i1 %hv, label %mt_hv, label %mt_dl
mt_hv:
  %m1 = call i32 @find_mem_type(ptr %mp, i32 %mr_bt, i32 7) ; DEVICE_LOCAL|HOST_VISIBLE|HOST_COHERENT
  %ok1 = icmp ne i32 %m1, -1
  br i1 %ok1, label %mt_done, label %mt_hv2
mt_hv2:
  %m2 = call i32 @find_mem_type(ptr %mp, i32 %mr_bt, i32 6) ; HOST_VISIBLE|HOST_COHERENT
  br label %mt_done
mt_dl:
  %m3 = call i32 @find_mem_type(ptr %mp, i32 %mr_bt, i32 1) ; DEVICE_LOCAL
  %ok3 = icmp ne i32 %m3, -1
  br i1 %ok3, label %mt_done, label %mt_dl2
mt_dl2:
  %m4 = call i32 @find_mem_type(ptr %mp, i32 %mr_bt, i32 2) ; HOST_VISIBLE
  br label %mt_done
mt_done:
  %mt = phi i32 [ %m1, %mt_hv ], [ %m2, %mt_hv2 ], [ %m3, %mt_dl ], [ %m4, %mt_dl2 ]
  %mt_ok = icmp ne i32 %mt, -1
  br i1 %mt_ok, label %alloc, label %fail
alloc:
  %mai = alloca %VkMemoryAllocateInfo, align 8
  call ptr @g_memset(ptr %mai, i32 0, i64 32)
  %a_st = getelementptr inbounds %VkMemoryAllocateInfo, ptr %mai, i32 0, i32 0
  %a_sz = getelementptr inbounds %VkMemoryAllocateInfo, ptr %mai, i32 0, i32 2
  %a_mt = getelementptr inbounds %VkMemoryAllocateInfo, ptr %mai, i32 0, i32 3
  store i32 5, ptr %a_st, align 4        ; VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO
  store i64 %mr_sz, ptr %a_sz, align 8
  store i32 %mt, ptr %a_mt, align 4
  %p_mem = getelementptr inbounds %GpuBuf, ptr %out, i32 0, i32 1
  %r1 = call i32 @vkAllocateMemory(ptr %dev, ptr %mai, ptr null, ptr %p_mem)
  %ok_a = icmp eq i32 %r1, 0
  br i1 %ok_a, label %bind, label %fail
bind:
  %mem = load ptr, ptr %p_mem, align 8
  %r2 = call i32 @vkBindBufferMemory(ptr %dev, ptr %buf, ptr %mem, i64 0)
  %ok_b = icmp eq i32 %r2, 0
  br i1 %ok_b, label %chk_map, label %fail
chk_map:
  br i1 %hv, label %do_map, label %ret_ok
do_map:
  %p_map = getelementptr inbounds %GpuBuf, ptr %out, i32 0, i32 3
  %r3 = call i32 @vkMapMemory(ptr %dev, ptr %mem, i64 0, i64 %sz, i32 0, ptr %p_map)
  %ok_m = icmp eq i32 %r3, 0
  br i1 %ok_m, label %ret_ok, label %fail
ret_ok:
  ret i32 0
fail:
  call void @err_msg(ptr @.s_err_vk)
  ret i32 1
}

define internal void @destroy_buf(ptr %dev, ptr %b) {
entry:
  %p_buf = getelementptr inbounds %GpuBuf, ptr %b, i32 0, i32 0
  %p_mem = getelementptr inbounds %GpuBuf, ptr %b, i32 0, i32 1
  %p_map = getelementptr inbounds %GpuBuf, ptr %b, i32 0, i32 3
  %buf = load ptr, ptr %p_buf, align 8
  %mem = load ptr, ptr %p_mem, align 8
  %map = load ptr, ptr %p_map, align 8
  %hm = icmp ne ptr %map, null
  br i1 %hm, label %u_map, label %c_buf
u_map:
  call void @vkUnmapMemory(ptr %dev, ptr %mem)
  br label %c_buf
c_buf:
  %hb = icmp ne ptr %buf, null
  br i1 %hb, label %d_buf, label %c_mem
d_buf:
  call void @vkDestroyBuffer(ptr %dev, ptr %buf, ptr null)
  br label %c_mem
c_mem:
  %hmem = icmp ne ptr %mem, null
  br i1 %hmem, label %d_mem, label %done
d_mem:
  call void @vkFreeMemory(ptr %dev, ptr %mem, ptr null)
  br label %done
done:
  ret void
}

define internal void @cmd_compute_barrier(ptr %cb) {
entry:
  %mb = alloca %VkMemoryBarrier, align 8
  %p0 = getelementptr inbounds %VkMemoryBarrier, ptr %mb, i32 0, i32 0
  %p1 = getelementptr inbounds %VkMemoryBarrier, ptr %mb, i32 0, i32 1
  %p2 = getelementptr inbounds %VkMemoryBarrier, ptr %mb, i32 0, i32 2
  %p3 = getelementptr inbounds %VkMemoryBarrier, ptr %mb, i32 0, i32 3
  store i32 46, ptr %p0, align 4         ; VK_STRUCTURE_TYPE_MEMORY_BARRIER
  store ptr null, ptr %p1, align 8
  store i32 4160, ptr %p2, align 4       ; SHADER_WRITE | TRANSFER_WRITE (0x40 | 0x1000)
  store i32 97, ptr %p3, align 4         ; INDIRECT_READ | SHADER_READ | SHADER_WRITE (0x1 | 0x20 | 0x40)
  call void @vkCmdPipelineBarrier(ptr %cb, i32 6144, i32 2176, i32 0, i32 1, ptr %mb, i32 0, ptr null, i32 0, ptr null)
  ret void
}

; -----------------------------------------------------------------------------
; Main Vulkan 1.1+ / MoltenVK Batched vkCmdDispatchIndirect BFS Runner
; -----------------------------------------------------------------------------
; Auto-adaptive Vulkan physical device picker:
;  - If --device <idx> was set (0 <= idx < dcnt), return pdevs[idx].
;  - Otherwise prefer the first discrete GPU (VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU = 2),
;    falling back to pdevs[0] (e.g. Apple Silicon unified Metal GPU).
define internal ptr @select_vk_pdev(ptr %pdevs, i32 %dcnt) {
entry:
  %req = load i32, ptr @g_gpu_dev_idx, align 4
  %has_req = icmp sge i32 %req, 0
  %in_rng = icmp slt i32 %req, %dcnt
  %use_req = and i1 %has_req, %in_rng
  br i1 %use_req, label %ret_req, label %scan_init
ret_req:
  %r64 = sext i32 %req to i64
  %rp = getelementptr inbounds ptr, ptr %pdevs, i64 %r64
  %rv = load ptr, ptr %rp, align 8
  ret ptr %rv
scan_init:
  %props = alloca %VkPhysicalDeviceProperties, align 8
  br label %sloop
sloop:
  %si = phi i32 [ 0, %scan_init ], [ %si1, %snext ]
  %sdone = icmp sge i32 %si, %dcnt
  br i1 %sdone, label %ret_fb, label %sbody
sbody:
  %si64 = sext i32 %si to i64
  %sp = getelementptr inbounds ptr, ptr %pdevs, i64 %si64
  %dev = load ptr, ptr %sp, align 8
  call void @vkGetPhysicalDeviceProperties(ptr %dev, ptr %props)
  %dtp = getelementptr inbounds %VkPhysicalDeviceProperties, ptr %props, i32 0, i32 4
  %dt = load i32, ptr %dtp, align 4
  %is_disc = icmp eq i32 %dt, 2
  br i1 %is_disc, label %ret_disc, label %snext
ret_disc:
  ret ptr %dev
snext:
  %si1 = add i32 %si, 1
  br label %sloop
ret_fb:
  %fb = load ptr, ptr %pdevs, align 8
  ret ptr %fb
}

define internal i32 @run_vulkan(ptr %spv_path, i64 %hash, ptr %meta) {
entry:
  %spv_len_p = alloca i64, align 8
  %spv_bytes = call ptr @read_entire_file(ptr %spv_path, ptr %spv_len_p)
  %spv_len = load i64, ptr %spv_len_p, align 8
  %sb_ok = icmp ne ptr %spv_bytes, null
  %sl_ok = icmp sge i64 %spv_len, 20
  %ok_spv = and i1 %sb_ok, %sl_ok
  br i1 %ok_spv, label %chk_port, label %fail_spv

fail_spv:
  call void @g_free(ptr %spv_bytes)
  call void @err_msg(ptr @.s_err_spv)
  ret i32 1

chk_port:
  ; Check VK_KHR_portability_enumeration (required on macOS MoltenVK)
  %ecnt_p = alloca i32, align 4
  store i32 0, ptr %ecnt_p, align 4
  call i32 @vkEnumerateInstanceExtensionProperties(ptr null, ptr %ecnt_p, ptr null)
  %ecnt = load i32, ptr %ecnt_p, align 4
  %ecnt_nz = icmp ugt i32 %ecnt, 0
  %ecnt_u = select i1 %ecnt_nz, i32 %ecnt, i32 1
  %ecnt64 = zext i32 %ecnt_u to i64
  %exts = call ptr @g_calloc(i64 %ecnt64, i64 260)
  call i32 @vkEnumerateInstanceExtensionProperties(ptr null, ptr %ecnt_p, ptr %exts)
  %ecnt2 = load i32, ptr %ecnt_p, align 4
  %has_e = icmp ugt i32 %ecnt2, 0
  br i1 %has_e, label %pe_loop, label %pe_done

pe_loop:
  %pei = phi i32 [ 0, %chk_port ], [ %pei_n, %pe_next ]
  %peh = phi i32 [ 0, %chk_port ], [ %peh_n, %pe_next ]
  %pei64 = zext i32 %pei to i64
  %ep_name = getelementptr inbounds %VkExtensionProperties, ptr %exts, i64 %pei64, i32 0, i64 0
  %ecmp = call i32 @g_strcmp(ptr %ep_name, ptr @.s_ext_port_enum)
  %ehit = icmp eq i32 %ecmp, 0
  %peh_n = select i1 %ehit, i32 1, i32 %peh
  br label %pe_next
pe_next:
  %pei_n = add i32 %pei, 1
  %pemore = icmp ult i32 %pei_n, %ecnt2
  br i1 %pemore, label %pe_loop, label %pe_done

pe_done:
  %has_pe = phi i32 [ 0, %chk_port ], [ %peh_n, %pe_next ]
  call void @g_free(ptr %exts)

  ; Create VkInstance
  %app = alloca %VkApplicationInfo, align 8
  call ptr @g_memset(ptr %app, i32 0, i64 48)
  %app_st = getelementptr inbounds %VkApplicationInfo, ptr %app, i32 0, i32 0
  %app_nm = getelementptr inbounds %VkApplicationInfo, ptr %app, i32 0, i32 2
  %app_av = getelementptr inbounds %VkApplicationInfo, ptr %app, i32 0, i32 6
  store i32 0, ptr %app_st, align 4      ; VK_STRUCTURE_TYPE_APPLICATION_INFO
  store ptr @.s_app_name, ptr %app_nm, align 8
  store i32 4202496, ptr %app_av, align 4 ; VK_API_VERSION_1_2 (1<<22 | 2<<12)

  %iexts = alloca [1 x ptr], align 8
  store ptr @.s_ext_port_enum, ptr %iexts, align 8
  %ici = alloca %VkInstanceCreateInfo, align 8
  call ptr @g_memset(ptr %ici, i32 0, i64 64)
  %ici_st = getelementptr inbounds %VkInstanceCreateInfo, ptr %ici, i32 0, i32 0
  %ici_fl = getelementptr inbounds %VkInstanceCreateInfo, ptr %ici, i32 0, i32 2
  %ici_ap = getelementptr inbounds %VkInstanceCreateInfo, ptr %ici, i32 0, i32 3
  %ici_ec = getelementptr inbounds %VkInstanceCreateInfo, ptr %ici, i32 0, i32 6
  %ici_en = getelementptr inbounds %VkInstanceCreateInfo, ptr %ici, i32 0, i32 7
  store i32 1, ptr %ici_st, align 4      ; VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO
  %pe_b = icmp ne i32 %has_pe, 0
  %ici_fl_v = select i1 %pe_b, i32 1, i32 0 ; VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR
  store i32 %ici_fl_v, ptr %ici_fl, align 4
  store ptr %app, ptr %ici_ap, align 8
  store i32 %has_pe, ptr %ici_ec, align 4
  %iexts_v = select i1 %pe_b, ptr %iexts, ptr null
  store ptr %iexts_v, ptr %ici_en, align 8

  %inst_p = alloca ptr, align 8
  store ptr null, ptr %inst_p, align 8
  %r_inst = call i32 @vkCreateInstance(ptr %ici, ptr null, ptr %inst_p)
  %ok_inst = icmp eq i32 %r_inst, 0
  br i1 %ok_inst, label %enum_dev, label %fail_vk_spv

fail_vk_spv:
  call void @g_free(ptr %spv_bytes)
  call void @err_msg(ptr @.s_err_vk)
  ret i32 1

enum_dev:
  %inst = load ptr, ptr %inst_p, align 8
  %dcnt_p = alloca i32, align 4
  store i32 0, ptr %dcnt_p, align 4
  call i32 @vkEnumeratePhysicalDevices(ptr %inst, ptr %dcnt_p, ptr null)
  %dcnt = load i32, ptr %dcnt_p, align 4
  %has_dev = icmp ugt i32 %dcnt, 0
  br i1 %has_dev, label %pick_dev, label %no_dev

no_dev:
  call void @err_msg(ptr @.s_err_nodev)
  call void @vkDestroyInstance(ptr %inst, ptr null)
  call void @g_free(ptr %spv_bytes)
  ret i32 1

pick_dev:
  %dcnt64 = zext i32 %dcnt to i64
  %pdevs = call ptr @g_calloc(i64 %dcnt64, i64 8)
  call i32 @vkEnumeratePhysicalDevices(ptr %inst, ptr %dcnt_p, ptr %pdevs)
  %pdev0 = call ptr @select_vk_pdev(ptr %pdevs, i32 %dcnt)
  call void @g_free(ptr %pdevs)

  %dev_props = alloca %VkPhysicalDeviceProperties, align 8
  call void @vkGetPhysicalDeviceProperties(ptr %pdev0, ptr %dev_props)
  %mem_props = alloca %VkPhysicalDeviceMemoryProperties, align 8
  call void @vkGetPhysicalDeviceMemoryProperties(ptr %pdev0, ptr %mem_props)

  ; Find compute queue family
  %qfc_p = alloca i32, align 4
  store i32 0, ptr %qfc_p, align 4
  call void @vkGetPhysicalDeviceQueueFamilyProperties(ptr %pdev0, ptr %qfc_p, ptr null)
  %qfc = load i32, ptr %qfc_p, align 4
  %qfc64 = zext i32 %qfc to i64
  %qfs = call ptr @g_calloc(i64 %qfc64, i64 24)
  call void @vkGetPhysicalDeviceQueueFamilyProperties(ptr %pdev0, ptr %qfc_p, ptr %qfs)
  %has_qf = icmp ugt i32 %qfc, 0
  br i1 %has_qf, label %qf_loop, label %qf_done

qf_loop:
  %qfi = phi i32 [ 0, %pick_dev ], [ %qfi_n, %qf_next ]
  %qfi64 = zext i32 %qfi to i64
  %qfl_p = getelementptr inbounds %VkQueueFamilyProperties, ptr %qfs, i64 %qfi64, i32 0
  %qfl = load i32, ptr %qfl_p, align 4
  %is_c = and i32 %qfl, 2 ; VK_QUEUE_COMPUTE_BIT
  %ok_c = icmp ne i32 %is_c, 0
  br i1 %ok_c, label %qf_done, label %qf_next
qf_next:
  %qfi_n = add i32 %qfi, 1
  %qmore = icmp ult i32 %qfi_n, %qfc
  br i1 %qmore, label %qf_loop, label %qf_done

qf_done:
  %cqf = phi i32 [ 0, %pick_dev ], [ %qfi, %qf_loop ], [ 0, %qf_next ]
  call void @g_free(ptr %qfs)

  ; Check VK_KHR_portability_subset device extension
  %dec_p = alloca i32, align 4
  store i32 0, ptr %dec_p, align 4
  call i32 @vkEnumerateDeviceExtensionProperties(ptr %pdev0, ptr null, ptr %dec_p, ptr null)
  %dec = load i32, ptr %dec_p, align 4
  %dec_nz = icmp ugt i32 %dec, 0
  %dec_u = select i1 %dec_nz, i32 %dec, i32 1
  %dec64 = zext i32 %dec_u to i64
  %dexts = call ptr @g_calloc(i64 %dec64, i64 260)
  call i32 @vkEnumerateDeviceExtensionProperties(ptr %pdev0, ptr null, ptr %dec_p, ptr %dexts)
  %dec2 = load i32, ptr %dec_p, align 4
  %has_de = icmp ugt i32 %dec2, 0
  br i1 %has_de, label %de_loop, label %de_done

de_loop:
  %dei = phi i32 [ 0, %qf_done ], [ %dei_n, %de_next ]
  %deh = phi i32 [ 0, %qf_done ], [ %deh_n, %de_next ]
  %dei64 = zext i32 %dei to i64
  %dn = getelementptr inbounds %VkExtensionProperties, ptr %dexts, i64 %dei64, i32 0, i64 0
  %dcmp = call i32 @g_strcmp(ptr %dn, ptr @.s_ext_port_sub)
  %dhit = icmp eq i32 %dcmp, 0
  %deh_n = select i1 %dhit, i32 1, i32 %deh
  br label %de_next
de_next:
  %dei_n = add i32 %dei, 1
  %demore = icmp ult i32 %dei_n, %dec2
  br i1 %demore, label %de_loop, label %de_done

de_done:
  %has_ps = phi i32 [ 0, %qf_done ], [ %deh_n, %de_next ]
  call void @g_free(ptr %dexts)

  ; Create VkDevice & Queue
  %qprio = alloca float, align 4
  store float 1.000000e+00, ptr %qprio, align 4
  %qci = alloca %VkDeviceQueueCreateInfo, align 8
  call ptr @g_memset(ptr %qci, i32 0, i64 40)
  %qci_st = getelementptr inbounds %VkDeviceQueueCreateInfo, ptr %qci, i32 0, i32 0
  %qci_qf = getelementptr inbounds %VkDeviceQueueCreateInfo, ptr %qci, i32 0, i32 3
  %qci_qc = getelementptr inbounds %VkDeviceQueueCreateInfo, ptr %qci, i32 0, i32 4
  %qci_qp = getelementptr inbounds %VkDeviceQueueCreateInfo, ptr %qci, i32 0, i32 5
  store i32 2, ptr %qci_st, align 4      ; VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO
  store i32 %cqf, ptr %qci_qf, align 4
  store i32 1, ptr %qci_qc, align 4
  store ptr %qprio, ptr %qci_qp, align 8

  %dext_arr = alloca [1 x ptr], align 8
  store ptr @.s_ext_port_sub, ptr %dext_arr, align 8
  %avail_feats = alloca [55 x i32], align 4
  %en_feats    = alloca [55 x i32], align 4
  call ptr @g_memset(ptr %avail_feats, i32 0, i64 220)
  call ptr @g_memset(ptr %en_feats, i32 0, i64 220)
  call void @vkGetPhysicalDeviceFeatures(ptr %pdev0, ptr %avail_feats)
  %av_i64_p = getelementptr inbounds [55 x i32], ptr %avail_feats, i64 0, i64 49
  %en_i64_p = getelementptr inbounds [55 x i32], ptr %en_feats, i64 0, i64 49
  %has_i64 = load i32, ptr %av_i64_p, align 4
  store i32 %has_i64, ptr %en_i64_p, align 4
  %dci = alloca %VkDeviceCreateInfo, align 8
  call ptr @g_memset(ptr %dci, i32 0, i64 72)
  %dci_st = getelementptr inbounds %VkDeviceCreateInfo, ptr %dci, i32 0, i32 0
  %dci_qc = getelementptr inbounds %VkDeviceCreateInfo, ptr %dci, i32 0, i32 3
  %dci_qi = getelementptr inbounds %VkDeviceCreateInfo, ptr %dci, i32 0, i32 4
  %dci_ec = getelementptr inbounds %VkDeviceCreateInfo, ptr %dci, i32 0, i32 7
  %dci_en = getelementptr inbounds %VkDeviceCreateInfo, ptr %dci, i32 0, i32 8
  %dci_ef = getelementptr inbounds %VkDeviceCreateInfo, ptr %dci, i32 0, i32 9
  store i32 3, ptr %dci_st, align 4      ; VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO
  store i32 1, ptr %dci_qc, align 4
  store ptr %qci, ptr %dci_qi, align 8
  store i32 %has_ps, ptr %dci_ec, align 4
  %ps_b = icmp ne i32 %has_ps, 0
  %dext_v = select i1 %ps_b, ptr %dext_arr, ptr null
  store ptr %dext_v, ptr %dci_en, align 8
  store ptr %en_feats, ptr %dci_ef, align 8

  %dev_p = alloca ptr, align 8
  %r_dev = call i32 @vkCreateDevice(ptr %pdev0, ptr %dci, ptr null, ptr %dev_p)
  %ok_dev = icmp eq i32 %r_dev, 0
  br i1 %ok_dev, label %alloc_bufs, label %fail_vk_spv

alloc_bufs:
  %dev = load ptr, ptr %dev_p, align 8
  %queue_p = alloca ptr, align 8
  call void @vkGetDeviceQueue(ptr %dev, i32 %cqf, i32 0, ptr %queue_p)
  %queue = load ptr, ptr %queue_p, align 8

  ; Buffer sizes from GpuMeta
  %m_pw_p = getelementptr inbounds %GpuMeta, ptr %meta, i32 0, i32 1
  %m_iw_p = getelementptr inbounds %GpuMeta, ptr %meta, i32 0, i32 2
  %m_vw_p = getelementptr inbounds %GpuMeta, ptr %meta, i32 0, i32 4
  %m_mf_p = getelementptr inbounds %GpuMeta, ptr %meta, i32 0, i32 5
  %m_pw = load i64, ptr %m_pw_p, align 8
  %m_iw = load i64, ptr %m_iw_p, align 8
  %m_vw = load i64, ptr %m_vw_p, align 8
  %m_mf = load i64, ptr %m_mf_p, align 8
  %f_el = mul i64 %m_mf, %m_pw
  %front_sz = shl i64 %f_el, 2
  %vis_sz = shl i64 %m_vw, 2

  %b_fa   = alloca %GpuBuf, align 8
  %b_fb   = alloca %GpuBuf, align 8
  %b_vis  = alloca %GpuBuf, align 8
  %b_ctrl = alloca %GpuBuf, align 8
  %b_ind  = alloca %GpuBuf, align 8
  ; STORAGE_BUFFER | TRANSFER_DST = 0x20 | 0x2 = 34; + INDIRECT_BUFFER (0x100) = 290
  %exp_vis_p = load ptr, ptr @g_export_vis_path, align 8
  %want_exp_vis = icmp ne ptr %exp_vis_p, null
  %vis_host_fl = select i1 %want_exp_vis, i32 1, i32 0
  ; When exporting visited for hybrid GPU+CPU liveness, host-map b_fa (>=16 MB for reachable u_bidx)
  ; and b_fb (>=64 MB for up to 8M GPU-extracted (u,v) edges) so @edges_kernel runs with zero extra bindings.
  %fa_min = icmp slt i64 %front_sz, 16777216
  %fa_exp_sz = select i1 %fa_min, i64 16777216, i64 %front_sz
  %fa_sz = select i1 %want_exp_vis, i64 %fa_exp_sz, i64 %front_sz
  %fb_min = icmp slt i64 %front_sz, 67108864
  %fb_exp_sz = select i1 %fb_min, i64 67108864, i64 %front_sz
  %fb_sz = select i1 %want_exp_vis, i64 %fb_exp_sz, i64 %front_sz
  %cb0 = call i32 @create_buf(ptr %dev, ptr %mem_props, i64 %fa_sz,    i32 34, i32 %vis_host_fl, ptr %b_fa)
  %cb1 = call i32 @create_buf(ptr %dev, ptr %mem_props, i64 %fb_sz,    i32 34, i32 %vis_host_fl, ptr %b_fb)
  %cb2 = call i32 @create_buf(ptr %dev, ptr %mem_props, i64 %vis_sz,   i32 34, i32 %vis_host_fl, ptr %b_vis)
  %cb3 = call i32 @create_buf(ptr %dev, ptr %mem_props, i64 640,       i32 34, i32 1, ptr %b_ctrl)
  %cb4 = call i32 @create_buf(ptr %dev, ptr %mem_props, i64 16,        i32 290, i32 1, ptr %b_ind)
  %cb_or1 = or i32 %cb0, %cb1
  %cb_or2 = or i32 %cb2, %cb3
  %cb_or3 = or i32 %cb_or1, %cb_or2
  %cb_err = or i32 %cb_or3, %cb4
  %cb_ok = icmp eq i32 %cb_err, 0
  br i1 %cb_ok, label %init_ctrl, label %fail_vk_spv

init_ctrl:
  %ctrl_mp_p = getelementptr inbounds %GpuBuf, ptr %b_ctrl, i32 0, i32 3
  %ind_mp_p  = getelementptr inbounds %GpuBuf, ptr %b_ind,  i32 0, i32 3
  %ctrl_ptr  = load ptr, ptr %ctrl_mp_p, align 8
  %ind_ptr   = load ptr, ptr %ind_mp_p, align 8
  call ptr @g_memset(ptr %ctrl_ptr, i32 0, i64 640)
  call ptr @g_memset(ptr %ind_ptr,  i32 0, i64 16)

  ; Create VkShaderModule
  %smci = alloca %VkShaderModuleCreateInfo, align 8
  call ptr @g_memset(ptr %smci, i32 0, i64 40)
  %sm_st = getelementptr inbounds %VkShaderModuleCreateInfo, ptr %smci, i32 0, i32 0
  %sm_sz = getelementptr inbounds %VkShaderModuleCreateInfo, ptr %smci, i32 0, i32 4
  %sm_cd = getelementptr inbounds %VkShaderModuleCreateInfo, ptr %smci, i32 0, i32 5
  store i32 16, ptr %sm_st, align 4      ; VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO
  store i64 %spv_len, ptr %sm_sz, align 8
  store ptr %spv_bytes, ptr %sm_cd, align 8
  %smod_p = alloca ptr, align 8
  %r_sm = call i32 @vkCreateShaderModule(ptr %dev, ptr %smci, ptr null, ptr %smod_p)
  call void @g_free(ptr %spv_bytes)
  %ok_sm = icmp eq i32 %r_sm, 0
  br i1 %ok_sm, label %mk_dsl, label %fail_vk

fail_vk:
  call void @err_msg(ptr @.s_err_vk)
  ret i32 1

mk_dsl:
  %smod = load ptr, ptr %smod_p, align 8
  %bnds = alloca [5 x %VkDescriptorSetLayoutBinding], align 8
  call ptr @g_memset(ptr %bnds, i32 0, i64 120)
  br label %bnd_loop
bnd_loop:
  %bi = phi i32 [ 0, %mk_dsl ], [ %bi_n, %bnd_loop ]
  %bi64 = zext i32 %bi to i64
  %bp0 = getelementptr inbounds [5 x %VkDescriptorSetLayoutBinding], ptr %bnds, i64 0, i64 %bi64, i32 0
  %bp1 = getelementptr inbounds [5 x %VkDescriptorSetLayoutBinding], ptr %bnds, i64 0, i64 %bi64, i32 1
  %bp2 = getelementptr inbounds [5 x %VkDescriptorSetLayoutBinding], ptr %bnds, i64 0, i64 %bi64, i32 2
  %bp3 = getelementptr inbounds [5 x %VkDescriptorSetLayoutBinding], ptr %bnds, i64 0, i64 %bi64, i32 3
  store i32 %bi, ptr %bp0, align 4
  store i32 7, ptr %bp1, align 4         ; VK_DESCRIPTOR_TYPE_STORAGE_BUFFER
  store i32 1, ptr %bp2, align 4
  store i32 32, ptr %bp3, align 4        ; VK_SHADER_STAGE_COMPUTE_BIT
  %bi_n = add i32 %bi, 1
  %bmore = icmp ult i32 %bi_n, 5
  br i1 %bmore, label %bnd_loop, label %mk_pl

mk_pl:
  %dslci = alloca %VkDescriptorSetLayoutCreateInfo, align 8
  call ptr @g_memset(ptr %dslci, i32 0, i64 32)
  %ds_st = getelementptr inbounds %VkDescriptorSetLayoutCreateInfo, ptr %dslci, i32 0, i32 0
  %ds_bc = getelementptr inbounds %VkDescriptorSetLayoutCreateInfo, ptr %dslci, i32 0, i32 3
  %ds_bp = getelementptr inbounds %VkDescriptorSetLayoutCreateInfo, ptr %dslci, i32 0, i32 4
  store i32 32, ptr %ds_st, align 4      ; VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO
  store i32 5, ptr %ds_bc, align 4
  store ptr %bnds, ptr %ds_bp, align 8
  %dsl_p = alloca ptr, align 8
  call i32 @vkCreateDescriptorSetLayout(ptr %dev, ptr %dslci, ptr null, ptr %dsl_p)
  %dsl = load ptr, ptr %dsl_p, align 8

  %plci = alloca %VkPipelineLayoutCreateInfo, align 8
  call ptr @g_memset(ptr %plci, i32 0, i64 48)
  %pl_st = getelementptr inbounds %VkPipelineLayoutCreateInfo, ptr %plci, i32 0, i32 0
  %pl_sc = getelementptr inbounds %VkPipelineLayoutCreateInfo, ptr %plci, i32 0, i32 3
  %pl_sp = getelementptr inbounds %VkPipelineLayoutCreateInfo, ptr %plci, i32 0, i32 4
  store i32 30, ptr %pl_st, align 4      ; VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO
  store i32 1, ptr %pl_sc, align 4
  store ptr %dsl_p, ptr %pl_sp, align 8
  %playout_p = alloca ptr, align 8
  call i32 @vkCreatePipelineLayout(ptr %dev, ptr %plci, ptr null, ptr %playout_p)
  %playout = load ptr, ptr %playout_p, align 8

  ; Load persistent VkPipelineCache
  %vkc_path = alloca [512 x i8], align 1
  %vkc_cdir = call ptr @g_cache_dir()
  call void @gf_fmt_cache_hex(ptr %vkc_path, i64 512, ptr %vkc_cdir, i64 %hash, ptr @.s_ext_vkc)
  %vkc_len_p = alloca i64, align 8
  %vkc_bytes = call ptr @read_entire_file(ptr %vkc_path, ptr %vkc_len_p)
  %vkc_len = load i64, ptr %vkc_len_p, align 8
  %vkc_has1 = icmp ne ptr %vkc_bytes, null
  %vkc_has2 = icmp sgt i64 %vkc_len, 0
  %vkc_had = and i1 %vkc_has1, %vkc_has2

  %pcci = alloca %VkPipelineCacheCreateInfo, align 8
  call ptr @g_memset(ptr %pcci, i32 0, i64 40)
  %pc_st = getelementptr inbounds %VkPipelineCacheCreateInfo, ptr %pcci, i32 0, i32 0
  %pc_sz = getelementptr inbounds %VkPipelineCacheCreateInfo, ptr %pcci, i32 0, i32 4
  %pc_dt = getelementptr inbounds %VkPipelineCacheCreateInfo, ptr %pcci, i32 0, i32 5
  store i32 17, ptr %pc_st, align 4      ; VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO
  %pc_sz_v = select i1 %vkc_had, i64 %vkc_len, i64 0
  %pc_dt_v = select i1 %vkc_had, ptr %vkc_bytes, ptr null
  store i64 %pc_sz_v, ptr %pc_sz, align 8
  store ptr %pc_dt_v, ptr %pc_dt, align 8
  %pcache_p = alloca ptr, align 8
  call i32 @vkCreatePipelineCache(ptr %dev, ptr %pcci, ptr null, ptr %pcache_p)
  call void @g_free(ptr %vkc_bytes)
  %pcache = load ptr, ptr %pcache_p, align 8

  ; Batch-create all 5 compute pipelines in 1 call
  %eps = alloca [5 x ptr], align 8
  %ep0p = getelementptr inbounds [5 x ptr], ptr %eps, i64 0, i64 0
  %ep1p = getelementptr inbounds [5 x ptr], ptr %eps, i64 0, i64 1
  %ep2p = getelementptr inbounds [5 x ptr], ptr %eps, i64 0, i64 2
  %ep3p = getelementptr inbounds [5 x ptr], ptr %eps, i64 0, i64 3
  %ep4p = getelementptr inbounds [5 x ptr], ptr %eps, i64 0, i64 4
  store ptr @.s_ep0, ptr %ep0p, align 8
  store ptr @.s_ep1, ptr %ep1p, align 8
  store ptr @.s_ep2, ptr %ep2p, align 8
  store ptr @.s_ep3, ptr %ep3p, align 8
  store ptr @.s_ep4, ptr %ep4p, align 8

  %cpcis = alloca [5 x %VkComputePipelineCreateInfo], align 8
  call ptr @g_memset(ptr %cpcis, i32 0, i64 480)
  br label %cp_loop
cp_loop:
  %ci = phi i64 [ 0, %mk_pl ], [ %ci_n, %cp_loop ]
  %cep_p = getelementptr inbounds [5 x ptr], ptr %eps, i64 0, i64 %ci
  %cep = load ptr, ptr %cep_p, align 8
  %cp_st = getelementptr inbounds [5 x %VkComputePipelineCreateInfo], ptr %cpcis, i64 0, i64 %ci, i32 0
  %cs_st = getelementptr inbounds [5 x %VkComputePipelineCreateInfo], ptr %cpcis, i64 0, i64 %ci, i32 3, i32 0
  %cs_sg = getelementptr inbounds [5 x %VkComputePipelineCreateInfo], ptr %cpcis, i64 0, i64 %ci, i32 3, i32 3
  %cs_md = getelementptr inbounds [5 x %VkComputePipelineCreateInfo], ptr %cpcis, i64 0, i64 %ci, i32 3, i32 4
  %cs_nm = getelementptr inbounds [5 x %VkComputePipelineCreateInfo], ptr %cpcis, i64 0, i64 %ci, i32 3, i32 5
  %cp_pl = getelementptr inbounds [5 x %VkComputePipelineCreateInfo], ptr %cpcis, i64 0, i64 %ci, i32 4
  store i32 29, ptr %cp_st, align 4      ; VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO
  store i32 18, ptr %cs_st, align 4      ; VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO
  store i32 32, ptr %cs_sg, align 4      ; VK_SHADER_STAGE_COMPUTE_BIT
  store ptr %smod, ptr %cs_md, align 8
  store ptr %cep, ptr %cs_nm, align 8
  store ptr %playout, ptr %cp_pl, align 8
  %ci_n = add i64 %ci, 1
  %cmore = icmp slt i64 %ci_n, 5
  br i1 %cmore, label %cp_loop, label %cp_create

cp_create:
  %p_m_ss = getelementptr inbounds %GpuMeta, ptr %meta, i32 0, i32 10
  %m_ss_v = load i64, ptr %p_m_ss, align 8
  %is_ss = icmp ne i64 %m_ss_v, 0
  %npipes = select i1 %is_ss, i32 3, i32 5
  %pipes = alloca [5 x ptr], align 8
  %r_cp = call i32 @vkCreateComputePipelines(ptr %dev, ptr %pcache, i32 %npipes, ptr %cpcis, ptr null, ptr %pipes)
  %ok_cp = icmp eq i32 %r_cp, 0
  br i1 %ok_cp, label %chk_save_vkc, label %fail_vk

chk_save_vkc:
  br i1 %vkc_had, label %mk_dset, label %save_vkc
save_vkc:
  %ssz_p = alloca i64, align 8
  store i64 0, ptr %ssz_p, align 8
  %rs1 = call i32 @vkGetPipelineCacheData(ptr %dev, ptr %pcache, ptr %ssz_p, ptr null)
  %ssz = load i64, ptr %ssz_p, align 8
  %sok1 = icmp eq i32 %rs1, 0
  %sok2 = icmp sgt i64 %ssz, 0
  %sok_b = and i1 %sok1, %sok2
  br i1 %sok_b, label %save_vkc2, label %mk_dset
save_vkc2:
  %sbuf = call ptr @g_malloc(i64 %ssz)
  %sb_nn = icmp ne ptr %sbuf, null
  br i1 %sb_nn, label %save_vkc3, label %mk_dset
save_vkc3:
  %rs2 = call i32 @vkGetPipelineCacheData(ptr %dev, ptr %pcache, ptr %ssz_p, ptr %sbuf)
  %ok_s2 = icmp eq i32 %rs2, 0
  br i1 %ok_s2, label %save_vkc4, label %save_vkc_free
save_vkc4:
  %vkc_tmp = alloca [512 x i8], align 1
  %vkc_nonce = call i64 @gr_next_nonce(ptr %vkc_tmp)
  call void @gf_fmt_cache_hex_nonce(ptr %vkc_tmp, i64 512, ptr %vkc_cdir, i64 %hash, i64 %vkc_nonce, ptr @.s_ext_vkc_tmp)
  %cf = call ptr @g_fopen(ptr %vkc_tmp, ptr @.s_wb)
  %cf_ok = icmp ne ptr %cf, null
  br i1 %cf_ok, label %save_vkc5, label %save_vkc_free
save_vkc5:
  %nw = call i64 @g_fwrite(ptr %sbuf, i64 1, i64 %ssz, ptr %cf)
  %cr = call i32 @g_fclose(ptr %cf)
  %w_ok = icmp eq i64 %nw, %ssz
  %c_ok = icmp eq i32 %cr, 0
  %wc_ok = and i1 %w_ok, %c_ok
  br i1 %wc_ok, label %save_vkc_ren, label %save_vkc_unlk
save_vkc_ren:
  %rr = call i32 @g_rename(ptr %vkc_tmp, ptr %vkc_path)
  %r_ok = icmp eq i32 %rr, 0
  br i1 %r_ok, label %save_vkc_free, label %save_vkc_unlk
save_vkc_unlk:
  call i32 @g_unlink(ptr %vkc_tmp)
  br label %save_vkc_free
save_vkc_free:
  call void @g_free(ptr %sbuf)
  br label %mk_dset

mk_dset:
  %dps = alloca %VkDescriptorPoolSize, align 4
  %dps0 = getelementptr inbounds %VkDescriptorPoolSize, ptr %dps, i32 0, i32 0
  %dps1 = getelementptr inbounds %VkDescriptorPoolSize, ptr %dps, i32 0, i32 1
  store i32 7, ptr %dps0, align 4
  store i32 10, ptr %dps1, align 4

  %dpci = alloca %VkDescriptorPoolCreateInfo, align 8
  call ptr @g_memset(ptr %dpci, i32 0, i64 40)
  %dp_st = getelementptr inbounds %VkDescriptorPoolCreateInfo, ptr %dpci, i32 0, i32 0
  %dp_ms = getelementptr inbounds %VkDescriptorPoolCreateInfo, ptr %dpci, i32 0, i32 3
  %dp_pc = getelementptr inbounds %VkDescriptorPoolCreateInfo, ptr %dpci, i32 0, i32 4
  %dp_ps = getelementptr inbounds %VkDescriptorPoolCreateInfo, ptr %dpci, i32 0, i32 5
  store i32 33, ptr %dp_st, align 4      ; VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO
  store i32 2, ptr %dp_ms, align 4
  store i32 1, ptr %dp_pc, align 4
  store ptr %dps, ptr %dp_ps, align 8
  %dpool_p = alloca ptr, align 8
  %r_dp = call i32 @vkCreateDescriptorPool(ptr %dev, ptr %dpci, ptr null, ptr %dpool_p)
  %ok_dp = icmp eq i32 %r_dp, 0
  br i1 %ok_dp, label %dp_ok, label %fail_vk
dp_ok:
  %dpool = load ptr, ptr %dpool_p, align 8

  %dsl2 = alloca [2 x ptr], align 8
  %dsl2_0 = getelementptr inbounds [2 x ptr], ptr %dsl2, i64 0, i64 0
  %dsl2_1 = getelementptr inbounds [2 x ptr], ptr %dsl2, i64 0, i64 1
  store ptr %dsl, ptr %dsl2_0, align 8
  store ptr %dsl, ptr %dsl2_1, align 8
  %dsai = alloca %VkDescriptorSetAllocateInfo, align 8
  call ptr @g_memset(ptr %dsai, i32 0, i64 40)
  %da_st = getelementptr inbounds %VkDescriptorSetAllocateInfo, ptr %dsai, i32 0, i32 0
  %da_dp = getelementptr inbounds %VkDescriptorSetAllocateInfo, ptr %dsai, i32 0, i32 2
  %da_sc = getelementptr inbounds %VkDescriptorSetAllocateInfo, ptr %dsai, i32 0, i32 3
  %da_sl = getelementptr inbounds %VkDescriptorSetAllocateInfo, ptr %dsai, i32 0, i32 4
  store i32 34, ptr %da_st, align 4      ; VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO
  store ptr %dpool, ptr %da_dp, align 8
  store i32 2, ptr %da_sc, align 4
  store ptr %dsl2, ptr %da_sl, align 8
  %dsets = alloca [2 x ptr], align 8
  %r_ds = call i32 @vkAllocateDescriptorSets(ptr %dev, ptr %dsai, ptr %dsets)
  %ok_ds = icmp eq i32 %r_ds, 0
  br i1 %ok_ds, label %ds_ok, label %fail_vk
ds_ok:
  %dset_p = getelementptr inbounds [2 x ptr], ptr %dsets, i64 0, i64 0
  %dset_ba_p = getelementptr inbounds [2 x ptr], ptr %dsets, i64 0, i64 1
  %dset = load ptr, ptr %dset_p, align 8
  %dset_ba = load ptr, ptr %dset_ba_p, align 8
  %dset_odd_p = select i1 %is_ss, ptr %dset_ba_p, ptr %dset_p

  ; Update 5 storage buffer descriptors
  %h_fa   = load ptr, ptr %b_fa,   align 8
  %h_fb   = load ptr, ptr %b_fb,   align 8
  %h_vis  = load ptr, ptr %b_vis,  align 8
  %h_ctrl = load ptr, ptr %b_ctrl, align 8
  %h_ind  = load ptr, ptr %b_ind,  align 8

  %dbis = alloca [5 x %VkDescriptorBufferInfo], align 8
  %d0_b = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 0, i32 0
  %d0_o = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 0, i32 1
  %d0_r = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 0, i32 2
  store ptr %h_fa, ptr %d0_b, align 8
  store i64 0, ptr %d0_o, align 8
  store i64 %fa_sz, ptr %d0_r, align 8
  %d1_b = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 1, i32 0
  %d1_o = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 1, i32 1
  %d1_r = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 1, i32 2
  store ptr %h_fb, ptr %d1_b, align 8
  store i64 0, ptr %d1_o, align 8
  store i64 %fb_sz, ptr %d1_r, align 8
  %d2_b = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 2, i32 0
  %d2_o = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 2, i32 1
  %d2_r = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 2, i32 2
  store ptr %h_vis, ptr %d2_b, align 8
  store i64 0, ptr %d2_o, align 8
  store i64 %vis_sz, ptr %d2_r, align 8
  %d3_b = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 3, i32 0
  %d3_o = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 3, i32 1
  %d3_r = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 3, i32 2
  store ptr %h_ctrl, ptr %d3_b, align 8
  store i64 0, ptr %d3_o, align 8
  store i64 640, ptr %d3_r, align 8
  %d4_b = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 4, i32 0
  %d4_o = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 4, i32 1
  %d4_r = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 4, i32 2
  store ptr %h_ind, ptr %d4_b, align 8
  store i64 0, ptr %d4_o, align 8
  store i64 16, ptr %d4_r, align 8

  %wds = alloca [5 x %VkWriteDescriptorSet], align 8
  call ptr @g_memset(ptr %wds, i32 0, i64 320)
  br label %wd_loop
wd_loop:
  %wi = phi i32 [ 0, %ds_ok ], [ %wi_n, %wd_loop ]
  %wi64 = zext i32 %wi to i64
  %w_st = getelementptr inbounds [5 x %VkWriteDescriptorSet], ptr %wds, i64 0, i64 %wi64, i32 0
  %w_ds = getelementptr inbounds [5 x %VkWriteDescriptorSet], ptr %wds, i64 0, i64 %wi64, i32 2
  %w_db = getelementptr inbounds [5 x %VkWriteDescriptorSet], ptr %wds, i64 0, i64 %wi64, i32 3
  %w_dc = getelementptr inbounds [5 x %VkWriteDescriptorSet], ptr %wds, i64 0, i64 %wi64, i32 5
  %w_dt = getelementptr inbounds [5 x %VkWriteDescriptorSet], ptr %wds, i64 0, i64 %wi64, i32 6
  %w_bi = getelementptr inbounds [5 x %VkWriteDescriptorSet], ptr %wds, i64 0, i64 %wi64, i32 8
  %dbi_p = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 %wi64
  store i32 35, ptr %w_st, align 4       ; VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET
  store ptr %dset, ptr %w_ds, align 8
  store i32 %wi, ptr %w_db, align 4
  store i32 1, ptr %w_dc, align 4
  store i32 7, ptr %w_dt, align 4        ; VK_DESCRIPTOR_TYPE_STORAGE_BUFFER
  store ptr %dbi_p, ptr %w_bi, align 8
  %wi_n = add i32 %wi, 1
  %wmore = icmp ult i32 %wi_n, 5
  br i1 %wmore, label %wd_loop, label %wd_upd

wd_upd:
  call void @vkUpdateDescriptorSets(ptr %dev, i32 5, ptr %wds, i32 0, ptr null)
  ; Also populate dset_ba with binding 0 = front_b, binding 1 = front_a (for single_step=1 ping-pong!)
  %dbi_0p = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 0
  %dbi_1p = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 1
  br label %wd_ba_loop
wd_ba_loop:
  %wbi = phi i32 [ 0, %wd_upd ], [ %wbi_n, %wd_ba_loop ]
  %wbi64 = zext i32 %wbi to i64
  %wb_ds = getelementptr inbounds [5 x %VkWriteDescriptorSet], ptr %wds, i64 0, i64 %wbi64, i32 2
  %wb_bi = getelementptr inbounds [5 x %VkWriteDescriptorSet], ptr %wds, i64 0, i64 %wbi64, i32 8
  store ptr %dset_ba, ptr %wb_ds, align 8
  %is_b0 = icmp eq i32 %wbi, 0
  %is_b1 = icmp eq i32 %wbi, 1
  %dbi_cur = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 %wbi64
  %dbi_s1 = select i1 %is_b1, ptr %dbi_0p, ptr %dbi_cur
  %dbi_sw = select i1 %is_b0, ptr %dbi_1p, ptr %dbi_s1
  store ptr %dbi_sw, ptr %wb_bi, align 8
  %wbi_n = add i32 %wbi, 1
  %wbmore = icmp ult i32 %wbi_n, 5
  br i1 %wbmore, label %wd_ba_loop, label %wd_ba_upd
wd_ba_upd:
  call void @vkUpdateDescriptorSets(ptr %dev, i32 5, ptr %wds, i32 0, ptr null)

  ; Command pool & 3 command buffers (cb_init, cb_small[2 pairs], cb_batch[128 pairs])
  %cp_ci = alloca %VkCommandPoolCreateInfo, align 8
  call ptr @g_memset(ptr %cp_ci, i32 0, i64 24)
  %cpci_st = getelementptr inbounds %VkCommandPoolCreateInfo, ptr %cp_ci, i32 0, i32 0
  %cpci_fl = getelementptr inbounds %VkCommandPoolCreateInfo, ptr %cp_ci, i32 0, i32 2
  %cpci_qf = getelementptr inbounds %VkCommandPoolCreateInfo, ptr %cp_ci, i32 0, i32 3
  store i32 39, ptr %cpci_st, align 4    ; VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO
  store i32 2, ptr %cpci_fl, align 4     ; VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT
  store i32 %cqf, ptr %cpci_qf, align 4
  %cpool_p = alloca ptr, align 8
  %r_cpool = call i32 @vkCreateCommandPool(ptr %dev, ptr %cp_ci, ptr null, ptr %cpool_p)
  %ok_cpool = icmp eq i32 %r_cpool, 0
  br i1 %ok_cpool, label %cpool_ok, label %fail_vk
cpool_ok:
  %cpool = load ptr, ptr %cpool_p, align 8

  %cbs = alloca [2 x ptr], align 8
  %cbai = alloca %VkCommandBufferAllocateInfo, align 8
  call ptr @g_memset(ptr %cbai, i32 0, i64 32)
  %cbai_st = getelementptr inbounds %VkCommandBufferAllocateInfo, ptr %cbai, i32 0, i32 0
  %cbai_cp = getelementptr inbounds %VkCommandBufferAllocateInfo, ptr %cbai, i32 0, i32 2
  %cbai_cn = getelementptr inbounds %VkCommandBufferAllocateInfo, ptr %cbai, i32 0, i32 4
  store i32 40, ptr %cbai_st, align 4    ; VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO
  store ptr %cpool, ptr %cbai_cp, align 8
  store i32 2, ptr %cbai_cn, align 4
  %r_cb = call i32 @vkAllocateCommandBuffers(ptr %dev, ptr %cbai, ptr %cbs)
  %ok_cb = icmp eq i32 %r_cb, 0
  br i1 %ok_cb, label %cbuf_ok, label %fail_vk
cbuf_ok:

  %cbbi = alloca %VkCommandBufferBeginInfo, align 8
  call ptr @g_memset(ptr %cbbi, i32 0, i64 32)
  %cbbi_st = getelementptr inbounds %VkCommandBufferBeginInfo, ptr %cbbi, i32 0, i32 0
  store i32 42, ptr %cbbi_st, align 4    ; VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO

  %pipe0_p = getelementptr inbounds [5 x ptr], ptr %pipes, i64 0, i64 0
  %pipe1_p = getelementptr inbounds [5 x ptr], ptr %pipes, i64 0, i64 1
  %pipe2_p = getelementptr inbounds [5 x ptr], ptr %pipes, i64 0, i64 2
  %pipe3_p = getelementptr inbounds [5 x ptr], ptr %pipes, i64 0, i64 3
  %pipe4_p = getelementptr inbounds [5 x ptr], ptr %pipes, i64 0, i64 4
  %pipe0 = load ptr, ptr %pipe0_p, align 8
  %pipe1 = load ptr, ptr %pipe1_p, align 8
  %pipe2 = load ptr, ptr %pipe2_p, align 8
  %pipe3_raw = load ptr, ptr %pipe3_p, align 8
  %pipe4_raw = load ptr, ptr %pipe4_p, align 8
  %pipe3 = select i1 %is_ss, ptr %pipe1, ptr %pipe3_raw
  %pipe4 = select i1 %is_ss, ptr %pipe2, ptr %pipe4_raw

  %cb0_p = getelementptr inbounds [2 x ptr], ptr %cbs, i64 0, i64 0
  %cb1_p = getelementptr inbounds [2 x ptr], ptr %cbs, i64 0, i64 1
  %cb0_h = load ptr, ptr %cb0_p, align 8
  %cb1_h = load ptr, ptr %cb1_p, align 8

  ; Record cb_init: GPU-side vkCmdFillBuffer(visited, 0) + init_kernel(init_wg) [+ prepare_next_ba if init_wg > 1]
  call i32 @vkBeginCommandBuffer(ptr %cb0_h, ptr %cbbi)
  call void @vkCmdFillBuffer(ptr %cb0_h, ptr %h_vis, i64 0, i64 %vis_sz, i32 0)
  call void @cmd_compute_barrier(ptr %cb0_h)
  call void @vkCmdBindPipeline(ptr %cb0_h, i32 1, ptr %pipe0)
  call void @vkCmdBindDescriptorSets(ptr %cb0_h, i32 1, ptr %playout, i32 0, i32 1, ptr %dset_p, i32 0, ptr null)
  %iw32 = trunc i64 %m_iw to i32
  call void @vkCmdDispatch(ptr %cb0_h, i32 %iw32, i32 1, i32 1)
  call void @cmd_compute_barrier(ptr %cb0_h)
  %par_init = icmp sgt i64 %m_iw, 1
  br i1 %par_init, label %cb0_fin_init, label %cb0_end
cb0_fin_init:
  call void @vkCmdBindPipeline(ptr %cb0_h, i32 1, ptr %pipe4)
  call void @vkCmdDispatch(ptr %cb0_h, i32 1, i32 1, i32 1)
  call void @cmd_compute_barrier(ptr %cb0_h)
  br label %cb0_end
cb0_end:
  ; Fuse first 2 ping-pong BFS pairs (4 levels) directly into cb_init so shallow
  ; specs (HourClock, CoffeeCan1000, etc.) finish in ONE single vkQueueSubmit!
  br label %cb0_bfs_loop
cb0_bfs_loop:
  %c0k = phi i32 [ 0, %cb0_end ], [ %c0k_n, %cb0_bfs_loop ]
  call void @vkCmdBindDescriptorSets(ptr %cb0_h, i32 1, ptr %playout, i32 0, i32 1, ptr %dset_p, i32 0, ptr null)
  call void @vkCmdBindPipeline(ptr %cb0_h, i32 1, ptr %pipe1)
  call void @vkCmdDispatchIndirect(ptr %cb0_h, ptr %h_ind, i64 0)
  call void @cmd_compute_barrier(ptr %cb0_h)
  call void @vkCmdBindPipeline(ptr %cb0_h, i32 1, ptr %pipe2)
  call void @vkCmdDispatch(ptr %cb0_h, i32 1, i32 1, i32 1)
  call void @cmd_compute_barrier(ptr %cb0_h)
  call void @vkCmdBindDescriptorSets(ptr %cb0_h, i32 1, ptr %playout, i32 0, i32 1, ptr %dset_odd_p, i32 0, ptr null)
  call void @vkCmdBindPipeline(ptr %cb0_h, i32 1, ptr %pipe3)
  call void @vkCmdDispatchIndirect(ptr %cb0_h, ptr %h_ind, i64 0)
  call void @cmd_compute_barrier(ptr %cb0_h)
  call void @vkCmdBindPipeline(ptr %cb0_h, i32 1, ptr %pipe4)
  call void @vkCmdDispatch(ptr %cb0_h, i32 1, i32 1, i32 1)
  call void @cmd_compute_barrier(ptr %cb0_h)
  %c0k_n = add i32 %c0k, 1
  %c0more = icmp slt i32 %c0k_n, 2
  br i1 %c0more, label %cb0_bfs_loop, label %run_bfs

run_bfs:
  %r_ecb0 = call i32 @vkEndCommandBuffer(ptr %cb0_h)
  %ok_ecb0 = icmp eq i32 %r_ecb0, 0
  br i1 %ok_ecb0, label %run_bfs_sub, label %fail_vk
run_bfs_sub:
  %si0 = alloca %VkSubmitInfo, align 8
  %si1 = alloca %VkSubmitInfo, align 8
  call ptr @g_memset(ptr %si0, i32 0, i64 72)
  call ptr @g_memset(ptr %si1, i32 0, i64 72)
  %s0_st = getelementptr inbounds %VkSubmitInfo, ptr %si0, i32 0, i32 0
  %s0_cc = getelementptr inbounds %VkSubmitInfo, ptr %si0, i32 0, i32 5
  %s0_cb = getelementptr inbounds %VkSubmitInfo, ptr %si0, i32 0, i32 6
  store i32 4, ptr %s0_st, align 4       ; VK_STRUCTURE_TYPE_SUBMIT_INFO
  store i32 1, ptr %s0_cc, align 4
  store ptr %cb0_p, ptr %s0_cb, align 8
  %s1_st = getelementptr inbounds %VkSubmitInfo, ptr %si1, i32 0, i32 0
  %s1_cc = getelementptr inbounds %VkSubmitInfo, ptr %si1, i32 0, i32 5
  %s1_cb = getelementptr inbounds %VkSubmitInfo, ptr %si1, i32 0, i32 6
  store i32 4, ptr %s1_st, align 4
  store i32 1, ptr %s1_cc, align 4
  store ptr %cb1_p, ptr %s1_cb, align 8

  %t0 = call double @now_ms()
  %rsub0 = call i32 @vkQueueSubmit(ptr %queue, i32 1, ptr %si0, ptr null)
  %rwait0 = call i32 @vkQueueWaitIdle(ptr %queue)
  %vkf0_b = or i32 %rsub0, %rwait0
  %vkf0 = icmp ne i32 %vkf0_b, 0
  %c7p  = getelementptr inbounds i32, ptr %ctrl_ptr, i64 7
  %c9p  = getelementptr inbounds i32, ptr %ctrl_ptr, i64 9
  %ind0_0 = load volatile i32, ptr %ind_ptr, align 4
  %c0v_0  = load volatile i32, ptr %ctrl_ptr, align 4
  %c7v_0  = load volatile i32, ptr %c7p, align 4
  %c9v_0  = load volatile i32, ptr %c9p, align 4
  %s0_a = icmp eq i32 %ind0_0, 0
  %s0_b = icmp eq i32 %c0v_0, 0
  %s0_c = icmp ne i32 %c7v_0, 0
  %s0_d = icmp ne i32 %c9v_0, 0
  %st0_1 = or i1 %s0_a, %s0_b
  %st0_2 = or i1 %s0_c, %s0_d
  %st0_3 = or i1 %st0_1, %st0_2
  %done_init = or i1 %st0_3, %vkf0
  br i1 %done_init, label %bfs_done, label %rec_batch

rec_batch:
  ; Lazily record cb_batch (64 pairs = 128 levels) ONLY for deep specs (> 4 levels)
  call i32 @vkBeginCommandBuffer(ptr %cb1_h, ptr %cbbi)
  call void @vkCmdBindDescriptorSets(ptr %cb1_h, i32 1, ptr %playout, i32 0, i32 1, ptr %dset_p, i32 0, ptr null)
  br label %rec_inner
rec_inner:
  %rk = phi i32 [ 0, %rec_batch ], [ %rk_n, %rec_inner ]
  call void @vkCmdBindDescriptorSets(ptr %cb1_h, i32 1, ptr %playout, i32 0, i32 1, ptr %dset_p, i32 0, ptr null)
  call void @vkCmdBindPipeline(ptr %cb1_h, i32 1, ptr %pipe1)
  call void @vkCmdDispatchIndirect(ptr %cb1_h, ptr %h_ind, i64 0)
  call void @cmd_compute_barrier(ptr %cb1_h)
  call void @vkCmdBindPipeline(ptr %cb1_h, i32 1, ptr %pipe2)
  call void @vkCmdDispatch(ptr %cb1_h, i32 1, i32 1, i32 1)
  call void @cmd_compute_barrier(ptr %cb1_h)
  call void @vkCmdBindDescriptorSets(ptr %cb1_h, i32 1, ptr %playout, i32 0, i32 1, ptr %dset_odd_p, i32 0, ptr null)
  call void @vkCmdBindPipeline(ptr %cb1_h, i32 1, ptr %pipe3)
  call void @vkCmdDispatchIndirect(ptr %cb1_h, ptr %h_ind, i64 0)
  call void @cmd_compute_barrier(ptr %cb1_h)
  call void @vkCmdBindPipeline(ptr %cb1_h, i32 1, ptr %pipe4)
  call void @vkCmdDispatch(ptr %cb1_h, i32 1, i32 1, i32 1)
  call void @cmd_compute_barrier(ptr %cb1_h)
  %rk_n = add i32 %rk, 1
  %rmore = icmp slt i32 %rk_n, 64
  br i1 %rmore, label %rec_inner, label %rec_batch_end
rec_batch_end:
  %r_ecb1 = call i32 @vkEndCommandBuffer(ptr %cb1_h)
  %ok_ecb1 = icmp eq i32 %r_ecb1, 0
  br i1 %ok_ecb1, label %bfs_loop, label %fail_vk

bfs_loop:
  %it = phi i32 [ 0, %rec_batch_end ], [ %it_n, %bfs_loop ]
  %rsub1 = call i32 @vkQueueSubmit(ptr %queue, i32 1, ptr %si1, ptr null)
  %rwait1 = call i32 @vkQueueWaitIdle(ptr %queue)
  %vkf1_b = or i32 %rsub1, %rwait1
  %vkf1 = icmp ne i32 %vkf1_b, 0
  %ind0 = load volatile i32, ptr %ind_ptr, align 4
  %c0v  = load volatile i32, ptr %ctrl_ptr, align 4
  %c7v  = load volatile i32, ptr %c7p, align 4
  %c9v  = load volatile i32, ptr %c9p, align 4
  %s_ind = icmp eq i32 %ind0, 0
  %s_c0  = icmp eq i32 %c0v, 0
  %s_c7  = icmp ne i32 %c7v, 0
  %s_c9  = icmp ne i32 %c9v, 0
  %st1 = or i1 %s_ind, %s_c0
  %st2 = or i1 %s_c7, %s_c9
  %stop = or i1 %st1, %st2
  %it_n = add i32 %it, 1
  %it_lim = icmp sge i32 %it_n, 100000
  %not_stop = xor i1 %stop, true
  %it_lim_inc = and i1 %not_stop, %it_lim
  %done_bfs0 = or i1 %stop, %it_lim
  %done_bfs = or i1 %done_bfs0, %vkf1
  br i1 %done_bfs, label %bfs_done, label %bfs_loop

bfs_done:
  %vk_err = phi i1 [ %vkf0, %run_bfs_sub ], [ %vkf1, %bfs_loop ]
  %it_inc = phi i1 [ false, %run_bfs_sub ], [ %it_lim_inc, %bfs_loop ]
  %t1 = call double @now_ms()
  %gpu_ms = fsub double %t1, %t0

  %p_c2 = getelementptr inbounds i32, ptr %ctrl_ptr, i64 2
  %p_c3 = getelementptr inbounds i32, ptr %ctrl_ptr, i64 3
  %p_c4 = getelementptr inbounds i32, ptr %ctrl_ptr, i64 4
  %p_c5 = getelementptr inbounds i32, ptr %ctrl_ptr, i64 5
  %p_c6 = getelementptr inbounds i32, ptr %ctrl_ptr, i64 6
  %dlo32 = load volatile i32, ptr %p_c2, align 4
  %dhi32 = load volatile i32, ptr %p_c3, align 4
  %glo32 = load volatile i32, ptr %p_c4, align 4
  %ghi32 = load volatile i32, ptr %p_c5, align 4
  %depth = load volatile i32, ptr %p_c6, align 4
  %err_c = load volatile i32, ptr %c7p, align 4
  %ovf   = load volatile i32, ptr %c9p, align 4

  %dlo = zext i32 %dlo32 to i64
  %dhi = zext i32 %dhi32 to i64
  %dhi_s = shl i64 %dhi, 32
  %distinct = or i64 %dhi_s, %dlo

  %glo = zext i32 %glo32 to i64
  %ghi = zext i32 %ghi32 to i64
  %ghi_s = shl i64 %ghi, 32
  %generated = or i64 %ghi_s, %glo

  ; Prioritize runtime errors (75) and real TLA+ violations (12=invariant, 11=deadlock) BEFORE Vulkan error / overflow / it_lim!
  %is_75 = icmp eq i32 %err_c, 75
  br i1 %is_75, label %out_75, label %chk_e12
out_75:
  call void @gf_print_cstr(ptr @.s_err_rt)
  call void @gf_print_stats(i64 %generated, i64 %distinct)
  br label %out_perf
chk_e12:
  %is_12 = icmp eq i32 %err_c, 12
  br i1 %is_12, label %out_12, label %chk_e11
out_12:
  call void @print_gpu_inv_name(ptr %ctrl_ptr, ptr %meta)
  call void @print_gpu_viol_state(ptr %ctrl_ptr, ptr %meta)
  call void @gf_print_stats(i64 %generated, i64 %distinct)
  br label %out_perf
chk_e11:
  %is_11 = icmp eq i32 %err_c, 11
  br i1 %is_11, label %out_11, label %chk_vk_err
out_11:
  call void @gf_print_cstr(ptr @.s_msg_dl)
  call void @print_gpu_viol_state(ptr %ctrl_ptr, ptr %meta)
  call void @gf_print_stats(i64 %generated, i64 %distinct)
  br label %out_perf
chk_vk_err:
  br i1 %vk_err, label %out_vk, label %chk_ovf
out_vk:
  call void @err_msg(ptr @.s_err_vk)
  br label %out_perf
chk_ovf:
  %is_ovf0 = icmp ne i32 %ovf, 0
  %is_ovf = or i1 %is_ovf0, %it_inc
  br i1 %is_ovf, label %out_ovf, label %out_0
out_ovf:
  call void @err_msg(ptr @.s_err_ovf)
  br label %out_perf
out_0:
  %is_zero = icmp eq i64 %distinct, 0
  br i1 %is_zero, label %out_zero, label %out_0_nz
out_zero:
  call void @err_msg(ptr @.s_err_zero)
  br label %out_perf
out_0_nz:
  %ev_path = load ptr, ptr @g_export_vis_path, align 8
  %do_ev = icmp ne ptr %ev_path, null
  br i1 %do_ev, label %out_0_export, label %out_0_print

out_0_export:
  ; Run optional GPU @edges_kernel to extract the full (u_bidx, v_bidx) transition graph on GPU
  %b_vis_mp = getelementptr inbounds %GpuBuf, ptr %b_vis, i32 0, i32 3
  %b_fa_mp  = getelementptr inbounds %GpuBuf, ptr %b_fa,  i32 0, i32 3
  %b_fb_mp  = getelementptr inbounds %GpuBuf, ptr %b_fb,  i32 0, i32 3
  %vis_ptr  = load ptr, ptr %b_vis_mp, align 8
  %fa_ptr   = load ptr, ptr %b_fa_mp,  align 8
  %fb_ptr   = load ptr, ptr %b_fb_mp,  align 8
  %n_edges_p = alloca i64, align 8
  store i64 0, ptr %n_edges_p, align 8
  %e_p0 = icmp ne ptr %vis_ptr, null
  %e_p1 = icmp ne ptr %fa_ptr, null
  %e_p2 = icmp ne ptr %fb_ptr, null
  %p_mded = getelementptr inbounds %GpuMeta, ptr %meta, i32 0, i32 3
  %m_ded = load i64, ptr %p_mded, align 8
  %e_bs = icmp eq i64 %m_ded, 0
  %e_p01 = and i1 %e_p0, %e_p1
  %e_p02 = and i1 %e_p01, %e_p2
  %e_pok = and i1 %e_p02, %e_bs
  br i1 %e_pok, label %edge_compact_init, label %edge_write_open

edge_compact_init:
  %max_u = lshr i64 %fa_sz, 2
  %max_e = lshr i64 %fb_sz, 3
  br label %edge_cw_loop

edge_cw_loop:
  %ecw = phi i64 [ 0, %edge_compact_init ], [ %ecw_n, %edge_cw_next ]
  %ecu = phi i64 [ 0, %edge_compact_init ], [ %ecu_after, %edge_cw_next ]
  %ecw_more = icmp slt i64 %ecw, %m_vw
  br i1 %ecw_more, label %edge_cw_body, label %edge_compact_done

edge_cw_body:
  %ewp = getelementptr inbounds i32, ptr %vis_ptr, i64 %ecw
  %ew0 = load i32, ptr %ewp, align 4
  %ew_nz = icmp ne i32 %ew0, 0
  br i1 %ew_nz, label %edge_cb_loop, label %edge_cw_next

edge_cb_loop:
  %ew = phi i32 [ %ew0, %edge_cw_body ], [ %ew_n, %edge_cb_store ]
  %ecu_b = phi i64 [ %ecu, %edge_cw_body ], [ %ecu_bn, %edge_cb_store ]
  %ew_done = icmp eq i32 %ew, 0
  br i1 %ew_done, label %edge_cw_next, label %edge_cb_chk

edge_cb_chk:
  %ecu_ok = icmp ult i64 %ecu_b, %max_u
  br i1 %ecu_ok, label %edge_cb_store, label %edge_write_open

edge_cb_store:
  %ebit = call i32 @llvm.cttz.i32(i32 %ew, i1 true)
  %ecw32 = trunc i64 %ecw to i32
  %ebase = shl i32 %ecw32, 5
  %ubidx = or i32 %ebase, %ebit
  %fa_dst = getelementptr inbounds i32, ptr %fa_ptr, i64 %ecu_b
  store i32 %ubidx, ptr %fa_dst, align 4
  %ecu_bn = add i64 %ecu_b, 1
  %ew_m1 = sub i32 %ew, 1
  %ew_n = and i32 %ew, %ew_m1
  br label %edge_cb_loop

edge_cw_next:
  %ecu_after = phi i64 [ %ecu, %edge_cw_body ], [ %ecu_b, %edge_cb_loop ]
  %ecw_n = add i64 %ecw, 1
  br label %edge_cw_loop

edge_compact_done:
  %has_u = icmp sgt i64 %ecu, 0
  br i1 %has_u, label %edge_mk_pipe, label %edge_write_open

edge_mk_pipe:
  %ecpci = alloca %VkComputePipelineCreateInfo, align 8
  call ptr @g_memset(ptr %ecpci, i32 0, i64 96)
  %ecp_st = getelementptr inbounds %VkComputePipelineCreateInfo, ptr %ecpci, i32 0, i32 0
  %ecs_st = getelementptr inbounds %VkComputePipelineCreateInfo, ptr %ecpci, i32 0, i32 3, i32 0
  %ecs_sg = getelementptr inbounds %VkComputePipelineCreateInfo, ptr %ecpci, i32 0, i32 3, i32 3
  %ecs_md = getelementptr inbounds %VkComputePipelineCreateInfo, ptr %ecpci, i32 0, i32 3, i32 4
  %ecs_nm = getelementptr inbounds %VkComputePipelineCreateInfo, ptr %ecpci, i32 0, i32 3, i32 5
  %ecp_pl = getelementptr inbounds %VkComputePipelineCreateInfo, ptr %ecpci, i32 0, i32 4
  store i32 29, ptr %ecp_st, align 4
  store i32 18, ptr %ecs_st, align 4
  store i32 32, ptr %ecs_sg, align 4
  store ptr %smod, ptr %ecs_md, align 8
  store ptr @.s_ep_edges, ptr %ecs_nm, align 8
  store ptr %playout, ptr %ecp_pl, align 8
  %pipe_e_p = alloca ptr, align 8
  store ptr null, ptr %pipe_e_p, align 8
  %r_ecp = call i32 @vkCreateComputePipelines(ptr %dev, ptr %pcache, i32 1, ptr %ecpci, ptr null, ptr %pipe_e_p)
  %ok_ecp = icmp eq i32 %r_ecp, 0
  br i1 %ok_ecp, label %edge_dispatch, label %edge_write_open

edge_dispatch:
  %pipe_e = load ptr, ptr %pipe_e_p, align 8
  %ecu32 = trunc i64 %ecu to i32
  %maxe32 = trunc i64 %max_e to i32
  %p_c1 = getelementptr inbounds i32, ptr %ctrl_ptr, i64 1
  %p_c14 = getelementptr inbounds i32, ptr %ctrl_ptr, i64 14
  %p_c15 = getelementptr inbounds i32, ptr %ctrl_ptr, i64 15
  store volatile i32 %ecu32, ptr %ctrl_ptr, align 4
  store volatile i32 %maxe32, ptr %p_c1, align 4
  store volatile i32 0, ptr %p_c14, align 4
  store volatile i32 0, ptr %p_c15, align 4
  call i32 @vkBeginCommandBuffer(ptr %cb1_h, ptr %cbbi)
  call void @vkCmdBindDescriptorSets(ptr %cb1_h, i32 1, ptr %playout, i32 0, i32 1, ptr %dset_p, i32 0, ptr null)
  call void @vkCmdBindPipeline(ptr %cb1_h, i32 1, ptr %pipe_e)
  %ewg0 = add i64 %ecu, 1023
  %ewg1 = lshr i64 %ewg0, 10
  %ewg32 = trunc i64 %ewg1 to i32
  call void @vkCmdDispatch(ptr %cb1_h, i32 %ewg32, i32 1, i32 1)
  %r_ecbe = call i32 @vkEndCommandBuffer(ptr %cb1_h)
  %rse = call i32 @vkQueueSubmit(ptr %queue, i32 1, ptr %si1, ptr null)
  %rwe = call i32 @vkQueueWaitIdle(ptr %queue)
  %evkf0 = or i32 %r_ecbe, %rse
  %evkf1 = or i32 %evkf0, %rwe
  %evk_ok = icmp eq i32 %evkf1, 0
  br i1 %evk_ok, label %edge_read_res, label %edge_vk_fail
edge_vk_fail:
  call void @vkDestroyPipeline(ptr %dev, ptr %pipe_e, ptr null)
  br label %out_exp_fail
edge_read_res:
  %ne32 = load volatile i32, ptr %p_c14, align 4
  %eovf = load volatile i32, ptr %p_c15, align 4
  %ne64 = zext i32 %ne32 to i64
  %e_no_ovf = icmp eq i32 %eovf, 0
  %e_in_cap = icmp ule i64 %ne64, %max_e
  %e_valid = and i1 %e_no_ovf, %e_in_cap
  %ne_fin = select i1 %e_valid, i64 %ne64, i64 0
  store i64 %ne_fin, ptr %n_edges_p, align 8
  call void @vkDestroyPipeline(ptr %dev, ptr %pipe_e, ptr null)
  br label %edge_write_open

edge_write_open:
  %ev_fp = call ptr @g_fopen(ptr %ev_path, ptr @.s_wb_ev)
  %ev_fok = icmp ne ptr %ev_fp, null
  br i1 %ev_fok, label %out_0_ewr, label %out_exp_fail

out_0_ewr:
  %n_edges = load i64, ptr %n_edges_p, align 8
  %ev_hdr = alloca [6 x i64], align 8
  %eh0 = getelementptr inbounds [6 x i64], ptr %ev_hdr, i64 0, i64 0
  %eh1 = getelementptr inbounds [6 x i64], ptr %ev_hdr, i64 0, i64 1
  %eh2 = getelementptr inbounds [6 x i64], ptr %ev_hdr, i64 0, i64 2
  %eh3 = getelementptr inbounds [6 x i64], ptr %ev_hdr, i64 0, i64 3
  %eh4 = getelementptr inbounds [6 x i64], ptr %ev_hdr, i64 0, i64 4
  %eh5 = getelementptr inbounds [6 x i64], ptr %ev_hdr, i64 0, i64 5
  %depth64 = zext i32 %depth to i64
  store i64 5283933728219288369, ptr %eh0, align 8
  store i64 %distinct, ptr %eh1, align 8
  store i64 %generated, ptr %eh2, align 8
  store i64 %depth64, ptr %eh3, align 8
  store i64 %m_vw, ptr %eh4, align 8
  store i64 %n_edges, ptr %eh5, align 8
  %wh = call i64 @g_fwrite(ptr %ev_hdr, i64 8, i64 6, ptr %ev_fp)
  %wh_ok = icmp eq i64 %wh, 6
  %vp_ok = icmp ne ptr %vis_ptr, null
  %w1_ok = and i1 %wh_ok, %vp_ok
  br i1 %w1_ok, label %out_0_ewr2, label %out_0_efail

out_0_ewr2:
  %wv = call i64 @g_fwrite(ptr %vis_ptr, i64 4, i64 %m_vw, ptr %ev_fp)
  %wv_ok = icmp eq i64 %wv, %m_vw
  br i1 %wv_ok, label %out_0_ewr2_ok, label %out_0_efail
out_0_ewr2_ok:
  %has_edg = icmp sgt i64 %n_edges, 0
  br i1 %has_edg, label %out_0_ewr3, label %out_0_ecl

out_0_ewr3:
  %we = call i64 @g_fwrite(ptr %fb_ptr, i64 8, i64 %n_edges, ptr %ev_fp)
  %we_ok = icmp eq i64 %we, %n_edges
  br i1 %we_ok, label %out_0_ecl, label %out_0_efail

out_0_efail:
  call i32 @g_fclose(ptr %ev_fp)
  br label %out_exp_fail

out_exp_fail:
  call void @err_msg(ptr @.s_err_exp)
  br label %out_perf

out_0_ecl:
  call i32 @g_fclose(ptr %ev_fp)
  br label %out_perf

out_0_print:
  call void @gf_print_cstr(ptr @.s_msg_ok)
  call void @gf_print_stats(i64 %generated, i64 %distinct)
  call void @gf_print_depth(i32 %depth)
  br label %out_perf

out_perf:
  %exit_rc = phi i32 [ 75, %out_75 ], [ 152, %out_ovf ], [ 153, %out_zero ], [ 150, %out_vk ], [ 150, %out_exp_fail ], [ 12, %out_12 ], [ 11, %out_11 ], [ 0, %out_0_print ], [ 0, %out_0_ecl ]
  %ms_pos = fcmp ogt double %gpu_ms, 0.000000e+00
  %gen_d = uitofp i64 %generated to double
  %secs = fdiv double %gpu_ms, 1.000000e+03
  %sps = fdiv double %gen_d, %secs
  %msps_r = fdiv double %sps, 1.000000e+06
  %msps = select i1 %ms_pos, double %msps_r, double 0.000000e+00
  %dev_nm = getelementptr inbounds %VkPhysicalDeviceProperties, ptr %dev_props, i32 0, i32 5, i64 0
  call void @gf_print_gpu_tm(double %gpu_ms, double %msps, ptr %dev_nm)
  call i32 @g_fflush(ptr null)

  ; Cleanup Vulkan resources
  call void @vkDestroyCommandPool(ptr %dev, ptr %cpool, ptr null)
  call void @vkDestroyDescriptorPool(ptr %dev, ptr %dpool, ptr null)
  call void @vkDestroyPipeline(ptr %dev, ptr %pipe0, ptr null)
  call void @vkDestroyPipeline(ptr %dev, ptr %pipe1, ptr null)
  call void @vkDestroyPipeline(ptr %dev, ptr %pipe2, ptr null)
  br i1 %is_ss, label %skip_dest_34, label %dest_34
dest_34:
  call void @vkDestroyPipeline(ptr %dev, ptr %pipe3_raw, ptr null)
  call void @vkDestroyPipeline(ptr %dev, ptr %pipe4_raw, ptr null)
  br label %skip_dest_34
skip_dest_34:
  call void @vkDestroyPipelineCache(ptr %dev, ptr %pcache, ptr null)
  call void @vkDestroyPipelineLayout(ptr %dev, ptr %playout, ptr null)
  call void @vkDestroyDescriptorSetLayout(ptr %dev, ptr %dsl, ptr null)
  call void @vkDestroyShaderModule(ptr %dev, ptr %smod, ptr null)
  call void @destroy_buf(ptr %dev, ptr %b_ind)
  call void @destroy_buf(ptr %dev, ptr %b_ctrl)
  call void @destroy_buf(ptr %dev, ptr %b_vis)
  call void @destroy_buf(ptr %dev, ptr %b_fb)
  call void @destroy_buf(ptr %dev, ptr %b_fa)
  call void @vkDestroyDevice(ptr %dev, ptr null)
  call void @vkDestroyInstance(ptr %inst, ptr null)
  ret i32 %exit_rc
}

define internal void @print_gpu_inv_name(ptr %ctrl_ptr, ptr %meta) {
entry:
  %p_c14 = getelementptr inbounds i32, ptr %ctrl_ptr, i64 14
  %inv1 = load volatile i32, ptr %p_c14, align 4
  %has_id = icmp sgt i32 %inv1, 0
  br i1 %has_id, label %find_nm, label %fallback
find_nm:
  %target = sub i32 %inv1, 1
  %base = getelementptr inbounds %GpuMeta, ptr %meta, i32 0, i32 9, i64 0
  %b0 = load i8, ptr %base, align 1
  %has_s = icmp ne i8 %b0, 0
  br i1 %has_s, label %scan, label %fallback
scan:
  br label %sloop
sloop:
  %p = phi ptr [ %base, %scan ], [ %p_nxt, %skip_cma ]
  %idx = phi i32 [ 0, %scan ], [ %nidx, %skip_cma ]
  %c_now = load i8, ptr %p, align 1
  %is_end = icmp eq i8 %c_now, 0
  br i1 %is_end, label %fallback, label %chk_idx
chk_idx:
  %hit = icmp eq i32 %idx, %target
  br i1 %hit, label %meas_init, label %skip_loop
skip_loop:
  %sp = phi ptr [ %p, %chk_idx ], [ %sp_n, %skip_step ]
  %sc = load i8, ptr %sp, align 1
  %sc_end = icmp eq i8 %sc, 0
  br i1 %sc_end, label %fallback, label %skip_chk_cma
skip_chk_cma:
  %sc_cma = icmp eq i8 %sc, 44
  br i1 %sc_cma, label %skip_cma, label %skip_step
skip_step:
  %sp_n = getelementptr inbounds i8, ptr %sp, i64 1
  br label %skip_loop
skip_cma:
  %p_nxt = getelementptr inbounds i8, ptr %sp, i64 1
  %nidx = add i32 %idx, 1
  br label %sloop
meas_init:
  br label %meas_l
meas_l:
  %mp = phi ptr [ %p, %meas_init ], [ %mp_n, %meas_s ]
  %mc = load i8, ptr %mp, align 1
  %m_end = icmp eq i8 %mc, 0
  %m_cma = icmp eq i8 %mc, 44
  %m_stop = or i1 %m_end, %m_cma
  br i1 %m_stop, label %do_print, label %meas_s
meas_s:
  %mp_n = getelementptr inbounds i8, ptr %mp, i64 1
  br label %meas_l
do_print:
  %p_i = ptrtoint ptr %p to i64
  %m_i = ptrtoint ptr %mp to i64
  %len64 = sub i64 %m_i, %p_i
  %len32 = trunc i64 %len64 to i32
  %pos_l = icmp sgt i32 %len32, 0
  br i1 %pos_l, label %print_ok, label %fallback
print_ok:
  call void @gf_print_inv_nm(i32 %len32, ptr %p)
  ret void
fallback:
  call void @gf_print_cstr(ptr @.s_msg_inv)
  ret void
}

define internal void @print_gpu_viol_state(ptr %ctrl_ptr, ptr %meta) {
entry:
  %p_c8 = getelementptr inbounds i32, ptr %ctrl_ptr, i64 8
  %c8 = load volatile i32, ptr %p_c8, align 4
  %has_st = icmp ne i32 %c8, 0
  br i1 %has_st, label %print_hdr, label %done

print_hdr:
  %nv0 = zext i32 %c8 to i64
  %nv_ok = icmp sgt i64 %nv0, 0
  br i1 %nv_ok, label %do_hdr, label %done

do_hdr:
  %nv_hi = icmp sgt i64 %nv0, 256
  %nv = select i1 %nv_hi, i64 256, i64 %nv0
  call void @gf_print_cstr(ptr @.s_viol_hdr)
  %vn_base = getelementptr inbounds %GpuMeta, ptr %meta, i32 0, i32 8, i64 0
  br label %vloop

vloop:
  %k = phi i64 [ 0, %do_hdr ], [ %k_n, %vnext ]
  %cur = phi ptr [ %vn_base, %do_hdr ], [ %cur_n, %vnext ]
  %c_off = add i64 %k, 16
  %vp = getelementptr inbounds i32, ptr %ctrl_ptr, i64 %c_off
  %val = load volatile i32, ptr %vp, align 4
  %ch0 = load i8, ptr %cur, align 1
  %has_nm = icmp ne i8 %ch0, 0
  br i1 %has_nm, label %find_comma, label %print_fb

find_comma:
  %cm = call ptr @g_strchr(ptr %cur, i32 44)
  %has_cm = icmp ne ptr %cm, null
  br i1 %has_cm, label %len_cm, label %len_nul

len_cm:
  %cm_i = ptrtoint ptr %cm to i64
  %cu_i = ptrtoint ptr %cur to i64
  %nlen1 = sub i64 %cm_i, %cu_i
  %nxt1 = getelementptr inbounds i8, ptr %cm, i64 1
  br label %print_nm

len_nul:
  %nlen2 = call i64 @g_strlen(ptr %cur)
  %nxt2 = getelementptr inbounds i8, ptr %cur, i64 %nlen2
  br label %print_nm

print_nm:
  %nlen64 = phi i64 [ %nlen1, %len_cm ], [ %nlen2, %len_nul ]
  %nxt_nm = phi ptr [ %nxt1, %len_cm ], [ %nxt2, %len_nul ]
  %nlen32 = trunc i64 %nlen64 to i32
  call void @gf_print_viol_var(i32 %nlen32, ptr %cur, i32 %val)
  br label %vnext

print_fb:
  call void @gf_print_viol_var_fb(i64 %k, i32 %val)
  br label %vnext

vnext:
  %cur_n = phi ptr [ %nxt_nm, %print_nm ], [ %cur, %print_fb ]
  %k_n = add i64 %k, 1
  %more = icmp slt i64 %k_n, %nv
  br i1 %more, label %vloop, label %done

done:
  ret void
}

; -----------------------------------------------------------------------------
; Vulkan 1.1+ Parallel GPU SMT Solver Dispatch (@run_vulkan_smt)
; -----------------------------------------------------------------------------
define internal i32 @run_vulkan_smt(ptr %spv_path, ptr %cnf_path, ptr %out_path) {
entry:
  %spv_len_p = alloca i64, align 8
  %spv_bytes = call ptr @read_entire_file(ptr %spv_path, ptr %spv_len_p)
  %spv_len = load i64, ptr %spv_len_p, align 8
  %spv_ok = icmp ne ptr %spv_bytes, null
  br i1 %spv_ok, label %rd_cnf, label %fail_early
fail_early:
  ret i32 1

rd_cnf:
  %cnf_sz_p = alloca i64, align 8
  %cnf_raw = call ptr @read_entire_file(ptr %cnf_path, ptr %cnf_sz_p)
  %cnf_ok = icmp ne ptr %cnf_raw, null
  br i1 %cnf_ok, label %parse_hdr, label %fail_spv
fail_spv:
  call void @g_free(ptr %spv_bytes)
  ret i32 1

parse_hdr:
  ; Binary layout: i32 nvars, i32 nclauses, i32 cnf_len, i32 cnf[3..cnf_len-1], i32 fixed[0..nvars]
  %nvars32 = load i32, ptr %cnf_raw, align 4
  %p_clen = getelementptr inbounds i32, ptr %cnf_raw, i64 2
  %cnf_len32 = load i32, ptr %p_clen, align 4
  %nvars64 = sext i32 %nvars32 to i64
  %nvars1 = add i64 %nvars64, 1
  %cnf_len64 = sext i32 %cnf_len32 to i64
  %cnf_bytes = shl i64 %cnf_len64, 2
  %fixed_bytes = shl i64 %nvars1, 2
  %fixed_src = getelementptr inbounds i32, ptr %cnf_raw, i64 %cnf_len64

  ; Choose workgroup count so asgn buffer stays <= 32 MB (256 threads/wg)
  %big_nv = icmp sgt i64 %nvars1, 512
  %wgs = select i1 %big_nv, i32 32, i32 128
  %wgs64 = zext i32 %wgs to i64
  %nthreads = mul i64 %wgs64, 256
  %nthreads32 = trunc i64 %nthreads to i32
  %asgn_el = mul i64 %nthreads, %nvars1
  %asgn_bytes = shl i64 %asgn_el, 2

  ; Check portability enumeration extension (for MoltenVK on macOS)
  %ecnt_p = alloca i32, align 4
  store i32 0, ptr %ecnt_p, align 4
  call i32 @vkEnumerateInstanceExtensionProperties(ptr null, ptr %ecnt_p, ptr null)
  %ecnt = load i32, ptr %ecnt_p, align 4
  %ecnt_u = select i1 true, i32 %ecnt, i32 1
  %ecnt_nz = icmp ugt i32 %ecnt_u, 0
  %ecnt_s = select i1 %ecnt_nz, i32 %ecnt_u, i32 1
  %ecnt64 = zext i32 %ecnt_s to i64
  %exts = call ptr @g_calloc(i64 %ecnt64, i64 260)
  call i32 @vkEnumerateInstanceExtensionProperties(ptr null, ptr %ecnt_p, ptr %exts)
  %ecnt2 = load i32, ptr %ecnt_p, align 4
  %has_e = icmp ugt i32 %ecnt2, 0
  br i1 %has_e, label %pe_loop, label %pe_done
pe_loop:
  %pei = phi i32 [ 0, %parse_hdr ], [ %pei_n, %pe_next ]
  %peh = phi i32 [ 0, %parse_hdr ], [ %peh_n, %pe_next ]
  %pei64 = zext i32 %pei to i64
  %ep_nm = getelementptr inbounds %VkExtensionProperties, ptr %exts, i64 %pei64, i32 0, i64 0
  %ecmp = call i32 @g_strcmp(ptr %ep_nm, ptr @.s_ext_port_enum)
  %ehit = icmp eq i32 %ecmp, 0
  %peh_n = select i1 %ehit, i32 1, i32 %peh
  br label %pe_next
pe_next:
  %pei_n = add i32 %pei, 1
  %pem = icmp ult i32 %pei_n, %ecnt2
  br i1 %pem, label %pe_loop, label %pe_done
pe_done:
  %has_pe = phi i32 [ 0, %parse_hdr ], [ %peh_n, %pe_next ]
  call void @g_free(ptr %exts)

  %app = alloca %VkApplicationInfo, align 8
  call ptr @g_memset(ptr %app, i32 0, i64 48)
  %app_nm = getelementptr inbounds %VkApplicationInfo, ptr %app, i32 0, i32 2
  %app_av = getelementptr inbounds %VkApplicationInfo, ptr %app, i32 0, i32 6
  store ptr @.s_app_name, ptr %app_nm, align 8
  store i32 4202496, ptr %app_av, align 4

  %iexts = alloca [1 x ptr], align 8
  store ptr @.s_ext_port_enum, ptr %iexts, align 8
  %ici = alloca %VkInstanceCreateInfo, align 8
  call ptr @g_memset(ptr %ici, i32 0, i64 64)
  %ici_st = getelementptr inbounds %VkInstanceCreateInfo, ptr %ici, i32 0, i32 0
  %ici_fl = getelementptr inbounds %VkInstanceCreateInfo, ptr %ici, i32 0, i32 2
  %ici_ap = getelementptr inbounds %VkInstanceCreateInfo, ptr %ici, i32 0, i32 3
  %ici_ec = getelementptr inbounds %VkInstanceCreateInfo, ptr %ici, i32 0, i32 6
  %ici_en = getelementptr inbounds %VkInstanceCreateInfo, ptr %ici, i32 0, i32 7
  store i32 1, ptr %ici_st, align 4
  %pe_b = icmp ne i32 %has_pe, 0
  %fl_v = select i1 %pe_b, i32 1, i32 0
  store i32 %fl_v, ptr %ici_fl, align 4
  store ptr %app, ptr %ici_ap, align 8
  store i32 %has_pe, ptr %ici_ec, align 4
  %ie_v = select i1 %pe_b, ptr %iexts, ptr null
  store ptr %ie_v, ptr %ici_en, align 8

  %inst_p = alloca ptr, align 8
  %ri = call i32 @vkCreateInstance(ptr %ici, ptr null, ptr %inst_p)
  %oki = icmp eq i32 %ri, 0
  br i1 %oki, label %pick_dev, label %fail_all
fail_all:
  call void @g_free(ptr %cnf_raw)
  call void @g_free(ptr %spv_bytes)
  ret i32 1

pick_dev:
  %inst = load ptr, ptr %inst_p, align 8
  %dcnt_p = alloca i32, align 4
  store i32 0, ptr %dcnt_p, align 4
  call i32 @vkEnumeratePhysicalDevices(ptr %inst, ptr %dcnt_p, ptr null)
  %dcnt = load i32, ptr %dcnt_p, align 4
  %has_d = icmp ugt i32 %dcnt, 0
  br i1 %has_d, label %get_dev, label %fail_inst
fail_inst:
  call void @vkDestroyInstance(ptr %inst, ptr null)
  br label %fail_all

get_dev:
  %dc64 = zext i32 %dcnt to i64
  %pdevs = call ptr @g_calloc(i64 %dc64, i64 8)
  call i32 @vkEnumeratePhysicalDevices(ptr %inst, ptr %dcnt_p, ptr %pdevs)
  %pdev0 = call ptr @select_vk_pdev(ptr %pdevs, i32 %dcnt)
  call void @g_free(ptr %pdevs)

  %dprops = alloca %VkPhysicalDeviceProperties, align 8
  call void @vkGetPhysicalDeviceProperties(ptr %pdev0, ptr %dprops)
  %dev_name = getelementptr inbounds %VkPhysicalDeviceProperties, ptr %dprops, i32 0, i32 5, i64 0
  %mem_props = alloca %VkPhysicalDeviceMemoryProperties, align 8
  call void @vkGetPhysicalDeviceMemoryProperties(ptr %pdev0, ptr %mem_props)

  ; Find compute queue family
  %qcnt_p = alloca i32, align 4
  store i32 0, ptr %qcnt_p, align 4
  call void @vkGetPhysicalDeviceQueueFamilyProperties(ptr %pdev0, ptr %qcnt_p, ptr null)
  %qcnt = load i32, ptr %qcnt_p, align 4
  %qc64 = zext i32 %qcnt to i64
  %qps = call ptr @g_calloc(i64 %qc64, i64 24)
  call void @vkGetPhysicalDeviceQueueFamilyProperties(ptr %pdev0, ptr %qcnt_p, ptr %qps)
  br label %qloop
qloop:
  %qi = phi i32 [ 0, %get_dev ], [ %qi_n, %qnext ]
  %qi64 = zext i32 %qi to i64
  %qfl_p = getelementptr inbounds %VkQueueFamilyProperties, ptr %qps, i64 %qi64, i32 0
  %qfl = load i32, ptr %qfl_p, align 4
  %is_c = and i32 %qfl, 2
  %hit_c = icmp ne i32 %is_c, 0
  br i1 %hit_c, label %qfound, label %qnext
qnext:
  %qi_n = add i32 %qi, 1
  %qm = icmp ult i32 %qi_n, %qcnt
  br i1 %qm, label %qloop, label %qfound_0
qfound_0:
  br label %qfound
qfound:
  %cqf = phi i32 [ %qi, %qloop ], [ 0, %qfound_0 ]
  call void @g_free(ptr %qps)

  ; Check portability subset device extension
  %decnt_p = alloca i32, align 4
  store i32 0, ptr %decnt_p, align 4
  call i32 @vkEnumerateDeviceExtensionProperties(ptr %pdev0, ptr null, ptr %decnt_p, ptr null)
  %decnt = load i32, ptr %decnt_p, align 4
  %decnt_nz = icmp ugt i32 %decnt, 0
  %decnt_u = select i1 %decnt_nz, i32 %decnt, i32 1
  %dec64 = zext i32 %decnt_u to i64
  %dexts = call ptr @g_calloc(i64 %dec64, i64 260)
  call i32 @vkEnumerateDeviceExtensionProperties(ptr %pdev0, ptr null, ptr %decnt_p, ptr %dexts)
  %decnt2 = load i32, ptr %decnt_p, align 4
  %has_de = icmp ugt i32 %decnt2, 0
  br i1 %has_de, label %de_loop, label %de_done
de_loop:
  %dei = phi i32 [ 0, %qfound ], [ %dei_n, %de_next ]
  %deh = phi i32 [ 0, %qfound ], [ %deh_n, %de_next ]
  %dei64 = zext i32 %dei to i64
  %dep_nm = getelementptr inbounds %VkExtensionProperties, ptr %dexts, i64 %dei64, i32 0, i64 0
  %decmp = call i32 @g_strcmp(ptr %dep_nm, ptr @.s_ext_port_sub)
  %dehit = icmp eq i32 %decmp, 0
  %deh_n = select i1 %dehit, i32 1, i32 %deh
  br label %de_next
de_next:
  %dei_n = add i32 %dei, 1
  %dem = icmp ult i32 %dei_n, %decnt2
  br i1 %dem, label %de_loop, label %de_done
de_done:
  %has_ps = phi i32 [ 0, %qfound ], [ %deh_n, %de_next ]
  call void @g_free(ptr %dexts)

  %prio = alloca float, align 4
  store float 1.000000e+00, ptr %prio, align 4
  %qci = alloca %VkDeviceQueueCreateInfo, align 8
  call ptr @g_memset(ptr %qci, i32 0, i64 40)
  %qci_st = getelementptr inbounds %VkDeviceQueueCreateInfo, ptr %qci, i32 0, i32 0
  %qci_qf = getelementptr inbounds %VkDeviceQueueCreateInfo, ptr %qci, i32 0, i32 3
  %qci_qc = getelementptr inbounds %VkDeviceQueueCreateInfo, ptr %qci, i32 0, i32 4
  %qci_qp = getelementptr inbounds %VkDeviceQueueCreateInfo, ptr %qci, i32 0, i32 5
  store i32 2, ptr %qci_st, align 4
  store i32 %cqf, ptr %qci_qf, align 4
  store i32 1, ptr %qci_qc, align 4
  store ptr %prio, ptr %qci_qp, align 8

  %dext_arr = alloca [1 x ptr], align 8
  store ptr @.s_ext_port_sub, ptr %dext_arr, align 8
  %dci = alloca %VkDeviceCreateInfo, align 8
  call ptr @g_memset(ptr %dci, i32 0, i64 72)
  %dci_st = getelementptr inbounds %VkDeviceCreateInfo, ptr %dci, i32 0, i32 0
  %dci_qc = getelementptr inbounds %VkDeviceCreateInfo, ptr %dci, i32 0, i32 3
  %dci_qp = getelementptr inbounds %VkDeviceCreateInfo, ptr %dci, i32 0, i32 4
  %dci_ec = getelementptr inbounds %VkDeviceCreateInfo, ptr %dci, i32 0, i32 7
  %dci_en = getelementptr inbounds %VkDeviceCreateInfo, ptr %dci, i32 0, i32 8
  store i32 3, ptr %dci_st, align 4
  store i32 1, ptr %dci_qc, align 4
  store ptr %qci, ptr %dci_qp, align 8
  store i32 %has_ps, ptr %dci_ec, align 4
  %ps_b = icmp ne i32 %has_ps, 0
  %de_v = select i1 %ps_b, ptr %dext_arr, ptr null
  store ptr %de_v, ptr %dci_en, align 8

  %dev_p = alloca ptr, align 8
  %rd = call i32 @vkCreateDevice(ptr %pdev0, ptr %dci, ptr null, ptr %dev_p)
  %okd = icmp eq i32 %rd, 0
  br i1 %okd, label %mk_bufs, label %fail_inst

mk_bufs:
  %dev = load ptr, ptr %dev_p, align 8
  %queue_p = alloca ptr, align 8
  call void @vkGetDeviceQueue(ptr %dev, i32 %cqf, i32 0, ptr %queue_p)
  %queue = load ptr, ptr %queue_p, align 8

  %b_cnf  = alloca %GpuBuf, align 8
  %b_fix  = alloca %GpuBuf, align 8
  %b_asgn = alloca %GpuBuf, align 8
  %b_res  = alloca %GpuBuf, align 8
  %c0 = call i32 @create_buf(ptr %dev, ptr %mem_props, i64 %cnf_bytes,   i32 32, i32 1, ptr %b_cnf)
  %c1 = call i32 @create_buf(ptr %dev, ptr %mem_props, i64 %fixed_bytes, i32 32, i32 1, ptr %b_fix)
  %c2 = call i32 @create_buf(ptr %dev, ptr %mem_props, i64 %asgn_bytes,  i32 32, i32 0, ptr %b_asgn)
  %c3 = call i32 @create_buf(ptr %dev, ptr %mem_props, i64 %fixed_bytes, i32 32, i32 1, ptr %b_res)
  %ce1 = or i32 %c0, %c1
  %ce2 = or i32 %c2, %c3
  %ce  = or i32 %ce1, %ce2
  %cok = icmp eq i32 %ce, 0
  br i1 %cok, label %upload_data, label %fail_inst

upload_data:
  %p_m0 = getelementptr inbounds %GpuBuf, ptr %b_cnf, i32 0, i32 3
  %m0 = load ptr, ptr %p_m0, align 8
  call ptr @g_memcpy(ptr %m0, ptr %cnf_raw, i64 %cnf_bytes)
  %p_m1 = getelementptr inbounds %GpuBuf, ptr %b_fix, i32 0, i32 3
  %m1 = load ptr, ptr %p_m1, align 8
  call ptr @g_memcpy(ptr %m1, ptr %fixed_src, i64 %fixed_bytes)
  %p_m3 = getelementptr inbounds %GpuBuf, ptr %b_res, i32 0, i32 3
  %m3 = load ptr, ptr %p_m3, align 8
  call ptr @g_memset(ptr %m3, i32 0, i64 %fixed_bytes)
  call void @g_free(ptr %cnf_raw)

  ; Create shader module + 4-binding descriptor set + compute pipeline
  %smci = alloca %VkShaderModuleCreateInfo, align 8
  call ptr @g_memset(ptr %smci, i32 0, i64 40)
  %sm_st = getelementptr inbounds %VkShaderModuleCreateInfo, ptr %smci, i32 0, i32 0
  %sm_sz = getelementptr inbounds %VkShaderModuleCreateInfo, ptr %smci, i32 0, i32 4
  %sm_cd = getelementptr inbounds %VkShaderModuleCreateInfo, ptr %smci, i32 0, i32 5
  store i32 16, ptr %sm_st, align 4
  store i64 %spv_len, ptr %sm_sz, align 8
  store ptr %spv_bytes, ptr %sm_cd, align 8
  %smod_p = alloca ptr, align 8
  %rsm = call i32 @vkCreateShaderModule(ptr %dev, ptr %smci, ptr null, ptr %smod_p)
  call void @g_free(ptr %spv_bytes)
  %oksm = icmp eq i32 %rsm, 0
  br i1 %oksm, label %mk_pipe, label %fail_dev
fail_dev:
  call void @vkDestroyDevice(ptr %dev, ptr null)
  call void @vkDestroyInstance(ptr %inst, ptr null)
  ret i32 1

mk_pipe:
  %smod = load ptr, ptr %smod_p, align 8
  %bnds = alloca [4 x %VkDescriptorSetLayoutBinding], align 8
  call ptr @g_memset(ptr %bnds, i32 0, i64 96)
  br label %bloop
bloop:
  %bi = phi i32 [ 0, %mk_pipe ], [ %bi_n, %bloop ]
  %bi64 = zext i32 %bi to i64
  %bp0 = getelementptr inbounds [4 x %VkDescriptorSetLayoutBinding], ptr %bnds, i64 0, i64 %bi64, i32 0
  %bp1 = getelementptr inbounds [4 x %VkDescriptorSetLayoutBinding], ptr %bnds, i64 0, i64 %bi64, i32 1
  %bp2 = getelementptr inbounds [4 x %VkDescriptorSetLayoutBinding], ptr %bnds, i64 0, i64 %bi64, i32 2
  %bp3 = getelementptr inbounds [4 x %VkDescriptorSetLayoutBinding], ptr %bnds, i64 0, i64 %bi64, i32 3
  store i32 %bi, ptr %bp0, align 4
  store i32 7, ptr %bp1, align 4
  store i32 1, ptr %bp2, align 4
  store i32 32, ptr %bp3, align 4
  %bi_n = add i32 %bi, 1
  %bmore = icmp ult i32 %bi_n, 4
  br i1 %bmore, label %bloop, label %dsl_done

dsl_done:
  %dslci = alloca %VkDescriptorSetLayoutCreateInfo, align 8
  call ptr @g_memset(ptr %dslci, i32 0, i64 32)
  %dsl_st = getelementptr inbounds %VkDescriptorSetLayoutCreateInfo, ptr %dslci, i32 0, i32 0
  %dsl_bc = getelementptr inbounds %VkDescriptorSetLayoutCreateInfo, ptr %dslci, i32 0, i32 3
  %dsl_bp = getelementptr inbounds %VkDescriptorSetLayoutCreateInfo, ptr %dslci, i32 0, i32 4
  store i32 32, ptr %dsl_st, align 4
  store i32 4, ptr %dsl_bc, align 4
  store ptr %bnds, ptr %dsl_bp, align 8
  %dsl_p = alloca ptr, align 8
  call i32 @vkCreateDescriptorSetLayout(ptr %dev, ptr %dslci, ptr null, ptr %dsl_p)
  %dsl = load ptr, ptr %dsl_p, align 8

  %plci = alloca %VkPipelineLayoutCreateInfo, align 8
  call ptr @g_memset(ptr %plci, i32 0, i64 48)
  %pl_st = getelementptr inbounds %VkPipelineLayoutCreateInfo, ptr %plci, i32 0, i32 0
  %pl_sc = getelementptr inbounds %VkPipelineLayoutCreateInfo, ptr %plci, i32 0, i32 3
  %pl_sp = getelementptr inbounds %VkPipelineLayoutCreateInfo, ptr %plci, i32 0, i32 4
  store i32 30, ptr %pl_st, align 4
  store i32 1, ptr %pl_sc, align 4
  store ptr %dsl_p, ptr %pl_sp, align 8
  %play_p = alloca ptr, align 8
  call i32 @vkCreatePipelineLayout(ptr %dev, ptr %plci, ptr null, ptr %play_p)
  %play = load ptr, ptr %play_p, align 8

  %cpci = alloca %VkComputePipelineCreateInfo, align 8
  call ptr @g_memset(ptr %cpci, i32 0, i64 96)
  %cp_st = getelementptr inbounds %VkComputePipelineCreateInfo, ptr %cpci, i32 0, i32 0
  %cp_ss = getelementptr inbounds %VkComputePipelineCreateInfo, ptr %cpci, i32 0, i32 3, i32 0
  %cp_sg = getelementptr inbounds %VkComputePipelineCreateInfo, ptr %cpci, i32 0, i32 3, i32 3
  %cp_sm = getelementptr inbounds %VkComputePipelineCreateInfo, ptr %cpci, i32 0, i32 3, i32 4
  %cp_sn = getelementptr inbounds %VkComputePipelineCreateInfo, ptr %cpci, i32 0, i32 3, i32 5
  %cp_ly = getelementptr inbounds %VkComputePipelineCreateInfo, ptr %cpci, i32 0, i32 4
  store i32 29, ptr %cp_st, align 4
  store i32 18, ptr %cp_ss, align 4
  store i32 32, ptr %cp_sg, align 4
  store ptr %smod, ptr %cp_sm, align 8
  store ptr @.s_smt_entry, ptr %cp_sn, align 8
  store ptr %play, ptr %cp_ly, align 8
  %pipe_p = alloca ptr, align 8
  %rcp = call i32 @vkCreateComputePipelines(ptr %dev, ptr null, i32 1, ptr %cpci, ptr null, ptr %pipe_p)
  %okcp = icmp eq i32 %rcp, 0
  br i1 %okcp, label %mk_dset, label %fail_dev

mk_dset:
  %pipe = load ptr, ptr %pipe_p, align 8
  %psz = alloca %VkDescriptorPoolSize, align 4
  %psz_t = getelementptr inbounds %VkDescriptorPoolSize, ptr %psz, i32 0, i32 0
  %psz_c = getelementptr inbounds %VkDescriptorPoolSize, ptr %psz, i32 0, i32 1
  store i32 7, ptr %psz_t, align 4
  store i32 4, ptr %psz_c, align 4
  %dpci = alloca %VkDescriptorPoolCreateInfo, align 8
  call ptr @g_memset(ptr %dpci, i32 0, i64 40)
  %dp_st = getelementptr inbounds %VkDescriptorPoolCreateInfo, ptr %dpci, i32 0, i32 0
  %dp_ms = getelementptr inbounds %VkDescriptorPoolCreateInfo, ptr %dpci, i32 0, i32 3
  %dp_pc = getelementptr inbounds %VkDescriptorPoolCreateInfo, ptr %dpci, i32 0, i32 4
  %dp_pp = getelementptr inbounds %VkDescriptorPoolCreateInfo, ptr %dpci, i32 0, i32 5
  store i32 33, ptr %dp_st, align 4
  store i32 1, ptr %dp_ms, align 4
  store i32 1, ptr %dp_pc, align 4
  store ptr %psz, ptr %dp_pp, align 8
  %dpool_p = alloca ptr, align 8
  %r_dp = call i32 @vkCreateDescriptorPool(ptr %dev, ptr %dpci, ptr null, ptr %dpool_p)
  %ok_dp = icmp eq i32 %r_dp, 0
  br i1 %ok_dp, label %dp_ok, label %dp_fail_smt
dp_fail_smt:
  call void @err_msg(ptr @.s_err_vk)
  ret i32 1
dp_ok:
  %dpool = load ptr, ptr %dpool_p, align 8

  %dsai = alloca %VkDescriptorSetAllocateInfo, align 8
  call ptr @g_memset(ptr %dsai, i32 0, i64 40)
  %da_st = getelementptr inbounds %VkDescriptorSetAllocateInfo, ptr %dsai, i32 0, i32 0
  %da_dp = getelementptr inbounds %VkDescriptorSetAllocateInfo, ptr %dsai, i32 0, i32 2
  %da_sc = getelementptr inbounds %VkDescriptorSetAllocateInfo, ptr %dsai, i32 0, i32 3
  %da_sl = getelementptr inbounds %VkDescriptorSetAllocateInfo, ptr %dsai, i32 0, i32 4
  store i32 34, ptr %da_st, align 4
  store ptr %dpool, ptr %da_dp, align 8
  store i32 1, ptr %da_sc, align 4
  store ptr %dsl_p, ptr %da_sl, align 8
  %dset_p = alloca ptr, align 8
  call i32 @vkAllocateDescriptorSets(ptr %dev, ptr %dsai, ptr %dset_p)
  %dset = load ptr, ptr %dset_p, align 8

  ; Update 4 descriptor buffer bindings
  %dbis = alloca [4 x %VkDescriptorBufferInfo], align 8
  %wds  = alloca [4 x %VkWriteDescriptorSet], align 8
  call ptr @g_memset(ptr %wds, i32 0, i64 256)
  %bufs = alloca [4 x ptr], align 8
  %szs  = alloca [4 x i64], align 8
  %h0 = load ptr, ptr %b_cnf, align 8
  %h1 = load ptr, ptr %b_fix, align 8
  %h2 = load ptr, ptr %b_asgn, align 8
  %h3 = load ptr, ptr %b_res, align 8
  store ptr %h0, ptr %bufs, align 8
  %bu1 = getelementptr inbounds [4 x ptr], ptr %bufs, i64 0, i64 1
  %bu2 = getelementptr inbounds [4 x ptr], ptr %bufs, i64 0, i64 2
  %bu3 = getelementptr inbounds [4 x ptr], ptr %bufs, i64 0, i64 3
  store ptr %h1, ptr %bu1, align 8
  store ptr %h2, ptr %bu2, align 8
  store ptr %h3, ptr %bu3, align 8
  store i64 %cnf_bytes, ptr %szs, align 8
  %sz1 = getelementptr inbounds [4 x i64], ptr %szs, i64 0, i64 1
  %sz2 = getelementptr inbounds [4 x i64], ptr %szs, i64 0, i64 2
  %sz3 = getelementptr inbounds [4 x i64], ptr %szs, i64 0, i64 3
  store i64 %fixed_bytes, ptr %sz1, align 8
  store i64 %asgn_bytes,  ptr %sz2, align 8
  store i64 %fixed_bytes, ptr %sz3, align 8
  br label %wloop
wloop:
  %wi = phi i32 [ 0, %dp_ok ], [ %wi_n, %wloop ]
  %wi64 = zext i32 %wi to i64
  %bp = getelementptr inbounds [4 x ptr], ptr %bufs, i64 0, i64 %wi64
  %bh = load ptr, ptr %bp, align 8
  %sp = getelementptr inbounds [4 x i64], ptr %szs, i64 0, i64 %wi64
  %bsz = load i64, ptr %sp, align 8
  %dbi = getelementptr inbounds [4 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 %wi64
  %dbi_b = getelementptr inbounds %VkDescriptorBufferInfo, ptr %dbi, i32 0, i32 0
  %dbi_o = getelementptr inbounds %VkDescriptorBufferInfo, ptr %dbi, i32 0, i32 1
  %dbi_r = getelementptr inbounds %VkDescriptorBufferInfo, ptr %dbi, i32 0, i32 2
  store ptr %bh, ptr %dbi_b, align 8
  store i64 0, ptr %dbi_o, align 8
  store i64 %bsz, ptr %dbi_r, align 8
  %wd = getelementptr inbounds [4 x %VkWriteDescriptorSet], ptr %wds, i64 0, i64 %wi64
  %wd_st = getelementptr inbounds %VkWriteDescriptorSet, ptr %wd, i32 0, i32 0
  %wd_ds = getelementptr inbounds %VkWriteDescriptorSet, ptr %wd, i32 0, i32 2
  %wd_db = getelementptr inbounds %VkWriteDescriptorSet, ptr %wd, i32 0, i32 3
  %wd_dc = getelementptr inbounds %VkWriteDescriptorSet, ptr %wd, i32 0, i32 5
  %wd_dt = getelementptr inbounds %VkWriteDescriptorSet, ptr %wd, i32 0, i32 6
  %wd_bi = getelementptr inbounds %VkWriteDescriptorSet, ptr %wd, i32 0, i32 8
  store i32 35, ptr %wd_st, align 4
  store ptr %dset, ptr %wd_ds, align 8
  store i32 %wi, ptr %wd_db, align 4
  store i32 1, ptr %wd_dc, align 4
  store i32 7, ptr %wd_dt, align 4
  store ptr %dbi, ptr %wd_bi, align 8
  %wi_n = add i32 %wi, 1
  %wmore = icmp ult i32 %wi_n, 4
  br i1 %wmore, label %wloop, label %record_cmd

record_cmd:
  call void @vkUpdateDescriptorSets(ptr %dev, i32 4, ptr %wds, i32 0, ptr null)
  %cpool_ci = alloca %VkCommandPoolCreateInfo, align 8
  call ptr @g_memset(ptr %cpool_ci, i32 0, i64 24)
  %cpc_st = getelementptr inbounds %VkCommandPoolCreateInfo, ptr %cpool_ci, i32 0, i32 0
  %cpc_qf = getelementptr inbounds %VkCommandPoolCreateInfo, ptr %cpool_ci, i32 0, i32 3
  store i32 39, ptr %cpc_st, align 4
  store i32 %cqf, ptr %cpc_qf, align 4
  %cpool_p = alloca ptr, align 8
  call i32 @vkCreateCommandPool(ptr %dev, ptr %cpool_ci, ptr null, ptr %cpool_p)
  %cpool = load ptr, ptr %cpool_p, align 8

  %cbai = alloca %VkCommandBufferAllocateInfo, align 8
  call ptr @g_memset(ptr %cbai, i32 0, i64 32)
  %cba_st = getelementptr inbounds %VkCommandBufferAllocateInfo, ptr %cbai, i32 0, i32 0
  %cba_cp = getelementptr inbounds %VkCommandBufferAllocateInfo, ptr %cbai, i32 0, i32 2
  %cba_cc = getelementptr inbounds %VkCommandBufferAllocateInfo, ptr %cbai, i32 0, i32 4
  store i32 40, ptr %cba_st, align 4
  store ptr %cpool, ptr %cba_cp, align 8
  store i32 1, ptr %cba_cc, align 4
  %cb_p = alloca ptr, align 8
  call i32 @vkAllocateCommandBuffers(ptr %dev, ptr %cbai, ptr %cb_p)
  %cb = load ptr, ptr %cb_p, align 8

  %cbbi = alloca %VkCommandBufferBeginInfo, align 8
  call ptr @g_memset(ptr %cbbi, i32 0, i64 32)
  %cbb_st = getelementptr inbounds %VkCommandBufferBeginInfo, ptr %cbbi, i32 0, i32 0
  %cbb_fl = getelementptr inbounds %VkCommandBufferBeginInfo, ptr %cbbi, i32 0, i32 2
  store i32 42, ptr %cbb_st, align 4
  store i32 1, ptr %cbb_fl, align 4
  call i32 @vkBeginCommandBuffer(ptr %cb, ptr %cbbi)
  call void @vkCmdBindPipeline(ptr %cb, i32 1, ptr %pipe)
  call void @vkCmdBindDescriptorSets(ptr %cb, i32 1, ptr %play, i32 0, i32 1, ptr %dset_p, i32 0, ptr null)
  call void @vkCmdDispatch(ptr %cb, i32 %wgs, i32 1, i32 1)
  call i32 @vkEndCommandBuffer(ptr %cb)

  %t0 = call double @now_ms()
  %si = alloca %VkSubmitInfo, align 8
  call ptr @g_memset(ptr %si, i32 0, i64 72)
  %si_st = getelementptr inbounds %VkSubmitInfo, ptr %si, i32 0, i32 0
  %si_cc = getelementptr inbounds %VkSubmitInfo, ptr %si, i32 0, i32 5
  %si_cb = getelementptr inbounds %VkSubmitInfo, ptr %si, i32 0, i32 6
  store i32 4, ptr %si_st, align 4
  store i32 1, ptr %si_cc, align 4
  store ptr %cb_p, ptr %si_cb, align 8
  call i32 @vkQueueSubmit(ptr %queue, i32 1, ptr %si, ptr null)
  call i32 @vkQueueWaitIdle(ptr %queue)
  %t1 = call double @now_ms()
  %dt = fsub double %t1, %t0

  %sat_flag = load i32, ptr %m3, align 4
  %is_sat = icmp ne i32 %sat_flag, 0
  %lbl = select i1 %is_sat, ptr @.s_smt_sat, ptr @.s_smt_none
  call void @gf_print_smt_log(i32 %nthreads32, ptr %dev_name, double %dt, ptr %lbl)

  ; Write result buffer to out_path
  %fp = call ptr @g_fopen(ptr %out_path, ptr @.s_wb_mode)
  %fok = icmp ne ptr %fp, null
  br i1 %fok, label %wr_out, label %cleanup
wr_out:
  %nw = call i64 @g_fwrite(ptr %m3, i64 4, i64 %nvars1, ptr %fp)
  %cr = call i32 @g_fclose(ptr %fp)
  %w_ok = icmp eq i64 %nw, %nvars1
  %c_ok = icmp eq i32 %cr, 0
  %wc_ok = and i1 %w_ok, %c_ok
  %w_rc = select i1 %wc_ok, i32 0, i32 1
  br label %cleanup

cleanup:
  %rc = phi i32 [ 1, %record_cmd ], [ %w_rc, %wr_out ]
  call void @vkDestroyCommandPool(ptr %dev, ptr %cpool, ptr null)
  call void @vkDestroyDescriptorPool(ptr %dev, ptr %dpool, ptr null)
  call void @vkDestroyPipeline(ptr %dev, ptr %pipe, ptr null)
  call void @vkDestroyPipelineLayout(ptr %dev, ptr %play, ptr null)
  call void @vkDestroyDescriptorSetLayout(ptr %dev, ptr %dsl, ptr null)
  call void @vkDestroyShaderModule(ptr %dev, ptr %smod, ptr null)
  call void @destroy_buf(ptr %dev, ptr %b_res)
  call void @destroy_buf(ptr %dev, ptr %b_asgn)
  call void @destroy_buf(ptr %dev, ptr %b_fix)
  call void @destroy_buf(ptr %dev, ptr %b_cnf)
  call void @vkDestroyDevice(ptr %dev, ptr null)
  call void @vkDestroyInstance(ptr %inst, ptr null)
  ret i32 %rc
}

; -----------------------------------------------------------------------------
; Out-of-Core Streaming GPU-Expand Co-Processor Daemon (--expand-daemon)
; Maps 256 MiB MAP_SHARED IPC file and serves GPU batch-expand requests for
; 13B-100B+ specs using 256 MiB exact-64-bit GPU hot-cache + 1 bfs_step_ab pipe!
; -----------------------------------------------------------------------------
define internal i32 @run_vulkan_expand_daemon(ptr %spv_path, i64 %hash, ptr %meta, ptr %ipc_path) {
entry:
  %fd_ipc = call i32 @g_open_rw(ptr %ipc_path)
  %fd_bad = icmp slt i32 %fd_ipc, 0
  br i1 %fd_bad, label %ret_err, label %do_mmap

do_mmap:
  %ipc = call ptr @g_mmap_file(i32 %fd_ipc, i64 536870912)
  %ipc_i = ptrtoint ptr %ipc to i64
  %ipc_z = icmp eq i64 %ipc_i, 0
  %ipc_m1 = icmp eq i64 %ipc_i, -1
  %ipc_bad = or i1 %ipc_z, %ipc_m1
  br i1 %ipc_bad, label %close_err, label %vk_init

close_err:
  call i32 @g_close(i32 %fd_ipc)
  br label %ret_err
ret_err:
  ret i32 1

vk_init:
  %p_pw = getelementptr inbounds %GpuMeta, ptr %meta, i32 0, i32 1
  %pw = load i64, ptr %p_pw, align 8
  %sb = shl i64 %pw, 2
  %rec_sz = add i64 %sb, 8
  %max_in = add i64 0, 131072
  %max_out = udiv i64 201326592, %rec_sz
  %in_sz = mul i64 %max_in, %sb
  %out_sz = mul i64 %max_out, %rec_sz
  %vis_sz = add i64 0, 1073741824

  %ecnt_p = alloca i32, align 4
  store i32 0, ptr %ecnt_p, align 4
  call i32 @vkEnumerateInstanceExtensionProperties(ptr null, ptr %ecnt_p, ptr null)
  %ecnt = load i32, ptr %ecnt_p, align 4
  %has_pe_p = alloca i32, align 4
  store i32 0, ptr %has_pe_p, align 4
  %ecnt_pos = icmp ugt i32 %ecnt, 0
  br i1 %ecnt_pos, label %chk_iext, label %mk_inst
chk_iext:
  %ecnt64 = zext i32 %ecnt to i64
  %ebs = mul i64 %ecnt64, 260
  %ebuf = call ptr @g_malloc(i64 %ebs)
  call i32 @vkEnumerateInstanceExtensionProperties(ptr null, ptr %ecnt_p, ptr %ebuf)
  br label %ie_l
ie_l:
  %iei = phi i32 [ 0, %chk_iext ], [ %iei1, %ie_n ]
  %ied = icmp uge i32 %iei, %ecnt
  br i1 %ied, label %ie_f, label %ie_b
ie_b:
  %iei64 = zext i32 %iei to i64
  %ep = getelementptr inbounds %VkExtensionProperties, ptr %ebuf, i64 %iei64, i32 0, i64 0
  %ecmp = call i32 @g_strcmp(ptr %ep, ptr @.s_ext_port_enum)
  %eok = icmp eq i32 %ecmp, 0
  br i1 %eok, label %ie_h, label %ie_n
ie_h:
  store i32 1, ptr %has_pe_p, align 4
  br label %ie_f
ie_n:
  %iei1 = add i32 %iei, 1
  br label %ie_l
ie_f:
  call void @g_free(ptr %ebuf)
  br label %mk_inst

mk_inst:
  %has_pe = load i32, ptr %has_pe_p, align 4
  %app = alloca %VkApplicationInfo, align 8
  call ptr @g_memset(ptr %app, i32 0, i64 48)
  %a0 = getelementptr inbounds %VkApplicationInfo, ptr %app, i32 0, i32 0
  %a2 = getelementptr inbounds %VkApplicationInfo, ptr %app, i32 0, i32 2
  %a6 = getelementptr inbounds %VkApplicationInfo, ptr %app, i32 0, i32 6
  store i32 0, ptr %a0, align 4
  store ptr @.s_app_name, ptr %a2, align 8
  store i32 4202496, ptr %a6, align 4
  %iexts = alloca [1 x ptr], align 8
  store ptr @.s_ext_port_enum, ptr %iexts, align 8
  %ici = alloca %VkInstanceCreateInfo, align 8
  call ptr @g_memset(ptr %ici, i32 0, i64 64)
  %i0 = getelementptr inbounds %VkInstanceCreateInfo, ptr %ici, i32 0, i32 0
  %i2 = getelementptr inbounds %VkInstanceCreateInfo, ptr %ici, i32 0, i32 2
  %i3 = getelementptr inbounds %VkInstanceCreateInfo, ptr %ici, i32 0, i32 3
  %i6 = getelementptr inbounds %VkInstanceCreateInfo, ptr %ici, i32 0, i32 6
  %i7 = getelementptr inbounds %VkInstanceCreateInfo, ptr %ici, i32 0, i32 7
  store i32 1, ptr %i0, align 4
  store i32 %has_pe, ptr %i2, align 4
  store ptr %app, ptr %i3, align 8
  store i32 %has_pe, ptr %i6, align 4
  %pe_b = icmp ne i32 %has_pe, 0
  %iexts_u = select i1 %pe_b, ptr %iexts, ptr null
  store ptr %iexts_u, ptr %i7, align 8
  %inst_p = alloca ptr, align 8
  %ri = call i32 @vkCreateInstance(ptr %ici, ptr null, ptr %inst_p)
  %iok = icmp eq i32 %ri, 0
  br i1 %iok, label %pick_dev, label %err_inst
err_inst:
  call void @gf_print_cstr(ptr @.s_err_vk)
  br label %unmap_err

pick_dev:
  %inst = load ptr, ptr %inst_p, align 8
  %dcnt_p = alloca i32, align 4
  store i32 0, ptr %dcnt_p, align 4
  call i32 @vkEnumeratePhysicalDevices(ptr %inst, ptr %dcnt_p, ptr null)
  %dcnt = load i32, ptr %dcnt_p, align 4
  %dok = icmp ugt i32 %dcnt, 0
  br i1 %dok, label %get_pdevs, label %dest_inst_err
get_pdevs:
  %dcnt64 = zext i32 %dcnt to i64
  %pdsz = shl i64 %dcnt64, 3
  %pdevs = call ptr @g_malloc(i64 %pdsz)
  call i32 @vkEnumeratePhysicalDevices(ptr %inst, ptr %dcnt_p, ptr %pdevs)
  %pdev = call ptr @select_vk_pdev(ptr %pdevs, i32 %dcnt)
  call void @g_free(ptr %pdevs)

  %mem_props = alloca %VkPhysicalDeviceMemoryProperties, align 8
  call void @vkGetPhysicalDeviceMemoryProperties(ptr %pdev, ptr %mem_props)
  %qcnt_p = alloca i32, align 4
  store i32 0, ptr %qcnt_p, align 4
  call void @vkGetPhysicalDeviceQueueFamilyProperties(ptr %pdev, ptr %qcnt_p, ptr null)
  %qcnt = load i32, ptr %qcnt_p, align 4
  %qcnt64 = zext i32 %qcnt to i64
  %qsz = mul i64 %qcnt64, 24
  %qps = call ptr @g_malloc(i64 %qsz)
  call void @vkGetPhysicalDeviceQueueFamilyProperties(ptr %pdev, ptr %qcnt_p, ptr %qps)
  br label %ql
ql:
  %qi = phi i32 [ 0, %get_pdevs ], [ %qi1, %qn ]
  %qd = icmp uge i32 %qi, %qcnt
  br i1 %qd, label %qf_f, label %qb
qb:
  %qi64 = zext i32 %qi to i64
  %qf_p = getelementptr inbounds %VkQueueFamilyProperties, ptr %qps, i64 %qi64, i32 0
  %qfl = load i32, ptr %qf_p, align 4
  %qis = and i32 %qfl, 2
  %qok = icmp ne i32 %qis, 0
  br i1 %qok, label %qf_f, label %qn
qn:
  %qi1 = add i32 %qi, 1
  br label %ql
qf_f:
  %cqf = phi i32 [ 0, %ql ], [ %qi, %qb ]
  call void @g_free(ptr %qps)

  ; Check VK_KHR_portability_subset
  %decnt_p = alloca i32, align 4
  store i32 0, ptr %decnt_p, align 4
  call i32 @vkEnumerateDeviceExtensionProperties(ptr %pdev, ptr null, ptr %decnt_p, ptr null)
  %decnt = load i32, ptr %decnt_p, align 4
  %has_ps_p = alloca i32, align 4
  store i32 0, ptr %has_ps_p, align 4
  %de_pos = icmp ugt i32 %decnt, 0
  br i1 %de_pos, label %chk_de, label %mk_dev
chk_de:
  %de64 = zext i32 %decnt to i64
  %debs = mul i64 %de64, 260
  %debuf = call ptr @g_malloc(i64 %debs)
  call i32 @vkEnumerateDeviceExtensionProperties(ptr %pdev, ptr null, ptr %decnt_p, ptr %debuf)
  br label %de_l
de_l:
  %dei = phi i32 [ 0, %chk_de ], [ %dei1, %de_n ]
  %ded = icmp uge i32 %dei, %decnt
  br i1 %ded, label %de_f, label %de_b
de_b:
  %dei64 = zext i32 %dei to i64
  %dep = getelementptr inbounds %VkExtensionProperties, ptr %debuf, i64 %dei64, i32 0, i64 0
  %decmp = call i32 @g_strcmp(ptr %dep, ptr @.s_ext_port_sub)
  %deok = icmp eq i32 %decmp, 0
  br i1 %deok, label %de_h, label %de_n
de_h:
  store i32 1, ptr %has_ps_p, align 4
  br label %de_f
de_n:
  %dei1 = add i32 %dei, 1
  br label %de_l
de_f:
  call void @g_free(ptr %debuf)
  br label %mk_dev

mk_dev:
  %has_ps = load i32, ptr %has_ps_p, align 4
  %prio = alloca float, align 4
  store float 1.000000e+00, ptr %prio, align 4
  %dqci = alloca %VkDeviceQueueCreateInfo, align 8
  call ptr @g_memset(ptr %dqci, i32 0, i64 40)
  %dq0 = getelementptr inbounds %VkDeviceQueueCreateInfo, ptr %dqci, i32 0, i32 0
  %dq3 = getelementptr inbounds %VkDeviceQueueCreateInfo, ptr %dqci, i32 0, i32 3
  %dq4 = getelementptr inbounds %VkDeviceQueueCreateInfo, ptr %dqci, i32 0, i32 4
  %dq5 = getelementptr inbounds %VkDeviceQueueCreateInfo, ptr %dqci, i32 0, i32 5
  store i32 2, ptr %dq0, align 4
  store i32 %cqf, ptr %dq3, align 4
  store i32 1, ptr %dq4, align 4
  store ptr %prio, ptr %dq5, align 8
  %dexts = alloca [1 x ptr], align 8
  store ptr @.s_ext_port_sub, ptr %dexts, align 8
  %avail_feats = alloca [55 x i32], align 4
  %feats = alloca [55 x i32], align 4
  call ptr @g_memset(ptr %avail_feats, i32 0, i64 220)
  call ptr @g_memset(ptr %feats, i32 0, i64 220)
  call void @vkGetPhysicalDeviceFeatures(ptr %pdev, ptr %avail_feats)
  %av_i64_p = getelementptr inbounds [55 x i32], ptr %avail_feats, i64 0, i64 49
  %fi64_p = getelementptr inbounds [55 x i32], ptr %feats, i64 0, i64 49
  %has_i64 = load i32, ptr %av_i64_p, align 4
  store i32 %has_i64, ptr %fi64_p, align 4 ; shaderInt64 if supported
  %dci = alloca %VkDeviceCreateInfo, align 8
  call ptr @g_memset(ptr %dci, i32 0, i64 72)
  %dc0 = getelementptr inbounds %VkDeviceCreateInfo, ptr %dci, i32 0, i32 0
  %dc3 = getelementptr inbounds %VkDeviceCreateInfo, ptr %dci, i32 0, i32 3
  %dc4 = getelementptr inbounds %VkDeviceCreateInfo, ptr %dci, i32 0, i32 4
  %dc7 = getelementptr inbounds %VkDeviceCreateInfo, ptr %dci, i32 0, i32 7
  %dc8 = getelementptr inbounds %VkDeviceCreateInfo, ptr %dci, i32 0, i32 8
  %dc9 = getelementptr inbounds %VkDeviceCreateInfo, ptr %dci, i32 0, i32 9
  store i32 3, ptr %dc0, align 4
  store i32 1, ptr %dc3, align 4
  store ptr %dqci, ptr %dc4, align 8
  store i32 %has_ps, ptr %dc7, align 4
  %ps_b = icmp ne i32 %has_ps, 0
  %dexts_u = select i1 %ps_b, ptr %dexts, ptr null
  store ptr %dexts_u, ptr %dc8, align 8
  store ptr %feats, ptr %dc9, align 8
  %dev_p = alloca ptr, align 8
  %rd = call i32 @vkCreateDevice(ptr %pdev, ptr %dci, ptr null, ptr %dev_p)
  %dev_ok = icmp eq i32 %rd, 0
  br i1 %dev_ok, label %mk_bufs, label %dest_inst_err

mk_bufs:
  %dev = load ptr, ptr %dev_p, align 8
  %q_p = alloca ptr, align 8
  call void @vkGetDeviceQueue(ptr %dev, i32 %cqf, i32 0, ptr %q_p)
  %queue = load ptr, ptr %q_p, align 8

  %b_in   = alloca %GpuBuf, align 8
  %b_out  = alloca %GpuBuf, align 8
  %b_vis  = alloca %GpuBuf, align 8
  %b_ctrl = alloca %GpuBuf, align 8
  %b_ind  = alloca %GpuBuf, align 8
  %r0 = call i32 @create_buf(ptr %dev, ptr %mem_props, i64 %in_sz,  i32 34,  i32 1, ptr %b_in)
  %r1 = call i32 @create_buf(ptr %dev, ptr %mem_props, i64 %out_sz, i32 34,  i32 1, ptr %b_out)
  %r2 = call i32 @create_buf(ptr %dev, ptr %mem_props, i64 %vis_sz, i32 34,  i32 0, ptr %b_vis)
  %r3 = call i32 @create_buf(ptr %dev, ptr %mem_props, i64 640,     i32 34,  i32 1, ptr %b_ctrl)
  %r4 = call i32 @create_buf(ptr %dev, ptr %mem_props, i64 16,      i32 290, i32 1, ptr %b_ind)
  %r01 = or i32 %r0, %r1
  %r23 = or i32 %r2, %r3
  %r03 = or i32 %r01, %r23
  %rall = or i32 %r03, %r4
  %bok = icmp eq i32 %rall, 0
  br i1 %bok, label %load_spv, label %dest_dev_err

load_spv:
  %in_mp = getelementptr inbounds %GpuBuf, ptr %b_in, i32 0, i32 3
  %out_mp = getelementptr inbounds %GpuBuf, ptr %b_out, i32 0, i32 3
  %ctrl_mp = getelementptr inbounds %GpuBuf, ptr %b_ctrl, i32 0, i32 3
  %in_ptr = load ptr, ptr %in_mp, align 8
  %out_ptr = load ptr, ptr %out_mp, align 8
  %ctrl_ptr = load ptr, ptr %ctrl_mp, align 8

  %spv_len_p = alloca i64, align 8
  %spv_buf = call ptr @read_entire_file(ptr %spv_path, ptr %spv_len_p)
  %spv_len = load i64, ptr %spv_len_p, align 8
  %spv_ok = icmp ne ptr %spv_buf, null
  br i1 %spv_ok, label %mk_smod, label %dest_bufs_err

mk_smod:
  %smci = alloca %VkShaderModuleCreateInfo, align 8
  call ptr @g_memset(ptr %smci, i32 0, i64 40)
  %sm0 = getelementptr inbounds %VkShaderModuleCreateInfo, ptr %smci, i32 0, i32 0
  %sm3 = getelementptr inbounds %VkShaderModuleCreateInfo, ptr %smci, i32 0, i32 4
  %sm4 = getelementptr inbounds %VkShaderModuleCreateInfo, ptr %smci, i32 0, i32 5
  store i32 16, ptr %sm0, align 4
  store i64 %spv_len, ptr %sm3, align 8
  store ptr %spv_buf, ptr %sm4, align 8
  %smod_p = alloca ptr, align 8
  %rsmod = call i32 @vkCreateShaderModule(ptr %dev, ptr %smci, ptr null, ptr %smod_p)
  call void @g_free(ptr %spv_buf)
  %smok = icmp eq i32 %rsmod, 0
  br i1 %smok, label %mk_pipe, label %dest_bufs_err

mk_pipe:
  %smod = load ptr, ptr %smod_p, align 8
  %binds = alloca [5 x %VkDescriptorSetLayoutBinding], align 8
  call ptr @g_memset(ptr %binds, i32 0, i64 120)
  br label %bl_l
bl_l:
  %bi = phi i32 [ 0, %mk_pipe ], [ %bi1, %bl_l ]
  %bi64 = zext i32 %bi to i64
  %b_0 = getelementptr inbounds [5 x %VkDescriptorSetLayoutBinding], ptr %binds, i64 0, i64 %bi64, i32 0
  %b_1 = getelementptr inbounds [5 x %VkDescriptorSetLayoutBinding], ptr %binds, i64 0, i64 %bi64, i32 1
  %b_2 = getelementptr inbounds [5 x %VkDescriptorSetLayoutBinding], ptr %binds, i64 0, i64 %bi64, i32 2
  %b_3 = getelementptr inbounds [5 x %VkDescriptorSetLayoutBinding], ptr %binds, i64 0, i64 %bi64, i32 3
  store i32 %bi, ptr %b_0, align 4
  store i32 7, ptr %b_1, align 4
  store i32 1, ptr %b_2, align 4
  store i32 32, ptr %b_3, align 4
  %bi1 = add i32 %bi, 1
  %bmore = icmp ult i32 %bi1, 5
  br i1 %bmore, label %bl_l, label %mk_dsl

mk_dsl:
  %dslci = alloca %VkDescriptorSetLayoutCreateInfo, align 8
  call ptr @g_memset(ptr %dslci, i32 0, i64 32)
  %dl0 = getelementptr inbounds %VkDescriptorSetLayoutCreateInfo, ptr %dslci, i32 0, i32 0
  %dl3 = getelementptr inbounds %VkDescriptorSetLayoutCreateInfo, ptr %dslci, i32 0, i32 3
  %dl4 = getelementptr inbounds %VkDescriptorSetLayoutCreateInfo, ptr %dslci, i32 0, i32 4
  store i32 32, ptr %dl0, align 4
  store i32 5, ptr %dl3, align 4
  store ptr %binds, ptr %dl4, align 8
  %dsl_p = alloca ptr, align 8
  call i32 @vkCreateDescriptorSetLayout(ptr %dev, ptr %dslci, ptr null, ptr %dsl_p)
  %dsl = load ptr, ptr %dsl_p, align 8

  %plci = alloca %VkPipelineLayoutCreateInfo, align 8
  call ptr @g_memset(ptr %plci, i32 0, i64 48)
  %pl0 = getelementptr inbounds %VkPipelineLayoutCreateInfo, ptr %plci, i32 0, i32 0
  %pl3 = getelementptr inbounds %VkPipelineLayoutCreateInfo, ptr %plci, i32 0, i32 3
  %pl4 = getelementptr inbounds %VkPipelineLayoutCreateInfo, ptr %plci, i32 0, i32 4
  store i32 30, ptr %pl0, align 4
  store i32 1, ptr %pl3, align 4
  store ptr %dsl_p, ptr %pl4, align 8
  %pl_p = alloca ptr, align 8
  call i32 @vkCreatePipelineLayout(ptr %dev, ptr %plci, ptr null, ptr %pl_p)
  %playout = load ptr, ptr %pl_p, align 8

  ; Load persistent VkPipelineCache (instant warm startup!)
  %vkc_path = alloca [512 x i8], align 1
  %vkc_cdir = call ptr @g_cache_dir()
  call void @gf_fmt_cache_hex(ptr %vkc_path, i64 512, ptr %vkc_cdir, i64 %hash, ptr @.s_ext_vkc)
  %vkc_len_p = alloca i64, align 8
  %vkc_data = call ptr @read_entire_file(ptr %vkc_path, ptr %vkc_len_p)
  %vkc_len = load i64, ptr %vkc_len_p, align 8
  %vkc_had = icmp ne ptr %vkc_data, null
  %pcci = alloca %VkPipelineCacheCreateInfo, align 8
  call ptr @g_memset(ptr %pcci, i32 0, i64 40)
  %pc0 = getelementptr inbounds %VkPipelineCacheCreateInfo, ptr %pcci, i32 0, i32 0
  %pc3 = getelementptr inbounds %VkPipelineCacheCreateInfo, ptr %pcci, i32 0, i32 4
  %pc4 = getelementptr inbounds %VkPipelineCacheCreateInfo, ptr %pcci, i32 0, i32 5
  store i32 17, ptr %pc0, align 4
  %pc_sz = select i1 %vkc_had, i64 %vkc_len, i64 0
  store i64 %pc_sz, ptr %pc3, align 8
  store ptr %vkc_data, ptr %pc4, align 8
  %pcache_p = alloca ptr, align 8
  call i32 @vkCreatePipelineCache(ptr %dev, ptr %pcci, ptr null, ptr %pcache_p)
  br i1 %vkc_had, label %fr_vkc, label %mk_cp
fr_vkc:
  call void @g_free(ptr %vkc_data)
  br label %mk_cp

mk_cp:
  %pcache = load ptr, ptr %pcache_p, align 8
  %cpci = alloca %VkComputePipelineCreateInfo, align 8
  call ptr @g_memset(ptr %cpci, i32 0, i64 96)
  %cp0 = getelementptr inbounds %VkComputePipelineCreateInfo, ptr %cpci, i32 0, i32 0
  %cs0 = getelementptr inbounds %VkComputePipelineCreateInfo, ptr %cpci, i32 0, i32 3, i32 0
  %cs3 = getelementptr inbounds %VkComputePipelineCreateInfo, ptr %cpci, i32 0, i32 3, i32 3
  %cs4 = getelementptr inbounds %VkComputePipelineCreateInfo, ptr %cpci, i32 0, i32 3, i32 4
  %cs5 = getelementptr inbounds %VkComputePipelineCreateInfo, ptr %cpci, i32 0, i32 3, i32 5
  %cp4 = getelementptr inbounds %VkComputePipelineCreateInfo, ptr %cpci, i32 0, i32 4
  store i32 29, ptr %cp0, align 4
  store i32 18, ptr %cs0, align 4
  store i32 32, ptr %cs3, align 4
  store ptr %smod, ptr %cs4, align 8
  store ptr @.s_ep1, ptr %cs5, align 8
  store ptr %playout, ptr %cp4, align 8
  %pipe_p = alloca ptr, align 8
  %rcp = call i32 @vkCreateComputePipelines(ptr %dev, ptr %pcache, i32 1, ptr %cpci, ptr null, ptr %pipe_p)
  %cpok = icmp eq i32 %rcp, 0
  br i1 %cpok, label %mk_ds, label %dest_bufs_err

mk_ds:
  %pipe = load ptr, ptr %pipe_p, align 8
  %dps = alloca %VkDescriptorPoolSize, align 4
  %dps0 = getelementptr inbounds %VkDescriptorPoolSize, ptr %dps, i32 0, i32 0
  %dps1 = getelementptr inbounds %VkDescriptorPoolSize, ptr %dps, i32 0, i32 1
  store i32 7, ptr %dps0, align 4
  store i32 5, ptr %dps1, align 4
  %dpci = alloca %VkDescriptorPoolCreateInfo, align 8
  call ptr @g_memset(ptr %dpci, i32 0, i64 40)
  %dp0 = getelementptr inbounds %VkDescriptorPoolCreateInfo, ptr %dpci, i32 0, i32 0
  %dp3 = getelementptr inbounds %VkDescriptorPoolCreateInfo, ptr %dpci, i32 0, i32 3
  %dp4 = getelementptr inbounds %VkDescriptorPoolCreateInfo, ptr %dpci, i32 0, i32 4
  %dp5 = getelementptr inbounds %VkDescriptorPoolCreateInfo, ptr %dpci, i32 0, i32 5
  store i32 33, ptr %dp0, align 4
  store i32 1, ptr %dp3, align 4
  store i32 1, ptr %dp4, align 4
  store ptr %dps, ptr %dp5, align 8
  %dpool_p = alloca ptr, align 8
  %r_dp = call i32 @vkCreateDescriptorPool(ptr %dev, ptr %dpci, ptr null, ptr %dpool_p)
  %ok_dp = icmp eq i32 %r_dp, 0
  br i1 %ok_dp, label %dp_ok, label %dest_bufs_err
dp_ok:
  %dpool = load ptr, ptr %dpool_p, align 8

  %dsai = alloca %VkDescriptorSetAllocateInfo, align 8
  call ptr @g_memset(ptr %dsai, i32 0, i64 40)
  %da0 = getelementptr inbounds %VkDescriptorSetAllocateInfo, ptr %dsai, i32 0, i32 0
  %da2 = getelementptr inbounds %VkDescriptorSetAllocateInfo, ptr %dsai, i32 0, i32 2
  %da3 = getelementptr inbounds %VkDescriptorSetAllocateInfo, ptr %dsai, i32 0, i32 3
  %da4 = getelementptr inbounds %VkDescriptorSetAllocateInfo, ptr %dsai, i32 0, i32 4
  store i32 34, ptr %da0, align 4
  store ptr %dpool, ptr %da2, align 8
  store i32 1, ptr %da3, align 4
  store ptr %dsl_p, ptr %da4, align 8
  %dset_p = alloca ptr, align 8
  call i32 @vkAllocateDescriptorSets(ptr %dev, ptr %dsai, ptr %dset_p)
  %dset = load ptr, ptr %dset_p, align 8

  %h_in   = load ptr, ptr %b_in,   align 8
  %h_out  = load ptr, ptr %b_out,  align 8
  %h_vis  = load ptr, ptr %b_vis,  align 8
  %h_ctrl = load ptr, ptr %b_ctrl, align 8
  %h_ind  = load ptr, ptr %b_ind,  align 8

  %dbis = alloca [5 x %VkDescriptorBufferInfo], align 8
  %d0_0 = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 0, i32 0
  %d0_1 = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 0, i32 1
  %d0_2 = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 0, i32 2
  store ptr %h_in, ptr %d0_0, align 8
  store i64 0, ptr %d0_1, align 8
  store i64 %in_sz, ptr %d0_2, align 8
  %d1_0 = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 1, i32 0
  %d1_1 = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 1, i32 1
  %d1_2 = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 1, i32 2
  store ptr %h_out, ptr %d1_0, align 8
  store i64 0, ptr %d1_1, align 8
  store i64 %out_sz, ptr %d1_2, align 8
  %d2_0 = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 2, i32 0
  %d2_1 = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 2, i32 1
  %d2_2 = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 2, i32 2
  store ptr %h_vis, ptr %d2_0, align 8
  store i64 0, ptr %d2_1, align 8
  store i64 %vis_sz, ptr %d2_2, align 8
  %d3_0 = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 3, i32 0
  %d3_1 = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 3, i32 1
  %d3_2 = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 3, i32 2
  store ptr %h_ctrl, ptr %d3_0, align 8
  store i64 0, ptr %d3_1, align 8
  store i64 640, ptr %d3_2, align 8
  %d4_0 = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 4, i32 0
  %d4_1 = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 4, i32 1
  %d4_2 = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 4, i32 2
  store ptr %h_ind, ptr %d4_0, align 8
  store i64 0, ptr %d4_1, align 8
  store i64 16, ptr %d4_2, align 8

  %wds = alloca [5 x %VkWriteDescriptorSet], align 8
  call ptr @g_memset(ptr %wds, i32 0, i64 320)
  br label %wdl
wdl:
  %wi = phi i32 [ 0, %dp_ok ], [ %wi1, %wdl ]
  %wi64 = zext i32 %wi to i64
  %w0 = getelementptr inbounds [5 x %VkWriteDescriptorSet], ptr %wds, i64 0, i64 %wi64, i32 0
  %w2 = getelementptr inbounds [5 x %VkWriteDescriptorSet], ptr %wds, i64 0, i64 %wi64, i32 2
  %w3 = getelementptr inbounds [5 x %VkWriteDescriptorSet], ptr %wds, i64 0, i64 %wi64, i32 3
  %w5 = getelementptr inbounds [5 x %VkWriteDescriptorSet], ptr %wds, i64 0, i64 %wi64, i32 5
  %w6 = getelementptr inbounds [5 x %VkWriteDescriptorSet], ptr %wds, i64 0, i64 %wi64, i32 6
  %w8 = getelementptr inbounds [5 x %VkWriteDescriptorSet], ptr %wds, i64 0, i64 %wi64, i32 8
  %dbip = getelementptr inbounds [5 x %VkDescriptorBufferInfo], ptr %dbis, i64 0, i64 %wi64
  store i32 35, ptr %w0, align 4
  store ptr %dset, ptr %w2, align 8
  store i32 %wi, ptr %w3, align 4
  store i32 1, ptr %w5, align 4
  store i32 7, ptr %w6, align 4
  store ptr %dbip, ptr %w8, align 8
  %wi1 = add i32 %wi, 1
  %wmore = icmp ult i32 %wi1, 5
  br i1 %wmore, label %wdl, label %mk_cb

mk_cb:
  call void @vkUpdateDescriptorSets(ptr %dev, i32 5, ptr %wds, i32 0, ptr null)
  %cp_ci = alloca %VkCommandPoolCreateInfo, align 8
  call ptr @g_memset(ptr %cp_ci, i32 0, i64 24)
  %cpc0 = getelementptr inbounds %VkCommandPoolCreateInfo, ptr %cp_ci, i32 0, i32 0
  %cpc2 = getelementptr inbounds %VkCommandPoolCreateInfo, ptr %cp_ci, i32 0, i32 2
  %cpc3 = getelementptr inbounds %VkCommandPoolCreateInfo, ptr %cp_ci, i32 0, i32 3
  store i32 39, ptr %cpc0, align 4
  store i32 2, ptr %cpc2, align 4
  store i32 %cqf, ptr %cpc3, align 4
  %cpool_p = alloca ptr, align 8
  %r_cp = call i32 @vkCreateCommandPool(ptr %dev, ptr %cp_ci, ptr null, ptr %cpool_p)
  %ok_cp = icmp eq i32 %r_cp, 0
  br i1 %ok_cp, label %cp_ok, label %dest_bufs_err
cp_ok:
  %cpool = load ptr, ptr %cpool_p, align 8

  %cb_p = alloca ptr, align 8
  %cbai = alloca %VkCommandBufferAllocateInfo, align 8
  call ptr @g_memset(ptr %cbai, i32 0, i64 32)
  %cba0 = getelementptr inbounds %VkCommandBufferAllocateInfo, ptr %cbai, i32 0, i32 0
  %cba2 = getelementptr inbounds %VkCommandBufferAllocateInfo, ptr %cbai, i32 0, i32 2
  %cba4 = getelementptr inbounds %VkCommandBufferAllocateInfo, ptr %cbai, i32 0, i32 4
  store i32 40, ptr %cba0, align 4
  store ptr %cpool, ptr %cba2, align 8
  store i32 1, ptr %cba4, align 4
  call i32 @vkAllocateCommandBuffers(ptr %dev, ptr %cbai, ptr %cb_p)
  %cb = load ptr, ptr %cb_p, align 8

  %cbbi = alloca %VkCommandBufferBeginInfo, align 8
  call ptr @g_memset(ptr %cbbi, i32 0, i64 32)
  %cbb0 = getelementptr inbounds %VkCommandBufferBeginInfo, ptr %cbbi, i32 0, i32 0
  store i32 42, ptr %cbb0, align 4

  %si = alloca %VkSubmitInfo, align 8
  call ptr @g_memset(ptr %si, i32 0, i64 72)
  %si0 = getelementptr inbounds %VkSubmitInfo, ptr %si, i32 0, i32 0
  %si5 = getelementptr inbounds %VkSubmitInfo, ptr %si, i32 0, i32 5
  %si6 = getelementptr inbounds %VkSubmitInfo, ptr %si, i32 0, i32 6
  store i32 4, ptr %si0, align 4
  store i32 1, ptr %si5, align 4
  store ptr %cb_p, ptr %si6, align 8

  ; Zero 256 MiB GPU hot-cache ONCE on GPU
  call i32 @vkBeginCommandBuffer(ptr %cb, ptr %cbbi)
  call void @vkCmdFillBuffer(ptr %cb, ptr %h_vis, i64 0, i64 %vis_sz, i32 0)
  call void @cmd_compute_barrier(ptr %cb)
  call i32 @vkEndCommandBuffer(ptr %cb)
  call i32 @vkQueueSubmit(ptr %queue, i32 1, ptr %si, ptr null)
  call i32 @vkQueueWaitIdle(ptr %queue)

  ; Publish capacities & signal READY (ack_seq = 1) in BOTH double-buffered 256 MiB IPC slots!
  %ipc_s1 = getelementptr inbounds i8, ptr %ipc, i64 268435456
  %h_maxi0 = getelementptr inbounds i64, ptr %ipc, i64 5
  %h_maxo0 = getelementptr inbounds i64, ptr %ipc, i64 6
  %h_sb0   = getelementptr inbounds i64, ptr %ipc, i64 7
  %h_req0  = getelementptr inbounds i64, ptr %ipc, i64 8
  %h_ack0  = getelementptr inbounds i64, ptr %ipc, i64 9
  store i64 %max_in, ptr %h_maxi0, align 8
  store i64 %max_out, ptr %h_maxo0, align 8
  store i64 %sb, ptr %h_sb0, align 8
  %h_maxi1 = getelementptr inbounds i64, ptr %ipc_s1, i64 5
  %h_maxo1 = getelementptr inbounds i64, ptr %ipc_s1, i64 6
  %h_sb1   = getelementptr inbounds i64, ptr %ipc_s1, i64 7
  %h_req1  = getelementptr inbounds i64, ptr %ipc_s1, i64 8
  %h_ack1  = getelementptr inbounds i64, ptr %ipc_s1, i64 9
  store i64 %max_in, ptr %h_maxi1, align 8
  store i64 %max_out, ptr %h_maxo1, align 8
  store i64 %sb, ptr %h_sb1, align 8
  store atomic i64 1, ptr %h_ack1 release, align 8
  store atomic i64 1, ptr %h_ack0 release, align 8

  %c0p  = getelementptr inbounds i32, ptr %ctrl_ptr, i64 0
  %c1p  = getelementptr inbounds i32, ptr %ctrl_ptr, i64 1
  %c7p  = getelementptr inbounds i32, ptr %ctrl_ptr, i64 7
  %c9p  = getelementptr inbounds i32, ptr %ctrl_ptr, i64 9
  %c10p = getelementptr inbounds i32, ptr %ctrl_ptr, i64 10
  %c11p = getelementptr inbounds i32, ptr %ctrl_ptr, i64 11
  %c12p = getelementptr inbounds i32, ptr %ctrl_ptr, i64 12
  %c13p = getelementptr inbounds i32, ptr %ctrl_ptr, i64 13
  %c14p = getelementptr inbounds i32, ptr %ctrl_ptr, i64 14
  %c15p = getelementptr inbounds i32, ptr %ctrl_ptr, i64 15
  %c16p = getelementptr inbounds i32, ptr %ctrl_ptr, i64 16
  %max_out32 = trunc i64 %max_out to i32
  br label %dloop

dloop:
  %last_seq0 = phi i64 [ 1, %cp_ok ], [ %next_seq0, %d_ack ]
  %last_seq1 = phi i64 [ 1, %cp_ok ], [ %next_seq1, %d_ack ]
  %pref_slot = phi i32 [ 0, %cp_ok ], [ %next_pref, %d_ack ]
  br label %dwait
dwait:
  %sp_c = phi i32 [ 0, %dloop ], [ %sp_n, %d_spin ], [ 0, %d_sleep ]
  %req0 = load atomic i64, ptr %h_req0 acquire, align 8
  %q0 = icmp slt i64 %req0, 0
  br i1 %q0, label %d_done, label %d_chk_s1q
d_chk_s1q:
  %req1 = load atomic i64, ptr %h_req1 acquire, align 8
  %q1 = icmp slt i64 %req1, 0
  br i1 %q1, label %d_done, label %d_pick
d_pick:
  %has0 = icmp sgt i64 %req0, %last_seq0
  %has1 = icmp sgt i64 %req1, %last_seq1
  %has_any = or i1 %has0, %has1
  br i1 %has_any, label %d_sel_slot, label %d_backoff
d_sel_slot:
  %want1 = icmp ne i32 %pref_slot, 0
  %pick1_a = and i1 %want1, %has1
  %no0 = xor i1 %has0, true
  %use_s1 = or i1 %pick1_a, %no0
  %cur_slot = select i1 %use_s1, i32 1, i32 0
  %req_v = select i1 %use_s1, i64 %req1, i64 %req0
  %slot_base = select i1 %use_s1, ptr %ipc_s1, ptr %ipc
  br label %d_exec
d_backoff:
  %sp_hot = icmp ult i32 %sp_c, 512
  br i1 %sp_hot, label %d_spin, label %d_sleep
d_spin:
  %sp_n = add i32 %sp_c, 1
  br label %dwait
d_sleep:
  call i32 @g_usleep(i32 50)
  br label %dwait

d_exec:
  %h_nin   = getelementptr inbounds i64, ptr %slot_base, i64 0
  %h_outn  = getelementptr inbounds i64, ptr %slot_base, i64 1
  %h_ogen  = getelementptr inbounds i64, ptr %slot_base, i64 2
  %h_oerr  = getelementptr inbounds i64, ptr %slot_base, i64 3
  %h_oinv  = getelementptr inbounds i64, ptr %slot_base, i64 4
  %h_ack   = getelementptr inbounds i64, ptr %slot_base, i64 9
  %ipc_in  = getelementptr inbounds i8, ptr %slot_base, i64 4096
  %ipc_out = getelementptr inbounds i8, ptr %slot_base, i64 67108864
  %n_in = load i64, ptr %h_nin, align 8
  %in_bytes = mul i64 %n_in, %sb
  call void @gpu_fast_copy(ptr %in_ptr, ptr %ipc_in, i64 %in_bytes)
  %n_in32 = trunc i64 %n_in to i32
  store volatile i32 %n_in32, ptr %c0p, align 4
  store volatile i32 0, ptr %c1p, align 4
  store volatile i32 0, ptr %c7p, align 4
  store volatile i32 0, ptr %c9p, align 4
  store volatile i32 0, ptr %c10p, align 4
  store volatile i32 0, ptr %c11p, align 4
  store volatile i32 0, ptr %c12p, align 4
  store volatile i32 0, ptr %c13p, align 4
  store volatile i32 0, ptr %c14p, align 4
  store volatile i32 1, ptr %c15p, align 4         ; OOC GPU-Expand Mode!
  store volatile i32 %max_out32, ptr %c16p, align 4

  %np127 = add i32 %n_in32, 127
  %wgs = udiv i32 %np127, 128
  call i32 @vkBeginCommandBuffer(ptr %cb, ptr %cbbi)
  call void @vkCmdBindPipeline(ptr %cb, i32 1, ptr %pipe)
  call void @vkCmdBindDescriptorSets(ptr %cb, i32 1, ptr %playout, i32 0, i32 1, ptr %dset_p, i32 0, ptr null)
  call void @vkCmdDispatch(ptr %cb, i32 %wgs, i32 1, i32 1)
  call i32 @vkEndCommandBuffer(ptr %cb)
  %rq_sub = call i32 @vkQueueSubmit(ptr %queue, i32 1, ptr %si, ptr null)
  %rq_wait = call i32 @vkQueueWaitIdle(ptr %queue)

  %on32  = load volatile i32, ptr %c1p, align 4
  %err32 = load volatile i32, ptr %c7p, align 4
  %ovf32 = load volatile i32, ptr %c9p, align 4
  %g0    = load volatile i32, ptr %c10p, align 4
  %g1    = load volatile i32, ptr %c11p, align 4
  %g2    = load volatile i32, ptr %c12p, align 4
  %g3    = load volatile i32, ptr %c13p, align 4
  %inv32 = load volatile i32, ptr %c14p, align 4
  %g01 = add i32 %g0, %g1
  %g23 = add i32 %g2, %g3
  %gtot32 = add i32 %g01, %g23
  %gtot = zext i32 %gtot32 to i64
  %on64 = zext i32 %on32 to i64
  %ovf_b = icmp ne i32 %ovf32, 0
  %vk_fail_bits = or i32 %rq_sub, %rq_wait
  %vk_failed = icmp ne i32 %vk_fail_bits, 0
  %ovf_or_vk = or i1 %ovf_b, %vk_failed
  %has_err32 = icmp ne i32 %err32, 0
  %cap_err32 = select i1 %ovf_or_vk, i32 152, i32 0
  %err_f32 = select i1 %has_err32, i32 %err32, i32 %cap_err32
  %err64 = zext i32 %err_f32 to i64
  %inv64 = zext i32 %inv32 to i64
  %need_cp = icmp eq i32 %err_f32, 0
  %has_on = icmp ugt i64 %on64, 0
  %do_cp = and i1 %need_cp, %has_on
  br i1 %do_cp, label %d_copy_out, label %d_ack
d_copy_out:
  %out_bytes = mul i64 %on64, %rec_sz
  call void @gpu_fast_copy(ptr %ipc_out, ptr %out_ptr, i64 %out_bytes)
  br label %d_ack
d_ack:
  store i64 %on64, ptr %h_outn, align 8
  store i64 %gtot, ptr %h_ogen, align 8
  store i64 %err64, ptr %h_oerr, align 8
  store i64 %inv64, ptr %h_oinv, align 8
  store atomic i64 %req_v, ptr %h_ack release, align 8
  %was_s1 = icmp ne i32 %cur_slot, 0
  %next_seq0 = select i1 %was_s1, i64 %last_seq0, i64 %req_v
  %next_seq1 = select i1 %was_s1, i64 %req_v, i64 %last_seq1
  %next_pref = xor i32 %cur_slot, 1
  br label %dloop

d_done:
  call void @vkDestroyCommandPool(ptr %dev, ptr %cpool, ptr null)
  call void @vkDestroyDescriptorPool(ptr %dev, ptr %dpool, ptr null)
  call void @vkDestroyPipeline(ptr %dev, ptr %pipe, ptr null)
  call void @vkDestroyPipelineCache(ptr %dev, ptr %pcache, ptr null)
  call void @vkDestroyPipelineLayout(ptr %dev, ptr %playout, ptr null)
  call void @vkDestroyDescriptorSetLayout(ptr %dev, ptr %dsl, ptr null)
  call void @vkDestroyShaderModule(ptr %dev, ptr %smod, ptr null)
  call void @destroy_buf(ptr %dev, ptr %b_ind)
  call void @destroy_buf(ptr %dev, ptr %b_ctrl)
  call void @destroy_buf(ptr %dev, ptr %b_vis)
  call void @destroy_buf(ptr %dev, ptr %b_out)
  call void @destroy_buf(ptr %dev, ptr %b_in)
  call void @vkDestroyDevice(ptr %dev, ptr null)
  call void @vkDestroyInstance(ptr %inst, ptr null)
  call i32 @g_munmap(ptr %ipc, i64 536870912)
  call i32 @g_close(i32 %fd_ipc)
  ret i32 0

dest_bufs_err:
  call void @destroy_buf(ptr %dev, ptr %b_ind)
  call void @destroy_buf(ptr %dev, ptr %b_ctrl)
  call void @destroy_buf(ptr %dev, ptr %b_vis)
  call void @destroy_buf(ptr %dev, ptr %b_out)
  call void @destroy_buf(ptr %dev, ptr %b_in)
  br label %dest_dev_err
dest_dev_err:
  call void @vkDestroyDevice(ptr %dev, ptr null)
  br label %dest_inst_err
dest_inst_err:
  call void @vkDestroyInstance(ptr %inst, ptr null)
  br label %unmap_err
unmap_err:
  %h_ack_f = getelementptr inbounds i64, ptr %ipc, i64 9
  store atomic i64 -1, ptr %h_ack_f release, align 8
  call i32 @g_munmap(ptr %ipc, i64 536870912)
  call i32 @g_close(i32 %fd_ipc)
  ret i32 1
}

; -----------------------------------------------------------------------------
; Entry Point: main(i32 %argc, ptr %argv) -> i32
; -----------------------------------------------------------------------------
define i32 @gpu_runner_main(i32 %argc, ptr %argv) {
entry:
  store ptr null, ptr @g_export_vis_path, align 8
  store i32 -1, ptr @g_gpu_dev_idx, align 4
  store i32 0, ptr @g_gpu_ooc, align 4
  %has_a = icmp sge i32 %argc, 2
  br i1 %has_a, label %chk_smt_mode, label %usage
usage:
  call void @err_msg(ptr @.s_err_usage)
  ret i32 1

chk_smt_mode:
  %a1_p0 = getelementptr inbounds ptr, ptr %argv, i64 1
  %a1_0 = load ptr, ptr %a1_p0, align 8
  %is_expd_c = call i32 @g_strcmp(ptr %a1_0, ptr @.s_flag_expd)
  %is_expd = icmp eq i32 %is_expd_c, 0
  %has_4 = icmp sge i32 %argc, 4
  %do_expd = and i1 %is_expd, %has_4
  br i1 %do_expd, label %expd_dispatch, label %chk_smt_real

expd_dispatch:
  %em_p = getelementptr inbounds ptr, ptr %argv, i64 2
  %ei_p = getelementptr inbounds ptr, ptr %argv, i64 3
  %e_mlir = load ptr, ptr %em_p, align 8
  %e_ipc  = load ptr, ptr %ei_p, align 8
  %emlen_p = alloca i64, align 8
  %emsrc = call ptr @read_entire_file(ptr %e_mlir, ptr %emlen_p)
  %emlen = load i64, ptr %emlen_p, align 8
  %emok = icmp ne ptr %emsrc, null
  br i1 %emok, label %expd_comp, label %err_rd
expd_comp:
  %emeta = alloca %GpuMeta, align 8
  call i32 @parse_meta(ptr %emsrc, ptr %emeta)
  %ehash = call i64 @fnv1a_64(ptr %emsrc, i64 %emlen)
  call void @g_free(ptr %emsrc)
  %espv = alloca [512 x i8], align 1
  %esr = call i32 @compile_mlir_to_spv(ptr %e_mlir, i64 %ehash, ptr %espv, i64 512)
  %esok = icmp eq i32 %esr, 0
  br i1 %esok, label %expd_run, label %ret_1
expd_run:
  %rexpd = call i32 @run_vulkan_expand_daemon(ptr %espv, i64 %ehash, ptr %emeta, ptr %e_ipc)
  ret i32 %rexpd

chk_smt_real:
  %is_smt_c = call i32 @g_strcmp(ptr %a1_0, ptr @.s_flag_smt)
  %is_smt = icmp eq i32 %is_smt_c, 0
  %has_5 = icmp sge i32 %argc, 5
  %do_smt = and i1 %is_smt, %has_5
  br i1 %do_smt, label %smt_dispatch, label %parse_args

smt_dispatch:
  %sm_p = getelementptr inbounds ptr, ptr %argv, i64 2
  %sc_p = getelementptr inbounds ptr, ptr %argv, i64 3
  %so_p = getelementptr inbounds ptr, ptr %argv, i64 4
  %s_mlir = load ptr, ptr %sm_p, align 8
  %s_cnf  = load ptr, ptr %sc_p, align 8
  %s_out  = load ptr, ptr %so_p, align 8
  %smlen_p = alloca i64, align 8
  %smsrc = call ptr @read_entire_file(ptr %s_mlir, ptr %smlen_p)
  %smlen = load i64, ptr %smlen_p, align 8
  %smok = icmp ne ptr %smsrc, null
  br i1 %smok, label %smt_comp, label %err_rd
smt_comp:
  %shash = call i64 @fnv1a_64(ptr %smsrc, i64 %smlen)
  call void @g_free(ptr %smsrc)
  %sspv = alloca [512 x i8], align 1
  %ssr = call i32 @compile_mlir_to_spv(ptr %s_mlir, i64 %shash, ptr %sspv, i64 512)
  %ssok = icmp eq i32 %ssr, 0
  br i1 %ssok, label %smt_run, label %ret_1
smt_run:
  %rsmt = call i32 @run_vulkan_smt(ptr %sspv, ptr %s_cnf, ptr %s_out)
  ret i32 %rsmt

parse_args:
  %a1_p = getelementptr inbounds ptr, ptr %argv, i64 1
  %mlir_path = load ptr, ptr %a1_p, align 8
  %be_p = alloca ptr, align 8
  store ptr @.s_be_vulkan, ptr %be_p, align 8
  %i_p = alloca i32, align 4
  store i32 2, ptr %i_p, align 4
  br label %aloop

aloop:
  %i = load i32, ptr %i_p, align 4
  %more = icmp slt i32 %i, %argc
  br i1 %more, label %abody, label %read_mlir

abody:
  %i64 = sext i32 %i to i64
  %ap = getelementptr inbounds ptr, ptr %argv, i64 %i64
  %arg = load ptr, ptr %ap, align 8
  %c1 = call i32 @g_strcmp(ptr %arg, ptr @.s_flag_be)
  %is1 = icmp eq i32 %c1, 0
  %i1 = add i32 %i, 1
  %has_n = icmp slt i32 %i1, %argc
  %do1 = and i1 %is1, %has_n
  br i1 %do1, label %take_be, label %chk_eq
take_be:
  %i1_64 = sext i32 %i1 to i64
  %np = getelementptr inbounds ptr, ptr %argv, i64 %i1_64
  %nv = load ptr, ptr %np, align 8
  store ptr %nv, ptr %be_p, align 8
  %i2 = add i32 %i, 2
  store i32 %i2, ptr %i_p, align 4
  br label %aloop
chk_eq:
  %c2 = call i32 @g_strncmp(ptr %arg, ptr @.s_flag_be_eq, i64 10)
  %is2 = icmp eq i32 %c2, 0
  br i1 %is2, label %take_eq, label %chk_expv
take_eq:
  %ev = getelementptr inbounds i8, ptr %arg, i64 10
  store ptr %ev, ptr %be_p, align 8
  br label %adv1
chk_expv:
  %c3 = call i32 @g_strcmp(ptr %arg, ptr @.s_flag_expv)
  %is3 = icmp eq i32 %c3, 0
  %do3 = and i1 %is3, %has_n
  br i1 %do3, label %take_expv, label %chk_dev
take_expv:
  %i1_64e = sext i32 %i1 to i64
  %npe = getelementptr inbounds ptr, ptr %argv, i64 %i1_64e
  %nve = load ptr, ptr %npe, align 8
  store ptr %nve, ptr @g_export_vis_path, align 8
  %i2e = add i32 %i, 2
  store i32 %i2e, ptr %i_p, align 4
  br label %aloop
chk_dev:
  %c4 = call i32 @g_strcmp(ptr %arg, ptr @.s_flag_dev)
  %is4 = icmp eq i32 %c4, 0
  %do4 = and i1 %is4, %has_n
  br i1 %do4, label %take_dev, label %chk_ooc
take_dev:
  %i1_64d = sext i32 %i1 to i64
  %npd = getelementptr inbounds ptr, ptr %argv, i64 %i1_64d
  %nvd = load ptr, ptr %npd, align 8
  %didx = call i64 @g_strtol(ptr %nvd, ptr null, i32 10)
  %didx32 = trunc i64 %didx to i32
  store i32 %didx32, ptr @g_gpu_dev_idx, align 4
  %i2d = add i32 %i, 2
  store i32 %i2d, ptr %i_p, align 4
  br label %aloop
chk_ooc:
  %c5 = call i32 @g_strcmp(ptr %arg, ptr @.s_flag_ooc)
  %is5 = icmp eq i32 %c5, 0
  br i1 %is5, label %take_ooc, label %adv1
take_ooc:
  store i32 1, ptr @g_gpu_ooc, align 4
  br label %adv1
adv1:
  store i32 %i1, ptr %i_p, align 4
  br label %aloop

read_mlir:
  %mlen_p = alloca i64, align 8
  %msrc = call ptr @read_entire_file(ptr %mlir_path, ptr %mlen_p)
  %mlen = load i64, ptr %mlen_p, align 8
  %mok = icmp ne ptr %msrc, null
  br i1 %mok, label %have_mlir, label %err_rd
err_rd:
  call void @err_msg(ptr @.s_err_read)
  ret i32 1

have_mlir:
  %meta = alloca %GpuMeta, align 8
  call i32 @parse_meta(ptr %msrc, ptr %meta)
  %hash = call i64 @fnv1a_64(ptr %msrc, i64 %mlen)
  call void @g_free(ptr %msrc)

  %be = load ptr, ptr %be_p, align 8
  %is_nv = call i32 @g_strcmp(ptr %be, ptr @.s_be_nvptx)
  %b_nv = icmp eq i32 %is_nv, 0
  br i1 %b_nv, label %do_nv, label %chk_roc
do_nv:
  %rnv = call i32 @compile_nvptx_backend(ptr %mlir_path, i64 %hash)
  ret i32 %rnv

chk_roc:
  %is_rc = call i32 @g_strcmp(ptr %be, ptr @.s_be_rocdl)
  %b_rc = icmp eq i32 %is_rc, 0
  br i1 %b_rc, label %do_roc, label %do_spv
do_roc:
  %rrc = call i32 @compile_rocdl_backend(ptr %mlir_path, i64 %hash)
  ret i32 %rrc

do_spv:
  %spv_path = alloca [512 x i8], align 1
  %sr = call i32 @compile_mlir_to_spv(ptr %mlir_path, i64 %hash, ptr %spv_path, i64 512)
  %sok = icmp eq i32 %sr, 0
  br i1 %sok, label %chk_spv_only, label %ret_1
chk_spv_only:
  %is_sp = call i32 @g_strcmp(ptr %be, ptr @.s_be_spirv)
  %b_sp = icmp eq i32 %is_sp, 0
  br i1 %b_sp, label %do_spv_only, label %do_vk
do_spv_only:
  call void @gf_print_labeled_path(ptr @.s_pfx_spirv, ptr %spv_path)
  ret i32 0
do_vk:
  %rvk = call i32 @run_vulkan(ptr %spv_path, i64 %hash, ptr %meta)
  ret i32 %rvk
ret_1:
  ret i32 1
}
