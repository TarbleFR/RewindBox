# Azahar 2127.0-rc5 avec le JIT de RewindBox

> **4 décembre 2026 — historique.** Les anciens temps projetés A18 Pro (proj_ms, WEIGHTED_PROJ_MS, proj16_ms) sont retirés comme métriques de décision, non mesurés. Les harnais host conservés contrôlent les images, l'audio et des compteurs de travail, jamais les FPS ou les watts Apple. Toute nouvelle expérience de performance utilise [AGENTS.md §6](../../AGENTS.md#6-autoresearch--évaluation-physique-tous-les-moteurs) et [l'évaluateur A18 Pro](../../tools/autoresearch_a18pro.py).

Correctif `rewindbox-jit.patch` (93 fichiers, +13569/−1861) appliqué à la source officielle 2127.0-rc5, révision `6f293a24`
(tête de `master` au 21 novembre 2026).

- **Source.** Archive « unified source » de la release, avec tous les sous-modules, vérifiée par son SHA-256 :
  `09a441d9…79cb7`, 43 174 580 octets, identique au fichier `.sha256sum` publié.
- **Compilation.** Même recette que l'amont (`.github/workflows/libretro.yml`, job `libretro-ios`), par
  `build-utils/libretro_source_cores.py`, appelé par le job `source-cores` de
  `.github/workflows/libretro-cores.yml`.
- **Licence.** GPL-3.0-or-later. dynarmic est sous 0BSD, oaknut sous MIT, l'en-tête ABI sous MIT. Les fichiers
  modifiés sont ceux du correctif (GPLv3 § 5).

## Version choisie

Décision du mainteneur, 23 novembre 2026 : « la dernière version d'Azahar sans attendre ». Le correctif, écrit
d'abord pour 2127.0-alpha1 (`5f3306d1`), a été régénéré sur la rc5 :
- il s'appliquait déjà sans conflit (seulement des décalages de lignes) ;
- son contenu est identique, hors positions des blocs et lignes d'index ;
- sur les 17 fichiers, seuls `citra_libretro.cpp`, `settings.h` et `shader_jit_a64_compiler.cpp` avaient changé en
  amont, sans recouvrement avec le correctif ;
- dynarmic et oaknut n'ont pas bougé.

