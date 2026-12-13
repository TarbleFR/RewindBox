# MeloNX Native Apple Metal Backend — Architecture Phase 0–1

## Objectif & invariant produit

- **MoltenVK reste le moteur graphique par défaut (`"vulkan"`) ET le secours automatique garanti.**
- Le choix **`"metal"`** (`"Metal (experimental)"`) est explicitement opt-in par jeu.
- En **Phase 0–1**, lorsque `"metal"` est sélectionné :
  1. L'engine initialise le RHI Metal natif (`RewindBoxMetalRhi`) via C-ABI et `DirectPInvoke`, vérifie l'ABI, sonde `MTLDevice`, `CAMetalLayer`, le zéro-copie unifié aligné 16 Kio (`MTLStorageModeShared` / `newBufferWithBytesNoCopy`), l'allocateur `MTLHeap` par classe de taille, et la prise en charge `MTLStorageModeMemoryless` sur cibles de rendu transitoires.
  2. La télémétrie matérielle et mémoire est journalisée (`[MeloNX:core] stage="metalRhi"`).
  3. Comme la chaîne de rendu/shaders Metal complète appartient aux Phases 2–4 (`IsFullRenderReady == false`), `CreateRenderer` libère proprement la sonde et **bascule automatiquement en secours sur MoltenVK (`VulkanRenderer`)** sans jamais bloquer ni casser le lancement.

## Arborescence Phase 0–1

- `native/melonx_metal/rhi/include/melonx_metal_rhi.h` : contrat C99/C++20 plat (`RBX_METAL_RHI_ABI_VERSION = 1`), handles opaques `uint64_t`, structs POD sans padding ambigu.
- `native/melonx_metal/rhi/src/rbx_metal_internal.h` : état interne thread-safe (`std::mutex`), tables générationnelles de buffers/textures, pools `MTLHeap` par classe de taille.
- `native/melonx_metal/rhi/src/rbx_metal_device.mm` : initialisation `MTLDevice` / `MTLCommandQueue`, détection capacités GPU Apple Silicon / iOS 18+ (`MTLResidencySet`, `MTLStorageModeMemoryless`, ASTC), sonde live 16 Kio no-copy, attachement `CAMetalLayer` et clear-probe.
- `native/melonx_metal/rhi/src/rbx_metal_memory.mm` : allocateur `MTLHeap` (`SmallSharedBuffer <= 512 KiB`, `SmallPrivateTexture <= 256 KiB`, `CompressedPrivateTexture <= 1 MiB`), zéro-copie unifié 16 Kio avec callback de libération pour `MemoryBlock.UnpinRange`, promotion automatique `MTLStorageModeMemoryless`, transferts GPU/staging et trim sous pression.
- `native/melonx_metal/rhi/src/rbx_metal_telemetry.mm` : métriques `MTLDevice.currentAllocatedSize`, pic alloué, mémoire virtuelle économisée en `Memoryless` et résumé formaté.
- `native/melonx_metal/managed/` : couche C# managée `Ryujinx.Library.Metal` liée statiquement à `RewindBoxMetalRhi` via `DirectPInvoke` (`libRewindBoxMetalRhi.a`, `-fvisibility=hidden`, zéro nouveau `.framework` à signer).
- `native/melonx_metal/tests/rbx_metal_rhi_probe.mm` : sonde exécutable sur le GPU Metal réel du runner `macos-26`.

## Matrice de réutilisation des 335 adaptateurs RewindBox

- **74 adaptateurs non graphiques** (JIT, HLE, Audio Apple + `libopus`, Donors, GC/LOH, `sched_yield`, cycle de vie session) : **hérités à 100 % sans modification**.
- **90 adaptateurs GPU/GAL/Shader/Mémoire** (`TextureCache`, `BufferCache`, `ShaderCache`, `MemoryBlock` range-pinning, `SpirvNanScrub` Hogwarts, copies DMA Hogwarts, `HostFrameConstraint`, `RenderWakeBatching`, `ArrayBindDedup`, etc.) : **hérités automatiquement** via `IRenderer` / `ThreadedRenderer`.
- **57 adaptateurs mixtes `Vulkan+Gpu`** : la logique côté `Ryujinx.Graphics.Gpu` / `GAL` est héritée ; les politiques backend spécifiques seront exposées sur une interface commune au fur et à mesure des Phases 2–4.
- **114 adaptateurs `Vulkan_only`** : ~75 deviennent sans objet sous Metal (pools de descripteurs Vulkan, `VkPipelineCache` 240 Mio, contournements MoltenVK) et ~39 principes d'optimisation (unifié 16 Kio zéro-copie, pools `MTLHeap` + trim sur `HostMemoryBudget`, attachments `Memoryless` TBDR, isolation Demand vs Worker shaders, bindless Tier 2 + `MTLResidencySet`, télémétrie homogène) sont portés nativement dès la Phase 1 et dans les Phases 2–3.

## Compilation & CI

- **Contrôle rapide macOS / iOS** : `.github/workflows/melonx-metal-rhi-checks.yml` (contrats C/C#/UI + sonde exécutée sur GPU macOS + cross-compilation statique `libRewindBoxMetalRhi.a` pour `iphoneos` arm64 et `iphonesimulator` arm64).
- **Intégration moteur NativeAOT** : `build-utils/melonx/adapt_metal_rhi_foundation.py` + `build-utils/melonx/prepare_embedded.py` + `build-utils/melonx/build_core.sh` (`REWINDBOX_METAL_RHI_ROOT`).

## Feuille de route Phases 2–5 (hors périmètre Phase 0–1)

- **Phase 2** : Traduction shaders (`Ryujinx.Graphics.Shader` → MSL + `MTLBinaryArchive` + `MTLFunctionConstantValues` + compilation asynchrone sans gel).
- **Phase 3** : Encodage direct `MTLRenderCommandEncoder` / `MTLComputeCommandEncoder`, bindings directs sans `descriptor pool buffers`, bindless `MTLArgumentEncoder` Tier 2 + `MTLResidencySet`.
- **Phase 4** : Parité Switch (Geometry/Tessellation compute, Transform Feedback, ASTC natif, BCn compute, requêtes occlusion).
- **Phase 5** : Comparaison A/B stricte sur iPhone (RAM `footprintBytes`, `deviceAvailablePercent`, FPS natifs, p95/p99, gels) avant toute activation par défaut.
