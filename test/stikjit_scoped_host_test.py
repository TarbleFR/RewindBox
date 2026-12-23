#!/usr/bin/env python3
"""Prove the host JIT state machines were not refactored by the legacy patch."""
from pathlib import Path
import subprocess
ROOT=Path(__file__).resolve().parents[1]
BASE='beed82be2a851d19c8cdada8d48b04da7f5f106c'

def original(p):
    return subprocess.check_output(['git','show',BASE+':'+p],cwd=ROOT,text=True)

for lower,cls in (('rpcs3','Rpcs3'),('armsx2','Armsx2')):
    p=f'packages/{lower}_internal_bridge/ios/Classes/{cls}JitBridgePlugin.mm'
    old=original(p); new=(ROOT/p).read_text()
    # RewindBox branding is display-only relative to this frozen NeoStation
    # JIT baseline. Normalize the product name before proving the host state
    # machine and diagnostics remain byte-equivalent.
    new=new.replace('RewindBox','NeoStation')
    if lower=='rpcs3':
        # Build 526 added the pre-existing armv8.4 CPU eligibility gate.
        # Remove only its exact reviewed import/early return when comparing
        # the retained JIT state machine against the older legacy baseline.
        cpu_import='#import "RPCS3CPUCompatibility.h"\n'
        cpu_gate=('  if (NSString* cpuError = RPCS3CPUCompatibilityError()) {\n'
                  '    result(@{@"success": @NO, @"code": @"RPCS3_CPU_INCOMPATIBLE", @"message": cpuError});\n'
                  '    return;\n'
                  '  }\n\n')
        assert new.count(cpu_import)==1 and new.count(cpu_gate)==1
        new=new.replace(cpu_import,'').replace(cpu_gate,'')
    if lower=='armsx2':
        start=new.index('  // Export legacy startup evidence only;')
        end=new.index('\n}\nstatic void ARMSX2Milestone',start)
        log=new[start:end]
        assert 'majorVersion >= 26) return;' in log
        assert 'armsx2_jit_debug.log' in log and '524288' in log
        new=new[:start]+new[end:]
        new=new.replace('message ?: @"");\n\n}', 'message ?: @"");\n}',1)
    new=new.replace('          : [NSString stringWithFormat:@"JIT_PREPARATION_TIMEOUT: StikJIT did not complete preparation. Last stage: %@",\n              session.logs.lastObject ?: @"No helper stage received."];',
                    '          : @"StikJIT did not attach universal.js to NeoStation.";')
    assert old==new,p+' changed outside diagnostics'
p='packages/dolphin_internal_bridge/ci/verify_ipa.py'
new=(ROOT/p).read_text()
# Normalize only the exact private MeloNX packaging additions.
melonx_helpers="        expected_helpers = dict(EXPECTED_HELPERS)\n        if app + '/MeloNX-native-identity.json' in names:\n            expected_helpers['MeloNXJITHelper.appex'] = {\n                'bundleSuffix': '.melonxjithelper',\n                'principalClass': 'MeloNXJITRequestHandler',\n                'marker': 'NeoStationMeloNXJITHelper',\n            }\n            if 'ramDonorSource' in json.loads(z.read(app + '/MeloNX-native-identity.json')):\n                expected_helpers['MeloNXRamDonor.appex'] = {\n                    'bundleSuffix': '.melonxramdonor', 'principalClass': 'MLXRamDonorHandler',\n                    'marker': 'RewindBoxMeloNXRamDonor',\n                }\n            for component in ('MeloNXCore', 'MeloNXMoltenVK', 'MeloNXSDL3', 'MeloNXAvCodec', 'MeloNXAvUtil', 'MeloNXJitSupport'):\n                demand(app + f'/Frameworks/{component}.framework/{component}' in names,\n                       'MeloNX identity requires the complete private runtime: ' + component)\n"
assert new.count(melonx_helpers)==1
new=new.replace(melonx_helpers,'')
# Normalize only the exact identity-engine closed-set addition (c0aae729: XeniOS
# and S2Arm helpers expected only when their identity file is packaged).
engine_helpers=("        engine_helpers, engine_problems = identity_engine_helpers(lambda relative: app + '/' + relative in names)\n"
                "        demand(not engine_problems, '; '.join(engine_problems))\n"
                "        expected_helpers.update(engine_helpers)\n")
