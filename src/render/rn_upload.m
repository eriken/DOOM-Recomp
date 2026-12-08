#include <pthread.h>
// id Tech 7's transfer queue on Metal (RE1 style: the engine's own function).
//
// 141d1fca0 (rn_transfer_run) executes a range of the engine's transfer ring: 0x88-byte copy ops at `ring`, one
// state byte each at ring+0x88000 (0 empty, 1 waiting, 2..7 the op), indices [first, last) of 12 bits. Texture
// streaming, Bink video planes and buffer updates all come through here. The ops become one Metal blit encoder in a
// command buffer committed at once (ahead of the frame's own command buffers, which commit at frame end), and the
// engine's transfer fence is signaled behind it.
//
// op +0x00 id (the engine's completion counter takes the last one done)
//   2 buffer -> texture: +0x08 image, +0x48 buffer, +0x50 buffer offset, +0x18/+0x1c block size,
//     +0x20/+0x24 row length / image height in blocks, +0x28..+0x30 offset, +0x34..+0x3c extent, +0x40 mip,
//     +0x44 layer
//   3 clear to zero: +0x08 image, +0x28 mip (the engine's 141d20080)   4 barrier (ends the blit encoder: hazard tracking is off)
//   5 buffer -> buffer, regions: +0x08 src, +0x10 dst, +0x18 src offset (packed), +0x1c count, +0x20[8*k] dst
//     offset, +0x24[8*k] size
//   6 buffer -> buffer, one region: +0x08 src, +0x10 dst, +0x18 src offset, +0x20 dst offset, +0x28 size (64-bit)
//   7 texture -> buffer (read back): +0x10 image, +0x08 buffer, +0x18/+0x1c extent (mip 0, layer 0)
#import <Metal/Metal.h>
#include "rn.h"
#include "rn_objects.h"
#include "rn_mtl.h"

enum { G_TRANSFER_CLEAR = GA(0x141d20080, 0x141d2a3c0) };

// texel block of a pixel format: width, height, bytes
void rn_block_of(MTLPixelFormat f, uint32_t *bw, uint32_t *bh, uint32_t *bytes) {
    *bw = *bh = 1;
    switch (f) {
    case MTLPixelFormatBC1_RGBA: case MTLPixelFormatBC1_RGBA_sRGB: case MTLPixelFormatBC4_RUnorm: case MTLPixelFormatBC4_RSnorm:
        *bw = *bh = 4; *bytes = 8; return;
    case MTLPixelFormatBC2_RGBA: case MTLPixelFormatBC2_RGBA_sRGB: case MTLPixelFormatBC3_RGBA: case MTLPixelFormatBC3_RGBA_sRGB:
    case MTLPixelFormatBC5_RGUnorm: case MTLPixelFormatBC5_RGSnorm: case MTLPixelFormatBC6H_RGBFloat:
    case MTLPixelFormatBC6H_RGBUfloat: case MTLPixelFormatBC7_RGBAUnorm: case MTLPixelFormatBC7_RGBAUnorm_sRGB:
        *bw = *bh = 4; *bytes = 16; return;
    case MTLPixelFormatR8Unorm: case MTLPixelFormatR8Uint: case MTLPixelFormatA8Unorm: case MTLPixelFormatR8Snorm: *bytes = 1; return;
    case MTLPixelFormatRG8Unorm: case MTLPixelFormatR16Float: case MTLPixelFormatR16Unorm: case MTLPixelFormatR16Uint:
    case MTLPixelFormatB5G6R5Unorm: case MTLPixelFormatDepth16Unorm: *bytes = 2; return;
    case MTLPixelFormatRGBA16Float: case MTLPixelFormatRG32Float: case MTLPixelFormatRGBA16Unorm: *bytes = 8; return;
    case MTLPixelFormatRGBA32Float: *bytes = 16; return;
    case MTLPixelFormatDepth32Float_Stencil8: *bytes = 4; return;   // depth plane
    default: *bytes = 4; return;   // RGBA8 family, RG16, R32, RG11B10, Depth32Float
    }
}

static id<MTLBuffer> buffer_of(uint64_t token, NSUInteger *base) {
    RnBuffer *b = PTR(token);
    if (!b || !b->mtl) return nil;
    *base = (NSUInteger)b->offset;
    return RN_OBJ(id<MTLBuffer>, b->mtl);
}

