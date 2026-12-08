// Debugging the native renderer against the reference build (make RENDERER=vulkan).
//
// RT_RN_DUMP_FRAME=N, or touching ~/Library/Caches/DOOM-recomp-metal/dump-now while it runs: for that frame, every encoder the engine's contexts end is logged (kind, context,
// draws issued / skipped, targets), and each render pass's color targets are copied as they are at the end of the pass
// and written to ~/Library/Caches/DOOM-recomp-metal/dump/ as PNG: p<seq>_c<i>_<w>x<h>_fmt<MTLPixelFormat>_d<draws>.png
// (seq = the order the passes ended in). Float targets are clamped to 0..1 for the PNG.
#import <Metal/Metal.h>
#import <CoreImage/CoreImage.h>
#import <ImageIO/ImageIO.h>
#include <stdatomic.h>
#include <unistd.h>
#include <mach/mach_time.h>
#include "rn.h"
#include "rn_objects.h"
#include "rn_mtl.h"

static int dump_frame = -1;                // -1: not read yet, 0: off
static _Atomic int frames_presented;
static _Atomic uint32_t seq;
static NSString *dump_dir;

static void dump_setup(void) {
    dump_dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/DOOM-recomp-metal/dump"];
    [[NSFileManager defaultManager] removeItemAtPath:dump_dir error:nil];
    [[NSFileManager defaultManager] createDirectoryAtPath:dump_dir withIntermediateDirectories:YES attributes:nil error:nil];
}
void rn_dbg_frame_presented(void) {
    int f = ++frames_presented;
    // touch ~/Library/Caches/DOOM-recomp-metal/dump-now: the next frame is dumped (checked twice a second or so)
    if (f % 30 == 0) {
        rn_dbg_skip_poll();
        static char trig[1024];
        if (!trig[0]) snprintf(trig, sizeof trig, "%s/Library/Caches/DOOM-recomp-metal/dump-now", getenv("HOME") ? getenv("HOME") : "/tmp");
        if (access(trig, F_OK) == 0) { unlink(trig); dump_setup(); seq = 0; dump_frame = f + 1; }
    }
    if (dump_frame > 0 && f == dump_frame) RN_LOG("dump: frame %d starts\n", f);
    if (dump_frame > 0 && f == dump_frame + 1) RN_LOG("dump: frame %d done (%u encoders)\n", f - 1, (unsigned)seq);
}
bool rn_dbg_capturing(void);
static bool capturing(void) {
    if (rn_m4) return false;   // frame dumps record on Metal 3 command buffers
    if (dump_frame < 0) {
        const char *v = getenv("RT_RN_DUMP_FRAME");
        dump_frame = v ? atoi(v) : 0;
        if (dump_frame > 0) dump_setup();
    }
    return dump_frame > 0 && frames_presented == dump_frame;
}

static void write_png(id<MTLTexture> t, NSString *path) {
    static CIContext *ci; static dispatch_once_t once;
    dispatch_once(&once, ^{ ci = [CIContext contextWithMTLDevice:t.device]; });
    CIImage *im = [CIImage imageWithMTLTexture:t options:@{kCIImageColorSpace: (__bridge_transfer id)CGColorSpaceCreateWithName(kCGColorSpaceSRGB)}];
    if (!im) { RN_LOG("dump: %s: format %lu not readable\n", path.lastPathComponent.UTF8String, (unsigned long)t.pixelFormat); return; }
    im = [im imageByApplyingOrientation:kCGImagePropertyOrientationDownMirrored];
    {   // RT_RN_DUMP_EV=n: HDR (float) targets are written 2^n brighter (scene radiance sits far below 1)
        static int ev = -1; if (ev < 0) ev = getenv("RT_RN_DUMP_EV") ? atoi(getenv("RT_RN_DUMP_EV")) : 0;
        MTLPixelFormat pf = t.pixelFormat;
        if (ev > 0 && (pf == MTLPixelFormatRG11B10Float || pf == MTLPixelFormatRGBA16Float || pf == MTLPixelFormatRGBA32Float || pf == MTLPixelFormatRGB9E5Float))
            @try { im = [im imageByApplyingFilter:@"CIExposureAdjust" withInputParameters:@{@"inputEV": @(ev)}]; }
            @catch (NSException *x) { RN_LOG("dump: exposure filter: %s\n", x.reason.UTF8String); }
    }
    CGImageRef cg = [ci createCGImage:im fromRect:im.extent];
    if (!cg) return;
    CGImageDestinationRef d = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], CFSTR("public.png"), 1, NULL);
    if (d) { CGImageDestinationAddImage(d, cg, NULL); CGImageDestinationFinalize(d); CFRelease(d); }
    CGImageRelease(cg);
}

