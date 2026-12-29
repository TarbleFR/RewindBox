Pod::Spec.new do |s|
  s.name             = 'hinoki_internal_bridge'
  s.version          = '0.1.0'
  s.summary          = 'Lazy-loaded embedded Hinoki (Vita3K) PS Vita Core bridge for RewindBox.'
  s.description      = <<-DESC
Hosts HinokiCore.framework, built from pinned oledz-i/Hinoki (PS Vita core,
native Metal renderer + Vulkan/MoltenVK fallback, Dynarmic ARM64 JIT with
Tsubomi/Hinoki iOS 26/TXM pool), behind a versioned C ABI (HinokiCoreABI.h).
Excludes Hinoki's SwiftUI app, Azahar 3DS core, Eden Switch core, and RAM helper.
                       DESC
  s.homepage         = 'https://github.com/TarbleFR/RewindBox'
  s.license          = { :type => 'GPL-2.0-or-later' }
  s.author           = { 'RewindBox' => 'TarbleFR' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*'
  s.public_header_files = 'Classes/HinokiInternalBridgePlugin.h'
  s.dependency 'Flutter'
  s.dependency 'neo_touch_layout'
  s.dependency 'rewind_translation'
  s.platform = :ios, '18.0'
  s.ios.deployment_target = '18.0'
  s.frameworks = 'UIKit', 'Foundation', 'GameController', 'QuartzCore', 'Security', 'CoreHaptics', 'Metal', 'AVFoundation', 'UniformTypeIdentifiers'
  s.libraries = 'c++'
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'CLANG_CXX_LANGUAGE_STANDARD' => 'c++20',
    'CLANG_ENABLE_OBJC_ARC' => 'YES'
  }
end
