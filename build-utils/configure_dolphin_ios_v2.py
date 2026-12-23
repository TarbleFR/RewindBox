#!/usr/bin/env python3
"""Idempotent configuration of the generated iOS host and Dolphin-only helper."""
from __future__ import annotations

import os
import plistlib
import re
import shutil
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
IOS = ROOT / 'ios'
RUNNER = IOS / 'Runner'
HELPER = IOS / 'DolphinJITHelper'


def write_plist(path: Path, payload: dict) -> None:
    path.write_bytes(plistlib.dumps(payload, fmt=plistlib.FMT_XML, sort_keys=False))


def configure_info_plist() -> None:
    path = RUNNER / 'Info.plist'
    payload = plistlib.loads(path.read_bytes())
    from dolphin_motion_localizations import STRINGS
    payload['NSMotionUsageDescription'] = STRINGS['en']['usage']
    payload['UIFileSharingEnabled'] = True
    payload['LSSupportsOpeningDocumentsInPlace'] = True
    # The share sheet can offer Save Video. Add-only access is requested by iOS
    # only when the user selects that action; recording itself stays in Files.
    payload.setdefault('NSPhotoLibraryAddUsageDescription',
                       'Save the game recordings you choose to your photo library.')
    payload.setdefault('NSMicrophoneUsageDescription',
                       'Use the microphone in Nintendo DS games that require blowing or voice input.')
    # Match the established landscape host configuration. No audio, controller
    # or emulator-specific settings are changed here.
    orientations = ['UIInterfaceOrientationLandscapeLeft', 'UIInterfaceOrientationLandscapeRight']
    payload['UISupportedInterfaceOrientations'] = orientations
    payload['UISupportedInterfaceOrientations~ipad'] = orientations
    # Explicitly allow fluid resizing on iPhone Duo (SDK 27.1+) and iPad windowed modes.
    payload['UIRequiresFullScreen'] = False
    retired = {'dolphin', 'dolphinios', 'dolphin-emu', 'armsx2', 'melonx', 'atariemulator'}
    schemes = payload.get('LSApplicationQueriesSchemes', [])
    if not isinstance(schemes, list):
        raise SystemExit('Invalid existing LSApplicationQueriesSchemes; refusing to overwrite it')
    schemes = [value for value in schemes if not isinstance(value, str) or value.lower() not in retired]
    for required in ('retroarch', 'shortcuts'):
        if required not in schemes:
            schemes.append(required)
    payload['LSApplicationQueriesSchemes'] = schemes
    types = payload.get('CFBundleURLTypes', [])
    if not isinstance(types, list):
        raise SystemExit('Invalid existing CFBundleURLTypes; refusing to overwrite it')
    for entry in types:
        if isinstance(entry, dict) and isinstance(entry.get('CFBundleURLSchemes'), list):
            entry['CFBundleURLSchemes'] = [value for value in entry['CFBundleURLSchemes']
                if not isinstance(value, str) or value.lower() not in retired]
    if not any(isinstance(entry, dict) and 'neostation' in entry.get('CFBundleURLSchemes', []) for entry in types):
        types.append({'CFBundleURLName': 'com.neogamelab.neostation', 'CFBundleURLSchemes': ['neostation']})
    google_client_id = _resolve_google_drive_client_id()
    if google_client_id:
        prefix = google_client_id[:-len('.apps.googleusercontent.com')]
        google_scheme = f'com.googleusercontent.apps.{prefix}'
        if not any(
            isinstance(entry, dict)
            and google_scheme in entry.get('CFBundleURLSchemes', [])
            for entry in types
        ):
            types.append({
                'CFBundleURLName': 'com.rewindbox.google-drive-oauth',
                'CFBundleURLSchemes': [google_scheme],
            })
    payload['CFBundleURLTypes'] = types
    write_plist(path, payload)


def _resolve_google_drive_client_id() -> str:
    import os
    import re
    suffix = '.apps.googleusercontent.com'
    env_val = os.environ.get('REWINDBOX_GOOGLE_DRIVE_CLIENT_ID', '').strip()
    if env_val.endswith(suffix) and len(env_val) > len(suffix):
        return env_val
    service_file = ROOT / 'lib/services/rewindbox_google_drive_service.dart'
    if service_file.is_file():
        text = service_file.read_text(encoding='utf-8')
        match = re.search(
            r"REWINDBOX_GOOGLE_DRIVE_CLIENT_ID[\s\S]{0,120}?defaultValue:\s*'([^']+)'",
            text,
        )
        if match:
            val = match.group(1).strip()
            if val.endswith(suffix) and len(val) > len(suffix):
                return val
    return ''