static bool copyable(MTLPixelFormat f) {
    switch (f) {
    case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB: case MTLPixelFormatBGRA8Unorm:
    case MTLPixelFormatBGRA8Unorm_sRGB: case MTLPixelFormatRGBA16Float: case MTLPixelFormatRGBA32Float:
    case MTLPixelFormatRG11B10Float: case MTLPixelFormatRGB10A2Unorm: case MTLPixelFormatBGR10A2Unorm:
    case MTLPixelFormatR8Unorm: case MTLPixelFormatRG8Unorm: case MTLPixelFormatR16Float: case MTLPixelFormatRG16Float:
    case MTLPixelFormatR32Float: case MTLPixelFormatRG32Float: case MTLPixelFormatRGBA16Unorm: case MTLPixelFormatR16Unorm:
    case MTLPixelFormatRG16Unorm: case MTLPixelFormatRGB9E5Float:
        return true;
    default: return false;
    }
}

_Atomic uint64_t skipped_passes;   // empty render passes not encoded (logged with the GPU profile)
bool rn_pass_pending_clears(RnCmd *cmd);
// a compute dispatch wrote t (while capturing): its encoder's end saves it (above)
void rn_dbg_compute_wrote(RnCmd *cmd, void *t) {
    for (int i = 0; i < 8; i++) { if (cmd->dbg_tex[i] == t) return; if (!cmd->dbg_tex[i]) { cmd->dbg_tex[i] = t; return; } }
}
void rn_enc_end(RnCmd *cmd) {
    if (cmd->pend_rp) {   // a render pass never started: encode it only for its clears
        if (rn_pass_pending_clears(cmd)) rn_render_enc(cmd);
        else { RN_RELEASE(cmd->pend_rp); skipped_passes++; }
    }
    if (!cmd->enc) { cmd->enc_kind = RN_ENC_NONE; return; }
    int kind = cmd->enc_kind;
    rn_order_end(cmd->enc, kind);
    [RN_OBJ(id<MTLCommandEncoder>, cmd->enc) endEncoding];
    RN_RELEASE(cmd->enc);
    cmd->enc_kind = RN_ENC_NONE;
    if (!capturing() || (kind != RN_ENC_RENDER && kind != RN_ENC_COMPUTE)) return;
    uint32_t n = ++seq;
    char tg[256] = ""; int at = 0;
    for (int i = 0; i < 8 && kind == RN_ENC_RENDER; i++) if (cmd->dbg_tex[i]) {
        id<MTLTexture> t = (__bridge id<MTLTexture>)cmd->dbg_tex[i];
        at += snprintf(tg + at, sizeof tg - at, " c%d=%lux%lu/%lu%s", i, (unsigned long)t.width, (unsigned long)t.height,
                       (unsigned long)t.pixelFormat, cmd->dbg_clear >> i & 1 ? "(clear)" : "");
    }
    RN_LOG("dump: #%u %s cmd %p ctx 0x%llx: %u %s, %u skipped, depth fmt %u%s\n", n, kind == RN_ENC_RENDER ? "pass" : "compute", (void *)cmd,
           (unsigned long long)cmd->dbg_ctx, cmd->dbg_draws, kind == RN_ENC_RENDER ? "draws" : "dispatches", cmd->dbg_skipped,
           kind == RN_ENC_RENDER ? cmd->rt_depth : 0, tg);
    if (kind == RN_ENC_COMPUTE) {   // the textures the dispatches wrote (rn_dbg_compute_wrote): raw .bin for float formats
        id<MTLCommandBuffer> cb = RN_OBJ(id<MTLCommandBuffer>, cmd->mtl);
        for (int i = 0; i < 8; i++) {
            id<MTLTexture> t = (__bridge id<MTLTexture>)cmd->dbg_tex[i];
            if (!t || t.textureType != MTLTextureType2D || t.sampleCount > 1) continue;
            NSUInteger bpp = t.pixelFormat == MTLPixelFormatRGBA32Float ? 16 : t.pixelFormat == MTLPixelFormatRGBA16Float ? 8 : t.pixelFormat == MTLPixelFormatR32Float || t.pixelFormat == MTLPixelFormatRG11B10Float ? 4 : 0;   // (RG11B10: the packed words, decoded offline)
            if (!bpp && copyable(t.pixelFormat)) {   // other formats: a PNG, as for render targets
                MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:t.pixelFormat width:t.width height:t.height mipmapped:NO];
                d.storageMode = MTLStorageModeShared; d.usage = MTLTextureUsageShaderRead;
                id<MTLTexture> c = [t.device newTextureWithDescriptor:d];
                if (!c) continue;
                id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
                [b copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(t.width, t.height, 1)
                         toTexture:c destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                [b endEncoding];
                NSString *pp = [dump_dir stringByAppendingPathComponent:[NSString stringWithFormat:@"p%04u_w%d_%lux%lu_fmt%lu.png",
                    n, i, (unsigned long)t.width, (unsigned long)t.height, (unsigned long)t.pixelFormat]];
                [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ write_png(c, pp); });
                }];
                continue;
            }
            if (!bpp) continue;
            NSUInteger w = t.width, h = t.height;
            id<MTLBuffer> db = [t.device newBufferWithLength:w * h * bpp options:MTLResourceStorageModeShared];
            id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
            [b copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
                      toBuffer:db destinationOffset:0 destinationBytesPerRow:w * bpp destinationBytesPerImage:w * h * bpp];
            [b endEncoding];
            NSString *dp = [dump_dir stringByAppendingPathComponent:[NSString stringWithFormat:@"p%04u_w%d_%lux%lu_fmt%lu.bin",
                n, i, (unsigned long)w, (unsigned long)h, (unsigned long)t.pixelFormat]];
            [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
                [[NSData dataWithBytes:db.contents length:w * h * bpp] writeToFile:dp atomically:NO];
            }];
        }
        memset(cmd->dbg_tex, 0, sizeof cmd->dbg_tex);
        return;
    }
    if (kind != RN_ENC_RENDER) return;
    @autoreleasepool {
        id<MTLCommandBuffer> cb = RN_OBJ(id<MTLCommandBuffer>, cmd->mtl);
        id<MTLBlitCommandEncoder> b = nil;
        NSMutableArray *copies = [NSMutableArray array], *paths = [NSMutableArray array];
        for (int i = 0; i < 8; i++) {
            id<MTLTexture> t = (__bridge id<MTLTexture>)cmd->dbg_tex[i];
            if (!t || t.sampleCount > 1 || !copyable(t.pixelFormat)) continue;
            MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:t.pixelFormat width:t.width
                                                                                       height:t.height mipmapped:NO];
            d.storageMode = MTLStorageModeShared; d.usage = MTLTextureUsageShaderRead;
            id<MTLTexture> c = [t.device newTextureWithDescriptor:d];
            if (!c) continue;
            if (!b) b = [cb blitCommandEncoder];
            [b copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                    sourceSize:MTLSizeMake(t.width, t.height, 1) toTexture:c destinationSlice:0 destinationLevel:0
             destinationOrigin:MTLOriginMake(0, 0, 0)];
            [copies addObject:c];
            [paths addObject:[dump_dir stringByAppendingPathComponent:[NSString stringWithFormat:@"p%04u_c%d_%lux%lu_fmt%lu_d%u.png",
                n, i, (unsigned long)t.width, (unsigned long)t.height, (unsigned long)t.pixelFormat, cmd->dbg_draws]]];
        }
        // the depth target (Depth32Float / Depth16Unorm, 2D, one slice): through a buffer, normalised to its range
        id<MTLTexture> dt = (__bridge id<MTLTexture>)cmd->dbg_depth;
        if (dt && dt.sampleCount == 1 && (dt.pixelFormat == MTLPixelFormatDepth32Float || dt.pixelFormat == MTLPixelFormatDepth16Unorm)) {
            NSUInteger bpp = dt.pixelFormat == MTLPixelFormatDepth32Float ? 4 : 2, w = dt.width, h = dt.height;
            id<MTLBuffer> db = [dt.device newBufferWithLength:w * h * bpp options:MTLResourceStorageModeShared];
            if (db) {
                if (!b) b = [cb blitCommandEncoder];
                [b copyFromTexture:dt sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
                          toBuffer:db destinationOffset:0 destinationBytesPerRow:w * bpp destinationBytesPerImage:w * h * bpp];
                NSString *dp = [dump_dir stringByAppendingPathComponent:[NSString stringWithFormat:@"p%04u_depth_%lux%lu_fmt%lu_d%u.png",
                    n, (unsigned long)w, (unsigned long)h, (unsigned long)dt.pixelFormat, cmd->dbg_draws]];
                [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                        float lo = INFINITY, hi = -INFINITY; float *v = malloc(w * h * sizeof(float));
                        for (NSUInteger i = 0; i < w * h; i++) {
                            v[i] = bpp == 4 ? ((float *)db.contents)[i] : ((uint16_t *)db.contents)[i] / 65535.0f;
                            if (v[i] < lo) lo = v[i];
                            if (v[i] > hi) hi = v[i];
                        }
                        uint8_t *g = malloc(w * h);
                        for (NSUInteger i = 0; i < w * h; i++) g[i] = hi > lo ? (uint8_t)(255.0f * (v[i] - lo) / (hi - lo)) : 0;
                        CGColorSpaceRef cs = CGColorSpaceCreateDeviceGray();
                        CGContextRef ctx = CGBitmapContextCreate(g, w, h, 8, w, cs, kCGImageAlphaNone);
                        CGImageRef img = CGBitmapContextCreateImage(ctx);
                        CGImageDestinationRef out = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:dp], CFSTR("public.png"), 1, NULL);
                        if (out) { CGImageDestinationAddImage(out, img, NULL); CGImageDestinationFinalize(out); CFRelease(out); }
                        uint32_t odd = 0, nz = 0;
                        if (bpp == 4) for (NSUInteger i = 0; i < w * h; i++) { uint32_t u = ((uint32_t *)db.contents)[i]; if (u) { nz++; odd += u & 1; } }
                        [[NSData dataWithBytes:db.contents length:w * h * bpp] writeToFile:[[dp stringByDeletingPathExtension] stringByAppendingPathExtension:@"bin"] atomically:NO];
                        RN_LOG("dump: %s range %g..%g, %u nonzero, %u with the low bit set\n", dp.lastPathComponent.UTF8String, lo, hi, nz, odd);
                        CGImageRelease(img); CGContextRelease(ctx); CGColorSpaceRelease(cs); free(g); free(v);
                    });
                }];
            }
        }
        if (!b) return;
        [b endEncoding];
        [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                for (NSUInteger i = 0; i < copies.count; i++) write_png(copies[i], paths[i]);
            });
        }];
    }
}

