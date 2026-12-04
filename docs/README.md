# Documentation RewindBox — point d'entrée

> **Évaluation actuelle (4 décembre 2026) :** seul [AGENTS.md §6](../AGENTS.md#6-autoresearch--évaluation-physique-tous-les-moteurs) et [l'évaluateur A18 Pro](../tools/autoresearch_a18pro.py) définissent la décision par expérience. Les anciens référentiels et scores ont été retirés ; ne pas relancer les commandes archivées. Les preuves datées et tests fonctionnels restent conservés.

**Lire uniquement ce qui est nécessaire à la demande.** Les consignes de travail sont exclusivement dans [AGENTS.md](../AGENTS.md). Les autres documents sont des références, jamais des autorisations de lancer une mission. Reprise manuelle uniquement.

## Parcours court (par défaut)

| Besoin | Lecture |
| --- | --- |
| Règles de travail | [AGENTS.md](../AGENTS.md) ; [CLAUDE.md](../CLAUDE.md) n'est qu'un renvoi |
| Dernière IPA, état des moteurs, points ouverts | [AI_TASK_BOARD.md](AI_TASK_BOARD.md), section concernée |
| Architecture Flutter/iOS | [ARCHITECTURE.md](../ARCHITECTURE.md), section concernée |
| Contraintes fonctionnelles | [PROJECT_RULES.md](PROJECT_RULES.md), section concernée |
| S2Arm : CPU, GPU, RAM, thermique, parallélisme, ombres | [s2arm-manual-status.md](s2arm-manual-status.md), axe concerné |
| Mesures sur iPhone | [s2arm-benchmark-protocol.md](s2arm-benchmark-protocol.md) si S2Arm, sinon protocole lié à la fiche moteur |
| Compilation / IPA | [Recette standard, règle](standard-delivery-recipe.md#1-la-règle), [mode d'emploi](standard-delivery-recipe.md#3-mode-demploi) et manifeste courant |
| Release publique et source exacte | [README public](../README.md#build-from-source), manifestes et reçus liés |

Les neuf documents de pilotage sont AGENTS, le renvoi CLAUDE, ce guide, AI_TASK_BOARD, ARCHITECTURE, PROJECT_RULES, s2arm-manual-status, s2arm-benchmark-protocol et standard-delivery-recipe. Le README public et les documents techniques locaux ont leur propre rôle. **Une tâche ordinaire commence avec AGENTS et la section utile du tableau de bord, pas neuf fichiers ni l'intégralité de docs/.**

## Archives et preuves sur demande

Les rapports datés, anciens plans `build*.md`, `rpcs3-core*.md`, `melonx-*.md`, documents d'expérience, `docs/evidence/`, `docs/history/` et fiches `tools/s2arm_a18pro/NEXT_*.md` restent consultables à leur emplacement pour ne pas casser les références. Ils ne constituent pas une seconde feuille de route. Dates, branches, propriétaires, statuts « current », « pending » et procédures de ces rapports sont historiques. Vérifier la source et le reçu actuels avant toute action.

- [Instantané intégral du tableau de bord avant refonte](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/AI_TASK_BOARD.md) : résultats et tableau historique S2Arm ; [historique des décisions](history/README.md).
- [Recette et reçus historiques](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/standard-delivery-recipe.md) ; sections datées 4 et suivantes décrivent des livraisons passées, pas la prochaine.
- [Caches des producteurs](engine-build-caches.md) et [cache hôte chiffré](ipa-incremental-build.md) seulement si la demande porte sur la compilation.
- [Archives de branches](https://github.com/TarbleFR/RewindBox/blob/1a734455b8162ed70c7cf8e7a7fc76f85e5af69e/docs/branch-archive.md) et [tri Actions historique](actions-history-triage-2026-11-13.md), sans opération automatique.
- [Licences et crédits](LEGAL_AND_CREDITS.md), [accès aux sources](SOURCE_CODE_ACCESS.md), [licences racine](../LICENSE.md), [notices](../NOTICE.md) et `assets/legal/` : références obligatoires lorsque concernées. Ne pas les retirer ni les condenser au détriment des obligations.
- `RELEASE_NEXT.md`, `RELEASE_NEXT_LICENSE_REVIEW.md`, `releases/NEXT.md` sont des états historiques ; ne pas les lire comme la prochaine IPA.

## Rangement durable

1. Un fait actuel a un seul emplacement : statut dans AI_TASK_BOARD, contraintes dans PROJECT_RULES, règles dans AGENTS, mécanique de livraison dans la recette, état détaillé S2Arm dans sa fiche. Les JSON de provenance priment sur les résumés.
2. Mettre à jour la section existante, pas créer un nouveau MD par essai, reprise, agent ou petite correction. Ajouter un rapport de preuve seulement si des résultats substantiels et reproductibles ne tiennent pas dans la fiche.
3. Ne pas parcourir récursivement les archives pour une tâche courante. Une preuve ancienne est lue uniquement si elle répond à la question technique ou justifie une décision.
4. Ne supprimer ou déplacer un document historique que si ses données sont préservées et ses références entrantes, scripts, licences et reçus contrôlés. Les liens Git immuables remplacent les doublons documentaires lorsque c'est sûr.
5. Documentation seule : contrôler les liens modifiés, utiliser `[skip ci]`, aucun test moteur, aucune IPA, aucune relance.
