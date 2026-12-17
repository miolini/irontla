; =============================================================================
; IronTLA Cross-Platform Dynamic Vulkan 1.1+ Loader (Pure Target-Independent IR)
; =============================================================================
; Loads libvulkan/MoltenVK lazily at runtime via @sys_dlopen/@sys_dlsym and
; resolves all 48 core Vulkan functions through vkGetInstanceProcAddr.
; Zero compile-time -lvulkan dependency; works on macOS, Linux, and Windows.
; =============================================================================

declare ptr @sys_dlopen(ptr)
declare ptr @sys_dlsym(ptr, ptr)
declare i32 @sys_os_id()

@g_vk_avail = internal global i32 -1, align 4
@g_vk_lib   = internal global ptr null, align 8
@g_vk_gipa  = internal global ptr null, align 8

@.vk_s_gipa    = private unnamed_addr constant [22 x i8] c"vkGetInstanceProcAddr\00"
@.vk_s_mac1    = private unnamed_addr constant [18 x i8] c"libvulkan.1.dylib\00"
@.vk_s_mac2    = private unnamed_addr constant [36 x i8] c"/opt/homebrew/lib/libvulkan.1.dylib\00"
@.vk_s_mac3    = private unnamed_addr constant [33 x i8] c"/usr/local/lib/libvulkan.1.dylib\00"
@.vk_s_mac4    = private unnamed_addr constant [18 x i8] c"libMoltenVK.dylib\00"
@.vk_s_mac5    = private unnamed_addr constant [36 x i8] c"/opt/homebrew/lib/libMoltenVK.dylib\00"
@.vk_s_lin1    = private unnamed_addr constant [15 x i8] c"libvulkan.so.1\00"
@.vk_s_lin2    = private unnamed_addr constant [13 x i8] c"libvulkan.so\00"
@.vk_s_win1    = private unnamed_addr constant [13 x i8] c"vulkan-1.dll\00"

