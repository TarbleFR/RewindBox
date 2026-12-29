Pod::Spec.new do |s|
  s.name             = 'mupen_metal_internal_bridge'
  s.version          = '0.1.0'
  s.summary          = 'Lazy-loaded native Apple Metal 4 Nintendo 64 (Mupen64Plus + GLideN64) Core bridge for RewindBox.'
  s.description      = <<-DESC
Hosts MupenMetalCore.framework, compiled from pinned Mupen64Plus-Next + GLideN64
sources with RewindBox's native Apple Metal 4 / Metal 3 RHI backend, MetalFX Spatial
Upscaling, MetalFX Frame Interpolation, dual-mapped 32 MiB W^X AArch64 JIT, and
CoreAudio sink behind a versioned C ABI (MupenMetalCoreABI.h). Zero OpenGL ES,
zero glsm, zero Vulkan, zero MoltenVK, and zero Libretro runtime.
                       DESC
  s.homepage         = 'https://github.com/TarbleFR/RewindBox'
  s.license          = { :type => 'GPL-2.0-or-later' }
  s.author           = { 'RewindBox' => 'TarbleFR' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*'
  s.public_header_files = 'Classes/MupenMetalInternalBridgePlugin.h'
  s.dependency 'Flutter'
  s.dependency 'achievement_translation'
  s.dependency 'external_display'
  s.dependency 'retro_achievements_session'
  s.dependency 'rewind_translation'
  s.platform = :ios, '18.0'
  s.ios.deployment_target = '18.0'
  s.frameworks = 'UIKit', 'Foundation', 'GameController', 'QuartzCore', 'Security', 'CoreHaptics', 'AVFoundation', 'AudioToolbox', 'Metal', 'CoreGraphics'
  s.weak_frameworks = 'MetalFX'
  s.libraries = 'c++', 'z'
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'CLANG_CXX_LANGUAGE_STANDARD' => 'c++20',
    'CLANG_ENABLE_OBJC_ARC' => 'YES',
    'OTHER_LDFLAGS' => '$(inherited) -ObjC'
  }
end
