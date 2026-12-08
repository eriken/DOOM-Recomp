// The renderer's objects behind the engine's Vulkan handles (each handle is a pointer to one of these).
#pragma once
#include "rn.h"

typedef struct RnMemory {
    VkDeviceSize size;
    uint32_t type;
    void *buffer;   // shared types: id<MTLBuffer>
    void *heap;     // RN_MEM_PRIVATE: id<MTLHeap> (placement)
    void *map;      // shared types: [buffer contents]
} RnMemory;

typedef struct RnBuffer {
    VkDeviceSize size;
    VkBufferUsageFlags usage;
    RnMemory *mem;
    void *mtl;              // id<MTLBuffer>: placed in the heap (owned), or the shared allocation's (borrowed)
    VkDeviceSize offset;    // of the data within mtl
    void *gpu_of; uint64_t gpu;   // mtl's gpuAddress, cached for the draw path (recomputed when mtl changes)
    uint64_t heap_off;      // placed in its memory's heap: at this offset
} RnBuffer;

typedef struct RnImage {
    VkImageCreateInfo ci;   // the engine's create info (pNext and queue family list dropped)
    uint32_t format;        // MTLPixelFormat
    void *desc;             // MTLTextureDescriptor (for placing it at bind time)
    void *tex;              // id<MTLTexture>, once bound
    RnMemory *mem;
    VkDeviceSize offset, size, align;
    bool uncounted;         // shares a heap of ours with an image already counted (the memory report)
} RnImage;

typedef struct RnImageView {
    RnImage *image;
    VkImageViewCreateInfo ci;
    void *tex;              // id<MTLTexture>: a texture view, or the image's texture when the view is the whole image
    void *rid_of; uint64_t rid;   // tex's gpuResourceID, cached for the draw path (recomputed when tex changes)
} RnImageView;

// a view of the whole image as it is (rn_image_native.m)
uint64_t rn_view_whole(RnImage *im, uint32_t api_format);

typedef struct RnSampler { void *mtl; VkSamplerCreateInfo ci; void *rid_of; uint64_t rid; } RnSampler;   // mtl: id<MTLSamplerState>

typedef struct RnCmdPool { uint32_t family; } RnCmdPool;
// A VkCommandBuffer: the Metal command buffer it records into from vkBeginCommandBuffer until it is submitted
// (rn_frame.m, rn_vk.m), and the encoder open on it.
enum { RN_ENC_NONE, RN_ENC_RENDER, RN_ENC_COMPUTE, RN_ENC_BLIT };
typedef struct RnCmd {
    void *magic; RnCmdPool *pool; uint32_t level;
    void *mtl;          // id<MTLCommandBuffer> while open
    struct RnGpuSpan *span;   // where its execution falls on the GPU-busy clock (rn_frame.m; timestamps, rn_query.m)
    void *enc;          // id<MTLCommandEncoder>
    void *pend_rp;      // MTLRenderPassDescriptor of a render pass opened but not started yet (rn_pass.m: started at its
                        // first draw or clear, dropped if it ends with neither); enc_kind is RN_ENC_RENDER meanwhile
    int enc_kind;
    uint32_t rt_w, rt_h;   // the open render pass's size (scissors are clamped to it)
    uint32_t rt_color[8], rt_depth, rt_stencil, rt_samples;   // and its formats (MTLPixelFormat)
    // the render state last set on the open render encoder (rn_vk.m skips repeats); rs_valid 0: unknown
    struct { bool valid, ring; void *pipe, *dss; uint32_t raster, sref; int32_t vp[4], sc[4]; float bias[2]; } rs;
    // RT_RN_DUMP_FRAME (rn_debug.m): the open encoder's targets (unretained) and what it recorded
    void *dbg_tex[8]; void *dbg_depth; uint32_t dbg_draws, dbg_skipped; uint8_t dbg_clear;
    void *at[3];        // Metal 4: its encoders' argument tables (vertex, fragment, compute; rn_mtl.m)
    struct RnVk *vk;    // DOOM 2016: what the engine has bound and set on it, the Vulkan way (rn_vk.m)
    uint32_t occ;       // DOOM 2016: the active occlusion query's visibility result slot + 1, 0 none (rn_query.m)
} RnCmd;

