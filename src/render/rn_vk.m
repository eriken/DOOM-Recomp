// DOOM (2016)'s Vulkan 1.0 recording on Metal. The game records plain Vulkan 1.0 (render passes and framebuffers,
// vkCmdBind*, vkCmdDraw*, dynamic viewport / scissor / stencil / depth bias state), so the commands themselves are
// implemented here, reading the engine's Vulkan structs. Devices, memory, images, samplers and descriptor sets are in
// rn_device.m, rn_resource.m, rn_image.m and rn_descriptor.m; pipelines in rn_pipeline.m; command buffers, encoders
// and the argument ring in rn_frame.m, rn_mtl.m and rn_draw.m.
//
// State the engine binds or sets lives in the command buffer's RnVk and is applied at each draw or dispatch.
// Descriptor sets become tier-2 argument buffers in the ring per stage, as the shader's manifest lays them out, with
// the bind's dynamic offsets added to the dynamic uniform and storage buffers.
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <pthread.h>
#include <stdatomic.h>
#include "rn.h"
#include "rn_objects.h"
#include "rn_pipeline.h"
#include "rn_mtl.h"

void rn_cmd_open(uint64_t token);         // rn_frame.m
uint64_t rn_frame_submit(uint64_t fence); // rn_frame.m
void rn_wait_idle(void);                  // rn_mtl.m
uint64_t rn_ring_gpu(uint32_t size, uint8_t **cpu);   // rn_draw.m
void *rn_ring_buffer(void);                           // rn_draw.m
extern _Atomic uint64_t rn_capture_presents;          // rn_shader.m

#define MAX_VB 16
#define MAX_DYN 64   // slots of one set that can take a dynamic offset
enum { BP_GFX, BP_COMP, BP_N };
typedef struct RnVk {
    bool closed;                       // ended, waiting for vkQueueSubmit
    RnPipeline *pipe[BP_N];
    RnSet *sets[BP_N][RN_SETS];
    uint32_t dyn[BP_N][RN_SETS][MAX_DYN];   // per slot: the bind's dynamic offset (0 for the others)
    RnBuffer *vb[MAX_VB]; uint64_t vb_off[MAX_VB];
    RnBuffer *ib; uint64_t ib_off; bool ib32;
    VkViewport vp; VkRect2D sc; bool have_vp, have_sc;
    uint32_t sref, cmask; float bias_const, bias_slope, bias_clamp;
    void *ring_declared;               // Metal 3: the encoder the argument ring was declared on
} RnVk;
static RnVk *vk_of(RnCmd *cmd) {
    if (!cmd->vk) { cmd->vk = calloc(1, sizeof *cmd->vk); cmd->vk->cmask = 0xff; }
    return cmd->vk;
}

static struct { _Atomic uint64_t draws, no_pass, no_pipe, dispatches, copies; } st;

// ================================================================ objects
// ---- shader modules: the engine's SPIR-V (rn_shader.m) ----
// vkCreateShaderModule(device, VkShaderModuleCreateInfo*, alloc, *module)
void I_vulkan_1_dll_vkCreateShaderModule(CPU *c) {
    const VkShaderModuleCreateInfo *ci = PTR(A1);
    *(uint64_t *)PTR(A3) = RN_TOKEN(rn_shader_new(ci->pCode, ci->codeSize, NULL));
    RET(VK_SUCCESS);
}
// (pipelines keep what they need from a module: it can go)
void I_vulkan_1_dll_vkDestroyShaderModule(CPU *c) { RnShader *s = PTR(A1); if (s) { free(s->spirv); free(s); } }

// ---- pipeline layouts: nothing to keep (sets are bound by number, laid out by the shaders' manifest) ----
void I_vulkan_1_dll_vkCreatePipelineLayout(CPU *c) {
    static _Atomic uint64_t next = 0x10;
    *(uint64_t *)PTR(A3) = next += 0x10;
    RET(VK_SUCCESS);
}
void I_vulkan_1_dll_vkDestroyPipelineLayout(CPU *c) { }

// ---- render passes: the formats pipelines are built for (RnPassInfo first, as rn_pipeline.m reads it), and per
// attachment what the pass does with it. One subpass: the engine uses no more. ----
typedef struct RnVkPass {
    RnPassInfo info;
    uint32_t natt;
    struct { uint32_t format, samples; VkAttachmentLoadOp load, stencil_load; VkAttachmentStoreOp store, stencil_store; } att[9];
    int32_t color_att[8];   // subpass color i -> attachment (-1 unused)
    int32_t depth_att;      // -1: none
} RnVkPass;
// vkCreateRenderPass(device, VkRenderPassCreateInfo*, alloc, *renderPass)
void I_vulkan_1_dll_vkCreateRenderPass(CPU *c) {
    const VkRenderPassCreateInfo *ci = PTR(A1);
    RnVkPass *p = calloc(1, sizeof *p);
    p->natt = MIN(ci->attachmentCount, 9u);
    for (uint32_t i = 0; i < p->natt; i++) {
        const VkAttachmentDescription *a = &ci->pAttachments[i];
        p->att[i].format = rn_mtl_format(a->format); p->att[i].samples = a->samples;
        p->att[i].load = a->loadOp; p->att[i].store = a->storeOp;
        p->att[i].stencil_load = a->stencilLoadOp; p->att[i].stencil_store = a->stencilStoreOp;
    }
    for (int i = 0; i < 8; i++) p->color_att[i] = -1;
    p->depth_att = -1;
    if (ci->subpassCount) {
        if (ci->subpassCount > 1) { static int said; if (said++ < 4) RN_LOG("render pass: %u subpasses, only the first is used\n", ci->subpassCount); }
        const VkSubpassDescription *sp = &ci->pSubpasses[0];
        p->info.ncolor = MIN(sp->colorAttachmentCount, 8u);
        for (uint32_t i = 0; i < p->info.ncolor; i++) {
            uint32_t a = sp->pColorAttachments[i].attachment;
            if (a < p->natt) { p->color_att[i] = (int32_t)a; p->info.color[i] = p->att[a].format; }
        }
        if (sp->pDepthStencilAttachment && sp->pDepthStencilAttachment->attachment < p->natt) {
            p->depth_att = (int32_t)sp->pDepthStencilAttachment->attachment;
            p->info.depth = p->att[p->depth_att].format;
        }
    }
    *(uint64_t *)PTR(A3) = RN_TOKEN(p);
    RET(VK_SUCCESS);
}
// (pipelines made for a pass keep its formats: it can go)
void I_vulkan_1_dll_vkDestroyRenderPass(CPU *c) { free(PTR(A1)); }

// ---- framebuffers: the attachments' views ----
typedef struct RnVkFb { uint32_t n, w, h; RnImageView *view[9]; } RnVkFb;
// vkCreateFramebuffer(device, VkFramebufferCreateInfo*, alloc, *framebuffer)
void I_vulkan_1_dll_vkCreateFramebuffer(CPU *c) {
    const VkFramebufferCreateInfo *ci = PTR(A1);
    RnVkFb *f = calloc(1, sizeof *f);
    f->n = MIN(ci->attachmentCount, 9u); f->w = ci->width; f->h = ci->height;
    for (uint32_t i = 0; i < f->n; i++) f->view[i] = (RnImageView *)(uintptr_t)ci->pAttachments[i];
    *(uint64_t *)PTR(A3) = RN_TOKEN(f);
    RET(VK_SUCCESS);
}
void I_vulkan_1_dll_vkDestroyFramebuffer(CPU *c) { free(PTR(A1)); }

