// id Tech 7's draws on Metal (RE1 style: the engine's own draw body).
//
// The indexed draw body 141c2d9b0 works out everything a draw needs into its own frame and the context, then hands it
// to the API one call at a time; those calls (bind pipeline, sets, viewport, ... ) stay unwired, and the native at the
// body's final draw call (141c2e04a) reads the same engine state and issues the whole draw on the open render encoder:
//   pipeline        [rbp-0x68] (an RnPipeline, rn_pipeline.m)
//   sets            [rsp+0x50] array, [rsp+0x58] count: the program's descriptor sets in set order (RnSet)
//   vertex buffers  args+0x10, bindings [rbp-0x70] + i for i < [rbp-0x6c], offsets [rbp-0x30 + 8i]
//   index buffer    args+0x78 at offset (indirect [rbp-0x58] ? 0 : args+0x6c), 32-bit if esi
//   push constants  prog+0x26c0 dwords at [rbp-0x48]
//   viewport ctx+0x420 (x y w h), scissor ctx+0x410, state bits ctx+0x1b8 (bit 12 depth bias: ctx+0x1c8 constant,
//   ctx+0x1c4 slope; stencil reference bits 20..27)
//   index count     args+0x104
// Descriptor sets become tier-2 argument buffers per stage, laid out as the shader's manifest says (tools/shaders.py).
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

// the resources one draw references, made resident on the encoder once each
typedef struct Uses { id<MTLResource> __unsafe_unretained r[256]; uint32_t n; id<MTLResource> __unsafe_unretained w[64]; uint32_t nw; } Uses;
static void use(Uses *u, id<MTLResource> __unsafe_unretained r, bool write) {
    if (!r) return;
    if (write) { if (u->nw < 64) u->w[u->nw++] = r; return; }
    for (uint32_t i = u->n; i-- > 0 && i + 8 >= u->n;) if (u->r[i] == r) return;
    if (u->n < 256) u->r[u->n++] = r;
}

uint64_t rn_accel_rid(void *accel, void **mtl);   // rn_rt.m
static uint64_t buffer_address(const RnSlot *s, Uses *u, bool write) {
    if (s->type == VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_KHR) {   // an argument buffer holds its resource ID
        void *m = NULL; uint64_t rid = rn_accel_rid(s->obj, &m);
        if (u && m) use(u, (__bridge id<MTLResource>)m, false);
        return rid;
    }
    RnBuffer *b = s->obj;
    if (!b || !b->mtl) return 0;
    id<MTLBuffer> __unsafe_unretained m = (__bridge id<MTLBuffer>)b->mtl;
    if (b->gpu_of != b->mtl) { b->gpu = m.gpuAddress; b->gpu_of = b->mtl; }
    if (u) use(u, m, write);
    return b->gpu + b->offset + s->offset;
}
static uint64_t texture_id(const RnSlot *s, Uses *u, bool write) {
    RnImageView *v = s->obj;
    if (!v || !v->tex) return 0;
    id<MTLTexture> __unsafe_unretained t = (__bridge id<MTLTexture>)v->tex;
    if (v->rid_of != v->tex) { v->rid = t.gpuResourceID._impl; v->rid_of = v->tex; }
    if (u) use(u, t, write);
    return v->rid;
}
static uint64_t sampler_id(const RnSlot *s) {
    RnSampler *sm = s->sampler;
    if (!sm || !sm->mtl) return 0;
    if (sm->rid_of != sm->mtl) { sm->rid = ((__bridge id<MTLSamplerState>)sm->mtl).gpuResourceID._impl; sm->rid_of = sm->mtl; }
    return sm->rid;
}

// encode the fields of set s into an argument buffer (u: resources to declare on the encoder, NULL: resident only).
// Every field element is written (missing ones as 0), so the buffer needs no clearing first.
static void encode_set(uint8_t *cpu, const RnShaderInfo *si, uint32_t s, RnSet *set, Uses *u) {
    const RnSetLayout *l = set->layout;
    for (uint32_t f = 0; f < si->nfield; f++) {
        const RnField *fl = &si->field[f];
        if (fl->set != s) continue;
        uint64_t *out = (uint64_t *)(cpu + fl->offset);
        uint32_t base = rn_slot_of(l, fl->binding, 0, set->nslot), k = 0;
        if (base != UINT32_MAX) {
            uint32_t n = MIN(fl->count, set->nslot - base);   // as the per-element lookup bounded it
            const RnSlot *sl = &set->slot[base];
            switch (fl->kind) {
            case 'b': case 'B': for (; k < n; k++) out[k] = buffer_address(&sl[k], u, fl->kind == 'B'); break;
            case 's': for (; k < n; k++) out[k] = sampler_id(&sl[k]); break;
            default: for (; k < n; k++) out[k] = texture_id(&sl[k], u, fl->kind == 'w'); break;
            }
        }
        for (; k < fl->count; k++) out[k] = 0;
    }
}

