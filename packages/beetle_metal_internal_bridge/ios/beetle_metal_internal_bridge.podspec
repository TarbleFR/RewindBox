Pod::Spec.new do |s|
  s.name             = 'beetle_metal_internal_bridge'
  s.version          = '0.1.0'
  s.summary          = 'Lazy-loaded native Apple Metal PlayStation (Beetle PSX) Core bridge and Upscale Studio for RewindBox.'
  s.description      = <<-DESC
Hosts BeetleMetalCore.framework, compiled from pinned Beetle PSX (10e4b0c6 + Lot 30)
with RewindBox's native Apple Metal 3.0 GPU renderer, SMAA, FSR 1, HDR, MetalFX,
CoreAudio sink, and Upscale Studio (MetalFX + Core ML) behind a versioned MIT C ABI
(BeetleMetalCoreABI.h). Zero Vulkan, MoltenVK, OpenGL, or Libretro runtime.
                       DESC
  s.homepage         = 'https://github.com/TarbleFR/RewindBox'
  s.license          = { :type => 'GPL-3.0-or-later' }
  s.author           = { 'RewindBox' => 'TarbleFR' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*',
                       'ThirdParty/rcheevos/include/*.h',
                       'ThirdParty/rcheevos/src/**/*.{h,c}'
  s.public_header_files = 'Classes/BeetleMetalInternalBridgePlugin.h'
  s.preserve_paths   = 'ThirdParty/**/*'
  s.dependency 'Flutter'
  s.dependency 'achievement_translation'
  s.dependency 'neo_cheat_catalog'
  s.dependency 'neo_shader_kit'
  s.dependency 'retro_achievements_session'
  s.dependency 'rewind_translation'
  s.platform = :ios, '18.0'
  s.ios.deployment_target = '18.0'
  s.frameworks = 'UIKit', 'Foundation', 'GameController', 'QuartzCore', 'Security', 'CoreHaptics', 'AVFoundation', 'Metal', 'CoreML', 'CoreImage', 'ImageIO', 'CoreGraphics', 'UniformTypeIdentifiers'
  s.weak_frameworks = 'MetalFX', 'Vision'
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