// ---- pipelines (rn_pipeline.m builds them from the create infos) ----
// vkCreateGraphicsPipelines(device, cache, count, infos, alloc, *pipelines)
void I_vulkan_1_dll_vkCreateGraphicsPipelines(CPU *c) {
    const VkGraphicsPipelineCreateInfo *ci = PTR(A3);
    uint64_t *out = PTR(AN(5));
    static _Atomic uint64_t made, failed;
    @autoreleasepool {
        for (uint32_t i = 0; i < (uint32_t)A2; i++) {
            RnPipeline *p = rn_pipeline_graphics(&ci[i]);
            if (p) made++; else failed++;
            out[i] = RN_TOKEN(p);
        }
    }
    if ((made + failed) % 200 == 0) RN_LOG("pipelines: %llu made, %llu failed\n", (unsigned long long)made, (unsigned long long)failed);
    RET(VK_SUCCESS);   // a pipeline that could not be made is skipped at its draws
}
// vkCreateComputePipelines(device, cache, count, infos, alloc, *pipelines)
void I_vulkan_1_dll_vkCreateComputePipelines(CPU *c) {
    const VkComputePipelineCreateInfo *ci = PTR(A3);
    uint64_t *out = PTR(AN(5));
    @autoreleasepool { for (uint32_t i = 0; i < (uint32_t)A2; i++) out[i] = RN_TOKEN(rn_pipeline_compute(&ci[i])); }
    RET(VK_SUCCESS);
}
// (a pipeline may still be named by recorded command buffers: kept)
void I_vulkan_1_dll_vkDestroyPipeline(CPU *c) { }

// ================================================================ command buffers and submission
// vkBeginCommandBuffer(cmd, VkCommandBufferBeginInfo*)
void I_vulkan_1_dll_vkBeginCommandBuffer(CPU *c) {
    RnCmd *cmd = PTR(A0);
    if (!cmd) { RET(VK_SUCCESS); return; }
    if (cmd->vk && cmd->vk->closed && cmd->mtl) {   // ended but never submitted: dropped
        rn_cb_drop(cmd->mtl); cmd->mtl = NULL;
        free(cmd->span); cmd->span = NULL;
    }
    RnVk *vk = vk_of(cmd);
    memset(vk, 0, sizeof *vk); vk->cmask = 0xff;
    rn_cmd_open(A0);
    RET(VK_SUCCESS);
}
// vkEndCommandBuffer(cmd): its encoder ends; the Metal command buffer waits for vkQueueSubmit
void I_vulkan_1_dll_vkEndCommandBuffer(CPU *c) {
    RnCmd *cmd = PTR(A0);
    if (cmd && cmd->mtl) {
        rn_enc_end(cmd);
        RnGpuSpan *span = cmd->span; cmd->span = NULL;
        if (span) rn_cb_done(cmd->mtl, ^(double s0, double e0, NSError *err) { free(span); });
        vk_of(cmd)->closed = true;
    }
    RET(VK_SUCCESS);
}
// vkQueueSubmit(queue, count, VkSubmitInfo*, fence): the command buffers commit in submission order (one queue
// order for everything, so semaphores have nothing left to order), then the fence is signaled after them
void I_vulkan_1_dll_vkQueueSubmit(CPU *c) {
    const VkSubmitInfo *si = PTR(A2);
    for (uint32_t i = 0; i < (uint32_t)A1; i++)
        for (uint32_t k = 0; k < si[i].commandBufferCount; k++) {
            RnCmd *cmd = (RnCmd *)(uintptr_t)si[i].pCommandBuffers[k];
            if (!cmd || !cmd->mtl || !cmd->vk || !cmd->vk->closed) continue;
            rn_cb_commit(cmd->mtl); cmd->mtl = NULL;
            cmd->vk->closed = false;
        }
    RET(rn_frame_submit(A3));
}
// vkQueueWaitIdle(queue)
void I_vulkan_1_dll_vkQueueWaitIdle(CPU *c) { rn_wait_idle(); RET(VK_SUCCESS); }
// vkFreeCommandBuffers(device, pool, count, cmds)
void I_vulkan_1_dll_vkFreeCommandBuffers(CPU *c) { }   // (kept: the engine frees them at shutdown only)
// vkFlushMappedMemoryRanges: memory is shared and coherent
void I_vulkan_1_dll_vkFlushMappedMemoryRanges(CPU *c) { RET(VK_SUCCESS); }

// ================================================================ render passes
static bool has_stencil(MTLPixelFormat f) { return f == MTLPixelFormatDepth32Float_Stencil8 || f == MTLPixelFormatStencil8; }
static MTLLoadAction load_of(VkAttachmentLoadOp o) { return o == VK_ATTACHMENT_LOAD_OP_CLEAR ? MTLLoadActionClear : o == VK_ATTACHMENT_LOAD_OP_LOAD ? MTLLoadActionLoad : MTLLoadActionDontCare; }
static MTLStoreAction store_of(VkAttachmentStoreOp o) { return o == VK_ATTACHMENT_STORE_OP_DONT_CARE ? MTLStoreActionDontCare : MTLStoreActionStore; }

