# License review for RewindBox 0.0.11

Reviewed 12 December 2026 · [Release](https://github.com/TarbleFR/RewindBox/releases/tag/0.0.11) · [SHA256SUMS](https://github.com/TarbleFR/RewindBox/releases/download/0.0.11/SHA256SUMS) · [Engine credits](LEGAL_AND_CREDITS.md#engine-licenses)

## Public download

The downloaded `RewindBox-0.0.11.ipa` is Build 721, 267,033,667 bytes.
Its SHA-256 matches the published checksums.

```text
bc640a83a01de8a623c16fb0b5977edf16ac6010b61c9c2489ae334d3db3c0d7
```

All archive entries passed the ZIP integrity check. The table covers the
files in this download. Counts overlap and should be read separately.

| What was checked | Result |
| --- | --- |
| `Payload/NeoStation.app/Legal/` | 560 nonempty files, including source records. No duplicate paths in the archive. |
| License inventories | All 150 hashes matched across Libretro (45), engines (19), MeloNX (7), packages (38), PPSSPP (37) and textures (4). |
| Release identity | 125 additional notice hashes matched `BUILD_SOURCE_IDENTITY.json`. All 61 captured source records matched `Sources/BUILD_SOURCE_EVIDENCE.json`. |
| Flutter packages | All 157 hosted archive versions and hashes matched the [locked dependency register](evidence/package-sources-license-audit-2026-10-21.json). Each package had a matching root license in `NOTICES.Z`, after allowing for surrounding whitespace and line endings. This includes build dependencies. |
| Libretro | All 35 core identifiers have a corresponding framework and a license reference. |
| Cheat catalogs | All nine archived notices matched their preserved hashes. The Admentus credits were converted from UTF-16LE to UTF-8. |
| Frontend | The bundled GPL text contains the full [license](../LICENSE.md) with a source header. The notice matches the [published source revision](https://github.com/TarbleFR/RewindBox/blob/cfb564205c71eb3894d2c42be21899d3d7d67233/NOTICE.md). |

## Reproducing the source check

The [Build 721 delivery record](evidence/rewind721/delivery.json) identifies the release.
Compare the 179 `repository_input_sha256` entries against the
[host source](https://github.com/TarbleFR/RewindBox/tree/cfb564205c71eb3894d2c42be21899d3d7d67233)
and the [frozen manifest](https://github.com/TarbleFR/RewindBox/blob/cfb564205c71eb3894d2c42be21899d3d7d67233/build-utils/delivery/721.json).
178 files match the host revision directly. For the remaining file, the
manifest's `product.restore` selects the [earlier Libretro podspec](https://github.com/TarbleFR/RewindBox/blob/d7992b1f3c7c537461ca46fe581f4ae098cb5f25/packages/libretro_internal_bridge/ios/libretro_internal_bridge.podspec).
Git blob `1c4589fea4ca0e3b002bfec28d65d9cf2f82e157` matches the SHA-256 recorded
in the IPA. That distinction matters when reconstructing the build.

## Corrections and additional notices

The original IPA remains unchanged. These links provide updated attributions
and supplemental reference texts. The four expanded development inventories
add 106 files across Libretro (42), engines (37), PPSSPP (20) and packages (7).
The development inventories include
components introduced after Build 721. Their presence does not establish
that any specific optional dependency was linked.

- Credit **NeoStation** for the [original System Art](../assets/legal/NeoStation-Assets-CC-BY-NC-SA-4.0.txt). The old summary incorrectly credited RewindBox. See the [Canvas declarations](system-art/Canvas-ES-DE.md) for separate artwork terms.
- Credit **Avery Lee** for the [Altirra 5200 permission notice](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/libretro/a5200-Altirra-NOTICE.txt). The [Libretro inventory](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/libretro/license-sources.json) also records notices for video filters, audio libraries and other core dependencies.
- For the original PPSSPP build, see the [Build 497 record](../assets/legal/ppsspp/BUILD-LICENSE-RECORD.md). The [newer inventory](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/ppsspp/license-sources.json) distinguishes PPSSPP 2.0 notices, including libkirk, FFmpeg and Dear ImGui, from byte-identical historical copies.
- [Engine notices](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/engines/license-sources.json) include the Azahar dependencies, Beetle PSX codecs, FSR 1, SMAA and bridge headers. Code from FAAD2 is copyright (c) Nero AG, www.nero.com
- The [package inventory](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/assets/legal/packages/license-sources.json) includes the extra notices for archive, image and Pointy Castle. See the [NeoSwap file list](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/packages/neo_swap/LICENSE) and [external_folder_access declaration](https://github.com/TarbleFR/RewindBox/blob/7ef067d2facbe37edd2554113d941921f23a3c17/packages/external_folder_access/NOTICE.md).

## Outstanding questions

- Build 721 lists 32 Libretro downloads from the buildbot. Their reference licenses do not establish the exact source revisions of the binaries. The other three entries point to Nestopia, Azahar 2127.0-alpha1 and PPSSPP revision `1bd28b0d`. See the [source inventory](EMBEDDED_RUNTIME_PROVENANCE.md).
- [MeloNX](../assets/legal/melonx/SCOPE.md) has conflicting upstream MIT and GPLv3 declarations. Canvas also has conflicting declarations. The `external_folder_access` podspec credits NeoStation and declares MIT, but the original standalone copyright notice remains unconfirmed.
- The [FBNeo license](../assets/legal/libretro/fbneo-src-license.txt) restricts donations for projects using its source. Verify the funding model before any further release.
- The [source and permission review](SOURCE_RIGHTS_REVIEW_2026-10-18.md) records additional limits, including non-commercial terms, funding restrictions and third-party data. The [texture supplement](HD_TEXTURE_SOURCES_AND_CREDITS.md#creator-names-established-from-original-posts-on-21-october) still leaves five author names unresolved in the October review.

Matching files and checksums establish notice coverage for the items above.
They do not resolve compatibility, permission to distribute, or complete
corresponding source for every bundled component.
