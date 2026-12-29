#!/usr/bin/env bash
# Copyright 2026 RewindBox
# Licensed under GPL-2.0-or-later.
#
# Builds & verifies MupenMetalCore.framework (iOS arm64, Apple Metal 4 + Metal 3 fallback):
#   - Precompiles n64_core.metal + n64_presentation.metal -> default.metallib
#   - Compiles pinned mupen64plus-core (ARM64 32 MiB W^X new_dynarec + cached/pure interpreter)
#     + RSP HLE + RSP CXD4 + GLideN64 + GLideNHQ + minizip + libpng + zlib + md5
#     with ZERO OpenGL ES, ZERO glsm, ZERO Vulkan, ZERO MoltenVK, ZERO Libretro runtime
#   - Compiles native Apple Metal 4 GLideN64 RHI, presentation, CoreAudio sink & C ABI core
#   - Links MupenMetalCore.framework exporting ONLY _NeoMupenMetal_GetAPI
#   - Runs verify_core.py and writes dist/mupen_metal/MupenMetalCore.framework + MupenMetalCore.json

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK_ROOT="${MUPEN_METAL_WORK_DIR:-$REPO_ROOT/build/mupen-metal-work}"
CACHE_DIR="${MUPEN_METAL_CACHE_DIR:-$REPO_ROOT/build/mupen-metal-cache}"
SRC_DIR="$WORK_ROOT/src"
OBJ_DIR="$WORK_ROOT/obj"
BUILD_OUT="$WORK_ROOT/out"
DIST_DIR="$REPO_ROOT/dist/mupen_metal"
JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
SDK_VER="$(xcrun --sdk iphoneos --show-sdk-version)"
MIN_IOS="18.0"

echo "=== MupenMetalCore build (iPhoneOS SDK $SDK_VER, min iOS $MIN_IOS, jobs=$JOBS) ==="

python3 "$REPO_ROOT/build-utils/mupen_metal/prepare_source.py" "$SRC_DIR" "$CACHE_DIR"

rm -rf "$OBJ_DIR" "$BUILD_OUT" "$DIST_DIR"
mkdir -p "$OBJ_DIR" "$BUILD_OUT/MupenMetalCore.framework" "$DIST_DIR"

# 1. Precompile Apple Metal 3.0 shaders -> default.metallib
echo "--- Compiling Metal shaders -> default.metallib ---"
xcrun -sdk iphoneos metal -std=metal3.0 -mios-version-min="$MIN_IOS" -O2 \
  -I "$SRC_DIR/mupen_metal/rhi_metal" \
  -c "$SRC_DIR/mupen_metal/shaders/n64_core.metal" \
  -o "$OBJ_DIR/n64_core.air"

xcrun -sdk iphoneos metal -std=metal3.0 -mios-version-min="$MIN_IOS" -O2 \
  -c "$SRC_DIR/mupen_metal/shaders/n64_presentation.metal" \
  -o "$OBJ_DIR/n64_presentation.air"

xcrun -sdk iphoneos metallib \
  "$OBJ_DIR/n64_core.air" \
  "$OBJ_DIR/n64_presentation.air" \
  -o "$BUILD_OUT/MupenMetalCore.framework/default.metallib"

