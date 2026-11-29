# RewindBox — état courant

**28 novembre 2026.** Référence factuelle, pas une liste d'ordres. Toute nouvelle intervention exige une demande explicite. [AGENTS](../AGENTS.md) · [Navigation](README.md) · [Historique intégral avant refonte](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/AI_TASK_BOARD.md).

## Dernière livraison vérifiée

**IPA privée 850**, version interne 0.0.8, source `7658e75c1`, [run 46163092475](https://github.com/TarbleFR/RewindBox/actions/runs/46163092475), 338 125 687 octets, 98 images, 11 bundles. S2Arm jusqu'à 0540 ; XeniaCore reconstruit après purge de son artefact. Autres moteurs réutilisés ; Runner et deux ponts reliés à nouveau. Vérifications hors ligne réussies ; suites Flutter/natives non exécutées. **Aucune validation iPhone de cette IPA, aucun gain FPS établi.**

Sources de vérité : [reçu 850](evidence/rewind850/delivery.json), [identités embarquées](evidence/rewind850/standard-embedded.json), [manifeste](../build-utils/delivery/850.json). Ces références décrivent la livraison privée, pas une version publique ni une promesse de compatibilité. Pour le code après livraison, vérifier la tête et les pins de `Claude`. Ne pas déduire une livraison d'un commit. La documentation ne change pas la base de livraison.

## Choisir un moteur

| Moteur | Identité embarquée dans 850 | État technique |
| --- | --- | --- |
| S2Arm / Switch 2 | amont `6b6a5715`, RewindBox `a29a3a86`, 0540 | [S2Arm](#s2arm) |
| MeloNX / RSwitch | 2.7 · `693c9c94` | [MeloNX](#melonx) |
| RPCS3 / PS3 | Core 948 · `5da69bbd` | [RPCS3](#rpcs3) |
| Dolphin / Wii et GC | amont `7cac5416`, RewindBox `d65376e0` | [Dolphin](#dolphin) |
| ARMSX2 / PS2 | 2.6.1 · `7fbe993f` | [ARMSX2](#armsx2) |
| Xenia / Xbox 360 | 2.3.2 · binaire `2c5af77b` | [Xenia](#xenia) |
| Libretro / 3DS, DS, PSP, PS1 et autres | collection `d2838526`, run 46032835264 | [Libretro](#libretro) |

## S2Arm

**Objectif : 60 FPS natifs stables à 1× sur A18 Pro**, notamment MKW 1.0.0, Coupe Champignon 150 cc, quatre circuits, sans effacer les caches ni sacrifier le rendu. Plafond de puissance soutenu : IPA 830, sonde GPU fixe 0,24 → 0,82 ms et ~24 i/s après 15–38 s ; [diagnostic historique](evidence/s2arm-power-wall.md), pas une mesure de 850.

- [Etat CPU/GPU/RAM/thermique/parallellisme/ombres](s2arm-manual-status.md) : IPA 852/moteur 0559 compilee, verifiee hors ligne et remise ; observation physique utilisateur et traces 29/11 ; lots NoBC 0560-0566, stabilite Zelda/audio 0567-0572 thermique 0573-0580 et rejeu/FPS 0581-0588 compiles, premier lancement 0589-0592 compile (46256969446), transition hote sans changement moteur ; alternance Switch 1/2 et entre titres Switch 2 toujours bloquee. Dernier recu complet 850. Pistes non portees documentees.
- [Pin](../build-utils/s2arm/engine-pin.json) · [registre des patches](../build-utils/s2arm/engine/README.md) · [protocole physique](s2arm-benchmark-protocol.md). Lire le seul axe demandé.
- Validation physique ouverte : trois fenêtres appariées, scènes identiques, FPS moteur/affichés distincts, p95/p99, pauses >100/500 ms, GPU, mémoire, énergie et chauffe. Endurance 1/5/10/20/30 min ; interpolation écartée pour les mesures natives.

### Maturité et mesures

Estimation de pilotage MKW, pas taux de compatibilité ni rapport FPS/60. Pondération inchangée I/R/C/P/S = 15/20/25/25/15 %. Point initial 799 : 90/60/65/35/25, arrondi 55 %. Dernière estimation 850 :

| Jalon | Poids | Note | Limite principale |
| --- | ---: | ---: | --- |
| Import et préparation | 15 % | 50 % | Reprise et sauvegardes à valider |
| Rendu jouable | 20 % | 60 % | Fidélité et quatre courses à vérifier |
| Caches graphiques | 25 % | 65 % | Pauses de premier usage sur appareil |
| Budget CPU/GPU | 25 % | 35 % | 60 FPS natifs soutenus non prouvés |
| Stabilité, RAM et chauffe | 15 % | 25 % | Comparaison longue non mesurée |

**Global : 48,25 %, arrondi à 50 %.** Aucun changement de note pour la compilation ou la refonte documentaire. [Historique intégral des 196 entrées au 28 novembre](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/AI_TASK_BOARD.md#s2arm). Graphique : 197 points historiques conservés, nouveau point 198 à note inchangée.

```mermaid
xychart-beta
    title "S2Arm : avancement estimé par mise à jour"
    x-axis "IPA ou commit moteur" ["799","0155","pont iOS","0156","0157","0158","0159","0160","0161","0162","0163","0164","0165","801","0166–0168","0169","802","0170","0171","803","0176","f956b7d8","804","0180","805","0185","0191","806","0196","0197","0203","0204","807","0205","808","0206–0209","0210–0214","0215–0219","0220–0225","810","811","812","0234–0237","0238–0244","0245–0247","813","0248–0255","0256–0259","0260–0261","0262–0267","814","0268–0273","0274–0277","0278–0279","815","0280–0282","816","0283–0287","0288–0292","0293","817","0294–0297","0298–0299","818","0297 retiré","0300","819","820","0301","821","0302","0303","0304","0305","0306","0307","822","0308","0309","0310","823","0311","824","0312","0313","0314","0315","0316","0317","0318","825","825 obs.","826","0319","827","828","0320–0331","829","0332–0340","830","830 obs.","831","0342–0344","832","833","834","835","834 obs.","0351","0351 épinglé","836","837","838","0352–0353","0354–0356","839","0357–0360","840","0361–0365","0366","0367–0378","841","841 obs. Zelda","0379–0393","842 compilée","0394–0395","0396–0399","843","843 obs. Zelda","0400–0403","0404–0407","0408–0410","0411","0412","0413","0414","0415–0417","844","844 obs.","0418–0421","0422","0423","0424","0425","0426","845","0427–28","0429","0430","0431–0436","0437–0441","0442–0444","0445–0446","0447","0448","0449","0450","0451–0463","847","0464–0467","0468","0470","0469 gardes","0469–0470","rejeu coupures","0472–0473 CPU","0474–0475 CPU","0476 CPU","848","0477 GPU","0478 GPU","0471","0479 IPC","0480 CPU","0481–0483 GPU","0484 CPU","0485 GPU","0490–0494 CPU","0495–0500 RAM","0501 RAM","0502–0505 thermique","0506–0512 parallélisme","0513–0516 contre-expertise","0517 sonde","0518–0522 ombres","0524–0527","0528–0529","849","0530–0533","0534–0540","850","0541–0543","851","0544–0549","0550–0554 CPU","0555","0556–0558 textures","0559","852 obs.","0560-0566 NoBC","0567-0572 stabilite","0573-0580 thermique","0581-0588 FPS","0589-0592 premier lancement","transition hote"]
    y-axis "Maturité estimée (%)" 0 --> 100
    bar [55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,55,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50,50]
```

| Date | IPA / source | I / R / C / P / S (%) | Global estimé | Évolution et preuve / mesure sur appareil |
| --- | --- | --- | ---: | --- |
| 2026-11-27 | Moteur 0528–0529, contre-expertise thermique (`491008cf`) | 50 / 60 / 65 / 35 / 25 | 50 % | [Régressions et contrôles](evidence/s2arm-thermal-0528-0529.md). Sortie de régime lent corroborée, durée GPU protégée par sa génération de session. [Core iPhoneOS](https://github.com/TarbleFR/RewindBox/actions/runs/46043966034) vérifié et épinglé. A18 Pro non mesuré. |
| 2026-11-27 | IPA privée 849, moteur 0471–0529 | 50 / 60 / 65 / 35 / 25 | 50 % | [Reçu signé et contrôle hors ligne](evidence/rewind849/delivery.json). Récupération thermique corroborée et mesures de sonde isolées par session. FPS, pauses et énergie sur A18 Pro non mesurés. |
| 2026-11-28 | Moteur 0530–0533, contre-expertise 849 | 50 / 60 / 65 / 35 / 25 | 50 % | [Mesures, causes et limites](evidence/s2arm-849-counteraudit/README.md). Diagnostics et présentation FI corrigés, parcours des orphelins réduit. [Moteur iPhoneOS final compilé et vérifié](https://github.com/TarbleFR/RewindBox/actions/runs/46114963229), source `05c10b54`, 525 patchs et 153 exports ; traducteur inchangé. Gain sur A18 Pro non mesuré. |
| 2026-11-28 | Relecture 0470–0533, moteur 0534–0540 compilé (`a29a3a865`) | 50 / 60 / 65 / 35 / 25 | 50 % | Relecture des 64 patchs : un défaut grave (0531, index par série non vidé entre sessions → 0534), cinq moyens (0471 distances de découpe, 0520 copies de profondeur pour des niveaux disjoints, 0504 réveil `energy_one`, 0524 prédiction inactive sans cadence adaptative, 0526 réveils de l’écrivain) et des faibles, corrigés par 0535–0540 avec interrupteurs. [CI 46153553053](https://github.com/TarbleFR/RewindBox/actions/runs/46153553053) verte, tests ciblés verts, pixels identiques. [Profils fournis](evidence/s2arm-profiles-843-844.md) (IPA 843/844) : image réelle ≈ 120 passes, 150 dispatchs, 2 000 dessins ; ≈ 1 cœur d’attente active des travailleurs. Aucune IPA ; FPS et chauffe sur iPhone non mesurés, score inchangé. |
| 2026-11-28 | IPA privée 850, moteur 0530–0540 | 50 / 60 / 65 / 35 / 25 | 50 % | [Reçu signé et contrôle hors ligne](evidence/rewind850/delivery.json), 98 images ; images modifiées : S2ArmEngine, XeniaCore (recompilé, artefact épinglé purgé), Runner, plus deux ponts recompilés sans changement de source (`armsx2_internal_bridge`, `melonx_internal_bridge`). Empreinte du traducteur changée (0535) : retraduction unique des shaders au premier lancement. Compilé et livré ; FPS, chauffe et énergie sur A18 Pro non mesurés, score inchangé. |
| 2026-11-28 | Moteur 0541–0543, veille thermique CPU | 50 / 60 / 65 / 35 / 25 | 50 % | Trois derniers host.log fournis : 45/45 relevés Serious dès le début, 27/11/4 fenêtres énergie, réveils médians 5 121/7 358/2 518 par s (pic 15 457). Coalescence des réveils redondants, protection du propriétaire graphique indépendamment de QoS, attente événementielle secondaire dès 250 µs. Banc POSIX local : 800 réveils utiles par mode, 4 400 → 200 broadcasts (scénario synthétique), timer et arrêt valides. Version IPA des logs non explicitement identifiée ; iPhone et compilation de ce lot non mesurés. [Registre](../build-utils/s2arm/engine/README.md#05410543--réduction-des-réveils-cpu). |
| 2026-11-28 | IPA privée 851, moteur 0543 | 50 / 60 / 65 / 35 / 25 | 50 % | [CI moteur 46193598742](https://github.com/TarbleFR/RewindBox/actions/runs/46193598742) et [CI IPA 46194979238](https://github.com/TarbleFR/RewindBox/actions/runs/46194979238) réussies ; IPA privée déchiffrée et remise sur PC après contrôle taille et empreinte, reçu hors ligne complet non enregistré. FPS, énergie et endurance iPhone non mesurés. |
| 2026-11-28 | Moteur 0544–0549, thermique transversal | 50 / 60 / 65 / 35 / 25 | 50 % | Prédiction par défaut sur Metal 4 NVN2, arrêt de sonde chaude, admission archive bornée/événementielle, lectures voisines facultatives suspendues, balayage PSO limité, priorité Utility seulement sous pression hors politique MKW existante, staging non publié récupéré au repli. Banc hôte existant 8 scénarios × 4 modes, exit 0 ; synthétique graduel 17 s de prévention, 22 s détection, 98 vs 120 admissions optionnelles, 120 foreground inchangées ; faux plateau six intervalles plafonnés. Compilation de ce lot à vérifier ; aucune IPA. Jouabilité, watts, énergie/image et Nominal sur A18 Pro non mesurés. [Registre](../build-utils/s2arm/engine/README.md#05440549--énergie-admission-des-tâches-facultatives-et-staging). |
| 2026-11-28 | Moteur 0550–0554, charge CPU | 50 / 60 / 65 / 35 / 25 | 50 % | Réveil désarmé sans mutex, compteurs yield locaux, lookup contexte et séquence SVC optimisés, sondes infructueuses espacées, seuil secondaire 125 us hors propriétaire frame/main. Banc POSIX ciblé : 800 réveils utiles et 200 broadcasts dans chaque mode coalescé, 4 168 acquisitions de mutex évitées dans le scénario candidat, timer/arrêt/reset OK. Patches appliqués ; 0551–0554 sans mesure hôte dédiée ; compilation iPhoneOS et mesures CPU/énergie/cadence sur A18 Pro à vérifier. Pas de nouvelle IPA ; score inchangé. [Registre](../build-utils/s2arm/engine/README.md#05500554--charge-cpu-du-runtime-et-des-attentes-invitées). |
| 2026-11-29 | Moteur 0555, comparaison de textures | 50 / 60 / 65 / 35 / 25 | 50 % | BC natif conservé ; comparaison des textures non suivies partiellement illisibles avec un seul tampon de page et arrêt à la première différence. Banc C synthétique : 9 925 cas appariés identiques ; exemple 16 Mio, différence initiale, 1 024 → 1 lectures et 16 Mio → 16 Kio de tampon. Application du patch vérifiée ; compilation iPhoneOS, fréquence de cette voie et énergie/Nominal sur A18 Pro non mesurés ; aucune IPA. [Registre](../build-utils/s2arm/engine/README.md#0555--comparaison-de-textures-sans-copie-intégrale). |
| 2026-11-29 | Moteur 0556–0558, copies de textures | 50 / 60 / 65 / 35 / 25 | 50 % | Gros mip dense désentrelacé directement dans le staging, ReadTexels rectangle avec tampon compact, contrôle tout-zéro des plages courantes sans snapshot masqué. Garde des formats/alias/écritures GPU, compteurs [RB-TEX-COPY], interrupteurs. Patches appliqués puis vérifiés en sens inverse/avant sur 0555. Aucun nouveau banc natif exécuté ; compilation iPhoneOS, pixels, fréquence de chemin, RAM, bande passante et FPS sur A18 Pro à vérifier. Pas d’IPA ; score inchangé. [Registre](../build-utils/s2arm/engine/README.md#05560558--suppression-de-copies-intermédiaires-de-textures). |
| 2026-11-29 | Moteur 0559, quotas des caches sous pression | 50 / 60 / 65 / 35 / 25 | 50 % | En WARN/CRITICAL, plafonds facultatifs 16/16 et 15/16 du quota textures (historique 24/16), copies spéculatives reconstructibles retirées en priorité, cache de réutilisation ajusté même sans nouvelle insertion ; fences, rendu et sauvegardes préservés par conception. Application/repli et valeurs des plafonds contrôlés ; compilation iPhoneOS et mesure physique non réalisées, aucune IPA. [Registre](../build-utils/s2arm/engine/README.md#0559--quotas-de-caches-graphiques-sous-pression-mémoire). |
| 2026-11-29 | IPA 852 observee | 50 / 60 / 65 / 35 / 25 | 50 % | Chauffe reduite et RAM convenable selon utilisateur, Zelda 30 fps plus souvent et MKW enchaine les courses ; gels encore presents. Zelda 3954 ms, dont 3711,9 ms pipelines/libs ; MKW 3923,7 ms MSL/pipelines et 10046,4 ms guest_sync/erreurs GPU ; Fire Emblem manque audio 1295,8 ms sur 10 s. Profils joints anterieurs. Pas d'A/B controle, score inchange. |
| 2026-11-29 | Moteur 0560-0566, NoBC et stabilite | 50 / 60 / 65 / 35 / 25 | 50 % | Ports cibles 5c841a85, 9ef8c65e, e30aca5e, ec22116a ; complements prewarm, pression memoire et erreurs audio. Serie appliquee/repli verifies. Compilation iPhoneOS et mesures appareil non encore validees. Regression herbes et erreur GPU non resolues avec preuve. Pas de nouvelle IPA. [Registre](../build-utils/s2arm/engine/README.md#0560-0566---nobc-et-stabilite-apres-ipa-852-29-novembre). |
| 2026-11-29 | Moteur 0567-0572, visibilite et audio | 50 / 60 / 65 / 35 / 25 | 50 % | Zelda 852 : >=32 omissions, 9 requetes occlusion, 15 EQUAL ; protection des dessins contre le budget fluid. Attente mesh evenementielle et retry XPC. Fire Emblem 852 : 235 periodes perdues, 1295,8 ms de vrai manque ; Start AudioQueue controle, retry borne, QoS pacer et diagnostic retard avant rattrapage. Application/repli verifies ; compilation iPhoneOS, pixels, audio, FPS, energie non mesures pour ce lot. Pas de nouvelle IPA. [Registre](../build-utils/s2arm/engine/README.md#0567-0572---visibilite-zelda-compilations-mesh-et-continuite-audio-29-novembre). |
| 2026-11-29 | Moteur 0573-0580, rendement thermique | 50 / 60 / 65 / 35 / 25 | 50 % | Snapshots, MSAA natif, uploads, lease commune, PSO mesh, luminance FI et diagnostics. Application/repli vérifiés ; compilation et mesures appareil non encore confirmées. Pas de nouvelle IPA. [Registre](../build-utils/s2arm/engine/README.md#0573-0580---rendement-gpu-et-gouverneur-thermique-29-novembre). |
| 2026-11-29 | Moteur 0581-0588, cout de rejeu | 50 / 60 / 65 / 35 / 25 | 50 % | Memo UBD, copies contigues, etats/constantes, continuite et coupures de passe. Application/repli verifies ; compilation et mesures appareil non confirmees. Aucun gain FPS presume. Pas d'IPA. [Registre](../build-utils/s2arm/engine/README.md#0581-0588---cout-du-rejeu-graphique-et-continuite-des-passes-29-novembre). |
| 2026-11-29 | Moteur 0589-0592, premier lancement | 50 / 60 / 65 / 35 / 25 | 50 % | Publication PSO en cours de session, recettes lentes prioritaires, amorcage borne de 64 recettes et retry compute temporaire. 0588 compile ; nouveaux patches appliques/repli verifies, premier lancement et compilation non confirmes. Pas de nouvelle IPA. [Registre](../build-utils/s2arm/engine/README.md#0589-0592---premier-lancement-et-reutilisation-dans-la-session-29-novembre). |
| 2026-11-29 | Transition hote, moteur 0592 conserve | 50 / 60 / 65 / 35 / 25 | 50 % | Chargement Switch passif refuse, journal differe, generation de session et restitution controleur avant reprise. 0592 compile ; modification hote non validee sur iPhone. Les verrous natifs restent actifs. Pas d'IPA. [Contrat](s2arm-engine-bridge.md#host-session-handoff-and-passive-discovery-29-nov-2026). |

Entretien : ajouter une ligne datée par évolution S2Arm, preuve, statut et mesures ou « non mesuré », plus le point du graphique ; ne pas effacer de point, changer les poids ni assimiler mesures hôte et iPhone. Les anciennes notes et mesures 795/799/803/844 sont dans l'historique épinglé. La 799 mesurait 30,414 FPS moteur sur 7 232 intervalles ; ce n'est pas la cadence de 850.

## MeloNX

- [Pin](../build-utils/melonx/dma-core-pin.json), `693c9c94`, run 45494772118 ; Vulkan/MoltenVK et NativeAOT.
- Hogwarts Legacy, IPA 833 : arrêts sous pression mémoire (~5,2 Gio, ~4 % libre), ~1,5 Go Metal, 5 032 pipelines et 4 088 bibliothèques. Partage d'objets pipeline mesuré sur macOS (192 → 11, 168 → 91 ms dans son banc) ; pas de gain mémoire ou FPS iPhone établi. [Mesures et correctifs](evidence/melonx-833-memoire-pipelines-2026-11-24.md).
- IPA 840 Hogwarts (261 échantillons non pausés, chargements inclus) : 23,18 FPS de moyenne arithmétique, gel maximal 5733,9 ms, 4805 Mo de footprint max rapporté, thermique serious. Lot 1 : probes optionnelles du cache pipeline sans verrou secondaire lors d’un checkpoint ; pas d’attente du cache si cache-control indisponible. Build-smoke du commit 1c12eef9f réussi (run 46251918172), gain physique non mesuré.
- Lot suivant IPA 840 : 13 665 pools créés, 4 agrandis ; 34 compilations workers en 28 869 ms ; attente snapshot 413 ms. Renouvellement des pools ordinaires à budget exact borné, conservation des sets image/array strictement compatibles, promotion des compiles demandées hors attente optionnelle, invalidation vertex seulement si nécessaire sur chemin aligné. Candidat source ; FPS, thermique et RAM sur iPhone non mesurés.
- Lot 3 : fences Vulkan non réinitialisées, mémorisation des confirmations positives seulement ; cache worker marqué modifié uniquement après une tentative native ; checkpoint principal hors file de compilation (file existante, fermeture et budgets conservés). Sources vérifiées, mesure iPhone non disponible. Référence : https://docs.vulkan.org/spec/latest/chapters/synchronization.html#synchronization-fences.
- Nextendo : NEX généralisé, NPLN non couvert ; connexion et matchmaking réels non validés par les preuves de compilation. [État](evidence/nextendo-online-all-games-2026-11-23.md).
- Transition hote : decouverte automatique loaded-only et journal passif ; conserver les metadonnees indexees et permettre la decouverte manuelle. Restitution manettes et surveillance de session partagees ; restrictions NativeAOT et quarantaine conservees. Validation iPhone ouverte.
- Points ouverts pour demande ciblée : mémoire, saccades et liveness Hogwarts ; validation SSBU. Préserver JIT, sauvegardes et isolation des moteurs. [Contraintes](PROJECT_RULES.md#melonx).

## RPCS3

- [Pin 948](../build-utils/rpcs3/core-pin.json), `5da69bbd`, run 44186662104. Compilation vérifiée ; tests hôte de cette route non exécutés. Core 948 préserve les réservations PUTLLC sans effet pour GOW3 (journaux 777).
- GOW3/BO2 : cadence, charge CPU/SPU, fidélité, reprise des savestates à confirmer. [Audits Core 944–948](rpcs3-core944-performances.md) · [contraintes](PROJECT_RULES.md#rpcs3). Pas de mesure physique pour 850.

## Dolphin

- Core Wii/GC `d65376e0` ABI 5, [run 46042143656](https://github.com/TarbleFR/RewindBox/actions/runs/46042143656), retenu dans 850.
- Wiimmfi : import NAND transactionnel, contrôles TLS avant remplacement, rafraîchissement du diagnostic, parcours réseau et correction du code 50130. [Intégration](wiimmfi-integration.md) · [dernier audit](evidence/wiimmfi-import-refresh-counteraudit.md).
- Nintendo WFC, identité Wii, parties réelles et commandes physiques à valider. Ne pas confondre intégrité locale et authentification serveur.

## ARMSX2

- 2.6.1, amont et source producteur dans le [manifeste 850](../build-utils/delivery/850.json). Core conservé ; pas de nouvelle mesure PS2 avec cette IPA.
- Préserver réglages, shaders, BIOS, sauvegardes et cycle de vie. [Rapport historique 2.6](armsx2-26-integration.md) pour les décisions, pas les anciennes instructions de branche.

## Xenia

- [Pin](../build-utils/xenia/core-pin.json), source XeniOS 2.3.2 inchangée, [run 46159563396](https://github.com/TarbleFR/RewindBox/actions/runs/46159563396), binaire `2c5af77b`. Recompilation après purge ; identité binaire différente, recette inchangée.
- Validation de jeu et JIT sur iPhone non attestée par cette livraison. [Contrat historique](xenios-playlist.md) · [provenance/licence du convertisseur](evidence/xenia-metal-shader-converter/README.md). Ne pas relancer l'ancienne procédure.

## Libretro

- Collection `d2838526` via [run 46032835264](https://github.com/TarbleFR/RewindBox/actions/runs/46032835264), identité d'archive dans le [manifeste](../build-utils/delivery/850.json).
- Azahar 2127.0-rc5 : objectif ×10. Journal MK7 du 27/11 : fenêtre mixte 55,2 i/s à ×10, p95 25,46 ms ; GPU direct confirmé à ×6, thermique 2. Série 3 : Flush des doublons (#2850), recyclage borné des surfaces (#2889), copie RGBA8 exacte et fenêtres par résolution ; série 4 : composition adaptée aux pixels réels sans changer le rendu ×10, redimensionnement par slot et repli shaders ; compilations et ×10 fluide non démontrés. [Mesures et protocole](../native/azahar/README.md#composition-adaptée-à-laffichage-29-novembre-2026).
- DeSmuME : JIT AArch64, rendu logiciel parallèle. Journal Suikoden ×9 : 46,1 i/s en fin de session, run 21,25 ms, l3d 12,60 ms, JIT non saturé. Nouvelle série : cache RGB555 des lignes 3D immuables, calculs de fragments exacts, mesures par résolution ; backend Metal compute expérimental (scènes compatibles, référence CPU, désactivé par défaut), ×10 physique non démontré. [Source et mesures](../native/desmume/README.md).
- PSP, PS1 et autres cœurs : manifeste et métadonnées intégrées ; [contraintes contenus](PROJECT_RULES.md#catalogs-shaders-and-content). Pas de gain inventé.

## Application et autres chantiers

UI, bibliothèque, scraping, cheats, skins, audio, imports ou mémoire partagée : [architecture](../ARCHITECTURE.md), [contraintes ciblées](PROJECT_RULES.md), puis code actuel. Les fonctionnalités déjà livrées ne sont pas à recommencer. [Archives](README.md#archives-et-preuves-sur-demande).

## Règle de mise à jour

Mettre à jour uniquement la section moteur concernée et la livraison si elle a changé ; citer commit/pin, reçu et mesure. Déplacer les détails lourds vers les preuves existantes, ne pas multiplier plans, tâches NEXT, statuts et bilans. Une ligne factuelle suffit pour un résultat simple. Aucun enchaînement automatique.
