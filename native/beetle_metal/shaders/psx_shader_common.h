// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Shared CPU (ObjC++) / GPU (Metal 3.0) data structures for BeetleMetalCore.

#ifndef BEETLE_METAL_SHADER_COMMON_H
#define BEETLE_METAL_SHADER_COMMON_H

#ifdef __METAL_VERSION__
#include <metal_stdlib>
using namespace metal;
typedef uint32_t u32;
typedef int32_t  i32;
typedef uint16_t u16;
typedef float2   v2f;
typedef float3   v3f;
typedef float4   v4f;
typedef uint2    v2u;
typedef uint4    v4u;
typedef int2     v2i;
typedef int4     v4i;
#else
#include <stdint.h>
#include <simd/simd.h>
typedef uint32_t       u32;
typedef int32_t        i32;
typedef uint16_t       u16;
typedef simd_float2    v2f;
typedef simd_float3    v3f;
typedef simd_float4    v4f;
typedef simd_uint2     v2u;
typedef simd_uint4     v4u;
typedef simd_int2      v2i;
typedef simd_int4      v4i;
#endif

// PS1 GPU raster vertex (packed tightly for high vertex throughput on UMA)
// 64 bytes per vertex — exact cache-line alignment on Apple Silicon!
struct PSXMetalVertex {
    v4f pos;         // (vram_x, vram_y, z_depth [0..1], w_pgxp)
    v4f color;       // (r, g, b, a) in 0..1 (or >1 in HDR precise color)
    v2f uv;          // (u, v) in PS1 texel units
    v2u uv_limits;   // (min_u | (max_u << 16), min_v | (max_v << 16))
    v4u tex_meta;    // x: (texpage_x | (texpage_y << 16))
                     // y: (clut_x | (clut_y << 16))
                     // z: (tw_mask_x | (tw_mask_y << 8) | (tw_or_x << 16) | (tw_or_y << 24))
                     // w: flags (bits 0..1: depth_shift 0=15bpp,1=8bpp,2=4bpp;
                     //           bits 2..3: tex_blend_mode 0=none,1=raw,2=modulate;
                     //           bits 4..6: semi_trans_mode 0=opaque,1=avg,2=add,3=sub,4=add4;
                     //           bit 7: dither;
                     //           bit 8: mask_test;
                     //           bit 9: set_mask;
                     //           bit 10: has_hd_tex;
                     //           bit 11: is_sprite;
                     //           bit 12: fb_feedback;
                     //           bit 13: is_vram_upload (GP0 A0h blit: raw16==0 is opaque black);
                     //           bit 14: fb_src_is_5551 (feedback surface stores RGB555 in [0..1]);
                     //           bit 15: use_prefilter_atlas (tex_meta.x=atlas_xy, y=blk_uv0, z=atlas_dim))
};

// Per-draw / per-surface uniform parameters (96 bytes)
struct PSXDrawUniforms {
    v4f surface_rect;    // (vram_x, vram_y, vram_w, vram_h) of current MetalVramSurface
    v4f hd_vram_rect;    // (x, y, w, h) in PS1 texel units for active HD replacement
    v4f hd_texel_rect;   // (x, y, w, h) normalized UV subrect inside bound hd_tex
    v4f fb_src_rect;     // (vram_x, vram_y, vram_w, vram_h) when sampling feedback surface
    v4f scale_params;    // x: inv_scale_x (1/scale_x), y: inv_scale_y (1/scale_y), z: dither_mode (0=native,1=internal,2=off), w: texture_filter (0..6)
    v4f extra_params;    // x: widescreen_scale (1.0 or 4/3 -> 16/9), y: center_x, z: pgxp_perspective, w: hdr_hot
};

// Compute parameters for VRAM resolve / copy / scanout compose
struct PSXVramOpParams {
    v4u src_rect;        // (x, y, w, h) in PS1 16-bit VRAM coords
    v4u dst_rect;        // (x, y, w, h) in PS1 16-bit VRAM or output coords
    v4f surface_rect;    // (vram_x, vram_y, vram_w, vram_h) of high-res surface
    v4u flags;           // x: mode/flags (bit0: 24bpp, bit1: mdec_yuv, bit2: deinterlace_bob,
                         //                bit3: field_odd, bit4: adaptive_smooth, bit5: has_hi_res,
                         //                bit6: mask_test, bit7: set_mask, bit8: src_is_5551)
                         // y: out_w, z: out_h, w: scale_x100
};

