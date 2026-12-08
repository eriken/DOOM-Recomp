// Descriptor set layouts, pools and sets (F_141c82210, F_141c25159 and the other descriptor sites). Sets keep what the
// engine writes into them; the draw milestone encodes a set into an argument buffer (laid out as SPIRV-Cross lays out
// that set for the shaders) when a draw first uses its current version.
#import <Metal/Metal.h>
#include <stdlib.h>
#include "rn.h"
#include "rn_objects.h"

typedef struct { VkStructureType sType; const void *pNext; } Chain;
static const void *find_chain(const void *next, VkStructureType t) {
    for (const Chain *s = next; s; s = s->pNext) if (s->sType == t) return s;
    return NULL;
}

// ---------------- layouts ----------------
static int by_binding(const void *a, const void *b) {
    return (int)((const VkDescriptorSetLayoutBinding *)a)->binding - (int)((const VkDescriptorSetLayoutBinding *)b)->binding;
}
// vkCreateDescriptorSetLayout(device, VkDescriptorSetLayoutCreateInfo*, alloc, *layout)
void I_vulkan_1_dll_vkCreateDescriptorSetLayout(CPU *c) {
    const VkDescriptorSetLayoutCreateInfo *ci = PTR(A1);
    RnSetLayout *l = calloc(1, sizeof *l);
    l->nbind = ci->bindingCount; l->flags = ci->flags;
    l->bind = calloc(l->nbind ? l->nbind : 1, sizeof *l->bind);
    l->first = calloc(l->nbind ? l->nbind : 1, sizeof *l->first);
    memcpy(l->bind, ci->pBindings, l->nbind * sizeof *l->bind);
    // binding flags (descriptor indexing) are given per binding in the engine's order: note the variable-count one
    const VkDescriptorSetLayoutBindingFlagsCreateInfo *bf = find_chain(ci->pNext, VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_BINDING_FLAGS_CREATE_INFO);
    uint32_t variable_binding = UINT32_MAX;
    if (bf) for (uint32_t i = 0; i < bf->bindingCount && i < l->nbind; i++)
        if (bf->pBindingFlags[i] & VK_DESCRIPTOR_BINDING_VARIABLE_DESCRIPTOR_COUNT_BIT) variable_binding = ci->pBindings[i].binding;
    for (uint32_t i = 0; i < l->nbind; i++) l->bind[i].pImmutableSamplers = NULL;   // TODO: immutable samplers, if the engine uses any
    qsort(l->bind, l->nbind, sizeof *l->bind, by_binding);
    for (uint32_t i = 0; i < l->nbind; i++) { l->first[i] = l->nslot; l->nslot += l->bind[i].descriptorCount; }
    l->variable_last = l->nbind && l->bind[l->nbind - 1].binding == variable_binding;
    *(uint64_t *)PTR(A3) = RN_TOKEN(l);
    RET(VK_SUCCESS);
}
void I_vulkan_1_dll_vkDestroyDescriptorSetLayout(CPU *c) { RnSetLayout *l = PTR(A1); if (l) { free(l->bind); free(l->first); free(l); } }
// the slot index of (binding, element) in a set of this layout, or UINT32_MAX
uint32_t rn_slot_of(const RnSetLayout *l, uint32_t binding, uint32_t element, uint32_t nslot) {
    if (binding < l->nbind && l->bind[binding].binding == binding) {   // bindings numbered 0..n-1: the usual case
        uint32_t s = l->first[binding] + element;
        return s < nslot ? s : UINT32_MAX;
    }
    for (uint32_t i = 0; i < l->nbind; i++) if (l->bind[i].binding == binding) {
        uint32_t s = l->first[i] + element;
        return s < nslot ? s : UINT32_MAX;
    }
    return UINT32_MAX;
}

