---
name: thermal
description: "Réduire la consommation et le throttling, en priorité S2Arm sur iPhone A18 Pro, sans sacrifier le jeu."
argument-hint: "[moteur et scénario] [objectif]"
disable-model-invocation: true
---

# Thermique et énergie

Mission : $ARGUMENTS

- Lire `AGENTS.md`, la section moteur de `docs/AI_TASK_BOARD.md` et, pour S2Arm, l'axe thermique de `docs/s2arm-manual-status.md` ainsi que le protocole `docs/s2arm-benchmark-protocol.md`. Consulter seulement les preuves utiles.
- Identifier séparément GPU, CPU actif/attentes/réveils, mémoire/bande passante, compilations PSO, I/O et coût hôte. Comparer des fenêtres et identités équivalentes ; distinguer état thermique iOS, fréquence mesurée, puissance mesurée et estimations.
- Réduire d'abord le travail évitable : polling, broadcasts, copies, soumissions, compilation spéculative, tâches de fond. Examiner l'admission anticipative, QoS et hystérésis sans bloquer le travail indispensable ni perdre les réveils. Préserver la persistance des caches compatibles et les délais de fermeture.
- Ne pas maquiller la chauffe par un plafond FPS, une baisse de résolution/qualité, une limitation de vitesse, une suppression de synchronisation ou un déplacement non mesuré de charge. Ne pas promettre Nominal si les données physiques ne le démontrent pas.
- Si une correction est demandée, isoler chaque mécanisme, garder les replis/interrupteurs existants et les invariants de synchronisation ; ne modifier que le moteur demandé. Pas de nouvelle suite de tests ni de build implicite.
- Bilan : hypothèse vérifiée, changements, p50/p95/p99, FPS natifs et affichés séparés, temps par état thermique, énergie par image si disponible, audio, durée, limites et repli. Exiger le protocole appareil avant de conclure à un gain soutenu. Actualiser le suivi S2Arm selon AGENTS si le code S2Arm change.
