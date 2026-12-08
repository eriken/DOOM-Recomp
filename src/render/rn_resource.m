// Memory, buffers, command pools / buffers (as objects), fences and semaphores.
//
// Memory (Apple GPUs: unified memory):
//   RN_MEM_SHARED / RN_MEM_CACHED   one shared MTLBuffer; vkMapMemory hands the engine its contents (guest pointers are
//                                   host pointers), so uploads are the engine's own memcpys, with nothing to flush
//   RN_MEM_PRIVATE                  a placement MTLHeap: buffers and images the engine binds at offsets in one allocation
//                                   are placed at those offsets, so the aliasing its transient targets rely on is real
// A VkBuffer is an MTLBuffer and an offset: the shared allocation's buffer (offset = bind offset), or a buffer placed in
// the heap (offset 0).
//
// Fences and semaphores are MTLSharedEvents. A submission signals value v on its command buffer; a fence is signaled
// when the event reaches the value of its last submission.
#import <Metal/Metal.h>
#include <stdatomic.h>
#include "rn.h"
#include "rn_objects.h"
#include "rn_mtl.h"

// ---------------- memory ----------------
static _Atomic uint64_t mem_total;
// memory, for the log (rn_mem_report): the engine's allocations by kind, what is placed in its heaps, our own textures
_Atomic int64_t rn_mem_heap, rn_mem_shared, rn_mem_placed_img, rn_mem_placed_buf, rn_mem_own_tex;
void rn_mem_report(void) {
    RN_LOG("memory: engine heaps %.0f MB (images placed in them %.0f MB, buffers %.0f MB), engine shared %.0f MB, "
           "textures of our own %.0f MB\n", rn_mem_heap / 1048576.0, rn_mem_placed_img / 1048576.0,
           rn_mem_placed_buf / 1048576.0, rn_mem_shared / 1048576.0, rn_mem_own_tex / 1048576.0);
}

// vkAllocateMemory(device, VkMemoryAllocateInfo*, alloc, *memory)
void I_vulkan_1_dll_vkAllocateMemory(CPU *c) {
    const VkMemoryAllocateInfo *ai = PTR(A1);
    id<MTLDevice> d = RN_OBJ(id<MTLDevice>, rn_gpu.mtl);
    RnMemory *m = calloc(1, sizeof *m);
    m->size = ai->allocationSize; m->type = ai->memoryTypeIndex;
    if (m->type == RN_MEM_PRIVATE) {
        MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
        hd.type = MTLHeapTypePlacement;
        hd.storageMode = MTLStorageModePrivate;
        hd.hazardTrackingMode = rn_untracked() ? MTLHazardTrackingModeUntracked : MTLHazardTrackingModeTracked;
        hd.size = ai->allocationSize;
        id<MTLHeap> h = [d newHeapWithDescriptor:hd];
        if (!h) { free(m); RN_LOG("vkAllocateMemory: no heap of %llu bytes\n", (unsigned long long)ai->allocationSize); RET(VK_ERROR_OUT_OF_DEVICE_MEMORY); return; }
        m->heap = RN_RETAIN(h);
        rn_resident(m->heap, true);
    } else {
        id<MTLBuffer> b = [d newBufferWithLength:ai->allocationSize
                                         options:MTLResourceStorageModeShared |
                                                 (m->type == RN_MEM_SHARED ? MTLResourceCPUCacheModeWriteCombined : 0) |
                                                 (rn_untracked() ? MTLResourceHazardTrackingModeUntracked : 0)];
        if (!b) { free(m); RN_LOG("vkAllocateMemory: no buffer of %llu bytes\n", (unsigned long long)ai->allocationSize); RET(VK_ERROR_OUT_OF_DEVICE_MEMORY); return; }
        m->buffer = RN_RETAIN(b); m->map = b.contents;
        rn_resident(m->buffer, true);
    }
    uint64_t t = mem_total += ai->allocationSize;
    if (m->heap) rn_mem_heap += ai->allocationSize; else rn_mem_shared += ai->allocationSize;
    RN_TRACE("vkAllocateMemory: type %u, %llu bytes (total %.1f MiB)\n", m->type, (unsigned long long)ai->allocationSize, t / 1048576.0);
    *(uint64_t *)PTR(A3) = RN_TOKEN(m);
    RET(VK_SUCCESS);
}
// vkFreeMemory(device, memory, alloc)
void I_vulkan_1_dll_vkFreeMemory(CPU *c) {
    RnMemory *m = PTR(A1);
    if (!m) return;
    mem_total -= m->size;
    if (m->heap) rn_mem_heap -= m->size; else rn_mem_shared -= m->size;
    if (rn_m4) { rn_defer_retire(m->buffer); rn_defer_retire(m->heap); }   // Metal 4 command buffers don't keep them alive
    else { rn_resident(m->buffer, false); rn_resident(m->heap, false); RN_RELEASE(m->buffer); RN_RELEASE(m->heap); }
    free(m);
}
// vkMapMemory(device, memory, offset, size, flags, **data)
void I_vulkan_1_dll_vkMapMemory(CPU *c) {
    RnMemory *m = PTR(A1);
    if (!m || !m->map) { RET(VK_ERROR_MEMORY_MAP_FAILED); return; }
    *(uint64_t *)PTR(AN(5)) = (uint64_t)(uintptr_t)m->map + A2;
    RET(VK_SUCCESS);
}
void I_vulkan_1_dll_vkUnmapMemory(CPU *c) { }

