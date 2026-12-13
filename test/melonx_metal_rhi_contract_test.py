#!/usr/bin/env python3
"""Contract test for MeloNX native Apple Metal RHI (Phase 0-1).

Verifies C-ABI <-> C# P/Invoke parity, struct layouts, 12-locale UI strings,
MoltenVK default & fallback invariants, and adapter/build wiring.
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RHI_H = ROOT / 'native/melonx_metal/rhi/include/melonx_metal_rhi.h'
RHI_SRCS = sorted((ROOT / 'native/melonx_metal/rhi/src').glob('*.mm'))
CS_NATIVE = ROOT / 'native/melonx_metal/managed/MetalRhiNative.cs'
CS_SETTINGS = ROOT / 'native/melonx/EmbeddedGraphicsSettings.cs'
UI_STRINGS = ROOT / 'build-utils/melonx/ui-strings.json'
DART_LOCALE = ROOT / 'lib/l10n/melonx_library_locale.dart'
DART_UI = ROOT / 'lib/widgets/melonx_internal_playlist_actions.dart'
PREPARE = ROOT / 'build-utils/melonx/prepare_embedded.py'
BUILD_CORE = ROOT / 'build-utils/melonx/build_core.sh'
ADAPTER_CTRL = ROOT / 'test/melonx_adapter_control.py'


def check(cond: bool, msg: str) -> None:
    if not cond:
        raise AssertionError(msg)


def main() -> int:
    checks = 0

    header = RHI_H.read_text(encoding='utf-8')
    cs_native = CS_NATIVE.read_text(encoding='utf-8')
    src_text = '\n'.join(p.read_text(encoding='utf-8') for p in RHI_SRCS)

    # 1. ABI version parity
    check('#define RBX_METAL_RHI_ABI_VERSION 1u' in header, 'Header missing RBX_METAL_RHI_ABI_VERSION 1u')
    check('internal const uint ExpectedAbiVersion = 1u;' in cs_native, 'C# missing ExpectedAbiVersion = 1u')
    checks += 2

    # 2. Function C-ABI 1:1 parity across header, ObjC++ implementations, and C# DirectPInvoke
    check('private const string LibraryName = "RewindBoxMetalRhi";' in cs_native,
          'MetalRhiNative.cs must bind LibraryName = "RewindBoxMetalRhi"')
    c_funcs = set(re.findall(r'^(?:[A-Za-z_][A-Za-z0-9_ \t*]+?)\b(rbx_metal_[a-z0-9_]+)\s*\(', header, re.M))
    cs_funcs = set(re.findall(r'\[DllImport\((?:LibraryName|"RewindBoxMetalRhi"),\s*EntryPoint\s*=\s*"(rbx_metal_[a-z0-9_]+)"', cs_native))
    check(len(c_funcs) == 19, f'Expected 19 C ABI functions, found {len(c_funcs)}: {sorted(c_funcs)}')
    check(c_funcs == cs_funcs, f'C <-> C# P/Invoke mismatch: {c_funcs ^ cs_funcs}')
    for fn in sorted(c_funcs):
        check(re.search(rf'\b{re.escape(fn)}\s*\(', src_text) is not None, f'Missing ObjC++ definition for {fn}')
    checks += 2 + len(c_funcs)

    # 3. POD struct field count & static_assert checks
    check('static_assert(sizeof(rbx_metal_caps_t) == 176' in src_text, 'Missing caps size static_assert')
    check('static_assert(sizeof(rbx_metal_texture_desc_t) == 40' in src_text, 'Missing texture_desc size static_assert')
    check('static_assert(sizeof(rbx_metal_memory_stats_t) == 128' in src_text, 'Missing memory_stats size static_assert')
    check('public fixed byte DeviceName[128];' in cs_native, 'C# RbxMetalCaps missing fixed DeviceName[128]')
    checks += 4

    # 4. MoltenVK default & automatic fallback + opt-in "metal"
    settings = CS_SETTINGS.read_text(encoding='utf-8')
    check('internal string GraphicsBackend = "vulkan";' in settings, 'Default GraphicsBackend must be vulkan')
    check('if (backend != "vulkan" && backend != "metal")' in settings, 'Parse must validate vulkan|metal')
    apply_block = settings.split('internal Options Apply(Options options)', 1)[1].split('internal static', 1)[0]
    check('options.GraphicsBackend' not in apply_block, 'Apply(Options) must not touch options.GraphicsBackend')
    adapter = (ROOT / 'build-utils/melonx/adapt_metal_rhi_foundation.py').read_text(encoding='utf-8')
    check('IsFullRenderReady' in adapter and 'fallbackToMoltenVk' in adapter, 'Library.cs adapter must preserve fallback')
    dart_ui = DART_UI.read_text(encoding='utf-8')
    check("'vulkan'" in dart_ui and "'metal'" in dart_ui and "settings['graphicsBackend']" in dart_ui,
          'Flutter graphics dialog missing graphicsBackend dropdown')
    checks += 5

    # 5. 12-locale parity between ui-strings.json and melonx_library_locale.dart
    ui_data = json.loads(UI_STRINGS.read_text(encoding='utf-8'))
    locales = ui_data['locales']
    check(len(locales) == 12, 'Expected 12 locales')
    dart_loc = DART_LOCALE.read_text(encoding='utf-8')
    new_keys = [
        'Graphics engine',
        'MoltenVK (default)',
        'Metal (experimental)',
        'MoltenVK remains the default and automatic fallback if Metal is unavailable.',
    ]
    for key in new_keys:
        row = ui_data['rows'].get(key)
        check(isinstance(row, list) and len(row) == 12 and all(isinstance(v, str) and v.strip() for v in row),
              f'Invalid ui-strings row for {key}')
        for val in row:
            check(json.dumps(val, ensure_ascii=False) in dart_loc, f'Missing translated string {val!r} in Dart locale')
    checks += 1 + len(new_keys)

    # 6. Build/prepare/adapter control wiring & static marker checks
    prepare_txt = PREPARE.read_text(encoding='utf-8')
    check('adapt_metal_rhi_foundation' in prepare_txt and 'native/melonx_metal/managed' in prepare_txt,
          'prepare_embedded.py missing metal RHI wiring')
    build_txt = BUILD_CORE.read_text(encoding='utf-8')
    check('REWINDBOX_METAL_RHI_ROOT' in build_txt and 'RewindBoxMetalRhi 1: native Metal RHI static library' in build_txt,
          'build_core.sh missing REWINDBOX_METAL_RHI_ROOT or marker check')
    ctrl_txt = ADAPTER_CTRL.read_text(encoding='utf-8')
    check("'adapt_metal_rhi_foundation'" in ctrl_txt, 'test/melonx_adapter_control.py missing adapt_metal_rhi_foundation')
    checks += 3

    print(json.dumps({'result': 'passed', 'checks': checks, 'cFunctions': len(c_funcs)}))
    return 0


if __name__ == '__main__':
    sys.exit(main())