typedef struct RnSync {
    void *event;                 // id<MTLSharedEvent>
    _Atomic uint64_t next;       // last value handed to a submission
    _Atomic uint64_t target;     // fences: signaled when event >= target (UINT64_MAX: reset, nothing submitted)
    bool fence;
} RnSync;

// ---- descriptors (rn_descriptor.m) ----
// A set layout keeps the engine's bindings; a set keeps what the engine wrote into each binding (resource objects),
// to be encoded into an argument buffer when a draw uses it.
typedef struct RnSetLayout {
    uint32_t nbind;
    VkDescriptorSetLayoutBinding *bind;   // sorted by binding number, pImmutableSamplers dropped
    uint32_t *first;                       // per binding: index of its first slot in RnSet.slot
    uint32_t nslot;                        // total descriptors (array elements)
    uint32_t variable_last;                // the last binding has a variable count (descriptor indexing)
    VkDescriptorSetLayoutCreateFlags flags;
} RnSetLayout;
typedef struct RnSlot {
    VkDescriptorType type;
    void *obj;               // RnImageView / RnBuffer / buffer view (by type)
    RnSampler *sampler;
    VkDeviceSize offset, range;
} RnSlot;
typedef struct RnSet {
    RnSetLayout *layout;
    struct RnPool *pool;
    uint32_t nslot;
    uint64_t version;        // bumped on every write: argument buffers are re-encoded when it changes
    RnSlot slot[];
} RnSet;

// end the open encoder (and, while RT_RN_DUMP_FRAME is capturing, snapshot its targets): rn_debug.m
void rn_enc_end(RnCmd *cmd);
void *rn_render_enc(RnCmd *cmd);   // rn_pass.m: the open render pass's encoder, started now if it was deferred (NULL: none)
void rn_query_encoder(RnCmd *cmd); // rn_query.m: a new render encoder carries on the open occlusion query
void rn_zero_texture(void *tex);
// The GPU-busy clock: the sum of every engine command buffer's execution time, so a timestamp pair measures the GPU
// work between them and not the idle gaps while the CPU was still recording (rn_frame.m, read by rn_query.m)
typedef struct RnGpuSpan { _Atomic uint64_t start, end; } RnGpuSpan;
static inline uint64_t rn_now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
void rn_ring_mark(void *event, uint64_t value);   // rn_draw.m: a frame submit, for the argument ring's overrun guard
void rn_order_begin(void *enc, int kind); void rn_order_end(void *enc, int kind);
// Hazard tracking (rn_debug.m): the engine's resources are untracked (RT_RN_TRACKED=1 brings Metal's tracking back).
// Encoders are ordered by the order fence; inside a compute encoder the engine's pipeline barriers become memory
// barriers (rn_cmd_barrier, rn_frame.m).
_Bool rn_untracked(void);
void rn_dbg_frame_presented(void);
_Bool rn_dbg_capturing(void);     // an RT_RN_DUMP_FRAME frame is being recorded (rn_debug.m)
void rn_dbg_present(void *cmdbuf, void *texture);   // snap-now: save presented frames (rn_debug.m)
// texel block of an MTLPixelFormat: width, height, bytes (rn_upload.m)
void rn_block_of(unsigned long mtl_format, uint32_t *bw, uint32_t *bh, uint32_t *bytes);

uint32_t rn_slot_of(const RnSetLayout *l, uint32_t binding, uint32_t element, uint32_t nslot);   // rn_descriptor.m
uint32_t rn_compare(VkCompareOp op);   // MTLCompareFunction (rn_image.m)
