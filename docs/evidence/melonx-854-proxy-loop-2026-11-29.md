# MeloNX · Hogwarts Legacy · IPA 854 — boucle mesure → correctif sur proxys hôtes (29 novembre 2026)

Base : IPA privée 854, PID 5211, moteur `fe002c79` (dylib `dc18b087…`). Code mesuré : amont MeloNX `13700519` +
`prepare_embedded.py` de `Claude` (la préparation complète depuis l'amont reproduit l'arbre candidat octet pour octet).
Hôte : Linux x86_64, 4 vCPU, .NET SDK 10.0.100. **Aucune mesure iPhone dans ce lot** ; les chiffres ci-dessous sont soit
ceux du journal 854 fournis par le mainteneur, soit des sorties de bancs/modèles hôtes (marquées *proxy*). Aucun FPS,
aucune fréquence et aucun watt A18 Pro n'en sont déduits.

## 1. Baseline 854 (journal, non apparié)

| Axe | Mesure | Valeur | Dénominateur / unité |
| --- | --- | --- | --- |
| E | FPS jeu moyen ; images présentées | 19,4 ; 3809 | secondes non pausées ; 203 s |
| E | intervalles >50 / >100 ms | 1784 (46,8 %) / 150 (44/min) | 3809 images ; 203 s |
| E | gaps p50 / p95 / p99 / max | 33 / 83 / 163 / 8226 ms | 3687 gaps échantillonnés |
| E | retards DSP ; périodes sautées ; famines | 1085 (7385 ms) ; 821 ; 272 (5178 ms ≈ 1530 ms/min) | session |
| F | état thermique | 21 nominal / 135 fair / 43 serious | 199 relevés |
| A | variantes prévues ; rejouées ; prêtes avant 1er draw | 3235 (735 progr.) ; 168 ; 114 | fin avant annulation |
| A | créations tardives ; dont prévues non construites | 238 (10867 ms) ; 222 | session |
| A | MSL→MTLLibrary | 2301 × 86,8 ms (max 4432,6) | stats MoltenVK |
| C | renderDrain ; gpuDispatch | 118342 ms (≈31 ms/image) ; 88781 ms (≈23 ms/image) | 45 fenêtres ≈235 s, inclusif |
| B | encodage VkCB→MTLCB | 33735 × 1,71 ms (≈8,9 CB et ≈15 ms/image) | stats MoltenVK |
| D | allocations managées ; pauses GC | ≈14,6 Go (≈62 Mo/s) ; ≈5207 ms | fenêtres, chargement inclus |
| D | gen0 ; gen1 | 132 (max 58,7 ms) ; 86 (max 134,9 ms) ; 35 pauses >33,3 ms | session |

## 2. Outils ajoutés

- `tools/melonx/replay_bench.py` + `replay_bench/ReplayBench.cs` : compile le `Ryujinx.Graphics.Vulkan` de deux arbres et
  pilote **le `PipelineVariantJournal` de production** (Offer, Pump, Completed, NoteLate, NoteReplayUsed, Summary) dans un
  modèle à événements discrets en temps virtuel : fil de rendu, un worker d'arrière-plan (facteur QoS `bg`), fil de
  demande, files du planificateur dans l'ordre de `TryTake` (demande, rafale 4:1 haute/prébuild, basse), bibliothèques
  Metal compilées une fois par programme et clé. Un seul thread de pool ; invariants : déterminisme (graine rejouée) et
  conservation (chaque état prévu est construit, refusé, ignoré, annulé, en vol ou encore prévu). Options *modèle seul* :
  `workers`, `boost`, `activeHigh`. Régime `calibrated` : sur le journal témoin, 121 prêts avant draw (854 : 114) et 219
  tardifs prévus (854 : 222).
- `tools/melonx/audio_cushion_sim.py` : `AudioProcessor.Wait` (périodes de 5 ms, saut Max/Target) et file
  `AVAudioPlayerNode`, sous blocages calibrés sur 854 (132 gen0, 86 gen1, 1085 retards). La décision `catch_up` est
  comparée à la méthode C# compilée.

Reçus compacts (sans journal privé) : [banc de rejeu 6 × 5 × 2](melonx-854-proxy-loop/replay-bench.json), [test A1](melonx-854-proxy-loop/replay-active-programs-checks.json), [test E2](melonx-854-proxy-loop/audio-catchup-bounds-checks.json).

## 3. Lots

### A1 — conservé : rejeu des programmes dessinés d'abord, rejeux utilisés recrédités (`adapt_replay_active_programs`)

Cause : l'ordre du rejeu est figé au chargement ; une création tardive d'un programme ne remonte pas ses autres états, et
le budget de 120 s compte aussi les rejeux qu'un draw a utilisés. Correctif : liste « active » prise avant la liste
classée (sauf si les rejeux coûtent ≥300 ms en moyenne : garde « worker lent ») ; crédit du temps d'un rejeu utilisé.
Clés, formats de cache, budgets mémoire, files et fairness inchangés.

*Proxy* — médiane [min–max], 5 graines, delta apparié :

| Régime | Blocage fil de rendu (ms) témoin → candidat | Δ apparié | Tardifs prévus | Prêts avant draw | Rejeu non utilisé (s) |
| --- | --- | --- | --- | --- | --- |
| calibrated `bg=3` | 8840 [6649–9979] → 7361 [5058–8221] | −1479 (−16,7 %) | 220 → 167 | 132 → 201 | 107,7 → 119,9 |
| cheap-worker `bg=1.5` | 7148 → 7120 | −210 | 214 → 178 | 208 → 225 | 110,7 → 119,9 |
| slow-worker `bg=8` | 12293 → 11977 | −1223 | 380 → 297 | 35 → 122 | 109,0 → 117,3 |
| late-cache `ready=90` | 10651 → 9071 | −1363 | 307 → 244 | 107 → 158 | 111,6 → 120,0 |
| scattered `corr=0` | 11367 → 9192 | −2052 | 360 → 231 | 72 → 192 | 110,9 → 119,9 |
| queued-warmups | 24843 → 23338 | −1512 | 377 → 249 | 36 → 152 | 110,6 → 120,3 |

Blocages >33,3 ms : −1 à −15 selon le régime ; >100 ms : −2 à +1, sauf `queued-warmups` +6 (régime peu réaliste : le
journal 854 n'a que 2 attentes d'une autre compilation). Coût : +8 à +11 s de rejeu spéculatif par session, toujours
≤ budget de 120 s. Sans la garde, `slow-worker` régressait (+7 %, graine 1, avant la garde). Test : `test/melonx_replay_active_programs_test.py`
(contrôle reconstruit par inversion, 3 graines, calibré −1479 ms, worker lent −804 ms).

Variantes évaluées (3 graines) : **A2 rejeux actifs en haute priorité — rejetée** (calibré 8023 vs 7361 ms ; lent 12553
vs 11440 ms). **Surcharge QoS du worker attendu** (borne haute, effet appareil) : 0 % calibré, −9 % lent — non
implémentée. **2 workers** : témoin −47 %, candidat −64 % du blocage calibré — levier le plus fort du modèle, mais la
concurrence CPU et la chauffe ne sont pas modélisées : expérience iPhone, pas un défaut.