# Common compiler flags (zero absolute CI runner paths leaked into binary)
COMMON_FLAGS=(
  -isysroot "$SDK"
  -target "arm64-apple-ios${MIN_IOS}"
  -O3
  -fPIC
  -fvisibility=hidden
  -DNDEBUG
  -DIOS
  -DOS_IOS
  -DOS_MAC_OS_X
  -D__LIBRETRO__
  -DUSE_FILE32API
  -DM64P_PLUGIN_API
  -DM64P_CORE_PROTOTYPES
  -DMUPENPLUSAPI
  -D_ENDUSER_RELEASE
  -D__VEC4_OPT
  -DM64P_OSD=0
  -DGLIDEN64
  -DREWINDBOX_METAL_GLIDEN64
  -DREWINDBOX_LIBRETRO_JIT
  -DNEW_DYNAREC=4
  -DDYNAREC
  -DHAVE_LLE
  -DHAVE_NEON
  -D__ARM_NEON__
  -D__NEON_OPT
  -DUSE_SSE2NEON
  -DNO_TRANSLATION
  -DTXFILTER_LIB
  -DZ_HAVE_UNISTD_H
  -ffile-prefix-map="$WORK_ROOT=."
  -fdebug-prefix-map="$WORK_ROOT=."
  -ffile-prefix-map="$REPO_ROOT=."
  -fdebug-prefix-map="$REPO_ROOT=."
  -I"$SRC_DIR/rewindbox"
  -I"$SRC_DIR/mupen_metal"
  -I"$SRC_DIR/mupen_metal/rhi_metal"
  -I"$SRC_DIR/custom"
  -I"$SRC_DIR/custom/mupen64plus-core"
  -I"$SRC_DIR/custom/android/include"
  -I"$SRC_DIR/custom/GLideN64"
  -I"$SRC_DIR/custom/mupen64plus-core/plugin/audio_libretro"
  -I"$SRC_DIR/GLideN64/src"
  -I"$SRC_DIR/GLideN64/src/osal"
  -I"$SRC_DIR/GLideN64/src/inc"
  -I"$SRC_DIR/mupen64plus-core/src"
  -I"$SRC_DIR/mupen64plus-core/src/api"
  -I"$SRC_DIR/mupen64plus-core/src/asm_defines"
  -I"$SRC_DIR/mupen64plus-core/subprojects/md5"
  -I"$SRC_DIR/mupen64plus-core/subprojects/minizip"
  -I"$SRC_DIR/custom/dependencies/libpng"
  -I"$SRC_DIR/custom/dependencies/libzlib"
  -I"$SRC_DIR/xxHash"
  -I"$SRC_DIR/libretro-common/include"
  -I"$SRC_DIR/libretro"
  -Wno-deprecated-declarations
  -Wno-unused-function
  -Wno-unused-variable
  -Wno-sign-compare
  -Wno-switch
  -Wno-format
)

# 2. Generate asm_defines_gas.h for ARM64 new_dynarec linkage_arm64.S
echo "--- Generating ARM64 asm_defines_gas.h ---"
xcrun clang "${COMMON_FLAGS[@]}" \
  -c "$SRC_DIR/mupen64plus-core/src/asm_defines/asm_defines.c" \
  -o "$OBJ_DIR/asm_defines.o"

strings -a "$OBJ_DIR/asm_defines.o" | tr -d '\r' | \
  awk -v dest_dir="$SRC_DIR/mupen64plus-core/src/asm_defines" \
      -f "$SRC_DIR/mupen64plus-core/tools/gen_asm_defines.awk"

test -f "$SRC_DIR/mupen64plus-core/src/asm_defines/asm_defines_gas.h"

# 3. Compile ARM64 new_dynarec assembly
xcrun clang "${COMMON_FLAGS[@]}" \
  -c "$SRC_DIR/mupen64plus-core/src/device/r4300/new_dynarec/arm64/linkage_arm64.S" \
  -o "$OBJ_DIR/linkage_arm64.o"