bool rn_dbg_capturing(void) { return capturing(); }

// touch ~/Library/Caches/DOOM-recomp-metal/snap-now: the next 8 presented frames are written as
// ~/Library/Caches/DOOM-recomp-metal/snap/f<frame>.png (the game's own output, whatever window is in front)
static int snap_left;
void rn_dbg_present(void *cbp, void *texp) {
    if (rn_m4) return;
    id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)cbp; id<MTLTexture> t = (__bridge id<MTLTexture>)texp;
    static char trig[1024]; static NSString *dir;
    if (!trig[0]) {
        snprintf(trig, sizeof trig, "%s/Library/Caches/DOOM-recomp-metal/snap-now", getenv("HOME") ? getenv("HOME") : "/tmp");
        dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/DOOM-recomp-metal/snap"];
    }
    if (!snap_left && frames_presented % 15 == 0 && access(trig, F_OK) == 0) {
        unlink(trig); snap_left = 8;
        [[NSFileManager defaultManager] removeItemAtPath:dir error:nil];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    }
    if (!snap_left || !t || !copyable(t.pixelFormat)) return;
    snap_left--;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:t.pixelFormat width:t.width height:t.height mipmapped:NO];
    d.storageMode = MTLStorageModeShared; d.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> c = [t.device newTextureWithDescriptor:d];
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    [b copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(t.width, t.height, 1)
             toTexture:c destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [b endEncoding];
    NSString *path = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"f%d.png", (int)frames_presented]];
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ write_png(c, path); });
    }];
}

