"""Libretro collections rebuilt from source by RewindBox, reviewed before a delivery retains one.

The source-cores route of .github/workflows/libretro-cores.yml (build-utils/libretro_source_cores.py) authenticates
the retained collection file by file, compiles the pinned, patched sources of a few cores with the RewindBox JIT
interface (packages/libretro_internal_bridge/ios/Classes/RewindBoxLibretroJit.h) and keeps every other file byte for
byte. A delivery may retain such a collection instead of the 609 archive only when it is listed here: the manifest's
origin must equal the entry, and the collection's identity must name exactly these compiled cores, each with its JIT
interface record and its exported install function.

Kept apart from retained_components.py, which is a frozen input of the MeloNX Core producer.
"""
from __future__ import annotations

import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
ROUTE = '.github/workflows/libretro-cores.yml'
INSTALL_SYMBOL = '_rewindbox_libretro_jit_install'
COLLECTIONS = {
    14824217397: dict(run=45186888197, source='ee0654160122fb639ea50ce990d866d302d6d6d4',
                      name='LibretroCores-ee0654160122fb639ea50ce990d866d302d6d6d4', bytes=55658336,
                      sha256='c5fc92e5ce1db5f0bf947fd020d8ffe5404a5062fac392ecc7e692426025c1d8',
                      cores=('azahar',)),
    # Azahar 2127.0-rc5 (build date fixed by sourceDateEpoch), Beetle PSX and Beetle PSX HW with Lightrec, DeSmuME
    # with the AArch64 JIT of TASEmulators/desmume (native/desmume): docs/libretro-jit-collection-handoff.md.
    14839590544: dict(run=45213717171, source='6cd6a89bfdaded3e52400d4640fff4ac17f1c6d9',
                      name='LibretroCores-6cd6a89bfdaded3e52400d4640fff4ac17f1c6d9', bytes=56247458,
                      sha256='0b1d6bb6ce002ca39d15f8c0185cc513fa492bfcdd044e465b165fae7bf21125',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # DeSmuME with steps 1 to 4 of its JIT (native/desmume at 66e232e0): common layer, cached interpreter ("cached",
    # and the fallback without JIT), RewindBox JIT ("jit_exact"); Azahar and both Beetle PSX binaries are identical to
    # those of 14839590544.
    14850324552: dict(run=45237317896, source='66e232e00b980d5495c6d2d30233b13831596858',
                      name='LibretroCores-66e232e00b980d5495c6d2d30233b13831596858', bytes=56286779,
                      sha256='b5816595ae8d02c4c493404e1803b7a73661ce4eedd0f41c9c74d00b7a65af26',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX and Beetle PSX HW: a cheat that rewrites code Lightrec compiled takes effect (native/beetle-psx at
    # 416333ff); DeSmuME and Azahar are identical to those of 14850324552.
    14870941984: dict(run=45280386958, source='416333ff6b623c789307b6679ca98c90a8c4c373',
                      name='LibretroCores-416333ff6b623c789307b6679ca98c90a8c4c373', bytes=56287018,
                      sha256='8cc3950e6c87523fe865e95ac24380260f8a36fdf25b0b2db06ed21e5bba13c5',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # DeSmuME: the JIT's multi-register stores no longer write outside its block table (the freeze of the IPA 828),
    # faster rendering at high internal resolutions, desmume_num_cores "auto" by default (native/desmume at
    # ccd5f047); Azahar and both Beetle PSX binaries are identical to those of 14870941984.
    14872740403: dict(run=45284351707, source='ccd5f0476caa402823984be589185666d110e7a5',
                      name='LibretroCores-ccd5f0476caa402823984be589185666d110e7a5', bytes=56290109,
                      sha256='2255194bbbfc91c989aa9334bc73fe387dbb693a8d67c052cfa677baa8cee6bb',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # DeSmuME: 3D supersampling (desmume_rb_3d_supersampling), [rb-perf] timings, a 64 MiB JIT arena (native/desmume
    # at 67ce2d3b); Azahar and both Beetle PSX binaries are identical to those of 14872740403.
    14881770592: dict(run=45304481777, source='67ce2d3b2dc6c479dbebf7da73d1f48a64f5f61b',
                      name='LibretroCores-67ce2d3b2dc6c479dbebf7da73d1f48a64f5f61b', bytes=56295241,
                      sha256='9b5a949081f9138fc4d7a49b0b07d056da7f5932e18c2cb758c22c05d2027edc',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # DeSmuME: the 3D draws while the 2D engines compose (each line waits for its own 3D lines), NEON output
    # conversion, [rb-perf] engA/engB/end/over16/over33 (native/desmume at 6f969042); Azahar and both Beetle PSX
    # binaries are identical to those of 14881770592.
    14903781916: dict(run=45356697338, source='6f969042a533d53d41d7b79a5f98d8e4542ab63d',
                      name='LibretroCores-6f969042a533d53d41d7b79a5f98d8e4542ab63d', bytes=56300427,
                      sha256='2fe56a69d52118d54ac42379ab487bc4d3999d334ebf68e6197ebd2af7ed9d02',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # DeSmuME: a direct capture of the 3D waits for its own lines, the 2D engines' SSE2 paths through NEON, rasterizer
    # threads below the emulation thread, [rb-perf] r3d/bands/bwait/cap/cap3d/ecpu/rcpu/t3d (native/desmume at
    # f5857282); Azahar and both Beetle PSX binaries are identical to those of 14903781916.
    14913662229: dict(run=45379028317, source='f585728289d8c25d6ac995c878f5ebc9df214dee',
                      name='LibretroCores-f585728289d8c25d6ac995c878f5ebc9df214dee', bytes=56382495,
                      sha256='248bd2f73db6f68cc1c0b7eb3d9ad7ae0225a53e89d3d76b2355260efa9ac6bc',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar: one output image per libretro frame, which the frontend shows without any copy (native/azahar at
    # a92b2264); DeSmuME with its asynchronous 3D and both screens written into the host's memory (native/desmume
    # at 665acae2); both Beetle PSX binaries are identical to those of 14870941984.
    14939297496: dict(run=45425936501, source='e5378e84a7b68a56830e6aaed04883857c54bca5',
                      name='LibretroCores-e5378e84a7b68a56830e6aaed04883857c54bca5', bytes=56385054,
                      sha256='fb281c1c5f69d422cf07b86d1b37da2a890dca846e551a4d0d7f66a9809bcb1c',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar on a tiled GPU: whole-image clears become the load operation of the next render pass, the render area
    # is the targets' rectangle, single-target draws keep the open pass's other attachment, an "[rb-perf] azahar"
    # line every 600 frames (native/azahar at 85a5528e); DeSmuME and both Beetle PSX binaries are identical to those
    # of 14939297496.
    14952660121: dict(run=45455871885, source='85a5528ed969fd0e139c0494d3c72ab8acd624ec',
                      name='LibretroCores-85a5528ed969fd0e139c0494d3c72ab8acd624ec', bytes=56393618,
                      sha256='7f3b87949c2cf2a6b9a1e33222f9b91eb24b52d7ce7c78fac276340aa3a1e9c1',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # DeSmuME at 10x: 2D layers composed column by column for all the custom lines of a native line, partial sprite
    # lines in SIMD, the 3D layer in NEON, the rasterizer's texture getters inline and its per-scanline state read
    # once, desmume_rb_raster_cores, [rb-perf] l3d/lbg/lobj/engAd/engAn/runD/runN/rqos (native/desmume at 57b47ff2);
    # Azahar and both Beetle PSX binaries are identical to those of 14952660121.
    14954690166: dict(run=45459585271, source='57b47ff2394f101e848e4af9c3834ec615ba4d03',
                      name='LibretroCores-57b47ff2394f101e848e4af9c3834ec615ba4d03', bytes=56448900,
                      sha256='25062cc35c425e40a45fc9eee7ac0ce663dcf79f9420d221871ed37d7926394d',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar 2127.0-rc5, second 10x series at d2838526. The other 35
    # embedded libretro image fingerprints match the verified Build 848.
    15216436265: dict(run=46032835264, source='d2838526a76a4a9770e36e7558002d768dae0ae4',
                      name='LibretroCores-d2838526a76a4a9770e36e7558002d768dae0ae4', bytes=56456825,
                      sha256='2ba5b65e3432d4e31a93230bf01927af33ac21807739ec0a59fa866550ab218f',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar and DeSmuME updates through 70aa28815; remaining payloads match build 850.
    15309046692: dict(run=46257051616, source='70aa28815578d5f3d6c6b5220f0a63214cbce701',
                      name='LibretroCores-70aa28815578d5f3d6c6b5220f0a63214cbce701', bytes=56487749,
                      sha256='a107d87a8ed53cf83afadfed40024072c69f60e8870ff66a6ab5a01431fd20f1',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar/DeSmuME series 5; every other libretro payload matches the verified IPA 854.
    15319318281: dict(run=46283873570, source='93baaef20ebdf25456f73f1e7fa7d17c687540d0',
                      name='LibretroCores-93baaef20ebdf25456f73f1e7fa7d17c687540d0', bytes=56493916,
                      sha256='203be63aae916f6dbf3fc4af458878590cf05a51603ace317fcd02173160aad6',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar/DeSmuME series 6 (native/azahar and native/desmume at 90431ef9); compared member by member with 15319318281,
    # only the two cores, identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ: every other payload matches IPA 855.
    15354269782: dict(run=46370113180, source='90431ef9fec1db9fd1733b331c54fce48e634cd1',
                      name='LibretroCores-90431ef9fec1db9fd1733b331c54fce48e634cd1', bytes=56507595,
                      sha256='dbb6006eb71c5521e951f86cd5971a8ed63f36caaf91204504e840b9210b1542',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # DeSmuME series 7 (native/desmume at 33d9e305: rasterizer four fragments at a time, renders decoupled from the
    # game); compared member by member with 15354269782, only the DeSmuME core, identity.json and
    # Libretro-Licenses/LIBRETRO_CORES.txt differ: Azahar and every other payload match IPA 861.
    15436971615: dict(run=46539115596, source='33d9e305b4f84cfd5208f58fc20c931d2f029032',
                      name='LibretroCores-33d9e305b4f84cfd5208f58fc20c931d2f029032', bytes=56533364,
                      sha256='5938e8ee2a53ffb071405e8f0764da1396c9815c996b86318d694dfd2cd4ff9a',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar series 7 (native/azahar at b886f49b: AutoResearch E01-E16, patch bc814b86); compared member by
    # member with 15436971615, only the Azahar core, identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ:
    # DeSmuME, both Beetle PSX binaries and every other payload match IPA 862.
    15448706457: dict(run=46565202865, source='b886f49ba71a9c527ee5ad5d9b36058f967d4480',
                      name='LibretroCores-b886f49ba71a9c527ee5ad5d9b36058f967d4480', bytes=56547257,
                      sha256='e3eaf51ed9a70d04ca60a8b3260f723231968e7c6bae3a1801fbae77b81836eb',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # DeSmuME series 8 (native/desmume at ea3835fc: span kernel specialised per case, a put-off render started as
    # soon as the last one ends, rasterizer cores by load) on the Azahar series 7 pins of 15448706457. Not compared
    # member by member: the session that built it could not download artifacts (no API token); the delivery
    # authenticates it by its digest and verify() below checks the compiled cores.
    15450099855: dict(run=46570394882, source='ea3835fc05add81f9e3c2ca257123daf7fba0c79',
                      name='LibretroCores-ea3835fc05add81f9e3c2ca257123daf7fba0c79', bytes=56560758,
                      sha256='f4a26f161c06ee7f278150764facd9d6f0f627e4f949cf29a85f451799dbfd2a',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar series 8 (native/azahar at 69ef1490: clear by draw, [rb-perf] line split, patch 6bf08dca); compared
    # member by member with 15450099855, only the Azahar core, identity.json and Libretro-Licenses/LIBRETRO_CORES.txt
    # differ: DeSmuME series 8, both Beetle PSX binaries and every other payload are byte for byte those of
    # 15450099855 (IPA 866).
    15486129901: dict(run=46642012542, source='69ef1490c0c713cc7b9110d9ed3bf8686512eb63',
                      name='LibretroCores-69ef1490c0c713cc7b9110d9ed3bf8686512eb63', bytes=56564777,
                      sha256='add8d44009ef69721e0328e17965d3f0ea29a49af626748ea40031862855cbfa',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar series 9 (native/azahar at 4507c066: AutoResearch multi-axis, patch 35a63678) + Beetle PSX HW 16x
    # (native/beetle-psx at 17fd4320, patch ea95d021); compared member by member with 15486129901, only
    # azahar_libretro, mednafen_psx_hw_libretro, mednafen_psx_libretro, identity.json and
    # Libretro-Licenses/LIBRETRO_CORES.txt differ: DeSmuME series 8 and the 241 other files are byte for byte
    # identical.
    15651215393: dict(run=46961077675, source='4507c066144ccb84b8d2f6a2839e5fdf1ef18365',
                      name='LibretroCores-4507c066144ccb84b8d2f6a2839e5fdf1ef18365', bytes=56600211,
                      sha256='679c55e07d6f4ed88faf81c1b2b47a782ad7a540c19e68200b8e6c4c1075695e',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar series 9 (native/azahar at 5986685c, patch 35a63678) + Beetle PSX HW 16x batch 2 (native/beetle-psx at
    # ad79b5cb, patch 2a8205aa); compared member by member with 15651215393, only mednafen_psx_hw_libretro,
    # mednafen_psx_libretro, identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ (azahar_libretro,
    # desmume_libretro and the 241 other files are byte for byte identical). Compared with 15486129901 (IPA 869),
    # only azahar_libretro, mednafen_psx_hw_libretro, mednafen_psx_libretro, identity.json and LIBRETRO_CORES.txt
    # differ.
    15657945204: dict(run=46971727927, source='ad79b5cbb2c7a63fea40da6b2718de637821f1f6',
                      name='LibretroCores-ad79b5cbb2c7a63fea40da6b2718de637821f1f6', bytes=56602030,
                      sha256='a7ee9ed8637108ef6a9ba87f95804636d14bcdcbcb1de6fc7274ff233bbc3092',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar series 10 (native/azahar at 265b56de: 10x & no-JIT AutoResearch, patch 8447cf22); compared member by
    # member with 15657945204 (IPA 874), only azahar_libretro, identity.json and Libretro-Licenses/LIBRETRO_CORES.txt
    # differ: DeSmuME series 8, both Beetle PSX 16x binaries and all 241 other files are byte for byte identical.
    15702381657: dict(run=47069427165, source='265b56dea1dfd29e908c97916a28d4d8775b330e',
                      name='LibretroCores-265b56dea1dfd29e908c97916a28d4d8775b330e', bytes=56610652,
                      sha256='4b363897f7e818c560aa53b6f762c63a6de6b74795bebfd799073854802ca602',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW & SW 16x batch 3 (native/beetle-psx at db91ffb5: 14 AutoResearch multi-axis iterations, patch
    # d794b2b6) on Azahar series 10 + DeSmuME series 8; compared member by member with 15702381657, only
    # mednafen_psx_hw_libretro, mednafen_psx_libretro, identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ:
    # azahar_libretro, desmume_libretro and all 241 other files are byte for byte identical.
    15715717488: dict(run=47097861749, source='db91ffb512bc4213418b2327f8ecf4e13d7a4bb1',
                      name='LibretroCores-db91ffb512bc4213418b2327f8ecf4e13d7a4bb1', bytes=56571865,
                      sha256='380c8a6f1bad200bf39fc1c262e3fd03e39c34e74c0b3b71082627feda1c1eae',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar series 11 (native/azahar at d87380f9: MK7 8x/10x AutoResearch 53 experiments + 13 post-audit hardening
    # fixes, patch 4012ef9a) on Beetle PSX 16x batch 3 + DeSmuME series 8; compared member by member with 15715717488,
    # only azahar_libretro, identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ: desmume_libretro,
    # mednafen_psx_hw_libretro, mednafen_psx_libretro and all 241 other files (244 total) are byte for byte identical.
    15914520728: dict(run=47475855477, source='d87380f90b5873abcc5ed9c6f6a749068e16de08',
                      name='LibretroCores-d87380f90b5873abcc5ed9c6f6a749068e16de08', bytes=56582490,
                      sha256='f37bc403be4da09778b1babf6f2f0c14109eefb66719171a8bdb37736b7a33f0',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar series 12 (native/azahar at 9e9402f1: MK7 10x Karpathy AutoResearch 13 experiments + 16 post-audit
    # hardening fixes, patch 55867b89) on Beetle PSX 16x batch 3 + DeSmuME series 8; compared member by member with
    # 15914520728, only azahar_libretro, identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ:
    # desmume_libretro, mednafen_psx_hw_libretro, mednafen_psx_libretro and all 241 other files (244 total) are byte
    # for byte identical.
    15981271010: dict(run=47632468820, source='9e9402f16c0965966eafd93db26c404594207cb7',
                      name='LibretroCores-9e9402f16c0965966eafd93db26c404594207cb7', bytes=56592745,
                      sha256='5657b0d9b9ba042258dbfe5f2c6e48ef89889b4a2fdebdd07452f2a11d031b2f',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar series 13 (native/azahar at c5637b6b: MK7 RightEyeDisabler triple-buffer/+0x2000 + async pre-staged
    # D24S8 readbacks + 26 post-audit fixes + pattern1_left_depth_buf isolation, patch faf40f38) on Beetle PSX 16x
    # batch 3 + DeSmuME series 8; compared member by member with 15981271010, only azahar_libretro, identity.json and
    # Libretro-Licenses/LIBRETRO_CORES.txt differ: desmume_libretro, mednafen_psx_hw_libretro, mednafen_psx_libretro
    # and all 241 other files (244 total) are byte for byte identical.
    15989236533: dict(run=47651631441, source='c5637b6bbb8cfd7c8fb97bb72b73e3f67e9e4e6d',
                      name='LibretroCores-c5637b6bbb8cfd7c8fb97bb72b73e3f67e9e4e6d', bytes=56607282,
                      sha256='f6a1dd129d0d8e2ea8fd0ead9284b9e30c4baf075fa785ba9d2845a884449222',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar direct optimization batch (native/azahar at c5b8f032 / source 969c5fce: fragment shader FP16
    # RelaxedPrecision + final_rgb_stage/final_alpha_stage Byteround fix, no-op blend TBDR HSR canonicalization,
    # PassCover split uniform_rgb/uniform_alpha + opaque texture/lighting alpha, D24S8 scissor overlap check,
    # OptimizedHash GS dedup + FSConfig dead-stage canonicalization, patch 74da7a9b) on Beetle PSX 16x batch 3 +
    # DeSmuME series 8; compared member by member with 15989236533, only azahar_libretro, identity.json and
    # Libretro-Licenses/LIBRETRO_CORES.txt differ: desmume_libretro, mednafen_psx_hw_libretro,
    # mednafen_psx_libretro and all 241 other files (244 total) are byte for byte identical.
    16007690003: dict(run=47694491350, source='c5b8f0323b859e4f6570b685a6c7486240072a91',
                      name='LibretroCores-c5b8f0323b859e4f6570b685a6c7486240072a91', bytes=56613467,
                      sha256='71dc4e0c4c0c6d5583dee96ea0f1155d97cb64171cd8fddd046a3247ea028b34',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar series 14 (native/azahar at ff624aa8, patch 8c0e5299): major passes submitted as soon as they end on
    # MoltenVK, pass_flushes and per-pass-shape diagnostics; compared member by member with 16007690003, only
    # azahar_libretro (72135dd2...), identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ: desmume_libretro,
    # mednafen_psx_hw_libretro, mednafen_psx_libretro and all 241 other files (244 total) are byte for byte identical.
    16043394641: dict(run=47781405168, source='ff624aa81e87e475f70b29b6194c3d3e5dcdbc23',
                      name='LibretroCores-ff624aa81e87e475f70b29b6194c3d3e5dcdbc23', bytes=56613918,
                      sha256='d205f8aa63f6adc7cfe72d418a0cd9d836dac85f9a0f963ac324a08be14fc783',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar series 14b (native/azahar at d9788308, patch b67d35f0): series 14 plus diagnostics only (gpu_split_ms GPU
    # time per submission of the frame, [rb-perf] azahar seq trace of pass cuts), no rendering change; compared member
    # by member with 16043394641 and 16007690003, only azahar_libretro (804551f8...), identity.json and
    # Libretro-Licenses/LIBRETRO_CORES.txt differ: desmume_libretro, mednafen_psx_hw_libretro, mednafen_psx_libretro
    # and all 241 other files (244 total) are byte for byte identical.
    16043668915: dict(run=47784139979, source='d9788308e7cc531c7c193f540c6edde0709119d0',
                      name='LibretroCores-d9788308e7cc531c7c193f540c6edde0709119d0', bytes=56615305,
                      sha256='c3de3569d253a9ed77fd777d2bc1c41a4518563691539745f0c508b24e03e384',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar series 16 (native/azahar at 49eb2403, patch 1d529367): a game render pass still open at the end of the
    # frame stays open, the screens are recorded apart and submitted before it; compared member by member with
    # 16043668915, only azahar_libretro (c382ccdd...), identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ:
    # desmume_libretro, mednafen_psx_hw_libretro, mednafen_psx_libretro and all 241 other files (244 total) are byte
    # for byte identical.
    16059136769: dict(run=47816913358, source='49eb2403c91d077294fa00bce9ca046816fec8bf',
                      name='LibretroCores-49eb2403c91d077294fa00bce9ca046816fec8bf', bytes=56624121,
                      sha256='6dbe1fb1ae0eb16c9c6f82ba8932a4d31e6d514b816b958232f88fdc3e4746aa',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar series 16 lot 2 (native/azahar at bec07939, patch c26cb543): TEV products keep Azahar's clamp instead
    # of NoContraction, so Metal gets no optnone spvFMul call; compared member by member with 16059136769, only
    # azahar_libretro (d2487840...), identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ: desmume_libretro,
    # mednafen_psx_hw_libretro, mednafen_psx_libretro and all 241 other files (244 total) are byte for byte identical.
    16060366894: dict(run=47820026579, source='bec079394bb5c94afc662061d5d07831505990c5',
                      name='LibretroCores-bec079394bb5c94afc662061d5d07831505990c5', bytes=56623908,
                      sha256='8c1dbcb0d355ea830297f0c699295a4cba10bbf1cc2ef969437354590b62fbe1',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar series 16 lot 3 (native/azahar at 3f2b7dc5, patch 2f6b5383): on MoltenVK, pipelines are created without
    # the driver VkPipelineCache and without VK_EXT_pipeline_creation_cache_control; compared member by member with
    # 16060366894, only azahar_libretro (77001a30...), identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ:
    # desmume_libretro, mednafen_psx_hw_libretro, mednafen_psx_libretro and all 241 other files (244 total) are byte
    # for byte identical.
    16061193924: dict(run=47824402378, source='3f2b7dc592a7b4aee0dba2e8ff40e9a2b16eaf01',
                      name='LibretroCores-3f2b7dc592a7b4aee0dba2e8ff40e9a2b16eaf01', bytes=56624122,
                      sha256='a384b545ed938575f3513618fd106ffcf167fba0473601767649b0c6226013df',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW lot 1 (native/beetle-psx at cb0a34d3, patch 481e75dc): an unchanged scanout the frontend was last
    # handed is reported as a duplicate frame instead of being drawn again; compared member by member with
    # 16061193924, only mednafen_psx_hw_libretro (2fd5166d...), identity.json and Libretro-Licenses/LIBRETRO_CORES.txt
    # differ: azahar_libretro, desmume_libretro, mednafen_psx_libretro and all 241 other files (244 total) are byte
    # for byte identical.
    16064158060: dict(run=47828616383, source='cb0a34d3d449969d365796bbe0eb291c7c2c9ee9',
                      name='LibretroCores-cb0a34d3d449969d365796bbe0eb291c7c2c9ee9', bytes=56624632,
                      sha256='098eb0977f178ed894806de6762f96662e19b729026b9925e04779b3ef702a28',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW lot 2 (native/beetle-psx at d2073412, patch 20b70db2): strip NoContraction from the 12 primitive
    # fragment SPIR-V shaders (no optnone spvFMul/spvFAdd on MoltenVK), unlock origin-anchored shifted RedirectSlot for
    # all cleared 3D/PGXP passes + non-cleared continuation passes + compact transient depth sizing, enable Apple TBDR
    # optimize_all_graphics_barrier, canonicalize ignored graphics pipeline state before hashing and cache hot getenv;
    # compared member by member with 16064158060, only mednafen_psx_hw_libretro (340964db...), identity.json and
    # Libretro-Licenses/LIBRETRO_CORES.txt differ: azahar_libretro, desmume_libretro, mednafen_psx_libretro and all 241
    # other files (244 total) are byte for byte identical.
    16068685129: dict(run=47835021345, source='d2073412bb7258acf6967b6e3cf1a36e9f13d9d1',
                      name='LibretroCores-d2073412bb7258acf6967b6e3cf1a36e9f13d9d1', bytes=56625022,
                      sha256='e97d7b6c2e101cf24ab33db2bf42bfa53457c35281a31bb6056b7907d0dbf74b',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar series 16 lot 4 (native/azahar at 955dee1c, patch d17fa34a): a Z-buffered PICA depth map other than the
    # identity is applied by the vertex shader (depth clamp, a third clip distance) instead of a FragDepth write, and
    # the device the core creates enables depthClamp; compared member by member with 16068685129, only
    # azahar_libretro (8211469f...), identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ: desmume_libretro,
    # mednafen_psx_hw_libretro, mednafen_psx_libretro and all 241 other files (244 total) are byte for byte identical.
    16068573440: dict(run=47835761785, source='955dee1cf2ea3952ad713fcda3cb05aa74fc51c8',
                      name='LibretroCores-955dee1cf2ea3952ad713fcda3cb05aa74fc51c8', bytes=56624732,
                      sha256='b9b1b9913900ce4a123ad2cc8e6a5cf589e507b02584b7f50fb384f1774bed83',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW lot 3 (native/beetle-psx at a8fcdff5, patch 3d0d990d): incremental per-8x8-block adaptive smoothing
    # mipmaps & bias updates with origin-anchored fb_extent + explicit full-VRAM viewport, early-out ensure_scaled_mips
    # and tighter scanout invalidation/materialization, 512 KiB VBO BufferPool blocks, persistent 4-slot CPU->VRAM
    # upload texel buffer ring, and analog intermediate + 4-slot analog_out_ring image reuse; compared member by member
    # with 16068573440, only mednafen_psx_hw_libretro (ecea4d13...), identity.json and
    # Libretro-Licenses/LIBRETRO_CORES.txt differ: azahar_libretro (8211469f..., series 16 lot 4), desmume_libretro,
    # mednafen_psx_libretro and all 241 other files (244 total) are byte for byte identical.
    16070657760: dict(run=47840147251, source='a8fcdff5d8bcf5fc24cd4b081d66ac74630ea853',
                      name='LibretroCores-a8fcdff5d8bcf5fc24cd4b081d66ac74630ea853', bytes=56628034,
                      sha256='c82b9590759294784e39b66183cdba0da408eb1d9d28d59efe1ed6e36059237b',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW & SW lot 4 (native/beetle-psx at 2f62777d, patch 29e1d71a): 3-way specialized CPU_RunReal
    # (NoPGXP / MemPGXP / PGXP) with cached MainRAM/ScratchRAM pointers & overclock bias, SDR gating of GTE
    # PGXP_pushRGBf/SetFogContext and gpu_polygon.c vertex cf/fog/PGXP_GetColor, TransformXY PGXP/widescreen hoisting
    # + ColorFIFO/fog invalidation on PGXP off->on, and Lightrec rec_load_ram_inline for untagged & !mirrors_mapped
    # IO_DIRECT loads + width-aware RAM bounds; compared member by member with 16070657760, only
    # mednafen_psx_hw_libretro (252f8db3...), mednafen_psx_libretro (d1f7d15e...), identity.json and
    # Libretro-Licenses/LIBRETRO_CORES.txt differ: azahar_libretro (8211469f..., series 16 lot 4), desmume_libretro
    # and all 241 other files (243 total) are byte for byte identical.
    16072596307: dict(run=47845541141, source='2f62777d0f00164b751f71e087d0bb6a0e117c57',
                      name='LibretroCores-2f62777d0f00164b751f71e087d0bb6a0e117c57', bytes=56659333,
                      sha256='af02b898e7724880d83430d8a9a2959fe2582c48967fd1a1b4f1421c87011404',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar direct optimization lot 1 (native/azahar at 646b5572, patch 6bd32bed): true SPIR-V Float16
    # (VK_KHR_shader_float16_int8 -> Metal half) for TEV/color/Byteround/fog/lighting-color arithmetic,
    # fragment VkShaderModule dedup (wrap/custom_depth_map/logic_op/tex0/lighting.config) + WriteDepth
    # !replaces_depth fast-path, full BlendingState/color_write_mask canonicalization, and VS input-mask
    # pruning of unused array/fixed vertex attributes & loaders; compared member by member with 16072596307,
    # only azahar_libretro (f53c4642...), identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ:
    # desmume_libretro, mednafen_psx_hw_libretro, mednafen_psx_libretro and all 241 other files (244 total)
    # are byte for byte identical.
    16106859493: dict(run=47926272727, source='646b557248a47a7d6fe21077633809fc81db332d',
                      name='LibretroCores-646b557248a47a7d6fe21077633809fc81db332d', bytes=56665675,
                      sha256='76585367f77085c4f84d3dbadea45e9fe7603c19d29d297907070dbc97a8822c',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW & SW lot 5 (native/beetle-psx at ffa19841, patch 6cb3974a): full-coverage opaque rect/strip &
    # right-triangle-pair tracking (LOAD_OP_DONT_CARE + RedirectSlot without GP0(02h)), RedirectSlot enabled for
    # origin (0,0) Buffer A as well as Buffer B (no STORAGE_BIT -> Apple GPU LCC) with direct origin scaled_src reads,
    # display-tier bucketing for RedirectSlot + transient depth (eliminates 232/236/240 churn), covered scaled_resolves
    # pruning, pass_clear_z triangle skipping in renderer_dispatch, pure 1024x512 FillRect fast-path to unscaled 2 MiB
    # framebuffer, adaptive-smoothing double-buffer LOAD_OP_DONT_CARE, disjoint screen-space feedback draw batching
    # (up to 32 tris), and iOS HAVE_MACH_VM high-VA fallback lightrec_try_map_anywhere_mach; compared member by member
    # with 16106859493, only mednafen_psx_hw_libretro (56fc7d9e...), mednafen_psx_libretro (12eaab99...),
    # identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ: azahar_libretro (f53c4642..., direct lot 1),
    # desmume_libretro (d466d7e5...) and all 241 other files (243 total) are byte for byte identical.
    16109812632: dict(run=47929096061, source='ffa19841c169e86b4b4013651f6145a4c4e62496',
                      name='LibretroCores-ffa19841c169e86b4b4013651f6145a4c4e62496', bytes=56667727,
                      sha256='2bd8e9e446cd532fc0b991c45a5a1757a7a35aadf325a88e4c2dfaf4a3a3ba1a',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar direct optimization lot 2 (native/azahar at 3019e1ab, patch 2e92c98e): full-level Fill validation in
    # RasterizerCache::ValidateSurface (restores DeferClear + stencil_virtual over partial ClearTextureWithRenderpass),
    # proactive depth attachment (cz_target_history) eliminating C- -> CZ pass splits, general convex-quad viewport
    # coverage test + SanitizeVertex alignment, FS/VS ALU & interface reductions (unnormalized quaternion s=2/dot(q,q),
    # CPU pre-normalized directional lights, per-light dot/LUT caching, OpSelect clamp_highlights, post-fog Byteround
    # skip under LogicOp::Copy, lazy SPIR-V inputs/descriptors/capabilities, unlit normquat/view omission -28 B/vtx),
    # compare-before-dirty UBOs, lod_free TexLodScale skip, SamplerParams canonicalization, and VS spirv_id / native
    # attachment format PSO dedup; compared member by member with 16109812632, only azahar_libretro (73bb7e3e...),
    # identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ: desmume_libretro (d466d7e5...),
    # mednafen_psx_hw_libretro (56fc7d9e...), mednafen_psx_libretro (12eaab99...) and all 241 other files (244 total)
    # are byte for byte identical.
    16112746630: dict(run=47933891720, source='3019e1ab7d7d09258e6d98242afb5a3134884fcb',
                      name='LibretroCores-3019e1ab7d7d09258e6d98242afb5a3134884fcb', bytes=56673353,
                      sha256='0cbe341c133e26b7fe7f675cc2d4c6051ab3a78279ed88d602863a33f6b71cb7',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW lot 6 (native/beetle-psx at 0e7d47ae, patch a9c32bb9): SPIR-V specialization constants (SpecId 11
    # HD_TEXTURES on 8 textured* shaders, SpecId 12 NATIVE_COLOR on 12 primitive/feedback shaders, SpecId 13
    # FB_FEEDBACK on 4 textured shaders, SpecId 11 SRC_PRIMARIES_IDENTITY on 6 SDR scanout/resolve shaders -> Metal
    # DCE of hdtextures.h, native-color quantize/dither, fb-feedback and Rec.709 pow() conversion), arbitrary-size
    # mipmap.energy.blur (registers.inv_resolution) unlocking compact LCC RedirectSlot adaptive smoothing + lazy
    # scaled_framebuffer, exact pipeline stages in renderer_hazard/flush_render_pass/finish_reuseable_scanout,
    # guarded FRAGMENT->COMPUTE flush barrier (cmd_had_fragment_read), lazy blit/resolve/copy/quad programs, lazy
    # rhi_tt IO worker pool, word-wise vram_prov bitmask with fast-exit flag, and pass-level HD default uniform
    # dedup; compared member by member with 16112746630, only mednafen_psx_hw_libretro (7def4e3c...), identity.json
    # and Libretro-Licenses/LIBRETRO_CORES.txt differ: azahar_libretro (73bb7e3e..., direct lot 2), desmume_libretro
    # (d466d7e5...), mednafen_psx_libretro (12eaab99...) and all 241 other files (244 total) are byte for byte identical.
    16113407357: dict(run=47939044593, source='0e7d47ae0b3da6b8a75bea9364fbe67b8c0656e7',
                      name='LibretroCores-0e7d47ae0b3da6b8a75bea9364fbe67b8c0656e7', bytes=56681121,
                      sha256='57bc421b7577ae3fc8e13fefbcd949353327f314ba39b6a7b2eddbdfb9d2f499',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar direct optimization lot 3 (native/azahar at 84bd81997, patch 4543f68e): Pattern 1 right-eye CmdList
    # skipping via SkipDrawsOnly (replays all PICA regs/shader/swizzle/uniform/LUT/IRQ state while skipping all
    # DrawArrays/DrawImmediate; scanner keeps scanning past shader uploads and non-autostop IRQs, supports flipped
    # viewports |vp_height| in [192,256], O(1) bulk-skip, unconditional left_transfer_src update), SPIR-V FS
    # early_alpha_test unlocked on PreviousBuffer.rgb (!any_writes_live_buf_alpha) + dead UBO[26]/combiner-buffer
    # channel pruning, Apple LP64 absolute_offset_page_table across Dynarmic ARM64 (UXTW), MemorySystem and
    # FastInterp (zero extra RAM), and Vulkan fs_data.scissor_* Exclude-only guard + 4-binding CompactDrawParams;
    # compared member by member with 16113407357, only azahar_libretro (d7a27881...), identity.json and
    # Libretro-Licenses/LIBRETRO_CORES.txt differ: desmume_libretro (d466d7e5...), mednafen_psx_hw_libretro
    # (7def4e3c..., Beetle PSX lot 6), mednafen_psx_libretro (12eaab99...) and all 241 other files (244 total) are
    # byte for byte identical.
    16116089051: dict(run=47944900278, source='84bd81997e88e733047be069272355379193793b',
                      name='LibretroCores-84bd81997e88e733047be069272355379193793b', bytes=56681873,
                      sha256='a3ea69223966d83e2181419b9a12d78f17b268df65b94b05f59d9926a1e69816',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW & SW lot 7 (native/beetle-psx at 8eeb83509, patch a19aaead): ios-arm64 -fno-math-errno,
    # GTE unrolled MultiplyMatrixByVector/_PT + direct switch(code) dispatch, DMA Ch2 linked-list register-resident
    # burst fast-path, GPU INCMD_FBWRITE 2-pixel unscaled fast-path + Commands[...].len guard, SPU hoisted loop
    # invariants & combined voice masks, CPU interpreter branchless KSEG0/KSEG1 + local gpr/icache/absorb caches +
    # single-shift opf decode + O(1) MFHI/MFLO + OP_LW/SW likely branches + lightrec_store_clear_word alignment,
    # Lightrec iOS 2-worker cap + early CBZ code_walk_map + KSEG0/KSEG1-first inline load/store + regcache snapshot
    # around cold rec_io + main 2 MiB RAM fast-path in lightrec_get_map, PGXP live-valid bitmap (MemBitClear skip
    # of 14.4 MB UserMem for non-PGXP words) + PGXP_VERTEX_CACHE gate, and Vulkan scissor/push-constant dedup +
    # lot 6 const-qualifier cleanup; compared member by member with 16116089051, only mednafen_psx_hw_libretro
    # (bd124811...), mednafen_psx_libretro (8c583d50...), identity.json and Libretro-Licenses/LIBRETRO_CORES.txt
    # differ: azahar_libretro (d7a27881..., direct lot 3), desmume_libretro (d466d7e5...) and all 241 other files
    # (243 total) are byte for byte identical.
    16134160894: dict(run=47982284087, source='8eeb835091544144673e6441eb592ce8d00719e7',
                      name='LibretroCores-8eeb835091544144673e6441eb592ce8d00719e7', bytes=56698677,
                      sha256='1006f1af756ca1f6b6d8929b0062691a5a12a8066ad89253916934bdc1620de9',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW & SW lot 8 (native/beetle-psx at 537ecb180, patch 2850d0f1): PGXP clean-zero invariant +
    # PGXP_GetMemValidBitmap export, Lightrec+PGXP inline RAM load/store fast-paths (untagged when pgxp_mem_bitmap != NULL)
    # and inline PGXP_CPU_ADDU_Identity fast-skip (no spill, delay-slot safe), Vulkan 1:1 SDR scaled scanout via
    # hardware vkCmdCopyImage (with one-time black-border tracking and VK_COMPONENT_SWIZZLE_ONE), PAL/letterbox partial
    # RedirectSlot scanout (fbatlas_is_all_unscaled) avoiding 121 MiB RedirectSlot materialization and 512 MiB
    # scaled_framebuffer allocation, block-aligned fbatlas_clear_rect sync skip in fbatlas_extend_render_pass,
    # StockSampler_NearestClamp for adaptive smoothing mipmaps (4x fewer taps), and incremental dirty-rect mipmaps inside
    # RedirectSlot; compared member by member with 16134160894, only mednafen_psx_hw_libretro (6207279f...),
    # mednafen_psx_libretro (f103d2f8...), identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ: azahar_libretro
    # (d7a27881..., direct lot 3), desmume_libretro (d466d7e5...) and all 241 other files (243 total) are byte for byte
    # identical.
    16136656722: dict(run=47988454816, source='537ecb18046401d75440718f3ef215a553464945',
                      name='LibretroCores-537ecb18046401d75440718f3ef215a553464945', bytes=56703312,
                      sha256='94f04ae36ad93fbaa75e770c338de4718d297d254562a72f6bd39cf50d887c34',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar direct optimization lot 4 (native/azahar at ce1a32aff, patch 68675ce6): unconditional
    # LearnD24S8Readback(addr, true) on d24s8_prestaged_same (covers split=0 sun readbacks) + cold split_pass
    # forwarding, clipped DetachAndCopyForPartialWrite to predicted rect with StaleTail preservation,
    # citra_async_shader_compilation option (default on iOS) with expanded sync guard + zero-frame-delay TryBuild +
    # canonical VS fixed-attrib order + StaticPipelineInfo/FSConfig dead-field dedup, early_alpha_test unlocked for
    # multi-textured shaders via pre-kill explicit Tex2D LOD + Shadow2D/non-mip ProcTex + nearbyint constant-alpha fix,
    # opaque present_pipelines_opaque fast-path, and PassCover::depth_clear for linear Z-buffer depth maps; compared
    # member by member with 16136656722, only azahar_libretro (ce437230...), identity.json and
    # Libretro-Licenses/LIBRETRO_CORES.txt differ: desmume_libretro (d466d7e5...), mednafen_psx_hw_libretro
    # (6207279f..., Beetle PSX lot 8), mednafen_psx_libretro (f103d2f8...) and all 241 other files (244 total) are
    # byte for byte identical.
    16137047031: dict(run=47988866732, source='ce1a32aff9c39322902c9c52e66ce6eae552c93b',
                      name='LibretroCores-ce1a32aff9c39322902c9c52e66ce6eae552c93b', bytes=56705176,
                      sha256='f6c51e86828af126ee0e41311ab1f918b22e915d71b795d04efc3d9a8af2efc0',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW & SW lot 9 (native/beetle-psx at 97ae7fc43, patch 011ba165): zero-spill register-cache-preserving
    # Lightrec inline RAM load/store (rec_load_ram_inline, rec_store_ram_inline, and mirrors_mapped
    # rec_load_direct_guarded_io: eliminates lightrec_storeback_regs + lightrec_regcache_reset around every untagged/
    # guarded RAM access, preserves all cached host registers, delay-slot safe, single-load offset_ram, direct
    # code_walk_map CBZ fast-exit falling through to c_wrapper on code overwrite), inline PGXP memory-only fast-path
    # in the non-JIT interpreter CPU_RunReal_MemPGXP/PGXP (hoisted pgxp_mem_bits + pgxp_cpu_regs guarding ADDU_Identity,
    # LB, LBU, LW, SB, SH, SW), and ARM64 NEON register-resident 8x8 MDEC IDCT (IDCT_1D_Pass1/Pass2 using vpaddq_s32 +
    # vectorized Mask9ClampS8); compared member by member with 16137047031, only mednafen_psx_hw_libretro (09441611...),
    # mednafen_psx_libretro (b7d70bfa...), identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ: azahar_libretro
    # (ce437230..., direct lot 4), desmume_libretro (d466d7e5...) and all 241 other files (243 total) are byte for byte
    # identical.
    16138440604: dict(run=47991324815, source='97ae7fc43c649628f8a8fa010f8f215ed2aff884',
                      name='LibretroCores-97ae7fc43c649628f8a8fa010f8f215ed2aff884', bytes=56704632,
                      sha256='b6b3923a5163b0ffe072756049a1abafa5c377228e8e8e31378677d6262dac0e',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar direct optimization lot 5 (native/azahar at 9d3bc81cc, patch 0adbba39): Dynarmic ARM64 deferred FPSR
    # spill/reset moved out of InlinePageTableEmit{Read,Write}Memory fast paths into cold C++ fallback stubs
    # (EmitSpillRaw/EmitResetRaw honoring emit_check_memory_abort), Release #ifndef NDEBUG around VerificationPass,
    # and find()-guarded RelinkForDescriptor; SPIR-V fragment shader OpFClamp(0, 1) for 0-cycle Apple GPU .sat
    # modifier (WriteLighting/can_vec4/AppendColorCombiner/AppendAlphaCombiner/AddThenMultiply), split-RGB final
    # Replace(PrimaryColor) Byteround skip, single-op OpBitwiseAnd(index, 255) in compute_lut_coord_signed,
    # early_alpha_test unlocked whenever late_tex_mask != 0 or ProcTex is used, and WriteFog fog_flip OpFma;
    # unified CanonicalizeBlendState across OptimizedHash and Build (RGB565 alpha masking, depth-only attachmentCount=0,
    # zero-mask and dead-channel normalization, no-op blend -> blendEnable=false TBDR HSR), pl_cache append moved inside
    # if (new_pipeline), ProcTex uniform/LUT regs added to DirtyRegs::CheckFragmentShader TexUnitsIgnore; and audio DSP
    # HLE zero-gain skips + branchless steady-state Source::MixInto + zero-front-insert AudioInterp::StepOverSamples
    # preserving std::deque save-state layout; compared member by member with 16138440604, only azahar_libretro
    # (115ae023...), identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ: desmume_libretro (d466d7e5...),
    # mednafen_psx_hw_libretro (09441611..., Beetle PSX lot 9), mednafen_psx_libretro (b7d70bfa...) and all 241 other
    # files (244 total) are byte for byte identical.
    16138793429: dict(run=47993333895, source='9d3bc81cc3e1ec51c4b50d12c3f769e88ec9d327',
                      name='LibretroCores-9d3bc81cc3e1ec51c4b50d12c3f769e88ec9d327', bytes=56704835,
                      sha256='f9f0ccff3e6e2312d77cd01c8c89b160cce874b2524d821614d26c79ab6138ff',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar direct optimization lot 6 (native/azahar at 0b7e52693, patch 850043c6) + Beetle PSX lot 10
    # (native/beetle-psx at 886ff59ff, patch 3a6a8f42): Azahar — multi-cmdlist Pattern 1 right-eye skip (up to 16
    # cmdlists), direct StaleTail merge in DetachAndCopyForPartialWrite, dead color-out FS strip (color_out_unused +
    # alpha_out_unused + cached null descriptors), async UI/quad pipeline compilation (num_vertices <= 6 removed
    # from wait_built, is_small_offscreen < 240x320), and immediate D24S8 needs_early_flush learning on first full
    # download; Beetle PSX — SpecId 14 ALPHA_TEST (eliminates OpKill for A18 Pro HW HSR + Early-Z) and SpecId 15
    # PALETTE_CACHE across 13 textured/feedback SPIR-V shaders with exact 1 MiB CPU vram_shadow + 512-entry
    # page-masked alpha-test cache and solid-first opaque sort, vkCmdCopyImage hardware fast-path for VRAM blits
    # and all-zero partial_slot borders, 4-tap bilinear tent adaptive-smoothing blur + partial_slot unlock,
    # Lightrec 32-bit relative code_lut (2.5 MiB) + inline direct RAM dispatch + RAM-first dispatcher check, and
    # non-JIT interpreter ra_mask/local_bdbt/fast DO_LDS; compared member by member with 16138793429, only
    # azahar_libretro (7003e0da...), mednafen_psx_hw_libretro (f541c7bd...), mednafen_psx_libretro (79592540...),
    # identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ: desmume_libretro (d466d7e5...) and all 241
    # other files (242 total) are byte for byte identical.
    16148344352: dict(run=48017307054, source='886ff59ffacce14ba4e702a25d8335765dbb5642',
                      name='LibretroCores-886ff59ffacce14ba4e702a25d8335765dbb5642', bytes=56740563,
                      sha256='8066c9a4ce6f8a8c922658f5a06c8b06d3dc718d0b0d155745b0156a05bb43f3',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar direct optimization lot 7 (native/azahar at 2a2c7813a, patch d16ca0e5): Dynarmic ARM64 prelude ASM
    # fast_dispatch_table probe + ReturnToDispatcherSlow + idle Xfastmem (X25) table base register on non-fastmem
    # hosts, live host NZCV preserved across InlinePageTableEmit{Read,Write}Memory (wrapped trampolines save/restore
    # NZCV) and EmitA32Cond host-flags elision of LDR cpsr_nzcv + MSR NZCV; SPIR-V fragment barycentric scalar
    # weight sign-flip ((-q)*b == q*(-b)) + FP32 lighting scalar factor fusion; GLSL VS narrow-mask/3-lane
    # sanitize_mul + exact DPH/DPHI .w bypass; stack-allocated RasterizerMarkRegionCached; Vulkan UBO skip for
    # tex_lod_bias (lazy GLSL fallback sync) and hardware custom border color; and bounded in-place looping PCM16
    # audio refresh; compared member by member with 16148344352, only azahar_libretro (d923728f...), identity.json
    # and Libretro-Licenses/LIBRETRO_CORES.txt differ: desmume_libretro (d466d7e5...), mednafen_psx_hw_libretro
    # (f541c7bd..., Beetle PSX lot 10), mednafen_psx_libretro (79592540...) and all 241 other files (244 total)
    # are byte for byte identical.
    16151386212: dict(run=48021910250, source='2a2c7813afcb379fd42e91ffdcbed11412b5149b',
                      name='LibretroCores-2a2c7813afcb379fd42e91ffdcbed11412b5149b', bytes=56744303,
                      sha256='f42c568cab73ed9f96adf44538f9961b45981445e22bf080f548b10047acff34',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW & SW lot 11 (native/beetle-psx at 074fffc1f, patch b7994224): eliminates the 480 MiB uncompressed
    # scaled_framebuffer(1024x480) + 480 MiB transient_depth fallback observed on IPA 900 (Crash Bandicoot PAL x16):
    # disjoint-scissor render-pass flush in fbatlas_write_fragment, deferred Domain_Scaled redirect materialization in
    # renderer_resolve, exact 64 KiB pixel-level opaque_cover_bits + 4-entry pending right-triangle ring + provably
    # all-zero 0x0000 border LOAD_OP_CLEAR {0,0,0,0} (pass_was_all_zero), arbitrary non-4-aligned shifted RedirectSlots
    # via 4-aligned origin_x/origin_y (bit-exact gl_FragCoord dither phase + hardware LoadAction), multi-slot scanout
    # (partial_border_slots) across both vkCmdCopyImage and quad paths without materializing both double-buffer slots,
    # generalized large (>640x512) 8x8-aligned pure_clear to 2 MiB R32_UINT framebuffer, tiered fallback depth sizing +
    # covered-border redirect_continue expansion, SpecId 14 ALPHA_TEST=0 unlocked for SEMI_TRANS and masked-opaque draws
    # without 0x0000 texels (A18 Pro Early-Z), and Lightrec regcache offset_ram retention + single-LDR load + self-evict
    # fixes in rec_load_direct/rec_store_direct; compared member by member with 16151386212, only
    # mednafen_psx_hw_libretro (6973f968...), mednafen_psx_libretro (43aff257...), identity.json and
    # Libretro-Licenses/LIBRETRO_CORES.txt differ: azahar_libretro (d923728f..., direct lot 7), desmume_libretro
    # (d466d7e5...) and all 241 other files (243 total) are byte for byte identical.
    16179922405: dict(run=48084663034, source='074fffc1f23c174b71023767132f96a993cb1380',
                      name='LibretroCores-074fffc1f23c174b71023767132f96a993cb1380', bytes=56748303,
                      sha256='727d8821c83e8308b1505b540e39132fc413d0c463afda1659994a618c82dd32',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar direct optimization lot 8 (native/azahar at 79611f31f, patch e4bc11a7): immediate-mode PICA draw
    # coalescing (batch up to 4096 vertices across set_value[0..2] writes, flushing on non-immediate reg write /
    # SCOPE_EXIT with savestate invariance), watertight multi-triangle fullscreen cover up to 64 tris (exact clip
    # canonicalization + directed edge cancellation + single CCW Jordan loop in ComputeDrawCover &
    # ComputeSoftwareDrawCover), TevFlatColor per-channel RGB [0,1] + Subtract short-circuits and ConstantColor/
    # ConstantAlpha noop_blend detection, hysteresis-learned mid-pass D24S8 probe flush in CopyTextures (preserving
    # source.stencil_virtual without MaterializeStencil + TryPreStageDepth + Flush head-start), SPIR-V FS OpFma
    # fusion across lighting/barycentric/quaternion + main()-scoped shared grad_max LOD cache + min_level>=max_level
    # LOD relaxation, and Vulkan/cache hotpaths (64-slot tex_cache, 16-slot direct sampler_cache, 16-slot
    # fs_shader_cache + 8-slot pipeline_mru in ShaderDiskCache, tight active-loader stream_buffer.Map in
    # SetupVertexArray, __restrict u8->u16 SetupIndexArray); compared member by member with 16179922405, only
    # azahar_libretro (59f896e2...), identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ:
    # mednafen_psx_hw_libretro (6973f968..., Beetle PSX lot 11), mednafen_psx_libretro (43aff257...),
    # desmume_libretro (d466d7e5...) and all 241 other files (244 total) are byte for byte identical.
    16181405589: dict(run=48085766399, source='79611f31fb3b2befe6453b872c66d6902e90d88e',
                      name='LibretroCores-79611f31fb3b2befe6453b872c66d6902e90d88e', bytes=56756183,
                      sha256='15d7629221a197a7f14259eb48b4c4fcf96835bc4575b58b47659409698f533f',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar direct optimization lot 9 (native/azahar at 4ea122b58, patch da45dc6c): Dynarmic ARM64 — skip
    # FPSR/FPCR serialization on pure sign-bit ops (FPAbs32/64, FPNeg32/64, FPVectorAbs32/64, FPVectorNeg32/64)
    # and exact EmitFromFixed (fbits==0), scalar AdvSIMD FPR-to-FPR SCVTF/UCVTF/FCVT*, expanded
    # PreservesTrackedCpsrFlags + conditional block entry / EmitA32Cond / IR::Term::If host NZCV preservation,
    # ConditionalSelect32/64/NZCV live NZCV reuse + FCSEL + WZR/XZR, direct WZR/XZR & cross-bank STR/LDR in
    # A32SetRegister / A32SetExtendedRegister32/64 / InlinePageTableEmit{Read,Write}Memory, stack std::array in
    # RegAlloc::AllocateRegister; PICA shader ARM64 JIT — caller-saved VSCRATCH2/ONE (Q5/Q6) shrinking
    # prologue/epilogue from 20 mem ops / 224 B to X30-only (2 mem ops / 32 B + [SP+16] return sentinel), direct
    # 1-2 store Compile_DestEnable across all 16 masks (0 RMW/store-forwarding hazards, scalar-lane0 DUP elision),
    # and 12 single-instruction NEON Compile_SwizzleSrc patterns; bulk 4-word f32 / 3-word f24 uniform unpack +
    # memcpy VS->GS sync; sequential std::deque iterator StepOverSamples2 + codec/source writes; and early
    # gpu_tick/free_cv.notify_all() before vkResetFences in MasterSemaphoreLibRetro::WaitThread; compared member
    # by member with 16181405589, only azahar_libretro (e3826c5b...), identity.json and
    # Libretro-Licenses/LIBRETRO_CORES.txt differ: mednafen_psx_hw_libretro (6973f968..., Beetle PSX lot 11),
    # mednafen_psx_libretro (43aff257...), desmume_libretro (d466d7e5...) and all 241 other files (244 total)
    # are byte for byte identical.
    16184192347: dict(run=48094358416, source='4ea122b584419af69a27c3cfb823ff21eb4ac4ca',
                      name='LibretroCores-4ea122b584419af69a27c3cfb823ff21eb4ac4ca', bytes=56770546,
                      sha256='c21a0c116089050390d3809ba43261750bdafb396d651357775a546bde0b0bd6',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW & SW lot 12 (native/beetle-psx at 81cecfe47, patch baa2cdc1): exact STP bit-15 classification
    # for textured semi-transparent primitives (vram_clut16_stp0/stp1 + VRAM_BLK_HAS_STP0/1_WORD + 3-bit
    # VramAlphaCacheEntry.needs_alpha active even with texture_window, O(1) single-class early exit: skips
    # semi_transparent_opaque pass when !has_stp0, promotes directly to opaque_textured unlocking A18 Pro HSR+Early-Z
    # + opaque_cover_bits when !has_stp1 && !mask_test && nearest), RedirectSlot CPU-upload discard without
    # materializing scaled_framebuffer (fixes 300-512 MiB permanent leak on video/VRAM uploads), REDIRECT_SLOTS
    # raised 2->4 with compact 64x64/128x128 bucket tiers; Lightrec JIT cold-path code_lut clear in
    # rec_store_invalidate_blocks_check (backed by lightrec_mark_block_pages in lightrec_precompile_block) and
    # 2-instruction/1-branch KUSEG/KSEG0 check in rec_store_ram_inline; non-JIT interpreter 1-test KUSEG/KSEG0 RAM
    # fast-path across all 6 ReadMemory/WriteMemory helpers + register-cached CP0.SR.IsC (local_sr_isc); compared
    # member by member with 16184192347, only mednafen_psx_hw_libretro (2f4d48d4...), mednafen_psx_libretro
    # (6d18fbc9...), identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ: azahar_libretro (e3826c5b...,
    # direct lot 9), desmume_libretro (d466d7e5...) and all 241 other files (243 total) are byte for byte identical.
    16194322947: dict(run=48118758126, source='81cecfe47e652092a145a34ec47d715edf1ea464',
                      name='LibretroCores-81cecfe47e652092a145a34ec47d715edf1ea464', bytes=56775122,
                      sha256='2da6e15884be2e63c8aa094df3f63afcc66ca681b71112123baeaf3d427c271d',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar direct optimization lot 10 (native/azahar at 1862ac218, patch f1f6296d): effective scissor trim/cover
    # (intersect draw_rect with ScissorMode::Include before ContinuesPass/PredictedRenderArea/BeginRendering/NoteDraw,
    # empty-scissor early exit) + Shrink TrimEntry hysteresis (16 consecutive smaller passes) + Apple TBDR / native
    # FoldedClearTrim (BeginRenderingWithClears trimmed with clear-backed StaleTail materialized lazily on 1-2 bands),
    # RightEyeDisabler mid-pair SetBufferSwap(0) deferral preserving left->right pairs, effective 8x8 mip-level clamp
    # in LodFreeUnits/LodSingleLevelUnits/GetSampler + CheckTexSize FS invalidation + minLod<=maxLod clamping, fused
    # bindIndexBuffer + bindVertexBuffers + drawIndexed Record, SPIR-V lighting without normalized_half_vector +
    # per-component PrimaryColor Byteround, and zero-alloc thread_local Y2R with factored 2x2/2x1 chroma; compared
    # member by member with 16194322947, only azahar_libretro (a470bce5...), identity.json and
    # Libretro-Licenses/LIBRETRO_CORES.txt differ: mednafen_psx_hw_libretro (2f4d48d4..., Beetle PSX lot 12),
    # mednafen_psx_libretro (6d18fbc9...), desmume_libretro (d466d7e5...) and all 241 other files (244 total) are
    # byte for byte identical.
    16197010625: dict(run=48120702869, source='1862ac218ba3d35c624596f8b194565718b79340',
                      name='LibretroCores-1862ac218ba3d35c624596f8b194565718b79340', bytes=56791631,
                      sha256='eff60c5b7d8f36a8626f49624d7b69c779ccad6aee169a25e1660266f76f6569',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW lot 13 (native/beetle-psx at dc152432d, patch 6adfddf2): SPIR-V fragment shader optimizations
    # across all 12 remaining hot scanout/mipmap/unscaled shaders — SpecId 12 (DITHER_SHIFT, aliased cleanly with
    # SpecConstIndex_NativeColor on distinct pipelines) compile-time fast path in scaled/unscaled dither quad and
    # mipmap dither resolve shaders (eliminates 4 DitherInfo UBO loads + 1 FMul across 33.5M pixels per 3D frame,
    # 100% FP32 bit-exact), SpecId 11 (SRC_PRIMARIES_IDENTITY) branch hoisted before registers.sdr_eotf/src_primaries
    # push-constant loads in all 6 SDR scanout/mipmap shaders, and direct integer SClamp(FToS(uv), vTexLimits.xy,
    # vTexLimits.zw) replacing 4x ConvertSToF + vec2 FClamp across all 26 paired clamp_coord+sample_vram_atlas sites
    # in all 4 unscaled textured shaders plus both unscaled feedback shaders (preserving unpaired jinc2/3point calls);
    # GLSL dither.h/vram.h kept in sync; compared member by member with 16197010625, only mednafen_psx_hw_libretro
    # (dc16c666...), identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ: mednafen_psx_libretro (6d18fbc9...,
    # Beetle PSX SW lot 12), azahar_libretro (a470bce5..., direct lot 10), desmume_libretro (d466d7e5...) and all 241
    # other files (244 total) are byte for byte identical.
    16199256831: dict(run=48127172298, source='dc152432db256fa8bb2f87a76b1082415410680a',
                      name='LibretroCores-dc152432db256fa8bb2f87a76b1082415410680a', bytes=56794195,
                      sha256='0fdbd5aeb4ff8018c527915ec3e428423014cf9981b139bb244f6306847cfdeb',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar direct optimization lot 11 (native/azahar at 2e02b364b, patch 2eec538a): devirtualized
    # Scheduler::CommandChunk (ExecFn direct pointer + trivially-destructible skip + recycled recorded_counts=0 fix +
    # 64 KiB chunks), PipelineCache::DrawCommand fusing BindPipeline+IB+VB+draw with StateFlags::VertexInput dedup,
    # intra-cmdlist 16-slot index/vertex upload caches (BeginCmdList/DownloadEpoch + conservative WouldWrap guard),
    # 4-region unsigned-subtract MemorySystem::GetPhysicalPointer + zero-refcount GetPhysicalSpan, cached
    # last_lod_bias_raw/native_rgb565_supported/TevFlatColor/cz_target_history, ShaderDiskCache 32-slot pipeline_mru
    # + 8-slot vs_shader_cache, AppendToPrologue hoisting for non-conflicting CopyTextures and non-RT/non-level0
    # ClearTexture, branchless MortonCopy, ResourcePool::CommitResource &gpu_tick capture fix, single-wait
    # StreamBuffer::WaitPendingOperations, lazy HasDebuggingToolAttached() guards for DebugScope/DebugName,
    # PICA 0xFFFFFFFF fast path + consteval guess_reg_dist_lut, lazy PerfStats::detailed_timing_enabled +
    # RunLoop::has_pending_signal, SwitchContext same-thread fast path + has_wakeup_timer + zero-alloc AddressArbiter
    # + HandleTable::GetRaw/GetCurrentProcessRaw + reusable SVC callbacks/HLERequestContext, ARM64 NEON bit-exact
    # Source::MixInto + Mixers stereo downmix + ADPCM full-frame split + 1:1 StepOverSamples2 + persistent
    # TimeStretcher buffers, Dynarmic ARM64 DSB/DMB(ISH), and SPIR-V SampleShadow interior fast path; compared member
    # by member with 16199256831, only azahar_libretro (5a04f3af...), identity.json and
    # Libretro-Licenses/LIBRETRO_CORES.txt differ: mednafen_psx_hw_libretro (dc16c666..., Beetle PSX lot 13),
    # mednafen_psx_libretro (6d18fbc9..., Beetle PSX SW lot 12), desmume_libretro (d466d7e5...) and all 241 other
    # files (244 total) are byte for byte identical.
    16203895915: dict(run=48136733610, source='2e02b364bfd0e0aa6747f417b48202ad9150c388',
                      name='LibretroCores-2e02b364bfd0e0aa6747f417b48202ad9150c388', bytes=56798670,
                      sha256='45c0e06e8055c70e13e624c9d9a0d1a5d97daf9365ffd2d16a1181808b8566f7',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW lot 14 (native/beetle-psx at 845cc4c2f, patch 59e18b06): physical telemetry from IPA 902
    # (16203895915, Live Debug c7233ff9 segment 7, Crash Bandicoot PAL x16) showed Bonus Round locked at 50.0 Hz
    # (fence_wait_ms 1.85 ms, Lightrec avg. IPI 9.84 -> 8.598) while Native Fortress hit 45.3-46.3 Hz
    # (fence_wait_ms 17-21 ms) correlating with +224/+240/+256 MiB scaled_framebuffer fallback and 128 MiB scanout
    # copy; fixes in rhi/rhi_lib_vulkan.c: conservative double-precision convex polygon opaque cover rasterizer
    # (renderer_rasterize_opaque_convex_poly), anti-merge Buffer A/B flush in fbatlas_write_fragment (vertical span
    # > 256), LCC-enabled scaled_framebuffer without VK_IMAGE_USAGE_STORAGE_BIT when msaa == 1 via validated 332-word
    # fragment resolve shader (resolve_to_scaled_frag_spv, lazy renderer_ensure_scaled_fb_storage on compute blits),
    # zero-copy RedirectSlot scanout ring borrowing with COW/detach guards + automatic backoff + 4-aligned shift
    # anchor, and dedicated allocation for ImageDomain_Transient (MTLStorageModeMemoryless) + heap->blocks recycle
    # fix; compared member by member with 16203895915, only mednafen_psx_hw_libretro (8ba022b9...), identity.json
    # and Libretro-Licenses/LIBRETRO_CORES.txt differ: azahar_libretro (5a04f3af..., direct lot 11),
    # mednafen_psx_libretro (6d18fbc9..., Beetle PSX SW lot 12), desmume_libretro (d466d7e5...) and all 241 other
    # files (244 total) are byte for byte identical.
    16220956236: dict(run=48165714130, source='845cc4c2f1a0d0008b86574121a6984a44207c6b',
                      name='LibretroCores-845cc4c2f1a0d0008b86574121a6984a44207c6b', bytes=56806769,
                      sha256='f36f13f599525c699d7aaf9ff790b8699693414eda7258750737ecd53601fddd',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar direct optimization lot 12 (native/azahar at ba7d460dc, patch 220f7590): driven by IPA 902
    # (16203895915, Live Debug 1ec0d049 segment 7, Mario Kart 7 EUR x10, 34/43 windows at 59.4-60.1 FPS and
    # 20/21 non-sun-probe race windows locked at 60.0 FPS; residual drops on 4 sun-probe windows at 55.8-58.1 FPS
    # and 3 menu windows at 54.0-58.0 FPS); fixes double scheduler.Flush() on mid-pass D24S8 pre-staging
    # (EndRendering(bool allow_flush) + DeferredDepthCopy::mark_midpass_flushed + same_split_streak reset on
    # non-split downloads), fuses copyImage -> BlitHelper::DepthToBuffer layout barrier (eTransferDstOptimal ->
    # eDepthStencilReadOnlyOptimal via AcquirePreStageSlot/RecordPreStageDepth), unlocks SPIR-V early_alpha_test
    # for constant lit PrimaryFragmentColor.a/SecondaryFragmentColor.a and RGB stages reading Previous.a
    # (early_stage_alpha[6]), splits uses_{primary,secondary}_fragment_{rgb,alpha} lighting dead-code elimination,
    # folds exact 0.0/1.0 operands in ComputeStageAlpha, converts alpha directly via OpConvertFToS (OpRound on
    # FP16), and simplifies scalar 1.0-x / primary_color_raw reuse / scalar Dot3 clamp; compared member by member
    # with 16220956236, only azahar_libretro (2baa29e5...), identity.json and Libretro-Licenses/LIBRETRO_CORES.txt
    # differ: mednafen_psx_hw_libretro (8ba022b9..., Beetle PSX HW lot 14), mednafen_psx_libretro (6d18fbc9...,
    # Beetle PSX SW lot 12), desmume_libretro (d466d7e5...) and all 241 other files (244 total) are byte for byte
    # identical.
    16221889225: dict(run=48168235225, source='ba7d460dcbe9f2c1c463e133b33d7ab13aa0d3a7',
                      name='LibretroCores-ba7d460dcbe9f2c1c463e133b33d7ab13aa0d3a7', bytes=56808277,
                      sha256='8f093d473bf2716cf72672513cc8dcb39fb11e7325ab0c9407d4d3d94e4635ab',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW lot 15 (native/beetle-psx at 0b6de294e, patch 0d353256): universal PS1 resolution zero-copy
    # RedirectSlot scanout ring borrowing (matching any cur_disp such as 256x240, 320x224, 320x240, 368x240,
    # 512x216, 512x240, 512x256, 640x480 with 4-aligned X anchors 0/320/512/display_fb_xstart and Y anchors
    # 0/240/256/display_fb_ystart, main-framebuffer size filter preventing small RTTs from stealing scanout_ring,
    # and clean-black top/left border safety guard eliminating spurious COW detaches while keeping
    # copy_borders_clean on black hardware clears) + O(1) 1 KiB word-at-a-time FBAtlas bitmasks (texture_rendered
    # mirroring STATUS_TEXTURE_RENDERED, sparse texture_read_bits replacing 8,192-block sweep in
    # fbatlas_flush_render_pass, tex_read_ready_unscaled fast-path skipping redundant sync/read loops in
    # fbatlas_read_texture, and 4-word row masks in fbatlas_mark_blocks; 20,010 randomized+edge wraparound cases
    # verified 100% exact); compared member by member with 16221889225, only mednafen_psx_hw_libretro
    # (0b2e38a4...), identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ: azahar_libretro (2baa29e5...,
    # direct lot 12), mednafen_psx_libretro (6d18fbc9..., Beetle PSX SW lot 12), desmume_libretro (d466d7e5...)
    # and all 241 other files (244 total) are byte for byte identical.
    16223682963: dict(run=48169879196, source='0b6de294e1948bc2c96d0fdff24f000b39004d17',
                      name='LibretroCores-0b6de294e1948bc2c96d0fdff24f000b39004d17', bytes=56809831,
                      sha256='5e410ece3ae6d9ca37b378f38dedd1ae463efb29428ddc6327c137ed765dce45',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar direct optimization lot 13 (native/azahar at 41d29638f, patch 0acb9b36): Dynarmic IR pass ordering
    # (ConstantPropagation before A32ConstantMemoryReads with conditional second pass for PC-relative ADR/ADD and
    # double-indirection .rodata/vtable reads + GetCurrentProcessRaw() in IsReadOnlyMemory), ARM64 zero-GPR
    # immediate-vaddr inline page-table fast path (4 instructions for page_idx < 4096, 5 instructions via MOV+ADD
    # LSL #12 above, NZCV preserved, all 5 read/write FPR/GPR/zero paths), intra-block same-base same-page
    # PageBaseCache in Xscratch2 (X30) for clusters of >= 3 contiguous non-ordered A32 accesses <= 64-bit
    # (DecomposeBaseOffset Add32/Sub32, span <= 2048 B, flag-free +-1 MiB CBNZ page guard, 2-instruction cached
    # members, cold MOV Xscratch2, XZR reset, strict shared PreservesScratch2NonMemory whitelist), and Vulkan
    # TevFlatColor unmapped vertex color channels (UnmappedVertexColorMask cached in tev_flat_cache) + extended
    # flat no-op write (out == dst) and no-op blend (out == src, re-enabling Apple TBDR hardware HSR)
    # canonicalization; compared member by member with 16223682963, only azahar_libretro (c8d71fad...),
    # identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ: mednafen_psx_hw_libretro (0b2e38a4...,
    # Beetle PSX HW lot 15), mednafen_psx_libretro (6d18fbc9..., Beetle PSX SW lot 12), desmume_libretro
    # (d466d7e5...) and all 241 other files (244 total) are byte for byte identical.
    16224919578: dict(run=48174021564, source='41d29638f6ea90e94a5e33c432aeaea63769e0f7',
                      name='LibretroCores-41d29638f6ea90e94a5e33c432aeaea63769e0f7', bytes=56845852,
                      sha256='12eed0de630fc110265b866a247f581470b168319e40f368bbac35b8b949bd4d',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW lot 16 (native/beetle-psx at 233479a07, patch 22383be5): driven by IPA 903 physical session
    # (16224919578, Live Debug c7233ff9 segment 8 stopped, Crash Bandicoot PAL x16 8192x4096 with Lightrec JIT
    # 2 workers, 16 537 frames, 8 MP4 clips verified 0 visual defects: locked 50.0 FPS / EMU 4.7-5.7 ms in 1st
    # tunnel & chase, then abrupt 4.5x GPU cliff at 2nd tunnel / motionless / end-of-level altar to EMU 22.2-27.9 ms
    # and fence_wait_ms 10.35->34.11 ms, dropping immediately back to 5.5 ms / 50.0 FPS on respawn); fixes
    # renderer_build_attribs calling vram_prov_op(..., 2) with unscissored primitive bbox instead of
    # rect_scissor(&rect, &render_state.draw_rect) (which wiped VRAM alpha/STP metadata on untouched texture/CLUT
    # pages x>=512, falsely enabling ALPHA_TEST/OpKill + FB_FEEDBACK + double semi-trans passes + !use_redirect
    # scaled_framebuffer fallback), preserves exact vram_shadow + block/CLUT metadata across non-overlapping
    # unscaled MoveImage (GP0 80h) blits with early no-op exit, handles wrapping non-masked LoadImage uploads
    # via 4-tile split + exact 64-texel partial-block rescan + vram_shadow/CLUT zeroing on clear_rect(0), and
    # extends zero-copy scanout_ring borrowing to centered/offset PAL rects via hardware MTLLoadActionClear;
    # compared member by member with 16224919578, only mednafen_psx_hw_libretro (cdc2c13d..., 14 385 608 B),
    # identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ: azahar_libretro (c8d71fad..., direct lot 13),
    # mednafen_psx_libretro (6d18fbc9..., Beetle PSX SW lot 12), desmume_libretro (d466d7e5...) and all 241 other
    # files (244/247) are byte for byte identical.
    16272596591: dict(run=48279285893, source='233479a07a741ceeaae0e7c21e24074c2661211a',
                      name='LibretroCores-233479a07a741ceeaae0e7c21e24074c2661211a', bytes=56848826,
                      sha256='8191bf88eb7aebf538d44485b8023bbdb968f033368a7a4e55767bc5639ef47f',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW lot 17 (native/beetle-psx at b260ab923, patch 73e8aa35) + Azahar direct lots 14-15 (native/azahar
    # at 1a990f45b): Beetle PSX HW reclaims idle unified GPU memory across BIOS/menu/gameplay transitions (1 466 MiB
    # steady / 1 837 MiB peak observed on IPA 903 segment 8) by immediately detaching inactive RedirectSlots holding
    # a replaced scanout_ring image on resolution change (renderer_new_scanout ->
    # renderer_detach_inactive_image_from_redirects) and running deferred GPU-synchronized idle reclamation in
    # renderer_end_frame (renderer_reclaim_idle_gpu_memory: inactive RedirectSlots after 180 frames,
    # scaled_read_snapshot after 300 frames, and msaa==1 scaled_framebuffer + bias_framebuffer after 300 frames when
    # queues are empty and every FBAtlas block outside active RedirectSlots is STATUS_FB_ONLY/STATUS_FB_PREFER,
    # downgrading STATUS_FB_PREFER -> STATUS_FB_ONLY while leaving active RedirectSlot blocks intact); compared
    # member by member with 16272596591, only mednafen_psx_hw_libretro (1861a114..., 14 385 608 B), azahar_libretro
    # (91806aed..., 17 630 520 B, direct lots 14-15), identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ:
    # mednafen_psx_libretro (6d18fbc9..., Beetle PSX SW lot 12), desmume_libretro (d466d7e5...) and all 241 other
    # files (243/247) are byte for byte identical.
    16274878825: dict(run=48287365368, source='1a990f45b827dd9cba92d964e187f9565bc51d55',
                      name='LibretroCores-1a990f45b827dd9cba92d964e187f9565bc51d55', bytes=56851754,
                      sha256='188bec4ba12797361365d81e04203f681592a95f54422593d0f0f668a23a3d23',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW lot 18 (Axe 1 Vulkan x16 passes, native/beetle-psx at 4f8eea434, patch 53db054c): eliminates
    # spurious mid-frame render-pass splits on stale STATUS_FRAGMENT_SFB_READ (splits only on genuine intra-pass
    # STATUS_TEXTURE_READ with tight prev_rect flush and pre-read flush preserving scaled_texture_reads), subdivides
    # partial_slot multi-slot borders (PARTIAL_BORDERS_MAX=8) with black-border draw skip via MTLLoadActionClear,
    # extends exact renderer_vram_meta_clear_rect to non-zero fills and partial 8x8 border rescan, adds general
    # shared-diagonal convex-quad cover pairing + clear_black_w/h continuation, adds exact +-1-dilated UV-triangle
    # alpha refinement (512-entry cache) + non-wrapping texture-window narrowing to recover ALPHA_TEST=0 HSR/Early-Z,
    # and scopes adaptive-smoothing mip barriers per level with MTLLoadActionDontCare; compared member by member with
    # 16274878825, only mednafen_psx_hw_libretro (6f04dc9b..., 14 402 000 B), identity.json and
    # Libretro-Licenses/LIBRETRO_CORES.txt differ: azahar_libretro (91806aed..., direct lots 14-15),
    # mednafen_psx_libretro (6d18fbc9..., Beetle PSX SW lot 12), desmume_libretro (d466d7e5...) and all 241 other
    # files (244/247) are byte for byte identical.
    16295952472: dict(run=48323708912, source='4f8eea434901c6f00bf3bdf2937e77d36d2836fe',
                      name='LibretroCores-4f8eea434901c6f00bf3bdf2937e77d36d2836fe', bytes=56862239,
                      sha256='209018576835b1a10e6c05c66004768cc3aecdabbacda7042c706dcba8e9d168',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW lot 19 (Axes 2 & 3 Vulkan sync/fences/UMA, native/beetle-psx at 867cfec3e, patch 119ffd4f):
    # replaces unconditional FRAGMENT_SHADER->COMPUTE tail barrier with lazy pure execution dependency
    # (pending_fragment_read_for_compute) emitted right before compute dispatches, tracks per-RedirectSlot
    # read_stages for minimal WAR-only pre-pass barriers (skipped on redirect_continue/unread slots), replaces
    # heap vectors in vkQueueSubmit with zero-alloc stack arrays, narrows remaining ALL_COMMANDS barriers to
    # exact stages/accesses, adds zero-stall vram_shadow readback + persistent reusable readback_buf (300-frame
    # idle reclaim), raises VBO pool blocks 512 KiB -> 2 MiB, adds 224-line RedirectSlot height tier with
    # non-shrinking 256-line reuse, and adds hardware vkCmdCopyImage fast path for non-overlapping unmasked
    # unscaled VRAM blits; compared member by member with 16295952472, only mednafen_psx_hw_libretro
    # (47202df3..., 14 418 384 B), identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ:
    # azahar_libretro (91806aed..., direct lots 14-15), mednafen_psx_libretro (6d18fbc9..., Beetle PSX SW lot 12),
    # desmume_libretro (d466d7e5...) and all 241 other files (244/247) are byte for byte identical.
    16298212091: dict(run=48328197635, source='867cfec3ef4a840b8fa21e46c4f9dfb3859a7b8b',
                      name='LibretroCores-867cfec3ef4a840b8fa21e46c4f9dfb3859a7b8b', bytes=56864053,
                      sha256='c482d9b5d85a0a4d5dd037ba98f768a0affc6d0da3a60613d7104bb76b74fcdc',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar lot 16 (deep optimization Axes 1-6, native/azahar at eda866405, patch 1de9ecba): forward TEV uniform
    # constant folding + commutative canonicalization + early_alpha_test unlock for initial PreviousBuffer.a /
    # disabled Texture3 / constant lighting; inline SPIR-V FS content-hash deduplication (fragment_spirv_cache +
    # fs_id_override) + dedicated 1-thread MoltenVK prewarm_worker + emulated vertex attribute / Subtract(One,Zero)
    # canonicalization; RightEyeDisabler shared color watch retirement eliminating permanent p1_disarm on MK7
    # menu->race; Dynarmic ARM64 8-byte aligned A32JitState PC pair + 64-bit fused A32BXWritePC + GPR-free NZCV
    # stores + direct FPR loads; Scheduler empty_cv + lock-free MasterSemaphoreLibRetro gpu_tick publish +
    # TickFrame CPU/worker overlap + MoltenVK >=2 Mpx major-pass flush + NEON Audio HLE gain ramp; streaming ZSTD
    # savestates (ZstdOutputStreamBuf/ZstdInputStreamBuf + zero-copy LoadStateBuffer) eliminating +710 MiB RAM spike
    # + 32 MiB iOS VMA blocks; compared member by member with 16298212091, only azahar_libretro (08e2998e...,
    # 17 646 936 B, +0/-0 undefined symbols, 0 compiler warnings in azahar-build.log), identity.json and
    # Libretro-Licenses/LIBRETRO_CORES.txt differ: mednafen_psx_hw_libretro (47202df3..., Beetle PSX HW lot 19),
    # mednafen_psx_libretro (6d18fbc9..., Beetle PSX SW lot 12), desmume_libretro (d466d7e5...) and all 241 other
    # files (244/247) are byte for byte identical.
    16299957685: dict(run=48331474804, source='eda86640511e866cfcbf3648226b436fbede0ff7',
                      name='LibretroCores-eda86640511e866cfcbf3648226b436fbede0ff7', bytes=56874485,
                      sha256='ec4c62b49cf85d2f009e558af01f7218988af9b2fe0fa519d82c60a3ab02d743',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW lot 20 (Axe 4 SPIR-V shaders & pipelines, native/beetle-psx at 3acc82fd5, patch eb0abb51) +
    # Azahar lot 16 (native/azahar at eda866405, preserved byte-identical): raises spec-constant bound 16 -> 20
    # in rhi_spirv_reflect.h and rhi_lib_vulkan.c; patches 6 unscaled textured/ceiling/feedback SPIR-V shaders
    # with SpecId 16 VRAM_PURE_16BIT (bypassing 15-op 24-bit LSB unpack in abgr1555(), proven 0 ULP, gated per
    # pass by vram_shadow_valid) and SpecId 17 TEX_WINDOW_NOOP (bypassing vWindow mask/or after SClamp when
    # mask=0xff/or=0/UV<=255); fuses DITHER_SHIFT >= 0 in 3 scanout dither SPIR-V shaders to hardware GLSL.std.450
    # Fma (proven 0-diff bit-exact); binds persistent static 16-byte dither_dummy_ubo (0 per-frame UBO allocs &
    # stable descriptor-set cookie); fixes false draw splits on flat offset_uv and FilterMode_NearestNeighbor
    # filtering; raises disjoint feedback batch cap 32 -> 64; compared member by member with 16298212091, only
    # mednafen_psx_hw_libretro (e9eb2545..., 14 418 384 B, +0/-0 undefined symbols), azahar_libretro (08e2998e...,
    # 17 646 936 B, byte-identical to 16299957685), identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ:
    # mednafen_psx_libretro (6d18fbc9..., Beetle PSX SW lot 12), desmume_libretro (d466d7e5...) and all 241 other
    # files (243/247 vs 16298212091, 244/247 vs 16299957685) are byte for byte identical.
    16299809992: dict(run=48332151631, source='3acc82fd596602ed1c2e9438a560fc39116a8d34',
                      name='LibretroCores-3acc82fd596602ed1c2e9438a560fc39116a8d34', bytes=56875722,
                      sha256='67d2bdac01a2d35f5ad072f7081582709ba92c801126d8c38ee9d25229970eef',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW/SW lot 21 (Axe 5 CPU/Lightrec JIT/interpreter/GPU timing, native/beetle-psx at b19514a48,
    # patch 0e27c524) + Azahar lot 16 (native/azahar at eda866405, preserved byte-identical): adds
    # lightrec_reg_is_dirty and non-clearing lightrec_storeback_reg_if_dirty (deps/lightrec/regcache.{h,c});
    # moves rs/rt dirty storeback exclusively to cold path, caches offset_ram across loads/stores via
    # lightrec_alloc_reg_temp_with_value before branches, eliminates redundant movr, and collapses KUSEG/KSEG0
    # RAM bounds check to a single unsigned branch in rec_load_ram_inline and rec_store_ram_inline (emitter.c);
    # adds constant-UV O(1) fast path and monotonic K={16,8,4} cache-line chunk skipping in
    # DrawTriangle_TimingOnly (gpu_polygon.c, verified bit-exact over 10,000 randomized scanlines); outlines
    # ReadInstruction_Slow (NO_INLINE), shares AdELTrap label across ~60 REDISPATCH sites, and fast-guards
    # ra_mask == 0 in cpu.c; 0 non-initializer-overrides compiler warnings across all modified files; compared
    # member by member with 16299809992, only mednafen_psx_hw_libretro (306b5ce0..., 14 418 520 B, +0/-0
    # undefined symbols), mednafen_psx_libretro (3f27a488..., 9 806 680 B, +0/-0 undefined symbols),
    # identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ: azahar_libretro (08e2998e..., 17 646 936 B,
    # byte-identical to 16299957685), desmume_libretro (d466d7e5...) and all 241 other files (243/247) are
    # byte for byte identical.
    16304305955: dict(run=48338963887, source='b19514a4854d55365182b12394abd91f804123b8',
                      name='LibretroCores-b19514a4854d55365182b12394abd91f804123b8', bytes=56874516,
                      sha256='df878b51b65421137a3134de0c67328035d689cce5961f50edade9d3276a2f07',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar direct lot 17 (Axes 1-6 deep optimization from IPA 905 segment 10 Mario Kart 7 EUR Neo Bowser City
    # capture, native/azahar at 78a04bcca, patch 1f8bb0a2) + Beetle PSX HW/SW lot 21 (native/beetle-psx at
    # b19514a48, preserved byte-identical): adds read-only AsyncHandle::IsDone() const /
    # ShaderDiskCache::IsPipelineReady / PipelineCache::IsCurrentPipelineReady and demotes pass_cover.color/depth
    # (LOAD_OP_DONT_CARE -> LOAD_OP_LOAD while preserving CLEAR covers) when an async PSO is not compiled yet
    # (eliminating 71.6-146.2 ms pipeline_wait_ms stalls on fullscreen cover draws); adds bit-exact 2-rect GPU
    # acceleration in RasterizerCache::AccelerateTextureCopy + 2-rect whole_dest support in Vulkan
    # TextureRuntime::CopyTextures for tile-aligned non-row-aligned linear TextureCopy (e.g. MK7 Neo Bowser City
    # 0x18102F80 -> 0x181DED00 rain reflection crop, eliminating synchronous 20.7-25.7 ms DownloadSurface + 128 KB
    # re-upload); defers RightEyeDisabler color-only read disarm on shared left_transfer_src until strict right-eye
    # DisplayTransfer confirmation or frame end (preventing permanent false p1_disarm and full right-eye doubling);
    # 0 compiler warnings in azahar-build.log; compared member by member with 16304305955, only azahar_libretro
    # (da4df41a..., 17 663 328 B, +0/-0 undefined symbols), identity.json and Libretro-Licenses/LIBRETRO_CORES.txt
    # differ: mednafen_psx_hw_libretro (306b5ce0..., Beetle PSX HW lot 21), mednafen_psx_libretro (3f27a488...,
    # Beetle PSX SW lot 21), desmume_libretro (d466d7e5...) and all 241 other files (244/247) are byte for byte
    # identical.
    16314039637: dict(run=48365654601, source='78a04bcca44d66b545dd97c47cd4f2c52965ba50',
                      name='LibretroCores-78a04bcca44d66b545dd97c47cd4f2c52965ba50', bytes=56877600,
                      sha256='e90867dabbd5d02ba8654995d73a534673611be1924963809097f6cfe4ce3323',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW lot 22 (Axe 1 deep optimization from IPA 905 segment 10 Crash Bandicoot PAL x16 capture,
    # native/beetle-psx at 4b574ef7f, patch cd2a77c3) + Azahar lot 17 (78a04bcca, preserved byte-identical):
    # passes exact sampled_vram to fbatlas_write_fragment/fbatlas_read_texture (fixing 1-word-wide 4bpp/8bpp
    # texture window over-read across 8x8 VRAM blocks); extracts renderer_scan_uv_triangle and extends exact
    # conservative dilated UV-triangle HSR/STP refinement to non-axis-aligned quads with canonical quad cache
    # key (1024-entry alpha/tri caches, area cap 16384) and culls provably all-0x0000 opaque textured draws;
    # collapses 4 redundant SDR fixed-function BlendMode shader variants to 1 in renderer_semi_transparent_set_state;
    # raises OPAQUE_TRI_PENDING_MAX 16 -> 32; 0 warnings in rhi_lib_vulkan.c; compared member by member with
    # 16314039637, only mednafen_psx_hw_libretro (2b1f4ec4..., 14 418 528 B, +0/-0 undefined symbols),
    # identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ: azahar_libretro (da4df41a..., lot 17),
    # mednafen_psx_libretro (3f27a488..., lot 21), desmume_libretro (d466d7e5...) and all 241 other files
    # (244/247) are byte for byte identical.
    16316652903: dict(run=48368319078, source='4b574ef7f715cd2f41c9950a2b8d4098ef2c97e9',
                      name='LibretroCores-4b574ef7f715cd2f41c9950a2b8d4098ef2c97e9', bytes=56878232,
                      sha256='ba966e05fdd3d8cafc859d25de1ab9f05be2e90f7baf4f81765af7addd848027',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW lot 23 (Axes 2-4 deep optimization from IPA 905 segment 10 Crash Bandicoot PAL x16 capture,
    # native/beetle-psx at 4162c1cf9, patch df499873) + Azahar lot 17 (78a04bcca, preserved byte-identical):
    # Axe 2: skips MoltenVK 1.2.8 MTLRenderCommandEncoder split (commandbuffer_pixel_barrier) on screen-disjoint
    # feedback primitives since last_barrier_prim (preserving Apple TBDR clear/opaque flush barrier via
    # had_prior_writes), culls pre-clear (z >= pass_clear_z) semi-transparent primitives and drops
    # render_pass_is_feedback when none remain, elides duplicate FRAG->COMPUTE hazard and pre-read slot->target
    # barriers; Axe 3: evicts idle scaled_framebuffer (256-512 MiB) via 256-block resolve batches and stale active
    # RedirectSlots (128-314 MiB) outside display_fb_rect after 300 idle frames, and copies only up to 4
    # non-overwritten strips (or zero-copy drop) on partial-overlap RedirectSlot materialization; Axe 4.1: adds
    # slim single-function nearest-neighbor unscaled textured fragment SPIR-V (textured_unscaled_nearest_frag_spv,
    # 1250 words / 5 KB / 293 insns / 0 calls vs 24743 words / 5951 insns / 337 calls, 28800/28800 bit-exact
    # across all 96 SpecId combinations) skipping renderer_hd_texture_uniforms when active; 0 warnings in
    # rhi_lib_vulkan.c; compared member by member with 16316652903, only mednafen_psx_hw_libretro (fdae718a...,
    # 14 434 904 B, +0/-0 undefined symbols), identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ:
    # azahar_libretro (da4df41a..., lot 17), mednafen_psx_libretro (3f27a488..., lot 21), desmume_libretro
    # (d466d7e5...) and all 241 other files (244/247) are byte for byte identical.
    16317459598: dict(run=48372061831, source='4162c1cf9d35240f94c1dc94322e909b7d2c15e5',
                      name='LibretroCores-4162c1cf9d35240f94c1dc94322e909b7d2c15e5', bytes=56882130,
                      sha256='1670b9cd5c817552f433a6e71b32f3751e372fd2fd395ff0bf21683004a84024',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW & SW lot 24 (Axes 4-5 deep optimization + cross-axis sync fix, native/beetle-psx at
    # e1734f323, patch 324ddd58) + Azahar lot 17 (78a04bcca, preserved byte-identical):
    # Axe 4.2: canonicalizes SpecConstIndex_PaletteCache = (shift != 0 && pass_has_palette_cache) in
    # renderer_set_opaque_primitive_spec_constants/renderer_dispatch/renderer_semi_transparent_set_state
    # (eliminating 2x dead PSO splits on 16bpp direct textures); Cross-axis fix: adds one-time
    # COLOR_ATTACHMENT|TRANSFER -> COMPUTE_SHADER image barrier on slot->target before reclaim resolve batches
    # in renderer_reclaim_idle_gpu_memory; Axe 5: extends lightrec_set_pgxp_fast_tables with gte_data_flags and
    # gte_ctrl_flags, adds zero-spill inline AArch64 fast paths in rec_cp2_do_mfc2/CFC2/mtc2/CTC2 and inline
    # RAM fast paths rec_lwc2_ram_inline/rec_swc2_ram_inline under PGXP Memory-Only & non-PGXP, adds cached
    # pgxp_gte_data/ctrl zero-flag fast guards and eliminates redundant GTE_ReadDR in interpreter SWC2 (cpu.c),
    # and adds bit-exact early return in ValidateAndCopyMem16 (pgxp_mem.c) when !MemBitTest(paddr); 0 warnings
    # (outside upstream -Winitializer-overrides) across both cores; compared member by member with 16317459598,
    # only mednafen_psx_hw_libretro (32826d46..., 14 434 904 B, +0/-0 undefined symbols), mednafen_psx_libretro
    # (e080da3d..., 9 806 680 B, +0/-0 undefined symbols), identity.json and Libretro-Licenses/LIBRETRO_CORES.txt
    # differ: azahar_libretro (da4df41a..., lot 17), desmume_libretro (d466d7e5...) and all 241 other files
    # (243/247) are byte for byte identical.
    16323605531: dict(run=48374486032, source='e1734f323b113aa0c46f44197c8931c28466cb6c',
                      name='LibretroCores-e1734f323b113aa0c46f44197c8931c28466cb6c', bytes=56888893,
                      sha256='fa7e072eba844e4f95ce2eb9a00667032563a73b55462a081d5c76983066e9f3',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW & SW lot 25 (cross-axis audit closure polish, native/beetle-psx at b9c5538d1,
    # patch 6725efd6) + Azahar lot 17 (78a04bcca, preserved byte-identical):
    # sets need_initial_barrier = true after full-framebuffer renderer_emit_sub_floor in
    # renderer_render_semi_transparent_primitives (HDR non-multipass Vulkan Sync Validation safety before
    # a subsequent screen-disjoint masked feedback draw), and moves rec_lwc2_ram_inline_ok ahead of
    # !mirrors_mapped in rec_load LIGHTREC_IO_DIRECT so non-PGXP iOS LWC2 loads also take the zero-spill
    # inline RAM path instead of rec_io; 0 warnings (outside upstream -Winitializer-overrides) across both
    # cores; compared member by member with 16323605531, only mednafen_psx_hw_libretro (4a32dbbb...,
    # 14 434 904 B, +0/-0 undefined symbols), mednafen_psx_libretro (bd69b46b..., 9 806 680 B, +0/-0
    # undefined symbols), identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ: azahar_libretro
    # (da4df41a..., lot 17), desmume_libretro (d466d7e5...) and all 241 other files (243/247) are byte for
    # byte identical.
    16322989321: dict(run=48378300392, source='b9c5538d1228d37e684f4063904796b6aff20b7c',
                      name='LibretroCores-b9c5538d1228d37e684f4063904796b6aff20b7c', bytes=56889152,
                      sha256='e6db36e46cacd78ad558d2a8ea1b8f7757ec0961635dc0d07b21e5e956ccb287',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW lot 26 (Axe 1 deep optimization from IPA 906 segment 11 Crash Bandicoot PAL x16 capture,
    # native/beetle-psx at 7e3f73488, patch be6de7f1) + Azahar lot 17 (78a04bcca, preserved byte-identical):
    # L1 removes -eps (1e-4) in renderer_rasterize_opaque_convex_poly (recovering 1,452 outer border pixels on
    # paired triangles for full_opaque_cover); L2 extends resolve.comp / resolve.unscaled.comp.inc (!MSAA,
    # FILTER_MODE==0) with offsets[z].zw src_xy for direct unscaled_resolves & idle reclaim from shifted
    # RedirectSlots without materialization (slot->read_stages |= 4u + pre-pass COMPUTE barrier); L3 extracts
    # renderer_resolve_blocks_to_image_frag (load_mode 0/1/2) to resolve scaled_resolves directly into active
    # RedirectSlots (renderer_flush_resolves & redirect_continue); L4 zero-copy 8-aligned full-edge trim in
    # renderer_copy_cpu_to_vram + skip_rect in renderer_materialize_redirect_slot_ex; L5 partial-pass shifted
    # RedirectSlot seeding from 1x framebuffer/zero + skips scaled_framebuffer for non-STATUS_SFB_ONLY/black
    # partial_slot borders; L6 tightens info.fb_extent to (ox+pw, oy+ph) on shifted !use_redirect fallbacks;
    # L7 bounded (<=2x area) sub-rect reuse in renderer_new_scanout (!analog), idle scanout_ring slot alignment
    # in renderer_scanout_may_repeat (!black, eliminates 47s 83.5 MiB ring stranding & W3 copied=9 burst), and
    # rp.render_area/fb_extent clamp in scanout_quad_fallback; 1 benign -Wincompatible-pointer-types-discards-
    # qualifiers warning on dst_view (already fixed in lot 27 4fd2608a1); compared member by member with
    # 16322989321, only mednafen_psx_hw_libretro (71b4433f..., 14 451 296 B, +0/-0 undefined symbols),
    # identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ: azahar_libretro (da4df41a..., lot 17),
    # mednafen_psx_libretro (bd69b46b..., lot 25), desmume_libretro (d466d7e5...) and all 241 other files
    # (244/247) are byte for byte identical.
    16339676587: dict(run=48410917525, source='7e3f7348837d7c4ae0ca5de109a89e27c955efae',
                      name='LibretroCores-7e3f7348837d7c4ae0ca5de109a89e27c955efae', bytes=56899411,
                      sha256='92d3c316fa0532cbe6486c2c50e2be228826a5e3ff2bfcfc798a4487370a6cb4',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Azahar lot 18 (Axe 4 Dynarmic ARM64 deep optimization from IPA 906 segment 11, native/azahar at 70b9a709a,
    # patch f3be8c38: Opt 4A lock-free atomic CheatEngine::has_cheats + cached Core::System::plg_ldr_raw +
    # globally monotonic VMManager::vma_generation & 1-entry RO Code VMA cache in IsReadOnlyMemory; Opt 4B
    # zero-heap RegAlloc with std::span orders, SmallInlineList<4/8>, pseudo-op-only defined_pseudo_ops and
    # active/realized bitmasks; Opt 4C 4 KiB page-bucketed BlockRangeInformation replacing boost::icl::interval_map;
    # Opt 4D compact StoredBlockInfo + SmallPodList relocations/block_references + sorted-vector reverse_block_entries
    # + targeted RelinkForDescriptor I-cache flush; Opt 4E consecutive adjacent A32 LDP/STP pairing on [Xstate, #off])
    # + Beetle PSX HW/SW lot 27 (4fd2608a1, patch 9f71a013: L8 direct 1x scanout, L9 GP0(80h) redirect copy, L10
    # Lightrec IO_DIRECT/PGXP ADDU zero-spill, 0 compiler warning in rhi_lib_vulkan.c/renderer.cpp): 0 compiler
    # warning in azahar-build.log; compared member by member with 16339676587, only azahar_libretro (806cc3ad...,
    # 17 679 656 B, UUID DB8AFFCA-3C44-3AC8-B4CC-62EC15A0385E, +0/-0 undefined symbols, 5/5 expected strings,
    # 0 forbidden imports), mednafen_psx_hw_libretro (cf687413..., 14 451 296 B, +0/-0 undefined symbols),
    # mednafen_psx_libretro (4c94c3b7..., 9 806 680 B, +0/-0 undefined symbols), identity.json and
    # Libretro-Licenses/LIBRETRO_CORES.txt differ: desmume_libretro (d466d7e5...) and all 241 other files (242/247)
    # are byte for byte identical.
    16340694145: dict(run=48417771004, source='70b9a709a23c8f690513fae92c154985be573805',
                      name='LibretroCores-70b9a709a23c8f690513fae92c154985be573805', bytes=56900433,
                      sha256='18d4cf5d861c2656aefb2c250592c8430c6de92eba3226664c522b35108e8c77',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # Beetle PSX HW & SW lot 28 (post-907 cross-axis audit, native/beetle-psx at 0507d37fb,
    # patch 10db3e95) + Azahar lot 18 (70b9a709a, preserved byte-identical):
    # L11 aligns can_borrow_ring in rhi/rhi_lib_vulkan.c with renderer_scanout_dims_reusable (L7
    # interaction fix: preserves direct scanout_ring borrowing and avoids a ~112-128 MiB RedirectSlot +
    # 224-256 MiB/frame vkCmdCopyImage after display height shrinks within 2x area); L12 skips dead
    # binding (0, 0) and renderer_hd_texture_uniforms on flat & feedback primitives whose SPIR-V modules
    # declare no binding 4 / push constants; L13 adds zero-RAM-cost Scratchpad (0x1f800000..0x1f8003ff &
    # KSEG0 0x9f800000..0x9f8003ff) inline fast paths in rec_store/swc2/load/lwc2_ram_inline (with &
    # without PGXP, bitmap offset RAM_SIZE >> 5), keeps PGXP Scratchpad ops untagged in lightrec_rw,
    # honors op_flag_no_invalidate ($sp/$gp) in rec_store_ram_inline, reuses r1=(tmp>>7)<<2 on PGXP
    # store hot path, routes OP_LHU in rec_load_ram_guarded to rec_load_ram_inline, and fixes the
    # ram_limit opcode test in rec_load_ram_guarded; 0 warnings in modified files (outside upstream
    # -Winitializer-overrides) across both cores; compared member by member with 16340694145, only
    # mednafen_psx_hw_libretro (487761d5..., 14 451 296 B, +0/-0 undefined symbols),
    # mednafen_psx_libretro (6ff7fc65..., 9 806 680 B, +0/-0 undefined symbols), identity.json and
    # Libretro-Licenses/LIBRETRO_CORES.txt differ: azahar_libretro (806cc3ad..., lot 18),
    # desmume_libretro (d466d7e5...) and all 241 other files (243/247) are byte for byte identical.
    16359364349: dict(run=48457859588, source='0507d37fb00d511672cc1d7688efdf502112d345',
                      name='LibretroCores-0507d37fb00d511672cc1d7688efdf502112d345', bytes=56903088,
                      sha256='54aefbe5c454f5ad56ba51692842922884d1a869f3ab56918deee5ca557426c0',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw')),
    # PPSSPP 2.0 (v2.0, hrydgard/ppsspp 30ac244e064748164c2ea4a135a597761aa1ab63, 13 pinned submodules,
    # native/ppsspp/rewindbox-jit.patch 0231fa4b, 64 MiB dual-mapped ARM64 CPU + vertex decoder JIT,
    # upstream Darwin atomic ReserveViewSpace, LibretroSystem/PPSSPP refreshed to v2.0 assets/ + LICENSE.TXT:
    # 171 files, 101 unchanged / 65 updated / 5 added / 1 removed) + Mupen64Plus-Next ARM64 dynarec
    # (8623e490, 32 MiB arena, native/mupen64plus-next at 2d3c5470b) + Beetle PSX HW/SW lot 29
    # (native/beetle-psx at 59223725d) + Azahar lot 18 (806cc3ad..., preserved byte-identical) +
    # DeSmuME (d466d7e5..., preserved byte-identical): ppsspp_libretro (66995927..., 13 548 280 B, iOS 14.0.0,
    # 26 exports incl. _rewindbox_libretro_jit_install, 0 forbidden imports, 5/5 expected strings, 0 warnings
    # in patched files/linker, reproduced bit-for-bit across runs 48601563269/48608782032/48613300603/48618889984),
    # mupen64plus_next_libretro (bef2a5d0..., 5 984 272 B), mednafen_psx_hw_libretro (12bb419e..., 14 484 064 B),
    # mednafen_psx_libretro (0cd5cd95..., 9 806 680 B); compared member by member with 16359364349, all 31 other
    # cores (incl. azahar and desmume) and MoltenVK are byte for byte identical, and core options (35 binaries)
    # and BIOS requirements (95 names + bundled PPSSPP files) pass.
    16445285398: dict(run=48618889984, source='2d3c5470b754bc2043c931381e4b1341ee2f7290',
                      name='LibretroCores-2d3c5470b754bc2043c931381e4b1341ee2f7290', bytes=56602614,
                      sha256='4df9b357112876c0909b6427887423ddc09f9c8a18bcf39b42a290eb942583ed',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw', 'mupen64plus_next', 'ppsspp')),
    # Beetle PSX HW lot 30 (Axes 1-4 deep optimization from IPA 910 segment 14 Crash Bandicoot PAL x16 capture,
    # native/beetle-psx at bb04fcdc0, patch 1e0e31d2) + all 5 other source-built cores preserved byte-identical
    # to 16445285398 (azahar 806cc3ad..., desmume d466d7e5..., mednafen_psx 0cd5cd95..., mupen64plus_next
    # bef2a5d0..., ppsspp 66995927...): drops unneeded BLIT_DST from a1r5g5b5_renderable probe (matching
    # LibretroSession.m:1259), unlocks can_borrow_ring zero-copy on PAL/letterbox cur_disp.x/y >= 0 with signed
    # RedirectSlot origin_x/y, replaces slot->dithered scaled_framebuffer materialization traps with direct
    # SpecId 18 resolve_to_scaled_frag_spv + in-place A1R5G5B5->RGBA8 upgrade (3-miss/180-frame cooldown) +
    # format-preserving GP0(80h) blit, restores hardware MTLLoadActionClear + pass_clear_z_strict on non-black
    # GP0(02h) clears (with top/left black bar preservation), adds 12 verified slim SPIR-V 1.0 SDR shaders
    # (fixing lot 29's 1/31->8/255 raw texture scale and feedback_unscaled_sdr mix() semantics; adding lazy
    # Bilinear/3-Point/5-tap SABR regular + EarlyFragmentTests nodiscard with 4/8bpp word reuse), adds provable
    # no-op mask_test elision after GP0(02h) clear, clamped-filter HSR promotion/empty skip, vram.h 5-tap SABR &
    # fast is_transparent, and avoids non-compute fbatlas_pipeline_barrier render-pass splits; 0 compiler warnings
    # in rhi_lib_vulkan.c/vram.h; mednafen_psx_hw_libretro (65b6e630..., 14 549 608 B, arm64, iOS 14.0.0, 26/26
    # exports incl. _rewindbox_libretro_jit_install, 0 forbidden imports, +0/-0 undefined symbols); compared
    # member by member with 16445285398, 248/251 files are byte for byte identical (only mednafen_psx_hw_libretro,
    # identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ).
    16459159825: dict(run=48651089513, source='bb04fcdc0b2305d54fa77194048d56a95510e4dd',
                      name='LibretroCores-bb04fcdc0b2305d54fa77194048d56a95510e4dd', bytes=56618993,
                      sha256='67d211d9d079332ce0b106832b4a30922437a62757bef4cd05355fdee419fe38',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw', 'mupen64plus_next', 'ppsspp')),
    # Mupen64Plus-Next deep optimization C1+C2 (Axes 1-4 from IPA 910/911 Super Smash Bros. PAL 1920x1440 captures,
    # native/mupen64plus-next at b50c0c4b8, patch 9cbb5708, 31 files) + all 5 other source-built cores preserved
    # byte-identical to 16459159825 (azahar 806cc3ad..., desmume d466d7e5..., mednafen_psx 0cd5cd95...,
    # mednafen_psx_hw 65b6e630..., ppsspp 66995927...): dynamic zero-crop OverscanBuffer bypass, fused
    # GammaCorrectionShader in FrameBufferList::renderBuffer() when FXAA/copyDepthToMainDepthBuffer are off (drops
    # 13.3 MiB FBO + full-screen pass), ARM64 NEON + early-out FrameBuffer::isValid() scan, non-blocking per-PBO
    # GLsync fences in ColorBufferReaderWithPixelBuffer, contiguous memcpy in ColorBufferReader, ARM64 NEON
    # ColorBufferToRDRAM RGBA16/RGBA32 fast paths, one-shot release glGetError() check, TBDR glInvalidateFramebuffer
    # depth/stencil before swap, GLES3 BufferedDrawer (VAO + right-sized streaming VBO/EBO with wrap orphaning & u16
    # index rebasing), glsm.c compact lazy uniform cache + 4096-slot FBO table (reduces Mach-O __DATA vmsize from
    # 138 346 496 B / 131.94 MiB to 53 493 760 B / 51.02 MiB = -80.92 MiB BSS, eliminates 128 000-slot scans per
    # rglDeleteTextures, fixes count>1 array uniform caching and 4 HAVE_OPENGLES3 typos), batched XXH3
    # CRC_CalculatePalette, zero-alloc SoftwareRender, ALU encodeDepth14(__builtin_clz) + pair-unrolled
    # DepthBufferRender, ARM64 new_dynarec B.cond (+/-1 MiB) block linking + inline FRINTI+FCVTZS cvt_w/l_s/d, and
    # u32 audio halfword swap; 0 compiler errors and 0 new warnings in modified files; mupen64plus_next_libretro
    # (2baadf93..., 5 984 576 B, arm64, iOS 14.0.0, 26/26 exports incl. _rewindbox_libretro_jit_install, +4/-0
    # undefined symbols strictly standard OpenGLES3 _glClearBufferfi/_glClearBufferfv/_glRenderbufferStorageMultisample/
    # _glUnmapBuffer); compared member by member with 16459159825, 248/251 files are byte for byte identical (only
    # mupen64plus_next_libretro, identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ).
    16460594543: dict(run=48658589200, source='b50c0c4b8af31f7cf255c04e9d869c501613d3c3',
                      name='LibretroCores-b50c0c4b8af31f7cf255c04e9d869c501613d3c3', bytes=56625051,
                      sha256='22b56e6972ead214c23c11d87e7db160e36ff0752f14ff05623ced720fc246c3',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw', 'mupen64plus_next', 'ppsspp')),
    # Mupen64Plus-Next deep optimization C3 (post-IPA 912 Segment 5 Super Smash Bros. PAL 1920x1440 capture,
    # native/mupen64plus-next at 539b21c62, patch 153725ab, 36 files) + all 5 other source-built cores preserved
    # byte-identical to 16460594543 (azahar 806cc3ad..., desmume d466d7e5..., mednafen_psx 0cd5cd95...,
    # mednafen_psx_hw 65b6e630..., ppsspp 66995927...): hardware textureLod fast path (uFastTex + uTexInvSize) in
    # CombinerProgramBuilderAccurate / UTextureEngine for normal 2D textures matching OpenGL ES 3.0 clamp/repeat/
    # mirrored-repeat exactly (with shared-handle wrap conflict guard, hack_ZeldaMonochrome guard, m_fallbackDirty
    # uniform-upload skip, Textures.cpp hardware filter/wrap sync and ShaderStorage format version bump 0x3B->0x3C),
    # division-free fallback clampWrapMirror/wrap2D (uTexInvWrap/uTexInvSize + uniform-coherent branch guards),
    # fix of obsolete !defined(IOS) guard in SetTexParameters (honors GL_REPEAT/GL_MIRRORED_REPEAT on iOS GLES 3.0
    # and eliminates unconditional per-draw glTexParameteri wrap storm with single-lookup cache), revert of C1
    # BufferedDrawer on iOS (!bufferStorage) back to zero-copy UnbufferedDrawer + DrawMode attrib-disable cache
    # (fixes Stage 2 VS 18-Yoshi map/unmap regression), and glsm.c hot-path cleanup (MAX_UNIFORM_LOCS 64->128,
    # removes 17 dead GLSM_CTL_IMM_VBO_DRAW calls and premature bindFBO in rglActiveTexture/rglBindTexture);
    # 0 compiler errors and 0 non-deprecation warnings in modified files; mupen64plus_next_libretro (b24e0108...,
    # 6 000 960 B, arm64, iOS 14.0.0, 26/26 retro+jit exports incl. _rewindbox_libretro_jit_install, +0/-0
    # undefined symbols vs 16460594543, __DATA vmsize 53 493 760 B / 51.02 MiB preserved); compared member by
    # member with 16460594543, 248/251 files are byte for byte identical (only mupen64plus_next_libretro,
    # identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ).
    16523395161: dict(run=48780884630, source='539b21c62d8c6bd78664f6544d90fadd6bc21e71',
                      name='LibretroCores-539b21c62d8c6bd78664f6544d90fadd6bc21e71', bytes=56629325,
                      sha256='52fee8de3f314e7d7a264c15163f4ff2dea9d79ed654bf83ef36247381df9cdc',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw', 'mupen64plus_next', 'ppsspp')),
    # Mupen64Plus-Next deep optimization C4 (post-IPA 913 Segment 6 Super Smash Bros. PAL 1920x1440 capture,
    # native/mupen64plus-next at 5526dd1f9, patch 3ffbbdbd, 52 files) + all 5 other source-built cores preserved
    # byte-identical to 16523395161 (azahar 806cc3ad..., desmume d466d7e5..., mednafen_psx 0cd5cd95...,
    # mednafen_psx_hw 65b6e630..., ppsspp 66995927...): CombinerKey bit 6 (usesAlphaDiscard) omits dead
    # ShaderAlphaTest and uCvgXAlpha discard on opaque shaders (re-enabling Apple A18 Pro TBDR HSR / early-Z,
    # with ShaderStorage version bump 0x3C->0x3D and keys version 0x05->0x06), CombinerKey bit 7 (usesFastTex)
    # compiles dedicated zero-branch hardware textureLod shaders with zero tcData/textureEngine/clampWrapMirror
    # overhead + clamped N64 SDK texture eligibility + single-corner G_CYC_COPY fallback, division-free
    # reciprocal FMA WRAP macro in ShaderFragmentMain/2Cycle, ARM64 NEON 8/4-pixel branchless
    # DepthBufferRender::Rasterize() (encodeDepth14x4Swapped + vminq_u16), and live rglInvalidateFramebuffer
    # bound to glsm_get_current_framebuffer() in mupen64plus_DisplayWindow.cpp; 0 compiler errors and 0
    # non-deprecation warnings in all 23 C4 modified files; mupen64plus_next_libretro (fdca19b3..., 6 001 040 B,
    # arm64, iOS 14.0.0, 26/26 retro+jit exports incl. _rewindbox_libretro_jit_install, +1/-0 undefined symbols
    # vs 16523395161 (_glInvalidateFramebuffer from OpenGLES.framework), __DATA vmsize 53 493 760 B / 51.02 MiB
    # preserved); compared member by member with 16523395161, 248/251 files are byte for byte identical (only
    # mupen64plus_next_libretro, identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ).
    16535058157: dict(run=48805004414, source='5526dd1f9901a32d7980d9d89ebb845b3ba9ac11',
                      name='LibretroCores-5526dd1f9901a32d7980d9d89ebb845b3ba9ac11', bytes=56632156,
                      sha256='3a85727be909c90bdf2b5d8926346e622ccc18ee2fe48dea1d156261c05e1d60',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw', 'mupen64plus_next', 'ppsspp')),
    # Mupen64Plus-Next deep optimization C5 (post-IPA 914 Segment 7 Super Smash Bros. PAL 1920x1440 capture,
    # native/mupen64plus-next at c58db782e, patch abfc1792, 66 files) + all 5 other source-built cores preserved
    # byte-identical to 16535058157 (azahar 806cc3ad..., desmume d466d7e5..., mednafen_psx 0cd5cd95...,
    # mednafen_psx_hw 65b6e630..., ppsspp 66995927...): C5.1 extends fastTex hardware textureLod to G_CYC_COPY
    # (normal wrap/mirror, in-bounds masks=0 TexRects, S2DEX BGIMAGE) and cancels uHDRatio*uTexInvSize via
    # uTexInvBaseSize with uniform branch; C5.2 specializes shaders (build-time enableTexCoordBounds gate, omits
    # unused vBaryCoords/vShadeColorNoperspective/vNumLights/vLodTexCoord/cvg/noise-dither via CombinerKey bit 29,
    # exact [0,1] WRAP/clamp/sign-extend elision, ShaderStorage 0x3D->0x3E & keys 0x06->0x07); C5.3 routes
    # fullscreen/integer-scissored G_CYC_FILL color clears to hardware glClearBufferfv, invalidates
    # m_ColorBufferFBO COLOR_ATTACHMENT0 before blit, and ARM64 NEON-vectorizes FrameBuffer::isValid m_cleared;
    # C5.4 adds per-TMU CachedBindTexture with ensureActive + deleteTexture reset, separate DRAW/READ
    # CachedBindFramebuffer with valid flags, one-time dummy texture params, inactive UniformGroup pruning, and
    # zero-copy indexed fast path in SoftwareRender::renderAndDrawTriangles; 0 compiler errors and 0
    # non-deprecation warnings in all 32 C5 modified files; mupen64plus_next_libretro (9f1ee9b5..., 6 017 480 B,
    # LC_UUID FDC9B4B5-25D1-3F1E-ABB8-F0DD9F021794, arm64, iOS 14.0.0, 26/26 retro+jit exports incl.
    # _rewindbox_libretro_jit_install, +0/-0 undefined symbols vs 16535058157, __DATA vmsize 53 493 760 B /
    # 51.02 MiB preserved); compared member by member with 16535058157, 248/251 files are byte for byte identical
    # (only mupen64plus_next_libretro, identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ).
    16550614310: dict(run=48834070986, source='c58db782e91d95a3912eb56f6a06b23ca8853709',
                      name='LibretroCores-c58db782e91d95a3912eb56f6a06b23ca8853709', bytes=56640141,
                      sha256='05f037682280fac55ababefbf0e50c52c1d0faa7f9071a8e1d7088e16c136113',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw', 'mupen64plus_next', 'ppsspp')),
    # Mupen64Plus-Next deep optimization C6 (post-IPA 922 Segment 8 Super Smash Bros. PAL 1920x1440 capture,
    # native/mupen64plus-next at 31c5a915f, patch e61c0b1a, 70 files) + all 5 other source-built cores preserved
    # byte-identical to 16550614310 (azahar 806cc3ad..., desmume d466d7e5..., mednafen_psx 0cd5cd95...,
    # mednafen_psx_hw 65b6e630..., ppsspp 66995927...): C6.1 extends fastTex hardware textureLod to clampedWrap
    # (repeat-then-clamp and mirror-then-clamp) and sub-tile pureClamp via uFastClampMinUV/uFastClampMaxUV with
    # single-instruction UV clamp, guards tc11/wrap2D in fallback ShaderTextureEngine on uTextureFilterMode != 0
    # (and point-only YUV path), and bumps ShaderStorage format version 0x3E->0x3F (host math oracle: 1536 configs /
    # 101376 samples 0.00e+00 max error); C6.2 reverts C5.4 client-side glDrawElements (elemFast) in
    # SoftwareRender::renderAndDrawTriangles back to compacted glDrawArrays while keeping s_screenCache,
    # vclipStack[32] and enableCoverage==0 barycentric skip; C6.3 enables unscissored full-frame glClearBufferfv on
    # PAL framebuffers (interY1 >= max(m_height, VI.height, VI.real_height) in 1920x1740 textures), defers depthFBO
    # depth clears (m_pendingHwClear) across depthFBO->colorFBO to coalesce color+depth MTLLoadActionClear in one
    # TBDR pass (with defensive flushes before draws and depth reads), and skips redundant setDepthAttachment when
    # already attached; 0 compiler errors and 0 warnings in all 12 C6 modified files; mupen64plus_next_libretro
    # (3caacc43..., 6 017 488 B, LC_UUID 8ACBFE1A-828C-368C-A92D-ADF6F3489BD7, arm64, iOS 14.0.0, 26/26 retro+jit
    # exports incl. _rewindbox_libretro_jit_install, +0/-0 undefined symbols vs 16550614310, __DATA vmsize
    # 53 493 760 B / 51.02 MiB preserved); compared member by member with 16550614310, 248/251 files are byte for
    # byte identical (only mupen64plus_next_libretro, identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ).
    16679677717: dict(run=49120048108, source='31c5a915f74d48a1ab88d6c2e2ac94cb00ab2b39',
                      name='LibretroCores-31c5a915f74d48a1ab88d6c2e2ac94cb00ab2b39', bytes=56641337,
                      sha256='899629320ee135868fb264835f93fd52f4dd458c120048ae686db0a62ec9568f',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw', 'mupen64plus_next', 'ppsspp')),
    # PPSSPP 2.0.1 (v2.0.1, hrydgard/ppsspp 267700baf996270cbc17dc8df31d6f817f6a25b2, ext/aemu_postoffice
    # f9ac614f2962b7096beaf6d86bd00c727ce895a0, native/ppsspp/rewindbox-jit.patch 80be80a1... rebased cleanly onto
    # v2.0.1 Core/MemMap.cpp; native/ppsspp at ba87642d500e05b5eef34c34b29569355af0cb05): upgrades ppsspp_libretro
    # (55988316..., 13 630 744 B, LC_UUID 18000034-D99E-3D3D-B053-BD11927AE1C6, arm64, iOS 14.0.0, 26/26 retro+jit
    # exports incl. _rewindbox_libretro_jit_install, +6/-0 standard OpenGLES/libc++ undefined symbols vs 16679677717,
    # 0 forbidden imports, 0 warnings on patched files) and refreshes 49 LibretroSystem/PPSSPP assets; compared member
    # by member with 16679677717, all other 34 cores (incl. azahar 806cc3ad..., desmume d466d7e5..., mednafen_psx
    # 0cd5cd95..., mednafen_psx_hw 65b6e630..., mupen64plus_next 3caacc43...) and MoltenVK (199/251 files) are byte for
    # byte identical (only ppsspp_libretro, 49 LibretroSystem/PPSSPP assets, identity.json and
    # Libretro-Licenses/LIBRETRO_CORES.txt differ).
    17065661367: dict(run=49939570488, source='ba87642d500e05b5eef34c34b29569355af0cb05',
                      name='LibretroCores-ba87642d500e05b5eef34c34b29569355af0cb05', bytes=56702664,
                      sha256='9055f9f1cf4629259301724f256c4b2f6e235439daee3ba1fe54ec5566f7cfec',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw', 'mupen64plus_next', 'ppsspp')),
    # DeSmuME direct optimization lot from IPA 946 LiveDebug segment 1 (Mario Kart DS & Animal Crossing - Wild World
    # 10x 2560x1920, native/desmume at 89812fffb70fbc8c095fc63baafd97ac5f45bf92, patch 50e432bd..., 6 commits
    # be0a4933e..89812fffb) + all 5 other source-built cores preserved byte-identical to 17065661367 (azahar
    # 806cc3ad..., mednafen_psx 0cd5cd95..., mednafen_psx_hw 65b6e630..., mupen64plus_next 3caacc43..., ppsspp
    # 55988316...): batches SNDRetroFetchSamples per-scanline audio callbacks (~15,780/s -> ~60/s) into one
    # audio_batch_cb per frame (libretro.cpp); extends NEON RbCompose3DLineNEON and RbLine3DRecord to horizontal 3D
    # offset hofs != 0 (fixing the 44 FPS / engAd=13.37 ms scalar fallback on Mario Kart DS kart select), adds
    # per-line uniform window test & windowed RbLine3DRecord reuse, and skips dead dstLayerID writes when
    # !dstAnyBlendEnable or no layer follows 3D (GPU.cpp); streamlines NEON BGR555->RGB565 (6-op 4x-unrolled
    # shift-and-insert, 65536/65536 bit-exact) and avoids redundant expanded[] copy on changed lines in
    # SwapScreenNative (libretro.cpp); accelerates rb_cached.cpp with 256 KiB slab allocator, precomputed folded
    # sequential fetch cycles, split ARM/Thumb loops, and inline cycle-exact ARM/Thumb ALU & branch fast paths;
    # optimizes 3D SoftRasterizer (rasterize.{h,cpp}) with immediate NEON shifts, branchless parallel gather,
    # post-depth-rejection attr/color loads, SoftRasterizerTexture::IsAllOpaque() opaque MODULATE fast path,
    # O(1) ClearSliceIfPending + 64-byte NEON ClearUsingValues_Execute, and lazy depth/color loads in
    # _RbPostProcessLine4; 0 compiler errors and 0 warnings on modified lines in desmume-build.log;
    # desmume_libretro (37db10e4..., 5 135 832 B, LC_UUID 31A3BB98-06F0-36D3-9450-C2E51D6DA8B6, arm64, iOS 14.0.0,
    # 26/26 exports incl. _rewindbox_libretro_jit_install, 18/18 expectedStrings, 0 forbiddenImports, +0/-0
    # undefined symbols vs 17065661367); compared member by member with 17065661367, 248/251 files are byte for
    # byte identical (only desmume_libretro, identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ).
    17237366574: dict(run=50317076668, source='89812fffb70fbc8c095fc63baafd97ac5f45bf92',
                      name='LibretroCores-89812fffb70fbc8c095fc63baafd97ac5f45bf92', bytes=56739065,
                      sha256='f220b163f5f73f9b8ed0d34528102cc3a066c1d94454cf1f6712290fdee823ef',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw', 'mupen64plus_next', 'ppsspp')),
    # PPSSPP 2.0.2 (v2.0.2, hrydgard/ppsspp facf1f401c5fe1cf56c66463352c80ec1f2f7419, ext/aemu_postoffice
    # 530b83579ca555b8ed8a01b787207aadb4933dba, native/ppsspp/rewindbox-jit.patch 25a175f9... rebased cleanly onto
    # v2.0.2 Common/MemoryUtil.h; native/ppsspp at 7d7f7f7ea6290557afdfb14fdac3b0e6ff568e62): upgrades ppsspp_libretro
    # (2c69d6b6..., 13 647 168 B, LC_UUID 8C19A36F-4F9C-3F44-BFC4-F8D215D5A2E2, arm64, iOS 14.0.0, 26/26 retro+jit
    # exports incl. _rewindbox_libretro_jit_install, +0/-1 undefined symbols vs 17237366574, 0 forbidden imports,
    # 0 warnings on patched files) and refreshes 50 LibretroSystem/PPSSPP assets (adhoc-servers.json, compat.ini,
    # compatvr.ini, lang/*.ini); compared member by member with 17237366574, all other 34 cores (incl. azahar
    # 806cc3ad..., desmume 37db10e4..., mednafen_psx 0cd5cd95..., mednafen_psx_hw 65b6e630..., mupen64plus_next
    # 3caacc43...) and MoltenVK (198/251 files) are byte for byte identical (only ppsspp_libretro, 50
    # LibretroSystem/PPSSPP assets, identity.json and Libretro-Licenses/LIBRETRO_CORES.txt differ).
    17770056658: dict(run=51588286264, source='7d7f7f7ea6290557afdfb14fdac3b0e6ff568e62',
                      name='LibretroCores-7d7f7f7ea6290557afdfb14fdac3b0e6ff568e62', bytes=56763833,
                      sha256='34fd437e05806cf20eaa8139ebb49141c7e46382b0727e5e3a4e568218991797',
                      cores=('azahar', 'desmume', 'mednafen_psx', 'mednafen_psx_hw', 'mupen64plus_next', 'ppsspp')),
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def collection(spec):
    """The reviewed collection a libretro component retains, None for one from another route."""
    origin = spec['origin']
    if origin['workflow'] != ROUTE:
        return None
    entry = COLLECTIONS.get(origin['artifact'])
    require(entry is not None and all(origin[key] == entry[key] for key in ('run', 'source', 'name', 'bytes', 'sha256')),
            'Unreviewed libretro source collection: ' + str(origin['artifact']))
    return entry


def verify(spec, macho):
    """After retained_components.verify_libretro: the compiled cores of the unpacked collection are exactly the
    reviewed ones, each with its JIT interface record and install export. `macho` parses a Mach-O image."""
    entry = collection(spec)
    root = ROOT / spec['destination']
    identity = json.loads((root / 'identity.json').read_text())
    compiled = sorted(core['id'] for core in identity['cores'] if core.get('compiled'))
    require(compiled == sorted(entry['cores'] if entry else ()),
            'Libretro cores compiled from source differ from the reviewed collection: ' + repr(compiled))
    for core in identity['cores']:
        if not core.get('compiled'):
            continue
        require(core.get('jitInterface') == 1 and core.get('jitArenaBytes', 0) > 0,
                'A source-built libretro core lacks its JIT interface record: ' + core['id'])
        binary = root / 'Frameworks' / f"{core['id']}_libretro.framework" / f"{core['id']}_libretro"
        require(INSTALL_SYMBOL in macho(binary.read_bytes())['definedSymbols'],
                'Source-built libretro core without its JIT install export: ' + core['id'])
    return dict(sourceCollection=spec['origin']['artifact'] if entry else None, compiledCores=compiled)
