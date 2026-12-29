#!/usr/bin/env python3
"""Validate the LocalDevVPN-only NeoStation IPA distribution contract.

NeoStation ships as one application with three JIT helpers, one NeoSwap donor and one page relay.
The RemotePairing route is supplied by the separately installed LocalDevVPN;
the IPA must not contain a packet-tunnel extension or VPN entitlement.
"""
from __future__ import annotations

import argparse
import json
import plistlib
import struct
import tempfile
import zipfile
from pathlib import Path

from configure_neoswap_donor import DONOR_CONTRACTS, REQUIRED_DONOR_ENTITLEMENTS
from configure_neoswap_relay import RELAY_CONTRACTS, REQUIRED_RELAY_ENTITLEMENTS
from embed_rpcs3_host_entitlements import (
    FORBIDDEN_NETWORK_ENTITLEMENTS,
    embedded_entitlements,
    require_entitlements,
    require_runtime_entitlements,
)


EXPECTED_EXTENSIONS = {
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
    **DONOR_CONTRACTS,
    **RELAY_CONTRACTS,
}
# Engines packaged only with their identity file at the app root, written by the delivery step that embeds them
# (.github/diagnostics/standard_delivery.py engine_embed; docs/xenios-playlist.md). The file adds the engine's JIT
# helper to the closed extension set and requires its images; without it the expected sets are today's and the
# images are refused, so a build without the engine validates byte for byte as before.
XENIA_IDENTITY = 'Xenia-native-identity.json'
XENIA_EXTENSIONS = {
    'XeniaJITHelper.appex': {
        'bundleSuffix': '.xeniajithelper',
        'principalClass': 'XeniaJITRequestHandler',
        'marker': 'NeoStationXeniaJITHelper',
    },
}
# Since XeniOS 2.3.5 XeniaCore loads no Metal Shader Converter: the IPAs up to 896 also shipped
# Frameworks/libmetalirconverter.dylib beside it.
XENIA_IMAGES = ('Frameworks/XeniaCore.framework/XeniaCore',)
S2ARM_IDENTITY = 'S2Arm-native-identity.json'
S2ARM_EXTENSIONS = {
    'S2ArmJITHelper.appex': {
        'bundleSuffix': '.s2armjithelper',
        'principalClass': 'S2ArmJITRequestHandler',
        'marker': 'NeoStationS2ArmJITHelper',
    },
}
S2ARM_IMAGES = ('Frameworks/S2ArmEngine.framework/S2ArmEngine', 'Frameworks/NS2Pro.framework/NS2Pro')
# The libretro cores' JIT helper, compiled with the application only when the delivery manifest opts in
# (components.libretro.jitHelper; standard_delivery.py libretro-jit-helper writes the identity file). No image of its
# own beyond the helper: the cores belong to the retained libretro component.
LIBRETRO_JIT_IDENTITY = 'Libretro-JIT-helper-identity.json'
LIBRETRO_JIT_EXTENSIONS = {
    'LibretroJITHelper.appex': {
        'bundleSuffix': '.libretrojithelper',
        'principalClass': 'LibretroJITRequestHandler',
        'marker': 'NeoStationLibretroJITHelper',
    },
}
# Native Apple Metal Nintendo 3DS engine (AzaharMetalCore.framework, Azahar 2127.0-rc5).
# Reuses LibretroJITHelper.appex (no additional extension); ships Frameworks/AzaharMetalCore.framework/AzaharMetalCore.
AZAHAR_METAL_IDENTITY = 'AzaharMetal-native-identity.json'
AZAHAR_METAL_IMAGES = ('Frameworks/AzaharMetalCore.framework/AzaharMetalCore',)
# Native Apple Metal 3.0 PlayStation 1 engine (BeetleMetalCore.framework, Beetle PSX 10e4b0c6 + Lot 30).
# Reuses LibretroJITHelper.appex (no additional extension); ships Frameworks/BeetleMetalCore.framework/BeetleMetalCore.
BEETLE_METAL_IDENTITY = 'BeetleMetal-native-identity.json'
BEETLE_METAL_IMAGES = ('Frameworks/BeetleMetalCore.framework/BeetleMetalCore',)
# Native Apple Metal 4 Nintendo DS engine (DesmumeMetalCore.framework, DeSmuME 95b4d798 + AArch64 JIT).
# Reuses LibretroJITHelper.appex (no additional extension); ships Frameworks/DesmumeMetalCore.framework/DesmumeMetalCore.
DESMUME_METAL_IDENTITY = 'DesmumeMetal-native-identity.json'
DESMUME_METAL_IMAGES = ('Frameworks/DesmumeMetalCore.framework/DesmumeMetalCore',)
# Embedded Hinoki (Vita3K) PlayStation Vita engine (HinokiCore.framework + dedicated HinokiJITHelper.appex).
HINOKI_IDENTITY = 'Hinoki-native-identity.json'
HINOKI_EXTENSIONS = {
    'HinokiJITHelper.appex': {
        'bundleSuffix': '.hinokijithelper',
        'principalClass': 'HinokiJITRequestHandler',
        'marker': 'NeoStationHinokiJITHelper',
    },
}
HINOKI_IMAGES = ('Frameworks/HinokiCore.framework/HinokiCore',)
# Native Apple Metal 4 Nintendo 64 engine (MupenMetalCore.framework, Mupen64Plus-Next + GLideN64 Metal 4).
# Reuses LibretroJITHelper.appex (no additional extension); ships Frameworks/MupenMetalCore.framework/MupenMetalCore.
MUPEN_METAL_IDENTITY = 'MupenMetal-native-identity.json'
MUPEN_METAL_IMAGES = ('Frameworks/MupenMetalCore.framework/MupenMetalCore',)
IDENTITY_ENGINES = {XENIA_IDENTITY: (XENIA_EXTENSIONS, XENIA_IMAGES), S2ARM_IDENTITY: (S2ARM_EXTENSIONS, S2ARM_IMAGES),
                    LIBRETRO_JIT_IDENTITY: (LIBRETRO_JIT_EXTENSIONS, ()),
                    AZAHAR_METAL_IDENTITY: ({}, AZAHAR_METAL_IMAGES),
                    BEETLE_METAL_IDENTITY: ({}, BEETLE_METAL_IMAGES),
                    DESMUME_METAL_IDENTITY: ({}, DESMUME_METAL_IMAGES),
                    HINOKI_IDENTITY: (HINOKI_EXTENSIONS, HINOKI_IMAGES),
                    MUPEN_METAL_IDENTITY: ({}, MUPEN_METAL_IMAGES)}
