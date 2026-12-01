# DeSmuME (95b4d798) : JIT AArch64 avec l'interface JIT de RewindBox

Cœur libretro [libretro/desmume@95b4d798](https://github.com/libretro/desmume/tree/95b4d798731caa809125b6c3c11d17cc332ff6ef)
(tête de `master`, la révision des binaires buildbot livrés jusqu'ici), complété par le JIT AArch64 de l'équipe
DeSmuME, que le fork libretro n'a jamais importé, puis corrigé et branché sur
`packages/libretro_internal_bridge/ios/Classes/RewindBoxLibretroJit.h`. S'y ajoutent les étapes 1 à 4 de
[docs/desmume-arm64-jit-architecture.md](../../docs/desmume-arm64-jit-architecture.md) (sections 13 et 14) :
couche commune, interpréteur en cache, JIT RewindBox à appels puis natif ; puis (section 15) le correctif du gel
de l'IPA 828 et un rendu plus rapide en haute résolution interne ; enfin (section 16) le suréchantillonnage 3D,
les mesures `[rb-perf]`, la 3D qui se dessine pendant la composition 2D, puis la 3D asynchrone et l'image écrite
dans la mémoire de l'hôte. Les séries suivantes (haute résolution ×10, à partir du 29 novembre 2026) sont décrites
plus bas ; la septième vectorise le rastériseur et découple le rendu 3D du jeu ; la huitième spécialise son noyau
par cas et relance plus tôt un rendu reporté.

## Ce que la compilation assemble

1. **Fichiers importés** (`importFiles` de `source.json`) : `desmume/src/utils/arm_jit/arm_jit_arm.cpp`,
   `emit_core.cpp` et `arm64_emit.cpp` de
   [TASEmulators/desmume@b549f71b](https://github.com/TASEmulators/desmume/tree/b549f71b83287f265b6d74b9e77ef5d98a617190),
   pris à cette révision et vérifiés par SHA-256. `arm_emit.cpp` (ARM 32 bits) n'est pas pris.
2. **Correctif** `arm64-jit-abi.patch` (35 fichiers, +8 262/−530 depuis la huitième série), un `git diff` contre l'arbre libretro plus ces
   trois fichiers d'origine. Il crée `utils/arm_jit/rb_cached.cpp`, `rb_a64.h`, `rb_jit.cpp`, `utils/rb_perf.h`,
   `utils/rb_sse2neon.h` et `utils/rb_metal_raster.h`/`.mm`, et modifie aussi le rendu (`rasterize.cpp`, `rasterize.h`, `render3D.cpp`, `render3D.h`,
   `GPU.cpp`, `GPU.h`, `gfx3d.cpp`, `types.h`, les trois fichiers `colorspacehandler`) et la sortie du frontend.
   `types.h` et `render3D.h` gardent leurs fins de ligne CRLF d'origine (la 831 les convertissait en entier).
3. **En-tête ABI** hors du correctif, copié par la compilation dans
   `desmume/src/frontend/libretro/rewindbox/RewindBoxLibretroJit.h`.

## Modes de CPU

| `desmume_cpu_mode` | Moteur | Résultat |
|---|---|---|
| `interpreter` | Interpréteur de DeSmuME | Référence |
| `cached` | Interpréteur en cache (étape 2), sans mémoire exécutable | Identique à l'interpréteur, au cycle près |
| `jit` | JIT de T (étape 0) sur la couche commune (étape 1) | Le plus rapide ; fetch non compté, entrelacement des CPU par bloc |
| `jit_exact` | JIT RewindBox (étapes 3 et 4), mode exact | Identique à l'interpréteur, au cycle près |
| `jit_fast` (non proposé) | JIT RewindBox, mode rapide | Cycles de chaque instruction exacts, entrelacement par bloc |

- `jit` et `jit_exact` ne tournent que si l'interface est installée et que l'hôte répond oui à
  `RETRO_ENVIRONMENT_GET_JIT_CAPABLE`. Sinon : interpréteur en cache, quoi que dise l'option.
- Journal au démarrage : `[rb-jit] desmume installed=… arena=… page=… wanted=… jit=… cached=… engine=…`. Ensuite,
  toutes les 30 s de jeu et au déchargement, la ligne d'activité du moteur.
- L'option n'est lue qu'au premier démarrage du cœur : un changement s'applique au lancement suivant.

## Ce que change le correctif

| Partie | Changement |
|---|---|
| Mémoire du code (`emit_core.cpp`) | Plus de `mmap` RWX `MAP_JIT`, de `munmap`, de `pthread_jit_write_protect_np`, de `sys_icache_invalidate` ni d'`exit(0)`. Une seule arène, reçue du frontend : chaque bloc est copié par la vue RW, `flush(rx, n)`, puis exécuté à RX. Arène pleine : tables vidées et arène rembobinée (sûr : on ne compile que depuis le distributeur C, aucun bloc n'est alors sur la pile). Les 256 premiers octets portent les stubs d'entrée et de sortie du JIT RewindBox. |
| Couche commune (étape 1) | Table par pages de 16 Kio allouées à la demande, entrées de 32 bits (décalage dans l'arène, étiquette CPU/Thumb vérifiée à chaque lecture). Un bit par 16 octets de code et des listes de blocs par 512 octets : une écriture invalide tous les blocs qu'elle touche et fait sortir le bloc en cours. Crochets WRAMCNT et VRAM. PC hors région : un pas d'interpréteur. Demandes de sortie : DMA, code modifié, `NDS_Reschedule`, bus gelé, `emu_halt`, attente d'IRQ de chaque CPU. `arm_jit_sync` ne touche plus le modèle de temps du fetch. |
| Interpréteur en cache (étape 2, `rb_cached.cpp`) | Blocs décodés {gestionnaire, opcode, condition} en mémoire ordinaire, invalidés comme le code. Chaque instruction s'exécute comme dans `armcpu_exec` : état du prefetch, condition, gestionnaire, temps du fetch suivant. Une course continue tant que la boucle CPU aurait donné l'instruction suivante à ce CPU ; `nds_timer` avance comme elle. |
| JIT RewindBox (étapes 3 et 4, `rb_a64.h`, `rb_jit.cpp`) | Encodeur AArch64 maison. Étape 3 : chaque instruction appelle le gestionnaire de l'interpréteur ; condition testée en natif ; cycles de l'interpréteur, temps du fetch calculé à la compilation sauf aux changements de ligne du cache d'instructions de l'ARM9. Étape 4 : code natif pour les opérations de données ARM (immédiat ou registre décalé par une constante), les opérations Thumb (décalages, additions, ALU, registres hauts, pile) et les branchements B, BL, B<cond> et BL Thumb. Blocs enchaînés par la table, entrée possible à chaque instruction. Mode exact : test de la boucle CPU et `nds_timer` avant chaque instruction ; mode rapide : entre les blocs. |
| Frontend (`libretro.cpp`, `libretro_core_options.h`) | `rewindbox_libretro_jit_install()` exporté : vérifie version, `structBytes`, pointeurs et page, puis prend toute l'arène préparée (au moins 4 Mio), une fois par ouverture. Valeurs `cached` et `jit_exact` de `desmume_cpu_mode`. |
| Makefiles | `make DESMUME_JIT_A64=1` : `-DHAVE_JIT -DREWINDBOX_LIBRETRO_JIT`, `utils/arm_jit/arm_jit_arm.cpp`, `rb_cached.cpp` et `rb_jit.cpp` à la place du JIT x86. `IOSMINVER` (8.0 par défaut, 14.0 pour RewindBox) remplace la version iOS codée en dur. |
| Compatibilité du fork | `DESMUME_FASTCALL` → `FASTCALL` ; `cp15.setSingleRegionAccess` (méthode dans le fork libretro). |
| TASEmulators/desmume#1002 | UMLAL et UMLALS émis en SMADDL (signé) : UMADDL. SMLAWT identique à SMLAWB : demi-mot haut (`SBFX #16, #16`). Retenue d'`ASR #32` (encodé `#0`) : bit 31, en Thumb **et en ARM**. Interpréteur : NEG Thumb de `0x80000000` calculé en non signé. |
| TASEmulators/desmume#998 | Instruction conditionnelle exécutée, de n cycles fixes : n au lieu de 0. Écriture de r15 par une opération de données : +2 cycles comptés une seule fois. |
| TASEmulators/desmume#997 | Une écriture qui arme un DMA fait sortir le bloc, état synchronisé ; la première exécution d'un bloc, interprétée pendant sa compilation, s'arrête aussi là. |
| `MMU_timing.h` | Accès à la dernière adresse de fetch, que le JIT RewindBox écrit là où elle doit être juste. |
| Écritures multi-registres du JIT de T (`OP_LDM_STM_main`), **correctif du gel de la 828** | T mettait à zéro deux entrées de la taille d'un pointeur à `&JIT_COMPILED_FUNC(adr)` et avançait de deux pointeurs par mot. Sur la table par pages de l'étape 1 (entrées de 32 bits), chaque STM/PUSH vers la RAM principale écrivait donc au-delà des entrées de la page, ou de la page de zéros partagée : mémoire voisine écrasée. Ces écritures passent maintenant par le crochet d'invalidation (`JIT_COMPILED_FUNC_KNOWNBANK`), comme dans `MMU.h`. |
| Rastériseur logiciel (`rasterize.cpp`, `rasterize.h`) | Effacement plan par plan (`std::fill_n`, `memset`) au lieu d'un appel par pixel. Avec des fils : l'image est découpée en tranches que les fils prennent à un compteur commun, au lieu d'une bande fixe par fil (des bandes de lignes consécutives depuis la section 16.5, voir plus bas) ; chaque fil efface une tranche juste avant de la dessiner. À la résolution de la console, le fil d'émulation dessine lui-même, comme sans fils. L'image ne change pas. |
| Composition de la couche 3D (`GPU.cpp`) | Chemin sans appel ni branchement pour le cas courant (copie simple, image 15 bits, pas de fenêtre), que le compilateur vectorise. Mêmes pixels que `_PixelCopy`. |
| Sortie du frontend (`libretro.cpp`) | Conversion en RGB565 des deux écrans par huit pixels en NEON sur AArch64 (mêmes opérations de bits que le chemin SSE2), sur le seul fil d'émulation : vectorisée, elle va plus vite seule qu'avec des fils d'aide qui disputent les cœurs aux fils du rastériseur. Sans vectorisation, à partir de 512×384, elle reste partagée avec trois fils d'aide. |
| 3D pendant la composition 2D (`rasterize.cpp`, `rasterize.h`, `render3D.cpp`, `render3D.h`, `GPU.cpp`, `gfx3d.cpp`) | Les tranches deviennent des bandes de lignes consécutives (huit par fil), prises de haut en bas ; une bande ne parcourt que les polygones qui la croisent. Une bande est post-traitée (contours, brouillard) et moyennée dès qu'elle et ses voisines sont dessinées. Le moteur 2D n'attend plus toute la 3D à la première ligne : chaque ligne attend ses propres lignes 3D (`RenderFinishLines`), sauf sortie 24 bits (une capture directe de la 3D aussi, depuis la section 16.6). Avant que le jeu remplace les listes de polygones (`gfx3d_doFlush`), un rendu encore en cours se termine. Mêmes images. |
| `desmume_num_cores` | Nouvelle valeur `auto`, valeur par défaut : un fil de rastériseur par cœur de l'appareil (8 au plus). |
| Suréchantillonnage 3D (`desmume_rb_3d_supersampling`, `rasterize.cpp`) | `2x` : la 3D est dessinée au double de la résolution interne sur chaque axe (tampons de couleur et d'attributs à part), puis chaque bloc de 2×2 échantillons est moyenné dans le tampon 3D que lisent la 2D, la capture et les états. Moyenne simple là où les quatre alphas sont égaux ; ailleurs, couleur pondérée par l'alpha et alpha moyen. Réservé aux résolutions où la 3D dessinée reste dans 2560×1920 (5× au plus) ; appliqué aussitôt. `disabled` (défaut) : rien ne change. |
| Capture directe de la 3D (`GPU.cpp`, `rasterize.cpp`, `render3D.cpp`) | Une ligne capturée avec la 3D seule pour source attend ses bandes et convertit ses lignes en 15 bits (`RenderFlush16Lines`) ; `RenderFlush` convertit le reste. Mêmes images. |
| Composition 2D en NEON (`types.h`, `GPU.h`, `GPU.cpp`, `colorspacehandler*`, `utils/rb_sse2neon.h`) | `RB_GPU_SSE2` choisit les voies SSE2 des moteurs 2D, y compris sur AArch64, où `rb_sse2neon.h` écrit en NEON les 49 instructions SSE2 qu'elles emploient. Le reste du cœur garde ses voies C++. Mêmes images. |
| Fils du rastériseur (`rasterize.cpp`) | Sur les plates-formes Apple, `QOS_CLASS_USER_INITIATED` : une classe sous le fil d'émulation de l'hôte. |
| 3D asynchrone (`desmume_rb_3d_async`, `rasterize.cpp`, `rasterize.h`, `render3D.cpp`, `render3D.h`, `GPU.cpp`, `gfx3d.cpp`) | Un rendu lent se dessine dans un second tampon de couleur pendant que le moteur 2D montre, pour des images entières, le dernier rendu terminé ; la première ligne de chaque image (`BeginFrame3D`) affiche le nouveau dès qu'il est fini. Le fil d'émulation n'attend plus les fils du rastériseur ; un rendu se termine seulement avant le suivant ou avant que le jeu remplace ses listes. `auto` (défaut) : après un rendu de plus de 8 ms, pour 120 rendus au moins ; `enabled` : tout rendu des fils ; `disabled` : comme avant. Jamais dans les 60 images qui suivent une capture d'écran, ni en sortie 24 bits. Logique du jeu inchangée (son identique) ; la 3D s'affiche une ou deux images plus tard. |
| Image dans la mémoire de l'hôte (`libretro.cpp`) | Les deux écrans sont convertis directement dans la mémoire que l'hôte donne par `RETRO_ENVIRONMENT_GET_CURRENT_SOFTWARE_FRAMEBUFFER`, en RGB565, quand la disposition couvre toute l'image (sans écart, hors hybride) ; sinon, et si l'hôte n'en donne pas, dans le tampon du cœur comme avant. Mêmes pixels. |
| Mesures `[rb-perf]` (`utils/rb_perf.h`, `GPU.cpp`, `rasterize.cpp`, `libretro.cpp`) | Toutes les 600 images, une ligne du journal du cœur donne le temps moyen par image de chaque étape (voir ci-dessous), dont `defer` et `direct` depuis la section 16.7, `l3d`, `lbg`, `lobj`, `engAd`, `engAn`, `runD`, `runN` et `rqos` depuis la section 16.8, `l3dreuse`, `l3dreuseobj`, `l3dbackdrop`, `fbwait`, `hostD`, `hostN`, `ecpuD`, `ecpuN` et `rcpus` depuis la sixième série, `r3dskip`, `r3dsame`, `held`, `redge`, `rfog`, `polys`, `nkeep` et `simd` depuis la septième. |
| Composition par colonnes (`GPU.cpp`, `GPU.h`) | En taille personnalisée, chaque colonne de 16 pixels d'une couche 2D est lue et testée (fenêtre, transparence) une seule fois pour toutes les lignes agrandies de sa ligne native (10 à ×10), puis composée dans chacune ; une colonne sans pixel visible est sautée pour toutes. Les sprites qui ne couvrent qu'une partie de la ligne passent par la même voie SIMD au lieu d'être composés pixel par pixel (100 appels par pixel de sprite à ×10). Chaque pixel est composé par la même fonction, avec la même source et le même masque. Mêmes images. |
| Couche 3D en NEON (`GPU.cpp`) | Sur AArch64, le cas courant (copie simple, image 15 bits, sans fenêtre) en NEON direct : `vld4` sépare les octets de 16 pixels, l'octet alpha donne le masque, la couleur 15 bits est assemblée par insertions décalées. Mêmes pixels que la voie SSE2 traduite. Depuis la sixième série, par `RbCompose3DLineNEON` comme les autres modes ; le cache `packed` de la quatrième série est retiré. |
| Rastériseur (`rasterize.cpp`, `rasterize.h`, `texcache.h`, `texcache.cpp`, `render3D.h`, `render3D.cpp`) | Accesseurs de texture (`GetWidth`, `GetHeight`, `IsSamplingEnabled`) dans les en-têtes : plus d'appel de fonction par pixel texturé. Adresses des sept tampons d'attributs, mode de profondeur et test alpha lus une fois par ligne de balayage (`RbFragmentTargets`) : une écriture d'octet pouvant tout aliaser, le compilateur les relisait à chaque pixel. Blanc d'un pixel sans texture en constante simple, sans garde d'initialisation testée à chaque pixel. Calculs inchangés, mêmes images. |
| Cœurs du rastériseur (`desmume_rb_raster_cores`, `rasterize.cpp`) | `performance` (défaut) : comme avant, `QOS_CLASS_USER_INITIATED`. `efficiency` : `QOS_CLASS_UTILITY`, que le système place d'abord sur les cœurs économes ; les cœurs performants et leur cache restent au fil d'émulation pendant qu'il compose l'image. Appliqué par chaque fil à sa passe suivante. |
| Couche 3D en NEON, tous les modes (`GPU.cpp`) | Copie avec fenêtre, luminosité ±, mode par pixel avec et sans fenêtre (cibles de mélange, effets de BG0) en NEON direct (`RbCompose3DLineNEON`), au lieu de la voie SSE2 traduite ; les blocs opaques ne calculent aucun mélange. Mêmes pixels (cinquième série). |
| Élargissement et composition en une passe (`GPU.cpp`) | Une ligne native couverte par ces modes est élargie une fois dans une ligne de travail ; chaque pixel du bloc agrandi est écrit une seule fois. Depuis la sixième série, pour tous les modes, et une ligne où la 3D recouvre le fond seul est composée sans effacement préalable (le fond est écrit dans la même passe). Mêmes pixels. |
| Réutilisation des lignes composées (`GPU.cpp`) | Une ligne dont la composition de la 3D et des sprites au-dessus d'elle lirait exactement les mêmes données qu'à l'image précédente (même rendu 3D, mêmes paramètres, même dessous, mêmes pixels de sprites et même état de mélange), et dont rien n'a réécrit le bloc depuis, est laissée telle quelle (sixième série). Mêmes pixels. |
| Élargissement en NEON, ×5 à ×10 (`GPU.cpp`) | `CopyLineExpand` par `vqtbl1q_u8` sur les tables de la voie SSSE3, au lieu d'une écriture par pixel. Mêmes pixels. |
| Écran natif converti directement (`libretro.cpp`) | En 16 bits, hors hybride, à échelle entière : un écran entièrement natif n'est plus agrandi en fin d'image ; la sortie le convertit et le répète depuis son tampon natif (`SwapScreenNative`). Mêmes pixels. |
| Trois plans par fragment (`rasterize.cpp`, `rasterize.h`) | Profondeur, attributs compactés dans un mot de 32 bits (`RB_ATTR_*`) et couleur, au lieu de huit plans : 12 octets par fragment au lieu de 14. Les variantes SSE2, AVX2 et AltiVec du rendu ne sont plus compilées. Mêmes valeurs (septième série). |
| Quatre fragments à la fois (`rasterize.cpp`) | `_rbSpan4` (NEON) : chaque voie fait les opérations de `_pixel` dans le même ordre ; conversions flottantes d'AArch64 fixées (`rb_f2u`, `rb_floor_s32`), plus de multiplication-addition fusionnée dans ce fichier. Contours et brouillard par quatre (`_RbPostProcessLine4`). Mêmes images que le code scalaire. |
| Rendu identique non redessiné (`rasterize.cpp`) | Un rendu qui lirait exactement ce que le précédent a lu (listes, état, tables, textures) n'est pas dessiné : l'image précédente est le résultat. Mêmes images. |
| Rendu découplé (`rasterize.cpp`, `gfx3d.cpp`, `render3D.cpp`, `render3D.h`) | Chaque rendu lit sa copie des listes et de l'état : `gfx3d_doFlush` n'attend plus un rendu asynchrone. Au lancement du suivant, un rendu encore en cours est attendu au plus la marge de l'image, puis le nouveau est reporté (`WaitRenderBeforeNext`). Cadence régulière des images 3D asynchrones ; `auto` reste asynchrone 600 rendus ; un fil de moins pendant un rendu asynchrone avec `desmume_num_cores=auto`. Un rendu répété sans nouvelles listes ne transforme plus deux fois ses sommets. |
| Fils d'aide des moteurs 2D (`GPU.cpp`) | Classe `user interactive` (ils passaient après les fils du rastériseur) ; identifiants de couche à la taille interne remplis seulement après usage. |
| Tri en y (`gfx3d.cpp`) | Bornes calculées pour tous les polygones découpés, comme DeSmuME le fait depuis : l'ordre d'une scène fixe n'alterne plus d'une image à l'autre. |
| Mémoire (`GPU.cpp`, `render3D.cpp`, `libretro.cpp`) | VRAM de capture à la taille interne, cibles de rendu internes, copie 15 bits de la 3D et `screen_buf` en pages à zéro non touchées tant qu'ils ne servent pas ; table d'index réduite à sa ligne lue. Environ 149 Mo de moins à ×10 sans capture (calcul). |
| Lignes natives laissées en place (`libretro.cpp`) | `SwapScreenNative` ne réécrit pas une ligne native inchangée dont la première rangée de sortie est intacte. Mêmes pixels. |

## Vérification hors appareil

Banc manuel, non livré et non automatisé (AGENTS.md) :
- cœur compilé pour Linux AArch64 (mêmes options qu'iOS, `__IOS__` compris) ;
- frontend libretro minimal sous qemu-aarch64, avec une arène memfd vue deux fois : RW, puis RX ;
- ROM DS de test écrite pour l'occasion (clang `armv5te`, en-tête NDS minimal), et une ROM de mesure.

La ROM de test couvre :
- calculs ARM et Thumb, multiplications longues et DSP, drapeaux des décaleurs, LDM/STM ;
- code automodifiant, y compris dans le bloc en cours et au milieu d'un autre bloc ;
- le scénario DMA du #997, le remappage WRAMCNT, du code en mémoire de palette, un balayage de 2 Mio ;
- 2 500 fonctions distinctes ;
- un compteur de temps émulé par CPU : ses valeurs finales ne sont égales que si les cycles le sont.

| Configuration | Résultat, comparé à l'interpréteur |
|---|---|
| Étape 0 seule | 85 relevés sur 4 488 différents (code modifié, remappage) |
| `jit` (T + étape 1), blocs de 1, 12 et 100, arène de 4 Mio | 4 493 relevés sur 4 493 identiques |
| `cached` | RAM identique octet pour octet, compteurs identiques, états sauvegardés identiques, chargement d'un état identique |
| `jit_exact`, blocs de 1, 12 et 100, arène de 8 Mio rembobinée | RAM identique octet pour octet, compteurs identiques |
| `jit_fast` | 4 493 relevés sur 4 493 identiques, temps émulé à quelques cycles près |
| `jit` demandé sans capacité JIT | Interpréteur en cache, RAM identique |

Vitesse sous qemu, ROM de mesure, 300 images, les deux CPU toujours occupés. Ce ne sont pas des mesures iPhone :
qemu pénalise surtout les appels indirects.

| Mode | Temps | Par rapport à l'interpréteur |
|---|---|---|
| `interpreter` | 67,1 s | 1 |
| `cached` | 54,3 s | 1,24× |
| `jit_exact` | 75,8 s | 0,89× |
| `jit_fast` | 21,9 s | 3,1× |
| `jit` | 8,7 s | 7,7× |

Le binaire iOS n'a pas tourné sur iPhone : à mesurer avec les lignes `[rb-jit]`.

### Gel de la 828 et rendu (section 15 du document d'architecture)

Banc refait pour cette vérification, toujours manuel et non livré :
- cœur Linux AArch64 compilé avec clang, `char` signé et le choix de registres d'Apple (`x23` à la place de `x18`,
  comme `__APPLE__` dans `arm64_emit.cpp`), sous qemu-aarch64, arène memfd vue en RW et en RX ;
- 45 homebrews DS publics qui démarrent (exemples de dsgmLib, dont quatre en 3D, tutoriels libnds, rockwrestler) ;
- variante du cœur avec contrôles de bornes (`-fsanitize=bounds-strict,null`, `_GLIBCXX_ASSERTIONS`) et un contrôle
  des tables du JIT après chaque bloc ;
- cœur x86-64 natif sans SIMD pour les mesures et pour ThreadSanitizer ; horloge figée (`LD_PRELOAD`), car plusieurs
  homebrews tirent leurs nombres aléatoires de l'horloge émulée.

| Vérification | Résultat |
|---|---|
| 828, `jit`, variante contrôlée | Table du JIT écrasée dès le premier homebrew 3D : après le bloc Thumb `STMIA r3!,{r0}` à `0x02020DB0` (boucle de mise à zéro), `jit_page_chunks[0]` vaut zéro ; plantage à la remise à zéro suivante des tables |
| Correctif, `jit`, variante contrôlée, 4 homebrews 3D, état sauvegardé puis rechargé | Aucune écriture hors table, aucun plantage |
| Correctif, `jit` contre `interpreter`, 45 homebrews, 240 images | 44 dernières images identiques, 1 écart de minutage (affichage de texte en cours), aucun plantage |
| Rendu, x86-64 et AArch64, ×1 à ×10, 1 à 4 fils et `auto`, 4 scènes | Images et son identiques à ceux du cœur de la 828 |
| ThreadSanitizer, 4 fils, ×3 | Aucune course nouvelle (reste celle des compteurs d'usage du cache de textures, déjà dans le cœur) |

Temps d'une image de la scène 3D « Galaxy » (dsgmLib), interpréteur, Xeon 2,1 GHz à 4 processeurs virtuels. Ce ne
sont pas des mesures iPhone :

| Résolution interne | Cœur de la 828 (1 fil, réglage livré) | Ce cœur (`auto` : 4 fils) |
|---|---|---|
| ×1 (256×192) | 4,2 ms | 3,8 ms |
| ×3 (768×576) | 8,7 ms | 7,9 ms |
| ×5 (1280×960) | 22,1 ms | 10,9 ms |
| ×10 (2560×1920) | 82,6 ms | 29,5 ms |

Avec 4 fils réglés à la main, le cœur de la 828 mettait 45,4 ms en ×10.

### Suréchantillonnage 3D et mesures (section 16 du document d'architecture)

Ligne du journal du cœur, toutes les 600 images (environ 10 s), temps moyens en millisecondes par image :

```
[rb-perf] desmume frames=600 fps=… res=WxH ss=K threads=N jit=0|1 ms/frame run=… max=… emu=… cpu=… 2d=… 3d=…
          wait=… out=… host=… raster=… resolve=… engA=… engB=… end=… over16=N over33=N
```

- `run` : `retro_run` en entier ; `max` : la plus longue des 600.
- `emu` : `NDS_exec` ; dedans, `2d` (moteurs 2D, attentes de la 3D retirées), `3d` (lancement du rendu 3D sur ce
  fil), `wait` (ce fil attend les fils du rastériseur, moyenne du suréchantillonnage comprise) et `cpu` (le reste :
  CPU émulés et autre matériel).
- `out` : conversion des deux écrans par le frontend ; `host` : appel vidéo de l'hôte (envoi et présentation).
- `raster` : temps de travail cumulé de tous les fils du rastériseur ; `resolve` : moyenne du suréchantillonnage,
  faite bande par bande par ces fils (comptée dans `raster`).
- `engA`, `engB`, `end` : parts de `2d`, les lignes du moteur principal (celui qui compose la 3D), celles du moteur
  secondaire et la fin d'image (agrandissement à la taille interne, post-traitement des écrans).
- `over16`, `over33` : images des 600 dont `retro_run` a dépassé 16,7 ms (une image à 60 Hz manquée) et 33,3 ms.

Banc (x86-64 à 2,1 GHz, 4 processeurs virtuels, interpréteur, scène « Galaxy », `threads=4`) :

| Réglage | fps | run | 2d | wait | out | raster |
|---|---|---|---|---|---|---|
| ×10 | 48,9 | 20,45 | 5,83 | 6,16 | 5,07 | 39,28 |
| ×5 + 3D 2x | 59,5 | 16,80 | 1,86 | 8,93 | 2,73 | 36,46 |
| ×4 + 3D 2x | 78,2 | 12,78 | 1,31 | 6,04 | 2,06 | 25,16 |
| ×5 | 118,1 | 8,46 | 1,71 | 0,95 | 2,44 | 10,95 |

Fidélité, écran du haut à la 400ᵉ image, PSNR par rapport à l'image ×10 réduite par moyenne 2×2 : ×5 + 3D 2x
contre ×5 seul, 42,6 contre 35,6 dB (MarioKart de dsgmLib), 48,0 contre 41,7 dB (MD2), 45,8 contre 45,2 dB (Galaxy).
L'écran 2D est identique au bit près. Avec `disabled`, images et son identiques au cœur de la 829 (cinq réglages,
1 à 4 fils et `auto`, ×1 à ×10) ; en JIT AArch64, mêmes dernières images que l'interpréteur, options basculées en jeu,
état sauvegardé puis rechargé.

### 3D pendant la composition 2D (section 16.5)

DeSmuME lance la 3D à la ligne 262 (fin de la période sans affichage) et le moteur 2D en a besoin à la ligne 0 :
avant ce changement, la 3D ne recouvrait que la sortie du frontend et l'envoi à l'hôte, et le fil d'émulation
attendait le reste. Elle se dessine désormais aussi pendant la composition des lignes 0 à 191.

Banc (mêmes conditions, sans le hachage d'image du banc, `threads=4`, deux séries) :

| Réglage | fps avant | fps après | run avant | run après | wait avant | wait après |
|---|---|---|---|---|---|---|
| ×5 + 3D 2x | 42,0–47,8 | 57,5–65,4 | 20,9–23,8 | 15,3–17,4 | 12,6–13,3 | 7,3–8,9 |
| ×4 + 3D 2x | 58,3–58,4 | 82,5–94,2 | 17,1 | 10,6–12,1 | 9,1–9,3 | 3,6–4,6 |
| ×10 | 31,3–38,7 | 40,5–46,2 | 25,8–32,0 | 21,7–24,7 | 8,2–10,8 | 2,4–2,6 |
| ×5 | 90,6–99,1 | 109,6–124,4 | 10,1–11,0 | 8,0–9,1 | 1,6–2,0 | 0,4 |

Images et son identiques au bit près à ceux du cœur précédent :
- 50 homebrews en ×5 + 3D 2x, sur x86 ;
- 5 homebrews 3D × 4 réglages (×2 à ×10, 3 et 4 fils), plus ×1 ;
- contours et brouillard forcés : 4 homebrews × 3 réglages ;
- état sauvegardé puis rechargé, réglages changés en jeu, remise à zéro, rechargement du jeu ;
- AArch64 sous qemu, JIT et interpréteur, conversion NEON comprise (8 cas).

ThreadSanitizer ne signale que l'écriture concurrente, par plusieurs fils du rastériseur, de compteurs de statistiques
de texture (`TextureStore::ResetCacheAge`, `IncreaseCacheUsageCount`), du code de DeSmuME que ce changement ne
touche pas.

### Capture de la 3D, composition 2D en NEON, mesures (section 16.6)

- **Capture directe de la 3D.** Une ligne capturée avec la 3D seule pour source (`DISPCAPCNT`, source A = 3D)
  attendait toute l'image 3D, puis sa conversion entière en 15 bits : le chemin progressif ne servait pas aux jeux
  qui capturent la 3D (3D sur les deux écrans, effets). Elle attend désormais ses seules bandes et convertit ses
  seules lignes (`RenderFlush16Lines`) ; `RenderFlush` convertit ensuite les lignes restantes.
- **Composition 2D en NEON.** Les voies SSE2 des moteurs 2D de DeSmuME (`GPU.h`, `GPU.cpp` et les quatre aides de
  conversion qu'elles appellent) servent aussi sur AArch64 : `RB_GPU_SSE2`, défini dans `types.h`, les choisit, et
  `utils/rb_sse2neon.h` écrit en NEON les 49 instructions SSE2 qu'elles emploient. Le reste du cœur garde ses voies
  C++ sur AArch64 ; le rastériseur reste celui qui suréchantillonne.
- **Fils du rastériseur** une classe de qualité de service sous le fil d'émulation (`QOS_CLASS_USER_INITIATED`,
  Apple seulement) : quand la 3D se dessine pendant la composition, le fil qui compose garde son cœur.
- **Mesures** ajoutées à la ligne `[rb-perf]` : `r3d` (rendus 3D), `bands` (rendus par bandes), `bwait` (attentes
  bloquantes d'une bande), `cap` et `cap3d` (images avec une capture, et avec une capture directe de la 3D), `ecpu`
  (temps CPU du fil d'émulation par image), `rcpu` (temps CPU des fils du rastériseur par image, à comparer à
  `raster`, leur temps mural), `t3d` (durée murale d'un rendu par bandes, de son départ à sa dernière bande).
- **Pont** : les lignes `[rb-perf]` et `[rb-jit]` du cœur entrent dans `session.log` au fil de l'eau (`core: …`,
  400 au plus par session), même quand l'app est fermée depuis le sélecteur.

Banc x86 (4 processeurs virtuels, deux séries ; les voies SSE2 elles-mêmes, que la couche NEON reproduit) :

| Cas | Avant | Après |
|---|---|---|
| ×5, `engA` (moteur qui compose la 3D), Galaxy | 1,89–1,90 ms | 1,02–1,07 ms |
| ×5, `engA`, MarioKart | 1,54–1,62 ms | 0,98–1,16 ms |
| ×5, i/s, Galaxy | 126,6–128,6 | 143,6–144,2 |
| ×5 + 3D 2x, capture directe de la 3D forcée, i/s, Galaxy | 51,2–56,6 | 59,4–61,0 |
| ×5 + 3D 2x, idem, `wait`, Galaxy | 11,3–12,4 ms | 9,2 ms |

Un écran sans 3D (LargeBackground) ne change pas : les voies vectorielles servent surtout à la composition à la
résolution interne. Trois fils au lieu de quatre sur ce banc de quatre processeurs : 45–47 contre 51–57 i/s (Galaxy),
109–119 contre 126–131 (MarioKart) ; `auto` garde donc un fil par cœur.

Vérifications :
- la couche NEON, instruction par instruction : 281 048 résultats identiques à ceux de la vraie SSE2 (entrées
  aléatoires et limites, tous les décalages de 0 à 255, les 256 valeurs de chaque permutation) ;
- sur x86, composition SSE2 seule contre composition C++ : images et son identiques (4 homebrews, ×1 et ×5) ;
- capture forcée par un code de triche interne (VRAM D en LCDC, `DISPCAPCNT` = 3D seule vers D, puis affichage de
  D) : sur x86, 75 cas identiques au cœur de la 831 (5 homebrews × sans capture, capture, capture affichée × 5
  réglages de ×1 à ×5 + 3D 2x, 1 à 4 fils) ;
- sur AArch64 sous qemu, JIT, composition NEON comprise : 39 cas identiques au cœur de la 831 (10 homebrews 2D en
  ×1 et ×4, 5 homebrews 3D en ×1, ×3 et ×5 + 3D 2x, capture affichée sur 2 homebrews) ;
- le correctif s'applique aux sources épinglées et redonne exactement l'arbre testé.

### 3D asynchrone, image dans la mémoire de l'hôte (section 16.7)

Journal de la 832 (Animal Crossing, iPhone) : ×5 + 3D 2x et ×8 à 59,9 i/s, ×10 à 50,8–52,5 i/s (`run` 18,8–19,4 ms,
`max` 41–48 ms, `over33` 30–33). Le jeu dessine une image 3D sur trois (`r3d` 200 pour 600 images) et n'en capture
aucune (`cap` 0) ; chaque rendu dure 29 ms (`t3d`), et l'image qui l'attend dépasse 33 ms. S'y ajoutent `wait`
3,3 ms, `2d` 8,1 ms, `out` 1,3 ms et `host` 2,9 ms (copie des deux écrans dans la texture par le processeur).

- **3D asynchrone** (`desmume_rb_3d_async`). `SoftRasterizerRenderer` a deux tampons de couleur de la taille de
  sortie : celui du moteur principal et un second, alloué au premier rendu asynchrone. `BeginRender` choisit où
  dessiner : `auto` (défaut), après un rendu de plus de 8 ms, pour 120 rendus au moins ; `enabled`, tout rendu des
  fils ; sinon le tampon affiché, comme avant. À la première ligne de chaque image, `BeginFrame3D` termine le rendu
  s'il est fini et l'affiche ; sinon, l'image entière montre le dernier rendu terminé (`GetFramebuffer()`), sans
  rien attendre. Le rendu continue au-delà de la fin de l'image ; il se termine avant le suivant
  (`gfx3d_VBlankEndSignal`) ou avant que le jeu remplace ses listes (`gfx3d_doFlush`). Une capture d'écran lit la 3D
  de sa propre image : dès sa ligne, l'image attend le rendu en cours, et rien n'est asynchrone pendant les
  60 images suivantes. Jamais en sortie 24 bits. États sauvegardés : la dernière image 3D, comme avant
  (`ShowLatestRender`).
- **Image dans la mémoire de l'hôte.** Les deux écrans sont convertis en RGB565 directement dans la mémoire que
  l'hôte donne (`RETRO_ENVIRONMENT_GET_CURRENT_SOFTWARE_FRAMEBUFFER`) quand la disposition couvre toute l'image
  (sans écart, hors hybride) ; sinon dans `screen_buf`, comme avant. RewindBox donne un tampon Metal partagé, que le
  GPU recopie dans la texture de l'image dans le lot de commandes qui l'affiche : plus de copie de 20 Mo par image
  (×10) sur le fil d'émulation.
- **Mesures** ajoutées : `defer` (images qui ont montré le rendu précédent pendant que le nouveau se dessinait) et
  `direct` (images écrites dans la mémoire de l'hôte ; `host` compte alors aussi la réponse de l'hôte).

Banc x86 (4 processeurs virtuels, interpréteur, composition 2D en C++, scène « Galaxy » qui dessine la 3D à
chaque image, ×10, 4 fils, images 601 à 1 200 de chaque course) :

| Cœur | i/s | `run` (ms) | `wait` (ms) | `over33` |
|---|---|---|---|---|
| 832 | 31,7 | 31,1 | 3,1 | 162 |
| ce cœur, `disabled` | 29,7–31,6 | 31,1–33,2 | 2,8–4,0 | 143–216 |
| ce cœur, `auto` | 33,0–34,0 | 29,1–29,9 | 1,0–1,4 | 85–117 |

Ce banc est limité par le fil d'émulation (composition 2D et sortie en C++, 21 ms par image), et la scène redessine
la 3D à chaque image : la 3D asynchrone n'y retire que l'attente. Une course du 832 où tout le banc ralentissait
(18,5 i/s) est écartée. Sur l'iPhone en ×10, c'est le rendu d'Animal Crossing (29 ms, une image sur trois) qui
retient l'image ; rien n'y est encore mesuré. L'image dans la mémoire de l'hôte ne se mesure pas sur ce banc (il n'a
pas de GPU) : son gain attendu est le `host` de la 832, 2,9 ms par image en ×10.

Vérifications :
- `disabled` : images et son identiques au cœur de la 832, sur x86 (30 cas : 5 homebrews 3D × ×1, ×4 et ×5 + 3D 2x,
  avec et sans capture forcée) et sur AArch64 sous qemu avec le JIT (32 cas : 4 homebrews 3D en ×1 et ×5 + 3D 2x,
  avec et sans capture forcée, avec et sans image dans la mémoire du banc) ;
- `auto` et `enabled` : son identique dans tous les cas (la logique du jeu ne change pas) ; images différentes à
  partir de ×4, où la 3D s'affiche plus tard, et identiques en ×1 (rendu sur le fil d'émulation) ;
- avec une capture forcée (VRAM D en LCDC, capture de la 3D vers D, puis affichage de D), `auto` et `enabled`
  donnent les images de la 832, au bit près (x86 : 30 cas ; AArch64 avec le JIT : 16 cas) : la capture coupe bien la
  3D asynchrone ;
- chaque image d'une course asynchrone (`enabled`, ×4, 300 images, Galaxy, MD2, Basic3D) se retrouve telle quelle
  dans la course synchrone, au même rang ou une image plus tôt : jamais de 3D à moitié dessinée ni de déchirure ;
- image dans la mémoire de l'hôte : avec un banc qui donne deux tampons remplis d'un motif à chaque image, mêmes
  images que sans (×1, ×4 et ×5 + 3D 2x, Galaxy et MarioKart, x86 ; 4 homebrews en ×1 et ×5 + 3D 2x, AArch64
  avec le JIT), 200 images sur 200 écrites dans ces tampons ;
- ThreadSanitizer, 4 fils, ×4 et ×5 + 3D 2x, `enabled` avec un état sauvegardé puis rechargé en cours de rendu,
  passage `enabled` → `disabled` → `enabled` en jeu, capture forcée : aucune course nouvelle (restent les compteurs
  d'usage du cache de textures, déjà dans le cœur) ;
- le correctif s'applique aux sources épinglées et redonne exactement l'arbre testé.

### Composition par colonnes, rastériseur allégé (section 16.8)

Journal de la 835 (Animal Crossing, iPhone, ×10) : 51,9 i/s, 48 au plus bas selon le mainteneur. `wait` 0,00
(la 3D asynchrone agit : `defer` 277 sur 600) et `host` 1,47 ms (contre 2,9 dans la 832) ; mais `engA` 12,06 ms
contre 7,0–7,4 dans la 832, `run` 18,73 ms, `over33` 73. Le rendu (`t3d` 32,9 ms, une image sur trois) tourne
désormais pendant la composition 2D de deux images sur trois.

- **Composition par colonnes.** `_CompositeLineDeferred` passe, quand une ligne native a plusieurs lignes agrandies
  d'un nombre entier de colonnes de 16 pixels, par `_RbCompositeCustomColumns` : masque (fenêtre, index) et source
  lus une fois par colonne, composition dans les `renderCount` lignes par `_PixelComposite16_SSE2`, inchangée. Les
  lignes de sprites partielles passent par `_RbCompositeSpriteColumns` : ligne de sprites agrandie une fois par
  ligne (couleur, alpha, mode), masque des pixels de la priorité, colonnes du premier au dernier de ces pixels. Sur
  AArch64, les tests « aucun » et « tous » du masque sont un `vmaxvq_u8` ou un `vminvq_u8`.
- **Couche 3D en NEON** dans `RenderLine_Layer3D` (copie simple, 15 bits, sans fenêtre, sans décalage horizontal) ;
  l'état laissé (`xCustom`, pointeurs) est celui de la boucle SSE2 après les mêmes pixels.
- **Rastériseur** : accesseurs en ligne, `RbFragmentTargets` par ligne de balayage, blanc sans garde (désassemblage
  AArch64 de `_runscanlines` : plus aucun appel ni chargement acquis dans la boucle des pixels, plus de relecture
  des adresses des tampons d'attributs).
- **`desmume_rb_raster_cores`** (`performance` par défaut, `efficiency`) et mesures `l3d`, `lbg`, `lobj` (parts de
  `engA` : couche 3D, couches BG, couche des sprites), `engAd`/`runD` (images où le rendu tournait pendant la
  composition, `defer`) contre `engAn`/`runN` (les autres), `rqos` (0 performance, 1 efficiency).

Vérifications :
- AArch64 sous qemu (2D en NEON, rastériseur scalaire, JIT, 3D synchrone), 6 homebrews 3D × 4 variantes de
  registres écrites à chaque image (aucune ; BG1-3 et sprites mélangés sur la 3D placée en dernière priorité ;
  fenêtre 0 avec mélange ; luminosité augmentée), ×3 : images et son identiques au cœur de la 835 dans les 24 cas ;
- x86 (2D par la voie SSE2, rastériseur scalaire comme sur l'iPhone, 3D synchrone) : 23 homebrews (tous les
  exemples dsgmLib, snakegl, rockwrestler) × ×10 et ×3 × 5 variantes (les quatre ci-dessus et la luminosité
  diminuée sur BG0, BG1 et les sprites) : images et son identiques au cœur de la 835 dans les 230 cas.

Banc x86 (4 processeurs virtuels, interpréteur, ×10, 3 fils, images 601 à 1 200, deux courses par cœur) :

| Scène | Cœur | i/s | `rcpu` (ms/image) | `t3d` (ms) | `engA` (ms) |
|---|---|---|---|---|---|
| MarioKart (dsgmLib) | 835 | 65,0–65,7 | 24,8–25,0 | 8,9 | 6,5 |
| MarioKart (dsgmLib) | ce cœur | 62,7–65,2 | 22,3–23,0 | 8,0–8,2 | 6,5–6,8 |
| Galaxy | 835 | 37,9–40,2 | 57,7–61,1 | 21,2–22,4 | 6,3–6,6 |
| Galaxy | ce cœur | 41,3–43,7 | 51,7–52,7 | 19,0–20,0 | 6,2–6,6 |

Le rastériseur demande 8 à 15 % de temps CPU en moins. `engA` ne bouge pas sur ces scènes : la couche 3D en fait
presque tout (`l3d` 6,0–6,4 ms) et la voie NEON ne se mesure pas sur ce banc x86 ; les couches BG et les sprites y
pèsent 0,15 ms. Rien n'est mesuré sur l'iPhone.

## Haute résolution native ×10 — quatrième série (29 novembre 2026)

Journal Suikoden Tierkreis du 24/11, iPhone A18 Pro : ×9 (2304×1728), moteur logiciel, 6 fils, JIT actif sans vidage ni échec. La dernière fenêtre de 600 images atteint 46,1 i/s, run 21,25 ms, 2d 15,35 ms, l3d 12,60 ms, rcpu 60,70 ms et t3d 27,06 ms ; thermique 1 depuis 94,8 s. Le cache JIT occupait 11,93 Mo sur 64 Mio, la sortie était directe (600/600) ; pas de mesure ×10 dans ce journal.

- Sur AArch64, pour la copie simple 3D → 2D en RGB555, sans fenêtre, décalage ni capture, aux facteurs entiers ×7 à ×10, un cache de lignes converties est réutilisable uniquement pour une génération de tampon 3D immuable. Chaque pixel transparent vaut zéro, les autres gardent leur bit de présence et leurs 15 bits de couleur. Le masque et les identifiants de couche de la destination restent recalculés ; aucun effet ni capture n'est mis en cache. Les tampons encore dessinés reviennent à la voie normale. Invalidation à chaque nouvelle écriture du tampon (rendu, reset, resize, état de sauvegarde) ; mémoire supplémentaire maximale 9,83 Mo à ×10, allouée à la demande, libérée au resize et à la destruction. (Retiré par la sixième série : Suikoden ne prend jamais ce mode.)
- Le rastériseur calcule les modulations et décalques ARM64 par les expressions entières exactes des tables d'origine, conserve les mêmes arrondis et réduit les lectures dépendantes du cache. Les inverses exacts des dimensions de texture (puissances de deux) sont calculés une fois par texture ; la division de perspective du Z-buffer n'est requise qu'après le rejet profondeur/ombre. W-buffer, profondeur, alpha et mélange restent inchangés.
- Les fenêtres de mesure redémarrent lors d'un changement de résolution ou de suréchantillonnage. Les compteurs `packed_hit` et `packed_fill` (retirés avec le cache par la sixième série) mesuraient les lignes réutilisées et converties ; comparer `l3d`, `rcpu`, `t3d`, `run` et `over33` à résolution et scène égales.

Vérification des sources : empreintes des fichiers amont et du patch précédent, reconstruction des contextes et réapplication du nouveau patch vérifiées. La compilation iOS, les images de référence et le ×10 physique stable restent à vérifier ; aucun gain en FPS annoncé.

## Metal 3D — premier backend expérimental iOS ARM64 (29 novembre 2026)

Le fork libretro 95b4d798 ne contient pas le moteur OpenGL ES 3 du DeSmuME récent ; celui-ci dérive de classes et interfaces différentes. RewindBox ajoute une voie de rastérisation native Metal compute plutôt que d'importer directement un renderer incompatible.

- Les listes de polygones, le clipping et les interpolants de lignes proviennent du rastériseur existant. Les spans sont regroupés par tuiles horizontales de 32 pixels dans l'ordre des polygones. Un thread Metal par pixel effectue les tests de profondeur Z, les modes modulation/décalque, les lectures et répétitions de textures et le mélange alpha. Le résultat RGB6665 complet est copié dans le tampon 3D existant ; le rendu 2D et les captures continuent d'utiliser ce tampon.
- Seules les scènes compatibles en ×7 à ×10, avec effacement uniforme et sans suréchantillonnage, sont candidates. Ombres, toon, fog, edge marking, W-buffer, clear image, texture scaling et texture sampling hack restent sur le CPU. Budgets bornés : 48 Mio de spans, 16 Mio de texels, au plus 96 spans par tuile ; refus d'une allocation, erreur Metal ou valeurs numériques non supportées reviennent au CPU.
- Option de cœur `desmume_rb_metal_3d` (Metal 3D Experimental, désactivée par défaut en attente de vérification physique). En `auto`, deux candidats ne modifient pas l'image visible ; le CPU dessine les images de référence. Le premier vérifie les pixels et amorce shaders et tampons, sans critère de temps à froid. Adoption uniquement si les deux comparaisons byte à byte sont égales et si le second coût Metal total est inférieur à 6 ms et à 75 % du temps mural du CPU parallèle. Si un rendu adopté dépasse 8 ms, les rendus suivants reviennent au CPU. Un changement de taille ou reset invalide la décision. Ce test ponctuel n'est pas une preuve de parité pour toutes les scènes.
- Les compteurs `metal_attempt`, `metal_ok`, `metal_frames`, `metal_reject`, `metal_ms` permettent de distinguer essai, validation, vrai rendu Metal, refus et coût total. La première version attend la fin de la commande Metal avant de rendre le tampon au moteur 2D ; une synchronisation asynchrone reste une amélioration à mesurer.

Vérification : empreintes des fichiers amont et reconstruction/réapplication du patch contrôlées. Compilation iOS et exécution du shader, couverture des jeux et comparaison ×10 non encore démontrées. Aucun gain de FPS annoncé.

## Couche 3D en NEON pour tous les modes — cinquième série (29 novembre 2026)

Journal Suikoden Tierkreis du 29/11 (iOS 27.0, A18 Pro, ×10 = 2560×1920 par écran, 6 fils, JIT actif sans vidage
ni échec, 11,15 Mio de cache sur 64) : scènes chargées à 52,9–56,0 i/s, `run` 16,31–18,51 ms, `2d` 11,07–13,27 ms,
`l3d` 9,60–11,53 ms (la composition de la couche 3D : 9,64 sur 10,62 et 11,53 sur 12,36 ms de `engA`), `engAd`
14,5–17,4 ms contre `engAn` 5,2–5,4 ms, `runD` 21,2–24,0 ms. Les fenêtres sans 3D (`r3d` 0) tiennent 59,9–60,1 i/s.
`packed_hit` et `packed_fill` restent à 0 dans tout le journal, `metal_*` aussi.

- **Pourquoi le cache `packed` ne sert pas.** La voie NEON de la quatrième série (et son cache) ne couvre que la
  copie simple sans fenêtre. Le moteur 2D ne la choisit que si aucune couche n'est seconde cible de mélange
  (`BLDCNT`, `dstAnyBlendEnable`) et que BG0 ne prend pas d'effet de couleur ; sinon la couche 3D passe par le mode
  par pixel (`GPUCompositorMode_Unknown`), avec fenêtre ou luminosité par d'autres modes. Ce jeu ne prend jamais la
  copie simple (aucune ligne remplie, alors que la 3D asynchrone rend le jeton valide et qu'aucune capture n'a
  lieu dans ces fenêtres). Ces modes passaient par la voie SSE2 traduite en NEON (`rb_sse2neon.h`) : environ
  200 instructions par bloc de 16 pixels dans le mode par pixel (estimation sur le code, non mesurée).
- **Pourquoi Metal ne sert pas.** `desmume_rb_metal_3d` vaut `disabled` par défaut : `_TryMetalGeometry` sort avant
  tout compteur. Activé, il refuse aussi brouillard, contours, image d'effacement, W-buffer, toon et ombres, et
  sa première version tourne sur le fil d'émulation (collecte des segments, attente de la commande Metal, copie
  de 19,7 Mo) : elle n'allège pas la composition, le vrai goulot de ce journal. Aucune activation par défaut.

Changements (`GPU.cpp`, `utils/rb_perf.h`, `frontend/libretro/libretro.cpp`) :

- **Couche 3D en NEON pour les autres modes** (`RbCompose3DLineNEON`) : copie avec fenêtre, luminosité ±, mode par
  pixel avec et sans fenêtre, sortie 15 bits, sans décalage horizontal. Chaque pixel reçoit ce qu'écrit la voie
  SSE2 : passage si alpha ≠ 0 (et fenêtre), couleur `((r & 0x3E) >> 1) | ((g & 0x3E) << 4) | ((b & 0x3E) << 9)`,
  mélange 3D `(src6 × (a + 1) + dst5 × 2 × (31 − a)) >> 6` là où la couche dessous est seconde cible (autre que
  BG0), sinon l'effet de luminosité que `BLDCNT` et la fenêtre activent, puis le bit 15 et l'identifiant de BG0.
  Les cibles de mélange sont lues par `vqtbl1q_u8` dans une table de 16 octets. Un pixel opaque (alpha 31, le
  rastériseur écrit du RGBA6665) donne la même couleur mélangée ou non : un bloc dont tous les pixels passants
  sont opaques ne fait aucun calcul de mélange. Environ 40 instructions par bloc opaque (estimation).
- **Élargissement et composition en une passe** (`FUSED`) : une ligne encore à la taille native que la 3D va couvrir
  par ces modes est élargie une seule fois dans une ligne de travail (`rbFuseColor`, `rbFuseLayerID`, 12 Kio
  statiques), au lieu de chacune des dix lignes de son bloc, puis chaque pixel du bloc est écrit une fois avec ce
  que l'élargissement puis la composition y auraient laissé. En ×10 : 14,7 Mo par image écrits puis relus en
  moins. Le reste de `_TransitionLineNativeToCustom` (fin du nettoyage asynchrone, ligne marquée non native) est
  fait dans le même ordre ; la copie simple sans fenêtre (cache `packed`) et le cas « fond seul » restent tels quels.
- **Élargissement natif → taille interne en NEON** (`CopyLineExpand`) : aux échelles ×5 à ×10, seule la voie SSSE3
  était vectorielle ; AArch64 copiait pixel par pixel. La même voie en `vqtbl1q_u8` (le `pshufb` d'index < 16 de
  ces tables) élargit les lignes avant la 3D, les tables de fenêtres, la composition différée des BG et, en fin
  d'image, l'écran resté natif (`end`).
- **Écran resté natif converti directement** (`libretro.cpp`, `SwapScreenNative`) : en 16 bits, hors disposition
  hybride et à échelle entière, un écran entièrement dessiné à la taille native (souvent l'écran 2D du bas) n'est
  plus agrandi dans le tampon personnalisé en fin d'image (`SetWillAutoResolveToCustomBuffer(false)`) : la sortie le
  convertit depuis son tampon 256×192 (même conversion 555 → 565), répète chaque pixel et chaque ligne, et écrit
  les mêmes pixels. En ×10 : 9,8 Mo écrits en fin d'image et 9,8 Mo relus par la sortie en moins. Les écrans
  agrandis, les dispositions hybrides, le 32 bits et OpenGL gardent l'agrandissement d'avant ; l'état sauvegardé
  lit déjà le tampon natif d'un écran non agrandi.
- **Mesures** ajoutées en fin de ligne `[rb-perf]` : `l3dmode=a/b/c/d/e/f` (lignes natives par voie : copie simple
  — cache packed —, copie avec fenêtre, luminosité, mode par pixel, mode par pixel avec fenêtre, voie SSE2/C++ :
  autre format ou décalage horizontal), `l3dblend` (blocs de 16 pixels qui ont demandé le mélange 3D) et
  `l3dfused` (lignes élargies et composées en une passe), `p50`, `p95` et `p99` de `run` sur les images de la
  fenêtre, et `native` (écrans convertis directement depuis la taille native). `REWINDBOX_PERF_FRAMES` (600 par
  défaut) peut être redéfini à la compilation pour un banc.

Vérification (banc manuel non livré, AGENTS) : cœur de la série précédente (correctif de `70aa2881`) et nouveau
cœur compilés à l'identique pour Linux AArch64 et exécutés sous qemu-aarch64, interpréteur, 3D synchrone ; ROM DS
écrite pour l'occasion (C nu ARMv5) qui change à chaque image la 3D (alpha, textures des sept formats, toon et
surbrillance, ombres, brouillard, contours, fil de fer, W-buffer, perspective, alpha d'effacement) et la 2D autour
(priorités, cibles de mélange, EVA/EVB/EVY, fenêtres avec et sans effets, décalage de BG0, sprites des quatre modes,
luminosité maîtresse, captures, changements en milieu d'image, écrans inversés) ; canaux PSG et bruit sur l'ARM7.

| Réglage (arbre final, GCC sauf mention) | Images | Résultat |
|---|---|---|
| ×1, 4 fils, mémoire de l'hôte | 200 | images et son identiques |
| ×2, 2 fils ; ×3, 3 fils et mémoire de l'hôte | 96 ; 160 | identiques |
| ×4 + 3D 2x, mémoire de l'hôte | 64 | identiques |
| ×5, état sauvegardé (image 50) puis rechargé (image 90), mémoire de l'hôte | 120 | identiques |
| ×7, mémoire de l'hôte (cache packed actif) | 96 | identiques |
| ×10, 6 fils, mémoire de l'hôte | 48 | identiques |
| clang (comme iOS) : ×2 1 fil, ×8, ×10 6 fils (mémoire de l'hôte à ×8 et ×10) | 160, 64, 40 | identiques |
| x86-64 (voies SSE2 inchangées, conversion native sans NEON), ×4, mémoire de l'hôte | 300 | identiques |

Le rendu logiciel sort toujours en 15 bits (`desmume_color_depth` ne s'applique qu'au mode OpenGL, absent du build
iOS) : hors décalage horizontal de BG0, la couche 3D passe donc toujours par une voie NEON. Les six voies de
`l3dmode` sont toutes empruntées par la ROM (par exemple ×3 : 253/658/66/1997/1354/1816 lignes,
84 620 blocs mélangés, 3 092 lignes fusionnées et 32 écrans natifs convertis directement sur 32 images). Avant
l'ajout de la conversion directe, une série équivalente (×1 à ×10, clang ×4) avait déjà donné des images
identiques pour la composition seule. Temps sous qemu, à titre indicatif seulement (qemu
émule mal NEON et la mémoire ; ce n'est pas une mesure iPhone) : ×10 `l3d` 116 → 90 ms et `engA` 175 → 123 ms ;
×7 `l3d` 54–59 → 34–36 ms et `engA` 102–111 → 56–70 ms. Compilation iOS (Xcode 26.3, `platform=ios-arm64`,
contrôles d'empreintes, d'exports, d'imports interdits et de chaînes attendues) : [run 46282407577](https://github.com/TarbleFR/RewindBox/actions/runs/46282407577)
pour `a1eeb086` (`desmume` `7d3bd1ea…`, 4 937 128 octets) et [run 46283873570](https://github.com/TarbleFR/RewindBox/actions/runs/46283873570)
pour `93baaef2` (`desmume` `77820235…`, 4 937 136 octets, artefact privé `LibretroCores-93baaef2…`), réussies. Non
vérifié : rendu sur iPhone, 3D asynchrone (non déterministe sur ce banc). Aucun gain de FPS n'est annoncé : à
mesurer.

Protocole physique proposé (même sauvegarde, même parcours, sans pause menu ni changement de résolution dans les
fenêtres, cache JIT chaud) : trois fenêtres de 600 images en scène 3D chargée de Suikoden Tierkreis à ×8, ×9 et
×10, puis deux autres jeux 3D (un qui dessine la 3D à chaque image, un avec captures) ; relever `fps`, `run`,
`max`, `over16`, `over33`, `l3d`, `engAd`/`engAn`, `runD`/`runN`, `l3dmode`, `l3dblend`, `l3dfused`, `t3d`, `rcpu`,
`p50`/`p95`/`p99`, l'état thermique et le son ; comparer `desmume_rb_raster_cores` `performance` et `efficiency` à ×10 sur la même
scène. Repli : l'IPA précédente.

## Réutilisation exacte des lignes composées — sixième série (29 novembre 2026)

Journal Suikoden Tierkreis de l'IPA privée 855 (série 5 ; A18 Pro, ×10 = 2560×1920 par écran, 6 fils, JIT actif) :
trois fenêtres de 600 images à 34,4 (démarrage), 55,3 et 53,2 i/s ; `run` 16,31–18,33 ms, `p50` 16,61–16,65,
`p95` 28,75–38,50, `p99` 36,92–42,18 ms, `over16` 274–290 et `over33` 19–64 sur 600. La série 5 a ramené `engAn`
à 2,08–2,32 ms (5,2–5,4 avant), mais `engAd` reste à 11,46–13,99 ms et `runD` à 20,13–23,56 ms contre `runN`
12,88–13,21 ms : les images différées (`defer` 283–297 pour 266–289 rendus, `r3d` : 3D à 30 i/s, une image
différée par rendu) composent la même couche 3D cinq à six fois plus lentement, pendant que les fils du
rastériseur dessinent le rendu suivant. `l3dmode` 0/0/0/115200/0/0 : chacune des 192 lignes passe par le mode par
pixel sans fenêtre ; `l3dblend` 0 ; `l3dfused` 0 hors de la première fenêtre (6 144) : la 3D recouvre le fond
seul ; `lbg` 0,00 (aucun BG composé), `lobj` 0,05–0,59 ms (des sprites au-dessus de la 3D). `host` 4,17–4,54 ms
est surtout de l'attente (`ecpu` ≈ `run` − `host`) ; `raster` 58,2–60,9 contre `rcpu` 46,6–47,4 ms : les fils du
rastériseur attendent un cœur 11 à 14 ms par image. **État thermique 2 de l'ouverture à +46,8 s, puis 1 : les
trois fenêtres sont prises sous limitation thermique.** Ce journal ne contient pas de mesure ×8.

Dans un jeu qui dessine sa 3D une image sur deux, l'image différée montre le même rendu 3D que l'image précédente
(le rendu en cours va dans l'autre tampon ; le tampon montré et son jeton ne changent pas). Si la 2D autour n'a
pas changé non plus, cette image réécrit exactement les mêmes pixels. Changements (`GPU.cpp`, `utils/rb_perf.h`,
`rasterize.cpp`, `frontend/libretro/libretro.cpp`) :

- **Réutilisation exacte des lignes** (`RbLine3DRecord`). Quand le moteur principal compose la 3D d'une ligne
  native par `RbCompose3DLineNEON` (sortie 15 bits, sans décalage horizontal, sans fenêtre, affichage normal, sans
  capture sur la ligne, rendu 3D terminé et immuable : jeton non nul), il note ce que la composition a lu : jeton,
  adresses du bloc, mode et paramètres (table des cibles de mélange, EVY, luminosité), le dessous (couleur du
  fond, ou les 256 couleurs et identifiants de couche de la ligne native) et, si seuls des sprites suivent la 3D
  sur la ligne (aucun BG après elle, aucun sprite lu dans la VRAM agrandie d'une capture), chaque pixel de sprite
  composé (colonne, couleur, alpha, mode, priorité) avec l'état de mélange (effet de `BLDCNT`, EVA, EVB, EVY,
  sources et cibles). À l'image suivante, une ligne dont la note de l'image précédente (jamais plus ancienne)
  concorde en tout, et dont rien n'a réécrit le bloc depuis — pas de nettoyage asynchrone dans l'image, pas de
  réallocation, reset, chargement d'état, effacement, échange d'écrans ni post-traitement (luminosité maîtresse,
  écran éteint) —, est laissée telle quelle : ni la 3D ni les sprites ne sont recomposés. Deux jeux de 192 notes
  (parité de l'image), environ 0,8 Mo statiques, sans copie par ligne. Un jeu à 30 i/s ne recompose, dans l'image
  différée (celle que les fils du rastériseur ralentissent), que les lignes qui ont changé.
- **Fond seul en une passe** (`RB_UNDER_BACKDROP`). Une ligne native où la 3D est la première couche (dans ce
  journal, toutes) n'est plus remplie du fond par le fil de nettoyage asynchrone ou un `memset` avant d'être
  recomposée : le noyau écrit en une passe le fond là où la 3D ne passe pas, la 3D (ou son mélange avec le fond)
  ailleurs, identifiants de couche compris. Ces lignes ne comptent plus pour lancer le nettoyage asynchrone de
  l'image suivante (`_asyncClearTransitionedLineFromBackdropCount`) : dans une telle scène, le fil de nettoyage
  n'écrit plus 9,8 Mo par image à ×10 que la composition écrasait (estimation sur le code, non mesurée). Si une
  autre voie lance le nettoyage, une ligne sur le fond attend qu'il l'ait passée, comme avant.
- **Copie simple par la même voie.** La copie sans fenêtre passe elle aussi par `RbCompose3DLineNEON` et ses deux
  voies fusionnées ; la copie NEON directe et le cache `packed` de la quatrième série sont retirés (`packed_hit` et
  `packed_fill` à 0 dans les deux journaux Suikoden : le jeu ne prend jamais ce mode), avec leur tampon de 9,83 Mo
  à ×10 et ces deux champs de `[rb-perf]`.
- **Mesures** : `l3dreuse` (lignes laissées telles que l'image précédente les a composées), `l3dreuseobj` (celles
  dont les sprites ont été laissés aussi), `l3dbackdrop` (lignes sur le fond composées en une passe), `fbwait` (la
  réponse de l'hôte à `GET_CURRENT_SOFTWARE_FRAMEBUFFER`, partie de `host` : attente que le GPU rende la mémoire),
  `hostD`/`hostN` (`host` des images différées et des autres), `ecpuD`/`ecpuN` (lignes du fil d'émulation par
  numéro de CPU, `pthread_cpu_number_np`, dans les images différées et les autres), `rcpus` (tranches des fils du
  rastériseur par numéro de CPU) et, une fois, `[rb-perf] desmume cores performance=… efficiency=…`
  (`hw.perflevel0`, `hw.perflevel1`). Ils diront si, dans les images différées, le fil d'émulation quitte les cœurs
  performants : hypothèse à vérifier, la composition y est cinq à six fois plus lente sans que le fil attende un
  cœur.

Vérification (banc manuel non livré, AGENTS ; qemu-aarch64, interpréteur, mémoire de l'hôte) : cœur de référence
compilé depuis le correctif de `70aa2881` (avant les séries 5 et 6), ROM de banc de la série 5 complétée de deux
phases fixes de 16 images (même 2D, 3D une image sur deux ou sur trois, fond qui change, BLDY, luminosité maîtresse,
sans fenêtre et un sprite qui bouge dans la seconde). La 3D asynchrone réelle dépend du temps ; pour la vérifier,
une copie du banc (jamais livrée) diffère chaque rendu d'exactement une image, et le cœur avec réutilisation est
comparé au même cœur sans (variante de ROM sans capture, l'asynchrone étant refusé 60 images après une capture).

| Réglage (logique GPU de l'arbre final ; ×3 refait sur l'arbre final, compteurs compris) | Images | Résultat |
|---|---|---|
| ×1, 3 fils, 3D synchrone | 192 | images et son identiques à la référence |
| ×2 + 3D 2x ; ×3 | 192 ; 192 | identiques ; 584, 8 et 783 lignes réutilisées par fenêtre de 32 images, dont 424 avec sprites |
| ×2, état sauvegardé (image 70) puis rechargé (75) | 120 | identiques ; 392 lignes réutilisées |
| ×10 (2560×1920), 3D synchrone | 96 | identiques ; 584 lignes réutilisées |
| clang (comme iOS), ×3 | 192 | identiques ; mêmes réutilisations |
| x86-64 (sans NEON : aucune réutilisation), ×3 | 192 | identiques |
| 3D différée d'une image, avec contre sans réutilisation, ×3 ; ×10 (même logique GPU, compteurs de placement en moins) | 192 ; 96 | identiques ; 1 152, 192 et 1 323 lignes réutilisées par fenêtre (727 avec sprites) à ×3, 1 152 à ×10 |

Temps sous qemu, à titre indicatif seulement (ce n'est pas une mesure iPhone) : à ×10 différé, sur la fenêtre où
1 152 lignes sur 6 144 sont réutilisées, `l3d` 43,1 → 39,3 ms. Non vérifié : rendu et gain sur iPhone, part de
lignes réutilisables dans Suikoden (sprites animés à chaque image, fondus), jeux qui dessinent leur 3D à chaque
image (aucune ligne réutilisable : le coût de leurs images différées ne change pas). Aucun gain de FPS n'est
annoncé. Compilation iOS (Xcode 26.3, `platform=ios-arm64`, contrôles d'empreintes, d'exports, d'imports interdits
et de chaînes attendues) : [run 46315840790](https://github.com/TarbleFR/RewindBox/actions/runs/46315840790) pour
`49712f63` (`desmume` `8d7b9236…`, 4 970 216 octets, artefact privé `LibretroCores-49712f63…`), réussie ; aucune IPA.

Protocole physique proposé : téléphone refroidi (état thermique 0 au lancement ; le journal le note), même
sauvegarde et même parcours, sans pause menu ni changement de résolution dans les fenêtres, cache JIT chaud.
1. Suikoden Tierkreis à ×10, options par défaut : trois fenêtres de 600 images en scène 3D chargée ; relever `fps`,
   `run`, `p50`/`p95`/`p99`, `over16`, `over33`, `engAd`/`engAn`, `runD`/`runN`, `l3dreuse`/`l3dreuseobj` (attendus
   non nuls dans les images différées), `l3dbackdrop`, `l3dmode`, `hostD`/`hostN`, `fbwait`, `ecpuD`/`ecpuN`/`rcpus`
   et la ligne `cores`, `t3d`, `raster`/`rcpu`, l'état thermique et le son.
2. Même scène avec `desmume_rb_raster_cores=efficiency`.
3. ×8 et ×9 sur la même scène, puis un jeu qui dessine sa 3D à chaque image et un jeu avec captures.
4. À l'œil : sprites qui bougent sur la 3D, menus, fondus (luminosité maîtresse), échange d'écrans, chargement
   d'état ; aucun pixel figé. Repli : l'IPA 855.

## Rastériseur par quatre fragments, rendu découplé — septième série (30 novembre 2026)

Journal Suikoden Tierkreis de l'IPA privée 857 (série 6 ; iOS 27.0, A18 Pro, ×10 = 2560×1920 par écran, 6 fils, JIT
actif sans vidage ni échec, 16,7 Mo de cache sur 64) ; retour du mainteneur : « aucune évolution notable ».
**État thermique 2 dès l'ouverture** (seuls relevés : 0 s et 2,3 s) ; empreinte mémoire 424 Mo avant le cœur, 948 Mo
deux secondes après.

- **La série 6 a agi sur ce qu'elle visait, pas sur le débit.** `engAd` 1,79–2,52 ms (11,5–14,0 dans la 855),
  `engA` 1,0–2,5 ms, `l3dbackdrop` 57 000–84 000 et `l3dreuse` 32 000–58 000 lignes par fenêtre. Les cinq fenêtres
  chargées restent à 49,7–57,4 i/s (`run` 14,7–20,0 ms, `p95` 24,0–31,7, `p99` 26,0–35,7 ms, `over16` 188–404 sur 600).
- **Le rastériseur est le goulot.** `rcpu` 64,3–79,1 ms par image pour 255–300 rendus par fenêtre : 130 à 160 ms de
  temps CPU par rendu, `t3d` 27,2–35,9 ms de bout en bout. Le jeu échange ses listes une image sur deux : le rendu
  lancé à la ligne 214 (`desmume_advanced_timing`, réglage par défaut) est attendu par `gfx3d_doFlush` à la
  ligne 192 de l'image où le jeu échange de nouveau, soit 504 lignes (32,0 ms) plus tard. Un rendu plus long retient le fil d'émulation : `wait` 2,2–3,3 ms par image.
- **Le fil d'émulation est ralenti pendant les rendus.** `cpu` 6,6–9,8 ms dans les fenêtres chargées contre 1,7–2,8
  dans les fenêtres légères, `ecpu` 7,4–11,9 contre 6,0–6,7 ms ; `rcpus` répartit les tranches du rastériseur à
  parts égales sur les six cœurs, dont les deux cœurs performants où `ecpuD` place le fil d'émulation (96 à 98 % de
  ses lignes). `raster` − `rcpu` : 9 à 16 ms par image pendant lesquelles un fil du rastériseur attend un cœur. Le journal
  ne dit pas quelle part de ce `cpu` vient du jeu lui-même (plus de géométrie dans ces scènes).
- **Une attente hors des moteurs 2D.** `2d` + `wait` − `engA` − `engB` − `end` vaut 1,2–3,4 ms dans les fenêtres
  chargées et 0,03–0,04 ms dans les légères. Ce journal ne sépare pas ce qui y relève de `wait` (quand l'attente du
  rendu tombe dans `RenderLine`) de l'attente, à la ligne 0, du fil d'aide qui prépare les tampons des moteurs 2D.
  Ce fil, créé sans classe de qualité de service, passait après les six fils du rastériseur (`user initiated`) :
  inversion de priorité établie par le code, durée non mesurée.
- **Fenêtres légères** : 60,0 i/s avec `host` 10,1–10,9 ms et `p99` 17,0 ms (deux fenêtres : l'hôte, en retard sur
  son horloge après les scènes chargées, n'attend plus son échéance et c'est `nextDrawable` qui le cadence), puis
  59,9 i/s avec `run` 7,0 ms.

Changements (`rasterize.cpp`, `rasterize.h`, `render3D.cpp`, `render3D.h`, `gfx3d.cpp`, `GPU.cpp`, `GPU.h`,
`utils/rb_perf.h`, `frontend/libretro/libretro.cpp` ; hôte : `LibretroSession.m`) :

- **Trois plans par fragment au lieu de huit** (`_rbDepth`, `_rbAttr`, couleur). Les six attributs autres que la
  profondeur (identifiants opaque et translucide, face, stencil, brouillard, polygone translucide) tiennent dans un
  mot de 32 bits (`RB_ATTR_*`). Un fragment lit et écrit trois plans, l'effacement en remplit trois (58,9 Mo par
  rendu à ×10 contre 68,8), les attributs occupent 39,3 Mo au lieu de 49,2. Mêmes valeurs. Les variantes SSE2,
  AVX2 et AltiVec du rendu, qui ne différaient que par leurs effacements des six plans, ne sont plus compilées
  (`RB_LEGACY_RASTER_SIMD`) : un seul `SoftRasterizerRenderer` sur toutes les plates-formes.
- **Quatre fragments à la fois** (`_rbSpan4`, NEON ; SSE4.1 sur un banc x86 seulement, `RB_RASTER_SIMD_X86`). Chaque
  voie calcule ce que `_pixel` calcule pour son fragment, avec les mêmes opérations dans le même ordre : profondeur
  (Z ou W), les trois tests de profondeur, masque et tracé des ombres, division de perspective, couleurs, texture
  (les seize modes de répétition, lecture par voie), modulation, décalque, toon et surbrillance, test alpha, écriture
  opaque ou mélange translucide, face et profondeur. Les interpolants des quatre fragments viennent de la même
  chaîne d'additions que la boucle scalaire, puis sont transposés. Un groupe dont aucun fragment ne passe le test de
  profondeur s'arrête après la comparaison. Les groupes entiers d'une ligne de balayage passent par ce noyau, le
  reste (trois fragments au plus) par `_pixel` ; rien n'est lu ni écrit hors de la ligne. Sans le noyau : l'option
  de lissage des coordonnées de texture (`desmume_gfx_txthack`), qui arrondit autrement.
- **Conversions flottantes fixées** (`rb_f2u`, `rb_floor_s32`) : celles d'AArch64 (FCVTZU, FCVTMS : saturées, NaN
  donne 0) sur toutes les plates-formes, pour que le code scalaire, le noyau et un banc x86 s'accordent sur toute
  entrée. Sur iPhone ce sont les instructions que le compilateur émettait déjà. `#pragma STDC FP_CONTRACT OFF` dans
  `rasterize.cpp` : plus de multiplication-addition fusionnée dans ce fichier (les deux codes arrondissent chaque
  produit et chaque somme de la même façon, comme les builds x86 d'où vient ce rendu). Par rapport au binaire de la
  857, où clang pouvait fusionner `r * w + 0,5` et les calculs d'arêtes, une couleur ou une coordonnée peut différer
  d'une unité sur de rares fragments : écart d'arrondi, non mesuré sur appareil.
- **Contours et brouillard par quatre** (`_RbPostProcessLine4`) : même résultat que la boucle scalaire, qui garde
  les premières et dernières lignes et colonnes. Un groupe sans arête ni fragment embrumé est quitté après trois
  lectures.
- **Un rendu identique n'est pas redessiné** (`_RbSameRenderAsLast`). Tout ce qu'un rendu lit hors des texels —
  réglages, état de rendu avec ses tables (toon, brouillard, couleurs de contour), valeurs d'effacement, et pour
  chaque polygone découpé ses attributs et la position, les coordonnées de texture et la couleur de ses sommets —
  est résumé en 128 bits. Clé égale à celle du rendu précédent, aucune image d'arrière-plan (sa VRAM peut changer à
  tout moment), image précédente intacte et aucune texture rechargée (la recherche des textures est celle de
  `BeginRender` : une texture que le jeu a modifiée est rechargée là) : le rendu précédent est le résultat. Le
  jeton du tampon affiché ne change pas, donc les lignes composées restent réutilisées (série 6). Un jeu en pause,
  un menu sur une scène fixe ou un jeu qui anime sa 3D moins souvent qu'il ne la soumet ne dessinent plus rien.
- **Chaque rendu lit sa propre copie des listes** (`_RbSnapshot` : polygones découpés, leurs `POLY`, état de rendu).
  `gfx3d_doFlush` n'attend plus un rendu dessiné dans une image non affichée : le jeu échange ses listes pendant que
  le rendu se termine, qui a désormais jusqu'à la fin du blanc vertical (ligne 214 ou 262) au lieu de la ligne 192.
  Les transformations (fenêtre d'affichage, arrondi des coordonnées) s'appliquent à la copie : un rendu répété sans
  nouvelles listes — image d'arrière-plan active, `forceDraw` — repart des sommets tels que découpés. Avant, il
  transformait une seconde fois des sommets déjà transformés (polygones de plusieurs centaines de milliers de
  pixels : 15,9 s pour une image à ×10 sur le banc).
- **Le jeu n'attend plus le rastériseur au-delà de ce que l'image peut donner** (`WaitRenderBeforeNext`). Quand un
  rendu asynchrone est encore en cours au moment de lancer le suivant, le fil d'émulation l'attend au plus la
  période d'une image (16,715 ms) moins le temps CPU de ses dernières images (horloge du fil, relevée à la ligne 0)
  et une marge de 2,5 ms, 8 ms au plus. Passé ce délai le nouveau rendu n'est pas lancé (`r3dskip`) : l'émulation
  garde sa vitesse et son rythme audio, l'écran garde la dernière image 3D terminée, et l'image suivante réessaie
  avec les listes les plus récentes. Les rendus synchrones (capture d'écran, `disabled`) attendent comme avant.
- **Cadence régulière des images 3D asynchrones.** Un rendu peut s'afficher au plus tôt à la deuxième image après
  son lancement. Pour un jeu qui dessine une image sur deux ou moins, les rendus terminés à temps s'affichaient à
  cet âge et les autres une image plus tard : un mélange des deux dès que le rendu dure environ une image, ce qui
  peut devenir le cas de ce jeu si ses rendus (27–36 ms) durent deux fois moins. Après un rendu en retard, les rendus terminés
  attendent eux aussi l'image suivante (`held`), jusqu'à 600 rendus de moins de 11 ms d'affilée. `auto` reste
  asynchrone 600 rendus (au lieu de 120) après un rendu de plus de 8 ms, et le reste tant qu'un rendu dépasse 5 ms :
  chaque aller-retour avançait ou reculait la 3D d'une image.
- **Un fil de moins pendant un rendu asynchrone** (`desmume_num_cores=auto`, 4 cœurs et plus) : cinq fils sur
  l'iPhone, pour que le fil d'émulation, qui compose les images pendant ce temps, garde un cœur au lieu de sept
  fils occupés sur six cœurs. Un rendu synchrone garde tous les fils (le fil d'émulation attend ses bandes).
- **Fils d'aide des moteurs 2D** (`GPU.cpp`) : la préparation des tampons entre deux images et l'effacement
  asynchrone prennent la classe `user interactive` du fil qu'ils servent. Le plan des identifiants de couche à la
  taille interne (4,9 Mo par moteur à ×10) n'est rempli que si une ligne y a été dessinée depuis son dernier
  remplissage : l'écran resté natif ne coûte plus ce remplissage à chaque image.
- **Tri en y sur tous les polygones** (`gfx3d.cpp`), comme DeSmuME le fait depuis (« we process all polys here
  instead of just the opaque ones »). Avec un tri manuel des translucides, seuls les premiers polygones de la liste
  recevaient leurs bornes : un polygone opaque soumis après des translucides était trié sur ce que son
  emplacement gardait d'une scène antérieure, différent dans les deux listes, et l'ordre d'une scène fixe
  alternait d'une image à l'autre. Sur le banc : 1 image sur 300 et 2 sur 120 changent (ROM de fuzz), aucune dans
  les démos dsgmLib.
- **Mémoire.** Alloués en pages à zéro jamais touchées tant qu'ils ne servent pas (au lieu d'être remplis de zéros
  à l'allocation ou à la réinitialisation) : la VRAM à la taille interne des captures (80,3 Mo à ×10), les cibles
  de rendu internes des deux moteurs (19,7 Mo, modes d'affichage autres que le normal), la copie 15 bits de la 3D
  (9,8 Mo, captures seulement) et `screen_buf` (19,7 Mo, inutilisé quand l'image s'écrit dans la mémoire de
  l'hôte). La table des index destination → source ne garde que sa première ligne, la seule lue (9,8 Mo). Avec les
  attributs : environ 149 Mo de moins à ×10 dans un jeu sans capture (calcul sur le code, non mesuré sur appareil).
- **Lignes inchangées de l'écran natif laissées en place** (`SwapScreenNative`) : une ligne native égale à celle
  écrite au même endroit la fois précédente, et dont la première rangée de sortie contient toujours exactement ce
  que cette ligne donne (comparée en entier : une mémoire refaite à la même adresse est réécrite), n'est pas
  réécrite. L'hôte donne tour à tour les mêmes tampons et n'y écrit jamais. Un écran 2D fixe ne coûte plus 9,8 Mo
  d'écritures par image à ×10. Oubli à chaque autre écriture au même endroit (écran à la taille interne, pointeur,
  changement de disposition).
- **Hôte** : la réduction linéaire des écrans dessinés sous leur taille de texels (`linearMinification`, déjà en
  place pour Azahar) vaut aussi pour DeSmuME. À ×10 un écran est affiché 1,5 à 2 fois plus petit que son image :
  l'échantillonnage au plus proche n'en gardait qu'un pixel sur deux à quatre.
- **Mesures** en fin de ligne `[rb-perf]` : `r3dskip` (rendus reportés), `r3dsame` (rendus non redessinés), `held`
  (images qui ont gardé l'image précédente pour la cadence), `redge` et `rfog` (rendus avec contours, avec
  brouillard), `polys` (polygones découpés des rendus dessinés), `nkeep` (lignes natives laissées en place) et
  `simd` (1 : noyau par quatre fragments).

Vérification (banc manuel non livré, AGENTS ; interpréteur, 3D synchrone, 4 fils). Références : le cœur de la
série 6 compilé à l'identique, et le même avec le seul correctif du tri (pour séparer son effet). ROM de fuzz 3D
écrite pour l'occasion (C nu ARMv5 : à chaque image une scène pseudo-aléatoire, tous les formats de texture, les
seize modes de répétition, modulation, décalque, toon, surbrillance, ombres, fil de fer, translucides, test alpha,
tampon Z et W, test d'égalité, contours, brouillard, image d'arrière-plan, puis une scène fixe où un élément change
à des images connues — texture, palette, table toon, couleurs de contour, table de brouillard, effacement,
référence alpha, fenêtre d'affichage — et une scène soumise une image sur deux) et démos dsgmLib. La démo Galaxy,
qui diffère d'une course à l'autre avec le même cœur, est écartée.

| Comparaison | Réglages | Résultat |
|---|---|---|
| AArch64 sous qemu (NEON), arbre final contre la référence au tri corrigé | ×1 (300 images), ×2 avec état sauvegardé puis rechargé (140), ×3 (300), ×3 scène lourde (120), MarioKart et MD2 ×3 (200 chacun), ×5 + 3D 2x (20), ×10 (24), ×10 scène lourde (16) | images et son identiques dans les neuf cas (1 320 images) ; tampons de l'hôte persistants ou remis à zéro (MarioKart, ×3) : identiques |
| AArch64, étapes intermédiaires contre la série 6 (plans compactés ; noyau ; copie des listes, attente bornée, fils d'aide) | les mêmes | images et son identiques, sauf la ROM de re-rendu (corrigée) |
| x86-64, noyau SSE4.1 contre le code scalaire du même arbre | ×1, ×2 avec état, ×3, ×3 lourde, ×5 + 3D 2x (130), MarioKart, MD2, ROM de re-rendu | identiques |
| Rendu non redessiné contre redessiné (x86-64, même arbre) | ×3 (300), ×2 avec état, ×5 + 3D 2x | identiques ; 40 rendus sur 54 non redessinés dans la scène fixe, tous les changements d'un seul élément vus ; MD2 : 50 rendus sur 60 non redessinés |
| Lignes natives laissées en place : tampons de l'hôte persistants, puis remis à zéro toutes les 23 images, contre tampons brouillés à chaque image | ×3, MarioKart, MD2, ×10 (60) | identiques ; 11 520 lignes sur 11 520 laissées par fenêtre (écran fixe), 10 944 avec les remises à zéro |
| 3D asynchrone (`enabled` et `auto`) contre synchrone | ×3, ×3 lourde, MarioKart, MD2 | son identique ; chaque image du haut est une image de la course synchrone, au même rang ou une à trois images plus tôt ; rendus reportés sans arrêt de l'émulation |
| ThreadSanitizer, ce cœur (noyau SSE4.1) contre la série 6, x86-64, 4 fils, ×3 | 3D asynchrone `enabled` et `auto`, état sauvegardé puis rechargé pendant un rendu, option basculée en jeu (9 courses de 130 à 260 images) | les deux mêmes rapports dans les deux cœurs (compteurs d'usage du cache de textures, déjà présents) ; aucun nouveau rapport, ni blocage |
| Relecture indépendante du lot (lecture du code) | chemins asynchrones, durée de vie de la copie, noyau contre `_pixel`, drapeaux, lignes natives | aucun défaut sur le chemin iOS ; trois remarques mineures corrigées : sortie 24 bits toujours redessinée, copie 15 bits marquée par son accesseur, lignes natives oubliées quand la taille de l'image change |

Temps sur le banc x86-64 (2 processeurs virtuels partagés avec d'autres compilations, 4 fils, scène lourde de la
ROM de fuzz à 2560×1920, 120 images, deux courses alternées de chaque cœur ; ce ne sont pas des mesures iPhone, et
le noyau y est en SSE4.1, pas en NEON) :

| Cœur | `rcpu` (ms par image) | Durée des 120 images |
|---|---|---|
| série 6 (rastériseur scalaire) | 404–425 | 72–76 s |
| ce cœur | 203–217 | 41–44 s |

Le temps CPU du rastériseur est divisé par 2,0 sur cette scène, effacement, contours et brouillard compris. À
comparer en temps CPU (`rcpu`) : la machine était chargée, les images par seconde n'y disent rien.

Non fait, et pourquoi :
- **Cadence de l'hôte.** L'hôte cadence à 59,826 i/s sur un écran à 60 Hz (une image répétée toutes les 5,75 s,
  calcul) et, après un retard, ne se recale qu'au-delà de quatre périodes : il tourne alors sans attendre, cadencé
  par `nextDrawable` (fenêtres légères de ce journal, deux images de latence en plus, estimation). Un cadencement
  sur l'écran ou un recalage plus court changent le rythme de tous les cœurs libretro et ne se règlent pas sans
  appareil : `LibretroSession.m` (`runLoop`) est laissé tel quel.
- **Classe des fils du rastériseur choisie selon la charge** (`efficiency` quand les rendus ont de la marge) :
  le temps d'un rendu sur les cœurs économes n'est connu que sur l'appareil ; `desmume_rb_raster_cores` reste un
  réglage manuel.
- **Rendu 3D par le GPU** : le chemin Metal expérimental (`desmume_rb_metal_3d`) est inchangé, toujours désactivé
  par défaut et non vérifié sur appareil.
- **Conversion de l'écran à la taille interne** (9,8 Mo lus et écrits par image) : savoir quelles lignes n'ont pas
  changé demanderait de suivre chaque écriture du tampon (composition, effacement, luminosité maîtresse).
- **Tampons de l'hôte** (deux tampons partagés et trois textures de 19,7 Mo) : une texture adossée au tampon
  supprimerait la copie GPU et 59 Mo, sans vérification possible hors appareil.
- **CPU émulés** : le cache JIT n'est ni plein ni vidé dans ce journal ; rien n'y désigne le JIT.

Non vérifié : tout sur iPhone (débit, cadence, chauffe, mémoire, aspect de la réduction linéaire). Aucun gain en
images par seconde n'est annoncé pour l'appareil.

Protocole physique proposé : téléphone refroidi (état thermique 0 au lancement), même sauvegarde et même parcours
que le journal de la 857, options par défaut, ×10.
1. Trois fenêtres en scène 3D chargée : `fps`, `run`, `p50`/`p95`/`p99`, `over16`, `over33`, `rcpu`, `t3d`,
   `wait` (attendu proche de 0), `r3dskip` et `held`, `cpu` et `ecpu`, `rcpus`, `redge`/`rfog`/`polys`, `simd=1`,
   `nkeep`, l'état thermique et l'empreinte mémoire du journal de l'hôte, le son.
2. Scène fixe (menu, pause) : `r3dsame` proche de `r3d` + `r3dsame`, `rcpu` proche de 0.
3. Un jeu qui dessine sa 3D à chaque image et un jeu avec captures d'écran ; `desmume_rb_raster_cores=efficiency`
   sur la scène chargée.
4. À l'œil : ombres, contours, brouillard, translucides, textures répétées et en miroir ; régularité du
   défilement 3D ; netteté de la réduction à ×10 ; écran du bas (menus, stylet, pointeur). Repli : l'IPA 859.

## Noyau spécialisé, rendu reporté relancé plus tôt — huitième série (1er décembre 2026)

Journal Mario Kart DS (Europe) de l'IPA privée 862 (série 7 ; iOS 27.0, A18 Pro, ×10 = 2560×1920 par écran, 6 fils,
JIT actif sans vidage ni échec, 24,2 Mo de cache sur 64), demande du mainteneur : 60 i/s stables et moins de chauffe.

- **Le jeu tourne à 60 i/s, pas sa 3D.** Les fenêtres de course affichent `fps` 59,8–59,9, mais seuls 322 à 476
  rendus démarrent par fenêtre de 600 images (`r3dskip` 78–278) : la 3D visible est à 32–48 i/s (MKDS dessine sa 3D
  à chaque image). `t3d` 14,4–17,3 ms, soit la période d'une image : un rendu qui la dépasse fait reporter le
  suivant, et le rastériseur attendait alors toute une image avant de repartir (`gfx3d_VBlankEndSignal`).
- **Coût d'un rendu.** `rcpu` 31–46 ms par image, environ 61 ms de CPU par rendu sur six cœurs (les deux
  performants font deux fois plus de tranches que les quatre économes, `rcpus`), `raster` − `rcpu` = 13 ms par
  image d'attente d'un cœur. `redge` = `rfog` = 0, 770 à 2 340 polygones découpés par rendu.
- **Fil d'émulation** : `run` 12,8–14,7 ms (`cpu` 5,9–7,2, `engA` 2,2–3,3 dont `l3d` 1,8–2,7 en mode fenêtre,
  `out` 1,3–2,6, `host` 0,7–2,7), `p99` 16,8–18,5 ms. État thermique 1 à 81 s, empreinte 938 Mo. La fenêtre à
  44,2 i/s contient 3,6 s d'application inactive (notification) : écartée.

Changements gardés (`rasterize.cpp`, `rasterize.h`, `gfx3d.cpp`, `gfx3d.h`, `NDSSystem.cpp`, `render3D.cpp`,
`render3D.h`, `utils/rb_perf.h`, `frontend/libretro/libretro.cpp`, `frontend/libretro/libretro_core_options.h`) :

- **MODULATE texturé sur les octets assemblés** (`rb_modulate_bytes4`) : ((t + 1)(s + 1) − 1) >> 6 sur les trois
  canaux de quatre fragments en multiplications élargies 8 → 16 bits, au lieu de trois chaînes de 32 bits. Mêmes
  entiers.
- **Coordonnées de texture** : `(x × L) × 1/L` vaut x pour une texture dessinée à sa taille (puissance de deux et
  inverse exact) ; au-delà de 2³¹ ou à l'infini, `rbf4_floor_s32` sature de la même façon. Deux multiplications
  de moins par coordonnée.
- **Instances spécialisées du noyau** (`_rbSpan4<…, FAST, WRAPS, WRAPT, MODE>`, `_rbSpan4FastCase`) : sans test
  d'égalité de profondeur, texture à sa taille ; tampon Z ou W, chaque paire de modes de répétition (bord,
  répétition, miroir), MODULATE, et une instance pour DECAL et une pour TOON/HIGHLIGHT. Les tests qui ne
  dépendent que du polygone sortent de la boucle ; les noyaux ne sont plus insérés dans `_runscanlines`
  (allocation de registres propre à chacun). Les autres cas gardent l'instance générale.
- **Lectures et masques** : test alpha, référence, mélange et écriture de profondeur translucide lus une fois par
  segment (une écriture des plans pouvait les aliaser) ; `rb_mask` empêche clang de rétrécir les masques en
  booléens puis de les rélargir à chaque sélection ; la règle « inférieur ou égal sur un pixel opaque de face
  arrière » n'est évaluée que si une voie a une profondeur égale.
- **Rendu reporté relancé plus tôt** (`gfx3d_RetryPendingRender`, `IsRenderDoneInFlight`) : un rendu que la fin du
  blanc vertical n'a pas pu lancer démarre dès que le précédent est fini, pendant le reste du blanc vertical ou à
  la ligne 0 avant que les moteurs 2D la dessinent ; jamais pendant les lignes visibles (déchirure de la 3D et
  attente des bandes, mesurées sur un premier essai et écartées). Mêmes listes et textures que la fin du blanc
  vertical ; compteur `r3dlate` en fin de ligne `[rb-perf]`.
- **Classe des fils du rastériseur selon la charge** (`desmume_rb_raster_cores=auto`, nouveau défaut) : après 240
  rendus de moins de 5 ms d'affilée, classe `utility` (cœurs économes d'abord) ; un rendu de plus de 10 ms ou un
  rendu reporté les ramène aussitôt en `user initiated`. `rqos` vaut 10 ou 11 en `auto`. Les valeurs
  `performance` et `efficiency` restent manuelles. L'image ne dépend pas des cœurs.

Vérification (banc manuel non livré, AGENTS) : deux ROM de mesure écrites pour cette série (C nu ARMv5, en-tête NDS
minimal) — scène de course (sol en perspective, ciel, 150 objets texturés 4 et 8 bits, ombres A3I5 translucides,
caméra mobile, écran du bas défilant) et la même avec contours, brouillard, tampon W, volumes d'ombre, TOON,
DECAL, test d'égalité et tri manuel. Références : le cœur de la série 7 compilé à l'identique.

| Contrôle | Réglages | Résultat |
|---|---|---|
| x86-64, images et son, 3D synchrone | 2 ROM × (×10, ×1, ×3 un fil, ×5 + 3D 2x, ×7 trois fils) | identiques à la série 7 à chaque étape gardée |
| AArch64 sous qemu (NEON), images et son | 2 ROM × ×10, puis ×1, ×3, ×5 + 3D 2x, ×7 | identiques (18 cas) |
| 3D asynchrone, rendus relancés | ×10, 2 fils, 59,83 i/s cadencés, 400 images | chaque écran du haut est une image de la course synchrone (0 à 3 images plus tôt), aucune inconnue |
| ThreadSanitizer, série 7 contre ce cœur | ×3, 2 fils, asynchrone, cadencé | les six mêmes rapports (compteurs du cache de textures, déjà présents), aucun nouveau |

Mesures sur le banc (pas des mesures iPhone) :

| Mesure | Série 7 | Ce cœur |
|---|---|---|
| Instructions AArch64 du rastériseur par image ×10, scène de course (qemu, compte exact) | 340,4 M | 229,3 M (−32,6 %) |
| Même mesure, ROM d'effets | 401,8 M | 301,3 M (−25,0 %) |
| Temps CPU du rastériseur par image ×10, x86 SSE4.1 (conversions d'AArch64 émulées), course / effets | 40,6 / 43,7 ms | 39,3 / 40,9 ms |
| Rendus démarrés pour 100 images, ×10, 2 fils, cadencé, rendus ≈ une image | 68,0–74,7 | 83,2–84,7 (dont 15,7–16,2 relancés) |

Écartés après mesure ([journal AutoResearch](../../docs/evidence/desmume-s8-autoresearch.tsv), 20 itérations) : bandes de 4 ou 16 lignes par fil (−1,3 % ou +4,4 %
d'instructions, mais dernière bande plus longue sur un cœur économe), relance à n'importe quelle ligne (déchirure,
`bwait`), comptabilité du cache de textures sur le fil d'émulation, contours et brouillard allégés (−0,5 %),
volumes d'ombre spécialisés, saut des lignes au-dessus de la bande, préparation des segments hors du noyau
(37 700 appels par image, plafond 1,7 %).

Estimation, non mesurée : si le temps d'un rendu suit les instructions, `t3d` passerait de 14,4–17,3 à environ
10–12 ms dans la course du journal, sous la période d'une image ; `r3dskip` tendrait vers 0 et la 3D vers 60 i/s,
avec un CPU par rendu plus faible d'environ un tiers (moins de chaleur à cadence égale, davantage de rendus si la
cadence montait). En `auto`, menus et scènes légères (`t3d` 2,1 ms dans le journal) quittent les cœurs performants.

Non fait : texture adossée au tampon de l'hôte (copie GPU de 19,7 Mo par image, non vérifiable hors appareil), taille
des blocs du JIT (réglage de compatibilité de DeSmuME), file de commandes 3D (temps émulé sensible).

Protocole physique : téléphone refroidi, même course MKDS ×10 que le journal de la 862, options par défaut. Trois
fenêtres : `fps`, `r3d`, `r3dskip`, `r3dlate`, `held`, `t3d`, `rcpu`, `rcpus`, `run`, `p95`/`p99`, `rqos`, état
thermique et empreinte ; puis un menu (attendu `rqos=11` après quelques secondes) ; à l'œil, régularité de la 3D.
Repli : l'IPA 862.

## Limites connues

- **`jit` (T).** Temps du fetch non compté et entrelacement des deux CPU par bloc : le temps émulé diffère un peu
  de l'interpréteur. QADD, QSUB, QDADD, QDSUB et BKPT passent par l'interpréteur.
- **`jit_exact`.** Quand les deux CPU tournent en même temps, il rend la main à l'autre CPU presque à chaque
  instruction, comme l'interpréteur : c'est un mode de compatibilité, pas de vitesse.
- **JIT RewindBox.** Les accès mémoire, multiplications, décalages par registre et LDM/STM passent encore par le
  gestionnaire de l'interpréteur ; les drapeaux sont réécrits dans CPSR à chaque instruction. C'est ce qui le
  sépare encore du JIT de T.
- **Mémoire.** Table d'environ 32 Kio par page de 16 Kio où du code a tourné ; blocs de l'interpréteur en cache
  plafonnés à 24 Mio, puis oubliés.
- **Haute résolution interne.** Le rendu reste logiciel par défaut ; le chemin Metal expérimental ne couvre qu'une partie des scènes. En ×10, la 3D, sa composition et la sortie traitent
  4,9 millions de pixels par écran et par image : la fluidité dépend de la scène, et rien n'est mesuré sur iPhone.
  Restent sur le fil d'émulation : la composition de la couche 3D (en NEON depuis la cinquième série ; une ligne
  inchangée depuis l'image précédente n'est plus recomposée depuis la sixième, mais un jeu qui dessine sa 3D à
  chaque image recompose toutes ses lignes) et des couches 2D au-dessus d'elle, et la conversion des deux écrans vers la mémoire de l'hôte (l'écran resté natif
  directement depuis sa taille native). Le rastériseur (`rcpu` 64–79 ms par image dans le journal Suikoden ×10 de la 857) traite quatre fragments
  à la fois depuis la septième série, mais reste logiciel : chaque bande reparcourt les arêtes depuis le haut de
  chaque polygone qui la croise (quelques % en ×10, estimation), les fragments restants d'une ligne de balayage et
  l'option de lissage des textures passent par le code scalaire. Un rendu 3D par le GPU demanderait le moteur
  OpenGL ES 3 de T (`OGLRender_ES3.cpp`), que le fork libretro n'a pas. À ×10 un écran dépasse la définition de
  l'iPhone (2560×1920 pour 1320 pixels de large) : l'hôte le réduit, par moyenne linéaire depuis la septième série.

## Licences

- Fichiers DeSmuME, JIT AArch64 de T et fichiers `rb_*` de RewindBox : GPLv2 ou ultérieure.
- `arm_jit.h` : GPLv3 ou ultérieure.
- En-tête ABI : MIT.

Le binaire avec `HAVE_JIT` est donc distribué sous GPLv3. `libretro_source_cores.py` réécrit la ligne du cœur
dans `LIBRETRO_CORES.txt` et l'identité porte `GPLv3`.

## Compilation (macOS, Xcode)

```sh
# arbre libretro/desmume à 95b4d798, plus les trois fichiers de TASEmulators/desmume à b549f71b
git apply native/desmume/arm64-jit-abi.patch
mkdir -p desmume/src/frontend/libretro/rewindbox
cp …/RewindBoxLibretroJit.h desmume/src/frontend/libretro/rewindbox/
cd desmume/src/frontend/libretro
SOURCE_DATE_EPOCH=1795306701 make -f Makefile.libretro platform=ios-arm64 DESMUME_JIT_A64=1 IOSMINVER=14.0
strip -x desmume_libretro_ios.dylib
```

`build-utils/libretro_source_cores.py --cores …,desmume` fait la même chose et vérifie chaque empreinte, les
exports et les imports interdits. Il installe le binaire dans la collection avec `jitInterface: 1` et
`jitArenaBytes` (64 Mio depuis la section 16 : Animal Crossing en avait rempli 25,4 Mo sur 32 en 48 s).
