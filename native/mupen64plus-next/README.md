# Mupen64Plus-Next (8623e490) : dynarec ARM64 avec l'interface JIT de RewindBox

Cœur libretro [libretro/mupen64plus-libretro-nx@8623e490](https://github.com/libretro/mupen64plus-libretro-nx/tree/8623e490a8773fcb6c10f424cebbdb0ac44e88ea)
compilé depuis les sources pour iOS ARM64 avec son recompilateur dynamique ARM64 (`new_dynarec`) branché sur
l'interface JIT versionnée de RewindBox (`packages/libretro_internal_bridge/ios/Classes/RewindBoxLibretroJit.h`),
avec **dynarec activé par défaut** lorsque l'arène exécutable est prête et **repli automatique sur l'interpréteur en cache**
(`cached_interpreter`) dans le cas contraire.

## Ce que la compilation assemble

1. **Sources amont** (`source.json`) : `libretro/mupen64plus-libretro-nx` à la révision épinglée
   `8623e490a8773fcb6c10f424cebbdb0ac44e88ea`, vérifiée par SHA-256 pour chaque fichier modifié.
2. **Correctif** `arm64-jit-abi.patch` (36 fichiers), un `git diff` contre l'arbre amont.
3. **En-tête ABI** hors du correctif, copié par la compilation dans `rewindbox/RewindBoxLibretroJit.h`.

## Modes de CPU

| `mupen64plus-cpucore` | Moteur | Comportement RewindBox |
|---|---|---|
| `dynamic_recompiler` | `new_dynarec` ARM64 (arène 32 Mio double-mappée RX/RW) | **Par défaut** si l'interface JIT est installée et l'arène prête |
| `cached_interpreter` | Interpréteur en cache | **Secours automatique** sans interface JIT ou si l'allocation échoue |
| `pure_interpreter` | Interpréteur pur | Choix manuel utilisateur |

- Sans interface JIT (ou si l'allocation d'arène échoue), le catalogue impose `cached_interpreter` (`noJitOverrides`) **et** le cœur lui-même rétrograde `EMUMODE_DYNAREC` vers `EMUMODE_INTERPRETER` dans `run_r4300()` avant d'entrer dans `new_dynarec`.
- Journal au démarrage : `[rb-jit] mupen64plus installed=… wanted=… engine=…` (`dynarec`, `cached_interpreter` ou `pure_interpreter`, plus `fallback=no_jit|arena_alloc` en cas de repli interne).
- L'option est lue au démarrage du jeu (`update_variables(true)`).

## Ce que change le correctif

| Partie | Changement |
|---|---|
| ABI JIT & mémoire (`new_dynarec.c`, `new_dynarec.h`, `r4300_core.h`) | Exporte `rewindbox_libretro_jit_install` (vérifie version 1, `structBytes`, callbacks et capacité ≥ 32 Mio). Alloue un bloc unique de 32 Mio `(rx, rw)` conservé à travers les resets matériels (`new_dynarec_cleanup` ne fait ni `munmap` ni `mprotect`) et réinitialisé dans `retro_deinit()` (`rb_jit_session_reset`) pour éviter toute réutilisation d'arène d'une session précédente. Omet les ~34 Mio statiques de `extra_memory_buffer` en BSS. |
| Repli sécurisé (`r4300_core.c`, `libretro.c`) | Double ceinture de sécurité : `run_r4300()` vérifie `rb_jit_is_installed()` et `rb_jit_prepare_arena()` avant `new_dynarec_init()`/`new_dyna_start()`, rétrograde proprement en `EMUMODE_INTERPRETER` sinon, et émet `[rb-jit] mupen64plus …`. `mupen64plus-cpucore` vaut `EMUMODE_DYNAREC` par défaut si la variable est absente. Si l'utilisateur avait choisi `parallel` RSP dans une version antérieure, repli propre vers `cxd4` (LLE) ou `hle`. |
| ABI ARM64 Apple (`assem_arm64.h`, `assem_arm64.c`, `new_dynarec.c`) | Exclut `x18` (registre réservé plateforme Apple) et `x17` (scratch IP1 réservé aux trampolines de table de sauts) de tous les allocateurs (`IS_EXCLUDED_REG`, `CALLER_SAVED_REGS = 0x1ffff`, 27 registres généraux disponibles). Corrige le dépassement de boucle dans `genjmp()` (`sizeof(jump_table_symbols)/sizeof(jump_table_symbols[0])`). |
| Cache d'instructions RX (`assem_arm64.c`, `new_dynarec.c`) | Route `cache_flush()` vers `g_rb_jit.flush(rx, bytes)` (aucun `mrs ctr_el0`, `dc civac`, `ic ivau` ni `sys_icache_invalidate`). Corrige `do_clear_cache()` (vidage du bit 31 et borne `start + 4096`) et remet `needs_clear_cache` à zéro dans `new_dynarec_init()`. Corrige `arch_init()` pour vider la table de sauts via son adresse **RX** (`base_addr_rx`) au lieu de `__clear_cache(base_addr, …)`. |
| Assembleur Mach-O (`linkage_arm64.S`) | Adapte symboles (`_`), `.private_extern`, étiquettes locales (`L_D1`, `L_E1`), macro `movl` et chargements GOT (`@GOTPAGE`/`@GOTPAGEOFF`) de `_g_dev` et `_base_addr_rx` pour Clang Darwin ARM64. |
| Compilation iOS (`Makefile`, `Makefile.common`, `libpng/pngpriv.h`, `libzlib/zutil.h`) | `platform=ios-arm64 REWINDBOX_LIBRETRO_JIT=1` active `WITH_DYNAREC=aarch64` (sans `-DNO_ASM`), corrige `CC`/`CXX`/`CC_AS` avec `IPHONEMINVER=-miphoneos-version-min=14.0`, utilise `strings -a` pour `asm_defines`, désactive `HAVE_PARALLEL_RSP` (qui utilise GNU Lightning LGPL-3.0 et `mprotect PROT_EXEC`, tout en conservant GLideN64, Angrylion, ParaLLEl-RDP, HLE RSP et CXD4 LLE RSP), n'embarque pas `custom/ios/compat.c`, et garde les gardes classiques `TARGET_OS_MAC` hors `__APPLE__` dans `libpng`/`libzlib` (SDK Xcode 26 : `<math.h>` au lieu de `<fp.h>`, pas de redéfinition de `fdopen`). Licence conservée en **GPLv2**. |
| Optimisations GLideN64, `glsm` & audio (`FrameBuffer.*`, `PostProcessor.*`, `ColorBufferToRDRAM.cpp`, `ColorBufferReader.cpp`, `CRC_OPT.cpp`, `opengl_ColorBufferReaderWithPixelBuffer.*`, `opengl_BufferManipulationObjectFactory.cpp`, `mupen64plus_DisplayWindow.cpp`, `opengl_TextureManipulationObjectFactory.cpp`, `opengl_UnbufferedDrawer.*`, `Textures.*`, `glsl_CombinerProgramBuilderAccurate.cpp`, `glsl_CombinerProgramUniformFactoryAccurate.cpp`, `glsl_ShaderStorage.h`, `glsm.c`, `SoftwareRender.cpp`, `DepthBufferRender.cpp`, `audio_backend_libretro.c`) | Bypass dynamique du FBO Overscan quand le rognage actif est nul ; fusion de `GammaCorrectionShader` dans `FrameBufferList::renderBuffer()` lorsque FXAA est inactif (évite le FBO intermédiaire 13,3 Mo VRAM et une passe plein écran) ; scan NEON ARM64 + sortie anticipée dans `FrameBuffer::isValid()` (`m_RdramCopy` et `m_cleared`) ; fences non bloquantes par PBO dans `ColorBufferReaderWithPixelBuffer` ; `memcpy` contigu dans `ColorBufferReader` ; chemins rapides NEON ARM64 dans `ColorBufferToRDRAM` (`RGBA16`/`RGBA32`) ; suppression de `glGetError()` par blit en release ; `glInvalidateFramebuffer` profondeur/stencil sur le FBO par défaut avant swap (TBDR Apple) ; chemin rapide matériel `textureLod` (`uFastTex` + `uTexInvSize`) dans `CombinerProgramBuilderAccurate` pour les textures 2D normales dont les modes clamp/wrap/mirror correspondent exactement à OpenGL ES 3.0 (synchronisation filtre/wrap via `Textures.cpp`, version cache shader `0x3C`, repli `clampWrapMirror`/`wrap2D` sans division via `uTexInvWrap`/`uTexInvSize` et gardes cohérentes) ; correction du garde obsolète `!defined(IOS)` dans `SetTexParameters` (GLES 3.0 gère NPOT `GL_REPEAT`/`GL_MIRRORED_REPEAT` + cache unifié sans `glTexParameteri` redondant) ; retour à `UnbufferedDrawer` sans `GL_EXT_buffer_storage` (évite `glMapBufferRange`/`_convertFromSPVertex` par draw sur iOS) + cache `DrawMode` ; `glsm.c` : cache uniforme compact (128 emplacements), table FBO bornée, suppression de 17 appels `GLSM_CTL_IMM_VBO_DRAW` morts et de `bindFBO` prématuré dans `rglActiveTexture`/`rglBindTexture` ; regroupement de `CRC_CalculatePalette` en un seul appel `XXH3_64bits_withSeed` ; projection/clipping sans allocations par draw dans `SoftwareRender` ; encodage profondeur 14 bits ALU `encodeDepth14` (`__builtin_clz`) + variables locales + scanlines par paires dans `DepthBufferRender` ; permutation 16 bits par rotation `uint32_t` dans `audio_backend_libretro.c`. |
| Optimisations dynarec ARM64 (`assem_arm64.c`, `new_dynarec.c`) | Liaison inter-blocs activée pour les branches conditionnelles `B.cond` (±1 Mio) en plus de `B` (±128 Mio) ; conversions flottant→entier `cvt_w_s`, `cvt_l_s`, `cvt_w_d`, `cvt_l_d` générées en ligne via `FRINTI` + `FCVTZS` au lieu d'un appel C interprété. |

## Collection vérifiée

- **Collection `16460594543`** ([run 48658589200](https://github.com/TarbleFR/RewindBox/actions/runs/48658589200), commit source `b50c0c4b8af31f7cf255c04e9d869c501613d3c3`, `56 625 051` o, SHA-256 `22b56e6972ead214c23c11d87e7db160e36ff0752f14ff05623ced720fc246c3`) :
  - `mupen64plus_next_libretro` : `5 984 576` o, SHA-256 `2baadf939491640becf278d2e3d683329eb9b5dfb8573ce7e8882ced1f440700`, `arm64`, iOS `14.0.0`, `jitInterface=1`, `jitArenaBytes=33554432`.
  - Réduction vérifiée Mach-O du segment `__DATA` : `138 346 496` o (`131,94 Mio`) → `53 493 760` o (`51,02 Mio`), soit **`-84 852 736` o (`-80,92 Mio`)** de BSS grâce au cache uniforme compact et à la table FBO bornée de `glsm.c`.
  - Intégrité : `248/251` fichiers identiques octet par octet à `16459159825` (les 5 autres cœurs source sont préservés à l'identique), `verify_libretro`, `libretro_source_collections.verify()` et `test/libretro_core_options_test.py --cores` verts sur les 35 binaires.
  - **Statut iPhone** : livré et testé dans **IPA 912** (capture LiveDebug segment 5, *Super Smash Bros.* PAL `1920×1440` MetalFX ON, `0` défaut visuel observé sur 5/5 clips). Le lot C3 (chemin matériel `textureLod` + correction `SetTexParameters` iOS GLES 3.0 + retour `UnbufferedDrawer` + nettoyage `glsm.c`) est en cours de compilation CI ; ses gains sur iPhone sont **non mesurés**.
