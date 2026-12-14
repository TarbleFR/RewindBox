# Copyright 2026 RewindBox / Azahar Emulator Project
# Licensed under GPLv3 or any later version.
#
# Builds AzaharMetalCore.framework (iOS arm64) from Azahar 2127.0-rc5 + RewindBox's
# native Apple Metal backend + CoreAudio sink + dual-mapped Dynarmic/FastInterp CPU.
# Zero Vulkan, zero MoltenVK, zero Libretro, zero SDL2.

if(NOT DEFINED NEO_AZAHAR_METAL_ADAPTER_DIR)
    message(FATAL_ERROR "NEO_AZAHAR_METAL_ADAPTER_DIR must be set")
endif()
if(NOT DEFINED NEO_AZAHAR_METAL_ABI_DIR)
    message(FATAL_ERROR "NEO_AZAHAR_METAL_ABI_DIR must be set")
endif()
if(NOT DEFINED NEO_AZAHAR_METAL_METALLIB)
    message(FATAL_ERROR "NEO_AZAHAR_METAL_METALLIB (compiled default.metallib) must be set")
endif()

add_library(AzaharMetalCore SHARED
    "${NEO_AZAHAR_METAL_ADAPTER_DIR}/core/AzaharMetalCore.mm"
)

set_property(SOURCE "${NEO_AZAHAR_METAL_ADAPTER_DIR}/core/AzaharMetalCore.mm"
    APPEND PROPERTY COMPILE_OPTIONS "-fobjc-arc")

target_compile_definitions(AzaharMetalCore PRIVATE
    ENABLE_METAL=1
    HAVE_COREAUDIO=1
    NEO_AZAHAR_METAL_SOURCE_REVISION="${NEO_AZAHAR_METAL_SOURCE_REVISION}"
)

target_include_directories(AzaharMetalCore PRIVATE
    "${NEO_AZAHAR_METAL_ABI_DIR}"
    "${PROJECT_SOURCE_DIR}/src"
)

target_link_libraries(AzaharMetalCore PRIVATE
    citra_common
    citra_core
    video_core
    audio_core
    input_common
    network
    oaknut
    tsl::robin_map
    "-lz"
    "-framework AudioToolbox"
    "-framework AVFoundation"
    "-framework CoreAudio"
    "-framework CoreFoundation"
    "-framework CoreGraphics"
    "-framework Foundation"
    "-framework Metal"
    "-weak_framework MetalFX"
    "-framework QuartzCore"
    "-framework UIKit"
)

target_link_options(AzaharMetalCore PRIVATE
    "-Wl,-exported_symbols_list,${NEO_AZAHAR_METAL_ADAPTER_DIR}/core/exports.txt"
    "-Wl,-S"
)

set_target_properties(AzaharMetalCore PROPERTIES
    FRAMEWORK TRUE
    FRAMEWORK_VERSION A
    OUTPUT_NAME AzaharMetalCore
    MACOSX_FRAMEWORK_IDENTIFIER com.neogamelab.neostation.AzaharMetalCore
    MACOSX_FRAMEWORK_SHORT_VERSION_STRING "1.0"
    MACOSX_FRAMEWORK_BUNDLE_VERSION "1"
    XCODE_ATTRIBUTE_PRODUCT_BUNDLE_IDENTIFIER com.neogamelab.neostation.AzaharMetalCore
    XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED NO
    XCODE_ATTRIBUTE_CODE_SIGNING_REQUIRED NO
    BUILD_WITH_INSTALL_NAME_DIR TRUE
    INSTALL_NAME_DIR "@rpath"
    SKIP_BUILD_RPATH TRUE
)

# Bundle precompiled default.metallib and GPLv3 license notice inside AzaharMetalCore.framework
add_custom_command(TARGET AzaharMetalCore POST_BUILD
    COMMAND "${CMAKE_COMMAND}" -E copy_if_different
            "${NEO_AZAHAR_METAL_METALLIB}"
            "$<TARGET_BUNDLE_DIR:AzaharMetalCore>/default.metallib"
    COMMAND "${CMAKE_COMMAND}" -E copy_if_different
            "${NEO_AZAHAR_METAL_LICENSE}"
            "$<TARGET_BUNDLE_DIR:AzaharMetalCore>/LICENSE.txt"
    VERBATIM
)
