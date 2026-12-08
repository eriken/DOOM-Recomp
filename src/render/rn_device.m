// Device bring-up: the engine asks what the GPU can do, then creates its instance, device, queues and window surface.
// The answers come from the Metal device and what this renderer implements, and the objects the engine gets back are
// tokens for the renderer's own state (rn_gpu: the MTLDevice and its command queues; RnSurface: the window's
// CAMetalLayer). DOOM 2016 is a Vulkan 1.0 application: of the extensions it knows it uses surface, win32_surface and
// swapchain; the AMD shader extensions, NV_dedicated_allocation and EXT_debug_marker are not offered.
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include "rn_mtl.h"
#include "rn.h"

int rn_trace;
RnGpu rn_gpu;
static pthread_once_t gpu_once = PTHREAD_ONCE_INIT;
static void gpu_init(void) {
    rn_trace = getenv("RT_RN_TRACE") != NULL;
    id<MTLDevice> d = MTLCreateSystemDefaultDevice();
    if (!d) { RN_LOG("no Metal device\n"); return; }
    rn_gpu.mtl = RN_RETAIN(d);
    snprintf(rn_gpu.name, sizeof rn_gpu.name, "%s", d.name.UTF8String);
    rn_gpu.working_set = d.recommendedMaxWorkingSetSize;
    rn_m4 = [d supportsFamily:MTLGPUFamilyMetal4] && !getenv("RT_RN_METAL3");   // decided here: the device's names show it
    RN_LOG("Metal device %s (Metal %d), working set %.1f GiB, BC %d, sampler LOD bias %s\n", rn_gpu.name, rn_m4 ? 4 : 3,
           rn_gpu.working_set / 1073741824.0, d.supportsBCTextureCompression, rn_lod_bias() ? "on" : "off (needs an M5 or later and macOS 26)");
}
void rn_gpu_init(void) { pthread_once(&gpu_once, gpu_init); }
#define N(a) (sizeof(a) / sizeof *(a))

// ---------------- proc addresses ----------------
// The engine's loaders store the result in their function-pointer globals and give
// up on a null one: each command's entry is its native, or its trap (rn_trap.c).
void I_vulkan_1_dll_vkGetDeviceProcAddr(CPU *c) { RET(A1 ? rn_entry(PTR(A1)) : 0); }
void I_vulkan_1_dll_vkGetInstanceProcAddr(CPU *c) { RET(A1 ? rn_entry(PTR(A1)) : 0); }

// ---------------- extensions ----------------
static const char *const inst_exts[] = {"VK_KHR_surface", "VK_KHR_win32_surface"};
static const char *const dev_exts[] = {"VK_KHR_swapchain"};
// the standard two-call enumeration into the engine's VkExtensionProperties array
static uint32_t enum_exts(const char *const *l, uint32_t n, uint64_t pcount, uint64_t out) {
    uint32_t *count = PTR(pcount);
    if (!out) { *count = n; return VK_SUCCESS; }
    uint32_t k = *count < n ? *count : n;
    VkExtensionProperties *p = PTR(out);
    for (uint32_t i = 0; i < k; i++) { memset(&p[i], 0, sizeof *p); snprintf(p[i].extensionName, sizeof p[i].extensionName, "%s", l[i]); p[i].specVersion = 1; }
    *count = k;
    return k < n ? VK_INCOMPLETE : VK_SUCCESS;
}
// vkEnumerateInstanceExtensionProperties(layerName, count, props)
void I_vulkan_1_dll_vkEnumerateInstanceExtensionProperties(CPU *c) { RET(A0 ? VK_ERROR_LAYER_NOT_PRESENT : enum_exts(inst_exts, N(inst_exts), A1, A2)); }
// vkEnumerateDeviceExtensionProperties(physicalDevice, layerName, count, props)
// The GPU is of Apple family n or later (7: M1, 8: M2, 9: M3 and M4, 10: M5). RT_RN_FAMILY=n makes it answer as a
// family n GPU would, to try the older chips' paths on a newer one.
bool rn_family(int n) {
    static int fam;
    if (!fam) {
        const char *e = getenv("RT_RN_FAMILY");
        if (e && atoi(e) > 0) fam = atoi(e);
        else {
            id<MTLDevice> d = rn_gpu.mtl ? RN_OBJ(id<MTLDevice>, rn_gpu.mtl) : MTLCreateSystemDefaultDevice();
            for (fam = 1; fam < 32 && [d supportsFamily:(MTLGPUFamily)(1001 + fam)]; fam++) {}
        }
    }
    return fam >= n;
}
bool rn_lod_bias(void) { if (@available(macOS 26.0, *)) return rn_family(10); return false; }
void I_vulkan_1_dll_vkEnumerateDeviceExtensionProperties(CPU *c) { RET(A1 ? VK_ERROR_LAYER_NOT_PRESENT : enum_exts(dev_exts, N(dev_exts), A2, A3)); }