@g_vk_fp_vkEnumerateInstanceExtensionProperties = internal global ptr null, align 8
@.vk_nm_vkEnumerateInstanceExtensionProperties = private unnamed_addr constant [39 x i8] c"vkEnumerateInstanceExtensionProperties\00"
@g_vk_fp_vkCreateInstance = internal global ptr null, align 8
@.vk_nm_vkCreateInstance = private unnamed_addr constant [17 x i8] c"vkCreateInstance\00"
@g_vk_fp_vkDestroyInstance = internal global ptr null, align 8
@.vk_nm_vkDestroyInstance = private unnamed_addr constant [18 x i8] c"vkDestroyInstance\00"
@g_vk_fp_vkEnumeratePhysicalDevices = internal global ptr null, align 8
@.vk_nm_vkEnumeratePhysicalDevices = private unnamed_addr constant [27 x i8] c"vkEnumeratePhysicalDevices\00"
@g_vk_fp_vkGetPhysicalDeviceProperties = internal global ptr null, align 8
@.vk_nm_vkGetPhysicalDeviceProperties = private unnamed_addr constant [30 x i8] c"vkGetPhysicalDeviceProperties\00"
@g_vk_fp_vkGetPhysicalDeviceFeatures = internal global ptr null, align 8
@.vk_nm_vkGetPhysicalDeviceFeatures = private unnamed_addr constant [28 x i8] c"vkGetPhysicalDeviceFeatures\00"
@g_vk_fp_vkGetPhysicalDeviceMemoryProperties = internal global ptr null, align 8
@.vk_nm_vkGetPhysicalDeviceMemoryProperties = private unnamed_addr constant [36 x i8] c"vkGetPhysicalDeviceMemoryProperties\00"
@g_vk_fp_vkGetPhysicalDeviceQueueFamilyProperties = internal global ptr null, align 8
@.vk_nm_vkGetPhysicalDeviceQueueFamilyProperties = private unnamed_addr constant [41 x i8] c"vkGetPhysicalDeviceQueueFamilyProperties\00"
@g_vk_fp_vkEnumerateDeviceExtensionProperties = internal global ptr null, align 8
@.vk_nm_vkEnumerateDeviceExtensionProperties = private unnamed_addr constant [37 x i8] c"vkEnumerateDeviceExtensionProperties\00"
@g_vk_fp_vkCreateDevice = internal global ptr null, align 8
@.vk_nm_vkCreateDevice = private unnamed_addr constant [15 x i8] c"vkCreateDevice\00"
@g_vk_fp_vkDestroyDevice = internal global ptr null, align 8
@.vk_nm_vkDestroyDevice = private unnamed_addr constant [16 x i8] c"vkDestroyDevice\00"
@g_vk_fp_vkGetDeviceQueue = internal global ptr null, align 8
@.vk_nm_vkGetDeviceQueue = private unnamed_addr constant [17 x i8] c"vkGetDeviceQueue\00"
@g_vk_fp_vkCreateBuffer = internal global ptr null, align 8
@.vk_nm_vkCreateBuffer = private unnamed_addr constant [15 x i8] c"vkCreateBuffer\00"
@g_vk_fp_vkDestroyBuffer = internal global ptr null, align 8
@.vk_nm_vkDestroyBuffer = private unnamed_addr constant [16 x i8] c"vkDestroyBuffer\00"
@g_vk_fp_vkGetBufferMemoryRequirements = internal global ptr null, align 8
@.vk_nm_vkGetBufferMemoryRequirements = private unnamed_addr constant [30 x i8] c"vkGetBufferMemoryRequirements\00"
@g_vk_fp_vkAllocateMemory = internal global ptr null, align 8
@.vk_nm_vkAllocateMemory = private unnamed_addr constant [17 x i8] c"vkAllocateMemory\00"
@g_vk_fp_vkFreeMemory = internal global ptr null, align 8
@.vk_nm_vkFreeMemory = private unnamed_addr constant [13 x i8] c"vkFreeMemory\00"
@g_vk_fp_vkBindBufferMemory = internal global ptr null, align 8
@.vk_nm_vkBindBufferMemory = private unnamed_addr constant [19 x i8] c"vkBindBufferMemory\00"
@g_vk_fp_vkMapMemory = internal global ptr null, align 8
@.vk_nm_vkMapMemory = private unnamed_addr constant [12 x i8] c"vkMapMemory\00"
@g_vk_fp_vkUnmapMemory = internal global ptr null, align 8
@.vk_nm_vkUnmapMemory = private unnamed_addr constant [14 x i8] c"vkUnmapMemory\00"
@g_vk_fp_vkCreateShaderModule = internal global ptr null, align 8
@.vk_nm_vkCreateShaderModule = private unnamed_addr constant [21 x i8] c"vkCreateShaderModule\00"
@g_vk_fp_vkDestroyShaderModule = internal global ptr null, align 8
@.vk_nm_vkDestroyShaderModule = private unnamed_addr constant [22 x i8] c"vkDestroyShaderModule\00"
@g_vk_fp_vkCreateDescriptorSetLayout = internal global ptr null, align 8
@.vk_nm_vkCreateDescriptorSetLayout = private unnamed_addr constant [28 x i8] c"vkCreateDescriptorSetLayout\00"
@g_vk_fp_vkDestroyDescriptorSetLayout = internal global ptr null, align 8
@.vk_nm_vkDestroyDescriptorSetLayout = private unnamed_addr constant [29 x i8] c"vkDestroyDescriptorSetLayout\00"
@g_vk_fp_vkCreatePipelineLayout = internal global ptr null, align 8
@.vk_nm_vkCreatePipelineLayout = private unnamed_addr constant [23 x i8] c"vkCreatePipelineLayout\00"
@g_vk_fp_vkDestroyPipelineLayout = internal global ptr null, align 8
@.vk_nm_vkDestroyPipelineLayout = private unnamed_addr constant [24 x i8] c"vkDestroyPipelineLayout\00"
@g_vk_fp_vkCreatePipelineCache = internal global ptr null, align 8
@.vk_nm_vkCreatePipelineCache = private unnamed_addr constant [22 x i8] c"vkCreatePipelineCache\00"
@g_vk_fp_vkDestroyPipelineCache = internal global ptr null, align 8
@.vk_nm_vkDestroyPipelineCache = private unnamed_addr constant [23 x i8] c"vkDestroyPipelineCache\00"
@g_vk_fp_vkGetPipelineCacheData = internal global ptr null, align 8
@.vk_nm_vkGetPipelineCacheData = private unnamed_addr constant [23 x i8] c"vkGetPipelineCacheData\00"
@g_vk_fp_vkCreateComputePipelines = internal global ptr null, align 8
@.vk_nm_vkCreateComputePipelines = private unnamed_addr constant [25 x i8] c"vkCreateComputePipelines\00"
@g_vk_fp_vkDestroyPipeline = internal global ptr null, align 8
@.vk_nm_vkDestroyPipeline = private unnamed_addr constant [18 x i8] c"vkDestroyPipeline\00"
@g_vk_fp_vkCreateDescriptorPool = internal global ptr null, align 8
@.vk_nm_vkCreateDescriptorPool = private unnamed_addr constant [23 x i8] c"vkCreateDescriptorPool\00"
@g_vk_fp_vkDestroyDescriptorPool = internal global ptr null, align 8
@.vk_nm_vkDestroyDescriptorPool = private unnamed_addr constant [24 x i8] c"vkDestroyDescriptorPool\00"
@g_vk_fp_vkAllocateDescriptorSets = internal global ptr null, align 8
@.vk_nm_vkAllocateDescriptorSets = private unnamed_addr constant [25 x i8] c"vkAllocateDescriptorSets\00"
@g_vk_fp_vkUpdateDescriptorSets = internal global ptr null, align 8
@.vk_nm_vkUpdateDescriptorSets = private unnamed_addr constant [23 x i8] c"vkUpdateDescriptorSets\00"
@g_vk_fp_vkCreateCommandPool = internal global ptr null, align 8
@.vk_nm_vkCreateCommandPool = private unnamed_addr constant [20 x i8] c"vkCreateCommandPool\00"
@g_vk_fp_vkDestroyCommandPool = internal global ptr null, align 8
@.vk_nm_vkDestroyCommandPool = private unnamed_addr constant [21 x i8] c"vkDestroyCommandPool\00"
@g_vk_fp_vkAllocateCommandBuffers = internal global ptr null, align 8
@.vk_nm_vkAllocateCommandBuffers = private unnamed_addr constant [25 x i8] c"vkAllocateCommandBuffers\00"
@g_vk_fp_vkBeginCommandBuffer = internal global ptr null, align 8
@.vk_nm_vkBeginCommandBuffer = private unnamed_addr constant [21 x i8] c"vkBeginCommandBuffer\00"
@g_vk_fp_vkEndCommandBuffer = internal global ptr null, align 8
@.vk_nm_vkEndCommandBuffer = private unnamed_addr constant [19 x i8] c"vkEndCommandBuffer\00"
@g_vk_fp_vkCmdFillBuffer = internal global ptr null, align 8
@.vk_nm_vkCmdFillBuffer = private unnamed_addr constant [16 x i8] c"vkCmdFillBuffer\00"
@g_vk_fp_vkCmdPipelineBarrier = internal global ptr null, align 8
@.vk_nm_vkCmdPipelineBarrier = private unnamed_addr constant [21 x i8] c"vkCmdPipelineBarrier\00"
@g_vk_fp_vkCmdBindPipeline = internal global ptr null, align 8
@.vk_nm_vkCmdBindPipeline = private unnamed_addr constant [18 x i8] c"vkCmdBindPipeline\00"
@g_vk_fp_vkCmdBindDescriptorSets = internal global ptr null, align 8
@.vk_nm_vkCmdBindDescriptorSets = private unnamed_addr constant [24 x i8] c"vkCmdBindDescriptorSets\00"
@g_vk_fp_vkCmdDispatch = internal global ptr null, align 8
@.vk_nm_vkCmdDispatch = private unnamed_addr constant [14 x i8] c"vkCmdDispatch\00"
@g_vk_fp_vkCmdDispatchIndirect = internal global ptr null, align 8
@.vk_nm_vkCmdDispatchIndirect = private unnamed_addr constant [22 x i8] c"vkCmdDispatchIndirect\00"
@g_vk_fp_vkQueueSubmit = internal global ptr null, align 8
@.vk_nm_vkQueueSubmit = private unnamed_addr constant [14 x i8] c"vkQueueSubmit\00"
@g_vk_fp_vkQueueWaitIdle = internal global ptr null, align 8
@.vk_nm_vkQueueWaitIdle = private unnamed_addr constant [16 x i8] c"vkQueueWaitIdle\00"

