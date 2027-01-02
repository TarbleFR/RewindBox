// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

#include "rbx_metal_internal.h"

#import <objc/message.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <malloc/malloc.h>
#include <mutex>
#include <unistd.h>

static_assert(sizeof(rbx_metal_caps_t) == 176, "rbx_metal_caps_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_texture_desc_t) == 40, "rbx_metal_texture_desc_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_memory_stats_t) == 160, "rbx_metal_memory_stats_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_texture_view_desc_t) == 40, "rbx_metal_texture_view_desc_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_sampler_desc_t) == 48, "rbx_metal_sampler_desc_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_shader_binding_t) == 24, "rbx_metal_shader_binding_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_shader_compile_desc_t) == 48, "rbx_metal_shader_compile_desc_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_vertex_attrib_t) == 16, "rbx_metal_vertex_attrib_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_vertex_buffer_layout_t) == 16, "rbx_metal_vertex_buffer_layout_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_blend_attachment_t) == 8, "rbx_metal_blend_attachment_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_render_pipeline_desc_t) == 1176, "rbx_metal_render_pipeline_desc_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_depth_stencil_desc_t) == 32, "rbx_metal_depth_stencil_desc_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_viewport_t) == 24, "rbx_metal_viewport_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_scissor_t) == 16, "rbx_metal_scissor_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_color_attachment_t) == 40, "rbx_metal_color_attachment_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_render_pass_desc_t) == 384, "rbx_metal_render_pass_desc_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_present_desc_t) == 56, "rbx_metal_present_desc_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_stage_arg_item_t) == 32, "rbx_metal_stage_arg_item_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_vb_bind_t) == 24, "rbx_metal_vb_bind_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_draw_submit_t) == 248, "rbx_metal_draw_submit_t ABI layout mismatch");

extern "C" __attribute__((used)) const char kRewindBoxMetalRhiMarker[] =
    "RewindBoxMetalRhi 1: native Metal RHI static library";