// ---------------- instance and physical device ----------------
// vkCreateInstance(createInfo, alloc, *instance): the token is rn_gpu (one GPU, one instance)
void I_vulkan_1_dll_vkCreateInstance(CPU *c) {
    rn_gpu_init();
    const VkInstanceCreateInfo *ci = PTR(A0);
    if (!rn_gpu.mtl) { RET(VK_ERROR_INITIALIZATION_FAILED); return; }
    const VkApplicationInfo *ai = ci->pApplicationInfo;
    RN_LOG("vkCreateInstance: '%s' / '%s', API %u.%u, %u layers, %u extensions\n",
           ai && ai->pApplicationName ? ai->pApplicationName : "", ai && ai->pEngineName ? ai->pEngineName : "",
           ai ? VK_API_VERSION_MAJOR(ai->apiVersion) : 1, ai ? VK_API_VERSION_MINOR(ai->apiVersion) : 0,
           ci->enabledLayerCount, ci->enabledExtensionCount);
    for (uint32_t i = 0; i < ci->enabledExtensionCount; i++) RN_TRACE("  instance extension %s\n", ci->ppEnabledExtensionNames[i]);
    *(uint64_t *)PTR(A2) = RN_TOKEN(&rn_gpu);
    RET(VK_SUCCESS);
}
void I_vulkan_1_dll_vkDestroyInstance(CPU *c) { }
// vkEnumeratePhysicalDevices(instance, count, devices)
void I_vulkan_1_dll_vkEnumeratePhysicalDevices(CPU *c) {
    uint32_t *count = PTR(A1);
    if (!A2) { *count = 1; RET(VK_SUCCESS); return; }
    if (!*count) { RET(VK_INCOMPLETE); return; }
    *(uint64_t *)PTR(A2) = RN_TOKEN(&rn_gpu); *count = 1;
    RET(VK_SUCCESS);
}

// Apple's GPU driver: the AGX bundle Metal loaded for this GPU (AGXMetalG17X.bundle etc.), version "362.5.1"
static const char *agx_name(void) {
    static char name[64]; static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSBundle *b = [NSBundle bundleForClass:[RN_OBJ(id<MTLDevice>, rn_gpu.mtl) class]];
        NSString *v = [b objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        snprintf(name, sizeof name, "AGX %s", v.length ? v.UTF8String : "?");
    });
    return name;
}
static uint32_t agx_version(void) {
    unsigned a = 0, b = 0, c = 0; sscanf(agx_name(), "AGX %u.%u.%u", &a, &b, &c);
    return VK_MAKE_VERSION(a, b, c);
}

