# Beetle PSX (10e4b0c6) : Lightrec avec l'interface JIT de RewindBox

> **6 décembre 2026.** Les anciens résultats et projections sont retirés comme références. Conserver le rendu et les contrôles de justesse, repartir du cœur courant et vérifier les performances sur l'appareil selon [AGENTS.md §6](../../AGENTS.md#6-optimisations-directes--preuve-sur-appareil).

Correctif `lightrec-jit-abi.patch` (50 fichiers : 30 sources C/GLSL `+3812/−614` et 20 shaders SPIR-V précompilés
`+49660/−64103`, soit `−11 245` lignes nettes), un `git diff` contre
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
| Doublons de sortie (`rhi/rhi_lib_vulkan.c`, 7 déc. 2026) | +124/−1 | Voir « Rendu Vulkan à ×16 » : une image de sortie inchangée, déjà remise au frontend, est signalée en doublon au lieu d'être redessinée. |
| Invalidation des écritures C de Lightrec (`lightrec.c`, décembre 2026) | +35/−12 | Voir « Écritures par le chemin C ». |
| Émetteur Lightrec (`emitter.c`, décembre 2026) | +145/−4 | Voir « Lectures gardées et écritures en ligne » : défaut amont du cache de registres corrigé, écritures RAM d'adresse inconnue émises en ligne. |
| Troisième lot ×16 et multi-axes (16 sources C/GLSL + 20 SPIR-V, 3 déc. 2026) | +2651/−507 (+49660/−64103 SPIR-V) | Voir « Troisième lot ×16 et multi-axes » : redirections 2 créneaux, tampon agrandi/SSAA/biais/profondeur paresseux, fusion des transferts VRAM 24 bits, `software_fb` adaptatif + minutage GPU exact, chemin rapide RAM sans JIT, correction busy-spin Lightrec `THREADED_RECOMPILER`, 29 pipelines paresseux, Bayer 4×4 ALU + SPIR-V optimisés, déduplication descripteurs & réutilisation anneau de sortie, 10 correctifs d'audit adversarial. |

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

Le facteur ×16 est proposé en Vulkan ; GLES et logiciel restent à ×8. Vérifier le patch et la collection courants avant toute intervention. Les résultats des anciennes campagnes ont été retirés ; la performance physique reste à mesurer.

**Doublons de sortie (7 décembre 2026, correctif `481e75dc`).** Session Live Debug `b491bc39` : Crash Bandicoot PAL,
512×256, ×16, interpréteur. Les fenêtres `[rb-perf] vulkan hand-off` de 600 trames donnent 23,5 à 43 trames émulées par seconde au
lieu de 50, avec une attente de fence de 19 à 25 ms dans les fenêtres lentes : le GPU est vraisemblablement limitant.
En jeu, Crash dessine probablement une image neuve tous les deux vblanks (hypothèse non mesurée). Chaque vblank
intermédiaire redessinait alors toute la sortie dans l'image de l'autre index de synchronisation (8192×4096, environ
134 Mo lus et 67 Mo écrits) pour la même image, puis le présentateur la redessinait.

Désormais, la trame est un doublon si deux conditions sont réunies :
- le frontend sait répéter sa dernière image (`RETRO_ENVIRONMENT_GET_CAN_DUPE`, vrai dans RewindBox) ;
- l'image d'anneau qu'il a reçue en dernier est toujours la même, avec une méta valide égale à l'état d'affichage
  courant. C'est le test de la réutilisation existante, invalidé par toute écriture VRAM qui recoupe la zone affichée,
  par tout changement d'affichage et par tout changement d'option.

Un doublon donne `video_refresh(NULL)` : ni passe de scanout, ni remise, ni dessin du présentateur. Le pont gère déjà
ce cas : pas de copie, et le présentateur garde l'image affichée. Le chemin analogique, à phase temporelle, est exclu.
L'option `frame_duping` reste inchangée.

Le nombre de doublons consécutifs est plafonné à 9. La 10e trame retombe sur l'index de l'image remise et la remet
telle quelle, sans passe. Un écran fixe est ainsi remis à 5–6 Hz, et un changement de disposition, d'habillage ou de
shader du présentateur y apparaît en 200 ms au plus.

Effets attendus :
- `[rb-perf] vulkan hand-off` du pont ne compte plus que les images remises : ses fenêtres de 600 donnent la
  cadence des images neuves, et non plus celle des trames émulées ;
- `FrameCount` des shaders slang n'avance qu'aux images remises (comportement existant des doublons) ;
- le compteur FPS de l'overlay compte toujours les trames émulées.

Contrôles : compilation hôte sans avertissement ; correctif appliqué sur une copie propre de `10e4b0c6`. Compilation
iOS ([run 47828616383](https://github.com/TarbleFR/RewindBox/actions/runs/47828616383), commit `cb0a34d3`, aucun
avertissement dans `rhi_lib_vulkan.c`). Collection `16064158060` vérifiée et épinglée :
- `mednafen_psx_hw_libretro` `2fd5166d…` : arm64, iOS 14.0, `jitInterface` 1, export `_rewindbox_libretro_jit_install`,
  exports et imports identiques au pin précédent ;
- seuls ce binaire, `identity.json` et `LIBRETRO_CORES.txt` diffèrent de `16061193924`, et `mednafen_psx_libretro` est
  identique.

Aucune IPA. Gain non mesuré sur iPhone.

## Lot 2 — Shaders SPIR-V, redirection 3D ×16, barrières TBDR Apple et pipelines (décembre 2026)

Correctif `20b70db2` (sur la base du lot 1 `481e75dc`). Corrections directes dans `rhi/rhi_lib_vulkan.c`,
`rhi/shaders_vulkan/primitive.h` et les 12 shaders fragment de primitives précompilés :
- **Shaders (`truncate_color8`)** : retrait de `precise` dans `primitive.h` et suppression des deux décorations
  `OpDecorate … NoContraction` dans les 12 `.inc` de primitives (`flat`, `textured*`, `feedback*`). Sous MoltenVK
  1.2.8, `NoContraction` générait deux appels `[[clang::optnone]]` (`spvFMul`/`spvFAdd`) par pixel de primitive
  dessiné en mode SDR ; l'epsilon `+0.001` reste ~100× supérieur à l'ULP FP32 à `255.0`.
- **Redirection 3D ×16 (`renderer_flush_render_pass`)** : suppression du verrou `pass_shift_exact` qui empêchait les
  passes 3D/Gouraud/texturées/PGXP hors origine (ex. page B `(0, 256)` en double tampon) d'utiliser un `RedirectSlot`
  compact ancré à l'origine, autorisation des lectures scalées disjointes (`vram.h` utilise `texelFetch` en coordonnées
  VRAM entières), et continuation directe des passes non effacées (ex. HUD après flush) dans un `RedirectSlot` actif
  contenant leur rectangle au lieu de matérialiser 134 Mio dans `scaled_framebuffer`. Les passes ancrées à l'origine
  dimensionnent aussi l'attachement profondeur transitoire à `(pw, ph)` pour partager la même cible memoryless entre
  les pages A et B et éviter le chargement/stockage partiel MoltenVK.
- **Barrières TBDR Apple (`device_init_workarounds`)** : activation de `optimize_all_graphics_barrier` pour
  `VENDOR_ID_APPLE` (`0x106b`) comme pour ARM Mali (aucun vertex shader n'a d'effet de bord).
- **Pipelines et chemins chauds (`commandbuffer_flush_graphics_pipeline`, `renderer_prepare_vertices`,
  `rhi_vulkan_finalize_frame`)** : canonisation des bits d'état ignorés (blend quand désactivé, `depth_compare` sans
  test de profondeur, MSAA à 1×, `spec_constant_mask` non masqué) avant hachage pour éviter des compilations de
  pipelines dupliquées ; mise en cache de `getenv("BEETLE_VK_DIAG")` et `getenv("VKHOST_CORE_DUMP")`.

