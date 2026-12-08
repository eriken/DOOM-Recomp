// Image copies the engine records into a context's command buffer (RE1 style: at the engine's call sites, from the
// region description the engine built). A blit encoder on the context's Metal command buffer; the next pass ends it.
#import <Metal/Metal.h>
#include "rn.h"
#include "rn_objects.h"
#include "rn_mtl.h"

static id<MTLBlitCommandEncoder> blit_on(RnCmd *cmd) {
    if (cmd->enc && cmd->enc_kind == RN_ENC_BLIT) return RN_OBJ(id<MTLBlitCommandEncoder>, cmd->enc);
    rn_enc_end(cmd);
    cmd->enc = rn_cb_encoder(cmd->mtl, RN_ENC_BLIT, nil, cmd->at); cmd->enc_kind = RN_ENC_BLIT;   // Metal 4: a compute encoder
    id<MTLBlitCommandEncoder> b = RN_OBJ(id<MTLBlitCommandEncoder>, cmd->enc);
    rn_order_begin(cmd->enc, RN_ENC_BLIT);
    return b;
}

// cmd: the engine's command buffer handle; src / dst: image handles; regions: count image copy regions
void rn_copy_image(uint64_t cmdh, uint64_t src, uint64_t dst, uint32_t count, uint64_t regions) {
    RnCmd *cmd = PTR(cmdh);
    RnImage *si = PTR(src), *di = PTR(dst);
    if (!cmd || !cmd->mtl || !si || !di || !si->tex || !di->tex) return;
    @autoreleasepool {
        id<MTLTexture> s = RN_OBJ(id<MTLTexture>, si->tex), d = RN_OBJ(id<MTLTexture>, di->tex);
        id<MTLBlitCommandEncoder> b = blit_on(cmd);
        const VkImageCopy *r = PTR(regions);
        for (uint32_t i = 0; i < count; i++, r++) {
            uint32_t sm = r->srcSubresource.mipLevel, dm = r->dstSubresource.mipLevel;
            if (sm >= s.mipmapLevelCount || dm >= d.mipmapLevelCount) continue;
            uint32_t w = MIN(r->extent.width, (uint32_t)MAX(s.width >> sm, 1u) - MIN((uint32_t)r->srcOffset.x, (uint32_t)MAX(s.width >> sm, 1u)));
            uint32_t h = MIN(r->extent.height, (uint32_t)MAX(s.height >> sm, 1u) - MIN((uint32_t)r->srcOffset.y, (uint32_t)MAX(s.height >> sm, 1u)));
            uint32_t depth = MAX(r->extent.depth, 1u);
            if (!w || !h) continue;
            for (uint32_t l = 0; l < MAX(r->srcSubresource.layerCount, 1u); l++)
                [b copyFromTexture:s sourceSlice:r->srcSubresource.baseArrayLayer + l sourceLevel:sm
                      sourceOrigin:MTLOriginMake(r->srcOffset.x, r->srcOffset.y, s.textureType == MTLTextureType3D ? r->srcOffset.z : 0)
                        sourceSize:MTLSizeMake(w, h, s.textureType == MTLTextureType3D ? depth : 1)
                         toTexture:d destinationSlice:r->dstSubresource.baseArrayLayer + l destinationLevel:dm
                 destinationOrigin:MTLOriginMake(r->dstOffset.x, r->dstOffset.y, d.textureType == MTLTextureType3D ? r->dstOffset.z : 0)];
        }
    }
}

// buffer -> buffer copies the engine records in a command buffer (its image streamer's staging, frame contexts):
// cmd, src / dst buffer handles, count VkBufferCopy regions
void rn_copy_buffer(uint64_t cmdh, uint64_t src, uint64_t dst, uint32_t count, uint64_t regions) {
    RnCmd *cmd = PTR(cmdh);
    RnBuffer *sb = PTR(src), *db = PTR(dst);
    if (!cmd || !cmd->mtl || !sb || !db || !sb->mtl || !db->mtl) {
        static int said; if (said++ < 20) RN_LOG("copy buffer dropped: cmd %p mtl %p src %p/%p dst %p/%p\n", (void *)cmd, cmd ? cmd->mtl : NULL,
            (void *)sb, sb ? sb->mtl : NULL, (void *)db, db ? db->mtl : NULL);
        return;
    }
    @autoreleasepool {
        id<MTLBuffer> s = RN_OBJ(id<MTLBuffer>, sb->mtl), d = RN_OBJ(id<MTLBuffer>, db->mtl);
        id<MTLBlitCommandEncoder> b = nil;
        const VkBufferCopy *r = PTR(regions);
        for (uint32_t i = 0; i < count; i++, r++) {
            uint64_t so = sb->offset + r->srcOffset, dof = db->offset + r->dstOffset;
            if (!r->size || so + r->size > s.length || dof + r->size > d.length) {
                static int said; if (r->size && said++ < 20) RN_LOG("copy buffer dropped: out of range (src 0x%llx of 0x%lx, dst 0x%llx of 0x%lx, 0x%llx bytes)\n",
                    (unsigned long long)so, (unsigned long)s.length, (unsigned long long)dof, (unsigned long)d.length, (unsigned long long)r->size);
                continue;
            }
            // Metal 4 runs one encoder's copies side by side. Vulkan runs them in order, and the engine counts on it
            // (a range written twice in a frame, a copy out of what an earlier copy wrote): a copy that joins an
            // open encoder waits for the ones before it.
            if (!b) { bool joined = rn_m4 && cmd->enc && cmd->enc_kind == RN_ENC_BLIT; b = blit_on(cmd); if (joined) rn_enc_barrier(cmd->enc, RN_ENC_BLIT); }
            rn_sparse_check(sb->mtl, so, r->size, "a copy (source)"); rn_sparse_check(db->mtl, dof, r->size, "a copy (destination)");
            [b copyFromBuffer:s sourceOffset:so toBuffer:d destinationOffset:dof size:r->size];
            if (rn_dbg_capturing()) RN_LOG("dump:   copy buffer cmd %p -> buf %p (size 0x%llx) at 0x%llx, 0x%llx bytes\n", (void *)cmd, (void *)db,
                                           (unsigned long long)db->size, (unsigned long long)r->dstOffset, (unsigned long long)r->size);
        }
    }
}