static void fill_props(VkPhysicalDeviceProperties *p) {
    id<MTLDevice> d = RN_OBJ(id<MTLDevice>, rn_gpu.mtl);
    memset(p, 0, sizeof *p);
    p->apiVersion = VK_API_VERSION_1_0;
    p->driverVersion = agx_version();
    p->vendorID = 0x106B;   // Apple
    p->deviceID = 1;
    p->deviceType = VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU;
    snprintf(p->deviceName, sizeof p->deviceName, "%s", rn_gpu.name);
    memcpy(p->pipelineCacheUUID, "rn-metal-0000001", 16);
    VkPhysicalDeviceLimits *l = &p->limits;
    l->maxImageDimension1D = l->maxImageDimension2D = l->maxImageDimensionCube = 16384;
    l->maxImageDimension3D = 2048;
    l->maxImageArrayLayers = 2048;
    l->maxTexelBufferElements = 1u << 26;
    l->maxUniformBufferRange = 65536;
    l->maxStorageBufferRange = 1u << 30;
    l->maxPushConstantsSize = 256;
    l->maxMemoryAllocationCount = l->maxSamplerAllocationCount = 1u << 20;
    l->bufferImageGranularity = 1;
    l->maxBoundDescriptorSets = 8;
    l->maxPerStageDescriptorSamplers = 1024;
    l->maxPerStageDescriptorUniformBuffers = l->maxPerStageDescriptorStorageBuffers = l->maxPerStageDescriptorStorageImages = 64;
    l->maxPerStageDescriptorSampledImages = 1u << 20;   // argument buffers (tier 2)
    l->maxPerStageDescriptorInputAttachments = 8;
    l->maxPerStageResources = 1u << 20;
    l->maxDescriptorSetSamplers = 1024;
    l->maxDescriptorSetUniformBuffers = l->maxDescriptorSetStorageBuffers = l->maxDescriptorSetStorageImages = 128;
    l->maxDescriptorSetUniformBuffersDynamic = l->maxDescriptorSetStorageBuffersDynamic = 16;
    l->maxDescriptorSetSampledImages = 1u << 20;
    l->maxDescriptorSetInputAttachments = 8;
    l->maxVertexInputAttributes = l->maxVertexInputBindings = 31;
    l->maxVertexInputAttributeOffset = 2047; l->maxVertexInputBindingStride = 2048;
    l->maxVertexOutputComponents = l->maxFragmentInputComponents = 124;
    l->maxFragmentOutputAttachments = l->maxColorAttachments = 8;
    l->maxFragmentDualSrcAttachments = 1;
    l->maxFragmentCombinedOutputResources = 64;
    l->maxComputeSharedMemorySize = (uint32_t)d.maxThreadgroupMemoryLength;
    l->maxComputeWorkGroupCount[0] = l->maxComputeWorkGroupCount[1] = l->maxComputeWorkGroupCount[2] = 65535;
    l->maxComputeWorkGroupInvocations = 1024;
    l->maxComputeWorkGroupSize[0] = l->maxComputeWorkGroupSize[1] = 1024; l->maxComputeWorkGroupSize[2] = 64;
    l->subPixelPrecisionBits = l->subTexelPrecisionBits = l->mipmapPrecisionBits = 8;
    l->maxDrawIndexedIndexValue = UINT32_MAX;
    l->maxDrawIndirectCount = 1u << 30;
    l->maxSamplerLodBias = 16; l->maxSamplerAnisotropy = 16;
    l->maxViewports = 16;
    l->maxViewportDimensions[0] = l->maxViewportDimensions[1] = 16384;
    l->viewportBoundsRange[0] = -32768; l->viewportBoundsRange[1] = 32767;
    l->viewportSubPixelBits = 8;
    l->minMemoryMapAlignment = 64;
    l->minTexelBufferOffsetAlignment = l->minUniformBufferOffsetAlignment = l->minStorageBufferOffsetAlignment = 16;
    l->minTexelOffset = l->minTexelGatherOffset = -8; l->maxTexelOffset = l->maxTexelGatherOffset = 7;
    l->minInterpolationOffset = -0.5f; l->maxInterpolationOffset = 0.4375f; l->subPixelInterpolationOffsetBits = 4;
    l->maxFramebufferWidth = l->maxFramebufferHeight = 16384; l->maxFramebufferLayers = 2048;
    l->framebufferColorSampleCounts = l->framebufferDepthSampleCounts = l->framebufferStencilSampleCounts =
    l->framebufferNoAttachmentsSampleCounts = l->sampledImageColorSampleCounts = l->sampledImageIntegerSampleCounts =
    l->sampledImageDepthSampleCounts = l->sampledImageStencilSampleCounts = l->storageImageSampleCounts =
        VK_SAMPLE_COUNT_1_BIT | VK_SAMPLE_COUNT_2_BIT | VK_SAMPLE_COUNT_4_BIT;
    l->maxSampleMaskWords = 1;
    l->timestampComputeAndGraphics = VK_TRUE;
    l->timestampPeriod = 1.0f;   // the renderer writes GPU timestamps in nanoseconds
    l->maxClipDistances = l->maxCombinedClipAndCullDistances = 8;
    l->discreteQueuePriorities = 2;
    l->pointSizeRange[0] = 1; l->pointSizeRange[1] = 511; l->pointSizeGranularity = 1;
    l->lineWidthRange[0] = l->lineWidthRange[1] = 1;
    l->standardSampleLocations = VK_TRUE;
    l->optimalBufferCopyOffsetAlignment = l->optimalBufferCopyRowPitchAlignment = 16;
    l->nonCoherentAtomSize = 64;
}
// vkGetPhysicalDeviceProperties(physicalDevice, props)
void I_vulkan_1_dll_vkGetPhysicalDeviceProperties(CPU *c) { fill_props(PTR(A1)); }