define i32 @gpu_vk_available() {
entry:
  %cached = load i32, ptr @g_vk_avail, align 4
  %is_set = icmp sge i32 %cached, 0
  br i1 %is_set, label %ret_c, label %probe
ret_c:
  ret i32 %cached
probe:
  %os = call i32 @sys_os_id()
  %is_mac = icmp eq i32 %os, 1
  br i1 %is_mac, label %try_mac1, label %chk_lin
try_mac1:
  %hm1 = call ptr @sys_dlopen(ptr @.vk_s_mac1)
  %okm1 = icmp ne ptr %hm1, null
  br i1 %okm1, label %got_lib, label %try_mac2
try_mac2:
  %hm2 = call ptr @sys_dlopen(ptr @.vk_s_mac2)
  %okm2 = icmp ne ptr %hm2, null
  br i1 %okm2, label %got_lib, label %try_mac3
try_mac3:
  %hm3 = call ptr @sys_dlopen(ptr @.vk_s_mac3)
  %okm3 = icmp ne ptr %hm3, null
  br i1 %okm3, label %got_lib, label %try_mac4
try_mac4:
  %hm4 = call ptr @sys_dlopen(ptr @.vk_s_mac4)
  %okm4 = icmp ne ptr %hm4, null
  br i1 %okm4, label %got_lib, label %try_mac5
try_mac5:
  %hm5 = call ptr @sys_dlopen(ptr @.vk_s_mac5)
  %okm5 = icmp ne ptr %hm5, null
  br i1 %okm5, label %got_lib, label %no_vk
chk_lin:
  %is_lin = icmp eq i32 %os, 2
  br i1 %is_lin, label %try_lin1, label %try_win1
try_lin1:
  %hl1 = call ptr @sys_dlopen(ptr @.vk_s_lin1)
  %okl1 = icmp ne ptr %hl1, null
  br i1 %okl1, label %got_lib, label %try_lin2
try_lin2:
  %hl2 = call ptr @sys_dlopen(ptr @.vk_s_lin2)
  %okl2 = icmp ne ptr %hl2, null
  br i1 %okl2, label %got_lib, label %no_vk
try_win1:
  %hw1 = call ptr @sys_dlopen(ptr @.vk_s_win1)
  %okw1 = icmp ne ptr %hw1, null
  br i1 %okw1, label %got_lib, label %no_vk
got_lib:
  %h = phi ptr [ %hm1, %try_mac1 ], [ %hm2, %try_mac2 ], [ %hm3, %try_mac3 ], [ %hm4, %try_mac4 ], [ %hm5, %try_mac5 ], [ %hl1, %try_lin1 ], [ %hl2, %try_lin2 ], [ %hw1, %try_win1 ]
  %gipa = call ptr @sys_dlsym(ptr %h, ptr @.vk_s_gipa)
  %okg = icmp ne ptr %gipa, null
  br i1 %okg, label %yes_vk, label %no_vk
yes_vk:
  store ptr %h, ptr @g_vk_lib, align 8
  store ptr %gipa, ptr @g_vk_gipa, align 8
  %p_enum = call ptr %gipa(ptr null, ptr @.vk_nm_vkEnumerateInstanceExtensionProperties)
  store ptr %p_enum, ptr @g_vk_fp_vkEnumerateInstanceExtensionProperties, align 8
  %p_ci = call ptr %gipa(ptr null, ptr @.vk_nm_vkCreateInstance)
  store ptr %p_ci, ptr @g_vk_fp_vkCreateInstance, align 8
  %ok_ci = icmp ne ptr %p_ci, null
  br i1 %ok_ci, label %ok_done, label %no_vk
ok_done:
  store i32 1, ptr @g_vk_avail, align 4
  ret i32 1
no_vk:
  store i32 0, ptr @g_vk_avail, align 4
  ret i32 0
}