PACKET_TUNNEL_EXTENSION_POINT = 'com.apple.networkextension.packet-tunnel'
SHARE_EXTENSION_POINT = 'com.apple.share-services'
DONOR_EXTENSION_POINT = 'com.apple.ar.viewer'
DONOR_XPC_SERVICE = {'ServiceType': 'Application', '_MultipleInstances': True, '_ProcessType': 'App'}
MACHO_MAGICS = {
    b'\xcf\xfa\xed\xfe',
    b'\xca\xfe\xba\xbe',
    b'\xca\xfe\xba\xbf',
}


class DistributionError(RuntimeError):
    pass


def demand(condition: bool, message: str) -> None:
    if not condition:
        raise DistributionError(message)


def identity_engine_helpers(present) -> tuple[dict, list[str]]:
    """(helpers to add to the closed extension set, problems) for the identity files at the app root.

    `present(relative)` says whether a regular file exists at that path under the app. An identity requires every
    image of its engine; an image without its identity is a problem too."""
    helpers, problems = {}, []
    for identity, (extensions, images) in IDENTITY_ENGINES.items():
        if present(identity):
            problems += [f'{identity} requires {image}' for image in images if not present(image)]
            helpers.update(extensions)
        else:
            problems += [f'{image} is packaged without {identity}' for image in images if present(image)]
    return helpers, problems


def load_plist(path: Path) -> dict:
    payload = plistlib.loads(path.read_bytes())
    demand(isinstance(payload, dict), f'Invalid property list: {path}')
    return payload


