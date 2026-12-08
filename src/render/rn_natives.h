// The Vulkan commands that have a native in src/render (each marked RN_NATIVE_<name> 1). rn_trap.c generates a strong
// trap for every other command the engine names. Add a line here with every new native.
#pragma once
// rn_device.m: device bring-up
#define RN_NATIVE_vkGetDeviceProcAddr 1
// rn_frame.m: pipeline barriers (memory barriers inside compute encoders: hazard tracking is off)
#define RN_NATIVE_vkCmdPipelineBarrier 1
// rn_mtl.m: waiting for the GPU
#define RN_NATIVE_vkDeviceWaitIdle 1
#define RN_NATIVE_vkGetInstanceProcAddr 1
#define RN_NATIVE_vkEnumerateInstanceExtensionProperties 1
#define RN_NATIVE_vkEnumerateDeviceExtensionProperties 1
#define RN_NATIVE_vkCreateInstance 1
#define RN_NATIVE_vkDestroyInstance 1
#define RN_NATIVE_vkEnumeratePhysicalDevices 1
#define RN_NATIVE_vkGetPhysicalDeviceProperties 1
#define RN_NATIVE_vkGetPhysicalDeviceQueueFamilyProperties 1
#define RN_NATIVE_vkGetPhysicalDeviceMemoryProperties 1
#define RN_NATIVE_vkGetPhysicalDeviceFormatProperties 1
#define RN_NATIVE_vkCreateWin32SurfaceKHR 1
#define RN_NATIVE_vkGetPhysicalDeviceSurfaceSupportKHR 1
#define RN_NATIVE_vkGetPhysicalDeviceSurfaceCapabilitiesKHR 1
#define RN_NATIVE_vkGetPhysicalDeviceSurfaceFormatsKHR 1
#define RN_NATIVE_vkGetPhysicalDeviceSurfacePresentModesKHR 1
#define RN_NATIVE_vkCreateDevice 1
#define RN_NATIVE_vkDestroyDevice 1
#define RN_NATIVE_vkGetDeviceQueue 1
// rn_resource.m: memory, buffers, command pools / buffers, fences, semaphores
#define RN_NATIVE_vkAllocateMemory 1
#define RN_NATIVE_vkFreeMemory 1
#define RN_NATIVE_vkMapMemory 1
#define RN_NATIVE_vkUnmapMemory 1
#define RN_NATIVE_vkCreateBuffer 1
#define RN_NATIVE_vkDestroyBuffer 1
#define RN_NATIVE_vkGetBufferMemoryRequirements 1
#define RN_NATIVE_vkBindBufferMemory 1
#define RN_NATIVE_vkCreateCommandPool 1
#define RN_NATIVE_vkDestroyCommandPool 1
#define RN_NATIVE_vkAllocateCommandBuffers 1
#define RN_NATIVE_vkCreateFence 1
#define RN_NATIVE_vkCreateSemaphore 1
#define RN_NATIVE_vkDestroyFence 1
#define RN_NATIVE_vkDestroySemaphore 1
#define RN_NATIVE_vkGetFenceStatus 1
#define RN_NATIVE_vkResetFences 1
#define RN_NATIVE_vkWaitForFences 1
// rn_image.m: images, views, samplers
#define RN_NATIVE_vkCreateImage 1
#define RN_NATIVE_vkDestroyImage 1
#define RN_NATIVE_vkGetImageMemoryRequirements 1
#define RN_NATIVE_vkBindImageMemory 1
#define RN_NATIVE_vkCreateImageView 1
#define RN_NATIVE_vkDestroyImageView 1
#define RN_NATIVE_vkCreateSampler 1
#define RN_NATIVE_vkDestroySampler 1
// rn_descriptor.m: descriptor set layouts, pools, sets
#define RN_NATIVE_vkCreateDescriptorSetLayout 1
#define RN_NATIVE_vkDestroyDescriptorSetLayout 1
#define RN_NATIVE_vkCreateDescriptorPool 1
#define RN_NATIVE_vkDestroyDescriptorPool 1
#define RN_NATIVE_vkResetDescriptorPool 1
#define RN_NATIVE_vkAllocateDescriptorSets 1
#define RN_NATIVE_vkFreeDescriptorSets 1
#define RN_NATIVE_vkUpdateDescriptorSets 1
// rn_query.m: query pools (GPU timestamps)
#define RN_NATIVE_vkCreateQueryPool 1
#define RN_NATIVE_vkDestroyQueryPool 1
#define RN_NATIVE_vkCmdResetQueryPool 1
#define RN_NATIVE_vkCmdWriteTimestamp 1
#define RN_NATIVE_vkGetQueryPoolResults 1
#define RN_NATIVE_vkCmdCopyQueryPoolResults 1
// rn_vk.m: pipeline and descriptor set binding
#define RN_NATIVE_vkCmdBindPipeline 1
#define RN_NATIVE_vkCmdBindDescriptorSets 1
// rn_vk.m: DOOM 2016's Vulkan 1.0 recording, at the API level (vkGetPhysicalDeviceFeatures: rn_device.m)
#define RN_NATIVE_vkGetPhysicalDeviceFeatures 1
#define RN_NATIVE_vkCreateShaderModule 1
#define RN_NATIVE_vkDestroyShaderModule 1
#define RN_NATIVE_vkCreatePipelineLayout 1
#define RN_NATIVE_vkDestroyPipelineLayout 1
#define RN_NATIVE_vkCreateRenderPass 1
#define RN_NATIVE_vkDestroyRenderPass 1
#define RN_NATIVE_vkCreateFramebuffer 1
#define RN_NATIVE_vkDestroyFramebuffer 1
#define RN_NATIVE_vkCreateGraphicsPipelines 1
#define RN_NATIVE_vkCreateComputePipelines 1
#define RN_NATIVE_vkDestroyPipeline 1
#define RN_NATIVE_vkBeginCommandBuffer 1
#define RN_NATIVE_vkEndCommandBuffer 1
#define RN_NATIVE_vkQueueSubmit 1
#define RN_NATIVE_vkQueueWaitIdle 1
#define RN_NATIVE_vkFreeCommandBuffers 1
#define RN_NATIVE_vkFlushMappedMemoryRanges 1
#define RN_NATIVE_vkCmdBeginRenderPass 1
#define RN_NATIVE_vkCmdEndRenderPass 1
#define RN_NATIVE_vkCmdBindVertexBuffers 1
#define RN_NATIVE_vkCmdBindIndexBuffer 1
#define RN_NATIVE_vkCmdSetViewport 1
#define RN_NATIVE_vkCmdSetScissor 1
#define RN_NATIVE_vkCmdSetStencilCompareMask 1
#define RN_NATIVE_vkCmdSetStencilReference 1
#define RN_NATIVE_vkCmdSetDepthBias 1
#define RN_NATIVE_vkCmdDrawIndexed 1
#define RN_NATIVE_vkCmdDrawIndexedIndirect 1
#define RN_NATIVE_vkCmdDispatch 1
#define RN_NATIVE_vkCmdCopyBuffer 1
#define RN_NATIVE_vkCmdCopyBufferToImage 1
#define RN_NATIVE_vkCmdCopyImageToBuffer 1
#define RN_NATIVE_vkCmdBeginQuery 1
#define RN_NATIVE_vkCmdEndQuery 1
#define RN_NATIVE_vkCreateSwapchainKHR 1
#define RN_NATIVE_vkDestroySwapchainKHR 1
#define RN_NATIVE_vkGetSwapchainImagesKHR 1
#define RN_NATIVE_vkAcquireNextImageKHR 1
#define RN_NATIVE_vkQueuePresentKHR 1