define internal void @gpu_vk_load_instance(ptr %inst) {
entry:
  %gipa = load ptr, ptr @g_vk_gipa, align 8
  %p3 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkDestroyInstance)
  store ptr %p3, ptr @g_vk_fp_vkDestroyInstance, align 8
  %p4 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkEnumeratePhysicalDevices)
  store ptr %p4, ptr @g_vk_fp_vkEnumeratePhysicalDevices, align 8
  %p5 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkGetPhysicalDeviceProperties)
  store ptr %p5, ptr @g_vk_fp_vkGetPhysicalDeviceProperties, align 8
  %p6 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkGetPhysicalDeviceFeatures)
  store ptr %p6, ptr @g_vk_fp_vkGetPhysicalDeviceFeatures, align 8
  %p7 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkGetPhysicalDeviceMemoryProperties)
  store ptr %p7, ptr @g_vk_fp_vkGetPhysicalDeviceMemoryProperties, align 8
  %p8 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkGetPhysicalDeviceQueueFamilyProperties)
  store ptr %p8, ptr @g_vk_fp_vkGetPhysicalDeviceQueueFamilyProperties, align 8
  %p9 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkEnumerateDeviceExtensionProperties)
  store ptr %p9, ptr @g_vk_fp_vkEnumerateDeviceExtensionProperties, align 8
  %p10 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkCreateDevice)
  store ptr %p10, ptr @g_vk_fp_vkCreateDevice, align 8
  %p11 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkDestroyDevice)
  store ptr %p11, ptr @g_vk_fp_vkDestroyDevice, align 8
  %p12 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkGetDeviceQueue)
  store ptr %p12, ptr @g_vk_fp_vkGetDeviceQueue, align 8
  %p13 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkCreateBuffer)
  store ptr %p13, ptr @g_vk_fp_vkCreateBuffer, align 8
  %p14 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkDestroyBuffer)
  store ptr %p14, ptr @g_vk_fp_vkDestroyBuffer, align 8
  %p15 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkGetBufferMemoryRequirements)
  store ptr %p15, ptr @g_vk_fp_vkGetBufferMemoryRequirements, align 8
  %p16 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkAllocateMemory)
  store ptr %p16, ptr @g_vk_fp_vkAllocateMemory, align 8
  %p17 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkFreeMemory)
  store ptr %p17, ptr @g_vk_fp_vkFreeMemory, align 8
  %p18 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkBindBufferMemory)
  store ptr %p18, ptr @g_vk_fp_vkBindBufferMemory, align 8
  %p19 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkMapMemory)
  store ptr %p19, ptr @g_vk_fp_vkMapMemory, align 8
  %p20 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkUnmapMemory)
  store ptr %p20, ptr @g_vk_fp_vkUnmapMemory, align 8
  %p21 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkCreateShaderModule)
  store ptr %p21, ptr @g_vk_fp_vkCreateShaderModule, align 8
  %p22 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkDestroyShaderModule)
  store ptr %p22, ptr @g_vk_fp_vkDestroyShaderModule, align 8
  %p23 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkCreateDescriptorSetLayout)
  store ptr %p23, ptr @g_vk_fp_vkCreateDescriptorSetLayout, align 8
  %p24 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkDestroyDescriptorSetLayout)
  store ptr %p24, ptr @g_vk_fp_vkDestroyDescriptorSetLayout, align 8
  %p25 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkCreatePipelineLayout)
  store ptr %p25, ptr @g_vk_fp_vkCreatePipelineLayout, align 8
  %p26 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkDestroyPipelineLayout)
  store ptr %p26, ptr @g_vk_fp_vkDestroyPipelineLayout, align 8
  %p27 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkCreatePipelineCache)
  store ptr %p27, ptr @g_vk_fp_vkCreatePipelineCache, align 8
  %p28 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkDestroyPipelineCache)
  store ptr %p28, ptr @g_vk_fp_vkDestroyPipelineCache, align 8
  %p29 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkGetPipelineCacheData)
  store ptr %p29, ptr @g_vk_fp_vkGetPipelineCacheData, align 8
  %p30 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkCreateComputePipelines)
  store ptr %p30, ptr @g_vk_fp_vkCreateComputePipelines, align 8
  %p31 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkDestroyPipeline)
  store ptr %p31, ptr @g_vk_fp_vkDestroyPipeline, align 8
  %p32 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkCreateDescriptorPool)
  store ptr %p32, ptr @g_vk_fp_vkCreateDescriptorPool, align 8
  %p33 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkDestroyDescriptorPool)
  store ptr %p33, ptr @g_vk_fp_vkDestroyDescriptorPool, align 8
  %p34 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkAllocateDescriptorSets)
  store ptr %p34, ptr @g_vk_fp_vkAllocateDescriptorSets, align 8
  %p35 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkUpdateDescriptorSets)
  store ptr %p35, ptr @g_vk_fp_vkUpdateDescriptorSets, align 8
  %p36 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkCreateCommandPool)
  store ptr %p36, ptr @g_vk_fp_vkCreateCommandPool, align 8
  %p37 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkDestroyCommandPool)
  store ptr %p37, ptr @g_vk_fp_vkDestroyCommandPool, align 8
  %p38 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkAllocateCommandBuffers)
  store ptr %p38, ptr @g_vk_fp_vkAllocateCommandBuffers, align 8
  %p39 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkBeginCommandBuffer)
  store ptr %p39, ptr @g_vk_fp_vkBeginCommandBuffer, align 8
  %p40 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkEndCommandBuffer)
  store ptr %p40, ptr @g_vk_fp_vkEndCommandBuffer, align 8
  %p41 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkCmdFillBuffer)
  store ptr %p41, ptr @g_vk_fp_vkCmdFillBuffer, align 8
  %p42 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkCmdPipelineBarrier)
  store ptr %p42, ptr @g_vk_fp_vkCmdPipelineBarrier, align 8
  %p43 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkCmdBindPipeline)
  store ptr %p43, ptr @g_vk_fp_vkCmdBindPipeline, align 8
  %p44 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkCmdBindDescriptorSets)
  store ptr %p44, ptr @g_vk_fp_vkCmdBindDescriptorSets, align 8
  %p45 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkCmdDispatch)
  store ptr %p45, ptr @g_vk_fp_vkCmdDispatch, align 8
  %p46 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkCmdDispatchIndirect)
  store ptr %p46, ptr @g_vk_fp_vkCmdDispatchIndirect, align 8
  %p47 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkQueueSubmit)
  store ptr %p47, ptr @g_vk_fp_vkQueueSubmit, align 8
  %p48 = call ptr %gipa(ptr %inst, ptr @.vk_nm_vkQueueWaitIdle)
  store ptr %p48, ptr @g_vk_fp_vkQueueWaitIdle, align 8
  ret void
}

