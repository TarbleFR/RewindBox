"""Contract checks for native Apple Metal RHI (Phases 0-4, RewindBoxMetalRhi).

Verifies C-ABI <-> C# P/Invoke parity, struct layouts, SPIRV-Cross pinning,
14 managed GAL implementation files, 7 native ObjC++ translation units,
12-locale UI strings, MoltenVK default & fallback invariants, and adapter/build wiring.
"""
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RHI_H = ROOT / 'native/melonx_metal/rhi/include/melonx_metal_rhi.h'
RHI_SRCS = sorted((ROOT / 'native/melonx_metal/rhi/src').glob('*.mm'))
MANAGED_CS = sorted((ROOT / 'native/melonx_metal/managed').glob('*.cs'))
CS_NATIVE = ROOT / 'native/melonx_metal/managed/MetalRhiNative.cs'
CS_FOUNDATION = ROOT / 'native/melonx_metal/managed/MetalRendererFoundation.cs'
CS_SETTINGS = ROOT / 'native/melonx/EmbeddedGraphicsSettings.cs'
SPIRV_LICENSE = ROOT / 'native/melonx_metal/rhi/spirv-cross-LICENSE.txt'
UI_STRINGS = ROOT / 'build-utils/melonx/ui-strings.json'
DART_LOCALE = ROOT / 'lib/l10n/melonx_library_locale.dart'
DART_UI = ROOT / 'lib/widgets/melonx_internal_playlist_actions.dart'
PREPARE = ROOT / 'build-utils/melonx/prepare_embedded.py'
BUILD_CORE = ROOT / 'build-utils/melonx/build_core.sh'
CI_CHECKS = ROOT / '.github/workflows/melonx-metal-rhi-checks.yml'
ADAPTER_CTRL = ROOT / 'test/melonx_adapter_control.py'

SPIRV_CROSS_COMMIT = '6c09849fe88c48eaed08413aa022aaa136a3a057'
SPIRV_CROSS_SHA256 = 'b81b9956289950570953738e666a031ca32ff64e4fc925eba89f227c42109518'

EXPECTED_MM = {
    'rbx_metal_bindless.mm',
    'rbx_metal_command.mm',
    'rbx_metal_device.mm',
    'rbx_metal_memory.mm',
    'rbx_metal_present.mm',
    'rbx_metal_shader.mm',
    'rbx_metal_telemetry.mm',
}

EXPECTED_CS = {
    'MetalBuffer.cs',
    'MetalCapabilities.cs',
    'MetalCounterEvent.cs',
    'MetalFormatTable.cs',
    'MetalMemoryAllocator.cs',
    'MetalPipeline.cs',
    'MetalRenderer.cs',
    'MetalRendererFoundation.cs',
    'MetalResourceArrays.cs',
    'MetalRhiNative.cs',
    'MetalSampler.cs',
    'MetalShaderProgram.cs',
    'MetalTexture.cs',
    'MetalWindow.cs',
}


def check(cond: bool, msg: str) -> None:
    if not cond:
        raise AssertionError(msg)


