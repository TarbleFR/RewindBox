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

## 6. Optimisations directes — preuve sur appareil

- AutoResearch est définitivement retiré du projet par décision du mainteneur (6 décembre 2026). Ne pas l'utiliser, l'appeler, le réinstaller, recréer ses outils, reprendre ses campagnes, ni consulter ou réutiliser ses anciens journaux, scores, projections, résultats ou copies dans Git, les sauvegardes, les discussions et les outils externes. Cette règle vaut pour tous les moteurs et tous les agents.
- Repartir exclusivement du code et du pin actuels de chaque moteur sur Claude, en conservant les corrections et optimisations déjà retenues après les consolidations. Les anciens lots sont historiques : ne pas les réintroduire ou les retirer en bloc. Les identités et reçus historiques restent des preuves de livraison, jamais des références d'optimisation.
- Sur demande explicite, analyser les nouveaux journaux physiques de l'iPhone et le chemin réellement exécuté. Identifier la cause dominante avant de modifier le code. Privilégier les correctifs simples, ciblés et réversibles ; vérifier la fidélité, la synchronisation, la stabilité et l'absence de régression. Aucun quota, boucle autonome ou score synthétique.
- Conserver les tests de justesse, contrats ABI, contrôles de compilation, oracles et diagnostics réellement utiles, indépendamment de l'ancien dispositif. Une mesure hôte ou simulateur est limitée à son environnement ; elle ne prouve ni les FPS, ni l'énergie, ni la chauffe de l'A18 Pro. Ne pas extrapoler.
- Pour toute revendication de gain sur iPhone, comparer des sessions physiques identifiées, à jeu, scène, réglages, qualité, résolution effective, caches et conditions thermiques comparables. Mesurer FPS natifs, vitesse, frametime p95/p99, gels, mémoire et thermique ; distinguer FPS natifs, interpolés et présentés. Ne déclarer un gain que si les mesures le démontrent ; sinon noter « non mesuré » ou « non concluant ». Ne pas inventer de résultat ou dégrader la qualité.
- Respecter les règles de livraison et d'autorisation précédentes ; aucun nouveau chantier ou compilation inutile.