define i32 @vkEnumerateInstanceExtensionProperties(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %av = call i32 @gpu_vk_available()
  %ok = icmp ne i32 %av, 0
  br i1 %ok, label %go, label %fail
go:
  %fp = load ptr, ptr @g_vk_fp_vkEnumerateInstanceExtensionProperties, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  %r = call i32 %fp(ptr %a1, ptr %a2, ptr %a3)
  ret i32 %r
fail:
  ret i32 -3
}

define i32 @vkCreateInstance(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %av = call i32 @gpu_vk_available()
  %ok = icmp ne i32 %av, 0
  br i1 %ok, label %go, label %fail
go:
  %fp = load ptr, ptr @g_vk_fp_vkCreateInstance, align 8
  %r = call i32 %fp(ptr %a1, ptr %a2, ptr %a3)
  %okr = icmp eq i32 %r, 0
  br i1 %okr, label %load_all, label %ret_r
load_all:
  %inst = load ptr, ptr %a3, align 8
  call void @gpu_vk_load_instance(ptr %inst)
  br label %ret_r
ret_r:
  ret i32 %r
fail:
  ret i32 -3
}

define void @vkDestroyInstance(ptr %a1, ptr %a2) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkDestroyInstance, align 8
  tail call void %fp(ptr %a1, ptr %a2)
  ret void
}

