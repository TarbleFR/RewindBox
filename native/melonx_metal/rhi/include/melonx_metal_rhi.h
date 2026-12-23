// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Native Apple Metal RHI C-ABI (v2: Phases 0-4 complete).
// - Phase 0-1: device, CAMetalLayer, unified 16 KiB no-copy, MTLHeap, Memoryless, telemetry.
// - Phase 2: SPIR-V -> MSL 3.1 (SPIRV-Cross), MTLBinaryArchive, pipeline dedup, async cancel.
// - Phase 3: direct render/compute/blit encoding, Tier 2 bindless arrays, MTLResidencySet,
//            MTLSharedEvent syncs, and direct CAMetalLayer presentation with pacing.
// - Phase 4: texture views/swizzles, TextureBuffer views, scaled/format-converting blits,
//            visibilityResultBuffer occlusion queries.

#ifndef REWINDBOX_MELONX_METAL_RHI_H
#define REWINDBOX_MELONX_METAL_RHI_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define RBX_METAL_RHI_ABI_VERSION 2u

#define RBX_METAL_FEATURE_METAL4            (1u << 0)
#define RBX_METAL_FEATURE_METAL4_COMPILER   (1u << 1)
#define RBX_METAL_FEATURE_METAL4_QUEUE      (1u << 2)
#define RBX_METAL_FEATURE_METALFX_SPATIAL   (1u << 3)
#define RBX_METAL_FEATURE_PROMOTION_120HZ   (1u << 4)

typedef uint64_t rbx_metal_device_t;
typedef uint64_t rbx_metal_buffer_t;
typedef uint64_t rbx_metal_texture_t;
typedef uint64_t rbx_metal_sampler_t;
typedef uint64_t rbx_metal_shader_t;
typedef uint64_t rbx_metal_pipeline_t;
typedef uint64_t rbx_metal_archive_t;
typedef uint64_t rbx_metal_resource_array_t;
typedef uint64_t rbx_metal_query_t;

typedef enum rbx_metal_status_t : int32_t {
    RBX_METAL_OK                 = 0,
    RBX_METAL_ERR_INVALID_ARG    = -1,
    RBX_METAL_ERR_NO_DEVICE      = -2,
    RBX_METAL_ERR_OOM            = -3,
    RBX_METAL_ERR_UNSUPPORTED    = -4,
    RBX_METAL_ERR_ALIGNMENT      = -5,
    RBX_METAL_ERR_LAYER          = -6,
    RBX_METAL_ERR_INTERNAL       = -7,
    RBX_METAL_ERR_SHADER_COMPILE = -8,
    RBX_METAL_ERR_PIPELINE       = -9,
    RBX_METAL_ERR_CANCELLED      = -10,
    RBX_METAL_ERR_ARCHIVE        = -11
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
    RBX_METAL_TEX_1D          = 0u,
    RBX_METAL_TEX_2D          = 1u,
    RBX_METAL_TEX_2D_ARRAY    = 2u,
    RBX_METAL_TEX_3D          = 3u,
    RBX_METAL_TEX_CUBE        = 4u,
    RBX_METAL_TEX_CUBE_ARRAY  = 5u,
    RBX_METAL_TEX_2D_MS       = 6u,
    RBX_METAL_TEX_1D_ARRAY    = 7u,
    RBX_METAL_TEX_2D_MS_ARRAY = 8u,
    RBX_METAL_TEX_BUFFER      = 9u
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
    RBX_METAL_FMT_BC7_SRGB         = 57u,
    /* Extended Phase 2-4 pixel formats */
    RBX_METAL_FMT_R8_SNORM         = 58u,
    RBX_METAL_FMT_R8_UINT          = 59u,
    RBX_METAL_FMT_R8_SINT          = 60u,
    RBX_METAL_FMT_RG8_SNORM        = 61u,
    RBX_METAL_FMT_RG8_UINT         = 62u,
    RBX_METAL_FMT_RG8_SINT         = 63u,
    RBX_METAL_FMT_RGBA8_SNORM      = 64u,
    RBX_METAL_FMT_RGBA8_UINT       = 65u,
    RBX_METAL_FMT_RGBA8_SINT       = 66u,
    RBX_METAL_FMT_R16_UNORM        = 67u,
    RBX_METAL_FMT_R16_SNORM        = 68u,
    RBX_METAL_FMT_R16_UINT         = 69u,
    RBX_METAL_FMT_R16_SINT         = 70u,
    RBX_METAL_FMT_RG16_UNORM       = 71u,
    RBX_METAL_FMT_RG16_SNORM       = 72u,
    RBX_METAL_FMT_RG16_UINT        = 73u,
    RBX_METAL_FMT_RG16_SINT        = 74u,
    RBX_METAL_FMT_RGBA16_UNORM     = 75u,
    RBX_METAL_FMT_RGBA16_SNORM     = 76u,
    RBX_METAL_FMT_RGBA16_UINT      = 77u,
    RBX_METAL_FMT_RGBA16_SINT      = 78u,
    RBX_METAL_FMT_R32_UINT         = 79u,
    RBX_METAL_FMT_R32_SINT         = 80u,
    RBX_METAL_FMT_RG32_UINT        = 81u,
    RBX_METAL_FMT_RG32_SINT        = 82u,
    RBX_METAL_FMT_RGBA32_UINT      = 83u,
    RBX_METAL_FMT_RGBA32_SINT      = 84u,
    RBX_METAL_FMT_S8_UINT          = 85u,
    RBX_METAL_FMT_RGB9E5_FLOAT     = 86u,
    RBX_METAL_FMT_RGB10A2_UINT     = 87u,
    RBX_METAL_FMT_BGR10A2_UNORM    = 88u,
    RBX_METAL_FMT_B5G6R5_UNORM     = 89u,
    RBX_METAL_FMT_BGR5A1_UNORM     = 90u,
    RBX_METAL_FMT_A1BGR5_UNORM     = 91u,
    RBX_METAL_FMT_ABGR4_UNORM      = 92u,
    RBX_METAL_FMT_ETC2_RGB8        = 93u,
    RBX_METAL_FMT_ETC2_RGB8_SRGB   = 94u,
    RBX_METAL_FMT_ETC2_RGB8A1      = 95u,
    RBX_METAL_FMT_ETC2_RGB8A1_SRGB = 96u,
    RBX_METAL_FMT_EAC_RGBA8        = 97u,
    RBX_METAL_FMT_EAC_RGBA8_SRGB   = 98u,
    RBX_METAL_FMT_EAC_R11_UNORM    = 99u,
    RBX_METAL_FMT_EAC_R11_SNORM    = 100u,
    RBX_METAL_FMT_EAC_RG11_UNORM   = 101u,
    RBX_METAL_FMT_EAC_RG11_SNORM   = 102u,
    RBX_METAL_FMT_BC4_SNORM        = 103u,
    RBX_METAL_FMT_BC5_SNORM        = 104u,
    RBX_METAL_FMT_BC6H_SF16        = 105u,
    RBX_METAL_FMT_X32_S8           = 106u
} rbx_metal_pixel_format_t;

