# S2Arm — contre-analyse IPA 855 et patches 0619-0638 (30 novembre 2026)

Sources : les trois `host.log` de la 855 (Zelda `0400486024DEC000`, Mario Kart World `0400C3F00006E000`, Fire Emblem `04007EF01F8AE000`), le journal du pont et les profils fournis par le mainteneur. Aucun extrait brut n'est recopié ici : seuls des chiffres agrégés et des repères de code.

Revues effectuées :
- l'arbre patché 0618 ;
- l'amont S2Arm depuis l'épingle `6b6a5715` (1 620 commits) ;
- 181 commits NoBC.

Les gains annoncés restent des estimations tant qu'aucune session iPhone n'a été rejouée. Aucun score n'est relevé.

## 1. Constats par titre

### Zelda (une session de 139 s, 4 897 images, thermique 0 → 1 à 17 s → 2 à 77 s)

- **Cadence.** 13,6 / 17,2 / 19,9 / 24,6 images/s sur les quatre fenêtres de jeu. Le GPU prend 25,7 à 35,5 ms p50 par image pour une scène en 854x480, et la soumission CPU 8,8 à 19,7 ms. Le CPU et le GPU travaillent à tour de rôle : le jeu attend sa fence à chaque image, et le rejeu NVN tourne dans `nvnQueueSubmitCommands`.
- **Pauses .NET.** 13,66 s de pause en 140 s (9,8 %), 714 / 304 / 77 collectes. L'allocateur est le traducteur C# sur l'appareil. Il a tourné 476 fois dans la voie de rafale de 0435, et au moins 104 de ces traductions ont eu lieu après le passage en Serious (la politique n'était lue qu'à l'admission). La repasse des étages gardés en ajoute 98.
- **Fenêtre témoin.** La seule fenêtre sans collecte est celle où la file de rafale était vide.
- **Audio.** 1 359 périodes du renderer perdues sur la session, dont 1 302 (6,5 s) dans les fenêtres 2 à 14. Elles suivent les pauses .NET : corrélation de 0,89 avec la pause moyenne par collecte. La marge de sortie est nulle dans les 14 fenêtres. La garde a joué 5,5 à 6,6 s de silence de synthèse en 130 s, alors que le compteur « 真缺口 » n'en voyait que 64 ms.
- **Gel de chargement.** 4,1 s sur cinq images (image 3557 : 1 552,6 ms). Ce sont 587 premiers uploads lus depuis la mémoire invitée adossée à des fichiers, que le noyau avait évincée : 26 797 fautes, 476 Mo lus.
- **Bibliothèques compilées inutilement.** La voie d'enregistrement a compilé des bibliothèques Metal pendant le jeu (59 à 90 % du temps mural de quatre fenêtres en Serious). Au plus un pipeline de la session aurait pu s'en servir.
- **Comparaison.** Par rapport à la 852 :
  - pire image 3 954 → 1 552,6 ms ;
  - 545 lignes connues en attente → 0 (1 192/1 201 prêtes en 4,3 s) ;
  - plus d'omission de dessin (au moins 32 en 852, 0 en 855).

### Mario Kart World (116 s, une seule course, thermique 0 → 1 à 37 s)

- **Faux CRITICAL.** Le gouverneur passe en CRITICAL à 59 s avec 2 086 Mio de marge.
  - Le test du working set comparait l'empreinte totale (4 665 Mio, dont 1,2 Go de mémoire compressée froide) à 85 % de la recommandation Metal. La charge graphique, elle, était de 2,2-2,95 Go.
  - Conséquence : le pool de snapshots de profondeur tombe à 2 Mio, sous la taille d'un snapshot 1248x700. 9 658 textures (43,9 Go) sont créées puis libérées en deux fenêtres de 300 images, avec environ 3,8 ms de temps noyau et 4,4 ms de commits de résidence par image.
- **Interpolation.** 13 refus du budget, puis un nouvel essai toutes les 1,5 s, car le coût était remis à zéro. Chaque essai coupe le lien d'affichage et coûte 26-30 ms de GPU.
- **Passe des orphelins.** Les passes 10 et 11 bloquent le fil de présentation 44-57 ms.
- **Course.** 27-35 images/s : la chaîne CPU (rejeu NVN de 6 à 16 ms) et le GPU travaillent en série. Après le repli du jeu en mode 30, le GPU va environ 2,9 fois plus lentement par passe identique. La cause (horloge, puissance) n'est pas mesurée, car la sonde fixe est coupée hors Nominal.
- **Comparaison avec la 852.** 0 MSL compilé sur le fil de soumission (3 776 ms dans une image en 852) ; pire image 852,6 ms contre 10 046 ms.

### Fire Emblem (thermique 2 dès le départ, juste après la session Zelda)

- **Coupures de son : famine du renderer, pas un arrêt de la file AudioQueue.**
  - La pire fenêtre totalise 159,5 ms de silence réel au début du combat, avec 32 périodes perdues et 54,4 ms de retard.
  - Le fil `AudioRendererManager.Worker` passe 96-99 % de son temps sur les cœurs d'efficacité. Ceux-ci sont saturés, à 1,4-1,8 GHz, et les cœurs de performance plafonnent à 1,26 GHz.
  - Rien dans `host.log` ne disait si sa politique temps réel avait été accordée. Le fil n'est en tout cas pas resté sur les cœurs de performance, comme le serait un fil temps réel.
  - Aucun redémarrage de file, et peu de collectes (7).
  - Les retards n'apparaissent que dans la phase où le processus tourne sur les cœurs d'efficacité saturés : 50 périodes (250 ms) sur 3 des 11 fenêtres de jeu.
- **Marge de sortie jamais reconstituée.** La marge de sortie (le moins de son en vol après une restitution) était de 70-75 ms dans les six premières fenêtres de 10 s, puis de 0-15 ms après les premiers retards.
  - Chaque période sautée par le rattrapage du renderer était retirée de cette marge pour de bon. Rien ne la remplissait : le crédit de lecture ne règle que les sorties audout, et le coussin du tampon de sortie demande une horloge d'appareil que le backend iOS ne lit pas.
  - Les retards suivants, de 20 à 55 ms, devenaient donc des coupures audibles.
- **Comparaison des coupures.** Pire fenêtre : 1 295,8 ms en 852, 422,4 ms en 853, 159,5 ms en 855.
- **GPU.** Il plafonne au-dessus du budget de 33,3 ms (26,7 à 36,3 ms p50, 88-89 % occupé) en 960x540.
  - Environ 17 effacements par image tombent dans une passe à part : 5 100 par 300 images, avec 404-418 Mo de stockages d'attachements par image.
  - Le lien d'affichage est à 30 Hz exact alors que le jeu tient 36-41 ms par image. 25 % des intervalles à l'écran durent 66,7 ms au lieu de 50.
  - La passe des orphelins revérifie 62-122 textures pour 7-11 ms par passe, sans en libérer aucune.

## 2. L'herbe de Zelda qui scintille

La cause exacte n'est pas prouvée sans rejouer la scène sur l'iPhone. Candidats, du mieux étayé au moins étayé :

1. **Texture 2D posée dans un emplacement que le shader déclare 3D.** Metal n'a pas de vue 2D → 3D, donc l'emplacement lisait la texture nulle. Le journal Zelda compte 244 liaisons de ce type sans pont. Upstream a fait le même constat sur ce titre (surfaces éclairées noires par blocs, clignotant les images où l'occupant provisoire est lié) et l'a corrigé (`16b0cd3c1`, aucun noir en 16 500 images sur Mac). **Corrigé par 0630.**
2. **Tables de pools de textures réécrites pendant qu'une soumission en vol les lit, et cibles non écrites laissées sur la texture factice dans la même soumission.** Zelda est le seul des trois titres qui lit ces tables : 155 841 relectures d'ID réenregistrés, 999 d'ID retirés. Upstream `bd513eb4b`, issue #674 (« l'échantillonnage lit la texture factice et scintille »). **Corrigé par 0627**, avec le recyclage des copies de `2c6f42b27`.
3. **Pages invitées réécrites par le CPU sans être vues.** Une course dans le suivi d'écritures laissait une page « protégée » alors qu'elle était inscriptible, et la copie GPU d'une texture ou d'un tampon devenait périmée (upstream `d873b4eee`). **Corrigé par 0632.**
4. **Scène en 854x480 agrandie par un substitut spatial du réseau de mise à l'échelle du jeu.** L'aliasing des brins fins d'une image à l'autre suit cette résolution, et la résolution dynamique du jeu baisse quand le GPU dépasse son budget. Levier : moins de travail GPU (voir 0631). Le passage du substitut à un scaler temporel reste ouvert.
5. **Non porté, à vérifier :**
   - `ca0b68d5f` : `baseInstance` des dessins indirects remonté dans DRV0. 0066 ne réécrit que les sommets compilés sur l'appareil, et le journal ne montre aucun shader de conteneur ; les shaders mesh/task restent à vérifier.
   - `295327bf5` : textures libérées mais encore nommées par une table de pool.

   Les deux sont gros, et à évaluer sur une prochaine session avec ces lignes.

Vérification proposée : la même scène avec `S2A_RB_TEX3D_BRIDGE=0` puis `=1`, et `S2A_RB_POOL_COW=0` puis `=1`. Relever les lignes `RewindBox (patch 0630)`, `[RB-POOL-COW]` et le compteur d'incohérences de types.

## 3. Audit amont S2Arm et NoBC

**Amont.** 1 620 commits revus en six lots, et 49 retenus pour les défauts de la 855.

| Statut | Commits |
| --- | --- |
| Portés dans cette vague | `bd513eb4b` + partie de `2c6f42b27` (0627), `c4752f8eb` (0628), `9f1302b89` (0629, adapté), `16b0cd3c1` (0630), `d873b4eee` (0632), `f397ab9c9` (0633), `1ee7de252` (0635), `b54c89986` (0638) |
| Différés, avec raison | `a403e14cd` : renderer cadencé par la profondeur de sortie, sans période sautée. Même diagnostic que 0636, qui en garde une forme restreinte : remontée de la marge jusqu'à la profondeur de démarrage, plafonnée. Le port complet remplace la boucle du renderer autour de la garde audio propre à RewindBox (0088, 0106, 0564, 0565, 0571, 0603), donc à adapter. |
| | `f50f16488` : verrouillage des pools audio en mémoire. Coût en RAM non borné sur iPhone. |
| | `ca0b68d5f` (348 lignes), `295327bf5`, `2ee0918da` et `e2bb9905c`. |
| | `6ba6f4ba0` (quarantaine v3) : le réapprentissage pourrait déclencher un arrêt GPU de sécurité. |
| | Mélange programmable `e65d5eed0` / `59303a88a` : demande un changement du traducteur, donc une retraduction complète. |
| Déjà couverts dans RewindBox | Garde nil == nil du cache de vues (`abe8fe260`). Bloc de scratch : MKW n'a que 8 blocs de 32 Mo (`09edeb5ec` inutile ici). |

**NoBC.** 181 commits classés en huit lots : aucun ne corrige un défaut de la 855 tel quel.

| Commit | Verdict |
| --- | --- |
| 050 | Garde des formats couleur non rendables (SIGABRT préventif) : à porter. Plan prêt, non inclus dans cette vague. |
| 100 | Continuation sans barrière : port différé (gain de 0,1 à 0,4 ms, risque de fidélité). Son annexe propre à S2Arm est portée : 0631. |
| 023 | Port différé : empreinte du traducteur. |
| 113 | Rejeté. |
| Autres | Hors périmètre (formats d'autres titres, outils hors ligne, Vulkan/GL) ou déjà présents. |

## 4. Patches 0619-0638

Chaque interrupteur à `0` redonne le comportement de 0618. Aucune condition par titre, aucune baisse de résolution ou de fréquence. Le traducteur, le JIT et les autres moteurs ne changent pas. Détail dans le [registre](../../build-utils/s2arm/engine/README.md#0619-0638---contre-analyse-ipa-855-amont-s2arm-et-nobc-30-novembre).

| Patch | Effet | Interrupteur | Ligne à lire |
| --- | --- | --- | --- |
| 0619 | Voies de shaders : politique relue au démarrage, repos tant que le jeu dessine (≈ 20 %), bibliothèques en Nominal seulement | `S2A_RB_LANE_DUTY` | `[rb-bind-ahead] … xlate_held lane_held translate_only rest_ms` |
| 0620 | Budget gen0 du GC 32 Mio | `S2A_RB_GC_GEN0_MB` | `RewindBox (patch 0620)`, ligne GC .NET |
| 0621 | Working set Metal mesuré sur le ledger graphique | `S2A_RB_WS_GRAPHICS` | `[RB-MEM-GOV] … charge=graphics_ledger` |
| 0622 | Plancher des pools de snapshots (deux dernières images) | `S2A_RB_SNAP_FLOOR` | `[RB-SNAP-FLOOR]`, `[RB-MEM-CLASS] depth=` |
| 0623 | Passes d'orphelins improductives espacées | `S2A_RB_ORPHAN_BACKOFF` | `unreferenced-texture pass … skipped` |
| 0624 | Budget d'interpolation : coût conservé, attente doublée | `S2A_RB_FI_BACKOFF` | `[RB-FI-BUDGET] … streak=` |
| 0625 | Lien 30 Hz exact seulement si le jeu tient 30 | `S2A_RB_LINK30_HOLD` | `[rb-link] exact 30 Hz …` |
| 0626 | Rembourrage de sommet au préchauffage pour les lignes du joueur | `S2A_RB_WARM_PAD_ALL` | `[rb-prepare-known] failed=` |
| 0627 | Copie sur écriture des tables de pool, cibles rafraîchies | `S2A_RB_POOL_COW` | `[RB-POOL-COW]` |
| 0628 | Pas de verrou de fichier pour l'archive sur iOS (0xdead10cc) | `S2A_RB_ARCHIVE_NOLOCK` | — |
| 0629 | Tables de l'ancienne session vidées à l'arrêt | `S2A_RB_SESSION_TABLES` | — |
| 0630 | Emplacement 3D lu par une copie 3D de la texture 2D | `S2A_RB_TEX3D_BRIDGE` | `RewindBox (patch 0630): 3D slot …` |
| 0631 | Effacements en attente à travers les constantes poussées | `S2A_RB_LC_KEEP_PUSH` | `clears taken by a later pass … landed …` |
| 0632 | Page réclamée après l'attente d'un état occupé | aucun (correction de course) | — |
| 0633 | Tampon de travail du renderer audio verrouillé en mémoire | `S2A_RB_AUDIO_WIRE` | `[声] 渲染器工作缓冲 …` |
| 0634 | Lignes d'ordonnancement audio dans `host.log` | `S2A_RB_AUDIO_LOG` | `[S2A 声音]`, `[RB-AUDIO-SCHED]` |
| 0635 | Flush audout par l'anneau de restitution | aucun (correction de plantage) | — |
| 0636 | Marge de sortie audio remontée vers la profondeur de démarrage après un retard du renderer (une période de plus au milieu du créneau, sorties alimentées seulement, au plus 80 ms d'avance) | `S2A_RB_AUDIO_REFILL` | `[声] RewindBox (patch 0636)：… 补回深度 N 个周期`, `回调后最少在途`, `[RB-AUDIO-REFILL]` |
| 0637 | Silence de garde compté à part dans la ligne audio de 10 s | aucun (diagnostic) | `[声] … 守护静音 N 帧` |
| 0638 | Sorties du renderer : plus de réveil du gestionnaire audio à chaque bloc de 5 ms (amont `b54c89986`) | `S2A_RB_AUDIO_RENDERER_WAKE_GATE` | `[RB-AUDIO-WAKE]` |

Relecture indépendante :
- Deux relectures ont visé le lot, puis chaque défaut a été contre-vérifié à part. Neuf défauts sur 0619-0635 sont confirmés et corrigés dans leur patch : 0619, 0623, 0624, 0627 et 0630.
- Les plus lourds :
  - le réarmement anticipé de 0624 ne se déclenchait jamais ;
  - le coût d'interpolation de 0624 restait figé ;
  - 0630 réutilisait sa copie 3D pour une texture d'une autre forme, avec une copie GPU hors limites possible ;
  - un bloc d'arguments de 0627 pouvait relire l'ancienne table de pool, avec une texture fausse sur une image ;
  - le déclencheur de 0627 coupait le chemin rapide de 0433 jusqu'à 230 fois par image dans Zelda.
- Les défauts de 0630 et la relecture des blocs d'arguments existent aussi dans l'amont.

Contrôles faits ici :
- série 0001-0638 appliquée sur l'épingle : arbre identique à la branche de travail ;
- identifiants des lignes ajoutées déclarés avant usage dans l'unité aplatie de `nvn_mtl.m`, sans incohérence de branche du préprocesseur ;
- tests hôtes verts sous gcc 13 et clang 18 avec `-Werror` : `t_rb_promotion`, `t_rb_thermal_pacing`, `t_rb_working_set`, `t_rb_registration_plan`, `t_rb_spec_gate` et `t_gclimit` ;
- vérifications locales, non commitées, des nouvelles règles pures (`rb_lane_duty.h`, `rb_promotion_hold_step`) et du test amont `t_tex3d_bridge` (16/16).

Le C# touché (0633-0638) compile ici sans erreur en build managé .NET 10 (SDK 10.0.115) : `Ryujinx.Audio`, `Ryujinx.Audio.Backends.Apple`, `S2A.Services` et les tests amont `S2A.Services.Tests`. La compilation NativeAOT iOS et l'Objective-C ne se font qu'en CI. Moteur iPhoneOS compilé sur macOS 15 et 26 ; la version finale avec 0638 ([run 46401398217](https://github.com/TarbleFR/RewindBox/actions/runs/46401398217), framework sha256 `591cdd0d…`) est épinglée et livrée dans l'IPA privée 856 ([reçu](rewind856/delivery.json)).

0636 a été corrigé après une relecture indépendante : dans l'app, le compteur de crête de l'hôte ne transmettait pas la profondeur, et la reconstitution ne se déclenchait jamais. Un banc local, non commité, fait tourner le vrai `AudioProcessor.Wait` à travers la chaîne de l'hôte avec une sortie simulée :
- 11 périodes rendues en plus en 300 ms ;
- aucune quand la sortie alimentée ne joue pas, quand rien n'est rendu, ou avec l'interrupteur à 0 ;
- 16 au plus face à une sortie qui ne se remplit jamais ;
- aucun retard d'attente.

## 5. Plan de validation iPhone

Mêmes sauvegardes, téléphone refroidi (FE et la première session MKW de la 855 démarraient en Serious). Trois fenêtres appariées, interrupteur à 1 puis à 0 :

| Titre | À comparer |
| --- | --- |
| Zelda | Herbe à l'arrêt (A/B de 0630 et 0627) ; ligne GC .NET (collectes et pause par 10 s) ; `[rb-bind-ahead]` ; images ≥ 100 ms ; périodes audio perdues, `守护静音` et `回调后最少在途` par 10 s |
| MKW | `[RB-MEM-GOV]` (aucun CRITICAL avec plus de 768 Mio de marge) ; textures de profondeur créées par 300 images ; `[RB-FI-BUDGET]` ; images > 100 ms en course |
| Fire Emblem | Lignes `[S2A 声音]` / `[RB-AUDIO-SCHED]` (politique temps réel accordée ou non) ; silence réel, `守护静音` et périodes perdues par 10 s ; marge `回调后最少在途` après les retards (attendue autour de 2 400-2 900 trames, une période sous la cible de 3 072) et `补回深度` (A/B de `S2A_RB_AUDIO_REFILL` ; des périodes rendues en plus ne prouvent pas un retard) ; effacements tombés dans une passe à part par 300 images ; intervalles à l'écran > 1,5 maintien |

## 6. Limites

- Aucune mesure sur l'iPhone de cette série. Les effets chiffrés sont des estimations tirées d'une seule session non contrôlée par titre.
- La cause exacte du scintillement de Zelda et l'état temps réel du renderer audio de FE restent à confirmer par les lignes ci-dessus.
- Les leviers suivants sont documentés mais non portés : rejeu anticipé, chevauchement CPU/GPU (O1-O6 de l'analyse), uploads de changement de scène déplacés sur des images oisives.
- Côté audio, restent non portés : le cadencement complet par la profondeur (`a403e14cd`), l'horodatage natif des restitutions et un rappel de sortie natif que le GC n'arrête pas, et l'intervalle de travail audio du renderer.
- 0636 remonte la marge de sortie, et donc la latence, à leur valeur de démarrage après chaque retard : 64 ms en vol au lieu de 0-15 ms. Le gain sur les coupures reste à mesurer.
