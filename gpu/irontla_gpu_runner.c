/*
 * IronTLA Portable MLIR GPU Runner (Vulkan 1.1+ / MoltenVK / NVPTX / ROCDL)
 *
 * Compiles portable MLIR `gpu.module` kernels emitted by IronTLA (`--emit-mlir`
 * / `--gpu`) via LLVM/MLIR 23+ into:
 *   - SPIR-V (Vulkan / MoltenVK on Apple Silicon, NVIDIA, AMD, Intel)
 *   - NVPTX PTX (NVIDIA CUDA sm_80+)
 *   - ROCDL AMDGPU ISA (AMD ROCm gfx90a+)
 *
 * Executes batched `vkCmdDispatchIndirect` multi-level BFS on any Vulkan 1.1+
 * GPU with zero per-level host-device synchronization and content-addressed
 * SPIR-V caching in /tmp/irontla_gpu_cache/.
 */

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#include <vulkan/vulkan.h>

#define CACHE_DIR "/tmp/irontla_gpu_cache"
#define BATCH_PAIRS 128 /* 256 BFS levels per Vulkan command buffer submit */

typedef struct {
    int64_t nvars;
    int64_t packed_words;   /* 0 = use nvars, >0 = bit-packed i32 words per state */
    int64_t init_wg;        /* workgroups for init_kernel (default 64) */
    int64_t dedup;          /* 0 = bitset, 1 = hash */
    int64_t visited_words;
    int64_t max_frontier;
    int64_t has_inv;
    int64_t check_deadlock;
} GpuMeta;

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1e6;
}

static uint64_t fnv1a_64(const uint8_t *data, size_t len) {
    uint64_t h = 14695981039346656037ULL;
    for (size_t i = 0; i < len; i++) {
        h ^= (uint64_t)data[i];
        h *= 1099511628211ULL;
    }
    return h;
}

static uint8_t *read_entire_file(const char *path, size_t *out_len) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return NULL; }
    long sz = ftell(f);
    if (sz < 0) { fclose(f); return NULL; }
    rewind(f);
    uint8_t *buf = (uint8_t *)malloc((size_t)sz + 1);
    if (!buf) { fclose(f); return NULL; }
    size_t n = fread(buf, 1, (size_t)sz, f);
    fclose(f);
    buf[n] = 0;
    *out_len = n;
    return buf;
}

static int parse_meta(const char *src, GpuMeta *m) {
    m->nvars = 1;
    m->packed_words = 0;
    m->init_wg = 1;
    m->dedup = 0;
    m->visited_words = 1048576;
    m->max_frontier = 1048576;
    m->has_inv = 0;
    m->check_deadlock = 1;

    const char *p = strstr(src, "IRONTLA_GPU_META");
    if (!p) return -1;
    const char *nl = strchr(p, '\n');
    size_t len = nl ? (size_t)(nl - p) : strlen(p);
    char line[512];
    if (len >= sizeof(line)) len = sizeof(line) - 1;
    memcpy(line, p, len);
    line[len] = 0;

    char *tok = strtok(line, " \t");
    while (tok) {
        if (strncmp(tok, "nvars=", 6) == 0) m->nvars = atoll(tok + 6);
        else if (strncmp(tok, "packed_words=", 13) == 0) m->packed_words = atoll(tok + 13);
        else if (strncmp(tok, "init_wg=", 8) == 0) m->init_wg = atoll(tok + 8);
        else if (strncmp(tok, "dedup=", 6) == 0) {
            if (strcmp(tok + 6, "hash") == 0) m->dedup = 1;
            else if (strcmp(tok + 6, "bitset") == 0) m->dedup = 0;
            else m->dedup = atoll(tok + 6);
        }
        else if (strncmp(tok, "visited_words=", 14) == 0) m->visited_words = atoll(tok + 14);
        else if (strncmp(tok, "max_frontier=", 13) == 0) m->max_frontier = atoll(tok + 13);
        else if (strncmp(tok, "has_inv=", 8) == 0) m->has_inv = atoll(tok + 8);
        else if (strncmp(tok, "check_deadlock=", 15) == 0) m->check_deadlock = atoll(tok + 15);
        tok = strtok(NULL, " \t");
    }
    if (m->nvars < 1) m->nvars = 1;
    if (m->packed_words <= 0) m->packed_words = m->nvars;
    if (m->init_wg < 1) m->init_wg = 1;
    if (m->visited_words < 64) m->visited_words = 64;
    if (m->max_frontier < 64) m->max_frontier = 64;
    return 0;
}

static const char *find_tool(const char *name, char *buf, size_t bsz) {
    snprintf(buf, bsz, "/opt/homebrew/opt/llvm/bin/%s", name);
    if (access(buf, X_OK) == 0) return buf;
    snprintf(buf, bsz, "/usr/local/opt/llvm/bin/%s", name);
    if (access(buf, X_OK) == 0) return buf;
    snprintf(buf, bsz, "%s", name);
    return buf;
}

