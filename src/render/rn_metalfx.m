// DLSS -> MetalFX. The exe links NVIDIA's NGX SDK (1.6, Vulkan) statically; its entry points and the parameter
// object's methods are replaced here (tools/native.txt), so the engine's own DLSS path (r_antialiasing 2: the menu's
// quality modes, render-size selection, jitter, motion vectors) drives a MetalFX temporal scaler instead.
//
// The parameter object is a C++ NVSDK_NGX_Parameter: the engine calls its methods through the vtable (Get at slots
// 0x40..0x78) and through the SDK's helpers (NVSDK_NGX_Parameter_SetUI etc., which take the same (this, name, value)).
// Our object's vtable points at guest addresses whose functions are replaced natively: the Set helpers themselves
// and NGX-internal functions that no longer run (NGX's own init is gone).
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#include <string.h>
#include <strings.h>
#include <sys/mman.h>
#include <unistd.h>
#include "rn.h"
#include "rn_objects.h"
#include "rn_pipeline.h"
#include "rn_mtl.h"
#include "rt.h"

// ---- the parameter store ----
typedef struct { char name[64]; uint64_t v; } Kv;
typedef struct Params {
    uint64_t vtbl;          // guest: the C++ object starts with its vtable pointer
    uint32_t n; Kv kv[96];
} Params;
static uint64_t vtable[17];

static Kv *find(Params *p, const char *name, bool add) {
    for (uint32_t i = 0; i < p->n; i++) if (!strcmp(p->kv[i].name, name)) return &p->kv[i];
    if (!add || p->n == 96) return NULL;
    Kv *k = &p->kv[p->n++]; strlcpy(k->name, name, sizeof k->name); k->v = 0; return k;
}
static void set(Params *p, const char *n, uint64_t v) { Kv *k = find(p, n, true); if (k) k->v = v; }
static bool get(Params *p, const char *n, uint64_t *v) { Kv *k = find(p, n, false); if (k) *v = k->v; return k != NULL; }
static uint32_t get_u(Params *p, const char *n, uint32_t d) { uint64_t v; return get(p, n, &v) ? (uint32_t)v : d; }
static float get_f(Params *p, const char *n, float d) { uint64_t v; if (!get(p, n, &v)) return d; float f; uint32_t u = (uint32_t)v; memcpy(&f, &u, 4); return f; }
static uint64_t fbits(float f) { uint32_t u; memcpy(&u, &f, 4); return u; }

#define OK 1u
#define FAIL 0xBAD00000u
#define P ((Params *)PTR(A0))
#define NAME ((const char *)PTR(A1))

// setters (the SDK helpers, also vtable slots 0x00..0x38)
void ngx_set_ptr(CPU *c) { set(P, NAME, A2); }
void ngx_set_i(CPU *c)   { set(P, NAME, (uint32_t)A2); }
void ngx_set_ui(CPU *c)  { set(P, NAME, (uint32_t)A2); }
void ngx_set_ull(CPU *c) { set(P, NAME, A2); }
void ngx_set_f(CPU *c)   { set(P, NAME, fbits(AF(2))); }
void ngx_set_d(CPU *c)   { set(P, NAME, fbits((float)AD(2))); }   // kept as float: nothing here needs double
// getters (vtable slots 0x40..0x78): NVSDK_NGX_Result Get(this, name, T *out)
void ngx_get_ptr(CPU *c) { uint64_t v; if (get(P, NAME, &v)) { wr64(A2, v); RET(OK); } else RET(FAIL); }
void ngx_get_i(CPU *c)   { uint64_t v; if (get(P, NAME, &v)) { wr32(A2, (uint32_t)v); RET(OK); } else RET(FAIL); }
void ngx_get_ull(CPU *c) { uint64_t v; if (get(P, NAME, &v)) { wr64(A2, v); RET(OK); } else RET(FAIL); }
void ngx_get_f(CPU *c)   { uint64_t v; if (get(P, NAME, &v)) { wr32(A2, (uint32_t)v); RET(OK); } else RET(FAIL); }
void ngx_get_d(CPU *c)   { uint64_t v; if (get(P, NAME, &v)) { float f; uint32_t u = (uint32_t)v; memcpy(&f, &u, 4); double d = f; memcpy(PTR(A2), &d, 8); RET(OK); } else RET(FAIL); }
void ngx_reset(CPU *c)   { P->n = 0; }