namespace {

struct DeviceSlot {
    uint64_t id = 0u;
    std::shared_ptr<rbx_metal::DeviceContext> ctx;
};

std::mutex g_devicesMutex;
std::vector<DeviceSlot> g_devices;
uint64_t g_nextDeviceId = 1;
std::atomic<uint64_t> g_nextDeviceInstanceId{1u};
std::atomic<uint64_t> g_fastDeviceId{0u};
std::atomic<rbx_metal::DeviceContext *> g_fastDevicePtr{nullptr};

static NSString *const kInternalBlitMsl =
@"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct BlitUniforms {\n"
"    float4 srcRect;\n"
"    float4 dstRect;\n"
"    uint2 flags;\n"
"};\n"
"struct BlitOut {\n"
"    float4 pos [[position]];\n"
"    float2 uv;\n"
"};\n"
"vertex BlitOut rbx_blit_vert(uint vid [[vertex_id]], constant BlitUniforms& u [[buffer(0)]]) {\n"
"    float2 corner = float2((vid == 1 || vid == 3) ? 1.0f : 0.0f, (vid >= 2) ? 1.0f : 0.0f);\n"
"    float2 pos01 = mix(u.dstRect.xy, u.dstRect.zw, corner);\n"
"    BlitOut o;\n"
"    o.pos = float4(pos01.x * 2.0f - 1.0f, 1.0f - pos01.y * 2.0f, 0.0f, 1.0f);\n"
"    float2 uvc = corner;\n"
"    if (u.flags.x != 0u) uvc.x = 1.0f - uvc.x;\n"
"    if (u.flags.y != 0u) uvc.y = 1.0f - uvc.y;\n"
"    o.uv = mix(u.srcRect.xy, u.srcRect.zw, uvc);\n"
"    return o;\n"
"}\n"
"fragment float4 rbx_blit_frag(BlitOut in [[stage_in]], texture2d<float> tex [[texture(0)]], sampler samp [[sampler(0)]]) {\n"
"    return tex.sample(samp, in.uv);\n"
"}\n"
"fragment float4 rbx_present_frag(BlitOut in [[stage_in]], texture2d<float> tex [[texture(0)]], sampler samp [[sampler(0)]]) {\n"
"    float4 c = tex.sample(samp, in.uv);\n"
"    return float4(c.rgb, 1.0f);\n"
"}\n"
"fragment float4 rbx_blit_ms_frag(BlitOut in [[stage_in]], texture2d_ms<float> tex [[texture(0)]]) {\n"
"    uint2 dims = uint2(max(tex.get_width(), 1u), max(tex.get_height(), 1u));\n"
"    uint2 coord = min(uint2(clamp(in.uv, 0.0f, 0.999999f) * float2(dims)), dims - 1u);\n"
"    uint sc = max(tex.get_num_samples(), 1u);\n"
"    float4 acc = float4(0.0f);\n"
"    for (uint s = 0u; s < sc; ++s) {\n"
"        acc += tex.read(coord, s);\n"
"    }\n"
"    return acc / float(sc);\n"
"}\n"
"struct DepthOut {\n"
"    float depth [[depth(any)]];\n"
"};\n"
"fragment DepthOut rbx_blit_depth_frag(BlitOut in [[stage_in]], depth2d<float> tex [[texture(0)]], sampler samp [[sampler(0)]]) {\n"
"    DepthOut o;\n"
"    o.depth = tex.sample(samp, in.uv);\n"
"    return o;\n"
"}\n"
"fragment DepthOut rbx_blit_depth_ms_frag(BlitOut in [[stage_in]], depth2d_ms<float> tex [[texture(0)]]) {\n"
"    uint2 dims = uint2(max(tex.get_width(), 1u), max(tex.get_height(), 1u));\n"
"    uint2 coord = min(uint2(clamp(in.uv, 0.0f, 0.999999f) * float2(dims)), dims - 1u);\n"
"    DepthOut o;\n"
"    o.depth = tex.read(coord, 0u);\n"
"    return o;\n"
"}\n"
"fragment uint4 rbx_blit_uint_frag(BlitOut in [[stage_in]], texture2d<uint> tex [[texture(0)]]) {\n"
"    uint2 dims = uint2(max(tex.get_width(), 1u), max(tex.get_height(), 1u));\n"
"    uint2 coord = min(uint2(clamp(in.uv, 0.0f, 0.999999f) * float2(dims)), dims - 1u);\n"
"    return tex.read(coord, 0u);\n"
"}\n"
"fragment int4 rbx_blit_sint_frag(BlitOut in [[stage_in]], texture2d<int> tex [[texture(0)]]) {\n"
"    uint2 dims = uint2(max(tex.get_width(), 1u), max(tex.get_height(), 1u));\n"
"    uint2 coord = min(uint2(clamp(in.uv, 0.0f, 0.999999f) * float2(dims)), dims - 1u);\n"
"    return tex.read(coord, 0u);\n"
"}\n"
"struct ClearUniforms {\n"
"    float4 rect01;\n"
"    float4 color;\n"
"};\n"
"vertex float4 rbx_clear_vert(uint vid [[vertex_id]], constant ClearUniforms& u [[buffer(30)]]) {\n"
"    float2 corner = float2((vid == 1 || vid == 3) ? 1.0f : 0.0f, (vid >= 2) ? 1.0f : 0.0f);\n"
"    float2 pos01 = mix(u.rect01.xy, u.rect01.zw, corner);\n"
"    return float4(pos01.x * 2.0f - 1.0f, 1.0f - pos01.y * 2.0f, 0.0f, 1.0f);\n"
"}\n"
"vertex float4 rbx_clear_depth_vert(uint vid [[vertex_id]], constant ClearUniforms& u [[buffer(30)]]) {\n"
"    float2 corner = float2((vid == 1 || vid == 3) ? 1.0f : 0.0f, (vid >= 2) ? 1.0f : 0.0f);\n"
"    float2 pos01 = mix(u.rect01.xy, u.rect01.zw, corner);\n"
"    return float4(pos01.x * 2.0f - 1.0f, 1.0f - pos01.y * 2.0f, clamp(u.color.x, 0.0f, 1.0f), 1.0f);\n"
"}\n"
"fragment float4 rbx_clear_frag_float(constant ClearUniforms& u [[buffer(30)]]) {\n"
"    return u.color;\n"
"}\n"
"fragment uint4 rbx_clear_frag_uint(constant ClearUniforms& u [[buffer(30)]]) {\n"
"    return as_type<uint4>(u.color);\n"
"}\n"
"fragment int4 rbx_clear_frag_sint(constant ClearUniforms& u [[buffer(30)]]) {\n"
"    return as_type<int4>(u.color);\n"
"}\n"
"struct ClearOutF1 { float4 c [[color(1)]]; };\n"
"struct ClearOutF2 { float4 c [[color(2)]]; };\n"
"struct ClearOutF3 { float4 c [[color(3)]]; };\n"
"struct ClearOutF4 { float4 c [[color(4)]]; };\n"
"struct ClearOutF5 { float4 c [[color(5)]]; };\n"
"struct ClearOutF6 { float4 c [[color(6)]]; };\n"
"struct ClearOutF7 { float4 c [[color(7)]]; };\n"
"struct ClearOutU1 { uint4 c [[color(1)]]; };\n"
"struct ClearOutU2 { uint4 c [[color(2)]]; };\n"
"struct ClearOutU3 { uint4 c [[color(3)]]; };\n"
"struct ClearOutU4 { uint4 c [[color(4)]]; };\n"
"struct ClearOutU5 { uint4 c [[color(5)]]; };\n"
"struct ClearOutU6 { uint4 c [[color(6)]]; };\n"
"struct ClearOutU7 { uint4 c [[color(7)]]; };\n"
"struct ClearOutI1 { int4 c [[color(1)]]; };\n"
"struct ClearOutI2 { int4 c [[color(2)]]; };\n"
"struct ClearOutI3 { int4 c [[color(3)]]; };\n"
"struct ClearOutI4 { int4 c [[color(4)]]; };\n"
"struct ClearOutI5 { int4 c [[color(5)]]; };\n"
"struct ClearOutI6 { int4 c [[color(6)]]; };\n"
"struct ClearOutI7 { int4 c [[color(7)]]; };\n"
"fragment ClearOutF1 rbx_clear_frag_float_c1(constant ClearUniforms& u [[buffer(30)]]) { return { u.color }; }\n"
"fragment ClearOutF2 rbx_clear_frag_float_c2(constant ClearUniforms& u [[buffer(30)]]) { return { u.color }; }\n"
"fragment ClearOutF3 rbx_clear_frag_float_c3(constant ClearUniforms& u [[buffer(30)]]) { return { u.color }; }\n"
"fragment ClearOutF4 rbx_clear_frag_float_c4(constant ClearUniforms& u [[buffer(30)]]) { return { u.color }; }\n"
"fragment ClearOutF5 rbx_clear_frag_float_c5(constant ClearUniforms& u [[buffer(30)]]) { return { u.color }; }\n"
"fragment ClearOutF6 rbx_clear_frag_float_c6(constant ClearUniforms& u [[buffer(30)]]) { return { u.color }; }\n"
"fragment ClearOutF7 rbx_clear_frag_float_c7(constant ClearUniforms& u [[buffer(30)]]) { return { u.color }; }\n"
"fragment ClearOutU1 rbx_clear_frag_uint_c1(constant ClearUniforms& u [[buffer(30)]]) { return { as_type<uint4>(u.color) }; }\n"
"fragment ClearOutU2 rbx_clear_frag_uint_c2(constant ClearUniforms& u [[buffer(30)]]) { return { as_type<uint4>(u.color) }; }\n"
"fragment ClearOutU3 rbx_clear_frag_uint_c3(constant ClearUniforms& u [[buffer(30)]]) { return { as_type<uint4>(u.color) }; }\n"
"fragment ClearOutU4 rbx_clear_frag_uint_c4(constant ClearUniforms& u [[buffer(30)]]) { return { as_type<uint4>(u.color) }; }\n"
"fragment ClearOutU5 rbx_clear_frag_uint_c5(constant ClearUniforms& u [[buffer(30)]]) { return { as_type<uint4>(u.color) }; }\n"
"fragment ClearOutU6 rbx_clear_frag_uint_c6(constant ClearUniforms& u [[buffer(30)]]) { return { as_type<uint4>(u.color) }; }\n"
"fragment ClearOutU7 rbx_clear_frag_uint_c7(constant ClearUniforms& u [[buffer(30)]]) { return { as_type<uint4>(u.color) }; }\n"
"fragment ClearOutI1 rbx_clear_frag_sint_c1(constant ClearUniforms& u [[buffer(30)]]) { return { as_type<int4>(u.color) }; }\n"
"fragment ClearOutI2 rbx_clear_frag_sint_c2(constant ClearUniforms& u [[buffer(30)]]) { return { as_type<int4>(u.color) }; }\n"
"fragment ClearOutI3 rbx_clear_frag_sint_c3(constant ClearUniforms& u [[buffer(30)]]) { return { as_type<int4>(u.color) }; }\n"
"fragment ClearOutI4 rbx_clear_frag_sint_c4(constant ClearUniforms& u [[buffer(30)]]) { return { as_type<int4>(u.color) }; }\n"
"fragment ClearOutI5 rbx_clear_frag_sint_c5(constant ClearUniforms& u [[buffer(30)]]) { return { as_type<int4>(u.color) }; }\n"
"fragment ClearOutI6 rbx_clear_frag_sint_c6(constant ClearUniforms& u [[buffer(30)]]) { return { as_type<int4>(u.color) }; }\n"
"fragment ClearOutI7 rbx_clear_frag_sint_c7(constant ClearUniforms& u [[buffer(30)]]) { return { as_type<int4>(u.color) }; }\n"
"struct ConvertIndicesUniforms {\n"
"    uint srcOffset;\n"
"    uint dstOffset;\n"
"    uint count;\n"
"    uint mode;\n"
"};\n"
"static inline uint rbx_read_idx(const device uchar* src, uint srcOffset, uint srcType, uint idx) {\n"
"    if (srcType == 0u) {\n"
"        return uint(src[srcOffset + idx]);\n"
"    } else if (srcType == 1u) {\n"
"        uint off = srcOffset + idx * 2u;\n"
"        return uint(src[off]) | (uint(src[off + 1u]) << 8);\n"
"    }\n"
"    uint off = srcOffset + idx * 4u;\n"
"    return uint(src[off]) | (uint(src[off + 1u]) << 8) | (uint(src[off + 2u]) << 16) | (uint(src[off + 3u]) << 24);\n"
"}\n"
"static inline void rbx_write_u16(device uchar* dst, uint dstOffset, uint idx, uint val) {\n"
"    uint off = dstOffset + idx * 2u;\n"
"    dst[off] = uchar(val & 0xFFu);\n"
"    dst[off + 1u] = uchar((val >> 8) & 0xFFu);\n"
"}\n"
"static inline void rbx_write_u32(device uchar* dst, uint dstOffset, uint idx, uint val) {\n"
"    uint off = dstOffset + idx * 4u;\n"
"    dst[off] = uchar(val & 0xFFu);\n"
"    dst[off + 1u] = uchar((val >> 8) & 0xFFu);\n"
"    dst[off + 2u] = uchar((val >> 16) & 0xFFu);\n"
"    dst[off + 3u] = uchar((val >> 24) & 0xFFu);\n"
"}\n"
"kernel void rbx_convert_indices_comp(\n"
"    const device uchar* src [[buffer(0)]],\n"
"    device uchar* dst [[buffer(1)]],\n"
"    constant ConvertIndicesUniforms& u [[buffer(2)]],\n"
"    uint gid [[thread_position_in_grid]]) {\n"
"    uint srcType = (u.mode & 0x3u);\n"
"    uint topoMode = ((u.mode >> 2) & 0x7u);\n"
"    if (topoMode == 0u) {\n"
"        if (gid >= u.count) return;\n"
"        rbx_write_u16(dst, u.dstOffset, gid, rbx_read_idx(src, u.srcOffset, srcType, gid));\n"
"    } else if (topoMode == 1u) {\n"
"        uint qCount = u.count / 4u;\n"
"        if (gid >= qCount) return;\n"
"        uint s = gid * 4u;\n"
"        uint d = gid * 6u;\n"
"        uint i0 = rbx_read_idx(src, u.srcOffset, srcType, s + 0u);\n"
"        uint i1 = rbx_read_idx(src, u.srcOffset, srcType, s + 1u);\n"
"        uint i2 = rbx_read_idx(src, u.srcOffset, srcType, s + 2u);\n"
"        uint i3 = rbx_read_idx(src, u.srcOffset, srcType, s + 3u);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 0u, i0);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 1u, i1);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 2u, i2);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 3u, i0);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 4u, i2);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 5u, i3);\n"
"    } else if (topoMode == 2u) {\n"
"        uint qCount = (u.count >= 4u) ? ((u.count - 2u) / 2u) : 0u;\n"
"        if (gid >= qCount) return;\n"
"        uint s = gid * 2u;\n"
"        uint d = gid * 6u;\n"
"        uint i0 = rbx_read_idx(src, u.srcOffset, srcType, s + 0u);\n"
"        uint i1 = rbx_read_idx(src, u.srcOffset, srcType, s + 1u);\n"
"        uint i2 = rbx_read_idx(src, u.srcOffset, srcType, s + 2u);\n"
"        uint i3 = rbx_read_idx(src, u.srcOffset, srcType, s + 3u);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 0u, i0);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 1u, i1);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 2u, i3);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 3u, i0);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 4u, i3);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 5u, i2);\n"
"    } else if (topoMode == 3u) {\n"
"        uint tCount = (u.count >= 3u) ? (u.count - 2u) : 0u;\n"
"        if (gid >= tCount) return;\n"
"        uint d = gid * 3u;\n"
"        uint i0 = rbx_read_idx(src, u.srcOffset, srcType, 0u);\n"
"        uint i1 = rbx_read_idx(src, u.srcOffset, srcType, gid + 1u);\n"
"        uint i2 = rbx_read_idx(src, u.srcOffset, srcType, gid + 2u);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 0u, i0);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 1u, i1);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 2u, i2);\n"
"    } else if (topoMode == 4u) {\n"
"        uint lCount = (u.count >= 2u) ? u.count : 0u;\n"
"        if (gid >= lCount) return;\n"
"        uint d = gid * 2u;\n"
"        uint i0 = rbx_read_idx(src, u.srcOffset, srcType, gid);\n"
"        uint i1 = rbx_read_idx(src, u.srcOffset, srcType, (gid + 1u) % u.count);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 0u, i0);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 1u, i1);\n"
"    }\n"
"}\n"
"struct PackDepthStencilUniforms {\n"
"    uint width;\n"
"    uint height;\n"
"    uint dstStrideBytes;\n"
"    uint dstOffsetBytes;\n"
"};\n"
"kernel void rbx_pack_d32s8_to_d24s8_comp(\n"
"    depth2d<float> depthTex [[texture(0)]],\n"
"    texture2d<uint> stencilTex [[texture(1)]],\n"
"    device uchar* dst [[buffer(0)]],\n"
"    constant PackDepthStencilUniforms& u [[buffer(1)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x >= u.width || gid.y >= u.height) return;\n"
"    float d = depthTex.read(gid, 0u);\n"
"    uint s = stencilTex.read(gid, 0u).x & 0xFFu;\n"
"    uint d24 = uint(clamp(d, 0.0f, 1.0f) * 16777215.0f + 0.5f) & 0xFFFFFFu;\n"
"    uint packed = d24 | (s << 24);\n"
"    uint off = u.dstOffsetBytes + gid.y * u.dstStrideBytes + gid.x * 4u;\n"
"    dst[off] = uchar(packed & 0xFFu);\n"
"    dst[off + 1u] = uchar((packed >> 8) & 0xFFu);\n"
"    dst[off + 2u] = uchar((packed >> 16) & 0xFFu);\n"
"    dst[off + 3u] = uchar((packed >> 24) & 0xFFu);\n"
"}\n"
"kernel void rbx_pack_d32s8_to_d32s8_comp(\n"
"    depth2d<float> depthTex [[texture(0)]],\n"
"    texture2d<uint> stencilTex [[texture(1)]],\n"
"    device uchar* dst [[buffer(0)]],\n"
"    constant PackDepthStencilUniforms& u [[buffer(1)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x >= u.width || gid.y >= u.height) return;\n"
"    uint dBits = as_type<uint>(depthTex.read(gid, 0u));\n"
"    uint s = stencilTex.read(gid, 0u).x & 0xFFu;\n"
"    uint off = u.dstOffsetBytes + gid.y * u.dstStrideBytes + gid.x * 8u;\n"
"    dst[off] = uchar(dBits & 0xFFu);\n"
"    dst[off + 1u] = uchar((dBits >> 8) & 0xFFu);\n"
"    dst[off + 2u] = uchar((dBits >> 16) & 0xFFu);\n"
"    dst[off + 3u] = uchar((dBits >> 24) & 0xFFu);\n"
"    dst[off + 4u] = uchar(s);\n"
"    dst[off + 5u] = 0;\n"
"    dst[off + 6u] = 0;\n"
"    dst[off + 7u] = 0;\n"
"}\n";

static NSString *const kBcTranscodeMsl =
@"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"struct BcTranscodeUniforms {\n"
"    uint blocksX;\n"
"    uint blocksY;\n"
"    uint depth;\n"
"    uint srcRowBytes;\n"
"    uint srcSliceBytes;\n"
"    uint dstRowBytes;\n"
"    uint dstSliceBytes;\n"
"    uint regionWidth;\n"
"    uint regionHeight;\n"
"    uint flags;\n"
"    uint pad0;\n"
"    uint pad1;\n"
"};\n"
"\n"
"constant int kEtc1Lut[8][4] = {\n"
"    {  2,   8,  -2,   -8 },\n"
"    {  5,  17,  -5,  -17 },\n"
"    {  9,  29,  -9,  -29 },\n"
"    { 13,  42, -13,  -42 },\n"
"    { 18,  60, -18,  -60 },\n"
"    { 24,  80, -24,  -80 },\n"
"    { 33, 106, -33, -106 },\n"
"    { 47, 183, -47, -183 }\n"
"};\n"
"\n"
"constant int kEtc2Lut[8] = { 3, 6, 11, 16, 23, 32, 41, 64 };\n"
"\n"
"constant int kEacLut[16][8] = {\n"
"    { -3, -6,  -9, -15, 2, 5, 8, 14 },\n"
"    { -3, -7, -10, -13, 2, 6, 9, 12 },\n"
"    { -2, -5,  -8, -13, 1, 4, 7, 12 },\n"
"    { -2, -4,  -6, -13, 1, 3, 5, 12 },\n"
"    { -3, -6,  -8, -12, 2, 5, 7, 11 },\n"
"    { -3, -7,  -9, -11, 2, 6, 8, 10 },\n"
"    { -4, -7,  -8, -11, 3, 6, 7, 10 },\n"
"    { -3, -5,  -8, -11, 2, 4, 7, 10 },\n"
"    { -2, -6,  -8, -10, 1, 5, 7,  9 },\n"
"    { -2, -5,  -8, -10, 1, 4, 7,  9 },\n"
"    { -2, -4,  -8, -10, 1, 3, 7,  9 },\n"
"    { -2, -5,  -7, -10, 1, 4, 6,  9 },\n"
"    { -3, -4,  -7, -10, 2, 3, 6,  9 },\n"
"    { -1, -2,  -3, -10, 0, 1, 2,  9 },\n"
"    { -4, -6,  -8,  -9, 3, 5, 7,  8 },\n"
"    { -3, -5,  -7,  -9, 2, 4, 6,  8 }\n"
"};\n"
"\n"
"constant uchar kSubBlockPixels[4][8] = {\n"
"    { 0, 1, 4, 5, 8, 9, 12, 13 },\n"
"    { 2, 3, 6, 7, 10, 11, 14, 15 },\n"
"    { 0, 1, 2, 3, 4, 5, 6, 7 },\n"
"    { 8, 9, 10, 11, 12, 13, 14, 15 }\n"
"};\n"
"\n"
"constant ushort kPart2[64] = {\n"
"    0xccccu,0x8888u,0xeeeeu,0xecc8u,0xc880u,0xfeecu,0xfec8u,0xec80u,\n"
"    0xc800u,0xffecu,0xfe80u,0xe800u,0xffe8u,0xff00u,0xfff0u,0xf000u,\n"
"    0xf710u,0x008eu,0x7100u,0x08ceu,0x008cu,0x7310u,0x3100u,0x8cceu,\n"
"    0x088cu,0x3110u,0x6666u,0x366cu,0x17e8u,0x0ff0u,0x718eu,0x399cu,\n"
"    0xaaaau,0xf0f0u,0x5a5au,0x33ccu,0x3c3cu,0x55aau,0x9696u,0xa55au,\n"
"    0x73ceu,0x13c8u,0x324cu,0x3bdcu,0x6996u,0xc33cu,0x9966u,0x0660u,\n"
"    0x0272u,0x04e4u,0x4e40u,0x2720u,0xc936u,0x936cu,0x39c6u,0x639cu,\n"
"    0x9336u,0x9cc6u,0x817eu,0xe718u,0xccf0u,0x0fccu,0x7744u,0xee22u\n"
"};\n"
"\n"
"constant uint kPart3[64] = {\n"
"    0xaa685050u,0x6a5a5040u,0x5a5a4200u,0x5450a0a8u,0xa5a50000u,0xa0a05050u,0x5555a0a0u,0x5a5a5050u,\n"
"    0xaa550000u,0xaa555500u,0xaaaa5500u,0x90909090u,0x94949494u,0xa4a4a4a4u,0xa9a59450u,0x2a0a4250u,\n"
"    0xa5945040u,0x0a425054u,0xa5a5a500u,0x55a0a0a0u,0xa8a85454u,0x6a6a4040u,0xa4a45000u,0x1a1a0500u,\n"
"    0x0050a4a4u,0xaaa59090u,0x14696914u,0x69691400u,0xa08585a0u,0xaa821414u,0x50a4a450u,0x6a5a0200u,\n"
"    0xa9a58000u,0x5090a0a8u,0xa8a09050u,0x24242424u,0x00aa5500u,0x24924924u,0x24499224u,0x50a50a50u,\n"
"    0x500aa550u,0xaaaa4444u,0x66660000u,0xa5a0a5a0u,0x50a050a0u,0x69286928u,0x44aaaa44u,0x66666600u,\n"
"    0xaa444444u,0x54a854a8u,0x95809580u,0x96969600u,0xa85454a8u,0x80959580u,0xaa141414u,0x96960000u,\n"
"    0xaaaa1414u,0xa05050a0u,0xa0a5a5a0u,0x96000000u,0x40804080u,0xa9a8a9a8u,0xaaaaaa44u,0x2a4a5254u\n"
"};\n"
"\n"
"constant uchar kAnchor2[64] = {\n"
"    15,15,15,15,15,15,15,15,15,15,15,15,15,15,15,15,\n"
"    15, 2, 8, 2, 2, 8, 8,15, 2, 8, 2, 2, 8, 8, 2, 2,\n"
"    15,15, 6, 8, 2, 8,15,15, 2, 8, 2, 2, 2,15,15, 6,\n"
"     6, 2, 6, 8,15,15, 2, 2,15,15,15,15,15, 2, 2,15\n"
"};\n"
"\n"
"constant uchar kAnchor3a[64] = {\n"
"     3, 3,15,15, 8, 3,15,15, 8, 8, 6, 6, 6, 5, 3, 3,\n"
"     3, 3, 8,15, 3, 3, 6,10, 5, 8, 8, 6, 8, 5,15,15,\n"
"     8,15, 3, 5, 6,10, 8,15,15, 3,15, 5,15,15,15,15,\n"
"     3,15, 5, 5, 5, 8, 5,10, 5,10, 8,13,15,12, 3, 3\n"
"};\n"
"\n"
"constant uchar kAnchor3b[64] = {\n"
"    15, 8, 8, 3,15,15, 3, 8,15,15,15,15,15,15,15, 8,\n"
"    15, 8,15, 3,15, 8,15, 8, 3,15, 6,10,15,15,10, 8,\n"
"    15, 3,15,10,10, 8, 9,10, 6,15, 8,15, 3, 6, 6, 8,\n"
"    15, 3,15,15,15,15,15,15,15,15,15,15, 3,15,15, 8\n"
"};\n"
"\n"
"constant uchar kBc67Weight2[4] = { 0, 21, 43, 64 };\n"
"constant uchar kBc67Weight3[8] = { 0, 9, 18, 27, 37, 46, 55, 64 };\n"
"constant uchar kBc67Weight4[16] = { 0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64 };\n"
"\n"
"struct Bc7ModeInfo {\n"
"    uchar subsets;\n"
"    uchar partBits;\n"
"    uchar pBits;\n"
"    uchar rotBits;\n"
"    uchar idxModeBits;\n"
"    uchar colIdxBits;\n"
"    uchar alpIdxBits;\n"
"    uchar colDepth;\n"
"    uchar alpDepth;\n"
"    uchar pad0;\n"
"    uchar pad1;\n"
"    uchar pad2;\n"
"    uchar pad3;\n"
"    uchar pad4;\n"
"    uchar pad5;\n"
"    uchar pad6;\n"
"};\n"
"\n"
"constant Bc7ModeInfo kBc7Modes[8] = {\n"
"    { 3, 4, 6, 0, 0, 3, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0 },\n"
"    { 2, 6, 2, 0, 0, 3, 0, 6, 0, 0, 0, 0, 0, 0, 0, 0 },\n"
"    { 3, 6, 0, 0, 0, 2, 0, 5, 0, 0, 0, 0, 0, 0, 0, 0 },\n"
"    { 2, 6, 4, 0, 0, 2, 0, 7, 0, 0, 0, 0, 0, 0, 0, 0 },\n"
"    { 1, 0, 0, 2, 1, 2, 3, 5, 6, 0, 0, 0, 0, 0, 0, 0 },\n"
"    { 1, 0, 0, 2, 0, 2, 2, 7, 8, 0, 0, 0, 0, 0, 0, 0 },\n"
"    { 1, 0, 2, 0, 0, 4, 0, 7, 7, 0, 0, 0, 0, 0, 0, 0 },\n"
"    { 2, 6, 4, 0, 0, 2, 0, 5, 5, 0, 0, 0, 0, 0, 0, 0 }\n"
"};\n"
"\n"
"static inline ulong rbx_load_u64(const device uint* src, uint byteOff) {\n"
"    uint wi = byteOff >> 2;\n"
"    return ulong(src[wi]) | (ulong(src[wi + 1u]) << 32);\n"
"}\n"
"\n"
"static inline void rbx_store_u64(device uint* dst, uint byteOff, ulong v) {\n"
"    uint wi = byteOff >> 2;\n"
"    dst[wi] = uint(v & 0xFFFFFFFFul);\n"
"    dst[wi + 1u] = uint(v >> 32);\n"
"}\n"
"\n"
"static inline ulong rbx_bswap64(ulong v) {\n"
"    uint hi = uint(v >> 32);\n"
"    uint lo = uint(v & 0xFFFFFFFFul);\n"
"    uint w0 = ((hi & 0xFF000000u) >> 24) | ((hi & 0x00FF0000u) >> 8) |\n"
"              ((hi & 0x0000FF00u) << 8)  | ((hi & 0x000000FFu) << 24);\n"
"    uint w1 = ((lo & 0xFF000000u) >> 24) | ((lo & 0x00FF0000u) >> 8) |\n"
"              ((lo & 0x0000FF00u) << 8)  | ((lo & 0x000000FFu) << 24);\n"
"    return ulong(w0) | (ulong(w1) << 32);\n"
"}\n"
"\n"
"static inline int rbx_sat255(int v) { return clamp(v, 0, 255); }\n"
"static inline int rbx_dist3(int r0, int g0, int b0, int r1, int g1, int b1) {\n"
"    int dr = r0 - r1, dg = g0 - g1, db = b0 - b1;\n"
"    return dr * dr + dg * dg + db * db;\n"
"}\n"
"static inline int rbx_q4(int v) { return (v * 15 + 127) / 255; }\n"
"static inline int rbx_q5(int v) { return (v * 31 + 127) / 255; }\n"
"static inline int rbx_q6(int v) { return (v * 63 + 127) / 255; }\n"
"static inline int rbx_q7(int v) { return (v * 127 + 127) / 255; }\n"
"static inline int rbx_e4(int v) { return (v << 4) | v; }\n"
"static inline int rbx_e5(int v) { return (v << 3) | (v >> 2); }\n"
"static inline int rbx_e6(int v) { return (v << 2) | (v >> 4); }\n"
"static inline int rbx_e7(int v) { return (v << 1) | (v >> 6); }\n"
"static inline int rbx_clamp_delta(int first, int second) {\n"
"    return clamp(clamp(second, first - 4, first + 3), 0, 31);\n"
"}\n"
"\n"
"static inline uint rbx_pack_etc2_indices(uint packedIdx) {\n"
"    uint lsb = 0u, msb = 0u;\n"
"    for (uint y = 0u; y < 4u; ++y) {\n"
"        for (uint x = 0u; x < 4u; ++x) {\n"
"            uint bit = x * 4u + y;\n"
"            uint idx = (packedIdx >> ((y * 4u + x) * 2u)) & 3u;\n"
"            lsb |= (idx & 1u) << bit;\n"
"            msb |= ((idx >> 1) & 1u) << bit;\n"
"        }\n"
"    }\n"
"    return ((msb >> 8) & 0xFFu) | ((msb & 0xFFu) << 8) |\n"
"           (((lsb >> 8) & 0xFFu) << 16) | ((lsb & 0xFFu) << 24);\n"
"}\n"
"\n"
"static inline uint rbx_pack_mode_t(int r0, int g0, int b0, int r1, int g1, int b1, int di) {\n"
"    int low = r0 & 3;\n"
"    int high = (r0 >> 2) & 3;\n"
"    int deltaHigh = (low + high >= 4) ? 0 : 1;\n"
"    int baseHigh = (low + high >= 4) ? 7 : 0;\n"
"    return uint(low) | (uint(deltaHigh) << 2) | (uint(high) << 3) | (uint(baseHigh) << 5) |\n"
"           (uint(b0) << 8) | (uint(g0) << 12) | (uint(g1) << 16) | (uint(r1) << 20) |\n"
"           (uint(di & 1) << 24) | (1u << 25) | (uint((di >> 1) & 3) << 26) | (uint(b1) << 28);\n"
"}\n"
"\n"
"static inline uint rbx_pack_mode_h(int r0, int g0, int b0, int r1, int g1, int b1, int di) {\n"
"    int redBaseHigh = (r0 < 4) ? 1 : 0;\n"
"    int gbl = ((g0 & 1) << 1) | ((b0 >> 3) & 1);\n"
"    int gdl = (b0 >> 1) & 3;\n"
"    int gdh = (gbl + gdl >= 4) ? 0 : 1;\n"
"    int gbh = (gbl + gdl >= 4) ? 7 : 0;\n"
"    return uint((g0 >> 1) & 7) | (uint(r0) << 3) | (uint(redBaseHigh) << 7) |\n"
"           (uint((b0 >> 1) & 3) << 8) | (uint(gdh) << 10) | (uint((b0 >> 3) & 1) << 11) |\n"
"           (uint(g0 & 1) << 12) | (uint(gbh) << 13) | (uint((g1 >> 1) & 7) << 16) |\n"
"           (uint(r1) << 19) | (uint(b0 & 1) << 23) | (uint((di >> 1) & 1) << 24) |\n"
"           (1u << 25) | (uint((di >> 2) & 1) << 26) | (uint(b1) << 27) | (uint(g1 & 1) << 31);\n"
"}\n"
"\n"
"static inline ulong rbx_pack_mode_planar(int r0, int g0, int b0, int rh, int gh, int bh, int rv, int gv, int bv) {\n"
"    int redBaseHigh = ((r0 >> 2) < 4) ? 1 : 0;\n"
"    int greenBaseHigh = (((g0 >> 2) & 0xF) < 4) ? 1 : 0;\n"
"    int bbl = (b0 >> 3) & 3;\n"
"    int bdl = (b0 >> 1) & 3;\n"
"    int bdh = (bbl + bdl >= 4) ? 0 : 1;\n"
"    int bbh = (bbl + bdl >= 4) ? 7 : 0;\n"
"    return ulong(uint((g0 >> 6) & 1)) |\n"
"           (ulong(uint(r0 & 0x3F)) << 1) |\n"
"           (ulong(uint(redBaseHigh)) << 7) |\n"
"           (ulong(uint((b0 >> 5) & 1)) << 8) |\n"
"           (ulong(uint(g0 & 0x3F)) << 9) |\n"
"           (ulong(uint(greenBaseHigh)) << 15) |\n"
"           (ulong(uint((b0 >> 1) & 3)) << 16) |\n"
"           (ulong(uint(bdh)) << 18) |\n"
"           (ulong(uint((b0 >> 3) & 3)) << 19) |\n"
"           (ulong(uint(bbh)) << 21) |\n"
"           (ulong(uint(rh & 1)) << 24) |\n"
"           (1ul << 25) |\n"
"           (ulong(uint((rh >> 1) & 0x1F)) << 26) |\n"
"           (ulong(uint(b0 & 1)) << 31) |\n"
"           (ulong(uint((bh >> 5) & 1)) << 32) |\n"
"           (ulong(uint(gh & 0x7F)) << 33) |\n"
"           (ulong(uint((rv >> 3) & 7)) << 40) |\n"
"           (ulong(uint(bh & 0x1F)) << 43) |\n"
"           (ulong(uint((gv >> 2) & 0x1F)) << 48) |\n"
"           (ulong(uint(rv & 7)) << 53) |\n"
"           (ulong(uint(bv & 0x3F)) << 56) |\n"
"           (ulong(uint(gv & 3)) << 62);\n"
"}\n"
"\n"
"static int rbx_find_best_table(\n"
"    const thread uchar* pr, const thread uchar* pg, const thread uchar* pb,\n"
"    uint subIdx, int br, int bg, int bb,\n"
"    thread uint& packedIdx, thread int& bestTable) {\n"
"    int bestErr = 0x7FFFFFFF;\n"
"    bestTable = 0;\n"
"    uint bestSub = 0u;\n"
"    for (int t = 0; t < 8; ++t) {\n"
"        int mr[4], mg[4], mb[4];\n"
"        for (int k = 0; k < 4; ++k) {\n"
"            int d = kEtc1Lut[t][k];\n"
"            mr[k] = rbx_sat255(br + d);\n"
"            mg[k] = rbx_sat255(bg + d);\n"
"            mb[k] = rbx_sat255(bb + d);\n"
"        }\n"
"        int err = 0;\n"
"        uint curSub = 0u;\n"
"        for (int p = 0; p < 8; ++p) {\n"
"            uint i = uint(kSubBlockPixels[subIdx][p]);\n"
"            int r = int(pr[i]), g = int(pg[i]), b = int(pb[i]);\n"
"            int pe = 0x7FFFFFFF;\n"
"            uint pi = 0u;\n"
"            for (uint k = 0u; k < 4u; ++k) {\n"
"                int d = rbx_dist3(mr[k], mg[k], mb[k], r, g, b);\n"
"                if (d < pe) { pe = d; pi = k; }\n"
"            }\n"
"            curSub |= (pi << (i * 2u));\n"
"            err += pe;\n"
"            if (err >= bestErr) break;\n"
"        }\n"
"        if (err < bestErr) {\n"
"            bestErr = err;\n"
"            bestTable = t;\n"
"            bestSub = curSub;\n"
"            if (err == 0) break;\n"
"        }\n"
"    }\n"
"    packedIdx |= bestSub;\n"
"    return bestErr;\n"
"}\n"
"\n"
"static int rbx_select_palette(\n"
"    const thread uchar* pr, const thread uchar* pg, const thread uchar* pb,\n"
"    uint transpMask,\n"
"    const thread int* palR, const thread int* palG, const thread int* palB,\n"
"    thread uint& outIdx, int errLimit) {\n"
"    int err = 0;\n"
"    uint idx = 0u;\n"
"    bool pta = (transpMask != 0u);\n"
"    for (uint i = 0u; i < 16u; ++i) {\n"
"        if (pta && ((transpMask >> i) & 1u) != 0u) {\n"
"            idx |= (2u << (i * 2u));\n"
"            continue;\n"
"        }\n"
"        int r = int(pr[i]), g = int(pg[i]), b = int(pb[i]);\n"
"        int pe = 0x7FFFFFFF;\n"
"        uint pi = 0u;\n"
"        for (uint k = 0u; k < 4u; ++k) {\n"
"            if (pta && k == 2u) continue;\n"
"            int d = rbx_dist3(palR[k], palG[k], palB[k], r, g, b);\n"
"            if (d < pe) { pe = d; pi = k; }\n"
"        }\n"
"        idx |= (pi << (i * 2u));\n"
"        err += pe;\n"
"        if (err >= errLimit) return 0x7FFFFFFF;\n"
"    }\n"
"    outIdx = idx;\n"
"    return err;\n"
"}\n"
"\n"
"static void rbx_try_mode_t(\n"
"    const thread uchar* pr, const thread uchar* pg, const thread uchar* pb,\n"
"    uint transpMask, int r0, int g0, int b0, int r1, int g1, int b1,\n"
"    thread int& bestErr, thread uint& bestLow, thread uint& bestIdx) {\n"
"    int q0r = rbx_q4(r0), q0g = rbx_q4(g0), q0b = rbx_q4(b0);\n"
"    int q1r = rbx_q4(r1), q1g = rbx_q4(g1), q1b = rbx_q4(b1);\n"
"    int e0r = rbx_e4(q0r), e0g = rbx_e4(q0g), e0b = rbx_e4(q0b);\n"
"    int e1r = rbx_e4(q1r), e1g = rbx_e4(q1g), e1b = rbx_e4(q1b);\n"
"    int palR[4], palG[4], palB[4];\n"
"    palR[0] = e0r; palG[0] = e0g; palB[0] = e0b;\n"
"    palR[2] = e1r; palG[2] = e1g; palB[2] = e1b;\n"
"    for (int di = 0; di < 8; ++di) {\n"
"        int d = kEtc2Lut[di];\n"
"        palR[1] = rbx_sat255(e1r + d); palG[1] = rbx_sat255(e1g + d); palB[1] = rbx_sat255(e1b + d);\n"
"        palR[3] = rbx_sat255(e1r - d); palG[3] = rbx_sat255(e1g - d); palB[3] = rbx_sat255(e1b - d);\n"
"        uint curIdx = 0u;\n"
"        int err = rbx_select_palette(pr, pg, pb, transpMask, palR, palG, palB, curIdx, bestErr);\n"
"        if (err < bestErr) {\n"
"            bestErr = err;\n"
"            bestLow = rbx_pack_mode_t(q0r, q0g, q0b, q1r, q1g, q1b, di);\n"
"            bestIdx = curIdx;\n"
"            if (err == 0) return;\n"
"        }\n"
"    }\n"
"}\n"
"\n"
"static void rbx_try_mode_h(\n"
"    const thread uchar* pr, const thread uchar* pg, const thread uchar* pb,\n"
"    uint transpMask, int r0, int g0, int b0, int r1, int g1, int b1,\n"
"    thread int& bestErr, thread uint& bestLow, thread uint& bestIdx) {\n"
"    int q0r = rbx_q4(r0), q0g = rbx_q4(g0), q0b = rbx_q4(b0);\n"
"    int q1r = rbx_q4(r1), q1g = rbx_q4(g1), q1b = rbx_q4(b1);\n"
"    int p0 = (q0r << 8) | (q0g << 4) | q0b;\n"
"    int p1 = (q1r << 8) | (q1g << 4) | q1b;\n"
"    if (p0 == p1) return;\n"
"    int palR[4], palG[4], palB[4];\n"
"    for (int di = 0; di < 8; ++di) {\n"
"        bool swp = (p0 > p1) != ((di & 1) != 0);\n"
"        int ar = swp ? q1r : q0r, ag = swp ? q1g : q0g, ab = swp ? q1b : q0b;\n"
"        int br = swp ? q0r : q1r, bg = swp ? q0g : q1g, bb = swp ? q0b : q1b;\n"
"        int ear = rbx_e4(ar), eag = rbx_e4(ag), eab = rbx_e4(ab);\n"
"        int ebr = rbx_e4(br), ebg = rbx_e4(bg), ebb = rbx_e4(bb);\n"
"        int d = kEtc2Lut[di];\n"
"        palR[0] = rbx_sat255(ear + d); palG[0] = rbx_sat255(eag + d); palB[0] = rbx_sat255(eab + d);\n"
"        palR[1] = rbx_sat255(ear - d); palG[1] = rbx_sat255(eag - d); palB[1] = rbx_sat255(eab - d);\n"
"        palR[2] = rbx_sat255(ebr + d); palG[2] = rbx_sat255(ebg + d); palB[2] = rbx_sat255(ebb + d);\n"
"        palR[3] = rbx_sat255(ebr - d); palG[3] = rbx_sat255(ebg - d); palB[3] = rbx_sat255(ebb - d);\n"
"        uint curIdx = 0u;\n"
"        int err = rbx_select_palette(pr, pg, pb, transpMask, palR, palG, palB, curIdx, bestErr);\n"
"        if (err < bestErr) {\n"
"            bestErr = err;\n"
"            bestLow = rbx_pack_mode_h(ar, ag, ab, br, bg, bb, di);\n"
"            bestIdx = curIdx;\n"
"            if (err == 0) return;\n"
"        }\n"
"    }\n"
"}\n"
"\n"
"static bool rbx_cluster_rgb(\n"
"    const thread uchar* pr, const thread uchar* pg, const thread uchar* pb,\n"
"    uint skipMask,\n"
"    thread int& r0, thread int& g0, thread int& b0,\n"
"    thread int& r1, thread int& g1, thread int& b1) {\n"
"    int mn[3] = { 255, 255, 255 };\n"
"    int mx[3] = { 0, 0, 0 };\n"
"    for (uint i = 0u; i < 16u; ++i) {\n"
"        if (((skipMask >> i) & 1u) != 0u) continue;\n"
"        int r = int(pr[i]), g = int(pg[i]), b = int(pb[i]);\n"
"        mn[0] = min(mn[0], r); mx[0] = max(mx[0], r);\n"
"        mn[1] = min(mn[1], g); mx[1] = max(mx[1], g);\n"
"        mn[2] = min(mn[2], b); mx[2] = max(mx[2], b);\n"
"    }\n"
"    int comp = 0;\n"
"    if (mx[1] - mn[1] > mx[comp] - mn[comp]) comp = 1;\n"
"    if (mx[2] - mn[2] > mx[comp] - mn[comp]) comp = 2;\n"
"    if (mx[comp] - mn[comp] <= 0) return false;\n"
"    int thresh = (mn[comp] + mx[comp] + 1) >> 1;\n"
"    int sr0 = 0, sg0 = 0, sb0 = 0, c0 = 0;\n"
"    int sr1 = 0, sg1 = 0, sb1 = 0, c1 = 0;\n"
"    for (uint i = 0u; i < 16u; ++i) {\n"
"        if (((skipMask >> i) & 1u) != 0u) continue;\n"
"        int r = int(pr[i]), g = int(pg[i]), b = int(pb[i]);\n"
"        int v = (comp == 0) ? r : ((comp == 1) ? g : b);\n"
"        if (v < thresh) { sr0 += r; sg0 += g; sb0 += b; c0++; }\n"
"        else            { sr1 += r; sg1 += g; sb1 += b; c1++; }\n"
"    }\n"
"    if (c0 == 0 || c1 == 0) return false;\n"
"    r0 = sr0 / c0; g0 = sg0 / c0; b0 = sb0 / c0;\n"
"    r1 = sr1 / c1; g1 = sg1 / c1; b1 = sb1 / c1;\n"
"    return true;\n"
"}\n"
"\n"
"static void rbx_fit_plane(const thread uchar* p, thread int& origin, thread int& horiz, thread int& vert) {\n"
"    int sum = 0, sumX = 0, sumY = 0;\n"
"    for (int y = 0; y < 4; ++y) {\n"
"        for (int x = 0; x < 4; ++x) {\n"
"            int v = int(p[y * 4 + x]);\n"
"            sum += v; sumX += x * v; sumY += y * v;\n"
"        }\n"
"    }\n"
"    float slopeSum = float(sumX + sumY - 3 * sum) * 0.05f;\n"
"    float slopeDiff = float(sumX - sumY) * 0.05f;\n"
"    float dh = (slopeSum + slopeDiff) * 0.5f;\n"
"    float dv = (slopeSum - slopeDiff) * 0.5f;\n"
"    float o = (float(sum) - 24.0f * slopeSum) * 0.0625f;\n"
"    origin = rbx_sat255(int(round(o)));\n"
"    horiz = rbx_sat255(int(round(o + dh * 4.0f)));\n"
"    vert = rbx_sat255(int(round(o + dv * 4.0f)));\n"
"}\n"
"\n"
"static ulong rbx_encode_planar(\n"
"    const thread uchar* pr, const thread uchar* pg, const thread uchar* pb,\n"
"    thread int& outErr) {\n"
"    int or0, hr, vr, og0, hg, vg, ob0, hb, vb;\n"
"    rbx_fit_plane(pr, or0, hr, vr);\n"
"    rbx_fit_plane(pg, og0, hg, vg);\n"
"    rbx_fit_plane(pb, ob0, hb, vb);\n"
"    int q0r = rbx_q6(or0), q0g = rbx_q7(og0), q0b = rbx_q6(ob0);\n"
"    int qhr = rbx_q6(hr),  qhg = rbx_q7(hg),  qhb = rbx_q6(hb);\n"
"    int qvr = rbx_q6(vr),  qvg = rbx_q7(vg),  qvb = rbx_q6(vb);\n"
"    int e0r = rbx_e6(q0r), e0g = rbx_e7(q0g), e0b = rbx_e6(q0b);\n"
"    int ehr = rbx_e6(qhr), ehg = rbx_e7(qhg), ehb = rbx_e6(qhb);\n"
"    int evr = rbx_e6(qvr), evg = rbx_e7(qvg), evb = rbx_e6(qvb);\n"
"    int err = 0;\n"
"    for (int y = 0; y < 4; ++y) {\n"
"        for (int x = 0; x < 4; ++x) {\n"
"            int i = y * 4 + x;\n"
"            int r = rbx_sat255((x * (ehr - e0r) + y * (evr - e0r) + e0r * 4 + 2) >> 2);\n"
"            int g = rbx_sat255((x * (ehg - e0g) + y * (evg - e0g) + e0g * 4 + 2) >> 2);\n"
"            int b = rbx_sat255((x * (ehb - e0b) + y * (evb - e0b) + e0b * 4 + 2) >> 2);\n"
"            err += rbx_dist3(r, g, b, int(pr[i]), int(pg[i]), int(pb[i]));\n"
"        }\n"
"    }\n"
"    outErr = err;\n"
"    return rbx_pack_mode_planar(q0r, q0g, q0b, qhr, qhg, qhb, qvr, qvg, qvb);\n"
"}\n"
"\n"
"static ulong rbx_encode_etc2_rgb(\n"
"    const thread uchar* pr, const thread uchar* pg, const thread uchar* pb,\n"
"    bool allowIndividual) {\n"
"    int bestErr = 0x7FFFFFFF;\n"
"    uint bestLow = 0u;\n"
"    uint bestIdx = 0u;\n"
"    for (uint flip = 0u; flip < 2u; ++flip) {\n"
"        uint s0 = flip * 2u;\n"
"        uint s1 = s0 + 1u;\n"
"        int sr0 = 0, sg0 = 0, sb0 = 0, sr1 = 0, sg1 = 0, sb1 = 0;\n"
"        for (int p = 0; p < 8; ++p) {\n"
"            uint i0 = uint(kSubBlockPixels[s0][p]);\n"
"            uint i1 = uint(kSubBlockPixels[s1][p]);\n"
"            sr0 += int(pr[i0]); sg0 += int(pg[i0]); sb0 += int(pb[i0]);\n"
"            sr1 += int(pr[i1]); sg1 += int(pg[i1]); sb1 += int(pb[i1]);\n"
"        }\n"
"        int ar0 = sr0 >> 3, ag0 = sg0 >> 3, ab0 = sb0 >> 3;\n"
"        int ar1 = sr1 >> 3, ag1 = sg1 >> 3, ab1 = sb1 >> 3;\n"
"        if (allowIndividual) {\n"
"            int ir0 = rbx_q4(ar0), ig0 = rbx_q4(ag0), ib0 = rbx_q4(ab0);\n"
"            int ir1 = rbx_q4(ar1), ig1 = rbx_q4(ag1), ib1 = rbx_q4(ab1);\n"
"            uint curIdx = 0u;\n"
"            int t0 = 0, t1 = 0;\n"
"            int err = rbx_find_best_table(pr, pg, pb, s0, rbx_e4(ir0), rbx_e4(ig0), rbx_e4(ib0), curIdx, t0) +\n"
"                      rbx_find_best_table(pr, pg, pb, s1, rbx_e4(ir1), rbx_e4(ig1), rbx_e4(ib1), curIdx, t1);\n"
"            if (err < bestErr) {\n"
"                bestErr = err;\n"
"                bestLow = uint((ir0 << 4) | ir1) | (uint((ig0 << 4) | ig1) << 8) | (uint((ib0 << 4) | ib1) << 16) |\n"
"                          (uint(t0) << 29) | (uint(t1) << 26) | (flip << 24);\n"
"                bestIdx = curIdx;\n"
"            }\n"
"        }\n"
"        int dr0 = rbx_q5(ar0), dg0 = rbx_q5(ag0), db0 = rbx_q5(ab0);\n"
"        int dr1 = rbx_clamp_delta(dr0, rbx_q5(ar1));\n"
"        int dg1 = rbx_clamp_delta(dg0, rbx_q5(ag1));\n"
"        int db1 = rbx_clamp_delta(db0, rbx_q5(ab1));\n"
"        uint curIdx = 0u;\n"
"        int t0 = 0, t1 = 0;\n"
"        int err = rbx_find_best_table(pr, pg, pb, s0, rbx_e5(dr0), rbx_e5(dg0), rbx_e5(db0), curIdx, t0) +\n"
"                  rbx_find_best_table(pr, pg, pb, s1, rbx_e5(dr1), rbx_e5(dg1), rbx_e5(db1), curIdx, t1);\n"
"        if (err < bestErr) {\n"
"            bestErr = err;\n"
"            bestLow = uint((dr0 << 3) | ((dr1 - dr0) & 7)) |\n"
"                      (uint((dg0 << 3) | ((dg1 - dg0) & 7)) << 8) |\n"
"                      (uint((db0 << 3) | ((db1 - db0) & 7)) << 16) |\n"
"                      (uint(t0) << 29) | (uint(t1) << 26) | (1u << 25) | (flip << 24);\n"
"            bestIdx = curIdx;\n"
"        }\n"
"        if (bestErr == 0) return ulong(bestLow) | (ulong(rbx_pack_etc2_indices(bestIdx)) << 32);\n"
"    }\n"
"    int cr0 = 0, cg0 = 0, cb0 = 0, cr1 = 0, cg1 = 0, cb1 = 0;\n"
"    if (rbx_cluster_rgb(pr, pg, pb, 0u, cr0, cg0, cb0, cr1, cg1, cb1)) {\n"
"        rbx_try_mode_t(pr, pg, pb, 0u, cr0, cg0, cb0, cr1, cg1, cb1, bestErr, bestLow, bestIdx);\n"
"        rbx_try_mode_t(pr, pg, pb, 0u, cr1, cg1, cb1, cr0, cg0, cb0, bestErr, bestLow, bestIdx);\n"
"        rbx_try_mode_h(pr, pg, pb, 0u, cr0, cg0, cb0, cr1, cg1, cb1, bestErr, bestLow, bestIdx);\n"
"    } else {\n"
"        int r0 = int(pr[0]), g0 = int(pg[0]), b0 = int(pb[0]);\n"
"        rbx_try_mode_t(pr, pg, pb, 0u, r0, g0, b0, r0, g0, b0, bestErr, bestLow, bestIdx);\n"
"    }\n"
"    if (bestErr == 0) return ulong(bestLow) | (ulong(rbx_pack_etc2_indices(bestIdx)) << 32);\n"
"    int planarErr = 0;\n"
"    ulong planarBlk = rbx_encode_planar(pr, pg, pb, planarErr);\n"
"    if (planarErr < bestErr) return planarBlk;\n"
"    return ulong(bestLow) | (ulong(rbx_pack_etc2_indices(bestIdx)) << 32);\n"
"}\n"
"\n"
"static int rbx_find_best_table_pta(\n"
"    const thread uchar* pr, const thread uchar* pg, const thread uchar* pb,\n"
"    uint transpMask, uint subIdx, int br, int bg, int bb,\n"
"    thread uint& packedIdx, thread int& bestTable) {\n"
"    int bestErr = 0x7FFFFFFF;\n"
"    bestTable = 0;\n"
"    uint bestSub = 0u;\n"
"    for (int t = 0; t < 8; ++t) {\n"
"        int large = kEtc1Lut[t][1];\n"
"        int ur = rbx_sat255(br + large), ug = rbx_sat255(bg + large), ub = rbx_sat255(bb + large);\n"
"        int dr = rbx_sat255(br - large), dg = rbx_sat255(bg - large), db = rbx_sat255(bb - large);\n"
"        int err = 0;\n"
"        uint curSub = 0u;\n"
"        for (int p = 0; p < 8; ++p) {\n"
"            uint i = uint(kSubBlockPixels[subIdx][p]);\n"
"            if (((transpMask >> i) & 1u) != 0u) {\n"
"                curSub |= (2u << (i * 2u));\n"
"                continue;\n"
"            }\n"
"            int r = int(pr[i]), g = int(pg[i]), b = int(pb[i]);\n"
"            int d0 = rbx_dist3(br, bg, bb, r, g, b);\n"
"            int d1 = rbx_dist3(ur, ug, ub, r, g, b);\n"
"            int d3 = rbx_dist3(dr, dg, db, r, g, b);\n"
"            int pe = d0; uint pi = 0u;\n"
"            if (d1 < pe) { pe = d1; pi = 1u; }\n"
"            if (d3 < pe) { pe = d3; pi = 3u; }\n"
"            curSub |= (pi << (i * 2u));\n"
"            err += pe;\n"
"            if (err >= bestErr) break;\n"
"        }\n"
"        if (err < bestErr) {\n"
"            bestErr = err; bestTable = t; bestSub = curSub;\n"
"            if (err == 0) break;\n"
"        }\n"
"    }\n"
"    packedIdx |= bestSub;\n"
"    return bestErr;\n"
"}\n"
"\n"
"static ulong rbx_encode_etc2_pta(\n"
"    const thread uchar* pr, const thread uchar* pg, const thread uchar* pb,\n"
"    uint transpMask) {\n"
"    if ((transpMask & 0xFFFFu) == 0xFFFFu) {\n"
"        return ulong(rbx_pack_etc2_indices(0xAAAAAAAAu)) << 32;\n"
"    }\n"
"    uint firstOpaque = ctz((~transpMask) & 0xFFFFu);\n"
"    int bestErr = 0x7FFFFFFF;\n"
"    uint bestLow = 0u;\n"
"    uint bestIdx = 0u;\n"
"    for (uint flip = 0u; flip < 2u; ++flip) {\n"
"        uint s0 = flip * 2u, s1 = s0 + 1u;\n"
"        int sr0 = 0, sg0 = 0, sb0 = 0, c0 = 0;\n"
"        int sr1 = 0, sg1 = 0, sb1 = 0, c1 = 0;\n"
"        int mnR0 = 255, mxR0 = 0, mnG0 = 255, mxG0 = 0, mnB0 = 255, mxB0 = 0;\n"
"        int mnR1 = 255, mxR1 = 0, mnG1 = 255, mxG1 = 0, mnB1 = 255, mxB1 = 0;\n"
"        for (int p = 0; p < 8; ++p) {\n"
"            uint i0 = uint(kSubBlockPixels[s0][p]);\n"
"            if (((transpMask >> i0) & 1u) == 0u) {\n"
"                int r = int(pr[i0]), g = int(pg[i0]), b = int(pb[i0]);\n"
"                sr0 += r; sg0 += g; sb0 += b; c0++;\n"
"                mnR0 = min(mnR0, r); mxR0 = max(mxR0, r);\n"
"                mnG0 = min(mnG0, g); mxG0 = max(mxG0, g);\n"
"                mnB0 = min(mnB0, b); mxB0 = max(mxB0, b);\n"
"            }\n"
"            uint i1 = uint(kSubBlockPixels[s1][p]);\n"
"            if (((transpMask >> i1) & 1u) == 0u) {\n"
"                int r = int(pr[i1]), g = int(pg[i1]), b = int(pb[i1]);\n"
"                sr1 += r; sg1 += g; sb1 += b; c1++;\n"
"                mnR1 = min(mnR1, r); mxR1 = max(mxR1, r);\n"
"                mnG1 = min(mnG1, g); mxG1 = max(mxG1, g);\n"
"                mnB1 = min(mnB1, b); mxB1 = max(mxB1, b);\n"
"            }\n"
"        }\n"
"        for (int pass = 0; pass < 2; ++pass) {\n"
"            int ar0 = (c0 > 0) ? ((pass == 0) ? (sr0 / c0) : ((mnR0 + mxR0) >> 1)) : 0;\n"
"            int ag0 = (c0 > 0) ? ((pass == 0) ? (sg0 / c0) : ((mnG0 + mxG0) >> 1)) : 0;\n"
"            int ab0 = (c0 > 0) ? ((pass == 0) ? (sb0 / c0) : ((mnB0 + mxB0) >> 1)) : 0;\n"
"            int ar1 = (c1 > 0) ? ((pass == 0) ? (sr1 / c1) : ((mnR1 + mxR1) >> 1)) : 0;\n"
"            int ag1 = (c1 > 0) ? ((pass == 0) ? (sg1 / c1) : ((mnG1 + mxG1) >> 1)) : 0;\n"
"            int ab1 = (c1 > 0) ? ((pass == 0) ? (sb1 / c1) : ((mnB1 + mxB1) >> 1)) : 0;\n"
"            if (c0 == 0) { ar0 = ar1; ag0 = ag1; ab0 = ab1; }\n"
"            else if (c1 == 0) { ar1 = ar0; ag1 = ag0; ab1 = ab0; }\n"
"            int dr0 = rbx_q5(ar0), dg0 = rbx_q5(ag0), db0 = rbx_q5(ab0);\n"
"            int dr1 = rbx_clamp_delta(dr0, rbx_q5(ar1));\n"
"            int dg1 = rbx_clamp_delta(dg0, rbx_q5(ag1));\n"
"            int db1 = rbx_clamp_delta(db0, rbx_q5(ab1));\n"
"            uint curIdx = 0u; int t0 = 0, t1 = 0;\n"
"            int err = rbx_find_best_table_pta(pr, pg, pb, transpMask, s0, rbx_e5(dr0), rbx_e5(dg0), rbx_e5(db0), curIdx, t0) +\n"
"                      rbx_find_best_table_pta(pr, pg, pb, transpMask, s1, rbx_e5(dr1), rbx_e5(dg1), rbx_e5(db1), curIdx, t1);\n"
"            if (err < bestErr) {\n"
"                bestErr = err;\n"
"                bestLow = uint((dr0 << 3) | ((dr1 - dr0) & 7)) |\n"
"                          (uint((dg0 << 3) | ((dg1 - dg0) & 7)) << 8) |\n"
"                          (uint((db0 << 3) | ((db1 - db0) & 7)) << 16) |\n"
"                          (uint(t0) << 29) | (uint(t1) << 26) | (flip << 24);\n"
"                bestIdx = curIdx;\n"
"                if (bestErr == 0) break;\n"
"            }\n"
"        }\n"
"    }\n"
"    if (bestErr != 0) {\n"
"        int cr0 = 0, cg0 = 0, cb0 = 0, cr1 = 0, cg1 = 0, cb1 = 0;\n"
"        if (rbx_cluster_rgb(pr, pg, pb, transpMask, cr0, cg0, cb0, cr1, cg1, cb1)) {\n"
"            rbx_try_mode_t(pr, pg, pb, transpMask, cr0, cg0, cb0, cr1, cg1, cb1, bestErr, bestLow, bestIdx);\n"
"            rbx_try_mode_t(pr, pg, pb, transpMask, cr1, cg1, cb1, cr0, cg0, cb0, bestErr, bestLow, bestIdx);\n"
"            rbx_try_mode_h(pr, pg, pb, transpMask, cr0, cg0, cb0, cr1, cg1, cb1, bestErr, bestLow, bestIdx);\n"
"        } else {\n"
"            int r = int(pr[firstOpaque]), g = int(pg[firstOpaque]), b = int(pb[firstOpaque]);\n"
"            rbx_try_mode_t(pr, pg, pb, transpMask, r, g, b, r, g, b, bestErr, bestLow, bestIdx);\n"
"        }\n"
"    }\n"
"    return ulong(bestLow & ~(1u << 25)) | (ulong(rbx_pack_etc2_indices(bestIdx)) << 32);\n"
"}\n"
"\n"
"static inline ulong rbx_pack_eac_block(int baseVal, int mult, int table, ulong packedIdx) {\n"
"    ulong blk = (ulong(uint(baseVal) & 0xFFu) << 56) | (ulong(uint((mult << 4) | table) & 0xFFu) << 48);\n"
"    for (uint y = 0u; y < 4u; ++y) {\n"
"        for (uint x = 0u; x < 4u; ++x) {\n"
"            uint colMajor = x * 4u + y;\n"
"            uint rowMajor = y * 4u + x;\n"
"            ulong idx3 = (packedIdx >> (rowMajor * 3u)) & 7ul;\n"
"            blk |= idx3 << ((15u - colMajor) * 3u);\n"
"        }\n"
"    }\n"
"    return rbx_bswap64(blk);\n"
"}\n"
"\n"
"static ulong rbx_encode_etc2_alpha(const thread uchar* pa) {\n"
"    int mn = 255, mx = 0;\n"
"    for (int i = 0; i < 16; ++i) {\n"
"        int a = int(pa[i]);\n"
"        mn = min(mn, a); mx = max(mx, a);\n"
"    }\n"
"    if (mn == mx) {\n"
"        ulong constIdx = 0ul;\n"
"        for (uint i = 0u; i < 16u; ++i) constIdx |= (4ul << (i * 3u));\n"
"        return rbx_pack_eac_block(mn, 1, 13, constIdx);\n"
"    }\n"
"    int bestErr = 0x7FFFFFFF;\n"
"    int bestBase = 0, bestMult = 1, bestTable = 0;\n"
"    ulong bestIdx = 0ul;\n"
"    int vals[8];\n"
"    for (int t = 0; t < 16; ++t) {\n"
"        int lutMin = kEacLut[t][3], lutMax = kEacLut[t][7];\n"
"        int rng = lutMax - lutMin;\n"
"        int mult = clamp((mx - mn + rng / 2) / rng, 1, 15);\n"
"        int baseVal = clamp((mn - lutMin * mult + mx - lutMax * mult) / 2, 0, 255);\n"
"        for (int k = 0; k < 8; ++k) vals[k] = rbx_sat255(baseVal + kEacLut[t][k] * mult);\n"
"        int err = 0;\n"
"        ulong curIdx = 0ul;\n"
"        for (uint i = 0u; i < 16u; ++i) {\n"
"            int a = int(pa[i]);\n"
"            int pe = 0x7FFFFFFF; uint pi = 0u;\n"
"            for (uint k = 0u; k < 8u; ++k) {\n"
"                int d = a - vals[k]; d *= d;\n"
"                if (d < pe) { pe = d; pi = k; }\n"
"            }\n"
"            curIdx |= (ulong(pi) << (i * 3u));\n"
"            err += pe;\n"
"            if (err >= bestErr) break;\n"
"        }\n"
"        if (err < bestErr) {\n"
"            bestErr = err; bestBase = baseVal; bestMult = mult; bestTable = t; bestIdx = curIdx;\n"
"            if (err == 0) break;\n"
"        }\n"
"    }\n"
"    return rbx_pack_eac_block(bestBase, bestMult, bestTable, bestIdx);\n"
"}\n"
"\n"
"static ulong rbx_encode_eac11(const thread int* values, bool isSigned) {\n"
"    int targets[16];\n"
"    int mn = 0x7FFFFFFF, mx = -0x7FFFFFFF;\n"
"    for (int i = 0; i < 16; ++i) {\n"
"        int v = values[i];\n"
"        int t = isSigned\n"
"            ? ((max(v, -127) * 1023 + (v < 0 ? -63 : 63)) / 127)\n"
"            : ((v * 2047 + 127) / 255);\n"
"        targets[i] = t;\n"
"        mn = min(mn, t); mx = max(mx, t);\n"
"    }\n"
"    int off = isSigned ? 0 : 4;\n"
"    int loLim = isSigned ? -1023 : 0;\n"
"    int hiLim = isSigned ? 1023 : 2047;\n"
"    int baseMin = isSigned ? -127 : 0;\n"
"    int baseMax = isSigned ? 127 : 255;\n"
"    int bestErr = 0x7FFFFFFF;\n"
"    int bestBase = 0, bestMult = 1, bestTable = 0;\n"
"    ulong bestIdx = 0ul;\n"
"    int pal[8];\n"
"    for (int t = 0; t < 16; ++t) {\n"
"        int lutMin = kEacLut[t][3], lutMax = kEacLut[t][7];\n"
"        int lutRng = (lutMax - lutMin) * 8;\n"
"        int mult = clamp((mx - mn + lutRng / 2) / lutRng, 1, 15);\n"
"        int center = (mn - lutMin * mult * 8 + mx - lutMax * mult * 8) / 2 - off;\n"
"        int baseVal = clamp(int(round(float(center) * 0.125f)), baseMin, baseMax);\n"
"        for (int k = 0; k < 8; ++k) pal[k] = clamp(baseVal * 8 + off + kEacLut[t][k] * mult * 8, loLim, hiLim);\n"
"        int err = 0;\n"
"        ulong curIdx = 0ul;\n"
"        for (uint i = 0u; i < 16u; ++i) {\n"
"            int tv = targets[i];\n"
"            int pe = 0x7FFFFFFF; uint pi = 0u;\n"
"            for (uint k = 0u; k < 8u; ++k) {\n"
"                int d = tv - pal[k]; d *= d;\n"
"                if (d < pe) { pe = d; pi = k; }\n"
"            }\n"
"            curIdx |= (ulong(pi) << (i * 3u));\n"
"            err += pe;\n"
"            if (err >= bestErr) break;\n"
"        }\n"
"        if (err < bestErr) {\n"
"            bestErr = err; bestBase = baseVal; bestMult = mult; bestTable = t; bestIdx = curIdx;\n"
"            if (err == 0) break;\n"
"        }\n"
"    }\n"
"    if (bestErr != 0) {\n"
"        float sx = 0.0f, sy = 0.0f, sxx = 0.0f, sxy = 0.0f;\n"
"        for (uint i = 0u; i < 16u; ++i) {\n"
"            uint bi = uint((bestIdx >> (i * 3u)) & 7ul);\n"
"            float x = float(kEacLut[bestTable][bi] * 8);\n"
"            float y = float(targets[i] - off);\n"
"            sx += x; sy += y; sxx += x * x; sxy += x * y;\n"
"        }\n"
"        float var = 16.0f * sxx - sx * sx;\n"
"        if (var > 0.0f) {\n"
"            int mult = clamp(int(round((16.0f * sxy - sx * sy) / var)), 1, 15);\n"
"            int baseVal = clamp(int(round((sy - float(mult) * sx) / 128.0f)), baseMin, baseMax);\n"
"            if (mult != bestMult || baseVal != bestBase) {\n"
"                for (int k = 0; k < 8; ++k) pal[k] = clamp(baseVal * 8 + off + kEacLut[bestTable][k] * mult * 8, loLim, hiLim);\n"
"                int err = 0;\n"
"                ulong curIdx = 0ul;\n"
"                for (uint i = 0u; i < 16u && err < bestErr; ++i) {\n"
"                    int tv = targets[i];\n"
"                    int pe = 0x7FFFFFFF; uint pi = 0u;\n"
"                    for (uint k = 0u; k < 8u; ++k) {\n"
"                        int d = tv - pal[k]; d *= d;\n"
"                        if (d < pe) { pe = d; pi = k; }\n"
"                    }\n"
"                    curIdx |= (ulong(pi) << (i * 3u));\n"
"                    err += pe;\n"
"                }\n"
"                if (err < bestErr) {\n"
"                    bestBase = baseVal; bestMult = mult; bestIdx = curIdx;\n"
"                }\n"
"            }\n"
"        }\n"
"    }\n"
"    return rbx_pack_eac_block(bestBase, bestMult, bestTable, bestIdx);\n"
"}\n"
"\n"
"static void rbx_decode_bc1_rgb(\n"
"    ulong blk, bool allowPta, uint validW, uint validH,\n"
"    thread uchar* pr, thread uchar* pg, thread uchar* pb, thread uint& transpMask) {\n"
"    uint c0 = uint(blk & 0xFFFFul);\n"
"    uint c1 = uint((blk >> 16) & 0xFFFFul);\n"
"    uint r0 = ((c0 >> 8) & 0xF8u) | ((c0 >> 13) & 7u);\n"
"    uint g0 = ((c0 >> 3) & 0xFCu) | ((c0 >> 9) & 3u);\n"
"    uint b0 = ((c0 << 3) & 0xF8u) | ((c0 >> 2) & 7u);\n"
"    uint r1 = ((c1 >> 8) & 0xF8u) | ((c1 >> 13) & 7u);\n"
"    uint g1 = ((c1 >> 3) & 0xFCu) | ((c1 >> 9) & 3u);\n"
"    uint b1 = ((c1 << 3) & 0xF8u) | ((c1 >> 2) & 7u);\n"
"    bool fourCol = !allowPta || (c0 > c1);\n"
"    uint palR[4], palG[4], palB[4];\n"
"    palR[0] = r0; palG[0] = g0; palB[0] = b0;\n"
"    palR[1] = r1; palG[1] = g1; palB[1] = b1;\n"
"    if (fourCol) {\n"
"        palR[2] = (2u * r0 + r1 + 1u) / 3u; palG[2] = (2u * g0 + g1 + 1u) / 3u; palB[2] = (2u * b0 + b1 + 1u) / 3u;\n"
"        palR[3] = (r0 + 2u * r1 + 1u) / 3u; palG[3] = (g0 + 2u * g1 + 1u) / 3u; palB[3] = (b0 + 2u * b1 + 1u) / 3u;\n"
"    } else {\n"
"        palR[2] = (r0 + r1) >> 1; palG[2] = (g0 + g1) >> 1; palB[2] = (b0 + b1) >> 1;\n"
"        palR[3] = 0u; palG[3] = 0u; palB[3] = 0u;\n"
"    }\n"
"    uint idxWord = uint(blk >> 32);\n"
"    transpMask = 0u;\n"
"    for (uint ty = 0u; ty < 4u; ++ty) {\n"
"        uint sy = min(ty, validH - 1u);\n"
"        for (uint tx = 0u; tx < 4u; ++tx) {\n"
"            uint sx = min(tx, validW - 1u);\n"
"            uint ci = (idxWord >> ((sy * 4u + sx) * 2u)) & 3u;\n"
"            uint t = ty * 4u + tx;\n"
"            pr[t] = uchar(palR[ci]);\n"
"            pg[t] = uchar(palG[ci]);\n"
"            pb[t] = uchar(palB[ci]);\n"
"            if (!fourCol && ci == 3u) transpMask |= (1u << t);\n"
"        }\n"
"    }\n"
"}\n"
"\n"
"static void rbx_decode_bc4_chan(ulong blk, bool isSigned, uint validW, uint validH, thread int* outVals) {\n"
"    int v0 = isSigned ? int(char(blk & 0xFFul)) : int(blk & 0xFFul);\n"
"    int v1 = isSigned ? int(char((blk >> 8) & 0xFFul)) : int((blk >> 8) & 0xFFul);\n"
"    int pal[8];\n"
"    pal[0] = v0; pal[1] = v1;\n"
"    if (v0 > v1) {\n"
"        for (int k = 1; k < 7; ++k) pal[k + 1] = ((7 - k) * v0 + k * v1) / 7;\n"
"    } else {\n"
"        for (int k = 1; k < 5; ++k) pal[k + 1] = ((5 - k) * v0 + k * v1) / 5;\n"
"        pal[6] = isSigned ? -128 : 0;\n"
"        pal[7] = isSigned ? 127 : 255;\n"
"    }\n"
"    ulong idxBits = blk >> 16;\n"
"    for (uint ty = 0u; ty < 4u; ++ty) {\n"
"        uint sy = min(ty, validH - 1u);\n"
"        for (uint tx = 0u; tx < 4u; ++tx) {\n"
"            uint sx = min(tx, validW - 1u);\n"
"            uint ci = uint((idxBits >> ((sy * 4u + sx) * 3u)) & 7ul);\n"
"            outVals[ty * 4u + tx] = pal[ci];\n"
"        }\n"
"    }\n"
"}\n"
"\n"
"kernel void rbx_bc1_to_etc2a1_comp(\n"
"    const device uint* src [[buffer(0)]],\n"
"    device uint* dst [[buffer(1)]],\n"
"    constant BcTranscodeUniforms& u [[buffer(2)]],\n"
"    uint3 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x >= u.blocksX || gid.y >= u.blocksY || gid.z >= u.depth) return;\n"
"    uint srcOff = gid.z * u.srcSliceBytes + gid.y * u.srcRowBytes + gid.x * 8u;\n"
"    uint dstOff = gid.z * u.dstSliceBytes + gid.y * u.dstRowBytes + gid.x * 8u;\n"
"    uint validW = min(4u, u.regionWidth - gid.x * 4u);\n"
"    uint validH = min(4u, u.regionHeight - gid.y * 4u);\n"
"    uchar pr[16], pg[16], pb[16];\n"
"    uint transpMask = 0u;\n"
"    rbx_decode_bc1_rgb(rbx_load_u64(src, srcOff), true, validW, validH, pr, pg, pb, transpMask);\n"
"    ulong outBlk = (transpMask != 0u)\n"
"        ? rbx_encode_etc2_pta(pr, pg, pb, transpMask)\n"
"        : rbx_encode_etc2_rgb(pr, pg, pb, false);\n"
"    rbx_store_u64(dst, dstOff, outBlk);\n"
"}\n"
"\n"
"kernel void rbx_bc2_to_eac_rgba8_comp(\n"
"    const device uint* src [[buffer(0)]],\n"
"    device uint* dst [[buffer(1)]],\n"
"    constant BcTranscodeUniforms& u [[buffer(2)]],\n"
"    uint3 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x >= u.blocksX || gid.y >= u.blocksY || gid.z >= u.depth) return;\n"
"    uint srcOff = gid.z * u.srcSliceBytes + gid.y * u.srcRowBytes + gid.x * 16u;\n"
"    uint dstOff = gid.z * u.dstSliceBytes + gid.y * u.dstRowBytes + gid.x * 16u;\n"
"    uint validW = min(4u, u.regionWidth - gid.x * 4u);\n"
"    uint validH = min(4u, u.regionHeight - gid.y * 4u);\n"
"    ulong alphaBlk = rbx_load_u64(src, srcOff);\n"
"    ulong colorBlk = rbx_load_u64(src, srcOff + 8u);\n"
"    uchar pr[16], pg[16], pb[16], pa[16];\n"
"    for (uint ty = 0u; ty < 4u; ++ty) {\n"
"        uint sy = min(ty, validH - 1u);\n"
"        for (uint tx = 0u; tx < 4u; ++tx) {\n"
"            uint sx = min(tx, validW - 1u);\n"
"            uint a4 = uint((alphaBlk >> ((sy * 4u + sx) * 4u)) & 0xFul);\n"
"            pa[ty * 4u + tx] = uchar((a4 << 4) | a4);\n"
"        }\n"
"    }\n"
"    uint dummyMask = 0u;\n"
"    rbx_decode_bc1_rgb(colorBlk, false, validW, validH, pr, pg, pb, dummyMask);\n"
"    rbx_store_u64(dst, dstOff, rbx_encode_etc2_alpha(pa));\n"
"    rbx_store_u64(dst, dstOff + 8u, rbx_encode_etc2_rgb(pr, pg, pb, true));\n"
"}\n"
"\n"
"kernel void rbx_bc3_to_eac_rgba8_comp(\n"
"    const device uint* src [[buffer(0)]],\n"
"    device uint* dst [[buffer(1)]],\n"
"    constant BcTranscodeUniforms& u [[buffer(2)]],\n"
"    uint3 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x >= u.blocksX || gid.y >= u.blocksY || gid.z >= u.depth) return;\n"
"    uint srcOff = gid.z * u.srcSliceBytes + gid.y * u.srcRowBytes + gid.x * 16u;\n"
"    uint dstOff = gid.z * u.dstSliceBytes + gid.y * u.dstRowBytes + gid.x * 16u;\n"
"    uint validW = min(4u, u.regionWidth - gid.x * 4u);\n"
"    uint validH = min(4u, u.regionHeight - gid.y * 4u);\n"
"    ulong alphaBlk = rbx_load_u64(src, srcOff);\n"
"    ulong colorBlk = rbx_load_u64(src, srcOff + 8u);\n"
"    int av[16];\n"
"    rbx_decode_bc4_chan(alphaBlk, false, validW, validH, av);\n"
"    uchar pr[16], pg[16], pb[16], pa[16];\n"
"    for (uint i = 0u; i < 16u; ++i) pa[i] = uchar(av[i]);\n"
"    uint dummyMask = 0u;\n"
"    rbx_decode_bc1_rgb(colorBlk, false, validW, validH, pr, pg, pb, dummyMask);\n"
"    rbx_store_u64(dst, dstOff, rbx_encode_etc2_alpha(pa));\n"
"    rbx_store_u64(dst, dstOff + 8u, rbx_encode_etc2_rgb(pr, pg, pb, true));\n"
"}\n"
"\n"
"kernel void rbx_bc4_to_eac_r11_comp(\n"
"    const device uint* src [[buffer(0)]],\n"
"    device uint* dst [[buffer(1)]],\n"
"    constant BcTranscodeUniforms& u [[buffer(2)]],\n"
"    uint3 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x >= u.blocksX || gid.y >= u.blocksY || gid.z >= u.depth) return;\n"
"    uint srcOff = gid.z * u.srcSliceBytes + gid.y * u.srcRowBytes + gid.x * 8u;\n"
"    uint dstOff = gid.z * u.dstSliceBytes + gid.y * u.dstRowBytes + gid.x * 8u;\n"
"    uint validW = min(4u, u.regionWidth - gid.x * 4u);\n"
"    uint validH = min(4u, u.regionHeight - gid.y * 4u);\n"
"    bool isSigned = (u.flags & 1u) != 0u;\n"
"    int vals[16];\n"
"    rbx_decode_bc4_chan(rbx_load_u64(src, srcOff), isSigned, validW, validH, vals);\n"
"    rbx_store_u64(dst, dstOff, rbx_encode_eac11(vals, isSigned));\n"
"}\n"
"\n"
"kernel void rbx_bc5_to_eac_rg11_comp(\n"
"    const device uint* src [[buffer(0)]],\n"
"    device uint* dst [[buffer(1)]],\n"
"    constant BcTranscodeUniforms& u [[buffer(2)]],\n"
"    uint3 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x >= u.blocksX || gid.y >= u.blocksY || gid.z >= u.depth) return;\n"
"    uint srcOff = gid.z * u.srcSliceBytes + gid.y * u.srcRowBytes + gid.x * 16u;\n"
"    uint dstOff = gid.z * u.dstSliceBytes + gid.y * u.dstRowBytes + gid.x * 16u;\n"
"    uint validW = min(4u, u.regionWidth - gid.x * 4u);\n"
"    uint validH = min(4u, u.regionHeight - gid.y * 4u);\n"
"    bool isSigned = (u.flags & 1u) != 0u;\n"
"    int rv[16], gv[16];\n"
"    rbx_decode_bc4_chan(rbx_load_u64(src, srcOff), isSigned, validW, validH, rv);\n"
"    rbx_decode_bc4_chan(rbx_load_u64(src, srcOff + 8u), isSigned, validW, validH, gv);\n"
"    rbx_store_u64(dst, dstOff, rbx_encode_eac11(rv, isSigned));\n"
"    rbx_store_u64(dst, dstOff + 8u, rbx_encode_eac11(gv, isSigned));\n"
"}\n"
"\n"
"static inline uint rbx_bc_read_bits(ulong lo, ulong hi, thread uint& pos, uint count) {\n"
"    if (count == 0u) return 0u;\n"
"    uint p = pos;\n"
"    pos += count;\n"
"    uint mask = (1u << count) - 1u;\n"
"    if (p + count <= 64u) {\n"
"        return uint(lo >> p) & mask;\n"
"    } else if (p >= 64u) {\n"
"        return uint(hi >> (p - 64u)) & mask;\n"
"    } else {\n"
"        uint loBits = 64u - p;\n"
"        return (uint(lo >> p) | (uint(hi) << loBits)) & mask;\n"
"    }\n"
"}\n"
"\n"
"static inline int rbx_sext(int v, int bits) {\n"
"    int sh = 32 - bits;\n"
"    return (v << sh) >> sh;\n"
"}\n"
"\n"
"static inline int rbx_bitrev6(int v) {\n"
"    v = ((v >> 1) & 0x55) | ((v << 1) & 0xAA);\n"
"    v = ((v >> 2) & 0x33) | ((v << 2) & 0xCC);\n"
"    v = ((v >> 4) & 0x0F) | ((v << 4) & 0xF0);\n"
"    return v >> 2;\n"
"}\n"
"\n"
"static inline int rbx_bc6_unq(int v, int bits, bool isSigned) {\n"
"    if (isSigned) {\n"
"        if (bits >= 16) return v;\n"
"        bool neg = v < 0;\n"
"        if (neg) v = -v;\n"
"        if (v == 0) return 0;\n"
"        else if (v >= ((1 << (bits - 1)) - 1)) v = 0x7FFF;\n"
"        else v = ((v << 15) + 0x4000) >> (bits - 1);\n"
"        return neg ? -v : v;\n"
"    } else {\n"
"        if (bits >= 15 || v == 0) return v;\n"
"        else if (v == ((1 << bits) - 1)) return 0xFFFF;\n"
"        else return ((v << 16) + 0x8000) >> bits;\n"
"    }\n"
"}\n"
"\n"
"static inline ushort rbx_bc6_finish(int v, bool isSigned) {\n"
"    if (isSigned) {\n"
"        int s = 0;\n"
"        if (v < 0) { s = 0x8000; v = -v; }\n"
"        int mag = min((v * 31) >> 5, 0x7BFF);\n"
"        return ushort(s | mag);\n"
"    } else {\n"
"        return ushort(min((v * 31) >> 6, 0x7BFF));\n"
"    }\n"
"}\n"
"\n"
"static inline uint rbx_fp16_to_uf11(uint h) {\n"
"    return min((h + 8u) >> 4, 0x7BFu);\n"
"}\n"
"\n"
"static inline uint rbx_fp16_to_uf10(uint h) {\n"
"    return min((h + 16u) >> 5, 0x3DFu);\n"
"}\n"
"\n"
"kernel void rbx_bc6h_to_hdr_comp(\n"
"    const device uint* src [[buffer(0)]],\n"
"    device uint* dst [[buffer(1)]],\n"
"    constant BcTranscodeUniforms& u [[buffer(2)]],\n"
"    uint3 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x >= u.blocksX || gid.y >= u.blocksY || gid.z >= u.depth) return;\n"
"    uint srcOff = gid.z * u.srcSliceBytes + gid.y * u.srcRowBytes + gid.x * 16u;\n"
"    ulong lo = rbx_load_u64(src, srcOff);\n"
"    ulong hi = rbx_load_u64(src, srcOff + 8u);\n"
"    bool isSigned = (u.flags & 1u) != 0u;\n"
"    uint mode = uint(lo & 3ul);\n"
"    if ((mode & 2u) != 0u) mode = uint(lo & 0x1Ful);\n"
"    int er[4] = { 0, 0, 0, 0 }, eg[4] = { 0, 0, 0, 0 }, eb[4] = { 0, 0, 0, 0 };\n"
"    int subsets = 0;\n"
"    int epBits = 0;\n"
"    bool transformed = true;\n"
"    if (mode == 0u) {\n"
"        epBits = 10; subsets = 2;\n"
"        er[0] = int(lo >> 5) & 0x3FF; eg[0] = int(lo >> 15) & 0x3FF; eb[0] = int(lo >> 25) & 0x3FF;\n"
"        er[1] = rbx_sext(int(lo >> 35), 5); eg[1] = rbx_sext(int(lo >> 45), 5); eb[1] = rbx_sext(int(lo >> 55), 5);\n"
"        er[2] = rbx_sext(int(hi >> 1), 5);\n"
"        eg[2] = rbx_sext(int(((lo << 2) & 0x10ul) | ((lo >> 41) & 0xFul)), 5);\n"
"        eb[2] = rbx_sext(int(((lo << 1) & 0x10ul) | ((hi << 3) & 0x08ul) | (lo >> 61)), 5);\n"
"        er[3] = rbx_sext(int(hi >> 7), 5);\n"
"        eg[3] = rbx_sext(int(((lo >> 36) & 0x10ul) | ((lo >> 51) & 0xFul)), 5);\n"
"        eb[3] = rbx_sext(int((lo & 0x10ul) | ((hi >> 9) & 0x08ul) | ((hi >> 4) & 0x04ul) | ((lo >> 59) & 0x02ul) | ((lo >> 50) & 0x01ul)), 5);\n"
"    } else if (mode == 1u) {\n"
"        epBits = 7; subsets = 2;\n"
"        er[0] = int(lo >> 5) & 0x7F; eg[0] = int(lo >> 15) & 0x7F; eb[0] = int(lo >> 25) & 0x7F;\n"
"        er[1] = rbx_sext(int(lo >> 35), 6); eg[1] = rbx_sext(int(lo >> 45), 6); eb[1] = rbx_sext(int(lo >> 55), 6);\n"
"        er[2] = rbx_sext(int(hi >> 1), 6);\n"
"        eg[2] = rbx_sext(int(((lo << 3) & 0x20ul) | ((lo >> 20) & 0x10ul) | ((lo >> 41) & 0x0Ful)), 6);\n"
"        eb[2] = rbx_sext(int(((lo >> 17) & 0x20ul) | ((lo >> 10) & 0x10ul) | ((hi << 3) & 0x08ul) | (lo >> 61)), 6);\n"
"        er[3] = rbx_sext(int(hi >> 7), 6);\n"
"        eg[3] = rbx_sext(int(((lo << 1) & 0x30ul) | ((lo >> 51) & 0xFul)), 6);\n"
"        eb[3] = rbx_sext(int(((lo >> 28) & 0x20ul) | ((lo >> 30) & 0x10ul) | ((lo >> 29) & 0x08ul) | ((lo >> 21) & 0x04ul) | ((lo >> 12) & 0x03ul)), 6);\n"
"    } else if (mode == 2u) {\n"
"        epBits = 11; subsets = 2;\n"
"        er[0] = int(((lo >> 30) & 0x400ul) | ((lo >> 5) & 0x3FFul));\n"
"        eg[0] = int(((lo >> 39) & 0x400ul) | ((lo >> 15) & 0x3FFul));\n"
"        eb[0] = int(((lo >> 49) & 0x400ul) | ((lo >> 25) & 0x3FFul));\n"
"        er[1] = rbx_sext(int(lo >> 35), 5); eg[1] = rbx_sext(int(lo >> 45), 4); eb[1] = rbx_sext(int(lo >> 55), 4);\n"
"        er[2] = rbx_sext(int(hi >> 1), 5); eg[2] = rbx_sext(int(lo >> 41), 4);\n"
"        eb[2] = rbx_sext(int(((hi << 3) & 8ul) | (lo >> 61)), 4);\n"
"        er[3] = rbx_sext(int(hi >> 7), 5); eg[3] = rbx_sext(int(lo >> 51), 4);\n"
"        eb[3] = rbx_sext(int(((hi >> 9) & 8ul) | ((hi >> 4) & 4ul) | ((lo >> 59) & 2ul) | ((lo >> 50) & 1ul)), 4);\n"
"    } else if (mode == 3u) {\n"
"        epBits = 10; subsets = 1; transformed = false;\n"
"        er[0] = int(lo >> 5) & 0x3FF; eg[0] = int(lo >> 15) & 0x3FF; eb[0] = int(lo >> 25) & 0x3FF;\n"
"        er[1] = int(lo >> 35) & 0x3FF; eg[1] = int(lo >> 45) & 0x3FF;\n"
"        eb[1] = int(((hi << 9) & 0x200ul) | (lo >> 55));\n"
"    } else if (mode == 6u) {\n"
"        epBits = 11; subsets = 2;\n"
"        er[0] = int(((lo >> 29) & 0x400ul) | ((lo >> 5) & 0x3FFul));\n"
"        eg[0] = int(((lo >> 40) & 0x400ul) | ((lo >> 15) & 0x3FFul));\n"
"        eb[0] = int(((lo >> 49) & 0x400ul) | ((lo >> 25) & 0x3FFul));\n"
"        er[1] = rbx_sext(int(lo >> 35), 4); eg[1] = rbx_sext(int(lo >> 45), 5); eb[1] = rbx_sext(int(lo >> 55), 4);\n"
"        er[2] = rbx_sext(int(hi >> 1), 4);\n"
"        eg[2] = rbx_sext(int(((hi >> 7) & 0x10ul) | ((lo >> 41) & 0x0Ful)), 5);\n"
"        eb[2] = rbx_sext(int(((hi << 3) & 0x08ul) | (lo >> 61)), 4);\n"
"        er[3] = rbx_sext(int(hi >> 7), 4);\n"
"        eg[3] = rbx_sext(int(((lo >> 36) & 0x10ul) | ((lo >> 51) & 0x0Ful)), 5);\n"
"        eb[3] = rbx_sext(int(((hi >> 9) & 8ul) | ((hi >> 4) & 4ul) | ((lo >> 59) & 2ul) | ((hi >> 5) & 1ul)), 4);\n"
"    } else if (mode == 7u) {\n"
"        epBits = 11; subsets = 1;\n"
"        er[0] = int(((lo >> 34) & 0x400ul) | ((lo >> 5) & 0x3FFul));\n"
"        eg[0] = int(((lo >> 44) & 0x400ul) | ((lo >> 15) & 0x3FFul));\n"
"        eb[0] = int(((hi << 10) & 0x400ul) | ((lo >> 25) & 0x3FFul));\n"
"        er[1] = rbx_sext(int(lo >> 35), 9); eg[1] = rbx_sext(int(lo >> 45), 9); eb[1] = rbx_sext(int(lo >> 55), 9);\n"
"    } else if (mode == 10u) {\n"
"        epBits = 11; subsets = 2;\n"
"        er[0] = int(((lo >> 29) & 0x400ul) | ((lo >> 5) & 0x3FFul));\n"
"        eg[0] = int(((lo >> 39) & 0x400ul) | ((lo >> 15) & 0x3FFul));\n"
"        eb[0] = int(((lo >> 50) & 0x400ul) | ((lo >> 25) & 0x3FFul));\n"
"        er[1] = rbx_sext(int(lo >> 35), 4); eg[1] = rbx_sext(int(lo >> 45), 4); eb[1] = rbx_sext(int(lo >> 55), 5);\n"
"        er[2] = rbx_sext(int(hi >> 1), 4); eg[2] = rbx_sext(int(lo >> 41), 4);\n"
"        eb[2] = rbx_sext(int(((lo >> 36) & 0x10ul) | ((hi << 3) & 8ul) | (lo >> 61)), 5);\n"
"        er[3] = rbx_sext(int(hi >> 7), 4); eg[3] = rbx_sext(int(lo >> 51), 4);\n"
"        eb[3] = rbx_sext(int(((hi >> 7) & 0x10ul) | ((hi >> 9) & 0x08ul) | ((hi >> 4) & 0x06ul) | ((lo >> 50) & 0x01ul)), 5);\n"
"    } else if (mode == 11u) {\n"
"        epBits = 12; subsets = 1;\n"
"        er[0] = int(((lo >> 32) & 0x800ul) | ((lo >> 34) & 0x400ul) | ((lo >> 5) & 0x3FFul));\n"
"        eg[0] = int(((lo >> 42) & 0x800ul) | ((lo >> 44) & 0x400ul) | ((lo >> 15) & 0x3FFul));\n"
"        eb[0] = int(((lo >> 52) & 0x800ul) | ((hi << 10) & 0x400ul) | ((lo >> 25) & 0x3FFul));\n"
"        er[1] = rbx_sext(int(lo >> 35), 8); eg[1] = rbx_sext(int(lo >> 45), 8); eb[1] = rbx_sext(int(lo >> 55), 8);\n"
"    } else if (mode == 14u) {\n"
"        epBits = 9; subsets = 2;\n"
"        er[0] = int(lo >> 5) & 0x1FF; eg[0] = int(lo >> 15) & 0x1FF; eb[0] = int(lo >> 25) & 0x1FF;\n"
"        er[1] = rbx_sext(int(lo >> 35), 5); eg[1] = rbx_sext(int(lo >> 45), 5); eb[1] = rbx_sext(int(lo >> 55), 5);\n"
"        er[2] = rbx_sext(int(hi >> 1), 5);\n"
"        eg[2] = rbx_sext(int(((lo >> 20) & 0x10ul) | ((lo >> 41) & 0xFul)), 5);\n"
"        eb[2] = rbx_sext(int(((lo >> 10) & 0x10ul) | ((hi << 3) & 8ul) | (lo >> 61)), 5);\n"
"        er[3] = rbx_sext(int(hi >> 7), 5);\n"
"        eg[3] = rbx_sext(int(((lo >> 36) & 0x10ul) | ((lo >> 51) & 0xFul)), 5);\n"
"        eb[3] = rbx_sext(int(((lo >> 30) & 0x10ul) | ((hi >> 9) & 0x08ul) | ((hi >> 4) & 0x04ul) | ((lo >> 59) & 0x02ul) | ((lo >> 50) & 0x01ul)), 5);\n"
"    } else if (mode == 15u) {\n"
"        epBits = 16; subsets = 1;\n"
"        er[0] = (rbx_bitrev6(int(lo >> 39) & 0x3F) << 10) | (int(lo >> 5) & 0x3FF);\n"
"        eg[0] = (rbx_bitrev6(int(lo >> 49) & 0x3F) << 10) | (int(lo >> 15) & 0x3FF);\n"
"        eb[0] = ((rbx_bitrev6(int(lo >> 59)) | int(hi & 1ul)) << 10) | (int(lo >> 25) & 0x3FF);\n"
"        er[1] = rbx_sext(int(lo >> 35), 4); eg[1] = rbx_sext(int(lo >> 45), 4); eb[1] = rbx_sext(int(lo >> 55), 4);\n"
"    } else if (mode == 18u) {\n"
"        epBits = 8; subsets = 2;\n"
"        er[0] = int(lo >> 5) & 0xFF; eg[0] = int(lo >> 15) & 0xFF; eb[0] = int(lo >> 25) & 0xFF;\n"
"        er[1] = rbx_sext(int(lo >> 35), 6); eg[1] = rbx_sext(int(lo >> 45), 5); eb[1] = rbx_sext(int(lo >> 55), 5);\n"
"        er[2] = rbx_sext(int(hi >> 1), 6);\n"
"        eg[2] = rbx_sext(int(((lo >> 20) & 0x10ul) | ((lo >> 41) & 0xFul)), 5);\n"
"        eb[2] = rbx_sext(int(((lo >> 10) & 0x10ul) | ((hi << 3) & 8ul) | (lo >> 61)), 5);\n"
"        er[3] = rbx_sext(int(hi >> 7), 6);\n"
"        eg[3] = rbx_sext(int(((lo >> 9) & 0x10ul) | ((lo >> 51) & 0xFul)), 5);\n"
"        eb[3] = rbx_sext(int(((lo >> 30) & 0x18ul) | ((lo >> 21) & 0x04ul) | ((lo >> 59) & 0x02ul) | ((lo >> 50) & 0x01ul)), 5);\n"
"    } else if (mode == 22u) {\n"
"        epBits = 8; subsets = 2;\n"
"        er[0] = int(lo >> 5) & 0xFF; eg[0] = int(lo >> 15) & 0xFF; eb[0] = int(lo >> 25) & 0xFF;\n"
"        er[1] = rbx_sext(int(lo >> 35), 5); eg[1] = rbx_sext(int(lo >> 45), 6); eb[1] = rbx_sext(int(lo >> 55), 5);\n"
"        er[2] = rbx_sext(int(hi >> 1), 5);\n"
"        eg[2] = rbx_sext(int(((lo >> 18) & 0x20ul) | ((lo >> 20) & 0x10ul) | ((lo >> 41) & 0xFul)), 6);\n"
"        eb[2] = rbx_sext(int(((lo >> 10) & 0x10ul) | ((hi << 3) & 0x08ul) | (lo >> 61)), 5);\n"
"        er[3] = rbx_sext(int(hi >> 7), 5);\n"
"        eg[3] = rbx_sext(int(((lo >> 28) & 0x20ul) | ((lo >> 36) & 0x10ul) | ((lo >> 51) & 0x0Ful)), 6);\n"
"        eb[3] = rbx_sext(int(((lo >> 30) & 0x10ul) | ((hi >> 9) & 0x08ul) | ((hi >> 4) & 0x04ul) | ((lo >> 59) & 0x02ul) | ((lo >> 13) & 0x01ul)), 5);\n"
"    } else if (mode == 26u) {\n"
"        epBits = 8; subsets = 2;\n"
"        er[0] = int(lo >> 5) & 0xFF; eg[0] = int(lo >> 15) & 0xFF; eb[0] = int(lo >> 25) & 0xFF;\n"
"        er[1] = rbx_sext(int(lo >> 35), 5); eg[1] = rbx_sext(int(lo >> 45), 5); eb[1] = rbx_sext(int(lo >> 55), 6);\n"
"        er[2] = rbx_sext(int(hi >> 1), 5);\n"
"        eg[2] = rbx_sext(int(((lo >> 20) & 0x10ul) | ((lo >> 41) & 0xFul)), 5);\n"
"        eb[2] = rbx_sext(int(((lo >> 18) & 0x20ul) | ((lo >> 10) & 0x10ul) | ((hi << 3) & 0x08ul) | (lo >> 61)), 6);\n"
"        er[3] = rbx_sext(int(hi >> 7), 5);\n"
"        eg[3] = rbx_sext(int(((lo >> 36) & 0x10ul) | ((lo >> 51) & 0xFul)), 5);\n"
"        eb[3] = rbx_sext(int(((lo >> 28) & 0x20ul) | ((lo >> 30) & 0x10ul) | ((hi >> 9) & 0x08ul) | ((hi >> 4) & 0x04ul) | ((lo >> 12) & 0x02ul) | ((lo >> 50) & 0x01ul)), 6);\n"
"    } else if (mode == 30u) {\n"
"        epBits = 6; subsets = 2; transformed = false;\n"
"        er[0] = int(lo >> 5) & 0x3F; eg[0] = int(lo >> 15) & 0x3F; eb[0] = int(lo >> 25) & 0x3F;\n"
"        er[1] = int(lo >> 35) & 0x3F; eg[1] = int(lo >> 45) & 0x3F; eb[1] = int(lo >> 55) & 0x3F;\n"
"        er[2] = int(hi >> 1) & 0x3F;\n"
"        eg[2] = int(((lo >> 16) & 0x20ul) | ((lo >> 20) & 0x10ul) | ((lo >> 41) & 0xFul));\n"
"        eb[2] = int(((lo >> 17) & 0x20ul) | ((lo >> 10) & 0x10ul) | ((hi << 3) & 0x08ul) | (lo >> 61));\n"
"        er[3] = int(hi >> 7) & 0x3F;\n"
"        eg[3] = int(((lo >> 26) & 0x20ul) | ((lo >> 7) & 0x10ul) | ((lo >> 51) & 0xFul));\n"
"        eb[3] = int(((lo >> 28) & 0x20ul) | ((lo >> 30) & 0x10ul) | ((lo >> 29) & 0x08ul) | ((lo >> 21) & 0x04ul) | ((lo >> 12) & 0x03ul));\n"
"    }\n"
"    uint baseX = gid.x * 4u, baseY = gid.y * 4u;\n"
"    uint validW = min(4u, u.regionWidth - baseX);\n"
"    uint validH = min(4u, u.regionHeight - baseY);\n"
"    if (subsets == 0) {\n"
"        for (uint ty = 0u; ty < validH; ++ty) {\n"
"            uint rowBase = gid.z * u.dstSliceBytes + (baseY + ty) * u.dstRowBytes;\n"
"            for (uint tx = 0u; tx < validW; ++tx) {\n"
"                if (isSigned) {\n"
"                    uint wi = (rowBase + (baseX + tx) * 8u) >> 2;\n"
"                    dst[wi] = 0u; dst[wi + 1u] = 0x3C000000u;\n"
"                } else {\n"
"                    uint wi = (rowBase + (baseX + tx) * 4u) >> 2;\n"
"                    dst[wi] = 0u;\n"
"                }\n"
"            }\n"
"        }\n"
"        return;\n"
"    }\n"
"    int epCount = subsets * 2;\n"
"    int epMask = (1 << epBits) - 1;\n"
"    if (isSigned) {\n"
"        er[0] = rbx_sext(er[0], epBits);\n"
"        eg[0] = rbx_sext(eg[0], epBits);\n"
"        eb[0] = rbx_sext(eb[0], epBits);\n"
"    }\n"
"    for (int i = 1; i < epCount; ++i) {\n"
"        if (transformed) {\n"
"            er[i] = (er[0] + er[i]) & epMask;\n"
"            eg[i] = (eg[0] + eg[i]) & epMask;\n"
"            eb[i] = (eb[0] + eb[i]) & epMask;\n"
"        }\n"
"        if (isSigned) {\n"
"            er[i] = rbx_sext(er[i], epBits);\n"
"            eg[i] = rbx_sext(eg[i], epBits);\n"
"            eb[i] = rbx_sext(eb[i], epBits);\n"
"        }\n"
"    }\n"
"    for (int i = 0; i < epCount; ++i) {\n"
"        er[i] = rbx_bc6_unq(er[i], epBits, isSigned);\n"
"        eg[i] = rbx_bc6_unq(eg[i], epBits, isSigned);\n"
"        eb[i] = rbx_bc6_unq(eb[i], epBits, isSigned);\n"
"    }\n"
"    uint part = (subsets > 1) ? (uint(hi >> 13) & 0x1Fu) : 0u;\n"
"    uint anchor1 = (subsets > 1) ? uint(kAnchor2[part]) : 0u;\n"
"    uint bitPos = (subsets > 1) ? 82u : 65u;\n"
"    uint idxBits = (subsets > 1) ? 3u : 4u;\n"
"    for (uint ty = 0u; ty < 4u; ++ty) {\n"
"        uint rowBase = gid.z * u.dstSliceBytes + (baseY + ty) * u.dstRowBytes;\n"
"        for (uint tx = 0u; tx < 4u; ++tx) {\n"
"            uint ti = ty * 4u + tx;\n"
"            bool isAnchor = (ti == 0u) || (subsets > 1 && ti == anchor1);\n"
"            uint idx = rbx_bc_read_bits(lo, hi, bitPos, isAnchor ? (idxBits - 1u) : idxBits);\n"
"            if (tx >= validW || ty >= validH) continue;\n"
"            uint sub = (subsets > 1) ? ((uint(kPart2[part]) >> ti) & 1u) : 0u;\n"
"            int w = (subsets > 1) ? int(kBc67Weight3[idx]) : int(kBc67Weight4[idx]);\n"
"            int iw = 64 - w;\n"
"            uint e0 = sub * 2u, e1 = e0 + 1u;\n"
"            int r = (er[e0] * iw + er[e1] * w + 32) >> 6;\n"
"            int g = (eg[e0] * iw + eg[e1] * w + 32) >> 6;\n"
"            int b = (eb[e0] * iw + eb[e1] * w + 32) >> 6;\n"
"            ushort r16 = rbx_bc6_finish(r, isSigned);\n"
"            ushort g16 = rbx_bc6_finish(g, isSigned);\n"
"            ushort b16 = rbx_bc6_finish(b, isSigned);\n"
"            if (isSigned) {\n"
"                uint wi = (rowBase + (baseX + tx) * 8u) >> 2;\n"
"                dst[wi] = uint(r16) | (uint(g16) << 16);\n"
"                dst[wi + 1u] = uint(b16) | 0x3C000000u;\n"
"            } else {\n"
"                uint wi = (rowBase + (baseX + tx) * 4u) >> 2;\n"
"                dst[wi] = rbx_fp16_to_uf11(uint(r16)) |\n"
"                          (rbx_fp16_to_uf11(uint(g16)) << 11) |\n"
"                          (rbx_fp16_to_uf10(uint(b16)) << 22);\n"
"            }\n"
"        }\n"
"    }\n"
"}\n"
"\n"
"static inline int rbx_bc7_unq(int comp, int bits, int pBit) {\n"
"    int sh = 8 - bits;\n"
"    int v = comp << sh;\n"
"    if (pBit >= 0 && sh > 0) {\n"
"        v |= pBit << (sh - 1);\n"
"        v |= v >> (bits + 1);\n"
"    } else {\n"
"        v |= v >> bits;\n"
"    }\n"
"    return v & 0xFF;\n"
"}\n"
"\n"
"static inline int rbx_bc7_weight(uint bits, uint idx) {\n"
"    if (bits == 2u) return int(kBc67Weight2[idx & 3u]);\n"
"    if (bits == 3u) return int(kBc67Weight3[idx & 7u]);\n"
"    return int(kBc67Weight4[idx & 15u]);\n"
"}\n"
"\n"
"kernel void rbx_bc7_to_eac_rgba8_comp(\n"
"    const device uint* src [[buffer(0)]],\n"
"    device uint* dst [[buffer(1)]],\n"
"    constant BcTranscodeUniforms& u [[buffer(2)]],\n"
"    uint3 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x >= u.blocksX || gid.y >= u.blocksY || gid.z >= u.depth) return;\n"
"    uint srcOff = gid.z * u.srcSliceBytes + gid.y * u.srcRowBytes + gid.x * 16u;\n"
"    uint dstOff = gid.z * u.dstSliceBytes + gid.y * u.dstRowBytes + gid.x * 16u;\n"
"    ulong lo = rbx_load_u64(src, srcOff);\n"
"    ulong hi = rbx_load_u64(src, srcOff + 8u);\n"
"    uint validW = min(4u, u.regionWidth - gid.x * 4u);\n"
"    uint validH = min(4u, u.regionHeight - gid.y * 4u);\n"
"    uint b0 = uint(lo & 0xFFul);\n"
"    uint mode = 8u;\n"
"    for (uint m = 0u; m < 8u; ++m) {\n"
"        if (((b0 >> m) & 1u) != 0u) { mode = m; break; }\n"
"    }\n"
"    uchar pr[16], pg[16], pb[16], pa[16];\n"
"    if (mode >= 8u) {\n"
"        for (uint i = 0u; i < 16u; ++i) { pr[i] = 0; pg[i] = 0; pb[i] = 0; pa[i] = 0; }\n"
"    } else {\n"
"        constant Bc7ModeInfo& mi = kBc7Modes[mode];\n"
"        uint pos = mode + 1u;\n"
"        uint part = rbx_bc_read_bits(lo, hi, pos, uint(mi.partBits));\n"
"        uint rot = rbx_bc_read_bits(lo, hi, pos, uint(mi.rotBits));\n"
"        uint idxMode = rbx_bc_read_bits(lo, hi, pos, uint(mi.idxModeBits));\n"
"        uint epCount = uint(mi.subsets) * 2u;\n"
"        uchar er[6] = { 0, 0, 0, 0, 0, 0 };\n"
"        uchar eg[6] = { 0, 0, 0, 0, 0, 0 };\n"
"        uchar eb[6] = { 0, 0, 0, 0, 0, 0 };\n"
"        uchar ea[6] = { 255, 255, 255, 255, 255, 255 };\n"
"        for (uint i = 0u; i < epCount; ++i) er[i] = uchar(rbx_bc_read_bits(lo, hi, pos, uint(mi.colDepth)));\n"
"        for (uint i = 0u; i < epCount; ++i) eg[i] = uchar(rbx_bc_read_bits(lo, hi, pos, uint(mi.colDepth)));\n"
"        for (uint i = 0u; i < epCount; ++i) eb[i] = uchar(rbx_bc_read_bits(lo, hi, pos, uint(mi.colDepth)));\n"
"        if (mi.alpDepth != 0u) {\n"
"            for (uint i = 0u; i < epCount; ++i) ea[i] = uchar(rbx_bc_read_bits(lo, hi, pos, uint(mi.alpDepth)));\n"
"        }\n"
"        uint pMask = 0u;\n"
"        for (uint i = 0u; i < uint(mi.pBits); ++i) pMask |= (rbx_bc_read_bits(lo, hi, pos, 1u) << i);\n"
"        for (uint i = 0u; i < epCount; ++i) {\n"
"            int pBit = (mi.pBits != 0u) ? int((pMask >> ((i * uint(mi.pBits)) / epCount)) & 1u) : -1;\n"
"            er[i] = uchar(rbx_bc7_unq(int(er[i]), int(mi.colDepth), pBit));\n"
"            eg[i] = uchar(rbx_bc7_unq(int(eg[i]), int(mi.colDepth), pBit));\n"
"            eb[i] = uchar(rbx_bc7_unq(int(eb[i]), int(mi.colDepth), pBit));\n"
"            ea[i] = (mi.alpDepth != 0u) ? uchar(rbx_bc7_unq(int(ea[i]), int(mi.alpDepth), pBit)) : uchar(255u);\n"
"        }\n"
"        uchar cIdx[16], aIdx[16];\n"
"        uint fix1 = (mi.subsets == 2u) ? uint(kAnchor2[part & 63u]) : ((mi.subsets == 3u) ? uint(kAnchor3a[part & 63u]) : 0u);\n"
"        uint fix2 = (mi.subsets == 3u) ? uint(kAnchor3b[part & 63u]) : 0u;\n"
"        for (uint i = 0u; i < 16u; ++i) {\n"
"            uint sub = 0u;\n"
"            if (mi.subsets == 2u) sub = (uint(kPart2[part & 63u]) >> i) & 1u;\n"
"            else if (mi.subsets == 3u) sub = (kPart3[part & 63u] >> (2u * i)) & 3u;\n"
"            uint fix = (sub == 0u) ? 0u : ((sub == 1u) ? fix1 : fix2);\n"
"            uint bc = (i == fix) ? (uint(mi.colIdxBits) - 1u) : uint(mi.colIdxBits);\n"
"            cIdx[i] = uchar(rbx_bc_read_bits(lo, hi, pos, bc));\n"
"            aIdx[i] = 0u;\n"
"        }\n"
"        if (mi.alpIdxBits != 0u) {\n"
"            for (uint i = 0u; i < 16u; ++i) {\n"
"                uint bc = (i == 0u) ? (uint(mi.alpIdxBits) - 1u) : uint(mi.alpIdxBits);\n"
"                aIdx[i] = uchar(rbx_bc_read_bits(lo, hi, pos, bc));\n"
"            }\n"
"        }\n"
"        for (uint i = 0u; i < 16u; ++i) {\n"
"            uint sub = 0u;\n"
"            if (mi.subsets == 2u) sub = (uint(kPart2[part & 63u]) >> i) & 1u;\n"
"            else if (mi.subsets == 3u) sub = (kPart3[part & 63u] >> (2u * i)) & 3u;\n"
"            uint e0 = sub * 2u, e1 = e0 + 1u;\n"
"            int cw, aw;\n"
"            if (mi.alpIdxBits != 0u) {\n"
"                if (idxMode == 0u) {\n"
"                    cw = rbx_bc7_weight(uint(mi.colIdxBits), uint(cIdx[i]));\n"
"                    aw = rbx_bc7_weight(uint(mi.alpIdxBits), uint(aIdx[i]));\n"
"                } else {\n"
"                    cw = rbx_bc7_weight(uint(mi.alpIdxBits), uint(aIdx[i]));\n"
"                    aw = rbx_bc7_weight(uint(mi.colIdxBits), uint(cIdx[i]));\n"
"                }\n"
"            } else {\n"
"                cw = rbx_bc7_weight(uint(mi.colIdxBits), uint(cIdx[i]));\n"
"                aw = cw;\n"
"            }\n"
"            int icw = 64 - cw, iaw = 64 - aw;\n"
"            int r = (int(er[e0]) * icw + int(er[e1]) * cw + 32) >> 6;\n"
"            int g = (int(eg[e0]) * icw + int(eg[e1]) * cw + 32) >> 6;\n"
"            int b = (int(eb[e0]) * icw + int(eb[e1]) * cw + 32) >> 6;\n"
"            int a = (int(ea[e0]) * iaw + int(ea[e1]) * aw + 32) >> 6;\n"
"            if (rot == 1u) { int t = a; a = r; r = t; }\n"
"            else if (rot == 2u) { int t = a; a = g; g = t; }\n"
"            else if (rot == 3u) { int t = a; a = b; b = t; }\n"
"            pr[i] = uchar(r); pg[i] = uchar(g); pb[i] = uchar(b); pa[i] = uchar(a);\n"
"        }\n"
"    }\n"
"    if (validW < 4u || validH < 4u) {\n"
"        for (uint ty = 0u; ty < 4u; ++ty) {\n"
"            uint sy = min(ty, validH - 1u);\n"
"            for (uint tx = 0u; tx < 4u; ++tx) {\n"
"                uint sx = min(tx, validW - 1u);\n"
"                uint si = sy * 4u + sx;\n"
"                uint di = ty * 4u + tx;\n"
"                if (di != si) {\n"
"                    pr[di] = pr[si]; pg[di] = pg[si]; pb[di] = pb[si]; pa[di] = pa[si];\n"
"                }\n"
"            }\n"
"        }\n"
"    }\n"
"    rbx_store_u64(dst, dstOff, rbx_encode_etc2_alpha(pa));\n"
"    rbx_store_u64(dst, dstOff + 8u, rbx_encode_etc2_rgb(pr, pg, pb, true));\n"
"}\n";

bool ProbeNoCopyPageAligned(id<MTLDevice> device, uint32_t pageSize) {
    if (!device || pageSize == 0) {
        return false;
    }
    void *ptr = nullptr;
    if (posix_memalign(&ptr, pageSize, pageSize) != 0 || !ptr) {
        return false;
    }
    std::memset(ptr, 0, pageSize);
    bool supported = false;
    @autoreleasepool {
        id<MTLBuffer> buf = [device newBufferWithBytesNoCopy:ptr
                                                      length:pageSize
                                                     options:MTLResourceStorageModeShared
                                                 deallocator:^(void *pointer, NSUInteger) {
                                                     std::free(pointer);
                                                 }];
        if (!buf) {
            std::free(ptr);
            return false;
        }
        supported = true;
        buf = nil;
    }
    return supported;
}

bool ProbeMemorylessRenderTarget(id<MTLDevice> device) {
    if (!device) {
        return false;
    }
    @try {
        MTLTextureDescriptor *desc =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                               width:64
                                                              height:64
                                                           mipmapped:NO];
        desc.usage = MTLTextureUsageRenderTarget;
        desc.storageMode = MTLStorageModeMemoryless;
        id<MTLTexture> tex = [device newTextureWithDescriptor:desc];
        return tex != nil;
    } @catch (NSException *) {
        return false;
    }
}

uint32_t DetectAppleGpuFamily(id<MTLDevice> device) {
    if ([device supportsFamily:MTLGPUFamilyApple9]) return 9;
    if ([device supportsFamily:MTLGPUFamilyApple8]) return 8;
    if ([device supportsFamily:MTLGPUFamilyApple7]) return 7;
    if ([device supportsFamily:MTLGPUFamilyApple6]) return 6;
    if ([device supportsFamily:MTLGPUFamilyApple5]) return 5;
    if ([device supportsFamily:MTLGPUFamilyApple4]) return 4;
    if ([device supportsFamily:MTLGPUFamilyApple3]) return 3;
    if ([device supportsFamily:MTLGPUFamilyApple2]) return 2;
    if ([device supportsFamily:MTLGPUFamilyApple1]) return 1;
    return 0;
}

void ApplyLayerConfigOnMain(CAMetalLayer *layer, id<MTLDevice> dev, id residencySetToAttach) {
    if (!layer) return;
    if (!layer.device && dev) {
        layer.device = dev;
    }
    if (layer.pixelFormat == MTLPixelFormatInvalid) {
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    }
#if TARGET_OS_IOS || TARGET_OS_OSX
    if ([layer respondsToSelector:@selector(setMaximumDrawableCount:)] && layer.maximumDrawableCount < 3) {
        layer.maximumDrawableCount = 3;
    }
#endif
#if TARGET_OS_IOS
    if ([layer respondsToSelector:@selector(setAllowsNextDrawableTimeout:)]) {
        layer.allowsNextDrawableTimeout = YES;
    }
#endif
    if (residencySetToAttach) {
        if (@available(iOS 18.0, macOS 15.0, *)) {
            SEL addSel = NSSelectorFromString(@"addResidencySet:");
            if ([layer respondsToSelector:addSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(layer, addSel, residencySetToAttach);
            }
        }
    }
}

void DetachLayerResidencyLocked(rbx_metal::DeviceContext *ctx) {
    if (!ctx) {
        return;
    }
    rbx_metal::DetachLayerResidencyFromQueue4Locked(ctx);
    if (!ctx->layerResidencySet) {
        return;
    }
    CAMetalLayer *oldLayer = ctx->layer;
    id oldRset = ctx->layerResidencySet;
    ctx->layerResidencySet = nil;
    if (!oldLayer) {
        return;
    }
    dispatch_block_t detachBlock = ^{
        if (@available(iOS 18.0, macOS 15.0, *)) {
            SEL remSel = NSSelectorFromString(@"removeResidencySet:");
            if ([oldLayer respondsToSelector:remSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(oldLayer, remSel, oldRset);
            }
        }
    };
    if ([NSThread isMainThread]) {
        detachBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), detachBlock);
    }
}

void ConfigureLayerLocked(rbx_metal::DeviceContext *ctx, void *caMetalLayer) {
    CAMetalLayer *newLayer = caMetalLayer ? (__bridge CAMetalLayer *)caMetalLayer : nil;
    if (ctx->layer != newLayer) {
        DetachLayerResidencyLocked(ctx);
    }
    ctx->lastLayerPassthroughColorspace = 2u;
    if (!newLayer) {
        ctx->layer = nil;
        return;
    }
    ctx->layer = newLayer;
    ctx->cachedDisplayHz = rbx_metal::QueryHostDisplayMaxHz(newLayer);
    if (ctx->cachedDisplayHz > 60u) {
        ctx->featureFlags |= RBX_METAL_FEATURE_PROMOTION_120HZ;
    }
    id<MTLDevice> dev = ctx->device;
    id rset = ctx->residencySet;
    if (rset) {
        ctx->layerResidencySet = rset;
    }
    rbx_metal::AttachLayerResidencyToQueue4Locked(ctx, newLayer);
    if ([NSThread isMainThread]) {
        ApplyLayerConfigOnMain(newLayer, dev, rset);
    } else {
        std::shared_ptr<rbx_metal::AsyncDeviceState> asyncState = ctx->asyncState;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (asyncState && asyncState->destroyed.load(std::memory_order_acquire)) {
                return;
            }
            ApplyLayerConfigOnMain(newLayer, dev, rset);
        });
    }
}

