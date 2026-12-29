#!/usr/bin/env python3
"""Pins a built HinokiCore.framework, and verifies an artifact against the pin."""
from __future__ import annotations

import argparse
import hashlib
import json
import sys
import zipfile
from pathlib import Path, PurePosixPath

ROOT = Path(__file__).resolve().parents[2]
PIN = ROOT / 'build-utils' / 'hinoki' / 'core-pin.json'
SOURCE = ROOT / 'build-utils' / 'hinoki' / 'source.json'
WORKFLOW = '.github/workflows/hinoki-core.yml'
BINARY = 'HinokiCore.framework/HinokiCore'
REPORT = 'HinokiCore.json'
RESOURCES = (
    'HinokiCore.framework/Info.plist',
    'HinokiCore.framework/LICENSE.txt',
    'HinokiCore.framework/THIRD_PARTY_NOTICES.txt',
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
                raise SystemExit(f'Unsafe path in artifact: {info.filename}')
            files[str(name)] = archive.read(info)
    return files, sha256(data)


def facts(files: dict[str, bytes]) -> dict:
    import validate_shader_converter as macho

    failures = []
    for required in (BINARY, REPORT, *RESOURCES):
        if required not in files:
            failures.append(f'{required} missing from the artifact')
    if failures:
        raise SystemExit('HinokiCore artifact refused:\n- ' + '\n- '.join(failures))

    binary = files[BINARY]
    report = json.loads(files[REPORT])
    parsed = macho.parse(binary)
    if parsed['cpu'] != 'arm64' or parsed['platform'] != 'IOS':
        failures.append(f"not an arm64 iPhoneOS image: {parsed['cpu']} {parsed['platform']}")
    if parsed['install_name'] != '@rpath/HinokiCore.framework/HinokiCore':
        failures.append(f"install name {parsed['install_name']}")
    foreign = [item for item in parsed['dependencies'] if not item.startswith(SYSTEM_DEPENDENCY_PREFIXES)]
    if foreign:
        failures.append(f'dependencies outside Apple system frameworks: {foreign}')
    if sorted(set(parsed['exports'])) != ['_NeoHinoki_GetAPI']:
        failures.append('exports are not exactly _NeoHinoki_GetAPI')
    if report.get('sha256') != sha256(binary) or report.get('bytes') != len(binary):
        failures.append('HinokiCore.json does not describe this binary')
    revision = json.loads(SOURCE.read_text(encoding='utf-8'))['revision']
    if report.get('source') != revision:
        failures.append(f"built from {report.get('source')}, pinned source is {revision}")
    if failures:
        raise SystemExit('HinokiCore artifact refused:\n- ' + '\n- '.join(failures))
    return {'binary': binary, 'report': report, 'revision': revision}


def pin(arguments) -> int:
    files, digest = read_artifact(Path(arguments.artifact_zip))
    if digest is None:
        raise SystemExit('pin needs the downloaded artifact zip (its digest is pinned)')
    checked = facts(files)
    binary = checked['binary']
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
        'image': 'Frameworks/HinokiCore.framework/HinokiCore',
        'binaries': {'ios-arm64': {'sha256': sha256(binary), 'bytes': len(binary)}},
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
    failures = []
    if record.get('status') != 'verified' or record.get('workflow') != WORKFLOW:
        failures.append('the pin is not a verified hinoki-core.yml build')
    if digest is not None and digest != record.get('sha256'):
        failures.append(f"artifact digest {digest} is not the pinned {record.get('sha256')}")
    expected = record.get('binaries', {}).get('ios-arm64', {})
    if expected != {'sha256': sha256(binary), 'bytes': len(binary)}:
        failures.append('the binary is not the pinned one')
    if record.get('packagedFingerprint') != fingerprint(binary):
        failures.append('packagedFingerprint mismatch')
    if failures:
        raise SystemExit('HinokiCore pin verification failed:\n- ' + '\n- '.join(failures))
    print('HinokiCore pin verification: OK')
    return 0


def main() -> int:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest='command', required=True)
    p_pin = sub.add_parser('pin')
    p_pin.add_argument('artifact_zip')
    p_pin.add_argument('--run', type=int, required=True)
    p_pin.add_argument('--job', type=int, required=True)
    p_pin.add_argument('--attempt', type=int, required=True)
    p_pin.add_argument('--artifact', type=int, required=True)
    p_pin.add_argument('--name', required=True)
    p_pin.add_argument('--expires', required=True)
    p_pin.add_argument('--replaces-reason', default='')
    p_ver = sub.add_parser('verify')
    p_ver.add_argument('artifact')
    p_ver.add_argument('--pin', default=str(PIN))
    args = parser.parse_args()
    return pin(args) if args.command == 'pin' else verify(args)


if __name__ == '__main__':
    raise SystemExit(main())
