# Reprise manuelle · Thermique S2Arm · A18 Pro

> **Archive — pas de consigne de reprise.** Le référentiel autonome précédent est retiré. Appliquer [AGENTS.md §6](../../AGENTS.md#6-autoresearch--évaluation-physique-tous-les-moteurs) et [la porte A18 Pro](../autoresearch_a18pro.py) à chaque expérience. Les anciens résultats ne justifient pas de nouveaux gains ; la reprise est manuelle.

> Référence de banc et de protocole uniquement. État courant unique : [fiche S2Arm](../../docs/s2arm-manual-status.md). Ne pas lire ce document comme un chantier actif ni une instruction de relance.


> État documentaire du 28 novembre 2026 : reprise exclusivement manuelle, à la demande du mainteneur. Aucun enchaînement automatique. Référence livrée : IPA 850 / moteur 0540. [État commun](../../docs/s2arm-manual-status.md). Mesures A18 Pro de cette IPA non disponibles.


- Base `5a4b9ef24`, patches 0502–0505. [Audit, banc hôte et protocole 30 min](../../docs/evidence/s2arm-thermal-0502-0505.md). Les fichiers de suivi CPU, GPU et RAM gardent leurs propres résultats.
- La politique existante garde la priorité en Fair, Serious, Critical, Low Power Mode et sous pression mémoire. Les voies d’archives et de PSO enregistrés conservent leurs règles de persistance. Le garde à partir de la sonde est optionnel, `S2A_RB_ENERGY_SPEC_GUARD=1`. L’observation seule utilise `S2A_RB_ENERGY_DIAG=1`.
- Le [run 46024696863](https://github.com/TarbleFR/RewindBox/actions/runs/46024696863) compile `584435cb9` sur macOS 15 et 26. Vérifier qu’un chargement utile ne se déplace pas sur le premier dessin. Sur iPhone17,2, mesurer le délai avant le régime lent et les p95/p99 à cadence native, avec et sans garde. Si la qualité, la cadence native ou une latence utile régresse, conserver le témoin pendant l’ajustement.
- Relever les réveils des travaux facultatifs, y compris la sonde et les délais de secours, puis distinguer le coût des archives, la prélecture et les workers déjà enregistrés. Le writer d’archives réessaie à 250 ms quand son admission est refusée. Relever sa fréquence effective et sa durée de persistance avant une stratégie sur événement. Toute modification du GPU, de l’ordonnancement invité ou des ressources mémoire se coordonne avec leur responsable.
- [Contre-expertise 0513–0517](../../docs/evidence/s2arm-counterreview-0513-0516.md). Le garde 0513–0514 repart après un régime inéligible et rend les places après deux relevés légers. Une sonde retardée conserve l’âge de sa soumission. Un échec d’encodeur libère la réservation de sonde.
- Vérifier la tête distante de `Claude` et la numérotation avant la prochaine intervention. Ne générer aucune IPA pour ce chantier.
- 0524–0527 ajoutent une prévention optionnelle au gouverneur, une cadence de sonde et un réveil d’archives sur admission. Utiliser un seul nouveau levier à la fois et conserver les configurations témoins. [Audit et protocole 30 min](../../docs/evidence/s2arm-thermal-0524-0527.md).
- [Banc différentiel et analyseur](thermal/README.md). Calibrer et évaluer sur des sessions distinctes. Les FPS natifs, l’avance réelle et la consommation du candidat restent à mesurer sur iPhone. L’interface Apple fournit l’état OS et des horodatages. GPU W et mJ/image exigent une mesure de puissance/énergie distincte.
- [CI 46041272246](https://github.com/TarbleFR/RewindBox/actions/runs/46041272246), source `4526a952`. Moteur iPhoneOS construit sur les deux runners et cinq chemins de réouverture de cache vérifiés sur macOS 26.
- [Contre-expertise 0528–0529](../../docs/evidence/s2arm-thermal-0528-0529.md). Reprise sur deux mesures valides et publication de la sonde limitée à sa session. À contrôler sur les reprises réelles pendant l’A/B.


## Mise à jour 28 novembre
- 0537 réveille les travailleurs de premier plan en `energy_one`, 0538 applique la cadence adaptative aux modes de prédiction et refuse les images sans horodatage comme preuve de récupération, 0539 ne réveille l'écrivain d'archives que sur l'attente de place. [CI 46153553053](https://github.com/TarbleFR/RewindBox/actions/runs/46153553053). L'endurance et la consommation restent à mesurer sur appareil.
