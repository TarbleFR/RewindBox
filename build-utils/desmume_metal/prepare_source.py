#!/usr/bin/env python3
"""Downloads, verifies, and prepares DeSmuME (95b4d798 + AArch64 JIT) for RewindBox's Native Metal 4 Core.

Responsibilities:
  1. Clone/fetch pinned libretro/desmume at 95b4d798731caa809125b6c3c11d17cc332ff6ef
     (with local git cache reuse).
  2. Clone/fetch pinned TASEmulators/desmume at b549f71b83287f265b6d74b9e77ef5d98a617190,
     copy the 3 AArch64 JIT sources (arm_jit_arm.cpp, emit_core.cpp, arm64_emit.cpp),
     and verify their exact SHA-256 digests.
  3. SHA-256-verify and apply RewindBox's validated AArch64 JIT/perf patch
     (native/desmume/arm64-jit-abi.patch).
  4. Copy RewindBoxLibretroJit.h into desmume/src/frontend/libretro/rewindbox/RewindBoxLibretroJit.h.
  5. Copy RewindBox's native Metal 4 backend (native/desmume_metal/*) and MIT ABI header into src/desmume_metal/.
  6. Exclude frontend/libretro/libretro.cpp from Makefile.common and add static-archive rule libdesmume_core.a
     plus EXTRA_FLAGS to Makefile.libretro (zero OpenGL, zero Vulkan, zero Libretro runtime).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import shutil
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SOURCE_JSON = ROOT / 'build-utils' / 'desmume_metal' / 'source.json'
NATIVE_DIR = ROOT / 'native' / 'desmume_metal'
ABI_HEADER_SRC = ROOT / 'packages' / 'desmume_metal_internal_bridge' / 'ios' / 'Classes' / 'DesmumeMetalCoreABI.h'


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open('rb') as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def run(cmd: list[str], cwd: Path | None = None) -> None:
    print(f'[desmume-metal] $ {" ".join(cmd)}')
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


def ensure_mirror(url: str, mirror: Path) -> None:
    mirror.parent.mkdir(parents=True, exist_ok=True)
    if not mirror.is_dir():
        run(['git', 'clone', '--bare', url, str(mirror)])
    else:
        run(['git', 'fetch', 'origin', '+refs/heads/*:refs/heads/*', '--prune'], cwd=mirror)


def prepare_sources(spec: dict, cache_dir: Path, out_dir: Path) -> None:
    cache_dir.mkdir(parents=True, exist_ok=True)
    main_mirror = cache_dir / 'libretro-desmume.git'
    jit_mirror = cache_dir / 'tasemulators-desmume.git'

    ensure_mirror(spec['repository'] + '.git', main_mirror)
    ensure_mirror(spec['jit_import']['repository'] + '.git', jit_mirror)

    if out_dir.exists():
        shutil.rmtree(out_dir)
    out_dir.parent.mkdir(parents=True, exist_ok=True)
    run(['git', 'clone', '--shared', str(main_mirror), str(out_dir)])
    run(['git', 'checkout', '--detach', spec['revision']], cwd=out_dir)

    # Import and verify the 3 AArch64 JIT files from TASEmulators/desmume
    jit_rev = spec['jit_import']['revision']
    for rel_path, expected_sha in spec['jit_import']['files'].items():
        dst = out_dir / rel_path
        dst.parent.mkdir(parents=True, exist_ok=True)
        blob = subprocess.check_output(['git', 'show', f'{jit_rev}:{rel_path}'], cwd=str(jit_mirror))
        actual_sha = hashlib.sha256(blob).hexdigest()
        if actual_sha != expected_sha:
            raise SystemExit(f'JIT file SHA-256 mismatch for {rel_path}: got {actual_sha}, expected {expected_sha}')
        dst.write_bytes(blob)
    print(f'[desmume-metal] Verified {len(spec["jit_import"]["files"])} AArch64 JIT files from TASEmulators/desmume.')

    # Verify and apply native/desmume/arm64-jit-abi.patch
    patch_path = ROOT / spec['jit_patch']
    if not patch_path.is_file():
        raise SystemExit(f'Missing AArch64 JIT patch: {patch_path}')
    actual_patch = sha256_file(patch_path)
    expected_patch = spec['jit_patch_sha256']
    if actual_patch != expected_patch:
        raise SystemExit(f'JIT patch SHA-256 mismatch: got {actual_patch}, expected {expected_patch}')
    run(['git', 'apply', '--check', str(patch_path)], cwd=out_dir)
    run(['git', 'apply', str(patch_path)], cwd=out_dir)
    print(f'[desmume-metal] Applied verified arm64-jit-abi.patch ({actual_patch[:12]}).')

    # Copy RewindBoxLibretroJit.h (referenced by patched headers)
    jit_hdr = ROOT / spec['abi_header']
    dst_hdr = out_dir / 'desmume' / 'src' / 'frontend' / 'libretro' / 'rewindbox' / 'RewindBoxLibretroJit.h'
    dst_hdr.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(jit_hdr, dst_hdr)

    # Apply DesmumeMetal-only patches (leaves Libretro backup & arm64-jit-abi.patch untouched)
    for patch_name in (
        'gpu_bgr888_neon.patch',
        'gpu_direct_2d3d.patch',
        'gpu_vram_capture_neon.patch',
        'gpu_dispcap_flush16.patch',
        'gpu_direct_capture_vram.patch',
        'gpu_lazy_custom_ram.patch',
        'mic_physical_callback.patch',
        'gpu_direct_capture_blend.patch',
        'cheat_jit_invalidate.patch',
    ):
        metal_patch = NATIVE_DIR / 'patches' / patch_name
        if metal_patch.is_file():
            run(['git', 'apply', '--check', str(metal_patch)], cwd=out_dir)
            run(['git', 'apply', str(metal_patch)], cwd=out_dir)
            print(f'[desmume-metal] Applied {metal_patch.name} ({sha256_file(metal_patch)[:12]}).')


def wire_native_metal(src_dir: Path) -> None:
    # 1. Copy native/desmume_metal tree + MIT DesmumeMetalCoreABI.h into src_dir/desmume_metal/
    dm_dst = src_dir / 'desmume_metal'
    if dm_dst.exists():
        shutil.rmtree(dm_dst)
    shutil.copytree(NATIVE_DIR, dm_dst)
    shutil.copy2(ABI_HEADER_SRC, dm_dst / 'DesmumeMetalCoreABI.h')

    # 2. Exclude frontend/libretro/libretro.cpp from Makefile.common (zero Libretro runtime entrypoint!)
    mk_common = src_dir / 'desmume' / 'src' / 'frontend' / 'libretro' / 'Makefile.common'
    replace_once(
        mk_common,
        '\t$(CORE_DIR)/frontend/libretro/libretro.cpp \\\n',
        '',
        'exclude libretro.cpp from Makefile.common',
    )

    # 3. Add EXTRA_FLAGS and libdesmume_core.a static-library rule to Makefile.libretro
    mk_libretro = src_dir / 'desmume' / 'src' / 'frontend' / 'libretro' / 'Makefile.libretro'
    replace_once(
        mk_libretro,
        'CXXFLAGS    += $(fpic) $(COMMON_DEFINES)\nCFLAGS      += $(fpic) $(COMMON_DEFINES)',
        'CXXFLAGS    += $(fpic) $(COMMON_DEFINES) $(EXTRA_FLAGS)\nCFLAGS      += $(fpic) $(COMMON_DEFINES) $(EXTRA_FLAGS)',
        'add EXTRA_FLAGS to Makefile.libretro',
    )
    replace_once(
        mk_libretro,
        'all: $(TARGET)\n',
        'all: $(TARGET)\n\nlibdesmume_core.a: $(OBJECTS)\n\t$(AR) rcs $@ $(OBJECTS)\n\n',
        'add libdesmume_core.a target to Makefile.libretro',
    )


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument('out_dir', type=Path)
    parser.add_argument('--cache-dir', type=Path, default=ROOT / 'build' / 'desmume-metal-cache')
    args = parser.parse_args()

    spec = json.loads(SOURCE_JSON.read_text(encoding='utf-8'))
    prepare_sources(spec, args.cache_dir, args.out_dir)
    wire_native_metal(args.out_dir)
    print(f'[desmume-metal] Source tree ready at {args.out_dir}')


if __name__ == '__main__':
    main()
