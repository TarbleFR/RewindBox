# Azahar 2127.0-rc5 avec le JIT de RewindBox

> **6 décembre 2026.** Les anciens résultats et projections du dispositif retiré ne sont pas utilisables. Référence actuelle : série 13, vérifier [source.json](source.json) et la collection épinglée. Les contrôles de justesse, les oracles image/audio et les mesures directes restent distincts des performances physiques. Voir [AGENTS.md §6](../../AGENTS.md#6-optimisations-directes--preuve-sur-appareil).

Correctif `rewindbox-jit.patch` (147 fichiers, +24916/−3239) appliqué à la source officielle 2127.0-rc5, révision `6f293a24`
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

## Historique des séries 7 à 12

Les résultats des anciennes campagnes sont retirés comme références. Les correctifs effectivement présents dans le patch courant sont conservés.

## Performances : treizième série, correctifs ciblés sur journal privé MK7 (6 décembre 2026)

**Point de départ physique observé sur iPhone 16 Pro Max (IPA 887, série 12 `55867b89`, Apple A18 Pro, Vulkan/MoltenVK).**
- Journal privé fourni par le mainteneur après signalement de chutes récurrentes à 30–40 i/s en course Mario Kart 7 (Europe Rev 2) : la session était en pratique configurée en **×8** (`res=8`, `disp_scale=8`, `rt=1920x3200`) et présentait un effondrement net à `t≈102 s` (`p95=29,64 ms`, `p99=39,38 ms`, `max=42,80 ms`) attribué à deux goulets réels dans les compteurs `[rb-perf]` :
  1. **`RightEyeDisabler` bloqué à `right_eye=0,00`** : MK7 utilise un triple tampon LCD, un décalage de balayage `+0x2000` dans les transferts d'affichage, un pré-rendu d'ombres dans la première liste de commandes et plusieurs viewports dans la seconde liste ; les motifs précédents ne s'armaient pas, laissant l'œil droit dessiné en 2D.
  2. **Readbacks synchrones `D24S8 8×8` (occlusion solaire)** : `downloads=0,10`, `finishes=0,10`, `finish_ms=1,55` (`≈15,5 ms` de blocage CPU→GPU par readback) avec `split=1` (coupure de passe de rendu en milieu de passe) sur la moitié des occurrences.

Correctifs ciblés sur les causes observées dans le journal privé, suivis d'un audit de justesse. Les mesures de l'ancien dispositif ont été retirées ; la tenue physique à 60 i/s en ×10 reste à vérifier.

| Lot (exp.) | Axes | Fichiers clés | Changements retenus  |
| --- | --- | --- | ---  |
| `RightEyeDisabler` triple-tampon & décalage `+0x2000` (`S13_EXP01`) | GPU TBDR, Bande passante ×10 | `right_eye_disabler.{h,cpp}`, `pica_core.{h,cpp}`, `gpu.cpp` | Anneaux LCD 4 emplacements (gauche/droit/bas) avec TTL 16 trames et réinitialisation 3D→2D ; inclusion par plage mémoire (`+0x2000`) ; armement direct au transfert gauche (après pré-ombres) ; Motif 1 `single_color_target` tolérant les multi-viewports ; confirmation 3 trames ; plages de veille couleur/profondeur exactes par BPP  |
| Readbacks `D24S8` pré-stagés asynchrones (`S13_EXP02`) | GPU TBDR, Latence / Stalls `Finish()` | `vk_texture_runtime.{h,cpp}`, `vk_blit_helper.{h,cpp}`, `vk_scheduler.{h,cpp}`, `vk_render_manager.cpp`, `vk_master_semaphore.cpp`, `libretro_vk.cpp` | Anneau dédié 128 Kio visible hôte (`PRE_STAGE_SLOTS=8 × 16 Kio`) pour readbacks `D24S8` appris (`≤64×64`) : `DepthToBuffer` exécuté en fermeture de passe / `CopyTextures`, ticket exact via `Scheduler::RecordingTick()`/`IsSubmitting()`, et `Surface::Download()` résolu à la trame suivante par `scheduler.Wait(tick)` + `memcpy` sans `EndRendering()`, sans `Finish()` ni soumission supplémentaire  |
| Diagnostics bornés & durcissement post-audit (`S13_EXP03`, `audit_fix_s13`/`b`) | Stabilité, ARM64/MoltenVK, Justesse | 15 fichiers `src/video_core/` + `libretro_vk.cpp` | Plafond par type `NoteDiag` (`≤6`/type, 48 emplacements + `p1_reject`), étiquettes `d24s8_prestaged_async`/`same`, bits `depth_test`/`depth_write`/`identity_depth`/`WBuf`/`has_depth` dans `NotePassCoverReject(1)` (`S13_EXP03`, 0 % coût établi) ; **26 constats d'audit corrigés** dont `ETC1`/`ETC1A4` dans `safe_tex_nibbles_per_pixel` (supprime tout `UNIMPLEMENTED()` sous veille), `SafeDisplayBytesPerPixel`, ordre mémoire ARM64 `acquire`/`release` dans `MasterSemaphoreLibRetro`/`Fence`, `download_buffer.Commit` avant `memcpy`, barrières shader `DepthToBuffer`, sortie rapide 2D (`known_2d_only`) et isolation `pattern1_left_depth_buf` (préserve `stereoscopic_2d` Motif 2)  |

**Vérifié sur hôte Linux x86-64 pour la treizième série durcie (`894ffdbe`, 6 décembre 2026 — contrôles de justesse uniquement).**
- Correctif final régénéré sur rc5 vierge : 93 fichiers, `+13569/−1861` (delta série 13 seule : 15 fichiers, `+1442/−281`), SHA-256 `faf40f3824518f6290cde00e1b99fe37078e9e924d3ead1b6f11638ee284da51` ; `git apply --check` sur l'arbre rc5 vierge réussi ; en-tête ABI inchangé (`84c59f24…`).
- Suite `tools/azahar_bench/suite.sh` (39 charges) + 7 charges S12/S13 (`46` charges) : **`ALL_FIDELITY_OK`** (`0` écart image/audio sur `45/45` charges déterministes/`cubemap`, `stereoscopic_2d-x1` `no work change` ; `gpusprites` exclu car aléatoire).
- `RBH_POISON=1` + validation de synchronisation Khronos (`VK_LAYER_KHRONOS_validation`, `VALIDATE_SYNC=true`, `SYNCHRONIZATION_VALIDATION_EXT`) sur 8 charges : **`VVL_SYNC=0/0`** (`8/8`).
- Compilation syntaxique `-DIOS` et `-DENABLE_FREECAM` : `20/20` OK (`10/10` `.cpp` modifiés) ; stéréo 3D ON (`Side by Side`, `factor_3d=50`) exact `2/2` (zéro saut d'œil droit) ; relance avec cache disque persistant exacte.
- **Compilation iOS de la treizième série.** Run [47651631441](https://github.com/TarbleFR/RewindBox/actions/runs/47651631441) (commit `c5637b6b`, Xcode 26.3, `14m49s`, job `source-cores`, `cores` ignoré), réussi ; artefact `LibretroCores-c5637b6bbb8cfd7c8fb97bb72b73e3f67e9e4e6d` (id `15989236533`, `56 607 282` octets, `sha256:f6a1dd129d0d8e2ea8fd0ead9284b9e30c4baf075fa785ba9d2845a884449222`, vérifié contre l'API GitHub, expire le `2026-12-20T13:06:16Z`), épinglé dans `COLLECTIONS` (`.github/diagnostics/libretro_source_collections.py`). `azahar_libretro` : `768c2c984ecbb0c13f6c9b7accdca58e0f6dc56521efadc416e21d41f099c785`, `17 285 376` octets (`+32 808` o vs série 12), Mach-O `arm64`, `platform=2` (iOS `14.0.0`), `fileType=6`, interface JIT 1 (`jitArenaBytes=134217728`), `26` exports dont `_rewindbox_libretro_jit_install`, 5/5 chaînes attendues présentes, aucun import interdit (`_task_set_exception_ports`, `_mach_msg`), `sourcePatchSha256` `faf40f38…`. Comparée membre par membre à `15981271010` (247 fichiers) : seuls `azahar_libretro`, `identity.json` et `Libretro-Licenses/LIBRETRO_CORES.txt` diffèrent (`desmume_libretro`, `mednafen_psx_hw_libretro`, `mednafen_psx_libretro` et les 241 autres fichiers, soit 244 fichiers, sont identiques octet pour octet) ; `libretro_source_collections.verify` réussi.
- **Livraison IPA privée 891.** [Manifeste gelé](../../build-utils/delivery/891.json), [run 47653955366](https://github.com/TarbleFR/RewindBox/actions/runs/47653955366) vert du premier coup sur `ff72b744b` (`preflight` `2m9s`, `republish` `2m38s`, `application` `21m39s`, groupes Flutter/natifs `not-run`, `98` images natives, `44` empreintes conservées / `2` remplacées / `13` modifiées vérifiées, `0` écart non déclaré, tous les autres moteurs de l'IPA 890 inchangés — S2Arm `0320`–`0327` `0e715e94…`, MeloNX phase 23 `90180d44…`, RPCS3 Core 956 `8d8ad700…`, Dolphin ABI 8, ARMSX2, Xenia `d143b5a1…`, `NS2Pro`, dépendances MeloNX et Sustained Execution). Artefact chiffré complet `15990701437` (`340 810 141` o, `sha256:b67947ea…`) et 4 pièces chiffrées (`15989889496`, `15989904417`, `15990178530`, `15991225037`, `85 204 462` o chacune, destinataire `delivery-rewindbox-recipient.pem`, expirent `2026-12-20`), non déchiffrée hors ligne.
- **Statut physique iPhone 16 Pro Max (A18 Pro) `NON_CONCLUANT`** (les mesures hôte x86/lavapipe, la compilation iOS et l'empaquetage de l'IPA 891 ne prouvent ni la disparition des chutes 30–40 i/s ni 60 i/s constants en ×10 sur A18 Pro ; vérifier dans le prochain journal iPhone `disp_scale=10`, `right_eye`, `p1_confirm`/`p1_skip`, `d24s8_prestaged_async split=0`, `finishes`, `finish_ms`, `fps`, `p95`/`p99`).

## Quatorzième série : soumission par passe sur MoltenVK (7 décembre 2026)

**Journal analysé (observé).** Session Live Debug `2de278a6` du 7 décembre (07:32–07:46 UTC, segment 1, nouvelles
lignes seulement), iPhone 16 Pro Max, cœur des IPA 893–895 (`74da7a9b`, déduit des compteurs : la ligne de version
précède la base). ×10 effectif (`res=10`, `rt=2400x4000`, `disp_scale=10`), JIT Dynarmic, remise directe à Metal,
œil droit sauté (`right_eye=1.00`). Fenêtres de 600 images :

| Phase | Fenêtres | i/s | GPU ms | CPU ms | `thermal` |
| --- | --- | --- | --- | --- | --- |
| Menu principal (avant +373 s) | écrans 3D | 35,9–47,3 | 21–27 | 2,7–6,1 | 0 |
| Course 1 (+397 → +645 s) | 23 | moyenne 53,8 (44,2–60,3) | moyenne 17,6 (13,0–22,6) | 4,9–6,7 | 0 |
| Course 2 (+677 → +912 s) | 21 | moyenne 57,8 (49,6–60,0) | moyenne 15,4 (13,0–18,8) | 4,9–6,0 | 1 dès +689 s |

Une seule soumission par image (`submits=1.0`). Relectures D24S8 apprises (occlusion solaire) : `finish_ms` /
`downloads` ≈ 8,3 à 8,75 ms d'attente par relecture asynchrone ; fenêtres où le GPU n'est pas occupé tout le temps
sous 60 i/s (ex. GPU 15,8 ms pour 18,5 ms par image). Compilations de pipelines aux changements de scène (jusqu'à 66,
1,9 s de compilation, 221 à 475 ms d'attente) et une en course (12, 172 ms). Empreinte 1,53–1,55 Go. Les chutes de
la course 1 (appareil froid) suivent le contenu du circuit, pas la chauffe.

**Cause (code).** Azahar soumet une passe majeure (> 20 dessins) dès sa fin sur Mali et Adreno
(`Instance::ShouldFlush`), pas sur MoltenVK : tout le travail d'une image partait en une soumission, à la fin de
l'enregistrement. Le GPU ne pouvait commencer la première passe d'une image qu'à ce moment, et la copie anticipée de
profondeur (fin de la passe qui l'a dessinée) partait avec la fin de l'image : la relecture de l'image suivante
attendait donc tout le GPU de l'image précédente, puis le GPU restait inoccupé le temps que le CPU finisse l'image.

**Changements du cœur (`rewindbox-jit.patch`).**

| Chantier | Fichiers | Effet attendu (non mesuré sur iPhone) |
| --- | --- | --- |
| Soumission en fin de passe majeure sur MoltenVK | `vk_render_manager.cpp` | Même règle que Mali/Adreno (passe de plus de 20 dessins), sauf si un effacement est retenu pour une passe suivante (il serait écrit à part). Mêmes commandes, même ordre, même file : seules les frontières de soumission changent. Le GPU commence une passe pendant que le CPU enregistre la suite ; une relecture D24S8 attend sa passe, pas toute l'image. |
| Diagnostics | `vk_rasterizer.{h,cpp}`, `vk_render_manager.h`, `vk_rewindbox_perf.h`, `renderer_vulkan.cpp` | `pass_flushes` (passes soumises dès leur fin, par image) en fin de ligne `[rb-perf] azahar draws` ; une ligne `[rb-perf] azahar pass color=FMT@ADDR depth=FMT@ADDR fb=LxH uses=CZ area=(x,y) LxH scissor=…` par forme de passe distincte (24 au plus) pour dire ce que sont les deux passes pleine taille de MK7. |

**Audit du lot `969c5fce` (IPA 893–895), sans nouvelle modification.** SPIRV-Cross à la révision de MoltenVK 1.2.8
(`de0e72a0`) ignore `RelaxedPrecision` en sortie Metal (« precision » n'existe qu'en GLSL ES) : les calculs restent
en FP32 sur iPhone, ni gain ni risque. Banc `tools/azahar_bench` (lavapipe, `rbharness`, 26 charges dont les exemples
citro3d et les charges MK7 du dépôt, 28 exécutions à ×1, ×8 et ×10) : série 13 (`faf40f38`) contre le cœur actuel,
**images identiques** sur toutes les exécutions ; instructions de fragments exécutées −11 % sur `mk7c-x10` (compte
lavapipe, pas un temps A18).

**Preuves disponibles.**
- Compilation hôte d'`azahar_libretro` ; correctif régénéré, appliqué sur l'archive rc5 vierge : arbre identique.
- Banc : cœur actuel contre le même cœur avec la soumission par passe forcée sur tous les pilotes (pour l'exercer sur
  lavapipe), 28 exécutions **identiques au bit près** ; `submits` passe de 1,14 à 3,14 par image sur `mk7c-x10` et
  `rbstress-x8`. Cœur final (MoltenVK seulement) identique au cœur actuel sur `mk7c-x1` et `mk7d-x1`.

**Compilation iOS de la série 14.** Run [47781405168](https://github.com/TarbleFR/RewindBox/actions/runs/47781405168)
(commit `ff624aa8`, Xcode 26.3, job `source-cores`), réussi ; artefact `LibretroCores-ff624aa81e87e475f70b29b6194c3d3e5dcdbc23`
(id `16043394641`, `56 613 918` octets, `sha256:d205f8aa63f6adc7cfe72d418a0cd9d836dac85f9a0f963ac324a08be14fc783`, expire le
21 décembre), téléchargé et vérifié : `azahar_libretro` `72135dd21f5408d66607b4fd28dda5dc314a9d020e5db0bc6ac33f4f3a615746`
(`17 301 768` octets, Mach-O arm64, iOS 14.0, interface JIT 1, export `_rewindbox_libretro_jit_install`, nouvelles
chaînes présentes, aucun import interdit, `sourcePatch` `8c0e5299…`). Comparée membre par membre à `16007690003` : seuls
`azahar_libretro`, `identity.json` et `Libretro-Licenses/LIBRETRO_CORES.txt` diffèrent, les 244 autres fichiers sont
identiques octet pour octet. Épinglée dans `COLLECTIONS` (`.github/diagnostics/libretro_source_collections.py`).

**À valider sur iPhone (prochaine session).** `pass_flushes` ≈ 2 par image en course et `submits` ≈ 3 ; `finish_ms`
/ `downloads` nettement sous 8,5 ms ; écart entre temps d'image et `gpu_ms` réduit sous 60 i/s ; FPS, p95/p99 et
`thermal` à scène comparable ; lignes `[rb-perf] azahar pass` ; image identique (rien ne doit changer à l'écran).

### Série 14b : temps GPU par passe et trace de séquence (7 décembre 2026)

Diagnostics seulement (aucun changement de rendu), pour choisir le prochain levier sur des mesures d'iPhone plutôt que
par hypothèse :
- `gpu_split_ms=a/b/c/d` en fin de ligne `[rb-perf] azahar draws` : temps GPU par image des soumissions selon leur
  ordre dans l'image (1re, 2e, 3e, 4e et suivantes). Avec la soumission en fin de passe majeure, c'est le temps de
  chaque passe (écran du haut, écran du bas, composition) ; même mesure que `gpu_ms` (complétions de fences, borne
  haute), `vk_scheduler` étiquette chaque soumission, `libretro_vk` l'additionne par étiquette.
- `[rb-perf] azahar seq f=N …` : à la fin d'une fenêtre où `resumed` dépasse 0,3 par image, deux fois au plus par
  session, une ligne par passe commencée (`pass`) ou finie (`end`), transfert d'affichage (`xfer`), copie de texture
  (`copy`), remplissage (`fill`) et relecture (`readback`) des deux images suivantes (96 lignes au plus) : ce qui coupe
  une passe et la fait reprendre sur sa propre cible (`resumed=0.50` en course MK7, soit ≈ 170 Mo de relecture et
  d'écriture d'attachements à ×10 par reprise).

Banc : images identiques au cœur de la série 14 (`mk7c-x1`, `hazards-x1`, `rbstress-x1`) ; trace exercée sur la
charge MK7 du banc (essai local seulement, déclenchement forcé).

**Compilation iOS de la série 14b.** Run [47784139979](https://github.com/TarbleFR/RewindBox/actions/runs/47784139979)
(commit `d9788308`, job `source-cores`, 16 min 28 s), réussi ; artefact
`LibretroCores-d9788308e7cc531c7c193f540c6edde0709119d0` (id `16043668915`, `56 615 305` octets,
`sha256:c3de3569d253a9ed77fd777d2bc1c41a4518563691539745f0c508b24e03e384`, expire le 21 décembre), téléchargé et
vérifié : `azahar_libretro` `804551f8c0080ca61616da5858ff3cdddf0414d6508d0d3692fca490380e6f3a` (`17 301 768` octets,
Mach-O arm64, iOS 14.0, interface JIT 1, export `_rewindbox_libretro_jit_install`, chaînes `gpu_split_ms` et
`azahar seq` présentes, aucun import interdit, `sourcePatch` `b67d35f0…`). Contrôles Libretro de la recette rejoués sur
la collection décompressée : 35 cœurs, 246 empreintes, exports ABI, 4 cœurs compilés avec leur interface JIT.
Comparée membre par membre à `16043394641` et à `16007690003` : seuls `azahar_libretro`, `identity.json` et
`Libretro-Licenses/LIBRETRO_CORES.txt` diffèrent. Épinglée dans `COLLECTIONS`.

**Livraison.** Séries 14 et 14b embarquées dans l'IPA privée 896
([run 47789612825](https://github.com/TarbleFR/RewindBox/actions/runs/47789612825) sur `6d703485`, collection
`16043668915` authentifiée dans l'application, empreinte embarquée d'`azahar_libretro` `c2f40a7d…`, 98 images sans
changement non déclaré), compilée et chiffrée ; aucune validation sur iPhone.

### Mesures sur iPhone des séries 14 et 14b (IPA 896, 7 décembre 2026)

**Journal analysé (observé).** Session Live Debug `2de278a6`, segment 2 (09:56–10:09 UTC), iPhone 16 Pro Max, cœur
de l'IPA 896 (série 14b, identifié par l'UUID Mach-O d'`azahar_libretro`). ×10 effectif (`res=10`, `rt=2400x4000`,
`disp_scale=10`), JIT Dynarmic, remise directe à Metal, œil droit sauté (`right_eye=1.00`), `thermal` 0 puis 1 dès
10:00:53, empreinte 1,56–1,77 Go, aucune ligne d'erreur (Vulkan, périphérique perdu, alerte mémoire). Fenêtres de 600
images, circuits non identifiés (pas de comparaison à scène identique avec le segment 1) :

| Phase | Fenêtres | i/s moyenne (min–max) | Fenêtres à 60 | GPU ms | `gpu_split_ms` a / b / c (moyennes) | p95 ms |
| --- | --- | --- | --- | --- | --- | --- |
| Écran titre (37 dessins) | 3 | 42,8 (39,6–47,7) | 0 | 20,9–25,3 | 22,7 / 0,8 / 0 | 24,6–29,8 |
| Course 1 (appareil froid) | 18 | 55,9 (52,5–60,0) | 3 | 16,6 (14,6–18,6) | 7,3 / 8,6 (6,2–10,5) / 0,8 | 18,5–32,4 |
| Course 2 (`thermal=1`) | 22 | 59,7 (57,2–60,0) | 18 | 14,8 (8,1–16,1) | 7,1 / 6,8 / 0,9 | 17,9–20,4 |
| Course 3 | 14 | 59,4 (54,9–60,1) | 11 | 13,2 (7,6–15,6) | 6,7 / 5,8 / 0,7 | 18,3–23,3 |

**Attendus de la série 14.** `pass_flushes=2.00` et `submits=3.0` par image en course : confirmés. Sous 60 i/s, le
temps d'image égale désormais `gpu_ms` (ex. 53,9 i/s pour 18,56 ms de GPU) : le GPU n'attend plus le CPU, la limite est
le travail GPU lui-même (CPU 5,3–6,8 ms par image). Relectures D24S8 : encore 7,4 à 13,5 ms d'attente par relecture
en course (0,07 à 0,15 relecture par image), donc **pas** de baisse nette sous 8,5 ms. Image : non vérifiable par le
journal (aucune capture d'écran) ; fidélité graphique non validée sur appareil.

**Ce que montre la série 14b.** Les traces `seq` (début de course) donnent la structure d'une image : passe pleine
taille sur la cible `180F8000` (256×416), transfert vers l'écran du haut, seconde passe sur la même cible, puis
transfert vers l'écran du bas une image sur deux (`transfers=1.50`) ; l'autre image, la seconde passe finit avec
l'image et la passe suivante reprend la même cible (`resumed=0.50`). La 2e soumission (transfert du haut et seconde
passe) coûte autant que la première : 8,6 ms en moyenne en course 1, jusqu'à 10,5 ms ; sa variation explique celle
du GPU (corrélation 0,97 avec `gpu_ms`, −0,87 avec les i/s) et donc les chutes de la course 1. Sur l'écran titre, une
seule passe de 37 dessins prend 20 à 24 ms de GPU.

**Hypothèses non établies.** Contenu de la seconde passe (écran du bas une image sur deux ; l'autre image, passe dont le
résultat n'est transféré nulle part avant que la passe suivante reprenne la cible), et dessins qui dominent l'écran
titre : coût par pixel (éclairage par fragment, LUT, mélanges) ou surface tracée, non mesurés.

**Autres anomalies observées.** Attentes de pipelines à la première rencontre de shaders : 115 à 183 ms en course
(2 à 4 pipelines, ≈ 60 ms de compilation Metal chacun), 84 à 343 ms dans les menus ; retours au premier plan de
l'application (`WillResignActive`) : images de 446 à 543 ms, hors moteur.

**Prochain lot proposé (non commencé, capture arrêtée).** Temps GPU par soumission selon sa cause (passe finie par le
transfert du haut, par celui du bas, par la fin d'image ; composition) et recensement des fragments par dessin
(requêtes d'occlusion précises, compte d'échantillons, et réglages du shader de fragment : éclairage, LUT, brouillard,
texture procédurale, étages TEV, mélange, test alpha) sur deux images des fenêtres chargées, pour nommer ce qui coûte
dans la seconde passe et l'écran titre avant de le corriger. **Abandonné à la demande du mainteneur** (série 15 de
recensement retirée, arbre revenu à la série 14b) : les journaux existants suffisent, les séries suivantes optimisent
directement.

## Seizième série : passe gardée ouverte par-delà la fin d'image (7 décembre 2026)

**Cause (journaux existants, aucun nouveau diagnostic).** Traces `seq` de la série 14b : en course, une image sur
deux, la seconde passe (même cible que l'écran du haut) est encore ouverte quand l'image finit, et la passe suivante
reprend la même cible (`resumed=0.50`). La fin d'image fermait cette passe : couleur, profondeur et stencil écrits en
mémoire, puis relus à la reprise, ≈ 170 Mo à ×10 par reprise, dans la 2e soumission (6,2–10,5 ms de GPU, corrélée à
0,97 avec `gpu_ms`).

**Changements du cœur (`rewindbox-jit.patch`).**

| Chantier | Fichiers | Effet |
| --- | --- | --- |
| Écrans soumis avant la passe ouverte | `renderer_vulkan.{h,cpp}`, `vk_scheduler.{h,cpp}`, `vk_render_manager.{h,cpp}`, `vk_rasterizer.cpp` | Si une passe de jeu est encore ouverte en fin d'image, que son prologue n'a pas encore été exécuté et qu'aucun écran affiché n'est l'un de ses attachements, la composition des écrans est enregistrée à part, exécutée dans le prologue de cette passe (après tout ce qui précède la passe) et soumise là. La passe reste ouverte et continue dans le command buffer suivant, que l'image suivante remplit : plus d'écriture puis de relecture de ses attachements autour de la fin d'image. Mêmes commandes, même ordre pour chaque image qu'elles touchent. Si quelque chose ferme la passe, en ouvre une autre ou soumet pendant l'enregistrement des écrans, la passe se ferme d'abord et les écrans la suivent, comme avant. |
| Ticks GPU | `vk_scheduler.{h,cpp}`, `vk_master_semaphore.h`, `libretro_vk.h`, `vk_texture_runtime.cpp`, `renderer_vulkan.cpp` | Cette soumission signale le tick précédent (les dessins de la passe ouverte, du tick courant, ne sont pas dedans) ; seules les fences libretro, complétées dans l'ordre de soumission, acceptent une valeur répétée (`CanResignal`). `Wait` soumet d'abord un tick dont tout le travail n'est pas soumis (`SubmittedTick`) ; le limiteur d'avance attend la dernière soumission ; une copie anticipée de profondeur garde son tick entier, pour que sa relecture n'attende jamais les dessins d'une passe gardée ouverte. Le premier dessin de chaque passe relie pipeline, états dynamiques et descripteurs (command buffer neuf). |
| Image suivante qui ne reprend pas la passe | `vk_render_manager.{h,cpp}`, `vk_rasterizer.cpp` | Le premier dessin après la fin d'image calcule sa couverture (effacement par dessin) même sur les cibles de la passe gardée ; « le dessin continue la passe ouverte » est testé exactement (même framebuffer, même zone, dans l'étendue rognée, `ContinuesPass`), si bien qu'un dessin qui en commence une autre ne recopie plus les lignes périmées de sa surface ; l'étendue apprise de la passe gardée n'est pas élargie par ce dessin. Sans cela, la charge `mk7e` rechargeait couleur et profondeur et copiait 80 lignes une image sur deux. |
| Banc | `tools/azahar_bench/rbstress_mk7e`, `rbstress_mk7f`, `suite.sh` | Seconde passe MK7 ouverte en fin d'image puis abandonnée (`mk7e` : transfert du bas une image sur deux) ou reprise (`mk7f` : écran du bas dessiné en deux moitiés de part et d'autre de la fin d'image). |

**Preuves disponibles (banc lavapipe, `rbharness`, contre la série 14b).**
- 31 exécutions (`mk7c`, `mk7d`, `mk7e`, `mk7f`, `rbstress`, `hazards`, `cover` et `cover_vs` sous `RBH_POISON=1`,
  19 exemples citro3d ; ×1, ×8, ×10) : **images et audio identiques** sur toutes les charges déterministes
  (`ALL_FIDELITY_OK`).
- `mk7f-x10` : attachements 238,1 → 193,3 Mo par image (−18,8 %), dont profondeur 84,5 → 58,9 Mo et stencil
  34,6 → 28,2 Mo ; passes 3,00 → 2,58 par image ; sur 38 images, relectures 1 438 → 624 Mo et écritures
  7 165 → 6 305 Mo. `mk7f-x1` : 2,389 → 1,887 Mo par image. `mk7e` : mêmes passes et mêmes octets sur deux images
  (×1 identique compteur par compteur). Autres charges inchangées.
- Coût : l'emplacement d'affichage lu par les écrans est libéré une soumission plus tard ; les charges MK7 créent une
  fois un emplacement de plus (≈ 19 Mo à ×10 pour leur cible RGB565 240×400), et 2 à 3 attentes de fence de plus sur
  38 images à ×10 (lavapipe, GPU bien plus lent que le CPU).
- `mk7c-x10` et `mk7e-x10` : des dessins à profondeur tardive reçoivent sur lavapipe des requêtes d'occlusion
  croisées (Z > R, impossible), d'où des échantillons ombrés différents ; passes, octets et images identiques.
- Compilation hôte d'`azahar_libretro` ; correctif régénéré, appliqué sans erreur à la base rc5.

**Non mesuré sur iPhone.** Effet attendu en course MK7 : la 2e soumission perd l'écriture et la relecture de la
seconde passe à chaque reprise ; fidélité graphique non validée sur appareil.

**Compilation iOS de la série 16.** Run [47816913358](https://github.com/TarbleFR/RewindBox/actions/runs/47816913358)
(commit `49eb2403`, job `source-cores`, 11 min 31 s), réussi ; artefact
`LibretroCores-49eb2403c91d077294fa00bce9ca046816fec8bf` (id `16059136769`, `56 624 121` octets,
`sha256:6dbe1fb1ae0eb16c9c6f82ba8932a4d31e6d514b816b958232f88fdc3e4746aa`, expire le 21 décembre), téléchargé et
vérifié : `azahar_libretro` `c382ccddca3bd76a0634b69530f0c4fd56e6da71fc666c02e8c2802b64948932` (`17 334 680` octets,
Mach-O arm64, iOS 14.0, interface JIT 1, export `_rewindbox_libretro_jit_install`, aucun import interdit,
`sourcePatch` `1d529367…`). Comparée membre par membre à `16043668915` (247 fichiers) : seuls `azahar_libretro`,
`identity.json` et `Libretro-Licenses/LIBRETRO_CORES.txt` diffèrent, les 244 autres fichiers sont identiques octet
pour octet. Épinglée dans `COLLECTIONS` (`.github/diagnostics/libretro_source_collections.py`). Aucune IPA.

### Série 16, lot 2 : produits des étages TEV sans appel `optnone` sous Metal (7 décembre 2026)

**Cause (code).** Un lot antérieur de ce correctif retirait le `clamp` d'Azahar après les combineurs TEV dont les
entrées sont dans [0, 1] et décorait à la place le résultat de `Modulate`, `AddThenMultiply` et `Lerp` en
`NoContraction`, pour qu'il ne soit pas fusionné dans une addition suivante. SPIRV-Cross, à la révision de
MoltenVK 1.2.8 (`de0e72a0`), traduit chaque multiplication ainsi décorée en appel à `spvFMul`, une fonction marquée
`[[clang::optnone]]` (ni intégrée ni optimisée par le compilateur Metal) qui calcule `fma(l, r, 0)`. MoltenVK 1.2.8
compile en « fast math » (`MVK_CONFIG_FAST_MATH_ENABLED`, `ALWAYS` par défaut, non modifié par RewindBox) et ne règle
pas `invariant_float_math` : ces décorations étaient la seule source de tels appels. Code Metal produit par ce
SPIRV-Cross (MSL 3.0, iOS) depuis les SPIR-V du banc : 11 des 18 shaders de fragment distincts de huit charges
(`mk7c`, `rbstress`, exemples citro3d) appelaient `spvFMul`, sur le résultat couleur ou alpha final ; un étage
`Modulate` (texture × couleur) suffit. Des projets tiers sous MoltenVK rapportent un temps GPU élevé pour ce motif ;
non mesuré ici.

**Changement (`spv_fs_shader_gen.cpp`).** Pour `Modulate` et `AddThenMultiply`, qui finissent par un produit, le
`clamp` à [0, 1] d'Azahar est rétabli à la place de la décoration : la valeur est inchangée (produit de valeurs de
[0, 1]), le `clamp` empêche lui aussi la fusion du produit dans une addition suivante, et un `clamp` à [0, 1] est sur
GPU Apple un modificateur de saturation de l'instruction qui le précède. `Lerp` (`FMix`, sans fonction d'aide dans
SPIRV-Cross) garde sa décoration.

**Preuves (banc lavapipe, `rbharness`, contre le lot 1).**
- Les 30 exécutions du jeu de la série 16 (`mk7c`, `mk7d`, `mk7e`, `mk7f`, `rbstress`, `hazards`, `cover` et
  `cover_vs` sous `RBH_POISON=1`, 19 exemples citro3d ; ×1, ×8, ×10) : **images et audio identiques**
  (`ALL_FIDELITY_OK`).
- Mêmes huit charges recompilées par SPIRV-Cross `de0e72a0` : aucun appel `spvFMul` (11 → 0 shaders).
- Instructions de fragment exécutées sur lavapipe : +2 % (`mk7c-x10` 0,719 → 0,734 G), un `clamp` coûtant deux
  instructions sur processeur ; ce compte ne représente pas le GPU Apple.
- Compilation hôte d'`azahar_libretro` ; correctif régénéré, appliqué à la base rc5 : arbre identique.

**Non mesuré sur iPhone.** Effet attendu : shaders de fragment plus courts sur toutes les scènes, menus compris ;
fidélité graphique non validée sur appareil.

**Compilation iOS du lot 2.** Run [47820026579](https://github.com/TarbleFR/RewindBox/actions/runs/47820026579)
(commit `bec07939`, job `source-cores`, 13 min 36 s), réussi ; artefact
`LibretroCores-bec079394bb5c94afc662061d5d07831505990c5` (id `16060366894`, `56 623 908` octets,
`sha256:8c1dbcb0d355ea830297f0c699295a4cba10bbf1cc2ef969437354590b62fbe1`, expire le 21 décembre), téléchargé et
vérifié : `azahar_libretro` `d2487840c64369efa0a7a93e93bbf6347e8ee55d5b482eb7b9fe025b21656e0b` (`17 334 680` octets,
Mach-O arm64, iOS 14.0, SDK 26.2, interface JIT 1, export `_rewindbox_libretro_jit_install`, exports et imports
identiques à ceux du lot 1, `sourcePatch` `c26cb543…`). Comparée membre par membre à `16059136769` (247 fichiers) :
seuls `azahar_libretro`, `identity.json` et `Libretro-Licenses/LIBRETRO_CORES.txt` diffèrent, les 244 autres fichiers
sont identiques octet pour octet. Épinglée dans `COLLECTIONS`. Aucune IPA.

### Série 16, lot 3 : pipelines compilés sous MoltenVK sans verrou commun ni compilation sur le fil d'émulation (7 décembre 2026)

**Cause (journal et code).** Journal iPhone de la 14b (IPA 896, segment 2) : les à-coups de course coïncident
avec des compilations de pipelines (2 pipelines : 122,8 ms de compilation, 122,5 ms d'attente, image maximale
132,7 ms ; 4 pipelines : 189,8 ms et 183,5 ms), et l'entrée dans les menus en compile 52 en 965 ms, dont 343 ms
d'attente. Code de MoltenVK 1.2.8 :
- `MVKPipelineCache::getShaderLibrary` garde un seul verrou (`_shaderCacheLock`) pendant toute la conversion
  SPIR-V → MSL et la compilation de la bibliothèque Metal, et `vkGetPipelineCacheData` (sauvegarde périodique du
  cache du pilote par `TickFrame`) prend le même verrou : les trois ouvriers de pipelines d'Azahar compilaient une
  bibliothèque à la fois et attendaient les sauvegardes. Ce cache ne conserve que le source MSL, aucun binaire
  Metal.
- Avec `VK_EXT_pipeline_creation_cache_control`, `GraphicsPipeline::TryBuild` tente d'abord `Build(true)`
  (`FAIL_ON_PIPELINE_COMPILE_REQUIRED`) sur le fil d'émulation. MoltenVK ne consulte ce drapeau que si une
  bibliothèque manque : quand elles sont en cache, il compile l'état de pipeline Metal sur place, sur le fil
  d'émulation ; quand l'une manque, il attend d'abord le verrou tenu par un ouvrier en pleine compilation.

**Changement.**
- `vk_pipeline_cache.{h,cpp}` : sous MoltenVK (`use_driver_pipeline_cache` faux), aucun `VkPipelineCache` n'est
  créé, chargé ni sauvegardé ; les pipelines sont créés sans cache du pilote. MoltenVK garde alors les
  bibliothèques dans chaque module de shader, sous un verrou propre au module ; les modules restent vivants dans
  les caches d'Azahar. Le cache disque d'Azahar (shaders et pipelines transférables) reste actif.
- `vk_instance.cpp` : `VK_EXT_pipeline_creation_cache_control` n'est plus activée sous MoltenVK ; chaque pipeline
  manquant va directement aux ouvriers.
- Autres pilotes inchangés.

**Preuves (banc lavapipe, `rbharness`).**
- Cœur de test forçant la branche MoltenVK : les 30 exécutions du jeu de la série 16, images et audio identiques
  au lot 2 (`ALL_FIDELITY_OK`).
- Même cœur, cache disque activé, session froide puis session chaude reprenant le même dossier (`rbstress_mk7c`,
  `rbstress`) : 64 entrées relues et 27 pipelines reconstruits au démarrage sans `VkPipelineCache` ; images
  identiques entre froid et chaud, et à celles du lot 2 dans les mêmes conditions.
- Cœur final (branche normale sur lavapipe) : `mk7c-x1`, `rbstress-x1`, `mk7f-x10` identiques au lot 2.
  Compilation hôte d'`azahar_libretro` ; correctif régénéré, appliqué à la base rc5 : arbre identique.

**Non mesuré sur iPhone.** Effets attendus : pipelines manquants compilés en parallèle sur les trois ouvriers,
plus de sauvegarde bloquante ni de compilation d'état sur le fil d'émulation. La durée de compilation d'une
bibliothèque Metal ne change pas. Coût : au lancement d'un jeu, la conversion SPIR-V → MSL des pipelines du cache
disque est refaite (le source MSL n'est plus conservé) ; la compilation Metal depuis ce source l'était déjà à
chaque session. `vk_pipeline_cache.{h,cpp}`, comme `spv_fs_shader_gen.cpp` au lot 2, font partie des fichiers
dont l'empreinte versionne le cache disque de shaders (`CMakeModules/GenerateSCMRev.cmake`) : la première session
après la mise à jour du cœur recompile les shaders du jeu ; mesurer à partir de la deuxième. Fidélité graphique
non validée sur appareil.

**Compilation iOS du lot 3.** Run [47824402378](https://github.com/TarbleFR/RewindBox/actions/runs/47824402378)
(commit `3f2b7dc5`, job `source-cores`, 15 min 20 s), réussi ; artefact
`LibretroCores-3f2b7dc592a7b4aee0dba2e8ff40e9a2b16eaf01` (id `16061193924`, `56 624 122` octets,
`sha256:a384b545ed938575f3513618fd106ffcf167fba0473601767649b0c6226013df`, expire le 21 décembre), téléchargé et
vérifié : `azahar_libretro` `77001a306a154102c8dd09fcaae93582875642bf7b3793e294f49beb2622023e` (`17 334 680` octets,
Mach-O arm64, iOS 14.0, SDK 26.2, interface JIT 1, export `_rewindbox_libretro_jit_install`, exports et imports
identiques à ceux du lot 2, message MoltenVK du lot présent, `sourcePatch` `2f6b5383…`). Comparée membre par membre
à `16060366894` (247 fichiers) : seuls `azahar_libretro`, `identity.json` et `Libretro-Licenses/LIBRETRO_CORES.txt`
diffèrent, les 244 autres fichiers sont identiques octet pour octet. Épinglée dans `COLLECTIONS`. Aucune IPA.

### Série 16, lot 4 : carte de profondeur PICA appliquée par le vertex shader, sans écriture de profondeur dans le fragment shader (7 décembre 2026)

**Cause (journal et code).** Journal iPhone de la 14b (IPA 896, segment 2) : en course (25 fenêtres sur 66), une
médiane de 12,5 dessins par image, jusqu'à 22,2, écrivent la profondeur dans le fragment shader (`fsdepth`, sur
294 dessins). Azahar y applique la carte de profondeur PICA (`z/w × échelle + décalage`) et écrit `FragDepth`
dès que cette carte n'est pas l'identité, avec le Z-buffer (`FramebufferConfig::ReplacesDepth`,
`custom_depth_map` : décalques et traces décalés en profondeur) comme avec le W-buffer. Sur un GPU à tuiles Apple,
un fragment shader qui écrit la profondeur prive le dessin du test de profondeur précoce et de l'élimination des
surfaces cachées (HSR) : chaque échantillon couvert est ombré. Le journal ne sépare pas les deux cas.

**Changement.**
- Z-buffer avec une carte autre que l'identité, hors rendu d'ombre : le vertex shader applique la carte
  (`gl_Position.z = z × échelle + décalage × w`, uniformes `VSUniformData::depth_scale/depth_offset/depth_map`), la
  profondeur rastérisée est exactement celle du PICA ; le fragment shader n'écrit plus `FragDepth` et le brouillard
  lit `gl_FragCoord.z` (générateurs SPIR-V et GLSL).
- Le pipeline de ces dessins active `depthClampEnable` : la profondeur est bornée à [0, 1] comme sur le PICA au lieu
  d'être découpée ; une troisième distance de découpe (`z + w ≥ 0`) rétablit le plan PICA que la borne désactive,
  l'autre (`z ≤ 0`) existait déjà. Bit `depth_clamp` dans `RasterizationState` et dans `OptimizedHash` (l'état n'est
  pas dynamique).
- `libretro_vk.cpp` : le périphérique que le cœur crée pour le frontend (négociation, utilisée par le frontend iOS et
  par le banc) active `depthClamp` quand il est pris en charge. Premier passage au banc sans cette ligne : chemin
  inactif, compteurs inchangés.
- Capacité `Instance::IsVertexDepthMapSupported` (`depthClamp`, `shaderClipDistance`, trois distances de découpe ;
  désactivée avec `ENABLE_FREECAM`). Sans elle, rien ne change. W-buffer et rendu d'ombre inchangés : la profondeur
  du W-buffer (`z × échelle + w × décalage`) n'est pas linéaire à l'écran et ne peut pas venir exactement du
  rastériseur.

**Preuves (banc lavapipe, `rbharness`).**
- Les 30 exécutions du jeu de la série 16 : images et audio identiques au lot 3 (`ALL_FIDELITY_OK`, 30 sur 30). Les
  huit exécutions des cinq charges de stress qui en ont (`rbstress`, `mk7c`, `mk7d`, `mk7e`, `mk7f`) passent de 12
  à 4 dessins remplaçant la profondeur par image (les 4 restants sont en W-buffer) ; autres compteurs identiques,
  hormis une création d'image décalée sur `immediate` et `simple_tri` (bruit déjà présent entre deux cœurs où le
  chemin était inactif).
- Dans ces charges, les décalques sont décalés vers l'arrière et entièrement cachés. Nouvelle charge
  `rbstress_decal` (`tools/azahar_bench`, ajoutée à `suite.sh`) : décalques décalés vers la caméra et embrumés,
  décalque semi-transparent aussi grand que le sol (traverse le plan proche), décalque traversant le plan lointain,
  échelle autre que −1, profondeurs au-delà de 1 et en deçà de 0 (bornées). Ancien chemin (fragment shader) contre
  nouveau (vertex shader) : 89 images à 1× et 35 à 10× identiques ; 17 → 4 dessins remplaçant la profondeur ;
  instructions SPIR-V exécutées par les fragment shaders (modèle du banc) −6,2 % à 1×, −4,7 % à 10×.
- Cache disque de shaders activé, session froide puis chaude (`rbstress_mk7c`, `rbstress_decal`) : images
  identiques entre elles et aux sessions sans cache.
- Compilation hôte d'`azahar_libretro` ; correctif régénéré, appliqué à la base rc5 : arbre identique.

**Non mesuré sur iPhone.** Effets attendus : les dessins à carte de profondeur décalée gardent le test précoce et le
HSR de l'A18 Pro (MoltenVK traduit `depthClampEnable` par `MTLDepthClipModeClamp`) et leur fragment shader ne calcule
plus la profondeur. Gain non mesuré ; la part de ces dessins dans les 12,5 par image du journal n'est pas connue.
Coût : une distance de découpe de plus et un test par sommet pour tous les dessins, deux multiplications-additions
pour ceux à carte décalée ; des pipelines distincts pour ces dessins. `glsl_shader_gen.cpp`,
`spv_fs_shader_gen.cpp`, `glsl_fs_shader_gen.cpp`, `pica_fs_config.{h,cpp}`, `shader_uniforms.h`, `profile.h` et
`vk_pipeline_cache.cpp` versionnent le cache disque de shaders : la première session après la mise à jour du cœur
recompile les shaders du jeu ; mesurer à partir de la deuxième. Fidélité graphique non validée sur appareil.

**Compilation iOS du lot 4.** Run [47835761785](https://github.com/TarbleFR/RewindBox/actions/runs/47835761785)
(commit `955dee1c`, job `source-cores`, 15 min 32 s), réussi ; artefact
`LibretroCores-955dee1cf2ea3952ad713fcda3cb05aa74fc51c8` (id `16068573440`, `56 624 732` octets,
`sha256:b9b1b9913900ce4a123ad2cc8e6a5cf589e507b02584b7f50fb384f1774bed83`, expire le 21 décembre), téléchargé et
vérifié : `azahar_libretro` `8211469f31501f559b549502d65b93a69fd843d32baf680b3c86df26028faae7` (`17 334 680` octets,
Mach-O arm64, iOS 14.0, SDK 26.2, interface JIT 1, export `_rewindbox_libretro_jit_install`, exports et imports
identiques à ceux du lot 3, sources GLSL du lot présentes, `sourcePatch` `d17fa34a…`). Le commit contient aussi le
lot 2 de Beetle PSX HW d'une autre session : comparée membre par membre à sa collection `16068685129` (247 fichiers),
seuls `azahar_libretro`, `identity.json` et `Libretro-Licenses/LIBRETRO_CORES.txt` diffèrent, les 244 autres
fichiers sont identiques octet pour octet. Épinglée dans `COLLECTIONS`. Aucune IPA.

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

Optimisations ciblées Vulkan / fragment / TBDR du 6 décembre 2026 (commit source `969c5fcef`, correctif
`patchSHA256` `74da7a9bbe413e6bf8156488ca1a1918f330707e6a2c328558ad96faa2eac30a`, en-tête ABI inchangé
`84c59f24…`) :
- shaders fragment SPIR-V (`spv_fs_shader_gen.{h,cpp}`) : correction de l'assignation de `final_rgb_stage` /
  `final_alpha_stage` (suppression du `Byteround` final redondant vers ROP UNORM hors test alpha, brouillard,
  `logic_op`, `Dot3_RGBA` et tampon combiner) et ajout ciblé de `RelaxedPrecision` (FP16) sur les opérations
  couleur/TEV/éclairage-couleur/brouillard et la sortie couleur (profondeur, scissor, UV/dérivées, `SampleShadow`,
  `ProcTex`, géométrie d'éclairage, LUTs, `primary_color_id` et test alpha `Equal`/`NotEqual` maintenus en FP32) ;
- mélange no-op → HSR TBDR (`vk_rasterizer.{h,cpp}`) : canonisation dans `SyncDrawState` des mélanges sans effet
  (`Add`/`Subtract` `(One, Zero)` ou `(SrcAlpha, OneMinusSrcAlpha)` avec alpha statique 1.0 prouvé par `TevFlatColor`)
  en `blend_enable = 0`, `logic_op = Copy` ;
- effacement par dessin `PassCover` (`rasterizer_interface.h`, `pica_core.cpp`, `vk_rasterizer.cpp`) : séparation
  `uniform_rgb` / `uniform_alpha` + `writes_stencil` et extension de `TevFlatColor` aux textures opaques (hors
  textures personnalisées, bordure opaque) et à l'alpha d'éclairage non modifié ;
- copie différée D24S8 (`vk_texture_runtime.{h,cpp}`, `vk_rasterizer.cpp`) : test de chevauchement avec le scissor
  du dessin (`IsDeferredDepthCopySourceOverlapping`) avant synchronisation ;
- déduplication PSO et `FSConfig` (`vk_graphics_pipeline.cpp`, `pica_fs_config.cpp`) : `shader_ids[2]` ignoré dans
  `OptimizedHash` quand le geometry shader est inutilisé, et canonisation arrière des étages TEV/éclairage morts dans
  `FSConfig` (format `PL_CACHE` et `StructHash` inchangés).
Vérifié statiquement : `git apply --check` / `git apply` propres sur l'archive `2127.0-rc5` vierge, empreintes
`rewindbox-jit.patch` et `RewindBoxLibretroJit.h` contrôlées.
Compilation iOS (`source-cores`) : run
[47694491350](https://github.com/TarbleFR/RewindBox/actions/runs/47694491350) (commit déclencheur `c5b8f0323`,
Xcode 26.3, `15m17s`, job `source-cores`, job `cores` et workflow IPA ignorés), réussi sans aucun avertissement
de compilation dans `azahar-build.log` ; artefact
`LibretroCores-c5b8f0323b859e4f6570b685a6c7486240072a91` (id `16007690003`, `56 613 467` octets,
`sha256:71dc4e0c4c0c6d5583dee96ea0f1155d97cb64171cd8fddd046a3247ea028b34`, expire le `2026-12-20T20:11:33Z`),
épinglé dans `COLLECTIONS` (`.github/diagnostics/libretro_source_collections.py`). `azahar_libretro` :
`edb3c15b33f36e2266bcedd38e5cf27f20a118c01a3ca982b7a0c01e5c3e7d4c`, `17 301 768` octets (`+16 392` o vs `15989236533`),
Mach-O `arm64` (`filetype=6`), iOS `14.0.0`, interface JIT 1 (`jitArenaBytes=134217728`), export
`_rewindbox_libretro_jit_install` et 5/5 chaînes attendues présentes, aucun import interdit, `sourcePatchSha256`
`74da7a9b…`. Comparée membre par membre à `15989236533` (`247` fichiers) : seuls `azahar_libretro`, `identity.json`
et `Libretro-Licenses/LIBRETRO_CORES.txt` (ligne SHA-256 d'Azahar) diffèrent ; `desmume_libretro`,
`mednafen_psx_hw_libretro`, `mednafen_psx_libretro` et les 241 autres fichiers (`244` au total) sont identiques
octet pour octet.
Non vérifié : FPS natifs, frametime, rendu et thermique sur iPhone 16 Pro (aucune IPA livrée).

Optimisations production lot 1 du 7 décembre 2026 (sur base Série 16 lot 4 `d17fa34a…`, correctif
`patchSHA256` `6bd32bedde2c8f984fb83721a9308f7adfb25dc1037cd4a5069c31b9488dedf3`, en-tête ABI inchangé
`84c59f24…`) :
- vrai FP16 natif dans les shaders fragment SPIR-V (`libretro_vk.cpp`, `vk_instance.{h,cpp}`, `profile.h`,
  `vk_pipeline_cache.cpp`, `spv_fs_shader_gen.{h,cpp}`) : interrogation/activation de
  `VK_KHR_shader_float16_int8` (`shaderFloat16`, supporté par MoltenVK 1.2.8 où `RelaxedPrecision` est
  ignoré), émission d'`OpCapability Float16` / `OpTypeFloat 16` (`half`/`half3`/`half4` Metal) pour toute
  l'arithmétique couleur/TEV/`Byteround`/éclairage-couleur/mélange brouillard (interfaces VS↔FS, UBOs,
  profondeur, scissor, UV/LOD, `SampleShadow`, `ProcTex`, géométrie/LUTs d'éclairage et test alpha
  `Equal`/`NotEqual` maintenus en FP32 strict ; `FloatToHalfBits` vérifié 0/256 écart sur `Byteround`,
  0/65536 écart > 1 LSB sur les produits) ; alignement de la liste noire MoltenVK de
  `VK_EXT_pipeline_creation_cache_control` dans `libretro_vk.cpp` ;
- déduplication des `VkShaderModule` fragment (`pica_fs_config.cpp`, `vk_shader_disk_cache.cpp`,
  `spv_fs_shader_gen.cpp`, `glsl_fs_shader_gen.cpp`) : repli de `requested_wrap` hors `ClampToBorder`,
  mise à zéro de `requested_wrap` sous `has_custom_border_color`, normalisation de `custom_depth_map`
  sous `vk_depth_map_in_vs` (avec simplification `!replaces_depth` dans `WriteDepth`, économisant aussi
  2 lectures UBO + FMA sur le brouillard), normalisation de `requested_logic_op` sous `has_logic_op`,
  de `texture0_type`/`shadow_texture_orthographic` hors usage `Texture0`, et de `lighting.config` sans LUT
  dépendante ;
- canonisation complète de `BlendingState` et `color_write_mask` (`vk_rasterizer.cpp`) : masquage alpha sur
  `is_native_rgb565`, repli des canaux de mélange sans effet (`Add`/`ReverseSubtract` `(Zero, One)`),
  extinction du mélange sur masque nul, et canonisation des facteurs morts RGB/alpha ;
- déduplication `VertexLayout` / `PicaVSConfig` (`vk_rasterizer.{h,cpp}`) : filtrage des attributs de tableau
  et chargeurs entiers non lus par le vertex shader (`vs_input_mask`), évitant `FlushRegion`/`memcpy` inutiles
  et fusionnant les VS SPIR-V et PSO entre maillages.
Vérifié statiquement : `git apply --check` / `git apply` propres sur l'archive `2127.0-rc5` vierge, 0 octet CR,
empreintes `rewindbox-jit.patch` et `RewindBoxLibretroJit.h` contrôlées. Compilation iOS (`source-cores`) :
run [47926272727](https://github.com/TarbleFR/RewindBox/actions/runs/47926272727) (commit `646b55724`, `16m56s`,
0 avertissement compilateur dans `src/`, job `cores` et workflow IPA ignorés), artefact
`LibretroCores-646b557248a47a7d6fe21077633809fc81db332d` (id `16106859493`, `56 665 675` o,
`sha256:76585367f77085c4f84d3dbadea45e9fe7603c19d29d297907070dbc97a8822c`, expire le `2026-12-21T22:01:10Z`),
vérifié et épinglé dans `.github/diagnostics/libretro_source_collections.py` : `azahar_libretro`
(`f53c464224cbf111…`, `17 351 072` o, Mach-O `arm64`, iOS `14.0.0`, interface JIT 1, export
`_rewindbox_libretro_jit_install`, 0 import interdit, `sourcePatchSha256` `6bd32bed…`), 244 autres fichiers
identiques octet pour octet à `16072596307`. Non livré en IPA, non mesuré sur iPhone.

Optimisations production lot 2 du 7 décembre 2026 (sur base lot 1 `6bd32bed…`, correctif
`patchSHA256` `2e92c98e7b759415567f54dd89559e650e6a07a67a2d75ddca316dc13fa975fe`, en-tête ABI inchangé
`84c59f24…`) :
- validation complète des remplissages de niveau 0 (`rasterizer_cache.h::ValidateSurface`) : quand un `Fill` couvre
  tout le niveau de base d'une surface invalide (ex. effacement `256×416` suivi d'une validation viewport `240×400`),
  valide l'intervalle complet d'un coup pour restaurer le chemin `DeferClear` + `stencil_virtual` au lieu de
  `ClearTextureWithRenderpass` (`partial`) ;
- prévention de la scission `C-` → `CZ` en début de passe (`vk_rasterizer.{h,cpp}`) : historique glissant de 8 paires
  de cibles `CZ` (`cz_target_history`) attachant proactivement la profondeur sur le premier dessin couleur seule d'une
  cible `CZ` connue (hors `shadow_rendering`, hors `depth_addr == color_addr` et hors profondeur échantillonnée comme
  texture), fusionnant les deux effacements différés et évitant un store/reload couleur complet par trame ;
- test de couverture plein écran convexe général (`pica_core.cpp`, `vk_rasterizer.cpp`) : remplace le test rectangle
  exact aligné aux axes (source des `cover_reject stage=cpu reason=6 flags=0x4`) par un test quadrilatère convexe
  à diagonale clip exacte + alignement `SanitizeVertex` ;
- optimisations ALU/interface des shaders fragment & vertex (`spv_fs_shader_gen.{h,cpp}`, `rasterizer_accelerated.{h,cpp}`,
  `glsl_fs_shader_gen.cpp`, `glsl_shader_gen.cpp`) : rotation par quaternion non normalisé via `s = 2 / dot(q, q)`
  (0 `rsqrt`, 0 `OpCross` sur normale unit-Z / tangente unit-X), pré-normalisation CPU des lumières directionnelles
  sans atténuation de distance + partage `dot(v,v)`/`rsqrt` sous atténuation de distance, mise en cache par lumière
  de `normal_dot_view` / `hv_dot_hv` / produits scalaires / coordonnées LUT `(index, delta)` (12 entrées),
  `clamp_highlights` par `OpSelect` `bvec3`, suppression du `Byteround` post-brouillard sous `LogicOp::Copy`,
  déclaration paresseuse des entrées/descripteurs/capacités SPIR-V (`FinalizeEntryPoint`), et omission de
  `normquat`/`view` dans les VS et FS GLSL sans éclairage (`-28 o/sommet` en mémoire de tuiles TBDR) ;
- réduction CPU/UBO/échantillonneurs/PSO (`rasterizer_accelerated.cpp`, `vk_rasterizer.cpp`, `rasterizer_cache.h`,
  `vk_graphics_pipeline.{h,cpp}`, `vk_shader_disk_cache.cpp`) : comparaison avant marquage `dirty` sur tous les blocs
  d'uniformes, saut des écritures `TexLodScale` et `std::exp2` sur unités désactivées ou `lod_free`, canonisation
  complète de `SamplerParams` (`lod_bias`, `*2`/`*3`, `border_color`, `mip_filter`), et hachage PSO par `spirv_id`
  VS dédupliqué et formats d'attachements Vulkan natifs (`PL_CACHE` transférable préservé).
Vérifié statiquement : `git apply --check` / `git apply` propres sur l'archive `2127.0-rc5` vierge, 0 octet CR,
empreintes `rewindbox-jit.patch` et `RewindBoxLibretroJit.h` contrôlées. Compilé pour iOS sur `Claude` (commit
`3019e1ab7`, run `47933891720`, `14m47s`, 0 avertissement compilateur dans `src/`) et épinglé : collection
`16112746630` (`LibretroCores-3019e1ab7d7d09258e6d98242afb5a3134884fcb`, `56 673 353` o, SHA-256
`0cbe341c133e26b7fe7f675cc2d4c6051ab3a78279ed88d602863a33f6b71cb7`), `azahar_libretro` `73bb7e3e…` (`17 351 096` o,
Mach-O `arm64`, iOS `14.0.0`, interface JIT 1, export `_rewindbox_libretro_jit_install`, 5/5 chaînes attendues,
0 import interdit, `sourcePatchSha256` `2e92c98e…`), 244 autres fichiers (dont `mednafen_psx_hw_libretro`,
`mednafen_psx_libretro` et `desmume_libretro`) identiques octet pour octet à `16109812632`. Non livré en IPA, non
mesuré sur iPhone.

**Lot 3 (saut de la commande œil droit Pattern 1 `SkipDrawsOnly`, `early_alpha_test` avec `PreviousBuffer.rgb`, `absolute_offset_page_table` Dynarmic/FastInterp ARM64 et compaction UBO/draw Vulkan, 7 décembre 2026) :**
- déblocage du saut de la liste de commandes œil droit Pattern 1 (`pica_core.{h,cpp}`, `right_eye_disabler.{h,cpp}`,
  `gpu.cpp`) : ajout du mode `Pica::CmdListExecMode::SkipDrawsOnly` rejouant fidèlement tous les registres PICA,
  envois de shaders/swizzles, uniformes, LUT, attributs par défaut, sauts de sous-listes et interruptions P3D
  (y compris non-autostop) tout en sautant 100 % des dessins (`DrawArrays`/`DrawImmediate`) ; suppression de l'arrêt
  prématuré de `GuessCmdRenderProperties` sur envoi de shader/swizzle ou IRQ non-autostop, hausse de
  `MAX_SUBLIST_JUMPS` à `4096` et de `max_iterations` à `0x4000`, prise en charge des viewports inversés
  (`|vp_height| ∈ [192, 256]`) et saut O(1) des charges répétées dans le scan, plus mise à jour inconditionnelle de
  `left_transfer_src` sur transfert gauche (corrige le faux `p2_disarm` sur trames sans dessin) ;
- shaders fragment SPIR-V (`spv_fs_shader_gen.{h,cpp}`) : suivi exact par canal de la vivacité des écritures dans
  le tampon combiner (`stage_writes_live_buf_{rgb,alpha}`, `init_buf_{rgb,alpha}_live`), déblocage d'`early_alpha_test`
  sur matériaux lisant `PreviousBuffer.rgb` tant qu'aucun étage n'écrit d'alpha vivant dans le tampon
  (`!any_writes_live_buf_alpha`), omission du chargement initial UBO[26] lorsqu'il est mort, et élagage des shuffles
  et écritures de canaux morts du tampon combiner ;
- table de pages à décalage absolu Apple LP64 (`core/memory.{h,cpp}`, `arm_dynarmic.cpp`,
  `externals/dynarmic/src/dynarmic/backend/arm64/emit_arm64_memory.cpp`, `core/arm/fastinterp/{fastinterp.cpp,handlers/*.inc}`) :
  stockage des pointeurs décalés `ptr - (idx << 12)` dans `PageTable::pointers.raw` (invariant `__PAGEZERO` 4 Gio
  sous `__APPLE__ && __LP64__`), activation de `config.absolute_offset_page_table` et passage d'`extend32` (`UXTW`)
  dans `InlinePageTableEmit{Read,Write}Memory` (supprime un `AND #0xFFF` sur chaque chargement/stockage ARM32 JIT,
  et le masquage de page dans `MemorySystem` et `FastInterp`, sans RAM supplémentaire) ;
- compaction CPU/UBO/draw Vulkan (`vk_rasterizer.cpp`) : mise à jour de `fs_data.scissor_{x1,x2,y1,y2}` et
  `fs_data_dirty` limitée au mode `ScissorMode::Exclude`, et capture compacte (4 liaisons / 60 o au lieu de 208 o +
  `std::transform` sur 16 entrées) dans `AccelerateDrawBatchInternal`.
Vérifié statiquement : `git apply --check` / `git apply` propres sur l'archive `2127.0-rc5` vierge, 0 octet CR,
empreintes `rewindbox-jit.patch` (`patchSHA256` `4543f68ed8b68386921c91a5c8df1d18624e34c8bace00328f98a0befd02d935`)
et `RewindBoxLibretroJit.h` (`84c59f24…`) contrôlées. Compilé pour iOS sur `Claude` (commit `84bd81997`,
run [47944900278](https://github.com/TarbleFR/RewindBox/actions/runs/47944900278), `15m40s`, 0 avertissement
compilateur dans `src/` et `emit_arm64_memory.cpp`, workflow IPA `47944899714` ignoré) et épinglé dans
`COLLECTIONS` : collection **`16116089051`** (`LibretroCores-84bd81997e88e733047be069272355379193793b`,
`56 681 873` o, SHA-256 `a3ea69223966d83e2181419b9a12d78f17b268df65b94b05f59d9926a1e69816`), `azahar_libretro`
`d7a278811871123674442c112ba54c4b71a620cdd7a23d386e154f84ee078882` (`17 351 104` o, Mach-O `arm64`, iOS `14.0.0`,
interface JIT 1, `jitArenaBytes=134217728`, export `_rewindbox_libretro_jit_install`, 5/5 chaînes attendues,
0 import interdit, `sourcePatchSha256` `4543f68e…`, validé par `libretro_source_collections.verify()`), 244 autres
fichiers (dont `mednafen_psx_hw_libretro` `7def4e3c…` lot 6, `mednafen_psx_libretro` `12eaab99…` et
`desmume_libretro` `d466d7e5…`) identiques octet pour octet à `16113407357`. Embarqué dans l'IPA privée 898 et mesuré sur iPhone 16 Pro
(Live Debug `1ec0d049`, segment 3, Mario Kart 7 à ×10) : course stable à `59,9–60,0` FPS sur 14 fenêtres propres
(`gpu_ms` `8,24–15,29 ms`, `gpu_split_ms` `6,6–7,8 / 6,3–7,0 / 1,0–1,3 ms`, `direct=600/600`) ; chutes résiduelles
limitées aux gels de première compilation PSO (`pipeline_wait_ms` `22–202 ms`, `max` `38–118 ms`, 14 des 15 pics
`over33` hors soleil) et aux relectures D24S8 `8×8` du soleil (`55,0–57,2` FPS, `p99` `36–43 ms`,
`d24s8_prestaged_same split=0`) ; menu MK7 à `55,4–55,8` FPS (`gpu_ms` `17,92–18,06 ms`, `gpu_split_ms`
`5,48 / 11,93 / 0,63 ms`, contre `49,9` FPS sur IPA 897).

Lot direct 4 (8 décembre 2026) — optimisations de production ciblées sur le segment 3 (iPhone 16 Pro, MK7 ×10) :
- apprentissage `needs_early_flush` des relectures D24S8 (`vk_texture_runtime.cpp`) : appel inconditionnel à
  `LearnD24S8Readback(addr, true)` dans la branche `d24s8_prestaged_same` (sans condition `split_pass`, car le
  soleil MK7 touche `split=0` après fermeture de passe) et transmission de `split_pass` sur le premier téléchargement
  froid ;
- copie rognée sur `DetachAndCopyForPartialWrite` (`vk_texture_runtime.{h,cpp}`, `vk_rasterizer.cpp`) : lors d'une
  écriture partielle sur une cible épinglée par `DeferredBlit` sans effacement complet (`fills=0`, `cover_color=0`),
  copie limitée à la zone prédite `(pred_w × pred_h)` (ex. `2400×4000` au lieu de `2560×4160`) avec conservation de
  la bande extérieure dans `StaleTail` ;
- suppression des gels synchrones de première compilation PSO et déduplication (`core_settings.cpp`,
  `vk_rasterizer.{h,cpp}`, `vk_graphics_pipeline.cpp`, `pica_fs_config.cpp`) : exposition de
  `citra_async_shader_compilation` (activée par défaut sous `IOS`, désactivée sur bureau), garde synchrone renforcée
  (`num_vertices <= 6`, `shadow_rendering`, `pass_cover.Any()`, `stencil_plan.writes`, petites cibles hors-écran
  `< 240×240`), suppression du délai d'une trame dans `GraphicsPipeline::TryBuild(false)` lorsque `shader_workers`
  compile encore, ordre canonique par registre VS `0..15` dans `SetupFixedAttribs`, normalisation des foulées
  alignées et de l'état de mélange effectif dans `StaticPipelineInfo::OptimizedHash`, et mise à zéro des champs
  morts (`shadow_enable`, `spot_atten_enable`, `ProcTex` sans mipmap / sans alpha séparé) dans `pica_fs_config.cpp` ;
- déblocage d'`early_alpha_test` sur matériaux multi-texturés (`spv_fs_shader_gen.{h,cpp}`) : précalcul de la LOD
  explicite (`ComputeTex2DLod`) en flux uniforme avant `OpKill` pour les textures 2D tardives sans bordure émulée,
  autorisation des textures tardives `Shadow2D` (`OpImageFetch`) et `ProcTex` sans mipmap (zéro dérivée), et
  correction d'arrondi (`std::nearbyint`) dans `WriteAlphaTestCondition` pour les alphas constants ;
- pipeline de présentation opaque (`renderer_vulkan.{h,cpp}`) : création et liaison de `present_pipelines_opaque`
  (`blendEnable = false`) pour le cas nominal à opacité `1.0`, avec bascule paresseuse sur `present_pipelines`
  uniquement si `bottom_opacity < 1.0` ou `top_opacity < 1.0` ;
- `PassCover::depth_clear` étendu aux cartes de profondeur Z-buffer linéaires (`vk_rasterizer.cpp`).
Vérifié statiquement : `git apply --check` propre sur l'archive `2127.0-rc5` vierge, 0 octet CR, empreintes
`rewindbox-jit.patch` (`patchSHA256` `68675ce6e1bf6376bcebee1b935b10998c22434b95638b18debd5c2a7ee5a393`) et
`RewindBoxLibretroJit.h` (`84c59f24…`) contrôlées. Compilé pour iOS sur `Claude` (commit `ce1a32aff`,
run [47988866732](https://github.com/TarbleFR/RewindBox/actions/runs/47988866732), `15m04s`, 0 erreur et
0 avertissement compilateur dans les 11 fichiers modifiés sous `src/`, sans IPA) et épinglé dans `COLLECTIONS` :
collection **`16137047031`** (`LibretroCores-ce1a32aff9c39322902c9c52e66ce6eae552c93b`, `56 705 176` o, SHA-256
`f6c51e86828af126ee0e41311ab1f918b22e915d71b795d04efc3d9a8af2efc0`), `azahar_libretro`
`ce437230aaa7237c978f43fd108f35896f9104cd5c3be8c86ac8f4070745c692` (`17 351 112` o, Mach-O `arm64`, iOS `14.0.0`,
SDK `26.2.0`, interface JIT 1, `jitArenaBytes=134217728`, export `_rewindbox_libretro_jit_install`, chaînes
`2127.0-rc5`/`6f293a24…`/`citra_use_cpu_jit`/`citra_use_shader_jit`/`citra_use_fastinterp`/`citra_async_shader_compilation`
présentes, 0 import interdit, `sourcePatchSha256` `68675ce6…`, validé par `libretro_source_collections.verify()`),
244 autres fichiers (dont `mednafen_psx_hw_libretro` `6207279f…` Beetle PSX lot 8, `mednafen_psx_libretro`
`f103d2f8…` et `desmume_libretro` `d466d7e5…`) identiques octet pour octet à `16136656722`. Non livré en IPA,
non mesuré sur iPhone.

Lot direct 5 (8 décembre 2026) — optimisations de production complémentaires sur Dynarmic ARM64, shaders SPIR-V fragment, déduplication PSO Vulkan, `DirtyRegs` et audio DSP HLE :
- Dynarmic ARM64 (`externals/dynarmic/src/dynarmic/backend/arm64/{fpsr_manager.{h,cpp},emit_arm64_memory.cpp,a32_address_space.cpp,a64_address_space.cpp,address_space.cpp}`) :
  report du spill/reset `FPSR` (`MRS`/`MSR FPSR`) hors du chemin rapide `InlinePageTableEmit{Read,Write}Memory` vers le seul repli C++ froid (`EmitSpillRaw`/`EmitResetRaw`, respectant `emit_check_memory_abort`), garde `#ifndef NDEBUG` autour d'`Optimization::VerificationPass` en build Release, et recherche `find()` dans `AddressSpace::RelinkForDescriptor` sans insertion de seaux vides ;
- shaders fragment SPIR-V (`spv_fs_shader_gen.cpp`) : remplacement des `OpFMin(..., 1)` / `OpFMax(..., 0)` en `[0, 1]` par `OpFClamp(..., 0, 1)` (`WriteLighting`, `can_vec4`, `AppendColorCombiner`, `AppendAlphaCombiner`, somme interne `AddThenMultiply`) afin que le GPU Apple fusionne le modificateur `.sat` à 0 cycle au lieu d'un `fmin`/`fmax` séparé ; raccourci sans `Byteround` pour `Replace(PrimaryColor)` sur le chemin RGB séparé final ; masque binaire unique `OpBitwiseAnd(index, 255)` dans `compute_lut_coord_signed` ; déblocage d'`early_alpha_test` dès qu'un accès texture tardif (`late_tex_mask != 0` ou ProcTex) peut être sauté par `OpKill` ; et `OpFma(depth, -128, 128)` pour `WriteFog` (`fog_flip`) ;
- pipelines Vulkan, cache disque et registres sales (`vk_graphics_pipeline.cpp`, `vk_shader_disk_cache.cpp`, `dirty_regs.h`) :
  canonisation unifiée `CanonicalizeBlendState` (partagée entre `OptimizedHash` et `Build`) masquant l'alpha mort sur `RGB565`, neutralisant l'état de mélange sur passes profondeur seule (`attachments.color == Invalid`) et sur masques d'écriture nuls ou canaux morts, et rabattant les mélanges sans effet résiduels vers `blendEnable = false` (HSR TBDR) ; déplacement de l'écriture `pl_cache` dans `if (new_pipeline)` (évite `info.Hash()` et la recherche `known_graphic_pipelines` à chaque changement de pipeline déjà connu) ; ajout des registres d'uniformes/LUT ProcTex (`proctex_noise_*`, `proctex_lut_config`, `proctex_lut_data[0..7]`) à `TexUnitsIgnore` dans `DirtyRegs::CheckFragmentShader` ;
- audio DSP HLE (`audio_core/hle/{source.cpp,mixers.cpp}`, `audio_core/interpolate.cpp`) :
  sortie rapide si gains nuls et boucle sans branchement en régime établi (`!ramp_active`) dans `Source::MixInto`, sortie rapide si `gain == 0.0f` dans `Mixers::DownmixAndMixIntoCurrentFrame`, et indexation locale de `{state.xn2, state.xn1}` dans `AudioInterp::StepOverSamples` sans `input.insert(input.begin(), ...)` (conserve `StereoBuffer16` en `std::deque` pour la compatibilité des sauvegardes d'état).
Vérifié statiquement : `git apply --check` propre sur l'archive `2127.0-rc5` vierge, 0 octet CR, empreintes
`rewindbox-jit.patch` (`patchSHA256` `0adbba39a2ac8eedac780711ecd7a0855c8ec088dcea597134178205ade8c487`) et
`RewindBoxLibretroJit.h` (`84c59f24…`) contrôlées. Compilé pour iOS sur `Claude` (commit `9d3bc81cc`,
run [47993333895](https://github.com/TarbleFR/RewindBox/actions/runs/47993333895), `14m51s`, 0 erreur et
0 avertissement compilateur dans les 13 fichiers modifiés, workflows IPA `47993333744` et S2Arm `47993333811`
ignorés) et épinglé dans `COLLECTIONS` : collection **`16138793429`**
(`LibretroCores-9d3bc81cc3e1ec51c4b50d12c3f769e88ec9d327`, `56 704 835` o, SHA-256
`f9f0ccff3e6e2312d77cd01c8c89b160cce874b2524d821614d26c79ab6138ff`), `azahar_libretro`
`115ae023e80d6bb57ef6bf80ba152cc63fa2db8b362d4b352c6508ffede33da6` (`17 367 496` o, Mach-O `arm64`, iOS `14.0.0`,
SDK `26.2.0`, interface JIT 1, `jitArenaBytes=134217728`, export `_rewindbox_libretro_jit_install`, 6/6 chaînes
attendues, 0 import interdit, `sourcePatchSha256` `0adbba39…`, validé par `libretro_source_collections.verify()`),
244 autres fichiers (dont `mednafen_psx_hw_libretro` `09441611…` Beetle PSX lot 9, `mednafen_psx_libretro`
`b7d70bfa…` et `desmume_libretro` `d466d7e5…`) identiques octet pour octet à `16138440604`. Non livré en IPA,
non mesuré sur iPhone.

Lot direct 6 (8 décembre 2026) — optimisations de production ciblées à partir des journaux IPA 899 (segment 4) et de l'audit `video_core` :
- `RightEyeDisabler` multi-listes de commandes Pattern 1 (`src/video_core/right_eye_disabler.{h,cpp}`) :
  prise en charge des yeux droits émis en plusieurs listes PICA consécutives sur la même cible propre avant le `DisplayTransfer` droit (jusqu'à `MAX_PATTERN1_CMDLISTS = 16`, ex. MK7 effacement + scène 3D/2D qui désarmait jusque-là en `p1_disarm flags=6`), préservation de l'état `cmd_trigger_blocked` sur listes sans dessin ou hors-écran disjointes, et réinitialisation de `cmd_trigger_blocked` en cas de désarmement `NotifyReadRange`, en conservant la confirmation 3 trames et toutes les gardes de lecture arrière ;
- fusion directe `StaleTail` dans `DetachAndCopyForPartialWrite` (`vk_texture_runtime.cpp`, `vk_rasterizer.cpp`) :
  lorsqu'un emplacement épinglé possède un `StaleTail` contenu dans la zone copiée (`clean_rect <= (width, height)`, ex. bascule `2400×3200 → 2400×4000`), copie directe de `clean_rect` depuis `old_pin` et des bandes restantes depuis `backup_pin` vers le nouvel emplacement dans une seule passe de transfert, sans matérialiser dans l'emplacement épinglé ni copier la marge externe inutile ;
- élimination complète de la sortie couleur morte (`pica/dirty_regs.h`, `shader/generator/{pica_fs_config.{h,cpp},spv_fs_shader_gen.cpp}`, `vk_pipeline_cache.cpp`, `vk_rasterizer.{h,cpp}`) :
  nouveau champ `FramebufferConfig::color_out_unused` (hors `StructHash`, compatible cache disque) quand aucun canal couleur effectif n'est écrit (masque couleur nul ou mélange indépendant de la source, hors ombre et gaz), extension d'`alpha_out_unused` aux masques alpha nuls, alignement de `QueryBlendEmulation` sur `eff_color_mask`, réduction des passes profondeur/stencil seules (`alpha_test == Always`) en shader fragment SPIR-V trivial (sans TEV, éclairage, brouillard ni textures) et saut des recherches de textures/utilitaires dans `SyncTextureUnits`/`SyncUtilityTextures` via des descripteurs nuls en cache ;
- suppression de `regs.pipeline.num_vertices <= 6` de `wait_built` (`vk_rasterizer.cpp`) :
  élargissement de `is_small_offscreen` à `< 240×320` (protège les cibles hors-écran 64..256), application uniforme à `DrawTriangles`, laissant les quads UI/HUD sur écrans principaux compiler en asynchrone sans gel synchrone ;
- apprentissage immédiat `needs_early_flush = true` (`vk_texture_runtime.cpp`) :
  sur premier téléchargement complet d'une petite surface `D24S8` `populated_by_copy`, évite le second arrêt `scheduler.Finish()` à froid (`d24s8_prestaged_same`).
Vérifié statiquement : `git apply --check` propre sur l'archive `2127.0-rc5` vierge, 0 octet CR, empreintes
`rewindbox-jit.patch` (`patchSHA256` `850043c69b9c0ffcf725ce6049fad5976c30a1682495199cd32c261a2e59ab07`) et
`RewindBoxLibretroJit.h` (`84c59f24…`) contrôlées. Compilé pour iOS sur `Claude` (source Azahar `0b7e52693`,
empaqueté dans le run [48017307054](https://github.com/TarbleFR/RewindBox/actions/runs/48017307054) sur `886ff59ff`,
`15m19s`, 0 erreur et 0 avertissement compilateur dans les 10 fichiers modifiés d'Azahar ; le run précédent
`48016137671` avait déjà compilé le même binaire Azahar `7003e0da…` avant d'échouer sur `mednafen_psx_hw` d'un commit
antérieur) et épinglé dans `COLLECTIONS` : collection **`16148344352`**
(`LibretroCores-886ff59ffacce14ba4e702a25d8335765dbb5642`, `56 740 563` o, SHA-256
`8066c9a4ce6f8a8c922658f5a06c8b06d3dc718d0b0d155745b0156a05bb43f3`), `azahar_libretro`
`7003e0da0c8eaf4d309a826721c140b776ce33124747c7a5c974e9986cbba24c` (`17 367 496` o, Mach-O `arm64`, iOS `14.0.0`,
SDK `26.2.0`, interface JIT 1, `jitArenaBytes=134217728`, export `_rewindbox_libretro_jit_install`, 6/6 chaînes
attendues, 0 import interdit, `sourcePatchSha256` `850043c6…`, validé par `libretro_source_collections.verify()`),
242 autres fichiers (dont `desmume_libretro` `d466d7e5…`) identiques octet pour octet à `16138793429` (et
`mednafen_psx_hw_libretro` `f541c7bd…` / `mednafen_psx_libretro` `79592540…` de Beetle PSX lot 10 vérifiés).
Non livré en IPA, non mesuré sur iPhone.

Lot direct 7 (8 décembre 2026) — optimisations de production ciblées sur Dynarmic ARM64, SPIR-V fragment, décompilateur GLSL vertex, mémoire et audio HLE :
- Dynarmic ARM64 fast-dispatch en prélude + registre `Xfastmem` dédié (`address_space.{h,cpp}`, `emit_arm64.h`, `a32_address_space.cpp`, `a64_address_space.cpp`, `emit_arm64_a32.cpp`) :
  sondage ASM de `fast_dispatch_table` directement dans `prelude_info.return_to_dispatcher` (après contrôle `Xhalt`/`Xticks`) avant tout appel C++ `tsl::robin_map::find` (capte les défauts RSB à froid après chaque entrée `run_code` et les terminaux `ReturnToDispatch`), ajout de `prelude_info.return_to_dispatcher_slow` / `LinkTarget::ReturnToDispatcherSlow` pour éviter un double sondage sur échec `FastDispatchHint`, et réutilisation du registre callee-saved `Xfastmem` (`X25`, inutilisé sans fastmem sur iOS) pour conserver la base de `fast_dispatch_table` (économie de 3–4 `MOVZ/MOVK` à chaque branchement indirect) ;
- Dynarmic ARM64 conservation des drapeaux `NZCV` sur page-table en ligne et branches (`a32_address_space.cpp`, `a64_address_space.cpp`, `emit_arm64_memory.cpp`, `emit_context.h`, `emit_arm64.cpp`, `emit_arm64_a32.cpp`) :
  sauvegarde/restauration de `NZCV` dans les trampolines froids `EmitWrapped{Read,Write}{,128}CallTrampoline`, suppression du `SpillFlags()` systématique dans `InlinePageTableEmit{Read,Write}Memory` lorsque le chemin rapide ne touche pas `NZCV` (`!detects_misalignment && !checks_top_bits && !check_halt_on_memory_access`, cas Apple LP64), et suivi explicite `cpsr_nzcv_in_host_flags`/`cpsr_nz_in_host_flags` depuis `A32SetCpsrNZCV*`/`A32SetCpsrNZ*` à travers une liste blanche stricte d'opcodes sans effet sur `NZCV` afin d'éliminer les rechargements `LDR cpsr_nzcv; MSR NZCV` redondants dans `EmitA32Cond` ;
- SPIR-V fragment (`spv_fs_shader_gen.cpp`) :
  inversion scalaire des poids barycentriques (`bary_y`/`bary_z`) au lieu de nier/sélectionner deux `vec4` complets pour la correction de quaternions (`(-q) * b == q * (-b)` exact au bit près en IEEE-754, -8 registres FP32 vivants), et fusion en FP32 des facteurs scalaires (`dist_atten * spot_atten`, `d0 * geo_factor`, `refl_r * d1 * geo_factor`) avant la mise à l'échelle `vec3` dans `WriteLighting()` ;
- décompilateur GLSL vertex (`glsl_shader_decompiler.cpp`) :
  surcharges `float`/`vec2`/`vec3`/`vec4` de `sanitize_mul`, masquage des opérandes `MUL`/`MAD`/`MAX`/`MIN` aux seules `1..3` voies écrites, `DP3` sur 3 voies uniquement, et contournement exact de `.w` dans `DPH`/`DPHI` (`sanitize_mul(1.0, x) === x` pour tout flottant IEEE-754) ;
- CPU mémoire/Vulkan/audio (`core/memory.cpp`, `video_core/rasterizer_accelerated.{h,cpp}`, `video_core/renderer_vulkan/vk_rasterizer.cpp`, `audio_core/hle/source.cpp`) :
  correspondance physique→virtuelle sur pile (`std::array<VAddr, 2>`, 0 allocation tas) dans `MemorySystem::RasterizerMarkRegionCached`, suppression des salissures UBO `fs_data_dirty` sur `tex_lod_bias` (synchronisé paresseusement sur le seul repli GLSL FS) et `tex_border_color` (quand `IsCustomBorderColorSupported()` est actif) sous Vulkan, et rafraîchissement borné en place du préfixe consommable des tampons PCM16 bouclés dans `Source::GenerateFrame()` (sans réallocation ni décodage complet 200 fois/s).
Vérifié statiquement : `git apply --check` propre sur l'archive `2127.0-rc5` vierge, 0 octet CR, empreintes
`rewindbox-jit.patch` (`patchSHA256` `d16ca0e56a25b3b85473f5257404a7e6f2a8cd6997b327139844e325d84256df`) et
`RewindBoxLibretroJit.h` (`84c59f24…`) contrôlées. Compilé pour iOS sur `Claude` (commit `2a2c7813a`,
run [48021910250](https://github.com/TarbleFR/RewindBox/actions/runs/48021910250), `14m52s`, 0 erreur et
0 avertissement compilateur dans les 16 fichiers modifiés, workflows IPA `48021910146` et S2Arm ignorés) et
épinglé dans `COLLECTIONS` : collection **`16151386212`**
(`LibretroCores-2a2c7813afcb379fd42e91ffdcbed11412b5149b`, `56 744 303` o, SHA-256
`f42c568cab73ed9f96adf44538f9961b45981445e22bf080f548b10047acff34`), `azahar_libretro`
`d923728fb9c4ab2c21fd10be4f1e364a45e6152f2e55aa98c4c13da259cda230` (`17 367 504` o, Mach-O `arm64`, iOS `14.0.0`,
SDK `26.2.0`, interface JIT 1, `jitArenaBytes=134217728`, export `_rewindbox_libretro_jit_install`, 6/6 chaînes
attendues, 0 import interdit, `sourcePatchSha256` `d16ca0e5…`, validé par `libretro_source_collections.verify()`),
244 autres fichiers (dont `mednafen_psx_hw_libretro` `f541c7bd…` Beetle PSX lot 10, `mednafen_psx_libretro`
`79592540…` et `desmume_libretro` `d466d7e5…`) identiques octet pour octet à `16148344352`. Non livré en IPA,
non mesuré sur iPhone.

Lot direct 8 (8 décembre 2026) — optimisations de production ciblées à partir des journaux IPA 900 (Lot 7) et de l'audit PICA/Vulkan/SPIR-V/caches :
- coalescence des dessins en mode immédiat PICA (`pica/pica_core.{h,cpp}`) :
  regroupement des sommets consécutifs soumis via `vs_default_attributes_setup.set_value[0..2]` en un seul `rasterizer->DrawTriangles()` jusqu'à la prochaine écriture de registre non immédiat, la fin de `ProcessCmdList` (`SCOPE_EXIT`) ou 4096 sommets (invariance d'état de sauvegarde préservée, `SetupBatch`/`geometry_pipeline.Setup` appelés une seule fois par lot), divisant par 2 les appels de dessin immédiats et permettant à `ComputeSoftwareDrawCover()` de voir les quads complets (rejet `cover_reject stage=vk reason=10` levé) ;
- couverture pleine fenêtre multi-triangles étanche (`pica/pica_core.cpp`, `renderer_vulkan/vk_rasterizer.cpp`) :
  extension de `ComputeDrawCover` et `ComputeSoftwareDrawCover` jusqu'à 64 triangles (listes/shaders ≤ 192 sommets, strips/fans ≤ 66 sommets, déduplication des sommets indexés) par canonisation clip-space exacte `(x, y, z, w)` et annulation d'arêtes orientées opposées vérifiant un unique cycle Jordan CCW d'indice 1 englobant `[-1+tol, 1-tol]²` à aire exacte, pour débloquer `LOAD_OP_DONT_CARE`/`CLEAR` et éviter `DetachAndCopyForPartialWrite` sur les effacements en grille/bandes ;
- complétion de `TevFlatColor` et `noop_blend` (`renderer_vulkan/vk_rasterizer.cpp`) :
  identités de court-circuit `[0, 1]` canal par canal sur `color_op` (RGB) et `Op::Subtract` (RGB + alpha), plus reconnaissance des facteurs constants (`ConstantColor`/`OneMinusConstantColor`/`ConstantAlpha`/`OneMinusConstantAlpha`) évalués depuis `blend_const` pour désactiver `blendEnable` (HSR matériel Apple TBDR et déduplication PSO) ;
- départ anticipé GPU sur sonde profondeur `D24S8` mi-passe (`renderer_vulkan/vk_texture_runtime.{h,cpp}`) :
  apprentissage par hystérésis `needs_midpass_flush` (promotion après 2 ruptures forcées même trame `flushed_deferred_split`, désarmement automatique après 2 pré-staging non consommés afin de ne jamais perturber les jeux ping-pong) : dans `CopyTextures` (`whole_dest && D24S8`), termine la passe, propage `source.stencil_virtual` sans `MaterializeStencil(source)`, puis enregistre immédiatement `copyImage` + `TryPreStageDepth` + `scheduler.Flush()` pour recouvrir le travail GPU et le CPU avant `Surface::Download()` ;
- optimisations ALU SPIR-V fragment et LOD (`shader/generator/{spv_fs_shader_gen.{h,cpp},pica_fs_config.cpp}`) :
  fusion `OpFma` dans `WriteLighting` (diffus ombré/non ombré, accumulation atténuée diffus/spéculaire, somme spéculaire 0+1, `perturbation`, `quaternion_rotate_unnorm`, `get_cp_dot`, barycentrique), calcul de `grad_max = max(|dFdx(uv)|, |dFdy(uv)|)` avant mise à l'échelle par `lod_scale` positif et mise en cache dans `main()` par `texcoord_num` (partage `OpDPdx`/`OpDPdy` entre unités 1 et 2 quand `texture2_use_coord1` est actif), et assouplissement `min_level >= max_level` dans `LodFreeUnits`/`LodSingleLevelUnits` ;
- chemins chauds CPU Vulkan et caches (`rasterizer_cache/rasterizer_cache{_base,}.h`, `renderer_vulkan/{vk_shader_disk_cache.{h,cpp},vk_rasterizer.cpp}`) :
  extension de `tex_cache` de 8 à 64 emplacements (`(addr >> 7) ^ (addr >> 15)`), cache direct 16 emplacements en ligne pour `GetSampler()` (évite `CityHash64` + `unordered_map`), caches directs `fs_shader_cache` (16 emplacements) et `pipeline_mru` (8 emplacements) dans `ShaderDiskCache`, dimensionnement exact de `stream_buffer.Map()` aux seuls chargeurs actifs dans `SetupVertexArray()` (et saut complet si 0 chargeur actif), et pointeurs `__restrict` dans la conversion u8→u16 de `SetupIndexArray()`.
Vérifié statiquement : `git apply --check` propre sur l'archive `2127.0-rc5` vierge, 0 octet CR, empreintes
`rewindbox-jit.patch` (`patchSHA256` `e4bc11a715f13c288c6956a3cc4474c34abb9b0d4937a13be884d7d82d58f989`) et
`RewindBoxLibretroJit.h` (`84c59f24…`) contrôlées. Compilé pour iOS sur `Claude` (commit `79611f31f`,
run [48085766399](https://github.com/TarbleFR/RewindBox/actions/runs/48085766399), `10m08s`, 0 erreur et
0 avertissement compilateur dans les 12 fichiers modifiés) et épinglé dans `COLLECTIONS` : collection **`16181405589`**
(`LibretroCores-79611f31fb3b2befe6453b872c66d6902e90d88e`, `56 756 183` o, SHA-256
`15d7629221a197a7f14259eb48b4c4fcf96835bc4575b58b47659409698f533f`), `azahar_libretro`
`59f896e2b614d1a54a4ed9b06041ea594af524d7c231233271739722825d7294` (`17 383 904` o, Mach-O `arm64`, iOS `14.0.0`,
SDK `26.2.0`, interface JIT 1, `jitArenaBytes=134217728`, export `_rewindbox_libretro_jit_install`, 5/5 chaînes
attendues, 0 import interdit, `sourcePatchSha256` `e4bc11a7…`, validé par `libretro_source_collections.verify()`),
244 autres fichiers (dont `mednafen_psx_hw_libretro` `6973f968…` Beetle PSX lot 11, `mednafen_psx_libretro`
`43aff257…` et `desmume_libretro` `d466d7e5…`) identiques octet pour octet à `16179922405`. Non livré en IPA,
non mesuré sur iPhone.

Lot direct 9 (8 décembre 2026) — optimisations de production transversales Dynarmic ARM64, JIT shaders PICA ARM64, uniformes PICA, audio HLE et synchronisation Vulkan :
- Dynarmic ARM64 — élision `FPSR`/`FPCR` et conversion FPR directe (`externals/dynarmic/src/dynarmic/backend/arm64/{emit_arm64_floating_point.cpp,emit_arm64_vector_floating_point.cpp}`) :
  suppression de `ctx.fpsr.Load()` (sérialisation `MSR FPSR` + spill `MRS FPSR`) sur les opérations de signe pures `FPAbs32/64`, `FPNeg32/64`, `FPVectorAbs32/64`, `FPVectorNeg32/64` (ainsi que `MaybeStandardFPSCRValue`/`MSR FPCR` sur les variantes vectorielles), et sur les conversions exactes `EmitFromFixed` (`fbits == 0`, `bitsize_from <= 32 -> 64` ou `<= 16 -> 32`, sans arrondi ni exception possible) ; utilisation directe des instructions AdvSIMD scalaires `SCVTF`/`UCVTF` (source FPR) et `FCVT{Z,N,P,M,A}{S,U}` (destination FPR lorsque le seul consommateur dans le bloc est `A32SetExtendedRegister32/64`) afin d'éliminer les `FMOV` inter-banques sur les `VCVT` VFP ;
- Dynarmic ARM64 — réutilisation `NZCV`, `FCSEL`, zéros `WZR`/`XZR` et transferts mémoire/registres sans `FMOV` (`emit_arm64.cpp`, `emit_arm64_a32.cpp`, `emit_arm64_data_processing.cpp`, `emit_arm64_memory.cpp`, `reg_alloc.cpp`) :
  extension de `PreservesTrackedCpsrFlags(const IR::Inst*)` à l'ensemble des opcodes ALU/décalages/bit/mul/div/extensions/FP scalaires/sélecteurs ne modifiant pas `NZCV`, réutilisation et verrouillage des drapeaux hôtes `NZCV` dans `ConditionalSelect32/64/NZCV` et `EmitA32Cond` (y compris entrée des blocs conditionnels dans `EmitArm64` et branche `then_` de `EmitA32Terminal(If)`), `FCSEL` direct sur opérandes FPR, `WZR`/`XZR` sur immédiats nuls dans `ConditionalSelect32/64`, `A32SetRegister`, `A32SetExtendedRegister32/64` et `InlinePageTableEmitWriteMemory`, accès directs `STR`/`LDR` FPR↔GPR/mémoire (`A32SetRegister` FPR, `A32SetExtendedRegister32/64` GPR/immédiat, `InlinePageTableEmitReadMemory<32/64>` vers FPR quand tous les usages du bloc consomment un FPR, `InlinePageTableEmitWriteMemory<32/64>` depuis FPR), et tableau fixe `std::array<int, 32>` dans `RegAlloc::AllocateRegister` (0 allocation tas sur spill) ;
- JIT shaders PICA ARM64 (`src/video_core/shader/shader_jit_a64_compiler.{h,cpp}`) :
  déplacement de `VSCRATCH2`/`ONE` dans les registres NEON caller-saved `Q5`/`Q6`, réduisant le prologue/épilogue de `ABI_ALL_CALLEE_SAVED` (20 transferts mémoire / 224 o par sommet) à `X30` seul (2 transferts + sentinelle de retour exacte `[SP+16]`), remplacement de tous les masques de destination (16/16) dans `Compile_DestEnable` par 1 à 2 écritures scalaires/paires directes sans lecture-modification-écriture 128 bits ni aléa store-forwarding (`DUP` élidé sur `DP3`/`DP4`/`DPH`/`RCP`/`RSQ` pour masques 1–2 composantes), et 12 swizzles NEON en une instruction (`REV64`, `EXT`, `DUP D`, `ZIP1/2`, `TRN1/2`, `UZP1/2`) + copie directe sans scratch sur swizzle 1 voie dans `Compile_SwizzleSrc` ;
- uniformes PICA en bloc (`src/video_core/pica/{shader_setup.cpp,pica_core.cpp}`) :
  décompression directe par pas de 4 mots (`f32`) ou 3 mots (`f24`) dans `ShaderSetup::WriteUniformFloatRegRange` lorsque `uniform_queue.index == 0` (index mis à jour une seule fois, comportement OOB conservé), et `std::memcpy` pour la synchronisation `vs_setup -> gs_setup` ;
- audio DSP HLE et réveil fence Vulkan (`src/audio_core/{interpolate.cpp,codec.cpp,hle/source.cpp}`, `src/citra_libretro/libretro_vk.cpp`) :
  suppression de la lecture inutile `sample_at(inputi + 2)` et parcours séquentiel par itérateur `std::deque` avec paire `(x0, x1)` en cache dans `AudioInterp::None`/`Linear` (bit-à-bit identique vérifié sur 5 000 cas limites aléatoires), écritures séquentielles par itérateur dans `DecodeADPCM`/`DecodePCM8`/`DecodePCM16` et le rafraîchissement PCM16 de `Source::GenerateFrame`, et publication de `gpu_tick` + `free_cv.notify_all()` avant `device.resetFences(fence)` dans `MasterSemaphoreLibRetro::WaitThread`.
Vérifié statiquement : `git apply --check` propre sur l'archive `2127.0-rc5` vierge, 0 octet CR, empreintes
`rewindbox-jit.patch` (`patchSHA256` `da45dc6cc6b773ee5769c24cc23b7088fedae59fd59a99ee5f51a4a5e876913d`) et
`RewindBoxLibretroJit.h` (`84c59f24…`) contrôlées. Compilé pour iOS sur `Claude` (commit `4ea122b58`,
run [48094358416](https://github.com/TarbleFR/RewindBox/actions/runs/48094358416), `14m54s`, 0 erreur et
0 avertissement compilateur dans les 15 fichiers modifiés) et épinglé dans `COLLECTIONS` : collection **`16184192347`**
(`LibretroCores-4ea122b584419af69a27c3cfb823ff21eb4ac4ca`, `56 770 546` o, SHA-256
`c21a0c116089050390d3809ba43261750bdafb396d651357775a546bde0b0bd6`), `azahar_libretro`
`e3826c5b9c34c2de06c84ffecdaa5ab55de173c54bffe18b3cdc18087f49cd79` (`17 465 968` o, Mach-O `arm64`, iOS `14.0.0`,
interface JIT 1, `jitArenaBytes=134217728`, export `_rewindbox_libretro_jit_install`, 5/5 chaînes
attendues, 0 import interdit, `sourcePatchSha256` `da45dc6c…`, validé par `libretro_source_collections.verify()`),
244 autres fichiers (dont `mednafen_psx_hw_libretro` `6973f968…` Beetle PSX lot 11, `mednafen_psx_libretro`
`43aff257…` et `desmume_libretro` `d466d7e5…`) identiques octet pour octet à `16181405589`. Non livré en IPA,
non mesuré sur iPhone.

Lot direct 10 (8 décembre 2026) — optimisations de production ciblées à partir des journaux IPA 901 (Lot 9) et de l'audit GPU/CPU Azahar :
- rognage de passe sur ciseau effectif, passes à effacement replié rognées (`StaleTail` effacé) et rétrécissement `TrimEntry` (`renderer_vulkan/{vk_rasterizer.{h,cpp},vk_render_manager.{h,cpp},vk_texture_runtime.{h,cpp}}`) :
  calcul de `scissor` (`draw_rect` intersecté avec `ScissorMode::Include`) dès `Draw()` avec retour anticipé si aire nulle (vidage de `vertex_batch` en voie logicielle), passage de `scissor` au lieu de `draw_rect` non cisaillé à `ContinuesPass`, `PredictedRenderArea`, `BeginRendering`, `NoteDraw` et aux tests `clip_copy`/`stale_tail` (corrige la perte de rognage `+1,92 Mpx/passe` et la chute `cover_color = 0,00` observées sur Souk Maskass en IPA 901), rognage `BeginRenderingWithClears` sur Apple TBDR / pilotes natifs via `FoldedClearTrim` + `StaleTail` adossé à la valeur d'effacement (`clear_backed`, matérialisé paresseusement sur les seules 1–2 bandes hors `clean_rect` en cas de lecture/écriture débordante, gardé sur `color_id` et `depth_id`, préservé sur copies/blits internes et `DetachAndCopyForPartialWrite`), et hystérésis de rétrécissement `TrimEntry` (16 passes consécutives plus petites, neutralisée sur `trim_split_ending`) ;
- préservation du couple œil gauche→droit dans `RightEyeDisabler` lors d'un `SetBufferSwap(0)` asynchrone (`video_core/right_eye_disabler.{h,cpp}`) :
  suivi de `last_swap_left_fb` (`RecordTopFb`) et de `left_transfer_out`/`left_transfer_out_bytes` (`ShouldAllowDisplayTransfer`) ; report de `ReportEndFrame()` (`report_end_frame_pending`) lorsque `SetBufferSwap(0)` présente encore le tampon LCD gauche de la trame précédente entre le transfert œil gauche et la fin de l'œil droit de la trame courante, avec vidage dès l'achèvement de l'œil droit ou l'arrivée d'un dessin hors écran haut (corrige la passe œil droit `2560×4160` superflue + `split_other`/`resumed` observées sur Podium et Menus en IPA 901) ;
- bornage de niveau mip effectif pour `LodFreeUnits`/`LodSingleLevelUnits`, invalidation `CheckTexSize` et canonisation de sampler (`shader/generator/pica_fs_config.cpp`, `pica/dirty_regs.h`, `renderer_vulkan/vk_rasterizer.{h,cpp}`, `rasterizer_cache/rasterizer_cache.h`) :
  alignement de `eff_max_level` sur la limite matérielle PICA `8×8` (`MipLevels(width, height, lod.max_level) - 1`, identique à `GetTextureSurface`) dans `LodFreeUnits`/`LodSingleLevelUnits` et dans `GetSampler()` (hors textures personnalisées), suivi `CheckTexSize()` + `last_fs_lod_units` dans `SyncDrawState()` (évite tout shader `lod_free` périmé sur transition `8×8 → 64×64`), et `lod_min = min(lod_min, lod_max)` (garantit `minLod <= maxLod` et augmente la réutilisation de `VkSampler`/descripteurs) ;
- fusion `bindIndexBuffer` + `bindVertexBuffers` + `drawIndexed` (`renderer_vulkan/vk_rasterizer.{h,cpp}`) :
  `SetupIndexArray()` et `SetupTriangleFanIndexArray()` renvoient un `IndexBinding` enregistré dans le même `scheduler.Record` que le dessin (divise par deux les lambdas de dessin indexé sur `VulkanWorker` et supprime les `bindIndexBuffer` morts sur saut asynchrone) ;
- éclairage SPIR-V sans matérialisation de `normalized_half_vector` et arrondi `PrimaryColor` par composante (`shader/generator/spv_fs_shader_gen.{h,cpp}`) :
  mise en cache de `inv_hv_len = OpInverseSqrt(hv_dot_hv)` par lumière, calcul de `N·H` par `(N·V + N·L) * inv_hv_len` (lorsque `N·V` et `N·L` sont déjà en cache) ou `dot(N, hv) * inv_hv_len` et de `V·H` par `dot(V, hv) * inv_hv_len` (supprime 3 `FMUL` et 3 registres `vec3` vivants hors `Config7`), `Byteround` séparé `vec3`/scalaire sur `PrimaryColor` et réutilisation de `primary_color_raw` (conversion FP16 1 canal) dans `ComputeStageAlpha`/`WriteTevStage` ;
- conversion Y2R sans allocation tas et chroma factorisé (`core/hw/y2r.cpp`) :
  tampons de travail `thread_local` fixes (`MAX_TILES = 128`, 0 `new[]` par appel), `std::memcpy` dans `ReceiveData<1>`, facteurs chromatiques calculés une fois par bloc `2×2` (`YUV420`) ou paire `2×1` (`YUV422`) bit-à-bit exacts sans division/modulo par pixel, et écriture directe Morton/linéaire en `Rotation::None` sans passage par `tmp_tile`/`WriteTileToOutput`.
Vérifié statiquement : `git apply --check` propre sur l'archive `2127.0-rc5` vierge, 0 octet CR, empreintes
`rewindbox-jit.patch` (`patchSHA256` `f1f6296d46fc4ea565abcfbee2a2827b8c08a8f6faad0375cbb235ffc3040a57`) et
`RewindBoxLibretroJit.h` (`84c59f24…`) contrôlées. Compilé pour iOS sur `Claude` (commit `1862ac218`,
run [48120702869](https://github.com/TarbleFR/RewindBox/actions/runs/48120702869), `14m33s`, 0 erreur et
0 avertissement compilateur dans les 14 fichiers modifiés) et épinglé dans `COLLECTIONS` : collection **`16197010625`**
(`LibretroCores-1862ac218ba3d35c624596f8b194565718b79340`, `56 791 631` o, SHA-256
`eff60c5b7d8f36a8626f49624d7b69c779ccad6aee169a25e1660266f76f6569`), `azahar_libretro`
`a470bce500992b7ce279b80bfeb14136b7364b9cbc4bab7a2f6df2843a32f162` (`17 482 360` o, Mach-O `arm64`, iOS `14.0.0`,
interface JIT 1, `jitArenaBytes=134217728`, export `_rewindbox_libretro_jit_install`, 5/5 chaînes attendues,
0 import interdit, `sourcePatchSha256` `f1f6296d…`, validé par `libretro_source_collections.verify()`), 244 autres
fichiers (dont `mednafen_psx_hw_libretro` `2f4d48d4…` Beetle PSX lot 12, `mednafen_psx_libretro` `6d18fbc9…` et
`desmume_libretro` `d466d7e5…`) identiques octet pour octet à `16194322947`. Non livré en IPA, non mesuré sur iPhone.

Lot direct 11 (8 décembre 2026) — optimisations de production transversales Vulkan (`Scheduler`/`PipelineCache`/`RasterizerVulkan`/`ShaderDiskCache`/`TextureRuntime`), PICA, CPU/mémoire/noyau, audio HLE, Dynarmic ARM64 et SPIR-V `SampleShadow` :
- dévirtualisation de `Scheduler::CommandChunk`, correction de recyclage et tampons `64 Kio` (`renderer_vulkan/vk_scheduler.{h,cpp}`) :
  remplacement des deux appels virtuels par commande (`Execute` + `~Command`) par un pointeur de fonction direct `ExecFn` sans appel de destructeur sur les lambdas trivialement destructibles (`if constexpr (!std::is_trivially_destructible_v<T>)`), remise à zéro manquante de `recorded_counts` dans `CommandChunk::ExecuteAll` (élimine les réveils à vide de `VulkanWorker` sur chunks recyclés), agrandissement de `CommandChunk::data` de `32 → 64 Kio`, et ajout de `StateFlags::VertexInput` ;
- fusion `PipelineCache::BindPipeline` + dessin + déduplication `StateFlags::VertexInput` (`renderer_vulkan/{vk_pipeline_cache.{h,cpp},vk_rasterizer.cpp,renderer_vulkan.cpp}`) :
  ajout de `PipelineCache::DrawCommand` fusionnant `BindPipeline` + `bindIndexBuffer` + `bindVertexBuffers` + `drawIndexed`/`draw` en un seul `scheduler.Record` pour tous les dessins accélérés `<= 4` liaisons et les dessins logiciels `Draw(false, false)` (y compris voie chaude `dyn_mask == 0 && set0`), déduplication des liaisons `vkCmdBindVertexBuffers` / `vkCmdBindIndexBuffer` via `StateFlags::VertexInput` (invalidé sur `SubmitExecution`, `RecordPrologue`, `binding_count > 4` et les 3 sites de présentation `renderer_vulkan.cpp`) ;
- cache intra-`ProcessCmdList` des téléversements index/sommets, `MemorySystem::GetPhysicalSpan` sans refcount et traduction physique directe (`rasterizer_interface.h`, `pica/pica_core.cpp`, `core/memory.{h,cpp}`, `renderer_vulkan/{vk_rasterizer.{h,cpp},vk_texture_runtime.{h,cpp}}`) :
  `BeginCmdList()` + `cmd_list_epoch` (invalidé sur `BeginCmdList`/`ClearAll`/`FlushAll`/`InvalidateRegion`/`FlushAndInvalidateRegion`/`AccelerateFill`/`AccelerateDisplayTransfer`/`AccelerateTextureCopy`) couplé à `TextureRuntime::DownloadEpoch()` (incrémenté sur `Surface::Download`) ; caches directs 16 emplacements `index_upload_cache` (évite `FindMinMax` et `SetupIndexArray` `Map`/`memcpy`/`Commit` sur dessins indexés répétés) et `vertex_upload_cache` (après `FlushRegion` de tous les chargeurs actifs et garde conservatrice `WouldWrap(future_bytes, 16)`) ; suppression du calcul inutilisé `vs_input_size` sur Vulkan ; remplacement du cache 1 emplacement + `std::find_if` + appel virtuel `BackingMem::GetPtr()` dans `MemorySystem::GetPhysicalPointer`/`GetPhysMemRegionInfo` par 4 tests de plage par soustraction non signée (`FCRAM` → `VRAM` → `DSP` → `N3DS`) et ajout de `GetPhysicalSpan()` sans compteur atomique `shared_ptr` (utilisé dans `SetupVertexArray` et `ComputeDrawCover`) ;
- caches chauds Vulkan, hissage prologue `CopyTextures`/`ClearTexture` et `MortonCopy` sans modulo (`renderer_vulkan/{vk_rasterizer.{h,cpp},vk_shader_disk_cache.{h,cpp},vk_texture_runtime.cpp}`, `rasterizer_cache/texture_codec.h`) :
  cache `last_lod_bias_raw[3]` évitant `std::exp2` dans `SyncTextureUnits`, mise en cache de `native_rgb565_supported`, `TevFlatColor` (hors `cover.uniform_*`, invalidé sur `(tex_units | texenv | light_lut) != 0`) et court-circuit `cz_target_history` sur `kept_targets` inchangé dans `Draw()`, `ShaderDiskCache` élargi à `pipeline_mru` 32 emplacements + `vs_shader_cache` direct 8 emplacements, hissage dans `scheduler.AppendToPrologue` des copies `CopyTextures` non conflictuelles (évite les scissions de passe sur `GetTextureCube`/copies de textures) et des effacements `ClearTexture` non-RT / hors niveau 0 / cubemap (les cibles niveau 0 conservent `DeferClear`), et boucle `MortonCopy` sans `% width`/`% height` ;
- PICA, cœur, noyau, IPC HLE, audio HLE, Dynarmic ARM64 et SPIR-V `SampleShadow` (`pica/pica_core.cpp`, `core/{perf_stats.{h,cpp},core.{h,cpp},core_timing.cpp,hle/kernel/{address_arbiter.cpp,handle_table.{h,cpp},hle_ipc.{h,cpp},kernel.{h,cpp},object.h,server_session.cpp,svc.cpp,thread.{h,cpp},wait_object.h}}`, `audio_core/{codec.cpp,hle/{mixers.cpp,source.cpp,hle.cpp},interpolate.cpp,time_stretch.{h,cpp}}`, `dynarmic/.../emit_arm64_a32.cpp`, `shader/generator/spv_fs_shader_gen.cpp`) :
  voie rapide `write_mask == 0xFFFFFFFF` dans `WriteInternalRegSequential` et LUT `consteval` `guess_reg_dist_lut` dans `GuessCmdRenderProperties` (saut O(1) des registres non suivis), garde atomique en ligne `detailed_timing_enabled` sur `PerfStats::Begin/End{SVC,IPC,GPU}Processing`/`Start/EndSwap` (activée paresseusement dès qu'un consommateur UI/RPC interroge `GetAndResetStats`/`GetLastStats`, épargnant les appels `Clock::now()` non lus sous libretro), test atomique `has_pending_signal` avant `signal_mutex` dans `Core::System::RunLoop`, références `const auto&` dans `Timing::UnscheduleEvent`/`RemoveEvent`, parcours linéaire 0 allocation (`small_vector`) + arrêt précoce dans `AddressArbiter::{ResumeAllThreads,ResumeHighestPriorityThread,ArbitrateAddress}`, voie rapide `SwitchContext` quand `new_thread == previous_thread` (`Running`) sans sauvegarde/rechargement registre ni poussée/retrait `ready_queue` + suivi atomique `has_wakeup_timer` (épargne le balayage linéaire `Core::Timing` en l'absence de délai) + comparaison `owner_before` sans `weak_ptr::lock()` + retour anticipé `BoostPriority`, résolution `HandleTable::GetRaw<T>` / `KernelSystem::GetCurrentProcessRaw` / `DynamicObjectCast(std::move)` sans compteurs atomiques `shared_ptr`, réutilisation des callbacks immuables `SVC_SyncCallback`/`SVC_IPCCallback` et de `thread->wait_objects` (`small_vector` dans `WaitSynchronizationN`/`ReplyAndReceive`), réutilisation d'un `HLERequestContext` en cache (évite `std::make_shared` 1,2 Kio par appel IPC synchrone + écriture de la taille réelle de réponse dans `ServerSession::HandleSyncRequest`), mixage `Source::MixInto` et `Mixers::DownmixAndMixIntoCurrentFrame` (stéréo) ARM64 NEON bit-à-bit exacts + découpage trames complètes `Codec::DecodeADPCM`, voie rapide 1:1 séquentielle bit-à-bit exacte dans `AudioInterp::StepOverSamples2` (vérifiée sur 10 000 cas limites), `std::memcpy` dans `DspHle::Impl::GenerateCurrentFrame`, tampons persistants 0 allocation dans `TimeStretcher` (compatible `SAMPLETYPE` entier iOS et flottant), barrières `DSB(ISH)`/`DMB(ISH)` dans Dynarmic ARM64, et voie rapide intérieure 1 test non signé (`OpULessThan` + 4 `OpImageFetch` sans branchement) dans `FragmentModule::SampleShadow` ;
- allocateur Vulkan, attentes `StreamBuffer` et formatage `DebugScope`/`DebugName` paresseux (`renderer_vulkan/{vk_resource_pool.cpp,vk_stream_buffer.cpp,vk_texture_runtime.{h,cpp}}`, `renderer_opengl/gl_texture_runtime.{h,cpp}`, `rasterizer_cache/rasterizer_cache.h`) :
  capture par référence `&gpu_tick` dans `ResourcePool::CommitResource` (corrige le bogue amont où les recherches après `master_semaphore->Refresh()` réutilisaient l'ancien `gpu_tick` et provoquaient des croissances `ManageOverflow()` inutiles), attente unique sur le plus haut tick couvert + réinitialisation `invalidation_mark` dans `StreamBuffer::WaitPendingOperations`, et garde `HasDebuggingToolAttached()` avant `fmt::format` / `DebugName()` dans `DebugScope`, `RasterizerCache::{AccelerateTextureCopy,AccelerateDisplayTransfer,AccelerateFill}` et la création de surfaces Vulkan (supprime les allocations `std::string` de débogage inutilisées par trame).
Vérifié statiquement : `git apply --check` propre sur l'archive `2127.0-rc5` vierge, 0 octet CR, empreintes
`rewindbox-jit.patch` (`patchSHA256` `2eec538a1c918dd84ebce941df16fad3d24f07cb3524d7d4a2cca07dd3fddf27`) et
`RewindBoxLibretroJit.h` (`84c59f24…`) contrôlées. Compilé pour iOS sur `Claude` (commit `2e02b364b`,
run [48136733610](https://github.com/TarbleFR/RewindBox/actions/runs/48136733610), `14m32s`, 0 erreur et
0 avertissement compilateur dans les 48 fichiers modifiés) et épinglé dans `COLLECTIONS` : collection **`16203895915`**
(`LibretroCores-2e02b364bfd0e0aa6747f417b48202ad9150c388`, `56 798 670` o, SHA-256
`45c0e06e8055c70e13e624c9d9a0d1a5d97daf9365ffd2d16a1181808b8566f7`), `azahar_libretro`
`5a04f3af53c93888c8f5e22fe2604a275c3e032b163700ba256d85070aab9f2f` (`17 465 904` o, Mach-O `arm64`, iOS `14.0.0`,
interface JIT 1, `jitArenaBytes=134217728`, export `_rewindbox_libretro_jit_install`, 5/5 chaînes attendues,
0 import interdit, 0 nouveau symbole indéfini, `sourcePatchSha256` `2eec538a…`, validé par
`libretro_source_collections.verify()`), 244 autres fichiers (dont `mednafen_psx_hw_libretro` `dc16c666…`
Beetle PSX lot 13, `mednafen_psx_libretro` `6d18fbc9…` Beetle PSX SW lot 12 et `desmume_libretro` `d466d7e5…`)
identiques octet pour octet à `16199256831`. Livré dans l'IPA privée **902** (`5e8d6bcc`, run `48152430135`) et
mesuré sur iPhone A18 Pro (Mario Kart 7 EUR, 10×, `out=2000x2400`, `cpu=dynarmic`, `shader=jit`, `direct=600/600`,
UUID `E6D4E555-DA01-38D8-950D-A0DF8A235A0E`, 43 fenêtres / 25 800 trames) : `34/43` fenêtres à `59,4–60,1` FPS
(`20/21` fenêtres de course hors sonde soleil verrouillées à `60,0` FPS, `over33=0`, `p99=18,5–22,3` ms,
`cpu=5,8–7,0` ms, `vk=1,68–1,94` ms, `dispatch_per_s=642–905/s`) ; seules baisses observées : 4 fenêtres de course
avec sonde profondeur soleil (`55,8–58,1` FPS, `w42` `fin=2,05` ms, `p99=41,02` ms, `split[3]=0,75` ms) et 3 fenêtres
de menus (`54,0–58,0` FPS, `w04` `gpu=18,53` ms, `split=3,94/13,85/0,73/0,00`, `drw=104`, surdessin mélangé 10×).

Lot direct 12 (8 décembre 2026) — optimisations de production ciblées d'après les mesures iPhone IPA 902 (Lot 11) et l'audit Vulkan / shaders SPIR-V :
- suppression du double `scheduler.Flush()` sur pré-mise en tampon D24S8 (`needs_midpass_flush` et voie non différée) et fusion de barrière `copyImage → DepthToBuffer` (`renderer_vulkan/{vk_render_manager.{h,cpp},vk_blit_helper.{h,cpp},vk_texture_runtime.{h,cpp}}`) :
  ajout de `allow_flush` à `RenderManager::EndRendering(bool allow_flush = true)` et de `mark_midpass_flushed` dans `DeferredDepthCopy` afin que la voie `needs_midpass_flush` passe par `pending_depth_copies` + `on_end_rendering` (un seul `scheduler.Flush()` regroupant `endRenderPass + copyImage + DepthToBuffer`, au lieu d'un `pass_flush` isolé suivi d'un second `Flush()` sur la sonde soleil), même regroupement sur la voie non différée (`EndRendering(!want_d24s8_early_flush)`), réinitialisation de `same_split_streak` sur téléchargement non scindé dans `NoteD24S8DownloadOutcome`, et pré-acquisition du créneau (`AcquirePreStageSlot` / `RecordPreStageDepth`) permettant à `copyImage` de laisser `dst_image` en `eTransferDstOptimal` pour que `BlitHelper::DepthToBuffer(..., initial_layout)` le transitionne directement vers `eDepthStencilReadOnlyOptimal` (supprime une transition `eGeneral` + barrière intermédiaire et restreint la source d'étape à `eTransfer`) ;
- déblocage de `early_alpha_test` sur matériaux éclairés à alpha constant et lectures `Previous.a`, découpage vivacité éclairage RGB vs alpha, pliage algébrique TEV alpha et conversion directe FP16 → `i32` (`shader/generator/{pica_fs_config.cpp,spv_fs_shader_gen.{h,cpp}}`) :
  autorisation de `early_alpha_test` lorsque l'alpha TEV lit `PrimaryFragmentColor.a`/`SecondaryFragmentColor.a` sans Fresnel ni `shadow_alpha` (constante connue `1.0`/`0.0` initialisée avant `early_alpha_test`, permettant aux `41–73` dessins `alpha_test` par trame en course de sauter `WriteLighting()` + `WriteFog()` + TEV RGB sur les pixels rejetés) ainsi que lorsque les étapes RGB lisent `Previous.a` (conservation par étape dans `early_stage_alpha[6]`), séparation stricte `uses_{primary,secondary}_fragment_{rgb,alpha}` dans `pica_fs_config.cpp` et `spv_fs_shader_gen.{h,cpp}` (n'exécute plus l'éclairage diffus/spéculaire RGB, `spot_atten`/`dist_atten` ni les lumières `0..src_num-2` lorsque seul l'alpha d'éclairage est consommé, tout en préservant `lighting.enable` et la mise en page `FSConfig`), pliage algébrique exact des opérandes constants `0.0`/`1.0` dans `ComputeStageAlpha` (dont `Modulate(Texture0.a, 1.0) → Texture0.a` sans `OpFMul`/`OpFClamp`, plus constante `0.0` pour `Texture0` désactivée / `Texture3` inactive), conversion directe `OpConvertFToS(i32_id, half)` sans `FromColor` dans `WriteAlphaTestCondition` (avec `OpRound` garanti en FP16 pour exactitude 256/256), `1.0 - x` scalaire avant diffusion et réutilisation de `primary_color_raw` dans `WriteTevStage`/`AppendColorModifier`, et clamp scalaire avant diffusion pour `Dot3_RGB`/`Dot3_RGBA`.
Vérifié statiquement : `git apply --check` propre sur l'archive `2127.0-rc5` vierge, 0 octet CR, empreintes
`rewindbox-jit.patch` (`patchSHA256` `220f759086b4b1c54ad0960db00b61a2f5c6a78f3f72b83568a0b24918652703`) et
`RewindBoxLibretroJit.h` (`84c59f24…`) contrôlées. Compilé pour iOS sur `Claude` (commit `ba7d460dc`,
run [48168235225](https://github.com/TarbleFR/RewindBox/actions/runs/48168235225), `15m52s`, 0 erreur et
0 avertissement compilateur dans les 9 fichiers modifiés) et épinglé dans `COLLECTIONS` : collection **`16221889225`**
(`LibretroCores-ba7d460dcbe9f2c1c463e133b33d7ab13aa0d3a7`, `56 808 277` o, SHA-256
`8f093d473bf2716cf72672513cc8dcb39fb11e7325ab0c9407d4d3d94e4635ab`), `azahar_libretro`
`2baa29e5d885798df0284bdc43f07f197fb420d39aa606e05ab7d619e939ff8a` (`17 465 912` o, Mach-O `arm64`, iOS `14.0.0`,
interface JIT 1, `jitArenaBytes=134217728`, export `_rewindbox_libretro_jit_install`, 5/5 chaînes attendues,
0 import interdit, 0 nouveau symbole indéfini, `sourcePatchSha256` `220f7590…`, validé par
`libretro_source_collections.verify()`), 244 autres fichiers (dont `mednafen_psx_hw_libretro` `8ba022b9…`
Beetle PSX HW lot 14, `mednafen_psx_libretro` `6d18fbc9…` Beetle PSX SW lot 12 et `desmume_libretro` `d466d7e5…`)
identiques octet pour octet à `16220956236`. Non livré en IPA, non mesuré sur iPhone.

Lot direct 13 (8 décembre 2026) — optimisations finales Dynarmic IR/ARM64 et `TevFlatColor` / canonisation de mélange Vulkan :
- ordre des passes IR `ConstantPropagation` ↔ `A32ConstantMemoryReads` et `GetCurrentProcessRaw()` (`dynarmic/ir/opt/{passes.h,a32_constant_memory_reads_pass.cpp}`, `dynarmic/backend/arm64/a32_address_space.cpp`, `core/arm/dynarmic/arm_dynarmic.cpp`) :
  exécution de `ConstantPropagation` avant `A32ConstantMemoryReads` (plie les adresses relatives PC `ADR`/`ADD pc, #imm` en immédiats) suivie d'une seconde itération conditionnelle lorsque `A32ConstantMemoryReads` retourne `true` (débloque les indirections doubles `.rodata`/vtables et plie les pointeurs globaux `.data`/`.bss` en adresses immédiates), et remplacement de `GetCurrentProcess()` (`shared_ptr`) par `GetCurrentProcessRaw()` dans `DynarmicUserCallbacks::IsReadOnlyMemory` ;
- voies rapides ARM64 `vaddr` immédiat sans GPR et cache de base de page intra-bloc `PageBaseCache` en `Xscratch2` (`X30`) (`dynarmic/backend/arm64/{emit_context.h,emit_arm64.{h,cpp},emit_arm64_memory.cpp}`) :
  voie rapide sans allocation de GPR lorsque `args[1]` est immédiat (`U32`, table 32 bits en miroir silencieux sans masque de pointeur ni détection de désalignement) : `LDR Xscratch0, [Xpagetable, #(page_idx*8)]` + `CBZ` + `ADD LSL #12` + `EmitHostBaseLdr/Str` (4 instructions pour `page_idx < 4096` soit toute la plage `.data`/`.bss` 3DS, 5 instructions via `MOV Wscratch1, page_idx` + `ADD LSL #12` au-delà, NZCV préservé) sur les 5 voies (FPR, GPR, zéro immédiat `WZR`/`XZR`, lectures/écritures) ; et cache de pointeur hôte `EmitContext::PageBaseCache` en `Xscratch2` (`X30`) pour les grappes d'au moins 3 accès A32 non ordonnés `<= 64` bits partageant la même base (`DecomposeBaseOffset` sur `Add32`/`Sub32`, emprise `<= 2048` o, garde de franchissement de page sans drapeaux `AND` + `ADD` + `LSR #12` + `CBNZ` à portée ±1 Mio, `CBZ Xscratch2` + `EmitHostBaseLdr/Str` en 2 instructions par membre suivant, remise à zéro `MOV Xscratch2, XZR` sur repli froid, et invalidation stricte par liste blanche partagée `PreservesScratch2NonMemory` + tout accès non mis en cache) ;
- couleur sommet non mappée dans `TevFlatColor` et canonisation étendue des mélanges sans effet (`renderer_vulkan/vk_rasterizer.{h,cpp}`) :
  détection `UnmappedVertexColorMask(regs.rasterizer)` des canaux `COLOR_R/G/B/A` absents de `vs_output_attributes[0..vs_output_total-1]` (valant `1.0` dans les shaders matériels comme dans `OutputVertex`, clé `tev_flat_cache_unmapped_color` ajoutée au cache `tev_flat_cache`) permettant de connaître l'alpha/RGB `PrimaryColor` même hors premier dessin `cover`, et extension de la canonisation `Draw()` aux écritures sans effet (`out == dst` → masquage de `color_write_mask` pour `alpha == 0/1` ou source nulle sous `Add`/`ReverseSubtract`) et aux mélanges sans effet (`out == src` → `blend_enable = 0`, réactivant le HSR matériel Apple TBDR) pour `SourceAlpha`/`OneMinusSourceAlpha`/`SourceColor`/`OneMinusSourceColor` connus plats.
Vérifié statiquement : `git apply --check` propre sur l'archive `2127.0-rc5` vierge, 0 octet CR, empreintes
`rewindbox-jit.patch` (`patchSHA256` `0acb9b3665f78a65fc4e033a51d5df467caa09b9eab3b6f0e373128e03ad15e3`) et
`RewindBoxLibretroJit.h` (`84c59f24…`) contrôlées. Compilé pour iOS sur `Claude` (commit `41d29638f`,
run [48174021564](https://github.com/TarbleFR/RewindBox/actions/runs/48174021564), tentative 2 après coupure DNS
transitoire sur fetch `desmume` en tentative 1, `13m46s`, 0 erreur et 0 avertissement compilateur dans les 10 fichiers
modifiés) et épinglé dans `COLLECTIONS` : collection **`16224919578`**
(`LibretroCores-41d29638f6ea90e94a5e33c432aeaea63769e0f7`, `56 845 852` o, SHA-256
`12eed0de630fc110265b866a247f581470b168319e40f368bbac35b8b949bd4d`), `azahar_libretro`
`c8d71fadb0f60173b1fadcb405075500003c055711e06b23f58eeadc0efca443` (`17 630 312` o, Mach-O `arm64`, iOS `14.0.0`,
interface JIT 1, `jitArenaBytes=134217728`, export `_rewindbox_libretro_jit_install`, 5/5 chaînes attendues,
0 import interdit, 0 nouveau symbole indéfini, `sourcePatchSha256` `0acb9b36…`, validé par
`libretro_source_collections.verify()`), 244 autres fichiers (dont `mednafen_psx_hw_libretro` `0b2e38a4…`
Beetle PSX HW lot 15, `mednafen_psx_libretro` `6d18fbc9…` Beetle PSX SW lot 12 et `desmume_libretro` `d466d7e5…`)
identiques octet pour octet à `16223682963`. Livré dans l'IPA privée **903** (UUID `D51C16B6-AF97-3C12-B459-CAE8B7CFB3A2`)
et mesuré sur iPhone A18 Pro (capture `1ec0d0495f91443f8704db052ff60904` segment 8, Mario Kart 7 EUR, 10×,
`out=2000x2400`, `cpu=dynarmic`, `shader=jit`, `direct=600/600`, 69 fenêtres / 41 400 trames) : `w55` (course
sans sonde soleil) à `60,0` FPS (`gpu_ms=14,74` ms, `rt_mpx=14,4`, `resumed=0,00`, `finish_ms=0,00`, `over33=0`) ;
principal goulet identifié sur les fenêtres avec sonde profondeur soleil (`w54` : `47,5` FPS, `gpu_ms=18,64` ms
`+3,90` ms, `rt_mpx=18,8` `+4,4` Mpx, `resumed=0,46`, `split_other=xfer_drawn=0,45`, `finish_ms=7,22` ms, `over33=39`,
`p99=38,19` ms) causé par le verrouillage permanent de `needs_midpass_flush` malgré une passe 1B `<= 20` dessins
(`pass_flushes == 1,50 - xfer_drawn`), ainsi qu'une forte charge fragmentaire sur circuit 2 (`draws=161–414`,
`alpha_test=24–111`, `stencil=42–78`, `lod_free=35–93`, écran du bas `2400x4000` `gpu_split[1]=11,5–14,4` ms).

Lot direct 14 (9 décembre 2026) — optimisations de production ciblées d'après les mesures iPhone IPA 903 (segment 8) et l'audit Vulkan / SPIR-V :
- suppression de la scission préemptive mi-passe D24S8 (`renderer_vulkan/vk_texture_runtime.{h,cpp}`) :
  retrait du verrouillage `needs_midpass_flush` / `same_split_streak` / `unused_midpass_streak` / `was_midpass_flushed` (`NoteD24S8DownloadOutcome`, `NoteD24S8UnusedMidpass`) dans `CopyTextures` et `Surface::Download` tout en conservant `pending_depth_copies` + `needs_early_flush` (pré-mise en tampon asynchrone à la fermeture naturelle de la passe, avec vidage exact sur hasard de recouvrement écriture profondeur/stencil ou `Download()` en cours de passe) ; évite la scission TBDR `+9,6` Mpx (`+116` Mo) sur les fenêtres sonde soleil ;
- TEV 3 voies sur dessins opaques et pliage des constantes RGB uniformes (`shader/generator/spv_fs_shader_gen.{h,cpp}`) :
  restriction de `can_vec4` à `alpha_live` (sur GPU scalaire TBDR comme l'A18 Pro, `OpVectorShuffle`/`OpCompositeConstruct` sont des alias de registres à 0 cycle alors que `half4` exécute +33 % d'ALU FP16 scalaire et occupe +33 % de registres couleur sur un canal alpha mort) ; ajout du suivi de constantes RGB uniformes (`primary_fragment_rgb_const`, `secondary_fragment_rgb_const`, `combiner_rgb_const`, `GetColorModifierUniformConst`) et du pliage algébrique complet/identités `0.0`/`1.0` dans `WriteTevStage` avant `AppendColorModifier` (élimine les étapes TEV sans effet telles que `Add(Previous, SecondaryFragmentColor==0)` sans lumière spéculaire ou éclairage désactivé, `Modulate`/`Lerp` avec `PrimaryFragmentColor.a == 1.0`, `Texture0` désactivée ou `Texture3` inactive, ainsi que leurs `Byteround` et lectures mortes) ;
- évaluation statique `alpha_test`, élimination CPU des dessins morts, canonisation profondeur/stencil, liaison paresseuse des unités de texture vivantes et suppression de la voie morte `shadow_reading` (`shader/generator/pica_fs_config.{h,cpp}`, `renderer_vulkan/{vk_shader_disk_cache.{h,cpp},vk_pipeline_cache.{h,cpp},vk_rasterizer.{h,cpp}}`) :
  ajout de `FSOverride` (`AlphaTestAlways`, `ColorOutUnused`, `AlphaOutUnused`) et `FSResource` (`out_used_tex_mask`) sans modifier la mise en page ni `StructHash()` de `FSConfig`/`FramebufferConfig`, fusion de `LodFreeUnits` + `LodSingleLevelUnits` en un seul passage `TextureConfig::LodUnitsMask` mis en cache dans `RasterizerVulkan` (invalidation sur `dirty_regs.tex_units != 0`), extension de `TevFlatColor` à `lighting.disable`, `Texture0` `Disabled` et `Texture3` inactif ; évaluation statique `AlphaTestStatic` (`Always`/`Never`/`Dynamic` par registres + `TevFlatColor`) avant `GetFramebufferSurfaces` (débloque le HSR/Early-Z matériel et `PassCover` sur tests tautologiques, et saute entièrement sur CPU les dessins morts `alpha_test == Never`, `stencil == Never` sans écriture ou `depth == Never` sans modification stencil), canonisation dans `SyncDrawState()` du stencil sans effet (`Always` avec `write_mask == 0` ou `Keep`/`Keep`, sans écraser `dynamic_info.stencil_*` hors stencil actif) et de la profondeur sans effet (`Always` sans écriture → `depth_test_enable = false`), appel de `UseFragmentShader` avant `SyncTextureUnits` pour ne résoudre/lier que les unités dans `used_tex_mask` (et ignorer `Texture0` `Disabled`), et suppression dans `SyncUtilityTextures` de la branche morte `shadow_reading` (`shadow_buffer` set 2 binding 0 n'est déclaré qu'en `shadow_rendering`, les ombres d'éclairage lisent `tex[shadow_selector]` en set 1 ; unifie tous les dessins hors écriture d'ombre sur un unique descripteur nul réutilisé sans migration `EnsureShaderStorage()`).
Vérifié statiquement : `git apply --check` propre sur l'archive `2127.0-rc5` vierge, 0 octet CR, empreintes
`rewindbox-jit.patch` (`patchSHA256` `80560688081979f443ef420b0c93d54eaab69b5a8ae2a4718391baf9187a77be`) et
`RewindBoxLibretroJit.h` (`84c59f24…`) contrôlées. Le run iOS `48283902618` sur `429170a36` a échoué à la compilation
(`vk_rasterizer.cpp:2288`, nom de champ `at.reference` au lieu de `at.ref`) ; corrigé et compilé/épinglé avec le lot
cumulatif 14+15 ci-dessous (commit `1a990f45b`, run `48287365368`, collection `16274878825`). Non mesuré sur iPhone.

Lot direct 15 (9 décembre 2026) — réduction de la surcharge CPU/encodage MoltenVK, déduplication PSO/mélange et pliage SPIR-V/VS :
- cache MRU de pipelines sensible à `VK_EXT_extended_dynamic_state` (`renderer_vulkan/vk_shader_disk_cache.{h,cpp}`) :
  extension de `pipeline_mru` de 32 à 64 entrées, exclusion des bits dynamiques `depth_stencil` et `rasterization` (hors `depth_clamp`) sous `extended_dynamic_state` ainsi que de `shader_ids[GS]` sur les backends sans geometry shaders (MoltenVK/iOS), ajout des formats d'attachements (`color`, `depth`, `sample_count`) dans la clé et comparaison limitée aux `binding_count`/`attribute_count` actifs ; élimine les faux défauts de cache MRU + `OptimizedHash()` + sonde `robin_map` à chaque changement de culling, profondeur, stencil ou topologie ;
- émission paresseuse des états dynamiques dans `PipelineCache::BindPipeline` (`renderer_vulkan/vk_pipeline_cache.{h,cpp}`) :
  suivi dédié de `bound_blend_color`, `bound_stencil_*`, `bound_cull_mode` et `bound_front_face` ; `vkCmdSetBlendConstants` n'est plus émis lorsque le mélange n'utilise aucun facteur `Constant*`, les 4 commandes stencil dynamiques ne sont émises qu'à l'activation effective de `stencil_test_enable`, et `DynCull` est scindé en `DynCullMode` / `DynFrontFace` sur les valeurs Vulkan traduites (garde les dessins en régime permanent sur la voie rapide `dyn_mask == 0`) ;
- élimination CPU des dessins à écriture nulle, canonisation individuelle des facteurs de mélange et cache de `UnmappedVertexColorMask` (`pica/dirty_regs.h`, `renderer_vulkan/{vk_graphics_pipeline.cpp,vk_rasterizer.{h,cpp}}`) :
  saut CPU immédiat avant `UseFragmentShader`/`SyncTextureUnits`/`BeginRendering` lorsqu'un mélange sans effet réduit `color_write_mask` à 0 sans écriture profondeur/stencil ni `shadow_rendering` ; canonisation individuelle des facteurs `Constant*` (0/255 → `Zero`/`One`), `Min`/`Max` (`One`/`Zero`, cohérent avec `CanonicalizeBlendState`) et des facteurs dépendants de la source plats (`TevFlatColor`, ex. `SourceAlpha == 1` → `One`, `SourceAlphaSaturate` → `Zero`/`OneMinusDestAlpha`/`One`) pour fusionner les PSO, supprimer `setBlendConstants` et débloquer `FSOverride::AlphaOutUnused` sur les dessins mélangés opaques ; mise en cache de `UnmappedVertexColorMask(regs.rasterizer)` invalidé par `DirtyRegs::CheckVertexOutputMap()` ;
- pliage uniforme avant évaluation dans `ComputeStageAlpha` et garde `can_vec4` (`shader/generator/spv_fs_shader_gen.{h,cpp}`) :
  ajout de `GetAlphaModifierUniformConst` évalué avant `AppendAlphaModifier` dans `ComputeStageAlpha` (plus les identités `MultiplyThenAdd` avec `c3 == 0`) afin d'éviter les échantillonnages de textures mortes et `Byteround` sur les étapes alpha pliées, et bascule hors `can_vec4` lorsqu'un opérande porte une constante uniforme pour permettre le pliage RGB et alpha ;
- évitement de `sanitize_mul` sur produits identiques `x * (±x)` dans les vertex shaders (`shader/generator/glsl_shader_decompiler.cpp`) :
  sous `shaders_accurate_mul`, `MUL`, `MAD`, `DP3`, `DP4` et `DPH`/`DPHI` dont les deux opérandes désignent exactement le même registre et swizzle (au signe près, ex. `DP3 r, r` pour la normalisation de vecteurs) émettent directement `s1 * s2` / `dot(s1, s2)` (exact bit à bit sur tout flottant IEEE-754, jamais `0 * Inf`).
Vérifié statiquement : `git apply --check` propre sur l'archive `2127.0-rc5` vierge, 0 octet CR, empreintes
`rewindbox-jit.patch` (`patchSHA256` `6a54045b43d74d125c342beb1d2f7be092d8d6e71bce692ab89e29e5e071ba64`) et
`RewindBoxLibretroJit.h` (`84c59f24…`) contrôlées. Compilé pour iOS sur `Claude` (commit cumulatif lots 14+15
`1a990f45b`, run [48287365368](https://github.com/TarbleFR/RewindBox/actions/runs/48287365368), `16m41s`, 0 erreur et
0 avertissement compilateur dans `azahar-build.log`) et épinglé dans `COLLECTIONS` : collection **`16274878825`**
(`LibretroCores-1a990f45b827dd9cba92d964e187f9565bc51d55`, `56 851 754` o, SHA-256
`188bec4ba12797361365d81e04203f681592a95f54422593d0f0f668a23a3d23`), `azahar_libretro`
`91806aed642818530be71b5c93785546d877077b33323e0b296b24ea6cbc5db4` (`17 630 520` o, Mach-O `arm64`, iOS `14.0.0`,
interface JIT 1, `jitArenaBytes=134217728`, export `_rewindbox_libretro_jit_install`, 5/5 chaînes attendues,
0 import interdit, 1 nouveau symbole indéfini `libc++.1.dylib` standard `std::string::compare`,
`sourcePatchSha256` `6a54045b…`, validé par `libretro_source_collections.verify()`), 243/247 fichiers (dont
`mednafen_psx_libretro` `6d18fbc9…` Beetle PSX SW lot 12 et `desmume_libretro` `d466d7e5…`) identiques octet pour
octet à `16272596591` (embarque également Beetle PSX HW lot 17 `b260ab923` : `mednafen_psx_hw_libretro`
`1861a1141d2775b360438699cbe5b2f70e500c0b05426188667995dd66cf4773`, `14 385 608` o, patch `73e8aa35…`, 0 erreur et
0 avertissement dans `rhi_lib_vulkan.c`). Non livré en IPA, non mesuré sur iPhone.

Lot direct 16 (9 décembre 2026 — optimisation approfondie Axes 1–6 sur base capture segment 9 IPA 904 / lots 14+15, 0 défaut visuel sur 7 clips MK7 EUR) :
- Axe 1 — propagation/canonisation des constantes uniformes TEV et déblocage `early_alpha_test` (`shader/generator/{pica_fs_config.cpp,spv_fs_shader_gen.{h,cpp}}`) :
  propagation avant des constantes uniformes (`0.0`/`1.0`), pliage des identités/annihilateurs TEV, résolution de `Previous` à l'étape 0 (`source3`), canonisation d'ordre des opérandes commutatifs en préservant `can_vec4`, durcissement de `mark_source` (unités désactivées `Texture0`/`Texture3`/éclairage/`SecondaryFragmentColor.rgb`) et déblocage de `early_alpha_test` pour `PreviousBuffer.a` initial (UBO `shader_data[26].w` sous `!any_writes_live_buf_alpha`), `Texture3` désactivé et éclairage désactivé/constant ;
- Axe 2 — déduplication SPIR-V fragment par empreinte de contenu, préchauffage PSO dédié 1-thread et canonisation PSO (`renderer_vulkan/{vk_graphics_pipeline.{h,cpp},vk_pipeline_cache.{h,cpp},vk_shader_disk_cache.{h,cpp},vk_rasterizer.cpp}`) :
  émission Sirit SPIR-V en ligne + cache dédupliqué `fragment_spirv_cache` (partageant `VkShaderModule`, `MTLLibrary` et `GraphicsPipeline` via `fs_id_override` dans `OptimizedHash` tout en gardant le cache disque transférable indexé par `fs_config_hash`), canonisation des attributs vertex émulés (`size = 4`) et de `BlendEquation::Subtract(One, Zero)` → `Add`, file dédiée `prewarm_worker` (1 thread) sur MoltenVK (`!use_driver_pipeline_cache`) avec annulation propre à l'arrêt/`SwitchCache`, garde `build_state != 0` dans `TryBuild` + `if (!shader->IsDone())`, et resserrement de `wait_built` sur `pass_cover.color || pass_cover.depth` ;
- Axe 3 — suppression du faux `p1_disarm` permanent de `RightEyeDisabler` sur cible couleur partagée (`video_core/right_eye_disabler.cpp`) :
  retrait du watch couleur `pattern1_watch_buf` lorsqu'un `DisplayTransfer` droit confirmé (`ShouldAllowDisplayTransfer` / `ReportEndFrame`) partage le tampon couleur gauche (`pattern1_watch_buf == left_transfer_src`), éliminant la désactivation permanente observée à `+69.379s` en transition menu → course MK7 (qui restaurait ~115 draws œil droit/frame inutiles en 2D) ;
- Axe 4 — alignement 64 bits `A32JitState`, fusion `A32BXWritePC`, drapeaux NZCV sans GPR et chargement FP direct (`externals/dynarmic/src/dynarmic/backend/arm64/{a32_jitstate.h,a32_address_space.cpp,emit_arm64_a32.cpp}`) :
  déplacement de `exclusive_state` avant `regs` (aligne la paire `regs[15]` + `upper_location_descriptor` sur 8 octets à l'offset 88 avec `LDR`/`STR` 64 bits alignés et `sizeof(A32JitState)` réduit de 368 à 352 o), remplacement du `STP` 2×32 bits dans `A32BXWritePC` non immédiat par `ORR` + `STR` 64 bits (supprime l'aléa store-to-load forwarding ~10 cycles sur Apple Silicon), écriture directe `MRS NZCV` + `STR` sans GPR pour `A32SetCpsrNZCV*`/`A32SetFpscrNZCV`, et chargement direct en registre S (`PrefersFprForA32Reg`) pour les usages purement flottants `softfp` ;
- Axe 5 — synchronisation `Scheduler`/`MasterSemaphoreLibRetro`, recouvrement `TickFrame`, flush précoce des passes haute résolution MoltenVK et NEON ramp Audio HLE (`renderer_vulkan/{vk_scheduler.{h,cpp},vk_rasterizer.cpp,vk_render_manager.cpp}`, `citra_libretro/libretro_vk.{h,cpp}`, `audio_core/hle/source.cpp`) :
  séparation `empty_cv` + `notify_one` conditionnel sur transition vide dans `Scheduler`, publication `seq_cst` sans verrou `free_mutex`/`notify_all` quand `wait_count == 0` dans `MasterSemaphoreLibRetro`, exécution de `res_cache.TickFrame()`/`CollectRetired()`/`pipeline_cache.TickFrame()` avant `scheduler.WaitWorker()` dans `RasterizerVulkan::TickFrame()`, flush des passes MoltenVK ≥ 2 Mpx dès 4 draws (`!deferred_clears`, réduction des pics `fence_wait_ms` en menus ×10), et vectorisation NEON des boucles de rampe de gain de `Source::MixInto` ;
- Axe 6 — états de sauvegarde ZSTD en streaming sans copie intermédiaire et blocs VMA 32 Mio sur iOS (`common/zstd_compression.{h,cpp}`, `core/{core.h,savestate.cpp}`, `citra_libretro/citra_libretro.cpp`, `renderer_vulkan/vk_instance.cpp`) :
  `ZstdOutputStreamBuf` / `ZstdInputStreamBuf` branchés directement sur `boost::archive::binary_{o,i}archive` + `LoadStateBuffer(std::span<const u8>)` zéro-copie dans `retro_unserialize` (supprime les ~270–900 Mo de copies simultanées responsables du pic `+710 Mo` mesuré lors du savestate sur IPA 904, 100 % compatible avec les anciens et nouveaux états ZSTD), et `preferredLargeHeapBlockSize = 32 MiB` sous `IOS` dans VMA (évite les blocs de 256 Mio piégés sur mémoire unifiée).
Vérifié statiquement : `git apply --check` propre sur l'archive `2127.0-rc5` vierge, 0 octet CR, empreinte `rewindbox-jit.patch` (`patchSHA256` `1de9ecba05837d19a1af830064bb778cb4a40c02e923e818716a90daaa0b434d`) contrôlée. Compilé pour iOS sur `Claude` (commit `eda866405`, run [48331474804](https://github.com/TarbleFR/RewindBox/actions/runs/48331474804), `16m32s`, 0 erreur et 0 avertissement compilateur dans `azahar-build.log`) et épinglé dans `COLLECTIONS` : collection **`16299957685`** (`LibretroCores-eda86640511e866cfcbf3648226b436fbede0ff7`, `56 874 485` o, SHA-256 `ec4c62b49cf85d2f009e558af01f7218988af9b2fe0fa519d82c60a3ab02d743`), `azahar_libretro` `08e2998ec0a364c84e420150f0c2c20e330728498aa3c97cefbc431899e976aa` (`17 646 936` o, Mach-O `arm64`, iOS `14.0.0`, interface JIT 1, `jitArenaBytes=134217728`, export `_rewindbox_libretro_jit_install`, 5/5 chaînes attendues, 0 import interdit, `+0/−0` symbole indéfini, `sourcePatchSha256` `1de9ecba…`, validé par `libretro_source_collections.verify()`), 244/247 fichiers (dont `mednafen_psx_hw_libretro` `47202df3…` Beetle PSX HW lot 19, `mednafen_psx_libretro` `6d18fbc9…` Beetle PSX SW lot 12 et `desmume_libretro` `d466d7e5…`) identiques octet pour octet à `16298212091`. Livré dans l'IPA privée **905** (`e2d2640d3`, run `48345486688`, UUID `7870BAEA-5D1C-3176-8CB1-2EC884EA4319`) et mesuré sur iPhone A18 Pro (capture `1ec0d0495f91443f8704db052ff60904` segment 10, Mario Kart 7 EUR, 10×, `out=2000x2400`, `cpu=dynarmic`, `shader=jit`, `direct=600/600`, 53 fenêtres, 0 défaut visuel sur 18 clips Fastlink) : Piranha Plant Slide (`w11–w27`, 170 s) à `59,9–60,0` FPS constants (`p95=18,2–19,1` ms, `passes=1,5`, `right_eye=1,00`, `downloads=0,00`, `finish_ms=0,00`, `gpu_ms=8,35→14,43` ms, `cpu_ms=5,9–6,9` ms, RAM `1,44–1,50` Go) ; effondrement mesuré sur Neo Bowser City (`w31–w52`) à `28,8–34,8` FPS (`p50=28,7–33,9` ms, `p95=32,4–41,5` ms, `downloads=1,00`, `finishes=1,00`, `finish_ms=20,65–25,66` ms, `uploads=0,2–1,0` `20–128` Ko/trame, `passes=2,6–3,0`, `rt_mpx=24,5–28,8`, `gpu_ms=25,29–30,95` ms, `gpu_split[1]=6,7–9,7` ms) ainsi que pics `pipeline_wait_ms` en `w2` (`146,2` ms) et `w10` (`71,6` ms, `max=93,86` ms, `over33=15`).

Lot direct 17 (9 décembre 2026 — optimisation approfondie Axes 1–6 sur base capture physique IPA 905 segment 10 / Mario Kart 7 Neo Bowser City, 0 défaut visuel) :
- Axe 2 — suppression du blocage synchrone `pipeline_wait_ms` sur `pass_cover` asynchrone (`renderer_vulkan/{vk_graphics_pipeline.h,vk_shader_disk_cache.{h,cpp},vk_pipeline_cache.{h,cpp},vk_rasterizer.cpp}`) :
  ajout de `AsyncHandle::IsDone() const`, `ShaderDiskCache::IsPipelineReady(const PipelineInfo&) const` (lecture seule `pipeline_mru` + `graphics_pipelines` sans allocation ni écriture disque) et `PipelineCache::IsCurrentPipelineReady(PipelineInfo&) const` ; dans `RasterizerVulkan::Draw()`, avant `will_cover_color` et `BeginRendering()`, lorsque `async_shaders && !shadow_rendering && !is_small_offscreen && !stencil_plan.writes && (pass_cover.color || pass_cover.depth)` et que le PSO n'est pas encore compilé, rétrogradation de `pass_cover.color`/`pass_cover.depth` (`LOAD_OP_DONT_CARE` → `LOAD_OP_LOAD`, tout en conservant `color_clear`/`depth_clear`/`stencil_clear`) afin que `wait_built` reste `false` et que la compilation se fasse en arrière-plan sur `pipeline_workers` sans bloquer `VulkanWorker` (`71,6–146,2` ms observés) ni exposer de pixels indéfinis ;
- Axe 3 (Opt 3A) — accélération GPU 2-rect bit-exacte de `TextureCopy` tuilée décalée (`rasterizer_cache/rasterizer_cache.h`, `renderer_vulkan/vk_texture_runtime.cpp`) :
  dans `RasterizerCache<T>::AccelerateTextureCopy`, lorsque `GetTexCopySurface` échoue et `input_gap == 0 && output_gap == 0`, prise en charge des copies linéaires démarrant sur une frontière de tuile 8×8 (`byte_offset % tile_bytes == 0`, `% tile_row_bytes != 0`, `copy_size % tile_row_bytes == 0`, niveau 0 d'une surface tuilée 2D non compressée/non custom `stride == width`, ex. reflet pluie Neo Bowser City `0x18102F80 → 0x181DED00` de `131 072` o sur `256×416` RGB565 `@ 10×`) par exactement 2 rectangles `TextureCopy` GPU (`[x0, stride) × [y0, y0 + copy_h) → [0, stride - x0)` et `[0, x0) × [y0 + 8, y0 + 8 + copy_h) → [stride - x0, stride)`), et extension de `whole_dest` dans `TextureRuntime::CopyTextures` aux 2 rectangles horizontaux jointifs pleine hauteur niveau 0 / couche 0 (tout en gardant `pending_depth_copies` sur `copies.size() == 1` et `PropagateClear` sur même `src_level`/`src_layer`) ; supprime le repli `sw_blitter` (`DownloadSurface` + `scheduler.Finish()` de `20,65–25,66` ms/trame et le ré-upload `128` Ko/trame + `split_upload`) tout en restant mathématiquement identique au `memcpy` matériel PICA ;
- Axe 3 (Opt 3B) — élimination du faux `p1_disarm` permanent dans `RightEyeDisabler` sur lecture couleur partagée avant `DisplayTransfer` droit (`video_core/right_eye_disabler.{h,cpp}`) :
  lorsque `NotifyReadRange` détecte une lecture purement couleur (`color_hit && !depth_hit`) sur `pattern1_watch_buf == left_transfer_src` alors que la liste de commandes œil droit partagée est sautée ou candidate (`cmd_trigger_blocked || pattern1_candidate_seen`, ex. `TextureCopy` reflet pluie Neo Bowser City exécutée entre la CmdList œil droit sautée et son `DisplayTransfer` droit), diffère le désarmement (`pattern1_deferred_color_read`) jusqu'à la confirmation stricte par `DisplayTransfer` vers un LCD droit connu (`ShouldAllowDisplayTransfer` / `ReportEndFrame`) ; si aucun `DisplayTransfer` droit ne suit ou en cas de lecture profondeur / tampon non partagé, `p1_disarm` se déclenche comme avant.
- Axes 1, 4, 5, 6 audités et clos sur les preuves IPA 905 (`spv_fs_shader_gen`, `PassCover`, `PresentWindow`, `ARM_Dynarmic` déjà sous `all_safe_optimizations`, `PicaCore::ProcessCmdList`, `SyncDrawUniforms`, `BindPipeline`, `StreamBuffer`, `RunGarbageCollector` borné à 96 Mio) : le doublement GPU/CPU/passes de Neo Bowser City provenait intégralement des causes Axe 3 ; aucune piste supplémentaire défendable sans risque de fidélité.
Vérifié statiquement : `git apply --check` propre sur l'archive `2127.0-rc5` vierge, 0 octet CR, empreinte `rewindbox-jit.patch` (`patchSHA256` `1f8bb0a2d0a3445345d546d8a90ca0f04f6f60b6da8a49ea4ec21c4ad87c6657`) contrôlée. Compilé pour iOS sur `Claude` (commit `78a04bcca`, run [48365654601](https://github.com/TarbleFR/RewindBox/actions/runs/48365654601), `11m8s`, 0 erreur et 0 avertissement compilateur dans `azahar-build.log`) et épinglé dans `COLLECTIONS` : collection **`16314039637`** (`LibretroCores-78a04bcca44d66b545dd97c47cd4f2c52965ba50`, `56 877 600` o, SHA-256 `e90867dabbd5d02ba8654995d73a534673611be1924963809097f6cfe4ce3323`), `azahar_libretro` `da4df41a4fd3eddb40b8bfd5c38e4fa75a480efc6dc2be92309e16100dda640d` (`17 663 328` o, UUID `33180DE9-A20C-399A-88B5-DFE7839A2212`, Mach-O `arm64`, iOS `14.0.0`, interface JIT 1, `jitArenaBytes=134217728`, export `_rewindbox_libretro_jit_install`, 5/5 chaînes attendues, 0 import interdit, `+0/−0` symbole indéfini, `sourcePatchSha256` `1f8bb0a2…`, contrat `libretro_source_collections.py` contrôlé), 244/247 fichiers (dont `mednafen_psx_hw_libretro` `306b5ce0…` Beetle PSX HW lot 21, `mednafen_psx_libretro` `3f27a488…` Beetle PSX SW lot 21 et `desmume_libretro` `d466d7e5…`) identiques octet pour octet à `16304305955`. Non livré en IPA, non mesuré sur iPhone.

- Lot 18 (9 décembre 2026, audit approfondi Axe 4 Dynarmic sur preuves physiques IPA 906 / Segment 11 : `compile_ms=+1 055,0 ms` sur `+57 285` blocs en chargement circuit et `frame_max_ms=56,1–92,4 ms` avec `pipeline_wait_ms=0,0` / `finish_ms=0,00`, pic `82 869` blocs vivants, `cpu_ms=6,0–7,2 ms`) :
  - Axe 4 (Opt 4A) — `DynarmicUserCallbacks::IsReadOnlyMemory` sans verrou ni recherche `std::map`/`unordered_map` (`core/cheats/cheats.{h,cpp}`, `core/core.h`, `core/hle/service/plgldr/plgldr.{h,cpp}`, `core/hle/kernel/vm_manager.{h,cpp}`, `core/arm/dynarmic/arm_dynarmic.cpp`) :
    drapeau atomique `CheatEngine::has_cheats` sans `shared_lock` (et sortie anticipée dans `RunCallback`), pointeur direct `Core::System::plg_ldr_raw` (également réutilisé par `VMManager::UpdatePageTableForVMA`, supprimant la construction de `std::string("plg:ldr")` + hachage `named_ports` + `shared_ptr` à chaque appel), compteur de génération `VMManager::vma_generation` incrémenté sur chaque mutation VMA / désérialisation et cache 1 entrée de la dernière VMA `Code` en lecture seule dans `DynarmicUserCallbacks`.
  - Axe 4 (Opt 4B) — allocateur de registres ARM64 `RegAlloc` sans allocation tas et à masques de bits vivants (`externals/dynarmic/src/dynarmic/backend/arm64/{abi.h,reg_alloc.h,reg_alloc.cpp}`) :
    `GPR_ORDER`/`FPR_ORDER` passés en `std::span<const int>` depuis `std::array` (0 copie `std::vector`/bloc), `HostLocInfo::values` remplacé par `SmallInlineList<const IR::Inst*, 4>` inline (supprime ~1–2 M d'allocations `std::vector` en chargement), remplacement de `tsl::robin_set<const IR::Inst*> defined_insts` par `SmallInlineList<const IR::Inst*, 8> defined_pseudo_ops` filtré aux pseudo-opérations (seuls appelants de `WasValueDefined`), masques `gpr_active_mask` / `fpr_active_mask` / `spill_active_mask` / `flags_active` / `*_realized_mask` + `locked_count` réduisant `ValueLocation`, `ValueInfo`, `UpdateAllUses`, `PrepareForCall`, `FindFreeSpill`, `AssertAllUnlocked` et `AssertNoMoreUses` aux seuls emplacements vivants en `O(popcount)` / `O(1)`.
  - Axe 4 (Opt 4C) — `BlockRangeInformation` indexé par pages de 4 Kio (`externals/dynarmic/src/dynarmic/backend/block_range_information.{h,cpp}`) :
    remplacement de `boost::icl::interval_map<PC, std::set<LocationDescriptor>>` (qui allouait un `std::set` par bloc et dupliquait les ensembles sur chaque chevauchement de blocs ARM/Thumb) par `tsl::robin_map<PC, std::vector<RangeEntry>>` par page 4 Kio avec vérification exacte d'intervalle et parcours adaptatif sur plages d'invalidation étendues.
  - Axe 4 (Opt 4D) — métadonnées compactes sans copie dans `AddressSpace` (`externals/dynarmic/src/dynarmic/backend/arm64/{emit_arm64.h,emit_arm64.cpp,address_space.h,address_space.cpp}`) :
    `relocations` et `block_relocations` inline (`SmallPodList` 8 / 2 entrées), `StoredBlockInfo` ne conservant plus `relocations` (déjà liées) ni de `tsl::robin_map` fastmem allouée sur iOS (pointeur nul), `block_references` en `SmallPodList<CodePtr, 2>` avec déduplication `O(1)` exploitant la croissance monotone de `entry_point`, `reverse_block_entries` en `std::vector` trié par append (`std::upper_bound`), retour léger `EmittedBlockSpan` sans copie et `mem.invalidate` ciblé sur les octets réellement patchés lors de `RelinkForDescriptor`.
  - Axe 4 (Opt 4E) — fusion `LDP`/`STP` des paires adjacentes `A32GetRegister` / `A32SetRegister` / `A32GetExtendedRegister32` / `A32SetExtendedRegister32` / `A32GetExtendedRegister64` / `A32SetExtendedRegister64` (`externals/dynarmic/src/dynarmic/backend/arm64/{emit_arm64.h,emit_arm64.cpp,emit_arm64_a32.cpp,reg_alloc.h}`) :
    émet une seule instruction `LDP`/`STP` sur `[Xstate, #off]` lorsque deux accès contigus adjacents se suivent dans le bloc IR sur la même banque (GPR/`WZR`/`XZR` ou FPR), réduisant la densité du code ARM64 (`bytes_per_guest_inst`) et la pression I-cache / décodeur sans modifier les drapeaux ni la sémantique.
  Vérifié statiquement : `git apply --check` propre sur `2127.0-rc5` vierge, 0 octet CR, `patchSHA256` `f3be8c3816962ecbd823abafc618c630e61f85819386b34f63202ddeae838c35`. Compilé pour iOS sur `Claude` (commit `70b9a709a`, run [48417771004](https://github.com/TarbleFR/RewindBox/actions/runs/48417771004), `16m28s`, 0 erreur et 0 avertissement compilateur dans `azahar-build.log`) et épinglé dans `COLLECTIONS` : collection **`16340694145`** (`LibretroCores-70b9a709a23c8f690513fae92c154985be573805`, `56 900 433` o, SHA-256 `18d4cf5d861c2656aefb2c250592c8430c6de92eba3226664c522b35108e8c77`), `azahar_libretro` `806cc3ad6333f024d996229cf03fd46b283f79be732197083571fdf9ba0b8182` (`17 679 656` o, UUID `DB8AFFCA-3C44-3AC8-B4CC-62EC15A0385E`, Mach-O `arm64`, iOS `14.0.0`, interface JIT 1, `jitArenaBytes=134217728`, export `_rewindbox_libretro_jit_install`, 5/5 chaînes attendues, 0 import interdit, `+0/−0` symbole indéfini, `sourcePatchSha256` `f3be8c38…`, contrat `libretro_source_collections.py` contrôlé) ; embarque également Beetle PSX HW/SW lot 27 (`4fd2608a1`, `mednafen_psx_hw_libretro` `cf687413…` `14 451 296` o `+0/−0`, `mednafen_psx_libretro` `4c94c3b7…` `9 806 680` o `+0/−0`), tandis que `desmume_libretro` `d466d7e5…` et les 241 autres fichiers (242/247) sont identiques octet pour octet à `16339676587`. Non livré en IPA, non mesuré sur iPhone ; 6/6 axes clos.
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
