# S2Arm — état des chantiers au 28 novembre 2026

**Reprise exclusivement manuelle.** Ce document remplace les anciens fichiers de reprise GPU et CPU `NEXT.md` et `NEXT_CPU.md`. Il conserve leurs résultats et les pistes ouvertes ; il ne constitue ni une mission en cours ni une consigne de relance. Aucun agent, minuterie, tâche T3 ou nouvelle exécution automatique ne doit être créé sur cette base. Seule la demande explicite du mainteneur ouvre un chantier, qui s'arrête au résultat demandé.

## Référence vérifiée

- Branche `Claude`, amont moteur `6b6a5715`, source du moteur `a29a3a865`, série jusqu'au patch **0540**. [Compilation iPhoneOS](https://github.com/TarbleFR/RewindBox/actions/runs/46153553053).
- [IPA privée 850](evidence/rewind850/delivery.json), source `7658e75c1`, [livraison vérifiée](https://github.com/TarbleFR/RewindBox/actions/runs/46163092475). XeniaCore également reconstruit, aucun résultat de jeu de cette IPA sur iPhone.
- Estimation S2Arm : **50 %**, jalons I/R/C/P/S 50/60/65/35/25 ; [suivi complet et historique](AI_TASK_BOARD.md#s2arm). Ne pas confondre banc hôte, compilation et performances sur A18 Pro.
- Les objectifs restent cadence native stable, 1× sans baisse de qualité, moindre énergie par image et conservation des sauvegardes, réglages et caches. Le [protocole physique](s2arm-benchmark-protocol.md) est une référence de mesure, pas une demande de lancement.

## GPU — état et points ouverts

- 0477/0478 : sur rejeu Metal 3, 677 recherches évitées, 668 liaisons par décalage, 32 liaisons complètes, zéro liaison identique sautée ; débit réel inconnu.
- 0481/0485 : uploads GOB peu denses, jusqu'à une couche et un mip disjoints sans padding. Cas CPU 1 Mio → 16 Kio, 12/12 paires favorables, 24 sous-ressources exactes sur Metal. 0482 : 17 → 12 barrières AIR mesh/task ; exécution mesh non prise en charge par le runner. 0483 : 11 → 9 encodeurs, pixels profondeur/stencil identiques. [Preuves GPU](evidence/s2arm-gpu-0481/README.md).
- 0535 corrige la preuve de couverture plein écran ; nouvelle empreinte du traducteur, retraduction unique. 0536 évite les copies de profondeur disjointes (0 contre 1 avec le témoin) ; 0540 comptabilise correctement les images FI écartées. [Détail des patches](../build-utils/s2arm/engine/README.md#05340540--relecture-de-04700533-et-corrections).
- Points ouverts : staging perdu au repli 0481 ; indices de stockage après clear vide 0483 ; uploads de plusieurs niveaux, MSAA/resolve, ombres multi-passes. Les profils 843/844 montrent environ 120 passes, 150 dispatchs et 2 000 dessins par image, ~1 cœur en attente active des travailleurs et ~0,24 cœur de soumission. [Profils](evidence/s2arm-profiles-843-844.md).
- Conserver les 14 dépendances du premier rejeu. Vidage des tables et variations de coupure 0/4/16/64 écartés. Le runner Metal 3 ne valide pas les gains sur Metal 4 A18 Pro ; le temps mural bruité ne suffit pas.

## CPU, runtime et IPC — lot terminé, mesure appareil ouverte

- 0472–0476 : comptage de pages, répertoire distant, handles et quotas. 64 Mio neufs 23,79 → 5,71 µs ; 512 handles actifs 161,91 → 10,04 ns ; comptage seul 4,67 µs → 2,21 ns sur hôte. [0472–0473](evidence/s2arm-runtime-0472-0473.md), [0474–0475](evidence/s2arm-runtime-0474-0475.md), [0476](evidence/s2arm-runtime-0476.md).
- 0479 : parcours circulaire IPC sans modulo, 65 000 opérations identiques, 1 882 → 653 ns presque plein, 23,02 → 20,57 ns à vide ; 128 000 allocations concurrentes vérifiées. [Preuves](evidence/s2arm-runtime-0479.md).
- 0480/0484 : quota de transfert concurrent corrigé, pic mémoire actualisé ; 300 courses, 3 400 créations et 26 432 plages par mode vérifiées. [Audit](evidence/s2arm-cpu-counteraudit-0480.md).
- 0490–0494 : quota CreateThread à l'insertion, échecs d'allocation/condition, instantanés mémoire sous verrou, replis 0476/0479. [Contre-expertise](evidence/s2arm-cpu-counterreview-0490/README.md) et [CI](https://github.com/TarbleFR/RewindBox/actions/runs/46021383946) : mémoire 213/213, pages distantes 111/111, fixture threads réussie.
- RomFS : double curseur écarté ; accès aléatoires et quatre flux ralentis. Un futur chantier CPU pourrait mesurer les appels fichiers et les copies séparément, ainsi que les cas courts. Ne pas reprendre les pistes rejetées sans preuve nouvelle. Aucun gain iPhone mesuré.

## RAM, thermique, parallélisme et ombres — état et limites

- **RAM** : 0495–0500, staging distant de 64 Mio retiré dans le banc, 3,28 Mo de tas RomFS économisés et 512 ouvertures échouées sans descripteur restant ; 0501 préserve 31,03 Mio/s aléatoires et économise 1,56 Mio de tas vivant. 0530 rend le recensement lourd optionnel, 0534 libère l'index intersession. Empreinte, marge et cycles fermeture/relance sur iPhone non mesurés. [Preuves](evidence/s2arm-ram-0495-0500.md), [protocole ciblé](../tools/s2arm_a18pro/NEXT_RAM.md).
- **Thermique** : gouverneur/sonde facultatifs (0502–0505, 0513–0517, 0524–0529), 12 → 3 réveils d'admission sur banc ; 0537 réveil energy_one, 0538 cadence adaptative et horodatages invalides, 0539 réveil d'archives ciblé. Régime lent, FPS natifs, p95/p99 et énergie sur A18 Pro non mesurés. [Preuves](evidence/s2arm-thermal-0524-0527.md), [protocole ciblé](../tools/s2arm_a18pro/NEXT_THERMAL.md).
- **Parallélisme** : 0506–0512 préparation/encodage, 0515 arrêt GPU Metal 4, 0532–0533 et 0540 garde et compteur FI. Bancs GPU virtuel Metal 3 (2 × 2 880 images et rejeu 189 images) validés ; options de performance par défaut désactivées. Réouverture immédiate de capture 0512 à examiner si demandée. [Preuves](evidence/s2arm-parallelism/README.md), [protocole ciblé](../tools/s2arm_a18pro/NEXT_PARALLELISM.md).
- **Ombres** : 0518–0523, 17 → 1 copies après 16 clears disjoints sur banc Apple ; 0536 profondeur disjointe, 0 contre 1 copie, pixels exacts. Coût réel des passes et copies, MSAA et énergie sur iPhone non mesurés. [Preuves](evidence/s2arm-shadows/README.md), [protocole ciblé](../tools/s2arm_a18pro/NEXT_SHADOWS.md).

Les quatre fiches NEXT restantes sont uniquement des références spécialisées de banc et d'interrupteurs ; le statut courant est ici. Les anciens fichiers restent consultables dans l'historique Git au [commit de référence](https://github.com/TarbleFR/RewindBox/tree/5c21ce14edb603d86edfe74cc973614554f5d5fa/tools/s2arm_a18pro). Leurs consignes historiques ne sont pas actives. Les preuves datées et le registre des patches sont conservés sans réécriture.
