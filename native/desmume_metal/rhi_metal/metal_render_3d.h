// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Native Apple Metal 4 Hardware 3D Renderer subclassing DeSmuME's Render3D
// (RENDERID_METAL = 2000) with Metal 3 fallback on iOS 18..25.

#ifndef DESMUME_METAL_RENDER_3D_H
#define DESMUME_METAL_RENDER_3D_H

#include "rhi_metal/mtl4_context.h"

#ifndef OBJ_C
#define OBJ_C
#endif
#include "render3D.h"
#undef BOOL

namespace DesmumeMetal {

struct Metal3DSettings {
    bool textureSmoothing = false;
    bool edgeMarking = true;
    bool fogEnabled = true;
    uint32_t textureScaling = 1;
};

// Registers runtime/library handles used by gpu3DMetal (called by DesmumeMetalCore before NDS_Init)
void SetMetal3DRuntime(MetalRuntime* runtime, id<MTLLibrary> library, id<MTLBinaryArchive> archive);
void ApplyMetal3DSettings(const Metal3DSettings& settings);
uint32_t GetMetal3DLastPolyCount();
void NotifyMetal3DMemoryPressure();

// Exposes the latest private GPU 3D render target for GPU-Direct 2D+3D composition.
struct Metal3DDirectOutput {
    id<MTLTexture> colorTex = nil;
    uint32_t width = 0;
    uint32_t height = 0;
    int32_t slot = -1;
    uint64_t readyEventVal = 0;
};
Metal3DDirectOutput GetMetal3DDirectOutput();

// Temporary targeted diagnostic counters (to be removed after IPA measurement)
struct Metal3DDiagSnapshot {
    uint64_t beginNs = 0;
    uint64_t geomNs = 0;
    uint64_t endNs = 0;
    uint64_t texReloads = 0;
};
Metal3DDiagSnapshot GetMetal3DDiagSnapshot();

} // namespace DesmumeMetal

extern GPU3DInterface gpu3DMetal;

#endif // DESMUME_METAL_RENDER_3D_H