static void copy_to_texture(id<MTLBlitCommandEncoder> blit, uint64_t op) {
    RnImage *im = PTR(rd64(op + 0x08));
    id<MTLTexture> t = RN_OBJ(id<MTLTexture>, im ? im->tex : NULL);
    NSUInteger base; id<MTLBuffer> buf = buffer_of(rd64(op + 0x48), &base);
    if (!t || !buf) return;
    uint32_t bw, bh, bytes; rn_block_of(t.pixelFormat, &bw, &bh, &bytes);
    uint32_t mip = rd32(op + 0x40), layer = rd32(op + 0x44);
    uint32_t x = rd32(op + 0x28), y = rd32(op + 0x2c), z = rd32(op + 0x30);
    uint32_t w = rd32(op + 0x34), h = rd32(op + 0x38), d = rd32(op + 0x3c);
    if (mip >= t.mipmapLevelCount) return;
    uint32_t mw = MAX((uint32_t)t.width >> mip, 1u), mh = MAX((uint32_t)t.height >> mip, 1u);
    uint32_t md = t.textureType == MTLTextureType3D ? MAX((uint32_t)t.depth >> mip, 1u) : 1;
    w = MIN(w, mw - MIN(x, mw)); h = MIN(h, mh - MIN(y, mh)); d = MIN(MAX(d, 1u), md - MIN(z, md));
    if (!w || !h || !d) return;
    uint32_t row = rd32(op + 0x20) * rd32(op + 0x18), rows = rd32(op + 0x24) * rd32(op + 0x1c);   // texels
    if (!row) row = w;
    if (!rows) rows = h;
    NSUInteger bpr = (NSUInteger)((row + bw - 1) / bw) * bytes, bpi = (NSUInteger)((rows + bh - 1) / bh) * bpr;
    NSUInteger off = base + (NSUInteger)rd32(op + 0x50);   // 32-bit: the dword above is unrelated (nonzero once ray tracing is on)
    NSUInteger slices = t.textureType == MTLTextureTypeCube || t.textureType == MTLTextureTypeCubeArray ? t.arrayLength * 6 : t.arrayLength;
    if (t.textureType != MTLTextureType3D && layer >= slices) return;
    if (off + bpi * (d - 1) + bpr * ((h + bh - 1) / bh - 1) + (NSUInteger)((w + bw - 1) / bw) * bytes > buf.length) {
        static int said; if (said++ < 8) { RnBuffer *rb = PTR(rd64(op + 0x48));
            RN_LOG("transfer: copy past the end of its buffer (%ux%u mip %u) off %lu base %lu buflen %lu bsize %llu mem %p type %u memsize %llu storage %lu bpr %lu bpi %lu raw %u %u %u %u\n", w, h, mip,
                (unsigned long)off, (unsigned long)base, (unsigned long)buf.length, (unsigned long long)rb->size, (void *)rb->mem, rb->mem ? rb->mem->type : 99,
                rb->mem ? (unsigned long long)rb->mem->size : 0ull, (unsigned long)buf.storageMode, (unsigned long)bpr, (unsigned long)bpi, rd32(op + 0x18), rd32(op + 0x1c), rd32(op + 0x20), rd32(op + 0x24)); }
        return;
    }
    if (t.textureType == MTLTextureType3D) { static int said; if (said++ < 40) RN_LOG("transfer to 3D: fmt %lu (%lux%lux%lu) mip %u at %u,%u,%u size %ux%ux%u bpr %lu bpi %lu raw %u %u %u %u\n",
        (unsigned long)t.pixelFormat, (unsigned long)t.width, (unsigned long)t.height, (unsigned long)t.depth, mip, x, y, z, w, h, d, (unsigned long)bpr, (unsigned long)bpi,
        rd32(op + 0x18), rd32(op + 0x1c), rd32(op + 0x20), rd32(op + 0x24)); }
    [blit copyFromBuffer:buf sourceOffset:off sourceBytesPerRow:bpr sourceBytesPerImage:t.textureType == MTLTextureType3D ? bpi : 0
              sourceSize:MTLSizeMake(w, h, d) toTexture:t destinationSlice:t.textureType == MTLTextureType3D ? 0 : layer
        destinationLevel:mip destinationOrigin:MTLOriginMake(x, y, t.textureType == MTLTextureType3D ? z : 0)];
}