static void fill_features(VkPhysicalDeviceFeatures *f) {
    memset(f, 0, sizeof *f);
    f->fullDrawIndexUint32 = f->imageCubeArray = f->independentBlend = f->sampleRateShading = f->dualSrcBlend = VK_TRUE;
    f->multiDrawIndirect = f->drawIndirectFirstInstance = f->depthClamp = f->depthBiasClamp = f->fillModeNonSolid = VK_TRUE;
    f->samplerAnisotropy = f->textureCompressionBC = f->occlusionQueryPrecise = VK_TRUE;
    f->vertexPipelineStoresAndAtomics = f->fragmentStoresAndAtomics = VK_TRUE;
    f->shaderImageGatherExtended = f->shaderStorageImageExtendedFormats = f->shaderStorageImageWriteWithoutFormat = VK_TRUE;
    f->shaderUniformBufferArrayDynamicIndexing = f->shaderSampledImageArrayDynamicIndexing = VK_TRUE;
    f->shaderStorageBufferArrayDynamicIndexing = f->shaderStorageImageArrayDynamicIndexing = VK_TRUE;
    f->shaderClipDistance = f->shaderInt64 = f->shaderInt16 = f->shaderResourceMinLod = VK_TRUE;
    f->variableMultisampleRate = f->inheritedQueries = VK_TRUE;
    // not offered: geometry / tessellation shaders, depth bounds, logic ops, wide lines, float64, cull distances,
    // pipeline statistics, sparse residency (until the engine's sparse use is understood)
}
// vkGetPhysicalDeviceFeatures(physicalDevice, VkPhysicalDeviceFeatures*): DOOM 2016 asks the Vulkan 1.0 way
void I_vulkan_1_dll_vkGetPhysicalDeviceFeatures(CPU *c) { fill_features(PTR(A1)); }

