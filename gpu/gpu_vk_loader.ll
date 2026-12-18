; =============================================================================
; IronTLA Cross-Platform Dynamic Vulkan 1.1+ Loader (Pure Target-Independent IR)
; =============================================================================
; Loads libvulkan/MoltenVK lazily at runtime via @sys_dlopen/@sys_dlsym and
; resolves all 48 core Vulkan functions through vkGetInstanceProcAddr.
; Zero compile-time -lvulkan dependency; works on macOS, Linux, and Windows.
; =============================================================================

declare ptr @sys_dlopen(ptr)
declare ptr @sys_dlsym(ptr, ptr)
declare i32 @sys_dlclose(ptr)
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

define internal i1 @vk_try_lib(ptr %path) {
entry:
  %h = call ptr @sys_dlopen(ptr %path)
  %ok_h = icmp ne ptr %h, null
  br i1 %ok_h, label %chk_gipa, label %fail
chk_gipa:
  %gipa = call ptr @sys_dlsym(ptr %h, ptr @.vk_s_gipa)
  %ok_g = icmp ne ptr %gipa, null
  br i1 %ok_g, label %chk_ci, label %fail_close
chk_ci:
  %p_ci = call ptr %gipa(ptr null, ptr @.vk_nm_vkCreateInstance)
  %ok_ci = icmp ne ptr %p_ci, null
  br i1 %ok_ci, label %ok, label %fail_close
ok:
  %p_enum = call ptr %gipa(ptr null, ptr @.vk_nm_vkEnumerateInstanceExtensionProperties)
  store ptr %h, ptr @g_vk_lib, align 8
  store ptr %gipa, ptr @g_vk_gipa, align 8
  store ptr %p_enum, ptr @g_vk_fp_vkEnumerateInstanceExtensionProperties, align 8
  store ptr %p_ci, ptr @g_vk_fp_vkCreateInstance, align 8
  ret i1 true
fail_close:
  call i32 @sys_dlclose(ptr %h)
  br label %fail
fail:
  ret i1 false
}

define i32 @gpu_vk_available() {
entry:
  %cached = load atomic i32, ptr @g_vk_avail acquire, align 4
  %is_set = icmp sge i32 %cached, 0
  br i1 %is_set, label %ret_c, label %probe
ret_c:
  ret i32 %cached
probe:
  %os = call i32 @sys_os_id()
  %is_mac = icmp eq i32 %os, 1
  br i1 %is_mac, label %try_mac1, label %chk_lin
try_mac1:
  %okm1 = call i1 @vk_try_lib(ptr @.vk_s_mac1)
  br i1 %okm1, label %ok_done, label %try_mac2
try_mac2:
  %okm2 = call i1 @vk_try_lib(ptr @.vk_s_mac2)
  br i1 %okm2, label %ok_done, label %try_mac3
try_mac3:
  %okm3 = call i1 @vk_try_lib(ptr @.vk_s_mac3)
  br i1 %okm3, label %ok_done, label %try_mac4
try_mac4:
  %okm4 = call i1 @vk_try_lib(ptr @.vk_s_mac4)
  br i1 %okm4, label %ok_done, label %try_mac5
try_mac5:
  %okm5 = call i1 @vk_try_lib(ptr @.vk_s_mac5)
  br i1 %okm5, label %ok_done, label %no_vk
chk_lin:
  %is_lin = icmp eq i32 %os, 2
  br i1 %is_lin, label %try_lin1, label %try_win1
try_lin1:
  %okl1 = call i1 @vk_try_lib(ptr @.vk_s_lin1)
  br i1 %okl1, label %ok_done, label %try_lin2
try_lin2:
  %okl2 = call i1 @vk_try_lib(ptr @.vk_s_lin2)
  br i1 %okl2, label %ok_done, label %no_vk
try_win1:
  %okw1 = call i1 @vk_try_lib(ptr @.vk_s_win1)
  br i1 %okw1, label %ok_done, label %no_vk
ok_done:
  store atomic i32 1, ptr @g_vk_avail release, align 4
  ret i32 1
no_vk:
  store atomic i32 0, ptr @g_vk_avail release, align 4
  ret i32 0
}

define internal i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr %nm, ptr %slot) {
entry:
  %p = call ptr %gipa(ptr %inst, ptr %nm)
  store ptr %p, ptr %slot, align 8
  %ok = icmp ne ptr %p, null
  ret i1 %ok
}

