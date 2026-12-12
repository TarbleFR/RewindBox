# RewindBox

A personal game library for iPhone and iPad. Browse your collection by console,
open a manual or pick up a saved game, all in one app.

[Latest release](https://github.com/TarbleFR/RewindBox/releases/latest) · [Installation](#requirements-and-installation) · [Support](https://github.com/TarbleFR/RewindBox/issues) · [Credits and licenses](docs/LEGAL_AND_CREDITS.md#engine-licenses)

<p align="center">
  <img src="assets/readme/rewindbox-banner.png" alt="RewindBox iOS by TarbleFR" width="760">
</p>

RewindBox is an independent iOS and iPadOS fork of
[NeoStation](https://github.com/misobadev/neostation-frontend), maintained by
[@TarbleFR](https://github.com/TarbleFR).

## Library

- Organize games by console and browse covers, screenshots and PDF manuals.
- Choose touch layouts for portrait and landscape, or connect a controller.
- Keep settings for individual games and use RetroAchievements where supported.
- Read your own books and comics in EPUB, PDF, CBZ or TXT format.

[Controller skins](docs/SKINS.md) · [Release notes](https://github.com/TarbleFR/RewindBox/releases)

## Systems

This list describes the [development version](https://github.com/TarbleFR/RewindBox/tree/2911edea89dce8398519c69daa20db343ab49dfa).
See the [release notes](https://github.com/TarbleFR/RewindBox/releases/latest) for the systems included in the public download.

<details>
<summary>Systems and emulators</summary>

A **+** marks an emulator enhanced by RewindBox.
These names are local to RewindBox. The original projects retain their own
names, credits and licenses.

| System | Emulator |
| --- | --- |
| NES | Nestopia, Mesen |
| Nintendo 64 | Mupen64Plus + |
| Nintendo DS | DeSmuME + |
| Nintendo 3DS | Azahar + |
| GameCube and Wii | Dolphin + |
| Nintendo Switch | MeloNX + |
| Nintendo Switch 2 | S2Arm + · **Experimental** |
| PlayStation | Beetle PSX + |
| PlayStation 2 | ARMSX2 |
| PlayStation 3 | RPCS3 + |
| PSP | PPSSPP 2.0 |
| Xbox 360 | XeniOS |

The [Libretro inventory](https://github.com/TarbleFR/RewindBox/blob/2911edea89dce8398519c69daa20db343ab49dfa/assets/legal/libretro/LIBRETRO_CORES.md) covers the
full set of 35 cores, including additional handheld, arcade and home systems.
Some systems have both a native Metal renderer and a Libretro core.

</details>

## Requirements and installation

You need iOS or iPadOS 18 or later, a compatible signing method and your own
games and required system files. Individual engines may require a newer OS.
RewindBox supplies no commercial games, proprietary firmware, BIOS files or keys.

1. Download the IPA from the [latest official release](https://github.com/TarbleFR/RewindBox/releases/latest).
2. Sign and install it with a compatible tool such as [SideStore](https://sidestore.io/).
3. Open the Consoles tab, choose your systems and import your files.

For updates in SideStore or AltStore Classic, add the [RewindBox source](https://raw.githubusercontent.com/TarbleFR/RewindBox/main/source.json).

```text
https://raw.githubusercontent.com/TarbleFR/RewindBox/main/source.json
```

<details>
<summary>System files, JIT and storage</summary>

### BIOS, saves and storage

Use **Settings → Tools → BIOS checker** to see which files are required.
For Libretro, keep the expected filenames and subfolders under
**Files → On My iPhone or iPad → RewindBox → Libretro → System**.
Use the dedicated importers for 3DS system files, PS2 BIOS and PS3 firmware.
Back up game saves before replacing files. Save states depend on the emulator.

Some engines require JIT, Developer Mode, a valid pairing file and compatible
signing entitlements. Follow the in-app setup for the selected engine. Where
LocalDevVPN is required, install and activate it separately. LiveContainer
is unsupported for embedded runtimes.

### NeoSwap

NeoSwap is an experimental memory feature for RPCS3. It manages allocations
across the app and helper processes using the device's existing RAM.
[Memory accounting](docs/neoswap-build441.md) · [Implementation notes](docs/rpcs3-neoswap-llvm-build444-audit.md)

</details>

## Credits and licenses

The original frontend is by **Miguel Soto (misobadev)**, **androosio**,
**ItsRetroPup** and the NeoStation contributors. RewindBox is independent of
the emulator projects and console manufacturers. Trademarks and third-party
artwork belong to their respective owners.

[Frontend license](LICENSE.md) · [Engine licenses and sources](docs/LEGAL_AND_CREDITS.md#engine-licenses) · [Notices](NOTICE.md) · [Name and logo](https://github.com/TarbleFR/RewindBox/blob/2911edea89dce8398519c69daa20db343ab49dfa/BRANDING.md)

Some cores have non-commercial licenses. The [license review](docs/LEGAL_AND_CREDITS.md#current-release-and-license-review)
lists outstanding source and permission questions.
See the [redistribution review](docs/SOURCE_RIGHTS_REVIEW_2026-10-18.md) and
[follow-up](docs/SOURCE_RIGHTS_FOLLOWUP_2026-10-18.md).

<details>
<summary>Artwork, community contributions and catalogs</summary>

Thanks to the emulator, Libretro, StikJIT, RetroAchievements, ScreenScraper,
GameDB, texture, skin, shader, reading library and memory research contributors.

### Unified cheats and patches

Compatible codes are matched to the game edition and start disabled.
The [catalog source register](docs/CHEAT_CATALOG_SOURCES.md) preserves the
authors, source links, license notices and status of all 51 historical entries.

[HD texture credits](docs/HD_TEXTURE_SOURCES_AND_CREDITS.md) · [Overlay credits](docs/OVERLAY_SOURCES_AND_CREDITS.md) · [Package sources](docs/PACKAGE_SOURCES_AND_LICENSES.md)

</details>

## Build from source

Use the tag for the release you want to inspect. The
[delivery recipe](docs/standard-delivery-recipe.md) explains how the build
combines source files with verified components.

<details>
<summary>Published example · 0.0.11 (Build 721)</summary>

```bash
git clone https://github.com/TarbleFR/RewindBox.git
cd RewindBox
git checkout 0.0.11
```

[Release 0.0.11](https://github.com/TarbleFR/RewindBox/releases/tag/0.0.11)
uses [source recorded as `cfb5642`](https://github.com/TarbleFR/RewindBox/tree/2eff04d0831c6b62f3b417182b18bcb96a65b33e),
Flutter 3.47.2 and Xcode 26.3. The internal app version is 0.0.8.
Use the [frozen manifest](https://github.com/TarbleFR/RewindBox/blob/2eff04d0831c6b62f3b417182b18bcb96a65b33e/build-utils/delivery/721.json)
with its [workflow](https://github.com/TarbleFR/RewindBox/blob/2eff04d0831c6b62f3b417182b18bcb96a65b33e/.github/workflows/standard-delivery.yml)
to identify the inputs and preparation steps. Forks may need to adapt the
repository-specific build checks described in [BRANDING.md](https://github.com/TarbleFR/RewindBox/blob/2911edea89dce8398519c69daa20db343ab49dfa/BRANDING.md).

[Download the 0.0.11 IPA](https://github.com/TarbleFR/RewindBox/releases/download/0.0.11/RewindBox-0.0.11.ipa) · [Changelog](docs/releases/0.0.11.md) · [Checksums](https://github.com/TarbleFR/RewindBox/releases/download/0.0.11/SHA256SUMS) · [Delivery receipt](docs/evidence/rewind721/delivery.json) · [Download verification](docs/evidence/release-0.0.11-public-download.json)

</details>

[Source access](https://github.com/TarbleFR/RewindBox/blob/2911edea89dce8398519c69daa20db343ab49dfa/docs/SOURCE_CODE_ACCESS.md) · [Documentation](https://github.com/TarbleFR/RewindBox/blob/2911edea89dce8398519c69daa20db343ab49dfa/docs/README.md)
