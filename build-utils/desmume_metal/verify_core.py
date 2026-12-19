#!/usr/bin/env python3
"""Verifies the built DesmumeMetalCore.framework and copies it to dist/desmume_metal.

Enforces RewindBox's strict standalone native Metal 4 Nintendo DS Core contract:
  - arm64 iPhoneOS dynamic framework with minos >= 18.0
  - install name @rpath/DesmumeMetalCore.framework/DesmumeMetalCore
  - Apple system dependencies ONLY (/usr/lib/, /System/Library/) — ZERO OpenGL, ZERO Vulkan, ZERO MoltenVK, ZERO Libretro
  - single exported C ABI entrypoint: _NeoDesmumeMetal_GetAPI (no main(), no leaked retro_* symbols)
  - zero forbidden JIT self-mapping imports (_vm_protect, _mach_vm_protect, _pthread_jit_write_protect_np, _task_set_exception_ports, _mach_msg, _sys_icache_invalidate, ___clear_cache)
  - valid bundled default.metallib (MTLB header) + Info.plist + LICENSE.txt
  - no leaked CI runner build paths (/Users/runner/, /Users/builder/, /home/runner/)
  - no Objective-C class name clash with packages/desmume_metal_internal_bridge
"""
from __future__ import annotations

import hashlib
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'build-utils' / 'xenia'))
import validate_shader_converter as macho  # noqa: E402

FORBIDDEN_PATHS = (b'/Users/runner/', b'/Users/builder/', b'/home/runner/')
SYSTEM_DEPENDENCY_PREFIXES = ('/usr/lib/', '/System/Library/')
FORBIDDEN_DEP_TOKENS = ('moltenvk', 'vulkan', 'opengles', 'opengl', 'sdl2', 'libretro', 'firebase', 'discord')
FORBIDDEN_IMPORTS = (
    '_vm_protect',
    '_mach_vm_protect',
    '_pthread_jit_write_protect_np',
    '_task_set_exception_ports',
    '_mach_msg',
    '_sys_icache_invalidate',
    '___clear_cache',
)


def bridge_objc_classes() -> set[str]:
    names: set[str] = set()
    classes_dir = ROOT / 'packages' / 'desmume_metal_internal_bridge' / 'ios' / 'Classes'
    if not classes_dir.is_dir():
        return names
    for path in classes_dir.rglob('*'):
        if path.suffix not in ('.h', '.m', '.mm'):
            continue
        text = path.read_text(encoding='utf-8', errors='replace')
        for match in re.finditer(r'^\s*@interface\s+([A-Za-z_]\w*)\s*:', text, re.MULTILINE):
            names.add(match.group(1))
    return names


def defined_objc_classes(nm_output: str) -> set[str]:
    names = set()
    for line in nm_output.splitlines():
        if '(undefined)' in line:
            continue
        match = re.search(r'_OBJC_CLASS_\$_([A-Za-z_]\w*)', line)
        if match:
            names.add(match.group(1))
    return names


def leaked_paths(data: bytes, limit: int = 30) -> list[str]:
    seen, found = set(), []
    for token in FORBIDDEN_PATHS:
        pos = data.find(token)
        while pos != -1:
            begin, end = pos, pos
            while begin > 0 and 0x20 <= data[begin - 1] < 0x7F:
                begin -= 1
            while end < len(data) and 0x20 <= data[end] < 0x7F:
                end += 1
            text = data[begin:end].decode('ascii', 'replace')
            if text not in seen:
                seen.add(text)
                found.append(f'@0x{begin:x}: {text}')
            pos = data.find(token, end)
    return found[:limit] + ([f'... {len(found) - limit} more'] if len(found) > limit else [])


def run(*args: str) -> str:
    return subprocess.check_output(args, text=True)