// ~/Library/Caches/DOOM-recomp-metal/skip: "pipeline-name [mode]", re-read every 30 frames (rn_dbg_frame_presented)
static char skip_name[128]; static int skip_mode;
const char *rn_dbg_skip_name(void) { return skip_name; }
int rn_dbg_skip_mode(void) { return skip_mode; }
static void order_poll(void);
void rn_dbg_skip_poll(void) {
    static char path[512];
    if (!path[0]) snprintf(path, sizeof path, "%s/Library/Caches/DOOM-recomp-metal/skip", getenv("HOME") ? getenv("HOME") : "/tmp");
    FILE *f = fopen(path, "r");
    char n[128] = ""; int m = 0;
    if (f) { if (fscanf(f, "%127s %d", n, &m) < 1) n[0] = 0; fclose(f); }
    if (strcmp(n, skip_name) || m != skip_mode) { skip_mode = m; memcpy(skip_name, n, sizeof n); RN_LOG("debug skip: '%s' mode %d\n", skip_name, skip_mode); }
    order_poll();
}

// ---------------- GPU ordering between encoders ----------------
// The engine aliases memory (transient targets and buffer views placed over the same heap range through different
// objects) and orders that with pipeline barriers. Metal tracks hazards per object, so aliased writes and reads were
// free to overlap. Every engine encoder waits for the previous one through one MTLFence and updates it when done:
// passes run in submission order on the GPU (the CPU never waits). RT_RN_NO_ORDER=1 turns it off.
static int order_live = -1;   // debugging: ~/Library/Caches/DOOM-recomp-metal/order ("0" / "1") switches it live
static id<MTLFence> order_fence(void) {
    static id<MTLFence> f; static dispatch_once_t once;
    dispatch_once(&once, ^{
        f = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newFence];
        if (order_live < 0) order_live = getenv("RT_RN_NO_ORDER") == NULL;
        RN_LOG("encoder ordering %s\n", order_live ? "on" : "off (RT_RN_NO_ORDER)");
    });
    return order_live ? f : nil;
}
static void order_poll(void) {
    static char path[512];
    if (!path[0]) snprintf(path, sizeof path, "%s/Library/Caches/DOOM-recomp-metal/order", getenv("HOME") ? getenv("HOME") : "/tmp");
    FILE *fp = fopen(path, "r"); int v;
    if (fp) { if (fscanf(fp, "%d", &v) == 1 && v != order_live) { order_live = v != 0; RN_LOG("encoder ordering %s (live)\n", order_live ? "on" : "off"); } fclose(fp); }
}
_Bool rn_untracked(void) {
    static int v = -1;
    if (v < 0) { v = getenv("RT_RN_TRACKED") == NULL || rn_m4; RN_LOG("hazard tracking: %s\n", v ? "off (order fence + engine barriers)" : "Metal's (RT_RN_TRACKED)"); }
    return v;
}
void *rn_order_fence_obj(void) { return (__bridge void *)order_fence(); }
#define M4_WORK (MTLStageDispatch | MTLStageBlit | MTLStageAccelerationStructure)
void rn_order_begin(void *enc, int kind) {
    id<MTLFence> f = order_fence(); if (!f || !enc) return;
    if (rn_m4) {
        if (kind == RN_ENC_RENDER) [(__bridge id<MTL4RenderCommandEncoder>)enc waitForFence:f beforeEncoderStages:MTLStageVertex | MTLStageObject | MTLStageMesh];
        else { [(__bridge id<MTL4ComputeCommandEncoder>)enc waitForFence:f beforeEncoderStages:M4_WORK];
               rn_enc_after_queue(enc); }   // (and after everything committed before: the fence alone doesn't hold across command buffers)
        return;
    }
    if (kind == RN_ENC_ACCEL) [(__bridge id<MTLAccelerationStructureCommandEncoder>)enc waitForFence:f];
    else if (kind == RN_ENC_RENDER) [(__bridge id<MTLRenderCommandEncoder>)enc waitForFence:f beforeStages:MTLRenderStageVertex | MTLRenderStageObject | MTLRenderStageMesh];
    else if (kind == RN_ENC_COMPUTE) [(__bridge id<MTLComputeCommandEncoder>)enc waitForFence:f];
    else [(__bridge id<MTLBlitCommandEncoder>)enc waitForFence:f];
}
void rn_order_end(void *enc, int kind) {
    id<MTLFence> f = order_fence(); if (!f || !enc) return;
    if (rn_m4) {
        if (kind == RN_ENC_RENDER) [(__bridge id<MTL4RenderCommandEncoder>)enc updateFence:f afterEncoderStages:MTLStageFragment];
        else [(__bridge id<MTL4ComputeCommandEncoder>)enc updateFence:f afterEncoderStages:M4_WORK];
        return;
    }
    if (kind == RN_ENC_ACCEL) [(__bridge id<MTLAccelerationStructureCommandEncoder>)enc updateFence:f];
    else if (kind == RN_ENC_RENDER) [(__bridge id<MTLRenderCommandEncoder>)enc updateFence:f afterStages:MTLRenderStageFragment];
    else if (kind == RN_ENC_COMPUTE) [(__bridge id<MTLComputeCommandEncoder>)enc updateFence:f];
    else [(__bridge id<MTLBlitCommandEncoder>)enc updateFence:f];
}