typedef enum rbx_metal_vertex_format_t : uint32_t {
    RBX_METAL_VFMT_INVALID      = 0u,
    RBX_METAL_VFMT_UCHAR        = 1u,
    RBX_METAL_VFMT_CHAR         = 2u,
    RBX_METAL_VFMT_UCHAR_NORM   = 3u,
    RBX_METAL_VFMT_CHAR_NORM    = 4u,
    RBX_METAL_VFMT_UCHAR2       = 5u,
    RBX_METAL_VFMT_CHAR2        = 6u,
    RBX_METAL_VFMT_UCHAR2_NORM  = 7u,
    RBX_METAL_VFMT_CHAR2_NORM   = 8u,
    RBX_METAL_VFMT_UCHAR3       = 9u,
    RBX_METAL_VFMT_CHAR3        = 10u,
    RBX_METAL_VFMT_UCHAR3_NORM  = 11u,
    RBX_METAL_VFMT_CHAR3_NORM   = 12u,
    RBX_METAL_VFMT_UCHAR4       = 13u,
    RBX_METAL_VFMT_CHAR4        = 14u,
    RBX_METAL_VFMT_UCHAR4_NORM  = 15u,
    RBX_METAL_VFMT_CHAR4_NORM   = 16u,
    RBX_METAL_VFMT_USHORT       = 17u,
    RBX_METAL_VFMT_SHORT        = 18u,
    RBX_METAL_VFMT_USHORT_NORM  = 19u,
    RBX_METAL_VFMT_SHORT_NORM   = 20u,
    RBX_METAL_VFMT_HALF         = 21u,
    RBX_METAL_VFMT_USHORT2      = 22u,
    RBX_METAL_VFMT_SHORT2       = 23u,
    RBX_METAL_VFMT_USHORT2_NORM = 24u,
    RBX_METAL_VFMT_SHORT2_NORM  = 25u,
    RBX_METAL_VFMT_HALF2        = 26u,
    RBX_METAL_VFMT_USHORT3      = 27u,
    RBX_METAL_VFMT_SHORT3       = 28u,
    RBX_METAL_VFMT_USHORT3_NORM = 29u,
    RBX_METAL_VFMT_SHORT3_NORM  = 30u,
    RBX_METAL_VFMT_HALF3        = 31u,
    RBX_METAL_VFMT_USHORT4      = 32u,
    RBX_METAL_VFMT_SHORT4       = 33u,
    RBX_METAL_VFMT_USHORT4_NORM = 34u,
    RBX_METAL_VFMT_SHORT4_NORM  = 35u,
    RBX_METAL_VFMT_HALF4        = 36u,
    RBX_METAL_VFMT_FLOAT        = 37u,
    RBX_METAL_VFMT_FLOAT2       = 38u,
    RBX_METAL_VFMT_FLOAT3       = 39u,
    RBX_METAL_VFMT_FLOAT4       = 40u,
    RBX_METAL_VFMT_UINT         = 41u,
    RBX_METAL_VFMT_INT          = 42u,
    RBX_METAL_VFMT_UINT2        = 43u,
    RBX_METAL_VFMT_INT2         = 44u,
    RBX_METAL_VFMT_UINT3        = 45u,
    RBX_METAL_VFMT_INT3         = 46u,
    RBX_METAL_VFMT_UINT4        = 47u,
    RBX_METAL_VFMT_INT4         = 48u,
    RBX_METAL_VFMT_INT1010102_NORM  = 49u,
    RBX_METAL_VFMT_UINT1010102_NORM = 50u,
    RBX_METAL_VFMT_BGRA8_NORM       = 51u
} rbx_metal_vertex_format_t;

