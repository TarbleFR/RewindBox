# RewindBox — travailler simplement

La demande actuelle prime sur les anciennes consignes. Répondre en français.
Aller jusqu’au résultat demandé, sans élargir la mission.

## 1. Travailler sur Claude

- Développer, corriger, tester et compiler sur `Claude` (casse exacte).
- Ne créer ni branche, worktree, issue, PR ou équipe ; ne rien recréer automatiquement.
- Avant modification : vérifier branche, HEAD et changements locaux ; préserver le travail existant.
- Avant chaque push : relire la tête distante et résoudre les conflits sans perdre de travail.
- Commits et push ordinaires sur `Claude` autorisés ; aucun force-push, reset ou nettoyage destructif.

## 2. Corriger sans détour

- Commencer par la [section utile de l'état courant](docs/AI_TASK_BOARD.md), puis le code et les [contraintes ciblées](docs/PROJECT_RULES.md). Le [guide documentaire](docs/README.md) indique les autres lectures ; ne pas ouvrir récursivement les anciens rapports, README de moteurs ou registres de patches.
- Corriger la cause par le changement le plus simple, sans refonte hors sujet.
- Cores et IPA : aucun nouveau test ni suite approfondie automatique ; compiler les derniers ajouts.
- Conserver les contrôles indispensables ; marquer les tests non exécutés, sans masquer erreurs ni limites.
- Signaler une limite réelle sans la contourner ; poursuivre ce qui reste réalisable.
- Ne pas redemander une autorisation acquise ni imposer de procédure de suivi.
- Reprise exclusivement manuelle sur demande du mainteneur : ne créer, réactiver ni prolonger aucune boucle d'agent, tâche planifiée de relance ou relance T3. Les anciennes reprises GPU/CPU sont remplacées par un [état technique de référence](docs/s2arm-manual-status.md), sans ordre d'exécution. Arrêter au résultat demandé ; ne pas enchaîner un autre axe sans demande explicite.

## 3. Compiler et livrer les tests

- Utiliser la [recette standard](docs/standard-delivery-recipe.md) et le manifeste courant ; aucun workflow copié par build.
- Vérifier source et runs existants ; suivre la compilation correspondante sans doublon.
- Recompiler uniquement si sources, dépendances, outils ou configuration changent ; réutiliser les autres moteurs avec leurs empreintes vérifiées. MeloNX : `build-smoke` ; IPA : groupes Flutter/natifs `not-run`.
- Conserver les contrôles de configuration, outils, ABI, signatures et empreintes.
- Documentation seule : `[skip ci]`, sans compilation.
- Garder les IPA de test privées, avec transport chiffré et protections existantes.
- Vérifier l’IPA finale avant livraison privée, puis la remettre aussitôt à l’utilisateur ; analyses et optimisations ensuite. Ne jamais publier une IPA de test.
- Aucun secret, clé privée, journal privé brut ni artefact IPA de test en clair dans GitHub.
- IPA de test uniquement dans `TarbleFR/RewindBox` : garder `fork_gate` dans la recette et, sur chaque job d’un workflow IPA, `if: ${{ github.repository == 'TarbleFR/RewindBox' ... }}`, sauf les workflows de `EXEMPT` (`.github/ipa-protection/check_official_guard.py`), à ne pas modifier ([forks](docs/standard-delivery-recipe.md#forks--pas-dipa-de-test-hors-du-dépôt-officiel-16-novembre-2026), [BRANDING.md](BRANDING.md)).

## 4. Publier et sauvegarder

- `main` reçoit uniquement les releases publiques validées et autorisées ; aucun développement dessus.
- Avant chaque release : sauvegarder l’état validé sur `Backup` (version + SHA), puis vérifier.
- Étiqueter chaque release sur son commit déclencheur `[ipa-delivery:N]` ; ne jamais déplacer une étiquette publiée.
- Mettre à jour `main` avec `[skip ci]` dans le commit de tête (un push de plus de 1000 commits ignore les filtres de chemins et relancerait `publish-fix-009.yml`).
- Préserver toutes les sauvegardes ; ne jamais fusionner `Backup` dans `Claude` ou `main`.

## 5. Garder les preuves utiles

- Un état courant par composant dans le [tableau de bord](docs/AI_TASK_BOARD.md) ; mettre à jour la section existante, ne pas créer un MD par correctif, reprise ou agent. Conserver causes, pistes réfutées, résultats et limites dans les preuves et l’historique. Lire les archives uniquement sur besoin ciblé ; leurs anciennes branches, statuts et procédures ne sont pas actifs.
- Préserver données utilisateur, rendu, synchronisation, compatibilité, crédits et licences. Pour S2Arm, appliquer la [règle d’échelle du rendu interne](docs/PROJECT_RULES.md#s2arm).
- Distinguer corrigé, testé, compilé, livré et observé sur appareil ; aucun gain non mesuré.
- Une compilation réussie ne prouve pas que le jeu fonctionne sur iPhone.
- À chaque mise à jour de S2Arm, actualiser le [suivi graphique](docs/AI_TASK_BOARD.md#s2arm) dans le même lot : jalons pondérés, historique daté par IPA ou commit moteur, graphique et mesures sourcées ; conserver les anciens points, distinguer estimation et FPS mesurés, signaler « non mesuré » et ne jamais augmenter la note pour une compilation seule.
- Bilan court : changement, vérification, résultat et éventuel blocage. Pas de second rapport duplicatif ni de reprise automatique.

## 6. AutoResearch — évaluation physique, tous les moteurs

- Séparer la présélection hôte (`PROXY_CANDIDAT`), la preuve fonctionnelle, la compilation/livraison technique, et la validation physique (`DEVICE_VALIDATED`). Aucun score composite, FPS extrapolé, coefficient supposé, bonus fixe pour un flag/symbole/regex, ni compilation ne valide un gain physique. Garder les anciens scores comme archives ; utiliser les mesures directes du code réel et leurs unités pour classer les candidats, jamais les bonifier par simple présence d'un mécanisme.
- Pour chaque objectif, identifier le goulot dans les journaux de l'IPA réelle, vérifier que le chemin modifié s'exécute, sa fréquence, son coût inclusif et sa contribution au chemin critique. Mesurer aussi le travail déplacé et réfuter les hypothèses invalidées. Conserver les candidats utiles en vue d'un essai privé, sans les déclarer validés ni les substituer à la dernière référence physique.
- Référence physique immuable par moteur, jeu/version, scène, appareil/iOS, firmware, mode de rendu, qualité/résolution effective, réglages et état des caches. À défaut, prendre la paire mesurée comparable la plus récente en indiquant ses limites. Une nouvelle IPA compilée ne remplace jamais la référence validée sur appareil.
- `DEVICE_VALIDATED` exige au moins trois passages indépendants appariés A/B (alterner A/B et B/A), même trajet/sauvegarde, même durée (180 s minimum en jeu, adaptée aux opérations brèves), même état thermique initial et conditions externes comparables. Mesurer séparément le froid et le chaud, sans effacer les caches ou sauvegardes joueur. Pour un gain soutenu, relever également les résultats à 10, 20 et 30 minutes. Ne pas confondre images présentées/interpolées et FPS natifs. Comparer les temps d'image p95/p99 et la vitesse native.
- Seuils minimaux par défaut : FPS natifs +5 %, CPU/GPU ms par image -5 %, p99 -10 %, mJ par image native -10 %, réveils CPU/s -15 %, empreinte physique -5 %. Le gain doit dépasser la dispersion de référence et se reproduire dans les passages. Pour un autre indicateur fixer un seuil mesurable avant les essais ; un objectif explicite plus exigeant prime. Un gain suffit s'il respecte tous les garde-fous applicables, sans compensation par un score agrégé.
- Garde-fous non compensables : aucun crash, corruption, glitch, défaut audio, dégradation de rendu/résolution, ni régression mesurable de vitesse native, p99, mémoire et énergie hors bruit. Toute donnée essentielle manquante rend la validation physique non concluante. Ne pas inventer de journaux ou remplir une mesure inconnue avec une estimation. Un correctif fonctionnel prouvé peut être accepté indépendamment d'un gain FPS.
- Journal par expérience : hypothèse, SHA/IPA et scénario, mesures A/B dans leurs unités, dispersion, coût déplacé, tests/contrôles et verdict. À défaut de données physiques nouvelles, poursuivre les pistes vérifiables et utiliser `PROXY_CANDIDAT` / `NON_CONCLUANT` ; ne pas redemander systématiquement des logs. Ne déclarer un objectif atteint qu'avec les preuves requises. Une campagne terminée, une compilation et un épinglage ne valent pas validation physique ; conserver les règles de livraison et d'autorisation ci-dessus, sans relancer automatiquement une IPA ou un agent.

### Référentiel A18 Pro exécutable (obligatoire pour AutoResearch)

- Avant toute campagne sur un moteur, exécuter `python tools/autoresearch_a18pro.py profile <moteur>`. Le profil est commun à RewindBox, mais les chemins critiques et compteurs dépendent du moteur réellement actif. A18 Pro ARM64 (2 P + 4 E, GPU Apple 6 cœurs TBDR, mémoire unifiée 8 Go physiques) : ne pas inventer fréquence soutenue, bande passante, watts, limite mémoire iOS ou équivalence x86/ARM64. Budgets d'image : 30 FPS = 33,33 ms, 50 = 20 ms, 60 = 16,67 ms ; séparer le rafraîchissement écran et les images générées du débit invité.
- **Seule porte de décision :** exécuter \`python tools/autoresearch_a18pro.py compare <manifest-local.json>\` **pour chaque hypothèse de performance**, sur le parent immédiat et le candidat isolé, avant de conserver ou de cumuler le changement. Fixer la charge et la métrique avant l'essai, enregistrer le verdict JSON et les identités des deux révisions. Le contrôle final du lot est supplémentaire, jamais un substitut à ces preuves individuelles. Une validation de deux fonctions ne valide pas les autres patches.
- Les anciens référentiels exécutables et scores composites ont été retirés de la branche active. Interdiction de les recréer, de les télécharger/restaurer depuis Git, de réutiliser un ancien \`verify.py\`, harnais de score local ou copie de session pour décider d'un gain. Les archives de résultats ne sont pas des objectifs d'optimisation. Les tests fonctionnels, oracles, contrôles différentiels et compteurs directs conservés ne sont pas une preuve de performance sur A18 Pro.
- Une expérience comptée = une hypothèse distincte et falsifiable, testée sur le chemin réellement exécuté, avec résultat observable et décision. Répétitions d'une même mesure, référence initiale, doublons, préparation, compilation seule, contrôles statiques, relectures et validation finale ne sont pas des expériences d'optimisation supplémentaires. Un contrôle négatif n'est pas une nouvelle optimisation. Ne pas gonfler le compteur pour atteindre un quota.
- Si un mécanisme est moins rapide, invalide ou non mesurable, consigner \`NO_GAIN\`, \`REGRESSION\` ou \`NON_CONCLUANT\` et ne pas le retenir comme gain. Un candidat hôte pertinent reste \`PROXY_CANDIDAT\`, isolé/réversible, sans activation nouvelle par défaut ni promotion de la référence physique avant validation sur appareil. Un correctif de justesse démontré peut être intégré indépendamment du gain FPS, en le présentant comme tel. Ne pas dégrader la qualité ou la cadence pour fabriquer une amélioration.
- Hors iPhone : extraire la charge de travail depuis les traces réelles disponibles, figer leurs identités SHA-256, rejouer la même charge avec le code effectif et chronométrer/compter directement le travail (ns/opération, instructions, octets copiés, allocations, attentes, passes). Déclarer le matériel hôte et la méthode ; les tests ARM64/QEMU vérifient la logique, ils ne reproduisent pas les fréquences, le GPU ni l'énergie de l'A18 Pro. Le mode `host` de la porte exige une trace dérivée des logs réels et des mesures A/B indépendantes ; seul `PROXY_CANDIDAT` peut en résulter.
- Sur iPhone : fournir au mode `device` les passages appariés réels, leurs identités et sources locales vérifiables, paramètres, durée, métriques natives, méthode d'extraction et garde-fous. Le verdict `DEVICE_VALIDATED` ne vaut que pour la portée mesurée ; vérifier l'origine des chiffres dans les logs, car une empreinte ne certifie pas l'extraction. Ne jamais déposer les journaux privés dans GitHub. Si les données requises sont absentes, classer `NON_CONCLUANT` ; continuer l'analyse et les essais du vrai code disponibles sans fabriquer de comparaison, et compiler/épingler uniquement les candidats justifiés selon les règles de livraison.
- Ne pas utiliser un code de sortie 0 seul comme preuve physique : lire explicitement le verdict JSON et son mode. `NO_GAIN` et `REGRESSION` écartent la revendication ; `NON_CONCLUANT` n'autorise pas de promotion. Les fixtures de `selftest` contrôlent uniquement la logique de la porte, jamais les performances.