/* Extract brace-balanced `spirv.module ... { ... }` block from mlir-opt output */
static int extract_spirv_module(const char *in_path, const char *out_path) {
    size_t len = 0;
    uint8_t *buf = read_entire_file(in_path, &len);
    if (!buf) return -1;
    const char *s = strstr((const char *)buf, "spirv.module");
    if (!s) { free(buf); return -1; }
    const char *p = strchr(s, '{');
    if (!p) { free(buf); return -1; }
    int depth = 0;
    const char *end = NULL;
    for (; *p; p++) {
        if (*p == '{') depth++;
        else if (*p == '}') {
            depth--;
            if (depth == 0) { end = p + 1; break; }
        }
    }
    if (!end) { free(buf); return -1; }
    FILE *f = fopen(out_path, "wb");
    if (!f) { free(buf); return -1; }
    fwrite(s, 1, (size_t)(end - s), f);
    fputc('\n', f);
    fclose(f);
    free(buf);
    return 0;
}

/* Extract `gpu.module @irontla_gpu [attributes {...}] { ... }` body wrapped as `module { ... }` for ROCDL */
static int extract_rocdl_module(const char *in_path, const char *out_path) {
    size_t len = 0;
    uint8_t *buf = read_entire_file(in_path, &len);
    if (!buf) return -1;
    const char *s = strstr((const char *)buf, "gpu.module");
    if (!s) { free(buf); return -1; }
    const char *open = strchr(s, '{');
    if (!open) { free(buf); return -1; }
    /* If `gpu.module @name attributes { ... } { body }`, skip the attributes dict */
    const char *attr = strstr(s, "attributes");
    if (attr && attr < open) {
        int ad = 0;
        const char *p = open;
        for (; *p; p++) {
            if (*p == '{') ad++;
            else if (*p == '}') { ad--; if (ad == 0) { p++; break; } }
        }
        open = strchr(p, '{');
        if (!open) { free(buf); return -1; }
    }
    int depth = 0;
    const char *end = NULL;
    for (const char *p = open; *p; p++) {
        if (*p == '{') depth++;
        else if (*p == '}') {
            depth--;
            if (depth == 0) { end = p + 1; break; }
        }
    }
    if (!end) { free(buf); return -1; }
    FILE *f = fopen(out_path, "wb");
    if (!f) { free(buf); return -1; }
    fputs("module ", f);
    fwrite(open, 1, (size_t)(end - open), f);
    fputc('\n', f);
    fclose(f);
    free(buf);
    return 0;
}

static int compile_mlir_to_spv(const char *mlir_path, uint64_t hash, char *spv_path, size_t spv_sz) {
    mkdir(CACHE_DIR, 0755);
    snprintf(spv_path, spv_sz, "%s/%016llx.spv", CACHE_DIR, (unsigned long long)hash);
    if (access(spv_path, R_OK) == 0) {
        return 0; /* Warm cache hit */
    }

    char mlir_opt[256], mlir_tr[256];
    find_tool("mlir-opt", mlir_opt, sizeof(mlir_opt));
    find_tool("mlir-translate", mlir_tr, sizeof(mlir_tr));

    char spv_mlir[512], spv_only[512], spv_tmp[512], cmd[2048];
    snprintf(spv_mlir, sizeof(spv_mlir), "%s/%016llx.spv.mlir", CACHE_DIR, (unsigned long long)hash);
    snprintf(spv_only, sizeof(spv_only), "%s/%016llx.spv.only.mlir", CACHE_DIR, (unsigned long long)hash);
    snprintf(spv_tmp,  sizeof(spv_tmp),  "%s/%016llx.spv.tmp", CACHE_DIR, (unsigned long long)hash);

    snprintf(cmd, sizeof(cmd),
             "\"%s\" \"%s\" --pass-pipeline=\"builtin.module(convert-gpu-to-spirv,spirv.module(spirv-lower-abi-attrs,spirv-update-vce))\" -o \"%s\"",
             mlir_opt, mlir_path, spv_mlir);
    if (system(cmd) != 0) {
        fprintf(stderr, "Error: mlir-opt SPIR-V lowering failed.\n");
        return -1;
    }
    if (extract_spirv_module(spv_mlir, spv_only) != 0) {
        fprintf(stderr, "Error: failed to extract spirv.module from %s.\n", spv_mlir);
        return -1;
    }
    snprintf(cmd, sizeof(cmd),
             "\"%s\" --no-implicit-module --serialize-spirv \"%s\" -o \"%s\"",
             mlir_tr, spv_only, spv_tmp);
    if (system(cmd) != 0) {
        fprintf(stderr, "Error: mlir-translate --serialize-spirv failed.\n");
        return -1;
    }
    rename(spv_tmp, spv_path);
    unlink(spv_mlir);
    unlink(spv_only);
    return 0;
}