typedef enum rbx_metal_shader_stage_t : uint32_t {
    RBX_METAL_STAGE_VERTEX   = 0u,
    RBX_METAL_STAGE_FRAGMENT = 1u,
    RBX_METAL_STAGE_COMPUTE  = 2u
} rbx_metal_shader_stage_t;

typedef enum rbx_metal_binding_kind_t : uint32_t {
    RBX_METAL_BIND_UBO            = 0u,
    RBX_METAL_BIND_SSBO           = 1u,
    RBX_METAL_BIND_TEXTURE        = 2u,
    RBX_METAL_BIND_SAMPLER        = 3u,
    RBX_METAL_BIND_SAMPLED_IMAGE  = 4u,
    RBX_METAL_BIND_IMAGE          = 5u,
    RBX_METAL_BIND_BUFFER_TEXTURE = 6u,
    RBX_METAL_BIND_ARG_BUFFER     = 7u
} rbx_metal_binding_kind_t;

typedef enum rbx_metal_primitive_t : uint32_t {
    RBX_METAL_PRIM_POINT          = 0u,
    RBX_METAL_PRIM_LINE           = 1u,
    RBX_METAL_PRIM_LINE_STRIP     = 2u,
    RBX_METAL_PRIM_TRIANGLE       = 3u,
    RBX_METAL_PRIM_TRIANGLE_STRIP = 4u
} rbx_metal_primitive_t;

typedef enum rbx_metal_topology_class_t : uint32_t {
    RBX_METAL_TOPO_CLASS_POINT    = 0u,
    RBX_METAL_TOPO_CLASS_LINE     = 1u,
    RBX_METAL_TOPO_CLASS_TRIANGLE = 2u
} rbx_metal_topology_class_t;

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
    /* Phase 2-4 execution counters */
    uint32_t shaders_compiled;
    uint32_t pipelines_compiled;
    uint32_t pipelines_shared;
    uint32_t binary_archive_hits;
    uint32_t binary_archive_misses;
    uint32_t draw_calls;
    uint32_t compute_dispatches;
    uint32_t presents_count;
} rbx_metal_memory_stats_t;

typedef struct rbx_metal_swizzle_t {
    uint8_t r; /* 0=zero, 1=one, 2=R, 3=G, 4=B, 5=A */
    uint8_t g;
    uint8_t b;
    uint8_t a;
} rbx_metal_swizzle_t;

typedef struct rbx_metal_texture_view_desc_t {
    rbx_metal_texture_t source_texture;
    uint32_t            texture_type;
    uint32_t            pixel_format;
    uint32_t            first_level;
    uint32_t            level_count;
    uint32_t            first_layer;
    uint32_t            layer_count;
    rbx_metal_swizzle_t swizzle;
    uint32_t            reserved0;
} rbx_metal_texture_view_desc_t;

typedef struct rbx_metal_sampler_desc_t {
    uint32_t min_filter;     /* 0=nearest, 1=linear */
    uint32_t mag_filter;     /* 0=nearest, 1=linear */
    uint32_t mip_filter;     /* 0=notMipmapped, 1=nearest, 2=linear */
    uint32_t address_u;      /* 0=clampEdge, 1=mirrorClampEdge, 2=repeat, 3=mirrorRepeat, 4=clampBorder */
    uint32_t address_v;
    uint32_t address_w;
    uint32_t compare_func;   /* 0..7 Metal MTLCompareFunction */
    uint32_t border_color;   /* 0=transparentBlack, 1=opaqueBlack, 2=opaqueWhite */
    float    max_anisotropy;
    float    min_lod;
    float    max_lod;
    uint32_t compare_enable;
} rbx_metal_sampler_desc_t;

typedef struct rbx_metal_shader_binding_t {
    uint32_t set;
    uint32_t binding;
    uint32_t kind;               /* rbx_metal_binding_kind_t */
    uint32_t msl_slot;           /* [[buffer(N)]] / [[texture(N)]] / [[sampler(N)]] */
    uint32_t msl_secondary_slot; /* sampler slot for SAMPLED_IMAGE */
    uint32_t array_size;
} rbx_metal_shader_binding_t;

#define RBX_METAL_SHADER_FLAG_ENABLE_POINT_SIZE 1u

typedef struct rbx_metal_shader_compile_desc_t {
    const void     *spirv_bytes;
    const char     *entry_point;
    const uint32_t *spec_const_ids;
    const uint32_t *spec_const_values;
    uint32_t        spirv_byte_length;
    uint32_t        stage;            /* rbx_metal_shader_stage_t */
    uint32_t        spec_const_count;
    uint8_t         precise_math;     /* 1 = MTLMathModeSafe (Hogwarts Inf/NaN preservation) */
    uint8_t         flip_vert_y;
    uint8_t         allow_discrete_sets_0_to_3;
    uint8_t         reserved0;        /* bit 0 = RBX_METAL_SHADER_FLAG_ENABLE_POINT_SIZE (emit [[point_size]] for Point topology only) */
} rbx_metal_shader_compile_desc_t;

typedef struct rbx_metal_vertex_attrib_t {
    uint32_t location;
    uint32_t buffer_slot;
    uint32_t offset;
    uint32_t vertex_format; /* rbx_metal_vertex_format_t */
} rbx_metal_vertex_attrib_t;

typedef struct rbx_metal_vertex_buffer_layout_t {
    uint32_t slot;
    uint32_t stride;
    uint32_t step_function; /* 0=PerVertex, 1=PerInstance, 2=Constant */
    uint32_t step_rate;
} rbx_metal_vertex_buffer_layout_t;