def configure_entitlements() -> None:
    path = RUNNER / 'Runner.entitlements'
    # Never replace an existing malformed entitlement document with an empty
    # dictionary: that would silently remove capabilities of other engines.
    payload = plistlib.loads(path.read_bytes()) if path.is_file() else {}
    if not isinstance(payload, dict):
        raise SystemExit('Existing Runner entitlements are not a dictionary')
    payload['get-task-allow'] = True
    write_plist(path, payload)


def configure_helper_files() -> None:
    HELPER.mkdir(parents=True, exist_ok=True)
    for name in ('DolphinJITExtensionEntry.swift', 'Info.plist'):
        shutil.copy2(ROOT / 'native/dolphin_internal_helper' / name, HELPER / name)


def configure_podfile() -> None:
    path = IOS / 'Podfile'
    text = path.read_text(encoding='utf-8')
    text = re.sub(r"^\s*#?\s*platform\s+:ios,\s*'[^']+'\s*$", "platform :ios, '17.4'", text, count=1, flags=re.MULTILINE)
    block = """
# NeoStation-owned helper used only for Dolphin's legacy BRK #0x69 handshake.
target 'DolphinJITHelper' do
  use_frameworks!
  use_modular_headers!
  pod 'dolphin_jit_helper', :path => '../packages/dolphin_jit_helper/ios'
end

"""
    if "target 'DolphinJITHelper' do" not in text:
        anchor = 'post_install do |installer|'
        text = text.replace(anchor, block + anchor, 1) if anchor in text else text + '\n' + block
    else:
        # Only repair the dedicated helper stanza; never change Runner or the
        # linkage mode used by another existing emulator target.
        pattern = r"(?ms)^target 'DolphinJITHelper' do\n.*?^end$"
        matches = list(re.finditer(pattern, text))
        if len(matches) != 1:
            raise SystemExit('Expected exactly one DolphinJITHelper Podfile stanza')
        current = matches[0].group(0)
        if 'use_frameworks!' not in current:
            repaired = current.replace("target 'DolphinJITHelper' do\n", "target 'DolphinJITHelper' do\n  use_frameworks!\n", 1)
            text = text[:matches[0].start()] + repaired + text[matches[0].end():]
    path.write_text(text, encoding='utf-8')


def configure_flutter_xcconfigs() -> None:
    # Flutter's current scaffold can omit CocoaPods includes. Preserve the
    # Flutter base configuration; load the Pods settings before Generated so
    # PODS_ROOT and the [CP] file-list paths resolve in the generated host.
    for name, configuration in (('Debug', 'debug'), ('Release', 'release'), ('Profile', 'profile')):
        path = IOS / 'Flutter' / (name + '.xcconfig')
        if not path.is_file():
            if name == 'Profile':
                continue  # The standard Flutter Profile configuration reuses Release.
            raise SystemExit(f'Missing Flutter base configuration: {path}')
        text = path.read_text(encoding='utf-8')
        if not re.search(r'^\s*#include\??\s+"Generated\.xcconfig"', text, re.MULTILINE):
            raise SystemExit(f'Flutter Generated.xcconfig include missing: {path}')
        basename = 'Pods-Runner.' + configuration + '.xcconfig'
        includes = re.findall(r'^\s*#include\??\s+"([^"]+)"', text, re.MULTILINE)
        if any(value.endswith('/' + basename) for value in includes):
            continue
        include = '#include? "Pods/Target Support Files/Pods-Runner/' + basename + '"\n'
        path.write_text(include + text, encoding='utf-8')