// ---------------- buffers ----------------
// vkCreateBuffer(device, VkBufferCreateInfo*, alloc, *buffer)
void I_vulkan_1_dll_vkCreateBuffer(CPU *c) {
    const VkBufferCreateInfo *ci = PTR(A1);
    RnBuffer *b = calloc(1, sizeof *b);
    b->size = ci->size; b->usage = ci->usage;
    *(uint64_t *)PTR(A3) = RN_TOKEN(b);
    RET(VK_SUCCESS);
}
// vkDestroyBuffer(device, buffer, alloc): a buffer placed in a heap is ours; the shared allocation's is the memory's
void I_vulkan_1_dll_vkDestroyBuffer(CPU *c) {
    RnBuffer *b = PTR(A1);
    if (!b) return;
    if (b->mem && b->mem->heap && b->mtl) { rn_mem_placed_buf -= b->size; rn_defer_release(b->mtl); }
    free(b);
}
// vkGetBufferMemoryRequirements(device, buffer, VkMemoryRequirements*): any memory type; 256-byte alignment covers
// constant, storage and texel buffer offsets on Apple GPUs
void I_vulkan_1_dll_vkGetBufferMemoryRequirements(CPU *c) {
    RnBuffer *b = PTR(A1);
    VkMemoryRequirements *r = PTR(A2);
    r->size = (b->size + 255) & ~255ull;
    r->alignment = 256;
    r->memoryTypeBits = (1u << RN_MEM_TYPES) - 1;
}
// vkBindBufferMemory(device, buffer, memory, offset)
void I_vulkan_1_dll_vkBindBufferMemory(CPU *c) {
    RnBuffer *b = PTR(A1); RnMemory *m = PTR(A2); VkDeviceSize off = A3;
    b->mem = m;
    if (m->heap) {
        id<MTLBuffer> mb = [RN_OBJ(id<MTLHeap>, m->heap) newBufferWithLength:b->size options:MTLResourceStorageModePrivate offset:off];
        if (!mb) { RN_LOG("vkBindBufferMemory: placing %llu bytes at %llu failed\n", (unsigned long long)b->size, (unsigned long long)off); RET(VK_ERROR_OUT_OF_DEVICE_MEMORY); return; }
        b->mtl = RN_RETAIN(mb); b->offset = 0; b->heap_off = off; rn_mem_placed_buf += b->size;
    } else {
        b->mtl = m->buffer; b->offset = off;   // borrowed: the memory owns it
    }
    RET(VK_SUCCESS);
}

// ---------------- command pools and buffers ----------------
// The engine allocates its command buffers once and re-records them; recording is rn_frame.m / rn_vk.m.
void I_vulkan_1_dll_vkCreateCommandPool(CPU *c) {
    const VkCommandPoolCreateInfo *ci = PTR(A1);
    RnCmdPool *p = calloc(1, sizeof *p); p->family = ci->queueFamilyIndex;
    *(uint64_t *)PTR(A3) = RN_TOKEN(p);
    RET(VK_SUCCESS);
}
void I_vulkan_1_dll_vkDestroyCommandPool(CPU *c) { free(PTR(A1)); }
// vkAllocateCommandBuffers(device, VkCommandBufferAllocateInfo*, VkCommandBuffer*)
void I_vulkan_1_dll_vkAllocateCommandBuffers(CPU *c) {
    const VkCommandBufferAllocateInfo *ai = PTR(A1);
    uint64_t *out = PTR(A2);
    for (uint32_t i = 0; i < ai->commandBufferCount; i++) {
        RnCmd *cb = calloc(1, sizeof *cb);
        cb->pool = (RnCmdPool *)(uintptr_t)ai->commandPool; cb->level = ai->level;
        out[i] = RN_TOKEN(cb);
    }
    RET(VK_SUCCESS);
}

