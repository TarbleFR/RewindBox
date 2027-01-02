#!/usr/bin/env python3
"""Execute BIOS boot-parameter/path contracts and the production GS whitelist.

No JIT, GPU, BIOS ROM or device emulation is simulated as validated here. The
production parameter selection and path validation are compiled unchanged
against small type/filesystem stand-ins. --upstream verifies GS keys against
the exact pinned ARMSX2 source used by CI.
"""
from pathlib import Path
import argparse
import json
import re
import shutil
import subprocess
import tempfile

ROOT=Path(__file__).resolve().parents[1]


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--upstream',type=Path)
    args=parser.parse_args()
    core=(ROOT/'packages/armsx2_internal_bridge/core/ARMSX2Core.mm').read_text()
    core=core.replace('#include "ARMSX2Patches.inc"', (ROOT/'packages/armsx2_internal_bridge/core/ARMSX2Patches.inc').read_text())
    core=core.replace('#include "ARMSX2BlendingAccuracy.inc"', (ROOT/'packages/armsx2_internal_bridge/core/ARMSX2BlendingAccuracy.inc').read_text())
    headers=ROOT/'packages/armsx2_internal_bridge/ios/Classes'
    abi=(headers/'ARMSX2CoreABI.h').read_text()
    manifest=json.loads((ROOT/'build-utils/armsx2/source.json').read_text())
    assert manifest['abi_version']==int(re.search(r'NEO_ARMSX2_ABI_VERSION (\d+)u',abi)[1])==11
    assert 'get_graphics_settings_json' in abi and 'set_graphics_setting' in abi
    metal_inc=(ROOT/'packages/armsx2_internal_bridge/core/ARMSX2MetalSettings.inc').read_text()
    assert 'int get_graphics_settings_json(' in metal_inc and 'int set_graphics_setting(' in metal_inc
    metal_header=(headers/'ARMSX2MetalSettings.h').read_text()
    metal_keys=re.findall(r'^  \{"([^"]+)", NeoARMSX2SettingType::',metal_header,re.M)
    assert len(metal_keys)==len(set(metal_keys))==75, len(metal_keys)
    assert 'get_blending_accuracy_json' in abi and 'set_blending_accuracy' in abi
    assert 'int get_blending_accuracy_json(' in core and 'int set_blending_accuracy(' in core
    assert 'get_available_patches_json' in abi and 'set_patch_state' in abi
    assert 'int get_available_patches_json(' in core and 'int set_patch_state(' in core
    start=core.index('      VMBootParameters parameters;')
    end=core.index('      if (vtlb_FastmemAreaUnavailable())',start)
    params=core[start:end]
    start=core.index('  const bool bios_only=',core.index('int boot('))
    end=core.index('  auto& r=runtime();',start)
    guard=core[start:end]
    table=(headers/'ARMSX2GraphicsHacks.h').read_text()
    keys=re.findall(r'^  \{"([^"]+)"',table,re.M)
    assert len(keys)==len(set(keys))==13
    if args.upstream:
        revision=subprocess.check_output(['git','-C',str(args.upstream),'rev-parse','HEAD'],text=True).strip()
        assert revision==manifest['revision']
        config=(args.upstream/'pcsx2/Pcsx2Config.cpp').read_text()
        for key in keys:
            assert re.search(r'SettingsWrapBitBoolEx\([^\n]*"'+re.escape(key)+r'"\)',config), key
        # Build 485: the HD texture keys are plain GS booleans of the pinned engine.
        for key in ('LoadTextureReplacements','LoadTextureReplacementsAsync','PrecacheTextureReplacements'):
            assert 'SettingsWrapBitBool('+key+')' in config, key
        for key in metal_keys:
            assert key in config, f'ARMSX2MetalSettings key missing in Pcsx2Config.cpp: {key}'
        bridge=(args.upstream/'platforms/ios/Bridge/ARMSX2Bridge+PerGameINI.mm').read_text()
        assert '+ (nullable NSNumber *)perGameINIBoolIfPresent:' in bridge
        assert 'ARMSX2SyncClaimsIfPinnedHackKey(si, section, key);' in bridge
        assert 'ARMSX2RequestPerGameSettingsReload();' in bridge
        print('Verified boolean GS keys and per-game persistence against pinned upstream',revision)
    else:
        print('Offline contracts only; upstream key check will run in native CI.')
    compiler=shutil.which('clang++') or shutil.which('g++')
    if not compiler: raise SystemExit('C++ compiler required')
    program=r'''
#include "ARMSX2CoreABI.h"
#include "ARMSX2GraphicsHacks.h"
#include "ARMSX2BlendingAccuracy.h"
#include "ARMSX2MetalSettings.h"
#include <iostream>
#include <string>
#include <stdexcept>
#include <optional>
#include <cstring>
enum class CDVD_SourceType { NoDisc, Iso };
struct VMBootParameters {
  std::string filename,elf_override;
  std::optional<bool> fast_boot;
  bool disable_achievements_hardcore_mode=false;
  std::optional<CDVD_SourceType> source_type;
};
struct Runtime { uint32_t kind; std::string game; };
VMBootParameters parameters_for(const Runtime& r) {
'''+params+r'''
  return parameters;
}
namespace FileSystem { bool FileExists(const char* p) { return std::strcmp(p,"/game.iso")==0; } }
int error_out(const char*, char*, size_t) { return 0; }
int validate_boot(const char* path,uint32_t kind) {
  char* error=nullptr; size_t capacity=0;
'''+guard+r'''
  return 1;
}
void require(bool value,const char* message) { if(!value) throw std::runtime_error(message); }
int main() {
  const auto bios=parameters_for({NEO_ARMSX2_BOOT_BIOS,""});
  require(bios.source_type==CDVD_SourceType::NoDisc,"BIOS must not insert a disc");
  require(bios.fast_boot==false && bios.filename.empty() && bios.elf_override.empty(),"BIOS browser must not fast boot");
  const auto disc=parameters_for({NEO_ARMSX2_BOOT_DISC,"/game.iso"});
  require(disc.source_type==CDVD_SourceType::Iso && disc.filename=="/game.iso" && disc.fast_boot==true,"Disc fast boot changed");
  const auto elf=parameters_for({NEO_ARMSX2_BOOT_ELF,"/game.iso"});
  require(elf.source_type==CDVD_SourceType::NoDisc && elf.elf_override=="/game.iso","ELF route changed");
  require(validate_boot("",NEO_ARMSX2_BOOT_BIOS),"BIOS empty path rejected");
  require(!validate_boot(nullptr,NEO_ARMSX2_BOOT_BIOS),"BIOS null path accepted");
  require(!validate_boot("/game.iso",NEO_ARMSX2_BOOT_BIOS),"BIOS with a disc accepted");
  require(validate_boot("/game.iso",NEO_ARMSX2_BOOT_DISC),"Disc rejected");
  require(validate_boot("/game.iso",NEO_ARMSX2_BOOT_ELF),"ELF rejected");
  require(!validate_boot("",NEO_ARMSX2_BOOT_DISC),"Empty ROM accepted");
  require(!validate_boot("/missing",NEO_ARMSX2_BOOT_DISC),"Missing ROM accepted");
  require(!validate_boot("/game.iso",99),"Unknown boot kind accepted");
  for(const auto& hack:kNeoARMSX2GraphicsHacks) {
    for(int value:{-1,0,1}) require(NeoARMSX2ValidGraphicsHack(hack.key,value),"Valid GS choice rejected");
    require(!NeoARMSX2ValidGraphicsHack(hack.key,-2) && !NeoARMSX2ValidGraphicsHack(hack.key,2),"Invalid GS choice accepted");
  }
  require(!NeoARMSX2ValidGraphicsHack("Renderer",1),"Renderer is not a hack");
  require(!NeoARMSX2ValidGraphicsHack("unknown",1),"Arbitrary setting accepted");
  // Build 482: only the five levels that change the iPhone picture are offered.
  for(int level:{0,1,3,4,5}) require(NeoARMSX2BlendingLevelOffered(level),"Offered blending level rejected");
  for(int level:{-1,2,6,NEO_ARMSX2_BLENDING_INHERIT}) require(!NeoARMSX2BlendingLevelOffered(level),"Medium or out-of-range blending level offered");
  require(kNeoARMSX2BlendingDefault==1 && kNeoARMSX2BlendingMaximum==5 && kNeoARMSX2BlendingMedium==2,"AccBlendLevel constants changed");
  static_assert(NEO_ARMSX2_BLENDING_SCOPE_GAME!=NEO_ARMSX2_BLENDING_SCOPE_DEFAULT,"scopes");
  // ABI 10: Metal/Vulkan/GS setting whitelist and renderer validation.
  require(NeoARMSX2ValidRendererValue(kNeoARMSX2RendererMetal) &&
          NeoARMSX2ValidRendererValue(kNeoARMSX2RendererVulkan) &&
          NeoARMSX2ValidRendererValue(kNeoARMSX2RendererSoftware), "Valid renderers rejected");
  require(!NeoARMSX2ValidRendererValue(12) && !NeoARMSX2ValidRendererValue(-1), "Invalid renderer accepted");
  const auto* renderer_spec = NeoARMSX2FindMetalSetting("Renderer");
  require(renderer_spec && renderer_spec->boot_only && renderer_spec->default_int == 17, "Renderer default must be Metal (17)");
  int parsed_int = 0; float parsed_float = 0.0f; bool parsed_bool = false; std::string parsed_str;
  require(NeoARMSX2ValidateMetalSettingValue(*renderer_spec, "17", &parsed_int, nullptr, nullptr, nullptr) && parsed_int == 17, "Metal rejected");
  require(NeoARMSX2ValidateMetalSettingValue(*renderer_spec, "14", &parsed_int, nullptr, nullptr, nullptr) && parsed_int == 14, "Vulkan rejected");
  require(!NeoARMSX2ValidateMetalSettingValue(*renderer_spec, "12", &parsed_int, nullptr, nullptr, nullptr), "OpenGL accepted");
  const auto* upscale_spec = NeoARMSX2FindMetalSetting("upscale_multiplier");
  require(upscale_spec && !upscale_spec->boot_only &&
          NeoARMSX2ValidateMetalSettingValue(*upscale_spec, "2.5", nullptr, &parsed_float, nullptr, nullptr) && parsed_float == 2.5f, "Upscale float rejected");
  require(!NeoARMSX2ValidateMetalSettingValue(*upscale_spec, "12.0", nullptr, &parsed_float, nullptr, nullptr), "Out-of-range upscale accepted");
  const auto* fxaa_spec = NeoARMSX2FindMetalSetting("fxaa");
  require(fxaa_spec && NeoARMSX2ValidateMetalSettingValue(*fxaa_spec, "1", nullptr, nullptr, &parsed_bool, nullptr) && parsed_bool, "Bool parse failed");
  const auto* aspect_spec = NeoARMSX2FindMetalSetting("AspectRatio");
  require(aspect_spec && NeoARMSX2ValidateMetalSettingValue(*aspect_spec, "16:9", nullptr, nullptr, nullptr, &parsed_str) && parsed_str == "16:9", "AspectRatio rejected");
  require(!NeoARMSX2ValidateMetalSettingValue(*aspect_spec, "InvalidRatio", nullptr, nullptr, nullptr, &parsed_str), "Invalid AspectRatio accepted");
  const auto* split_spec = NeoARMSX2FindMetalSetting("GSSplitChoice");
  require(split_spec && split_spec->boot_only && NeoARMSX2ValidateMetalSettingValue(*split_spec, "2", &parsed_int, nullptr, nullptr, nullptr) && parsed_int == 2, "GSSplitChoice rejected");
  const auto* mfx_spec = NeoARMSX2FindMetalSetting("MetalFXQuality");
  require(mfx_spec && !mfx_spec->boot_only && mfx_spec->default_int == 1 && NeoARMSX2ValidateMetalSettingValue(*mfx_spec, "0", &parsed_int, nullptr, nullptr, nullptr) && parsed_int == 0, "MetalFXQuality rejected");
  require(!NeoARMSX2FindMetalSetting("NotAGSSetting"), "Unknown setting accepted");
  static_assert(NEO_ARMSX2_JIT_MODE_REQUIRED == 0u && NEO_ARMSX2_JIT_MODE_INTERPRETER == 1u, "JIT mode constants changed");
  NeoARMSX2Configuration cfg = {};
  cfg.size = sizeof(cfg);
  cfg.jit_mode = NEO_ARMSX2_JIT_MODE_INTERPRETER;
  require(cfg.size >= offsetof(NeoARMSX2Configuration, jit_mode) + sizeof(cfg.jit_mode), "jit_mode layout invalid");
  require(cfg.jit_mode == NEO_ARMSX2_JIT_MODE_INTERPRETER, "jit_mode value mismatch");
  NeoARMSX2Stats stats = {};
  stats.size = sizeof(stats);
  require(stats.size >= offsetof(NeoARMSX2Stats, disc_serial) + sizeof(stats.disc_serial), "extended stats layout invalid");
  require(offsetof(NeoARMSX2Stats, target_fps) > offsetof(NeoARMSX2Stats, gpu_timer_ok), "appended stats must keep ABI 11 base order");
  std::cout<<"PASS: BIOS/disc/ELF parameters; path rejection; 13-key whitelist; inherit/on/off validation; five iPhone blending levels; 75-key Metal/Vulkan ABI 11 whitelist; interpreter mode ABI; extended telemetry stats ABI\n";
}
'''
    with tempfile.TemporaryDirectory(prefix='armsx2-bios-hacks-') as directory:
        source=Path(directory)/'test.cpp'; binary=Path(directory)/'test'
        source.write_text(program)
        subprocess.run([compiler,'-std=c++17','-Wall','-Wextra','-Werror','-I',str(headers),'-I',str(ROOT/'packages/armsx2_internal_bridge/core'),str(source),'-o',str(binary)],check=True)
        subprocess.run([str(binary)],check=True,timeout=10)
    # Source guards complement, not replace, the executable tests above.
    setter=core[core.index('int set_graphics_hack('):core.index('#include "ARMSX2GraphicsAssets.inc"')]
    # Build 482: the blending setter writes this game's INI on the CPU thread and, for the
    # default scope only, the one base key of the whole adapter (accurate_blending_unit).
    blending=core[core.index('int set_blending_accuracy('):core.index('const NeoARMSX2API api=')]
    assert 'setGraphicsHackPinned:' not in blending and 'setINIBool:' not in blending
    assert 'deletePerGameINIValue:' in blending and 'setPerGameINIInt:' in blending and 'Host::RunOnCPUThread' in blending
    assert blending.count('setINIInt:')==1 and 'NEO_ARMSX2_BLENDING_SCOPE_DEFAULT' in blending
    assert 'setGraphicsHackPinned:' not in setter, 'Must not alter global hack claims'
    assert 'setINIBool:' not in setter, 'Must not alter global settings'
    assert 'deletePerGameINIValue:' in setter and 'setPerGameINIBool:' in setter
    assert 'Host::RunOnCPUThread' in setter
    # Build 485 (ABI 8): HD textures write only this game's INI on the CPU thread,
    # never the base layer, never a whole-pack preload, and reach a game's INI
    # from the library choice after the disc is identified, before the first frame.
    textures=(ROOT/'packages/armsx2_internal_bridge/core/ARMSX2TextureReplacements.inc').read_text()
    for name in ('get_texture_replacements_json','set_texture_replacements','reload_texture_replacements',
                 'set_texture_boot_preferences','expand_texture_archive'):
        assert name in abi and 'int '+name+'(' in textures, name
    assert 'setINIBool:' not in textures and 'setINIInt:' not in textures and 'setINIString:' not in textures
    assert 'key:@"PrecacheTextureReplacements" value:NO' in textures
    assert 'PrecacheTextureReplacements" value:YES' not in textures
    assert textures.count('Host::RunOnCPUThread')==3 and textures.count('MTGS::WaitGS(false);')==2
    assert 'apply_texture_boot_preference();\n      VMManager::SetState(VMState::Running);' in core
    assert 'void apply_texture_boot_preference();' in core.split('void vm_worker()')[0]
    # Interpreter fallback guards: set iPSX2_FORCE_EE_INTERP before
    # ARMSX2RepairIOSARM64JITSettings (never poisoning s_jit_mode_detected),
    # skip IsJITAvailable() when forcing interpreter, and reset on teardown.
    assert core.index('DarwinMisc::iPSX2_FORCE_EE_INTERP = r.force_interpreter ? 1 : 0;') < core.index('ARMSX2RepairIOSARM64JITSettings(&si,"neostation");')
    assert 'if (!r.force_interpreter && !DarwinMisc::IsJITAvailable())' in core
    assert 'NEO_ARMSX2_JIT_MODE_INTERPRETER' in abi and 'NEO_ARMSX2_JIT_MODE_INTERPRETER' in core
    assert 'DarwinMisc::iPSX2_FORCE_EE_INTERP = 0;' in core.split('VMManager::Internal::CPUThreadShutdown();')[1]
    print('PASS: per-game-only writes on the owned CPU thread (graphics hacks, blending, HD textures) and interpreter fallback guards')

if __name__=='__main__': main()
