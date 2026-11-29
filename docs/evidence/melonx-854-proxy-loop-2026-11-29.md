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

### Outillage de test : défaut préexistant (constaté, non corrigé ici)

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
