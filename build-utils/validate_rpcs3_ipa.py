#!/usr/bin/env python3
"""Validate the packaged NeoStation IPA and the embedded RPCS3 runtime contract.

This runs after the unsigned Xcode build, RPCS3 dylib injection, and ad-hoc host
entitlement embedding. It deliberately validates the final ZIP rather than the
intermediate .app so the uploaded artifact is exactly what was checked.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import hashlib
import os
import plistlib
import re
import subprocess
import tempfile
import zipfile
from pathlib import Path

MACHO_MAGICS = {
    b'\xcf\xfa\xed\xfe', b'\xfe\xed\xfa\xcf',
    b'\xce\xfa\xed\xfe', b'\xfe\xed\xfa\xce',
    b'\xca\xfe\xba\xbe', b'\xbe\xba\xfe\xca',
    b'\xca\xfe\xba\xbf', b'\xbf\xba\xfe\xca',
}

from configure_rpcs3_ios_v2 import REQUIRED_RUNTIME_ENTITLEMENTS
from configure_neoswap_donor import DONOR_CONTRACTS, REQUIRED_DONOR_ENTITLEMENTS
from configure_neoswap_relay import RELAY_CONTRACTS, REQUIRED_RELAY_ENTITLEMENTS
from embed_rpcs3_host_entitlements import (
    FORBIDDEN_NETWORK_ENTITLEMENTS,
    embedded_entitlements,
    require_entitlements,
    require_runtime_entitlements,
)
from validate_rpcs3_embedded_core import validate_core
from validate_rpcs3_passive_dlopen import (
    ValidationError as PassiveValidationError,
    validate as validate_passive_dlopen,
)
from validate_single_ipa_distribution import DistributionError, identity_engine_helpers, require_arm64_executable
FORBIDDEN_UNDEFINED_SYMBOLS = {
    '_vm_map', '__os_log_default', '__os_log_error_impl', '_os_log_type_enabled'
}

ROOT = Path(__file__).resolve().parents[1]
CORE_NAME = 'libRPCS3Core.dylib'
CORE_MARKERS = (
    b'NEOSTATION_BUILD301_PASSIVE_DLOPEN_V1',
    b'NEOSTATION_EXACT_ATOMIC_JIT_RESERVATION_V1',
    b'NEOSTATION_BUILD266_JIT_V09_SHADER_V1',
    b'NEOSTATION_DYNAMIC_JIT_V5',
    b'NEOSTATION_BUILD266_SHADER_CHECKPOINT_V1',
    b'505a85e5a8f2cdff1cd63168bd2c56b0f92282bf',
)
EXPECTED_HELPERS = {
    **DONOR_CONTRACTS,
    **RELAY_CONTRACTS,
    'DolphinJITHelper.appex': {
        'bundleSuffix': '.dolphinjithelper',
        'principalClass': 'DolphinJITRequestHandler',
        'marker': 'NeoStationDolphinJITHelper',
    },
    'RPCS3JITHelper.appex': {
        'bundleSuffix': '.rpcs3jithelper',
        'principalClass': 'Rpcs3JITRequestHandler',
        'marker': 'NeoStationRPCS3JITHelper',
    },
    'ARMSX2JITHelper.appex': {
        'bundleSuffix': '.armsx2jithelper',
        'principalClass': 'Armsx2JITRequestHandler',
        'marker': 'NeoStationARMSX2JITHelper',
    },
}
PACKET_TUNNEL_EXTENSION_POINT = 'com.apple.networkextension.packet-tunnel'
SHARE_EXTENSION_POINT = 'com.apple.share-services'
DONOR_EXTENSION_POINT = 'com.apple.ar.viewer'
DONOR_XPC_SERVICE = {'ServiceType': 'Application', '_ProcessType': 'App', '_MultipleInstances': True}
REQUIRED_CORE_SYMBOLS = (
    '_rpcs3_ios_initialize',
    '_rpcs3_ios_run_llvm_self_test',
    '_rpcs3_ios_set_display_surface',
    '_rpcs3_ios_set_pad_state',
    '_rpcs3_ios_set_game_setting',
    '_rpcs3_ios_boot_game',
    '_rpcs3_ios_get_emulation_state',
    '_rpcs3_ios_get_performance_metrics',
    '_neostation_rpcs3_ios_save_state',
    '_neostation_rpcs3_ios_get_savestate_status',
    '_neostation_rpcs3_ios_enumerate_savestates_live',
    '_rpcs3_ios_stop_emulation',
    '_rpcs3_ios_shutdown',
    '_rpcs3_ios_set_neoswap_relay_api',
)

FORBIDDEN_CORE_SYMBOLS = (
    '_neostation_rpcs3_adopt_jit_layout',
    '_neostation_rpcs3_reset_failed_startup',
)

CORE_LIFECYCLE_MARKER = 'NEOSTATION_BUILD301_PASSIVE_DLOPEN_V1'
CORE_ALLOCATOR_MARKER = 'NEOSTATION_PAGE_ALIGNED_JIT_GAPS_V1'
CORE_MANIFEST = ROOT / 'build-utils/rpcs3/canonical-source.json'
CORE_PATCH = ROOT / 'build-utils/rpcs3/embedded-core.patch'
CORE_HOST_ABI = ROOT / 'packages/rpcs3_internal_bridge/ios/Classes/Rpcs3InternalBridgePlugin.mm'


SPRINGBOARD_ICON_FILES = {
    'NeoStationIcon60@2x.png': (120, 120),
    'NeoStationIcon60@3x.png': (180, 180),
    'NeoStationIcon76@2x~ipad.png': (152, 152),
    'NeoStationIcon83.5@2x~ipad.png': (167, 167),
    'NeoStationIcon1024.png': (1024, 1024),
}
SPRINGBOARD_ICON_BASES = (
    'NeoStationIcon60',
    'NeoStationIcon76',
    'NeoStationIcon83.5',
)


class ValidationError(RuntimeError):
    pass


def demand(condition: bool, message: str) -> None:
    if not condition:
        raise ValidationError(message)


def png_dimensions(path: Path) -> tuple[int, int]:
    data = path.read_bytes()
    demand(
        len(data) >= 24 and data[:8] == b'\x89PNG\r\n\x1a\n',
        f'Icon fallback is not a PNG: {path.name}',
    )

    # Xcode's CopyPNGFile/copypng may insert the Apple CgBI chunk before IHDR.
    # Parse PNG chunks instead of assuming IHDR is the first chunk so the
    # validator checks the file that is actually installed on iOS.
    offset = 8
    while offset + 8 <= len(data):
        length = int.from_bytes(data[offset:offset + 4], 'big')
        chunk_type = data[offset + 4:offset + 8]
        payload = offset + 8
        end = payload + length
        demand(
            end + 4 <= len(data),
            f'Icon fallback has a truncated PNG chunk: {path.name}',
        )
        if chunk_type == b'IHDR':
            demand(length >= 8, f'Icon fallback has an invalid IHDR: {path.name}')
            return (
                int.from_bytes(data[payload:payload + 4], 'big'),
                int.from_bytes(data[payload + 4:payload + 8], 'big'),
            )
        offset = end + 4

    raise ValidationError(f'Icon fallback has no IHDR chunk: {path.name}')


def validate_springboard_icons(app: Path, info: dict) -> dict:
    demand(app.name == 'NeoStation.app',
           f'Packaged main app must be NeoStation.app, got {app.name}')
    demand(info.get('CFBundleExecutable') == 'Runner',
           f'Unexpected CFBundleExecutable: {info.get("CFBundleExecutable")!r}')
    demand(str(info.get('CFBundleName', '')).lower() == 'rewindbox',
           f'Unexpected CFBundleName: {info.get("CFBundleName")!r}')
    demand(info.get('CFBundleDisplayName') == 'RewindBox',
           f'Unexpected CFBundleDisplayName: {info.get("CFBundleDisplayName")!r}')
    demand(info.get('CFBundleIconName') == 'AppIcon',
           f'CFBundleIconName must explicitly select AppIcon, got {info.get("CFBundleIconName")!r}')

    legacy = info.get('CFBundleIconFiles')
    demand(isinstance(legacy, list), 'CFBundleIconFiles is missing from the final app')
    missing_legacy = [name for name in SPRINGBOARD_ICON_BASES if name not in legacy]
    demand(not missing_legacy,
           'Final CFBundleIconFiles is missing fallbacks: ' + ', '.join(missing_legacy))

    for key in ('CFBundleIcons', 'CFBundleIcons~ipad'):
        icons = info.get(key)
        demand(isinstance(icons, dict), f'{key} is missing from the final app')
        primary = icons.get('CFBundlePrimaryIcon')
        demand(isinstance(primary, dict), f'{key}.CFBundlePrimaryIcon is missing')
        demand(primary.get('CFBundleIconName') == 'AppIcon',
               f'{key} does not retain AppIcon as the modern asset catalog')
        files = primary.get('CFBundleIconFiles')
        demand(isinstance(files, list) and files,
               f'{key}.CFBundlePrimaryIcon.CFBundleIconFiles is empty')

    assets = app / 'Assets.car'
    demand(assets.is_file() and assets.stat().st_size > 0,
           'Final app is missing Assets.car')

    dimensions = {}
    for name, expected in SPRINGBOARD_ICON_FILES.items():
        path = app / name
        demand(path.is_file(), f'Final app is missing SpringBoard fallback {name}')
        actual = png_dimensions(path)
        demand(actual == expected,
               f'Wrong icon dimensions for {name}: expected {expected}, got {actual}')
        dimensions[name] = list(actual)

    resources_path = app / '_CodeSignature' / 'CodeResources'
    demand(resources_path.is_file(),
           'Final app has no CodeResources resource seal')
    resources = plistlib.loads(resources_path.read_bytes())
    sealed = set()
    for key in ('files', 'files2'):
        entries = resources.get(key)
        if isinstance(entries, dict):
            sealed.update(entries)
    missing_seal = [
        name for name in ('Assets.car', *SPRINGBOARD_ICON_FILES)
        if name not in sealed
    ]
    demand(not missing_seal,
           'CodeResources does not seal icon resources: ' + ', '.join(missing_seal))

    return {
        'assetCatalog': 'Assets.car',
        'iconName': info.get('CFBundleIconName'),
        'legacyIconFiles': list(legacy),
        'fallbackDimensions': dimensions,
        'codeResourcesValidated': True,
    }


def safe_members(archive: zipfile.ZipFile) -> None:
    for info in archive.infolist():
        path = Path(info.filename)
        demand(not path.is_absolute(), f'Unsafe absolute IPA member: {info.filename}')
        demand('..' not in path.parts, f'Unsafe parent traversal in IPA: {info.filename}')


def reject_vpn_entitlements(entitlements: dict, owner: str) -> None:
    forbidden = [key for key in FORBIDDEN_NETWORK_ENTITLEMENTS if key in entitlements]
    demand(
        not forbidden,
        f'{owner} contains retired VPN entitlements: {", ".join(forbidden)}',
    )


def validate_helper_bundles(app: Path, info: dict, archive_root: Path | None = None) -> dict:
    """Check each final embedded helper without relying on a sidecar plist."""
    host_identifier = info.get('CFBundleIdentifier')
    demand(isinstance(host_identifier, str) and bool(host_identifier.strip()) and '$(' not in host_identifier,
           'NeoStation has an invalid CFBundleIdentifier')
    extensions = sorted(path for path in (archive_root or app).rglob('*.appex') if path.is_dir())
    demand(all(path.parent == app / 'PlugIns' for path in extensions),
           'Every app extension must be nested in NeoStation/PlugIns')
    expected_helpers = dict(EXPECTED_HELPERS)
    if (app / 'MeloNX-native-identity.json').is_file():
        expected_helpers['MeloNXJITHelper.appex'] = {
            'bundleSuffix': '.melonxjithelper',
            'principalClass': 'MeloNXJITRequestHandler',
            'marker': 'NeoStationMeloNXJITHelper',
        }
        if 'ramDonorSource' in json.loads((app / 'MeloNX-native-identity.json').read_text()):
            expected_helpers['MeloNXRamDonor.appex'] = {
                'bundleSuffix': '.melonxramdonor', 'principalClass': 'MLXRamDonorHandler',
                'marker': 'RewindBoxMeloNXRamDonor',
            }
        for component in ('MeloNXCore', 'MeloNXMoltenVK', 'MeloNXSDL3', 'MeloNXAvCodec', 'MeloNXAvUtil', 'MeloNXJitSupport'):
            demand((app / f'Frameworks/{component}.framework/{component}').is_file(),
                   'MeloNX identity requires the complete private runtime: ' + component)
    engine_helpers, engine_problems = identity_engine_helpers(lambda relative: (app / relative).is_file())
    demand(not engine_problems, '; '.join(engine_problems))
    expected_helpers.update(engine_helpers)
    demand({path.name for path in extensions} == set(expected_helpers),
           'Unexpected app-extension set: expected '
           f'{sorted(expected_helpers)}, got {sorted(path.name for path in extensions)}')
    identifiers = {}
    for extension in extensions:
        contract = expected_helpers[extension.name]
        is_relay = extension.name in RELAY_CONTRACTS
        extension_info = plistlib.loads((extension / 'Info.plist').read_bytes())
        demand(isinstance(extension_info, dict), f'{extension.name} property list is invalid')
        extension_metadata = extension_info.get('NSExtension', {})
        demand(isinstance(extension_metadata, dict), f'{extension.name} extension metadata is invalid')
        point = extension_metadata.get('NSExtensionPointIdentifier')
        demand(point != PACKET_TUNNEL_EXTENSION_POINT,
               f'{extension.name} is a forbidden packet-tunnel provider')
        demand(point == (DONOR_EXTENSION_POINT if extension.name in DONOR_CONTRACTS or is_relay or extension.name == 'MeloNXRamDonor.appex' else SHARE_EXTENSION_POINT),
               f'{extension.name} has an unexpected extension point: {point!r}')
        demand(extension_metadata.get('NSExtensionPrincipalClass') == contract['principalClass'],
               f'{extension.name} principal class is inconsistent')
        demand(extension_info.get('CFBundlePackageType') == 'XPC!',
               f'{extension.name} has an invalid package type')
        demand(extension_info.get(contract['marker']) == '1',
               f'{extension.name} identity marker is missing')
        expected_identifier = host_identifier + contract['bundleSuffix']
        demand(extension_info.get('CFBundleIdentifier') == expected_identifier,
               f'{extension.name} bundle identifier is inconsistent')
        for key in ('CFBundleVersion', 'CFBundleShortVersionString'):
            host_value = info.get(key)
            demand(isinstance(host_value, str) and host_value and '$(' not in host_value,
                   f'NeoStation has an invalid {key}')
            demand(extension_info.get(key) == host_value,
                   f'{extension.name} and NeoStation have different {key}')
        executable_name = extension_info.get('CFBundleExecutable')
        demand(executable_name == extension.name.removesuffix('.appex'),
               f'{extension.name} executable identity is inconsistent')
        extension_executable = extension / executable_name
        demand(extension_executable.is_file(), f'{extension.name} executable is missing')
        data = extension_executable.read_bytes()
        require_arm64_executable(data, extension.name)
        capabilities = embedded_entitlements(data)
        reject_vpn_entitlements(capabilities, extension.name)
        if extension.name == 'MeloNXRamDonor.appex':
            demand(not capabilities, 'MeloNX donor entitlements differ from upstream')
            demand(extension_info.get('MinimumOSVersion') == '18.0', 'Invalid MeloNX donor deployment')
            demand(extension_info.get('XPCService') == DONOR_XPC_SERVICE, 'Invalid MeloNX donor service')
            demand(extension_metadata.get('NSExtensionAttributes') == {'NSExtensionActivationRule':'FALSEPREDICATE'}, 'Invalid MeloNX donor activation')
            for key in ['NSExtensionContextClass','NSExtensionContextHostClass']:
                demand(extension_metadata.get(key) == 'NSExtensionContext', 'Invalid MeloNX donor context')
        if extension.name in DONOR_CONTRACTS:
            index = extension_info.get('NeoStationNeoSwapDonorIndex')
            demand(isinstance(index, str) and index == contract['index'],
                   f'{extension.name} donor index is inconsistent')
        if extension.name in DONOR_CONTRACTS or is_relay:
            required_capabilities = REQUIRED_RELAY_ENTITLEMENTS if is_relay else REQUIRED_DONOR_ENTITLEMENTS
            demand(extension_info.get('MinimumOSVersion') == ('18.0' if is_relay else '17.4'),
                   f'{extension.name} donor minimum iOS version is inconsistent')
            attributes = extension_metadata.get('NSExtensionAttributes', {})
            demand(attributes == {'NSExtensionActivationRule': 'FALSEPREDICATE'},
                   f'{extension.name} donor activation rule is inconsistent')
            service = extension_info.get('XPCService')
            demand(isinstance(service, dict) and service == DONOR_XPC_SERVICE
                   and service.get('_MultipleInstances') is True,
                   f'{extension.name} donor multiple-instance metadata is inconsistent')
            for key, expected in (('NSExtensionContextClass', 'NeoSwapPageRelayContext' if is_relay else 'NeoSwapDonorContext'),
                                  ('NSExtensionContextHostClass', 'NSExtensionContext')):
                demand(extension_metadata.get(key) == expected,
                       f'{extension.name} donor {key} is inconsistent')
            require_entitlements(capabilities, required_capabilities, extension.name)
            demand(set(capabilities) == set(required_capabilities),
                   f'{extension.name} unexpectedly requests capabilities beyond its three memory/debug keys')
        identifiers[extension.name] = expected_identifier
    return identifiers


def command_output(*args: str) -> str:
    try:
        return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT)
    except (OSError, subprocess.CalledProcessError) as exc:
        output = getattr(exc, 'output', '')
        raise ValidationError(f'Command failed: {" ".join(args)}\n{output}') from exc


def find_ipa() -> Path:
    candidates = sorted((ROOT / 'dist').glob('*.ipa'))
    demand(len(candidates) == 1, f'Expected exactly one IPA in dist/, found {len(candidates)}')
    return candidates[0]


def validate_core_identity(
    core_data: bytes, identity_path: Path, expected_host_commit: str,
) -> dict:
    demand(identity_path.is_file(), f'RPCS3 Core artifact identity missing: {identity_path}')
    identity = json.loads(identity_path.read_text())
    demand(isinstance(identity, dict), 'RPCS3 Core identity must be a JSON object')
    manifest = json.loads(CORE_MANIFEST.read_text())
    patch_sha = hashlib.sha256(CORE_PATCH.read_bytes()).hexdigest()
    demand(patch_sha == manifest['patch_sha256'], 'RPCS3 canonical source patch changed')
    host_source = CORE_HOST_ABI.read_text()
    match = re.search(r'\bkExpectedAbi\s*=\s*(\d+)\s*;', host_source)
    demand(match is not None, 'Cannot identify RPCS3 host ABI version')
    expected_abi = int(match.group(1))
    actual_sha = hashlib.sha256(core_data).hexdigest()
    expected = {
        'schema_version': 1,
        'repository': 'https://github.com/TarbleFR/RewindBox',
        'host_commit': expected_host_commit,
        'source_commit': manifest['upstream_commit'],
        'source_patch_sha256': patch_sha,
        'abi_version': expected_abi,
        'neoswap_relay_abi': 1,
        'architectures': ['arm64'],
        'sha256': actual_sha,
        'lifecycle_marker': CORE_LIFECYCLE_MARKER,
        'allocator_marker': CORE_ALLOCATOR_MARKER,
        'device_runtime_tested': False,
    }
    for key, value in expected.items():
        demand(type(identity.get(key)) is type(value) and identity.get(key) == value,
               f'RPCS3 Core identity mismatch for {key}: expected {value!r}, '
               f'got {identity.get(key)!r}')
    return identity


def validate_ipa(
    ipa: Path, build_number: str, commit: str,
    core_identity: Path | None = None, core_host_commit: str | None = None,
    core_run_id: str | None = None,
) -> dict:
    demand(ipa.is_file() and ipa.stat().st_size > 0, f'IPA missing or empty: {ipa}')
    demand(zipfile.is_zipfile(ipa), f'IPA is not a ZIP archive: {ipa}')

    with tempfile.TemporaryDirectory(prefix='neostation-rpcs3-ipa-') as temp:
        root = Path(temp)
        with zipfile.ZipFile(ipa) as archive:
            safe_members(archive)
            demand(len(archive.namelist()) == len(set(archive.namelist())),
                   'IPA contains duplicate ZIP members')
            unzip_bin = Path('/usr/bin/unzip')
            if unzip_bin.is_file():
                subprocess.run([str(unzip_bin), '-q', str(ipa), '-d', str(root)], check=True)
            else:
                bad = archive.testzip()
                demand(bad is None, f'Corrupt IPA member: {bad}')
                archive.extractall(root)

        payload = root / 'Payload'
        apps = [path for path in payload.glob('*.app') if path.is_dir()]
        demand(len(apps) == 1, f'Expected exactly one application in Payload, found {len(apps)}')
        app = apps[0]
        demand(sorted(path for path in root.rglob('*.app') if path.is_dir()) == [app],
               'A second installable application was packaged with NeoStation')

        info_path = app / 'Info.plist'
        demand(info_path.is_file(), 'Packaged app has no Info.plist')
        info = plistlib.loads(info_path.read_bytes())
        icon_report = validate_springboard_icons(app, info)
        actual_build = str(info.get('CFBundleVersion', ''))
        demand(actual_build == str(build_number),
               f'Wrong CFBundleVersion: expected {build_number}, got {actual_build or "<missing>"}')

        executable_name = str(info.get('CFBundleExecutable', ''))
        demand(executable_name, 'CFBundleExecutable is missing')
        executable = app / executable_name
        demand(executable.is_file() and executable.stat().st_size > 0,
               f'Packaged app executable missing: {executable_name}')

        core = app / 'Frameworks' / CORE_NAME
        demand(core.is_file(), f'Packaged RPCS3 core missing: Frameworks/{CORE_NAME}')
        demand(core.stat().st_size >= 60_000_000,
               f'Packaged RPCS3 core is unexpectedly small: {core.stat().st_size} bytes')
        core_data = core.read_bytes()
        actual_core_sha = hashlib.sha256(core_data).hexdigest()
        demand(core_identity is not None and core_host_commit is not None and core_run_id is not None,
               'RPCS3 Core provenance arguments are required for the packaged IPA')
        identity = validate_core_identity(core_data, core_identity, core_host_commit)
        demand(core_run_id.isdecimal() and int(core_run_id) > 0,
               'RPCS3 Core artifact run ID must be a positive decimal integer')
        for marker in CORE_MARKERS:
            demand(marker in core_data, f'RPCS3 Core marker missing: {marker!r}')
        for retired in (
            b'NEOSTATION_BUILD295_FIXED_JIT_RESERVATION_V1',
            b'NEOSTATION_BUILD302_RESERVED_STARTUP_V1',
            b'NEOSTATION_BUILD303_RESTARTABLE_LIFECYCLE_V1',
        ):
            demand(retired not in core_data, f'Retired RPCS3 Core layer present: {retired!r}')
        try:
            validate_core(core_data)
            passive_report = validate_passive_dlopen(core_data)
        except (ValueError, PassiveValidationError) as exc:
            raise ValidationError(f'RPCS3 Core Mach-O validation failed: {exc}') from exc
        # The passive validator has its own exception type: never allow a
        # report without a successful initializer audit to enter the IPA.
        demand(passive_report['forbiddenReachability'] is False,
               'RPCS3 Core dyld initializer can reach JIT setup')

        symbols = command_output('nm', '-g', str(core))
        missing_symbols = [symbol for symbol in REQUIRED_CORE_SYMBOLS if f' {symbol}' not in symbols]
        demand(not missing_symbols,
               'Packaged RPCS3 core is missing exports: ' + ', '.join(missing_symbols))
        forbidden_symbols = [symbol for symbol in FORBIDDEN_CORE_SYMBOLS if f' {symbol}' in symbols]
        demand(not forbidden_symbols,
               'Packaged RPCS3 core still exports retired host-reservation ABI: ' + ', '.join(forbidden_symbols))

        # The core must stay dormant until the bridge explicitly dlopens it.
        # A normal Mach-O dependency would make app startup load the huge core
        # and reintroduce the launch/JIT lifetime regression fixed previously.
        macho_candidates = []
        for candidate in app.rglob('*'):
            if not candidate.is_file() or candidate.suffix in ('.png', '.jpg', '.json', '.plist', '.txt', '.nib', '.storyboardc', '.car', '.ttf', '.otf', '.strings', '.zip'):
                continue
            with candidate.open('rb') as handle:
                if handle.read(4) in MACHO_MAGICS:
                    macho_candidates.append(candidate)

        def check_macho(candidate: Path) -> None:
            reject_vpn_entitlements(
                embedded_entitlements(core_data if candidate == core else candidate.read_bytes()),
                str(candidate.relative_to(app)),
            )
            if candidate == core:
                return
            deps = command_output('otool', '-L', str(candidate))
            demand(CORE_NAME not in deps,
                   f'{candidate.relative_to(app)} links RPCS3 eagerly instead of lazy-loading it')

        with ThreadPoolExecutor(max_workers=min(8, os.cpu_count() or 4)) as pool:
            for _ in pool.map(check_macho, macho_candidates):
                pass

        entitlements = embedded_entitlements(executable.read_bytes())
        require_runtime_entitlements(entitlements)
        reject_vpn_entitlements(entitlements, 'NeoStation')

        helper_identifiers = validate_helper_bundles(app, info, root)

        actual_head = command_output('git', '-C', str(ROOT), 'rev-parse', 'HEAD').strip()
        demand(actual_head == commit,
               f'Validator checkout mismatch: expected {commit}, got {actual_head}')

        return {
            'ipa': ipa.name,
            'bytes': ipa.stat().st_size,
            'buildNumber': actual_build,
            'commit': commit,
            'bundleIdentifier': str(info.get('CFBundleIdentifier', '')),
            'rpcS3CoreBytes': core.stat().st_size,
            'rpcS3MemoryPolicy': {
                'allocator': 'Core-owned atomic non-overwriting reservation',
                'reservationOwner': 'RPCS3 Core',
                'fixedHostReservation': False,
            },
            'deviceRuntimeTested': False,
            'neoSwapDonorRequestedEntitlements': dict(REQUIRED_DONOR_ENTITLEMENTS),
            'neoSwapDonorBundleIdentifiers': {
                name: helper_identifiers[name] for name in DONOR_CONTRACTS
            },
            'neoSwapDonorEffectiveDeviceProfileValidated': False,
            'neoSwapRelayRequestedEntitlements': dict(REQUIRED_RELAY_ENTITLEMENTS),
            'neoSwapRelayBundleIdentifiers': {
                name: helper_identifiers[name] for name in RELAY_CONTRACTS
            },
            'neoSwapRelayEffectiveDeviceProfileValidated': False,
            'neoSwapRelayResidentMemoryValidated': False,
            'neoSwapDonorMultipleInstancesRequested': True,
            'rpcS3RequiredSymbols': list(REQUIRED_CORE_SYMBOLS),
            'rpcS3ForbiddenLoadTimeImports': list(FORBIDDEN_UNDEFINED_SYMBOLS),
            'rpcS3LoadTimeImportsValidated': True,
            'rpcS3CoreSha256': actual_core_sha,
            'rpcS3CoreBaseline': 'Build266-compatible passive Core artifact',
            'rpcS3CoreIdentity': identity,
            'rpcS3CoreRunId': int(core_run_id),
            'rpcS3PassiveDlopen': passive_report,
            'runtimeEntitlements': {
                key: entitlements.get(key) for key in REQUIRED_RUNTIME_ENTITLEMENTS
            },
            'jitHelperBundleIdentifiers': helper_identifiers,
            'embeddedPacketTunnelPresent': False,
            'networkExtensionEntitlementPresent': False,
            'lazyLoadValidated': True,
            'springBoardIcons': icon_report,
        }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--build-number', required=True)
    parser.add_argument('--commit', required=True)
    parser.add_argument('--ipa', type=Path)
    parser.add_argument('--core-identity', type=Path, required=True)
    parser.add_argument('--core-host-commit', required=True)
    parser.add_argument('--core-run-id', required=True)
    args = parser.parse_args()

    ipa = args.ipa or find_ipa()
    try:
        report = validate_ipa(
            ipa, args.build_number, args.commit,
            args.core_identity, args.core_host_commit, args.core_run_id,
        )
    except (ValidationError, DistributionError, ValueError, plistlib.InvalidFileException) as exc:
        raise SystemExit(f'RPCS3 IPA validation failed: {exc}') from exc

    report_path = ROOT / 'dist' / 'rpcs3-ipa-validation.json'
    report_path.write_text(json.dumps(report, indent=2, sort_keys=True) + '\n')
    print(json.dumps(report, indent=2, sort_keys=True))
    print('RPCS3 final IPA validation passed.')


if __name__ == '__main__':
    main()