bool InitializeInternalResourcesLocked(rbx_metal::DeviceContext *ctx) {
    ctx->sharedEvent = [ctx->device newSharedEvent];
    if (!ctx->sharedEvent) {
        return false;
    }

    if (@available(iOS 18.0, macOS 15.0, *)) {
        if ([ctx->device respondsToSelector:@selector(newResidencySetWithDescriptor:error:)]) {
            MTLResidencySetDescriptor *rdesc = [[MTLResidencySetDescriptor alloc] init];
            rdesc.label = @"RewindBoxMetalResidency";
            rdesc.initialCapacity = 64;
            NSError *err = nil;
            id<MTLResidencySet> rset = [ctx->device newResidencySetWithDescriptor:rdesc error:&err];
            if (rset) {
                [rset commit];
                if ([rset respondsToSelector:@selector(requestResidency)]) {
                    [rset requestResidency];
                }
                [ctx->queue addResidencySet:rset];
                ctx->residencySet = rset;
                ctx->caps.supports_residency_sets = 1u;

                MTLResidencySetDescriptor *rcdesc = [[MTLResidencySetDescriptor alloc] init];
                rcdesc.label = @"RewindBoxMetalRecentResidency";
                rcdesc.initialCapacity = 64;
                NSError *rcerr = nil;
                id<MTLResidencySet> recent = [ctx->device newResidencySetWithDescriptor:rcdesc error:&rcerr];
                if (recent) {
                    [recent commit];
                    if ([recent respondsToSelector:@selector(requestResidency)]) {
                        [recent requestResidency];
                    }
                    [ctx->queue addResidencySet:recent];
                    ctx->recentResidencySet = recent;
                }

                MTLResidencySetDescriptor *tdesc = [[MTLResidencySetDescriptor alloc] init];
                tdesc.label = @"RewindBoxMetalTransientResidency";
                tdesc.initialCapacity = 32;
                NSError *terr = nil;
                id<MTLResidencySet> tset = [ctx->device newResidencySetWithDescriptor:tdesc error:&terr];
                if (tset) {
                    [tset commit];
                    if ([tset respondsToSelector:@selector(requestResidency)]) {
                        [tset requestResidency];
                    }
                    [ctx->queue addResidencySet:tset];
                    ctx->transientResidencySet = tset;
                }
            }
        }
    }

    // 1x1 dummy textures across all Metal texture types so unbound slots match MSL types
    MTLTextureDescriptor *dummyTexDesc =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                           width:1
                                                          height:1
                                                       mipmapped:NO];
    dummyTexDesc.usage = MTLTextureUsageShaderRead;
    dummyTexDesc.storageMode = MTLStorageModePrivate;
    ctx->dummyTexture = [ctx->device newTextureWithDescriptor:dummyTexDesc];
    ctx->altDummyTexture = [ctx->device newTextureWithDescriptor:dummyTexDesc];

    @try {
        MTLTextureDescriptor *d1 = [[MTLTextureDescriptor alloc] init];
        d1.textureType = MTLTextureType1D;
        d1.pixelFormat = MTLPixelFormatRGBA8Unorm;
        d1.width = 1;
        d1.height = 1;
        d1.depth = 1;
        d1.mipmapLevelCount = 1;
        d1.usage = MTLTextureUsageShaderRead;
        d1.storageMode = MTLStorageModePrivate;
        ctx->dummyTex1D = [ctx->device newTextureWithDescriptor:d1];
        ctx->altDummyTex1D = [ctx->device newTextureWithDescriptor:d1];

        d1.textureType = MTLTextureType1DArray;
        d1.arrayLength = 1;
        ctx->dummyTex1DArray = [ctx->device newTextureWithDescriptor:d1];
        ctx->altDummyTex1DArray = [ctx->device newTextureWithDescriptor:d1];

        MTLTextureDescriptor *d2a = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                       width:1
                                                                                      height:1
                                                                                   mipmapped:NO];
        d2a.textureType = MTLTextureType2DArray;
        d2a.arrayLength = 1;
        d2a.usage = MTLTextureUsageShaderRead;
        d2a.storageMode = MTLStorageModePrivate;
        ctx->dummyTex2DArray = [ctx->device newTextureWithDescriptor:d2a];
        ctx->altDummyTex2DArray = [ctx->device newTextureWithDescriptor:d2a];

        MTLTextureDescriptor *d3 = [[MTLTextureDescriptor alloc] init];
        d3.textureType = MTLTextureType3D;
        d3.pixelFormat = MTLPixelFormatRGBA8Unorm;
        d3.width = 1;
        d3.height = 1;
        d3.depth = 1;
        d3.mipmapLevelCount = 1;
        d3.usage = MTLTextureUsageShaderRead;
        d3.storageMode = MTLStorageModePrivate;
        ctx->dummyTex3D = [ctx->device newTextureWithDescriptor:d3];
        ctx->altDummyTex3D = [ctx->device newTextureWithDescriptor:d3];

        MTLTextureDescriptor *dc = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                         size:1
                                                                                    mipmapped:NO];
        dc.usage = MTLTextureUsageShaderRead;
        dc.storageMode = MTLStorageModePrivate;
        ctx->dummyTexCube = [ctx->device newTextureWithDescriptor:dc];
        ctx->altDummyTexCube = [ctx->device newTextureWithDescriptor:dc];

        dc.textureType = MTLTextureTypeCubeArray;
        dc.arrayLength = 1;
        ctx->dummyTexCubeArray = [ctx->device newTextureWithDescriptor:dc];
        ctx->altDummyTexCubeArray = [ctx->device newTextureWithDescriptor:dc];

        NSUInteger msSamples = [ctx->device supportsTextureSampleCount:4] ? 4 :
                               ([ctx->device supportsTextureSampleCount:2] ? 2 : 0);
        if (msSamples >= 2) {
            MTLTextureDescriptor *dms = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                           width:1
                                                                                          height:1
                                                                                       mipmapped:NO];
            dms.textureType = MTLTextureType2DMultisample;
            dms.sampleCount = msSamples;
            dms.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            dms.storageMode = MTLStorageModePrivate;
            ctx->dummyTex2DMs = [ctx->device newTextureWithDescriptor:dms];
            ctx->altDummyTex2DMs = [ctx->device newTextureWithDescriptor:dms];

            dms.textureType = MTLTextureType2DMultisampleArray;
            dms.arrayLength = 1;
            ctx->dummyTex2DMsArray = [ctx->device newTextureWithDescriptor:dms];
            ctx->altDummyTex2DMsArray = [ctx->device newTextureWithDescriptor:dms];
        }
    } @catch (NSException *) {
        // Keep best-effort dummy fallbacks
    }

    // Dummy nearest + linear samplers
    MTLSamplerDescriptor *nearDesc = [[MTLSamplerDescriptor alloc] init];
    nearDesc.minFilter = MTLSamplerMinMagFilterNearest;
    nearDesc.magFilter = MTLSamplerMinMagFilterNearest;
    nearDesc.mipFilter = MTLSamplerMipFilterNotMipmapped;
    nearDesc.sAddressMode = MTLSamplerAddressModeClampToEdge;
    nearDesc.tAddressMode = MTLSamplerAddressModeClampToEdge;
    nearDesc.rAddressMode = MTLSamplerAddressModeClampToEdge;
    nearDesc.supportArgumentBuffers = YES;
    ctx->nearestSampler = [ctx->device newSamplerStateWithDescriptor:nearDesc];
    ctx->dummySampler = ctx->nearestSampler;

    MTLSamplerDescriptor *linDesc = [[MTLSamplerDescriptor alloc] init];
    linDesc.minFilter = MTLSamplerMinMagFilterLinear;
    linDesc.magFilter = MTLSamplerMinMagFilterLinear;
    linDesc.mipFilter = MTLSamplerMipFilterNotMipmapped;
    linDesc.sAddressMode = MTLSamplerAddressModeClampToEdge;
    linDesc.tAddressMode = MTLSamplerAddressModeClampToEdge;
    linDesc.rAddressMode = MTLSamplerAddressModeClampToEdge;
    linDesc.supportArgumentBuffers = YES;
    ctx->linearSampler = [ctx->device newSamplerStateWithDescriptor:linDesc];

    // Zero buffer (>= 64 KiB, aligned for TextureBuffer) for IsZero attributes / fallback bindings + dummy texture buffer
    NSUInteger tbMinAlign = [ctx->device minimumTextureBufferAlignmentForPixelFormat:MTLPixelFormatRGBA8Unorm];
    NSUInteger linMinAlign = [ctx->device minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatRGBA8Unorm];
    NSUInteger tbAlign = std::max<NSUInteger>(16u, std::max(tbMinAlign, linMinAlign));
    NSUInteger dummyBpr = ((16u * 4u + tbAlign - 1u) / tbAlign) * tbAlign;
    NSUInteger zeroBufLen = std::max<NSUInteger>(65536u, dummyBpr * 2u);
    std::vector<uint8_t> zeros(zeroBufLen, 0u);
    ctx->zeroBuffer = [ctx->device newBufferWithBytes:zeros.data()
                                               length:zeroBufLen
                                              options:MTLResourceStorageModeShared];
    if (ctx->zeroBuffer) {
        ctx->zeroBufferGpuAddr = [ctx->zeroBuffer gpuAddress];
        @try {
            MTLTextureDescriptor *tbd =
                [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                       width:16
                                                             resourceOptions:MTLResourceStorageModeShared
                                                                       usage:MTLTextureUsageShaderRead];
            ctx->dummyTexBuffer = [ctx->zeroBuffer newTextureWithDescriptor:tbd offset:0 bytesPerRow:dummyBpr];
            ctx->altDummyTexBuffer = [ctx->zeroBuffer newTextureWithDescriptor:tbd offset:dummyBpr bytesPerRow:dummyBpr];
        } @catch (NSException *) {
            ctx->dummyTexBuffer = nil;
            ctx->altDummyTexBuffer = nil;
        }
    }

    // Shared visibilityResultBuffer for hardware occlusion queries
    ctx->visibilityBuffer = [ctx->device newBufferWithLength:rbx_metal::kMaxOcclusionQuerySlots * sizeof(uint64_t)
                                                     options:MTLResourceStorageModeShared];
    ctx->visibilitySlotInUse.assign(rbx_metal::kMaxOcclusionQuerySlots, 0u);
    ctx->visibilitySlotCursor = 0u;

    // Internal blit / present / clear / compute shader library
    NSError *libErr = nil;
    MTLCompileOptions *opts = [[MTLCompileOptions alloc] init];
    ctx->internalLib = [ctx->device newLibraryWithSource:kInternalBlitMsl options:opts error:&libErr];
    if (ctx->internalLib) {
        ctx->blitVertFn = [ctx->internalLib newFunctionWithName:@"rbx_blit_vert"];
        ctx->blitFragFn = [ctx->internalLib newFunctionWithName:@"rbx_blit_frag"];
        ctx->presentFragFn = [ctx->internalLib newFunctionWithName:@"rbx_present_frag"];
        ctx->blitMsFragFn = [ctx->internalLib newFunctionWithName:@"rbx_blit_ms_frag"];
        ctx->blitDepthFragFn = [ctx->internalLib newFunctionWithName:@"rbx_blit_depth_frag"];
        ctx->blitDepthMsFragFn = [ctx->internalLib newFunctionWithName:@"rbx_blit_depth_ms_frag"];
        ctx->blitUintFragFn = [ctx->internalLib newFunctionWithName:@"rbx_blit_uint_frag"];
        ctx->blitSintFragFn = [ctx->internalLib newFunctionWithName:@"rbx_blit_sint_frag"];
        ctx->clearVertFn = [ctx->internalLib newFunctionWithName:@"rbx_clear_vert"];
        ctx->clearFragFloatFn = [ctx->internalLib newFunctionWithName:@"rbx_clear_frag_float"];
        ctx->clearFragUintFn = [ctx->internalLib newFunctionWithName:@"rbx_clear_frag_uint"];
        ctx->clearFragSintFn = [ctx->internalLib newFunctionWithName:@"rbx_clear_frag_sint"];
        ctx->clearFragFloatFns[0] = ctx->clearFragFloatFn;
        ctx->clearFragUintFns[0] = ctx->clearFragUintFn;
        ctx->clearFragSintFns[0] = ctx->clearFragSintFn;
        for (uint32_t ci = 1u; ci < 8u; ++ci) {
            ctx->clearFragFloatFns[ci] = [ctx->internalLib newFunctionWithName:[NSString stringWithFormat:@"rbx_clear_frag_float_c%u", ci]];
            ctx->clearFragUintFns[ci] = [ctx->internalLib newFunctionWithName:[NSString stringWithFormat:@"rbx_clear_frag_uint_c%u", ci]];
            ctx->clearFragSintFns[ci] = [ctx->internalLib newFunctionWithName:[NSString stringWithFormat:@"rbx_clear_frag_sint_c%u", ci]];
        }
        ctx->clearDepthVertFn = [ctx->internalLib newFunctionWithName:@"rbx_clear_depth_vert"];
        ctx->convertIndicesCompFn = [ctx->internalLib newFunctionWithName:@"rbx_convert_indices_comp"];
        ctx->packD32S8ToD24S8CompFn = [ctx->internalLib newFunctionWithName:@"rbx_pack_d32s8_to_d24s8_comp"];
        ctx->packD32S8ToD32S8CompFn = [ctx->internalLib newFunctionWithName:@"rbx_pack_d32s8_to_d32s8_comp"];

        NSError *psoErr = nil;
        if (ctx->convertIndicesCompFn) {
            ctx->convertIndicesPso = [ctx->device newComputePipelineStateWithFunction:ctx->convertIndicesCompFn error:&psoErr];
        }
        if (ctx->packD32S8ToD24S8CompFn) {
            ctx->packD32S8ToD24S8Pso = [ctx->device newComputePipelineStateWithFunction:ctx->packD32S8ToD24S8CompFn error:&psoErr];
        }
        if (ctx->packD32S8ToD32S8CompFn) {
            ctx->packD32S8ToD32S8Pso = [ctx->device newComputePipelineStateWithFunction:ctx->packD32S8ToD32S8CompFn error:&psoErr];
        }
    }

    if (ctx->dummyTexture) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->dummyTexture);
    if (ctx->dummyTex1D) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->dummyTex1D);
    if (ctx->dummyTex1DArray) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->dummyTex1DArray);
    if (ctx->dummyTex2DArray) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->dummyTex2DArray);
    if (ctx->dummyTex3D) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->dummyTex3D);
    if (ctx->dummyTexCube) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->dummyTexCube);
    if (ctx->dummyTexCubeArray) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->dummyTexCubeArray);
    if (ctx->dummyTex2DMs) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->dummyTex2DMs);
    if (ctx->dummyTex2DMsArray) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->dummyTex2DMsArray);
    if (ctx->dummyTexBuffer) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->dummyTexBuffer);
    if (ctx->altDummyTexture) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->altDummyTexture);
    if (ctx->altDummyTex1D) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->altDummyTex1D);
    if (ctx->altDummyTex1DArray) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->altDummyTex1DArray);
    if (ctx->altDummyTex2DArray) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->altDummyTex2DArray);
    if (ctx->altDummyTex3D) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->altDummyTex3D);
    if (ctx->altDummyTexCube) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->altDummyTexCube);
    if (ctx->altDummyTexCubeArray) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->altDummyTexCubeArray);
    if (ctx->altDummyTex2DMs) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->altDummyTex2DMs);
    if (ctx->altDummyTex2DMsArray) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->altDummyTex2DMsArray);
    if (ctx->altDummyTexBuffer) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->altDummyTexBuffer);
    if (ctx->zeroBuffer) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->zeroBuffer);
    if (ctx->visibilityBuffer) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->visibilityBuffer);

    // Runtime self-verification of Tier-2 direct 64-bit argument buffer layout per resource kind
    // (buffer gpuAddress + offset, texture gpuResourceID, sampler gpuResourceID).
    // Uses TWO distinct valid NON-NIL objects per kind so hardware/OS that encode nil differently
    // (e.g. non-zero sentinel) still unlocks direct 64-bit writes for runtime bindings.
    ctx->directTier2ArgEncodingVerified = false;
    ctx->directTier2BufVerified = false;
    ctx->directTier2TexVerified = false;
    ctx->directTier2SampVerified = false;
    NSUInteger probeEncLen = 0u;
    if (ctx->device && ctx->zeroBuffer && ctx->dummyTexture && ctx->dummySampler &&
        [ctx->device argumentBuffersSupport] == MTLArgumentBuffersTier2 &&
        [ctx->zeroBuffer length] >= 1024u) {
        @try {
            MTLArgumentDescriptor *d0 = [MTLArgumentDescriptor argumentDescriptor];
            d0.index = 0;
            d0.dataType = MTLDataTypePointer;
            d0.access = MTLBindingAccessReadOnly;

            MTLArgumentDescriptor *d1 = [MTLArgumentDescriptor argumentDescriptor];
            d1.index = 1;
            d1.dataType = MTLDataTypeTexture;
            d1.textureType = MTLTextureType2D;
            d1.access = MTLBindingAccessReadOnly;

            MTLArgumentDescriptor *d2 = [MTLArgumentDescriptor argumentDescriptor];
            d2.index = 2;
            d2.dataType = MTLDataTypeSampler;
            d2.access = MTLBindingAccessReadOnly;

            id<MTLArgumentEncoder> probeEnc = [ctx->device newArgumentEncoderWithArguments:@[d0, d1, d2]];
            probeEncLen = probeEnc ? [probeEnc encodedLength] : 0u;
            if (probeEnc && probeEncLen >= 24u && (probeEncLen % 8u) == 0u && probeEncLen <= 256u) {
                id<MTLBuffer> probeBuf = [ctx->device newBufferWithLength:probeEncLen options:MTLResourceStorageModeShared];
                if (probeBuf && [probeBuf contents]) {
                    uint8_t *raw = static_cast<uint8_t *>([probeBuf contents]);
                    std::memset(raw, 0, probeEncLen);
                    [probeEnc setArgumentBuffer:probeBuf offset:0];
                    [probeEnc setBuffer:ctx->zeroBuffer offset:256 atIndex:0];
                    [probeEnc setTexture:ctx->dummyTexture atIndex:1];
                    [probeEnc setSamplerState:ctx->dummySampler atIndex:2];

                    uint64_t wantBuf1 = static_cast<uint64_t>([ctx->zeroBuffer gpuAddress]) + 256ull;
                    uint64_t wantBuf2 = wantBuf1 + 256ull;
                    uint64_t wantTex1 = 0ull, wantTex2 = 0ull;
                    uint64_t wantSamp1 = 0ull, wantSamp2 = 0ull;
                    MTLResourceID texRid1 = [ctx->dummyTexture gpuResourceID];
                    std::memcpy(&wantTex1, &texRid1, sizeof(wantTex1));
                    if (ctx->altDummyTexture) {
                        MTLResourceID texRid2 = [ctx->altDummyTexture gpuResourceID];
                        std::memcpy(&wantTex2, &texRid2, sizeof(wantTex2));
                    }
                    MTLResourceID sampRid1 = [ctx->dummySampler gpuResourceID];
                    std::memcpy(&wantSamp1, &sampRid1, sizeof(wantSamp1));
                    if (ctx->linearSampler) {
                        MTLResourceID sampRid2 = [ctx->linearSampler gpuResourceID];
                        std::memcpy(&wantSamp2, &sampRid2, sizeof(wantSamp2));
                    }

                    uint64_t *w = reinterpret_cast<uint64_t *>(raw);
                    size_t nWords = probeEncLen / 8u;
                    size_t bufIdx = SIZE_MAX, texIdx = SIZE_MAX, sampIdx = SIZE_MAX;
                    uint32_t bufCnt = 0u, texCnt = 0u, sampCnt = 0u;
                    for (size_t i = 0u; i < nWords; ++i) {
                        if (wantBuf1 != 0ull && w[i] == wantBuf1) { bufIdx = i; bufCnt++; }
                        if (wantTex1 != 0ull && w[i] == wantTex1) { texIdx = i; texCnt++; }
                        if (wantSamp1 != 0ull && w[i] == wantSamp1) { sampIdx = i; sampCnt++; }
                    }
                    bool bufCandidate = (bufCnt == 1u && wantBuf2 != 0ull && wantBuf2 != wantBuf1);
                    bool texCandidate = (texCnt == 1u && ctx->altDummyTexture &&
                                         wantTex2 != 0ull && wantTex2 != wantTex1);
                    bool sampCandidate = (sampCnt == 1u && ctx->linearSampler &&
                                          wantSamp2 != 0ull && wantSamp2 != wantSamp1);
                    if (bufCandidate && texCandidate && bufIdx == texIdx) {
                        bufCandidate = false;
                        texCandidate = false;
                    }
                    if (bufCandidate && sampCandidate && bufIdx == sampIdx) {
                        bufCandidate = false;
                        sampCandidate = false;
                    }
                    if (texCandidate && sampCandidate && texIdx == sampIdx) {
                        texCandidate = false;
                        sampCandidate = false;
                    }

                    auto checkSingleWordMutation = [&](size_t idx, uint64_t wantVal, const std::vector<uint64_t> &snap) -> bool {
                        if (w[idx] != wantVal) return false;
                        for (size_t i = 0u; i < nWords; ++i) {
                            if (i != idx && w[i] != snap[i]) return false;
                        }
                        return true;
                    };

                    std::vector<uint64_t> initSnap(w, w + nWords);
                    if (bufCandidate) {
                        std::vector<uint64_t> snap(w, w + nWords);
                        [probeEnc setBuffer:ctx->zeroBuffer offset:512 atIndex:0];
                        ctx->directTier2BufVerified = checkSingleWordMutation(bufIdx, wantBuf2, snap);
                    }
                    if (texCandidate) {
                        std::vector<uint64_t> snap(w, w + nWords);
                        [probeEnc setTexture:ctx->altDummyTexture atIndex:1];
                        ctx->directTier2TexVerified = checkSingleWordMutation(texIdx, wantTex2, snap);
                    }
                    if (sampCandidate) {
                        std::vector<uint64_t> snap(w, w + nWords);
                        [probeEnc setSamplerState:ctx->linearSampler atIndex:2];
                        ctx->directTier2SampVerified = checkSingleWordMutation(sampIdx, wantSamp2, snap);
                    }
                    ctx->directTier2ArgEncodingVerified =
                        (ctx->directTier2BufVerified || ctx->directTier2TexVerified || ctx->directTier2SampVerified);

                    if (!ctx->directTier2BufVerified || !ctx->directTier2TexVerified || !ctx->directTier2SampVerified) {
                        uint64_t d0w = (nWords > 0u) ? initSnap[0] : 0ull;
                        uint64_t d1w = (nWords > 1u) ? initSnap[1] : 0ull;
                        uint64_t d2w = (nWords > 2u) ? initSnap[2] : 0ull;
                        uint64_t d3w = (nWords > 3u) ? initSnap[3] : 0ull;
                        uint64_t d4w = (nWords > 4u) ? initSnap[4] : 0ull;
                        uint64_t d5w = (nWords > 5u) ? initSnap[5] : 0ull;
                        NSLog(@"[RewindBoxMetalRHI] Direct Tier-2 probe partial/mismatch wantBuf=0x%llx->0x%llx(cnt=%u) wantTex=0x%llx->0x%llx(cnt=%u) wantSamp=0x%llx->0x%llx(cnt=%u) words=[0x%llx,0x%llx,0x%llx,0x%llx,0x%llx,0x%llx]",
                              static_cast<unsigned long long>(wantBuf1),
                              static_cast<unsigned long long>(wantBuf2), bufCnt,
                              static_cast<unsigned long long>(wantTex1),
                              static_cast<unsigned long long>(wantTex2), texCnt,
                              static_cast<unsigned long long>(wantSamp1),
                              static_cast<unsigned long long>(wantSamp2), sampCnt,
                              static_cast<unsigned long long>(d0w),
                              static_cast<unsigned long long>(d1w),
                              static_cast<unsigned long long>(d2w),
                              static_cast<unsigned long long>(d3w),
                              static_cast<unsigned long long>(d4w),
                              static_cast<unsigned long long>(d5w));
                    }
                }
            }
        } @catch (NSException *) {
            ctx->directTier2ArgEncodingVerified = false;
            ctx->directTier2BufVerified = false;
            ctx->directTier2TexVerified = false;
            ctx->directTier2SampVerified = false;
        }
    }
    NSLog(@"[RewindBoxMetalRHI] Direct Tier-2 arg encoding verified=%u (buf=%u tex=%u samp=%u encLen=%lu)",
          ctx->directTier2ArgEncodingVerified ? 1u : 0u,
          ctx->directTier2BufVerified ? 1u : 0u,
          ctx->directTier2TexVerified ? 1u : 0u,
          ctx->directTier2SampVerified ? 1u : 0u,
          static_cast<unsigned long>(probeEncLen));

    // Probe Metal 4 runtime capabilities (iOS 26+ / macOS 26+, safe Metal 3 fallback).
    // Shader compilation creates 1 dedicated MTL4Compiler + MTL4PipelineDataSetSerializer per worker
    // thread lazily (never a single global shared compiler across threads).