# 4. Collect C, C++, and ObjC++ source lists (strictly excluding OpenGLContext, glsm, libretro.c)
C_SOURCES=(
  mupen64plus-core/src/api/callbacks.c
  custom/mupen64plus-core/api/config.c
  custom/mupen64plus-core/api/vidext_libretro.c
  mupen64plus-core/src/api/debugger.c
  mupen64plus-core/src/api/frontend.c
  mupen64plus-core/src/backends/plugins_compat/audio_plugin_compat.c
  mupen64plus-core/src/backends/api/video_capture_backend.c
  mupen64plus-core/src/backends/plugins_compat/input_plugin_compat.c
  mupen64plus-core/src/backends/clock_ctime_plus_delta.c
  mupen64plus-core/src/backends/dummy_video_capture.c
  mupen64plus-core/src/backends/file_storage.c
  mupen64plus-core/src/device/cart/cart.c
  mupen64plus-core/src/device/cart/af_rtc.c
  mupen64plus-core/src/device/cart/cart_rom.c
  mupen64plus-core/src/device/cart/eeprom.c
  mupen64plus-core/src/device/cart/flashram.c
  mupen64plus-core/src/device/cart/is_viewer.c
  mupen64plus-core/src/device/cart/sram.c
  mupen64plus-core/src/device/controllers/game_controller.c
  mupen64plus-core/src/device/controllers/vru_controller.c
  mupen64plus-core/src/device/controllers/paks/biopak.c
  mupen64plus-core/src/device/controllers/paks/mempak.c
  mupen64plus-core/src/device/controllers/paks/rumblepak.c
  mupen64plus-core/src/device/controllers/paks/transferpak.c
  mupen64plus-core/src/device/dd/dd_controller.c
  mupen64plus-core/src/device/dd/disk.c
  mupen64plus-core/src/device/device.c
  mupen64plus-core/src/device/gb/gb_cart.c
  mupen64plus-core/src/device/gb/mbc3_rtc.c
  mupen64plus-core/src/device/gb/m64282fp.c
  mupen64plus-core/src/device/memory/memory.c
  mupen64plus-core/src/device/pif/bootrom_hle.c
  mupen64plus-core/src/device/pif/cic.c
  mupen64plus-core/src/device/pif/n64_cic_nus_6105.c
  mupen64plus-core/src/device/pif/pif.c
  mupen64plus-core/src/device/r4300/cached_interp.c
  mupen64plus-core/src/device/r4300/cp0.c
  mupen64plus-core/src/device/r4300/cp1.c
  mupen64plus-core/src/device/r4300/cp2.c
  mupen64plus-core/src/device/r4300/idec.c
  mupen64plus-core/src/device/r4300/interrupt.c
  mupen64plus-core/src/device/r4300/pure_interp.c
  mupen64plus-core/src/device/r4300/r4300_core.c
  mupen64plus-core/src/device/r4300/tlb.c
  mupen64plus-core/src/device/r4300/new_dynarec/new_dynarec.c
  mupen64plus-core/src/device/rcp/ai/ai_controller.c
  mupen64plus-core/src/device/rcp/mi/mi_controller.c
  mupen64plus-core/src/device/rcp/pi/pi_controller.c
  mupen64plus-core/src/device/rcp/rdp/fb.c
  mupen64plus-core/src/device/rcp/rdp/rdp_core.c
  mupen64plus-core/src/device/rcp/ri/ri_controller.c
  mupen64plus-core/src/device/rcp/rsp/rsp_core.c
  mupen64plus-core/src/device/rcp/si/si_controller.c
  mupen64plus-core/src/device/rcp/vi/vi_controller.c
  mupen64plus-core/src/device/rdram/rdram.c
  mupen64plus-core/src/main/main.c
  mupen64plus-core/src/main/util.c
  mupen64plus-core/src/main/cheat.c
  mupen64plus-core/src/main/rom.c
  mupen64plus-core/src/main/savestates.c
  mupen64plus-core/src/plugin/plugin.c
  mupen64plus-core/src/plugin/dummy_audio.c
  mupen64plus-core/src/plugin/dummy_input.c
  mupen64plus-core/subprojects/md5/md5.c
  mupen64plus-core/subprojects/minizip/zip.c
  mupen64plus-core/subprojects/minizip/unzip.c
  mupen64plus-core/subprojects/minizip/ioapi.c
  custom/dependencies/libpng/png.c
  custom/dependencies/libpng/pngerror.c
  custom/dependencies/libpng/pngget.c
  custom/dependencies/libpng/pngmem.c
  custom/dependencies/libpng/pngpread.c
  custom/dependencies/libpng/pngread.c
  custom/dependencies/libpng/pngrio.c
  custom/dependencies/libpng/pngrtran.c
  custom/dependencies/libpng/pngrutil.c
  custom/dependencies/libpng/pngset.c
  custom/dependencies/libpng/pngtrans.c
  custom/dependencies/libpng/pngwio.c
  custom/dependencies/libpng/pngwrite.c
  custom/dependencies/libpng/pngwtran.c
  custom/dependencies/libpng/pngwutil.c
  custom/dependencies/libzlib/adler32.c
  custom/dependencies/libzlib/compress.c
  custom/dependencies/libzlib/crc32.c
  custom/dependencies/libzlib/deflate.c
  custom/dependencies/libzlib/gzclose.c
  custom/dependencies/libzlib/gzlib.c
  custom/dependencies/libzlib/gzread.c
  custom/dependencies/libzlib/gzwrite.c
  custom/dependencies/libzlib/infback.c
  custom/dependencies/libzlib/inffast.c
  custom/dependencies/libzlib/inflate.c
  custom/dependencies/libzlib/inftrees.c
  custom/dependencies/libzlib/trees.c
  custom/dependencies/libzlib/uncompr.c
  custom/dependencies/libzlib/zutil.c
  GLideN64/src/osal/osal_files_unix.c
  mupen64plus-rsp-hle/src/alist.c
  mupen64plus-rsp-hle/src/alist_audio.c
  mupen64plus-rsp-hle/src/alist_naudio.c
  mupen64plus-rsp-hle/src/alist_nead.c
  mupen64plus-rsp-hle/src/audio.c
  mupen64plus-rsp-hle/src/cicx105.c
  mupen64plus-rsp-hle/src/hle.c
  mupen64plus-rsp-hle/src/hvqm.c
  mupen64plus-rsp-hle/src/jpeg.c
  mupen64plus-rsp-hle/src/memory.c
  mupen64plus-rsp-hle/src/mp3.c
  mupen64plus-rsp-hle/src/musyx.c
  mupen64plus-rsp-hle/src/re2.c
  mupen64plus-rsp-hle/src/plugin.c
  mupen64plus-rsp-cxd4/rsp.c
)