Contrôles : application propre sur `10e4b0c6` et validation structurelle SPIR-V des 12 `.inc` (0 `NoContraction`
restant). Compilation iOS ([run 47835021345](https://github.com/TarbleFR/RewindBox/actions/runs/47835021345), commit
`d2073412`, 0 avertissement dans `rhi_lib_vulkan.c`). Collection `16068685129` vérifiée et épinglée :
- `mednafen_psx_hw_libretro` `340964db…` : arm64, iOS 14.0, `jitInterface` 1, export `_rewindbox_libretro_jit_install`,
  exports, imports et dylibs identiques au pin précédent ;
- seuls ce binaire, `identity.json` et `LIBRETRO_CORES.txt` diffèrent de `16064158060` (`azahar_libretro`,
  `desmume_libretro`, `mednafen_psx_libretro` et les 241 autres fichiers identiques octet pour octet).

Aucune IPA. Gain non mesuré sur iPhone.

## Lot 3 — Lissage adaptatif / mipmaps incrémentaux et mémoire unifiée (décembre 2026)

Correctif `3d0d990d` (sur la base du lot 2 `20b70db2`). Corrections directes dans `rhi/rhi_lib_vulkan.c` :
- **Lissage adaptatif et mipmaps incrémentaux (`renderer_mipmap_framebuffer`, `renderer_ensure_scaled_mips`,
  `renderer_invalidate_mip_rect`, `renderer_invalidate_scanout_rect`, `renderer_scanout_to_texture`)** : suivi de
  validité par bloc 8×8 (`mip_valid`, `bias_valid`, `bias_last_rect`, `bias_layout_initialized`) invalidé sur chaque
  écriture VRAM scalée (avec halo 1 pixel pour le flou 3×3). Les niveaux `1..levels-1` restent valides entre échanges
  de tampons ; seules les boîtes sales sont recalculées (sortie anticipée à zéro passe si rien n'a changé), avec
  `rp.fb_extent = rp.render_area.extent` + viewport plein cadre sur les passes ancrées à l'origine sûres pour éviter le
  chargement/stockage partiel MoltenVK de la VRAM agrandie ; `bias_framebuffer` conserve ses blocs valides lors des
  mises à jour partielles (`SHADER_READ_ONLY_OPTIMAL`, `load_attachments = 1`). `renderer_ensure_scaled_mips` sort tôt
  sans matérialiser les redirections une fois la chaîne créée ; `renderer_scanout_to_texture` ne matérialise que les
  redirections intersectant `read_rect` et supprime le flush inconditionnel sur `adaptive_smoothing` ;
  `renderer_invalidate_scanout_rect` vérifie l'intersection réelle même avec le lissage adaptatif actif.
- **Mémoire unifiée CPU/GPU (`device_set_context`, `renderer_copy_cpu_to_vram`, `renderer_analog_apply`)** : bloc
  `BufferPool` VBO porté de 4 Kio à 512 Kio (supprime la création/destruction d'un `VkBuffer`/`MTLBuffer` par trame
  3D) ; anneau persistant par contexte de trame (`UPLOAD_RING_SLOTS = 4`, jusqu'à 512 Kio/slot) pour
  `renderer_copy_cpu_to_vram` exploitant `view_offset` de `copy_vram.comp` (réinitialisé après `vkWaitForFences` dans
  `rhi_vulkan_prepare_frame`, repli intact sur débordement ou chargement hors trame) ; réutilisation des 5 images
  intermédiaires analogiques et anneau `analog_out_ring[4]` avec barrières inter-trames sûres.

Contrôles : application propre sur `10e4b0c6`. Compilation iOS
([run 47840147251](https://github.com/TarbleFR/RewindBox/actions/runs/47840147251), commit `a8fcdff5`, 0 avertissement
dans `rhi_lib_vulkan.c`). Collection `16070657760` vérifiée et épinglée :
- `mednafen_psx_hw_libretro` `ecea4d13…` : arm64, iOS 14.0, `jitInterface` 1, export `_rewindbox_libretro_jit_install`,
  exports, imports et dylibs identiques au pin précédent ;
- seuls ce binaire, `identity.json` et `LIBRETRO_CORES.txt` diffèrent de `16068573440` (`azahar_libretro` `8211469f…`
  série 16 lot 4, `desmume_libretro`, `mednafen_psx_libretro` et les 241 autres fichiers identiques octet pour octet).

Aucune IPA. Gain non mesuré sur iPhone.

## Lot 4 — Interpréteur CPU, GTE, soumission GP0 et Lightrec (décembre 2026)

Correctif `29e1d71a` (sur la base du lot 3 `3d0d990d`). Corrections directes dans `mednafen/psx/cpu.c`,
`mednafen/psx/gte.c`, `mednafen/psx/gpu_polygon.c`, `pgxp/pgxp_gte.c` et `deps/lightrec/emitter.c` (affecte
`mednafen_psx_hw` et `mednafen_psx`) :
- **Interpréteur CPU (`mednafen/psx/cpu.c`)** : spécialisation de `CPU_RunReal` en 3 variantes (`CPU_RunReal_NoPGXP`
  qui élimine à la compilation les 51 tests/appels `PGXP_*`, `CPU_RunReal_MemPGXP` qui élimine les 32 tests/appels
  `PGXP_MODE_CPU` et replie les 19 branches mémoire/GTE, et `CPU_RunReal_PGXP` avec `pgxp_modes` mis en cache en
  registre) ; mise en cache locale de `MainRAM->data8`, `ScratchRAM->data8` et du biais `psx_gte_overclock` dans
  `ReadMemory_u{8,16,32}_fast` et `WriteMemory_u{8,16,32}_fast` (suppression de la double indirection et de la lecture
  globale à chaque accès RAM).
- **GTE et soumission GP0 (`mednafen/psx/gte.c`, `pgxp/pgxp_gte.c`, `mednafen/psx/gpu_polygon.c`)** :
  `PGXP_pushRGBf` (`MAC_to_RGB_FIFO`) et les boucles `PGXP_GTE_SetFogContext` (`DPC`/`DCPL`/`DPCS`/`INTPL`) gardés
  derrière `psx_pgxp_color && PGXP_GetModes()` (et `psx_pgxp_fog`) ; `PGXP_InvalidateVertexFIFO` invalide aussi
  `GTE_data_reg[20..22]` et l'anneau de brouillard sur transition PGXP off→on ; `pgxp_precise_z` et
  `pgxp_precise_h_div_sz` déplacés dans le `if (PGXP_GetModes())` de `TransformXY` (plus aucune conversion `int64→double`
  ni division flottante quand PGXP est coupé) et table `ws_aspect_q16` lue seulement quand `widescreen_hack` est actif ;
  dans `gpu_polygon.c`, le calcul `vertices[v].cf` / `fog` et l'appel `PGXP_GetColor` sont gardés derrière
  `if (psx_pgxp_color)` (élimine 3 divisions flottantes et l'appel `PGXP_GetColor` par sommet en SDR).
- **Lightrec (`deps/lightrec/emitter.c`)** : ajout de `rec_load_ram_inline_ok` / `rec_load_ram_inline` (symétrique de
  `rec_store_ram_inline`, avec instantané de cache de registres sur le chemin froid et garde de fin de RAM selon la
  largeur d'accès) pour les lectures `LB`/`LBU`/`LH`/`LHU`/`LW` non étiquetées (`!mode`) et `LIGHTREC_IO_DIRECT` sur
  hôtes `!mirrors_mapped` (iOS) ; même borne de largeur ajoutée à `rec_store_ram_inline`.

Contrôles : application propre sur `10e4b0c6` et 51 empreintes `originalFilesSHA256` vérifiées (`pgxp/pgxp_gte.c`
ajouté). Compilation iOS ([run 47845541141](https://github.com/TarbleFR/RewindBox/actions/runs/47845541141), commit
`2f62777d`, 0 avertissement dans `cpu.c`, `gte.c`, `gpu_polygon.c`, `pgxp_gte.c`, `rhi_lib_vulkan.c` et 0 nouvel
avertissement dans `emitter.c`). Collection `16072596307` vérifiée et épinglée :
- `mednafen_psx_hw_libretro` `252f8db3…` et `mednafen_psx_libretro` `d1f7d15e…` : arm64, iOS 14.0, `jitInterface` 1,
  export `_rewindbox_libretro_jit_install`, exports, imports et dylibs identiques au pin précédent ;
- seuls ces deux binaires, `identity.json` et `LIBRETRO_CORES.txt` diffèrent de `16070657760` (`azahar_libretro`
  `8211469f…` série 16 lot 4, `desmume_libretro` et les 241 autres fichiers identiques octet pour octet).

Aucune IPA. Gain non mesuré sur iPhone.

## Lot 5 — Couverture opaque, RedirectSlot/LCC, paliers de taille, effacements et Mach VM Lightrec iOS (décembre 2026)

Correctif `6cb3974a` (sur la base du lot 4 `29e1d71a`, motivé par les journaux physiques IPA 897 / session Live Debug
`c7233ff9` sur Crash Bandicoot PAL ×16 avec Lightrec JIT : `fence_wait_ms` 25,4–53,9 ms, `[hdcache] alloc` passant de
`609–890 Mio` à `1 520–1 870 Mio` en jeu 3D avec oscillations ±116/118/232/80 Mio, et `Unable to mmap on any base
address, numberof mmaps: 0`). Corrections directes dans `rhi/rhi_lib_vulkan.c` et `libretro.c` (affecte
`mednafen_psx_hw` et `mednafen_psx`) :
- **Couverture opaque complète (`renderer_add_opaque_cover_rect`, `renderer_track_opaque_quad`,
  `renderer_track_opaque_triangle`, `renderer_has_full_opaque_cover`, `renderer_flush_render_pass`)** : suivi exact
  (fusion horizontale/verticale sur 16 rectangles max, bornes entières conservatrices découpées sur `draw_rect`) des
  rectangles opaques sans texture ni masque (`GP0(02h)`, quads/bandes de ciel alignés, paires de triangles rectangles
  complémentaires). Quand la couverture contient `*rect`, le rendu passe en `LOAD_OP_DONT_CARE` (`MTLLoadActionDontCare`)
  et déverrouille `RedirectSlot` même sans `GP0(02h)`.
- **Redirection des deux tampons + paliers de taille + élagage `scaled_resolves` (`renderer_flush_render_pass`,
  `renderer_build_attribs`)** : retrait de `(ox != 0 || oy != 0)` sur `can_shift` (tampon A `(0,0)` et tampon B
  `(0,256)` rendent tous deux dans des `RedirectSlot` sans `VK_IMAGE_USAGE_STORAGE_BIT`, compatibles LCC Apple GPU,
  avec lecture directe `scaled_src` autorisée pour un slot `(0,0)`). Dimensionnement par paliers d'affichage PS1
  (`320/512/640 × 256/480/512`) partagés entre `slot->target` et la profondeur transitoire (élimine les réallocations
  de textures/profondeurs sur variations de hauteur `232/236/240`). Élagage des `scaled_resolves` entièrement contenus
  dans `*rect` avant `renderer_flush_resolves` lors d'une passe redirigée à couverture complète.
- **Suppression des triangles d'effacement et voie rapide `FillRect` `1024×512` (`renderer_dispatch`,
  `renderer_flush_render_pass`)** : quand `pass_clear_z < 1.0f`, filtrage dans `renderer_dispatch` des triangles
  `z >= pass_clear_z` déjà rejetés par `VK_COMPARE_OP_LESS` après `MTLLoadActionClear` (évite la rastérisation des
  2 triangles plein écran d'effacement et des primitives recouvertes). Pour un `GP0(02h)` `1024×512` pur sans autres
  primitives ni blits, effacement direct de `framebuffer` 2 Mio (`VK_FORMAT_R32_UINT`, couleur 15 bits exacte via
  `abgr1555`) avec passage des blocs en `STATUS_FB_ONLY` (évite l'allocation permanente d'un `scaled_framebuffer`
  `16384×8192` de 512 Mio et de sa profondeur de 512 Mio).
- **Lissage adaptatif et regroupement feedback (`renderer_mipmap_framebuffer`, `renderer_tris_screen_disjoint`,
  `renderer_render_semi_transparent_primitives`)** : calcul de `mip_other_valid` restreint au `rect` affiché (permet
  `LOAD_OP_DONT_CARE` sur les niveaux mip du second tampon lors des échanges de double-tampon, avec invalidation hors
  `mip_dirty`) ; regroupement jusqu'à 32 triangles dans un seul `vkCmdDraw` (sans `commandbuffer_pixel_barrier`
  intermédiaire) des primitives feedback d'état identique à boîtes écran disjointes ou moitiés d'un quad convexe.
- **Lightrec Mach VM iOS (`libretro.c` `lightrec_try_map_anywhere_mach`)** : repli sous `HAVE_MACH_VM` réservant une
  plage `PROT_NONE` de 508,5 Mio choisie par XNU (plage VA haute iOS `0x70…`), découpant les 4 vues aliasées `vm_remap`
  de RAM (avec contrôle d'alias `0x5a`), le scratchpad et le BIOS, puis libérant proprement les deux trous inutilisés
  alignés page sans gap XNU (`mirrors_mapped = true`, `offset_ram == offset_scratch == offset_bios`).

Contrôles : application propre sur `10e4b0c6` et 51 empreintes `originalFilesSHA256` vérifiées (0 écart). Compilation
iOS ([run 47929096061](https://github.com/TarbleFR/RewindBox/actions/runs/47929096061), commit `ffa19841c`, 0
avertissement dans `rhi_lib_vulkan.c` et `libretro.c`). Collection `16109812632` vérifiée et épinglée :
- `mednafen_psx_hw_libretro` `56fc7d9e…` (`14 254 192` o) et `mednafen_psx_libretro` `12eaab99…` (`9 740 728` o) :
  Mach-O `arm64`, iOS `14.0`, `jitInterface` 1, export `_rewindbox_libretro_jit_install`, exports, imports et dylibs
  identiques au pin précédent (`16106859493`), 0 import interdit ;
- seuls ces deux binaires, `identity.json` et `LIBRETRO_CORES.txt` diffèrent de `16106859493` (`azahar_libretro`
  `f53c4642…` lot direct 1, `desmume_libretro` `d466d7e5…` et les 241 autres fichiers identiques octet pour octet).

Aucune IPA. Gain non mesuré sur iPhone.

## Lot 6 — Spécialisation SPIR-V (DCE Metal), lissage adaptatif sur RedirectSlot, barrières exactes et paresseux (7 décembre 2026)

Correctif `a9c32bb9` (sur la base du lot 5 `6cb3974a`). Corrections directes dans `rhi/rhi_lib_vulkan.c`,
`rhi/rhi_spirv_reflect.h`, `rhi/rhi_tt.c`, les sources GLSL (`primitive.h`, `primitive.frag`, `hdr.h`,
`mipmap_blur.frag`) et 23 shaders SPIR-V précompilés :
- **Spécialisation SPIR-V et DCE Metal (`VULKAN_NUM_SPEC_CONSTANTS = 14`, 22 shaders `.inc`)** :
  - `SpecId 11` (`HD_TEXTURES`, défaut `1`) sur les 8 shaders `textured*.frag.inc` (y compris `.ceiling*`) : coupe
    statiquement tout `hdtextures.h` (`dFdx`/`dFdy`, `log2`, trilinéaire 8 taps, registres `LevelInfo`) lorsque aucune
    texture HD n'est liée (`HD_TEXTURES=0`).
  - `SpecId 12` (`NATIVE_COLOR`, défaut `1`) sur les 12 shaders `flat`, `textured*` et `feedback*` et `SpecId 13`
    (`FB_FEEDBACK`, défaut `1`) sur les 4 shaders `textured*` : éliminent statiquement les chemins de quantification
    RGB5/dither natif et de relecture framebuffer lorsque la passe ne les utilise pas.
  - `SpecId 11` (`SRC_PRIMARIES_IDENTITY`, défaut `0`) sur les 6 shaders de scanout/resolve SDR (`scaled*.quad`,
    `unscaled*.quad`, `mipmap*.resolve`) : court-circuite `sdr_to_linear`/`src_primaries_to_709`/`linear_to_sdr` et
    leurs appels `pow()` sur la sortie par défaut Rec.709 (`psx_src_primaries == 0`).
- **Lissage adaptatif sur `RedirectSlot` LCC (`mipmap.energy.blur.frag.inc`, `rhi_lib_vulkan.c`)** : remplacement de la
  constante `vec2(1024.0, 512.0)` dans `mipmap.energy.blur` par `registers.inv_resolution` (identique bit à bit sur
  `1024×512`), autorisant les chaînes de mipmaps (`mip_views`) et le flou d'énergie (`bias_fb`) directement sur les
  `RedirectSlot` compacts sans `STORAGE_BIT` (LCC Apple GPU) tout en gardant `scaled_framebuffer` paresseux.
- **Barrières exactes, programmes paresseux et réduction des surcoûts CPU/thread (`rhi_lib_vulkan.c`, `rhi_tt.c`)** :
  - Stades précis dans `renderer_hazard`, `renderer_flush_render_pass` et `renderer_finish_reuseable_scanout`
    (`FRAGMENT_SHADER_BIT` / `COLOR_ATTACHMENT_OUTPUT_BIT` au lieu de `ALL_GRAPHICS_BIT`), et barrière
    `FRAGMENT->COMPUTE` en fin de command buffer conditionnée à `cmd_had_fragment_read`.
  - Chargement paresseux des programmes blit/resolve/copy/quad peu fréquents dans `renderer_init_pipelines`, et création
    paresseuse du pool IO `rhi_tt.c` uniquement à la première poussée HD (zéro thread oisif sans textures HD).
  - Provenance VRAM (`vram_prov_op`/`vram_prov_any`) par masques 32 bits avec drapeau rapide `vram_prov_any_set`, et
    déduplication par passe des uniformes HD par défaut (`pass_hd_default_bound`).

Contrôles : application propre sur `10e4b0c6` et 60 empreintes `originalFilesSHA256` vérifiées (0 écart). Compilation
iOS ([run 47939044593](https://github.com/TarbleFR/RewindBox/actions/runs/47939044593), commit `0e7d47ae0`, 0 erreur, 2
avertissements `const`-qualifier mineurs sur `renderer_redirect_slot_level0_view` à nettoyer au lot 7). Collection
`16113407357` vérifiée et épinglée :
- `mednafen_psx_hw_libretro` `7def4e3c…` (`14 270 592` o) : Mach-O `arm64`, iOS `14.0`, `jitInterface` 1, export
  `_rewindbox_libretro_jit_install`, exports (`2 543`), imports et dylibs identiques au pin précédent (`16112746630`) ;
- seuls ce binaire, `identity.json` et `LIBRETRO_CORES.txt` diffèrent de `16112746630` (`azahar_libretro` `73bb7e3e…`
  lot direct 2, `desmume_libretro` `d466d7e5…`, `mednafen_psx_libretro` `12eaab99…` et les 241 autres fichiers
  identiques octet pour octet).

Aucune IPA. Gain non mesuré sur iPhone.

## Optimisation directe ×16 — lot 7 (8 décembre 2026)

Correctif `a19aaead…` (66 fichiers sur `10e4b0c6`), commit `8eeb83509`, compilé sur iOS (`ios-arm64`) par
[run 47982284087](https://github.com/TarbleFR/RewindBox/actions/runs/47982284087) (`14m57s`, 0 erreur, 0 avertissement
dans les 13 fichiers modifiés). Collection **`16134160894`** vérifiée et épinglée :

- **Chaîne de compilation (`Makefile`)** : `-fno-math-errno` sous `ios-arm64`.
- **GTE (`mednafen/psx/gte.c`)** : déroulement des boucles de `MultiplyMatrixByVector` / `MultiplyMatrixByVector_PT`
  avec drapeaux locaux, et aiguillage direct `switch (code)` dans `GTE_Instruction`.
- **DMA / GPU / SPU (`mednafen/psx/dma.c`, `gpu.c`, `spu.c`)** :
  - voie rapide en registres pour les rafales DMA Ch2 liste chaînée (`CRModeCache == 0x00000401`) ;
  - garde `Commands[...].len` dans `GPU_WriteCB`/`GPU_UpdateInt` et voie rapide 2 pixels sans mise à l'échelle dans
    `INCMD_FBWRITE` (`!sw && upscale_shift == 0`) ;
  - remontée des invariants de boucle et fusion des masques `VoiceOn | VoiceOff` / `VoiceOn | Noise_Mode` dans
    `SPU_UpdateFromCDC`.
- **Interpréteur CPU (`mednafen/psx/cpu.c`)** : masque KSEG0/KSEG1 sans branchement, mise en cache locale de `gpr`,
  `icache`, `local_next_event_ts`, `local_ipcache` et des compteurs d'absorption (`CPU_SyncAbsorbOut`), décodage `opf`
  en un décalage, attente `MFHI`/`MFLO` en O(1), priorité `MDFN_LIKELY` sur `OP_LW`/`OP_SW` et alignement des écritures
  PGXP avec `lightrec_store_clear_word`.
- **Lightrec JIT (`deps/lightrec/recompiler.c`, `emitter.c`, `lightrec.c`, `lightrec.h`)** : plafond à 2 ouvriers de
  recompilation sur iOS (arène TLSF 2,5× plus grande par ouvrier, moins de réveils et de chauffe), test `CBZ` précoce
  sur `code_walk_map`, garde KSEG0/KSEG1 en premier dans `rec_load_ram_inline`/`rec_store_ram_inline`, instantané
  `regcache` autour de `rec_io` froid, export `lightrec_store_clear_word` et voie rapide RAM 2 Mio dans
  `lightrec_get_map`.
- **PGXP (`pgxp/pgxp_mem.c`, `pgxp_mem.h`, `pgxp_cpu.c`, `pgxp_gte.c`, `pgxp_gpu.c`)** : `PGXP_ConvertAddress` sans
  branchement, conversion de `MemEverWritten` en bitmap exacte de validité vivante (`MemBitClear` sur écritures
  non-PGXP évitant la lecture/écriture de `UserMem` 14,4 Mo sur les mots ordinaires) et garde `PGXP_VERTEX_CACHE` sur
  `PGXP_CacheVertex`/`PGXP_GetCachedVertex`.
- **Vulkan (`rhi/rhi_lib_vulkan.c`)** : déduplication de `commandbuffer_set_scissor` et
  `commandbuffer_push_constants`, et correction des 2 avertissements `const`-qualifier du lot 6 sur
  `renderer_redirect_slot_level0_view`.

Contrôles :
- `mednafen_psx_hw_libretro` `bd124811…` (`14 287 112` o) et `mednafen_psx_libretro` `8c583d50…` (`9 757 240` o) :
  Mach-O `arm64`, iOS `14.0`, `jitInterface` 1, export `_rewindbox_libretro_jit_install`, 0 nouveau symbole indéfini ;
- comparé membre à membre avec `16116089051` (IPA 898), seuls ces 2 binaires, `identity.json` et `LIBRETRO_CORES.txt`
  diffèrent (`azahar_libretro` `d7a27881…` lot direct 3, `desmume_libretro` `d466d7e5…` et les 241 autres fichiers,
  soit 243/247 fichiers, sont identiques octet pour octet).

Aucune IPA. Gain non mesuré sur iPhone.

## Optimisation directe ×16 — lot 8 (8 décembre 2026)

Correctif `2850d0f1…` (66 fichiers sur `10e4b0c6`), commit `537ecb180`, compilé sur iOS (`ios-arm64`) par
[run 47988454816](https://github.com/TarbleFR/RewindBox/actions/runs/47988454816) (`9m55s`, 0 erreur, 0 avertissement
dans les fichiers modifiés). Collection **`16136656722`** vérifiée et épinglée :

- **PGXP + Lightrec JIT (`pgxp/pgxp_mem.h`, `pgxp_mem.c`, `pgxp_cpu.c`, `pgxp_gte.c`, `deps/lightrec/lightrec.h`, `lightrec-private.h`, `lightrec.c`, `emitter.c`, `mednafen/psx/cpu.c`)** :
  - invariant zéro propre (`memset` de `PGXP_value` à chaque invalidation de `CPU_reg[r].flags`) et export de
    `PGXP_GetMemValidBitmap()` ;
  - enregistrement des tables PGXP rapides dans Lightrec (`lightrec_set_pgxp_fast_tables`) en mode mémoire seule
    (`PGXP_MODE_MEMORY && !PGXP_MODE_CPU`) ;
  - opérations RAM laissées non étiquetées dans `lightrec_rw` lorsque `pgxp_mem_bitmap != NULL`, chemins rapides RAM en
    ligne dans `rec_load_ram_inline` (`LW`/`LB`/`LBU`) et `rec_store_ram_inline` (`SW`/`SH`/`SB`), et saut rapide en
    ligne `flags_rs | flags_rd == 0` dans `rec_pgxp_addu_identity` (sans spill de registres, sûr en créneau de retard).
- **Vulkan ×16 (`rhi/rhi_lib_vulkan.c`)** :
  - voie matérielle `vkCmdCopyImage` pour la sortie SDR 1:1 agrandie (`VK_IMAGE_USAGE_TRANSFER_DST_BIT` sur les 3 sites
    `renderer_new_scanout`, effacement unique des bordures noires suivi par `copy_borders_clean` + `copy_x/y/w/h` dans
    `ScanoutRingMeta`, `VK_COMPONENT_SWIZZLE_ONE` dans `rhi_vulkan_finalize_frame`) ;
  - sortie `RedirectSlot` partielle PAL/letterbox (`fbatlas_is_all_unscaled`) évitant la matérialisation 121 Mio et
    l'allocation de `scaled_framebuffer` 512 Mio quand `display_fb_rect` dépasse `slot->rect` ;
  - omission de `fbatlas_sync_domain` sur `fbatlas_clear_rect` aligné blocs lors de `fbatlas_extend_render_pass` ;
  - `StockSampler_NearestClamp` aux 4 sites `mipmap_energy`/`mipmap_blur` du lissage adaptatif (4× moins d'échantillons,
    exact au bit près) ;
  - mipmaps incrémentaux par rectangle sale (`mip_valid` + `mip_dirty_rect`) dans `RedirectSlot`
    (`renderer_mipmap_redirect_slot`).

Contrôles :
- `mednafen_psx_hw_libretro` `6207279f…` (`14 303 648` o) et `mednafen_psx_libretro` `f103d2f8…` (`9 757 392` o) :
  Mach-O `arm64`, iOS `14.0`, `jitInterface` 1, export `_rewindbox_libretro_jit_install`, 0 nouveau symbole indéfini ;
- comparé membre à membre avec `16134160894` (lot 7), seuls ces 2 binaires, `identity.json` et `LIBRETRO_CORES.txt`
  diffèrent (`azahar_libretro` `d7a27881…` lot direct 3, `desmume_libretro` `d466d7e5…` et les 241 autres fichiers,
  soit 243/247 fichiers, sont identiques octet pour octet).

Aucune IPA. Gain non mesuré sur iPhone.

## Optimisation directe ×16 — lot 9 (8 décembre 2026)

Correctif `011ba165…` (67 fichiers sur `10e4b0c6`, ajout de `mednafen/psx/mdec.c`), commit `97ae7fc43`, compilé sur
iOS (`ios-arm64`) par [run 47991324815](https://github.com/TarbleFR/RewindBox/actions/runs/47991324815) (`15m24s`,
0 erreur, 0 avertissement dans les 14 fichiers modifiés). Collection **`16138440604`** vérifiée et épinglée :

- **Lightrec JIT sans vidage du cache de registres (`deps/lightrec/emitter.c`)** :
  - réécriture sans spill ni réinitialisation du cache de registres de `rec_load_ram_inline`, `rec_store_ram_inline`
    et du chemin `mirrors_mapped` de `rec_load_direct_guarded_io` ;
  - réservation préalable de `JIT_R1` et allocation complète avant le premier branchement (sûr en créneau de retard et
    dans le cas `rs == rt`), préservation de tous les autres registres invités en cache (suppression de
    `lightrec_storeback_regs` + `lightrec_regcache_reset` autour de chaque lecture/écriture RAM), chargement direct
    `offset_ram` en une instruction et contrôle `code_walk_map` en `CBZ` basculant directement vers `c_wrapper` sur
    écriture de code en cache.
- **Interpréteur sans JIT (`mednafen/psx/cpu.c`)** :
  - remontée locale de `pgxp_mem_bits = PGXP_GetMemValidBitmap()` et `pgxp_cpu_regs = CPU_reg` dans
    `CPU_RunReal_MemPGXP` et `CPU_RunReal_PGXP` (sous garde `!(CPU_PGXP_MODES & PGXP_MODE_CPU)` pour les lectures) ;
  - voie rapide en ligne `MDFN_UNLIKELY(...)` sur `ADDU_Identity`, `LB`, `LBU`, `LW`, `SB`, `SH` et `SW` évitant les
    appels inter-unités de traduction (et le clobber des registres appelants) sur les accès ordinaires sans données
    PGXP actives.
- **MDEC ARM64 NEON (`mednafen/psx/mdec.c`)** :
  - vectorisation de `IDCT_1D_Pass1` et `IDCT_1D_Pass2` sous `MDEC_HAVE_NEON` : matrice `IDCTMatrix` 8×8 maintenue en
    registres NEON `m0..m7`, produits scalaires par `vmull_s16`/`vmlal_s16` + réductions `vpaddq_s32` sur AArch64 (et
    repli `vpadd_s32` ARMv7), arrondi `(sum + 0x4000) >> 15` et `Mask9ClampS8` vectorisés bit-exacts avec écriture
    contiguë 8 octets `vst1_s8`.

Contrôles :
- `mednafen_psx_hw_libretro` `09441611…` (`14 287 264` o) et `mednafen_psx_libretro` `b7d70bfa…` (`9 757 392` o) :
  Mach-O `arm64`, iOS `14.0`, `jitInterface` 1, export `_rewindbox_libretro_jit_install`, 0 nouveau symbole indéfini ;
- comparé membre à membre avec `16137047031` (Azahar lot 4 + Beetle lot 8), seuls ces 2 binaires, `identity.json` et
  `LIBRETRO_CORES.txt` diffèrent (`azahar_libretro` `ce437230…` lot direct 4, `desmume_libretro` `d466d7e5…` et les
  241 autres fichiers, soit 243/247 fichiers, sont identiques octet pour octet).

Aucune IPA. Gain non mesuré sur iPhone.

## Optimisation directe ×16 — lot 10 (8 décembre 2026)

Constat physique préalable (IPA 899, collection `16138793429` incluant lots 1–9, Live Debug `c7233ff9` segment 3 arrêté,
Crash Bandicoot PAL ×16 avec Lightrec JIT 2 ouvriers) : vitesse émulée passée de `34,6 Hz` (`69,2 %`) à `41,17 Hz`
(`82,3 %`), `fence_wait_ms` en jeu stable réduit de `25,4–53,9 ms` (`max_ms` `86,1 ms`) à `22,45–22,66 ms` (`max_ms`
`44,98–46,85 ms`, soit ~`45,5 ms` GPU par trame unique ×16 face à `40,0 ms` requis à 50 Hz) et `[hdcache] alloc`
totalement stabilisé à `1 209 Mio` (menus) → `1 530 Mio` constant sur 46 relevés consécutifs (0 oscillation, `4 Mio`
récupérables).

Correctif `3a6a8f42…` (67 fichiers sur `10e4b0c6`), commit `886ff59ff`, compilé sur iOS (`ios-arm64`) par
[run 48017307054](https://github.com/TarbleFR/RewindBox/actions/runs/48017307054) (`15m19s`, 0 erreur, 0 avertissement
hors `-Winitializer-overrides` dans les fichiers Beetle PSX modifiés). Collection **`16148344352`** vérifiée et
épinglée :

- **GPU Vulkan ×16 — HSR matériel + Early-Z A18 Pro (`rhi/rhi_lib_vulkan.c`, `rhi/rhi_spirv_reflect.h`, `primitive.frag`, `vram.h`, 13 shaders `.frag.inc`)** :
  - ajout de `SpecId 14` (`ALPHA_TEST`, défaut `1`) dans les 4 shaders texturés hors plafond : suppression statique des
    3 `OpKill` (`discard`) quand `ALPHA_TEST = 0` et `TRANSPARENCY_MODE == OPAQUE`, déverrouillant le HSR matériel et
    l'Early-Z TBDR de l'Apple A18 Pro ;
  - ajout de `SpecId 15` (`PALETTE_CACHE`, défaut `1`) dans les 13 shaders texturés/feedback (`sample_vram_atlas`) ;
  - tri avant-arrière des primitives opaques plaçant les polygones solides `!alpha_test` en premier afin de peupler le
    tampon de profondeur pour le rejet Early-Z des découpes alpha restantes ;
  - ombre VRAM CPU exacte 1 Mio (`vram_shadow`) + bitset `vram_shadow_valid` + cache direct-mapped 512 entrées indexé
    par `(sampled_vram, pal_x, pal_y, shift, u_rem, gen)` et invalidé par masque de pages 32 bits (`vram_cache_pages`,
    aucune purge causée par les effacements/dessins des tampons d'affichage) ; élimine les faux positifs sur atlas 4 bpp
    compacts, CLUT 8 bpp clairsemées contenant des entrées `0x0000` inutilisées et textures 16 bpp ; alimente aussi
    `full_opaque_cover` pour les quads/triangles droits texturés solides ;
  - voie matérielle `vkCmdCopyImage` (`MTLBlitCommandEncoder` avec LCC) pour les blits VRAM→VRAM `Domain_Scaled`
    non-chevauchants, non-masqués, `!force_mask_bit`, sans bouclage et `msaa == 1` (préservant la contenance
    `RedirectSlot`, les barrières pré/post exactes et `mip_dirty_rect` via `rect_extend_bounding_box`), ainsi que pour
    les bordures noires prouvées (`renderer_vram_rect_is_all_zero`) sur `partial_slot` PAL/letterbox.
- **Lissage adaptatif (`rhi/shaders_vulkan/mipmap_blur.frag`, `mipmap.energy.blur.frag.inc`, `rhi/rhi_lib_vulkan.c`)** :
  - remplacement du flou 9 taps au plus proche par un filtre tente bilinéaire 4 taps mathématiquement identique
    (`(±0.5, ±0.5) * inv_resolution`, `StockSampler_LinearClamp`, 386 mots SPIR-V contre ~1050, poids intérieurs et
    clamping bords/coins identiques) ; déverrouillage de `partial_slot` avec `adaptive_smoothing == true`.
- **Lightrec JIT (`deps/lightrec/lightrec-private.h`, `deps/lightrec/lightrec.c`, `deps/lightrec/emitter.c`)** :
  - `code_lut` relatif 32 bits sur ARM64 64 bits (`code_exec_base = exec_start - 4`, réduisant la LUT de `5,0 → 2,5 Mio`,
    densité L1/L2 doublée, suppression des décalages `LSL #1` dans le dispatcher et les 3 chemins d'invalidation) ;
  - dispatch direct en ligne dans `lightrec_emit_end_of_block` pour cibles RAM statiques (`J`, `JAL`, branchements
    conditionnels externes — zéro SMC, 100 % cohérent W^X iOS et invalidations `code_lut`, `BR` dédié par site dans le
    BTB de l'A18 Pro) ;
  - test RAM prioritaire `jit_bmsi(JIT_V0, BIT(28))` dans `generate_dispatcher` (5 → 2 instructions sur ~99,9 % des
    retours RAM).
- **Interpréteur CPU sans JIT (`mednafen/psx/cpu.c`)** :
  - `local_bdbt` en registre (supprime l'écriture globale `s_cpu.BDBT = 0` à chaque instruction), masque 32 bits
    `ra_mask` des `ReadAbsorb[0..31]` non nuls (évite 5 lectures/écritures et blocages de store-forwarding sur ~85 % des
    instructions) et `DO_LDS()` rapide évitant l'écriture vers l'emplacement factice 34 quand `LDWhich == 0x22` — exact
    au cycle et compatible sauvegardes d'état.

Contrôles :
- `mednafen_psx_hw_libretro` `f541c7bd…` (`14 352 800` o) et `mednafen_psx_libretro` `79592540…` (`9 806 544` o) :
  Mach-O `arm64`, iOS `14.0`, `jitInterface` 1, export `_rewindbox_libretro_jit_install`, 0 nouveau symbole indéfini, 0
  import interdit ;
- comparé membre à membre avec `16138793429` (IPA 899 : Azahar lot 5 + Beetle lot 9), seuls `mednafen_psx_hw_libretro`,
  `mednafen_psx_libretro`, `azahar_libretro` (`7003e0da…`, lot direct 6 inclus et préservé), `identity.json` et
  `LIBRETRO_CORES.txt` diffèrent (`desmume_libretro` `d466d7e5…` et les 241 autres fichiers, soit 242/247 fichiers, sont
  identiques octet pour octet).

Aucune IPA. Gain du lot 10 non mesuré sur iPhone.

## Optimisation directe ×16 — lot 11 (8 décembre 2026)

Constat physique préalable (IPA 900, collection `16151386212` incluant lots 1–10, `uuid=7059F7B6-9BC9-3E90-8BC9-83B1032F4AB0`,
Live Debug `c7233ff9` segment 4 arrêté, Crash Bandicoot PAL ×16 avec Lightrec JIT 2 ouvriers) :
- moyenne session `14 265` trames en `310,03 s` actives (`312,747 s` moins `2,72 s` de pause menu) = **`46,01 Hz`
  (`92,0 %`)** (vs `34,6 Hz` IPA 897, `41,17 Hz` IPA 899), 10 fenêtres `[rb-perf]` (`direct=600/600`, `slot_wait_ms`
  `0,003–0,004 ms`, `handoff_ms` `0,215–0,270 ms`) entre **`42,40 Hz` et `47,81 Hz`** (`fence_wait_ms`
  `1,424–23,644 ms`, `max_ms` `33,229–43,520 ms`), HUD vidéo `47,2–48,0` FPS en plans serrés (`GPU 1,2–1,5 ms`) et
  `37,4–42,0` FPS sur plans 3D larges (`GPU 10,0–13,0 ms` sous contention DRAM), fidélité visuelle 100 % nette sur 8
  clips MP4 (0 régression du lot 10) ;
- **cause dominante prouvée par le journal** : `[Vulkan]: Device memory allocated` à `1 209 Mio` au boot (`640×472×16`)
  puis `1 530 → 1 006 → 1 486 → 1 006 → 1 486 Mio` sur 43 relevés consécutifs de jeu `512×256×16` (`1 486 = 526 + 480`
  `scaled_framebuffer` `1024×480` non compressé avec `STORAGE_BIT` + `480` `transient_depth` `16384×7680`), démontrant
  que les trames 3D retombaient encore dans `!use_redirect` (sans LCC Apple GPU et avec charge mémoire DRAM de
  `480 Mio`) ; Lightrec confirme `Using 32-bit LUT`, `CODE 2437 Kio` pour `247 Kio` MIPS (`avg. IPI 9,84`,
  `offset_ram == offset_bios == offset_scratch`, `mirrors_mapped = true`).

Correctif `b7994224…` (68 fichiers sur `10e4b0c6`), commit `074fffc1f`, compilé sur iOS (`ios-arm64`) par
[run 48084663034](https://github.com/TarbleFR/RewindBox/actions/runs/48084663034) (`16m08s`, 0 erreur, 0 avertissement
hors `-Winitializer-overrides` dans les fichiers Beetle PSX modifiés). Collection **`16179922405`** vérifiée et
épinglée :

- **GPU Vulkan ×16 — élimination du repli `480 Mio` `scaled_framebuffer` / `transient_depth` (`rhi/rhi_lib_vulkan.c`)** :
  - `fbatlas_write_fragment` : vidage de la passe ouverte quand `GP0(E3h/E4h)` déplace le rectangle de dessin vers une
    zone VRAM totalement disjointe (`!rect_intersects(&renderpass.rect, &renderpass.scissor)`), avant le verrouillage de
    palette et `fbatlas_read_texture` (empêche la fusion Buffer A + Buffer B sur `kept_pass_valid` quand le ciel est
    effacé par polygones au lieu de `GP0(02h)`) ;
  - `renderer_resolve` : matérialisation `Domain_Scaled` différée dans `renderer_flush_resolves` (avec garde
    `redirect_continue` et flush pré-sélection dans `renderer_blit_vram`) pour ne plus matérialiser de `RedirectSlot` sur
    les `scaled_resolves` recouverts abandonnés en passe pleine couverture ;
  - couverture opaque exacte au pixel : remplacement du tableau borné à 16 rectangles par un bitmap `opaque_cover_bits`
    de 64 Kio (`512×16` mots `uint64_t`, remise à zéro paresseuse `[y_min, y_max)`) + anneau de 4 triangles droits +
    suivi `pass_was_all_zero` (`1 Kio`) permettant `LOAD_OP_CLEAR {0,0,0,0}` exact au bit près sur `RedirectSlot` LCC
    quand chaque pixel découvert de `rect` appartient à un bloc `8×8` prouvé `0x0000` avant la passe ;
  - `RedirectSlot` décalés pour toute origine `(rect->x, rect->y)` (suppression du blocage `(x & 3) == 0 && (y & 3) == 0`)
    via `origin_x = rect->x & ~3u`, `origin_y = rect->y & ~3u` (phase de trame `gl_FragCoord & 3` exacte au bit près,
    `render_area` ancré à `(0, 0)` + `fb_extent` pour conserver `MTLLoadActionClear/DontCare` matériel avec
    `default_scissor` exact sur `rect`) sur l'ensemble des 8 sites consommateurs ;
  - scanout multi-slots sans matérialisation (`renderer_scanout_to_texture`) : sélection du slot d'intersection maximale
    + `partial_border_slots[4]` servant directement toute bordure contenue dans l'autre `RedirectSlot` (ex. `display_fb`
    PAL `512×256` chevauchant 16 lignes du second tampon à `y=240`) sur les deux voies `vkCmdCopyImage` et quad ;
  - généralisation de `pure_clear` à tout effacement `GP0(02h)` pur aligné `8×8` `> 640×512` (ex. `1024×480`) vers le
    `framebuffer` 2 Mio `VK_FORMAT_R32_UINT` (`commandbuffer_copy_buffer_to_image_blits`), profondeur de repli bornée
    par paliers `(ox+pw, oy+ph)` et extension `redirect_continue` dans le palier alloué quand les bordures ajoutées sont
    couvertes ;
  - déverrouillage de `SpecId 14` (`ALPHA_TEST=0`) sur les primitives `SEMI_TRANS` et opaques masquées sans texel
    `0x0000` (`SemiTransparentState.alpha_test`, 0 modification SPIR-V requise, déverrouillant l'Early-Z A18 Pro sur la
    géométrie semi-transparente occluse).
- **Lightrec JIT (`deps/lightrec/regcache.c`, `deps/lightrec/emitter.c`)** :
  - score d'éviction `reg_evict_cost` préservant `offset_ram` en registre au-dessus des constantes nulles et registres
    MIPS propres (tout en gardant `REG_IS_DIRTY` prioritaire) et chargement 1 instruction (`jit_ldxi` 4 o au lieu de
    `jit_movi` 12 o) sur défaut de cache ;
  - suppression de l'allocation temporaire prématurée auto-évinçante dans `rec_load_direct` (`mirrors_mapped`) et
    réutilisation `rec_add_offset` dans `rec_store_direct` (`offset_ram == offset_scratch`).

Contrôles :
- `mednafen_psx_hw_libretro` `6973f968…` (`14 352 808` o) et `mednafen_psx_libretro` `43aff257…` (`9 806 544` o) :
  Mach-O `arm64`, iOS `14.0`, `jitInterface` 1, export `_rewindbox_libretro_jit_install`, 0 nouveau symbole indéfini, 0
  import interdit ;
- comparé membre à membre avec `16151386212` (IPA 900 : Azahar lot 7 + Beetle lot 10), seuls `mednafen_psx_hw_libretro`,
  `mednafen_psx_libretro`, `identity.json` et `LIBRETRO_CORES.txt` diffèrent (`azahar_libretro` `d923728f…` lot direct 7,
  `desmume_libretro` `d466d7e5…` et les 241 autres fichiers, soit 243/247 fichiers, sont identiques octet pour octet) ;
- validation programmatique `libretro_source_collections.verify(spec, macho)` réussie.

Embarqué dans l'IPA privée 901 (`16184192347`) et mesuré sur iPhone 16 Pro (Live Debug `c7233ff9` segment 5 arrêté,
Crash Bandicoot PAL ×16 avec Lightrec JIT 2 ouvriers) :
- régression `480 Mio` `scaled_framebuffer` / `transient_depth` éliminée sur les deux scènes 3D (`[Vulkan]: Device memory allocated` stabilisé sans oscillation `1 530 → 1 006 → 1 486 Mio` tant qu'aucun upload CPU→VRAM ne recouvre un `RedirectSlot`) ;
- Tawna Bonus Round (fenêtre W2) : **`50,00 Hz` verrouillés (`100 %`)**, `fence_wait_ms` `6,80 ms` (`T_gpu ≈ 26,8 ms` par trame unique 3D, HUD `EMU 8,8–9,6 ms`) ;
- Native Fortress (fenêtres W3/W4) : **`45,8–46,9 Hz` (`91,6–93,8 %`)**, `fence_wait_ms` `18,6–20,7 ms` (`T_gpu ≈ 38,6–40,7 ms`, pics `50–59 ms` lors du tourbillon de Crash et de l'éclatement de caisses, où chaque primitive semi-transparente texturée exécutait deux passes `semi_transparent_opaque` + `semi_transparent`).

## Optimisation directe ×16 — lot 12 (8 décembre 2026)

Correctif `baa2cdc1…` (68 fichiers sur `10e4b0c6`), commit `81cecfe47`, compilé sur iOS (`ios-arm64`) par
[run 48118758126](https://github.com/TarbleFR/RewindBox/actions/runs/48118758126) (`10m40s`, 0 erreur, 0 avertissement
hors `-Winitializer-overrides` dans les 4 fichiers modifiés). Collection **`16194322947`** vérifiée et épinglée :

- **GPU Vulkan ×16 (`rhi/rhi_lib_vulkan.c`)** :
  - classification exacte du bit STP (bit 15) des primitives semi-transparentes texturées (`vram_clut16_stp0` + `vram_clut16_stp1`, `VRAM_BLK_HAS_STP0_WORD` / `VRAM_BLK_HAS_STP1_WORD`, champ 3 bits `VRAM_TEX_HAS_ZERO | VRAM_TEX_HAS_STP0 | VRAM_TEX_HAS_STP1` dans `VramAlphaCacheEntry.needs_alpha`, actif même sous `texture_window` via `rhi_sampled_vram_rect`, sortie rapide O(1) `(res & (res - 1u)) == 0u`) : supprime totalement la passe `semi_transparent_opaque` quand `!has_stp0` (0 sommet, 0 fragment, 0 double lecture VRAM sur fumée/tourbillon/éclats) et promeut directement en `opaque_textured` quand `!has_stp1 && !mask_test && nearest` (déverrouillant HSR matériel + Early-Z + `opaque_cover_bits`) ;
  - suppression de la fuite permanente `300–512 Mio` sur `scaled_framebuffer` dans `renderer_copy_cpu_to_vram` : quand `!mask_test` et l'upload recouvre un `RedirectSlot` (test `cov_x && cov_y` sûr au bouclage VRAM), invalide `slot->rect.width = 0` sans matérialiser ;
  - `REDIRECT_SLOTS` porté de `2` à `4` avec paliers compacts `64×64` et `128×128`.
- **Lightrec JIT (`deps/lightrec/lightrec.c`, `deps/lightrec/emitter.c`)** :
  - ajout de `lightrec_mark_block_pages(state, block)` après `lut_write` dans `lightrec_precompile_block()`, établissant l'invariant exact `code_lut[w] != NULL => code_walk_map[w] == 1` ;
  - déplacement de l'écriture `code_lut[addr & ~3] = 0` dans la branche froide de `rec_store_invalidate_blocks_check` (supprime la pollution mémoire `code_lut` 4 Mio sur le chemin chaud des `SB`/`SH`/`SW` hors créneau de retard) et test de segment KUSEG/KSEG0 réduit de 7 instructions / 2 branches à 2 instructions / 1 branche dans `rec_store_ram_inline`.
- **Interpréteur CPU sans JIT (`mednafen/psx/cpu.c`)** :
  - voie rapide RAM KUSEG/KSEG0 en un seul test (`(address & 0x7FFFFFFFu) < 0x00800000u`) sur les 6 aides `ReadMemory_u{8,16,32}_fast` et `WriteMemory_u{8,16,32}_fast` (repli KSEG1 préservé) ;
  - mise en cache registre de `CP0.SR & 0x10000u` (`local_sr_isc`) dans `CPU_RUNREAL_NAME`, synchronisée au seul point d'écriture `CP0REG_SR` (`MTC0`).

Contrôles :
- `mednafen_psx_hw_libretro` `2f4d48d4…` (`14 369 192` o) et `mednafen_psx_libretro` `6d18fbc9…` (`9 806 544` o) :
  Mach-O `arm64`, iOS `14.0`, `jitInterface` 1, export `_rewindbox_libretro_jit_install`, 0 nouveau symbole indéfini, 0
  import interdit ;
- comparé membre à membre avec `16184192347` (IPA 901 : Azahar lot 9 + Beetle lot 11), seuls `mednafen_psx_hw_libretro`,
  `mednafen_psx_libretro`, `identity.json` et `LIBRETRO_CORES.txt` diffèrent (`azahar_libretro` `e3826c5b…` lot direct 9,
  `desmume_libretro` `d466d7e5…` et les 241 autres fichiers, soit 243/247 fichiers, sont identiques octet pour octet) ;
- validation programmatique `libretro_source_collections.verify(spec, macho)` réussie.

Aucune IPA. Gain du lot 12 non mesuré sur iPhone.

## Optimisation directe ×16 — lot 13 (8 décembre 2026)

Correctif `6adfddf2…` (68 fichiers sur `10e4b0c6`), commit `dc152432d`, compilé sur iOS (`ios-arm64`) par
[run 48127172298](https://github.com/TarbleFR/RewindBox/actions/runs/48127172298) (`16m37s`, 0 erreur, 0 avertissement
hors `-Winitializer-overrides` dans les fichiers modifiés). Collection **`16199256831`** vérifiée et épinglée :

- **Shaders SPIR-V de scanout et résolution mipmap (`rhi/rhi_lib_vulkan.c`, `dither.h`, 6 `.inc` précompilés)** :
  - ajout de `SpecId 12` (`DITHER_SHIFT`, aliasant `SpecConstIndex_NativeColor` sur des pipelines distincts) dans `scaled.dither.quad.frag.inc`, `unscaled.dither.quad.frag.inc` et `mipmap.dither.resolve.frag.inc` : voie rapide spécialisée à la compilation utilisant `DITHER_SHIFT` et les littéraux `31.0f` / `1.0f/31.0f` (`dither_scale = 1.0f`, 100 % bit-exact FP32), supprimant les 4 lectures UBO `DitherInfo` et 1 `FMul` par pixel sur `33,5 M` pixels à chaque trame 3D ;
  - remontée du branchement `SpecId 11` (`SRC_PRIMARIES_IDENTITY`) avant les 2 lectures de push-constants (`registers.sdr_eotf`, `registers.src_primaries`) dans les 6 shaders SDR (`scaled.dither.quad`, `unscaled.dither.quad`, `mipmap.dither.resolve`, `scaled.quad`, `unscaled.quad`, `mipmap.resolve`), permettant à Metal d'éliminer les deux lectures et tout le bloc de rotation de primaires en Rec.709 par défaut.
- **Shaders SPIR-V texturés / feedback non mis à l'échelle (`vram.h`, 6 `.inc` précompilés)** :
  - remplacement de `clamp_coord(vUV)` flottant (`4× OpConvertSToF + vec2 FClamp`) suivi de `OpConvertFToS` par un `SClamp(OpConvertFToS(uv), vTexLimits.xy, vTexLimits.zw)` entier direct (mathématiquement identique pour tout `vUV` fini et `0 <= min <= max`) sur les 26 appels appariés `clamp_coord + sample_vram_atlas` des 4 shaders `textured{,.ceiling}{,.msaa}.unscaled.frag.inc` (les 2 appels non appariés `jinc2`/`3point` restent intacts via `sample_vram_atlas_clamped`) et dans `feedback{,.msaa}.unscaled.frag.inc`.

Contrôles :
- `mednafen_psx_hw_libretro` `dc16c666…` (`14 369 200` o) : Mach-O `arm64`, iOS `14.0`, `jitInterface` 1, export
  `_rewindbox_libretro_jit_install`, 0 nouveau symbole indéfini, 0 nouvel import interdit ;
- comparé membre à membre avec `16197010625` (Azahar lot 10 + Beetle lot 12), seuls `mednafen_psx_hw_libretro`,
  `identity.json` et `LIBRETRO_CORES.txt` diffèrent (`mednafen_psx_libretro` `6d18fbc9…` lot 12, `azahar_libretro`
  `a470bce5…` lot direct 10, `desmume_libretro` `d466d7e5…` et les 241 autres fichiers, soit 244/247 fichiers, sont
  identiques octet pour octet) ;
- validation programmatique `libretro_source_collections.verify(spec, macho)` réussie.

Aucune IPA. Gain du lot 13 non mesuré sur iPhone.

## Observation physique IPA 902 et optimisation directe ×16 — lot 14 (8 décembre 2026)

**Observation physique IPA 902 (`16203895915`, lots 1–13, Live Debug `c7233ff9` segment 7 arrêté, Crash Bandicoot PAL ×16 `8192×4096` avec Lightrec JIT 2 ouvriers, `14 147` trames PAL)** :
- `avg. IPI` Lightrec abaissé de `9,84` à **`8,598`** (`−12,6 %`), remise directe Metal `direct=600/600` sur chaque fenêtre de jeu ;
- Bonus Round (W7) verrouillé à **`50,00 Hz`** (`fence_wait_ms` `1,85 ms`) ;
- Native Fortress (W4/W5/W8/W9) entre **`45,3` et `46,3 Hz`** (`fence_wait_ms` `17–21 ms`), corrélé (`1,000`) aux pics `[hdcache] alloc` `+224/+240/+256 Mio` (`512×448/480/512 × 16`) causés par le repli `!use_redirect` vers `scaled_framebuffer` (avec `VK_IMAGE_USAGE_STORAGE_BIT`, coupant la compression LCC du GPU Apple) et par la copie de scanout `128 Mio → 128 Mio` (`vkCmdCopyImage`).

**Correctif lot 14 (`59e18b06…`, `rhi/rhi_lib_vulkan.c` seul modifié par rapport au lot 13)**, commit `845cc4c2f`, compilé sur iOS (`ios-arm64`) par [run 48165714130](https://github.com/TarbleFR/RewindBox/actions/runs/48165714130) (`13m43s`, 0 erreur, 0 avertissement dans `rhi_lib_vulkan.c`). Collection **`16220956236`** vérifiée et épinglée :
- **Couverture opaque par polygones convexes (`renderer_rasterize_opaque_convex_poly`)** : rastériseur conservateur en double précision (`eps = 1e-4*(|nx|+|ny|)`) branché sur `renderer_track_opaque_quad` (quads convexes `v0→v1→v3→v2` + repli 2 triangles) et `renderer_track_opaque_triangle`, validé à 0 faux positif sur 15 000 tests.
- **Découpe anti-fusion tampons A/B (`fbatlas_write_fragment`)** : ferme une passe de taille écran (`w >= 256`, `160 <= h <= 256`) lorsqu'un dessin disjoint porterait l'emprise verticale `> 256`, évitant les fusions `512×448/480/512`.
- **`scaled_framebuffer` compatible LCC (`resolve_to_scaled_frag_spv`, `renderer_ensure_scaled_fb_storage`)** : suppression de `VK_IMAGE_USAGE_STORAGE_BIT` lorsque `msaa == 1` ; `renderer_flush_resolves` exécute une passe fragment unique (shader SPIR-V 1.0 de 332 mots validé bit-exact `0,0 ULP` par rapport à `abgr1555()` sur 20 009 valeurs VRAM 32 bits, regroupement des blocs `8×8` en bandes horizontales, `LOAD_OP_DONT_CARE` sur couverture pleine) et promotion paresseuse `STORAGE_BIT` uniquement aux deux sites rares de blit compute (`renderer_flush_blit` et `renderer_blit_vram` auto-recouvrant).
- **Scanout zéro copie pour `RedirectSlot` (`can_borrow_ring`, `zero_copy`)** : ajout de `VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT` + `Layout_General` sur les images `scanout_ring` compatibles (`LibretroVulkanRenderer.m` accepte `VK_IMAGE_LAYOUT_GENERAL` en remise directe), ancrage propre multiple de 4 (`0 / 240 / 256`), emprunt direct de `scanout_ring[cur_ring_idx]` hors protection avec gardes COW/détachement (`renderer_cow_redirect_slot`, `renderer_detach_scanout_image_from_redirects`) et temporisation automatique (`scanout_borrow_cooldown = 120` après 3 détachements) ; supprime l'effacement plein écran et la copie `128 Mio → 128 Mio` (y compris sur `partial_has_slot_border` en ne copiant que la bande de bordure).
- **Mémoire transitoire dédiée (`ImageDomain_Transient`)** : `deviceallocator_allocate_image_memory(..., force_dedicated)` force `alloc_allocate_dedicated` (pour `MTLStorageModeMemoryless` sous MoltenVK) et `deviceallocator_allocate` ne recycle `heap->blocks` que hors allocation dédiée.

Contrôles :
- `mednafen_psx_hw_libretro` `8ba022b9…` (`14 385 592` o) : Mach-O `arm64`, `platform=2`, `fileType=6`, iOS `14.0.0`, `jitInterface` 1, arène `16 Mio`, export `_rewindbox_libretro_jit_install` + ABI libretro complet, `0` nouveau symbole indéfini, `0` avertissement dans `rhi_lib_vulkan.c` ;
- comparé membre à membre avec `16203895915` (IPA 902 : Azahar lot 11 + Beetle lot 13), seuls `mednafen_psx_hw_libretro`, `identity.json` et `LIBRETRO_CORES.txt` diffèrent (`azahar_libretro` `5a04f3af…`, `mednafen_psx_libretro` `6d18fbc9…`, `desmume_libretro` `d466d7e5…` et les 241 autres fichiers, soit 244/247 fichiers, sont identiques octet pour octet) ;
- validation programmatique `libretro_source_collections.verify(spec, macho)` réussie.

Aucune IPA. Gain du lot 14 non mesuré sur iPhone.

## Optimisation directe ×16 — lot 15 (8 décembre 2026)

Correctif `0d353256…` (`rhi/rhi_lib_vulkan.c` seul modifié par rapport au lot 14), commit `0b6de294e`, compilé sur iOS (`ios-arm64`) par [run 48169879196](https://github.com/TarbleFR/RewindBox/actions/runs/48169879196) (`17m24s`, 0 erreur, 0 avertissement dans `rhi_lib_vulkan.c`). Collection **`16223682963`** vérifiée et épinglée :
- **Généralisation du scanout zéro copie à toutes les résolutions PS1 + garde de bordures noires (`renderer_flush_render_pass`)** :
  - `can_borrow_ring` correspond désormais directement aux dimensions d'affichage `cur_disp` (`256×240`, `320×224`, `320×240`, `368×240`, `512×216`, `512×240`, `512×256`, `640×480`…), avec ancrages multiples de 4 horizontaux (`0 / 320 / 512 / display_fb_xstart`) et verticaux (`0 / 240 / 256 / display_fb_ystart`) et filtre de taille écran (`rect >= cur_disp / 2`) empêchant les petits RTT hors écran de détourner `scanout_ring` ;
  - garde de propreté des bordures noires : l'emprunt d'un `scanout_ring` non plein-cadre n'est activé que si `copy_borders_clean` couvre déjà le rectangle et si `ra_ox == 0 && ra_oy == 0` ou si l'effacement matériel est noir pur (`clear_is_black`), tout en conservant `rm->copy_borders_clean` sur effacement matériel noir à `(0, 0)` (zéro copie COW spurieuse ni défaut de bordure en letterbox).
- **Chemins rapides bitmask O(1) dans `FBAtlas` (`fbatlas_*`)** :
  - ajout de trois masques `1 Kio` (`texture_rendered`, `texture_read_bits`, `tex_read_ready_unscaled`) manipulés par masques de ligne 4 mots (`fbatlas_compute_row_mask`, prouvés exacts à 100 % sur `20 010` cas aléatoires et aux bornes avec bouclage VRAM) :
  - `fbatlas_texture_rendered()` (appelé jusqu'à 2× par primitive texturée) remplace le balayage bloc par bloc par un test bitmask sur 32 blocs/mot (avec sortie O(1) quand aucun bloc rendu n'est actif) ;
  - `fbatlas_flush_render_pass()` efface `STATUS_TEXTURE_READ` de façon creuse via `texture_read_bits` au lieu de balayer les `8 192` blocs (`32 Kio`) ;
  - `fbatlas_read_texture(Domain_Unscaled)` court-circuite en O(1) les boucles `fbatlas_sync_domain`/`fbatlas_read_domain` répétées sur une fenêtre de texture et une CLUT déjà synchronisées dans la passe courante (invalidation sur toute écriture/résolution/barrière/extension de passe, compteur `tex_read_barrier_gen` garantissant l'ordre exact des barrières palette) ;
  - `fbatlas_mark_blocks()` passe à l'écriture par mots de ligne 32 bits.

Contrôles :
- `mednafen_psx_hw_libretro` `0b2e38a4…` (`14 385 600` o) : Mach-O `arm64`, `platform=2`, `fileType=6`, iOS `14.0.0`, `jitInterface` 1, arène `16 Mio`, export `_rewindbox_libretro_jit_install` + ABI libretro complet, `0` nouveau symbole indéfini, `0` avertissement dans `rhi_lib_vulkan.c` ;
- comparé membre à membre avec `16221889225` (Azahar lot direct 12 + Beetle lot 14), seuls `mednafen_psx_hw_libretro`, `identity.json` et `LIBRETRO_CORES.txt` diffèrent (`azahar_libretro` `2baa29e5…`, `mednafen_psx_libretro` `6d18fbc9…`, `desmume_libretro` `d466d7e5…` et les 241 autres fichiers, soit 244/247 fichiers, sont identiques octet pour octet) ;
- validation programmatique `libretro_source_collections.verify(spec, macho)` réussie.

Aucune IPA. Gain du lot 15 non mesuré sur iPhone ; tous les axes Beetle PSX HW/SW examinés.

## Observation physique IPA 903 et optimisation directe ×16 — lot 16 (9 décembre 2026)

**Observation physique IPA 903 (`16224919578`, lots 1–15, `uuid=BCCBF711-D279-3069-BDDB-845123304016`, Live Debug `c7233ff9` segment 8 arrêté, Crash Bandicoot PAL ×16 `8192×4096` avec Lightrec JIT 2 ouvriers `avg. IPI 8,55–8,56`, `16 537` trames, 8 clips MP4 Fastlink vérifiés à `0` défaut visuel)** :
- `direct=600/600` (`slot_wait_ms` `0,003–0,004 ms`, `handoff_ms` `0,246–0,320 ms`), `[hdcache] alloc` totalement plat à `1 466 Mio` sur 25 relevés consécutifs (zéro réallocation en jeu) ;
- 1er tunnel et 1re poursuite Boulders (`4d106e6a.mp4` `00:00–00:15`) : **`50,0 FPS` verrouillés (`100 %`)**, `EMU 4,7–5,7 ms`, `GPU 0,7–1,1 ms` ;
- 2e tunnel, arrêt immobile dans le tunnel, 2e poursuite et autel statique de fin de niveau (`4d106e6a` `00:16–00:37`, `efe51092..09439fd9`) : décrochage GPU brutal ×4,5 (`EMU` passe à `22,2–27,9 ms`, `32–42 FPS`, `fence_wait_ms` grimpe de `10,35` à **`34,11 ms`**, `max_ms` `51,4–58,0 ms`), puis retour instantané à **`50,0 FPS` (`EMU 5,5–6,5 ms`, `GPU 0,6–0,9 ms`)** dès la réapparition (`00:38–00:39`, excluant le bridage thermique).
- **Cause racine prouvée dans `rhi/rhi_lib_vulkan.c` (`renderer_build_attribs`)** : `vram_prov_op(self, rect.x, rect.y, rect.width, rect.height, 2)` recevait la boîte englobante **non cisaillée** des primitives 3D au lieu de `rect_scissor(&rect, &self->render_state.draw_rect)`. Tout triangle 3D dépassant `x >= 512` ou `y >= 216/240` invalidait les métadonnées alpha/STP (`vram_blk_flags`, `vram_blk_nibbles`, `vram_shadow_valid`, `vram_clut16_*`) et posait `vram_gpu_written = 1` sur les pages de textures/CLUT intactes (`x = 512..1023`), forçant `ALPHA_TEST=1` (`OpKill`/`discard` cassant HSR matériel + Early-Z sur Apple A18 Pro), `FB_FEEDBACK=1`, la double passe semi-transparente et le repli `!use_redirect` vers `scaled_framebuffer` + copie de scanout `128 Mio`.

**Correctif lot 16 (`22383be5…`, `rhi/rhi_lib_vulkan.c` seul modifié par rapport au lot 15)**, commit `233479a07`, compilé sur iOS (`ios-arm64`) par [run 48279285893](https://github.com/TarbleFR/RewindBox/actions/runs/48279285893) (`18m03s`, 0 erreur, 0 avertissement dans `rhi/rhi_lib_vulkan.c`). Collection **`16272596591`** vérifiée et épinglée :
- **`renderer_build_attribs`** : cisaillage exact de `rect` contre `&self->render_state.draw_rect` (`TTRect draw_scissored = rect_scissor(&rect, &self->render_state.draw_rect)`) avant `vram_prov_op(..., 2)` (omis si vide).
- **`renderer_blit_vram` (`GP0(80h)` `MoveImage`)** : sortie rapide déplacée avant toute invalidation si `rect_eq(dst, src)` ou vide ; sur copie `Domain_Unscaled` non masquée, disjointe, sans bouclage, sans provenance GPU sur `src` et `vram_shadow` valide, recopie exacte de `vram_shadow` (avec `| 0x8000u` si `force_mask_bit`), recalcul exact des métadonnées blocs/CLUT via `renderer_vram_meta_load_u16` et effacement de provenance GPU sur les blocs `8×8` alignés de `dst`.
- **`renderer_vram_meta_load_u16` & `renderer_vram_meta_clear_rect`** : découpage en jusqu'à 4 tuiles sans bouclage sur uploads non masqués, saut du `memcpy` auto-recouvrant quand `vram == self->vram_shadow && !set_mask`, rebalayage exact des 64 texels depuis `vram_shadow` sur écriture partielle d'un bloc valide (sans cumul monotone de drapeaux périmés), et mise à zéro exacte de `vram_shadow`/`vram_shadow_valid`/`vram_clut16_*` sur `clear_rect(0)` (vérifié à 100 % sur 400 opérations aléatoires + 20 000 contrôles d'invariants).
- **`renderer_flush_render_pass` (`can_borrow_ring`)** : extension de l'emprunt zéro copie `scanout_ring` aux rectangles PAL centrés/décalés (`bra_x != 0 || bra_y != 0`) quand `clear_candidate == NULL && !cover_needs_clear_black` et bordures couvertes, en forçant l'effacement noir matériel `MTLLoadActionClear {0,0,0,0}`.

Contrôles :
- `mednafen_psx_hw_libretro` `cdc2c13d…` (`14 385 608` o) : Mach-O `arm64`, iOS `14.0.0`, `jitInterface` 1, arène `16 Mio`, export `_rewindbox_libretro_jit_install`, `0` nouveau symbole indéfini, `0` avertissement dans `rhi/rhi_lib_vulkan.c` ;
- comparé membre à membre avec `16224919578` (IPA 903 : Azahar lot direct 13 + Beetle lot 15), seuls `mednafen_psx_hw_libretro`, `identity.json` et `LIBRETRO_CORES.txt` diffèrent (`azahar_libretro` `c8d71fad…`, `mednafen_psx_libretro` `6d18fbc9…`, `desmume_libretro` `d466d7e5…` et les 241 autres fichiers, soit 244/247 fichiers, sont identiques octet pour octet) ;
- validation programmatique `libretro_source_collections.verify(spec, macho)` réussie.

Aucune IPA. Gain du lot 16 non mesuré sur iPhone.

## Optimisation directe ×16 — lot 17 (9 décembre 2026)

Correctif `73e8aa35…` (`rhi/rhi_lib_vulkan.c` seul modifié par rapport au lot 16), commit `b260ab923` (intégré au run conjoint [48287365368](https://github.com/TarbleFR/RewindBox/actions/runs/48287365368) sur `1a990f45b` avec Azahar direct lots 14–15, `16m41s`, 0 erreur, 0 avertissement dans `rhi/rhi_lib_vulkan.c`). Collection **`16274878825`** vérifiée et épinglée :
- **Récupération mémoire unifiée GPU (`rhi/rhi_lib_vulkan.c`)** — motivée par `[hdcache] alloc` figé à `1 466 Mio` sur 15 000 trames de jeu `512×256×16` et culminant à `1 837 Mio` au reset BIOS `10240×7552` dans la session 8 IPA 903 :
  - **`renderer_new_scanout` → `renderer_detach_inactive_image_from_redirects`** : détache immédiatement les `RedirectSlot` inactifs (`rect.width == 0`) conservant une référence vers une ancienne image `scanout_ring` remplacée lors d'un changement de résolution (empêche la rétention permanente des images BIOS `295 Mio`) ;
  - **`renderer_end_frame` → `renderer_reclaim_idle_gpu_memory`** (destruction différée Granite après soumission, 0 barrière ni stall supplémentaire, omis si une passe reste ouverte) :
    - libère les `RedirectSlot` inactifs (`rect.width == 0`) après `180` trames d'inactivité (`~3–3,6 s`) ;
    - libère `scaled_read_snapshot` après `300` trames d'inactivité (`~5–6 s`) ;
    - libère `scaled_framebuffer` (+ `scaled_views` + `bias_framebuffer`) après `300` trames d'inactivité lorsque `msaa == 1`, les files de résolutions/blits sont vides et **chaque** bloc `8×8` `FBAtlas` hors `RedirectSlot` actif (inclusion stricte `8×8` préservant les bords non alignés) est en `STATUS_FB_ONLY` ou `STATUS_FB_PREFER` (rétrograde `STATUS_FB_PREFER → STATUS_FB_ONLY` en nettoyant `STATUS_SFB_*` sans toucher aux blocs des `RedirectSlot` actifs ; revérification espacée toutes les 60 trames si un bloc hors slot reste vivant).

Contrôles :
- `mednafen_psx_hw_libretro` `1861a114…` (`14 385 608` o) : Mach-O `arm64`, `platform=2`, `fileType=6`, iOS `14.0.0`, `jitInterface` 1, arène `16 Mio`, export `_rewindbox_libretro_jit_install`, `0` nouveau symbole indéfini, `0` avertissement dans `rhi/rhi_lib_vulkan.c` ;
- comparé membre à membre avec `16272596591` (lot 16), seuls `mednafen_psx_hw_libretro`, `azahar_libretro` (`91806aed…`, `17 630 520` o, Azahar direct lots 14–15), `identity.json` et `LIBRETRO_CORES.txt` diffèrent (`mednafen_psx_libretro` `6d18fbc9…` lot 12, `desmume_libretro` `d466d7e5…` et les 241 autres fichiers, soit 243/247 fichiers, sont identiques octet pour octet) ;
- validation programmatique `libretro_source_collections.verify(spec, macho)` réussie.

Aucune IPA. Gain du lot 17 non mesuré sur iPhone ; tous les axes Beetle PSX HW/SW examinés.

## Optimisation approfondie 5 axes — lots 18 à 21 (9 décembre 2026)

Pilotée par la référence physique `B0` IPA 904 (`16274878825`, Live Debug `c7233ff9` segment 9 arrêté, Crash Bandicoot PAL ×16 `8192×4096` `A1R5G5B5_UNORM_PACK16`, Lightrec JIT actif, 21 fenêtres `[rb-perf]`, `direct=600/600`, `slot_wait_ms 0,002–0,003 ms`, scènes légères à `50 Hz` / `T_gpu ≈ 21–24,5 ms`, scènes 3D lourdes à `42–48,8 Hz` / `T_gpu ≈ 42–43,5 ms`, pire fenêtre W12 `39,84 Hz` / `fence_wait_ms 34,985 ms`, partage visuel arrêté donc défauts visuels non observables) :

- **Lot 18 — Axe 1 (Rendu Vulkan ×16, passes, HSR/Early-Z & lissage)** : patch `53db054c…`, commit `4f8eea434`, [run 48323708912](https://github.com/TarbleFR/RewindBox/actions/runs/48323708912) (`14m39s`), collection **`16295952472`** (`mednafen_psx_hw_libretro` `6f04dc9b…`, `14 402 000` o, 244/247 membres identiques à `16274878825`). Supprime les coupures de passe mi-trame sur `STATUS_FRAGMENT_SFB_READ` périmé, étend `partial_slot` multi-slots (`PARTIAL_BORDERS_MAX=8`) avec skip des bordures noires via `MTLLoadActionClear`, étend `renderer_vram_meta_clear_rect` aux remplissages non nuls + rebalayage 8×8 exact, ajoute l'appariement de quadrilatères convexes + continuation `clear_black_w/h`, l'affinage alpha exact par triangle UV dilaté ±1 (cache 512 entrées) + fenêtre texture non-bouclante pour récupérer `ALPHA_TEST=0` HSR/Early-Z, et les barrières mip par niveau avec `MTLLoadActionDontCare`.
- **Lot 19 — Axes 2 & 3 (Synchronisations GPU, fences, UMA & transferts)** : patch `119ffd4f…`, commit `867cfec3e`, [run 48328197635](https://github.com/TarbleFR/RewindBox/actions/runs/48328197635) (`14m46s`), collection **`16298212091`** (`mednafen_psx_hw_libretro` `47202df3…`, `14 418 384` o, 244/247 membres identiques à `16295952472`). Remplace la barrière de queue `FRAGMENT_SHADER->COMPUTE` par une dépendance d'exécution paresseuse (`pending_fragment_read_for_compute`) avant chaque `commandbuffer_dispatch`, suit `RedirectSlot::read_stages` pour des barrières pré-passe WAR exactes (omises sur `redirect_continue`/slots non lus), élimine les allocations tas de `vkQueueSubmit` (tableaux pile), resserre les barrières `ALL_COMMANDS` restantes, ajoute un fast-path CPU `vram_shadow` 0-stall + `readback_buf` réutilisable (libéré après 300 trames inactives) sur `renderer_copy_vram_to_cpu_synchronous`, monte le pool VBO `512 Kio → 2 Mio`, ajoute le palier `RedirectSlot` 224 lignes avec réutilisation non-rétrécissante des slots 256, et ajoute le fast-path matériel `vkCmdCopyImage` sur blits `Domain_Unscaled` disjoints non masqués sans bouclage.
- **Lot 20 — Axe 4 (Shaders SPIR-V, pipelines MoltenVK & fidélité)** : patch `eb0abb51…`, commit `3acc82fd5`, [run 48332151631](https://github.com/TarbleFR/RewindBox/actions/runs/48332151631) (`14m59s`), collection **`16299809992`** (`mednafen_psx_hw_libretro` `e9eb2545…`, `14 418 384` o, conserve `azahar_libretro` `08e2998e…` lot 16 à l'identique, 244/247 membres identiques à `16299957685`). Porte la borne des spec constants `16 → 20` (`rhi_spirv_reflect.h` + `rhi_lib_vulkan.c`), patche 6 shaders SPIR-V `unscaled` (`textured`/`ceiling`/`feedback`) avec `SpecId 16 VRAM_PURE_16BIT` (contourne le décodage LSB 24-bit dans `abgr1555()`, 0 ULP prouvé, gardé par `vram_shadow_valid`) et `SpecId 17 TEX_WINDOW_NOOP` (contourne `vWindow` après `SClamp` quand `mask=0xff/or=0/UV<=255`), fusionne le dither scanout `DITHER_SHIFT >= 0` en `GLSL.std.450 Fma` dans 3 shaders (0 diff prouvé), lie un `dither_dummy_ubo` statique de 16 o (0 alloc UBO/trame + cookie descriptor set stable), supprime les faux splits `offset_uv` plat / `filtering` Nearest, et porte le plafond de batching feedback disjoint `32 → 64`.
- **Lot 21 — Axe 5 (CPU invité Lightrec JIT, interpréteur & minutage GPU)** : patch `0e27c524…`, commit `b19514a48`, [run 48338963887](https://github.com/TarbleFR/RewindBox/actions/runs/48338963887) (`15m28s`), collection **`16304305955`** (`mednafen_psx_hw_libretro` `306b5ce0…` `14 418 520` o, `mednafen_psx_libretro` `3f27a488…` `9 806 680` o, `+0/−0` symbole indéfini sur les deux cœurs, `0` avertissement hors `-Winitializer-overrides` dans les fichiers modifiés, `azahar_libretro` `08e2998e…` lot 16 + `desmume_libretro` `d466d7e5…` + 241 fichiers identiques soit 243/247 vs `16299809992`, `libretro_source_collections.verify()` PASS). Ajoute `lightrec_reg_is_dirty` / `lightrec_storeback_reg_if_dirty` (`regcache.{h,c}`), déplace les storebacks `rs`/`rt` uniquement en branche froide, met `offset_ram` en cache via `lightrec_alloc_reg_temp_with_value` avant les branches, supprime le `movr` redondant et réduit le test RAM KUSEG/KSEG0 à 1 branche non signée dans `rec_load/store_ram_inline` (`emitter.c`) ; accélère `DrawTriangle_TimingOnly` (`gpu_polygon.c`) en O(1) constant-UV + sauts monotones `K ∈ {16, 8, 4}` (10 000 scanlines 100 % bit-exactes) ; et réduit l'empreinte I-cache de `REDISPATCH` dans `cpu.c` (`ReadInstruction_Slow` `NO_INLINE`, label `AdELTrap` partagé, garde rapide `!ra_mask`).

Aucune IPA générée ; gains physiques des lots 18 à 21 **non mesurés sur iPhone** (référence physique la plus récente : IPA 904 lot 17). Les 5 axes Deep Optimization sont clos.

## Optimisation approfondie 5 axes — lots 22 à 25 (9 décembre 2026)

Pilotée par la référence physique `B0` IPA 905 (`16304305955`, lots 1–21, Live Debug `c7233ff9` segment 10 arrêté, session `F0627D15`, Crash Bandicoot PAL ×16 `8192×4096` `A1R5G5B5_UNORM_PACK16`, Lightrec JIT actif, `thermal=0`, 11 fenêtres `[rb-perf]`, `direct=600/600` sur les 9 fenêtres de jeu, `slot_wait_ms 0,003–0,004 ms`, `handoff_ms 0,223–0,341 ms`, 5/6 fenêtres de jeu continues à `49,51–49,82 Hz` avec `fence_wait_ms 4,375–11,128 ms`, chute résiduelle W4 `47,77 Hz` / `fence_wait_ms 22,064 ms`, pics `max_ms 31,2–43,4 ms`, footprint culminant à `1 839 Mio` après transition BIOS `10240×7552 → 8192×4096`, partage visuel arrêté donc défauts visuels non observables) ; tous les lots préservent `azahar_libretro` lot 17 (`da4df41a…`) et `desmume_libretro` (`d466d7e5…`) octet pour octet :

- **Lot 22 — Axe 1 (Rendu Vulkan ×16, passes, HSR/Early-Z & lissage)** : patch `cd2a77c3…`, commit `4b574ef7f`, [run 48368319078](https://github.com/TarbleFR/RewindBox/actions/runs/48368319078), collection **`16316652903`** (`mednafen_psx_hw_libretro` `2b1f4ec4…` `14 418 528` o, `0` avertissement dans `rhi_lib_vulkan.c`, 244/247 membres identiques à `16314039637`). Transmet `sampled_vram` exact dans `fbatlas_write_fragment`/`fbatlas_read_texture`, factorise `renderer_scan_uv_triangle` pour étendre l'affinage HSR/STP dilaté ±1 aux quads (cache canonique 1024 entrées, aire ≤ 16384) + élagage des dessins opaques prouvés `0x0000`, réduit 4 → 1 les variantes `BlendMode` SDR dans `renderer_semi_transparent_set_state`, et porte `OPAQUE_TRI_PENDING_MAX` de `16` à `32`.
- **Lot 23 — Axes 2, 3 & 4.1 (Sync MoltenVK, mémoire unifiée UMA & shader nearest SPIR-V 5 Kio)** : patch `df499873…`, commit `4162c1cf9`, [run 48372061831](https://github.com/TarbleFR/RewindBox/actions/runs/48372061831) (`14m0s`), collection **`16317459598`** (`mednafen_psx_hw_libretro` `fdae718a…` `14 434 904` o, `0` avertissement dans `rhi_lib_vulkan.c`, 244/247 membres identiques à `16316652903`). Élide `commandbuffer_pixel_barrier` (scission `MTLRenderCommandEncoder` MoltenVK 1.2.8) sur lots feedback strictement disjoints écran depuis `last_barrier_prim` (en conservant la barrière TBDR `had_prior_writes`), élague les primitives semi-transparentes pré-clear (`z >= pass_clear_z`) et retire `render_pass_is_feedback` si aucune primitive feedback ne survit, supprime les barrières `FRAG→COMPUTE`/`slot->target` dupliquées, évince `scaled_framebuffer` (`256–512 Mio`) et `RedirectSlot` actifs périmés (`128–314 Mio`, hors `display_fb_rect`) après 300 trames via lots de 256 blocs résolus vers `framebuffer` 1× (`2 Mio`), rogne la matérialisation par chevauchement partiel à ≤ 4 bandes (ou drop zéro copie), et ajoute `textured_unscaled_nearest_frag_spv` (1 250 mots / 5 Kio / 293 instructions / 1 fonction / 0 appel vs 24 743 mots / 5 951 instructions / 43 fonctions / 337 appels dans `textured.unscaled.frag.inc`, vérifié 28 800/28 800 pixels bit-exact sur les 96 combinaisons `SpecId`, en omettant `renderer_hd_texture_uniforms`).
- **Lot 24 — Axes 4.2 & 5 (PSO 16bpp, Lightrec GTE/COP2, interpréteur & PGXP + barrière reclaim)** : patch `324ddd58…`, commit `e1734f323`, [run 48374486032](https://github.com/TarbleFR/RewindBox/actions/runs/48374486032) (`14m24s`), collection **`16323605531`** (`mednafen_psx_hw_libretro` `32826d46…` `14 434 904` o, `mednafen_psx_libretro` `e080da3d…` `9 806 680` o, `+0/−0` symbole indéfini, `0` avertissement hors `-Winitializer-overrides` sur les deux cœurs, 243/247 membres identiques à `16317459598`). Canonise `SpecConstIndex_PaletteCache` sur 16bpp, ajoute la barrière `COLOR_ATTACHMENT|TRANSFER → COMPUTE` avant les résolutions de récupération sur `slot->target`, étend `lightrec_set_pgxp_fast_tables` (`pgxp_gte_data/ctrl_flags`) avec chemins rapides AArch64 en ligne sans spill pour `MFC2`/`CFC2`/`MTC2`/`CTC2`/`LWC2`/`SWC2` (`emitter.c`), ajoute les gardes zéro-flag GTE + suppression du double `GTE_ReadDR` dans `SWC2` de l'interpréteur (`cpu.c`), et ajoute un retour rapide bit-exact dans `ValidateAndCopyMem16` (`pgxp_mem.c`).
- **Lot 25 — Contre-analyse transversale (verrou de clôture)** : patch `6725efd6…`, commit `b9c5538d1`, [run 48378300392](https://github.com/TarbleFR/RewindBox/actions/runs/48378300392) (`15m26s`), collection finale vérifiée et épinglée **`16322989321`** (`56 889 152` o, SHA-256 `e6db36e4…`, `mednafen_psx_hw_libretro` `4a32dbbb…` `14 434 904` o, `mednafen_psx_libretro` `bd69b46b…` `9 806 680` o, Mach-O `arm64`, `platform=2`, `fileType=6`, iOS `14.0.0`, `jitInterface=1`, arène `16 Mio`, `_rewindbox_libretro_jit_install` exporté, `+0/−0` symbole indéfini, `0` avertissement hors `-Winitializer-overrides`, `azahar_libretro` `da4df41a…` lot 17 + `desmume_libretro` `d466d7e5…` + 241 fichiers identiques soit 243/247 vs `16323605531`, `libretro_source_collections.verify()` PASS). Ajoute `need_initial_barrier = true` après `renderer_emit_sub_floor` (HDR non multipasse) dans `renderer_render_semi_transparent_primitives` et place `rec_lwc2_ram_inline_ok` avant `!mirrors_mapped` dans `rec_load` (`LIGHTREC_IO_DIRECT`) pour couvrir aussi `LWC2` hors PGXP sous iOS.

Aucune IPA générée ; gains physiques des lots 22 à 25 mesurés ensuite sur IPA 906 (Live Debug `c7233ff9` segment 11). Les 5 axes Deep Optimization de ce cycle sont clos.

## Optimisation approfondie — lot 26+ (9 décembre 2026)

Pilotée par la référence physique `B0` IPA 906 (`16322989321`, lots 1–25, Live Debug `c7233ff9` segment 11 arrêté, Crash Bandicoot PAL ×16 `8192×4096` `A1R5G5B5_UNORM_PACK16`, Lightrec JIT actif, `thermal=0`, 10 fenêtres `[rb-perf]`, `48,4–52,0 Hz`, écran-titre W2 `fence_wait_ms 0,117 ms` / `526 Mio`, gameplay 3D W4–W10 `fence_wait_ms 5,5–9,2 ms` / `max_ms 27,5–35,2 ms` / `1 006 Mio` (`+480 Mio` de `scaled_framebuffer` + profondeur `D32_SFLOAT`), pic W3 `copied=9` / `max_ms 36,226 ms` après transition `10240×7552 → 8192×4096` ayant immobilisé `scanout_ring[0]` `83,5 Mio` pendant 47 s ; 2 clips vidéo Fastlink audités sans défaut graphique) :

- **Lot 26 — Axe 1 (Handoff, élimination des fuites `scaled_framebuffer` 480 Mio et du pic `copied=9`)** : patch `be6de7f1…` (`72` fichiers, ajout `rhi/shaders_vulkan/resolve.comp` + `prebuilt/resolve.unscaled.comp.inc`), commit `7e3f73488`, [run 48410917525](https://github.com/TarbleFR/RewindBox/actions/runs/48410917525) (`14m21s`), collection vérifiée et épinglée **`16339676587`** (`56 899 411` o, SHA-256 `92d3c316…`, `mednafen_psx_hw_libretro` `71b4433f…` `14 451 296` o, Mach-O `arm64`, `platform=2`, `fileType=6`, iOS `14.0.0`, `jitInterface=1`, arène `16 Mio`, `_rewindbox_libretro_jit_install` exporté, `+0/−0` symbole indéfini, 1 avertissement bénin `const ImageView *` sur `dst_view` corrigé dans le lot 27, 244/247 membres identiques octet pour octet à `16322989321` dont `azahar_libretro` `da4df41a…` lot 17, `mednafen_psx_libretro` `bd69b46b…` lot 25 et `desmume_libretro` `d466d7e5…`, `libretro_source_collections.verify()` PASS). **L1** : retire `-eps` (`1e-4`) dans `renderer_rasterize_opaque_convex_poly` qui écartait les 1 452 pixels de bordure entière des triangles appariés (`109 140 → 110 592` px) et cassait `full_opaque_cover`. **L2** : étend `resolve.comp` / `resolve.unscaled.comp.inc` (`!MSAA`, `FILTER_MODE == 0`) à `offsets[z].zw` (`src_xy`) pour résoudre `unscaled_resolves` et la récupération idle directement depuis tout `RedirectSlot` décalé sans matérialiser (`slot->read_stages |= 4u` + barrière pré-passe `COMPUTE_SHADER_BIT`). **L3** : extrait `renderer_resolve_blocks_to_image_frag` (`load_mode` 0/1/2) et résout `scaled_resolves` directement dans `RedirectSlot` actif (`renderer_flush_resolves` et `redirect_continue` via `renderer_rect_diff_opaque_covered`). **L4** : rogne en place zéro-copie les chevauchements CPU→VRAM non masqués alignés 8 px sur bord complet d'un `RedirectSlot` et passe `skip_rect` à `renderer_materialize_redirect_slot_ex`. **L5** : amorce un `RedirectSlot` décalé depuis `1× framebuffer` (`scaled_resolves`) / zéro sur les passes partielles sans chevauchement de slot et évite d'allouer `scaled_framebuffer` pour les bordures `partial_slot` hors `STATUS_SFB_ONLY` ou purement noires. **L6** : resserre `info.fb_extent` à `(ox+pw, oy+ph)` sur les passes de repli décalées `!use_redirect`. **L7** : réutilisation sous-rectangle bornée (`≤ 2×` aire) dans `renderer_new_scanout` (`!analog`), alignement immédiat du slot `scanout_ring` inactif dans `renderer_scanout_may_repeat` après grande transition non noire (évite 47 s de rétention `83,5 Mio` et la rafale `copied=9` mi-jeu), et clamp `rp.render_area/fb_extent` dans `scanout_quad_fallback`.
- **Lot 27 — Réanalyse Axe 1 & Axe 4 Lightrec (L8–L10 + 0 avertissement)** : patch `9f71a013…` (`72` fichiers), commit `4fd2608a1` sur `Claude`. **L8** (`renderer_scanout_to_texture`) : scanout 1× direct via `unscaled*_quad_blitter` sur les écrans 16-bit CPU/BIOS/FMV/splash sans `RedirectSlot` ni `STATUS_SFB_ONLY` (élimine les allocations `scaled_framebuffer` `240–480 Mio` et la passe `resolve_to_scaled_frag` sur les pics boot/splash/transitions `1 209 / 1 121 / 1 230 Mio`). **L9** (`renderer_blit_vram`) : copie matérielle `GP0(80h)` `Domain_Scaled` `RedirectSlot → RedirectSlot` inactif + drop zéro-copie des slots entièrement recouverts. **L10** (`deps/lightrec/emitter.c`) : déplace le storeback `rs`/`rd` sur la branche froide (`lightrec_storeback_reg_if_dirty`) et réutilise le registre `offset_ram` en cache (`lightrec_alloc_reg_temp_with_value`) dans `rec_load_direct_guarded_io` et `rec_pgxp_addu_identity` (supprime 1 store GPR + 1 load L1D sur chaque lecture `IO_DIRECT` RAM et 1 store GPR sur 95 %+ des mouvements PGXP `ADDU`, cœurs HW et SW). Corrige également l'avertissement `-Wincompatible-pointer-types-discards-qualifiers` sur `dst_view` dans `renderer_resolve_blocks_to_image_frag`. **Compilation CI vérifiée et épinglée** : après l'échec initial des runs `48411923781` et `48413917553` sur `azahar` (`2c055c504`, `SmallPodList::operator=`), le correctif Azahar `70b9a709a` a compilé conjointement Azahar lot 18 et Beetle PSX HW/SW lot 27 dans le [run 48417771004](https://github.com/TarbleFR/RewindBox/actions/runs/48417771004) (`success`), épinglé en **`16340694145`** (`f2321c5e8`, `56 900 433` o, SHA-256 `18d4cf5d…`) — vérifié indépendamment : `mednafen_psx_hw_libretro` `cf687413…` (`14 451 296` o), `mednafen_psx_libretro` `4c94c3b7…` (`9 806 680` o), Mach-O `arm64`, iOS `14.0.0`, `jitInterface=1`, arène `16 Mio`, `_rewindbox_libretro_jit_install` exporté, `+0/−0` symbole indéfini, `0` avertissement dans les fichiers modifiés (`rhi_lib_vulkan.c`, `emitter.c`, `resolve.comp`), `desmume_libretro` `d466d7e5…` et 241 autres fichiers identiques octet pour octet à `16339676587` (`242/247`), `libretro_source_collections.verify()` PASS. Intégré dans l'IPA privée 907 (`9ade52dd…`). Notes hors périmètre cœur : `LIBRETRO_VK_DIRECT_STREAK = 8` (`LibretroVulkanRenderer.m`), option `cd_access_method = sync` (`Slow CD image read` dans `session.log:218`) et `host-memory(after_unload)` mesuré avant `dismiss` de la vue jeu.
- **Lot 28 — Contre-analyse post-907 (Axes 1, 2 & 5 : interaction L7/`can_borrow_ring`, passes flat/feedback sans texture ni push HD, Lightrec Scratchpad & `$sp`/`$gp`)** : patch `10db3e95…` (`72` fichiers), commit `0507d37fb` sur `Claude`. **L11** (`rhi_lib_vulkan.c`, `can_borrow_ring`) : aligne l'emprunt direct de `scanout_ring` sur `renderer_scanout_dims_reusable(actual_w, actual_h, rimg_w, rimg_h)` (multiples exacts de `scaling`, `borrow_w/h = actual_w/h`), corrigeant la régression d'interaction avec L7 qui cassait l'emprunt direct après rétrécissement de résolution (évite une allocation `RedirectSlot` ~112–128 Mio + `vkCmdCopyImage` 224–256 Mio/trame). **L12** (`rhi_lib_vulkan.c`, `renderer_dispatch_set_scaled_read_texture`, `renderer_dispatch`, `renderer_semi_transparent_set_state`) : omet le binding `(0, 0)` et `renderer_hd_texture_uniforms` (binding 4 + 32 o push constants + refcount `hd_img`) sur les primitives `flat` et `feedback` dont les SPIR-V n'utilisent ni binding 4 ni push constants (`flat.frag.inc` : 0 binding, `feedback.*.frag.inc` : 0 binding 4 / 0 push). **L13** (`deps/lightrec/emitter.c`, `deps/lightrec/lightrec.c`) : ajoute un chemin rapide Scratchpad (`0x1f800000..0x1f8003ff` / `0x9f800000..0x9f8003ff`) à coût nul sur le chemin RAM chaud dans `rec_store_ram_inline`, `rec_swc2_ram_inline`, `rec_load_ram_inline` et `rec_lwc2_ram_inline` (avec et sans PGXP, offset bitmap `RAM_SIZE >> 5` = `ScratchOffset / 8`), conserve les accès Scratchpad non étiquetés sous PGXP mémoire dans `lightrec_rw` (évite la rétrogradation permanente en `LIGHTREC_IO_HW` et recompilation), honore `op_flag_no_invalidate` (`$sp`/`$gp`) dans `rec_store_ram_inline` (économise 9 instructions AArch64 + 1 lecture `code_walk_map` par stockage pile/global hors PGXP), réutilise `r1 = (tmp >> 7) << 2` sur le chemin chaud 99 %+ PGXP de `rec_store_ram_inline`/`rec_swc2_ram_inline` (−2 instructions par écriture PGXP), route `OP_LHU` dans `rec_load_ram_guarded` vers `rec_load_ram_inline` et corrige la borne `ram_limit` (`OP_LW`/`OP_LH`/`OP_LHU` au lieu de `OP_SW`/`OP_SH`) dans `rec_load_ram_guarded`. **Compilation CI vérifiée et épinglée** : [run 48457859588](https://github.com/TarbleFR/RewindBox/actions/runs/48457859588) (`16m58s`, `success`), collection **`16359364349`** (`56 903 088` o, SHA-256 `54aefbe5…`), `mednafen_psx_hw_libretro` `487761d5…` (`14 451 296` o), `mednafen_psx_libretro` `6ff7fc65…` (`9 806 680` o), Mach-O `arm64`, `platform=2`, `fileType=6`, iOS `14.0.0`, `jitInterface=1`, arène `16 Mio`, `_rewindbox_libretro_jit_install` exporté, `+0/−0` symbole indéfini, `0` avertissement hors `-Winitializer-overrides` dans les fichiers modifiés (`rhi_lib_vulkan.c`, `emitter.c`, `lightrec.c`), `azahar_libretro` `806cc3ad…` (lot 18), `desmume_libretro` `d466d7e5…` et 241 autres fichiers identiques octet pour octet à `16340694145` (`243/247`), `libretro_source_collections.verify()` PASS. Aucune nouvelle IPA générée ; gains physiques des lots 26 à 28 **non mesurés sur iPhone** (segment 12 arrêté à 0 octet / 0 clip vidéo). Les 5 axes Deep Optimization de ce cycle sont clos.
- **Lot 29 — Optimisation approfondie post-IPA 909 (10 décembre 2026, Axes 1–5 : rendu direct `A1R5G5B5` avec dithering Bayer en shader, variants `nodiscard` `EarlyFragmentTests`, `fb_feedback` par primitive, dilatation UV exacte, libération `scaled_framebuffer` et timing GPU)** : piloté par la référence physique `B0` IPA 909 (`16359364349`, lot 28, Live Debug `c7233ff9` segment 13 arrêté, Crash Bandicoot PAL ×16 `8192×4096` `A1R5G5B5` `dither_mode="1x(native)"`, Lightrec JIT actif, `thermal=0`, `direct=600/600`, `copied=0`, `slot_wait_ms 0,003–0,004 ms`, RAM `1,51–1,62 Go` ; plage/escalier W2 `49,42 Hz` / `fence_wait_ms 6,993 ms`, pont dense W7–W29 `39,5–41,6 Hz` / `fence_wait_ms 30,4–32,9 ms` / `max_ms 38,5–43,5 ms` / `T_gpu ≈ 38,5–40,4 ms` ; `visual-analysis.json` `16/16` clips `17 611` images `0` alerte, clips MP4 1–5 et 15–16 audités sans défaut visuel, lacune glissante clips 6–14). Patch `848ec12f…` (`72` fichiers, delta limité à `rhi/rhi_lib_vulkan.c`, `mednafen/psx/gpu_polygon.c`, `mednafen/psx/gpu_sprite.c`), commit `59223725d` sur `Claude` :
  - **Rendu direct `A1R5G5B5_UNORM_PACK16` + dithering Bayer 4×4 en shader (`SpecConstIndex_ScanoutDitherShift = 18`)** : sonde `a1r5g5b5_renderable` au démarrage, autorise `can_borrow_ring`, `redirect_continue`, `RedirectSlot` non empruntés et `vkCmdCopyImage`/`zero_copy` directement en `A1R5G5B5` sous `dither_mode="1x(native)"`/`"internal"` (`!native_color`, `!HDR`, `!analog`, `!adaptive_smoothing`, `msaa==1`, nearest, `!has_scaled_reads`, `!pass_has_fb_feedback`) ; gère les `GP0(02h)` non noirs par dessin des 2 triangles de clear avec trame Bayer exacte, propage `copy_borders_clean` en sortie de `scanout_quad_fallback` (bordures PAL noires), évite le double dithering en repli quad, matérialise avant `resolve_to_scaled_frag` sur slot tramé et ajoute `commandbuffer_copy_or_blit_image` pour toute copie inter-format `A1R5G5B5 ↔ RGBA8`. Estime une chute de bande passante couleur DRAM de `335,5 → 67,1 Mio/trame` en `zero_copy` (`−80 %`) avec élimination de la 2e passe `33,55 Mpx` `scaled_dither_quad_blitter` et de ~268 Mio de `RedirectSlot` `RGBA8` (non mesuré sur iPhone).
  - **5 shaders SPIR-V 1.0 SDR dédiés + Hardware HSR / Early-Z** : `flat_sdr_frag_spv` (`478` mots, `EarlyFragmentTests`, `0 OpKill`), `textured_unscaled_nearest_nodiscard_frag_spv` (`1 339` mots, `EarlyFragmentTests`, `0 OpKill`), `textured_unscaled_nearest_frag_spv` (`1 475` mots), `feedback_flat_sdr_frag_spv` (`715` mots) et `feedback_unscaled_sdr_frag_spv` (`1 607` mots), tous validés contre `spirv.hpp`/`GLSL.std.450.h` et par exécution symbolique bit-exacte sur l'ensemble des modes (`dither ON/OFF`, `15bpp/4bpp/palcache`, `raw/mod`, `kill`, `ADD/AVG/SUB/ADDQ`, `mask_test`).
  - **HSR/UV/UMA/CPU** : `fb_feedback` par primitive (`PrimitiveInfo`/`SemiTransparentState`), dilatation UV exacte ±1 texel quand `offset_uv == true`, caches alpha portés à `4 096` entrées, déblocage de la libération `scaled_framebuffer` après `300` trames actives (`!scanout_repeat`) sans blocage `rect_intersects(disp)`, rastériseur `opaque_cover` sans division FP (bords horizontaux hissés) + rejet AABB et éviction circulaire O(1) dans `renderer_track_opaque_triangle`, et accélérations `DrawTriangle_TimingOnly` / `DrawSprite_TimingOnly` (`can_line_skip` hissé, voie rapide non texturée non entrelacée, pas `chunk_k = 2`, `miss_cost`/`last_c` hissés).
  - **Compilation CI vérifiée et livrée ensuite en IPA 910** : `mednafen_psx_hw` (`12bb419e…`, `14 484 064` o, iOS `14.0.0`, `0` avertissement dans `rhi_lib_vulkan.c`/`gpu_polygon.c`/`gpu_sprite.c`, `0` erreur) et `mednafen_psx` (`0cd5cd95…`, `9 806 680` o, iOS `14.0.0`, `0` avertissement, `0` erreur) compilés à l'identique sur les runs [48600058883](https://github.com/TarbleFR/RewindBox/actions/runs/48600058883), [48601563269](https://github.com/TarbleFR/RewindBox/actions/runs/48601563269) puis empaquetés après le correctif `mupen64plus_next` dans la collection **`16445285398`** ([run 48618889984](https://github.com/TarbleFR/RewindBox/actions/runs/48618889984)) et l'IPA privée 910 (`3a2eda2d9`). **Observation physique IPA 910 (`c7233ff9` segment 14 arrêté, Crash Bandicoot PAL ×16 `8192×4096` `A1R5G5B5` `dither_mode="1x(native)"`, Lightrec JIT actif, `thermal=0`, `direct=600/600`, `copied=0`, `slot_wait_ms 0,003–0,004 ms`, 5/5 clips MP4 audités sans défaut graphique)** : régression mesurée vs IPA 909 (lot 28) sur le pont dense (`39,69–41,28 Hz`, `fence_wait_ms 31,67–34,43 ms` `+1,3 ms`, RAM `2,63 Go` vs `1,56 Go` `+1,07 Go`). **Causes racines identifiées** : (1) `VK_FORMAT_FEATURE_BLIT_DST_BIT` dans la sonde `a1r5g5b5_renderable`, (2) matérialisation vers `scaled_framebuffer` (`512 Mio`) sur `slot->dithered` (`scaled_resolve` / `redirect_continue` incompatible), (3) `cur_disp.x==0 && cur_disp.y==0` bloquant `can_borrow_ring` sur PAL letterbox, et (4) annulation `clear_candidate = NULL` sur `GP0(02h)` non noir.
- **Lot 30 — Optimisation approfondie post-IPA 910 (10 décembre 2026, Axes 1–4 ; Axe 5 CPU/Lightrec audité sans fuite résiduelle)** : patch `1e0e31d2…` (`72` fichiers, delta limité à `rhi/rhi_lib_vulkan.c` et `rhi/shaders_vulkan/vram.h`), commit `bb04fcdc0` sur `Claude` :
  - **Déblocage `A1R5G5B5` + `can_borrow_ring` PAL/letterbox + élimination des pièges `scaled_framebuffer` (`+1,07 Go`)** : retire `VK_FORMAT_FEATURE_BLIT_DST_BIT` de la sonde `a1r5g5b5_renderable` (aligné sur `LibretroSession.m:1259`), passe `RedirectSlot::origin_x/y` en `int` signé sur l'ensemble du renderer pour autoriser `can_borrow_ring` zéro-copie sur `cur_disp.x >= 0 && cur_disp.y >= 0`, ajoute `SpecId 18` à `resolve_to_scaled_frag_spv` pour résoudre 1× → `A1R5G5B5` sans matérialiser, remplace les rejets `redirect_continue` / `blit_vram` sur slot tramé par `renderer_upgrade_dithered_slot_to_scaled_fmt` en place (`BLIT_SRC A1R5G5B5 → BLIT_DST RGBA8`, garde-fou 3 échecs / 180 trames), et propage le format `A1R5G5B5` sur les blits `GP0(80h)` frais.
  - **Clear matériel non noir + `fbatlas_pipeline_barrier` + `mask_test` sans effet** : restaure `MTLLoadActionClear` RGB555 exact sur `GP0(02h)` non noir (`ra_ox==0 && ra_oy==0`) et introduit `border_preserve_black` + `pass_clear_z_strict` (clear noir des bordures haut/gauche + élagage pré-clear `z > clear_z` ne conservant que les 2 triangles cisaillés à `z == clear_z` sur PAL letterbox) ; élimine `mask_test` / feedback / `pixel_barrier` lorsque `GP0(02h)` a effacé `draw_rect` et qu'aucun dessin de la passe n'a pu écrire le bit de masque (`pass_mask_cleared_valid` / `pass_has_mask_bit_write`) ; évite la scission de passe ouverte dans `fbatlas_pipeline_barrier` sur hasards `STATUS_FRAGMENT_SFB_*` non-compute de passes antérieures (tout en préservant `STATUS_FRAGMENT_SFB_WRITE` sur `pending_fragment_write`).
  - **12 shaders SPIR-V 1.0 SDR allégés + fidélité (`8/255` & `feedback mix`) + `vram.h`** : corrige le facteur `1/31 → 8/255` des textures brutes (`common.h:16`) du lot 29 et la sémantique `mix(shaded, mode_res, blend_amt)` + `truncate_color8` de `feedback_unscaled_sdr_frag_spv` ; ajoute 6 pipelines paresseux `textured_unscaled_{bilinear,3point,sabr}{,_nodiscard}` (`EarlyFragmentTests`, `0 OpKill`, réutilisation horizontale 4/8bpp, SABR 5 taps au lieu de 22 soit `−77 %` fetches, `SpecId 18`), tous vérifiés par exécution binaire instruction par instruction (`7 920/7 920` PASS + SSA/CFG/types stricts) ; débloque la promotion HSR `!has_stp1` (`!alpha_test`) et l'élagage `VRAM_TEX_HAS_ZERO` sur filtres bornés ; optimise `is_transparent`, `sample_vram_sabr` (5 taps) et retire la lecture morte `sample_vram_atlas` de `sample_vram_jinc2` dans `vram.h`.
  - **Compilation CI vérifiée et collection épinglée** : [run 48651089513](https://github.com/TarbleFR/RewindBox/actions/runs/48651089513) (`22m48s`, `success`), collection **`16459159825`** (`56 618 993` o, SHA-256 `67d211d9…`), `mednafen_psx_hw_libretro` `65b6e630…` (`14 549 608` o, Mach-O `arm64`, `platform=2`, `fileType=6`, iOS `14.0.0`, `jitInterface=1`, arène `16 Mio`, `26/26` exports dont `_rewindbox_libretro_jit_install`, `0` import interdit, `+0/−0` symbole indéfini, `0` avertissement dans `rhi_lib_vulkan.c`/`vram.h`), `248/251` membres identiques octet pour octet à **`16445285398`** (`azahar` `806cc3ad…`, `desmume` `d466d7e5…`, `mednafen_psx` `0cd5cd95…`, `mupen64plus_next` `bef2a5d0…`, `ppsspp` `66995927…` intacts). Aucune IPA générée ; gains physiques du lot 30 **non mesurés sur iPhone**. Les 5 axes Deep Optimization de ce cycle sont clos.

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

## Troisième lot ×16 (3 décembre 2026)

Correctif d794b2b6, commit db91ffb5, [compilation 47097861749](https://github.com/TarbleFR/RewindBox/actions/runs/47097861749). La collection courante conserve les cœurs Beetle ; le patch en vigueur est la référence de code. Les mesures de l'ancien dispositif sont retirées. La fidélité et les performances physiques restent à vérifier.

## Non vérifié

- Décembre 2026 (lots 1 à 3 : ×16 Vulkan, Lightrec, mode sans JIT, shaders SPIR-V) : FPS natifs, temps GPU/CPU,
  `phys_footprint` réel, LCC, compilation PSO Metal/MoltenVK, chauffe et énergie sur iPhone 16 Pro Max (A18 Pro) **non
  mesurés** (toutes les mesures proviennent de proxies hôte Linux x86-64 : lavapipe, modèle `workmodel.py`, Callgrind) ;
  aucun jeu commercial testé sur appareil.
- Rien n'a tourné sur iPhone : arène réelle, `sys_icache_invalidate`, `isb`, vues Mach VM (adresses accordées par
  iOS, contrôle d'alias), performances, jeux commerciaux, rendu HW avec le dynarec.
- `libretro-common/memmap.c` importe toujours `mprotect` (RW/NONE pour `data_transfer`, inchangé) ; sa fonction RWX
  `memprotect` n'a aucun appelant.