// vkCmdBeginRenderPass(cmd, VkRenderPassBeginInfo*, contents): opened the way rn_pass.m opens one, deferred until
// its first draw (a pass that only clears is still encoded for its clears)
void I_vulkan_1_dll_vkCmdBeginRenderPass(CPU *c) {
    RnCmd *cmd = PTR(A0);
    const VkRenderPassBeginInfo *bi = PTR(A1);
    if (!cmd || !cmd->mtl) return;
    RnVkPass *p = (RnVkPass *)(uintptr_t)bi->renderPass;
    RnVkFb *f = (RnVkFb *)(uintptr_t)bi->framebuffer;
    if (!p || !f) return;
    rn_enc_end(cmd);
    @autoreleasepool {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        uint32_t used = 0;
        for (uint32_t i = 0; i < p->info.ncolor; i++) {
            int32_t a = p->color_att[i];
            if (a < 0 || (uint32_t)a >= f->n || !f->view[a] || !f->view[a]->tex) continue;
            MTLRenderPassColorAttachmentDescriptor *d = rp.colorAttachments[i];
            d.texture = RN_OBJ(id<MTLTexture>, f->view[a]->tex);
            d.loadAction = load_of(p->att[a].load);
            d.storeAction = store_of(p->att[a].store);
            if (d.loadAction == MTLLoadActionClear && (uint32_t)a < bi->clearValueCount) {
                const VkClearColorValue *cc = &bi->pClearValues[a].color;
                d.clearColor = MTLClearColorMake(cc->float32[0], cc->float32[1], cc->float32[2], cc->float32[3]);
            }
            used++;
        }
        id<MTLTexture> dt = nil;
        int32_t a = p->depth_att;
        if (a >= 0 && (uint32_t)a < f->n && f->view[a] && f->view[a]->tex) {
            dt = RN_OBJ(id<MTLTexture>, f->view[a]->tex);
            const VkClearDepthStencilValue *cv = (uint32_t)a < bi->clearValueCount ? &bi->pClearValues[a].depthStencil : NULL;
            if (dt.pixelFormat != MTLPixelFormatStencil8) {
                rp.depthAttachment.texture = dt;
                rp.depthAttachment.loadAction = load_of(p->att[a].load);
                rp.depthAttachment.storeAction = store_of(p->att[a].store);
                if (cv) rp.depthAttachment.clearDepth = cv->depth;
            }
            if (has_stencil(dt.pixelFormat)) {
                rp.stencilAttachment.texture = dt;
                rp.stencilAttachment.loadAction = load_of(p->att[a].stencil_load);
                rp.stencilAttachment.storeAction = store_of(p->att[a].stencil_store);
                if (cv) rp.stencilAttachment.clearStencil = cv->stencil;
            }
            used++;
        }
        if (!used) {
            rp.renderTargetWidth = MAX(f->w, 1u); rp.renderTargetHeight = MAX(f->h, 1u);
            rp.defaultRasterSampleCount = 1;
        }
        void *rn_vis_buffer(void);
        if (rn_vis_buffer()) {   // occlusion queries count into it (rn_query.m)
            rp.visibilityResultBuffer = (__bridge id<MTLBuffer>)rn_vis_buffer();
            rp.visibilityResultType = MTLVisibilityResultTypeAccumulate;
        }
        cmd->pend_rp = RN_RETAIN(rp);
        cmd->enc_kind = RN_ENC_RENDER;
        cmd->rs.valid = false;
        id<MTLTexture> t0 = rp.colorAttachments[0].texture ?: dt;
        cmd->rt_w = t0 ? (uint32_t)t0.width : f->w;
        cmd->rt_h = t0 ? (uint32_t)t0.height : f->h;
        for (int i = 0; i < 8; i++) cmd->rt_color[i] = (uint32_t)rp.colorAttachments[i].texture.pixelFormat;
        cmd->rt_depth = (uint32_t)rp.depthAttachment.texture.pixelFormat;
        cmd->rt_stencil = (uint32_t)rp.stencilAttachment.texture.pixelFormat;
        cmd->rt_samples = t0 ? (uint32_t)t0.sampleCount : 1;
        cmd->dbg_draws = cmd->dbg_skipped = 0; cmd->dbg_clear = 0; cmd->dbg_depth = (__bridge void *)dt;
        for (int i = 0; i < 8; i++) {
            cmd->dbg_tex[i] = (__bridge void *)rp.colorAttachments[i].texture;
            if (rp.colorAttachments[i].loadAction == MTLLoadActionClear) cmd->dbg_clear |= 1 << i;
        }
    }
}
// vkCmdEndRenderPass(cmd)
void I_vulkan_1_dll_vkCmdEndRenderPass(CPU *c) {
    RnCmd *cmd = PTR(A0);
    if (cmd && cmd->enc_kind == RN_ENC_RENDER) rn_enc_end(cmd);
}

// ================================================================ bound state
void rn_vk_bind_pipeline(RnCmd *cmd, uint32_t bp, void *pipe) {
    vk_of(cmd)->pipe[bp == VK_PIPELINE_BIND_POINT_COMPUTE ? BP_COMP : BP_GFX] = pipe;
}
// vkCmdBindDescriptorSets' sets from `first`, and its dynamic offsets: they go, in order, to the dynamic buffers of
// those sets by binding number and array element
void rn_vk_bind_sets(RnCmd *cmd, uint32_t bp, uint32_t first, uint32_t n, const uint64_t *sets, uint32_t ndyn, const uint32_t *dyn) {
    RnVk *vk = vk_of(cmd);
    int b = bp == VK_PIPELINE_BIND_POINT_COMPUTE ? BP_COMP : BP_GFX;
    uint32_t d = 0;
    for (uint32_t i = 0; i < n && first + i < RN_SETS; i++) {
        uint32_t s = first + i;
        RnSet *set = (RnSet *)(uintptr_t)sets[i];
        vk->sets[b][s] = set;
        memset(vk->dyn[b][s], 0, sizeof vk->dyn[b][s]);
        if (!set) continue;
        const RnSetLayout *l = set->layout;
        for (uint32_t k = 0; k < l->nbind; k++) {
            VkDescriptorType t = l->bind[k].descriptorType;
            if (t != VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC && t != VK_DESCRIPTOR_TYPE_STORAGE_BUFFER_DYNAMIC) continue;
            for (uint32_t e = 0; e < l->bind[k].descriptorCount; e++) {
                uint32_t slot = l->first[k] + e;
                uint32_t off = d < ndyn && dyn ? dyn[d] : 0; d++;
                if (slot < MAX_DYN) vk->dyn[b][s][slot] = off;
            }
        }
    }
    if (d != ndyn) { static int said; if (said++ < 8) RN_LOG("bind sets: %u dynamic offsets given, %u dynamic buffers\n", ndyn, d); }
}
// vkCmdBindPipeline(cmd, bindPoint, pipeline)
void I_vulkan_1_dll_vkCmdBindPipeline(CPU *c) { RnCmd *cmd = PTR(A0); if (cmd) rn_vk_bind_pipeline(cmd, (uint32_t)A1, PTR(A2)); }
// vkCmdBindDescriptorSets(cmd, bindPoint, layout, first, count, sets, dynamicCount, dynamicOffsets)
void I_vulkan_1_dll_vkCmdBindDescriptorSets(CPU *c) {
    RnCmd *cmd = PTR(A0);
    if (cmd) rn_vk_bind_sets(cmd, (uint32_t)A1, (uint32_t)A3, (uint32_t)AN(4), PTR(AN(5)), (uint32_t)AN(6), AN(6) ? PTR(AN(7)) : NULL);
}
// vkCmdBindVertexBuffers(cmd, first, count, buffers, offsets)
void I_vulkan_1_dll_vkCmdBindVertexBuffers(CPU *c) {
    RnCmd *cmd = PTR(A0);
    if (!cmd) return;
    RnVk *vk = vk_of(cmd);
    uint32_t first = (uint32_t)A1, n = (uint32_t)A2;
    const uint64_t *b = PTR(A3); const uint64_t *o = PTR(AN(4));
    for (uint32_t i = 0; i < n && first + i < MAX_VB; i++) { vk->vb[first + i] = (RnBuffer *)(uintptr_t)b[i]; vk->vb_off[first + i] = o[i]; }
}
// vkCmdBindIndexBuffer(cmd, buffer, offset, type)
void I_vulkan_1_dll_vkCmdBindIndexBuffer(CPU *c) {
    RnCmd *cmd = PTR(A0);
    if (!cmd) return;
    RnVk *vk = vk_of(cmd);
    vk->ib = PTR(A1); vk->ib_off = A2; vk->ib32 = (uint32_t)A3 == VK_INDEX_TYPE_UINT32;
}
// vkCmdSetViewport(cmd, first, count, viewports) / vkCmdSetScissor(cmd, first, count, rects): viewport 0 only
void I_vulkan_1_dll_vkCmdSetViewport(CPU *c) {
    RnCmd *cmd = PTR(A0);
    if (cmd && (uint32_t)A1 == 0 && (uint32_t)A2) { RnVk *vk = vk_of(cmd); vk->vp = *(const VkViewport *)PTR(A3); vk->have_vp = true; }
}
void I_vulkan_1_dll_vkCmdSetScissor(CPU *c) {
    RnCmd *cmd = PTR(A0);
    if (cmd && (uint32_t)A1 == 0 && (uint32_t)A2) { RnVk *vk = vk_of(cmd); vk->sc = *(const VkRect2D *)PTR(A3); vk->have_sc = true; }
}
// vkCmdSetStencilCompareMask / vkCmdSetStencilReference(cmd, faceMask, value): both faces alike
void I_vulkan_1_dll_vkCmdSetStencilCompareMask(CPU *c) { RnCmd *cmd = PTR(A0); if (cmd) vk_of(cmd)->cmask = (uint32_t)A2 & 0xff; }
void I_vulkan_1_dll_vkCmdSetStencilReference(CPU *c) { RnCmd *cmd = PTR(A0); if (cmd) vk_of(cmd)->sref = (uint32_t)A2 & 0xff; }
// vkCmdSetDepthBias(cmd, constant, clamp, slope): floats in xmm1..xmm3
void I_vulkan_1_dll_vkCmdSetDepthBias(CPU *c) {
    RnCmd *cmd = PTR(A0);
    if (!cmd) return;
    RnVk *vk = vk_of(cmd);
    memcpy(&vk->bias_const, &c->xmm[1], 4); memcpy(&vk->bias_clamp, &c->xmm[2], 4); memcpy(&vk->bias_slope, &c->xmm[3], 4);
}

