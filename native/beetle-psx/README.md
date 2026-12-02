# Beetle PSX (10e4b0c6) : Lightrec avec l'interface JIT de RewindBox

Correctif `lightrec-jit-abi.patch` (18 fichiers, +1066/−135), un `git diff` contre
[libretro/beetle-psx-libretro@10e4b0c6](https://github.com/libretro/beetle-psx-libretro/tree/10e4b0c6ceae20daa65ddf436a4445dddd0982d2).
Il active le dynarec Lightrec pour `platform=ios-arm64`, cœurs `mednafen_psx_hw` et `mednafen_psx`, sous le contrat
de `packages/libretro_internal_bridge/ios/Classes/RewindBoxLibretroJit.h` : code écrit seulement par la vue RW,
exécuté seulement à RX, `flush(rx, n)` après écriture, jamais de RWX, jamais de `mprotect` ni de mappage
exécutable par le cœur. Sans interface installée, aucun code n'est généré.

- **En-tête ABI** : hors du correctif, copié par la compilation dans `rewindbox/RewindBoxLibretroJit.h` (racine du
  cœur), inclus par `libretro.c`. Empreintes, compilation et exports : `source.json`.
- **Licences** : fichiers Beetle/Mednafen GPLv2 ou ultérieure (en-têtes « version 2 … or any later »), Lightrec
  LGPL-2.1-or-later (SPDX), GNU Lightning LGPL-3.0-or-later, en-tête ABI MIT. Avec Lightning, le binaire est
  distribué sous GPLv3 ; `libretro_source_cores.py` copie `deps/lightrec/COPYING`, `deps/lightning/COPYING.LESSER`
  et `deps/lightning/COPYING` dans `Libretro-Licenses/` et réécrit la ligne du cœur dans `LIBRETRO_CORES.txt`.

## Ce que change le correctif, et pourquoi

| Partie | Lignes | Changement |
|---|---|---|
| GNU Lightning (7 fichiers) | +70/−11 | `jit_set_code_exec(offset)` : le code écrit à `ptr` s'exécute à `ptr + offset`. Champ `code.exec` dans `jit_state`. aarch64 : `jmpi`/`calli` absolus convertis, repli MOVZ/MOVK + BR/BLR vers la cible absolue d'exécution, `movi` d'étiquette définie et branche MOVZ de `_patch_at` (+offset), `jit_address()` rend l'adresse d'exécution, pas de `__clear_cache` côté RW quand l'offset ≠ 0. `HAVE_MMAP 0` sous `REWINDBOX_LIBRETRO_JIT` (Lightning ne mappe plus rien) ; `jit_emit()` sans mmap rend `NULL` au lieu de boucler sans fin quand le tampon est trop petit. Offset ≠ 0 refusé hors aarch64. Apple : `jit_flush()` appelle `sys_icache_invalidate()` (le SDK iOS et Xcode n'ont pas de `__clear_cache` : édition de liens échouée au run 45191228672). |
| Lightrec (5 fichiers) | +174/−64 | `lightrec_set_code_exec_offset()` avant `lightrec_init()`. Les allocateurs (TLSF, arènes des workers) ne voient que les adresses RW ; `block->function`, LUT, `c_wrapper`, entrées du dispatcher et points d'entrée internes sont en RX ; RX → RW avant chaque libération. `with_32bit_lut` calculé sur RX. `code_inv` obligatoire avec un offset. Sans tampon de code, plus aucune émission. `isb` après l'installation des résultats des workers (recompiler.c). Code auto-modifiant : voir « Défaut amont corrigé » (`emitter.c`, `lightrec.c`, `lightrec-private.h`, +89/−59). |
| Glue Beetle (`libretro.c`, `cpu.c`, `cpu.h`, `Makefile`) | +263/−18 | `rewindbox_libretro_jit_install()` (exporté) : vérifie version/`structBytes`/pointeurs/page, prend **une seule fois par ouverture** 16 MiB (`LIGHTREC_CODEBUFFER_SIZE`), refuse sinon (valeur ≠ 0, aucune allocation). Le tampon ne fait plus partie de la réservation PSX et n'est jamais mappé ni libéré par le cœur ; il survit aux `retro_unload_game`. `code_inv` → `flush(rx, n)` de l'hôte. Sans interface : `beetle_psx(_hw)_cpu_dynarec` forcé à `disabled` (aussi pour `run_interpreter`, qui émet le dispatcher). Échec de `lightrec_init()`, `EXIT_NOMEM` ou `EXIT_SEGFAULT` : bascule vers l'interpréteur Beetle pour la suite du jeu au lieu de `exit(1)` ; la trame en cours est finie par l'interpréteur. `CPU_AssertIRQ` protégé (`lightrec_regs` nul). `lightrec_map` remis à zéro (miroirs, tampon) entre deux jeux. iOS : vues RAM par Mach VM (`vm_allocate` 2 MiB puis quatre `vm_remap` copy = FALSE, `VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE` dans la réservation, contrôle d'alias), sans `shm_open` ; échec → repli sans miroirs (code plus lent, correct). Makefile iOS : `HAVE_LIGHTREC=1` en ligne de commande ajoute `-DREWINDBOX_LIBRETRO_JIT -DLIGHTREC_CODEBUFFER_SIZE=16777216`. Les autres plateformes gardent leur disposition mémoire. |
| Cherry-pick `ed9dabc6` (master, 18 nov. 2026) | +14/−15 | `cpu.c` + `gte.c` seulement : `lightrec_plugin_shutdown` rend le banc GTE et remet `lightrec_state`/`lightrec_regs` à `NULL` (double destruction au second chargement). |
| Rendu Vulkan à ×16 (`rhi/rhi_lib_vulkan.c`, décembre 2026) | +352/−11 | Voir « Rendu Vulkan à ×16 » : image de sortie gardée par index de synchronisation, trame inchangée redessinée dans l'image de son index, écran noir dessiné dans cette image, mips du tampon agrandi seulement avec le lissage adaptatif, framebuffer à l'étendue d'une passe ancrée à l'origine, passe gardée ouverte au-delà d'une frontière de trame, instantanés de lecture réutilisés. |
| Invalidation des écritures C de Lightrec (`lightrec.c`, décembre 2026) | +35/−12 | Voir « Écritures par le chemin C ». |
| Émetteur Lightrec (`emitter.c`, décembre 2026) | +145/−4 | Voir « Lectures gardées et écritures en ligne » : défaut amont du cache de registres corrigé, écritures RAM d'adresse inconnue émises en ligne. |

## Compilation (macOS, Xcode)

```sh
git apply native/beetle-psx/lightrec-jit-abi.patch
mkdir -p rewindbox && cp …/RewindBoxLibretroJit.h rewindbox/
make -j"$(sysctl -n hw.ncpu)" platform=ios-arm64 HAVE_HW=1 HAVE_LIGHTREC=1 THREADED_RECOMPILER=1 LIGHTREC_CODEBUFFER_SIZE=16777216
make clean
make -j"$(sysctl -n hw.ncpu)" platform=ios-arm64 HAVE_LIGHTREC=1 THREADED_RECOMPILER=1 LIGHTREC_CODEBUFFER_SIZE=16777216
```

Dans RewindBox, `build-utils/libretro_source_cores.py` lit la liste `cores` de `source.json` : chaque cœur est
compilé dans son propre arbre (pas de `make clean`), avec `IPHONEMINVER=-miphoneos-version-min=14.0` comme Azahar
(le Makefile vise 8.0 par défaut). L'application ne prépare l'arène (16 Mio) que pour un cœur dont l'identité
embarquée porte `jitInterface: 1` ; `cpu_dynarec` vaut `disabled` sans JIT et `execute` quand l'installation a
réussi (`noJitOverrides`/`jitOverrides` du catalogue, livrés avec l'adoption).

## Vérifié localement (Linux x86-64, jamais sur iPhone)

- **Application** : le correctif s'applique proprement sur une récupération fraîche de `10e4b0c6` (flux du pin :
  17 empreintes d'origine, correctif et en-tête vérifiés).
- **iOS compilé et lié** (clang 18, SDK iPhoneOS 16.5 de theos/sdks, ld64.lld, iOS 14.0, sans aucun stub) :
  `mednafen_psx_hw_libretro_ios.dylib` et `mednafen_psx_libretro_ios.dylib`, dépendances libSystem/libc++/OpenGLES,
  `_rewindbox_libretro_jit_install` et les 25 `_retro_*` exportés ; `nm -u` : pas de `___clear_cache` (aucun objet ne
  le référence), `_sys_icache_invalidate` importé ; aucun import `vm_protect`/`mach_vm_protect`/
  `pthread_jit_write_protect_np`, ni `mmap`/`mprotect` dans Lightning/Lightrec. Chemin Mach VM compilé, pas exécuté.
- **Lightning seul sous qemu-aarch64** : memfd vu deux fois (RW sans X, RX sans W, offset 512 MiB) ; appel proche
  (BL) vers une fonction émise, appel lointain C (MOVZ/MOVK + BLR), sauts `jmpi` + `jit_patch_abs` proche (B) et
  lointain (> 128 MiB, MOVZ/MOVK + BR), `movi` d'étiquette avant/arrière, réécriture au même endroit, `jit_emit()` sur
  tampon trop petit → `NULL` ; avec et sans assertions.
- **Cœur SW complet (aarch64 Linux) sous qemu**, frontend minimal implémentant l'ABI (16 KiB, capacité fixe, deux
  vues), `mmap`/`mprotect` interceptés : ROM de test + PS-EXE (CRC, récursion, tables de saut, pointeurs de
  fonction, mult/div, accès non alignés, scratchpad, GTE, syscalls, 1 536 fonctions générées) et OpenBIOS intégré.
  Avec `execute` : une seule allocation, tous les `flush` dans le bloc RX, aucun mappage exécutable ; qemu a traduit
  352 264 blocs dans la vue RX et 0 dans la vue RW ; version instrumentée (test seulement) : jusqu'à 1 035 865
  pointeurs (LUT, fonctions émises, entrées du dispatcher, points d'entrée internes) tous dans RX. Résultats de la ROM
  et de l'EXE égaux à ceux de l'interpréteur Beetle, code auto-modifiant compris ; OpenBIOS démarre (après
  300 trames, 49 mots de RAM sur 524 288 diffèrent : données et pile qui dépendent du minutage, que le dynarec compte
  autrement). Aussi : tampon 256 KiB (vidages et réemploi,
  multi-thread et mono-thread), second chargement dans la même ouverture, bascule à chaud, 22 aller-retours de
  sauvegarde d'état, sans ABI ou arène trop petite (aucun code émis), faute Lightrec (le cœur non corrigé quitte par
  `exit(1)`, le cœur corrigé passe à l'interpréteur).

## Défaut amont corrigé : code auto-modifiant

**Symptôme.** En `execute`, une boucle en RAM qui réécrit une fonction déjà compilée puis l'appelle (ici
`0xA0030000`) perd son compteur au second passage : elle ne s'arrête plus, les mots stockés débordent en code
invalide, puis le processeur part à l'adresse 0. D'autres cas (deux pages réécrites dans un même bloc, mot intérieur
d'une fonction, recopie d'un overlay) faisaient planter l'hôte : SIGSEGV en invalidation `full`, SIGILL dans le
tampon de code en `dma`. Pas de correctif ailleurs : Lightrec amont (`6dff9c7`) et pcsx_rearmed n'ont pas ce
mécanisme, ajouté dans Beetle en juin 2026, et Beetle `master` n'a rien changé à `deps/lightrec` depuis `10e4b0c6`.

**Cause.** Le contrôle des écritures dans du code en cache (`rec_store_invalidate_blocks`, émis pour tout stockage
RAM hors créneau de retard, en `full` comme en `dma`) quittait le bloc **avant** le stockage et reprenait à ce
stockage dans un autre bloc, compilé depuis la RAM. Ce bloc relit tous les registres MIPS dans l'état de Lightrec ;
or l'optimiseur n'y garantit des valeurs à jour qu'aux points de synchronisation (branches, fin de bloc). Ici,
`move s1, zero` avait été marqué « discard » (écriture jamais rangée) parce que la propagation de constantes avait
réécrit ses lectures (`move a0, s1` → `move a0, zero`) : la reprise lisait l'ancien `s1` (`0xA0040000`). Les `lui`
différés (`movi`), les fusions `sll`/`sra` et d'autres transformations ont le même défaut. Toutes les combinaisons
étaient touchées : invalidation `full` et `dma`, recompilateur multi-thread ou non, aarch64 et x86-64, avec ou sans
la séparation RW/RX.

**Correction** (`emitter.c`, `lightrec.c`, `lightrec-private.h`). Le chemin froid ne quitte plus le bloc : il note
la plage écrite (`code_inv_lo`/`code_inv_hi`), lève `LIGHTREC_EXIT_CODE_INV` et met le budget de cycles à zéro,
comme `lightrec_set_exit_flags()`. Le stockage et la fin du bloc s'exécutent, puis le premier contrôle de cycles
(fin de bloc ou boucle locale) rend la main à `lightrec_execute()`, qui revalide les blocs de la plage avant d'en
lancer un autre. Les registres sont alors synchronisés. `rec_exit_early()` et `RFE` font `|=` sur `exit_flags` au
lieu de `=`, pour ne pas effacer une demande en attente ; `lightrec_execute()` traite chaque drapeau et rend les
autres à Beetle.

**Vérifié.** En x86-64 natif (multi-thread et mono-thread, `full` et `dma`) et sous qemu-aarch64 avec la séparation
RW/RX (cœurs instrumentés, tampon 256 KiB) : le test d'origine et quatre nouveaux cas (deux pages, mot intérieur,
overlay recopié, stockage + `syscall` dans le même bloc) donnent exactement les mots de l'interpréteur Beetle ; le
cœur non corrigé reste bloqué ou plante sur les mêmes binaires.

**Limites.** La sortie lente `$sp`/`$gp` (`LIGHTREC_EXIT_SPGP_SLOW`, seulement avec l'option « Dynarec SP GP Hit
RAM Optimization », désactivée par défaut) reprend toujours dans un autre bloc : même risque, non corrigé.
Les stockages placés dans un créneau de retard ne sont toujours pas contrôlés (seule l'entrée du mot écrit est
invalidée), comme avant.

## Triches : du code compilé réécrit par une triche

**Symptôme.** Une triche GameShark (menu de triches libretro, `retro_cheat_set`) qui réécrit une instruction déjà
compilée par Lightrec n'avait aucun effet : le bloc compilé gardait l'ancienne instruction. Les triches sur les
données (vies, argent) n'étaient pas touchées.

**Cause.** `MDFNMP_ApplyPeriodicCheats` écrit à chaque trame par `PSX_MemPoke8` → `MemPoke` → `MASMEM_WriteU8`,
hors des stockages du processeur : Lightrec n'en voyait aucun (même défaut dans Beetle amont).

**Correctif** (`libretro.c`, `PSX_MemPoke8`, sous `HAVE_LIGHTREC`). Quand le dynarec est actif et qu'un octet de la
RAM principale change réellement, `CPU_LightrecClear(mot, 1)` invalide le mot qui le contient (et tout bloc qui le
recouvre) : Lightrec recompile ce code et continue. Une triche ne fait jamais passer le jeu à l'interpréteur ; un
octet déjà à la bonne valeur ne coûte rien. `retro_cheat_reset` ne remet aucun octet (il vide seulement la liste) :
rien à invalider.

**Vérifié hors appareil** (qemu-aarch64, cœur SW aarch64 Linux, frontend du banc avec l'ABI, 80 trames, triche
posée avant la trame 31) : une fonction en RAM, compilée, renvoie 1 ; la triche `80040000 0002` remplace son
immédiat par 2.

| Cœur | `execute` (Lightrec) | `disabled` (interpréteur) |
| --- | --- | --- |
| Correctif précédent (`d630c132…`) | 1 jusqu'au bout : triche sans effet | 2 dès la trame 31 |
| Ce correctif | 2 dès la trame 31, Lightrec reste actif | 2 dès la trame 31 |

Aucun retour à l'interpréteur, aucun mauvais `flush` ; un `flush` de plus (le bloc recompilé).

## Rendu Vulkan à ×16 (décembre 2026)

Objectif : jouer en ×16 (VRAM 16384 × 8192) avec Vulkan, sur A18 Pro, sans changer une image. Mesuré sur le banc
déterministe [`tools/beetle_bench`](../../tools/beetle_bench) (lavapipe, cinq programmes PS1 écrits pour le banc,
modèle de trafic MoltenVK et de la remise RewindBox ; rien n'est chronométré, iPhone **non mesuré**). Journal des
essais : [`docs/evidence/beetle-x16-autoresearch.tsv`](../../docs/evidence/beetle-x16-autoresearch.tsv).

- **Image de sortie par index de synchronisation** (`renderer_new_scanout`). Le cœur créait une `VkImage` par
  trame (sous MoltenVK, une `MTLTexture` neuve de 39 à 157 Mo à ×16) ; il garde désormais une image par index
  rendu par `get_sync_index`, réutilisée quand taille, format et usage sont les mêmes (après `wait_sync_index`,
  et chaque passe de sortie efface toute l'image). Le pont RewindBox peut alors prêter l'image à Metal sans copie
  (`LibretroVulkanRenderer`, qui accepte aussi l'A1R5G5B5 du tramage natif).
- **Trame inchangée** (`renderer_scanout_to_texture`). Sans commande GPU ni changement d'affichage, le cœur rendait
  l'image de la trame précédente, donc celle de l'autre index : une même image dans deux créneaux, et le pont
  revenait à la copie pour 8 trames. Un jeu à 30 ou 20 i/s le fait une trame sur deux. La sortie est redessinée,
  depuis le même état, dans l'image de l'index courant (le chemin analogique, hors anneau, garde l'ancien
  comportement).
- **Mips à la demande** (`renderer_init`, `renderer_ensure_scaled_mips`). Les niveaux 1..n du tampon agrandi ne
  servent qu'au lissage adaptatif (désactivé par défaut) : 170 Mio à ×16. Ils sont alloués si l'option est
  active au lancement, sinon ajoutés en place la première fois qu'elle l'est (nouvelle image, copie du niveau 0,
  vues reconstruites ; pic d'une trame).
- **Écran noir dans l'image de l'anneau** (`renderer_scanout_to_texture`, `scanout_picture_w/h`). Affichage
  coupé (chargements) : le noir 64 × 64 est dessiné dans le coin de l'image de l'index (taille 64 × 64 annoncée par
  `video_refresh`), au lieu d'une image 64 × 64 qui remplaçait l'anneau ; au retour de l'affichage, ni nouvelles
  images de 157 Mo (640 × 480 à ×16) ni reprise des copies du pont.
- **Passe gardée ouverte au-delà d'une frontière de trame** (`renderer_scanout_to_texture`). Une passe que la
  sortie ne lit pas n'est plus enregistrée à chaque fin de trame : un jeu dont la trame chevauche le blanc vertical
  (rendu vers texture, puis tampon arrière) continue la même passe, qui efface, au lieu d'une seconde passe qui
  charge et stocke tout depuis l'origine. Elle est enregistrée avant tout changement d'état ou d'option qu'elle
  utilise (`rhi_vulkan_prepare_frame`, `rhi_vulkan_refresh_variables`) et dès qu'une lecture la recoupe (sortie,
  sauvegarde d'état, relectures CPU) ; suivi de textures HD, lissage adaptatif et supersampling gardent
  l'enregistrement à chaque trame.
- **Instantanés de lecture réutilisés** (`renderer_snapshot_scaled_texture_reads`). Une région déjà copiée n'est
  pas recopiée tant que le tampon agrandi n'a pas été écrit dessus (16 rectangles, effacés par toute écriture du
  domaine agrandi).
- **Passe ancrée à l'origine** (`RenderPassInfo.fb_extent`, `renderer_flush_render_pass`). MoltenVK n'honore un
  effacement que si la zone rendue couvre tout le framebuffer (`_isRenderingEntireAttachment`) ; sinon il charge
  et stocke de l'origine au coin opposé, plus un quad d'effacement. Une passe qui commence en (0,0) reçoit un
  framebuffer de sa propre étendue ; la fenêtre d'affichage est posée explicitement sur toute la VRAM agrandie,
  comme l'était la fenêtre par défaut.

Banc (`proj16_ms`, moyenne des cinq charges à ×16, avec les changements hôte) : 24,964 → 8,486 ms ; mémoire ×16
en régime établi 1 463 → 640 Mio (320 × 240) et 3 446 → 876 Mio (640 × 480i) ; jeu à 30 i/s (charge témoin)
12,685 → 3,081 ms ; écran coupé 4 trames sur 16 (charge témoin) 8,768 → 5,360 ms. Images RGB et son identiques à chaque trame en ×1, ×4 et ×16 ; chargements évités contrôlés
en mode poison ; lissage adaptatif actif, activé puis basculé en jeu identique à la référence.

## Écritures par le chemin C (Lightrec, décembre 2026)

Les écritures compilées ne revalident le code en cache que si le mot écrit appartient à un bloc (bits
`code_walk_map`) et, en mode `full`, effacent seulement l'entrée LUT du mot. Les écritures par le chemin C
(`lightrec_default_sb/sh/sw/swu` : interpréteur de première passe, accès d'adresse générique) invalidaient
toujours en mode `full` : pour une page contenant du code, parcours de la page et effacement de la LUT de tous
ses blocs, puis empreinte complète de chacun à son prochain passage, pour de simples données. Elles suivent
désormais la même règle que le code compilé. Un bloc dont les bits ont été effacés a aussi perdu son entrée LUT :
son prochain passage compare toujours son empreinte au code en mémoire.

Mesure (callgrind, recompilateur monofil, instructions x86 du cœur et du code émis par trame, ×1) : 31,52 → 24,05 M
(−23,7 %) sur la scène 3D, −3,2 % à −17 % sur les autres charges ; proxy x86, pas un A18 Pro. Code
auto-modifiant (programme adverse du banc : fonction réécrite par des écritures 32/16/8 bits via un pointeur
mixte RAM/E/S, puis appelée) : images identiques avant/après, et égales à celles de l'interpréteur Beetle à un
décalage de deux trames près (minutage du dynarec, déjà présent avant).

## Lectures gardées et écritures en ligne (émetteur Lightrec, décembre 2026)

- **Défaut amont corrigé** (`rec_load_direct_guarded_io`, présent à `10e4b0c6`, trouvé par une relecture
  indépendante). Une lecture étiquetée `IO_DIRECT` (premier accès en RAM) passe, si l'adresse est ailleurs à
  l'exécution, par le wrapper C ; les deux chemins se rejoignaient avec des caches de registres différents : après
  le wrapper, un registre hôte périmé remplaçait le registre invité chargé (et écrasait la bonne valeur à la
  réécriture suivante). Les deux chemins partent d'un cache réécrit et finissent cache réécrit et vidé ; une lecture
  en créneau de retard prend le wrapper, et une lecture `LWC2` aussi (après le wrapper, qui écrit lui-même le
  registre GTE, `rec_cp2_do_mtc2` le réécrasait avec un `REG_TEMP` périmé : autre défaut amont). Programme adverse du banc (`w8` : fonction de lecture utilisée sur la RAM
  puis sur des registres matériels) : 1 image sur 30 identique à l'interpréteur avant, 30 sur 30 après ; coût
  +0,2 % d'instructions.
- **Écritures RAM d'adresse inconnue en ligne** (`rec_store_ram_inline`). `SB`/`SH`/`SW` sans région prouvée
  passaient toutes par le wrapper ; elles écrivent en ligne, avec les contrôles du wrapper qu'elles remplacent
  (code en cache contrôlé à chaque écriture, même via `$sp`/`$gp`, que l'optimiseur marque sans invalidation ; entrée
  LUT du mot effacée en mode `full`), quand la base est en KUSEG/KSEG0/KSEG1 (bits 31..29 masqués : registres étendus en signe
  sur hôte 64 bits) et que base et adresse finale restent sous 2 Mio ; sinon le wrapper, comme avant. Pas en
  créneau de retard ni avec PGXP. Instructions x86 du cœur et du code émis par trame (×1), toutes modifications
  Lightrec comprises, par rapport au cœur d'origine : 31,5 → 23,2 M (scène 3D, −26 %), 29,1 → 27,3 M (2D),
  28,4 → 23,8 M (rendu vers texture), 24,2 → 15,0 M (vidéo 24 bits). Deux relectures indépendantes (code lu,
  pas exécuté) ; leurs constats sont corrigés ici.

Compilation CI : le premier lot (correctif `ea95d021`) est dans la collection `4507c066` (run 46961077675) ; le
second (correctif `2a8205aa`) dans la collection `ad79b5cb` (run 46971727927, artefact 15657945204, seuls les deux
Beetle changent par rapport à `4507c066`).

Compilation iOS locale du cœur (clang 18, SDK iPhoneOS 16.5, ld64.lld, iOS 14.0) : liée, exports attendus présents,
aucun import interdit, `_sys_icache_invalidate` importé ; `mmap` reste importé par la réservation mémoire PSX de
`libretro.c` (PROT_NONE/RW, inchangée).

## Non vérifié

- Décembre 2026 (×16 Vulkan, écritures C de Lightrec) : FPS, temps GPU, mémoire réelle, chauffe et énergie sur
  A18 Pro non mesurés ; prêt direct A1R5G5B5 à Metal et effacement MoltenVK « attachement entier » non exercés
  sur un GPU Apple ; aucun jeu commercial. Compilation Xcode du cœur (CI) non relancée.
- Rien n'a tourné sur iPhone : arène réelle, `sys_icache_invalidate`, `isb`, vues Mach VM (adresses accordées par
  iOS, contrôle d'alias), performances, jeux commerciaux, rendu HW avec le dynarec.
- Compilation Xcode : le job `source-cores` (run 45191228672) échouait sur `___clear_cache`, corrigé ici, pas relancé
  (localement, clang 18 + SDK 16.5, iOS 14.0, sans stub).
- `libretro-common/memmap.c` importe toujours `mprotect` (RW/NONE pour `data_transfer`, inchangé) ; sa fonction RWX
  `memprotect` n'a aucun appelant.
