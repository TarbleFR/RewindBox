#!/usr/bin/env python3
"""Pins a built BeetleMetalCore.framework, and verifies an artifact against the pin.

Follows RewindBox's standard pinned-engine contract (build-utils/azahar_metal/core_pin.py):
  core_pin.py pin <artifact.zip> --run R --job J --attempt N --artifact ID --name NAME
                  --expires ISO8601 [--replaces-reason TEXT]
  core_pin.py verify <artifact.zip | extracted dir> [--pin core-pin.json]
"""
from __future__ import annotations

import argparse
import hashlib
import json
import sys
import zipfile
from pathlib import Path, PurePosixPath

ROOT = Path(__file__).resolve().parents[2]
PIN = ROOT / 'build-utils' / 'beetle_metal' / 'core-pin.json'
SOURCE = ROOT / 'build-utils' / 'beetle_metal' / 'source.json'
WORKFLOW = '.github/workflows/beetle-metal-core.yml'
BINARY = 'BeetleMetalCore.framework/BeetleMetalCore'
METALLIB = 'BeetleMetalCore.framework/default.metallib'
REPORT = 'BeetleMetalCore.json'
RESOURCES = (
    'BeetleMetalCore.framework/Info.plist',
    'BeetleMetalCore.framework/default.metallib',
    'BeetleMetalCore.framework/LICENSE.txt',
)
SYSTEM_DEPENDENCY_PREFIXES = ('/usr/lib/', '/System/Library/')
sys.path.insert(0, str(ROOT / 'build-utils'))
sys.path.insert(0, str(ROOT / 'build-utils' / 'xenia'))


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def fingerprint(binary: bytes) -> str:
    from delivery_benchmark import payload_fingerprint
    return payload_fingerprint(binary)


def read_artifact(location: Path) -> tuple[dict[str, bytes], str | None]:
    if location.is_dir():
        return (
            {
                str(PurePosixPath(*path.relative_to(location).parts)): path.read_bytes()
                for path in location.rglob('*')
                if path.is_file() and not path.is_symlink()
            },
            None,
        )
    data = location.read_bytes()
    files: dict[str, bytes] = {}
    with zipfile.ZipFile(location) as archive:
        for info in archive.infolist():
            name = PurePosixPath(info.filename)
            if info.is_dir():
                continue
            if name.is_absolute() or '..' in name.parts:
                raise SystemExit(f'Unsafe path in the artifact: {info.filename}')
            files[str(name)] = archive.read(info)
    return files, sha256(data)


def facts(files: dict[str, bytes]) -> dict:
    import validate_shader_converter as macho

    failures = []
    for required in (BINARY, REPORT, *RESOURCES):
        if required not in files:
            failures.append(f'{required} missing from the artifact')
    if failures:
        raise SystemExit('BeetleMetalCore artifact refused:\n- ' + '\n- '.join(failures))

    binary = files[BINARY]
    metallib = files[METALLIB]
    report = json.loads(files[REPORT])
    parsed = macho.parse(binary)
    if parsed['cpu'] != 'arm64' or parsed['platform'] != 'IOS':
        failures.append(f"not an arm64 iPhoneOS image: {parsed['cpu']} {parsed['platform']}")
    if parsed['install_name'] != '@rpath/BeetleMetalCore.framework/BeetleMetalCore':
        failures.append(f"install name {parsed['install_name']}")
    foreign = [item for item in parsed['dependencies'] if not item.startswith(SYSTEM_DEPENDENCY_PREFIXES)]
    if foreign:
        failures.append(f'dependencies outside Apple system frameworks: {foreign}')
    if sorted(set(parsed['exports'])) != ['_NeoBeetleMetal_GetAPI']:
        failures.append('exports are not exactly _NeoBeetleMetal_GetAPI')
    if len(metallib) < 64 or metallib[:4] != b'MTLB':
        failures.append('default.metallib is not a valid MTLB library')
    if report.get('sha256') != sha256(binary) or report.get('bytes') != len(binary):
        failures.append('BeetleMetalCore.json does not describe this binary')
    if report.get('metallib_sha256') != sha256(metallib):
        failures.append('BeetleMetalCore.json metallib_sha256 mismatch')
    revision = json.loads(SOURCE.read_text(encoding='utf-8'))['revision']
    if report.get('source') != revision:
        failures.append(f"built from {report.get('source')}, pinned source is {revision}")
    if failures:
        raise SystemExit('BeetleMetalCore artifact refused:\n- ' + '\n- '.join(failures))
    return {'binary': binary, 'metallib': metallib, 'report': report, 'revision': revision}


