# Metal renderer for DOOM 2016 (from DOOM Eternal's renderer)

Branch `metal-spike`, from `main`. Framework moved to `c9854e3`, the commit DOOM-Eternal-Recomp uses.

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
`VK_NOT_READY`. Now an occlusion query becomes available when its command buffer completes and reads 1 ("visible"),
and occlusion pools skip the CPU-side reset, which raced reads of the previous frame's results. No assert fired in a
14,000-frame run.

All 200 pipelines are now made. One vertex shader reads an input (location 4) that its pipeline's vertex input state
leaves out. Vulkan drivers tolerate that, but Metal refuses the pipeline, so such inputs now read zeros from a small
buffer bound at index 14 (`RN_ZERO_VB`), as MoltenVK does.

**Compared with KosmicKrisp (2026-12-08):** the same scripted run on both builds (`build/boot` from `main`, and
`build-metal/boot`), with screenshots from the input script (`shot=/path.ppm`; the Metal present now writes them too,
in the same PPM format), at 1275x825:

    RT_INPUT_SCRIPT="28000:shot=menu.ppm,4000:enter,5000:enter,5000:enter,20000:shot=loading.ppm,5000:space,3000:space,8000:shot=game1.ppm,4000:shot=game2.ppm"

- Main menu and loading screen: the same. The differences are the animated background and the logo's intro animation.
- Gameplay: brightness, colour, lighting, shadows, fog, the weapon, the HUD and post-processing match (mean
  difference under 0.2/255 per channel; the HUD cancels out in a pixel diff). The camera is a few pixels off between
  the runs, so per-pixel numbers aren't meaningful in the world itself.
- One real difference, in both gameplay shots: the far door in the first corridor has a faint hex panel pattern on
  Metal (clear on KosmicKrisp), red streaks across it, and the two lamps above it are orange and blue instead of white.
  The copy code handles row length, image height and block-compressed formats correctly. A likely cause is DOOM 2016's
  virtual texturing (texture pages streamed in from the GPU's feedback): a surface whose pages aren't streamed in stays
  coarse. Not investigated yet.

The overlays read 61 fps on KosmicKrisp and 109 on Metal for the same view. That isn't a performance comparison yet:
the KosmicKrisp build paces presents itself (vsync, frame cap), which wasn't matched.

**Not done or checked yet:**
- the door and lamp difference above;
- occlusion queries count no samples (they always read "visible"), so the engine culls nothing with them;
- the surface-extent asserts at startup;
- the app bundle (`make app` doesn't carry the shaders yet) and the installer.
