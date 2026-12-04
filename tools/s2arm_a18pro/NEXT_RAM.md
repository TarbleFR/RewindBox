# Reprise manuelle · RAM S2Arm · A18 Pro

> **Archive — pas de consigne de reprise.** Le référentiel autonome précédent est retiré. Appliquer [AGENTS.md §6](../../AGENTS.md#6-autoresearch--évaluation-physique-tous-les-moteurs) et [la porte A18 Pro](../autoresearch_a18pro.py) à chaque expérience. Les anciens résultats ne justifient pas de nouveaux gains ; la reprise est manuelle.

> Référence de banc et de protocole uniquement. État courant unique : [fiche S2Arm](../../docs/s2arm-manual-status.md). Ne pas lire ce document comme un chantier actif ni une instruction de relance.


> État documentaire du 28 novembre 2026 : reprise exclusivement manuelle, à la demande du mainteneur. Aucun enchaînement automatique. Référence livrée : IPA 850 / moteur 0540. [État commun](../../docs/s2arm-manual-status.md). Mesures A18 Pro de cette IPA non disponibles.


- Base `7c476455b`, lot 0495–0501. Cartographie, chiffres et limites dans la [preuve RAM](../../docs/evidence/s2arm-ram-0495-0500.md). 0462, 0474–0476, 0480 et 0484 restent la référence des correctifs antérieurs.
- Compilations iPhoneOS vertes sur macOS 15 et 26. [0495–0500](https://github.com/TarbleFR/RewindBox/actions/runs/46021860184) avec les contrôles runtime sur macOS 26, [0501](https://github.com/TarbleFR/RewindBox/actions/runs/46022538892) pour la version finale. Mesures iPhone en attente.
- Sur iPhone17,2, faire les trois fenêtres appariées et trois cycles fermeture/relance avec une trace de résidence et de marge. Priorité à la part anonyme, aux pages fichier, au tas NativeAOT et aux piles encore vivantes après fermeture. Recouper les compteurs avec le [Banc d’essai](../../docs/s2arm-benchmark-protocol.md).
- Le compromis 0501 préserve la latence aléatoire NativeAOT de référence sur Linux et économise 1,56 Mio de tas vivant à 205 058 fichiers. Quantifier la fréquence des déplacements distants chevauchants. Pour RomFS, séparer coût de première construction, ouverture de l’index existant, lectures normales et chemin rare de rebond après EFAULT. Mesurer débit et p95/p99 avant toute modification de ce rebond.
- Si les mesures le justifient, rechercher le poids des objets de fichiers froids et le coût de leur reconstruction, ou comptabiliser les pages fichier privées/partagées par backing. Ne fixer aucune limite physique à partir du seul VA ou de la capacité nominale de l’appareil.
- Garder les données utilisateur, le cache shader/PSO, les permissions exécutables et le travail graphique hors du lot mémoire. Vérifier `Claude` et la prochaine numérotation avant reprise.


## Mise à jour 28 novembre
- 0530 rend le recensement lourd du tas optionnel ; 0531 indexe les orphelins et 0534 vide l'index lors du changement de session. [Contre-expertise 849](../../docs/evidence/s2arm-849-counteraudit/README.md). Ne pas déduire d'économie physique du seul banc hôte.
