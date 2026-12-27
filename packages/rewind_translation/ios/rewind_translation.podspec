Pod::Spec.new do |s|
  s.name             = 'rewind_translation'
  s.version          = '0.1.0'
  s.summary          = 'Universal on-device real-time game OCR and translation for RewindBox.'
  s.description      = 'Centralized Apple Vision OCR and Apple Translation real-time overlay module shared by all RewindBox emulation engines.'
  s.homepage         = 'https://github.com/TarbleFR/RewindBox'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'RewindBox' => 'noreply@rewindbox.local' }
  s.source           = { :path => '.' }
  # Do not set s.static_framework = true: every embedded engine bridge pod
  # (libretro, dolphin, rpcs3, armsx2, melonx, s2arm, xenia) links against this
  # shared dynamic framework so singletons, caches, and Apple Translation host
  # windows stay unique across the process.
  s.source_files        = 'Classes/**/*.{h,m,swift}'
  s.public_header_files = 'Classes/Public/RewindTranslation.h'
  s.dependency 'Flutter'
  s.platform      = :ios, '18.0'
  s.swift_version = '6.0'
  s.frameworks    = 'Foundation', 'UIKit', 'SwiftUI', 'Vision', 'Translation', 'NaturalLanguage', 'Metal', 'MetalPerformanceShaders', 'CoreGraphics', 'CoreVideo', 'CoreMedia', 'CoreImage', 'VideoToolbox', 'QuartzCore', 'CryptoKit', 'ReplayKit', 'AVFoundation', 'AudioToolbox'
  s.libraries     = 'sqlite3'
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'SWIFT_STRICT_CONCURRENCY' => 'complete'
  }
end
