# Metal renderer for DOOM 2016 (from DOOM Eternal's renderer)

Branch `metal-renderer` (first `metal-spike`), from `main`. Framework moved to `c9854e3`, the commit DOOM-Eternal-Recomp uses.

## What was done

- `src/render/`: copied from DOOM-Eternal-Recomp (`ee26950`), unchanged except:
  - `GA()` (Eternal engine addresses) is 0. The one Eternal address reached during device setup (the overlay's
    "Vulkan %s" string) is checked for 0.
  - Cache paths renamed to `DOOM-recomp-metal`.
  - `rn_vk_names.h` regenerated from `DOOMx64vk.exe` (`tools/vk_names.py`).
  - `rn_metalfx.m` (Eternal's DLSS replacement) is left out of the build.
  - `rn_spike2016.m` (new, spike only): an API-level stand-in swapchain that presents nothing, and placeholder
    shader module, layout, render pass, framebuffer and pipeline objects. Shader modules keep their SPIR-V;
    `RT_RN_SPIKE_SPV=dir` writes it out.
- `Makefile`: `make RENDERER=metal boot` builds `build-metal/boot` without the Vulkan loader (`vulkan.c`). The default
  build is unchanged.

Run: `./build-metal/boot orig.exe <game dir> +com_skipIntroVideo 1`. Log: `~/Library/Logs/DOOM-recomp.log`.

## Findings (GOG release, M3 Pro, macOS 26)

- **Vulkan surface:** DOOMx64vk.exe names 96 Vulkan commands, all imported statically (no `vkGet*ProcAddr`).
  56 of them already have Metal code in Eternal's renderer. Eternal's renderer has none of the other 40, because it
  replaces the engine functions that call them.
- **Reuse:** Eternal's code ran on DOOM 2016 without changes: instance, physical device, device, memory, buffers,
  images, samplers, descriptors, fences, query pools, and the surface on a `CAMetalLayer`.
- **Frame loop:** with the swapchain and pipeline-object stand-ins, the engine reaches its frame loop and runs
  4,200+ frames in 90 s with nothing drawn. Loading creates 941 shader modules (14.5 MB of SPIR-V), 59 render
  passes and 59 graphics pipelines.
- **Call sites left:** 47 call sites across 24 commands were hit (the list below). Every call goes through the
  import thunks at `0x141cc409e`-`0x141cc42ae`. The callers cluster in a few places: `0x14189xxxx` (passes and
  draws), `0x141a2f`-`0x141a3` (staging and submit), `0x14179` / `0x14188` / `0x141a4` (buffer and image uploads).
- **Engine style:** DOOM 2016 records Vulkan 1.0 directly, with `vkCmdBeginRenderPass`, `vkCmdBindVertexBuffers`,
  `vkCmdDrawIndexed`, `vkCmdDrawIndexedIndirect` and dynamic viewport, scissor, stencil and depth bias. Eternal
  instead uses bindless descriptors, multi-draw and its own pass cache.
- **Asserts:** `GraphicsAPIWrapper_Vulkan_PC.cpp(1374)` fails on some call's result about every 1,000 frames. The
  surface-extent asserts (`RenderSystem_Vulkan_PC.cpp(597/598)`) fire once, because the layer's size is read before
  the window resizes.

Commands hit, with the number of call sites: vkCmdEndRenderPass 7, vkBeginCommandBuffer 5,
vkCmdCopyBufferToImage 4, vkQueueSubmit 3, vkEndCommandBuffer 3, vkCmdCopyBuffer 3, vkFlushMappedMemoryRanges 2,
vkCmdEndQuery 2, vkCmdBeginRenderPass 2, and 1 each for vkQueueWaitIdle, vkGetPhysicalDeviceFeatures,
vkDestroyRenderPass, vkCmdSetViewport, vkCmdSetScissor, vkCmdSetStencilReference, vkCmdSetStencilCompareMask,
vkCmdSetDepthBias, vkCmdDrawIndexed, vkCmdDrawIndexedIndirect, vkCmdDispatch, vkCmdCopyImageToBuffer,
vkCmdBindVertexBuffers, vkCmdBindIndexBuffer, vkCmdBeginQuery. Commands not reached yet: vkCmdBindPipeline,
vkCmdBindDescriptorSets and vkCmdPipelineBarrier (Eternal has code for these, which this run used), plus a
few destroys.

## What it means

The port is smaller than Eternal's. Two ways to do the remaining work:

1. **API level (looks easier for DOOM 2016):** implement the remaining ~25 commands, render passes and pipelines on
   Metal, reading the standard Vulkan structs. No engine structures need reverse engineering, because the engine
   records plain Vulkan 1.0. Eternal's draw, pipeline, descriptor and upload code can be adapted, and shaders go
   through the same SPIR-V to MSL step (`tools/shaders.py`).
2. **Engine level (Eternal's way):** replace the callers in the clusters above with natives. This is faster at run
   time, but needs id Tech 6's render structures read from the code. It's worth it later for hot paths only (draws,
   pass begin and end).

A plausible plan: API level first to get pictures, then engine-level natives where profiling shows Vulkan-style
state tracking costs time.

## Step 2: render passes, pipelines, draws (2026-12-08)

`src/render/rn_vk.m` implements DOOM 2016's Vulkan 1.0 recording at the API level and replaces the spike's
stand-ins (`rn_spike2016.m` is gone):
- render passes (one subpass), framebuffers, `vkCmdBeginRenderPass` / `End` with load and store ops and clears;
- shader modules (Eternal's `RnShader`, so capture, the manifest and late conversion work as in Eternal), pipeline
  layouts, graphics and compute pipelines through Eternal's builder (`rn_pipeline_graphics` / `rn_pipeline_compute`,
  now callable from outside `rn_pipeline.m`);
- command buffers: begin, end, and submit in submission order, with fences;
- bound state: the pipeline, descriptor sets with dynamic offsets, vertex and index buffers, dynamic viewport,
  scissor, stencil reference and compare mask, depth bias;
- `vkCmdDrawIndexed`, `vkCmdDrawIndexedIndirect`, `vkCmdDispatch`, buffer and image copies;
- a real swapchain: textures of ours, copied into the window layer's drawable at `vkQueuePresentKHR` (Metal 3 and 4).

`tools/shaders.py` now strips the SPIR-V debug names first. DOOM 2016's shaders keep theirs, and the converter matches
argument-buffer fields to the reflection by SPIR-V id. The SPIR-V USCALED and SSCALED vertex formats are now mapped.

To build and run it:

    make RENDERER=metal -j10 boot
    RT_RN_SHADER_DUMP=1 ./build-metal/boot orig.exe <game dir>    # once: collects the SPIR-V
    make RENDERER=metal shaders                                   # converts it to Metal source
    ./build-metal/boot orig.exe <game dir> +com_skipIntroVideo 1

**Result:** the main menu renders on Metal at 60 fps on Metal 4 and on Metal 3 (`RT_RN_METAL3=1`), and no Vulkan
command is left as a trap. In the menu, 647 shaders convert (0 failures), 199 of 200 pipelines are made, and over
200,000 draws run with no GPU errors.

**In a level:** the first campaign level (`resource_ops`, reached from the menu with `RT_INPUT_SCRIPT=
"32000:enter,5000:enter,5000:enter,25000:space,3000:space"`) renders correctly, with lighting, shadows, the weapon,
the HUD and motion blur, at 108-120 fps on Metal 3 and Metal 4 (M3 Pro, 120 Hz display). No new shaders appear in
the level beyond the 647 captured in the menu, and there are no GPU errors.

The `GraphicsAPIWrapper_Vulkan_PC.cpp(1374)` assert came from occlusion queries. The engine reads them with
`VK_QUERY_RESULT_WAIT_BIT`, and since `vkCmdEndQuery` did nothing they were never available, so the reads returned
`VK_NOT_READY`. Now an occlusion query becomes available when its command buffer completes, and occlusion pools skip
the CPU-side reset, which raced reads of the previous frame's results. No assert fired in a 14,000-frame run. The
queries now count samples too (see the comparison below).

All 200 pipelines are now made. One vertex shader reads an input (location 4) that its pipeline's vertex input state
leaves out. Vulkan drivers tolerate that, but Metal refuses the pipeline, so such inputs now read zeros from a small
buffer bound at index 14 (`RN_ZERO_VB`), as MoltenVK does.

**Compared with KosmicKrisp (2026-12-08):** the same scripted run on both builds (`build/boot` from `main`, and
`build-metal/boot`), with screenshots from the input script (`shot=/path.ppm`; the Metal present now writes them too,
in the same PPM format), at 1275x825:

    RT_INPUT_SCRIPT="28000:shot=menu.ppm,4000:enter,5000:enter,5000:enter,20000:shot=loading.ppm,5000:space,3000:space,8000:shot=game1.ppm,4000:shot=game2.ppm"

- Main menu and loading screen: the same. The differences are the animated background and the logo's intro animation.
- Gameplay: brightness, colour, lighting, shadows, fog, the weapon, the HUD and post-processing match (mean
  difference under 0.2/255 per channel). With the same camera on both builds (the game saves a checkpoint at level
  load, so the first runs started in different places), 2.6-3% of pixels differ by more than 24/255, all on edges:
  the weapon's bob and the temporal anti-aliasing jitter.
- One difference was real: a spotlight's pool of light on the far door of the first corridor and the floor in front
  of it was missing on Metal, in every frame. (An earlier note here blamed orange and blue lamps above the door: that
  was game state from the different start, not the renderer.)

**The missing spotlight was occlusion counts.** DOOM 2016 builds its clustered light lists (16x8x24 cells, bindings 24
and 25 of the forward shader) on the CPU, and it drops a light whose occlusion query counts few samples: it uses
the count, not only whether it is zero. Queries that always read 1 sample took the door's light out of the list. The
light data itself was right: the GPU read the same rows the CPU wrote, and those rows put the door outside the one
light the cell listed. Occlusion queries now count samples with Metal visibility results (`rn_query.m`): one shared
buffer with a slot per query, given to every render pass, results accumulated across encoders, read when the
command buffer completes. The counts are plausible (a full-screen query counts 1,051,875 = 1275x825), the door now
matches KosmicKrisp on Metal 3 and Metal 4, and the frame rate is unchanged (108-120 fps).

How it was found, for the next one: the generated Metal source (`build-metal/shaders/source/*.metal`) is compiled
at launch, so editing it instruments a shader without a rebuild. The forward shader wrote debug values into an
8-bit target, read from `dump-now` dumps (Metal 3). That showed which light the door's cell listed, that its bounds
test failed, that the GPU read what the CPU wrote, and that three lights' cones held the door while the cell listed
none of them.

The overlays read 61 fps on KosmicKrisp and 109 on Metal for the same view. That isn't a performance comparison yet:
the KosmicKrisp build paces presents itself (vsync, frame cap), which wasn't matched.

The surface-extent asserts at startup (`RenderSystem_Vulkan_PC.cpp(597)`, `(598)`) are fixed: the surface reported
the layer's drawable size, which is only set once a swapchain exists, so it didn't match the engine's window size.
It now reports the window's client size in guest pixels, as Windows does. (KosmicKrisp has the same asserts, for
the same reason.)

`make RENDERER=metal app` builds `build-metal/DOOM.app` with the shaders: the Metal source goes in
`Contents/Resources/shaders_msl`, where the renderer looks first, and no Vulkan driver goes in. Started from outside
the repository, the app compiled its 647 shaders from the bundle (3 s cold) and played the level at 120 fps. It
stops with a message if `make RENDERER=metal shaders` hasn't been run.

**The installer:** `RENDERER=metal setup/macos/build_installer.sh` makes `DOOM-Recomp-Metal-macOS.dmg` (13 MB): the
source and no Vulkan driver. Its `scripts/build.sh` builds on the Metal renderer and collects the shaders from the
user's own copy of the game: a capture run (`RT_RN_SHADER_CAPTURE`) starts the game, which creates all 647 shaders as
it starts, and quits by itself after about 15 seconds; `make shaders` converts them. SPIRV-Cross is now built with
`clang++` alone (no cmake or ninja), so Apple's Command Line Tools are still all a user needs. A clean build from the
installer's source made an app that played the level at 120 fps, and its shaders were identical to the ones tested
here. Two fixes came with it: the capture no longer waits for a ray tracing pipeline DOOM 2016 never creates, and the
framework's `ShowCursor` no longer deadlocks with a mouse move at startup (framework branch `metal-renderer` on the
fork).