typedef struct rbx_metal_blend_attachment_t {
    uint8_t enable;
    uint8_t write_mask; /* bitmask R=1,G=2,B=4,A=8 (mapped to MTLColorWriteMask) */
    uint8_t rgb_op;     /* 0=Add,1=Sub,2=RevSub,3=Min,4=Max */
    uint8_t alpha_op;
    uint8_t src_rgb;    /* 0..18 Metal MTLBlendFactor */
    uint8_t dst_rgb;
    uint8_t src_alpha;
    uint8_t dst_alpha;
} rbx_metal_blend_attachment_t;

typedef struct rbx_metal_render_pipeline_desc_t {
    rbx_metal_shader_t               vertex_shader;
    rbx_metal_shader_t               fragment_shader;
    rbx_metal_archive_t              binary_archive;
    rbx_metal_blend_attachment_t     blends[8];
    uint32_t                         color_formats[8];
    rbx_metal_vertex_attrib_t        attribs[32];
    rbx_metal_vertex_buffer_layout_t vb_layouts[32];
    uint32_t                         depth_format;
    uint32_t                         stencil_format;
    uint32_t                         sample_count;
    uint32_t                         color_count;
    uint32_t                         topology_class; /* rbx_metal_topology_class_t */
    uint32_t                         attrib_count;
    uint32_t                         vb_layout_count;
    uint8_t                          alpha_to_coverage;
    uint8_t                          alpha_to_one;
    uint8_t                          rasterization_enabled;
    uint8_t                          archive_only_fast_lookup;
} rbx_metal_render_pipeline_desc_t;

typedef struct rbx_metal_depth_stencil_desc_t {
    uint8_t  depth_test_enable;
    uint8_t  depth_write_enable;
    uint8_t  depth_compare;
    uint8_t  stencil_enable;
    uint8_t  front_compare;
    uint8_t  front_fail_op;
    uint8_t  front_depth_fail_op;
    uint8_t  front_pass_op;
    uint8_t  back_compare;
    uint8_t  back_fail_op;
    uint8_t  back_depth_fail_op;
    uint8_t  back_pass_op;
    uint32_t front_read_mask;
    uint32_t front_write_mask;
    uint32_t back_read_mask;
    uint32_t back_write_mask;
    uint32_t reserved0;
} rbx_metal_depth_stencil_desc_t;

typedef struct rbx_metal_viewport_t {
    float x;
    float y;
    float width;
    float height;
    float znear;
    float zfar;
} rbx_metal_viewport_t;

typedef struct rbx_metal_scissor_t {
    uint32_t x;
    uint32_t y;
    uint32_t width;
    uint32_t height;
} rbx_metal_scissor_t;

typedef struct rbx_metal_color_attachment_t {
    rbx_metal_texture_t texture;
    uint32_t            mip_level;
    uint32_t            slice;
    float               clear_r;
    float               clear_g;
    float               clear_b;
    float               clear_a;
    uint8_t             load_action;  /* 0=Load, 1=Clear, 2=DontCare */
    uint8_t             store_action; /* 0=Store, 1=DontCare */
    uint8_t             reserved[6];
} rbx_metal_color_attachment_t;

typedef struct rbx_metal_render_pass_desc_t {
    rbx_metal_color_attachment_t colors[8];
    rbx_metal_texture_t          depth_texture;
    rbx_metal_texture_t          stencil_texture;
    double                       clear_depth;
    uint32_t                     color_count;
    uint32_t                     depth_mip;
    uint32_t                     depth_slice;
    uint32_t                     stencil_mip;
    uint32_t                     stencil_slice;
    uint32_t                     clear_stencil;
    uint32_t                     render_width;
    uint32_t                     render_height;
    uint8_t                      depth_load_action;
    uint8_t                      depth_store_action;
    uint8_t                      stencil_load_action;
    uint8_t                      stencil_store_action;
    uint8_t                      visibility_buffer_enabled;
    uint8_t                      reserved[3]; /* reserved[0]: single_slice_only (1 = single slice, 0 = allow layered array) */
} rbx_metal_render_pass_desc_t;

typedef struct rbx_metal_present_desc_t {
    rbx_metal_texture_t texture;
    uint64_t            target_present_ns; /* 0 = present immediately */
    float               src_x0;
    float               src_y0;
    float               src_x1;
    float               src_y1;
    float               dst_x0;
    float               dst_y0;
    float               dst_x1;
    float               dst_y1;
    uint8_t             linear_filter;
    uint8_t             flip_x;
    uint8_t             flip_y;
    uint8_t             passthrough_colorspace;
    uint32_t            reserved0; /* target_aspect_bits: IEEE-754 float target aspect as uint32_t (0 = stretch) */
} rbx_metal_present_desc_t;

typedef struct rbx_metal_stage_arg_item_t {
    uint64_t handle;   /* buffer, texture, sampler, or resource_array handle */
    uint64_t offset;   /* byte offset for buffers; 0 otherwise */
    uint32_t set;      /* 0..3 for arg-buffer sets, 4..7 for extra bindless sets */
    uint32_t arg_id;   /* arg id (sets 0..3) or msl buffer slot (sets 4..7) */
    uint32_t kind;     /* 0=buffer, 1=texture, 2=sampler, 3=resource_array */
    uint32_t reserved; /* byte range size for kind==0 buffers (0 = whole buffer / unknown) */
} rbx_metal_stage_arg_item_t;

