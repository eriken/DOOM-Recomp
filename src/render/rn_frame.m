// Command buffers and frame submission. A VkCommandBuffer records into a Metal command buffer from
// vkBeginCommandBuffer on; vkQueueSubmit commits them in submission order (rn_vk.m) and then rn_frame_submit signals
// the frame's fence, and holds the CPU back so that at most RT_RN_MAX_FRAMES frames are in flight.
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <stdatomic.h>
#include "rn.h"
#include "rn_objects.h"
#include "rn_mtl.h"

static _Atomic uint64_t n_open, n_submit;
#define COUNT(x) do { uint64_t v_ = ++x; if (rn_trace && (v_ < 4 || v_ % 200 == 0)) \
    RN_LOG("frame: %s %llu (open %llu submit %llu)\n", #x, v_, n_open, n_submit); } while (0)

// ---------------- recording ----------------
// vkBeginCommandBuffer: a new Metal command buffer
void rn_cmd_open(uint64_t token) {
    RnCmd *cmd = PTR(token);
    if (!cmd) return;
    if (cmd->mtl) {   // reopened without being closed: drop what it had
        rn_enc_end(cmd);
        rn_cb_drop(cmd->mtl); cmd->mtl = NULL;
        free(cmd->span); cmd->span = NULL;   // never committed: no handler will touch it
    }
    rn_resident_commit();
    void *cb = rn_cb_new();
    RnGpuSpan *span = cmd->span = calloc(1, sizeof *span);
    rn_cb_done(cb, ^(double s0, double e0, NSError *err) {   // first handler: runs before the timestamps' (rn_query.m)
        if (err) {   // a GPU fault or timeout: say what it was
            static _Atomic int said; if (said++ < 10) RN_LOG("GPU error: %s (%s %ld) %s\n", err.localizedDescription.UTF8String, err.domain.UTF8String, (long)err.code,
                                                           err.userInfo.description.UTF8String);
        }
        // the busy clock advances by the part of [start, end] not already covered (command buffers can overlap)
        static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER; static double covered; static uint64_t busy;
        pthread_mutex_lock(&mu);
        double from = s0 > covered ? s0 : covered;
        uint64_t add = e0 > from ? (uint64_t)((e0 - from) * 1e9) : 0;
        span->start = busy; busy += add; span->end = busy;
        if (e0 > covered) covered = e0;
        pthread_mutex_unlock(&mu);
    });
    cmd->mtl = cb;
    COUNT(n_open);
}
// vkCmdPipelineBarrier:
// Metal's hazard tracking is off for the engine's resources, and encoders already run in order (the order fence),
// so what's left is inside one encoder: a memory barrier between compute dispatches, a new encoder for blits.
// Render passes are ended by the engine before its barriers.
void rn_cmd_barrier(uint64_t token) {
    RnCmd *cmd = PTR(token);
    if (!cmd || !cmd->enc || !rn_untracked()) return;
    if (cmd->enc_kind == RN_ENC_COMPUTE || (rn_m4 && cmd->enc_kind == RN_ENC_BLIT)) rn_enc_barrier(cmd->enc, cmd->enc_kind);
    else if (cmd->enc_kind == RN_ENC_BLIT) rn_enc_end(cmd);
}
void I_vulkan_1_dll_vkCmdPipelineBarrier(CPU *c) { rn_cmd_barrier(A0); }
// ---------------- latency ----------------
// The engine only waits on its frame fence a few frames back, so the CPU could queue several frames ahead of the GPU:
// every queued frame is a frame of input lag. RT_RN_MAX_FRAMES (default 1): at most that many frames in flight
// behind the one just submitted; 0 = no limit (the engine's own).
static double last_submit;   // CACurrentMediaTime of the latest frame submit
static void frame_submitted(RnSync *f, uint64_t v) {
    rn_ring_mark(f->event, v);
    static int max = -1;
    if (max < 0) { const char *e = getenv("RT_RN_MAX_FRAMES"); max = e ? atoi(e) : 1; RN_LOG("frames in flight: at most %d\n", max); }
    id<MTLSharedEvent> ev = RN_OBJ(id<MTLSharedEvent>, f->event);
    static double inflight_sum; static uint32_t n;
    inflight_sum += (double)(v - MIN(ev.signaledValue, v));
    if (max > 0 && v > (uint64_t)max) {
        uint64_t t0 = rn_now();
        [ev waitUntilSignaledValue:v - max timeoutMS:100];
        static uint64_t sum, mx; static uint32_t n; uint64_t w = rn_now() - t0;
        sum += w; if (w > mx) mx = w;
        if (++n % 600 == 0) { RN_LOG("frames-in-flight wait: %.2f ms avg, %.1f max\n", sum / 600 / 1e6, mx / 1e6); sum = mx = 0; }
    }
    last_submit = CACurrentMediaTime();
    static double t600;
    if (++n % 600 == 0) {
        RN_LOG("frames in flight at submit: %.2f avg, %.1f fps\n", inflight_sum / 600, t600 ? 600 / (last_submit - t600) : 0.0);
        inflight_sum = 0; t600 = last_submit;
    }
}

// ---------------- submission ----------------
// vkQueueSubmit, after its command buffers are committed: the fence (or 0) is signaled once everything committed so
// far has run.
uint64_t rn_frame_submit(uint64_t fence) {
    RnSync *f = PTR(fence);
    COUNT(n_submit);
    if (f) {
        uint64_t v = ++f->next;
        rn_queue_signal(f->event, v);
        f->target = v;
        frame_submitted(f, v);
    }
    return 0;   // VK_SUCCESS: the engine checks for device loss
}
