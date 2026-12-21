#!/usr/bin/env bash
# Copyright 2026 RewindBox
# Builds DesmumeMetalCore.framework (iOS arm64, Metal 4 native + Metal 3 fallback, CoreAudio, AArch64 64 MiB W^X JIT).
# Zero OpenGL, zero Vulkan, zero MoltenVK, zero Libretro runtime.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BUILD_ROOT="${1:-$ROOT/build/desmume-metal-core}"
DIST_DIR="${2:-$ROOT/dist/desmume_metal}"
SRC_DIR="$BUILD_ROOT/src"
OBJ_DIR="$BUILD_ROOT/obj"
SHADER_DIR="$BUILD_ROOT/shaders"
FW_DIR="$BUILD_ROOT/DesmumeMetalCore.framework"

mkdir -p "$BUILD_ROOT" "$DIST_DIR" "$OBJ_DIR" "$SHADER_DIR"

REVISION="$(python3 -c "import json; print(json.load(open('$ROOT/build-utils/desmume_metal/source.json'))['revision'])")"
MIN_IOS="$(python3 -c "import json; print(json.load(open('$ROOT/build-utils/desmume_metal/source.json'))['minimum_ios'])")"
SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
NCPU="$(sysctl -n hw.ncpu)"

echo "[desmume-metal] Building DesmumeMetalCore (DeSmuME $REVISION + AArch64 JIT, iOS $MIN_IOS arm64, SDK $SDK_PATH)"

# 1. Prepare verified DeSmuME source tree (95b4d798 + TASEmulators AArch64 JIT + arm64-jit-abi.patch + native Metal 4)
python3 "$ROOT/build-utils/desmume_metal/prepare_source.py" "$SRC_DIR"

# 2. Precompile Metal 3.0 DS 3D + Presentation + Optical-Flow shaders into default.metallib
echo "[desmume-metal] Compiling default.metallib (metal3.0, iphoneos-min=$MIN_IOS)..."
METAL_INC="-I$SRC_DIR/desmume_metal/shaders"
xcrun -sdk iphoneos metal \
    -std=metal3.0 \
    -mios-version-min="$MIN_IOS" \
    -O2 \
    $METAL_INC \
    -c "$SRC_DIR/desmume_metal/shaders/nds_3d.metal" \
    -o "$SHADER_DIR/nds_3d.air"

xcrun -sdk iphoneos metal \
    -std=metal3.0 \
    -mios-version-min="$MIN_IOS" \
    -O2 \
    $METAL_INC \
    -c "$SRC_DIR/desmume_metal/shaders/nds_presentation.metal" \
    -o "$SHADER_DIR/nds_presentation.air"

METALLIB_OUT="$SHADER_DIR/default.metallib"
xcrun -sdk iphoneos metallib \
    "$SHADER_DIR/nds_3d.air" \
    "$SHADER_DIR/nds_presentation.air" \
    -o "$METALLIB_OUT"
ls -lh "$METALLIB_OUT"

# 3. Compile DeSmuME core + AArch64 JIT + Cached Interpreter into libdesmume_core.a (ZERO libretro.cpp / OpenGL / Vulkan)
PREFIX_FLAGS="-flto=thin -fvisibility=hidden -ffile-prefix-map=$ROOT=. -ffile-prefix-map=$BUILD_ROOT=. -fdebug-prefix-map=$ROOT=. -fdebug-prefix-map=$BUILD_ROOT=."
echo "[desmume-metal] Compiling DeSmuME core + AArch64 JIT into libdesmume_core.a..."
make -C "$SRC_DIR/desmume/src/frontend/libretro" -f Makefile.libretro -j"$NCPU" libdesmume_core.a \
    platform=ios-arm64 \
    IOSSDK="$SDK_PATH" \
    AR="$(xcrun -f ar)" \
    DESMUME_JIT_A64=1 \
    IOSMINVER="$MIN_IOS" \
    EXTRA_FLAGS="$PREFIX_FLAGS"