#if RBX_HAS_METAL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        if ([ctx->device supportsFamily:MTLGPUFamilyMetal4]) {
            ctx->supportsMetal4 = true;
            ctx->featureFlags |= RBX_METAL_FEATURE_METAL4;
            NSError *m4Err = nil;
            MTL4CompilerDescriptor *cdesc = [[MTL4CompilerDescriptor alloc] init];
            cdesc.label = @"RewindBoxMetal4CompilerProbe";
            @try {
                id<MTL4Compiler> comp = [ctx->device newCompilerWithDescriptor:cdesc error:&m4Err];
                if (comp) {
                    ctx->hasMetal4Compiler = true;
                    ctx->featureFlags |= RBX_METAL_FEATURE_METAL4_COMPILER;
                }
            } @catch (NSException *) {
                ctx->hasMetal4Compiler = false;
            }
            rbx_metal::InitMetal4RuntimeLocked(ctx);
        }
    }
#endif

    // Probe MetalFX Spatial Scaler via dynamic framework loading (zero hard link)
    {
        static dispatch_once_t sMfxOnce;
        static Class sMfxDescClass = Nil;
        dispatch_once(&sMfxOnce, ^{
            dlopen("/System/Library/Frameworks/MetalFX.framework/MetalFX", RTLD_LAZY | RTLD_LOCAL);
            sMfxDescClass = NSClassFromString(@"MTLFXSpatialScalerDescriptor");
        });
        if (sMfxDescClass) {
            SEL supSel = NSSelectorFromString(@"supportsDevice:");
            if ([sMfxDescClass respondsToSelector:supSel]) {
                BOOL supported = ((BOOL (*)(Class, SEL, id<MTLDevice>))objc_msgSend)(sMfxDescClass, supSel, ctx->device);
                if (supported) {
                    ctx->supportsMetalFxSpatial = true;
                    ctx->featureFlags |= RBX_METAL_FEATURE_METALFX_SPATIAL;
                }
            }
        }
    }

    ctx->cachedDisplayHz = rbx_metal::QueryHostDisplayMaxHz(nil);
    if (ctx->cachedDisplayHz > 60u) {
        ctx->featureFlags |= RBX_METAL_FEATURE_PROMOTION_120HZ;
    }

    return ctx->dummyTexture && ctx->dummySampler && ctx->zeroBuffer && ctx->visibilityBuffer;
}

} // namespace