define internal i1 @gpu_vk_load_instance(ptr %inst) {
entry:
  %gipa = load ptr, ptr @g_vk_gipa, align 8
  %ok3 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkDestroyInstance, ptr @g_vk_fp_vkDestroyInstance)
  %ok4 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkEnumeratePhysicalDevices, ptr @g_vk_fp_vkEnumeratePhysicalDevices)
  %ok5 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkGetPhysicalDeviceProperties, ptr @g_vk_fp_vkGetPhysicalDeviceProperties)
  %ok6 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkGetPhysicalDeviceFeatures, ptr @g_vk_fp_vkGetPhysicalDeviceFeatures)
  %ok7 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkGetPhysicalDeviceMemoryProperties, ptr @g_vk_fp_vkGetPhysicalDeviceMemoryProperties)
  %ok8 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkGetPhysicalDeviceQueueFamilyProperties, ptr @g_vk_fp_vkGetPhysicalDeviceQueueFamilyProperties)
  %ok9 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkEnumerateDeviceExtensionProperties, ptr @g_vk_fp_vkEnumerateDeviceExtensionProperties)
  %ok10 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkCreateDevice, ptr @g_vk_fp_vkCreateDevice)
  %ok11 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkDestroyDevice, ptr @g_vk_fp_vkDestroyDevice)
  %ok12 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkGetDeviceQueue, ptr @g_vk_fp_vkGetDeviceQueue)
  %ok13 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkCreateBuffer, ptr @g_vk_fp_vkCreateBuffer)
  %ok14 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkDestroyBuffer, ptr @g_vk_fp_vkDestroyBuffer)
  %ok15 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkGetBufferMemoryRequirements, ptr @g_vk_fp_vkGetBufferMemoryRequirements)
  %ok16 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkAllocateMemory, ptr @g_vk_fp_vkAllocateMemory)
  %ok17 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkFreeMemory, ptr @g_vk_fp_vkFreeMemory)
  %ok18 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkBindBufferMemory, ptr @g_vk_fp_vkBindBufferMemory)
  %ok19 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkMapMemory, ptr @g_vk_fp_vkMapMemory)
  %ok20 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkUnmapMemory, ptr @g_vk_fp_vkUnmapMemory)
  %ok21 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkCreateShaderModule, ptr @g_vk_fp_vkCreateShaderModule)
  %ok22 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkDestroyShaderModule, ptr @g_vk_fp_vkDestroyShaderModule)
  %ok23 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkCreateDescriptorSetLayout, ptr @g_vk_fp_vkCreateDescriptorSetLayout)
  %ok24 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkDestroyDescriptorSetLayout, ptr @g_vk_fp_vkDestroyDescriptorSetLayout)
  %ok25 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkCreatePipelineLayout, ptr @g_vk_fp_vkCreatePipelineLayout)
  %ok26 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkDestroyPipelineLayout, ptr @g_vk_fp_vkDestroyPipelineLayout)
  %ok27 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkCreatePipelineCache, ptr @g_vk_fp_vkCreatePipelineCache)
  %ok28 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkDestroyPipelineCache, ptr @g_vk_fp_vkDestroyPipelineCache)
  %ok29 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkGetPipelineCacheData, ptr @g_vk_fp_vkGetPipelineCacheData)
  %ok30 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkCreateComputePipelines, ptr @g_vk_fp_vkCreateComputePipelines)
  %ok31 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkDestroyPipeline, ptr @g_vk_fp_vkDestroyPipeline)
  %ok32 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkCreateDescriptorPool, ptr @g_vk_fp_vkCreateDescriptorPool)
  %ok33 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkDestroyDescriptorPool, ptr @g_vk_fp_vkDestroyDescriptorPool)
  %ok34 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkAllocateDescriptorSets, ptr @g_vk_fp_vkAllocateDescriptorSets)
  %ok35 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkUpdateDescriptorSets, ptr @g_vk_fp_vkUpdateDescriptorSets)
  %ok36 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkCreateCommandPool, ptr @g_vk_fp_vkCreateCommandPool)
  %ok37 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkDestroyCommandPool, ptr @g_vk_fp_vkDestroyCommandPool)
  %ok38 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkAllocateCommandBuffers, ptr @g_vk_fp_vkAllocateCommandBuffers)
  %ok39 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkBeginCommandBuffer, ptr @g_vk_fp_vkBeginCommandBuffer)
  %ok40 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkEndCommandBuffer, ptr @g_vk_fp_vkEndCommandBuffer)
  %ok41 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkCmdFillBuffer, ptr @g_vk_fp_vkCmdFillBuffer)
  %ok42 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkCmdPipelineBarrier, ptr @g_vk_fp_vkCmdPipelineBarrier)
  %ok43 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkCmdBindPipeline, ptr @g_vk_fp_vkCmdBindPipeline)
  %ok44 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkCmdBindDescriptorSets, ptr @g_vk_fp_vkCmdBindDescriptorSets)
  %ok45 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkCmdDispatch, ptr @g_vk_fp_vkCmdDispatch)
  %ok46 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkCmdDispatchIndirect, ptr @g_vk_fp_vkCmdDispatchIndirect)
  %ok47 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkQueueSubmit, ptr @g_vk_fp_vkQueueSubmit)
  %ok48 = call i1 @vk_load_sym(ptr %gipa, ptr %inst, ptr @.vk_nm_vkQueueWaitIdle, ptr @g_vk_fp_vkQueueWaitIdle)
  %a01 = and i1 %ok3, %ok4
  %a02 = and i1 %a01, %ok5
  %a03 = and i1 %a02, %ok6
  %a04 = and i1 %a03, %ok7
  %a05 = and i1 %a04, %ok8
  %a06 = and i1 %a05, %ok9
  %a07 = and i1 %a06, %ok10
  %a08 = and i1 %a07, %ok11
  %a09 = and i1 %a08, %ok12
  %a10 = and i1 %a09, %ok13
  %a11 = and i1 %a10, %ok14
  %a12 = and i1 %a11, %ok15
  %a13 = and i1 %a12, %ok16
  %a14 = and i1 %a13, %ok17
  %a15 = and i1 %a14, %ok18
  %a16 = and i1 %a15, %ok19
  %a17 = and i1 %a16, %ok20
  %a18 = and i1 %a17, %ok21
  %a19 = and i1 %a18, %ok22
  %a20 = and i1 %a19, %ok23
  %a21 = and i1 %a20, %ok24
  %a22 = and i1 %a21, %ok25
  %a23 = and i1 %a22, %ok26
  %a24 = and i1 %a23, %ok27
  %a25 = and i1 %a24, %ok28
  %a26 = and i1 %a25, %ok29
  %a27 = and i1 %a26, %ok30
  %a28 = and i1 %a27, %ok31
  %a29 = and i1 %a28, %ok32
  %a30 = and i1 %a29, %ok33
  %a31 = and i1 %a30, %ok34
  %a32 = and i1 %a31, %ok35
  %a33 = and i1 %a32, %ok36
  %a34 = and i1 %a33, %ok37
  %a35 = and i1 %a34, %ok38
  %a36 = and i1 %a35, %ok39
  %a37 = and i1 %a36, %ok40
  %a38 = and i1 %a37, %ok41
  %a39 = and i1 %a38, %ok42
  %a40 = and i1 %a39, %ok43
  %a41 = and i1 %a40, %ok44
  %a42 = and i1 %a41, %ok45
  %a43 = and i1 %a42, %ok46
  %a44 = and i1 %a43, %ok47
  %a45 = and i1 %a44, %ok48
  ret i1 %a45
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
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  %r = call i32 %fp(ptr %a1, ptr %a2, ptr %a3)
  %okr = icmp eq i32 %r, 0
  br i1 %okr, label %load_all, label %ret_r