// ================================================================ descriptor sets -> argument buffers
typedef struct Uses { id<MTLResource> __unsafe_unretained r[256]; uint32_t n; id<MTLResource> __unsafe_unretained w[64]; uint32_t nw; } Uses;
static void use(Uses *u, id<MTLResource> __unsafe_unretained r, bool write) {
    if (!u || !r) return;
    if (write) { if (u->nw < 64) u->w[u->nw++] = r; return; }
    for (uint32_t i = u->n; i-- > 0 && i + 8 >= u->n;) if (u->r[i] == r) return;
    if (u->n < 256) u->r[u->n++] = r;
}
static uint64_t buffer_address(const RnSlot *s, uint32_t dyn, Uses *u, bool write) {
    RnBuffer *b = s->obj;
    if (!b || !b->mtl) return 0;
    id<MTLBuffer> __unsafe_unretained m = (__bridge id<MTLBuffer>)b->mtl;
    if (b->gpu_of != b->mtl) { b->gpu = m.gpuAddress; b->gpu_of = b->mtl; }
    use(u, m, write);
    return b->gpu + b->offset + s->offset + dyn;
}
static uint64_t texture_id(const RnSlot *s, Uses *u, bool write) {
    RnImageView *v = s->obj;
    if (!v || !v->tex) return 0;
    id<MTLTexture> __unsafe_unretained t = (__bridge id<MTLTexture>)v->tex;
    if (v->rid_of != v->tex) { v->rid = t.gpuResourceID._impl; v->rid_of = v->tex; }
    use(u, t, write);
    return v->rid;
}
static uint64_t sampler_id(const RnSlot *s) {
    RnSampler *sm = s->sampler;
    if (!sm || !sm->mtl) return 0;
    if (sm->rid_of != sm->mtl) { sm->rid = ((__bridge id<MTLSamplerState>)sm->mtl).gpuResourceID._impl; sm->rid_of = sm->mtl; }
    return sm->rid;
}
static void encode_set(uint8_t *cpu, const RnShaderInfo *si, uint32_t s, RnSet *set, const uint32_t *dyn, Uses *u) {
    const RnSetLayout *l = set->layout;
    for (uint32_t f = 0; f < si->nfield; f++) {
        const RnField *fl = &si->field[f];
        if (fl->set != s) continue;
        uint64_t *out = (uint64_t *)(cpu + fl->offset);
        uint32_t base = rn_slot_of(l, fl->binding, 0, set->nslot), k = 0;
        if (base != UINT32_MAX) {
            uint32_t n = MIN(fl->count, set->nslot - base);
            const RnSlot *sl = &set->slot[base];
            switch (fl->kind) {
            case 'b': case 'B':
                for (; k < n; k++) out[k] = buffer_address(&sl[k], base + k < MAX_DYN ? dyn[base + k] : 0, u, fl->kind == 'B');
                break;
            case 's': for (; k < n; k++) out[k] = sampler_id(&sl[k]); break;
            default: for (; k < n; k++) out[k] = texture_id(&sl[k], u, fl->kind == 'w'); break;
            }
        }
        for (; k < fl->count; k++) out[k] = 0;
    }
}
// a stage's sets: each one the shader uses, encoded into the ring and bound at the shader's buffer index
static void bind_sets(void *enc, RnCmd *cmd, const RnShaderInfo *si, int stage, int bp, Uses *u) {
    RnVk *vk = cmd->vk;
    id<MTLBuffer> __unsafe_unretained ring = (__bridge id<MTLBuffer>)rn_ring_buffer();
    for (uint32_t s = 0; s < RN_SETS; s++) {
        if (si->set_index[s] < 0 || !si->set_size[s]) continue;
        uint8_t *cpu;
        uint64_t gpu = rn_ring_gpu(si->set_size[s], &cpu);
        if (!ring) ring = (__bridge id<MTLBuffer>)rn_ring_buffer();
        memset(cpu, 0, si->set_size[s]);
        RnSet *set = vk->sets[bp][s];
        if (set) encode_set(cpu, si, s, set, vk->dyn[bp][s], rn_m4 ? NULL : u);
        if (rn_m4) rn_bind_address(enc, cmd->at, stage, gpu, (uint32_t)si->set_index[s]);
        else rn_bind_buffer(enc, cmd->at, stage, ring, gpu - ring.gpuAddress, (uint32_t)si->set_index[s]);
    }
    if (si->push_index >= 0) { static int said; if (said++ < 4) RN_LOG("a shader with push constants: not set (DOOM 2016 has none)\n"); }
}