Apports de l'amont entre alpha1 et rc5 qui atteignent le cœur libretro (94 commits, la plupart pour Android et Qt) :
- **performances :**
  - JIT de shaders AArch64 plus efficace (écritures masquées, #2597) ;
  - travail GPU limité aux images du jeu (#2755) ;
  - sources de latence (#2700) ;
  - réglage de l'avance sur le GPU (#2793, désactivé par défaut) ;
- **précision :**
  - GSP (#2678), son CSND (#2680) ;
  - interpréteur Thumb (#2710) ;
  - états de sauvegarde avec modules LLE (#2730) ;
  - limite de temps CPU, services boss et nwm, cache de textures, proctex Vulkan ;
- **nouveautés :**
  - MSAA (#2053), sans option libretro ;
  - ROM groupées `.bcci`/`.bcxi` dans les extensions du cœur ;
  - plugins v3, signature des contenus chiffrés.

**États de sauvegarde.** `System::LoadStateBuffer` refuse un état créé par une autre révision. Les états faits avec
Azahar 2127.0-alpha1 ne se chargent donc plus. Les sauvegardes internes des jeux ne sont pas concernées.

## Ce que change le correctif

- **oaknut** (`code_block.hpp`). Allocateur externe facultatif : `ptr()` est la vue R|X de l'arène RewindBox,
  `wptr()` son alias RW. `protect`/`unprotect` ne font plus rien et `invalidate` passe par le `flush` de l'ABI.
  Sans l'allocateur, le comportement est inchangé.
- **dynarmic.**
  - Les générateurs sont construits avec `(mem.wptr(), mem.ptr())`, dans `address_space.cpp` et les deux
    générateurs de liens.
  - Le spin-lock, auparavant compilé à la volée au chargement dans un bloc mappé par `mmap`, devient de
    l'assembleur précompilé.
  - Sur iOS, gestionnaire d'exceptions générique : l'arrière-plan Mach prenait le port d'exceptions de tout le
    processus.
- **`rewindbox_jit.{h,cpp}`** (nouveaux, compilés seulement sous `IOS`).
  - `rewindbox_libretro_jit_install` vérifie version, taille, page et capacité, puis fait un seul `allocate`.
  - Un allocateur interne de premier ajustement découpe l'arène :
    - jusqu'à 32 Mio par cache d'application ;
    - 2 Mio par cache inactif ;
    - 16 Mio pour le JIT de shaders PICA.
  - Libération à `retro_deinit`.
- **`core_settings.cpp`.**
  - Les options `citra_use_cpu_jit` et `citra_use_shader_jit` sont déclarées sur iOS.
  - `ApplyJitPlan()` active le JIT seulement si l'option le demande, si l'ABI est installée, si
    `CanUseJIT()` répond oui et si l'arène suffit. Sinon : FastInterp et l'interpréteur de shaders.
- **`settings.h`, `arm_dynarmic.cpp`.**
  - Caches de code bornés, avec un nouvel essai à 8 puis 2 Mio au lieu d'un échec.
  - Les instances dynarmic des tables de pages abandonnées sont libérées.
- **JIT de shaders.** Copie dans `wptr()`. Région pleine : l'interpréteur prend les shaders suivants, jamais
  d'éviction au milieu d'un dessin.
- **`libretro.osx.def`.** Exporte `_rewindbox_libretro_jit_install`.
- **`libretro_vk.{cpp,h}` : une image de sortie par image du pool.** En amont, les deux `Frame` du pool partagent une
  seule image de sortie (« All frames use the same output texture ») : le frontend devait copier chaque image avant
  que la suivante soit dessinée dans la même. Chaque `Frame` a maintenant la sienne (`CreateFrameImage`, détruite
  avec le pool ; `view_info` donne sa description à `retro_vulkan_image`), choisie par l'index de synchronisation
  du frontend comme avant. Le frontend de RewindBox montre ainsi l'image N pendant que N+1 est dessinée, sans copie
  (`LibretroVulkanRenderer`, remise directe). Mémoire : une image de plus (76,8 Mio à 10×).

## Rendu à haute résolution sur un GPU à tuiles

Un GPU d'iPhone dessine par tuiles : au début de chaque passe de rendu, il recharge depuis la mémoire les
attachements (couleur, profondeur-stencil) ; à la fin, il les réécrit. À 10×, l'écran du haut fait 4000 × 2400 :
38,4 Mo de couleur et 48 Mo de profondeur-stencil (D32S8 chez MoltenVK). Chaque passe coupée coûte donc environ
170 Mo de trafic, soit 10 Go/s à 60 images/s. Trois changements de `renderer_vulkan` (Vulkan, tous GPU) :

- **Effacements reportés** (`vk_render_manager`, `vk_texture_runtime`, `vk_scheduler`). Les jeux effacent leurs
  tampons couleur et profondeur à chaque image (remplissages mémoire du GSP). Azahar en faisait un
  `vkCmdClearColorImage`/`vkCmdClearDepthStencilImage` (une passe Metal de plus qui écrit toute l'image), puis la
  passe suivante relisait l'image. Un effacement de toute l'image (niveau 0, couche 0, un échantillon) attend
  maintenant la commande suivante :
  - si c'est la passe d'un framebuffer de même taille qui a cette image en attachement, l'effacement devient son
    opération de chargement (`CLEAR`) : ni écriture séparée, ni relecture ;
  - toute autre commande l'enregistre d'abord comme avant (fonction appelée par `Scheduler::Record` avant la
    commande suivante) : l'ordre du travail GPU ne change pas.
- **Zone de rendu des cibles** (`RenderManager::BeginRendering`, `FramebufferHelper::FramebufferRect`). La zone
  de rendu est le rectangle des cibles du jeu dans leurs surfaces (tout le framebuffer dans le cas courant), et
  non plus celui du dessin, qui reste son ciseau :
  - un dessin avec une autre fenêtre (viewport) sur les mêmes cibles continue la passe au lieu de la couper ;
  - une cible qui n'occupe qu'une partie d'une grande surface ne fait pas charger ni écrire toute la surface ;
  - MoltenVK n'utilise le chargement `CLEAR` que pour une zone entière.

  La passe qui se termine pose aussi ses barrières sur ses propres images ; avant, elles visaient celles de la
  passe suivante.
- **Attachement gardé** (`RasterizerVulkan::Draw`). Un dessin qui n'utilise que la couleur (HUD, effets sans test
  de profondeur) ou que la profondeur prenait un framebuffer sans l'autre attachement, ce qui coupait la passe.
  Tant que la passe des deux cibles est ouverte et que les registres désignent les mêmes cibles, l'autre reste
  attaché. Le dessin ne le touche pas : sans test ni écriture de profondeur, ni test de stencil ; ou masque
  d'écriture couleur nul. La couleur n'est pas gardée quand l'émulation du mélange la relit.

**Mesures.** Toutes les 600 images, le cœur écrit une ligne dans son journal, recopiée dans `session.log` :

```
[rb-perf] azahar frames=600 fps=… res=10 out=4000x4800 per frame: passes=… folded=… flushed=… partial=… kept=…
uploads=… upload_kb=… downloads=… copies=… blits=… transfers=… fills=… submits=… finishes=… finish_ms=…
sync_ms=… present_ms=…
```

Les valeurs sont des moyennes par image :
- `passes` : passes de rendu commencées ;
- `folded` : effacements pris par une passe ;
- `flushed` : effacements enregistrés à part ;
- `partial` : effacements d'une partie d'image ;
- `kept` : dessins qui ont gardé l'autre attachement ;
- `transfers` : transferts vers l'affichage (un par écran et par œil : 3 au lieu de 2 signale un œil droit
  dessiné) ;
- `fills` : remplissages mémoire du jeu ;
- `finish_ms` : attentes du processeur sur le GPU ;
- `sync_ms` : attente dans le `wait_sync_index` du frontend ;
- `present_ms` : remise de l'image au frontend.

`fps` compte le temps du menu en pause.

## Remise des images au frontend

| Azahar | Frontend RewindBox | Copies par image |
| --- | --- | --- |
| Une image de sortie partagée (avant) | relecture puis copie GPU vers Metal | 2 (2 × 76,8 Mo à 10×) |
| Une image par trame (ce correctif) | image du cœur prêtée telle quelle à Metal | 0 |

## Performances à 10× : deuxième série (27 novembre 2026)

**Point de départ mesuré sur iPhone.** Journal du mainteneur (Mario Kart 7, A18 Pro, iOS 27, 10× demandé mais
mesure à 9× sur 600 images) : `fps=57.8 out=3600x4320 passes=1.1 folded=0.00 flushed=1.48 partial=0.12 copies=0.8
blits=2.5 transfers=2.46 fills=3.19 submits=1.0 sync_ms=0.97`. Le JIT est actif (`cpu=dynarmic`, `shader=jit`). Le
`used=134217728` de la ligne `[rb-jit] arena=` du frontend est la réservation de l'arène (Azahar en prend toute la
capacité en un seul `allocate`, d'où `blocks=1`, `LibretroJitArena.m`), pas le remplissage des caches de code.
Aucune mesure à 10× soutenue dans ce journal.

**Goulets retenus (lecture du code, pas de mesure sur appareil) :**

1. **Aucun effacement pris par la passe** (`folded=0`) : le report d'effacement de la première série ne servait à
   rien sur ce jeu. Toute commande enregistrée entre l'effacement reporté et la passe (envoi de texture, copie de
   validation d'une texture rendue, barrière d'une image neuve) l'écrivait à part, puis la passe relisait l'image.
2. **Cibles de rendu réallouées à chaque image (hypothèse forte).** Un remplissage mémoire qui couvre toute une cible
   la rendait entièrement invalide ; le cache la désinscrivait (condamnée jusqu'à ce que le GPU ait fini) et la
   première passe suivante en allouait une neuve : couleur et profondeur des deux écrans, environ 150 Mio par image
   à 10× quand le GPU a une image de retard. Mesuré désormais par `created` et `created_mb`.
3. **Pas de compression sans perte des cibles RGBA8.** Toute surface RGBA8 recevait l'usage stockage et un format
   modifiable (vue R32Uint), au cas où elle servirait plus tard d'ombre. MoltenVK en fait
   `MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView` (`MVKPixelFormats::getMTLTextureUsage`) ; la
   documentation d'Apple (« Optimizing texture data ») exclut de la compression sans perte toute texture qui a l'un de
   ces usages. Les cibles couleur, les écrans de destination des transferts et leur lecture par la composition
   circulaient donc à plein débit (38,4 Mo par écran du haut à 10×, plusieurs fois par image).
4. **Branchements indirects du CPU invité.** Le dorsal arm64 de dynarmic n'implémente pas `FastDispatchHint`
   (« TODO », aussi dans la tête d'`azahar-emu/dynarmic`) : chaque branchement indirect qui n'est pas un retour
   (BX/BLX registre, MOV/LDR vers PC, tables de sauts) repassait par le répartiteur C++ (appel, calcul du descripteur,
   recherche dans la table de hachage).

**Changements :**

| Chantier | Fichiers | Effet attendu |
| --- | --- | --- |
| Effacements gardés jusqu'à leur passe | `vk_scheduler.h` (`RecordIndependent`), `vk_render_manager`, `vk_texture_runtime` | Les envois, copies, blits, effacements partiels, copies de rétroaction et barrières d'images neuves n'écrivent que les effacements de **leurs** images ; les autres attendent la passe qui les prend en chargement `CLEAR`. Ordre GPU inchangé pour chaque image. |
| Cibles gardées à travers un remplissage | `rasterizer_cache.h` (`InvalidateRegion`) | Une cible de rendu (couleur ou profondeur, pas une texture) entièrement couverte par un remplissage reste inscrite, invalide : la passe suivante la revalide depuis le remplissage (effacement, plié) sur les mêmes images et le même framebuffer. |
| Stockage seulement pour les ombres | `vk_texture_runtime` (`EnsureShaderStorage`, `ImageUsage`, `ImageFlags`), `surface_base.h`, `framebuffer_base.h`, `rasterizer_cache.h`, `vk_rasterizer.cpp` | Les surfaces RGBA8 naissent sans usage stockage ni format modifiable, donc compressibles. Celles créées pour un rendu d'ombre (ou une texture d'ombre) les ont dès la création ; une surface qui en a besoin plus tard (vue R32, conversion D24S8 → RGBA8) reçoit de nouvelles images avec une copie de son contenu, les anciennes sont gardées jusqu'à la fin du GPU (`Retire`), et `view_generation`, dans la clé des framebuffers, empêche de réutiliser leurs vues. |
| Répartition rapide arm64 | dynarmic `address_space`, `a32_address_space`, `emit_arm64_a32.cpp`, `emit_arm64.h` | Table directe de 65 536 entrées (1 Mio par instance de JIT, hors arène) remplie par le répartiteur ; le code d'un branchement indirect vérifie le budget de cycles, lit la case (EOR, UBFX, ADD, LDP), compare l'emplacement et saute. Vidée avec le cache et à chaque invalidation. |
| Mesures | `vk_rewindbox_perf.h`, `renderer_vulkan.cpp`, `arm_dynarmic.cpp`, dynarmic `a32.h` (`GetCacheStats`) | Ligne `[rb-perf]` complétée ; nouvelle ligne `[rb-jit] azahar cpu` par cœur et par minute. |

Divers : `ScaleUp` ne détruit plus immédiatement une image encore utilisée par des commandes enregistrées (retraite) ;
les images de copie de rétroaction et MSAA ne prennent plus l'usage stockage.

**Nouveaux champs de `[rb-perf]`** (moyennes par image, ajoutés en fin de ligne) :
- `deferred`, `replaced` : effacements reportés, remplacés par un effacement suivant ;
- `touched` : effacements écrits avant un transfert de leur propre image ;
- `held` : transferts enregistrés pendant que des effacements d'autres images attendaient (gain du chantier 1) ;
- `missed` : effacements d'une pièce jointe que sa passe n'a pas pu prendre (zone ou taille différente) ;
- `retained` : cibles gardées à travers un remplissage ; `created`, `created_mb` : surfaces allouées ;
- `migrated` : surfaces passées au stockage après coup ; `fb_copies` : copies d'une cible entière (rétroaction,
  mélange émulé) ;
- `worker_ms` : attente du fil Vulkan à chaque fin d'image (`TickFrame`) ;
- `frame_ms_p50`, `p95`, `p99`, `max` : temps entre deux images du jeu.

**Ligne `[rb-jit] azahar cpu`** (une par cœur et par minute, quand l'arène RewindBox est installée) :
`cache_kb=utilisé/capacité` (prélude compris), `live_blocks`, `compiled=+N`, `avg_bytes`, `compile_ms=+…`,
`clears=+N` (vidages entiers), `full=+N` (dont cache plein), `invalidated=+N` (blocs invalidés par une écriture de
code), `dispatch_per_s` (retours au répartiteur).

**Dimensionnement de l'arène.** Inchangé : 2 × 32 Mio d'application, 2 × 2 Mio inactifs, 16 Mio de shaders, 8 Mio de
marge (Old 3DS : 92 Mio sur 128). Rien ne montre encore que 32 Mio soit un goulet ; `full=+N` non nul sur une
longue course le montrerait, et 36 Mio restent libres dans l'arène pour l'agrandir alors. La réserve universelle
partagée n'est pas touchée.

**MetalFX.** Sans effet à 9× et 10× : `LibretroMetalFXOutputSize` refuse une image du cœur plus grande que sa place
à l'écran (`[rb-metalfx] standard picture METALFX_RATIO` dans le journal), la composition finale est un
échantillonnage linéaire. Le réglage n'a donc ni coût ni bénéfice à ces résolutions ; rien n'est changé.

**Écartés ou laissés :**
- *Ne plus écrire la profondeur en fin de passe* : il faudrait savoir que le prochain usage est un effacement ; une
  erreur corromprait la profondeur d'une image. Écarté.
- *Composer à la taille de l'écran au lieu de 4000 × 4800* : économiserait environ 150 Mo par image, mais le cœur ne
  connaît pas la taille d'affichage ; demande une interface avec le frontend partagé. Laissé.
- *Supprimer le `WaitWorker` de chaque `TickFrame`* : protège le ramasse-miettes du cache ; d'abord mesurer
  `worker_ms`.
- *Table de pages à décalage absolu (une instruction de moins par accès mémoire)* : 8 Mio de table en plus par
  processus pour un gain faible ; *fastmem* : demande un miroir de 4 Gio de la mémoire invitée et un gestionnaire
  d'exceptions que l'intégration iOS a remplacé. Écartés.
- *Agrandir les caches de code* : sans preuve de saturation. Écarté pour l'instant.

## Performances à 10× : troisième série (29 novembre 2026)

Le journal Mario Kart 7 du 27 novembre confirme Dynarmic, shader JIT et le passage direct vers Metal à 6×.
À la reprise en 10×, la première fenêtre indique 55,2 i/s, p95 25,46 ms ; à 9× la fenêtre
contient le menu (max 11 530 ms) et les deux fenêtres mêlent des résolutions : pas de preuve de 60 i/s en course.
Empreinte échantillonnée après rotation : 2,65 Go ; état thermique 2 dès le lancement.

- Intégration du correctif amont [#2850](https://github.com/azahar-emu/azahar/pull/2850) :
  les images dupliquées soumettent par Flush au lieu de bloquer par Finish ; les vraies lectures restent synchronisées.
- Recyclage des surfaces, d'après [#2889](https://github.com/azahar-emu/azahar/pull/2889) :
  neuf images de grâce au maximum, budget estimé de 96 Mio pour les surfaces déjà libérées par le GPU,
  hors textures personnalisées, et pas de rétention supplémentaire lors d'un changement de configuration.
  Les surfaces encore en vol ne sont jamais libérées prématurément.
- Copie Vulkan native pour les blits RGBA8 de même taille, sans retournement, sans MSAA, sans alias ni texture personnalisée ;
  conserve les conversions, redimensionnements et autres cas sur le chemin existant.
- Le compteur 600 images redémarre quand la résolution ou les dimensions de sortie changent ;
  les pauses et blocages réels restent dans le temps mur. Exclure les fenêtres avec ouverture du menu lors de la comparaison.

Vérification : correctif reconstruit sur la révision rc5 épinglée, contextes et relecture aller-retour contrôlés.
Compilation iOS et mesure physique ×10 restent à établir ; aucun gain en FPS annoncé.

## Composition adaptée à l'affichage (29 novembre 2026)

Le rendu invité reste au facteur sélectionné (×10 = cibles 3D ×10). En Vulkan iOS,
pour la disposition 2D empilée standard non inversée à partir de ×7, le cœur demande
au frontend RewindBox le facteur de **composition** via la commande privée v1
`RETRO_ENVIRONMENT_PRIVATE | 0x5241` (unsigned, zéro = chemin d'origine).
Le présentateur calcule, sous son verrou de layout, la résolution nécessaire à chaque
partie d'image affichée, sur les deux axes, rotation et écran externe inclus.
Il garde 25 % de marge, arrondit au facteur entier supérieur (minimum ×4) et ne
dépasse jamais le facteur interne. Pas de cap sans layout valide, sans hand-off
Metal, en stéréo, avec disposition alternative ou preset Metal/slang.
Le cœur augmente la composition immédiatement et attend 12 images stables pour
la réduire hors changement explicite d'options. Le tactile utilise les mêmes
dimensions de composition que le callback vidéo ; aucun changement de facteur invité.

Le redimensionnement recrée uniquement l'image et le framebuffer du slot déjà
récupéré par le frontend et synchronisé par le scheduler. Le pool, le pointeur Frame,
les sémaphores et l'autre image prêtée à Metal restent intacts. Le Frame indépendant
des captures d'écran est également alloué sans toucher au pool.

Exemple théorique ×10 interne et ×5 composition : sortie 2000×2400 contre 4000×4800,
19,2 Mo contre 76,8 Mo par image RGBA8 ; deux sorties économisent 115,2 Mo.
Le facteur réel dépend des zones d'écran, et le filtrage à la composition peut
modifier légèrement l'échantillonnage : pas de garantie d'identité pixel par pixel.
Le journal `[rb-perf] azahar composition internal=10 output=…` distingue les deux.
Les shaders actifs retrouvent le chemin de composition intégrale à la reprise.
Source et contextes contrôlés ; compilation iOS, captures, tactile, rotation,
écran externe, qualité d'image et FPS physiques restent à vérifier.

## Performances à 10× : cinquième série (29 novembre 2026)

**Journal analysé.** `session(2).log` du 29 novembre (Mario Kart 7 EUR Rev 2, iOS 27.0 24A5380h, A18 Pro, 8 Go),
collection `70aa2881` (séries 3 et 4) des IPA 853/854. Faits du journal : Dynarmic et JIT de shaders actifs (arène
128 Mio, `cpu=dynarmic shader=jit`), lancement à ×9 composé en 3600×4320, composition ramenée à 2400×2880 à
+3,29 s, passage ×9 → ×10 à +11,92 s, reprise à +14,44 s, seule fenêtre `[rb-perf]` à +27,11 s : `fps=47.5 res=10
out=2400x2880`, `frame_ms_p50=19.44 p95=33.03 p99=41.83`, `blits=2.7 transfers=2.73 deferred=0.80 touched=0.80
folded=0.00 retained=0.00 created=0.23 created_mb=0.4 sync_ms=1.11 worker_ms=0.75 present_ms=0.00`, `thermal=1`,
empreinte 2 539 179 336 octets à +34,3 s. Le compteur redémarre au changement d'échelle : la fenêtre couvre donc les
12,7 s qui suivent la reprise, recréation des surfaces ×10 comprise (≈ 138 surfaces, ≈ 240 Mo). Ce n'est ni une
mesure stable de ×10 seul ni une preuve de saturation GPU : le cœur ne mesurait ni le temps GPU, ni le temps CPU,
ni les attentes du frontend après `retro_run` (`present_ms` vaut 0 par construction : le frontend attend ses
fences après le retour de `retro_run`).

**Chaîne de résolution (lecture du code de la rc5 corrigée et de MoltenVK 1.2.8).**

| Étape | Constat | Suite donnée |
| --- | --- | --- |
| Cibles PICA | `GetFramebufferSurfaces` crée couleur et profondeur à `res_scale` = facteur : écran du haut 240×400 → 2400×4000 (stockage portrait, 4000×2400 à l'écran), bas 2400×3200 ; le transfert d'affichage garde l'échelle de sa source ; `AccelerateDisplay` prend la surface de plus haute échelle. Pas de baisse cachée dans le code ; une image écrite par le CPU invité reste affichée à 1×. | Nouveaux champs `rt=`, `disp=`, `disp_scale=` pour le prouver sur appareil. |
| Transfert d'affichage | Toujours retourné (source tuilée, destination linéaire) et RGBA8 → RGB8 stocké en RGBA8 : jamais la copie rapide. MoltenVK le dessine par une passe `LoadActionLoad` + `Store` de toute la destination (`MVKCmdBlitImage::encode`). | Passe exacte sans chargement (ci-dessous). |
| Composition du cœur | Le cœur libretro force `filter_mode=false` : échantillonnage **au plus proche**. Avec la composition ×6 de la série 4, ×10 → ×6 garde un pixel rendu sur ≈ 2,8 et jette les autres (décimation irrégulière des colonnes et lignes : 0, 2, 4, 5, 7, 9…). | Linéaire dès qu'un écran est dessiné sous sa taille interne ; 1:1 inchangé. |
| Présentation Metal | Image standard en plus proche voisin par défaut (`libretro.smooth` à NON) : seconde décimation ×6 → écran. MetalFX refusé (`METALFX_RATIO`), donc ni MetalFX ni génération d'images dans les FPS. | Azahar seul : réduction linéaire ; l'agrandissement suit toujours le réglage. |
| Journal « direct 3600x4320 » | La remise décrit l'image qu'elle prête, une image après celle que le cœur vient de dessiner, et n'était notée qu'une fois par session. | Azahar : chaque changement de voie ou de taille est noté. |
| Changement ×9 → ×10 | `UnregisterAll` (vidage puis destruction des surfaces ×9), recréation ×10 au fil des images ; la première fenêtre après le changement contient cette recréation. | Protocole : écarter cette fenêtre. |

**Coûts GPU par image à ×10 (estimations à partir du code, tailles non compressées, non mesurées).** Couleur haut
38,4 Mo, profondeur D32S8 48 Mo ; bas 30,7 / 38,4 Mo. Passes des cibles (chargement + écriture des deux
attachements, `folded=0`) ≈ 311 Mo ; transferts d'affichage ≈ 291 Mo (115 Mo pour le haut, 92 Mo pour le bas,
0,73 de plus) ; effacements écrits à part ≈ 31 Mo ; composition ≈ 97 Mo ; présentation ≈ 42 Mo : ≈ 770 Mo par
image, 46 Go/s à 60 i/s avant la compression sans perte d'Apple, un ordre de grandeur où la mémoire peut limiter
un GPU de téléphone (non mesuré). Après cette série : ≈ 650 à 675 Mo selon que la propagation s'applique ou non
(−13 à −16 %, estimation). `touched =
deferred = 0,80` : chaque effacement reporté a été écrit parce qu'un transfert touchait sa propre image, alors
que `retained=0` montre que les cibles elles-mêmes ne sont pas effacées par remplissage. Cela correspond à un
tampon rempli puis transféré sans dessin (hypothèse, vérifiée par `propagated`).

**Changements du cœur (`rewindbox-jit.patch`).**

| Chantier | Fichiers | Effet attendu (estimation) |
| --- | --- | --- |
| Blit exact sans chargement | `vk_blit_helper` (`BlitColor`), `vk_texture_runtime` (`BlitTextures`), `host_shaders/vulkan_blit_color.frag` | Transfert RGBA8 de même taille, retourné ou entre formats invités, vers tout le premier niveau de la destination : passe dont l'attachement est effacé au chargement (aucune lecture), `texelFetch` des texels qu'aurait lus `vkCmdBlitImage` NEAREST, barrières explicites hors « by region ». ≈ −69 Mo par image (haut + bas). |
| Copie exacte élargie | `vk_texture_runtime` | Même stockage R8G8B8A8 quels que soient les formats invités (RGBA8 → RGB8) : `vkCmdCopyImage` bit à bit au lieu d'un rendu. |
| Propagation des effacements | `vk_texture_runtime` (`PropagateClear`), `vk_render_manager` (`FindDeferredClear`) | Source qui ne contient qu'un effacement retenu, transférée vers toute une destination de même format Vulkan : la destination reçoit le même effacement retenu, ni lecture ni blit. Exact (aucune commande enregistrée sur la source depuis l'effacement). ≈ −77 Mo par occurrence si l'hypothèse se vérifie. |
| Effacements morts | `vk_texture_runtime` (`DiscardOverwrittenClear`), `vk_render_manager` (`DiscardDeferredClear`) | Effacement retenu d'une image qu'un transfert va réécrire entièrement : abandonné au lieu d'être écrit. |
| Composition linéaire | `renderer_vulkan` (`PrepareDraw`) | iOS libretro seulement, écran dessiné sous sa taille interne : échantillonneur linéaire ; ligne `[rb-perf] azahar composition filter=… internal=… output=…` à chaque changement. Les cibles ×10 sont inchangées. |
| Mesures | `vk_rewindbox_perf.h`, `renderer_vulkan`, `vk_scheduler` (fil worker), `libretro_vk` (`MasterSemaphoreLibRetro`), `vk_rasterizer`, `vk_render_manager`, `arm_dynarmic` | Champs ajoutés à la fin de `[rb-perf]` ; première ligne `[rb-jit] azahar cpu` après 10 s puis chaque minute. |

**Champs ajoutés à `[rb-perf] azahar`** (moyennes par image) : `rp_blits` (blits par passe sans chargement ; `blits`
ne compte plus que les `vkCmdBlitImage`), `propagated`, `discarded`, `cpu_ms` (temps CPU du fil d'émulation,
`CLOCK_THREAD_CPUTIME_ID`, travail du frontend après `retro_run` compris), `vk_cpu_ms` (fil worker Vulkan :
enregistrement et encodage Metal de MoltenVK à la soumission), `gpu_ms` (temps GPU des soumissions déduit des
complétions de fences, réveil du fil d'attente compris : une borne haute), `rt_mpx` (mégapixels des zones de rendu
des passes sur cibles invitées), `rt=L×H` (plus grande zone), `disp=L×H/L×H` (plus grand et plus petit tampon
invité affiché, pixels mis à l'échelle, stockage portrait), `disp_scale` (plus petite échelle affichée).

**Pont iOS, Azahar seulement** (`LibretroVulkanRenderer`, `LibretroMetalPresenter`, `LibretroSession`) :
- ligne `[rb-perf] vulkan hand-off frames=600 direct= copied= slot_wait_ms= fence_wait_ms= handoff_ms= max_ms=` :
  `fence_wait_ms` est l'attente du fil d'émulation sur le travail GPU de l'image précédente, invisible du cœur ;
- les premières images (avant que la peau donne l'échelle de composition) passent par la copie GPU en 3600×4320 :
  elles faisaient grandir deux tampons de relecture Vulkan et trois textures d'envoi Metal à ≈ 62 Mo chacun, gardés
  toute la session alors que la remise directe ne s'en sert plus (≈ 313 Mo estimés). Après 120 images prêtées
  directement, ils sont libérés (lignes `vulkan: copy resources … released`, `vulkan: copy path idle, … MB`) et
  recréés seulement si une image doit de nouveau être copiée ;
- réduction linéaire des écrans dessinés sous leur taille de texels (`linearMinification`) ;
- notes `vulkan: frames reach Metal …` à chaque changement de voie ou de taille.
Les autres cœurs gardent leur échantillonnage, leurs ressources et leurs notes.

**Écartés ou laissés, faute de preuve ou d'équivalence démontrée :** transfert d'affichage paresseux (échantillonner
la cible au lieu de la copier : tout écrit sur la source devrait d'abord matérialiser la copie, ordre des images du
jeu inconnu) ; ne plus écrire la profondeur en fin de passe ; composition sans marge ni second rééchantillonnage
(un seul bilinéaire à ≈ 2,2:1 crénèlerait davantage que deux passes ≤ 1,7:1) ; taille des caches de code et
nombre de fils (aucune ligne `[rb-jit] azahar cpu` dans une session de 35 s : désormais mesurés dès 10 s) ;
`WaitWorker` de chaque image (`worker_ms=0,75`).

**Ce qui reste à établir.** Aucun gain d'image par seconde n'est mesuré. Si `gpu_ms` reste proche du temps d'image
après ces changements, la limite est le GPU (bande passante des passes ×10 et ombrage des fragments, que l'on ne
réduit pas sans perte de qualité) ; si `cpu_ms` approche 16,7 ms, c'est le fil d'émulation ; `vk_cpu_ms` élevé
désigne l'encodage MoltenVK.

## Performances à 10× : sixième série (30 novembre 2026)

**Journal analysé.** `session.log` de la session Azahar de l'IPA 855 (Mario Kart 7, A18 Pro) : lancement à ×10,
×9 à +7,6 s, ×8 à +88,6 s, fin à +128,9 s. Fenêtres de 600 images en course (mesures du journal) :

| Fin de fenêtre | Échelle | `thermal` | fps | `gpu_ms` | `cpu_ms` | `vk_cpu_ms` | `fence_wait_ms` | `rt_mpx` |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| +41,5 s | 9 | 0 | 57,3 | 16,85 | 5,45 | 1,39 | 5,8 | 20,2 |
| +53,0 s | 9 | 1 (+50,9 s) | 52,5 | 19,02 | 5,92 | 1,44 | 9,3 | 22,2 |
| +64,4 s | 9 | 1 | 52,7 | 18,99 | 6,19 | 1,15 | 10,4 | 21,6 |
| +77,5 s | 9 | 2 (+75,9 s) | 45,8 | 21,82 | 6,44 | 1,46 | 11,5 | 21,7 |
| +111,3 s | 8 | 2 | 60,0 | 14,50 | 5,51 | 1,28 | 0,8 | 17,2 |
| +124,1 s | 8 | 2 | 47,1 | 20,92 | 6,18 | 1,54 | 9,2 | 17,2 |

Lecture : le GPU est le goulet (temps GPU ≈ temps d'image, attente du fil d'émulation après `retro_run` de 9 à
11,5 ms, CPU d'émulation à 5,5–6,4 ms et fil Vulkan à 1,2–1,5 ms). À ×8, le même travail (`rt_mpx=17.2`, mêmes
passes et transferts) passe de 14,5 à 20,9 ms de GPU entre deux fenêtres consécutives sous `thermal=2` (+44 %,
après une pause de menu de 12 s qui avait refroidi l'appareil) : c'est la baisse de fréquence thermique, pas le
jeu. La composition linéaire (`filter=linear internal=10 output=2400x2880`), la libération des ressources de copie
(235,4 puis 85,6 Mo) et `direct=600` sont confirmées. En revanche `rp_blits=0.00` et `copies=0.0` dans toutes les
fenêtres de course, avec `blits = transfers = 2,3 à 2,5` : **aucun transfert d'affichage n'a pris la passe sans
chargement de la cinquième série**, tous sont restés des `vkCmdBlitImage`.

**Cause (lecture du code, non observée directement).** Pour un transfert RGBA8 → RGB8 (stocké en RGBA8) retourné,
de même taille, toutes les conditions de la passe tiennent sauf `whole_dest` : le rectangle de destination n'est pas
tout le premier niveau de la surface trouvée par `GetSurfaceSubRect`. La surface de destination est donc plus grande
que le tampon d'écran (une surface du cache qui contient la région ; `FindMatch<SubRect>` la préfère à une surface
exacte). MoltenVK dessine alors le blit par une passe `LoadActionLoad` + `Store` de **toute** cette surface
(`MVKCmdBlitImage::encode`, aucune `renderTargetWidth`), soit au moins le rectangle chargé et réécrit pour rien, et
toute la partie hors rectangle en plus. Les nouvelles lignes `[rb-perf] azahar blit path=…` donneront les tailles
réelles.

**Changements du cœur (`rewindbox-jit.patch`).**

| Chantier | Fichiers | Effet attendu (estimation) |
| --- | --- | --- |
| Blit par calcul d'un rectangle | `host_shaders/vulkan_blit_color.comp`, `vk_blit_helper` (`BlitColorCompute`), `vk_texture_runtime` (`BlitTextures`) | Copie de même taille, retournée ou non, vers un rectangle d'une destination RGBA8 plus grande : un dispatch de calcul écrit les seuls texels du rectangle (lecture du rectangle source + écriture du rectangle). La destination prend l'usage stockage une fois (`EnsureShaderStorage`, une copie de son contenu, `migrated`), les surfaces suivantes de la même région l'ont dès leur création. À ×10, au moins −38,4 Mo par écran du haut et −30,7 Mo par écran du bas (le chargement inutile), davantage si la surface dépasse le tampon. |
| Passe sans chargement pour tout format | `vk_texture_runtime` | Destination entière de n'importe quel format couleur invité (RGB565, RGB5A1, RGBA4 compris), source couleur ou texture : `BlitColor` comme avant, au lieu de la seule paire RGBA8. |
| Copie exacte pour tout format | `vk_texture_runtime` | Transfert non retourné de même taille entre images du même format Vulkan : `vkCmdCopyImage`, comme avant pour RGBA8. |
| Mesures | `vk_rewindbox_perf.h`, `renderer_vulkan.cpp`, `vk_render_manager`, `vk_rasterizer.cpp`, `vk_texture_runtime` | Champs `cs_blits`, `blit_mpx`, `drawn_mpx` en fin de ligne `[rb-perf] azahar` ; une ligne par forme de blit distincte (32 au plus par session). |

**Nouveaux champs.** `cs_blits` : blits par calcul par image ; `blit_mpx` : mégapixels des niveaux de destination
que les `vkCmdBlitImage` restants font charger et réécrire à MoltenVK ; `drawn_mpx` : mégapixels de l'union des
rectangles de dessin de chaque passe invitée, à comparer à `rt_mpx` (Metal charge et écrit toutes les tuiles de la
zone de rendu, dessinées ou non). Ligne `[rb-perf] azahar blit path=copy|pass|compute|blit src=FORMAT LxH
rect=(g,b)-(d,h) level=N dst=FORMAT LxH rect=… level=N` : chemin pris, formats invités, tailles des surfaces et
rectangles en pixels mis à l'échelle.

**Preuves disponibles.**
- Compilation hôte Linux du cœur complet (`azahar_libretro`, clang 18) ; SPIR-V du nouveau shader produit par le
  `CompileGLSL` d'Azahar et validé par SPIRV-Tools (constantes poussées aux décalages 0, 8 et 16, image de stockage
  `Rgba8` non lisible en liaison 2, image échantillonnée en liaison 0).
- Banc Vulkan sur lavapipe (llvmpipe, LLVM 20) avec les SPIR-V réels d'Azahar et les constantes calculées comme dans
  `vk_blit_helper.cpp` : 170 cas (10 fixes, 160 aléatoires sur les tailles, décalages et retournements des deux axes)
  **identiques au bit près** à `vkCmdBlitImage` NEAREST, y compris RGB565 → RGBA8, RGBA8 → RGB565 et RGBA8 →
  RGB5A1 ; le chemin par calcul ne modifie aucun texel hors du rectangle. RGBA4 n'est pas pris en charge par lavapipe
  (deux cas non exécutés).
- Correctif régénéré, appliqué à l'archive rc5 vierge : arbre identique à l'arbre de travail.

**Bande passante par image à ×10 (estimation à partir des compteurs et du code, non mesurée).** Passes des cibles :
`rt_mpx` ×10 ≈ 25 à 27 Mpx, chargées et écrites en couleur (8 o/px aller-retour) et en profondeur D32S8 (10 o/px),
≈ 450 à 490 Mo avant compression de la couleur. Transferts : au moins ≈ 257 Mo par l'ancien chemin, ≈ 173 Mo par le
calcul. Composition ≈ 97 Mo, présentation ≈ 42 Mo. Soit ≈ 850 à 890 Mo avant cette série (51 à 53 Go/s à 60 i/s,
plus que ce qu'un téléphone tient en continu) et ≈ 760 à 800 Mo après, moins si les destinations sont plus grandes
que les tampons. La profondeur reste non compressée : MoltenVK donne `MTLTextureUsagePixelFormatView` à toute
image profondeur-pochoir combinée échantillonnée ou copiée (vues de pochoir), et Apple ne compresse aucune texture
qui a cet usage sur les GPU de famille 5 et suivantes ; retirer ces usages casserait la relecture de la profondeur,
et MoltenVK, commun aux autres moteurs, n'est pas modifié.

**Limites.** Gain d'images par seconde non mesuré. Le temps GPU par mégapixel de passe (`gpu_ms / rt_mpx`, tout
compris) vaut ≈ 0,83 ms à froid et ≈ 1,0 à 1,2 sous `thermal=2` ; extrapolé à ×10 (25 à 27 Mpx), il donne ≈ 21 à
22,5 ms à froid avant cette série. Si les destinations ont la taille des tampons, le calcul n'en retire qu'environ
1,7 ms (86 Mo à ≈ 50 Go/s, si la mémoire est bien le goulet) : ×10 à 60 i/s ne serait pas atteint par ce seul
changement ; il ne le serait que si `blit_mpx` révèle des destinations bien plus grandes. La baisse thermique de
l'A18 Pro sous charge continue (+44 % de temps GPU mesuré) ne se contourne pas sans réduire le travail : le levier
restant sans perte est le nombre d'octets par image (zone de rendu réellement dessinée, `drawn_mpx`, à mesurer).

## Performances à 10× : septième série, référentiel de travail (30 novembre 2026)

**Point de départ mesuré (journal du 30 novembre, série 6, Mario Kart 7 EUR Rev 2, A18 Pro, `thermal=2` dès
le lancement).** Les deux premières fenêtres de 600 images ne sont pas du ×8 en course (`disp_scale=1`,
`rt_mpx` 5,3–5,4 : intro et menus). Fenêtres de course, ×8 :

| fps | `gpu_ms` | `cpu_ms` | `vk_cpu_ms` | `fence_wait_ms` | `rt_mpx` | `drawn_mpx` | `passes` | `rp_blits` = `transfers` | p95 / p99 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 50,6 | 17,72 | 4,78 | 1,30 | 13,23 | 16,0 | 14,0 | 2,3 | 2,21 | 28,26 / 32,92 |
| 41,0 | 24,38 | 5,06 | 1,39 | 12,64 | 17,5 | 15,1 | 2,6 | 2,50 | 31,13 / 32,70 |
| 46,4 | 21,56 | 6,08 | 1,30 | 12,56 | 17,2 | 14,9 | 2,5 | 2,50 | 26,59 / 28,47 |

Constats (journal ; définitions relues dans le code) :
- série 6 active : tous les transferts d'affichage prennent la passe sans chargement (`rp_blits` = `transfers`,
  `blits=0`, `blit_mpx=0`, `cs_blits=0`) ;
- `passes` ne compte que les passes des cibles du jeu (les `rp_blits` sont des passes à part). MK7 dessine ses
  deux écrans dans **une** surface 256×416 (2048×3328 à ×8) : `rt_mpx` ÷ `passes` ≈ 6,82 Mpx, donc chaque passe,
  celle de l'écran du bas comprise, charge et écrit toute la surface, alors que le bas n'en occupe que les lignes
  0–2559 (`blit path=pass src=… rect=(0,2560)-(2048,0)`) ;
- 2,3–2,6 passes pour deux écrans : 0,3–0,6 passe de plus par image, cause non mesurée (0,1–0,4 envois de
  texture et 0,02–0,17 créations de surface par image ferment la passe ouverte) ;
- aucun remplissage (`fills=0`) ni effacement plié (`folded=0`) en course : chaque passe charge et réécrit
  couleur et profondeur ;
- `fence_wait_ms` 12,6–13,2 et `gpu_ms` ≈ temps d'image : le GPU limite, pas le CPU d'émulation (≤ 6,1 ms) ;
- JIT : 11,6–13,2 Mio de cache sur 32, aucun vidage ; les deux lignes `[rb-jit]` couvrent un redémarrage du jeu
  (≈ 64 600 blocs recompilés), pas la course ;
- sept créations de pool de descripteurs en 20 ms à +23,7 s (nouvelle forme de blit) : coût CPU ponctuel.

**Modèle de la trame MK7 (projection à partir de ces compteurs, non mesurée).** Octets par pixel de zone de
rendu sur GPU Apple : RGB565 2 + 2, profondeur D32F 4 + 4, pochoir S8 1 + 1 (D24S8 stocké en D32F + S8, jamais
compressé : `MTLTextureUsagePixelFormatView`). ×8 : passes ≈ 237 Mo (dont profondeur + pochoir 169),
transferts ≈ 58, composition ≈ 34, présentation ≈ 27, soit ≈ 356 Mo/image ; ×10 : ≈ 534 Mo/image (32 Go/s à
60 i/s). À 45 Go/s utiles, ≈ 7,9 ms de bande passante à ×8 ; le reste du temps GPU mesuré à froid (14,5 ms,
IPA 855) est l'ombrage (≈ 6,6 ms). Projection ×10 à froid ≈ 22 ms ; objectif 12–14 ms.

**Référentiel de travail indépendant du matériel ([`tools/azahar_bench`](../../tools/azahar_bench)).** Le cœur
est compilé pour Linux (`build_host.sh`, glslang sans optimiseur comme la recette iPhone) et piloté par
`rbharness`, frontend libretro minimal sur lavapipe, qui enveloppe les fonctions Vulkan chargées par le cœur et
compte, image par image : octets chargés et écrits par les passes selon MoltenVK (zone de rendu jusqu'à la fin
du rectangle ; D24S8 et X8_D24 masqués comme sur un GPU Apple, le cœur prend donc les formats de repli de
l'iPhone), blits, copies, envois, effacements, barrières, soumissions, attentes, allocations, pipelines ; par
dessin, échantillons rasterisés (R) et passant les tests de profondeur et de pochoir (Z), par requêtes
d'occlusion sur deux variantes du pipeline sans écriture ; instructions SPIR-V de fragments exécutées (compte
statique, déclarations comprises, × exécutions : R si le shader écrit la profondeur, Z sinon). Charges :
`rbstress` (citro3d, déterministe : RGB565 + D24S8, recouvrement, test alpha, pochoir écrit et relu, ciseau des
deux modes, tampon W, décalage de profondeur, effacement par dessin et par remplissage, texture réécrite en
milieu d'image, relecture de la profondeur par le CPU), `rbstress_mk7c` (disposition de MK7 : écran du bas dans
les 320 premières lignes d'une surface 240×400, transfert de ces seules lignes) et 20 exemples citro3d, à ×1,
×8, ×9 et ×10. Fidélité : empreinte 128 bits de chaque image remise et du son. Deux exécutions d'un même cœur
diffèrent d'une image au démarrage (minutage hôte) : images et fenêtres sont alignées sur ce décalage (images
0–2 exclues) ; `gpusprites` (`srand(time())`) n'est pas comparé. Ainsi alignées, deux exécutions de la base
donnent images et compteurs identiques (bruit nul). Rien n'est chronométré.

**Boucle AutoResearch (révision `e3504cd`, v2.3.01 ; protocole appliqué à la main, journal
[`azahar-s7-autoresearch.tsv`](../../docs/evidence/azahar-s7-autoresearch.tsv)).** Métrique `proj_ms` :
`rbstress` ×10, images 24–35 alignées, octets / 45 Go/s + instructions SPIR-V de fragments / (6 × 128 ×
1,4 GHz) + 15 µs par passe ; constantes fixées avant la base, pour classer et non pour annoncer des
millisecondes. Garde-fous : images et son identiques sur toutes les charges déterministes ; passes, barrières,
soumissions, allocations, pipelines jamais en hausse. Un tour « fork-and-flush » à deux conseillers à contexte
neuf a proposé E08 et le prologue d'envois (ci-dessous). Un premier essai de E01 semblait casser des images :
c'était le décalage de démarrage, pas le changement.

| # | Axe | Expérience | Travail compté (banc, fenêtres alignées) | Fidélité | Décision |
| --- | --- | --- | --- | --- | --- |
| 0 | — | Base (série 6) | `rbstress` ×10 : 468,5 Mo/image, 6 passes, 212,5 dessins dont 208,5 écrivent la profondeur, 62,9 M échantillons rasterisés, 10,84 G instructions de fragments ; `proj_ms` 20,58 | — | référence |
| 1 | A | E01 profondeur laissée au rasteriseur | ×10 : fragments ombrés −5,8 %, instructions −12,9 %, dessins écrivant la profondeur 208,5 → 12, octets inchangés ; `proj_ms` 19,28 (−6,3 %) | identique (33 charges, ×1 à ×10) | gardée |
| 2 | A/B | E02 compteurs | aucun changement de travail | identique | gardée |
| 3 | A | E03 ciseau « intérieur » en ciseau Vulkan | instructions −0,06 % (un seul dessin à ciseau dans `rbstress`) | identique | gardée |
| 4 | A/B | E07 plan de pochoir virtuel | exemples effacés par remplissage : pochoir 6,14 → 0 Mo/image à ×8 (−4,0 % d'octets) ; `rbstress` et MK7c inchangés (pochoir écrit) ; une passe de plus à la reprise des écritures après ≥ 120 images | identique | gardée, affinée en 6 |
| 5 | A | E08 étendue dessinée | MK7c ×10 : −26,9 Mo/image (−4,9 %), profondeur et pochoir −6,7 % ; `rbstress` inchangé | identique | gardée |
| 6 | A/B | E07b pochoir abandonné seulement s'il n'a jamais été écrit | aucun changement de travail sur le banc (le pochoir de `rbstress` est réécrit toutes les 40 images) ; supprime la coupure répétée d’E07 quand un jeu reprend son pochoir après une longue pause | identique | gardée : version candidate |
| 7–12 | B, C, D, E, F, A | audits : mémoire, composition, synchronisation, JIT, shaders/pipelines, coupures par envois | aucune réallocation, création de pipeline ou pool en régime établi ; composition déjà sans relecture ; une soumission et une attente par image ; JIT sans saturation ; coupures par envois : mécanisme exact identifié, laissé (ordonnanceur) | — | aucun changement |
| 13 | G | garde-fou final | version candidate contre base : 35 charges ×1/×8/×9/×10, aucune hausse de passes, barrières, soumissions, allocations ni pipelines dans les fenêtres ; une passe ponctuelle à la première écriture du pochoir sur une surface virtuelle | images et son identiques (`gpusprites` exclu) | — |
| 14 | A/D | E10 prologue de passe : envois de texture et créations de surface pendant une passe | `rbstress` ×10 : 468,5 → 334,1 Mo/image (−28,7 %), profondeur et pochoir −41,7 %, passes 6 → 5, une barrière de moins ; MK7c ×10 : 522,2 → 387,8 Mo/image (−25,7 %) | identique (34 charges) ; flux de commandes Vulkan identique hors frontière de passe et place de l'envoi | gardée |
| 15 | B/F | E11 ensemble de descripteurs relié quand un dessin lie les mêmes images que le précédent | travail GPU inchangé ; écritures de descripteurs 837,7 → 21,2 par image (−97,5 %) sur `rbstress` et MK7c, ensembles alloués sur une exécution 704 → 192 ; callgrind (`rbstress` ×1, 12 images) : `RasterizerVulkan::Draw` −8,0 % d'instructions, `DescriptorHeap::Commit` −69 % | identique | gardée |
| 16 | E | E12 mesure JIT : instructions invitées des blocs compilés et octets ARM64 par instruction invitée dans `[rb-jit]` | mesure seulement (backend arm64 ; le cœur hôte du banc compile en x86-64) | identique | gardée |
| 17 | A | E14 étendue de début de passe mémorisée aussi par rectangle du premier dessin (conseiller guidé du 2ᵉ tour) | nouvelle charge `rbstress_mk7d`, fidèle à MK7 (une seule surface pour les deux écrans, haut puis transfert puis bas sur les lignes 0–319) : E08 n'y réduisait pas la passe du bas ; ×10 : 414,7 → 387,8 Mo/image (−6,5 %) | identique (36 charges) | gardée |
| 18 | mesure | Correction du banc : instructions de fragments comptées sur le code exécutable atteint depuis le point d'entrée (et non tout le module : types, constantes, décorations, fonctions jamais appelées) | correction de modèle, pas un gain : base et candidats recalculés de la même façon ; shader « couleur plate » 281 → 38 instructions, texturé 285 → 82, éclairé 402 → 185 | — | outil gardé |
| 19 | A/F | E15 LOD constante pour une unité 2D à un seul niveau autorisé et filtres min/mag égaux (conseiller libre du 2ᵉ tour) | instructions de fragments −0,5 % sur mk7d et `rbstress` (leur texture principale est LINEAR/NEAREST), −2,3 % `composite_scene` ×8, −9 % `stereoscopic_2d` ; compteur `lod_free` | identique (37 charges) | gardée |
| 20 | A/B/D | Audit des interactions E10 × E11 (alias, dépendances GPU, durée de vie des descripteurs) | nouvelle charge `rbstress_hazards` (liaisons A/B/A/A, deux textures par dessin, texture réécrite puis utilisée en milieu de passe, créée en milieu de passe, réécrite entre deux passes) : passes 6,03 → 5,00 | identique à la série 6 (88 images) | — |
| 21 | A | E16 coupures par transferts comptées selon leur source (`xfer_drawn`, `xfer_other`) | mesure seulement ; mk7d : `xfer_drawn` 1,99/image, `xfer_other` 0 (seuls les transferts d'écran, qui lisent la surface de la passe) | identique | gardée |
| 22 | A/B | Audit profondeur compressible et pochoir virtuel | image D32F seule pour une surface D24S8 au pochoir virtuel : invisible sur lavapipe, éligibilité de MK7 inconnue (`stencil_dropped`), variantes de pipelines compilées en course | — | laissé, motivé |
| 23 | D/E/G | Audit parallélisme CPU/GPU, JIT ARM64, énergie | GPU limitant (CPU 4,8–6,1 ms, attente `TickFrame` 1,3–1,4 ms) ; pistes JIT déjà écartées pour de bonnes raisons ; énergie projetée −0,3 à −0,5 W de DRAM | — | laissé, motivé |
| 24 | G | Garde-fou final, série 6 → E01–E16 | 38 charges ×1/×8/×9/×10 : passes et barrières en baisse, soumissions, allocations, images et pipelines inchangés | identique (37 charges déterministes) | — |
| 25 | G | Relecture indépendante à contexte neuf, corrections E10b | deux défauts étroits d'E10 corrigés (constructeur des textures personnalisées ; image d'ombre notée avant `StorageView()`) ; rien dans E11, E12, E14, E15 | identique | gardée |

Effet cumulé, banc corrigé (itération 18 : instructions de fragments exécutables), série 6 → E01–E16, images et
son identiques sur les 37 charges déterministes : disposition fidèle à MK7 (`rbstress_mk7d`) ×10 549,1 → 387,8
Mo/image (−29,4 %), `proj_ms` 15,05 → 11,17 (−25,8 %, dont bande passante 12,20 → 8,62 ms) ; `rbstress` ×10 468,5
→ 334,1 Mo/image (−28,7 %), `proj_ms` 12,99 → 9,86 ; exemples citro3d remplis ×8 : −4 % d'octets ; passes 6 → 5 et
une barrière de moins par image ; soumissions, allocations, images et pipelines inchangés. Avec l'ancien compteur
(premier tour), ces mêmes états valaient 24,40 → 20,62 ms sur mk7d : le terme d'ombrage était surestimé d'environ
quatre fois. `proj_ms` classe les variantes ; ce n'est pas une prédiction iPhone (voir la projection ci-dessous).

**Changements du cœur (`rewindbox-jit.patch`).**

| Chantier | Fichiers | Ce qui change | Exactitude |
| --- | --- | --- | --- |
| Profondeur laissée au rasteriseur | `pica_fs_config` (`custom_depth_map`, `ReplacesDepth`, `IsIdentityDepthMap`), `spv_fs_shader_gen`, `glsl_fs_shader_gen` | Chaque fragment shader PICA écrivait `gl_FragDepth` (`DepthReplacing`, `[[depth(any)]]` en MSL) : ni test de profondeur précoce ni élimination des surfaces cachées, tous les fragments recouverts étaient ombrés. Avec le tampon Z et la carte identité (échelle −1, décalage 0, défaut de citro3d), la profondeur PICA vaut `fma(-z, -1, 0) = z` : le shader ne la remplace plus. Tampon W, cartes non identité (décalage de polygone) et ombres : inchangés. Bit hors `StructHash` : le cache disque des shaders n'est pas réinitialisé (SPIR-V régénéré une fois au chargement, comme à toute modification du générateur). | Bit à bit sur le banc (D24 natif et D32F) ; sur l'iPhone, repose sur l'égalité de `[[position]].z` et de la profondeur rasterisée (spécification Vulkan) |
| Compteurs | `vk_rewindbox_perf.h`, `renderer_vulkan`, `vk_render_manager`, `vk_rasterizer`, `vk_texture_runtime` | Fin de la ligne `[rb-perf] azahar` : `draws`, `fs_depth` (dessins dont le shader écrit encore la profondeur), `stencil`, `alpha_test`, `fs_scissor`, `resumed` (passes reprises sur le framebuffer et la zone de la précédente), `split_upload`, `split_surface`, `split_other`, `stencil_virtual`, `stencil_dropped`, `stencil_materialized`, `stencil_splits`, `trimmed`, `trim_mpx`, `trim_splits` (moyennes par image). | Mesure seule |
| Ciseau « intérieur » en ciseau Vulkan | `vk_rasterizer` (`Draw`), `WriteScissor` des deux générateurs | Le mode qui garde l'intérieur de la boîte (Include) jetait les fragments extérieurs dans le shader : il devient le ciseau dynamique, intersecté avec le rectangle du dessin. Mode Exclude inchangé ; profil OpenGL inchangé. | Mêmes pixels (centres x + 0,5 ∈ [x1, x2) ⇔ x ∈ [x1, x2) pour des bornes entières) |
| Plan de pochoir virtuel | `vk_texture_runtime` (`Surface::stencil_virtual`, `MaterializeStencil`, `ResolveClears`, `ClearTexture`, `Upload`, `Download`, `Reinterpret`, `BlitTextures`, `CopyTextures`), `vk_render_manager` (`StencilPlan`, `GetRenderpassStencilClear`), `vk_rasterizer` | Après un effacement de toute la surface D24S8 ou un envoi d'une seule valeur de pochoir, le plan S8 tient une valeur partout : les passes l'effacent au chargement au lieu de le lire et ne l'écrivent que si un dessin l'écrit (ou l'a écrit dans les 120 dernières images, pour qu'un jeu qui l'écrit à chaque image ne paie pas de coupure). Toute lecture ou écriture partielle hors passe écrit d'abord la valeur dans l'image. | Contenu logique identique, matérialisé avant toute lecture |
| Étendue réellement dessinée | `vk_render_manager` (`TrimEntry`, `BeginRendering`, `EndRendering`), `vk_texture_runtime` (`Framebuffer::Trimmed`), `vk_rasterizer` | MoltenVK dimensionne la passe Metal de l'origine à la fin de la zone de rendu, et la zone est tout le rectangle des cibles (série 2). L'étendue atteinte par les dessins d'une passe est retenue par framebuffer et rectangle (elle ne fait que croître) ; la passe suivante commence sur un framebuffer de cette taille. Un dessin qui la dépasse ferme la passe et la rouvre sur tout le rectangle, et l'étendue cesse de rétrécir. Exclu : passes qui prennent un effacement retenu, MSAA, ombres, plan de pochoir virtuel stocké. | Pixels hors étendue ni dessinés (chaque ciseau est dans le rectangle du dessin), ni chargés, ni écrits : ils gardent leurs valeurs |
| Prologue de passe (E10) | `vk_scheduler` (`RecordPrologue`, `AppendToPrologue`, `ClosePrologue`, tronçons retenus), `vk_render_manager` (`CanHoist`, `NoteBound`, `RecordPrologue`), `vk_rasterizer` (images liées par dessin), `vk_texture_runtime` (`Surface::Upload`, constructeur de `Surface` hors textures personnalisées) | Chaque passe d'une cible du jeu enregistre, juste avant son début (après les effacements retenus qu'elle ne prend pas), un emplacement de prologue. Pendant la passe, l'envoi d'une texture couleur qu'aucun dessin de la passe n'a liée et que la passe n'écrit pas, et les barrières d'initialisation d'une surface créée pendant la passe, s'y ajoutent au lieu de fermer la passe. Les tronçons de commandes pleins sont retenus (64 au plus) tant que le prologue est ouvert et partent dans l'ordre à la fin de la passe ; un envoi explicite au fil Vulkan ferme le prologue. Champs `hoisted_uploads`, `hoisted_inits`, `held_chunks` | L'envoi s'exécute avant la passe, comme si le jeu l'avait fait plus tôt : aucun dessin de la passe ne lisait l'image, rien d'autre ne l'a touchée entre les deux places ; textures agrandies, multi-échantillonnées ou profondeur : chemin d'origine |
| Descripteurs reliés (E11) | `vk_rasterizer` (`SetWrites`, `CommitSet`), `vk_pipeline_cache` (`Rebind`) | Les écritures d'un dessin sont rassemblées ; si elles égalent celles du dernier ensemble de ce tas pris pour la soumission courante, cet ensemble est relié tel quel. Champ `desc_reused` | Mêmes descripteurs, même liaison par dessin ; le tas ne rend un ensemble qu'après la fin du tick sur le GPU |
| Statistiques JIT (E12) | Dynarmic arm64 (`AddressSpace::GetOrEmit`, `CacheStats`), `arm_dynarmic` | `[rb-jit]` : `guest_insts`, `bytes_per_guest_inst` | Code émis inchangé |
| Étendue par premier dessin (E14) | `vk_render_manager` (`TrimEntry`, `BeginRendering`, `EndRendering`) | La clé de l'étendue mémorisée comprend les bords droit et haut du dessin qui ouvre la passe : les passes du haut et du bas de MK7, sur la même surface, gardent chacune la leur | Argument d'E08 inchangé |
| LOD constante (E15) | `pica_fs_config` (`lod_free`, `LodFreeUnits`), `spv_fs_shader_gen`, `glsl_fs_shader_gen`, compteur | Unité 2D activée dont le sampler n'autorise qu'un niveau (`lod.min_level == lod.max_level`) et dont les filtres min et mag sont égaux : échantillonnage à LOD constante, sans requête de taille, dérivées, log2 ni lecture du biais. Champ `lod_free` | Le sampler borne toute LOD à ce niveau et le choix min/mag ne change pas le filtre : mêmes texels, mêmes poids (spécification Vulkan) |
| Coupures par transferts (E16) | `vk_texture_runtime` (`NoteTransferSplit`), `vk_render_manager` (`RendersInto`) | Champs `xfer_drawn` (le transfert lit une cible de la passe ouverte) et `xfer_other` (il lit une autre surface : candidat au prologue) | Mesure seulement |

**Projections A18 Pro pour MK7 à ×10 (modèle du journal, non mesurées).**
- Étendue dessinée : passes de l'écran du bas réduites de 416 à 320 lignes, ≈ 2,46 Mpx × 14 o ≈ 34 Mo par passe,
  1,1–1,25 passe par image : ≈ 38–43 Mo/image (7–8 % du modèle), ≈ 0,85–0,95 ms à 45 Go/s.
- Pochoir virtuel : ≈ 53 Mo/image (≈ 1,2 ms) seulement si MK7 n'écrit jamais son pochoir et que le plan devient
  virtuel (effacement complet ou envoi uniforme, par exemple pendant les menus) ; sinon rien.
- Profondeur laissée au rasteriseur : sur `rbstress`, le test précoce dans l'ordre de soumission retire 5,8 % des
  fragments ombrés ; l'élimination des surfaces cachées d'Apple peut retirer tous les fragments opaques masqués,
  quel que soit l'ordre. Sur les ≈ 10 ms d'ombrage projetés à ×10, l'ordre de grandeur va de −0,6 à −4 ms selon
  le recouvrement réel de MK7 (inconnu).
- Second tour (projection, non mesurée) : E10 retire ≈ 134 Mo par reprise de la passe du haut à ×10 (0,1–0,4
  envoi et 0,02–0,17 création de surface par image dans le journal de MK7) : ≈ 0,3–1,2 ms ; E14 rend à MK7 la
  réduction de la passe du bas d'E08 (≈ 27 Mo, ≈ 0,6 ms) qu'E08 seul ne lui donnait pas ; E15 dépend de la part
  de textures à un seul niveau dans MK7 (`lod_free`) ; E11 allège le CPU (écritures de descripteurs −97 %) et
  supprime la croissance des pools de descripteurs au départ de la course (à-coup de 95 ms dans le journal, en
  partie lié aux 7 créations de pools : à confirmer).
- Énergie (projection) : −161 Mo/image sur mk7d ×10, soit −9,7 Go/s de trafic mémoire à 60 i/s, de l'ordre de
  −0,3 à −0,5 W de DRAM à 35–50 pJ/octet.
- Total : ≈ 22 ms projetés à froid → ≈ 15–20 ms selon le recouvrement réel de MK7 (élimination des surfaces
  cachées), son pochoir et ses envois ; ×10 à 60 i/s n'est atteint que dans le haut de la fourchette favorable ; sous
  `thermal=2` le même travail coûte jusqu'à +44 % (mesure IPA 855).

**Pistes laissées, avec leur raison.**
- *Transferts en milieu de passe* (E13 du conseiller guidé) : une copie ou un blit qui ne lit rien de ce que la
  passe a dessiné et n'écrit rien de ce qu'elle a lié pourrait aller dans le prologue (≈ 134 Mo par coupure
  évitée à ×10) ; seuls les deux transferts d'écran de MK7 sont connus et ils lisent la surface que la passe
  vient de dessiner. Non fait sans preuve : `xfer_other` (E16) dira si les 0,2–0,5 transferts en trop de MK7
  lisent une autre surface.
- *Transfert de l'écran du bas différé jusqu'à la composition* (≈ 33 Mo à ×10) et *composition directe par le
  frontend* (≈ 25 Mo) : changements d'interface ou de suivi des dangers trop larges pour le gain.
- *CPU, JIT, synchronisation* : le GPU limite (journal : GPU 17,7–24,4 ms, CPU d'émulation 4,8–6,1 ms, attente
  du fil Vulkan à `TickFrame` 1,3–1,4 ms). Plus de parallélisme CPU/GPU ne relève pas le débit tant que le GPU
  limite ; l'attente de `TickFrame` protège le ramassage des surfaces retirées. JIT arm64 : la séquence d'accès
  mémoire est déjà de 5 instructions en ligne (table de pages, sans appel) ; les pistes restantes ont été
  écartées pour de bonnes raisons (table à décalage absolu : −1 instruction par accès mais +8 Mio par
  processus ; fastmem : miroir de 4 Gio et gestionnaire d'exceptions indisponible ; cache non saturé ; liaison
  de blocs, pile de retour et répartition rapide actives). E12 donnera sur iPhone les octets ARM64 par
  instruction invitée pour choisir une optimisation mesurée plutôt que supposée.
- *Profondeur compressible* (plus gros levier restant côté appareil) : servir une surface D24S8 dont le pochoir
  est virtuel par une image D32F seule (sans `PixelFormatView`, donc compressible sans perte par le GPU Apple),
  recopiée dans l'image D32F + S8 dès qu'un dessin écrit le pochoir ou qu'un autre usage la lit. ≈ 1,5–2 ms à
  ×10 si MK7 n'écrit jamais son pochoir et si la compression divise par 2–3 le trafic de profondeur. Non fait :
  invisible sur lavapipe (aucune compression), variantes de pipelines au format D24 compilées en course à la
  première session, nombreux chemins de copie ; `stencil_virtual` et `stencil_dropped` du prochain journal
  disent d'abord si MK7 y a droit.

**Vérifié pour la septième série (30 novembre–1ᵉʳ décembre 2026, hôte Linux x86-64, 2 cœurs partagés).**
- Correctif régénéré (`git diff --abbrev=7`) à chaque expérience gardée ; la version finale, appliquée à l'arbre rc5
  de base, redonne exactement l'arbre compilé (`diff -r` vide) : 59 fichiers, +3678/−289,
  `bc814b86304f35a20c274cc5d3b4c3b03fa5834a32629c0f8c6175f81941ea30` ; en-tête ABI inchangé (`84c59f24…`).
  Fichiers du backend arm64 de Dynarmic (E12) vérifiés en syntaxe avec le compilateur croisé aarch64.
- Compilation hôte complète d'`azahar_libretro` (clang 18, `-Wall -Werror` du projet) après chaque expérience ;
  fichiers changés vérifiés avec `-DIOS` (syntaxe, mêmes options).
- Banc : 35 charges, images et son identiques sur toutes les charges déterministes à chaque étape ; deux exécutions
  de la base identiques une fois alignées.

Non vérifié : image, FPS, mémoire et chaleur sur iPhone (la compilation iOS est faite par le job `source-cores`
du commit qui livre cette série) ; égalité de `[[position]].z` et de la profondeur rasterisée sur l'A18 Pro
(garantie par la spécification, à confirmer par capture) ; jeux commerciaux, sauvegardes, fermeture et reprise.

## Performances : huitième série, effacement par dessin (1er décembre 2026)

**Point de départ mesuré (journal du 1er décembre, série 7 sur iPhone, Mario Kart 7 EUR Rev 2, A18 Pro,
×8 par profil, portrait 2000×2400 = composition ×5).** `thermal` 0 au lancement, 1 à 37,5 s, jamais 2 (le
journal de la série 6 était à 2 dès le lancement : comparaison indicative seulement). Fenêtres de course
(`disp_scale=8`), la fenêtre de 75,8 s contenant 3,8 s d'arrière-plan étant écartée :

| fps | p50 / p95 / p99 | `max` | `gpu_ms` | `cpu_ms` | `worker_ms` | `handoff_ms` | `draws` | `stencil` | `alpha_test` |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 58,6 | 16,72 / 19,03 / 24,23 | 167,9 | 7,67 | 5,01 | 1,91 | 7,23 | 305,5 | 48,4 | 73,0 |
| 46,0 | 19,73 / 31,36 / 88,59 | 370,5 | 12,23 | 7,22 | 3,92 | 6,87 | 243,4 | 43,4 | 45,1 |
| 52,1 | 16,88 / 25,90 / 39,61 | 442,4 | 13,54 | 6,51 | 3,32 | 5,57 | 247,5 | 87,2 | 42,5 |
| 59,0 | 16,71 / 18,43 / 21,67 | 113,4 | 9,96 | 5,12 | 1,71 | 7,11 | 315,1 | 64,2 | 51,8 |
| 58,9 | 16,64 / 18,77 / 26,44 | 117,1 | 9,94 | 5,50 | 1,68 | 8,21 | 300,1 | 67,8 | 57,4 |
| 58,8 | 16,77 / 18,84 / 21,17 | 232,0 | 7,39 | 5,22 | 1,47 | 7,80 | 283,5 | 54,1 | 67,8 |
| 59,8 | 16,71 / 18,97 / 20,79 | 35,4 | 8,99 | 5,26 | 1,49 | 9,59 | 318,9 | 50,2 | 62,6 |

Constats (journal ; définitions relues dans le code) :
- série 7 active (`fs_depth=0`, `trimmed>0`) ; `rt_mpx` = `drawn_mpx` = 14,7 ; `gpu_ms` 7,4–13,5 contre 17,7–24,4
  pour la série 6, `fence_wait_ms` 0,04–3,0 contre 12,6–13,2 ;
- la ligne `[rb-perf]` était **coupée à 1023 octets** par `HostLog` (`char buffer[1024]`, `LibretroCoreHost.m`) :
  aucun champ du second tour de la série 7 (`hoisted_uploads`, `desc_reused`, `lod_free`, `xfer_*`) n'est arrivé ;
- toutes les coupures de passe viennent des transferts (`split_other` = `rp_blits` = `transfers` = 2,5,
  `split_upload` = `split_surface` = 0), `resumed` 1,5 ; `fills` = `folded` = 0 en course : **MK7 efface par dessin**,
  et chaque passe charge la couleur, la profondeur et le pochoir que son premier dessin remplace ;
- MK7 écrit son pochoir à chaque image (`stencil` 39–87, `stencil_virtual=0`) : la piste « profondeur D32F
  compressible quand le pochoir est virtuel » est fermée pour MK7 ;
- fenêtres lentes : GPU (12,2–13,5 ms), CPU d'émulation (6,5–7,2) et attente du fil Vulkan à `TickFrame`
  (3,3–3,9 contre 1,5–1,9) montent ensemble ; cpu + worker + présentateur ≈ 18 ms > 16,7. Le présentateur attend un
  drawable (≈ 9,6 ms à 59,8 i/s) : la contre-pression GPU (cœur + Metal) apparaît là, pas dans `fence_wait_ms` ;
- à-coups de 113–442 ms par fenêtre ; JIT +11 507 blocs et +350 ms de compilation en 60 s de course ; aucune
  mesure des créations de pipelines (le fil Vulkan attend un pipeline en compilation, puis le fil d'émulation) ;
- `fs_scissor` = `draws` : le compteur compte aussi le mode Include, devenu ciseau Vulkan (E03) ;
- après le menu (37–41 s), JIT recréé (+64 741 blocs, 773 ms) et cache de pipelines rechargé : action du frontend.

**Référentiel.** Banc de la série 7 (`tools/azahar_bench`), reconstruit à l'identique : archive rc5
(`09a441d9…`), correctif `bc814b86` régénéré octet pour octet, cœur hôte (clang 18), devkitARM et exemples
citro3d `be2001f`. Base reproduite : rbstress ×10 334,09 Mo/image, mk7d ×10 387,85 Mo/image, comme au README de la
série 7. Ajouts au banc :
- **poison** (`RBH_POISON=1`) : tout chargement `DONT_CARE` devient un `CLEAR` et toute valeur de `CLEAR` est
  remplacée, à des valeurs qu'aucun jeu ne dessine ; deux cœurs comparés sous poison ne donnent les mêmes images que
  si ce qu'une passe ne charge pas est entièrement réécrit (lavapipe garde l'ancien contenu sous `DONT_CARE` et ne
  verrait rien sans lui) ;
- `rbstress_cover` (17 cas, plan de pochoir réel) et `rbstress_cover_vs` (mêmes cas, plans virtuels E07) : une
  cible 64×64 RGB565 + D24S8 par cas, premier dessin = le cas, puis des sondes dont le résultat dépend de ce qui
  est gardé (cube GREATER, quads à profondeur 0,25 GREATER et 0,75 LESS, pochoir EQUAL, bande mélangée) ; l'écran du
  haut montre les 17 textures. Cas positifs : quad plein écran au plan lointain, à l'intérieur, en strip, indexé,
  pochoir remplacé partout ; négatifs : quad partiel, tourné vers l'arrière, test alpha, ciseau plus petit, quad
  traversant le plan lointain, test de pochoir, viewport plus petit que la cible, masque de pochoir partiel, quad
  mélangé (couleur), quad texturé (couleur), tests de profondeur GREATER et LEQUAL (cas 15 et 16, ajoutés après
  la relecture) ;
- modèle MoltenVK corrigé : un `DONT_CARE` sur une zone partielle charge, comme un `CLEAR` ; compteur
  `desc_binds_same` ; opérations de chargement dans `RBH_PASSLOG` ;
- `cubemap` ajouté aux charges non déterministes (deux exécutions de la base diffèrent de 3–5 images au démarrage
  sur cet hôte) ; `stereoscopic_2d` a différé une fois sous forte charge, identique sur 3 + 6 relances ;
- défaut noté, laissé pour garder la comparaison : les quads HUD de `rbstress_mk7c`/`mk7d` (OrthoTilt à z = −0,5)
  sont découpés (0 échantillon).

**Boucle AutoResearch (orchestrateur, 15 itérations budgétées ; journal
[`azahar-s8-autoresearch.tsv`](../../docs/evidence/azahar-s8-autoresearch.tsv)).** Métrique : octets et
`proj_ms` (mêmes constantes que la série 7) de mk7d à ×8 (résolution du journal) et ×10. Garde : images et son
identiques sur toutes les charges déterministes **en mode normal et sous poison** ; passes, barrières,
soumissions, allocations, images et pipelines jamais en hausse. Sensibilité de la garde prouvée : quatre variantes
volontairement fausses (couverture géométrique sautée, avant et après G1-V ; rectangle de la zone ignoré ; masque de
pochoir ignoré) et l'état fautif trouvé par la relecture sont rejetés sous poison (56/56 images), le masque ignoré
même sans poison.

| # | Axe | Expérience | Travail compté (banc) | Fidélité | Décision |
| --- | --- | --- | --- | --- | --- |
| 0 | — | Base série 7 (`bc814b86`) | mk7d ×8 248,23 Mo, `proj_ms` 7,25 ; ×10 387,85 Mo, 11,32 | — | référence |
| 1 | mesure | M1 : ligne `[rb-perf]` en deux lignes < 1023 octets ; `scissor_excl`, `over20`, `over33`, `pipelines`, `pipeline_ms`, `pipeline_wait_ms` | aucun changement de travail (33 charges) | identique | gardée |
| 2 | GPU | G1 : premier dessin d'une passe qui couvre tout le viewport → profondeur `CLEAR`(valeur écrite) ou `DONT_CARE`, couleur `DONT_CARE` si aucun sommet n'est près d'un plan de profondeur | mk7d ×10 387,85 → 318,73 Mo (−17,8 %) ; rbstress ×10 −11,5 % | identique, normal + poison | gardée |
| 3 | CPU | Liaisons d'ensembles de descripteurs redondantes à sauter | `desc_binds_same` = 0 (offsets dynamiques changés à chaque dessin) | — | rejetée, mesurée |
| 4 | GPU/CPU | G1-S pochoir `CLEAR`(référence) si remplacé partout ; sommets évalués par l'interpréteur PICA | +60 k instructions par quad évalué au lieu d'une compilation JIT de 24 M (à-coup) ; cas 12 : pochoir effacé | identique, normal + poison | gardée |
| 5 | GPU | G1-C couleur `CLEAR`(couleur du dessin) au plan lointain si TEV = Replace(primaire), sommets d'une couleur, sans brouillard | mk7d : couleur des passes du haut et du bas non chargée | identique, normal + poison | gardée |
| 6 | GPU | G1-V : G1 aussi sur les plans de pochoir virtuels (même effacement, même store du plan) | `rbstress_cover_vs` : `CC/C`, `DD/C`, `LD/C`, `LC/C` selon le cas | identique, normal + poison | gardée |
| 7 | garde | Suites complètes (38 charges ×1/×8/×9/×10), normal + poison ; syntaxe `-DIOS` | mk7d ×8 → 181,87 Mo (−26,7 %), `proj_ms` 5,77 (−20,4 %) ; ×10 → 284,17 Mo (−26,7 %), 9,02 (−20,3 %) ; rbstress ×8 −17,2 % ; hazards −19,5 % | identique | état intermédiaire |
| 8 | revue | Relecture indépendante à contexte neuf (lecture seule) | **défaut critique** : la couleur ignorait le test de profondeur (quad plein écran testé GREATER/LEQUAL en début de passe → couleur abandonnée là où le test échoue) ; corrigé, avec 4 corrections mineures (ci-dessous) | nouveaux cas 15/16 : l'état fautif (`g1i`) est rejeté sous poison (56/56), l'état corrigé identique | corrigée |
| 9 | garde | Suites complètes finales (40 charges), normal + poison ; syntaxe `-DIOS` et `-DENABLE_FREECAM` | inchangé après corrections : mk7d ×8 248,23 → 181,87 Mo (−26,7 %), `proj_ms` 7,25 → 5,77 ; ×10 387,85 → 284,17 Mo, 11,32 → 9,02 ; rbstress ×8 213,82 → 176,96 Mo (−17,2 %), ×10 334,09 → 276,49 ; hazards −19,5 % | identique, normal + poison | état final |

**Corrections de la relecture.** (1) Couleur abandonnée ou effacée seulement si le test de profondeur ne peut
pas échouer (sans attachement de profondeur, test inactif ou ALWAYS), aussi dans le préfiltre CPU. (2) Les plages
d'index et de sommets sont vidées (`FlushRegion`) avant leur lecture sur CPU, comme le fait le chemin GPU ; dessin
refusé si une plage dépasse la mémoire ou si un attribut serait « retenu » (`VertexLoader::LoadsEveryAttribute`).
(3) Rien sans `shaders_accurate_mul` (sinon 0 × inf vaut NaN sur le GPU et 0 dans l'interpréteur). (4) Masque RGB
sans alpha accepté seulement pour un RGB565 stocké en R5G6B5 (pas un repli RGBA8). (5) MoltenVK sur un GPU autre
qu'Apple : seulement des passes non réduites sur des images de la taille du framebuffer. (6) Compilation avec
`ENABLE_FREECAM` (typedefs inutilisés sous `-Werror`). Point discuté et gardé : là où un arrondi GPU découperait le
quad à un plan de profondeur, un `CLEAR` donne la valeur du dessin (ce que fait le matériel) et non l'ancienne
valeur ; ce cas suppose que le CPU et le GPU tombent de part et d'autre du plan, il n'apparaît sur aucune charge.

**Changements du cœur (`rewindbox-jit.patch`).**

| Chantier | Fichiers | Ce qui change | Exactitude |
| --- | --- | --- | --- |
| Mesures M1 | `renderer_vulkan`, `vk_rewindbox_perf.h`, `vk_graphics_pipeline`, `vk_pipeline_cache`, `vk_rasterizer` | Ligne `[rb-perf] azahar` (inchangée jusqu'à `drawn_mpx`) puis `[rb-perf] azahar draws` (champs de la série 7 à partir de `draws`, `scissor_excl`, `over20`/`over33` = images de plus de 20 / 33,4 ms dans la fenêtre, `pipelines`, `pipeline_ms`, `pipeline_wait_ms` = attente du fil Vulkan sur un pipeline en compilation, `cover_*`) | Mesure seule |
| Couverture sur CPU | `rasterizer_interface.h` (`DrawCover`, `SetDrawCover`, `WantsDrawCover`), `pica_core` (`ComputeDrawCover`, `cover_engine`) | Pour un dessin de deux triangles (liste de 6, strip ou fan de 4, indexé ou non, topologie Shader sans GS) qui écrit la profondeur sans test bloquant ou toutes les couleurs, quand il peut ouvrir une passe (aucune passe ouverte ou autres cibles) : sommets passés par l'interpréteur PICA ; aucun hors du volume de découpage, aucun triangle éliminé (règle de `RasterizerSoftware`), union = rectangle aligné contenant [−1, 1]² à 1e-5 près, deux triangles partageant une diagonale. Indique si z/w est le même partout (`flat`), loin des plans (`inside`), et la couleur commune des sommets | Les centres de pixels sont à ½ pixel du bord du viewport, bien plus que la tolérance |
| État du dessin | `vk_rasterizer` (`Draw`, `TevReplacesWithPrimary`) | Refus si test alpha, ciseau extérieur, test de pochoir pouvant échouer, ombre, multi-échantillonnage. Profondeur : test toujours vrai et écriture → `DONT_CARE` (`inside`) ou `CLEAR` à −z/w (`flat`, carte identité, tampon Z). Couleur : test de profondeur qui ne peut pas échouer, tous canaux (RGB pour un RGB565 natif), sans mélange ou mélange ADD/ONE/ZERO, opération logique Copy, sans émulation, pas de Gas → `DONT_CARE` (`inside`) ou `CLEAR` à la couleur arrondie (TEV Replace(primaire), sommets d'une couleur, sans brouillard). Pochoir : test ALWAYS, opération REPLACE après une profondeur toujours réussie, masque 0xFF → `CLEAR` à la référence | Ce qu'un `CLEAR` met n'est visible que sur des pixels qu'un arrondi GPU aurait découpés au plan : ils prennent la valeur du dessin au lieu d'un contenu périmé |
| Début de passe | `vk_render_manager` (`PassCover`, `GetRenderpassCover`, `BeginRendering`, `BeginRenderingVirtualStencil`) | Seulement pour une passe qui commence, zone = framebuffer entier (sinon MoltenVK charge), rectangle du ciseau ⊇ zone : passe compatible aux opérations de chargement réduites ; plans virtuels : même effacement et même store du plan | Passes compatibles (mêmes formats, mêmes échantillons) ; la passe logique reste celle du framebuffer pour la suite |

**Projections A18 Pro (non mesurées), MK7 ×8.** Si MK7 efface par un quad plein écran au premier dessin de ses
2,5 passes par image (`drawn_mpx` 14,7) : profondeur non chargée ≈ 59 Mo/image (≈ 1,3 ms à 45 Go/s), pochoir
+15 Mo s'il est remplacé, couleur +29 Mo si elle est plate ou loin des plans, soit 59 à 103 Mo/image (−20 à −35 %
des passes), 3,5 à 6,2 Go/s de trafic DRAM en moins à 60 i/s (≈ 0,12 à 0,31 W à 35–50 pJ/octet). ×10 : 92 à 161
Mo/image. Rien si son effacement n'est pas un quad plein écran en premier dessin (ciel en maillage, par exemple) :
`cover_depth`/`cover_color`/`cover_stencil` du prochain journal le disent.

**Pistes laissées, avec leur raison.**
- *Écritures de profondeur mortes* (la passe suivante efface par dessin) : la preuve n'arrive qu'à la passe ou à
  l'image suivante, après l'envoi au fil Vulkan ; il faudrait retenir le travail d'une image entière.
- *Couleur `DONT_CARE` au plan lointain* : un arrondi GPU de z (FMA) pourrait découper le quad et laisser un trou de
  contenu indéfini ; seule la couleur plate exactement connue est effacée.
- *Coût CPU par dessin* (≈ 12,5 k instructions x86, dont 42 % dans `GetFramebufferSurfaces` et `~FramebufferHelper`) :
  ≈ 0,2–0,3 ms par image à gagner, au prix d'une mémorisation risquée des invalidations du cache de surfaces.
- *Profondeur compressible* : fermée pour MK7 (pochoir écrit à chaque image).
- *Transferts hors passe (E13)*, *2,5 transferts par image* : `xfer_drawn`/`xfer_other` arrivent enfin dans le journal.
- *Tampon de `HostLog` (1024 octets) côté application* : laissé ; la ligne du cœur est scindée (aucune IPA).

**Vérifié pour la huitième série (1er décembre 2026, hôte Linux x86-64, 4 cœurs partagés).**
- Banc reconstruit (archive rc5 `09a441d9…`, correctif `bc814b86` régénéré octet pour octet, base identique au
  README de la série 7) ; correctif final régénéré (`git diff --abbrev=7`), appliqué sur l'archive rc5 vierge :
  arbre identique à l'arbre compilé (`diff -r`), 65 fichiers, +4340/−295,
  `6bf08dca28f7079874058a283a4c9749ba9b15344180adb5f02e5009b64421f3` ; en-tête ABI inchangé (`84c59f24…`).
- Compilation hôte complète d'`azahar_libretro` (clang 18, options du projet) après chaque expérience ; fichiers
  changés vérifiés en syntaxe avec `-DIOS` et avec `-DENABLE_FREECAM`.
- Suites finales (40 charges ×1/×8/×9/×10, état final contre série 7) : images et son identiques en mode normal et
  sous poison ; aucune hausse de passes, barrières, soumissions, allocations, pipelines (de rares créations d'image
  en cours d'exécution varient d'une exécution à l'autre, base comprise : minutage du ramasse-miettes de l'hôte).
- Charges adversariales : état final identique à la base sur `rbstress_cover` et `rbstress_cover_vs`, ×1 et ×8,
  normal et poison ; opérations de chargement par cas conformes (journal des passes) ; cinq états faux rejetés.
- Coût CPU (callgrind, `RunLoop`, 40 images de rbstress) : +4,6 M instructions par rapport à la série 7, soit
  ≈ 60 k par quad évalué (deux par image ici).

Compilation iOS de la huitième série : run [46642012542](https://github.com/TarbleFR/RewindBox/actions/runs/46642012542)
(commit `69ef1490`, Xcode 26.3), réussi ; artefact `LibretroCores-69ef1490c0c713cc7b9110d9ed3bf8686512eb63` (id
15486129901, 56 564 777 octets, `sha256:add8d440…55cbfa`), épinglé dans `COLLECTIONS`. `azahar_libretro` :
`c45a829a5fa7c2295a733222b59748b5edc1f6be2828d9a717a67f712ef64e00`, 17 137 712 octets (32 784 de plus que la série 7),
arm64 iOS 14.0, interface JIT 1, export d'installation, `sourcePatchSha256` `6bf08dca…` ; comparée membre par membre à
la collection 15450099855 de l'IPA 866 : seuls ce cœur, `identity.json` et `LIBRETRO_CORES.txt` diffèrent.

**Non vérifié.** Image, FPS, mémoire, chaleur et énergie sur iPhone (aucune IPA produite) ; que MK7 efface bien par
un quad plein écran en premier dessin de ses passes (`cover_*` du prochain journal) ; comportement de Metal sur les
pixels d'une image hors de la zone de rendu sous `CLEAR`/`DONT_CARE` sur l'A18 Pro (attendu : rien, tuiles de la
cible seulement) ; jeux commerciaux autres que la disposition modélisée de MK7.

## Performances : neuvième série, campagne AutoResearch multi-axes (2 décembre 2026)

Campagne AutoResearch en mode orchestrateur sur la base de la huitième série (`6bf08dca`, Azahar 2127.0-rc5, banc
déterministe [`tools/azahar_bench`](../../tools/azahar_bench), lavapipe + `callgrind` x86-64 + validation Khronos +
`spirv-val`) couvrant les 10 axes sélectionnés sans réduction de résolution interne (`×8`/`×9`/`×10`), ni perte de
fidélité visuelle ou audio. Budget : 17 essais réalisés sur un plafond de 50 (16 gardés, 1 rejeté), journal complet dans
[`docs/evidence/azahar-s9-autoresearch.tsv`](../../docs/evidence/azahar-s9-autoresearch.tsv).

| Lot (exp.) | Axes | Fichiers clés | Changements retenus | Effet mesuré (proxy hôte vs série 8) |
| --- | --- | --- | --- | --- |
| SPIR-V fragment (`01`–`04`, `06`) | GPU, Shaders, Thermique | `spv_fs_shader_gen.{h,cpp}` | Cache `SampleTexUnit[0..3]` par fragment, `DefineTexSampler` à la demande (`-DENABLE_OPT=OFF` sur iOS), suppression `WriteDepth`/opérandes TEV/`combiner_buffer` morts, cache `PrimaryColor`/`Constant`, élision `Byteround`/`*1.0`/clamp redondants, DCE/hissage `WriteLighting` + LUT constant, chemin direct `vec4` TEV (clamp `Modulate` conservé ; `05` rejeté pour écart pixel), `EmitTexSample` en ligne, nettoyage `ProcTex` | `mk7d-x10` ALU `2,627 → 1,024 ms` (`−61,0 %` avec `08`), `fs_ginstr` `2,825 → 1,101` (`−61,0 %`) ; `proctex` ALU `−61,3 %` ; `weighted` `8,8405 → 7,4541` (`−15,68 %`) ; `spirv-val` 37/37 OK |
| Caches & PSO (`07`, `11`) | Shaders, RAM, I/O, Fluidité | `pica_fs_config.cpp`, `glsl_fs_shader_gen.cpp`, `vk_shader_disk_cache.{h,cpp}`, `vk_pipeline_cache.{h,cpp}` | Canonicalisation des champs morts `FSConfig` (hash conservé), GLSL `RESERVE_SIZE` `8 Mio → 32 Kio` + `WriteDepth` mort ; chemin rapide 1-entrée `GetPipeline`, sauvegarde périodique atomique (`.tmp` + `rename`) du `VkPipelineCache` sur worker (survie aux arrêts brutaux iOS), `WaitForRequests` dans `SwitchCache`, `cached_file_data.shrink_to_fit()` | 38 charges : `pipelines` `390 → 322` (`−17,44 %`), `shader_modules` `308 → 280` (`−9,09 %`) ; `GetPipeline` `−83,7 %` Ir/draw ; froid → chaud `22 → 0` modules en jeu |
| Affichage zéro-copie (`08`) | FPS, GPU TBDR, Thermique, Fluidité | `vk_texture_runtime.{h,cpp}`, `vk_rasterizer.cpp`, `renderer_vulkan.{h,cpp}`, `rasterizer_cache.{h,_base.h}` | Transfert d'affichage différé (`PinnedSlot`/`DeferredBlit`), rotation d'anneau sur `Clear`/`pass_cover`, suivi `StaleTail` exact pour cible partagée MK7, matérialisation paresseuse en cas d'écriture partielle ou de lecture hors rectangle propre | `weighted` `7,4541 → 5,7595` (`−34,85 %` cum) ; `mk7d-x10` `284,17 → 215,05 Mo/image` (`−69,12 Mo`), `passes` `5 → 3`, `barriers` `8,14 → 4,14` ; `rbstress-x10` `276,49 → 207,37 Mo/image` |
| Couverture & Fan GPU (`09`) | GPU TBDR, FPS, Compatibilité | `pica_core.cpp`, `vk_rasterizer.{h,cpp}`, `vk_instance.{h,cpp}` | `DrawCover` étendu aux 1-triangle plein écran, `Source::Constant` et chemin SW-VS/immédiat ; émulation `TriangleFan` en `TriangleList` indexé GPU quand `!IsTriangleFanSupported()` (MoltenVK/Metal) | `rbstress_cover_ext` : `att_load −27,0 %`, `mb −27,8 %` (`−29,3 %` SW-VS) ; 0 écart pixel/son sous `RBH_POISON=1` y compris Fan forcé |
| Contrat Vulkan (`10`) | Stabilité, Shaders, Fluidité | `libretro_vk.cpp`, `vk_graphics_pipeline.cpp`, `vk_texture_runtime.cpp` | Négociation complète dans `CreateVulkanDevice`/`LibRetroVKInstance` (`driverID`, `features2`, `extended_dynamic_state`, `timeline_semaphore`, `robustness2`, `pipeline_cache_control`, `portability_subset` complet), `sampleShadingEnable` borné à `sample_count > 1`, `aspectMask` profondeur+pochoir dans `MaterializeStencil` | Validation Khronos : `825 / 509 / 1106 → 0` erreur et `0` avertissement sur 5/5 charges |
| Chemins chauds CPU (`12`–`14`) | CPU, GPU, Architecture | `rasterizer_cache.h`, `dirty_regs.h`, `vk_pipeline_cache.{h,cpp}`, `vk_blit_helper.{h,cpp}`, `shader_setup.{h,cpp}`, `shader_uniforms.{h,cpp}`, `vk_rasterizer.{h,cpp}`, `vk_resource_pool.{h,cpp}` | `cache_epoch` dans `RasterizerCache` (`last_fb`, `tex_cache` 8 entrées, 2 entrées `InvalidateRegion`, garde `dirty_regions` O(1)) ; `DirtyRegs::CheckFragmentShader()`, `CachedSetRing` 8 slots/tick + `bindDescriptorSets` borné au sous-intervalle sale ; `VSPicaUniformData::UpdateFromRegs()` incrémental, `StreamBuffer::WouldWrap()`, cache `SetupFixedAttribs`, `DescriptorHeap` sans `eFreeDescriptorSet` + `current_pool` persistant | `callgrind` 12 images : `ProcessCmdList −36,4 %` (`mk7d`) / `−38,0 %` (`rbstress`), `Draw −55,8 %` / `−56,7 %`, `GetFramebufferSurfaces −69,0 %`, `GetTextureSurface −69,7 %`, `UseFragmentShader −87,3 %`, `UploadUniforms −40,8 %`, `WorkerThread −0,7 %` ; `desc_writes` `−31,2 %` (`mk7d-x10`), `−49,0 %` (`hazards-x1`) |
| JIT ARM11 (`15`) | CPU/JIT, Stabilité | `arm_dynarmic.{h,cpp}`, `core.h`, `vm_manager.cpp`, `cheats.{h,cpp}`, `ldr_ro.cpp`, `rpc_server.cpp`, `svc.cpp` | `DynarmicUserCallbacks::IsReadOnlyMemory(VAddr)` strictement sur `MemoryState::Code` en lecture seule (+8 o), gardes GDBStub/CheatEngine/PLGLDR, invalidation `ClearInstructionCache()` sur mutations VMA/CRO/`MapProcessMemoryEx` et époque atomique `jit_cache_epoch` (cheats/RPC inter-fils) | `callgrind` 12 images : `ARM_Dynarmic::Run −2,4 %` (`mk7d` `−15,4M` Ir et `rbstress` `−20,8M` Ir), coût de compilation `0,31M` Ir |
| Mémoire unifiée (`16`) | RAM, Thermique, Stabilité | `vk_stream_buffer.{h,cpp}`, `vk_texture_runtime.cpp`, `vk_rasterizer.cpp` | Croissance dynamique sûre `StreamBuffer` (`can_grow`, `RetiredBuffer` gardés mappés jusqu'à `IsFree(tick)` via `CollectRetired()`), capture par valeur des `vk::Buffer`, redimensionnement `upload 512 → 32 Mio`, `stream 64 → 16 Mio`, `download 16 → 8 Mio` | Tampons fixes `604,125 → 68,125 Mio` (`−536,0 Mio = −88,7 %`, `~−459 Mio` net après anneau ×10) ; croissance forcée vérifiée `16 → 1024 Kio` / `128 o → 1024 Kio` à 0 erreur Khronos |
| Durcissement post-audit (`17`) | Stabilité, Compatibilité | 25 fichiers (voir journal) | Audit adversarial indépendant avant intégration : 15 défauts (4 critiques, 5 hauts, 5 moyens, 1 bas) tous corrigés — `PinnedSlot` dans `Surface::ScaleUp` (détachement `Type::Base` après `BlitScale` + reset inconditionnel), garde `CanRecycle`/`PrepareForRecycle`, `view_generation` et générations `FramebufferParams` élargies `u8 → u32`, amorçage `vs_pica_data` dans ctor + `GPU::RecreateRenderer`, restriction `IsReadOnlyMemory` à `MemoryState::Code` + `jit_cache_epoch` atomique + crochets CRO/SVC/RPC, garde `WouldWrap` dans `SetupFixedAttribs`, alignement `will_cover_color` (`PredictedPass`/`HasDeferredClearFor`), matérialisation en tête de `EnsureShaderStorage`, `min_required_size` dans `CreateBuffers`, échantillonneur de minification par écran sous iOS, suivi `ScreenInfo::active_pin`, `NotifyPipelineCreated` dans `InitPLCache`, copie complète `PortabilitySubsetFeaturesKHR` + vérif pointeurs EDS/`vkWaitSemaphoresKHR`, retour zéro anticipé `DefineTexSampler(unit 0 Disabled)` | 0 défaut résiduel connu ; aucun gain proxy perdu |

**Essai rejeté.**
- *Exp 05* : l'élision du `FClamp` sur `TEV::Modulate` a provoqué des écarts pixel sur `mk7d-x10` (16 images), `rbstress-x10` (16) et `normal_mapping-x1` (3) — écartée immédiatement et corrigée en Exp 06 en conservant le clamp `Modulate`.

**Vérifié pour la neuvième série (2 décembre 2026, hôte Linux x86-64).**
- Correctif final régénéré (`git diff --abbrev=7` sur rc5 vierge) : 86 fichiers, +8042/−1051 (delta série 9 seule : 46 fichiers, +3802/−856), SHA-256 `35a636787be45e9f31b3868bc5e4c8bb78b42c5ed1425c914c0414f995270bfa` ; application aller-retour `git apply --check` + `git apply` sur l'arbre rc5 vierge identique octet pour octet à l'arbre compilé (`diff -rq --no-dereference`) ; en-tête ABI inchangé (`84c59f24…`).
- Suite complète `tools/azahar_bench/suite.sh` (38 charges ×1/×8/×9/×10 contre base série 8) : **`ALL_FIDELITY_OK`** (36/36 charges déterministes, 0 écart image/audio), **`GUARDS_OK`**, `WEIGHTED_PROJ_MS` `8,8405 → 5,7595` (`−34,85 %`), `mk7d-x10` `9,017 → 5,848` (`−35,1 %`), `rbstress-x10` `8,575 → 5,627` (`−34,4 %`), `rbstress-x8` `5,449 → 3,531` (`−35,2 %`), `rbstress-x9` `6,746 → 4,455` (`−34,0 %`), `cover-x8` `−50,0 %`, `cover_vs-x8` `−51,3 %`, `particles-x8` `−50,7 %`.
- Charges adversariales `RBH_POISON=1` : 6/6 charges (`mk7d-x1`, `rbstress-x1`, `cover-x1`, `cover_vs-x1`, `hazards-x1`, `rbstress_cover_ext`) à 0 écart image/audio.
- Validation Vulkan Khronos (`VK_LAYER_KHRONOS_validation`) : 0 erreur et 0 avertissement sur 5/5 charges (+ 3 tests de croissance forcée `StreamBuffer`).
- `spirv-val` : 37/37 shaders SPIR-V valides (`bad=0`).
- Portabilité syntaxique (`clang++ -fsyntax-only`) : 27/27 unités de traduction modifiées valides avec `-DENABLE_FREECAM` et 27/27 avec `-DIOS`.
- Profilage CPU `callgrind` (12 images appariées) : gains cohérents sur `mk7d` et `rbstress` sans régression `WorkerThread` (`−0,7 %`).

Compilation iOS de la neuvième série : run [46961077675](https://github.com/TarbleFR/RewindBox/actions/runs/46961077675)
(commit `4507c066`, Xcode 26.3, 17m18s), réussi ; artefact `LibretroCores-4507c066144ccb84b8d2f6a2839e5fdf1ef18365` (id
`15651215393`, 56 600 211 octets, `sha256:679c55e0…075695e`), épinglé dans `COLLECTIONS`. `azahar_libretro` :
`d7e577a27aebec23ffc20beb6220d374ee46e0c7d861ac58326285eaac23d011`, 17 186 928 octets (+49 216 par rapport à la série 8),
arm64 iOS 14.0, interface JIT 1, export `_rewindbox_libretro_jit_install`, `sourcePatchSha256` `35a63678…` ; comparée
membre par membre à la collection `15486129901` (série 8) : seuls `azahar_libretro`, `mednafen_psx_hw_libretro`
(Beetle PSX HW ×16), `mednafen_psx_libretro`, `identity.json` et `LIBRETRO_CORES.txt` diffèrent (`desmume_libretro` et
les 241 autres fichiers sont identiques octet pour octet).

**Non vérifié.** Image, FPS natifs, p95/p99 de temps d'image, `gpu_ms`, `cpu_ms`, `vk_cpu_ms`, réduction réelle de
`phys_footprint`/Jetsam, état thermique/watts soutenus (1 à 30 min), effet réel d'`extended_dynamic_state` et de
`VkPipelineCache` persistant sur les PSO Metal, et compatibilité de titres commerciaux variés (CRO, ombres, multijeu)
sur iPhone 16 Pro Max (A18 Pro) — aucune IPA produite.

## Performances : dixième série, campagne AutoResearch ×10 & sans-JIT (3 décembre 2026)

**Point de départ physique observé sur iPhone 16 Pro Max (IPA 874, Azahar série 9, Mario Kart 7 à ×8, `session.log` du 2 décembre 2026).**
- Cadence : `56,4–60,0 i/s` (`60,0 i/s` soutenus sur 6 fenêtres de 600 images entre `+45 s` et `+127 s` ; `56,4–58,3 i/s` sur les 3 fenêtres contenant des readbacks `downloads=0,06–0,12`).
- Budgets GPU/CPU : `gpu_ms` `7,56–8,22 ms` à modéré → `12,37` → `14,44–16,02 ms` soutenu (`thermal 2 → 1`) ; `cpu_ms` `5,45–6,68 ms` ; `vk_cpu_ms` `1,09–1,69 ms` ; `worker_ms` `1,01–1,65 ms` ; `frame_ms` `p50=16,67–16,86`, `p95=18,51–27,42`, `p99=19,63–41,62 ms`.
- Profil de passe : `passes=2,3–2,6`, `draws=229,5–319,3`, `alpha_test=42,6–77,0`, `stencil=42,3–62,6`, `transfers=2,30–2,50`, `fills=0,00`, `cover_color=0,00`, `cover_depth=0,00` (MK7 n'efface pas par un quad plein écran 1–2 triangles).
- Mémoire et composition au démarrage : la sortie s'alloue à `3200×3840` pendant 12 trames (`+10,292 s → +10,463 s`, copie GPU au 1er rendu) avant de passer à `1600×1920` (remise directe sans copie) ; `phys_footprint` `498,8 → 847,7 → 1363,7 → 1661,7 Mo` (`task-info=0`).

Campagne AutoResearch en mode orchestrateur sur la base immuable de la neuvième série (`35a63678`, Azahar 2127.0-rc5,
banc déterministe [`tools/azahar_bench`](../../tools/azahar_bench), lavapipe + `callgrind` x86-64 + validation Khronos +
`spirv-val` + vérifications syntaxiques `-DIOS`/`-DENABLE_FREECAM`/`aarch64`) visant à rendre le ×10 jouable à vitesse
native sans baisse de résolution ni régression du mode sans JIT (`FastInterp`). 9 essais retenus (9/9 gardés dont le
durcissement post-audit), journal complet dans [`docs/evidence/azahar-s10-autoresearch.tsv`](../../docs/evidence/azahar-s10-autoresearch.tsv).

| Lot (exp.) | Axes | Fichiers clés | Changements retenus | Effet mesuré (proxy hôte vs série 9) |
| --- | --- | --- | --- | --- |
| Œil droit en mode 2D (`01`) | FPS, GPU TBDR, Thermique | `right_eye_disabler.{h,cpp}`, `gpu.cpp`, `pica_core.{h,cpp}`, `core_settings.cpp`, `renderer_vulkan.cpp` | Câblage et durcissement de `RightEyeDisabler` (Motifs 1 + 2 sur cibles séparées, garde LCD gauche/droite/bas, bornes `GuessCmdRenderProperties`, désarmement sur toute lecture `NotifyReadRange`) + saut de `screen_infos[1]` quand la 3D stéréo est désactivée (`render_3d=Off`, `factor_3d=0`, `LeftEye`) | `stereo2d-x10-off` : `proj_ms 5,0002 → 3,4581` (`−30,84 %`), `mb_frame −29,95 %`, `mb_depth −50,0 %`, `passes 3 → 2`, `fs_ginstr −36,25 %` ; `stereo2d-x1-sbs` (stéréo active) intact (`0` diff sur 57 images) |
| LOD 2D exact (`02`) | FPS, GPU, Shaders | `shader_uniforms.h`, `glsl_fs_shader_gen.cpp`, `spv_fs_shader_gen.cpp`, `pica_fs_config.{h,cpp}`, `vk_rasterizer.cpp`, `vk_texture_runtime.h` | Remplacement d'`OpImageQuerySizeLod` + `OpLog2` + ajout de biais par `tex_lod_scale` dans `FSUniformData` (`vec2(w, h) * exp2(lod_bias)`) + chemin `lod_single_level` (signe seul `dx_dy_max - 1.0` quand `min_level == max_level`) | `mk7d-x10` `fs_ginstr −6,65 %`, `rbstress-x10` `−7,00 %`, `normal_mapping −4,62 %` ; `StructHash` inchangé |
| Codegen SPIR-V FS (`03`) | FPS, GPU, Shaders, Thermique | `spv_fs_shader_gen.{h,cpp}`, `pica_fs_config.{h,cpp}` | Analyse de vivacité TEV arrière (canaux/étages morts), `alpha_out_unused` sur `RGB565`, séparation `vec3` + alpha pour éclairage et TEV avec pliage constant alpha, réutilisation `OpFSub`/`LN` des LUT, `OpKill` alpha précoce avant éclairage/profondeur, `FMin`/`FMax` mono-borne sur `Add`/`Sub`/`MAdd`, `Byteround` `vec3` pour brouillard | Cumulé après audit (`09`) : `mk7d-x10` `fs_ginstr 1,0735 → 0,9878` (`−7,99 %`), `rbstress-x10` `1,0198 → 0,9340` (`−8,41 %`), `normal_mapping −10,39 %` ; `spirv-val` `168/168` valides |
| Pochoir virtuel & `RGB565` (`04`) | FPS, GPU TBDR, Thermique | `vk_rasterizer.cpp` | Expiration par hystérésis de 4 images (`StencilStoreHoldFrames=4`) du stockage de pochoir virtuel après arrêt des écritures, détection exacte `stencil_ops_modify` (`Keep` seul ≠ écriture), `PassCover::keeps_source` ignorant le mélange alpha sur `RGB565` natif | `rbstress-x10` `mb_stencil −14,29 %` (`−24,42 %` sur 90 images `x1`), `WEIGHTED_PROJ_MS` `5,7340 → 5,6201` (`−1,99 %` après audit) ; `RBH_POISON=1` `0` diff |
| Readback `D24S8` sans passe (`05`) | Fluidité, Latence, GPU | `vk_texture_runtime.cpp` | Suppression de `MaterializeStencil` (`clearDepthStencilImage` ×10 + 2 barrières + perte de `stencil_virtual`) dans `Surface::Download` sur `D24S8` virtuel : patch CPU de l'octet 0 dans le tampon staging 1× après `Finish()`+`Commit()` | `rbstress-x10` f10 `clear_bytes 7,68 Mo → 0`, `rbstress-x1` `mb_transfer −100 %`, `barriers −0,94 %` ; `stencil_probe` CPU exact sous `RBH_POISON=1` |
| Chemins chauds CPU/Vulkan (`06`) | CPU, Fluidité, Architecture | `vk_pipeline_cache.cpp`, `vk_rasterizer.{h,cpp}` | `BindPipeline` : masque dynamique `u16` sur fil principal + 4 chemins compacts (saut complet, fermeture 32 o `set0` seul, 64 o sans dynamique, dynamique sans copies d'état), `QueryBlendEmulation` direct sans `FramebufferConfig`, `SetupFixedAttribs` par boucle sur bits actifs + cache `f24→Vec4f` + modèle `VertexAttribute`, cache `blend_const_synced` dans `SyncDrawState` | `callgrind` 12 images (normalisé par dessin) : `SetupFixedAttribs −35,5 %` (`mk7d`) / `−35,7 %` (`rbstress`), `SyncDrawState −28,7 %` / `−28,8 %`, `ProcessCmdList −3,0 %` / `−1,2 %`, `Draw −2,9 %` (`mk7d`) ; `exp06` : `BindPipeline_Worker −7,2 %`, `Scheduler_Record −20,8 %` |
| Mode sans-JIT `FastInterp` (`07`) | CPU/Sans-JIT, FPS | `fastinterp.{h,cpp}` | Découpage de `GetOp2`/`GetOp2Fast` en chemin rapide `always_inline` (immédiat et registre `LSL #0`) et assistants `noinline` (`ShiftOp2NoCarry`/`ShiftOp2WithCarry`) éliminant la fermeture hors-ligne `ExecuteBlock::$_1` | `callgrind` 12 images `FastInterp` (`mk7d`, 1905 dessins) : `ARM_FastInterp::Run` `491,20M → 479,54M` (`−2,37 %`, `448,34M` en final), fermeture `$_1` `36,66M → 0` (`−100 %`) ; `0` diff vs JIT ; syntaxe `aarch64-linux-gnu-g++` OK |
| RAM unifiée & démarrage (`08`) | RAM, Stabilité, I/O | `libretro_window.{h,cpp}`, `vk_texture_runtime.{h,cpp}` | `#ifdef IOS` : suivi `last_composition_scale` pour appliquer immédiatement la transition initiale `0 → cap` avant l'image 0 (évite le pic `4000×4800` ~230 Mo sur 12 trames tout en gardant le lissage 12 trames sur rotations/peaux) ; réclamation des `Surface::ring_slots > 2` inactifs `> 120` ticks dans `RotateSlot()` et `DetachAllPinnedSlots()` dans `PrepareForRecycle()` | Pic startup évité et plafonnement des `ring_slots` ×10 après pic ; `0` diff, Khronos `0/0`, `-DIOS` OK |
| Durcissement post-audit (`09`) | Stabilité, Compatibilité, Shaders | `shader_uniforms.h`, `glsl_fs_shader_gen.cpp`, `spv_fs_shader_gen.cpp`, `right_eye_disabler.{h,cpp}`, `pica_core.{h,cpp}`, `gpu.cpp` | Audit adversarial indépendant (diff complet 23 fichiers) — 6 défauts corrigés : 1) `blend_color` maintenu au membre 29 / offset `1312` avant `tex_lod_scale0..pad` (membres 30–33 / offsets `1328..1352`, `static_assert(offsetof(...))`) ; 2) restauration `OpFClamp` sur `Replace(PrimaryColor)` sans `Byteround` redondant ; 3) collision profondeur toutes cibles + `non_right_depth_bufs`, garde `writes_color && depth_safe` dans `HandleSpecialReg`, taille exacte `MemoryFill` ; 4) `RightEyeDisabler::Reset()` sur chargement savestate (`GPU::serialize`/`PicaCore::serialize`), vérification live stéréo/3D/mono, réinitialisation sur retour cible partagée ; 5) `NotifyReadRange` sur `DisplayTransfer`, exclusion `fb1`, garde `single_viewport && complete` dans `GuessCmdRenderProperties` ; 6) garde `index == 0 || !IsPassthroughTevStage(stage)` | 6/6 défauts corrigés ; `stereo2d-x10-off` conserve `−30,84 %` ; `0` écart sur toute la suite |

**Pistes écartées sciemment.**
- *Dynarmic `always_little_endian = true`* : vérifié dans `emit_arm64_a32.cpp` qu'il masque seulement `CPSR.E` sur `SETEND`, sans gain sur les accès mémoire courants, tout en cassant les titres utilisant `SETEND BE`.
- *`RelaxedPrecision` FP16 dans les shaders fragment* : lavapipe exécute en FP32, rendant toute régression de précision FP16 non testable sur hôte.

**Vérifié pour la dixième série (3 décembre 2026, hôte Linux x86-64).**
- Correctif final régénéré (`git diff --abbrev=7` sur rc5 vierge) : 90 fichiers, +9556/−1297 (delta série 10 seule : 23 fichiers, +1760/−492), SHA-256 `8447cf22fb7661cddbaf946cd13c6286664d7ecec24973a124007b077ddc046b` ; application aller-retour `git apply --check` + `git apply` sur l'arbre rc5 vierge identique octet pour octet à l'arbre compilé (`diff -rq --no-dereference`) ; en-tête ABI inchangé (`84c59f24…`).
- Suite complète `tools/azahar_bench/suite.sh` (38 charges ×1/×8/×9/×10 contre base série 9) : **`ALL_FIDELITY_OK`** (36/36 charges déterministes + `cubemap-x1`, 0 écart image/audio), `WEIGHTED_PROJ_MS` `5,7340 → 5,6201` (`−1,99 %`, fenêtre alignée `report.py` : `mk7d-x10` `5,848 → 5,766`, `mk7c-x10` `6,018 → 5,936`, `rbstress-x10` `5,627 → 5,474`, `rbstress-x8` `3,531 → 3,443`, `rbstress-x9` `4,455 → 4,340`, `stereoscopic_2d-x1` `0,101 → 0,071`, `stereo2d-x10-off` `5,0002 → 3,4581` `−30,84 %`, `stereo2d-x1-sbs` `0` diff sur 57 images).
- Charges adversariales `RBH_POISON=1` : 5/5 charges (`rbstress-x1`, `mk7d-x1`, `cover-x1`, `cover_vs-x1`, `hazards-x1`), 89/89 images chacune, 0 écart image/audio.
- Fidélité sans-JIT (`FastInterp`) : 2/2 (`mk7d-x1`, `rbstress-x1`), 35/35 images chacune, 0 écart image/audio vs JIT.
- Validation Vulkan Khronos (`VK_LAYER_KHRONOS_validation`) : 0 erreur et 0 avertissement sur 5/5 charges (`mk7d-x1`, `rbstress-x1`, `cover-x1`, `hazards-x1`, `normal_mapping-x1`).
- `spirv-val --target-env vulkan1.1` : 168/168 shaders SPIR-V valides (`invalid=0`) sur 7 charges.
- Portabilité syntaxique : 13/13 `.cpp` modifiés valides avec `clang++ -DIOS -fsyntax-only` et 13/13 avec `-DENABLE_FREECAM` ; `fastinterp.cpp` (`fastinterp_arm64.inc`) valide avec `aarch64-linux-gnu-g++ -fsyntax-only`.
- Profilage CPU `callgrind` (12 images, normalisé par dessin) : `SetupFixedAttribs −35,5 %/−35,7 %`, `SyncDrawState −28,7 %/−28,8 %`, `ProcessCmdList −3,0 %/−1,2 %`, `FastInterp` sans régression (`ExecuteBlock_lambda −100 %`).

Compilation iOS de la dixième série : run [47069427165](https://github.com/TarbleFR/RewindBox/actions/runs/47069427165)
(commit `265b56de`, Xcode 26.3, 21m37s, job `source-cores`, `cores` ignoré), réussi ; artefact
`LibretroCores-265b56dea1dfd29e908c97916a28d4d8775b330e` (id `15702381657`, 56 610 652 octets,
`sha256:4b363897f7e818c560aa53b6f762c63a6de6b74795bebfd799073854802ca602`, vérifié contre l'API GitHub, expire le 17 décembre),
épinglé dans `COLLECTIONS` (`.github/diagnostics/libretro_source_collections.py`). `azahar_libretro` :
`06154ead9bc7a2d90fd1211544938afa7b9beab6ea3b4123df9e71e6f661f10b`, 17 203 368 octets (+16 440 par rapport à la série 9),
Mach-O `arm64`, `platform=2` (iOS `14.0.0`), interface JIT 1 (`jitArenaBytes=134217728`), export `_rewindbox_libretro_jit_install`,
chaînes attendues présentes, aucun import interdit (`_task_set_exception_ports`, `_mach_msg`), `sourcePatchSha256` `8447cf22…`.
Comparée membre par membre à la collection `15657945204` (IPA 874, 247 fichiers) : seuls `azahar_libretro`, `identity.json` et
`Libretro-Licenses/LIBRETRO_CORES.txt` diffèrent ; `desmume_libretro`, `mednafen_psx_hw_libretro`, `mednafen_psx_libretro` et
les 241 autres fichiers (244 au total) sont identiques octet pour octet. `libretro_source_collections.verify` réussi.

**Non vérifié.** Image, FPS natifs à ×8/×10, `gpu_ms`, `cpu_ms`, `vk_cpu_ms`, réduction réelle de `phys_footprint` au démarrage et après pics, chauffe/état thermique soutenu (1 à 30 min), gain sans-JIT `FastInterp` et désactivation œil droit sur jeux commerciaux sur iPhone 16 Pro Max (A18 Pro) — aucune IPA produite.

## Performances : onzième série, campagne AutoResearch MK7 ×8 et ×10 (5 décembre 2026)

**Objectif physique visé sur iPhone 16 Pro Max (Apple A18 Pro, 8 Go RAM unifiée, Vulkan/MoltenVK).**
- Stabiliser Mario Kart 7 ×8 à 60 images/s constants et supprimer les chutes ponctuelles et micro-saccades observées sur journal privé (18 fenêtres de 600 images ≈ 202 s, moyenne 58,95 i/s, 12/18 fenêtres à 60,0 i/s, 349 images > 20 ms et 75 > 33 ms), puis évaluer ×10 séparément sans dégrader ×8 ni le mode sans JIT (`FastInterp`), sans baisse de résolution ni de qualité.

Campagne AutoResearch sur la base immuable de la dixième série (`8447cf22`, Azahar 2127.0-rc5), chaque hypothèse étant évaluée isolément contre son parent immédiat via la porte unique `python3 tools/autoresearch_a18pro.py compare` (≥ 3 passages appariés A/B hôte Linux x86-64, lavapipe / `callgrind` / mesures directes, sans score composite). **53 essais** enregistrés (**52 hypothèses distinctes hors réessai** : **24 retenus** dont 22 `PROXY_CANDIDAT`, 1 correctif de justesse [`exp35`] et 1 diagnostic léger [`exp53`], **29 rejetés/annulés**), suivis d'un audit adversarial indépendant (13 défauts corrigés dans `audit_fix_s11` / `b5866286`, non compté comme expérience supplémentaire). Journal complet dans [`docs/evidence/azahar-s11-autoresearch.tsv`](../../docs/evidence/azahar-s11-autoresearch.tsv).

| Lot (exp.) | Axes | Fichiers clés | Changements retenus | Effet mesuré (proxy hôte isolé vs parent immédiat) |
| --- | --- | --- | --- | --- |
| Déduplication shaders/PSO & descripteurs (`05`, `06`, `07`, `09`, `35`) | Shaders, CPU, Fluidité | `pica_fs_config.cpp`, `vk_rasterizer.{h,cpp}`, `vk_shader_disk_cache.{h,cpp}` | Normalisation des champs morts `blend`/`logic_op` (`05`), `ScissorMode::Include→Disabled` (`06`), canonisation `StaticPipelineInfo` (`07`), anneau `CachedSetRing` porté de 8 à 64 emplacements avec hachage 64 bits FNV-1a séparé et chemin rapide `last_hit` (`09`), mise à zéro des `VertexLayout::bindings` inutilisés (`35`, correctif de justesse) | `compile_objs` `50→37` (`−26,00 %`, `05`), `37→34` (`−8,11 %`, `06`), `34→27` (`−20,59 %`, `07`, cumul `−46,0 %`) ; écritures descripteurs `241,1→55,5` (`−76,98 %`, `09`) ; `35` élimine la pollution de hachage sans régression |
| TBDR, effacement par dessin, pochoir virtuel & copies ×8 mortes (`12`, `23`, `25`, `27`, `28`) | GPU TBDR, Bande passante, Latence | `vk_rasterizer.cpp`, `vk_texture_runtime.{h,cpp}`, `rasterizer_cache.h`, `surface_base.h` | Évaluation indépendante RGB/Alpha dans `TevFlatColor` (`12`) et `PassCover` sur mélanges/opérations logiques indépendants de la destination (`23`) ; `DeferClear` sur téléversements tout-zéro niveau 0 upscalés (`25`) avec pochoir virtuel armé + garde sonde 1 trame `stencil_probe_store` (`27`) ; évitement des copies ×8 mortes dans `ScaleUp`, `EnsureShaderStorage` (`Reinterpret` pleine destination / `Type::Base` périmé) et `Surface::Download` direct 1× depuis `deferred_blit` (`28`) | `bytes_copied` ×8 : `mk7_p0` `−11,99 %` (`12`), `hazards` `−17,08 %` (`23`) puis `−16,07 %` (`27`), `rbstress` `−5,83 %` (`25`), `mk7_p0` `−8,60 %` (`28`, `−119,19 Mo` sur le pic trames 10–11) ; `RBH_POISON=1` exact |
| Codegen SPIR-V `ProcTex` (`17`, `18`, `20`, `29`) | GPU, Shaders, Thermique | `spv_fs_shader_gen.cpp` | Factorisation/CSE bruit 1D et termes `u2` (`17`), vectorisation `ivec4`/`vec4` des coins (`18`), `ProcTexClamp` `vec2` + pliage LUT identité (`20`), tables de bruit compactées 4 bits éliminant 128 o de pile/fragment + inlining `ProcTexSampler` sans mipmap (`29`) | `proctex` ×1 `fs_instr_executed` : `−19,99 %` (`17`), `−13,63 %` (`18`), `−6,64 %` (`20`), `−5,59 %` (`29`) ; cumul `12,51M → 7,43M` (`−40,60 %`), `spirv-val` OK |
| Chemins chauds CPU par dessin (`42`, `43`, `44`, `45`, `46`) | CPU, Fluidité, Sans-JIT | `dirty_regs.h`, `pica_core.cpp`, `regs_pipeline.h`, `vk_rasterizer.{h,cpp}`, `vk_shader_disk_cache.{h,cpp}` | Cache des vues/échantillonneur nuls et comparaison directe `VkImage` dans `SyncTextureUnits` corrigeant aussi les fuites `is_framebuffer`/`Mip0` et le slot `NULL_SURFACE_CUBE_ID` (`42`) ; saut `dirty_regs.Set()` sur écritures PICA non spéciales sans changement (`43`) ; garde `DirtyRegs::CheckDrawState()` pour `SyncDrawState` (`44`) ; `tsl::robin_map` + chemins rapides `LastVSKey`/`LastGSKey` (`45`) ; décalages 64 bits `regs_pipeline.h` + cache `VertexLayout`/chargeurs actifs dans `SetupVertexArray` (`46`) | `callgrind` `rbstress_mk7d` ×1 (normalisé par dessin) : `SyncTextureUnits −6,88 %` (`42`), `SyncDrawUniforms −12,77 %` (`43`, travail déplacé vérifié : `UseFragmentShader −15,4 %`, `ProcessCmdList −37,4k Ir`), `SyncDrawState −38,87 %` (`44`), `UseProgrammableVertexShader −23,55 %` / `UseFixedGeometryShader −52,2 %` (`45`), `SetupVertexArray −53,77 %` (`−1006 Ir/dessin`, `46`) |
| Démarrage, reprise iOS, RAM unifiée & diagnostic (`40`, `50`, `51`, `52`, `53`) | RAM UMA, Démarrage, Reprise, Diagnostic | `vk_blit_helper.{h,cpp}`, `renderer_vulkan.{h,cpp}`, `vk_stream_buffer.cpp`, `vk_texture_runtime.{h,cpp}` | Compilation paresseuse des 5 filtres de texture + compute MSAA `D24S8` dans `BlitHelper` (`40`) et des shaders/pipelines Anaglyph/Interlaced/curseur dans `RendererVulkan` (`52`) ; redimensionnement des anneaux UMA (`UPLOAD 32→8 Mio`, `DOWNLOAD 8→2 Mio`, `can_grow=true`, `50` durci après audit) ; réduction `WATCHES_INITIAL_RESERVE 0x4000→0x100` + fusion des watches même tick dans `StreamBuffer` (`51`) ; diagnostic unique `NoteDownloadShape` borné à 32 formes (`53`) | `BlitHelper::BlitHelper −74,77 %` (`40`), `CompileShaders −66,50 %` / `BuildPipelines −65,5 %` (`52`), `StreamBuffer::StreamBuffer −96,25 %` + ~3 Mio tas hôte (`51`), UMA résidente `−30,0 Mio` exact après durcissement sans hausse d'attente (`50`+audit), `53` sans régression (`0,00 %`) |
| Durcissement post-audit (`audit_fix_s11`) | Stabilité, MoltenVK/iOS, Justesse | `vk_rasterizer.cpp`, `surface_base.h`, `vk_texture_runtime.{h,cpp}`, `vk_stream_buffer.cpp`, `renderer_vulkan.cpp`, `regs_pipeline.h`, `spv_fs_shader_gen.cpp` | Audit adversarial indépendant (diff complet 18 fichiers) — **13 défauts corrigés** : (1 CRITIQUE) UAF `cached_null_view` sous MoltenVK (`!IsNullDescriptorSupported()`) corrigé en appelant `StorageView()` avant `ImageView()` ; (2 CRITIQUE) déréférencement `invalid_regions.end()` dans `SurfaceBase::IsFullyInvalid()` ; (3 HAUT) `QueryBlendEmulation` appelé dès `alphablend_enable != 0` même si `color_mask == 0` ; (4 HAUT) taille `decoded_bytes` exacte et garde `levels == 1 && NoFilter` dans le chemin rapide zéro de `Surface::Upload` ; (5 HAUT) initialisation `buf_rgb/a = 0` à l'étage 0 + `std::nearbyint` dans `TevFlatColor` ; (6 MOYEN) restauration `STREAM=16 Mio` et `UNIFORM=8 Mio` pour empêcher tout enroulement intra-tick tout en gardant `−30,0 Mio` sur `UPLOAD`/`DOWNLOAD` ; (7 MOYEN) barrière WAW `EnsureShaderStorage`/`ConvertDS24S8ToRGBA8` ; (8–13 BAS) état `seen_download_shapes` par instance, `ASSERT(n < 12)`, abandon du `DeferClear` `Type::Base` dans `ScaleUp`, capture par valeur `pipeline`, restauration `LOG_CRITICAL` | 13/13 défauts corrigés dans `b5866286` ; tous les contrôles cumulés relancés et validés sur l'arbre final durci |

**Pistes écartées ou réfutées (29 essais annulés, dont contrôles négatifs).**
- *Synchronisation/worker (`01`, `04`)* : scinder `free_mutex` dans `WaitThread` dégrade `elapsed −8,29 %` / `cpu −4,70 %` par ping-pong de verrous ; le relâchement adaptatif des blocs prologues n'apporte pas de gain mesurable.
- *Readbacks/prologue (`02`, `03`, `14`, `41`)* : garde `stale_tail.clean_rect`, copie `1×` dédiée et hissage prologue `CopyTextures`/`Upload` non déclenchés ou neutres (`0,00 %`) sur les charges de référence.
- *SPIR-V `Byteround` final (`33`) et rotation quaternion sans `normalize` (`38`)* : **réfutés pour justesse** (écart de 1 LSB sur `toon_shading`/`fragment_light`/`normal_mapping`).
- *`FastInterp` sans-JIT (`48`, `49`)* : double cible de chaînage (`+3,3 %` plus lent à nombre de passes égal par pression registre dans `ExecuteBlock`) et `MAX_CHAINS=64` avec `max_ticks` (`−0,21 %`) annulés ; le sans-JIT bénéficie néanmoins des gains CPU Vulkan (`+5,39 %` sur `rbstress_mk7d` ×1).
- *Autres gains sous le seuil de 5 % ou dans le bruit (`08`, `10`, `11`, `13`, `15`, `16`, `19`, `21`, `22`, `26`, `30`, `31`, `32`, `34`, `36`, `37`, `39`, `47`)* : annulés conformément à la porte `autoresearch_a18pro.py`.

**Vérifié sur hôte Linux x86-64 pour la onzième série durcie (`b5866286`, 5 décembre 2026 — statut `PROXY_CANDIDAT` uniquement).**
- Correctif final régénéré sur rc5 vierge : 91 fichiers, `+11070/−1709` (delta série 11 seule : 18 fichiers, `+1743/−641`), SHA-256 `4012ef9a5e353f834439adf49554b3a620b1869131b4df8f4619600d69846905` ; aller-retour `git apply --check` + `git apply` sur l'arbre rc5 vierge identique octet pour octet à l'arbre compilé (`diff -rq --no-dereference`) ; en-tête ABI inchangé (`84c59f24…`).
- Mesures cumulées durcies contre la série 10 (`8447cf22`) :
  - `rbstress_mk7_p0` ×8 (`--poison-check`) : `bytes_copied_per_work −25,86 %` (`213,56 → 158,33 Mo/image`), `allocation_bytes_per_work −6,64 %` (`−30,0 Mio` exact d'allocations UMA initiales), `wait_ns_per_work +5,90 %` plus rapide, `poison=PASS` (`23/24`).
  - `rbstress_hazards` ×8 (`--poison-check`) : `bytes_copied_per_work −43,37 %` (`204,00 → 115,52 Mo/image`), `elapsed_ns_per_work −15,52 %`, `poison=PASS`.
  - Évaluation secondaire ×10 (`--poison-check`) : `rbstress_mk7_p0` ×10 `−25,87 %` (`333,40 → 247,17 Mo/image`), `rbstress_hazards` ×10 `−43,37 %` (`318,74 → 180,50 Mo/image`), `poison=PASS`.
  - `rbstress_mk7d` ×1 `callgrind` : `AccelerateDrawBatch −20,54 %` (`8 342,46 → 6 628,60 Ir/dessin`, 3/3 paires exactes) ; objets compilés `−9,99 %` ; `proctex` ×1 `−40,60 %` instructions SPIR-V fragment (`12,51M → 7,43M`).
  - Mode sans-JIT (`FastInterp`) sur `rbstress_mk7d` ×1 : `cpu_ns_per_work +5,39 %` plus rapide (`25,79 → 24,37 ms/image`), `0` régression, fidélité exacte.
- Suite officielle `tools/azahar_bench/suite.sh` + `report.py` (39 charges) : **`ALL_FIDELITY_OK`** (`0` écart image/audio sur chaque charge déterministe ; `hazards-x1 mb_frame 2,858 → 1,821`, `particles-x8 fs_ginstr 1,847 → 1,052`, `proctex-x1 0,013 → 0,007`).
- Charges adversariales `RBH_POISON=1` : `0` écart sur toutes les images rendues (`19/19` sur `rbstress_cover`/`rbstress_mk7d`, `20/20` sur `rbstress_cover_vs`/`rbstress_hazards`/`rbstress_mk7_p0`).
- Validation Vulkan Khronos (`VK_LAYER_KHRONOS_validation`) : `0` erreur et `0` avertissement sur 7/7 charges.
- `spirv-val --target-env vulkan1.1` : `22/22` shaders SPIR-V valides (`invalid=0`).
- Portabilité syntaxique : `18/18` unités valides (`9/9` `.cpp` modifiés sous `-DIOS` et `9/9` sous `-DENABLE_FREECAM`).
- Tests de contrat dépôt : `test/libretro_route_contract_test.py` et `test/libretro_azahar_package_test.py` réussis.

**Compilation iOS de la onzième série.** Run [47475855477](https://github.com/TarbleFR/RewindBox/actions/runs/47475855477) (commit `d87380f9`, Xcode 26.3, 15m21s, job `source-cores`, `cores` ignoré), réussi ; artefact `LibretroCores-d87380f90b5873abcc5ed9c6f6a749068e16de08` (id `15914520728`, `56 582 490` octets, `sha256:f37bc403be4da09778b1babf6f2f0c14109eefb66719171a8bdb37736b7a33f0`, vérifié contre l'API GitHub, expire le 19 décembre), épinglé dans `COLLECTIONS` (`.github/diagnostics/libretro_source_collections.py`). `azahar_libretro` : `7535208a4bc73280f0c355fdb08c6ccb192e5f0217db858db2d12c6b71f61a3f`, `17 236 152` octets (`+32 784` par rapport à la série 10), Mach-O `arm64`, `platform=2` (iOS `14.0.0`), `fileType=6`, interface JIT 1 (`jitArenaBytes=134217728`), export `_rewindbox_libretro_jit_install` + exports libretro, chaînes attendues présentes, aucun import interdit (`_task_set_exception_ports`, `_mach_msg`), `sourcePatchSha256` `4012ef9a…`. Comparée membre par membre à la collection épinglée `15715717488` (247 fichiers) : seuls `azahar_libretro`, `identity.json` et `Libretro-Licenses/LIBRETRO_CORES.txt` diffèrent ; `desmume_libretro`, `mednafen_psx_hw_libretro`, `mednafen_psx_libretro` et les 241 autres fichiers (244 au total) sont identiques octet pour octet. `libretro_source_collections.verify` réussi ; aucune IPA produite.

**Non vérifié sur appareil (`NON_CONCLUANT`).** FPS natifs, stabilité à 60 i/s, disparition des chutes/micro-saccades (`over20`/`over33`, `p95`/`p99`), `gpu_ms`, `cpu_ms`, `vk_cpu_ms`, `phys_footprint` réel, état thermique/énergie soutenus (10/20/30 min) à ×8 et ×10, et mode sans-JIT sur iPhone 16 Pro Max (A18 Pro, MoltenVK) — aucune mesure physique nouvelle ni IPA produite.

## Performances : douzième série, campagne Karpathy AutoResearch MK7 ×10 (6 décembre 2026)

**Objectif physique visé sur iPhone 16 Pro Max (Apple A18 Pro, 8 Go RAM unifiée, Vulkan/MoltenVK).**
- Rendre Mario Kart 7 (Europe Rev 2) réellement jouable à **60 images/s natifs constants en résolution interne rastérisée ×10**, à vitesse invitée 100 %, sans baisse de résolution ni de qualité, sans saut/duplication/génération d'images ; ×8 et mode sans-JIT (`FastInterp`) en non-régression.

Campagne Karpathy AutoResearch sur la base immuable de la onzième série (`4012ef9a` / `b5866286`, Azahar 2127.0-rc5, artefact iOS `15914520728`), chaque hypothèse étant évaluée isolément contre son parent immédiat via la porte unique `python3 tools/autoresearch_a18pro.py compare` (≥ 3 passages appariés A/B hôte Linux x86-64, lavapipe / mesures directes, sans score composite). **13 expériences** enregistrées (**10 retenues** dont 6 `PROXY_CANDIDAT` [`EXP02`, `05`, `07`, `08`, `09`, `11`], 3 correctifs de justesse/synchronisation [`EXP01`, `10`, `12`] et 1 diagnostic borné [`EXP13`] ; **3 annulées** [`EXP03`, `04`, `06`]), suivies d'un audit adversarial indépendant (16 défauts corrigés dans `audit_fix_s12` / `865eacbb`, non compté comme expérience supplémentaire). Journal complet dans [`docs/evidence/azahar-s12-autoresearch.tsv`](../../docs/evidence/azahar-s12-autoresearch.tsv).

| Lot (exp.) | Axes | Fichiers clés | Changements retenus | Effet mesuré (proxy hôte isolé vs parent immédiat) |
| --- | --- | --- | --- | --- |
| Synchronisation & report copies D24S8 (`01`, `02`, `12`) | GPU TBDR, Readback, Sync Vulkan | `vk_blit_helper.cpp`, `vk_texture_runtime.{h,cpp}`, `vk_render_manager.{h,cpp}`, `rasterizer_cache.h` | Barrière transfert `DepthToBuffer` + taille exacte 4 o/px D24S8 (`01`) ; report des `CopyTextures` D24S8 pleine destination depuis une passe profondeur ouverte jusqu'à la fermeture de passe ou un aléa lecture/écriture profondeur/pochoir (`02`) ; correction des aléas de synchronisation Vulkan (`EmitInitBarriers`, `post_barriers` `src_access`, `EnsureShaderStorage`, `attachment_support` dans `Surface::AccessFlags`/`PipelineStageFlags`, `12`) | `rbstress_mk7_s12_d24s8` ×10 : `render_passes −5,56 %`, `bytes_copied −6,45 %` (`−14,4 Mo/image`, `02`) ; validation sync Khronos `VVL_SYNC 1 → 0` (`12`) |
| `RightEyeDisabler` sous-listes PICA & double tampon (`05`) | GPU TBDR, Bande passante ×10 | `right_eye_disabler.{h,cpp}`, `pica_core.{h,cpp}`, `gpu.cpp` | Suivi des sous-listes PICA chaînées (`MAX_SUBLIST_JUMPS=8`), suivi `raw_right_fb` double-tampon, confirmation Motif 1 à 1 trame et sûreté `NotifyReadRange` (`05`) | `rbstress_mk7_s12_eye_pso` ×10 : `render_passes −16,67 %`, `bytes_copied −17,27 %`, `instructions −18,23 %`, `elapsed −25,36 %`, `cpu −24,29 %`, `draws −48,18 %` ; `eye_texread` et stéréo 3D ON intacts |
| Codegen SPIR-V FS TEV & éclairage (`07`, `08`) | GPU ALU, Thermique | `spv_fs_shader_gen.{h,cpp}` | Suppression des `OpFClamp` redondants dans `[0, 1]` (`Replace`/`Modulate`/`Lerp`/`AddThenMultiply` avec `NoContraction`, `07`) ; spécialisation `WriteLighting` rotation quaternion d'axe constant `(0,0,1)`/`(1,0,0)`, `OpFMin` sur somme diffuse non signée (`!any_two_sided_diffuse`), `Source::PrimaryColor` dans `[0, 1]` (`08`) | `rbstress_mk7d` ×10 : `instructions −6,21 %` (`07`) et `−7,27 %` (`08`) ; après retrait du saut `Byteround` `direct_unorm_rop` en audit (fidélité 100 % sur cibles mélangées HW et non-RGBA8), cumul `mk7d` ×10 `−3,63 %`, `mk7d` ×8 `−4,24 %`, `spirv-val` `121/121` |
| PSO, entrées VS actives, I/O cache & work-stealing (`09`, `10`, `11`) | Fluidité, Compilation PSO, Latence | `vk_rasterizer.{h,cpp}`, `vk_pipeline_cache.{h,cpp}`, `vk_graphics_pipeline.{h,cpp}`, `vk_shader_disk_cache.cpp` | Masque de bits des entrées VS réellement lues (`GetActiveVSInputMask`, cache 32 entrées, CFG borné) pour ignorer les attributs fixes non lus dans `SetupFixedAttribs` (`09`) ; fil dédié `cache_io_worker` pour `WriteDriverPipelineCacheAtomic`/`QueueClearCacheLoadFlag` + suppression `NotifyPipelineCreated` redondant sur cache chaud (`10`) ; vol de travail atomique `GraphicsPipeline::BuildOrWait()` contournant la file FIFO de préchargement `PL_CACHE` (`11`) | `rbstress_mk7_s12_eye_pso` ×10 : `compile_ns −90,16 %`, `pipelines 2,917→0,333`, `elapsed −29,68 %`, `cpu −15,96 %` (`09`) ; zéro réécriture `.bin` sur relance chaude (`10`) ; `PL_CACHE` chaud `elapsed_ns −35,41 %`, `all_max_ms 1212→509 ms` (`11`) |
| Diagnostics bornés & durcissement post-audit (`13`, `audit_fix_s12`) | Stabilité, MoltenVK/iOS, Diagnostic | 20 fichiers `src/video_core/` | Diagnostics uniques bornés à 16 entrées `[rb-perf] azahar right_eye` et `cover_reject` (`13`) ; **16 constats d'audit adversarial indépendant corrigés** (4 critiques : `scheduler.WaitWorker()` avant `pipeline_workers.WaitForRequests()` dans `~PipelineCache`/`SwitchCache`, `AsyncHandle` `acquire`/`release` ARM64, CFG complet `GetActiveVSInputMask`, vidage/retrait dans `~Surface()` ; 6 hauts : retrait du saut `Byteround` `direct_unorm_rop`, `NoContraction` sur TEV sans `OpFClamp`, bornes physiques sous-listes PICA + 8 registres programme/swizzle, Motif 1 `WatchRightEye` + double-tampon `ReportEndFrame` + garde `pattern1_candidate_live`, compteurs monotones sans perte de sauvegarde du cache pilote ; 3 moyens + 3 bas) | 16/16 constats corrigés dans `865eacbb` ; zéro régression sur les 5 portes cumulées et les 43 charges de fidélité |

**Pistes écartées ou réfutées (3 essais annulés).**
- *Readback D24S8 pré-stagé (`EXP03`)* : réduit `submits −23,6 %` mais `wait_ns` sur lavapipe synchrone (~6 µs) sous la dispersion et `cpu_ns −4,1 % < 5 %` → annulé.
- *Recyclage `RotateSlot`/`CollectRetired` `free_tick >= tick` (`EXP04`)* : `allocation_bytes=0` en régime établi et légère régression hôte (`cpu −1,5 %`, `elapsed −0,9 %`) → annulé (`REGRESSION`).
- *`STORE_OP_DONT_CARE` non spéculatif intra-trame (`EXP06`)* : `0` déclenchement sur `mk7_p0`/`mk7d`/`d24s8`/`cover` car les tampons de profondeur sont réécrits d'une trame à l'autre après `SwapBuffers` ou sur une zone inférieure réduite → annulé (`NO_GAIN`).

**Vérifié sur hôte Linux x86-64 pour la douzième série durcie (`865eacbb`, 6 décembre 2026 — statut `PROXY_CANDIDAT` uniquement).**
- Correctif final régénéré sur rc5 vierge : 92 fichiers, `+12321/−1774` (delta série 12 seule : 20 fichiers, `+1442/−256`), SHA-256 `55867b897c177294021bad3b94bcd7e0688fcdc594173f11959a5b95b80a7ccc` ; aller-retour `git apply --check` sur l'arbre rc5 vierge réussi ; en-tête ABI inchangé (`84c59f24…`).
- Mesures cumulées durcies contre la série 11 (`b5866286`, `tools/autoresearch_a18pro.py compare`, `0` régression sur les 5 portes) :
  - `rbstress_mk7_s12_d24s8` ×10 (`PROXY_CANDIDAT`) : `render_passes_per_work −5,88 %` (`2,833 → 2,667`), `bytes_copied_per_work −8,37 %` (`219,80 → 201,40 Mo/image`, `−18,40 Mo/image`), `instructions_per_work −4,47 %` (3/3 paires).
  - `rbstress_mk7_s12_eye_pso` ×10 (`PROXY_CANDIDAT`, 6/6 métriques validées) : `compile_ns_per_work −90,25 %`, `elapsed_ns_per_work −34,22 %`, `cpu_ns_per_work −27,11 %`, `instructions_per_work −18,08 %`, `bytes_copied_per_work −11,57 %`, `render_passes_per_work −11,43 %`.
  - Témoin `rbstress_mk7d` ×10 : `instructions_per_work −3,63 %` (3/3 paires), `compile_ns −2,97 %`, `0` régression.
  - Témoin non-régression ×8 (`rbstress_mk7d` ×8) : `instructions_per_work −4,24 %` (3/3 paires), `0` régression, 3/3 exact.
  - Témoin non-régression sans-JIT (`FastInterp`, `rbstress_mk7d` ×10) : `instructions_per_work −3,88 %`, `elapsed_ns −1,42 %`, `cpu_ns −0,90 %` (3/3 paires), `0` régression, 3/3 exact.
- Suite `tools/azahar_bench/suite.sh` (39 charges) + 4 charges S12 (`43` charges) : **`ALL_FIDELITY_OK`** (`0` écart image/audio, `shift=0` sur `42/42` charges déterministes + `cubemap` ; `gpusprites` exclu car aléatoire).
- `RBH_POISON=1` + validation de synchronisation Khronos (`VK_LAYER_KHRONOS_validation`, `VALIDATE_SYNC=true`, `SYNCHRONIZATION_VALIDATION_EXT`) sur 6 charges : **`VVL_SYNC=0/0`**, 6/6 identiques au bit près.
- `spirv-val` : `121/121` shaders SPIR-V valides (`0` erreur) ; stéréo 3D ON (`Side by Side`, `factor_3d=50`) exact ; relance avec cache disque persistant exacte (zéro réécriture `.bin` inutile, `pipelines −19,97 %`) ; compilation syntaxique `-DIOS` et `-DENABLE_FREECAM` `22/22` OK.
- **Compilation iOS de la douzième série.** Run [47632468820](https://github.com/TarbleFR/RewindBox/actions/runs/47632468820) (commit `9e9402f1`, Xcode 26.3, `13m49s`, job `source-cores`, `cores` ignoré), réussi ; artefact `LibretroCores-9e9402f16c0965966eafd93db26c404594207cb7` (id `15981271010`, `56 592 745` octets, `sha256:5657b0d9b9ba042258dbfe5f2c6e48ef89889b4a2fdebdd07452f2a11d031b2f`, vérifié contre l'API GitHub, expire le `2026-12-20T09:32:47Z`), épinglé dans `COLLECTIONS` (`.github/diagnostics/libretro_source_collections.py`). `azahar_libretro` : `e6a3c5aca0c4874a0757504f2f57fefd10e78db4703fca0d8766dcb17c2eb72d`, `17 252 568` octets (`+16 416` o vs série 11), Mach-O `arm64`, `platform=2` (iOS `14.0.0`), `fileType=6`, interface JIT 1 (`jitArenaBytes=134217728`), export `_rewindbox_libretro_jit_install`, 5/5 chaînes attendues présentes, aucun import interdit (`_task_set_exception_ports`, `_mach_msg`), `sourcePatchSha256` `55867b89…`. Comparée membre par membre à `15914520728` (247 fichiers) : seuls `azahar_libretro`, `identity.json` et `Libretro-Licenses/LIBRETRO_CORES.txt` diffèrent (`desmume_libretro`, `mednafen_psx_hw_libretro`, `mednafen_psx_libretro` et les 241 autres fichiers, soit 244 fichiers, sont identiques octet pour octet) ; `libretro_source_collections.verify` réussi.
- **Livraison IPA privée 887.** [Manifeste gelé](../../build-utils/delivery/887.json), [run 47635467086](https://github.com/TarbleFR/RewindBox/actions/runs/47635467086) vert du premier coup sur `36b8af628` (`preflight` `2m5s`, `republish` `2m29s`, `application` `18m52s`, groupes Flutter/natifs `not-run`, `44` empreintes conservées / `2` remplacées / `9` modifiées vérifiées, `azahar_libretro` scellé `485394499f0cb06478321ff7c7afbc5067999bd307751093399ee631fe249dc8`, tous les autres moteurs de la 886 inchangés). Artefact chiffré complet `15981718764` (`340 904 349` o, `sha256:e0adf5ad…`) et 4 pièces chiffrées (`15982521429`, `15982850332`, `15981833272`, `15982506448`, `85 228 014` o chacune, destinataire `delivery-rewindbox-recipient.pem`, expirent `2026-12-20`), non déchiffrée hors ligne.
- **Statut physique iPhone 16 Pro Max (A18 Pro) `NON_CONCLUANT`** (les mesures hôte x86/lavapipe, la compilation iOS et l'empaquetage de l'IPA 887 ne prouvent ni 60 i/s constants en ×10 ni l'endurance thermique sur A18 Pro).

## Performances : treizième série, correctifs ciblés sur journal privé MK7 (6 décembre 2026)

**Point de départ physique observé sur iPhone 16 Pro Max (IPA 887, série 12 `55867b89`, Apple A18 Pro, Vulkan/MoltenVK).**
- Journal privé fourni par le mainteneur après signalement de chutes récurrentes à 30–40 i/s en course Mario Kart 7 (Europe Rev 2) : la session était en pratique configurée en **×8** (`res=8`, `disp_scale=8`, `rt=1920x3200`) et présentait un effondrement net à `t≈102 s` (`p95=29,64 ms`, `p99=39,38 ms`, `max=42,80 ms`) attribué à deux goulets réels dans les compteurs `[rb-perf]` :
  1. **`RightEyeDisabler` bloqué à `right_eye=0,00`** : MK7 utilise un triple tampon LCD, un décalage de balayage `+0x2000` dans les transferts d'affichage, un pré-rendu d'ombres dans la première liste de commandes et plusieurs viewports dans la seconde liste ; les motifs précédents ne s'armaient pas, laissant l'œil droit dessiné en 2D.
  2. **Readbacks synchrones `D24S8 8×8` (occlusion solaire)** : `downloads=0,10`, `finishes=0,10`, `finish_ms=1,55` (`≈15,5 ms` de blocage CPU→GPU par readback) avec `split=1` (coupure de passe de rendu en milieu de passe) sur la moitié des occurrences.

Campagne ciblée sur la base immuable de la douzième série (`55867b89` / `865eacbb`, artefact iOS `15981271010`), chaque hypothèse évaluée isolément contre son parent immédiat via `python3 tools/autoresearch_a18pro.py compare` (`≥3` paires A/B hôte Linux x86-64 / lavapipe sous `RBH_POISON=1`), suivie d'un audit adversarial indépendant (**26 constats corrigés** : 4 critiques, 8 hauts, 9 moyens, 5 bas) et de deux correctifs de non-régression (sortie rapide 2D et isolation `pattern1_left_depth_buf` préservant `stereoscopic_2d` Motif 2) dans `894ffdbe`. Journal complet dans [`docs/evidence/azahar-s13-autoresearch.tsv`](../../docs/evidence/azahar-s13-autoresearch.tsv).

| Lot (exp.) | Axes | Fichiers clés | Changements retenus | Effet mesuré (proxy hôte isolé vs parent immédiat) |
| --- | --- | --- | --- | --- |
| `RightEyeDisabler` triple-tampon & décalage `+0x2000` (`S13_EXP01`) | GPU TBDR, Bande passante ×10 | `right_eye_disabler.{h,cpp}`, `pica_core.{h,cpp}`, `gpu.cpp` | Anneaux LCD 4 emplacements (gauche/droit/bas) avec TTL 16 trames et réinitialisation 3D→2D ; inclusion par plage mémoire (`+0x2000`) ; armement direct au transfert gauche (après pré-ombres) ; Motif 1 `single_color_target` tolérant les multi-viewports ; confirmation 3 trames ; plages de veille couleur/profondeur exactes par BPP | `rbstress_mk7_s13_triple_offset` ×10 (`--poison`) : `render_passes −22,22 %` (`4,5→3,5`), `bytes_copied −29,33 %` (`247,40→174,85 Mo/f`), `draws −48,00 %`, `instructions −18,97 %`, `elapsed −35,77 %`, `cpu −32,62 %`, 3/3 exact |
| Readbacks `D24S8` pré-stagés asynchrones (`S13_EXP02`) | GPU TBDR, Latence / Stalls `Finish()` | `vk_texture_runtime.{h,cpp}`, `vk_blit_helper.{h,cpp}`, `vk_scheduler.{h,cpp}`, `vk_render_manager.cpp`, `vk_master_semaphore.cpp`, `libretro_vk.cpp` | Anneau dédié 128 Kio visible hôte (`PRE_STAGE_SLOTS=8 × 16 Kio`) pour readbacks `D24S8` appris (`≤64×64`) : `DepthToBuffer` exécuté en fermeture de passe / `CopyTextures`, ticket exact via `Scheduler::RecordingTick()`/`IsSubmitting()`, et `Surface::Download()` résolu à la trame suivante par `scheduler.Wait(tick)` + `memcpy` sans `EndRendering()`, sans `Finish()` ni soumission supplémentaire | `rbstress_mk7_s13_d24s8_split` ×10 (`--poison`) : `render_passes −12,00 %` (`3,125→2,750`), `bytes_copied −20,76 %` (`−50,40 Mo/f`), `mb_depth −31,18 %`, `mb_stencil −26,76 %`, `submits −27,27 %` (`1,375→1,000`), `wait_ns −24,59 %`, `d24s8_prestaged_async split=0`, `VVL_SYNC=0/0` |
| Diagnostics bornés & durcissement post-audit (`S13_EXP03`, `audit_fix_s13`/`b`) | Stabilité, ARM64/MoltenVK, Justesse | 15 fichiers `src/video_core/` + `libretro_vk.cpp` | Plafond par type `NoteDiag` (`≤6`/type, 48 emplacements + `p1_reject`), étiquettes `d24s8_prestaged_async`/`same`, bits `depth_test`/`depth_write`/`identity_depth`/`WBuf`/`has_depth` dans `NotePassCoverReject(1)` (`S13_EXP03`, 0 % coût établi) ; **26 constats d'audit corrigés** dont `ETC1`/`ETC1A4` dans `safe_tex_nibbles_per_pixel` (supprime tout `UNIMPLEMENTED()` sous veille), `SafeDisplayBytesPerPixel`, ordre mémoire ARM64 `acquire`/`release` dans `MasterSemaphoreLibRetro`/`Fence`, `download_buffer.Commit` avant `memcpy`, barrières shader `DepthToBuffer`, sortie rapide 2D (`known_2d_only`) et isolation `pattern1_left_depth_buf` (préserve `stereoscopic_2d` Motif 2) | 26/26 constats + 2 non-régressions corrigés dans `894ffdbe` ; zéro régression sur 46/46 charges et `VVL_SYNC=0/0` (8/8) |

**Vérifié sur hôte Linux x86-64 pour la treizième série durcie (`894ffdbe`, 6 décembre 2026 — statut `PROXY_CANDIDAT` uniquement).**
- Correctif final régénéré sur rc5 vierge : 93 fichiers, `+13569/−1861` (delta série 13 seule : 15 fichiers, `+1442/−281`), SHA-256 `faf40f3824518f6290cde00e1b99fe37078e9e924d3ead1b6f11638ee284da51` ; `git apply --check` sur l'arbre rc5 vierge réussi ; en-tête ABI inchangé (`84c59f24…`).
- Mesures cumulées durcies contre la série 12 (`865eacbb`, `tools/autoresearch_a18pro.py compare`, `0` régression) :
  - `rbstress_mk7_s13_triple_offset` ×10 (`--poison`, `PROXY_CANDIDAT`, 5/5 PASS) : `render_passes_per_work −22,22 %` (`4,500 → 3,500`), `bytes_copied_per_work −29,33 %` (`247,40 → 174,85 Mo/f`, `−72,55 Mo/f`), `instructions_per_work −18,97 %`, `elapsed_ns_per_work −31,27 %`, `cpu_ns_per_work −30,16 %`, `draws −48,00 %`, `mb_depth −41,23 %`, `mb_stencil −50,00 %`, 3/3 exact.
  - `rbstress_mk7_s13_d24s8_split` ×10 (`--poison`, `PROXY_CANDIDAT`) : `render_passes_per_work −11,63 %` (`3,071 → 2,714`), `bytes_copied_per_work −20,58 %` (`233,28 → 185,28 Mo/f`, `−48,00 Mo/f`), `mb_depth −31,56 %`, `mb_stencil −26,88 %`, `submits −26,31 %` (`1,357 → 1,000`), `wait_ns −17,39 %`, 3/3 exact.
  - Témoins non-régression (`rbstress_mk7d` ×10, ×8, `FastInterp` sans-JIT ×10 et `rbstress_mk7_s12_eye_pso` ×10) : `0` régression, `0,00 %` d'écart de travail, 3/3 exact.
- Suite `tools/azahar_bench/suite.sh` (39 charges) + 7 charges S12/S13 (`46` charges) : **`ALL_FIDELITY_OK`** (`0` écart image/audio sur `45/45` charges déterministes/`cubemap`, `stereoscopic_2d-x1` `no work change` ; `gpusprites` exclu car aléatoire).
- `RBH_POISON=1` + validation de synchronisation Khronos (`VK_LAYER_KHRONOS_validation`, `VALIDATE_SYNC=true`, `SYNCHRONIZATION_VALIDATION_EXT`) sur 8 charges : **`VVL_SYNC=0/0`** (`8/8`).
- Compilation syntaxique `-DIOS` et `-DENABLE_FREECAM` : `20/20` OK (`10/10` `.cpp` modifiés) ; stéréo 3D ON (`Side by Side`, `factor_3d=50`) exact `2/2` (zéro saut d'œil droit) ; relance avec cache disque persistant exacte.
- **Compilation iOS de la treizième série.** Run [47651631441](https://github.com/TarbleFR/RewindBox/actions/runs/47651631441) (commit `c5637b6b`, Xcode 26.3, `14m49s`, job `source-cores`, `cores` ignoré), réussi ; artefact `LibretroCores-c5637b6bbb8cfd7c8fb97bb72b73e3f67e9e4e6d` (id `15989236533`, `56 607 282` octets, `sha256:f6a1dd129d0d8e2ea8fd0ead9284b9e30c4baf075fa785ba9d2845a884449222`, vérifié contre l'API GitHub, expire le `2026-12-20T13:06:16Z`), épinglé dans `COLLECTIONS` (`.github/diagnostics/libretro_source_collections.py`). `azahar_libretro` : `768c2c984ecbb0c13f6c9b7accdca58e0f6dc56521efadc416e21d41f099c785`, `17 285 376` octets (`+32 808` o vs série 12), Mach-O `arm64`, `platform=2` (iOS `14.0.0`), `fileType=6`, interface JIT 1 (`jitArenaBytes=134217728`), `26` exports dont `_rewindbox_libretro_jit_install`, 5/5 chaînes attendues présentes, aucun import interdit (`_task_set_exception_ports`, `_mach_msg`), `sourcePatchSha256` `faf40f38…`. Comparée membre par membre à `15981271010` (247 fichiers) : seuls `azahar_libretro`, `identity.json` et `Libretro-Licenses/LIBRETRO_CORES.txt` diffèrent (`desmume_libretro`, `mednafen_psx_hw_libretro`, `mednafen_psx_libretro` et les 241 autres fichiers, soit 244 fichiers, sont identiques octet pour octet) ; `libretro_source_collections.verify` réussi.
- **Livraison IPA privée 891.** [Manifeste gelé](../../build-utils/delivery/891.json), [run 47653955366](https://github.com/TarbleFR/RewindBox/actions/runs/47653955366) vert du premier coup sur `ff72b744b` (`preflight` `2m9s`, `republish` `2m38s`, `application` `21m39s`, groupes Flutter/natifs `not-run`, `98` images natives, `44` empreintes conservées / `2` remplacées / `13` modifiées vérifiées, `0` écart non déclaré, tous les autres moteurs de l'IPA 890 inchangés — S2Arm `0320`–`0327` `0e715e94…`, MeloNX phase 23 `90180d44…`, RPCS3 Core 956 `8d8ad700…`, Dolphin ABI 8, ARMSX2, Xenia `d143b5a1…`, `NS2Pro`, dépendances MeloNX et Sustained Execution). Artefact chiffré complet `15990701437` (`340 810 141` o, `sha256:b67947ea…`) et 4 pièces chiffrées (`15989889496`, `15989904417`, `15990178530`, `15991225037`, `85 204 462` o chacune, destinataire `delivery-rewindbox-recipient.pem`, expirent `2026-12-20`), non déchiffrée hors ligne.
- **Statut physique iPhone 16 Pro Max (A18 Pro) `NON_CONCLUANT`** (les mesures hôte x86/lavapipe, la compilation iOS et l'empaquetage de l'IPA 891 ne prouvent ni la disparition des chutes 30–40 i/s ni 60 i/s constants en ×10 sur A18 Pro ; vérifier dans le prochain journal iPhone `disp_scale=10`, `right_eye`, `p1_confirm`/`p1_skip`, `d24s8_prestaged_async split=0`, `finishes`, `finish_ms`, `fps`, `p95`/`p99`).

## Protocole de vérification sur iPhone (60 images/s à 10×)

1. Collection compilée par le job `source-cores` de ce commit, adoptée par une IPA privée (autre session) ; la
   même IPA pour tous les facteurs.
2. Mario Kart 7, même circuit et même départ (contre-la-montre 150 cc, Circuit Mario par exemple), même peau et
   orientation, MetalFX laissé tel quel, appareil froid (`thermal=0` en début de journal si possible), luminosité,
   charge et Mode économie identiques.
3. Pour chaque facteur 8×, 9× puis 10× : changer la résolution au menu, reprendre, **écarter la première ligne
   `[rb-perf]`** (recréation des surfaces, `created_mb` non nul), puis garder trois fenêtres complètes de 600 images
   en course sans ouvrir le menu ; recommencer la série dans l'ordre inverse si le temps le permet.
4. Relever dans `session.log` : `fps`, `frame_ms_p50/p95/p99/max`, `gpu_ms`, `cpu_ms`, `vk_cpu_ms`, `sync_ms`,
   `worker_ms`, `rp_blits`, `cs_blits`, `blits`, `blit_mpx`, `propagated`, `touched`, `folded`, `discarded`,
   `transfers`, `rt=`, `rt_mpx`, `drawn_mpx`, `disp=`, `disp_scale`, les lignes `[rb-perf] azahar blit path=`
   (chemin, formats, tailles), la ligne `[rb-perf] vulkan hand-off` (`fence_wait_ms`, `slot_wait_ms`, `direct`), la ligne
   `composition filter=`, les lignes `[rb-jit] azahar cpu` (`full`, `compile_ms`, `dispatch_per_s`), `thermal=` et
   `footprint=` des lignes `system:`, les champs de la septième série (`draws`, `fs_depth`, `stencil`,
   `alpha_test`, `fs_scissor`, `resumed`, `split_upload`, `split_surface`, `split_other`, `stencil_virtual`,
   `stencil_dropped`, `stencil_materialized`, `stencil_splits`, `trimmed`, `trim_mpx`, `trim_splits`, et du second
   tour : `hoisted_uploads`, `hoisted_inits`, `held_chunks`, `desc_reused`, `lod_free`, `xfer_drawn`, `xfer_other`),
   les lignes `[rb-jit]` (`guest_insts`, `bytes_per_guest_inst`) et la présence de `Run out of pools` au départ de
   la course ; noter à l'oreille tout craquement audio. Huitième série : la ligne `[rb-perf] azahar` s'arrête
   à `drawn_mpx` ; les champs à partir de `draws` sont sur la ligne suivante `[rb-perf] azahar draws`, avec
   `scissor_excl`, `over20`, `over33`, `pipelines`, `pipeline_ms`, `pipeline_wait_ms`, `cover_color`,
   `cover_depth`, `cover_stencil`, `cover_mpx`.
5. 60 images/s à 10× : `fps` ≥ 59,5, `frame_ms_p95` ≤ 17,5 et `p99` ≤ 20 sur les trois fenêtres, `direct` = 600,
   `disp=2400x4000/2400x3200` et `disp_scale=10`, sans montée de `thermal` au-delà de 1.
6. Lecture : `gpu_ms` proche du temps d'image avec `fence_wait_ms` élevé = GPU ; `cpu_ms` proche de 16,7 = fil
   d'émulation ; `vk_cpu_ms` élevé = MoltenVK ; `compile_ms` ou `full` non nuls en course = cache de code ;
   `propagated` > 0 et `touched` en baisse confirment l'hypothèse des tampons remplis puis transférés ;
   `cs_blits + rp_blits` ≈ `transfers` avec `blits` et `blit_mpx` proches de 0 confirment que les transferts
   d'affichage ne passent plus par le rendu de MoltenVK (sinon, la ligne `blit path=blit` dit pourquoi) ;
   `drawn_mpx` nettement sous `rt_mpx` chiffre ce qu'une zone de rendu ajustée au dessin économiserait.
   Septième série : `fs_depth` très inférieur à `draws` = la plupart des dessins gardent le test de profondeur
   précoce et le HSR ; `resumed` proche de `split_upload` (ou de `split_surface`) = les passes en trop viennent des
   envois de texture (piste suivante : prologue) ; `trimmed` ≈ nombre de passes de l'écran du bas, `trim_mpx`
   ≈ 1,6 à ×8 (2,5 à ×10) et `trim_splits` = 0 = passes réduites à l'étendue dessinée, `rt_mpx` en baisse
   d'autant ; `stencil_dropped` > 0 avec `stencil` = 0 = pochoir de MK7 ni chargé ni écrit, `stencil_virtual` = 0
   = le plan n'est jamais devenu virtuel (aucun effacement complet ni envoi uniforme) ; `stencil_materialized` et
   `stencil_splits` proches de 0. Second tour : `split_upload` ≈ 0 et `hoisted_uploads` ≈ l'ancien `split_upload`
   = les envois ne coupent plus les passes ; `passes` en baisse d'autant ; `desc_reused` ≈ 2 × `draws` = presque
   aucun ensemble de descripteurs réécrit, plus de `Run out of pools` ; `trimmed` ≈ 1 par image avec `trim_splits`
   = 0 = passe du bas réduite à ses 320 lignes (E14) ; `lod_free` / `draws` = part des échantillonnages sans calcul
   de LOD ; `xfer_other` > 0 = transferts qui pourraient passer dans le prologue (piste E13) ; `stencil_dropped`
   ≈ `passes` = la profondeur pourrait être servie en D32F compressible (piste suivante). Huitième série :
   `cover_depth` proche de `passes` (2,5 sur MK7) et `cover_mpx` proche de `drawn_mpx` = les passes ne chargent
   plus la profondeur que leur premier dessin remplace ; `cover_color` et `cover_stencil` de même pour la couleur et
   le pochoir ; `cover_*` = 0 = MK7 n'efface pas par un quad plein écran en premier dessin (piste close pour lui) ;
   `pipelines` et `pipeline_wait_ms` non nuls dans une fenêtre à `max` élevé = à-coup de compilation de pipeline ;
   `over33` compte les images qui ont manqué deux échéances.
7. Contrôle d'image : HUD, carte de l'écran du bas, ombres, menus, écran tactile (toucher au bord et au centre),
   rotation ; comparer une capture ×10 avant/après (composition linéaire attendue : contours lissés, plus de
   pixels sautés ; la septième série ne doit changer aucun pixel) ; un ou deux autres jeux 3DS (ombres PICA,
   relecture de profondeur, pochoir, décalage de polygone) pour `migrated`, `fs_depth` et `stencil_materialized`.

## Arène demandée

128 Mio, tout résident :

| Console | Répartition | Total |
| --- | --- | --- |
| Old 3DS | 2 × 32 Mio d'application + 2 × 2 Mio inactifs + 16 Mio de shaders | 96 Mio |
| New 3DS | 4 × 24 Mio + 4 × 2 Mio + 16 Mio | 128 Mio |

## Identité et notice

`libretro_source_cores.py` remplace dans la collection le binaire, son enregistrement d'identité (`version`
2127.0-rc5, `sourceCommit`, source, correctif, `jitInterface: 1`, `jitArenaBytes`) et, dans
`Libretro-Licenses/LIBRETRO_CORES.txt`, les lignes qui décrivaient la release officielle (`noticeLines` de
`source.json`) ; il y ajoute la provenance du binaire. Les notices de l'application (`NOTICE.md`,
`assets/legal/THIRD_PARTY_NOTICES.md`, `assets/legal/libretro/`) changent avec la livraison qui adopte ce binaire.

## Ce qui n'est pas vérifié

Vérifié :
- application du correctif sur l'archive rc5 et empreinte de l'en-tête ABI dans l'arbre ;
- compilation iOS de la même version du correctif sur alpha1 (run 45182286491) ;
- banc hôte Linux de l'arène et de la séparation écriture/exécution d'oaknut (sur alpha1) ;
- assemblage du spin-lock pour arm64-apple-ios14.0.

Vérifié pour les images par trame : vérification syntaxique de `libretro_vk.cpp` (clang 18, C++20, mêmes définitions
qu'avant le changement, qui passent aussi sur l'original).

Vérifié pour le rendu par tuiles :
- vérification syntaxique (clang 18, C++20) des fichiers changés et de ceux qui incluent leurs en-têtes
  (`vk_blit_helper`, `vk_pipeline_cache`, `vk_graphics_pipeline`, `libretro_vk`), sans nouvel avertissement ;
- application du correctif sur l'archive rc5, arbre obtenu identique à l'arbre vérifié.

Vérifié pour la deuxième série (27 novembre 2026, hôte Linux x86-64, 2 cœurs) :
- application du correctif sur l'archive rc5 téléchargée (SHA-256 contrôlé), arbre identique à l'arbre de travail ;
  le correctif d'avant se régénère octet pour octet par la même commande (`git diff`, abréviation 7) ;
- compilation hôte (clang 18, `-Werror` du projet) de `video_core` entière (Vulkan, OpenGL, cache), de dynarmic
  (dorsal x64) et d'`arm_dynarmic.cpp` ;
- vérification syntaxique pour AArch64 des fichiers du dorsal arm64 touchés et de leurs voisins ;
- séquence de recherche émise par oaknut, désassemblée par `llvm-mc` : 13 instructions attendues, case identique à
  `FastDispatchIndex` ;
- dynarmic arm64 compilé pour Linux AArch64 (GCC 13) et exécuté sous `qemu-aarch64` : 23 cas A32 de dynarmic
  passés, dont 4 cas écrits pour cette vérification et laissés hors du dépôt (pas de nouveau test pour les cœurs) :
  résultat identique avec et sans la table, **5 retours au répartiteur au lieu de 20 004** pour 20 000 appels
  indirects, passage ARM → Thumb, aucune entrée périmée après `InvalidateCacheRange` ou `ClearCache`, arrêt en fin de
  tranche de temps sur une boucle de sauts indirects. Le cas « ASIMD Decoder » (ordre des tables), très long sous
  qemu, n'a pas été relancé. Ni le temps sous qemu ni ce décompte ne mesurent le gain sur l'A18 Pro.

Compilation iOS de la deuxième série : run
[46032835264](https://github.com/TarbleFR/RewindBox/actions/runs/46032835264) (commit `d2838526`, Xcode 26.3), réussi ;
artefact `LibretroCores-d2838526a76a4a9770e36e7558002d768dae0ae4` (id 15216436265, 56 456 825 octets,
`sha256:2ba5b65e…218f`). `azahar_libretro` : `ce23b6b1356cf87b77d434e3c5fe63fd1bb25b8438201bbe0f51708c058324e9`,
17 072 016 octets (16 408 de plus que `edd641bd`), arm64 iOS 14.0, interface JIT 1, contrôles d'exports, de chaînes
et d'imports interdits du script passés ; aucun avertissement de compilation dans les fichiers changés. DeSmuME
`9adc00f2…` identique à la collection `57b47ff2` ; les deux Beetle PSX recompilés depuis les mêmes sources.

Vérifié pour la cinquième série (29 novembre 2026, hôte Linux x86-64, 4 cœurs) :
- correctif régénéré par `git diff --abbrev=7` ; appliqué (`git apply --check` puis `git apply`) sur l'archive rc5
  téléchargée (SHA-256 contrôlé, `GIT-COMMIT` = `6f293a24`), arbre identique à l'arbre compilé ; l'arbre de
  l'ancien correctif n'en diffère que par les 16 fichiers de cette série et `vulkan_blit_color.frag` ; en-tête ABI
  inchangé (`84c59f24…`) ;
- compilation hôte complète de `video_core` et `citra_libretro` (clang 18, `-Wall -Werror` du projet, aucun
  avertissement), édition de liens d'`azahar_libretro.so` ; fichiers changés recompilés avec `-DIOS`
  (vérification syntaxique des chemins réservés à iOS) ;
- `vulkan_blit_color.frag` compilé par le même `CompileGLSL` qu'au lancement, SPIR-V validé (Vulkan 1.1) :
  `OpImageFetch` Lod 0 sur `floor(texcoord)`, binding 0 du jeu 0 comme `SINGLE_TEXTURE_BINDINGS` ;
- correspondance des texels du blit par passe et de `vkCmdBlitImage` NEAREST recalculée en float32 pour 2400,
  3200, 3600 et 4000 lignes, retourné ou non : identique, échantillons au centre des texels (0,5 texel de marge).
Compilation iOS de la cinquième série : run
[46281642069](https://github.com/TarbleFR/RewindBox/actions/runs/46281642069) (commit `b98023dd`, Xcode 26.3, job
`source-cores`), réussi ; artefact `LibretroCores-b98023ddb2752ace1b4ff3a8ae726306b95c0fd1` (id 15318647919,
56 488 888 octets, `sha256:916b0628…d35d`, expire le 13 décembre). `azahar_libretro` :
`262711a9add4c416a2e1d83422d51fc8eb8e02af2c7d548499ef17fe3e073818`, 17 088 472 octets, arm64 iOS 14.0, interface
JIT 1 (`-Werror` du projet, donc aucun avertissement dans `src/`). Pont iOS : étape « Compile every bridge and
rcheevos source for iPhone » du run [46281641905](https://github.com/TarbleFR/RewindBox/actions/runs/46281641905)
réussie ; dans ce même workflow, les jobs `dart` (2 tests Flutter) et `skin-press` (artefact épinglé introuvable),
comme toute la sonde simulateur (run 46281641894, même téléchargement), échouaient déjà de la même façon au
commit `61561686`, avant tout code de cette série.
Non vérifié : image et FPS sur iPhone (aucune IPA pour l'instant).

Vérifié pour la sixième série (30 novembre 2026, hôte Linux x86-64) :
- correctif régénéré (`git diff --abbrev=7`), appliqué sur l'archive rc5 vierge : arbre identique à l'arbre
  compilé (53 fichiers, le shader `vulkan_blit_color.comp` en plus) ;
- compilation hôte complète d'`azahar_libretro` (clang 18, options du projet) ;
- `vulkan_blit_color.comp` compilé par le `CompileGLSL` d'Azahar, SPIR-V validé par SPIRV-Tools ;
- banc Vulkan sur lavapipe (Mesa 25.2, llvmpipe) avec les SPIR-V réels (`blit_color.comp`, `blit_color.frag`,
  `full_screen_triangle.vert`) : 170 cas identiques au bit près à `vkCmdBlitImage` NEAREST, aucun texel modifié
  hors du rectangle par le calcul ; RGBA4 non exécuté (format absent de lavapipe).
- traduction SPIR-V → MSL du shader de calcul par SPIRV-Cross à la révision qu'embarque MoltenVK 1.2.8
  (`de0e72a0`, `--msl --msl-version 20400 --msl-ios`) : réussie, signe entier par l'assistant `sign` de SPIRV-Cross,
  `source.read(…, 0)` et `dest.write(…)` (la compilation MSL elle-même se fait sur l'iPhone, à la création du
  pipeline au démarrage du cœur).
Compilation iOS de la sixième série : run
[46370113180](https://github.com/TarbleFR/RewindBox/actions/runs/46370113180) (commit `90431ef9`, Xcode 26.3, job
`source-cores`), réussi ; artefact `LibretroCores-90431ef9fec1db9fd1733b331c54fce48e634cd1` (id 15354269782,
56 507 595 octets, `sha256:dbb6006e…1542`, expire le 14 décembre). `azahar_libretro` :
`6317cd09b23f1dc270f518c9985ce864f5640979164d1317106a5af494e4152f`, 17 088 480 octets, arm64 iOS 14.0, interface
JIT 1. DeSmuME `8d7b9236…`, Beetle PSX HW `fbe2270f…` et Beetle PSX `743ea699…` identiques au bit près au run
46315840790 (`49712f63`) : les autres cœurs ne changent pas.
Non vérifié : image et FPS sur iPhone (aucune IPA).

Pas encore vérifié :
- sur iPhone : `folded` proche de `deferred`, `created` proche de 0 en course, `retained` non nul, image identique
  (effacements, HUD, ombres de jeux qui en ont, effets lisant la profondeur), FPS et `frame_ms_p95` à 9× et 10×,
  `dispatch_per_s` et `full` dans `[rb-jit] azahar cpu` ; la compression sans perte elle-même n'est pas observable
  dans le journal (seulement par le débit mémoire dans Instruments ou par les FPS) ;
- la compilation iOS sur rc5 (demandée au job `source-cores`) ;
- le fonctionnement sur iPhone ;
- la fréquence des vidages de cache à 24–32 Mio et le nombre réel de shaders par jeu. Les lignes `[rb-jit]` du
  journal les mesureront.
- la remise directe des images par trame : le journal de session doit écrire `vulkan: frames reach Metal directly,
  no copy` (sinon `by a GPU copy`, voie d'avant), et la surcouche de performances donner les FPS et le temps GPU
  à 10×.
- le rendu par tuiles sur iPhone : image identique (effacements, HUD, ombres) et lignes `[rb-perf]` avec
  `folded` proche de `fills` et `passes` en baisse. Le gain dépend du jeu : un jeu qui efface autrement ou dessine
  dans beaucoup de cibles en gagne moins. 60 images/s constantes à 10× restent limitées par le GPU et la chauffe
  de l'iPhone.
