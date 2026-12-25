#!/usr/bin/env python3
"""Verify configure_rewindbox_pairing_ios.py preserves NeoPlay entries and is idempotent."""
from __future__ import annotations

import plistlib
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "build-utils"))

import configure_rewindbox_pairing_ios as cfg  # noqa: E402


class RewindBoxPairingIosConfigTest(unittest.TestCase):
    def test_adds_pairing_entries_idempotently_and_preserves_neoplay(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            ios = Path(tmp) / "ios"
            info_path = ios / "Runner" / "Info.plist"
            info_path.parent.mkdir(parents=True)
            initial = {
                "CFBundleIdentifier": "com.neogamelab.neostation",
                "NSBonjourServices": ["_neoplay._tcp", "_googlecast._tcp"],
                "NSLocalNetworkUsageDescription": "NeoPlay discovery",
                "UIBackgroundModes": ["fetch"],
            }
            info_path.write_bytes(plistlib.dumps(initial, sort_keys=False))

            cfg.configure(ios)
            first_bytes = info_path.read_bytes()
            after = plistlib.loads(first_bytes)

            self.assertEqual(
                after["NSBonjourServices"],
                [
                    "_neoplay._tcp",
                    "_googlecast._tcp",
                    "_remotepairing-pairable-host._tcp",
                    "_rewindboxpairprobe._tcp",
                ],
            )
            self.assertEqual(
                after["BGTaskSchedulerPermittedIdentifiers"],
                ["$(PRODUCT_BUNDLE_IDENTIFIER).pairing"],
            )
            self.assertEqual(after["UIBackgroundModes"], ["fetch", "audio"])
            self.assertEqual(after["NSLocalNetworkUsageDescription"], "NeoPlay discovery")

            # Idempotency check
            cfg.configure(ios)
            self.assertEqual(info_path.read_bytes(), first_bytes)

    def test_sets_fallback_local_network_description_when_missing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            ios = Path(tmp) / "ios"
            info_path = ios / "Runner" / "Info.plist"
            info_path.parent.mkdir(parents=True)
            info_path.write_bytes(plistlib.dumps({}, sort_keys=False))

            cfg.configure(ios)
            after = plistlib.loads(info_path.read_bytes())
            self.assertTrue(after.get("NSLocalNetworkUsageDescription"))
            self.assertEqual(len(after["NSBonjourServices"]), 2)


if __name__ == "__main__":
    unittest.main()