// MetalFX's quality modes, as DLSS's: PerfQualityValue 0 MaxPerf, 1 Balanced, 2 MaxQuality, 3 UltraPerformance,
// 4 UltraQuality, 5 DLAA. Render size = output / scale.
static float mode_scale(uint32_t q) {
    switch (q) { case 0: return 2.0f; case 1: return 1.0f / 0.58f; case 2: return 1.5f; case 3: return 3.0f; case 4: return 1.3f; default: return 1.0f; }
}
// NVSDK_NGX_Result DLSSOptimalSettingsCallback(params): Width/Height (the output) + PerfQualityValue in,
// OutWidth/OutHeight (the render size), sharpness and the dynamic-resolution range out
void ngx_optimal_settings(CPU *c) {
    Params *p = P;
    uint32_t w = get_u(p, "Width", 0), h = get_u(p, "Height", 0); float s = mode_scale(get_u(p, "PerfQualityValue", 2));
    uint32_t rw = (uint32_t)(w / s + 0.5f), rh = (uint32_t)(h / s + 0.5f);
    set(p, "OutWidth", rw); set(p, "OutHeight", rh); set(p, "Sharpness", fbits(0.0f));
    set(p, "DLSS.Get.Dynamic.Max.Render.Width", rw); set(p, "DLSS.Get.Dynamic.Max.Render.Height", rh);
    set(p, "DLSS.Get.Dynamic.Min.Render.Width", rw); set(p, "DLSS.Get.Dynamic.Min.Render.Height", rh);
    RET(OK);
}
void ngx_stats(CPU *c) { set(P, "SizeInBytes", 0); RET(OK); }   // DLSSGetStatsCallback

static bool supported(void) {
    static int s = -1;
    if (s < 0) s = !getenv("RT_NO_METALFX") && [MTLFXTemporalScalerDescriptor supportsDevice:MTLCreateSystemDefaultDevice()];
    return s;
}

// ---- NGX entry points ----
// NVSDK_NGX_VULKAN_RequiredExtensions(&instCount, &instExts, &devCount, &devExts): none
void ngx_required_ext(CPU *c) { wr32(A0, 0); wr64(A1, 0); wr32(A2, 0); wr64(A3, 0); RET(OK); }
void ngx_init(CPU *c) { RET(supported() ? OK : FAIL); }
// NVSDK_NGX_VULKAN_GetCapabilityParameters(NVSDK_NGX_Parameter **out)
void ngx_get_cap_params(CPU *c) {
    if (!supported()) { RET(FAIL); return; }
    // (the statically linked NGX SDK is one block, 0x9f10 higher in the GOG build)
#define NGX(a) GA(a, (a) + 0x9f10)
    static const uint64_t slots[17] = {
        NGX(0x1422681a0), NGX(0x142267fd0), NGX(0x142267f70), NGX(0x142268080), NGX(0x1422680e0), NGX(0x142267f20), NGX(0x142268030), NGX(0x142268140),   // Set
        NGX(0x142267ec0), NGX(0x142267ec0), NGX(0x142267ec0), NGX(0x142268a70), NGX(0x142268ad0), NGX(0x142268ba0), NGX(0x142268c80), NGX(0x142268d90),   // Get
        NGX(0x142268de0) };   // Reset
    memcpy(vtable, slots, sizeof vtable);
    Params *p = calloc(1, sizeof *p); p->vtbl = G(vtable);
    set(p, "SuperSampling.Available", 1); set(p, "SuperSampling.NeedsUpdatedDriver", 0);
    set(p, "SuperSampling.MinDriverVersionMajor", 0); set(p, "SuperSampling.MinDriverVersionMinor", 0);
    set(p, "SuperSampling.FeatureInitResult", OK);
    set(p, "DLSSOptimalSettingsCallback", NGX(0x142269130)); set(p, "DLSSGetStatsCallback", NGX(0x142269210));
    wr64(A0, G(p));
    {   // the performance overlay's "DLSS : %s" (exe .rdata, 16 bytes up to the next string): MetalFX
        char *fmt = PTR(GA(0x142e4cc08ull, 0x142e56198ull));
        if (!strcmp(fmt, "DLSS : %s")) {
            uintptr_t pg = (uintptr_t)fmt & ~(uintptr_t)(getpagesize() - 1);
            if (!mprotect((void *)pg, getpagesize() * 2, PROT_READ | PROT_WRITE)) { memcpy(fmt, "MetalFX : %s", 13); mprotect((void *)pg, getpagesize() * 2, PROT_READ); }
        }
    }
    rt_log("[metalfx] NGX replaced: MetalFX temporal upscaling offered as DLSS\n");
    RET(OK);
}
void ngx_destroy_params(CPU *c) { RET(OK); }

