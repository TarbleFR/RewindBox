#!/usr/bin/env python3
"""Prepares the pinned oledz-i/Hinoki checkout with RewindBox's minimal Core patch."""
from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SOURCE_JSON = ROOT / 'build-utils' / 'hinoki' / 'source.json'
PATCH = ROOT / 'build-utils' / 'hinoki' / 'rewindbox-core.patch'


def run(args: list[str], cwd: Path, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(args, cwd=cwd, check=check, capture_output=True, text=True)


def patch_root_cmake(source: Path) -> None:
    path = source / 'CMakeLists.txt'
    text = path.read_text(encoding='utf-8')
    marker = 'if(NOT CMAKE_OSX_DEPLOYMENT_TARGET)\n\t\tset(CMAKE_OSX_DEPLOYMENT_TARGET 15.0)\n\tendif()'
    if marker in text:
        return
    old = '\tset(CMAKE_OSX_DEPLOYMENT_TARGET 15.0)'
    new = (
        '\tif(NOT CMAKE_OSX_DEPLOYMENT_TARGET)\n'
        '\t\tset(CMAKE_OSX_DEPLOYMENT_TARGET 15.0)\n'
        '\tendif()'
    )
    if text.count(old) != 1:
        raise SystemExit('CMakeLists.txt: CMAKE_OSX_DEPLOYMENT_TARGET 15.0 anchor not found uniquely')
    text = text.replace(old, new, 1)
    path.write_text(text, encoding='utf-8')
    print('[hinoki] patched CMakeLists.txt')


def patch_vita3k_cmake(source: Path) -> None:
    path = source / 'vita3k' / 'CMakeLists.txt'
    text = path.read_text(encoding='utf-8')
    if 'NEO_HINOKI_EMBEDDED_CORE' in text:
        return
    old_target = 'elseif(IOS)\n\tinclude(${CMAKE_CURRENT_SOURCE_DIR}/ios/ios_target.cmake)'
    new_target = (
        'elseif(NEO_HINOKI_EMBEDDED_CORE)\n'
        '\tinclude("${NEO_HINOKI_TARGET_CMAKE}")\n'
        'elseif(IOS)\n'
        '\tinclude(${CMAKE_CURRENT_SOURCE_DIR}/ios/ios_target.cmake)'
    )
    if text.count(old_target) != 1:
        raise SystemExit('vita3k/CMakeLists.txt: ios_target.cmake anchor not found uniquely')
    text = text.replace(old_target, new_target, 1)

    old_link = 'target_link_libraries(vita3k PRIVATE app audio compat config ctrl dialog display ime lang gdbstub gxm io miniz modules motion packages patch renderer sdl-frontend shader touch util psvpfsparser)'
    new_link = f'if(NOT NEO_HINOKI_EMBEDDED_CORE)\n{old_link}\nendif()'
    if text.count(old_link) != 1:
        raise SystemExit('vita3k/CMakeLists.txt: target_link_libraries(vita3k) anchor not found uniquely')
    text = text.replace(old_link, new_link, 1)

    old_out = 'set_target_properties(vita3k PROPERTIES OUTPUT_NAME Vita3K)'
    new_out = f'if(NOT NEO_HINOKI_EMBEDDED_CORE)\n{old_out}'
    if text.count(old_out) != 1:
        raise SystemExit('vita3k/CMakeLists.txt: OUTPUT_NAME Vita3K anchor not found uniquely')
    text = text.replace(old_out, new_out, 1)

    old_bundle = 'if(IOS)\n\tinclude(${CMAKE_CURRENT_SOURCE_DIR}/ios/ios_bundle.cmake)'
    new_bundle = (
        'if(NEO_HINOKI_EMBEDDED_CORE)\n'
        '\t# Handled by NEO_HINOKI_TARGET_CMAKE\n'
        'elseif(IOS)\n'
        '\tinclude(${CMAKE_CURRENT_SOURCE_DIR}/ios/ios_bundle.cmake)'
    )
    if text.count(old_bundle) != 1:
        raise SystemExit('vita3k/CMakeLists.txt: ios_bundle.cmake anchor not found uniquely')
    text = text.replace(old_bundle, new_bundle, 1)

    text = text.rstrip('\n') + '\nendif()\n'
    path.write_text(text, encoding='utf-8')
    print('[hinoki] patched vita3k/CMakeLists.txt')


def patch_metal_present(source: Path) -> None:
    path = source / 'vita3k' / 'renderer' / 'src' / 'metal' / 'present.mm'
    text = path.read_text(encoding='utf-8')
    if 'NeoHinokiNotifyGuestSwap' in text:
        return
    ns_anchor = 'namespace renderer::metal {'
    decl = (
        '#ifdef NEO_HINOKI_EMBEDDED_CORE\n'
        'extern "C" void NeoHinokiNotifyGuestSwap(void) __attribute__((weak));\n'
        '#endif\n\n'
    )
    if text.count(ns_anchor) != 1:
        raise SystemExit('metal/present.mm: namespace renderer::metal anchor not found uniquely')
    text = text.replace(ns_anchor, decl + ns_anchor, 1)

    anchor = '            if (after > 0.0)\n                [copy presentDrawable:drawable afterMinimumDuration:after];'
    hook = (
        '#ifdef NEO_HINOKI_EMBEDDED_CORE\n'
        '            if (!synthetic && !generated && ::NeoHinokiNotifyGuestSwap)\n'
        '                ::NeoHinokiNotifyGuestSwap();\n'
        '#endif\n'
    )
    if text.count(anchor) != 1:
        raise SystemExit('metal/present.mm: presentDrawable anchor not found uniquely')
    text = text.replace(anchor, hook + anchor, 1)
    path.write_text(text, encoding='utf-8')
    print('[hinoki] patched vita3k/renderer/src/metal/present.mm')


def main() -> int:
    if len(sys.argv) != 2:
        raise SystemExit('Usage: prepare_source.py <hinoki-checkout>')
    source = Path(sys.argv[1]).resolve()
    pin = json.loads(SOURCE_JSON.read_text(encoding='utf-8'))
    expected = pin['revision']
    head = run(['git', 'rev-parse', 'HEAD'], cwd=source).stdout.strip()
    if head != expected:
        raise SystemExit(f'Hinoki checkout is at {head}, expected pinned {expected}')
    patch_root_cmake(source)
    patch_vita3k_cmake(source)
    patch_metal_present(source)
    print(f'[hinoki] prepared {expected}')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
