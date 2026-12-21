// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Precompiled Metal 3.0 Nintendo DS 3D Hardware Renderer shaders (DesmumeMetalCore).
// Implements the full DS 3D pipeline on Apple Silicon TBDR GPU:
//   - Perspective-correct Z-buffer and W-buffer depth calculation
//   - All 4 DS polygon modes: Modulate, Decal, Toon/Highlight (32-entry table), Shadow
//   - Alpha test & translucent polygon blending semantics
//   - Rear-plane ClearImage (color + 24-bit depth + fog flag)
//   - Hardware Edge Marking pass (8-color edge table + PolyID / depth neighborhood)
//   - Hardware Distance Fog pass (32-entry density table, color+alpha or alpha-only)
//   - Fast GPU RGBA8888 -> RGBA5551 conversion for direct DS Display Capture (DISPCAPCNT)

#include <metal_stdlib>
using namespace metal;

struct Nds3DVertex {
    float4 position;    // offset  0: Clip space (x, y, z, w) from DeSmuME GE
    float4 color;       // offset 16: Vertex color RGB [0..1], poly alpha [0..1]
    float2 texCoord;    // offset 32: Unnormalized texels (u, v)
    float2 texInvSize;  // offset 40: (1/texW, 1/texH)
    uint   polyFlags;   // offset 48: Bit-packed per-polygon flags:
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
    uint   pad0;        // offset 52
    uint   pad1;        // offset 56
    uint   pad2;        // offset 60 -> exact 64-byte stride matching C++ Nds3DVertex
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
    float4 color;
    float  clipW;
    uint   polyFlags [[flat]];
};

struct Nds3DFragOut {
    float4 color    [[color(0)]];
    float4 polyInfo [[color(1)]]; // r=polyID/63, g=isWireframe, b=enableFog, a=isOpaque?1:0
    float  depthOut [[depth(any)]];
};

// Early-Z / HSR-preserving output for standard Z-buffer rendering (useWBuffer == 0):
// omitting [[depth(any)]] allows Apple Silicon TBDR to reject occluded fragments in hardware.
struct Nds3DFragOutZBuf {
    float4 color    [[color(0)]];
    float4 polyInfo [[color(1)]];
};