Limite structurelle : chaque session recompile ≈2300 bibliothèques Metal depuis le MSL (le prototype d'archives binaires
ne l'évite pas) ; à mesurer sur appareil (deux sessions chaudes consécutives, taille de `Library/Caches/com.apple.metal`).

### E1 — rejeté : re-buffering après famine

*Proxy* : famines −29 à −44 % mais silence total **+5 à +7 %** et latence max 69–89 ms. Cause : après un blocage,
`AudioProcessor.Wait` saute les périodes manquantes (Max 5 / Target 3) et vide tout coussin hôte ; un coussin de
démarrage de 40 ms seul ne change rien.

### E2 — conservé : bornes de rattrapage DSP adaptatives (`adapt_audio_catchup_bounds`)

Chaque saut relève les deux bornes d'une période (au plus 10/8), 20 s sans saut les abaissent d'une période ; un titre sans
blocage reste à 5/3. Aucun rééchantillonnage, duplication, remplissage ni changement de cadence.

| *Proxy*, 5 graines | Famines/min | Silence ms/min | Périodes sautées | Latence p50 / max |
| --- | --- | --- | --- | --- |
| amont 5/3 | 28,7 [24–31] | 867 [709–1009] | 644 | 18,6 / 29 ms |
| fixe 10/6 | 12,1 | 405 | 284 | 33,4 / 52 ms |
| **adaptatif +5** | **9,5 [8–12]** | **347 [301–486]** (−60 %) | **239** (−63 %) | **39,8 / 53 ms** |
| titre calme (blocages ÷10), amont → adaptatif | 3,0 → 1,5 | 79 → 57 | 60 → 36 | 20 → 36 ms |

Le modèle sous-estime le taux réel (28,7 contre ≈80 famines/min) : il ne contient que les pauses GC et les retards de
réveil. Équivalence : `test/melonx_audio_catchup_bounds_test.py` exécute la méthode `CatchUp` compilée sur 20 000
entrées et exige les mêmes décisions et le même état que le modèle à chaque pas.

### B, C, D, F — statut argumenté

- **B** : `SynchronousQueueSubmits = false` est déjà actif (`MVKInitialization.cs`) : l'encodage MoltenVK (≈57,7 s)
  tourne sur la file GCD de MoltenVK, pas sur le fil de rendu. Aucune interaction des deux lots avec
  `adapt_descriptor_pool_*`, `adapt_cache_fence_efficiency`, `adapt_pipeline_warmup_parity`, `adapt_hogwarts_dma_copies`
  (clés, pools, fences, copies inchangés). Pas de temps GPU dans les extraits : la ligne `MeasureGpu` du journal est requise.
- **C** : fil de rendu ≈31 ms/image, fil GPU ≈23 ms/image ; le JIT n'est pas désigné par ces mesures. Pas de profil
  `[MeloNX:hot]` dans les extraits : non optimisé à l'aveugle.
- **D** : les « 293 MB encore alloués » sont `MTLDevice.currentAllocatedSize` du périphérique Metal système, partagé par
  tout le processus (Flutter/Impeller, drawables), lu avant sa libération (MoltenVK v1.4.2 `MVKDevice.mm` l. 3454,
  3733–3736) : pas une preuve de fuite du moteur. Les ≈62 Mo/s incluent chargement et compilations (614 : 7–20 MiB/s en
  régime établi) ; l'attribution exige les octets par sous-système des fenêtres core-performance.
- **F** : aucun gain thermique revendiqué ; A1 déplace des créations du fil de rendu (P-core, QoS interactive) vers le
  worker d'arrière-plan, E2 ne change pas le travail du DSP.

### Synthèse par axe

| Axe | Avant (journal 854) | Après (*proxy*, médiane [min–max], échantillons) | Statut |
| --- | --- | --- | --- |
| A shaders/PSO | 222 tardifs prévus, 10867 ms ; 114 prêts | calibré : tardifs prévus 220 → 167, blocage 8840 → 7361 ms [5058–8221] ; 5 graines × 6 régimes | conservé (A1), à valider iPhone |
| B GPU | encodage 15 ms/image (file MoltenVK) | levier « soumissions asynchrones » déjà actif ; pas de temps GPU | bloqué : temps GPU appareil |
| C CPU/runtime | rendu ≈31 ms/image, GPU ≈23 ms/image | A1 retire des créations du fil de rendu ; JIT non désigné | bloqué : profils `[MeloNX:hot]` |
| D RAM/GC | ≈62 Mo/s, 35 pauses >33,3 ms ; « 293 MB » | 293 MB = `currentAllocatedSize` processus (source MoltenVK) | audit fait ; attribution bloquée |
| E pacing/audio | 272 famines (≈1530 ms/min), 821 sautées | modèle : silence 867 → 347 ms/min [301–486], sautées 644 → 239, latence max 29 → 53 ms ; 5 graines | conservé (E2) ; E1 rejeté |
| F thermique | 43/199 relevés en serious | aucun gain revendiqué ; travail déplacé vers le worker d'arrière-plan | bloqué : mesure appareil |
| G stabilité | aucun VK_ERROR relevé (sous-ensemble) | conservation du journal vérifiée, fermeture (`Stop`) et formats inchangés ; build-smoke 46285921932 réussi (NativeAOT, ABI, sessions simulateur), cœur non épinglé | à valider iPhone + SSBU |

### Outillage de test : défaut préexistant (constaté en phase 1, corrigé en phase 2, §5.1)

Depuis `c500a6e9`, `adapt_restore_hogwarts_warmup` épingle ses fichiers dans `PREIMAGES` sans exposer `BASELINE` :
`melonx_adapter_control.later_sharing()` et `test/melonx_adapter_preimages.py` échouent donc pour tout adaptateur qui
le précède (vérifié sur `03143b8e`). Avec un alias local `BASELINE = PREIMAGES` (copie jetable, préparation identique),
sur la préparation finale contenant les deux lots : `melonx_variant_journal_capacity_test` (197 contrôles) et
`melonx_worker_library_share_test` (61) réussissent ; `melonx_variant_replay_all_test` et
`melonx_pipeline_variant_replay_test` échouent **à l'identique sur la préparation 854** (préexistant) ;
`melonx_setprogram_warmup_test` exige `Ryujinx.Library` (LibHac) et n'a pas été exécuté. L'alias est une entrée de
préparation : à joindre au prochain lot moteur (nouveau gel et build-smoke), pas après le build demandé ici.

## 4. Validation iPhone requise (aucune ici)

Même sauvegarde, réglages 854 (`occlusionQuerySync`, `relaxQueryFlushing`), mêmes caches (ne rien effacer), départ à
froid thermique (≥5 min au repos, nominal), luminosité fixe, Low Power Mode désactivé. Parcours : jardins 60 s,
extérieur dense 60 s, deux changements de zone, combat 60 s ; 3 fenêtres valides par version et scénario ; froid (premier
lancement après installation/redémarrage) et chaud (lancement suivant) séparés ; session longue 15–20 min pour la chauffe.
Outils : `frame_budget.py`, `frame_report.py`, `playability_verdict.py`, `memory_report.py --compare`,
`live_capture.py compare`, `stall_report.py`. Critères :

- A1 : ligne `Pipeline variants` — « planned not built yet » ↓ (≥25 %), « ready before their first draw » ↑,
  `LateMs` ↓, « Active programs », « used replays credited » présents, rejeu non utilisé ≤120 s, aucun échec de pipeline
  nouveau ; >100 ms par minute et p95/p99.
- E2 : famines/min et ms/min ↓ (≥40 %), périodes sautées ↓, ligne `audio catchUpBounds` ≤10/8, pas d'écho ni de
  dérive A/V (cinématique).
- D : octets par sous-système des fenêtres, `gcEvent`, `vulkanMemory sample` ; `currentAllocatedSize` avant démarrage et
  après fermeture.
- Expériences séparées : 2 workers (temps en serious, FPS à 15–20 min), surcharge QoS du worker attendu.
- Non-régression : Super Smash Bros. Ultimate (latence audio, saccades).

L'objectif jouable (25–30 FPS soutenus) reste **à confirmer sur iPhone** ; ces lots visent les gels de compilation et
la continuité audio, pas le débit par image.

## 5. Phase 2 — reprise depuis `e01545e6` (29 novembre 2026)

Données nouvelles du mainteneur (agrégats, portées inclusives qui se recouvrent) : `gpuWork` bindings 857,5 Mio /
4 232 263 appels, compute 723,4 / 185 603, texSync 523,7 / 188 814, arrayDelta 458,8 / 10 853, shader 247,9 / 1 022,
draw 80,8 / 56 754, dma 26,1 / 111 997, bufLoad 1,4 / 3 649 892 ; profils `[MeloNX:hot]` t=103/123/152 s (13 / 18,8 /
22,3 FPS : Render 178/122 → 131/169 → 39/261 actifs/attentes, GPU.MainThread 140/160 → 94/206 → 18/282 ; attentes dans
MeloNXCore et MoltenVK). Lots : `ac09fe2e` (allocations, outillage), `ba834246` (rejeu), `da6c1221` (deuxième worker),
`b12a041f` (audio). Reçus compacts : [synthèse des bancs](melonx-854-proxy-loop/phase2-summary.json) et un reçu par test
(dossier [melonx-854-proxy-loop](melonx-854-proxy-loop/)). Rien mesuré sur iPhone, aucune IPA lancée.

### 5.1 Outillage réparé (causes démontrées)

- `adapt_restore_hogwarts_warmup` : `BASELINE = PREIMAGES` (l'absence bloquait `later_sharing()` et le magasin de
  préimages pour tout adaptateur antérieur).
- `melonx_variant_replay_all_test` : l'égalité textuelle du `Pump` final, périmée depuis `adapt_replay_active_programs`,
  remplacée par l'invariant (borne `MaxReplaysPerSession` en vol compris).
- `melonx_pipeline_variant_replay_test` : préimage `adapt_draw_wait_lanes` du magasin et indentation tolérée.
- `melonx_display_native_test` : `adapt_streaming_memory`, appliqué après la garde de drain, réécrit sa paire 4 dans
  `EmbeddedMemory.cs` et lit `HostMemoryBudget.AvailableBytes` ; le test l'inverse d'abord et complète le stub
  (89 cas réussis, dont `secondCompileWorker`).
- Tests de rejeu : le sous-arbre copie les fichiers des adaptateurs ultérieurs qui partagent les leurs.

### 5.2 Allocations (priorité critique) — bancs sur le code de production

| Site | Témoin → candidat | Statut |
| --- | --- | --- |
| arrayDelta : instantanés des runs delta (`adapt_array_snapshot_classes`, tranches 8192 comptées par référence, ≤ 8 libres) | 3087–19 539 → 0–96 octets par passe sur 5 configurations (−96,9 à −100 %), consommateur 0 o, mêmes appels et contenus backend ; stress 2 M régions, 0 erreur | conservé |
| texture neuve, suivi mémoire (`adapt_tracking_delegates`) | 2975 → 2783 o par texture (−6,5 %) : fabrique de régions et délégué de handle créés une fois | conservé |
| bindings : commits stables et changement de handle (moteur réel) | 0 o par paire compute+graphique dans les deux arbres | rien à retirer |
| compute (≈ 4,1 Ko/appel), texSync | portées inclusives : arrayDelta et texSync y sont imbriqués ; octets **exclusifs** par portée absents des extraits | attribution requise |

Les instantanés retirés sont des objets de vie moyenne (tenus jusqu'à la consommation par le fil de rendu) : candidats
naturels aux promotions gen1 (86 gen1 pour 132 gen0 en 854). Effet sur la fréquence GC à mesurer sur iPhone.

### 5.3 Rejeu : contre-expertise (`adapt_replay_budget_accounting`)

- Budget total : **rejeté**. Une borne « tout le rejeu ≤ 50 % du temps » ne s'est déclenchée dans aucune des 30
  exécutions ; un rejeu utilisé remplace la compilation que son draw aurait faite sur le fil de rendu : l'énergie non
  utilisée reste bornée par `ReplayWorkBudgetMs`.
- Coût en vol : les rejeux en vol comptent au coût moyen des construits (dépassement du budget spéculatif supprimé).
- Warm-ups en file : tour de la file basse après `PrebuildBurst` = 2 rejeux (balayage 1–4). queued-warmups, médianes
  appariées, 5 graines : contre la phase 1 −13 blocages >100 ms, −12 >33 ms, −594 ms, −27 jointures, −61 s de rejeu
  non utilisé ; contre `fe002c79` **−7 blocages >100 ms (chaque graine −12 à −1 ; phase 1 : +6)**, −2470 ms. Les cinq
  régimes sans warm-up en file sont identiques par graine. Ordre vérifié sur la `WorkerQueue` de production.
- Structure sous verrou : `Offer` triait toute la liste prête à chaque programme (95 % du temps du journal sur l'hôte) :
  fusion ordonnée, 259 → 27 ms par session, p50 326 → 35 µs (banc complet, régime calibré, médiane de 5 graines), ordre
  identique (empreinte de planification) ; `Activate`
  (fil de rendu) lisait chaque `Record` (un défaut de cache par entrée) : appariement par cible, p95 de `NoteLate`
  74 → 48 µs (hôte, appels JIT exclus). Garde 300 ms (`CostlyReplayMs`) : jamais atteinte dans les régimes (≤ 252 ms
  de moyenne en worker lent) ; réveils : complétions, crédits, activations et résumé par minute relancent `Pump`.

### 5.4 Deuxième worker adaptatif (`adapt_adaptive_compile_worker`, **OFF par défaut**)

Option `secondCompileWorker` de `neostation_melonx_configure_graphics` (Hogwarts seul, identité réelle du contenu).
OFF : un worker, deux caches worker, ordre de file identique. ON : un second worker qui ne prend un job que s'il est
admis (suspendu en `serious`/`critical` ou sous 1 Gio de marge, repris après 60 s avec ≥ 1,5 Gio), si le premier est
occupé, si aucune compilation attendue ne tourne ni n'attend, et dès 8 jobs en file jusqu'à 2 ; arrêt avec la file ;
ligne `compileWorkers`. Modèle de contention (n compilations à 1/(1+c(n−1))), blocage du fil de rendu contre un
worker, calibré : c = 0 −47 % (+4 % de CPU de compilation), 0,3 −28 %, 0,6 −18 %, 1,0 +1 % (sans la règle de charge
+33 %), coûts plus dispersés −7 % (sans : +10 %), worker lent −1 % (sans : +7 %). La contention réelle de l'A18 Pro
(cœurs, `MTLCompilerService`) est inconnue : **à mesurer avant toute activation**. Comme les expériences d'occlusion à
leur première livraison, l'interrupteur n'est pas encore exposé dans l'écran Hogwarts de l'application : le pont Swift
transmet déjà la clé ; l'ajout du réglage (OFF) est l'étape suivante, avant l'essai iPhone.

### 5.5 GPU / MoltenVK : analyse, pas de changement

L'encodage asynchrone (33 735 × 1,71 ms ≈ 57,7 s, ≈ 15 ms/image) coûte du CPU et retarde le départ GPU. Le cœur
journalise déjà, toutes les 5 s, préparations draw/compute (pipelines, barrières, descripteurs), passes commencées et
reprises sur le même framebuffer, passes terminées par un dispatch, soumissions et leurs causes, attentes de fences ;
`RenderDetail` ajoute barrières différées, écritures de descripteurs et **temps GPU réel** (`MetalGpuTimer`,
`GPUStartTime`/`GPUEndTime` fusionnés), distinct du temps de soumission ; MoltenVK publie ses statistiques toutes les
300 images. Leviers déjà en place : états de pipeline partagés, écritures de descripteurs mémorisées (patch MoltenVK),
barrières en passe différées, soumissions strictes espacées de 4 ms, descripteurs de tableaux incrémentaux. Sans ces
lignes de la session 854 ni Metal ici (Linux), aucun gain d'encodage ne peut être classé : **données manquantes**
ci-dessous.

### 5.6 Persistance des bibliothèques Metal : audit (MoltenVK v1.4.2 + patch RewindBox)

- Chaîne : shader invité → cache disque Ryujinx (traduction et SPIR-V persistés) → MSL (SPIRV-Cross ; persisté
  **compressé** dans le `VkPipelineCache` avec la clé du module, la configuration et le résultat de conversion) →
  `MTLLibrary` (`newLibraryWithSource`, **jamais persistée** par MoltenVK) → état de pipeline.
- Patch RewindBox déjà actif : bibliothèques lues compilées au **premier usage** (et non au chargement), MSL référencé
  dans le fichier mappé, états de pipeline identiques partagés. Les 2301 compilations × 86,8 ms de 854 sont donc des
  premiers usages de la session.
- Mécanismes réels : `MTLBinaryArchive` conserve les binaires GPU des états de pipeline, pas l'étape MSL → AIR ;
  `MTLDynamicLibrary` sérialisable exige des sources de type bibliothèque dynamique (non produites par MoltenVK).
  Le seul réemploi inter-session de `newLibraryWithSource` est le **cache Metal du système**, opaque : le patch
  consigne 1,3–2,3 s pour charger tout le cache principal avec le cache Metal chaud (IPA 786) contre 49–169 s à froid
  (816–820) ; 86,8 ms de moyenne en 854 indiquent un cache système froid.
- Compatibilité : en-tête vendor/device + `pipelineCacheUUID` = révision MoltenVK + iOS majeur/mineur + familles GPU +
  arguments buffers : une mise à jour mineure d'iOS ou une autre révision MoltenVK invalide le MSL (reconverti depuis
  SPIR-V). Unicité : par `VkPipelineCache`, clé module + configuration ; les caches worker sont fusionnés dans le
  principal (bibliothèque compilée conservée).
- Mesure décisive : deux sessions consécutives sur la **même IPA installée** (lignes `RewindBox lazy cache libraries`
  et `mslCompile` nombre/moyenne/min). Aucun changement de code justifié avant elle.

### 5.7 Audio : latence ajoutée réduite (`adapt_audio_catchup_bounds` révisé, non encore livré)

Modèle étendu (blocages en rafales, part de chaque cause). La décroissance (5–20 s) ne change rien au rythme de 854
(≈ 1 GC/s garde les bornes hautes) ; retirer 95 % des réveils tardifs du DSP ne change presque rien ; −20 % de GC
réduit la famine de 18 % : la latence paie la couverture des pauses gen1 (48,9 ms). Correctif : seuil de saut
inchangé (jusqu'à 10 périodes, 50 ms), cible plafonnée à 6 (était 8) :

| Modèle (5 graines) | Famine ms/min témoin → v1 → v2 | Latence p50 v1 → v2 | p99 / max |
| --- | --- | --- | --- |
| indépendant | 867 → 347 → 416 | 39,8 → 32,6 ms | inchangés (≤ 52 ms) |
| rafales 70 % / 15 % | 988 → 430 → 517 | 40,4 → 33,6 ms | inchangés |
| rafales 85 % / 10 % | 988 → 382 → 457 | 40,3 → 32,0 ms | inchangés |

81 à 87 % du gain de famine conservés pour un tiers de latence ajoutée en moins ; tampon borné, cadence du DSP
inchangée (synchro A/V : à vérifier en cinématique).

### 5.8 Symboles et données manquantes (précis)

- Symboles exacts disponibles : artefact `15314729214` (run 46272589450, moteur `fe002c79`, expire le 27/02/2027),
  `Ryujinx.Library.symbols.txt.gz` du binaire MeloNXCore de l'IPA 854. MoltenVK reconstruit : artefact `14955866403`
  (run 45466266941, binaire `4887c9b7…`, expire le 24/12/2026) ; l'identité MoltenVK embarquée dans l'IPA 854 reste à
  lire dans son `MeloNX-native-identity.json`.
- **Non symbolisé** : les extraits ne donnent que des comptes par fil. Requis : les lignes brutes L4454–4460,
  L4525–4531 et L4871–4877 avec leurs paires `module+offset`. Aucun binaire différent ne sera utilisé.
- GPU : les lignes « Vulkan render stages », `RenderDetail` et temps GPU de toutes les fenêtres 854, les blocs de
  statistiques MoltenVK (encodage par command buffer, soumissions).
- Mémoire : octets exclusifs par portée `gpuWork`, gen0/gen1 par fenêtre après les lots.

### 5.9 Synthèse phase 2

| Axe | Avant (854 / phase 1) | Après (proxy hôte) | Statut |
| --- | --- | --- | --- |
| A shaders/PSO | queued-warmups +6 blocages >100 ms | −7 contre `fe002c79` (−13 contre phase 1) ; autres régimes identiques | conservé, à valider iPhone |
| A persistance | 2301 × 86,8 ms MSL → MTLLibrary | audit : seul le cache Metal système persiste ; compilation au premier usage déjà active | bloqué : 2 sessions même IPA |
| B GPU | encodage ≈ 15 ms/image | instrumentation existante recensée ; aucun levier classable | bloqué : lignes GPU 854 |
| C CPU/runtime | `Offer` 259 ms/session sous verrou | 27 ms ; `NoteLate` p95 −35 % | conservé |
| C 2e worker | 1 worker (6 cœurs) | modèle −47 % (c=0) à +1 % (c=1) | expérimental OFF |
| D allocations | arrayDelta 458,8 Mio | instantanés −96,9 à −100 % ; texture neuve −6,5 % | conservé, effet GC à mesurer |
| E audio | p50 39,8 ms (v1) | 32,6–33,6 ms, 81–87 % du gain gardé | conservé (v2) |
| F thermique | 43/199 relevés `serious` | admission thermique du 2e worker ; rien revendiqué | bloqué : appareil |
| G stabilité | — | arrêt du worker garé 1 ms, contrats 561 contrôles, 164 adaptateurs en ordre ; build-smoke [46298413800](https://github.com/TarbleFR/RewindBox/actions/runs/46298413800) réussi (NativeAOT, ABI exportée, deux sessions SVC invitées dans une app iOS ARM64 sur simulateur iOS 26.5, fermeture et support libéré ; binaires iOS arm64 `3821e2cd…` et simulateur `c73f8e83…`, artefact `15325661292`) | épinglé (`a6d6613b`) ; à valider iPhone + SSBU |

### 5.10 Validation iPhone (en plus du §4) et non-régression SSBU

- A/B `secondCompileWorker` OFF/ON, mêmes conditions : ligne `compileWorkers` (jobs, temps admis, suspensions),
  durée moyenne des rejeux (contention : +50 % ou plus avec deux workers ⇒ laisser OFF), temps en `serious`, FPS à
  15–20 min.
- Rejeu : ligne `Pipeline variants` (warm-ups joints, prêts avant draw) ; warm-ups en file seulement si le cache disque
  est froid.
- Audio : famines/min, latence (`audio` de `MeloNX-performance.log`), ligne `catchUpBounds` ≤ 10/6.
- Persistance : deux lancements consécutifs sans réinstaller.
- SSBU (non-régression) : le worker adaptatif ne s'applique pas (Hogwarts seul) ; le tour des warm-ups n'agit que si
  des warm-ups attendent derrière des rejeux ; un titre sans blocage garde les bornes audio 5/3 ; allocations : mêmes
  appels et contenus. À contrôler : famines et latence audio, blocages de compilation >100 ms, temps du premier
  lancement.

## 6. Phase 3 — IPA 855 : énergie par image et 30 FPS (29 novembre 2026)

Reprise depuis `017f3ca7`. Journaux privés (hors dépôt) : `MeloNX-performance`, `-core`, `-launch`, `-stderr`.
Trois sessions Hogwarts Legacy y sont isolées par PID : IPA 853 (4069, cœur `c45dfa2b`), **854** (5211, `dc18b087`),
**855** (1370, binaire `3821e2cd…`, source `e335f9f1`). **Aucune mesure iPhone du lot ci-dessous** : tout ce qui est
« vérifié » l'est par le code, la compilation et des bancs hôtes.

### 6.1 Ce que 854 et 855 permettent de dire

854 et 855 ne sont **pas un A/B** : 203 relevés contre 128, 854 part en `nominal` (`fair` à t=22, `serious` à t=172),
855 part déjà en `fair` (`serious` à t=124) ; trajets et durées diffèrent. Médianes des relevés par seconde :

| Régime | FPS | CPU processus | W CPU (dont cœurs P) | mJ CPU / image | Horloge moy. / cœurs P | Part sur cœurs P | Attente d'un cœur | Pages décompressées /s |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 854 menus (t=20–40) | 22,8 | 162 % | 1,25 (1,19) | 37 | 2,6 / 2,7 GHz | 72 % | 21 % | 165 |
| 854 jeu (t≥60) | 18,8 | 302 % | 1,10 (0,85) | 56 | 2,0 / 1,8 GHz | 48 % | 84 % | 3 910 |
| 855 menus (t=20–50) | 27,0 | 177 % | 1,00 (0,93) | 31 | 2,5 / 2,5 GHz | 69 % | 20 % | 181 |
| 855 jeu (t≥84) | 20,9 | 319 % | 1,12 (0,88) | 51 | 1,9 / 1,6 GHz | 50 % | 71 % | 3 955 |

Définitions vérifiées dans `MeloNXPerfJournal.swift` (`proc_pid_rusage`, `RUSAGE_INFO_V6`) :
- `hw`, premier champ : cycles ÷ temps CPU du processus, soit l'horloge **moyenne pondérée par le temps CPU, cœurs P
  et E confondus**, pas la fréquence instantanée des cœurs P (5ᵉ champ) ni E (6ᵉ). Une baisse de ce champ vient
  autant du glissement vers les cœurs E (3ᵉ champ) que d'une réduction de fréquence.
- `en` : watts du **travail CPU** du processus (tous cœurs / cœurs P). **L'énergie GPU n'y est pas.** Les mJ par
  image du tableau sont donc un proxy CPU (`en` ÷ FPS), pas des joules par image.
- `vm` : pages de 16 Kio décompressées, fautes, pageins ; `sw` : changements de contexte, appels système, réveils.
- Temps des phases et « GPU busy » : inclusifs et recouvrants ; « GPU busy » (13,6–19,6 ms/image, 32–39 %) est le
  temps entre `GPUStartTime` et `GPUEndTime`, pas le chemin critique de l'image.

Lecture : la puissance CPU reste ≈ 1,0–1,25 W des menus au jeu alors que le temps CPU triple à horloge plus basse.
Le jeu coûte ≈ 150–160 ms de temps CPU par image (319 % ÷ 20,9 FPS) : à puissance bornée, le débit s'achète en
temps CPU par image et en attentes supprimées, pas en fréquence.

### 6.2 Où va une image (855, fenêtres de 5 s en jeu, t=84–151)

| Mesure par image | Valeur | Source |
| --- | --- | --- |
| Fil de rendu hôte occupé | 30–33 ms (63 %) | `LogRenderWork` |
| dont descripteurs des draws / des dispatchs | 10,6 ms / 3,1–3,3 ms (45–70 k descripteurs, ≈ 2 850 sets) | `Vulkan render stages` |
| dont soumissions | ≈ 4,9 ms (médiane 7,1 soumissions : sync stricte ≈ 4, pour un lecteur en attente 0,6, présentation 1) | idem |
| Passes de rendu / reprises du même framebuffer | 78–83 / 14–21 | idem |
| **Attente d'un sync hôte par les fils invités** | **médiane 12,7 ms** (quartiles 10,6–15,3 ; 19 fenêtres) ; 854 : 13,3 (10,7–15,1 ; 32 fenêtres) ; 853 : 8,1 (6,7–13,5 ; 37 fenêtres) ; menus : < 1 | `sync waits` |
| GPU occupé | 13,6–19,6 ms | `GPU busy` |
| Pauses GC éphémères | 40–108 ms toutes les 2–3 s | `gcPause` |

Profil chaud symbolisé de 855 (t=102, 300 échantillons, symboles exacts de l'artefact 15325661292) : le fil
`<RenderThread_1>` du jeu passe 16 % du temps dans `MultiFenceHolder.WaitForFencesImpl` (≈ 7 ms/image), 40 % de
son temps d'exécution dans le noyau ; le fil de rendu hôte tourne 49 % du temps, attend le verrou de création de
pipeline 19 % (profil pris en phase lente, biaisé) et une fence 12 % ; le fil GPU tourne 36 %, attend le fil de
rendu 37 %, n'a rien à faire 25 %. **Aucun étage n'est saturé** : le débit est borné par des chaînes d'attentes.

Chaîne de l'attente côté jeu (instantanés de gel symbolisés) : lecture mémoire suivie → `RegionHandle.Signal` →
`BufferModifiedRangeList.WaitForAndFlushRanges` → `SyncManager.Wait`. Le tampon est la destination de la relecture
d'exposition du jeu (16 octets, `R32G32B32A32Float` 1×1, une par image), copiée sur le GPU depuis
`adapt_hogwarts_dma_copies`. Pour une image sur deux à deux sur trois, le tampon de commandes de la copie n'est même
pas encore soumis quand le jeu lit (soumissions « sync wait » : médiane 0,62 par image en 855, 0,56 en 854, 0,43 en
853, pour une relecture par image). Fenêtres « en jeu » : au moins 30 images et 10 soumissions de ce type.

### 6.3 Cause retenue et lot livré : `adapt_readback_fence_queue`

Sur la console, la fence posée après la copie se signale quand le GPU l'a exécutée, et le jeu l'interroge avant de
lire (`FRHIGPUTextureReadback` d'Unreal : `IsReady`, `Lock`, puis copie suivante). Ici l'incrément du syncpoint est
publié dès que le fil GPU l'a traité : le test réussit trop tôt et la lecture bloque le fil de rendu du jeu jusqu'à
la fin du travail GPU de l'image.

Changement (politique Hogwarts existante, option `readBackFences`, **vraie par défaut**, `false` rétablit l'état
antérieur et sert de référence sur le même binaire) :
- l'incrément qui suit la relecture rejoint la file des incréments (`QueueSyncpointBehindReports`) et n'est publié
  qu'une fois le sync hôte de la copie signalé, **demandé sans attendre** (`IRenderer.IsSyncSignaled` →
  `SyncManager.IsSignaled`, essai du verrou au lieu d'attente active, au plus toutes les 0,1 ms) ;
- borne inchangée de 50 ms, puis publication comme avant ; ordre des incréments et rapports avant incrément
  inchangés ; tout vidage (attente côté GPU, rapport remplacé, canal retiré, arrêt) publie sans attendre ;
- **repli automatique** : 8 publications de suite par l'âge coupent le mécanisme pendant 30 s (une ligne de journal
  à chaque fois), puis il est réessayé : un passage difficile ne le coupe pas pour la session ;
- **le compositeur garde son instant** : le fence de présentation est sur le même compteur, donc derrière la
  relecture. Les incréments que la file aurait déjà publiés sont comptés tout de suite pour les attentes de l'hôte
  (`RegisterHostCallbackOnSyncpoint`, `WaitOnSyncpointForHost`), que `SurfaceFlinger` utilise pour le fence d'image
  et pour l'acquisition faite par `Window.Present` sur le fil GPU ; seul le jeu voit l'incrément à sa publication.

Contre-expertise du lot pendant son écriture (trois défauts corrigés avant livraison, un quatrième après sa première
compilation standard) :
1. première version : le fence de présentation attendait aussi la fin de la copie — présentation et libération
   du tampon d'image retardées de la latence GPU, ce qui annulait le gain dans un pipeline borné par ses latences ;
2. vue « hôte » ajoutée pour le rappel d'image seul : `Window.Present` attend ce même fence de façon bloquante sur
   le fil GPU, qui est le seul à publier — 3 s de gel par image, évités par `WaitOnSyncpointForHost` ;
3. une réponse « signalé » n'était pas mémorisée entre deux interrogations rapprochées (publication retardée d'un tour) ;
4. `CallHostWaiters` sortait sans verrou quand aucun rappel hôte n'était inscrit : un rappel d'image inscrit pendant
   un incrément concurrent pouvait être perdu jusqu'à l'incrément suivant (une image de retard). Sonde de
   concurrence sur l'assemblage GPU préparé : 125 rappels perdus sur 200 000 avant correction, 0 sur 200 000 après ;
   le test en fait 50 000 (≈ 31 pertes attendues avec le défaut). Corrigé avant tout IPA ; la ligne G ci-dessous
   donne la compilation standard de la version corrigée.

Vérifié sur l'hôte (`test/melonx_readback_fence_queue_test.py`, reçu
[readback-fence-queue-checks.json](melonx-854-proxy-loop/readback-fence-queue-checks.json), préparation finale
prouvée égale au contrôle plus l'adaptateur) :
- file : 21 scénarios, 159 contrôles sur les régions compilées de `GpuContext`, `CounterCache`, `GPFifo`,
  `ThreedClass` (ordre, rapports, borne d'âge, repli, vidages, soumission bornée à 4 ms, vue hôte, journal) et sur
  les deux blocs écrits dans `SurfaceFlinger.cs` ;
- gestionnaire : 19 contrôles sur le vrai `SynchronizationManager` de l'assemblage GPU préparé (vues hôte et invité,
  aucun rappel hôte perdu sur 50 000 inscriptions concurrentes d'un incrément) ;
- fences : 45 contrôles sur un **périphérique Vulkan réel** (llvmpipe) avec l'assemblage Vulkan préparé — fence non
  soumise, signalée, tenue par un lecteur (réponse immédiate, jamais d'attente), consommée ; ≈ 125–170 ns par
  question sur l'hôte ;
- 17 contrôles de source ; `test/melonx_display_native_test.py` 90 cas (option) ; contrat 561 contrôles, 165
  adaptateurs en ordre ; `test/melonx_readback_receivers_test.py` 55 contrôles (corrigé : il appliquait les
  adaptateurs ultérieurs sur un arbre partiel).

Compilation standard du cœur : build-smoke [46315399219](https://github.com/TarbleFR/RewindBox/actions/runs/46315399219)
réussi sur `971399db` (fusion de `ee0360e5`) : contrat et entrées vérifiés, NativeAOT iOS et simulateur, ABI
exportée, deux sessions SVC invitées dans une app iOS ARM64 (simulateur iOS 26.5), fermeture et support libéré ;
artefact `15331104133` (`fac994e8…`), binaire iOS arm64 `e7cfaef7…`, simulateur `0159ae9b…`. La carte des
symboles de l'artefact contient le nouveau code, y compris la partie HLE que Linux ne compile pas
(`SurfaceFlinger.WaitFrameFence`, `SynchronizationManager.RegisterHostCallbackOnSyncpoint`,
`SyncManager.IsSignaled`, `FenceHolder.IsSignaledNoWait`). Tests des adaptateurs antérieurs qui partagent un
fichier avec le lot, avant et après : voir §6.6.

**G — candidat de la phase 3** : build-smoke
[46367413965](https://github.com/TarbleFR/RewindBox/actions/runs/46367413965) réussi sur `1621cc90` (les deux lots et
la correction de la course, §6.3 point 4) : mêmes étapes (NativeAOT iOS et simulateur, ABI exportée, deux sessions
SVC invitées dans une app iOS ARM64 sur simulateur iOS 26.5, fermeture et support libéré) ; artefact `15354260158`
(`b933dc21…`), binaire iOS arm64 `bf244dc5…` (39 310 840 octets), simulateur `ba984f0c…` ; les symboles des deux lots
y sont (`CallHostWaiters`, `ReleaseQueuedSyncpointsToHost`, `TextureGroup.NoteGpuThreadFlush`, …). Le build
46315399219 (premier lot seul) est remplacé par celui-ci. Non épinglé : le pin reste `e335f9f1` (IPA 855).

Coût ajouté, à surveiller : tant qu'un incrément attend sa relecture (de l'ordre du temps GPU de l'image), le fil
GPU inactif se réveille toutes les 1 ms au lieu d'attendre jusqu'à 8 ms (règle existante de la file), soit jusqu'à
≈ 15 réveils de plus par image ; chaque passage interroge la fence au plus toutes les 0,1 ms (≈ 125–170 ns par
question sur l'hôte). Estimation hôte : moins de 1 % d'un cœur ; sur l'appareil, le comparer au champ `sw` (réveils
et changements de contexte par seconde) entre les deux réglages de `readBackFences`.

**Non vérifié, à mesurer** : que le jeu interroge bien son fence sans bloquer dessus (indice : dans plus d'une
image sur deux, sa lecture arrive avant même la soumission du tampon de commandes de la copie, donc juste après le
traitement de l'incrément), l'effet sur les FPS, la latence et l'exposition. Attendu si l'hypothèse tient : « sync waits » et soumissions « sync wait » proches de 0 en jeu,
relectures une image sur deux quand l'hôte a plus d'une image de retard, ≈ 7 ms de blocage en moins par image
sur le fil de rendu du jeu (16 % du temps au profil chaud) et une partie des ≈ 13 ms d'attente cumulée. Si le jeu bloque sur son fence : effet neutre (même attente, déplacée).

### 6.4 Leviers classés (preuve, impact, vérifiabilité sans appareil)

| Levier | Preuve | Décision |
| --- | --- | --- |
| Fence de relecture fidèle au matériel | médiane 13 ms/image d'attente cumulée, 3 sessions, chaîne d'appels symbolisée | **livré** (§6.3) |
| Réutiliser les sets de descripteurs identiques (≈ 14 ms/image de fil de rendu) | volume mesuré ; taux de répétition inconnu | non livré : il faut un compteur de répétition sur appareil |
| Références des tableaux de textures (2,7 ms/image) | déjà une passe par tableau et par tampon de commandes | rien à retirer sans réduire les soumissions |
| Espacement des syncs strictes (≈ 4 soumissions/image) | coût connu, effet sur la latence GPU inconnu | réglage à faire sur appareil |
| Régime lent 855 (t≈90–123 : une lecture de texture synchrone par image, 7–10 ms au fil de rendu, 11–18 ms d'attente du fil GPU) | fenêtres core-performance : 138–272 `texFlushAction` pour 1 074–1 816 ms par fenêtre, dans la portée `dma` ; lectures source et écritures destination lentes inchangées | **instrumenté** (§6.7) : l'accès DMA et la texture en cause seront nommés à la prochaine session |
| Pauses GC 40–108 ms | journal `gcPause` | réglages déjà faits (phases 1–2) ; durée non décomposée |
| Verrou noyau HLE, `Thread.Yield`, 26–36 k changements de contexte/s | profil chaud | aucun banc hôte représentatif |
| Pression mémoire (4,3–4,75 Go, 6–10 % libres, ≈ 61 Mio/s décompressés) | `vm`, inventaire mémoire | coût réel (CPU noyau hors comptage du processus) non mesurable ici |
| Descripteurs dynamiques | — | écarté : invaliderait les caches de pipelines |

Coût de l'instrumentation : lignes toutes les 5 s et profils chauds déclenchés seulement sous 26 FPS ; aucune
mesure n'en isole le coût, estimé faible (horodatages par draw ≈ 1 % d'un cœur).

### 6.5 Validation iPhone comparative

Même sauvegarde, même trajet (jardins et espace ouvert), mêmes réglages, caches conservés, luminosité et charge
identiques, appareil refroidi jusqu'à `nominal` avant chaque passe.
1. **Référence et candidat sur le même binaire** : `readBackFences` à `false` puis à `true` (défaut), sinon IPA 855
   contre la suivante.
2. Trois fenêtres comparables par passe : t=2–5 min (à froid, compilations), 14–17 min et 29–32 min (à chaud).
3. Relever par fenêtre : FPS médian et p10, intervalles >50 ms et >100 ms, `sync waits` et soumissions « sync wait »
   par image, `texFlushAction` et `syncInvoke` des fenêtres core-performance (un régime lent plus fréquent avec
   `readBackFences` serait une interaction à retirer), lignes « GPU-thread texture flush # » et compte
   « GPU-thread texture flushes » de la ligne DMA, ligne `Queued syncpoints` (« behind a read-back … published once it completed », « by age »,
   « stood down N »), `gpuFifoWait`, `en` ÷ FPS (proxy CPU), temps avant `fair` et `serious`, empreinte et pages
   décompressées.
4. Énergie complète (GPU inclus) : niveau de batterie sur 30 min à luminosité fixe, ou Instruments « Energy Log » ;
   le journal ne donne pas de joules par image.
5. Réfuté, et l'option remise à `false` : FPS inchangés avec `gpuFifoWait` en hausse, « by age » fréquent ou
   replis répétés, exposition visiblement en retard, latence d'entrée accrue.

### 6.6 Non-régression des tests voisins (hôte)

Les 49 tests des adaptateurs antérieurs qui partagent un fichier avec `adapt_readback_fence_queue` ont été lancés
avant (arbre de `017f3ca7` sur sa préparation) et après (arbre courant sur la préparation finale), avec le même
SDK. Résultat identique pour 46 : 10 réussissent, 36 échouent de la même façon avant et après (paquet LibHac
privé introuvable sous Linux, jetons de dérive de cœurs antérieurs, `Ryujinx.Library` non compilable ici).
Trois différences, expliquées :
- `test/melonx_occupied_readback_buffers_test.py` et `test/melonx_readback_receivers_test.py` comparaient
  `DmaClass.cs` final au seul résultat de leur adaptateur ; ils réappliquent maintenant les adaptateurs ultérieurs
  avec `apply_present` (corrigés : 44 et 53 contrôles avant, 46 et 56 avec les deux lots) ;
- `test/melonx_synced_buffer_reads_test.py` (58 → 57) et `test/melonx_render_thread_compile_relief_test.py` (38 → 37)
  sautent, par construction, la comparaison d'un fichier qu'un adaptateur ultérieur modifie (`IRenderer.cs`,
  `VulkanRenderer.cs`) ; la liaison de ces fichiers passe par `control_source` du nouvel adaptateur et le contrat.

### 6.7 Lot 2 : attribution des vidages de texture attendus par le fil GPU (`adapt_gpu_flush_attribution`)

Le régime lent de 855 (t≈90–123) tient en une ligne des fenêtres core-performance : 138–272 `texFlushAction` pour
1 074–1 816 ms par fenêtre, contenus dans la portée `dma`, et autant d'attentes du fil GPU sur le fil de rendu
(`syncInvoke` 66–136, 1 073–1 787 ms) ; les autres fenêtres de jeu ont 90–160 actions pour 1–108 ms. Une copie DMA
touche, environ une fois par image, une mémoire couverte par une texture modifiée par le GPU ; le fil GPU attend
alors sa relecture après la fin du travail GPU (≈ 13 ms). 854 en montre une fenêtre (15:42:31). Les compteurs DMA
existants ne disent pas laquelle : lectures source et écritures destination lentes figées (1 et 2 pour la session),
et la lecture suivie de la destination imposée par la politique Hogwarts, l'écriture directe à disposition
identique, les copies linéaires et le remplissage ne sont pas chronométrés.

Changement (diagnostic seul, tous titres, aucun comportement modifié) :
- `TextureGroup.FlushAction` sur le fil GPU est chronométré (compte, durée totale, plus longue) et ses 8 premières
  formes distinctes sont écrites une fois chacune : accès DMA en cause, format, cible, dimensions, disposition,
  taille, décalage et taille de l'accès, cible de relecture ou non ;
- `DmaClass` nomme l'accès avant chaque accès suivi d'une copie (lecture source, lecture destination, écritures
  destination, copies linéaires, remplissage, sinon « DMA (other) ») sur une variable propre au fil ; `LaunchDma`
  l'efface après chaque copie, y compris en cas d'exception ;
- la lecture de destination est chronométrée comme la lecture source (> 2 ms : `slowDestinationReads`) ; la ligne
  DMA gagne ce compte et « GPU-thread texture flushes N (ms, max ms) » ; `tools/melonx/frame_report.py` liste les
  nouvelles lignes avec les attributions DMA.
Coût : une écriture d'entier propre au fil par groupe d'accès (≈ 12 000 copies/s en jeu) et deux horodatages par
vidage sur le fil GPU (rare) ; 8 lignes au plus par session.

Vérifié sur l'hôte (`test/melonx_gpu_flush_attribution_test.py`, reçu
[gpu-flush-attribution-checks.json](melonx-854-proxy-loop/gpu-flush-attribution-checks.json)) : 14 contrôles de
structure sur les fichiers finaux (chaque accès suivi nommé, effacement en `finally`, chronométrage sur le fil GPU
seulement et après le compte des relectures, ligne de synthèse), 29 contrôles de l'assemblage GPU préparé par
réflexion (noms, budget de 8 signatures, compteurs exacts sous concurrence, site propre au fil). Les tests des
quatre adaptateurs antérieurs qui partagent `DmaClass.cs` donnent le même résultat avant et après (trois réussissent,
trois échouent comme avant sur des jetons de dérive de cœurs antérieurs). Rien n'est
optimisé ici : la correction (copie côté GPU pour l'accès en cause, ou texture tenue hors du chemin invité) se
choisira sur les lignes de la prochaine session.


## 7. Phase 4 — IPA 856 : contre-analyse, lot 1 retiré, attente des fils du jeu attribuée (30 novembre 2026)

Journaux privés (hors dépôt) de l'IPA 856, session Hogwarts Legacy PID 4389 (cœur `bf244dc5`, source `1621cc90`,
156 s, fin en arrière-plan) ; comparaison avec 855 (PID 1370) sur les fenêtres de jeu (≥ 30 images par 5 s). Comme
en § 6.1, deux sessions **non appariées** (trajets, durées et état thermique différents) : seuls les écarts nets et
les mécanismes établis par le code sont retenus. **Aucune mesure iPhone des changements ci-dessous.**

### 7.1 Ce que dit 856

| Mesure (fenêtres de jeu) | 855 | 856 | Source |
| --- | --- | --- | --- |
| FPS médian par fenêtre (p25) | 20,3 (17,2), 25 fenêtres | 20,5 (16,6), 32 fenêtres | `Vulkan render stages` |
| Attente d'un sync hôte par les fils du jeu, ms/image | 12,1 | 8,9 | idem (`sync waits`) |
| Soumissions « sync wait » / toutes soumissions, par image | 0,50 / 6,48 | 0,29 / 6,96 | idem |
| Syncs hôtes strictes par 5 s (dont « queued syncpoints ») | 335 (92) | 413 (163) | `NoteHostSync` |
| `gpuFifoWait` médian par fenêtre (fil GPU inactif) | 2 590 ms | 2 952 ms | core-performance |

Critère de réfutation enregistré au § 6.5 point 5 (« FPS inchangés avec `gpuFifoWait` en hausse ») : **rempli**.
Le lot 1 a retiré ≈ 3 ms/image d'attente hôte sans déplacer les FPS (vraisemblablement reportée sur l'attente du
syncpoint par le jeu, le cas prévu au § 6.3 ; 856 ne le mesure pas directement), au prix de ≈ 0,5 soumission de plus
par image et des réveils du fil GPU toutes les 1 ms. Le lot 2 (§ 6.7) a fonctionné : 67 vidages de texture attendus par le fil GPU pour 250 ms
sur toute la session ; le régime lent de 855 ne s'est pas reproduit (`texFlushAction` 2–205 ms par fenêtre).

Où va une image (856, profils chauds symbolisés avec la carte de l'artefact `15354260158`, 3 profils lents de 300
échantillons ; fenêtres de 5 s) :
- **Aucun étage hôte n'est saturé ; ils attendent le jeu.** `GPU.MainThread` passe 55–60 % des échantillons dans
  `GPFifoDevice.WaitForCommands` (rien à traiter), le fil de rendu 46 % inactif ; GPU occupé 17,6–24,8 ms par
  image (38–51 %). Les fils du jeu attendent surtout l'ordonnanceur invité (`AdaptiveSpinEvent.Wait`), et
  `<RenderThread_1>` 13 % de son temps dans `MultiFenceHolder.WaitForFencesImpl` (attente GPU avant une relecture).
- Fil de rendu (480 échantillons en cours d'exécution) : descripteurs 21 % (`UpdateAndBindDescriptorSets`, dont
  tableaux de textures 12 %), location/libération des tampons de commandes 15 % (`FreeConsumed` 11 %), ajout des
  références des tableaux 7 %, barrières des tableaux ≈ 6 %. Un raccourcissement de ce fil n'augmente les FPS que s'il
  raccourcit la chaîne d'attente du jeu ; il n'est pas le goulot.
- Présentations en jeu (t ≥ 55 s, 1 791 intervalles) : 33 ms 35,6 %, 50 ms 31,2 %, 67 ms 14,2 %, 83 ms 3,5 %,
  ≥ 100 ms 2,4 % : l'instabilité ressentie est cette alternance, au rythme des attentes ci-dessus.
- Thermique `fair` dès t = 47 s ; cœurs P à 1,6–2,2 GHz (3,1–3,3 au départ) ; attente d'un cœur 50–315 % du temps
  CPU ; CPU 250–340 %, 1,0–1,6 W (CPU seul). Mémoire : empreinte 4,5–4,8 Go (interne 1,35 Go, graphique 1,26 Go,
  5,06 Go de pages compressées à t = 150 s), 4–9 % de mémoire appareil disponible, 2 000–15 000 pages décompressées
  par seconde ; arène JIT 640 Mio utilisés ; tas managé ≈ 0,9 Go dont 0,19–0,25 Go libres dans le LOH ; mémoire Vulkan
  54 → 809 Mio.
- Gels : 4,95 s sans image au chargement (t = 14–21 s ; quatre fils du jeu se passent la main à 105 000 changements
  de contexte et 690 000 appels système par seconde, 2,9 W) ; 2,0 s au changement de zone (t ≈ 52 s, +750 Mo
  d'empreinte) ; en jeu, pauses GC et compilations (ci-dessous).
- Pipelines : 21 compilations worker en 14,1 s (20 « compilées à nouveau »), 6 sur le fil de rendu en 2,0 s
  (5 à nouveau) ; 29 créations tardives en 2,5 s, dont 26 états prévus pas encore construits ; 1 397 rejeux
  construits (1 009 ms de compilation, 233,6 s d'attente en file), 1 100 restés prévus, retenus pour mémoire
  (appareil ≤ 8 %) dès t ≈ 60 s ; seules 4 créations tardives ont suivi : ce verrou n'explique pas les saccades.

### 7.2 GC : le budget gen0 retombe à 16 Mio après chaque gen1 (mécanisme établi, non corrigeable par réglage)

856 journalise 25 pauses éphémères (gen1 : 68–122 ms ; gen0 : 24–46 ms) et 12 GC de fond (pauses finales jusqu'à
46 ms) : une saccade toutes les 3–5 s environ. Motif constant : 0,3–2 s après **chaque** gen1, une gen0 à
16,0 Mio seulement (8 occurrences journalisées). Lecture de `gc.cpp` v10.0.0 (empreinte `4d92ead4…`, celle épinglée
par `nativeaot-gc-rebuild.json`) :
- après une collection gen1 ou gen2, `compute_new_dynamic_data` passe le budget gen0 par `joined_youngest_desired` ;
  dès que la charge mémoire **de l'appareil** (iOS : `kern.memorystatus_level`) atteint `MAX_ALLOWED_MEM_LOAD`
  = 85 % (constante), `trim_youngest_desired` borne ce budget à `max(mem_one_percent, 16 Mio)`, où
  `mem_one_percent` = mémoire physique / 100 / nombre de cœurs en GC station (7,99 Go / 100 / 6 ≈ 13,3 Mo) :
  16 Mio au lieu des 64 Mio de `DOTNET_GCgen0size` ; la gen0 suivante, déclenchée par le budget, le rétablit ;
- `init_static_data` fixe le budget gen1 maximal à 6 Mio quand le GC concurrent est actif (GC station) : avec
  2–13 Mio promus par gen0, une gen1 suit une ou deux gen0, et chaque gen1 promeut 15–62 Mio vers gen2.
Aucun réglage ne change ces deux bornes (`GCgen1MaxBudget` ne peut que les réduire ; `HighMemoryPercent` ne touche
pas la constante 85). `GCTotalPhysicalMemory` ferait calculer la charge sur le processus mais impose aussi une limite
dure du tas à 75 % et change les décisions de décommission : écarté sans essai A/B sur l'appareil. Le GC recompilé
(`nativeaot-gc-rebuild.json`) reste retiré (morts silencieuses de l'IPA 662). Leviers restants : moins d'objets à
vie moyenne (promus) et moins d'allocations par image — à mesurer, pas à supposer.

### 7.3 Changements de la phase 4

**A — Lot 1 retiré (`adapt_readback_fence_queue`, commit `c545d28f`).** Adaptateur, tests et option supprimés ; l'ordre et la
préparation comptent 165 adaptateurs (166 avec C). La clé `readBackFences` reste acceptée (booléen, sans effet) pour qu'une
configuration qui la nomme se charge toujours. Preuve hôte : les dix fichiers que le lot modifiait reviennent
**octet pour octet** aux pré-images qu'il épinglait (`GpuContext`, `IRenderer`, `ThreadedRenderer`,
`VulkanRenderer`, `SyncManager`, `MultiFenceHolder`, `FenceHolder`, `Library`, `SynchronizationManager`,
`SurfaceFlinger`) ; `DmaClass.cs` porte seulement le lot 2. Attendu sur l'appareil : soumissions ≈ 6,5 par image et
« queued syncpoints » strictes ≈ 90 par 5 s comme en 855, plus de réveil du fil GPU toutes les 1 ms ; attente hôte
des fils du jeu revenue vers ≈ 12 ms/image **sans perte de FPS** (856 l'a montré : ces 3 ms ne bornaient pas l'image).

**B — Lot 2 conservé et corrigé (`adapt_gpu_flush_attribution`).** Rebasé sur `DmaClass.cs` tel que le laissent
les adaptateurs précédents (la pré-image qu'avait le lot 1) ; la taille d'accès est écrite signée : la ligne
« size 18446744073709551104 » de 856 (écriture DMA à +1024 d'une texture de 512 octets) se lit désormais « -512 »,
un voisin de la texture dans la même page suivie.

**C — Nouveau : attribution des attentes avant relecture (`adapt_guest_flush_wait_attribution`, tous titres,
diagnostic seul ; commits `2d3c65b2` et `e1cc3485`).** `Buffer.ExternalFlush` aligne l'accès sur la page suivie (16 Kio sur iPhone) avant de chercher
les plages modifiées par le GPU : un accès à des octets que le GPU n'a jamais écrits attend le GPU dès qu'une plage
modifiée partage sa page. Désormais : l'accès tel que le suivi le donne est noté pour le fil ; l'attente
(`WaitSync`) de `BufferModifiedRangeList.WaitForAndFlushRanges` et celle de `TextureGroupHandle.Sync` sont
chronométrées et attribuées (ressource, fil, plages attendues, nombre de syncs de retard, **partage de page seul** ou
non) ; une ligne par fenêtre d'≈ 5 s, prise par le fil dont l'attente clôt la fenêtre et écrite par un fil du pool
(le journal du moteur écrit son fichier sous son propre verrou ; le fil qui attend peut encore tenir le verrou de la
liste de plages de son tampon) : « Guest flush waits over N ms » (attentes, temps, déjà signalées, partage de page seul, textures, retard
1/2/3+, puis les quatre signatures fil × ressource les plus coûteuses avec accès, plage attendue et décalage dans la
page). Bornes : 64 signatures par fenêtre, 240 lignes par session. Coût : deux horodatages par attente et un verrou
court. Fichiers : `Buffer.cs`, `BufferModifiedRangeList.cs`, `TextureGroupHandle.cs` ; `GpuContext.cs` n'est pas
touché (une première version y écrivait la ligne ; les portes de `adapt_device_critical_trim` exigent qu'aucun
adaptateur ultérieur ne le modifie).

### 7.4 Vérification (hôte uniquement)

| Contrôle | Résultat |
| --- | --- |
| Contrat DMA-core (`test/melonx_dma_core_contract_test.py`) | 562 contrôles ; 303 entrées de préparation (−1 +1), 250 membres, 157 changements revus (`BufferModifiedRangeList.cs` lié à la porte de compilation `fragmented-reads`) |
| `test/melonx_guest_flush_wait_attribution_test.py` | 12 contrôles de source (chaque ajout entre l'attente et le vidage d'origine, fichiers = témoin + chronométrage, trois fichiers seulement), 247 contrôles de l'assemblage GPU préparé (partage réel ou de page, retard, 4 plus lourdes, table de 64, par fil, texture, comptes exacts sous concurrence, fenêtre close par une attente, 240 lignes) — [reçu](melonx-854-proxy-loop/guest-flush-wait-attribution-checks.json) |
| `test/melonx_gpu_flush_attribution_test.py` (rebasé) | 14 + 29 contrôles — [reçu](melonx-854-proxy-loop/gpu-flush-attribution-checks.json) |
| `test/melonx_display_native_test.py` (forme de porte) | 90 cas (option retirée acceptée, valeur non booléenne refusée) |
| Tests voisins de `DmaClass.cs` | `readback_receivers` 55, `occupied_readback_buffers` 45 (un adaptateur ultérieur de moins à réappliquer) |
| Tests des adaptateurs antérieurs partageant les fichiers de A et C | voir § 7.6 |

### 7.5 Validation iPhone demandée (prochaine IPA)

Même sauvegarde et trajet qu'en 855/856, **deux sessions sur la même installation** (la seconde mesure les caches
chauds), et cette fois le journal `MeloNX-stderr` en plus des trois autres :
1. Lignes « Guest flush waits over » : part du temps par fil et ressource ; part du **partage de page seul** ;
   retard des syncs attendues (1 = dernier travail du GPU).
2. Décision : partage de page ≥ 50 % du temps → lot suivant « plages GPU tenues hors des pages touchées par le jeu, ou
   vidées dès la fin du GPU » ; attente concentrée sur une ressource lue par `<RenderThread_1>` à 1 sync de retard →
   latence de la chaîne GPU (soumission plus tôt de cette copie) ; textures dominantes → copie côté GPU.
3. Contrôle du retrait du lot 1 : soumissions/image, « queued syncpoints », `gpuFifoWait`, FPS médian et p25 ;
   régression si les FPS baissent de plus de 1 avec un état thermique comparable.
4. Comme toujours : FPS (médian, p10), intervalles > 50 et > 100 ms, `sync waits`, pauses GC, temps avant `fair`.

### 7.6 Tests des adaptateurs voisins

Les 11 tests des adaptateurs antérieurs qui partagent `Buffer.cs`, `BufferModifiedRangeList.cs`,
`TextureGroupHandle.cs` ou `GpuContext.cs` ont été lancés avant (tête `9b130d41`, lot 1 présent, sa propre
préparation et ses pré-images) et après (arbre courant, préparation finale), même SDK 10.0.100 :

| Test | Avant | Après |
| --- | --- | --- |
| `cold_texture_release`, `memory_inventory`, `tracking_delegates` | réussis (156, 26, —) | identiques |
| `synced_buffer_reads` | 57 contrôles | 58 : la comparaison de `IRenderer.cs`, sautée tant que le lot 1 le modifiait (§ 6.6), revient |
| `cold_buffer_trim` | échec : remplacement d'`adapt_device_critical_trim` absent de `GpuContext.cs` final (préexistant) | même échec ; le test défait d'abord l'édition de `Buffer.cs` par C (sans cela il échouait plus tôt) |
| `device_short_trim`, `host_warning_trim`, `paced_strict_syncs`, `submit_causes` | échecs préexistants (listes figées des adaptateurs ultérieurs de `GpuContext.cs`) | identiques |
| `forced_syncpoint_wait`, `guest_start_during_shader_load` | échecs d'environnement (`Ryujinx.HLE` sans le paquet LibHac privé sous Linux) | identiques |

Et sur la préparation finale : `readback_receivers` 55, `occupied_readback_buffers` 45, affichage 90 cas,
`gpu_flush_attribution` 14 + 29. Compilation standard du cœur (NativeAOT iOS et simulateur, ABI, sessions
simulateur) : § 7.9.

### 7.7 Audio de 856 (fenêtres de jeu, t ≥ 55 s)

60 famines de la sortie pour 532 ms de silence (la plus longue 103 ms), 551 périodes DSP en retard (4,3 s cumulées),
261 périodes sautées ; 855 (t ≥ 84 s) : 41 famines, 223 ms (19,5 ms au plus), 359 retards. Les silences de plus de
≈ 35 ms (l'avance de sortie de la phase 2) coïncident avec les pauses gen1 (68–122 ms) : tant que ces pauses durent,
aucun réglage de l'avance ne les couvre sans ajouter autant de latence (rejeté en phase 1).

### 7.8 Leviers examinés et non livrés (raison)

| Levier | Gain attendu | Pourquoi pas maintenant |
| --- | --- | --- |
| Budget gen0 128 Mio (`DOTNET_GCgen0size`, pont) | gen0 deux fois moins fréquentes, moins de promotions donc de gen1 | +64 Mio d'empreinte résidente sur un appareil à 4–9 % de mémoire libre (l'IPA 833 s'arrêtait vers 5,2 Go) ; à essayer en A/B mesuré, pas par défaut |
| Références des tableaux de textures par bail (une par tableau et tampon de commandes) | ≈ 18 % du fil de rendu (ajout 7 %, libération 11 %) | les bits de propriété par vue décident des envois de textures en ligne (`TextureView.SetData`) : changer leur tenue sans preuve visuelle risque des corruptions ; et le fil de rendu attend le jeu 46 % du temps |
| Cadence de présentation 20 FPS quand 30 ne tient pas | fin de l'alternance 33/50/67 ms | baisse la moyenne et ajoute de la latence : un choix de l'utilisateur, pas un défaut |
| Rejeux de pipelines sous pression mémoire (seuil par la marge du processus au lieu de la charge appareil) | rejeux continués après t ≈ 60 s | une seule création tardive prévue après le verrou en 856 : rien à gagner mesuré |
| Archive binaire Metal (`MTLBinaryArchive`) | fin des « compilées à nouveau » (6 sur le fil de rendu, 2,0 s ; 20 en arrière-plan, 14,1 s) | chantier MoltenVK, validation sur appareil seulement |
| GC recompilé / `GCTotalPhysicalMemory` | bornes gen0/gen1 du § 7.2 | morts silencieuses de l'IPA 662 ; limite dure de tas implicite |

### 7.9 Compilation standard du cœur (build-smoke)

**H — candidat de la phase 4** : build-smoke
[46429398030](https://github.com/TarbleFR/RewindBox/actions/runs/46429398030) réussi sur `e1cc3485` (les trois
commits A, C et sa correction) : contrat (562 contrôles) et entrées vérifiés, NativeAOT iOS et simulateur, ABI
exportée, deux sessions SVC invitées dans une app iOS ARM64 (simulateur iOS 26.5), fermeture et support libéré ;
artefact `15383274143` (`7396e771…`, expire le 28/02/2027), binaire iOS arm64 `5f93fa2c…` (39 310 824 octets),
simulateur `017b78a9…`. La carte des symboles du binaire iOS contient le nouveau code
(`GuestFlushWaits.NoteBuffer`, `NoteTexture`, `Record`, `NoteGuestFlushWaits`, …) et plus aucun symbole du lot 1
(`ReleaseQueuedSyncpointsToHost`, `CallHostWaiters`, `IsSignaledNoWait` : 0). Le run 46428604837 (`2d3c65b2`,
même code sans l'écriture par le pool) a été annulé, remplacé par celui-ci. **Non épinglé** : le pin reste
`1621cc90` (IPA 856) jusqu'à la prochaine livraison.

## 8. Phase 5 — compilations Metal répétées : le fil Demand recompilait ce que le cache principal contient (30 novembre 2026)

Données : les journaux privés déjà reçus de l'IPA 856 (PID 4389, cœur `bf244dc5`, source `1621cc90`) et le journal
`MeloNX-stderr` précédent, qui contient aussi 840 (PID 30187), 853 (4069), 854 (5211) et 855 (1370). Le journal de
performance reçu est celui de 856, inchangé : **aucune nouvelle session** ; le cœur de la phase 4 (`e1cc3485`)
n'a pas encore tourné sur l'iPhone. Rien ci-dessous n'est mesuré sur l'appareil après changement.

### 8.1 Chaque session recompile des centaines de shaders

Statistiques MoltenVK (toutes les 300 images, totaux de la session ; temps = durées murales cumulées) :

| Session | Conversions SPIR-V → MSL | Bibliothèques Metal compilées (nombre, s) | Pipelines Metal compilés (nombre, s) | Cache principal au chargement |
| --- | --- | --- | --- | --- |
| 853 (4069) | 1 031 | 2 142, 467,5 | 1 194, 106,0 | 106,62 Mio + 2 instantanés worker (752,72 Kio) |
| 854 (5211) | 719 | 2 301, 199,7 | 1 262, 43,2 | 106,62 Mio + les mêmes 752,72 Kio |
| 855 (1370) | 632 | 2 846, 120,5 | 1 425, 23,0 | 108,17 Mio, aucun worker |
| 856 (4389) | 565 | 2 876, 148,3 | 1 651, 30,7 | 108,35 Mio, aucun worker |

En jeu (856, après les 300 premières images) : 529 conversions et 780 bibliothèques compilées pour 124,8 s cumulées,
228 pipelines pour 25,2 s ; dans les fenêtres stables (t > 85 s) 250 à 580 ms par bibliothèque et 183 ms par
pipeline. Ces compilations tournent dans `MTLCompilerService`, un autre processus : absentes des lignes CPU du
moteur, elles prennent pourtant des cœurs et de l'énergie (chauffe). Le fil de rendu passe 7,2 s dans l'obtention de
pipelines sur 155 s de jeu (4,6 %), par pics de 0,7 à 1,2 s par fenêtre de 5 s, et jusqu'à 563 dessins par fenêtre
sont différés faute de pipeline (« not ready »).

### 8.2 Pas une perte de persistance : des doublons

- **855, fermeture propre** : la fusion des deux caches worker (551,58 Kio et 8,30 Mio) dans le principal donne un
  fichier de 108,35 Mio, la taille déjà mesurée à la pause juste avant (+178,49 Kio sur le fichier chargé). MoltenVK
  ne copie que les bibliothèques que le principal n'a pas (`MVKShaderLibraryCache::merge`) : les 8,30 Mio étaient des
  bibliothèques **déjà présentes**. Le retrait des fichiers worker qui suit (« main's file holds it ») est donc juste.
- **856** : le fichier du cache du fil Demand passe de 4,96 Mio (12:10:02 UTC) à 7,38 Mio (12:11:29), celui du worker
  d'arrière-plan reste à 125 Kio, soit ≈ 13 Kio par conversion de la session ; le principal mesure « +0,00 Kio » au
  point de sauvegarde de 90 s (12:10:28). Les recherches worker qui atteignent le principal y trouvent 2 624 pipelines
  et en manquent 5.
- **Mécanisme** (préparation finale, `PipelineState.TryCreateFromMainCache`) : un worker essaie d'abord le principal
  sans attendre son verrou. Si une autre création le tient (création ou recherche du fil de rendu, recherche du worker
  d'arrière-plan), l'essai rend `PipelineCompileRequired` sur-le-champ, **sans atteindre MoltenVK ni être compté**, et
  le pipeline est créé dans le cache propre du fil : conversion de chaque étage, compilation de son MSL, puis du
  pipeline. Une création dans le principal tient ce verrou pendant tout `vkCreate*Pipelines`, compilation à la première
  utilisation d'une bibliothèque comprise (98 ms en moyenne pour les 256 froides du démarrage de 856) et compilation du
  pipeline Metal. Le fil Demand (dernier cache worker, priorité interactive) compile ce qui manque à un dessin au moment
  même où le fil de rendu crée et cherche les pipelines de la même zone : il trouve souvent le verrou pris.
- Révision de l'hypothèse de départ : la persistance n'est pas en cause. Seules les deux sessions de l'IPA 853 (3977,
  4069) ont perdu leur croissance propre du principal (+630 Kio et +1,01 Mio, sessions tuées après une pause qui
  n'écrivait qu'au-delà de 8 Mio) ; depuis 854, une pause écrit un principal de 128 Mio au plus dès 512 Kio de
  croissance après 180 s (854 : 108,14 Mio écrits à la pause). C'est quelques dizaines de bibliothèques, contre plus
  de 500 doublons par session.

### 8.3 Changement : `adapt_demand_main_lock_wait` (tous titres)

- Un essai worker qui trouve le verrou principal tenu par une autre création est compté (tous les workers).
- Le fil Demand attend alors ce verrou **300 ms au plus** (environ une création dans le principal : bibliothèque froide
  98 ms + pipeline 183 ms ; recompiler coûte au moins une conversion et une bibliothèque de 250 à 580 ms avant le même
  pipeline), en l'essayant chaque milliseconde ; il cesse aussitôt si un point de sauvegarde ou un partage s'annonce
  (la recherche va alors au cache annexe, comme `EnterMainCreation` l'y envoie) ou si le gestionnaire est libéré.
  Avec le verrou : la même recherche qu'avant (`VK_PIPELINE_CREATE_FAIL_ON_PIPELINE_COMPILE_REQUIRED`, aucune
  bibliothèque compilée). Au-delà de 300 ms : création dans son propre cache, comme avant. Le worker d'arrière-plan
  n'attend jamais.
- L'attente n'est pas une compilation : le journal des compilations l'exclut, comme l'attente du chargement.
- Ligne « Main pipeline cache busy at a worker lookup's first try » au premier essai occupé puis tous les 64, et le même
  bilan dans le journal du moteur à chaque pause (`pipelineCache mainLookupWaits`) ; `tools/melonx/frame_report.py` la
  liste.
- Inchangés : le verrou, les chemins du fil de rendu, le cache annexe et le protocole des sauvegardes, les partages,
  la persistance. Retour arrière : retirer l'adaptateur de `prepare_embedded.py` et d'`ORDER`.

Effet attendu (non mesuré) : conversions et compilations de bibliothèques d'une session en baisse de quelques
centaines (jusqu'à ≈ 500 en 856), fichier du cache Demand petit, moins de travail pour `MTLCompilerService` donc
moins de chauffe et de cœurs pris au jeu, moins de renouvellement du cache Metal du système. Coût : le fil Demand
attend au plus 300 ms là où il recompilait ; pendant sa création dans le principal, les essais sans attente du fil de
rendu trouvent le verrou pris (dessin différé puis demandé, comme avec toute création dans le principal) et ses
créations bloquantes attendent cette création-là. Aucun gain de FPS n'est revendiqué.

### 8.4 Examiné, non livré

| Levier | Gain attendu | Pourquoi pas maintenant |
| --- | --- | --- |
| Créations concurrentes dans le cache principal (créé sans `VK_PIPELINE_CACHE_CREATE_EXTERNALLY_SYNCHRONIZED_BIT`, MoltenVK verrouillant ses propres recherches ; verrou partagé pour les créations, exclusif pour l'entretien) | sort les compilations du verrou : le fil de rendu n'attend plus les compilations des workers, plus aucun doublon | `MVKShaderLibrary::getMTLFunction` modifie `_specializationVariants` sans verrou (MoltenVK v1.4.2) : deux fils sur une même bibliothèque du principal exigent d'abord un correctif MoltenVK (verrou par bibliothèque), sa recompilation et son épinglage |
| `MTLBinaryArchive` (prototype du lot 7, MoltenVK v1.4.2 nu) | compilations de pipelines froides en jeu (856 : 228 pour 25,2 s) | ne traite pas `newLibraryWithSource` ; à rebaser sur le correctif RewindBox (états de pipeline partagés dans les mêmes fonctions), recompiler et épingler MoltenVK ; à décider après la mesure du § 8.6 |

### 8.5 Mémoire Metal (chantier D)

Recensement MoltenVK (fin de session) : 856 — appareil 1 474 Mio, tas Vulkan 1 022 Mio (16 838), tampons de pools de
descripteurs 147 Mio (8 429, jamais libérés : leur compte égale les ajouts ; 17,9 Kio chacun), textures et tampons
rendus résidents ≈ 49 Mio, reste 256 Mio (constant depuis le démarrage). Les pools saturent sur une longue session :
13 665 tampons, 200 Mio en 840 ; 10 419 (183 Mio) en 854. Des ≈ 700 Mo hors Vulkan de l'IPA 833, il reste en fin de
856 452 Mio hors tas, dont 147 Mio d'argument buffers de pools qui croissent avec le jeu et 256 Mio fixes. Ce n'est
pas une fuite : MoltenVK libère le tampon d'un pool à sa destruction (recensement : retrait dans
`~MVKDescriptorPool`), et Ryujinx ne détruit un pool (8 ensembles au plus, `DescriptorSetManager.MaxSets`) qu'une
fois retiré et ses 8 ensembles libérés ; les ensembles restant en cache, aucun pool n'est détruit en 856 (compte =
ajouts). Un pool retiré qui ne garde qu'un ensemble vivant garde tout son tampon (17,9 Kio) : la fragmentation est
possible mais non mesurée. Il manque l'occupation des pools retirés (ensembles vivants par pool) pour décider d'un
compactage, sans couper de cache à l'aveugle.

### 8.6 Validation iPhone demandée (prochaine IPA)

Même sauvegarde et trajet qu'en 855/856, deux sessions sur la même installation (froide puis chaude), journaux
performance, core, launch et stderr ; une session d'endurance de 30 min si possible :
1. Conversions et bibliothèques compilées par session (statistiques MoltenVK), et taille du cache du fil Demand
   (« pipelineCache written worker 1 ») : attendu bien moins que 565 conversions et 7,38 Mio à trajet comparable.
2. Ligne « Main pipeline cache busy… » : essais occupés, attentes, issues (principal / cache annexe / au-delà de
   300 ms), plus longue attente. Si plus de 30 % des attentes dépassent 300 ms, le verrou est tenu par de longues
   compilations : le levier « créations concurrentes » du § 8.4 devient la suite.
3. Fil de rendu : temps « pipelines » par fenêtre, dessins « not ready », créations tardives et dessins qui attendent ;
   régression si l'un monte de plus de 20 % à trajet comparable.
4. Chauffe et FPS : état thermique dans le temps, champs `en`/`hw`, FPS médian et p10, intervalles > 50 et > 100 ms.
5. Diagnostic de la phase 4 : lignes « Guest flush waits over » (§ 7.5).

### 8.7 Vérification (hôte uniquement)

| Contrôle | Résultat |
| --- | --- |
| Contrat DMA-core | 562 contrôles ; 304 entrées de préparation (+1), 250 membres, 157 changements revus (les deux fichiers l'étaient déjà) |
| `test/melonx_demand_main_lock_wait_test.py` | 19 contrôles de source et 18 de l'assemblage Vulkan préparé (verrou réel tenu par d'autres fils : libre, libéré à temps, au-delà de la borne, détenteur annoncé avant et pendant l'attente, compteurs, ligne ; colle du gestionnaire sans appareil : cache Demand, worker sans attente, attente puis principal, cache annexe, borne, gestionnaire libéré), trois exécutions — [reçu](melonx-854-proxy-loop/demand-main-lock-wait-checks.json) |
| Ordre des adaptateurs | 167, chacun importé et entrée de la préparation |
| 23 tests des adaptateurs partageant `PipelineState.cs` ou `PipelineCacheManager.cs` | 19 réussis ; `variant_replay_all` a échoué une fois sous quatre tests parallèles (scénario minuté du rejeu, non modifié) puis réussi deux fois seul ; 4 échecs identiques sur la tête `a8dc94a6` sans l'adaptateur (préexistants) : `pause_checkpoint_growth` (méthode de décision), `pipeline_variant_replay` (sonde `JournalRoom`), `pipeline_cache_compact` (`EncodingPolicy` absent du banc), `teardown_cache` (paquet LibHac privé) |

### 8.8 Autres chantiers : aucune donnée nouvelle depuis la phase 4

La seule session reçue étant 856, déjà analysée au § 7, rien de mesurable ne justifie un autre changement :
- A et B (chaînes d'attente, fausses dépendances mémoire) : l'attribution des attentes avant relecture
  (`adapt_guest_flush_wait_attribution`, § 7.3) n'a pas encore tourné sur l'iPhone ; ses lignes décident du lot
  suivant (partage de page de 16 Kio, retard des syncs attendues, ressource et fil). Le § 8.3 traite la chaîne
  fil Demand → verrou principal → fil de rendu côté compilation.
- C (allocations .NET) : mécanisme du § 7.2 (budget gen0 ramené à 16 Mio après chaque gen1 au-delà de 85 % de charge
  appareil) ; pas de GC recompilé. Les 147–200 Mio des pools de descripteurs (§ 8.5) pèsent sur cette charge.
- E (ordonnancement) : pas d'attribution des réveils par fil ; le § 8.3 retire surtout du travail à
  `MTLCompilerService`, hors des compteurs du processus.
- G et H (descripteurs, temps GPU) : rien de nouveau ; références de tableaux par bail toujours écartées (§ 7.8).

### 8.9 Compilation standard du cœur (build-smoke)

Build-smoke [46462459559](https://github.com/TarbleFR/RewindBox/actions/runs/46462459559) réussi sur `76ef7dde` en
11 min : contrat et entrées vérifiés (304 adaptations, 250 membres), NativeAOT iOS et simulateur, ABI exportée,
exécution invitée fraîche dans une app iOS ARM64 (simulateur), fermeture et support libéré ; artefact `15399104182`
(`8769c327…`, expire le 28/02/2027), binaire iOS arm64 `834337ab…` (39 327 216 octets), simulateur `45e5fb49…`. La
carte des symboles du binaire iOS contient le nouveau code (`MainLookupLockWait`, `EnterMainLookupAfterBusy`,
`IsDemandCache`) et celui de la phase 4 (`GuestFlushWaits`). **Non épinglé** : le pin reste `1621cc90` (IPA 856)
jusqu'à la prochaine livraison ; aucune IPA produite.

## 9. Phase 6 — IPA 857 : chaîne d'attentes, cœurs de performance et pression mémoire (30 novembre 2026)

Données : journaux privés de l'IPA 857 (Hogwarts Legacy, PID 5760, 211 s ; cœur `bf244dc5`, source `1621cc90`, le même
qu'en 856 : les phases 4 et 5 n'y étaient pas). Retour du mainteneur : jeu lent dans certains espaces, beaucoup de
saccades ou de gels pendant l'exploration ou après des actions. Profils chauds symbolisés avec la carte de l'artefact
`15354260158`. **Aucune mesure iPhone des changements ci-dessous.**

### 9.1 Deux régimes dans la même session

| Relevés par seconde | t = 26–52 s (scène légère) | t ≥ 53 s (zones lourdes) |
| --- | --- | --- |
| FPS du jeu | 30,0 la plupart des secondes | 13–25 (médiane ≈ 18,5) |
| Dessins par fenêtre de 5 s / fil de rendu occupé | 10–46 k / 0,1–0,4 s | 85–190 k / 2,6–4,6 s |
| CPU du processus | 45–110 % | 280–360 % |
| Empreinte / mémoire appareil disponible | 3,42–3,53 Go / 10–11 % | 4,0–4,7 Go / 4–9 % |
| Pages décompressées par seconde | 0–600 | 5 000–37 000 |
| Attente d'un cœur (% du temps CPU, `hw` 4ᵉ champ) | 17–23 % | 60–400 % |
| Horloge des cœurs P | 2,9–3,1 GHz | 1,6–2,3 GHz |

Le passage en zone lourde (t = 53 s, +760 Mo d'empreinte en 1 s, avertissement mémoire) apporte à la fois 2 à 4 fois
plus de dessins et la compression mémoire : les deux comptent. L'échantillonneur du journal (classe utilitaire) est
resté jusqu'à 18 s sans tourner (fenêtres `win` de 17,2 et 17,8 s) : les cœurs étaient saturés, par le processus
(≈ 3 cœurs) et par `MTLCompilerService` et le compresseur du noyau, hors de ses compteurs.

### 9.2 Où va une image en zone lourde

- **Fil de rendu hôte ≈ 28 ms par image** (55–90 % occupé) : descripteurs 10,5 ms (compute 3,8 ms, 69 µs par
  dispatch), soumissions 4,4 ms (7,3 tampons de commandes par image), `CreateSync` 4 ms. Sur les quatre profils lents
  (595 échantillons actifs) : `CommandBufferPool.Rent` 131 (dont `FreeConsumed` 99 et ses libérations 58),
  `TextureArray.AddReferences` 70 (atteint aussi par chaque dispatch via `BindExtraSets`), `SyncManager.Create` 50.
  Les tableaux de textures font prendre une référence à chaque vue distincte dans chaque tampon de commandes :
  1 785 448 références en 5 s (≈ 18 800 par image), autant de libérations.
- **Fil GPU ≈ 21 ms par image** (`gpuDispatch` 418 ms/s) : liaisons 148 ms/s (7 µs et 190 octets alloués par appel),
  compute 91 ms/s (83 µs et 2,8 Ko par dispatch), deltas de tableaux 48 ms/s (752 µs et 38 Ko par appel), chargements
  de tampons 48 ms/s. Profils : `ThreedClass.UpdateState` 22 %, `StateUpdater.CommitBindings` 18 %, copies de
  références avec barrière d'écriture du GC 11 %.
- **GPU occupé 29–30 %** (15,6–16,9 ms par image) : pas le goulot.
- **Aucun étage saturé** : fil de rendu 41–57 % des échantillons en cours, fil GPU 31–44 %, `<MainThread>` du jeu
  31–58 %. Les fils hôtes de rendu et GPU passent 45–60 % de leur temps sur les cœurs P (`pc`) ; l'IPA 725 mesurait
  80–97 % avant que `adapt_host_thread_class` mette tous les fils invités dans la même classe qu'eux.

### 9.3 Compilations Metal

En jeu : 669 bibliothèques compilées (226 ms en moyenne), 469 conversions SPIR-V → MSL, 187 pipelines (176 ms). Le cache
du fil Demand atteint 7,38 Mio et la fermeture le retire (« main's file holds it ») : les doublons de la phase 5
(§ 8.2) se reproduisent, la phase 5 n'étant pas dans ce cœur. Bibliothèques lues du cache principal et compilées à
leur première utilisation : 2 304 à 0,3 ms (cache Metal du système), puis 256 à 409 ms en moyenne (105 s). Fil de
rendu : 7 compilations (3,9 s) et 9 créations tardives par un dessin (2,9 s), soit des gels de 0,3 à 0,6 s.

### 9.4 GC et mémoire

- 218 collections arrêtent le moteur pour 5,1 s : 102 gen1 (3,1 s, 70–205 ms chacune, une toutes les 4–5 s), 77 gen0
  (1,1 s), 14 gen2 de fond dont 12 demandées par le keep-alive (§ 7.2 pour les budgets). Allocations gérées
  14,9 Mo/s, dont 5,1 Mo/s par le fil GPU et 2,1 Mo/s par le fil de rendu.
- Empreinte 4,4–4,7 Go ; pages de la tâche dans le compresseur 2,1 → 6,1 Go ; mémoire interne résidente 2,4 → 0,64 Go ;
  arène JIT 654 Mio au pic ; tas géré ≈ 0,9 Go (LOH 490–540 Mio dont 200–250 Mio libres) ; Metal 1,4 Go (tas Vulkan
  0,76 Go, tampons des pools de descripteurs 147 Mio) ; textures tenues par le seul pool 233 Mio.
- La compaction pendant un gel de présentation (`adapt_stall_compaction`) n'a jamais tourné : `MayCompactInGap`
  (`adapt_streaming_memory`) l'exige avec 256 Mio au plus de marge du processus, et la marge était de 2 Go alors que
  l'appareil manquait de mémoire. **Examiné, non changé** : sous 4–9 % de mémoire libre, une compaction a coûté 650 ms
  (SSBU, IPA 767), et le LOH se remplit de nouveau au chargement suivant (15–20 s en 830 et 857) : gain passager, coût
  certain.

### 9.5 Lots du cœur suivant

**A — phases 4 et 5** (§ 7–8), différées dans l'IPA 857.

**B — `adapt_host_frame_constraint`** (Hogwarts Legacy, clé `hostFrameConstraint`, vraie par défaut) : le fil de rendu et
le fil GPU prennent chacun, là où ils vont attendre et au plus toutes les 500 ms, une contrainte de temps Mach (forme du
tuple vérifié de S2Arm : période 33,3 ms, calcul 2 ms, contrainte 4 ms, préemptible), relue par `thread_policy_get`,
tant que l'état thermique est Nominal ou Fair ; en Serious ou au-delà, retour au temps partagé et à la classe
interactive, reprise après 10 s en Fair ou moins ; un refus est définitif pour le fil. Chaque transition est journalisée
(étape `hostFrameConstraint`, 24 lignes au plus). Appui : sur le même iPhone, S2Arm (IPA 855) mesure 13,0 ms par image à
46 % sur cœurs P contre 8,8 ms à 85 %, et 92–100 % sur cœurs P pour un fil sous contrainte vérifiée.

**C — `adapt_array_reference_leases`** (Hogwarts Legacy, clé `arrayReferenceLeases`, vraie par défaut) : un tampon de
commandes qui lie un tableau de textures en tient un bail (une dépendance) au lieu d'une référence par vue distincte.
Une vue comptée vit par sa `TextureView` ; les détenteurs du bail la prennent quand elle quitte le tableau, quand sa
`TextureView` est libérée pendant qu'elle est comptée (la libération prévient d'abord son stockage) et quand le tableau
est libéré ; une vue libérée pendant qu'elle est comptée est référencée par chaque tampon qui lie ensuite le tableau,
comme avant. `TextureStorage.HasCommandBufferDependency` répond aussi vrai quand un tableau qui compte une vue de ce
stockage (ou d'un stockage qui partage son allocation) a son bail tenu par ce tampon : un téléversement en ligne le
reste. Inchangés : échantillonneurs, vues factices, tableaux de tampons, valeurs, ensembles, écritures, barrières.
Vérification hôte (banc ad hoc, non versionné, conformément à AGENTS) : le vrai `TextureArray.cs` et `ResourceArray.cs`
compilés avec des doubles à comptage de références, deux tableaux, libérations de vues comptées, vues déjà libérées qui
entrent, grands changements, tableaux libérés pendant que leurs tampons sont en vol, 6 graines (≈ 15 000 contrôles
chacune) : aucune vue détruite pendant qu'un ensemble lié par un tampon en vol la nomme, aucune fuite, chaque
téléversement en ligne avant l'est encore ; références par passe 4,7 millions → ≈ 33 000. Au rythme de 857
(≈ 7 700 éléments changés par seconde), les prises par les détenteurs sont estimées à ≈ 23 000 par seconde contre
≈ 357 000 références par seconde aujourd'hui ; le fil de rendu devrait perdre l'essentiel de ce qui est sous `Rent` et
`AddReferences` (≈ 30 % de ses échantillons actifs). Estimation, non mesurée.

### 9.6 Examinés, non livrés

| Levier | Constat | Raison |
| --- | --- | --- |
| Compaction en gel sous pression de l'appareil | 0 compaction en 857 (§ 9.4) | gain passager, 650 ms de pause sous pression |
| État dynamique étendu (cull, profondeur, stencil) | 30 des 43 nouveaux états de jeu ne diffèrent que par cela (2,4 s) | MoltenVK partage déjà l'état Metal (1 536 partagés) ; portage lourd, à reprendre si les créations tardives persistent après la phase 5 |
| Moins de soumissions par image (syncs strictes) | 7,3 tampons par image, `CreateSync` 4 ms | latence des attentes invitées : réglage à mesurer sur l'appareil |
| Cadence stable 20 ou 24 i/s en zone lourde | présentations 33/50/67 ms ; le régulateur exige 7 intervalles sur 8 égaux | moins d'images et plus de latence : option utilisateur, pas un défaut |
| Fil GPU (liaisons, copies de références, allocations) | 18 % `CommitBindings`, 11 % barrières d'écriture | code amont ; un profil par fonction plus fin est requis |
| Bibliothèques Metal froides (409 ms) | fronts de compilation hors des archives binaires | `MTLBinaryArchive` clos le 9 novembre (ne couvre pas `newLibraryWithSource`) |
| Copies hôtes des tampons invités (0,3–0,4 Go) | mémoire invitée suivie par pages de 16 Kio (`HostTracked`) | chantier d'architecture ; l'import de la mémoire hôte n'est pas possible dans ce mode |

### 9.7 Validation iPhone demandée (IPA 858)

Même sauvegarde et trajet que 857 (jardins, zone lourde après le chargement de t ≈ 53 s), journaux performance, core,
launch et stderr :
1. B : lignes `hostFrameConstraint` (« held … read back »), `cpu=` priorité 97 pour `NeoStation.MeloNX.Render` et
   `GPU.MainThread`, `pc=` au-delà de 80 %, `th=` et `en=` dans le temps (passage en Serious : « released »).
2. C : « reference passes … references » ≈ 1 à 3 par passe, « lease takes », fil de rendu occupé par image, parts de
   `Rent` et `AddReferences` dans les profils chauds ; aucune texture fausse ni noire là où 857 n'en avait pas.
3. Phase 5 : conversions et bibliothèques compilées, cache Demand, lignes « Main pipeline cache busy ».
4. FPS des zones lourdes, intervalles > 50 et > 100 ms, gels, à comparer aux 13–25 FPS de 857.
Retour arrière sans nouveau binaire : `"hostFrameConstraint": false`, `"arrayReferenceLeases": false` dans la
configuration graphique du titre.

### 9.8 Compilation standard du cœur (build-smoke)

- Lot B seul : build-smoke [46488268824](https://github.com/TarbleFR/RewindBox/actions/runs/46488268824) réussi sur
  `ca309d29` (contrat, NativeAOT iOS et simulateur, ABI, sessions invitées dans une app iOS ARM64), remplacé par le suivant.
- **Phases 4 et 5, lots B et C** : build-smoke [46491931726](https://github.com/TarbleFR/RewindBox/actions/runs/46491931726)
  réussi sur `ad4bc65a` : contrat (562 contrôles, 306 entrées de préparation) et entrées vérifiés, NativeAOT iOS et
  simulateur, ABI exportée, deux sessions invitées dans une app iOS ARM64 (simulateur), fermeture et support libéré ;
  artefact `15414740305` (`031931b3…`, expire le 28/02/2027), empreinte empaquetée `5fea99af…`. La carte des symboles du
  binaire iOS contient `HostFrameConstraint.Update/Hold/Release`, `TextureArray.SwapMember/TakeByHolders/OnMemberViewDisposed`,
  `TextureStorage.UsedThroughArrays`, `MainLookupLockWait` et `GuestFlushWaits`. Épinglé pour l'IPA 858 (remplace `1621cc90`) ;
  vérification locale du composant par la recette : producteur authentifié, identité (306 adaptations) et preuves conformes.
  Aucune partie, ni FPS, mesurés. **Livré dans l'IPA privée 858** ([run 46496552902](https://github.com/TarbleFR/RewindBox/actions/runs/46496552902),
  [reçu](rewind858/delivery.json)) ; la validation iPhone du § 9.7 reste à faire.


## 10. Phase 7 — IPA 858 : gels de compilation et variantes d'état dynamique (30 novembre 2026)

Données : journaux privés de l'IPA 858 (Hogwarts Legacy, PID 6707, 200 s ; cœur `ad4bc65a`, phases 4 à 6). Retour du
mainteneur : jeu lent dans certains environnements, saccades et gels pendant l'exploration ou après des actions,
améliorations insuffisamment perceptibles. Piles des gels symbolisées avec la carte de l'artefact `15414740305`.
**Aucune mesure iPhone des changements ci-dessous.**

### 10.1 Ce que dit 858

| Relevé (zones lourdes, t ≥ 60 s sauf mention) | 857 | 858 |
| --- | --- | --- |
| FPS du jeu, médiane | 18,25 | 18,1 (session : moyenne 19,1 ; p50/p95/p99 33/100/217 ms ; gels de 6,4 et 4,8 s) |
| Fil de rendu hôte occupé par image | ≈ 18,4 ms | 14,7 ms (21,7 dans les fenêtres lentes) : lot C efficace |
| Part sur cœurs P : fils de rendu et GPU hôtes / fils du jeu | 52–60 % / 41–52 % | 100 % (priorité 97) / 35–50 % : lot B actif, FPS inchangés |
| GPU occupé | 29–30 % | 31 % (17 ms par image) ; 85 passes de rendu et ≈ 36 000 descripteurs écrits par image |
| Mémoire | 4,0–4,7 Go, 4–9 % libres | 4,4–4,8 Go, 5 % libres, 9 000–22 000 pages décompressées/s, attente d'un cœur 147–223 % |

- **Le goulot est la chaîne du jeu**, pas le fil de rendu : le fil GPU hôte attend le jeu 39,7 ms par image. Le
  `<RenderThread 1>` du jeu attend des relectures de tampons écrits par le GPU (`BufferModifiedRangeList.WaitForAndFlushRanges`)
  1,0 à 3,5 s par fenêtre de 5 s, soit ≈ 10–20 ms par image : la plage attendue partage la page de 4 Kio de l'accès
  (pas seulement la page suivie de 16 Kio), 3 à 4 attentes réelles par image de 5 à 25 ms chacune.
- **Gels** : F2 (6,1 s) — le fil de rendu attend dans `WaitForPipelineAtDraw` (un dessin dans une cible que l'image ne
  régénère pas, qui ne peut pas être sauté), le worker de pipelines (QoS par défaut, 31) attend Metal dans
  `TryCreateFromMainCache` sous le verrou du cache principal, le fil Demand attend ce verrou, le fil GPU dort sur la file
  pleine et les fils du jeu attendent le GPU. En fin de session, une compilation de worker prend 1 à 16 s (13 en 12,2 s
  sur une minute), sous 5 % de mémoire libre.
- **Variantes** : 22 états nouveaux en jeu, dont 18 (3 920 ms de création) ne diffèrent de l'état le plus proche de leur
  programme que par le cull, l'écriture ou la comparaison de profondeur ou le stencil (2/2/4/11) ; 16 ont été compilés
  pour un dessin sauté (trou dans l'image), 6 par un dessin qui les a attendus. Le critère de la phase 6 (§ 9.6 : « à
  reprendre si les créations tardives persistent après la phase 5 ») est rempli.
- **GC** : gen1 de 60 à 180 ms toutes les 4–6 s, gen0 de 20 à 40 ms, un GC de fond avec 548 ms de pause initiale ;
  ≈ 11,4 Mo/s alloués (fil GPU 5,5, fil de rendu 3,1).
- Correction de lecture : les 1 263 ms/s de `graphicsPipelineBuild` comprennent l'attente en file des rejeux (201 s
  cumulées), pas 1,26 cœur de compilation ; les compilations réelles font ≈ 16 s sur la session.

### 10.2 Lots du cœur suivant (`460545af`)

**A — `adapt_extended_dynamic_state`** (Hogwarts Legacy, clé `extendedDynamicState`, vraie par défaut) : chaque pipeline
graphique déclare dynamiques `CULL_MODE`, `FRONT_FACE`, `DEPTH_TEST_ENABLE`, `DEPTH_WRITE_ENABLE`, `DEPTH_COMPARE_OP`,
`STENCIL_TEST_ENABLE` et `STENCIL_OP` (`VK_EXT_extended_dynamic_state`, déjà activée pour le pas des tampons de sommets ;
Metal garde aussi ces états hors de l'objet pipeline). Leurs bits de clé (Id6 24–52, 56, 58, 59, 61) restent à 0 chez
tous les producteurs sous un seul prédicat fixé à la création du périphérique : dessins, préchauffages
(`ToVulkanPipelineState`) et rejeux du journal (`Schedule` : les anciens enregistrements qui ne différaient que par ces
états ne donnent plus qu'une clé). `PipelineBase` garde les valeurs vivantes et les enregistre par les points d'entrée
EXT avant la liaison quand elles changent, et dans chaque tampon de commandes ; écriture profondeur/stencil de la passe et
`DrawTexture` lisent les valeurs vivantes. Attendu : plus aucun état nouveau « cull, depth, stencil » dans la ligne des
causes de variantes, moins de dessins sautés et d'attentes de compilation à l'exploration et après les actions.

**B — `adapt_draw_wait_priority`** (Hogwarts Legacy, clé `drawWaitPriority`, vraie par défaut) : la tâche du
planificateur derrière l'enveloppe qu'un dessin attend (compilation d'un dessin sauté, préchauffage) est retrouvée, et
l'attente la place en tête de la file « demand » (elle gardait sa place FIFO derrière toutes les compilations demandées
avant elle) ; tant qu'un dessin attend un élément que le planificateur tient, les workers ne prennent que des
compilations demandées et le fil Demand ne démarre rien d'avance ; un worker qui exécute une compilation demandée passe
en QoS interactive le temps de celle-ci (la requête au compilateur Metal porte cette QoS). Ligne des étapes de rendu :
« awaited compiles moved first », « worker turns held for a draw », « worker compiles raised ». Attendu : une attente de
dessin dure une compilation, pas la file devant elle ; gels plus rares et plus courts.

### 10.3 Examinés, non livrés

| Levier | Constat | Raison |
| --- | --- | --- |
| Compilation de la tâche attendue sur le fil de rendu (vol) | le verrou du cache principal est tenu pendant la compilation Metal d'un worker (F2) | même attente ; le cache d'un worker n'est pas utilisable hors de son fil |
| Allocations du fil GPU (liaisons ≈ 82 o par appel, deltas de tableaux ≈ 25 Ko par appel) | les deltas créent surtout des textures (flux de la zone) | sources des liaisons non localisées sans profil d'allocation |
| Attentes de relecture du jeu (10–20 ms par image) | plage écrite par le GPU dans la page de l'accès | écrivain (copie, stockage compute/fragment, effacement) et nature de l'accès (lecture ou écriture) non journalisés : diagnostic à ajouter |
| Contrainte de temps des fils hôtes (lot B de la phase 6) | FPS inchangés, parts P des fils du jeu −2 à −7 points | ni gain ni perte établis ; conservée, essai A/B par `"hostFrameConstraint": false` |
| Budgets GC (`GCgen0size`, limite dure du tas) | gen0 déjà à 64 Mio, borne de 85 % non réglable (§ 7.2) | pas de nouveau levier sans GC recompilé |
| Préremplissage des tampons Metal par MoltenVK | encodage déplacé sur le fil de rendu | charge accrue sur un maillon de la chaîne |

### 10.4 Validation iPhone demandée (prochaine IPA)

Même sauvegarde et même trajet que 858 (zone lourde après le chargement de t ≈ 57 s), journaux performance, core, launch
et stderr :
1. A : ligne « Pipeline variant causes » sans groupe cull/depth/stencil ; « states new to their program in play » et
   « compiled for a skipped draw » en baisse ; **aucune surface en trop ou manquante** (ombres, décalcomanies, interface
   masquée, effets au stencil) par rapport à 858.
2. B : « draws that waited for a compile » et leurs millisecondes, « awaited compiles moved first », « worker compiles
   raised » ; gels (`[MeloNX:freeze]`, `[MeloNX:stall]`) plus courts.
3. FPS des zones lourdes, intervalles > 50 et > 100 ms, à comparer à 858 (18,1 FPS médians, 167 intervalles > 100 ms).
Retour arrière sans nouveau binaire : `"extendedDynamicState": false`, `"drawWaitPriority": false` dans la configuration
graphique du titre.

### 10.5 Compilation standard du cœur (build-smoke)

- `460545af` : run [46521927764](https://github.com/TarbleFR/RewindBox/actions/runs/46521927764) arrêté à la compilation
  NativeAOT iOS (CS0122 : le drapeau du lot B était déclaré dans `BackgroundCompilationScheduler`, classe interne au
  backend). Corrigé par `dde7f046` (classe publique `DrawWaitPolicy`), vérifié d'abord sur l'hôte en compilant
  `Ryujinx.Library` et `Ryujinx.Graphics.Vulkan`.
- **Lots A et B** : build-smoke [46523546591](https://github.com/TarbleFR/RewindBox/actions/runs/46523546591) réussi sur
  `dde7f046` : contrat (562 contrôles, 308 entrées de préparation), NativeAOT iOS et simulateur, ABI exportée, sessions
  invitées dans une app iOS ARM64 (simulateur) ; artefact `15429756071` (`9c546087…`), empreinte empaquetée `40be9495…`,
  binaire iOS arm64 `dc0ad75f…`. La carte des symboles contient `RecordDynamicDepthStencilCull`, `SetDynamicStencilTest`,
  `SetBlitDepthStencilCull`, `ResolveScheduledCompile`, `DrawWaitPolicy` et `CompileThreadQos`. Épinglé à la place de
  `ad4bc65a`. Aucune partie, ni FPS, mesurés.
- **IPA 860** (base 859, seul le Core `dde7f046` change) : manifeste gelé sans blocage (`4dfb73e3…`), build
  [46529261114](https://github.com/TarbleFR/RewindBox/actions/runs/46529261114) réussie (preflight, application,
  republication ; groupes Flutter et natif non lancés). **Ni vérifiée hors ligne avec la clé du destinataire, ni remise** :
  l'accès au PC du mainteneur n'était pas attaché à la session.
- **Diagnostic des relectures** `adapt_guest_flush_access_kind` (`9540bdcf`, tous titres, diagnostic seul) :
  `MemoryTracking.VirtualMemoryEvent` note par fil si l'accès signalé est une écriture, `Buffer` garde l'étape de sa
  dernière modification GPU, la ligne « Guest flush waits » compte les attentes de tampons par nature d'accès
  (« buffer accesses written/read ») et chaque signature lourde ajoute « written/read W/R, last GPU writer <étape> ».
  Build-smoke [46530913986](https://github.com/TarbleFR/RewindBox/actions/runs/46530913986) réussi (contrat 562
  contrôles, 309 entrées ; artefact `15431333530`, empreinte empaquetée `18fd3939…`) ; épinglé à la place de `dde7f046`
  pour l'IPA 861 (860 + ce diagnostic). Lecture attendue : des lectures = latence de la chaîne hôte ; des écritures à
  côté de données GPU = partage de page, cas où l'attente pourrait être évitée.
- **IPA 861** (base 859, Core `9540bdcf` : lots A et B et diagnostic) : manifeste gelé sans blocage (`cb2f101e…`),
  build [46535363364](https://github.com/TarbleFR/RewindBox/actions/runs/46535363364) réussie (preflight, application,
  republication). À tester de préférence à la 860 (même jeu, diagnostic en plus). **Ni vérifiée hors ligne ni remise**
  depuis cette session.

## 11. Phase 8 — IPA 861 : causes structurelles de l'effondrement en zone lourde (1er décembre 2026)

Données : journaux privés de l'IPA 861 (Hogwarts Legacy, PID 8383, cœur `9540bdcf` ; comptes seulement) et bancs hôtes
déterministes sur le code de production préparé (Mesa lavapipe avec la couche de validation Khronos, `ThreadedRenderer` et
liaisons de textures de production, collecteur .NET 10 calé sur 861). Deux passes AutoResearch : 20 itérations, puis 50
expériences (E01–E50) sur les quatre priorités du mainteneur (mémoire unifiée, descripteurs et GC, CPU/GPU et MoltenVK,
thermique) ; chaque essai, son statut (retenu, rejeté, mesuré, bloqué) et sa preuve sont dans le
[journal](melonx-861-autoresearch.tsv). **Aucune mesure iPhone des changements ci-dessous : les effets sur l'appareil
sont des projections.**

### 11.1 Ce que dit 861

| Relevé (fenêtres de jeu) | 861 |
| --- | --- |
| Cadence | 17,6 FPS médians ; p95/p99 100/213 ms ; 3 gels > 1 s ; 99 intervalles > 100 ms en 1,6 min |
| Mémoire | empreinte max 4 814 Mio ; 4 % de mémoire appareil libre au minimum |
| Thermique | Serious 39 s sur 97 s ; à Serious 17,3 FPS médians (aucune seconde ≥ 29), contre 22,5 à Fair |

- **Saut de 935 Mo à t = 53 s** (3 679 → 4 614 Mio, puis 4 216 à t = 54) : changement de zone. En ≈ 5 s, le fil de rendu
  crée 18 857 textures, en téléverse 7 152 et crée 4 082 accès tampon ; la mémoire Vulkan passe de 3 656 blocs (308 Mio) à
  14 983 (629 Mio), tous dédiés ; les pools de descripteurs de 1 192 à 8 201 ; le tas managé s'engage de 779 à 917 Mio
  (LOH 519–531 Mio dont 186–258 libres). La même seconde, la mémoire compressée atteint 961 Mio et 24 630 pages sont décompressées. La
  baisse de 398 Mio en une seconde désigne des tampons temporaires (téléversements, mise en scène). L'avertissement mémoire
  de t = 52,9 s ne libère que 32 Mio : les 6 999 textures du pool (155 Mio) sont vivantes, aucune n'est froide.
- **Pools de descripteurs** : 8 758 créés à t ≈ 109 s, dont 8 182 « agrandis », aucun détruit ; MoltenVK compte 8 797
  tampons « Descriptor set buffer » (149 Mio). Cause : chaque layout garde, par emplacement de tampon de commandes (16), une
  liste de jeux qui ne fait que croître ; le premier pool d'un jeu est dimensionné pour un jeu (sous-compte hérité de
  l'amont), les suivants pour huit. MoltenVK dimensionne le tampon d'arguments d'un pool par ses descripteurs (pas de page
  par pool) : la mémoire suit la capacité vivante en descripteurs, pas le nombre de pools.
- **Réveils du fil de rendu** : 563 007 attentes inactives en 80,7 s de zone lourde (≈ 7 000 par seconde, 62 µs chacune) ;
  `QueueCommand` réveille le fil à chaque passage de 0 à 1 commande ; 29 000–36 000 changements de contexte par seconde.
- **Fil de soumission MoltenVK** en QoS user-initiated (37), sous les fils du jeu et les fils hôtes (47) : l'attente d'un
  tampon de commandes libre passe de 0,05–0,26 ms par image (scène légère) à 6–16 ms à Serious, l'encodage Metal de 1,6 à
  11–25 ms par image, pour un GPU occupé 16–20 ms par image.
- **Libération de la contrainte de temps** (t = 88 s, Serious) : `pthread_set_qos_class_self_np` refusé (EPERM, le noyau
  retire la QoS d'un fil qui a reçu une autre politique) ; les fils GPU et de rendu restent à la priorité 31 sous les fils
  du jeu à 47, et leur temps par dessin passe de 13,0 à 45,5 µs (fil GPU) et de 12,2 à 43,7 µs (fil de rendu).
- **GC** : un gen0 coûte ≈ 28 ms même pour 1,4 Mio promu, un gen1 51–121 ms (≈ 28 ms + 1,8 ms par Mio promu) ; 1,31 s de
  pauses ≥ 20 ms en 50 s.

### 11.2 Changements du cœur (`01eb34f0`)

Chaque clé à `false` rend le comportement précédent sur le même binaire (`adapt_descriptor_first_pool` n'a pas de clé).

| Adaptateur (clé, portée) | Changement | Mesuré sur l'hôte | Attendu sur l'appareil (non mesuré) |
| --- | --- | --- | --- |
| `adapt_descriptor_set_trim` (`descriptorSetTrim`, tous titres) | environ une fois par seconde, sur le fil qui enregistre les commandes : jeux d'un layout inutilisé 30 s (10 s sous pression) rendus, queue des listes au-delà du pic récent plus une marge ; un pool part avec son dernier jeu | rafales : jeux et pools vivants −63 % ; type Hogwarts (1 500–3 000 layouts) : jeux −13 à −19 %, capacité vivante −19 %, créations +27 à +35 % ; 0 erreur de validation sur 553 386 écritures | −10 à −30 Mio des 149 Mio de tampons d'arguments |
| `adapt_descriptor_first_pool` (tous titres sur MoltenVK) | le premier pool d'un jeu prend les tailles exactes de huit jeux, comme les suivants | créations −17 %, pools vivants −20 %, capacité −3 % ; 0 erreur | environ un sixième de pools en moins |
| `adapt_queue_global_priority` (`queueGlobalPriority`, tous titres) | file Vulkan en priorité globale HIGH : le fil de soumission de MoltenVK passe en user-interactive, la classe des fils qu'il sert | création réelle du périphérique avec et sans, 0 erreur ; repli sans la structure en cas de refus | moins d'attente de tampon libre et de présentations décalées sous charge |
| `adapt_constraint_release_priority` (`constraintReleasePriority`, Hogwarts par la contrainte) | à la libération, priorité de base ramenée à 47 par la précédence Mach ; « priority A -> B » dans la ligne | compilation ; repli sans exception hors Darwin | Serious ≈ 20–22 FPS médians au lieu de 17,3 (estimé d'après 854/855) |
| `adapt_array_bind_dedup` (`arrayBindDedup`, tous titres) | un tableau sans liaison déjà lié à son jeu « extra » n'est plus renvoyé à chaque dessin | appels au pipeline par dessin 15 → 14 (14 liaisons changées), 1 → 0 sans changement ; tableaux identiques élément par élément (sonde de production) | une commande de moins par dessin dans la file du fil de rendu |
| `adapt_render_wake_batching` (`renderWakeBatching`, tous titres) | réveil du fil de rendu par lot de 32 commandes ; réveil explicite avant chaque attente du fil de rendu ; attente inactive bornée à 4 ms (filet) | réveils −89 à −95 % ; fil GPU −15 % par dessin (médiane, bruitée) | ≈ 6 600 réveils par seconde évités, moins de changements de contexte |

Audit des interactions (E50) : préparation complète depuis l'amont vierge identique au candidat, `Ryujinx.Library`
compilé avec les six adaptateurs ; priorité de file, rognage, premier pool exact, dédoublonnage et groupage des réveils
rejoués ensemble sans erreur de validation ni contenu de tableau faux.

### 11.3 Examinés, non livrés

| Levier | Mesure | Raison |
| --- | --- | --- |
| Pools partagés entre layouts (E04, E05, E12) | créations −97 % ; capacité vivante +15 à +45 % en longue session | pools épinglés par quelques jeux chauds, hors du rognage : contraire à la priorité mémoire ; retiré |
| Pools « pleine page », 16 ou 4 jeux par pool (E03, E15, E16) | −32 % de créations ; 16 jeux : capacité +37 % ; 4 jeux : créations +57 % | inférieurs au rognage avec premier pool exact |
| Rognage des seuls layouts inactifs (E34) | capacité −14 % au lieu de −19 % | les queues apportent le reste |
| Budget gen0 128/96 Mio ou 48 Mio (E10, E17, E26) | pauses −16 % pour +64 Mio engagés ; ou +33 % de collections | priorité mémoire, ou pire |
| ConserveMemory 7, 9 ou 3, GC d'arrière-plan coupé (E17, E18, E27) | gen2 ×1,6 à ×2,6, pauses +5 à +8 %, ou +28 Mio | plus d'à-coups |
| Fragmentation du LOH par les téléversements (E06, E47) | banc `MemoryOwner` de production : LOH 35–37 Mio, rien de libre | pas la source des 186–258 Mio libres ; composition à lire par un vidage du tas sur l'appareil |
| Compactage du LOH demandé (E07) | 94 ms de pause pour −254 Mio ; fragmentation revenue en 15 s | gain transitoire, pause certaine |
| Sous-allocation Vulkan des tampons (E08, E43) | ≈ 48 Mio d'arrondi projetés ; rien pour les images (stockage par `MTLTexture`) | tailles et durées de vie réelles inconnues : bloqué |
| Budget du cache de textures (E44) | 6 999 textures vivantes du pool (155 Mio) | rien de froid à libérer |
| 32 tampons de commandes (E29, E46) | non modélisable sur lavapipe | doublerait les caches de jeux par emplacement |
| Fil GPU interrogé à 1 ms, pointeur consommateur en cache (E45, E49) | ≈ 195 attentes/s ; 5,18 contre 5,60 µs par dessin | gain non mesurable |
| Fins de passe par barrières, vidages automatiques (E40, E41) | barrières nécessaires sur MoltenVK 1.4.2 ; compromis latence/bande passante | validation visuelle sur appareil requise |
| Tampons de stockage de taille inconnue (E24, E42) | création : ≈ 88 o gérés et 0,3 µs par page de 4 Kio | fréquence non relue (journaux bruts inaccessibles après le redémarrage de la session) ; risque de lecture hors plage |
| Arène JIT, MSL conservé, code hôte du cache (E37–E39) | 640 Mio = volume traduit ; LZ4 déjà actif ; déjà libéré | sans objet |

### 11.4 Validation iPhone demandée (prochaine IPA)

Même sauvegarde et même trajet que 861 (zone lourde après le chargement de t ≈ 53 s), journaux performance, core, launch
et stderr :
1. Mémoire : « Descriptor set buffer » de la ligne Metal de MoltenVK (149 Mio en fin de 861), totaux de pools avec
   « destroyed N », lignes « Descriptor set trim over N s », empreinte et décompressions au changement de zone.
2. Fil de rendu : attentes `renderIdle` (563 007 en 80,7 s de zone lourde en 861) et `sw=` ; aucun palier de 4 ms dans
   les attentes de sync et d'invocation (le filet ne doit pas servir).
3. Soumission : part « queue » des lignes d'étapes du rendu à Serious (6–16 ms par image en 861) ; ligne de priorité de file.
4. Thermique : lignes « released » avec « priority 31 -> 47 » ; FPS médians à Serious (17,3 en 861).
5. FPS des zones lourdes, intervalles > 50 et > 100 ms, gels ; rendu identique (tableaux de textures).
Retour arrière sans nouveau binaire : `"descriptorSetTrim"`, `"queueGlobalPriority"`, `"constraintReleasePriority"`,
`"arrayBindDedup"` ou `"renderWakeBatching"` à `false` dans la configuration graphique.

**Objectif « 30 FPS constants » non démontré** : aucun de ces effets n'est mesuré sur l'appareil. Restent ouverts la chaîne
d'attentes du jeu (relectures de tampons écrits par le GPU, ≈ 10–20 ms par image en 858), les ressources GPU dédiées de
chaque zone (images 442–452 Mio) et le coût fixe des pauses du GC.

### 11.5 Compilation standard du cœur (build-smoke)

- `01eb34f0` (les six adaptateurs) : contrat 564 contrôles, 315 entrées de préparation, 251 membres préparés, 178 appels
  d'adaptateurs en ordre ; build-smoke [46566224738](https://github.com/TarbleFR/RewindBox/actions/runs/46566224738)
  réussi : NativeAOT iOS et simulateur, ABI exportée, deux sessions invitées dans une app iOS ARM64 (simulateur) ;
  artefact `15448078449` (`f7b1468c…`), empreinte empaquetée `edf853c5…`, binaire iOS arm64 `52c3453d…`. La carte des
  symboles contient `RenderWakePolicy`, `ArrayBindDedupPolicy`, `ExtraArrayBindingTable.ShouldSend`,
  `HostFrameConstraint.RestorePriority`, `DescriptorSetTrimPolicy`, `PipelineLayoutCache.TrimDescriptorSetsIfDue` et
  `AdaptiveSpinEvent.Wait(int)`. Épinglé à la place de `9540bdcf`. Aucune partie, ni FPS, mesurés.
- **IPA 865** (base 862 vérifiée ; seul le Core `01eb34f0` change ; Azahar série 7, livrée à part dans l'IPA 864, et
  DeSmuME série 8 en « source seulement ») : manifeste gelé sans blocage (`4d1ddb36…` ; 12 chemins produit diffèrent de
  la base, tous ceux du commit MeloNX), build [46572969792](https://github.com/TarbleFR/RewindBox/actions/runs/46572969792)
  réussie (preflight avec le contrat rejoué, application, republication ; groupes Flutter et natif non lancés). Les quatre
  pièces chiffrées téléchargées concordent avec l'API (taille, empreinte) et avec leurs manifestes (`data.bin`,
  enveloppe de clé). **Ni déchiffrée ni vérifiée hors ligne avec la clé du destinataire, ni remise** depuis cette
  session : aucun dossier de l'ordinateur ou du Codespace du mainteneur n'y était attaché.

## 12. Phase 9 — IPA 866 : effet mesuré de la phase 8 et table des pages GPU (1er décembre 2026)

Données : journaux privés de l'IPA 866 (Hogwarts Legacy, PID 9735, 150 s, cœur `01eb34f0` de la phase 8 ; toute la session
en Fair, partie déjà chaude) comparés à 861 (PID 8383), non appariés ; bancs hôtes sur le code de production préparé. Les
25 essais, leur statut et leur preuve sont dans le [journal](melonx-866-autoresearch.tsv). **Aucune mesure iPhone du
changement ci-dessous.**

### 12.1 Ce que dit 866

| Relevé | 861 | 866 |
| --- | --- | --- |
| FPS en jeu (médiane) | 18,8 | 20,3 (26 s ≥ 29 contre 19) |
| Zone lourde à Fair (médiane) | ≈ 14 (t = 59–78 s) | ≈ 18,5 (t = 57–121 s) |
| Thermique | Serious à t = 88 s | Fair toute la session (150 s) |
| Réveils du fil de rendu (zone lourde) | 9 000–16 000/s | 650–1 280/s |
| Relectures attendues par le jeu | 195–500 ms/s | 140–200 ms/s |
| Pools de descripteurs vivants | ≈ 8 700 (t = 109 s) | 6 630 (t = 139 s ; 17 476 créés, 10 846 détruits) |

- **La limite est la chaîne du jeu** : le fil GPU attend les commandes du jeu 49–69 % du temps, le fil de rendu est inactif
  65 %, le GPU occupé 15–20 ms par image (≈ 35 %). Les fils du jeu attendent un cœur 100–450 % de leur temps CPU ; les deux
  fils hôtes sous contrainte de temps occupent 100 % des cœurs P (deux sur l'A18 Pro) et le `<MainThread>` du jeu n'y passe
  que 44 % de son temps (51–54 % en 854–857 sans contrainte, 70 % quand 861 les a relâchés), cœurs P à 1,3–1,6 GHz.
- **Rognage des descripteurs plafonné** : 30 720 jeux rendus par 30 s (1 024 par visite sous pression) alors que le cache
  croît (6 914 → 48 284 jeux) ; tourniquet et budget plus grand mesurés dans le bruit du banc (essais C10, C11).
- **GC** : gen1 toutes les 4–6 s (80–194 ms), gen0 à 16 Mio ≈ 1 s après (20–40 ms), gen2 d'arrière-plan toutes les 12–20 s
  (fil BGC 13–19 % d'un cœur, ≈ 600 Mo vivants, LOH 426–486 Mo dont 160–190 libres). Le coût d'une pause est surtout fixe :
  gen1 55–77 ms + 0,5–0,9 ms par Mio promu, gen0 31–34 ms. Sur l'hôte, de vieux tableaux de références recevant des références
  jeunes multiplient par 2–3 la pause médiane (cartes à balayer) ; la saturation du CPU, non (essais C14, C20, C21).
- **Allocations** : 19,1 Mo/s en zone lourde, surtout le streaming de ressources (le commit des liaisons n'alloue rien sur le
  banc). Arène JIT : 640 Mio de code traduit (13 % de l'empreinte), à préserver.

### 12.2 Changement candidat (non compilé pour iOS, non poussé) : `adapt_mapped_size_scan`

Dans `SendSignalingPcasB` (compute) et `UpdateStorageBuffers` (graphique, à chaque dessin via `CommitBindings`), un tampon
de stockage dont la taille ne vient pas de l'emplacement 0 demande `GetMappedSize(adresse, 16 Mio)` (4 096 `GetPte`, un par
page de 4 Kio), puis sa liaison traduit l'intervalle (`IsContiguous`, 4 096 de plus) quand `VirtualRangeCache` ne l'a pas.
Le fil GPU de 866 passe 57 µs par dispatch (1 195 par seconde en zone lourde) quand le banc mesure moins de 1 µs pour les
liaisons.

Changement (`MemoryManager.cs` du GPU, tous titres) : mêmes entrées et mêmes masques que `GetPte`, lus par table de second
niveau : recherche vectorisée de la première entrée non cartographiée pour `GetMappedSize`, comparaison vectorisée à la suite
`pte + k × 4 096` pour `IsContiguous` au-delà de 16 pages (boucle d'origine en dessous, aussi rapide). Résultats inchangés.

| Mesure (banc hôte, code de production) | Avant | Après |
| --- | --- | --- |
| `GetMappedSize` 16 Mio / 1 Mio | 6,5–7,2 / 0,41 µs | 0,84–1,11 / 0,07 µs |
| `GetPhysicalRegions` 16 Mio / 64 Kio / 16 Kio / 4 Kio | 7,6–9,6 µs / 34,5 / 12,6 / 7,6–8,0 ns | 0,86–0,91 µs / 17,2 / 12,8 / 7,9 ns |
| Tampon de stockage graphique mis à jour par dessin | 6,6–8,0 µs | 0,86–0,92 µs |

Vérifié : tests différentiels contre les boucles d'origine (120 000 requêtes sur `GetMappedSize`, 119 068 sur
`GetPhysicalRegions`, tables aléatoires avec trous et remappages), 0 écart ; témoins volontairement faux détectés (27 918 et
21 écarts) ; sonde de textures de production : observations identiques ; préparation complète depuis l'amont vierge identique
au candidat, `Ryujinx.Library` compilé, contrat 564 contrôles, ordre 179 appels. Attendu sur l'appareil (non mesuré) : 15–25 µs
de moins par tampon de stockage non fiable par dispatch ou par dessin, autant à chaque nouvelle traduction, soit quelques pour
cent du fil GPU en zone lourde ; effet sur le FPS faible tant que la chaîne du jeu reste la limite.

### 12.3 Examinés, non retenus

Tourniquet et budget du rognage (bruit), compactage du LOH (renouvellement de ≈ 100 Mo par cycle), copies miroir (fenêtre de
16 Kio), allocations des liaisons (0 sur le banc), comparaison du code de shader (0,42 µs), `GetSpan` côté mémoire invitée
(≤ 1 µs pour les tailles courantes), budget gen0 de 128 Mio (pauses −40 à −48 % projetées, mais +64 Mio : priorité mémoire).

### 12.4 Validation iPhone demandée

1. Sans nouveau binaire : même trajet avec `"hostFrameConstraint": false` (fils hôtes en partage de temps à 47) : part des
   cœurs P du `<MainThread>`, FPS et intervalles > 50/100 ms en zone lourde, contre 866.
2. Avec un cœur contenant `adapt_mapped_size_scan` : travail « compute » par dispatch et « bindings » par appel des fenêtres
   de performance du cœur (57 µs et ≈ 4,8 µs en 866).

**Objectif « 30 FPS constants » toujours non démontré.** Restent la chaîne du jeu (cœurs E, attente d'un cœur, relectures),
les pauses GC à coût fixe et la pression mémoire (5 % libres, 5 000–20 000 décompressions/s).

## 13. Phase 10 — CPU, mémoire unifiée, GC et thermique sur les données de 866 (1er décembre 2026)

Données : journaux privés de l'IPA 866 (PID 9735) et des sessions 853–861 déjà analysées, nombres dérivés seulement ; bancs
hôtes sur le code de production préparé. Les 33 essais, leur statut et leur preuve sont dans le
[journal](melonx-phase10-autoresearch.tsv). **Aucune mesure iPhone des deux changements ci-dessous.**

### 13.1 Ce qui limite 866 (mesuré)

| Relevé (866, zone lourde) | Valeur |
| --- | --- |
| Empreinte / mémoire disponible de l'appareil | 4,7–4,8 Go / 5–6 % ; 5,7 Go (taille d'origine) déjà compressés à t = 150 s |
| Décompressions / compression par le noyau | 3 679–12 494 pages de 16 Kio/s ; 64–208 Mio/s compressés |
| Décompressions et FPS (fenêtres de 5 s, n = 13) | r = −0,72 |
| Arrêts GC et décompressions (secondes de jeu, n = 60) | r = 0,75 ; secondes avec arrêt ≥ 15 ms : 20 010 décompressions/s contre 5 972, plus long écart d'affichage 200 ms contre 100 |
| Coût d'une collection, tas égal (810 Mio, charge 93–94 %) | 14–21 ms en activité légère, 41–109 ms en jeu lourd |
| Attente d'un cœur (fenêtres cpu > 200 %) | 150 % (866) et 135 % (858) avec la contrainte de temps ; 63–118 % sans (854–857) |
| Appels système / commutations / réveils par interruption | 64 730 / 26 343 / 2 715 par s (858 : 92 294 / 27 770 / 3 514) |
| Puissance CPU du processus | 1,17 W à 19,0 FPS (858 : 1,26 W à 17,2), ≈ −16 % par image, non apparié |

- **Les micro-saccades sont des arrêts GC sur une mémoire compressée.** Ni la taille du tas ni les promotions n'expliquent les
  41–109 ms : une gen0 seule (3–7 Mio promus) coûte autant en jeu lourd. La mémoire compressée est surtout la mémoire invitée
  partagée (16 × 256 Mio ; en 861, 0,67–1,19 Go résidents pour jusqu'à 3,3 Go compressés) : le jeu lui-même est poussé hors
  de la RAM, et chaque page touchée par le GC ou l'allocateur peut être à décompresser.
- **Caches hôtes déjà petits** : textures 113–158 Mio, tampons 113–167 Mio ; les rognages de 861 libèrent 4–10 Mio. Le tas
  managé (≈ 800 Mio, dont LOH ≈ 260 Mio occupés et 160–270 Mio libres) est le plus gros poste hôte ; ≈ 8 Mio/s de ses
  16,5 Mio/s d'allocations n'ont pas de propriétaire dans les journaux.
- **CPU** : le `<MainThread>` du jeu est limité par son propre code (149–167 échantillons sur 300 dans le JIT) et attend un
  cœur ; le fil GPU attend le jeu 49–69 % du temps.

### 13.2 Changements retenus (cœur `fc293b82`, build-smoke réussi, épinglé)

1. **`adapt_host_constraint_adaptive`** (tous titres, `"hostFrameConstraintAdaptive"` vrai par défaut) : les fils hôtes de
   rendu et GPU ne prennent leur contrainte de temps Mach que lorsqu'ils sont l'étage saturé (deux contrôles de 500 ms sous
   25 % d'inactivité), la rendent après quatre contrôles au-dessus de 40 % (partage de temps à 47), au plus une bascule par
   5 s ; règle thermique inchangée. Banc de rejeu sur la fonction de production : contrainte tenue 0 % des contrôles en 866,
   3 % en 858, 20 % en 853, 46 % en 861/8383 ; sept cas synthétiques réussis ; sans délai de 5 s, 67 bascules contre 34
   (témoin) ; seuils ±0,05 et 1–8 contrôles : 866 reste à 0 %. `false` rend le comportement antérieur sur le même binaire.
   Attendu (projection) : en zone lourde, fils du jeu de nouveau éligibles aux cœurs P (861 relâché : `<MainThread>` 70 %
   sur cœurs P contre 44 %) ; réfuté si le FPS baisse contre 866 à thermique comparable.
2. **`adapt_guest_wait_attribution`** (diagnostic seul, tous titres) : dans chaque fenêtre de performance, `guestWaits` donne
   par cause (IPC, `WaitSynchronization`, mutex, variable de condition, adresse, sommeil, attente des services HLE, événements
   de suivi mémoire et attente de leur verrou) les appels et le temps bloqué, les quatre fils qui attendent le plus et les six
   qui allouent le plus. Corps des appels système déplacés sans changement dans des méthodes `…Core` ; répartition générée
   A32/A64 vérifiée (appels des enveloppes, aucun `…Core`). Banc : 62–67 ns par appel, 98–120 ns à 6 fils sur 4 cœurs (480–510
   ns pour une première version à compteurs partagés, écartée) ; comptes exacts (20 × 5 ms → 102 ms ; 1 856 Kio alloués
   attribués exactement) ; 2 000 fenêtres écrites pendant que 40 fils comptent, 0 erreur ; témoin désactivé à zéro.

Relecture indépendante : aucun changement de ce que font les appels, chemin non adaptatif identique ; six défauts du
diagnostic et du journal corrigés : `guestWaits` est écrit en dernier et seulement s'il tient sous les 4 000 octets d'une
fenêtre (sinon ses totaux, sinon rien : la fenêtre n'est jamais perdue ; 866 : 2 119 octets médians), échange du
dictionnaire avant la génération et tri sur instantané, attentes des processus de service HLE classées « service »,
attente du verrou de suivi comptée une fois par événement, libération adaptative sans l'attente thermique de 10 s (le délai
de 5 s s'applique), budget de 32 lignes, raison et compteurs sur les lignes adaptatives. Limite connue : l'inactivité du fil
GPU ne compte que son attente des commandes du jeu (bloqué sur le fil de rendu, il paraît occupé).

Intégration : préparation complète depuis l'amont vierge identique au candidat, `Ryujinx.Library` compilé, répartition
générée des appels système inchangée, contrat 566 contrôles (318 entrées, 251 membres), ordre 181 appels.
Build-smoke [run 46664860450](https://github.com/TarbleFR/RewindBox/actions/runs/46664860450) réussi (deux sessions invitées
sur simulateur) ; épinglage `dma-core-pin.json` : artefact 15498505351 (`ef2ee72b…`), binaire iOS arm64 `2eada3b0…`. Aucune IPA.

### 13.3 Examinés, non retenus

- **Gen0 provoquée tous les 16 Mio en début d'image** (banc GcPacer, 16,5 Mio/s, 600 Mo de vieille génération) : pause par
  collection médiane 10 → 5,5 ms (max 15 → 8–13) mais pause totale 2,6 → 6,1 ms/s ; gen0 naturelle de 16 Mio : 5,1–5,3 ms/s
  et quatre fois plus de gen1. Une gen0 de 64 Mio touche 21–28 Mio de pages (16 Mio : 4) : l'effet sur l'appareil dépend de
  la part décompressée, non démontrée. GC laissé tel quel ; le prochain journal (allocations par fil) d'abord.
- **GC serveur** : sélectionnable à l'exécution (le `libRuntime.ServerGC.a` du pack iOS contient les GC serveur et station),
  mais le cœur lie l'archive station recompilée avec le correctif BGC amont ; A/B à préparer en reportant ce correctif.
- Suspension du GC retardée par le JIT (le code invité tourne en mode préemptif), rognage supplémentaire des caches GPU,
  import d'hôte Vulkan (masqué sur iOS), liaison de stockage à adresse mouvante (0,013 µs).

### 13.4 Validation iPhone demandée (prochaine IPA, session principale)

1. Zone lourde de 866 avec le nouveau cœur : part des cœurs P du `<MainThread>`, attente d'un cœur, FPS et écarts > 50/100 ms ;
   lignes `held`/`released` de la contrainte (inactivité et raison).
2. `guestWaits` : part du temps des fils du jeu bloquée par cause, coût des événements de suivi, fils qui allouent le plus.
3. Mettre en regard `mgd=`, `vm=` et les échantillons de saccade : si les arrêts GC restent des rafales de décompression, la
   prochaine étape est l'empreinte (tas managé) avant tout réglage du GC.

**Objectif « 30 FPS constants » toujours non démontré.** Le levier principal identifié est la pression mémoire de l'appareil
(5 % libres, mémoire du jeu compressée), devant l'ordonnancement et le coût propre du GC.

## 14. Phase 11 — réduction structurelle de la mémoire unifiée (1er décembre 2026)

Données : journaux privés de l'IPA 866 (PID 9735) et 861, nombres dérivés seulement ; source de .NET 10.0.0 (`gc.cpp`
`4d92ead4…`, l'empreinte épinglée par `nativeaot-gc-rebuild.json`) ; bancs hôtes sur le code de production préparé. Les
essais, leur statut et leur preuve sont dans le [journal](melonx-phase11-autoresearch.tsv). **Aucune mesure iPhone des
changements ci-dessous.**

### 14.1 Où est le tas managé de 866 (mesuré)

| Relevé (inventaires `memoryInventory`) | Fin du chargement | En jeu (90 s) |
| --- | --- | --- |
| Tas managé | 734 Mio | 786–807 Mio |
| LOH (occupé / libre) | 506 Mio (257 / 249) | 426–501 Mio (238–319 / 166–203) |
| Gen2 | 204 Mio | 207 → 351 Mio |
| Tableaux sans liaison (état de delta / éléments du backend) | — | 30,1 Mio (4 entrées) / 48,0 Mio (3 × 524 288) |

- Le LOH vient du chargement, et environ 200 Mio de LOH libre restent engagés. Dans la source de .NET 10.0.0, le GC ne
  rend jamais au noyau les espaces libres du LOH (`thread_gap` ne le demande que pour la gen2), quel que soit le seuil de
  forte charge ; le compactage a été écarté par une campagne précédente (650 ms sous 4–9 % de mémoire libre).
- Les tableaux sans liaison ont la taille du pool de textures du jeu (524 288 identifiants), mais une passe de barrières
  ne visite que 5 585 textures distinctes : environ 1 % des éléments est occupé. Chaque pool de textures garde en plus
  `Items` et `DescriptorCache`, 20 Mio par pool, et `DescriptorCache` n'est écrit qu'à la création d'une texture.
- Suivi de la mémoire invitée : sur l'hôte, le vrai `MemoryTracking` coûte 806–820 octets de tas managé par page de 4 Kio
  suivie. Sur iOS (pages de 16 Kio), chaque descripteur « de 4 Kio » couvre en fait sa page entière : quatre doublons par
  page, sans aucune précision gagnée (0 écriture manquée sur 32 après fusion, dans les deux cas).

### 14.2 Changements retenus (compilés sur l'hôte, build-smoke à suivre)

1. **`adapt_bindless_delta_pages`** (tous titres) : l'état de delta par élément d'un tableau sans liaison passe en pages de
   1 024 éléments, allouées à la première valeur non nulle ; le balayage des éléments périmés ne visite que les pages
   allouées. Banc de production (524 288 éléments, 6 000 occupés, une texture invalidée par passe) : identifiants
   regroupés 10 240 → 108 Kio et 402 → 90 µs par passe ; identifiants dispersés (pire cas) même mémoire, +12 % de temps ;
   octets alloués et contrôles identiques. Les scénarios du fixture des deltas passent ; un mutant qui omet le dernier
   élément de chaque page échoue (« element 1023 binds a released host »). Sur l'appareil, le compteur existant
   « per-element delta state » mesurera directement l'occupation.
2. **`adapt_pool_id_occupancy`** (diagnostic) : la ligne « Host memory » donne, toutes les 30 s, les identifiants de pool qui
   tiennent une texture, le plus élevé et le nombre de pages de 1 024 touchées. Ce chiffre décide de la pagination des
   tableaux du backend (48 Mio) et des pools (20 Mio par pool), reportée.
Relecture indépendante : aucun défaut dans les deux adaptateurs ci-dessus (lectures identiques au tableau dense, mêmes
indices périmés dans le même ordre, inventaire cohérent ; aucune décision du balayage touchée).

### 14.3 Examinés, non retenus ou reportés

- **Un descripteur de suivi par page (`adapt_tracking_page_granularity`), retiré après relecture.** Sur l'hôte (pages de 16 Kio,
  `Ryujinx.Memory` de production) : descripteurs ÷ 4, tas de suivi 34,3–34,5 → 12,5–12,7 Mio pour 256 Mio de tampons alignés,
  requête 8,1–20,5 → 2,7–3,5 ms, 0 écriture manquée sur une vérité terrain de 20 000 opérations. Mais la relecture montre
  deux cas que cette vérité terrain ne couvrait pas : une page partiellement mappée à la création naît non mappée et propre
  (sa partie mappée ne serait jamais chargée) ; et la déduplication par numéro de séquence de `Buffer.SynchronizeMemory`
  couvrirait 16 Kio au lieu de 4 : le descripteur unique reprotège la page après la première synchronisation, si bien
  qu'une écriture du CPU invité intercalée dans la même séquence serait sautée, alors que les quatre doublons laissaient la
  page ouverte. Le chemin sans séquence ne convient pas non plus (il ignore les descripteurs volatils). À reprendre avec
  des états « sale » et « vérifié » tenus à 4 Kio dans un descripteur de page ; limité aux pools, le gain serait de 1 à 1,5 Mio.
- Seuil de forte charge du GC, compactage du LOH, budgets de rognage des descripteurs, gen0 provoquée : déjà réfutés ou sans
  effet sur le LOH (voir 14.1 et les phases 9–10), non répétés.
- GC serveur : le chemin serveur exige aussi `bgc_thread` (`gc.cpp` 24742) ; il faudrait un second correctif en plus du
  report de `gcwks.cpp.o` dans `libRuntime.ServerGC.a`.
- Pipelines Metal : en jeu stabilisé, 3 constructions (37 ms) en 94,6 s de zone lourde ; la mémoire native des bibliothèques
  que `MVKPipelineCache::readData` compile au chargement relève de MoltenVK, hors du cœur.
- Alignement des tampons sur 16 Kio (pour étendre le gain du suivi) : change la forme des tampons et leurs fusions, à
  mesurer avant.

### 14.4 Validation iPhone demandée

1. « per-element delta state » (30,1 Mio en 866) et la nouvelle occupation des pools : s'ils tombent sous quelques Mio, le
   backend et les pools suivront.
2. `guestWaits` (phase 10) : coût des événements de suivi par fil, référence pour une version sûre du suivi par page.
3. Tas managé, LOH et décompressions (`vm=`) dans la même zone lourde que 866.

**Objectif « 30 FPS constants » toujours non démontré ; l'économie de 200–400 Mio n'est pas atteinte par ces changements**
(projection : jusqu'à 28 Mio de LOH et environ 2,5 % du fil GPU si les identifiants sont regroupés) ; le journal suivant dira où porter la pagination.

## 15. Phase 12 — pagination des pools, espaces libres du LOH, alignement et allocations (1er décembre 2026)

Données : journaux de l'IPA 866 et bancs hôtes sur le code de production préparé ; les essais sont dans le
[journal](melonx-phase12-autoresearch.tsv). **Aucune mesure iPhone.** Poussé sur demande explicite avec le cœur des phases 9 à 12 :
build-smoke de la phase 11 [run 46673726779](https://github.com/TarbleFR/RewindBox/actions/runs/46673726779) puis de la phase 12
[run 46680624624](https://github.com/TarbleFR/RewindBox/actions/runs/46680624624), réussis (deux sessions invitées sur simulateur) ;
épinglage `dma-core-pin.json` : artefact 15507945906 (`2120c24d…`), binaire iOS arm64 `16f9f489…`, source `f32131dc`. Aucune IPA.

### 15.1 Changement retenu (cœur `f32131dc`, build-smoke réussi, épinglé) : `adapt_pool_pages`

Les pools de textures et d'échantillonneurs gardent `Items` et `DescriptorCache` en pages de 1 024 identifiants, allouées
là où un identifiant est utilisé (`Pool.cs`, `TexturePool.cs` ; `SamplerPool.cs` compile inchangé). Une page absente se lit
comme un tableau neuf (null, descripteur nul) ; les pages sont publiées par `Interlocked.CompareExchange`, car des
textures sont retirées depuis d'autres fils ; `DescriptorCache` a un indexeur par référence, comme l'élément de tableau,
et n'est touché que pour un identifiant qui a eu un élément ; le balayage des textures froides saute les pages absentes.

| Mesure (banc hôte) | Avant | Après |
| --- | --- | --- |
| 524 288 identifiants, 6 000 utilisés, regroupés | 20 480 Kio | 248 Kio |
| Mêmes identifiants dispersés (pire cas) | 20 480 Kio | 20 511 Kio |
| LOH après remplacements de pool parmi des envois de 1–8 Mio (synthétique) | 122–128 Mio, 49–55 libres | 64–87 Mio, 11–34 libres |

Vérifié : 2 000 000 opérations aléatoires identiques au tableau dense ; balayage avec saut = mêmes identifiants ; 200 tours
de premières écritures concurrentes sans perte, et un témoin sans `CompareExchange` qui en perd dès le 41e tour ; relecture
indépendante sans défaut (une remarque appliquée : longueur négative refusée à la construction) ; contrat 566 contrôles
(`Pool.cs` devient un changement de production, couvert par la porte `fragmented-reads`), ordre 184 appels. Projeté : jusqu'à
20 Mio de LOH par pool de textures si les identifiants de Hogwarts Legacy sont regroupés, ce que la ligne d'occupation de
la phase 11 mesurera.

### 15.2 Reportés ou écartés

- **Tableaux du backend Vulkan** (`_textures`, 36 Mio en 866) : un élément vide y vaut le descripteur factice du tableau ; la
  pagination demande une page absente « tout factice », des écritures découpées par page avec une page factice et la
  matérialisation du tableau dans le chemin de repli (0 usage en 866). Pas de changement de descripteurs sans banc
  différentiel des écritures (celui de ce fichier dépend de l'ancienne machinerie du cœur 631). `_views` seul : 12 Mio.
- **Alignement des tampons sur 16 Kio** : son seul intérêt était le suivi par page retiré en phase 11, dont les risques ne
  dépendent pas de l'alignement ; il élargirait chaque tampon jusqu'à 24 Kio.
- **Allocations non attribuées** : `IpcMessage` est déjà réutilisé et les soumissions GPU n'allouent pas ; l'attribution
  attend le diagnostic par fil de la phase 10.

**30 FPS (et a fortiori 60) constants non démontrés.**

## 16. Phase 13 — campagne AutoResearch multi-axes (2 décembre 2026)

Données : journaux privés de l'IPA 867 (SSBU + Hogwarts Legacy), banc proxy hôte gelé Round-0 (Mesa `llvmpipe` + `VK_LAYER_KHRONOS_validation`, 3 répétitions, verrouillé `chmod 444` et contrôlé par `sha256sum`) et bancs A/B ciblés par axe sur le code de production préparé ; les 22 essais (sur un budget de 25) et 3 pistes réfutées par preuves sont consignés dans le [journal](melonx-phase13-autoresearch.tsv). **Aucune mesure iPhone, aucun push, aucune compilation CI ni IPA dans ce lot.**

### 16.1 Synthèse quantitative (bancs hôtes uniquement)

| Indicateur (code de production préparé, hôte Linux `llvmpipe` + validation Khronos) | Référence (`f32131dc`) | Phase 13 (préparation fraîche) | Variation |
| --- | --- | --- | --- |
| `proxy_frame_work_index` (critère mécanique ≤ 82,00 ; bruit 1,19 %) | 100,0000 | **22,3549** | **−77,65 %** |
| Pilier 1 (`r1_vk_render_pass_desc`) : `pass_resumes` / `pass_begins` / `helper_submits` Clear | 450 / 513 / 153 | **150 / 213 / 0** | **−66,7 % / −58,5 % / −100 %** |
| Pilier 2 (`r2_pipeline_sched_cache`) : splits SSBU / draw-wait non priorisés / misses worker | 16 / 7 / 20 | **9 / 1 / 0** | **−43,8 % / −85,7 % / −100 %** |
| Pilier 3 (`r3_cpu_sync_dispatch`) : `extra_array_sends` / `tracking_handles` / `query_us` | 103 125 / 65 280 / 45 306 µs | **9 377 / 16 384 / 38 456 µs** | **−90,9 % / −74,9 % / −15,1 %** |
| Pilier 4 (`r4_memory_loh_alloc`) : `backend_array_bytes` / `tracking_heap` / `frame_alloc` | 50,43 Mo / 34,39 Mio / 112,0 Mo | **0,86 Mo / 5,76 Mio / 30,8 Mo** | **−98,3 % / −83,3 % / −72,5 %** |
| Banc A/B `cb-trim` (3 CB `ReturnAndRent`, hors pression, 3 rép.) : `pools_created` / `live_pools` / `elapsed` | 400 / 248 / 165,0 ms | **256 / 156 / 120,4 ms** | **−36,0 % / −37,1 % / −27,0 %** |
| Banc A/B `set-program` (`IncrementalArrayDescriptors=false`, 3 rép.) : `dirty` / `prog_switch` / `vb_state` | 2 000 / 560,3 ms / 10 000 | **0 / 244,5 ms / 0** | **−100 % / −56,4 % / −100 %** |
| Banc A/B `helper-blit` (couleur multi-mip + `clearAlpha` + D24S8, 3 rép.) : `helper_submits` / `elapsed` | 45 / 209,3 ms | **0 / 122,8 ms** | **−100 % / −41,3 %** (hash `8DCB945901DDDF4D` exact) |
| Banc A/B `shader-load` (600 shaders SPIR-V via `ThreadedRenderer` + `ProgramQueue`, 3 rép.) | 217,97 ms | **107,97 ms** | **−50,5 %** (600/600 liés, `vk_val = 0`) |

### 16.2 Les 10 adaptateurs atomiques intégrés (sources prêtes, non compilées sur macOS CI)

1. **`adapt_identical_target_pass`** (axes 1, 3, 5, 6) : `FramebufferParams.MatchesIdenticalTargets` (couleur+profondeur et MRT sans vues dupliquées), suppression de la garde morte `_activeQueries.Count == 0` dans `PipelineFull.CanKeepIdenticalColorPass` (la requête `SamplesPassed` de `Counters` est toujours active), ajout de la garde `FeedbackLoopHazards` pour MoltenVK.
2. **`adapt_inline_helper_passes`** (axes 1, 3, 5, 6) : `HelperShader.Clear` (masques partiels couleur et depth/stencil) et `HelperShader.Blit` enregistrés directement sur le `CommandBufferScoped` principal avec pause/reprise des `_activeQueries` (sémantique identique à `SubmitCommands`), barrières 3D-sûres (`DefaultAccessMask`/`AllCommandsBit`) et repli inchangé hors fil principal ou sous rendu conditionnel.
3. **`adapt_all_titles_pipeline_policies`** (axes 1, 5, 6, 7) : promotion de `ExtendedDynamicState` et `DrawWaitPriority` à tous les titres par défaut dans `Library.cs` (opt-outs JSON `"extendedDynamicState": false` et `"drawWaitPriority": false` conservés).
4. **`adapt_worker_main_lock_wait`** (axes 1, 5, 6, 7) : attente bornée à 150 ms des workers d'arrière-plan sur le verrou du cache principal (`MainLookupLockWait.WaitWorker`), avec abandon immédiat (`0,07 ms` / `0,43 ms`) si un checkpoint/partage/chargement ou un draw-wait (`ActiveDrawWaits > 0`) est actif ; compteurs worker exposés dans `Summary()`.
5. **`adapt_paged_texture_array`** (axes 1, 4, 5, 10) : pagination par pages SOH de 1 024 éléments des `TextureArray` incrémentaux (`> 4 096`), page factice partagée 24 Kio, saut O(1) des pages vides, `WriteRuns` découpé par page, et `AddReferences` sans matérialisation sur hit cache (`GetDescriptorSets`). Pire cas dispersé post-`ResolveValues` : ratio `1,0006` ; fuite inventaire : `0`.
6. **`adapt_stage_mask_array_dedup`** (axes 1, 2, 3, 10) : masque de bits de stages par slot dans `ExtraArrayBindingTable` (reset sur `null`), accumulation `PipelineStageFlags` dans `DescriptorSetUpdater` filtrée par `_program.IsCompute` pour interdire `ComputeShaderBit` dans un render pass graphics.
7. **`adapt_cb_lowest_free_trim`** (axes 1, 3, 4, 5) : parcours lowest-free (`cursor = 0`) dans `CommandBufferPool.Rent()`, et hors pression mémoire, poursuite de la décroissance `_slotPeak` sans fragmenter les pools `MaxSets=8` des layouts actifs (libération immédiate des layouts inactifs et réclamation dès la 1re visite sous pression : `33` sets sur test adversarial).
8. **`adapt_generic_layout_retention`** (axes 1, 2, 3, 5, 6, 10) : levée de la restriction Hogwarts-only sur `SameBindings` (`DescriptorSetUpdater.SetProgram`), `BindExtraSets` et le skip `SignalStateChange` dans `PipelineBase.SetVertexBuffers`, plus `RenderPassCacheKey.Equals` sans LINQ.
9. **`adapt_shader_load_fast_link`** (axes 7, 9, 5) : 2 à 4 workers `Normal` pour `_shaderQueue` (SPIR-V `vkCreateShaderModule` pur ; `_pipelineQueue` Metal PSO inchangé), lecture sans verrou de `_publishedLinkStatus` dans `ThreadedProgram.CheckProgramLink`, `PeekLinkStatus()` dans `ParallelDiskCacheLoader.CheckCompilation`, `ProgramQueue.MaxConcurrentCompilations = 32` et fenêtre Vulkan bornée à 16–32.
10. **`adapt_page_shared_tracking`** (axes 2, 4, 6, 8, 10) : partage d'un `RegionHandle` par page hôte 16 Kio dans `MultiRegionHandle` avec support aligné `unmap`/`remap` partiel (hôte + reprotection guest), revérification dirty non-volatile dans la même séquence, `RegisterAction` hors `TrackingLock` avant `Dispose` de l'ancien handle, compactage `RegionHandle` (retrait `_regions`/`_guestRegions` morts, 2 slots inline, `_preActionLock` paresseux, `_regionScratch`), `VirtualRegion` / `RegionHandleSnapshot` single-handle inline, et retrait du `ReaderWriterLockSlim` redondant sous `TrackingLock`.

### 16.3 Essais rejetés, pistes réfutées et vérifications indépendantes

- **Rejetés (4 essais)** : E01 (H1a avant correction `_activeQueries`), E11 (vol inter-CB / `vkResetDescriptorPool`, 0 % sur banc), E14 (`_dsCache` plat paresseux, −0,45 Mo dans le bruit), E16 (`ExtraArrayBindingTable` struct[32], dans le bruit).
- **Réfutés par preuve avant implémentation** : H2b (quad clear in-pass fausserait `SamplesPassed`), H3 (678/683 fins de passe SSBU coïncident avec de vrais `DispatchCompute`), H12 (skip `ExternalFlush` sur fautes mprotect non précises risque la corruption d'octets GPU adjacents), relâchement de `BufferModifiedRangeList.Lock` pendant `WaitSync` (laisserait `GPU.MainThread` écraser les données GPU avant la lecture retour).
- **Vérifications indépendantes** :
  - **Relecture de code indépendante à contexte frais** sur le diff complet (23 fichiers, arène JIT intacte) : 7 défauts bloquants (`B1`–`B7`) + 1 fenêtre de protection résiduelle sur `B3` identifiés, tous corrigés et re-validés.
  - **Suite adversariale (5 volets)** : pagination `TextureArray` aux bornes + ratio post-`ResolveValues` `1,0006` + `allocB1 = 0`, stress concurrent 15 000 écritures + split/merge + unmap/remap partiel 16 Kio + reprotect guest, doublons MRT rejetés + `Clear` depth→color bit-exact, bornes `WaitWorker` (`0,43 ms` / `151,1 ms`), blit 3D sans erreur de barrière, `relFirstPressure = 33`.
  - **Graines hors échantillon** (`12430`, `99999`) : `0` erreur de validation Vulkan, `0 / 40 000` erreur oracle, hashes pixel (`2241550B9CC564DE`) et descripteurs (`3EE5F0D83BF791F0`) identiques.
  - **Contrat & reproductibilité** : deux préparations fraîches depuis `13700519` strictement identiques octet pour octet ; `test/melonx_dma_core_contract_test.py` = **572 contrôles PASS** (`331` entrées, `254` membres, `166` changements de production) ; `test/melonx_adapter_control_order_test.py` = **194 appels PASS** ; compilation `.NET 10 Release` réussie sur les 6 assemblages moteur (`Vulkan`, `Gpu`, `GAL`, `Memory`, `Common`, `Shader`) ; `Ryujinx.Library` non compilé sur l'hôte Linux faute de paquet local `Ryujinx.LibHac` (à vérifier par CI macOS `build-smoke`).

**Limites explicites : les gains ci-dessus sont exclusivement mesurés sur bancs proxy hôtes (`llvmpipe` x86_64) ; ni les 60 FPS soutenus, ni les W / l'état thermique, ni `phys_footprint` sur iPhone 16 Pro Max (A18 Pro, MoltenVK/Metal) ne sont démontrés avant compilation CI `build-smoke` et essai A/B physique.**

## 17. Phase 14 — campagne AutoResearch multi-axes sur IPA 869 (2 décembre 2026)

Données : journaux privés de l'IPA 869 (Hogwarts Legacy PID 15815 — crash OOM/Jetsam avant-plan, saccades dans les nouveaux environnements, chutes de FPS fréquentes), banc proxy hôte gelé Round-0 (Mesa `llvmpipe` + `VK_LAYER_KHRONOS_validation`, 5 répétitions finales sur arbre fraîchement préparé depuis l'amont `13700519`, scripts et harness verrouillés `chmod 444` et contrôlés par `sha256sum`), relecture adverse indépendante à contexte frais et suite adversariale 8 volets sur le code de production préparé. Les 33 essais (sur un budget de 50) sont consignés dans le [journal](melonx-phase14-autoresearch.tsv). **Aucune mesure iPhone, aucun push, aucune compilation CI ni IPA dans ce lot.**

### 17.1 Synthèse quantitative (banc proxy hôte gelé Round-0, 5 répétitions post-relecture)

| Indicateur (code de production préparé, hôte Linux `llvmpipe` + validation Khronos) | Référence (`9d895f7f` / `04460cbf4`) | Phase 14 (post-relecture, prép. fraîche) | Variation |
| --- | --- | --- | --- |
| `phase14_proxy_index` (critère mécanique ≤ 75,00 ; mutant négatif `rc=2`) | 100,0000 | **23,0195** | **−76,98 %** |
| Pilier A (30 %, FPS / fil rendu & GPU) : `ra_fps_render_gpu` | 1,0000 | **0,0960** | **−90,40 %** |
| — `a1_array_refs_added` / `a3_array_barrier_work` / `a5_desc_sets_written` / `a6_desc_update_us` | 850 / 4 230 / 120 / 14 565,5 µs | **50 / 0 / 8 / 8 667,0 µs** | **−94,1 % / −100 % / −93,3 % / −40,5 %** |
| Pilier B (25 %, RAM / OOM / mémoire unifiée) : `rb_ram_oom_unified` | 1,0000 | **0,0229** | **−97,71 %** |
| — `b1_vk_dedicated_blocks` / `diag_vk_total_blocks` / `b2_vk_sim_metal_heap_bytes` | 307 / 307 / 8 335 360 o | **0 / 4 / 4 194 304 o** | **−100 % / −98,7 % / −49,7 %** |
| — `b3_desc_live_pools` / `b4_desc_pools_created` / `b5_loh_missed_warnings` / `b6_bindless_sync_walks` | 188 / 524 / 4 / 5 120 | **14 / 14 / 0 / 0** | **−92,6 % / −97,3 % / −100 % / −100 %** |
| Pilier C (20 %, fluidité / GC / attentes suivi) : `rc_fluidity_gc_waits` | 1,0000 | **0,7865** | **−21,35 %** |
| — `c1_frame_alloc_bytes` / `c2_tracking_lock_us` / `c3_texflush_alloc_bytes` | 6 398 216 o / 53 279,7 µs / 1 792 o | **5 898 912 o / 40 362,4 µs / 0 o** | **−7,8 % / −24,2 % / −100 %** |
| Pilier D (15 %, GPU / TBDR / shaders & caches) : `rd_gpu_tbdr_shaders` | 1,0000 | **0,1575** | **−84,25 %** |
| — `d1_pass_resumes` / `diag_pass_begins` / `d2_vertex_input_variants` | 19 / 80 / 33 | **0 / 1 / 1** | **−100 % / −98,8 % / −97,0 %** |
| Pilier E (10 %, I/O, charge thermique proxy & architecture) : `re_io_thermal_arch` | 1,0000 | **0,1473** | **−85,27 %** |
| — `e1_vk_driver_calls` / `e2_total_hotpath_us` | 912 / 101 823,1 µs | **20 / 96 028,9 µs** | **−97,8 % / −5,7 %** |
| Garde-fous (`vk_validation_errors`, `tracking_oracle_errors`, hashes) | 0 / 0 / exacts | **0 / 0 / exacts** (`E5E09098252B37D3`, `83392F099083E62B`, `2661920F2409DD6C`) | **7/7 PASS** |

### 17.2 Les 12 adaptateurs atomiques intégrés (sources prêtes sur `Claude`, non compilées sur macOS CI)

1. **`adapt_small_vulkan_suballoc`** (Exp 1 + M1 ; axes 4, 8, 5, 1) : mutualisation des petits tampons et textures couleur non-profondeur / non-compressées (`<= 64 Kio`) dans des blocs de sous-allocation `1 Mio` lorsque `GetBufferMemoryRequirements2` / `GetImageMemoryRequirements2` indiquent `!RequiresDedicatedAllocation && !PrefersDedicatedAllocation`, avec repli dédié en cas d'échec de liaison et garde taille/alignement sur alias `foreignAllocation` (textures `> 64 Kio`, profondeur/stencil et compressées conservées en allocation dédiée).
2. **`adapt_array_sampler_leases`** (Exp 2 ; axes 1, 2, 5) : extension des baux `TextureArray` aux échantillonneurs via `VulkanRenderer.SamplersByAuto` et notification `OnMemberSamplerDisposed` avant `_sampler.Dispose()`, évitant le ré-enregistrement des échantillonneurs par tampon de commandes tout en garantissant la survie du `VkSampler` jusqu'au retrait du CB.
3. **`adapt_array_incremental_barriers`** (Exp 3 + B4 ; axes 1, 2, 3, 5) : mise à jour incrémentale de `TextureArray._attachmentMembers` dans `MoveStorage` (file bornée `_pendingNewStorages <= 64`, sans jamais fusionner d'anciens `_quietStages`/`_barrierStages` lors d'un repli en passe complète) et intégration des promotions dans `MembersUnpromoted()`.
4. **`adapt_bindless_lazy_epoch`** (Exp 4 + 32 + M3 ; axes 1, 2, 3, 4, 5, 6, 8, 10) : enregistrement O(1) de `LastSyncUseEpoch` sur `CacheEntry.SynchronizeMemory` au lieu du parcours des 512+ textures bindless à chaque tick 1 Hz (propagation à la demande dans `ReleaseColdTextures`, `MeasurePoolTextures`, `CacheEntry.Reset`, remplacements delta et éviction LRU) ; comparaison `CacheEntryFromBuffer.MatchesPackedHandles` limitée aux `ArrayLength` poignées empaquetées lues par `TextureHandle.ReadPackedId` (ignore les constantes/matrices voisines), correction de `CacheEntryFromPoolKey.Equals(object)`, et réutilisation d'un scratch `ITexture[1]` dans `BufferManager.CommitBufferTextureBindings`.
5. **`adapt_loh_critical_threshold`** (Exp 5 ; axes 4, 6, 8) : maintien du seuil LOH à 256 Mio sous pression modérée (`<= 15 %`) tout en autorisant la demande de compaction à `>= 128 Mio` libres en zone critique (`<= 8 %` disponible, correspondant aux alertes 164–223 Mio libres à 4–7 % libre de PID 15815).
6. **`adapt_vertex_input_canonicalize`** (Exp 8 + B1/B2 ; axes 7, 1, 6, 10) : canonicalisation de l'état d'entrée de sommets dans un tampon temporaire `stackalloc` (sans corrompre les bindings en cas d'abandon), retrait des bindings non référencés hors tessellation/patch, mise à zéro du `Stride` statique sous `SupportsExtendedDynamicState` uniquement quand chaque attribut vérifie `offset + size <= stride` ; parité complète entre `draw`, `NoteLateVariant`, `GetInitialGraphicsPipelineKey`, `CreateBackgroundGraphicsPipeline` et `ReplayVariant` ; correction de la récursion infinie `PipelineUid.Equals(object)` et mixage mot à mot de `PipelineUid.GetHashCode()`.
7. **`adapt_descriptor_content_reuse`** (Exp 10 + N1/N2 ; axes 1, 2, 4, 5) : cache exact de contenu de template par CB (8 entrées `<= 512 o`, identifié par `DescriptorSetTemplate.TemplateId` monotone, longueur, hash 64 bits et `SequenceEqual`) dans `PipelineLayoutCacheEntry`, appel `Auto.Get(cbs)` avant allocation dans `DescriptorSetUpdater.UpdateAndBind`, garde sur `FeedbackLoopHazards` vide et préservation de `QueueWriteToReadBarrier`/`IsBound` sur hit.
8. **`adapt_shared_descriptor_pools`** (Exp 17 + 24 + 27 + B3 ; axes 4, 8, 5, 1, 2, 10) : `SharedDescriptorPoolManager` par masque exact 64 bits des types de descripteurs (`SharedMaxSets = 128`, suivi exact par type, repli OOM à `MaxSets = 8`, propriété unique stricte entre compartiments actifs et file recyclée, réutilisation via `vkResetDescriptorPool` jusqu'à 2 pools oisifs par masque et destruction propre dans `Dispose`) + allocation paresseuse des caches/listes/pools de `PipelineLayoutCacheEntry`.
9. **`adapt_inline_partial_clears`** (Exp 20 + B5 ; axes 3, 1, 5, 6) : exécution en ligne dans la passe active des effacements à masque partiel couleur (patch SPIR-V paresseux `OpDecorate Output Location N` pour MRT 1..7) et stencil partiel lorsque `!Gd.IsGuestOcclusionQueryActive && !Gd.UsesCumulativeOcclusionQueries` (sans fausser les requêtes d'occlusion), garde `DynamicState.VertexInputBindingStrideExt` sur `VertexBindingDescriptionsCount > 0` (`VUID-vkCmdDraw-pStrides-04913`), saut des `SetRenderTargetColorMasks` sans effet, et déport sur `PreloadCbs` des `ClearBuffer`/`CopyBuffer` non-attachements sans dépendance CB.
10. **`adapt_zero_alloc_texflush`** (Exp 22 + 24 + 27 + 28 + B6/M2/N3 ; axes 6, 4, 2, 5, 8, 10) : réutilisation d'une fence `_syncFence` par `CommandBufferPool.ReturnAndWaitSync`, réduction de `PersistentFlushBuffer` (> 2 Mio après 4 requêtes `<= 1/4` capacité), cache `[ThreadStatic]` sans rétention dans `BackgroundResources.Get` (`_instanceId` + `WeakReference`), saut de `FlushAllCommands` dans `TextureView.GetData` quand `!HasTextureDependency(Storage)` avec propagation de la dépendance CB vers `_foreignAllocationAuto` pour les textures aliasées, allocations paresseuses (`BufferHolder`, `BufferUsageBitmap`, `MultiFenceHolder`, `TextureStorage._slices`, `PipelineLayoutFactory` sur `stackalloc`), `Auto<T>._singleReferencedObj` en ligne, vue unique `VkImageView` pour swizzle identité, et libération des `TextureGroup._flushBuffer` oisifs sous pression mémoire.
11. **`adapt_tracking_hotpath_batch`** (Exp 26 + 28 ; axes 2, 6, 1, 5, 4) : emplacements par fil sans verrou dans `EmbeddedPerformanceDiagnostics.GuestWaits` (agrégés par nom de fil à la sérialisation, échantillonnage `GetAllocatedBytesForCurrentThread` tous les 32 appels ou attentes lentes), chemin rapide non-contentieux `Monitor.TryEnter` dans `MemoryTracking`, cache direct-mapped de 1 024 `VirtualRegion`, chemin rapide single-handle dans `VirtualRegion.Signal`, saut `Interlocked.Or` redondant dans `RegionHandle`, traitement groupé par mot 64 bits dans `MultiRegionHandle.ParseDirtyBits` et verrou groupé création/Dispose, verrou paresseux dans `NonOverlappingRangeList`.
12. **`adapt_buffered_pipeline_journals`** (Exp 30 + B7/B8 ; axes 9, 7, 6) : mise en tampon mémoire et écriture sérialisée hors fil de rendu des enregistrements 12 o de `PipelineCacheManager.NotePipelineBuild` (`>= 32` entrées ou `>= 5 s`, drain synchrone + jonction travailleur `FlushBuildJournalSync` sur pause, `MergeAndSave` et `Dispose`) ; longueur en cache (suppression de 3 `stat()` par variante) et regroupement d'écriture dans `PipelineVariantJournal.Append` (`>= 32` lignes, `>= 16 Kio` ou `>= 5 s`), vidage synchrone, fermeture de fichier et annulation du minuteur dans `Stop`/`Dispose` avec format binaire et compaction conservés.

### 17.3 Essais rejetés, relecture adverse et vérifications indépendantes

- **Essais rejetés (11) / erreurs de build ou garde interceptées et corrigées (8)** : Exp 6 (`descriptor_zero_peak_trim`, neutre), Exp 12 (`render_pass_continuity` hors masque partiel, régression), Exp 14/21/26 (premières itérations tracking avant découplage verrou/cache finalisé en Exp 32), Exp 15 (pools adaptatifs sans partage, neutre), Exp 18 (clears partiels sans patch SPIR-V MRT), Exp 19 (`180` erreurs Vulkan `VUID-vkCmdDraw-pStrides-04913` interceptées par la garde Khronos et corrigées en Exp 20), Exp 25/29/30/31 (regroupements intermédiaires bruités ou incomplets avant Exp 32).
- **Relecture adverse indépendante à contexte frais** (`research` subagent sur le diff complet de Phase 14) : **8 bloquants (`B1`–`B8`), 3 majeurs (`M1`–`M3`) et 3 mineurs (`N1`–`N3`)** détectés, tous corrigés dans les adaptateurs matérialisés avant la confirmation finale :
  - `B1`/`B2` : corruption en place lors d'abandon `CanonicalizeVertexInput`, parité de clé `GetInitialGraphicsPipelineKey` et récursion infinie `PipelineUid.Equals(object)`.
  - `B3` : double propriété entre compartiment actif et file recyclée dans `SharedDescriptorPoolManager` (remplacée par propriété unique stricte).
  - `B4` : fusion de `_quietStages`/`_barrierStages` périmés lors du repli en passe complète `TextureArray`.
  - `B5` : comptage de fragments parasites `SamplesPassed` lors de clears partiels en ligne sous requête d'occlusion active ou cumulative.
  - `B6` : omission de `FlushAllCommands` dans `TextureView.GetData()` sur stockage aliasé (`_foreignAllocationAuto`) après `CopyTo`.
  - `B7`/`B8` : course d'écriture concurrente et perte d'enregistrements à la fermeture dans les journaux `NotePipelineBuild` / `PipelineVariantJournal`, plus fermeture de fichier et annulation de minuteur dans `Stop()`/`Dispose()`.
  - `M1` : maintien en allocation dédiée des petites textures profondeur/stencil et compressées (`info.IsCompressed`).
  - `M2` : suppression de toute rétention GC de `VulkanRenderer` via `[ThreadStatic]` dans `BackgroundResources` (`WeakReference` + `_instanceId`).
  - `M3` : propagation de `LastSyncUseEpoch` dans `CacheEntry.Reset()`, remplacements delta et éviction LRU.
  - `N1`/`N2`/`N3` : identifiant monotone `TemplateId` (au lieu du handle `VkDescriptorUpdateTemplate` recyclable), garde `FeedbackLoopHazards` sur hit descripteur et `try/finally` sur `_syncFence`.
- **Suite adversariale dédiée (8 volets sous `VK_LAYER_KHRONOS_validation`)** : **8/8 PASS, `vk_validation_errors = 0`** (`T1` B1/B2 abort/duplicate/Equals/parité warmup==draw, `T2` B3 propriété unique + 0 pool créé sur 200 réutilisations + 4 pools détruits au Dispose, `T3` B4 non-fusion des stages sur overflow, `T4` B5 MRT0+MRT1 Uint bit-exact + `0` échantillon d'occlusion pendant bracket + latch cumulatif, `T5` M1 D32F/BC1 dédiés + B6 lecture aliasée exacte + N2 TemplateId + N3 réduction `PersistentFlushBuffer` à 256 Kio, `T5b` M2 collecte GC réelle de `VulkanRenderer` avec fil de travail survivant, `T6` B7 200 enregistrements persistés + B8 75 variantes persistées/rechargées sur session 2 propre, `T7` M3 propagation d'époque + Exp 32 poignées empaquetées + Exp 26 stress concurrent 16 Kio 0 erreur + Exp 2 survie puis destruction propre du `VkSampler` sur bail actif).
- **Graines hors échantillon** (`12430`, `99999`) : `0` erreur de validation Vulkan, `0` erreur oracle, 3 gardes booléennes `true`, hashes strictement identiques (`E5E09098252B37D3`, `83392F099083E62B`, `2661920F2409DD6C`).
- **Contrat & reproductibilité** : préparation fraîche depuis l'amont `13700519` vérifiée octet pour octet (avant et arrière) ; `test/melonx_adapter_control_order_test.py` = **206 appels PASS** ; `test/melonx_dma_core_contract_test.py` = **586 contrôles PASS** (`343` entrées, `262` membres, `176` changements de production) ; `melonx_adapter_control.control_source` = **12/12 PASS** ; compilation `.NET 10 Release` réussie sur les 11 assemblages moteur (`0` erreur) ; `adapt_jit_arena.py` et `native/melonx/EmbeddedPerformanceDiagnostics.cs` intacts.

**Limites explicites : les résultats ci-dessus proviennent uniquement de bancs proxy hôtes (Linux x86_64, Mesa `llvmpipe`, validation Khronos). Un gain proxy ne valide ni les FPS soutenus, ni l'élimination des crashs OOM/Jetsam avant-plan dans Hogwarts Legacy, ni `phys_footprint`, ni les watts ou l'état thermique sur iPhone 16 Pro Max (A18 Pro, 8 Go, MoltenVK/Metal) — une compilation CI macOS `build-smoke` puis un essai physique A/B apparié sur l'appareil restent indispensables.**

## 18. Phase 15 — campagne AutoResearch CPU/JIT + multi-axes (2 décembre 2026)

Données : base Phase 14 (`6f05ecd5`, commit dépôt `4bd8cc3dd`, ancrée sur les journaux privés Hogwarts Legacy IPA 869 PID 15815), axe prioritaire **CPU / JIT** (40 % de `phase15_proxy_index`), banc proxy hôte gelé Round-0 (`.NET 10 Release` + Mesa `llvmpipe` + `VK_LAYER_KHRONOS_validation`, 5 répétitions finales sur arbre fraîchement préparé depuis l'amont `13700519`, scripts et harness vérifiés par `sha256sum`), double relecture adverse indépendante à contexte frais (CPU/JIT/Tracking/Noyau + GPU/Vulkan/RAM/Caches) et suite adversariale 8 volets (`T1`–`T8`) exécutée sous validation Khronos. Les 34 essais (sur un budget de 100 : 24 retenus, 8 écartés, 2 erreurs de build interceptées) sont consignés dans le [journal](melonx-phase15-autoresearch.tsv). **Aucune mesure iPhone, aucun push, aucune compilation CI ni IPA dans ce lot.**

### 18.1 Synthèse quantitative (banc proxy hôte gelé Round-0, 5 répétitions post-relecture sur arbre fraîchement préparé)

| Indicateur (code de production préparé, hôte Linux `.NET 10` / `llvmpipe` + validation Khronos) | Référence (Phase 14 `6f05ecd5`) | Phase 15 (post-relecture, prép. fraîche) | Variation |
| --- | --- | --- | --- |
| `phase15_proxy_index` (critère mécanique ≤ 70,00 ; graines hors échantillon `12430` = 11,0815, `99999` = 10,2630) | 100,0000 | **11,3425** | **−88,66 %** |
| Pilier 1 (40 %, CPU / JIT / Tracking / Noyau) : `r1_cpu_jit_40` | 1,0000 | **0,1635** | **−83,65 %** |
| — `p1_jit_compile_alloc_bytes` / `p1_jit_compile_us` / `p1_jit_hot_insns` / `p1_jit_slow_calls` | 13 846 120 o / 60 690,0 µs / 433 / 7 | **40 o / 21 254,4 µs / 322 / 6** | **−100,0 % / −65,0 % / −25,6 % / −14,3 %** |
| — `p1_jit_code_bytes` (`diag_jit_total_insns`) | 1 748 o (437) | **1 896 o (474)** | **+8,5 %** *(stubs froids + trampolines hors chemin chaud)* |
| — `p1_vmm_phys_reads` / `p1_horizon_wait_calls` / `p1_kernel_cs_enters` / `p1_kernel_sync_us` / `p1_ipc_alloc_bytes` | 3 699 / 400 / 50 000 / 19 845,2 µs / 64 000 o | **400 / 200 / 0 / 14 061,7 µs / 0 o** | **−89,2 % / −50,0 % / −100,0 % / −29,1 % / −100,0 %** |
| — `p1_tracking_reprotects` / `p1_tracking_us` | 2 408 / 67 623,3 µs | **2 230 / 73 783,0 µs** | **−7,4 % / +9,1 %** *(suivi de génération `C-M4` ; `53,4–55,7 ms` sur `12430`/`99999`)* |
| Pilier 2 (25 %, FPS / fil de rendu & bindings) : `r2_fps_render_25` | 1,0000 | **0,0349** | **−96,51 %** |
| — `p2_vb_state_changes` / `p2_bindings_alloc_bytes` / `p2_desc_updates` / `p2_render_hotpath_us` | 400 / 9 844 800 o / 127 / 201 470,5 µs | **0 / 80 232 o / 9 / 178 320,7 µs** | **−100,0 % / −99,2 % / −92,9 % / −11,5 %** |
| Pilier 3 (15 %, RAM / OOM / LOH / allocations) : `r3_ram_oom_15` | 1,0000 | **0,0835** | **−91,65 %** |
| — `p3_loh_unreclaimed_critical` / `p3_frame_alloc_bytes` / `p3_pending_buf_bytes` | 4 / 23 899 360 o / 406 584 o | **0 / 188 896 o / 108 624 o** | **−100,0 % / −99,2 % / −73,3 %** |
| Pilier 4 (10 %, GPU / TBDR / fluidité) : `r4_tbdr_fluidity_10` | 1,0000 | **0,1364** | **−86,36 %** |
| — `p4_tbdr_pass_resumes` / `p4_flush_lock_hold_us` / `p4_step_p99_us` | 16 / 23 950,4 µs / 18 272,0 µs | **0 / 987,3 µs / 18 239,4 µs** | **−100,0 % / −95,9 % / −0,2 %** |
| Pilier 5 (10 %, Thermique / réveils / caches) : `r5_thermal_caches_10` | 1,0000 | **0,1315** | **−86,85 %** |
| — `p5_spin_yields_long_wait` / `p5_counter_wakeups` / `diag_query_pools_created` / `p5_checkpoint_lowram_writes` | 145 / 116 / 16 / 3 | **45 / 2 / 1 / 0** | **−69,0 % / −98,3 % / −93,8 % / −100,0 %** |
| Garde-fous (`vk_validation_errors`, `jit_arm64_valid`, `tracking_oracle_errors`, hashes) | 0 / `true` / 0 / exacts | **0 / `true` / 0 / exacts** (VMM `15F0B65E5708183F`, pixel `9655B1581B42338D`, compute `C6AEF95C30F215A9`) | **100 % PASS** |

### 18.2 Les 12 adaptateurs atomiques intégrés (sources prêtes sur `Claude`, 50 fichiers moteur, non compilées sur macOS CI)

1. **`adapt_jit_compile_scratch`** (Exp 6, 10, 30 / `C-N7`, `C-N8` ; 9 fichiers `LightningJit`) : réutilisation `[ThreadStatic]` bornée (`<= 512` / `<= 256` après pics) des tampons de décodage et compilation (`Decoder`, `Block`, `MultiBlock`, `DataFlow`, `CodeWriter`, `RegisterAllocator`, `TailMerger`, `Compiler`) + `Assembler(CodeWriter, bool lazyLabels)` en `lazyLabels: true` sur les sites chauds ARM64 tout en conservant `new Assembler(CodeWriter)` avec `_labels = []` par défaut.
2. **`adapt_jit_arm64_codegen`** (Exp 2, 9, 11, 12, 13, 30 / `C-B1`, `C-B2`, `C-N6` ; 9 fichiers `Ryujinx.Cpu`) : `InstFlags.Has` en ligne (`[MethodImpl(AggressiveInlining)]`), classification chaude `RegisterUtils`, fusion `FuncTable` en `LdrRr` et repliement d'offset PTE dans `InstEmitMemory`, déport hors ligne des chemins froids `WriteSyncPoint` et `CNTPCT_EL0` avec repli trampoline `B` 26 bits si `|delta| >= 0x40000` (`C-B1`), et calibration d'horloge rapide `CNTVCT_EL0` partagée sur `TickSource` (rejet des fenêtres `> 50 µs`, ancrage `hostAfter`, invalidation `InvalidateFastClockEpochLocked` avant mutation dans `Suspend`/`Resume`/`TickScalar`).
3. **`adapt_tracking_reprotect_batch`** (Exp 27, 30 / `C-M4`, `C-N5` ; 4 fichiers `Ryujinx.Memory/Tracking`) : regroupement des reprotections contiguës via `ReprotectBatch` dans `MemoryTracking`, `MultiRegionHandle` et `VirtualRegion` (remise à zéro de l'état en attente avant `ProtectRange` pour la sûreté en cas d'exception `C-N5`) et générations monotones `_actionGeneration`/`_protectedGeneration`/`_pendingProtectedGen` sur `RegionHandle` fermant la fenêtre non protégée concurrente entre `MultiRegionHandle.RegisterAction` et `RegionHandle.RegisterAction` sans interblocage (`C-M4`).
4. **`adapt_vmm_kernel_fastpaths`** (Exp 1, 15, 16, 23, 30 / `C-M3` ; 7 fichiers `Common`/`Memory`/`HLE`/`Horizon`) : correction du `return` manquant dans le chemin contigu de `VirtualMemoryManagerBase.Read`, effacement de `_notifyEvent` sous verrou dans `ServerManagerBase.ProcessWaitList`, chemin rapide sans verrou dans `KThread.HandlePostSyscall` couplé au contrôle volatile `KScheduler.NeedsScheduling` dans `SyscallHandler.SvcCall` (`C-M3`), copie IPC brute sur `stackalloc <= 256 o` dans `KServerSession`, et palier direct-block à 0 spin après 2 attentes longues consécutives dans `AdaptiveSpinEvent` (`AsyncWorkQueue.cs`).
5. **`adapt_bindpoint_descriptor_state`** (Exp 17, 19, 32 / `G-B4`–`G-B7` ; 7 fichiers `GAL`/`Gpu`/`Vulkan`) : séparation dans `DescriptorSetUpdater` de l'état de point de liaison (`_gfxState`/`_compState`) et des banques de ressources (`_gfxResources`/`_compResources`, textures/images/tableaux inclus) activée uniquement sur `PipelineFull` (`separateBindPoints: true`, laissant `PipelineHelperShader` en banque unique `G-B6`), routage `VtgAsCompute` via `ShaderInfo.UsesGraphicsBindings` (`G-B5`), et déduplication `SetVertexBuffers` sur stride aligné avec ré-émission obligatoire lorsque `_vertexBuffersDirty` est levé après changement de CB (`G-B4`).
6. **`adapt_bindings_zero_alloc`** (Exp 18, 32 / `G-B3`, `G-N1`, `G-N2` ; 4 fichiers `Ryujinx.Graphics.Gpu`) : `PhysicalMemory.ReadUInt32(MultiRange)` sur `stackalloc` avec parité stricte simple/multi-sous-plages y compris fin partielle et `PteUnmapped` (`G-N1`), rafraîchissement LRU `PoolCache<T>.Touch(T)` gardé par `CacheNode != null` dans `TextureBindingsManager` (`G-B3`), régions UBO en cache nettoyées à `Dispose()` et aliasées sur tampon commun (`G-N2`), et chemin rapide `TextureBindingsArrayCache`.
7. **`adapt_loh_blocking_compaction`** (Exp 21, 32 / `G-M2`, `G-N5` ; `Switch.cs`) : compaction LOH bloquante bornée uniquement sous pression critique appareil (`<= 8 %` disponible, `>= 128 Mio` libres dans le LOH, délai minimal `>= 45 s`), avec relecture post-GC de `GC.GetGCMemoryInfo().Index` et de l'horodatage + journalisation `LastWasBlocking`.
8. **`adapt_buffer_mirror_preload`** (Exp 20, 22, 32 / `G-B8`, `G-M4`, `G-N3` ; `BufferHolder.cs`, `HelperShader.cs`, `PipelineFull.cs`) : déversement non bloquant et libération des tableaux de transit `_pendingData >= 85 Kio` dans `BufferHolder.ClearMirrors(cbs)` (garde `_disposed`, drainage local via `ArrayPool<BufferHolder>.Shared` dans `PipelineFull.SubmitCommands`, ajout de `IndexReadBit | VertexAttributeReadBit` à `BufferHolder.DefaultAccessFlags` et barrières `ComputeShaderBit` dans `HelperShader.ConvertIndexBuffer*`), et exécution des conversions mi-passe (`I8ToI16`, `ChangeStride`, `ConvertIndexBuffer`) sur `PreloadCbs` sans casser la passe TBDR active.
9. **`adapt_hashtableslim_zero_alloc`** (Exp 22 ; `HashTableSlim.cs`, `RenderPassHolder.cs`, `TextureView.cs`) : réduction initiale de `HashTableSlim` à 4 compartiments (`16 -> 4`) et ajout de `TryPopValue` pour le drainage sans allocation dans `RenderPassHolder.Dispose` et `TextureView.Dispose`.
10. **`adapt_flush_lock_split`** (Exp 5, 32, 34 / `G-B1`, `G-B2`, `G-M1` + correctif adversarial `T3` ; `BufferModifiedRangeList.cs`) : découpage en 3 phases de `WaitForAndFlushRanges` libérant le verrou pendant `WaitSync`, transfert atomique dans `InheritRanges` (sans récursion de verrou d'écriture sur `ranges.Clear()` — corrigé suite à `T3`) publiant `_migrationTarget`, boucle de reprise sur élévation de sync dans `SignalModified`, et instantané `GuestFlushWaits.NoteBufferSnapshot` avant mutation.
11. **`adapt_counter_query_blocks`** (Exp 24 ; `BufferedQuery.cs`, `CounterQueue.cs`, `PipelineFull.cs`) : coalescence atomique des réveils `_queuedEvent.Set()` via `Interlocked.Exchange`, regroupement de 128 requêtes par bloc `VkQueryPool` partagé, et suivi `(QueryPool, QueryIndex, IsOcclusion)` dans `PipelineFull`.
12. **`adapt_pipeline_checkpoint_lowram`** (Exp 25, 32 / `G-M3` ; `PipelineCacheManager.cs`) : garde `MayCheckpointDuringPlay` (`devicePercent > 12 %` sur hôte contraint) appliquée à `CheckpointMainIfDue` et avant `ThreadPool.UnsafeQueueUserWorkItem` dans `NotifyMainPipelineCreated`, tout en préservant les sauvegardes en pause et à la fermeture.

### 18.3 Relecture adverse, suite adversariale (`T1`–`T8`) et vérifications de contrat

- **Double relecture adverse indépendante à contexte frais** :
  - **CPU/JIT/Tracking/Noyau** (`exp30`) : `C-B1` (trampoline `B` 26 bits pour fonctions `> +/-1 Mio`), `C-B2`/`C-N6` (calibration `TickSource` partagée, rejet `> 50 µs`, invalidation pré-mutation), `C-M3` (`KScheduler.NeedsScheduling` dans `SyscallHandler.SvcCall`), `C-M4` (générations monotones `RegionHandle`), `C-N5` (`ReprotectBatch` sûr aux exceptions), `C-N7` (`Assembler(CodeWriter)` intact par défaut), `C-N8` (plafond de rétention scratch JIT).
  - **GPU/Vulkan/RAM/Caches** (`exp32`) : `G-B1`/`G-B2`/`G-M1` (`BufferModifiedRangeList` redirection migration, `InheritRanges` atomique, reprise `SignalModified`, snapshot pré-mutation), `G-B3`/`G-N2` (`PoolCache.Touch` + nettoyage `Dispose()`), `G-B4` (`SetVertexBuffers` ré-émission sur `_vertexBuffersDirty`), `G-B5`–`G-B7` (`VtgAsCompute` `UsesGraphicsBindings`, `PipelineHelperShader` banque unique, banques textures/images séparées), `G-B8`/`G-M4`/`G-N3` (`_disposed` + drainage local `ArrayPool` + `DefaultAccessFlags`/barrières `HelperShader`), `G-M2`/`G-N5` (index post-GC `Switch.cs`), `G-M3` (`NotifyMainPipelineCreated` gardé par `MayCheckpointDuringPlay`), `G-N1` (parité `PhysicalMemory.ReadUInt32`).
- **Suite adversariale dédiée (8 volets sous `VK_LAYER_KHRONOS_validation`, rejouée sur l'arbre fraîchement matérialisé)** : **8/8 PASS, `vk_validation_errors = 0`**, ayant de plus détecté et fait corriger en `exp34` une vraie `LockRecursionException` dans `BufferModifiedRangeList.InheritRanges` (`ranges.Clear()` sous verrou d'écriture déjà tenu) :
  - `T1` (`C-B1`, `C-B2`/`C-N6`, `C-N7`, `C-N8`) : trampolines 26 bits sur fonction `> 0x45000` insns, `TickSource` 4 fils sans dérive et rejet stall `> 50 µs`, copie `Assembler`, trim scratch 640 blocs.
  - `T2` (`C-M3`, `C-M4`, `C-N5`) : `NeedsScheduling`, 500 courses concurrentes `MultiRegionHandle`/`RegionHandle` (`0` fenêtre non protégée) + stress 3 fils 300 ms (`0` deadlock), `ReprotectBatch` 1 seul appel sur exception.
  - `T3` (`G-B1`, `G-B2`, `G-M1` + fix `LockRecursionException`) : redirection migration en vol, `InheritRanges` atomique + reprise `SignalModified`, snapshot pré-mutation.
  - `T4` (`G-B3`, `G-N1`) : `PoolCache` 46 000 ticks LRU `Touch()` + éviction/recréation propre, parité `PhysicalMemory.ReadUInt32` simple vs multi-sous-plages et `PteUnmapped`.
  - `T5` (`G-B4`) : `SetVertexBuffers` ré-émis après changement de CB, pixel rendu bit-exact, `0` VUID.
  - `T6` (`G-B5`, `G-B6`, `G-B7`) : `VtgAsCompute` lit la banque Graphics et retour Compute pur restaure la banque Compute, `HelperShader.ChangeStride` exact, banques textures séparées + dummy noir sur `null`.
  - `T7` (`G-B8`, `G-M4`) : tampon `>= 85 Kio` détruit avant `SubmitCommands` sans erreur, relecture survivant bit-exacte et libération `_pendingData`, `DefaultAccessFlags` complets.
  - `T8` (`G-M2`, `G-M3`, `CounterQueue`) : structure post-GC `Switch.cs`, garde ThreadPool `PipelineCacheManager`, et 150 requêtes d'occlusion GPU réelles sur 2 blocs `VkQueryPool` de 128 slots = **2 400 échantillons exacts** (`150 × 16`), 150/150 rapports complétés, `0` VUID.
- **Contrat & reproductibilité** : préparation fraîche depuis l'amont `13700519` vérifiée octet pour octet (`0` écart vs arbre candidat) ; `test/melonx_adapter_control_order_test.py` = **218 appels PASS** ; `melonx_adapter_control.control_source` = **12/12 PASS** ; `test/melonx_dma_core_contract_test.py` = **611 contrôles PASS** (`355` entrées, `280` membres, `205` changements de production) ; compilation `.NET 10 Release` réussie (`0` erreur) sur les 11 assemblages compilables hors ligne (`Common`, `Memory`, `Cpu`, `Horizon.Common`, `GAL`, `Shader`, `Texture`, `Vic`, `Gpu`, `Vulkan`, `Audio` — `Horizon`/`HLE` requérant le flux NuGet externe `LibHacAlpha` indisponible hors ligne, vérifiés par extractions verbatim + `T1`–`T8` + contrat) ; `adapt_jit_arena.py`, `adapt_jit_single_attempt.py` et `native/melonx/EmbeddedPerformanceDiagnostics.cs` intacts.

**Limites explicites : tous les résultats ci-dessus proviennent exclusivement de bancs proxy hôtes (Linux x86_64, `.NET 10`, Mesa `llvmpipe`, validation Khronos). Un gain proxy ne valide ni 60 FPS natifs stables à 100 %, ni la réduction de chauffe (W / état thermique), ni `phys_footprint` ou la survie OOM/Jetsam sur iPhone 16 Pro Max (A18 Pro, 8 Go, MoltenVK/Metal) — une compilation CI macOS `build-smoke` puis un essai physique A/B apparié sur l'appareil restent indispensables.**

---

## 19. Phase 16 — Correctif crash IPA 874 `t=0s`, OOM et campagne AutoResearch multi-axes (3 décembre 2026)

- **Origine** :
  1. **Crash immédiat à `t=0s`** reproduit 2/2 fois sur iPhone 16 Pro Max avec l'IPA 874 (MeloNX Phase 15) au lancement de Hogwarts Legacy (`0100f7e00c70e000`). Cause racine établie dans `InstEmitSystem.WriteColdCntpcts` : lorsque `regAlloc.FixedContextRegister` est un registre caller-saved (`X0..X17`), `BLR X2` le détruit ; le post-call bracket `WriteCntpctPostCallBracket` lisait alors `CntvctEpochOffset` / écrivait `CntvctHostBaseOffset` à travers un registre corrompu (`SIGSEGV` immédiat), aggravé par un chargement 64 bits de `_running` dans `TranslatorStubs` (non aligné sur 64 bits dans `NativeCtxStorage`) et l'absence de borne `pageIndex <= 0xfffUL` sur le pliage PTE constant `HostTracked`.
  2. **Saturation RAM / Jetsam OOM** observée à `t=104s` (`4 489–4 580 Mio`) sur IPA 871 + saccades/chutes de FPS dans les nouveaux environnements : allocations LOH de `ImageArray` et `TextureBindingsArrayCache`, 288 sets de descripteurs coincés dans `PipelineLayoutCacheEntry.TrimDescriptorSets`, graphe Gen2 par nœud dans `TranslatorCache<T>`, seuils de libération de textures froides trop lents sous pression, réouvertures de passes TBDR (masques, copies de tampons, compteurs, cibles identiques) et perte d'état `_volatile` sous `RegisterAction`.
- **Protocole & harnais gelé** : campagne AutoResearch v2.3.01 en mode orchestrateur sur un harnais hôte gelé (`chmod a-w`, empreintes `SHA-256` vérifiées avant et après) couvrant 4 piliers (`A_FPS` 40 %, `B_RAM` 25 %, `C_TRACKING_CPU` 20 %, `D_THM_IO` 15 %), un contrôle négatif Round-0 (mutant vérifié : `MUTANT_RC=2`, 35 erreurs Vulkan + échec `copy_overlap_ok`), 9 oracles déterministes + `VK_LAYER_KHRONOS_validation`, 2 graines hors échantillon (`12430`, `99999`), et 5 répétitions de confirmation (`seed=874`). Journal complet : [`docs/evidence/melonx-phase16-autoresearch.tsv`](melonx-phase16-autoresearch.tsv).

### 19.1 Résultats proxy hôte (5 répétitions de confirmation `seed=874` + graines hors échantillon `12430` / `99999`)

| Indicateur (harnais gelé `.NET 10` / `llvmpipe` + Khronos) | Phase 15 (`ba94f444`) | Phase 16 (`exp17b`, 5× `874`) | Delta | Graine `12430` | Graine `99999` |
| --- | ---: | ---: | ---: | ---: | ---: |
| `phase16_proxy_index` (bas = meilleur) | `100,0000` | **`21,6201`** | **−78,38 %** | `20,9133` | `21,1068` |
| `A_FPS` (40 %) / `B_RAM` (25 %) / `C_CPU` (20 %) / `D_THM` (15 %) | `1,00 / 1,00 / 1,00 / 1,00` | **`0,2986 / 0,1446 / 0,2583 / 0,0598`** | −70 % à −94 % | `0,2809 / 0,1446 / 0,2583 / 0,0598` | `0,2857 / 0,1446 / 0,2583 / 0,0598` |
| `guard_f0_jit_abi_violations` (crash `t=0s` IPA 874) | `182` | **`0`** | **−100 %** | `0` | `0` |
| `guard_vk_validation_errors` (Khronos) | `0` | **`0`** | exact | `0` | `0` |
| `a1_desc_sets_written` (sets écrits / scène) | `212` | **`9`** | **−95,8 %** | `9` | `9` |
| `a2_desc_update_us` (médiane) | `153 000 µs` | **`140 271 µs`** | −8,3 % | `141 015 µs` | `140 869 µs` |
| `a3_same_fb_pass_reopens` (`draw/counter/copy/mask`) | `29` (`5/6/6/12`) | **`0`** (`0/0/0/0`) | **−100 %** | `0` | `0` |
| `b1_image_array_loh_bytes` (`ImageArray` LOH) | `60,01 Mio` | **`0,05 Mio`** | **−99,9 %** | `0,05 Mio` | `0,05 Mio` |
| `b2_zone_transition_loh_bytes` (`TextureBindingsArrayCache`) | `24,00 Mio` | **`0,01 Mio`** | **−99,96 %** | `0,01 Mio` | `0,01 Mio` |
| `b3_desc_live_pools_after_trim` (sets coincés `288 -> 0`) | `7` | **`1`** | **−85,7 %** | `1` | `1` |
| `b4_translator_cache_gen2_bytes` (`TranslatorCache<T>`) | `4,27 Mio` | **`2,03 Mio`** | **−52,5 %** | `2,03 Mio` | `2,03 Mio` |
| `b5_pressure_reclaim_retained_bytes` (pression textures froides) | `204,0 Mio` | **`76,0 Mio`** | **−62,7 %** | `76,0 Mio` | `76,0 Mio` |
| `c1_tracking_preaction_traps` (`reprotects 708 -> 208`, `vol 0 -> 100`) | `808` | **`308`** | **−61,9 %** | `308` | `308` |
| `c2_hle_svc_audio_alloc_bytes` (Audio + IPC HLE) | `721,9 Kio` | **`14,1 Kio`** | **−98,0 %** | `14,1 Kio` | `14,1 Kio` |
| `c3_jit_hot_insns` (base traduite `HostMappedUnsafe`) | `73` | **`66`** | **−9,6 %** | `66` | `66` |
| `d1_render_submits_and_barriers` (`WriteRuns` coalescé) | `42` | **`3`** | **−92,9 %** | `3` | `3` |

- **Oracles déterministes** : 9/9 bit-exacts sur les trois graines (`874`, `12430`, `99999`) — `guard_pixel_hash`, `guard_compute_hash`, `guard_copy_overlap_ok`, `guard_image_array_hash` (`OK-1000-FFFF`), `guard_translator_cache_ok`, `guard_pressure_gpu_modified_preserved`, `guard_tracking_oracle_errors = 0`, `guard_audio_pcm_hash`, `guard_svc_ipc_hash`.

### 19.2 Les 8 adaptateurs atomiques intégrés (42 fichiers disjoints, 0 chevauchement)

1. **`adapt_jit_abi_and_codegen_p16`** (`exp01`, `exp14`, `exp17b` ; 5 fichiers `Ryujinx.Cpu`) : `ResolveCntpctPostCallContextRegister` (rechargement du `FixedContextRegister` caller-saved `X0..X17` depuis la pile de spill dans `X2` avant `WriteCntpctPostCallBracket`), `_runningPadding` dans `NativeContext.cs` + `LdrRiUn`/`Cbz` 32 bits dans `TranslatorStubs.cs`, garde `pageIndex <= 0xfffUL` dans `InstEmitMemory.cs`, et cache intra-bloc de base traduite `HostMappedUnsafe` dans `Compiler.cs` utilisant `instInfo.RegisterUse.Write.GprMask`.
2. **`adapt_translator_cache_compact`** (`exp10` ; `TranslatorCache.cs`) : remplacement de l'`IntervalTree` par nœud objet par des blocs triés SoA de 128 entrées (`ulong[] Starts`, `uint[] Sizes`, `T[] Values`, repli `_largeSizes`, élagage `_maxEntrySpan`), 0 objet Gen2 par nœud.
3. **`adapt_tracking_volatile_fastpath`** (`exp06`, `exp12`, `exp16`, `exp17b` ; 3 fichiers `Ryujinx.Memory/Tracking`) : préservation de `_volatile` à travers `RegisterAction`/`PrepareRegisterAction` (en maintenant `PROT_NONE` strict), déplacement de `UpdateVolatileAfterReprotect` sous `TrackingLock` dans `RegionHandle.Reprotect`, nettoyage inconditionnel du bit volatil dans `ClearVolatile`, déduplication `_region0` hôte sous `_extraRegions == null` dans `ReprotectAfterDirtyClearUnlocked`, chemin rapide O(1) `_volatileBitmap` + fusion de plages contiguës dans `MultiRegionHandle`, et chemin rapide RW déjà dirty dans `VirtualRegion.Signal`.
4. **`adapt_hle_audio_zero_alloc`** (`exp13`, `exp17b` ; 3 fichiers `Ryujinx.Audio`, 2 fichiers `Ryujinx.HLE`) : pool borné sur `HardwareDeviceSessionOutputBase` strictement gardé par `AudioBuffer.IsSampleBufferPooled` et `CopiesBufferDataSynchronously` + scratch converti/registre réutilisable sur `CompatLayerHardwareDeviceSession` (préservant `HardwareDeviceImpl._buffer`, le downmix 5.1 → stéréo et les backends asynchrones) ; `stackalloc int[]` + `ArrayPool<KSynchronizationObject>` (`try/finally`) dans `Syscall.ReplyAndReceive*` et surcharge zéro-alloc `System.Span<ulong>`/`System.ReadOnlySpan<ulong>` dans `KServerSession.GetReceiveList`.
5. **`adapt_bindless_paged_pressure`** (`exp06`, `exp07`, `exp11`, `exp17b` ; 2 fichiers `GAL`, 5 fichiers `Gpu`) : `SupportsSeparateComputeBindPoint` propagé à travers `IRenderer`/`ThreadedRenderer`/`TextureManager`/`BufferManager` (avec `_cpBindingsManager.Rebind()` dans `TextureManager.Rebind()` sur bascule de canal GPU), bitmap `_dirtyPageEpochs` 512 pages + expiration `_coldPinned` dans `TexturePool`, reconstruction paginée zéro-LOH `TryUpdateFromPoolPaged` + `TrimLargeScratchOnPressure` dans `TextureBindingsArrayCache`, et seuil adaptatif de libération des textures froides sous pression dans `GpuContext` (`60s -> 25s/20s/15s`).
6. **`adapt_paged_bindless_arrays_vk`** (`exp05b`, `exp08`, `exp17b` ; `ImageArray.cs`, `TextureArray.cs`) : pagination SOH 1024 slots de `ImageArray` + suppression du champ redondant `TextureRef.Storage` + `WritePagedDescriptorSet` coalescé, et `TextureArray.WriteRuns` par lots (`Batch=64`, `StagingCap=8192`) avec drapeau sûr `bool lastWasStaged` (sans soustraction de pointeur).
7. **`adapt_descriptors_and_pools_p16`** (`exp04`, `exp05b`, `exp09`, `exp17b` ; 6 fichiers `Vulkan`) : `CommandBufferPool.IsRecording(cbIndex)` corrigeant `PipelineLayoutCacheEntry.TrimDescriptorSets` (`288 -> 0` sets coincés) + nettoyage `_dsCacheCursor`/`_payloadSlots` sur `trimmedLastCb`, cache payload LRU 16 slots à pas paresseux (`64..2048 o`) + préfixe compatible Vulkan §14.2.2 + clé `_pdTemplates` par `(PipelineBindPoint, long)`, `SharedDescriptorPoolManager` à `SharedMaxSets=32` avec paliers 3 bits par type, `RetireWithoutRecycle()` sous pression, `Epoch` atomique (`Interlocked`/`Volatile`) et `TrimIdlePools` branché dans `PipelineLayoutCache.TrimDescriptorSetsIfDue`, court-circuit `Initialize` vide, clamp `Vk.WholeSize` dans `UpdateBuffer`, dimensionnement `Constants.MaxPushDescriptorBinding` dans `UpdateAndBindUniformBufferPd`, et push descriptors compute compacts dans `ShaderCollection`.
8. **`adapt_renderpass_continuity_p16`** (`exp02`, `exp03`, `exp06`, `exp15`, `exp16`, `exp17b` ; 13 fichiers `Vulkan`) : fusion des drapeaux de stage dans `RenderPassHolder.AddForcedFence`, garde `zeroMaskChanged` + `!RenderPassActive` dans `SetRenderTargetColorMasks`, dépendance CB par plage durcie 64 bits (`BufferUsageBitmap`, `MultiFenceHolder`, `BufferHolder`, `TextureView.CopyTo(BufferRange)` avec `write: true`), `CommandBufferScoped.SubmissionCount` + suivi `BufferedQuery` actif dans `PipelineFull`/`CounterQueue`/`Counters`/`VulkanRenderer` routant les resets de requêtes mi-passe sûrs sur `PreloadCbs` sans hasard `VUID-vkCmdBeginQuery-None-00807`, continuité de cibles identiques sans `AttachmentAutoFlush` dans `PipelineBase.SetRenderTargets` (`IsMainPipeline`) + `FramebufferParams` (`_colorsCanonical != null`), invalidation `_vertexBuffersDirty` sous `SupportsExtendedDynamicState` dans `SignalInlineClearDirty`, et report TBDR `ShouldFlushDraw` plafonné à 2048 dessins par passe.

### 19.3 Double relecture adverse indépendante, tests ciblés et contrat

- **Deux relectures adverses indépendantes à contexte frais** :
  - **Revue 1 (CPU / JIT / Mémoire / Audio / HLE)** : codegen ARM64 JIT (`InstEmitSystem`, `NativeContext`, `TranslatorStubs`, `InstEmitMemory`, `Compiler`), `TranslatorCache<T>`, `Syscall.cs`, `KServerSession.cs` et bit-math `MultiRegionHandle` vérifiés sains ; **2 bloquants** (`HardwareDeviceImpl` direct `QueueBuffer` + `CopiesBufferDataSynchronously`), **3 majeurs** (`RegionHandle.Reprotect` `UpdateVolatileAfterReprotect` déplacé sous `TrackingLock`, `_extraRegions == null` dédup hôte, downmix 5.1 → stéréo) et **4 mineurs** tous corrigés dans `exp17b`.
  - **Revue 2 (GPU / Vulkan / MoltenVK / RAM)** : **3 bloquants** (`ResetFutureCounters` sur `PreloadCbs` filtrant les requêtes utilisées dans `Cbs`, suivi `BufferedQuery` dans `_activeQueries` sur `SubmitCommands`/helpers, `_cpBindingsManager.Rebind()` multi-canal compute), **3 majeurs** (`SignalInlineClearDirty` `_vertexBuffersDirty` sous `SupportsExtendedDynamicState`, clamp `Vk.WholeSize` + 64 bits `BufferUsageBitmap` + `TextureView.CopyTo` `write: true`, clé `(PipelineBindPoint, long)` + `MaxPushDescriptorBinding`) et **5 mineurs** (`IsMainPipeline` + `_colorsCanonical != null`, reset `_dsCacheCursor`/`_payloadSlots` sur `trimmedLastCb`, `bool lastWasStaged`, `RetireWithoutRecycle` sous pression + `Volatile`/`Interlocked` `Epoch`, plafond 2048 draws TBDR) tous corrigés dans `exp17b`.
- **Tests unitaires adversariaux dédiés (`exp17b`)** : `PASS` sur les trois suites (`[R1-BLOCKING-1/2 + R1-MAJOR-3]` Audio `HardwareDeviceImpl` / backend asynchrone / downmix 5.1 → stéréo ; `[R2-MAJOR-2]` `BufferUsageBitmap` `Vk.WholeSize` & offsets négatifs ; `[R1-MAJOR-1/2]` stress concurrent `MemoryTracking` 16 Kio `Reprotect`/`Unmap`).
- **Contrat & reproductibilité** : préparation fraîche depuis l'amont `13700519` vérifiée octet pour octet (`0` octet d'écart vs arbre candidat) ; `test/melonx_adapter_control_order_test.py` = **226 appels PASS** ; `melonx_adapter_control.control_source` = **8/8 PASS** ; `test/melonx_dma_core_contract_test.py` = **615 contrôles PASS** (`363` entrées, `287` membres, `212` changements de production) ; compilation `.NET 10 Release` réussie (`0` erreur) sur les 11 assemblages compilables hors ligne ; `adapt_jit_arena.py`, `adapt_jit_single_attempt.py`, `DualMappedNoWxCache`, `native/melonx/EmbeddedPerformanceDiagnostics.cs`, `!MoltenVkTracksArgumentBufferHazards` et `UseMTLHeap == false` intacts.

**Limites explicites : tous les chiffres ci-dessus proviennent exclusivement de bancs proxy hôtes (Linux x86_64, `.NET 10`, Mesa `llvmpipe`, validation Khronos) et d'un audit statique/dynamique du codegen ARM64. Un gain proxy et une compilation CI macOS `build-smoke` ne valident ni l'absence de crash en jeu réel sur iOS, ni 30 FPS constants, ni la survie OOM/Jetsam ou la chauffe sur iPhone 16 Pro Max (A18 Pro, 8 Go, MoltenVK 1.4.2 / Metal) — un essai physique sur l'appareil après livraison privée reste indispensable.**






---

## 20. Phase 17 — Campagne AutoResearch 30 FPS fluides et suppression des micro-saccades / LOH (3 décembre 2026)

### 20.1 Ancrage sur l'essai physique IPA 876 (Hogwarts Legacy `0100f7e00c70e000`, cœur phase 16 `39713cdd2`)

- **Constat appareil (iPhone 16 Pro Max, A18 Pro, 8 Go)** : le jeu démarre et tourne à nouveau (correctif crash `t=0 s` phase 16 validé), mais souffre de **micro-saccades fréquentes** et peine à tenir **30 FPS constants** en zone lourde.
- **Causes dominantes identifiées par les journaux IPA 876 et l'audit forensique du code** :
  1. **Tempête LOH des miroirs `BufferHolder`** (`88,97 Mo/s` sur les tampons > 64 Kio via réallocations `new byte[Size]` + copies complètes à chaque soumission).
  2. **Churn des pools de descripteurs Vulkan/MoltenVK** sous pression (`SharedMaxSets=32`, jusqu'à 6 344 / 5 227 / 4 063 pools créés/recyclés) et allocations `DescriptorImageInfo[]` par tableau d'images.
  3. **Aliasing mutable de `RenderPassCacheKey`** sur transitions MRT `2 -> 1` (`VUID-07609`/`VUID-02684` + fuite de `RenderPassHolder`) et attente active (`SpinWait`/poll 1 ms) dans `Queries/BufferedQuery.AwaitResult`.
  4. **Travail du thread GPU et tracking mémoire 16 Kio** : lookups répétés `TexturePool` par slot, parcours intégral 524 288 slots de `AppendAliasedElements` sur `aliasesMoved`, promotion volatile bloquée sur `MultiRegionHandle` (`QueryModifiedWord` ne faisait pas évoluer `_checkCount`), verrouillage du lookup `AddressSpacePartitionAllocator`, copies `GetSpanMapped` sur shaders fragmentés (`ShaderCache.IsShaderEqual`), et allocations 200 Hz du DSP Audio (`MixContext.Sort`, `MultiTapBiquadFilterCommand`) + tampons LOH `{Fs}` (`IFile`/`IStorage`).

### 20.2 Résultats du banc proxy gelé (AutoResearch v2.3.01, post-relecture)

- **Protocole** : banc proxy gelé `.NET 10 Release` / Mesa `llvmpipe` + `VK_LAYER_KHRONOS_validation` (`harness.sha256` vérifié intact avant/après ; mutant de contrôle Round 0 rejeté `rc=2` ; bruit de référence `+0,068 %`). Garde-fous durs : **49/49 cas ABI JIT `f0` (`0` violation)**, **`0` erreur de validation Vulkan**, **oracles bit-exacts** (miroirs, pixels, compute, tableaux d'images, bindings GPU, tracking mémoire, PCM audio, SVC/IPC).
- **Boucle** : 15 essais évalués (`exp01`..`exp12` dont variantes `03b`, `04b`, `08a`, `08b`, `09b` ; 11 retenus, 4 écartés dont `exp03`, `exp04`, `exp09`, et `exp11` `CollectionClass` Mach rescue écarté pour incompatibilité contrat `melonx_collection_class_test.py` + risque de race port Mach / état thermique `HostFrameConstraint`). Journal complet : [`docs/evidence/melonx-phase17-autoresearch.tsv`](melonx-phase17-autoresearch.tsv).
- **Confirmation post-relecture (5 répétitions graine `876` + 2 graines hors échantillon `12430` et `99999`, `0` erreur de garde-fou)** :
  - `phase17_proxy_index` (graine `876`, 5×) : **`100,0000 -> 24,7957`** (**−75,20 %** ; `A_FPS=0,2843`, `B_RAM=0,1354`, `C_TRACKING_CPU=0,3924`, `D_THM_GC=0,1461`).
  - Généralisation hors échantillon (3×) : graine `12430` = **`25,4854`** (−74,51 %) ; graine `99999` = **`25,2018`** (−74,80 %).
  - Métriques détaillées (graine `876`, médianes 5×) :
    - `a1_mirror_setdata_us` : `780,2 ms -> 99,1 ms` (**−87,3 %**)
    - `a3_desc_pools_churn` : `88 -> 3` (**−96,6 %**)
    - `b1_mirror_render_alloc_bytes` : `576,81 Mo -> 1,16 Mo` (**−99,80 %**)
    - `b3_desc_live_pools_after_trim` : `3 -> 1` (**−66,7 %**)
    - `b4_mirror_retained_bytes` : `7,06 Mo -> 16 Kio` (**−99,77 %**, gros tampons retenus = **`0 o`**)
    - `c1_tracking_and_flush_us` : `4,03 ms -> 3,47 ms` (**−14,1 %**, `reprotects` `2 672 -> 1 373`, **−48,6 %**)
    - `c2_hle_audio_dsp_alloc_bytes` : `204,8 Kio -> 14,4 Kio` (**−93,0 %**, DSP 200 Hz = **`0 o`**)
    - `d2_total_gc_alloc_bytes` : `579,14 Mo -> 3,32 Mo` (**−99,43 %**)

### 20.3 Les 8 adaptateurs atomiques disjoints (36 fichiers moteur)

1. **`adapt_paged_buffer_mirrors_p17`** (`exp01` + revue ; `BufferHolder.cs`, `BufferMirrorRangeList.cs`, `MultiFenceHolder.cs`) : stockage miroir hybride (SOH plat ≤ 64 Kio / pagination 2 niveaux 16 Kio via `ArrayPool<byte>.Shared` au-delà), règlement non bloquant dans `ClearMirrors(cbs)`, verrou feuille paresseux `_pendingLock`, lecture fusionnée non-render en lecture seule dans `GetData` (zéro auto-deadlock / zéro double-return `ArrayPool`), rafraîchissement du CB courant sur flush réentrant dans `UploadPendingData`, clamping 64 bits contre `int.MaxValue` et `MultiFenceHolder.HasUntrackedFence`.
2. **`adapt_descriptors_and_arrays_p17`** (`exp02`, `exp03b`, `exp04b`, `exp06` + revue ; 6 fichiers `Vulkan`) : `SharedMaxSets=128`, `MaxRecycledPerBucket=4`, signature compacte 1 bit/type + palier 2 bits avec réclamation Jetsam rapide sous `pressure == true` (`0 / 2 / 10` époques + destruction directe), cache payload O(1) à génération bornée (`<= 1 024 o`) + hachage/MRU de préfixe compatible (`PipelineLayoutCacheEntry`), scratch `DescriptorImageInfo[]` paginé mutualisé sur `VulkanRenderer` (auto-trimmé dans `PreFrame`/`Dispose`, zéro rétention d'objet), `PushImageInfos` sans copie, `StagingCap=2048` SOH et `TextureRef`/`ImageRef` `ReferenceEquals`.
3. **`adapt_renderpass_key_and_vb_p17`** (`exp05`, `exp06` ; 5 fichiers `Vulkan`) : `RenderPassCacheKey` valeur immuable 8 slots (corrige l'aliasing MRT `2 -> 1` et la fuite `RenderPassHolder`), remise à zéro de la queue `_colorsCanonical` dans `FramebufferParams.Update`, garde `RenderPassHolder.Disposed`, saut de `CreateRenderPass()` sur cibles identiques hors passe et `VertexBufferState.UpdateDirect` sans incrément/décrément atomique en régime établi.
4. **`adapt_fences_barriers_queries_p17`** (`exp06`, `exp07` + revue ; 4 fichiers `Vulkan`) : recyclage de `VkFence` dans `CommandBufferPool` (`MaxRecycledFences=32`, balayage O(1) `TrailingZeroCount`, `Dispose` verrouillé réinitialisant `_inUseMask` et `IsDisposed`), chemin rapide `[AggressiveInlining]` lecture seule dans `TextureStorage.QueueWriteToReadBarrier` (préservant `adapt_moltenvk_stage_ordering`), et attente événementielle `vkWaitForFences` (tranches 2 ms) dans `Queries/BufferedQuery.AwaitResult` avec ordre de verrous sûr et libération immédiate de `_copyFence` dans `TryGetResult`.
5. **`adapt_gpu_bindings_pools_p17`** (`exp08a` + revue ; 3 fichiers `Gpu/Image`) : `DeltaLogCapacity=16384` + époques de pages volatiles `GetSlotPageEpoch` sur `TexturePool`, cache scalaire par page dans `TextureBindingsManager` (`poolHits` `51 200 -> 3 200`, −93,75 %), et balayage épars sur `_itemPages` uniquement dans `CacheEntry.AppendAliasedElements` (`aliasesMoved == true`) + tampons delta SOH à croissance paresseuse.
6. **`adapt_gpu_memory_shaders_p17`** (`exp08b`, `exp12` + revue ; 7 fichiers `Gpu`) : `DmaClass.TryReadBackIntoBuffer` `HostSyncFlags.Force | HostSyncFlags.Strict`, latch `volatile bool _hasFlushed` sur `Buffer` propagé par `baseBuffers` (actif sur iOS `UnifiedMemory` et buffers `Copy`, corrigeant le code mort `BackingState.HasFlushed`) + suppression d'un `PD.Track(BufferLoad)` redondant, `_multiRangeOverlaps` réutilisable dans `BufferCache`, lecture rapide `EnterReadLock` dans `VirtualRangeCache.TryGetOrAddRange`, comparaison page par page zéro-alloc `MemoryManager.SequenceEqualMapped` pour `ShaderCache.IsShaderEqual`, et `GetReadOnlyRegion` poolé dans `ShaderSpecializationState` avec invalidation du `cachedSamplerBuffer` aliasé avant `Dispose`.
7. **`adapt_tracking_partition_p17`** (`exp09b` + revue ; `MultiRegionHandle.cs`, `RegionHandle.cs`, `AddressSpacePartitionAllocator.cs`) : `_queryEpoch` par poignée dans `MultiRegionHandle` + `CheckCountForInfrequentSmall=12` (`<= 16 Kio`, `3` conservé au-delà) avec maintien immédiat `Dirty=true`/`ReadAndWrite` à la promotion volatile, et snapshot immuable `Mapping[]` trié sans verrou en recherche binaire dans `AddressSpacePartitionAllocator.Block.VirtualMemoryEvent`.
8. **`adapt_audio_dsp_hle_fs_p17`** (`exp10`, `exp12` + revue ; 2 fichiers `Audio`, 3 fichiers `HLE`) : tri par insertion décroissant en place (`uint`) dans `MixContext.Sort` + réutilisation des tableaux dans `MultiTapBiquadFilterCommand` (`dsp` `190 400 -> 0 o`), `KMemoryInfo.Pool.Release` dans `Syscall.QueryMemory` + court-circuit `Logger.Warning == null` dans `OutputDebugString`, et lectures/écritures chunkées SOH 64 Kio `ArrayPool<byte>.Shared` dans `FileSystemProxy/IFile.cs` et `IStorage.cs` avec garde `GetSize` (`OutOfRange` tout-ou-rien) et `bytesRead = 0` sur erreur.

### 20.4 Double relecture adverse indépendante, tests unitaires adversariaux et contrat

- **Revue adverse 1 (`Ryujinx.Graphics.Vulkan`, contexte frais)** : **3 bloquants** (auto-deadlock / race `ArrayPool` dans `BufferHolder.GetData`, purge `_mirrors` + rafraîchissement CB sur flush réentrant dans `ClearMirrors`/`UploadPendingData`, inversion AB-BA `copyFence._lock` / `_commandBuffers` dans `BufferedQuery.AwaitResult`), **3 majeurs** (débordement `int.MaxValue` dans `ClearMirrors`/`BufferMirrorRangeList`, réclamation lente sous pression Jetsam dans `DescriptorSetManager.TrimIdlePools`, rétention `_copyFence` dans `TryGetResult` + teardown `CommandBufferPool.Dispose`) et **5 mineurs** (dont warning CS0414 `_totalCommandBuffersMask`) — **100 % corrigés**.
- **Revue adverse 2 (`Gpu`/`Memory`/`Cpu`/`Audio`/`HLE`, contexte frais)** : **1 bloquant** (use-after-free `cachedSamplerBuffer` aliasé dans `ShaderSpecializationState`), **2 majeurs** (`BufferBackingState.HasFlushed` toujours `false` sur iOS `UnifiedMemory` remplacé par `Buffer._hasFlushed` `volatile` ; écriture partielle `IStorage.Read` sur `OutOfRange` corrigée via garde `GetSize`) et **5 mineurs** — **100 % corrigés**.
- **Suite de tests unitaires adversariaux dédiée** (`/tmp/melonx-p17-adv-tests`, `.NET 10 Release` + `VK_LAYER_KHRONOS_validation`) : **12/12 PASS** (`0` erreur de validation Vulkan), couvrant `BufferMirrorRangeList` `int.MaxValue`, `BufferHolder.GetData` render-thread sans auto-deadlock & stress concurrent non-render, `UploadPendingData` > 64 Kio, `RenderPassCacheKey` MRT `2->1->2` + `Dispose`, `DescriptorSetManager` trim pression vs chaud, `BufferedQuery` cycle de vie, promotion volatile `<= 16 Kio` vs `> 16 Kio`, lookup concurrent `AddressSpacePartitionAllocator`, `MixContext.Sort` (`0 o`), `MultiTapBiquadFilterCommand` (`0 o`), `MemoryManager.SequenceEqualMapped` fragmenté (`0 o`) et `Buffer.HasFlushed` sous `UnifiedMemory` + `baseBuffers`.
- **Contrat & reproductibilité** : préparation fraîche depuis l'amont `13700519` vérifiée octet pour octet (`0` octet d'écart vs arbre validé) ; `test/melonx_adapter_control_order_test.py` = **234 appels PASS** ; `control_source` = **8/8 PASS** ; `test/melonx_dma_core_contract_test.py` = **619 contrôles PASS** (`371` entrées, `295` membres, `220` changements de production) ; invariants préservés (`adapt_jit_arena.py`, `adapt_jit_single_attempt.py`, `DualMappedNoWxCache`, `native/melonx/EmbeddedPerformanceDiagnostics.cs`, `adapt_collection_class.py`, `!MoltenVkTracksArgumentBufferHazards`, `UseMTLHeap == false`, résolution native `1×` et caches disque).

**Limites explicites : les résultats ci-dessus proviennent d'un banc proxy hôte Linux x86_64 (`.NET 10`, Mesa `llvmpipe`, validation Khronos) et de tests unitaires ciblés. Les 30 FPS constants sans micro-saccades, `phys_footprint` et la chauffe réelle sur iPhone 16 Pro Max (A18 Pro, 8 Go, MoltenVK / Metal) restent non mesurés jusqu'à l'essai physique après livraison privée.**

---

## 21. Phase 18 — Campagne AutoResearch 300/300 : compilation à froid (cache vide), RAM unifiée et suppression des saccades (3 décembre 2026)

### 21.1 Ancrage sur l'essai physique IPA 877 (Hogwarts Legacy `0100f7e00c70e000`, cœur phase 17 `50c8da7f9`)

- **Objectif mainteneur** : atteindre **30 FPS constants** sur Hogwarts Legacy (notamment en zone lourde) sur **iPhone 16 Pro Max (A18 Pro, 8 Go UMA, MoltenVK 1.4.2)** avec priorité explicite sur la **RAM / mémoire unifiée**, les **saccades/gels**, et la **fluidité dès la première partie avec un cache de pipelines vide**.
- **Causes structurelles identifiées sur les journaux IPA 877 (PID 26671) et l'audit forensique du moteur** :
  1. **Gels de compilation à froid (cache vide)** : `hasShaderWrites` forçait des compilations synchrones sur le fil de rendu ; `IsCriticalOffscreenTarget` bloquait des cibles offscreen entièrement réécrites à chaque image ; `PipelineCacheManager` prenait le verrou principal sur un cache principal vide (`MainLookupLockWait`) ; `PipelineState.CanonicalizeVertexInput` générait jusqu'à 34 variantes par programme faute de masque des locations SPIR-V réellement consommées ; warm-ups redondants et doublons entre programmes frères ; un seul worker de compilation d'arrière-plan.
  2. **Pression RAM / UMA & LOH** : `7 699` blocs `VkImage` dédiés (`411 -> 844 Mio`) sans sous-allocation ségrégée pour les petites images/compressées ; croissance des pools de descripteurs (`227 Mio` vs `130 Mio` en 876) et taux de miss élevé dans la zone UE4 `1 024–2 048 o` (`225 896` sets / `1 005 ms` sur 5 s) ; churn LOH sur `MemoryOwner<T>`, `Texture._currentData` et `CodeWriter` (`> 2 048` instructions ARM64/ARM32) ; rétention des entrées inactives de `TextureBindingsArrayCache`.
  3. **Saccades `FlushSliceRange` / TBDR / soumissions** : régression `texFlushAction` / `RegisterAction` / `FlushSliceRange` (+590 % en 877) due aux lectures tranche par tranche ; ruptures de passes TBDR sur miroirs VB 64–256 Kio et `AutoFlushCounter` trop agressif.

### 21.2 Résultats du banc proxy gelé (AutoResearch v2.3.01 — exactement 300/300 essais vérifiés)

- **Protocole** : banc proxy gelé `.NET 10 Release` / Mesa `llvmpipe` + `VK_LAYER_KHRONOS_validation` (`harness.sha256` 4/4 OK à chaque jalon ; bruit de référence `99,3568`, ±0,65 % ; mutant de contrôle Round 0 rejeté `rc=2` sur `guard_static_bake_protected_ok=false`). Garde-fous durs : **49/49 cas ABI JIT `f0` (`0` violation)**, **`0` erreur de validation Vulkan**, protection `static-bake`, oracle vertex-input (`mat4`/`dvec4`/`OpSpecConstant`), garde `RequiresDedicatedAllocation`, zéro fuite `NativeMemory`, oracles pixels/compute/textures/tracking/audio/IPC et cycle de relance teardown/relaunch.
- **Boucle (4 vagues parallèles disjointes, `1..300` contigus)** : **300 essais distincts vérifiés** (**`KEEP=163`**, **`DISCARD=137`**). Journal complet : [`docs/evidence/melonx-phase18-autoresearch.tsv`](melonx-phase18-autoresearch.tsv).
  - Vague 1 (`1..90`) : `100,0000 -> 14,0995` (−85,90 %)
  - Vague 2 (`91..180`) : `14,0995 -> 12,7274` (−87,27 %)
  - Vague 3 (`181..260`) : `12,7274 -> 11,8886` (−88,11 %)
  - Vague 4 (`261..300`) : W4A (`CodeWriter` hybride SOH+Native zéro-LOH `−4,19 Mio` allocs managées, `PcmHelper` SIMD, 8 durcissements) + W4B (**12 ablations causales leave-one-out** + 6 durcissements concurrence/ABA/bornes/teardown).
- **Confirmation post-relecture & post-tests unitaires (5× graine `877`, 3× hors échantillon `12430` et `99999`)** :
  - `phase18_proxy_index` (graine `877`, 5× post-tests) : **`100,0000 -> 12,2235`** (**−87,78 %** ; `A_COLD_PIPELINE=0,10105` **−89,9 %**, `B_RAM_UMA=0,04848` **−95,2 %**, `C_STUTTER_FPS=0,25107` **−74,9 %**, `D_GPU_TBDR=0,06455` **−93,5 %**, `E_THERMAL_STAB=0,24271` **−75,7 %** ; `0` erreur Vulkan, `0/49` violation JIT ABI `f0`, `0` fuite native ; note transparente : 1/5 réplique présente le hash `7FAB7795AE2A8325` issu du tampon `uboTbdr` non initialisé du harnais gelé `Program.cs:1422`, prouvé déterministe à 100 % par le test unitaire dédié Test 10).
  - Hors échantillon post-relecture (3×) : graine `99999` = **`12,0273`** (`GUARDS: []`, 3/3 PASS) ; graine `12430` = **`12,5989`** (2/3 exact `B3758FC656EF9F25`, 1/3 même artefact `uboTbdr` non initialisé du harnais gelé).
  - Métriques détaillées (graine `877`, médianes 5×) :
    - `a1_cold_render_stall_ms` : `551,10 -> 51,61 ms` (**−90,6 %** ; `shaderwrites_blocks=0`, `offscreen_blocks=0`, `mainlock_wait=0,77 ms`)
    - `a2_cold_first_use_p99_ms` : `22,00 -> 11,76 ms` (**−46,6 %**, 2 workers)
    - `a3_vertex_input_variants` : `24 -> 1` (**−95,8 %**) ; `a4_wasted_compile_work` : `22 -> 1` (**−95,5 %**)
    - `b1_image_dedicated_blocks_and_overhead_bytes` : `13,24 -> 9,14 Mio` (**−30,9 %** ; blocs dédiés `-> 0`, `1` bloc mutualisé)
    - `b2_desc_pool_memory_bytes` : `3,75 Mio -> 30,8 Kio` (**−99,2 %** ; pools vivants `7`)
    - `b3_loh_and_binding_alloc_bytes` : `15,44 Mio -> 74,9 Kio` (**−99,5 %** ; LOH `MemoryOwner` = `0 o`, `Texture._currentData` = `256 o`)
    - `b4_cold_pool_retained_bytes` : `512 -> 1` (**−99,8 %** ; `idle_pool_entries=0`)
    - `c1_flush_and_strict_sync_cost` : `134,65 -> 14,95` (**−88,9 %** ; `flush_submits=2`, `strict_syncs=4`, `regaction_alloc=0 o`)
    - `c2_descriptor_write_us_and_sets` : `960,20 -> 179,99` (**−81,3 %** ; `sets_written=23`)
    - `c3_gc_alloc_and_pause_proxy` : `41 876 -> 31 835` (**−24,0 %**, allocs managées `16,22 Mio`, seul Gen2 restant issu des fixtures du harnais `Gate F0`)
    - `d1_same_fb_pass_resumes` : `12 -> 1` (**−91,7 %**, `resumes_draw/bufset/vb=0`) ; `d2_barriers_and_autoflush` : `32 -> 1` (**−96,9 %**)
    - `e1_submits_and_wakeups` : `118 -> 8` (**−93,2 %**) ; `e2_total_cpu_ms` : `1 926,8 -> 1 674,2 ms` (**−13,1 %**)

### 21.3 Ablation causale leave-one-out (W4B `w4b_01..w4b_12`, base vague 3 = `11,8886`)

| Exp | Mécanisme retiré individuellement | Score ablaté | Coût du retrait | Verdict |
| --- | --- | ---: | ---: | --- |
| `w4b_01` | Warm-up détaché `hasShaderWrites` (`VulkanRenderer`) | `16,0883` | **`+4,1997`** | Nécessaire |
| `w4b_02` | Régénération offscreen plein écran (`FramebufferParams`/`PipelineBase`) | `15,1517` | **`+3,2631`** | Nécessaire |
| `w4b_03` | Contournement verrou cache principal vide (`PipelineCacheManager`) | `20,0676` | **`+8,1790`** | Nécessaire |
| `w4b_04` | Masque locations SPIR-V (`PipelineState.CanonicalizeVertexInput`) | `16,3346` | **`+4,4460`** | Nécessaire |
| `w4b_05` | Skip warm-up à froid & dédup frères en vol (`ShaderCollection`) | `15,7811` | **`+3,8925`** | Nécessaire |
| `w4b_06` | 2e worker de compilation d'arrière-plan (`BackgroundCompilationScheduler`) | `13,2931` | **`+1,4045`** | Nécessaire |
| `w4b_07` | `DynamicExtendedState2` (`VulkanRenderer`) | `13,2080` | **`+1,3194`** | Nécessaire |
| `w4b_08` | Réutilisation descripteurs inter-CB (`PipelineLayoutCacheEntry`/`DescriptorSetUpdater`) | `13,8088` | **`+1,9202`** | Nécessaire |
| `w4b_09` | Backing natif zéro-LOH `MemoryOwner<T>` (`Ryujinx.Common`) | `18,5890` | **`+6,7004`** | Nécessaire |
| `w4b_10` | Empreinte 128 bits `Texture._currentDataHash` (`Ryujinx.Graphics.Gpu`) | `13,6932` | **`+1,8046`** | Nécessaire |
| `w4b_11` | Sous-allocation `DepthStencil <= 48 Kio` (`MemoryAllocator`/`TextureStorage`) | `12,2700` | **`+0,3814`** | Nécessaire |
| `w4b_12` | Continuité passe TBDR & `AutoFlushCounter` (miroir VB 256 Kio après revue) | `30,3100` | **`+18,4214`** | Nécessaire |

### 21.4 Les 8 adaptateurs atomiques strictement disjoints (65 fichiers moteur, 7 nouveaux membres amont)

1. **`adapt_cold_pipeline_and_spirv_vi_p18`** (14 fichiers `Vulkan`) : warm-up asynchrone détaché `hasShaderWrites` (gating `DetachPlayTimeWarmUps`), vérification stricte de réécriture plein écran (`Draw` non indexé 3–4 sommets, `!BlendEnable`, masque RGBA explicite, `!StencilTestEnable`, `&=` sur tous les attachements), contournement du verrou principal à cache vide gardé par `_primaryCacheReadyFlag` + `HasUsableSnapshot`, parseur SPIR-V zéro-alloc des locations vertex-input (gérant `mat4`, `dvec4` 2 slots et repli `uint.MaxValue` sur `OpSpecConstant`), cache borné `<= 256` de `VkShaderModule` (`CachedShaderModule.Destroyed`), `HelperShader` paresseux, `FormatCapabilities` release/acquire ARM64 (`Volatile`), `ExtendedDynamicState` par défaut et clamp `LineWidth = 1f`.
2. **`adapt_descriptors_cross_cb_and_pools_p18`** (5 fichiers `Vulkan`) : cache de contenu de descripteurs inter-CB (`<= 2 048 o` UE4) avec table d'indices O(1) et hachage SIMD, paliers de pools partagés par type + isolation du pool manuel, rebind complet des sets inférieurs conforme Vulkan §14.2.2 quand `firstSet > compatPrefix`, chemin rapide UBO/SSBO, et `ResourceArray.IsBound` (`Volatile.Read(_bindCount) > 0`).
3. **`adapt_image_suballoc_and_dedicated_p18`** (6 fichiers `Vulkan`) : pools ségrégés pour petites images et textures compressées respectant `RequiresDedicatedAllocation`, `RenderPassHolder` sûr sur attachements MRT dupliqués, élargissement `BarrierBatch`, et pacing TBDR `AutoFlushCounter`.
4. **`adapt_slice_flush_and_staging_p18`** (10 fichiers `Vulkan`) : `TextureView.GetDataSliceRange` groupé avec tampon de staging réutilisable protégé par bail de réentrance `_renderSliceFlushInUse` et `PinnedSpan` sur `NativeMemory` hors fil de rendu, miroir VB TBDR élargi à 256 Kio (`VertexBufferState`) sans préchargement mi-passe à risque WAR/RAW + `Auto<T>.EnsureWaitable` atomique, upload mono-plage, et optimisations `CommandBufferPool`/`FenceHolder`/`MultiFenceHolder`/`SyncManager`.
5. **`adapt_gal_slice_and_bound_interfaces_p18`** (6 fichiers `GAL`) : interfaces NativeAOT-safe `ISliceRangeReadableTexture` et `ITextureArray`/`IImageArray.IsBound` (zéro réflexion, `TextureReleasedException` directe) relayées par `ThreadedTexture`/`ThreadedTextureArray`/`ThreadedImageArray`.
6. **`adapt_gpu_flush_hash_and_bindless_p18`** (8 fichiers `Gpu`) : `TryFlushSliceRangeBatched` gardé sur `ScaleFactor == 1f` et stride aligné 4 o, empreinte 128 bits `Texture._currentDataHash`, éviction des entrées inactives `TextureBindingsArrayCache` gardée par `IsBound`, délégué `RegisterAction` mis en cache et dépendances zéro-alloc `TextureGroupHandle`, époque de flush `Buffer` (`ulong.MaxValue` sentinelle) et synchronisation stricte cadencée (`DmaClass`/`BufferCache`/`GpuContext`).
7. **`adapt_memory_owner_and_tracking_p18`** (8 fichiers `Common`/`Memory`) : `MemoryOwner<T>` hybride SOH + `NativeMemory` zéro-LOH à `Dispose()` strictement idempotent multi-fil (sans recyclage d'instances coquille), chemins rapides `RangeList`/`RangeListBase`/`NonOverlappingRangeList` et optimisations `ConcurrentBitmap`/`MemoryTracking`/`MultiRegionHandle`/`RegionHandle`.
8. **`adapt_jit_codewriter_audio_hle_p18`** (8 fichiers `Audio`/`Cpu`/`HLE`) : `CodeWriter` hybride SOH (≤ 2 048 instructions) + `NativeBacking` zéro-LOH avec routage complet d'`Assembler` (`CodeGen/Arm64/Assembler.cs`) par `CodeWriter` (préservant `MarkLabel`/branches sur les fonctions > 2 048 instructions et supprimant tout UAF sur `CompiledFunction.Code`), réutilisation scratch `Arm32/Target/Arm64/Compiler.cs`, `PcmHelper` SIMD (`Vector128` bit-exact Float/Pcm8/Pcm32) + DSP zéro-alloc, et IPC HLE zéro-alloc (`Syscall`/`KServerSession`).

### 21.5 Double relecture adverse indépendante, tests unitaires adversariaux et contrat

- **Revue adverse 1 (18 fichiers Vulkan pipelines/shaders/descripteurs, contexte frais)** : **4 bloquants** (`PipelineCacheManager` contournement pendant chargement disque `.vkpc`, `IsFullTargetDrawCoverage` trop permissif sur blend/masque/MRT, race ARM64 `FormatCapabilities`, double `vkDestroyShaderModule` + fuite high-water-mark `_shaderModuleCache`), **5 majeurs** (dont Vulkan §14.2.2 rebind sets inférieurs et `VUID-vkCmdSetLineWidth` clamp `1f`) et **5 mineurs** — **100 % corrigés** (+ 2 warnings `CA2265` nettoyés).
- **Revue adverse 2 (39 fichiers RAM/Flush/TBDR/JIT/HLE, contexte frais)** : **5 bloquants** (UAF `CompiledFunction.Code` via `try/finally { writer.Clear(); }`, aléas WAR/WAW/RAW de `CanPreloadMidPass` remplacé par miroir VB TBDR 256 Kio sans risque, `PinnedSpan` hors fil de rendu sur `MemoryOwner` non épinglé remplacé par `NativeMemory`, réflexion `GetDataSliceRange` remplacée par `ISliceRangeReadableTexture` NativeAOT-safe, réentrance du tampon de flush protégée par bail `_renderSliceFlushInUse`), **7 majeurs** (dont suppression du recyclage d'instances `MemoryOwner`, `IsBound` sur `ITextureArray`/`IImageArray`, garde MRT dupliqués `RenderPassHolder`, garde `ScaleFactor != 1f` + alignement 4 o, sentinelle `ulong.MaxValue` sur `Buffer`) et **5 mineurs** — **100 % corrigés**.
- **Suite de tests unitaires adversariaux dédiée** (`/tmp/melonx-p18-tests`, `.NET 10 Release` + `VK_LAYER_KHRONOS_validation`, **0 Warning, 0 Error**) : **12/12 PASS (`0` erreur de validation Vulkan)**. Cette suite a également permis de détecter et corriger un défaut réel dans `CodeGen/Arm64/Assembler.cs` (qui passait encore par `writer.GetList()` au lieu de `CodeWriter`, brisant `MarkLabel` au-delà de 2 048 instructions). Couverture : `CodeWriter` > 2 048 insns zéro-UAF + patch label `Assembler` à travers le débordement natif ; stress 8 fils + double-`Dispose` `MemoryOwner<byte>` (`0` fuite) ; `PcmHelper` SIMD bit-exact ; parseur SPIR-V (`dvec4` 2 slots, `OpSpecConstant`, corrompu) ; `FormatCapabilities` 8 fils ; `PipelineCacheManager._primaryCacheReadyFlag` ; borne `<= 256` `VkShaderModule` ; `IsCriticalOffscreenTarget` (blend/masque/plein écran) + `LineWidth` + MRT dupliqué ; `GetDataSliceRange` (2DArray, 3D, R8 1-BPP 3×3 stride 4 o, réentrance, GC Gen2 compactant hors fil, `TextureReleasedException` directe) ; miroir VB TBDR 256 Kio (`0` rupture de passe, pixel blanc exact) ; switch layout Vulkan §14.2.2 (`0` VUID) ; `TextureArray.IsBound`.
- **Contrat & reproductibilité** : préparation fraîche depuis l'amont `13700519` vérifiée octet pour octet (**`0` octet d'écart** vs arbre validé) ; `test/melonx_adapter_control_order_test.py` = **242 appels PASS** ; `control_source` = **8/8 PASS** ; `test/melonx_dma_core_contract_test.py` = **625 contrôles PASS** (`379` entrées, `302` membres, `227` changements de production) ; `test/melonx_dependency_recovery_test.py` = **24 contrôles PASS** ; 13 assemblages `.NET 10 Release` compilés hors ligne (`0` erreur) ; invariants préservés (`adapt_jit_arena.py`, `adapt_jit_single_attempt.py`, `DualMappedNoWxCache`, `native/melonx/EmbeddedPerformanceDiagnostics.cs`, `adapt_collection_class.py`, `!MoltenVkTracksArgumentBufferHazards`, `UseMTLHeap == false`, résolution native `1×` et caches disque).

**Limites explicites : toutes les mesures ci-dessus proviennent d'un banc proxy hôte Linux x86_64 (`.NET 10`, Mesa `llvmpipe`, validation Khronos) et de tests unitaires ciblés. La fluidité dès le premier lancement à cache vide, les 30 FPS constants sans saccades, `phys_footprint`, la survie OOM/Jetsam et la chauffe sur iPhone 16 Pro Max (A18 Pro, 8 Go, MoltenVK 1.4.2 / Metal) restent non mesurés sur appareil jusqu'à l'essai physique après livraison privée.**

---

## 22. Phase 19 — Référentiel direct A18 Pro (`autoresearch_a18pro.py`) et contre-expertise des régressions Phases 13–18 (4 décembre 2026)

### 22.1 Changement de méthodologie et audit forensique Phases 13–18 (R1–R9)

- **Référentiel exclusif (`AGENTS.md §6`)** : profil exécuté via `python3 tools/autoresearch_a18pro.py profile MeloNX` ; **chaque hypothèse individuelle** évaluée par **3 paires A/B indépendantes** sur le code réel compilé contre son parent immédiat via `python3 tools/autoresearch_a18pro.py compare <manifest-local.json>` (mode `host`, verdict maximal `PROXY_CANDIDAT` — jamais `DEVICE_VALIDATED`, zéro score composite, zéro extrapolation FPS, zéro bonus de drapeau/regex).
- **Contre-expertise R1–R9 des régressions Phases 13–18** (ancrée sur les journaux privés Hogwarts Legacy `0100f7e00c70e000` IPA 879 / base `a8118510e` et holdout IPA 877) :
  - **R1 (`k=43`)** — Préservation du cache disque chaud de pipelines (`150,68 Mio`) et compilation shader : désactivation de `DynamicExtendedState2`, suppression de `DynamicState.LineWidth` (valeur canonique `1f` dans `PipelineConverter`/`PipelineState`) et du masque SPIR-V synchrone des locations VI ; rétablissement de la compilation asynchrone des shaders SPIR-V **uniquement pour les entrées issues du cache disque** (`fromCache == true`, gameplay conservé synchrone sur le chemin rapide sans allocation) ; retour à `1–2` workers bornés à priorité `BelowNormal` (`Math.Clamp(ProcessorCount / 3, 1, 2)` ; `ProcessorCount / 4` = 1 worker pipeline sur A18 Pro) ; plafonnement `MaxCachedShaderModules = 32` et suppression de ~450 lignes mortes de parseur SPIR-V VI.
  - **R2 (`k=48`)** — Descripteurs Vulkan : retrait complet du cache inter-CB Phase 18 (`crossCbEligible = false` aux 4 sites de `DescriptorSetUpdater` + ~500 lignes mortes supprimées), battu en A/B par le modèle pur P17 + `SharedMaxSets = 128`, 4 paliers puissance de 2, correction de `TrimIdlePools` et templates partagés `GetOrCreateTemplates` (`w1_el 35,37 -> 30,71 ms`, `w1_alloc 10 035 -> 4 240 o` −58,8 %, `w1_pools_live 4 -> 2`).
  - **R3 (`k=49`)** — Pression mémoire Vulkan `VkImage` : réduction du slab `TextureStorage` `poolClass=2` (`<= 64 Kio`) `1 Mio -> 512 Kio` en gardant `poolClass=3 = 2 Mio` et `poolClass=5 = 2 Mio` (évite le piège `pooled-free` 65–89 Mio de Build 879 sans doubler les `vkAllocateMemory` de streaming ; `w6_post_evict_img_pooled_free` `864 000 -> 339 712 o` [0,324 Mio], `ded_img=4`).
  - **R4 + R6 (`k=45`)** — GC et JIT : suppression du `GC.Collect(2, blocking: true)` bloquant dans `Switch.OnHostPressure` (conservation du `CompactOnce` non bloquant) et retour de `CodeWriter.cs`/`Assembler.cs` au modèle SOH 64 Kio Phase 15 (`List<uint>` sans `NativeBacking` ni finaliseur ; `f0 = 0/49` violation ABI JIT).
  - **R5 (`k=44`)** — `MemoryOwner<T>` : suppression de `NativeMemory`, `MemoryManager<T>` et du finaliseur `~MemoryOwner()` introduits en Phase 18 ; retour au pur `ArrayPooling` managé (`SpareIdleMilliseconds = 5000`, `MaxSpareBytes = 16 Mio`, `MaxPooledBytes = 32 Mio`, `MinSpareBytes = 256`, sans recyclage de coquille `Holder.CachedOwner` après revue adverse).
  - **R7 (`k=47`)** — Requêtes et pacing : vidage unique de CB ouvert sur fil de rendu dans `CounterQueue.FlushTo` avant la boucle d'attente (sans `InterruptAction` bloquant dans `BufferedQuery.AwaitResult` pour éliminer tout interblocage AB-BA) et plafond `StrictSyncPacer.IntervalMs = 2,0 ms`.
  - **R8 (`k=46`)** — Staging textures & miroirs VB : rétablissement de l'anneau paresseux dédié `_textureStagingBuffer` 8 Mio (`StagingBuffer.TextureBufferSize`) et retour à `VertexBufferMaxMirrorable = 0x20000` (128 Kio), tout en conservant `Auto<T>.EnsureWaitable`.
  - **R9 (`k=50`)** — Généralisation hors Hogwarts Legacy : sortie du verrou TitleID dans `Library.cs` pour `IncrementalArrayDescriptors`, `ArrayReferenceLeases`, `OrderEncoderTransitions` et `MeasureGpu` ; désactivation des politiques mortes/réfutées (`DeferInPassReadBarriers`, `PaceStrictHostSyncs`, `SubmitPacing.Paced`) avec découplage des gardes proactives OOM textures froides (`GpuContext.cs`) et `presentDuringBacklog` (`GPFifoDevice.cs`) ; suppression de `PhysicalMemory.ReadUInt32` mort.

### 22.2 Résultats hôtes vérifiés (50/50 expériences + confirmation post-relecture)

- **Protocole** : charge dérivée des traces réelles gelées (`trace_879_primary.json`, SHA-256 `a81cf417…` et holdout `trace_877_holdout.json`, SHA-256 `967b36f7…`), harnais intact (`harness.sha256` vérifié), hôte Linux x86_64 `.NET 10 Release` + Mesa `llvmpipe` + `VK_LAYER_KHRONOS_validation`.
- **Boucle (`k=1..50`)** : **50 expériences distinctes vérifiées** (**42 `KEEP`**, **8 `DISCARD`** ; verdicts porte : `31 PROXY_CANDIDAT`, `17 NO_GAIN` retenus uniquement comme correctifs R1–R9 sans régression, `2 REGRESSION` dont `k=46` expliqué par la parité pair/impair du quantum `(q & 1) == 0`). Journal complet : [`docs/evidence/melonx-phase19-autoresearch.tsv`](melonx-phase19-autoresearch.tsv).
- **Confirmation post-relecture 3× contre la référence Round-0 (base Phase 18 / Build 879)** :
  - **Trace principale (`trace_879_primary.json`) — verdict porte : `PROXY_CANDIDAT` (`rc=0`, `0` régression, `0` erreur Vulkan, `0/49` violation JIT ABI `f0`, `teardown=True`, 8/8 oracles exacts, `w6_native_leaks=0`)** :
    - `elapsed_ns_per_work` : **`307,36 -> 114,16 ms/u` (`−62,86 %`, PASS 3/3)**
    - `cpu_ns_per_work` : **`502,29 -> 185,76 ms/u` (`−63,02 %`, PASS 3/3)**
    - `allocation_bytes_per_work` : **`511,45 -> 261,10 Kio/u` (`−48,95 %`, PASS 3/3)**
    - `allocations_per_work` : **`277,82 -> 208,18 /u` (`−25,07 %`, PASS 3/3)**
    - `wait_ns_per_work` : **`62,41 -> 9,93 ms/u` (`−84,09 %`, PASS 3/3)**
    - `compile_ns_per_work` : **`8,81 -> 7,42 ms/u` (`−15,72 %`, 3/3 améliorés, sous la dispersion de référence)**
    - Détails clés : `w1_el = 30,27 ms`, `w1_alloc = 4 199 o`, `w1_pools_live = 2`, `w2_syncwait = 0`, `w2_autoflush = 8`, `w6_post_evict_img_pooled_free = 339 712 o` (`0,324 Mio`), `ded_img = 4`, `t1_buf = 4`, transcodeur ETC2/BC7 SIMD `Vector128` 16/16 exact bit pour bit.
  - **Trace hors échantillon (`trace_877_holdout.json`) — `0` régression (`0` erreur Vulkan, `0/49` JIT ABI, `teardown=True`, 8/8 oracles exacts)** : `elapsed` `272,64 -> 121,60 ms/u` (`−54,13 %`, 3/3 améliorés ; verdict porte `NO_GAIN` sur `primary=elapsed_ns_per_work` car la dispersion brute de la référence holdout atteignait `173,5 ms` contre `147,6 ms` de gain apparié), `cpu` **`−53,16 %` (PASS 3/3)**, `alloc` **`−46,82 %` (PASS 3/3)**, `allocs` **`−26,94 %` (PASS 3/3)**, `wait` **`−44,90 %` (PASS 3/3)**.

### 22.3 Les 7 adaptateurs atomiques strictement disjoints (56 fichiers moteur, 6 nouveaux membres amont)

1. **`adapt_descriptors_and_sync_p19`** (7 fichiers `Vulkan`, 32 hunks) : descripteurs purs P17 (désactivation Cross-CB + nettoyage code mort, `SharedMaxSets=128`, 4 paliers pow2, correction `TrimIdlePools`, templates partagés `PipelineLayoutCacheEntry.GetOrCreateTemplates` avec garde `_disposed`), `SyncManager` poolé avec compteur `ActiveWaiters` / `Volatile` `_retiringCount` protégeant `Cleanup()`, `AutoFlushCounter` TBDR `6/4 ms`, et vidage CB ouvert sans interblocage dans `CounterQueue.FlushTo` / `BufferedQuery.AwaitResult`.
2. **`adapt_pipeline_cache_and_render_p19`** (11 fichiers `Vulkan`, 121 hunks) : préservation du cache chaud (`DynamicExtendedState2` OFF, retrait `DynamicState.LineWidth` et canonisation `LineWidth = 1f`, suppression du masque SPIR-V VI synchrone et de ~450 lignes mortes), compilation SPIR-V asynchrone restreinte à `fromCache == true`, workers `Math.Clamp(ProcessorCount / 3, 1, 2)` en `BelowNormal`, plafond `MaxCachedShaderModules = 32`, rétablissement `EndRenderPass()` sur passage en compute dans `PipelineBase.SetProgram` + reset `_vertexBuffers[i + 1]` au unbind, et optimisations `PipelineCacheManager`/`FramebufferParams`/`RenderPassHolder`.
3. **`adapt_textures_and_alloc_p19`** (7 fichiers `Vulkan`, 51 hunks) : `TextureStorage` `poolClass=2 = 512 Kio` (en gardant `poolClass=3/5 = 2 Mio`), anneau paresseux `_textureStagingBuffer` 8 Mio, `VertexBufferMaxMirrorable = 128 Kio`, `BufferManager.Delete` `BufferCount++`, libération `TextureBuffer.ReleaseImpl()` au changement d'identité `BufferHolder` + sync `_bufferView` sur hit, `TryGetExistingImageView()` dans `TextureView`/`TextureArray.OnMemberViewDisposed`, et garde `_uploadDepth == 0` / `_disposed` dans `BufferHolder.Dispose`/`UploadPendingData`.
4. **`adapt_gpu_memory_and_sync_p19`** (12 fichiers `Gpu`, 49 hunks) : réversion sûre du cache de saut TBO dans `Gpu/Memory/BufferManager.cs`, saut de `0` sur débordement `_virtualModifiedSequenceNumber` dans `BufferCache`, verrou unique `WriteLock` + dédup LRU dans `VirtualRangeCache`, `SupportBufferUpdater` (nouveau membre amont), découplage des gardes OOM textures froides (`GpuContext`) et `presentDuringBacklog` (`GPFifoDevice`), plafond `StrictSyncPacer = 2,0 ms`, `DmaClass`/`ComputeClass`/`ShaderCache` borné.
5. **`adapt_etc2_simd_transcoder_p19`** (5 fichiers `Graphics.Texture`, 52 hunks — 5 nouveaux membres amont) : accélération `Vector128` (NEON/SSE2) bit-exacte du transcodage `ETC2Transcoder`/`ETC2BlockEncoder` et du décodage `BCnDecoder`/`BC7Decoder`/`Block` avec contrôles de bornes d'entrée sur les méthodes `public static`.
6. **`adapt_memory_owner_and_tracking_p19`** (7 fichiers `Common`/`Memory`/`Cpu/Jit`, 61 hunks) : `MemoryOwner<T>` pur `ArrayPooling` managé sans `NativeMemory` ni finaliseur (idempotence stricte `IDisposable`, `DropSparesLocked` sur éviction primaire inactive), rétablissement du verrou `_partitions` dans `AddressSpacePartitioned.Reprotect` (sécurité 16 Kio iOS), suppression des chemins sans verrou dans `RegionHandle.PrepareRegisterAction`/`RegisterAction`, snapshot local `h0`/`h1` dans `VirtualRegion.SignalMappingChanged`, `MemoryManagerHostTracked` et suppression de `PhysicalMemory.ReadUInt32` mort.
7. **`adapt_jit_hle_and_policies_p19`** (7 fichiers `Cpu`/`HLE`/`Library`, 28 hunks) : retour de `CodeWriter.cs`/`Assembler.cs` au SOH 64 Kio Phase 15, suppression du `GC.Collect(2, blocking: true)` dans `Switch.OnHostPressure`, généralisation des politiques dans `Library.cs` hors TitleID Hogwarts Legacy, et optimisations sûres `KServerSession`/`Syscall`.

### 22.4 Double relecture adverse indépendante, tests unitaires et contrat

- **Double revue adverse à contexte frais (55+ fichiers)** : **9 bloquants** et **8 majeurs** identifiés et **100 % corrigés** avant re-mesure et génération des adaptateurs (retrait de `Holder.CachedOwner` sur `MemoryOwner`, verrou `_partitions` rétabli sur `AddressSpacePartitioned.Reprotect`, retrait des chemins sans verrou `RegionHandle`, réversion du saut TBO `Gpu/BufferManager`, retrait d'`InterruptAction` bloquant dans `BufferedQuery.AwaitResult` + flush déplacé dans `CounterQueue.FlushTo`, canonisation `LineWidth = 1f`, rétablissement `EndRenderPass()` sur compute + reset `_vertexBuffers[i + 1]`, `BufferManager.BufferCount++` dans `Delete`, `TextureBuffer.ReleaseImpl()`, `fromCache == true` sur compilation SPIR-V asynchrone, `ActiveWaiters` + `_retiringCount` dans `SyncManager.Cleanup`, garde `_uploadDepth` dans `BufferHolder.Dispose`, `TryGetExistingImageView()` dans `TextureView`/`TextureArray`, bornes `BC7Decoder`/`ETC2BlockEncoder`, wraparound `BufferCache`, verrou unique `VirtualRangeCache`, snapshot `VirtualRegion`).
- **Tests unitaires ciblés** : `TestMemoryOwnerDoubleDisposeAndConcurrency` (idempotence stricte, stress 8 fils + double-`Dispose`, `Rent(0)`), `TestEtc2AndBc7BoundsAndParity` (`ArgumentException` sur spans courts, parité BC1/BC3/BC7 non multiples de 4), `TestTrackingConcurrentRegisterAndSignal` (500/500 cycles concurrents) — **3/3 PASS**.
- **Contrat & reproductibilité** : préparation fraîche depuis l'amont `13700519` vérifiée octet pour octet (**`0` octet d'écart** vs arbre validé post-revue) ; `test/melonx_adapter_control_order_test.py` = **249 appels PASS** ; `control_source` = **7/7 PASS** ; `test/melonx_dma_core_contract_test.py` = **632 contrôles PASS** (`386` entrées, `308` membres, `236` changements de production) ; `test/melonx_dependency_recovery_test.py` = **24 contrôles PASS**.

**Limites explicites : les résultats ci-dessus proviennent exclusivement d'un banc hôte Linux x86_64 (`.NET 10`, Mesa `llvmpipe`, validation Khronos) et ne constituent qu'un verdict `PROXY_CANDIDAT`. Les FPS natifs, p95/p99, la disparition des gels/saccades, `phys_footprint`, la survie OOM/Jetsam et l'état thermique sur iPhone 16 Pro Max (A18 Pro, 8 Go, MoltenVK 1.4.2 / Metal) restent `NON_CONCLUANT` (non mesurés sur appareil) jusqu'à une campagne A/B appariée physique.**

---

## 23. Phase 20 — Correctif P0 crash SIGSEGV 11 IPA 880/881, RAM Donor UMA/LOH, transposition S2Arm Metal-natif et 51/51 expériences A18 Pro (5 décembre 2026)

### 23.1 P0 — Cause racine démontrée des 3 crashs SIGSEGV 11 (IPA 880/881, cœur `873243a83`)

Les trois crashs du 4 décembre sur `NeoStation.MeloNX.Render` (`SIGSEGV 11` dans `vkUpdateDescriptorSetWithTemplate` / `mvkUpdateDescriptorSetWithTemplate` / `writeDescriptorSetBinding`) provenaient d'un **Use-After-Free déterministe** introduit dans `PipelineLayoutCacheEntry.TrimDescriptorSets` (Phase 19, `adapt_descriptors_and_sync_p19.py`) :
- **Chemin exact du crash** : à chaque déclenchement périodique (1 s) de `TrimDescriptorSetsIfDue()` en régime normal (`!idle && !pressure`), `PipelineLayoutCacheEntry.TrimDescriptorSets` détruisait `_sharedTemplates0` et `_sharedTemplatesOverflow` via `DisposeTemplateArray(...)` (`vkDestroyDescriptorUpdateTemplate`), alors que les `ShaderCollection` vivants conservaient des références directes (`_templates`) vers ces `DescriptorSetTemplate` détruits. Au dessin suivant, `DescriptorSetUpdater.UpdateAndBindSingleTextureSegment` (crash 1) ou `DescriptorSetUpdater.UpdateAndBind` -> `DescriptorSetTemplateUpdater.Commit` (crashs 2 & 3) passait le `VkDescriptorUpdateTemplate` libéré à MoltenVK (`mvkUpdateDescriptorSetWithTemplate`), provoquant immédiatement `SIGSEGV 11`.
- **5 correctifs atomiques P0 isolés en premier (`adapt_p0_descriptor_template_lifetime_p20.py`, `E01`–`E05`)** :
  1. **`E01`** — Retrait du bloc `DisposeTemplateArray(_sharedTemplates0/_sharedTemplatesOverflow)` dans `PipelineLayoutCacheEntry.TrimDescriptorSets` (`!idle && !pressure`).
  2. **`E02`** — Synchronisation de `PipelineLayoutCacheEntry.Dispose` sous `lock (DescriptorSetLayouts)` avec vidage atomique (`Volatile.Write`) des caches de templates partagés avant `DestroyPipelineLayout` / `DestroyDescriptorSetLayout`.
  3. **`E03`** — Idempotence stricte de `DescriptorSetTemplate.Dispose` via `Interlocked.Exchange` + garde `IsDisposed` / `Template.Handle == 0` dans `DescriptorSetTemplateUpdater.Begin`/`Commit`/`CommitPushDescriptor`.
  4. **`E04`** — Correction du test de type erroné dans `DescriptorSetUpdater` (`ImageSetIndex` tableau : `ResourceType.BufferImage` au lieu de `ResourceType.BufferTexture`).
  5. **`E05`** — Report du vidage `_pendingGroups`/`_rangeScratch` dans `BufferHolder.Dispose` tant que `_uploadDepth > 0` (libération dans le `finally` de `UploadPendingData`).
- **Preuve déterministe AVANT / APRÈS (`P0Test full` sous `VK_LAYER_KHRONOS_validation`, Mesa `llvmpipe`)** :
  - **AVANT** (base Phase 19 `873243a83`) : `repro-a` et `repro-b` reproduisent de façon 100 % déterministe `VUID-vkUpdateDescriptorSetWithTemplate-descriptorUpdateTemplate-parameter` suivi d'un `SIGSEGV 11` (code de sortie `139`).
  - **APRÈS** (Phase 20, dont arbre fraîchement préparé depuis l'amont `13700519`) : **`12/12 PASS`, `0` erreur Vulkan/VUID, `TOTAL_FAILURES=0`** (4 contrôles ABI 64 bits `24/24/8/32 o`, `Test1`–`Test8` dont pixel exact `(255,0,0,255)`, stress 4 fils + `GC.Collect(2, Aggressive)`, 20 CBs recyclés, garde `ObjectDisposedException`, `BufferHolder` zéro fuite de pages, et destruction `vkDestroyDevice` sans fuite).

### 23.2 P1 — RAM Donor, UMA et réduction LOH/GC (`E32`–`E34`)

- **Audit du pont Swift `packages/melonx_internal_bridge/ios/Classes/MeloNXMemoryLease.swift`** (86 lignes) : vérifié sain (vérifie `NeoSwap_OwnerSessionActive`, `maxDonors = 4`, quarantaine sûre si `TryWithdraw()` échoue, ABI `neostation_melonx_memory_snapshot` à 3 `ulong` préservée) — **aucune modification Swift nécessaire**.
- **`E32` (`DonatedMemory.cs`, `FUNCTIONAL_FIX`)** :
  - Correction du faux épuisement Clean+Dirty : `TryAllocateCoalescedLocked` fusionne à la volée les plages contiguës d'états distincts (`Clean`/`Dirty`/`Discarded`) au lieu de déborder sur le ledger Jetsam du processus principal (prouvé : allocation `3,5 Mio` sur arène `4 Mio` 100 % libre fragmentée Clean+Dirty : `AVANT rc=1 ÉCHEC`, `APRÈS COALESCE_GOT=True ZERO_OK=True rc=0`).
  - Déplacement de `NativeMemory.Clear` hors de `_lock` (évite de bloquer tous les fils pendant les grands `memset`).
  - `InsertFreeLocked` en $O(\log N)$ par recherche binaire ; recyclage `MADV_FREE_REUSABLE` (`TryDiscard`/`TryUndiscard`, protégé par `_pendingFreeOps` contre `TryWithdraw()`) et préférence de réutilisation des pages résidentes `Dirty -> Discarded -> Clean` sur iOS/macOS UMA ; ajout de `DetailedSnapshot` (en conservant l'ABI 3-`ulong` de `Snapshot`). *Effet Darwin `MADV_FREE_REUSABLE` non mesuré hors iPhone.*
- **`E33` (`DmaClass.cs`)** : plafonnement de `_destinationScratch` à `64 Kio` SOH (`GC.AllocateUninitializedArray`) + `ref struct ScratchBuffer` sur `NativeMemory.Alloc/Free` hors LOH pour les copies partielles `> 64 Kio` (`allocBytes −98,53 %`, `elapsed −98,52 %`, **`0 o` LOH**).
- **`E34` (`DiskCacheHostStorage.cs` / `DiskCacheGuestStorage.cs`)** : `GC.AllocateUninitializedArray<byte>` au chargement et `ArrayPool<byte>.Shared` dans `AddShader` (`allocBytes −85,27 %`, `elapsed −22,31 %`, `cpu −17,62 %`).

### 23.3 P2 — Matrice de transposition S2Arm `0832–0852` (lecture seule) et audit IPA 881 / MoltenVK 1.4.2

| Principe S2Arm (`0832–0852`, lecture seule) | Équivalent Vulkan-MoltenVK MeloNX (Phase 20) | Preuve hôte (porte A18 Pro) | Coût / Risque |
| --- | --- | --- | --- |
| TBDR `MTLLoadActionDontCare` sur cibles recouvertes (`0833`) | `TextureCopy.ResolveDepthStencil` : `AttachmentLoadOp.DontCare` si `src >= dst` + `stackalloc AttachmentDescription2[2]` + cache `VkRenderPass` dans `VulkanRenderer` (`E40`) | `elapsed −26,62 %`, `cpu −23,25 %`, `allocBytes −63,46 %`, `depth_oracle_ok=True`, `0` VUID | Faible : `Load` conservé si `src < dst`, destruction propre dans `VulkanRenderer.Dispose()` |
| Réduction du verrou d'allocation & lookup O(1) (`0843`) | `MemoryAllocator._fastBlockLists` sans verrou (`memType * 32`) + `BitOperations.TrailingZeroCount` + `CollectionsMarshal.AsSpan` best-fit (`E41`) | `elapsed −18,55 %` (disp `1,12 %`), `cpu −18,60 %`, `0` VUID | Nul : double-checked lock + `Volatile.Write` sur publication |
| Élimination du travail mort par dessin / passes répétitives | `PipelineDynamicState.ReplayIfDirty` sortie rapide inlinée (`E48`), `SetVertexBuffers` fusion lookup + flush différé aligné (`E29`), diff-filtering `SetUniformBuffers`/`SetStorageBuffers` (`E46`/`E47`), suppression `InvalidateTextureCache()` erroné sur `SetTextureArray*`/`SetImageArray*` (`E50`) et `SetRenderTargets` identiques (`E51`) | `E48 −92,65 %`, `E29 −90,04 %`, `E50 −64,68 %`, `E51 −53,00 %`, `E46 −40,35 %`, `E47 −40,57 %`, `0` VUID | Faible : gardes doublons de bindings (`seenLo`/`seenHi`) et invalidations symétriques vérifiées |
| Barrières incrémentales sur membres modifiés | `TextureStorage.ModifiedRing[64]` + passe unique `delta==1` / bornée dans `TextureArray.QueueWriteToReadBarriers` (`E43`) | `elapsed −50,43 %`, `cpu −46,16 %`, 5/5 oracles exacts, `0` VUID | Faible : repli intégral sur `null`/dispose ou débordement d'anneau |
| Recyclage de tampons hôtes courts sans `vkAllocateMemory` | Pool borné de recyclage `BufferHolder` `HostMapped` (`<=256 Kio`, `<=2 Mio`, `<=32`, garde stricte `IsExclusivelyOwnedIdle` + trim pression/époque, `E26`) | `B3 elapsed −37,20 %`, `allocBytes −96,70 %`, `0` VUID | Faible : 16 gardes d'état vérifiées avant réutilisation |
| Accélération copies DMA / E/S chargement | `BlockLinearLayout` shifts non signés (`E12`), SIMD `Vector128` 16/64 o GOB `DmaClass.Copy<T>`/`Fill<T>` (`E13`–`E15`, `E17`, `E35`), spans zéro-copie `MemoryManagerHostMapped.GetWritableSpan` dans `IStorage`/`IFile` (`E09`–`E11`) | `B4 9,07×` plus rapide (`−87,9 %`), `DmaFill −52,5 %`, `B6 −37,0 %` wall / `−84,9 %` appels LibHac, SHA-256 bit-exact | Nul : repli scalaire pour types non alignés / non-`HostMapped` |
| Mise en cache adresses GPU / ressources Metal | Déjà présent dans `build-utils/melonx/moltenvk/rewindbox-moltenvk.patch` (`MVKBuffer::_rbMTLBufferGPUAddress`, `MVKSampler::getMTLSamplerResourceID`, recensement Metal) | Audit source confirmé ; aucun rebuild MoltenVK requis (`ea81c0e4…` conservé) | Nul |

- **Audit démarrage IPA 881 (`MeloNX-core.log`)** : le pic initial de `7 979,9 ms` (`FIFO 0 %`) correspond au chargement initial du jeu côté fils invités (E/S `IStorage`/`IFile`, `7 168` copies DMA, chargement cache disque shaders) avant le premier rendu ; les axes `E09`–`E17`, `E33`–`E35` ciblent directement ces postes mesurables.

### 23.4 P3 — Journal 51/51 expériences A18 Pro, double relecture adverse et résultats cumulés

- **Porte exclusive (`tools/autoresearch_a18pro.py compare`, mode `host`, 3 paires alternées AB/BA/AB)** : **51 expériences distinctes** (`E01`–`E51`) : **32 `KEEP`** (`7 FUNCTIONAL_FIX` + `25 PROXY_CANDIDAT`) et **19 `DISCARD`** (`NO_GAIN`/`REGRESSION`, toutes proprement annulées). Journal intégral : [`docs/evidence/melonx-phase20-autoresearch.tsv`](melonx-phase20-autoresearch.tsv).
- **Double relecture adverse indépendante (30 fichiers modifiés)** : audit complet passe 1 (cycles de vie Vulkan, VUIDs, synchronisation `SyncManager`, caches de liaison, `RenderPassHolder`/`FramebufferParams`, `TextureArray` `ModifiedRing`, `BufferHolder` recyclage) et passe 2 (UMA `DonatedMemory`, DMA bit-exact, `DiskCache` `ArrayPool`/`AllocateUninitializedArray`, `MemoryManagerHostMapped` FS I/O). Deux durcissements défensifs ajoutés (`Volatile.Read(ref _flushWaiting) != 0` + reset `_mirrorCopyCountedOut` dans `BufferHolder.TryPrepareForRecycle`, et garde anti-doublon de bindings `seenLo`/`seenHi` dans `PipelineBase.SetStorageBuffers`/`SetUniformBuffers`).
- **Vérification cumulée post-relecture (`p20_p0fixed` -> `p20_2a6fe72f`, `.NET 10 Release`, `llvmpipe`, garde `VK_LAYER_KHRONOS_validation` `0` VUID)** :
  - **`B8` trace principale (`trace_p20_primary.json`, 3,5 s)** : **`PROXY_CANDIDAT`**, **`0` régression**, `elapsed` **`3,427 -> 0,924 ms/u` (`−73,03 %`, `3,71×`, PASS 3/3)**, `cpu` **`4,761 -> 1,275 ms/u` (`−73,23 %`, `3,74×`, PASS 3/3)**, `allocBytes` **`239,5 -> 102,0 Kio/u` (`−57,40 %`, PASS 3/3)**.
  - **`B8` trace hors échantillon (`trace_p20_holdout.json`)** : **`PROXY_CANDIDAT`**, **`0` régression**, `elapsed` **`2,337 -> 1,171 ms/u` (`−49,51 %`, `2,00×`, PASS 3/3)**, `cpu` **`−48,64 %` (PASS 3/3)**, `allocBytes` **`−45,35 %` (PASS 3/3)**.
  - **Par axe (`trace_p20_primary.json`, `0` régression, `0` VUID)** : `B1` (5 paires, neutre wall `−0,14 %`, CPU `+4,30 %`), `B2` (`cpu +13,06 %`, `allocBytes −85,55 %`), `B3` (**`PROXY_CANDIDAT`**, `elapsed −95,64 %` [`22,3×`], `cpu −96,54 %`, `allocBytes −99,37 %`), `B4` (**`PROXY_CANDIDAT`**, `elapsed −87,93 %` [`8,2×`], `cpu −87,10 %`), `B5` (`elapsed +7,86 %`, `0` régression), `B6` (**`PROXY_CANDIDAT`**, `elapsed −37,04 %`, `cpu −42,42 %`), `B7` (**`PROXY_CANDIDAT`**, `elapsed −14,09 %`).
- **5 adaptateurs atomiques et contrat** : `adapt_p0_descriptor_template_lifetime_p20.py` (P0 isolé en premier, 5 fichiers), `adapt_uma_donor_and_diskcache_p20.py` (3 fichiers), `adapt_dma_gob_simd_and_fs_p20.py` (6 fichiers), `adapt_vulkan_buffers_allocator_sync_p20.py` (7 fichiers), `adapt_vulkan_descriptors_pipeline_tbdr_p20.py` (12 fichiers) — **30 fichiers moteur distincts**, 5 nouveaux membres amont. Préparation fraîche depuis `13700519` : **`0` octet d'écart**, `control_source` **`5/5 PASS`**, `melonx_adapter_control_order_test.py` = **`254` appels PASS**, `melonx_dma_core_contract_test.py` = **`640` contrôles PASS** (`391` entrées, `313` membres, `244` changements), `melonx_dependency_recovery_test.py` = **`24` contrôles PASS**.

**Limites explicites : toutes les mesures de performance ci-dessus sont des mesures hôte Linux x86_64 (`PROXY_CANDIDAT`). L'absence de crash en conditions réelles, l'effet Darwin `MADV_FREE_REUSABLE`, les FPS natifs, p95/p99, `phys_footprint` et la thermique sur iPhone 16 Pro Max (A18 Pro, 8 Go, iOS 27, MoltenVK 1.4.2) restent `NON_CONCLUANT` jusqu'à une validation physique A/B appariée (≥ 3 passages alternés A/B et B/A sur Hogwarts Legacy `0100f7e00c70e000`).**