typedef struct rbx_metal_vb_bind_t {
    uint64_t buffer;
    uint64_t offset;
    uint32_t slot;
    uint32_t reserved; /* byte range size for vertex buffer (0 = whole buffer / unknown) */
} rbx_metal_vb_bind_t;

#define RBX_METAL_DRAW_FLAG_SET_PSO       (1u << 0)
#define RBX_METAL_DRAW_FLAG_SET_VBS       (1u << 1)
#define RBX_METAL_DRAW_FLAG_SET_DS        (1u << 2)
#define RBX_METAL_DRAW_FLAG_SET_RASTER    (1u << 3)
#define RBX_METAL_DRAW_FLAG_SET_BLEND_COL (1u << 4)
#define RBX_METAL_DRAW_FLAG_SET_VIEWPORTS (1u << 5)
#define RBX_METAL_DRAW_FLAG_SET_SCISSORS  (1u << 6)
#define RBX_METAL_DRAW_FLAG_BIND_VS       (1u << 7)
#define RBX_METAL_DRAW_FLAG_BIND_FS       (1u << 8)
#define RBX_METAL_DRAW_FLAG_INDEXED       (1u << 9)
#define RBX_METAL_DRAW_FLAG_DO_DRAW       (1u << 10)

typedef struct rbx_metal_draw_submit_t {
    uint64_t                          pipeline;
    const rbx_metal_vb_bind_t        *vb_binds;
    const rbx_metal_viewport_t       *viewports;
    const rbx_metal_scissor_t        *scissors;
    uint64_t                          vs_shader;
    const rbx_metal_stage_arg_item_t *vs_items;
    const uint32_t                   *vs_buffer_sizes;
    uint64_t                          fs_shader;
    const rbx_metal_stage_arg_item_t *fs_items;
    const uint32_t                   *fs_buffer_sizes;
    uint64_t                          index_buffer;
    uint64_t                          index_offset;
    rbx_metal_depth_stencil_desc_t    depth_stencil;
    uint32_t                          flags;
    uint32_t                          vb_count;
    uint32_t                          front_stencil_ref;
    uint32_t                          back_stencil_ref;
    uint32_t                          cull_mode;
    uint32_t                          front_face;
    uint32_t                          depth_clip_mode;
    uint32_t                          fill_mode;
    float                             bias_slope;
    float                             bias_units;
    float                             bias_clamp;
    float                             blend_r;
    float                             blend_g;
    float                             blend_b;
    float                             blend_a;
    uint32_t                          viewport_count;
    uint32_t                          scissor_count;
    uint32_t                          vs_dirty_mask;
    uint32_t                          vs_item_count;
    uint32_t                          vs_buffer_size_count;
    uint32_t                          fs_dirty_mask;
    uint32_t                          fs_item_count;
    uint32_t                          fs_buffer_size_count;
    uint32_t                          primitive_type;
    uint32_t                          index_type;
    uint32_t                          vertex_or_index_start;
    uint32_t                          count;
    uint32_t                          instance_count;
    int32_t                           base_vertex;
    uint32_t                          base_instance;
} rbx_metal_draw_submit_t;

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

/* Phase 1 + Phase 4: buffers, unified 16 KiB no-copy, heaps, textures, views & blits */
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

rbx_metal_status_t rbx_metal_buffer_write_ex(
    rbx_metal_device_t device,
    rbx_metal_buffer_t buffer,
    uint64_t offset,
    const void *src,
    uint64_t size,
    uint8_t *out_ended_render_pass);

rbx_metal_status_t rbx_metal_buffer_read(
    rbx_metal_device_t device,
    rbx_metal_buffer_t buffer,
    uint64_t offset,
    void *dst,
    uint64_t size);

rbx_metal_status_t rbx_metal_buffer_ensure_idle(
    rbx_metal_device_t device,
    rbx_metal_buffer_t buffer,
    uint8_t *out_waited);

rbx_metal_status_t rbx_metal_buffer_copy(
    rbx_metal_device_t device,
    rbx_metal_buffer_t src,
    uint64_t src_offset,
    rbx_metal_buffer_t dst,
    uint64_t dst_offset,
    uint64_t size);

rbx_metal_status_t rbx_metal_buffer_copy_ex(
    rbx_metal_device_t device,
    rbx_metal_buffer_t src,
    uint64_t src_offset,
    rbx_metal_buffer_t dst,
    uint64_t dst_offset,
    uint64_t size,
    uint8_t *out_ended_render_pass);

rbx_metal_status_t rbx_metal_buffer_fill(
    rbx_metal_device_t device,
    rbx_metal_buffer_t buffer,
    uint64_t offset,
    uint64_t size,
    uint32_t value);

rbx_metal_status_t rbx_metal_buffer_convert_indices(
    rbx_metal_device_t device,
    rbx_metal_buffer_t src,
    uint64_t src_offset,
    rbx_metal_buffer_t dst,
    uint64_t dst_offset,
    uint32_t index_count,
    uint32_t conversion_mode);

rbx_metal_status_t rbx_metal_texture_create(
    rbx_metal_device_t device,
    const rbx_metal_texture_desc_t *desc,
    rbx_metal_texture_t *out_texture,
    uint32_t *out_effective_storage);

rbx_metal_status_t rbx_metal_texture_create_view(
    rbx_metal_device_t device,
    const rbx_metal_texture_view_desc_t *desc,
    rbx_metal_texture_t *out_texture);

