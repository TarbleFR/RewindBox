// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Native Apple Metal RHI C-ABI (Phase 0-1: device, CAMetalLayer, unified 16 KiB no-copy,
// size-class MTLHeap suballocator, TBDR MTLStorageModeMemoryless, and live telemetry).

#ifndef REWINDBOX_MELONX_METAL_RHI_H
#define REWINDBOX_MELONX_METAL_RHI_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define RBX_METAL_RHI_ABI_VERSION 1u

typedef uint64_t rbx_metal_device_t;
typedef uint64_t rbx_metal_buffer_t;
typedef uint64_t rbx_metal_texture_t;

typedef enum rbx_metal_status_t : int32_t {
    RBX_METAL_OK              = 0,
    RBX_METAL_ERR_INVALID_ARG = -1,
    RBX_METAL_ERR_NO_DEVICE   = -2,
    RBX_METAL_ERR_OOM         = -3,
    RBX_METAL_ERR_UNSUPPORTED = -4,
    RBX_METAL_ERR_ALIGNMENT   = -5,
    RBX_METAL_ERR_LAYER       = -6,
    RBX_METAL_ERR_INTERNAL    = -7
} rbx_metal_status_t;

typedef enum rbx_metal_storage_t : uint32_t {
    RBX_METAL_STORAGE_PRIVATE        = 0u,
    RBX_METAL_STORAGE_SHARED         = 1u,
    RBX_METAL_STORAGE_MEMORYLESS     = 2u,
    RBX_METAL_STORAGE_UNIFIED_NOCOPY = 3u
} rbx_metal_storage_t;

typedef enum rbx_metal_buffer_usage_t : uint32_t {
    RBX_METAL_BUF_DEFAULT  = 0u,
    RBX_METAL_BUF_UNIFORM  = 1u << 0,
    RBX_METAL_BUF_VERTEX   = 1u << 1,
    RBX_METAL_BUF_INDEX    = 1u << 2,
    RBX_METAL_BUF_STORAGE  = 1u << 3,
    RBX_METAL_BUF_STAGING  = 1u << 4,
    RBX_METAL_BUF_INDIRECT = 1u << 5
} rbx_metal_buffer_usage_t;

typedef enum rbx_metal_texture_type_t : uint32_t {
    RBX_METAL_TEX_1D         = 0u,
    RBX_METAL_TEX_2D         = 1u,
    RBX_METAL_TEX_2D_ARRAY   = 2u,
    RBX_METAL_TEX_3D         = 3u,
    RBX_METAL_TEX_CUBE       = 4u,
    RBX_METAL_TEX_CUBE_ARRAY = 5u,
    RBX_METAL_TEX_2D_MS      = 6u
} rbx_metal_texture_type_t;

typedef enum rbx_metal_texture_usage_t : uint32_t {
    RBX_METAL_TEX_USAGE_SHADER_READ   = 1u << 0,
    RBX_METAL_TEX_USAGE_SHADER_WRITE  = 1u << 1,
    RBX_METAL_TEX_USAGE_RENDER_TARGET = 1u << 2,
    RBX_METAL_TEX_USAGE_PIXEL_VIEW    = 1u << 3,
    RBX_METAL_TEX_USAGE_TRANSIENT_RT  = 1u << 4
} rbx_metal_texture_usage_t;

