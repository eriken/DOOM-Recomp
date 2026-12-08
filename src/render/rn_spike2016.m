// SPIKE (DOOM 2016): a stand-in swap chain at the Vulkan API level, so the engine gets past its swap chain setup and
// the trap log shows what it calls next. Nothing is presented: the images are plain textures and vkQueuePresentKHR
// only rotates them. DOOM Eternal's renderer replaces the engine's swap chain functions instead (rn_frame.m,
// rn_swap_*); the real port would find DOOM 2016's equivalents.
#import <Metal/Metal.h>
#include <stdlib.h>
#include <stdio.h>
#include "rn.h"
#include "rn_objects.h"

#define SPIKE_IMAGES 3
typedef struct SpikeSwap { RnImage *images[SPIKE_IMAGES]; uint32_t n, next; VkExtent2D extent; } SpikeSwap;

// vkCreateSwapchainKHR(device, VkSwapchainCreateInfoKHR*, alloc, *swapchain)
void I_vulkan_1_dll_vkCreateSwapchainKHR(CPU *c) {
    const VkSwapchainCreateInfoKHR *ci = PTR(A1);
    MTLPixelFormat pf = (MTLPixelFormat)rn_mtl_format(ci->imageFormat);
    if (!pf) pf = MTLPixelFormatBGRA8Unorm;
    SpikeSwap *s = calloc(1, sizeof *s);
    s->n = ci->minImageCount < 2 ? 2 : ci->minImageCount > SPIKE_IMAGES ? SPIKE_IMAGES : ci->minImageCount;
    s->extent = ci->imageExtent;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:ci->imageExtent.width
                                                                                height:ci->imageExtent.height mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    d.storageMode = MTLStorageModePrivate;
    for (uint32_t i = 0; i < s->n; i++) {
        RnImage *im = calloc(1, sizeof *im);
        im->ci = (VkImageCreateInfo){ .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D,
            .format = ci->imageFormat, .extent = { ci->imageExtent.width, ci->imageExtent.height, 1 }, .mipLevels = 1,
            .arrayLayers = 1, .samples = VK_SAMPLE_COUNT_1_BIT, .usage = ci->imageUsage };
        im->format = (uint32_t)pf;
        im->desc = RN_RETAIN(d);
        im->tex = RN_RETAIN([RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newTextureWithDescriptor:d]);
        im->uncounted = true;
        s->images[i] = im;
    }
    RN_LOG("spike swap chain: %u images %ux%u, format %d, present mode %d\n", s->n, ci->imageExtent.width,
           ci->imageExtent.height, ci->imageFormat, ci->presentMode);
    *(uint64_t *)PTR(A3) = RN_TOKEN(s);
    RET(VK_SUCCESS);
}
// vkDestroySwapchainKHR(device, swapchain, alloc): the images stay (the engine may still name them in a frame in flight)
void I_vulkan_1_dll_vkDestroySwapchainKHR(CPU *c) { }
// vkGetSwapchainImagesKHR(device, swapchain, *count, *images)
void I_vulkan_1_dll_vkGetSwapchainImagesKHR(CPU *c) {
    SpikeSwap *s = PTR(A1);
    uint32_t *count = PTR(A2);
    if (!A3) { *count = s->n; RET(VK_SUCCESS); return; }
    uint64_t *out = PTR(A3);
    uint32_t n = *count < s->n ? *count : s->n;
    for (uint32_t i = 0; i < n; i++) out[i] = RN_TOKEN(s->images[i]);
    *count = n;
    RET(n < s->n ? VK_INCOMPLETE : VK_SUCCESS);
}
// vkAcquireNextImageKHR(device, swapchain, timeout, semaphore, fence, *index)
void I_vulkan_1_dll_vkAcquireNextImageKHR(CPU *c) {
    SpikeSwap *s = PTR(A1);
    *(uint32_t *)PTR(AN(5)) = s->next;
    s->next = (s->next + 1) % s->n;
    RET(VK_SUCCESS);
}
// vkQueuePresentKHR(queue, VkPresentInfoKHR*): nothing to show yet
void I_vulkan_1_dll_vkQueuePresentKHR(CPU *c) {
    static uint64_t frames;
    if (++frames % 600 == 1) RN_LOG("spike present: frame %llu\n", (unsigned long long)frames);
    RET(VK_SUCCESS);
}