typedef struct Feature {
    uint32_t id;            // the engine logs *(uint32_t *)handle
    uint32_t w, h, ow, oh, flags;
    __unsafe_unretained id<MTLFXTemporalScalerBase> scaler; void *scaler_obj;   // MTLFXTemporalScaler or MTL4FXTemporalScaler
    MTLPixelFormat cf, df, mf, of;
    void *tmp;              // id<MTLTexture>: our output when the engine's can't be MetalFX's (usage), or when sharpening
    void *sharp;            // id<MTLTexture>: the sharpening pass's output when the engine's isn't shader-writable
    bool tmp_readable;      // tmp can be read by the sharpening pass
} Feature;

// NVSDK_NGX_VULKAN_CreateFeature(cmd, feature, params, NVSDK_NGX_Handle **out)
void ngx_create_feature(CPU *c) {
    Params *p = (Params *)PTR(A2);
    static uint32_t ids;
    Feature *f = calloc(1, sizeof *f); f->id = ++ids;
    f->w = get_u(p, "Width", 0); f->h = get_u(p, "Height", 0); f->ow = get_u(p, "OutWidth", 0); f->oh = get_u(p, "OutHeight", 0);
    f->flags = get_u(p, "DLSS.Feature.Create.Flags", 0);
    wr64(A3, G(f));
    rt_log("[metalfx] feature %u: %ux%u -> %ux%u flags 0x%x\n", f->id, f->w, f->h, f->ow, f->oh, f->flags);
    RET(OK);
}
static void drop_scaler(Feature *f) {
    // all of it may still be in flight (Metal 4 command buffers don't retain)
    rn_defer_release(f->scaler_obj);
    if (f->tmp) rn_defer_retire(f->tmp);
    if (f->sharp) rn_defer_retire(f->sharp);
    f->scaler_obj = f->tmp = f->sharp = NULL; f->scaler = nil; f->tmp_readable = false;
}
// NVSDK_NGX_VULKAN_ReleaseFeature(handle)
void ngx_release_feature(CPU *c) { Feature *f = PTR(A0); if (f) { drop_scaler(f); free(f); } RET(OK); }

// NVSDK_NGX_Resource_VK: ImageViewInfo { VkImageView, VkImage, range (20 bytes), VkFormat @36, Width @40, Height @44 }
static id<MTLTexture> res_tex(Params *p, const char *name) {
    uint64_t r; if (!get(p, name, &r) || !r) return nil;
    RnImageView *v = PTR(rd64(r));
    return v && v->tex ? (__bridge id<MTLTexture>)v->tex : nil;
}

