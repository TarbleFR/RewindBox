// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Precompiled Metal 3.0 Nintendo DS 3D Hardware Renderer shaders (DesmumeMetalCore).
// Implements the full DS 3D pipeline on Apple Silicon TBDR GPU:
//   - Perspective-correct Z-buffer and W-buffer depth calculation
//   - 1-MRT fast path when Edge Marking and Fog are inactive (halves TBDR tile color SRAM)
//   - Compact 32-byte vertex format and FP16 (half4) fragment shading ALU
//   - All 4 DS polygon modes: Modulate, Decal, Toon/Highlight (32-entry table), Shadow
//   - Alpha test & translucent polygon blending semantics
//   - Rear-plane ClearImage (color + 24-bit depth + fog flag)
//   - Hardware Edge Marking pass (8-color edge table + PolyID / depth neighborhood)
//   - Hardware Distance Fog pass (32-entry density table, dedicated Fog-only lean kernel)
//   - Fast GPU RGBA8888 -> RGBA5551 conversion for direct DS Display Capture (DISPCAPCNT)

#include <metal_stdlib>
using namespace metal;

struct Nds3DVertex {
    float4 position;    // offset  0: Clip space (x, y, z, w) from DeSmuME GE
    float2 texCoord;    // offset 16: Pre-normalized UV (u/texW, v/texH)
    uchar4 color;       // offset 24: Vertex color RGB [0..255], poly alpha [0..255]
    uint   polyFlags;   // offset 28: Bit-packed per-polygon flags (32-byte stride):
                        //   0..5  : polyID (6 bits)
                        //   6..7  : polyMode (0=Modulate, 1=Decal, 2=Toon/Highlight, 3=Shadow)
                        //   8     : enableTexture
                        //   9     : enableFog
                        //   10    : isWireframe
                        //   11    : depthEqualTest
                        //   12    : singleBitAlpha
                        //   13    : drawOpaquePass (1=opaque only, 0=translucent only, 2=all)
                        //   14    : drawAllPass (bypass opaque/translucent split)
                        //   15..16: wrapMode S (0=clamp, 1=repeat, 2=mirror)
                        //   17..18: wrapMode T (0=clamp, 1=repeat, 2=mirror)
                        //   19    : noShadowCast (skip triangle in sun shadow depth pass)
                        //   20    : isReceiver (enhanced lighting receiver)
                        //   21    : doubleSided (two-sided lighting normal flip)
                        //   22    : isBillboard (volumetric billboard normal)
                        //   23    : noCastShadowRecv (skip cast sun shadow/tint on backdrop)
                        //   24    : isActor (character/NPC/monster target for MXAO & dynamic shadows)
};

struct Nds3DFrameUniforms {
    uint   enableTexturing;
    uint   enableAlphaTest;
    uint   enableFog;
    uint   enableFogAlphaOnly;
    uint   enableEdgeMark;
    uint   shadingMode;      // 0=Toon, 1=Highlight
    uint   useWBuffer;       // 0=Z-buffer, 1=W-buffer
    uint   clearPolyID;
    float  alphaTestRef;     // [0..1]
    float  clearDepth;       // [0..1]
    float  fogOffset;        // [0..1]
    float  fogStep;          // step per entry in [0..1]
    uint   fbWidth;
    uint   fbHeight;
    uint   texSmoothing;     // 0=nearest, 1=linear
    uint   write5551;        // 0=skip RGBA5551 copy, 1=write RGBA5551 for DISPCAPCNT
    float4 fogColor;
    float4 toonTable[32];
    float4 edgeColor[8];
    float  fogDensity[32];
    float4 jitterNdc;        // xy = clip-space subpixel Halton jitter (2*jx/renderW, -2*jy/renderH) for MetalFX Temporal
};

struct Nds3DVOut {
    float4 position [[position, invariant]];
    float2 texCoord;
    half4  color;
    float  clipW;
    uint   polyFlags [[flat]];
};

// 2-MRT outputs (EdgeMark or Fog active)
struct Nds3DFragOut {
    half4 color    [[color(0)]];
    half4 polyInfo [[color(1)]]; // r=polyID/63, g=isWireframe, b=enableFog, a=isOpaque?1:0
    float depthOut [[depth(any)]];
};

// Early-Z / HSR-preserving 2-MRT output for standard Z-buffer rendering (useWBuffer == 0):
// omitting [[depth(any)]] allows Apple Silicon TBDR to reject occluded fragments in hardware.
struct Nds3DFragOutZBuf {
    half4 color    [[color(0)]];
    half4 polyInfo [[color(1)]];
};

// 1-MRT output with explicit depth (W-buffer / ClearImage when EdgeMark & Fog are inactive)
struct Nds3DFragOut1Mrt {
    half4 color    [[color(0)]];
    float depthOut [[depth(any)]];
};

vertex Nds3DVOut nds3d_geometry_vertex(uint vid [[vertex_id]],
                                       const device Nds3DVertex* verts [[buffer(0)]],
                                       constant Nds3DFrameUniforms& u [[buffer(3)]]) {
    const Nds3DVertex v = verts[vid];
    Nds3DVOut o;
    // Map OpenGL-style clip Z [-w, +w] directly to Metal clip Z [0, +w] while
    // keeping +Y upward (Metal renders +Y to top row y=0, matching DeSmuME top-down memory!).
    float4 pos = float4(v.position.x, v.position.y, 0.5f * (v.position.z + v.position.w), v.position.w);
    if (u.jitterNdc.x != 0.0f || u.jitterNdc.y != 0.0f) {
        pos.x += u.jitterNdc.x * pos.w;
        pos.y += u.jitterNdc.y * pos.w;
    }
    o.position = pos;
    o.texCoord = v.texCoord;
    o.color = half4(float4(v.color) * (1.0f / 255.0f));
    o.clipW = v.position.w;
    o.polyFlags = v.polyFlags;
    return o;
}

static inline float wrap_coord(float c, uint mode) {
    if (mode == 0u) return clamp(c, 0.0f, 1.0f);
    if (mode == 1u) return fract(c);
    // Mirrored repeat
    const float t = c * 0.5f;
    const float f = fract(t) * 2.0f;
    return (f > 1.0f) ? (2.0f - f) : f;
}

static inline float compute_nds3d_depth(Nds3DVOut in, constant Nds3DFrameUniforms& u) {
    const bool depthEqual = ((in.polyFlags >> 11u) & 1u) != 0u;
    const float d = (u.useWBuffer != 0u)
                        ? clamp((4096.0f * max(in.clipW, 0.0f)) / 16777215.0f, 0.0f, 1.0f)
                        : clamp((floor(clamp(in.position.z, 0.0f, 1.0f) * 4194303.0f) * 4.0f) / 16777215.0f, 0.0f, 1.0f);
    if (depthEqual) {
        return max(0.0f, d - (512.0f / 16777215.0f));
    }
    return d;
}

static inline half4 make_poly_info(uint polyFlags, half alpha) {
    const uint polyID = (polyFlags >> 0u) & 0x3Fu;
    const bool polyEnableFog = ((polyFlags >> 9u) & 1u) != 0u;
    const bool isWireframe = ((polyFlags >> 10u) & 1u) != 0u;
    // alpha = 1.0 for opaque fragments, 0.0 for translucent fragments so colorAttachments[1]
    // SrcAlpha/OneMinusSrcAlpha blending preserves underlying opaque polyID (no edge-mark rings on shadows).
    return half4(half(float(polyID) / 63.0f),
                 isWireframe ? 1.0h : 0.0h,
                 polyEnableFog ? 1.0h : 0.0h,
                 (alpha > 0.998h) ? 1.0h : 0.0h);
}

static inline half4 shade_nds3d_color(Nds3DVOut in,
                                      texture2d<half, access::sample> tex,
                                      constant Nds3DFrameUniforms& u) {
    const uint polyMode       = (in.polyFlags >> 6u) & 0x03u;
    const bool polyEnableTex  = ((in.polyFlags >> 8u) & 1u) != 0u;
    const bool singleBitAlpha = ((in.polyFlags >> 12u) & 1u) != 0u;
    const uint wrapS          = (in.polyFlags >> 15u) & 0x03u;
    const uint wrapT          = (in.polyFlags >> 17u) & 0x03u;

    half4 texColor = half4(1.0h);
    if (u.enableTexturing != 0u && polyEnableTex) {
        const float2 uv = float2(wrap_coord(in.texCoord.x, wrapS),
                                 wrap_coord(in.texCoord.y, wrapT));
        if (u.texSmoothing != 0u) {
            constexpr sampler sLin(coord::normalized, address::clamp_to_edge, filter::linear);
            texColor = tex.sample(sLin, uv);
            if (singleBitAlpha) {
                if (texColor.a < 0.5h) {
                    texColor.a = 0.0h;
                } else {
                    texColor.rgb = texColor.rgb / texColor.a;
                    texColor.a = 1.0h;
                }
            }
        } else {
            constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);
            texColor = tex.sample(sNear, uv);
        }
    }

    half4 outCol = texColor * in.color;
    if (polyMode == 1u) {
        // Decal mode
        if (u.enableTexturing != 0u && polyEnableTex) {
            outCol.rgb = mix(in.color.rgb, texColor.rgb, texColor.a);
        } else {
            outCol.rgb = in.color.rgb;
        }
        outCol.a = in.color.a;
    } else if (polyMode == 2u) {
        // Toon / Highlight shading
        const uint toonIdx = clamp(uint(in.color.r * 31.0h + 0.5h), 0u, 31u);
        const half3 toonCol = half3(u.toonTable[toonIdx].rgb);
        if (u.shadingMode != 0u) {
            outCol.rgb = min(texColor.rgb * in.color.r + toonCol, half3(1.0h));
        } else {
            outCol.rgb = texColor.rgb * toonCol;
        }
    } else if (polyMode == 3u) {
        // Shadow polygon
        outCol = in.color;
    }
    return outCol;
}

static inline half4 shade_nds3d_opaque_color(Nds3DVOut in,
                                             texture2d<half, access::sample> tex,
                                             constant Nds3DFrameUniforms& u) {
    const uint polyMode      = (in.polyFlags >> 6u) & 0x03u;
    const bool polyEnableTex = ((in.polyFlags >> 8u) & 1u) != 0u;
    const uint wrapS         = (in.polyFlags >> 15u) & 0x03u;
    const uint wrapT         = (in.polyFlags >> 17u) & 0x03u;

    half4 texColor = half4(1.0h);
    if (u.enableTexturing != 0u && polyEnableTex) {
        const float2 uv = float2(wrap_coord(in.texCoord.x, wrapS),
                                 wrap_coord(in.texCoord.y, wrapT));
        if (u.texSmoothing != 0u) {
            constexpr sampler sLinMip(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
            const float2 ddx = dfdx(in.texCoord) * 0.72f;
            const float2 ddy = dfdy(in.texCoord) * 0.72f;
            texColor = tex.sample(sLinMip, uv, gradient2d(ddx, ddy));
        } else {
            constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);
            texColor = tex.sample(sNear, uv);
        }
    }

    half3 outRgb = texColor.rgb * in.color.rgb;
    if (polyMode == 1u) {
        if (u.enableTexturing != 0u && polyEnableTex) {
            outRgb = mix(in.color.rgb, texColor.rgb, texColor.a);
        } else {
            outRgb = in.color.rgb;
        }
    } else if (polyMode == 2u) {
        const uint toonIdx = clamp(uint(in.color.r * 31.0h + 0.5h), 0u, 31u);
        const half3 toonCol = half3(u.toonTable[toonIdx].rgb);
        if (u.shadingMode != 0u) {
            outRgb = min(texColor.rgb * in.color.r + toonCol, half3(1.0h));
        } else {
            outRgb = texColor.rgb * toonCol;
        }
    }
    return half4(clamp(outRgb, half3(0.0h), half3(1.0h)), 1.0h);
}

// ============================================================================
// 2-MRT Geometry & Shadow Shaders (EdgeMark or Fog active)
// ============================================================================

fragment Nds3DFragOut nds3d_geometry_fragment(Nds3DVOut in [[stage_in]],
                                              texture2d<half, access::sample> tex [[texture(0)]],
                                              constant Nds3DFrameUniforms& u [[buffer(0)]]) {
    const half4 outCol = shade_nds3d_color(in, tex, u);
    if (outCol.a < 0.001h) {
        discard_fragment();
    }
    // DS hardware alpha test discards strictly below ALPHA_TEST_REF (shaderOutput.a < alphaTestRef).
    if (u.enableAlphaTest != 0u && (float(outCol.a) + 1e-3f) < u.alphaTestRef) {
        discard_fragment();
    }

    Nds3DFragOut out;
    out.color = clamp(outCol, half4(0.0h), half4(1.0h));
    out.polyInfo = make_poly_info(in.polyFlags, outCol.a);
    out.depthOut = compute_nds3d_depth(in, u);
    return out;
}

// Hardware Z-buffer variant (useWBuffer == 0): uses rasterizer clip depth directly so Apple
// Silicon TBDR keeps hardware Early-Z and HSR active at 10x (2560x1920).
fragment Nds3DFragOutZBuf nds3d_geometry_fragment_zbuf(Nds3DVOut in [[stage_in]],
                                                       texture2d<half, access::sample> tex [[texture(0)]],
                                                       constant Nds3DFrameUniforms& u [[buffer(0)]]) {
    const half4 outCol = shade_nds3d_color(in, tex, u);
    if (outCol.a < 0.001h) {
        discard_fragment();
    }
    if (u.enableAlphaTest != 0u && (float(outCol.a) + 1e-3f) < u.alphaTestRef) {
        discard_fragment();
    }

    Nds3DFragOutZBuf out;
    out.color = clamp(outCol, half4(0.0h), half4(1.0h));
    out.polyInfo = make_poly_info(in.polyFlags, outCol.a);
    return out;
}

// Solid opaque Z-buffer variant (no discard_fragment(), no [[depth(any)]]):
// unlocks true Apple Silicon TBDR Hidden Surface Removal (HSR) and hardware Early-Z
// for solid opaque polygons (untextured, Decal, or verified alpha==255 textures).
fragment Nds3DFragOutZBuf nds3d_geometry_fragment_zbuf_opaque(Nds3DVOut in [[stage_in]],
                                                              texture2d<half, access::sample> tex [[texture(0)]],
                                                              constant Nds3DFrameUniforms& u [[buffer(0)]]) {
    Nds3DFragOutZBuf out;
    out.color = shade_nds3d_opaque_color(in, tex, u);
    out.polyInfo = make_poly_info(in.polyFlags, 1.0h);
    return out;
}

// Stencil-only shadow volume fragment pass (passes 1..4 of DS POLYGON_MODE_SHADOW):
// skips texturing and alpha discard so shadow mask polygons (polyID == 0, any alpha)
// update stencil bit 0x80 with exact DS depth calculation, while color writes are masked off.
fragment Nds3DFragOut nds3d_shadow_stencil_fragment(Nds3DVOut in [[stage_in]],
                                                    constant Nds3DFrameUniforms& u [[buffer(0)]]) {
    Nds3DFragOut out;
    out.color = half4(0.0h);
    out.polyInfo = half4(0.0h);
    out.depthOut = compute_nds3d_depth(in, u);
    return out;
}

fragment Nds3DFragOutZBuf nds3d_shadow_stencil_fragment_zbuf() {
    Nds3DFragOutZBuf out;
    out.color = half4(0.0h);
    out.polyInfo = half4(0.0h);
    return out;
}

// ============================================================================
// 1-MRT Fast Geometry & Shadow Shaders (EdgeMark & Fog inactive: NO color(1))
// ============================================================================

fragment Nds3DFragOut1Mrt nds3d_geometry_fragment_1mrt(Nds3DVOut in [[stage_in]],
                                                       texture2d<half, access::sample> tex [[texture(0)]],
                                                       constant Nds3DFrameUniforms& u [[buffer(0)]]) {
    const half4 outCol = shade_nds3d_color(in, tex, u);
    if (outCol.a < 0.001h) {
        discard_fragment();
    }
    if (u.enableAlphaTest != 0u && (float(outCol.a) + 1e-3f) < u.alphaTestRef) {
        discard_fragment();
    }

    Nds3DFragOut1Mrt out;
    out.color = clamp(outCol, half4(0.0h), half4(1.0h));
    out.depthOut = compute_nds3d_depth(in, u);
    return out;
}

fragment half4 nds3d_geometry_fragment_zbuf_1mrt(Nds3DVOut in [[stage_in]],
                                                 texture2d<half, access::sample> tex [[texture(0)]],
                                                 constant Nds3DFrameUniforms& u [[buffer(0)]]) {
    const half4 outCol = shade_nds3d_color(in, tex, u);
    if (outCol.a < 0.001h) {
        discard_fragment();
    }
    if (u.enableAlphaTest != 0u && (float(outCol.a) + 1e-3f) < u.alphaTestRef) {
        discard_fragment();
    }
    return clamp(outCol, half4(0.0h), half4(1.0h));
}

fragment half4 nds3d_geometry_fragment_zbuf_opaque_1mrt(Nds3DVOut in [[stage_in]],
                                                        texture2d<half, access::sample> tex [[texture(0)]],
                                                        constant Nds3DFrameUniforms& u [[buffer(0)]]) {
    return shade_nds3d_opaque_color(in, tex, u);
}

fragment Nds3DFragOut1Mrt nds3d_shadow_stencil_fragment_1mrt(Nds3DVOut in [[stage_in]],
                                                             constant Nds3DFrameUniforms& u [[buffer(0)]]) {
    Nds3DFragOut1Mrt out;
    out.color = half4(0.0h);
    out.depthOut = compute_nds3d_depth(in, u);
    return out;
}

fragment half4 nds3d_shadow_stencil_fragment_zbuf_1mrt() {
    return half4(0.0h);
}

// ============================================================================
// ClearImage Fullscreen Pass (writes rear-plane RGBA + Depth [+ PolyInfo in 2-MRT])
// ============================================================================

struct Nds3DFullOut {
    float4 pos [[position]];
    float2 uv;
};

vertex Nds3DFullOut nds3d_fullscreen_vertex(uint vid [[vertex_id]]) {
    Nds3DFullOut o;
    const float2 p = float2((vid == 1u) ? 3.0f : -1.0f, (vid == 2u) ? 3.0f : -1.0f);
    o.pos = float4(p, 0.0f, 1.0f);
    o.uv = float2((p.x + 1.0f) * 0.5f, (1.0f - p.y) * 0.5f);
    return o;
}

fragment Nds3DFragOut nds3d_clear_image_fragment(
    Nds3DFullOut in [[stage_in]],
    texture2d<half,  access::sample> clearColorTex [[texture(0)]],
    texture2d<float, access::sample> clearDepthTex [[texture(1)]],
    texture2d<half,  access::sample> clearFogTex   [[texture(2)]],
    constant Nds3DFrameUniforms& u [[buffer(0)]]) {
    constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);
    Nds3DFragOut out;
    out.color = clearColorTex.sample(sNear, in.uv);
    out.depthOut = clamp(clearDepthTex.sample(sNear, in.uv).r, 0.0f, 1.0f);
    const half fogBit = clearFogTex.sample(sNear, in.uv).r;
    out.polyInfo = half4(half(float(u.clearPolyID) / 63.0f), 0.0h, fogBit > 0.5h ? 1.0h : 0.0h, 1.0h);
    return out;
}

fragment Nds3DFragOut1Mrt nds3d_clear_image_fragment_1mrt(
    Nds3DFullOut in [[stage_in]],
    texture2d<half,  access::sample> clearColorTex [[texture(0)]],
    texture2d<float, access::sample> clearDepthTex [[texture(1)]]) {
    constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);
    Nds3DFragOut1Mrt out;
    out.color = clearColorTex.sample(sNear, in.uv);
    out.depthOut = clamp(clearDepthTex.sample(sNear, in.uv).r, 0.0f, 1.0f);
    return out;
}

// ============================================================================
// Post-3D Compute Pass: Edge Marking + Distance Fog + Optional RGBA5551 Copy
// (Runs directly on Apple Silicon TBDR output before DeSmuME 2D composition)
// ============================================================================

static inline float compute_nds3d_fog_weight(float d0, constant Nds3DFrameUniforms& u) {
    float fogWeight = 0.0f;
    if (d0 <= u.fogOffset) {
        fogWeight = u.fogDensity[0];
    } else if (u.fogStep <= 1e-7f) {
        fogWeight = u.fogDensity[31];
    } else {
        const float fidx = (d0 - u.fogOffset) / u.fogStep;
        if (fidx >= 31.0f) {
            fogWeight = u.fogDensity[31];
        } else if (fidx <= 0.0f) {
            fogWeight = u.fogDensity[0];
        } else {
            const uint i0 = uint(floor(fidx));
            const uint i1 = min(i0 + 1u, 31u);
            fogWeight = mix(u.fogDensity[i0], u.fogDensity[i1], fract(fidx));
        }
    }
    return clamp(fogWeight, 0.0f, 1.0f);
}

static inline uchar2 pack_poly_info_tile(half4 info) {
    const uchar id = uchar(uint(float(info.r) * 63.0f + 0.5f));
    const uchar flags = ((info.g >= 0.5h) ? 1u : 0u) | ((info.b > 0.5h) ? 2u : 0u);
    return uchar2(id, flags);
}

