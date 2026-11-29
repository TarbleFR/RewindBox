---
name: regression
description: "Auditer les régressions et préserver les contrats des moteurs et de l'application entre versions."
argument-hint: "[moteur ou diff] [baseline]"
disable-model-invocation: true
---

# Non-régression

Mission : $ARGUMENTS

- Lire `AGENTS.md`, les sections utiles de `docs/AI_TASK_BOARD.md` et `docs/PROJECT_RULES.md`. Identifier précisément référence validée, source candidate, composants réellement embarqués et changements concurrents. Examiner le diff et les contrats affectés.
- Vérifier le périmètre : autre moteur, pont natif, ABI, JIT, synchronisation GPU/CPU, données utilisateur, cache, save, manettes, audio, fermeture/reprise et génération de session uniquement s'ils sont concernés. Ne pas corriger hors axe.
- Examiner preuves et contrôles déjà existants pour les chemins normal, erreur, pression et arrêt. Ne pas réexécuter des vérifications validées avec entrées identiques ; aucun nouveau test/suite approfondie automatique. Si une vérification indispensable est impossible, le signaler.
- Pour performance S2Arm, consulter `docs/s2arm-benchmark-protocol.md` : même scénario et conditions, trois fenêtres valides par version, FPS natifs, frametimes, audio, mémoire et thermique ; vérifier les cas chauds/froids séparément. Ne pas déduire une absence de régression iPhone d'un runner hôte.
- Par défaut audit sans modification. Si correction demandée, traiter la cause dans le périmètre, préserver les replis, relire la tête distante avant push normal sur Claude et actualiser la section existante selon AGENTS.
- Bilan : risques bloquants, preuves disponibles, non exécuté, non mesuré, conditions de retour et verdict limité. Pas de compilation IPA, publication ni relance automatique.
