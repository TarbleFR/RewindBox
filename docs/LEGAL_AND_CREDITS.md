# RewindBox — Legal, Licenses and Credits

This document is the central attribution and redistribution record for the
RewindBox fork. It supplements `LICENSE.md`, `NOTICE.md`, per-file SPDX
headers and the license files shipped by each upstream project.

Attribution does **not** imply endorsement by any upstream project, creator,
console manufacturer or trademark holder.

The [implementation follow-up](SOURCE_RIGHTS_FOLLOWUP_2026-10-18.md) withholds
Pokémon France pending permission and preserves overlay notices on new imports.
See [every engine and core's source evidence](EMBEDDED_RUNTIME_PROVENANCE.md)
and the [overlay creators and pinned sources](OVERLAY_SOURCES_AND_CREDITS.md).
Binary-source, funding and combined-license findings remain open.

## Engine licenses

The **+** suffix identifies editions adapted by RewindBox. The links refer to the
[development version](https://github.com/TarbleFR/RewindBox/tree/7ef067d2facbe37edd2554113d941921f23a3c17).
Check each [published release](https://github.com/TarbleFR/RewindBox/releases)
for the components it includes. Each project retains its own credits and terms.

| RewindBox name | Original projects and contributors | License texts and notices | Source records |
| --- | --- | --- | --- |
| Nestopia / Mesen | Nestopia, Libretro and M. Bibaud (Sour) | [Nestopia](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/libretro/nestopia-COPYING) · [Mesen](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/libretro/mesen-LICENSE) | [Nestopia](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/native/nestopia/source.json) · [Mesen](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/libretro/mesen-README.md) |
| Mupen64Plus + | Mupen64Plus-Next, GLideN64 and Libretro | [Core license](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/libretro/mupen64plus_next-LICENSE) | [Libretro](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/native/mupen64plus-next/source.json) |
| DeSmuME + | DeSmuME, Libretro and Patrick Herlihy (byte4byte) | [Core](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/libretro/desmume-license.txt) · [Combined build with JIT](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/NeoStation-GPL-3.0.txt) | [Core and JIT](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/native/desmume/source.json) |
| Azahar + | Azahar, Citra, Lime3DS, PabloMK7 and warmenhoven | [GPL-3.0 or later](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/docs/licenses/azahar/LICENSE.txt) · [Metal](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/azahar_metal/LICENSE.txt) · [Dependencies](https://github.com/TarbleFR/RewindBox/tree/7ef067d2facbe37edd2554113d941921f23a3c17/docs/licenses/azahar/externals) | [Metal](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/build-utils/azahar_metal/source.json) · [Libretro](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/native/azahar/source.json) · [Checksums](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/docs/licenses/azahar/license-sources.json) |
| Dolphin + | Dolphin team, OatmealDome and DolphiniOS contributors | [Dolphin](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/Dolphin-COPYING.txt) · [GPL-2.0 or later](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/engines/Dolphin-GPL-2.0-or-later.txt) | [Engine](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/build-utils/dolphin/core-pin.json) |
| MeloNX + | MeloNX, stossy11, Ryujinx, Ryubing, LibHac and Melo-Controller | [Root notice](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/melonx/MeloNX-Ryujinx-LICENSE.txt) · [Controller](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/melonx/Melo-Controller-LICENSE.txt) · [Conflicting declarations](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/melonx/SCOPE.md) | [Engine and controller](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/build-utils/melonx/source.json) · [Dependencies](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/melonx/MeloNX-THIRDPARTY.md) |
| S2Arm + · **Experimental** | S2Arm contributors and the authors named in the upstream notice | [Apache-2.0](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/docs/licenses/s2arm/S2Arm/LICENSE) · [NOTICE](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/docs/licenses/s2arm/S2Arm/NOTICE) · [Third parties](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/docs/licenses/s2arm/S2Arm/THIRD_PARTY_LICENSES.md) | [Engine](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/build-utils/s2arm/engine-pin.json) · [Notices and system data](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/docs/s2arm-legal-notices.md) |
| Beetle PSX + | Mednafen, Libretro, Paul Cercueil and GNU Lightning contributors | [Metal](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/beetle_metal/LICENSE.txt) · [Core](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/libretro/beetle_psx-COPYING) · [Lightrec and GNU Lightning](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/libretro/LIBRETRO_CORES.md#credits-and-license-texts) | [Metal](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/build-utils/beetle_metal/source.json) · [Libretro](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/native/beetle-psx/source.json) |
| ARMSX2 | ARMSX2 and PCSX2 contributors | [GPL-3.0](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/ARMSX2-GPL-3.0.txt) | [Engine](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/build-utils/armsx2/source.json) |
| RPCS3 + | RPCS3, XITRIX and ARMSX3 contributors | [GPL-2.0](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/RPCS3-GPL-2.0.txt) · [Additional notices](https://github.com/TarbleFR/RewindBox/tree/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/engines) | [Engine](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/build-utils/rpcs3/canonical-source.json) |
| PPSSPP 2.0 | Henrik Rydgård and PPSSPP contributors | [GPL-2.0 or later](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/libretro/ppsspp-LICENSE.TXT) · [2.0 dependencies](https://github.com/TarbleFR/RewindBox/tree/7ef067d2facbe37edd2554113d941921f23a3c17/docs/licenses/ppsspp-2.0) | [Libretro](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/native/ppsspp/source.json) · [Sources and checksums](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/docs/licenses/ppsspp-2.0/license-sources.json) |
| XeniOS | XeniOS, Xenia, Ben Vanik and contributors | [BSD-3-Clause](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/xenios/XeniOS-LICENSE.txt) · [Acknowledgements](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/xenios/XeniOS-Acknowledgements.json) | [Engine](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/build-utils/xenia/source.json) · [Notice sources](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/xenios/license-sources.json) |

The [Libretro inventory](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/libretro/LIBRETRO_CORES.md) covers all 35 cores.
The [modification record](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/RewindBox-MODIFICATIONS.md) includes
integration patches even where the display name stays unchanged.

Additional notices cover [FSR 1](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/native/beetle_metal/third_party/fsr1/LICENSE),
[SMAA](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/native/beetle_metal/third_party/smaa/LICENSE),
[rcheevos](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/packages/beetle_metal_internal_bridge/ios/ThirdParty/rcheevos/LICENSE)
and [StikJIT](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/StikJIT-MPL-2.0.txt) ([source](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/build-utils/stikjit/source.json)).
The Azahar and PPSSPP folders contain selected upstream notices. Refer to the
source records for file-specific terms and to the build record for inclusion.

Code from FAAD2 is copyright (c) Nero AG, www.nero.com

[Build 721 notice review and supplements](LICENSE_REVIEW_0.0.11.md) · [Package declarations](PACKAGE_SOURCES_AND_LICENSES.md) · [Artwork and audio](#artwork-and-audio)

## Current release and license review

See the [latest public release](https://github.com/TarbleFR/RewindBox/releases/latest)
for the current download. For [0.0.11 / Build 721](releases/0.0.11.md), see the
[delivery record](evidence/rewind721/delivery.json) and
[download verification](evidence/release-0.0.11-public-download.json).

The preceding release was [**0.0.10 / Build 559**](https://github.com/TarbleFR/RewindBox/releases/tag/0.0.10).
Its [delivery record](https://github.com/TarbleFR/RewindBox/blob/9e7bed794e71afde8817c6201cfdf4c72b1ae761/docs/evidence/rpcs3-cell559-delivery.json)
and recipe `fb0a80e7da6ecade04f0503a48ffaab507263dc4` identify that package.
The Build 530 source records below and the linked historical audits remain
release-specific and do not attest complete source or rights clearance for later builds.

The earlier published GitHub release remains available:
[**fix 0.0.9 / Build 530**](https://github.com/TarbleFR/RewindBox/releases/tag/0.0.9-fix.1),
with the [published IPA](https://github.com/TarbleFR/RewindBox/releases/download/0.0.9-fix.1/RewindBox-Build530.ipa).
Its [release-specific source and package manifest](RELEASE_0.0.9_FIX_1_SOURCE_MANIFEST.md)
identifies the compiled host revision, pinned native engines, successful
delivery run and known rights/provenance limits. The former
[`0.0.9` / Build 527](https://github.com/TarbleFR/RewindBox/releases/tag/0.0.9)
is a separate, preserved release.

Build 530 has a GitHub release title `fix 0.0.9` and an internal iOS
version field of **0.0.8**. The older [Build 480 source
record](RELEASE_0.0.8_SOURCE_MANIFEST.md) and
[21 October preparation review](RELEASE_NEXT_LICENSE_REVIEW.md) remain historical,
not claims about the current published binary. The
[Build 455 review](RELEASE_0.0.7_LICENSE_REVIEW.md) also remains historical.
Credit and license-text presence do **not** alone establish exact Corresponding
Source or rights clearance for every bundled binary.

The [second source-rights review, 18 October 2026](SOURCE_RIGHTS_REVIEW_2026-10-18.md)
also examines the development catalogue and the actual private Build 479 IPA.
It records unresolved permission, fundraising, source-correspondence and notice
preservation findings. This attribution record is not a statement that all
included material is cleared for redistribution.

**NeoSwap** is RewindBox's experimental memory-management integration for
the embedded RPCS3 workflow. Its guest-memory relay adapts a MIT-licensed
Guest Page Relay prototype (see [the preserved notice](../assets/legal/Guest-Page-Relay-MIT.txt)). Its relay, donor, file-backed and cold-data
mechanisms are described in the [README](../README.md#neoswap).
That description is not a claim to relicense RPCS3, borrowed libraries,
platform APIs or other contributors' code. NeoSwap does not create additional
physical memory or circumvent Apple's resource enforcement.

## RewindBox and the iOS fork

- **NeoStation** — original frontend/project by Miguel Soto / @misobadev, with
  @androosio, @ItsRetroPup and all upstream contributors.
  Source: https://github.com/misobadev/neostation-frontend
- **RewindBox** — iOS/iPadOS fork, native integrations and maintenance by
  @TarbleFR.
  Source: https://github.com/TarbleFR/RewindBox
- RewindBox's upstream notice is GPL-3.0-or-later. RewindBox preserves
  that attribution and does not claim authorship of upstream work.

## Embedded runtimes and native components

| Component | Authors / upstream | License / redistribution note |
| --- | --- | --- |
| **Embedded Libretro cores** | Libretro/RetroArch and the individual emulator authors in [the core inventory](../assets/legal/libretro/LIBRETRO_CORES.md) | All 35 Libretro cores in Build 530 keep their own license; public 0.0.8 / Build 480 contained 34. Mesen is the optional additional NES engine, licensed under GPLv3. |
| **Dolphin / DolphiniOS** | Dolphin Emulator contributors; OatmealDome and DolphiniOS contributors | Most original Dolphin code is GPL-2.0-or-later. The exact fork states the aggregate repository is GPLv3-compatible; per-file SPDX and `LICENSES/` remain authoritative. |
| **RPCS3 / XITRIX iOS fork** | RPCS3 contributors; XITRIX; upstream work credited by XITRIX including ARMSX3 and the iOS JIT community | The pinned XITRIX/rpcs3 source contains the RPCS3 GPL-2.0-only `LICENSE`. No relicensing by RewindBox is claimed. Preserve file-specific notices and third-party licenses. |
| **ARMSX2 / PCSX2** | ARMSX2 team and contributors; PCSX2 contributors | ARMSX2 distributes GPLv3 material and derives from PCSX2. Preserve the exact upstream notices and per-component licenses. |
| **ARMSX2 texture pack readers** | ARMSX2 team and contributors | Since Build 485, `IOS/TexturePackPaths.h` and `IOS/TexturePackTar.h` of the ARMSX2 tag `iOSv2.6.0` (`9d989ca9`) are copied unmodified into `packages/armsx2_internal_bridge/ios/Classes/upstream/` (GPL-3.0-or-later, SPDX headers kept; SHA-256 pinned in `build-utils/armsx2/upstream-files.json`) so HD texture packs install to the same paths as in ARMSX2. |
| **LZMA SDK (7-Zip)** | Igor Pavlov | Since Build 486, the 7z reader of the HD texture catalogue (`packages/neo_texture_catalog/ios/ThirdParty/lzma`, LZMA SDK 24.09) is compiled into that pod with hidden symbols. The LZMA SDK is placed in the public domain by its author; files are kept unmodified with their headers. |
| **libarchive 3.8.10 / BLAKE2** | Tim Kientzle, libarchive contributors and the original authors named in its file headers | The native RAR reader includes selected libarchive files under their individual permissive terms; the offered CC0 option is used for BLAKE2. The aggregate notice is preserved in `NeoTextureCatalog.bundle/libarchive-LICENSE.txt` and the new `Legal/Textures/` collection. |
| **ps2ktxpak catalogue metadata** | ps2ktxpak contributors | The MIT notice applies to the reused catalogue metadata. It does not license the separately authored texture archives. [Preserved notice](../assets/legal/textures/ps2ktxpak-MIT.txt). |
| **Rebuilt PPSSPP dependencies (Build 497)** | Henrik Rydgård and PPSSPP contributors; FFmpeg, Independent JPEG Group and the authors named in each dependency notice | The pinned source notice collection includes the original copyright statements, full license texts, IJG acknowledgment and exact source references. The FFmpeg build-template license discrepancy remains open. [Notice manifest](../assets/legal/ppsspp/license-sources.json) and [configuration record](../assets/legal/ppsspp/BUILD-LICENSE-RECORD.md). |
| **librashader** | Ronny Chan / SnowflakePowered and contributors | Native Metal shader chains used by ARMSX2 2.6. The pinned 0.12.0 C API declares MPL-2.0 OR GPL-3.0-only; preserve upstream notices. |
| **Dusklight** (earlier builds only) | TwilitRealm/Dusklight contributors; Twilight Princess decompilation community; Aurora and Borealis contributors | Removed from RewindBox on 20 October 2026, with the Ports playlist; no other Twilight Princess port replaces it (Dolphin runs the GameCube and Wii versions). Credit kept for the earlier builds that embedded it. Dusklight's root work is CC0-1.0; its dependencies retain their own licenses. |
| **KartPad / WiiCompiled** (earlier builds only) | KartPad by @chrissotraidis; WiiCompiled by @patchzyy | Removed from RewindBox on 19 October 2026: players build KartPad themselves as a separate app. Credit kept for the earlier builds that embedded it. KartPad-owned software and its WiiCompiled modifications are GPL-3.0-only where stated by KartPad; rights in game content are separate. |
| **StikJIT** | StikDebug / StikJIT contributors | MPL-2.0. Recipients of executable form must be informed how to obtain the covered source. |
| **Dawn, SDL, Aurora, Borealis** (earlier builds only) | Their respective projects and contributors | Runtime dependencies of the removed Dusklight and KartPad ports; their individual license files and notices apply to the earlier builds that embedded them. |

### Historical source identities used by the 0.0.1 binary

See [RELEASE_0.0.1_SOURCE_MANIFEST.md](RELEASE_0.0.1_SOURCE_MANIFEST.md). That
file records the exact RewindBox packaging commit, workflow artifact identity
and pinned upstream revisions used for the published Build 350 IPA.

## MeloNX / Ryujinx — embedded engine

Credit MeloNX contributors, stossy11, Ryujinx/Ryubing contributors, LibHac
contributors and the separate Melo-Controller authors. Their original licenses,
controller notice and dependency references are preserved under
[assets/legal/melonx](../assets/legal/melonx/) and inside the distributed
IPA's `Legal/MeloNX/` folder.

Pinned upstream source:
[`13700519f3`](https://starforgejo.dev/projects/MeloNX/src/commit/13700519f3abc4e6d7ed8a065b118b2cc59bcd67);
reconstructed dependency revisions:
[source.json](../build-utils/melonx/source.json); RewindBox's own Core source:
[`ab6d87eb`](https://github.com/TarbleFR/RewindBox/tree/ab6d87ebb8b33d0151953b1b9ea7cefaab7a4b12).

**License boundary:** the upstream project contains a mixture of MIT/GPL
declarations, and the reconstructed LibHac package is not asserted to be
byte-equivalent to the historical unavailable NuGet package. The complete
native dependency/source and combined-work license evidence remains subject to
the [corresponding-source audit](ENGINE_CORRESPONDING_SOURCES.md) and the
[historical Build 530 release manifest](RELEASE_0.0.9_FIX_1_SOURCE_MANIFEST.md).
Copied notices are **not** a blanket grant of redistribution rights.

## External integrations

The following applications/services are **not claimed as RewindBox-owned
software** merely because RewindBox interoperates with them:

- **ScreenScraper** — https://www.screenscraper.fr/
- **GameTDB** — https://www.gametdb.com/ — box scans of PS3, Wii,
  GameCube, Wii U, DS and 3DS games, looked up by the game's product code
  (docs/game-box-3d.md § 14, § 25).
- **MobyGames** — https://www.mobygames.com/ — box scans, only with the
  player's own API key.
- **Internet Archive** — https://archive.org/ — French game manuals of its
  manual collections, when scraping in French (docs/game-box-3d.md § 26).
- **Nintendo Europe** — https://www.nintendo.com/eu/ — Nintendo's own French
  PDF manuals of DS games, when scraping in French (§ 26).
- **RetroAchievements** — https://retroachievements.org/
- **LocalDevVPN** — user-installed external application when that route is used.

Their own terms, licenses, privacy policies and service rules apply.

## Remote System Art and creative assets

### Artwork and audio

- [RewindBox Glacier attribution](../assets/legal/RewindBox-Glacier-ATTRIBUTION.md) and [individual silhouette credits](../assets/system_art/rewindbox-glacier/credits-silhouettes.json)
- [Logo and trademark notices](../assets/images/logos/TRADEMARKS.md), [NeoAssets catalogue](system-art/NEOASSETS_SOURCES.md) and [Pocket skins](../assets/skins/pocket/catalog.json)
- [Lottie](../assets/legal/Lottie-Simple-License.txt), [Mau Ali tab animation](../assets/legal/Mau-Ali-Tab-Motion.txt) and [menu music](../assets/legal/OnceUponATime-CC0-1.0.txt)

### NeoStation Assets

Credit for the original artwork, backgrounds and custom icons belongs to
**NeoStation**. The [preserved project notice](../assets/legal/NeoStation-Assets-CC-BY-NC-SA-4.0.txt)
specifies CC BY-NC-SA 4.0 for those works. The original catalogue was hosted
at `github.com/misobadev/neostation-assets`. The assets are optional downloads.
Trademarks belong to their respective owners.

### RiiSU / iiSU

RewindBox also exposes the **RiiSU** System Art pack as a curated external
on-demand source:

- RiiSU — https://github.com/mult1v4c/RiiSU
- RiiSU repository owner / maintainer — https://github.com/mult1v4c
- iiSU Interpreted for ES-DE — https://github.com/VictorUnlocked/iisu-interpreted-es-de
- iiSU Network — https://iisu.network/

RiiSU's README credits iiSU Interpreted for the system art icons and iiSU
Network for the original inspiration. Its example metadata identifies the author
as **iiSU Network**.

No standalone license file was visible in the RiiSU repository when this
integration was added. RewindBox therefore keeps the RiiSU artwork hosted by
the original project and downloads/cache it only when the user chooses that
pack. Attribution does not invent redistribution rights that upstream has not
published.

### Canvas (ES-DE)

RewindBox also exposes **Canvas (ES-DE)** as a curated external on-demand
System Art source:

- Canvas-Capsule Theme — Custom Edition, by zenandiko — https://github.com/zenandiko/canvas-es-de
- Original Canvas theme for ES-DE, by Siddy212 — https://github.com/Siddy212/canvas-es-de
- Original Canvas artwork and layouts credited to fagnerpc — https://github.com/fagnerpc

The custom edition's MIT file and personal, non-commercial README differ.
The original theme's README cites CC BY-NC-SA 2.0 and its LICENSE contains
CC0 1.0. See the [compared declarations](system-art/Canvas-ES-DE.md).
RewindBox downloads selected capsules on demand. Individual artwork and
logos remain the property of their respective owners.

## Metadata and datasets

### GameDB / GameDB-PS3

RewindBox thanks **Niema / @niemasd** for GameDB and GameDB-PS3:

- https://github.com/niemasd/GameDB
- https://github.com/niemasd/GameDB-PS3

GameDB-PS3 also identifies **MiSTer Addons** and **Redump** as source datasets.
RewindBox does not claim authorship of those datasets.

## KartPad / translated game-logic boundary

RewindBox no longer includes KartPad (maintainer decision of 19 October 2026).
Earlier builds embedded the official KartPad v0.5.1-experimental.1 runtime,
which carries Mario Kart Wii logic translated ahead of time. Because that
runtime contains code derived from the game, it is now left entirely to each
player: whoever wants KartPad builds it with its own tools from their own disc
and installs it as a separate app. RewindBox's sources, workflows and IPA no
longer contain KartPad, and the delivery checks refuse any file of game origin.

KartPad's own rights document separates the GPL-covered software from rights
in Nintendo-owned game content and from translated game logic. RewindBox never
stated that the GPL grants rights in Mario Kart Wii or relicenses Nintendo-owned
code, data or assets.

## RPCS3 licensing boundary

The exact pinned XITRIX/rpcs3 source used by RewindBox carries RPCS3's
GPL-2.0-only license for most files. RewindBox's host licensing does not change
that license. The RPCS3 core, RewindBox integration changes, file-specific
SPDX notices and third-party components must each retain their applicable
terms.

Because GPL combined-work questions can depend on the technical and legal
relationship between components, this project does not use attribution text to
claim that an otherwise incompatible license has been converted or waived.
Redistributors should review the exact architecture and licenses for the binary
they convey.

## Source availability and rebuild information

For GPL- and MPL-covered components, attribution alone is not a substitute for
source-code obligations.

RewindBox release documentation therefore identifies:

1. the exact RewindBox source commit used for the binary;
2. the exact upstream revisions used by embedded runtimes;
3. RewindBox's integration patches and build scripts;
4. the license and notice documents associated with those components.

See the [Build 530 source manifest](RELEASE_0.0.9_FIX_1_SOURCE_MANIFEST.md)
for that historical IPA, [the 0.0.8 manifest](RELEASE_0.0.8_SOURCE_MANIFEST.md)
and [the initial source manifest](RELEASE_0.0.1_SOURCE_MANIFEST.md) for their
historical builds, and the [current/historical engine source inventory](EMBEDDED_RUNTIME_PROVENANCE.md)
for later rebuilt components. The RPCS3 source record retains both original
RPCS3 and ARMSX3 commit lineage for the two Build 499 backports; it does not
claim the private revision of the inspected ARMSX3 IPA is public source.

## Trademarks and commercial game content

Nintendo, PlayStation, Sony, Microsoft, Xbox, SEGA, Dolphin, RPCS3, PCSX2,
ARMSX2, RetroArch, KartPad, StikJIT and all other referenced product
names, logos and trademarks remain the property of their respective owners.

RewindBox is an independent project and is not affiliated with, sponsored
by or endorsed by those rights holders unless explicitly stated.

RewindBox does not provide ROMs, ISOs, BIOS files, console firmware,
encryption keys, commercial game assets or paid content. Users must provide
legally obtained content required by the software they use.

## Binary packaging policy

RewindBox builds include a `Legal/` directory inside the
application bundle containing:

- the RewindBox GPL text and project notice;
- this attribution record;
- the build/source identity, with a separate release manifest when one exists;
- Dolphin's COPYING notice;
- the exact RPCS3 GPL-2.0 license text;
- StikJIT's MPL-2.0 text;
- additional dependency notices collected by embedded projects.

The next-release preparation also packages the verified texture-reader notices
under `Legal/Textures/`, the rebuilt PSP dependency notices under
`Legal/PPSSPP/`, the preserved supplementary cheat notices under
`Legal/Cheats/`, and the current texture, overlay and cheat attribution registers
under `Legal/Catalogs/`. Notice hashes are checked before packaging and against
the resulting archive. No existing IPA is rewritten by these changes.

The continued source review adds `Legal/Packages/` for native package notices,
`Legal/Engines/` for identified engine dependency notices and `Legal/Sources/`
for exact source references and build-resolution evidence.
The [source access guide](SOURCE_CODE_ACCESS.md) links all 157 locked hosted
package archives, the local plugins and the engine-specific records. Future
packaging retains matching CocoaPods locks, resolved podspecs and original
acknowledgements when the build sandbox is present. The archive validator
checks their retained hashes; it does not infer source correspondence for
unidentified prebuilt dependencies. The independently inspected public 0.0.8
IPA already contains Flutter and CocoaPods acknowledgements, including the
root license texts of all 157 hosted packages; the native dependency
supplements address separate gaps documented in
[PACKAGE_SOURCES_AND_LICENSES.md](PACKAGE_SOURCES_AND_LICENSES.md).

Builds up to the removal of Dusklight (20 October 2026) also carried
Dusklight's CC0-1.0 text and its dependency notices.

The historical 0.0.7 IPA contains the main notice bundle and a subset of Libretro
notices. The post-release correction embeds and checks every file in
`assets/legal/libretro/` under `Legal/Libretro/` in future builds. It preserves the
shader and music notices added after the earlier main-branch implementation.
The published IPA is unchanged; the release review records that distinction.

## Unified cheat catalogue — 50 active profiles, 51 historical

The catalogue delivered in private Builds 478–479 credited **51 source entries**.
Public 0.0.8 and the current catalogue retain **50 active profiles** after
withholding the eight Pokémon France programs pending permission.
[The complete attribution register](CHEAT_CATALOG_SOURCES.md) names every
collection, known excerpt author, upstream URL, exact input revision, SHA-256,
recorded license notice and import scope. Profiles of the same collection are
listed separately so source lineage is preserved, without calling them independent
projects or adding overlapping contribution totals.

Original code and patch authors retain their rights. Libretro-derived data keeps
its CC BY-SA 4.0 attribution, adapted-data identification and ShareAlike terms;
the skyzyx OpenEmu database retains its Unlicense notice. The Luckysugar and
authored Artemis PKG inputs preserve their respective MIT notices. Other entries
keep the recorded original-author terms or explicitly unspecified data rights.
Attribution alone is not permission to relicense unspecified material under
RewindBox’s frontend GPL. Full license texts and per-program provenance remain
part of the source records.

The second review supplements incomplete frozen labels with verified upstream
notices for Gent/Mupen, Tim Abdiukov, Admentus, the DSJ mirror,
Daniel Gerendasy/Artemis, chidreams and Ciro Bogea Fernandes/Tyler.
[Full notices and provenance](licenses/cheats/README.md) are archived in this
repository. Their inclusion here neither supplies missing third-party
permissions nor repairs notice delivery in the existing IPA. In particular,
Pokémon France remains excluded; attribution is retained for the historical
use. The other permission and mirror-authority questions remain documented in
the [review](SOURCE_RIGHTS_REVIEW_2026-10-18.md).

The reviewed catalogue snapshot had 2,395,541 programs/edition variants in 50,282 typed identity
groups. [The research inventory](../native/cheats/catalogue/SOURCES.md) also lists
excluded references, which are not counted among the 50 active profiles.
That historical source-audit update did not itself publish or change an IPA.
The **fix 0.0.9 / Build 530** release remains a historical baseline; unchanged
historical catalogue statistics must not be interpreted as a new count.

## HD texture catalogue — expanded since Build 486

The "HD textures" page lists packs for ARMSX2, Dolphin, PPSSPP, Azahar,
Mupen64Plus-Next, Beetle PSX HW and Mesen. Texture archives are not included in
the RewindBox IPA or rehosted by this repository. Selected verified files are
downloaded from their original hosts or imported by the player, with recorded
size and SHA-256 checks. New clients support eligible public Google Drive,
MEGA and Yandex files and a native RAR reader; host challenges, paywalls,
unverified archives and unsupported formats retain the manual/unavailable path.

The October 2026 review recorded 424 installable families / 509 profiles among 1,124
references. Its 38 PS1 references comprise eight verified downloads and 30
author pages. Counts and verification do not
establish a pack's completeness, on-device rendering or rights clearance.

The [catalogue](HD_TEXTURE_CATALOG_SOURCES.md) lists pack sources and terms
where available. The [creator supplement](HD_TEXTURE_SOURCES_AND_CREDITS.md#creator-names-established-from-original-posts-on-21-october)
identifies eleven of sixteen missing author names in the October review.
Five remain unresolved. The absence of terms does not grant permission.
Textures derived from games remain subject to the owners' rights.
The installer may omit generic README and license files when filtering
for textures. Check the original page for each pack.

The catalogue's terms and credits are not a replacement for such original
notices. This preparation preserves the existing tested catalogue bytes.

## Optional cheat catalogue source

The RE4 PAL G4BP08 catalogue adapter fetches the author's public WIIRD topic
on demand from gc-forever. Credits: **Ralf / Ralf@gc-forever** and any authors
named beside each code. Source: https://www.gc-forever.com/forums/viewtopic.php?t=2145

The catalogue is not bundled in RewindBox. Imported entries retain the author
and source URL; attribution is not an endorsement or a claim to relicense the
creator's work. The source does not specify a disc revision.

## Shader kit: glslang, SPIRV-Cross and the official shader catalogs

Since Build 450, RewindBox's shader kit (`packages/neo_shader_kit`) compiles
shaders on the device with two Khronos Group projects, vendored unmodified at
the SDK tag `vulkan-sdk-1.4.350.1` (each copied file is listed with its
SHA-256 in `ThirdParty/*/SOURCE.txt`):

- **glslang** (Khronos Group and contributors), commit
  `275822a6261ee689aadb1da5f09a0ec2f058685c`: BSD-3-Clause and the other
  licenses listed in `assets/legal/glslang-LICENSE.txt` (BSD-2-Clause, MIT,
  Apache-2.0, and GPL-3.0-or-later with the Bison exception for the
  generated parser `glslang_tab.cpp`).
  https://github.com/KhronosGroup/glslang
- **SPIRV-Cross** (Arm Limited, The Brenwill Workshop Ltd., Hans-Kristian
  Arntzen and contributors), commit
  `1a6169566c73d3da552748fc372fe2bbb856e46e`: files stated
  `Apache-2.0 OR MIT`, used under Apache-2.0; the Khronos headers copied
  with them (`GLSL.std.450.h`, `spirv.hpp`, `NonSemanticShaderDebugInfo100.h`)
  are MIT. Both texts: `assets/legal/SPIRV-Cross-Apache-2.0.txt`.
  https://github.com/KhronosGroup/SPIRV-Cross

The application bundles **catalogs**, not shader files: `slang-catalog.json`
lists presets of **libretro/slang-shaders** (commit
`e1d75632a205c70f14a4cc947c46d5abb7b3f7f1`) with the size and SHA-256 of
every file. A preset's files are downloaded only when the player chooses
it, from that commit, and each file remains under its own license as its
header states; author and license lines are shown as written. Previews come
from **libretro/shader-previews** (commit
`2adabb17c594c0eafd58bac2d3c93a1a9d4e7631`) when the player opens a preset.
`dolphin-catalog.json` lists Dolphin's own post-processing shaders, shipped
with the Dolphin core in `Sys/Shaders` (Dolphin repository, GPL-2.0-or-later).

Dolphin shaders a player imports (for example a Mattias CRT port) stay on the
device; RewindBox neither bundles nor distributes them.

## Controller skins and community catalogs

- **Catalog:** [Provenance-Emu/skins](https://github.com/Provenance-Emu/skins),
  maintained by the Provenance project and its community.
- **Other catalogs:** [DeltaStyles](https://deltastyles.com/),
  [Delta Skins](https://delta-skins.github.io/),
  [PocketArch](https://github.com/stunrelay/PocketArch), and
  [Libretro overlays](https://github.com/libretro/common-overlays).
- **Format reference:** [Delta / DeltaCore](https://github.com/rileytestut/DeltaCore),
  by Riley Testut and contributors.
- **Artwork:** the individual creators credited by each skin or catalog entry.

RewindBox reads the external catalog at
https://provenance-emu.com/skins/catalog.json, with
https://raw.githubusercontent.com/Provenance-Emu/skins/main/catalog.json as fallback.
The catalog identifies skins; it does not transfer ownership of their artwork.

The embedded Libretro frontend supplies RewindBox default skins and installs
community skins only at the user's request. Third-party skin packs are not
bundled. Imports retain available catalogue-level author/license fields and the
download URL, or identify a local file import. The Libretro overlay conversion
now preserves the original CFG and applicable ancestor notices with a new
installation; existing imported copies require reimport/replacement.
In particular, **RGPAD 1.5 is by DJM**, as stated in the
[pinned original CFG](https://github.com/libretro/common-overlays/blob/42c21b99889468a8e77fd7f002229ec16e2f9fa2/gamepads/rgpad/rgpad_modern.cfg).
The collection declares [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).
RewindBox converts its layout format and packages selected images; these
adaptations do not erase the supplied creator credit or license conditions.
A missing author or license
must not be interpreted as a grant of redistribution rights; the application's
license does not relicense downloaded artwork.

Usage, compatibility and source references:
[Controller skin guide](SKINS.md).

## Ambient music: "Once Upon a Time (loop)"

- **Work:** "Once Upon a Time (loop)" by **TAD**,
  https://opengameart.org/content/once-upon-a-time-loop
- **License:** CC0 1.0 Universal (public domain dedication), as published on
  the OpenGameArt page of the work. CC0 asks for no attribution; the author is
  credited by courtesy.

RewindBox bundles it as the default ambient music of the menus
(`assets/sounds/once_upon_a_time_loop.ogg`, Build 448). The published MP3 was
cut to its exact music samples, its first 32 samples were cross-faded for a
seamless loop, and it was encoded as Ogg Vorbis by
`tools/ambient_music/build_ambient_music_asset.py`; the full notice is
`assets/legal/OnceUponATime-CC0-1.0.txt`. A music file chosen by the user is
copied to the device only and is never redistributed.

## Reading Library: Aidoku source catalogues and local books

RewindBox's reading Library can import **Aidoku** source catalogues that the
user adds by URL or file. It reads only their metadata: the repository index
(`index.min.json` / `index.json`), `source.json`, and the source icon inside a
`.aix` package. RewindBox never executes the WebAssembly code (`main.wasm`)
shipped in an `.aix` package and does not bundle or redistribute any
catalogue, package or source code.

- **Formats:** [Aidoku](https://github.com/Aidoku/Aidoku) (GPL-3.0) and the
  [aidoku-rs](https://github.com/Aidoku/aidoku-rs) SDK (MIT) define the `.aix`,
  `source.json` and repository index formats RewindBox recognises.
- **French source catalogue:**
  [Moomooo95/aidoku-french-sources](https://github.com/Moomooo95/aidoku-french-sources),
  by Moomooo95. That repository declares no licence. RewindBox does not copy
  its code or packages; the native Dart adapters for the sites it lists
  (Mangas Origines, LelscanFR, SushiScan, Sushi Scans, Manga Scantrad) are
  independent implementations written for the public websites. Credit for
  the original source list and site research goes to its author.
- **Websites:** every title, cover, chapter and image shown from an online
  source is fetched at the user's request from that website and remains the
  property of its owners. RewindBox does not host, mirror or provide content.

Local books (EPUB, PDF, CBZ, TXT) are files the user imports from Files; the
copies stay on the device. PDF rendering uses
[pdfrx](https://github.com/espresso3389/pdfrx) (MIT) with
[PDFium](https://pdfium.googlesource.com/pdfium/) (BSD-3-Clause), ZIP-based
formats (EPUB, CBZ) use the Dart [archive](https://pub.dev/packages/archive)
package (MIT), and EPUB/XHTML parsing uses the Dart
[html](https://pub.dev/packages/html) (BSD-3-Clause) and
[xml](https://pub.dev/packages/xml) (MIT) packages.

## Contributor directory

| Project | RewindBox use / attribution |
| --- | --- |
| **NeoStation** | Original frontend/project by [@misobadev](https://github.com/misobadev), with upstream co-maintainer [@androosio](https://github.com/androosio), collaborator [@ItsRetroPup](https://github.com/ItsRetroPup), and all upstream contributors. |
| **RewindBox** | iOS fork, native integrations and maintenance by [@TarbleFR](https://github.com/TarbleFR). |
| **Dolphin / DolphiniOS** | Dolphin Emulator contributors and [DolphiniOS](https://github.com/OatmealDome/dolphin-ios) / OatmealDome contributors. |
| **RPCS3 iOS / RPCS3** | iOS release/core work by [XITRIX](https://github.com/XITRIX/RPCS3-iOS-Releases), based on the [RPCS3](https://github.com/RPCS3/rpcs3) project. XITRIX also credits ARMSX3 and the wider iOS emulation/JIT community. |
| **ARMSX2 / PCSX2** | [ARMSX2](https://github.com/ARMSX2/ARMSX2) team and contributors; ARMSX2 is based on the long-running [PCSX2](https://github.com/PCSX2/pcsx2) project. |
| **Dusklight** (earlier builds only) | [TwilitRealm/Dusklight](https://github.com/TwilitRealm/dusklight) contributors; upstream also credits the Twilight Princess decompilation community and Aurora developers. No longer included in RewindBox since 20 October 2026. |
| **KartPad / WiiCompiled** (earlier builds only) | [KartPad](https://github.com/chrissotraidis/kartpad) by [@chrissotraidis](https://github.com/chrissotraidis), built on [WiiCompiled](https://github.com/patchzyy/Wiicompiled) created by [@patchzyy](https://github.com/patchzyy). No longer included in RewindBox since 19 October 2026. |
| **MeloNX / Ryujinx** | MeloNX contributors, stossy11 and Ryujinx/Ryubing contributors; LibHac and Melo-Controller retain separate notices ([assets/legal/melonx](../assets/legal/melonx/)). |
| **RetroArch / Libretro** | [RetroArch](https://github.com/libretro/RetroArch) and Libretro contributors, for the API, core ecosystem and buildbot distributions used by **Embedded RetroArch** inside RewindBox. Individual emulator authors are credited below. |
| **Provenance Skin Catalog** | [Provenance-Emu/skins](https://github.com/Provenance-Emu/skins), maintained by the Provenance team and community contributors; one of the sources used to discover controller skins. |
| **DeltaStyles / Delta Skins** | [DeltaStyles](https://deltastyles.com/), [Delta Skins](https://delta-skins.github.io/) and their individual skin creators, for compatible catalog entries and community layouts. |
| **PocketArch / Libretro overlays** | [PocketArch](https://github.com/stunrelay/PocketArch) and [Libretro common-overlays](https://github.com/libretro/common-overlays) contributors, for compatible touch overlays converted for use inside RewindBox. |
| **Delta / DeltaCore** | [Riley Testut and DeltaCore contributors](https://github.com/rileytestut/DeltaCore), for the controller-skin format referenced by compatible imports. |
| **Community skin creators** | The original authors of each skin's artwork and layout. Available author and source credits are preserved; each creator's terms apply. |
| **StikJIT** | [StikDebug/StikJIT](https://github.com/StikDebug/StikJIT) and its contributors. |
| **NeoSwap memory research** | stossy11 for the allocation ideas [studied and adapted](neoswap-melonx-2026-10-11.md), and Guest Page Relay contributors for the [MIT-licensed relay prototype](../assets/legal/Guest-Page-Relay-MIT.txt). |
| **ScreenScraper** | [ScreenScraper.fr](https://www.screenscraper.fr/) metadata and media service. |
| **RetroAchievements** | [RetroAchievements](https://retroachievements.org/) project, API and community. |
| **GameDB / GameDB-PS3** | **Niema / [@niemasd](https://github.com/niemasd)**, creator of [GameDB](https://github.com/niemasd/GameDB) and [GameDB-PS3](https://github.com/niemasd/GameDB-PS3). RewindBox uses `PS3.titles.json` as a fallback title catalog. GameDB asks downstream projects to credit GameDB and its source datasets; GameDB-PS3 lists **MiSTer Addons** and **Redump** as sources. |
| **NeoStation Assets** | Optional runtime-downloaded System Art from [NeoStation](../assets/legal/NeoStation-Assets-CC-BY-NC-SA-4.0.txt). Original creative assets are CC BY-NC-SA 4.0; trademarks remain with their owners. |
| **RiiSU / iiSU** | [RiiSU](https://github.com/mult1v4c/RiiSU) credits [iiSU Interpreted for ES-DE](https://github.com/VictorUnlocked/iisu-interpreted-es-de) for system art icons and [iiSU Network](https://iisu.network/) for the original inspiration. RiiSU remains remotely hosted and is downloaded only when selected. |
| **Canvas (ES-DE)** | [Canvas-Capsule custom edition](https://github.com/zenandiko/canvas-es-de) by zenandiko, from the [original Canvas theme](https://github.com/Siddy212/canvas-es-de) by Siddy212 (artwork and layouts credited to [fagnerpc](https://github.com/fagnerpc)). Remotely hosted and downloaded only when selected; upstream states personal, non-commercial use. |
| **HD texture creators** | Individual authors, original pages and additional upstream credits are preserved in the [pack register](HD_TEXTURE_CATALOG_SOURCES.md) and [creator supplement](HD_TEXTURE_SOURCES_AND_CREDITS.md). A verified download is not a permission grant. |
| **libarchive, LZMA SDK and ps2ktxpak** | Tim Kientzle and libarchive/BLAKE2 contributors, Igor Pavlov, and ps2ktxpak contributors; [exact notice collection](../assets/legal/textures/license-sources.json). |
| **3D game boxes and manuals** | Existing game scans, media and metadata from the player's files or ScreenScraper; original artwork remains with its creators and rights holders. Apple Vision, NaturalLanguage and Translation are system frameworks used for local text reading, not redistributed Apple model packages. |


## Individual embedded-core notices

See [the 35-core development inventory](../assets/legal/libretro/LIBRETRO_CORES.md) and
[the hashed source references](../assets/legal/libretro/license-sources.json).
License snapshots are not proof of the matching source for every buildbot binary.
Azahar 2127.0-alpha1 is pinned separately to its official release.


## Mau Ali — interactive tab motion

The navigation adapts all original selection segments, full deformation, Bezier
contour, capsule pulse and moving rim from **Interactive
iOS 26 Inspired Tab Menu** by **Mau Ali**:
https://lottiefiles.com/free-animation/free-interactive-ios-26-inspired-tab-menu-uTAhrmTC08

The original dotLottie archive and the derived motion profile are distributed
under the **Lottie Simple License FL 9.13.21**, separately from the host GPL code.
Full terms and modification details are in `assets/legal/Lottie-Simple-License.txt`
and `assets/legal/Mau-Ali-Tab-Motion.txt`, available in the app credits.
The original five-tab scene is adapted to RewindBox's variable real tabs with
the existing Flutter renderer; no dotLottie runtime dependency is introduced.