// vkGetPhysicalDeviceQueueFamilyProperties(physicalDevice, count, props): one family that does everything, with a
// queue each for the engine's graphics, async compute and transfer work (each an MTLCommandQueue)
void I_vulkan_1_dll_vkGetPhysicalDeviceQueueFamilyProperties(CPU *c) {
    uint32_t *count = PTR(A1);
    if (!A2) { *count = 1; return; }
    if (!*count) return;
    VkQueueFamilyProperties *q = PTR(A2);
    q->queueFlags = VK_QUEUE_GRAPHICS_BIT | VK_QUEUE_COMPUTE_BIT | VK_QUEUE_TRANSFER_BIT;
    q->queueCount = RN_QUEUES;
    q->timestampValidBits = 64;
    q->minImageTransferGranularity = (VkExtent3D){1, 1, 1};
    *count = 1;
}
// vkGetPhysicalDeviceMemoryProperties(physicalDevice, props)
void I_vulkan_1_dll_vkGetPhysicalDeviceMemoryProperties(CPU *c) {
    VkPhysicalDeviceMemoryProperties *m = PTR(A1);
    memset(m, 0, sizeof *m);
    m->memoryHeapCount = 1;
    m->memoryHeaps[0] = (VkMemoryHeap){rn_gpu.working_set, VK_MEMORY_HEAP_DEVICE_LOCAL_BIT};
    m->memoryTypeCount = RN_MEM_TYPES;
    m->memoryTypes[RN_MEM_PRIVATE] = (VkMemoryType){VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, 0};
    m->memoryTypes[RN_MEM_SHARED] = (VkMemoryType){VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT | VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
                                                   VK_MEMORY_PROPERTY_HOST_COHERENT_BIT, 0};
    m->memoryTypes[RN_MEM_CACHED] = (VkMemoryType){VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT |
                                                   VK_MEMORY_PROPERTY_HOST_CACHED_BIT, 0};
}
// vkGetPhysicalDeviceFormatProperties(physicalDevice, format, props)
void I_vulkan_1_dll_vkGetPhysicalDeviceFormatProperties(CPU *c) {
    VkFormat f = (VkFormat)(uint32_t)A1;
    VkFormatProperties *p = PTR(A2);
    p->linearTilingFeatures = rn_format_features(f, 0);
    p->optimalTilingFeatures = rn_format_features(f, 1);
    p->bufferFeatures = rn_buffer_format_features(f);
}

