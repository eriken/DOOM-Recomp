// DOOM (2016)'s native Metal renderer: the game's Vulkan 1.0 calls implemented on Metal 3 / Metal 4. No Vulkan runs:
// each of the 97 Vulkan commands the exe names (rn_vk_names.h; imported, or loaded through vkGet*ProcAddr) leads
// either to a native here (rn_natives.h) or to a trap that logs the command and its call site (rn_trap.c).
//
// Natives read the engine's arguments in place: the engine was compiled against the Vulkan headers, and its structs
// have the same layout on arm64, so `const VkImageCreateInfo *ci = PTR(A1)` is the engine's own data. Every object the
// engine gets back (VkInstance, VkDevice, VkImage...) is a token: a host pointer to the renderer's object for it.
#pragma once
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>
#include <pthread.h>
#include <stdbool.h>
#include <string.h>
#include "rt.h"

// rn_trap.c: a call that no native handles. Logs the command and its call site once (RT_RN_STRICT=1: stop),
// returns 0 (VK_SUCCESS for commands that return a result).
void rn_trap(CPU *c, const char *command);
// guest-callable address of the entry for a command name (native if one exists, else its trap); 0 if the exe never
// names that command
uint64_t rn_entry(const char *command);

#define RN_LOG(...) rt_log("[rn] " __VA_ARGS__)
extern int rn_trace;   // RT_RN_TRACE=1: log every native call
#define RN_TRACE(...) do { if (rn_trace) rt_log("[rn] " __VA_ARGS__); } while (0)

// Metal objects held in C structs: retained void * (RN_RETAIN / RN_OBJ in .m files, RN_RELEASE anywhere)
#include <CoreFoundation/CoreFoundation.h>
#ifdef __OBJC__
#define RN_RETAIN(o) ((void *)CFBridgingRetain(o))
#define RN_OBJ(T, p) ((__bridge T)(p))
#endif
#define RN_RELEASE(p) do { if (p) { CFRelease(p); (p) = NULL; } } while (0)
#define RN_TOKEN(p) ((uint64_t)(uintptr_t)(p))

// ---- the GPU (rn_device.m) ----
// one Metal device; the engine's VkInstance, VkPhysicalDevice and VkDevice are tokens for this
#define RN_QUEUES 4   // the engine's graphics, async compute and transfer queues: one MTLCommandQueue each
typedef struct RnQueue { void *magic; void *mtl; uint32_t index; } RnQueue;   // magic: dispatchable objects' first word
typedef struct RnGpu {
    void *magic;
    void *mtl;                 // id<MTLDevice>
    char name[256];
    uint64_t working_set;      // recommendedMaxWorkingSetSize: the engine's "VRAM"
    RnQueue queues[RN_QUEUES];
    bool device_created;
} RnGpu;
extern RnGpu rn_gpu;
void rn_gpu_init(void);
// residency (rn_device.m): allocations shaders reach through argument buffers; committed when a command buffer opens
void rn_resident(void *allocation, bool add);   // a retained id<MTLAllocation>
void rn_resident_commit(void);

// the engine's window: its HWND and the CAMetalLayer the renderer presents to (rn_device.m)
typedef struct RnSurface { uint64_t hwnd; void *layer; } RnSurface;

// memory types offered to the engine (Apple GPUs: unified memory)
enum { RN_MEM_PRIVATE = 0, RN_MEM_SHARED = 1, RN_MEM_CACHED = 2, RN_MEM_TYPES = 3 };

// ---- formats (rn_format.m): the engine keeps VkFormat values in its images ----
uint32_t rn_mtl_format(VkFormat f);                           // MTLPixelFormat, 0 = none
VkFormatFeatureFlags rn_format_features(VkFormat f, int optimal);
VkFormatFeatureFlags rn_buffer_format_features(VkFormat f);
// rn_device.m: what the GPU's generation allows
bool rn_family(int n);     // of Apple family n or later (7: M1, 8: M2, 9: M3 and M4, 10: M5)
bool rn_lod_bias(void);    // samplers take a LOD bias (macOS 26 has the property, the M5 on has the feature)