static int compile_nvptx_backend(const char *mlir_path, uint64_t hash) {
    mkdir(CACHE_DIR, 0755);
    char mlir_opt[256], out_ptx[512], cmd[2048];
    find_tool("mlir-opt", mlir_opt, sizeof(mlir_opt));
    snprintf(out_ptx, sizeof(out_ptx), "%s/%016llx.ptx.mlir", CACHE_DIR, (unsigned long long)hash);
    snprintf(cmd, sizeof(cmd),
             "\"%s\" \"%s\" --pass-pipeline=\"builtin.module(nvvm-attach-target{chip=sm_80},convert-scf-to-cf,gpu.module(convert-gpu-to-nvvm,reconcile-unrealized-casts),gpu-module-to-binary{format=isa})\" -o \"%s\"",
             mlir_opt, mlir_path, out_ptx);
    if (system(cmd) != 0) {
        fprintf(stderr, "Error: MLIR NVPTX lowering failed.\n");
        return 1;
    }
    printf("Compiled portable MLIR -> NVIDIA NVPTX (sm_80): %s\n", out_ptx);
    return 0;
}

static int compile_rocdl_backend(const char *mlir_path, uint64_t hash) {
    mkdir(CACHE_DIR, 0755);
    char mlir_opt[256], mlir_tr[256], llc[256];
    find_tool("mlir-opt", mlir_opt, sizeof(mlir_opt));
    find_tool("mlir-translate", mlir_tr, sizeof(mlir_tr));
    find_tool("llc", llc, sizeof(llc));

    char r1[512], r2[512], out_s[512], cmd[2048];
    snprintf(r1, sizeof(r1), "%s/%016llx.rocdl.mlir", CACHE_DIR, (unsigned long long)hash);
    snprintf(r2, sizeof(r2), "%s/%016llx.rocdl.body.mlir", CACHE_DIR, (unsigned long long)hash);
    snprintf(out_s, sizeof(out_s), "%s/%016llx.amdgcn.s", CACHE_DIR, (unsigned long long)hash);

    snprintf(cmd, sizeof(cmd),
             "\"%s\" \"%s\" --pass-pipeline=\"builtin.module(convert-scf-to-cf,gpu.module(convert-gpu-to-rocdl,reconcile-unrealized-casts))\" -o \"%s\"",
             mlir_opt, mlir_path, r1);
    if (system(cmd) != 0 || extract_rocdl_module(r1, r2) != 0) {
        fprintf(stderr, "Error: MLIR ROCDL lowering failed.\n");
        return 1;
    }
    snprintf(cmd, sizeof(cmd),
             "\"%s\" --no-implicit-module --mlir-to-llvmir \"%s\" | \"%s\" -O3 -march=amdgcn -mcpu=gfx90a -o \"%s\"",
             mlir_tr, r2, llc, out_s);
    if (system(cmd) != 0) {
        fprintf(stderr, "Error: ROCDL -> AMDGPU ISA compilation failed.\n");
        return 1;
    }
    unlink(r1);
    unlink(r2);
    printf("Compiled portable MLIR -> AMD ROCDL/AMDGPU (gfx90a): %s\n", out_s);
    return 0;
}

/* ============================================================================
 * Vulkan 1.1+ / MoltenVK Batched vkCmdDispatchIndirect BFS Execution
 * ============================================================================ */

#define VK_CHECK(x) do { VkResult _r = (x); if (_r != VK_SUCCESS) { \
    fprintf(stderr, "Vulkan error %d at %s:%d\n", (int)_r, __FILE__, __LINE__); return 1; } } while (0)

static uint32_t find_mem_type(const VkPhysicalDeviceMemoryProperties *mp, uint32_t bits, VkMemoryPropertyFlags want) {
    for (uint32_t i = 0; i < mp->memoryTypeCount; i++) {
        if ((bits & (1u << i)) && (mp->memoryTypes[i].propertyFlags & want) == want) return i;
    }
    return UINT32_MAX;
}

typedef struct {
    VkBuffer buf;
    VkDeviceMemory mem;
    VkDeviceSize size;
    void *mapped;
} GpuBuf;

