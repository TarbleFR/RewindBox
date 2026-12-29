#!/usr/bin/env bash
# Builds HinokiCore.framework (PS Vita only, native Metal + Vulkan/MoltenVK fallback,
# Dynarmic ARM64 JIT with Tsubomi/Hinoki iOS 26/TXM pool) from the pinned Hinoki checkout.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SOURCE="$(cd "${1:?Expected the Hinoki checkout}" && pwd)"
BUILD="$ROOT/build/hinoki-core"
DIST="$ROOT/dist/hinoki"
REVISION="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["revision"])' "$ROOT/build-utils/hinoki/source.json")"
MIN_IOS="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["minimum_ios"])' "$ROOT/build-utils/hinoki/source.json")"
VCPKG_ROOT="${VCPKG_ROOT:?VCPKG_ROOT must be set}"
VCPKG_ROOT_REAL="$(cd "$VCPKG_ROOT" && pwd -P)"
# Neutral installed prefix outside /Users/runner/ so OpenSSL's ENGINESDIR/MODULESDIR
# compile-time macros never embed CI runner paths.
VCPKG_INSTALLED="/tmp/hinoki-vcpkg-installed"
rm -rf "$VCPKG_INSTALLED"

mkdir -p "$BUILD" "$DIST" "$BUILD/triplets"

echo "[hinoki] Building HinokiCore (Hinoki $REVISION, iOS $MIN_IOS arm64)"

python3 "$ROOT/build-utils/hinoki/prepare_source.py" "$SOURCE"

# Compile frame generation GLSL shaders if present (matching Hinoki .ci/build-ios.sh).
FG_DIR="$SOURCE/vita3k/shaders-builtin/vulkan"
if [[ -d "$FG_DIR" ]] && command -v glslangValidator >/dev/null 2>&1; then
  shopt -s nullglob
  for src in "$FG_DIR"/fg_*.comp; do
    if [[ ! -f "$src.spv" ]]; then
      glslangValidator -V --target-env vulkan1.1 -o "$src.spv" "$src"
    fi
  done
  shopt -u nullglob
fi

# Overlay triplet matching RewindBox's iOS 18.0 deployment target.
# Strip __FILE__ paths in non-OpenSSL ports (e.g. curl); skip OpenSSL because
# mkbuildinf.pl embeds CFLAGS verbatim into compiler_flags[].
cat > "$BUILD/triplets/arm64-ios.cmake" <<EOF
set(VCPKG_TARGET_ARCHITECTURE arm64)
set(VCPKG_CRT_LINKAGE dynamic)
set(VCPKG_LIBRARY_LINKAGE static)
set(VCPKG_CMAKE_SYSTEM_NAME iOS)
set(VCPKG_OSX_ARCHITECTURES arm64)
set(VCPKG_OSX_DEPLOYMENT_TARGET ${MIN_IOS})
if(NOT PORT STREQUAL "openssl")
  set(VCPKG_C_FLAGS "-ffile-prefix-map=${VCPKG_ROOT}=/vcpkg -ffile-prefix-map=${VCPKG_ROOT_REAL}=/vcpkg -fdebug-prefix-map=${VCPKG_ROOT}=/vcpkg -fdebug-prefix-map=${VCPKG_ROOT_REAL}=/vcpkg")
  set(VCPKG_CXX_FLAGS "-ffile-prefix-map=${VCPKG_ROOT}=/vcpkg -ffile-prefix-map=${VCPKG_ROOT_REAL}=/vcpkg -fdebug-prefix-map=${VCPKG_ROOT}=/vcpkg -fdebug-prefix-map=${VCPKG_ROOT_REAL}=/vcpkg")
endif()
EOF

PREFIX_MAP="-ffile-prefix-map=$ROOT=/rewindbox -ffile-prefix-map=$SOURCE=/hinoki -ffile-prefix-map=$BUILD=/build -fdebug-prefix-map=$ROOT=/rewindbox -fdebug-prefix-map=$SOURCE=/hinoki -fdebug-prefix-map=$BUILD=/build"
CCACHE_ARGS=()
if [[ "${HINOKI_CCACHE:-0}" = "1" ]] && command -v ccache >/dev/null 2>&1; then
  CCACHE_ARGS=(
    -DCMAKE_C_COMPILER_LAUNCHER=ccache
    -DCMAKE_CXX_COMPILER_LAUNCHER=ccache
    -DCMAKE_OBJC_COMPILER_LAUNCHER=ccache
    -DCMAKE_OBJCXX_COMPILER_LAUNCHER=ccache
  )
fi

cmake -S "$SOURCE" -B "$BUILD/ios" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_SYSTEM_NAME=iOS \
  -DCMAKE_SYSTEM_PROCESSOR=arm64 \
  -DCMAKE_OSX_SYSROOT=iphoneos \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_IOS" \
  -DCMAKE_TOOLCHAIN_FILE="$VCPKG_ROOT/scripts/buildsystems/vcpkg.cmake" \
  -DVCPKG_TARGET_TRIPLET=arm64-ios \
  -DVCPKG_OVERLAY_TRIPLETS="$BUILD/triplets" \
  -DVCPKG_INSTALLED_DIR="$VCPKG_INSTALLED" \
  -DCMAKE_C_FLAGS="$PREFIX_MAP" \
  -DCMAKE_CXX_FLAGS="$PREFIX_MAP" \
  -DCMAKE_OBJC_FLAGS="$PREFIX_MAP" \
  -DCMAKE_OBJCXX_FLAGS="$PREFIX_MAP" \
  -DUSE_LTO=NEVER \
  -DCMAKE_DISABLE_PRECOMPILE_HEADERS=ON \
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DNEO_HINOKI_EMBEDDED_CORE=ON \
  -DNEO_HINOKI_TARGET_CMAKE="$ROOT/packages/hinoki_internal_bridge/core/target.cmake" \
  -DNEO_HINOKI_ADAPTER_DIR="$ROOT/packages/hinoki_internal_bridge" \
  -DNEO_HINOKI_NOTICES_FILE="$ROOT/assets/legal/hinoki/THIRD_PARTY_NOTICES.txt" \
  -DNEO_HINOKI_SOURCE_REVISION="$REVISION" \
  "${CCACHE_ARGS[@]}"

cmake --build "$BUILD/ios" --target HinokiCore -j "$(sysctl -n hw.ncpu)"

python3 "$ROOT/build-utils/hinoki/verify_core.py" "$BUILD/ios" "$DIST"
