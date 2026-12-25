#!/usr/bin/env python3
"""Build or install RewindBoxPairingFFI.xcframework for iOS (arm64).

Compiles the pure-Rust crate native/rewindbox-pairing-ffi (MIT idevice + tokio
+ socket2) into a static library wrapped as an XCFramework for stikjit_bridge.
Run on macOS with Xcode and Rust 1.94.0 (target aarch64-apple-ios).
"""
from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CRATE = ROOT / "native" / "rewindbox-pairing-ffi"
HEADERS = CRATE / "include"
OUTPUT_DIR = ROOT / "build" / "rewindbox-pairing-ffi"
OUTPUT_XCFRAMEWORK = OUTPUT_DIR / "RewindBoxPairingFFI.xcframework"
TARGET_XCFRAMEWORK = (
    ROOT / "packages" / "stikjit_bridge" / "ios" / "Frameworks" / "RewindBoxPairingFFI.xcframework"
)
MARKER = b"REWINDBOX_ON_DEVICE_PAIRING_V1"
TARGET = "aarch64-apple-ios"
MIN_IOS = "17.4"


def verify_xcframework(xcframework: Path) -> None:
    if not xcframework.is_dir():
        raise SystemExit(f"Missing XCFramework: {xcframework}")
    libs = list(xcframework.rglob("librewindbox_pairing_ffi.a"))
    if not libs:
        raise SystemExit(f"Missing librewindbox_pairing_ffi.a in {xcframework}")
    for lib in libs:
        data = lib.read_bytes()
        if MARKER not in data:
            raise SystemExit(f"Missing version marker {MARKER.decode()} in {lib}")
    headers = list(xcframework.rglob("rewindbox_pairing_ffi.h"))
    if not headers:
        raise SystemExit(f"Missing rewindbox_pairing_ffi.h in {xcframework}")
    print(f"PASS: verified {xcframework} ({len(libs)} archive(s), marker present)")


def install_xcframework(xcframework: Path) -> None:
    verify_xcframework(xcframework)
    TARGET_XCFRAMEWORK.parent.mkdir(parents=True, exist_ok=True)
    if TARGET_XCFRAMEWORK.exists():
        shutil.rmtree(TARGET_XCFRAMEWORK)
    shutil.copytree(xcframework, TARGET_XCFRAMEWORK)
    verify_xcframework(TARGET_XCFRAMEWORK)
    print(f"Installed {TARGET_XCFRAMEWORK}")


def build_xcframework() -> None:
    if sys.platform != "darwin":
        raise SystemExit("Building RewindBoxPairingFFI.xcframework requires macOS/Xcode")
    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
    sdk_path = subprocess.check_output(
        ["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], text=True
    ).strip()
    env = dict(os.environ)
    env["IPHONEOS_DEPLOYMENT_TARGET"] = MIN_IOS
    env["SDKROOT"] = sdk_path
    env["RUSTFLAGS"] = (env.get("RUSTFLAGS", "") + " -C link-arg=-mios-version-min=" + MIN_IOS).strip()

    subprocess.run(
        [
            "cargo",
            "build",
            "--release",
            "--target",
            TARGET,
            "--manifest-path",
            str(CRATE / "Cargo.toml"),
        ],
        cwd=ROOT,
        env=env,
        check=True,
    )

    static_lib = CRATE / "target" / TARGET / "release" / "librewindbox_pairing_ffi.a"
    if not static_lib.is_file():
        raise SystemExit(f"Expected static library not found: {static_lib}")
    if MARKER not in static_lib.read_bytes():
        raise SystemExit(f"Built library is missing marker {MARKER.decode()}: {static_lib}")

    if OUTPUT_XCFRAMEWORK.exists():
        shutil.rmtree(OUTPUT_XCFRAMEWORK)
    subprocess.run(
        [
            "xcodebuild",
            "-create-xcframework",
            "-library",
            str(static_lib),
            "-headers",
            str(HEADERS),
            "-output",
            str(OUTPUT_XCFRAMEWORK),
        ],
        cwd=ROOT,
        check=True,
    )
    install_xcframework(OUTPUT_XCFRAMEWORK)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--install-only",
        type=Path,
        default=None,
        help="Verify and install an existing RewindBoxPairingFFI.xcframework instead of building.",
    )
    args = parser.parse_args()
    if args.install_only is not None:
        install_xcframework(args.install_only)
    else:
        build_xcframework()


if __name__ == "__main__":
    main()