// ---------------- GPU pass profiler (RT_RN_GPUPROF=1) ----------------
// A timestamp at the start and end of every render pass / compute encoder (counter sample buffer at stage boundaries),
// summed per pass name (the first pipeline the pass runs) and logged every 300 frames as ms per frame.
#define PROF_N 16384   // encoders in flight at most (2 samples each)
#define PROF_PER_SB 2048   // Metal caps a sample buffer at 32 KB (4096 timestamps)
static id<MTLCounterSampleBuffer> prof_sbs[PROF_N / PROF_PER_SB], prof_sb;
static struct ProfEntry { const char *name; uint32_t ndisp; } prof_e[PROF_N];
static _Atomic uint32_t prof_next;
static double prof_ns_per_tick;
bool rn_prof_on(void) {
    static int on = -1;
    if (on < 0) {
        on = 0;
        id<MTLDevice> dev = RN_OBJ(id<MTLDevice>, rn_gpu.mtl);
        if (getenv("RT_RN_GPUPROF") && !rn_m4 && [dev supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary]) {
            for (id<MTLCounterSet> cs in dev.counterSets) if ([cs.name isEqualToString:MTLCommonCounterSetTimestamp]) {
                MTLCounterSampleBufferDescriptor *d = [MTLCounterSampleBufferDescriptor new];
                d.counterSet = cs; d.sampleCount = 2 * PROF_PER_SB; d.storageMode = MTLStorageModeShared;
                for (int k = 0; k < PROF_N / PROF_PER_SB; k++) {
                    NSError *err = nil; prof_sbs[k] = [dev newCounterSampleBufferWithDescriptor:d error:&err];
                    if (!prof_sbs[k]) { RN_LOG("gpu profiler: %s\n", err.localizedDescription.UTF8String); break; }
                }
                prof_sb = prof_sbs[PROF_N / PROF_PER_SB - 1];
            }
            MTLTimestamp c0, g0, c1, g1; [dev sampleTimestamps:&c0 gpuTimestamp:&g0];
            usleep(50000); [dev sampleTimestamps:&c1 gpuTimestamp:&g1];
            mach_timebase_info_data_t tb; mach_timebase_info(&tb);
            // stage-boundary timestamps on Apple GPUs are nanoseconds already (sampleTimestamps' GPU clock is not)
            prof_ns_per_tick = 1.0; (void)c0; (void)g0; (void)c1; (void)g1; (void)tb;
            on = prof_sb != nil;
            RN_LOG("gpu profiler %s (%.3f ns per GPU tick)\n", on ? "on" : "unavailable", prof_ns_per_tick);
        }
    }
    return on;
}
// stats: per name, summed until the next report
#define PROF_NAMES 1024
static struct { const char *name; double ns; uint32_t n; } prof_s[PROF_NAMES];
static pthread_mutex_t prof_mu = PTHREAD_MUTEX_INITIALIZER;
static void prof_add(const char *name, double ns) {
    pthread_mutex_lock(&prof_mu);
    uint32_t h = (uint32_t)(((uintptr_t)name >> 4) * 2654435761u) % PROF_NAMES;
    for (uint32_t i = 0; i < PROF_NAMES; i++, h = (h + 1) % PROF_NAMES)
        if (prof_s[h].name == name || !prof_s[h].name) { prof_s[h].name = name; prof_s[h].ns += ns; prof_s[h].n++; break; }
    pthread_mutex_unlock(&prof_mu);
}
static int prof_cmp(const void *a, const void *b) {
    double x = ((const typeof(prof_s[0]) *)a)->ns, y = ((const typeof(prof_s[0]) *)b)->ns; return x < y ? 1 : x > y ? -1 : 0;
}
static void prof_report(void) {
    static uint32_t frames; if (++frames % 300) return;
    pthread_mutex_lock(&prof_mu);
    typeof(prof_s[0]) *v = malloc(sizeof prof_s); memcpy(v, prof_s, sizeof prof_s); memset(prof_s, 0, sizeof prof_s);
    pthread_mutex_unlock(&prof_mu);
    qsort(v, PROF_NAMES, sizeof *v, prof_cmp);
    double total = 0; for (int i = 0; i < PROF_NAMES; i++) total += v[i].ns;
    RN_LOG("gpu profile: %.2f ms/frame in passes (%.1f empty passes/frame skipped); top:\n", total / 300 / 1e6, atomic_exchange(&skipped_passes, 0) / 300.0);
    for (int i = 0; i < 30 && v[i].name; i++) RN_LOG("  %6.2f ms  %5.1f/frame  %s\n", v[i].ns / 300 / 1e6, v[i].n / 300.0, v[i].name);
    free(v);
}
// a new encoder on cmd: its sample pair (render: descriptor attachment set here; compute: a pass descriptor)
static int prof_take(RnCmd *cmd) {
    uint32_t i = prof_next++ % PROF_N;
    prof_e[i].name = NULL; prof_e[i].ndisp = 0;
    cmd->prof = (int)i;
    id<MTLCommandBuffer> cb = RN_OBJ(id<MTLCommandBuffer>, cmd->mtl);
    struct ProfEntry *e = &prof_e[i];
    [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
        NSData *d = [prof_sbs[i / PROF_PER_SB] resolveCounterRange:NSMakeRange(2 * (i % PROF_PER_SB), 2)];
        if (d.length < 2 * sizeof(MTLCounterResultTimestamp)) return;
        const MTLCounterResultTimestamp *t = d.bytes;
        if (t[0].timestamp == MTLCounterErrorValue || t[1].timestamp == MTLCounterErrorValue || t[1].timestamp < t[0].timestamp) return;
        prof_add(e->name ? e->name : "(empty pass)", (double)(t[1].timestamp - t[0].timestamp) * prof_ns_per_tick);
    }];
    return (int)i;
}
void rn_prof_render(void *rpd, RnCmd *cmd) {
    cmd->prof = -1;
    if (!rn_prof_on()) return;
    int i = prof_take(cmd);
    MTLRenderPassDescriptor *rp = (__bridge MTLRenderPassDescriptor *)rpd;
    MTLRenderPassSampleBufferAttachmentDescriptor *a = rp.sampleBufferAttachments[0];
    a.sampleBuffer = prof_sbs[i / PROF_PER_SB]; uint32_t j = 2 * (i % PROF_PER_SB);
    a.startOfVertexSampleIndex = j; a.endOfVertexSampleIndex = MTLCounterDontSample;
    a.startOfFragmentSampleIndex = MTLCounterDontSample; a.endOfFragmentSampleIndex = j + 1;
}
void *rn_prof_compute_encoder(RnCmd *cmd) {   // +1 retained: the caller takes it with __bridge_transfer
    cmd->prof = -1;
    id<MTLCommandBuffer> cb = RN_OBJ(id<MTLCommandBuffer>, cmd->mtl);
    if (!rn_prof_on()) return rn_cb_encoder(cmd->mtl, RN_ENC_COMPUTE, nil, cmd->at);
    int i = prof_take(cmd);
    MTLComputePassDescriptor *d = [MTLComputePassDescriptor computePassDescriptor];
    d.sampleBufferAttachments[0].sampleBuffer = prof_sbs[i / PROF_PER_SB];
    d.sampleBufferAttachments[0].startOfEncoderSampleIndex = 2 * (i % PROF_PER_SB);
    d.sampleBufferAttachments[0].endOfEncoderSampleIndex = 2 * (i % PROF_PER_SB) + 1;
    return (__bridge_retained void *)[cb computeCommandEncoderWithDescriptor:d];
}
void rn_prof_name(RnCmd *cmd, const char *name) {
    if (cmd->prof < 0) return;
    struct ProfEntry *e = &prof_e[cmd->prof];
    if (!e->name) e->name = name;
    e->ndisp++;
}
_Bool rn_prof_same(RnCmd *cmd, const char *name) { return cmd->prof < 0 || !prof_e[cmd->prof].name || prof_e[cmd->prof].name == name; }
void rn_prof_frame(void) { if (prof_sb) prof_report(); }