// ================================================================ draws
// the pipeline's depth-stencil state with the dynamic compare mask (the write mask is the pipeline's own)
static void *dss_for(RnPipeline *p, uint32_t mask) {
    if (!p->dss_mask) return p->dss;
    mask &= 0xff;
    void *s = atomic_load_explicit(&p->dss_mask[mask], memory_order_acquire);
    if (s) return s;
    @autoreleasepool {
        MTLDepthStencilDescriptor *dd = [RN_OBJ(MTLDepthStencilDescriptor *, p->dsd) copy];
        MTLStencilDescriptor *f = [dd.frontFaceStencil copy], *b = [dd.backFaceStencil copy];
        f.readMask = b.readMask = mask;
        dd.frontFaceStencil = f; dd.backFaceStencil = b;
        void *made = RN_RETAIN([RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newDepthStencilStateWithDescriptor:dd]);
        void *expected = NULL;
        if (!atomic_compare_exchange_strong(&p->dss_mask[mask], &expected, made)) { RN_RELEASE(made); return expected; }
        return made;
    }
}
// everything a draw needs set on the render encoder; NULL: the draw is skipped
static id<MTLRenderCommandEncoder> draw_begin(RnCmd *cmd, RnPipeline **pp) {
    RnVk *vk = cmd->vk;
    if (!vk || cmd->enc_kind != RN_ENC_RENDER) { st.no_pass++; return nil; }
    RnPipeline *p = vk->pipe[BP_GFX];
    if (!p || !p->mtl || p->compute) { st.no_pipe++; cmd->dbg_skipped++; return nil; }
    id<MTLRenderCommandEncoder> __unsafe_unretained e = RN_OBJ(id<MTLRenderCommandEncoder>, rn_render_enc(cmd));
    if (!e) { st.no_pass++; return nil; }
    __typeof__(cmd->rs) *rs = &cmd->rs;
    bool all = !rs->valid; rs->valid = true;
    if (all) vk->ring_declared = NULL;
    if (all || rs->pipe != p->mtl) { [e setRenderPipelineState:RN_OBJ(id<MTLRenderPipelineState>, p->mtl)]; rs->pipe = p->mtl; }
    void *dss = dss_for(p, vk->cmask);
    if (all || rs->dss != dss) { [e setDepthStencilState:RN_OBJ(id<MTLDepthStencilState>, dss)]; rs->dss = dss; }
    uint32_t raster = (uint32_t)p->cull | (uint32_t)p->ccw << 4 | (uint32_t)p->clip << 5 | (uint32_t)p->fill_lines << 6;
    if (all || rs->raster != raster) {
        [e setCullMode:(MTLCullMode)p->cull];
        [e setFrontFacingWinding:p->ccw ? MTLWindingCounterClockwise : MTLWindingClockwise];
        [e setDepthClipMode:p->clip ? MTLDepthClipModeClip : MTLDepthClipModeClamp];
        [e setTriangleFillMode:p->fill_lines ? MTLTriangleFillModeLines : MTLTriangleFillModeFill];
        rs->raster = raster;
    }
    // viewport (as the engine gives it: the shaders flip y, tools/shaders.py) and scissor, clamped to the targets
    VkViewport v = vk->have_vp ? vk->vp : (VkViewport){0, 0, (float)cmd->rt_w, (float)cmd->rt_h, 0, 1};
    int32_t vp[4] = {(int32_t)v.x, (int32_t)v.y, (int32_t)v.width, (int32_t)v.height};
    if (all || memcmp(rs->vp, vp, sizeof vp)) {
        [e setViewport:(MTLViewport){v.x, v.y, v.width, v.height, v.minDepth, v.maxDepth}];
        memcpy(rs->vp, vp, sizeof vp);
    }
    VkRect2D r = vk->have_sc ? vk->sc : (VkRect2D){{0, 0}, {cmd->rt_w, cmd->rt_h}};
    int32_t sx = MIN(MAX(r.offset.x, 0), (int32_t)cmd->rt_w), sy = MIN(MAX(r.offset.y, 0), (int32_t)cmd->rt_h);
    int32_t sw = MAX(MIN((int32_t)r.extent.width, (int32_t)cmd->rt_w - sx), 0), sh = MAX(MIN((int32_t)r.extent.height, (int32_t)cmd->rt_h - sy), 0);
    if (!sw || !sh) { cmd->dbg_skipped++; return nil; }
    int32_t sc[4] = {sx, sy, sw, sh};
    if (all || memcmp(rs->sc, sc, sizeof sc)) {
        [e setScissorRect:(MTLScissorRect){(NSUInteger)sx, (NSUInteger)sy, (NSUInteger)sw, (NSUInteger)sh}];
        memcpy(rs->sc, sc, sizeof sc);
    }
    float bias[2] = {p->depth_bias ? vk->bias_const : 0, p->depth_bias ? vk->bias_slope : 0};
    if (all || memcmp(rs->bias, bias, sizeof bias)) { [e setDepthBias:bias[0] slopeScale:bias[1] clamp:p->depth_bias ? vk->bias_clamp : 0]; memcpy(rs->bias, bias, sizeof bias); }
    if (all || rs->sref != vk->sref) { [e setStencilReferenceValue:vk->sref]; rs->sref = vk->sref; }
    if (p->blend_const) [e setBlendColorRed:p->blend[0] green:p->blend[1] blue:p->blend[2] alpha:p->blend[3]];
    // vertex buffers at RN_VB_INDEX(binding)
    for (int i = 0; i < MAX_VB; i++) {
        RnBuffer *b = vk->vb[i];
        if (!b || !b->mtl) continue;
        id<MTLBuffer> __unsafe_unretained m = (__bridge id<MTLBuffer>)b->mtl;
        if (rn_m4) {
            if (b->gpu_of != b->mtl) { b->gpu = m.gpuAddress; b->gpu_of = b->mtl; }
            rn_bind_address((__bridge void *)e, cmd->at, RN_VERT, b->gpu + b->offset + vk->vb_off[i], RN_VB_INDEX(i));
        } else [e setVertexBuffer:m offset:b->offset + vk->vb_off[i] atIndex:RN_VB_INDEX(i)];
    }
    if (p->zero_vb) {   // RN_ZERO_VB: 16 zero bytes, made once
        static id<MTLBuffer> zero; static dispatch_once_t once;
        dispatch_once(&once, ^{
            zero = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newBufferWithLength:64 options:MTLResourceStorageModeShared];
            if (rn_m4) { rn_resident((__bridge void *)zero, true); rn_resident_commit(); }
        });
        if (rn_m4) rn_bind_address((__bridge void *)e, cmd->at, RN_VERT, zero.gpuAddress, RN_ZERO_VB);
        else [e setVertexBuffer:zero offset:0 atIndex:RN_ZERO_VB];
    }
    // descriptor sets
    Uses u = {0};
    if (p->stage[RN_VERT]) bind_sets((__bridge void *)e, cmd, p->stage[RN_VERT], RN_VERT, BP_GFX, &u);
    if (p->stage[RN_FRAG]) bind_sets((__bridge void *)e, cmd, p->stage[RN_FRAG], RN_FRAG, BP_GFX, &u);
    if (!rn_m4) {
        MTLRenderStages both = MTLRenderStageVertex | MTLRenderStageFragment;
        if (u.n) [e useResources:u.r count:u.n usage:MTLResourceUsageRead stages:both];
        if (u.nw) [e useResources:u.w count:u.nw usage:MTLResourceUsageRead | MTLResourceUsageWrite stages:both];
        if (vk->ring_declared != (__bridge void *)e) {
            [e useResource:(__bridge id<MTLBuffer>)rn_ring_buffer() usage:MTLResourceUsageRead stages:both];
            vk->ring_declared = (__bridge void *)e;
        }
    }
    *pp = p;
    return e;
}
static void draw_count(void) {
    if (++st.draws % 100000 == 0)
        RN_LOG("draws: %llu (skipped: %llu outside a pass, %llu without a pipeline), dispatches %llu, copies %llu\n",
               (unsigned long long)st.draws, (unsigned long long)st.no_pass, (unsigned long long)st.no_pipe,
               (unsigned long long)st.dispatches, (unsigned long long)st.copies);
}
// vkCmdDrawIndexed(cmd, indexCount, instanceCount, firstIndex, vertexOffset, firstInstance)
void I_vulkan_1_dll_vkCmdDrawIndexed(CPU *c) {
    RnCmd *cmd = PTR(A0);
    uint32_t count = (uint32_t)A1, inst = (uint32_t)A2, first = (uint32_t)A3;
    int32_t vofs = (int32_t)AN(4); uint32_t finst = (uint32_t)AN(5);
    if (!cmd || !count || !inst) return;
    RnVk *vk = cmd->vk;
    if (!vk || !vk->ib || !vk->ib->mtl) return;
    @autoreleasepool {
        RnPipeline *p;
        id<MTLRenderCommandEncoder> __unsafe_unretained e = draw_begin(cmd, &p);
        if (!e) return;
        id<MTLBuffer> __unsafe_unretained ibm = RN_OBJ(id<MTLBuffer>, vk->ib->mtl);
        MTLIndexType it = vk->ib32 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16;
        uint64_t start = vk->ib->offset + vk->ib_off + (uint64_t)first * (vk->ib32 ? 4 : 2);
        if (rn_m4) {
            id<MTL4RenderCommandEncoder> __unsafe_unretained e4 = (__bridge id<MTL4RenderCommandEncoder>)(__bridge void *)e;
            uint64_t len = ibm.length > start ? ibm.length - start : 0;
            [e4 drawIndexedPrimitives:(MTLPrimitiveType)p->prim indexCount:count indexType:it indexBuffer:ibm.gpuAddress + start
                    indexBufferLength:len instanceCount:inst baseVertex:vofs baseInstance:finst];
        } else
            [e drawIndexedPrimitives:(MTLPrimitiveType)p->prim indexCount:count indexType:it indexBuffer:ibm indexBufferOffset:start
                       instanceCount:inst baseVertex:vofs baseInstance:finst];
        cmd->dbg_draws++;
    }
    draw_count();
}
// vkCmdDrawIndexedIndirect(cmd, buffer, offset, drawCount, stride): Metal's indexed indirect arguments are laid out
// as VkDrawIndexedIndirectCommand, one draw each
void I_vulkan_1_dll_vkCmdDrawIndexedIndirect(CPU *c) {
    RnCmd *cmd = PTR(A0);
    RnBuffer *ind = PTR(A1); uint64_t off = A2; uint32_t n = (uint32_t)A3, stride = (uint32_t)AN(4);
    if (!cmd || !ind || !ind->mtl || !n) return;
    RnVk *vk = cmd->vk;
    if (!vk || !vk->ib || !vk->ib->mtl) return;
    @autoreleasepool {
        RnPipeline *p;
        id<MTLRenderCommandEncoder> __unsafe_unretained e = draw_begin(cmd, &p);
        if (!e) return;
        id<MTLBuffer> __unsafe_unretained ibm = RN_OBJ(id<MTLBuffer>, vk->ib->mtl), im = RN_OBJ(id<MTLBuffer>, ind->mtl);
        MTLIndexType it = vk->ib32 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16;
        uint64_t start = vk->ib->offset + vk->ib_off;
        if (!stride) stride = sizeof(VkDrawIndexedIndirectCommand);
        if (!rn_m4) [e useResource:im usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
        for (uint32_t i = 0; i < n; i++) {
            uint64_t at = ind->offset + off + (uint64_t)i * stride;
            if (rn_m4) {
                id<MTL4RenderCommandEncoder> __unsafe_unretained e4 = (__bridge id<MTL4RenderCommandEncoder>)(__bridge void *)e;
                uint64_t len = ibm.length > start ? ibm.length - start : 0;
                [e4 drawIndexedPrimitives:(MTLPrimitiveType)p->prim indexType:it indexBuffer:ibm.gpuAddress + start indexBufferLength:len
                           indirectBuffer:im.gpuAddress + at];
            } else
                [e drawIndexedPrimitives:(MTLPrimitiveType)p->prim indexType:it indexBuffer:ibm indexBufferOffset:start
                          indirectBuffer:im indirectBufferOffset:at];
        }
        cmd->dbg_draws += n;
    }
    draw_count();
}

// ================================================================ compute and copies
// an encoder of this kind open on cmd (the open one if it is that kind)
static void *encoder(RnCmd *cmd, int kind) {
    if ((cmd->enc || cmd->pend_rp) && cmd->enc_kind != kind) rn_enc_end(cmd);
    if (!cmd->enc) {
        cmd->enc = rn_cb_encoder(cmd->mtl, kind, nil, cmd->at);
        if (!cmd->enc) return NULL;
        cmd->enc_kind = kind;
        cmd->rs.valid = false;
        if (cmd->vk) cmd->vk->ring_declared = NULL;
        rn_order_begin(cmd->enc, kind);
        cmd->dbg_draws = cmd->dbg_skipped = 0; memset(cmd->dbg_tex, 0, sizeof cmd->dbg_tex); cmd->dbg_depth = NULL;
    }
    return cmd->enc;
}
// vkCmdDispatch(cmd, x, y, z)
void I_vulkan_1_dll_vkCmdDispatch(CPU *c) {
    RnCmd *cmd = PTR(A0);
    uint32_t gx = (uint32_t)A1, gy = (uint32_t)A2, gz = (uint32_t)A3;
    if (!cmd || !cmd->mtl || !cmd->vk || !gx || !gy || !gz) return;
    RnPipeline *p = cmd->vk->pipe[BP_COMP];
    if (!p || !p->compute || !p->mtl || !p->stage[RN_COMP]) { st.no_pipe++; return; }
    @autoreleasepool {
        id<MTLComputeCommandEncoder> __unsafe_unretained e = RN_OBJ(id<MTLComputeCommandEncoder>, encoder(cmd, RN_ENC_COMPUTE));
        if (!e) return;
        [e setComputePipelineState:RN_OBJ(id<MTLComputePipelineState>, p->mtl)];
        Uses u = {0};
        bind_sets((__bridge void *)e, cmd, p->stage[RN_COMP], RN_COMP, BP_COMP, &u);
        if (!rn_m4) {
            if (u.n) [e useResources:u.r count:u.n usage:MTLResourceUsageRead];
            if (u.nw) [e useResources:u.w count:u.nw usage:MTLResourceUsageRead | MTLResourceUsageWrite];
            [e useResource:(__bridge id<MTLBuffer>)rn_ring_buffer() usage:MTLResourceUsageRead];
        }
        const uint32_t *wg = p->stage[RN_COMP]->wg;
        [e dispatchThreadgroups:MTLSizeMake(gx, gy, gz) threadsPerThreadgroup:MTLSizeMake(MAX(wg[0], 1u), MAX(wg[1], 1u), MAX(wg[2], 1u))];
    }
    st.dispatches++;
}
// Copies go on a blit encoder (Metal 4: a compute encoder, which has the same copy methods); `id` so one call serves both.
// vkCmdCopyBuffer(cmd, src, dst, count, VkBufferCopy*)
void I_vulkan_1_dll_vkCmdCopyBuffer(CPU *c) {
    RnCmd *cmd = PTR(A0);
    RnBuffer *s = PTR(A1), *d = PTR(A2);
    const VkBufferCopy *r = PTR(AN(4));
    if (!cmd || !cmd->mtl || !s || !d || !s->mtl || !d->mtl) return;
    @autoreleasepool {
        id e = (__bridge id)encoder(cmd, RN_ENC_BLIT);
        if (!e) return;
        for (uint32_t i = 0; i < (uint32_t)A3; i++)
            [e copyFromBuffer:RN_OBJ(id<MTLBuffer>, s->mtl) sourceOffset:s->offset + r[i].srcOffset
                     toBuffer:RN_OBJ(id<MTLBuffer>, d->mtl) destinationOffset:d->offset + r[i].dstOffset size:r[i].size];
    }
    st.copies++;
}
// a buffer <-> image region's row and image pitches (bufferRowLength / ImageHeight are in texels, 0: tightly packed)
static void pitches(const RnImage *im, const VkBufferImageCopy *r, NSUInteger *row, NSUInteger *img) {
    uint32_t bw, bh, bytes = 4;
    rn_block_of(im->format, &bw, &bh, &bytes);
    uint32_t w = r->bufferRowLength ? r->bufferRowLength : r->imageExtent.width;
    uint32_t h = r->bufferImageHeight ? r->bufferImageHeight : r->imageExtent.height;
    *row = (NSUInteger)((w + bw - 1) / bw) * bytes;
    *img = *row * ((h + bh - 1) / bh);
}
static MTLBlitOption aspect_option(const RnImage *im, VkImageAspectFlags a) {
    if (!has_stencil((MTLPixelFormat)im->format)) return MTLBlitOptionNone;
    return a == VK_IMAGE_ASPECT_STENCIL_BIT ? MTLBlitOptionStencilFromDepthStencil : a == VK_IMAGE_ASPECT_DEPTH_BIT ? MTLBlitOptionDepthFromDepthStencil : MTLBlitOptionNone;
}
// vkCmdCopyBufferToImage(cmd, buffer, image, layout, count, VkBufferImageCopy*)
void I_vulkan_1_dll_vkCmdCopyBufferToImage(CPU *c) {
    RnCmd *cmd = PTR(A0);
    RnBuffer *b = PTR(A1); RnImage *im = PTR(A2);
    const VkBufferImageCopy *r = PTR(AN(5));
    if (!cmd || !cmd->mtl || !b || !b->mtl || !im || !im->tex) return;
    @autoreleasepool {
        id e = (__bridge id)encoder(cmd, RN_ENC_BLIT);
        if (!e) return;
        id<MTLTexture> t = RN_OBJ(id<MTLTexture>, im->tex);
        for (uint32_t i = 0; i < (uint32_t)AN(4); i++) {
            NSUInteger row, img; pitches(im, &r[i], &row, &img);
            uint32_t layers = MAX(r[i].imageSubresource.layerCount, 1u);
            for (uint32_t l = 0; l < layers; l++)
                [e copyFromBuffer:RN_OBJ(id<MTLBuffer>, b->mtl) sourceOffset:b->offset + r[i].bufferOffset + (uint64_t)l * img * r[i].imageExtent.depth
                 sourceBytesPerRow:row sourceBytesPerImage:img
                        sourceSize:MTLSizeMake(r[i].imageExtent.width, r[i].imageExtent.height, MAX(r[i].imageExtent.depth, 1u))
                         toTexture:t destinationSlice:r[i].imageSubresource.baseArrayLayer + l destinationLevel:r[i].imageSubresource.mipLevel
                 destinationOrigin:MTLOriginMake(r[i].imageOffset.x, r[i].imageOffset.y, r[i].imageOffset.z)
                           options:aspect_option(im, r[i].imageSubresource.aspectMask)];   // (MTL4 compute encoders have it too)
        }
    }
    st.copies++;
}
// vkCmdCopyImageToBuffer(cmd, image, layout, buffer, count, VkBufferImageCopy*)
void I_vulkan_1_dll_vkCmdCopyImageToBuffer(CPU *c) {
    RnCmd *cmd = PTR(A0);
    RnImage *im = PTR(A1); RnBuffer *b = PTR(A3);
    const VkBufferImageCopy *r = PTR(AN(5));
    if (!cmd || !cmd->mtl || !b || !b->mtl || !im || !im->tex) return;
    @autoreleasepool {
        id e = (__bridge id)encoder(cmd, RN_ENC_BLIT);
        if (!e) return;
        id<MTLTexture> t = RN_OBJ(id<MTLTexture>, im->tex);
        for (uint32_t i = 0; i < (uint32_t)AN(4); i++) {
            NSUInteger row, img; pitches(im, &r[i], &row, &img);
            uint32_t layers = MAX(r[i].imageSubresource.layerCount, 1u);
            for (uint32_t l = 0; l < layers; l++)
                [e copyFromTexture:t sourceSlice:r[i].imageSubresource.baseArrayLayer + l sourceLevel:r[i].imageSubresource.mipLevel
                      sourceOrigin:MTLOriginMake(r[i].imageOffset.x, r[i].imageOffset.y, r[i].imageOffset.z)
                        sourceSize:MTLSizeMake(r[i].imageExtent.width, r[i].imageExtent.height, MAX(r[i].imageExtent.depth, 1u))
                          toBuffer:RN_OBJ(id<MTLBuffer>, b->mtl) destinationOffset:b->offset + r[i].bufferOffset + (uint64_t)l * img * r[i].imageExtent.depth
            destinationBytesPerRow:row destinationBytesPerImage:img options:aspect_option(im, r[i].imageSubresource.aspectMask)];
        }
    }
    st.copies++;
}

// ---- queries: occlusion counts samples (rn_query.m); pipeline statistics are not counted (results read 0) ----
void rn_query_begin(RnCmd *cmd, void *pool, uint32_t q);
void rn_query_end(RnCmd *cmd, void *pool, uint32_t q);
// vkCmdBeginQuery(cmd, pool, query, flags)
void I_vulkan_1_dll_vkCmdBeginQuery(CPU *c) { rn_query_begin(PTR(A0), PTR(A1), (uint32_t)A2); }
// vkCmdEndQuery(cmd, pool, query)
void I_vulkan_1_dll_vkCmdEndQuery(CPU *c) { rn_query_end(PTR(A0), PTR(A1), (uint32_t)A2); }

// ================================================================ swap chain
// The images are textures of ours the engine renders into; vkQueuePresentKHR copies the presented one into the window
// layer's next drawable.
#define SWAP_MAX 3
typedef struct RnVkSwap { RnImage *img[SWAP_MAX]; uint32_t n, next; void *layer; VkExtent2D extent; } RnVkSwap;
// vkCreateSwapchainKHR(device, VkSwapchainCreateInfoKHR*, alloc, *swapchain)
void I_vulkan_1_dll_vkCreateSwapchainKHR(CPU *c) {
    const VkSwapchainCreateInfoKHR *ci = PTR(A1);
    RnSurface *sf = (RnSurface *)(uintptr_t)ci->surface;
    MTLPixelFormat pf = (MTLPixelFormat)rn_mtl_format(ci->imageFormat);
    if (pf != MTLPixelFormatBGRA8Unorm && pf != MTLPixelFormatBGRA8Unorm_sRGB && pf != MTLPixelFormatRGB10A2Unorm) pf = MTLPixelFormatBGRA8Unorm;
    RnVkSwap *s = calloc(1, sizeof *s);
    s->n = MIN(MAX(ci->minImageCount, 2u), (uint32_t)SWAP_MAX);
    s->extent = ci->imageExtent;
    s->layer = sf ? sf->layer : NULL;
    @autoreleasepool {
        CAMetalLayer *layer = (__bridge CAMetalLayer *)s->layer;
        if (layer) {
            layer.device = RN_OBJ(id<MTLDevice>, rn_gpu.mtl);
            layer.pixelFormat = pf;
            layer.framebufferOnly = NO;
            layer.drawableSize = CGSizeMake(ci->imageExtent.width, ci->imageExtent.height);
            layer.maximumDrawableCount = 3;
            layer.displaySyncEnabled = ci->presentMode == VK_PRESENT_MODE_FIFO_KHR || ci->presentMode == VK_PRESENT_MODE_FIFO_RELAXED_KHR;
        }
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:ci->imageExtent.width
                                                                                    height:ci->imageExtent.height mipmapped:NO];
        d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        d.storageMode = MTLStorageModePrivate;
        if (rn_untracked()) d.hazardTrackingMode = MTLHazardTrackingModeUntracked;
        for (uint32_t i = 0; i < s->n; i++) {
            RnImage *im = calloc(1, sizeof *im);
            im->ci = (VkImageCreateInfo){ .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D,
                .format = ci->imageFormat, .extent = { ci->imageExtent.width, ci->imageExtent.height, 1 }, .mipLevels = 1,
                .arrayLayers = 1, .samples = VK_SAMPLE_COUNT_1_BIT, .usage = ci->imageUsage };
            im->format = (uint32_t)pf;
            im->desc = RN_RETAIN(d);
            im->tex = RN_RETAIN([RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newTextureWithDescriptor:d]);
            im->uncounted = true;
            rn_resident(im->tex, true);
            s->img[i] = im;
        }
    }
    RN_LOG("swap chain: %u images %ux%u, format %d (Metal %lu), vsync %s\n", s->n, ci->imageExtent.width, ci->imageExtent.height,
           ci->imageFormat, (unsigned long)pf, ci->presentMode == VK_PRESENT_MODE_FIFO_KHR ? "on" : "off");
    *(uint64_t *)PTR(A3) = RN_TOKEN(s);
    RET(VK_SUCCESS);
}
// (the images may still be named by recorded command buffers and views: kept)
void I_vulkan_1_dll_vkDestroySwapchainKHR(CPU *c) { }
// vkGetSwapchainImagesKHR(device, swapchain, *count, *images)
void I_vulkan_1_dll_vkGetSwapchainImagesKHR(CPU *c) {
    RnVkSwap *s = PTR(A1);
    uint32_t *count = PTR(A2);
    if (!A3) { *count = s->n; RET(VK_SUCCESS); return; }
    uint64_t *out = PTR(A3);
    uint32_t n = MIN(*count, s->n);
    for (uint32_t i = 0; i < n; i++) out[i] = RN_TOKEN(s->img[i]);
    *count = n;
    RET(n < s->n ? VK_INCOMPLETE : VK_SUCCESS);
}
// vkAcquireNextImageKHR(device, swapchain, timeout, semaphore, fence, *index): the images go round; one is free again
// once the frame that presented it has run, which the engine's own frame fences already wait for. A fence given here
// is signaled now.
void I_vulkan_1_dll_vkAcquireNextImageKHR(CPU *c) {
    RnVkSwap *s = PTR(A1);
    RnSync *f = PTR(AN(4));
    *(uint32_t *)PTR(AN(5)) = s->next;
    s->next = (s->next + 1) % s->n;
    if (f) f->target = 0;
    RET(VK_SUCCESS);
}
// a requested screenshot (RT_INPUT_SCRIPT "shot=/path.ppm", rn_host.c): the presented image as a binary PPM, as the
// Vulkan build writes it (framework vulkan.c), so frames from the two renderers compare directly
extern char rn_shot_path[1024];
extern _Atomic int rn_shot_pending;
static void shot(void *cb, id b, id<MTLTexture> src, NSUInteger w, NSUInteger h) {
    id<MTLBuffer> buf = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newBufferWithLength:w * h * 4 options:MTLResourceStorageModeShared];
    if (rn_m4) { rn_resident((__bridge void *)buf, true); rn_resident_commit(); }
    [b copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
              toBuffer:buf destinationOffset:0 destinationBytesPerRow:w * 4 destinationBytesPerImage:w * h * 4];
    bool bgra = src.pixelFormat == MTLPixelFormatBGRA8Unorm || src.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB;
    char *path = strdup(rn_shot_path);
    rn_cb_done(cb, ^(double s0, double e0, NSError *err) {
        FILE *f = fopen(path, "wb");
        if (f) {
            fprintf(f, "P6\n%lu %lu\n255\n", (unsigned long)w, (unsigned long)h);
            const uint8_t *px = buf.contents;
            uint8_t *row = malloc(w * 3);
            for (NSUInteger y = 0; y < h; y++) {
                for (NSUInteger x = 0; x < w; x++) {
                    const uint8_t *q = px + (y * w + x) * 4;
                    row[x * 3] = q[bgra ? 2 : 0]; row[x * 3 + 1] = q[1]; row[x * 3 + 2] = q[bgra ? 0 : 2];
                }
                fwrite(row, 1, w * 3, f);
            }
            free(row); fclose(f);
        }
        RN_LOG("screenshot: %s (%lux%lu, format %lu)%s\n", path, (unsigned long)w, (unsigned long)h, (unsigned long)src.pixelFormat, f ? "" : " could not be written");
        if (rn_m4) rn_resident((__bridge void *)buf, false);
        free(path);
    });
}

