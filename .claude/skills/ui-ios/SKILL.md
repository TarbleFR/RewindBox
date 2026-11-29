---
name: ui-ios
description: "Concevoir et corriger l'interface Flutter/iOS RewindBox, Liquid Glass, manette et fluidité."
argument-hint: "[écran ou interaction] [changement]"
---

# Interface iOS

Mission : $ARGUMENTS — à défaut, la demande courante. Utiliser ce skill uniquement lorsqu'il apporte une aide pertinente à cette mission ; son chargement ne crée pas de nouvelle autorisation.

- Lire `AGENTS.md`, la section concernée de `docs/AI_TASK_BOARD.md`, `ARCHITECTURE.md` et les contraintes pertinentes de `docs/PROJECT_RULES.md`. Inspecter l'écran, composants et thème existants avant d'ajouter quoi que ce soit.
- Respecter les couches Flutter, les ponts Swift/UIKit et l'ownership/génération de session. Déporter les travaux lourds hors du thread UI et préserver la bibliothèque.
- Conserver la cohérence Liquid Glass, contraste, tailles accessibles, paysage, safe areas, navigation manette/focus, traductions et ressources. Réutiliser les composants ; préserver réglages et états existants.
- Optimiser la cadence d'interface (120 Hz lorsque supportée et demandée) via réduction des rebuilds, images décodées, layouts et animations coûteuses. Séparer cadence UI, FPS jeu et chauffe ; ne pas imposer une fréquence de jeu ou un effet visuel permanent.
- Adapter l'ampleur du diff à l'expérience demandée, y compris les services et ponts nécessaires. Vérifier chargement/erreur, action réussie, retour, manette et accessibilité selon AGENTS ; distinguer validation hôte et iPhone.
- Bilan : écrans/composants modifiés, comportement et limites de validation, éventuel impact de performances mesuré. Conserver le périmètre et la fin de mission définis par AGENTS.