namespace rbx_metal {

uint32_t QueryHostDisplayMaxHz(CAMetalLayer *layer) {
    (void)layer;
    uint32_t hz = 60u;
#if TARGET_OS_IOS
    Class screenCls = NSClassFromString(@"UIScreen");
    if (screenCls) {
        SEL mainSel = NSSelectorFromString(@"mainScreen");
        SEL fpsSel = NSSelectorFromString(@"maximumFramesPerSecond");
        if ([screenCls respondsToSelector:mainSel]) {
            id mainScreen = ((id (*)(Class, SEL))objc_msgSend)(screenCls, mainSel);
            if (mainScreen && [mainScreen respondsToSelector:fpsSel]) {
                NSInteger fps = ((NSInteger (*)(id, SEL))objc_msgSend)(mainScreen, fpsSel);
                if (fps >= 60 && fps <= 240) {
                    hz = static_cast<uint32_t>(fps);
                }
            }
        }
    }
#elif TARGET_OS_OSX
    Class screenCls = NSClassFromString(@"NSScreen");
    if (screenCls) {
        SEL mainSel = NSSelectorFromString(@"mainScreen");
        SEL fpsSel = NSSelectorFromString(@"maximumFramesPerSecond");
        if ([screenCls respondsToSelector:mainSel]) {
            id mainScreen = ((id (*)(Class, SEL))objc_msgSend)(screenCls, mainSel);
            if (mainScreen && [mainScreen respondsToSelector:fpsSel]) {
                NSInteger fps = ((NSInteger (*)(id, SEL))objc_msgSend)(mainScreen, fpsSel);
                if (fps >= 60 && fps <= 240) {
                    hz = static_cast<uint32_t>(fps);
                }
            }
        }
    }
#endif
    return hz;
}

DeviceContext *FromHandle(rbx_metal_device_t handle) {
    if (handle == 0) {
        return nullptr;
    }
    if (g_fastDeviceId.load(std::memory_order_acquire) == handle) {
        DeviceContext *fast = g_fastDevicePtr.load(std::memory_order_relaxed);
        if (fast) {
            return fast;
        }
    }
    std::lock_guard<std::mutex> lock(g_devicesMutex);
    for (const auto &slot : g_devices) {
        if (slot.id == handle) {
            return slot.ctx.get();
        }
    }
    return nullptr;
}

std::shared_ptr<DeviceContext> AcquireDevice(rbx_metal_device_t handle) {
    if (handle == 0) {
        return nullptr;
    }
    std::lock_guard<std::mutex> lock(g_devicesMutex);
    for (const auto &slot : g_devices) {
        if (slot.id == handle) {
            return slot.ctx;
        }
    }
    return nullptr;
}

void UpdatePeakAllocated(DeviceContext *ctx) {
    uint64_t current = static_cast<uint64_t>([ctx->device currentAllocatedSize]);
    uint64_t observed = ctx->peakAllocatedBytes.load(std::memory_order_relaxed);
    while (current > observed &&
           !ctx->peakAllocatedBytes.compare_exchange_weak(
               observed, current, std::memory_order_relaxed)) {
    }
}

bool EnsureBcTranscodePipelines(const std::shared_ptr<BcTranscodeState> &state, id<MTLDevice> device) {
    if (!state || !device) {
        return false;
    }
    if (state->ready.load(std::memory_order_acquire)) {
        return true;
    }
    if (state->finished.load(std::memory_order_acquire)) {
        return false;
    }
    std::lock_guard<std::mutex> lk(state->mutex);
    if (state->ready.load(std::memory_order_relaxed)) {
        return true;
    }
    if (state->attempted) {
        return false;
    }
    state->attempted = true;
    bool allOk = false;
    @autoreleasepool {
        NSError *err = nil;
        MTLCompileOptions *opts = [[MTLCompileOptions alloc] init];
        id<MTLLibrary> lib = [device newLibraryWithSource:kBcTranscodeMsl options:opts error:&err];
        if (!lib) {
            NSLog(@"[RewindBoxMetalRHI] Failed to compile GPU BC1-BC7 transcoder library: %@",
                  err ? err.localizedDescription : @"unknown error");
            state->finished.store(true, std::memory_order_release);
            return false;
        }
        auto makePso = [&](NSString *fnName) -> id<MTLComputePipelineState> {
            id<MTLFunction> fn = [lib newFunctionWithName:fnName];
            if (!fn) {
                NSLog(@"[RewindBoxMetalRHI] Missing BC transcode kernel %@", fnName);
                return nil;
            }
            NSError *psoErr = nil;
            id<MTLComputePipelineState> pso = [device newComputePipelineStateWithFunction:fn error:&psoErr];
            if (!pso) {
                NSLog(@"[RewindBoxMetalRHI] Failed to create BC transcode PSO %@: %@",
                      fnName, psoErr ? psoErr.localizedDescription : @"unknown error");
            }
            return pso;
        };
        state->lib = lib;
        state->bc1 = makePso(@"rbx_bc1_to_etc2a1_comp");
        state->bc2 = makePso(@"rbx_bc2_to_eac_rgba8_comp");
        state->bc3 = makePso(@"rbx_bc3_to_eac_rgba8_comp");
        state->bc4 = makePso(@"rbx_bc4_to_eac_r11_comp");
        state->bc5 = makePso(@"rbx_bc5_to_eac_rg11_comp");
        state->bc6h = makePso(@"rbx_bc6h_to_hdr_comp");
        state->bc7 = makePso(@"rbx_bc7_to_eac_rgba8_comp");
        allOk = state->bc1 && state->bc2 && state->bc3 &&
                state->bc4 && state->bc5 && state->bc6h &&
                state->bc7;
    }
    state->ready.store(allOk, std::memory_order_release);
    state->finished.store(true, std::memory_order_release);
    return allOk;
}

bool EnsureBcTranscodePipelinesLocked(DeviceContext *ctx) {
    if (!ctx || !ctx->device) {
        return false;
    }
    return EnsureBcTranscodePipelines(ctx->bcTranscode, ctx->device);
}

} // namespace rbx_metal

