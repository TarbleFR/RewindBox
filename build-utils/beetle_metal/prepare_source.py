#!/usr/bin/env python3
"""Downloads, verifies, and prepares Beetle PSX (10e4b0c6 + Lot 30) for RewindBox's Native Metal Core.

Responsibilities:
  1. Clone/fetch pinned libretro/beetle-psx-libretro at 10e4b0c6ceae20daa65ddf436a4445dddd0982d2
     (with local git cache reuse).
  2. Cherry-pick Lightrec GTE shutdown fix ed9dabc61813f51ad30a678f5746362c8dde8b9d (cpu.c, gte.c).
  3. SHA-256-verify and apply RewindBox's validated Lot 30 patch
     (native/beetle-psx/lightrec-jit-abi.patch) — preserving ALL Lightrec ARM64 16 MiB RW/RX JIT,
     SMC fix, CPU, GTE, SPU, PGXP, and rhi_tt.c improvements.
  4. Copy RewindBoxLibretroJit.h into rewindbox/RewindBoxLibretroJit.h.
  5. Copy RewindBox's native Metal 3.0 backend (native/beetle_metal/*) and ABI header into the tree.
  6. Wire HAVE_METAL=1 cleanly into rhi/rhi_intf.h, rhi/rhi_intf.c, libretro.c, and Makefile.common
     (strictly ZERO Vulkan, ZERO MoltenVK, ZERO OpenGL, ZERO SPIRV-Cross).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SOURCE_JSON = ROOT / 'build-utils' / 'beetle_metal' / 'source.json'
NATIVE_DIR = ROOT / 'native' / 'beetle_metal'
ABI_HEADER_SRC = ROOT / 'packages' / 'beetle_metal_internal_bridge' / 'ios' / 'Classes' / 'BeetleMetalCoreABI.h'


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open('rb') as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def run(cmd: list[str], cwd: Path | None = None) -> None:
    print(f'[beetle-metal] $ {" ".join(cmd)}')
    res = subprocess.run(cmd, cwd=str(cwd) if cwd else None)
    if res.returncode != 0:
        raise SystemExit(f'Command failed (exit {res.returncode}): {" ".join(cmd)}')


def replace_once(path: Path, old: str, new: str, label: str) -> None:
    text = path.read_text(encoding='utf-8')
    if new in text:
        return
    if old not in text:
        raise SystemExit(f'Patch anchor not found ({label}) in {path}')
    path.write_text(text.replace(old, new, 1), encoding='utf-8', newline='\n')


def ensure_repo(spec: dict, cache_dir: Path, out_dir: Path) -> None:
    cache_dir.mkdir(parents=True, exist_ok=True)
    mirror = cache_dir / 'beetle-psx-libretro.git'
    repo_url = spec['repository'] + '.git'
    revision = spec['revision']

    if not mirror.is_dir():
        run(['git', 'clone', '--bare', repo_url, str(mirror)])
    else:
        run(['git', 'fetch', 'origin', '+refs/heads/*:refs/heads/*', '--prune'], cwd=mirror)

    if out_dir.exists():
        shutil.rmtree(out_dir)
    out_dir.parent.mkdir(parents=True, exist_ok=True)
    run(['git', 'clone', '--shared', str(mirror), str(out_dir)])
    run(['git', 'checkout', '--detach', revision], cwd=out_dir)
    # Note: cherry-pick ed9dabc6 (Lightrec GTE shutdown fix) is already folded into
    # native/beetle-psx/lightrec-jit-abi.patch on top of 10e4b0c6.


def apply_lot30_patch(spec: dict, src_dir: Path) -> None:
    patch_path = ROOT / spec['lot30_patch']
    if not patch_path.is_file():
        raise SystemExit(f'Missing Lot 30 patch: {patch_path}')
    actual = sha256_file(patch_path)
    expected = spec['lot30_patch_sha256']
    if actual != expected:
        raise SystemExit(f'Lot 30 patch SHA-256 mismatch: got {actual}, expected {expected}')
    run(['git', 'apply', '--check', str(patch_path)], cwd=src_dir)
    run(['git', 'apply', str(patch_path)], cwd=src_dir)
    print(f'[beetle-metal] Applied verified Lot 30 patch ({actual[:12]}).')

    # Copy RewindBoxLibretroJit.h for Lightrec dual-mapped W^X JIT ABI
    jit_hdr = ROOT / spec['abi_header']
    dst_hdr = src_dir / 'rewindbox' / 'RewindBoxLibretroJit.h'
    dst_hdr.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(jit_hdr, dst_hdr)


def wire_native_metal(src_dir: Path) -> None:
    # 1. Copy native/beetle_metal tree + MIT BeetleMetalCoreABI.h into src_dir/beetle_metal/
    bm_dst = src_dir / 'beetle_metal'
    if bm_dst.exists():
        shutil.rmtree(bm_dst)
    shutil.copytree(NATIVE_DIR, bm_dst)
    shutil.copy2(ABI_HEADER_SRC, bm_dst / 'BeetleMetalCoreABI.h')

    # 2. rhi/rhi_intf.h: add RHI_METAL & FORCE_METAL
    rhi_h = src_dir / 'rhi' / 'rhi_intf.h'
    replace_once(
        rhi_h,
        '   RHI_VULKAN\n};',
        '   RHI_VULKAN,\n   RHI_METAL\n};',
        'RHI_METAL enum',
    )
    replace_once(
        rhi_h,
        '   FORCE_VULKAN\n};',
        '   FORCE_VULKAN,\n   FORCE_METAL\n};',
        'FORCE_METAL enum',
    )

    # 3. rhi/rhi_intf.c: include rhi_lib_metal.h & dispatch all RHI_METAL calls
    rhi_c = src_dir / 'rhi' / 'rhi_intf.c'
    replace_once(
        rhi_c,
        '#if defined(HAVE_VULKAN)\n#include "rhi_lib_vulkan.h"\n#endif',
        '#if defined(HAVE_VULKAN)\n#include "rhi_lib_vulkan.h"\n#endif\n'
        '#if defined(HAVE_METAL)\n#include "beetle_metal/rhi_metal/rhi_lib_metal.h"\n#endif',
        'include rhi_lib_metal.h',
    )
    replace_once(
        rhi_c,
        'static bool vk_initialized                      = false;',
        'static bool vk_initialized                      = false;\n'
        'static bool mtl_initialized                     = false;',
        'mtl_initialized flag',
    )
    replace_once(
        rhi_c,
        '      case RHI_SOFTWARE:\n      case RHI_OPENGL:\n         break;',
        '      case RHI_SOFTWARE:\n      case RHI_OPENGL:\n      case RHI_METAL:\n         break;',
        'rhi_intf_push_cbs RHI_METAL',
    )
    replace_once(
        rhi_c,
        '      case RHI_VULKAN:\n#if defined(HAVE_VULKAN)\n         rhi_vulkan_set_environment(cb);\n#endif\n         break;',
        '      case RHI_VULKAN:\n#if defined(HAVE_VULKAN)\n         rhi_vulkan_set_environment(cb);\n#endif\n         break;\n      case RHI_METAL:\n         break;',
        'rhi_intf_set_environment RHI_METAL',
    )
    replace_once(
        rhi_c,
        '      case RHI_VULKAN:\n#if defined(HAVE_VULKAN)\n         rhi_vulkan_set_video_refresh(cb);\n#endif\n         break;',
        '      case RHI_VULKAN:\n#if defined(HAVE_VULKAN)\n         rhi_vulkan_set_video_refresh(cb);\n#endif\n         break;\n      case RHI_METAL:\n         break;',
        'rhi_intf_set_video_refresh RHI_METAL',
    )
    replace_once(
        rhi_c,
        '      case RHI_VULKAN:\n#if defined(HAVE_VULKAN)\n         rhi_vulkan_get_system_av_info(info);\n#endif\n         break;',
        '      case RHI_VULKAN:\n#if defined(HAVE_VULKAN)\n         rhi_vulkan_get_system_av_info(info);\n#endif\n         break;\n'
        '      case RHI_METAL:\n#if defined(HAVE_METAL)\n         rhi_metal_get_system_av_info(info);\n#endif\n         break;',
        'rhi_metal_get_system_av_info',
    )
    replace_once(
        rhi_c,
        '   vk_initialized            = false;\n   gl_initialized            = false;',
        '   vk_initialized            = false;\n   gl_initialized            = false;\n   mtl_initialized           = false;',
        'reset mtl_initialized',
    )
    replace_once(
        rhi_c,
        '#if defined(HAVE_OPENGL) || defined(HAVE_OPENGLES) || defined(HAVE_VULKAN)\n   struct retro_variable var = {0};\n   var.key                   = BEETLE_OPT(renderer);\n   if (environ_cb(RETRO_ENVIRONMENT_GET_VARIABLE, &var) && var.value)\n   {\n      if (!strcmp(var.value, "software") || force_software)\n         software_selected = true;\n      else if (!strcmp(var.value, "hardware_gl"))\n         force_type = FORCE_OPENGL;\n      else if (!strcmp(var.value, "hardware_vk"))\n         force_type = FORCE_VULKAN;\n   }',
        '#if defined(HAVE_OPENGL) || defined(HAVE_OPENGLES) || defined(HAVE_VULKAN) || defined(HAVE_METAL)\n   struct retro_variable var = {0};\n   var.key                   = BEETLE_OPT(renderer);\n   if (environ_cb(RETRO_ENVIRONMENT_GET_VARIABLE, &var) && var.value)\n   {\n      if (!strcmp(var.value, "software") || force_software)\n         software_selected = true;\n      else if (!strcmp(var.value, "hardware_gl"))\n         force_type = FORCE_OPENGL;\n      else if (!strcmp(var.value, "hardware_vk"))\n         force_type = FORCE_VULKAN;\n      else if (!strcmp(var.value, "hardware_metal"))\n         force_type = FORCE_METAL;\n   }',
        'parse hardware_metal renderer option',
    )
    replace_once(
        rhi_c,
        '      /* Check for any hardware renderer forces before performing auto sequence */\n      if (force_type == FORCE_VULKAN)',
        '      /* Check for any hardware renderer forces before performing auto sequence */\n'
        '      if (force_type == FORCE_METAL || force_type == AUTO)\n'
        '      {\n'
        '#if defined(HAVE_METAL)\n'
        '         if (rhi_metal_open(is_pal))\n'
        '         {\n'
        '            rhi_type = RHI_METAL;\n'
        '            mtl_initialized = true;\n'
        '            rhi_intf_dump_init();\n'
        '            return true;\n'
        '         }\n'
        '         if (force_type == FORCE_METAL) goto soft;\n'
        '#endif\n'
        '      }\n'
        '      if (force_type == FORCE_VULKAN)',
        'open RHI_METAL',
    )
    replace_once(
        rhi_c,
        '#if defined(HAVE_VULKAN)\n\t   if (vk_initialized)\n\t\t   return;\n#endif',
        '#if defined(HAVE_METAL)\n\t   if (mtl_initialized)\n\t   {\n\t\t   rhi_metal_close();\n\t\t   mtl_initialized = false;\n\t\t   return;\n\t   }\n#endif\n'
        '#if defined(HAVE_VULKAN)\n\t   if (vk_initialized)\n\t\t   return;\n#endif',
        'close RHI_METAL',
    )

    # Wire every per-command dispatch case cleanly alongside RHI_VULKAN
    dispatches = [
        ('rhi_vulkan_refresh_variables();', 'rhi_metal_refresh_variables();', 'refresh_variables'),
        ('rhi_vulkan_prepare_frame();', 'rhi_metal_prepare_frame();', 'prepare_frame'),
        ('rhi_vulkan_finalize_frame(fb, width, height, pitch);', 'rhi_metal_finalize_frame(fb, width, height, pitch);', 'finalize_frame'),
        ('rhi_vulkan_set_tex_window(tww, twh, twx, twy);', 'rhi_metal_set_tex_window(tww, twh, twx, twy);', 'set_tex_window'),
        ('rhi_vulkan_invalidate_clut_cache();', 'rhi_metal_invalidate_clut_cache();', 'invalidate_clut_cache'),
        ('rhi_vulkan_set_draw_offset(x, y);', 'rhi_metal_set_draw_offset(x, y);', 'set_draw_offset'),
        ('rhi_vulkan_set_draw_area(x0, y0, x1, y1);', 'rhi_metal_set_draw_area(x0, y0, x1, y1);', 'set_draw_area'),
        ('rhi_vulkan_set_vram_framebuffer_coords(xstart, ystart);', 'rhi_metal_set_vram_framebuffer_coords(xstart, ystart);', 'set_vram_fb_coords'),
        ('rhi_vulkan_set_horizontal_display_range(x1, x2);', 'rhi_metal_set_horizontal_display_range(x1, x2);', 'set_horiz_range'),
        ('rhi_vulkan_set_vertical_display_range(y1, y2);', 'rhi_metal_set_vertical_display_range(y1, y2);', 'set_vert_range'),
        ('rhi_vulkan_set_display_mode(depth_24bpp, is_pal, is_480i, width_mode);', 'rhi_metal_set_display_mode(depth_24bpp, is_pal, is_480i, width_mode);', 'set_display_mode'),
        ('ret = rhi_vulkan_read_vram(x, y, w, h, vram);', 'ret = rhi_metal_read_vram(x, y, w, h, vram);', 'read_vram'),
        ('rhi_vulkan_load_image(x, y, w, h, vram, mask_test, set_mask);', 'rhi_metal_load_image(x, y, w, h, vram, mask_test, set_mask);', 'load_image'),
        ('rhi_vulkan_fill_rect(color, x, y, w, h);', 'rhi_metal_fill_rect(color, x, y, w, h);', 'fill_rect'),
        ('rhi_vulkan_copy_rect(src_x, src_y, dst_x, dst_y, w, h, mask_test, set_mask);', 'rhi_metal_copy_rect(src_x, src_y, dst_x, dst_y, w, h, mask_test, set_mask);', 'copy_rect'),
        ('rhi_vulkan_push_line(p0x, p0y, p1x, p1y, c0, c1, dither, blend_mode, mask_test, set_mask);', 'rhi_metal_push_line(p0x, p0y, p1x, p1y, c0, c1, dither, blend_mode, mask_test, set_mask);', 'push_line'),
        ('rhi_vulkan_toggle_display(status);', 'rhi_metal_toggle_display(status);', 'toggle_display'),
    ]
    for vk_call, mtl_call, label in dispatches:
        text = rhi_c.read_text(encoding='utf-8')
        anchor = f'{vk_call}\n#endif\n         break;'
        anchor_4 = f'{vk_call}\n#endif\n        break;'
        if anchor in text:
            rep = f'{vk_call}\n#endif\n         break;\n      case RHI_METAL:\n#if defined(HAVE_METAL)\n         {mtl_call}\n#endif\n         break;'
            rhi_c.write_text(text.replace(anchor, rep, 1), encoding='utf-8', newline='\n')
        elif anchor_4 in text:
            rep = f'{vk_call}\n#endif\n        break;\n    case RHI_METAL:\n#if defined(HAVE_METAL)\n      {mtl_call}\n#endif\n        break;'
            rhi_c.write_text(text.replace(anchor_4, rep, 1), encoding='utf-8', newline='\n')
        else:
            raise SystemExit(f'Could not find dispatch anchor for {label} ({vk_call}) in rhi_intf.c')

    # Multi-line triangle & quad dispatches + mask_setting + has_software_renderer + context_ready
    replace_once(
        rhi_c,
        '      case RHI_VULKAN:\n         /* TODO/FIXME */\n         break;',
        '      case RHI_VULKAN:\n         /* TODO/FIXME */\n         break;\n'
        '      case RHI_METAL:\n#if defined(HAVE_METAL)\n         rhi_metal_set_mask_setting(mask_set_or, mask_eval_and);\n#endif\n         break;',
        'set_mask_setting',
    )
    replace_once(
        rhi_c,
        '               blend_mode, mask_test, set_mask);\n#endif\n         break;\n   }\n}\n\nvoid rhi_intf_push_quad',
        '               blend_mode, mask_test, set_mask);\n#endif\n         break;\n'
        '      case RHI_METAL:\n#if defined(HAVE_METAL)\n'
        '         rhi_metal_push_triangle(p0x, p0y, p0w, p1x, p1y, p1w, p2x, p2y, p2w,\n'
        '               c0, c1, c2, precise_rgb, fog, t0x, t0y, t1x, t1y, t2x, t2y,\n'
        '               min_u, min_v, max_u, max_v, texpage_x, texpage_y, clut_x, clut_y,\n'
        '               texture_blend_mode, depth_shift, dither, blend_mode, mask_test, set_mask);\n'
        '#endif\n         break;\n   }\n}\n\nvoid rhi_intf_push_quad',
        'push_triangle',
    )
    replace_once(
        rhi_c,
        '               blend_mode, mask_test, set_mask, is_sprite, may_be_2d);\n#endif\n         break;\n   }\n}\n\nvoid rhi_intf_push_line',
        '               blend_mode, mask_test, set_mask, is_sprite, may_be_2d);\n#endif\n         break;\n'
        '      case RHI_METAL:\n#if defined(HAVE_METAL)\n'
        '         rhi_metal_push_quad(p0x, p0y, p0w, p1x, p1y, p1w, p2x, p2y, p2w, p3x, p3y, p3w,\n'
        '               c0, c1, c2, c3, precise_rgb, fog, t0x, t0y, t1x, t1y, t2x, t2y, t3x, t3y,\n'
        '               min_u, min_v, max_u, max_v, texpage_x, texpage_y, clut_x, clut_y,\n'
        '               texture_blend_mode, depth_shift, quad_dither, blend_mode, mask_test, set_mask,\n'
        '               is_sprite, may_be_2d);\n'
        '#endif\n         break;\n   }\n}\n\nvoid rhi_intf_push_line',
        'push_quad',
    )
    replace_once(
        rhi_c,
        '      case RHI_VULKAN:\n#if defined(HAVE_VULKAN)\n         return rhi_vulkan_context_ready();\n#else\n         break;\n#endif\n   }',
        '      case RHI_VULKAN:\n#if defined(HAVE_VULKAN)\n         return rhi_vulkan_context_ready();\n#else\n         break;\n#endif\n'
        '      case RHI_METAL:\n         return mtl_initialized;\n   }',
        'rhi_intf_context_ready',
    )
    replace_once(
        rhi_c,
        '      case RHI_VULKAN:\n#if defined(HAVE_VULKAN)\n         return rhi_vulkan_has_software_renderer();\n#else\n         break;\n#endif\n   }',
        '      case RHI_VULKAN:\n#if defined(HAVE_VULKAN)\n         return rhi_vulkan_has_software_renderer();\n#else\n         break;\n#endif\n'
        '      case RHI_METAL:\n         return false;\n   }',
        'rhi_intf_has_software_renderer',
    )

    # 4. mednafen/psx/gpu_polygon.c, gpu_sprite.c, gpu_line.c, gpu_polygon_sub.c:
    #    Dispatch all triangles, quads, sprites, and lines to RHI_METAL (and keep
    #    Vulkan-equivalent 2D UV subpixel behavior for RHI_METAL).
    gpu_poly = src_dir / 'mednafen' / 'psx' / 'gpu_polygon.c'
    replace_once(
        gpu_poly,
        '      if (rhi_intf_is_type() == RHI_OPENGL || rhi_intf_is_type() == RHI_VULKAN) \\',
        '      if (rhi_intf_is_type() == RHI_OPENGL || rhi_intf_is_type() == RHI_VULKAN || rhi_intf_is_type() == RHI_METAL) \\',
        'gpu_polygon.c RHI_METAL dispatch',
    )

    gpu_spr = src_dir / 'mednafen' / 'psx' / 'gpu_sprite.c'
    replace_once(
        gpu_spr,
        '#if defined(HAVE_OPENGL) || defined(HAVE_OPENGLES) || defined(HAVE_VULKAN)\n#define GPU_SPR_RHI_PUSH_HOOK',
        '#if defined(HAVE_OPENGL) || defined(HAVE_OPENGLES) || defined(HAVE_VULKAN) || defined(HAVE_METAL)\n#define GPU_SPR_RHI_PUSH_HOOK',
        'gpu_sprite.c HAVE_METAL guard',
    )
    replace_once(
        gpu_spr,
        '      if (rhi_intf_is_type() == RHI_OPENGL || rhi_intf_is_type() == RHI_VULKAN) \\',
        '      if (rhi_intf_is_type() == RHI_OPENGL || rhi_intf_is_type() == RHI_VULKAN || rhi_intf_is_type() == RHI_METAL) \\',
        'gpu_sprite.c RHI_METAL dispatch',
    )

    gpu_line = src_dir / 'mednafen' / 'psx' / 'gpu_line.c'
    replace_once(
        gpu_line,
        '#if defined(HAVE_OPENGL) || defined(HAVE_OPENGLES) || defined(HAVE_VULKAN)\n#define GPU_LINE_RHI_PUSH_HOOK',
        '#if defined(HAVE_OPENGL) || defined(HAVE_OPENGLES) || defined(HAVE_VULKAN) || defined(HAVE_METAL)\n#define GPU_LINE_RHI_PUSH_HOOK',
        'gpu_line.c HAVE_METAL guard',
    )
    replace_once(
        gpu_line,
        '      if (rhi_intf_is_type() == RHI_OPENGL || rhi_intf_is_type() == RHI_VULKAN) \\',
        '      if (rhi_intf_is_type() == RHI_OPENGL || rhi_intf_is_type() == RHI_VULKAN || rhi_intf_is_type() == RHI_METAL) \\',
        'gpu_line.c RHI_METAL dispatch',
    )

    gpu_sub = src_dir / 'mednafen' / 'psx' / 'gpu_polygon_sub.c'
    replace_once(
        gpu_sub,
        '\t\t\tif (rhi_intf_is_type() != RHI_VULKAN || psx_gpu_upscale_shift_hw)',
        '\t\t\tif ((rhi_intf_is_type() != RHI_VULKAN && rhi_intf_is_type() != RHI_METAL) || psx_gpu_upscale_shift_hw)',
        'gpu_polygon_sub.c RHI_METAL uv offset',
    )
    replace_once(
        gpu_sub,
        '\t\tif ((rhi_intf_is_type() != RHI_VULKAN || psx_gpu_upscale_shift_hw) && gpu->may_be_2d)',
        '\t\tif (((rhi_intf_is_type() != RHI_VULKAN && rhi_intf_is_type() != RHI_METAL) || psx_gpu_upscale_shift_hw) && gpu->may_be_2d)',
        'gpu_polygon_sub.c RHI_METAL 2d uv clamp',
    )

    # 5. mednafen/psx/cpu.c: expose truthful runtime Lightrec ARM64 execution status
    #    and coarse CPU/Lightrec/Interpreter phase timers (zero change to Lot 30 patch SHA-256).
    cpu_c = src_dir / 'mednafen' / 'psx' / 'cpu.c'
    replace_once(
        cpu_c,
        '#include <assert.h>',
        '#include <assert.h>\n#include <time.h>',
        'cpu.c include time.h',
    )
    replace_once(
        cpu_c,
        'static bool lightrec_failed;',
        'static bool lightrec_failed;\n'
        'static volatile int beetle_metal_last_run_lightrec = 0;\n'
        'static uint64_t bm_cpu_lightrec_ns = 0;\n'
        'static uint64_t bm_cpu_interp_ns = 0;\n'
        'static uint32_t bm_cpu_lightrec_calls = 0;\n'
        'static uint32_t bm_cpu_interp_calls = 0;\n'
        'static uint32_t bm_cpu_interp_fallbacks = 0;\n'
        'static inline uint64_t bm_cpu_now_ns(void)\n'
        '{\n'
        '#ifdef __APPLE__\n'
        '   return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);\n'
        '#else\n'
        '   return 0;\n'
        '#endif\n'
        '}',
        'cpu.c beetle_metal_last_run_lightrec & phase timers decl',
    )
    replace_once(
        cpu_c,
        '   lightrec_failed = false;\n#endif\n\n   return self;',
        '   lightrec_failed = false;\n'
        '   beetle_metal_last_run_lightrec = 0;\n'
        '   bm_cpu_lightrec_ns = 0;\n'
        '   bm_cpu_interp_ns = 0;\n'
        '   bm_cpu_lightrec_calls = 0;\n'
        '   bm_cpu_interp_calls = 0;\n'
        '   bm_cpu_interp_fallbacks = 0;\n#endif\n\n   return self;',
        'cpu.c reset beetle_metal_last_run_lightrec in CPU_New',
    )
    replace_once(
        cpu_c,
        '   if (psx_dynarec != DYNAREC_DISABLED && lightrec_state)\n'
        '   {\n'
        '      int32_t timestamp = lightrec_plugin_execute(self, timestamp_in);\n'
        '\n'
        '      if (psx_dynarec != DYNAREC_DISABLED)\n'
        '         return timestamp;\n'
        '\n'
        '      /* lightrec gave up during the frame: the interpreter ends it */\n'
        '      timestamp_in = timestamp;\n'
        '   }\n'
        '#endif\n'
        '   return CPU_RunReal(self, timestamp_in);',
        '   if (psx_dynarec != DYNAREC_DISABLED && lightrec_state)\n'
        '   {\n'
        '      uint64_t bm_t0 = bm_cpu_now_ns();\n'
        '      int32_t timestamp = lightrec_plugin_execute(self, timestamp_in);\n'
        '      uint64_t bm_dt = bm_cpu_now_ns() - bm_t0;\n'
        '\n'
        '      if (psx_dynarec != DYNAREC_DISABLED)\n'
        '      {\n'
        '         if (psx_dynarec == DYNAREC_EXECUTE && !lightrec_failed)\n'
        '         {\n'
        '            beetle_metal_last_run_lightrec = 1;\n'
        '            bm_cpu_lightrec_ns += bm_dt;\n'
        '            bm_cpu_lightrec_calls++;\n'
        '         }\n'
        '         else\n'
        '         {\n'
        '            beetle_metal_last_run_lightrec = 0;\n'
        '            bm_cpu_interp_ns += bm_dt;\n'
        '            bm_cpu_interp_calls++;\n'
        '         }\n'
        '         return timestamp;\n'
        '      }\n'
        '\n'
        '      /* lightrec gave up during the frame: the interpreter ends it */\n'
        '      bm_cpu_lightrec_ns += bm_dt;\n'
        '      bm_cpu_interp_fallbacks++;\n'
        '      beetle_metal_last_run_lightrec = 0;\n'
        '      timestamp_in = timestamp;\n'
        '   }\n'
        '   else\n'
        '   {\n'
        '      beetle_metal_last_run_lightrec = 0;\n'
        '   }\n'
        '#endif\n'
        '   {\n'
        '      uint64_t bm_t0 = bm_cpu_now_ns();\n'
        '      int32_t bm_ts = CPU_RunReal(self, timestamp_in);\n'
        '      bm_cpu_interp_ns += (bm_cpu_now_ns() - bm_t0);\n'
        '      bm_cpu_interp_calls++;\n'
        '      return bm_ts;\n'
        '   }',
        'cpu.c track actual Lightrec execution and phase time in CPU_Run',
    )
    replace_once(
        cpu_c,
        '   lightrec_failed = true;\n'
        '   psx_dynarec     = DYNAREC_DISABLED;\n'
        '   prev_dynarec    = DYNAREC_DISABLED;\n'
        '}',
        '   lightrec_failed = true;\n'
        '   beetle_metal_last_run_lightrec = 0;\n'
        '   psx_dynarec     = DYNAREC_DISABLED;\n'
        '   prev_dynarec    = DYNAREC_DISABLED;\n'
        '}\n'
        '\n'
        'int beetle_metal_cpu_is_lightrec_executing(void)\n'
        '{\n'
        '   return (beetle_metal_last_run_lightrec != 0 && psx_dynarec == DYNAREC_EXECUTE &&\n'
        '           lightrec_state != NULL && !lightrec_failed) ? 1 : 0;\n'
        '}\n'
        '\n'
        'int beetle_metal_cpu_get_jit_status(void)\n'
        '{\n'
        '   if (psx_dynarec == DYNAREC_DISABLED || lightrec_failed)\n'
        '      return 0;\n'
        '   if (beetle_metal_cpu_is_lightrec_executing())\n'
        '      return 2;\n'
        '   return 1;\n'
        '}\n'
        '\n'
        'void beetle_metal_cpu_take_phase_stats(\n'
        '   uint64_t *out_lightrec_ns, uint64_t *out_interp_ns,\n'
        '   uint32_t *out_lightrec_calls, uint32_t *out_interp_calls,\n'
        '   uint32_t *out_interp_fallbacks)\n'
        '{\n'
        '   if (out_lightrec_ns)      *out_lightrec_ns = bm_cpu_lightrec_ns;\n'
        '   if (out_interp_ns)        *out_interp_ns = bm_cpu_interp_ns;\n'
        '   if (out_lightrec_calls)   *out_lightrec_calls = bm_cpu_lightrec_calls;\n'
        '   if (out_interp_calls)     *out_interp_calls = bm_cpu_interp_calls;\n'
        '   if (out_interp_fallbacks) *out_interp_fallbacks = bm_cpu_interp_fallbacks;\n'
        '   bm_cpu_lightrec_ns = 0;\n'
        '   bm_cpu_interp_ns = 0;\n'
        '   bm_cpu_lightrec_calls = 0;\n'
        '   bm_cpu_interp_calls = 0;\n'
        '   bm_cpu_interp_fallbacks = 0;\n'
        '}',
        'cpu.c expose beetle_metal_cpu_is_lightrec_executing & phase stats',
    )

    # 5a. mednafen/psx/cpu.c: interpreter hot-loop optimizations (jit=0):
    #     - Promote ra_mask to uint64_t (native ARM64 register, accommodates dummy slot 0x22)
    #     - Branchless DO_LDS() using existing GPR_full[34] / ReadAbsorb[34] dummy slots
    #       (eliminates ~25-30% unpredictable LDWhich == 0x22 branch mispredictions per instr)
    #     - Branchless, zero-memory-store GPR_DEP/GPR_RES & ReadMemory_*_fast absorb clears
    #       (read_absorb[k] is only read when bit k of ra_mask is 1; synced on CPU_RunReal exit)
    #     - Single-branch REDISPATCH absorb test + ReadInstruction_Slow dummy-slot preservation
    #     - Branchless DO_BRANCH() (ARM64 CSEL/CINC, zero conditional branch mispredict)
    #     - Inline PGXP fast path on LH/LHU (eliminates cross-TU calls + register spills on
    #       every 16-bit load when pgxp_ram_word_clear is true, matching ValidateAndCopyMem16)
    #     - 64-bit ra_mask shift consistency in MFHI/MFLO + MIPS NOP fast path.
    replace_once(
        cpu_c,
        'static INLINE uint8_t ReadMemory_u8_fast(int32_t *timestamp, uint32_t address,\n'
        '      const uint8_t *main_ram, const uint8_t *scratch_ram, int32_t ram_oc_bias,\n'
        '      uint8_t *read_absorb, uint8_t *ra_which_p, uint32_t *ra_mask_p, uint8_t read_fudge,\n'
        '      uint32_t *ld_absorb_p, int32_t *next_ev_p, uint32_t *ipc_p)\n'
        '{\n'
        '   uint8_t ret;\n'
        '   int32_t lts;\n'
        '\n'
        '   if (MDFN_UNLIKELY(*ra_mask_p & (1u << *ra_which_p)))\n'
        '   {\n'
        '      read_absorb[*ra_which_p] = 0;\n'
        '      *ra_mask_p &= ~(1u << *ra_which_p);\n'
        '   }\n'
        '   *ra_which_p = 0;',
        'static INLINE uint8_t ReadMemory_u8_fast(int32_t *timestamp, uint32_t address,\n'
        '      const uint8_t *main_ram, const uint8_t *scratch_ram, int32_t ram_oc_bias,\n'
        '      uint8_t *ra_which_p, uint64_t *ra_mask_p, uint8_t read_fudge,\n'
        '      uint32_t *ld_absorb_p, int32_t *next_ev_p, uint32_t *ipc_p)\n'
        '{\n'
        '   uint8_t ret;\n'
        '   int32_t lts;\n'
        '\n'
        '   *ra_mask_p &= ~(1ULL << *ra_which_p);\n'
        '   *ra_which_p = 0;',
        'cpu.c branchless ReadMemory_u8_fast ra_mask',
    )
    replace_once(
        cpu_c,
        'static INLINE uint16_t ReadMemory_u16_fast(int32_t *timestamp, uint32_t address,\n'
        '      const uint8_t *main_ram, const uint8_t *scratch_ram, int32_t ram_oc_bias,\n'
        '      uint8_t *read_absorb, uint8_t *ra_which_p, uint32_t *ra_mask_p, uint8_t read_fudge,\n'
        '      uint32_t *ld_absorb_p, int32_t *next_ev_p, uint32_t *ipc_p)\n'
        '{\n'
        '   uint16_t ret;\n'
        '   int32_t lts;\n'
        '\n'
        '   if (MDFN_UNLIKELY(*ra_mask_p & (1u << *ra_which_p)))\n'
        '   {\n'
        '      read_absorb[*ra_which_p] = 0;\n'
        '      *ra_mask_p &= ~(1u << *ra_which_p);\n'
        '   }\n'
        '   *ra_which_p = 0;',
        'static INLINE uint16_t ReadMemory_u16_fast(int32_t *timestamp, uint32_t address,\n'
        '      const uint8_t *main_ram, const uint8_t *scratch_ram, int32_t ram_oc_bias,\n'
        '      uint8_t *ra_which_p, uint64_t *ra_mask_p, uint8_t read_fudge,\n'
        '      uint32_t *ld_absorb_p, int32_t *next_ev_p, uint32_t *ipc_p)\n'
        '{\n'
        '   uint16_t ret;\n'
        '   int32_t lts;\n'
        '\n'
        '   *ra_mask_p &= ~(1ULL << *ra_which_p);\n'
        '   *ra_which_p = 0;',
        'cpu.c branchless ReadMemory_u16_fast ra_mask',
    )
    replace_once(
        cpu_c,
        'static INLINE uint32_t ReadMemory_u32_fast(int32_t *timestamp, uint32_t address, bool DS24, bool LWC_timing,\n'
        '      const uint8_t *main_ram, const uint8_t *scratch_ram, int32_t ram_oc_bias,\n'
        '      uint8_t *read_absorb, uint8_t *ra_which_p, uint32_t *ra_mask_p, uint8_t read_fudge,\n'
        '      uint32_t *ld_absorb_p, int32_t *next_ev_p, uint32_t *ipc_p)\n'
        '{\n'
        '   uint32_t ret;\n'
        '   int32_t lts;\n'
        '\n'
        '   if (MDFN_UNLIKELY(*ra_mask_p & (1u << *ra_which_p)))\n'
        '   {\n'
        '      read_absorb[*ra_which_p] = 0;\n'
        '      *ra_mask_p &= ~(1u << *ra_which_p);\n'
        '   }\n'
        '   *ra_which_p = 0;',
        'static INLINE uint32_t ReadMemory_u32_fast(int32_t *timestamp, uint32_t address, bool DS24, bool LWC_timing,\n'
        '      const uint8_t *main_ram, const uint8_t *scratch_ram, int32_t ram_oc_bias,\n'
        '      uint8_t *ra_which_p, uint64_t *ra_mask_p, uint8_t read_fudge,\n'
        '      uint32_t *ld_absorb_p, int32_t *next_ev_p, uint32_t *ipc_p)\n'
        '{\n'
        '   uint32_t ret;\n'
        '   int32_t lts;\n'
        '\n'
        '   *ra_mask_p &= ~(1ULL << *ra_which_p);\n'
        '   *ra_which_p = 0;',
        'cpu.c branchless ReadMemory_u32_fast ra_mask',
    )
    replace_once(
        cpu_c,
        'static uint32_t NO_INLINE ReadInstruction_Slow(int32_t *timestamp, uint32_t address,\n'
        '      uint8_t *read_absorb, uint8_t *ra_which_p, uint32_t *ra_mask_p)\n'
        '{\n'
        '   if (MDFN_UNLIKELY(*ra_mask_p & (1u << *ra_which_p)))\n'
        '   {\n'
        '      read_absorb[*ra_which_p] = 0;\n'
        '      *ra_mask_p &= ~(1u << *ra_which_p);\n'
        '   }\n'
        '   *ra_which_p = 0;\n'
        '   ReadAbsorbWhich = 0;\n'
        '   return ReadInstruction_Miss(timestamp, address);\n'
        '}\n'
        '\n'
        'static INLINE uint32_t ReadInstruction_fast(int32_t *timestamp, uint32_t address,\n'
        '      const __ICache *icache, uint8_t *read_absorb, uint8_t *ra_which_p, uint32_t *ra_mask_p)\n'
        '{\n'
        '   const __ICache *ic = &icache[(address & 0xFFC) >> 2];\n'
        '   if (MDFN_UNLIKELY(ic->TV != address))\n'
        '      return ReadInstruction_Slow(timestamp, address, read_absorb, ra_which_p, ra_mask_p);\n'
        '   return ic->Data;\n'
        '}',
        'static uint32_t NO_INLINE ReadInstruction_Slow(int32_t *timestamp, uint32_t address,\n'
        '      uint8_t *ra_which_p, uint64_t *ra_mask_p)\n'
        '{\n'
        '   *ra_mask_p &= ~(1ULL << *ra_which_p);\n'
        '   *ra_which_p = 0;\n'
        '   /* Point ReadAbsorbWhich at dummy slot 0x22 so ReadInstruction_Miss does not clobber ReadAbsorb[0] */\n'
        '   ReadAbsorbWhich = 0x22;\n'
        '   return ReadInstruction_Miss(timestamp, address);\n'
        '}\n'
        '\n'
        'static INLINE uint32_t ReadInstruction_fast(int32_t *timestamp, uint32_t address,\n'
        '      const __ICache *icache, uint8_t *ra_which_p, uint64_t *ra_mask_p)\n'
        '{\n'
        '   const __ICache *ic = &icache[(address & 0xFFC) >> 2];\n'
        '   if (MDFN_UNLIKELY(ic->TV != address))\n'
        '      return ReadInstruction_Slow(timestamp, address, ra_which_p, ra_mask_p);\n'
        '   return ic->Data;\n'
        '}',
        'cpu.c ReadInstruction_Slow/fast 64-bit ra_mask',
    )
    replace_once(
        cpu_c,
        'static INLINE bool pgxp_ram_word_clear(const uint32_t *bits, uint32_t addr)\n'
        '{\n'
        '   if (MDFN_LIKELY((addr & 0xDF000000u) == 0x80000000u || addr < 0x01000000u))\n'
        '   {\n'
        '      uint32_t w = bits[(addr & 0x1FFFFFu) >> 7];\n'
        '      return (w == 0u) || ((w & (1u << ((addr >> 2) & 31u))) == 0u);\n'
        '   }\n'
        '   return false;\n'
        '}',
        'static INLINE bool pgxp_ram_word_clear(const uint32_t *bits, uint32_t addr)\n'
        '{\n'
        '   if (MDFN_LIKELY((addr & 0xDF000000u) == 0x80000000u || addr < 0x01000000u))\n'
        '      return (bits[(addr & 0x1FFFFFu) >> 7] & (1u << ((addr >> 2) & 31u))) == 0u;\n'
        '   return false;\n'
        '}',
        'cpu.c simplify pgxp_ram_word_clear',
    )
    replace_once(
        cpu_c,
        '#define GPR_DEPRES_BEGIN if (MDFN_UNLIKELY(ra_mask & ~1u)) {\n'
        '#define GPR_DEP(n) do { unsigned tn_ = (n); if (tn_ != 0u && (ra_mask & (1u << tn_))) { read_absorb[tn_] = 0; ra_mask &= ~(1u << tn_); } } while (0)\n'
        '#define GPR_RES(n) do { unsigned tn_ = (n); if (tn_ != 0u && (ra_mask & (1u << tn_))) { read_absorb[tn_] = 0; ra_mask &= ~(1u << tn_); } } while (0)\n'
        '#define GPR_DEPRES_END }',
        '#define GPR_DEPRES_BEGIN\n'
        '#define GPR_DEP(n) do { ra_mask &= ~((1ULL << (n)) & ~1ULL); } while (0)\n'
        '#define GPR_RES(n) do { ra_mask &= ~((1ULL << (n)) & ~1ULL); } while (0)\n'
        '#define GPR_DEPRES_END',
        'cpu.c branchless zero-store GPR_DEP/GPR_RES',
    )
    replace_once(
        cpu_c,
        '   uint32_t local_bdbt = BDBT;\n'
        '   uint32_t ra_mask = 0u;',
        '   uint32_t local_bdbt = BDBT;\n'
        '   uint64_t ra_mask = 0ULL;',
        'cpu.c 64-bit ra_mask local',
    )
    replace_once(
        cpu_c,
        '   const PGXP_value * const pgxp_cpu_regs = CPU_reg;',
        '   PGXP_value * const pgxp_cpu_regs = CPU_reg;',
        'cpu.c writable pgxp_cpu_regs local for inline LH/LHU fast path',
    )
    replace_once(
        cpu_c,
        '   #define ReadInstruction(ts, addr) ReadInstruction_fast((ts), (addr), icache, read_absorb, &ra_which, &ra_mask)\n'
        '   #define ReadMemory_u8(ts, addr) ReadMemory_u8_fast((ts), (addr), main_ram, scratch_ram, ram_oc_bias, read_absorb, &ra_which, &ra_mask, read_fudge, &ld_absorb, &local_next_event_ts, &local_ipcache)\n'
        '   #define ReadMemory_u16(ts, addr) ReadMemory_u16_fast((ts), (addr), main_ram, scratch_ram, ram_oc_bias, read_absorb, &ra_which, &ra_mask, read_fudge, &ld_absorb, &local_next_event_ts, &local_ipcache)\n'
        '   #define ReadMemory_u32(ts, addr, ds24, lwc) ReadMemory_u32_fast((ts), (addr), (ds24), (lwc), main_ram, scratch_ram, ram_oc_bias, read_absorb, &ra_which, &ra_mask, read_fudge, &ld_absorb, &local_next_event_ts, &local_ipcache)',
        '   #define ReadInstruction(ts, addr) ReadInstruction_fast((ts), (addr), icache, &ra_which, &ra_mask)\n'
        '   #define ReadMemory_u8(ts, addr) ReadMemory_u8_fast((ts), (addr), main_ram, scratch_ram, ram_oc_bias, &ra_which, &ra_mask, read_fudge, &ld_absorb, &local_next_event_ts, &local_ipcache)\n'
        '   #define ReadMemory_u16(ts, addr) ReadMemory_u16_fast((ts), (addr), main_ram, scratch_ram, ram_oc_bias, &ra_which, &ra_mask, read_fudge, &ld_absorb, &local_next_event_ts, &local_ipcache)\n'
        '   #define ReadMemory_u32(ts, addr, ds24, lwc) ReadMemory_u32_fast((ts), (addr), (ds24), (lwc), main_ram, scratch_ram, ram_oc_bias, &ra_which, &ra_mask, read_fudge, &ld_absorb, &local_next_event_ts, &local_ipcache)',
        'cpu.c drop read_absorb arg from ReadInstruction/ReadMemory macros',
    )
    replace_once(
        cpu_c,
        '      for (i_ = 0u; i_ < 32u; i_++)\n'
        '         if (read_absorb[i_])\n'
        '            ra_mask |= 1u << i_;',
        '      for (i_ = 0u; i_ < 32u; i_++)\n'
        '         if (read_absorb[i_])\n'
        '            ra_mask |= 1ULL << i_;',
        'cpu.c 64-bit ra_mask init loop',
    )
    replace_once(
        cpu_c,
        '   if(MDFN_UNLIKELY(ra_mask & (1u << ra_which)))\n'
        '   {\n'
        '    if(--read_absorb[ra_which] == 0u)\n'
        '     ra_mask &= ~(1u << ra_which);\n'
        '   }\n'
        '   else\n'
        '    timestamp++;\n'
        '\n'
        '   #define DO_LDS() do { \\\n'
        '\tif(MDFN_LIKELY(LDWhich == 0x22)) \\\n'
        '\t{ \\\n'
        '\t read_fudge = 0x22; \\\n'
        '\t ra_which |= 2u; \\\n'
        '\t} \\\n'
        '\telse \\\n'
        '\t{ \\\n'
        '\t uint8_t la_ = (uint8_t)ld_absorb; \\\n'
        '\t gpr[LDWhich] = LDValue; \\\n'
        '\t read_absorb[LDWhich] = la_; \\\n'
        '\t if(la_) ra_mask |= (1u << LDWhich); \\\n'
        '\t else    ra_mask &= ~(1u << LDWhich); \\\n'
        '\t read_fudge = (uint8_t)LDWhich; \\\n'
        '\t ra_which |= (uint8_t)(LDWhich & 0x1Fu); \\\n'
        '\t LDWhich = 0x22; \\\n'
        '\t} \\\n'
        '   } while(0)\n'
        '   #define BEGIN_OPF(name) { op_##name:\n'
        '\n'
        '#if HAVE_COMPUTED_GOTO && PSX_DISPATCH_REPLICATE\n'
        '   #define REDISPATCH \\\n'
        '\tif(MDFN_UNLIKELY(timestamp >= local_next_event_ts)) \\\n'
        '\t goto RunSliceExit; \\\n'
        '\tgpr[0] = 0; \\\n'
        '\tif(MDFN_UNLIKELY(PC & 0x3)) \\\n'
        '\t goto AdELTrap; \\\n'
        '\tinstr = ReadInstruction(&timestamp, PC); \\\n'
        '\t{ \\\n'
        '\t uint32_t hi_ = instr >> 26; \\\n'
        '\t opf = (hi_ ? (0x40u | hi_) : (instr & 0x3Fu)) | local_ipcache; \\\n'
        '\t} \\\n'
        '\tif(MDFN_LIKELY(!ra_mask || !(ra_mask & (1u << ra_which)))) \\\n'
        '\t timestamp++; \\\n'
        '\telse if(--read_absorb[ra_which] == 0u) \\\n'
        '\t ra_mask &= ~(1u << ra_which);',
        '   if(MDFN_LIKELY(!((ra_mask >> ra_which) & 1ULL)))\n'
        '    timestamp++;\n'
        '   else if(--read_absorb[ra_which] == 0u)\n'
        '    ra_mask &= ~(1ULL << ra_which);\n'
        '\n'
        '   #define DO_LDS() do { \\\n'
        '\tuint32_t ld_w_ = LDWhich; \\\n'
        '\tuint8_t la_ = (ld_w_ == 0x22u) ? 0u : (uint8_t)ld_absorb; \\\n'
        '\tuint64_t ld_bit_ = 1ULL << ld_w_; \\\n'
        '\tgpr[ld_w_] = LDValue; \\\n'
        '\tread_absorb[ld_w_] = la_; \\\n'
        '\tra_mask = (ra_mask & ~ld_bit_) | ((uint64_t)(la_ != 0u) << ld_w_); \\\n'
        '\tread_fudge = (uint8_t)ld_w_; \\\n'
        '\tra_which |= (uint8_t)(ld_w_ & 0x1Fu); \\\n'
        '\tLDWhich = 0x22; \\\n'
        '   } while(0)\n'
        '   #define BEGIN_OPF(name) { op_##name:\n'
        '\n'
        '#if HAVE_COMPUTED_GOTO && PSX_DISPATCH_REPLICATE\n'
        '   #define REDISPATCH \\\n'
        '\tif(MDFN_UNLIKELY(timestamp >= local_next_event_ts)) \\\n'
        '\t goto RunSliceExit; \\\n'
        '\tgpr[0] = 0; \\\n'
        '\tif(MDFN_UNLIKELY(PC & 0x3)) \\\n'
        '\t goto AdELTrap; \\\n'
        '\tinstr = ReadInstruction(&timestamp, PC); \\\n'
        '\t{ \\\n'
        '\t uint32_t hi_ = instr >> 26; \\\n'
        '\t opf = (hi_ ? (0x40u | hi_) : (instr & 0x3Fu)) | local_ipcache; \\\n'
        '\t} \\\n'
        '\tif(MDFN_LIKELY(!((ra_mask >> ra_which) & 1ULL))) \\\n'
        '\t timestamp++; \\\n'
        '\telse if(--read_absorb[ra_which] == 0u) \\\n'
        '\t ra_mask &= ~(1ULL << ra_which);',
        'cpu.c branchless DO_LDS and single-branch REDISPATCH',
    )
    replace_once(
        cpu_c,
        '    BEGIN_OPF(SLL);\t// SLL\n'
        '\tRTYPE;\n'
        '\n'
        '\tGPR_DEPRES_BEGIN\n'
        '\tGPR_DEP(rt);\n'
        ' \tGPR_RES(rd);\n'
        '\tGPR_DEPRES_END\n'
        '\n'
        '\tuint32_t result = GPR[rt] << shamt;\n'
        '\n'
        '\tif (CPU_PGXP_MODES & PGXP_MODE_CPU)\n'
        '\t\tPGXP_CPU_SLL(instr, result, GPR[rt]);\n'
        '\n'
        '\tDO_LDS();\n'
        '\n'
        '\tGPR[rd] = result;\n'
        '\n'
        '    END_OPF;',
        '    BEGIN_OPF(SLL);\t// SLL (fast-path MIPS NOP 0x00000000)\n'
        '\tif (MDFN_LIKELY(!(CPU_PGXP_MODES & PGXP_MODE_CPU) && instr == 0u))\n'
        '\t{\n'
        '\t DO_LDS();\n'
        '\t}\n'
        '\telse\n'
        '\t{\n'
        '\t RTYPE;\n'
        '\n'
        '\t GPR_DEPRES_BEGIN\n'
        '\t GPR_DEP(rt);\n'
        '\t GPR_RES(rd);\n'
        '\t GPR_DEPRES_END\n'
        '\n'
        '\t uint32_t result = GPR[rt] << shamt;\n'
        '\n'
        '\t if (CPU_PGXP_MODES & PGXP_MODE_CPU)\n'
        '\t\tPGXP_CPU_SLL(instr, result, GPR[rt]);\n'
        '\n'
        '\t DO_LDS();\n'
        '\n'
        '\t GPR[rd] = result;\n'
        '\t}\n'
        '\n'
        '    END_OPF;',
        'cpu.c SLL NOP fast path',
    )
    replace_once(
        cpu_c,
        '   #define DO_BRANCH(arg_cond, arg_offset, arg_mask, arg_dolink, arg_linkreg)\\\n'
        '\t{\t\t\t\t\t\t\t\\\n'
        '\t const bool cond = (arg_cond);\t\t\t\t\\\n'
        '\t const uint32_t offset = (arg_offset);\t\t\t\\\n'
        '\t const uint32_t mask = (arg_mask);\t\t\t\\\n'
        '\t PC = new_PC;\t\t\t\t\t\t\\\n'
        '\t new_PC += 4;\t\t\t\t\t\t\\\n'
        '\t BDBT = 2;\t\t\t\t\t\t\\\n'
        '\t\t\t\t\t\t\t\t\\\n'
        '\t if(arg_dolink)\t\t\t\t\t\t\\\n'
        '\t  GPR[(arg_linkreg)] = new_PC;\t\t\t\t\\\n'
        '\t\t\t\t\t\t\t\t\\\n'
        '\t if(cond)\t\t\t\t\t\t\\\n'
        '\t {\t\t\t\t\t\t\t\\\n'
        '\t  new_PC = ((new_PC - 4) & mask) + offset;\t\t\\\n'
        '\t  BDBT = 3;\t\t\t\t\t\t\\\n'
        '\t }\t\t\t\t\t\t\t\\\n'
        '\t\t\t\t\t\t\t\t\\\n'
        '\t BRANCH_DISPATCH\t\t\t\t\t\\\n'
        '\t}',
        '   #define DO_BRANCH(arg_cond, arg_offset, arg_mask, arg_dolink, arg_linkreg)\\\n'
        '\t{\t\t\t\t\t\t\t\\\n'
        '\t const bool cond = (arg_cond);\t\t\t\t\\\n'
        '\t const uint32_t offset = (arg_offset);\t\t\t\\\n'
        '\t const uint32_t mask = (arg_mask);\t\t\t\\\n'
        '\t const uint32_t cur_npc = new_PC;\t\t\t\\\n'
        '\t const uint32_t fall_npc = cur_npc + 4;\t\t\t\\\n'
        '\t const uint32_t taken_npc = (cur_npc & mask) + offset;\t\\\n'
        '\t PC = cur_npc;\t\t\t\t\t\t\\\n'
        '\t if(arg_dolink)\t\t\t\t\t\t\\\n'
        '\t  GPR[(arg_linkreg)] = fall_npc;\t\t\t\\\n'
        '\t new_PC = cond ? taken_npc : fall_npc;\t\t\t\\\n'
        '\t BDBT = 2u + (uint32_t)cond;\t\t\t\t\\\n'
        '\t BRANCH_DISPATCH\t\t\t\t\t\\\n'
        '\t}',
        'cpu.c branchless DO_BRANCH (CSEL/CINC)',
    )
    replace_once(
        cpu_c,
        '\t  uint32_t delta = (uint32_t)(muldiv_ts_done - timestamp);\n'
        '\t  if(ra_mask & (1u << ra_which))\n'
        '\t  {\n'
        '\t   if(read_absorb[ra_which] > delta)\n'
        '\t    read_absorb[ra_which] = (uint8_t)(read_absorb[ra_which] - delta);\n'
        '\t   else\n'
        '\t   {\n'
        '\t    read_absorb[ra_which] = 0u;\n'
        '\t    ra_mask &= ~(1u << ra_which);\n'
        '\t   }\n'
        '\t  }\n'
        '\t  timestamp = muldiv_ts_done;\n'
        '\t }\n'
        '\t}\n'
        '\n'
        '\tGPR[rd] = HI;',
        '\t  uint32_t delta = (uint32_t)(muldiv_ts_done - timestamp);\n'
        '\t  if(ra_mask & (1ULL << ra_which))\n'
        '\t  {\n'
        '\t   if(read_absorb[ra_which] > delta)\n'
        '\t    read_absorb[ra_which] = (uint8_t)(read_absorb[ra_which] - delta);\n'
        '\t   else\n'
        '\t   {\n'
        '\t    read_absorb[ra_which] = 0u;\n'
        '\t    ra_mask &= ~(1ULL << ra_which);\n'
        '\t   }\n'
        '\t  }\n'
        '\t  timestamp = muldiv_ts_done;\n'
        '\t }\n'
        '\t}\n'
        '\n'
        '\tGPR[rd] = HI;',
        'cpu.c 64-bit ra_mask shift in MFHI',
    )
    replace_once(
        cpu_c,
        '\t  uint32_t delta = (uint32_t)(muldiv_ts_done - timestamp);\n'
        '\t  if(ra_mask & (1u << ra_which))\n'
        '\t  {\n'
        '\t   if(read_absorb[ra_which] > delta)\n'
        '\t    read_absorb[ra_which] = (uint8_t)(read_absorb[ra_which] - delta);\n'
        '\t   else\n'
        '\t   {\n'
        '\t    read_absorb[ra_which] = 0u;\n'
        '\t    ra_mask &= ~(1u << ra_which);\n'
        '\t   }\n'
        '\t  }\n'
        '\t  timestamp = muldiv_ts_done;\n'
        '\t }\n'
        '\t}\n'
        '\n'
        '\tGPR[rd] = LO;',
        '\t  uint32_t delta = (uint32_t)(muldiv_ts_done - timestamp);\n'
        '\t  if(ra_mask & (1ULL << ra_which))\n'
        '\t  {\n'
        '\t   if(read_absorb[ra_which] > delta)\n'
        '\t    read_absorb[ra_which] = (uint8_t)(read_absorb[ra_which] - delta);\n'
        '\t   else\n'
        '\t   {\n'
        '\t    read_absorb[ra_which] = 0u;\n'
        '\t    ra_mask &= ~(1ULL << ra_which);\n'
        '\t   }\n'
        '\t  }\n'
        '\t  timestamp = muldiv_ts_done;\n'
        '\t }\n'
        '\t}\n'
        '\n'
        '\tGPR[rd] = LO;',
        'cpu.c 64-bit ra_mask shift in MFLO',
    )
    replace_once(
        cpu_c,
        '\tif (CPU_PGXP_MODES & PGXP_MODE_MEMORY)\n'
        '\t\tPGXP_CPU_LH(instr, LDValue, address);',
        '\tif (CPU_PGXP_MODES & PGXP_MODE_MEMORY)\n'
        '\t{\n'
        '#ifdef CPU_PGXP_HAS_MEM\n'
        '\t\tif (MDFN_LIKELY(!(CPU_PGXP_MODES & PGXP_MODE_CPU) &&\n'
        '\t\t    pgxp_ram_word_clear(pgxp_mem_bits, address)))\n'
        '\t\t{\n'
        '\t\t\tPGXP_value *d_ = &pgxp_cpu_regs[rt];\n'
        '\t\t\tmemset(d_, 0, sizeof(*d_));\n'
        '\t\t\td_->value = (uint32_t)(int32_t)(int16_t)LDValue;\n'
        '\t\t\td_->compFlags[1] = 1u;\n'
        '\t\t}\n'
        '\t\telse\n'
        '\t\t\tPGXP_CPU_LH(instr, LDValue, address);\n'
        '#endif\n'
        '\t}',
        'cpu.c inline PGXP fast path on LH',
    )
    replace_once(
        cpu_c,
        '\tif (CPU_PGXP_MODES & PGXP_MODE_MEMORY)\n'
        '\t\tPGXP_CPU_LHU(instr, LDValue, address);',
        '\tif (CPU_PGXP_MODES & PGXP_MODE_MEMORY)\n'
        '\t{\n'
        '#ifdef CPU_PGXP_HAS_MEM\n'
        '\t\tif (MDFN_LIKELY(!(CPU_PGXP_MODES & PGXP_MODE_CPU) &&\n'
        '\t\t    pgxp_ram_word_clear(pgxp_mem_bits, address)))\n'
        '\t\t{\n'
        '\t\t\tPGXP_value *d_ = &pgxp_cpu_regs[rt];\n'
        '\t\t\tmemset(d_, 0, sizeof(*d_));\n'
        '\t\t\td_->value = (uint32_t)(uint16_t)LDValue;\n'
        '\t\t\td_->compFlags[1] = 1u;\n'
        '\t\t}\n'
        '\t\telse\n'
        '\t\t\tPGXP_CPU_LHU(instr, LDValue, address);\n'
        '#endif\n'
        '\t}',
        'cpu.c inline PGXP fast path on LHU',
    )
    replace_once(
        cpu_c,
        '  local_next_event_ts = next_event_ts;\n'
        '  local_ipcache = IPCache;\n'
        ' } while(1);\n'
        '\n'
        ' if(gte_ts_done > 0)',
        '  local_next_event_ts = next_event_ts;\n'
        '  local_ipcache = IPCache;\n'
        ' } while(1);\n'
        '\n'
        ' gpr[0] = 0;\n'
        ' {\n'
        '  unsigned i_;\n'
        '  for (i_ = 0u; i_ < 32u; i_++)\n'
        '   if (!(ra_mask & (1ULL << i_)))\n'
        '    read_absorb[i_] = 0u;\n'
        ' }\n'
        '\n'
        ' if(gte_ts_done > 0)',
        'cpu.c flush cleared read_absorb slots and gpr[0] on CPU_RunReal exit',
    )

    # 5b. mednafen/psx/cdc.c: coarse CD-ROM/CHD sector read timing for phase decomposition
    cdc_c = src_dir / 'mednafen' / 'psx' / 'cdc.c'
    replace_once(
        cdc_c,
        '#include <string.h>',
        '#include <string.h>\n#include <time.h>\n\n'
        'static uint64_t bm_cdc_read_ns = 0;\n'
        'static uint32_t bm_cdc_sectors = 0;\n'
        'static inline uint64_t bm_cdc_now_ns(void)\n'
        '{\n'
        '#ifdef __APPLE__\n'
        '   return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);\n'
        '#else\n'
        '   return 0;\n'
        '#endif\n'
        '}\n'
        'void beetle_metal_cdc_take_phase_stats(uint64_t *out_cd_read_ns, uint32_t *out_cd_sectors)\n'
        '{\n'
        '   if (out_cd_read_ns) *out_cd_read_ns = bm_cdc_read_ns;\n'
        '   if (out_cd_sectors) *out_cd_sectors = bm_cdc_sectors;\n'
        '   bm_cdc_read_ns = 0;\n'
        '   bm_cdc_sectors = 0;\n'
        '}',
        'cdc.c phase timing decl',
    )
    replace_once(
        cdc_c,
        '   if (cd_async && cdc->SeekRetryCounter)\n'
        '   {\n'
        '      if (!CDIF_ReadRawSector(cdc->Cur_CDIF, target, cdc->CurSector, 0))\n'
        '      {\n'
        '         cdc->SeekRetryCounter--;\n'
        '         cdc->PSRCounter = 33868800 / 75;\n'
        '         return;\n'
        '      }\n'
        '   }\n'
        '   else if (cd_warned_slow)\n'
        '   {\n'
        '      /* Return value intentionally discarded - on failure CDIF_ST\n'
        '       * zeroes the buffer via cdromif.c and CDAccess_Image always\n'
        '       * populates it to a defined state via MakeSubPQ + memset, so\n'
        '       * DecodeSubQ below is safe to run on the buffer regardless. */\n'
        '      (void)CDIF_ReadRawSector(cdc->Cur_CDIF, target, cdc->CurSector, -1);\n'
        '   }\n'
        '   else if (!CDIF_ReadRawSector(cdc->Cur_CDIF, target, cdc->CurSector, cd_slow_timeout))',
        '   {\n'
        '   uint64_t bm_cd_t0 = bm_cdc_now_ns();\n'
        '   if (cd_async && cdc->SeekRetryCounter)\n'
        '   {\n'
        '      if (!CDIF_ReadRawSector(cdc->Cur_CDIF, target, cdc->CurSector, 0))\n'
        '      {\n'
        '         bm_cdc_read_ns += (bm_cdc_now_ns() - bm_cd_t0);\n'
        '         cdc->SeekRetryCounter--;\n'
        '         cdc->PSRCounter = 33868800 / 75;\n'
        '         return;\n'
        '      }\n'
        '   }\n'
        '   else if (cd_warned_slow)\n'
        '   {\n'
        '      /* Return value intentionally discarded - on failure CDIF_ST\n'
        '       * zeroes the buffer via cdromif.c and CDAccess_Image always\n'
        '       * populates it to a defined state via MakeSubPQ + memset, so\n'
        '       * DecodeSubQ below is safe to run on the buffer regardless. */\n'
        '      (void)CDIF_ReadRawSector(cdc->Cur_CDIF, target, cdc->CurSector, -1);\n'
        '   }\n'
        '   else if (!CDIF_ReadRawSector(cdc->Cur_CDIF, target, cdc->CurSector, cd_slow_timeout))',
        'cdc.c time CDIF_ReadRawSector begin',
    )
    replace_once(
        cdc_c,
        '      /* Same intentional-discard contract as above. */\n'
        '      (void)CDIF_ReadRawSector(cdc->Cur_CDIF, target, cdc->CurSector, -1);\n'
        '   }\n'
        '\n'
        '   PS_CDC_DecodeSubQ(cdc, target + 2352);',
        '      /* Same intentional-discard contract as above. */\n'
        '      (void)CDIF_ReadRawSector(cdc->Cur_CDIF, target, cdc->CurSector, -1);\n'
        '   }\n'
        '   bm_cdc_read_ns += (bm_cdc_now_ns() - bm_cd_t0);\n'
        '   bm_cdc_sectors++;\n'
        '   }\n'
        '\n'
        '   PS_CDC_DecodeSubQ(cdc, target + 2352);',
        'cdc.c time CDIF_ReadRawSector end',
    )

    # 5c. mednafen/psx/frontio.h & frontio.c: per-port DualShock digital/analog startup override
    #     (0x41 digital boot by default so Tekken 1/2 & all early PS1 games work on P1 & P2,
    #     while DualShock games still switch to 0x73 via 0x43/0x44!) + SIO poll/reply/error telemetry.
    frontio_h = src_dir / 'mednafen' / 'psx' / 'frontio.h'
    replace_once(
        frontio_h,
        '   int32_t  chair_y;\n};',
        '   int32_t  chair_y;\n   int      bm_port_index_plus1;\n};',
        'frontio.h bm_port_index_plus1',
    )

    frontio_c = src_dir / 'mednafen' / 'psx' / 'frontio.c'
    replace_once(
        frontio_c,
        '         uint32_t chair_colors[8];\n};',
        '         uint32_t chair_colors[8];\n};\n\n'
        '/* RewindBox Beetle Metal per-port DualShock startup mode & SIO telemetry */\n'
        'static FrontIO *bm_active_fio = NULL;\n'
        'static int      bm_port_analog_mode[8]   = { -1, -1, -1, -1, -1, -1, -1, -1 };\n'
        'static uint32_t bm_port_sio_polls[8]     = { 0 };\n'
        'static uint32_t bm_port_sio_errors[8]    = { 0 };\n'
        'static uint8_t  bm_port_last_reply_id[8] = { 0 };\n'
        'static uint8_t  bm_port_last_cmd[8]      = { 0 };\n'
        'static uint8_t  bm_port_analog_active[8] = { 0 };\n'
        'static uint8_t  bm_port_config_mode[8]   = { 0 };\n'
        '\n'
        'static inline void bm_frontio_record_reply(InputDevice *dev, uint8_t reply_id,\n'
        '                                           uint8_t analog_active, uint8_t config_mode)\n'
        '{\n'
        '   int p = dev ? (dev->bm_port_index_plus1 - 1) : -1;\n'
        '   if (p >= 0 && p < 8)\n'
        '   {\n'
        '      bm_port_last_reply_id[p] = reply_id;\n'
        '      bm_port_analog_active[p] = analog_active;\n'
        '      bm_port_config_mode[p]   = config_mode;\n'
        '   }\n'
        '}\n'
        '\n'
        'static inline void bm_frontio_record_cmd(InputDevice *dev, uint8_t cmd, int is_poll, int is_err)\n'
        '{\n'
        '   int p = dev ? (dev->bm_port_index_plus1 - 1) : -1;\n'
        '   if (p >= 0 && p < 8)\n'
        '   {\n'
        '      bm_port_last_cmd[p] = cmd;\n'
        '      if (is_poll) bm_port_sio_polls[p]++;\n'
        '      if (is_err)  bm_port_sio_errors[p]++;\n'
        '   }\n'
        '}',
        'frontio.c telemetry & per-port analog mode state',
    )
    replace_once(
        frontio_c,
        '   for (i = 0; i < 2; i++)\n'
        '      self->DevicesTap[i] = (InputDevice_Multitap *)Device_Multitap_Create();\n'
        '\n'
        '   FrontIO_MapDevicesToPorts(self_);\n'
        '}',
        '   for (i = 0; i < 2; i++)\n'
        '      self->DevicesTap[i] = (InputDevice_Multitap *)Device_Multitap_Create();\n'
        '\n'
        '   FrontIO_MapDevicesToPorts(self_);\n'
        '   bm_active_fio = self;\n'
        '}',
        'frontio.c track bm_active_fio in Ctor',
    )
    replace_once(
        frontio_c,
        '   if(self->DummyDevice)\n'
        '      free(self->DummyDevice);\n'
        '   self->DummyDevice = NULL;\n'
        '}',
        '   if(self->DummyDevice)\n'
        '      free(self->DummyDevice);\n'
        '   self->DummyDevice = NULL;\n'
        '   if (bm_active_fio == self)\n'
        '      bm_active_fio = NULL;\n'
        '}',
        'frontio.c clear bm_active_fio in Destroy',
    )
    replace_once(
        frontio_c,
        '   (self->Devices[port])->vt->SetAMCT((self->Devices[port]), self->amct_enabled);',
        '   if (port < 8)\n'
        '   {\n'
        '      if (self->Devices[port])\n'
        '         self->Devices[port]->bm_port_index_plus1 = (int)(port + 1);\n'
        '      bm_port_sio_polls[port]     = 0;\n'
        '      bm_port_sio_errors[port]    = 0;\n'
        '      bm_port_last_reply_id[port] = 0;\n'
        '      bm_port_last_cmd[port]      = 0;\n'
        '      bm_port_analog_active[port] = (!strcmp(type, "dualanalog") || !strcmp(type, "analogjoy") ||\n'
        '                                     !strcmp(type, "negcon") || !strcmp(type, "negconrumble")) ? 1 : 0;\n'
        '      bm_port_config_mode[port]   = 0;\n'
        '   }\n'
        '   (self->Devices[port])->vt->SetAMCT((self->Devices[port]), self->amct_enabled);',
        'frontio.c tag port index and reset telemetry in SetInput',
    )
    replace_once(
        frontio_c,
        '   self->amct_enabled = enabled;\n'
        '   if(self->amct_enabled)\n'
        '      self->analog_mode = setting_apply_analog_default;\n'
        '   else\n'
        '      self->analog_mode = true;\n'
        '\n'
        '   self->am_prev_info = self->analog_mode;',
        '   {\n'
        '      int bm_p = self->base.bm_port_index_plus1 - 1;\n'
        '      int bm_ov = (bm_p >= 0 && bm_p < 8) ? bm_port_analog_mode[bm_p] : -1;\n'
        '      if (bm_ov == 0)\n'
        '      {\n'
        '         self->amct_enabled = true;\n'
        '         self->analog_mode = false;\n'
        '         self->analog_mode_locked = false;\n'
        '         self->combo_anatoggle_counter = -2;\n'
        '      }\n'
        '      else if (bm_ov == 1)\n'
        '      {\n'
        '         self->amct_enabled = false;\n'
        '         self->analog_mode = true;\n'
        '         self->analog_mode_locked = false;\n'
        '         self->combo_anatoggle_counter = -2;\n'
        '      }\n'
        '      else\n'
        '      {\n'
        '         self->amct_enabled = enabled;\n'
        '         if(self->amct_enabled)\n'
        '            self->analog_mode = setting_apply_analog_default;\n'
        '         else\n'
        '            self->analog_mode = true;\n'
        '      }\n'
        '      if (bm_p >= 0 && bm_p < 8)\n'
        '         bm_port_analog_active[bm_p] = self->analog_mode ? 1 : 0;\n'
        '   }\n'
        '\n'
        '   self->am_prev_info = self->analog_mode;',
        'frontio.c per-port override in DualShock_SetAMCT',
    )
    replace_once(
        frontio_c,
        '   if(self->amct_enabled)\n'
        '      self->analog_mode = setting_apply_analog_default;\n'
        '   else\n'
        '      self->analog_mode = true;\n'
        '   self->analog_mode_locked = false;',
        '   {\n'
        '      int bm_p = self->base.bm_port_index_plus1 - 1;\n'
        '      int bm_ov = (bm_p >= 0 && bm_p < 8) ? bm_port_analog_mode[bm_p] : -1;\n'
        '      if (bm_ov == 0)\n'
        '      {\n'
        '         self->amct_enabled = true;\n'
        '         self->analog_mode = false;\n'
        '         self->analog_mode_locked = false;\n'
        '         self->combo_anatoggle_counter = -2;\n'
        '      }\n'
        '      else if (bm_ov == 1)\n'
        '      {\n'
        '         self->amct_enabled = false;\n'
        '         self->analog_mode = true;\n'
        '         self->analog_mode_locked = false;\n'
        '         self->combo_anatoggle_counter = -2;\n'
        '      }\n'
        '      else if(self->amct_enabled)\n'
        '         self->analog_mode = setting_apply_analog_default;\n'
        '      else\n'
        '         self->analog_mode = true;\n'
        '      if (bm_p >= 0 && bm_p < 8)\n'
        '         bm_port_analog_active[bm_p] = self->analog_mode ? 1 : 0;\n'
        '   }\n'
        '   self->analog_mode_locked = false;',
        'frontio.c per-port override in DualShock_Power',
    )
    replace_once(
        frontio_c,
        '      if(self->amct_enabled)\n'
        '      {\n'
        '         if(self->buttons[0] == analog_combo[0] && self->buttons[1] == analog_combo[1])\n'
        '         {\n'
        '            if(self->combo_anatoggle_counter == -1)\n'
        '               self->combo_anatoggle_counter = 0;\n'
        '            else if(self->combo_anatoggle_counter >= (44100 * (768 * analog_combo_hold)))',
        '      if(self->amct_enabled)\n'
        '      {\n'
        '         /* Guard against unset analog_combo={0,0} / hold=0 toggling 0x41<->0x73 on every release */\n'
        '         if((analog_combo[0] != 0 || analog_combo[1] != 0) &&\n'
        '            self->buttons[0] == analog_combo[0] && self->buttons[1] == analog_combo[1])\n'
        '         {\n'
        '            if(self->combo_anatoggle_counter == -1)\n'
        '               self->combo_anatoggle_counter = 0;\n'
        '            else if(self->combo_anatoggle_counter >= (44100 * (768 * (analog_combo_hold ? analog_combo_hold : 1))))',
        'frontio.c guard CheckManualAnaModeChange against zero combo/hold',
    )
    replace_once(
        frontio_c,
        '         else\n'
        '            self->analog_mode = !self->analog_mode;\n'
        '      }',
        '         else\n'
        '         {\n'
        '            self->analog_mode = !self->analog_mode;\n'
        '            if (self->base.bm_port_index_plus1 >= 1 && self->base.bm_port_index_plus1 <= 8)\n'
        '               bm_port_analog_active[self->base.bm_port_index_plus1 - 1] = self->analog_mode ? 1 : 0;\n'
        '         }\n'
        '      }',
        'frontio.c mirror analog_mode toggle',
    )
    replace_once(
        frontio_c,
        '            switch(self->receive_buffer)\n'
        '            {\n'
        '               case 0x00:\n'
        '                  self->analog_mode = false;\n'
        '                  /* fprintf(stderr, "Analog mode disabled\\n"); */\n'
        '                  break;\n'
        '\n'
        '               case 0x01:\n'
        '                  self->analog_mode = true;\n'
        '                  /* fprintf(stderr, "Analog mode enabled\\n"); */\n'
        '                  break;\n'
        '            }',
        '            switch(self->receive_buffer)\n'
        '            {\n'
        '               case 0x00:\n'
        '                  self->analog_mode = false;\n'
        '                  if (self->base.bm_port_index_plus1 >= 1 && self->base.bm_port_index_plus1 <= 8)\n'
        '                     bm_port_analog_active[self->base.bm_port_index_plus1 - 1] = 0;\n'
        '                  /* fprintf(stderr, "Analog mode disabled\\n"); */\n'
        '                  break;\n'
        '\n'
        '               case 0x01:\n'
        '                  self->analog_mode = true;\n'
        '                  if (self->base.bm_port_index_plus1 >= 1 && self->base.bm_port_index_plus1 <= 8)\n'
        '                     bm_port_analog_active[self->base.bm_port_index_plus1 - 1] = 1;\n'
        '                  /* fprintf(stderr, "Analog mode enabled\\n"); */\n'
        '                  break;\n'
        '            }',
        'frontio.c mirror DualShock 0x44 analog_mode switch',
    )
    # SIO reply/poll/error telemetry in Gamepad, DualAnalog, DualShock, neGcon clocks
    replace_once(
        frontio_c,
        '               self->transmit_buffer[0] = 0x41;\n'
        '               self->transmit_pos = 0;\n'
        '               self->transmit_count = 1;\n'
        '               self->command_phase++;',
        '               self->transmit_buffer[0] = 0x41;\n'
        '               bm_frontio_record_reply(self_, 0x41, 0, 0);\n'
        '               self->transmit_pos = 0;\n'
        '               self->transmit_count = 1;\n'
        '               self->command_phase++;',
        'frontio.c Gamepad_Clock reply 0x41',
    )
    replace_once(
        frontio_c,
        '               /* printf("PAD COmmand 0x42, sl=%u\\n", GPU->GetScanlineNum()); */\n'
        '\n'
        '               self->transmit_buffer[1] = 0xFF ^ self->buttons[0];\n'
        '               self->transmit_buffer[2] = 0xFF ^ self->buttons[1];\n'
        '               self->transmit_pos = 0;\n'
        '               self->transmit_count = 3;\n'
        '            }\n'
        '            else\n'
        '            {\n'
        '               self->command_phase = -1;\n'
        '               self->transmit_buffer[1] = 0;\n'
        '               self->transmit_buffer[2] = 0;\n'
        '               self->transmit_pos = 0;\n'
        '               self->transmit_count = 0;\n'
        '            }',
        '               /* printf("PAD COmmand 0x42, sl=%u\\n", GPU->GetScanlineNum()); */\n'
        '\n'
        '               bm_frontio_record_cmd(self_, self->command, 1, 0);\n'
        '               self->transmit_buffer[1] = 0xFF ^ self->buttons[0];\n'
        '               self->transmit_buffer[2] = 0xFF ^ self->buttons[1];\n'
        '               self->transmit_pos = 0;\n'
        '               self->transmit_count = 3;\n'
        '            }\n'
        '            else\n'
        '            {\n'
        '               bm_frontio_record_cmd(self_, self->command, 0, (self->command != 0x43) ? 1 : 0);\n'
        '               self->command_phase = -1;\n'
        '               self->transmit_buffer[1] = 0;\n'
        '               self->transmit_buffer[2] = 0;\n'
        '               self->transmit_pos = 0;\n'
        '               self->transmit_count = 0;\n'
        '            }',
        'frontio.c Gamepad_Clock cmd telemetry',
    )
    replace_once(
        frontio_c,
        '               self->transmit_buffer[0] = self->joystick_mode ? 0x53 : 0x73;\n'
        '               self->transmit_pos = 0;\n'
        '               self->transmit_count = 1;\n'
        '               self->command_phase++;',
        '               self->transmit_buffer[0] = self->joystick_mode ? 0x53 : 0x73;\n'
        '               bm_frontio_record_reply(self_, self->transmit_buffer[0], 1, 0);\n'
        '               self->transmit_pos = 0;\n'
        '               self->transmit_count = 1;\n'
        '               self->command_phase++;',
        'frontio.c DualAnalog_Clock reply 0x53/0x73',
    )
    replace_once(
        frontio_c,
        '            if(self->command == 0x42)\n'
        '            {\n'
        '               self->transmit_buffer[1] = 0xFF ^ self->buttons[0];\n'
        '               self->transmit_buffer[2] = 0xFF ^ self->buttons[1];\n'
        '               self->transmit_buffer[3] = self->axes[0][0];\n'
        '               self->transmit_buffer[4] = self->axes[0][1];\n'
        '               self->transmit_buffer[5] = self->axes[1][0];\n'
        '               self->transmit_buffer[6] = self->axes[1][1];\n'
        '               self->transmit_pos = 0;\n'
        '               self->transmit_count = 7;\n'
        '            }\n'
        '            else\n'
        '            {\n'
        '               self->command_phase = -1;\n'
        '               self->transmit_buffer[1] = 0;\n'
        '               self->transmit_buffer[2] = 0;\n'
        '               self->transmit_pos = 0;\n'
        '               self->transmit_count = 0;\n'
        '            }',
        '            if(self->command == 0x42)\n'
        '            {\n'
        '               bm_frontio_record_cmd(self_, self->command, 1, 0);\n'
        '               self->transmit_buffer[1] = 0xFF ^ self->buttons[0];\n'
        '               self->transmit_buffer[2] = 0xFF ^ self->buttons[1];\n'
        '               self->transmit_buffer[3] = self->axes[0][0];\n'
        '               self->transmit_buffer[4] = self->axes[0][1];\n'
        '               self->transmit_buffer[5] = self->axes[1][0];\n'
        '               self->transmit_buffer[6] = self->axes[1][1];\n'
        '               self->transmit_pos = 0;\n'
        '               self->transmit_count = 7;\n'
        '            }\n'
        '            else\n'
        '            {\n'
        '               bm_frontio_record_cmd(self_, self->command, 0, (self->command != 0x43) ? 1 : 0);\n'
        '               self->command_phase = -1;\n'
        '               self->transmit_buffer[1] = 0;\n'
        '               self->transmit_buffer[2] = 0;\n'
        '               self->transmit_pos = 0;\n'
        '               self->transmit_count = 0;\n'
        '            }',
        'frontio.c DualAnalog_Clock cmd telemetry',
    )
    replace_once(
        frontio_c,
        '               if(self->mad_munchkins)\n'
        '               {\n'
        '                  self->transmit_buffer[0] = 0xF3;\n'
        '                  self->transmit_pos = 0;\n'
        '                  self->transmit_count = 1;\n'
        '                  self->command_phase = 101;\n'
        '               }\n'
        '               else\n'
        '               {\n'
        '                  self->transmit_buffer[0] = self->analog_mode ? 0x73 : 0x41;\n'
        '                  self->transmit_pos = 0;\n'
        '                  self->transmit_count = 1;\n'
        '                  self->command_phase++;\n'
        '               }',
        '               if(self->mad_munchkins)\n'
        '               {\n'
        '                  self->transmit_buffer[0] = 0xF3;\n'
        '                  bm_frontio_record_reply(self_, 0xF3, self->analog_mode ? 1 : 0, 1);\n'
        '                  self->transmit_pos = 0;\n'
        '                  self->transmit_count = 1;\n'
        '                  self->command_phase = 101;\n'
        '               }\n'
        '               else\n'
        '               {\n'
        '                  self->transmit_buffer[0] = self->analog_mode ? 0x73 : 0x41;\n'
        '                  bm_frontio_record_reply(self_, self->transmit_buffer[0], self->analog_mode ? 1 : 0, 0);\n'
        '                  self->transmit_pos = 0;\n'
        '                  self->transmit_count = 1;\n'
        '                  self->command_phase++;\n'
        '               }',
        'frontio.c DualShock_Clock reply 0x41/0x73/0xF3',
    )
    replace_once(
        frontio_c,
        '            if(self->command == 0x42)\n'
        '            {\n'
        '               self->transmit_buffer[0] = 0x5A;\n'
        '               self->transmit_pos = 0;\n'
        '               self->transmit_count = 1;\n'
        '               self->command_phase = (self->command << 8) | 0x00;\n'
        '            }\n'
        '            else if(self->command == 0x43)\n'
        '            {\n'
        '               self->transmit_pos = 0;\n'
        '               if(self->analog_mode)\n'
        '               {\n'
        '                  self->transmit_buffer[1] = 0xFF ^ self->buttons[0];\n'
        '                  self->transmit_buffer[2] = 0xFF ^ self->buttons[1];\n'
        '                  self->transmit_buffer[3] = self->axes[0][0];\n'
        '                  self->transmit_buffer[4] = self->axes[0][1];\n'
        '                  self->transmit_buffer[5] = self->axes[1][0];\n'
        '                  self->transmit_buffer[6] = self->axes[1][1];\n'
        '                  self->transmit_count = 7;\n'
        '               }\n'
        '               else\n'
        '               {\n'
        '                  self->transmit_buffer[1] = 0xFF ^ self->buttons[0];\n'
        '                  self->transmit_buffer[2] = 0xFF ^ self->buttons[1];\n'
        '                  self->transmit_count = 3;\n'
        '               }\n'
        '            }\n'
        '            else\n'
        '            {\n'
        '               self->command_phase = -1;\n'
        '               self->transmit_buffer[1] = 0;\n'
        '               self->transmit_buffer[2] = 0;\n'
        '               self->transmit_pos = 0;\n'
        '               self->transmit_count = 0;\n'
        '            }',
        '            if(self->command == 0x42)\n'
        '            {\n'
        '               bm_frontio_record_cmd(self_, self->command, 1, 0);\n'
        '               self->transmit_buffer[0] = 0x5A;\n'
        '               self->transmit_pos = 0;\n'
        '               self->transmit_count = 1;\n'
        '               self->command_phase = (self->command << 8) | 0x00;\n'
        '            }\n'
        '            else if(self->command == 0x43)\n'
        '            {\n'
        '               bm_frontio_record_cmd(self_, self->command, 0, 0);\n'
        '               self->transmit_pos = 0;\n'
        '               if(self->analog_mode)\n'
        '               {\n'
        '                  self->transmit_buffer[1] = 0xFF ^ self->buttons[0];\n'
        '                  self->transmit_buffer[2] = 0xFF ^ self->buttons[1];\n'
        '                  self->transmit_buffer[3] = self->axes[0][0];\n'
        '                  self->transmit_buffer[4] = self->axes[0][1];\n'
        '                  self->transmit_buffer[5] = self->axes[1][0];\n'
        '                  self->transmit_buffer[6] = self->axes[1][1];\n'
        '                  self->transmit_count = 7;\n'
        '               }\n'
        '               else\n'
        '               {\n'
        '                  self->transmit_buffer[1] = 0xFF ^ self->buttons[0];\n'
        '                  self->transmit_buffer[2] = 0xFF ^ self->buttons[1];\n'
        '                  self->transmit_count = 3;\n'
        '               }\n'
        '            }\n'
        '            else\n'
        '            {\n'
        '               bm_frontio_record_cmd(self_, self->command, 0, 1);\n'
        '               self->command_phase = -1;\n'
        '               self->transmit_buffer[1] = 0;\n'
        '               self->transmit_buffer[2] = 0;\n'
        '               self->transmit_pos = 0;\n'
        '               self->transmit_count = 0;\n'
        '            }',
        'frontio.c DualShock_Clock cmd telemetry',
    )
    replace_once(
        frontio_c,
        '               self->transmit_buffer[0] = 0x23;\n'
        '               self->transmit_pos = 0;\n'
        '               self->transmit_count = 1;\n'
        '               self->command_phase++;\n'
        '               *dsr_pulse_delay = 256;',
        '               self->transmit_buffer[0] = 0x23;\n'
        '               bm_frontio_record_reply(self_, 0x23, 1, 0);\n'
        '               self->transmit_pos = 0;\n'
        '               self->transmit_count = 1;\n'
        '               self->command_phase++;\n'
        '               *dsr_pulse_delay = 256;',
        'frontio.c neGcon_Clock reply 0x23',
    )
    replace_once(
        frontio_c,
        '               self->transmit_buffer[6] = self->anabuttons[2];\t\t/*  Left shoulder analog button, "" */\n'
        '               self->transmit_pos = 0;\n'
        '               self->transmit_count = 7;\n'
        '               *dsr_pulse_delay = 256;\n'
        '            }\n'
        '            else\n'
        '            {\n'
        '               self->command_phase = -1;\n'
        '               self->transmit_buffer[1] = 0;\n'
        '               self->transmit_buffer[2] = 0;\n'
        '               self->transmit_pos = 0;\n'
        '               self->transmit_count = 0;\n'
        '            }',
        '               bm_frontio_record_cmd(self_, self->command, 1, 0);\n'
        '               self->transmit_buffer[6] = self->anabuttons[2];\t\t/*  Left shoulder analog button, "" */\n'
        '               self->transmit_pos = 0;\n'
        '               self->transmit_count = 7;\n'
        '               *dsr_pulse_delay = 256;\n'
        '            }\n'
        '            else\n'
        '            {\n'
        '               bm_frontio_record_cmd(self_, self->command, 0, (self->command != 0x43) ? 1 : 0);\n'
        '               self->command_phase = -1;\n'
        '               self->transmit_buffer[1] = 0;\n'
        '               self->transmit_buffer[2] = 0;\n'
        '               self->transmit_pos = 0;\n'
        '               self->transmit_count = 0;\n'
        '            }',
        'frontio.c neGcon_Clock cmd telemetry',
    )
    replace_once(
        frontio_c,
        'void FrontIO_Free(FrontIO *fio)\n'
        '{\n'
        '   if (!fio) return;\n'
        '   FrontIO_Destroy(fio);\n'
        '   free(fio);\n'
        '}',
        'void FrontIO_Free(FrontIO *fio)\n'
        '{\n'
        '   if (!fio) return;\n'
        '   FrontIO_Destroy(fio);\n'
        '   free(fio);\n'
        '}\n'
        '\n'
        'void beetle_metal_frontio_set_port_analog_mode(unsigned port, int mode)\n'
        '{\n'
        '   if (port >= 8) return;\n'
        '   bm_port_analog_mode[port] = mode;\n'
        '   if (bm_active_fio && bm_active_fio->Devices[port])\n'
        '      (bm_active_fio->Devices[port])->vt->SetAMCT(bm_active_fio->Devices[port], bm_active_fio->amct_enabled);\n'
        '}\n'
        '\n'
        'int beetle_metal_frontio_is_port_digital(unsigned port)\n'
        '{\n'
        '   if (port >= 8) return 0;\n'
        '   return (bm_port_analog_active[port] == 0) ? 1 : 0;\n'
        '}\n'
        '\n'
        'void beetle_metal_frontio_get_port_telemetry(\n'
        '   unsigned port, uint32_t *out_polls, uint32_t *out_errors,\n'
        '   uint8_t *out_reply_id, uint8_t *out_analog_active, uint8_t *out_config_mode)\n'
        '{\n'
        '   if (port >= 8) return;\n'
        '   if (out_polls)         *out_polls = bm_port_sio_polls[port];\n'
        '   if (out_errors)        *out_errors = bm_port_sio_errors[port];\n'
        '   if (out_reply_id)      *out_reply_id = bm_port_last_reply_id[port];\n'
        '   if (out_analog_active) *out_analog_active = bm_port_analog_active[port];\n'
        '   if (out_config_mode)   *out_config_mode = bm_port_config_mode[port];\n'
        '}',
        'frontio.c expose per-port analog mode & SIO telemetry API',
    )

    # 5d. input.c: allow explicit per-port manual modes to bypass psx_games.inc restriction
    #     while AUTO mode continues to honor compatibility_controller_mask[port], and expose state.
    input_c = src_dir / 'input.c'
    replace_once(
        input_c,
        'static uint32_t compatibility_controller_mask[ MAX_CONTROLLERS ] = {0};',
        'static uint32_t compatibility_controller_mask[ MAX_CONTROLLERS ] = {0};\n'
        'static uint8_t bm_respect_compat_db[ MAX_CONTROLLERS ] = { 1, 1, 1, 1, 1, 1, 1, 1 };',
        'input.c bm_respect_compat_db decl',
    )
    replace_once(
        input_c,
        'static unsigned input_effective_controller_port_device(unsigned port)\n'
        '{\n'
        '   return input_resolve_compatible_controller(requested_input_type[port],\n'
        '         compatibility_controller_mask[port]);\n'
        '}',
        'static unsigned input_effective_controller_port_device(unsigned port)\n'
        '{\n'
        '   if (port < MAX_CONTROLLERS && !bm_respect_compat_db[port])\n'
        '      return requested_input_type[port];\n'
        '   return input_resolve_compatible_controller(requested_input_type[port],\n'
        '         compatibility_controller_mask[port]);\n'
        '}',
        'input.c honor per-port manual override',
    )
    replace_once(
        input_c,
        '   if (FIO && input_type[in_port] != effective_device)\n'
        '      input_apply_controller_port_device(in_port, effective_device, true);\n'
        '   else\n'
        '      input_type[in_port] = effective_device;\n'
        '}',
        '   if (FIO && input_type[in_port] != effective_device)\n'
        '      input_apply_controller_port_device(in_port, effective_device, true);\n'
        '   else\n'
        '      input_type[in_port] = effective_device;\n'
        '}\n'
        '\n'
        'void beetle_metal_input_set_compat_override(unsigned port, int respect_db)\n'
        '{\n'
        '   if (port >= MAX_CONTROLLERS)\n'
        '      return;\n'
        '   bm_respect_compat_db[port] = respect_db ? 1 : 0;\n'
        '}\n'
        '\n'
        'void beetle_metal_input_get_port_state(\n'
        '   unsigned port, uint32_t *out_requested, uint32_t *out_effective,\n'
        '   uint32_t *out_compat_mask, uint8_t *out_respect_db)\n'
        '{\n'
        '   if (port >= MAX_CONTROLLERS)\n'
        '      return;\n'
        '   if (out_requested)   *out_requested   = requested_input_type[port];\n'
        '   if (out_effective)   *out_effective   = input_type[port];\n'
        '   if (out_compat_mask) *out_compat_mask = compatibility_controller_mask[port];\n'
        '   if (out_respect_db)  *out_respect_db  = bm_respect_compat_db[port];\n'
        '}',
        'input.c expose compat override & port state query',
    )

    # 5e. TEMP PROBE Seg51 (remove after next physical iPhone capture):
    #     Lightrec & CPU/event sub-phase attribution + named worker threads.
    #     Zero behavior change, zero Lot 30 patch modification.
    lr_core_c = src_dir / 'deps' / 'lightrec' / 'lightrec.c'
    replace_once(
        lr_core_c,
        '#include <string.h>',
        '#include <stdint.h>\n#include <string.h>\n#include <time.h>\n\n'
        '/* TEMP PROBE Seg51 - remove after next capture */\n'
        'uint32_t bm_lr_install_cnt = 0;\n'
        'uint64_t bm_lr_worker_compile_ns = 0;\n'
        'static uint64_t bm_lr_code_inv_ns = 0;\n'
        'static uint32_t bm_lr_code_inv_cnt = 0;\n'
        'static uint64_t bm_lr_code_inv_bytes = 0;\n'
        'static uint64_t bm_lr_first_pass_ns = 0;\n'
        'static uint32_t bm_lr_first_pass_cnt = 0;\n'
        'static uint32_t bm_lr_precompile_cnt = 0;\n'
        'static uint32_t bm_lr_emit_cnt = 0;\n'
        'static uint64_t bm_lr_emit_bytes = 0;\n'
        'static uint32_t bm_lr_rw_cnt = 0;\n'
        'static uint32_t bm_lr_rw_tag_cnt = 0;\n'
        'static uint32_t bm_lr_spgp_slow_cnt = 0;\n'
        'static uint32_t bm_lr_inv_all_cnt = 0;\n'
        'static inline uint64_t bm_lr_now_ns(void)\n'
        '{\n'
        '#ifdef __APPLE__\n'
        '   return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);\n'
        '#else\n'
        '   return 0;\n'
        '#endif\n'
        '}\n'
        'void beetle_metal_lightrec_take_probe(\n'
        '   uint64_t *out_code_inv_ns, uint32_t *out_code_inv_cnt, uint64_t *out_code_inv_bytes,\n'
        '   uint64_t *out_first_pass_ns, uint32_t *out_first_pass_cnt,\n'
        '   uint32_t *out_precompile_cnt, uint32_t *out_emit_cnt, uint64_t *out_emit_bytes,\n'
        '   uint64_t *out_worker_compile_ns, uint32_t *out_install_cnt,\n'
        '   uint32_t *out_rw_cnt, uint32_t *out_rw_tag_cnt,\n'
        '   uint32_t *out_spgp_slow_cnt, uint32_t *out_inv_all_cnt)\n'
        '{\n'
        '   if (out_code_inv_ns)       *out_code_inv_ns = bm_lr_code_inv_ns;\n'
        '   if (out_code_inv_cnt)      *out_code_inv_cnt = bm_lr_code_inv_cnt;\n'
        '   if (out_code_inv_bytes)    *out_code_inv_bytes = bm_lr_code_inv_bytes;\n'
        '   if (out_first_pass_ns)     *out_first_pass_ns = bm_lr_first_pass_ns;\n'
        '   if (out_first_pass_cnt)    *out_first_pass_cnt = bm_lr_first_pass_cnt;\n'
        '   if (out_precompile_cnt)    *out_precompile_cnt = bm_lr_precompile_cnt;\n'
        '   if (out_emit_cnt)          *out_emit_cnt = __atomic_exchange_n(&bm_lr_emit_cnt, 0u, __ATOMIC_RELAXED);\n'
        '   if (out_emit_bytes)        *out_emit_bytes = __atomic_exchange_n(&bm_lr_emit_bytes, 0ull, __ATOMIC_RELAXED);\n'
        '   if (out_worker_compile_ns) *out_worker_compile_ns = __atomic_exchange_n(&bm_lr_worker_compile_ns, 0ull, __ATOMIC_RELAXED);\n'
        '   if (out_install_cnt)       *out_install_cnt = __atomic_exchange_n(&bm_lr_install_cnt, 0u, __ATOMIC_RELAXED);\n'
        '   if (out_rw_cnt)            *out_rw_cnt = bm_lr_rw_cnt;\n'
        '   if (out_rw_tag_cnt)        *out_rw_tag_cnt = bm_lr_rw_tag_cnt;\n'
        '   if (out_spgp_slow_cnt)     *out_spgp_slow_cnt = bm_lr_spgp_slow_cnt;\n'
        '   if (out_inv_all_cnt)       *out_inv_all_cnt = bm_lr_inv_all_cnt;\n'
        '   bm_lr_code_inv_ns = 0;\n'
        '   bm_lr_code_inv_cnt = 0;\n'
        '   bm_lr_code_inv_bytes = 0;\n'
        '   bm_lr_first_pass_ns = 0;\n'
        '   bm_lr_first_pass_cnt = 0;\n'
        '   bm_lr_precompile_cnt = 0;\n'
        '   bm_lr_rw_cnt = 0;\n'
        '   bm_lr_rw_tag_cnt = 0;\n'
        '   bm_lr_spgp_slow_cnt = 0;\n'
        '   bm_lr_inv_all_cnt = 0;\n'
        '}',
        'TEMP PROBE Seg51 lightrec.c decl & export',
    )
    replace_once(
        lr_core_c,
        'u32 lightrec_rw(struct lightrec_state *state, union code op, u32 base,\n'
        '\t\tu32 data, u32 *flags, struct block *block, u16 offset)\n'
        '{\n'
        '\tconst struct lightrec_mem_map *map;\n'
        '\tconst struct lightrec_mem_map_ops *ops;\n'
        '\tu32 opcode = op.opcode;\n'
        '\tbool was_tagged = true;\n'
        '\tu16 old_flags;\n'
        '\tu32 addr;\n'
        '\tvoid *host;\n'
        '\n'
        '\taddr = kunseg(base + (s16) op.i.imm);',
        'u32 lightrec_rw(struct lightrec_state *state, union code op, u32 base,\n'
        '\t\tu32 data, u32 *flags, struct block *block, u16 offset)\n'
        '{\n'
        '\tconst struct lightrec_mem_map *map;\n'
        '\tconst struct lightrec_mem_map_ops *ops;\n'
        '\tu32 opcode = op.opcode;\n'
        '\tbool was_tagged = true;\n'
        '\tu16 old_flags;\n'
        '\tu32 addr;\n'
        '\tvoid *host;\n'
        '\n'
        '\tbm_lr_rw_cnt++;\n'
        '\taddr = kunseg(base + (s16) op.i.imm);',
        'TEMP PROBE Seg51 lightrec.c rw_cnt',
    )
    replace_once(
        lr_core_c,
        '\tif (!was_tagged) {\n'
        '\t\told_flags = block_set_flags(block, BLOCK_SHOULD_RECOMPILE);',
        '\tif (!was_tagged) {\n'
        '\t\tbm_lr_rw_tag_cnt++;\n'
        '\t\told_flags = block_set_flags(block, BLOCK_SHOULD_RECOMPILE);',
        'TEMP PROBE Seg51 lightrec.c rw_tag_cnt',
    )
    replace_once(
        lr_core_c,
        '\tif (lo <= hi)\n'
        '\t\tlightrec_invalidate_blocks_in_range(state->block_cache, lo,\n'
        '\t\t\t\t\t\t    hi - lo + 8);',
        '\tif (lo <= hi) {\n'
        '\t\tuint64_t bm_ci_t0 = bm_lr_now_ns();\n'
        '\t\tlightrec_invalidate_blocks_in_range(state->block_cache, lo,\n'
        '\t\t\t\t\t\t    hi - lo + 8);\n'
        '\t\tbm_lr_code_inv_ns += (bm_lr_now_ns() - bm_ci_t0);\n'
        '\t\tbm_lr_code_inv_cnt++;\n'
        '\t\tbm_lr_code_inv_bytes += (uint64_t)(hi - lo + 8);\n'
        '\t}',
        'TEMP PROBE Seg51 lightrec.c code_inv',
    )
    replace_once(
        lr_core_c,
        '\t\tif (ENABLE_THREADED_COMPILER && (likely(!should_recompile) || !block->function))\n'
        '\t\t\tfunc = lightrec_recompiler_run_first_pass(state, block, &pc);\n'
        '\t\telse\n'
        '\t\t\tfunc = block->function;',
        '\t\tif (ENABLE_THREADED_COMPILER && (likely(!should_recompile) || !block->function)) {\n'
        '\t\t\tuint64_t bm_fp_t0 = bm_lr_now_ns();\n'
        '\t\t\tfunc = lightrec_recompiler_run_first_pass(state, block, &pc);\n'
        '\t\t\tbm_lr_first_pass_ns += (bm_lr_now_ns() - bm_fp_t0);\n'
        '\t\t\tbm_lr_first_pass_cnt++;\n'
        '\t\t} else {\n'
        '\t\t\tfunc = block->function;\n'
        '\t\t}',
        'TEMP PROBE Seg51 lightrec.c first_pass',
    )
    replace_once(
        lr_core_c,
        '\t*size = (unsigned int) new_code_size;',
        '\t__atomic_fetch_add(&bm_lr_emit_cnt, 1u, __ATOMIC_RELAXED);\n'
        '\t__atomic_fetch_add(&bm_lr_emit_bytes, (uint64_t)new_code_size, __ATOMIC_RELAXED);\n'
        '\t*size = (unsigned int) new_code_size;',
        'TEMP PROBE Seg51 lightrec.c emit_cnt',
    )
    replace_once(
        lr_core_c,
        '\tlightrec_mark_block_pages(state, block);\n'
        '\n'
        '\tpr_debug("Blocks created: %u\\n", ++state->nb_precompile);',
        '\tlightrec_mark_block_pages(state, block);\n'
        '\tbm_lr_precompile_cnt++;\n'
        '\n'
        '\tpr_debug("Blocks created: %u\\n", ++state->nb_precompile);',
        'TEMP PROBE Seg51 lightrec.c precompile_cnt',
    )
    replace_once(
        lr_core_c,
        '\t\t\tlightrec_handle_spgp_slow(state);\n'
        '\n'
        '\t\t\tstate->exit_flags &= ~LIGHTREC_EXIT_SPGP_SLOW;',
        '\t\t\tbm_lr_spgp_slow_cnt++;\n'
        '\t\t\tlightrec_handle_spgp_slow(state);\n'
        '\n'
        '\t\t\tstate->exit_flags &= ~LIGHTREC_EXIT_SPGP_SLOW;',
        'TEMP PROBE Seg51 lightrec.c spgp_slow_cnt',
    )
    replace_once(
        lr_core_c,
        'void lightrec_invalidate_all(struct lightrec_state *state)\n'
        '{\n'
        '\tmemset(state->code_lut, 0, lut_elm_size(state) * CODE_LUT_SIZE);\n'
        '}',
        'void lightrec_invalidate_all(struct lightrec_state *state)\n'
        '{\n'
        '\tbm_lr_inv_all_cnt++;\n'
        '\tmemset(state->code_lut, 0, lut_elm_size(state) * CODE_LUT_SIZE);\n'
        '}',
        'TEMP PROBE Seg51 lightrec.c inv_all_cnt',
    )

    lr_rec_c = src_dir / 'deps' / 'lightrec' / 'recompiler.c'
    replace_once(
        lr_rec_c,
        '#include <string.h>\n',
        '#include <stdint.h>\n#include <string.h>\n'
        '/* TEMP PROBE Seg51 - remove after next capture */\n'
        '#ifdef __APPLE__\n'
        '#include <pthread.h>\n'
        '#include <time.h>\n'
        '#endif\n'
        'extern uint32_t bm_lr_install_cnt;\n'
        'extern uint64_t bm_lr_worker_compile_ns;\n',
        'TEMP PROBE Seg51 recompiler.c top includes & externs',
    )
    replace_once(
        lr_rec_c,
        'void lightrec_recompiler_install(struct recompiler *rec)\n'
        '{\n'
        '\tstruct lightrec_compiled *c, *next, *list = NULL;\n'
        '\n'
        '\t/* Called on every LUT miss: a plain load first, the locked exchange\n'
        '\t * only when a worker has actually published something. */\n'
        '\tif (!retro_atomic_load_acquire_ptr(&rec->results))\n'
        '\t\treturn;\n'
        '\n'
        '\tc = (struct lightrec_compiled *)retro_atomic_exchange_ptr(&rec->results, NULL);\n'
        '\tif (!c)\n'
        '\t\treturn;',
        'void lightrec_recompiler_install(struct recompiler *rec)\n'
        '{\n'
        '\tstruct lightrec_compiled *c, *next, *list = NULL;\n'
        '\n'
        '\t/* Called on every LUT miss: a plain load first, the locked exchange\n'
        '\t * only when a worker has actually published something. */\n'
        '\tif (!retro_atomic_load_acquire_ptr(&rec->results))\n'
        '\t\treturn;\n'
        '\n'
        '\tc = (struct lightrec_compiled *)retro_atomic_exchange_ptr(&rec->results, NULL);\n'
        '\tif (!c)\n'
        '\t\treturn;\n'
        '\t__atomic_fetch_add(&bm_lr_install_cnt, 1u, __ATOMIC_RELAXED);',
        'TEMP PROBE Seg51 recompiler.c install_cnt',
    )
    replace_once(
        lr_rec_c,
        'static void lightrec_recompiler_thd(void *d)\n'
        '{\n'
        '\tstruct recompiler_thd *thd = d;\n'
        '\tstruct recompiler *rec = container_of(thd, struct recompiler, thds[thd->tid]);\n'
        '\tstruct lightrec_compiled *c;\n'
        '\tstruct rec_slot *slot;\n'
        '\tstruct block *block;\n'
        '\tint key, ret;\n'
        '\n'
        '\tfor (;;) {',
        'static void lightrec_recompiler_thd(void *d)\n'
        '{\n'
        '\tstruct recompiler_thd *thd = d;\n'
        '\tstruct recompiler *rec = container_of(thd, struct recompiler, thds[thd->tid]);\n'
        '\tstruct lightrec_compiled *c;\n'
        '\tstruct rec_slot *slot;\n'
        '\tstruct block *block;\n'
        '\tint key, ret;\n'
        '\n'
        '#ifdef __APPLE__\n'
        '\tpthread_setname_np("BM.LrRec");\n'
        '#endif\n'
        '\tfor (;;) {',
        'TEMP PROBE Seg51 recompiler.c worker thread name',
    )
    replace_once(
        lr_rec_c,
        '\t\tif (likely(!block_has_flag(block, BLOCK_IS_DEAD))) {\n'
        '\t\t\tret = lightrec_compile_block_code(thd->cstate, block, &c);',
        '\t\tif (likely(!block_has_flag(block, BLOCK_IS_DEAD))) {\n'
        '#ifdef __APPLE__\n'
        '\t\t\tuint64_t bm_wc_t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);\n'
        '#endif\n'
        '\t\t\tret = lightrec_compile_block_code(thd->cstate, block, &c);\n'
        '#ifdef __APPLE__\n'
        '\t\t\t__atomic_fetch_add(&bm_lr_worker_compile_ns,\n'
        '\t\t\t\t\t   (uint64_t)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - bm_wc_t0),\n'
        '\t\t\t\t\t   __ATOMIC_RELAXED);\n'
        '#endif',
        'TEMP PROBE Seg51 recompiler.c worker compile ns',
    )

    replace_once(
        cpu_c,
        'static uint32_t bm_cpu_interp_fallbacks = 0;',
        'static uint32_t bm_cpu_interp_fallbacks = 0;\n'
        '/* TEMP PROBE Seg51 - remove after next capture */\n'
        'static uint64_t bm_cpu_lr_exec_ns = 0;\n'
        'static uint64_t bm_cpu_lr_ev_ns = 0;\n'
        'static uint32_t bm_cpu_lr_exec_calls = 0;\n'
        'static uint32_t bm_cpu_lr_dma_inv_cnt = 0;\n'
        'static uint64_t bm_cpu_lr_dma_inv_bytes = 0;',
        'TEMP PROBE Seg51 cpu.c lr probe decl',
    )
    replace_once(
        cpu_c,
        '   bm_cpu_interp_fallbacks = 0;\n#endif\n\n   return self;',
        '   bm_cpu_interp_fallbacks = 0;\n'
        '   bm_cpu_lr_exec_ns = 0;\n'
        '   bm_cpu_lr_ev_ns = 0;\n'
        '   bm_cpu_lr_exec_calls = 0;\n'
        '   bm_cpu_lr_dma_inv_cnt = 0;\n'
        '   bm_cpu_lr_dma_inv_bytes = 0;\n#endif\n\n   return self;',
        'TEMP PROBE Seg51 cpu.c reset lr probe',
    )
    replace_once(
        cpu_c,
        '         if (next_interpreter > 0 || psx_dynarec == DYNAREC_RUN_INTERPRETER)\n'
        '            PC = lightrec_run_interpreter(lightrec_state, PC, next_event_ts);\n'
        '         else if (psx_dynarec == DYNAREC_EXECUTE)\n'
        '            PC = lightrec_execute(lightrec_state, PC, next_event_ts);',
        '         {\n'
        '            uint64_t bm_q0 = bm_cpu_now_ns();\n'
        '            if (next_interpreter > 0 || psx_dynarec == DYNAREC_RUN_INTERPRETER)\n'
        '               PC = lightrec_run_interpreter(lightrec_state, PC, next_event_ts);\n'
        '            else if (psx_dynarec == DYNAREC_EXECUTE)\n'
        '               PC = lightrec_execute(lightrec_state, PC, next_event_ts);\n'
        '            bm_cpu_lr_exec_ns += (bm_cpu_now_ns() - bm_q0);\n'
        '            bm_cpu_lr_exec_calls++;\n'
        '         }',
        'TEMP PROBE Seg51 cpu.c time lightrec_execute',
    )
    replace_once(
        cpu_c,
        '   } while (MDFN_LIKELY(PSX_EventHandler(timestamp)));',
        '   } while (MDFN_LIKELY(({ uint64_t bm_ev0 = bm_cpu_now_ns(); bool bm_ev_r = PSX_EventHandler(timestamp); bm_cpu_lr_ev_ns += (bm_cpu_now_ns() - bm_ev0); bm_ev_r; })));',
        'TEMP PROBE Seg51 cpu.c time PSX_EventHandler',
    )
    replace_once(
        cpu_c,
        'void CPU_LightrecClear_method(PS_CPU *self, uint32_t addr, uint32_t size)\n'
        '{\n'
        '   (void)self;\n'
        '   if (lightrec_state)  /* size * 4: uses DMA units */\n'
        '      lightrec_invalidate(lightrec_state, addr, size * 4);\n'
        '}',
        'void CPU_LightrecClear_method(PS_CPU *self, uint32_t addr, uint32_t size)\n'
        '{\n'
        '   (void)self;\n'
        '   if (lightrec_state)  /* size * 4: uses DMA units */\n'
        '   {\n'
        '      bm_cpu_lr_dma_inv_cnt++;\n'
        '      bm_cpu_lr_dma_inv_bytes += (uint64_t)size * 4u;\n'
        '      lightrec_invalidate(lightrec_state, addr, size * 4);\n'
        '   }\n'
        '}',
        'TEMP PROBE Seg51 cpu.c dma_inv stats',
    )
    replace_once(
        cpu_c,
        '   bm_cpu_interp_fallbacks = 0;\n}',
        '   bm_cpu_interp_fallbacks = 0;\n}\n'
        '\n'
        'void beetle_metal_cpu_take_lr_probe(\n'
        '   uint64_t *out_exec_ns, uint64_t *out_ev_ns, uint32_t *out_exec_calls,\n'
        '   uint32_t *out_dma_inv_cnt, uint64_t *out_dma_inv_bytes,\n'
        '   uint32_t *out_pgxp_modes, uint32_t *out_inv_mode)\n'
        '{\n'
        '   if (out_exec_ns)       *out_exec_ns = bm_cpu_lr_exec_ns;\n'
        '   if (out_ev_ns)         *out_ev_ns = bm_cpu_lr_ev_ns;\n'
        '   if (out_exec_calls)    *out_exec_calls = bm_cpu_lr_exec_calls;\n'
        '   if (out_dma_inv_cnt)   *out_dma_inv_cnt = bm_cpu_lr_dma_inv_cnt;\n'
        '   if (out_dma_inv_bytes) *out_dma_inv_bytes = bm_cpu_lr_dma_inv_bytes;\n'
        '   if (out_pgxp_modes)    *out_pgxp_modes = (uint32_t)PGXP_GetModes();\n'
        '#ifdef HAVE_LIGHTREC\n'
        '   if (out_inv_mode)      *out_inv_mode = psx_dynarec_invalidate ? 1u : 0u;\n'
        '#else\n'
        '   if (out_inv_mode)      *out_inv_mode = 0u;\n'
        '#endif\n'
        '   bm_cpu_lr_exec_ns = 0;\n'
        '   bm_cpu_lr_ev_ns = 0;\n'
        '   bm_cpu_lr_exec_calls = 0;\n'
        '   bm_cpu_lr_dma_inv_cnt = 0;\n'
        '   bm_cpu_lr_dma_inv_bytes = 0;\n'
        '}',
        'TEMP PROBE Seg51 cpu.c export beetle_metal_cpu_take_lr_probe',
    )

    # 6. libretro.c: accept hardware_metal & RHI_METAL without Vulkan/OpenGL
    lr_c = src_dir / 'libretro.c'
    replace_once(
        lr_c,
        '#if defined(HAVE_OPENGL) || defined(HAVE_OPENGLES) || defined(HAVE_VULKAN)\n      var.key = BEETLE_OPT(renderer);\n      if (environ_cb(RETRO_ENVIRONMENT_GET_VARIABLE, &var) && var.value)\n      {\n         if (!strcmp(var.value, "hardware") || !strcmp(var.value, "hardware_gl") || !strcmp(var.value, "hardware_vk"))',
        '#if defined(HAVE_OPENGL) || defined(HAVE_OPENGLES) || defined(HAVE_VULKAN) || defined(HAVE_METAL)\n      var.key = BEETLE_OPT(renderer);\n      if (environ_cb(RETRO_ENVIRONMENT_GET_VARIABLE, &var) && var.value)\n      {\n         if (!strcmp(var.value, "hardware") || !strcmp(var.value, "hardware_gl") || !strcmp(var.value, "hardware_vk") || !strcmp(var.value, "hardware_metal"))',
        'libretro.c hardware_metal check',
    )
    replace_once(
        lr_c,
        '         case RHI_OPENGL:\n         case RHI_VULKAN:\n            psx_gpu_upscale_shift = 0;\n            break;',
        '         case RHI_OPENGL:\n         case RHI_VULKAN:\n         case RHI_METAL:\n            psx_gpu_upscale_shift = 0;\n            break;',
        'libretro.c RHI_METAL upscale shift',
    )
    replace_once(
        lr_c,
        '      case RHI_VULKAN:\n      {\n         struct retro_core_option_display option_display;',
        '      case RHI_METAL:\n         break;\n      case RHI_VULKAN:\n      {\n         struct retro_core_option_display option_display;',
        'libretro.c RHI_METAL option display',
    )
    replace_once(
        lr_c,
        '   else\n'
        '   {\n'
        '      struct retro_message msg = { str, 180 };\n'
        '      environ_cb(RETRO_ENVIRONMENT_SET_MESSAGE, &msg);\n'
        '   }\n'
        '}',
        '   else\n'
        '   {\n'
        '      struct retro_message msg = { str, 180 };\n'
        '      environ_cb(RETRO_ENVIRONMENT_SET_MESSAGE, &msg);\n'
        '   }\n'
        '}\n'
        '\n'
        'int beetle_metal_get_disc_info(\n'
        '   char *serial_buf, size_t serial_cap,\n'
        '   char *title_buf, size_t title_cap,\n'
        '   uint32_t *out_compat_flags)\n'
        '{\n'
        '   const char *title = compatibility_game ? beetle_game_database_title(compatibility_game) : "";\n'
        '   if (serial_buf && serial_cap > 0)\n'
        '      strlcpy(serial_buf, compatibility_disc_serial, serial_cap);\n'
        '   if (title_buf && title_cap > 0)\n'
        '      strlcpy(title_buf, title ? title : "", title_cap);\n'
        '   if (out_compat_flags)\n'
        '      *out_compat_flags = compatibility_game ? compatibility_game->settings : 0u;\n'
        '   return compatibility_disc_serial[0] ? 1 : 0;\n'
        '}',
        'libretro.c expose beetle_metal_get_disc_info',
    )

    # 5. Makefile.common: enable rhi_tt.c HD textures when HAVE_METAL=1 (without OpenGL/Vulkan!)
    mk_common = src_dir / 'Makefile.common'
    replace_once(
        mk_common,
        'ifneq (,$(filter 1,$(HAVE_OPENGL) $(HAVE_VULKAN)))',
        'ifneq (,$(filter 1,$(HAVE_OPENGL) $(HAVE_VULKAN) $(HAVE_METAL)))',
        'Makefile.common enable rhi_tt for HAVE_METAL',
    )

    # 6. Makefile: support HAVE_METAL=1 (sets SET_HAVE_HW=1, defines -DHAVE_METAL, ZERO Vulkan/OpenGL)
    #    and add beetle-metal-archive target that compiles every Beetle/Lightrec/rhi_tt object with
    #    full libretro-common support into libbeetle_core.a without linking a libretro dylib.
    mk = src_dir / 'Makefile'
    replace_once(
        mk,
        'ifeq ($(HAVE_OPENGL), 1)\n   SET_HAVE_HW = 1\nendif',
        'ifeq ($(HAVE_OPENGL), 1)\n   SET_HAVE_HW = 1\nendif\n'
        'ifeq ($(HAVE_METAL), 1)\n   SET_HAVE_HW = 1\n   FLAGS += -DHAVE_METAL\nendif',
        'Makefile HAVE_METAL support',
    )
    replace_once(
        mk,
        '.PHONY: clean',
        'libbeetle_core.a: $(OBJECTS)\n'
        '\t$(AR) rcs $@ $(OBJECTS)\n\n'
        '.PHONY: clean',
        'Makefile libbeetle_core.a target',
    )

    print('[beetle-metal] Wired native Metal 3.0 backend into Beetle PSX source tree (zero Vulkan/MoltenVK/OpenGL).')


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument('output_dir', type=Path)
    parser.add_argument('--cache-dir', type=Path, default=ROOT / 'build' / 'beetle-metal-cache')
    args = parser.parse_args()

    spec = json.loads(SOURCE_JSON.read_text(encoding='utf-8'))
    out = args.output_dir.resolve()
    ensure_repo(spec, args.cache_dir, out)
    apply_lot30_patch(spec, out)
    wire_native_metal(out)
    print(f'[beetle-metal] Prepared source tree ready at {out}')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