def require_arm64_executable(data: bytes, owner: str) -> None:
    """Require a real arm64 MH_EXECUTE slice, including its inner header."""
    demand(data[:4] in MACHO_MAGICS, f'Expected a Mach-O executable: {owner}')
    if data[:4] in (b'\xca\xfe\xba\xbe', b'\xca\xfe\xba\xbf'):
        demand(len(data) >= 8, f'{owner} has a truncated Mach-O architecture table')
        wide = data[:4] == b'\xca\xfe\xba\xbf'
        count = struct.unpack_from('>I', data, 4)[0]
        stride = 32 if wide else 20
        table_end = 8 + count * stride
        demand(0 < count <= 32 and table_end <= len(data),
               f'{owner} has an invalid Mach-O architecture table')
        arm64_slices = []
        ranges = []
        for index in range(count):
            position = 8 + index * stride
            cpu = struct.unpack_from('>I', data, position)[0]
            offset, size = struct.unpack_from('>QQ' if wide else '>II', data, position + 8)
            demand(offset >= table_end and size >= 32 and offset + size <= len(data),
                   f'{owner} has an invalid Mach-O architecture range')
            ranges.append((offset, offset + size))
            if cpu == 0x0100000C:  # CPU_TYPE_ARM64
                arm64_slices.append(data[offset:offset + size])
        ranges.sort()
        demand(all(previous[1] <= current[0]
                   for previous, current in zip(ranges, ranges[1:])),
               f'{owner} has overlapping Mach-O architecture ranges')
        demand(len(arm64_slices) == 1, f'{owner} must contain exactly one arm64 image')
        data = arm64_slices[0]
    demand(len(data) >= 32 and data[:4] == b'\xcf\xfa\xed\xfe',
           f'{owner} must contain a 64-bit Mach-O arm64 executable')
    cpu, _, filetype = struct.unpack_from('<III', data, 4)
    demand(cpu == 0x0100000C, f'{owner} executable is not arm64')
    demand(filetype == 2, f'{owner} arm64 image is not MH_EXECUTE')


def executable_entitlements(path: Path) -> dict:
    demand(path.is_file(), f'Executable is missing: {path}')
    data = path.read_bytes()
    demand(data[:4] in MACHO_MAGICS, f'Expected a Mach-O executable: {path}')
    return embedded_entitlements(data)


def reject_vpn_entitlements(entitlements: dict, owner: str) -> None:
    present = [key for key in FORBIDDEN_NETWORK_ENTITLEMENTS if key in entitlements]
    demand(
        not present,
        f'{owner} contains retired VPN entitlements: {", ".join(present)}',
    )