CXX_SOURCES=(
  GLideN64/src/Combiner.cpp
  GLideN64/src/CombinerKey.cpp
  GLideN64/src/CommonPluginAPI.cpp
  GLideN64/src/Config.cpp
  GLideN64/src/convert.cpp
  GLideN64/src/DebugDump.cpp
  GLideN64/src/Debugger.cpp
  GLideN64/src/DepthBuffer.cpp
  GLideN64/src/DisplayWindow.cpp
  GLideN64/src/DisplayLoadProgress.cpp
  GLideN64/src/FrameBuffer.cpp
  GLideN64/src/FrameBufferInfo.cpp
  GLideN64/src/GBI.cpp
  GLideN64/src/gDP.cpp
  GLideN64/src/GLideN64.cpp
  GLideN64/src/gSP.cpp
  GLideN64/src/N64.cpp
  GLideN64/src/TextDrawer.cpp
  GLideN64/src/PaletteTexture.cpp
  GLideN64/src/Performance.cpp
  GLideN64/src/PostProcessor.cpp
  GLideN64/src/RDP.cpp
  GLideN64/src/RSP.cpp
  GLideN64/src/SoftwareRender.cpp
  GLideN64/src/TexrectDrawer.cpp
  GLideN64/src/TextureFilterHandler.cpp
  GLideN64/src/Textures.cpp
  GLideN64/src/VI.cpp
  GLideN64/src/ZlutTexture.cpp
  GLideN64/src/common/CommonAPIImpl_common.cpp
  GLideN64/src/DepthBufferRender/ClipPolygon.cpp
  GLideN64/src/DepthBufferRender/DepthBufferRender.cpp
  GLideN64/src/BufferCopy/BlueNoiseTexture.cpp
  GLideN64/src/BufferCopy/ColorBufferToRDRAM.cpp
  GLideN64/src/BufferCopy/DepthBufferToRDRAM.cpp
  GLideN64/src/BufferCopy/RDRAMtoColorBuffer.cpp
  GLideN64/src/GraphicsDrawer.cpp
  GLideN64/src/Graphics/Context.cpp
  GLideN64/src/Graphics/ColorBufferReader.cpp
  GLideN64/src/Graphics/CombinerProgram.cpp
  GLideN64/src/Graphics/ObjectHandle.cpp
  GLideN64/src/mupenplus/MemoryStatus_mupenplus.cpp
  GLideN64/src/uCodes/F3D.cpp
  GLideN64/src/uCodes/F3DAM.cpp
  GLideN64/src/uCodes/F3DBETA.cpp
  GLideN64/src/uCodes/F3DDKR.cpp
  GLideN64/src/uCodes/F3DEX.cpp
  GLideN64/src/uCodes/F3DEX2.cpp
  GLideN64/src/uCodes/F3DEX3.cpp
  GLideN64/src/uCodes/F3DEX095.cpp
  GLideN64/src/uCodes/F3DEX2ACCLAIM.cpp
  GLideN64/src/uCodes/F3DEX2CBFD.cpp
  GLideN64/src/uCodes/F3DZEX2.cpp
  GLideN64/src/uCodes/F3DFLX2.cpp
  GLideN64/src/uCodes/F3DGOLDEN.cpp
  GLideN64/src/uCodes/F3DPD.cpp
  GLideN64/src/uCodes/F3DSETA.cpp
  GLideN64/src/uCodes/F5Indi_Naboo.cpp
  GLideN64/src/uCodes/F5Rogue.cpp
  GLideN64/src/uCodes/F3DTEXA.cpp
  GLideN64/src/uCodes/L3D.cpp
  GLideN64/src/uCodes/L3DEX2.cpp
  GLideN64/src/uCodes/L3DEX.cpp
  GLideN64/src/uCodes/S2DEX2.cpp
  GLideN64/src/uCodes/S2DEX.cpp
  GLideN64/src/uCodes/T3DUX.cpp
  GLideN64/src/uCodes/Turbo3D.cpp
  GLideN64/src/uCodes/ZSort.cpp
  GLideN64/src/uCodes/ZSortBOSS.cpp
  GLideN64/src/MupenPlusPluginAPI.cpp
  GLideN64/src/mupenplus/MupenPlusAPIImpl.cpp
  custom/GLideN64/mupenplus/Config_mupenplus.cpp
  GLideN64/src/Log.cpp
  GLideN64/src/CRC_OPT.cpp
  GLideN64/src/Neon/3DMathNeon.cpp
  GLideN64/src/Neon/gSPNeon.cpp
  GLideN64/src/GLideNHQ/TextureFilters.cpp
  GLideN64/src/GLideNHQ/TextureFilters_2xsai.cpp
  GLideN64/src/GLideNHQ/TextureFilters_hq2x.cpp
  GLideN64/src/GLideNHQ/TextureFilters_hq4x.cpp
  GLideN64/src/GLideNHQ/TextureFilters_xbrz.cpp
  GLideN64/src/GLideNHQ/TxCache.cpp
  GLideN64/src/GLideNHQ/TxDbg.cpp
  GLideN64/src/GLideNHQ/TxFilter.cpp
  GLideN64/src/GLideNHQ/TxFilterExport.cpp
  GLideN64/src/GLideNHQ/TxHiResCache.cpp
  GLideN64/src/GLideNHQ/TxHiResNoCache.cpp
  GLideN64/src/GLideNHQ/TxHiResLoader.cpp
  GLideN64/src/GLideNHQ/TxImage.cpp
  GLideN64/src/GLideNHQ/TxQuantize.cpp
  GLideN64/src/GLideNHQ/TxReSample.cpp
  GLideN64/src/GLideNHQ/TxTexCache.cpp
  GLideN64/src/GLideNHQ/TxUtil.cpp
  GLideN64/src/RSP_LoadMatrix.cpp
  mupen_metal/rhi_metal/metal_Parameters.cpp
)

