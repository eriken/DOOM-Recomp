// Texture helpers for uploads and new textures: the texel block of a pixel format (vkCmdCopyBufferToImage, rn_vk.m)
// and zero-filling a texture the GPU will write (vkBindImageMemory, rn_image.m).
#include <pthread.h>
#import <Metal/Metal.h>
#include "rn.h"
#include "rn_objects.h"
#include "rn_mtl.h"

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