load_all:
  %inst = load ptr, ptr %a3, align 8
  %all_ok = call i1 @gpu_vk_load_instance(ptr %inst)
  br i1 %all_ok, label %ret_r, label %rollback
rollback:
  %di = load ptr, ptr @g_vk_fp_vkDestroyInstance, align 8
  %ok_di = icmp ne ptr %di, null
  br i1 %ok_di, label %do_di, label %clear_out
do_di:
  call void %di(ptr %inst, ptr %a2)
  br label %clear_out
clear_out:
  store ptr null, ptr %a3, align 8
  ret i32 -3
ret_r:
  ret i32 %r
fail:
  ret i32 -3
}

define void @vkDestroyInstance(ptr %a1, ptr %a2) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkDestroyInstance, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, ptr %a2)
  ret void
fail:
  ret void
}

define i32 @vkEnumeratePhysicalDevices(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkEnumeratePhysicalDevices, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3)
  ret i32 %r
fail:
  ret i32 -3
}

define void @vkGetPhysicalDeviceProperties(ptr %a1, ptr %a2) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkGetPhysicalDeviceProperties, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, ptr %a2)
  ret void
fail:
  ret void
}

define void @vkGetPhysicalDeviceFeatures(ptr %a1, ptr %a2) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkGetPhysicalDeviceFeatures, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, ptr %a2)
  ret void
fail:
  ret void
}

define void @vkGetPhysicalDeviceMemoryProperties(ptr %a1, ptr %a2) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkGetPhysicalDeviceMemoryProperties, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, ptr %a2)
  ret void