rbx_metal_status_t rbx_metal_texture_create_from_buffer(
    rbx_metal_device_t device,
    rbx_metal_buffer_t buffer,
    uint64_t offset,
    uint32_t width,
    uint32_t height,
    uint32_t bytes_per_row,
    uint32_t pixel_format,
    rbx_metal_texture_t *out_texture);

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

rbx_metal_status_t rbx_metal_texture_upload_region(
    rbx_metal_device_t device,
    rbx_metal_texture_t texture,
    uint32_t mip_level,
    uint32_t slice,
    uint32_t x,
    uint32_t y,
    uint32_t z,
    uint32_t width,
    uint32_t height,
    uint32_t depth,
    uint32_t bytes_per_row,
    uint32_t bytes_per_image,
    const void *pixels,
    uint64_t pixel_bytes);

rbx_metal_status_t rbx_metal_texture_readback_2d(
    rbx_metal_device_t device,
    rbx_metal_texture_t texture,
    uint32_t mip_level,
    uint32_t slice,
    uint32_t width,
    uint32_t height,
    uint32_t bytes_per_row,
    void *dst_pixels,
    uint64_t dst_bytes);

rbx_metal_status_t rbx_metal_texture_copy(
    rbx_metal_device_t device,
    rbx_metal_texture_t src,
    uint32_t src_slice,
    uint32_t src_level,
    uint32_t src_x,
    uint32_t src_y,
    uint32_t src_z,
    rbx_metal_texture_t dst,
    uint32_t dst_slice,
    uint32_t dst_level,
    uint32_t dst_x,
    uint32_t dst_y,
    uint32_t dst_z,
    uint32_t width,
    uint32_t height,
    uint32_t depth);

rbx_metal_status_t rbx_metal_texture_blit_scaled(
    rbx_metal_device_t device,
    rbx_metal_texture_t src,
    uint32_t src_slice,
    uint32_t src_level,
    float src_x0,
    float src_y0,
    float src_x1,
    float src_y1,
    rbx_metal_texture_t dst,
    uint32_t dst_slice,
    uint32_t dst_level,
    float dst_x0,
    float dst_y0,
    float dst_x1,
    float dst_y1,
    uint8_t linear_filter);

rbx_metal_status_t rbx_metal_texture_copy_to_buffer(
    rbx_metal_device_t device,
    rbx_metal_texture_t src,
    uint32_t slice,
    uint32_t level,
    uint32_t width,
    uint32_t height,
    uint32_t bytes_per_row,
    rbx_metal_buffer_t dst,
    uint64_t dst_offset);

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

/* Phase 2: SPIR-V -> MSL compilation, MTLBinaryArchive & PSO deduplication */
rbx_metal_status_t rbx_metal_archive_open(
    rbx_metal_device_t device,
    const char *utf8_path,
    rbx_metal_archive_t *out_archive);

rbx_metal_status_t rbx_metal_archive_serialize(
    rbx_metal_device_t device,
    rbx_metal_archive_t archive,
    const char *utf8_path);

void rbx_metal_archive_destroy(
    rbx_metal_device_t device,
    rbx_metal_archive_t archive);

rbx_metal_status_t rbx_metal_shader_create_spirv(
    rbx_metal_device_t device,
    const rbx_metal_shader_compile_desc_t *desc,
    rbx_metal_shader_t *out_shader,
    char *out_error_buf,
    int32_t err_cap);

rbx_metal_status_t rbx_metal_shader_get_bindings(
    rbx_metal_device_t device,
    rbx_metal_shader_t shader,
    rbx_metal_shader_binding_t *out_bindings,
    uint32_t max_bindings,
    uint32_t *out_count,
    uint32_t *out_first_vb_slot,
    uint8_t *out_needs_buffer_sizes);

void rbx_metal_shader_destroy(
    rbx_metal_device_t device,
    rbx_metal_shader_t shader);

rbx_metal_status_t rbx_metal_render_pipeline_create(
    rbx_metal_device_t device,
    const rbx_metal_render_pipeline_desc_t *desc,
    rbx_metal_pipeline_t *out_pipeline,
    char *out_error_buf,
    int32_t err_cap);

rbx_metal_status_t rbx_metal_compute_pipeline_create(
    rbx_metal_device_t device,
    rbx_metal_shader_t compute_shader,
    rbx_metal_archive_t archive,
    rbx_metal_pipeline_t *out_pipeline,
    char *out_error_buf,
    int32_t err_cap);

void rbx_metal_pipeline_destroy(
    rbx_metal_device_t device,
    rbx_metal_pipeline_t pipeline);

rbx_metal_status_t rbx_metal_cancel_pending_compiles(
    rbx_metal_device_t device,
    uint32_t *out_epoch);

/* Phase 3: samplers, bindless Tier 2 resource arrays + MTLResidencySet, direct encoding, syncs & present */
rbx_metal_status_t rbx_metal_sampler_create(
    rbx_metal_device_t device,
    const rbx_metal_sampler_desc_t *desc,
    rbx_metal_sampler_t *out_sampler);

void rbx_metal_sampler_destroy(
    rbx_metal_device_t device,
    rbx_metal_sampler_t sampler);

rbx_metal_status_t rbx_metal_resource_array_create(
    rbx_metal_device_t device,
    uint32_t count,
    uint8_t is_image,
    uint8_t is_buffer,
    rbx_metal_resource_array_t *out_array);

