# Banc de travail Beetle PSX HW (×16) — RewindBox

Banc déterministe sur Linux (lavapipe), dérivé de [`tools/azahar_bench`](../azahar_bench) : il compte le
travail Vulkan du cœur `mednafen_psx_hw` (charges/stockages des pièces jointes tels que MoltenVK 1.2.8 les
exécute, copies, passes, échantillons ombrés, images créées, mémoire Vulkan vivante) et modélise la remise
Vulkan → Metal de RewindBox (`LibretroVulkanRenderer.m`, paramètres lus dans la source par
[`host_model.py`](host_model.py)). **Rien n'est chronométré** : la projection A18 Pro (45 Go/s utiles,
0,015 ms par passe, constantes figées le 30 novembre 2026 pour Azahar) ordonne des candidats, elle ne mesure
pas un iPhone.

- `psx/` : cinq programmes PS1 écrits ici et chargés comme BIOS de remplacement (jamais un BIOS de console) :
  `1` scène 3D double tampon 320×240, `2` 2D (sprites, envois CPU→VRAM par image), `3` rendu vers texture,
  copie VRAM→VRAM et relecture de l'image précédente, `4` vidéo 24 bits envoyée à chaque image, `5` 640×480
  entrelacé. `build_bios.sh N sortie.bin` (paquet Ubuntu `gcc-mipsel-linux-gnu`).
- `rbharness.cpp` : frontal libretro minimal (défauts des options déclarées, `retro_get_system_av_info` après
  le chargement comme RewindBox), compteurs, modèle de remise, `frames.tsv` (empreinte brute et RGB888 de
  chaque image, son). Profondeur transitoire = `MTLStorageModeMemoryless` comme sur iPhone (aucune mémoire,
  aucun chargement/stockage) ; zone partielle = chargement **et** stockage (MoltenVK `getMTLStoreAction`).
- `suite.sh CORE RUNDIR WLDIR` : ×16 (5 charges), ×1 (5), ×4 (2). `score.py BASE CAND` : métrique
  `proj16_ms` (moyenne ×16) et garde-fous (images RGB et son identiques à chaque image, échantillons ombrés,
  mémoire ×16, coût ×1). `RBH_POISON=1` : contrôle adverse des chargements évités.

Limites : lavapipe n'est pas un GPU Apple ; le terme ALU de la projection Azahar est exclu (compte statique
des ubershaders à constantes de spécialisation de Beetle, surestimé) et remplacé par le garde-fou
`shaded_ms` ; la création d'une `MTLTexture` par `vkCreateImage` (MoltenVK sans tas) est comptée
(`images_created`) mais pas projetée ; FPS, énergie, chauffe et mémoire réelle sur iPhone non mesurés.

Compilation (exemple) :

```sh
clang++ -std=c++20 -O2 -I<beetle>/libretro-common/include -o rbharness rbharness.cpp -ldl -lpthread
make -C <beetle> HAVE_VULKAN=1 HAVE_LIGHTREC=1 THREADED_RECOMPILER=1   # Linux x86-64
for w in 1 2 3 4 5; do psx/build_bios.sh $w wl/w$w.bin; done
BB_HARNESS=./rbharness ./suite.sh <beetle>/mednafen_psx_hw_libretro.so runs/base wl
```
