---
name: analyse-logs
description: "Analyser les journaux fournis et établir un diagnostic comparatif chiffré sans inventer de données."
argument-hint: "[fichiers ou scénario] [question]"
---

# Analyse de logs

Mission : $ARGUMENTS — à défaut, la demande courante. Utiliser ce skill uniquement lorsqu'il apporte une aide pertinente à cette mission ; son chargement ne crée pas de nouvelle autorisation.

- Lire `AGENTS.md`, puis les journaux fournis et la seule section utile de `docs/AI_TASK_BOARD.md`. Confirmer le moteur, titre/build, IPA et commit/pin, appareil/OS, durée, réglages réellement appliqués et état initial des caches.
- Reconstituer la chronologie des événements, délimiter les fenêtres valides et séparer lancement, compilation, jeu stable, changement thermique et fermeture/crash. Ne pas agréger de runs incompatibles ; documenter trous et couverture.
- Extraire valeurs, unités, dénominateurs et références précises aux lignes/événements. Calculer p50/p95/p99 seulement à partir des échantillons adaptés ; distinguer FPS natifs, présentations et interpolation. Ne pas traiter la dernière activité connue comme cause certaine d'un crash.
- Pour S2Arm appliquer `docs/s2arm-benchmark-protocol.md` : mêmes conditions, trois fenêtres valides par version pour conclure à un gain, cache chaud et froid séparés, audio et thermique inclus. Si les données manquent, marquer non mesuré.
- Classer les causes par preuve, impact et confiance ; pour chacune proposer le code/compteur à inspecter et une contre-expertise ou mesure discriminante. Ne pas exposer secrets ou logs privés bruts.
- Adapter le résultat à la mission courante : diagnostic et actions prioritaires, ou correction des causes si demandée. Utiliser les contrôles ciblés autorisés par AGENTS pour confirmer une hypothèse ; conserver les preuves utiles dans les documents existants.