// ---- sharpening: the DLSS sharpness slider (the "Sharpness" evaluate parameter, 0..1) drives a pass after MetalFX,
// which has no sharpening of its own. AMD FidelityFX RCAS (FSR 1's robust contrast-adaptive sharpening, MIT): a
// 5-tap cross whose negative lobe is limited so it never rings past the neighborhood's min/max. The input is HDR
// (before tone mapping), so it is sharpened in a reversibly compressed range, c / (1 + max(c)). ----
static const char *rcas_src =
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"static float3 fwd(float3 c) { return c / (1.0 + max(max(c.r, c.g), c.b)); }\n"
"static float3 inv(float3 c) { return c / max(1.0 - max(max(c.r, c.g), c.b), 1e-4); }\n"
"kernel void rcas(texture2d<float, access::read> src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]],\n"
"                 constant float &amount [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
"    uint w = src.get_width(), h = src.get_height();\n"
"    if (p.x >= w || p.y >= h) return;\n"
"    float4 ce = src.read(p);\n"
"    float3 e = fwd(max(ce.rgb, 0.0));\n"
"    float3 b = fwd(max(src.read(uint2(p.x, p.y > 0 ? p.y - 1 : 0)).rgb, 0.0));\n"
"    float3 d = fwd(max(src.read(uint2(p.x > 0 ? p.x - 1 : 0, p.y)).rgb, 0.0));\n"
"    float3 f = fwd(max(src.read(uint2(min(p.x + 1, w - 1), p.y)).rgb, 0.0));\n"
"    float3 hh = fwd(max(src.read(uint2(p.x, min(p.y + 1, h - 1))).rgb, 0.0));\n"
"    float3 mn = min(min(b, d), min(f, hh)), mx = max(max(b, d), max(f, hh));\n"
"    float3 hitMin = min(mn, e) / (4.0 * mx + 1e-5);\n"
"    float3 hitMax = (1.0 - max(mx, e)) / (4.0 * mn - 4.0 - 1e-5);\n"
"    float3 l3 = max(-hitMin, hitMax);\n"
"    float lobe = max(-0.1875, min(max(max(l3.r, l3.g), l3.b), 0.0)) * amount;\n"
"    float3 o = (lobe * (b + d + f + hh) + e) / (4.0 * lobe + 1.0);\n"
"    dst.write(float4(inv(saturate(o)), ce.a), p);\n"
"}\n";
static id<MTLComputePipelineState> rcas_pso(id<MTLDevice> dev) {
    static id<MTLComputePipelineState> pso; static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSError *e = nil;
        id<MTLLibrary> l = [dev newLibraryWithSource:@(rcas_src) options:nil error:&e];
        if (l) pso = [dev newComputePipelineStateWithFunction:[l newFunctionWithName:@"rcas"] error:&e];
        if (!pso) rt_log("[metalfx] sharpening pass unavailable: %s\n", e.localizedDescription.UTF8String);
    });
    return pso;
}
static id<MTLTexture> new_tex(id<MTLTexture> like, MTLTextureUsage usage) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:like.pixelFormat width:like.width height:like.height mipmapped:NO];
    td.usage = usage; td.storageMode = MTLStorageModePrivate;
    if (rn_untracked()) td.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    id<MTLTexture> t = [like.device newTextureWithDescriptor:td];
    rn_resident((__bridge void *)t, true); rn_resident_commit();
    return t;
}