extern "C" {

uint32_t rbx_metal_abi_version(void) {
    (void)kRewindBoxMetalRhiMarker[0];
    return RBX_METAL_RHI_ABI_VERSION;
}

rbx_metal_status_t rbx_metal_device_create(
    void *ca_metal_layer,
    rbx_metal_device_t *out_device,
    rbx_metal_caps_t *out_caps) {
    if (!out_device) {
        return RBX_METAL_ERR_INVALID_ARG;
    }
    *out_device = 0;

    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device) {
            return RBX_METAL_ERR_NO_DEVICE;
        }
        id<MTLCommandQueue> queue = [device newCommandQueueWithMaxCommandBufferCount:256];
        if (!queue) {
            queue = [device newCommandQueue];
        }
        if (!queue) {
            return RBX_METAL_ERR_INTERNAL;
        }

        auto ctxSp = std::make_shared<rbx_metal::DeviceContext>();
        rbx_metal::DeviceContext *ctx = ctxSp.get();
        ctx->deviceInstanceId = g_nextDeviceInstanceId.fetch_add(1u, std::memory_order_relaxed);
        ctx->device = device;
        ctx->queue = queue;
        ctx->asyncState->inFlightFramesSem = dispatch_semaphore_create(rbx_metal::kMaxFramesInFlight);

        long osPage = sysconf(_SC_PAGESIZE);
        uint32_t pageSize = osPage > 0 ? static_cast<uint32_t>(osPage) : 16384u;

        rbx_metal_caps_t caps{};
        caps.abi_version = RBX_METAL_RHI_ABI_VERSION;
        uint64_t maxBufBytes = static_cast<uint64_t>([device maxBufferLength]);
        ctx->maxBufferLength = maxBufBytes;
        caps.max_buffer_length_mb = static_cast<uint32_t>(maxBufBytes / (1024ull * 1024ull));
        uint32_t gpuFamily = DetectAppleGpuFamily(device);
        caps.gpu_family_apple = gpuFamily;
        caps.max_texture_2d_size = (gpuFamily >= 3 || [device supportsFamily:MTLGPUFamilyMac2]) ? 16384u : 8192u;
        caps.max_texture_3d_size = 2048u;
        caps.max_texture_layers = 2048u;
        caps.page_size_bytes = pageSize;
        caps.argument_buffers_tier =
            ([device argumentBuffersSupport] >= MTLArgumentBuffersTier2) ? 2u : 1u;
        caps.recommended_max_working_set_bytes =
            static_cast<uint64_t>([device recommendedMaxWorkingSetSize]);
        caps.has_unified_memory = [device hasUnifiedMemory] ? 1u : 0u;
        caps.supports_nocopy_16k = ProbeNoCopyPageAligned(device, pageSize) ? 1u : 0u;
        caps.supports_memoryless_rt = ProbeMemorylessRenderTarget(device) ? 1u : 0u;
        caps.supports_residency_sets = 0u;
        caps.supports_astc = [device supportsFamily:MTLGPUFamilyApple2] ? 1u : 0u;
#if TARGET_OS_OSX
        bool forceBcEmulation = false;
        if (const char *envBc = std::getenv("REWINDBOX_METAL_FORCE_BC_EMULATION")) {
            forceBcEmulation = (envBc[0] == '1' || envBc[0] == 'y' || envBc[0] == 'Y' ||
                                envBc[0] == 't' || envBc[0] == 'T');
        }
        caps.supports_bc_formats = (!forceBcEmulation && [device supportsBCTextureCompression]) ? 1u : 0u;
#else
        caps.supports_bc_formats = 0u;
#endif
        caps.supports_barycentric = [device supportsShaderBarycentricCoordinates] ? 1u : 0u;
        caps.supports_shader_bfloat16 = 0u;

        const char *nameUtf8 = device.name ? [device.name UTF8String] : "Apple Metal GPU";
        if (nameUtf8) {
            std::strncpy(caps.device_name, nameUtf8, sizeof(caps.device_name) - 1);
            caps.device_name[sizeof(caps.device_name) - 1] = '\0';
        }

        ctx->caps = caps;
        if (!InitializeInternalResourcesLocked(ctx)) {
            return RBX_METAL_ERR_INTERNAL;
        }
        ConfigureLayerLocked(ctx, ca_metal_layer);
        {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            rbx_metal::CommitResidencyIfNeededLocked(ctx, true);
        }
        caps = ctx->caps;
        rbx_metal::UpdatePeakAllocated(ctx);

        {
            std::weak_ptr<rbx_metal::DeviceContext> weakCtx = ctxSp;
            std::shared_ptr<rbx_metal::AsyncDeviceState> asyncState = ctx->asyncState;
            NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
            id obsBg = [nc addObserverForName:@"UIApplicationDidEnterBackgroundNotification"
                                       object:nil
                                        queue:nil
                                   usingBlock:^(NSNotification *) {
                if (!asyncState || asyncState->destroyed.load(std::memory_order_acquire)) return;
                asyncState->backgrounded.store(true, std::memory_order_release);
                std::shared_ptr<rbx_metal::DeviceContext> lockedCtx = weakCtx.lock();
                if (!lockedCtx) return;
                id<MTLCommandBuffer> pendingCmd = nil;
                id<MTLCommandBuffer> pendingPreload = nil;
                {
                    std::lock_guard<std::mutex> lk(lockedCtx->mutex);
                    if (lockedCtx->pendingPreloadBlit) {
                        [lockedCtx->pendingPreloadBlit endEncoding];
                        lockedCtx->pendingPreloadBlit = nil;
                    }
                    lockedCtx->pendingPreloadCmd = nil;
                    pendingPreload = lockedCtx->lastPreloadCmd;
                    lockedCtx->lastPreloadCmd = nil;
                    lockedCtx->lastPreloadCmdTag = 0ull;
                    if (lockedCtx->activeCmd) {
                        rbx_metal::EndActiveEncodersLocked(lockedCtx.get());
                        lockedCtx->activeCmd = nil;
                        rbx_metal::ClearActiveCmdTexturesLocked(lockedCtx.get());
                    }
                    rbx_metal::DiscardActiveMetal4CmdsLocked(lockedCtx.get());
                    lockedCtx->argRingActiveDirty = false;
                    lockedCtx->uploadRingActiveDirty = false;
                    lockedCtx->privateScratchRingActiveDirty = false;
                    pendingCmd = lockedCtx->lastSubmittedCmd;
                    lockedCtx->lastSubmittedCmd = nil;
                }
                if (pendingPreload) {
                    [pendingPreload waitUntilCompleted];
                }
                if (pendingCmd) {
                    [pendingCmd waitUntilCompleted];
                }
                {
                    std::unique_lock<std::mutex> lk(lockedCtx->mutex);
                    rbx_metal::Metal4WaitIdleUnlocked(lk, lockedCtx.get());
                    // Only while backgrounded: release active rings back to pool and mark spares
                    // volatile so iOS can reclaim them without jetsam while foreground stays zero-fault.
                    rbx_metal::ReleaseRingPoolsLocked(
                        lockedCtx.get(),
                        rbx_metal::kMaxArgRingPoolChunks,
                        /*includeActive=*/rbx_metal::IsMetal4QueueIdleLocked(lockedCtx.get()),
                        /*markRemainingVolatile=*/true);
                    rbx_metal::ReleaseReadbackStagingLocked(lockedCtx.get());
                    rbx_metal::CommitResidencyIfNeededLocked(lockedCtx.get(), true);
                }
            }];
            id obsFg = [nc addObserverForName:@"UIApplicationWillEnterForegroundNotification"
                                       object:nil
                                        queue:nil
                                   usingBlock:^(NSNotification *) {
                if (!asyncState || asyncState->destroyed.load(std::memory_order_acquire)) return;
                asyncState->backgrounded.store(false, std::memory_order_release);
                asyncState->memoryWarningActive.store(false, std::memory_order_release);
            }];
            id obsAct = [nc addObserverForName:@"UIApplicationDidBecomeActiveNotification"
                                        object:nil
                                         queue:nil
                                    usingBlock:^(NSNotification *) {
                if (!asyncState || asyncState->destroyed.load(std::memory_order_acquire)) return;
                asyncState->backgrounded.store(false, std::memory_order_release);
            }];
            id obsMem = [nc addObserverForName:@"UIApplicationDidReceiveMemoryWarningNotification"
                                        object:nil
                                         queue:nil
                                    usingBlock:^(NSNotification *) {
                if (!asyncState || asyncState->destroyed.load(std::memory_order_acquire)) return;
                uint64_t nowNs = static_cast<uint64_t>(
                    std::chrono::duration_cast<std::chrono::nanoseconds>(
                        std::chrono::steady_clock::now().time_since_epoch()).count());
                uint64_t prevNs = asyncState->lastMemoryWarningTrimNs.load(std::memory_order_acquire);
                constexpr uint64_t kMinMemoryWarningTrimIntervalNs = 15ull * 1000ull * 1000ull * 1000ull; // 15 s
                if (prevNs != 0ull && nowNs >= prevNs && (nowNs - prevNs) < kMinMemoryWarningTrimIntervalNs) {
                    return;
                }
                if (!asyncState->lastMemoryWarningTrimNs.compare_exchange_strong(
                        prevNs, nowNs, std::memory_order_acq_rel)) {
                    return;
                }
                asyncState->memoryWarningActive.store(true, std::memory_order_release);
                if (!asyncState->pendingMemoryTrim.exchange(true, std::memory_order_acq_rel)) {
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                        if (!asyncState->destroyed.load(std::memory_order_acquire) &&
                            asyncState->pendingMemoryTrim.exchange(false, std::memory_order_acq_rel)) {
                            uint64_t devId = asyncState->selfDeviceId.load(std::memory_order_acquire);
                            if (devId != 0u) {
                                rbx_metal_memory_trim(devId, 5u, nullptr);
                            }
                        }
                        asyncState->memoryWarningActive.store(false, std::memory_order_release);
                    });
                }
            }];
            if (obsBg) ctx->notificationObservers.push_back(obsBg);
            if (obsFg) ctx->notificationObservers.push_back(obsFg);
            if (obsAct) ctx->notificationObservers.push_back(obsAct);
            if (obsMem) ctx->notificationObservers.push_back(obsMem);
        }

        uint64_t id = 0;
        {
            std::lock_guard<std::mutex> lock(g_devicesMutex);
            id = g_nextDeviceId++;
            ctxSp->asyncState->selfDeviceId.store(id, std::memory_order_release);
            rbx_metal::RegisterActiveAsyncState(ctxSp->asyncState);
            rbx_metal::DeviceContext *rawPtr = ctxSp.get();
            g_devices.push_back(DeviceSlot{id, std::move(ctxSp)});
            if (g_devices.size() == 1u) {
                g_fastDevicePtr.store(rawPtr, std::memory_order_relaxed);
                g_fastDeviceId.store(id, std::memory_order_release);
            } else {
                g_fastDeviceId.store(0u, std::memory_order_release);
                g_fastDevicePtr.store(nullptr, std::memory_order_relaxed);
            }
        }

        *out_device = id;
        if (out_caps) {
            *out_caps = caps;
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            rbx_metal::ApplyDirectSsdStreamingToOpenGameFds(true);
        });
        if (caps.supports_bc_formats == 0u) {
            std::shared_ptr<rbx_metal::BcTranscodeState> bcState = ctx->bcTranscode;
            std::shared_ptr<rbx_metal::AsyncDeviceState> warmAsync = ctx->asyncState;
            auto warmDev = device;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                if (!warmAsync || warmAsync->destroyed.load(std::memory_order_acquire)) return;
                rbx_metal::EnsureBcTranscodePipelines(bcState, warmDev);
            });
        }
    }
    return RBX_METAL_OK;
}

