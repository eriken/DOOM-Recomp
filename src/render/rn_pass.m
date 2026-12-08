// Render passes (vkCmdBeginRenderPass, rn_vk.m) open lazily: the pass descriptor waits in cmd->pend_rp until the
// first draw or clear needs an encoder (rn_render_enc), and a pass that ends with neither is encoded only if it
// clears something (rn_pass_pending_clears).
#import <Metal/Metal.h>
#include "rn.h"
#include "rn_objects.h"
#include "rn_mtl.h"

void *rn_render_enc(RnCmd *cmd) {
    if (cmd->enc || !cmd->pend_rp || cmd->enc_kind != RN_ENC_RENDER) return cmd->enc_kind == RN_ENC_RENDER ? cmd->enc : NULL;
    @autoreleasepool {
        MTLRenderPassDescriptor *rp = (__bridge_transfer MTLRenderPassDescriptor *)cmd->pend_rp; cmd->pend_rp = NULL;
        void *e = rn_cb_encoder(cmd->mtl, RN_ENC_RENDER, rp, cmd->at);
        if (!e) { static int said; if (said++ < 8) RN_LOG("pass: no encoder\n"); cmd->enc_kind = RN_ENC_NONE; return NULL; }
        cmd->enc = e;
        cmd->rs.valid = false;
        rn_order_begin(cmd->enc, RN_ENC_RENDER);
        rn_query_encoder(cmd);   // (an occlusion query open across encoders)
    }
    return cmd->enc;
}
// a deferred pass that ends: encoded only if it clears something (the clear is its whole effect)
bool rn_pass_pending_clears(RnCmd *cmd) {
    MTLRenderPassDescriptor *rp = RN_OBJ(MTLRenderPassDescriptor *, cmd->pend_rp);
    for (int i = 0; i < 8; i++) if (rp.colorAttachments[i].texture && rp.colorAttachments[i].loadAction == MTLLoadActionClear) return true;
    return (rp.depthAttachment.texture && rp.depthAttachment.loadAction == MTLLoadActionClear) ||
           (rp.stencilAttachment.texture && rp.stencilAttachment.loadAction == MTLLoadActionClear);
}