rbx_metal_status_t rbx_metal_resource_array_set_textures(
    rbx_metal_device_t device,
    rbx_metal_resource_array_t array,
    uint32_t start_index,
    uint32_t count,
    const rbx_metal_texture_t *textures);

rbx_metal_status_t rbx_metal_resource_array_set_samplers(
    rbx_metal_device_t device,
    rbx_metal_resource_array_t array,
    uint32_t start_index,
    uint32_t count,
    const rbx_metal_sampler_t *samplers);

void rbx_metal_resource_array_destroy(
    rbx_metal_device_t device,
    rbx_metal_resource_array_t array);

rbx_metal_status_t rbx_metal_cmd_begin_render_pass(
    rbx_metal_device_t device,
    const rbx_metal_render_pass_desc_t *pass_desc);

rbx_metal_status_t rbx_metal_cmd_end_render_pass(rbx_metal_device_t device);

rbx_metal_status_t rbx_metal_cmd_clear_color_rect(
    rbx_metal_device_t device,
    rbx_metal_texture_t texture,
    uint32_t slice,
    uint32_t x,
    uint32_t y,
    uint32_t width,
    uint32_t height,
    uint32_t write_mask,
    float r,
    float g,
    float b,
    float a);

rbx_metal_status_t rbx_metal_cmd_clear_depth_stencil_rect(
    rbx_metal_device_t device,
    rbx_metal_texture_t texture,
    uint32_t slice,
    uint32_t x,
    uint32_t y,
    uint32_t width,
    uint32_t height,
    uint8_t clear_depth,
    float depth,
    uint8_t clear_stencil,
    uint32_t stencil_mask,
    uint32_t stencil_value);

rbx_metal_status_t rbx_metal_cmd_set_render_pipeline(
    rbx_metal_device_t device,
    rbx_metal_pipeline_t pipeline);

rbx_metal_status_t rbx_metal_cmd_set_compute_pipeline(
    rbx_metal_device_t device,
    rbx_metal_pipeline_t pipeline);

rbx_metal_status_t rbx_metal_cmd_set_depth_stencil_state(
    rbx_metal_device_t device,
    const rbx_metal_depth_stencil_desc_t *desc,
    uint32_t front_stencil_ref,
    uint32_t back_stencil_ref);

rbx_metal_status_t rbx_metal_cmd_set_rasterizer_state(
    rbx_metal_device_t device,
    uint32_t cull_mode,      /* 0=None, 1=Front, 2=Back */
    uint32_t front_face,     /* 0=CW, 1=CCW */
    uint32_t depth_clip_mode,/* 0=Clip, 1=Clamp */
    uint32_t fill_mode,      /* 0=Fill, 1=Lines */
    float bias_slope,
    float bias_units,
    float bias_clamp);

rbx_metal_status_t rbx_metal_cmd_set_blend_color(
    rbx_metal_device_t device,
    float r,
    float g,
    float b,
    float a);

rbx_metal_status_t rbx_metal_cmd_set_viewports(
    rbx_metal_device_t device,
    const rbx_metal_viewport_t *viewports,
    uint32_t count);

rbx_metal_status_t rbx_metal_cmd_set_scissors(
    rbx_metal_device_t device,
    const rbx_metal_scissor_t *scissors,
    uint32_t count);

rbx_metal_status_t rbx_metal_cmd_bind_buffer(
    rbx_metal_device_t device,
    uint32_t stage,
    uint32_t slot,
    rbx_metal_buffer_t buffer,
    uint64_t offset,
    uint64_t size);

rbx_metal_status_t rbx_metal_cmd_bind_texture(
    rbx_metal_device_t device,
    uint32_t stage,
    uint32_t slot,
    rbx_metal_texture_t texture);

rbx_metal_status_t rbx_metal_cmd_bind_sampler(
    rbx_metal_device_t device,
    uint32_t stage,
    uint32_t slot,
    rbx_metal_sampler_t sampler);

rbx_metal_status_t rbx_metal_cmd_bind_resource_array(
    rbx_metal_device_t device,
    uint32_t stage,
    uint32_t buffer_slot,
    rbx_metal_resource_array_t array);

rbx_metal_status_t rbx_metal_cmd_bind_vertex_buffer(
    rbx_metal_device_t device,
    uint32_t slot,
    rbx_metal_buffer_t buffer,
    uint64_t offset);

rbx_metal_status_t rbx_metal_cmd_push_buffer_sizes(
    rbx_metal_device_t device,
    uint32_t stage,
    const uint32_t *sizes,
    uint32_t count);

rbx_metal_status_t rbx_metal_cmd_begin_stage_args(
    rbx_metal_device_t device,
    uint32_t stage,
    rbx_metal_shader_t shader);

rbx_metal_status_t rbx_metal_cmd_set_stage_arg_buffer(
    rbx_metal_device_t device,
    uint32_t stage,
    uint32_t set,
    uint32_t arg_id,
    rbx_metal_buffer_t buffer,
    uint64_t offset);

rbx_metal_status_t rbx_metal_cmd_set_stage_arg_texture(
    rbx_metal_device_t device,
    uint32_t stage,
    uint32_t set,
    uint32_t arg_id,
    rbx_metal_texture_t texture);

rbx_metal_status_t rbx_metal_cmd_set_stage_arg_sampler(
    rbx_metal_device_t device,
    uint32_t stage,
    uint32_t set,
    uint32_t arg_id,
    rbx_metal_sampler_t sampler);