// Large sets (the engine's bindless texture table: tens of thousands of textures) keep one argument buffer each,
// re-encoded when the set changes; their resources are reached through the residency set (rn_resident).
#define BIG_SET 4096
typedef struct BigSet { RnSet *set; uint64_t sig, version, used; void *buf; uint32_t size; } BigSet;
#define NBIG 512
static BigSet big[NBIG];
// bumped (under big_mu) whenever a cached buffer is retired: the per-thread caches drop what they hold, since a
// retired buffer is freed later and its memory can come back as another set's table
static uint64_t big_epoch, big_clock;
static pthread_mutex_t big_mu = PTHREAD_MUTEX_INITIALIZER;
static uint64_t set_sig(const RnShaderInfo *si, uint32_t s) {
    if (si->set_sig[s]) return si->set_sig[s];
    uint64_t h = 0xcbf29ce484222325ull ^ si->set_size[s];
    for (uint32_t f = 0; f < si->nfield; f++) if (si->field[f].set == s) {
        const RnField *fl = &si->field[f];
        uint64_t v = (uint64_t)fl->binding | (uint64_t)fl->kind << 16 | (uint64_t)fl->offset << 24 | (uint64_t)fl->count << 44;
        h = (h ^ v) * 0x100000001b3ull;
    }
    ((RnShaderInfo *)si)->set_sig[s] = h | 1;   // never 0
    return h | 1;
}
// A replaced big set's buffer is still named, by address, in command buffers that are recorded or in flight (draws,
// and every trace: its hit shaders' sets), and held unretained by draws on other threads until they bind it. It stays
// resident and alive until all of those have run (rn_defer_retire); releasing it after a fixed number of later
// replacements freed tables a recorded trace still pointed at whenever the bindless set changed (texture streaming).
static void *big_set_locked(const RnShaderInfo *si, uint32_t s, RnSet *set, uint64_t sig, uint64_t *version);
// Per-thread cache in front of the shared table: the same few bindless sets are bound draw after draw, so a draw
// finds its buffer without the lock while the set's version is unchanged (a buffer replaced meanwhile stays alive in
// the retire ring until long after any draw that looked it up has bound it).
static void *big_set(const RnShaderInfo *si, uint32_t s, RnSet *set) {
    uint64_t sig = set_sig(si, s), ver = __atomic_load_n(&set->version, __ATOMIC_ACQUIRE);
    uint64_t ep = __atomic_load_n(&big_epoch, __ATOMIC_ACQUIRE);
    static __thread struct { RnSet *set; uint64_t sig, version, epoch; void *buf; } tc[8];
    static __thread uint32_t next;
    for (int i = 0; i < 8; i++) if (tc[i].set == set && tc[i].sig == sig && tc[i].version == ver && tc[i].epoch == ep) return tc[i].buf;
    uint64_t v; void *b = big_set_locked(si, s, set, sig, &v);
    ep = __atomic_load_n(&big_epoch, __ATOMIC_ACQUIRE);
    tc[next % 8].set = set; tc[next % 8].sig = sig; tc[next % 8].version = v; tc[next % 8].epoch = ep; tc[next % 8].buf = b; next++;
    return b;
}
static void *big_set_locked(const RnShaderInfo *si, uint32_t s, RnSet *set, uint64_t sig, uint64_t *version) {
    pthread_mutex_lock(&big_mu);
    BigSet *e = NULL, *lru = &big[0];
    for (int i = 0; i < NBIG && !e; i++) {
        if (big[i].set == set && big[i].sig == sig) e = &big[i];
        else if (lru->set && (!big[i].set || big[i].used < lru->used)) lru = &big[i];
    }
    if (!e) {
        e = lru;
        if (e->buf) { rn_defer_retire(e->buf); e->buf = NULL; __atomic_add_fetch(&big_epoch, 1, __ATOMIC_RELEASE); }
        id<MTLBuffer> b = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newBufferWithLength:si->set_size[s] options:MTLResourceStorageModeShared |
                           MTLResourceCPUCacheModeWriteCombined | MTLResourceHazardTrackingModeUntracked];
        *e = (BigSet){set, sig, ~0ull, 0, RN_RETAIN(b), si->set_size[s]};
        rn_resident(e->buf, true);
    }
    if (e->version != set->version) {
        if (e->version != ~0ull) {
            // command buffers recorded or in flight read the old table: the new one is encoded into a fresh buffer
            rn_defer_retire(e->buf); e->buf = NULL; __atomic_add_fetch(&big_epoch, 1, __ATOMIC_RELEASE);
            e->buf = RN_RETAIN([RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newBufferWithLength:e->size options:MTLResourceStorageModeShared |
                                MTLResourceCPUCacheModeWriteCombined | MTLResourceHazardTrackingModeUntracked]);
            rn_resident(e->buf, true);
        }
        e->version = set->version;
        encode_set(RN_OBJ(id<MTLBuffer>, e->buf).contents, si, s, set, NULL);
    }
    e->used = ++big_clock;
    void *b = e->buf;
    *version = e->version;
    pthread_mutex_unlock(&big_mu);
    return b;
}

// a stage's argument buffers: each set it uses, encoded and bound at the shader's buffer index
// debugging: RT_RN_FIELDS=name1,name2 prints the mapped uniform buffers each listed pipeline reads (first frames only)
static void dbg_fields(const char *name, const RnShaderInfo *si, const char *stage, RnSet **sets, uint32_t nset) {
    static const char *list; static int init;
    if (!init) { list = getenv("RT_RN_FIELDS"); init = 1; }
    if (!list || !si || !rn_dbg_capturing()) return;
    size_t n = strlen(name); const char *f = strstr(list, name);
    if (!f || (f[n] && f[n] != ',')) return;
    static _Atomic int said; if (said++ > 200) return;
    for (uint32_t k = 0; k < si->nfield; k++) {
        const RnField *fl = &si->field[k];
        RnSet *set = fl->set < nset ? sets[fl->set] : NULL;
        if (!set || fl->count > 1 || fl->kind != 'b') continue;
        uint32_t slot = rn_slot_of(set->layout, fl->binding, 0, set->nslot);
        if (slot == UINT32_MAX) continue;
        RnBuffer *b = set->slot[slot].obj;
        const float *v = b && b->mem && b->mem->map ? (const float *)((uint8_t *)b->mem->map + b->offset + set->slot[slot].offset) : NULL;
        if (!v) continue;
        uint32_t nf = (uint32_t)MIN(set->slot[slot].range / 4, 192u);
        char line[4096]; int at = 0;
        for (uint32_t i = 0; i < nf && at < (int)sizeof line - 32; i++) at += snprintf(line + at, sizeof line - at, "%s%g", i % 4 ? " " : " | ", v[i]);
        RN_LOG("fields %s %s set %u binding %u:%s\n", name, stage, fl->set, fl->binding, line);
    }
}

