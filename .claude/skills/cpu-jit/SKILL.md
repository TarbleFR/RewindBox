---
name: cpu-jit
description: "Optimiser CPU, ARM64/JIT, runtime, IPC et threads sans casser la sémantique invitée."
argument-hint: "[moteur] [symptôme]"
---

# CPU, JIT et synchronisation

Mission : $ARGUMENTS — à défaut, la demande courante. Utiliser ce skill uniquement lorsqu'il apporte une aide pertinente à cette mission ; son chargement ne crée pas de nouvelle autorisation.

- Lire `AGENTS.md`, la section moteur de `docs/AI_TASK_BOARD.md`, les contraintes ciblées de `docs/PROJECT_RULES.md` et pour S2Arm l'axe CPU/runtime de `docs/s2arm-manual-status.md`.
- Identifier si le coût vient de la recompilation, du code invité, du dispatch, des accès mémoire, IPC, allocations, appels système, I/O, contention, spin/polling, réveils ou ordonnanceur. Vérifier les mesures par thread et la couverture ; ne pas confondre temps d'attente et temps CPU.
- Prioriser le hot path mesuré : supprimer travail redondant, amortir lookups/allocations, réduire contention et réveils, exploiter ARM64/NEON lorsque le profil le justifie. Préserver progrès, latence, ordre mémoire, exceptions, précision, ABI et synchronisation du guest.
- Conserver les protections JIT/W^X, identités des caches, génération de session, bornes des allocations et chemins de repli. Évaluer les budgets JIT et les échanges entre composants si le périmètre le permet, avec ownership explicite, mesures et garde-fous existants. Vérifier l'absence de perte de réveil, deadlock ou starvation.
- Pour une implémentation, traiter les goulots liés à l'objectif demandé, avec changements isolables et contrôles ciblés selon AGENTS. Vérifier la compatibilité avec le moteur réellement embarqué.
- Bilan : temps CPU et JIT, coût/événements par seconde, latences p95/p99, fluidité/audio, énergie si mesurée, limites/repli. Actualiser le suivi S2Arm si modifié.
