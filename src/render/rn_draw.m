// The argument ring: one shared buffer that descriptor sets, push constants and other per-draw bytes are written
// into as argument buffers (rn_vk.m) and Metal 4 bytes bindings (rn_mtl.m). Each thread allocates from a chunk of its
// own; a frame's allocations are fenced (rn_ring_mark) so the ring never overwrites what the GPU has yet to read.
#import <Metal/Metal.h>
#include <pthread.h>
#include "rn.h"
#include "rn_objects.h"
#include "rn_pipeline.h"
#include "rn_mtl.h"

// ---------------- argument buffer ring ----------------
// 64 MB: e1m1 peaks near 18 MB a frame on high settings. The whole ring counts as memory in use (it is resident), so
// it is no larger than a few frames; a frame that would lap one still in flight waits for it (ring_wait).
#define RING_SIZE (64u << 20)
static id<MTLBuffer> ring;
static uint64_t ring_gpu;   // its GPU address
static uint64_t ring_head;
// Overrun guard: every frame submit marks the ring head with its fence value (rn_ring_mark). Space before a mark is
// free again once that frame's fence signals; an allocation that would lap memory a frame still in flight may be
// reading waits for that frame instead of overwriting its argument buffers (which made effects explode under load).
typedef struct RingMark { void *event; uint64_t value, head; } RingMark;
#define NMARK 16
static RingMark marks[NMARK];
static uint32_t mark_first, mark_n;
static pthread_mutex_t mark_mu = PTHREAD_MUTEX_INITIALIZER;
static uint64_t ring_limit = RING_SIZE;   // (__atomic builtins)   // allocations may run up to this absolute head
static uint32_t ring_frame;               // (__atomic builtins)   // counts the marks: a thread's chunk is one frame's
void rn_ring_mark(void *event, uint64_t value) {
    pthread_mutex_lock(&mark_mu);
    if (mark_n == NMARK) { mark_first = (mark_first + 1) % NMARK; mark_n--; }   // oldest dropped: limit stays where it was
    marks[(mark_first + mark_n++) % NMARK] = (RingMark){event, value, __atomic_load_n(&ring_head, __ATOMIC_RELAXED)};
    __atomic_add_fetch(&ring_frame, 1, __ATOMIC_RELAXED);
    // usage per frame, for the log
    static uint64_t last, peak; static uint32_t frames;
    uint64_t h = marks[(mark_first + mark_n - 1) % NMARK].head, used = h - last; last = h;
    if (used > peak) peak = used;
    if (frames % 600 == 0) { extern void rn_mem_report(void); rn_mem_report(); }
    if (++frames % 600 == 0) { RN_LOG("argument ring: peak %.1f MB per frame (ring %u MB)\n", peak / 1048576.0, RING_SIZE >> 20); peak = 0; }
    pthread_mutex_unlock(&mark_mu);
}
static void ring_wait(uint64_t need) {   // until allocations up to absolute head `need` can't overwrite in-flight work
    pthread_mutex_lock(&mark_mu);
    while (need > __atomic_load_n(&ring_limit, __ATOMIC_RELAXED)) {
        if (!mark_n) {   // nothing submitted to wait for: one frame alone fills the ring
            static int said; if (said++ < 4) RN_LOG("argument ring: a single frame exceeds %u MB\n", RING_SIZE >> 20);
            break;
        }
        RingMark *m = &marks[mark_first];
        id<MTLSharedEvent> ev = RN_OBJ(id<MTLSharedEvent>, m->event);
        if (ev.signaledValue < m->value) {
            static _Atomic uint32_t waits; if (waits++ % 100 == 0) RN_LOG("argument ring: waiting for the GPU (%u times)\n", waits);
            if (![ev waitUntilSignaledValue:m->value timeoutMS:1000]) { RN_LOG("argument ring: GPU wait timed out\n"); break; }
        }
        __atomic_store_n(&ring_limit, m->head + RING_SIZE, __ATOMIC_RELAXED);
        mark_first = (mark_first + 1) % NMARK; mark_n--;
    }
    pthread_mutex_unlock(&mark_mu);
}
static uint64_t ring_alloc_shared(uint32_t size, uint8_t **cpu) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ring = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newBufferWithLength:RING_SIZE options:MTLResourceStorageModeShared |
                MTLResourceCPUCacheModeWriteCombined | MTLResourceHazardTrackingModeUntracked];
        ring.label = @"argument buffers";
        ring_gpu = ring.gpuAddress;
        rn_resident((__bridge void *)ring, true);
    });
    size = (size + 255) & ~255u;
    uint64_t at;
    for (;;) {
        uint64_t h = __atomic_load_n(&ring_head, __ATOMIC_RELAXED), o = h % RING_SIZE;
        uint64_t n = o + size > RING_SIZE ? h + (RING_SIZE - o) + size : h + size;
        if (n > __atomic_load_n(&ring_limit, __ATOMIC_RELAXED)) { ring_wait(n); if (n > __atomic_load_n(&ring_limit, __ATOMIC_RELAXED)) __atomic_store_n(&ring_limit, n, __ATOMIC_RELAXED); }
        if (__atomic_compare_exchange_n(&ring_head, &h, n, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) { at = (n - size) % RING_SIZE; break; }
    }
    *cpu = (uint8_t *)ring.contents + at;
    return at;
}
// Each thread carves its argument buffers out of its own chunk of the ring, so the draw threads don't all fight over
// ring_head (an atomic every draw). A chunk is dropped at the next frame mark: a thread that draws little would
// otherwise still be writing into its chunk after the ring has come round and handed that memory out again.
#define RING_CHUNK (256u << 10)
static uint64_t ring_alloc(uint32_t size, uint8_t **cpu) {
    static __thread uint64_t at, end; static __thread uint8_t *base; static __thread uint32_t frame;
    size = (size + 255) & ~255u;
    if (size > RING_CHUNK / 4) return ring_alloc_shared(size, cpu);
    uint32_t f = __atomic_load_n(&ring_frame, __ATOMIC_RELAXED);
    if (!base || at + size > end || frame != f) { at = ring_alloc_shared(RING_CHUNK, &base); end = at + RING_CHUNK; base -= at; frame = f; }
    *cpu = base + at;
    uint64_t r = at; at += size;
    return r;
}

// argument buffer memory from the ring (its GPU address), and the ring itself (rn_vk.m, rn_mtl.m)
uint64_t rn_ring_gpu(uint32_t size, uint8_t **cpu) { uint64_t at = ring_alloc(size, cpu); return ring.gpuAddress + at; }
void *rn_ring_buffer(void) { return (__bridge void *)ring; }