static void bind_sets(id<MTLCommandEncoder> __unsafe_unretained e, void **tabs, const RnShaderInfo *si, int stage, RnSet **sets, uint32_t nset, Uses *u) {
    if (rn_m4) u = NULL;   // Metal 4: everything is resident, nothing to declare
    for (uint32_t s = 0; s < RN_SETS; s++) {
        if (si->set_index[s] < 0 || !si->set_size[s]) continue;
        RnSet *set = s < nset ? sets[s] : NULL;
        id<MTLBuffer> __unsafe_unretained buf; uint64_t at = 0;   // owned by the ring / big-set cache: no retain per draw
        if (set && si->set_size[s] > BIG_SET) buf = (__bridge id<MTLBuffer>)big_set(si, s, set);
        else {
            uint8_t *cpu; at = ring_alloc(si->set_size[s], &cpu);
            if (!si->set_gaps[s]) {   // fields the reflection couldn't map still take space: those bytes must read 0
                uint64_t covered = 0;
                for (uint32_t f = 0; f < si->nfield; f++) if (si->field[f].set == s) covered += 8ull * si->field[f].count;
                ((RnShaderInfo *)si)->set_gaps[s] = covered == si->set_size[s] ? 1 : 2;
            }
            if (!set || si->set_gaps[s] == 2) memset(cpu, 0, si->set_size[s]);
            if (set) encode_set(cpu, si, s, set, u);
            buf = ring;
        }
        if (rn_m4) rn_bind_address((__bridge void *)e, tabs, stage, (buf == ring ? ring_gpu : buf.gpuAddress) + at, (uint32_t)si->set_index[s]);
        else rn_bind_buffer((__bridge void *)e, tabs, stage, buf, at, (uint32_t)si->set_index[s]);
    }
}

// rn_rt.m: argument buffer memory (GPU address), and one shader's set encoded there for a trace (its resources declared
// on the compute encoder)
uint64_t rn_ring_gpu(uint32_t size, uint8_t **cpu) { uint64_t at = ring_alloc(size, cpu); return ring.gpuAddress + at; }
void *rn_ring_buffer(void) { return (__bridge void *)ring; }
uint64_t rn_rt_set(void *encp, const RnShaderInfo *si, uint32_t s, RnSet *set) {
    id<MTLComputeCommandEncoder> __unsafe_unretained e = (__bridge id<MTLComputeCommandEncoder>)encp;
    if (s >= RN_SETS || !si->set_size[s]) return 0;
    if (set && si->set_size[s] > BIG_SET) {
        id<MTLBuffer> __unsafe_unretained b = (__bridge id<MTLBuffer>)big_set(si, s, set);
        if (!rn_m4) [e useResource:b usage:MTLResourceUsageRead];
        return b.gpuAddress;
    }
    Uses u = {0}; uint8_t *cpu;
    uint64_t at = ring_alloc(si->set_size[s], &cpu);
    memset(cpu, 0, si->set_size[s]);
    if (set) encode_set(cpu, si, s, set, rn_m4 ? NULL : &u);
    if (u.n) [e useResources:u.r count:u.n usage:MTLResourceUsageRead];
    if (u.nw) [e useResources:u.w count:u.nw usage:MTLResourceUsageRead | MTLResourceUsageWrite];
    return ring.gpuAddress + at;
}

static struct { _Atomic uint64_t draws, no_enc, no_pipe; } st;

// one draw, as an engine draw body has worked it out (the bodies keep the same fields at different frame offsets)
typedef struct Draw {
    uint64_t ctx;
    RnPipeline *pipe;
    uint64_t args;          // the draw record: +0x04 vertex base offset, +0x10 vertex buffer, +0x6c index offset,
                            // +0x78 index buffer, +0x104 index count
    uint64_t vb_offsets;    // first..first+nvb-1 offsets (8 bytes each), already biased by +0x04
    int32_t first, nvb;
    bool indirect, index32;
    uint64_t push;          // prog+0x26c0 dwords
    uint64_t sets; uint32_t nset;
    RnBuffer *ib; uint64_t ib_off;        // set: the index buffer instead of the record's
    RnBuffer *ind; uint64_t ind_off;      // set: an indirect draw ({count, instances, first, vertex offset, first instance})
} Draw;

