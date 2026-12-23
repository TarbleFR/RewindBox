---
name: memory
description: "Réduire le footprint RAM, les allocations et les copies, en conservant la stabilité sous pression mémoire."
argument-hint: "[moteur] [symptôme ou budget]"
---

# RAM et pression mémoire

Mission : $ARGUMENTS — à défaut, la demande courante. Utiliser ce skill uniquement lorsqu'il apporte une aide pertinente à cette mission ; son chargement ne crée pas de nouvelle autorisation.

- Lire `AGENTS.md`, la section moteur de `docs/AI_TASK_BOARD.md`, `docs/PROJECT_RULES.md` ciblé et pour S2Arm l'axe RAM de `docs/s2arm-manual-status.md` et le protocole appareil.
- Attribuer les postes (guest, JIT, textures, buffers/staging, caches, hôte, allocations natives). Distinguer footprint, mémoire logique compressée, allocations Metal et résidence inconnue ; ne pas additionner des ledgers recouvrants. Chercher pics, copies, doublons, fragmentation, page-ins et croissance intersession.
- Réduire copies intermédiaires et réutiliser buffers si l'ownership, la durée de vie et les fences le prouvent. Préférer quotas adaptatifs des caches facultatifs et objets reconstructibles, avec réserve de rendu, hystérésis, évictions bornées et comptage par génération.
- Préserver sauvegardes, caches persistants compatibles, ressources en vol, broker et protections du moteur. Évaluer les budgets, y compris JIT si la mission le concerne, selon les limites réelles et le coût des recompilations/I/O.
- Pour une correction, combiner les leviers mémoire utiles à l'objectif ; isoler les mécanismes et leurs replis, préserver les chemins sparse/convertis/alias, vérifier ownership, pression et arrêt/relance selon AGENTS.
- Bilan : footprint/pic, allocations/copies évitées, marge et compteurs de pression, page-ins, saccades, stabilité à la relance ; préciser ce qui est hôte, synthétique ou iPhone. Actualiser le suivi S2Arm si modifié.
