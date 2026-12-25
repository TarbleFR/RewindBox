# RewindBox (iOS fork of NeoStation) — Third-Party Notices

These notices are used by the RewindBox build packager. Updates to this directory
apply to subsequent builds and do not rewrite previously published IPAs.
The complete 35-core development reference collection is in `libretro/`; the post-0.0.7
packager verifies its hashes and embeds it under `Legal/Libretro/`.

The full maintained attribution record is:
https://github.com/TarbleFR/RewindBox/blob/Claude/docs/LEGAL_AND_CREDITS.md

The exact 0.0.1 source/binary identity manifest is:
https://github.com/TarbleFR/neostation-ios/blob/main/docs/RELEASE_0.0.1_SOURCE_MANIFEST.md

Primary credited projects include NeoStation, Dolphin/DolphiniOS, Provenance-Emu/iCube, RPCS3,
XITRIX, ARMSX3, ARMSX2/PCSX2, StikJIT, RetroArch/libretro, Mesen,
PPSSPP, libarchive, the LZMA SDK, ps2ktxpak, GameDB/GameDB-PS3, ScreenScraper
and RetroAchievements. The engine notices also credit MeloNX/Ryujinx,
LibHac, Melo-Controller, XeniOS/Xenia, S2Arm, Azahar/Citra, Mednafen,
DeSmuME, Mupen64Plus and the other Libretro projects. KartPad/WiiCompiled
and Dusklight (with Aurora and Borealis), embedded in earlier builds only, are
no longer included.

Each component remains under its own applicable license and copyright notices.
Nothing in this file relicenses third-party software, game content, trademarks
or datasets.

The second source-rights review records unresolved permission, FBNeo/Patreon,
source-correspondence and overlay-notice findings:
https://github.com/TarbleFR/RewindBox/blob/main/docs/SOURCE_RIGHTS_REVIEW_2026-10-18.md
On 18 December 2026, Patreon solicitation was removed from the repository
(`.github/FUNDING.yml`, `.github/SUPPORT.md`) and app source (`AboutSettingsContent`),
taking effect in the next IPA build (historical IPAs remain unchanged).
Credits and included license texts do not establish complete redistribution
clearance. Additional verified upstream cheat notices are archived in the
source repository at `docs/licenses/cheats/`. The next-release packager copies
them to `Legal/Cheats/` and includes the catalogue/creator registers in
`Legal/Catalogs/`; it also checks the new reader/dependency notice hashes.
These changes do not attest that the additions are present in an already
delivered IPA. The preparation record is:
https://github.com/TarbleFR/RewindBox/blob/Claude/docs/RELEASE_NEXT_LICENSE_REVIEW.md

Exact package archive sources, local modifications and engine source records:
https://github.com/TarbleFR/RewindBox/blob/Claude/docs/SOURCE_CODE_ACCESS.md
The continued review adds native package notices under `Legal/Packages/`,
identified engine dependency notices under `Legal/Engines/` and source/build
resolution evidence under `Legal/Sources/`. The existing
Flutter notice collection and CocoaPods acknowledgements are retained. A
Dart wrapper's license does not replace the licenses or terms of its native
dependencies; the package-specific inventory preserves that distinction.

`RewindBox-MODIFICATIONS.md` identifies the source revisions and changes
for the engines and their iOS integrations. See `azahar_metal/LICENSE.txt`
and `beetle_metal/LICENSE.txt` for the standalone Metal builds, `libretro/`
for the cores, `xenios/` for XeniOS and `Legal/S2Arm` for the experimental
S2Arm engine in builds that include it. The source and license index is
https://github.com/TarbleFR/RewindBox/blob/Claude/docs/LEGAL_AND_CREDITS.md#engine-licenses

Package notices follow each package's own terms. NeoSwap has MIT,
GPL-2.0-or-later and GPL-3.0-or-later headers. See `Legal/Packages` for its
file list and for the NeoStation `external_folder_access` MIT declaration,
whose original copyright notice still needs confirmation. The Gamepads
forks retain their MIT notices. flutter_7zip and Xenia carry separate terms.

Code from FAAD2 is copyright (c) Nero AG, www.nero.com

See `Legal/Engines` for the Azahar dependencies, FAAD2, the Beetle codecs,
Metal presentation libraries and bridge headers. `Legal/Libretro` includes
the Avery Lee Altirra notice and the dependency records in license-sources.json.