// op 3 (the engine's 141d20080, given op+8): clear mip +0x28 of image +0x08 to zero, all its layers. The engine clears through a
// render pass or vkCmdClearColorImage (+0x34 == 1), always to zero; here a copy from a zeroed buffer does it.
static void clear_texture(id<MTLBlitCommandEncoder> blit, uint64_t op) {
    static id<MTLBuffer> zero; static NSUInteger zero_len;
    RnImage *im = PTR(rd64(op + 0x08));
    id<MTLTexture> t = RN_OBJ(id<MTLTexture>, im ? im->tex : NULL);
    uint32_t mip = rd32(op + 0x28);
    if (!t || mip >= t.mipmapLevelCount || t.sampleCount > 1) return;
    MTLPixelFormat f = t.pixelFormat;
    if (f == MTLPixelFormatDepth32Float_Stencil8 || f == MTLPixelFormatStencil8 || f == MTLPixelFormatX32_Stencil8) return;
    uint32_t bw, bh, bytes; rn_block_of(f, &bw, &bh, &bytes);
    uint32_t w = MAX((uint32_t)t.width >> mip, 1u), h = MAX((uint32_t)t.height >> mip, 1u);
    bool is3d = t.textureType == MTLTextureType3D;
    uint32_t d = is3d ? MAX((uint32_t)t.depth >> mip, 1u) : 1;
    NSUInteger bpr = (NSUInteger)((w + bw - 1) / bw) * bytes, bpi = (NSUInteger)((h + bh - 1) / bh) * bpr, need = bpi * d;
    if (need > zero_len) {   // grows to the largest clear seen (the transfer ring runs on one thread at a time)
        zero_len = MAX(need, (NSUInteger)(4u << 20));
        if (zero) rn_defer_retire((void *)CFBridgingRetain(zero));
        zero = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newBufferWithLength:zero_len options:MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked];
        rn_resident((__bridge void *)zero, true); rn_resident_commit();
        void *cb = rn_cb_new();
        id<MTLBlitCommandEncoder> b = (__bridge_transfer id<MTLBlitCommandEncoder>)rn_cb_encoder(cb, RN_ENC_BLIT, nil, NULL);
        rn_order_begin((__bridge void *)b, RN_ENC_BLIT);
        [b fillBuffer:zero range:NSMakeRange(0, zero_len) value:0];
        rn_order_end((__bridge void *)b, RN_ENC_BLIT);
        [b endEncoding]; rn_cb_commit(cb);   // committed ahead of the transfer's own command buffer, ordered before it
    }
    NSUInteger slices = is3d ? 1 : t.textureType == MTLTextureTypeCube || t.textureType == MTLTextureTypeCubeArray ? t.arrayLength * 6 : t.arrayLength;
    for (NSUInteger s = 0; s < slices; s++)
        [blit copyFromBuffer:zero sourceOffset:0 sourceBytesPerRow:bpr sourceBytesPerImage:is3d ? bpi : 0
                  sourceSize:MTLSizeMake(w, h, d) toTexture:t destinationSlice:s destinationLevel:mip destinationOrigin:MTLOriginMake(0, 0, 0)];
}

static void copy_buffer(id<MTLBlitCommandEncoder> blit, uint64_t src, uint64_t dst, uint64_t so, uint64_t dof, uint64_t size) {
    NSUInteger sb, db; id<MTLBuffer> s = buffer_of(src, &sb), d = buffer_of(dst, &db);
    if (!s || !d || !size) { static int said; if (size && said++ < 20) RN_LOG("transfer copy dropped: no buffer (src %p dst %p)\n", (__bridge void *)s, (__bridge void *)d); return; }
    if (sb + so + size > s.length || db + dof + size > d.length) {
        static int said; if (said++ < 20) RN_LOG("transfer copy dropped: out of range (src 0x%lx+0x%llx of 0x%lx, dst 0x%lx+0x%llx of 0x%lx, 0x%llx bytes)\n",
            (unsigned long)sb, (unsigned long long)so, (unsigned long)s.length, (unsigned long)db, (unsigned long long)dof, (unsigned long)d.length, (unsigned long long)size);
        return;
    }
    [blit copyFromBuffer:s sourceOffset:sb + so toBuffer:d destinationOffset:db + dof size:size];
    if (rn_dbg_capturing()) RN_LOG("dump:   transfer copy -> buf 0x%llx (size 0x%llx) at 0x%llx, 0x%llx bytes\n", (unsigned long long)dst,
                                   (unsigned long long)((RnBuffer *)PTR(dst))->size, (unsigned long long)dof, (unsigned long long)size);
}

