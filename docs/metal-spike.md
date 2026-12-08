# Metal renderer spike (DOOM 2016 on DOOM Eternal's renderer)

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
