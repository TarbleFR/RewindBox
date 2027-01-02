# SPDX-License-Identifier: GPL-2.0-or-later
# RewindBox embedded Hinoki (Vita3K) PS Vita Core.
# Included at the end of vita3k/CMakeLists.txt when NEO_HINOKI_EMBEDDED_CORE is ON,
# replacing ios/ios_target.cmake and ios/ios_bundle.cmake. Excludes Hinoki's SwiftUI
# UI, Azahar 3DS core, Eden Switch core, and V3KRamHelper.appex.
if(NOT NEO_HINOKI_SOURCE_REVISION MATCHES "^[0-9a-f]+$")
  message(FATAL_ERROR "NEO_HINOKI_SOURCE_REVISION (the pinned Hinoki commit) is required")
endif()
if(NOT NEO_HINOKI_ADAPTER_DIR)
  message(FATAL_ERROR "NEO_HINOKI_ADAPTER_DIR is required")
endif()

add_library(HinokiCore SHARED
  "${NEO_HINOKI_ADAPTER_DIR}/core/HinokiCore.cpp"
  "${NEO_HINOKI_ADAPTER_DIR}/core/HinokiCoreApple.mm"
  "${NEO_HINOKI_ADAPTER_DIR}/core/HinokiCoreApple.h"
  "${NEO_HINOKI_ADAPTER_DIR}/core/HinokiIrInterpreter.cpp"
  "${NEO_HINOKI_ADAPTER_DIR}/core/HinokiIrInterpreter.h"
  "${NEO_HINOKI_ADAPTER_DIR}/core/NeoHinokiFrameHost.mm"
  "${NEO_HINOKI_ADAPTER_DIR}/core/NeoHinokiFrameHost.h"
  ios/controls/virtual_pad.cpp
  ios/controls/virtual_pad.h
  ios/jit/ios_jit.cpp
  ios/jit/ios_jit.h
  ios/crash_report.cpp
  ios/crash_report.h
  interface.cpp
  performance.cpp
)

set_source_files_properties(
  "${NEO_HINOKI_ADAPTER_DIR}/core/HinokiCoreApple.mm"
  "${NEO_HINOKI_ADAPTER_DIR}/core/NeoHinokiFrameHost.mm"
  PROPERTIES COMPILE_OPTIONS "-fobjc-arc;-fexceptions"
)

target_compile_definitions(HinokiCore PRIVATE
  NEO_HINOKI_EMBEDDED_CORE=1
  NEO_HINOKI_SOURCE_REVISION="${NEO_HINOKI_SOURCE_REVISION}"
  VITA3K_PLATFORM_IOS=1
)

# Ensure vita3k/renderer/src/metal/present.mm compiles the NeoHinokiNotifyGuestSwap hook.
target_compile_definitions(renderer PRIVATE NEO_HINOKI_EMBEDDED_CORE=1)

target_include_directories(HinokiCore PRIVATE
  "${CMAKE_CURRENT_SOURCE_DIR}"
  "${NEO_HINOKI_ADAPTER_DIR}/core"
  "${NEO_HINOKI_ADAPTER_DIR}/ios/Classes"
)

target_link_libraries(HinokiCore PRIVATE
  app audio compat config cpu ctrl dialog display emuenv features gdbstub gxm
  ime io kernel lang mem miniz module modules motion net ngs nids np overlay
  packages patch psvpfsparser regmgr renderer rtc savestate shader threads
  touch util vkutil
  dynarmic
  merry::mcl
  Boost::boost
  SDL3::SDL3
  pugixml::pugixml
  moltenvk_static
  codec
  crypto
  "-framework Foundation"
  "-framework UIKit"
  "-framework Metal"
  "-framework MetalFX"
  "-framework QuartzCore"
  "-framework IOSurface"
  "-framework CoreGraphics"
  "-framework AVFoundation"
  "-framework AudioToolbox"
  "-framework CoreAudio"
  "-framework CoreMedia"
  "-framework CoreVideo"
  "-framework VideoToolbox"
  "-framework CoreMotion"
  "-framework GameController"
  "-framework Security"
)

get_filename_component(NEO_HINOKI_WORKSPACE_DIR "${NEO_HINOKI_ADAPTER_DIR}/../.." ABSOLUTE)
target_link_options(HinokiCore PRIVATE
  "-Wl,-exported_symbols_list,${NEO_HINOKI_ADAPTER_DIR}/core/exports.txt"
  "-Wl,-S"
  "-Wl,-oso_prefix,${NEO_HINOKI_WORKSPACE_DIR}/"
)

set_target_properties(HinokiCore PROPERTIES
  FRAMEWORK TRUE
  OUTPUT_NAME HinokiCore
  MACOSX_FRAMEWORK_IDENTIFIER com.neogamelab.neostation.HinokiCore
  MACOSX_FRAMEWORK_SHORT_VERSION_STRING "3.0.0"
  MACOSX_FRAMEWORK_BUNDLE_VERSION "1"
  XCODE_ATTRIBUTE_PRODUCT_BUNDLE_IDENTIFIER com.neogamelab.neostation.HinokiCore
  XCODE_ATTRIBUTE_IPHONEOS_DEPLOYMENT_TARGET "18.0"
  XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED NO
  XCODE_ATTRIBUTE_CODE_SIGNING_REQUIRED NO
  BUILD_WITH_INSTALL_NAME_DIR TRUE
  INSTALL_NAME_DIR "@rpath"
  SKIP_BUILD_RPATH TRUE
)

add_custom_command(TARGET HinokiCore POST_BUILD
  COMMAND "${CMAKE_COMMAND}" -E copy_directory
          "${CMAKE_SOURCE_DIR}/data" "$<TARGET_BUNDLE_DIR:HinokiCore>/data"
  COMMAND "${CMAKE_COMMAND}" -E make_directory
          "$<TARGET_BUNDLE_DIR:HinokiCore>/data/fonts"
  COMMAND "${CMAKE_COMMAND}" -E copy_if_different
          "${NEO_HINOKI_WORKSPACE_DIR}/tools/skins/fonts/DejaVuSans.ttf"
          "$<TARGET_BUNDLE_DIR:HinokiCore>/data/fonts/DejaVuSans.ttf"
  COMMAND "${CMAKE_COMMAND}" -E copy_if_different
          "${NEO_HINOKI_WORKSPACE_DIR}/tools/skins/fonts/DejaVu-notices.txt"
          "$<TARGET_BUNDLE_DIR:HinokiCore>/data/fonts/DejaVu-notices.txt"
  COMMAND "${CMAKE_COMMAND}" -E copy_directory
          "${CMAKE_CURRENT_SOURCE_DIR}/icons" "$<TARGET_BUNDLE_DIR:HinokiCore>/icons"
  COMMAND "${CMAKE_COMMAND}" -E copy_directory
          "${CMAKE_CURRENT_SOURCE_DIR}/shaders-builtin" "$<TARGET_BUNDLE_DIR:HinokiCore>/shaders-builtin"
  COMMAND "${CMAKE_COMMAND}" -E copy_if_different
          "${CMAKE_SOURCE_DIR}/COPYING.txt" "$<TARGET_BUNDLE_DIR:HinokiCore>/LICENSE.txt"
  COMMAND "${CMAKE_COMMAND}" -E copy_if_different
          "${NEO_HINOKI_NOTICES_FILE}" "$<TARGET_BUNDLE_DIR:HinokiCore>/THIRD_PARTY_NOTICES.txt"
  COMMENT "Copying PS Vita runtime assets and GPL notices into HinokiCore.framework"
  VERBATIM
)