// Compute parameters for 4x GPU pre-filtered xBRZ/xBR/SABR texture atlas baking (32 bytes)
struct PSXPreFilterBakeParams {
    v4u src_info;        // x: page_x | (page_y << 16)
                         // y: clut_x | (clut_y << 16)
                         // z: blk_u0 | (blk_v0 << 16)
                         // w: blk_size | (depth_shift << 16) | (filter_mode << 24)
    v4u dst_info;        // x: atlas_x, y: atlas_y, z: atlas_dim (blk_size * 4), w: reserved
};

// Post-processing, FSR1, CAS, FXAA, Anime4K, CRT, SMAA & Color Grading parameters
struct PSXPostUniforms {
    v4f src_size;        // (w, h, 1/w, 1/h)
    v4f dst_size;        // (w, h, 1/w, 1/h)
    v4f viewport_rect;   // normalized (x, y, w, h) aspect-correct rect in drawable
    v4f src_uv_rect;     // normalized (u0, v0, uw, vh) active display sub-rect in src texture
    v4f grade_a;         // x: exposure, y: brightness, z: contrast, w: gamma
    v4f grade_b;         // x: saturation, y: vibrance, z: color_temp, w: sharpness
    v4f grade_c;         // x: shadow_lift, y: highlight_rolloff, z: vignette_intensity, w: vignette_radius
    v4f grade_d;         // x: bloom_intensity, y: bloom_radius, z: hdr_paper_white_scale, w: hdr_peak_scale
    v4u flags;           // x: post_filter,
                         // y: bit0: smaa_pixel_art, bit1: smaa_adaptive, bit2: smaa_linear,
                         //    bit3: direct_adaptive_smooth, bit4: direct_supersample_4tap
                         // z: frame_index, w: hdr_enabled
    v4f smaa_params;     // x: edge_threshold, y: max_search_steps, z: max_search_steps_diag, w: corner_rounding
    v4f adaptive_params; // x: psx_texel_step_u, y: psx_texel_step_v, z: reserved, w: reserved
};

// Function constant indices (precompiled variants inside default.metallib)
#define PSX_FC_TEXTURED      0
#define PSX_FC_MASK_TEST     1
#define PSX_FC_SEMI_TRANS    2
#define PSX_FC_DITHER        3
#define PSX_FC_HD_TEXTURE    4
#define PSX_FC_FB_FEEDBACK   5
#define PSX_FC_TEX_FILTER    6  // uint8_t (0=Nearest..6=JINC2, canonical 0 when !textured)
#define PSX_FC_TEX_DEPTH     7  // uint8_t (0=15bpp, 1=8bpp, 2=4bpp, canonical 0 when !textured)
#define PSX_FC_TEX_WINDOW    8  // bool (false when no-op mask=0xFF/or=0 -> DCE window masking)
#define PSX_FC_TARGET_5551     9  // bool (true when target is 16-bit MTLPixelFormatA1BGR5Unorm)
#define PSX_FC_ALPHA_TEST     10  // bool (false when provably zero transparent 0x0000 texels)
#define PSX_FC_PREFILTER_ATLAS 11 // bool (true when sampling 4x pre-filtered xBRZ/xBR/SABR atlas at texture(3))

// Pre-resolve specialization function constants (psx_preresolve_spec_frag in psx_post_filters.metal)
#define PSX_PRE_FC_SS_MODE    16  // uint8_t (0=1-tap, 1=2-tap X, 2=2-tap Y, 3=4-tap rotated grid)
#define PSX_PRE_FC_ADAPTIVE   17  // bool (direct PS1-texel adaptive smoothing)
#define PSX_PRE_FC_HDR        18  // bool (preserve extended HDR/EDR values without saturate)

#endif // BEETLE_METAL_SHADER_COMMON_H
