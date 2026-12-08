// Shader modules: the game ships its stages as SPIR-V, the input of the build-time conversion to Metal
// (SPIRV-Cross -> MSL, tools/shaders.py), nothing more: no Vulkan runs. vkCreateShaderModule (rn_vk.m) keeps the
// SPIR-V and its hash in an RnShader (rn_shader_new); the hash names the shader's Metal function.
//
// Collecting the SPIR-V: RT_RN_SHADER_CAPTURE=<folder> (the capture run, below) or RT_RN_SHADER_DUMP=1
// (~/Library/Caches/DOOM-recomp-metal/spirv/<hash>.spv) write every new module as <hash>.spv.
#import <Metal/Metal.h>
#include <sys/stat.h>
#include <pthread.h>
#include <stdatomic.h>
#include <unistd.h>
#include "rn.h"
#include "rn_objects.h"
#include "rn_pipeline.h"

static uint64_t fnv64(const uint8_t *p, size_t n) {
    uint64_t h = 0xcbf29ce484222325ull;
    for (size_t i = 0; i < n; i++) { h ^= p[i]; h *= 0x100000001b3ull; }
    return h;
}

static const char *dump_dir(void) {
    static char dir[1024];
    static int state = -1;
    if (state < 0) {
        state = 0;
        const char *to = getenv("RT_RN_SHADER_CAPTURE");   // (the capture run names the folder)
        if (to && *to) {
            strlcpy(dir, to, sizeof dir);
            mkdir(dir, 0755);
            state = 1;
        } else if (getenv("RT_RN_SHADER_DUMP")) {
            const char *home = getenv("HOME");
            snprintf(dir, sizeof dir, "%s/Library/Caches/DOOM-recomp-metal", home ? home : "/tmp");
            mkdir(dir, 0755);
            strlcat(dir, "/spirv", sizeof dir);
            mkdir(dir, 0755);
            state = 1;
        }
    }
    return state ? dir : NULL;
}

// The capture run (RT_RN_SHADER_CAPTURE=<folder>, scripts/build.sh): a build with no shaders yet starts the game
// once to collect them from the engine, which creates every render program's stages as it starts. Nothing is drawn
// meanwhile. It ends by itself: frames are being presented and no new shader has come for a while. Exit status 0: complete; 3: it gave up waiting.
_Atomic uint64_t rn_capture_presents;   // rn_frame.m
static _Atomic uint64_t capture_last; static _Atomic uint32_t capture_n;
bool rn_capturing(void) { static int on = -1; if (on < 0) { const char *e = getenv("RT_RN_SHADER_CAPTURE"); on = e && *e; } return on; }
static void *capture_watch(void *arg) {
    uint64_t t0 = rn_now();
    for (;;) {
        usleep(500000);
        uint64_t now = rn_now();
        bool ready = rn_capture_presents >= 120;
        double idle = (now - capture_last) / 1e9, all = (now - t0) / 1e9;
        if ((ready && idle > 8) || all > 300) {
            RN_LOG("capture: %u shaders in %.0f s (%llu frames)%s\n", (unsigned)capture_n, all,
                   (unsigned long long)rn_capture_presents, ready ? "" : ": gave up waiting");
            _exit(ready ? 0 : 3);
        }
    }
    return NULL;
}
RnShader *rn_shader_new(const void *data_, size_t size, const char *name) {
    const uint8_t *data = data_;
    RnShader *s = calloc(1, sizeof *s);
    s->spirv = malloc((size_t)size);
    memcpy(s->spirv, data, (size_t)size);
    s->words = (uint32_t)(size / 4);
    s->hash = fnv64(data, (size_t)size);
    if (name) strlcpy(s->name, name, sizeof s->name);
    if (rn_capturing()) {
        capture_last = rn_now(); capture_n++;
        static _Atomic int started;
        if (!atomic_exchange(&started, 1)) { pthread_t t; pthread_create(&t, NULL, capture_watch, NULL); }
    }
    const char *dir = dump_dir();
    if (dir) {
        char p[1200];
        snprintf(p, sizeof p, "%s/%016llx.spv", dir, (unsigned long long)s->hash);
        struct stat st;
        if (stat(p, &st) != 0) {
            FILE *f = fopen(p, "wb");
            if (f) { fwrite(data, 1, (size_t)size, f); fclose(f); }
            snprintf(p, sizeof p, "%s/%016llx.name", dir, (unsigned long long)s->hash);
            f = fopen(p, "w");
            if (f) { fputs(s->name, f); fclose(f); }
        }
    }
    if (!rn_capturing()) { extern void rn_shader_late(uint64_t, const void *, size_t, const char *); rn_shader_late(s->hash, data, (size_t)size, s->name); }
    static _Atomic uint64_t n;
    if (rn_trace && ++n % 500 == 0) RN_LOG("shaders: %llu created\n", n);
    return s;
}