// ---- SPIKE: placeholder objects for shader modules, layouts, render passes, framebuffers and pipelines, so the
// engine's loading carries on. The shader modules keep their SPIR-V (counted; RT_RN_SPIKE_SPV=dir writes them out),
// the rest are empty tokens: nothing is drawn. ----
typedef struct SpikeObj { uint32_t kind; uint32_t size; void *data; } SpikeObj;
static _Atomic uint64_t spike_counts[8], spike_spv_bytes;
static uint64_t spike_obj(uint32_t kind, const void *data, uint32_t size) {
    SpikeObj *o = calloc(1, sizeof *o);
    o->kind = kind;
    if (data && size) { o->data = malloc(size); memcpy(o->data, data, size); o->size = size; }
    spike_counts[kind]++;
    return RN_TOKEN(o);
}
static void spike_report(void) {
    static _Atomic uint64_t calls;
    if (++calls % 500 != 0) return;
    RN_LOG("spike objects: %llu shader modules (%.1f MB SPIR-V), %llu pipeline layouts, %llu render passes, "
           "%llu framebuffers, %llu graphics pipelines, %llu compute pipelines\n",
           (unsigned long long)spike_counts[0], spike_spv_bytes / 1e6, (unsigned long long)spike_counts[1],
           (unsigned long long)spike_counts[2], (unsigned long long)spike_counts[3], (unsigned long long)spike_counts[4],
           (unsigned long long)spike_counts[5]);
}
// vkCreateShaderModule(device, VkShaderModuleCreateInfo*, alloc, *module)
void I_vulkan_1_dll_vkCreateShaderModule(CPU *c) {
    const VkShaderModuleCreateInfo *ci = PTR(A1);
    *(uint64_t *)PTR(A3) = spike_obj(0, ci->pCode, (uint32_t)ci->codeSize);
    spike_spv_bytes += ci->codeSize;
    const char *dir = getenv("RT_RN_SPIKE_SPV");
    if (dir) {
        char path[1024]; snprintf(path, sizeof path, "%s/%06llu.spv", dir, (unsigned long long)spike_counts[0]);
        FILE *f = fopen(path, "wb"); if (f) { fwrite(ci->pCode, 1, ci->codeSize, f); fclose(f); }
    }
    spike_report();
    RET(VK_SUCCESS);
}
// vkCreatePipelineLayout / vkCreateRenderPass / vkCreateFramebuffer(device, info, alloc, *out)
void I_vulkan_1_dll_vkCreatePipelineLayout(CPU *c) { *(uint64_t *)PTR(A3) = spike_obj(1, NULL, 0); RET(VK_SUCCESS); }
void I_vulkan_1_dll_vkCreateRenderPass(CPU *c) { *(uint64_t *)PTR(A3) = spike_obj(2, NULL, 0); RET(VK_SUCCESS); }
void I_vulkan_1_dll_vkCreateFramebuffer(CPU *c) { *(uint64_t *)PTR(A3) = spike_obj(3, NULL, 0); RET(VK_SUCCESS); }
// vkCreateGraphicsPipelines / vkCreateComputePipelines(device, cache, count, infos, alloc, *pipelines)
void I_vulkan_1_dll_vkCreateGraphicsPipelines(CPU *c) {
    uint64_t *out = PTR(AN(5));
    for (uint32_t i = 0; i < (uint32_t)A2; i++) out[i] = spike_obj(4, NULL, 0);
    spike_report();
    RET(VK_SUCCESS);
}
void I_vulkan_1_dll_vkCreateComputePipelines(CPU *c) {
    uint64_t *out = PTR(AN(5));
    for (uint32_t i = 0; i < (uint32_t)A2; i++) out[i] = spike_obj(5, NULL, 0);
    RET(VK_SUCCESS);
}
