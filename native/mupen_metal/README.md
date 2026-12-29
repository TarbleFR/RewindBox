# MupenMetalCore — Standalone Native Apple Metal 4 Nintendo 64 Engine

Standalone Apple Metal 4 Nintendo 64 emulation framework (`MupenMetalCore.framework`) for RewindBox on iOS 18+ (with native Metal 4 command queues, command allocators, argument tables, compiler, residency sets, shared events, MetalFX Spatial Upscaling, and MetalFX Frame Interpolation on iOS 26+, and automatic Metal 3 fallback on iOS 18–25).

## Architecture

- **CPU & Console Core:** Pinned `mupen64plus-core` from `libretro/mupen64plus-libretro-nx@8623e490a8773fcb6c10f424cebbdb0ac44e88ea` with RewindBox's verified AArch64 `new_dynarec` 32 MiB W^X dual-mapped JIT (`native/mupen64plus-next/arm64-jit-abi.patch`) and automatic `cached_interpreter` / `pure_interpreter` fallback.
- **RSP:** Built-in `mupen64plus-rsp-hle` (default) and `mupen64plus-rsp-cxd4` (LLE).
- **RDP / Video:** GLideN64 wired directly to a 100% native Apple Metal 4 / Metal 3 `graphics::ContextImpl` (`rhi_metal/metal_ContextImpl.mm`, `rhi_metal/metal_CombinerProgram.mm`, `rhi_metal/metal_SpecialShaders.mm`, `rhi_metal/metal_DisplayWindow.mm`) with direct GLideN64 Combiner AST → Metal Shading Language (MSL) compilation, TBDR lazy render-pass batching, bump-allocated uniform/vertex ring buffers, hardware `MTLBinaryArchive` PSO caching, and UMA `ColorBufferReader`.
- **Zero Forbidden Runtimes:** No OpenGL ES, no `glsm`, no Vulkan, no MoltenVK, no Libretro runtime, and no `mprotect`/`vm_protect`/`mach_vm_protect` inside `MupenMetalCore.framework`.
- **Audio:** Apple `AudioConverter` int16 resampling into a lock-free SPSC RemoteIO CoreAudio sink (`audio/core_audio_sink.mm`).
- **Presentation:** Triple-buffered `CAMetalLayer`, ProMotion 60/120 Hz pacing, MetalFX Spatial, MetalFX Frame Interpolation (iOS 26+), post-processing filters (CAS, CRT, FXAA, Anime4K, color grading), AirPlay external display mirror, and RGBA capture (`presentation/mtl_presentation.mm`).
- **Backup Engine Coexistence:** The existing Libretro `mupen64plus_next` core remains installed and selectable in Nintendo 64 settings as backup, sharing canonical `.srm` saves, savestates, and skins.

## License

`MupenMetalCore.framework` is licensed under **GPL-2.0-or-later** (matching Mupen64Plus and GLideN64).
The C ABI header `MupenMetalCoreABI.h` is MIT-licensed.
