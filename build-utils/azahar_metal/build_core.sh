#!/usr/bin/env bash
# Copyright 2026 RewindBox
# Builds AzaharMetalCore.framework (iOS arm64, Metal 3.0 native, CoreAudio, dual-mapped W^X JIT / FastInterp).
# Zero Vulkan, zero MoltenVK, zero Libretro, zero SDL2.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BUILD_ROOT="${1:-$ROOT/build/azahar-metal-core}"
DIST_DIR="${2:-$ROOT/dist/azahar_metal}"
SRC_DIR="$BUILD_ROOT/src"
IOS_BUILD="$BUILD_ROOT/ios"
SHADER_BUILD="$BUILD_ROOT/shaders"

mkdir -p "$BUILD_ROOT" "$DIST_DIR" "$SHADER_BUILD"

REVISION="$(python3 -c "import json; print(json.load(open('$ROOT/build-utils/azahar_metal/source.json'))['revision'])")"
MIN_IOS="$(python3 -c "import json; print(json.load(open('$ROOT/build-utils/azahar_metal/source.json'))['minimum_ios'])")"
SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"

echo "[azahar-metal] Building AzaharMetalCore (Azahar $REVISION, iOS $MIN_IOS arm64, SDK $SDK_PATH)"

# 1. Prepare verified Azahar 2127.0-rc5 source tree with RewindBox native Metal + ARM64/JIT patches
python3 "$ROOT/build-utils/azahar_metal/prepare_source.py" "$SRC_DIR"

# 2. Compile Metal 3.0 utility & presentation shaders into default.metallib (iPhoneOS arm64)
METAL_SRC="$ROOT/native/azahar_metal/shaders/azahar_metal_shaders.metal"
AIR_OUT="$SHADER_BUILD/azahar_metal_shaders.air"
METALLIB_OUT="$SHADER_BUILD/default.metallib"

echo "[azahar-metal] Compiling default.metallib (metal3.0, iphoneos-min=$MIN_IOS)..."
xcrun -sdk iphoneos metal \
    -std=metal3.0 \
    -mios-version-min="$MIN_IOS" \
    -fpreserve-invariance \
    -O3 \
    -c "$METAL_SRC" \
    -o "$AIR_OUT"

xcrun -sdk iphoneos metallib "$AIR_OUT" -o "$METALLIB_OUT"
ls -lh "$METALLIB_OUT"

# 3. Configure CMake + Ninja for iPhoneOS arm64 with deterministic path remapping (no runner paths in Mach-O)
COMMON_FLAGS="-O3 -flto=thin -mtune=apple-a17 -DNDEBUG -fvisibility=hidden -ffile-prefix-map=$ROOT=. -ffile-prefix-map=$BUILD_ROOT=. -fdebug-prefix-map=$ROOT=. -fdebug-prefix-map=$BUILD_ROOT=."
CCACHE_ARGS=()
if [ "${AZAHAR_METAL_CCACHE:-0}" = "1" ] && command -v ccache >/dev/null 2>&1; then
    CCACHE_ARGS=(
        -DCMAKE_C_COMPILER_LAUNCHER=ccache
        -DCMAKE_CXX_COMPILER_LAUNCHER=ccache
        -DCMAKE_OBJC_COMPILER_LAUNCHER=ccache
        -DCMAKE_OBJCXX_COMPILER_LAUNCHER=ccache
    )
    ccache --zero-stats || true
fi

cmake -S "$SRC_DIR" -B "$IOS_BUILD" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_SYSROOT="$SDK_PATH" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_IOS" \
    -DCMAKE_C_FLAGS="$COMMON_FLAGS" \
    -DCMAKE_CXX_FLAGS="$COMMON_FLAGS" \
    -DCMAKE_OBJC_FLAGS="$COMMON_FLAGS" \
    -DCMAKE_OBJCXX_FLAGS="$COMMON_FLAGS" \
    -DCMAKE_SHARED_LINKER_FLAGS="-flto=thin" \
    -DCMAKE_MODULE_LINKER_FLAGS="-flto=thin" \
    -DENABLE_METAL=ON \
    -DENABLE_COREAUDIO=ON \
    -DENABLE_VULKAN=OFF \
    -DENABLE_OPENGL=OFF \
    -DENABLE_SOFTWARE_RENDERER=OFF \
    -DENABLE_LIBRETRO=OFF \
    -DENABLE_QT=OFF \
    -DENABLE_SDL2=OFF \
    -DENABLE_CUBEB=OFF \
    -DENABLE_OPENAL=OFF \
    -DENABLE_LIBUSB=OFF \
    -DENABLE_FFMPEG=OFF \
    -DENABLE_WEB_SERVICE=OFF \
    -DENABLE_ROOM=OFF \
    -DENABLE_ROOM_STANDALONE=OFF \
    -DENABLE_SCRIPTING=OFF \
    -DENABLE_GDBSTUB=OFF \
    -DENABLE_TESTS=OFF \
    -DENABLE_DISCORD_RPC=OFF \
    -DENABLE_MICROPROFILE=OFF \
    -DENABLE_LTO=OFF \
    -DCITRA_USE_PRECOMPILED_HEADERS=OFF \
    -DCITRA_WARNINGS_AS_ERRORS=OFF \
    -DNEO_AZAHAR_METAL_TARGET_CMAKE="$ROOT/native/azahar_metal/core/target.cmake" \
    -DNEO_AZAHAR_METAL_ADAPTER_DIR="$ROOT/native/azahar_metal" \
    -DNEO_AZAHAR_METAL_ABI_DIR="$ROOT/packages/azahar_metal_internal_bridge/ios/Classes" \
    -DNEO_AZAHAR_METAL_METALLIB="$METALLIB_OUT" \
    -DNEO_AZAHAR_METAL_LICENSE="$ROOT/assets/legal/azahar_metal/LICENSE.txt" \
    -DNEO_AZAHAR_METAL_SOURCE_REVISION="$REVISION" \
    "${CCACHE_ARGS[@]}"

echo "[azahar-metal] Compiling AzaharMetalCore.framework..."
cmake --build "$IOS_BUILD" --target AzaharMetalCore -j "$(sysctl -n hw.ncpu)" -- -k 0

if [ "${AZAHAR_METAL_CCACHE:-0}" = "1" ] && command -v ccache >/dev/null 2>&1; then
    ccache --show-stats || true
fi

# 4. Verify Mach-O ABI, system-only dependencies (zero MoltenVK/Vulkan), metallib, exports, and leaks
python3 "$ROOT/build-utils/azahar_metal/verify_core.py" "$IOS_BUILD" "$DIST_DIR"
