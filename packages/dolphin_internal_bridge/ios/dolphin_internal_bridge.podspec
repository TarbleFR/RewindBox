Pod::Spec.new do |s|
  s.name             = 'dolphin_internal_bridge'
  s.version          = '0.1.0'
  s.summary          = 'Isolated in-process Dolphin Core bridge for RewindBox.'
  s.description      = <<-DESC
Links the pinned arm64 iOS Dolphin Core into NeoStation and exposes only the
GameCube/Wii runtime, Metal surface, lifecycle, and Dolphin-specific StikJIT
legacy gate. It does not replace or modify other emulator integrations.
                       DESC
  s.homepage         = 'https://github.com/TarbleFR/RewindBox'
  s.license          = { :type => 'GPL-3.0' }
  s.author           = { 'RewindBox' => 'TarbleFR' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*'
  s.private_header_files = 'Classes/DolphinCrashJournal.h', 'Classes/DolphinRecordingTimeline.h', 'Classes/NeoCheat*.h', 'Classes/NeoUnified*.h', 'Classes/*ManualCheatEditor.h', 'Classes/DOLCheatCatalogue.h', 'Classes/DolphinDisplayTrial.h', 'Classes/DolphinPacingLabels.h', 'Classes/DolphinPhoneShakeLabels.h', 'Classes/DolphinPhoneShakePreferences.h', 'Classes/DolphinExternalDisplayLayout.h', 'Classes/DolphinExternalDisplay.h', 'Classes/DOLTexture*.h', 'Classes/DOLShader*.h', 'Classes/TouchController/DolphinPhoneShakeBinding.h', 'Classes/TouchController/DolphinPhoneShakeRouting.h', 'Classes/TouchController/DolphinShakeAssignment.h', 'Classes/TouchController/DolphinControllerProfiles.h', 'Classes/DOLTouchLayout.h', 'Classes/DOLMetalFXCapabilities.h', 'Classes/RBLiveDiagnosticJournal.h'
  s.resources        = 'TouchResources/*'
  s.vendored_frameworks = 'Frameworks/DolphinCore.framework'
  s.dependency 'Flutter'
  s.dependency 'achievement_translation'
  s.dependency 'rewind_translation'
  s.dependency 'retro_achievements_session'
  s.dependency 'neo_cheat_catalog'
  s.dependency 'stikjit_bridge'
  # Build 447: the session's Metal view is a NeoExternalRenderHost of the
  # external-display coordinator (AirPlay / adapter window), and the in-game
  # Display row reads the global external-display preference.
  s.dependency 'external_display'
  # Build 450: Display › Post-processing effect (DOLShaderSettings) parses,
  # translates and compiles Dolphin post-processing shaders with the shared
  # shader kit, and reads its catalog of Dolphin's official shaders.
  s.dependency 'neo_shader_kit'
  # Build 484: stored touch layouts, on-screen editor and controller policy
  # shared with ARMSX2 and RPCS3 (DOLTouchLayout.mm).
  s.dependency 'neo_touch_layout'
  s.platform = :ios, '18.0'
  s.ios.deployment_target = '18.0'
  s.swift_version = '5.0'
  s.frameworks = 'CoreMotion', 'UniformTypeIdentifiers', 'UIKit', 'Metal', 'MetalKit', 'QuartzCore', 'Security', 'AVFoundation', 'AudioToolbox', 'GameController', 'ReplayKit', 'CoreImage', 'VideoToolbox', 'CoreMedia', 'CoreVideo'
  s.libraries = 'c++', 'z', 'bz2', 'iconv', 'compression'
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'CLANG_CXX_LANGUAGE_STANDARD' => 'c++20',
    # CocoaPods exposes the vendored dynamic framework to consumers, but the
    # bridge's own dynamic target must also link the actual Dolphin C ABI.
    # Keep this target-local; do not add the core to any other emulator pod.
    'OTHER_LDFLAGS' => '$(inherited) -ObjC -framework DolphinCore'
  }
end
