# S2Arm — leviers FPS, chaleur et RAM, patches 0639-0653 (30 novembre 2026)

Base : moteur 0638 (IPA privée 856). Ce lot reprend les quatre leviers relevés après la contre-analyse 855 ([rapport](s2arm-855-counter-analysis.md)), poursuit le chantier mémoire unifiée ([audit 0370-0603](s2arm-memory-audit-0370-0603.md)), puis vise la chaleur et la RAM (0645, 0646). Chaque patch a son interrupteur : à `0`, il redonne le comportement de 0638. Aucune condition par titre, aucun changement du traducteur (empreinte inchangée), du JIT ni d'un autre moteur. Aucune baisse de résolution ou de fréquence d'images. **Rien n'est mesuré sur iPhone** : les ordres de grandeur ci-dessous sont des estimations tirées des journaux 855, pas des gains.

## 1. Levier par levier

| Levier | Patch | Interrupteur | Ce qui change | Attendu (estimation, non mesuré) |
| --- | --- | --- | --- | --- |
| CPU et GPU en parallèle | 0641 | `S2A_RB_OVERLAP_LINE` | Ligne `[rb-overlap]` : le temps où le GPU attend est séparé en « affamé » (le travail n'était pas encore traduit) et « retenu » (traduit et remis, mais pas démarré : fil d'encodage, ordre de la file, présentation). | Aucun par lui-même ; il dit lequel des deux domine et mesure 0642. |
| | 0642 | `S2A_RB_CUT_AHEAD` | Une coupe de segment entre deux passes peut partir alors qu'un tampon de commandes tourne encore (au plus un tampon en attente derrière lui). Avant, tout tampon en vol retenait la coupe : 3 à 5 coupes par 300 images dans la course de MKW. Coût : chaque coupe commitée ouvre une nouvelle génération de mémoire d'image, et le bloc d'arguments de chaque shader est ensuite reconstruit en entier ; d'où l'arrêt de l'anticipation dès l'état Serious. | MKW : la partie lourde d'une pièce atteint le GPU après 64 dessins au lieu de la fin de sa traduction, soit 2,5-3 ms par image dans les fenêtres 3600-3900 et jusqu'à 6-7 ms dans la 3300 ; Zelda 1-4 ms. Nul si `[rb-overlap]` montre du temps « retenu » plutôt qu'« affamé ». |
| Gel des changements de scène | 0640 | `S2A_RB_TEX_PRELIST`, `S2A_RB_TEX_PRELIST_AHEAD` | Port adapté de l'amont `46182dfcd`. Une image dont les premiers usages de textures atteignent 32 Mio est notée par titre, à côté du cache de pipelines. À la session suivante, les textures listées sont téléversées en avance, peu à la fois (≤ 3 ms et 32 Mio par image), seulement pour des textures que la voie d'avance existante accepterait (disposition empaquetée, aucun drapeau, écritures CPU suivies, pool jamais donné au jeu comme tampon GPU), si leurs pages sont déjà en mémoire et la marge ample (palier NORMAL, au moins 2 304 Mio restants, 512 Mio d'avance non utilisée au plus ; arrêt si moins de 60 % servent), et jamais en état thermique Serious ou Critical. | Zelda images 3537-3562 : 1 026 premiers uploads (648 Mo, 1 827,6 ms), dont l'image 3557 à 587 textures et 916,9 ms. Les pages étaient en mémoire à l'enregistrement et évincées avant l'upload. Gain possible à partir de la deuxième session du même titre ; la première enregistre seulement. |
| Priorité temps réel du fil de soumission | 0639 | `S2A_RB_SUBMIT_RT`, `S2A_RB_SUBMIT_RT_MAX_THERMAL` | Port adapté de l'amont `3bacbf201` et `a8696f33d`. Le fil qui rejoue sans être le fil d'acquisition reçoit le même tuple hébergé que lui (2 ms de calcul, contrainte min(période, 4 ms), vérifié), après 120 images de soumission d'affilée. Arbitrage chaleur : tenu jusqu'à l'état thermique Fair (1) par défaut, rendu au-delà, repris au retour. | Zelda 855 : « politique temps réel non effective » 16 fois sur 16 ; à nombre d'instructions voisin, 13,0 ms de soumission à 46 % sur cœurs P contre 8,8 ms à 85 %. MKW : aucun changement attendu (il rejoue sur son fil d'acquisition). Puissance CPU possiblement plus haute à froid. |
| Travail GPU par image | 0643 | `S2A_RB_ATTACH_WHY` | Ligne `[rb-attach-why]` : opération qui fait atterrir les effacements en attente dans une passe à part (par code d'opération), et raison d'échec de la preuve de recouvrement avec les octets de chargement couleur gardés. | Aucun par lui-même. Voir § 2. |
| Chaleur | 0645 | `S2A_RB_HOT_POLL` | En état Serious ou Critical, sur les fils secondaires du jeu (ni le fil principal, ni celui qui présente) : un `yield` répété attend un progrès de l'hôte (attente de 0543, 250 µs au plus) dès 50 µs au lieu d'une série de micro-sommeils ; les boucles de petits `SleepThread` et les boucles d'attente réécrites reculent dès 250 µs au lieu de 2 ms. | Zelda 855 en Serious : environ 2,5 à 4 fois les réveils de minuterie du chemin froid pour les mêmes scrutations. Moins de réveils et de temps CPU de scrutation ; un fil qui scrute la mémoire voit son changement au plus 250 µs plus tard, comme déjà au-delà de 250 µs. |
| RAM | 0646 | `S2A_RB_SPARSE_TAIL_LAST` | Au-dessus de leur cible, les tas de tuiles « sparse » donnent les tuiles libres du dernier tas en dernier, pour qu'il se vide et sorte de la résidence (seul le dernier peut sortir). | Aucun gain attendu sur MKW 855 : ses 16 tas (976 Mio pour une cible de 768) sont pleins, 15 363 tuiles mappées pour 15 360 places, et le jeu les garde. Utile pour un titre qui démappe ses tuiles. |
| Chaleur | 0647 | `S2A_RB_ARBITRATE_FAST` | Port de l'amont `6674b7feb` : `ArbitrateLock` lit le mot de verrou sans le verrou global G et rend 0 tout de suite s'il ne vaut plus « propriétaire \| attente » (comportement d'Horizon ; le jeu réessaie). Un mot qui concorde est revu sous G comme avant. | Moins de prises et d'attentes de G, que tout appel système bloquant prend. L'amont mesurait environ 12 000 prises de G par seconde, dont 5,5 % en attente, sur un autre titre. Non mesuré ici. |
| Mémoire unifiée | 0644 | `S2A_RB_RANGE_ORACLE` | La voie de lecture anticipée des plages mémoire du jeu (tampons de sommets, plages mappées ou vidées) est jugée sur la résidence de ses propres pages, 60 images après l'ouverture de sa cohorte ; arrêtée, elle réessaie 3 600 images plus tard. Les refus du travailleur de pages sont comptés par raison. | Avant, aucune lecture de texture ne regardait ces pages : chaque cohorte expirait à 0 utile et la voie s'arrêtait pour la session au premier essai. Or 82-90 % des page-ins des images longues sont hors du chemin textures. Effet borné (256 pages par cohorte) ; ce sont surtout les nouveaux compteurs qui diront où vont les page-ins. |

## 2. Pourquoi le levier GPU reste une mesure

Les titres NVN2 hébergés tournent sans mode tuile (`rb_current_tile_policy` : les poignées sans liaison en mémoire du jeu rendent la vivacité des attachements improuvable). Retirer une écriture d'attachement sans cette preuve peut effacer une image qu'un shader lit plus tard. Les seules économies sûres sont celles déjà en place : un effacement repris comme action de chargement (0631) et un premier dessin prouvé couvrant (0343). Les journaux 855 ne disent ni quelle opération fait encore atterrir les effacements, ni pourquoi la preuve de recouvrement échoue (la raison n'était imprimée que dans les vidages de passes). 0643 les compte. L'étape suivante élargira la règle la plus fréquente, preuve à l'appui, ou demandera une capture Metal d'une image de Zelda et de Fire Emblem (atlas d'ombres 4096² et 12288², copies de profondeur qui coupent la passe).

Écartés ou bloqués faute d'information, avec raison :
- déclaration temps réel dimensionnée à la rafale (O3 du rapport de chevauchement) : l'audit de course de RewindBox n'a vu aucune différence d'horloge entre 15 ms et 2 ms déclarés, et 0245 a remplacé les déclarations de 15 ms après le gel de présentation ;
- présentation hors de la file du jeu (O5) : elle a régressé une fois (0418). Elle ne revient que si `[rb-overlap]` montre du temps « retenu » ;
- traduction avant l'appel de soumission (O6) : refonte, hors de ce lot ;
- sortie anticipée de WARN après un événement système, et hystérésis du total du plan mémoire : aucun coût mesuré (journaux 855), donc rien changé ;
- reconstruction des blocs d'arguments (MKW : environ 973 reconstructions complètes par image, dont 407 au premier usage dans une pièce) : un bloc vit dans la mémoire d'image de sa soumission, rendue au GPU quand elle se termine ; le garder d'une pièce à l'autre demande d'allonger cette durée de vie, une refonte ;
- menus qui chauffent (environ 2 W de CPU avec le GPU au repos) : boucles du jeu non identifiées ; les identifier demande un échantillonnage des fils sur iPhone, et la correction touche le JIT, hors de ce lot (chiffres et capture au § 4.6) ;
- écriture de la mémoire invitée sur la mémoire flash (2 à 3 Go par 10 s) : le déclencheur côté noyau n'était pas établi dans ce lot ; il l'est au § 4.1 (table de régions sales du noyau pleine), corrigé par 0650 sans abandonner la sauvegarde sur fichier ;
- passe des textures orphelines (5-56 ms toutes les 300 images) : déjà espacée par 0623 ; réduire sa carte de pages nulles à une page ferait lire des pages absentes (lectures disque) ;
- RAM compressée de MKW (1 209 Mo logiques sur 4 181 Mo d'empreinte) : non attribuée dans les journaux 855 (procédure au § 4.4).

## 3. Plan de validation iPhone (A/B, même sauvegarde, téléphone refroidi)

1. **Zelda, deux sessions du même titre** (la première enregistre la liste), puis la seconde avec `S2A_RB_TEX_PRELIST=1` et `=0`. Lire `[rb-texpre]` (`ahead`, `first_used_MiB`, `page_waits`, `gate_mem`, `stopped`), la ligne longue image des images de changement de scène (premiers uploads, pages absentes, fautes de stockage) et `[RB-MEM-GOV]` : aucune entrée en WARN ne doit venir de l'avance.
2. **MKW en course**, `S2A_RB_CUT_AHEAD=1` contre `=0`. Lire `[rb-overlap]` (`starved_ms` doit baisser, `held_ms` ne doit pas monter), `cuts`, le temps présent à présent de `[rb-speed]` et le GPU p50.
3. **Zelda à froid**, `S2A_RB_SUBMIT_RT=1` contre `=0`. Lire `[rb-rt] owner=submit` (fil nommé, `verified=1`), « translation detail » (part sur cœurs P, horloge), images p50/p95, puissance CPU (`[能耗]`) et le moment du passage en Serious. Si la chaleur monte trop tôt, `S2A_RB_SUBMIT_RT_MAX_THERMAL=0` limite le tuple à l'état Nominal.
4. **Fire Emblem et Zelda** : relever `[rb-attach-why]` sur trois fenêtres de jeu ; c'est la donnée d'entrée du prochain lot GPU.
5. **Toutes sessions** : `[rb-guest-pages]` (refus par raison, `judged_pages`, `resident_pages`, `lane_retests`) et `[RB-READ-AHEAD] source=recorded-bind`.

6. **Chaleur** (`S2A_RB_HOT_POLL=1` contre `=0`, même scène après la même durée de jeu) : temps passé en Serious, réveils par seconde et puissance CPU de `[能耗]`, ligne de fin `polls while hot`, images p50/p95 : aucune régression de cadence attendue.
7. **RAM** (MKW, `S2A_RB_SPARSE_TAIL_LAST=1` contre `=0`) : `[RB-MEM-GOV] sparse` (`active_heaps`, `heap_MiB`, `retired_heaps`, `tail_tiles_moved`), empreinte et `[RB-MEM-CLASS]`.

Les compteurs des patches 0641, 0643 et 0644 n'agissent pas sur le rendu.

## 4. Lot 0648-0653 : contre-expertise architecturale A18 Pro

Base : moteur 0647 compilé (run 46421088519). Mandat : énergie par image, pression mémoire, transferts inutiles et ralentissement des longues sessions sur iPhone 16 Pro Max (A18 Pro, 8 Go), sans baisse de résolution, de fréquence d'images ni de rendu. Chaque patch a son interrupteur `S2A_RB_*` ; à `0`, il redonne le comportement de 0647. **Rien n'est mesuré sur iPhone** : les chiffres ci-dessous viennent des journaux 855 et des sources du noyau, pas d'une mesure du lot. `phys_footprint`, `currentAllocatedSize` et les ledgers Metal sont des vues qui se recouvrent : aucune n'est additionnée aux autres.

### 4.1 Axe 4 : écritures sur la mémoire flash (0650, 0652, 0651)

**Mécanisme**, établi dans les sources XNU publiques (`apple-oss-distributions/xnu`, branche `main`) :

1. Une faute d'écriture sur une page d'un objet externe (fichier mappé) appelle `vnode_pager_dirtied`, qui prévient la couche cluster (`vm_fault.c`, `vnode_pager.c` → `cluster_update_state`, écriture différée).
2. Au-delà de `MAX_CLUSTERS` grappes (4 sur iOS, configuration `xsmall` ; 8 sur Mac), les pages sales d'un fichier passent dans sa table de régions sales (DRT, `vfs_cluster.c`) : des régions de 256 Kio (`DRT_BITVECTOR_PAGES`, quelle que soit la taille de page), au plus 251, puis 2 039 entrées sur iOS ; la table de 8 179 entrées exige `max_mem` ≥ 8 Gio, que l'iPhone17,2 (7 619 Mo) n'atteint pas. Soit environ 510 Mo d'un même fichier, comptés depuis son dernier vidage complet : seul un vidage efface une région.
3. Table pleine : `sparse_cluster_add` fait écrire, par `sparse_cluster_push` → `cluster_push_now` → `vnode_pageout` (`UPL_MSYNC`), des suites de pages prises dans l'ordre fixe de la table (en pratique les régions basses du fichier), jusqu'à vider une région, dans le fil qui a fait la faute. Une UPL `MSYNC` n'est pas comptée dans les pageouts de `HOST_VM_INFO64`. Les entrées-sorties sont imputées à la tâche du fil courant (`thread_update_io_stats(current_thread())`, `spec_vnops.c`), d'où `ri_diskio_byteswritten`, sans aucun pageout.

Avec des fichiers de 1 Go (patch 0036), la table d'un fichier déborde dès que ses pages sales s'étalent sur plus de ~510 Mo, ce qui arrive quand un jeu remplit son tas.

**Données 855** (lignes `[写盘]`, fenêtres de 10 s consécutives) :

| Titre | Fenêtres | Écrit par 10 s | Pageouts machine par fenêtre | Écritures logiques | Blocs alloués des fichiers | CPU système machine |
| --- | --- | --- | --- | --- | --- | --- |
| Zelda | 2 à 6 (images 142-3 116, 60 i/s) | 2 054 à 2 954 Mo (13,2 Go) | 0 à 144, une fois 10 054 | 2,0 Go | +2,2 Go | 46 à 51 % |
| Fire Emblem | 2 à 6 | 1 461 à 3 176 Mo (11,5 Go) | 0 à 589 | 2,1 Go | +2,6 Go | 37 à 51 % |
| MKW | 2 | 1 880 Mo | 63 117 (pression réelle) | 0,5 Go | +1,3 Go | 42 % |

Les écritures logiques sont un solde : créditées une fois par page à sa première écriture mappée (`vm_fault.c`, `vmp_wpmapped`), débitées des pages sales jetées (`TASK_WRITE_INVALIDATED`). 13,2 Go écrits pour un solde de 2,0 Go (Zelda), 11,5 pour 2,1 (FE) : des pages écrites, resalies, puis réécrites ou jetées ; le solde ne sépare pas les deux. Sur tout le journal : 17,3 Go (Zelda) et 15,3 Go (FE) écrits par le processus. En course MKW, 0 Mo par 10 s : le jeu resalit alors des pages déjà sales, qui ne passent plus par la faute. Les écritures retombent quand le remplissage du tas s'arrête.

**0650** : sur iOS, fichiers de 256 Mo (1 024 régions, sous la limite quoi que le jeu salisse). Coût retiré attendu : les écritures forcées pendant les remplissages (1,5 à 3,2 Go par 10 s), les attentes d'entrée-sortie des fils du jeu qui font la faute, une part du CPU système. Inchangé : le stockage adossé aux fichiers (pages hors `phys_footprint`, donc aucun risque supplémentaire de terminaison), Mac (table de 8 179 entrées dès 4 Gio), Android. Risques : les pages sales attendent en mémoire et le fil de pageout les écrit sous vraie pression (une fois par éviction, au lieu de réécritures répétées) ; 156 à 236 fichiers au lieu de 39 à 59 ; une table noyau de 32 Kio par fichier très sali ; les tampons sans copie traversent une frontière de fichier tous les 256 Mo au lieu de tous les Go (déjà le cas à chaque Go). Vnodes : chaque fichier en tient un pour la session ; sous iOS le compte peut monter au double de la cible du noyau (`DEALLOC_VNODE_ONLY_OVERFLOW`), et près de ce plafond le noyau tue des processus (`memorystatus_kill_on_vnode_exhaustion`). La cible vient de l'arbre matériel (`kern.maxvnodes`, 1 024 par défaut pour le noyau `xsmall`), inconnue d'ici : 256 Mo ne sont pris que si `kern.maxvnodes` et `kern.num_vnodes` se lisent, que les fichiers en plus font au plus 2 % de la cible et que le compte reste sous la cible ; sinon 1 024 comme avant, avec les deux valeurs dans la ligne « guest memory in N files ». Corrigés avec : `GX_MAX` de 64 à 256 (segments hors fenêtre), cache d'objets de fichier de 0060 de 64 à 1 024 entrées. Limite : une synchronisation périodique du système, s'il en fait une, écrit toujours les pages sales. `S2A_RB_GUEST_FILE_DRT=0` ; `S2A_GUEST_FILE_CHUNK_MB` posé l'emporte.

**0652** : « window files MiB: in memory, dirty » dans la ligne « memory by VM tag across the process » : ce qui attend un pageout ou une synchronisation après 0650.

**0651** : `referenced_pages` dans `[rb-guest-pages]` : pages lues d'avance par 0644, résidentes et référencées (`MINCORE_REFERENCED`, bit de la page physique : touchée par n'importe quel mapping, ou placée dans la file active comme le fait une lecture à la demande). Référencée veut dire que la page a servi. C'est une borne basse de la consommation de la lecture anticipée si le conseil laisse ses pages non référencées : la lecture générique de XNU les vieillit (`CL_AGE`), mais `F_RDADVISE` relève du système de fichiers et le code d'APFS n'est pas public ; contrôle unique sur l'appareil : conseiller une page de fichier jamais touchée, puis `mincore` (0x1 sans 0x2 attendu). Un accès du GPU par un tampon câblé peut ne pas poser le bit.

**Pages rendues par le jeu** (#258, rendues sans perforation) : en fin de session, 548 132 pages de 16 Kio en attente pour FE, 82 675 pour Zelda. Leur contenu est mort, mais reste sale : le fil de pageout l'écrira sous pression. Le jeter (`MADV_FREE`, qui sous XNU nettoie la page sans l'écrire) exige qu'aucun alias d'une page rendue ne survive : le tas et `UnmapPhysicalMemory` refusent les pages prêtées (`attr_any`), mais les alias d'émulation d'écriture ne sont pas exclus d'ici. Non fait ; 0652 dira combien de pages sales attendent.

### 4.2 Axe 2 : admission coordonnée du travail facultatif (0649)

État des portes : le gouverneur publie des parts par classe (préchargement, staging, stockage facultatif, pipelines) tirées d'un plan de min(512 Mio, marge / 8) ; la lecture anticipée des voisins réserve dans la part de préchargement (`g_pa_pending`) et la rend en s'exécutant ; les caches de textures facultatifs se partagent la part TEXTURE ; le réarmement FI et la lecture anticipée sont retenus en état thermique ≥ 2 ou sous pression prédite (`rb_pa_thermal_hold`) ; les coupes anticipées de 0642 s'arrêtent en Serious ; l'avance de 0640 ne travaille qu'au palier NORMAL, avec au moins 2 304 Mio de marge après chaque texture, 512 Mio au plus, rien en Serious. Les trois allocateurs MTL4 (~51 Mo) ne sont pas une cible.

**0649** : `[RB-MEM-CLASS]` ajoute `uploads_ahead` et `stencil_planes` ; le registre de l'avance se solde aussi après l'arrêt de son juge. Observation seule.

Essai écarté après relecture : faire puiser l'avance et la lecture des voisins dans la même part de préchargement. Ce ne sont pas les mêmes ressources (mémoire Metal résidente, déjà vue par la marge mesurée, contre lectures en vol dans le cache de pages, hors empreinte). Le couplage aurait plafonné l'avance à 64-128 Mio au lieu de 512 sans mesure, et un registre périmé après l'arrêt du juge pouvait couper la lecture des voisins pour la session. La place de l'avance est la part de stockage facultatif (classe TEXTURE), comme nouveau propriétaire à côté des caches de réutilisation ; cela redistribue la part des autres caches et demande d'abord les mesures de 0640 (`[rb-texpre]`, deuxième session d'un titre). Reste aussi ouvert : les demandes de pages de 0640 au pager (32 Mio par image au plus) ne passent par aucune voie de lecture anticipée jugée.

### 4.3 Axe 1 : trafic d'attachements (0648)

`[rb-pass-cuts]` : fins de passe par site d'appel et continuations refusées par première condition en échec, à côté de `[rb-attach-why]` (0643). MKW 830/855 : la passe principale 1248×700 rouverte 6 à 11 fois par image, environ 100 passes par image qui chargent et écrivent tous leurs attachements. Aucune règle élargie et aucun mode tuile réactivé sans ces chiffres : la vivacité d'un attachement reste improuvable avec les poignées NVN2 sans liaison en mémoire du jeu.

### 4.4 Axe 3 : mémoire compressée de MKW

1 161 à 1 308 Mo compressés (`TASK_VM_INFO`) en 855 ; le parcours par étiquette VM attribuait environ 816 Mio à `MALLOC_SMALL`. Le recensement existant suffit pour aller plus loin et n'était pas activé : `S2A_RB_HEAP_CENSUS=1` écrit, toutes les 5 minutes, les zones malloc (`size_in_use`, `size_allocated`) et les propriétaires instrumentés (tables de traduction, enregistrements de pages, vues de textures, table des pipelines, enregistrements de commandes) ; `S2A_RB_HEAP_CENSUS_GUARD=0` passe à une minute, plus coûteux. Aucun patch.

### 4.5 Axe 5 : coordination thermique anticipée

La sonde GPU à cadence adaptative (0525, 0538) et le prédicteur (0544, actif par défaut sur le chemin Metal 4 hébergé) existent. Journaux 855 : une seule transition (MKW, « watch » puis « normal » vers les images 1 333-1 454), aucune pour Zelda et FE. Rien à régler sans trace : `S2A_RB_ENERGY_PREDICT_DIAG=1` journalise chaque sonde. La plus grosse source de chaleur évitable trouvée est l'écriture forcée de l'axe 4 (CPU système de la machine à 37-51 % ; Zelda passait de Nominal à Fair dans sa première demi-minute). Aucune fréquence forcée, aucun état thermique masqué.

### 4.6 Axe 6 : CPU des menus

MKW 855, images 300-600 : 2,21 W, 2,5 cœurs (60 % sur cœurs P), 3 430 réveils par seconde ; le fil qui cède le plus (nx-81) cède 30 321 fois pour 22 ms de CPU en 5 s. Les fils les plus coûteux (nx-89, nx-90, nx-91 à ~0,26 cœur chacun, nx-93 à 0,21) font du travail, pas des scrutations. Capture : `S2A_CPUPROF=<début s>:<durée s>` et `S2A_CPUPROF_THREAD=<nom>`, 20 s dans un menu. Aucun patch.

### 4.7 Axe 7 : durée de vie des blocs d'arguments

MKW 855 en course (images 3 000-4 200, par 300 images) : 222 000 à 292 000 reconstructions complètes (750 à 970 par image), dont 90 000 à 122 000 au premier usage dans une pièce, 71 000 à 95 000 pour un shader qui ne garde rien ou lit une table par dessin, 36 000 à 45 000 hors sommets et fragments ; 264 000 à 569 000 partielles, 90 000 à 129 000 réutilisations. Soumission : 6,0 à 8,0 ms de CPU par image pour 1 225 à 1 495 dessins. Un bloc vit dans la mémoire d'image de sa soumission, rendue au GPU à la fin de celle-ci ; le réutiliser plus tard demande une arène persistante retirée par fences et la preuve que chaque ressource référencée est inchangée (protections de 0627). Risque de bloc périmé ; enjeu estimé à quelques pour cent du CPU de soumission. Non fait.

### 4.8 Axe 8 : fragmentation des tas sparse (0653)

`[RB-MEM-GOV] sparse` ajoute `free_tiles`, `tail_free_tiles`, `tail_tiles`, `heap_tiles`, lus à la fin du balayage (après un retrait, ceux du nouveau dernier tas). Lecture : `free_tiles − tail_free_tiles ≥ tail_tiles − tail_free_tiles`, avec `tail_free_tiles < tail_tiles`, est une fragmentation que la règle de retrait ne défait pas seule (`tail_tiles − tail_free_tiles` compte les tuiles mappées et celles que le GPU n'a pas encore rendues) ; 0646 doit la faire disparaître si le jeu démappe des tuiles. `heap_tiles` est le pas des numéros de tuiles, pas la taille d'un tas. MKW 855 n'en a pas (16 tas pleins).

### 4.9 Axe 9 : coordination des mécanismes

| Mécanisme | Ressource partagée | Porte | Interaction surveillée par |
| --- | --- | --- | --- |
| 0640 avance de textures | mémoire Metal résidente | palier NORMAL, marge mesurée, 512 Mio, arrêt en Serious | `[RB-MEM-CLASS]` `uploads_ahead` (0649), `[rb-texpre]` |
| voisins lus d'avance | lectures en vol (cache de pages) | part de préchargement du gouverneur | `[RB-MEM-CLASS]` `prefetch_pending` |
| 0642 coupes anticipées | génération de mémoire d'image (blocs d'arguments) | arrêt en Serious | `[rb-overlap]`, `[rb-args]` |
| 0639 tuple temps réel | énergie CPU | rendu au-delà de Fair | `[rb-rt]`, `[能耗]` |
| 0645 scrutations chaudes | latence des fils secondaires | ≤ 250 µs | `polls while hot` |
| 0650 fichiers de 256 Mo | pages sales en mémoire | pageout du système | `[写盘]`, ligne VM (0652) |
| FI, lecture anticipée | énergie, mémoire | `rb_pa_thermal_hold` | `[RB-ENERGY-V2]` |

`[rb-overlap]` dit si le GPU attend du travail non traduit (« affamé ») ou retenu ; c'est lui qui décide entre plus de coupes (0642) et une présentation hors file.

### 4.10 Axe 10 : protocole de validation

- **Trois fenêtres appariées** par interrupteur : A (activé), B (`=0`), A, même sauvegarde, même scène, même durée depuis le lancement, téléphone revenu à l'état thermique 0 avant chaque fenêtre.
- **Endurance** : une session de 30 minutes par titre, relevés à 1, 5, 10, 20 et 30 minutes : FPS natifs et affichés séparés, durées d'image p50/p95/p99, temps par état thermique, puissance CPU (`[能耗]`), GPU occupé, écritures par 10 s (`[写盘]`), page-ins, mémoire compressée, empreinte, `os_proc_available_memory`, continuité audio.
- **Courses de référence** : MKW Coupe Champignon 150cc (4 circuits) ; Zelda chargements, changements de scène et exploration ; Fire Emblem rendu, stabilité et continuité audio.
- **0650 en premier** : écritures par 10 s des deux premières minutes de Zelda et de FE (attendu : de 1,5-3,2 Go vers quelques dizaines de Mo tant que la machine ne sort pas de pages), ligne « guest memory in 156 files of 256 MB » avec `kern.maxvnodes` et `kern.num_vnodes` (si la garde a gardé 1 024, la raison y est), « window files MiB » (0652), pageouts de la machine, part du CPU système, images longues des chargements. Contrôle : `S2A_RB_GUEST_FILE_DRT=0` doit redonner les 2-3 Go. L'interrupteur n'est lu qu'à la réservation de la fenêtre : le poser dans l'environnement du processus ou l'`env.txt` du conteneur, pas dans celui d'un jeu, et vérifier la ligne. Sur Mac, forcer 256 Mo par `S2A_GUEST_FILE_CHUNK_MB` peut buter sur la limite de descripteurs (256) avant qu'elle soit relevée, et laisser la fenêtre anonyme.
- **0640 et 0649** : `[rb-texpre]` (`ahead`, `first_used_MiB`, `gate_mem`, `stopped`) et `[RB-MEM-CLASS]` (`uploads_ahead`, qui doit redescendre après un arrêt), à la deuxième session de Zelda : donnée d'entrée d'une part TEXTURE pour l'avance.
- **Lignes d'observation** (0648, 0651, 0652, 0653) : relevées dans toutes les sessions ; elles n'agissent pas sur le rendu.
