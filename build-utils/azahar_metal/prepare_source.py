#!/usr/bin/env python3
"""Downloads, verifies, extracts, and prepares Azahar 2127.0-rc5 for RewindBox's Native Metal Core.

Responsibilities:
  1. Download and SHA-256-verify the pinned Azahar unified source archive (build-utils/azahar_metal/source.json).
  2. Extract into a clean work directory.
  3. Apply the backend-independent ARM64 iOS JIT / Dynarmic / Oaknut / FastInterp / Audio HLE / PICA /
     Right-Eye Disabler hunks from native/azahar/rewindbox-jit.patch (strictly excluding Libretro, Vulkan,
     OpenGL, and host_shaders hunks).
  4. Copy RewindBox's native Metal renderer (native/azahar_metal/renderer_metal/*) and CoreAudio sink
     (native/azahar_metal/audio/*) into src/video_core/renderer_metal/ and src/audio_core/.
  5. Wire ENABLE_METAL, HAVE_COREAUDIO, Settings::GraphicsAPI::Metal, and iOS arm64 CMake fixes cleanly.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SOURCE_JSON = ROOT / 'build-utils' / 'azahar_metal' / 'source.json'
NATIVE_DIR = ROOT / 'native' / 'azahar_metal'
REWINDBOX_JIT_PATCH = ROOT / 'native' / 'azahar' / 'rewindbox-jit.patch'

# Backend-independent optimization hunks reused from RewindBox's validated Azahar iOS patch:
# dual-mapped W^X Oaknut/Dynarmic ARM64 JIT, FastDispatch table, FastInterp, Audio HLE,
# RightEyeDisabler, PICA, RasterizerCache (RT retention, bounded 96 MiB recycling, O(1) caches,
# 2-rect Morton wrap copy, full-level fill), RasterizerAccelerated (assign_if_changed, CPU
# pre-normalized directional lights, vertex depth_map), and Shader Config/Uniforms (TEV constant
# folding, backward liveness, LodFreeUnits, dirty-bitmask VSPicaUniformData).
ALLOWED_PATCH_PREFIXES = (
    'externals/dynarmic/',
    'externals/oaknut/',
    'src/common/settings.h',
    'src/common/zstd_compression.',
    'src/core/',
    'src/audio_core/',
    'src/video_core/gpu.cpp',
    'src/video_core/right_eye_disabler.',
    'src/video_core/pica/',
    'src/video_core/rasterizer_accelerated.',
    'src/video_core/rasterizer_cache/',
    'src/video_core/rasterizer_interface.h',
    'src/video_core/shader/generator/profile.h',
    'src/video_core/shader/generator/pica_fs_config.',
    'src/video_core/shader/generator/shader_uniforms.',
    'src/video_core/shader/shader_jit',
)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open('rb') as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def ensure_archive(spec: dict, cache_dir: Path) -> Path:
    cache_dir.mkdir(parents=True, exist_ok=True)
    archive = cache_dir / spec['archive_name']
    expected = spec['archive_sha256']
    if archive.is_file() and sha256_file(archive) == expected:
        print(f'[azahar-metal] Reusing verified archive {archive}')
        return archive
    print(f"[azahar-metal] Downloading {spec['archive_url']} ...")
    tmp = archive.with_suffix('.tmp')
    req = urllib.request.Request(spec['archive_url'], headers={'User-Agent': 'RewindBox-AzaharMetal-Builder/1.0'})
    with urllib.request.urlopen(req, timeout=180) as resp, tmp.open('wb') as out:
        shutil.copyfileobj(resp, out, length=1024 * 1024)
    digest = sha256_file(tmp)
    if digest != expected:
        tmp.unlink(missing_ok=True)
        raise SystemExit(f'Archive SHA-256 mismatch: got {digest}, expected {expected}')
    tmp.replace(archive)
    print(f'[azahar-metal] Verified archive SHA-256: {digest}')
    return archive


def filter_and_apply_jit_patch(src_dir: Path) -> None:
    if not REWINDBOX_JIT_PATCH.is_file():
        raise SystemExit(f'Missing {REWINDBOX_JIT_PATCH}')
    raw = REWINDBOX_JIT_PATCH.read_text(encoding='utf-8')
    parts = re.split(r'(?=^diff --git a/)', raw, flags=re.MULTILINE)
    kept = []
    kept_files = []
    for part in parts:
        if not part.startswith('diff --git a/'):
            continue
        first = part.splitlines()[0]
        m = re.match(r'^diff --git a/(\S+) b/(\S+)', first)
        if not m:
            continue
        rel = m.group(1)
        if any(rel.startswith(prefix) for prefix in ALLOWED_PATCH_PREFIXES):
            kept.append(part)
            kept_files.append(rel)
    if not kept:
        raise SystemExit('No backend-independent hunks matched in rewindbox-jit.patch')
    filtered_path = src_dir.parent / 'azahar-metal-filtered-jit.patch'
    filtered_path.write_text(''.join(kept), encoding='utf-8', newline='\n')
    print(f'[azahar-metal] Applying {len(kept_files)} backend-independent ARM64/JIT/PICA/Audio hunks...')
    res = subprocess.run(
        ['patch', '-p1', '--batch', '--forward', '-i', str(filtered_path)],
        cwd=str(src_dir),
        capture_output=True,
        text=True,
    )
    if res.returncode != 0:
        print(res.stdout)
        print(res.stderr, file=sys.stderr)
        raise SystemExit(f'Failed to apply filtered JIT/PICA/Audio patch (exit {res.returncode})')
    print(f'[azahar-metal] Applied {len(kept_files)} hunks cleanly.')


def replace_once(path: Path, old: str, new: str, label: str) -> None:
    text = path.read_text(encoding='utf-8')
    if new in text:
        return
    if old not in text:
        raise SystemExit(f'Patch anchor not found ({label}) in {path}')
    path.write_text(text.replace(old, new, 1), encoding='utf-8', newline='\n')


def wire_metal_and_coreaudio(src_dir: Path) -> None:
    # 1. Copy native Metal renderer & CoreAudio sink sources into Azahar source tree
    metal_dst = src_dir / 'src' / 'video_core' / 'renderer_metal'
    if metal_dst.exists():
        shutil.rmtree(metal_dst)
    shutil.copytree(NATIVE_DIR / 'renderer_metal', metal_dst)

    audio_dst = src_dir / 'src' / 'audio_core'
    for name in ('coreaudio_sink.h', 'coreaudio_sink.mm'):
        shutil.copy2(NATIVE_DIR / 'audio' / name, audio_dst / name)

    # 2. Root CMakeLists.txt: preserve caller's CMAKE_OSX_DEPLOYMENT_TARGET, add ENABLE_METAL & ENABLE_COREAUDIO,
    #    and include AzaharMetalCore target when requested.
    root_cmake = src_dir / 'CMakeLists.txt'
    replace_once(
        root_cmake,
        '    if (IOS)\n        # Minimum iOS 14\n        set(CMAKE_OSX_DEPLOYMENT_TARGET "14.0")',
        '    if (IOS)\n        if (NOT CMAKE_OSX_DEPLOYMENT_TARGET)\n            set(CMAKE_OSX_DEPLOYMENT_TARGET "18.0")\n        endif()',
        'ios deployment target',
    )
    replace_once(
        root_cmake,
        'CMAKE_DEPENDENT_OPTION(ENABLE_VULKAN "Enables the Vulkan renderer" ON "NOT (BSD MATCHES \\"NetBSD\\")" OFF)',
        'CMAKE_DEPENDENT_OPTION(ENABLE_VULKAN "Enables the Vulkan renderer" ON "NOT (BSD MATCHES \\"NetBSD\\")" OFF)\n'
        'option(ENABLE_METAL "Enables the native Apple Metal renderer" OFF)\n'
        'option(ENABLE_COREAUDIO "Enables the native Apple CoreAudio sink" OFF)',
        'metal/coreaudio options',
    )
    replace_once(
        root_cmake,
        'add_subdirectory(src)',
        'add_subdirectory(src)\n'
        'if (DEFINED NEO_AZAHAR_METAL_TARGET_CMAKE AND EXISTS "${NEO_AZAHAR_METAL_TARGET_CMAKE}")\n'
        '    include("${NEO_AZAHAR_METAL_TARGET_CMAKE}")\n'
        'endif()',
        'include AzaharMetalCore target',
    )

    # 3. src/CMakeLists.txt: Apple Clang arm64 iOS does not support -fstack-clash-protection; define ENABLE_METAL
    src_cmake = src_dir / 'src' / 'CMakeLists.txt'
    replace_once(
        src_cmake,
        '    if (NOT ENABLE_LIBRETRO)\n        add_compile_options(\n            -Wp,-D_GLIBCXX_ASSERTIONS\n            -fstack-clash-protection\n        )\n    endif()',
        '    if (NOT ENABLE_LIBRETRO AND NOT IOS)\n        add_compile_options(\n            -Wp,-D_GLIBCXX_ASSERTIONS\n            -fstack-clash-protection\n        )\n    endif()',
        'guard stack-clash-protection on iOS',
    )
    replace_once(
        src_cmake,
        'if(ENABLE_VULKAN)\n    add_compile_definitions(ENABLE_VULKAN)\nendif()',
        'if(ENABLE_VULKAN)\n    add_compile_definitions(ENABLE_VULKAN)\nendif()\n'
        'if(ENABLE_METAL)\n    add_compile_definitions(ENABLE_METAL)\nendif()',
        'define ENABLE_METAL',
    )

    # 4. src/common/settings.h and src/common/settings.cpp: add GraphicsAPI::Metal = 3
    settings_h = src_dir / 'src' / 'common' / 'settings.h'
    replace_once(
        settings_h,
        'enum class GraphicsAPI {\n    Software = 0,\n    OpenGL = 1,\n    Vulkan = 2,\n};',
        'enum class GraphicsAPI {\n    Software = 0,\n    OpenGL = 1,\n    Vulkan = 2,\n    Metal = 3,\n};',
        'GraphicsAPI::Metal enum',
    )
    replace_once(
        settings_h,
        '#elif defined(ENABLE_VULKAN)\n        GraphicsAPI::Vulkan,\n#elif defined(ENABLE_SOFTWARE_RENDERER)\n        GraphicsAPI::Software,\n#else\n// TODO: Add a null renderer backend for this, perhaps.\n#error "At least one renderer must be enabled."\n#endif\n        GraphicsAPI::Software, GraphicsAPI::Vulkan, Keys::graphics_api};',
        '#elif defined(ENABLE_METAL)\n        GraphicsAPI::Metal,\n#elif defined(ENABLE_VULKAN)\n        GraphicsAPI::Vulkan,\n#elif defined(ENABLE_SOFTWARE_RENDERER)\n        GraphicsAPI::Software,\n#else\n// TODO: Add a null renderer backend for this, perhaps.\n#error "At least one renderer must be enabled."\n#endif\n        GraphicsAPI::Software, GraphicsAPI::Metal, Keys::graphics_api};',
        'GraphicsAPI default and upper bound',
    )

    settings_cpp = src_dir / 'src' / 'common' / 'settings.cpp'
    replace_once(
        settings_cpp,
        '    case GraphicsAPI::Vulkan:\n        return "Vulkan";',
        '    case GraphicsAPI::Vulkan:\n        return "Vulkan";\n    case GraphicsAPI::Metal:\n        return "Metal";',
        'GetGraphicsAPIName Metal',
    )

    # 5. src/video_core/video_core.cpp: dispatch GraphicsAPI::Metal -> Metal::RendererMetal
    video_core_cpp = src_dir / 'src' / 'video_core' / 'video_core.cpp'
    replace_once(
        video_core_cpp,
        '#ifdef ENABLE_VULKAN\n#include "video_core/renderer_vulkan/renderer_vulkan.h"\n#endif',
        '#ifdef ENABLE_VULKAN\n#include "video_core/renderer_vulkan/renderer_vulkan.h"\n#endif\n'
        '#ifdef ENABLE_METAL\n#include "video_core/renderer_metal/renderer_metal.h"\n#endif',
        'include renderer_metal.h',
    )
    replace_once(
        video_core_cpp,
        '#ifdef ENABLE_OPENGL\n    case Settings::GraphicsAPI::OpenGL:\n        return std::make_unique<OpenGL::RendererOpenGL>(system, pica, emu_window, secondary_window);\n#endif',
        '#ifdef ENABLE_OPENGL\n    case Settings::GraphicsAPI::OpenGL:\n        return std::make_unique<OpenGL::RendererOpenGL>(system, pica, emu_window, secondary_window);\n#endif\n'
        '#ifdef ENABLE_METAL\n    case Settings::GraphicsAPI::Metal:\n        return Metal::CreateRendererMetal(system, pica, emu_window, secondary_window);\n#endif',
        'case GraphicsAPI::Metal',
    )
    replace_once(
        video_core_cpp,
        '#elif ENABLE_SOFTWARE_RENDERER\n        return std::make_unique<SwRenderer::RendererSoftware>(system, pica, emu_window);\n#else',
        '#elif ENABLE_METAL\n        return Metal::CreateRendererMetal(system, pica, emu_window, secondary_window);\n#elif ENABLE_SOFTWARE_RENDERER\n        return std::make_unique<SwRenderer::RendererSoftware>(system, pica, emu_window);\n#else',
        'fallback GraphicsAPI::Metal',
    )

    # 6. src/video_core/CMakeLists.txt: compile renderer_metal/*.{cpp,mm} with ARC + Metal frameworks
    vc_cmake = src_dir / 'src' / 'video_core' / 'CMakeLists.txt'
    metal_block = """if (ENABLE_METAL)
    set(METAL_OBJCXX_SOURCES
        renderer_metal/mtl_blit_helper.mm
        renderer_metal/mtl_frame_interpolator.mm
        renderer_metal/mtl_instance.mm
        renderer_metal/mtl_live_debug.mm
        renderer_metal/mtl_master_semaphore.mm
        renderer_metal/mtl_pipeline_cache.mm
        renderer_metal/mtl_rasterizer.mm
        renderer_metal/mtl_rasterizer_cache.mm
        renderer_metal/mtl_render_manager.mm
        renderer_metal/mtl_scheduler.mm
        renderer_metal/mtl_stream_buffer.mm
        renderer_metal/mtl_texture_runtime.mm
        renderer_metal/renderer_metal.mm
    )
    target_sources(video_core PRIVATE
        ${METAL_OBJCXX_SOURCES}
        renderer_metal/msl_fs_shader_gen.cpp
        renderer_metal/msl_fs_shader_gen.h
        renderer_metal/msl_shader_decompiler.cpp
        renderer_metal/msl_shader_decompiler.h
        renderer_metal/msl_shader_gen.cpp
        renderer_metal/msl_shader_gen.h
        renderer_metal/mtl_blit_helper.h
        renderer_metal/mtl_common.h
        renderer_metal/mtl_frame_interpolator.h
        renderer_metal/mtl_instance.h
        renderer_metal/mtl_live_debug.h
        renderer_metal/mtl_master_semaphore.h
        renderer_metal/mtl_pipeline_cache.h
        renderer_metal/mtl_rasterizer.h
        renderer_metal/mtl_render_manager.h
        renderer_metal/mtl_scheduler.h
        renderer_metal/mtl_stream_buffer.h
        renderer_metal/mtl_texture_runtime.h
        renderer_metal/pica_to_mtl.h
        renderer_metal/renderer_metal.h
    )
    set_source_files_properties(${METAL_OBJCXX_SOURCES} PROPERTIES COMPILE_OPTIONS "-fobjc-arc")
    target_link_libraries(video_core PRIVATE
        "-framework Metal"
        "-weak_framework MetalFX"
        "-framework QuartzCore"
        "-framework Foundation"
    )