uint32_t rbx_metal_device_get_feature_flags(rbx_metal_device_t device) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return 0u;
    std::lock_guard<std::mutex> lock(ctx->mutex);
    return ctx->featureFlags;
}

void rbx_metal_device_destroy(rbx_metal_device_t device) {
    std::shared_ptr<rbx_metal::DeviceContext> ctxSp;
    {
        std::lock_guard<std::mutex> lock(g_devicesMutex);
        g_fastDeviceId.store(0u, std::memory_order_release);
        g_fastDevicePtr.store(nullptr, std::memory_order_relaxed);
        for (size_t i = 0; i < g_devices.size(); ++i) {
            if (g_devices[i].id == device) {
                ctxSp = std::move(g_devices[i].ctx);
                g_devices.erase(g_devices.begin() + static_cast<ptrdiff_t>(i));
                break;
            }
        }
        if (g_devices.size() == 1u) {
            g_fastDevicePtr.store(g_devices[0].ctx.get(), std::memory_order_relaxed);
            g_fastDeviceId.store(g_devices[0].id, std::memory_order_release);
        }
        if (!ctxSp) {
            return;
        }
    }
    rbx_metal::DeviceContext *ctx = ctxSp.get();
    if (!ctx) return;
    rbx_metal::UnregisterActiveAsyncState(ctx->asyncState);

    id<MTLDevice> mtlDevForLog = nil;
    uint64_t allocBefore = 0ull;
    std::vector<std::shared_ptr<rbx_metal::Metal4WorkerCompilerSlot>> m4SlotsToRelease;
    @autoreleasepool {
        {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            mtlDevForLog = ctx->device;
            allocBefore = mtlDevForLog ? static_cast<uint64_t>([mtlDevForLog currentAllocatedSize]) : 0ull;
        }
        {
            NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
            std::vector<id> observers;
            {
                std::lock_guard<std::mutex> lock(ctx->mutex);
                observers.swap(ctx->notificationObservers);
            }
            for (id obs : observers) {
                if (obs) [nc removeObserver:obs];
            }
        }

        id<MTLCommandBuffer> pendingLastCmd = nil;
        id<MTLCommandBuffer> pendingPreloadCmd = nil;
        std::vector<dispatch_queue_t> archiveWriteQueues;
        {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            ctx->compileCancelEpoch.fetch_add(1u, std::memory_order_relaxed);
            if (ctx->pendingPreloadBlit) {
                [ctx->pendingPreloadBlit endEncoding];
                ctx->pendingPreloadBlit = nil;
            }
            bool backgrounded = ctx->asyncState && ctx->asyncState->backgrounded.load(std::memory_order_acquire);
            if (ctx->pendingPreloadCmd) {
                if (!backgrounded) {
                    [ctx->pendingPreloadCmd commit];
                    pendingPreloadCmd = ctx->pendingPreloadCmd;
                }
                ctx->pendingPreloadCmd = nil;
            } else {
                pendingPreloadCmd = ctx->lastPreloadCmd;
            }
            ctx->lastPreloadCmd = nil;
            ctx->lastPreloadCmdTag = 0ull;
            if (backgrounded) {
                rbx_metal::EndActiveEncodersLocked(ctx);
                ctx->activeCmd = nil;
                rbx_metal::ClearActiveCmdTexturesLocked(ctx);
                rbx_metal::DiscardActiveMetal4CmdsLocked(ctx);
            } else {
                rbx_metal::CommitActiveCommandBufferLocked(ctx, true);
            }
            pendingLastCmd = ctx->lastSubmittedCmd;
            ctx->lastSubmittedCmd = nil;
            for (auto &kv : ctx->archives) {
                if (kv.second.writeQueue) {
                    archiveWriteQueues.push_back(kv.second.writeQueue);
                    kv.second.writeQueue = nil;
                }
            }
        }
        for (dispatch_queue_t q : archiveWriteQueues) {
            if (q) {
                dispatch_sync(q, ^{});
            }
        }
        archiveWriteQueues.clear();
        if (pendingPreloadCmd) {
            [pendingPreloadCmd waitUntilCompleted];
            pendingPreloadCmd = nil;
        }
        if (pendingLastCmd) {
            [pendingLastCmd waitUntilCompleted];
            pendingLastCmd = nil;
        }
        {
            std::unique_lock<std::mutex> m4lk(ctx->mutex);
            rbx_metal::Metal4WaitIdleUnlocked(m4lk, ctx);
        }
        if (ctx->asyncState) {
            ctx->asyncState->destroyed.store(true, std::memory_order_release);
            std::unique_lock<std::mutex> hlk(ctx->asyncState->handlersMutex);
            ctx->asyncState->handlersCv.wait_for(hlk, std::chrono::seconds(2), [&] {
                return ctx->asyncState->inFlightHandlers.load(std::memory_order_acquire) == 0u;
            });
        }

        auto markBufferEmpty = [](id<MTLBuffer> buf) {
            if (buf && buf.heap == nil && buf.storageMode != MTLStorageModeMemoryless) {
                [buf setPurgeableState:MTLPurgeableStateEmpty];
            }
        };
        auto markTextureEmpty = [](id<MTLTexture> tex) {
            if (tex && tex.heap == nil && tex.storageMode != MTLStorageModeMemoryless &&
                tex.parentTexture == nil && tex.buffer == nil) {
                [tex setPurgeableState:MTLPurgeableStateEmpty];
            }
        };

        std::lock_guard<std::mutex> lock(ctx->mutex);
        if (ctx->asyncState) {
            if (ctx->asyncState->inFlightFramesSem) {
                for (uint32_t k = 0u; k < rbx_metal::kMaxFramesInFlight; ++k) {
                    dispatch_semaphore_signal(ctx->asyncState->inFlightFramesSem);
                }
                ctx->asyncState->inFlightFramesSem = nil;
            }
        }

        // Clear all active stage/draw/resource bindings and Metal 4 / BC tracking vectors
        // before detaching residency sets and dropping textures/buffers/PSOs.
        for (int s = 0; s < 3; ++s) {
            auto &args = ctx->activeStageArgs[s];
            args.shaderHandle = 0;
            for (int i = 0; i < 4; ++i) {
                args.setBuf[i] = nil;
                args.setOff[i] = 0;
                args.setSlot[i] = UINT32_MAX;
                args.setBufSizesId[i] = UINT32_MAX;
                args.setEnc[i] = nil;
                args.setUsed[i] = false;
            }
            args.discreteFallback = 0;
            args.pendingBufferSizes.clear();
            args.usedReadRes.clear();
            args.usedWriteRes.clear();
        }
        for (int s = 0; s < 2; ++s) {
            ctx->activeRenderWriteBuffers[s].clear();
            ctx->activeRenderDirtyFallbacks[s].clear();
            ctx->activeRenderBindlessDirtyFallbacks[s].clear();
        }
        ctx->activeComputeWriteBuffers.clear();
        ctx->activeComputeDirtyFallbacks.clear();
        ctx->activeComputeBindlessDirtyFallbacks.clear();
        ctx->m4PendingBcCopies.clear();
        ctx->m4PendingPreloadBcCopies.clear();
        ctx->m4PendingPreloadTexSubres.clear();
        for (auto &v : ctx->m4ComputeBoundSetReads) {
            v.clear();
        }
        for (auto &v : ctx->m4ComputeBoundSetWrites) {
            v.clear();
        }
        ctx->m4DirtyRenderTexKeys.clear();
        ctx->m4PendingPassTexKeys.clear();
        ctx->m4ComputeBlitWrittenRanges.clear();
        ctx->m4ComputeBlitReadRanges.clear();
        ctx->m4PreloadBlitWrittenRanges.clear();
        ctx->m4PreloadBlitReadRanges.clear();
        ctx->m4PreloadDispatchWrittenRanges.clear();
        ctx->m4PreloadDispatchReadRanges.clear();
        ctx->m4ComputeDispatchWrittenRanges.clear();
        ctx->m4ComputeDispatchReadRanges.clear();
        ctx->pendingUseResources.clear();
        ctx->pendingUseStages.clear();
        ctx->encoderUsedResMask.clear();
        ctx->activeCmdTextures.clear();
        ctx->scratchBatchRead.clear();
        ctx->scratchBatchWrite.clear();
        ctx->boundRenderPso = nil;
        ctx->boundComputePso = nil;
        ctx->lastBoundDsState = nil;

        // Detach layer/Metal 4 runtime and end residency on all residency sets BEFORE calling
        // setPurgeableState:Empty on rings, staging, textures, buffers, or heaps.
        DetachLayerResidencyLocked(ctx);
        ctx->layerResidencySet = nil;
        rbx_metal::ShutdownMetal4RuntimeLocked(ctx);

        if (@available(iOS 18.0, macOS 15.0, *)) {
            if (ctx->transientResidencySet && ctx->queue) {
                id<MTLResidencySet> tset = (id<MTLResidencySet>)ctx->transientResidencySet;
                [ctx->queue removeResidencySet:tset];
                if ([tset respondsToSelector:@selector(endResidency)]) {
                    [tset endResidency];
                }
                [tset removeAllAllocations];
                [tset commit];
            }
            if (ctx->recentResidencySet && ctx->queue) {
                id<MTLResidencySet> recent = (id<MTLResidencySet>)ctx->recentResidencySet;
                [ctx->queue removeResidencySet:recent];
                if ([recent respondsToSelector:@selector(endResidency)]) {
                    [recent endResidency];
                }
                [recent removeAllAllocations];
                [recent commit];
            }
            if (ctx->residencySet && ctx->queue) {
                id<MTLResidencySet> rset = (id<MTLResidencySet>)ctx->residencySet;
                [ctx->queue removeResidencySet:rset];
                if ([rset respondsToSelector:@selector(endResidency)]) {
                    [rset endResidency];
                }
                [rset removeAllAllocations];
                [rset commit];
            }
        }
        ctx->transientResidencySet = nil;
        ctx->recentResidencySet = nil;
        ctx->residencySet = nil;
        ctx->deferredResidencyRemovals.clear();
        ctx->deferredRecentResidencyRemovals.clear();
        ctx->deferredTransientResidencyRemovals.clear();
        ctx->residencyRefcounts.clear();
        ctx->recentResidencyMembers.clear();
        ctx->transientResidencyRefcounts.clear();
        ctx->residencyHasAdditions = false;
        ctx->residencyPendingRemovedBytes = 0;
        ctx->residencyPendingRemovedCount = 0;
        ctx->residencyCommitsSinceRemoval = 0;
        ctx->recentResidencyHasAdditions = false;
        ctx->recentResidencyPendingRemovedBytes = 0;
        ctx->recentResidencyPendingRemovedCount = 0;
        ctx->recentResidencyCommitsSinceRemoval = 0;
        ctx->transientResidencyHasAdditions = false;
        ctx->transientResidencyPendingRemovedBytes = 0;
        ctx->transientResidencyPendingRemovedCount = 0;
        ctx->transientResidencyCommitsSinceRemoval = 0;

        rbx_metal::ReleaseRingPoolsLocked(ctx, 0u, /*includeActive=*/true, /*markRemainingVolatile=*/false);
        ctx->readbackStagingBusy = false;
        rbx_metal::ReleaseReadbackStagingLocked(ctx);
        ctx->liveNonAliasSourceBufTextures = 0u;
        ctx->staleSourceBufTextures.clear();

        ctx->queries.clear();
        ctx->resourceArrays.clear();
        ctx->pipelines.clear();
        ctx->sharedRenderPsos.clear();
        ctx->sharedComputePsos.clear();
        ctx->shaders.clear();
        ctx->liveShaderIndex.clear();
        ctx->compiledShaderCache.clear();
        ctx->stageDiskCache.reset();
        ctx->archives.clear();
        ctx->samplers.clear();
        for (auto &kv : ctx->textures) {
            markTextureEmpty(kv.second.texture);
            markBufferEmpty(kv.second.backingBuffer);
        }
        ctx->textures.clear();
        for (auto &kv : ctx->buffers) {
            // Never mark UNIFIED_NOCOPY buffers empty: they wrap host/guest/RamDonor RAM.
            if (kv.second.storage != RBX_METAL_STORAGE_UNIFIED_NOCOPY) {
                markBufferEmpty(kv.second.buffer);
            }
        }
        ctx->buffers.clear();
        ctx->depthStencilCache.clear();
        ctx->blitPipelines.clear();
        ctx->presentPipelines.clear();
        ctx->clearPipelines.clear();
        ctx->clearDepthPipelines.clear();
        ctx->inPassClearColorPipelines.clear();
        ctx->inPassClearDepthPipelines.clear();
        rbx_metal::ReleaseMetalFxStateLocked(ctx);
        {
            std::lock_guard<std::mutex> scratchLk(ctx->argTemplateScratchMutex);
            for (id<MTLBuffer> buf : ctx->argTemplateScratchPool) {
                markBufferEmpty(buf);
            }
            ctx->argTemplateScratchPool.clear();
        }
        for (const auto &entry : ctx->tboFallbackPool) {
            markBufferEmpty(entry.buffer);
        }
        ctx->tboFallbackPool.clear();
        ctx->tboFallbackPoolBytes = 0ull;
        ctx->dirtyFallbackTextures.clear();

        rbx_metal::ReleaseAllHeapsLocked(ctx);
        rbx_metal::DrainDeferredRetirementsLocked(ctx, true);
        ctx->deferredVisibilitySlotReleases.clear();

        ctx->metalFxCompiler4 = nil;
        {
            std::lock_guard<std::mutex> regLk(ctx->m4CompilerRegistryMutex);
            m4SlotsToRelease.swap(ctx->m4WorkerCompilers);
            for (auto &capSlot : ctx->sharedM4CaptureSlots) {
                if (capSlot) {
                    m4SlotsToRelease.push_back(std::move(capSlot));
                }
            }
        }

        ctx->convertIndicesPso = nil;
        ctx->packD32S8ToD24S8Pso = nil;
        ctx->packD32S8ToD32S8Pso = nil;
        ctx->bcTranscode.reset();
        ctx->convertIndicesCompFn = nil;
        ctx->packD32S8ToD24S8CompFn = nil;
        ctx->packD32S8ToD32S8CompFn = nil;
        ctx->clearDepthVertFn = nil;
        for (uint32_t ci = 0u; ci < 8u; ++ci) {
            ctx->clearFragSintFns[ci] = nil;
            ctx->clearFragUintFns[ci] = nil;
            ctx->clearFragFloatFns[ci] = nil;
        }
        ctx->clearFragSintFn = nil;
        ctx->clearFragUintFn = nil;
        ctx->clearFragFloatFn = nil;
        ctx->clearVertFn = nil;
        ctx->blitSintFragFn = nil;
        ctx->blitUintFragFn = nil;
        ctx->blitDepthMsFragFn = nil;
        ctx->blitDepthFragFn = nil;
        ctx->blitMsFragFn = nil;
        ctx->presentFragFn = nil;
        ctx->blitFragFn = nil;
        ctx->blitVertFn = nil;
        ctx->internalLib = nil;
        ctx->nearestSampler = nil;
        ctx->linearSampler = nil;
        ctx->dummySampler = nil;
        ctx->dummyTexture = nil;
        ctx->dummyTex1D = nil;
        ctx->dummyTex1DArray = nil;
        ctx->dummyTex2DArray = nil;
        ctx->dummyTex3D = nil;
        ctx->dummyTexCube = nil;
        ctx->dummyTexCubeArray = nil;
        ctx->dummyTex2DMs = nil;
        ctx->dummyTex2DMsArray = nil;
        ctx->dummyTexBuffer = nil;
        ctx->altDummyTexture = nil;
        ctx->altDummyTex1D = nil;
        ctx->altDummyTex1DArray = nil;
        ctx->altDummyTex2DArray = nil;
        ctx->altDummyTex3D = nil;
        ctx->altDummyTexCube = nil;
        ctx->altDummyTexCubeArray = nil;
        ctx->altDummyTex2DMs = nil;
        ctx->altDummyTex2DMsArray = nil;
        ctx->altDummyTexBuffer = nil;
        markBufferEmpty(ctx->zeroBuffer);
        ctx->zeroBuffer = nil;
        markBufferEmpty(ctx->visibilityBuffer);
        ctx->visibilityBuffer = nil;
        ctx->sharedEvent = nil;
        ctx->layer = nil;
        ctx->queue = nil;
        ctx->device = nil;
    }
    // Release worker compiler slots outside ctx->mutex using try_to_lock so a worker hung
    // inside Metal/MTLCompilerService can never deadlock or stall device destruction.
    long remainingCtxRefs = 0;
    @autoreleasepool {
        for (auto &slot : m4SlotsToRelease) {
            if (!slot) continue;
            {
                std::unique_lock<std::mutex> libLk(slot->libMutex, std::try_to_lock);
                if (libLk.owns_lock()) {
                    slot->libCompiler = nil;
                }
            }
            {
                std::unique_lock<std::mutex> capLk(slot->captureMutex, std::try_to_lock);
                if (capLk.owns_lock()) {
                    slot->captureCompiler = nil;
                    slot->serializer = nil;
                    slot->capturedPsoHashes.clear();
                    slot->harvestedCount.store(0u, std::memory_order_release);
                }
            }
        }
        m4SlotsToRelease.clear();
        remainingCtxRefs = ctxSp.use_count() - 1;
        ctxSp.reset();
    }
    malloc_zone_pressure_relief(nullptr, 0);
    if (mtlDevForLog) {
        const uint64_t allocAfter = static_cast<uint64_t>([mtlDevForLog currentAllocatedSize]);
        const double beforeMiB = static_cast<double>(allocBefore) / 1048576.0;
        const double afterMiB = static_cast<double>(allocAfter) / 1048576.0;
        NSLog(@"[RewindBoxMetalRHI] device_destroy: mtlAllocated before=%.1f MiB after=%.1f MiB (freed=%.1f MiB) remainingCtxRefs=%ld",
              beforeMiB,
              afterMiB,
              beforeMiB - afterMiB,
              remainingCtxRefs);
    }
}