## Dolphin Cached Interpreter (CIR) and PsNeon (Provenance-Emu/iCube)

Dolphin's automatic JIT-less fallback uses the optimized Cached Interpreter
("CIR": direct-threaded tail-call record chaining, specialized micro-ops,
micro-op fusion/pairs, BAT-table direct-pointer loads/stores, static/dynamic
block linking, branchless performance monitor, Memcheck fast-path) and ARM64
NEON paired-single math (`PsNeon`) adapted from **Provenance-Emu/iCube**:

- Repository: https://github.com/Provenance-Emu/iCube
- Pinned source commit: `13cb37e214e45c55b57bff1a7c40be30e5218716`
- Authors / Copyright: Dolphin Emulator Project contributors; **Joseph Mattiello**
  and **Provenance-Emu / iCube** contributors
- License: **GPL-2.0-or-later** (per-file SPDX headers preserved in
  `packages/dolphin_internal_bridge/core/iCube*.inc` and applied via
  `build-utils/patch_dolphin_internal_core_v2.py`; full GPL-2.0 text in
  `Dolphin-COPYING.txt` and `engines/Dolphin-GPL-2.0-or-later.txt`).

## Mario Kart Wii Wiimmfi patch data (Wiimms SZS Tools — earlier builds only)

Earlier builds carrying Dolphin Wiimmfi ABI 8 used data derived from Wiimms
SZS Tools 2.42a by Dirk Clemens (Wiimm),
https://github.com/Wiimm/wiimms-szs-tools, `project/src/lib-staticr.c` at
`246fdb38d7c2fb3054b8f8528e11dc8f17691750`, GPL-2.0-or-later. Wiimmfi and its
patcher were removed from DolphiniOS on 10 December 2026; this notice is kept
for the earlier builds that embedded it.

## RetroAchievements disc reader (libchdr)

