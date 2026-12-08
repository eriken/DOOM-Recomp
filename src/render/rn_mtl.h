// Metal 3 / Metal 4 (rn_mtl.m). Metal 4 when the GPU has it (MTLGPUFamilyMetal4), Metal 3 otherwise or with
// RT_RN_METAL3=1. The renderer records the same way on both; what differs goes through here:
//   command buffers   MTL3: from the queue, completion handlers. MTL4: long-lived buffers over pooled allocators,
//                     committed to the MTL4 queue, handlers run from the commit feedback.
//   encoders          MTL4 has render and compute encoders only: blits and acceleration structure work are on
//                     compute encoders.
//   bindings          MTL4 binds through argument tables (one per stage) by GPU address; bytes go through the argument
//                     ring; there is no useResource (everything is in the residency set).
// Hazard tracking is off on both (Metal 4 has none): encoders are ordered by the order fence (rn_debug.m) and the
// engine's barriers become memory barriers.
#pragma once
#import <Metal/Metal.h>
#include <stdbool.h>
#include <stdint.h>

extern bool rn_m4;
void rn_mtl_init(void);                // vkCreateDevice: decides, makes the Metal 4 queue
void *rn_mtl_queue4(void);             // id<MTL4CommandQueue> (Metal 4)
void rn_mtl_residency(void *set);      // a residency set for the Metal 4 queue

// command buffers: retained handles (MTL3: id<MTLCommandBuffer>; MTL4: an RnCB4 wrapping one)
void *rn_cb_new(void);
void rn_cb_done(void *cb, void (^h)(double gpu_start, double gpu_end, NSError *err));   // when it has run, in order added
void rn_cb_commit(void *cb);           // commits and releases the handle
void rn_cb_drop(void *cb);
extern void (*rn_cb_hook)(void *cb, bool committed);   // called as a command buffer is committed / dropped             // never committed: released
void rn_queue_signal(void *event, uint64_t value);   // once everything committed so far has run
void *rn_cb_mtl4(void *cb);            // the id<MTL4CommandBuffer> (Metal 4)
// encoders (+1). kind: RN_ENC_*. at: three argument tables (vertex, fragment, compute) bound to the encoder on Metal 4,
// made on first use (NULL: the calling thread's spare set, for encoders that open and end in one place)
void *rn_cb_encoder(void *cb, int kind, MTLRenderPassDescriptor *rp, void **at);
void **rn_spare_tables(void);
// bindings (stage: RN_VERT, RN_FRAG, RN_COMP)
// (objects are passed unretained: these run several times per draw, on every draw thread)
void rn_bind_buffer(void *enc, void **at, int stage, __unsafe_unretained id<MTLBuffer> b, uint64_t offset, uint32_t index);
void rn_bind_address(void *enc, void **at, int stage, uint64_t address, uint32_t index);   // Metal 4 only
void rn_bind_bytes(void *enc, void **at, int stage, const void *bytes, uint32_t length, uint32_t index);
void rn_bind_texture(void *enc, void **at, int stage, __unsafe_unretained id<MTLTexture> t, uint32_t index);
// a memory barrier inside a compute (or Metal 4 blit) encoder
void rn_enc_barrier(void *enc, int kind);
void rn_enc_after_queue(void *enc);   // Metal 4: after everything committed before (rn_mtl.m)
// an object the GPU may still use (Metal 4 command buffers don't retain): released some frames later
void rn_defer_release(void *obj);
// a resident allocation (+1) the GPU may still use: out of the residency set and released some frames later
void rn_defer_retire(void *obj);