define i32 @vkEnumeratePhysicalDevices(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkEnumeratePhysicalDevices, align 8
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3)
  ret i32 %r
}

define void @vkGetPhysicalDeviceProperties(ptr %a1, ptr %a2) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkGetPhysicalDeviceProperties, align 8
  tail call void %fp(ptr %a1, ptr %a2)
  ret void
}

define void @vkGetPhysicalDeviceFeatures(ptr %a1, ptr %a2) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkGetPhysicalDeviceFeatures, align 8
  tail call void %fp(ptr %a1, ptr %a2)
  ret void
}

define void @vkGetPhysicalDeviceMemoryProperties(ptr %a1, ptr %a2) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkGetPhysicalDeviceMemoryProperties, align 8
  tail call void %fp(ptr %a1, ptr %a2)
  ret void
}

define void @vkGetPhysicalDeviceQueueFamilyProperties(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkGetPhysicalDeviceQueueFamilyProperties, align 8
  tail call void %fp(ptr %a1, ptr %a2, ptr %a3)
  ret void
}

define i32 @vkEnumerateDeviceExtensionProperties(ptr %a1, ptr %a2, ptr %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkEnumerateDeviceExtensionProperties, align 8
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3, ptr %a4)
  ret i32 %r
}

define i32 @vkCreateDevice(ptr %a1, ptr %a2, ptr %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCreateDevice, align 8
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3, ptr %a4)
  ret i32 %r
}

