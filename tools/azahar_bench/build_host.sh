#!/bin/bash
# build_host.sh SRC BUILD : Linux host build of azahar_libretro for the work harness.
# SRC is the pinned rc5 archive with native/azahar/rewindbox-jit.patch applied (keep its .git
# outside the tree: the source's CMake checks submodules when SRC/.git/objects exists).
# Same glslang option as the iOS recipe (ENABLE_OPT=OFF); system OpenSSL instead of the bundled
# LibreSSL (HTTP services only, not used by the harness); no OpenGL, LTO or precompiled headers.
set -e
SRC=$1; BUILD=$2
cmake -S "$SRC" -B "$BUILD" -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_COMPILER=clang \
  -DCMAKE_CXX_COMPILER=clang++ -DENABLE_LIBRETRO=ON -DENABLE_OPENGL=OFF -DENABLE_VULKAN=ON \
  -DENABLE_TESTS=OFF -DCITRA_USE_PRECOMPILED_HEADERS=OFF -DENABLE_LTO=OFF -DENABLE_OPT=OFF \
  -DUSE_SYSTEM_OPENSSL=ON -DCMAKE_EXPORT_COMPILE_COMMANDS=ON
ninja -C "$BUILD" citra_libretro
