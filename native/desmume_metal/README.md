# DesmumeMetalCore — Native Apple Metal 4 Nintendo DS Engine

Standalone native Apple Metal 4 Nintendo DS engine (`DesmumeMetalCore.framework`) for RewindBox iOS, with automatic Metal 3 fallback on iOS 18–25 and zero OpenGL, Vulkan, MoltenVK, or Libretro runtime dependencies.

## Architecture

- **Upstream core**: Pinned `libretro/desmume` (`95b4d798731caa809125b6c3c11d17cc332ff6ef`) + AArch64 JIT from `TASEmulators/desmume` (`b549f71b83287f265b6d74b9e77ef5d98a617190`) + RewindBox validated patches (`native/desmume/arm64-jit-abi.patch`), compiled directly as a static library without `libretro.cpp`.
- **Single C ABI**: Exposes only `_NeoDesmumeMetal_GetAPI` (`packages/desmume_metal_internal_bridge/ios/Classes/DesmumeMetalCoreABI.h`, MIT).
- **Metal 4 Runtime (`rhi_metal/mtl4_context.h`)**: Native `MTL4CommandQueue`, `MTL4CommandAllocator`, `MTL4CommandBuffer`, `MTL4ArgumentTable`, `MTLResidencySet`, `MTL4Compiler`, and `MTLSharedEvent` timeline pacing on iOS 26+ (`MTLGPUFamilyMetal4`), with automatic fallback to Metal 3 on iOS 18–25.
- **Native Metal 4 3D Hardware Renderer (`rhi_metal/metal_render_3d.mm`, `shaders/nds_3d.metal`)**:
  - Subclasses DeSmuME `Render3D` (`RENDERID_METAL = 2000`) at 1×–10× internal resolution (`256×192` up to `2560×1920`).
  - Hardware Z-buffer and W-buffer depth calculation, Modulate/Decal/Toon/Highlight/Shadow polygon modes, alpha test & translucent blending, rear-plane ClearImage, Edge Marking, Distance Fog, and zero-copy UMA readback into DeSmuME's 2D engine (`GPUEngineA`) for pixel-exact 2D/3D priority and `DISPCAPCNT` Display Capture.
  - Retains DeSmuME `SoftRasterizerRenderer` as selectable Software Reference mode for A/B fidelity verification.
- **Dual-Screen Presentation, MetalFX Spatial & Metal Frame Interpolation (`presentation/mtl_presentation.mm`, `shaders/nds_presentation.metal`)**:
  - All 6 DS layouts (Auto, Stacked, Side-by-Side, Large Top, Top Only, Bottom Only) + Swap + Screen Gap + pixel-accurate touch coordinate mapping.
  - Post-filters (Nearest, Bilinear, DS LCD Grid, Contrast Adaptive Sharpening) + Color Grading.
  - Genuine **MetalFX Spatial Upscaling** (`MTL4FXSpatialScaler` on Metal 4 / `MTLFXSpatialScaler` on Metal 3).
  - Genuine **Metal Frame Interpolation** (`MTL4FXFrameInterpolator` on Metal 4 / `MTLFXFrameInterpolator` on Metal 3, iOS 26+) with hierarchical 1/4-res optical-flow block matching, scene-cut detection, thermal/Low-Power-Mode guards, and ProMotion 120 Hz pacing.
- **Audio (`audio/core_audio_sink.mm`)**: Lock-free 44.1 kHz stereo S16 CoreAudio RemoteIO SPSC ring buffer.
- **Shared Canonical Saves & Libretro Backup**: Reuses `Documents/Libretro/Saves`, `Documents/Libretro/States/DeSmuME`, and `Documents/Libretro/System` so players can switch freely between the Metal 4 Native engine (default) and DeSmuME Libretro (backup) in Settings without losing saves or BIOS files.
