#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SOURCE="${1:?Expected upstream checkout}"
SOURCE="$(cd "$SOURCE" && pwd)"
BUILD="$ROOT/build/armsx2-core"
REVISION="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["revision"])' "$ROOT/build-utils/armsx2/source.json")"
mkdir -p "$BUILD" "$ROOT/dist/armsx2"
if [[ "${ARMSX2_BUILD_ONLY:-false}" != true ]]; then
  python3 "$ROOT/test/armsx2_vm_shutdown_test.py" --upstream "$SOURCE"
  python3 "$ROOT/test/armsx2_bios_hacks_test.py" --upstream "$SOURCE"
  python3 "$ROOT/test/armsx2_save_state_test.py" --upstream "$SOURCE"
fi
python3 "$ROOT/build-utils/armsx2/prepare_source.py" "$SOURCE"
python3 "$ROOT/test/armsx2_core_build_test.py" --upstream "$SOURCE"

# Fetch pinned shaderc third-party dependencies outside $SOURCE so the upstream
# checkout retains only neostation-core.patch modifications. Revisions match
# platforms/android/app/src/main/cpp/3rdparty/shaderc/DEPS verbatim.
SHADERC_DEPS="$BUILD/shaderc-deps"
mkdir -p "$SHADERC_DEPS"
fetch_shaderc_dep() {
  local name="$1" url="$2" rev="$3"
  local dest="$SHADERC_DEPS/$name"
  if [[ -d "$dest/.git" ]] && [[ "$(git -C "$dest" rev-parse HEAD 2>/dev/null || true)" == "$rev" ]]; then
    return 0
  fi
  rm -rf "$dest"
  mkdir -p "$dest"
  git -C "$dest" init -q
  git -C "$dest" remote add origin "$url"
  git -C "$dest" fetch --depth 1 origin "$rev"
  git -C "$dest" checkout -q --detach FETCH_HEAD
}
fetch_shaderc_dep spirv-headers https://github.com/KhronosGroup/SPIRV-Headers.git 465055f6c9128772e20082e893d974146acf7a02
fetch_shaderc_dep spirv-tools https://github.com/KhronosGroup/SPIRV-Tools.git e4bceacf59fdfe742047e94e41ef65a48999a0dd
fetch_shaderc_dep glslang https://github.com/KhronosGroup/glslang.git 09c541ee5b22bbac307987b50d86ec2b4f683d75

# Make the native artifact independent from GitHub runner/workspace paths.
# These flags cover normal debug/source records and __FILE__-style macro paths
# across the upstream C/C++/Objective-C/Objective-C++ objects linked into Core.
PREFIX_MAP_FLAGS="-ffile-prefix-map=$ROOT=/neostation -fdebug-prefix-map=$ROOT=/neostation -fmacro-prefix-map=$ROOT=/neostation -ffile-prefix-map=$SOURCE=/armsx2 -fdebug-prefix-map=$SOURCE=/armsx2 -fmacro-prefix-map=$SOURCE=/armsx2 -ffile-prefix-map=$BUILD=/build -fdebug-prefix-map=$BUILD=/build -fmacro-prefix-map=$BUILD=/build"


# librashader is compiled by cargo outside CMake's compiler flag propagation.
# Apply the same path policy to Rust and the C/C++ objects built by its crates.
export RUSTFLAGS="${RUSTFLAGS:-} --remap-path-prefix=$ROOT=/neostation --remap-path-prefix=$SOURCE=/armsx2 --remap-path-prefix=$BUILD=/build --remap-path-prefix=$HOME/.cargo=/cargo --remap-path-prefix=$HOME/.rustup=/rust-toolchain"
export CFLAGS="${CFLAGS:-} $PREFIX_MAP_FLAGS -ffile-prefix-map=$HOME/.cargo=/cargo -fdebug-prefix-map=$HOME/.cargo=/cargo -fmacro-prefix-map=$HOME/.cargo=/cargo"
export CXXFLAGS="${CXXFLAGS:-} $PREFIX_MAP_FLAGS -ffile-prefix-map=$HOME/.cargo=/cargo -fdebug-prefix-map=$HOME/.cargo=/cargo -fmacro-prefix-map=$HOME/.cargo=/cargo"

cmake -S "$SOURCE/platforms/ios" -B "$BUILD" -G Xcode \
  -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_C_FLAGS="$PREFIX_MAP_FLAGS" \
  -DCMAKE_CXX_FLAGS="$PREFIX_MAP_FLAGS" \
  -DCMAKE_OBJC_FLAGS="$PREFIX_MAP_FLAGS" \
  -DCMAKE_OBJCXX_FLAGS="$PREFIX_MAP_FLAGS" \
  -DARMSX2_IOS_DEPLOYMENT_TARGET=18.0 -DARMSX2_REAL_DEVICE=ON -DLTO_PCSX2_CORE=OFF \
  -DNEO_ARMSX2_ADAPTER_DIR="$ROOT/packages/armsx2_internal_bridge" \
  -DNEO_ARMSX2_SOURCE_REVISION="$REVISION" \
  -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO \
  -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_REQUIRED=NO \
  2>&1 | tee "$BUILD/configure.log"
cmake --build "$BUILD" --config Release --target ARMSX2Core -- \
  -sdk iphoneos -jobs 4 CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  COMPILER_INDEX_STORE_ENABLE=NO \
  2>&1 | tee "$BUILD/compile.log"
python3 "$ROOT/build-utils/armsx2/verify_core.py" "$BUILD" "$ROOT/dist/armsx2" "$SOURCE"
