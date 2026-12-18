RewindBox — independent iOS/iPadOS fork, maintained by TarbleFR.
Renamed on 21 October 2026. The upstream authorship and original notices below are preserved.
Support: https://github.com/TarbleFR/RewindBox/issues

NeoStation - Emulation Hub
Copyright (C) 2025-2026 Miguel Soto <miguelsotobaez@gmail.com>

Modified iOS port and iOS-specific adaptations:
Copyright (C) 2026 TarbleFR
Modified for iOS beginning August 2026.

This repository contains a modified version of the upstream NeoStation project.
The upstream project and its contributors retain attribution for their original
work. The iOS-specific changes in this repository are maintained independently
and do not imply endorsement by the upstream maintainers or by any integrated
third-party project.

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version where the original licensing permits.

This program is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
GNU General Public License for more details.

You should have received a copy of the GNU General Public License
along with this program. If not, see <https://www.gnu.org/licenses/>.

---

## Engine notices

The [engine index](docs/LEGAL_AND_CREDITS.md#engine-licenses) links to the
license texts, credits and source records for this branch. See the
[integration and modification record](assets/legal/RewindBox-MODIFICATIONS.md)
for changes by RewindBox in 2026.

- Dolphin + — Dolphin Emulator contributors, OatmealDome / DolphiniOS contributors, and [Provenance-Emu/iCube](https://github.com/Provenance-Emu/iCube) contributors (Joseph Mattiello et al., CIR Cached Interpreter & PsNeon). [Dolphin COPYING](assets/legal/Dolphin-COPYING.txt) · [GPL-2.0-or-later](assets/legal/engines/Dolphin-GPL-2.0-or-later.txt) · [Third-party notices](assets/legal/THIRD_PARTY_NOTICES.md)
- S2Arm + (experimental) — Copyright 2026 S2Arm contributors.
  RewindBox adapted the engine for iOS. [Apache-2.0](docs/licenses/s2arm/S2Arm/LICENSE) · [NOTICE](docs/licenses/s2arm/S2Arm/NOTICE) · [Changes and dependencies](docs/licenses/s2arm/RewindBox-S2Arm-NOTICE.txt)
- Azahar + — [Metal renderer](assets/legal/azahar_metal/LICENSE.txt) · [Azahar 2127.0-rc5 and dependencies](docs/licenses/azahar/)
- Beetle PSX + — [Metal renderer](assets/legal/beetle_metal/LICENSE.txt) · [Libretro components](assets/legal/libretro/LIBRETRO_CORES.md#credits-and-license-texts)
- PPSSPP 2.0.1 — [Core](assets/legal/libretro/ppsspp-LICENSE.TXT) · [Dependency notices](docs/licenses/ppsspp-2.0/)
- XeniOS 2.4.1 — [License](assets/legal/xenios/XeniOS-LICENSE.txt) · [Acknowledgements](assets/legal/xenios/XeniOS-Acknowledgements.json)

[Public Build 721 notice review](docs/LICENSE_REVIEW_0.0.11.md)

## Published versions

[Latest release](https://github.com/TarbleFR/RewindBox/releases/latest) · [0.0.11 / Build 721](docs/releases/0.0.11.md) · [Delivery record](docs/evidence/rewind721/delivery.json)

HISTORICAL PUBLIC RELEASE — 0.0.10 / BUILD 559

https://github.com/TarbleFR/RewindBox/releases/tag/0.0.10
Build 559 recipe: fb0a80e7da6ecade04f0503a48ffaab507263dc4.
Its internal app version was 0.0.8. See the [Build 559 delivery record](https://github.com/TarbleFR/RewindBox/blob/9e7bed794e71afde8817c6201cfdf4c72b1ae761/docs/evidence/rpcs3-cell559-delivery.json). The Build 530 source records
below and the linked historical source audits are release-specific; they
do not attest complete source or rights clearance for later builds.

HISTORICAL PUBLISHED IOS RELEASE — FIX 0.0.9 / BUILD 530

GitHub release title: fix 0.0.9
Tag: 0.0.9-fix.1
https://github.com/TarbleFR/RewindBox/releases/tag/0.0.9-fix.1

Published IPA: RewindBox-Build530.ipa
https://github.com/TarbleFR/RewindBox/releases/download/0.0.9-fix.1/RewindBox-Build530.ipa
GitHub asset size: 186,305,438 bytes

Build number: 530; embedded Info.plist marketing version: 0.0.8.
"fix 0.0.9" is the GitHub release title; it is not the bundle marketing version.
The preceding published 0.0.9 / Build 527 remains a separate release.

Exact compiled application source:
3f0c706afe1d0faa635465517871a500c3289582
https://github.com/TarbleFR/RewindBox/tree/3f0c706afe1d0faa635465517871a500c3289582

Build 530 publication workflow/target:
97d68263ed64a7a7e38a715627a3851d40c679d9
Successful complete GitHub Actions release run:
https://github.com/TarbleFR/RewindBox/actions/runs/40156236364

Embedded engine Core source:
ab6d87ebb8b33d0151953b1b9ea7cefaab7a4b12
https://github.com/TarbleFR/RewindBox/actions/runs/40152134234
Pinned upstream engine source and reconstructed dependencies:
build-utils/melonx/source.json

Retained RPCS3 source-built Core 528:
17ee65469c39e560c91fdb6d55604ab590992f59
https://github.com/TarbleFR/RewindBox/actions/runs/40142369420
All 35 Libretro core identities recorded for Build 530 are present in that package.
Third-party licenses, original authorship and the per-core source gaps remain
authoritative in assets/legal/ and docs/EMBEDDED_RUNTIME_PROVENANCE.md.

The compiled IPA includes Legal/BUILD_SOURCE_IDENTITY.json and
Legal/Sources/BUILD_SOURCE_EVIDENCE.json, which point to its immutable host
source archive and recorded dependency inputs. The latter explicitly states
complete_corresponding_source_attested: false.
Full release-specific sources, verification scope and remaining obligations:
docs/RELEASE_0.0.9_FIX_1_SOURCE_MANIFEST.md
Source retrieval instructions: docs/SOURCE_CODE_ACCESS.md
Engine and package audits: docs/ENGINE_CORRESPONDING_SOURCES.md,
docs/PACKAGE_SOURCES_AND_LICENSES.md and docs/LEGAL_AND_CREDITS.md.

Automated iOS simulator, engine and signing/package validations passed;
long-session real-iPhone gameplay is not attested for every engine.
This documentation does not relabel any upstream license or claim complete
redistribution clearance. Proprietary game keys/firmware are not bundled.

---

HISTORICAL PUBLISHED IOS BASELINE — 0.0.8 / BUILD 480

Historical GitHub release:
https://github.com/TarbleFR/neostation-ios/releases/tag/0.0.8

Original compiled build source:
7493d9babe20be1b2939e21a1051a72da8fb5d01

Historical release packaging source:
bcca4e4a4dc89a96b1dde05d66436af54efd327e

Historical successful Actions run:
https://github.com/TarbleFR/neostation-ios/actions/runs/39132356516

Original IPA asset: NeoStation-0.0.8.ipa
Its original checksum and repackaging identity were preserved in the historical
NeoStation-0.0.8-SHA256SUMS.txt and NeoStation-0.0.8-Packaging.json.
Historical links may no longer represent active release assets after repository
renaming and release cleanup. The source/license findings remain recorded in
docs/RELEASE_0.0.8_SOURCE_MANIFEST.md.

---
CURRENT SOURCE ACCESS AND HISTORICAL PREPARATION

Sources for Build 530 and its dependency revisions are linked in
docs/RELEASE_0.0.9_FIX_1_SOURCE_MANIFEST.md.
The older preparation review at docs/RELEASE_NEXT_LICENSE_REVIEW.md remains
an archived 21 October snapshot, not the current public release identity.

SECOND SOURCE-RIGHTS REVIEW — 18 OCTOBER 2026

Implementation follow-up: docs/SOURCE_RIGHTS_FOLLOWUP_2026-10-18.md.
The current catalogue withholds the eight Pokemon France programs pending
permission (50 active profiles; 51 historical). Newly converted overlays retain
their original CFG and notices. Creator inventory: docs/OVERLAY_SOURCES_AND_CREDITS.md.
Exact source evidence and remaining gaps for every embedded core:
docs/EMBEDDED_RUNTIME_PROVENANCE.md. Existing IPAs are unchanged.

docs/SOURCE_RIGHTS_REVIEW_2026-10-18.md records unresolved data permissions,
the FBNeo donation restriction alongside Patreon solicitations, exact binary
source correspondence, and preservation of individual overlay notices.
On 18 December 2026, Patreon solicitation was removed from the repository
(.github/FUNDING.yml, .github/SUPPORT.md) and app source (AboutSettingsContent),
taking effect in the next IPA build; historical IPAs remain unchanged.
Credits are not a clearance of these findings. Verified upstream cheat
notices supplement the frozen catalogue metadata and are archived under
docs/licenses/cheats/. This documentation does not change existing IPAs.

CHEATS & ENHANCEMENTS CATALOGUE — 28 OCTOBER 2026 (LICENSED SOURCES ONLY)

docs/ENHANCEMENTS.md and native/enhancements/catalogue/. The IPA bundles only
the catalogue index (titles and counts); code entries are downloaded on demand
per game from the RewindBox repository. No game, BIOS, firmware or key is
included. Only content whose licence allows redistribution, or that the
embedded engine already ships, is listed (rights review of 28 October 2026,
docs/ENHANCEMENTS.md, "Rights"). These notes are not a clearance. Authors who
want their entries removed or credited differently can open an issue at
https://github.com/TarbleFR/RewindBox/issues; entries are removed promptly.

- RPCS3 game patches — content of the RPCS3 Wiki
  (https://wiki.rpcs3.net/index.php?title=Help:Game_Patches) by the RPCS3 Wiki
  contributors; per-patch authors are credited in each entry. Obtained through
  https://rpcs3.net/compatibility?patch&api=v1&v=1.2, patch.yml 1.2, content
  SHA-256 f1f3cab0c8fee21c30ef69789d79468e2c69a4f52583e53e4392a1cf97791486.
  Licensed under Creative Commons Attribution-ShareAlike 4.0 International
  (https://creativecommons.org/licenses/by-sa/4.0/), per the wiki's General
  disclaimer and Help:Game Patches footer, directly browser-verified on
  28 October 2026 (docs/licenses/rpcs3-wiki-2026-10-28.md). The footer
  retains the exception for content otherwise noted. Changes: converted to
  RewindBox JSON, anchors flattened, configurable values turned into fixed
  choices, filtered.
  The adapted RPCS3 entries in native/enhancements/catalogue/ are distributed
  under CC BY-SA 4.0. RPCS3 is a trademark of its owners; no affiliation.
- chidreams/Artemis-Patch-Collection-RPCS3 fd267a65759a2f1dcae31e362d318de7a6e16594
  and PaauloSilva/Artemis-Patch-Collection-RPCS3_PKG
  471bde6f857fe1ed9a717f7468e9dc91bc53a500: MIT, Copyright (c) 2023 chidreams.
  Cheats of Aldo's PS3 cheat database ported to RPCS3 patches by ChiDreams;
  each patch's Author is kept. Converted to RewindBox JSON.
  Permission is hereby granted, free of charge, to any person obtaining a copy
  of this software and associated documentation files (the "Software"), to
  deal in the Software without restriction, including without limitation the
  rights to use, copy, modify, merge, publish, distribute, sublicense, and/or
  sell copies of the Software, and to permit persons to whom the Software is
  furnished to do so, subject to the following conditions: The above copyright
  notice and this permission notice shall be included in all copies or
  substantial portions of the Software. THE SOFTWARE IS PROVIDED "AS IS",
  WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED.
- ARMSX2 patches.zip (ARMSX2/ARMSX2 9d989ca933a85bb2f1d111fd3b9e5742ac7d2fbe,
  the PCSX2 patch set the embedded engine already ships): referenced by patch
  name and author credit only, to enable a patch in the per-game settings. No
  patch body or description is redistributed.
- CookiePLMonster/Console-Cheat-Codes f63492f8ce9bbbf8eba57b2616fed3bc17c0740f:
  MIT, Copyright (c) 2020-2023 Adrian Zdanowicz (Silent).
- AeroWidescreen/PCSX2-Cheats ab043ba5adb9e65837fd451d207e6c7c2731c3b1:
  MIT, Copyright (c) 2023 Aero_.
  Each cheat file RewindBox installs from these two sources carries their
  copyright and permission notice in its comments.
- Dolphin GameSettings, GPL-2.0-or-later: OatmealDome/dolphin-ios
  7cac54161659421ed95c2cd1c0b0746539a4cd38 (names only, bodies ship with the
  engine); dolphin-emu/dolphin c5069249b473da2427c89a698f1338aeb4011034;
  Tinob/Ishiiruka cba6d7279b44894297d8c1dde1effdbba3605c32;
  project-slippi/Ishiiruka 07b2d287a1f074942811d13b3c990fa29401ba7c;
  MarioPartyNetplay/Dolphin-MPN cb414b1d65213869928ccb2b6fd0d2406d04bfe0.
  Code credits ([Ralf], [gamemasterplc]...) are kept in each label.
- Admentus64/Enhancement-Codes f8e9ad12d90460e316b552fdf73052eb308e9ab9:
  GPL-3.0 (GameCube disc files only).
- FlagBrew/Sharkive aeab5fd3b001ed22c013efd1a02b092575d825ed: GPL-3.0
  (3DS Gateway codes of `3ds/`, credited to the Sharkive contributors).

Removed on 28 October 2026 because they grant no licence to redistribute
their codes: exefer/gbatemp-matias3ds-cheats ("All rights belong to the
original cheat authors"), blawar/titledb cheats.json (uncredited codes), the
pcsx2_patches bodies (only names of the copy ARMSX2 ships are referenced),
Gabominated/PCSX2, PeterDelta/PCSX2 and three other cheat and mod
collections. None of their codes is distributed.

Read by reference since 16 November 2026 (not hosted, not in the IPA): the
catalogue lists the names and author credits of patch groups of
PCSX2/pcsx2_patches b919d7fb5849feeb30b2da07d02f6dc662f28ba5 (groups the
embedded engine does not already ship), PeterDelta/PCSX2
8ee633941cfdfb233a772e2d28b1a6006624d392, Gabominated/PCSX2
24eaa108d39a63aec5d53e19b4962bb239f145ef and Saramagrean/NetherSX2-cheats
52187122e0adf73a50869b52ce9143e878ab4129, with pointers (byte ranges) into
their files; and the names of the exefs patches of
KeatonTheBot/switch-pchtxt-mods e882d7a8273783a981efcb2eeb38a580307bbce4,
StevensND/switch-port-mods 774e7f7c85561ddd865c1cab555f2a335054d522 and
StevensND/ue4-emuswitch-60fps 53c69bf93c2f79a6a0e6e7a46f26ea0f0010f06c
(with the credits their readmes state), with pointers to their patch files. The application downloads a game's
original file from the source repository at that revision, checks its
SHA-256 and writes the selected groups or patches. These sources state no
licence; each patch belongs to the author its file names
(docs/ENHANCEMENTS.md, "Origin download" and "Rights").

On 18 November 2026 the Switch catalogue added references to ExeFS patches
and Atmosphère codes published by Fl4sh9174 and the contributors credited
in the original archives. The application downloads the author's ZIP archive
at the pinned revision and verifies its SHA-256 before reading the selected
files. Game records contain names, executable IDs and file references.
https://github.com/Fl4sh9174/Switch-Emulator-Ultrawide-FPS-Mods/tree/5eed21701e8091389e2e746f073f694ea2ad4ec6

UNIFIED CHEAT CATALOGUE (native/cheats/) — 28 OCTOBER 2026 WITHDRAWAL

The 60 FPS supplement programs of PCSX2/pcsx2_patches, Gabominated/PCSX2,
Saramagrean/NetherSX2-cheats and a Reddit post by TheYearOfWaluigi are
withheld: no licence or written permission covers their codes. Their credits
remain in docs/CHEAT_CATALOG_SOURCES.md. The illusion0001 RPCS3 mirror keeps
280 programs identical to the official RPCS3 patch.yml, under CC BY-SA 4.0
(RPCS3 Wiki contributors and the named patch authors). Its 3 programs that
differ are withheld. See docs/SOURCE_RIGHTS_FOLLOWUP_2026-10-28.md.

Origin publication of the unified cheat catalogue (same day): for updated
apps, the codes of the sources with no licence for them (MiSTer/GameHacking,
CWCheat Database Plus, FBNeo cheats, GeckoArchive, DuckStation chtdb,
PSX Datacenter, Mighty Mo and the PS2 pnach collections) are downloaded by
the app from those sources at pinned revisions. RewindBox lists only their
names, credits and positions (docs/CHEAT_ORIGIN_PUBLICATION.md).

Researched and not integrated: Dolphin Wiki codes (game ID only inferred),
codes.rc24.xyz (same content as GeckoArchive) and several mod collections
whose terms forbid reuploads or limit them to non-commercial use.

RGPAD 1.5 overlay: DJM; Libretro common-overlays collection, CC BY 4.0.
Original input:
https://github.com/libretro/common-overlays/blob/42c21b99889468a8e77fd7f002229ec16e2f9fa2/gamepads/rgpad/rgpad_modern.cfg
License: https://creativecommons.org/licenses/by/4.0/
NeoStation converts the layout format and packages selected images. New
conversions preserve the supplied CFG and applicable notices, as recorded in
the implementation follow-up. Existing installations require reimport to
acquire notices they did not previously retain.

---

HISTORICAL VERIFIED IOS BASELINE — BUILD 350 / GITHUB RELEASE 0.0.1

Published release:
https://github.com/TarbleFR/neostation-ios/releases/tag/0.0.1

Release asset:
NeoStation.ipa

Packaging source commit:
5e6dc00b35b7bb7847c24198d9f4b08ade8ed9a0

Successful Actions run:
36323843067
https://github.com/TarbleFR/neostation-ios/actions/runs/36323843067

Workflow artifact ID:
10932894067

Original validated artifact:
NeoStation-iOS-Build-350-KartPad-Relaunch-Candidate

IPA size:
143538718 bytes

IPA SHA-256:
e1017b96842ec970be3ed0cd981083ee945d069cf76e689a4ca3c81339299b46

Build 350 was the restoration point promoted on 27 September 2026 and is
retained as a historical native donor. Build 419 is the later source baseline
for the library, as recorded in AGENTS.md. The GitHub release 0.0.1 publishes that already-validated
binary under the asset name NeoStation.ipa.

The corresponding source for an IPA is the exact Git commit whose source tree
was used to produce that binary. Documentation, attribution and CI-maintenance
commits made after publication do not retroactively become the source revision
of the 0.0.1 IPA and do not alter its bytes.

Public source repository:
https://github.com/TarbleFR/neostation-ios

Detailed attribution and source identity:
https://github.com/TarbleFR/neostation-ios/blob/Claude/docs/LEGAL_AND_CREDITS.md
https://github.com/TarbleFR/neostation-ios/blob/main/docs/RELEASE_0.0.1_SOURCE_MANIFEST.md

When redistributing an IPA, preserve applicable licenses and notices and give
recipients access to matching source, integration modifications and build
scripts required by the applicable licenses.

---

UPSTREAM NEOSTATION ATTRIBUTION

Upstream NeoStation repository:
https://github.com/misobadev/neostation-frontend

Lead:
https://github.com/misobadev

Upstream co-maintainer:
https://github.com/androosio

Upstream collaborator:
https://github.com/ItsRetroPup

All upstream authors and contributors retain attribution for their respective
contributions. See the upstream repository history and contributor list for the
complete authorship record.

NeoStation iOS port / maintainer:
https://github.com/TarbleFR

---

DOLPHIN / DOLPHINIOS — EMBEDDED GAMECUBE AND WII ENGINE

Copyright their respective Dolphin Emulator and DolphiniOS contributors.

Pinned embedded source revision:
7cac54161659421ed95c2cd1c0b0746539a4cd38

Source:
https://github.com/OatmealDome/dolphin-ios/tree/7cac54161659421ed95c2cd1c0b0746539a4cd38

Most original Dolphin code is GPL-2.0-or-later. Preserve upstream COPYING,
LICENSES/ and individual file SPDX/copyright notices; other bundled components
retain their own licenses. This notice does not relicense third-party code.

NeoStation's Dolphin engine modifications live primarily in
build-utils/patch_dolphin_internal_core_v2.py,
packages/dolphin_internal_bridge/ and related native helper code.

---

WIIMMS SZS TOOLS (WSTRT) — MARIO KART WII WIIMMFI PATCH DATA (EARLIER BUILDS ONLY)

Copyright Dirk Clemens (Wiimm) and contributors.

Source (SZS 2.42a):
https://github.com/Wiimm/wiimms-szs-tools/tree/246fdb38d7c2fb3054b8f8528e11dc8f17691750

GPL-2.0-or-later ("either version 2 of the License, or (at your option) any
later version"). Earlier RewindBox builds carrying Dolphin Wiimmfi ABI 8
included `packages/dolphin_internal_bridge/core/NeoStationWiimmfiPatch.inc`
with data derived from `project/src/lib-staticr.c`. Wiimmfi integration and
this file were removed from DolphiniOS on 10 December 2026; credit is retained
for the earlier builds that embedded it.

---

RPCS3 / XITRIX RPCS3 IOS — EMBEDDED PLAYSTATION 3 ENGINE

NeoStation's canonical RPCS3 materialization path uses the XITRIX RPCS3 fork
at the exact revision recorded in build-utils/rpcs3/canonical-source.json.

Pinned source:
https://github.com/XITRIX/rpcs3/tree/22f1152783cef1f7e04af7b1c895173e28fd5b03

XITRIX iOS release repository:
https://github.com/XITRIX/RPCS3-iOS-Releases

RPCS3 upstream:
https://github.com/RPCS3/rpcs3

The exact pinned XITRIX/rpcs3 source carries RPCS3's GNU GPL version 2 license;
its README states that most files are GPL-2.0-only and that some files may use
different licenses. NeoStation does not claim to relicense RPCS3. Preserve the
exact file-specific notices and third-party terms.

XITRIX's project credits the RPCS3 project for the emulator core, ARMSX3 for
ARM64 CPU optimizations, StikDebug for iOS JIT work, and the wider iOS emulation
community. Those upstream credits remain applicable.

NeoStation-specific RPCS3 lifecycle, JIT, diagnostics, save-state, input,
performance and UI modifications are maintained in build-utils/rpcs3*,
packages/rpcs3_internal_bridge/ and related native helper files.

---

ARMSX2 / PCSX2 — EMBEDDED PLAYSTATION 2 ENGINE

ARMSX2 repository:
https://github.com/ARMSX2/ARMSX2

Pinned NeoStation source revision:
9d989ca933a85bb2f1d111fd3b9e5742ac7d2fbe

ARMSX2 identifies itself as a native ARM64 JIT fork of PCSX2 and explicitly
credits the PCSX2 project whose long-running emulator work it builds upon.

PCSX2:
https://github.com/PCSX2/pcsx2

Preserve ARMSX2/PCSX2 upstream licenses and copyright notices for the source
revision used by a particular build.

---

DUSKLIGHT — FORMERLY EMBEDDED, REMOVED

NeoStation no longer includes Dusklight, nor the Ports playlist that launched
it. Earlier NeoStation builds embedded Dusklight, a reimplementation of The
Legend of Zelda: Twilight Princess that builds on the work of the Twilight
Princess decompilation. At the maintainer's decision of 20 October 2026, its
Core, bridge, sources, workflows, notices and launch route were removed from
NeoStation's sources and IPA; no other port of Twilight Princess replaces it.
Players' files left in NeoStation's Ports/Dusklight folder are kept; the
GameCube and Wii versions of the game remain playable with Dolphin.

Dusklight repository:
https://github.com/TwilitRealm/dusklight

Last NeoStation source revision of Dusklight (earlier builds only):
40457c6adb381928e4b5fef6ed459ed291edd5e2

Dusklight describes itself as a reverse-engineered reimplementation of Twilight
Princess. Its upstream credits include the Twilight Princess decompilation
team/community, Aurora developers and other contributors.

Twilight Princess decompilation:
https://github.com/zeldaret/tp

Aurora:
https://github.com/encounter/aurora

This credit is kept for the earlier builds that included Dusklight. NeoStation
never claimed authorship of Dusklight or of the works it builds on.

---

KARTPAD / WIICOMPILED — FORMERLY EMBEDDED, REMOVED

NeoStation no longer includes KartPad. Earlier NeoStation builds embedded the
official KartPad v0.5.1-experimental.1 runtime, which carries Mario Kart Wii
logic translated ahead of time. At the maintainer's decision of 19 October
2026, KartPad was removed from NeoStation's sources, workflows and IPA: players
who want it build KartPad themselves with its own tools and install it as a
separate app. Their files left in NeoStation's Ports/KartPad folder are kept.

KartPad:
https://github.com/chrissotraidis/kartpad

KartPad creator/maintainer:
https://github.com/chrissotraidis

KartPad states that it builds on WiiCompiled, the original Mario Kart Wii static
recompilation project created by patchzyy.

WiiCompiled:
https://github.com/patchzyy/Wiicompiled

WiiCompiled creator:
https://github.com/patchzyy

This credit is kept for the earlier builds that included KartPad. NeoStation
never claimed authorship of KartPad, WiiCompiled or their translated/runtime
work, nor that their software licence grants rights in Mario Kart Wii or other
commercial game content.

---

MeloNX + (formerly RSwitch) — EMBEDDED ENGINE

RewindBox uses MeloNX + for its modified version of MeloNX 2.7, based on Ryujinx.
The name RSwitch appears in earlier records from 16 November 2026 onward.
RewindBox is independent of the MeloNX, Ryujinx and Ryubing projects.

Pinned source:
https://starforgejo.dev/projects/MeloNX/src/commit/13700519f3abc4e6d7ed8a065b118b2cc59bcd67

Credit MeloNX contributors, stossy11, Ryujinx/Ryubing contributors, LibHac
contributors and the separately maintained Melo-Controller authors. The exact
source pins are in build-utils/melonx/source.json. Preserved upstream notices
are in assets/legal/melonx/ (Legal/MeloNX/ in the IPA).

MeloNX's pinned root LICENSE.txt is the Ryujinx MIT notice, while its README
states GPLv3; Melo-Controller is separately GPLv3. This record preserves that
conflict rather than assigning a blanket license. The native dependencies'
binary/source and license correspondence remains incomplete. Staged notices
do not authorize or claim delivery of these binaries. See
docs/ENGINE_CORRESPONDING_SOURCES.md and docs/RELEASE_NEXT_LICENSE_REVIEW.md.

---

RETROARCH / LIBRETRO — EMBEDDED MULTI-SYSTEM ENGINE

RetroArch:
https://github.com/libretro/RetroArch

In public 0.0.8 / Build 480, Embedded RetroArch (Libretro) runs supported games
directly inside NeoStation through its native host and 34 bundled cores.
The current development catalogue contains 35 cores, including the optional
Mesen NES engine. A separate RetroArch installation is not required. RetroArch,
Libretro and the individual cores remain independently maintained upstream
projects with their own authors, licenses and notices.

Compatibility routes remain for earlier external RetroArch game settings and
library entries that NeoStation cannot launch from an accessible local ROM.
Since Build 440, the external app is no longer offered as a new per-game choice.

The initial 14-core integration was introduced in release 0.0.3. Current authors,
license reference texts, non-commercial restrictions and source-provenance
limitations are recorded in assets/legal/libretro/LIBRETRO_CORES.md. The host
license does not relicense these components.

---

STIKJIT FRAMEWORK 1.9.0 — MOZILLA PUBLIC LICENSE 2.0

Copyright StikDebug and the StikJIT contributors.

Source:
https://github.com/StikDebug/StikJIT/tree/1.9.0

License:
https://github.com/StikDebug/StikJIT/blob/1.9.0/LICENSE

This component is the embedded StikJIT XCFramework, licensed under MPL-2.0.
It is distinct from the separate StikDebug application. Bundled idevice,
universal.js and legacy.js components retain their own licenses/notices.

LocalDevVPN is a separately installed and user-controlled application required
by the current embedded Dolphin, ARMSX2 and RPCS3 JIT workflows. NeoStation does
not bundle or activate it.

For executable distribution of the embedded StikJIT component, recipients must
also be informed how to obtain the MPL-covered Source Code Form. NeoStation's
legal/source manifest records the exact StikJIT source location used by the
project.

---

GAMEDB / GAMEDB-PS3 — PS3 TITLE CATALOG

GameDB creator:
Niema / @niemasd
https://github.com/niemasd

GameDB:
https://github.com/niemasd/GameDB

GameDB-PS3:
https://github.com/niemasd/GameDB-PS3

NeoStation may download GameDB-PS3's GPL-3.0 PS3.titles.json release asset and
cache it in the user-data directory to resolve PS3 serial numbers when local
metadata and ScreenScraper do not provide a usable title.

GameDB explicitly asks downstream projects to provide attribution to GameDB and
to the source datasets used by the individual database. GameDB-PS3 lists:

- MiSTer Addons — https://misteraddons.com/
- Redump — http://redump.org/

NeoStation does not claim authorship of GameDB or its dataset. Preserve GameDB,
GameDB-PS3 and source-dataset attribution when redistributing a cached or bundled
copy.

---

SYSTEM ART / REMOTE CREATIVE ASSETS

NeoStation Assets:
https://github.com/misobadev/neostation-assets

The NeoStation Assets repository states that its original backgrounds and custom
icons are licensed under CC BY-NC-SA 4.0, with attribution required and a
non-commercial condition for those original creative assets. Console logos and
other trademarks remain the property of their respective owners.

RiiSU:
https://github.com/mult1v4c/RiiSU

RiiSU credits iiSU Interpreted for ES-DE for its system art icons and iiSU
Network for the original inspiration:
https://github.com/VictorUnlocked/iisu-interpreted-es-de
https://iisu.network/

No standalone RiiSU license file was visible when this integration was added.
NeoStation therefore keeps RiiSU remotely hosted by its original project and
only downloads/caches the artwork when selected by the user.

Canvas (ES-DE):
https://github.com/zenandiko/canvas-es-de

Canvas-Capsule custom edition by zenandiko (MIT license file; README: personal,
non-commercial use only) of the original Canvas theme for ES-DE by Siddy212
(artwork and layouts credited to fagnerpc). The original project cites both
CC BY-NC-SA 2.0 and CC0 1.0. See the [compared declarations](assets/legal/Canvas-ES-DE-ATTRIBUTION.md).
https://github.com/Siddy212/canvas-es-de

Game artwork, logos and trademarks belong to their respective owners.
NeoStation keeps Canvas (ES-DE) remotely hosted by its original project and
only downloads/caches the artwork when selected by the user.

---

METADATA / COMMUNITY SERVICES

ScreenScraper:
https://www.screenscraper.fr/

RetroAchievements:
https://retroachievements.org/

NeoStation uses these services only through their supported integrations and
does not claim ownership of their data, artwork, APIs, trademarks or community
content.

---

OTHER THIRD-PARTY COMPONENTS

This project includes or depends on additional third-party software, including:

- flutter_soloud / SoLoud audio engine
- gamepads plugin family under packages/gamepads*
- 7-Zip / LZMA SDK through packages/flutter_7zip
- external_folder_access
- SDL and platform/runtime dependencies pulled by embedded upstream projects
- Aurora and other renderer/runtime dependencies used by applicable upstream
  projects

Preserve the license/notice files shipped with those packages and their upstream
projects. Additional Flutter/Dart dependencies are governed by their own
licenses and terms.

---

TRADEMARK NOTICE

All trademarks, service marks, trade names, product names and logos appearing
in this project — including Nintendo, Sony PlayStation, Microsoft Xbox, SEGA,
RetroArch, Dolphin, DolphiniOS, RPCS3, ARMSX2, Dusklight, KartPad,
StikJIT and other referenced projects — are the property of their respective
owners where applicable.

NeoStation iOS is an independent frontend project and is not affiliated with,
endorsed by, sponsored by, or otherwise associated with those trademark holders
unless explicitly stated otherwise. Names are used for identification,
interoperability and compatibility purposes.

---

BINARY PACKAGING POLICY AND BUILD 455 REVIEW

The project maintains an application-bundle Legal/ directory containing the
NeoStation license and notice, third-party credits, build/source identity
and pinned license documents for its principal embedded components.

The published 0.0.7 / Build 455 IPA contains that primary record, but the
inspection did not find the complete individual Libretro-core license archive
inside Legal/Libretro/. Review the exact binary and its source provenance,
not only the success of an automated build:
docs/RELEASE_0.0.7_LICENSE_REVIEW.md

This documentation update does not alter any already-published IPA, including
releases 0.0.1 and 0.0.7.

## Guest Page Relay / NeoSwap guest-memory relay

The new guest-memory relay adapts the MIT-licensed Guest Page Relay prototype
provided by the maintainer on 30 September 2026 (archive SHA-256
`f4d8425956a0f59f8dd126901690b5b863045054f3c272f076fccd2685d12426`).
Copyright (c) 2026 Guest Page Relay contributors. The original permission and
disclaimer are retained in `assets/legal/Guest-Page-Relay-MIT.txt` and included
in the IPA Legal directory. NeoStation adds authenticated extension transport,
shared backing aliases, bounded cleanup and measured validation. This notice
does not imply physical-iPhone validation or additional physical RAM.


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

## Shader kit, menu music and controller catalogs

See assets/legal/THIRD_PARTY_NOTICES.md and docs/LEGAL_AND_CREDITS.md for
glslang, SPIRV-Cross, Libretro shader catalogs, Dolphin shaders,
“Once Upon a Time (loop)” by TAD (CC0), and the community skin catalogs.
Each upstream work retains its original license, authorship and source record.


UNIFIED CHEAT CATALOGUE — CURRENT AND HISTORICAL SOURCE CREDITS

The active publication has 50 contributing source entries; 51 profiles are
retained in the historical record. The eight Pokemon France programs are
withheld pending permission. The complete source,
author, pinned-input and recorded-license register is:
https://github.com/TarbleFR/neostation-ios/blob/main/docs/CHEAT_CATALOG_SOURCES.md

Collection maintainers and individual code/patch authors retain their rights.
Libretro-derived data is separately identified as CC BY-SA 4.0; adapted-data
and source attribution is retained. The skyzyx OpenEmu database preserves its
Unlicense text. Luckysugar and the authored Artemis PKG collection preserve
their original MIT notices. Other inputs retain their own recorded notices
and per-program attribution; unspecified data rights are not a GPL grant.

Source entries are import profiles and can share the same upstream collection.
Contributions overlap; neither 50 active profiles nor 2,395,541 programs/variants
is a count of unique projects, unique effects or distinct commercial games.
NeoStation's conversion/integration work does not claim authorship of codes
created by others. Existing licenses and author notices must be preserved.
This source-tree update does not alter any previously delivered IPA.

---

ADDITIONS SINCE 0.0.8 — TEXTURES, CORES AND SOURCE CREDIT

HD texture extraction uses libarchive 3.8.10 (Tim Kientzle and contributors;
per-file permissive notices, with BLAKE2's CC0 option), the LZMA SDK 24.09
(Igor Pavlov, public domain), and ARMSX2's GPL-3.0-or-later texture-reader
headers. The ps2ktxpak catalogue metadata retains its MIT notice. Exact
texts, original copyright headers and source references are preserved in
assets/legal/textures/ and copied to Legal/Textures/ in future packaging.

Texture packs, controller artwork, game scans and manuals retain their own
authors' terms. Cataloguing or downloading them from an original host does
not grant NeoStation ownership or a new license. See
docs/HD_TEXTURE_SOURCES_AND_CREDITS.md for creators and remaining attribution
gaps, and docs/HD_TEXTURE_CATALOG_SOURCES.md for the individual pack register.

Mesen is by M. Bibaud (Sour) and contributors (GPLv3). PPSSPP is by Henrik
Rydgård and contributors (GPLv2 or later). Their existing license texts are
retained in assets/legal/libretro/. Source-built PPSSPP changes are identified
separately from unmodified buildbot binaries in the provenance record.
The rebuilt PSP dependency notices and configuration evidence are preserved
in assets/legal/ppsspp/ and included under Legal/PPSSPP/ by future packaging.
This software is based in part on the work of the Independent JPEG Group.
The original IJG notice and FFmpeg's unresolved build-template license
discrepancy are retained in that collection.

The recent RPCS3 fixes preserve the original RPCS3 authorship and ARMSX3
lineage. Public upstream backports d7f4c3507be3aaef631067aca9f0d0c8c89e9eea
and 9c8e4349b7296c5e14d7fde9cc4d88a8b69f2fca are recorded alongside their
ARMSX3 counterparts in build-utils/rpcs3/canonical-source.json. The inspected
ARMSX3 22348 IPA's private revision is not claimed to be available source.

Full preparation record: docs/RELEASE_NEXT_LICENSE_REVIEW.md.
