# MeloNX Native Apple Metal Backend — Architecture Phases 0–4

## Objectif & invariant produit

- **MoltenVK reste le moteur graphique par défaut (`"vulkan"`) ET le secours automatique garanti.**
- Le choix **`"metal"`** (`"Metal (experimental)"`) est explicitement opt-in par jeu.
- Lorsque `"metal"` est sélectionné :
  1. `CreateRenderer` initialise le RHI Metal natif (`RewindBoxMetalRhi`, ABI v2, `74` fonctions C-ABI via `DirectPInvoke`) et construit `MetalRenderer` (`IsFullRenderReady == true`).
  2. La télémétrie matérielle et mémoire est journalisée (`[MeloNX:core] stage="metalRhi"`).
  3. **En cas d'échec d'initialisation Metal** (ABI incompatible, absence de `MTLDevice` / `CAMetalLayer`, échec pipeline ou erreur native), `CreateRenderer` libère proprement les ressources et **bascule automatiquement en secours sur MoltenVK (`VulkanRenderer`)** sans jamais bloquer ni casser le lancement.

## Arborescence Phases 0–4

### Couche C/ObjC++ native (`native/melonx_metal/rhi/`)
- `include/melonx_metal_rhi.h` : contrat C99/C++20 plat (`RBX_METAL_RHI_ABI_VERSION = 2u`), 105 formats pixels, 50 formats vertex, 17 structs POD vérifiées par `static_assert(sizeof(...))`, 74 fonctions C-ABI à handles opaques `uint64_t`.
- `src/rbx_metal_internal.h` : contexte thread-safe (`std::mutex`), tables générationnelles, pools `MTLHeap`, suivi `MTLBinaryArchive` et compteurs télémétriques.
- `src/rbx_metal_device.mm` : initialisation `MTLDevice` / `MTLCommandQueue`, détection Apple GPU Family (`Apple1`–`Apple9`), `MTLResidencySet`, `MTLStorageModeMemoryless`, ASTC, sonde live 16 Kio no-copy, shaders blit internes MSL et gestion `CAMetalLayer`.
- `src/rbx_metal_memory.mm` : allocateur `MTLHeap` par classe (`SmallSharedBuffer <= 512 KiB`, `SmallPrivateTexture <= 256 KiB`, `AstcPrivateTexture <= 1 MiB`), zéro-copie unifié 16 Kio avec callback de libération pour `MemoryBlock.UnpinRange`, cibles `MTLStorageModeMemoryless` TBDR, transferts blit/staging et trim sous pression.
- `src/rbx_metal_shader.mm` : traduction SPIR-V → MSL via Khronos `SPIRV-Cross` épinglé (`6c09849fe88c48eaed08413aa022aaa136a3a057`, tarball SHA-256 `b81b9956289950570953738e666a031ca32ff64e4fc925eba89f227c42109518`, isolation namespace `-DSPIRV_CROSS_NAMESPACE_OVERRIDE=rbx_spirv_cross`), `MTLBinaryArchive`, `MTLFunctionConstantValues`, `MTLMathModeSafe` sur demande (`precise_math`), et pipelines rendu/compute.
- `src/rbx_metal_bindless.mm` : tableaux de textures/images (`MTLArgumentEncoder` / buffers d'arguments), handles bindless et résidence `MTLResidencySet`.
- `src/rbx_metal_command.mm` : encodage direct `MTLRenderCommandEncoder` / `MTLComputeCommandEncoder` / `MTLBlitCommandEncoder`, état dynamique (viewport, scissor, depth/stencil, blend, cull), requêtes d'occlusion (`MTLVisibilityResultModeCounting` persistées sur début de passe), barrières mémoire/texture.
- `src/rbx_metal_present.mm` : blit swapchain vers `CAMetalDrawable`, synchronisation `MTLSharedEvent` et horodatage `addPresentedHandler:` / `presentDrawable:atTime:` (gardé sous `#if !TARGET_OS_SIMULATOR`).
- `src/rbx_metal_telemetry.mm` : métriques `MTLDevice.currentAllocatedSize`, pic alloué, économie `Memoryless`, compteurs `MTLBinaryArchive` hits/misses, draws/compute/presents/trims.
- `spirv-cross-LICENSE.txt` : licence Apache 2.0 / MIT de `SPIRV-Cross`.

### Couche C# managée (`native/melonx_metal/managed/`, 14 fichiers)
- `MetalRhiNative.cs` (`74` P/Invokes `DirectPInvoke`), `MetalCapabilities.cs`, `MetalFormatTable.cs`, `MetalBuffer.cs`, `MetalTexture.cs` (`MetalTexture` + `MetalTextureBuffer`), `MetalMemoryAllocator.cs`, `MetalSampler.cs`, `MetalResourceArrays.cs` (`MetalTextureArray`, `MetalImageArray`), `MetalCounterEvent.cs`, `MetalShaderProgram.cs` (`MetalCompileScheduler`, `MetalShaderCache`, `MetalProgram`), `MetalWindow.cs`, `MetalPipeline.cs`, `MetalRenderer.cs`, `MetalRendererFoundation.cs` (`IsFullRenderReady => true`, `TryCreateRenderer`).

### Sonde GPU & Validation
- `native/melonx_metal/tests/rbx_metal_rhi_probe.mm` : sonde exécutable sur GPU macOS réel (VS fullscreen triangle `gl_PerVertex`, FS couleur unie, CS SSBO 64 uints, `MTLBinaryArchive`, lecture retour CPU).
- `test/melonx_metal_rhi_contract_test.py` : contrat statique C-ABI / C# / localisations / défaut et repli MoltenVK.

## Matrice de réutilisation des adaptateurs RewindBox

- **Adaptateurs non graphiques** (JIT, HLE, Audio Apple + `libopus`, Donors, GC/LOH, `sched_yield`, cycle de vie session) : **hérités à 100 % sans modification**.
- **Adaptateurs GPU/GAL/Shader/Mémoire** (`TextureCache`, `BufferCache`, `ShaderCache`, `MemoryBlock` range-pinning, `SpirvNanScrub`, copies DMA, `HostFrameConstraint`, `RenderWakeBatching`, `ArrayBindDedup`, etc.) : **hérités automatiquement** via `IRenderer` / `ThreadedRenderer`.
- **Politiques unifiées / cycle de vie** (`Library.cs`, `WindowBase.cs`, `CancelCompilesAtGuestStop`, `BeginTeardown`, trim mémoire sur `HostMemoryBudget`) : relayées vers `MetalRenderer` dans `adapt_metal_rhi_foundation.py`.
- **Contournements strictement `Vulkan_only`** (pools de descripteurs Vulkan, `VkPipelineCache`) : contournés nativement par les pools `MTLHeap`, `MTLBinaryArchive` et l'encodage Metal direct.

## Compilation & CI

- **Contrôle rapide macOS / iOS** : `.github/workflows/melonx-metal-rhi-checks.yml` (contrats Python + `SPIRV-Cross` épinglé + sonde GPU macOS Phases 0–4 + archives statiques 13 objets `libRewindBoxMetalRhi.a` pour `iphoneos` arm64 et `iphonesimulator` arm64 avec symboles cachés + compilation `.NET 10` de `Ryujinx.Library.csproj`). Dernier run vert : `49175258716` (`a66d2366a`).
- **Intégration moteur NativeAOT** : `build-utils/melonx/adapt_metal_rhi_foundation.py` + `build-utils/melonx/prepare_embedded.py` + `build-utils/melonx/build_core.sh` via `.github/workflows/melonx-core.yml` (`[melonx-dma-core]`). Dernier run vert : `49175258695` (`a66d2366a`, `13 min 08 s` : `ios-arm64` + `iossimulator-arm64` NativeAOT + `47` exports ABI + 2 sessions smoke simulateur ARM64, artefact `16702496336` `104 636 459` o).
- **État sur iPhone physique : non mesuré.** Aucune IPA privée/publique ni mesure A18 Pro (FPS natifs, frametimes, RAM, thermique) n'est revendiquée à ce stade ; comparaison A/B requise avant toute promotion par défaut.