vertex Nds3DVOut nds3d_geometry_vertex(uint vid [[vertex_id]],
                                       const device Nds3DVertex* verts [[buffer(0)]]) {
    const Nds3DVertex v = verts[vid];
    Nds3DVOut o;
    // Map OpenGL-style clip Z [-w, +w] directly to Metal clip Z [0, +w] while
    // keeping +Y upward (Metal renders +Y to top row y=0, matching DeSmuME top-down memory!).
    o.position = float4(v.position.x, v.position.y, 0.5f * (v.position.z + v.position.w), v.position.w);
    o.texCoord = v.texCoord * v.texInvSize;
    o.color = v.color;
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

fragment Nds3DFragOut nds3d_geometry_fragment(Nds3DVOut in [[stage_in]],
                                              texture2d<float, access::sample> tex [[texture(0)]],
                                              constant Nds3DFrameUniforms& u [[buffer(0)]]) {
    const uint polyID         = (in.polyFlags >> 0u) & 0x3Fu;
    const uint polyMode       = (in.polyFlags >> 6u) & 0x03u;
    const bool polyEnableTex  = ((in.polyFlags >> 8u) & 1u) != 0u;
    const bool polyEnableFog  = ((in.polyFlags >> 9u) & 1u) != 0u;
    const bool isWireframe    = ((in.polyFlags >> 10u) & 1u) != 0u;
    const bool singleBitAlpha = ((in.polyFlags >> 12u) & 1u) != 0u;
    const uint wrapS          = (in.polyFlags >> 15u) & 0x03u;
    const uint wrapT          = (in.polyFlags >> 17u) & 0x03u;

    float4 texColor = float4(1.0f);
    if (u.enableTexturing != 0u && polyEnableTex) {
        const float2 uv = float2(wrap_coord(in.texCoord.x, wrapS),
                                 wrap_coord(in.texCoord.y, wrapT));
        if (u.texSmoothing != 0u) {
            constexpr sampler sLin(coord::normalized, address::clamp_to_edge, filter::linear);
            texColor = tex.sample(sLin, uv);
            if (singleBitAlpha) {
                if (texColor.a < 0.5f) {
                    texColor.a = 0.0f;
                } else {
                    texColor.rgb = texColor.rgb / max(texColor.a, 1e-4f);
                    texColor.a = 1.0f;
                }
            }
        } else {
            constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);
            texColor = tex.sample(sNear, uv);
        }
    }

    float4 outCol = texColor * in.color;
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
        const uint toonIdx = clamp(uint(in.color.r * 31.0f + 0.5f), 0u, 31u);
        const float3 toonCol = u.toonTable[toonIdx].rgb;
        if (u.shadingMode != 0u) {
            outCol.rgb = min(texColor.rgb * in.color.r + toonCol, float3(1.0f));
        } else {
            outCol.rgb = texColor.rgb * toonCol;
        }
    } else if (polyMode == 3u) {
        // Shadow polygon
        outCol = in.color;
    }

    if (outCol.a < 0.001f) {
        discard_fragment();
    }
    // DS hardware alpha test discards strictly below ALPHA_TEST_REF (shaderOutput.a < alphaTestRef).
    if (u.enableAlphaTest != 0u && (outCol.a + 1e-3f) < u.alphaTestRef) {
        discard_fragment();
    }

    // DS 24-bit depth calculation (W-buffer or Z-buffer)
    float d;
    if (u.useWBuffer != 0u) {
        d = clamp((4096.0f * max(in.clipW, 0.0f)) / 16777215.0f, 0.0f, 1.0f);
    } else {
        d = clamp((floor(clamp(in.position.z, 0.0f, 1.0f) * 4194303.0f) * 4.0f) / 16777215.0f, 0.0f, 1.0f);
    }

    Nds3DFragOut out;
    out.color = clamp(outCol, 0.0f, 1.0f);
    // alpha = 1.0 for opaque fragments, 0.0 for translucent fragments so colorAttachments[1]
    // SrcAlpha/OneMinusSrcAlpha blending preserves underlying opaque polyID (no edge-mark rings on shadows).
    out.polyInfo = float4(float(polyID) / 63.0f,
                          isWireframe ? 1.0f : 0.0f,
                          polyEnableFog ? 1.0f : 0.0f,
                          (outCol.a > 0.999f) ? 1.0f : 0.0f);
    out.depthOut = d;
    return out;
}

