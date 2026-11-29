---
name: ui-ios
description: "Concevoir et corriger l'interface Flutter/iOS RewindBox, Liquid Glass, manette et fluidité."
argument-hint: "[écran ou interaction] [changement]"
disable-model-invocation: true
---

# Interface iOS

Mission : $ARGUMENTS

- Lire `AGENTS.md`, la section concernée de `docs/AI_TASK_BOARD.md`, `ARCHITECTURE.md` et les contraintes pertinentes de `docs/PROJECT_RULES.md`. Inspecter l'écran, composants et thème existants avant d'ajouter quoi que ce soit.
- Respecter les couches Flutter : écrans/widgets, providers, services, repositories. Garder les ponts Swift/UIKit ciblés et l'ownership/génération de session ; ne pas déplacer de découverte lourde sur le thread UI ni réinitialiser la bibliothèque.
- Conserver la cohérence Liquid Glass, contraste, tailles accessibles, paysage, safe areas, navigation manette/focus, traductions et ressources. Réutiliser les composants ; préserver réglages et états existants.
- Optimiser la cadence d'interface (120 Hz lorsque supportée et demandée) via réduction des rebuilds, images décodées, layouts et animations coûteuses. Séparer cadence UI, FPS jeu et chauffe ; ne pas imposer une fréquence de jeu ou un effet visuel permanent.
- Limiter le diff à l'interface demandée. Vérifier états chargement/erreur, action réussie, retour, manette et accessibilité avec contrôles existants nécessaires ; ne pas prétendre avoir testé sur iPhone sans preuve. Ne pas lancer de nouvelle suite ou IPA implicitement.
- Bilan : écrans/composants modifiés, comportement et limites de validation, éventuel impact de performances mesuré. Aucune refonte non demandée, reprise automatique ni modification d'un moteur sans autorisation.
