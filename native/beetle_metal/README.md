# BeetleMetalCore — Native Apple Metal 4 PlayStation Engine for RewindBox

`BeetleMetalCore.framework` est le moteur PlayStation 1 natif Apple Metal 4 autonome de RewindBox (avec repli automatique Metal 3 sur iOS 18–25), construit sur la base de Beetle PSX (`10e4b0c6ceae20daa65ddf436a4445dddd0982d2`, cherry-pick `ed9dabc61813f51ad30a678f5746362c8dde8b9d` + correctifs validés du Lot 30 `native/beetle-psx/lightrec-jit-abi.patch`), **sans aucune dépendance à Vulkan, MoltenVK, OpenGL ou au runtime Libretro**.

## Architecture modulaire

- **ABI C versionnée (MIT)** : [`packages/beetle_metal_internal_bridge/ios/Classes/BeetleMetalCoreABI.h`](../../packages/beetle_metal_internal_bridge/ios/Classes/BeetleMetalCoreABI.h) — unique symbole exporté `_NeoBeetleMetal_GetAPI`.
- **Façade cœur PS1 + Lightrec JIT** : [`native/beetle_metal/core/BeetleMetalCore.mm`](core/BeetleMetalCore.mm) — préserve Lightrec ARM64 16 Mio RW/RX (via `LibretroJITHelper.appex`, zéro `vm_protect`/`mach_vm_protect` dans le cœur), le correctif SMC, le repli interpréteur propre, les optimisations CPU/GTE/SPU du Lot 30, PGXP, M3U multi-disques, cartes mémoire, savestates compatibles Beetle PSX HW/SW, cheats et RAM RetroAchievements.
- **Renderer Metal 4 / Metal 3 PS1** : [`native/beetle_metal/rhi_metal/rhi_lib_metal.mm`](rhi_metal/rhi_lib_metal.mm) + [`native/beetle_metal/rhi_metal/mtl4_context.h`](rhi_metal/mtl4_context.h) + [`native/beetle_metal/shaders/psx_vram_raster.metal`](shaders/psx_vram_raster.metal) :
  - VRAM logique 1024×512 `R16Uint` sur `MTLBuffer` `MTLStorageModeShared` (UMA zéro copie CPU↔GPU sur Apple Silicon).
  - Surfaces haute résolution compactes (`MetalVramSurface` par zone de dessin active, ×1, ×1.25, ×1.5, ×1.75, ×2, ×4, ×8, ×16) avec attachement profondeur `MTLStorageModeMemoryless` (0 octet RAM physique sur TBDR).
  - Fusion `GP0(02h)` → `MTLLoadActionClear` + élision prouvée de `mask_test` (Lot 30).
  - Fast-path `[[early_fragment_tests]]` sans `discard` ni lecture framebuffer pour les primitives opaques vérifiées par classification CPU CLUT/VRAM (HSR matériel Apple Silicon).
  - **Tile Memory Programmable Blending (`[[color(0)]]`)** sur Apple Silicon : évaluation exacte du mask bit et semi-transparence par texel STP (modes Average, Add, Sub, Add/4) en une seule passe sans rupture d'encodeur.
  - Shaders précompilés dans `default.metallib` + `MTLBinaryArchive` persistant + préchauffage asynchrone des PSO.
  - Intégration directe du tracker de textures HD Beetle `rhi/rhi_tt.c` via la vtable Metal `TTGpuBackend` (dump et remplacement 100 % compatibles avec les packs Beetle PSX HW existants dans `Documents/Libretro/Saves/Beetle PSX HW`).