static void copy_to_buffer(id<MTLBlitCommandEncoder> blit, uint64_t op) {
    RnImage *im = PTR(rd64(op + 0x10));
    id<MTLTexture> t = RN_OBJ(id<MTLTexture>, im ? im->tex : NULL);
    NSUInteger base; id<MTLBuffer> buf = buffer_of(rd64(op + 0x08), &base);
    if (!t || !buf) return;
    uint32_t bw, bh, bytes; rn_block_of(t.pixelFormat, &bw, &bh, &bytes);
    uint32_t w = MIN(rd32(op + 0x18), (uint32_t)t.width), h = MIN(rd32(op + 0x1c), (uint32_t)t.height);
    NSUInteger bpr = (NSUInteger)((w + bw - 1) / bw) * bytes, bpi = (NSUInteger)((h + bh - 1) / bh) * bpr;
    if (!w || !h || base + bpi > buf.length) return;
    [blit copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
                 toBuffer:buf destinationOffset:base destinationBytesPerRow:bpr destinationBytesPerImage:bpi];
}

// 141d1fca0(transfer, holder, ?, ring, first, last) -> ops done. holder: +0 -> {command buffer, fence},
// +8 id of the last op done
void rn_transfer_run(CPU *c) {
    uint64_t self = A0, holder = A1, arg2 = A2, ring = A3;
    uint16_t first = (uint16_t)AN(4), last = (uint16_t)AN(5);
    RnSync *fence = PTR(rd64(rd64(holder) + 8));
    uint32_t done = 0;
    bool run = true;
    @autoreleasepool {
        void *cb = rn_cb_new();
        id<MTLBlitCommandEncoder> blit = nil;
        // Metal 4 runs one encoder's copies side by side; Vulkan runs them in order, and the engine counts on it (the
        // same range of a buffer updated twice in one batch: the later copy has to land last). wrote: the buffers
        // copied into since the encoder's last barrier; a copy into or out of one of them waits for those.
        uint64_t wrote[64]; uint32_t nwrote = 0;
        for (uint16_t i = first; i != last; i++) {
            uint64_t op = ring + 0x88ull * (i & 0xfff), state = ring + 0x88000 + (i & 0xfff);
            uint8_t st = rd8(state);
            static _Atomic uint64_t by_type[8], total;
            if (st < 8) by_type[st]++;
            if (rn_trace && ++total % 2000 == 0)
                RN_LOG("transfer: %llu ops (to texture %llu, clear %llu, barrier %llu, buffer %llu+%llu, read back %llu)\n", total,
                       by_type[2], by_type[3], by_type[4], by_type[5], by_type[6], by_type[7]);
            if (st == 0) { run = false; continue; }
            if (st == 4 && blit && rn_untracked()) {   // the engine's barrier: the copies before it finish first (a new encoder, ordered)
                if (rn_m4) rn_enc_barrier((__bridge void *)blit, RN_ENC_BLIT);
                else { rn_order_end((__bridge void *)blit, RN_ENC_BLIT); [blit endEncoding]; blit = nil; }
                nwrote = 0;
            }
            if (st >= 2 && st <= 7 && st != 4) {
                {
                    if (!blit) { blit = (__bridge_transfer id<MTLBlitCommandEncoder>)rn_cb_encoder(cb, RN_ENC_BLIT, nil, NULL); rn_order_begin((__bridge void *)blit, RN_ENC_BLIT); }
                    if (rn_m4 && st >= 5) {
                        uint64_t dst = rd64(op + (st == 7 ? 0x08 : 0x10)), src = st == 7 ? 0 : rd64(op + 0x08);
                        bool after = nwrote == 64;
                        for (uint32_t k = 0; k < nwrote && !after; k++) after = wrote[k] == dst || wrote[k] == src;
                        if (after) { rn_enc_barrier((__bridge void *)blit, RN_ENC_BLIT); nwrote = 0; }
                        wrote[nwrote++] = dst;
                    }
                    switch (st) {
                    case 2: copy_to_texture(blit, op); break;
                    case 3: clear_texture(blit, op); break;
                    case 5: {
                        uint32_t n = rd32(op + 0x1c); uint64_t so = rd32(op + 0x18);
                        for (uint32_t k = 0; k < n; k++) {
                            uint64_t size = rd32(op + 0x24 + 8ull * k);
                            copy_buffer(blit, rd64(op + 0x08), rd64(op + 0x10), so, rd32(op + 0x20 + 8ull * k), size);
                            so += size;
                        }
                        break;
                    }
                    case 6: copy_buffer(blit, rd64(op + 0x08), rd64(op + 0x10), rd64(op + 0x18), rd64(op + 0x20), rd64(op + 0x28)); break;
                    case 7: copy_to_buffer(blit, op); break;
                    }
                }
            }
            if (run) { done++; wr32(holder + 8, rd32(op)); wr8(state, 0); }
            else wr8(state, 1);
        }
        if (blit) { rn_order_end((__bridge void *)blit, RN_ENC_BLIT); [blit endEncoding]; };
        uint64_t v = 0;
        if (fence) {
            v = ++fence->next;
            if (!rn_m4) [RN_OBJ(id<MTLCommandBuffer>, cb) encodeSignalEvent:RN_OBJ(id<MTLSharedEvent>, fence->event) value:v];
            fence->target = v;
        }
        rn_cb_commit(cb);
        if (fence && rn_m4) rn_queue_signal(fence->event, v);
    }
    (void)self; (void)arg2;
    RET(done);
}

