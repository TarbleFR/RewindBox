---
name: memory
description: "Réduire le footprint RAM, les allocations et les copies, en conservant la stabilité sous pression mémoire."
argument-hint: "[moteur] [symptôme ou budget]"
disable-model-invocation: true
---

# RAM et pression mémoire

Mission : $ARGUMENTS

- Lire `AGENTS.md`, la section moteur de `docs/AI_TASK_BOARD.md`, `docs/PROJECT_RULES.md` ciblé et pour S2Arm l'axe RAM de `docs/s2arm-manual-status.md` et le protocole appareil.
- Attribuer les postes (guest, JIT, textures, buffers/staging, caches, hôte, allocations natives). Distinguer footprint, mémoire logique compressée, allocations Metal et résidence inconnue ; ne pas additionner des ledgers recouvrants. Chercher pics, copies, doublons, fragmentation, page-ins et croissance intersession.
- Réduire copies intermédiaires et réutiliser buffers si l'ownership, la durée de vie et les fences le prouvent. Préférer quotas adaptatifs des caches facultatifs et objets reconstructibles, avec réserve de rendu, hystérésis, évictions bornées et comptage par génération.
- Ne pas vider les sauvegardes ni caches joueur persistants, toucher le pool JIT hors périmètre, libérer des ressources en vol, confondre RAM disponible avec budget autorisé ou créer de la dette en recompilations/IO. Préserver le broker et les protections du moteur.
- Si correction demandée : isoler le mécanisme et son retour, garder les chemins sparse/convertis/alias sûrs ; vérifier les invariants d'ownership, pression et arrêt/relance avec les contrôles existants. Pas de nouvelle suite ni build implicite.
- Bilan : footprint/pic, allocations/copies évitées, marge et compteurs de pression, page-ins, saccades, stabilité à la relance ; préciser ce qui est hôte, synthétique ou iPhone. Actualiser le suivi S2Arm si modifié.