static void draw(const Draw *d) {
    uint64_t ctx = d->ctx, args = d->args;
    RnCmd *cmd = PTR(rd64(rd64(ctx + 0x118)));
    if (!cmd || cmd->enc_kind != RN_ENC_RENDER) {
        st.no_enc++;
        static _Atomic int said; if (said++ < 20) RN_LOG("draw skipped outside a pass: %s (cmd %p kind %d)\n", d->pipe ? d->pipe->name : "?", (void *)cmd, cmd ? cmd->enc_kind : -1);
        return;
    }
    RnPipeline *p = d->pipe;
    if (!p || !p->mtl) { st.no_pipe++; cmd->dbg_skipped++; return; }
    {   // debugging aid: ~/Library/Caches/DOOM-recomp-metal/skip holds "pipeline-name mode" (mode 0 all, 1 indirect only, 2 direct only)
        const char *skip = rn_dbg_skip_name(); int mode = rn_dbg_skip_mode();
        if (skip[0] && !strcmp(p->name, skip) && (mode == 0 || (mode == 1) == (d->ind != NULL))) { cmd->dbg_skipped++; return; }
    }
    uint32_t count = d->ind ? 1 : rd32(args + 0x104);
    RnBuffer *ib = d->ib ? d->ib : PTR(rd64(args + 0x78));
    if (!count || !ib || !ib->mtl || (d->ind && !d->ind->mtl)) { cmd->dbg_skipped++; return; }
    id<MTLRenderCommandEncoder> __unsafe_unretained e = RN_OBJ(id<MTLRenderCommandEncoder>, rn_render_enc(cmd));   // cmd holds it
    if (!e) { st.no_enc++; return; }
    @autoreleasepool {
        // render state, skipping what the previous draw on this encoder already set
        __typeof__(cmd->rs) *rs = &cmd->rs;
        bool all = !rs->valid; rs->valid = true;
        if (all) rs->ring = false;
        if (all || rs->pipe != p->mtl) { [e setRenderPipelineState:RN_OBJ(id<MTLRenderPipelineState>, p->mtl)]; rs->pipe = p->mtl; }
        // stencil masks: dynamic state, ctx+0x1b8 bits 28..35 (the engine's own SetStencilCompare/WriteMask calls)
        void *dss = rn_pipeline_dss(p, (uint32_t)(rd64(ctx + 0x1b8) >> 28));
        if (all || rs->dss != dss) { [e setDepthStencilState:RN_OBJ(id<MTLDepthStencilState>, dss)]; rs->dss = dss; }
        uint32_t raster = (uint32_t)p->cull | (uint32_t)p->ccw << 4 | (uint32_t)p->clip << 5 | (uint32_t)p->fill_lines << 6;
        if (all || rs->raster != raster) {
            [e setCullMode:(MTLCullMode)p->cull];
            [e setFrontFacingWinding:p->ccw ? MTLWindingCounterClockwise : MTLWindingClockwise];
            [e setDepthClipMode:p->clip ? MTLDepthClipModeClip : MTLDepthClipModeClamp];
            [e setTriangleFillMode:p->fill_lines ? MTLTriangleFillModeLines : MTLTriangleFillModeFill];
            rs->raster = raster;
        }
        // viewport and scissor
        int32_t vp[4] = {(int32_t)rd32(ctx + 0x420), (int32_t)rd32(ctx + 0x424), (int32_t)rd32(ctx + 0x428), (int32_t)rd32(ctx + 0x42c)};
        if (all || memcmp(rs->vp, vp, sizeof vp)) { [e setViewport:(MTLViewport){vp[0], vp[1], vp[2], vp[3], 0.0, 1.0}]; memcpy(rs->vp, vp, sizeof vp); }
        int32_t sx = MAX((int32_t)rd32(ctx + 0x410), 0), sy = MAX((int32_t)rd32(ctx + 0x414), 0);
        int32_t sw = (int32_t)rd32(ctx + 0x418), sh = (int32_t)rd32(ctx + 0x41c);
        sx = MIN(sx, (int32_t)cmd->rt_w); sy = MIN(sy, (int32_t)cmd->rt_h);
        sw = MAX(MIN(sw, (int32_t)cmd->rt_w - sx), 0); sh = MAX(MIN(sh, (int32_t)cmd->rt_h - sy), 0);
        if (!sw || !sh) { cmd->dbg_skipped++; return; }
        int32_t sc[4] = {sx, sy, sw, sh};
        if (all || memcmp(rs->sc, sc, sizeof sc)) {
            [e setScissorRect:(MTLScissorRect){(NSUInteger)sx, (NSUInteger)sy, (NSUInteger)sw, (NSUInteger)sh}]; memcpy(rs->sc, sc, sizeof sc);
        }
        uint32_t bits = rd32(ctx + 0x1b8);
        float bias[2] = {0, 0};
        if (p->depth_bias && (bits & 0x1000)) bias[0] = *(float *)PTR(ctx + 0x1c8), bias[1] = *(float *)PTR(ctx + 0x1c4);
        if (all || memcmp(rs->bias, bias, sizeof bias)) { [e setDepthBias:bias[0] slopeScale:bias[1] clamp:0]; memcpy(rs->bias, bias, sizeof bias); }
        uint32_t sref = (bits >> 20) & 0xff;
        if (all || rs->sref != sref) { [e setStencilReferenceValue:sref]; rs->sref = sref; }
        if (p->blend_const) [e setBlendColorRed:p->blend[0] green:p->blend[1] blue:p->blend[2] alpha:p->blend[3]];
        // vertex buffers
        RnBuffer *vb = PTR(rd64(args + 0x10));
        if (vb && vb->mtl) {
            id<MTLBuffer> __unsafe_unretained vbm = (__bridge id<MTLBuffer>)vb->mtl;
            if (rn_m4 && vb->gpu_of != vb->mtl) { vb->gpu = vbm.gpuAddress; vb->gpu_of = vb->mtl; }   // cached, as for descriptors
            for (int32_t i = 0; i < d->nvb && d->first + i < 16; i++) {
                uint64_t off = vb->offset + rd64(d->vb_offsets + 8ull * i);
                if (rn_m4) rn_bind_address((__bridge void *)e, cmd->at, RN_VERT, vb->gpu + off, RN_VB_INDEX(d->first + i));
                else [e setVertexBuffer:vbm offset:off atIndex:RN_VB_INDEX(d->first + i)];
            }
        }
        // descriptor sets
        Uses u = {0};
        RnSet *sets[RN_SETS] = {0};
        uint32_t nset = MIN(d->nset, (uint32_t)RN_SETS);
        for (uint32_t i = 0; i < nset; i++) sets[i] = PTR(rd64(d->sets + 8ull * i));
        dbg_fields(p->name, p->stage[RN_VERT], "vert", sets, nset);
        if (p->stage[RN_VERT]) bind_sets(e, cmd->at, p->stage[RN_VERT], RN_VERT, sets, nset, &u);
        if (p->stage[RN_FRAG]) bind_sets(e, cmd->at, p->stage[RN_FRAG], RN_FRAG, sets, nset, &u);
        if (u.n) [e useResources:u.r count:u.n usage:MTLResourceUsageRead stages:MTLRenderStageVertex | MTLRenderStageFragment];
        if (u.nw) [e useResources:u.w count:u.nw usage:MTLResourceUsageRead | MTLResourceUsageWrite stages:MTLRenderStageVertex | MTLRenderStageFragment];
        if (!rs->ring && !rn_m4) { [e useResource:ring usage:MTLResourceUsageRead stages:MTLRenderStageVertex | MTLRenderStageFragment]; rs->ring = true; }
        // push constants (the struct can be larger than what the engine pushes: the rest reads zero)
        uint32_t npush = MIN((uint32_t)rd32(rd64(ctx + 0x2e0) + 0x26c0), 64u);
        uint32_t push[64] = {0};
        if (npush) memcpy(push, PTR(d->push), 4ull * npush);
        uint64_t push_at = 0;   // Metal 4: one copy in the ring for both stages
        for (int k = RN_VERT; k <= RN_FRAG; k++) {
            const RnShaderInfo *si = p->stage[k];
            if (!si || si->push_index < 0) continue;
            if (rn_m4) {
                if (!push_at) { uint8_t *cpu; push_at = ring_gpu + ring_alloc(sizeof push, &cpu); memcpy(cpu, push, sizeof push); }
                rn_bind_address((__bridge void *)e, cmd->at, k, push_at, (uint32_t)si->push_index);
            } else if (k == RN_VERT) [e setVertexBytes:push length:sizeof push atIndex:si->push_index];
            else [e setFragmentBytes:push length:sizeof push atIndex:si->push_index];
        }
        if (rn_dbg_capturing()) {
            char vbs[160] = ""; int at = 0;
            for (int32_t i = 0; i < d->nvb && i < 6; i++)
                at += snprintf(vbs + at, sizeof vbs - at, " vb%d+0x%llx", d->first + i, (unsigned long long)rd64(d->vb_offsets + 8ull * i));
            RN_LOG("dump:   draw %s prim %d count %u%s ib %p+0x%llx idx%d vb %p len %llu%s base4 0x%x push %u\n", p->name, p->prim,
                   d->ind ? 0 : rd32(args + 0x104), d->ind ? " (indirect)" : "", (void *)ib, (unsigned long long)(d->ib ? d->ib_off : d->indirect ? 0 : (uint64_t)(int64_t)(int32_t)rd32(args + 0x6c)),
                   d->index32 ? 32 : 16, (void *)vb, vb ? (unsigned long long)vb->size : 0ull, vbs, rd32(args + 4), npush);
        }
        if (rn_dbg_capturing() && strstr(p->name, "gui")) {   // debugging the UI: every texture / buffer its stages bind
            if (nset > 3 && sets[2] && sets[3]) {   // guiblend: the bindless index in set 2's buffer (+80), and that texture
                RnSet *s2 = sets[2]; uint32_t sl2 = rn_slot_of(s2->layout, 0, 0, s2->nslot);
                RnBuffer *b = sl2 != UINT32_MAX ? s2->slot[sl2].obj : NULL;
                const uint8_t *m = b && b->mem && b->mem->map ? (const uint8_t *)b->mem->map + b->offset + s2->slot[sl2].offset : NULL;
                if (m) {
                    const float *fv = (const float *)m; uint32_t idx = *(const uint32_t *)(m + 80);
                    uint32_t sl3 = rn_slot_of(sets[3]->layout, 0, idx, sets[3]->nslot);
                    RnImageView *v = sl3 != UINT32_MAX ? sets[3]->slot[sl3].obj : NULL; id<MTLTexture> __unsafe_unretained t = v ? (__bridge id<MTLTexture>)v->tex : nil;
                    RN_LOG("dump:     gui: m0 %g %g %g %g m1 %g %g %g %g texture %u -> slot %u view %p tex %p %lux%lu fmt %lu\n", fv[0], fv[1], fv[2], fv[3], fv[4], fv[5], fv[6], fv[7],
                           idx, sl3, (void *)v, (__bridge void *)t, (unsigned long)t.width, (unsigned long)t.height, (unsigned long)t.pixelFormat);
                } else RN_LOG("dump:     gui: set 2 buffer not mapped\n");
            }
            for (int k = 0; k < 2; k++) {
                const RnShaderInfo *si = p->stage[k ? RN_FRAG : RN_VERT];
                if (si) RN_LOG("dump:     %s shader %016llx, %u fields\n", k ? "frag" : "vert", (unsigned long long)si->hash, si->nfield);
                for (uint32_t f = 0; si && f < si->nfield; f++) {
                    const RnField *fl = &si->field[f];
                    RnSet *set = fl->set < nset ? sets[fl->set] : NULL;
                    uint32_t slot = set ? rn_slot_of(set->layout, fl->binding, 0, set->nslot) : UINT32_MAX;
                    const RnSlot *sl = slot != UINT32_MAX ? &set->slot[slot] : NULL;
                    if (fl->kind == 't' || fl->kind == 'w') {
                        RnImageView *v = sl ? sl->obj : NULL; id<MTLTexture> __unsafe_unretained t = v ? (__bridge id<MTLTexture>)v->tex : nil;
                        RN_LOG("dump:     %s %c set %u binding %u count %u: tex %p %lux%lu fmt %lu type %lu vkfmt %d\n", k ? "frag" : "vert", fl->kind, fl->set, fl->binding, fl->count,
                               (__bridge void *)t, (unsigned long)t.width, (unsigned long)t.height, (unsigned long)t.pixelFormat, (unsigned long)t.textureType, v ? (int)v->ci.format : -1);
                    } else if (fl->kind == 'b' || fl->kind == 'B') {
                        RnBuffer *b = sl ? sl->obj : NULL;
                        RN_LOG("dump:     %s %c set %u binding %u: buf %p off 0x%llx range 0x%llx\n", k ? "frag" : "vert", fl->kind, fl->set, fl->binding, (void *)b,
                               sl ? (unsigned long long)sl->offset : 0, sl ? (unsigned long long)sl->range : 0);
                    } else RN_LOG("dump:     %s %c set %u binding %u\n", k ? "frag" : "vert", fl->kind, fl->set, fl->binding);
                }
            }
        }
        if (rn_dbg_capturing() && strstr(p->name, "geomcache")) {
            static _Atomic int said;
            if (said++ < 4) {
                uint32_t push0[4] = {0}; memcpy(push0, PTR(d->push), 4ull * MIN(npush, 4u));
                RN_LOG("dump:     push %u %u %u, %u sets\n", push0[0], push0[1], push0[2], nset);
                const RnShaderInfo *si = p->stage[RN_VERT];
                for (uint32_t f = 0; si && f < si->nfield; f++) {
                    const RnField *fl = &si->field[f];
                    RnSet *set = fl->set < nset ? sets[fl->set] : NULL;
                    uint32_t slot = set ? rn_slot_of(set->layout, fl->binding, 0, set->nslot) : UINT32_MAX;
                    const RnSlot *sl = slot != UINT32_MAX ? &set->slot[slot] : NULL;
                    RnBuffer *b = sl && (fl->kind == 'b' || fl->kind == 'B') ? sl->obj : NULL;
                    RN_LOG("dump:     set %u binding %u kind %c count %u: type %d obj %p off 0x%llx range 0x%llx buf size 0x%llx boff 0x%llx usage 0x%x\n",
                           fl->set, fl->binding, fl->kind, fl->count, sl ? (int)sl->type : -1, sl ? sl->obj : NULL,
                           sl ? (unsigned long long)sl->offset : 0, sl ? (unsigned long long)sl->range : 0,
                           b ? (unsigned long long)b->size : 0, b ? (unsigned long long)b->offset : 0, b ? b->usage : 0);
                }
            }
        }
        // the draw
        uint64_t ioff = d->ib ? d->ib_off : d->indirect ? 0 : (uint64_t)(int64_t)(int32_t)rd32(args + 0x6c);
        MTLIndexType it = d->index32 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16;
        id<MTLBuffer> __unsafe_unretained ibm = RN_OBJ(id<MTLBuffer>, ib->mtl);
        if (rn_m4) {
            uint64_t start = ib->offset + ioff, len = ibm.length > start ? ibm.length - start : 0;
            id<MTL4RenderCommandEncoder> __unsafe_unretained e4 = (__bridge id<MTL4RenderCommandEncoder>)(__bridge void *)e;
            if (d->ind)
                [e4 drawIndexedPrimitives:(MTLPrimitiveType)p->prim indexType:it indexBuffer:ibm.gpuAddress + start indexBufferLength:len
                           indirectBuffer:RN_OBJ(id<MTLBuffer>, d->ind->mtl).gpuAddress + d->ind->offset + d->ind_off];
            else
                [e4 drawIndexedPrimitives:(MTLPrimitiveType)p->prim indexCount:count indexType:it indexBuffer:ibm.gpuAddress + start indexBufferLength:len];
        } else if (d->ind) {
            id<MTLBuffer> __unsafe_unretained ib2 = RN_OBJ(id<MTLBuffer>, d->ind->mtl);
            [e useResource:ib2 usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
            [e drawIndexedPrimitives:(MTLPrimitiveType)p->prim indexType:it indexBuffer:ibm
                   indexBufferOffset:ib->offset + ioff indirectBuffer:ib2 indirectBufferOffset:d->ind->offset + d->ind_off];
        } else
            [e drawIndexedPrimitives:(MTLPrimitiveType)p->prim indexCount:count indexType:it
                         indexBuffer:ibm indexBufferOffset:ib->offset + ioff];
    }
    cmd->dbg_draws++;
    rn_prof_name(cmd, p->name);
    if (++st.draws % (rn_trace ? 5000 : 200000) == 0)
        RN_LOG("draws: %llu (skipped: %llu outside a pass, %llu without a pipeline)\n", st.draws, st.no_enc, st.no_pipe);
}

// the indexed draw body 141c2d9b0, at its draw call (141c2e04a): ctx (rbx), args (r12), frame (rbp, rsp), index type (esi).
// Pipeline [rbp-0x68], vertex buffers first [rbp-0x70] count [rbp-0x6c] offsets [rbp-0x30], indirect [rbp-0x58],
// push values [rbp-0x48], sets [rsp+0x50] / [rsp+0x58].
void rn_draw_indexed(uint64_t ctx, uint64_t args, uint64_t rbp, uint64_t rsp, uint64_t index32) {
    Draw d = {ctx, PTR(rd64(rbp - 0x68)), args, rbp - 0x30, (int32_t)rd32(rbp - 0x70), (int32_t)rd32(rbp - 0x6c),
              rd64(rbp - 0x58) != 0, index32 != 0, rbp - 0x48, rd64(rsp + 0x50), rd32(rsp + 0x58)};
    draw(&d);
}

// the multi-draw body 141c2c470 (draws with the bound pipeline ctx+0x128), at its draw call (141c2cb0d), once per
// record: ctx (rbx), record+0x10 (rsi; records are 0x188 bytes), frame (rbp, rsp). Vertex buffers first [rbp-0x70]
// count [rbp-0x68] offsets [rbp-0x10], indirect [rbp-0x50], index type [rsp+0x44], push values [rbp-0x30],
// sets [rsp+0x50] / [rsp+0x58].
void rn_draw_indexed_multi(uint64_t ctx, uint64_t rec10, uint64_t rbp, uint64_t rsp) {
    Draw d = {ctx, PTR(rd64(ctx + 0x128)), rec10 - 0x10, rbp - 0x10, (int32_t)rd32(rbp - 0x70), (int32_t)rd32(rbp - 0x68),
              rd64(rbp - 0x50) != 0, rd32(rsp + 0x44) != 0, rbp - 0x30, rd64(rsp + 0x50), rd32(rsp + 0x58)};
    draw(&d);
}

// the indirect draw body 141c2cbc0, at its DrawIndexedIndirect call (141c2d263): ctx (rbx), args (r12), frame (rbp,
// rsp). Pipeline [rbp-0x68], sets [rsp+0x40] / [rsp+0x48], vertex buffers first [rbp-0x80] count [rbp-0x7c] offsets
// [rbp-0x30], index type [rbp-0x70], push values [rbp-0x48]; the draw arguments' holder [rbp-0x50] (+0x04 offset,
// +0x10 buffer) plus [rbp+0x148]; an index buffer holder [rbp-0x78] (+0x10 buffer) replaces the record's if set.
void rn_draw_indexed_indirect(uint64_t ctx, uint64_t args, uint64_t rbp, uint64_t rsp) {
    uint64_t argh = rd64(rbp - 0x50), ibh = rd64(rbp - 0x78);
    Draw d = {ctx, PTR(rd64(rbp - 0x68)), args, rbp - 0x30, (int32_t)rd32(rbp - 0x80), (int32_t)rd32(rbp - 0x7c),
              ibh != 0, rd32(rbp - 0x70) != 0, rbp - 0x48, rd64(rsp + 0x40), rd32(rsp + 0x48),
              ibh ? PTR(rd64(ibh + 0x10)) : NULL, 0,
              argh ? PTR(rd64(argh + 0x10)) : NULL, argh ? (uint64_t)(int64_t)(int32_t)(rd32(argh + 4) + rd32(rbp + 0x148)) : 0};
    if (!d.ind) return;
    draw(&d);
}

// ---------------- compute ----------------
// the dispatch body 141c30d00, at its dispatch calls (141c310a1 indirect, 141c310b4): ctx (rdi), pipeline (r12),
// frame (rbp). Sets [rbp-0x61] / [rbp-0x59], push values [rbp-0x29] (prog = ctx+0x120, prog+0x26c0 dwords), groups
// r15d / [rbp-0x31] / [rbp+0x67]; indirect: holder r13 (+0x04 offset, +0x10 buffer) plus [rbp+0x77]. The engine has
// ended any render pass (141c30d73) before it gets here.
static struct { _Atomic uint64_t n, skipped; } cs;
void rn_dispatch(uint64_t ctx, uint64_t pipe, uint64_t rbp, uint32_t gx, uint64_t holder) {
    RnCmd *cmd = PTR(rd64(rd64(ctx + 0x118)));
    RnPipeline *p = PTR(pipe);
    if (!cmd || !cmd->mtl || !p || !p->compute || !p->mtl) {
        cs.skipped++;
        static _Atomic int said; if (said++ < 20) RN_LOG("dispatch skipped: %s (cmd %p mtl %p pipe %p)\n", p ? p->name : "?", (void *)cmd, cmd ? cmd->mtl : NULL, (void *)p);
        return;
    }
    if (rn_dbg_skip_name()[0] && !strcmp(p->name, rn_dbg_skip_name())) return;   // debugging aid (see draw)
    @autoreleasepool {
        if ((cmd->enc || cmd->pend_rp) && cmd->enc_kind != RN_ENC_COMPUTE) {
            rn_enc_end(cmd);
        }
        if (cmd->enc && rn_prof_on() && cmd->prof >= 0 && !rn_prof_same(cmd, p->name)) rn_enc_end(cmd);   // profiling: one encoder per compute pipeline
        if (!cmd->enc) {
            id<MTLComputeCommandEncoder> ce = (__bridge_transfer id<MTLComputeCommandEncoder>)rn_prof_compute_encoder(cmd);
            cmd->enc = RN_RETAIN(ce); cmd->enc_kind = RN_ENC_COMPUTE;
            rn_order_begin(cmd->enc, RN_ENC_COMPUTE);
            cmd->dbg_ctx = ctx; cmd->dbg_draws = cmd->dbg_skipped = 0; memset(cmd->dbg_tex, 0, sizeof cmd->dbg_tex); cmd->dbg_depth = NULL;
        }
        id<MTLComputeCommandEncoder> e = RN_OBJ(id<MTLComputeCommandEncoder>, cmd->enc);
        const RnShaderInfo *si = p->stage[RN_COMP];
        [e setComputePipelineState:RN_OBJ(id<MTLComputePipelineState>, p->mtl)];
        Uses u = {0};
        RnSet *sets[RN_SETS] = {0};
        uint32_t nset = MIN(rd32(rbp - 0x59), (uint32_t)RN_SETS);
        uint64_t list = rd64(rbp - 0x61);
        for (uint32_t i = 0; i < nset; i++) sets[i] = PTR(rd64(list + 8ull * i));
        dbg_fields(p->name, si, "comp", sets, nset);
        bind_sets(e, cmd->at, si, RN_COMP, sets, nset, &u);
        if (rn_dbg_capturing() && u.nw) RN_LOG("dump:   dispatch %s cmd %p writes %u resources\n", p->name, (void *)cmd, u.nw);
        if (rn_dbg_capturing()) {   // debugging: every compute's written textures
            for (uint32_t f = 0; f < si->nfield; f++) {
                const RnField *fl = &si->field[f];
                RnSet *set = fl->set < nset ? sets[fl->set] : NULL;
                if (!set || fl->count > 1 || fl->kind != 'w') continue;
                uint32_t slot = rn_slot_of(set->layout, fl->binding, 0, set->nslot);
                if (slot == UINT32_MAX) continue;
                RnImageView *v = set->slot[slot].obj; id<MTLTexture> __unsafe_unretained t = v ? RN_OBJ(id<MTLTexture>, v->tex) : nil;
                RN_LOG("dump:     W %s writes tex %p %lux%lu fmt %lu\n", p->name, (__bridge void *)t, (unsigned long)t.width, (unsigned long)t.height, (unsigned long)t.pixelFormat);
                extern void rn_dbg_compute_wrote(RnCmd *, void *); if (t) rn_dbg_compute_wrote(cmd, (__bridge void *)t);
            }
        }
        if (rn_dbg_capturing() && (strstr(p->name, "skylighting") || strstr(p->name, "deferredcomposite") || strstr(p->name, "lightscattering"))) {
            for (uint32_t f = 0; f < si->nfield; f++) {
                const RnField *fl = &si->field[f];
                RnSet *set = fl->set < nset ? sets[fl->set] : NULL;
                if (!set || fl->count > 1) continue;
                uint32_t slot = rn_slot_of(set->layout, fl->binding, 0, set->nslot);
                if (slot == UINT32_MAX) continue;
                if (fl->kind == 't' || fl->kind == 'w') {
                    RnImageView *v = set->slot[slot].obj; id<MTLTexture> __unsafe_unretained t = v ? RN_OBJ(id<MTLTexture>, v->tex) : nil;
                    RN_LOG("dump:     %s set %u binding %u %c tex %p %lux%lux%lu fmt %lu type %lu\n", p->name, fl->set, fl->binding, fl->kind, (__bridge void *)t,
                           (unsigned long)t.width, (unsigned long)t.height, (unsigned long)t.depth, (unsigned long)t.pixelFormat, (unsigned long)t.textureType);
                    continue;
                }
                if (fl->kind == 's') {
                    RnSampler *sm = set->slot[slot].sampler;
                    if (sm) RN_LOG("dump:     %s set %u binding %u sampler compare %u op %d filter %d/%d addr %d\n", p->name, fl->set, fl->binding, sm->ci.compareEnable, sm->ci.compareOp, sm->ci.minFilter, sm->ci.magFilter, sm->ci.addressModeU);
                    continue;
                }
                if (fl->kind != 'b' && fl->kind != 'B') continue;
                const RnSlot *sl = &set->slot[slot]; RnBuffer *b = sl->obj;
                id<MTLBuffer> __unsafe_unretained m = b ? RN_OBJ(id<MTLBuffer>, b->mtl) : nil;
                const float *c = m && m.storageMode == MTLStorageModeShared ? (const float *)((const uint8_t *)m.contents + b->offset + sl->offset) : NULL;
                RN_LOG("dump:     %s set %u binding %u type %d buf %p off 0x%llx: %s %g %g %g %g\n", p->name, fl->set, fl->binding, sl->type, (void *)b,
                       (unsigned long long)(b ? b->offset + sl->offset : 0), c ? "" : "(private)", c ? c[0] : 0, c ? c[1] : 0, c ? c[2] : 0, c ? c[3] : 0);
            }
        }
        if (u.n) [e useResources:u.r count:u.n usage:MTLResourceUsageRead];
        if (u.nw) [e useResources:u.w count:u.nw usage:MTLResourceUsageRead | MTLResourceUsageWrite];
        if (!rn_m4) [e useResource:ring usage:MTLResourceUsageRead];
        if (si->push_index >= 0) {
            uint32_t npush = MIN((uint32_t)rd32(rd64(ctx + 0x120) + 0x26c0), 64u), push[64] = {0};
            if (npush) memcpy(push, PTR(rbp - 0x29), 4ull * npush);
            rn_bind_bytes((__bridge void *)e, cmd->at, RN_COMP, push, sizeof push, (uint32_t)si->push_index);
        }
        MTLSize tg = MTLSizeMake(MAX(si->wg[0], 1u), MAX(si->wg[1], 1u), MAX(si->wg[2], 1u));
        if (holder) {
            RnBuffer *b = PTR(rd64(holder + 0x10));
            if (!b || !b->mtl) { cs.skipped++; return; }
            id<MTLBuffer> __unsafe_unretained m = RN_OBJ(id<MTLBuffer>, b->mtl);
            uint64_t off = (uint64_t)(int64_t)(int32_t)(rd32(holder + 4) + rd32(rbp + 0x77));
            if (rn_m4) [(__bridge id<MTL4ComputeCommandEncoder>)(__bridge void *)e dispatchThreadgroupsWithIndirectBuffer:m.gpuAddress + b->offset + off threadsPerThreadgroup:tg];
            else {
                [e useResource:m usage:MTLResourceUsageRead];
                [e dispatchThreadgroupsWithIndirectBuffer:m indirectBufferOffset:b->offset + off threadsPerThreadgroup:tg];
            }
            if (rn_dbg_capturing()) RN_LOG("dump:   groups %s indirect buf %p +0x%llx\n", p->name, (void *)b, (unsigned long long)off);
        } else {
            uint32_t gy = rd32(rbp - 0x31), gz = rd32(rbp + 0x67);
            if (rn_dbg_capturing()) {
                uint32_t pv[4] = {0}; uint32_t np = MIN((uint32_t)rd32(rd64(ctx + 0x120) + 0x26c0), 4u); if (np) memcpy(pv, PTR(rbp - 0x29), 4ull * np);
                RN_LOG("dump:   groups %s %u x %u x %u (tg %lu) push[%u] %u %u %u %u\n", p->name, gx, gy, gz, (unsigned long)tg.width, np, pv[0], pv[1], pv[2], pv[3]);
            }
            if (gx && gy && gz) [e dispatchThreadgroups:MTLSizeMake(gx, gy, gz) threadsPerThreadgroup:tg];
        }
        cmd->dbg_draws++;
        rn_prof_name(cmd, p->name);
    }
    if (++cs.n % (rn_trace ? 2000 : 50000) == 0) RN_LOG("dispatches: %llu (%llu skipped)\n", cs.n, cs.skipped);
}