fail:
  ret void
}

define void @vkGetPhysicalDeviceQueueFamilyProperties(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkGetPhysicalDeviceQueueFamilyProperties, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, ptr %a2, ptr %a3)
  ret void
fail:
  ret void
}

define i32 @vkEnumerateDeviceExtensionProperties(ptr %a1, ptr %a2, ptr %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkEnumerateDeviceExtensionProperties, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3, ptr %a4)
  ret i32 %r
fail:
  ret i32 -3
}

define i32 @vkCreateDevice(ptr %a1, ptr %a2, ptr %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCreateDevice, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3, ptr %a4)
  ret i32 %r
fail:
  ret i32 -3
}

define void @vkDestroyDevice(ptr %a1, ptr %a2) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkDestroyDevice, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, ptr %a2)
  ret void
fail:
  ret void
}

define void @vkGetDeviceQueue(ptr %a1, i32 %a2, i32 %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkGetDeviceQueue, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, i32 %a2, i32 %a3, ptr %a4)
  ret void
fail:
  ret void
}

define i32 @vkCreateBuffer(ptr %a1, ptr %a2, ptr %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCreateBuffer, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3, ptr %a4)
  ret i32 %r
fail:
  ret i32 -3
}

define void @vkDestroyBuffer(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkDestroyBuffer, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, ptr %a2, ptr %a3)
  ret void
fail:
  ret void
}

define void @vkGetBufferMemoryRequirements(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkGetBufferMemoryRequirements, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, ptr %a2, ptr %a3)
  ret void
fail:
  ret void
}

define i32 @vkAllocateMemory(ptr %a1, ptr %a2, ptr %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkAllocateMemory, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3, ptr %a4)
  ret i32 %r
fail:
  ret i32 -3
}

define void @vkFreeMemory(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkFreeMemory, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, ptr %a2, ptr %a3)
  ret void
fail:
  ret void
}

define i32 @vkBindBufferMemory(ptr %a1, ptr %a2, ptr %a3, i64 %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkBindBufferMemory, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3, i64 %a4)
  ret i32 %r
fail:
  ret i32 -3
}

define i32 @vkMapMemory(ptr %a1, ptr %a2, i64 %a3, i64 %a4, i32 %a5, ptr %a6) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkMapMemory, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  %r = tail call i32 %fp(ptr %a1, ptr %a2, i64 %a3, i64 %a4, i32 %a5, ptr %a6)
  ret i32 %r
fail:
  ret i32 -3
}

define void @vkUnmapMemory(ptr %a1, ptr %a2) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkUnmapMemory, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, ptr %a2)
  ret void
fail:
  ret void
}

define i32 @vkCreateShaderModule(ptr %a1, ptr %a2, ptr %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCreateShaderModule, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3, ptr %a4)
  ret i32 %r
fail:
  ret i32 -3
}

define void @vkDestroyShaderModule(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkDestroyShaderModule, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, ptr %a2, ptr %a3)
  ret void
fail:
  ret void
}

define i32 @vkCreateDescriptorSetLayout(ptr %a1, ptr %a2, ptr %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCreateDescriptorSetLayout, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3, ptr %a4)
  ret i32 %r
fail:
  ret i32 -3
}

define void @vkDestroyDescriptorSetLayout(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkDestroyDescriptorSetLayout, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, ptr %a2, ptr %a3)
  ret void
fail:
  ret void
}

define i32 @vkCreatePipelineLayout(ptr %a1, ptr %a2, ptr %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCreatePipelineLayout, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3, ptr %a4)
  ret i32 %r
fail:
  ret i32 -3
}

define void @vkDestroyPipelineLayout(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkDestroyPipelineLayout, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, ptr %a2, ptr %a3)
  ret void
fail:
  ret void
}

define i32 @vkCreatePipelineCache(ptr %a1, ptr %a2, ptr %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCreatePipelineCache, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3, ptr %a4)
  ret i32 %r
fail:
  ret i32 -3
}

define void @vkDestroyPipelineCache(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkDestroyPipelineCache, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, ptr %a2, ptr %a3)
  ret void
fail:
  ret void
}

define i32 @vkGetPipelineCacheData(ptr %a1, ptr %a2, ptr %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkGetPipelineCacheData, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3, ptr %a4)
  ret i32 %r
fail:
  ret i32 -3
}

define i32 @vkCreateComputePipelines(ptr %a1, ptr %a2, i32 %a3, ptr %a4, ptr %a5, ptr %a6) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCreateComputePipelines, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  %r = tail call i32 %fp(ptr %a1, ptr %a2, i32 %a3, ptr %a4, ptr %a5, ptr %a6)
  ret i32 %r