def main() -> int:
    header = RHI_H.read_text(encoding='utf-8')
    src_text = '\n'.join(p.read_text(encoding='utf-8') for p in RHI_SRCS)
    cs_native = CS_NATIVE.read_text(encoding='utf-8')
    cs_foundation = CS_FOUNDATION.read_text(encoding='utf-8')

    # 1. File set & ABI version parity
    check({p.name for p in RHI_SRCS} == EXPECTED_MM, f'Unexpected .mm set: {[p.name for p in RHI_SRCS]}')
    check({p.name for p in MANAGED_CS} == EXPECTED_CS, f'Unexpected .cs set: {[p.name for p in MANAGED_CS]}')
    check(SPIRV_LICENSE.is_file(), 'Missing spirv-cross-LICENSE.txt')
    check('#define RBX_METAL_RHI_ABI_VERSION 2u' in header, 'Header missing RBX_METAL_RHI_ABI_VERSION 2u')
    check('internal const uint ExpectedAbiVersion = 2u;' in cs_native, 'C# missing ExpectedAbiVersion = 2u')

    # 2. Function C-ABI 1:1 parity across header, ObjC++ implementations, and C# DirectPInvoke
    check('private const string LibraryName = "RewindBoxMetalRhi";' in cs_native,
          'MetalRhiNative must bind static RewindBoxMetalRhi via DirectPInvoke')
    c_funcs = set(re.findall(
        r'^(?:RBX_METAL_EXPORT\s+)?(?:uint32_t|int32_t|uint64_t|void|const char|rbx_metal_status_t)(?:\s*\*+\s*|\s+)(rbx_metal_[a-z0-9_]+)\s*\(',
        header, re.MULTILINE))
    cs_funcs = set(re.findall(
        r'\[DllImport\((?:LibraryName|"RewindBoxMetalRhi"),\s*EntryPoint\s*=\s*"(rbx_metal_[a-z0-9_]+)"',
        cs_native))
    check(len(c_funcs) >= 50, f'Expected Phases 0-4 C ABI (>=50 functions), found {len(c_funcs)}')
    check(c_funcs == cs_funcs, f'C <-> C# P/Invoke mismatch: {sorted(c_funcs ^ cs_funcs)}')
    for fn in sorted(c_funcs):
        check(re.search(rf'\b{re.escape(fn)}\s*\(', src_text) is not None, f'Missing ObjC++ definition for {fn}')

    # 3. POD struct field count & static_assert checks (17 structs in rbx_metal_device.mm)
    device_mm = (ROOT / 'native/melonx_metal/rhi/src/rbx_metal_device.mm').read_text(encoding='utf-8')
    for st_name in (
        'rbx_metal_caps_t', 'rbx_metal_texture_desc_t', 'rbx_metal_memory_stats_t',
        'rbx_metal_texture_view_desc_t', 'rbx_metal_sampler_desc_t',
        'rbx_metal_shader_binding_t', 'rbx_metal_shader_compile_desc_t',
        'rbx_metal_vertex_attrib_t', 'rbx_metal_vertex_buffer_layout_t',
        'rbx_metal_blend_attachment_t', 'rbx_metal_render_pipeline_desc_t',
        'rbx_metal_depth_stencil_desc_t', 'rbx_metal_viewport_t', 'rbx_metal_scissor_t',
        'rbx_metal_color_attachment_t', 'rbx_metal_render_pass_desc_t', 'rbx_metal_present_desc_t',
    ):
        check(f'static_assert(sizeof({st_name})' in device_mm, f'Missing sizeof static_assert for {st_name}')
    check('public fixed byte DeviceName[128];' in cs_native, 'C# RbxMetalCaps missing fixed DeviceName[128]')

    # 4. MoltenVK default & automatic fallback invariants
    settings = CS_SETTINGS.read_text(encoding='utf-8')
    check('internal string GraphicsBackend = "vulkan";' in settings, 'Default GraphicsBackend must be vulkan')
    check('if (backend != "vulkan" && backend != "metal")' in settings, 'Parse must validate vulkan|metal')
    apply_block = settings.split('internal Options Apply(Options options)', 1)[1].split('return options;', 1)[0]
    check('options.GraphicsBackend' not in apply_block, 'Apply(Options) must not touch options.GraphicsBackend')
    adapter = (ROOT / 'build-utils/melonx/adapt_metal_rhi_foundation.py').read_text(encoding='utf-8')
    check('TryCreateRenderer' in adapter and 'EmbeddedGraphics.PreferMetalBackend' in adapter,
          'Library.cs adapter must gate Metal behind PreferMetalBackend with MoltenVK fallback')
    check('IsFullRenderReady => true' in cs_foundation and 'fallbackToMoltenVk' in cs_foundation,
          'MetalRendererFoundation must mark IsFullRenderReady => true and keep fallbackToMoltenVk')
    dart_ui = DART_UI.read_text(encoding='utf-8')
    check("'vulkan'" in dart_ui and "'metal'" in dart_ui and "settings['graphicsBackend']" in dart_ui,
          'Dart UI selector missing graphicsBackend option')

    # 5. All 12 locales present in ui-strings.json and melonx_library_locale.dart
    ui_data = json.loads(UI_STRINGS.read_text(encoding='utf-8'))
    locales = ui_data['locales']
    check(len(locales) == 12, 'Expected 12 locales')
    dart_loc = DART_LOCALE.read_text(encoding='utf-8')
    for key in (
        'Graphics engine',
        'MoltenVK (default)',
        'Metal (experimental)',
        'MoltenVK remains the default and automatic fallback if Metal is unavailable.',
    ):
        row = ui_data['rows'].get(key)
        check(isinstance(row, list) and len(row) == 12 and all(isinstance(v, str) and v.strip() for v in row),
              f'Missing 12-locale row for {key}')
        for val in row:
            check(json.dumps(val, ensure_ascii=False) in dart_loc, f'Missing translated string {val!r} in Dart locale')

    # 6. Build/prepare/adapter control wiring & pinned SPIRV-Cross checks
    prepare_txt = PREPARE.read_text(encoding='utf-8')
    check('adapt_metal_rhi_foundation' in prepare_txt and 'native/melonx_metal/managed' in prepare_txt,
          'prepare_embedded.py missing metal RHI wiring')
    build_txt = BUILD_CORE.read_text(encoding='utf-8')
    check('REWINDBOX_METAL_RHI_ROOT' in build_txt and 'REWINDBOX_SPIRV_CROSS_ROOT' in build_txt
          and SPIRV_CROSS_COMMIT in build_txt and SPIRV_CROSS_SHA256 in build_txt
          and 'RewindBoxMetalRhi 1: native Metal RHI static library' in build_txt,
          'build_core.sh missing REWINDBOX_METAL_RHI_ROOT, SPIRV-Cross pin, or marker check')
    ci_txt = CI_CHECKS.read_text(encoding='utf-8')
    check(SPIRV_CROSS_COMMIT in ci_txt and SPIRV_CROSS_SHA256 in ci_txt and 'rbx_spirv_cross' in ci_txt,
          'melonx-metal-rhi-checks.yml missing pinned SPIRV-Cross config')
    check('REWINDBOX_SPIRV_CROSS_ROOT' in adapter and 'rbx_spirv_cross' in adapter and "'13'" in adapter,
          'adapt_metal_rhi_foundation.py missing 13-object SPIRV-Cross MSBuild wiring')
    ctrl_txt = ADAPTER_CTRL.read_text(encoding='utf-8')
    check("'adapt_metal_rhi_foundation'" in ctrl_txt, 'test/melonx_adapter_control.py missing adapt_metal_rhi_foundation')

    print(f'OK: Metal RHI Phases 0-4 contract valid ({len(c_funcs)} C-ABI functions, {len(RHI_SRCS)} .mm, {len(MANAGED_CS)} .cs, 12 locales, SPIRV-Cross {SPIRV_CROSS_COMMIT[:12]}, MoltenVK default & fallback intact)')
    return 0


if __name__ == '__main__':
    sys.exit(main())