endif()
"""
    replace_once(
        vc_cmake,
        'if(ENABLE_SDL2)',
        metal_block + '\nif(ENABLE_SDL2)',
        'add ENABLE_METAL to video_core',
    )

    # 7. src/audio_core/{CMakeLists.txt,sink_details.h,sink_details.cpp}: add CoreAudio sink
    ac_cmake = src_dir / 'src' / 'audio_core' / 'CMakeLists.txt'
    replace_once(
        ac_cmake,
        '    $<$<BOOL:${ENABLE_OPENAL}>:openal_input.cpp openal_input.h openal_sink.cpp openal_sink.h>\n)',
        '    $<$<BOOL:${ENABLE_OPENAL}>:openal_input.cpp openal_input.h openal_sink.cpp openal_sink.h>\n'
        '    $<$<BOOL:${ENABLE_COREAUDIO}>:coreaudio_sink.mm coreaudio_sink.h>\n)',
        'add coreaudio_sink to audio_core sources',
    )
    replace_once(
        ac_cmake,
        'if (CITRA_USE_PRECOMPILED_HEADERS)',
        'if(ENABLE_COREAUDIO)\n'
        '    set_source_files_properties(coreaudio_sink.mm PROPERTIES COMPILE_OPTIONS "-fobjc-arc")\n'
        '    target_link_libraries(audio_core PRIVATE "-framework AudioToolbox" "-framework AVFoundation" "-framework CoreAudio" "-framework Foundation")\n'
        '    target_compile_definitions(audio_core PUBLIC HAVE_COREAUDIO)\n'
        'endif()\n\n'
        'if (CITRA_USE_PRECOMPILED_HEADERS)',
        'enable HAVE_COREAUDIO in audio_core',
    )

    sink_h = src_dir / 'src' / 'audio_core' / 'sink_details.h'
    replace_once(
        sink_h,
        '#ifdef HAVE_LIBRETRO\n    LibRetro = 5,\n#endif\n};',
        '#ifdef HAVE_LIBRETRO\n    LibRetro = 5,\n#endif\n#ifdef HAVE_COREAUDIO\n    CoreAudio = 6,\n#endif\n};',
        'SinkType::CoreAudio',
    )

    sink_cpp = src_dir / 'src' / 'audio_core' / 'sink_details.cpp'
    replace_once(
        sink_cpp,
        '#ifdef HAVE_OPENAL\n#include "audio_core/openal_sink.h"\n#endif',
        '#ifdef HAVE_OPENAL\n#include "audio_core/openal_sink.h"\n#endif\n'
        '#ifdef HAVE_COREAUDIO\n#include "audio_core/coreaudio_sink.h"\n#endif',
        'include coreaudio_sink.h',
    )
    replace_once(
        sink_cpp,
        'constexpr std::array sink_details = {\n#ifdef HAVE_LIBRETRO',
        'constexpr std::array sink_details = {\n'
        '#ifdef HAVE_COREAUDIO\n'
        '    SinkDetails{SinkType::CoreAudio, "CoreAudio",\n'
        '                [](std::string_view device_id) -> std::unique_ptr<Sink> {\n'
        '                    return std::make_unique<CoreAudioSink>(device_id);\n'
        '                },\n'
        '                &ListCoreAudioSinkDevices},\n'
        '#endif\n'
        '#ifdef HAVE_LIBRETRO',
        'register CoreAudioSink in sink_details',
    )

    # 7b. src/audio_core/codec.cpp: fix DecodeADPCM odd-sample 4-byte heap overrun past ret.end().
    #     rewindbox-jit.patch decodes (rem_samples + 1) / 2 byte pairs unconditionally (writing 2
    #     stereo samples per pair), overflowing ret by 1 StereoSample16 whenever sample_count is odd.
    codec_cpp = src_dir / 'src' / 'audio_core' / 'codec.cpp'
    replace_once(
        codec_cpp,
        '    const auto decode_frame = [&](const std::size_t framei, const std::size_t byte_pairs) {',
        '    const auto decode_frame = [&](const std::size_t framei, const std::size_t samples_in_frame) {',
        'DecodeADPCM lambda signature',
    )
    replace_once(
        codec_cpp,
        '        for (std::size_t pair = 0; pair < byte_pairs; ++pair) {\n'
        '            const u8 byte = frame_ptr[1 + pair];\n'
        '            const s16 sample1 = decode_sample(SIGNED_NIBBLES[byte >> 4]);\n'
        '            *out_it++ = {sample1, sample1};\n'
        '            const s16 sample2 = decode_sample(SIGNED_NIBBLES[byte & 0xF]);\n'
        '            *out_it++ = {sample2, sample2};\n'
        '        }\n'
        '    };\n\n'
        '    for (std::size_t framei = 0; framei < full_frames; ++framei) {\n'
        '        decode_frame(framei, SAMPLES_PER_FRAME / 2);\n'
        '    }\n'
        '    if (rem_samples != 0) {\n'
        '        decode_frame(full_frames, (rem_samples + 1) / 2);\n'
        '    }',
        '        const std::size_t full_pairs = samples_in_frame / 2;\n'
        '        for (std::size_t pair = 0; pair < full_pairs; ++pair) {\n'
        '            const u8 byte = frame_ptr[1 + pair];\n'
        '            const s16 sample1 = decode_sample(SIGNED_NIBBLES[byte >> 4]);\n'
        '            *out_it++ = {sample1, sample1};\n'
        '            const s16 sample2 = decode_sample(SIGNED_NIBBLES[byte & 0xF]);\n'
        '            *out_it++ = {sample2, sample2};\n'
        '        }\n'
        '        if ((samples_in_frame & 1) != 0) {\n'
        '            const u8 byte = frame_ptr[1 + full_pairs];\n'
        '            const s16 sample1 = decode_sample(SIGNED_NIBBLES[byte >> 4]);\n'
        '            *out_it++ = {sample1, sample1};\n'
        '        }\n'
        '    };\n\n'
        '    for (std::size_t framei = 0; framei < full_frames; ++framei) {\n'
        '        decode_frame(framei, SAMPLES_PER_FRAME);\n'
        '    }\n'
        '    if (rem_samples != 0) {\n'
        '        decode_frame(full_frames, rem_samples);\n'
        '    }',
        'DecodeADPCM odd-sample overrun guard',
    )

    # 7c. src/video_core/shader/generator/pica_fs_config.cpp: treat WrapMode::ClampToBorder2
    #     identically to WrapMode::ClampToBorder so MSL emulates border color on ClampToBorder2.
    fs_config_cpp = src_dir / 'src' / 'video_core' / 'shader' / 'generator' / 'pica_fs_config.cpp'
    replace_once(
        fs_config_cpp,
        '        requested_wrap[tex_index].s =\n'
        '            pica_textures[tex_index].config.wrap_s == WrapMode::ClampToBorder\n'
        '                ? WrapMode::ClampToBorder\n'
        '                : WrapMode::ClampToEdge;\n'
        '        requested_wrap[tex_index].t =\n'
        '            pica_textures[tex_index].config.wrap_t == WrapMode::ClampToBorder\n'
        '                ? WrapMode::ClampToBorder\n'
        '                : WrapMode::ClampToEdge;',
        '        const auto ws = pica_textures[tex_index].config.wrap_s.Value();\n'
        '        const auto wt = pica_textures[tex_index].config.wrap_t.Value();\n'
        '        requested_wrap[tex_index].s =\n'
        '            (ws == WrapMode::ClampToBorder || ws == WrapMode::ClampToBorder2)\n'
        '                ? WrapMode::ClampToBorder\n'
        '                : WrapMode::ClampToEdge;\n'
        '        requested_wrap[tex_index].t =\n'
        '            (wt == WrapMode::ClampToBorder || wt == WrapMode::ClampToBorder2)\n'
        '                ? WrapMode::ClampToBorder\n'
        '                : WrapMode::ClampToEdge;',
        'treat ClampToBorder2 as ClampToBorder in pica_fs_config',
    )
    replace_once(
        fs_config_cpp,
        '    bool needs_minmax = false;\n'
        '    if (hw_blend_enable && !no_color_out) {\n'
        '        if ((eff_color_mask & 0x7u) != 0) {\n'
        '            const auto rgb_eq = output_merger.alpha_blending.blend_equation_rgb.Value();\n'
        '            if (rgb_eq == Pica::FramebufferRegs::BlendEquation::Min ||\n'
        '                rgb_eq == Pica::FramebufferRegs::BlendEquation::Max) {\n'
        '                requested_rgb_blend.eq = rgb_eq;\n'
        '                requested_rgb_blend.src_factor = output_merger.alpha_blending.factor_source_rgb;\n'
        '                requested_rgb_blend.dst_factor = output_merger.alpha_blending.factor_dest_rgb;\n'
        '                needs_minmax = true;\n'
        '            }\n'
        '        }\n'
        '\n'
        '        if ((eff_color_mask & 0x8u) != 0) {\n'
        '            const auto alpha_eq = output_merger.alpha_blending.blend_equation_a.Value();\n'
        '            if (alpha_eq == Pica::FramebufferRegs::BlendEquation::Min ||\n'
        '                alpha_eq == Pica::FramebufferRegs::BlendEquation::Max) {\n'
        '                requested_alpha_blend.eq = alpha_eq;\n'
        '                requested_alpha_blend.src_factor = output_merger.alpha_blending.factor_source_a;\n'
        '                requested_alpha_blend.dst_factor = output_merger.alpha_blending.factor_dest_a;\n'
        '                needs_minmax = true;\n'
        '            }\n'
        '        }\n'
        '    }',
        '    bool needs_minmax = false;\n'
        '    if (hw_blend_enable && !no_color_out) {\n'
        '        const auto rgb_eq = output_merger.alpha_blending.blend_equation_rgb.Value();\n'
        '        const auto alpha_eq = output_merger.alpha_blending.blend_equation_a.Value();\n'
        '        const bool rgb_is_minmax =\n'
        '            (eff_color_mask & 0x7u) != 0 &&\n'
        '            (rgb_eq == Pica::FramebufferRegs::BlendEquation::Min ||\n'
        '             rgb_eq == Pica::FramebufferRegs::BlendEquation::Max);\n'
        '        const bool alpha_is_minmax =\n'
        '            (eff_color_mask & 0x8u) != 0 &&\n'
        '            (alpha_eq == Pica::FramebufferRegs::BlendEquation::Min ||\n'
        '             alpha_eq == Pica::FramebufferRegs::BlendEquation::Max);\n'
        '        if (rgb_is_minmax || alpha_is_minmax) {\n'
        '            needs_minmax = true;\n'
        '            if ((eff_color_mask & 0x7u) != 0) {\n'
        '                requested_rgb_blend.eq = rgb_eq;\n'
        '                requested_rgb_blend.src_factor = output_merger.alpha_blending.factor_source_rgb;\n'
        '                requested_rgb_blend.dst_factor = output_merger.alpha_blending.factor_dest_rgb;\n'
        '            }\n'
        '            if ((eff_color_mask & 0x8u) != 0) {\n'
        '                requested_alpha_blend.eq = alpha_eq;\n'
        '                requested_alpha_blend.src_factor = output_merger.alpha_blending.factor_source_a;\n'
        '                requested_alpha_blend.dst_factor = output_merger.alpha_blending.factor_dest_a;\n'
        '            }\n'
        '        }\n'
        '    }',
        'emulate both active RGB and Alpha channels when Min/Max triggers framebuffer fetch',
    )

    # 7d. src/core/savestate.cpp: allow loading CST\x1B savestates created by Vulkan/Libretro
    #     builds from the same Azahar 2127.0-rc5 series even if Common::g_scm_rev differs.
    savestate_cpp = src_dir / 'src' / 'core' / 'savestate.cpp'
    replace_once(
        savestate_cpp,
        '    std::string revision = fmt::format("{:02x}", fmt::join(header.revision, ""));\n'
        '    if (revision != Common::g_scm_rev) {\n'
        '        LOG_ERROR(Core,\n'
        '                  "Save state file created from a different revision (core: {}, savestate: {})",\n'
        '                  Common::g_scm_rev, revision);\n'
        '        return false;\n'
        '    }',
        '    std::string revision = fmt::format("{:02x}", fmt::join(header.revision, ""));\n'
        '    if (revision != Common::g_scm_rev) {\n'
        '        LOG_WARNING(Core,\n'
        '                    "Save state revision mismatch (core: {}, savestate: {}); continuing load",\n'
        '                    Common::g_scm_rev, revision);\n'
        '    }',
        'allow cross-revision LoadStateBuffer for Vulkan/Metal savestate compatibility',
    )

    # 7e. src/common/file_util.{h,cpp} + 7 Core::FileSys archives: remap stale iOS sandbox
    #     container UUID host paths serialized inside save states back to the active RewindBox
    #     user paths (preserves CST binary format and allows in-game saves to persist after
    #     loading Vulkan or older-IPA save states).
    file_util_h = src_dir / 'src' / 'common' / 'file_util.h'
    replace_once(
        file_util_h,
        '// Replaces install-specific paths with standard placeholders, and back again\n'
        'std::string SerializePath(const std::string& input, bool is_saving);',
        '// Replaces install-specific paths with standard placeholders, and back again\n'
        'std::string SerializePath(const std::string& input, bool is_saving);\n\n'
        '// Remaps stale sandbox/container host paths (e.g. from loaded save states) to the\n'
        '// current UserPath sub-directories while preserving relative save/NAND paths.\n'
        'void RemapHostPath(std::string& path, bool is_directory = false);',
        'declare FileUtil::RemapHostPath',
    )

    file_util_cpp = src_dir / 'src' / 'common' / 'file_util.cpp'
    replace_once(
        file_util_cpp,
        'std::string SerializePath(const std::string& input, bool is_saving) {\n'
        '    auto result = input;\n'
        '    StringReplace(result, "%CITRA_ROM_FILE%", g_currentRomPath, is_saving);\n'
        '    StringReplace(result, "%CITRA_USER_DIR%", GetUserPath(UserPath::UserDir), is_saving);\n'
        '    StringReplace(result, "%CITRA_USER_SDMC%", GetUserPath(UserPath::SDMCDir), is_saving);\n'
        '    StringReplace(result, "%CITRA_USER_NAND%", GetUserPath(UserPath::NANDDir), is_saving);\n'
        '    return result;\n'
        '}',
        'void RemapHostPath(std::string& path, bool is_directory) {\n'
        '    if (path.empty()) {\n'
        '        return;\n'
        '    }\n'
        '    std::string normalized = path;\n'
        '    for (char& ch : normalized) {\n'
        '        if (ch == \'\\\\\') {\n'
        '            ch = \'/\';\n'
        '        }\n'
        '    }\n'
        '    struct Mapping {\n'
        '        std::string_view marker;\n'
        '        std::string_view exact_suffix;\n'
        '        UserPath user_path;\n'
        '    };\n'
        '    static constexpr std::array<Mapping, 6> kMappings{{\n'
        '        {"/sdmc/", "/sdmc", UserPath::SDMCDir},\n'
        '        {"/nand/", "/nand", UserPath::NANDDir},\n'
        '        {"/sysdata/", "/sysdata", UserPath::SysDataDir},\n'
        '        {"/cheats/", "/cheats", UserPath::CheatsDir},\n'
        '        {"/load/", "/load", UserPath::LoadDir},\n'
        '        {"/states/", "/states", UserPath::StatesDir},\n'
        '    }};\n'
        '    auto ensure_trailing_sep = [](std::string s) -> std::string {\n'
        '        if (!s.empty() && s.back() != \'/\' && s.back() != \'\\\\\') {\n'
        '            s.push_back(DIR_SEP_CHR);\n'
        '        }\n'
        '        return s;\n'
        '    };\n'
        '    std::string remapped;\n'
        '    for (const auto& m : kMappings) {\n'
        '        const auto pos = normalized.find(m.marker);\n'
        '        if (pos != std::string::npos) {\n'
        '            remapped = ensure_trailing_sep(GetUserPath(m.user_path));\n'
        '            remapped.append(std::string_view(normalized).substr(pos + m.marker.size()));\n'
        '            break;\n'
        '        }\n'
        '        if (normalized.size() >= m.exact_suffix.size() &&\n'
        '            normalized.compare(normalized.size() - m.exact_suffix.size(),\n'
        '                               m.exact_suffix.size(), m.exact_suffix) == 0) {\n'
        '            remapped = ensure_trailing_sep(GetUserPath(m.user_path));\n'
        '            break;\n'
        '        }\n'
        '    }\n'
        '    if (remapped.empty()) {\n'
        '        static constexpr std::string_view kAzaharMarker = "/Azahar/Azahar/";\n'
        '        const auto az_pos = normalized.find(kAzaharMarker);\n'
        '        if (az_pos != std::string::npos) {\n'
        '            remapped = ensure_trailing_sep(GetUserPath(UserPath::UserDir));\n'
        '            remapped.append(std::string_view(normalized).substr(az_pos + kAzaharMarker.size()));\n'
        '        }\n'
        '    }\n'
        '    if (remapped.empty()) {\n'
        '        static constexpr std::string_view kDocsAzahar = "/Documents/Libretro/Saves/Azahar/Azahar/";\n'
        '        const auto dpos = normalized.find(kDocsAzahar);\n'
        '        if (dpos != std::string::npos) {\n'
        '            remapped = ensure_trailing_sep(GetUserPath(UserPath::UserDir));\n'
        '            remapped.append(std::string_view(normalized).substr(dpos + kDocsAzahar.size()));\n'
        '        }\n'
        '    }\n'
        '    if (!remapped.empty() && remapped != path) {\n'
        '        if (is_directory) {\n'
        '            CreateFullPath(ensure_trailing_sep(remapped));\n'
        '        } else {\n'
        '            const auto last_sep = remapped.find_last_of(\'/\');\n'
        '            if (last_sep != std::string::npos) {\n'
        '                CreateFullPath(remapped.substr(0, last_sep + 1));\n'
        '            }\n'
        '        }\n'
        '        path = std::move(remapped);\n'
        '    }\n'
        '}\n\n'
        'std::string SerializePath(const std::string& input, bool is_saving) {\n'
        '    auto result = input;\n'
        '    StringReplace(result, "%CITRA_ROM_FILE%", g_currentRomPath, is_saving);\n'
        '    StringReplace(result, "%CITRA_USER_DIR%", GetUserPath(UserPath::UserDir), is_saving);\n'
        '    StringReplace(result, "%CITRA_USER_SDMC%", GetUserPath(UserPath::SDMCDir), is_saving);\n'
        '    StringReplace(result, "%CITRA_USER_NAND%", GetUserPath(UserPath::NANDDir), is_saving);\n'
        '    if (!is_saving) {\n'
        '        RemapHostPath(result, false);\n'
        '    }\n'
        '    return result;\n'
        '}',
        'implement FileUtil::RemapHostPath and use in SerializePath',
    )

    for rel_path, inc_anchor, ser_old, ser_new, label in (
        (
            'src/core/file_sys/archive_source_sd_savedata.h',
            '#include "common/file_util.h"\n#include "core/file_sys/archive_backend.h"',
            '        ar& boost::serialization::base_object<ArticCacheProvider>(*this);\n'
            '        ar & mount_point;',
            '        ar& boost::serialization::base_object<ArticCacheProvider>(*this);\n'
            '        ar & mount_point;\n'
            '        if (Archive::is_loading::value) {\n'
            '            FileUtil::RemapHostPath(mount_point, true);\n'
            '        }',
            'remap ArchiveSource_SDSaveData::mount_point',
        ),
        (
            'src/core/file_sys/savedata_archive.h',
            '#include "common/file_util.h"\n#include "core/file_sys/archive_backend.h"',
            '        ar& boost::serialization::base_object<ArchiveBackend>(*this);\n'
            '        ar & mount_point;\n'
            '        ar & allow_zero_size_create;',
            '        ar& boost::serialization::base_object<ArchiveBackend>(*this);\n'
            '        ar & mount_point;\n'
            '        ar & allow_zero_size_create;\n'
            '        if (Archive::is_loading::value) {\n'
            '            FileUtil::RemapHostPath(mount_point, true);\n'
            '        }',
            'remap SaveDataArchive::mount_point',
        ),
        (
            'src/core/file_sys/archive_extsavedata.h',
            '#include "common/file_util.h"\n#include "core/file_sys/archive_backend.h"',
            '        ar & type;\n'
            '        ar & mount_point;',
            '        ar & type;\n'
            '        ar & mount_point;\n'
            '        if (Archive::is_loading::value) {\n'
            '            FileUtil::RemapHostPath(mount_point, true);\n'
            '        }',
            'remap ArchiveFactory_ExtSaveData::mount_point',
        ),
        (
            'src/core/file_sys/archive_sdmc.h',
            '#include "common/file_util.h"\n#include "core/file_sys/archive_backend.h"',
            '        ar& boost::serialization::base_object<ArchiveBackend>(*this);\n'
            '        ar & mount_point;',
            '        ar& boost::serialization::base_object<ArchiveBackend>(*this);\n'
            '        ar & mount_point;\n'
            '        if (Archive::is_loading::value) {\n'
            '            FileUtil::RemapHostPath(mount_point, true);\n'
            '        }',
            'remap SDMCArchive::mount_point',
        ),
        (
            'src/core/file_sys/archive_sdmc.h',
            None,
            '        ar& boost::serialization::base_object<ArchiveFactory>(*this);\n'
            '        ar & sdmc_directory;',
            '        ar& boost::serialization::base_object<ArchiveFactory>(*this);\n'
            '        ar & sdmc_directory;\n'
            '        if (Archive::is_loading::value) {\n'
            '            FileUtil::RemapHostPath(sdmc_directory, true);\n'
            '        }',
            'remap ArchiveFactory_SDMC::sdmc_directory',
        ),
        (
            'src/core/file_sys/archive_sdmcwriteonly.h',
            None,
            '        ar& boost::serialization::base_object<ArchiveFactory>(*this);\n'
            '        ar & sdmc_directory;',
            '        ar& boost::serialization::base_object<ArchiveFactory>(*this);\n'
            '        ar & sdmc_directory;\n'
            '        if (Archive::is_loading::value) {\n'
            '            FileUtil::RemapHostPath(sdmc_directory, true);\n'
            '        }',
            'remap ArchiveFactory_SDMCWriteOnly::sdmc_directory',
        ),
        (
            'src/core/file_sys/archive_systemsavedata.h',
            '#include "common/file_util.h"\n#include "core/file_sys/archive_backend.h"',
            '        ar& boost::serialization::base_object<ArchiveFactory>(*this);\n'
            '        ar & base_path;',
            '        ar& boost::serialization::base_object<ArchiveFactory>(*this);\n'
            '        ar & base_path;\n'
            '        if (Archive::is_loading::value) {\n'
            '            FileUtil::RemapHostPath(base_path, true);\n'
            '        }',
            'remap ArchiveFactory_SystemSaveData::base_path',
        ),
    ):
        fpath = src_dir / rel_path
        if inc_anchor is not None:
            replace_once(
                fpath,
                '#include "core/file_sys/archive_backend.h"',
                inc_anchor,
                f'include file_util.h in {rel_path}',
            )
        replace_once(fpath, ser_old, ser_new, label)

    # 7f. src/video_core/rasterizer_cache/rasterizer_cache.h: bound Metal texture recycle budget
    #     at 24 MiB to reflect Metal Depth32Float_Stencil8 (8 B/px) and reduce steady-state RAM.
    rc_h = src_dir / 'src' / 'video_core' / 'rasterizer_cache' / 'rasterizer_cache.h'
    replace_once(
        rc_h,
        '    constexpr u64 recycle_budget = 96ull * 1024 * 1024;',
        '#ifdef ENABLE_METAL\n'
        '    constexpr u64 recycle_budget = 24ull * 1024 * 1024;\n'
        '#else\n'
        '    constexpr u64 recycle_budget = 96ull * 1024 * 1024;\n'
        '#endif',
        'set 24 MiB recycle_budget for Metal',
    )

    # 7g. src/video_core/rasterizer_cache/rasterizer_cache.h: make ClearAll() actually unregister
    #     and destroy every cached Surface / TextureCube instead of clearing page_table alone
    #     and permanently orphaning hundreds of MiB per race transition in slot_surfaces.
    replace_once(
        rc_h,
        'template <class T>\n'
        'void RasterizerCache<T>::ClearAll(bool flush) {\n'
        '    const auto flush_interval = PageMap::interval_type::right_open(0x0, 0xFFFFFFFF);\n'
        '    // Force flush all surfaces from the cache\n'
        '    if (flush) {\n'
        '        FlushRegion(0x0, 0xFFFFFFFF);\n'
        '    }\n'
        '    // Unmark all of the marked pages\n'
        '    for (auto& pair : RangeFromInterval(cached_pages, flush_interval)) {\n'
        '        const auto interval = pair.first & flush_interval;\n\n'
        '        const PAddr interval_start_addr = boost::icl::first(interval) << Memory::CITRA_PAGE_BITS;\n'
        '        const PAddr interval_end_addr = boost::icl::last_next(interval) << Memory::CITRA_PAGE_BITS;\n'
        '        const u32 interval_size = interval_end_addr - interval_start_addr;\n\n'
        '        memory.RasterizerMarkRegionCached(interval_start_addr, interval_size, false);\n'
        '    }\n\n'
        '    // Remove the whole cache without really looking at it.\n'
        '    cached_pages -= flush_interval;\n'
        '    dirty_regions.clear();\n'
        '    page_table.clear();\n'
        '    ++cache_epoch;\n'
        '}',
        'template <class T>\n'
        'void RasterizerCache<T>::ClearAll(bool flush) {\n'
        '    const auto flush_interval = PageMap::interval_type::right_open(0x0, 0xFFFFFFFF);\n'
        '    // Force flush all surfaces from the cache\n'
        '    if (flush) {\n'
        '        FlushRegion(0x0, 0xFFFFFFFF);\n'
        '    }\n'
        '    // Unregister every cached surface so slot_surfaces / framebuffers / texture_cube_cache\n'
        '    // destroy and release their GPU textures instead of orphaning them permanently!\n'
        '    for (auto& [page, surfaces] : page_table) {\n'
        '        while (!surfaces.empty()) {\n'
        '            UnregisterSurface(surfaces.back());\n'
        '        }\n'
        '    }\n'
        '    for (auto it = texture_cube_cache.begin(); it != texture_cube_cache.end();) {\n'
        '        SentenceSurface(it->second.surface_id);\n'
        '        it = texture_cube_cache.erase(it);\n'
        '    }\n'
        '    // Unmark any residual marked pages\n'
        '    for (auto& pair : RangeFromInterval(cached_pages, flush_interval)) {\n'
        '        const auto interval = pair.first & flush_interval;\n\n'
        '        const PAddr interval_start_addr = boost::icl::first(interval) << Memory::CITRA_PAGE_BITS;\n'
        '        const PAddr interval_end_addr = boost::icl::last_next(interval) << Memory::CITRA_PAGE_BITS;\n'
        '        const u32 interval_size = interval_end_addr - interval_start_addr;\n\n'
        '        memory.RasterizerMarkRegionCached(interval_start_addr, interval_size, false);\n'
        '    }\n\n'
        '    cached_pages -= flush_interval;\n'
        '    dirty_regions.clear();\n'
        '    page_table.clear();\n'
        '    ++cache_epoch;\n'
        '    // Drain GPU, destroy all sentenced surfaces immediately (no recycling), then release\n'
        '    // all textures retired by ~Surface() and commit MTLResidencySet right away.\n'
        '    runtime.Finish();\n'
        '    RunGarbageCollector(false);\n'
        '    runtime.Finish();\n'
        '}',
        'make RasterizerCache::ClearAll unregister and destroy surfaces instead of leaking them',
    )

    # 7h. src/video_core/rasterizer_cache/rasterizer_cache.h: guard GetTextureCube against
    #     NULL_SURFACE_ID or lower-mip-level face surfaces without tripping release ASSERT_MSG.
    replace_once(
        rc_h,
        '    if (new_surface) {\n'
        '        Pica::Texture::TextureInfo info = {\n'
        '            .width = config.width,\n'
        '            .height = config.width,\n'
        '            .format = config.format,\n'
        '        };\n'
        '        info.SetDefaultStride();\n\n'
        '        u32 res_scale = 1;\n'
        '        for (u32 i = 0; i < addresses.size(); i++) {\n'
        '            if (!addresses[i]) {\n'
        '                continue;\n'
        '            }\n\n'
        '            SurfaceId& face_id = cube.face_ids[i];\n'
        '            if (!face_id) {\n'
        '                info.physical_address = addresses[i];\n'
        '                face_id = GetTextureSurface(info, config.levels - 1);\n'
        '                Surface& surface = slot_surfaces[face_id];\n'
        '                ASSERT_MSG(\n'
        '                    surface.levels >= config.levels,\n'
        '                    "Texture cube face levels are not enough to validate the levels requested");\n'
        '                surface.flags |= SurfaceFlagBits::Tracked;\n'
        '            }\n'
        '            Surface& surface = slot_surfaces[face_id];\n'
        '            res_scale = std::max(surface.res_scale, res_scale);\n'
        '        }\n\n'
        '        SurfaceParams cube_params = {\n'
        '            .addr = config.px,\n'
        '            .width = config.width,\n'
        '            .height = config.width,\n'
        '            .stride = config.width,\n'
        '            .levels = config.levels,\n'
        '            .res_scale = res_scale,\n'
        '            .texture_type = TextureType::CubeMap,\n'
        '            .pixel_format = PixelFormatFromTextureFormat(config.format),\n'
        '            .type = SurfaceType::Texture,\n'
        '        };\n'
        '        cube_params.UpdateParams();\n'
        '        cube.surface_id = CreateSurface(cube_params);\n'
        '    }\n\n'
        '    Surface& cube_surface = slot_surfaces[cube.surface_id];\n'
        '    for (u32 i = 0; i < addresses.size(); i++) {\n'
        '        const SurfaceId& face_id = cube.face_ids[i];\n'
        '        if (!addresses[i] || !face_id) {\n'
        '            continue;\n'
        '        }\n'
        '        Surface& surface = slot_surfaces[face_id];\n'
        '        if (cube.ticks[i] == surface.modification_tick) {\n'
        '            continue;\n'
        '        }\n'
        '        cube.ticks[i] = surface.modification_tick;\n'
        '        boost::container::small_vector<TextureCopy, 8> upload_copies;\n'
        '        for (u32 level = 0; level < config.levels; level++) {',
        '    if (new_surface) {\n'
        '        Pica::Texture::TextureInfo info = {\n'
        '            .width = config.width,\n'
        '            .height = config.width,\n'
        '            .format = config.format,\n'
        '        };\n'
        '        info.SetDefaultStride();\n\n'
        '        u32 res_scale = 1;\n'
        '        u32 effective_levels = std::max<u32>(1u, config.levels);\n'
        '        for (u32 i = 0; i < addresses.size(); i++) {\n'
        '            if (!addresses[i]) {\n'
        '                continue;\n'
        '            }\n\n'
        '            SurfaceId& face_id = cube.face_ids[i];\n'
        '            if (!face_id) {\n'
        '                info.physical_address = addresses[i];\n'
        '                face_id = GetTextureSurface(info, effective_levels - 1);\n'
        '            }\n'
        '            if (!face_id) {\n'
        '                continue;\n'
        '            }\n'
        '            Surface& surface = slot_surfaces[face_id];\n'
        '            if (surface.levels < effective_levels) {\n'
        '                LOG_WARNING(HW_GPU,\n'
        '                            "Texture cube face {} levels ({}) < requested ({}), clamping",\n'
        '                            i, surface.levels, effective_levels);\n'
        '                effective_levels = std::max<u32>(1u, surface.levels);\n'
        '            }\n'
        '            surface.flags |= SurfaceFlagBits::Tracked;\n'
        '            res_scale = std::max(surface.res_scale, res_scale);\n'
        '        }\n\n'
        '        SurfaceParams cube_params = {\n'
        '            .addr = config.px,\n'
        '            .width = config.width,\n'
        '            .height = config.width,\n'
        '            .stride = config.width,\n'
        '            .levels = effective_levels,\n'
        '            .res_scale = res_scale,\n'
        '            .texture_type = TextureType::CubeMap,\n'
        '            .pixel_format = PixelFormatFromTextureFormat(config.format),\n'
        '            .type = SurfaceType::Texture,\n'
        '        };\n'
        '        cube_params.UpdateParams();\n'
        '        cube.surface_id = CreateSurface(cube_params);\n'
        '    }\n\n'
        '    Surface& cube_surface = slot_surfaces[cube.surface_id];\n'
        '    for (u32 i = 0; i < addresses.size(); i++) {\n'
        '        const SurfaceId& face_id = cube.face_ids[i];\n'
        '        if (!addresses[i] || !face_id) {\n'
        '            continue;\n'
        '        }\n'
        '        Surface& surface = slot_surfaces[face_id];\n'
        '        if (cube.ticks[i] == surface.modification_tick) {\n'
        '            continue;\n'
        '        }\n'
        '        cube.ticks[i] = surface.modification_tick;\n'
        '        boost::container::small_vector<TextureCopy, 8> upload_copies;\n'
        '        const u32 copy_levels = std::min({cube_surface.levels, surface.levels, config.levels});\n'
        '        for (u32 level = 0; level < copy_levels; level++) {',
        'harden RasterizerCache::GetTextureCube against NULL_SURFACE_ID and level mismatch',
    )

    # 7i. src/common/logging/backend.cpp: forward Level::Critical (ASSERT / UNREACHABLE) messages
    #     directly to AzaharMetalCore's session.log crash fd before Crash(); exit(1).
    log_backend_cpp = src_dir / 'src' / 'common' / 'logging' / 'backend.cpp'
    replace_once(
        log_backend_cpp,
        'namespace Common::Log {',
        'extern "C" void RewindBoxMetalLogCritical(const char* msg, std::size_t len);\n\n'
        'namespace Common::Log {',
        'declare RewindBoxMetalLogCritical hook in backend.cpp',
    )
    replace_once(
        log_backend_cpp,
        'void FmtLogMessageImpl(Class log_class, Level log_level, const char* filename,\n'
        '                       unsigned int line_num, const char* function, fmt::string_view format,\n'
        '                       const fmt::format_args& args) {\n'
        '    if (initialization_in_progress_suppress_logging && log_level < Level::Critical) [[unlikely]] {\n'
        '        return;\n'
        '    }',
        'void FmtLogMessageImpl(Class log_class, Level log_level, const char* filename,\n'
        '                       unsigned int line_num, const char* function, fmt::string_view format,\n'
        '                       const fmt::format_args& args) {\n'
        '    if (log_level == Level::Critical) [[unlikely]] {\n'
        '        const std::string crit =\n'
        '            fmt::format("{}:{}:{}: {}", filename ? filename : "?", line_num,\n'
        '                        function ? function : "?", fmt::vformat(format, args));\n'
        '        RewindBoxMetalLogCritical(crit.data(), crit.size());\n'
        '    }\n'
        '    if (initialization_in_progress_suppress_logging && log_level < Level::Critical) [[unlikely]] {\n'
        '        return;\n'
        '    }',
        'forward Level::Critical logs to RewindBoxMetalLogCritical',
    )

    # 8. src/common/apple_utils.mm: use UIKit UIScreen.maximumFramesPerSecond on iOS (no Cocoa/AppKit)
    apple_utils_mm = src_dir / 'src' / 'common' / 'apple_utils.mm'
    if apple_utils_mm.is_file():
        apple_utils_mm.write_text(
            '// Copyright 2025-2026 Citra Emulator Project / Azahar Emulator Project / RewindBox\n'
            '// Licensed under GPLv2 or any later version\n'
            '#include <TargetConditionals.h>\n'
            '#import <Foundation/Foundation.h>\n'
            '#if TARGET_OS_IPHONE\n'
            '#import <UIKit/UIKit.h>\n'
            '#else\n'
            '#import <Cocoa/Cocoa.h>\n'
            '#import <CoreGraphics/CoreGraphics.h>\n'
            '#endif\n\n'
            'namespace AppleUtils {\n\n'
            'float GetRefreshRate() {\n'
            '#if TARGET_OS_IPHONE\n'
            '    const NSInteger max_fps = [UIScreen mainScreen].maximumFramesPerSecond;\n'
            '    return max_fps > 0 ? static_cast<float>(max_fps) : 60.0f;\n'
            '#else\n'
            '    NSScreen* screen = [NSScreen mainScreen];\n'
            '    if (screen) {\n'
            '        NSDictionary* screenInfo = [screen deviceDescription];\n'
            '        CGDirectDisplayID displayID =\n'
            '            (CGDirectDisplayID)[screenInfo[@"NSScreenNumber"] unsignedIntValue];\n'
            '        CGDisplayModeRef displayMode = CGDisplayCopyDisplayMode(displayID);\n'
            '        if (displayMode) {\n'
            '            CGFloat refreshRate = CGDisplayModeGetRefreshRate(displayMode);\n'
            '            CFRelease(displayMode);\n'
            '            return static_cast<float>(refreshRate);\n'
            '        }\n'
            '    }\n'
            '    return 60.0f;\n'
            '#endif\n'
            '}\n\n'
            'int IsLowPowerModeEnabled() {\n'
            '    return (int)[NSProcessInfo processInfo].lowPowerModeEnabled;\n'
            '}\n\n'
            '} // namespace AppleUtils\n',
            encoding='utf-8',
            newline='\n',
        )
    print('[azahar-metal] Wired native Metal renderer and CoreAudio sink into Azahar source tree.')


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument('output_dir', type=Path, help='Directory where prepared Azahar source will reside')
    parser.add_argument('--cache-dir', type=Path, default=ROOT / 'build' / 'azahar-metal-cache')
    args = parser.parse_args()

    spec = json.loads(SOURCE_JSON.read_text(encoding='utf-8'))
    archive = ensure_archive(spec, args.cache_dir)

    out = args.output_dir.resolve()
    if out.exists():
        shutil.rmtree(out)
    out.parent.mkdir(parents=True, exist_ok=True)

    extract_tmp = out.parent / (out.name + '.extract')
    if extract_tmp.exists():
        shutil.rmtree(extract_tmp)
    extract_tmp.mkdir(parents=True, exist_ok=True)
    print(f'[azahar-metal] Extracting {archive.name} ...')
    with tarfile.open(archive, 'r:xz') as tf:
        tf.extractall(extract_tmp, filter='data')
    extracted_root = extract_tmp / spec['top_dir']
    if not extracted_root.is_dir():
        raise SystemExit(f'Expected {extracted_root} inside archive')
    extracted_root.rename(out)
    shutil.rmtree(extract_tmp, ignore_errors=True)

    filter_and_apply_jit_patch(out)
    wire_metal_and_coreaudio(out)
    print(f'[azahar-metal] Prepared source tree ready at {out}')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
