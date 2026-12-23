#!/usr/bin/env python3
"""Contract and runtime tests for Dolphin preset controller profiles (Mario Kart Wii Xbox)."""
from pathlib import Path
import platform
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
IOS = ROOT / 'packages/dolphin_internal_bridge/ios'
TOUCH = IOS / 'Classes/TouchController'


def check_wiring() -> None:
    podspec = (IOS / 'dolphin_internal_bridge.podspec').read_text(encoding='utf-8')
    private = re.search(r"s\.private_header_files\s*=\s*(.+)", podspec).group(1)
    assert "'Classes/TouchController/DolphinControllerProfiles.h'" in private, \
        'C++ header must stay in private_header_files'

    header = (TOUCH / 'DolphinControllerProfiles.h').read_text(encoding='utf-8')
    for locale in ('en', 'fr', 'de', 'es', 'it', 'pt', 'ru', 'id', 'ja', 'ko', 'zh', 'zh_Hant'):
        assert f'@"{locale}": @{{' in header, f'missing locale {locale} in DOLControllerProfileText'
    assert '`R Shoulder` | (`R Trigger` > 0.25) | (`L Trigger` > 0.25) | `Button B`' in header, \
        'Mario Kart Wii profile must map RB/R1, RT/R2 (>0.25) and LT/L2 (>0.25) to Wii Buttons/B (drift)'
    assert 'GCBindingsForProfile' in header, \
        'Mario Kart Wii profile must also apply to GameCube Port 1 (GCPad)'
    assert '`R Shoulder` | (`R Trigger` > 0.25) | (`L Trigger` > 0.25)' in header, \
        'GameCube and Classic drift triggers must bind RB, RT (>0.25) and LT (>0.25)'
    assert '`L Shoulder` | `Button X`' in header, \
        'Mario Kart Wii item trigger must stay bound to LB / X without conflicting with LT/RT drift'
    assert 'DOLReadControllerBindingsDiagnosticsOnRuntime' in header, \
        'Controller bindings diagnostic snapshot must be declared for structured session logs'
    assert 'DolphinShakeAssignment::Compose("`Options`"' in header, \
        'Mario Kart Wii profile must map Select (Options) to Shake X/Y/Z'
    assert 'TargetExtensionForProfile' in header, 'profile must preserve active Nunchuk/Classic extension mid-game'
    assert 'RecommendedProfileForGame' in header, 'profile must support per-game preloading'
    # User-facing labels in DOLControllerProfileText must stay controller-brand-agnostic (no Xbox branding).
    text_table = header.split('DOLControllerProfileText(', 1)[1]
    assert 'Xbox' not in text_table, 'DOLControllerProfileText must not brand the profile as Xbox-only'

    mm = (TOUCH / 'DolphinControllerProfiles.mm').read_text(encoding='utf-8')
    code = re.sub(r'//[^\n]*|/\*.*?\*/', '', mm, flags=re.S)
    for forbidden in (r'\bdispatch_sync\b', r'\bdispatch_get_main_queue\b', r'<UIKit/', r'\bUI[A-Z][A-Za-z]+\b'):
        assert not re.search(forbidden, code), forbidden + ' in runtime-queue transaction'

    plugin = (IOS / 'Classes/DolphinInternalBridgePlugin.mm').read_text(encoding='utf-8')
    assert 'DOLApplyPreloadedControllerProfileIfNeededOnRuntime(' in plugin
    assert 'DOLRecordExplicitControllerProfileChoice(' in plugin
    apply_block = plugin.split('menu.applySettings = ^(NSDictionary* request, void (^completion)(BOOL)) {', 1)[1]
    apply_block = apply_block.split('menu.readCheats = ^', 1)[0]
    runtime = apply_block.split('dispatch_async(bridge->_runtimeQueue, ^{', 1)[1]
    intercept, _ = runtime.split('NSData* data = DOLSerializeMenuRequest(request);', 1)
    assert 'DOLIsControllerProfileRequest(request)' in intercept
    assert 'DOLApplyControllerProfileRequestOnRuntime(request)' in intercept

    menu = (IOS / 'Classes/DolphinSessionMenu.mm').read_text(encoding='utf-8')
    assert '#include "TouchController/DolphinControllerProfiles.h"' in menu
    assert '@"dolphinControllerProfile"' in menu
    assert '@"mkwii"' in menu
    assert '@"standard_physical"' in menu
    assert 'GCControllerDidConnectNotification' in menu
    assert 'DOLVisualControllerMapperController' in menu
    assert 'DOLVisualControllerStyleXboxSeriesX' in menu
    assert '@"dolphinVisualControllerMapperButton"' in menu
    assert '@"dolphinVisualMapperViewModeButton"' in menu
    assert '@"dolphinVisualMapperLegacyListButton"' in menu
    assert '@"mkwDriftTip"' in menu
    assert 'updateHighlightedInputs:' in menu
    for locale in ('en', 'fr', 'de', 'es', 'it', 'pt', 'ru', 'id', 'ja', 'ko', 'zh', 'zh_Hant'):
        assert f'@"{locale}": @{{' in menu, f'missing locale {locale} in DOLVisualMapperText'


def run_cpp_and_objc_tests() -> None:
    compiler = shutil.which('clang++') or shutil.which('g++')
    if compiler:
        with tempfile.TemporaryDirectory(prefix='dolphin-profile-') as tmp:
            exe = Path(tmp) / ('profile_cpp.exe' if platform.system() == 'Windows' else 'profile_cpp')
            subprocess.run([compiler, '-std=c++20', str(ROOT / 'test/dolphin_controller_profile_test.cpp'), '-o', str(exe)], check=True)
            subprocess.run([str(exe)], check=True)
            if platform.system() == 'Darwin':
                obj_exe = Path(tmp) / 'profile_objc'
                subprocess.run([
                    'clang++', '-std=c++20', '-fobjc-arc', '-x', 'objective-c++',
                    str(ROOT / 'test/dolphin_controller_profile_test.mm'),
                    str(TOUCH / 'DolphinControllerProfiles.mm'),
                    '-framework', 'Foundation', '-o', str(obj_exe),
                ], check=True)
                subprocess.run([str(obj_exe)], check=True)
    else:
        print('SKIP: C++ compiler not found on host; static contract checks passed')


if __name__ == '__main__':
    check_wiring()
    run_cpp_and_objc_tests()
    print('PASS: DolphinControllerProfiles wiring, 12 locales, and profile policy verified')