// Hardware Z-buffer variant (useWBuffer == 0): uses rasterizer clip depth directly so Apple
// Silicon TBDR keeps hardware Early-Z and HSR active at 10x (2560x1920).
fragment Nds3DFragOutZBuf nds3d_geometry_fragment_zbuf(Nds3DVOut in [[stage_in]],
                                                       texture2d<float, access::sample> tex [[texture(0)]],
                                                       constant Nds3DFrameUniforms& u [[buffer(0)]]) {
    const uint polyID         = (in.polyFlags >> 0u) & 0x3Fu;
    const uint polyMode       = (in.polyFlags >> 6u) & 0x03u;
    const bool polyEnableTex  = ((in.polyFlags >> 8u) & 1u) != 0u;
    const bool polyEnableFog  = ((in.polyFlags >> 9u) & 1u) != 0u;
    const bool isWireframe    = ((in.polyFlags >> 10u) & 1u) != 0u;
    const bool singleBitAlpha = ((in.polyFlags >> 12u) & 1u) != 0u;
    const uint wrapS          = (in.polyFlags >> 15u) & 0x03u;
    const uint wrapT          = (in.polyFlags >> 17u) & 0x03u;

    float4 texColor = float4(1.0f);
    if (u.enableTexturing != 0u && polyEnableTex) {
        const float2 uv = float2(wrap_coord(in.texCoord.x, wrapS),
                                 wrap_coord(in.texCoord.y, wrapT));
        if (u.texSmoothing != 0u) {
            constexpr sampler sLin(coord::normalized, address::clamp_to_edge, filter::linear);
            texColor = tex.sample(sLin, uv);
            if (singleBitAlpha) {
                if (texColor.a < 0.5f) {
                    texColor.a = 0.0f;
                } else {
                    texColor.rgb = texColor.rgb / max(texColor.a, 1e-4f);
                    texColor.a = 1.0f;
                }
            }
        } else {
            constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);
            texColor = tex.sample(sNear, uv);
        }
    }

    float4 outCol = texColor * in.color;
    if (polyMode == 1u) {
        if (u.enableTexturing != 0u && polyEnableTex) {
            outCol.rgb = mix(in.color.rgb, texColor.rgb, texColor.a);
        } else {
            outCol.rgb = in.color.rgb;
        }
        outCol.a = in.color.a;
    } else if (polyMode == 2u) {
        const uint toonIdx = clamp(uint(in.color.r * 31.0f + 0.5f), 0u, 31u);
        const float3 toonCol = u.toonTable[toonIdx].rgb;
        if (u.shadingMode != 0u) {
            outCol.rgb = min(texColor.rgb * in.color.r + toonCol, float3(1.0f));
        } else {
            outCol.rgb = texColor.rgb * toonCol;
        }
    } else if (polyMode == 3u) {
        outCol = in.color;
    }

    if (outCol.a < 0.001f) {
        discard_fragment();
    }
    if (u.enableAlphaTest != 0u && (outCol.a + 1e-3f) < u.alphaTestRef) {
        discard_fragment();
    }

    Nds3DFragOutZBuf out;
    out.color = clamp(outCol, 0.0f, 1.0f);
    out.polyInfo = float4(float(polyID) / 63.0f,
                          isWireframe ? 1.0f : 0.0f,
                          polyEnableFog ? 1.0f : 0.0f,
                          (outCol.a > 0.999f) ? 1.0f : 0.0f);
    return out;
}

// Solid opaque Z-buffer variant (no discard_fragment(), no [[depth(any)]]):
// unlocks true Apple Silicon TBDR Hidden Surface Removal (HSR) and hardware Early-Z
// for solid opaque polygons (untextured, Decal, or verified alpha==255 textures).
fragment Nds3DFragOutZBuf nds3d_geometry_fragment_zbuf_opaque(Nds3DVOut in [[stage_in]],
                                                              texture2d<float, access::sample> tex [[texture(0)]],
                                                              constant Nds3DFrameUniforms& u [[buffer(0)]]) {
    const uint polyID         = (in.polyFlags >> 0u) & 0x3Fu;
    const uint polyMode       = (in.polyFlags >> 6u) & 0x03u;
    const bool polyEnableTex  = ((in.polyFlags >> 8u) & 1u) != 0u;
    const bool polyEnableFog  = ((in.polyFlags >> 9u) & 1u) != 0u;
    const bool isWireframe    = ((in.polyFlags >> 10u) & 1u) != 0u;
    const uint wrapS          = (in.polyFlags >> 15u) & 0x03u;
    const uint wrapT          = (in.polyFlags >> 17u) & 0x03u;

    float4 texColor = float4(1.0f);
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

    float3 outRgb = texColor.rgb * in.color.rgb;
    if (polyMode == 1u) {
        if (u.enableTexturing != 0u && polyEnableTex) {
            outRgb = mix(in.color.rgb, texColor.rgb, texColor.a);
        } else {
            outRgb = in.color.rgb;
        }
    } else if (polyMode == 2u) {
        const uint toonIdx = clamp(uint(in.color.r * 31.0f + 0.5f), 0u, 31u);
        const float3 toonCol = u.toonTable[toonIdx].rgb;
        if (u.shadingMode != 0u) {
            outRgb = min(texColor.rgb * in.color.r + toonCol, float3(1.0f));
        } else {
            outRgb = texColor.rgb * toonCol;
        }
    }

    Nds3DFragOutZBuf out;
    out.color = float4(clamp(outRgb, 0.0f, 1.0f), 1.0f);
    out.polyInfo = float4(float(polyID) / 63.0f,
                          isWireframe ? 1.0f : 0.0f,
                          polyEnableFog ? 1.0f : 0.0f,
                          1.0f);
    return out;
}

