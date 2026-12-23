Pod::Spec.new do |s|
  s.name             = 'azahar_metal_internal_bridge'
  s.version          = '0.1.0'
  s.summary          = 'Lazy-loaded native Apple Metal Nintendo 3DS (Azahar) Core bridge for RewindBox.'
  s.description      = <<-DESC
Hosts AzaharMetalCore.framework, compiled from pinned Azahar 2127.0-rc5 sources
with RewindBox's native Apple Metal 3.0 renderer and CoreAudio sink behind a
versioned C ABI (AzaharMetalCoreABI.h). Zero Vulkan, MoltenVK, Libretro, or SDL2.
                       DESC
  s.homepage         = 'https://github.com/TarbleFR/RewindBox'
  s.license          = { :type => 'GPL-3.0-or-later' }
  s.author           = { 'RewindBox' => 'TarbleFR' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*'
  s.public_header_files = 'Classes/AzaharMetalInternalBridgePlugin.h'
  s.dependency 'Flutter'
  s.dependency 'rewind_translation'
  s.platform = :ios, '18.0'
  s.ios.deployment_target = '18.0'
  s.frameworks = 'UIKit', 'Foundation', 'GameController', 'QuartzCore', 'Security', 'CoreHaptics', 'AVFoundation', 'Metal'
  s.libraries = 'c++'
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'CLANG_CXX_LANGUAGE_STANDARD' => 'c++20',
    'CLANG_ENABLE_OBJC_ARC' => 'YES'
  }
end