// ---------------- the window ----------------
extern uint64_t rt_last_surface_hwnd;          // rn_host.c: gamepad and scripted input go to this window
void *rt_window_metal_layer(uint64_t hwnd);    // framework window.c: the HWND's CAMetalLayer
// VkWin32SurfaceCreateInfoKHR (vulkan_win32.h needs windows.h): sType +0, pNext +8, flags +16, hinstance +24, hwnd +32
typedef struct { VkStructureType sType; const void *pNext; VkFlags flags; void *hinstance, *hwnd; } Win32SurfaceInfo;
// vkCreateWin32SurfaceKHR(instance, VkWin32SurfaceCreateInfoKHR*, alloc, *surface)
void I_vulkan_1_dll_vkCreateWin32SurfaceKHR(CPU *c) {
    const Win32SurfaceInfo *ci = PTR(A1);
    uint64_t hwnd = (uint64_t)(uintptr_t)ci->hwnd;
    void *layer = rt_window_metal_layer(hwnd);
    if (!layer) { RN_LOG("vkCreateWin32SurfaceKHR: no CAMetalLayer for HWND 0x%llx\n", (unsigned long long)hwnd); RET(VK_ERROR_INITIALIZATION_FAILED); return; }
    RnSurface *s = calloc(1, sizeof *s);
    s->hwnd = hwnd; s->layer = layer;
    ((__bridge CAMetalLayer *)layer).device = RN_OBJ(id<MTLDevice>, rn_gpu.mtl);
    rt_last_surface_hwnd = hwnd;
    *(uint64_t *)PTR(A3) = RN_TOKEN(s);
    RN_LOG("surface: HWND 0x%llx -> CAMetalLayer\n", (unsigned long long)hwnd);
    RET(VK_SUCCESS);
}
// vkGetPhysicalDeviceSurfaceSupportKHR(physicalDevice, family, surface, *supported)
void I_vulkan_1_dll_vkGetPhysicalDeviceSurfaceSupportKHR(CPU *c) { *(VkBool32 *)PTR(A3) = VK_TRUE; RET(VK_SUCCESS); }
int rt_window_client_size(uint64_t hwnd, int *cw, int *ch);   // framework window.c
// currentExtent is the window's client size in guest pixels, as on Windows. The layer's drawable size is only the
// swapchain's once one exists (rn_vk.m), so before that the engine's check of its own size against it failed
// (RenderSystem_Vulkan_PC.cpp(597), (598)).
static void surface_caps(const RnSurface *s, VkSurfaceCapabilitiesKHR *p) {
    CGSize sz = ((__bridge CAMetalLayer *)s->layer).drawableSize;
    int cw = 0, ch = 0;
    if (rt_window_client_size(s->hwnd, &cw, &ch) && cw > 0 && ch > 0) sz = CGSizeMake(cw, ch);
    memset(p, 0, sizeof *p);
    p->minImageCount = 2; p->maxImageCount = 3;
    p->currentExtent = (VkExtent2D){(uint32_t)sz.width, (uint32_t)sz.height};
    p->minImageExtent = (VkExtent2D){1, 1};
    p->maxImageExtent = (VkExtent2D){16384, 16384};
    p->maxImageArrayLayers = 1;
    p->supportedTransforms = p->currentTransform = VK_SURFACE_TRANSFORM_IDENTITY_BIT_KHR;
    p->supportedCompositeAlpha = VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR;
    p->supportedUsageFlags = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT |
                             VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_STORAGE_BIT;
}
// vkGetPhysicalDeviceSurfaceCapabilitiesKHR(physicalDevice, surface, *caps)
void I_vulkan_1_dll_vkGetPhysicalDeviceSurfaceCapabilitiesKHR(CPU *c) { surface_caps(PTR(A1), PTR(A2)); RET(VK_SUCCESS); }
// vkGetPhysicalDeviceSurfaceFormatsKHR(physicalDevice, surface, count, formats)
void I_vulkan_1_dll_vkGetPhysicalDeviceSurfaceFormatsKHR(CPU *c) {
    static const VkSurfaceFormatKHR fmts[] = {
        {VK_FORMAT_B8G8R8A8_UNORM, VK_COLOR_SPACE_SRGB_NONLINEAR_KHR}, {VK_FORMAT_B8G8R8A8_SRGB, VK_COLOR_SPACE_SRGB_NONLINEAR_KHR},
        {VK_FORMAT_A2B10G10R10_UNORM_PACK32, VK_COLOR_SPACE_SRGB_NONLINEAR_KHR},
    };
    uint32_t *count = PTR(A2), n = N(fmts);
    if (!A3) { *count = n; RET(VK_SUCCESS); return; }
    uint32_t k = *count < n ? *count : n;
    memcpy(PTR(A3), fmts, k * sizeof *fmts); *count = k;
    RET(k < n ? VK_INCOMPLETE : VK_SUCCESS);
}
// vkGetPhysicalDeviceSurfacePresentModesKHR(physicalDevice, surface, count, modes): vsync, no vsync, adaptive
void I_vulkan_1_dll_vkGetPhysicalDeviceSurfacePresentModesKHR(CPU *c) {
    static const VkPresentModeKHR modes[] = {VK_PRESENT_MODE_FIFO_KHR, VK_PRESENT_MODE_IMMEDIATE_KHR, VK_PRESENT_MODE_FIFO_RELAXED_KHR};
    uint32_t *count = PTR(A2), n = N(modes);
    if (!A3) { *count = n; RET(VK_SUCCESS); return; }
    uint32_t k = *count < n ? *count : n;
    memcpy(PTR(A3), modes, k * sizeof *modes); *count = k;
    RET(k < n ? VK_INCOMPLETE : VK_SUCCESS);
}

