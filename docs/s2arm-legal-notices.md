# S2Arm + · Experimental

[Engine index](LEGAL_AND_CREDITS.md#engine-licenses) · [Source revision](../tools/s2arm_prototype/pin.json) · [Build record](../build-utils/s2arm/engine-pin.json)

S2Arm is copyright 2026 S2Arm contributors. RewindBox integrates a modified
build of [revision 6b6a5715](https://github.com/jhaizhou-ops/S2Arm/tree/6b6a571553f7a687af46e03e2cdbf8ef4d77f335).
The [RewindBox notice](licenses/s2arm/RewindBox-S2Arm-NOTICE.txt) describes
the changes and identifies the original projects.

## License texts

- [Apache License 2.0](licenses/s2arm/S2Arm/LICENSE) · [Upstream NOTICE](licenses/s2arm/S2Arm/NOTICE) · [Third-party register](licenses/s2arm/S2Arm/THIRD_PARTY_LICENSES.md)
- [Ryujinx](licenses/s2arm/Ryujinx/LICENSE.txt) · [Direct graphics layer](licenses/s2arm/direct-graphics-layer/LICENSE) · [ns2pro-bridge](licenses/s2arm/ns2pro-bridge/LICENSE)
- [Engine notices](licenses/s2arm/) · [Origins and SHA-256 checksums](licenses/s2arm/license-sources.json)
- [Fonts](licenses/s2arm/sysdata/fonts/LICENSES.md) · [Font manifest](licenses/s2arm/sysdata/fonts/MANIFEST.tsv) · [Time zone data](licenses/s2arm/sysdata/tzdata/LICENSE)

The copies above come from the pinned engine and system data archives.
Three short navigation pages point to the original project overview,
contribution guide and dependency list. They are outside the upstream inventory.
The following engineering notes describe the earlier test builds and reviews.
For a particular IPA, check its build record and `Legal/S2Arm` directory.

## Host-heap changes, 20 November 2026

Patches 0172–0176 in `build-utils/s2arm/engine/patches` are RewindBox changes to
the pinned S2Arm sources: malloc-zone observations, internal owner accounting,
bounded open archive handles, drained loader-table retirement and memory-pressure
relief. Their statement is embedded from
`build-utils/s2arm/engine/RewindBox-S2Arm-NOTICE.txt`. The changes are provided
under Apache-2.0, retaining the existing MIT notices for direct graphics and
Ryujinx-derived code. No new third-party dependency or game content is added.
`S2A_RB_HEAP_TRIM=0` restores the 803 paths. Device results and delivery status
are recorded in [the implementation record](evidence/s2arm-fluidity-803/implementation-status.md#tas-hôte-ios--lots-0172-à-0176).

## What the test IPA ships with the engine and its bridge

Every piece comes from an authenticated producer run of the test line
([delivery](s2arm-engine-bridge.md#delivery-pinned-engine-component-s2arm)); S2Arm is at commit
`6b6a571553f7a687af46e03e2cdbf8ef4d77f335` (`tools/s2arm_prototype/pin.json`). Third parties
of the engine are those S2Arm's own `THIRD_PARTY_LICENSES.md` marks "进 IPA" (in the iPhone
package) at that commit, completed by what the engine build really keeps: the kept-code inventory
(`build-utils/s2arm/engine/kept_code_inventory.py --check`, a blocking step of `s2arm-engine.yml`, runs 43119291210
and 43122083170) settles it for the NuGet packages and for the linked native archives.

### Historical draft for the test IPA

```
## Switch 2 (S2Arm) engine — private test IPA only

The private test IPA of the Switch 2 line embeds the S2Arm engine (S2ArmEngine.framework,
NS2Pro.framework), its preparation library (linked into the application) and its system data
(S2ArmSystemData), all built in CI from S2Arm commit 6b6a571553f7a687af46e03e2cdbf8ef4d77f335.

- S2Arm — Copyright 2026 S2Arm contributors — Apache License 2.0 —
  https://github.com/jhaizhou-ops/S2Arm. RewindBox modified S2Arm files for its engine
  (build-utils/s2arm/engine/patches, changes marked "RewindBox") and ported some of its tools
  to C (native/s2arm/prepare); both are changed works under Apache-2.0 section 4.
- ns2pro-bridge — Copyright (c) 2026 DanielZhangyc, Copyright (c) 2026 jhaizhou — MIT.
- Ryujinx — Copyright (c) Ryujinx Team and Contributors — MIT.
- S2Arm direct graphics layer parts — Copyright (c) 2026 seedds — MIT.
- MacNativeGames (nvn_bcdec, nvn_mtl.m parts) — Copyright (c) 2026 MacNativeGames contributors — MIT.
- bcdec — Copyright (c) 2022 Sergii Kudlai — MIT or The Unlicense.
- nvn.h — Copyright (c) 2020 h1k421 — MIT.
- D3D11 fixed-function tessellator reference — Copyright (c) Microsoft Corporation (through Mesa) — MIT.
- SMAA — Copyright (C) 2013 Jorge Jimenez, Jose I. Echevarria and the other authors in its notice — MIT.
- deko3d texture layout (ported) — Copyright (C) 2018-2020 fincs — zlib; the port is marked as altered.
- SPIRV-Cross (vulkan-sdk-1.4.363.0) — Apache License 2.0.
- .NET runtime 10 (compiled ahead of time into the engine) — Copyright (c) .NET Foundation and Contributors — MIT,
  with its third-party notices.
- libvpx 1.17.0 — BSD-3-Clause with its patent grant; libopus 1.6.1 — BSD-3-Clause with its patent grant;
  dav1d 1.5.4 — BSD-2-Clause.
- Capstone 5.0.7 — BSD-3-Clause, LLVM-derived parts under the LLVM Release License; LZ4 1.9.4 — BSD-2-Clause
  (inside the preparation library).
- Noto Sans 2.015 and Noto Sans CJK 2.004 (converted by S2Arm into the Switch shared-font format) —
  SIL Open Font License 1.1; texts in S2ArmSystemData/licenses/fonts.
- IANA time zone database 2026f — public domain (some files BSD-3-Clause); text in
  S2ArmSystemData/licenses/tzdata.
No Nintendo data ships: no system file, firmware, key, font or game content of a console. The
system data (S2ArmSystemData) is only fonts under the SIL Open Font License, the IANA time zone
database and empty system data synthesised by S2Arm's generator.
```

The test IPA does not wait for these lines: its `Legal/S2Arm` holds the full texts and RewindBox's
notice for the engine, which makes the same statement word for word (next section).

## The texts in the test IPA (`Legal/S2Arm`)

Main's decision (11 Nov): the test IPA carries the full texts, collected from the pinned sources,
never copied by hand into this repository, and the legal gate requires them for an application that
carries `S2Arm-native-identity.json` (and only for it).

1. **Producer.** `s2arm-engine.yml`, after `make ios-guest`, runs
   `build-utils/s2arm/engine/collect_licenses.py`: each text is read where the build took its code,
   then listed in `license-sources.json` with its component, licence, origin, size and SHA-256:
   a file of the pinned S2Arm commit (from the repository objects, not the patched tree) or the exact
   licence comment of a header (its lines recorded); a member of a source archive the build fetched,
   checked against the SHA-256 its S2Arm build script pins; a file of a .NET package the NativeAOT build
   restored, at the restored version, checked against NuGet's SHA-512; for the packages and the deko3d port whose text the
   archives lack, a text fetched over HTTPS from the pinned source commit and accepted only with the SHA-256 fixed in the
   collector (kind `pinned-url`). The result must pass the gate's
   rule, then goes into the engine artifact as `licenses/`, recorded by `s2arm-engine-identity.json`.
2. **Launcher.** `engine-download` checks the texts against that record, the gate's rule, the pin and
   the producer commit's RewindBox notice; `engine-embed` puts them in `Runner.app/Legal/S2Arm` after
   `embed_legal_bundle.py` wrote `Legal/`, and records them in `S2Arm-native-identity.json`
   (`licenses`); `engine-check-app`, `engine-check-ipa` and the offline verification check them again.
3. **Gate.** `build-utils/embed_legal_bundle.py --validate-only --app <app>` (its S2Arm conditional,
   handed to main) runs on the built application right after `engine-check-app`: the manifest, every
   text it lists with its digest and size and nothing else, the required texts below, the statement
   that no Nintendo data ships, the manifest and S2Arm commit the identity records. Without the
   identity file the gate behaves exactly as before (`test/s2arm_legal_bundle_test.py`).

| `Legal/S2Arm/…` | Component | Origin | Required by the gate |
| --- | --- | --- | --- |
| `RewindBox-S2Arm-NOTICE.txt` | RewindBox's notice for the engine: S2Arm's licence and NOTICE, the engine patch series and the preparation library's patch series (`build-utils/s2arm/prepare/patches`, recorded as `preparePatches` in `S2Arm-native-identity.json`) (Apache-2.0 §4(b)), where the texts are, no Nintendo data | `build-utils/s2arm/engine/RewindBox-S2Arm-NOTICE.txt` at the producer commit | yes, with its statement |
| `S2Arm/LICENSE`, `S2Arm/NOTICE` | S2Arm, Apache-2.0 §4(a) and (d) | `LICENSE`, `NOTICE` of the pin | yes |
| `S2Arm/THIRD_PARTY_LICENSES.md` | S2Arm's own third-party table | `THIRD_PARTY_LICENSES.md` of the pin | yes |
| `dotnet/Microsoft.NETCore.App.Runtime.NativeAOT.ios-arm64/LICENSE.TXT`, `…/THIRD-PARTY-NOTICES.TXT` | .NET runtime compiled into the engine (10.0.15 at E0; the version restored is recorded) | the runtime pack's archive | yes |
| `dotnet/Microsoft.DotNet.ILCompiler/THIRD-PARTY-NOTICES.TXT` | the NativeAOT compiler | the ILCompiler package's archive | yes |
| `dotnet/runtime.<host>.Microsoft.DotNet.ILCompiler/THIRD-PARTY-NOTICES.TXT` | the compiler's host package | its archive, when the build restored one | no |
| `libvpx/LICENSE`, `libvpx/PATENTS` | libvpx 1.17.0 | `services/vpx/build.sh` archive | yes |
| `opus/COPYING` | libopus 1.6.1 | `services/opus/build.sh` archive | yes |
| `dav1d/COPYING` | dav1d 1.5.4 | `services/dav1d/build.sh` archive | yes |
| `glslang/LICENSE.txt` | glslang 16.6.0, in `libglx.a` of the iOS engine | `graphics/third_party/glslang/build.sh` archive | yes |
| `bcdec/LICENSE` | bcdec | `graphics/nvn/third_party/bcdec/LICENSE` | yes |
| `ns2pro-bridge/LICENSE` | ns2pro-bridge (`NS2Pro.framework`) | `runtime/ns2pro/LICENSE` | yes |
| `Ryujinx/LICENSE.txt` | the Ryujinx tree compiled into the services | `compat/tree/LICENSE.txt` | yes |
| `SPIRV-Cross/LICENSE` | SPIRV-Cross vulkan-sdk-1.4.363.0 | `graphics/third_party/spirv_cross/LICENSE` | yes |
| `dotnet/Gommon/content/LICENSE` | Gommon 2.8.1.2 (MIT), kept | the package archive (`content/LICENSE`, not the `contentFiles` copy) | yes |
| `dotnet/Open.Nat.V2/LICENSE` | Open.Nat.V2 3.2.1 (MIT), kept | the package archive | yes |
| `dotnet/Ryujinx.LibHac/LICENSE` | Ryujinx.LibHac 0.21.0-alpha.133 (MIT, with the ISC hactool and XTSSharp notices), kept | the package archive | yes |
| `dotnet/System.IO.Hashing/THIRD-PARTY-NOTICES.TXT`, `System.IO.Hashing/LICENSE.TXT` | System.IO.Hashing 10.0.9 (MIT), kept | the package archive; the licence from the pinned `dotnet/dotnet` commit named by its nuspec | yes |
| `Humanizer/license.txt` | Humanizer.Core 3.0.10 (MIT), kept | pinned source commit `90f0cb1d` of its nuspec repository (HTTPS, SHA-256 fixed in the collector) | yes |
| `RecyclableMemoryStream/LICENSE` | Microsoft.IO.RecyclableMemoryStream 3.0.1 (MIT), kept | pinned commit `e29a2838` (same way) | yes |
| `NetCoreServer/LICENSE` | NetCoreServer 8.0.7 (MIT), kept | pinned commit `cb58a43b` (same way) | yes |
| `MsgPack.Cli/LICENSE.txt` | MsgPack.Cli 1.0.1 (Apache-2.0), kept; its nuspec has no repository, only a licenceUrl | commit `e1b574a0` (git tag 1.0.1), same way | yes |
| `deko3d/LICENSE` | deko3d texture layout (zlib, © 2018-2020 fincs), ported in `nvn_tex.c`, linked as `libnvn.a(nvn_tex.c.o)` | pinned commit `373bfd43` of devkitPro/deko3d (same way) | yes |
| `direct-graphics-layer/LICENSE` | S2Arm direct graphics layer parts (© 2026 seedds) | `graphics/nvn/LICENSE` | no |
| `MacNativeGames/LICENSE` | nvn_bcdec, parts of `nvn_mtl.m` | `graphics/nvn/third_party/macnativegames/LICENSE` | no |
| `SMAA/AA-LICENSE.txt` | SMAA shaders through Ryujinx | `graphics/metal/shaders/AA-LICENSE.txt` | no |
| `nvn.h/NOTICE.txt` | nvn.h (h1k421) | the licence comment of `graphics/nvn/gfx/nvn/include/nvn.h` (lines 1–21 at the pin) | no |
| `D3D11-tessellator/NOTICE.txt` | D3D11 tessellator reference (Microsoft, through Mesa) | the licence comment of `graphics/metal/gal_tess_d3d.h` (lines 30–47 at the pin) | no |
| `Capstone/capstone.txt`, `Capstone/capstone-llvm.txt`, `LZ4/lz4.txt` | Capstone and LZ4 in `S2ArmPrepare.xcframework` | `runtime/rewriter/LICENSES/` | no |
| `license-sources.json` | the manifest: component, licence, origin, size, SHA-256 of each text | written by the collector | yes |

Checked here: the collector on a synthetic commit, cache and NuGet folder and on the pinned S2Arm
commit read from its repository objects (all 13 files and the two comments;
`test/s2arm_engine_licenses_test.py` with `S2ARM_PINNED_TREE`), and by hand on the real dav1d 1.5.4
archive (its pinned SHA-256) and the real .NET 10.0.15 packs. Only the engine producer run shows the
four archives and the packs as that build restored them.

The settled state, from the kept-code inventory (runs 43119291210 and 43122083170: the services library's symbols per
package assembly, and the final link's map):

- **Kept code, text shipped.** Eight NuGet packages have NativeAOT code kept in the engine; each ships its text, taken
  from its own archive (Gommon, Open.Nat.V2, Ryujinx.LibHac, System.IO.Hashing's notices; SHA-512 checked against
  NuGet's record) or from the pinned source commit its nuspec names, fetched over HTTPS in CI and accepted only with
  the SHA-256 fixed in `collect_licenses.py` (Humanizer.Core, Microsoft.IO.RecyclableMemoryStream, NetCoreServer,
  MsgPack.Cli, System.IO.Hashing's licence). The deko3d port is the same: its zlib text comes from the pinned
  devkitPro/deko3d commit. The libnvn rule of the check covers it, with S2Arm, MacNativeGames' `nvn_bcdec`, the direct
  graphics layer and `nvn.h`.
- **No kept code, no text.** The other 62 packages of the restore (the Humanizer.Core resource packages,
  Microsoft.IdentityModel.*, System.CodeDom, Microsoft.Bcl.Cryptography, the Extensions abstractions, the ILCompiler and
  ILLink build packages) have no kept code: "no kept code, inventory of run 43122083170" (listed one by one in the
  inventory output of that run, `proof/kept-code-inventory.txt`). A package that gains kept code makes the check fail
  until its text is added.
- **Not in the restore.** ZstdSharp.Port and SkiaSharp are not among the restored packages, so neither has a text.
- **Linked archives.** `libs2a_cs.a` (S2Arm, Ryujinx, the .NET runtime, the packages above), `libnvn.a`, `libdsx.a`
  (SPIRV-Cross, S2Arm), `libglx.a` (glslang, S2Arm's `gl_xlate`), `libnxgal.a` (S2Arm, the D3D11 tessellator
  reference), the `obj_app` objects (S2Arm), `libs2a_dav1d.a`, `libs2a_vpx.a`, `libs2a_opus.a` and the runtime pack's
  native archives each map to a rule of the check. `libclang_rt.ios.a` is LLVM compiler-rt (Apache-2.0 with the LLVM
  exception, which asks for no notice for compiled object code): recorded, no text. Apple SDK stubs and system
  libraries are not distributed.
- **glslang.** Its `LICENSE.txt` includes the GPL-3 Bison exception section, which covers `glslang_tab.cpp` (Bison
  output): nothing more is needed for it.
- **`nvn_deswizzle.c`.** Its "reference port fdb3710d" is seedds's upstream direct graphics chain (nxnative, MIT,
  © 2026 seedds), whose text already ships as `direct-graphics-layer/LICENSE`.
- **ICU.** Absent: the engine builds with `InvariantGlobalization=true`.

### `S2ArmEngine.framework`, `NS2Pro.framework` (`s2arm-engine.yml`)

| Component | Version / identity | Licence | Licence text (at the S2Arm pin) | In the IPA (S2Arm's table) |
| --- | --- | --- | --- | --- |
| S2Arm runtime, services, graphics, iOS guest (with RewindBox patches 0001–0341) | `6b6a5715` | Apache-2.0; keep `NOTICE` | `LICENSE`, `NOTICE` | yes |
| ns2pro-bridge | baseline `4d7ce092` | MIT | `runtime/ns2pro/LICENSE` | yes (`NS2Pro.framework`) |
| Ryujinx tree | `compat/tree` | MIT | `compat/tree/LICENSE.txt` | yes |
| Ryujinx NuGet packages kept in the engine: Gommon 2.8.1.2, Open.Nat.V2 3.2.1, Ryujinx.LibHac 0.21.0-alpha.133 (MIT; LibHac also the ISC hactool and XTSSharp notices), System.IO.Hashing 10.0.9, Humanizer.Core 3.0.10, Microsoft.IO.RecyclableMemoryStream 3.0.1, NetCoreServer 8.0.7 (MIT), MsgPack.Cli 1.0.1 (Apache-2.0) | `compat/tree/Directory.Packages.props` | as listed | the package archive or the pinned source commit of its nuspec (table above) | kept (inventory of runs 43119291210, 43122083170) |
| Other NuGet packages of the restore (62, e.g. Microsoft.IdentityModel.*, System.CodeDom, Humanizer.Core resource packages) | — | — | none | no kept code, inventory of run 43122083170 |
| ZstdSharp.Port, SkiaSharp | — | — | none | not in the restore |
| .NET runtime (NativeAOT) | 10.x | MIT | dotnet `LICENSE.txt`, `ThirdPartyNotices.txt` | yes (statically compiled) |
| Direct graphics layer parts | `86d9ba12`; with RewindBox patches 0023–0036, code ported from seedds/nxnative `1d4b8e82`, `1110473c`, `229fc22c`, `933b6759`, `f24e6b80`, `a9005a51`, `e2b76d4e`, `c06d1e79`, `865cc35f`, `8d5d4f1b` (same licence and text; 0031 follows the idea of `df9ca262` without its code) | MIT (© 2026 seedds) | `graphics/nvn/LICENSE` | yes |
| SPIRV-Cross | vulkan-sdk-1.4.363.0 | Apache-2.0 | `graphics/third_party/spirv_cross/LICENSE` | yes (`libnxgal.a`) |
| glslang | 16.6.0 (`graphics/third_party/glslang/build.sh`) | BSD-3-Clause and others | its source archive (`LICENSE.txt`) | not per S2Arm's table, but linked into the iOS app (`libglx.a`, `graphics/build.mk`) |
| bcdec | `80859ed` (through MacNativeGames) | MIT or Unlicense | `graphics/nvn/third_party/bcdec/LICENSE` | yes |
| nvn_bcdec, parts of `nvn_mtl.m` | MacNativeGames `84eebcd0985c` | MIT | `graphics/nvn/third_party/macnativegames/LICENSE` | yes |
| nvn.h | h1k421 | MIT | its file header | yes |
| D3D11 tessellator reference | Mesa main, 2026-10-21 | MIT (Microsoft) | `graphics/metal/gal_tess_d3d.h` header | yes |
| SMAA shaders | through Ryujinx | MIT | `graphics/metal/shaders/AA-LICENSE.txt` | yes |
| deko3d texture layout (port) | devkitPro/deko3d `373bfd43` | zlib (© 2018-2020 fincs) | `deko3d/LICENSE` (pinned commit, SHA-256 checked) | yes (`libnvn.a(nvn_tex.c.o)`) |
| libvpx (S2Arm patches `services/vpx/patches/`) | 1.17.0 | BSD-3-Clause + patent grant | its source archive (`LICENSE`, `PATENTS`) | yes (static) |
| libopus | 1.6.1 | BSD-3-Clause + patent grant | its source archive (`COPYING`) | yes (static) |
| dav1d | 1.5.4 | BSD-2-Clause | its source archive (`COPYING`) | yes (static) |

Not in the IPA per S2Arm's table: Vulkan-Headers, Capstone/LZ4 of S2Arm's own rewriter
tool, Python packages, the macOS launcher's runtime, Homebrew libraries, GNU bash.

### `S2ArmSystemData` (`s2arm-prepare.yml`, macOS artifact)

Shipped whole as `Runner.app/S2ArmSystemData`, every file checked against its `SHA256SUMS`;
the licence texts are part of the tree:

| Part | Origin | Licence | Text in the IPA |
| --- | --- | --- | --- |
| `systemdata/fonts/*.bfttf` (7 files) | S2Arm `pack/fonts/make_open_fonts.py` (Apache-2.0) from Noto Sans 2.015 and Noto Sans CJK 2.004 at google/fonts `45e3d526…`; pad icons drawn by the generator; Unihan 17.0.0 read for character lists only | SIL OFL 1.1 | `S2ArmSystemData/licenses/fonts/OFL-*.txt`, `MANIFEST.tsv`, `LICENSES.md` |
| `systemdata/010000000000080E/` | IANA tz 2026f (`services/systemdata/tzdata-pins.sh`, SHA-512 checked), compiled by `make_tzdata.sh` | public domain (some files BSD-3-Clause) | `S2ArmSystemData/licenses/tzdata/LICENSE` |
| `systemdata/<id>/`, `<id>.synth` | S2Arm `pack/sysdata_synth.py`: empty but well-formed structures, no Nintendo data | output of Apache-2.0 code | S2Arm's (above) |
| `SOURCES.tsv`, `SHA256SUMS` | provenance of the tree (S2Arm commit, generators, tz release) | — | — |

### Preparation library (`s2arm-core.yml`), linked into Runner

`S2ArmPrepare.xcframework` is linked statically into the Runner executable through
`packages/s2arm_engine_bridge` (RewindBox code, repository licence); its contents are the
next two tables (S2Arm rewriter, Capstone, LZ4; RewindBox's ports of S2Arm tools).

### Points for main (with the ones at the end of this page)

- Apache-2.0 section 4: the test IPA's `Legal/S2Arm` carries S2Arm's `LICENSE` and `NOTICE` and
  RewindBox's statement of its changes; font and tz texts travel inside `S2ArmSystemData/licenses/`.
- The .NET notices and the licence texts of libvpx (with its `PATENTS`), libopus, dav1d and glslang come
  from the build's own packs and source archives (no copy in the repository).
- glslang: S2Arm's table marks it as not in the IPA, but S2Arm's `graphics/build.mk` links `libglx.a`
  (`graphics/third_party/glslang/build.sh`, glslang 16.6.0) into the iOS application, hence the guest
  framework: its text is required.
- Settled by the kept-code inventory (see "The settled state" above): deko3d's zlib text, the Ryujinx NuGet
  references, ZstdSharp.Port, LibHac (kept in the engine although S2Arm's table says otherwise: its text ships).

## Components in `S2ArmPrepare.xcframework`

| Component | Version / identity | Source | Licence | Use |
| --- | --- | --- | --- | --- |
| S2Arm rewriter (`runtime/rewriter`) | commit `6b6a571553f7a687af46e03e2cdbf8ef4d77f335` | https://github.com/jhaizhou-ops/S2Arm | Apache-2.0; keep S2Arm's `NOTICE` ("S2Arm, Copyright 2026 S2Arm contributors") | linked unmodified, built from the pinned source in CI |
| Capstone | 5.0.7 (PyPI source archive, SHA-256 `796bdd69b05fa124fc2aa2e74b9a0b3d4c4e7f3e02add5e583cf2f3bca282ede`) | https://pypi.org/project/capstone/5.0.7/ · https://github.com/capstone-engine/capstone | BSD-3-Clause; LLVM-derived parts under the LLVM Release License (texts: S2Arm `runtime/rewriter/LICENSES/capstone.txt`, `capstone-llvm.txt`) | AArch64 disassembly inside the rewriter |
| LZ4 | 1.9.4, as bundled by python-lz4 4.4.5 (source archive SHA-256 `5f0b9e53c1e82e88c10d7c180069363980136b9d7a8306c4dca4f760d60c39f0`) | https://pypi.org/project/lz4/4.4.5/ · https://github.com/lz4/lz4 | BSD-2-Clause (text: S2Arm `runtime/rewriter/LICENSES/lz4.txt`) | decompression of NSO segments |
| Zstandard single-file decoder (not in a delivered IPA yet) | 1.5.7, the repository's copy `packages/libretro_internal_bridge/ios/ThirdParty/libchdr/deps/zstd-1.5.7/zstddeclib.c`, included unmodified by `native/s2arm/prepare/s2arm_zstd.c` | https://github.com/facebook/zstd | BSD-3-Clause, the option RewindBox takes of zstd's BSD or GPLv2 choice; its text already ships in every IPA (`assets/legal/libretro/RA-disc-reader-NOTICES.txt`, the libchdr copy) | files of a NUP container stored as one zstd frame |

## RewindBox code derived from S2Arm

These files are ports to C of S2Arm tools, written for RewindBox and kept under the
repository's licence with S2Arm's Apache-2.0 notice; each states its origin in its header.
Apache-2.0 section 4 applies: keep the licence text and the `NOTICE`, and state that the
files were changed (they are translations, not copies).

| RewindBox file | S2Arm origin (same pinned commit) |
| --- | --- |
| `native/s2arm/prepare/s2arm_prepare.c` | `pack/stage_rewrite.sh` (module list, order of steps) |
| `native/s2arm/prepare/s2arm_addr_need.c` | `tools/addr_need.py` |
| `native/s2arm/prepare/s2arm_modules.c` | `graphics/nvn/games/profile_guess.py` (`gpu_driver_modules`), `graphics/nvn/tools/nso_syms.py` |
| `native/s2arm/prepare/s2arm_nro.c` | `tools/nro_exports.py`, `runtime/rewriter/nro_to_nso.py`, `graphics/nvn/tools/romfs_list.py` (walk rules) |
| `native/s2arm/prepare/s2arm_zbic.c` | `pack/nx_unpack/ZbicDecoder.cs`, `pack/nx_unpack/NsoZbic.cs` (BIC header rules credited there to Atmosphère / kinnay zbic as facts, no code taken) |
| `native/s2arm/prepare/s2arm_ns2_dump.c` | `pack/ns2_dump.py` (including its README.synth note text). RewindBox also accepts a flat export with ExeFS and RomFS at its root. |
| `native/s2arm/prepare/s2arm_nup.c`, `s2arm_nup.h` (not in a delivered IPA yet) | `pack/ns2_nup.py`, whose container reading S2Arm credits to seedds' reference port `scripts/pack_nup.py` (`777a5f6c`, MIT); the layout follows the public NUP specification v1 (https://github.com/a55uka/nup, `SPEC.md`), facts only |
| `native/s2arm/prepare/s2arm_pack.c` | `ios/embed.py`, `ios/macho_dylib.py`, `pack/ship_ext.py` (container per-game files, `ctx_text`), `pack/save_identity.py` (validation), `pack/pkg_srcs.py` (`srcs`, the `app_tables()` list), `pack/pack.py`, `graphics/tools/direct/runtime_only_lib.sh` (including its texts), `tools/module_order.py`, `runtime/src/pack_apply.c` (bookkeeping file names) |
| `native/s2arm/prepare/s2arm_caps.c` | `pack/gen_caps.sh` (including its texts), `tools/caps_policy.py` (`decide`, `sources`, `engine_l1`, reason texts), `graphics/nvn/games/profile_guess.py` (`facts_of`, `guess`, `engine`), `graphics/nvn/tools/nso_syms.py`, `graphics/nvn/tools/romfs_list.py` (walk rules) |
| `tools/s2arm_prototype/run_pack_test.py`, `tools/s2arm_prototype/build_sysdata_bundle.sh` | test and build drivers only (CI): they run S2Arm's tools and generators from the pinned checkout; no S2Arm source stored |
| `build-utils/s2arm/engine/patches/0003-guest-configure-launch-context-and-window.patch` (engine framework, not in an IPA yet) | modifies `runtime/src/launchctx.c`, `runtime/src/vawin.c`, `runtime/include/s2a_launch_ctx.h`; adds `runtime/src/rb_guest.c`, `runtime/src/rb_guest.h` (written for RewindBox, built inside S2Arm's tree); changes marked `RewindBox` in comments |
| `build-utils/s2arm/engine/patches/0004-guest-code-pages-through-host-hook.patch` | modifies `runtime/src/imgpack.c`, `runtime/src/vawin.c`; changes marked `RewindBox` in comments |
| `build-utils/s2arm/engine/patches/0005-guest-signal-handlers-chained.patch` | modifies `runtime/src/crash.c` (chaining modelled on S2Arm's own `runtime/src/crash_android_fatal.inc`); changes marked `RewindBox` in comments |
| `build-utils/s2arm/engine/patches/0006-guest-session-end-instead-of-exit.patch` | modifies `runtime/src/lifecycle.c`, `runtime/src/native.h`, `runtime/src/host_main.c`, `runtime/src/ap_host.c`, `runtime/src/pack_apply.c`, `ios/app.m`; changes marked `RewindBox` in comments |
| `build-utils/s2arm/engine/patches/0007-guest-view-controller-and-start.patch` | modifies `ios/app.m`, `ios/vpad.m`, `runtime/src/host_main.c`; changes marked `RewindBox` in comments |
| `build-utils/s2arm/engine/patches/0008-guest-strings-and-game-files-from-engine-bundle.patch` | modifies `ios/s2a_l10n.h`, `ios/save_transfer.m`; changes marked `RewindBox` in comments |
| `build-utils/s2arm/engine/patches/0009-guest-log-in-docs-pad-recording-off-engine-resources.patch` | modifies `runtime/src/os.c`, `runtime/src/logcap.c`, `runtime/src/native.h`, `runtime/src/launchctx.c`, `runtime/src/sesdiag.c`, `runtime/include/s2a_launch_ctx.h`, `ios/diag.m`, `ios/loadpage.m`, `ios/hud.m`, `ios/cpatch_settings.m`, `ios/controller.m`, `ios/vpad.m`, `ios/s2a_l10n.h`, and the RewindBox files `runtime/src/rb_guest.c`, `runtime/src/rb_guest.h` of 0003; changes marked `RewindBox` in comments |
| `build-utils/s2arm/engine/patches/0010-guest-park-and-resume-the-same-game.patch` | modifies `runtime/src/session.c`, `runtime/include/s2a_session.h`, `runtime/src/rb_guest.c`, `runtime/src/rb_guest.h`, `ios/app.m`: Quit parks the session through S2Arm's own in-process restart retirement, and the same game resumes; changes marked `RewindBox` / `patch 0010` in comments |
| `build-utils/s2arm/engine/patches/0011-guest-skip-the-store-emulation-self-test-under-a-debugger.patch` | modifies `runtime/src/crash.c`: the store emulation self-test (a measurement, one log line) is skipped while a debugger is attached, since each of its 2000 faults stops the process for it; change marked `RewindBox (patch 0011)` in comments |
| `build-utils/s2arm/engine/patches/0012-guest-sparse-texture-layout-and-empty-mappings.patch` | modifies `graphics/nvn/gfx/nvn/hle_nvn.c`: `nvnTextureGetSparseTileLayout` answers with the texture's own sparse layout (the builder query's `nvn_tex_sparse_layout`) instead of an empty one, and a 0-byte virtual pool mapping request is accepted as mapping nothing; changes marked `RewindBox` in comments |
| `build-utils/s2arm/engine/patches/0013-guest-virtual-pool-arena-and-host-stacks-below-the-window.patch` | modifies `runtime/src/vawin.c`, `graphics/nvn/gfx/nvn/hle_nvn.c`; adds `runtime/src/rb_vparena.c` (written for RewindBox, Apache-2.0 as the tree it joins; its free-range list follows the shape of S2Arm's own tail allocator in `vawin.c`): when the window cannot hold the standard layout it gives up a range for S2Arm's tail allocator (host stacks of the game's threads) and one for NVN virtual pools below its base; changes marked `RewindBox (patch 0013)` in comments |
| `build-utils/s2arm/engine/patches/0014-guest-romfs-index-written-at-the-first-start.patch` (delivered since IPA 771 at the latest) | modifies `services/S2A.Services/Application.cs`, `services/S2A.Services/RomFsIndex.cs`: a game without `romfs.s2aidx` gets it written at its first start, from one walk of the tree, by S2Arm's own `RomFsIndex.Write` in its list mode, with a stamp of the tree's directories and of the index's length, and read at the next ones after a `stat` of each directory; an index written on the device that no longer fits is dropped and written again, and a start that cannot write it builds from the directory as before; changes marked `RewindBox (patch 0014)` in comments |
| `build-utils/s2arm/engine/patches/0015-upstream-switch2-pool-addresses-frame-rate-and-gpu-time-gate.patch` | S2Arm's own later commits `240603b6` (`graphics/nvn/gfx/nvn/hle_nvn.c`), `09e80022` (`graphics/nvn/gfx/nvn/nvn2_codec.c`), `81f8e8bd` and `26465c45` (`graphics/nvn/gfx/nvn/nvn_mtl.m`), source changes only and unmodified (Apache-2.0, S2Arm authors; no RewindBox code): the pin `6b6a5715` predates them |
| `build-utils/s2arm/engine/patches/0016-guest-texture-storage-read-where-the-game-holds-memory.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (written for RewindBox, Apache-2.0 as the file it joins): a texture's storage is read only where the process can read it (Mach region query, then `vm_read_overwrite` into a private copy with zeros elsewhere), with a red line; the uploads, the content checks at a texture's creation and at each use, the GPU-write ledger and ReadTexels go through it; changes marked `RewindBox (patch 0016)` in comments |
| `build-utils/s2arm/engine/patches/0017-upstream-crash-names-the-faulting-memory.patch` (delivered since IPA 771 at the latest) | S2Arm's own later commit `0532b481` (`runtime/src/crash.c`), source change only and unmodified (Apache-2.0, S2Arm authors; no RewindBox code): the pin `6b6a5715` predates it |
| `build-utils/s2arm/engine/patches/0018-guest-diagnostics-question-from-the-session-marker.patch` (delivered since IPA 771 at the latest) | modifies `ios/diag.m`, `ios/s2a_l10n.h`, `ios/l10n/en.lproj/S2ArmHost.strings`, `ios/l10n/zh-Hans.lproj/S2ArmHost.strings`, `runtime/src/sesdiag.c`, `runtime/include/s2a_sesdiag.h`, `runtime/src/rb_guest.c`; adds `ios/l10n/fr.lproj/S2ArmHost.strings` (six strings written for RewindBox, Apache-2.0 as the tables they join): in a guest the diagnostics question comes from the engine's session marker, not from MetricKit, a parked session deletes that marker, and the question says `Export`; changes marked `RewindBox (patch 0018)` or `patch 0018` in comments |
| `build-utils/s2arm/engine/patches/0019-guest-host-room-for-what-the-app-takes-from-the-low-region.patch` (delivered since IPA 771 at the latest) | modifies `runtime/src/vawin.c` and `runtime/src/gclimit.c`; adds `runtime/src/rb_hostroom.c` (written for RewindBox, Apache-2.0 as the tree it joins): when the window gives up patch 0013's ranges it leaves the host, below them, the whole GiB its low region lacks of what S2Arm's layout counts on there, and the .NET GC limit is picked by the hole without that room (S2Arm's tiers and limits unchanged); changes marked `RewindBox (patch 0019)` in comments |
| `build-utils/s2arm/engine/patches/0020-guest-large-cpu-texture-uploads-staged-in-pieces.patch` (delivered in IPA 739) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (written for RewindBox, Apache-2.0 as the file it joins): a texture uploaded on the CPU is staged in pieces when it is large, and a staging buffer Metal refuses is said in red instead of stopping the process; changes marked `RewindBox (patch 0020)` in comments |
| `build-utils/s2arm/engine/patches/0021-guest-sparse-cpu-uploads-read-layer-by-layer-and-bounded-staging.patch` (delivered in IPA 741) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (written for RewindBox, Apache-2.0 as the file it joins): a sparse pool's texture staged in pieces is read layer by layer instead of copied whole, the staging of such a texture is bounded in flight, and the memory the process holds is logged; changes marked `RewindBox (patch 0021)` in comments |
| `build-utils/s2arm/engine/patches/0022-guest-staging-given-back-layer-by-layer-and-one-layer-window.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (written for RewindBox, Apache-2.0 as the file it joins): the staging of a texture staged in pieces is given back layer by layer (autorelease pools, the residency commit in its own pool) and a sparse pool's layers are read into a window of one layer; changes marked `RewindBox (patch 0022)` in comments |
| `build-utils/s2arm/engine/patches/0023-guest-placement-sparse-device-line-and-resident-top.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m`: two kinds of diagnostic line (what the GPU answers for placement sparse textures; the largest resident allocations when the process grows); `res_top` ported from seedds/nxnative `1d4b8e82` (MIT, © 2026 seedds), the rest written for RewindBox (Apache-2.0 as the file it joins); changes marked `RewindBox (patch 0023)` with their sources |
| `build-utils/s2arm/engine/patches/0024-guest-sparse-tile-deswizzle-and-tile-shape.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/tex/nvn_deswizzle.c`, `graphics/nvn/gfx/tex/nvn_deswizzle.h`, `graphics/nvn/gfx/nvn/nvn_tex.c`, `graphics/nvn/gfx/nvn/nvn_tex.h`: tile-by-tile decoding ported from seedds/nxnative `1d4b8e82`, a tile-shape query after `933b6759` / `f24e6b80` on S2Arm's own layout (MIT, © 2026 seedds); changes marked `RewindBox (patch 0024)` with their sources |
| `build-utils/s2arm/engine/patches/0025-guest-write-tracking-sparse-marks.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_dirty.c`, `graphics/nvn/gfx/nvn/nvn_dirty.h`: write marks for placement sparse tiles, the last-range lookup cache and the cached lookup, ported from seedds/nxnative `1d4b8e82` and `229fc22c` (MIT, © 2026 seedds) with S2Arm adaptations; changes marked `RewindBox (patch 0025)` with their sources |
| `build-utils/s2arm/engine/patches/0026-guest-virtual-pool-mapping-log-and-tile-queries.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/hle_nvn.c`: a sparse pool's mapping log and per-tile queries, ported from seedds/nxnative `1d4b8e82` and `1110473c` (MIT, © 2026 seedds) onto S2Arm's virtual-pool locks; changes marked `RewindBox (patch 0026)` with their sources |
| `build-utils/s2arm/engine/patches/0027-guest-queue-block-in-the-recording-stream.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_rec.h`: a queue operation in the recording stream, ported from seedds/nxnative `1d4b8e82` (MIT, © 2026 seedds), on the main lane and the submit thread only; changes marked `RewindBox (patch 0027)` with their sources |
| `build-utils/s2arm/engine/patches/0028-guest-placement-sparse-textures-for-packaged-arrays.patch` (delivered since IPA 771 at the latest) | adds `graphics/nvn/gfx/nvn/nvn_sparse_tiles.inc` (placement sparse textures ported from seedds/nxnative `1d4b8e82` with `1110473c`'s mapping order and `a9005a51`'s rule, MIT, © 2026 seedds, with S2Arm adaptations marked); modifies `graphics/nvn/gfx/nvn/nvn_mtl.m`, `graphics/nvn/gfx/nvn/nvn_session.inc` and S2Arm's `THIRD_PARTY_LICENSES.md` (its graphics-layer row names the seedds commits ported from patch 0023 on); changes marked `RewindBox (patch 0028)` with their sources |
| `build-utils/s2arm/engine/patches/0029-guest-placement-tiles-shared-by-physical-memory.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_sparse_tiles.inc`, `graphics/nvn/gfx/nvn/nvn_mtl.m`, `graphics/nvn/gfx/nvn/nvn_mtl.h`, `graphics/nvn/gfx/nvn/hle_nvn.c`: tiles shared by physical memory and GPU writes marking them, ported from seedds/nxnative `1110473c` (MIT, © 2026 seedds); changes marked `RewindBox (patch 0029)` with their sources |
| `build-utils/s2arm/engine/patches/0030-guest-gpu-written-placement-sparse-textures.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_sparse_tiles.inc`, `graphics/nvn/gfx/nvn/nvn_mtl.m`: GPU-written placement sparse textures, ported from seedds/nxnative `1d4b8e82` (MIT, © 2026 seedds); changes marked `RewindBox (patch 0030)` with their sources |
| `build-utils/s2arm/engine/patches/0031-guest-id-view-cache-follows-sparse-mappings.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (written for RewindBox after the idea of seedds/nxnative `df9ca262`, none of its code; Apache-2.0 as the file it joins): a texture ID's cached view follows its sparse pool's mappings; changes marked `RewindBox (patch 0031)` |
| `build-utils/s2arm/engine/patches/0032-guest-placement-sparse-review-fixes-across-the-series.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m`, `graphics/nvn/gfx/nvn/nvn_sparse_tiles.inc` (written for RewindBox; corrections to the code of patches 0028-0031): changes marked `RewindBox (patch 0032)` |
| `build-utils/s2arm/engine/patches/0033-guest-prewarm-from-the-device-user-list-without-a-seed.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m`, `graphics/nvn/gfx/nvn/pso_archive.h` (written for RewindBox, Apache-2.0 as the files they join): a package without a seed list prewarms from the device's user list, and first-use pipelines are written to the pipeline archive; changes marked `RewindBox (patch 0033)` |
| `build-utils/s2arm/engine/patches/0034-guest-masked-multi-draw-encodes-covered-by-their-draw.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (written for RewindBox, Apache-2.0 as the file it joins): a masked multi-draw's later encodes are covered like the draw before them; change marked `RewindBox (patch 0034)` |
| `build-utils/s2arm/engine/patches/0035-guest-gpu-written-storage-by-range-not-by-pool.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m`, `graphics/nvn/gfx/nvn/hle_nvn.c`, `graphics/nvn/gfx/nvn/nvn_session.inc`, `graphics/nvn/tests/t_nvn_poolflush.m`: GPU writes recorded by storage range, ported from seedds/nxnative `e2b76d4e` and `c06d1e79` (MIT, © 2026 seedds) with S2Arm adaptations; changes marked `RewindBox (patch 0035)` with their sources |
| `build-utils/s2arm/engine/patches/0036-guest-memory-in-1-gb-files-and-disk-lines.patch` (delivered since IPA 771 at the latest) | modifies `runtime/src/vawin.c`, `runtime/src/energy.c`, `ios/app.m`: guest memory in 1 GB files, ported from seedds/nxnative `865cc35f` / `8d5d4f1b` (MIT, © 2026 seedds; S2Arm's `runtime/` is Apache-2.0 and the ported part keeps its MIT notice in the comments), and more disk counters in the heartbeat line; changes marked `RewindBox (patch 0036)` with their sources |
| `build-utils/s2arm/engine/patches/0037-upstream-attachment-snapshot-all-slots-cross-queue-buffer-lifetime-mesh-attribute-readback.patch` (delivered since IPA 771 at the latest) | S2Arm's own later commits `0ad77941` (`graphics/nvn/gfx/nvn/nvn_mtl.m`, `graphics/nvn/tests/t_nvn_fb_pin.m`), `36d85975` (`graphics/nvn/gfx/nvn/nvn_mtl.m`, `graphics/nvn/gfx/nvn/nvn_xqueue.inc`, `graphics/nvn/tests/t_nvn_xqueue.m`; its `docs/` note left out) and `a3e7768c` (`graphics/tools/direct/dsh/MeshStage.cs`, `graphics/tools/direct/tests/t_meshstage.py`, `translator/dmsh_chain.lock`, `translator/dmsh_xlate_bin/dmsh_xlate.dll` and `.pdb`, rebuilt by S2Arm from that source), unmodified apart from line offsets (Apache-2.0, S2Arm authors; no RewindBox code) |
| `build-utils/s2arm/engine/patches/0038-guest-mapped-region-anonymous-under-file-backing-and-upstream-recording-interning.patch` (delivered since IPA 771 at the latest) | modifies `runtime/src/vawin.c`, `runtime/src/svc_mem.c`, `runtime/tests/t_guest_file.c`, `graphics/nvn/gfx/nvn/nvn_mtl.m`: the mapped region kept anonymous under file backing, ported from S2Arm's own later commits `c1d9fd9c`, `d8b0f8fd`, `0b2d2d26`, `07314902`, `f83bd54a` (Apache-2.0, S2Arm authors) and adapted to the window files of patch 0036; changes marked `RewindBox (patch 0038)`; and S2Arm's `3fbde57c` (`graphics/nvn/gfx/nvn/hle_nvn.c`, `graphics/nvn/tests/t_nvn_cmdshadow.c`) unmodified apart from line offsets |
| `build-utils/s2arm/engine/patches/0039-upstream-switch2-video-sdk19-decoder-forms-and-h264.patch` (delivered since IPA 771 at the latest) | S2Arm's own later commits `5d579b5c`, `a39c22da`, `ad8b438d`, `2ed2a0ba` and `437c3abc` (`graphics/nvn/gfx/nvn/nvn2_codec.c`, `graphics/nvn/tests/t_nvn2_codec.c`, `graphics/nvn/tests/t_nvn2_codec_h264.inc`, `runtime/tests/mk/nvn2_codec.mk`), source changes only (Apache-2.0, S2Arm authors; no RewindBox code): unmodified except two comments kept without a sentence naming the build switch of S2Arm `1c356a15` (not taken); the pin `6b6a5715` predates them |
| `build-utils/s2arm/engine/patches/0040-guest-lookahead-loads-no-shader-and-switch2-stages-translated-ahead.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m`, `graphics/nvn/host/dsh_miss.inc`, `graphics/nvn/host/dm.h` (written for RewindBox on S2Arm's own code, Apache-2.0; no third-party code): the precompile lookahead loads no shader on the submit thread, and Switch 2 stages not translated yet are translated on a background queue and their libraries loaded on S2Arm's urgent lanes; changes marked `RewindBox (patch 0040)` |
| `build-utils/s2arm/engine/patches/0041-upstream-task-mesh-pipelines-skip-rules-prewarm-and-typed-outputs.patch` (delivered since IPA 771 at the latest) | S2Arm's own later commits `ee10ef58`, `922bfe6f`, `bf2b4790`, `ccaae27e`, `44096149`, `71fe15c4`, `a48d8dc6`, `8fe07955` and `d0719d44` (`graphics/nvn/gfx/nvn/nvn_geometry.inc`, `graphics/nvn/gfx/nvn/nvn_mtl.m`, `graphics/nvn/gfx/nvn/nvn_tensor.inc`, `graphics/nvn/host/dsh_miss.inc`, `graphics/nvn/host/mesh_pad.h`, their tests and `graphics/tools/direct/` seed tools), source changes only (Apache-2.0, S2Arm authors); one conflict resolved to S2Arm's code, a comment where S2Arm `06e2e8e9` (not taken) changed a line, and one RewindBox addition marked `RewindBox (patch 0041)` in `nvn_geometry.inc` (the typed-output variant for a task / mesh pipeline; no third-party code); the pin `6b6a5715` predates them |
| `build-utils/s2arm/engine/patches/0042-upstream-core3-game-threads-tier-and-guest-memory-in-files.patch` (delivered since IPA 771 at the latest) | S2Arm's own later commits `c4b04b9b` and `66a2523e` (`runtime/src/thread.c`, `runtime/include/s2a_qos.h`, `runtime/tests/t_thread.c`), source changes only (Apache-2.0, S2Arm authors), applied without conflict, and one RewindBox addition marked `RewindBox (patch 0042)` in `thread.c` (a game thread of core 3 alone keeps the other game threads' tier while the guest's memory is in files; no third-party code); the pin `6b6a5715` predates them |
| `build-utils/s2arm/engine/patches/0043-guest-review-fixes-attachment-scan-and-translation-handover.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m`, `graphics/nvn/host/dsh_miss.inc`, `graphics/nvn/tests/t_dsh_stats.c` (written for RewindBox on S2Arm's own code, Apache-2.0; no third-party code): review fixes of patch 0040, marked `RewindBox (patch 0043)` |
| `build-utils/s2arm/engine/patches/0044-upstream-padded-variant-program-pick-and-review-fixes-of-mesh-pipelines.patch` (delivered since IPA 771 at the latest) | S2Arm's own later commits `dd642742`, `f035bd09`, `cdbf3f7b` and `9e7dfe64` (`graphics/nvn/gfx/nvn/nvn_mtl.m`, the new `graphics/nvn/gfx/nvn/vp_prog_pick.h`, `graphics/nvn/tests/t_vp_prog_pick.c`, `graphics/nvn/tests/t_nvn_mesh.m`, `runtime/tests/mk/vp_prog_pick.mk`, `graphics/tools/direct/run_knowledge.py`), source changes only (Apache-2.0, S2Arm authors; the new header carries S2Arm's SPDX line), applied without conflict, and RewindBox changes marked `RewindBox (patch 0044)` in `nvn_mtl.m`, `nvn_geometry.inc` and `nvn_session.inc` (review fixes of patch 0041 and one log line; no third-party code); the pin `6b6a5715` predates them |
| `build-utils/s2arm/engine/patches/0045-upstream-target-dump-by-class-and-guest-screenshot-frame-capture.patch` (delivered since IPA 771 at the latest) | S2Arm's own later commit `93b8ee0f` (`graphics/nvn/gfx/nvn/nvn_mtl.m`, `graphics/nvn/tests/t_nvn_texdump.m`, `ios/settings.m`, `runtime/tests/mk/nvn_texdump.mk`), source changes only (Apache-2.0, S2Arm authors), applied without conflict, and RewindBox changes marked `RewindBox (patch 0045)` in `nvn_mtl.m`, `nvn_session.inc` and `ios/app.m` (a frame capture asked for by a screenshot; no third-party code); the pin `6b6a5715` predates it |
| `build-utils/s2arm/engine/patches/0046-guest-draws-over-a-depth-prepass-wait-for-their-pipeline.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m`, `graphics/nvn/gfx/nvn/nvn_geometry.inc` (written for RewindBox on S2Arm's own code, Apache-2.0; no third-party code): a draw over a depth prepass waits for its pipeline instead of being skipped while it compiles; changes marked `RewindBox (patch 0046)` |
| `build-utils/s2arm/engine/patches/0047-upstream-packaged-layout-nibbles-and-minimal-layout.patch` (delivered since IPA 771 at the latest) | S2Arm's own later commit `3e0a61a0` (`graphics/nvn/gfx/nvn/nvn_tex.c`, `nvn_tex.h`, `hle_nvn.c`, `nvn_mtl.m`, the texture tests including the new `graphics/nvn/gfx/tex/tests/t_tex_layout.c`, `graphics/nvn/gfx/tex/README.md` and three Android files), source changes only (Apache-2.0, S2Arm authors; S2Arm's port of nxnative's layout rules), applied without conflict, its notes file not taken, and RewindBox changes marked `RewindBox (patch 0047)` in `nvn_tex.c` and `nvn_sparse_tiles.inc` (no third-party code); the pin `6b6a5715` predates it |
| `build-utils/s2arm/engine/patches/0048-terrain-tiles-keep-render-target-use-and-capture-of-every-draw.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (written for RewindBox on S2Arm's own code, Apache-2.0; no third-party code): render-target use kept by storage for packaged textures drawn into, and a screenshot's frame capture that records every draw and saves the textures it samples; changes marked `RewindBox (patch 0048)` |
| `build-utils/s2arm/engine/patches/0049-guest-review-fixes-of-0048-sticky-render-target-and-capture-sheets.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m`, `graphics/nvn/gfx/nvn/nvn_session.inc` (written for RewindBox on S2Arm's own code, Apache-2.0; no third-party code): review fixes of patch 0048; changes marked `RewindBox (patch 0049)` |
| `build-utils/s2arm/engine/patches/0050-guest-sparse-mip-tails-shared-by-memory-and-storage-textures-made-renderable.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_sparse_tiles.inc` (code of patches 0028-0030, ported from seedds/nxnative under MIT, © 2026 seedds) and `graphics/nvn/gfx/nvn/nvn_mtl.m` (written for RewindBox; no third-party code in this change): a mip tail of a placement sparse texture shared by physical memory, and textures taken from their storage made with render-target use; changes marked `RewindBox (patch 0050)` |
| `build-utils/s2arm/engine/patches/0051-guest-fragment-depth-register-with-partial-colour-masks-and-capture-shader-sources.patch` (delivered since IPA 771 at the latest) | modifies `compat/tree/src/Ryujinx.Graphics.Shader/Translation/TranslatorContext.cs` (S2Arm's copy of the Ryujinx tree, MIT) and `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm's own code, Apache-2.0); written for RewindBox, no third-party code: the register of a fragment shader's depth output counted in four-register colour targets, and a frame capture that keeps the translated source of the shaders it binds; changes marked `RewindBox (patch 0051)` |
| `build-utils/s2arm/engine/patches/0052-guest-mapped-region-stays-in-the-window-files-on-the-low-memory-tier.patch` (delivered since IPA 771 at the latest) | modifies `runtime/src/vawin.c` and `runtime/tests/t_guest_file.c` (S2Arm's own code, Apache-2.0; the code of patch 0038, itself ported from S2Arm's later commits under the same licence); written for RewindBox, no third-party code: the rule that decides whether the game's mapped region is kept out of the window files; changes marked `RewindBox (patch 0052)` |
| `build-utils/s2arm/engine/patches/0053-guest-cross-queue-event-waits-park-on-events-the-game-only-sets-back.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` and `graphics/nvn/gfx/nvn/nvn_xqueue.inc` (S2Arm's tree; the cross-queue park they hold is part of the direct graphics layer listed above, MIT, © 2026 seedds); written for RewindBox, no code taken from elsewhere: which event waits park a queue, and two counters in the statistics line; changes marked `RewindBox (patch 0053)` |
| `build-utils/s2arm/engine/patches/0054-guest-frame-capture-takes-a-cpu-profile-and-per-encoder-gpu-times.patch` (delivered since IPA 771 at the latest) | modifies `runtime/src/cpuprof.c` and `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm's own code, Apache-2.0); written for RewindBox, no third-party code: a sampling window on request written as raw addresses, and the frame capture asking for it and for the per-encoder GPU times; changes marked `RewindBox (patch 0054)` |
| `build-utils/s2arm/engine/patches/0055-guest-frame-capture-leaves-out-levels-over-16-m-pixels.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (the frame capture of patch 0045; written for RewindBox, no third-party code): a size limit on the images a guest capture writes; changes marked `RewindBox (patch 0055)` |
| `build-utils/s2arm/engine/patches/0056-guest-stage-bytes-kept-and-stale-translations-made-again-at-the-start.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/host/dsh_miss.inc` and `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm's own code, Apache-2.0); written for RewindBox, no third-party code: a stage's control section and code kept beside its translation, and the prewarm translating a stale key again from them; changes marked `RewindBox (patch 0056)` |
| `build-utils/s2arm/engine/patches/0057-guest-snapshot-storage-kept-by-shape.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm's own code, Apache-2.0); written for RewindBox, no third-party code: the depth and feedback snapshot textures kept by shape; changes marked `RewindBox (patch 0057)` |
| `build-utils/s2arm/engine/patches/0058-guest-shared-textures-idle-time-counted-in-game-submissions.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` and `graphics/nvn/gfx/nvn/nvn_xqueue.inc` (S2Arm's tree; the shared-texture table is part of the direct graphics layer listed above); written for RewindBox, no third-party code: the idle time of a shared texture also counted in the game's own submissions; changes marked `RewindBox (patch 0058)` |
| `build-utils/s2arm/engine/patches/0059-guest-frame-signatures.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` and `graphics/nvn/gfx/nvn/hle_nvn.c` (S2Arm's own code, Apache-2.0); written for RewindBox, no third-party code (the hashes are FNV-1a and multiply-xorshift mixes written out): a record of each frame's draws, GPU-written counts and timestamps, with log lines and a file in a capture's folder; changes marked `RewindBox (patch 0059)` |
| `build-utils/s2arm/engine/patches/0060-guest-storage-known-to-hold-zeros-is-not-read.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm's own code, Apache-2.0; the write ledger and the content check it changes are part of the direct graphics layer listed above); written for RewindBox, no third-party code: pages the system knows to hold zeros (mincore, the file system's block map) are not read for the ledger's hashes or the content check; changes marked `RewindBox (patch 0060)` |
| `build-utils/s2arm/engine/patches/0061-guest-measurements-taken-by-the-engine-in-slow-stretches.patch` (delivered since IPA 771 at the latest) | modifies `runtime/src/cpuprof.c`, `graphics/nvn/gfx/nvn/nvn_mtl.m` and `ios/app.m` (S2Arm's own code, Apache-2.0); written for RewindBox, no third-party code: the sampler also samples waiting threads, the renderer asks for a profile by itself in slow stretches, and the heartbeat line says whether a debugger is attached; changes marked `RewindBox (patch 0061)` |
| `build-utils/s2arm/engine/patches/0062-guest-game-threads-user-interactive.patch` (delivered since IPA 771 at the latest) | modifies `runtime/src/thread.c` (S2Arm's own code, Apache-2.0); written for RewindBox: the scheduling class of a game's threads in a RewindBox guest. It follows a setting of `cheemu21/plumber-racer-2` (`dm/host/hle_thread.c`, MIT), whose comment the patch quotes in one sentence with its source; no code of that project is taken; changes marked `RewindBox (patch 0062)` |
| `build-utils/s2arm/engine/patches/0063-guest-frame-signatures-name-the-passes-and-words-that-differ.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (the records of patch 0059; written for RewindBox, no third-party code): each pass's and each GPU-written word's share of the last frames' records, and a second log line naming those that differ; changes marked `RewindBox (patch 0063)` |
| `build-utils/s2arm/engine/patches/0064-guest-frame-signatures-count-conditional-rendering-and-name-the-draws.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (the records of patches 0059 and 0063, and six lines of the conditional rendering replay that call them; written for RewindBox, no third-party code): each frame's conditional rendering outcomes, each draw's shader keys and counts for the last frames, and the tests that compare neighbouring frames; changes marked `RewindBox (patch 0064)` |
| `build-utils/s2arm/engine/patches/0065-guest-long-frames-say-what-the-process-did-during-them.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/hle_nvn.c` (S2Arm's long-frame line; written for RewindBox, no third-party code): the process's CPU time, page faults, blocks read, context switches, write-protection faults and display waits of a long frame; changes marked `RewindBox (patch 0065)` |
| `build-utils/s2arm/engine/patches/0066-guest-vertex-shaders-take-their-base-instance-from-metal.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm's own code, Apache-2.0; written for RewindBox, no third-party code): the vertex shaders' base instance read from Metal, the rebuild from the translation as written, the capture's copy and the base-instance diagnostic; changes marked `RewindBox (patch 0066)` |
| `build-utils/s2arm/engine/patches/0067-guest-frame-signatures-by-identity-base-instances-and-screen-recording-marks.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm's own code, Apache-2.0; written for RewindBox, no third-party code): the frame records compared by identity, base-instance records, per-frame counts, dumps written off the replay thread and the screen-recording marks; changes marked `RewindBox (patch 0067)` |
| `build-utils/s2arm/engine/patches/0068-guest-display-pacing-latency-and-timing-lines.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m`, `graphics/nvn/gfx/nvn/hle_nvn.c`, `graphics/nvn/gfx/nvn/nvn_fps.c`, `graphics/nvn/gfx/nvn/nvn_obj.h`, `graphics/nvn/gfx/nvn/nvn_rec.h`, `graphics/nvn/gfx/nvn/nvn_xqueue.inc`, `graphics/nvn/host_adapt.m`, `graphics/gate.sh`, `graphics/nvn/tests/t_fps_limit.m`, `graphics/nvn/tests/t_fps_limit.sh`, `graphics/nvn/tests/README_fps_limit.md`, `ios/hud.m`, `runtime/include/s2a_hud.h`, `runtime/include/s2a_ui_text.h`, `runtime/src/ap_host.c`, `runtime/src/cpuprof.c` and `runtime/src/hud.c` (S2Arm's own code, Apache-2.0; written for RewindBox, no third-party code): the display link under the FPS limit, the present depth, the busy GPU clock of report times, the FPS pill and the timing lines, and the FPS-limit test that follows them; changes marked `RewindBox (patch 0068)` |
| `build-utils/s2arm/engine/patches/0069-guest-first-use-pipelines-and-translations-out-of-the-frame.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m`, `graphics/nvn/gfx/nvn/hle_nvn.c`, `graphics/nvn/gfx/nvn/nvn_session.inc`, `graphics/nvn/host/dsh_miss.inc` and `graphics/nvn/tests/t_nvn_pso_lookahead.m` (S2Arm's own code, Apache-2.0; written for RewindBox, no third-party code): pipeline lanes, the bind-time hand-over of untranslated stages, the start pass over kept stages, the bounded late waits and the translation counts; changes marked `RewindBox (patch 0069)` |
| `build-utils/s2arm/engine/patches/0070-guest-storage-reads-read-ahead-and-red-lines-for-real-holes.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m`, `graphics/nvn/gfx/nvn/hle_nvn.c` and `graphics/nvn/gfx/nvn/nvn_sparse_tiles.inc` (S2Arm's own code, Apache-2.0; written for RewindBox, no third-party code): read-ahead of texture storage, the red lines for unreadable storage, the resident-memory labels and the page counts; changes marked `RewindBox (patch 0070)` |
| `build-utils/s2arm/engine/patches/0071-guest-textures-and-snapshots-reused-when-the-game-resizes.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m`, `graphics/nvn/gfx/nvn/nvn_session.inc`, `graphics/nvn/tests/t_nvn_alias_overwrite.m` and `runtime/tests/mk/nvn_alias_overwrite.mk` (S2Arm's own code, Apache-2.0; written for RewindBox, no third-party code): the reuse pool of shared textures, the snapshot pools, kept views, the finalized-texture ring, the initial content copy and the memory-pressure release; changes marked `RewindBox (patch 0071)` |
| `build-utils/s2arm/engine/patches/0072-guest-fewer-render-pass-splits-and-submission-chunks.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m`, `graphics/nvn/gfx/nvn/nvn_mtl.h`, `graphics/nvn/gfx/nvn/hle_nvn.c`, `graphics/nvn/gfx/nvn/nvn_session.inc` and `graphics/nvn/gfx/nvn/nvn_xqueue.inc` (S2Arm's own code, Apache-2.0; written for RewindBox, no third-party code): multi-draw masking before the pass, the residency commit before each command buffer commit, the recorded signal lists, one completion handler and the pieces line; changes marked `RewindBox (patch 0072)` |
| `build-utils/s2arm/engine/patches/0073-guest-encoding-cost-and-gpu-work.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m`, `graphics/nvn/gfx/nvn/hle_nvn.c`, `graphics/nvn/gfx/nvn/nvn_geometry.inc`, `graphics/nvn/gfx/nvn/nvn_rec.h`, `graphics/nvn/gfx/nvn/nvn_session.inc` and `runtime/src/thread.c` (S2Arm's own code, Apache-2.0; written for RewindBox, no third-party code): argument-table and view caches, the encode threads' time constraint, the tile-memory inference with handle readers, the shading-rate counts and the image-class variants; changes marked `RewindBox (patch 0073)` |
| `build-utils/s2arm/engine/patches/0074-guest-waits-after-the-global-lock-yields-dirty-ranges-and-sampler.patch` (delivered since IPA 771 at the latest) | modifies `runtime/src/thread.c`, `runtime/src/cpuprof.c`, `runtime/src/vawin.c`, `graphics/nvn/gfx/nvn/nvn_dirty.c`, `runtime/tests/support/run_pause_wait_host.py` and `runtime/tests/support/run_pause_wait_linux.py` (S2Arm's own code, Apache-2.0; written for RewindBox, no third-party code): guest waits after the global lock, the yield backoff, the sorted dirty-range index, the sampler, the directory and thread lines, and the test adapters that follow them; changes marked `RewindBox (patch 0074)` |
| `build-utils/s2arm/engine/patches/0075-guest-ios-shell-rumble-store-bench-vm-statistics-screen-capture.patch` (delivered since IPA 771 at the latest) | modifies `ios/app.m`, `ios/controller.m` and `runtime/src/crash.c` (S2Arm's own code, Apache-2.0; written for RewindBox, no third-party code): the rumble fallback, the store bench after the debugger, the machine's VM and CPU statistics and the screen-capture observer; changes marked `RewindBox (patch 0075)` |
| `build-utils/s2arm/engine/patches/0076-guest-services-romfs-index-across-installs-gc-heartbeat-service-lines.patch` (delivered since IPA 771 at the latest) | modifies `services/S2A.Services/RomFsIndex.cs`, `services/S2A.Services/Application.cs`, `services/S2A.Services/MemDiag.cs`, `services/S2A.Services/Native.cs`, `services/S2A.Services/Red.cs` and `runtime/src/os.c` (S2Arm's own code, Apache-2.0; written for RewindBox, no third-party code): the RomFS index kept with the game's caches and its content stamp, the GC heartbeat and the service lines in the engine journal; changes marked `RewindBox (patch 0076)` |
| `build-utils/s2arm/engine/patches/0077-guest-converted-indirect-draws-and-buffer-copies-after-pending-updates-land.patch` (delivered since IPA 771 at the latest) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm's own code, Apache-2.0; written for RewindBox, no third-party code): the deferred inline updates land before the indirect-draw conversion, the 8-bit index expansion and the buffer-texture copies take their write epoch; changes marked `RewindBox (patch 0077)` |
| `build-utils/s2arm/engine/patches/0078-guest-frame-rate-limit-changed-during-play.patch` (delivered since IPA 772) | modifies `graphics/nvn/gfx/nvn/nvn_fps.c`, `graphics/nvn/gfx/nvn/nvn_fps.h` and `runtime/src/hud.c` (S2Arm's own code, Apache-2.0; written for RewindBox, no third-party code): the frame-rate limit can be changed during play through the exported `s2a_rb_guest_set_fps_limit`; changes marked `RewindBox (patch 0078)` |
| `build-utils/s2arm/engine/patches/0079-guest-present-depth-wait-only-while-the-game-keeps-its-pace.patch` (delivered since IPA 772) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm's own code, Apache-2.0; written for RewindBox, no third-party code): the present queue drain wait only while the game keeps its pace; changes marked `RewindBox (patch 0079)` |
| `build-utils/s2arm/engine/patches/0080-guest-texture-read-ahead-wider-while-memory-is-not-low.patch` (delivered since IPA 772) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm's own code, Apache-2.0; written for RewindBox, no third-party code): the texture read-ahead budget doubled while memory is not low; changes marked `RewindBox (patch 0080)` |
| `build-utils/s2arm/engine/patches/0081-guest-precompile-lookahead-keeps-more-pipelines-in-flight.patch` (delivered since IPA 772) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` and `graphics/nvn/tests/t_nvn_pso_lookahead.m` (S2Arm's own code, Apache-2.0; written for RewindBox, no third-party code): the precompile lookahead keeps up to 32 pipeline builds in flight with the lanes of patch 0069; changes marked `RewindBox (patch 0081)` |
| `build-utils/s2arm/engine/patches/0082-guest-upload-ring-of-eight-slots.patch` (delivered since IPA 775) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm's own code, Apache-2.0; written for RewindBox, no third-party code): the upload ring has 8 slots instead of 3; changes marked `RewindBox (patch 0082)` |
| `build-utils/s2arm/engine/patches/0083-guest-dynamic-resolution-held-at-its-size.patch` (delivered since IPA 778) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm's own code, Apache-2.0; written for RewindBox, no third-party code): a frame's timestamp reports read at least the frame's hold after its first TIMESTAMP_TOP, so the game's dynamic resolution keeps its size; changes marked `RewindBox (patch 0083)` |
| `build-utils/s2arm/engine/patches/0084-guest-lighter-automatic-measurements.patch` (delivered since IPA 778) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` and `runtime/src/cpuprof.c` (S2Arm's own code, Apache-2.0; written for RewindBox, no third-party code): three automatic measurements a process, their CPU profile sampled 100 times a second from a user-initiated thread; changes marked `RewindBox (patch 0084)` |
| `build-utils/s2arm/engine/patches/0085-guest-new-shaders-start-beside-the-submit-thread.patch` (delivered since IPA 778) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` and `graphics/nvn/host/dsh_miss.inc` (S2Arm's own code, Apache-2.0; written for RewindBox, no third-party code): the precompile lookahead runs again once libraries were built and before a library is built on the submit thread, and a first use waiting for a translation lends the translating thread its urgency; changes marked `RewindBox (patch 0085)` |
| `build-utils/s2arm/engine/patches/0086-guest-smaller-texture-reuse-pool.patch` (delivered since IPA 778) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm's own code, Apache-2.0; written for RewindBox, no third-party code): the shared-texture reuse pool holds at most 48 MB and lets a texture go after 120 idle frames; changes marked `RewindBox (patch 0086)` |
| `build-utils/s2arm/engine/patches/0087-guest-under-heat-resolution-steps-down-and-yields-back-off-sooner.patch` (delivered since IPA 778) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` and `runtime/src/thread.c` (S2Arm's own code, Apache-2.0; written for RewindBox, no third-party code): while the thermal state is serious or critical, the game's TIMESTAMP reports read past its dynamic-resolution band so it lowers its own resolution, and the yields' backoff starts after 50 µs; changes marked `RewindBox (patch 0087)` |
| `build-utils/s2arm/engine/patches/0088-guest-texture-pool-as-before-workgroup-rests-under-heat-audio-lines-journaled.patch` (delivered since IPA 781) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m`, `runtime/src/thread.c` and `services/S2A.Services/Native.cs` (S2Arm's own code, Apache-2.0; written for RewindBox, no third-party code): the 192 MB shared-texture reuse pool is the default again, the frame workgroup takes no intervals while the thermal state is serious or critical, and the audio backend's lines also reach host.log; changes marked `RewindBox (patch 0088)` |
| `build-utils/s2arm/engine/patches/0089-guest-pool-read-ahead-idle-upload-slots-shrink-host-memory-by-tag.patch` (delivered since IPA 781) | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m`, `runtime/src/vawin.c` and `ios/app.m` (S2Arm's own code, Apache-2.0; written for RewindBox, no third-party code): an upload that finds pages of its storage not in memory asks the pool around it ahead, an upload slot's grown staging block goes back to 4 MB when idle, and the heartbeat gives the host's memory by VM tag; changes marked `RewindBox (patch 0089)` |
| `build-utils/s2arm/engine/patches/0090-nvn2-keep-supported-vertex-attributes.patch` | modifies `graphics/nvn/gfx/nvn/hle_nvn.c` (S2Arm's own code, Apache-2.0). Written for RewindBox, no third-party code. Records the supported prefix of a larger NVN2 vertex state and reports populated upper slots. Changes marked `RewindBox (patch 0090)`. |
| `build-utils/s2arm/engine/patches/0091-trim-idle-staging-under-memory-pressure.patch` | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm's own code, Apache-2.0). Written for RewindBox, no third-party code. Tracks cumulative upload-slot use and may trim idle staging earlier under memory pressure. Changes marked `RewindBox (patch 0091)`. |
| `build-utils/s2arm/engine/patches/0092-report-compressed-vm-across-the-process.patch` | modifies `runtime/src/vawin.c` and `ios/app.m` (S2Arm's own code, Apache-2.0). Written for RewindBox, no third-party code. Reports swapped or compressed pages by mapping type and tag inside and outside the guest window. Changes marked `RewindBox (patch 0092)`. |
| `build-utils/s2arm/engine/patches/0093-guest-frame-workgroup-rests-when-cadence-is-stable.patch` | modifies `runtime/src/thread.c` (S2Arm's own code, Apache-2.0). Written for RewindBox. Rests the frame deadline hint at a fair thermal state while cadence holds. Changes marked `RewindBox (patch 0093)`. |
| `build-utils/s2arm/engine/patches/0094-guest-coalesce-gameplay-pipeline-archives.patch` | modifies `graphics/nvn/gfx/nvn/pso_archive.h` and `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm code, with the archive's MacNativeGames MIT attribution retained). Written for RewindBox. Groups archive writes during gameplay and defers the next batch while a required pipeline is waiting. Marked `RewindBox (patch 0094)`. |
| `build-utils/s2arm/engine/patches/0095-guest-back-off-repeated-worker-polls-before-heating.patch` | modifies `runtime/src/thread.c` (S2Arm, Apache-2.0). Written for RewindBox. Adds an earlier backoff for repeated worker polls; marked `RewindBox (patch 0095)`. |
| `build-utils/s2arm/engine/patches/0096-guest-bound-speculative-pool-reads-before-thermal-pressure.patch` | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm, Apache-2.0). Written for RewindBox. Bounds speculative pool read-ahead by thermal state; marked `RewindBox (patch 0096)`. |
| `build-utils/s2arm/engine/patches/0097-guest-drain-read-ahead-before-parking.patch` | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` and `nvn_session.inc` (S2Arm, Apache-2.0). Written for RewindBox. Drains guest-window read-ahead work before retiring the session; marked `RewindBox (patch 0097)`. |
| `build-utils/s2arm/engine/patches/0098-guest-release-controller-before-returning-to-host.patch` | modifies `runtime/src/rb_guest.c` and `ios/app.m` (S2Arm, Apache-2.0). Written for RewindBox. Relinquishes controller ownership before the host processes an end or park; marked `RewindBox (patch 0098)`. |
| `build-utils/s2arm/engine/patches/0099-guest-honor-quit-during-resume.patch` | modifies `runtime/src/rb_guest.c` (S2Arm, Apache-2.0). Written for RewindBox. Carries a Quit request through an in-progress resume; marked `RewindBox (patch 0099)`. |
| `build-utils/s2arm/engine/patches/0100-guest-keep-mapped-shader-stage-bytes.patch` | modifies `graphics/nvn/host/dsh_miss.inc` and `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm, Apache-2.0). Written for RewindBox. Retains live stage bytes for previously mapped runtime translations. Marked `RewindBox (patch 0100)`. |
| `build-utils/s2arm/engine/patches/0101-guest-coalesce-urgent-shader-loads.patch` | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm, Apache-2.0). Written for RewindBox. Coalesces duplicate speculative library load requests. Marked `RewindBox (patch 0101)`. |
| `build-utils/s2arm/engine/patches/0102-guest-update-single-pool-index-edits.patch` | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` and `nvn_session.inc` (S2Arm, Apache-2.0). Written for RewindBox. Updates the address index after single pool mutations. Marked `RewindBox (patch 0102)`. |
| `build-utils/s2arm/engine/patches/0103-guest-reuse-registered-texture-type-views.patch` | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm, Apache-2.0). Written for RewindBox. Checks the cached compatible view before querying its registered source texture. Marked `RewindBox (patch 0103)`. |
| `build-utils/s2arm/engine/patches/0104-guest-confirm-save-import-commits.patch` | modifies `services/S2A.Services/SaveFolder.cs` and `services/S2A.Services/Saves.cs` (S2Arm, Apache-2.0). Written for RewindBox. Restores nested native exports and preserves imports that did not commit. Marked `RewindBox (patch 0104)`. |
| `build-utils/s2arm/engine/patches/0105-guest-batch-contiguous-demand-texture-probes.patch` | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm, Apache-2.0). Written for RewindBox. Batches residency probes for contiguous demand texture reads. Marked `RewindBox (patch 0105)`. |
| `build-utils/s2arm/engine/patches/0106-guest-reprime-recovered-audio-timeline.patch` | modifies `compat/tree/src/Ryujinx.Audio.Backends.Apple/AppleHardwareDeviceSession.cs` (S2Arm's copy of the Ryujinx tree, MIT). Written for RewindBox. Restores the priming step when recovering the audio timeline. Marked `RewindBox (patch 0106)`. |
| `build-utils/s2arm/engine/patches/0107-guest-bind-matching-color-snapshots-directly.patch` | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm, Apache-2.0). Written for RewindBox. Binds matching colour feedback snapshots directly. Marked `RewindBox (patch 0107)`. |
| `build-utils/s2arm/engine/patches/0108-guest-continue-bounded-vm-tag-samples.patch` | modifies `ios/app.m` and `runtime/src/vawin.c` (S2Arm, Apache-2.0). Written for RewindBox. Continues sampled VM attribution from the last mapping visited. Marked `RewindBox (patch 0108)`. |
| `build-utils/s2arm/engine/patches/0109-guest-prioritize-pipelines-that-stalled-races.patch` | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm, Apache-2.0). Written for RewindBox. Promotes pipelines with measured first-use waits during later prewarm. Marked `RewindBox (patch 0109)`. |
| `build-utils/s2arm/engine/patches/0110-guest-share-urgent-translated-shader-loads.patch` | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm, Apache-2.0). Written for RewindBox. Joins compatible shader library loads from translation completion and draw lookahead. Marked `RewindBox (patch 0110)`. |
| `build-utils/s2arm/engine/patches/0111-guest-reuse-attachment-descriptions-in-pipeline-lookahead.patch` | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm, Apache-2.0). Written for RewindBox. Reuses matching attachment metadata during pipeline prediction. Marked `RewindBox (patch 0111)`. |
| `build-utils/s2arm/engine/patches/0112-guest-reuse-immutable-uniform-bounds.patch` | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm, Apache-2.0). Written for RewindBox. Reuses byte-identical uniform bounds in the same Metal scratch generation. Marked `RewindBox (patch 0112)`. |
| `build-utils/s2arm/engine/patches/0113-guest-space-out-unsuccessful-worker-spin-probes.patch` | modifies `runtime/src/thread.c` (S2Arm, Apache-2.0). Written for RewindBox. Spaces out unsuccessful active re-probes on untimed worker waits. Marked `RewindBox (patch 0113)`. |
| `build-utils/s2arm/engine/patches/0114-guest-decode-frame-signature-shader-keys-once.patch` | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm, Apache-2.0). Written for RewindBox. Retains the numeric frame-signature key on a named shader after initialization. Marked `RewindBox (patch 0114)`. |
| `build-utils/s2arm/engine/patches/0115-guest-keep-base-display-ticks-in-game-30-fps.patch` | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm, Apache-2.0). Written for RewindBox. Keeps the native display refresh during the game’s automatic 30 FPS periods. Marked `RewindBox (patch 0115)`. |
| `build-utils/s2arm/engine/patches/0116-guest-coalesce-residency-inventories-per-frame.patch` | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm, Apache-2.0). Written for RewindBox. Coalesces duplicate residency inventories. Marked `RewindBox (patch 0116)`. |
| `build-utils/s2arm/engine/patches/0117-guest-prefetch-the-exact-bound-shader-variant.patch` | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m` (S2Arm, Apache-2.0). Written for RewindBox. Prefetches recorded shader binds using their actual variant identity. Marked `RewindBox (patch 0117)`. |
| `build-utils/s2arm/engine/patches/0118-guest-bind-imported-saves-to-their-profile.patch` | modifies `services/S2A.Services/SaveFolder.cs` and `services/S2A.Services/Application.cs` (S2Arm, Apache-2.0). Written for RewindBox. Selects the identifiable import profile before save allocation and reports whether the restore committed. Marked `RewindBox (patch 0118)`. |
| `build-utils/s2arm/engine/patches/0119-guest-check-title-of-imported-save-slots.patch` | modifies `services/S2A.Services/SaveFolder.cs` (S2Arm, Apache-2.0). Written for RewindBox. Checks the title of a pending save slot and restores the contents at the save root. Marked `RewindBox (patch 0119)`. |
| `build-utils/s2arm/engine/patches/0120-guest-show-the-resolved-launch-title.patch` | modifies `ios/loadpage.m` (S2Arm, Apache-2.0). Written for RewindBox. Displays the host's resolved title on the loading screen. Marked `RewindBox (patch 0120)`. |
| `build-utils/s2arm/engine/patches/0121-guest-hold-speculative-shader-work-under-heat-and-memory-pressure.patch` | modifies `graphics/nvn/gfx/nvn/nvn_mtl.m`, `graphics/nvn/gfx/nvn/pso_archive.h`, `graphics/nvn/host/dsh_miss.inc` (S2Arm, Apache-2.0). Written for RewindBox. Holds optional shader and pipeline work under heat, memory pressure and Low Power Mode. Marked `RewindBox (patch 0121)`. |
| `build-utils/s2arm/engine/patches/0122-guest-resume-and-drain-bounded-shader-work.patch` | RewindBox modifications to the pinned S2Arm sources (Apache-2.0). Shares the optional worker budget, wakes waiters when work ends and bounds archive retention. Required draws retain priority. |
| `build-utils/s2arm/engine/patches/0123-guest-repair-stage-inputs-and-share-exact-metal-libraries.patch` | RewindBox modifications to the pinned S2Arm sources (Apache-2.0). Checks and repairs the stage input used for retranslation. Identical effective vertex or mesh MSL can share a library in memory while preserving distinct shader functions. |
| `build-utils/s2arm/engine/patches/0124-guest-learn-actual-pipeline-transitions-and-rearm-prewarm.patch` | RewindBox modifications to the pinned S2Arm sources (Apache-2.0). Promotes an existing exact render-pipeline row when two prior runs agree on its successor, and rearms prewarming when a parked session actually rebuilds. |
| `build-utils/s2arm/engine/patches/0125-guest-recover-usable-metal-archives.patch` | RewindBox modifications to the pinned S2Arm sources (Apache-2.0). Recovers valid archive index rows after interruption, migrates legacy identity stamps with strict Metal validation and protects the slow-build timer lifetime. |
| `build-utils/s2arm/engine/patches/0126-guest-prefetch-the-resumed-depth-variant.patch` | RewindBox modifications to the pinned S2Arm sources (Apache-2.0). Uses the default depth convention of the new session when retaining prefetch entries and checks the real vertex function after reopening. |
| `build-utils/s2arm/engine/patches/0127-guest-synchronize-thermal-admission-and-pause-archive-batches.patch` | RewindBox modifications to the pinned S2Arm sources (Apache-2.0). Serializes optional admission with level changes and pauses archive batches between Metal descriptors. |
| `build-utils/s2arm/engine/patches/0128-guest-repair-refused-metal-and-verify-live-stage-input.patch` | RewindBox modifications to the pinned S2Arm sources (Apache-2.0). Checks retained stage input against the first live bind in the background and retries refused Metal source from verified input. |
| `build-utils/s2arm/engine/patches/0129-test-real-pipeline-transitions-over-three-metal-launches.patch` | RewindBox modifications to the pinned S2Arm sources (Apache-2.0). Runs independent training and replay processes with the real pipeline picker, encoder and pixel readback. |
| `build-utils/s2arm/prepare/patches/0001-rewriter-progress-report.patch` (on-device preparation library, S2ArmPrepare.xcframework) | modifies `runtime/rewriter/rewriter.c`, `runtime/rewriter/rewriter.h`: a progress callback per thread (`s2a_rewrite_set_progress`) called at each pass and inside the long loops; it only reads loop counters, no output byte depends on it (`test/s2arm_rewriter_progress_test.py`; outputs compared with the unpatched rewriter in `s2arm-prepare.yml`); changes marked `RewindBox` in comments |

`native/s2arm/prepare/s2arm_sha256.c` is not derived from S2Arm (SHA-256 written from FIPS 180-4; on Apple systems it
calls the system's CommonCrypto). `native/s2arm/prepare/s2arm_dirent.h` is not derived from S2Arm either (the readdir
entry types its walks read).

## System data tree (CI artifact of `build_sysdata_bundle.sh`; not in the repository)

To ship in the app with the engine, together with the licence texts in its `licenses/` folder:

| Part | Origin | Licence |
| --- | --- | --- |
| `systemdata/fonts/*.bfttf` (7 files, Switch shared-font names, fonts named "S2Arm Sans …" / "S2Arm Pad Icons") | generated by S2Arm `pack/fonts/make_open_fonts.py` (Apache-2.0) from Noto Sans JP/SC/TC/KR 2.004 and Noto Sans 2.015 at google/fonts commit `45e3d5269e4a17d823f6d84470bc084dc5ae46f6` (SHA-256 per file in S2Arm `pack/fonts/LICENSES.md`); Unihan 17.0.0 read for character lists only | SIL Open Font License 1.1 (`OFL-NotoSansCJK.txt`, `OFL-NotoSans.txt`); the icon glyphs are drawn by the generator |
| `systemdata/010000000000080E/` (time zone data) | IANA tz release pinned in S2Arm `services/systemdata/tzdata-pins.sh` (2026f, SHA-512 checked), compiled by `make_tzdata.sh` | public domain (tz `LICENSE`) |
| `systemdata/<id>/` + `<id>.synth` (0802, 0823, 0849 …) | empty but well-formed structures written by S2Arm `pack/sysdata_synth.py`; no Nintendo data | generated output of Apache-2.0 code |
| `tools/s2arm_prototype/zbic_batch/Program.cs` | test driver only (CI): compiles S2Arm's two ZBIC files from the pinned checkout; no S2Arm source stored |

## Points for the integration owner

- Apache-2.0 code linked into a GPL-3.0 application is compatible in that direction; the
  combined work is distributed under GPL-3.0 with the Apache notices kept.
- S2Arm's own notice says some of its upstream sources have no declared licence (community
  patches); none of that is used here, and the optional patch tables are left out of the port.
- No game, key, firmware or other protected content is in the repository or in the xcframework.
- The xcframework's identity file (`S2ArmPrepare-identity.json`, produced by
  `.github/workflows/s2arm-core.yml`) records the S2Arm commit, both archive hashes and the
  binary hashes for the pin.

## Runtime counter-review, 27 November 2026

Patches 0490–0494 modify `runtime/src/thread.c`, `runtime/src/svc_mem.c` and
`services/S2A.Services/Dispatcher.cs` in the pinned S2Arm sources. They enforce
thread admission atomically, handle allocation failures, synchronize memory
statistics with writers and restore comparison switches for two optimizations.
These RewindBox changes are provided under Apache-2.0. No third-party dependency
or game content is added; existing notices and the embedded modification notice
are retained. [Evidence and scope](evidence/s2arm-cpu-counterreview-0490/README.md).

Patches 0495–0500 modify `services/S2A.Services/RomFsIndex.cs`,
`runtime/src/svc_mem.c` and `runtime/src/far.c` (S2Arm, Apache-2.0). They
close failed RomFS opens, avoid duplicate index metadata and bound temporary
memory, compact the deferred-zero table and avoid unnecessary reset writes.

Patch 0501 packs the path offset and length read from the persisted RomFS
index in `services/S2A.Services/RomFsIndex.cs` (S2Arm, Apache-2.0).

Patches 0502–0505 modify the S2Arm optional-work governor in
`graphics/nvn/gfx/nvn/{nvn_mtl.m,nvn_session.inc,rb_spec_gate.h,rb_energy_guard.h}`
(Apache-2.0), including its publication, admission and notification paths.

Patches 0506–0512 extend the Apache-2.0 S2Arm NVN implementation in
`graphics/nvn/gfx/nvn` and its host checks in `graphics/nvn/tests`, and add an iOS benchmark companion in `ios`.
They modify encode handoff, scalar replay admission, display-slot retirement
and timestamp correlation. [Change details](evidence/s2arm-parallelism/README.md).

Patches 0513–0517 update the optional thermal governor and Metal 4 display
submission in the S2Arm graphics runtime, and validate compact paths in
`services/S2A.Services/RomFsIndex.cs` (Apache-2.0).

Patches 0524–0527 modify the Apache-2.0 S2Arm NVN implementation in
`graphics/nvn/gfx/nvn`, including optional-work admission, fixed GPU timing
and the blocking times of the persistent pipeline archive writer.

Patches 0528–0529 revise recovery and GPU probe ownership in the Apache-2.0 S2Arm NVN runtime.

RewindBox patches 0530 through 0533 modify heap diagnostic scheduling,
registered-texture traversal, frame-interpolation safe-stop admission and
drawable timing in the Apache-2.0 S2Arm runtime and iOS shell.

RewindBox patches 0534 through 0540 correct and extend patches 0471, 0504, 0513,
0520, 0524, 0526, 0531 and 0532 in the Apache-2.0 S2Arm NVN runtime
(`graphics/nvn/gfx/nvn`, `graphics/nvn/tests`) and its shader compiler
`graphics/tools/direct/dsh/Dsh.cs`.

RewindBox patches 0541 through 0618 modify the Apache-2.0 S2Arm NVN
implementation (`graphics/nvn/gfx/nvn`, `graphics/nvn/tests`) and runtime
(`runtime/src`), and the audio code of the MIT Ryujinx tree
(`compat/tree/src/Ryujinx.Audio`, `Ryujinx.Audio.Backends.Apple`,
`Ryujinx.Common`). [Patch registry](../build-utils/s2arm/engine/README.md).

RewindBox patches 0619 through 0638 modify the Apache-2.0 S2Arm NVN
implementation (`graphics/nvn/gfx/nvn`), runtime (`runtime/src`) and
services (`services/S2A.Services`), and the audio code of the MIT Ryujinx
tree (`compat/tree/src/Ryujinx.Audio`, `Ryujinx.Audio.Backends.Apple`).
Patches 0627, 0628, 0629, 0630, 0632, 0633, 0635 and 0638 port the S2Arm
commits `bd513eb4b` (with part of `2c6f42b27`), `c4752f8eb`, `9f1302b89`
(adapted), `16b0cd3c1`, `d873b4eee`, `f397ab9c9`, `1ee7de252` and
`b54c89986`, under the same licences.

RewindBox patches 0639 through 0647 modify the Apache-2.0 S2Arm NVN
implementation (`graphics/nvn/gfx/nvn`) and runtime (`runtime/src`). Patch 0639 adapts the S2Arm
commits `3bacbf201` and `a8696f33d`, and patch 0640 adapts `46182dfcd`
(new file `graphics/nvn/gfx/nvn/rb_texture_prelist.inc`), and patch 0647
adapts `6674b7feb`, under the same licence.

RewindBox patches 0648 through 0653 modify the same Apache-2.0 S2Arm NVN
implementation and runtime (`runtime/src/vawin.c`). They adapt no upstream
commit. Patch 0650 cites the behaviour of Apple's public XNU sources
(`bsd/vfs/vfs_cluster.c`, `osfmk/vm/vm_fault.c`) in a comment; no XNU code
is copied.

RewindBox patches 0331 through 0337 modify the same Apache-2.0 S2Arm NVN
implementation (`graphics/nvn/gfx/nvn`) and its frame code
(`graphics/metal/cs/NxFrames.cs`); 0330 is not assigned. Patches 0331, 0332
and 0334 adapt the S2Arm commits `f2b7222df`, `8f47d9961` and `e196e74df`,
and patch 0335 adapts `f115f47fc`, `c3e4aa460`, `9f9ab5e1f` and `27fb7901c`,
under the same licence.
Patches 0338 to 0341 adapt the S2Arm commits `898fcbf95`, `2e0ea191b`,
`a5e0576ba` with `3e716672c`, and `ef68a5036`, under the same licence.

RewindBox patch `0427` (`rb_nxnative_pso.h`, `rb_nxnative_catalog.inc`,
`rb_external_stages.inc`, `rb_prepare_stages.inc`) and the metadata catalog under
`native/s2arm/pso_catalog/` incorporate metadata layout and 65 Switch 2 pure
PSO/stage recipe manifests from `seedds/nxnative`
(`8e92abc30c206c247c2d53b14e30a29cea13e8fa`) under the MIT License
(`native/s2arm/pso_catalog/LICENSE`). Only NVN2 shader stage hashes and
pipeline metadata records exist in this catalog; no shaders, compiled binaries,
or Nintendo game data are included.
