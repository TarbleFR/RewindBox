#!/usr/bin/env python3
"""Prepares the pinned Mupen64Plus-Next + GLideN64 source tree with RewindBox's
ARM64 W^X 32 MiB JIT patch and standalone native Apple Metal 4 RHI.

Zero OpenGL ES, zero glsm, zero Vulkan, zero MoltenVK, zero Libretro runtime.
"""
from __future__ import annotations

import hashlib
import json
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SOURCE_JSON = ROOT / 'build-utils' / 'mupen_metal' / 'source.json'
NATIVE_DIR = ROOT / 'native' / 'mupen_metal'
ABI_HEADER = ROOT / 'packages' / 'mupen_metal_internal_bridge' / 'ios' / 'Classes' / 'MupenMetalCoreABI.h'
JIT_HEADER = ROOT / 'packages' / 'libretro_internal_bridge' / 'ios' / 'Classes' / 'RewindBoxLibretroJit.h'


def run(cmd: list[str], cwd: Path | None = None) -> None:
    print('+', ' '.join(cmd), flush=True)
    subprocess.run(cmd, cwd=str(cwd) if cwd else None, check=True)


def ensure_mirror(cache_dir: Path, repo_url: str, rev: str) -> Path:
    cache_dir.mkdir(parents=True, exist_ok=True)
    mirror = cache_dir / 'mupen64plus-libretro-nx.git'
    if not mirror.exists():
        run(['git', 'clone', '--mirror', repo_url, str(mirror)])
    has_rev = subprocess.run(
        ['git', '--git-dir', str(mirror), 'cat-file', '-e', f'{rev}^{{commit}}'],
        capture_output=True,
    ).returncode == 0
    if not has_rev:
        run(['git', '--git-dir', str(mirror), 'fetch', '--all', '--tags', '--prune'])
        run(['git', '--git-dir', str(mirror), 'fetch', 'origin', rev])
    return mirror


def verify_and_apply_patch(work_dir: Path, patch_spec: dict) -> None:
    patch_path = ROOT / patch_spec['path']
    raw = patch_path.read_bytes()
    actual = hashlib.sha256(raw).hexdigest()
    expected = patch_spec['sha256']
    if actual != expected:
        raise SystemExit(
            f"Patch digest mismatch for {patch_spec['path']}: actual={actual} expected={expected}"
        )
    run(['git', '-c', 'core.autocrlf=false', 'apply', '--whitespace=nowarn', str(patch_path)], cwd=work_dir)


def main() -> None:
    if len(sys.argv) < 2:
        raise SystemExit('Usage: prepare_source.py <work_dir> [cache_dir]')
    work_dir = Path(sys.argv[1]).resolve()
    cache_dir = Path(sys.argv[2]).resolve() if len(sys.argv) >= 3 else (ROOT / 'build' / 'mupen-metal-cache')

    meta = json.loads(SOURCE_JSON.read_text(encoding='utf-8'))
    repo_url = meta['repository']
    rev = meta['revision']

    mirror = ensure_mirror(cache_dir, repo_url, rev)

    if work_dir.exists():
        shutil.rmtree(work_dir)
    work_dir.parent.mkdir(parents=True, exist_ok=True)
    run(['git', 'clone', '--no-checkout', str(mirror), str(work_dir)])
    run(['git', '-c', 'core.autocrlf=false', 'checkout', '--force', rev], cwd=work_dir)

    for patch_spec in meta.get('patches', []):
        verify_and_apply_patch(work_dir, patch_spec)

    # Copy RewindBox JIT header expected by arm64-jit-abi.patch (-I$(ROOT_DIR)/rewindbox)
    rb_inc = work_dir / 'rewindbox'
    rb_inc.mkdir(parents=True, exist_ok=True)
    shutil.copy2(JIT_HEADER, rb_inc / 'RewindBoxLibretroJit.h')

    # Stage native Metal 4 engine sources & MIT C ABI header into work_dir/mupen_metal
    dst_metal = work_dir / 'mupen_metal'
    if dst_metal.exists():
        shutil.rmtree(dst_metal)
    shutil.copytree(NATIVE_DIR, dst_metal)
    shutil.copy2(ABI_HEADER, dst_metal / 'MupenMetalCoreABI.h')

    print(f'Prepared MupenMetalCore source tree at {work_dir} (rev {rev[:12]})')


if __name__ == '__main__':
    main()