OBJCXX_SOURCES=(
  mupen_metal/rhi_metal/metal_CombinerProgram.mm
  mupen_metal/rhi_metal/metal_SpecialShaders.mm
  mupen_metal/rhi_metal/metal_ContextImpl.mm
  mupen_metal/rhi_metal/metal_DisplayWindow.mm
  mupen_metal/presentation/mtl_presentation.mm
  mupen_metal/audio/core_audio_sink.mm
  mupen_metal/core/MupenMetalCore.mm
)

# Parallel compile helper script
COMPILE_LIST="$OBJ_DIR/compile_jobs.txt"
OBJ_LIST="$OBJ_DIR/objects.txt"
echo "$OBJ_DIR/asm_defines.o" > "$OBJ_LIST"
echo "$OBJ_DIR/linkage_arm64.o" >> "$OBJ_LIST"
: > "$COMPILE_LIST"

for rel in "${C_SOURCES[@]}"; do
  out="$OBJ_DIR/$(echo "$rel" | tr '/.' '__').o"
  echo "$out" >> "$OBJ_LIST"
  printf 'C\t%s\t%s\n' "$SRC_DIR/$rel" "$out" >> "$COMPILE_LIST"
done
for rel in "${CXX_SOURCES[@]}"; do
  out="$OBJ_DIR/$(echo "$rel" | tr '/.' '__').o"
  echo "$out" >> "$OBJ_LIST"
  printf 'CXX\t%s\t%s\n' "$SRC_DIR/$rel" "$out" >> "$COMPILE_LIST"