define void @vkDestroyDevice(ptr %a1, ptr %a2) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkDestroyDevice, align 8
  tail call void %fp(ptr %a1, ptr %a2)
  ret void
}

define void @vkGetDeviceQueue(ptr %a1, i32 %a2, i32 %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkGetDeviceQueue, align 8
  tail call void %fp(ptr %a1, i32 %a2, i32 %a3, ptr %a4)
  ret void
}

define i32 @vkCreateBuffer(ptr %a1, ptr %a2, ptr %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCreateBuffer, align 8
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3, ptr %a4)
  ret i32 %r
}

define void @vkDestroyBuffer(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkDestroyBuffer, align 8
  tail call void %fp(ptr %a1, ptr %a2, ptr %a3)
  ret void
}

define void @vkGetBufferMemoryRequirements(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkGetBufferMemoryRequirements, align 8
  tail call void %fp(ptr %a1, ptr %a2, ptr %a3)
  ret void
}

define i32 @vkAllocateMemory(ptr %a1, ptr %a2, ptr %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkAllocateMemory, align 8
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3, ptr %a4)
  ret i32 %r
}

define void @vkFreeMemory(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkFreeMemory, align 8
  tail call void %fp(ptr %a1, ptr %a2, ptr %a3)
  ret void
}

define i32 @vkBindBufferMemory(ptr %a1, ptr %a2, ptr %a3, i64 %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkBindBufferMemory, align 8
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3, i64 %a4)
  ret i32 %r
}

define i32 @vkMapMemory(ptr %a1, ptr %a2, i64 %a3, i64 %a4, i32 %a5, ptr %a6) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkMapMemory, align 8
  %r = tail call i32 %fp(ptr %a1, ptr %a2, i64 %a3, i64 %a4, i32 %a5, ptr %a6)
  ret i32 %r
}

define void @vkUnmapMemory(ptr %a1, ptr %a2) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkUnmapMemory, align 8
  tail call void %fp(ptr %a1, ptr %a2)
  ret void
}

define i32 @vkCreateShaderModule(ptr %a1, ptr %a2, ptr %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCreateShaderModule, align 8
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3, ptr %a4)
  ret i32 %r
}

define void @vkDestroyShaderModule(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkDestroyShaderModule, align 8
  tail call void %fp(ptr %a1, ptr %a2, ptr %a3)
  ret void
}

define i32 @vkCreateDescriptorSetLayout(ptr %a1, ptr %a2, ptr %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCreateDescriptorSetLayout, align 8
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3, ptr %a4)
  ret i32 %r
}

define void @vkDestroyDescriptorSetLayout(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkDestroyDescriptorSetLayout, align 8
  tail call void %fp(ptr %a1, ptr %a2, ptr %a3)
  ret void
}

define i32 @vkCreatePipelineLayout(ptr %a1, ptr %a2, ptr %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCreatePipelineLayout, align 8
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3, ptr %a4)
  ret i32 %r
}

define void @vkDestroyPipelineLayout(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkDestroyPipelineLayout, align 8
  tail call void %fp(ptr %a1, ptr %a2, ptr %a3)
  ret void
}

define i32 @vkCreatePipelineCache(ptr %a1, ptr %a2, ptr %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCreatePipelineCache, align 8
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3, ptr %a4)
  ret i32 %r
}

define void @vkDestroyPipelineCache(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkDestroyPipelineCache, align 8
  tail call void %fp(ptr %a1, ptr %a2, ptr %a3)
  ret void
}

define i32 @vkGetPipelineCacheData(ptr %a1, ptr %a2, ptr %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkGetPipelineCacheData, align 8
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3, ptr %a4)
  ret i32 %r
}

define i32 @vkCreateComputePipelines(ptr %a1, ptr %a2, i32 %a3, ptr %a4, ptr %a5, ptr %a6) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCreateComputePipelines, align 8
  %r = tail call i32 %fp(ptr %a1, ptr %a2, i32 %a3, ptr %a4, ptr %a5, ptr %a6)
  ret i32 %r
}

