// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Pure-C++ shared state for GPU-Direct 2D+3D Composition in DesmumeMetalCore.
// Eliminates the 2560x1920 (~19.66 MiB/frame) GPU -> CPU -> CPU -> GPU round-trip:
// GPUEngineA renders 2D layers strictly at native 256x192 (under/over 3D) while
// Apple Metal 4 composites the compressed private 10x 3D render target directly on GPU.

#ifndef DESMUME_METAL_DIRECT_2D3D_H
#define DESMUME_METAL_DIRECT_2D3D_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Exact 8-byte per-scanline 3D + MasterBrightness descriptor (matches MSL NdsDirectLine3D).
typedef struct RbMetalDirectLine3D {
    int16_t  hofs;          // DS native horizontal 3D scroll (0..511)
    uint8_t  evy;           // BG0 color-effect EVY (0..16)
    uint8_t  flags;         // bit 0: has3D, bit 1: brightUp, bit 2: brightDown,
                            // bit 3: masterBrightUp, bit 4: masterBrightDown
    uint8_t  masterFactor;  // Clamped MasterBrightness intensity (0..16)
    uint8_t  pad0;
    uint8_t  pad1;
    uint8_t  pad2;
} RbMetalDirectLine3D;

enum {
    RB_METAL_DIRECT_LINE_HAS_3D      = 1u << 0,
    RB_METAL_DIRECT_LINE_BRIGHT_UP   = 1u << 1,
    RB_METAL_DIRECT_LINE_BRIGHT_DOWN = 1u << 2,
    RB_METAL_DIRECT_LINE_MASTER_UP   = 1u << 3,
    RB_METAL_DIRECT_LINE_MASTER_DOWN = 1u << 4,

    // Bits packed into underRgba[y][x] alpha byte (bits 24..31):
    RB_METAL_DIRECT_UNDER_DST_BLEND  = 1u << 0,
    RB_METAL_DIRECT_UNDER_WIN_PASS   = 1u << 1,
    RB_METAL_DIRECT_UNDER_WIN_EFF    = 1u << 2,
};

typedef struct RbMetalDirect2D3DState {
    uint8_t  enabled;           // Set by DesmumeMetalCore when GPU3D_METAL & scale >= 2
    uint8_t  rendererReady;     // Set by MetalRender3D once a valid 3D texture exists
    uint8_t  frameEligible;     // Current frame is eligible for GPU-direct 2D+3D
    uint8_t  frameUsed3D;       // At least 1 scanline captured 3D for GPU composition
    uint8_t  frameAborted;      // Mid-frame fallback to CPU occurred
    uint8_t  targetDisplayID;   // 0=NDSDisplayID_Main (Top), 1=NDSDisplayID_Touch (Bottom)
    uint8_t  fallbackCooldown;  // Stay on CPU for N frames after a mid-frame abort
    uint8_t  pad0;

    uint64_t directFrames;      // Telemetry: frames composed directly on GPU
    uint64_t fallbackFrames;    // Telemetry: 3D frames that used CPU composition fallback

    // Native 256x192 2D planes (192 KiB each = 384 KiB total, L2-cache resident)
    uint32_t underRgba[192][256];
    uint32_t overRgba[192][256];
    RbMetalDirectLine3D line3D[192];
} RbMetalDirect2D3DState;

// Defined in GPU.cpp (part of libdesmume_core.a).
extern RbMetalDirect2D3DState gRbMetalDirect2D3D;

// Registered by MetalRender3D to materialize outColor8888Buf_ on demand whenever
// CPU fallback (DISPCAPCNT, custom VRAM, savestate, mid-frame abort) reads 3D on CPU.
extern void (*gRbMetalEnsureCpuReadbackFn)(void);

#ifdef __cplusplus
}
#endif

#endif // DESMUME_METAL_DIRECT_2D3D_H
