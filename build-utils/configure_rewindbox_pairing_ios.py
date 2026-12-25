#!/usr/bin/env python3
"""Configure iOS host Info.plist entries for RewindBox on-device Remote Pairing.

Idempotent. Preserves NeoPlay and all existing emulator Info.plist capabilities.
Only modifies the main Runner app Info.plist (never JIT helper .appex bundles).
"""
from __future__ import annotations

import argparse
import plistlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BONJOUR_SERVICES = (
    "_remotepairing-pairable-host._tcp",
    "_rewindboxpairprobe._tcp",
)
BG_TASK_ID = "$(PRODUCT_BUNDLE_IDENTIFIER).pairing"
BACKGROUND_MODES = ("audio",)


def configure(ios: Path) -> None:
    info_path = ios / "Runner" / "Info.plist"
    if not info_path.is_file():
        raise FileNotFoundError(f"Missing Runner Info.plist: {info_path}")
    info = plistlib.loads(info_path.read_bytes())

    bonjour = info.get("NSBonjourServices", [])
    if not isinstance(bonjour, list):
        raise ValueError("NSBonjourServices must be an array")
    info["NSBonjourServices"] = list(dict.fromkeys([*bonjour, *BONJOUR_SERVICES]))

    bg_ids = info.get("BGTaskSchedulerPermittedIdentifiers", [])
    if not isinstance(bg_ids, list):
        raise ValueError("BGTaskSchedulerPermittedIdentifiers must be an array")
    info["BGTaskSchedulerPermittedIdentifiers"] = list(dict.fromkeys([*bg_ids, BG_TASK_ID]))

    bg_modes = info.get("UIBackgroundModes", [])
    if not isinstance(bg_modes, list):
        raise ValueError("UIBackgroundModes must be an array")
    info["UIBackgroundModes"] = list(dict.fromkeys([*bg_modes, *BACKGROUND_MODES]))

    if not str(info.get("NSLocalNetworkUsageDescription", "")).strip():
        info["NSLocalNetworkUsageDescription"] = (
            "RewindBox uses the local network to complete on-device pairing with iOS Settings "
            "and to reach local services."
        )

    rendered = plistlib.dumps(info, sort_keys=False)
    if rendered != info_path.read_bytes():
        info_path.write_bytes(rendered)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--ios", type=Path, default=ROOT / "ios")
    args = parser.parse_args()
    configure(args.ios)
    print("RewindBox on-device pairing Info.plist entries configured; existing entries preserved.")


if __name__ == "__main__":
    main()