def validate(ipa: Path) -> dict:
    demand(ipa.is_file() and zipfile.is_zipfile(ipa), f'Invalid IPA: {ipa}')
    with tempfile.TemporaryDirectory(prefix='neostation-single-ipa-') as temp:
        root = Path(temp)
        with zipfile.ZipFile(ipa) as archive:
            demand(archive.testzip() is None, 'IPA ZIP CRC validation failed')
            names = archive.namelist()
            demand(len(names) == len(set(names)), 'IPA contains duplicate members')
            for member in archive.infolist():
                relative = Path(member.filename)
                demand(
                    not relative.is_absolute() and '..' not in relative.parts,
                    f'Unsafe IPA member: {member.filename}',
                )
            archive.extractall(root)

        payload = root / 'Payload'
        apps = sorted(path for path in payload.glob('*.app') if path.is_dir())
        demand(len(apps) == 1, 'The IPA must contain exactly one installable app')
        app = apps[0]
        all_apps = sorted(path for path in root.rglob('*.app') if path.is_dir())
        demand(
            all_apps == [app],
            'A second installable application was packaged with NeoStation',
        )

        extensions = sorted(path for path in root.rglob('*.appex') if path.is_dir())
        demand(
            all(path.parent == app / 'PlugIns' for path in extensions),
            'Every app extension must remain nested in NeoStation',
        )
        actual_extension_names = {path.name for path in extensions}
        expected_extensions = dict(EXPECTED_EXTENSIONS)
        if (app / 'MeloNX-native-identity.json').is_file():
            expected_extensions['MeloNXJITHelper.appex'] = {
                'bundleSuffix': '.melonxjithelper',
                'principalClass': 'MeloNXJITRequestHandler',
                'marker': 'NeoStationMeloNXJITHelper',
            }
            if 'ramDonorSource' in json.loads((app / 'MeloNX-native-identity.json').read_text()):
                expected_extensions['MeloNXRamDonor.appex'] = {
                    'bundleSuffix': '.melonxramdonor', 'principalClass': 'MLXRamDonorHandler',
                    'marker': 'RewindBoxMeloNXRamDonor',
                }
            for component in ('MeloNXCore', 'MeloNXMoltenVK', 'MeloNXSDL3', 'MeloNXAvCodec', 'MeloNXAvUtil', 'MeloNXJitSupport'):
                demand((app / f'Frameworks/{component}.framework/{component}').is_file(),
                       'MeloNX identity requires the complete private runtime: ' + component)
        engine_helpers, engine_problems = identity_engine_helpers(lambda relative: (app / relative).is_file())
        demand(not engine_problems, '; '.join(engine_problems))
        expected_extensions.update(engine_helpers)
        demand(
            actual_extension_names == set(expected_extensions),
            'Unexpected app-extension set: expected '
            f'{sorted(expected_extensions)}, got {sorted(actual_extension_names)}',
        )

        app_info = load_plist(app / 'Info.plist')
        app_identifier = str(app_info.get('CFBundleIdentifier', ''))
        demand(app_info.get('CFBundlePackageType') == 'APPL', 'Invalid host type')
        for key in ('CFBundleIdentifier', 'CFBundleVersion', 'CFBundleShortVersionString'):
            value = app_info.get(key)
            demand(isinstance(value, str) and bool(value.strip()) and '$(' not in value,
                   f'NeoStation has an invalid {key}')
        host_executable = app / str(app_info.get('CFBundleExecutable', ''))
        host_entitlements = executable_entitlements(host_executable)
        require_runtime_entitlements(host_entitlements)
        reject_vpn_entitlements(host_entitlements, 'NeoStation')

        extension_reports = []
        for extension in extensions:
            contract = expected_extensions[extension.name]
            info = load_plist(extension / 'Info.plist')
            is_donor = extension.name in DONOR_CONTRACTS
            is_relay = extension.name in RELAY_CONTRACTS
            is_melonx_donor = extension.name == 'MeloNXRamDonor.appex'
            extension_identifier = str(info.get('CFBundleIdentifier', ''))
            metadata = info.get('NSExtension', {})
            demand(isinstance(metadata, dict), f'{extension.name} extension metadata is invalid')
            extension_point = metadata.get('NSExtensionPointIdentifier')
            principal = metadata.get('NSExtensionPrincipalClass')
            demand(info.get('CFBundlePackageType') == 'XPC!',
                   f'{extension.name} has an invalid package type')
            demand(
                extension_identifier == app_identifier + contract['bundleSuffix'],
                f'{extension.name} bundle identifier is inconsistent',
            )
            demand(
                info.get('CFBundleVersion') == app_info.get('CFBundleVersion'),
                f'{extension.name} and NeoStation have different build numbers',
            )
            demand(
                info.get('CFBundleShortVersionString') == app_info.get('CFBundleShortVersionString'),
                f'{extension.name} and NeoStation have different marketing versions',
            )
            demand(
                extension_point == (DONOR_EXTENSION_POINT if (is_donor or is_relay or is_melonx_donor) else SHARE_EXTENSION_POINT),
                f'{extension.name} has an unexpected extension point: '
                f'{extension_point!r}',
            )
            demand(
                extension_point != PACKET_TUNNEL_EXTENSION_POINT,
                f'{extension.name} is a forbidden packet-tunnel provider',
            )
            demand(
                principal == contract['principalClass'],
                f'{extension.name} principal class is inconsistent',
            )
            demand(info.get(contract['marker']) == '1',
                   f'{extension.name} identity marker is missing')
            if is_melonx_donor:
                demand(info.get('CFBundleExecutable') == 'MeloNXRamDonor' and info.get('MinimumOSVersion') == '18.0', 'Invalid MeloNX donor executable/deployment')
                demand(info.get('XPCService') == DONOR_XPC_SERVICE, 'Invalid MeloNX donor multiple-instance metadata')
                for key in ['NSExtensionContextClass','NSExtensionContextHostClass']:
                    demand(metadata.get(key) == 'NSExtensionContext', 'Invalid MeloNX donor context')
                demand(metadata.get('NSExtensionAttributes') == {'NSExtensionActivationRule':'FALSEPREDICATE'}, 'Invalid MeloNX donor activation rule')
            if is_donor:
                donor_index = info.get('NeoStationNeoSwapDonorIndex')
                demand(isinstance(donor_index, str) and donor_index == contract['index'],
                       f'{extension.name} donor index is inconsistent')
            if is_donor or is_relay:
                demand(info.get('CFBundleExecutable') == extension.name.removesuffix('.appex'),
                       f'{extension.name} executable name is inconsistent')
                demand(info.get('MinimumOSVersion') == ('18.0' if is_relay else '17.4'),
                       f'{extension.name} minimum iOS version is inconsistent')
                service = info.get('XPCService')
                demand(isinstance(service, dict) and service == DONOR_XPC_SERVICE and
                       service.get('_MultipleInstances') is True,
                       f'{extension.name} multiple-instance metadata is inconsistent')
                for key, expected in (('NSExtensionContextClass', 'NeoSwapPageRelayContext' if is_relay else 'NeoSwapDonorContext'),
                                  ('NSExtensionContextHostClass', 'NSExtensionContext')):
                    demand(metadata.get(key) == expected,
                           f'{extension.name} {key} is inconsistent')
                attributes = metadata.get('NSExtensionAttributes', {})
                demand(isinstance(attributes, dict) and
                       set(attributes) == {'NSExtensionActivationRule'} and
                       attributes.get('NSExtensionActivationRule') == 'FALSEPREDICATE',
                       f'{extension.name} activation rule is inconsistent')
            extension_executable = extension / str(info.get('CFBundleExecutable', ''))
            extension_entitlements = executable_entitlements(extension_executable)
            reject_vpn_entitlements(extension_entitlements, extension.name)
            if is_melonx_donor:
                require_arm64_executable(extension_executable.read_bytes(),extension.name)
                demand(not extension_entitlements,'MeloNX donor entitlements differ from audited upstream')
            if is_donor or is_relay:
                required_capabilities = REQUIRED_RELAY_ENTITLEMENTS if is_relay else REQUIRED_DONOR_ENTITLEMENTS
                require_arm64_executable(extension_executable.read_bytes(), extension.name)
                require_entitlements(extension_entitlements, required_capabilities,
                                     extension.name.removesuffix('.appex'))
                unexpected = set(extension_entitlements) - set(required_capabilities)
                demand(not unexpected,
                       extension.name + ' has unexpected embedded entitlements: ' +
                       ', '.join(sorted(unexpected)))
            extension_reports.append({
                'bundle': extension.name,
                'bundleIdentifier': extension_identifier,
                'extensionPoint': extension_point,
            })

        # Defense in depth: reject a VPN entitlement hidden in any additional
        # Mach-O image, even when the bundle layout itself looks correct.
        scanned_images = 0
        for candidate in app.rglob('*'):
            if not candidate.is_file():
                continue
            with candidate.open('rb') as stream:
                magic = stream.read(4)
            if magic not in MACHO_MAGICS:
                continue
            scanned_images += 1
            reject_vpn_entitlements(
                embedded_entitlements(candidate.read_bytes()),
                str(candidate.relative_to(app)),
            )

        return {
            'ipa': ipa.name,
            'installationUnits': 1,
            'hostBundleIdentifier': app_identifier,
            'embeddedExtensions': extension_reports,
            'embeddedPacketTunnelPresent': False,
            'networkExtensionEntitlementPresent': False,
            'externalJITTransport': 'LocalDevVPN',
            'userSignsOneIPA': True,
            # Embedded requests do not establish provisioning authorization,
            # an effective memory limit, or execution on an iPhone.
            'neoSwapDonorRequestedEntitlements': dict(REQUIRED_DONOR_ENTITLEMENTS),
            'neoSwapDonorCount': len(DONOR_CONTRACTS),
            'neoSwapRelayCount': len(RELAY_CONTRACTS),
            'neoSwapRelayRequestedEntitlements': dict(REQUIRED_RELAY_ENTITLEMENTS),
            'neoSwapRelayEffectiveDeviceProfileValidated': False,
            'neoSwapRelayResidentMemoryValidated': False,
            # Bundle metadata requests multiple instances; it does not prove
            # that iOS launched any distinct donor process.
            'neoSwapDonorProcessInstancesValidated': False,
            'neoSwapDonorEffectiveDeviceProfileValidated': False,
            'deviceRuntimeTested': False,
            'nestedSigningOrder': [
                *[
                    f'NeoStation.app/PlugIns/{name}'
                    for name in sorted(expected_extensions)
                ],
                'NeoStation.app',
            ],
            'machOImagesCheckedForVPNEntitlements': scanned_images,
        }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('ipa', type=Path)
    parser.add_argument('--report', type=Path)
    args = parser.parse_args()
    try:
        report = validate(args.ipa)
    except (DistributionError, ValueError, plistlib.InvalidFileException) as exc:
        raise SystemExit(f'Single-IPA validation failed: {exc}') from exc
    output = json.dumps(report, indent=2, sort_keys=True) + '\n'
    if args.report:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(output, encoding='utf-8')
    print(output, end='')


if __name__ == '__main__':
    main()
