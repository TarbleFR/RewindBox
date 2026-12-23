#!/usr/bin/env python3
"""Validate the compiled framework; never mistake an app executable for a core."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

import re
def re_search_symbol(symbols, symbol):
    return any(line.split()[-1:] == [symbol] and ' U ' not in line for line in symbols.splitlines())

root = Path(__file__).resolve().parents[2]
build, output, source = map(Path, sys.argv[1:4])
candidates = [p for p in build.rglob('ARMSX2Core.framework')
              if (p / 'ARMSX2Core').is_file() and 'Release-iphoneos' in str(p)]
if len(candidates) != 1:
    raise SystemExit(f'Expected one device framework, found: {candidates}')
framework = candidates[0]
binary = framework / 'ARMSX2Core'
binary_bytes = binary.read_bytes()
for forbidden in (b'/Users/runner/', b'/Users/builder/'):
    if forbidden in binary_bytes:
        # Keep the rejected artifact out of dist, but preserve actionable origin
        # evidence instead of reporting only the shared /Users/runner prefix.
        leaked = sorted({s.decode('utf-8',errors='replace') for s in binary_bytes.split(b'\0') if forbidden in s})
        report = build / 'binary-path-leaks.txt'
        report.write_text('\n'.join(s[-4096:] for s in leaked[:50])+'\n')
        print(report.read_text())
        raise SystemExit(f'Absolute CI path leaked into ARMSX2 Core: {forbidden!r}')
def run(*args):
    return subprocess.check_output(args, text=True)
if run('lipo', '-archs', str(binary)).strip() != 'arm64':
    raise SystemExit('Core architecture is not exactly arm64')
if 'DYLIB' not in run('otool', '-hv', str(binary)):
    raise SystemExit('Core is not MH_DYLIB')
exports = set(run('nm', '-gUj', str(binary)).splitlines())
if exports != {'_NeoARMSX2_GetAPI'}:
    raise SystemExit(f'Unexpected exported ABI: {sorted(exports)}')
for line in run('otool', '-L', str(binary)).splitlines()[1:]:
    library = line.strip().split(' ', 1)[0]
    if library == '@rpath/ARMSX2Core.framework/ARMSX2Core':
        continue
    if not library.startswith(('/usr/lib/', '/System/Library/')):
        raise SystemExit(f'Non-system runtime dependency: {library}')
resources = framework
for required in ('default.metallib', 'GameIndex.yaml', 'game_controller_db.txt'):
    if not (resources / required).is_file():
        raise SystemExit(f'Missing framework resource: {required}')
# A successful link with the optional shader stub is not an acceptable 2.6 artifact.
symbols = run('nm', str(binary))
for symbol in ('_libra_mtl_filter_chain_create', '_libra_mtl_filter_chain_frame'):
    if not re_search_symbol(symbols, symbol):
        raise SystemExit('Missing compiled Metal shader runtime: ' + symbol)
for symbol in ('_libra_vk_filter_chain_create', '_libra_vk_filter_chain_frame', '_shaderc_compile_into_spv'):
    if not re_search_symbol(symbols, symbol):
        raise SystemExit('Missing compiled Vulkan/MoltenVK runtime symbol: ' + symbol)
presets = sorted(resources.glob('shaders/**/*.slangp'))
if len(list(resources.glob('shaders/presets/**/*.slangp'))) < 10:
    raise SystemExit('Bundled iOS shader presets were not packaged')
shader_source = source / 'platforms/ios/assets/shaders'
shader_files = sorted(p for p in shader_source.rglob('*') if p.is_file())
if not shader_files:
    raise SystemExit('Pinned upstream shader assets are missing')
for original in shader_files:
    packaged = resources / 'shaders' / original.relative_to(shader_source)
    if not packaged.is_file() or hashlib.sha256(packaged.read_bytes()).digest() != hashlib.sha256(original.read_bytes()).digest():
        raise SystemExit('Bundled shader asset differs from pinned source: ' + str(original.relative_to(shader_source)))
subprocess.run(['codesign', '--force', '--sign', '-', str(framework)], check=True)
subprocess.run(['codesign', '--verify', '--strict', str(framework)], check=True)
output.mkdir(parents=True, exist_ok=True)
destination = output / framework.name
if destination.exists(): shutil.rmtree(destination)
subprocess.run(['ditto', str(framework), str(destination)], check=True)
identity = json.loads((root / 'build-utils/armsx2/source.json').read_text())
abi_header = (root / 'packages/armsx2_internal_bridge/ios/Classes/ARMSX2CoreABI.h').read_text()
import re
match = re.search(r'#define\s+NEO_ARMSX2_ABI_VERSION\s+(\d+)u', abi_header)
if not match:
    raise SystemExit('Cannot read NEO_ARMSX2_ABI_VERSION from ABI header')
header_abi = int(match.group(1))
if identity.get('abi_version') != header_abi:
    raise SystemExit(
        f"ARMSX2 ABI manifest/header mismatch: manifest={identity.get('abi_version')} header={header_abi}"
    )
identity.update(host_commit=os.environ.get('GITHUB_SHA', ''),
                sha256=hashlib.sha256((destination/'ARMSX2Core').read_bytes()).hexdigest(),
                architectures=['arm64'], signature='ad-hoc; sideloading must re-sign',
                shader_chains=True, bundled_shader_presets=len(presets), bundled_shader_files=len(shader_files),
                bundled_shader_sha256={str(p.relative_to(shader_source)):hashlib.sha256(p.read_bytes()).hexdigest() for p in shader_files},
                performance_overlays=True, vulkan_moltenvk=True, device_runtime_tested=False)
(output / 'identity.json').write_text(json.dumps(identity, indent=2)+'\n')
print(json.dumps(identity, indent=2))