So that RetroAchievements identifies .chd and .cso images, the libretro bridge
compiles a pinned copy of libchdr (https://github.com/rtissera/libchdr,
`47d794151b2b64f6aba60304e6480f4f5a2bc24b`, BSD-3-Clause) with its LZMA SDK
decoder (public domain) and the single-file Zstandard decoder (BSD, the option
taken of zstd's BSD or GPLv2 choice). Their texts are in
`libretro/RA-disc-reader-NOTICES.txt`; dr_flac, which libchdr includes, is
public domain or MIT-0. rcheevos (MIT) is in `libretro/rcheevos-LICENSE.txt`.


## Bundled System Art: RewindBox Glacier

The `rewindbox-glacier` System Art pack (version 1.0.0, 121 portraits) and the
Glacier menu background and navigation glyphs are embedded in the application
and installed offline. The portraits are AI-assisted studio illustrations;
BAXY / baxysquare Systematic views (MIT, https://github.com/baxysquare/baxy-retroarch-themes)
and the libretro retroarch-assets Systematic renders (CC BY 4.0,
https://github.com/libretro/retroarch-assets) guided some silhouettes. The pack omits the original
BAXY and Libretro reference images. The separate Switch 2 tile uses the
Nintendo logo supplied by the maintainer. The CC BY 4.0 credit does not
apply to that logo. See `RewindBox-Glacier-ATTRIBUTION.md` and
the pack's own `CREDITS.md`, `credits-silhouettes.json`, `BAXY-README.md` and
`CC-BY-4.0.txt`. Console and product names identify the systems; trademarks
belong to their owners.

## Remote System Art

### NeoAssets public catalogue (current official source)

System Art discovery now uses the official NeoAssets public API:
https://neoassets.dev/app/sap
https://api.neoassets.dev/api/v1/packs

The official API publishes each approved pack's real author, source folder,
individual system IDs and CDN file URLs. Only user-selected images are fetched
from `https://cdn.neoassets.dev/` and cached on device; the IPA does not embed
or mirror any of these community images. The public catalogue contained 20
approved packs and 1,710 background files on 21 October 2026, including a
mixed GIF/WebP pack. The full individual pack/author/source register is:
`docs/system-art/NEOASSETS_SOURCES.md`

No blanket image-redistribution license can be inferred from publication on
NeoAssets. Original artists retain their rights and conditions; all console
logos and trademarks remain protected independently. The app preserves the
authors and AI flags published by the API.

### NeoStation Assets

Optional System Art is fetched at runtime from:
https://github.com/misobadev/neostation-assets

That repository licenses its original creative backgrounds and custom icons
under **CC BY-NC-SA 4.0**. Attribution to the NeoStation project is required;
the license includes NonCommercial and ShareAlike conditions. Console logos and
other trademarks remain owned by their respective holders.

### RiiSU / iiSU

RiiSU is a curated external System Art pack fetched on demand:
https://github.com/mult1v4c/RiiSU

RiiSU credits **iiSU Interpreted for ES-DE** for the system art icons and
**iiSU Network** for the original inspiration:
https://github.com/VictorUnlocked/iisu-interpreted-es-de
https://iisu.network/

No standalone RiiSU license file was visible when this integration was added.
NeoStation therefore keeps the artwork hosted by the original project and does
not treat it as NeoStation-owned or generally redistributable material.

### Canvas (ES-DE)

Canvas (ES-DE) is a curated external System Art pack fetched on demand:
https://github.com/zenandiko/canvas-es-de

It is zenandiko's Canvas-Capsule custom edition of the original Canvas theme
for ES-DE by **Siddy212**, with artwork and layouts credited to **fagnerpc**.
The original README cites CC BY-NC-SA 2.0 and its LICENSE contains CC0 1.0.
See [Canvas attribution](Canvas-ES-DE-ATTRIBUTION.md) for both revisions.

zenandiko's repository carries an MIT license file; its README states personal,
non-commercial use only and that game artwork, logos and trademarks belong to
their respective owners. NeoStation keeps the artwork hosted by the original
project and does not treat it as NeoStation-owned or generally redistributable
material.

## Unified cheat catalogue — development source credits

The historical publication used by private Builds 478–479 contained 51 source
profiles. The current publication has 50 active profiles; eight Pokémon France
programs remain withheld pending permission. All collection credits, upstream URLs, pinned revisions, input hashes,
recorded rights notices and import scopes are documented at:
https://github.com/TarbleFR/neostation-ios/blob/main/docs/CHEAT_CATALOG_SOURCES.md

Original code and patch authors retain their rights and per-program provenance.
Libretro-derived data keeps its CC BY-SA 4.0 identification, the skyzyx database
its Unlicense notice, and the Luckysugar / authored Artemis PKG inputs their MIT
notices. Other inputs keep their own recorded terms or unspecified data rights;
the frontend GPL does not relicense them. Source profiles and program variants
must not be presented as counts of unique projects or games.

This attribution update applies to subsequent builds; it does not rewrite an
already delivered IPA or publish a new official release.

## Optional cheat catalogue source

The RE4 PAL G4BP08 catalogue adapter fetches the author's public WIIRD topic
on demand from gc-forever. Credits: **Ralf / Ralf@gc-forever** and any authors
named beside each code. Source: https://www.gc-forever.com/forums/viewtopic.php?t=2145

The catalogue is not bundled in NeoStation. Imported entries retain the author
and source URL; attribution is not an endorsement or a claim to relicense the
creator's work. The source does not specify a disc revision.


## ARMSX2 2.6 shader runtime and presets

ARMSX2 iOS `iOSv2.6.1` uses **librashader 0.12.0** for its native Metal shader
chains. librashader is by **Ronny Chan / SnowflakePowered and contributors**.
The embedded C API is pinned to commit
`87e8a97b50516d997defeaa168173dcd185d4022`; its upstream package declares
`MPL-2.0 OR GPL-3.0-only`. Source and the upstream license notices are available at:
https://github.com/SnowflakePowered/librashader/tree/87e8a97b50516d997defeaa168173dcd185d4022

The bundled preset sources, their original copyright/license headers and
`ARMSX2Core.framework/shaders/ATTRIBUTION.md` are preserved from the official
ARMSX2 tag. The attribution file identifies each bundled shader's author and
license. Optional downloaded RetroArch presets keep their upstream source files
and notices as supplied by the pack; each file remains under its own license.

## Shader kit: glslang, SPIRV-Cross and the official shader catalogs

Since Build 450, NeoStation's shader kit (`packages/neo_shader_kit`) compiles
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

The shader catalogue records 982 presets from `libretro/slang-shaders`
at `e1d75632a205c70f14a4cc947c46d5abb7b3f7f1` and five additions at
`9230b1f24a6d0f28febe61711c0b255c4926b231`. Selected files are fetched
from the recorded revision and checked against the catalogue. The authors
and file-specific licenses in the shader headers still apply. Previews come
from **libretro/shader-previews** (commit
`2adabb17c594c0eafd58bac2d3c93a1a9d4e7631`) when the player opens a preset.
`dolphin-catalog.json` lists Dolphin's own post-processing shaders, shipped
with the Dolphin core in `Sys/Shaders` (Dolphin repository, GPL-2.0-or-later).

Dolphin shaders a player imports (for example a Mattias CRT port) stay on the
device; NeoStation neither bundles nor distributes them.

## Controller skins and community catalogs

- **Catalog:** [Provenance-Emu/skins](https://github.com/Provenance-Emu/skins),
  maintained by the Provenance project and its community.
- **Other catalogs:** DeltaStyles, Delta Skins, PocketArch and Libretro
  common-overlays; their maintainers and each original skin/overlay creator
  retain their own rights and terms.
- **Format reference:** [Delta / DeltaCore](https://github.com/rileytestut/DeltaCore),
  by Riley Testut and contributors.
- **Artwork:** the individual creators credited by each skin or catalog entry.

NeoStation reads the external catalog at
https://provenance-emu.com/skins/catalog.json, with
https://raw.githubusercontent.com/Provenance-Emu/skins/main/catalog.json as fallback.
The catalog identifies skins; it does not transfer ownership of their artwork.

The embedded Libretro frontend supplies NeoStation default skins and installs
community skins only at the user's request. Third-party skin packs are not
bundled. Imports retain available catalogue-level fields and the original
download URL, or identify a local file import. Overlay conversion now preserves
the original CFG, specific creator metadata, license URI and applicable ancestor
notices with a new installation. Existing copies require reimport/replacement.
**RGPAD 1.5 is by DJM**, as stated in the original input:
https://github.com/libretro/common-overlays/blob/42c21b99889468a8e77fd7f002229ec16e2f9fa2/gamepads/rgpad/rgpad_modern.cfg
The collection declares CC BY 4.0:
https://creativecommons.org/licenses/by/4.0/
NeoStation converts the layout and packages selected images; supplied creator
and license notices must be preserved with these conversions. The import
preservation correction applies to subsequent app builds. Full overlay credits:
https://github.com/TarbleFR/neostation-ios/blob/main/docs/OVERLAY_SOURCES_AND_CREDITS.md
A missing author or license
must not be interpreted as a grant of redistribution rights; the application's
license does not relicense downloaded artwork.

Usage, compatibility and source references:
https://github.com/TarbleFR/neostation-ios/blob/Claude/docs/SKINS.md

## Ambient music: "Once Upon a Time (loop)"

- **Work:** "Once Upon a Time (loop)" by **TAD**,
  https://opengameart.org/content/once-upon-a-time-loop
- **License:** CC0 1.0 Universal (public domain dedication), as published on
  the OpenGameArt page of the work. CC0 asks for no attribution; the author is
  credited by courtesy.

NeoStation bundles it as the default ambient music of the menus
(`assets/sounds/once_upon_a_time_loop.ogg`, Build 448). The published MP3 was
cut to its exact music samples, its first 32 samples were cross-faded for a
seamless loop, and it was encoded as Ogg Vorbis by
`tools/ambient_music/build_ambient_music_asset.py`; the full notice is
`assets/legal/OnceUponATime-CC0-1.0.txt`. A music file chosen by the user is
copied to the device only and is never redistributed.

## Reading Library: Aidoku source catalogues and local books

NeoStation's reading Library can import **Aidoku** source catalogues that the
user adds by URL or file. It reads only their metadata: the repository index
(`index.min.json` / `index.json`), `source.json`, and the source icon inside a
`.aix` package. NeoStation never executes the WebAssembly code (`main.wasm`)
shipped in an `.aix` package and does not bundle or redistribute any
catalogue, package or source code.

- **Formats:** [Aidoku](https://github.com/Aidoku/Aidoku) (GPL-3.0) and the
  [aidoku-rs](https://github.com/Aidoku/aidoku-rs) SDK (MIT) define the `.aix`,
  `source.json` and repository index formats NeoStation recognises.
- **French source catalogue:**
  [Moomooo95/aidoku-french-sources](https://github.com/Moomooo95/aidoku-french-sources),
  by Moomooo95. That repository declares no licence. NeoStation does not copy
  its code or packages; the native Dart adapters for the sites it lists
  (Mangas Origines, LelscanFR, SushiScan, Sushi Scans, Manga Scantrad) are
  independent implementations written for the public websites. Credit for
  the original source list and site research goes to its author.
- **Websites:** every title, cover, chapter and image shown from an online
  source is fetched at the user's request from that website and remains the
  property of its owners. NeoStation does not host, mirror or provide content.

Local books (EPUB, PDF, CBZ, TXT) are files the user imports from Files; the
copies stay on the device. PDF rendering uses
[pdfrx](https://github.com/espresso3389/pdfrx) (MIT) with
[PDFium](https://pdfium.googlesource.com/pdfium/) (BSD-3-Clause), ZIP-based
formats (EPUB, CBZ) use the Dart [archive](https://pub.dev/packages/archive)
package (MIT), and EPUB/XHTML parsing uses the Dart
[html](https://pub.dev/packages/html) (BSD-3-Clause) and
[xml](https://pub.dev/packages/xml) (MIT) packages.

## Azahar 2127.0-rc5 — embedded Nintendo 3DS core, built by RewindBox

RewindBox builds its 3DS libretro core from the official source of
[Azahar 2127.0-rc5](https://github.com/azahar-emu/azahar/releases/tag/2127.0-rc5)
(source revision `6f293a24daa292bd02b4ffee1a2adb5435e1ae00`) with the modifications in
`native/azahar/rewindbox-jit.patch` of the RewindBox source repository: the
RewindBox JIT interface, through which the core takes its code buffers from the
executable memory the application prepares and runs its CPU and shader JIT only
when that interface is installed. This version is licensed under **GPLv3 or
later**, with the license included in the application under
`Libretro-Licenses/Azahar-LICENSE.txt`. The release provides the complete source
archive with dependencies (dynarmic 0BSD, oaknut MIT among them):
[azahar-unified-source-2127.0-rc5.tar.xz](https://github.com/azahar-emu/azahar/releases/download/2127.0-rc5/azahar-unified-source-2127.0-rc5.tar.xz).
FastInterp is credited to warmenhoven and the Azahar contributors.

## DeSmuME — embedded Nintendo DS core, built by RewindBox

RewindBox builds its Nintendo DS libretro core from
[libretro/desmume](https://github.com/libretro/desmume/tree/95b4d798731caa809125b6c3c11d17cc332ff6ef)
(source revision `95b4d798731caa809125b6c3c11d17cc332ff6ef`) with the AArch64 JIT
of the DeSmuME team (`desmume/src/utils/arm_jit`, by Patrick Herlihy of byte4byte
and the DeSmuME team) taken from
[TASEmulators/desmume](https://github.com/TASEmulators/desmume/tree/b549f71b83287f265b6d74b9e77ef5d98a617190)
(revision `b549f71b83287f265b6d74b9e77ef5d98a617190`), and the modifications in
`native/desmume/arm64-jit-abi.patch` of the RewindBox source repository: the
RewindBox JIT interface, through which the JIT writes its code into the executable
memory the application prepares and runs only when that interface is installed,
and corrections to the JIT and the interpreter. DeSmuME's files are licensed under
GPLv2 or later and `arm_jit.h` under GPLv3 or later, so this build is distributed
under **GPLv3**; the license texts are in `Libretro-Licenses/` and
`assets/legal/libretro/desmume-license.txt`.

## Beetle PSX and Beetle PSX HW — embedded PlayStation cores, built by RewindBox

RewindBox builds both PlayStation libretro cores from
[libretro/beetle-psx-libretro](https://github.com/libretro/beetle-psx-libretro/tree/10e4b0c6ceae20daa65ddf436a4445dddd0982d2)
(source revision `10e4b0c6ceae20daa65ddf436a4445dddd0982d2`) with its Lightrec
dynarec (Paul Cercueil, LGPL-2.1-or-later) and GNU Lightning (Free Software
Foundation, LGPL-3.0-or-later), and the modifications in
`native/beetle-psx/lightrec-jit-abi.patch` of the RewindBox source repository: the
RewindBox JIT interface, through which Lightrec writes its code into the executable
memory the application prepares and runs only when that interface is installed.
Beetle PSX and Mednafen are licensed under GPLv2 or later; with GNU Lightning these
builds are distributed under **GPLv3**. The texts of Lightrec and GNU Lightning
are in `Libretro-Licenses/` and `assets/legal/libretro/` (Lightrec's upstream
`COPYING` holds the LGPL 2.0 text; `LGPL-2.1.txt` is included for its
LGPL-2.1-or-later source headers).

## Beetle Metal Native Core (PlayStation) — standalone Metal 4 engine, built by RewindBox

RewindBox also builds a standalone native Apple Metal 4 PlayStation engine
(`BeetleMetalCore.framework`, with automatic Metal 3 fallback on iOS 18–25) from
the same [libretro/beetle-psx-libretro](https://github.com/libretro/beetle-psx-libretro/tree/10e4b0c6ceae20daa65ddf436a4445dddd0982d2)
base (`10e4b0c6ceae20daa65ddf436a4445dddd0982d2`, Lightrec + GNU Lightning,
`native/beetle-psx/lightrec-jit-abi.patch`) with RewindBox's native Metal GPU
renderer, presentation pipeline, CoreAudio sink and iOS bridge (`native/beetle_metal`,
`build-utils/beetle_metal`, `packages/beetle_metal_internal_bridge`), distributed
under **GPL-3.0-or-later** (`beetle_metal/LICENSE.txt`). It incorporates the
MIT-licensed SMAA lookup tables (`AreaTex.h`/`SearchTex.h`, Jimenez et al. 2013,
`engines/Beetle-smaa-LICENSE.txt`), AMD FidelityFX FSR 1 (EASU/RCAS) and CAS
MIT algorithms (`engines/Beetle-fsr1-LICENSE.txt`), `libretro-common` codec
notices (`engines/Beetle-libretro-common-*`), `rcheevos` v12.5.0 (MIT,
`libretro/rcheevos-LICENSE.txt`), and the MIT `BeetleMetalCoreABI.h` header
(`engines/BeetleMetalCoreABI-NOTICE.txt`). Optional Core ML upscaling models
imported by the player are not bundled and retain their own licenses.

## Mupen64Plus-Next — embedded Nintendo 64 core, built by RewindBox

RewindBox builds its Nintendo 64 libretro core from
[libretro/mupen64plus-libretro-nx](https://github.com/libretro/mupen64plus-libretro-nx/tree/8623e490a8773fcb6c10f424cebbdb0ac44e88ea)
(source revision `8623e490a8773fcb6c10f424cebbdb0ac44e88ea`) with its ARM64
`new_dynarec` enabled on the RewindBox JIT interface and the modifications in
`native/mupen64plus-next/arm64-jit-abi.patch` of the RewindBox source
repository: the JIT writes code into the 32 MiB dual-mapped arena the
application prepares, runs by default when that interface is installed, and
falls back to the cached interpreter otherwise; ParaLLEl-RSP (GNU Lightning) is
disabled while HLE RSP and CXD4 LLE RSP remain enabled. This build is
distributed under **GPLv2**; the license text is in `Libretro-Licenses/` and
`assets/legal/libretro/mupen64plus_next-LICENSE`.
The other embedded libretro cores retain their existing versions and licenses.


## HD texture RAR reader

The unified HD texture installer includes a read-only subset of
[libarchive 3.8.10](https://github.com/libarchive/libarchive/releases/tag/v3.8.10),
by Tim Kientzle and the libarchive contributors, for RAR4/RAR5 extraction.
The vendored sources retain their copyright and permissive licence notices;
BLAKE2's CC0 option is used where offered. The complete notices are bundled as
`NeoTextureCatalog.bundle/libarchive-LICENSE.txt`. The exact source hashes,
selected files and local integration changes are recorded in
`packages/neo_texture_catalog/ios/ThirdParty/libarchive/`.
NeoStation does not include WinRAR, the UnRAR SDK, a RAR writer or an external
extraction executable. Textures continue to be downloaded from the original
creator links, with their separate credits and distribution terms.

## HD texture readers and catalogue metadata

The [LZMA SDK](https://www.7-zip.org/sdk.html) 24.09, by Igor Pavlov, provides
the 7z decoder. Its public-domain declaration and original source headers are
preserved in `textures/LZMA-SDK-Public-Domain.txt`. This does not relicense all
of 7-Zip under that declaration; only the identified SDK subset is covered.

The ARMSX2 texture-reader headers come unmodified from `iOSv2.6.0`, revision
`9d989ca933a85bb2f1d111fd3b9e5742ac7d2fbe`, under GPL-3.0-or-later. Their
SPDX headers and the existing full ARMSX2 GPL text are retained. The ps2ktxpak
catalogue metadata retains its original MIT notice, separate from rights in
the listed texture packs. Original texts, copied-source hashes and provenance
are in `textures/license-sources.json`; future packaging includes this complete
collection under `Legal/Textures/`.

Each pack's artists, authors, upstream links and stated terms remain distinct
from the software licenses above. The creator supplement also preserves
verified author names where frozen catalogue fields are incomplete:
https://github.com/TarbleFR/neostation-ios/blob/Claude/docs/HD_TEXTURE_SOURCES_AND_CREDITS.md

## PPSSPP 2.0.1

PPSSPP by Henrik Rydgård and contributors is integrated at tag `v2.0.1`,
revision `267700baf996270cbc17dc8df31d6f817f6a25b2`. See
`libretro/ppsspp-LICENSE.TXT` for the core and `native/ppsspp/source.json`
in the source repository for the build inputs. Selected dependency notices
and checksums for the 2.0 series are at
https://github.com/TarbleFR/RewindBox/tree/Claude/docs/licenses/ppsspp-2.0

The `Legal/PPSSPP` manifest identifies the v2.0 notices and the texts
shared with the historical collection. The v2.0 FFmpeg configuration
declares LGPL 2.1 or later. The libkirk source has its own GPLv3-or-later
notice. See the separate file records for conditions and scope.

## Rebuilt PPSSPP core and dependency notices (historical Build 497)

The earlier rebuilt PSP core used PPSSPP revision
`1bd28b0d634d4ec31acb7092563f3e1e247d1e9c`, by Henrik Rydgård and
contributors. Its original GPL-2.0-or-later and PSPSDK notices are preserved
alongside notices for the pinned FFmpeg and other reviewed dependency sources
in `ppsspp/license-sources.json`. The reference collection is retained in
`Legal/PPSSPP/` with its exact source references and hashes.

This software is based in part on the work of the Independent JPEG Group.
The original IJG notices are retained in `ppsspp/FFmpeg-IJG-Notices.txt`.
FFmpeg's disabled GPL/nonfree/version3 flags coexist with a GPL-v2-or-later
license string in the reviewed build template. Both full license texts and
the configuration evidence are preserved; no LGPL-only classification or
complete binary clearance is inferred. See `ppsspp/BUILD-LICENSE-RECORD.md`.
Conditional and source-build dependencies keep their own terms; inclusion
in this notice inventory does not assert that each reaches the executable.

## MeloNX integration references

The embedded integration uses MeloNX, LibHac and Melo-Controller.
See `melonx/SCOPE.md` for the root MIT notice and the GPLv3 statement
in the README at the same revision. The discrepancy remains unresolved.
The separately pinned Melo-Controller is GPLv3.
An upstream list does not prove which source/configuration produced a bundled
native dependency. See the next-release review before binary distribution.

## XeniOS (Xbox 360) and Apple Metal Shader Converter

The Xbox 360 playlist embeds XeniaCore, built from XeniOS (Xenia for iOS,
https://github.com/xenios-jp/XeniOS) at `a743863e5a1d0c773e113d7ac262d81ee1bea1a2`
with RewindBox's guarded adaptation patch (`build-utils/xenia/`). XeniOS is
BSD-3-Clause (`XeniOS-BSD-3-Clause.txt`); its third-party notices are in
`xenios/XeniOS-Acknowledgements.json` and inside `XeniaCore.framework`. Its
DXBC checksum entry has an empty text there: `XeniOS-DXBC-notices.txt`
completes it with AMD's MIT licence (GPUOpen-Archive/common-src-ShaderUtils
at 545195d7) and the RSA Data Security, Inc. 1990 MD5 notice; the code is
derived from the RSA Data Security, Inc. MD5 Message Digest Algorithm, and
XeniOS's DXBCChecksum.cpp is adapted from AMD's, not identical to it.
Boost.Context (BSL-1.0, text in the acknowledgements) reaches the Core through
`make_`, `jump_` and `ontop_arm64_aapcs_macho_gas.S` of boostorg/context at
d2142b69 (Edward Nevill and Oliver Kowalke, 2015). Howard Hinnant's date
library (MIT per file, XeniOS `third_party/date` at f94b8f36), compiled into
the Core through `src/xenia/base/chrono.h`, is not in XeniOS's
acknowledgements: `xenios/date-LICENSE.txt` and `xenios/date-notices.txt`
complete them. miniaudio (public domain or MIT-0) and microprofile
(unlicense.org), also compiled, need no notice.

FFmpeg (libavutil, libavcodec, libavformat, libswresample; LGPL version 2.1
or later, as its build configuration states) and libmspack (LGPL version
2.1) are linked statically into XeniaCore; their licence texts are in
`xenios/XeniOS-Acknowledgements.json`. Their exact sources, at the XeniOS
revision above: FFmpeg from https://github.com/has207/FFmpeg (branch
`xmaframes`) at `dfc5a3993b405f3a8b382756828cdfae06380c8b`, configured by
XeniOS's `third_party/ffmpeg-xenia`; libmspack in XeniOS's
`third_party/mspack`. With them, the XeniOS sources and RewindBox's build
recipe (`build-utils/xenia/` and `packages/xenia_internal_bridge/core/` in
this app's source archive), XeniaCore.framework can be rebuilt with a
modified FFmpeg or libmspack and put back in the app.

Up to XeniOS 2.3.2, XeniaCore used Apple's Metal Shader Converter runtime
(`Frameworks/libmetalirconverter.dylib`) only to convert Xbox 360 shaders,
and RewindBox shipped it beside the Core. Since XeniOS 2.3.5 the Core
compiles its shaders with spirv2air (BSD-3-Clause, in the acknowledgements)
and loads no shader converter: a build with that Core ships none. For the
builds that shipped it: it is Apple software under Apple's « Software License Agreement for Metal
Shader Converter » (EA1844, 5/31/2023; `metal-shader-converter/`), with
Apple's acknowledgements for the components it contains (zlib/libpng, MIT,
BSD-2-Clause, LLVM/NCSA). The headers alone are Apache-2.0. The runtime is
shipped with its bytes unchanged apart from the code signature iOS requires,
for free private builds only; it is not sold, rented, hosted or sublicensed.
EA1844 is the licence of Apple's official Metal Shader Converter 4.0 beta 3
package; that package's iOS library is another build than the shipped one
(same code and data, different build identity), so the exact Apple installer
of the shipped bytes is not identified. Open points recorded by the
maintainer's dossier (`docs/evidence/xenia-metal-shader-converter/README.md`)
are not resolved by this notice: point 1 is partly answered, the provenance
of the shipped bytes and re-signing under clause 2.E remain open.

## Game boxes, cover scans and manuals

The 3D viewer displays existing user-supplied or ScreenScraper artwork and
downloaded manuals. The scan, artwork and text retain their original rights;
rotating, sharpening, recognizing or translating them grants no new ownership.
Apple Vision, NaturalLanguage and Translation are platform frameworks used by
the reader. NeoStation does not bundle an Apple translation-model package.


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

## On-device Remote Pairing (iOS 27+) — idevice, tokio, socket2

RewindBox's optional on-device Remote Pairing helper (`native/rewindbox-pairing-ffi`,
linked privately into `stikjit_bridge`) uses:

- **idevice** by Jackson Coxson (https://github.com/jkcoxson/idevice), pinned to
  commit `7bd551c16c6dd2e058740d85a2d9399a51a776e9`, `remote_pairing` feature,
  declared **MIT** in `idevice/Cargo.toml` and `README.md` (see
  `assets/legal/idevice-MIT.txt`).
- **tokio** (https://github.com/tokio-rs/tokio), **MIT**.
- **socket2** (https://github.com/rust-lang/socket2), **MIT OR Apache-2.0**.

No code from `StikDebug/StikPair` or `StikDebug/StikDebug` is copied. Generated
pairing files are stored exclusively inside RewindBox's private container
(`Application Support/StikJIT/pairing.mobiledevicepairing`), excluded from
backups, and never exported.
