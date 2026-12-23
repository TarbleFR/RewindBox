Pod::Spec.new do |s|
  s.name             = 'desmume_metal_internal_bridge'
  s.version          = '0.1.0'
  s.summary          = 'Lazy-loaded native Apple Metal 4 Nintendo DS (DeSmuME) Core bridge for RewindBox.'
  s.description      = <<-DESC
Hosts DesmumeMetalCore.framework, compiled from pinned DeSmuME sources with
RewindBox's native Apple Metal 4 3D renderer, MetalFX Spatial Upscaling,
MetalFX Frame Interpolation, and CoreAudio sink behind a versioned C ABI
(DesmumeMetalCoreABI.h). Zero OpenGL, Vulkan, MoltenVK, or Libretro runtime.
                       DESC
  s.homepage         = 'https://github.com/TarbleFR/RewindBox'
  s.license          = { :type => 'GPL-3.0-or-later' }
  s.author           = { 'RewindBox' => 'TarbleFR' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*',
                       'ThirdParty/rcheevos/include/*.h',
                       'ThirdParty/rcheevos/src/**/*.{h,c}'
  s.public_header_files = 'Classes/DesmumeMetalInternalBridgePlugin.h'
  s.preserve_paths   = 'ThirdParty/**/*'
  s.dependency 'Flutter'
  s.dependency 'achievement_translation'
  s.dependency 'external_display'
  s.dependency 'neo_cheat_catalog'
  s.dependency 'retro_achievements_session'
  s.dependency 'rewind_translation'
  s.platform = :ios, '18.0'
  s.ios.deployment_target = '18.0'
  s.frameworks = 'UIKit', 'Foundation', 'GameController', 'QuartzCore', 'Security', 'CoreHaptics', 'AVFoundation', 'Metal', 'CoreGraphics', 'UniformTypeIdentifiers'
  s.weak_frameworks = 'MetalFX'
  s.libraries = 'c++', 'z'
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'CLANG_CXX_LANGUAGE_STANDARD' => 'c++20',
    'CLANG_ENABLE_OBJC_ARC' => 'YES',
    'HEADER_SEARCH_PATHS' => '$(inherited) "${PODS_TARGET_SRCROOT}/ThirdParty/rcheevos/include" ' \
                             '"${PODS_TARGET_SRCROOT}/ThirdParty/rcheevos/src"',
    'GCC_PREPROCESSOR_DEFINITIONS' => '$(inherited) RC_CLIENT_SUPPORTS_HASH=1',
    'OTHER_LDFLAGS' => '$(inherited) -ObjC'
  }
end