done
for rel in "${OBJCXX_SOURCES[@]}"; do
  out="$OBJ_DIR/$(echo "$rel" | tr '/.' '__').o"
  echo "$out" >> "$OBJ_LIST"
  printf 'OBJCXX\t%s\t%s\n' "$SRC_DIR/$rel" "$out" >> "$COMPILE_LIST"
done

echo "--- Compiling $(wc -l < "$COMPILE_LIST" | tr -d ' ') translation units in parallel (-j$JOBS) ---"
python3 - "$COMPILE_LIST" "$JOBS" "${COMMON_FLAGS[@]}" <<'PY'
import concurrent.futures, subprocess, sys

jobs_file = sys.argv[1]
max_workers = int(sys.argv[2])
common = sys.argv[3:]

tasks = []
with open(jobs_file, 'r', encoding='utf-8') as f:
    for line in f:
        kind, src, out = line.rstrip('\n').split('\t')
        tasks.append((kind, src, out))

def build_one(item):
    kind, src, out = item
    if kind == 'C':
        cmd = ['xcrun', 'clang', '-std=gnu11', *common, '-c', src, '-o', out]
    elif kind == 'CXX':
        cmd = ['xcrun', 'clang++', '-std=c++17', *common, '-c', src, '-o', out]
    else:
        cmd = ['xcrun', 'clang++', '-std=c++20', '-fobjc-arc', '-x', 'objective-c++', *common, '-c', src, '-o', out]
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if proc.returncode != 0:
        return (src, proc.returncode, proc.stdout)
    return None

failures = []
with concurrent.futures.ThreadPoolExecutor(max_workers=max_workers) as pool:
    for res in pool.map(build_one, tasks):
        if res is not None:
            failures.append(res)

if failures:
    for src, rc, out in failures[:10]:
        print(f'=== COMPILE FAILED ({rc}): {src} ===\n{out}', file=sys.stderr)
    sys.exit(1)
print(f'Compiled {len(tasks)} files cleanly.')
PY

# 5. Link MupenMetalCore.framework (Apple system frameworks ONLY, single _NeoMupenMetal_GetAPI export)
echo "--- Linking MupenMetalCore.framework ---"
xcrun clang++ \
  -isysroot "$SDK" \
  -target "arm64-apple-ios${MIN_IOS}" \
  -dynamiclib \
  -install_name "@rpath/MupenMetalCore.framework/MupenMetalCore" \
  -Wl,-exported_symbols_list,"$SRC_DIR/mupen_metal/core/exports.txt" \
  -Wl,-dead_strip \
  -filelist "$OBJ_LIST" \
  -framework Foundation \
  -framework Metal \
  -weak_framework MetalFX \
  -framework QuartzCore \
  -framework AudioToolbox \
  -framework AVFoundation \
  -framework CoreAudio \
  -framework CoreFoundation \
  -framework UIKit \
  -lc++ \
  -o "$BUILD_OUT/MupenMetalCore.framework/MupenMetalCore"

# Strip local symbols while preserving exported _NeoMupenMetal_GetAPI
xcrun strip -x "$BUILD_OUT/MupenMetalCore.framework/MupenMetalCore"

# Bundle Info.plist and GPL-2.0-or-later LICENSE.txt
cat > "$BUILD_OUT/MupenMetalCore.framework/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>MupenMetalCore</string>
  <key>CFBundleIdentifier</key>
  <string>com.neogamelab.neostation.MupenMetalCore</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>MupenMetalCore</string>
  <key>CFBundlePackageType</key>
  <string>FMWK</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>MinimumOSVersion</key>
  <string>${MIN_IOS}</string>
  <key>CFBundleSupportedPlatforms</key>
  <array>
    <string>iPhoneOS</string>
  </array>
</dict>
</plist>
EOF

cp "$REPO_ROOT/assets/legal/mupen_metal/LICENSE.txt" "$BUILD_OUT/MupenMetalCore.framework/LICENSE.txt"

# 6. Verify strict contract & stage into dist/mupen_metal
echo "--- Verifying MupenMetalCore.framework ---"
python3 "$REPO_ROOT/build-utils/mupen_metal/verify_core.py" "$BUILD_OUT" "$DIST_DIR"
