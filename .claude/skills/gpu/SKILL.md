---
name: gpu
description: "Optimiser le rendu GPU, Metal 4/NVN2, PSO, shaders, passes et transferts, avec exactitude visuelle."
argument-hint: "[moteur et scénario] [goulot]"
---

# GPU et rendu

Mission : $ARGUMENTS — à défaut, la demande courante. Utiliser ce skill uniquement lorsqu'il apporte une aide pertinente à cette mission ; son chargement ne crée pas de nouvelle autorisation.

- Lire `AGENTS.md`, la section moteur de `docs/AI_TASK_BOARD.md`, ses contraintes dans `docs/PROJECT_RULES.md` et pour S2Arm l'axe GPU de `docs/s2arm-manual-status.md`. Vérifier le pin et les patches effectivement appliqués.
- Séparer coût CPU d'encodage/soumission, GPU, attente de fence, présentation, compilation première utilisation et upload. Quantifier passes/encodeurs, draw/dispatch, load/store, trafic, copies, barrières, MSAA/resolve, ombres et PSO selon les compteurs disponibles.
- Chercher le levier dominant : TBDR, fusion de passes/clears réellement compatibles, élision de stores prouvés écrasés, buffers uniformes, uploads par sous-ressource, déduplication et cache pipeline persistant. Respecter alias, subresources, états, écritures invitées, barrières, fences, visibilité et ordre.
- Autoriser toute transformation dont l'équivalence de rendu et de synchronisation est démontrée (dont élimination de dessins redondants). Évaluer les compromis de qualité seulement s'ils font partie de la demande. Distinguer les preuves Metal 3 hôte des mesures Metal 4 A18 Pro.
- Pour une implémentation, combiner les leviers GPU et hôte nécessaires à l'objectif demandé ; privilégier les corrections génériques, avec exceptions par titre justifiées, mécanismes isolables et retour sûr. Vérifier selon AGENTS.
- Rendre compte des preuves de pixels/ordre disponibles, du temps GPU et des frametimes, de la chauffe et des limites ; séparer FPS natifs et frame generation. Actualiser le suivi S2Arm si modifié.
