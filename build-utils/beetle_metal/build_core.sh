#!/usr/bin/env bash
# Copyright 2026 RewindBox
# Builds BeetleMetalCore.framework (iOS arm64, Metal 4 native + Metal 3 fallback, CoreAudio, Lightrec ARM64 16 MiB RW/RX JIT).
# Zero Vulkan, zero MoltenVK, zero OpenGL, zero Libretro runtime.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BUILD_ROOT="${1:-$ROOT/build/beetle-metal-core}"
DIST_DIR="${2:-$ROOT/dist/beetle_metal}"
SRC_DIR="$BUILD_ROOT/src"
OBJ_DIR="$BUILD_ROOT/obj"
SHADER_DIR="$BUILD_ROOT/shaders"
FW_DIR="$BUILD_ROOT/BeetleMetalCore.framework"

mkdir -p "$BUILD_ROOT" "$DIST_DIR" "$OBJ_DIR" "$SHADER_DIR"

REVISION="$(python3 -c "import json; print(json.load(open('$ROOT/build-utils/beetle_metal/source.json'))['revision'])")"
MIN_IOS="$(python3 -c "import json; print(json.load(open('$ROOT/build-utils/beetle_metal/source.json'))['minimum_ios'])")"
SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
NCPU="$(sysctl -n hw.ncpu)"

echo "[beetle-metal] Building BeetleMetalCore (Beetle $REVISION + Lot30, iOS $MIN_IOS arm64, SDK $SDK_PATH)"

# 1. Prepare verified Beetle PSX source tree (10e4b0c6 + cherry-pick + Lot 30 patch + native Metal)
python3 "$ROOT/build-utils/beetle_metal/prepare_source.py" "$SRC_DIR"

# 2. Precompile Metal 3.0 PS1 rasterizer & post-processing shaders into default.metallib
echo "[beetle-metal] Compiling default.metallib (metal3.0, iphoneos-min=$MIN_IOS)..."
METAL_INC="-I$SRC_DIR/beetle_metal/shaders"
xcrun -sdk iphoneos metal \
    -std=metal3.0 \
    -mios-version-min="$MIN_IOS" \
    -O2 \
    $METAL_INC \
    -c "$SRC_DIR/beetle_metal/shaders/psx_vram_raster.metal" \
    -o "$SHADER_DIR/psx_vram_raster.air"

xcrun -sdk iphoneos metal \
    -std=metal3.0 \
    -mios-version-min="$MIN_IOS" \
    -O2 \
    $METAL_INC \
    -c "$SRC_DIR/beetle_metal/shaders/psx_post_filters.metal" \
    -o "$SHADER_DIR/psx_post_filters.air"

METALLIB_OUT="$SHADER_DIR/default.metallib"
xcrun -sdk iphoneos metallib \
    "$SHADER_DIR/psx_vram_raster.air" \
    "$SHADER_DIR/psx_post_filters.air" \
    -o "$METALLIB_OUT"
ls -lh "$METALLIB_OUT"

# 3. Compile Beetle PSX + Lightrec ARM64 + GNU Lightning + PGXP + rhi_tt.c into libbeetle_core.a
# ThinLTO + -mtune=apple-a17 keeps 100% baseline ARMv8.0-A ISA compatibility (iPad 7th gen A10+)
# while enabling cross-TU inlining across cpu.c/gte.c/pgxp/libretro/rhi_metal and Apple Silicon scheduling.
PREFIX_FLAGS="-fvisibility=hidden -flto=thin -mtune=apple-a17 -ffile-prefix-map=$ROOT=. -ffile-prefix-map=$BUILD_ROOT=. -fdebug-prefix-map=$ROOT=. -fdebug-prefix-map=$BUILD_ROOT=."
echo "[beetle-metal] Compiling Beetle PSX + Lightrec + rhi_tt.c objects (HAVE_METAL=1, ZERO Vulkan/OpenGL)..."
make -C "$SRC_DIR" -j"$NCPU" libbeetle_core.a \
    platform=ios-arm64 \
    IOSSDK="$SDK_PATH" \
    AR="$(xcrun -f ar)" \
    IPHONEMINVER="-miphoneos-version-min=$MIN_IOS" \
    HAVE_HW=0 \
    HAVE_VULKAN=0 \
    HAVE_OPENGL=0 \
    HAVE_METAL=1 \
    HAVE_CHD=1 \
    HAVE_LIGHTREC=1 \
    THREADED_RECOMPILER=1 \
    LIGHTREC_CODEBUFFER_SIZE=16777216 \
    EXTRA_FLAGS="$PREFIX_FLAGS -I$SRC_DIR/beetle_metal"