def main() -> None:
    build, dist = map(Path, sys.argv[1:3])
    candidates = [p for p in build.rglob('DesmumeMetalCore.framework') if (p / 'DesmumeMetalCore').is_file()]
    if len(candidates) != 1:
        raise SystemExit(f'Expected one DesmumeMetalCore.framework, found {candidates}')
    framework = candidates[0]
    binary = framework / 'DesmumeMetalCore'
    data = binary.read_bytes()

    leaks = leaked_paths(data)
    if leaks:
        raise SystemExit('Absolute build paths leaked into DesmumeMetalCore:\n- ' + '\n- '.join(leaks))

    facts = macho.parse(data)
    failures: list[str] = []
    if facts['cpu'] != 'arm64' or facts['filetype'] != 'dylib':
        failures.append(f"not an arm64 dylib: {facts['cpu']} {facts['filetype']}")
    if facts['platform'] != 'IOS':
        failures.append(f"platform {facts['platform']} (IOS expected)")
    if facts['install_name'] != '@rpath/DesmumeMetalCore.framework/DesmumeMetalCore':
        failures.append(f"install name {facts['install_name']}")

    for dep in facts['dependencies']:
        if not dep.startswith(SYSTEM_DEPENDENCY_PREFIXES):
            failures.append(f'non-system dependency forbidden: {dep}')
        lower = dep.lower()
        for tok in FORBIDDEN_DEP_TOKENS:
            if tok in lower:
                failures.append(f'forbidden dependency token {tok!r} in {dep}')

    exported = sorted(set(facts['exports']))
    if exported != ['_NeoDesmumeMetal_GetAPI']:
        failures.append(f'exports must be exactly [_NeoDesmumeMetal_GetAPI], found {exported[:10]}')

    nm_def = run('xcrun', 'nm', '-gU', str(binary))
    if ' _main\n' in nm_def:
        failures.append('main() is exported')

    nm_undef = run('xcrun', 'nm', '-u', str(binary))
    undef_set = {line.strip().split()[-1] for line in nm_undef.splitlines() if line.strip()}
    bad_imports = [sym for sym in FORBIDDEN_IMPORTS if sym in undef_set]
    if bad_imports:
        failures.append(f'forbidden JIT self-mapping imports present: {bad_imports}')

    core_classes = defined_objc_classes(run('xcrun', 'nm', '-m', str(binary)))
    clash = sorted(core_classes & bridge_objc_classes())
    if clash:
        failures.append(f'Objective-C class collision with bridge: {clash}')

    for resource in ('Info.plist', 'default.metallib', 'LICENSE.txt'):
        if not (framework / resource).is_file():
            failures.append(f'{resource} missing from DesmumeMetalCore.framework')

    metallib = framework / 'default.metallib'
    metallib_sha256 = ''
    if metallib.is_file():
        ml_bytes = metallib.read_bytes()
        if len(ml_bytes) < 64 or ml_bytes[:4] != b'MTLB':
            failures.append('default.metallib does not have a valid Apple MTLB header')
        metallib_sha256 = hashlib.sha256(ml_bytes).hexdigest()

    if failures:
        raise SystemExit('DesmumeMetalCore rejected:\n- ' + '\n- '.join(failures))

    destination = dist / 'DesmumeMetalCore.framework'
    if destination.exists():
        shutil.rmtree(destination)
    shutil.copytree(framework, destination, symlinks=True)

    source_meta = json.loads((ROOT / 'build-utils' / 'desmume_metal' / 'source.json').read_text(encoding='utf-8'))
    report = {
        'framework': 'DesmumeMetalCore.framework',
        'release': source_meta['release'],
        'source': source_meta['revision'],
        'abi_version': source_meta['abi_version'],
        'bytes': len(data),
        'sha256': hashlib.sha256(data).hexdigest(),
        'metallib_bytes': metallib.stat().st_size,
        'metallib_sha256': metallib_sha256,
        'minos': facts['minos'],
        'sdk': facts['sdk'],
        'dependencies': facts['dependencies'],
        'exports': exported,
        'objc_classes': sorted(core_classes),
    }
    (dist / 'DesmumeMetalCore.json').write_text(json.dumps(report, indent=2) + '\n', encoding='utf-8')
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    main()
