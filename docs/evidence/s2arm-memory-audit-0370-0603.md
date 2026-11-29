# S2Arm — audit 0370–0603 et politique mémoire unifiée (29 novembre 2026)

**Statut :** correctifs source 0604–0618. La série complète s'applique et les tests hôtes passent. Le moteur iPhoneOS compile sur macOS 15 et 26 ([run 46287773748](https://github.com/TarbleFR/RewindBox/actions/runs/46287773748)). Il est épinglé et livré dans l'IPA privée 855 ([run 46302870125](https://github.com/TarbleFR/RewindBox/actions/runs/46302870125)). **Aucune mesure sur iPhone**. Les chiffres d'appareil cités viennent des journaux 852/853 déjà analysés dans le [registre](../../build-utils/s2arm/engine/README.md#0593-0603---contre-expertise-853-gpu-natif-memoire-unifiee-et-audio-29-novembre). Aucun gain n'est revendiqué.

Ce document réunit en une seule preuve l'inventaire, les défauts, la cartographie mémoire, la politique après correctifs et le plan de validation. Il ne crée ni chantier ni reprise automatique.

## 1. Base, méthode et couverture

- **Base auditée.** Amont `6b6a5715` plus les 595 patches 0001–0603, appliqués comme la CI (`git apply --whitespace=nowarn`, ordre lexical). C'est le moteur de l'IPA 854 : pin `ff24461d`, [run 46274321049](https://github.com/TarbleFR/RewindBox/actions/runs/46274321049). Avec 0604–0618, les 610 patches s'appliquent sans erreur et l'arbre produit est identique à l'arbre de travail (objet `2908fe4c`).
- **Périmètre.** 230 patches de 0370 à 0603. Les numéros 0486–0489 n'existent pas dans la série : c'est un saut de numérotation, aucun fichier ne manque.
- **Lecture.** J'ai lu intégralement 86 patches : 0472–0485, 0490–0501 et 0544–0603. Les 144 autres (0370–0471 et 0502–0543) ont été lus intégralement par huit lectures déléguées en lecture seule, chacune rendant une ligne par patch. J'ai revérifié moi-même dans l'arbre final (fonction et ligne) chaque défaut qu'elles ont signalé avant de le retenir. Leurs suspicions non démontrées sont listées à part (§4). J'ai relu dans l'arbre final les fonctions que touchent les correctifs.
- **Contrôle de couverture.** Un script compare les 230 numéros du registre aux lignes de l'inventaire : 230/230, aucun doublon, aucun numéro hors série, huit colonnes par ligne.
- **Statuts.** 199 *conserver*, 17 *consolider* (limite documentée ou opt-in à surveiller), 10 *corriger* (corrigés par 0608–0618) et 4 *remplacé* (code repris par un patch ultérieur). Aucune ligne n'a nécessité le statut *inapplicable*. Les correctifs de politique 0604–0607 portent sur l'état antérieur du gouverneur et des uploads : 0082, 0186, 0188, 0246, 0303 et 0336, en interaction avec 0559 et 0563.

## 2. Inventaire par familles

Colonnes : patch, fichier et fonction, rôle, effet mémoire, interrupteur ou défaut, liens avec d'autres lots, statut, preuve. « registre » renvoie à la [ligne du registre](../../build-utils/s2arm/engine/README.md) ; les autres preuves sont dans `docs/evidence`.

### 2.1 0370–0396 — Diagnostics GPU, sondes, archives, réveils et traducteur (27 patches, lecture déléguée)

| Patch | Fichier / fonction | Rôle | Effet mémoire | Interrupteur / défaut | Liens | Statut | Preuve |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 0370 | rb_gpu_probe_sample, rb_probe_policy.h | sonde GPU fixe séparée du rapport | PSO/file/tampon 64 Kio créés une fois ; 1 CB en vol | S2A_RB_PROBE_EVERY, S2A_RB_GPU_PROBE=0 | 0525/0527/0538 | conserver | registre (342 assertions) |
| 0371 | rb_dispatch_order.h, blit_open | barrière épargnée entre dispatchs invités | aucun | S2A_RB_DISPATCH_ORDER (défaut NVN2 depuis 0417) | 0417 (site corrigé) | remplacé | registre 0417, structurels-844 |
| 0372 | rb_pso_lifetime.inc rb_pso_boost | QoS user-interactive du constructeur attendu | jetons d'override appariés | S2A_RB_PSO_WAIT_BOOST | 0375, 0417, 0419/0422 | conserver | registre |
| 0373 | pso_archive.h par_write/par_serialize | NSError nil pour serializeToURL | aucun | S2A_RB_ARCHIVE_ERROR_NIL (défaut NVN2) | 0376, 0417 | conserver (journal trompeur documenté) | test Foundation 34 contrôles |
| 0374 | RB_WAKE_CALL | couverture des sites de réveil | 256 sites statiques | S2A_RB_WAKE_DIAG=1 | 0505 | conserver | 35 contrôles |
| 0375 | pso_pend_take, rb_compute_take | promotion du rendu en file et du calcul commencé | worker remis à NULL sous mutex | S2A_RB_PSO_WAIT_BOOST | 0419/0422 | conserver | registre |
| 0376 | pso_archive.h | propriété ARC de la sortie d'erreur | ARC correct | (0373) | — | conserver | CI + test Foundation |
| 0377 | rb_wake.h | retour syscall vs errno pthread | errno préservé | S2A_RB_WAKE_DIAG | — | conserver | test 342 |
| 0378 | rb_gpu_early_missing | comparaison early_z JSON/MSL | +4 o/entrée | S2A_RB_GPUDIAG=1 | 0381, 0386 | conserver | 347 assertions |
| 0379 | rb_rp_flush_at, tables 4 096 shaders/512 cibles | appelant de rp_flush, shaders non perdus | g_rb_gdiag 17,6 → 241,6 Kio BSS | S2A_RB_GPUDIAG=1 | 0393 ; **corrigé par 0615** | corriger | 359 assertions |
| 0380 | ledger rb_passdiag_* | attachements, actions, premier consommateur | 640 Kio BSS (si PASS_DIAG) | S2A_RB_PASS_DIAG=1 | 0381-0393 | conserver | fixture 0393 |
| 0381 | rb_guest_early.h, rb_first_read | demande early-Z NVN2, copies consommatrices | lecture invitée bornée 0x5c | GPUDIAG/PASS_DIAG | 0416 | conserver | registre |
| 0382 | rb_raster_clear.h | Store → DontCare sur clear complet | store économisé | S2A_RB_TILE_RASTER_CLEAR (défaut NVN2) | 0388, 0390, 0417, 0420 | conserver | fixture Metal 512 px |
| 0383 | test --raster-clear | pixels Store vs DontCare | aucun | test | 0391/0393 | conserver | test |
| 0384 | rb_rp_end_at | fins de passe réelles | aucun | GPUDIAG/PASS_DIAG | 0393 | conserver | registre |
| 0385 | rb_wait_latency.inc | échantillon 1/64 de latence de reprise | +24 o/thr_t | S2A_RB_WAKE_LATENCY=1 | 0387, 0403 | conserver | registre |
| 0386 | propriétaire du ledger | isoler le ledger, état early | aucun | PASS_DIAG/GPUDIAG | 0388 | remplacé | registre |
| 0387 | RB_WAIT_LATENCY_IMPLEMENTED | portabilité hors app | aucun | — | — | conserver | compilation |
| 0388 | g_rb_pd_mu, *_locked | ledger protégé, clears conditionnels refusés | mutex | PASS_DIAG ; RASTER_CLEAR | 0389 | conserver | registre |
| 0389 | rb_pd_root (NSMapTable faible→fort) | identités sans ABA | table libérée en session | S2A_RB_PASS_DIAG_EVERY | 0392 | conserver | test 0393 |
| 0390 | rb_tile_session_begin track | suivi d'exposition | 2 × 32 Kio bornés | RASTER_CLEAR | 0417 | remplacé | registre |
| 0391 | test espion | exercer sd_finish réel | aucun | test | — | conserver | test |
| 0392 | rb_pd_root | parents via une locale ARC | équivalent ARC (aucun UAF antérieur) | — | — | conserver | CI |
| 0393 | rb_gpudiag_reset aux bornes de session | pas de double émission | second memset 241,6 Kio par cycle | GPUDIAG | **corrigé par 0615** | corriger | test 0393 |
| 0394 | InstEmitAmpereMem/Memory, GlobalToStorage | LDG/STG 64/128 bits avec repli | 8/16 o bornés au pool, alignement 4 | S2A_RB_WIDE_MEM | — | conserver | test_wide_mem.py 46/46 |
| 0395 | Dsh.cs PackPhysicalVectors/WideLoads/WideStores | coalescence SSBO/threadgroup | packed_uintN | S2A_RB_WIDE_MEM | 0396, 0416/0482 | consolider (formes MSL à garder, C1) | 46/46 synthétique |
| 0396 | Simplification UMulHi, Dsh.cs | optimisations MSL du traducteur | dm_pool_mark non atomique | S2A_RB_SHADER_OPT | 0416/0482 | conserver | test_global_opt.py 39/39 |

### 2.2 0397–0404 — Lectures anticipées, attribution, profondeur compressée, préparation, allocateurs, rejeu (8 patches, lecture déléguée)

| Patch | Fichier / fonction | Rôle | Effet mémoire | Interrupteur / défaut | Liens | Statut | Preuve |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 0397 | nvn_mtl.m rb_pool_ahead_batch, pool_seen_scan/pool_left_scan ; rb_texture_ahead.inc ; nvn_deswizzle.c nvn_tile_is_zero ; vawin.c guest_file_attach_ | lecture anticipée tous titres, tuiles nulles, fichier invité différé | MADV_WILLNEED hors quota (pages de fichier, hors empreinte) ; carve fichier invité | BIND_LANE_ALL, POOL_SCAN_AHEAD, SPARSE_ZERO_TILES, GUEST_ROOM_FG | 0433, 0601 | consolider | registre ; t_guest_file_retry/auto (CI) |
| 0398 | hle_nvn.c acquire/present, rb_measure_source, rb_compile_origin | attribution des attentes inter-threads, origine des compilations | aucun | COMPILE_ORIGIN=0 ; [rb-sync] sans interrupteur | — | conserver (limite de mesure documentée : attente d'acquire d'un autre fil ajoutée à pq_wait, bloc TSV seulement) | registre |
| 0399 | nvn_mtl.m rb_ds_compress_on, ds_pfv_sticky, copy_t2t_ | D32S8 sans PixelFormatView, mise à niveau à la demande | réallocation + copie DS à la mise à niveau ; table collante 256 | DS_COMPRESS (Apple9 NVN2 depuis 0409) | 0409 (repli) | consolider | test_ds_compress_metal 64×64 (CI) |
| 0400 | nvn_mtl.m WarmTask known, warm_pick_row, rb_wait_known_prepare | préparer avant jeu les pipelines déjà liés | PSO avant jeu, admission bornée | PREPARE_KNOWN=1 | 0413, 0414, 0419 | conserver | 844 : MKW 1674/1674 en 3,31 s |
| 0401 | nvn_mtl.m rb_alloc_frame_on, nvn_be_sub_begin | réutiliser l'allocateur MTL4 dans l'image | heaps d'allocateurs conservés (8 max), hors gouverneur | ALLOC_FRAME=1 (NVN2), seuil 16→32 Mio | 0420 | consolider (seuil sur allocatedSize absolu : sémantique Metal à mesurer) | registre ; structurels-844 |
| 0402 | rb_vertex_entry.inc | compiler seulement l'entrée vertex choisie | moins de MSL | VERTEX_ENTRY=1 | 0411 | conserver | registre |
| 0403 | rb_yield_event.inc, thread.c | sommeil ≤ 1 ms réveillé par la progression | aucun | YIELD_EVENT | 0407, 0541, 0543, 0550 | conserver (réécrit) | registre |
| 0404 | hle_nvn.c RB_REPLAY_GUARD, rb_submit_replay, sh_pump ; rb_replay_worker.inc | rejeu NVN2 sur worker, file de 8 | quarantaine shadow ≤ 256 Mio non recyclée tant qu'un job attend (opt-in) | REPLAY_WORKER=1 (opt-in depuis 0418) | 0407, 0410, 0413, 0418, 0507 | consolider (opt-in) | 844 : admission_wait 135,7 s Zelda |

### 2.3 0405–0423 — Présentation, archives Metal 4, plans stencil, UBO, options NVN2 (19 patches, lecture déléguée)

| Patch | Fichier / fonction | Rôle | Effet mémoire | Interrupteur / défaut | Liens | Statut | Preuve |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 0405 | rb_present_complete, present_now, nvn_be_present_wait | file de présentation dédiée, tickets terminés à la fin GPU | anneau de complétion (8) ; residency sets/sources si file dédiée | S2A_RB_PRESENT_QUEUE=1 (off depuis 0418) ; anneau toujours actif | 0418, 0445 ; **corrigé par 0612** | corriger | registre ; 844 ; modèle g3 |
| 0406 | rb_library_function, rb_m4_*, par_render_ | capture du premier binaire Metal 4 | descripteur MTL4 associé à chaque fonction | S2A_RB_M4_ARCHIVE=1 (off) | 0408, 0412, 0414, 0418 | consolider | registre ; 844-device |
| 0407 | rb_yield_event.inc, wake() | sommeil des polls secondaires par défaut | aucun | S2A_RB_YIELD_EVENT | 0541, 0543, 0550 | conserver | registre |
| 0408 | rb_m4_file/write, par_note | archives .metal4archive séparées | captures bornées | (0418, off) | 0414, 0418 | consolider | registre |
| 0409 | rb_stencil_plane.inc | plan Stencil8 séparé, profondeur compressée | 4 plans / 8 Mio | S2A_RB_DS_COMPRESS (NVN2 Apple9) | 0447 ; **corrigé par 0613** | corriger | registre |
| 0410 | rb_replay_enqueue | pile du worker 8 Mio | 8 Mio VM | S2A_RB_REPLAY_WORKER=1 (off) | 0418, 0507 | conserver | registre |
| 0411 | Vin.cs, rb_vertex_unit/entry.inc | variantes sommets dans la bibliothèque de base | 2e bibliothèque supprimée | S2A_RB_VERTEX_ENTRY | — | conserver | registre |
| 0412 | par_write_batch_try | référence ARC locale du lot | ARC correct | — | — | conserver | CI 45659945710 |
| 0413 | rb_wait_known_prepare | course préchauffage/premier submit | aucun | S2A_RB_PREPARE_KNOWN | 0414, 0419 | conserver | registre |
| 0414 | loadprog.c, warm_parse_list | reconstruction visible au changement d'xfp | ≤ 16 captures | S2A_RB_PREPARE_PROFILE | 0418, 0419 | consolider | registre |
| 0415 | rb_ubo_versions.h | anneau UBO 64 soumissions/512 plages/512 pages | 2,80 Mio statiques, sans réallocation | S2A_RB_INPASS_UBO_RING | 0424, 0429, 0438 | conserver | evidence §0415 ; t_rb_ubo_versions |
| 0416 | Dsh.cs, Nvn2.cs | early_fragment_tests NVN2 | aucun | S2A_RB_NVN2_EARLY_Z | — | conserver | registre |
| 0417 | rb_dispatch_order_on, options | 5 options par défaut, barrière 0371 rétablie | aucun | défaut thermal scope | 0459, 0464 | conserver (cache hors NVN2 manquant, faible) | registre |
| 0418 | mtl_init, rb_m4_archive_on | trois chemins de 844 en opt-in | captures vivantes | trois variables =1 | 0507 | conserver | 844-device |
| 0419 | rb_fluid_pso_*, plafond 180 s | pipelines fluides, préparation | aucun | S2A_RB_FLUID_PSO | 0422, 0428, 0431, 0434 | remplacé | 845-wave |
| 0420 | res_commit_, seuil allocateur | moins de churn de résidence et de clears | retraits différés ≤ 4 images/< 32 Mio ; allocateur 32 Mio | S2A_RB_ALLOC_FRAME_MB | 0434 | conserver | registre |
| 0421 | nvn_fi_rule.h, rb_shadow_*, rs_retain_on | FI adaptatif, ombres, rétention d'échelle | ≤ 4 D32F basse résolution (opt-in) | FI_ALL off, SHADOW_SCALE off, RES_SCALE | 0432, 0594 ; **corrigé par 0614 (getenv)** | corriger | 845-wave |
| 0422 | alias_orphan_pass, parents en cache | fluid MKW, passe orphelins rapide | pointeurs parents non retenus | ORPHAN_ID_HELD, PREPARE_PROFILE | 0431/0434, 0531/0534 | consolider | registre |
| 0423 | nvn_dirty.c find_span, args, -O2 | chemins chauds MKW | moins d'incréments globaux | DIRTY_INDEX, VIEW_SCOPE, ARGS_UBO_ONLY | 0424, 0434, 0464 | conserver | run 45789373411 |

### 2.4 0424–0432 — Réutilisation, snapshots, vues virtuelles, pipelines en attente, FI (9 patches, lecture déléguée)

| Patch | Fichier / fonction | Rôle | Effet mémoire | Interrupteur / défaut | Liens | Statut | Preuve |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 0424 | rb_ubo_versions.h, rb_args_ubo.h, alias_take_over, fb_prepare_, tex_fit (g_fit_snap), tex_by_id (view_vseq), thread.c yield_bo | UBO triés/Bloom, masques d'arguments, txr, snapshot direct, vues virtuelles, backoff | txr ≤ 192 Mio (part 8/16) ; anneau de 8 vues fortes ; journal 64 Kio par pool virtuel ; anneau UBO ~2,9 Mio | S2A_RB_UNIFORM_RANGES, S2A_RB_ARGS_UBO_ONLY, S2A_RB_TEX_REUSE, S2A_RB_FB_DIRECT_SNAPSHOT, S2A_RB_VIEW_SCOPE ; aucun pour g_fit_snap | 0434, 0438, 0464, 0543, 0559 ; **corrigé par 0608 (g_fit_snap) et 0609 (vseq)** | corriger | registre, evidence/s2arm-845-wave.md, t_rb_ubo_versions.c, t_rb_args_ubo.c |
| 0425 | nvn_dirty.c bandes, lc_take, invalidation scopée, g_dsnap, mémo de continuation | clears bindless, bandes dirty, dsnap sélectif, mémo | bandes 1 Kio par grand pool ; g_dsnap + 2 vues | DM_NVN_LAZY_CLEAR, S2A_RB_VIEW_SCOPE/RANGE, S2A_RB_RT_CONT_MEMO | 0426 (compilation), 0434, 0436/0573, 0439, 0586 | consolider | registre, 845-wave.md |
| 0426 | encode_args_ (g_rb_args_prog), OP_BIND_PROGRAM | invalidation par étage au changement de programme | aucun | (ARGS_UBO_ONLY) | 0434, 0464 | conserver | 845-wave.md#0426 |
| 0427 | gpw_clear | effacements du registre GPU par bloc/mot | registre g_gpw (bloc vide libéré) | — | — | conserver | evidence/s2arm-0428 |
| 0428 | g_pp_used, pso_pend_*, ppq_* | occupation compacte des pipelines en attente | −1,5 Kio statique | — | 0430 | conserver | s2arm-0428 |
| 0429 | rb_ub_base_ex | mots uniformes déjà couverts sautés | aucun | (S2A_RB_UNIFORM_RANGES) | 0438 | conserver | s2arm-0428 |
| 0430 | pp_find_dense, g_pp_tags | index dense des clés en attente | +3 Kio statique | — | — | conserver | s2arm-0428 |
| 0431 | rb_fluid_pso_rule.h | règle fluide unifiée, inversion may_skip | aucun | S2A_RB_FLUID_PSO, S2A_RB_FLUID_PSO_MS | 0434 | conserver | s2arm-0431-0436 |
| 0432 | nvn_fi_rule.h, fi_job | priming borné, hystérésis DisplayLink, MV FP16 | threadgroup seulement | (FI) | 0441 (FP16 retiré), 0579, 0593/0594 | conserver (FP16 remplacé) | s2arm-0431-0436 |

### 2.5 0433–0440 — Candidats de lecture, tables de pools, snapshots de profondeur, désentrelacement (8 patches, lecture déléguée)

| Patch | Fichier / fonction | Rôle | Effet mémoire | Interrupteur / défaut | Liens | Statut | Preuve |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 0433 | rb_treg_cand.h ; pool_gpu, pool_seen_scan, rb_sub_ahead_prescan ; rb_texture_ahead.inc | bitset de candidats, prélecture par soumission, chemin rapide pool_gpu | bitset 128 Kio ; MADV_WILLNEED ≤ 128 tex/64 Mio par soumission hors quota | S2A_RB_SUB_AHEAD (prélecture seule) | 0434, 0601 ; **corrigé par 0617 (croissance) et 0616 (admission)** | corriger | registre §0433 ; evidence s2arm-0431-0436 ; bench_core M09 |
| 0434 | alias_take_over, tex_upgrade, rb_args_decide, encode_args_, rb_view_epoch.h | cibles persistantes jamais sautées, garde-fous de réutilisation, 4 096 seaux | seaux 32 Kio monotones | (VIEW_SCOPE, ARGS_UBO_ONLY) | 0464, 0567 | conserver | registre §0434 ; bench_core M04 |
| 0435 | rb_cache_warm_rule.h, rb_stage_disk.inc, rb_registration.inc | réchauffage disque en Fair, traduction en rafale, persistance PSO | snapshots xlate ≤ 16 Mio + voie normale 8-16 Mio ; aucune suppression de cache | aucun | — | consolider (admission au seul rb_mem_low) | registre §0435 ; bench_core M08 |
| 0436 | rb_dsnap_rule.h, g_dsnap, fb_prepare_ | cache LRU 2 snapshots profondeur, set-RT non destructif | 2 textures + 4 vues (durée de vie corrigée par 0573) | DM_NVN_DSNAP_STRICT | 0519, 0573 ; **corrigé par 0618 (tessellation)** | corriger | registre §0436 ; bench_core M05 |
| 0437 | nvn_deswizzle.c move, copy_gob_8x64_* | copie de GOB complets, deux ordres | aucun | — | 0440, 0450, 0481, 0485 | conserver | 0437-review (4 912 comparaisons) ; banc g5 0 écart |
| 0438 | rb_ubo_versions.h rb_ub_* | en-têtes de frame compacts, bloom 2 bits, valid[] paresseux | anneau statique 2 936 848 o (Metal 4) | — | — | conserver | evidence ; fuzz g5 210 482 requêtes 0 écart |
| 0439 | nvn_dirty.c span_slot | validation directe du bloc 0, une bande | aucun | — | — | conserver | evidence (ASan) |
| 0440 | nvn_tex.c/h, nvn_deswizzle.c/h, nvn_deswizzle_gpu.m | géométrie mip en une passe partagée CPU/GPU | aucun | — | 0450, 0481, 0485 | conserver | evidence (36 000 descripteurs) ; banc g5 3 888 991 contrôles 0 écart |

### 2.6 0441–0456 — FI, bornes uniformes, feedback, présentation, rectangles linéaires, hachage (16 patches, lecture déléguée)

| Patch | Fichier / fonction | Rôle | Effet mémoire | Interrupteur / défaut | Liens | Statut | Preuve |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 0441 | nvn_present_fi.inc fi_mv_setup | vecteurs mouvement FI en FP32 (annule FP16 0432) | threadgroup GPU 3,4 → 6,9 Kio | FI opt-in, DM_PRESENT_FI_MV | — | conserver | s2arm-0437-review (macos-0441, motion.c) |
| 0442 | nvn_mtl.m ubolen_vec4_cap, len_fill | adresses d'arène en cache pour les bornes | même bloc/offset, garde fence inchangée | S2A_RB_UNIFORM_BOUNDS_REUSE=1 (opt-in) | 0466 | conserver | bounds/results |
| 0443 | nvn_mtl.m fb_prepare | substitutions feedback en place | pointeurs non retenus, comparés | S2A_RB_FB_DIRTY_NARROW | 0464 | conserver | feedback/three-source.csv |
| 0444 | nvn_mtl.m pso_key_fill | seconde normalisation vertex supprimée | aucun | — | — | conserver | pipeline/three-source.csv |
| 0445 | nvn_present_fi.inc fi_commit/fi_job, present_enqueue | ticket rendu après les deux lectures GPU | sources/pins tenus jusqu'au retour GPU | FI opt-in ; S2A_RB_PRESENT_QUEUE=1 | 0532/0533/0540 | conserver | present/README.md |
| 0446 | nvn_session.inc nvn_be_present_shutdown | jeu de résidence retiré de la file de présentation | inscription orpheline supprimée | S2A_RB_PRESENT_QUEUE=1 | — | conserver | present/results/residency.tsv |
| 0447 | rb_stencil_plane.inc | marge 512 Mio iOS, working set Mac | plans Stencil8 ≤ 8 Mio, LRU sous fence (hors gouverneur) | S2A_RB_DS_COMPRESS, S2A_RB_METAL_WORKING_SET | — | conserver | homebrew/metal-results.txt |
| 0448 | nvn_present_fi.inc, rb_fi_present_stats.h | diagnostic des drawables FI | table 64 entrées en build diagnostic | S2A_RB_COMPILE_FI_STATS=1 | — | conserver | present/observation |
| 0449 | WidenRewriter.cs | projections sans transpositions redondantes | 2 stackalloc évités | — | — | conserver | matrices/README.md |
| 0450 | nvn_deswizzle.c nvn_deswizzle_geom_ex | refus de LINEAR_RENDER_TARGET en bloc-linéaire | aucun | — | 0481/0485 | conserver | linear-flags/README.md |
| 0451 | hle_nvn.c write_region_linear | WriteTexels partiel aux lignes touchées | malloc du niveau évité | — | — | conserver | linear-region/ |
| 0452 | nvn_mtl.m linear_bytes_rects, pkg_upload_rects_body | rectangles exacts linéaires, staging serré | staging = Σ rects ; ph validé après succès | — | 0481/0485/0549 ; **corrigé par 0610** | corriger | linear-pages/ ; g6/linrect.c (200 000 cas) |
| 0453 | nvn_hmap.h | hash 8 o, ILP4 clés ≥ 128 o | croissance inchangée ; égalité complète | — | — | conserver | registre (t_hmap) |
| 0454 | nvn_mtl.m span_hash | ILP4 dans le hash de page | — | — | — | conserver | registre |
| 0455 | nvn_mtl.m draw_pass_state | masque sale O(1) des états d'encodeur | aucun | aucun (pas de repli) | 0464/0465, 0584 | conserver | registre (200 000 dessins, SHA-256) |
| 0456 | Py.cs, Dsh.cs, RbUniformExtents.cs, DirectComputeC0Reads.cs, SpirvCbufUse.cs | regex en cache, réécritures O(L), SPIR-V une passe | cache Py.Rc ≤ 4 096 | IsDynamicCodeSupported | 0471/0482/0535 | conserver | t_dsh_fn.py 4 314/4 314 |

### 2.7 0457–0471 — Pools de dessin, enregistreur, attentes, mémoire runtime, RomFS, arguments (15 patches, lecture déléguée)

| Patch | Fichier / fonction | Rôle | Effet mémoire | Interrupteur / défaut | Liens | Statut | Preuve |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 0457 | hle_nvn.c dpool_*, sh_overwrite/sh_kill_range_ex, gfx_leave | table de pools sans verrou, écart propre en TLS, réveil conditionnel | blocs dpool libérés à dpool_reset ; génération g_sh_index_gen | — | — | consolider | registre ; t_nvn_dpool_recycle.c ; modèle g7 (1,5 M op) |
| 0458 | nvn_rec.h rec_thread/rec_drain | drain par rafales de 16, broadcast si attendeurs | rec_blk recyclés en fin de rafale | — | 0469 | conserver | registre |
| 0459 | nvn_mtl.m diagnostics, draw_emit, hmap PSO | diagnostics opt-in, avail sans objc | hmaps PSO statiques bornées | S2A_RB_FSIG=1, S2A_RB_MDX_CHECK=1 | 0464, 0466 | conserver | registre |
| 0460 | nvn_geometry.inc mtk_encode | cache PSO mesh 1 entrée, tables par encodeur | g_cur_mtk_ps non retenu, vivant via g_pso_mtk | — | 0464, 0466 | conserver | registre |
| 0461 | thread.c wait_unlink/wake | liste d'attente doublement chaînée, notify hors G | +8 o/thread | (S2A_RB_GUEST_WAIT=0) | 0553 | conserver | t_thread.c |
| 0462 | svc_mem.c query, 0x2D ; far.c s2a_far_release | libérations groupées, balayage par mots | g_phys par 4 Kio inchangé | — | 0467 | conserver | t_svc_mem.c, t_far.c ; modèle g7 (150 000 requêtes) |
| 0463 | RomFsIndex.cs, Application.cs LazyHostFile | curseur, LRU intrusif de handles | ≤128 fd ; CloseAll au Reset | — | 0496, 0501, 0516 | conserver | RomFsReadIntegrityTest |
| 0464 | rb_args_ubo.h, encode_args_ | horloges par slot, réutilisation inter-passes, cache UBOLEN | blocs d'arguments en arène (agen) | S2A_RB_ARGS_UBO_ONLY=0 | 0465 | consolider (mode check n'exerce pas la réutilisation entière) | registre |
| 0465 | rb_draw_fast_rule.h, bind_vbufs | masques sale/lié des flux sommets | invalidation sur g_pool_gen | DM_NVN_VBUF_CACHE=0 | 0466 | conserver | modèle g7 (1,35 M dessins, 0 obsolète) |
| 0466 | nvn_mtl.m arena_alloc NULL, caches CPU/GPU | soumission zéro ARC | MTLBuffer retenu par NvArena, réutilisation après fence | — | 0469 | conserver | t_nvn_ubd_index.m ; compare_ubolen.py |
| 0467 | svc_mem.c AMASK_PROBE_N | compteur de sondes en test | aucun en production | test seul | — | conserver | t_svc_mem 213/213 |
| 0468 | nvn_rec.h rx_imp | IMP en cache par type et classe | table statique | S2A_RB_REC_IMP=0 | 0478 | conserver | rec_bench.m |
| 0469 | crochets de mesure | crochets vides, gardes | aucun | — | — | conserver | t_rb_replay_metrics.m |
| 0470 | sdx_walk | listes d'emplacements vivants | 3,4 Kio statiques | S2A_RB_SDX_LIVE=0 | — | conserver | bench_0470_sdx_slots.c |
| 0471 | Dsh.cs pos_const, first_draw_covers | positions constantes pour preuve de couverture | +97 o/reflet | S2A_RB_COVER_CONST=0, S2A_RB_COVER_LOAD=0 | 0535 | conserver | test_pos_const.py ; run 46001412062 |

### 2.8 0472–0501 — Runtime CPU/IPC, GOB, mémoire invitée et RomFS (0486–0489 absents de la série) (26 patches, lu par moi)

| Patch | Fichier / fonction | Rôle | Effet mémoire | Interrupteur / défaut | Liens | Statut | Preuve |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 0472 | svc_mem.c phys_new_bytes | compte des pages neuves par mots | budget MapPhysicalMemory (APP_POOL) | S2A_RB_PHYS_COUNT=0 | — | conserver | evidence/s2arm-runtime-0472-0473.md |
| 0473 | far.c old_runs | saut des blocs 2 Mio vides | relevé protections avant mappage | S2A_RB_FAR_SKIP_EMPTY=0 | — | conserver | idem (g2h NULL = entrée de répertoire vide, vérifié) |
| 0474 | svc_mem.c phys_mark_new | marquage par groupes 16 Kio | g_phys, zéro des sous-pages | S2A_RB_PHYS_MARK_BULK=0 | 0484 | conserver | evidence/s2arm-runtime-0474-0475.md |
| 0475 | thread.c h_first_free | bitmap des handles libres | table de handles | S2A_RB_HANDLE_BITMAP=0 | — | conserver | idem (seuls h_new/h_free écrivent kind, vérifié) |
| 0476 | thread.c CreateTransferMemory | quota par compteur natif | quota tmem | (0492) S2A_RB_TMEM_COUNT=0 | 0480, 0492 | conserver | evidence/s2arm-runtime-0476.md |
| 0477 | nvn_mtl.m tab_addr/bind_args | Metal 3 : indice de bloc d'arène | aucune (pointeur non retenu borné à l'appel) | S2A_RB_M3_ARG_HINT=0 | — | conserver | registre, rejeu synthétique |
| 0478 | nvn_mtl.m m3_table_apply | Metal 3 : liaisons identiques sautées | références fortes par étage, vidées m4_end/session | S2A_RB_M3_BIND_CACHE=0 | — | conserver | registre ; note : reset amont 3/5 étages g_m3_sent_* (pré-existant, Metal 3) |
| 0479 | Dispatcher.cs AddSession | parcours circulaire sans modulo | table de sessions IPC | (0493) S2A_RB_SESSION_SCAN=0 | 0493 | conserver | evidence/s2arm-runtime-0479.md |
| 0480 | thread.c CreateTransferMemory | recontrôle du quota sous G | prêt mémoire rendu au refus | — | — | conserver | evidence/s2arm-cpu-counteraudit-0480.md |
| 0481 | nvn_mtl.m pkg_upload_rects_body, nvn_deswizzle.c | staging GOB serré 2D mono-niveau | staging anneau/dédié | S2A_RB_GOB_RECTS=0 | 0485, 0549 (staging au repli) | conserver | evidence/s2arm-gpu-0481 |
| 0482 | MeshStage.cs | barrière de groupe mesh/task retirée | aucune | S2A_RB_MESH_BARRIER=0 | — | conserver | WORKGROUP=0 vérifié : mot 0 zéroé et écrit par la voie 0 ; barrière avant le corps conservée |
| 0483 | nvn_mtl.m rb_empty_ds_can_continue | clear DS à masques nuls dans la passe | aucune | S2A_RB_EMPTY_DS=0 | 0588 | conserver | evidence/s2arm-gpu-0481 (pixels) |
| 0484 | svc_mem.c phys_mark_new | pic total en fin de marquage | g_mem_peak | — | — | conserver | evidence/s2arm-cpu-counteraudit-0480.md |
| 0485 | nvn_mtl.m rb_dirty_rects_add, nvn_deswizzle.c | sous-ressource dense mip/array | staging serré | S2A_RB_GOB_SUBRESOURCE=0 | 0556 | conserver | evidence/s2arm-gpu-0481 |
| 0490 | thread.c CreateThread | quota threads à l'insertion, échecs d'allocation | objet non publié libéré | — | — | conserver | evidence/s2arm-cpu-counterreview-0490 |
| 0491 | svc_mem.c rl_value | usage/pic sous g_mu | lecture cohérente | — | — | conserver | idem |
| 0492 | thread.c | interrupteur comparaison 0476 | — | S2A_RB_TMEM_COUNT=0 | — | conserver | idem |
| 0493 | Dispatcher.cs | interrupteur comparaison 0479 | — | S2A_RB_SESSION_SCAN=0 | — | conserver | idem |
| 0494 | svc_mem.c GetSystemInfo/GetInfo | relevés sous g_mu | mem_used = heap + pool_fixed (identique) | — | — | conserver | idem |
| 0495 | RomFsIndex.cs | fermeture du handle si échec | descripteur | — | — | conserver | evidence/s2arm-ram-0495-0500.md |
| 0496 | RomFsIndex.cs | champs de chemins relus dans l'index | tas RomFS −3,28 Mo (banc) | — | 0501 | conserver | idem (bornes vérifiées) |
| 0497 | RomFsIndex.cs | tampon de remplissage réutilisé | tas | — | — | conserver | idem |
| 0498 | svc_mem.c punch_* | bitmap des pages à remettre à zéro | g_punch_pending_n | (S2A_PUNCH_DEFER=0 historique) | — | conserver | idem (libéré par punch_reset_locked) |
| 0499 | svc_mem.c s2a_mem_session_reset | pas de memset des tables | g_map/g_span | — | — | conserver | idem (map_add écrit tous les champs ; g_map_flags Android seulement) |
| 0500 | far.c far_memmove | déplacement direct des plages distantes | staging 64 Mio retiré (banc) | — | — | conserver | idem (injectivité des blocs distants vérifiée) |
| 0501 | RomFsIndex.cs | chemin/longueur empaquetés | tas −1,56 Mio (banc) | — | — | conserver | idem |

### 2.9 0502–0543 — Gate spéculatif, énergie, présentation, ombres, FI, réveils (42 patches, lecture déléguée)

| Patch | Fichier / fonction | Rôle | Effet mémoire | Interrupteur / défaut | Liens | Statut | Preuve |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 0502 | rb_spec_gate.h rb_spec_snapshot_ready, rb_spec_level | plan publié lu sans verrou | aucun | S2A_RB_SPEC_SNAPSHOT | 0505/0524-0526/0546 | conserver | evidence 0502-0505, banc g8 |
| 0503 | rb_spec_release_mode, rb_spec_done | réveil seulement plein→disponible | compteur active | S2A_RB_SPEC_COALESCE_WAKE | 0504, 0524, 0526, 0537 | conserver | banc g8 gate_wake_check (1 080 cas, 0 réveil manqué) |
| 0504 | rb_energy_guard.h, energy_one | plafond facultatif sur ralentissement de sonde | budget de voies | S2A_RB_ENERGY_SPEC_GUARD=1 | 0513, 0514, 0524, 0529, 0537, 0538 | conserver (corrigé par 0537) | evidence, t_rb_spec_gate |
| 0505 | rb_spec_notify_sensor | relevé sur événement thermique/alimentation | aucun | S2A_RB_SPEC_EVENT_WAKE | 0526, 0527 | conserver | evidence |
| 0506 | nvn_rec.h rec_put/rec_drain | premier bloc publié à 64 | blocs 32 Kio (liste libre) | S2A_RB_REC_EARLY=1 | — | conserver | t_nvn_wait_event |
| 0507 | hle_nvn.c, rb_replay_worker.inc | requêtes scalaires sans jointure | aucun | S2A_RB_REPLAY_SCALAR_QUERIES=1 | — | conserver | scalar-replay.csv |
| 0508 | m3_commit_with_setup, present_now M3 | réservation de présentation refusée rendue | fence de slot | — | 0509/0510/0515 | conserver | t_nvn_gpu_halt |
| 0509 | rb_pick_present_slot | choix d'un slot libre | fences de slot | S2A_RB_PRESENT_FREE_SLOT | 0510 | conserver | present_slot_probe.py |
| 0510 | rb_parallel_trace.h | trace CPU/GPU/affichage bornée | blocs de feedback bornés | S2A_RB_PARALLEL_TRACE=1 | — | conserver | trace_probe.c |
| 0511 | present_now, relecture au handler de libération | lectures finies avant libération du slot | staging g_rl_buf/g_rb_dark_buf | — | — | conserver | registre |
| 0512 | ios/rb_long_cadence.* | jalons de cadence 30 min | ~120 Kio | S2A_RB_PARALLEL_LONG=1 | — | conserver | long-cadence-overhead.csv |
| 0513 | rb_energy_update | plafond libéré sur travail léger/inéligible | budget | (0504) | 0538 | conserver | counterreview 0513-0516 |
| 0514 | rb_energy_observe | âge par soumission | aucun | — | 0525, 0529 | conserver | counterreview |
| 0515 | present_now M4 | garde d'arrêt Metal 4 avant réservation | slot, drawable | — | — | conserver | counterreview |
| 0516 | RomFsIndex.cs | bornes des chemins compacts | aucun | — | — | conserver | counterreview |
| 0517 | rb_gpu_probe_sample | sonde rendue sur encodeur nil | réservation de sonde | — | 0525 | conserver | counterreview |
| 0518 | att_bytes D16, fb_report | comptabilité logique profondeur | compteurs | S2A_RB_SHADOW_TRACE=1 | 0536 | conserver | evidence/s2arm-shadows |
| 0519 | clear_tex_impl, rb_dsnap_outside_write | snapshot conservé sur clear disjoint | cache 2 slots sans allocation | S2A_RB_SHADOW_MIP_CACHE=1 | 0522 | conserver | shadows, t_rb_dsnap_rule (9 450 cas) |
| 0520 | fb_prepare_ sans couleur | copie de profondeur isolée | copies (pool snp) | S2A_RB_SHADOW_DEPTH_FEEDBACK | 0536 | conserver | shadows |
| 0521 | tests | contrôle différentiel profondeur/stencil | aucun | — | 0522, 0523, 0536 | conserver | test |
| 0522 | clear_tex_impl | invalidation entière si producteur non classé | cache | (0519) | — | conserver | shadows |
| 0523 | fixture | GPU virtuel | aucun | — | — | conserver | CI |
| 0524 | rb_energy_predict.h | admission facultative prédictive | budget de voies | S2A_RB_ENERGY_PREDICT (défaut via 0544) | 0525, 0527, 0528, 0538, 0545 | consolider (corrigé par 0538/0545) | evidence 0524-0527 |
| 0525 | cadence adaptative de sonde | sonde 2/3/5/8 s | aucun | S2A_RB_ENERGY_ADAPT_PROBE=1 | 0527, 0529, 0538, 0544 | conserver | evidence |
| 0526 | pso_archive.h réveil événementiel | réveil de l'écrivain d'archives | archive retenue, backlog | S2A_RB_ARCHIVE_EVENT_WAKE (défaut 0547) | 0527, 0539, 0547 | conserver | evidence |
| 0527 | rb_energy_scope, horloges | horloges et portée | aucun | — | 0539 | conserver | evidence |
| 0528 | prédicteur recovery | deux confirmations avant réouverture | — | — | — | conserver | evidence 0528-0529 |
| 0529 | rb_energy_observe sous mutex | génération de session de la sonde | — | — | — | conserver | evidence |
| 0530 | ios/rb_vm_audit.m | recensement du tas optionnel | coût diagnostic | S2A_RB_HEAP_CENSUS_GUARD, _CENSUS=1 | — | conserver | 849 validation |
| 0531 | rb_alias_held_ids_for | parcours des ID enregistrés | CFSet | S2A_RB_ORPHAN_REGISTRY_INDEX | 0534 | conserver (corrigé par 0534) | host-parity |
| 0532 | fi_commit/fi_job | garde d'arrêt GPU pour FI | sémaphores | — | 0533, 0540 | consolider (statistique : ticket « inconnu » si arrêt tardif) | 849 |
| 0533 | rb_fi_next_drawable | attente drawable FI comptée | aucun | — | — | conserver | 849 |
| 0534 | nvn_session.inc | index d'orphelins vidé avec la session | capacité retenue (~1 Mio) | — | — | conserver | registre |
| 0535 | Dsh.cs rb_cover_const | pos_const restreint | aucun | S2A_RB_COVER_CONST | — | conserver | test_pos_const |
| 0536 | fb_prepare_ niveaux/couches disjoints | pas de copie si disjoint | moins de copies | S2A_RB_DEPTH_FB_DISJOINT | — | conserver | t_nvn_feedback_snapshot |
| 0537 | release energy_one | réveil de tous les workers premier plan | slot | — | — | conserver | t_rb_spec_gate, banc g8 |
| 0538 | cadence PREDICT/_DIAG | correctifs 0524/0513 | — | — | 0544 | conserver | registre |
| 0539 | g_par_wait_gate | filtrer les réveils d'archives | archive retenue | (0526) | **corrigé par 0611** | corriger | registre |
| 0540 | fi_job present_store(-1) | image FI écartée comptée | — | — | — | consolider (même limite que 0532) | registre |
| 0541 | rb_yield_event.inc armed/sleepers | broadcasts coalescés | aucun | S2A_RB_YIELD_EVENT_COALESCE | 0543, 0550 | conserver | registre |
| 0542 | thread.c rôle frame | propriétaire de frame protégé | aucun | — | — | conserver | registre |
| 0543 | thread.c attente à 250 µs | parquer plus tôt | aucun | S2A_RB_YIELD_EVENT_EARLY | 0550, 0554 | conserver | registre |

### 2.10 0544–0603 — Énergie, CPU, copies de textures, quotas de caches, NoBC, stabilité, thermique, rejeu, premier lancement, FI/UMA/audio (60 patches, lu par moi)

| Patch | Fichier / fonction | Rôle | Effet mémoire | Interrupteur / défaut | Liens | Statut | Preuve |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 0544 | nvn_mtl.m rb_energy_mode, sonde | prédicteur par défaut Metal 4 NVN2 | aucune | S2A_RB_ENERGY_PREDICT=0 | — | conserver | registre, banc energy_bench |
| 0545 | rb_spec_gate.h rb_spec_extend_batch | extension d'archive bornée | leases | — | — | conserver | idem |
| 0546 | nvn_mtl.m rb_pa_post/rb_pool_ahead | gel des lectures voisines | budget g_pa_pending restitué dans tous les chemins (vérifié) | S2A_RB_THERMAL_NEIGHBOURS=0 | 0599 | conserver | registre |
| 0547 | pso_archive.h | admission archive événementielle | — | S2A_RB_ARCHIVE_EVENT_WAKE=0 | — | conserver | registre |
| 0548 | nvn_mtl.m ppq_pump_locked | balayage PSO borné + QoS | — | S2A_RB_THERMAL_GUESS_QOS=0 | — | conserver | registre |
| 0549 | nvn_mtl.m rb_rect_staging_cancel | récupération du staging non publié | anneau (used rendu) / dédié (keep, résidence) | S2A_RB_RECT_STAGING_RECLAIM=0 | — | conserver | rb_stage_take/slice vérifiés (même fil, used = start+bytes) |
| 0550 | rb_yield_event.inc | notification sans mutex si désarmé | — | S2A_RB_YIELD_EVENT_FAST_NOTIFY=0 | — | conserver | banc POSIX (SC armed/seq vérifié) |
| 0551 | thread.c rb_yb_count | compteurs yield locaux | repli à la libération sous G | S2A_RB_YIELD_LOCAL_STATS=0 | — | conserver | registre |
| 0552 | thread.c svc_thread | un lookup contexte, séquence sans RMW | — | — | — | conserver | registre |
| 0553 | thread.c | sondes d'attente espacées par défaut | — | S2A_RB_IDLE_WAIT_PROBE=0 | — | conserver | registre |
| 0554 | thread.c | backoff secondaire 125 µs | — | S2A_RB_YIELD_WORKER_IDLE=0 | — | conserver | registre |
| 0555 | nvn_mtl.m rb_pkg_same | comparaison page par page | tampon d'une page (page_span ≤ pg vérifié) | S2A_RB_PKG_COMPARE_PAGE=0 | — | conserver | banc 9 925 cas |
| 0556 | nvn_mtl.m rb_up_pieces | désentrelacement direct en bande | malloc(piece) évité | S2A_RB_TEXTURE_DIRECT_BANDS=0 | — | conserver | note : échec post-preuve = reste du niveau non chargé (chemin jugé inatteignable, RED_ONCE) |
| 0557 | nvn_mtl.m nvn_be_read_texels | ReadTexels rectangle compact | mip linéaire évité | S2A_RB_TEXTURE_RECT_READ=0 | — | conserver | registre |
| 0558 | nvn_mtl.m rb_init_any_current | verdict tout-zéro sans snapshot masqué | malloc(L.size) évité | S2A_RB_TEXTURE_INIT_SCAN=0 | — | conserver | src non utilisé hors no_cpu (vérifié) |
| 0559 | rb_gov_plan.h, nvn_mtl.m, rb_cold_upload.inc | plafonds des caches facultatifs sous WARN/CRITICAL | parts texture 24/16 → 16/16, 15/16 | S2A_RB_CACHE_PRESSURE_BUDGET=0 | 0563 ; interaction 0605 | conserver | registre |
| 0560 | nvn_mtl.m vconv_int | table directe formats entiers | — | — | — | conserver | registre (NoBC 5c841a85) |
| 0561 | nvn_mtl.m shader_loadable | variantes géométriques exactes | — | — | — | conserver | registre |
| 0562 | nvn_mtl.m warm_pick_row | curseur des lignes connues | NSArray sans décalage | — | 0590/0591 | conserver | registre |
| 0563 | nvn_mtl.m rb_txr_budget_tend | ajustement seulement en WARN/CRITICAL | cache de réutilisation | (0559) | interaction 0605 | conserver | registre |
| 0564 | AppleHardwareDeviceSession.cs | reprise sur changement de route | buffers audio en vol conservés | S2A_RB_AUDIO_ROUTE_HEAL=0 | 0565/0570 | conserver | registre |
| 0565 | idem | erreur d'enqueue relevée | slots audio rendus seulement après Stop | S2A_RB_AUDIO_ENQUEUE_HEAL=0 | 0570 | conserver | registre |
| 0566 | hle_nvn.c, nvn_mtl.m | marqueur profondeur par device | — | — | — | conserver | registre (diagnostic) |
| 0567 | nvn_mtl.m rb_pso_visibility_required | dessins de visibilité protégés | — | S2A_RB_PSO_VISIBILITY_GUARD=0 | — | conserver | registre |
| 0568 | nvn_geometry.inc | attente mesh sur condition | — | — | — | conserver | ordre des verrous vérifié |
| 0569 | nvn_geometry.inc | retry mesh transitoire | g_mtk_retry vidé en session | — | — | conserver | registre |
| 0570 | AppleHardwareDeviceSession.cs | résultat de Start respecté | — | — | — | conserver | registre |
| 0571 | S2ARealtime.cs | QoS pacer audio | — | S2A_RB_AUDIO_PACE_QOS=0 | — | conserver | registre |
| 0572 | AudioProcessor.cs | retard mesuré avant rattrapage | — | — | — | conserver | registre |
| 0573 | nvn_mtl.m snp_get, dsnap | durée de vie des snapshots profondeur | pool g_snp_depth, vues defer_obj_unref | — | — | conserver | motif unref+nil vérifié |
| 0574 | nvn_mtl.m copy_resolve_scaled | crop MSAA natif, temporaire libéré en session | temporaire de résolution (auparavant statique à vie) | S2A_RB_MSAA_NATIVE_CROP=0 | — | conserver | registre |
| 0575 | nvn_mtl.m rb_upload_join | fusion des bandes contiguës | — | S2A_RB_UPLOAD_MERGE_BANDS=0 | — | conserver | conditions exactes vérifiées |
| 0576 | rb_stage_ring.inc | chunk ajusté au quota | anneau de staging | S2A_RB_UPLOAD_FIT_CHUNK=0 | 0607 (compteurs) | conserver | pas de retrait supplémentaire : chunk ∈ (limit/2, limit] ⇒ b.length > chunk ⇒ held > limit |
| 0577 | nvn_mtl.m warm_pick_row | lease énergie des lignes enregistrées | lease rendue (release idempotente, vérifiée) | S2A_RB_REGISTERED_ENERGY=0 | — | conserver | registre |
| 0578 | nvn_geometry.inc | prewarm mesh réutilise le PSO prêt | — | — | — | conserver | registre |
| 0579 | nvn_present_fi.inc | luminance FI différée | — | S2A_RB_FI_IDLE_LUMA=0 | — | conserver | registre |
| 0580 | nvn_mtl.m rb_live_class_locked | classification groupée | — | — | — | conserver | registre |
| 0581 | nvn_mtl.m ubd_hits | rejet d'enveloppe + mémo négatif | 128 entrées | S2A_RB_UBD_RANGE_MEMO=0 | 0595 | consolider (mémo neutralisé par 0595) | registre |
| 0582 | nvn_mtl.m ubd_conflict_sh | mémo de parcours propre par shader | — | S2A_RB_UBD_SHADER_MEMO=0 | — | conserver | registre |
| 0583 | nvn_mtl.m ubd_flush | fusion des copies UBD contiguës | — | S2A_RB_UBD_MERGE=0 | — | conserver | bornes vérifiées |
| 0584 | nvn_mtl.m state_op | état dynamique identique non resali | — | S2A_RB_STATE_DEDUP=0 | — | conserver | registre |
| 0585 | nvn_mtl.m state_op | push identique garde sa version | push_gpu gardé par g_arena_gen (vérifié) | S2A_RB_PUSH_DEDUP=0 | — | conserver | registre |
| 0586 | nvn_mtl.m | 4 mémos de continuation | propriétaires forts bornés | S2A_RB_CONT_MULTI=0 | 0596 | conserver | registre |
| 0587 | nvn_mtl.m sub_cut_pass | coupure reportée avant SET_RT | — | S2A_RB_PASS_TAIL_CUT=0 | — | conserver | registre |
| 0588 | nvn_mtl.m | clear couleur vide dans la passe | — | S2A_RB_EMPTY_COLOR=0 | — | conserver | registre |
| 0589 | nvn_mtl.m, nvn_geometry.inc | PSO terminés publiés à la demande | — | S2A_RB_WARM_DEMAND_CLAIM=0 | — | conserver | registre |
| 0590 | nvn_mtl.m | recettes lentes prioritaires | — | — | — | conserver | registre |
| 0591 | nvn_mtl.m | amorçage borné 64 recettes | — | S2A_RB_FIRST_BOOTSTRAP=0 | — | conserver | registre |
| 0592 | nvn_mtl.m | retry compute transitoire | g_rb_cps_retry vidé en session | S2A_RB_COMPUTE_RETRY=0 | — | conserver | registre |
| 0593 | nvn_present_fi.inc | période native FI | — | S2A_RB_FI_NATIVE_PACE=0 | — | conserver | registre |
| 0594 | nvn_present_fi.inc | budget GPU FI | ressources FI non gouvernées (fixes) | S2A_RB_FI_GPU_BUDGET=0 | — | conserver | registre |
| 0595 | nvn_mtl.m | table UBD négative désactivée par défaut | — | S2A_RB_UBD_HASH=1 | — | conserver | 0 hit mesuré en 853 |
| 0596 | nvn_mtl.m | preuve de continuation par compteur d'étage | — | — | — | conserver | registre |
| 0597 | nvn_mtl.m fb_prepare_ | mémo de non-feedback exact | — | S2A_RB_FB_NEGATIVE=0 | — | conserver | registre |
| 0598 | nvn_mtl.m nvn_be_reg_samp | sampler identique conservé | vues/samplers immuables | S2A_RB_SAMPLER_IDENTICAL=0 | — | conserver | registre |
| 0599 | nvn_mtl.m rb_pf_post | read-ahead revalidé (époque de backing) | g_pf_pend borné (budget/frame) | S2A_RB_UMA_PREFETCH_REVALIDATE=0 | — | conserver | ré-éligibilité RB_WN_NONE bornée par le budget (vérifié) |
| 0600 | nvn_mtl.m rb_wn_ | sondages 256 pages | — | S2A_RB_UMA_PROBE_BATCH=0 | — | conserver | registre |
| 0601 | nvn_mtl.m rb_uma_ahead | fusion des spans contigus | — | S2A_RB_UMA_SPAN_MERGE=0 | — | conserver | repli sur spans d'origine si hors fichier (vérifié) |
| 0602 | nvn_mtl.m rb_tile_scale_safe | tuiles natives dès Nominal | — | S2A_RB_NOMINAL_NATIVE_TILES=0 | — | conserver | registre |
| 0603 | AppleHardwareDeviceSession.cs | réveil pacer sur rafale de page-ins | réserve audio inchangée | S2A_RB_AUDIO_PAGE_WAKE=0 | — | conserver | registre |

## 3. Défauts démontrés et correctifs 0604–0618

Chaque correctif est un patch distinct, réversible par retrait du fichier. Lorsqu'il change un comportement nominal, il a un interrupteur : la valeur `0` redonne exactement le comportement de 0603. Il n'y a ni condition par titre, ni changement d'autres moteurs, du JIT partagé ou du traducteur : l'empreinte xfp est inchangée, les caches de shaders restent valides.

| Patch | Origine | Gravité | Mécanisme dans l'arbre 0603 → scénario de défaillance | Correctif | Interrupteur / journal |
| --- | --- | --- | --- | --- | --- |
| 0612 | 0405 | grave, conditionnel | `nvn_be_request_stop` avançait `g_pq_read` sans retirer les tickets abandonnés. Or 0405 a retiré les sorties *discard* de `nvn_be_present_wait`, qui attend la complétion contiguë. Un fil invité attendant dans `WindowAcquireTexture` un ticket encore en file n'était jamais réveillé : la jointure expire (5 s), la session ne se termine pas et sa mémoire invitée reste tenue. | Les tickets en file sont retirés et complétés sous `g_pq_mu`, comme dans `present_drop_for_suspend` mais sans son attente. Les tickets en encodage ou sur le GPU gardent leur propriété. | aucun (interblocage ; voie nominale inchangée) |
| 0613 | 0409 | moyenne | La fence d'un plan stencil n'est rafraîchie que lorsque `tex_by_id` résout la vue. Les chemins rapides (`tex_fast`, réutilisation d'arguments) relient la vue sans repasser par là. L'éviction faisait `res_remove` immédiatement : un plan échantillonné par la soumission ouverte pouvait sortir du residency set sous ce travail. | L'éviction retire le plan et son staging derrière la soumission ouverte (`defer_obj_release`). Les octets différés sont bornés à 8 Mio (`RB_STENCIL_BYTES`) par soumission ; au-delà, le repli existant s'applique. La fin de session, GPU au repos, garde le retrait immédiat. | `S2A_RB_STENCIL_DEFER_EVICT` ; `deferred_evictions` dans `[rb-stencil-plane]` |
| 0614 | 0421 | moyenne (CPU) | `rs_descriptor_scope_begin` appelait `getenv("S2A_RB_SCALE_RETAIN")` à chaque dessin, multi-dessin, `draw_tex` et dispatch, même à l'échelle 1.0 et en Metal 3. Coût remesuré sur l'hôte Linux (glibc, `-O2`, 90–160 variables d'environnement) : 40–107 ns par appel, soit 0,1–0,3 ms par image à 3 000 dessins. Coût sur iOS non mesuré. | Lecture une fois par session (remise à zéro avec `g_rs`), test atomique `rs_on()` en premier. Les réponses sont identiques : variable absente, `"1"` ou autre valeur. | variable existante, sémantique conservée |
| 0610 | 0452 | moyenne (rendu) | `pkg_upload_rects_body` rendait un succès sur liste de rectangles vide avant de tester `bpb`/`fmt_unpack`. Pour les formats RGB à 3 composantes (`bpb` 3, 6 ou 12, donc 64 % `bpb` ≠ 0), aucun rectangle n'est émis : succès avec `L.n = 0`, hachages validés et texture hôte durablement périmée après des écritures CPU. | L'ordre d'avant 0452 est rétabli. Une liste vide ne vaut « fait » que si 64 % `bpb` = 0 ; sinon la texture est rechargée entière. | aucun (exactitude) |
| 0616 | 0397, 0433 | moyenne (admission) | Les deux lectures anticipées à court terme (lot de textures à téléverser de 0397, textures liées par la soumission de 0433) appellent `rb_wn_` directement, avec `rb_mem_low` pour seule garde. La voie texture-bind de 0329, qui demande les mêmes pages, se ferme en CRITICAL et quand la marge est inconnue ou inférieure à 1 Gio. | Mêmes deux conditions que `rb_bl_admit` lorsque le gouverneur est actif. WARN reste ouvert, comme pour la voie texture-bind. | `S2A_RB_NEAR_AHEAD_GOV` ; `[RB-NEAR-AHEAD]` |
| 0608 | 0424 | faible à moyenne (empreinte) | L'anneau `g_fit_snap` garde 8 vues fortes de snapshots transitoires que `snp_drop` ne retirait pas. Après un relâchement sous pression, jusqu'à 8 snapshots restaient alloués hors comptage. | `snp_drop` retire derrière les fences (`defer_obj_unref`) les vues dont `parentTexture` est la texture abandonnée. | `S2A_RB_FIT_SNAP_RETIRE` ; `[RB-FIT-SNAP]` |
| 0609 | 0424 | faible (empreinte) | `vseq0` était calculé même avec `S2A_RB_VIEW_SCOPE` coupé, ce qui démarrait un journal de mappage de 64 Kio par pool virtuel. | Calcul limité au cas où la portée est active. | aucun (l'interrupteur existant devient fidèle) |
| 0611 | 0539 | faible (Metal 3) | Dans la branche de reprise de sérialisation, `g_par_wait_gate` valait 0. En mode LEGACY, ce refus signifie qu'il manque une place du gate : une libération ne réveillait plus l'écrivain, qui attendait son secours de 1,5 s avec l'archive retenue (jusqu'à 32 pipelines) en tête de file. | Même règle que la branche lot : seule une pause mémoire ignore les libérations. | aucun |
| 0615 | 0379, 0393 | faible (empreinte) | `rb_gpudiag_reset` effaçait les 247 384 o de BSS de la table de diagnostic à chaque début et fin de session, diagnostic coupé compris. Environ quinze pages de 16 Kio étaient ainsi salies pour toute la vie du processus. | Seul l'en-tête est effacé si le diagnostic n'a pas tourné ; chaque entrée est réécrite entière à son insertion. | aucun (sortie identique) |
| 0617 | 0433 | faible (chemin d'échec) | `pool_tab_put_n` laisse une table courte quand Metal refuse le tampon agrandi. 0433 notait quand même les compteurs comme vus : rien n'agrandissait plus la table avant un nouvel enregistrement, et les ID au-delà lisaient la texture factice pendant toute la session. | La table courte garde ses compteurs non vus et retente au plus une fois par image ; le chemin rapide reste fermé entre-temps. | `S2A_RB_POOL_GROW_RETRY` ; `[RB-POOL-GROW]` |
| 0618 | 0436 | faible (rendu) | Les dessins tessellés (prim 14) sortent avant `fb_prepare_` et n'invalidaient donc pas le snapshot de la profondeur liée qu'ils écrivent. Depuis 0436, ce snapshot survit aux passes : un dessin ultérieur qui échantillonne cette profondeur lisait la copie d'avant. | Même règle que les dessins ordinaires : marque « after » précédente appliquée d'abord, puis invalidation des mêmes emplacements et marque « after » posée. | `S2A_RB_TESS_DSNAP_STALE` |
| 0604 | 0186, 0303 | moyenne (politique) | Un processus invité enchaîne les sessions, et l'état du gouverneur leur survivait : palier publié, horloge de récupération de 10 s, stress de compression, empreinte et marge. La session suivante partait du palier de la précédente et le gardait au moins 10 s, en plein streaming de lancement. | Chaque session repart du plan d'attente et sa première mesure publie le palier mesuré. Les échéances des événements système (15 s et 30 s) restent des faits sur l'appareil. | `S2A_RB_GOV_SESSION_RESET` |
| 0605 | 0186, 0246 | moyenne (efficacité) | WARN est atteint à 2048 Mio de marge ou moins, et n'était quitté qu'à 2304 Mio tenus 10 s. Les courses MKW de l'IPA 853 tournaient vers 2296 Mio : après un seul creux, WARN pouvait tenir toute la session, avec lectures facultatives fermées, staging d'upload par lot et plafonds WARN de 0559/0563. | Seconde sortie, plus lente : entrées lues NORMAL (plus de 2048 Mio, aucun événement système, pas de stress de compression) au-dessus de 2112 Mio pendant 30 s ininterrompues. L'entrée reste immédiate et la sortie de CRITICAL inchangée. La règle pure `rb_gov_recover_step` (`rb_gov_plan.h`) est testée sur l'hôte. | `S2A_RB_GOV_SOFT_RECOVERY` ; `soft_exits` dans `[RB-MEM-GOV]` |
| 0606 | 0082, 0188 | faible à moyenne (empreinte) | Quand la part d'upload par slot passe sous 4 Mio (WARN : 24 Mio pour 8 slots ; CRITICAL : 4 Mio), `up_alloc` refusait le bloc du slot alors que `rb_gov_trim_uploads` conservait les blocs tenant dans le quota. Jusqu'à 24 Mio restaient résidents et inutilisés pendant que chaque lot créait puis retirait un bloc neuf. | Le bloc existant du slot est repris s'il contient la demande, sans croissance ni allocation. | `S2A_RB_UPLOAD_KEPT_SLOT` ; `kept_slot_batches` |
| 0607 | — | consolidation | Pas de relevé par classe : footprint, octets Metal logiques et ledgers étaient lus séparément, voire additionnés à tort. | Ligne `[RB-MEM-CLASS]`, émise à chaque changement de plan et toutes les 600 images, explicitement non additive (§5). | `S2A_RB_MEM_CLASS_LOG` |
| harnais | 0539 | faible (contrôle CI) | `build-utils/s2arm/engine/tests/test_metal_archive.m` inclut `pso_archive.h`, qui écrit `g_par_wait_gate` depuis 0539, sans le déclarer. Les contrôles d'archive (`[s2arm-archive-check]`, `[s2arm-shader-checks]`, `[s2arm-check-delivery]`) ne compileraient pas. Aucune des 15 exécutions du workflow moteur sur `Claude` depuis 0539 ne portait ces marqueurs : le défaut est latent. | Définition de test d'une ligne (valeur 1, non lue par la fixture). | — (test seulement, pas un patch moteur) |

## 4. Limites documentées, non corrigées, et suspicions

**Limites vérifiées, laissées en l'état.** Chacune est sans effet mémoire ou de rendu démontré, ou bien hors cible.

| Point | Raison | Contrôle discriminant |
| --- | --- | --- |
| 0398 : `g_pq_wait_ns` reçoit l'attente d'acquisition d'un autre fil (bloc TSV seulement) ; `[rb-speed] work_ms` est sous-estimé | Choix d'attribution ; gardé pour comparer 852/853 | Capture TSV : `work_ms` comparé au temps mural du fil de soumission |
| 0532 / 0540 : un arrêt GPU entre l'entrée de `fi_job` et la soumission compte le ticket « inconnu » (0) au lieu d'« écarté » (−1) | Statistique seulement ; l'arrêt reste sûr | Compter les tickets 0 lors des arrêts de session avec FI |
| 0373 : message « rename failed » imprimé quand l'erreur Metal est supprimée | Texte de journal | — |
| 0417 : options non mises en cache hors NVN2 hébergé et en Metal 3 | Hors cible A18 Pro / Metal 4 | — |
| 0421 : preuve « ombre » attachée au `MTLTexture`, héritable via `txr_take` | Option `S2A_RB_SHADOW_SCALE` coupée par défaut | Si l'option est activée : comparer les pixels après réutilisation `txr` |
| 0401 : seuil de réutilisation de l'allocateur MTL4 sur `allocatedSize` absolu ; si Metal garde la capacité, la réutilisation est refusée après la première grosse image | Sémantique Metal à mesurer | Refus de réutilisation par image dans `[rb-alloc-frame]` sur iPhone |
| 0433 : le pré-scan de soumission parcourt en régime établi (compteur de candidats ≥ 2) | Coût à chronométrer sur appareil | Temps de `rb_sub_ahead_prescan` par soumission |
| 0435 : instantanés de réchauffage disque (≤ 16 Mio) admis sur le seul `rb_mem_low` | Faible volume, hors gouverneur par conception | Pic de ces instantanés pendant les fenêtres WARN |
| 0404 : quarantaine *shadow* jusqu'à 256 Mio tant qu'un job attend | Opt-in `S2A_RB_REPLAY_WORKER` | — |
| Pack de capture refusé après un changement d'xfp | Par conception (0414 : reconstruction visible) ; 0604–0618 ne changent pas l'xfp | — |

**Suspicions non démontrées** (lectures déléguées et miennes). Aucune n'est corrigée sans preuve. Le contrôle indiqué permet de trancher.

| Famille | Suspicion | Contrôle discriminant |
| --- | --- | --- |
| 0370–0396 | Formes MSL de coalescence WideLoads/WideStores absentes du corpus ; `g_rb_gdiag` non synchronisé ; `dm_pool_mark` non atomique | Rejouer `test_wide_mem.py` sur le MSL d'un nouveau titre ; diagnostic à un seul fil |
| 0397–0404 | Mise à niveau DS (0399/0409) hors budget ; attente de 0400 sous `g_sub_mu` (plafond 180 s) | Octets de mise à niveau DS dans `[RB-MEM-CLASS]` et durée de l'attente 0400 dans le journal de préparation |
| 0405–0423 | Association descripteur → bibliothèque (0406) ; chaîne de parents 0422+0423 ; slots ombre/FI sans contrôle de marge ; `g_ser_gen` par écriture qui chevauche un plan | Compteurs de reconstruction 0406 ; pic des slots ombre/FI pendant WARN |
| 0424–0432 | Identité `g_fit_snap` (source non retenue, swizzle et tranches non comparés) ; mode check `ARGS_UBO_ONLY` sans réutilisation entière ; alias partiels `lc_take` | Mode check sur une session complète ; comparaison de pixels sur les vues réutilisées |
| 0433–0440 | Bit candidat non réarmé ; `ser_mut` lu sans verrou (deux charges) ; vues dsnap tenues par pointeur non retenu (ABA) | Compter les correspondances dsnap dont le *serial* de source diffère ; candidats perdus par soumission |
| 0441–0456 | 0446 sur couches multiples ; 0455 sans interrupteur ni oracle ; 0451 : double `dm_guest_write_prepare` ; télémétrie de staging surcomptée au repli | Oracle d'état d'encodeur (0455) en build de diagnostic |
| 0457–0471 | Run coalescé remappé anonyme sur échec de `s2a_guest_zero` (0462) ; pic `rec_blk` (0458) ; handle RomFS réinséré après `CloseAll` (antérieur) | Injection d'échec `s2a_guest_zero` sur l'hôte ; pic `rec_blk` dans le journal |
| 0502–0543 | `g_spec_gate` non remis entre sessions ; `g_par_wait_due` non remis (0526) ; latence des polls purs (0543) | Niveau du gate et échéance d'archive au premier relevé de la session suivante |

## 5. Cartographie mémoire (arbre 0618)

Unités : octets, sauf le plan du gouverneur (Mio, parts en seizièmes). « Facultatif » désigne ce qui peut être refusé ou retiré sans changer le rendu ni la synchronisation : il ne coûte qu'une reconstruction ou une lecture plus tardive.

| Classe | Propriétaire (fichier, fonction) | Plafond / unité | Admission | Révocation | Cycle de session |
| --- | --- | --- | --- | --- | --- |
| Plan du gouverneur | `rb_memory_governor.inc` `rb_gov_sample` | total = min(plafond, max(16, marge/8)) Mio, arrondi à 16 ; plafond 512 (NORMAL), 128 (WARN), 32 (CRITICAL), 96 sous stress de compression (opt-in 0336) ; 64 si marge inconnue | relevé ≤ 2/s et sur événement système ; paliers §6 | publication atomique du mot plan ; quotas dérivés | 0604 : plan d'attente, puis mesure |
| Parts (prefetch / upload / texture / pipeline) | `rb_gov_plan.h` `rb_gov_share` | seizièmes 4/4/7/1 (NORMAL), 0/3/12/1 (WARN), 0/2/13/1 (CRITICAL) ; plancher PSO jusqu'à 24 Mio pris sur la part texture | lecture du plan | trims au fil de soumission | idem |
| Caches de textures facultatifs (réutilisation, profondeur, couleur, spares, spéculatif) | `rb_gov_cache_units`, `rb_tex_budget_maintain`, `rb_cold_upload.inc` | seizièmes de la part texture : 8/8/4/3/1 (24/16 : plafonds indépendants) en NORMAL, 4/6/3/3/0 (16/16) en WARN, 0/8/4/3/0 (15/16) en CRITICAL | insertion sous plafond | spéculatif d'abord, puis ramené au quota à l'entretien (0559/0563) | caches de session ; caches persistants du joueur intacts |
| Staging d'upload | `nvn_mtl.m` `up_alloc`, `rb_gov_trim_uploads` | 8 blocs de slot de 4 Mio (croissance jusqu'à 32 Mio), blocs de lot de 32 Mio, `UP_KEEP_CAP` 256 Mio par lot, en vol 128 Mio (`RB_UP_INFLIGHT`) | upload obligatoire jamais refusé (repli par lot) | trim à la part upload/8 par slot ; 0606 reprise du bloc | blocs du slot conservés, retraits après le GPU |
| Anneau de staging Metal 4 | `rb_stage_ring.inc`, `rb_stream_budget.h` | 4 tranches de 32 Mio (16 sous chaleur ou pression), limite 4/2/1 tranches selon thermique/pression, ≤ quota et ≤ marge − 1 Gio | tranche libre | retour des tranches inactives ; tranches GPU retirées à la complétion | compteurs `rb_stage_allocs`/`trims` (0607) |
| Lectures anticipées gouvernées | `rb_wn`, `rb_pf_post` (0599), voie texture-bind `rb_bl_admit` (0329) | part prefetch ; en attente bornée par budget/image | NORMAL seulement ; texture-bind : palier ≤ WARN, marge connue ≥ 1 Gio, mémoire non basse, thermique < 2 | annulation avant `mincore` si backing obsolète | époque de backing |
| Lectures anticipées à court terme | `rb_pool_ahead_batch` (0397), `rb_sub_ahead_prescan` (0433), `rb_wn_` | lot ≤ 64 textures (0397) ; ≤ 128 textures / 64 Mio par soumission (0433) ; hors quota (pages lues de toute façon) | `rb_mem_low` faux et, avec 0616, palier < CRITICAL et marge connue ≥ 1 Gio | — (indications `MADV_WILLNEED`) | option relue par session |
| Snapshots de profondeur | `g_dsnap` (0436/0573), `g_snp_depth`, `g_fit_snap` (0424) | 2 emplacements + 4 vues ; anneau de 8 vues | à la demande d'un dessin qui lit sa cible | invalidation écriture/clear (0618 : tessellation) ; vues retirées avec le snapshot (0608) | vidés en session (`rb_reuse_session_reset`) |
| Plans Stencil8 | `rb_stencil_plane.inc` (0409/0447) | 4 plans, 8 Mio, hors gouverneur | marge iOS ≥ 512 Mio | LRU sous fence ; 0613 : retrait derrière la soumission ouverte | retrait immédiat GPU au repos |
| Tables de pools | `pool_gpu`, `pool_tab_put_n` (0433) | une entrée par ID enregistré | obligatoire | — ; 0617 : nouvelle tentative de croissance par image | `pool_session_reset` |
| Anneau UBO | `rb_ubo_versions.h` (0415/0438) | 2 936 848 o statiques | — | — | sans réallocation |
| Allocateurs MTL4 par image | `rb_alloc_frame_on` (0401/0420) | ≤ 8 allocateurs, seuil 32 Mio | hors gouverneur | réutilisation sous seuil | §4 (0401) |
| Présentation / FI | `rb_present_complete` (0405), `fi_job` (0445/0594) | anneau de 8 tickets ; ressources FI fixes, non gouvernées | obligatoire | complétion contiguë ; 0612 à l'arrêt | arrêt sans interblocage |
| Pipelines | part pipeline, `rb_gov_pso_count`, écrivain d'archives (0526/0539/0547) | octets et nombre de PSO ; archive retenue ≤ 32 pipelines | gate spéculatif, pause mémoire | sérialisation différée ; 0611 | caches persistants conservés |
| Mémoire invitée | `svc_mem.c`, `far.c`, `thread.c` (0462, 0472–0500) | budget du titre (APP_POOL), transfert, threads | obligatoire (quota invité) | libérations groupées, punch différé | `s2a_mem_session_reset` |
| Index RomFS | `RomFsIndex.cs` (0495–0501, 0516) | tas NativeAOT | — | — | handles LRU ≤ 128, `CloseAll` |
| Diagnostic GPU | `rb_gpudiag.inc` (0379) | 247 384 o de BSS | `S2A_RB_GPUDIAG=1` | — | 0615 : en-tête seul si coupé |

**Trois vues à ne jamais additionner.** L'empreinte (`phys_footprint`), les octets Metal logiques (`currentAllocatedSize`) et les ledgers par classe se recouvrent : une texture privée compte dans les trois. `[RB-MEM-CLASS]` les imprime séparément, avec `held/cap` par classe. En 853 sur MKW, « GPU allocated » valait 9 658 Mo, en logique, pour 4 363 Mo résidents.

**Partage UMA.** Il existe et reste exploité là où les données sont déjà en mémoire partagée :
- tampons des pools NVN2 sur le stockage invité (adresse CPU = adresse du stockage, 0015) ;
- pages de fichiers invités lues en place, avec indications de lecture anticipée sans copie (0397, 0599–0601).

Il n'est pas possible pour :
- les textures bloc-linéaires, à désentrelacer vers des textures `Private` (copie obligatoire, cf. 0601 : pas de promesse de zéro-copie) ;
- la profondeur compressée D32S8 (0399/0409) et les cibles de rendu ;
- les formats que le GPU ne lit pas tels quels (BC conservé natif).

Le staging reste donc nécessaire pour ces cas. Les correctifs en réduisent la rotation (0606) sans le supprimer.

## 6. Politique unifiée après 0604–0618

1. **Ordre de protection.** Le travail obligatoire n'est jamais refusé par un quota facultatif : mémoire invitée, textures et uploads requis par un dessin, travail GPU en vol, tickets de présentation. Le facultatif cède dans cet ordre :
   - lectures anticipées gouvernées (part prefetch à 0 dès WARN) ;
   - copies spéculatives reconstructibles ;
   - caches de réutilisation et spares, ramenés au quota ;
   - staging conservé (part upload).

   Les lectures anticipées à court terme suivent les mêmes conditions mémoire que la voie texture-bind (0616).
2. **Paliers et hystérésis.**
   - CRITICAL : marge ≤ 768 Mio, événement système CRITICAL depuis moins de 15 s, ou working set Metal à sa cible. Sortie : marge ≥ 1024 Mio tenue 10 s.
   - WARN : marge ≤ 2048 Mio, événement système depuis moins de 30 s, marge inconnue sans relevé valide, ou stress de compression (opt-in). Sortie : marge ≥ 2304 Mio tenue 10 s, ou (0605) entrées NORMAL au-dessus de 2112 Mio pendant 30 s.

   L'entrée est toujours immédiate. La sortie lente exige 30 s ininterrompues au-dessus de 2112 Mio, 64 Mio au-dessus du seuil d'entrée : elle produit au plus une sortie par 30 s, comptée dans `soft_exits`. La sortie existante (10 s au-dessus de 2304 Mio) est inchangée.
3. **Révocation sûre.** Un retrait ne libère jamais une ressource que le GPU peut encore lire : retraits différés derrière fence ou soumission (`defer_obj_release`/`defer_obj_unref`), tranches de l'anneau retirées à leur complétion. 0613 corrige le seul retrait immédiat trouvé sous travail GPU possible.
4. **Chemins d'échec.** Refus Metal :
   - table de pools retentée chaque image (0617) ;
   - upload replié sur des blocs de lot ;
   - anneau rendant ses tranches inactives.

   Aucun refus ne rend un succès silencieux (0610 pour les listes vides).
5. **Fermeture et relance.**
   - l'arrêt de session retire les tickets en file (0612) ;
   - le gouverneur repart d'une mesure (0604) ;
   - les options mises en cache par session sont relues : 0614, 0616, 0617 et 0618, plus celles de 0604 et 0605.

   Les fins de session libèrent plans, snapshots et tables, GPU au repos.
6. **Chaleur et mémoire.** La chaleur réduit la taille et le nombre de tranches de staging (`rb_stage_policy`) et retient le travail facultatif (gate spéculatif). Elle ne fait pas monter le palier mémoire : 0336 a mesuré que des caches plus petits ajoutent des reconstructions à un appareil chaud.

## 7. Contrôles réalisés et limites

| Niveau | Fait | Résultat |
| --- | --- | --- |
| Inspection source | 15 patches relus en entier dans le diff final. Contrôle scripté des 300 lignes ajoutées dans l'unité de compilation aplatie de `nvn_mtl.m` (inclusions locales développées) : chaque identifiant existant est déclaré plus haut, dans une branche `#if` qui englobe son usage. | aucun identifiant non déclaré ; 3 faux positifs (deux blocs `TARGET_OS_IPHONE` distincts) |
| Série | 610 patches appliqués sur `6b6a5715` comme la CI | sans erreur, arbre identique à l'arbre de travail |
| Tests hôtes | Linux, clang 18.1.3 et gcc 13.3, `-std=gnu11 -O2 -Wall -Wextra -Werror` : `t_rb_gov_recovery` (nouveau, 6 scénarios, dont l'équivalence exhaustive avec l'ancienne règle interrupteur coupé), `t_rb_gov_stress`, `t_rb_working_set`, `t_rb_spec_gate`, `t_rb_dsnap_rule`, `t_rb_upload_budget`, `t_rb_thermal_pacing`, `t_rb_promotion`, `t_rb_present_profile` | tous verts ; `t_rb_present_mach` non exécuté (en-têtes Mach absents sous Linux) |
| Compilation iPhoneOS | Objective-C et Metal impossibles ici ; CI moteur (`[s2arm-engine]`) | réussie : [run 46287773748](https://github.com/TarbleFR/RewindBox/actions/runs/46287773748), `make ios` sur macOS 15 et 26, framework `s2arm-engine-framework-cfcb7e17…` (sha256 `7529e935…`), épinglé ensuite (`2e5335fd`) |
| Appareil | IPA privée 855 ([run 46302870125](https://github.com/TarbleFR/RewindBox/actions/runs/46302870125)) vérifiée hors ligne et remise ; aucun essai sur iPhone | **non mesuré** |

`t_rb_gov_recovery` n'est pas ajouté aux suites automatiques ([AGENTS](../../AGENTS.md) : pas de nouvelle suite automatique pour les moteurs) ; c'est une fixture hôte reproductible. La correction du harnais d'archive ne sera exercée qu'à la prochaine demande `[s2arm-archive-check]` ou `[s2arm-check-delivery]`.

## 8. Plan de validation iPhone (reproductible)

Il suit le [protocole v1](../s2arm-benchmark-protocol.md) : même iPhone 16 Pro Max (iPhone17,2), même iOS, sauvegarde, scénario de 180 s et cache chaud `warm-route-v1`, refroidissement jusqu'à l'état Nominal, ordre alterné.

**Versions.**
- **A** : IPA 854 (moteur 0603, [reçu](rewind854/delivery.json)).
- **B** : future IPA avec le moteur 0618, uniquement sur demande, après compilation verte et pin.
- **B0** : la même IPA B avec un `Documents/env.txt` (lu par le pont avant ses valeurs par défaut) qui coupe les nouveaux interrupteurs :

```
S2A_RB_GOV_SESSION_RESET=0
S2A_RB_GOV_SOFT_RECOVERY=0
S2A_RB_UPLOAD_KEPT_SLOT=0
S2A_RB_FIT_SNAP_RETIRE=0
S2A_RB_STENCIL_DEFER_EVICT=0
S2A_RB_NEAR_AHEAD_GOV=0
S2A_RB_POOL_GROW_RETRY=0
S2A_RB_TESS_DSNAP_STALE=0
```

B0 isole l'effet des patches avec le même binaire (les correctifs sans interrupteur restent actifs). Changer `env.txt` impose de quitter puis relancer RewindBox ; le journal `envFile` nomme les clés appliquées.

**Titres.** Quatre titres, trois fenêtres valides de 180 s par version (A, B, B0), dispersion publiée :
- MKW 1.0.0, Coupe Champignon 150 cc, quatre circuits, même véhicule ;
- Zelda, même sauvegarde, avec la zone aux premiers uploads lourds (frame ≈ 3 700 en 853) ;
- Fire Emblem, scène à stress audio ;
- un quatrième titre NVN2 choisi par le mainteneur et fixé avant le premier essai.

**Cycles.** Trois cycles de fermeture et relance par version : 5 min de jeu, retour à RewindBox, relance du même titre, puis d'un autre titre dans le même processus.

**À relever par fenêtre** :
- footprint et pic, compressed logique, marge, `currentAllocatedSize` ;
- `[RB-MEM-CLASS]` (`held/cap` par classe) ;
- `[RB-MEM-GOV]` : palier, temps passé en WARN, `soft_exits`, part prefetch ;
- `kept_slot_batches`, `[RB-FIT-SNAP]`, `[RB-NEAR-AHEAD]`, `[RB-POOL-GROW]`, `deferred_evictions` (`[rb-stencil-plane]`), `[rb-alloc-frame]`, `[RB-TEX-COPY]` ;
- admissions, refus et évictions des caches, réallocations et retraits de l'anneau ;
- page-ins par 10 s ;
- CPU et GPU p50/p95/p99 ;
- **FPS natifs**, FI coupé ou ses images exclues : la génération d'images ne compte jamais comme FPS natifs ;
- intervalles > 100/500 ms, manque audio, durée par état thermique.

Pour les cycles, relever :
- le premier relevé `[RB-MEM-GOV]` de la session relancée (0604 : palier mesuré, pas hérité) ;
- la durée de l'arrêt et l'absence d'expiration de jointure (0612) ;
- le footprint après fermeture.

**Lecture des résultats.** Pas de conclusion sur la seule moyenne. Une hausse des images longues, des trous audio ou de la chaleur interdit de parler d'amélioration. Un écart de pixels aux mêmes repères (herbes Zelda, ombres, profondeur après tessellation) est une régression jusqu'à preuve du contraire. Si B ne diffère pas de B0, les correctifs de politique sont sans effet mesurable sur ce scénario et doivent être notés ainsi. Les contrôles discriminants du §4 utilisent les mêmes journaux.