def pin(arguments) -> int:
    files, digest = read_artifact(Path(arguments.artifact_zip))
    if digest is None:
        raise SystemExit('pin needs the downloaded artifact zip (its digest is pinned)')
    checked = facts(files)
    binary = checked['binary']
    metallib = checked['metallib']
    previous = json.loads(PIN.read_text(encoding='utf-8')) if PIN.is_file() else None
    record = {
        'status': 'verified',
        'source': checked['revision'],
        'release': checked['report'].get('release'),
        'run': arguments.run,
        'job': arguments.job,
        'attempt': arguments.attempt,
        'workflow': WORKFLOW,
        'artifact': arguments.artifact,
        'name': arguments.name,
        'bytes': Path(arguments.artifact_zip).stat().st_size,
        'sha256': digest,
        'expiresAt': arguments.expires,
        'image': 'Frameworks/BeetleMetalCore.framework/BeetleMetalCore',
        'binaries': {'ios-arm64': {'sha256': sha256(binary), 'bytes': len(binary)}},
        'metallib': {'sha256': sha256(metallib), 'bytes': len(metallib)},
        'packagedFingerprint': fingerprint(binary),
        'minimumOS': checked['report'].get('minos'),
        'sdk': checked['report'].get('sdk'),
        'dependencies': checked['report'].get('dependencies'),
    }
    if previous and previous.get('run') != arguments.run:
        record['replaces'] = {
            key: previous.get(key) for key in ('source', 'run', 'artifact', 'packagedFingerprint')
        }
        record['replaces']['reason'] = arguments.replaces_reason or ''
    PIN.write_text(json.dumps(record, indent=2) + '\n', encoding='utf-8')
    print(json.dumps(record, indent=2))
    return 0


def verify(arguments) -> int:
    record = json.loads(Path(arguments.pin).read_text(encoding='utf-8'))
    files, digest = read_artifact(Path(arguments.artifact))
    checked = facts(files)
    binary = checked['binary']
    metallib = checked['metallib']
    failures = []
    if record.get('status') != 'verified' or record.get('workflow') != WORKFLOW:
        failures.append('the pin is not a verified beetle-metal-core.yml build')
    if digest is not None and digest != record.get('sha256'):
        failures.append(f"artifact digest {digest} is not the pinned {record.get('sha256')}")
    expected = record.get('binaries', {}).get('ios-arm64', {})
    if expected != {'sha256': sha256(binary), 'bytes': len(binary)}:
        failures.append('the binary is not the pinned one')
    expected_ml = record.get('metallib', {})
    if expected_ml and expected_ml != {'sha256': sha256(metallib), 'bytes': len(metallib)}:
        failures.append('default.metallib does not match the pin')
    if record.get('packagedFingerprint') != fingerprint(binary):
        failures.append('the packaged fingerprint differs from the pin')
    if record.get('source') != checked['revision']:
        failures.append('the pin names another Beetle PSX revision than source.json')
    if failures:
        print('BeetleMetalCore pin: REFUSED\n- ' + '\n- '.join(failures))
        return 1
    print(
        f"BeetleMetalCore pin: OK (run {record['run']}, artifact {record['artifact']}, "
        f"binary {expected['sha256'][:12]}, fingerprint {record['packagedFingerprint'][:12]})"
    )
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest='command', required=True)
    p = sub.add_parser('pin')
    p.add_argument('artifact_zip')
    for name in ('run', 'job', 'attempt', 'artifact'):
        p.add_argument('--' + name, type=int, required=True)
    p.add_argument('--name', required=True)
    p.add_argument('--expires', required=True)
    p.add_argument('--replaces-reason')
    v = sub.add_parser('verify')
    v.add_argument('artifact')
    v.add_argument('--pin', default=str(PIN))
    arguments = parser.parse_args(argv)
    return pin(arguments) if arguments.command == 'pin' else verify(arguments)


if __name__ == '__main__':
    sys.exit(main())