static int create_buf(VkDevice dev, const VkPhysicalDeviceMemoryProperties *mp,
                      VkDeviceSize sz, VkBufferUsageFlags usage, int host_visible, GpuBuf *out) {
    memset(out, 0, sizeof(*out));
    out->size = sz;
    VkBufferCreateInfo bci = {
        .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
        .size = sz,
        .usage = usage,
        .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
    };
    VK_CHECK(vkCreateBuffer(dev, &bci, NULL, &out->buf));
    VkMemoryRequirements mr;
    vkGetBufferMemoryRequirements(dev, out->buf, &mr);

    uint32_t mt = UINT32_MAX;
    if (host_visible) {
        /* Prefer unified DEVICE_LOCAL + HOST_VISIBLE + HOST_COHERENT (Apple Silicon) */
        mt = find_mem_type(mp, mr.memoryTypeBits,
                           VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT |
                           VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
                           VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
        if (mt == UINT32_MAX) {
            mt = find_mem_type(mp, mr.memoryTypeBits,
                               VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
                               VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
        }
    } else {
        mt = find_mem_type(mp, mr.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
        if (mt == UINT32_MAX) {
            mt = find_mem_type(mp, mr.memoryTypeBits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT);
        }
    }
    if (mt == UINT32_MAX) {
        fprintf(stderr, "Error: no suitable Vulkan memory type.\n");
        return 1;
    }
    VkMemoryAllocateInfo mai = {
        .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
        .allocationSize = mr.size,
        .memoryTypeIndex = mt,
    };
    VK_CHECK(vkAllocateMemory(dev, &mai, NULL, &out->mem));
    VK_CHECK(vkBindBufferMemory(dev, out->buf, out->mem, 0));
    if (host_visible) {
        VK_CHECK(vkMapMemory(dev, out->mem, 0, sz, 0, &out->mapped));
    }
    return 0;
}

static void destroy_buf(VkDevice dev, GpuBuf *b) {
    if (b->mapped) vkUnmapMemory(dev, b->mem);
    if (b->buf) vkDestroyBuffer(dev, b->buf, NULL);
    if (b->mem) vkFreeMemory(dev, b->mem, NULL);
}

static void cmd_compute_barrier(VkCommandBuffer cb) {
    VkMemoryBarrier mb = {
        .sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER,
        .srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT | VK_ACCESS_TRANSFER_WRITE_BIT,
        .dstAccessMask = VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT | VK_ACCESS_INDIRECT_COMMAND_READ_BIT,
    };
    vkCmdPipelineBarrier(cb,
                         VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_TRANSFER_BIT,
                         VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_DRAW_INDIRECT_BIT,
                         0, 1, &mb, 0, NULL, 0, NULL);
}

static int run_vulkan(const char *spv_path, uint64_t hash, const GpuMeta *meta) {
    size_t spv_len = 0;
    uint8_t *spv_bytes = read_entire_file(spv_path, &spv_len);
    if (!spv_bytes || spv_len < 20 || (spv_len % 4) != 0) {
        fprintf(stderr, "Error: invalid SPIR-V module %s\n", spv_path);
        free(spv_bytes);
        return 1;
    }

    /* Check portability enumeration extension (required on macOS MoltenVK) */
    uint32_t ext_cnt = 0;
    vkEnumerateInstanceExtensionProperties(NULL, &ext_cnt, NULL);
    VkExtensionProperties *exts = (VkExtensionProperties *)calloc(ext_cnt ? ext_cnt : 1, sizeof(*exts));
    vkEnumerateInstanceExtensionProperties(NULL, &ext_cnt, exts);
    int has_port_enum = 0;
    for (uint32_t i = 0; i < ext_cnt; i++) {
        if (strcmp(exts[i].extensionName, "VK_KHR_portability_enumeration") == 0) has_port_enum = 1;
    }
    free(exts);

    const char *inst_exts[1] = { "VK_KHR_portability_enumeration" };
    VkApplicationInfo app = {
        .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
        .pApplicationName = "IronTLA-GPU",
        .apiVersion = VK_API_VERSION_1_2,
    };
    VkInstanceCreateInfo ici = {
        .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        .flags = has_port_enum ? VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR : 0,
        .pApplicationInfo = &app,
        .enabledExtensionCount = has_port_enum ? 1u : 0u,
        .ppEnabledExtensionNames = has_port_enum ? inst_exts : NULL,
    };
    VkInstance inst = VK_NULL_HANDLE;
    VK_CHECK(vkCreateInstance(&ici, NULL, &inst));

    uint32_t dev_cnt = 0;
    vkEnumeratePhysicalDevices(inst, &dev_cnt, NULL);
    if (dev_cnt == 0) {
        fprintf(stderr, "Error: no Vulkan GPU devices found.\n");
        vkDestroyInstance(inst, NULL);
        free(spv_bytes);
        return 1;
    }
    VkPhysicalDevice *pdevs = (VkPhysicalDevice *)calloc(dev_cnt, sizeof(*pdevs));
    vkEnumeratePhysicalDevices(inst, &dev_cnt, pdevs);
    VkPhysicalDevice pdev = pdevs[0];
    for (uint32_t i = 0; i < dev_cnt; i++) {
        VkPhysicalDeviceProperties props;
        vkGetPhysicalDeviceProperties(pdevs[i], &props);
        if (props.deviceType == VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU ||
            props.deviceType == VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU) {
            pdev = pdevs[i];
            break;
        }
    }
    free(pdevs);

    VkPhysicalDeviceProperties dev_props;
    vkGetPhysicalDeviceProperties(pdev, &dev_props);
    VkPhysicalDeviceMemoryProperties mem_props;
    vkGetPhysicalDeviceMemoryProperties(pdev, &mem_props);

    uint32_t qf_cnt = 0;
    vkGetPhysicalDeviceQueueFamilyProperties(pdev, &qf_cnt, NULL);
    VkQueueFamilyProperties *qfs = (VkQueueFamilyProperties *)calloc(qf_cnt, sizeof(*qfs));
    vkGetPhysicalDeviceQueueFamilyProperties(pdev, &qf_cnt, qfs);
    uint32_t compute_qf = UINT32_MAX;
    for (uint32_t i = 0; i < qf_cnt; i++) {
        if (qfs[i].queueFlags & VK_QUEUE_COMPUTE_BIT) { compute_qf = i; break; }
    }
    free(qfs);
    if (compute_qf == UINT32_MAX) {
        fprintf(stderr, "Error: no Vulkan compute queue family.\n");
        vkDestroyInstance(inst, NULL);
        free(spv_bytes);
        return 1;
    }

    uint32_t dext_cnt = 0;
    vkEnumerateDeviceExtensionProperties(pdev, NULL, &dext_cnt, NULL);
    VkExtensionProperties *dexts = (VkExtensionProperties *)calloc(dext_cnt ? dext_cnt : 1, sizeof(*dexts));
    vkEnumerateDeviceExtensionProperties(pdev, NULL, &dext_cnt, dexts);
    int has_port_sub = 0;
    for (uint32_t i = 0; i < dext_cnt; i++) {
        if (strcmp(dexts[i].extensionName, "VK_KHR_portability_subset") == 0) has_port_sub = 1;
    }
    free(dexts);

    float qprio = 1.0f;
    VkDeviceQueueCreateInfo qci = {
        .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
        .queueFamilyIndex = compute_qf,
        .queueCount = 1,
        .pQueuePriorities = &qprio,
    };
    const char *dev_exts[1] = { "VK_KHR_portability_subset" };
    VkDeviceCreateInfo dci = {
        .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
        .queueCreateInfoCount = 1,
        .pQueueCreateInfos = &qci,
        .enabledExtensionCount = has_port_sub ? 1u : 0u,
        .ppEnabledExtensionNames = has_port_sub ? dev_exts : NULL,
    };
    VkDevice dev = VK_NULL_HANDLE;
    VK_CHECK(vkCreateDevice(pdev, &dci, NULL, &dev));
    VkQueue queue = VK_NULL_HANDLE;
    vkGetDeviceQueue(dev, compute_qf, 0, &queue);

    /* Allocate 5 storage buffers (using bit-packed stride when packed_words < nvars) */
    VkDeviceSize front_sz   = (VkDeviceSize)meta->max_frontier * (VkDeviceSize)meta->packed_words * 4ULL;
    VkDeviceSize visited_sz = (VkDeviceSize)meta->visited_words * 4ULL;
    VkDeviceSize ctrl_sz    = 64ULL; /* 16 x i32 */
    VkDeviceSize ind_sz     = 16ULL; /* 4 x i32 */

    GpuBuf b_fa, b_fb, b_vis, b_ctrl, b_ind;
    if (create_buf(dev, &mem_props, front_sz, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT, 0, &b_fa) ||
        create_buf(dev, &mem_props, front_sz, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT, 0, &b_fb) ||
        create_buf(dev, &mem_props, visited_sz, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT, 0, &b_vis) ||
        create_buf(dev, &mem_props, ctrl_sz, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT, 1, &b_ctrl) ||
        create_buf(dev, &mem_props, ind_sz, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT, 1, &b_ind)) {
        return 1;
    }

    memset(b_ctrl.mapped, 0, (size_t)ctrl_sz);
    memset(b_ind.mapped, 0, (size_t)ind_sz);

    /* Shader module + descriptor set layout (5 storage buffers at bindings 0..4) */
    VkShaderModuleCreateInfo smci = {
        .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
        .codeSize = spv_len,
        .pCode = (const uint32_t *)spv_bytes,
    };
    VkShaderModule smod = VK_NULL_HANDLE;
    VK_CHECK(vkCreateShaderModule(dev, &smci, NULL, &smod));
    free(spv_bytes);

    VkDescriptorSetLayoutBinding bindings[5];
    for (uint32_t i = 0; i < 5; i++) {
        bindings[i].binding = i;
        bindings[i].descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
        bindings[i].descriptorCount = 1;
        bindings[i].stageFlags = VK_SHADER_STAGE_COMPUTE_BIT;
        bindings[i].pImmutableSamplers = NULL;
    }
    VkDescriptorSetLayoutCreateInfo dslci = {
        .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
        .bindingCount = 5,
        .pBindings = bindings,
    };
    VkDescriptorSetLayout dsl = VK_NULL_HANDLE;
    VK_CHECK(vkCreateDescriptorSetLayout(dev, &dslci, NULL, &dsl));

    VkPipelineLayoutCreateInfo plci = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
        .setLayoutCount = 1,
        .pSetLayouts = &dsl,
    };
    VkPipelineLayout playout = VK_NULL_HANDLE;
    VK_CHECK(vkCreatePipelineLayout(dev, &plci, NULL, &playout));

    /* Load persistent VkPipelineCache so MoltenVK/Vulkan skips SPIR-V -> GPU ISA recompile on warm runs */
    char vkc_path[512];
    snprintf(vkc_path, sizeof(vkc_path), "%s/%016llx.vkcache", CACHE_DIR, (unsigned long long)hash);
    size_t vkc_len = 0;
    uint8_t *vkc_bytes = read_entire_file(vkc_path, &vkc_len);
    int vkc_had_file = (vkc_bytes != NULL && vkc_len > 0);
    VkPipelineCacheCreateInfo pcci = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO,
        .initialDataSize = vkc_had_file ? vkc_len : 0,
        .pInitialData = vkc_had_file ? vkc_bytes : NULL,
    };
    VkPipelineCache pcache = VK_NULL_HANDLE;
    VK_CHECK(vkCreatePipelineCache(dev, &pcci, NULL, &pcache));
    free(vkc_bytes);

    /* Batch-create all 5 compute pipelines in a single call sharing the shader module + pipeline cache */
    const char *entries[5] = {
        "init_kernel",
        "bfs_step_ab",
        "prepare_next_ab",
        "bfs_step_ba",
        "prepare_next_ba"
    };
    VkComputePipelineCreateInfo cpcis[5];
    for (int i = 0; i < 5; i++) {
        memset(&cpcis[i], 0, sizeof(cpcis[i]));
        cpcis[i].sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO;
        cpcis[i].stage.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
        cpcis[i].stage.stage = VK_SHADER_STAGE_COMPUTE_BIT;
        cpcis[i].stage.module = smod;
        cpcis[i].stage.pName = entries[i];
        cpcis[i].layout = playout;
    }
    VkPipeline pipes[5];
    VK_CHECK(vkCreateComputePipelines(dev, pcache, 5, cpcis, NULL, pipes));

    /* Persist VkPipelineCache on cold miss */
    if (!vkc_had_file) {
        size_t save_sz = 0;
        if (vkGetPipelineCacheData(dev, pcache, &save_sz, NULL) == VK_SUCCESS && save_sz > 0) {
            uint8_t *save_buf = (uint8_t *)malloc(save_sz);
            if (save_buf && vkGetPipelineCacheData(dev, pcache, &save_sz, save_buf) == VK_SUCCESS) {
                char vkc_tmp[512];
                snprintf(vkc_tmp, sizeof(vkc_tmp), "%s/%016llx.vkcache.tmp", CACHE_DIR, (unsigned long long)hash);
                FILE *cf = fopen(vkc_tmp, "wb");
                if (cf) {
                    fwrite(save_buf, 1, save_sz, cf);
                    fclose(cf);
                    rename(vkc_tmp, vkc_path);
                }
            }
            free(save_buf);
        }
    }

    VkDescriptorPoolSize dps = { .type = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .descriptorCount = 5 };
    VkDescriptorPoolCreateInfo dpci = {
        .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
        .maxSets = 1,
        .poolSizeCount = 1,
        .pPoolSizes = &dps,
    };
    VkDescriptorPool dpool = VK_NULL_HANDLE;
    VK_CHECK(vkCreateDescriptorPool(dev, &dpci, NULL, &dpool));

    VkDescriptorSetAllocateInfo dsai = {
        .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
        .descriptorPool = dpool,
        .descriptorSetCount = 1,
        .pSetLayouts = &dsl,
    };
    VkDescriptorSet dset = VK_NULL_HANDLE;
    VK_CHECK(vkAllocateDescriptorSets(dev, &dsai, &dset));

    VkDescriptorBufferInfo dbis[5] = {
        { b_fa.buf,   0, front_sz   },
        { b_fb.buf,   0, front_sz   },
        { b_vis.buf,  0, visited_sz },
        { b_ctrl.buf, 0, ctrl_sz    },
        { b_ind.buf,  0, ind_sz     },
    };
    VkWriteDescriptorSet writes[5];
    for (uint32_t i = 0; i < 5; i++) {
        memset(&writes[i], 0, sizeof(writes[i]));
        writes[i].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
        writes[i].dstSet = dset;
        writes[i].dstBinding = i;
        writes[i].descriptorCount = 1;
        writes[i].descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
        writes[i].pBufferInfo = &dbis[i];
    }
    vkUpdateDescriptorSets(dev, 5, writes, 0, NULL);

    /* Command pool & 3 reusable command buffers:
     *   cbs[0]: cb_init  (zero visited + init_kernel)
     *   cbs[1]: cb_small (4 pairs = 8 levels, <1 ms for shallow specs)
     *   cbs[2]: cb_batch (BATCH_PAIRS = 128 pairs = 256 levels for deep specs)
     */
    VkCommandPoolCreateInfo cp_ci = {
        .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
        .queueFamilyIndex = compute_qf,
    };
    VkCommandPool cpool = VK_NULL_HANDLE;
    VK_CHECK(vkCreateCommandPool(dev, &cp_ci, NULL, &cpool));

    VkCommandBuffer cbs[3];
    VkCommandBufferAllocateInfo cbai = {
        .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
        .commandPool = cpool,
        .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
        .commandBufferCount = 3,
    };
    VK_CHECK(vkAllocateCommandBuffers(dev, &cbai, cbs));

    VkCommandBufferBeginInfo cbbi = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO };

    /* Record cb_init: GPU-side zero visited + init_kernel(init_wg) [+ prepare_next_ba(1) if init_wg > 1] */
    VK_CHECK(vkBeginCommandBuffer(cbs[0], &cbbi));
    vkCmdFillBuffer(cbs[0], b_vis.buf, 0, visited_sz, 0);
    cmd_compute_barrier(cbs[0]);
    vkCmdBindPipeline(cbs[0], VK_PIPELINE_BIND_POINT_COMPUTE, pipes[0]);
    vkCmdBindDescriptorSets(cbs[0], VK_PIPELINE_BIND_POINT_COMPUTE, playout, 0, 1, &dset, 0, NULL);
    vkCmdDispatch(cbs[0], (uint32_t)meta->init_wg, 1, 1);
    cmd_compute_barrier(cbs[0]);
    if (meta->init_wg > 1) {
        vkCmdBindPipeline(cbs[0], VK_PIPELINE_BIND_POINT_COMPUTE, pipes[4]);
        vkCmdDispatch(cbs[0], 1, 1, 1);
        cmd_compute_barrier(cbs[0]);
    }
    VK_CHECK(vkEndCommandBuffer(cbs[0]));

    /* Record cb_small (2 pairs = 4 levels) and cb_batch (BATCH_PAIRS pairs = 256 levels) */
    int pair_counts[2] = { 2, BATCH_PAIRS };
    for (int bi = 0; bi < 2; bi++) {
        VkCommandBuffer cb = cbs[1 + bi];
        VK_CHECK(vkBeginCommandBuffer(cb, &cbbi));
        vkCmdBindDescriptorSets(cb, VK_PIPELINE_BIND_POINT_COMPUTE, playout, 0, 1, &dset, 0, NULL);
        for (int k = 0; k < pair_counts[bi]; k++) {
            vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_COMPUTE, pipes[1]);
            vkCmdDispatchIndirect(cb, b_ind.buf, 0);
            cmd_compute_barrier(cb);

            vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_COMPUTE, pipes[2]);
            vkCmdDispatch(cb, 1, 1, 1);
            cmd_compute_barrier(cb);

            vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_COMPUTE, pipes[3]);
            vkCmdDispatchIndirect(cb, b_ind.buf, 0);
            cmd_compute_barrier(cb);

            vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_COMPUTE, pipes[4]);
            vkCmdDispatch(cb, 1, 1, 1);
            cmd_compute_barrier(cb);
        }
        VK_CHECK(vkEndCommandBuffer(cb));
    }

    /* Execute GPU BFS! */
    double t0 = now_ms();
    VkSubmitInfo si_init = {
        .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
        .commandBufferCount = 1,
        .pCommandBuffers = &cbs[0],
    };
    VK_CHECK(vkQueueSubmit(queue, 1, &si_init, VK_NULL_HANDLE));

    VkSubmitInfo si_small = {
        .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
        .commandBufferCount = 1,
        .pCommandBuffers = &cbs[1],
    };
    VkSubmitInfo si_batch = {
        .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
        .commandBufferCount = 1,
        .pCommandBuffers = &cbs[2],
    };

    volatile uint32_t *ctrl = (volatile uint32_t *)b_ctrl.mapped;
    volatile uint32_t *ind  = (volatile uint32_t *)b_ind.mapped;

    for (int iter = 0; iter < 100000; iter++) {
        VkSubmitInfo *si = (iter < 2) ? &si_small : &si_batch;
        VK_CHECK(vkQueueSubmit(queue, 1, si, VK_NULL_HANDLE));
        VK_CHECK(vkQueueWaitIdle(queue));
        if (ind[0] == 0 || ctrl[0] == 0 || ctrl[7] != 0 || ctrl[9] != 0) break;
    }
    double gpu_ms = now_ms() - t0;

    uint64_t distinct = ((uint64_t)ctrl[3] << 32) | (uint64_t)ctrl[2];
    uint64_t generated = ((uint64_t)ctrl[5] << 32) | (uint64_t)ctrl[4];
    uint32_t depth = ctrl[6];
    uint32_t err_code = ctrl[7];
    uint32_t overflow = ctrl[9];

    int exit_rc = 0;
    if (overflow != 0) {
        fprintf(stderr, "Error: GPU frontier buffer overflow (max_frontier=%lld).\n",
                (long long)meta->max_frontier);
        exit_rc = 152;
    } else if (err_code == 12) {
        printf("Error: Invariant is violated.\n");
        printf("%llu states generated, %llu distinct states found, 0 states left on queue.\n",
               (unsigned long long)generated, (unsigned long long)distinct);
        exit_rc = 12;
    } else if (err_code == 11) {
        printf("Error: Deadlock reached.\n");
        printf("%llu states generated, %llu distinct states found, 0 states left on queue.\n",
               (unsigned long long)generated, (unsigned long long)distinct);
        exit_rc = 11;
    } else {
        printf("Model checking completed. No error has been found.\n");
        printf("%llu states generated, %llu distinct states found, 0 states left on queue.\n",
               (unsigned long long)generated, (unsigned long long)distinct);
        printf("The depth of the complete state graph search is %u.\n", depth);
        exit_rc = 0;
    }
    double mstates_s = gpu_ms > 0.0 ? ((double)generated / (gpu_ms / 1000.0)) / 1e6 : 0.0;
    printf("GPU kernel time: %.3f ms (%.2fM states/s) [Vulkan/MLIR: %s]\n",
           gpu_ms, mstates_s, dev_props.deviceName);
    fflush(stdout);

    /* Cleanup */
    vkDestroyCommandPool(dev, cpool, NULL);
    vkDestroyDescriptorPool(dev, dpool, NULL);
    for (int i = 0; i < 5; i++) vkDestroyPipeline(dev, pipes[i], NULL);
    vkDestroyPipelineCache(dev, pcache, NULL);
    vkDestroyPipelineLayout(dev, playout, NULL);
    vkDestroyDescriptorSetLayout(dev, dsl, NULL);
    vkDestroyShaderModule(dev, smod, NULL);
    destroy_buf(dev, &b_ind);
    destroy_buf(dev, &b_ctrl);
    destroy_buf(dev, &b_vis);
    destroy_buf(dev, &b_fb);
    destroy_buf(dev, &b_fa);
    vkDestroyDevice(dev, NULL);
    vkDestroyInstance(inst, NULL);
    return exit_rc;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "Usage: irontla-gpu-runner <spec.mlir> [--backend vulkan|spirv|nvptx|rocdl]\n");
        return 1;
    }
    const char *mlir_path = argv[1];
    const char *backend = "vulkan";
    for (int i = 2; i < argc; i++) {
        if (strcmp(argv[i], "--backend") == 0 && i + 1 < argc) {
            backend = argv[++i];
        } else if (strncmp(argv[i], "--backend=", 10) == 0) {
            backend = argv[i] + 10;
        }
    }

    size_t mlen = 0;
    uint8_t *msrc = read_entire_file(mlir_path, &mlen);
    if (!msrc) {
        fprintf(stderr, "Error: cannot read MLIR file %s\n", mlir_path);
        return 1;
    }
    GpuMeta meta;
    parse_meta((const char *)msrc, &meta);
    uint64_t hash = fnv1a_64(msrc, mlen);
    free(msrc);

    if (strcmp(backend, "nvptx") == 0) {
        return compile_nvptx_backend(mlir_path, hash);
    }
    if (strcmp(backend, "rocdl") == 0) {
        return compile_rocdl_backend(mlir_path, hash);
    }

    char spv_path[512];
    if (compile_mlir_to_spv(mlir_path, hash, spv_path, sizeof(spv_path)) != 0) {
        return 1;
    }
    if (strcmp(backend, "spirv") == 0) {
        printf("Compiled portable MLIR -> SPIR-V: %s\n", spv_path);
        return 0;
    }
    return run_vulkan(spv_path, hash, &meta);
}