// vkQueuePresentKHR(queue, VkPresentInfoKHR*)
void I_vulkan_1_dll_vkQueuePresentKHR(CPU *c) {
    const VkPresentInfoKHR *pi = PTR(A1);
    rn_capture_presents++;
    rn_dbg_frame_presented();
    for (uint32_t k = 0; k < pi->swapchainCount; k++) {
        RnVkSwap *s = (RnVkSwap *)(uintptr_t)pi->pSwapchains[k];
        uint32_t idx = pi->pImageIndices[k];
        if (!s || !s->layer || idx >= s->n) continue;
        @autoreleasepool {
            CAMetalLayer *layer = (__bridge CAMetalLayer *)s->layer;
            id<CAMetalDrawable> d = [layer nextDrawable];
            id<MTLTexture> src = RN_OBJ(id<MTLTexture>, s->img[idx]->tex);
            if (!d || !src) continue;
            void *cb = rn_cb_new();
            rn_dbg_present(cb, (__bridge void *)src);
            id b = (__bridge_transfer id)rn_cb_encoder(cb, RN_ENC_BLIT, nil, NULL);
            rn_order_begin((__bridge void *)b, RN_ENC_BLIT);
            NSUInteger w = MIN(src.width, d.texture.width), h = MIN(src.height, d.texture.height);
            [b copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
                     toTexture:d.texture destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
            if (rn_shot_pending && k == 0) { rn_shot_pending = 0; shot(cb, b, src, w, h); }
            rn_order_end((__bridge void *)b, RN_ENC_BLIT);
            [b endEncoding];
            if (rn_m4) {
                static __weak CAMetalLayer *resident_layer;
                if (resident_layer != layer) { if (@available(macOS 26.0, *)) rn_mtl_residency((__bridge void *)layer.residencySet); resident_layer = layer; }
                id<MTL4CommandQueue> q = (__bridge id<MTL4CommandQueue>)rn_mtl_queue4();
                [q waitForDrawable:d];
                rn_cb_commit(cb);
                [q signalDrawable:d];
                [d present];
            } else {
                [RN_OBJ(id<MTLCommandBuffer>, cb) presentDrawable:d];
                rn_cb_commit(cb);
            }
        }
    }
    static uint64_t frames, t0;
    uint64_t now = rn_now(); if (!t0) t0 = now;
    if (++frames % 600 == 0) { RN_LOG("present: %llu frames, %.1f fps\n", (unsigned long long)frames, 600 / ((now - t0) / 1e9)); t0 = now; }
    RET(VK_SUCCESS);
}
