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

enum Metal3DGameProfile : uint32_t {
    METAL3D_GAME_PROFILE_DEFAULT = 0,
    METAL3D_GAME_PROFILE_SUIKODEN_TIERKREIS = 1,
    METAL3D_GAME_PROFILE_DQM_JOKER = 2,
    METAL3D_GAME_PROFILE_ZELDA_DS = 3,
    METAL3D_GAME_PROFILE_POKEMON_DS = 4,
    METAL3D_GAME_PROFILE_RAYMAN_DS = 5,
};

struct Metal3DSettings {
    bool textureSmoothing = false;
    bool edgeMarking = true;
    bool fogEnabled = true;
    uint32_t textureScaling = 1;
    uint32_t textureFilterMode = 0; // 0=Auto, 1=reDS Remaster, 2=Anime4K HD, 3=Native
    uint32_t msaaSamples = 1;
    uint32_t shadowMode = 0; // 0=DS Native, 1=Subtle GTAO + Soft Shadows, 2=Rich Soft Shadows
    uint32_t smaaPreset = 0; // 0=Off, 1=Medium SMAA 1x, 2=High SMAA 1x
    uint32_t visualTheme = 3; // Resolved game-type theme: 1=Racing, 2=Cozy, 3=Adventure, 4=RPG, 5=2D/Hybrid
    uint32_t gameProfile = METAL3D_GAME_PROFILE_DEFAULT;
    bool hasExplicitLighting = false;
    uint32_t aoMode = 0;       // 0=Off, 1=SSAO, 2=MXAO
    float aoDistance = 1.2f;   // 0.4..3.0
    bool smoothedModels = true;
    bool billboardModels = false;
    bool sunShadows = true;
    bool rimLight = true;
};

// Registers runtime/library handles used by gpu3DMetal (called by DesmumeMetalCore before NDS_Init)
void SetMetal3DRuntime(MetalRuntime* runtime, id<MTLLibrary> library, id<MTLBinaryArchive> archive);
void ApplyMetal3DSettings(const Metal3DSettings& settings);
uint32_t GetMetal3DLastPolyCount();
void NotifyMetal3DMemoryPressure();
void WarmupMetal3DEnhancedPipelines();
void SetMetal3DFusedPostEnhanceAllowed(bool allowed);
void SetMetal3DPlayerPadInput(int8_t dirX, int8_t dirY);

// Temporary Seg 44 attribution snapshot (to be reverted after measuring next physical IPA).
struct Metal3DDiagSnapshot {
    uint64_t frames = 0;
    uint64_t sumVerts = 0;
    uint64_t sumNoDiscVerts = 0;
    uint64_t sumBatches = 0;
    uint64_t texReloads = 0;
    uint64_t xbrzJobs = 0;
    uint64_t kuwJobs = 0;
    uint64_t a4kJobs = 0;
    uint64_t mipJobs = 0;
    uint64_t texEvicts = 0;
    uint64_t lastScaledTexBytes = 0;
    uint32_t lastTexScale = 1;
    uint32_t lastTexFilter = 0;
    uint32_t lastUseEnh = 0;
    uint32_t lastUse1Mrt = 0;
    uint32_t lastShadowMode = 0;
    uint32_t lastAaPreset = 0;
    uint32_t lastFusedEnhance = 0;
    uint32_t lastShadowCatcherDiag = 0;
    uint32_t lastShadowCatcherDiag2 = 0;
    uint32_t lastSuperResMode = 0; // 0=Off, 1=MetalFX Spatial, 2=MetalFX Temporal
    uint32_t lastRenderW = 0;
    uint32_t lastRenderH = 0;
};
Metal3DDiagSnapshot GetMetal3DDiagSnapshot();

// Exposes the latest private GPU 3D render target for GPU-Direct 2D+3D composition.
struct Metal3DDirectOutput {
    id<MTLTexture> colorTex = nil;
    id<MTLTexture> depthTex = nil;
    id<MTLTexture> shadowTex = nil;
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t shWidth = 0;
    uint32_t shHeight = 0;
    uint32_t useWBuffer = 0;
    uint32_t shadowMode = 0;
    uint32_t aaPreset = 0;
    float clearDepth = 1.0f;
    int32_t slot = -1;
    uint64_t readyEventVal = 0;
    bool fusedEnhance = false;
    bool superResActive = false;
};
Metal3DDirectOutput GetMetal3DDirectOutput();

} // namespace DesmumeMetal

extern GPU3DInterface gpu3DMetal;

#endif // DESMUME_METAL_RENDER_3D_H