kernel void nds3d_post_edgemark_fog(
    texture2d<half,  access::read>  inColor      [[texture(0)]],
    texture2d<half,  access::read>  inPolyInfo   [[texture(1)]],
    texture2d<float, access::read>  inDepth      [[texture(2)]],
    device uchar4*                  outColor8888 [[buffer(0)]],
    device ushort*                  outColor5551 [[buffer(1)]],
    constant Nds3DFrameUniforms&    u            [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]],
    uint2 lid [[thread_position_in_threadgroup]]) {
    // 18x18 threadgroup SRAM tile (648 B) caches polyID + wireframe/fog flags once per pixel
    // so 4-neighbor Edge Marking avoids 4x redundant DRAM polyInfo reads and skips 100% of
    // depth DRAM reads on the ~98-99% interior/sky pixels where id0 == nid.
    threadgroup uchar2 sPoly[18][18];
    const uint tx = lid.x + 1u;
    const uint ty = lid.y + 1u;
    const bool inBounds = (gid.x < u.fbWidth) && (gid.y < u.fbHeight);
    const bool needAux = (u.enableEdgeMark != 0u) || (u.enableFog != 0u);

    if (needAux) {
        if (inBounds) {
            sPoly[ty][tx] = pack_poly_info_tile(inPolyInfo.read(gid));
            if (u.enableEdgeMark != 0u) {
                if (lid.x == 0u && gid.x > 0u) {
                    sPoly[ty][0] = pack_poly_info_tile(inPolyInfo.read(uint2(gid.x - 1u, gid.y)));
                }
                if (lid.x == 15u && gid.x + 1u < u.fbWidth) {
                    sPoly[ty][17] = pack_poly_info_tile(inPolyInfo.read(uint2(gid.x + 1u, gid.y)));
                }
                if (lid.y == 0u && gid.y > 0u) {
                    sPoly[0][tx] = pack_poly_info_tile(inPolyInfo.read(uint2(gid.x, gid.y - 1u)));
                }
                if (lid.y == 15u && gid.y + 1u < u.fbHeight) {
                    sPoly[17][tx] = pack_poly_info_tile(inPolyInfo.read(uint2(gid.x, gid.y + 1u)));
                }
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    if (!inBounds) return;

    half4 col = inColor.read(gid);
    const uchar2 selfInfo = needAux ? sPoly[ty][tx] : uchar2(0u, 0u);
    bool hasD0 = false;
    float d0 = 0.0f;

    // 1. Hardware Edge Marking (Nintendo DS 4-neighbor PolyID & lazy depth check)
    if (u.enableEdgeMark != 0u && (selfInfo.y & 1u) == 0u) {
        const uint id0 = uint(selfInfo.x);
        bool mark = false;
        uint markId = id0;

        constexpr int2 kOffsets[4] = { int2(1, 0), int2(0, 1), int2(-1, 0), int2(0, -1) };
        for (int k = 0; k < 4 && !mark; ++k) {
            const int nx = int(gid.x) + kOffsets[k].x;
            const int ny = int(gid.y) + kOffsets[k].y;
            if (nx < 0 || ny < 0 || nx >= int(u.fbWidth) || ny >= int(u.fbHeight)) {
                if (id0 != u.clearPolyID) {
                    if (!hasD0) {
                        d0 = inDepth.read(gid).r;
                        hasD0 = true;
                    }
                    if (d0 < u.clearDepth) {
                        mark = true;
                        markId = id0;
                    }
                }
                continue;
            }
            const uchar2 nb = sPoly[int(ty) + kOffsets[k].y][int(tx) + kOffsets[k].x];
            if ((nb.y & 1u) != 0u) continue; // wireframe neighbor
            const uint nid = uint(nb.x);
            if (id0 == nid) continue;
            if (!hasD0) {
                d0 = inDepth.read(gid).r;
                hasD0 = true;
            }
            const float nd = inDepth.read(uint2(nx, ny)).r;
            if (d0 >= nd) {
                mark = true;
                markId = nid;
            }
        }

        if (mark) {
            const half3 ec = half3(u.edgeColor[(markId >> 3u) & 7u].rgb);
            col.rgb = mix(col.rgb, ec, 0.5h);
        }
    }

    // 2. Hardware Distance Fog
    if (u.enableFog != 0u && (selfInfo.y & 2u) != 0u) {
        if (!hasD0) {
            d0 = inDepth.read(gid).r;
            hasD0 = true;
        }
        const half fogWeight = half(compute_nds3d_fog_weight(d0, u));
        if (u.enableFogAlphaOnly != 0u) {
            col.a = mix(col.a, half(u.fogColor.a), fogWeight);
        } else {
            col = mix(col, half4(u.fogColor), fogWeight);
        }
    }

    // Write directly to shared UMA FragmentColor buffer (RGBA8888: r, g, b, a)
    const uint idx = gid.y * u.fbWidth + gid.x;
    const uint4 q = uint4(clamp(col, half4(0.0h), half4(1.0h)) * 255.0h + 0.5h);
    outColor8888[idx] = uchar4(q);

    // Optional RGBA5551 output (bit 15 = alpha != 0) for direct 3D Display Capture
    if (u.write5551 != 0u && outColor5551 != nullptr) {
        const ushort r5 = ushort(q.r >> 3u);
        const ushort g5 = ushort(q.g >> 3u);
        const ushort b5 = ushort(q.b >> 3u);
        const ushort a1 = (q.a > 0u) ? 0x8000u : 0x0000u;
        outColor5551[idx] = a1 | (b5 << 10u) | (g5 << 5u) | r5;
    }
}

// GPU-Direct Edge Marking + Distance Fog variant: writes directly to a private compressed
// MTLTexture so GPU-Direct 2D+3D composition never touches the 19.66 MiB UMA CPU readback buffer.
kernel void nds3d_post_edgemark_fog_tex(
    texture2d<half,  access::read>  inColor    [[texture(0)]],
    texture2d<half,  access::read>  inPolyInfo [[texture(1)]],
    texture2d<float, access::read>  inDepth    [[texture(2)]],
    texture2d<half,  access::write> outColor   [[texture(3)]],
    constant Nds3DFrameUniforms&    u          [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]],
    uint2 lid [[thread_position_in_threadgroup]]) {
    threadgroup uchar2 sPoly[18][18];
    const uint tx = lid.x + 1u;
    const uint ty = lid.y + 1u;
    const bool inBounds = (gid.x < u.fbWidth) && (gid.y < u.fbHeight);
    const bool needAux = (u.enableEdgeMark != 0u) || (u.enableFog != 0u);

    if (needAux) {
        if (inBounds) {
            sPoly[ty][tx] = pack_poly_info_tile(inPolyInfo.read(gid));
            if (u.enableEdgeMark != 0u) {
                if (lid.x == 0u && gid.x > 0u) {
                    sPoly[ty][0] = pack_poly_info_tile(inPolyInfo.read(uint2(gid.x - 1u, gid.y)));
                }
                if (lid.x == 15u && gid.x + 1u < u.fbWidth) {
                    sPoly[ty][17] = pack_poly_info_tile(inPolyInfo.read(uint2(gid.x + 1u, gid.y)));
                }
                if (lid.y == 0u && gid.y > 0u) {
                    sPoly[0][tx] = pack_poly_info_tile(inPolyInfo.read(uint2(gid.x, gid.y - 1u)));
                }
                if (lid.y == 15u && gid.y + 1u < u.fbHeight) {
                    sPoly[17][tx] = pack_poly_info_tile(inPolyInfo.read(uint2(gid.x, gid.y + 1u)));
                }
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    if (!inBounds) return;

    half4 col = inColor.read(gid);
    const uchar2 selfInfo = needAux ? sPoly[ty][tx] : uchar2(0u, 0u);
    bool hasD0 = false;
    float d0 = 0.0f;

    if (u.enableEdgeMark != 0u && (selfInfo.y & 1u) == 0u) {
        const uint id0 = uint(selfInfo.x);
        bool mark = false;
        uint markId = id0;

        constexpr int2 kOffsets[4] = { int2(1, 0), int2(0, 1), int2(-1, 0), int2(0, -1) };
        for (int k = 0; k < 4 && !mark; ++k) {
            const int nx = int(gid.x) + kOffsets[k].x;
            const int ny = int(gid.y) + kOffsets[k].y;
            if (nx < 0 || ny < 0 || nx >= int(u.fbWidth) || ny >= int(u.fbHeight)) {
                if (id0 != u.clearPolyID) {
                    if (!hasD0) {
                        d0 = inDepth.read(gid).r;
                        hasD0 = true;
                    }
                    if (d0 < u.clearDepth) {
                        mark = true;
                        markId = id0;
                    }
                }
                continue;
            }
            const uchar2 nb = sPoly[int(ty) + kOffsets[k].y][int(tx) + kOffsets[k].x];
            if ((nb.y & 1u) != 0u) continue;
            const uint nid = uint(nb.x);
            if (id0 == nid) continue;
            if (!hasD0) {
                d0 = inDepth.read(gid).r;
                hasD0 = true;
            }
            const float nd = inDepth.read(uint2(nx, ny)).r;
            if (d0 >= nd) {
                mark = true;
                markId = nid;
            }
        }

        if (mark) {
            const half3 ec = half3(u.edgeColor[(markId >> 3u) & 7u].rgb);
            col.rgb = mix(col.rgb, ec, 0.5h);
        }
    }

    if (u.enableFog != 0u && (selfInfo.y & 2u) != 0u) {
        if (!hasD0) {
            d0 = inDepth.read(gid).r;
            hasD0 = true;
        }
        const half fogWeight = half(compute_nds3d_fog_weight(d0, u));
        if (u.enableFogAlphaOnly != 0u) {
            col.a = mix(col.a, half(u.fogColor.a), fogWeight);
        } else {
            col = mix(col, half4(u.fogColor), fogWeight);
        }
    }

    outColor.write(clamp(col, half4(0.0h), half4(1.0h)), gid);
}

// Lean Fog-only GPU-Direct kernel (enableFog != 0 && enableEdgeMark == 0):
// omits 4-neighbor EdgeMark code/registers and skips depth DRAM reads on non-fogged pixels.
kernel void nds3d_post_fog_only_tex(
    texture2d<half,  access::read>  inColor    [[texture(0)]],
    texture2d<half,  access::read>  inPolyInfo [[texture(1)]],
    texture2d<float, access::read>  inDepth    [[texture(2)]],
    texture2d<half,  access::write> outColor   [[texture(3)]],
    constant Nds3DFrameUniforms&    u          [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= u.fbWidth || gid.y >= u.fbHeight) return;

    half4 col = inColor.read(gid);
    if (inPolyInfo.read(gid).b > 0.5h) {
        const float d0 = inDepth.read(gid).r;
        const half fogWeight = half(compute_nds3d_fog_weight(d0, u));
        if (u.enableFogAlphaOnly != 0u) {
            col.a = mix(col.a, half(u.fogColor.a), fogWeight);
        } else {
            col = mix(col, half4(u.fogColor), fogWeight);
        }
    }

    outColor.write(clamp(col, half4(0.0h), half4(1.0h)), gid);
}

// Lean Fog-only CPU-readback kernel (enableFog != 0 && enableEdgeMark == 0).
kernel void nds3d_post_fog_only(
    texture2d<half,  access::read>  inColor      [[texture(0)]],
    texture2d<half,  access::read>  inPolyInfo   [[texture(1)]],
    texture2d<float, access::read>  inDepth      [[texture(2)]],
    device uchar4*                  outColor8888 [[buffer(0)]],
    device ushort*                  outColor5551 [[buffer(1)]],
    constant Nds3DFrameUniforms&    u            [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= u.fbWidth || gid.y >= u.fbHeight) return;

    half4 col = inColor.read(gid);
    if (inPolyInfo.read(gid).b > 0.5h) {
        const float d0 = inDepth.read(gid).r;
        const half fogWeight = half(compute_nds3d_fog_weight(d0, u));
        if (u.enableFogAlphaOnly != 0u) {
            col.a = mix(col.a, half(u.fogColor.a), fogWeight);
        } else {
            col = mix(col, half4(u.fogColor), fogWeight);
        }
    }

    const uint idx = gid.y * u.fbWidth + gid.x;
    const uint4 q = uint4(clamp(col, half4(0.0h), half4(1.0h)) * 255.0h + 0.5h);
    outColor8888[idx] = uchar4(q);

    if (u.write5551 != 0u && outColor5551 != nullptr) {
        const ushort r5 = ushort(q.r >> 3u);
        const ushort g5 = ushort(q.g >> 3u);
        const ushort b5 = ushort(q.b >> 3u);
        const ushort a1 = (q.a > 0u) ? 0x8000u : 0x0000u;
        outColor5551[idx] = a1 | (b5 << 10u) | (g5 << 5u) | r5;
    }
}

// Ultra-fast 4-pixels-per-thread copy when Edge Marking & Fog are both disabled:
// avoids reading polyInfoTex_ & depthTex_ (-39.3 MiB DRAM reads at 10x) and coalesces
// 4x uchar4 writes into 128-bit stores.
kernel void nds3d_post_copy_fast(
    texture2d<half, access::read> inColor      [[texture(0)]],
    device uchar4*                outColor8888 [[buffer(0)]],
    device ushort*                outColor5551 [[buffer(1)]],
    constant Nds3DFrameUniforms&  u            [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]) {
    const uint x0 = gid.x * 4u;
    const uint y = gid.y;
    if (y >= u.fbHeight || x0 >= u.fbWidth) return;

    const uint baseIdx = y * u.fbWidth + x0;
    const bool write16 = (u.write5551 != 0u && outColor5551 != nullptr);
    const uint count = min(4u, u.fbWidth - x0);
    for (uint k = 0u; k < count; ++k) {
        const half4 c = inColor.read(uint2(x0 + k, y));
        const uint4 q = uint4(clamp(c, half4(0.0h), half4(1.0h)) * 255.0h + 0.5h);
        outColor8888[baseIdx + k] = uchar4(q);
        if (write16) {
            const ushort r5 = ushort(q.r >> 3u);
            const ushort g5 = ushort(q.g >> 3u);
            const ushort b5 = ushort(q.b >> 3u);
            const ushort a1 = (q.a > 0u) ? 0x8000u : 0x0000u;
            outColor5551[baseIdx + k] = a1 | (b5 << 10u) | (g5 << 5u) | r5;
        }
    }
}

// ============================================================================
// GPU Compute xBRZ 2x / 4x Texture Upscaler (runs once per cached 3D texture)
// Authentic perceptual YCbCr + alpha-aware 5x5 edge-directed xBRZ with
// premultiplied alpha blending (zero dark cutout halos) and 1-bit alpha snap.
// ============================================================================

struct Nds3DXbrzParams {
    uint srcW;
    uint srcH;
    uint singleBitAlpha;
    uint filterMode; // 0 = xBRZ fallback, 2 = Anime4K HD
};

static inline half4 xbrz_load_px(const device uchar4* src, int x, int y, int w, int h) {
    const int cx = clamp(x, 0, w - 1);
    const int cy = clamp(y, 0, h - 1);
    return half4(float4(src[uint(cy) * uint(w) + uint(cx)]) * (1.0f / 255.0f));
}

static inline float xbrz_color_dist(half4 a, half4 b) {
    const float da = abs(float(a.a) - float(b.a));
    // Keep fully transparent pixels strictly separate from opaque ones so cutout edges never bleed.
    if ((a.a < 0.004h) != (b.a < 0.004h)) {
        return 1.5f + da;
    }
    if (a.a < 0.004h && b.a < 0.004h) {
        return 0.0f;
    }
    const float3 d = float3(a.rgb) - float3(b.rgb);
    const float y  =  0.2627f * d.r + 0.6780f * d.g + 0.0593f * d.b;
    const float cb = (d.b - y) * 0.5315f;
    const float cr = (d.r - y) * 0.6781f;
    return sqrt(y * y + cb * cb + cr * cr) + da * 1.25f;
}

static inline bool xbrz_color_eq(half4 a, half4 b) {
    return xbrz_color_dist(a, b) < (30.0f / 255.0f);
}

static inline half4 xbrz_blend_px(half4 dst, half4 src, half w, bool singleBitAlpha) {
    if (w <= 0.001h) return dst;
    if (w >= 0.999h) return src;
    const half outA = mix(dst.a, src.a, w);
    if (outA < 0.004h) return half4(0.0h);
    const half3 premul = mix(dst.rgb * dst.a, src.rgb * src.a, w);
    const half3 rgb = clamp(premul / outA, half3(0.0h), half3(1.0h));
    if (singleBitAlpha) {
        return (outA >= 0.5h) ? half4(rgb, 1.0h) : half4(0.0h);
    }
    return half4(rgb, clamp(outA, 0.0h, 1.0h));
}

// Evaluates bottom-right corner blend mode of center pixel `e` in its rotated 5x5 frame:
//   0 = none, 1 = 45-deg diagonal, 2 = shallow 2:1, 3 = steep 2:1, 4 = shallow+steep, 5 = gentle corner
static inline uint xbrz_corner_mode(
    half4 b, half4 c,
    half4 d, half4 e, half4 f, half4 f4,
    half4 g, half4 h, half4 i, half4 i4,
    half4 h5, half4 i5) {
    if ((xbrz_color_eq(e, f) && xbrz_color_eq(h, i)) ||
        (xbrz_color_eq(e, h) && xbrz_color_eq(f, i))) {
        return 0u;
    }
    const float jg = xbrz_color_dist(f, b) + xbrz_color_dist(f, i4) +
                     xbrz_color_dist(h, d) + xbrz_color_dist(h, i5) +
                     4.0f * xbrz_color_dist(e, i);
    const float k  = xbrz_color_dist(e, c) + xbrz_color_dist(e, g) +
                     xbrz_color_dist(i, f4) + xbrz_color_dist(i, h5) +
                     4.0f * xbrz_color_dist(f, h);
    if (k >= jg) {
        return 0u;
    }
    const bool dominant = (jg > 3.6f * k);
    const bool doLine = dominant || (!xbrz_color_eq(e, f) && !xbrz_color_eq(e, h) &&
                                     !(xbrz_color_eq(f, b) && xbrz_color_eq(f, c)) &&
                                     !(xbrz_color_eq(h, d) && xbrz_color_eq(h, g)));
    if (!doLine) {
        return 5u;
    }
    const float distFG = xbrz_color_dist(f, g);
    const float distHC = xbrz_color_dist(h, c);
    const bool shallow = (2.2f * distFG <= distHC) && !xbrz_color_eq(e, g) && !xbrz_color_eq(d, g);
    const bool steep   = (2.2f * distHC <= distFG) && !xbrz_color_eq(e, c) && !xbrz_color_eq(b, c);
    if (shallow && steep) return 4u;
    if (shallow) return 2u;
    if (steep) return 3u;
    return 1u;
}

static inline void xbrz_blend_2x_cell(thread half4 out[2][2], uint rot, uint rr, uint cc,
                                      half4 px, half w, bool sba) {
    uint dr = rr;
    uint dc = cc;
    if (rot == 1u) { dr = 1u - cc; dc = rr; }
    else if (rot == 2u) { dr = 1u - rr; dc = 1u - cc; }
    else if (rot == 3u) { dr = cc; dc = 1u - rr; }
    out[dr][dc] = xbrz_blend_px(out[dr][dc], px, w, sba);
}

static inline void xbrz_apply_2x_corner(thread half4 out[2][2], uint rot, uint mode,
                                        half4 px, bool sba) {
    if (mode == 0u) return;
    if (mode == 5u) {
        xbrz_blend_2x_cell(out, rot, 1u, 1u, px, 0.212h, sba);
    } else if (mode == 1u) {
        xbrz_blend_2x_cell(out, rot, 1u, 1u, px, 0.5h, sba);
    } else if (mode == 2u) {
        xbrz_blend_2x_cell(out, rot, 1u, 1u, px, 0.75h, sba);
        xbrz_blend_2x_cell(out, rot, 1u, 0u, px, 0.25h, sba);
    } else if (mode == 3u) {
        xbrz_blend_2x_cell(out, rot, 1u, 1u, px, 0.75h, sba);
        xbrz_blend_2x_cell(out, rot, 0u, 1u, px, 0.25h, sba);
    } else {
        xbrz_blend_2x_cell(out, rot, 1u, 1u, px, 0.875h, sba);
        xbrz_blend_2x_cell(out, rot, 1u, 0u, px, 0.25h, sba);
        xbrz_blend_2x_cell(out, rot, 0u, 1u, px, 0.25h, sba);
    }
}

static inline void xbrz_blend_4x_cell(thread half4 out[4][4], uint rot, uint rr, uint cc,
                                      half4 px, half w, bool sba) {
    uint dr = rr;
    uint dc = cc;
    if (rot == 1u) { dr = 3u - cc; dc = rr; }
    else if (rot == 2u) { dr = 3u - rr; dc = 3u - cc; }
    else if (rot == 3u) { dr = cc; dc = 3u - rr; }
    out[dr][dc] = xbrz_blend_px(out[dr][dc], px, w, sba);
}

static inline void xbrz_apply_4x_corner(thread half4 out[4][4], uint rot, uint mode,
                                        half4 px, bool sba) {
    if (mode == 0u) return;
    if (mode == 5u) {
        xbrz_blend_4x_cell(out, rot, 3u, 3u, px, 68.0h / 255.0h, sba);
    } else if (mode == 1u) {
        xbrz_blend_4x_cell(out, rot, 3u, 3u, px, 1.0h, sba);
        xbrz_blend_4x_cell(out, rot, 2u, 3u, px, 0.5h, sba);
        xbrz_blend_4x_cell(out, rot, 3u, 2u, px, 0.5h, sba);
    } else if (mode == 2u) {
        xbrz_blend_4x_cell(out, rot, 3u, 0u, px, 0.25h, sba);
        xbrz_blend_4x_cell(out, rot, 3u, 1u, px, 0.75h, sba);
        xbrz_blend_4x_cell(out, rot, 3u, 2u, px, 1.0h, sba);
        xbrz_blend_4x_cell(out, rot, 3u, 3u, px, 1.0h, sba);
        xbrz_blend_4x_cell(out, rot, 2u, 2u, px, 0.25h, sba);
        xbrz_blend_4x_cell(out, rot, 2u, 3u, px, 0.75h, sba);
    } else if (mode == 3u) {
        xbrz_blend_4x_cell(out, rot, 0u, 3u, px, 0.25h, sba);
        xbrz_blend_4x_cell(out, rot, 1u, 3u, px, 0.75h, sba);
        xbrz_blend_4x_cell(out, rot, 2u, 3u, px, 1.0h, sba);
        xbrz_blend_4x_cell(out, rot, 3u, 3u, px, 1.0h, sba);
        xbrz_blend_4x_cell(out, rot, 2u, 2u, px, 0.25h, sba);
        xbrz_blend_4x_cell(out, rot, 3u, 2u, px, 0.75h, sba);
    } else {
        xbrz_blend_4x_cell(out, rot, 3u, 0u, px, 0.25h, sba);
        xbrz_blend_4x_cell(out, rot, 3u, 1u, px, 0.75h, sba);
        xbrz_blend_4x_cell(out, rot, 0u, 3u, px, 0.25h, sba);
        xbrz_blend_4x_cell(out, rot, 1u, 3u, px, 0.75h, sba);
        xbrz_blend_4x_cell(out, rot, 2u, 2u, px, 0.25h, sba);
        xbrz_blend_4x_cell(out, rot, 2u, 3u, px, 1.0h, sba);
        xbrz_blend_4x_cell(out, rot, 3u, 2u, px, 1.0h, sba);
        xbrz_blend_4x_cell(out, rot, 3u, 3u, px, 1.0h, sba);
    }
}

kernel void nds3d_xbrz_2x(
    const device uchar4*           srcBuf [[buffer(0)]],
    constant Nds3DXbrzParams&      p      [[buffer(1)]],
    texture2d<half, access::write> outTex [[texture(0)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.srcW || gid.y >= p.srcH) return;
    const int x = int(gid.x);
    const int y = int(gid.y);
    const int w = int(p.srcW);
    const int h = int(p.srcH);
    const bool sba = (p.singleBitAlpha != 0u);

    const half4 A1 = xbrz_load_px(srcBuf, x - 1, y - 2, w, h);
    const half4 B1 = xbrz_load_px(srcBuf, x,     y - 2, w, h);
    const half4 C1 = xbrz_load_px(srcBuf, x + 1, y - 2, w, h);
    const half4 A0 = xbrz_load_px(srcBuf, x - 2, y - 1, w, h);
    const half4 A  = xbrz_load_px(srcBuf, x - 1, y - 1, w, h);
    const half4 B  = xbrz_load_px(srcBuf, x,     y - 1, w, h);
    const half4 C  = xbrz_load_px(srcBuf, x + 1, y - 1, w, h);
    const half4 C4 = xbrz_load_px(srcBuf, x + 2, y - 1, w, h);
    const half4 D0 = xbrz_load_px(srcBuf, x - 2, y,     w, h);
    const half4 D  = xbrz_load_px(srcBuf, x - 1, y,     w, h);
    const half4 E  = xbrz_load_px(srcBuf, x,     y,     w, h);
    const half4 F  = xbrz_load_px(srcBuf, x + 1, y,     w, h);
    const half4 F4 = xbrz_load_px(srcBuf, x + 2, y,     w, h);
    const half4 G0 = xbrz_load_px(srcBuf, x - 2, y + 1, w, h);
    const half4 G  = xbrz_load_px(srcBuf, x - 1, y + 1, w, h);
    const half4 H  = xbrz_load_px(srcBuf, x,     y + 1, w, h);
    const half4 I  = xbrz_load_px(srcBuf, x + 1, y + 1, w, h);
    const half4 I4 = xbrz_load_px(srcBuf, x + 2, y + 1, w, h);
    const half4 G5 = xbrz_load_px(srcBuf, x - 1, y + 2, w, h);
    const half4 H5 = xbrz_load_px(srcBuf, x,     y + 2, w, h);
    const half4 I5 = xbrz_load_px(srcBuf, x + 1, y + 2, w, h);

    half4 out[2][2] = { { E, E }, { E, E } };

    // Rot 0 (BR): E vs (F, H)
    const uint m0 = xbrz_corner_mode(B, C, D, E, F, F4, G, H, I, I4, H5, I5);
    if (m0 != 0u) {
        const half4 px = (xbrz_color_dist(E, F) <= xbrz_color_dist(E, H)) ? F : H;
        xbrz_apply_2x_corner(out, 0u, m0, px, sba);
    }
    // Rot 1 (TR): 90 deg CCW -> (d=H, e=E, f=B, h=F, b=D, c=A, g=I, i=C, f4=B1, i4=C1, h5=F4, i5=C4)
    const uint m1 = xbrz_corner_mode(D, A, H, E, B, B1, I, F, C, C1, F4, C4);
    if (m1 != 0u) {
        const half4 px = (xbrz_color_dist(E, B) <= xbrz_color_dist(E, F)) ? B : F;
        xbrz_apply_2x_corner(out, 1u, m1, px, sba);
    }
    // Rot 2 (TL): 180 deg -> (b=H, c=G, d=F, e=E, f=D, f4=D0, g=C, h=B, i=A, i4=A0, h5=B1, i5=A1)
    const uint m2 = xbrz_corner_mode(H, G, F, E, D, D0, C, B, A, A0, B1, A1);
    if (m2 != 0u) {
        const half4 px = (xbrz_color_dist(E, D) <= xbrz_color_dist(E, B)) ? D : B;
        xbrz_apply_2x_corner(out, 2u, m2, px, sba);
    }
    // Rot 3 (BL): 90 deg CW -> (b=F, c=I, d=B, e=E, f=H, f4=H5, g=A, h=D, i=G, i4=G5, h5=D0, i5=G0)
    const uint m3 = xbrz_corner_mode(F, I, B, E, H, H5, A, D, G, G5, D0, G0);
    if (m3 != 0u) {
        const half4 px = (xbrz_color_dist(E, H) <= xbrz_color_dist(E, D)) ? H : D;
        xbrz_apply_2x_corner(out, 3u, m3, px, sba);
    }

    const uint2 base = gid * 2u;
    outTex.write(out[0][0], base + uint2(0u, 0u));
    outTex.write(out[0][1], base + uint2(1u, 0u));
    outTex.write(out[1][0], base + uint2(0u, 1u));
    outTex.write(out[1][1], base + uint2(1u, 1u));
}

kernel void nds3d_xbrz_4x(
    const device uchar4*           srcBuf [[buffer(0)]],
    constant Nds3DXbrzParams&      p      [[buffer(1)]],
    texture2d<half, access::write> outTex [[texture(0)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.srcW || gid.y >= p.srcH) return;
    const int x = int(gid.x);
    const int y = int(gid.y);
    const int w = int(p.srcW);
    const int h = int(p.srcH);
    const bool sba = (p.singleBitAlpha != 0u);

    const half4 A1 = xbrz_load_px(srcBuf, x - 1, y - 2, w, h);
    const half4 B1 = xbrz_load_px(srcBuf, x,     y - 2, w, h);
    const half4 C1 = xbrz_load_px(srcBuf, x + 1, y - 2, w, h);
    const half4 A0 = xbrz_load_px(srcBuf, x - 2, y - 1, w, h);
    const half4 A  = xbrz_load_px(srcBuf, x - 1, y - 1, w, h);
    const half4 B  = xbrz_load_px(srcBuf, x,     y - 1, w, h);
    const half4 C  = xbrz_load_px(srcBuf, x + 1, y - 1, w, h);
    const half4 C4 = xbrz_load_px(srcBuf, x + 2, y - 1, w, h);
    const half4 D0 = xbrz_load_px(srcBuf, x - 2, y,     w, h);
    const half4 D  = xbrz_load_px(srcBuf, x - 1, y,     w, h);
    const half4 E  = xbrz_load_px(srcBuf, x,     y,     w, h);
    const half4 F  = xbrz_load_px(srcBuf, x + 1, y,     w, h);
    const half4 F4 = xbrz_load_px(srcBuf, x + 2, y,     w, h);
    const half4 G0 = xbrz_load_px(srcBuf, x - 2, y + 1, w, h);
    const half4 G  = xbrz_load_px(srcBuf, x - 1, y + 1, w, h);
    const half4 H  = xbrz_load_px(srcBuf, x,     y + 1, w, h);
    const half4 I  = xbrz_load_px(srcBuf, x + 1, y + 1, w, h);
    const half4 I4 = xbrz_load_px(srcBuf, x + 2, y + 1, w, h);
    const half4 G5 = xbrz_load_px(srcBuf, x - 1, y + 2, w, h);
    const half4 H5 = xbrz_load_px(srcBuf, x,     y + 2, w, h);
    const half4 I5 = xbrz_load_px(srcBuf, x + 1, y + 2, w, h);

    half4 out[4][4];
    for (uint r = 0u; r < 4u; ++r) {
        for (uint c = 0u; c < 4u; ++c) {
            out[r][c] = E;
        }
    }

    const uint m0 = xbrz_corner_mode(B, C, D, E, F, F4, G, H, I, I4, H5, I5);
    if (m0 != 0u) {
        const half4 px = (xbrz_color_dist(E, F) <= xbrz_color_dist(E, H)) ? F : H;
        xbrz_apply_4x_corner(out, 0u, m0, px, sba);
    }
    const uint m1 = xbrz_corner_mode(D, A, H, E, B, B1, I, F, C, C1, F4, C4);
    if (m1 != 0u) {
        const half4 px = (xbrz_color_dist(E, B) <= xbrz_color_dist(E, F)) ? B : F;
        xbrz_apply_4x_corner(out, 1u, m1, px, sba);
    }
    const uint m2 = xbrz_corner_mode(H, G, F, E, D, D0, C, B, A, A0, B1, A1);
    if (m2 != 0u) {
        const half4 px = (xbrz_color_dist(E, D) <= xbrz_color_dist(E, B)) ? D : B;
        xbrz_apply_4x_corner(out, 2u, m2, px, sba);
    }
    const uint m3 = xbrz_corner_mode(F, I, B, E, H, H5, A, D, G, G5, D0, G0);
    if (m3 != 0u) {
        const half4 px = (xbrz_color_dist(E, H) <= xbrz_color_dist(E, D)) ? H : D;
        xbrz_apply_4x_corner(out, 3u, m3, px, sba);
    }

    const uint2 base = gid * 4u;
    for (uint r = 0u; r < 4u; ++r) {
        for (uint c = 0u; c < 4u; ++c) {
            outTex.write(out[r][c], base + uint2(c, r));
        }
    }
}

// ============================================================================
// GPU Compute 3D Texture Remaster Pipeline (2x / 4x, 12x12 SRAM Tiled)
//   - Anime4K HD: Directional Cubic -> Lineart Thinning + Ink Darkening
//                 -> Cel-Shaded FCB + 1-px Eye/Pupil Micro-Detail Protection
// Runs once per cached 3D texture. Alpha-cutout safe, zero ringing/halo.
// ============================================================================

static inline float dircubic_alpha_luma(half4 c) {
    return (c.a >= 0.25h) ? float(dot(c.rgb, half3(0.2627h, 0.6780h, 0.0593h))) : -0.5f;
}

static inline float dircubic_luma3(float3 rgb) {
    return 0.2627f * rgb.r + 0.6780f * rgb.g + 0.0593f * rgb.b;
}

static inline float dircubic_w(float x) {
    x = abs(x);
    if (x < 1.0f) return (1.5f * x - 2.5f) * x * x + 1.0f;
    if (x < 2.0f) return ((-0.5f * x + 2.5f) * x - 4.0f) * x + 2.0f;
    return 0.0f;
}

static inline void compute_structure_tensor_sram(threadgroup half4 sRaw[12][12],
                                                 int cx, int cy,
                                                 thread float2& edgeT,
                                                 thread float2& edgeN,
                                                 thread float& coh) {
    float jxx = 0.0f;
    float jxy = 0.0f;
    float jyy = 0.0f;
    constexpr int2 kTensorOff[5] = { int2(0, 0), int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1) };
    for (uint ti = 0u; ti < 5u; ++ti) {
        const int px = cx + kTensorOff[ti].x;
        const int py = cy + kTensorOff[ti].y;
        const float lTL = dircubic_alpha_luma(sRaw[py - 1][px - 1]);
        const float lTC = dircubic_alpha_luma(sRaw[py - 1][px]);
        const float lTR = dircubic_alpha_luma(sRaw[py - 1][px + 1]);
        const float lML = dircubic_alpha_luma(sRaw[py][px - 1]);
        const float lMR = dircubic_alpha_luma(sRaw[py][px + 1]);
        const float lBL = dircubic_alpha_luma(sRaw[py + 1][px - 1]);
        const float lBC = dircubic_alpha_luma(sRaw[py + 1][px]);
        const float lBR = dircubic_alpha_luma(sRaw[py + 1][px + 1]);
        const float gx = (3.0f * (lTR - lTL) + 10.0f * (lMR - lML) + 3.0f * (lBR - lBL)) * (1.0f / 32.0f);
        const float gy = (3.0f * (lBL - lTL) + 10.0f * (lBC - lTC) + 3.0f * (lBR - lTR)) * (1.0f / 32.0f);
        const float tw = (ti == 0u) ? 2.0f : 1.0f;
        jxx += (gx * gx) * tw;
        jxy += (gx * gy) * tw;
        jyy += (gy * gy) * tw;
    }
    const float trace = jxx + jyy;
    edgeN = float2(1.0f, 0.0f);
    edgeT = float2(0.0f, 1.0f);
    coh = 0.0f;
    if (trace > 1e-5f) {
        const float diff = jxx - jyy;
        const float angle = 0.5f * atan2(2.0f * jxy, diff);
        float cA;
        const float sA = sincos(angle, cA);
        edgeN = float2(cA, sA);
        edgeT = float2(-sA, cA);
        coh = clamp(sqrt(diff * diff + 4.0f * jxy * jxy) / (trace + 1e-4f), 0.0f, 1.0f);
    }
}

static inline float3 sram_bilerp_opaque(threadgroup half4 sRaw[12][12],
                                        int cx, int cy,
                                        float2 off,
                                        float3 fallbackRgb) {
    const float fx = float(cx) + clamp(off.x, -1.9f, 1.9f);
    const float fy = float(cy) + clamp(off.y, -1.9f, 1.9f);
    const int x0 = clamp(int(floor(fx)), 0, 10);
    const int y0 = clamp(int(floor(fy)), 0, 10);
    const float tx = fx - float(x0);
    const float ty = fy - float(y0);
    const float w00 = (1.0f - tx) * (1.0f - ty);
    const float w10 = tx * (1.0f - ty);
    const float w01 = (1.0f - tx) * ty;
    const float w11 = tx * ty;
    float3 acc = float3(0.0f);
    float wSum = 0.0f;
    const half4 c00 = sRaw[y0][x0];
    const half4 c10 = sRaw[y0][x0 + 1];
    const half4 c01 = sRaw[y0 + 1][x0];
    const half4 c11 = sRaw[y0 + 1][x0 + 1];
    if (c00.a >= 0.25h) { acc += float3(c00.rgb) * w00; wSum += w00; }
    if (c10.a >= 0.25h) { acc += float3(c10.rgb) * w10; wSum += w10; }
    if (c01.a >= 0.25h) { acc += float3(c01.rgb) * w01; wSum += w01; }
    if (c11.a >= 0.25h) { acc += float3(c11.rgb) * w11; wSum += w11; }
    return (wSum > 1e-4f) ? (acc / wSum) : fallbackRgb;
}

template <uint S>
static inline void anime4k_upscale(
    const device uchar4*           srcBuf,
    constant Nds3DXbrzParams&      p,
    texture2d<half, access::write> outTex,
    threadgroup half4              sRaw[12][12],
    uint2 gid,
    uint2 lid,
    uint2 tgid) {
    const int w = int(p.srcW);
    const int h = int(p.srcH);
    const bool sba = (p.singleBitAlpha != 0u);

    const uint flatLid = lid.y * 8u + lid.x;
    for (uint idx = flatLid; idx < 144u; idx += 64u) {
        const uint tx = idx % 12u;
        const uint ty = idx / 12u;
        const int gx = int(tgid.x * 8u) + int(tx) - 2;
        const int gy = int(tgid.y * 8u) + int(ty) - 2;
        sRaw[ty][tx] = xbrz_load_px(srcBuf, gx, gy, w, h);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (gid.x >= p.srcW || gid.y >= p.srcH) return;

    const int cx = int(lid.x) + 2;
    const int cy = int(lid.y) + 2;

    float2 edgeT, edgeN;
    float coh = 0.0f;
    compute_structure_tensor_sram(sRaw, cx, cy, edgeT, edgeN, coh);

    // Protect 1-texel bright eye catchlights & tiny dark pupils inside the 3x3 SRAM neighborhood
    const half4 cTex = sRaw[cy][cx];
    const float lC0 = dircubic_luma3(float3(cTex.rgb));
    const float lN0 = (sRaw[cy - 1][cx].a >= 0.25h) ? dircubic_luma3(float3(sRaw[cy - 1][cx].rgb)) : lC0;
    const float lS0 = (sRaw[cy + 1][cx].a >= 0.25h) ? dircubic_luma3(float3(sRaw[cy + 1][cx].rgb)) : lC0;
    const float lW0 = (sRaw[cy][cx - 1].a >= 0.25h) ? dircubic_luma3(float3(sRaw[cy][cx - 1].rgb)) : lC0;
    const float lE0 = (sRaw[cy][cx + 1].a >= 0.25h) ? dircubic_luma3(float3(sRaw[cy][cx + 1].rgb)) : lC0;
    const float maxCard = max(max(lN0, lS0), max(lW0, lE0));
    const float minCard = min(min(lN0, lS0), min(lW0, lE0));
    const float catchlight = smoothstep(0.12f, 0.22f, lC0 - maxCard) * smoothstep(0.58f, 0.72f, lC0);
    const float pupil = smoothstep(0.18f, 0.34f, minCard - lC0) *
                        (1.0f - smoothstep(0.16f, 0.30f, lC0)) *
                        smoothstep(0.50f, 0.68f, maxCard);
    const float detailProtect = clamp(max(catchlight, pupil), 0.0f, 1.0f);

    const float scaleT = mix(1.0f, 0.70f, coh);
    const float scaleN = mix(1.0f, 1.56f, coh);
    const float invS = 1.0f / float(S);
    const uint2 base = gid * S;

    for (uint r = 0u; r < S; ++r) {
        for (uint c = 0u; c < S; ++c) {
            const float2 off = float2((float(c) + 0.5f) * invS - 0.5f,
                                      (float(r) + 0.5f) * invS - 0.5f);
            const int ox0 = (off.x < 0.0f) ? -2 : -1;
            const int oy0 = (off.y < 0.0f) ? -2 : -1;

            const int bx0 = (off.x < 0.0f) ? -1 : 0;
            const int by0 = (off.y < 0.0f) ? -1 : 0;
            float3 minRgb = float3(1.0f);
            float3 maxRgb = float3(0.0f);
            float3 cDark = float3(1.0f);
            float3 cLight = float3(0.0f);
            float lDark = 2.0f;
            float lLight = -1.0f;
            bool anyOpaque = false;
            for (int by = 0; by < 2; ++by) {
                for (int bx = 0; bx < 2; ++bx) {
                    const half4 bs = sRaw[cy + by0 + by][cx + bx0 + bx];
                    if (bs.a >= 0.004h) {
                        const float3 br = float3(bs.rgb);
                        const float bl = dircubic_luma3(br);
                        if (!anyOpaque) {
                            minRgb = br; maxRgb = br;
                            cDark = br;  cLight = br;
                            lDark = bl;  lLight = bl;
                            anyOpaque = true;
                        } else {
                            minRgb = min(minRgb, br);
                            maxRgb = max(maxRgb, br);
                            if (bl < lDark)  { lDark = bl;  cDark = br; }
                            if (bl > lLight) { lLight = bl; cLight = br; }
                        }
                    }
                }
            }

            float3 accPremul = float3(0.0f);
            float accA = 0.0f;
            float wSum = 0.0f;
            for (int oy = 0; oy < 4; ++oy) {
                for (int ox = 0; ox < 4; ++ox) {
                    const int dx = ox0 + ox;
                    const int dy = oy0 + oy;
                    const float2 d = float2(float(dx), float(dy)) - off;
                    const float kw = dircubic_w(dot(d, edgeT) * scaleT) * dircubic_w(dot(d, edgeN) * scaleN);
                    const half4 s = sRaw[cy + dy][cx + dx];
                    const float sa = float(s.a);
                    accPremul += float3(s.rgb) * (sa * kw);
                    accA += sa * kw;
                    wSum += kw;
                }
            }

            float outA = clamp(accA / max(wSum, 1e-5f), 0.0f, 1.0f);
            half4 outPx = half4(0.0h);
            if (outA >= 0.004f) {
                float3 rgb = accPremul / max(accA, 1e-5f);
                if (anyOpaque) {
                    rgb = clamp(rgb, minRgb, maxRgb);
                }
                const float lSpan = lLight - lDark;
                if (anyOpaque && lSpan > 0.06f) {
                    // Phase 3: Anime4K lineart thinning (Push-Grad) + ink core darkening
                    const float3 rgbPos = sram_bilerp_opaque(sRaw, cx, cy, off + edgeN * 0.65f, rgb);
                    const float3 rgbNeg = sram_bilerp_opaque(sRaw, cx, cy, off - edgeN * 0.65f, rgb);
                    const float lC = dircubic_luma3(rgb);
                    const float lPos = dircubic_luma3(rgbPos);
                    const float lNeg = dircubic_luma3(rgbNeg);
                    const float lBright = max(lPos, lNeg);
                    const float lDarkSide = min(lPos, lNeg);
                    const float3 fillRgb = (lPos >= lNeg) ? rgbPos : rgbNeg;

                    const float shoulder = smoothstep(0.14f, 0.30f, lSpan) *
                                           (1.0f - smoothstep(0.28f, 0.44f, lDarkSide)) *
                                           smoothstep(0.06f, 0.16f, lBright - lC);
                    rgb = mix(rgb, fillRgb, shoulder * 0.34f * (1.0f - detailProtect));

                    const float inkCore = smoothstep(0.05f, 0.15f, min(lPos, lNeg) - lC + 0.03f) *
                                          (1.0f - smoothstep(0.24f, 0.40f, lC));
                    rgb *= mix(1.0f, 0.74f, inkCore * (1.0f - catchlight));

                    // Phase 4: Cel-shaded Fitted Colour Boundaries
                    const float t = clamp((dircubic_luma3(rgb) - lDark) / max(lSpan, 1e-4f), 0.0f, 1.0f);
                    const float sCurve = t * t * (3.0f - 2.0f * t);
                    const float3 fcbRgb = mix(cDark, cLight, sCurve);
                    rgb = mix(rgb, fcbRgb, 0.46f * coh * (1.0f - detailProtect));
                    // Strict highlight clamping (zero white ringing/halo)
                    rgb = clamp(rgb, max(minRgb * 0.80f, float3(0.0f)), maxRgb);
                }
                rgb = clamp(rgb, 0.0f, 1.0f);
                if (sba) {
                    outA = (outA >= 0.5f) ? 1.0f : 0.0f;
                    outPx = (outA > 0.5f) ? half4(half3(rgb), 1.0h) : half4(0.0h);
                } else {
                    outPx = half4(half3(rgb), half(outA));
                }
            }
            outTex.write(outPx, base + uint2(c, r));
        }
    }
}

kernel void nds3d_anime4k_2x(
    const device uchar4*           srcBuf [[buffer(0)]],
    constant Nds3DXbrzParams&      p      [[buffer(1)]],
    texture2d<half, access::write> outTex [[texture(0)]],
    uint2 gid  [[thread_position_in_grid]],
    uint2 lid  [[thread_position_in_threadgroup]],
    uint2 tgid [[threadgroup_position_in_grid]]) {
    threadgroup half4 sRaw[12][12];
    anime4k_upscale<2u>(srcBuf, p, outTex, sRaw, gid, lid, tgid);
}

kernel void nds3d_anime4k_4x(
    const device uchar4*           srcBuf [[buffer(0)]],
    constant Nds3DXbrzParams&      p      [[buffer(1)]],
    texture2d<half, access::write> outTex [[texture(0)]],
    uint2 gid  [[thread_position_in_grid]],
    uint2 lid  [[thread_position_in_threadgroup]],
    uint2 tgid [[threadgroup_position_in_grid]]) {
    threadgroup half4 sRaw[12][12];
    anime4k_upscale<4u>(srcBuf, p, outTex, sRaw, gid, lid, tgid);
}

struct Nds3DAoMaskOut {
    half4 mask     [[color(0)]];
    float depthOut [[depth(any)]];
};

// Quarter-res actor visibility mask pass (R8Unorm + Memoryless Depth16Unorm):
// writes 1.0 on visible character/NPC/monster fragments (polyFlags bit 24) and 0.0 on
// architecture/floors/walls/backdrops so MXAO strictly shades characters & monsters.
fragment Nds3DAoMaskOut nds3d_ao_mask_opaque_fragment(
    Nds3DVOut in [[stage_in]],
    constant Nds3DFrameUniforms& u [[buffer(0)]]) {
    const half isActor = (((in.polyFlags >> 24u) & 1u) != 0u) ? 1.0h : 0.0h;
    Nds3DAoMaskOut out;
    out.mask = half4(isActor, 0.0h, 0.0h, 1.0h);
    out.depthOut = compute_nds3d_depth(in, u);
    return out;
}

fragment Nds3DAoMaskOut nds3d_ao_mask_alpha_fragment(
    Nds3DVOut in [[stage_in]],
    texture2d<half, access::sample> tex [[texture(0)]],
    constant Nds3DFrameUniforms& u [[buffer(0)]]) {
    const half4 outCol = shade_nds3d_color(in, tex, u);
    if (outCol.a < 0.05h) {
        discard_fragment();
    }
    if (u.enableAlphaTest != 0u && (float(outCol.a) + 1e-3f) < u.alphaTestRef) {
        discard_fragment();
    }
    const half isActor = (((in.polyFlags >> 24u) & 1u) != 0u) ? 1.0h : 0.0h;
    Nds3DAoMaskOut out;
    out.mask = half4(isActor, 0.0h, 0.0h, 1.0h);
    out.depthOut = compute_nds3d_depth(in, u);
    return out;
}

// ============================================================================
// Ultra-Fast Realistic 3D Shadows (Quarter-Res Directional Sun Contact Shadows
// SSCS + Contact AO + Cached-Depth Bilateral Blur) & Fused Single-Pass Subpixel
// Morphological Anti-Aliasing (Metal 4 & Metal 3)
// ============================================================================

struct Nds3DShadowParams {
    uint  fbWidth;
    uint  fbHeight;
    uint  shWidth;
    uint  shHeight;
    uint  useWBuffer;
    uint  shadowMode; // 0 = Off, 1 = RewindBox HD (Natural), 2 = Cinema (Rich/Long)
    uint  aaPreset;   // 0 = Off, 1 = Medium, 2 = High, 3 = Ultra Max (Suikoden Tierkreis)
    float clearDepth;
    float aoDistance; // 0.4 .. 3.0 (default 1.2)
    uint  aoMode;     // 0 = legacy SSCS fallback, 1 = SSAO (4-tap), 2 = MXAO (8-tap dual-ring)
    uint  pad0;
    uint  pad1;
};

static inline float sh_linear_depth(float d, uint useWBuffer) {
    if (useWBuffer != 0u) {
        return max(d * 512.0f, 0.001f);
    }
    return 1.0f / max(1.0005f - d, 0.0005f);
}

static inline float3 sh_view_pos(float2 uv, float z) {
    return float3((uv.x - 0.5f) * 1.333333f * z, (0.5f - uv.y) * z, z);
}

static inline bool sh_is_sky_depth(float d, float clearDepth) {
    return (d >= clearDepth - 1e-4f) || (d >= 0.9992f);
}

static inline half sh_luma(half3 rgb) {
    return dot(rgb, half3(0.2126h, 0.7152h, 0.0722h));
}

static inline half3 sh_theme_deep_shadow(half3 rgb, uint shadowModePacked) {
    const uint themeId = (shadowModePacked >> 3u) & 7u;
    const bool sunMapActive = (shadowModePacked & 4u) != 0u;
    if (sunMapActive) {
        switch (themeId) {
            case 1u: return rgb * half3(0.46h, 0.50h, 0.62h); // Racing & Arcade
            case 2u: return rgb * half3(0.52h, 0.56h, 0.66h); // Cozy & Pastel
            case 4u: return rgb * half3(0.42h, 0.45h, 0.58h); // RPG & Dark Worlds
            default: return rgb * half3(0.54h, 0.58h, 0.68h); // 3D Adventure & Action
        }
    }
    half3 base;
    switch (themeId) {
        case 1u: base = half3(0.20h, 0.23h, 0.33h); break;
        case 2u: base = half3(0.14h, 0.17h, 0.28h); break;
        case 4u: base = half3(0.18h, 0.20h, 0.30h); break;
        default: base = half3(0.18h, 0.21h, 0.32h); break;
    }
    return rgb * (rgb * 0.22h + base);
}

// Pass 0: Downsample full-res linear depth + nearFade into L2-resident RG16Float (640x480 at 10x)
// so MXAO/SSCS and bilateral blur passes never thrash full-res depthTex_ (19.66 MiB).
kernel void nds3d_shadow_depth_down(
    texture2d<half,  access::read>  inColor     [[texture(0)]],
    texture2d<float, access::read>  inDepth     [[texture(1)]],
    texture2d<half,  access::write> outLinDepth [[texture(2)]],
    texture2d<half,  access::read>  inAoMask    [[texture(3)]],
    constant Nds3DShadowParams&     p           [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.shWidth || gid.y >= p.shHeight) return;

    const float2 invSh = 1.0f / float2(float(p.shWidth), float(p.shHeight));
    const float2 uvC = (float2(gid) + 0.5f) * invSh;
    const int2 fbMax = int2(int(p.fbWidth) - 1, int(p.fbHeight) - 1);
    const int2 fp = clamp(int2(uvC * float2(float(p.fbWidth), float(p.fbHeight))), int2(0), fbMax);

    const float dC = inDepth.read(uint2(fp)).r;
    if (sh_is_sky_depth(dC, p.clearDepth)) {
        outLinDepth.write(half4(0.0h, -1.0h, 0.0h, 1.0h), gid);
        return;
    }
    const half4 cC = inColor.read(uint2(fp));
    if (cC.a < 0.05h) {
        outLinDepth.write(half4(0.0h, -1.0h, 0.0h, 1.0h), gid);
        return;
    }

    const float zC = min(sh_linear_depth(dC, p.useWBuffer), 65000.0f);
    const uint themeId = (p.shadowMode >> 3u) & 7u;
    const float farFade = (p.useWBuffer != 0u)
        ? ((themeId == 1u) ? (1.0f - smoothstep(0.56f, 0.86f, dC))
                           : ((themeId == 4u) ? (1.0f - smoothstep(0.48f, 0.75f, dC))
                                              : (1.0f - smoothstep(0.58f, 0.90f, dC))))
        : ((themeId == 1u) ? (1.0f - smoothstep(0.972f, 0.994f, dC))
                           : ((themeId == 4u) ? (1.0f - smoothstep(0.962f, 0.986f, dC))
                                              : (1.0f - smoothstep(0.975f, 0.995f, dC))));
    const float actorMask = ((p.pad0 & 1u) != 0u) ? float(inAoMask.read(gid).r) : 1.0f;
    const float nearFade = ((p.useWBuffer != 0u)
        ? smoothstep(0.00004f, 0.00025f, dC)
        : smoothstep(0.0015f, 0.015f, dC)) * farFade * actorMask;
    outLinDepth.write(half4(half(nearFade), half(zC), 0.0h, 1.0h), gid);
}

// Pass 1: Quarter-res (640x480 at 10x) Directional Sun Cast Shadows (SSCS) / Contact AO.
// Reads ONLY L2-resident RG16Float inLinDepth (1.2 MiB) and writes (vis, linDepth) into RG16Float.
kernel void nds3d_shadow_map(
    texture2d<half,  access::sample> inLinDepth [[texture(0)]],
    texture2d<half,  access::write>  outShadow  [[texture(1)]],
    constant Nds3DShadowParams&      p          [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.shWidth || gid.y >= p.shHeight) return;

    constexpr sampler sShNear(coord::normalized, address::clamp_to_edge, filter::nearest);
    const float2 invSh = 1.0f / float2(float(p.shWidth), float(p.shHeight));
    const float2 uvC = (float2(gid) + 0.5f) * invSh;
    const half2 selfDepth = inLinDepth.sample(sShNear, uvC).rg;
    const float nearFade = float(selfDepth.x);
    const float zC = float(selfDepth.y);
    if (zC <= 0.0f) {
        outShadow.write(half4(1.0h, -1.0h, 0.0h, 1.0h), gid);
        return;
    }
    if (nearFade <= 0.001f) {
        outShadow.write(half4(1.0h, half(zC), 0.0h, 1.0h), gid);
        return;
    }

    const int2 shMax = int2(int(p.shWidth) - 1, int(p.shHeight) - 1);
    const float3 P = sh_view_pos(uvC, zC);

    // Min-slope 4-tap view-space normal reconstruction inside L2-resident quarter-res depth
    const int2 pL = clamp(int2(gid) + int2(-1, 0), int2(0), shMax);
    const int2 pR = clamp(int2(gid) + int2( 1, 0), int2(0), shMax);
    const int2 pT = clamp(int2(gid) + int2(0, -1), int2(0), shMax);
    const int2 pB = clamp(int2(gid) + int2(0,  1), int2(0), shMax);

    float zL = float(inLinDepth.sample(sShNear, (float2(pL) + 0.5f) * invSh).g); if (zL <= 0.0f) zL = zC;
    float zR = float(inLinDepth.sample(sShNear, (float2(pR) + 0.5f) * invSh).g); if (zR <= 0.0f) zR = zC;
    float zT = float(inLinDepth.sample(sShNear, (float2(pT) + 0.5f) * invSh).g); if (zT <= 0.0f) zT = zC;
    float zB = float(inLinDepth.sample(sShNear, (float2(pB) + 0.5f) * invSh).g); if (zB <= 0.0f) zB = zC;

    const float3 PL = sh_view_pos((float2(pL) + 0.5f) * invSh, zL);
    const float3 PR = sh_view_pos((float2(pR) + 0.5f) * invSh, zR);
    const float3 PT = sh_view_pos((float2(pT) + 0.5f) * invSh, zT);
    const float3 PB = sh_view_pos((float2(pB) + 0.5f) * invSh, zB);

    const float3 dx = (abs(zR - zC) < abs(zC - zL)) ? (PR - P) : (P - PL);
    const float3 dy = (abs(zB - zC) < abs(zC - zT)) ? (PB - P) : (P - PT);
    float3 N = cross(dy, dx);
    const float nLen = length(N);
    if (nLen < 1e-6f) {
        N = float3(0.0f, 0.0f, -1.0f);
    } else {
        N /= nLen;
        if (N.z > 0.0f) N = -N;
    }

    // Static interleaved gradient noise (zero temporal flicker, removed cleanly by bilateral blur)
    const float ign = fract(52.9829189f * fract(dot(float2(gid), float2(0.06711056f, 0.00583715f))));

    // World-space scale of 1 native DS pixel at depth zC (invariant to game near/far plane!)
    const float dsPxWorld = (1.333333f * zC) * (1.0f / 256.0f);
    const uint shMode = p.shadowMode & 3u;
    const bool sunMapActive = (p.shadowMode & 4u) != 0u;
    const uint themeId = (p.shadowMode >> 3u) & 7u;
    const float pxPerDsSh = float(p.shWidth) * (1.0f / 256.0f);
    const float shModeMul = (shMode >= 2u) ? 1.0f : 0.82f;
    const float minVisBoost = (shMode >= 2u) ? 0.0f : 0.06f;

    if (sunMapActive || p.aoMode > 0u) {
        // Explicit Ambient Occlusion mode (1 = fast single-ring SSAO, 2 = dual-ring MXAO)
        const float distScale = clamp(p.aoDistance, 0.4f, 3.0f) * (1.0f / 1.2f);
        const float phi0 = ign * 1.5707963f;
        float c0;
        const float s0 = sincos(phi0, c0);
        const float2 dirs[4] = {
            float2( c0,  s0),
            float2(-s0,  c0),
            float2(-c0, -s0),
            float2( s0, -c0)
        };

        if (p.aoMode == 1u) {
            // Single-ring 4-direction fast SSAO (4 L2 depth taps at quarter-res)
            float ssaoBase = 0.30f;
            float ssaoMinVis = 0.68f;
            if (themeId == 1u) {
                ssaoBase = 0.22f;
                ssaoMinVis = 0.78f;
            } else if (themeId == 2u) {
                ssaoBase = 0.34f;
                ssaoMinVis = 0.64f;
            } else if (themeId == 4u) {
                ssaoBase = 0.42f;
                ssaoMinVis = 0.56f;
            }
            const float baseMul = (themeId == 1u) ? 7.5f : ((themeId == 4u) ? 9.5f : 8.5f);
            const float ssaoMul = baseMul * distScale;
            const float ndBias  = (themeId == 1u) ? 0.12f : 0.11f;
            const float rSsaoWorld = dsPxWorld * ssaoMul;
            const float rSsaoSh = clamp(pxPerDsSh * ssaoMul, 1.5f, 28.0f);
            const float invSsao = 1.0f / max(rSsaoWorld, 1e-4f);

            float occ = 0.0f;
            for (uint dirIdx = 0u; dirIdx < 4u; ++dirIdx) {
                const float2 dir = dirs[dirIdx];
                const int2 sp = clamp(int2(gid) + int2(round(dir * rSsaoSh)), int2(0), shMax);
                const float2 spUv = (float2(sp) + 0.5f) * invSh;
                const float zS = float(inLinDepth.sample(sShNear, spUv).g);
                if (zS > 0.0f) {
                    const float3 delta = sh_view_pos(spUv, zS) - P;
                    const float dist = length(delta);
                    const float rel = dist * invSsao;
                    if (dist > 1e-5f && rel < 1.25f) {
                        const float nd = max(0.0f, dot(N, delta / dist) - ndBias);
                        occ += nd * saturate(1.0f - rel * rel * 0.68f);
                    }
                }
            }
            const float ssao = saturate(occ * (1.0f / 2.0f)) * ssaoBase;
            const float vis = max(1.0f - ssao * nearFade, min(ssaoMinVis, 0.92f));
            outShadow.write(half4(half(vis), half(zC), 0.0h, 1.0h), gid);
            return;
        }

        // Dual-ring Multi-Scale MXAO Contact AO (quarter-res L2-resident depth):
        // when actor-only masked (pad0 & 1), use 6 evenly spaced directions x 2 rings (12 taps,
        // running only on the ~5-10% actor pixels) with smooth horizon ramp & quadratic range falloff
        // for silky-smooth, zero-discontinuity character/monster shading.
        const bool actorOnlyAo = ((p.pad0 & 1u) != 0u);
        float mxaoBase = 0.26f;
        float mxaoMinVis = 0.74f;
        if (themeId == 1u) {
            mxaoBase = 0.22f;
            mxaoMinVis = 0.78f;
        } else if (themeId == 2u) {
            mxaoBase = 0.34f;
            mxaoMinVis = 0.66f;
        } else if (themeId == 4u) {
            mxaoBase = actorOnlyAo ? 0.34f : 0.44f;
            mxaoMinVis = actorOnlyAo ? 0.66f : 0.56f;
        }
        const float tightMul = (actorOnlyAo
            ? ((themeId == 1u) ? 4.4f : ((themeId == 4u) ? 4.2f : 4.6f))
            : ((themeId == 1u) ? 5.2f : ((themeId == 4u) ? 5.6f : ((shMode >= 2u) ? 5.5f : 4.5f)))) * distScale;
        const float wideMul  = (actorOnlyAo
            ? ((themeId == 1u) ? 10.5f : ((themeId == 4u) ? 9.2f : 10.0f))
            : ((themeId == 1u) ? 13.5f : ((themeId == 4u) ? 12.0f : ((themeId == 2u) ? 12.5f : ((shMode >= 2u) ? 12.0f : 11.5f))))) * distScale;
        const float ndBias   = (themeId == 1u) ? 0.11f : ((themeId == 4u) ? (actorOnlyAo ? 0.12f : 0.10f) : 0.12f);
        const float rTightWorld = dsPxWorld * tightMul;
        const float rWideWorld  = dsPxWorld * wideMul;
        const float rTightSh = clamp(pxPerDsSh * tightMul, 1.5f, 16.0f);
        const float rWideSh  = clamp(pxPerDsSh * wideMul, 3.0f, 32.0f);
        const float invTight = 1.0f / max(rTightWorld, 1e-4f);
        const float invWide  = 1.0f / max(rWideWorld, 1e-4f);

        float tightOcc = 0.0f;
        float wideOcc = 0.0f;
        if (actorOnlyAo) {
            const float phiA = ign * 1.04719755f;
            float cA;
            const float sA = sincos(phiA, cA);
            const float2 d0 = float2(cA, sA);
            const float2 d1 = float2(cA * 0.5f - sA * 0.8660254f, sA * 0.5f + cA * 0.8660254f);
            const float2 d2 = float2(-cA * 0.5f - sA * 0.8660254f, -sA * 0.5f + cA * 0.8660254f);
            const float2 dirs6[6] = { d0, d1, d2, -d0, -d1, -d2 };
            for (uint dirIdx = 0u; dirIdx < 6u; ++dirIdx) {
                const float2 dir = dirs6[dirIdx];

                const int2 spT = clamp(int2(gid) + int2(round(dir * (rTightSh * 0.80f))), int2(0), shMax);
                const float2 spTUv = (float2(spT) + 0.5f) * invSh;
                const half2 sT = inLinDepth.sample(sShNear, spTUv).rg;
                const float zSampleT = float(sT.y);
                if (zSampleT > 0.0f) {
                    const float3 delta = sh_view_pos(spTUv, zSampleT) - P;
                    const float dist = length(delta);
                    const float rel = dist * invTight;
                    if (dist > 1e-5f && rel < 1.25f) {
                        const float nd = smoothstep(ndBias, ndBias + 0.38f, dot(N, delta / dist));
                        const float f = saturate(1.0f - rel * 0.80f);
                        tightOcc += nd * (f * f);
                    }
                }

                const int2 spW = clamp(int2(gid) + int2(round(dir * (rWideSh * 0.88f))), int2(0), shMax);
                const float2 spWUv = (float2(spW) + 0.5f) * invSh;
                const half2 sW = inLinDepth.sample(sShNear, spWUv).rg;
                const float zSampleW = float(sW.y);
                if (zSampleW > 0.0f) {
                    const float3 delta = sh_view_pos(spWUv, zSampleW) - P;
                    const float dist = length(delta);
                    const float rel = dist * invWide;
                    if (dist > 1e-5f && rel < 1.20f) {
                        const float nd = smoothstep(ndBias + 0.03f, ndBias + 0.41f, dot(N, delta / dist));
                        const float f = saturate(1.0f - rel * (1.0f / 1.20f));
                        const float actorW = mix(0.35f, 1.0f, saturate(float(sW.x)));
                        wideOcc += nd * (f * f) * actorW;
                    }
                }
            }
            const float mxao = saturate((tightOcc * 0.72f + wideOcc * 0.28f) * (1.0f / 3.20f)) *
                               (mxaoBase * shModeMul);
            const float minVis = min(mxaoMinVis + minVisBoost, 0.92f);
            const float vis = max(1.0f - mxao * nearFade, minVis);
            outShadow.write(half4(half(vis), half(zC), 0.0h, 1.0h), gid);
            return;
        }
        for (uint dirIdx = 0u; dirIdx < 4u; ++dirIdx) {
            const float2 dir = dirs[dirIdx];

            const int2 spT = clamp(int2(gid) + int2(round(dir * (rTightSh * 0.85f))), int2(0), shMax);
            const float2 spTUv = (float2(spT) + 0.5f) * invSh;
            const float zSampleT = float(inLinDepth.sample(sShNear, spTUv).g);
            if (zSampleT > 0.0f) {
                const float3 delta = sh_view_pos(spTUv, zSampleT) - P;
                const float dist = length(delta);
                const float rel = dist * invTight;
                if (dist > 1e-5f && rel < 1.25f) {
                    const float nd = max(0.0f, dot(N, delta / dist) - ndBias);
                    tightOcc += nd * saturate(1.0f - rel * rel * 0.65f);
                }
            }

            const int2 spW = clamp(int2(gid) + int2(round(dir * (rWideSh * 0.90f))), int2(0), shMax);
            const float2 spWUv = (float2(spW) + 0.5f) * invSh;
            const float zSampleW = float(inLinDepth.sample(sShNear, spWUv).g);
            if (zSampleW > 0.0f) {
                const float3 delta = sh_view_pos(spWUv, zSampleW) - P;
                const float dist = length(delta);
                const float rel = dist * invWide;
                if (dist > 1e-5f && rel < 1.20f) {
                    const float nd = max(0.0f, dot(N, delta / dist) - (ndBias + 0.03f));
                    wideOcc += nd * saturate(1.0f - rel * rel * 0.72f);
                }
            }
        }
        const float mxao = saturate((tightOcc * 0.72f + wideOcc * 0.28f) * (1.0f / 2.133f)) *
                           (mxaoBase * shModeMul);
        const float minVis = min(mxaoMinVis + minVisBoost, 0.92f);
        const float vis = max(1.0f - mxao * nearFade, minVis);
        outShadow.write(half4(half(vis), half(zC), 0.0h, 1.0h), gid);
        return;
    }

    // Fallback when Sun Shadow Map is inactive (e.g. pure-ortho / no perspective casters):
    // 1. Screen-Space Directional Sun Cast Shadows (SSCS) on L2-resident quarter-res depth
    float sscsCastBase = 0.48f;
    float sscsAoBase = 0.32f;
    float sscsMinVis = 0.52f;
    if (themeId == 1u) {
        sscsCastBase = 0.48f;
        sscsAoBase = 0.34f;
        sscsMinVis = 0.52f;
    } else if (themeId == 2u) {
        sscsCastBase = 0.54f;
        sscsAoBase = 0.36f;
        sscsMinVis = 0.48f;
    } else if (themeId == 4u) {
        sscsCastBase = 0.56f;
        sscsAoBase = 0.38f;
        sscsMinVis = 0.46f;
    }
    const float3 sunDir = float3(-0.66f, 0.68f, -0.32f) * rsqrt(0.66f * 0.66f + 0.68f * 0.68f + 0.32f * 0.32f);
    const float maxRayWorld = dsPxWorld * ((shMode >= 2u) ? 32.0f : 24.0f);
    const float depthBias = max(zC * 0.011f, dsPxWorld * 0.65f);
    const float maxThickness = maxRayWorld * 1.45f;

    float castOcc = 0.0f;
    for (uint s = 0u; s < 12u; ++s) {
        const float t = (float(s) + 0.20f + 0.75f * ign) * (1.0f / 12.0f);
        const float3 Q = P + sunDir * (t * maxRayWorld);
        if (Q.z <= 0.001f) break;
        const float2 uvQ = float2(0.5f + Q.x / (1.333333f * Q.z), 0.5f - Q.y / Q.z);
        if (uvQ.x <= 0.002f || uvQ.x >= 0.998f || uvQ.y <= 0.002f || uvQ.y >= 0.998f) break;

        const int2 sp = clamp(int2(uvQ * float2(float(p.shWidth), float(p.shHeight))), int2(0), shMax);
        const float zS = float(inLinDepth.sample(sShNear, (float2(sp) + 0.5f) * invSh).g);
        if (zS <= 0.0f) continue;

        const float diff = Q.z - zS;
        if (diff > depthBias && diff < maxThickness) {
            const float entry = smoothstep(depthBias, depthBias * 2.8f, diff);
            const float thickFade = smoothstep(maxThickness, maxThickness * 0.42f, diff);
            const float distFade = 1.0f - 0.52f * t;
            castOcc = max(castOcc, entry * thickFade * distFade);
        }
    }

    const float groundMask = mix(0.24f, 1.0f, smoothstep(0.05f, 0.52f, N.y));
    const float castShadow = castOcc * groundMask * (sscsCastBase * shModeMul);

    // 2. Fast 4-Direction Contact Ambient Occlusion (8 L2 depth taps)
    const float aoRadiusWorld = dsPxWorld * ((shMode >= 2u) ? 9.0f : 6.5f);
    const float aoRadiusSh = clamp(pxPerDsSh * ((shMode >= 2u) ? 9.0f : 6.5f), 2.0f, 24.0f);
    const float invAoRadius = 1.0f / max(aoRadiusWorld, 1e-4f);
    const float phi0 = ign * 1.5707963f;
    float c0Fb;
    const float s0Fb = sincos(phi0, c0Fb);
    const float2 dirsFb[4] = {
        float2( c0Fb,  s0Fb),
        float2(-s0Fb,  c0Fb),
        float2(-c0Fb, -s0Fb),
        float2( s0Fb, -c0Fb)
    };

    float aoOcc = 0.0f;
    for (uint dirIdx = 0u; dirIdx < 4u; ++dirIdx) {
        const float2 dir = dirsFb[dirIdx];
        for (uint st = 1u; st <= 2u; ++st) {
            const float rf = (st == 1u ? 0.35f : 0.85f) * aoRadiusSh;
            const int2 sp = clamp(int2(gid) + int2(round(dir * rf)), int2(0), shMax);
            const float2 spUv = (float2(sp) + 0.5f) * invSh;
            const float zS = float(inLinDepth.sample(sShNear, spUv).g);
            if (zS <= 0.0f) continue;
            const float3 delta = sh_view_pos(spUv, zS) - P;
            const float dist = length(delta);
            const float rel = dist * invAoRadius;
            if (dist > 1e-5f && rel < 1.15f) {
                const float nd = max(0.0f, dot(N, delta / dist) - 0.14f);
                const float fall = saturate(1.0f - rel * rel * 0.75f);
                aoOcc += nd * fall;
            }
        }
    }
    const float contactAo = saturate(aoOcc * 0.25f) * (sscsAoBase * shModeMul);

    const float totalOcc = saturate(max(castShadow, contactAo) + 0.30f * min(castShadow, contactAo));
    const float minVis = min(sscsMinVis + minVisBoost, 0.92f);
    const float vis = max(1.0f - totalOcc * nearFade, minVis);
    outShadow.write(half4(half(vis), half(zC), 0.0h, 1.0h), gid);
}

static inline void shadow_bilateral_blur_axis(
    texture2d<half, access::sample> inShDepth,
    texture2d<half, access::write>  outShDepth,
    texture2d<half, access::sample> inAoMask,
    constant Nds3DShadowParams&     p,
    uint2 gid,
    int2 axis) {
    if (gid.x >= p.shWidth || gid.y >= p.shHeight) return;

    constexpr sampler sShNear(coord::normalized, address::clamp_to_edge, filter::nearest);
    const float2 invSh = 1.0f / float2(float(p.shWidth), float(p.shHeight));
    const float2 uvC = (float2(gid) + 0.5f) * invSh;
    const half2 self = inShDepth.sample(sShNear, uvC).rg;
    const float zC = float(self.g);
    if (zC <= 0.0f) {
        outShDepth.write(half4(1.0h, -1.0h, 0.0h, 1.0h), gid);
        return;
    }

    const bool actorOnlyAo = ((p.pad0 & 1u) != 0u);
    if (actorOnlyAo && inAoMask.sample(sShNear, uvC).r < 0.5h) {
        outShDepth.write(half4(1.0h, half(zC), 0.0h, 1.0h), gid);
        return;
    }

    const float2 stepUv = float2(axis) * invSh;
    const float invTol = 1.0f / ((actorOnlyAo ? 0.068f : 0.045f) * zC + 1e-4f);
    constexpr float kW5[3] = { 1.0f, 0.80f, 0.42f };
    constexpr float kW7[4] = { 1.0f, 0.86f, 0.58f, 0.30f };
    const int maxK = actorOnlyAo ? 3 : 2;

    float acc = float(self.r);
    float wSum = 1.0f;
    for (int k = 1; k <= maxK; ++k) {
        const float sw = actorOnlyAo ? kW7[k] : kW5[k];
        const float2 off = stepUv * float(k);
        const float2 uvPos = uvC + off;
        const half2 sPos = inShDepth.sample(sShNear, uvPos).rg;
        const float zPos = float(sPos.g);
        if (zPos > 0.0f && (!actorOnlyAo || inAoMask.sample(sShNear, uvPos).r >= 0.5h)) {
            const float x = abs(zPos - zC) * invTol;
            const float w = sw / (1.0f + x + 0.5f * x * x);
            acc += float(sPos.r) * w;
            wSum += w;
        }
        const float2 uvNeg = uvC - off;
        const half2 sNeg = inShDepth.sample(sShNear, uvNeg).rg;
        const float zNeg = float(sNeg.g);
        if (zNeg > 0.0f && (!actorOnlyAo || inAoMask.sample(sShNear, uvNeg).r >= 0.5h)) {
            const float x = abs(zNeg - zC) * invTol;
            const float w = sw / (1.0f + x + 0.5f * x * x);
            acc += float(sNeg.r) * w;
            wSum += w;
        }
    }
    outShDepth.write(half4(half(saturate(acc / max(wSum, 1e-5f))), half(zC), 0.0h, 1.0h), gid);
}

// Pass 2: Horizontal depth- & actor-mask-guided bilateral blur on RG16Float shadow+depth texture
kernel void nds3d_shadow_blur_h(
    texture2d<half, access::sample> inShDepth  [[texture(0)]],
    texture2d<half, access::write>  outShDepth [[texture(1)]],
    texture2d<half, access::sample> inAoMask   [[texture(2)]],
    constant Nds3DShadowParams&     p          [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
    shadow_bilateral_blur_axis(inShDepth, outShDepth, inAoMask, p, gid, int2(1, 0));
}

// Pass 3: Vertical depth- & actor-mask-guided bilateral blur on RG16Float shadow+depth texture
kernel void nds3d_shadow_blur_v(
    texture2d<half, access::sample> inShDepth  [[texture(0)]],
    texture2d<half, access::write>  outShDepth [[texture(1)]],
    texture2d<half, access::sample> inAoMask   [[texture(2)]],
    constant Nds3DShadowParams&     p          [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
    shadow_bilateral_blur_axis(inShDepth, outShDepth, inAoMask, p, gid, int2(0, 1));
}

static inline half aa_safe_luma(half4 c, half fallbackLuma) {
    return (c.a >= 0.5h) ? sh_luma(c.rgb) : fallbackLuma;
}

static inline half aa_safe_metric(half4 c, half3 w, half fallbackVal) {
    return (c.a >= 0.5h) ? dot(c.rgb, w) : fallbackVal;
}

static inline half aa_chroma_diff(half4 a, half4 b) {
    if (a.a < 0.5h || b.a < 0.5h) return 0.0h;
    const half3 d = abs(a.rgb - b.rgb);
    const half lumaD = abs(sh_luma(a.rgb) - sh_luma(b.rgb));
    const half maxC = max(d.r, max(d.g, d.b));
    return max(lumaD, maxC * 0.72h);
}

// Pass 4 (FUSED SINGLE FULL-RES PASS): Progressive Subpixel Morphological Edge-Directed AA
// + Depth-Guided Bilateral Shadow Upsample (single RG16Float read, zero exp()).
kernel void nds3d_post_enhance(
    texture2d<half,  access::sample> inColor       [[texture(0)]],
    texture2d<float, access::read>   inDepth       [[texture(1)]],
    texture2d<half,  access::read>   inShadowDepth [[texture(2)]],
    texture2d<half,  access::write>  outColor      [[texture(3)]],
    texture2d<half,  access::sample> inAoMask      [[texture(4)]],
    constant Nds3DShadowParams&      p             [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.fbWidth || gid.y >= p.fbHeight) return;

    constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);
    constexpr sampler sLin(coord::normalized, address::clamp_to_edge, filter::linear);
    const float2 invFb = 1.0f / float2(float(p.fbWidth), float(p.fbHeight));
    const float2 uv = (float2(gid) + 0.5f) * invFb;

    const half4 cM = inColor.sample(sNear, uv);
    if (cM.a < 0.05h) {
        if ((p.pad0 & 2u) != 0u) {
            // Dilate 1-px opaque RGB into transparent border (keeping a=0) so MetalFX
            // upscaling never bleeds dark clear-color halos into bright 3D silhouettes over 2D skyboxes.
            const half4 n0 = inColor.sample(sNear, uv + float2(0.0f, -invFb.y));
            const half4 n1 = inColor.sample(sNear, uv + float2(0.0f,  invFb.y));
            const half4 n2 = inColor.sample(sNear, uv + float2(-invFb.x, 0.0f));
            const half4 n3 = inColor.sample(sNear, uv + float2( invFb.x, 0.0f));
            half3 acc = half3(0.0h);
            half w = 0.0h;
            if (n0.a >= 0.5h) { acc += n0.rgb; w += 1.0h; }
            if (n1.a >= 0.5h) { acc += n1.rgb; w += 1.0h; }
            if (n2.a >= 0.5h) { acc += n2.rgb; w += 1.0h; }
            if (n3.a >= 0.5h) { acc += n3.rgb; w += 1.0h; }
            if (w > 0.0h) {
                outColor.write(half4(acc / w, 0.0h), gid);
                return;
            }
        }
        outColor.write(cM, gid);
        return;
    }

    half3 rgb = cM.rgb;

    // 1. Optional Fast Subpixel Edge-Directed Anti-Aliasing (alpha-cutout safe; preset 3 = SMAA Ultra Max)
    if (p.aaPreset > 0u && cM.a >= 0.5h) {
        const bool isUltra = (p.aaPreset >= 3u);
        const half lM = sh_luma(rgb);
        const half4 cN = inColor.sample(sNear, uv + float2(0.0f, -invFb.y));
        const half4 cS = inColor.sample(sNear, uv + float2(0.0f,  invFb.y));
        const half4 cW = inColor.sample(sNear, uv + float2(-invFb.x, 0.0f));
        const half4 cE = inColor.sample(sNear, uv + float2( invFb.x, 0.0f));

        const half lN = aa_safe_luma(cN, lM);
        const half lS = aa_safe_luma(cS, lM);
        const half lW = aa_safe_luma(cW, lM);
        const half lE = aa_safe_luma(cE, lM);

        const half lMin = min(lM, min(min(lN, lS), min(lW, lE)));
        const half lMax = max(lM, max(max(lN, lS), max(lW, lE)));
        const half lRange = lMax - lMin;

        half cRange = lRange;
        if (isUltra) {
            const half cdN = aa_chroma_diff(cN, cM);
            const half cdS = aa_chroma_diff(cS, cM);
            const half cdW = aa_chroma_diff(cW, cM);
            const half cdE = aa_chroma_diff(cE, cM);
            cRange = max(lRange, max(max(cdN, cdS), max(cdW, cdE)));
        }

        const half edgeMin = isUltra ? 0.022h : ((p.aaPreset >= 2u) ? 0.050h : 0.068h);
        const half edgeRel = isUltra ? 0.060h : ((p.aaPreset >= 2u) ? 0.125h : 0.16h);

        if (cRange >= max(edgeMin, lMax * edgeRel)) {
            half3 metricW = half3(0.2126h, 0.7152h, 0.0722h);
            half mM = lM, mN = lN, mS = lS, mW = lW, mE = lE, mRange = lRange;
            if (isUltra && lRange < cRange * 0.80h) {
                const half3 dN = (cN.a >= 0.5h) ? abs(cN.rgb - rgb) : half3(0.0h);
                const half3 dS = (cS.a >= 0.5h) ? abs(cS.rgb - rgb) : half3(0.0h);
                const half3 dW = (cW.a >= 0.5h) ? abs(cW.rgb - rgb) : half3(0.0h);
                const half3 dE = (cE.a >= 0.5h) ? abs(cE.rgb - rgb) : half3(0.0h);
                const half3 dMax = max(max(dN, dS), max(dW, dE));
                metricW = (dMax.r >= dMax.g && dMax.r >= dMax.b)
                              ? half3(1.0h, 0.0h, 0.0h)
                              : ((dMax.g >= dMax.b) ? half3(0.0h, 1.0h, 0.0h) : half3(0.0h, 0.0h, 1.0h));
                mM = dot(rgb, metricW);
                mN = aa_safe_metric(cN, metricW, mM);
                mS = aa_safe_metric(cS, metricW, mM);
                mW = aa_safe_metric(cW, metricW, mM);
                mE = aa_safe_metric(cE, metricW, mM);
                mRange = max(mM, max(max(mN, mS), max(mW, mE))) - min(mM, min(min(mN, mS), min(mW, mE)));
            }

            const half mNW = aa_safe_metric(inColor.sample(sNear, uv + float2(-invFb.x, -invFb.y)), metricW, mM);
            const half mNE = aa_safe_metric(inColor.sample(sNear, uv + float2( invFb.x, -invFb.y)), metricW, mM);
            const half mSW = aa_safe_metric(inColor.sample(sNear, uv + float2(-invFb.x,  invFb.y)), metricW, mM);
            const half mSE = aa_safe_metric(inColor.sample(sNear, uv + float2( invFb.x,  invFb.y)), metricW, mM);

            const half mNS = mN + mS;
            const half mWE = mW + mE;
            const half edgeH = abs(-2.0h * mW + (mNW + mSW)) + 2.0h * abs(-2.0h * mM + mNS) + abs(-2.0h * mE + (mNE + mSE));
            const half edgeV = abs(-2.0h * mN + (mNW + mNE)) + 2.0h * abs(-2.0h * mM + mWE) + abs(-2.0h * mS + (mSW + mSE));
            const bool isHoriz = (edgeH >= edgeV);

            const half m1 = isHoriz ? mN : mW;
            const half m2 = isHoriz ? mS : mE;
            const half g1 = abs(m1 - mM);
            const half g2 = abs(m2 - mM);
            const bool is1Steeper = (g1 >= g2);
            const half gradScaled = 0.25h * max(g1, g2);

            float stepLen = isHoriz ? invFb.y : invFb.x;
            half mLocalAvg;
            if (is1Steeper) {
                stepLen = -stepLen;
                mLocalAvg = 0.5h * (m1 + mM);
            } else {
                mLocalAvg = 0.5h * (m2 + mM);
            }

            float2 curUv = uv;
            if (isHoriz) curUv.y += stepLen * 0.5f;
            else         curUv.x += stepLen * 0.5f;

            const float2 tang = isHoriz ? float2(invFb.x, 0.0f) : float2(0.0f, invFb.y);
            float2 uv1 = curUv - tang;
            float2 uv2 = curUv + tang;

            half mEnd1 = aa_safe_metric(inColor.sample(sLin, uv1), metricW, mLocalAvg) - mLocalAvg;
            half mEnd2 = aa_safe_metric(inColor.sample(sLin, uv2), metricW, mLocalAvg) - mLocalAvg;
            bool done1 = abs(mEnd1) >= gradScaled;
            bool done2 = abs(mEnd2) >= gradScaled;

            constexpr float kUltraStrides[8] = { 1.0f, 1.5f, 2.0f, 2.5f, 3.5f, 4.5f, 6.0f, 8.0f };
            const uint maxIter = isUltra ? 8u : ((p.aaPreset >= 2u) ? 3u : 2u);
            for (uint it = 0u; it < maxIter && (!done1 || !done2); ++it) {
                const float stride = isUltra ? kUltraStrides[it] : ((it == 0u) ? 1.5f : ((it == 1u) ? 2.5f : 4.0f));
                if (!done1) {
                    uv1 -= tang * stride;
                    mEnd1 = aa_safe_metric(inColor.sample(sLin, uv1), metricW, mLocalAvg) - mLocalAvg;
                    done1 = abs(mEnd1) >= gradScaled;
                }
                if (!done2) {
                    uv2 += tang * stride;
                    mEnd2 = aa_safe_metric(inColor.sample(sLin, uv2), metricW, mLocalAvg) - mLocalAvg;
                    done2 = abs(mEnd2) >= gradScaled;
                }
            }

            const float dist1 = isHoriz ? (uv.x - uv1.x) : (uv.y - uv1.y);
            const float dist2 = isHoriz ? (uv2.x - uv.x) : (uv2.y - uv.y);
            const bool isDir1 = (dist1 < dist2);
            const float distFinal = min(dist1, dist2);
            const float edgeSpan = max(dist1 + dist2, 1e-6f);
            const bool isCenterSmaller = (mM < mLocalAvg);
            const bool correctVar = ((isDir1 ? mEnd1 : mEnd2) < 0.0h) != isCenterSmaller;
            float edgeOff = correctVar ? max(0.0f, 0.5f - distFinal / edgeSpan) : 0.0f;

            // Gentle subpixel aliasing smoothing for thin diagonal geometry lines
            const half mAvg = (2.0h * (mNS + mWE) + (mNW + mNE + mSW + mSE)) * (1.0h / 12.0h);
            const half subTmp = clamp(abs(mAvg - mM) / max(mRange, 1e-4h), 0.0h, 1.0h);
            const half subSmooth = (-2.0h * subTmp + 3.0h) * subTmp * subTmp;
            const float subCap = isUltra ? 0.72f : ((p.aaPreset >= 2u) ? 0.55f : 0.38f);
            const float subOff = float(subSmooth * subSmooth) * subCap;
            const float finalOff = max(edgeOff, subOff);

            if (finalOff > 0.01f) {
                float2 sampleUv = uv;
                if (isHoriz) sampleUv.y += finalOff * stepLen;
                else         sampleUv.x += finalOff * stepLen;
                const half4 blended = inColor.sample(sLin, sampleUv);
                if (blended.a >= 0.95h) {
                    rgb = blended.rgb;
                }
                if (isUltra && min(edgeH, edgeV) > max(edgeH, edgeV) * 0.45h && finalOff > 0.05f) {
                    const half o1 = isHoriz ? mW : mN;
                    const half o2 = isHoriz ? mE : mS;
                    const float oStep = (abs(o1 - mM) >= abs(o2 - mM))
                                            ? -(isHoriz ? invFb.x : invFb.y)
                                            :  (isHoriz ? invFb.x : invFb.y);
                    float2 orthoUv = uv;
                    if (isHoriz) orthoUv.x += finalOff * 0.35f * oStep;
                    else         orthoUv.y += finalOff * 0.35f * oStep;
                    const half4 orthoBlended = inColor.sample(sLin, orthoUv);
                    if (orthoBlended.a >= 0.95h) {
                        rgb = mix(rgb, orthoBlended.rgb, 0.28h);
                    }
                }
            }
        }
    }

    // 2. Optional Depth- & Actor-Mask-Guided Bilateral Upsample of Quarter-Res Realistic Shadows
    //    Gates full-res MXAO smoothly by inAoMask (zero floor bleed around boots, zero 19.66 MiB
    //    inDepth read on unoccluded/non-actor pixels).
    if ((p.shadowMode & 3u) > 0u) {
        const bool actorOnlyAo = ((p.pad0 & 1u) != 0u);
        const half aoMask = actorOnlyAo ? smoothstep(0.28h, 0.72h, inAoMask.sample(sLin, uv).r) : 1.0h;
        if (aoMask > 0.004h) {
            const float2 shSize = float2(float(max(p.shWidth, 1u)), float(max(p.shHeight, 1u)));
            const int2 shMax = int2(int(max(p.shWidth, 1u)) - 1, int(max(p.shHeight, 1u)) - 1);
            const float2 shCoord = uv * shSize - 0.5f;
            const int2 s0 = clamp(int2(floor(shCoord)), int2(0), shMax);
            const int2 s1 = min(s0 + int2(1, 1), shMax);
            const half2 sh00 = inShadowDepth.read(uint2(s0.x, s0.y)).rg;
            const half2 sh10 = inShadowDepth.read(uint2(s1.x, s0.y)).rg;
            const half2 sh01 = inShadowDepth.read(uint2(s0.x, s1.y)).rg;
            const half2 sh11 = inShadowDepth.read(uint2(s1.x, s1.y)).rg;
            const half vMin = min(min(sh00.r, sh10.r), min(sh01.r, sh11.r));
            if (vMin < 0.996h) {
                const float2 shGatherUv = (float2(s0) + 1.0f) / shSize;
                const half4 gM = actorOnlyAo ? inAoMask.gather(sNear, shGatherUv, int2(0), component::x) : half4(1.0h);
                const half mMin = min(min(gM.w, gM.z), min(gM.x, gM.y));
                const half vMax = max(max(sh00.r, sh10.r), max(sh01.r, sh11.r));
                const half zMin = min(min(sh00.g, sh10.g), min(sh01.g, sh11.g));
                const half zMax = max(max(sh00.g, sh10.g), max(sh01.g, sh11.g));
                const float2 fr = saturate(shCoord - float2(s0));
                const half3 deepShadow = sh_theme_deep_shadow(rgb, p.shadowMode);
                const bool allActorTaps = (!actorOnlyAo) || (mMin >= 0.5h);
                const bool flatAo = allActorTaps && (zMin > 0.0h) && ((vMax - vMin) <= 0.06h || float(zMax) <= float(zMin) * 1.18f);
                const bool tinySkyAo = allActorTaps && (zMin <= 0.0h) && ((vMax - vMin) <= 0.04h);
                if (flatAo || tinySkyAo) {
                    const half vis = mix(1.0h, half(saturate(mix(
                        mix(float(sh00.r), float(sh10.r), fr.x),
                        mix(float(sh01.r), float(sh11.r), fr.x),
                        fr.y))), aoMask);
                    rgb = clamp(mix(deepShadow, rgb, vis), half3(0.0h), half3(1.0h));
                } else {
                    const float dC = inDepth.read(gid).r;
                    if (!sh_is_sky_depth(dC, p.clearDepth)) {
                        const float zC = sh_linear_depth(dC, p.useWBuffer);
                        const half2 shd[4] = { sh00, sh10, sh01, sh11 };
                        const half m4[4]   = { gM.w, gM.z, gM.x, gM.y };
                        const float bw[4] = {
                            (1.0f - fr.x) * (1.0f - fr.y), fr.x * (1.0f - fr.y),
                            (1.0f - fr.x) * fr.y,          fr.x * fr.y
                        };

                        float shAcc = 0.0f;
                        float wAcc = 0.0f;
                        const float invTol = 1.0f / (0.055f * zC + 1e-4f);
                        for (int i = 0; i < 4; ++i) {
                            const float zs = float(shd[i].g);
                            const float dx = abs(zs - zC) * invTol;
                            const float dw = (zs > 0.0f) ? (1.0f / (1.0f + dx + 0.5f * dx * dx)) : 0.01f;
                            const float mw = actorOnlyAo ? ((m4[i] >= 0.5h) ? 1.0f : 0.0005f) : 1.0f;
                            const float w = bw[i] * dw * mw + 1e-5f;
                            shAcc += float(shd[i].r) * w;
                            wAcc += w;
                        }
                        const half vis = mix(1.0h, half(saturate(shAcc / max(wAcc, 1e-5f))), aoMask);
                        rgb = clamp(mix(deepShadow, rgb, vis), half3(0.0h), half3(1.0h));
                    }
                }
            }
        }
    }

    outColor.write(half4(clamp(rgb, half3(0.0h), half3(1.0h)), cM.a), gid);
}

// Pass 4 (Render-Pass Compressed Path): Fullscreen fragment shader writing to a
// RenderTarget-only (NO ShaderWrite) RGBA8Unorm texture to unlock Apple Lossless
// Compression on both PostEnhance write and Compose4 read, with gather4 shadow fast-skip.
fragment half4 nds3d_post_enhance_fragment(
    Nds3DFullOut                     in            [[stage_in]],
    texture2d<half,  access::sample> inColor       [[texture(0)]],
    texture2d<float, access::read>   inDepth       [[texture(1)]],
    texture2d<half,  access::sample> inShadowDepth [[texture(2)]],
    texture2d<half,  access::sample> inAoMask      [[texture(3)]],
    constant Nds3DShadowParams&      p             [[buffer(0)]]) {
    constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);
    constexpr sampler sLin(coord::normalized, address::clamp_to_edge, filter::linear);
    const uint2 gid = uint2(in.pos.xy);
    const float2 invFb = 1.0f / float2(float(p.fbWidth), float(p.fbHeight));
    const float2 uv = in.uv;

    const half4 cM = inColor.sample(sNear, uv);
    if (cM.a < 0.05h) {
        if ((p.pad0 & 2u) != 0u) {
            const half4 n0 = inColor.sample(sNear, uv + float2(0.0f, -invFb.y));
            const half4 n1 = inColor.sample(sNear, uv + float2(0.0f,  invFb.y));
            const half4 n2 = inColor.sample(sNear, uv + float2(-invFb.x, 0.0f));
            const half4 n3 = inColor.sample(sNear, uv + float2( invFb.x, 0.0f));
            half3 acc = half3(0.0h);
            half w = 0.0h;
            if (n0.a >= 0.5h) { acc += n0.rgb; w += 1.0h; }
            if (n1.a >= 0.5h) { acc += n1.rgb; w += 1.0h; }
            if (n2.a >= 0.5h) { acc += n2.rgb; w += 1.0h; }
            if (n3.a >= 0.5h) { acc += n3.rgb; w += 1.0h; }
            if (w > 0.0h) {
                return half4(acc / w, 0.0h);
            }
        }
        return cM;
    }

    half3 rgb = cM.rgb;

    // 1. Optional Fast Subpixel Edge-Directed Anti-Aliasing (alpha-cutout safe; preset 3 = SMAA Ultra Max)
    if (p.aaPreset > 0u && cM.a >= 0.5h) {
        const bool isUltra = (p.aaPreset >= 3u);
        const half lM = sh_luma(rgb);
        const half4 cN = inColor.sample(sNear, uv + float2(0.0f, -invFb.y));
        const half4 cS = inColor.sample(sNear, uv + float2(0.0f,  invFb.y));
        const half4 cW = inColor.sample(sNear, uv + float2(-invFb.x, 0.0f));
        const half4 cE = inColor.sample(sNear, uv + float2( invFb.x, 0.0f));

        const half lN = aa_safe_luma(cN, lM);
        const half lS = aa_safe_luma(cS, lM);
        const half lW = aa_safe_luma(cW, lM);
        const half lE = aa_safe_luma(cE, lM);

        const half lMin = min(lM, min(min(lN, lS), min(lW, lE)));
        const half lMax = max(lM, max(max(lN, lS), max(lW, lE)));
        const half lRange = lMax - lMin;

        half cRange = lRange;
        if (isUltra) {
            const half cdN = aa_chroma_diff(cN, cM);
            const half cdS = aa_chroma_diff(cS, cM);
            const half cdW = aa_chroma_diff(cW, cM);
            const half cdE = aa_chroma_diff(cE, cM);
            cRange = max(lRange, max(max(cdN, cdS), max(cdW, cdE)));
        }

        const half edgeMin = isUltra ? 0.022h : ((p.aaPreset >= 2u) ? 0.050h : 0.068h);
        const half edgeRel = isUltra ? 0.060h : ((p.aaPreset >= 2u) ? 0.125h : 0.16h);

        if (cRange >= max(edgeMin, lMax * edgeRel)) {
            half3 metricW = half3(0.2126h, 0.7152h, 0.0722h);
            half mM = lM, mN = lN, mS = lS, mW = lW, mE = lE, mRange = lRange;
            if (isUltra && lRange < cRange * 0.80h) {
                const half3 dN = (cN.a >= 0.5h) ? abs(cN.rgb - rgb) : half3(0.0h);
                const half3 dS = (cS.a >= 0.5h) ? abs(cS.rgb - rgb) : half3(0.0h);
                const half3 dW = (cW.a >= 0.5h) ? abs(cW.rgb - rgb) : half3(0.0h);
                const half3 dE = (cE.a >= 0.5h) ? abs(cE.rgb - rgb) : half3(0.0h);
                const half3 dMax = max(max(dN, dS), max(dW, dE));
                metricW = (dMax.r >= dMax.g && dMax.r >= dMax.b)
                              ? half3(1.0h, 0.0h, 0.0h)
                              : ((dMax.g >= dMax.b) ? half3(0.0h, 1.0h, 0.0h) : half3(0.0h, 0.0h, 1.0h));
                mM = dot(rgb, metricW);
                mN = aa_safe_metric(cN, metricW, mM);
                mS = aa_safe_metric(cS, metricW, mM);
                mW = aa_safe_metric(cW, metricW, mM);
                mE = aa_safe_metric(cE, metricW, mM);
                mRange = max(mM, max(max(mN, mS), max(mW, mE))) - min(mM, min(min(mN, mS), min(mW, mE)));
            }

            const half mNW = aa_safe_metric(inColor.sample(sNear, uv + float2(-invFb.x, -invFb.y)), metricW, mM);
            const half mNE = aa_safe_metric(inColor.sample(sNear, uv + float2( invFb.x, -invFb.y)), metricW, mM);
            const half mSW = aa_safe_metric(inColor.sample(sNear, uv + float2(-invFb.x,  invFb.y)), metricW, mM);
            const half mSE = aa_safe_metric(inColor.sample(sNear, uv + float2( invFb.x,  invFb.y)), metricW, mM);

            const half mNS = mN + mS;
            const half mWE = mW + mE;
            const half edgeH = abs(-2.0h * mW + (mNW + mSW)) + 2.0h * abs(-2.0h * mM + mNS) + abs(-2.0h * mE + (mNE + mSE));
            const half edgeV = abs(-2.0h * mN + (mNW + mNE)) + 2.0h * abs(-2.0h * mM + mWE) + abs(-2.0h * mS + (mSW + mSE));
            const bool isHoriz = (edgeH >= edgeV);

            const half m1 = isHoriz ? mN : mW;
            const half m2 = isHoriz ? mS : mE;
            const half g1 = abs(m1 - mM);
            const half g2 = abs(m2 - mM);
            const bool is1Steeper = (g1 >= g2);
            const half gradScaled = 0.25h * max(g1, g2);

            float stepLen = isHoriz ? invFb.y : invFb.x;
            half mLocalAvg;
            if (is1Steeper) {
                stepLen = -stepLen;
                mLocalAvg = 0.5h * (m1 + mM);
            } else {
                mLocalAvg = 0.5h * (m2 + mM);
            }

            float2 curUv = uv;
            if (isHoriz) curUv.y += stepLen * 0.5f;
            else         curUv.x += stepLen * 0.5f;

            const float2 tang = isHoriz ? float2(invFb.x, 0.0f) : float2(0.0f, invFb.y);
            float2 uv1 = curUv - tang;
            float2 uv2 = curUv + tang;

            half mEnd1 = aa_safe_metric(inColor.sample(sLin, uv1), metricW, mLocalAvg) - mLocalAvg;
            half mEnd2 = aa_safe_metric(inColor.sample(sLin, uv2), metricW, mLocalAvg) - mLocalAvg;
            bool done1 = abs(mEnd1) >= gradScaled;
            bool done2 = abs(mEnd2) >= gradScaled;

            constexpr float kUltraStrides[8] = { 1.0f, 1.5f, 2.0f, 2.5f, 3.5f, 4.5f, 6.0f, 8.0f };
            const uint maxIter = isUltra ? 8u : ((p.aaPreset >= 2u) ? 3u : 2u);
            for (uint it = 0u; it < maxIter && (!done1 || !done2); ++it) {
                const float stride = isUltra ? kUltraStrides[it] : ((it == 0u) ? 1.5f : ((it == 1u) ? 2.5f : 4.0f));
                if (!done1) {
                    uv1 -= tang * stride;
                    mEnd1 = aa_safe_metric(inColor.sample(sLin, uv1), metricW, mLocalAvg) - mLocalAvg;
                    done1 = abs(mEnd1) >= gradScaled;
                }
                if (!done2) {
                    uv2 += tang * stride;
                    mEnd2 = aa_safe_metric(inColor.sample(sLin, uv2), metricW, mLocalAvg) - mLocalAvg;
                    done2 = abs(mEnd2) >= gradScaled;
                }
            }

            const float dist1 = isHoriz ? (uv.x - uv1.x) : (uv.y - uv1.y);
            const float dist2 = isHoriz ? (uv2.x - uv.x) : (uv2.y - uv.y);
            const bool isDir1 = (dist1 < dist2);
            const float distFinal = min(dist1, dist2);
            const float edgeSpan = max(dist1 + dist2, 1e-6f);
            const bool isCenterSmaller = (mM < mLocalAvg);
            const bool correctVar = ((isDir1 ? mEnd1 : mEnd2) < 0.0h) != isCenterSmaller;
            float edgeOff = correctVar ? max(0.0f, 0.5f - distFinal / edgeSpan) : 0.0f;

            const half mAvg = (2.0h * (mNS + mWE) + (mNW + mNE + mSW + mSE)) * (1.0h / 12.0h);
            const half subTmp = clamp(abs(mAvg - mM) / max(mRange, 1e-4h), 0.0h, 1.0h);
            const half subSmooth = (-2.0h * subTmp + 3.0h) * subTmp * subTmp;
            const float subCap = isUltra ? 0.72f : ((p.aaPreset >= 2u) ? 0.55f : 0.38f);
            const float subOff = float(subSmooth * subSmooth) * subCap;
            const float finalOff = max(edgeOff, subOff);

            if (finalOff > 0.01f) {
                float2 sampleUv = uv;
                if (isHoriz) sampleUv.y += finalOff * stepLen;
                else         sampleUv.x += finalOff * stepLen;
                const half4 blended = inColor.sample(sLin, sampleUv);
                if (blended.a >= 0.95h) {
                    rgb = blended.rgb;
                }
                if (isUltra && min(edgeH, edgeV) > max(edgeH, edgeV) * 0.45h && finalOff > 0.05f) {
                    const half o1 = isHoriz ? mW : mN;
                    const half o2 = isHoriz ? mE : mS;
                    const float oStep = (abs(o1 - mM) >= abs(o2 - mM))
                                            ? -(isHoriz ? invFb.x : invFb.y)
                                            :  (isHoriz ? invFb.x : invFb.y);
                    float2 orthoUv = uv;
                    if (isHoriz) orthoUv.x += finalOff * 0.35f * oStep;
                    else         orthoUv.y += finalOff * 0.35f * oStep;
                    const half4 orthoBlended = inColor.sample(sLin, orthoUv);
                    if (orthoBlended.a >= 0.95h) {
                        rgb = mix(rgb, orthoBlended.rgb, 0.28h);
                    }
                }
            }
        }
    }

    // 2. Depth- & Actor-Mask-Guided Bilateral Upsample via gather4 (zero floor bleed around boots,
    //    L2 mask fast-skip skips shadow & 19.66 MiB depth reads on ~90% non-actor pixels)
    if ((p.shadowMode & 3u) > 0u) {
        const bool actorOnlyAo = ((p.pad0 & 1u) != 0u);
        const half aoMask = actorOnlyAo ? smoothstep(0.28h, 0.72h, inAoMask.sample(sLin, uv).r) : 1.0h;
        if (aoMask > 0.004h) {
            const float2 shSize = float2(float(max(p.shWidth, 1u)), float(max(p.shHeight, 1u)));
            const int2 shMax = int2(int(max(p.shWidth, 1u)) - 1, int(max(p.shHeight, 1u)) - 1);
            const float2 shCoord = uv * shSize - 0.5f;
            const int2 s0 = clamp(int2(floor(shCoord)), int2(0), shMax);
            const float2 shGatherUv = (float2(s0) + 1.0f) / shSize;
            const half4 gV = inShadowDepth.gather(sNear, shGatherUv, int2(0), component::x);
            const half vMin = min(min(gV.w, gV.z), min(gV.x, gV.y));
            if (vMin < 0.996h) {
                const half4 gZ = inShadowDepth.gather(sNear, shGatherUv, int2(0), component::y);
                const half4 gM = actorOnlyAo ? inAoMask.gather(sNear, shGatherUv, int2(0), component::x) : half4(1.0h);
                const half mMin = min(min(gM.w, gM.z), min(gM.x, gM.y));
                const half vMax = max(max(gV.w, gV.z), max(gV.x, gV.y));
                const half zMin = min(min(gZ.w, gZ.z), min(gZ.x, gZ.y));
                const half zMax = max(max(gZ.w, gZ.z), max(gZ.x, gZ.y));
                const float2 fr = saturate(shCoord - float2(s0));
                const half3 deepShadow = sh_theme_deep_shadow(rgb, p.shadowMode);
                const bool allActorTaps = (!actorOnlyAo) || (mMin >= 0.5h);
                const bool flatAo = allActorTaps && (zMin > 0.0h) && ((vMax - vMin) <= 0.06h || float(zMax) <= float(zMin) * 1.18f);
                const bool tinySkyAo = allActorTaps && (zMin <= 0.0h) && ((vMax - vMin) <= 0.04h);
                if (flatAo || tinySkyAo) {
                    const half vis = mix(1.0h, half(saturate(mix(
                        mix(float(gV.w), float(gV.z), fr.x),
                        mix(float(gV.x), float(gV.y), fr.x),
                        fr.y))), aoMask);
                    rgb = clamp(mix(deepShadow, rgb, vis), half3(0.0h), half3(1.0h));
                } else {
                    const float dC = inDepth.read(gid).r;
                    if (!sh_is_sky_depth(dC, p.clearDepth)) {
                        const float zC = sh_linear_depth(dC, p.useWBuffer);
                        const half vis4[4] = { gV.w, gV.z, gV.x, gV.y };
                        const half z4[4]   = { gZ.w, gZ.z, gZ.x, gZ.y };
                        const half m4[4]   = { gM.w, gM.z, gM.x, gM.y };
                        const float bw[4] = {
                            (1.0f - fr.x) * (1.0f - fr.y), fr.x * (1.0f - fr.y),
                            (1.0f - fr.x) * fr.y,          fr.x * fr.y
                        };

                        float shAcc = 0.0f;
                        float wAcc = 0.0f;
                        const float invTol = 1.0f / (0.055f * zC + 1e-4f);
                        for (int i = 0; i < 4; ++i) {
                            const float zs = float(z4[i]);
                            const float dx = abs(zs - zC) * invTol;
                            const float dw = (zs > 0.0f) ? (1.0f / (1.0f + dx + 0.5f * dx * dx)) : 0.01f;
                            const float mw = actorOnlyAo ? ((m4[i] >= 0.5h) ? 1.0f : 0.0005f) : 1.0f;
                            const float w = bw[i] * dw * mw + 1e-5f;
                            shAcc += float(vis4[i]) * w;
                            wAcc += w;
                        }
                        const half vis = mix(1.0h, half(saturate(shAcc / max(wAcc, 1e-5f))), aoMask);
                        rgb = clamp(mix(deepShadow, rgb, vis), half3(0.0h), half3(1.0h));
                    }
                }
            }
        }
    }

    return half4(clamp(rgb, half3(0.0h), half3(1.0h)), cM.a);
}

struct Nds3DIndoorProbeParams {
    uint clearIsBlack;
    uint pad0;
    uint pad1;
    uint pad2;
};

kernel void nds3d_probe_indoor_void(
    texture2d<half, access::sample>  inColor  [[texture(0)]],
    device uint*                     outStats [[buffer(0)]],
    constant Nds3DIndoorProbeParams& p        [[buffer(1)]],
    uint2 lid [[thread_position_in_threadgroup]]) {
    threadgroup atomic_uint sAcc[6];
    const uint tid = lid.y * 16u + lid.x;
    if (tid < 6u) {
        atomic_store_explicit(&sAcc[tid], 0u, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);
    uint lSumL = 0u, lBright = 0u, lBlk6 = 0u, lBdr6 = 0u, lBlk12 = 0u, lBdr12 = 0u;
    for (uint sy = 0u; sy < 2u; ++sy) {
        const uint gy = lid.y * 2u + sy;
        const float v = (float(gy) + 0.5f) * (1.0f / 24.0f);
        const bool bdrY = (gy < 2u || gy >= 22u);
        for (uint sx = 0u; sx < 2u; ++sx) {
            const uint gx = lid.x * 2u + sx;
            const float u = (float(gx) + 0.5f) * (1.0f / 32.0f);
            const bool isBdr = bdrY || (gx < 3u || gx >= 29u);
            const half4 c = inColor.sample(sNear, float2(u, v));
            uint r8, g8, b8;
            if (c.a >= 0.05h) {
                r8 = uint(clamp(c.r, 0.0h, 1.0h) * 255.0h + 0.5h);
                g8 = uint(clamp(c.g, 0.0h, 1.0h) * 255.0h + 0.5h);
                b8 = uint(clamp(c.b, 0.0h, 1.0h) * 255.0h + 0.5h);
            } else if (p.clearIsBlack != 0u) {
                r8 = 0u; g8 = 0u; b8 = 0u;
            } else {
                r8 = 128u; g8 = 128u; b8 = 128u;
            }
            const uint lum = (r8 + 2u * g8 + b8) >> 2u;
            const uint mx = max(r8, max(g8, b8));
            lSumL += lum;
            if (lum >= 128u) lBright++;
            if (mx <= 6u) {
                lBlk6++;
                if (isBdr) lBdr6++;
            }
            if (mx <= 12u) {
                lBlk12++;
                if (isBdr) lBdr12++;
            }
        }
    }
    if (lSumL   > 0u) atomic_fetch_add_explicit(&sAcc[0], lSumL,   memory_order_relaxed);
    if (lBright > 0u) atomic_fetch_add_explicit(&sAcc[1], lBright, memory_order_relaxed);
    if (lBlk6   > 0u) atomic_fetch_add_explicit(&sAcc[2], lBlk6,   memory_order_relaxed);
    if (lBdr6   > 0u) atomic_fetch_add_explicit(&sAcc[3], lBdr6,   memory_order_relaxed);
    if (lBlk12  > 0u) atomic_fetch_add_explicit(&sAcc[4], lBlk12,  memory_order_relaxed);
    if (lBdr12  > 0u) atomic_fetch_add_explicit(&sAcc[5], lBdr12,  memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (tid == 0u) {
        for (uint k = 0u; k < 6u; ++k) {
            outStats[k] = atomic_load_explicit(&sAcc[k], memory_order_relaxed);
        }
        outStats[6] = 0x52424950u;
    }
}

// ============================================================================
// RewindBox HD Max: True 3D Sun Shadow Map (1024x1024 PCF), Crease-Aware
// Smooth Vertex Normals Shading & Subtle Rim Light (Metal 4 & Metal 3)
// ============================================================================

struct Nds3DEnhanceUniforms {
    float4x4 sunVP;      // offset   0 (64 B): eye-space E -> Sun clip [-1..1, -1..1, 0..1]
    float4   sunDir;     // offset  64 (16 B): xyz = unit dir toward Sun in E space, w = shadowStrength
    float4   params;     // offset  80 (16 B): x = rimStrength, y = smoothNormalStrength, z = invShadowMapSize, w = normalBiasWorld
    float4   groundUp;   // offset  96 (16 B): xyz = unit scene ground-up vector W_up in E space, w = sunLiftStrength
    float4   shadowTint; // offset 112 (16 B): xyz = directional shadow multiplier, w = backFloor
    uint     flags;       // offset 128 ( 4 B): bit0=hasSunShadow, bit1=enableRim, bit2=enableSmoothNormals, bit3=isRacingTheme, bit8=enableSculptedKeyLight, bit9=highPrecisionShadow
    float    farStartW;   // offset 132 ( 4 B): clipW where shadow/lighting falloff starts
    float    farEndW;     // offset 136 ( 4 B): clipW where shadow/lighting fades completely to 0
    float    tunnelBlend; // offset 140 ( 4 B): smoothed overhead tunnel/overpass blend (Theme 1)
    float4   depthProj;   // offset 144 (16 B): x = projAlpha (Z-buf), y = projBeta (Z-buf), z = useWBuffer, w = skyDepthCutoff
};

static inline float3 nds3d_eye_pos(float4 clipPos, constant Nds3DEnhanceUniforms& enh) {
    const float w = max(clipPos.w, 1e-4f);
    if ((enh.flags & 128u) != 0u) {
        const float iw = 1.0f / w;
        return float3(1.333333f * clipPos.x * iw,
                      clipPos.y * iw,
                      enh.depthProj.x * (clipPos.z * iw - enh.depthProj.y) + 2.0f);
    }
    return float3(1.333333f * clipPos.x, clipPos.y, 2.0f * w);
}

struct Nds3DSunVOut {
    float4 position [[position]];
    float2 texCoord;
    uint   polyFlags [[flat]];
};

vertex Nds3DSunVOut nds3d_shadow_depth_vertex(uint vid [[vertex_id]],
                                              const device Nds3DVertex* verts [[buffer(0)]],
                                              constant Nds3DEnhanceUniforms& enh [[buffer(1)]]) {
    const Nds3DVertex v = verts[vid];
    if (((v.polyFlags >> 19u) & 1u) != 0u) {
        Nds3DSunVOut o;
        o.position = float4(2.0f, 2.0f, 2.0f, 1.0f);
        o.texCoord = float2(0.0f);
        o.polyFlags = 0u;
        return o;
    }
    float4 sp = enh.sunVP * float4(nds3d_eye_pos(v.position, enh), 1.0f);
    // Depth pancaking: clamp vertices closer than sun near plane so tall roofs/trees never clip
    sp.z = max(sp.z, 0.0f);
    Nds3DSunVOut o;
    o.position = sp;
    o.texCoord = v.texCoord;
    o.polyFlags = v.polyFlags;
    return o;
}

fragment void nds3d_shadow_depth_alphatest_fragment(Nds3DSunVOut in [[stage_in]],
                                                    texture2d<half, access::sample> tex [[texture(0)]],
                                                    constant Nds3DFrameUniforms& u [[buffer(0)]]) {
    const bool polyEnableTex = ((in.polyFlags >> 8u) & 1u) != 0u;
    if (u.enableTexturing != 0u && polyEnableTex) {
        const uint wrapS = (in.polyFlags >> 15u) & 0x03u;
        const uint wrapT = (in.polyFlags >> 17u) & 0x03u;
        const float2 uv = float2(wrap_coord(in.texCoord.x, wrapS),
                                 wrap_coord(in.texCoord.y, wrapT));
        constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);
        const half a = tex.sample(sNear, uv).a;
        const bool singleBitAlpha = ((in.polyFlags >> 12u) & 1u) != 0u;
        const half baseCut = singleBitAlpha ? 0.35h : 0.45h;
        const half cut = (u.enableAlphaTest != 0u) ? max(baseCut, half(u.alphaTestRef)) : baseCut;
        if (a < cut) {
            discard_fragment();
        }
    }
}

struct Nds3DShadowCatcherVOut {
    float4 position [[position, invariant]];
    float3 sunUvZ;
    float2 radialUv;
    float  clipW;
};

vertex Nds3DShadowCatcherVOut nds3d_shadow_catcher_vertex(
    uint vid [[vertex_id]],
    const device Nds3DVertex* verts [[buffer(0)]],
    constant Nds3DEnhanceUniforms& enh [[buffer(2)]],
    constant Nds3DFrameUniforms& u [[buffer(3)]]) {
    const Nds3DVertex v = verts[vid];
    Nds3DShadowCatcherVOut o;
    const float rawZ = 0.5f * (v.position.z + v.position.w);
    float posZ = rawZ;
    if (v.polyFlags != 0u) {
        const float footDepth = as_type<float>(v.polyFlags);
        posZ = min(rawZ, footDepth * v.position.w);
    }
    float4 pos = float4(v.position.x, v.position.y, posZ, v.position.w);
    if (u.jitterNdc.x != 0.0f || u.jitterNdc.y != 0.0f) {
        pos.x += u.jitterNdc.x * pos.w;
        pos.y += u.jitterNdc.y * pos.w;
    }
    o.position = pos;
    const float3 eyePos = nds3d_eye_pos(v.position, enh);
    const float3 Esh = eyePos + enh.groundUp.xyz * (enh.params.w * 0.65f) + enh.sunDir.xyz * (enh.params.w * 0.45f);
    const float3 sp = (enh.sunVP * float4(Esh, 1.0f)).xyz;
    o.sunUvZ = float3(sp.x * 0.5f + 0.5f, 0.5f - sp.y * 0.5f, sp.z - 0.00045f);
    o.radialUv = v.texCoord;
    o.clipW = v.position.w;
    return o;
}

static inline half4 eval_nds3d_shadow_catcher(
    Nds3DShadowCatcherVOut in,
    depth2d<float, access::sample> sunShadowMap,
    constant Nds3DEnhanceUniforms& enh) {
    const float2 suv = in.sunUvZ.xy;
    const float refZ = in.sunUvZ.z;
    if (suv.x <= 0.005f || suv.x >= 0.995f || suv.y <= 0.005f || suv.y >= 0.995f ||
        refZ <= 0.0f || refZ >= 0.999f) {
        return half4(0.0h);
    }
    constexpr sampler sShadow(coord::normalized, address::clamp_to_edge, filter::linear, compare_func::less);
    const float invSz = enh.params.z;
    const float2 o0 = float2(0.72f, 0.42f) * invSz;
    const float2 o1 = float2(-0.42f, 0.72f) * invSz;
    const half v0 = half(sunShadowMap.sample_compare(sShadow, suv + o0, refZ));
    const half v1 = half(sunShadowMap.sample_compare(sShadow, suv - o0, refZ));
    const half v2 = half(sunShadowMap.sample_compare(sShadow, suv + o1, refZ));
    const half v3 = half(sunShadowMap.sample_compare(sShadow, suv - o1, refZ));
    const half sunVis = (v0 + v1 + v2 + v3) * 0.25h;
    const half distFade = half(1.0f - smoothstep(enh.farStartW, enh.farEndW, in.clipW));
    const half sunEdgeFade = 1.0h - smoothstep(0.90h, 0.995h, max(abs(half(suv.x) * 2.0h - 1.0h), abs(half(suv.y) * 2.0h - 1.0h)));
    const half radialFade = 1.0h - smoothstep(0.84h, 1.0h, max(abs(half(in.radialUv.x)), abs(half(in.radialUv.y))));
    const half occ = (1.0h - sunVis) * distFade * sunEdgeFade * radialFade;
    const half shadowAlpha = clamp(occ * half(enh.sunDir.w) * 0.62h, 0.0h, 0.49h);
    const half3 shadowRgb = half3(0.025h, 0.042h, 0.115h);
    return half4(shadowRgb, shadowAlpha);
}

fragment half4 nds3d_shadow_catcher_fragment_zbuf(
    Nds3DShadowCatcherVOut in [[stage_in]],
    depth2d<float, access::sample> sunShadowMap [[texture(1)]],
    constant Nds3DEnhanceUniforms& enh [[buffer(1)]]) {
    const half4 c = eval_nds3d_shadow_catcher(in, sunShadowMap, enh);
    if (c.a < 0.008h) {
        discard_fragment();
    }
    return c;
}

fragment Nds3DFragOut1Mrt nds3d_shadow_catcher_fragment_wbuf(
    Nds3DShadowCatcherVOut in [[stage_in]],
    depth2d<float, access::sample> sunShadowMap [[texture(1)]],
    constant Nds3DFrameUniforms& u [[buffer(0)]],
    constant Nds3DEnhanceUniforms& enh [[buffer(1)]]) {
    const half4 c = eval_nds3d_shadow_catcher(in, sunShadowMap, enh);
    if (c.a < 0.008h) {
        discard_fragment();
    }
    Nds3DVOut baseW;
    baseW.position = in.position;
    baseW.texCoord = in.radialUv;
    baseW.color = c;
    baseW.clipW = in.clipW;
    baseW.polyFlags = 0u;
    Nds3DFragOut1Mrt out;
    out.color = c;
    out.depthOut = compute_nds3d_depth(baseW, u);
    return out;
}

fragment Nds3DFragOut1Mrt nds3d_clear_shadow_catcher_fragment(
    Nds3DFullOut in [[stage_in]],
    texture2d<half,  access::sample> clearColorTex [[texture(0)]],
    depth2d<float,   access::sample> sunShadowMap  [[texture(1)]],
    texture2d<float, access::sample> clearDepthTex [[texture(2)]],
    constant Nds3DEnhanceUniforms&   enh           [[buffer(1)]]) {
    constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);
    const float dNear = clamp(clearDepthTex.sample(sNear, in.uv).r, 0.0f, 1.0f);
    if (dNear >= enh.depthProj.w || dNear >= 0.9992f || dNear <= 0.0005f) {
        discard_fragment();
    }

    const uint2 cdSize = uint2(max(clearDepthTex.get_width(), 1u), max(clearDepthTex.get_height(), 1u));
    const float2 fPos = in.uv * float2(cdSize) - 0.5f;
    const int2 p0 = int2(floor(fPos));
    const float2 fr = fPos - float2(p0);
    const int2 pMax = int2(cdSize) - 1;
    const float2 invCd = 1.0f / float2(cdSize);
    const float d00 = clamp(clearDepthTex.sample(sNear, (float2(clamp(p0, int2(0), pMax)) + 0.5f) * invCd).r, 0.0f, 1.0f);
    const float d10 = clamp(clearDepthTex.sample(sNear, (float2(clamp(p0 + int2(1, 0), int2(0), pMax)) + 0.5f) * invCd).r, 0.0f, 1.0f);
    const float d01 = clamp(clearDepthTex.sample(sNear, (float2(clamp(p0 + int2(0, 1), int2(0), pMax)) + 0.5f) * invCd).r, 0.0f, 1.0f);
    const float d11 = clamp(clearDepthTex.sample(sNear, (float2(clamp(p0 + int2(1, 1), int2(0), pMax)) + 0.5f) * invCd).r, 0.0f, 1.0f);
    const float dMin4 = min(min(d00, d10), min(d01, d11));
    const float dMax4 = max(max(d00, d10), max(d01, d11));
    const float dUse = ((dMax4 - dMin4) < 0.004f)
        ? mix(mix(d00, d10, fr.x), mix(d01, d11, fr.x), fr.y)
        : dNear;

    float clipW = 0.0f;
    if (enh.depthProj.z > 0.5f) {
        clipW = dUse * (16777215.0f / 4096.0f);
    } else {
        const float denom = dUse - enh.depthProj.x;
        if (denom >= -1e-6f) {
            discard_fragment();
        }
        clipW = enh.depthProj.y / denom;
    }
    if (clipW <= 1e-3f || clipW >= enh.farEndW) {
        discard_fragment();
    }

    const float3 eyePos = float3(1.333333f * (in.uv.x * 2.0f - 1.0f) * clipW,
                                 (1.0f - in.uv.y * 2.0f) * clipW,
                                 2.0f * clipW);
    const float3 Esh = eyePos + enh.groundUp.xyz * (enh.params.w * 1.15f) + enh.sunDir.xyz * (enh.params.w * 0.85f);
    const float3 sp = (enh.sunVP * float4(Esh, 1.0f)).xyz;
    const float2 suv = float2(sp.x * 0.5f + 0.5f, 0.5f - sp.y * 0.5f);
    const float refZ = sp.z - 0.00075f;
    if (suv.x <= 0.005f || suv.x >= 0.995f || suv.y <= 0.005f || suv.y >= 0.995f ||
        refZ <= 0.0f || refZ >= 0.999f) {
        discard_fragment();
    }

    constexpr sampler sShadow(coord::normalized, address::clamp_to_edge, filter::linear, compare_func::less);
    const float invSz = enh.params.z;
    const float2 o0 = float2(0.72f, 0.42f) * invSz;
    const float2 o1 = float2(-0.42f, 0.72f) * invSz;
    const half v0 = half(sunShadowMap.sample_compare(sShadow, suv + o0, refZ));
    const half v1 = half(sunShadowMap.sample_compare(sShadow, suv - o0, refZ));
    const half v2 = half(sunShadowMap.sample_compare(sShadow, suv + o1, refZ));
    const half v3 = half(sunShadowMap.sample_compare(sShadow, suv - o1, refZ));
    const half sunVis = (v0 + v1 + v2 + v3) * 0.25h;
    const half distFade = half(1.0f - smoothstep(enh.farStartW, enh.farEndW, clipW));
    const half sunEdgeFade = 1.0h - smoothstep(0.90h, 0.995h, max(abs(half(suv.x) * 2.0h - 1.0h), abs(half(suv.y) * 2.0h - 1.0h)));
    const half occ = (1.0h - sunVis) * distFade * sunEdgeFade;
    const half shadowAlpha = clamp(occ * half(enh.sunDir.w) * 0.62h, 0.0h, 0.49h);
    if (shadowAlpha < 0.008h) {
        discard_fragment();
    }

    const half4 bg = clearColorTex.sample(sNear, in.uv);
    const half3 shadowRgb = half3(0.025h, 0.042h, 0.115h);
    Nds3DFragOut1Mrt out;
    out.color = (bg.a >= 0.5h) ? half4(mix(bg.rgb, shadowRgb, shadowAlpha), bg.a) : half4(shadowRgb, shadowAlpha);
    out.depthOut = dNear;
    return out;
}

struct Nds3DVOutEnh {
    float4 position [[position, invariant]];
    float2 texCoord;
    half4  color;
    float  clipW;
    float3 sunUvZ;    // xy = sun shadow UV [0..1], z = biased refZ
    half4  litTintUp; // xyz = (litTint - 1.0h) * params.y when smooth-normal shading enabled (else 0), w = dot(N, W_up)
    half4  sunRim;    // x = ndl, y = backTerm, z = sunLiftK, w = rimBase (0 on ground or rim disabled)
    uint   polyFlags [[flat]];
};

vertex Nds3DVOutEnh nds3d_geometry_vertex_enh(uint vid [[vertex_id]],
                                              const device Nds3DVertex* verts [[buffer(0)]],
                                              const device char4* smoothNormals [[buffer(1)]],
                                              constant Nds3DEnhanceUniforms& enh [[buffer(2)]],
                                              constant Nds3DFrameUniforms& u [[buffer(3)]]) {
    const Nds3DVertex v = verts[vid];
    Nds3DVOutEnh o;
    float4 pos = float4(v.position.x, v.position.y, 0.5f * (v.position.z + v.position.w), v.position.w);
    if (u.jitterNdc.x != 0.0f || u.jitterNdc.y != 0.0f) {
        pos.x += u.jitterNdc.x * pos.w;
        pos.y += u.jitterNdc.y * pos.w;
    }
    o.position = pos;
    o.texCoord = v.texCoord;
    float3 vc = float3(v.color.rgb) * (1.0f / 255.0f);
    if ((enh.flags & 32u) != 0u) {
        // Attenuate dark angular low-poly DS native Vertex AO while preserving pure black,
        // full white, and all saturated colored vertex lighting (torches, spells, sunsets).
        const float vMax = max(vc.r, max(vc.g, vc.b));
        const float vMin = min(vc.r, min(vc.g, vc.b));
        const float vChroma = vMax - vMin;
        const float neutralMask = (1.0f - smoothstep(0.08f, 0.20f, vChroma)) *
                                  smoothstep(0.08f, 0.18f, vMax) *
                                  (1.0f - smoothstep(0.68f, 0.86f, vMax));
        vc = mix(vc, pow(max(vc, float3(1e-4f)), float3(0.72f)), 0.44f * neutralMask);
    }
    o.color = half4(half3(vc), half(float(v.color.a) * (1.0f / 255.0f)));
    o.clipW = v.position.w;
    const float3 eyePos = nds3d_eye_pos(v.position, enh);
    const char4 pn = smoothNormals[vid];
    const float3 snRaw = float3(pn.xyz) * (1.0f / 127.0f);
    const float snLenSq = dot(snRaw, snRaw);
    float3 sn = (snLenSq > 1e-4f) ? (snRaw * rsqrt(snLenSq)) : float3(0.0f, 0.0f, -1.0f);
    const float vLenSq = dot(eyePos, eyePos);
    const float3 V = (vLenSq > 1e-6f) ? (-eyePos * rsqrt(vLenSq)) : float3(0.0f, 0.0f, -1.0f);
    const bool doubleSided = ((v.polyFlags >> 21u) & 1u) != 0u;
    if (doubleSided && dot(sn, V) < 0.0f) {
        sn = -sn;
    }
    const bool isDecal = ((v.polyFlags >> 11u) & 1u) != 0u;
    const float nBiasMul = isDecal ? 1.85f : 1.0f;
    const float3 Esh = eyePos + sn * (enh.params.w * nBiasMul) + enh.sunDir.xyz * (enh.params.w * 0.55f);
    const float3 sp = (enh.sunVP * float4(Esh, 1.0f)).xyz;

    const half3 N = half3(sn);
    const half3 Vh = half3(V);
    const half3 L = half3(enh.sunDir.xyz);
    const half3 W_up = half3(enh.groundUp.xyz);
    const half ndl = dot(N, L);
    const half upDot = dot(N, W_up);
    const float2 suv = float2(sp.x * 0.5f + 0.5f, 0.5f - sp.y * 0.5f);
    const bool highPrecShadow = (enh.flags & 512u) != 0u;
    const float refZ = highPrecShadow
        ? (sp.z - (0.00028f + float(1.0h - saturate(ndl)) * 0.00075f))
        : (sp.z - (0.00055f + float(1.0h - saturate(ndl)) * 0.0012f));
    o.sunUvZ = float3(suv, refZ);

    const bool isBillboard = (((v.polyFlags >> 22u) & 1u) != 0u) && ((enh.flags & 16u) != 0u);
    half3 litTintDelta = half3(0.0h);
    if ((enh.flags & 4u) != 0u || isBillboard) {
        const half wrap = saturate((ndl + 0.65h) * (1.0h / 1.65h));
        const half hemi = upDot * 0.5h + 0.5h;
        half3 litTint = mix(half3(0.86h, 0.90h, 1.00h), half3(1.08h, 1.05h, 0.98h), wrap) *
                        mix(half3(0.93h, 0.94h, 0.97h), half3(1.04h, 1.04h, 1.03h), hemi);
        if (isBillboard) {
            const half hFrac = half(saturate(float(pn.w) * (1.0f / 127.0f)));
            const half baseAo = mix(0.84h, 1.05h, smoothstep(0.0h, 0.58h, hFrac));
            litTint *= baseAo;
        }
        const half strength = isBillboard ? max(half(enh.params.y), 0.44h) : half(enh.params.y);
        litTintDelta = (litTint - half3(1.0h)) * strength;
    }
    o.litTintUp = half4(litTintDelta, upDot);

    const half backFloor = clamp(half(enh.shadowTint.w), 0.55h, 0.98h);
    const half backTerm = smoothstep(-0.48h, -0.08h, ndl) * (1.0h - backFloor) + backFloor;
    const half sunLiftK = saturate(ndl * 0.55h + 0.55h) * half(enh.groundUp.w);
    half rimBase = 0.0h;
    if ((enh.flags & 2u) != 0u) {
        const half ndv = saturate(dot(N, Vh));
        const half f = 1.0h - ndv;
        const half groundSuppress = 1.0h - smoothstep(0.62h, 0.88h, upDot);
        rimBase = (f * f * f) * groundSuppress * half(enh.params.x) * mix(0.30h, 1.0h, saturate(ndl * 0.65h + 0.55h));
    }
    o.sunRim = half4(ndl, backTerm, sunLiftK, rimBase);
    o.polyFlags = v.polyFlags;
    return o;
}

static inline Nds3DVOut to_base_vout(Nds3DVOutEnh in) {
    Nds3DVOut b;
    b.position = in.position;
    b.texCoord = in.texCoord;
    b.color = in.color;
    b.clipW = in.clipW;
    b.polyFlags = in.polyFlags;
    return b;
}

static inline half4 apply_nds3d_enhanced_lighting(half4 baseCol,
                                                  Nds3DVOutEnh in,
                                                  depth2d<float, access::sample> sunShadowMap,
                                                  constant Nds3DEnhanceUniforms& enh) {
    const uint polyMode = (in.polyFlags >> 6u) & 0x03u;
    const bool isReceiver = ((in.polyFlags >> 20u) & 1u) != 0u;
    const bool noCastShadowRecv = ((in.polyFlags >> 23u) & 1u) != 0u;
    if (!isReceiver || polyMode == 3u) {
        return clamp(baseCol, half4(0.0h), half4(1.0h));
    }

    half3 rgb = clamp(baseCol.rgb, half3(0.0h), half3(1.0h));

    // Distance falloff: keep distant sky/blue backdrop/hills 100% untouched by shadows or lighting tint.
    const half distFade = half(1.0f - smoothstep(enh.farStartW, enh.farEndW, in.clipW));
    if (distFade <= 0.002h) {
        return half4(rgb, baseCol.a);
    }

    const bool isRacing = (enh.flags & 8u) != 0u;
    const half upDot = in.litTintUp.w;
    const bool hasSunMap = ((enh.flags & 1u) != 0u) && !noCastShadowRecv;
    const bool hasKeyShade = (hasSunMap || ((enh.flags & 256u) != 0u)) && !noCastShadowRecv;
    const bool highPrecShadow = (enh.flags & 512u) != 0u;
    const bool isActorFrag = ((in.polyFlags >> 24u) & 1u) != 0u;
    // When staticEnvLighting (bit 10) is enabled (DQM Joker & Theme 3 / Zelda DS), keep all world/architecture
    // lighting and shadows strictly static while still receiving dynamic cast shadows of characters/NPCs/trees
    // onto horizontal floors, grass, paths, sand, and steps; actors retain full dynamic smooth lighting and rim shading.
    const bool staticEnv = ((enh.flags & 1024u) != 0u) && !isActorFrag;

    // Preserve self-lit emissive warm pixels (nighttime glowing windows / lamps).
    // For high-precision daylight profiles (Zelda DS / DQM Joker), bright sunlit green grass/foliage (g > r),
    // horizontal walkable ground (yellow sand/paths/grass), and actors (yellow hair/tunics) are diffuse receivers,
    // never glowing lamps, so never attenuate or skip sunShadowMap on them (while keeping vertical wall lamps lit).
    const half warmMax = highPrecShadow ? rgb.r : max(rgb.r, rgb.g);
    const half emissiveMask = staticEnv ? (1.0h - smoothstep(0.50h, 0.76h, upDot))
                                        : (highPrecShadow ? 0.0h : 1.0h);
    const half emissiveKeep = smoothstep(0.76h, 0.96h, warmMax) *
                              smoothstep(0.22h, 0.46h, warmMax - rgb.b) *
                              emissiveMask;
    const half shadeScale = (1.0h - emissiveKeep * 0.85h) * distFade;

    // A. True 3D Sun Shadow Map (1536x1536 / 2048x2048 Depth16Unorm, VS-hoisted UV/bias, simd_min/max PCF)
    const half floorRecv = staticEnv
        ? smoothstep(0.62h, 0.84h, upDot)
        : (highPrecShadow ? smoothstep(0.32h, 0.62h, upDot) : 1.0h);
    half sunVis = 1.0h;
    if (hasKeyShade) {
        const half ndl = in.sunRim.x;
        if (!staticEnv && ndl <= -0.45h) {
            sunVis = clamp(half(enh.shadowTint.w), 0.55h, 0.98h);
        } else if (shadeScale >= 0.16h) {
            const float2 suv = in.sunUvZ.xy;
            const float refZ = in.sunUvZ.z;

            if (hasSunMap && floorRecv > 0.004h &&
                suv.x > 0.005f && suv.x < 0.995f && suv.y > 0.005f && suv.y < 0.995f &&
                refZ > 0.0f && refZ < 0.999f) {
                constexpr sampler sShadow(coord::normalized, address::clamp_to_edge, filter::linear, compare_func::less);
                const uint qIdx = (uint(in.position.x) & 1u) | ((uint(in.position.y) & 1u) << 1u);
                const float invSz = enh.params.z;
                const half v0 = half(sunShadowMap.sample_compare(sShadow, suv, refZ));
                const half sgMin = simd_min(v0);
                const half sgMax = simd_max(v0);
                half pcfVis = v0;
                if (sgMin < 0.996h && sgMax > 0.004h) {
                    if (highPrecShadow) {
                        const float2 tA = float2(0.85f, 0.35f) * invSz;
                        const float2 tB = float2(-0.35f, 0.85f) * invSz;
                        const half v1 = half(sunShadowMap.sample_compare(sShadow, suv + tA, refZ));
                        const half v2 = half(sunShadowMap.sample_compare(sShadow, suv - tA, refZ));
                        const half v3 = half(sunShadowMap.sample_compare(sShadow, suv + tB, refZ));
                        const half v4 = half(sunShadowMap.sample_compare(sShadow, suv - tB, refZ));
                        pcfVis = (v0 * 2.0h + v1 + v2 + v3 + v4) * (1.0h / 6.0h);
                    } else {
                        const float2 dTap = ((qIdx & 1u) != 0u)
                                                ? float2(0.72f, 0.42f)
                                                : float2(-0.42f, 0.72f);
                        const half v1 = half(sunShadowMap.sample_compare(sShadow, suv + dTap * invSz, refZ));
                        const half v2 = half(sunShadowMap.sample_compare(sShadow, suv - dTap * invSz, refZ));
                        pcfVis = (v0 * 2.0h + v1 + v2) * 0.25h;
                    }
                }
                const half2 sunNdcAbs = abs(half2(suv) * 2.0h - 1.0h);
                const half edgeStart = highPrecShadow ? 0.90h : 0.84h;
                const half edgeFade = 1.0h - smoothstep(edgeStart, 0.995h, max(sunNdcAbs.x, sunNdcAbs.y));
                sunVis = mix(1.0h, pcfVis, edgeFade * floorRecv);
                if (staticEnv && sunVis > 0.96h) {
                    sunVis = 1.0h;
                }
            }
            // Gentle back-face terminator so fronts/faces stay bright while trunks/heads round smoothly
            if (!staticEnv) {
                sunVis = min(sunVis, mix(1.0h, in.sunRim.y, distFade));
            }
        }
    }

    half tunnelBoost = 0.0h;
    if (isRacing) {
        const half ceilTunnel = smoothstep(-0.22h, -0.58h, upDot);
        const half nearInside = half(1.0f - smoothstep(enh.farStartW * 0.65f, enh.farEndW * 1.15f, in.clipW));
        const half insideTunnel = half(enh.tunnelBlend) * nearInside;
        tunnelBoost = clamp(max(ceilTunnel * 0.68h, insideTunnel), 0.0h, 1.0h);
        if (insideTunnel > 0.002h) {
            sunVis = min(sunVis, mix(1.0h, 0.30h, insideTunnel));
        }
    }

    // B. Crease-aware Smooth Vertex Normal Shading (VS-hoisted wrap diffuse + hemisphere bounce)
    //    On Racing theme, exclude flat horizontal ground so road asphalt stays uniform with zero white halo.
    const half normalGroundFade = staticEnv ? 0.0h : (isRacing ? (1.0h - smoothstep(0.65h, 0.85h, upDot)) : 1.0h);
    rgb = clamp(rgb * (half3(1.0h) + in.litTintUp.xyz * (shadeScale * normalGroundFade)), half3(0.0h), half3(1.0h));

    // C. Directional Sun Shadow (theme-calibrated cool bounce + subtle sunlit key lift)
    if (hasKeyShade) {
        half effShadowStr = isRacing ? mix(half(enh.sunDir.w), min(half(enh.sunDir.w) + 0.24h, 0.86h), tunnelBoost)
                                     : half(enh.sunDir.w);
        if ((enh.flags & 64u) != 0u) {
            // RPG 3D combat/arena: exclude cave/arena vertical walls and ceilings behind characters & monsters
            // while keeping full cast shadows on characters, monsters, and the ground directly beneath them.
            const float rpgEnvWall = smoothstep(enh.farStartW * 0.78f, enh.farStartW * 1.02f, in.clipW) *
                                     (1.0f - smoothstep(0.32f, 0.58f, float(upDot)));
            effShadowStr *= (1.0h - half(rpgEnvWall));
        }
        const half3 effShadowTint = isRacing ? mix(half3(enh.shadowTint.xyz), half3(0.32h, 0.36h, 0.48h), tunnelBoost * 0.80h)
                                             : half3(enh.shadowTint.xyz);
        const half shFactor = mix(1.0h, sunVis, effShadowStr * shadeScale);
        const half3 shadowedRgb = rgb * effShadowTint;
        const half sunLift = staticEnv ? 0.0h : (sunVis * in.sunRim.z * shadeScale);
        rgb = clamp(mix(shadowedRgb, rgb, shFactor) * (1.0h + sunLift), half3(0.0h), half3(1.0h));
    }

    // D. Subtle Rim Light (VS-hoisted ground suppression and Fresnel base)
    if (!staticEnv && in.sunRim.w > 0.001h) {
        const half rimAmt = in.sunRim.w * mix(0.35h, 1.0h, sunVis) * shadeScale *
                            (isRacing ? (1.0h - tunnelBoost * 0.60h) : 1.0h);
        const half3 rimCol = mix(half3(0.08h, 0.10h, 0.14h), rgb * 0.48h + half3(0.11h, 0.12h, 0.15h), 0.72h);
        rgb = clamp(rgb + rimCol * rimAmt, half3(0.0h), half3(1.0h));
    }

    return half4(clamp(rgb, half3(0.0h), half3(1.0h)), baseCol.a);
}

// 2-MRT Enhanced Geometry Fragment Shaders
fragment Nds3DFragOut nds3d_geometry_fragment_enh(
    Nds3DVOutEnh in [[stage_in]],
    texture2d<half, access::sample> tex [[texture(0)]],
    depth2d<float, access::sample> sunShadowMap [[texture(1)]],
    constant Nds3DFrameUniforms& u [[buffer(0)]],
    constant Nds3DEnhanceUniforms& enh [[buffer(1)]]) {
    const Nds3DVOut base = to_base_vout(in);
    const half4 outCol = shade_nds3d_color(base, tex, u);
    if (outCol.a < 0.001h) discard_fragment();
    if (u.enableAlphaTest != 0u && (float(outCol.a) + 1e-3f) < u.alphaTestRef) discard_fragment();

    Nds3DFragOut out;
    out.color = apply_nds3d_enhanced_lighting(outCol, in, sunShadowMap, enh);
    out.polyInfo = make_poly_info(in.polyFlags, outCol.a);
    out.depthOut = compute_nds3d_depth(base, u);
    return out;
}

fragment Nds3DFragOutZBuf nds3d_geometry_fragment_zbuf_enh(
    Nds3DVOutEnh in [[stage_in]],
    texture2d<half, access::sample> tex [[texture(0)]],
    depth2d<float, access::sample> sunShadowMap [[texture(1)]],
    constant Nds3DFrameUniforms& u [[buffer(0)]],
    constant Nds3DEnhanceUniforms& enh [[buffer(1)]]) {
    const Nds3DVOut base = to_base_vout(in);
    const half4 outCol = shade_nds3d_color(base, tex, u);
    if (outCol.a < 0.001h) discard_fragment();
    if (u.enableAlphaTest != 0u && (float(outCol.a) + 1e-3f) < u.alphaTestRef) discard_fragment();

    Nds3DFragOutZBuf out;
    out.color = apply_nds3d_enhanced_lighting(outCol, in, sunShadowMap, enh);
    out.polyInfo = make_poly_info(in.polyFlags, outCol.a);
    return out;
}

fragment Nds3DFragOutZBuf nds3d_geometry_fragment_zbuf_opaque_enh(
    Nds3DVOutEnh in [[stage_in]],
    texture2d<half, access::sample> tex [[texture(0)]],
    depth2d<float, access::sample> sunShadowMap [[texture(1)]],
    constant Nds3DFrameUniforms& u [[buffer(0)]],
    constant Nds3DEnhanceUniforms& enh [[buffer(1)]]) {
    const Nds3DVOut base = to_base_vout(in);
    const half4 outCol = shade_nds3d_opaque_color(base, tex, u);
    Nds3DFragOutZBuf out;
    out.color = apply_nds3d_enhanced_lighting(outCol, in, sunShadowMap, enh);
    out.polyInfo = make_poly_info(in.polyFlags, 1.0h);
    return out;
}

// 1-MRT Enhanced Geometry Fragment Shaders (no EdgeMark/Fog)
fragment Nds3DFragOut1Mrt nds3d_geometry_fragment_1mrt_enh(
    Nds3DVOutEnh in [[stage_in]],
    texture2d<half, access::sample> tex [[texture(0)]],
    depth2d<float, access::sample> sunShadowMap [[texture(1)]],
    constant Nds3DFrameUniforms& u [[buffer(0)]],
    constant Nds3DEnhanceUniforms& enh [[buffer(1)]]) {
    const Nds3DVOut base = to_base_vout(in);
    const half4 outCol = shade_nds3d_color(base, tex, u);
    if (outCol.a < 0.001h) discard_fragment();
    if (u.enableAlphaTest != 0u && (float(outCol.a) + 1e-3f) < u.alphaTestRef) discard_fragment();

    Nds3DFragOut1Mrt out;
    out.color = apply_nds3d_enhanced_lighting(outCol, in, sunShadowMap, enh);
    out.depthOut = compute_nds3d_depth(base, u);
    return out;
}

fragment half4 nds3d_geometry_fragment_zbuf_1mrt_enh(
    Nds3DVOutEnh in [[stage_in]],
    texture2d<half, access::sample> tex [[texture(0)]],
    depth2d<float, access::sample> sunShadowMap [[texture(1)]],
    constant Nds3DFrameUniforms& u [[buffer(0)]],
    constant Nds3DEnhanceUniforms& enh [[buffer(1)]]) {
    const Nds3DVOut base = to_base_vout(in);
    const half4 outCol = shade_nds3d_color(base, tex, u);
    if (outCol.a < 0.001h) discard_fragment();
    if (u.enableAlphaTest != 0u && (float(outCol.a) + 1e-3f) < u.alphaTestRef) discard_fragment();
    return apply_nds3d_enhanced_lighting(outCol, in, sunShadowMap, enh);
}

fragment half4 nds3d_geometry_fragment_zbuf_opaque_1mrt_enh(
    Nds3DVOutEnh in [[stage_in]],
    texture2d<half, access::sample> tex [[texture(0)]],
    depth2d<float, access::sample> sunShadowMap [[texture(1)]],
    constant Nds3DFrameUniforms& u [[buffer(0)]],
    constant Nds3DEnhanceUniforms& enh [[buffer(1)]]) {
    const Nds3DVOut base = to_base_vout(in);
    const half4 outCol = shade_nds3d_opaque_color(base, tex, u);
    return apply_nds3d_enhanced_lighting(outCol, in, sunShadowMap, enh);
}

// ============================================================================
// MetalFX 3D Super-Resolution Helpers (Temporal Optical Flow + Alpha Reconstruct)
// ============================================================================

// Single-pass 1/4 and 1/16 luminance pyramid for 3D optical-flow motion estimation.
// Zeroes transparent skybox pixels (a < 0.05) so empty sky blocks skip motion search cleanly.
kernel void nds3d_mfx_luma_pyramid(
    texture2d<half, access::sample> src   [[texture(0)]],
    texture2d<half, access::write>  dst4  [[texture(1)]],
    texture2d<half, access::write>  dst16 [[texture(2)]],
    uint2 gid [[thread_position_in_grid]],
    uint2 tid [[thread_position_in_threadgroup]]) {
    threadgroup half sh[16][16];
    constexpr sampler lin(coord::pixel, address::clamp_to_edge, filter::linear);
    const uint qw = dst4.get_width();
    const uint qh = dst4.get_height();
    const uint2 cg = min(gid, uint2(max(qw, 1u) - 1u, max(qh, 1u) - 1u));
    const float2 base = float2(cg * 4u);
    const half4 s00 = src.sample(lin, base + float2(1.0f, 1.0f));
    const half4 s10 = src.sample(lin, base + float2(3.0f, 1.0f));
    const half4 s01 = src.sample(lin, base + float2(1.0f, 3.0f));
    const half4 s11 = src.sample(lin, base + float2(3.0f, 3.0f));
    const half3 rgb00 = (s00.a >= 0.05h) ? s00.rgb : half3(0.0h);
    const half3 rgb10 = (s10.a >= 0.05h) ? s10.rgb : half3(0.0h);
    const half3 rgb01 = (s01.a >= 0.05h) ? s01.rgb : half3(0.0h);
    const half3 rgb11 = (s11.a >= 0.05h) ? s11.rgb : half3(0.0h);
    const half3 sum = rgb00 + rgb10 + rgb01 + rgb11;
    const half y = dot(sum, half3(0.07475h, 0.14675h, 0.0285h));
    if (gid.x < qw && gid.y < qh) {
        dst4.write(half4(y, 0.0h, 0.0h, 0.0h), gid);
    }
    sh[tid.y][tid.x] = y;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if ((tid.x & 3u) == 0u && (tid.y & 3u) == 0u) {
        const uint2 g16 = gid >> 2u;
        if (g16.x < dst16.get_width() && g16.y < dst16.get_height()) {
            const half4 acc =
                half4(sh[tid.y][tid.x], sh[tid.y][tid.x + 1], sh[tid.y][tid.x + 2], sh[tid.y][tid.x + 3]) +
                half4(sh[tid.y + 1][tid.x], sh[tid.y + 1][tid.x + 1], sh[tid.y + 1][tid.x + 2], sh[tid.y + 1][tid.x + 3]) +
                half4(sh[tid.y + 2][tid.x], sh[tid.y + 2][tid.x + 1], sh[tid.y + 2][tid.x + 2], sh[tid.y + 2][tid.x + 3]) +
                half4(sh[tid.y + 3][tid.x], sh[tid.y + 3][tid.x + 1], sh[tid.y + 3][tid.x + 2], sh[tid.y + 3][tid.x + 3]);
            const half y16 = (acc.x + acc.y + acc.z + acc.w) * 0.0625h;
            dst16.write(half4(y16, 0.0h, 0.0h, 0.0h), g16);
        }
    }
}

// Bilinearly upsamples 1/4-res 8x8 fine block MVs directly into full input-res RG16Float motionTexture
// for MTL4FXTemporalScaler (motionVectorScale = 4.0 maps quarter-res pixel offsets to input pixels).
kernel void nds3d_mfx_upsample_mv(
    device const float2*           fine_mv    [[buffer(0)]],
    device const uint*             cut_blocks [[buffer(1)]],
    device uint*                   scene_cut  [[buffer(2)]],
    constant uint4&                dims       [[buffer(3)]], // x=renderW, y=renderH, z=fineBx, w=fineBy
    texture2d<half, access::write> mv_tex     [[texture(0)]],
    texture2d<half, access::read>  cur_luma4  [[texture(1)]],
    texture2d<half, access::read>  prev_luma4 [[texture(2)]],
    uint2 gid [[thread_position_in_grid]]) {
    const uint rw = dims.x, rh = dims.y, bx = dims.z, by = dims.w;
    if (gid.x == 0u && gid.y == 0u) {
        const uint total = max(bx * by, 1u);
        scene_cut[0] = (cut_blocks[0] * 100u >= total * 45u) ? 1u : 0u;
    }
    if (gid.x >= rw || gid.y >= rh) return;
    const uint2 qMax = uint2(max(cur_luma4.get_width(), 1u) - 1u, max(cur_luma4.get_height(), 1u) - 1u);
    const uint2 qPos = min(gid >> 2u, qMax);
    if (abs(cur_luma4.read(qPos).r - prev_luma4.read(qPos).r) < 0.006h) {
        mv_tex.write(half4(0.0h), gid);
        return;
    }
    const float2 fpos = (float2(gid) + 0.5f) * (1.0f / 32.0f) - 0.5f;
    const int2 p0 = clamp(int2(floor(fpos)), int2(0), int2(int(bx) - 1, int(by) - 1));
    const int2 p1 = min(p0 + 1, int2(int(bx) - 1, int(by) - 1));
    const float2 frac = clamp(fpos - float2(p0), 0.0f, 1.0f);
    const float2 v00 = fine_mv[p0.y * int(bx) + p0.x];
    const float2 v10 = fine_mv[p0.y * int(bx) + p1.x];
    const float2 v01 = fine_mv[p1.y * int(bx) + p0.x];
    const float2 v11 = fine_mv[p1.y * int(bx) + p1.x];
    const float2 mv = clamp(mix(mix(v00, v10, frac.x), mix(v01, v11, frac.x), frac.y), float2(-64.0f), float2(64.0f));
    mv_tex.write(half4(half(mv.x), half(mv.y), 0.0h, 0.0h), gid);
}

// Reconstructs exact DS 3D alpha channel (skybox transparency + translucent catchers/glass)
// onto the MetalFX Temporal/Spatial super-resolved RGB output into compressed postColorTex_.
fragment half4 nds3d_mfx_alpha_merge_fragment(
    Nds3DFullOut in [[stage_in]],
    texture2d<half, access::sample> inMfxRgb  [[texture(0)]],
    texture2d<half, access::sample> inSrcRgba [[texture(1)]]) {
    constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);
    constexpr sampler sLin(coord::normalized, address::clamp_to_edge, filter::linear);
    const half srcALin = inSrcRgba.sample(sLin, in.uv).a;
    if (srcALin < 0.004h) {
        return half4(0.0h);
    }
    const half3 rgb = clamp(inMfxRgb.sample(sNear, in.uv).rgb, half3(0.0h), half3(1.0h));
    const half srcANear = inSrcRgba.sample(sNear, in.uv).a;
    const half alpha = (srcANear >= 0.996h && srcALin >= 0.5h) ? 1.0h : srcALin;
    return half4(rgb, alpha);
}
