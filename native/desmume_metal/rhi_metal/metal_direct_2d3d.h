// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Pure-C++ shared state for GPU-Direct 2D+3D Composition and GPU-Direct DISPCAPCNT -> VRAM
// dual-screen 3D rendering in DesmumeMetalCore.
// Eliminates the 2560x1920 (~19.66-150 MiB/frame) GPU -> CPU -> VRAM -> CPU -> GPU round-trip:
// GPUEngineA and GPUEngineB render 2D layers strictly at native 256x192 (under/over 3D/VRAM)
// while Apple Metal 4 composites the compressed private 10x 3D and VRAM capture targets on GPU.

#ifndef DESMUME_METAL_DIRECT_2D3D_H
#define DESMUME_METAL_DIRECT_2D3D_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Exact 8-byte per-scanline 3D/VRAM + MasterBrightness descriptor (matches MSL NdsDirectLine3D).
typedef struct RbMetalDirectLine3D {
    int16_t  hofs;          // DS native horizontal 3D scroll (0..511)
    uint8_t  evy;           // BG brightness effect EVY (0..16)
    uint8_t  flags;         // bit 0: has3D/VRAM, bit 1: brightUp, bit 2: brightDown,
                            // bit 3: masterBrightUp, bit 4: masterBrightDown,
                            // bit 5: no3DAlphaBlend (VRAM BG replaces under when alpha != 0)
    uint8_t  masterFactor;  // Clamped MasterBrightness intensity (0..16)
    uint8_t  pad0;
    uint8_t  pad1;
    uint8_t  pad2;
} RbMetalDirectLine3D;

enum {
    RB_METAL_DIRECT_LINE_HAS_3D        = 1u << 0,
    RB_METAL_DIRECT_LINE_BRIGHT_UP     = 1u << 1,
    RB_METAL_DIRECT_LINE_BRIGHT_DOWN   = 1u << 2,
    RB_METAL_DIRECT_LINE_MASTER_UP     = 1u << 3,
    RB_METAL_DIRECT_LINE_MASTER_DOWN   = 1u << 4,
    RB_METAL_DIRECT_LINE_NO_3D_BLEND   = 1u << 5,
    RB_METAL_DIRECT_LINE_IGNORE_ALPHA  = 1u << 6,

    // Bits packed into underRgba[y][x] alpha byte (bits 24..31):
    RB_METAL_DIRECT_UNDER_DST_BLEND    = 1u << 0,
    RB_METAL_DIRECT_UNDER_WIN_PASS     = 1u << 1,
    RB_METAL_DIRECT_UNDER_WIN_EFF      = 1u << 2,
};

typedef struct RbMetalDirectPlane {
    uint8_t  eligible;          // Engine is eligible for GPU-direct high-res composition this frame
    uint8_t  used;              // At least 1 scanline captured a GPU-direct 3D or VRAM layer
    uint8_t  aborted;           // Mid-frame fallback to CPU occurred
    int8_t   sourceBlock;       // -1 = live 3D render target, 0..3 = GPU VRAM capture bank A..D
    uint8_t  targetDisplayID;   // 0=NDSDisplayID_Main (Top), 1=NDSDisplayID_Touch (Bottom)
    uint8_t  isVramDisplayMode; // 1 = EngineA GPUDisplayMode_VRAM (whole screen = vramTex[sourceBlock])
    uint8_t  pad0;
    uint8_t  pad1;

    // Native 256x192 2D planes (192 KiB each = 384 KiB total, L2-cache resident)
    uint32_t underRgba[192][256];
    uint32_t overRgba[192][256];
    RbMetalDirectLine3D line[192];
} RbMetalDirectPlane;

typedef struct RbMetalDirect2D3DState {
    uint8_t  enabled;            // Set by DesmumeMetalCore when GPU3D_METAL & scale >= 2
    uint8_t  rendererReady;      // Set by MetalRender3D once a valid 3D texture exists
    uint8_t  fallbackCooldown;   // Stay on CPU for N frames after a mid-frame abort
    uint8_t  captureActive;      // Current frame runs GPU-Direct DISPCAPCNT -> vramCaptureTex_[captureWriteBlock]
    uint8_t  captureSrcMode;     // 0 = SrcA only, 1 = SrcB (VRAM) only, 2 = SrcA + SrcB (VRAM blend)
    uint8_t  captureSrc3DOnly;   // 0 = Display (engine[0] 2D+3D), 1 = 3D only (raw tex3D preserving alpha)
    uint8_t  captureWriteBlock;  // 0..3 (VRAM bank A..D)
    uint8_t  captureReadBlock;   // 0..3 (DISPCNT.VRAM_Block for SrcB)
    uint8_t  captureReadIsGpu;   // 1 = SrcB reads vramCaptureTex_[captureReadBlock], 0 = native 16-bit LCDC VRAM
    uint8_t  captureReadIsBlank; // 1 = SrcB bank purpose != LCDC (blank 0x0000)
    uint8_t  captureEva;         // Clamped DISPCAPCNT.EVA (0..16)
    uint8_t  captureEvb;         // Clamped DISPCAPCNT.EVB (0..16)

    uint8_t  vramGpuValid[4];   // 1 = MetalPresenter holds valid high-res vramCaptureTex_[b]
    uint8_t  vramNativeDirty[4];// 1 = MetalPresenter has pending 256x192 5551 native copy for MMU.ARM9_LCD
    uint32_t vramGpuGen[4];     // Monotonic generation counter per VRAM bank

    uint64_t directFrames;      // Telemetry: frames composed directly on GPU
    uint64_t fallbackFrames;    // Telemetry: high-res frames that used CPU composition fallback

    // 0 = GPUEngineA (Main), 1 = GPUEngineB (Sub)
    RbMetalDirectPlane engine[2];
} RbMetalDirect2D3DState;

// Defined in GPU.cpp (part of libdesmume_core.a).
extern RbMetalDirect2D3DState gRbMetalDirect2D3D;

// Registered by MetalRender3D to materialize outColor8888Buf_ on demand whenever
// CPU fallback (non-direct DISPCAPCNT, savestate, mid-frame abort) reads 3D on CPU.
extern void (*gRbMetalEnsureCpuReadbackFn)(void);

// Registered by DesmumeMetalCore to synchronize a GPU-captured VRAM bank's 256x192 5551
// native copy into MMU.ARM9_LCD (_VRAMNativeBlockPtr) and _VRAMNativeBlockCaptureCopyPtr.
// Returns non-zero if the copy completed (always 1 when blocking != 0 and bank had a pending copy).
extern int (*gRbMetalSyncVramBankNativeFn)(int blockID, int blocking,
                                           void* dstNative16, void* dstCaptureCopy16);

#ifdef __cplusplus
}
#endif

#endif // DESMUME_METAL_DIRECT_2D3D_H