rbx_metal_status_t rbx_metal_cmd_commit_stage_args(
    rbx_metal_device_t device,
    uint32_t stage);

uint32_t rbx_metal_cmd_is_render_pass_active(
    rbx_metal_device_t device);

rbx_metal_status_t rbx_metal_cmd_draw(
    rbx_metal_device_t device,
    uint32_t primitive_type,
    uint32_t vertex_start,
    uint32_t vertex_count,
    uint32_t instance_count,
    uint32_t base_instance);

rbx_metal_status_t rbx_metal_cmd_draw_indexed(
    rbx_metal_device_t device,
    uint32_t primitive_type,
    uint32_t index_type, /* 0=U16, 1=U32 */
    rbx_metal_buffer_t index_buffer,
    uint64_t index_offset,
    uint32_t index_count,
    uint32_t instance_count,
    int32_t base_vertex,
    uint32_t base_instance);

rbx_metal_status_t rbx_metal_cmd_draw_indirect(
    rbx_metal_device_t device,
    uint32_t primitive_type,
    rbx_metal_buffer_t indirect_buffer,
    uint64_t indirect_offset);

rbx_metal_status_t rbx_metal_cmd_draw_indexed_indirect(
    rbx_metal_device_t device,
    uint32_t primitive_type,
    uint32_t index_type,
    rbx_metal_buffer_t index_buffer,
    uint64_t index_offset,
    rbx_metal_buffer_t indirect_buffer,
    uint64_t indirect_offset);

rbx_metal_status_t rbx_metal_cmd_dispatch_compute(
    rbx_metal_device_t device,
    uint32_t groups_x,
    uint32_t groups_y,
    uint32_t groups_z,
    uint32_t tg_x,
    uint32_t tg_y,
    uint32_t tg_z);

rbx_metal_status_t rbx_metal_cmd_memory_barrier(
    rbx_metal_device_t device,
    uint32_t scope_flags);

rbx_metal_status_t rbx_metal_cmd_flush(
    rbx_metal_device_t device,
    uint8_t wait_completed);

rbx_metal_status_t rbx_metal_sync_signal(
    rbx_metal_device_t device,
    uint64_t sync_id,
    uint8_t flush_now);

rbx_metal_status_t rbx_metal_sync_wait(
    rbx_metal_device_t device,
    uint64_t sync_id);

uint64_t rbx_metal_sync_current(rbx_metal_device_t device);

rbx_metal_status_t rbx_metal_present(
    rbx_metal_device_t device,
    const rbx_metal_present_desc_t *desc,
    uint64_t *out_last_presented_ns);

/* Phase 4: visibilityResultBuffer occlusion queries */
rbx_metal_status_t rbx_metal_query_create(
    rbx_metal_device_t device,
    rbx_metal_query_t *out_query);

rbx_metal_status_t rbx_metal_query_begin(
    rbx_metal_device_t device,
    rbx_metal_query_t query);

rbx_metal_status_t rbx_metal_query_end(
    rbx_metal_device_t device,
    rbx_metal_query_t query);

rbx_metal_status_t rbx_metal_query_read(
    rbx_metal_device_t device,
    rbx_metal_query_t query,
    uint8_t wait_ready,
    uint64_t *out_value,
    uint8_t *out_ready);

void rbx_metal_query_destroy(
    rbx_metal_device_t device,
    rbx_metal_query_t query);

/* Phase 5: Metal 4 runtime capabilities, batched draw encoding, MetalFX & ProMotion present */
uint32_t rbx_metal_device_get_feature_flags(rbx_metal_device_t device);

rbx_metal_status_t rbx_metal_present_set_config(
    rbx_metal_device_t device,
    uint32_t upscaler_mode,
    float metalfx_upscale_factor);

uint32_t rbx_metal_present_get_display_hz(rbx_metal_device_t device);

rbx_metal_status_t rbx_metal_cmd_bind_stage_batch(
    rbx_metal_device_t device,
    uint32_t stage,
    rbx_metal_shader_t shader,
    uint32_t dirty_set_mask,
    const rbx_metal_stage_arg_item_t *items,
    uint32_t item_count,
    const uint32_t *buffer_sizes,
    uint32_t buffer_size_count,
    uint32_t *out_render_pass_active);

rbx_metal_status_t rbx_metal_cmd_bind_vertex_buffers_batch(
    rbx_metal_device_t device,
    const rbx_metal_vb_bind_t *binds,
    uint32_t count);

rbx_metal_status_t rbx_metal_cmd_submit_graphics_draw(
    rbx_metal_device_t device,
    const rbx_metal_draw_submit_t *submit,
    uint32_t *out_stage_flags);

rbx_metal_status_t rbx_metal_stage_cache_probe(
    rbx_metal_device_t device,
    const rbx_metal_shader_compile_desc_t *desc,
    uint32_t *out_first_vb_slot);

rbx_metal_status_t rbx_metal_archive_probe_render(
    rbx_metal_device_t device,
    rbx_metal_archive_t archive,
    const rbx_metal_shader_compile_desc_t *vs_desc,
    const rbx_metal_shader_compile_desc_t *fs_desc,
    const rbx_metal_render_pipeline_desc_t *pso_desc,
    uint8_t *out_in_archive);

#ifdef __cplusplus
}
#endif

#endif /* REWINDBOX_MELONX_METAL_RHI_H */