// NVSDK_NGX_VULKAN_EvaluateFeature(cmd, handle, params, progress callback)
void ngx_evaluate(CPU *c) {
    RnCmd *cmd = PTR(A0); Feature *f = PTR(A1); Params *p = (Params *)PTR(A2);
    if (!cmd || !cmd->mtl || !f) { RET(FAIL); return; }
    id<MTLTexture> color = res_tex(p, "Color"), out = res_tex(p, "Output"), depth = res_tex(p, "Depth"), mv = res_tex(p, "MotionVectors");
    if (!color || !out || !depth || !mv) {
        static int said; if (said++ < 4) rt_log("[metalfx] evaluate: missing input (color %p out %p depth %p mv %p)\n", (__bridge void *)color, (__bridge void *)out, (__bridge void *)depth, (__bridge void *)mv);
        RET(FAIL); return;
    }
    @autoreleasepool {
        if (f->scaler && (f->cf != color.pixelFormat || f->df != depth.pixelFormat || f->mf != mv.pixelFormat || f->of != out.pixelFormat)) drop_scaler(f);
        if (!f->scaler) {
            MTLFXTemporalScalerDescriptor *d = [MTLFXTemporalScalerDescriptor new];
            d.colorTextureFormat = color.pixelFormat; d.depthTextureFormat = depth.pixelFormat;
            d.motionTextureFormat = mv.pixelFormat; d.outputTextureFormat = out.pixelFormat;
            d.inputWidth = f->w ? f->w : color.width; d.inputHeight = f->h ? f->h : color.height;
            d.outputWidth = f->ow ? f->ow : out.width; d.outputHeight = f->oh ? f->oh : out.height;
            d.autoExposureEnabled = (f->flags & 64) != 0;
            id<MTLFXTemporalScalerBase> s = nil;
            static id<MTL4Compiler> compiler;
            if (rn_m4 && !compiler) compiler = [color.device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:nil];
            @try { s = rn_m4 ? (id<MTLFXTemporalScalerBase>)[d newTemporalScalerWithDevice:color.device compiler:compiler]
                             : (id<MTLFXTemporalScalerBase>)[d newTemporalScalerWithDevice:color.device]; } @catch (NSException *e) { rt_log("[metalfx] scaler: %s\n", e.reason.UTF8String); }
            if (!s) {
                static int said; if (said++ < 4) rt_log("[metalfx] no scaler for color %lu depth %lu mv %lu out %lu\n", (unsigned long)color.pixelFormat, (unsigned long)depth.pixelFormat, (unsigned long)mv.pixelFormat, (unsigned long)out.pixelFormat);
                RET(FAIL); return;
            }
            f->scaler_obj = (void *)CFBridgingRetain(s); f->scaler = s;
            f->cf = color.pixelFormat; f->df = depth.pixelFormat; f->mf = mv.pixelFormat; f->of = out.pixelFormat;
            if ((out.usage & s.outputTextureUsage) != s.outputTextureUsage) {   // MetalFX writes ours, a blit copies it over
                f->tmp = (void *)CFBridgingRetain(new_tex(out, s.outputTextureUsage | MTLTextureUsageShaderRead));
                f->tmp_readable = true;
            }
            rt_log("[metalfx] scaler %ux%u -> %ux%u (color %lu depth %lu mv %lu out %lu%s)\n", (unsigned)d.inputWidth, (unsigned)d.inputHeight,
                   (unsigned)d.outputWidth, (unsigned)d.outputHeight, (unsigned long)color.pixelFormat, (unsigned long)depth.pixelFormat,
                   (unsigned long)mv.pixelFormat, (unsigned long)out.pixelFormat, f->tmp ? ", via a copy" : "");
        }
        id<MTLFXTemporalScalerBase> s = f->scaler;
        // sharpness: the slider's 0..1 (DLSS also allows -1..0, softening: treated as 0). RT_MFX_SHARPNESS overrides.
        float sharp = get_f(p, "Sharpness", 0);
        { static const char *ov; static int init; if (!init) { ov = getenv("RT_MFX_SHARPNESS"); init = 1; } if (ov) sharp = (float)atof(ov); }
        sharp = sharp < 0 ? 0 : sharp > 1 ? 1 : sharp;
        { static float last = -1; if (sharp != last) { rt_log("[metalfx] sharpness %.2f\n", sharp); last = sharp; } }
        id<MTLComputePipelineState> rp = sharp > 0.005f ? rcas_pso(color.device) : nil;
        if (rp && !f->tmp_readable) {   // MetalFX writes a texture the pass can read
            if (f->tmp) rn_defer_retire(f->tmp);
            f->tmp = (void *)CFBridgingRetain(new_tex(out, s.outputTextureUsage | MTLTextureUsageShaderRead));
            f->tmp_readable = true;
        }
        if (rp && !(out.usage & MTLTextureUsageShaderWrite) && !f->sharp)
            f->sharp = (void *)CFBridgingRetain(new_tex(out, MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead));
        id<MTLTexture> dst = f->tmp ? (__bridge id<MTLTexture>)f->tmp : out;
        s.colorTexture = color; s.depthTexture = depth; s.motionTexture = mv; s.outputTexture = dst;
        uint32_t cw = get_u(p, "DLSS.Render.Subrect.Dimensions.Width", 0), ch = get_u(p, "DLSS.Render.Subrect.Dimensions.Height", 0);
        s.inputContentWidth = MIN(cw ? cw : (uint32_t)color.width, (uint32_t)s.inputWidth);
        s.inputContentHeight = MIN(ch ? ch : (uint32_t)color.height, (uint32_t)s.inputHeight);
        static float jsign = 0; if (!jsign) { const char *e = getenv("RT_MFX_JITTER_SIGN"); jsign = e ? (float)atof(e) : 1.0f; }
        s.jitterOffsetX = jsign * get_f(p, "Jitter.Offset.X", 0); s.jitterOffsetY = jsign * get_f(p, "Jitter.Offset.Y", 0);
        s.motionVectorScaleX = get_f(p, "MV.Scale.X", 1); s.motionVectorScaleY = get_f(p, "MV.Scale.Y", 1);
        s.depthReversed = (f->flags & 8) != 0;
        s.reset = get_u(p, "Reset", 0) != 0;
        s.preExposure = get_f(p, "DLSS.Pre.Exposure", 1.0f);
        if (!(f->flags & 64)) s.exposureTexture = res_tex(p, "ExposureTexture");
        rn_enc_end(cmd);
        void *cb = cmd->mtl;
        s.fence = (__bridge id<MTLFence>)rn_order_fence_obj();   // MetalFX waits for and updates the order fence like our encoders
        if (rn_m4) [(id<MTL4FXTemporalScaler>)s encodeToCommandBuffer:(__bridge id<MTL4CommandBuffer>)rn_cb_mtl4(cb)];
        else [(id<MTLFXTemporalScaler>)s encodeToCommandBuffer:(__bridge id<MTLCommandBuffer>)cb];
        id<MTLTexture> last = dst;
        if (rp) {   // RCAS: MetalFX's output -> the engine's (or ours, copied over below)
            id<MTLTexture> sd = f->sharp ? (__bridge id<MTLTexture>)f->sharp : out;
            float amount = exp2f(-2.0f * (1.0f - sharp));   // RCAS's sharpness in stops: slider 1 = 0 stops (full), 0.5 = -1
            id<MTLComputeCommandEncoder> ce = (__bridge_transfer id<MTLComputeCommandEncoder>)rn_cb_encoder(cb, RN_ENC_COMPUTE, nil, NULL);
            rn_order_begin((__bridge void *)ce, RN_ENC_COMPUTE);
            [ce setComputePipelineState:rp];
            rn_bind_texture((__bridge void *)ce, NULL, RN_COMP, dst, 0); rn_bind_texture((__bridge void *)ce, NULL, RN_COMP, sd, 1);
            rn_bind_bytes((__bridge void *)ce, NULL, RN_COMP, &amount, 4, 0);
            [ce dispatchThreads:MTLSizeMake(sd.width, sd.height, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            rn_order_end((__bridge void *)ce, RN_ENC_COMPUTE);
            [ce endEncoding];
            last = sd;
        }
        if (last != out) {
            id<MTLBlitCommandEncoder> b = (__bridge_transfer id<MTLBlitCommandEncoder>)rn_cb_encoder(cb, RN_ENC_BLIT, nil, NULL);
            rn_order_begin((__bridge void *)b, RN_ENC_BLIT);
            [b copyFromTexture:last toTexture:out];
            rn_order_end((__bridge void *)b, RN_ENC_BLIT);
            [b endEncoding];
        }
        static int said; if (said++ < 2) rt_log("[metalfx] evaluate %lux%lu (content %lux%lu) -> %lux%lu, jitter %.3f %.3f, mv scale %.3f %.3f\n",
            (unsigned long)color.width, (unsigned long)color.height, (unsigned long)s.inputContentWidth, (unsigned long)s.inputContentHeight,
            (unsigned long)out.width, (unsigned long)out.height, s.jitterOffsetX, s.jitterOffsetY, s.motionVectorScaleX, s.motionVectorScaleY);
    }
    RET(OK);
}

// ---- the menus say MetalFX: idLocalization's lookup (140360c40: dict, key -> text, or the key when missing), with
// "DLSS" in the result rewritten (cached per source string; the dictionary's strings live as long as the game) ----
#ifdef DOOM_EDITION_GOG
#define LOC_FIND_INDEX F_140360cb0   // (the GOG build's; the lookup itself is 140360bb0 there)
#else
#define LOC_FIND_INDEX F_140360d40
#endif
void LOC_FIND_INDEX(CPU *c);
static const char *rename_dlss(const char *s) {
    static struct { const char *src; char *dst; } cache[64]; static int n;
    if (!s || (!strstr(s, "DLSS") && !strcasestr(s, "Deep Learning Super Sampling"))) return s;
    for (int i = 0; i < n; i++) if (cache[i].src == s) return cache[i].dst;
    char buf[2048]; size_t at = 0;
    for (const char *p = s; *p && at < sizeof buf - 16;) {
        if (!strncasecmp(p, "Deep Learning Super Sampling", 28)) { memcpy(buf + at, "MetalFX Temporal upscaling", 26); at += 26; p += 28; }
        else if (!strncmp(p, "NVIDIA DLSS", 11)) { memcpy(buf + at, "MetalFX", 7); at += 7; p += 11; }
        else if (!strncmp(p, "Nvidia DLSS", 11)) { memcpy(buf + at, "MetalFX", 7); at += 7; p += 11; }
        else if (!strncmp(p, "DLSS", 4)) { memcpy(buf + at, "MetalFX", 7); at += 7; p += 4; }
        else buf[at++] = *p++;
    }
    buf[at] = 0;
    char *d = strdup(buf);
    if (n < 64) { cache[n].src = s; cache[n].dst = d; n++; }
    return d;
}
// the upscaler option's description, written for MetalFX (the game's text describes NVIDIA's network)
static const char *metalfx_text(const char *key) {
    if (!key) return NULL;
    if (!strcmp(key, "#str_code_settings_dlss_desc"))
        return "MetalFX Temporal upscaling renders the game at a lower resolution and reconstructs a sharp, "
               "high-resolution image with Apple's MetalFX, raising frame rates.";
    return NULL;
}
void loc_get_string(CPU *c) {
    uint64_t dict = A0, key = A1, res = key;
    const char *own = metalfx_text((const char *)PTR(key));
    if (own) { RET(G(own)); return; }
    if (rd32(rd64(GA(0x144275fd0ull, 0x144289d50ull)) + 8) == 0) {
        c->rsp -= 8; wr64(c->rsp, 0);   // a return slot for the guest callee's ret
        LOC_FIND_INDEX(c);   // (dict, key) still in rcx/rdx -> index, or < 0
        int32_t i = (int32_t)c->rax;
        if (i >= 0) { uint64_t v = rd64(rd64(dict) + 40ull * (uint32_t)i + 0x10); if (v) res = v; }
    }
    RET(G(rename_dlss((const char *)PTR(res))));
}