def configure_xcode_project() -> None:
    ruby = r'''
require 'xcodeproj'
require 'json'

project_path = ARGV.fetch(0)
project = Xcodeproj::Project.open(project_path)
runner = project.targets.find { |target| target.name == 'Runner' }
raise 'Runner target not found' unless runner

# Capture all unrelated targets, including their configurations, phases and
# dependency graphs. Dolphin is not permitted to edit these existing targets.
def target_snapshot(target)
  {
    'target' => target.to_hash,
    'phases' => target.build_phases.map { |phase| [phase.to_hash, phase.files.map(&:to_hash)] },
    'configurations' => target.build_configurations.map(&:to_hash),
    'dependencies' => target.dependencies.map(&:to_hash)
  }
end
protected = project.targets.reject { |target| ['Runner', 'DolphinJITHelper'].include?(target.name) }
protected_before = protected.to_h { |target| [target.uuid, target_snapshot(target)] }
runner_phase_before = runner.build_phases.to_h { |phase| [phase.uuid, phase.to_hash] }

candidates = project.targets.select do |target|
  target.name == 'DolphinJITHelper' || target.product_reference&.path == 'DolphinJITHelper.appex' ||
    target.build_configurations.any? { |c| c.build_settings['PRODUCT_BUNDLE_IDENTIFIER'] == 'com.neogamelab.neostation.dolphinjithelper' }
end
if candidates.length > 1
  raise "Ambiguous helper identity: #{candidates.map { |t| [t.name, t.product_type, t.product_reference&.path] }.inspect}"
end
helper = candidates.first
if helper && helper.name != 'DolphinJITHelper'
  raise "Helper product belongs to unexpected target #{helper.name}; refusing a duplicate target"
end
# Initial scaffolding has no helper. Repeated configuration must find exactly
# this target; an existing mismatched identity is never silently replaced.
helper ||= project.new_target(:app_extension, 'DolphinJITHelper', :ios, '17.4')
expected_type = 'com.apple.product-type.app-extension'
unless helper.product_type == expected_type && helper.product_reference
  raise "Expected DolphinJITHelper app-extension; targets=#{project.targets.map { |t| [t.name, t.product_type] }.inspect}"
end
unless helper.product_reference.path == 'DolphinJITHelper.appex'
  raise "Unexpected helper product #{helper.product_reference.path.inspect}"
end
helper.build_configurations.each do |configuration|
  existing = configuration.build_settings['PRODUCT_BUNDLE_IDENTIFIER']
  if existing && existing != 'com.neogamelab.neostation.dolphinjithelper'
    raise "Unexpected helper bundle identifier #{existing.inspect}"
  end
end

phases = helper.build_phases.select { |phase| phase.is_a?(Xcodeproj::Project::Object::PBXFrameworksBuildPhase) }
raise "Helper has #{phases.length} Frameworks phases" if phases.length > 1
phase = phases.first
unless phase
  phase = project.new(Xcodeproj::Project::Object::PBXFrameworksBuildPhase)
  helper.build_phases << phase
end

# Link the helper to the SAME verified device binary that the existing host
# bridge embeds. Registering it as a second vendored CocoaPod makes CocoaPods
# reject Pods-Runner for duplicate StikJIT.xcframework names. There is no extra
# copy phase here and no change to the host's existing StikJIT integration.
stik_path = '../packages/stikjit_bridge/ios/Frameworks/StikJIT.xcframework/ios-arm64/StikJIT.framework'
framework_group = project.main_group.groups.find { |group| group.display_name == 'Frameworks' }
framework_group ||= project.main_group.new_group('Frameworks')
stik_ref = project.files.find { |file| file.path == stik_path && file.source_tree == 'SOURCE_ROOT' }
stik_ref ||= framework_group.new_file(stik_path, 'SOURCE_ROOT')
raise "StikJIT binary does not resolve: #{stik_ref.real_path}" unless File.file?(File.join(stik_ref.real_path, 'StikJIT'))
unless phase.files.any? { |file| file.file_ref == stik_ref }
  phase.add_file_reference(stik_ref, true)
end
references = phase.files.map(&:file_ref).compact
raise 'Duplicate framework references in helper' unless references.map(&:uuid).uniq.length == references.length
stik_count = references.count { |ref| ref.path.to_s.end_with?('StikJIT.framework') }
raise "Expected one StikJIT link reference in helper, found #{stik_count}" unless stik_count == 1

puts "xcodeproj.version=#{Xcodeproj::VERSION}"
puts "xcodeproj.path=#{Gem.loaded_specs.fetch('xcodeproj').full_gem_path}"
puts "helper.class=#{helper.class.name}"
puts "helper.name=#{helper.name}"
puts "helper.product_type=#{helper.product_type}"
puts "helper.product_reference=#{helper.product_reference.path}"
puts "helper.build_phases=#{helper.build_phases.map { |item| item.class.name }.join(',')}"
puts "helper.respond_to.frameworks_build_phase=#{helper.respond_to?(:frameworks_build_phase)}"
puts "helper.respond_to.frameworks_build_phases=#{helper.respond_to?(:frameworks_build_phases)}"
puts "helper.framework_phase=#{phase.uuid}"
puts "helper.stikjit.direct_references=#{stik_count}"
puts 'helper.stikjit.linkage=single host StikJIT binary; helper-only Frameworks reference and runpath'

helper_group = project.main_group.find_subpath('DolphinJITHelper', true)
helper_group.set_source_tree('<group>')
helper_group.path = 'DolphinJITHelper'
entry = helper_group.files.find { |file| file.path == 'DolphinJITExtensionEntry.swift' }
entry ||= helper_group.new_file('DolphinJITExtensionEntry.swift')
unless helper.source_build_phase.files.any? { |file| file.file_ref == entry }
  helper.source_build_phase.add_file_reference(entry, true)
end
raise "Helper source does not resolve: #{entry.real_path}" unless File.file?(entry.real_path)

helper.build_configurations.each do |configuration|
  settings = configuration.build_settings
  settings['APPLICATION_EXTENSION_API_ONLY'] = 'YES'
  settings['CLANG_ENABLE_MODULES'] = 'YES'
  settings['CODE_SIGN_STYLE'] = 'Automatic'
  settings['CURRENT_PROJECT_VERSION'] = ENV.fetch('BUILD_NUMBER', '194')
  settings['DEFINES_MODULE'] = 'YES'
  settings['ENABLE_USER_SCRIPT_SANDBOXING'] = 'NO'
  settings['GENERATE_INFOPLIST_FILE'] = 'NO'
  settings['INFOPLIST_FILE'] = 'DolphinJITHelper/Info.plist'
  settings['IPHONEOS_DEPLOYMENT_TARGET'] = '17.4'
  settings['FRAMEWORK_SEARCH_PATHS'] = ['$(inherited)', '$(PROJECT_DIR)/../packages/stikjit_bridge/ios/Frameworks/StikJIT.xcframework/ios-arm64']
  settings['LD_RUNPATH_SEARCH_PATHS'] = '$(inherited) @executable_path/Frameworks @executable_path/../../Frameworks'
  settings['MARKETING_VERSION'] = '1.0.0'
  settings['OTHER_LDFLAGS'] = '$(inherited) -ObjC -all_load'
  settings['PRODUCT_BUNDLE_IDENTIFIER'] = 'com.neogamelab.neostation.dolphinjithelper'
  settings['PRODUCT_MODULE_NAME'] = 'DolphinJITHelper'
  settings['PRODUCT_NAME'] = '$(TARGET_NAME)'
  settings['SKIP_INSTALL'] = 'YES'
  settings['SWIFT_VERSION'] = '5.0'
  settings['TARGETED_DEVICE_FAMILY'] = '1,2'
end
runner.build_configurations.each do |configuration|
  settings = configuration.build_settings
  settings['CODE_SIGN_ENTITLEMENTS'] = 'Runner/Runner.entitlements'
  settings['ENABLE_USER_SCRIPT_SANDBOXING'] = 'NO'
  settings['IPHONEOS_DEPLOYMENT_TARGET'] = '17.4'
end
unless runner.dependencies.any? { |dependency| dependency.target == helper }
  runner.add_dependency(helper)
end
embed = runner.copy_files_build_phases.find { |item| item.name == 'Embed App Extensions' }
embed ||= runner.new_copy_files_build_phase('Embed App Extensions')
embed.dst_subfolder_spec = '13'
unless embed.files.any? { |file| file.file_ref == helper.product_reference }
  embed.add_file_reference(helper.product_reference, true)
end
# Xcode processes the host Info.plist after copying its extensions. Flutter's
# Thin Binary phase consumes that plist, so appending the extension copy after
# Thin Binary / the CocoaPods scripts creates a dependency cycle. Place only
# this copy phase after Resources, retaining the order of every other phase.
other_phase_order = runner.build_phases.reject { |item| item == embed }.map(&:uuid)
resources = runner.resources_build_phase
runner.build_phases.delete(embed)
runner.build_phases.insert(runner.build_phases.index(resources) + 1, embed)
unless runner.build_phases.reject { |item| item == embed }.map(&:uuid) == other_phase_order
  raise 'Dolphin changed the relative order of unrelated Runner phases'
end
runner.shell_script_build_phases.each do |item|
  next unless ['Thin Binary', '[CP] Embed Pods Frameworks', '[CP] Copy Pods Resources'].include?(item.name)
  raise "Dolphin helper must be embedded before #{item.name}" unless runner.build_phases.index(embed) < runner.build_phases.index(item)
end
puts "runner.build_phases=#{runner.build_phases.map(&:display_name).join(' -> ')}"
runner_group = project.main_group.find_subpath('Runner', false)
raise 'Runner group not found' unless runner_group
# A single variant group gives iOS the correct motion permission in all 12 languages.
localizations = runner_group.children.find { |r| r.isa == 'PBXVariantGroup' && r.name == 'InfoPlist.strings' }
localizations ||= runner_group.new_variant_group('InfoPlist.strings')
%w[en fr de es it pt ru id ja ko zh-Hans zh-Hant].each do |language|
  ref = localizations.files.find { |file| file.name == language }
  ref ||= localizations.new_file("#{language}.lproj/InfoPlist.strings")
  ref.name = language
  ref.last_known_file_type = 'text.plist.strings'
  project.root_object.known_regions << language unless project.root_object.known_regions.include?(language)
  raise "Missing localized privacy string #{ref.real_path}" unless File.file?(ref.real_path)
end
unless runner.resources_build_phase.files.any? { |file| file.file_ref == localizations }
  runner.resources_build_phase.add_file_reference(localizations, true)
end
sys_ref = runner_group.files.find { |file| file.path == 'Sys' }
sys_ref ||= runner_group.new_file('Sys')
sys_ref.last_known_file_type = 'folder'
unless runner.resources_build_phase.files.any? { |file| file.file_ref == sys_ref }
  runner.resources_build_phase.add_file_reference(sys_ref, true)
end
ca_ref = runner_group.files.find { |file| file.path == 'cacert.pem' }
ca_ref ||= runner_group.new_file('cacert.pem')
raise "Dolphin CA bundle does not resolve: #{ca_ref.real_path}" unless File.file?(ca_ref.real_path)
unless runner.resources_build_phase.files.any? { |file| file.file_ref == ca_ref }
  runner.resources_build_phase.add_file_reference(ca_ref, true)
end

protected_after = protected.to_h { |target| [target.uuid, target_snapshot(target)] }
raise 'Dolphin modified an unrelated Xcode target' unless protected_before == protected_after
runner.build_phases.each do |item|
  next if item == embed || item == runner.resources_build_phase
  old = runner_phase_before[item.uuid]
  raise "Dolphin modified Runner phase #{item.display_name}" if old && old != item.to_hash
end
project.save
reopened = Xcodeproj::Project.open(project_path)
raise 'Saved helper target missing' unless reopened.targets.count { |t| t.name == 'DolphinJITHelper' } == 1
puts "xcodeproj.unrelated_targets_preserved=#{protected.map(&:name).join(',')}"
puts 'xcodeproj.save_reopen=passed'
'''
    script = IOS / '.configure_dolphin_helper.rb'
    script.write_text(ruby, encoding='utf-8')
    try:
        env = os.environ.copy()
        gemfile = Path(env.get('BUNDLE_GEMFILE', str(ROOT / 'build-utils/Gemfile.dolphin')))
        if not gemfile.is_file():
            raise SystemExit('Pinned Dolphin Gemfile is missing')
        env['BUNDLE_GEMFILE'] = str(gemfile)
        subprocess.run(['bundle', 'exec', 'ruby', str(script), str(IOS / 'Runner.xcodeproj')], cwd=ROOT, check=True, env=env)
    finally:
        script.unlink(missing_ok=True)


def main() -> None:
    if not (IOS / 'Runner.xcodeproj').is_dir():
        raise SystemExit('Generate the clean Flutter iOS host first')
    if not (RUNNER / 'Sys').is_dir():
        raise SystemExit('Dolphin Data/Sys must be copied to ios/Runner/Sys first')
    if not (RUNNER / 'cacert.pem').is_file():
        raise SystemExit('Dolphin iOS CA bundle must be copied to ios/Runner/cacert.pem first')
    framework = ROOT / 'packages/stikjit_bridge/ios/Frameworks/StikJIT.xcframework/ios-arm64/StikJIT.framework/StikJIT'
    if not framework.is_file():
        raise SystemExit(f'StikJIT device framework missing: {framework}')
    configure_helper_files()
    configure_info_plist()
    from dolphin_motion_localizations import stage
    stage(RUNNER)
    configure_entitlements()
    configure_podfile()
    configure_flutter_xcconfigs()
    configure_xcode_project()
    print('Configured Runner, DolphinJITHelper, root Sys resources and Dolphin CA bundle.')


if __name__ == '__main__':
    main()