// A new texture the GPU writes (storage images, render targets) starts as zeros, as fresh Vulkan memory does in
// practice: Metal hands out recycled heap memory, and the engine's temporal passes (the volumetric light history)
// blend into whatever is there. Encoded on its own command buffer, committed before any engine work that uses it.
void rn_zero_texture(void *tex) {
    static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    static id<MTLBuffer> zero; static NSUInteger zero_len;
    id<MTLTexture> t = RN_OBJ(id<MTLTexture>, tex);
    if (!t || t.sampleCount > 1 || !(t.usage & (MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget))) return;
    MTLPixelFormat f = t.pixelFormat;
    if (f == MTLPixelFormatDepth32Float_Stencil8 || f == MTLPixelFormatStencil8 || f == MTLPixelFormatX32_Stencil8 ||
        f == MTLPixelFormatDepth32Float || f == MTLPixelFormatDepth16Unorm) return;
    uint32_t bw, bh, bytes; rn_block_of(f, &bw, &bh, &bytes);
    if (!bytes) return;
    bool is3d = t.textureType == MTLTextureType3D;
    NSUInteger slices = is3d ? 1 : t.textureType == MTLTextureTypeCube || t.textureType == MTLTextureTypeCubeArray ? t.arrayLength * 6 : t.arrayLength;
    @autoreleasepool {
        pthread_mutex_lock(&mu);
        uint32_t w = (uint32_t)t.width, h = (uint32_t)t.height, d = is3d ? (uint32_t)t.depth : 1;
        NSUInteger bpr = (NSUInteger)((w + bw - 1) / bw) * bytes, bpi = (NSUInteger)((h + bh - 1) / bh) * bpr, need = bpi * d;
        if (need > zero_len) {
            zero_len = MAX(need, (NSUInteger)(4u << 20));
            if (zero) rn_defer_retire((void *)CFBridgingRetain(zero));
            zero = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newBufferWithLength:zero_len options:MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked];
            rn_resident((__bridge void *)zero, true); rn_resident_commit();
        }
        void *cb = rn_cb_new();
        id<MTLBlitCommandEncoder> b = (__bridge_transfer id<MTLBlitCommandEncoder>)rn_cb_encoder(cb, RN_ENC_BLIT, nil, NULL);
        rn_order_begin((__bridge void *)b, RN_ENC_BLIT);
        static __unsafe_unretained id<MTLBuffer> filled;   // a new zero buffer is filled first (a barrier before the copies)
        if (filled != zero) {
            [b fillBuffer:zero range:NSMakeRange(0, zero_len) value:0];
            if (rn_m4) rn_enc_barrier((__bridge void *)b, RN_ENC_BLIT);
            else { rn_order_end((__bridge void *)b, RN_ENC_BLIT); [b endEncoding];
                   b = (__bridge_transfer id<MTLBlitCommandEncoder>)rn_cb_encoder(cb, RN_ENC_BLIT, nil, NULL); rn_order_begin((__bridge void *)b, RN_ENC_BLIT); }
            filled = zero;
        }
        for (NSUInteger mip = 0; mip < t.mipmapLevelCount; mip++) {
            uint32_t mw = MAX(w >> mip, 1u), mh = MAX(h >> mip, 1u), md = is3d ? MAX(d >> mip, 1u) : 1;
            NSUInteger mbpr = (NSUInteger)((mw + bw - 1) / bw) * bytes, mbpi = (NSUInteger)((mh + bh - 1) / bh) * mbpr;
            for (NSUInteger s = 0; s < slices; s++)
                [b copyFromBuffer:zero sourceOffset:0 sourceBytesPerRow:mbpr sourceBytesPerImage:is3d ? mbpi : 0
                       sourceSize:MTLSizeMake(mw, mh, md) toTexture:t destinationSlice:s destinationLevel:mip destinationOrigin:MTLOriginMake(0, 0, 0)];
        }
        rn_order_end((__bridge void *)b, RN_ENC_BLIT);
        [b endEncoding]; rn_cb_commit(cb);
        pthread_mutex_unlock(&mu);
    }
}
