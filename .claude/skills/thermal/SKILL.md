---
name: thermal
description: "Réduire la consommation et le throttling, en priorité S2Arm sur iPhone A18 Pro, sans sacrifier le jeu."
argument-hint: "[moteur et scénario] [objectif]"
---

# Thermique et énergie

Mission : $ARGUMENTS — à défaut, la demande courante. Utiliser ce skill uniquement lorsqu'il apporte une aide pertinente à cette mission ; son chargement ne crée pas de nouvelle autorisation.

- Lire `AGENTS.md`, la section moteur de `docs/AI_TASK_BOARD.md` et, pour S2Arm, l'axe thermique de `docs/s2arm-manual-status.md` ainsi que le protocole `docs/s2arm-benchmark-protocol.md`. Consulter seulement les preuves utiles.
- Identifier séparément GPU, CPU actif/attentes/réveils, mémoire/bande passante, compilations PSO, I/O et coût hôte. Comparer des fenêtres et identités équivalentes ; distinguer état thermique iOS, fréquence mesurée, puissance mesurée et estimations.
- Réduire d'abord le travail évitable : polling, broadcasts, copies, soumissions, compilation spéculative, tâches de fond. Examiner l'admission anticipative, QoS et hystérésis sans bloquer le travail indispensable ni perdre les réveils. Préserver la persistance des caches compatibles et les délais de fermeture.
- Privilégier les économies à qualité, vitesse et FPS constants. Si la demande autorise un compromis, comparer son coût visuel et son bénéfice réel, avec retour réversible. L'état Nominal reste un objectif à mesurer.
- Pour une mission de correction, traiter les causes CPU/GPU/RAM/I/O qui contribuent au même objectif ; isoler les mécanismes, préserver les replis et la synchronisation, vérifier les changements selon AGENTS.
- Bilan : hypothèse vérifiée, changements, p50/p95/p99, FPS natifs et affichés séparés, temps par état thermique, énergie par image si disponible, audio, durée, limites et repli. Exiger le protocole appareil avant de conclure à un gain soutenu. Actualiser le suivi S2Arm selon AGENTS si le code S2Arm change.