// ---------------- pools and sets ----------------
typedef struct RnPool { RnSet **sets; uint32_t n, cap; } RnPool;
// Set versions come from one counter, never reused: caches of encoded sets are keyed by (set address, version), and
// a set freed and allocated again at the same address (the engine recreates its sets when ray tracing is switched)
// must not match the old one's entry (it did with per-set counts from 0: stale bindless tables, wrong UI textures).
static uint64_t set_versions;
static inline uint64_t next_version(void) { return __atomic_add_fetch(&set_versions, 1, __ATOMIC_RELAXED); }
// vkCreateDescriptorPool(device, VkDescriptorPoolCreateInfo*, alloc, *pool)
void I_vulkan_1_dll_vkCreateDescriptorPool(CPU *c) { *(uint64_t *)PTR(A3) = RN_TOKEN(calloc(1, sizeof(RnPool))); RET(VK_SUCCESS); }
static void pool_reset(RnPool *p) { for (uint32_t i = 0; i < p->n; i++) free(p->sets[i]); p->n = 0; }
void I_vulkan_1_dll_vkDestroyDescriptorPool(CPU *c) { RnPool *p = PTR(A1); if (p) { pool_reset(p); free(p->sets); free(p); } }
// vkResetDescriptorPool(device, pool, flags)
void I_vulkan_1_dll_vkResetDescriptorPool(CPU *c) { pool_reset(PTR(A1)); RET(VK_SUCCESS); }
// vkAllocateDescriptorSets(device, VkDescriptorSetAllocateInfo*, VkDescriptorSet*)
void I_vulkan_1_dll_vkAllocateDescriptorSets(CPU *c) {
    const VkDescriptorSetAllocateInfo *ai = PTR(A1);
    uint64_t *out = PTR(A2);
    RnPool *p = (RnPool *)(uintptr_t)ai->descriptorPool;
    const VkDescriptorSetVariableDescriptorCountAllocateInfo *vc =
        find_chain(ai->pNext, VK_STRUCTURE_TYPE_DESCRIPTOR_SET_VARIABLE_DESCRIPTOR_COUNT_ALLOCATE_INFO);
    for (uint32_t i = 0; i < ai->descriptorSetCount; i++) {
        RnSetLayout *l = (RnSetLayout *)(uintptr_t)ai->pSetLayouts[i];
        uint32_t n = l->nslot;
        if (l->variable_last && vc && i < vc->descriptorSetCount)   // the last binding holds as many as the engine asks for
            n = l->nslot - l->bind[l->nbind - 1].descriptorCount + vc->pDescriptorCounts[i];
        RnSet *s = calloc(1, sizeof *s + n * sizeof(RnSlot));
        s->layout = l; s->pool = p; s->nslot = n; s->version = next_version();
        for (uint32_t b = 0; b < l->nbind; b++)
            for (uint32_t e = 0; e < l->bind[b].descriptorCount && l->first[b] + e < n; e++) s->slot[l->first[b] + e].type = l->bind[b].descriptorType;
        if (p->n == p->cap) { p->cap = p->cap ? p->cap * 2 : 64; p->sets = realloc(p->sets, p->cap * sizeof *p->sets); }
        p->sets[p->n++] = s;
        out[i] = RN_TOKEN(s);
    }
    RET(VK_SUCCESS);
}
// vkFreeDescriptorSets(device, pool, count, sets)
void I_vulkan_1_dll_vkFreeDescriptorSets(CPU *c) {
    RnPool *p = PTR(A1); const uint64_t *sets = PTR(A3);
    for (uint32_t i = 0; i < (uint32_t)A2; i++) {
        RnSet *s = (RnSet *)(uintptr_t)sets[i];
        if (!s) continue;
        for (uint32_t k = 0; k < p->n; k++) if (p->sets[k] == s) { p->sets[k] = p->sets[--p->n]; break; }
        free(s);
    }
    RET(VK_SUCCESS);
}

