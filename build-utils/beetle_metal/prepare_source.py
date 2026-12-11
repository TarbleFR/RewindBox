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
    #    (zero change to Lot 30 patch SHA-256; distinguishes actual executed Lightrec
    #    blocks vs interpreter warmup / runtime fault fallback).
    cpu_c = src_dir / 'mednafen' / 'psx' / 'cpu.c'
    replace_once(
        cpu_c,
        'static bool lightrec_failed;',
        'static bool lightrec_failed;\n'
        'static volatile int beetle_metal_last_run_lightrec = 0;',
        'cpu.c beetle_metal_last_run_lightrec decl',
    )
    replace_once(
        cpu_c,
        '   lightrec_failed = false;\n#endif\n\n   return self;',
        '   lightrec_failed = false;\n'
        '   beetle_metal_last_run_lightrec = 0;\n#endif\n\n   return self;',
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
        '      int32_t timestamp = lightrec_plugin_execute(self, timestamp_in);\n'
        '\n'
        '      if (psx_dynarec != DYNAREC_DISABLED)\n'
        '      {\n'
        '         beetle_metal_last_run_lightrec = (psx_dynarec == DYNAREC_EXECUTE && !lightrec_failed) ? 1 : 0;\n'
        '         return timestamp;\n'
        '      }\n'
        '\n'
        '      /* lightrec gave up during the frame: the interpreter ends it */\n'
        '      beetle_metal_last_run_lightrec = 0;\n'
        '      timestamp_in = timestamp;\n'
        '   }\n'
        '   else\n'
        '   {\n'
        '      beetle_metal_last_run_lightrec = 0;\n'
        '   }\n'
        '#endif\n'
        '   return CPU_RunReal(self, timestamp_in);',
        'cpu.c track actual Lightrec execution in CPU_Run',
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
        '}',
        'cpu.c expose beetle_metal_cpu_is_lightrec_executing',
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
