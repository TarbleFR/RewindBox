# Embedded Libretro cores

The [engine index](../../../docs/LEGAL_AND_CREDITS.md#engine-licenses) links
the RewindBox display names to the current source records. The table below
uses the upstream names. See each release record for its exact versions.

## Historical Build 530 inventory

The published [**fix 0.0.9 / Build 530**](https://github.com/TarbleFR/RewindBox/releases/tag/0.0.9-fix.1)
IPA contains **35 iOS ARM64 Libretro cores**, including Azahar
2127.0-alpha1 and the optional Mesen NES engine. Public 0.0.8 / Build 480
previously contained 34 cores; 0.0.7 / Build 455 contained 14.

**RewindBox** embeds the cores in its own frontend; RetroArch is a separate
frontend and is not required to launch them from RewindBox. Build 530's
pinned host binary/source context is identified in the
[release and corresponding-source manifest](../../../docs/RELEASE_0.0.9_FIX_1_SOURCE_MANIFEST.md).
No missing buildbot source attestation is implied by the new release.
All original authors retain their rights. No endorsement or relicensing is implied.

## Credits and license texts

| Core | Systems | Authors / projects | License reference |
| --- | --- | --- | --- |
| Nestopia | NES / Famicom | Nestopia contributors; libretro port contributors | [GPLv2; per-file terms apply](nestopia-COPYING) |
| Snes9x | Super Nintendo | Snes9x authors and libretro port contributors | [Snes9x non-commercial license](snes9x-LICENSE) |
| Gambatte | Game Boy / Game Boy Color | Gambatte and libretro contributors | [GPLv2; per-file terms apply](gambatte-COPYING) |
| mGBA | Game Boy Advance | endrift and mGBA contributors | [MPL-2.0](mgba-LICENSE) |
| Genesis Plus GX | Sega 8/16-bit / Mega-CD | Charles MacDonald, Eke-Eke and contributors | [Non-commercial; additional component notices](genesis_plus_gx-LICENSE.txt) |
| Genesis Plus GX Wide | Sega 8/16-bit widescreen | Genesis Plus GX authors and Wide contributors | [Non-commercial; additional component notices](genesis_plus_gx_wide-LICENSE.txt) |
| PicoDrive | Sega / Mega-CD / 32X | notaz and authors listed in AUTHORS | [Custom non-commercial (legacy MAME-style), not a blanket GPL grant](picodrive-COPYING) |
| FinalBurn Neo | Arcade / Neo Geo | Team FBNeo, Final Burn and MAME contributors | [FBNeo non-commercial; no monetary profit or donation solicitation for projects using its source](fbneo-src-license.txt) |
| DeSmuME | Nintendo DS | DeSmuME and libretro contributors; AArch64 JIT by Patrick Herlihy (byte4byte) and the DeSmuME team | [Original core, GPLv2 or later](desmume-license.txt) · [Build with AArch64 JIT, GPLv3](../NeoStation-GPL-3.0.txt) |
| Mupen64Plus-Next | Nintendo 64 | Mupen64Plus, GLideN64 and libretro contributors | [GPLv2; component notices apply](mupen64plus_next-LICENSE) |
| Beetle PSX / Beetle PSX HW | PlayStation | Mednafen and libretro contributors; Lightrec by Paul Cercueil; GNU Lightning by the Free Software Foundation | [Core, GPLv2](beetle_psx-COPYING) · Lightrec ([LGPL-2.1+](LGPL-2.1.txt), [upstream COPYING](beetle_psx-lightrec-COPYING)) · [GNU Lightning, LGPL-3.0+](beetle_psx-lightning-COPYING.LESSER) · [Combined builds, GPLv3](beetle_psx-lightning-COPYING) |
| PPSSPP | PSP | Henrik Rydgård and PPSSPP contributors | [GPLv2 or later](ppsspp-LICENSE.TXT) · [Version 2.0 notices](../../../docs/licenses/ppsspp-2.0/) · Assets and dependencies retain their terms |
| Azahar | Nintendo 3DS | Azahar, Citra, Lime3DS, PabloMK7; FastInterp by warmenhoven and contributors | [GPLv3 or later](azahar-LICENSE.txt) · [2127.0-rc5 notices](../../../docs/licenses/azahar/) |
| Beetle PCE Fast | PC Engine / TurboGrafx-16 / CD | Mednafen and libretro contributors | [GPLv2; component notices apply](beetle_pce_fast-COPYING) |
| Beetle WonderSwan | WonderSwan / WonderSwan Color | Mednafen and libretro contributors | [GPLv2; component notices apply](beetle_wswan-COPYING) |
| Beetle NeoPop | Neo Geo Pocket / Color | NeoPop, Mednafen and libretro contributors | [GPLv2; component notices apply](beetle_ngp-COPYING) |
| Handy | Atari Lynx | K. Wilkins and libretro contributors | [zlib](handy-license.txt) |
| Beetle VB | Virtual Boy | Mednafen and libretro contributors | [GPLv2; component notices apply](beetle_vb-COPYING) |
| Stella | Atari 2600 | The Stella Team | [GPLv2](stella-License.txt); [copyright notice](stella-Copyright.txt) |
| ProSystem | Atari 7800 | Greg Stanton and libretro contributors | [GPLv2](prosystem-License.txt) |
| a5200 | Atari 5200 | a5200 (Atari800), Libretro and Avery Lee | [GPLv2](a5200-License.txt) · [Altirra permission notice](a5200-Altirra-NOTICE.txt) |
| Gearcoleco | ColecoVision | Ignacio Sanchez (drhelius) | [GPLv3](gearcoleco-LICENSE) |
| PokeMini | Pokémon mini | JustBurn and libretro contributors | [GPLv3 or later](pokemini-LICENSE) |
| GW | Game & Watch | Andre Leiradella | [zlib](gw-LICENSE) |
| SameDuck | Mega Duck | Lior Halphon (LIJI32), [libretro/sameduck fork](https://github.com/libretro/sameduck) contributors | [MIT](sameduck-LICENSE) |
| Potator | Watara Supervision | Normmatt, Cal2, infval, Alekmaul | [Unlicense (public domain)](potator-LICENSE) |
| Ardens | Arduboy | Peter Brown; embedded Arduboy bootloaders: Mr.Blinky (Cathy3K) | [MIT](ardens-LICENSE.txt); [bootloader MIT](ardens-cathy3k-LICENSE) |
| WASM-4 | WASM-4 | Bruno Garcia and WASM-4 contributors | [ISC](wasm4-LICENSE.txt) |
| Uzem | Uzebox | David Etherton, Eric Anderton, Alec Bourque, Filipe Rinaldi, Sandor Zsuga, Matt Pandina, Torsten Paul | [MIT (notice in the source header)](uzem-MIT-notice.h) |
| FreeChaF | Fairchild Channel F | David Richardson and libretro contributors | [GPLv3](freechaf-LICENSE) |
| FreeIntv | Intellivision | David Richardson; Oscar Toledo G. (PSG, STIC, savestates); Joe Zbiciak (Intellivoice); Jason Carr (keypad overlays) | [GPLv2](freeintv-LICENSE) |
| O2EM | Magnavox Odyssey 2 / Videopac | Daniel Boris, O2EM contributors and libretro contributors | [Artistic License 2.0](o2em-COPYING) |
| Beetle PC-FX | NEC PC-FX | Mednafen and libretro contributors | [GPLv2; component notices apply](beetle_pcfx-COPYING) |
| Mesen | NES / Famicom (HD packs) | M. Bibaud (Sour) and libretro contributors | [GPLv3](mesen-LICENSE); [README](mesen-README.md) |

See [additional notices](license-sources.json) for the pinned upstream
paths, hashes and attribution blocks. Identical texts can share a local
file. `additional_source_references` records those mappings. The supplemental
files cover dependencies in the reference trees, including optional ones.
For Mupen64Plus-Next see also the [GLideN64 license](mupen64plus_next-GLideN64-LICENSE.txt).

## Support libraries and resources

- libretro API headers: libretro contributors, MIT; see `libretro-api-MIT.txt`.
- rcheevos 12.5.0: RetroAchievements contributors, MIT; see `rcheevos-LICENSE.txt`.
- Vulkan headers: Khronos contributors; see `Vulkan-Headers-LICENSE.md`.
- MoltenVK: Khronos/MoltenVK contributors, Apache-2.0; see `MoltenVK-LICENSE`.
  The binary was taken from RetroArch revision `df16ef193cbe385b87e8a1cf27b66da35bf3c0e0`;
  this revision is not asserted to be a MoltenVK source revision.
- PPSSPP resources preserve `LibretroSystem/PPSSPP/LICENSE.TXT` and the original
  shader, font and other resource notices in the IPA.

## Distribution conditions

Snes9x, Genesis Plus GX (including Wide), PicoDrive and FinalBurn Neo carry
non-commercial conditions. FinalBurn Neo also explicitly restricts monetary
profit and donation solicitation for projects using its source. This archive
does not grant permission for commercial use, sale, paid access, promotional
use or fundraising contrary to those terms. The complete upstream texts govern.

The sixteen cores added on 14 October 2026 (Beetle PCE Fast to Uzem in the
table above) carry GPL, MIT, zlib, ISC or public-domain terms; none of them
adds a non-commercial condition. The four cores added after them the same
day (FreeChaF to Beetle PC-FX) carry GPL or Artistic License 2.0 terms, add
no non-commercial condition and embed no console firmware: FreeChaF's
replacement for the Channel F BIOS is its own code. Mesen, added on 20
October 2026 as the NES engine that reads HD packs, carries GPLv3 terms, adds
no non-commercial condition and embeds no firmware (the Famicom Disk System
BIOS stays a file the user provides).

RewindBox ships no proprietary console BIOS or firmware. No packaged core embeds a
manufacturer's BIOS; three embed free replacements written by their
communities: a5200 the AltirraOS 5200 kernel (Avery Lee, all-permissive
notice in its source), PokeMini its FreeBIOS (GPLv3) and Ardens the open
Arduboy bootloaders (Cathy3K, MIT). Cores whose binaries embed original
firmware (vecx: Vectrex system ROM; Virtual Jaguar: Atari boot ROMs and CD
BIOS) are not packaged.

GPL and MPL obligations remain applicable to their respective components.
The host project's GPL does not replace core licenses or resolve combined-work
license compatibility. Adding attribution alone is not a compliance clearance.

## Source provenance and known limitation

`license-sources.json` records immutable upstream revisions and SHA-256 hashes
for the retrieved license documents. Those are **license reference snapshots**,
not attestations that those revisions produced the buildbot binaries. Azahar
is built by RewindBox from the official source of 2127.0-rc5 (revision
`6f293a24daa292bd02b4ffee1a2adb5435e1ae00`, archive `azahar-unified-source-2127.0-rc5.tar.xz`)
with `native/azahar/rewindbox-jit.patch` (the RewindBox JIT interface). Its
upstream license is the same text at that revision and at the 2127.0-alpha1
revision `5f3306d13cab40bbd5cf38f2cf3ae8b6e6eedca6` of the license snapshot.
DeSmuME is built by RewindBox from libretro/desmume
`95b4d798731caa809125b6c3c11d17cc332ff6ef` (the revision of its license snapshot)
with `utils/arm_jit` of TASEmulators/desmume `b549f71b83287f265b6d74b9e77ef5d98a617190`
and `native/desmume/arm64-jit-abi.patch` (its AArch64 JIT on the RewindBox JIT
interface); `arm_jit.h` is GPL-3.0-or-later, so this build is distributed under
GPLv3. Beetle PSX and Beetle PSX HW are built by RewindBox from
`10e4b0c6ceae20daa65ddf436a4445dddd0982d2` (the revision of their license snapshot)
with `native/beetle-psx/lightrec-jit-abi.patch` (Lightrec on the RewindBox JIT
interface), distributed under GPLv3 with GNU Lightning; Lightrec's source files
are LGPL-2.1-or-later (SPDX) while its upstream `COPYING` holds the LGPL 2.0
text, so `LGPL-2.1.txt` is included as well. Mupen64Plus-Next is built by
RewindBox from libretro/mupen64plus-libretro-nx
`8623e490a8773fcb6c10f424cebbdb0ac44e88ea` with
`native/mupen64plus-next/arm64-jit-abi.patch` (its ARM64 `new_dynarec` on the
RewindBox JIT interface, with ParaLLEl-RSP disabled so HLE and CXD4 RSP are
kept without GNU Lightning); its upstream `LICENSE` text (GPLv2) is identical
at `12edd2c74a517ff86dfa8cfc71ad75e4c10486d5` and at
`8623e490a8773fcb6c10f424cebbdb0ac44e88ea`. PPSSPP is built by RewindBox from
hrydgard/ppsspp `v2.0.1` (`267700baf996270cbc17dc8df31d6f817f6a25b2`, with its
13 pinned submodules and `assets/` refreshed into `LibretroSystem/PPSSPP`) with
`native/ppsspp/rewindbox-jit.patch` (dual-mapped ARM64 CPU and vertex decoder
JIT on the RewindBox JIT interface and upstream Darwin atomic view reservation);
its upstream `LICENSE.TXT` text (GPLv2 or later) is identical at
`761cf347e6177770e441eb3ab901033116de6a9b` and at
`30ac244e064748164c2ea4a135a597761aa1ab63`.

`Libretro-native-identity.json` in the IPA records the downloaded archives,
pre-signing binary hashes, retrieval dates and upstream repositories. The
original buildbot delivery did not supply an exact source commit or complete
Corresponding Source package for each binary. This release preserves that
limitation explicitly; the reference snapshots must not be represented as a
complete Corresponding Source delivery for all cores. Obtain the matching buildbot sources
and build inputs before making such a claim.

## Actual binary source evidence

The [current and historical provenance inventory](../../../docs/EMBEDDED_RUNTIME_PROVENANCE.md)
preserves the original 34-core Build 479 evidence and separately identifies the
later Mesen addition and source-built PPSSPP replacement. In that historical review, 32 of 35 cores lacked
a reviewed source-build attestation. The source-built cores described above
have separate, newer records. License-reference snapshots alone do not identify the source that
produced a binary. The [next-release review](../../../docs/RELEASE_NEXT_LICENSE_REVIEW.md)
also records the new dependency notices and remaining license questions.
