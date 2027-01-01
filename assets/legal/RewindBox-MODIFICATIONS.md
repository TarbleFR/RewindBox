# Modifications made by RewindBox to the engines it ships

RewindBox is an independent iOS and iPadOS fork of NeoStation, maintained by
TarbleFR. This notice records source changes made by RewindBox since August
2026, including changes to embed an upstream project in the app. A technical
integration or version update can keep the original emulator name. The **+**
suffix in the project overview identifies the enhanced editions.

Each project retains its own licence and authors. See THIRD_PARTY_NOTICES.md
and the individual engine folders for their notices. The source and patches
are in https://github.com/TarbleFR/RewindBox. See docs/SOURCE_CODE_ACCESS.md
and docs/ENGINE_CORRESPONDING_SOURCES.md for the source records.

| Engine (licence) | Upstream and revision the changes apply to | RewindBox's changes (repository paths) |
| --- | --- | --- |
| Dolphin / DolphiniOS (GPL-2.0-or-later) | https://github.com/OatmealDome/dolphin-ios at `7cac54161659421ed95c2cd1c0b0746539a4cd38`, upstream Dolphin at `0678b22da67efe193456c79b27a3922a826d7047`, and Provenance-Emu/iCube CIR + PsNeon (https://github.com/Provenance-Emu/iCube at `13cb37e214e45c55b57bff1a7c40be30e5218716`) | Embedding as DolphinCore.framework, Metal 4 modernization, CIR JIT-less fallback and host integration: `build-utils/patch_dolphin_internal_core_v2.py`, `build-utils/patch_dolphin_build267_account.py`, `packages/dolphin_internal_bridge/core/iCube*.inc`, `packages/dolphin_internal_bridge` |
| RPCS3 (GPL-2.0) | XITRIX/rpcs3 at `22f1152783cef1f7e04af7b1c895173e28fd5b03` | iOS JIT, memory, Metal/Vulkan presentation and embedding in libRPCS3Core: `build-utils/rpcs3/*.patch`, `build-utils/rpcs3/canonical-source.json` (also an LLVM AArch64 GHC patch, `llvm_aarch64_ghc_patch` there), `packages/rpcs3_internal_bridge` |
| ARMSX2 (GPL-3.0) | https://github.com/ARMSX2/ARMSX2.git at `962e9eb242d2135ebd21faa61737987c9fe76dcb` (iOSv2.7.0) | Embedding in ARMSX2Core.framework: `build-utils/armsx2/neostation-core.patch`, `packages/armsx2_internal_bridge` |
| MeloNX (MIT notice and GPL-3.0 declarations, see Legal/MeloNX) | https://starforgejo.dev/projects/MeloNX.git at `13700519f3abc4e6d7ed8a065b118b2cc59bcd67` | Embedding in MeloNXCore.framework, iOS GPU, audio and memory adaptations: `build-utils/melonx/` (the `adapt_*.py` source adapters and build scripts), `packages/melonx_internal_bridge`; the standalone MoltenVK patch is in Legal/MeloNX/StandaloneMoltenVK |
| XeniOS (BSD-3-Clause) | https://github.com/xenios-jp/XeniOS.git at `a743863e5a1d0c773e113d7ac262d81ee1bea1a2` | Embedding in XeniaCore.framework: `build-utils/xenia/rewindbox-core.patch` and the facade `packages/xenia_internal_bridge/core` |
| Hinoki (GPL-2.0-or-later) | https://github.com/oledz-i/Hinoki.git v3.0.0 at `32abb43ec5cc14ab96c86dc8c7739b09b8ac4fbd` | Embedding PS Vita core only (native Metal + Vulkan/MoltenVK fallback, Tsubomi/Hinoki iOS 26 JIT pool) in HinokiCore.framework: `build-utils/hinoki/rewindbox-core.patch`, `build-utils/hinoki`, `packages/hinoki_internal_bridge`, `packages/hinoki_jit_helper` |
| S2Arm (Apache-2.0) | S2Arm at `6b6a571553f7a687af46e03e2cdbf8ef4d77f335` | iOS embedding patches `build-utils/s2arm/engine/patches/*.patch` (and the preparation library's series, docs/s2arm-legal-notices.md), `packages/s2arm_engine_bridge`; RewindBox's notice is Legal/S2Arm/RewindBox-S2Arm-NOTICE.txt |
| StikJIT (MPL-2.0 for its own files) | https://github.com/StikDebug/StikJIT.git 1.9.0 at `32287268fa5824f9edce4cb359f5833ce0cf7b00` | Full-width JIT address transport and compatibility changes: `build-utils/patch_stikjit_rpcs3.py`, `build-utils/patch_stikjit_compat.py` |
| Nestopia (libretro, GPL-2.0-or-later) | https://github.com/libretro/nestopia at `135dfa6dfda5e7603d61e751b9ddd0cc42546bc3` | `native/nestopia` |
| PPSSPP (libretro, GPL-2.0-or-later) | https://github.com/hrydgard/ppsspp at `facf1f401c5fe1cf56c66463352c80ec1f2f7419` (v2.0.2) | Version 2.0.2 integration and JIT interface in `native/ppsspp` |
| Mupen64Plus-Next (libretro, GPL-2.0-or-later) | https://github.com/libretro/mupen64plus-libretro-nx at `8623e490a8773fcb6c10f424cebbdb0ac44e88ea` | `native/mupen64plus-next` |
| Azahar Metal (standalone iOS Metal, GPL-3.0-or-later) | https://github.com/azahar-emu/azahar 2127.0-rc5 at `6f293a24daa292bd02b4ffee1a2adb5435e1ae00` | Standalone native Apple Metal renderer, CoreAudio sink, build recipe and bridge: `native/azahar_metal`, `build-utils/azahar_metal`, `packages/azahar_metal_internal_bridge` |
| Beetle Metal (standalone iOS Metal, GPL-3.0-or-later) | https://github.com/libretro/beetle-psx-libretro at `10e4b0c6ceae20daa65ddf436a4445dddd0982d2` | Standalone native Apple Metal 4 PlayStation renderer (Metal 3 fallback on iOS 18–25), Lot 30 Lightrec JIT/CPU/GTE/SPU optimizations, SMAA/FSR1/CAS/HDR/MetalFX presentation, CoreAudio sink, Upscale Studio and bridge: `native/beetle_metal`, `build-utils/beetle_metal`, `packages/beetle_metal_internal_bridge` |
| DeSmuME Metal 4 (standalone iOS Metal, GPL-3.0-or-later) | https://github.com/libretro/desmume at `95b4d798731caa809125b6c3c11d17cc332ff6ef` with AArch64 JIT from https://github.com/TASEmulators/desmume at `b549f71b83287f265b6d74b9e77ef5d98a617190` | Standalone native Apple Metal 4 Nintendo DS 3D renderer (Metal 3 fallback on iOS 18–25), AArch64 64 MiB W^X JIT / Cached Interpreter, MetalFX Spatial upscaling, MetalFX Frame Interpolation (iOS 26+), CoreAudio sink, build recipe and bridge: `native/desmume_metal`, `build-utils/desmume_metal`, `packages/desmume_metal_internal_bridge` |
| Mupen64Plus Metal 4 (standalone iOS Metal, GPL-2.0-or-later) | https://github.com/libretro/mupen64plus-libretro-nx at `8623e490a8773fcb6c10f424cebbdb0ac44e88ea` | Standalone native Apple Metal 4 Nintendo 64 GLideN64 RHI backend (Metal 3 fallback on iOS 18–25), AArch64 32 MiB W^X JIT / Cached Interpreter (`native/mupen64plus-next/arm64-jit-abi.patch`), MetalFX Spatial upscaling, MetalFX Frame Interpolation (iOS 26+), CoreAudio sink, build recipe and bridge: `native/mupen_metal`, `build-utils/mupen_metal`, `packages/mupen_metal_internal_bridge` |
| DeSmuME (Libretro, GPL-3.0 with JIT) | https://github.com/libretro/desmume at `95b4d798731caa809125b6c3c11d17cc332ff6ef` with the AArch64 JIT from https://github.com/TASEmulators/desmume at `b549f71b83287f265b6d74b9e77ef5d98a617190` | AArch64 JIT integration in `native/desmume/arm64-jit-abi.patch` |
| Azahar (Libretro, GPL-3.0-or-later) | https://github.com/azahar-emu/azahar 2127.0-rc5 at `6f293a24daa292bd02b4ffee1a2adb5435e1ae00` | JIT interface in `native/azahar/rewindbox-jit.patch` |
| Beetle PSX / Beetle PSX HW (Libretro, GPL-3.0 with GNU Lightning) | https://github.com/libretro/beetle-psx-libretro at `10e4b0c6ceae20daa65ddf436a4445dddd0982d2` | Lightrec integration in `native/beetle-psx/lightrec-jit-abi.patch` |

See the individual source files for their copyright and change notices.
The build record identifies the components used for each release.