// buffer -> image copies (the image streamer's texture uploads): cmd, buffer, image, count VkBufferImageCopy regions
void rn_copy_buffer_to_image(uint64_t cmdh, uint64_t buf, uint64_t img, uint32_t count, uint64_t regions) {
    RnCmd *cmd = PTR(cmdh);
    RnBuffer *bb = PTR(buf); RnImage *im = PTR(img);
    if (!cmd || !cmd->mtl || !bb || !bb->mtl || !im || !im->tex) return;
    @autoreleasepool {
        id<MTLBuffer> s = RN_OBJ(id<MTLBuffer>, bb->mtl);
        id<MTLTexture> t = RN_OBJ(id<MTLTexture>, im->tex);
        uint32_t bw, bh, bytes; rn_block_of(t.pixelFormat, &bw, &bh, &bytes);
        bool is3d = t.textureType == MTLTextureType3D;
        NSUInteger slices = t.textureType == MTLTextureTypeCube || t.textureType == MTLTextureTypeCubeArray ? t.arrayLength * 6 : t.arrayLength;
        id<MTLBlitCommandEncoder> b = nil;
        const VkBufferImageCopy *r = PTR(regions);
        for (uint32_t i = 0; i < count; i++, r++) {
            uint32_t mip = r->imageSubresource.mipLevel;
            if (mip >= t.mipmapLevelCount) continue;
            uint32_t mw = MAX((uint32_t)t.width >> mip, 1u), mh = MAX((uint32_t)t.height >> mip, 1u);
            uint32_t md = is3d ? MAX((uint32_t)t.depth >> mip, 1u) : 1;
            uint32_t x = r->imageOffset.x, y = r->imageOffset.y, z = is3d ? r->imageOffset.z : 0;
            uint32_t w = MIN(r->imageExtent.width, mw - MIN(x, mw)), h = MIN(r->imageExtent.height, mh - MIN(y, mh));
            uint32_t d = MIN(MAX(r->imageExtent.depth, 1u), md - MIN(z, md));
            if (!w || !h || !d) continue;
            uint32_t row = r->bufferRowLength ? r->bufferRowLength : r->imageExtent.width;
            uint32_t rows = r->bufferImageHeight ? r->bufferImageHeight : r->imageExtent.height;
            NSUInteger bpr = (NSUInteger)((row + bw - 1) / bw) * bytes, bpi = (NSUInteger)((rows + bh - 1) / bh) * bpr;
            uint32_t layers = is3d ? 1 : MAX(r->imageSubresource.layerCount, 1u);
            for (uint32_t l = 0; l < layers; l++) {
                uint32_t layer = r->imageSubresource.baseArrayLayer + l;
                if (!is3d && layer >= slices) break;
                NSUInteger off = bb->offset + r->bufferOffset + (is3d ? 0 : bpi * l);
                NSUInteger end = off + bpi * (d - 1) + bpr * ((h + bh - 1) / bh - 1) + (NSUInteger)((w + bw - 1) / bw) * bytes;
                if (end > s.length) { static int said; if (said++ < 8) RN_LOG("copy to image: past the end of its buffer (%ux%u mip %u)\n", w, h, mip); break; }
                if (!b) b = blit_on(cmd);
                if (is3d) { static int said; if (said++ < 40) RN_LOG("copy to 3D: fmt %lu mip %u at %u,%u,%u size %ux%ux%u bpr %lu bpi %lu row %u rows %u\n",
                    (unsigned long)t.pixelFormat, mip, x, y, z, w, h, d, (unsigned long)bpr, (unsigned long)bpi, row, rows); }
                [b copyFromBuffer:s sourceOffset:off sourceBytesPerRow:bpr sourceBytesPerImage:is3d ? bpi : 0
                       sourceSize:MTLSizeMake(w, h, d) toTexture:t destinationSlice:is3d ? 0 : layer destinationLevel:mip
                destinationOrigin:MTLOriginMake(x, y, z)];
            }
        }
    }
}