- **Présentation, filtres, SMAA, FSR 1, HDR & MetalFX** : [`native/beetle_metal/presentation/mtl_presentation.mm`](presentation/mtl_presentation.mm) + [`native/beetle_metal/shaders/psx_post_filters.metal`](shaders/psx_post_filters.metal) :
  - 7 filtres de textures : Nearest, Bilinéaire (CLUT-safe), 3-Point, SABR (5-tap), xBR, xBRZ, JINC2.
  - Post-traitement : AMD FidelityFX FSR 1 (EASU + RCAS, MIT), CAS, FXAA, Anime4K, CRT rétro.
  - SMAA 3 passes complet (tables MIT officielles `AreaTex.h` / `SearchTex.h` de Jimenez et al. 2013) : Off / Low / Medium / High / Ultra, préservation Pixel-Art, seuil adaptatif, espace linéaire, seuil réglable.
  - Étalonnage couleur complet (exposition, luminosité, contraste, gamma, saturation, vibrance, température, netteté, bloom + rayon, vignettage + rayon, shadow lift, highlight roll-off) et sortie HDR/EDR (`RGBA16Float` Extended Linear sRGB).
  - Intégration du hook `NeoSlangRenderer` (`packages/neo_shader_kit`) pour les shaders Libretro Slang existants sur Metal.
  - **MetalFX Spatial (`MTLFXSpatialScaler`, iOS 16+)** pris en charge nativement.
  - **MetalFX Temporal (`MTLFXTemporalScaler`) volontairement non simulé** : la PS1 ne possède ni matrice caméra, ni vrai Z-buffer matériel, ni vecteurs de mouvement réels ; injecter des vecteurs nuls dégraderait la qualité sans véritable reconstruction temporelle.
  - **Interpolation d'images (désactivée par défaut)** : backends opt-in `MTLFXFrameInterpolator` et `VTLowLatencyFrameInterpolation` (iOS 26+), gardés par détection de changement de scène (SAD luma 16×16), détection d'images dupliquées, contournement FMV 24bpp, garde thermique (`>= Serious`) et garde de budget GPU (`> 80 %`).
- **Audio natif CoreAudio** : [`native/beetle_metal/audio/core_audio_sink.mm`](audio/core_audio_sink.mm) (RemoteIO 44100 Hz stéréo S16 sur anneau SPSC sans verrou).
- **Upscale Studio hors-jeu (MetalFX + Core ML)** : [`packages/beetle_metal_internal_bridge/ios/Classes/BeetleMetalUpscaleStudio.mm`](../../packages/beetle_metal_internal_bridge/ios/Classes/BeetleMetalUpscaleStudio.mm) — scan des textures dumpées, import et compilation sur appareil de modèles `.mlmodel` / `.mlmodelc` / `.mlpackage` fournis par l'utilisateur, aperçu avant/après, traitement par lots résumable avec manifeste de cache persistant, écriture directe dans `Documents/Libretro/Saves/Beetle PSX HW/<jeu>-texture-replacements/`.

## Coexistence et compteurs de performance

Beetle Metal coexiste avec **Beetle PSX HW (Vulkan)** et **Beetle PSX (Logiciel)** sans jamais basculer silencieusement entre moteurs. Les compteurs HUD et LiveDebug (`Documents/Diagnostics/PS1/BeetleMetal/session.log`) séparent strictement :
- `native_fps` : images PS1 uniques réellement rendues,
- `presented_fps` : drawables effectivement présentés au `CAMetalLayer`,
- `duplicated_fps` : images répétées sans nouvelle écriture GPU,
- `interpolated_fps` : images synthétiques émises par le backend d'interpolation (0 par défaut).

## Protocole de validation physique A/B sur iPhone 16 Pro Max (LiveDebug)

Les performances physiques sur appareil sont **non mesurées** tant qu'une IPA autorisée intégrant `BeetleMetalCore.framework` n'a pas été testée via LiveDebug :
1. Scènes identiques à réglages comparables (ex. Crash Bandicoot PAL ×16 + JIT, Crash Bandicoot PAL ×16 interpréteur, scène 2D/UI avec mask bit et semi-transparence, FMV 24bpp MDEC, jeu PGXP).
2. Comparer `Beetle PSX HW (Vulkan/MoltenVK)` vs `BeetleMetalCore (Metal 4 / Metal 3)` sur : `native_fps`, `presented_fps`, `emulation_speed_pct`, `p50/p95/p99`, `cpu_ms`, `gpu_ms`, `gpu_wait_ms`, `ram_mb` et `thermal_state`.
3. Comparer la fidélité visuelle face au mode de référence logiciel (`rendererMode = 1`) sur transparences STP, mask bit, dithering, PGXP et packs HD.

## Licences et attributions

Voir [`assets/legal/beetle_metal/LICENSE.txt`](../../assets/legal/beetle_metal/LICENSE.txt) et [`assets/legal/RewindBox-MODIFICATIONS.md`](../../assets/legal/RewindBox-MODIFICATIONS.md).