assert new.count(engine_helpers)==1
new=new.replace(engine_helpers,'')
assert new.count('expected_helpers')==4
new=new.replace('expected_helpers','EXPECTED_HELPERS')
# The shared IPA contains the NeoSwap donor and separate guest-page relay.
# Normalize only these reviewed packaging additions; every original
# Dolphin/JIT check must remain byte-exact. Each addition occurs exactly once.
replacements = (
    ('import sys\n', ''),
    ("sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'build-utils'))\n"
     'from validate_single_ipa_distribution import (\n'
     '    DONOR_CONTRACTS, RELAY_CONTRACTS, DONOR_EXTENSION_POINT, identity_engine_helpers, validate as validate_distribution,\n'
     ')\n\n', ''),
    ('    **DONOR_CONTRACTS,\n', ''),
    ('    **RELAY_CONTRACTS,\n', ''),
    ('    validate_distribution(ipa)\n', ''),
    ("(DONOR_EXTENSION_POINT if bundle_name in DONOR_CONTRACTS or bundle_name in RELAY_CONTRACTS or bundle_name == 'MeloNXRamDonor.appex' else SHARE_EXTENSION_POINT)",
     'SHARE_EXTENSION_POINT'),
    # Normalize the reviewed b0a8fa69b addition accepting hidden-visibility
    # DolphinCore local defined symbols (BootCore/JitArm64).
    ('def macho(data: bytes, *, include_local_defined: bool = False) -> dict:',
     'def macho(data: bytes) -> dict:'),
    ('return macho(data[offset:offset + size], include_local_defined=include_local_defined)',
     'return macho(data[offset:offset + size])'),
    (
        '            if kind & 0xE0 or stringidx == 0:\n'
        '                continue\n'
        '            is_ext = bool(kind & 1)\n'
        '            is_defined = (kind & 0x0E) != 0\n'
        '            if not is_ext and not (include_local_defined and is_defined):\n'
        '                continue\n'
        '            demand(stringidx < strsize, \'Symbol string offset out of range\')\n'
        '            start = stroff + stringidx\n'
        '            end = data.find(b\'\\0\', start, stroff + strsize)\n'
        '            demand(end >= start, \'Unterminated Mach-O symbol name\')\n'
        '            name = data[start:end].decode(\'utf-8\', errors=\'replace\')\n'
        '            out[\'definedSymbols\' if is_defined else \'undefinedSymbols\'].append(name)',
        '            if kind & 0xE0 or not kind & 1 or stringidx == 0:\n'
        '                continue\n'
        '            demand(stringidx < strsize, \'Symbol string offset out of range\')\n'
        '            start = stroff + stringidx\n'
        '            end = data.find(b\'\\0\', start, stroff + strsize)\n'
        '            demand(end >= start, \'Unterminated Mach-O symbol name\')\n'
        '            name = data[start:end].decode(\'utf-8\', errors=\'replace\')\n'
        '            out[\'undefinedSymbols\' if kind & 0x0E == 0 else \'definedSymbols\'].append(name)',
    ),
    (
        "        if not all(any(token in s for s in core_symbols) for token in ('BootCore', 'JitArm64')):\n"
        "            core_symbols = macho(z.read(core), include_local_defined=True)['definedSymbols']\n",
        '',
    ),
)
for added, previous in replacements:
    assert new.count(added)==1, 'Unexpected NeoSwap packaging delta: '+added
    new=new.replace(added, previous)
# External MeloNX/Atari deep links were intentionally retired from RewindBox;
# restore only the old verifier text before comparing the retained Dolphin/JIT
# algorithm with its frozen baseline.
new=new.replace(
    "demand({'retroarch', 'shortcuts'} <= schemes, 'Existing URL query schemes were removed')",
    "demand({'retroarch', 'shortcuts', 'melonx'} <= schemes, 'Existing URL query schemes were removed')",
)
new=new.replace(
    "demand(not schemes & {'dolphin', 'dolphinios', 'dolphin-emu', 'melonx', 'atariemulator'}, 'Retired external emulator query scheme found')",
    "demand(not schemes & {'dolphin', 'dolphinios', 'dolphin-emu'}, 'External Dolphin query scheme found')",
)
assert new.replace("== '1.9.0', 'Wrong StikJIT version'", "== '1.5.0', 'Wrong StikJIT version'")==original(p)
p='packages/dolphin_jit_helper/ios/Classes/DolphinJITRequestHandlerBase.swift'
dolphin_helper=(ROOT/p).read_text().replace('RewindBox','NeoStation')
assert dolphin_helper.replace('StikJIT 1.9.0','StikJIT 1.5.0')==original(p)
print('PASS: exact retained JIT host state machines; reviewed CPU gate and diagnostic additions; Dolphin algorithm unchanged')