**Performance against KosmicKrisp (2026-12-08):** both builds from the same scripted run, standing in the first
corridor of resource_ops at 1275x825, vsync off on both (`+r_swapInterval 0`; KosmicKrisp turns the game's adaptive
vsync into immediate presents, the Metal renderer into vsync on, so it was set explicitly), no frame cap
(`RT_MAX_FPS=0` on the KosmicKrisp build), three runs each, alternating, 25 s measured in each. Frame and GPU times
come from Apple's Metal Performance HUD log (`MTL_HUD_ENABLED=1 MTL_HUD_LOG_ENABLED=1`), which measures both builds
the same way; CPU time from the process's CPU seconds; memory from `footprint`. M3 Pro, macOS 27.2.

| | Metal | KosmicKrisp | |
|---|---|---|---|
| frame rate | 196 fps (192-200) | 183 fps (181-186) | +7% |
| GPU time per frame | 3.34 ms | 4.60 ms | -27% |
| CPU time per frame (all threads) | 18.1 ms | 21.0 ms | -14% |
| 99th percentile frame time | 5.4-9.0 ms | 8.2-8.3 ms | about the same |
| memory footprint | 5.50 GB | 5.21 GB | +0.3 GB |

Both builds are CPU-bound here: a frame takes about 5 ms and the GPU about 3.3-4.6 ms of it. A CPU profile (`sample`
at 10-20 ms, self time from the call tree) puts 78% of the busy CPU time in the game's own translated code on both
builds; the graphics stack is small on both (Metal: our renderer and the runtime 2.4%, Apple's Metal driver 3.5%;
KosmicKrisp: the driver and the Vulkan loader 1.4%, the runtime 1.0%, Apple's Metal driver 3.2%). So in this scene
the renderer's CPU cost isn't what limits the frame rate, and engine-level hooks for draws wouldn't buy much; the
faster GPU work is the real gain. Why the GPU time is lower isn't known yet (the shaders go through SPIRV-Cross here,
through Mesa's compiler on KosmicKrisp). The extra 0.3 GB matches the HUD's GPU allocation (3,051 against 2,763 MB).

Not covered: busier scenes (combat, large areas), higher resolutions (where the GPU difference should matter more),
power draw, and other Macs.

A launch with no arguments (`open build-metal/DOOM.app`, as a double-click) found the game folder by itself and
started.

**Cleanup (2026-12-08):** the renderer now holds only what DOOM 2016 runs. A coverage run (Metal 4 and Metal 3,
clang's profile counters) showed which of its 522 functions ran; what never could was taken out:
- DOOM Eternal's engine hooks: its draw body, render pass and swap chain code, transfer ring, image streaming and
  every `GA()` engine address (`rn_engine.m`, `rn_copy.m`, `rn_image_native.m` and most of `rn_draw.m`,
  `rn_pass.m`, `rn_frame.m`, `rn_upload.m`);
- ray tracing (`rn_rt.m`, `tools/rt_glue.py`, `tools/rt_shaders.py`), sparse buffers, MetalFX (`rn_metalfx.m`) and
  HDR output, none of which DOOM 2016 asks for. The device offers what the game uses: Vulkan 1.0 with surface,
  win32_surface and swapchain (the exe names no other extension it can use);
- debug aids nothing reads any more (the GPU pass profiler, skip-by-name, the hitch log, live override files).
  Kept: `RT_RN_TRACE`, `RT_RN_STRICT`, `RT_RN_METAL3`, `RT_RN_FAMILY`, `RT_RN_MAX_FRAMES`, `RT_RN_TRACKED`,
  `RT_RN_NO_ORDER`, `RT_RN_DUMP_FRAME` / `dump-now` and `snap-now` (Metal 3), `RT_RN_LOG_PIPE`, the shader dump.

`src/render` went from about 8,100 to 4,000 lines. The shader conversion's output is byte for byte the same, and Metal
4, Metal 3 and the KosmicKrisp build all render the first level as before.

**Across the game (2026-12-08, Metal 4 unless said, M3 Pro):** scripted runs in a copy of the save folder
(`DOOM_DATA_DIR`), so no test touched the real saves. Every run: no Vulkan call without a native, no GPU error, no
shader missing from the library, no failed pipeline.
- New campaign into The UAC (Metal 4 and Metal 3): the opening (depth of field, the slab, breaking the chains), the
  pistol and the first zombies, a checkpoint save, death, the death menu, reload from the checkpoint. The reload's
  black loading screen is the same on KosmicKrisp.
- Resource Operations from a save, with each anti-aliasing mode (`r_antialiasing` 0-3 and the default), with
  motion blur, depth of field, SSR, SSDO, bloom, chromatic aberration, film grain and decals off, and fullscreen
  (the framework's emulated 1275x825 display mode scaled to the screen, as on KosmicKrisp).
- The Bink intro videos and the legal screen, played (not skipped).
- 8 minutes in a level: footprint flat at 5.41-5.42 GB, renderer memory steady once the level is loaded.

The other levels were reached later with developer commands (below: every campaign map and the Rune trials).

**Not done or checked yet** (as of 2026-12-09):
- why Metal allocates 0.3 GB more GPU memory, and why its GPU time is lower;
- the benchmark in busier scenes and at higher resolutions.

**Late shaders in a moved app (2026-12-09):** the app now carries the converter, `shaders.py` and SPIRV-Cross, in
`Contents/Resources/shadertools`, where `rn_shader_late` already looked first. The installer's build gets it through
`make app` too. Converting one shader needs only `python3` (Command Line Tools) and SPIRV-Cross, not Apple's offline
Metal compiler. Test: the app copied out of the repository, one shader taken out of its copy's manifest, run with its
own data folder. The app converted and compiled that shader by itself in 0.20 s and kept it in
`~/Library/Application Support/doom-recomp-metal/shaders-late`.

**Any level, for testing (2026-12-09):** `DOOM_DEV_COMMANDS=1` turns on the engine's developer commands (`map`,
`devmap`, `nextmap`, `god`, `noclip`, ...). A production build registers them but looks commands up only among the
production ones, so they came back as unknown commands. Two instruction patches in `tools/patches_gog.txt` (GOG
release only: a test aid, not meant for the Steam release or upstream) make it look among all of them and pass the Dev Mode check; `+devMode_enable 1` lets the
engine enter Dev Mode. The switch works only with a save folder of its own (`DOOM_DATA_DIR`), because the engine
marks every save made in Dev Mode as "cheat" for good. Without the switch the game is unchanged.

    DOOM_DEV_COMMANDS=1 DOOM_DATA_DIR=<scratch copy of the save folder> \
    RT_INPUT_SCRIPT="50000:space,6000:enter,2500:enter,8000:shot=/path/level.ppm" \
    ./build-metal/boot orig.exe <game dir> +com_skipIntroVideo 1 +devMode_enable 1 +map game/sp/argent_tower/argent_tower

The game opens its in-game menu when its window loses focus, as on Windows, and the menu then takes no scripted
input, so a scripted run stalls if another app comes to the front. (The passes below used `RT_KEEP_ACTIVE=1`, a
framework switch that kept the game from learning it lost focus; it lived on a framework test branch that has since
been dropped, and the branch now uses upstream's framework.)
`r_fullscreen "0"`, `r_windowWidth "1280"`, `r_windowHeight "720"` in the scratch folder's `DOOMConfig.local` keep
the run in a small window. The level's loading screen waits for SPACE, then a notice about achievements and Dev Mode waits for Enter (Accept),
and the in-game menu behind it for Enter (Resume). A copy of an existing save folder skips the first-run
brightness screen. The campaign's maps (from the game's resource index, alphabetical): `argent_tower`,
`bfg_division`, `blood_keep`, `blood_keep_b`, `blood_keep_c`, `intro`, `lazarus`, `lazarus_2`, `polar_core`,
`resource_ops`, `resource_ops_foundry`, `surface1`, `surface2`, `titan`, each as `game/sp/<name>/<name>`; the Rune
trials: `game/sp/challenges/ch01b` to `ch12`.

First result: Argent Energy Tower played on Metal 4 at 120 fps, with all 200 pipelines made, no shader the library
lacked and no GPU error.

**All campaign maps (2026-12-09, Metal 4, M3 Pro, 1280x720 window):** each of the 14 maps loaded with `+map`, past
the loading screen, the Dev Mode notice and the menu, about 45 s in the level with screenshots. On every map: all
200 pipelines made, no shader the library lacked (nothing converted late), no GPU error and no renderer
complaint after the level loaded. 13 maps rendered in the level as expected (lighting, fog, sky, fire, glass,
HUD, weapon), at 118-200 fps: intro, resource_ops, resource_ops_foundry, surface1, argent_tower, blood_keep,
bfg_division, lazarus, blood_keep_b, blood_keep_c, titan, polar_core, lazarus_2.

`surface2` (Argent Facility (Destroyed)) started with `map` or `devmap` shows a black scene with "Hell on Mars",
then the death menu, and the scripted Enter reloads the checkpoint in a loop. The KosmicKrisp build of the same
branch (`build/boot`, with `build/kosmickrisp` linked to the main checkout's driver) does the same, so this is how
that map starts from a command, not the renderer; KosmicKrisp ran it at 1-4 fps, Metal at 120. Reaching it needs
another start (a save from the end of blood_keep, or god mode) to be checked.

Not covered by this pass: playing through the levels (combat, bosses, cutscenes beyond the start), level-to-level
transitions at a mission's end (since played by hand: the next mission loaded and played), and the Rune trials
(tested next).

**Upstream framework merged (2026-12-09):** the framework's `metal-renderer` branch took upstream `main` (the opt-in
frame cap, the haptics switch, upstream's fix for the same ShowCursor deadlock, the Steam ownership check and a
translator update). After regenerating and rebuilding, Argent Energy Tower rendered as before at 120 fps. Later the
same day the framework branch was dropped (all it still added was `RT_KEEP_ACTIVE`): this branch now points at
upstream framework `main` (`7e2b6e3`), and Argent Energy Tower again rendered as before at 120 fps.

**Rune trials (2026-12-09, Metal 4, M3 Pro, 1280x720 window):** all 12 (`game/sp/challenges/ch01b`, `ch02`, `ch03`,
`ch04b`, `ch05` to `ch12`, loaded with `+map game/sp/challenges/<name>`) loaded and went into the trial. On every
one: all 200 pipelines made, no shader the library lacked, no GPU error, no Vulkan call without a native. In the
trials (Hell and UAC arenas, imps and other demons, fire, particles, timer and objective HUD) frames ran at 120-200
fps. With nobody playing, each trial's timer runs out and its results screen offers Retry; the scripted Enter takes
it, so some runs ended on the reload's loading screen (about 50 fps there). Those runs' trials were watched in the
level and rendered correctly.