# 4. Compile native Apple Metal 4 ObjC++ backend, Presentation, CoreAudio, and Core ABI facade
echo "[desmume-metal] Compiling native Metal 4 ObjC++ components..."
OBJCXX_FLAGS=(
    -arch arm64
    -isysroot "$SDK_PATH"
    -miphoneos-version-min="$MIN_IOS"
    -std=c++20
    -fobjc-arc
    -O3
    -flto=thin
    -DNDEBUG
    -fpermissive
    -Wno-register
    -fvisibility=hidden
    -ffile-prefix-map="$ROOT=."
    -ffile-prefix-map="$BUILD_ROOT=."
    -fdebug-prefix-map="$ROOT=."
    -fdebug-prefix-map="$BUILD_ROOT=."
    -DUSE_POSIX_MEMALIGN
    -D__RETRO_ARM__
    -DAPPLE_ATOMICS
    -D__IOS__
    -DHAVE_JIT
    -DREWINDBOX_LIBRETRO_JIT
    -DREWINDBOX_PERF
    -DREWINDBOX_METAL_3D
    -DNEO_DESMUME_METAL_SOURCE_REVISION="\"$REVISION\""
    -I"$SRC_DIR/desmume/src"
    -I"$SRC_DIR/desmume/src/libretro-common/include"
    -I"$SRC_DIR/desmume_metal"
    -I"$SRC_DIR/desmume_metal/shaders"
    -I"$SRC_DIR/desmume_metal/rhi_metal"
    -I"$SRC_DIR/desmume_metal/presentation"
    -I"$SRC_DIR/desmume_metal/audio"
)

OBJCXX_SOURCES=(
    "$SRC_DIR/desmume_metal/presentation/mtl_presentation.mm"
    "$SRC_DIR/desmume_metal/rhi_metal/metal_render_3d.mm"
    "$SRC_DIR/desmume_metal/audio/core_audio_sink.mm"
    "$SRC_DIR/desmume_metal/core/DesmumeMetalCore.mm"
)

OBJCXX_OBJS=()
for src in "${OBJCXX_SOURCES[@]}"; do
    base="$(basename "$src" .mm)"
    obj="$OBJ_DIR/$base.o"
    echo "[desmume-metal] OBJCXX $base.mm"
    xcrun clang++ "${OBJCXX_FLAGS[@]}" -c "$src" -o "$obj"
    OBJCXX_OBJS+=("$obj")
done

# 5. Link DesmumeMetalCore.framework (single exported C symbol: _NeoDesmumeMetal_GetAPI, Apple system frameworks ONLY)
rm -rf "$FW_DIR"
mkdir -p "$FW_DIR"

echo "[desmume-metal] Linking DesmumeMetalCore.framework (ThinLTO)..."
mkdir -p "$BUILD_ROOT/lto-cache"
xcrun clang++ \
    -arch arm64 \
    -isysroot "$SDK_PATH" \
    -miphoneos-version-min="$MIN_IOS" \
    -O3 \
    -flto=thin \
    -dynamiclib \
    -install_name "@rpath/DesmumeMetalCore.framework/DesmumeMetalCore" \
    -Wl,-exported_symbols_list,"$ROOT/native/desmume_metal/core/exports.txt" \
    -Wl,-cache_path_lto,"$BUILD_ROOT/lto-cache" \
    -Wl,-dead_strip \
    -Wl,-S \
    "${OBJCXX_OBJS[@]}" \
    "$SRC_DIR/desmume/src/frontend/libretro/libdesmume_core.a" \
    -framework AudioToolbox \
    -framework AVFoundation \
    -framework CoreAudio \
    -framework CoreFoundation \
    -framework CoreGraphics \
    -framework Foundation \
    -framework Metal \
    -weak_framework MetalFX \
    -framework QuartzCore \
    -framework UIKit \
    -lc++ \
    -lz \
    -o "$FW_DIR/DesmumeMetalCore"

# 6. Bundle Info.plist, default.metallib, and GPLv3+ LICENSE.txt
cat > "$FW_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>DesmumeMetalCore</string>
  <key>CFBundleIdentifier</key>
  <string>com.neogamelab.neostation.DesmumeMetalCore</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>DesmumeMetalCore</string>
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
cp "$ROOT/assets/legal/desmume_metal/LICENSE.txt" "$FW_DIR/LICENSE.txt"

# 7. Verify Mach-O ABI, system-only dependencies (zero OpenGL/Vulkan/MoltenVK/Libretro), metallib, exports, JIT safety, and leaks
python3 "$ROOT/build-utils/desmume_metal/verify_core.py" "$BUILD_ROOT" "$DIST_DIR"