typedef enum rbx_metal_pixel_format_t : uint32_t {
    RBX_METAL_FMT_INVALID          = 0u,
    RBX_METAL_FMT_R8_UNORM         = 1u,
    RBX_METAL_FMT_RG8_UNORM        = 2u,
    RBX_METAL_FMT_RGBA8_UNORM      = 3u,
    RBX_METAL_FMT_RGBA8_SRGB       = 4u,
    RBX_METAL_FMT_BGRA8_UNORM      = 5u,
    RBX_METAL_FMT_BGRA8_SRGB       = 6u,
    RBX_METAL_FMT_R16_FLOAT        = 7u,
    RBX_METAL_FMT_RG16_FLOAT       = 8u,
    RBX_METAL_FMT_RGBA16_FLOAT     = 9u,
    RBX_METAL_FMT_R32_FLOAT        = 10u,
    RBX_METAL_FMT_RG32_FLOAT       = 11u,
    RBX_METAL_FMT_RGBA32_FLOAT     = 12u,
    RBX_METAL_FMT_R11G11B10_FLOAT  = 13u,
    RBX_METAL_FMT_RGB10A2_UNORM    = 14u,
    RBX_METAL_FMT_D16_UNORM        = 15u,
    RBX_METAL_FMT_D24_UNORM_S8     = 16u,
    RBX_METAL_FMT_D32_FLOAT        = 17u,
    RBX_METAL_FMT_D32_FLOAT_S8     = 18u,
    RBX_METAL_FMT_ASTC_4X4_LDR     = 19u,
    RBX_METAL_FMT_ASTC_4X4_SRGB    = 20u,
    RBX_METAL_FMT_ASTC_5X4_LDR     = 21u,
    RBX_METAL_FMT_ASTC_5X4_SRGB    = 22u,
    RBX_METAL_FMT_ASTC_5X5_LDR     = 23u,
    RBX_METAL_FMT_ASTC_5X5_SRGB    = 24u,
    RBX_METAL_FMT_ASTC_6X5_LDR     = 25u,
    RBX_METAL_FMT_ASTC_6X5_SRGB    = 26u,
    RBX_METAL_FMT_ASTC_6X6_LDR     = 27u,
    RBX_METAL_FMT_ASTC_6X6_SRGB    = 28u,
    RBX_METAL_FMT_ASTC_8X5_LDR     = 29u,
    RBX_METAL_FMT_ASTC_8X5_SRGB    = 30u,
    RBX_METAL_FMT_ASTC_8X6_LDR     = 31u,
    RBX_METAL_FMT_ASTC_8X6_SRGB    = 32u,
    RBX_METAL_FMT_ASTC_8X8_LDR     = 33u,
    RBX_METAL_FMT_ASTC_8X8_SRGB    = 34u,
    RBX_METAL_FMT_ASTC_10X5_LDR    = 35u,
    RBX_METAL_FMT_ASTC_10X5_SRGB   = 36u,
    RBX_METAL_FMT_ASTC_10X6_LDR    = 37u,
    RBX_METAL_FMT_ASTC_10X6_SRGB   = 38u,
    RBX_METAL_FMT_ASTC_10X8_LDR    = 39u,
    RBX_METAL_FMT_ASTC_10X8_SRGB   = 40u,
    RBX_METAL_FMT_ASTC_10X10_LDR   = 41u,
    RBX_METAL_FMT_ASTC_10X10_SRGB  = 42u,
    RBX_METAL_FMT_ASTC_12X10_LDR   = 43u,
    RBX_METAL_FMT_ASTC_12X10_SRGB  = 44u,
    RBX_METAL_FMT_ASTC_12X12_LDR   = 45u,
    RBX_METAL_FMT_ASTC_12X12_SRGB  = 46u,
    RBX_METAL_FMT_BC1_RGBA_UNORM   = 47u,
    RBX_METAL_FMT_BC1_RGBA_SRGB    = 48u,
    RBX_METAL_FMT_BC2_UNORM        = 49u,
    RBX_METAL_FMT_BC2_SRGB         = 50u,
    RBX_METAL_FMT_BC3_UNORM        = 51u,
    RBX_METAL_FMT_BC3_SRGB         = 52u,
    RBX_METAL_FMT_BC4_UNORM        = 53u,
    RBX_METAL_FMT_BC5_UNORM        = 54u,
    RBX_METAL_FMT_BC6H_UF16        = 55u,
    RBX_METAL_FMT_BC7_UNORM        = 56u,
    RBX_METAL_FMT_BC7_SRGB         = 57u
} rbx_metal_pixel_format_t;

typedef struct rbx_metal_caps_t {
    uint32_t abi_version;
    uint32_t max_buffer_length_mb;
    uint32_t max_texture_2d_size;
    uint32_t max_texture_3d_size;
    uint32_t max_texture_layers;
    uint32_t page_size_bytes;
    uint32_t gpu_family_apple;
    uint32_t argument_buffers_tier;
    uint64_t recommended_max_working_set_bytes;
    uint8_t  has_unified_memory;
    uint8_t  supports_nocopy_16k;
    uint8_t  supports_memoryless_rt;
    uint8_t  supports_residency_sets;
    uint8_t  supports_astc;
    uint8_t  supports_bc_formats;
    uint8_t  supports_barycentric;
    uint8_t  supports_shader_bfloat16;
    char     device_name[128];
} rbx_metal_caps_t;

typedef struct rbx_metal_texture_desc_t {
    uint32_t width;
    uint32_t height;
    uint32_t depth_or_layers;
    uint32_t mip_levels;
    uint32_t sample_count;
    uint32_t texture_type;
    uint32_t pixel_format;
    uint32_t usage;
    uint32_t storage_hint;
    uint8_t  allow_heap_suballoc;
    uint8_t  reserved[3];
} rbx_metal_texture_desc_t;

