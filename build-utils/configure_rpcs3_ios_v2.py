#!/usr/bin/env python3
"""Configure NeoStation for the lazy RPCS3 runtime and its required entitlements.

NeoStation's ABI-compatible RPCS3 Core carries the v0.9-era JIT backports and is still lazy-loaded, so it cannot crash NeoStation before a
PS3 action is requested. Once requested, however, the Core requires the same
host capabilities as the standalone RPCS3 IPA: get-task-allow, extended virtual
addressing and the increased memory limits. These are emitted into
Runner.entitlements and copied to NeoStation-signing.entitlements by the IPA
packager. The final device provisioning profile must explicitly authorize these
capabilities; merely requesting them in an unsigned IPA is not sufficient.
"""
from __future__ import annotations

import plistlib
import subprocess
import sys
from pathlib import Path

from configure_rpcs3_ios_v1 import (
    IOS,
    ROOT,
    RUNNER,
    configure_helper_files,
    configure_podfile,
    configure_xcode_project,
)

REQUIRED_RUNTIME_ENTITLEMENTS = {
    'get-task-allow': True,
    'com.apple.developer.kernel.extended-virtual-addressing': True,
    'com.apple.developer.kernel.increased-memory-limit': True,
    'com.apple.developer.kernel.increased-debugging-memory-limit': True,
}

RETIRED_VPN_ENTITLEMENTS = (
    'com.apple.developer.networking.networkextension',
    'com.apple.developer.networking.vpn.api',
)


def configure_runner_entitlements() -> None:
    path = RUNNER / 'Runner.entitlements'
    payload = plistlib.loads(path.read_bytes()) if path.is_file() else {}
    if not isinstance(payload, dict):
        raise SystemExit('Existing Runner entitlements are not a dictionary')
    # A generated iOS host can survive between local builds. Remove the retired
    # internal packet-tunnel capability instead of relying on a clean checkout.
    for entitlement in RETIRED_VPN_ENTITLEMENTS:
        payload.pop(entitlement, None)
    payload.update(REQUIRED_RUNTIME_ENTITLEMENTS)
    # Runner hosts every engine. Keep this optional signing request separate
    # from the JIT/memory requirements checked by individual engines.
    payload['com.apple.developer.sustained-execution'] = True
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(plistlib.dumps(payload, fmt=plistlib.FMT_XML, sort_keys=False))


def preserve_frontend_silent_mode_policy() -> None:
    """Keep video_player_avfoundation from upgrading the shared session.

    NeoStation owns the app-wide AVAudioSession and intentionally uses the
    `.ambient` category in the frontend so the hardware Ring/Silent switch is
    authoritative. video_player_avfoundation otherwise upgrades that shared
    session to `.playback` when a menu preview initializes, which makes menu
    audio bypass Silent Mode. The repository already carries the fail-closed
    compatibility patch; run and verify it here after Flutter has materialized
    the plugin sources and before the final Xcode build.
    """
    patcher = ROOT / 'build-utils/patch_ios_video_player_audio_session.py'
    if not patcher.is_file():
        raise SystemExit(f'iOS video-player audio policy patch is missing: {patcher}')
    subprocess.run([sys.executable, str(patcher)], cwd=ROOT, check=True)
    subprocess.run([sys.executable, str(patcher), '--check'], cwd=ROOT, check=True)


def main() -> None:
    if not (IOS / 'Runner.xcodeproj').is_dir():
        raise SystemExit('Generate the Flutter iOS host before configuring RPCS3')
    core = ROOT / 'packages/rpcs3_internal_bridge/ios/Frameworks/libRPCS3Core.dylib'
    if not core.is_file():
        raise SystemExit(f'RPCS3 Core has not been materialized: {core}')
    stik = ROOT / 'packages/stikjit_bridge/ios/Frameworks/StikJIT.xcframework/ios-arm64/StikJIT.framework/StikJIT'
    if not stik.is_file():
        raise SystemExit(f'StikJIT device framework missing: {stik}')

    preserve_frontend_silent_mode_policy()
    configure_helper_files()
    configure_podfile()
    configure_xcode_project()
    configure_runner_entitlements()
    print('Configured RPCS3 lazy runtime with required NeoStation JIT/memory entitlements.')


if __name__ == '__main__':
    main()
