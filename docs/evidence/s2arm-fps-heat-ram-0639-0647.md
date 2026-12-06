# S2Arm — leviers FPS, chaleur et RAM, patches 0639-0709 (30 novembre-1er décembre 2026)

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

## 5. Lot 0654-0657 : Pareto du travail obligatoire, copies de profondeur

Base : moteur 0653 compilé (run 46435829813). Mandat : la même image avec moins de travail GPU, CPU, mémoire et énergie, sans baisse de résolution, de fréquence d'images ni de rendu. Le nombre de patches n'est pas un critère. Chaque patch a son interrupteur `S2A_RB_*` ; à `0`, il redonne le comportement de 0653. **Rien n'est mesuré sur iPhone** : les chiffres viennent des journaux 855 (moteur 0618), les potentiels sont des bornes calculées, pas des gains.

### 5.1 Pareto des coûts (journaux 855)

| Poste | Donnée 855 | Chemin critique | Part évitable visée | Classement |
| --- | --- | --- | --- | --- |
| GPU en régime lent (cadre) | MKW en course, image 4200 : GPU p50 30,1 ms pour 43,2 ms d'image, 121 passes par image ; GPU occupé 800 ms/s contre 457 en régime rapide ([mur de puissance](s2arm-power-wall.md)) | oui, le GPU limite | le travail par image (lignes suivantes) ; la fréquence ne se règle pas | — |
| Copies de profondeur lue dans sa propre passe (#387) | MKW 1 667 à 7 418 par 300 images (5,6 à 24,7 par image) ; Zelda 2 994 à 3 628 (10 à 12) ; FE 557 à 971 (1,9 à 3,2) | oui : copie dans la file et fin de la passe ouverte | les copies refaites alors que la profondeur n'a pas été écrite | **MAJEUR**, 0654-0657 |
| Effacements atterris dans une passe à part | MKW 2 735 par 300 images (9,1 par image) contre 594 repris par la passe suivante ; FE environ 17 par image | oui | écriture puis relecture de la cible quand la passe suivante aurait pu reprendre l'effacement | **STRUCTURANT**, données `[rb-attach-why]` (0643) |
| Chargements et écritures d'attachements | MKW 275 Mo chargés, 304 Mo écrits par image (logiques) ; passe principale rouverte 6 à 11 fois | oui | `dontCare` ou mémoire sans stockage là où la vivacité est prouvée | **STRUCTURANT** ; mode tuile global **REJETÉ** |
| CPU de soumission | MKW 6 à 8 ms par image pour 1 225 à 1 495 dessins ; 750 à 970 blocs d'arguments reconstruits entièrement par image | quand le GPU attend du travail non traduit | réutilisation d'un bloc entre soumissions | **STRUCTURANT** |
| Écritures flash au début de Zelda et FE | 1,5 à 3,2 Go par 10 s, CPU système 37 à 51 % | CPU, chaleur | réécritures forcées | **MAJEUR**, fait (0650, § 4.1) |
| CPU des menus | MKW 2,21 W, 2,5 cœurs | non | travail des fils du jeu | **SECONDAIRE**, profil `S2A_CPUPROF` |
| Mémoire compressée | MKW 1 161 à 1 308 Mo | indirect | à attribuer | **SECONDAIRE**, `S2A_RB_HEAP_CENSUS=1` (§ 4.4) |

Recalcul du potentiel d'attachements, en octets logiques par image de MKW (la mémoire réelle en voit moins : compression sans perte, tuiles partielles) :
- copies de profondeur : 5,6 à 24,7 copies × (lecture + écriture de la profondeur copiée : 7,0 Mo à 1248×700 en 32 bits, 1,7 Mo à 624×350, 0,4 Mo à 312×175) = 2 à 173 Mo, plus, pour chaque copie faite dans une passe ouverte, l'écriture et le rechargement des attachements de cette passe ;
- effacements atterris seuls : 9,1 × (écriture puis relecture de la cible, 7,0 Mo pour une cible de 1248×700 en 32 bits par pixel) = jusqu'à 64 Mo.

Ces deux postes suffisent à couvrir l'ordre de grandeur de 65 à 130 Mio par image visé. La part réellement évitable dépend des raisons comptées par `[rb-dsnap-why]` (0654) et `[rb-attach-why]` (0643) sur l'appareil.

### 5.2 Fiches

**A1. Copies de profondeur (MAJEUR ; 0654-0657).**
- **Cause.** Metal laisse indéfinie la lecture d'une texture attachée à la passe ouverte. Un dessin qui lit la profondeur de sa passe ferme donc la passe, copie la profondeur et lit la copie (#387). Un cache garde la copie tant que rien n'écrit la profondeur. Trois règles le vidaient sans écriture :
  - chaque début de pièce de soumission : MKW en ouvre environ 33 par image (9 920 pièces par 300 images, pour une dizaine d'appels de soumission par image : 6 920 pièces suivent une autre pièce du même appel) ;
  - chaque mouvement des tables de sérials, même d'une autre texture (MKW 17 par image, Zelda 89) ;
  - un cache de deux places, alors que MKW lit trois profondeurs (1248×700, 624×350, 312×175).
- **Preuve.**
  - Journaux 855 (comptes ci-dessus et lignes « same-pass depth sampling »).
  - Simulation hôte de la règle de remplacement, trois profondeurs lues tour à tour : 90 copies sur 90 lectures avec deux places, 3 avec quatre.
  - La part de chaque cause sur l'appareil n'est pas connue : 0654 la compte.
- **Part du chemin critique.** La copie est encodée dans la file du jeu, et la passe fermée doit écrire puis recharger ses attachements : tout est sur le GPU, qui limite en course.
- **Potentiel quantifié.** Borne : 2 à 173 Mo logiques par image de MKW, plus les fermetures de passe (§ 5.1). Part évitable : les copies classées `submission`, `table_moves` et `evicted`.
- **Modification.**
  - 0654 compte la raison de chaque copie.
  - 0655 garde les copies d'une pièce de soumission à l'autre.
  - 0656 garde une copie quand seuls les sérials d'autres textures ont bougé.
  - 0657 passe le cache à quatre places.
  - Interrupteurs : `S2A_RB_DSNAP_WHY`, `S2A_RB_DSNAP_KEEP_SUBMIT`, `S2A_RB_DSNAP_SCOPED`, `S2A_RB_DSNAP_WIDE`.
- **Coût secondaire.**
  - Deux copies résidentes de plus : 0,2 à 4,4 Mo chacune aux tailles de MKW.
  - La texture source d'une copie gardée reste tenue tant que la copie est valide et lue. Elle est rendue au plus tard après 64 pièces de soumission sans lecture (environ 2 images en MKW, raison `aged`), ou dès un événement de pression mémoire.
  - Une vue de la copie est refaite à la première lecture de chaque soumission.
  - Une lecture atomique par recherche.
- **Risque.** Une copie périmée donnerait un artefact (halos, particules douces, brouillard, ombres).
  - Ordre GPU : tout passe par la file Metal unique, et la première passe d'un nouveau tampon de commandes ouvre par une barrière complète.
  - Écritures rejouées (dessins, effacements, copies, écritures de tampons sur son stockage, cibles couleur sur son stockage, dispatchs, attentes) : elles rendent toujours la copie périmée.
  - Écritures hors du rejeu d'une texture de format profondeur ou stencil (téléversement entier ou par régions, report de texels d'une texture devenue empaquetée) : elles avancent un compteur, et la copie d'une soumission antérieure est refaite.
  - Plan stencil séparé (`rb_stencil_plane.inc`, actif par défaut sur A18 Pro), rafraîchi depuis sa profondeur sans écriture rejouée : il périme les copies faites de lui, quelle que soit la règle (défaut déjà présent dans la base, à l'intérieur d'une pièce).
  - Tampon de commandes en erreur, même non fatale (victime d'une autre faute, soumissions ignorées en arrière-plan) : toutes les copies sont périmées dès que le gestionnaire de fin du tampon l'a compté (relu à chaque début de pièce et à chaque lecture d'une copie antérieure). Une pièce encodée avant peut encore lire une copie que ce tampon n'a pas écrite, comme elle lit la profondeur que ses dessins n'ont pas écrite : une à deux images après une erreur.
  - Textures de profondeur partagées avec GL, que GL dessine sur sa propre file : la règle est coupée dès la première.
  - Mode tuile (effacements hissés hors du rejeu), `S2A_RB_TESS_DSNAP_STALE=0`, pool de copies non partagé, `DM_NVN_DSNAP_STRICT` : règle coupée.
  - Profondeur dans un pool sparse ou virtuel : la copie ne passe pas d'une soumission à l'autre.
  - Identité de la source : elle est tenue, donc aucune texture créée plus tard ne peut prendre son adresse.
  - Vues : elles sont recréées à la première lecture de chaque soumission.
  - À l'intérieur d'une soumission, rien ne change par rapport à avant.
  - Course acceptée : un téléversement fait entre la recherche dans le cache et l'ouverture de la passe suivante ne vient que d'une écriture du jeu postérieure au travail qu'il a déjà soumis ; ce travail ne pouvait pas compter la voir.
- **Validation.** Voir § 5.3.
- **Résultat.** Non mesuré.

**A2. Effacements atterris dans une passe à part (STRUCTURANT, sans patch).**
- **Cause.** Un effacement en attente atterrit dans une passe à lui dès qu'arrive une opération que `lc_keeps` ne garde pas (40 codes gardés). Les autres sont : dispatch, copies de textures, effacement et dessin de texture, attentes et signaux, fin de liste, compteurs, et constantes poussées hors `S2A_RB_LC_KEEP_PUSH`.
- **Preuve.** MKW : 9,1 par image ; FE : environ 17. Ni l'opération qui les fait atterrir ni sa fréquence ne sont connues.
- **Potentiel.** Jusqu'à 64 Mo logiques par image en MKW (§ 5.1).
- **Décision.** Chaque code à garder demande sa preuve d'ordre :
  - une attente ou un signal publie l'effacement à un autre lecteur ;
  - une copie ou un dispatch peut lire la cible.
  - `[rb-attach-why]` (0643) dit lequel domine ; on n'élargit rien avant cette mesure.

**A3. Vivacité des attachements (STRUCTURANT ; mode tuile global REJETÉ).**
- Les poignées NVN2 sans liaison, lues en mémoire du jeu, empêchent de prouver qu'une cible ne sera plus lue.
- Retirer une écriture sans cette preuve peut effacer une image lue plus tard.
- Il faudrait résoudre, côté CPU, les poignées stockées en mémoire uniforme, sans changer la sortie du traducteur.
- Données d'entrée : `[rb-pass-cuts]` (0648) et `[rb-attach-why]` (0643).

**B. Mémoire unifiée (SECONDAIRE pour ce lot).**
- Les duplications établies par l'audit 0370-0603 ont été traitées : 0604-0618, puis 0640, 0646, 0649 et 0650.
- Les journaux 855 n'en montrent pas d'autre qui soit dominante.
- Effets de ce lot :
  - les copies évitées retirent aussi leur trafic mémoire ;
  - le coût mémoire de 0655 et 0657 est borné (fiche A1).

**C. Parallélisme CPU/GPU (SECONDAIRE jusqu'à mesure).**
- `[rb-overlap]` (0641) sépare le GPU « affamé » du GPU « retenu » ; 0642 coupe plus tôt.
- Sans cette ligne mesurée, plus de coupes ou une présentation hors file restent des paris.
- Aucun patch.

**D. Blocs d'arguments entre soumissions (STRUCTURANT).**
- **Coût actuel.** 750 à 970 reconstructions complètes par image en course, sur 6 à 8 ms de CPU de soumission.
- **Ce qu'il faudrait.** Une architecture de réutilisation demande :
  - une arène persistante, retirée par fences de la file unique ;
  - des blocs immuables indexés par contenu ;
  - une version par ressource référencée, contrôlée à chaque réutilisation (protections de 0627) ;
  - des générations de session ;
  - une mémoire bornée.
- **Risque.** Un bloc périmé (interdit).
- **Décision.** Non fait : la part de la reconstruction dans les 6 à 8 ms n'est pas mesurée, et le gain ne dépasse pas cette part.

**E. Mémoire compressée et écritures.**
- Écritures : traitées par 0650.
- Mémoire compressée : le recensement existant est à activer (§ 4.4).
- Le stockage adossé aux fichiers reste en place (risque de terminaison iOS sans lui).

**F. Énergie du travail obligatoire.**
- Le régime lent (GPU p50 de 12 à 34,2 ms en MKW) est le premier poste d'énergie.
- Le seul levier sans compromis est de retirer du travail par image (A1, puis A2 et A3 après mesure).
- Menus à 2 W : travail des fils du jeu (§ 4.6).
- Aucune fréquence forcée, aucun état thermique masqué.

**Rejetés.**
- Mode tuile global.
- Baisse de résolution ou plafond de fréquence d'images.
- Retrait du fichier de sauvegarde de la mémoire invitée.
- `MADV_FREE` des pages rendues (alias non exclus).

### 5.3 Validation de 0654-0657

- **Lecture des causes.** `[rb-dsnap-why]` à chaque rapport de 300 images (`S2A_RB_DSNAP_WHY=0` la coupe). Elle donne les copies par raison (dont `out_of_band` et `aged`) et les lectures :
  - d'une copie d'une soumission antérieure (0655) ;
  - d'une copie gardée malgré les mouvements d'autres sérials (0656) ;
  - d'une place qu'un cache de deux places avait perdue (0657 ; borne basse, les places périmées entre-temps n'étant pas vues).
- **A/B en fenêtres appariées** (§ 4.10), pour chaque interrupteur seul puis pour les trois :
  - `S2A_RB_DSNAP_KEEP_SUBMIT=0` ;
  - `S2A_RB_DSNAP_SCOPED=0` ;
  - `S2A_RB_DSNAP_WIDE=0`.
- **Scènes.**
  - MKW Coupe Champignon 150cc (trois profondeurs lues).
  - Zelda en exploration (mouvements de tables).
  - Fire Emblem en combat.
- **Relevés.**
  - Copies par image et leurs raisons.
  - Passes par image ; fins de passe de `fb_prepare_` (`[rb-pass-cuts]`).
  - GPU p50/p95, FPS natifs et affichés séparés, temps avant le régime lent.
  - Énergie par image (`[能耗]`).
- **Attendu.** `submission` proche de 0, sauf profondeur sparse ou virtuelle ; `table_moves` et `evicted` en baisse.
- **Image.** Les effets qui lisent la profondeur (halos, particules, brouillard, ombres) sont comparés de près entre A et B.
  - Au moindre écart, couper l'interrupteur en cause et relever la scène.
  - `S2A_RB_DSNAP_WHY` n'agit pas sur le rendu.

## 6. IPA 857 : course MKW à 30 i/s, lot 0658-0661

Journaux fournis le 30 novembre : MKW (`0400C3F00006E000`, 4 422 images), Zelda (`0400486024DEC000`, 7 200), Fire Emblem (`04007EF01F8AE000`, 3 000), moteur 0657 (lignes `[rb-overlap]`, `[rb-dsnap-why]`), A18 Pro, Metal 4. Les profils joints sont ceux du 28 novembre (même taille au bit près) : ils ne mesurent pas la 857. Référence de comparaison : un journal MKW du 28 novembre, moteur antérieur à 0524 (pas de `[RB-ENERGY-V2]`), état thermique 2 du début à la fin. Sessions non appariées, une par version : constat, pas mesure de gain.

### 6.1 Ce que montrent les journaux

| Course MKW, par image | Ancien moteur (thermique 2, fenêtres 2400-3600 et 4500-6300) | 857 (thermique 1, fenêtres 2700-4200) |
| --- | ---: | ---: |
| Image p50 | 18,3-24,6 ms | 26,6-29,4 ms |
| Présentations par seconde | 38-52 | 27,6-33,6 |
| Soumission et présentation p50 | 12,8-18,3 ms | 7,8-11,6 ms |
| Horloge du fil de soumission | 1,36-1,41 GHz | 2,05-2,48 GHz |
| GPU p50 | 11,0-15,9 ms | 11,7-12,8 ms |
| Sommeil du jeu sur une barrière GPU | 3,9 ms | 15,6 ms |
| Premier travail GPU après le début d'image (médiane `[rb-itv]`) | 4,5-5,8 ms | 17,6 ms |
| Fin du travail GPU après la présentation | 4,0-4,7 ms | 16,9 ms |
| GPU sans travail déjà remis (`held_ms`) | non mesuré | 13,9-17,6 ms |

- Le jeu attend la barrière de l'image précédente avant de soumettre la suivante : la durée de l'image est celle de l'étalement GPU. En 857 le travail d'une image s'étale sur 25,1 ms (médiane de 139 images) pour 12,0-14,4 ms de calcul.
- Le CPU n'est pas en cause : la fin de chaque appel de soumission attend le fil d'encodage 0,05 ms en moyenne (`[rb-piece]`), tous les tampons sont donc soumis à Metal avant la présentation. L'attente est entre l'envoi et le démarrage GPU.
- Le fil de soumission étant devenu deux fois plus rapide que dans l'ancien journal (état thermique meilleur, lots CPU), les tampons arrivent plus vite que le GPU ne les démarre : avant, chaque tampon trouvait le GPU libre.
- Zelda et Fire Emblem ne sont pas dans ce cas : GPU saturé, 31-40 ms de calcul par image, 3,7-6 ms d'attente pour 8,7-9,3 tampons. Leur plafond est le travail GPU.
- La cause exacte de l'attente (retour d'achèvement, opération de file entre deux envois, réveil du GPU) n'est pas lisible dans ces journaux. La ligne `[rb-commit-batch]` de 0658 la mesure.

### 6.2 Correctif et preuve attendue

0658 regroupe en un envoi les tampons soumis derrière du travail en cours, et laisse l'appareil décider par essai alterné ; 0659 allège le gestionnaire d'achèvement. Détail, interrupteurs et limites : [registre](../../build-utils/s2arm/engine/README.md#0658-0661---ipa-857--le-gpu-attend-du-travail-déjà-soumis-les-fichiers-de-256-mo-jamais-pris-30-novembre).

Borne du gain, sous l'hypothèse d'un délai par envoi : avec 2 à 4 envois par image au lieu de 9, l'étalement GPU passerait de 25 à 16-20 ms, soit 45-55 présentations par seconde dans cette scène. **60 i/s tenus en course ne sont pas attendus de ce seul lot** : le GPU y prend 11,7-12,8 ms au p50 et 16,5-34 ms au p95.

À lire dans le prochain journal MKW, même course :

1. `[rb-commit-batch] trial 1 ended …` : durées d'image avec et sans lots, et le verdict `kept` ou `left off`.
2. `[rb-commit-batch] frame=…` : délai moyen entre la fin d'un envoi et le début du suivant déjà soumis, et s'il suit les gestionnaires ; délai de démarrage sur GPU libre.
3. `python3 tools/s2arm_a18pro/check_gpu_hold.py host.log` : 857 = 7 fenêtres chargées sur 7 retenues (échec). Attendu : moins d'un quart.

Si l'essai coupe les lots, la ligne 2 dit quelle étape prend le temps, et le correctif suivant vise cette étape.

### 6.3 Écritures flash et pages relues : 0650 n'avait pas agi (0660)

Les trois journaux portent la même ligne : `vnode counts not readable (kern.maxvnodes 14000, kern.num_vnodes -1): 1024 as before`. La garde de 0650 demandait les deux compteurs ; iOS n'en donne qu'un à une application. Les fichiers de la fenêtre invitée sont restés à 1 024 Mo.

| Session 857 | Écrit sur la flash | Par 10 s au plus | Relu pendant le jeu, par 10 s | Défauts relus par 10 s |
| --- | ---: | ---: | ---: | ---: |
| Zelda | 24,9 Go | 3,7 Go | 4-132 Mo | 277-4 116 |
| Fire Emblem | 15,8 Go | 3,4 Go | 10-643 Mo | 2 152-59 594 |
| MKW | 2,5 Go | 2,1 Go | 294-613 Mo en course (657-1 022 Mo à l'approche) | 14 808-28 307 en course |

- Les débuts de Zelda et de Fire Emblem écrivent autant qu'en 855 (17,3 et 15,3 Go) : même cause, non corrigée.
- En course MKW, 4,3 Go de contenu invité sont sur fichier pour 0,8-1,1 Go en mémoire : chaque accès hors mémoire est une lecture flash sur un fil du jeu. Les longues images de la course (231 sur 1 700, 13,9 s cumulées) sont à 77 % sans cause GPU ni soumission, avec 25 977 défauts lus du stockage (667 Mo).
- 0660 fait prendre les fichiers de 256 Mo quand le compte est illisible (règle des 2 % de la cible). Attendu d'après le mécanisme de 0650 : plus d'écriture par le fil qui salit une page, donc moins de pages rendues propres puis évincées. **Non vérifié sur appareil : c'est la première exécution réelle de ce chemin.** À lire : la ligne de mappage (256 Mo), puis `[写盘]` (Mo écrits et relus par 10 s) sur les mêmes débuts de session.
- Ce que 0660 ne règle pas : la mémoire physique de MKW (empreinte 4,5 Go, plus le contenu sur fichier). Les fiches communiquées nomment deux leviers absents de ce moteur : `tex_release` (tuiles de terrain gardées deux fois, environ 2,5 Go) et `mem_map_limit` (blocs que le jeu ne rend pas). À porter dans un lot mémoire dédié.

### 6.4 GPU de Zelda et de Fire Emblem : saturé à la taille minimale (0661)

| Partie jouée, 857 | Zelda | Fire Emblem | MKW (course) |
| --- | ---: | ---: | ---: |
| Taille de la scène | 854x480 (plancher du jeu) | 960x540 | 1248x700 à 1920x1080 |
| Dessins par image | 2 200 | 2 486 | 1 388-2 369 |
| Passes par image | 108 | 113 | 129 |
| GPU p50 | 28,6-37,8 ms | 18,1-34,6 ms | 11,7-12,8 ms |
| GPU occupé | 853-903 ms/s | 895 ms/s | 325-416 ms/s |
| État thermique | 1 | 0 puis 1 | 1 |
| Sonde GPU fixe | non mesurée | 0,283 ms à l'état 0, puis non mesurée | non mesurée |
| Écrit sur la flash dans la session | 24,9 Go | 15,8 Go | 2,5 Go |
| CPU pris par d'autres processus | 18 % de 6 cœurs | 26 % | — |

- Zelda est à la taille de scène la plus basse du jeu et le GPU prend quand même 29-38 ms : ce temps ne dépend pas des pixels de la scène. Avec autant de dessins et une scène plus grande, MKW prend 12 ms.
- Le [diagnostic 830](s2arm-power-wall.md) donne pour une même course MKW 12,0 ms de GPU avec la sonde à 0,24 ms et 34,2 ms avec la sonde à 0,82 ms : le GPU bridé par le plafond de puissance est 2,85 fois plus lent. Les 29-38 ms de Zelda et les 31-35 ms de Fire Emblem sont dans cette seconde plage. Fire Emblem prenait 18-23 ms avec la sonde à 0,283 ms, une minute plus tôt.
- **Ce n'est pas prouvé** : 0544 avait coupé la sonde dès l'état Fair, donc aucune fenêtre jouée de ces deux titres ne dit la vitesse du GPU. 0661 la reprend, une fois par ligne.
- Ces deux sessions sont aussi celles qui écrivent 15,8 et 24,9 Go sur la flash avant et pendant le début du jeu, avec un à un cœur et demi pris par d'autres processus (noyau : pagination, écritures). MKW, 2,5 Go, garde son GPU à 12 ms. Trois sessions, une par titre : indice, pas mesure.
- Ce que ce lot fait pour ces deux titres : plus d'écritures forcées (0660), tampons envoyés par lots (0658 : le GPU de Zelda attend encore 3,7-6,1 ms par image du travail déjà soumis, 10 à 15 % de l'image), vitesse du GPU mesurée en jeu (0661).
- Ce qu'il ne fait pas : retirer du travail GPU par passe. Les journaux n'ont aucun temps GPU par passe pour ces titres ; les réductions de l'amont postérieures au pin (`753058809`, `275773709`, `40d24f6d6`, `22f7535c4`, 26 novembre, pipelines et passes de maillage) ne sont ni relues ni portées.
- Lecture du prochain journal : si la sonde reste vers 0,25 ms pendant que le GPU prend 30 ms et plus, c'est du travail GPU à retirer (profil par passe nécessaire) ; si elle monte vers 0,8 ms, c'est le plafond de puissance, et le levier est l'énergie par image.

### 6.5 Fiches de jeux communiquées (nxnative, plumber-racer-2)

- MKW (`plumber-racer-2`, iPhone 18 Pro) : 60 i/s pendant 53-70 s, puis GPU à 21 ms (38 i/s) ou CPU à 2,1 GHz (46 i/s). Même plafond de puissance que le [diagnostic 830](s2arm-power-wall.md), avec un étalement moindre que la 857. `DM_PRESENT_INTERVAL=display` y est signalé sans mesure et fausse la vitesse du jeu à l'intervalle 2 : non repris.
- Fire Emblem (`nxnative`) : 60 i/s par écriture du champ de cadence du jeu, sur Mac. Sur A18 Pro le GPU prend déjà 31-34 ms par image à 30 i/s : non repris.
- Donkey Kong Bananza : titre non fourni dans les journaux, rien de repris.

## 7. IPA 859 : journaux du 30 novembre, lot 0662

Journaux fournis le 30 novembre : MKW (`0400C3F00006E000`, 6 952 images), Zelda (`0400486024DEC000`, 4 200), Fire Emblem (`04007EF01F8AE000`, 1 900), moteur 0661 (lignes `[rb-commit-batch]`, fichiers de 256 Mo, sonde hors Nominal), A18 Pro, Metal 4. Les profils joints sont ceux des 21-26 novembre (IPA 843-844) : ils ne mesurent pas la 859. Une session par titre, non appariée : constats, pas mesures de gain. Les journaux bruts ne sont pas versionnés ; les agrégats ci-dessous en sont tirés par fenêtre de 300 images.

### 7.1 Ce que le lot 0658-0661 a donné

| Attendu de la 859 | Lu dans les journaux |
| --- | --- |
| Fichiers de 256 Mo pris (0660) | Oui, les trois sessions : `guest memory in 156 / 236 files of 256 MB`. Écrit sur la flash : 0-10 Mo par 10 s dans les trois sessions (857 : jusqu'à 3,7 Go par 10 s). Le mécanisme de 0650 est confirmé. |
| Essai des envois par lots (0658) | **Jamais ouvert** : `batches=0 phase=0` à chaque fenêtre des trois titres. La mesure du patch donne la raison : un envoi mis en file démarre 0,01-0,06 ms après la fin du précédent (maximum 1-10 ms), loin des 3 ms par image que l'essai exige. Le temps que `[rb-overlap]` appelle `held` n'est pas dans Metal entre deux envois. `held_ms` vaut 3,0-4,0 ms par image en course MKW (857 : 13,9-17,6) sans qu'aucun lot ait été envoyé. |
| Sonde GPU hors Nominal (0661) | Oui : mesurée aux états 1 et 2 dans les trois sessions. |
| `check_gpu_hold.py` | Sans objet : aucune fenêtre ne remplit plus son critère d'attente. |

### 7.2 Où est la limite, par titre

| Partie jouée, 859 | MKW, course (images 2100-4500) | MKW, après l'image 4600 | Zelda | Fire Emblem |
| --- | ---: | ---: | ---: | ---: |
| Présentations par seconde | 37-54 | 25-31 (le jeu passe à l'intervalle 2) | 20-30 | 21-26 |
| Image p50 | 17,5-21,9 ms | 34,6-40,0 ms | 28-47 ms | 36-45 ms |
| Soumission et présentation p50 | 10,8-16,6 ms | 6,6-8,7 ms | 9,9-27,8 ms | 16,8-21,0 ms |
| CPU du fil de soumission par image | 10,5-16,3 ms | 7,1-8,2 ms | 10,2-20,1 ms | 12,7-18,7 ms |
| Instructions de soumission par image | 38-68 M (27-34 k par dessin) | 41-61 M | 37-75 M (24-36 k par dessin) | 48-66 M |
| GPU p50 | 10,5-14,5 ms | 31,2-37,0 ms | 25,2-36,1 ms | 24,9-35,9 ms |
| GPU occupé | 470-630 ms/s | 860-920 ms/s | 555-893 ms/s | 537-894 ms/s |
| Sonde GPU fixe | 0,27-0,52 ms | 0,80-1,07 ms (0,30 encore dans la fenêtre 4800) | 0,18-0,36 ms | 0,36-0,64 ms |
| État thermique | 2 | 2 | 1 puis 2 | 2 dès la première image |
| Horloge des cœurs de performance | 1,26-1,6 GHz | 2,2-3,7 GHz | 1,22-1,44 GHz | 1,26-1,34 GHz |
| Horloge des cœurs d'efficacité | 1,8-2,0 GHz | 2,2-2,4 GHz | 1,7-2,4 GHz | 1,6-1,8 GHz |
| Puissance CPU du processus | 0,80-0,90 W pour 224-300 % d'un cœur | 0,89-1,56 W pour 123-178 % (1,29-1,56 W à partir de l'image 5400) | 0,44-0,90 W | 0,34-0,45 W |
| Réveils par seconde | 4 500-6 600 | 2 950-3 700 | 11 200-12 300 (4 400-5 700 avant l'état 2) | 2 250-2 300 |

- **MKW en course : la soumission borne l'image, pas le GPU.** Le GPU n'est pas bridé (sonde 0,27-0,52 ms) et n'est occupé qu'à 57-63 %. Le fil de soumission prend 10,5-16,3 ms de CPU par image sur des cœurs de performance tenus à 1,26-1,6 GHz par l'état thermique ; à 3,2-3,7 GHz le même travail (52-61 M d'instructions) prend 7,1-8,2 ms, plus loin dans la même session. Dans ce régime, chaque instruction retirée du chemin de soumission est du temps d'image.
- **MKW après l'image 4600 : le GPU est bridé d'un facteur trois** (sonde 0,30 → 0,92 ms, GPU 10,5 → 31-37 ms pour un nombre de dessins et de passes comparable) et le jeu tombe à l'intervalle 2. Dans le même temps les cœurs de performance remontent à 3,2-3,7 GHz et le processus dépense 1,3-1,6 W de CPU à partir de l'image 5400 pour deux fois moins de travail CPU qu'en course (0,80-0,90 W). Le fil de soumission de MKW est aussi le fil de cadence, qui garde sa contrainte de temps réel à tous les états thermiques (`[rb-rt] owner=acquire`, lignes présentes à l'état 2) ; la limite thermique de 0639 ne porte que sur un fil de soumission distinct du fil de cadence. Que cette puissance CPU pèse sur le budget du GPU bridé est une hypothèse : rien dans le journal ne donne la puissance du GPU. Essai possible sans nouvelle compilation : `DM_RT=0` dans `Documents/env.txt`, même course, à lire dans `[能耗]` (W, horloges), la sonde et les présentations par seconde de la seconde phase.
- **Zelda et Fire Emblem : le GPU travaille, il n'est pas bridé** (sonde 0,18-0,36 et 0,36-0,64 ms pour 25-36 ms de GPU par image), et la soumission prend en plus 10-20 ms de CPU par image à 1,22-1,44 GHz. Sans temps GPU par passe, le travail à retirer n'est pas localisé. Fire Emblem tient son fil de soumission à 25-29 % sur les cœurs de performance.
- **Chauffe** : état 2 atteint en une trentaine de secondes dans MKW (parti de l'état 1), dès la première image dans Fire Emblem (téléphone déjà chaud des sessions précédentes). L'horloge des cœurs de performance cède la première, le GPU ensuite.

### 7.3 Mémoire unifiée

- MKW en course : empreinte 4,2-4,65 Go, dont 2,4-2,8 Go de mémoire Metal résidente et 1,1-1,2 Go compressés (taille logique) ; 3,7-3,9 Go de contenu invité sur fichier, dont 0,77-1,0 Go en mémoire ; 2,2-2,5 Go de marge sous le plafond du processus.
- **Les pages relues de la flash restent la première cause des longues images** : MKW 171 longues images sur 343 (11,6 s sur 18,2 s) avec au moins 50 pages lues du stockage, 1,74 Go lus pendant les longues images ; Zelda 144 sur 769 (19,1 s sur 55,2 s) ; Fire Emblem 63 sur 119 (6,9 s sur 10,5 s). Dans les longues images détaillées, ces pages sont lues hors soumission et présentation (code du jeu), pas par les téléversements de textures.
- En course MKW (images 2700-4550) il reste 67-238 Mo relus et 2 500-11 900 pages par 10 s, 503-519 Mo vers l'image 2000 (857 : 294-613 Mo) ; au début de session 0,9-1,6 Go par 10 s.
- Le conseil de lecture anticipée des plages du jeu (0593, 0644) est refusé pour chaleur dès l'état 2 : 23 969 refus dans la session MKW, 10 073 dans Fire Emblem où **rien n'a été conseillé de toute la session**. Son juge (MKW, avant l'état 2) : 629 pages jugées, 337 présentes ensuite, 178 référencées (28 %). Lever ce refus ferait lire trois pages sur quatre pour rien d'après ce seul échantillon : non changé.

### 7.4 Lot 0662 et expériences écartées

Méthode : boucle modifier, vérifier, garder ou écarter sur l'arbre du moteur 0661 (amont `6b6a5715` et 653 patchs), dans un conteneur Linux. Vérification : le banc `tools/s2arm_a18pro/c_benches/bench_core.c` compilé contre l'arbre de référence et l'arbre candidat, sommes de contrôle identiques par module, ASan et UBSan, puis instructions et défauts de cache comptés par cachegrind (déterministe ; indice 1000 pour la référence) ; garde : les 59 tests C portables du moteur ; contrôle tenu à l'écart obligatoire avant de garder. Les mesures sont des comptes d'instructions x86-64 sur un hôte : **rien n'est mesuré sur iPhone**.

| Itération | Expérience | Résultat | Décision |
| ---: | --- | --- | --- |
| 1 | Un dispatch ne périme que les copies de profondeur qu'il peut écrire (0662) | Règle prouvée sur l'hôte (test unitaire, colle compilée contre des doublures). Le premier modèle du banc créditait 3,0 → 0,06 copie par image ; il ne réécrivait pas la profondeur d'une image à l'autre. Recalibré sur le journal (3,0 copies par image pour trois attaches) : aucun gain dans le cas calibré, 6,0 → 3,0 dans la borne haute. | Gardé comme candidat sans gain hôte mesurable, avec compteur ; crédit d'indice retiré |
| 2 | Seau à une multiplication pour les clés de 8 octets (`nvn_hmap.h`) | Banc : M02 −18,4 %. Contrôle tenu à l'écart (15 familles de clés, 5 tailles) : pointeurs espacés de 48 octets 1,34 → 3,39 sondages, pages de 16 Kio à 1,5 M d'entrées 2,25 → 19,1. | Écarté, retiré |
| 3 | Correctifs de la relecture indépendante de 0662 et recalibrage du modèle | Indice 1000,2 (bruit du banc : ±0,3) | Correction, pas un gain |

Ce que les journaux ne permettent pas de décider, et la donnée qui le permettrait : un profil CPU du moteur courant (la capture `cpuprof.txt` existe ; les dernières datent de l'IPA 844, avant le mémo de `prog_get` et la série 0470-0661) pour répartir les 27-34 k instructions par dessin ; un temps GPU par passe pour Zelda et Fire Emblem ; la part des copies de profondeur qu'un dispatch force seul (`[rb-dsnap-dispatch]`, patch 0662).

## Historique clôturé

Les journaux et mesures des anciennes boucles de recherche ont été retirés. Les observations physiques datées précédentes ne valident pas le moteur actuel ; partir du pin courant et de nouveaux essais comparables.