// Stencil-only shadow volume fragment pass (passes 1..4 of DS POLYGON_MODE_SHADOW):
// skips texturing and alpha discard so shadow mask polygons (polyID == 0, any alpha)
// update stencil bit 0x80 with exact DS depth calculation, while color writes are masked off.
fragment Nds3DFragOut nds3d_shadow_stencil_fragment(Nds3DVOut in [[stage_in]],
                                                    constant Nds3DFrameUniforms& u [[buffer(0)]]) {
    float d;
    if (u.useWBuffer != 0u) {
        d = clamp((4096.0f * max(in.clipW, 0.0f)) / 16777215.0f, 0.0f, 1.0f);
    } else {
        d = clamp((floor(clamp(in.position.z, 0.0f, 1.0f) * 4194303.0f) * 4.0f) / 16777215.0f, 0.0f, 1.0f);
    }

    Nds3DFragOut out;
    out.color = float4(0.0f);
    out.polyInfo = float4(0.0f);
    out.depthOut = d;
    return out;
}

fragment Nds3DFragOutZBuf nds3d_shadow_stencil_fragment_zbuf() {
    Nds3DFragOutZBuf out;
    out.color = float4(0.0f);
    out.polyInfo = float4(0.0f);
    return out;
}

// ============================================================================
// ClearImage Fullscreen Pass (writes rear-plane RGBA + Depth + PolyInfo)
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
    texture2d<float, access::sample> clearColorTex [[texture(0)]],
    texture2d<float, access::sample> clearDepthTex [[texture(1)]],
    texture2d<float, access::sample> clearFogTex   [[texture(2)]],
    constant Nds3DFrameUniforms& u [[buffer(0)]]) {
    constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);
    Nds3DFragOut out;
    out.color = clearColorTex.sample(sNear, in.uv);
    out.depthOut = clamp(clearDepthTex.sample(sNear, in.uv).r, 0.0f, 1.0f);
    const float fogBit = clearFogTex.sample(sNear, in.uv).r;
    out.polyInfo = float4(float(u.clearPolyID) / 63.0f, 0.0f, fogBit > 0.5f ? 1.0f : 0.0f, 1.0f);
    return out;
}

// ============================================================================
// Post-3D Compute Pass: Edge Marking + Distance Fog + Optional RGBA5551 Copy
// (Runs directly on Apple Silicon TBDR output before DeSmuME 2D composition)
// ============================================================================

