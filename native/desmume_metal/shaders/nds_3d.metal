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
};

struct Nds3DVOut {
    float4 position [[position]];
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
                                       const device Nds3DVertex* verts [[buffer(0)]]) {
    const Nds3DVertex v = verts[vid];
    Nds3DVOut o;
    // Map OpenGL-style clip Z [-w, +w] directly to Metal clip Z [0, +w] while
    // keeping +Y upward (Metal renders +Y to top row y=0, matching DeSmuME top-down memory!).
    o.position = float4(v.position.x, v.position.y, 0.5f * (v.position.z + v.position.w), v.position.w);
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
    if (u.useWBuffer != 0u) {
        return clamp((4096.0f * max(in.clipW, 0.0f)) / 16777215.0f, 0.0f, 1.0f);
    }
    return clamp((floor(clamp(in.position.z, 0.0f, 1.0f) * 4194303.0f) * 4.0f) / 16777215.0f, 0.0f, 1.0f);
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
            constexpr sampler sLin(coord::normalized, address::clamp_to_edge, filter::linear);
            texColor = tex.sample(sLin, uv);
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
    uint pad0;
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
// Real 3D Soft Shadows & Contact Occlusion (Half-Res GTAO + Depth-Guided
// Bilateral Blur + Colored Ambient Shadow Bounce + Soft Shadow Penumbra)
// ============================================================================

struct Nds3DGtaoParams {
    uint  fbWidth;
    uint  fbHeight;
    uint  aoWidth;
    uint  aoHeight;
    uint  useWBuffer;
    uint  shadowMode;     // 1 = Subtle, 2 = Rich
    uint  hasShadowBatch; // 1 when DS POLYGON_MODE_SHADOW ran this frame
    float clearDepth;
};

static inline float gtao_linear_depth(float d, uint useWBuffer) {
    if (useWBuffer != 0u) {
        return max(d * 512.0f, 0.001f);
    }
    return 1.0f / max(1.001f - d, 0.001f);
}

static inline float3 gtao_view_pos(float2 uv, float z) {
    return float3((uv.x - 0.5f) * 1.333333f * z, (0.5f - uv.y) * z, z);
}

static inline bool gtao_is_sky_depth(float d, float clearDepth) {
    return (d >= clearDepth - 1e-4f) || (d >= 0.9992f);
}

static inline half gtao_luma(half3 rgb) {
    return dot(rgb, half3(0.2126h, 0.7152h, 0.0722h));
}

// Pass 1: Half-resolution Horizon-Based Ground-Truth Ambient Occlusion (GTAO)
kernel void nds3d_gtao_compute(
    texture2d<half,  access::read>  inColor [[texture(0)]],
    texture2d<float, access::read>  inDepth [[texture(1)]],
    texture2d<half,  access::write> outAo   [[texture(2)]],
    constant Nds3DGtaoParams&       p       [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.aoWidth || gid.y >= p.aoHeight) return;

    const int2 fbMax = int2(int(p.fbWidth) - 1, int(p.fbHeight) - 1);
    const int2 fp = clamp(int2(gid * 2u), int2(0), fbMax);
    const float dC = inDepth.read(uint2(fp)).r;
    const half4 cC = inColor.read(uint2(fp));

    // Reject sky/clear plane and transparent 3D backdrop so 2D sky & cutouts stay 100% clean.
    if (cC.a < 0.05h || gtao_is_sky_depth(dC, p.clearDepth)) {
        outAo.write(half4(1.0h, 0.0h, 0.0h, 1.0h), gid);
        return;
    }

    // Fade out on extreme near-plane 3D HUD overlays.
    const float nearFade = smoothstep(0.0015f, 0.015f, dC);
    if (nearFade <= 0.001f) {
        outAo.write(half4(1.0h, 0.0h, 0.0h, 1.0h), gid);
        return;
    }

    const float2 invFb = 1.0f / float2(float(p.fbWidth), float(p.fbHeight));
    const float2 uvC = (float2(fp) + 0.5f) * invFb;
    const float zC = gtao_linear_depth(dC, p.useWBuffer);
    const float3 P = gtao_view_pos(uvC, zC);

    // Min-slope 4-tap view-space normal reconstruction (avoids false silhouette normals).
    const int2 pL = clamp(fp + int2(-2,  0), int2(0), fbMax);
    const int2 pR = clamp(fp + int2( 2,  0), int2(0), fbMax);
    const int2 pT = clamp(fp + int2( 0, -2), int2(0), fbMax);
    const int2 pB = clamp(fp + int2( 0,  2), int2(0), fbMax);
    const float dL = inDepth.read(uint2(pL)).r;
    const float dR = inDepth.read(uint2(pR)).r;
    const float dT = inDepth.read(uint2(pT)).r;
    const float dB = inDepth.read(uint2(pB)).r;
    const float zL = gtao_linear_depth(dL, p.useWBuffer);
    const float zR = gtao_linear_depth(dR, p.useWBuffer);
    const float zT = gtao_linear_depth(dT, p.useWBuffer);
    const float zB = gtao_linear_depth(dB, p.useWBuffer);
    const float3 PL = gtao_view_pos((float2(pL) + 0.5f) * invFb, zL);
    const float3 PR = gtao_view_pos((float2(pR) + 0.5f) * invFb, zR);
    const float3 PT = gtao_view_pos((float2(pT) + 0.5f) * invFb, zT);
    const float3 PB = gtao_view_pos((float2(pB) + 0.5f) * invFb, zB);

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

    const float3 V = normalize(-P);
    const float resScale = max(float(p.fbWidth) / 256.0f, 1.0f);
    const float screenRadiusAo = clamp(resScale * ((p.shadowMode >= 2u) ? 4.6f : 3.4f), 3.0f, 36.0f);
    const float worldPerAoPx = (1.333333f * zC) / max(float(p.aoWidth), 1.0f);
    const float worldRadius = max(screenRadiusAo * worldPerAoPx * 1.25f, 1e-4f);
    const float invWorldRadius = 1.0f / worldRadius;

    // Static interleaved gradient noise (zero temporal flicker, cleanly removed by bilateral blur)
    const float ign = fract(52.9829189f * fract(dot(float2(gid), float2(0.06711056f, 0.00583715f))));
    const float j0  = fract(ign * 7.31f);
    const float phi0 = ign * 3.14159265f;

    float visAcc = 0.0f;
    float visW = 0.0f;
    for (uint dirIdx = 0u; dirIdx < 4u; ++dirIdx) {
        const float angle = phi0 + float(dirIdx) * 0.78539816f;
        const float2 dir = float2(cos(angle), sin(angle));

        // Project normal onto the slice plane spanned by V and view-space slice direction
        const float3 sliceDir = float3(dir.x, -dir.y, 0.0f);
        const float3 orthoDir = sliceDir - dot(sliceDir, V) * V;
        const float3 axis = normalize(cross(sliceDir, V));
        const float3 projN = N - axis * dot(N, axis);
        const float projNLen = max(length(projN), 1e-5f);
        const float cosN = clamp(dot(projN, V) / projNLen, -1.0f, 1.0f);
        const float signN = (dot(projN, orthoDir) < 0.0f) ? 1.0f : -1.0f;
        const float nAngle = signN * acos(cosN);
        const float sinN = sin(nAngle);

        float cosH1 = -1.0f;
        float cosH2 = -1.0f;

        for (uint stepIdx = 1u; stepIdx <= 3u; ++stepIdx) {
            const float t = (float(stepIdx) - 0.5f + 0.45f * j0) / 3.0f;
            const float rFull = max(2.0f, t * t * screenRadiusAo * 2.0f);
            const int2 off = int2(round(dir * rFull));

            // Positive direction (+dir)
            const int2 sp1 = clamp(fp + off, int2(0), fbMax);
            const float d1 = inDepth.read(uint2(sp1)).r;
            if (!gtao_is_sky_depth(d1, p.clearDepth)) {
                const float z1 = gtao_linear_depth(d1, p.useWBuffer);
                const float3 delta1 = gtao_view_pos((float2(sp1) + 0.5f) * invFb, z1) - P;
                const float dist1 = length(delta1);
                const float rel1 = dist1 * invWorldRadius;
                // Strict thickness/distance falloff eliminates dark halos around foreground characters
                if (dist1 > 1e-5f && rel1 < 1.25f) {
                    const float falloff1 = saturate(1.0f - rel1 * rel1 * 0.64f);
                    const float c1 = dot(delta1 / dist1, V);
                    cosH1 = max(cosH1, mix(-1.0f, c1, falloff1));
                }
            }

            // Negative direction (-dir)
            const int2 sp2 = clamp(fp - off, int2(0), fbMax);
            const float d2 = inDepth.read(uint2(sp2)).r;
            if (!gtao_is_sky_depth(d2, p.clearDepth)) {
                const float z2 = gtao_linear_depth(d2, p.useWBuffer);
                const float3 delta2 = gtao_view_pos((float2(sp2) + 0.5f) * invFb, z2) - P;
                const float dist2 = length(delta2);
                const float rel2 = dist2 * invWorldRadius;
                if (dist2 > 1e-5f && rel2 < 1.25f) {
                    const float falloff2 = saturate(1.0f - rel2 * rel2 * 0.64f);
                    const float c2 = dot(delta2 / dist2, V);
                    cosH2 = max(cosH2, mix(-1.0f, c2, falloff2));
                }
            }
        }

        const float h1 = nAngle + max(-acos(clamp(cosH1, -1.0f, 1.0f)) - nAngle, -1.5707963f);
        const float h2 = nAngle + min( acos(clamp(cosH2, -1.0f, 1.0f)) - nAngle,  1.5707963f);
        const float arc1 = -cos(2.0f * h1 - nAngle) + cosN + 2.0f * h1 * sinN;
        const float arc2 = -cos(2.0f * h2 - nAngle) + cosN + 2.0f * h2 * sinN;
        const float maxSliceVis = max(cosN + nAngle * sinN, 1e-4f);
        visAcc += saturate((0.25f * (arc1 + arc2)) / maxSliceVis) * projNLen;
        visW += projNLen;
    }

    const float vis = saturate(visAcc / max(visW, 1e-4f));
    // Slightly deepen grounded contact shadows on upward-facing floors/roads (N.y > 0.35)
    const float floorBoost = mix(1.0f, 1.18f, smoothstep(0.25f, 0.70f, N.y));
    const float power = ((p.shadowMode >= 2u) ? 1.48f : 1.16f) * floorBoost;
    const float strength = ((p.shadowMode >= 2u) ? 0.90f : 0.70f) * nearFade;
    const float minAo = (p.shadowMode >= 2u) ? 0.28f : 0.42f;
    const float ao = max(mix(1.0f, pow(vis, power), strength), minAo);
    outAo.write(half4(half(ao), 0.0h, 0.0h, 1.0h), gid);
}

static inline void gtao_bilateral_blur_axis(
    texture2d<half,  access::read>  inAo,
    texture2d<float, access::read>  inDepth,
    texture2d<half,  access::write> outAo,
    constant Nds3DGtaoParams&       p,
    uint2 gid,
    int2 axis) {
    if (gid.x >= p.aoWidth || gid.y >= p.aoHeight) return;

    const int2 aoMax = int2(int(p.aoWidth) - 1, int(p.aoHeight) - 1);
    const int2 fbMax = int2(int(p.fbWidth) - 1, int(p.fbHeight) - 1);
    const int2 fpC = clamp(int2(gid * 2u), int2(0), fbMax);
    const float dC = inDepth.read(uint2(fpC)).r;
    const float aoC = float(inAo.read(gid).r);

    if (gtao_is_sky_depth(dC, p.clearDepth)) {
        outAo.write(half4(1.0h, 0.0h, 0.0h, 1.0h), gid);
        return;
    }

    const float zC = gtao_linear_depth(dC, p.useWBuffer);
    const float invDepthTol = 1.0f / (0.038f * zC + 1e-4f);
    constexpr float kSpatial[4] = { 1.0f, 0.88f, 0.60f, 0.32f };

    float acc = aoC;
    float wSum = 1.0f;

    for (int k = 1; k <= 3; ++k) {
        const float sw = kSpatial[k];
        const int2 gpPos = clamp(int2(gid) + axis * k, int2(0), aoMax);
        const float dPos = inDepth.read(uint2(clamp(gpPos * 2, int2(0), fbMax))).r;
        if (!gtao_is_sky_depth(dPos, p.clearDepth)) {
            const float zPos = gtao_linear_depth(dPos, p.useWBuffer);
            const float w = sw * exp(-abs(zPos - zC) * invDepthTol);
            acc += float(inAo.read(uint2(gpPos)).r) * w;
            wSum += w;
        }

        const int2 gpNeg = clamp(int2(gid) - axis * k, int2(0), aoMax);
        const float dNeg = inDepth.read(uint2(clamp(gpNeg * 2, int2(0), fbMax))).r;
        if (!gtao_is_sky_depth(dNeg, p.clearDepth)) {
            const float zNeg = gtao_linear_depth(dNeg, p.useWBuffer);
            const float w = sw * exp(-abs(zNeg - zC) * invDepthTol);
            acc += float(inAo.read(uint2(gpNeg)).r) * w;
            wSum += w;
        }
    }

    outAo.write(half4(half(saturate(acc / max(wSum, 1e-5f))), 0.0h, 0.0h, 1.0h), gid);
}

// Pass 2: Horizontal 7-tap depth-guided bilateral blur
kernel void nds3d_gtao_blur_h(
    texture2d<half,  access::read>  inAo    [[texture(0)]],
    texture2d<float, access::read>  inDepth [[texture(1)]],
    texture2d<half,  access::write> outAo   [[texture(2)]],
    constant Nds3DGtaoParams&       p       [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
    gtao_bilateral_blur_axis(inAo, inDepth, outAo, p, gid, int2(1, 0));
}

// Pass 3: Vertical 7-tap depth-guided bilateral blur
kernel void nds3d_gtao_blur_v(
    texture2d<half,  access::read>  inAo    [[texture(0)]],
    texture2d<float, access::read>  inDepth [[texture(1)]],
    texture2d<half,  access::write> outAo   [[texture(2)]],
    constant Nds3DGtaoParams&       p       [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
    gtao_bilateral_blur_axis(inAo, inDepth, outAo, p, gid, int2(0, 1));
}

// Pass 4: Full-res depth-guided GTAO upsample + colored ambient shadow bounce +
// optical soft-penumbra feathering on DS POLYGON_MODE_SHADOW boundaries.
kernel void nds3d_shadow_apply(
    texture2d<half,  access::read>  inColor  [[texture(0)]],
    texture2d<float, access::read>  inDepth  [[texture(1)]],
    texture2d<half,  access::read>  inAo     [[texture(2)]],
    texture2d<half,  access::write> outColor [[texture(3)]],
    constant Nds3DGtaoParams&       p        [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.fbWidth || gid.y >= p.fbHeight) return;

    half4 col = inColor.read(gid);
    const float dC = inDepth.read(gid).r;
    if (col.a < 0.05h || gtao_is_sky_depth(dC, p.clearDepth)) {
        outColor.write(col, gid);
        return;
    }

    const int2 aoMax = int2(int(p.aoWidth) - 1, int(p.aoHeight) - 1);
    const int2 fbMax = int2(int(p.fbWidth) - 1, int(p.fbHeight) - 1);
    const float zC = gtao_linear_depth(dC, p.useWBuffer);

    // Depth-guided 2x2 bilateral upsample of half-res GTAO (prevents halo bleeding on high-res edges)
    const float2 aoCoord = (float2(gid) + 0.5f) * 0.5f - 0.5f;
    const int2 a0 = clamp(int2(floor(aoCoord)), int2(0), aoMax);
    const int2 a1 = min(a0 + int2(1, 1), aoMax);
    const float2 fr = saturate(aoCoord - float2(a0));

    const int2 coords[4] = {
        int2(a0.x, a0.y), int2(a1.x, a0.y),
        int2(a0.x, a1.y), int2(a1.x, a1.y)
    };
    const float bWeights[4] = {
        (1.0f - fr.x) * (1.0f - fr.y), fr.x * (1.0f - fr.y),
        (1.0f - fr.x) * fr.y,          fr.x * fr.y
    };

    float aoAcc = 0.0f;
    float wAcc = 0.0f;
    const float invUpsampleTol = 1.0f / (0.045f * zC + 1e-4f);
    for (int i = 0; i < 4; ++i) {
        const float ds = inDepth.read(uint2(clamp(coords[i] * 2, int2(0), fbMax))).r;
        const float zs = gtao_linear_depth(ds, p.useWBuffer);
        const float dw = gtao_is_sky_depth(ds, p.clearDepth) ? 0.01f : exp(-abs(zs - zC) * invUpsampleTol);
        const float w = bWeights[i] * dw + 1e-4f;
        aoAcc += float(inAo.read(uint2(coords[i])).r) * w;
        wAcc += w;
    }
    const half ao = half(saturate(aoAcc / max(wAcc, 1e-5f)));

    // Soft penumbra feathering on continuous planar surfaces when DS shadow volumes ran this frame:
    // softens sharp shadow-volume luminance edges while preserving chromatic textures & 3D silhouettes.
    if (p.hasShadowBatch != 0u && col.a >= 0.95h) {
        const int stepPx = max(1, int(round((float(p.fbWidth) / 256.0f) * ((p.shadowMode >= 2u) ? 1.4f : 0.9f))));
        const int2 ip = int2(gid);
        const int2 pL = clamp(ip + int2(-stepPx, 0), int2(0), fbMax);
        const int2 pR = clamp(ip + int2( stepPx, 0), int2(0), fbMax);
        const int2 pT = clamp(ip + int2(0, -stepPx), int2(0), fbMax);
        const int2 pB = clamp(ip + int2(0,  stepPx), int2(0), fbMax);

        const float zL = gtao_linear_depth(inDepth.read(uint2(pL)).r, p.useWBuffer);
        const float zR = gtao_linear_depth(inDepth.read(uint2(pR)).r, p.useWBuffer);
        const float zT = gtao_linear_depth(inDepth.read(uint2(pT)).r, p.useWBuffer);
        const float zB = gtao_linear_depth(inDepth.read(uint2(pB)).r, p.useWBuffer);

        const float planeErr = max(abs(zL + zR - 2.0f * zC), abs(zT + zB - 2.0f * zC));
        const float maxJump  = max(max(abs(zL - zC), abs(zR - zC)), max(abs(zT - zC), abs(zB - zC)));
        if (planeErr < 0.014f * zC && maxJump < 0.045f * zC) {
            const half lC = gtao_luma(col.rgb);
            const half3 chC = col.rgb / max(lC, 0.05h);

            const int2 penCoords[8] = {
                pL, pR, pT, pB,
                clamp(ip + int2(-stepPx, -stepPx), int2(0), fbMax),
                clamp(ip + int2( stepPx, -stepPx), int2(0), fbMax),
                clamp(ip + int2(-stepPx,  stepPx), int2(0), fbMax),
                clamp(ip + int2( stepPx,  stepPx), int2(0), fbMax)
            };

            half lumaSum = lC * 2.0h;
            half lumaW = 2.0h;
            half shadowEdge = 0.0h;

            for (int k = 0; k < 8; ++k) {
                const half4 nc = inColor.read(uint2(penCoords[k]));
                if (nc.a < 0.95h) continue;
                const half lN = gtao_luma(nc.rgb);
                const half3 chN = nc.rgb / max(lN, 0.05h);
                const half cDiff = length(chN - chC);
                const half chromaMatch = smoothstep(0.22h, 0.07h, cDiff);
                const half lJump = abs(lN - lC);
                const half isShadStep = chromaMatch * smoothstep(0.06h, 0.18h, lJump);
                const half tapW = ((k < 4) ? 1.0h : 0.7h) * chromaMatch;
                lumaSum += lN * tapW;
                lumaW += tapW;
                shadowEdge = max(shadowEdge, isShadStep);
            }

            if (shadowEdge > 0.04h && lC > 0.02h) {
                const half targetLuma = lumaSum / max(lumaW, 1e-4h);
                const half blendAmt = shadowEdge * ((p.shadowMode >= 2u) ? 0.80h : 0.60h);
                const half finalLuma = mix(lC, targetLuma, blendAmt);
                col.rgb = clamp(col.rgb * (finalLuma / lC), half3(0.0h), half3(1.0h));
            }
        }
    }

    // Colored ambient shadow bounce (preserves hue richness + subtle cool sky ambient fill)
    const half3 deepShadow = col.rgb * (col.rgb * 0.20h + half3(0.12h, 0.14h, 0.22h));
    col.rgb = clamp(mix(deepShadow, col.rgb, ao), half3(0.0h), half3(1.0h));
    outColor.write(col, gid);
}

// ============================================================================
// 3-Pass Analytical SMAA 1x Compute Pipeline on 3D Output (Metal 4 & Metal 3)
// Zero-LUT exact trapezoid coverage integration, runs BEFORE 2D HUD composition
// so 2D text stays crisp while EdgeMark/Fog & 3D silhouettes get full AA.
// ============================================================================

struct Nds3DSmaaParams {
    uint  fbWidth;
    uint  fbHeight;
    float edgeThreshold;
    uint  maxSearchSteps;
};

static inline half smaa_color_delta(half4 a, half4 b) {
    if (a.a < 0.5h || b.a < 0.5h) {
        return 0.0h;
    }
    const half3 d = abs(a.rgb - b.rgb);
    return max(max(d.r, d.g), d.b);
}

// Pass 1: Color edge detection with local contrast adaptation (alpha-cutout safe)
kernel void nds3d_smaa_edge(
    texture2d<half, access::read>  inColor  [[texture(0)]],
    texture2d<half, access::write> outEdges [[texture(1)]],
    constant Nds3DSmaaParams&      p        [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.fbWidth || gid.y >= p.fbHeight) return;

    const half4 cC = inColor.read(gid);
    if (cC.a < 0.5h) {
        outEdges.write(half4(0.0h), gid);
        return;
    }

    const int2 fbMax = int2(int(p.fbWidth) - 1, int(p.fbHeight) - 1);
    const int2 ip = int2(gid);
    const half4 cL = inColor.read(uint2(clamp(ip + int2(-1,  0), int2(0), fbMax)));
    const half4 cT = inColor.read(uint2(clamp(ip + int2( 0, -1), int2(0), fbMax)));

    const half dL = (gid.x > 0u) ? smaa_color_delta(cC, cL) : 0.0h;
    const half dT = (gid.y > 0u) ? smaa_color_delta(cC, cT) : 0.0h;
    const half thresh = half(p.edgeThreshold);

    half2 edges = step(half2(thresh), half2(dL, dT));
    if (edges.x == 0.0h && edges.y == 0.0h) {
        outEdges.write(half4(0.0h), gid);
        return;
    }

    // Local contrast adaptation suppresses noisy low-contrast interior ripples near sharp edges
    const half4 cR  = inColor.read(uint2(clamp(ip + int2( 1,  0), int2(0), fbMax)));
    const half4 cB  = inColor.read(uint2(clamp(ip + int2( 0,  1), int2(0), fbMax)));
    const half4 cLL = inColor.read(uint2(clamp(ip + int2(-2,  0), int2(0), fbMax)));
    const half4 cTT = inColor.read(uint2(clamp(ip + int2( 0, -2), int2(0), fbMax)));

    const half dR  = smaa_color_delta(cC, cR);
    const half dB  = smaa_color_delta(cC, cB);
    const half dLL = smaa_color_delta(cL, cLL);
    const half dTT = smaa_color_delta(cT, cTT);

    const half maxDelta = max(max(dL, dT), max(max(dR, dB), max(dLL, dTT)));
    edges *= step(maxDelta, 2.0h * half2(dL, dT));
    outEdges.write(half4(edges.x, edges.y, 0.0h, 1.0h), gid);
}

static inline float2 smaa_line_trapezoid(float y0, float y1) {
    if (y0 >= 0.0f && y1 >= 0.0f) {
        return float2(0.5f * (y0 + y1), 0.0f);
    }
    if (y0 <= 0.0f && y1 <= 0.0f) {
        return float2(0.0f, 0.5f * (-y0 - y1));
    }
    const float denom = max(abs(y1 - y0), 1e-6f);
    if (y0 > 0.0f) {
        const float t = y0 / denom;
        return float2(0.5f * y0 * t, 0.5f * (-y1) * (1.0f - t));
    }
    const float t = (-y0) / denom;
    return float2(0.5f * y1 * (1.0f - t), 0.5f * (-y0) * t);
}

static inline float2 smaa_analytical_area(float d1,
                                          float d2,
                                          bool c1Pos,
                                          bool c1Neg,
                                          bool c2Pos,
                                          bool c2Neg) {
    const int s1 = (c1Pos && !c1Neg) ? 1 : ((!c1Pos && c1Neg) ? -1 : 0);
    const int s2 = (c2Pos && !c2Neg) ? 1 : ((!c2Pos && c2Neg) ? -1 : 0);
    if (s1 == 0 && s2 == 0) {
        return float2(0.0f);
    }

    const float L = max(d1 + d2 + 1.0f, 1.0f);
    const float t0 = d1 / L;
    const float t1 = (d1 + 1.0f) / L;

    if (s1 != 0 && s2 != 0) {
        if (s1 == -s2) {
            // Z-shape diagonal ramp across full span L
            const float h1 = 0.5f * float(s1);
            const float h2 = 0.5f * float(s2);
            return smaa_line_trapezoid(mix(h1, h2, t0), mix(h1, h2, t1));
        }
        // U-shape: gentle end smoothing without over-rounding corners
        const float hs = 0.35f * float(s1);
        const float mid = 0.5f * L;
        if (d1 + 0.5f < mid) {
            const float u0 = saturate(t0 * 2.0f);
            const float u1 = saturate(t1 * 2.0f);
            return smaa_line_trapezoid(mix(hs, 0.0f, u0), mix(hs, 0.0f, u1));
        }
        const float u0 = saturate((t0 - 0.5f) * 2.0f);
        const float u1 = saturate((t1 - 0.5f) * 2.0f);
        return smaa_line_trapezoid(mix(0.0f, hs, u0), mix(0.0f, hs, u1));
    }

    // L-shape ramp from single crossing end
    const float h1 = (s1 != 0) ? (0.5f * float(s1)) : 0.0f;
    const float h2 = (s2 != 0) ? (0.5f * float(s2)) : 0.0f;
    return smaa_line_trapezoid(mix(h1, h2, t0), mix(h1, h2, t1));
}

// Pass 2: Edge span search & analytical subpixel coverage weights
// Output weights: x=blend p with TOP, y=blend (p-0,1) with BOTTOM,
//                 z=blend p with LEFT, w=blend (p-1,0) with RIGHT.
kernel void nds3d_smaa_weights(
    texture2d<half, access::read>  inEdges    [[texture(0)]],
    texture2d<half, access::write> outWeights [[texture(1)]],
    constant Nds3DSmaaParams&      p          [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.fbWidth || gid.y >= p.fbHeight) return;

    const half2 e = inEdges.read(gid).rg;
    if (e.r < 0.5h && e.g < 0.5h) {
        outWeights.write(half4(0.0h), gid);
        return;
    }

    const int maxSteps = int(max(p.maxSearchSteps, 4u));
    const int w = int(p.fbWidth);
    const int h = int(p.fbHeight);
    const int x = int(gid.x);
    const int y = int(gid.y);
    half4 weights = half4(0.0h);

    // Horizontal edge (e.g): separates pixel (x, y-1) above from pixel (x, y) below
    if (e.g >= 0.5h) {
        int dL = 0;
        while (dL < maxSteps && (x - dL) > 0) {
            if (inEdges.read(uint2(x - dL, y)).r >= 0.5h) break;
            if (y > 0 && inEdges.read(uint2(x - dL, y - 1)).r >= 0.5h) break;
            if (inEdges.read(uint2(x - dL - 1, y)).g < 0.5h) break;
            dL++;
        }
        int dR = 0;
        while (dR < maxSteps && (x + dR + 1) < w) {
            if (inEdges.read(uint2(x + dR + 1, y)).r >= 0.5h) break;
            if (y > 0 && inEdges.read(uint2(x + dR + 1, y - 1)).r >= 0.5h) break;
            if (inEdges.read(uint2(x + dR + 1, y)).g < 0.5h) break;
            dR++;
        }

        const int xLeft = x - dL;
        const int xRightEdge = x + dR + 1;
        const bool e1Bot = inEdges.read(uint2(xLeft, y)).r >= 0.5h;
        const bool e1Top = (y > 0) ? (inEdges.read(uint2(xLeft, y - 1)).r >= 0.5h) : false;
        const bool e2Bot = (xRightEdge < w) ? (inEdges.read(uint2(xRightEdge, y)).r >= 0.5h) : false;
        const bool e2Top = (xRightEdge < w && y > 0) ? (inEdges.read(uint2(xRightEdge, y - 1)).r >= 0.5h) : false;

        const float2 aH = smaa_analytical_area(float(dL), float(dR), e1Bot, e1Top, e2Bot, e2Top);
        weights.x = half(saturate(aH.x));
        weights.y = half(saturate(aH.y));
    }

    // Vertical edge (e.r): separates pixel (x-1, y) left from pixel (x, y) right
    if (e.r >= 0.5h) {
        int dU = 0;
        while (dU < maxSteps && (y - dU) > 0) {
            if (inEdges.read(uint2(x, y - dU)).g >= 0.5h) break;
            if (x > 0 && inEdges.read(uint2(x - 1, y - dU)).g >= 0.5h) break;
            if (inEdges.read(uint2(x, y - dU - 1)).r < 0.5h) break;
            dU++;
        }
        int dD = 0;
        while (dD < maxSteps && (y + dD + 1) < h) {
            if (inEdges.read(uint2(x, y + dD + 1)).g >= 0.5h) break;
            if (x > 0 && inEdges.read(uint2(x - 1, y + dD + 1)).g >= 0.5h) break;
            if (inEdges.read(uint2(x, y + dD + 1)).r < 0.5h) break;
            dD++;
        }

        const int yTop = y - dU;
        const int yBotEdge = y + dD + 1;
        const bool e1Right = inEdges.read(uint2(x, yTop)).g >= 0.5h;
        const bool e1Left  = (x > 0) ? (inEdges.read(uint2(x - 1, yTop)).g >= 0.5h) : false;
        const bool e2Right = (yBotEdge < h) ? (inEdges.read(uint2(x, yBotEdge)).g >= 0.5h) : false;
        const bool e2Left  = (yBotEdge < h && x > 0) ? (inEdges.read(uint2(x - 1, yBotEdge)).g >= 0.5h) : false;

        const float2 aV = smaa_analytical_area(float(dU), float(dD), e1Right, e1Left, e2Right, e2Left);
        weights.z = half(saturate(aV.x));
        weights.w = half(saturate(aV.y));
    }

    outWeights.write(weights, gid);
}

// Pass 3: Neighborhood blending (alpha-preserving so 3D-over-2D sky cutouts stay fringe-free)
kernel void nds3d_smaa_blend(
    texture2d<half, access::read>  inColor   [[texture(0)]],
    texture2d<half, access::read>  inWeights [[texture(1)]],
    texture2d<half, access::write> outColor  [[texture(2)]],
    constant Nds3DSmaaParams&      p         [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.fbWidth || gid.y >= p.fbHeight) return;

    const half4 cC = inColor.read(gid);
    if (cC.a < 0.5h) {
        outColor.write(cC, gid);
        return;
    }

    const half4 wSelf = inWeights.read(gid);
    const half aTop   = wSelf.x;
    const half aBot   = (gid.y + 1u < p.fbHeight) ? inWeights.read(uint2(gid.x, gid.y + 1u)).y : 0.0h;
    const half aLeft  = wSelf.z;
    const half aRight = (gid.x + 1u < p.fbWidth) ? inWeights.read(uint2(gid.x + 1u, gid.y)).w : 0.0h;

    if (max(max(aTop, aBot), max(aLeft, aRight)) < 1e-4h) {
        outColor.write(cC, gid);
        return;
    }

    half3 outRgb = cC.rgb;
    if ((aLeft + aRight) >= (aTop + aBot)) {
        // Horizontal blend across vertical edges
        half wL = aLeft;
        half wR = aRight;
        const half4 cL = (wL > 1e-4h && gid.x > 0u) ? inColor.read(uint2(gid.x - 1u, gid.y)) : cC;
        const half4 cR = (wR > 1e-4h && gid.x + 1u < p.fbWidth) ? inColor.read(uint2(gid.x + 1u, gid.y)) : cC;
        if (cL.a < 0.5h) wL = 0.0h;
        if (cR.a < 0.5h) wR = 0.0h;
        const half sum = wL + wR;
        if (sum > 1e-4h) {
            const half scale = (sum > 0.85h) ? (0.85h / sum) : 1.0h;
            wL *= scale;
            wR *= scale;
            outRgb = cC.rgb * (1.0h - wL - wR) + cL.rgb * wL + cR.rgb * wR;
        }
    } else {
        // Vertical blend across horizontal edges
        half wT = aTop;
        half wB = aBot;
        const half4 cT = (wT > 1e-4h && gid.y > 0u) ? inColor.read(uint2(gid.x, gid.y - 1u)) : cC;
        const half4 cB = (wB > 1e-4h && gid.y + 1u < p.fbHeight) ? inColor.read(uint2(gid.x, gid.y + 1u)) : cC;
        if (cT.a < 0.5h) wT = 0.0h;
        if (cB.a < 0.5h) wB = 0.0h;
        const half sum = wT + wB;
        if (sum > 1e-4h) {
            const half scale = (sum > 0.85h) ? (0.85h / sum) : 1.0h;
            wT *= scale;
            wB *= scale;
            outRgb = cC.rgb * (1.0h - wT - wB) + cT.rgb * wT + cB.rgb * wB;
        }
    }

    outColor.write(half4(clamp(outRgb, half3(0.0h), half3(1.0h)), cC.a), gid);
}