// ---------------- updates ----------------
static void write_one(RnSet *s, uint32_t slot, VkDescriptorType t, const VkWriteDescriptorSet *w, uint32_t k) {
    RnSlot *d = &s->slot[slot];
    d->type = t;
    switch (t) {
    case VK_DESCRIPTOR_TYPE_SAMPLER:
        d->sampler = (RnSampler *)(uintptr_t)w->pImageInfo[k].sampler; break;
    case VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER:
        d->sampler = (RnSampler *)(uintptr_t)w->pImageInfo[k].sampler;
        d->obj = (void *)(uintptr_t)w->pImageInfo[k].imageView; break;
    case VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE: case VK_DESCRIPTOR_TYPE_STORAGE_IMAGE: case VK_DESCRIPTOR_TYPE_INPUT_ATTACHMENT:
        d->obj = (void *)(uintptr_t)w->pImageInfo[k].imageView; break;
    case VK_DESCRIPTOR_TYPE_UNIFORM_TEXEL_BUFFER: case VK_DESCRIPTOR_TYPE_STORAGE_TEXEL_BUFFER:
        d->obj = (void *)(uintptr_t)w->pTexelBufferView[k]; break;
    case VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_KHR: {   // rn_rt.m: the RnAccel, from the write's pNext
        const VkBaseInStructure *n = w->pNext;
        while (n && n->sType != VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET_ACCELERATION_STRUCTURE_KHR) n = n->pNext;
        const VkWriteDescriptorSetAccelerationStructureKHR *a = (const void *)n;
        d->obj = a && k < a->accelerationStructureCount ? (void *)(uintptr_t)a->pAccelerationStructures[k] : NULL;
        break;
    }
    default:   // uniform / storage buffers, dynamic or not
        d->obj = (void *)(uintptr_t)w->pBufferInfo[k].buffer;
        d->offset = w->pBufferInfo[k].offset; d->range = w->pBufferInfo[k].range;
        if (d->obj) { RnBuffer *sb = d->obj; rn_sparse_check(sb->mtl, sb->offset + d->offset, d->range == VK_WHOLE_SIZE ? sb->size - d->offset : d->range, "a descriptor"); }
        break;
    }
}
// vkUpdateDescriptorSets(device, writeCount, VkWriteDescriptorSet*, copyCount, VkCopyDescriptorSet*)
void I_vulkan_1_dll_vkUpdateDescriptorSets(CPU *c) {
    const VkWriteDescriptorSet *ws = PTR(A2); const VkCopyDescriptorSet *cs = PTR(AN(4));
    for (uint32_t i = 0; i < (uint32_t)A1; i++) {
        const VkWriteDescriptorSet *w = &ws[i];
        RnSet *s = (RnSet *)(uintptr_t)w->dstSet;
        // a write runs on into the following bindings when it is longer than its binding (Vulkan's consecutive-binding
        // rule): slots are contiguous in binding order, so it is one run of slots
        uint32_t slot = rn_slot_of(s->layout, w->dstBinding, w->dstArrayElement, s->nslot);
        for (uint32_t k = 0; k < w->descriptorCount && slot != UINT32_MAX && slot + k < s->nslot; k++)
            write_one(s, slot + k, w->descriptorType, w, k);
        __atomic_store_n(&s->version, next_version(), __ATOMIC_RELEASE);
    }
    for (uint32_t i = 0; i < (uint32_t)A3; i++) {
        const VkCopyDescriptorSet *cp = &cs[i];
        RnSet *src = (RnSet *)(uintptr_t)cp->srcSet, *dst = (RnSet *)(uintptr_t)cp->dstSet;
        uint32_t a = rn_slot_of(src->layout, cp->srcBinding, cp->srcArrayElement, src->nslot);
        uint32_t b = rn_slot_of(dst->layout, cp->dstBinding, cp->dstArrayElement, dst->nslot);
        for (uint32_t k = 0; k < cp->descriptorCount && a != UINT32_MAX && b != UINT32_MAX && a + k < src->nslot && b + k < dst->nslot; k++)
            dst->slot[b + k] = src->slot[a + k];
        __atomic_store_n(&dst->version, next_version(), __ATOMIC_RELEASE);
    }
}