define void @vkDestroyPipeline(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkDestroyPipeline, align 8
  tail call void %fp(ptr %a1, ptr %a2, ptr %a3)
  ret void
}

define i32 @vkCreateDescriptorPool(ptr %a1, ptr %a2, ptr %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCreateDescriptorPool, align 8
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3, ptr %a4)
  ret i32 %r
}

define void @vkDestroyDescriptorPool(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkDestroyDescriptorPool, align 8
  tail call void %fp(ptr %a1, ptr %a2, ptr %a3)
  ret void
}

define i32 @vkAllocateDescriptorSets(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkAllocateDescriptorSets, align 8
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3)
  ret i32 %r
}

define void @vkUpdateDescriptorSets(ptr %a1, i32 %a2, ptr %a3, i32 %a4, ptr %a5) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkUpdateDescriptorSets, align 8
  tail call void %fp(ptr %a1, i32 %a2, ptr %a3, i32 %a4, ptr %a5)
  ret void
}

define i32 @vkCreateCommandPool(ptr %a1, ptr %a2, ptr %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCreateCommandPool, align 8
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3, ptr %a4)
  ret i32 %r
}

define void @vkDestroyCommandPool(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkDestroyCommandPool, align 8
  tail call void %fp(ptr %a1, ptr %a2, ptr %a3)
  ret void
}

define i32 @vkAllocateCommandBuffers(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkAllocateCommandBuffers, align 8
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3)
  ret i32 %r
}

define i32 @vkBeginCommandBuffer(ptr %a1, ptr %a2) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkBeginCommandBuffer, align 8
  %r = tail call i32 %fp(ptr %a1, ptr %a2)
  ret i32 %r
}

define i32 @vkEndCommandBuffer(ptr %a1) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkEndCommandBuffer, align 8
  %r = tail call i32 %fp(ptr %a1)
  ret i32 %r
}

define void @vkCmdFillBuffer(ptr %a1, ptr %a2, i64 %a3, i64 %a4, i32 %a5) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCmdFillBuffer, align 8
  tail call void %fp(ptr %a1, ptr %a2, i64 %a3, i64 %a4, i32 %a5)
  ret void
}

define void @vkCmdPipelineBarrier(ptr %a1, i32 %a2, i32 %a3, i32 %a4, i32 %a5, ptr %a6, i32 %a7, ptr %a8, i32 %a9, ptr %a10) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCmdPipelineBarrier, align 8
  tail call void %fp(ptr %a1, i32 %a2, i32 %a3, i32 %a4, i32 %a5, ptr %a6, i32 %a7, ptr %a8, i32 %a9, ptr %a10)
  ret void
}

define void @vkCmdBindPipeline(ptr %a1, i32 %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCmdBindPipeline, align 8
  tail call void %fp(ptr %a1, i32 %a2, ptr %a3)
  ret void
}

define void @vkCmdBindDescriptorSets(ptr %a1, i32 %a2, ptr %a3, i32 %a4, i32 %a5, ptr %a6, i32 %a7, ptr %a8) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCmdBindDescriptorSets, align 8
  tail call void %fp(ptr %a1, i32 %a2, ptr %a3, i32 %a4, i32 %a5, ptr %a6, i32 %a7, ptr %a8)
  ret void
}

define void @vkCmdDispatch(ptr %a1, i32 %a2, i32 %a3, i32 %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCmdDispatch, align 8
  tail call void %fp(ptr %a1, i32 %a2, i32 %a3, i32 %a4)
  ret void
}

define void @vkCmdDispatchIndirect(ptr %a1, ptr %a2, i64 %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCmdDispatchIndirect, align 8
  tail call void %fp(ptr %a1, ptr %a2, i64 %a3)
  ret void
}

define i32 @vkQueueSubmit(ptr %a1, i32 %a2, ptr %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkQueueSubmit, align 8
  %r = tail call i32 %fp(ptr %a1, i32 %a2, ptr %a3, ptr %a4)
  ret i32 %r
}

define i32 @vkQueueWaitIdle(ptr %a1) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkQueueWaitIdle, align 8
  %r = tail call i32 %fp(ptr %a1)
  ret i32 %r
}