kernel void nds3d_post_edgemark_fog(
    texture2d<float, access::read>  inColor    [[texture(0)]],
    texture2d<float, access::read>  inPolyInfo [[texture(1)]],
    texture2d<float, access::read>  inDepth    [[texture(2)]],
    device uchar4*                  outColor8888 [[buffer(0)]],
    device ushort*                  outColor5551 [[buffer(1)]],
    constant Nds3DFrameUniforms&    u            [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= u.fbWidth || gid.y >= u.fbHeight) return;

    float4 col = inColor.read(gid);
    const bool needAux = (u.enableEdgeMark != 0u) || (u.enableFog != 0u);
    const float4 info0 = needAux ? inPolyInfo.read(gid) : float4(0.0f);
    const float d0 = needAux ? inDepth.read(gid).r : 0.0f;

    // 1. Hardware Edge Marking (Nintendo DS 4-neighbor PolyID & depth check)
    if (u.enableEdgeMark != 0u && info0.g < 0.5f) {
        const uint id0 = uint(info0.r * 63.0f + 0.5f);
        const bool clearEdge = (id0 != u.clearPolyID) && (d0 < u.clearDepth);

        bool mark = false;
        uint markId = id0;

        constexpr int2 kOffsets[4] = { int2(1, 0), int2(0, 1), int2(-1, 0), int2(0, -1) };
        for (int k = 0; k < 4 && !mark; ++k) {
            const int nx = int(gid.x) + kOffsets[k].x;
            const int ny = int(gid.y) + kOffsets[k].y;
            if (nx < 0 || ny < 0 || nx >= int(u.fbWidth) || ny >= int(u.fbHeight)) {
                if (clearEdge) {
                    mark = true;
                    markId = id0;
                }
                continue;
            }
            const float4 ni = inPolyInfo.read(uint2(nx, ny));
            if (ni.g >= 0.5f) continue; // wireframe neighbor
            const uint nid = uint(ni.r * 63.0f + 0.5f);
            const float nd = inDepth.read(uint2(nx, ny)).r;
            if (id0 != nid && d0 >= nd) {
                mark = true;
                markId = nid;
            }
        }

        if (mark) {
            const float4 ec = u.edgeColor[(markId >> 3u) & 7u];
            col.rgb = mix(col.rgb, ec.rgb, 0.5f);
        }
    }

    // 2. Hardware Distance Fog
    if (u.enableFog != 0u && info0.b > 0.5f) {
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
        fogWeight = clamp(fogWeight, 0.0f, 1.0f);
        if (u.enableFogAlphaOnly != 0u) {
            col.a = mix(col.a, u.fogColor.a, fogWeight);
        } else {
            col = mix(col, u.fogColor, fogWeight);
        }
    }

    // Write directly to shared UMA FragmentColor buffer (RGBA8888: r, g, b, a)
    const uint idx = gid.y * u.fbWidth + gid.x;
    const uint4 q = uint4(clamp(col, 0.0f, 1.0f) * 255.0f + 0.5f);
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
    texture2d<float, access::read>  inColor    [[texture(0)]],
    texture2d<float, access::read>  inPolyInfo [[texture(1)]],
    texture2d<float, access::read>  inDepth    [[texture(2)]],
    texture2d<half,  access::write> outColor   [[texture(3)]],
    constant Nds3DFrameUniforms&    u          [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= u.fbWidth || gid.y >= u.fbHeight) return;

    float4 col = inColor.read(gid);
    const bool needAux = (u.enableEdgeMark != 0u) || (u.enableFog != 0u);
    const float4 info0 = needAux ? inPolyInfo.read(gid) : float4(0.0f);
    const float d0 = needAux ? inDepth.read(gid).r : 0.0f;

    if (u.enableEdgeMark != 0u && info0.g < 0.5f) {
        const uint id0 = uint(info0.r * 63.0f + 0.5f);
        const bool clearEdge = (id0 != u.clearPolyID) && (d0 < u.clearDepth);

        bool mark = false;
        uint markId = id0;

        constexpr int2 kOffsets[4] = { int2(1, 0), int2(0, 1), int2(-1, 0), int2(0, -1) };
        for (int k = 0; k < 4 && !mark; ++k) {
            const int nx = int(gid.x) + kOffsets[k].x;
            const int ny = int(gid.y) + kOffsets[k].y;
            if (nx < 0 || ny < 0 || nx >= int(u.fbWidth) || ny >= int(u.fbHeight)) {
                if (clearEdge) {
                    mark = true;
                    markId = id0;
                }
                continue;
            }
            const float4 ni = inPolyInfo.read(uint2(nx, ny));
            if (ni.g >= 0.5f) continue;
            const uint nid = uint(ni.r * 63.0f + 0.5f);
            const float nd = inDepth.read(uint2(nx, ny)).r;
            if (id0 != nid && d0 >= nd) {
                mark = true;
                markId = nid;
            }
        }

        if (mark) {
            const float4 ec = u.edgeColor[(markId >> 3u) & 7u];
            col.rgb = mix(col.rgb, ec.rgb, 0.5f);
        }
    }

    if (u.enableFog != 0u && info0.b > 0.5f) {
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
        fogWeight = clamp(fogWeight, 0.0f, 1.0f);
        if (u.enableFogAlphaOnly != 0u) {
            col.a = mix(col.a, u.fogColor.a, fogWeight);
        } else {
            col = mix(col, u.fogColor, fogWeight);
        }
    }

    outColor.write(half4(clamp(col, 0.0f, 1.0f)), gid);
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