fail:
  ret i32 -3
}

define void @vkDestroyPipeline(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkDestroyPipeline, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, ptr %a2, ptr %a3)
  ret void
fail:
  ret void
}

define i32 @vkCreateDescriptorPool(ptr %a1, ptr %a2, ptr %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCreateDescriptorPool, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3, ptr %a4)
  ret i32 %r
fail:
  ret i32 -3
}

define void @vkDestroyDescriptorPool(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkDestroyDescriptorPool, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, ptr %a2, ptr %a3)
  ret void
fail:
  ret void
}

define i32 @vkAllocateDescriptorSets(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkAllocateDescriptorSets, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3)
  ret i32 %r
fail:
  ret i32 -3
}

define void @vkUpdateDescriptorSets(ptr %a1, i32 %a2, ptr %a3, i32 %a4, ptr %a5) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkUpdateDescriptorSets, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, i32 %a2, ptr %a3, i32 %a4, ptr %a5)
  ret void
fail:
  ret void
}

define i32 @vkCreateCommandPool(ptr %a1, ptr %a2, ptr %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCreateCommandPool, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3, ptr %a4)
  ret i32 %r
fail:
  ret i32 -3
}

define void @vkDestroyCommandPool(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkDestroyCommandPool, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, ptr %a2, ptr %a3)
  ret void
fail:
  ret void
}

define i32 @vkAllocateCommandBuffers(ptr %a1, ptr %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkAllocateCommandBuffers, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  %r = tail call i32 %fp(ptr %a1, ptr %a2, ptr %a3)
  ret i32 %r
fail:
  ret i32 -3
}

define i32 @vkBeginCommandBuffer(ptr %a1, ptr %a2) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkBeginCommandBuffer, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  %r = tail call i32 %fp(ptr %a1, ptr %a2)
  ret i32 %r
fail:
  ret i32 -3
}

define i32 @vkEndCommandBuffer(ptr %a1) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkEndCommandBuffer, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  %r = tail call i32 %fp(ptr %a1)
  ret i32 %r
fail:
  ret i32 -3
}

define void @vkCmdFillBuffer(ptr %a1, ptr %a2, i64 %a3, i64 %a4, i32 %a5) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCmdFillBuffer, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, ptr %a2, i64 %a3, i64 %a4, i32 %a5)
  ret void
fail:
  ret void
}

define void @vkCmdPipelineBarrier(ptr %a1, i32 %a2, i32 %a3, i32 %a4, i32 %a5, ptr %a6, i32 %a7, ptr %a8, i32 %a9, ptr %a10) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCmdPipelineBarrier, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, i32 %a2, i32 %a3, i32 %a4, i32 %a5, ptr %a6, i32 %a7, ptr %a8, i32 %a9, ptr %a10)
  ret void
fail:
  ret void
}

define void @vkCmdBindPipeline(ptr %a1, i32 %a2, ptr %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCmdBindPipeline, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, i32 %a2, ptr %a3)
  ret void
fail:
  ret void
}

define void @vkCmdBindDescriptorSets(ptr %a1, i32 %a2, ptr %a3, i32 %a4, i32 %a5, ptr %a6, i32 %a7, ptr %a8) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCmdBindDescriptorSets, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, i32 %a2, ptr %a3, i32 %a4, i32 %a5, ptr %a6, i32 %a7, ptr %a8)
  ret void
fail:
  ret void
}

define void @vkCmdDispatch(ptr %a1, i32 %a2, i32 %a3, i32 %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCmdDispatch, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, i32 %a2, i32 %a3, i32 %a4)
  ret void
fail:
  ret void
}

define void @vkCmdDispatchIndirect(ptr %a1, ptr %a2, i64 %a3) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkCmdDispatchIndirect, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  tail call void %fp(ptr %a1, ptr %a2, i64 %a3)
  ret void
fail:
  ret void
}

define i32 @vkQueueSubmit(ptr %a1, i32 %a2, ptr %a3, ptr %a4) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkQueueSubmit, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  %r = tail call i32 %fp(ptr %a1, i32 %a2, ptr %a3, ptr %a4)
  ret i32 %r
fail:
  ret i32 -3
}

define i32 @vkQueueWaitIdle(ptr %a1) {
entry:
  %fp = load ptr, ptr @g_vk_fp_vkQueueWaitIdle, align 8
  %okf = icmp ne ptr %fp, null
  br i1 %okf, label %docall, label %fail
docall:
  %r = tail call i32 %fp(ptr %a1)
  ret i32 %r
fail:
  ret i32 -3
}