# 4. Compile native Apple Metal 4 ObjC++ backend, Presentation, CoreAudio, and Core ABI facade
echo "[beetle-metal] Compiling native Metal 4 ObjC++ components..."
OBJCXX_FLAGS=(
    -arch arm64
    -isysroot "$SDK_PATH"
    -miphoneos-version-min="$MIN_IOS"
    -std=c++20
    -fobjc-arc
    -O3
    -flto=thin
    -mtune=apple-a17
    -DNDEBUG
    -fvisibility=hidden
    -ffile-prefix-map="$ROOT=."
    -ffile-prefix-map="$BUILD_ROOT=."
    -fdebug-prefix-map="$ROOT=."
    -fdebug-prefix-map="$BUILD_ROOT=."
    -DHAVE_METAL=1
    -DHAVE_HW=1
    -DTEXTURE_DUMPING_ENABLED=1
    -DREWINDBOX_LIBRETRO_JIT=1
    -DNEO_BEETLE_METAL_SOURCE_REVISION="\"$REVISION\""
    -I"$SRC_DIR"
    -I"$SRC_DIR/libretro-common/include"
    -I"$SRC_DIR/mednafen"
    -I"$SRC_DIR/mednafen/include"
    -I"$SRC_DIR/beetle_metal"
    -I"$SRC_DIR/beetle_metal/shaders"
    -I"$SRC_DIR/beetle_metal/rhi_metal"
    -I"$SRC_DIR/beetle_metal/presentation"
    -I"$SRC_DIR/beetle_metal/audio"
)

OBJCXX_SOURCES=(
    "$SRC_DIR/beetle_metal/presentation/mtl_presentation.mm"
    "$SRC_DIR/beetle_metal/rhi_metal/rhi_lib_metal.mm"
    "$SRC_DIR/beetle_metal/audio/core_audio_sink.mm"
    "$SRC_DIR/beetle_metal/core/BeetleMetalCore.mm"
)

OBJCXX_OBJS=()
for src in "${OBJCXX_SOURCES[@]}"; do
    base="$(basename "$src" .mm)"
    obj="$OBJ_DIR/$base.o"
    echo "[beetle-metal] OBJCXX $base.mm"
    xcrun clang++ "${OBJCXX_FLAGS[@]}" -c "$src" -o "$obj"
    OBJCXX_OBJS+=("$obj")
done

# 5. Link BeetleMetalCore.framework (single exported C symbol: _NeoBeetleMetal_GetAPI, Apple system frameworks ONLY)
rm -rf "$FW_DIR"
mkdir -p "$FW_DIR"

echo "[beetle-metal] Linking BeetleMetalCore.framework..."
xcrun clang++ \
    -arch arm64 \
    -isysroot "$SDK_PATH" \
    -miphoneos-version-min="$MIN_IOS" \
    -flto=thin \
    -mtune=apple-a17 \
    -dynamiclib \
    -install_name "@rpath/BeetleMetalCore.framework/BeetleMetalCore" \
    -Wl,-exported_symbols_list,"$ROOT/native/beetle_metal/core/exports.txt" \
    -Wl,-dead_strip \
    -Wl,-S \
    "${OBJCXX_OBJS[@]}" \
    "$SRC_DIR/libbeetle_core.a" \
    -framework AudioToolbox \
    -framework AVFoundation \
    -framework CoreAudio \
    -framework CoreFoundation \
    -framework CoreGraphics \
    -framework Foundation \
    -framework Metal \
    -weak_framework MetalFX \
    -weak_framework VideoToolbox \
    -framework QuartzCore \
    -framework UIKit \
    -lc++ \
    -lz \
    -o "$FW_DIR/BeetleMetalCore"

# 6. Bundle Info.plist, default.metallib, and GPLv3+ LICENSE.txt
cat > "$FW_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>BeetleMetalCore</string>
  <key>CFBundleIdentifier</key>
  <string>com.neogamelab.neostation.BeetleMetalCore</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>BeetleMetalCore</string>
  <key>CFBundlePackageType</key>
  <string>FMWK</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>MinimumOSVersion</key>
  <string>$MIN_IOS</string>
</dict>
</plist>
EOF

cp "$METALLIB_OUT" "$FW_DIR/default.metallib"
cp "$ROOT/assets/legal/beetle_metal/LICENSE.txt" "$FW_DIR/LICENSE.txt"

# 7. Verify Mach-O ABI, system-only dependencies (zero Vulkan/MoltenVK/OpenGL), metallib, exports, JIT safety, and leaks
python3 "$ROOT/build-utils/beetle_metal/verify_core.py" "$BUILD_ROOT" "$DIST_DIR"