// ---------------- device and queues ----------------
// vkCreateDevice(physicalDevice, VkDeviceCreateInfo*, alloc, *device): one MTLCommandQueue per queue the engine asks for
void I_vulkan_1_dll_vkCreateDevice(CPU *c) {
    const VkDeviceCreateInfo *ci = PTR(A1);
    id<MTLDevice> d = RN_OBJ(id<MTLDevice>, rn_gpu.mtl);
    uint32_t nq = 0;
    for (uint32_t i = 0; i < ci->queueCreateInfoCount; i++) nq += ci->pQueueCreateInfos[i].queueCount;
    for (uint32_t i = 0; i < RN_QUEUES; i++) if (!rn_gpu.queues[i].mtl) {
        id<MTLCommandQueue> q = [d newCommandQueueWithMaxCommandBufferCount:256];
        q.label = [NSString stringWithFormat:@"engine queue %u", i];
        rn_gpu.queues[i].mtl = RN_RETAIN(q); rn_gpu.queues[i].index = i;
    }
    rn_mtl_init();
    RN_LOG("vkCreateDevice: %u queues, %u extensions\n", nq, ci->enabledExtensionCount);
    for (uint32_t i = 0; i < ci->enabledExtensionCount; i++) RN_LOG("  device extension %s\n", ci->ppEnabledExtensionNames[i]);
    rn_gpu.device_created = true;
    *(uint64_t *)PTR(A3) = RN_TOKEN(&rn_gpu);
    RET(VK_SUCCESS);
}
void I_vulkan_1_dll_vkDestroyDevice(CPU *c) { }
// vkGetDeviceQueue(device, family, index, *queue)
void I_vulkan_1_dll_vkGetDeviceQueue(CPU *c) {
    uint32_t i = (uint32_t)A2;
    *(uint64_t *)PTR(A3) = i < RN_QUEUES ? RN_TOKEN(&rn_gpu.queues[i]) : 0;
}

// ---------------- residency ----------------
// Every texture, heap and buffer the renderer allocates is in one residency set attached to the engine's queues, so a
// shader can reach any of them through an argument buffer (the engine's bindless texture table has tens of thousands)
// without a useResource per draw. Changes are committed once per command buffer opened (rn_resident_commit).
static id<MTLResidencySet> resident;
static pthread_mutex_t resident_mu = PTHREAD_MUTEX_INITIALIZER;
static bool resident_dirty;
static void resident_init(void) {
    if (resident) return;
    MTLResidencySetDescriptor *d = [MTLResidencySetDescriptor new];
    d.label = @"engine resources"; d.initialCapacity = 16384;
    NSError *err = nil;
    resident = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newResidencySetWithDescriptor:d error:&err];
    if (!resident) { RN_LOG("residency set: %s\n", err.localizedDescription.UTF8String); return; }
    for (int i = 0; i < RN_QUEUES; i++) if (rn_gpu.queues[i].mtl) [RN_OBJ(id<MTLCommandQueue>, rn_gpu.queues[i].mtl) addResidencySet:resident];
    rn_mtl_init();   // (the device's queues exist by now)
    rn_mtl_residency((__bridge void *)resident);
}
void rn_resident(void *allocation, bool add) {
    if (!allocation) return;
    pthread_mutex_lock(&resident_mu);
    resident_init();
    id<MTLAllocation> a = RN_OBJ(id<MTLAllocation>, allocation);
    if (add) [resident addAllocation:a]; else [resident removeAllocation:a];
    resident_dirty = true;
    pthread_mutex_unlock(&resident_mu);
}
void rn_resident_commit(void) {
    if (!resident_dirty) return;
    pthread_mutex_lock(&resident_mu);
    if (resident_dirty) { [resident commit]; resident_dirty = false; }
    pthread_mutex_unlock(&resident_mu);
}