rbx_metal_status_t rbx_metal_device_set_layer(
    rbx_metal_device_t device,
    void *ca_metal_layer) {
    std::shared_ptr<rbx_metal::DeviceContext> ctxSp = rbx_metal::AcquireDevice(device);
    rbx_metal::DeviceContext *ctx = ctxSp.get();
    if (!ctx) {
        return RBX_METAL_ERR_NO_DEVICE;
    }
    std::lock_guard<std::mutex> lock(ctx->mutex);
    ConfigureLayerLocked(ctx, ca_metal_layer);
    return RBX_METAL_OK;
}

rbx_metal_status_t rbx_metal_device_resize_layer(
    rbx_metal_device_t device,
    uint32_t width,
    uint32_t height,
    float contents_scale) {
    if (width == 0 || height == 0 || !std::isfinite(contents_scale) || contents_scale <= 0.0f) {
        return RBX_METAL_ERR_INVALID_ARG;
    }
    std::shared_ptr<rbx_metal::DeviceContext> ctxSp = rbx_metal::AcquireDevice(device);
    rbx_metal::DeviceContext *ctx = ctxSp.get();
    if (!ctx) {
        return RBX_METAL_ERR_NO_DEVICE;
    }
    CAMetalLayer *layer = nil;
    {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        layer = ctx->layer;
    }
    if (!layer) {
        return RBX_METAL_ERR_LAYER;
    }
    CGFloat targetW = static_cast<CGFloat>(width);
    CGFloat targetH = static_cast<CGFloat>(height);
    CGFloat targetScale = static_cast<CGFloat>(contents_scale);
    auto applyResize = ^{
        if (std::fabs(static_cast<double>(layer.contentsScale - targetScale)) > 0.01) {
            layer.contentsScale = targetScale;
        }
        CGSize cur = layer.drawableSize;
        if (std::fabs(static_cast<double>(cur.width - targetW)) >= 0.5 ||
            std::fabs(static_cast<double>(cur.height - targetH)) >= 0.5) {
            layer.drawableSize = CGSizeMake(targetW, targetH);
        }
    };
    if ([NSThread isMainThread]) {
        applyResize();
    } else {
        dispatch_async(dispatch_get_main_queue(), applyResize);
    }
    return RBX_METAL_OK;
}

rbx_metal_status_t rbx_metal_device_present_clear_probe(
    rbx_metal_device_t device,
    float r,
    float g,
    float b,
    float a) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) {
        return RBX_METAL_ERR_NO_DEVICE;
    }
    @autoreleasepool {
        bool useM4 = false;
        id<MTLCommandQueue> queue = nil;
        CAMetalLayer *layer = nil;
        {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
            useM4 = ctx->useMetal4Commands;
            queue = ctx->queue;
            layer = ctx->layer;
            if (useM4 && layer) {
                bool ok = rbx_metal::EncodeMetal4ClearProbeLocked(ctx, layer, r, g, b, a);
                rbx_metal::UpdatePeakAllocated(ctx);
                return ok ? RBX_METAL_OK : RBX_METAL_ERR_INTERNAL;
            }
        }
        if (!queue) {
            return RBX_METAL_ERR_NO_DEVICE;
        }
        if (!layer) {
            return RBX_METAL_ERR_LAYER;
        }
        id<CAMetalDrawable> drawable = [layer nextDrawable];
        if (!drawable) {
            return RBX_METAL_ERR_LAYER;
        }
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = drawable.texture;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(r, g, b, a);

        id<MTLCommandBuffer> cmd = [queue commandBuffer];
        if (!cmd) {
            return RBX_METAL_ERR_INTERNAL;
        }
        id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:pass];
        if (!enc) {
            return RBX_METAL_ERR_INTERNAL;
        }
        [enc endEncoding];
        [cmd presentDrawable:drawable];
        [cmd commit];
        [cmd waitUntilCompleted];
        rbx_metal::UpdatePeakAllocated(ctx);
        return cmd.status == MTLCommandBufferStatusCompleted ? RBX_METAL_OK : RBX_METAL_ERR_INTERNAL;
    }
}

} // extern "C"
