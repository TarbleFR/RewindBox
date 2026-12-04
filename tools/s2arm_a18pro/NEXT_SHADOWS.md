# Ombres NVN2 sur A18 Pro

> **Archive — pas de consigne de reprise.** Le référentiel autonome précédent est retiré. Appliquer [AGENTS.md §6](../../AGENTS.md#6-autoresearch--évaluation-physique-tous-les-moteurs) et [la porte A18 Pro](../autoresearch_a18pro.py) à chaque expérience. Les anciens résultats ne justifient pas de nouveaux gains ; la reprise est manuelle.

> Référence de banc et de protocole uniquement. État courant unique : [fiche S2Arm](../../docs/s2arm-manual-status.md). Ne pas lire ce document comme un chantier actif ni une instruction de relance.


> État documentaire du 28 novembre 2026 : reprise exclusivement manuelle, à la demande du mainteneur. Aucun enchaînement automatique. Référence livrée : IPA 850 / moteur 0540. [État commun](../../docs/s2arm-manual-status.md). Mesures A18 Pro de cette IPA non disponibles.


[Cartographie, contre-expertise et protocole](../../docs/evidence/s2arm-shadows/README.md)

- Le diagnostic de l’IPA 824 attribue 382 Mio logiques aux quatre niveaux du grand atlas. Les compteurs GPU de cette capture donnent quelques dizaines de microsecondes par passe. Mesurer d’abord les copies réellement déclenchées et la durée des passes de profondeur.
- 0518 corrige les tailles logiques des plans D16 et D32S8, détaille les snapshots avec `S2A_RB_SHADOW_TRACE=1` et distingue les passes depth-only du profil GPU.
- 0519 teste `S2A_RB_SHADOW_MIP_CACHE=1`. Seuls les clears Metal natifs dont le niveau et les couches sont validés peuvent garder un snapshot du même objet pour un sous-ensemble disjoint. À 0, les invalidations historiques s’appliquent.
- 0520 étend la protection des lectures en cours de passe aux dessins qui utilisent une cible de profondeur sans cible couleur. Le témoin `S2A_RB_SHADOW_DEPTH_FEEDBACK=0` permet d’isoler la correction.
- Lancer le Banc d’essai à 1× avec la génération d’images désactivée et conserver `S2A_RB_SHADOW_SCALE=1`. Le profil GPU est une capture à part. Les comparaisons longues gardent la trace désactivée et la même résolution.


## Mise à jour 28 novembre
- 0521–0523 : comparaison différentielle et garde des producteurs non classés ; banc Metal 3, 17 → 1 copies après 16 clears disjoints, pixels exacts. 0536 : niveau 1 échantillonné pendant l'écriture du niveau 0, zéro copie contre une avec `S2A_RB_DEPTH_FB_DISJOINT=0`, profondeur/stencil exacts. [CI 46153553053](https://github.com/TarbleFR/RewindBox/actions/runs/46153553053). Gain GPU iPhone non mesuré.
