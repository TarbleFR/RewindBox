---
name: gpu
description: "Optimiser le rendu GPU, Metal 4/NVN2, PSO, shaders, passes et transferts, avec exactitude visuelle."
argument-hint: "[moteur et scénario] [goulot]"
disable-model-invocation: true
---

# GPU et rendu

Mission : $ARGUMENTS

- Lire `AGENTS.md`, la section moteur de `docs/AI_TASK_BOARD.md`, ses contraintes dans `docs/PROJECT_RULES.md` et pour S2Arm l'axe GPU de `docs/s2arm-manual-status.md`. Vérifier le pin et les patches effectivement appliqués.
- Séparer coût CPU d'encodage/soumission, GPU, attente de fence, présentation, compilation première utilisation et upload. Quantifier passes/encodeurs, draw/dispatch, load/store, trafic, copies, barrières, MSAA/resolve, ombres et PSO selon les compteurs disponibles.
- Chercher le levier dominant : TBDR, fusion de passes/clears réellement compatibles, élision de stores prouvés écrasés, buffers uniformes, uploads par sous-ressource, déduplication et cache pipeline persistant. Respecter alias, subresources, états, écritures invitées, barrières, fences, visibilité et ordre.
- Interdire la suppression d'une dépendance non prouvée, le skip de dessins, les textures incorrectes et les substitutions non autorisées de qualité. Distinguer Metal 3 hôte de Metal 4 A18 Pro ; ne pas extrapoler une capture synthétique en gain FPS physique.
- Si implémentation demandée : changements génériques au backend concerné, exceptions par titre uniquement avec justification mesurée ; un mécanisme isolable par patch et retour sûr. Utiliser uniquement les contrôles existants nécessaires conformément à AGENTS.
- Rendre compte des preuves de pixels/ordre disponibles, du temps GPU et des frametimes, de la chauffe et des limites ; séparer FPS natifs et frame generation. Actualiser le suivi S2Arm si modifié. Pas de compilation IPA ni d'autre axe sans demande.