typedef struct rbx_metal_memory_stats_t {
    uint64_t device_current_allocated_bytes;
    uint64_t device_recommended_max_bytes;
    uint64_t peak_allocated_bytes;
    uint64_t heaps_bytes;
    uint64_t heaps_used_bytes;
    uint64_t unified_nocopy_bytes;
    uint64_t shared_buffers_bytes;
    uint64_t private_buffers_bytes;
    uint64_t textures_private_bytes;
    uint64_t textures_memoryless_virtual_bytes;
    uint64_t argument_buffers_bytes;
    uint32_t heaps_count;
    uint32_t unified_nocopy_count;
    uint32_t shared_buffers_count;
    uint32_t private_buffers_count;
    uint32_t textures_private_count;
    uint32_t textures_memoryless_count;
    uint32_t trim_passes;
    uint32_t reserved0;
    uint64_t trim_reclaimed_bytes;
} rbx_metal_memory_stats_t;

typedef void (*rbx_metal_release_cb_t)(void *user_ctx, void *host_ptr, uint64_t size);

/* Phase 0: ABI, device, capabilities, CAMetalLayer presentation probe */
uint32_t rbx_metal_abi_version(void);

rbx_metal_status_t rbx_metal_device_create(
    void *ca_metal_layer,
    rbx_metal_device_t *out_device,
    rbx_metal_caps_t *out_caps);

void rbx_metal_device_destroy(rbx_metal_device_t device);

rbx_metal_status_t rbx_metal_device_set_layer(
    rbx_metal_device_t device,
    void *ca_metal_layer);

rbx_metal_status_t rbx_metal_device_resize_layer(
    rbx_metal_device_t device,
    uint32_t width,
    uint32_t height,
    float contents_scale);

rbx_metal_status_t rbx_metal_device_present_clear_probe(
    rbx_metal_device_t device,
    float r,
    float g,
    float b,
    float a);

/* Phase 1: unified 16 KiB no-copy buffers, size-class MTLHeap allocator, TBDR Memoryless */
rbx_metal_status_t rbx_metal_buffer_create(
    rbx_metal_device_t device,
    uint64_t size,
    uint32_t storage,
    uint32_t usage,
    uint8_t allow_heap_suballoc,
    rbx_metal_buffer_t *out_buffer);

rbx_metal_status_t rbx_metal_buffer_create_unified_nocopy(
    rbx_metal_device_t device,
    void *host_ptr,
    uint64_t size,
    uint32_t usage,
    rbx_metal_release_cb_t release_cb,
    void *user_ctx,
    rbx_metal_buffer_t *out_buffer);

void rbx_metal_buffer_destroy(
    rbx_metal_device_t device,
    rbx_metal_buffer_t buffer);

void *rbx_metal_buffer_contents(
    rbx_metal_device_t device,
    rbx_metal_buffer_t buffer,
    uint64_t *out_size);

rbx_metal_status_t rbx_metal_buffer_write(
    rbx_metal_device_t device,
    rbx_metal_buffer_t buffer,
    uint64_t offset,
    const void *src,
    uint64_t size);

rbx_metal_status_t rbx_metal_buffer_read(
    rbx_metal_device_t device,
    rbx_metal_buffer_t buffer,
    uint64_t offset,
    void *dst,
    uint64_t size);

rbx_metal_status_t rbx_metal_buffer_copy(
    rbx_metal_device_t device,
    rbx_metal_buffer_t src,
    uint64_t src_offset,
    rbx_metal_buffer_t dst,
    uint64_t dst_offset,
    uint64_t size);

rbx_metal_status_t rbx_metal_texture_create(
    rbx_metal_device_t device,
    const rbx_metal_texture_desc_t *desc,
    rbx_metal_texture_t *out_texture,
    uint32_t *out_effective_storage);

void rbx_metal_texture_destroy(
    rbx_metal_device_t device,
    rbx_metal_texture_t texture);

rbx_metal_status_t rbx_metal_texture_upload_2d(
    rbx_metal_device_t device,
    rbx_metal_texture_t texture,
    uint32_t mip_level,
    uint32_t slice,
    uint32_t x,
    uint32_t y,
    uint32_t width,
    uint32_t height,
    uint32_t bytes_per_row,
    const void *pixels,
    uint64_t pixel_bytes);

rbx_metal_status_t rbx_metal_memory_trim(
    rbx_metal_device_t device,
    int32_t device_available_percent,
    uint64_t *out_reclaimed_bytes);

rbx_metal_status_t rbx_metal_get_memory_stats(
    rbx_metal_device_t device,
    rbx_metal_memory_stats_t *out_stats);

int32_t rbx_metal_format_memory_summary(
    rbx_metal_device_t device,
    char *output,
    int32_t capacity);

#ifdef __cplusplus
}
#endif

#endif /* REWINDBOX_MELONX_METAL_RHI_H */