// ---------------- fences and semaphores ----------------
static RnSync *sync_new(bool fence, bool signaled) {
    RnSync *s = calloc(1, sizeof *s);
    s->event = RN_RETAIN([RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newSharedEvent]);
    s->fence = fence;
    s->target = signaled ? 0 : UINT64_MAX;
    return s;
}
void I_vulkan_1_dll_vkCreateFence(CPU *c) {
    const VkFenceCreateInfo *ci = PTR(A1);
    *(uint64_t *)PTR(A3) = RN_TOKEN(sync_new(true, ci->flags & VK_FENCE_CREATE_SIGNALED_BIT));
    RET(VK_SUCCESS);
}
void I_vulkan_1_dll_vkCreateSemaphore(CPU *c) { *(uint64_t *)PTR(A3) = RN_TOKEN(sync_new(false, false)); RET(VK_SUCCESS); }
static void sync_free(RnSync *s) { if (s) { RN_RELEASE(s->event); free(s); } }
void I_vulkan_1_dll_vkDestroyFence(CPU *c) { sync_free(PTR(A1)); }
void I_vulkan_1_dll_vkDestroySemaphore(CPU *c) { sync_free(PTR(A1)); }

static bool fence_done(RnSync *f) {
    uint64_t t = f->target;
    if (t == UINT64_MAX) {
        // reset and never submitted: treated as signaled so the engine's frame loop runs on; logged once
        static int said;
        if (!said++) RN_LOG("fence waited on with no submission behind it: treated as signaled\n");
        return true;
    }
    return RN_OBJ(id<MTLSharedEvent>, f->event).signaledValue >= t;
}
// vkGetFenceStatus(device, fence)
void I_vulkan_1_dll_vkGetFenceStatus(CPU *c) { RET(fence_done(PTR(A1)) ? VK_SUCCESS : VK_NOT_READY); }
// vkResetFences(device, count, fences)
void I_vulkan_1_dll_vkResetFences(CPU *c) {
    const uint64_t *fs = PTR(A2);
    for (uint32_t i = 0; i < (uint32_t)A1; i++) ((RnSync *)(uintptr_t)fs[i])->target = UINT64_MAX;
    RET(VK_SUCCESS);
}
// vkWaitForFences(device, count, fences, waitAll, timeout ns)
void I_vulkan_1_dll_vkWaitForFences(CPU *c) {
    uint32_t n = (uint32_t)A1; const uint64_t *fs = PTR(A2); bool all = (uint32_t)A3; uint64_t timeout = AN(4);
    uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    for (;;) {
        uint32_t done = 0;
        for (uint32_t i = 0; i < n; i++) done += fence_done((RnSync *)(uintptr_t)fs[i]);
        if (all ? done == n : done > 0) {
            // debugging: how long the engine blocks on the GPU (per wait, logged every 600 waits)
            static _Atomic uint64_t w_ns, w_max, w_n, w_blocked;
            uint64_t d = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start;
            w_ns += d; if (d > 100000) w_blocked++;
            uint64_t m = w_max; while (d > m && !atomic_compare_exchange_weak(&w_max, &m, d)) {}
            if (++w_n % 600 == 0) {
                RN_LOG("vkWaitForFences: %.2f ms avg, %.1f max, %llu of 600 blocked\n", w_ns / 600 / 1e6, w_max / 1e6,
                       (unsigned long long)w_blocked);
                w_ns = 0; w_max = 0; w_blocked = 0;
            }
            RET(VK_SUCCESS); return;
        }
        uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (now - start >= timeout) { static _Atomic int bad; if (bad++ < 20 && timeout) RN_LOG("vkWaitForFences: TIMEOUT after %llu ns (n %u all %d)\n", (unsigned long long)timeout, n, all); RET(VK_TIMEOUT); return; }
        // block on the first unsignaled fence's event, in short slices so waitAll / timeouts stay exact
        for (uint32_t i = 0; i < n; i++) {
            RnSync *f = (RnSync *)(uintptr_t)fs[i];
            if (!fence_done(f)) {
                uint64_t left_ms = (timeout - (now - start)) / 1000000;
                [RN_OBJ(id<MTLSharedEvent>, f->event) waitUntilSignaledValue:f->target timeoutMS:left_ms < 2 ? left_ms : 2];
                break;
            }
        }
    }
}
