# S2Arm · IPA 919 · 12 décembre 2026

Le segment 2 de LiveDebug contient deux exécutions. Fire Emblem se termine par une fermeture de l’application avec le code 0 (journal du jeu, ligne 11 372). Mario Kart World démarre dans une nouvelle exécution. Le passage direct entre les deux jeux reste à valider sur iPhone.

## Changement de jeu

Le service Dart et le pont iOS de la 919 refusent un identifiant différent. La reprise conserve les pages de code, le contexte de lancement et le pack du premier jeu. Accepter le second identifiant sans remplacer ces ressources risquerait de mélanger les deux sessions.

Le lot 0404 réutilise le moteur seulement après confirmation de l’arrêt des services, du GPU et des tâches du premier titre. Le pont prépare le second titre, vérifie ses chemins et son espace d’adressage, puis le moteur reconstruit la session. Si l’ancienne génération est encore active, si le moteur ne possède pas cette fonction ou si les ressources sont incompatibles, la transition est refusée. Une erreur pendant la reconstruction interrompt la génération. Le passage à un autre moteur reste hors périmètre.

À contrôler sur appareil avec deux sauvegardes distinctes. Lancer Fire Emblem, utiliser Quitter dans le menu, ouvrir Mario Kart World, puis revenir à Fire Emblem dans le même processus. Vérifier le premier rendu, les contrôles, le son, l’état de chaque sauvegarde, le profil, le cache et le journal propres à chaque jeu. Vérifier ensuite une reprise du même titre. Relever les erreurs de préparation et l’évolution de la mémoire sur deux cycles. Le réglage `S2A_RB_TITLE_SWITCH=0` permet de revenir à la reprise du même jeu.

## Arrêts et temps d’image

Chaque ligne renvoie au `host.log` du jeu indiqué. Les relevés du HUD sont des maxima sur sa fenêtre. Les rapprochements reposent sur la scène et la durée affichée. Les horloges du moteur et de la capture ne sont pas synchronisées à l’image près.

| Jeu et image | Ligne | Total en ms | Shaders et pipelines en ms | GPU en ms | Observation dans le MP4 |
|---|---:|---:|---:|---:|---|
| Fire Emblem 454 | 1 669 | 2 466,6 | 2 350,2 | 67,4 | 164602 à 30 s, combat, maximum 2 466 ms |
| Fire Emblem 750 | 2 150 | 2 167,3 | 2 041,0 | 40,4 | 164602 à 47 s, combat, maximum 2 168 ms |
| Fire Emblem 1 014 | 2 443 | 1 477,4 | 1 453,3 | 36,5 | 164702 à 2,4 s, combat, maximum 1 477 ms |
| Fire Emblem 14 533 | 9 142 | 3 860,5 | 3 660,2 | 26,2 | Scène exacte non confirmée |
| Mario Kart World 1 575 | 5 545 | 8 127,6 | 7 704,1 | 49,4 | 165925 à 59 s, sortie de chargement sur la grille, maximum 8 128 ms |
| Mario Kart World 7 229 | 22 174 | 14 713,5 | 0 | 21,5 | 170446 à 1 s, course, maximum 14 714 ms |

Dans Fire Emblem, les premiers usages des images 40, 65 et 782 ont attendu une compilation en file pendant 22,2, 565,1 et 139,9 ms respectivement (lignes 841, 936 et 2 172). À l’image 900, le moteur a promu 602 lignes, aucune n’a encore été prise en priorité. La limite mémoire regroupe plusieurs causes dans la 919.

Le lot 0403 préserve le rang des recettes déjà lentes au moment de leur enregistrement. Sur un démarrage contraint à seize clés, il garde les douze premières et privilégie jusqu’à quatre recettes lentes déjà disponibles sur disque. Le nombre maximal de travailleurs et les protections mémoire et thermiques restent en place. Une compilation jamais rencontrée peut encore bloquer. Le plafond théorique du temps récupérable sur le premier usage de l’image 65 est de 565,1 ms si tout ce travail peut être terminé en amont. Le coût de compilation est déplacé et peut concurrencer d’autres tâches. Comparer avec `S2A_RB_SLOW_ORDER=0`, à cache, scène et température équivalents, en surveillant les attentes, le temps de préparation et la cause de suspension.

## Incident Metal à isoler

Mario Kart World a signalé un arrêt de la présentation à dix secondes (ligne 17 917). Le fil invité 83 passe 14 688,9 ms à attendre un signal du fil 81. Le relevé du fil 81 le situe dans `nvn_be_wait` depuis `h_nvnSyncWait` (lignes 19 598 à 19 602). Metal signale ensuite des commandes écartées lors d’une récupération GPU (22 117 à 22 128). Le délai entre la sélection du réveil et le retour est de 0,007 ms (22 133). Les lectures RomFS mesurées coûtent 1,64 ms (22 167). La durée GPU de l’image terminée ne mesure pas le délai de récupération des commandes antérieures.

La cause initiale du défaut GPU reste ouverte. Conserver les attentes de synchronisation. En cas de reproduction, relever la première commande fautive, la file, la valeur de synchronisation et la dernière soumission achevée avant le défaut. Une commande écartée pendant la récupération ne suffit pas à désigner le responsable.

## Couverture et cadence

Les identifiants courts ci-dessus reprennent les six chiffres après le T des clips du 12 décembre. Lecture ciblée des originaux finalisés, dont les séquences suivantes.

- `20261212T164602060212Z-aa9ace11.mp4` de 4 à 15 s puis autour de 26 à 30 et 47 à 51,5 s. Écran de lancement, menu puis combat.
- `20261212T164702250178Z-ccd42e06.mp4` de 0,1 à 5 s et à plusieurs instants entre 12 et 53 s. Combat et dialogue.
- `20261212T165925715727Z-a288bf02.mp4` entre 41 et 59 s. Validation, carte, fondu et grille de départ.
- `20261212T170425756041Z-579f144e.mp4` et `20261212T170446106511Z-53f5428b.mp4`. La dernière image de course du premier et la reprise du second encadrent une interruption d’environ 9,7 s côté capture. Le HUD après la reprise affiche 41 FPS et un maximum de 14 714 ms. La vidéo seule ne couvre pas toute l’attente.
- `20261212T170846331611Z-f248af14.mp4` entre 1 et 42 s par sondages. Course, 24 FPS au HUD à 21 s.

Le détecteur a échantillonné 34 250 images sur 26 clips. Les 188 repères automatiques et 55 signalements de perte ne dénombrent pas des gels confirmés. Aucun gain avant/après n’est établi. Il manque un passage équivalent du moteur modifié sur iPhone.

Sur la dernière fenêtre de 300 présentations, Fire Emblem indique 88,1 % de vitesse, 26,4 présentations par seconde et 26,46 images visibles par seconde, interpolation désactivée. Mario Kart World indique 64,9 % de vitesse, 20,8 présentations par seconde et 20,77 images visibles par seconde. Le relevé adjacent à l’image 14 414 donne 20,8 images natives et zéro image générée par seconde. Ces mesures concernent des scènes différentes. Les deux relevés thermiques sont au niveau 2. Le maximum du profil interne est 1×. Le passage MetalFX de 960 × 540 à 1 920 × 1 080 observé dans Fire Emblem ne prouve pas l’échelle interne effectivement sélectionnée. Aucun changement de résolution, d’effets, de précision, de plafond ou d’interpolation dans le lot.

## Vérification de livraison

[Moteur iOS d1964da3](https://github.com/TarbleFR/RewindBox/actions/runs/49001808802) compilé sur macOS 15 et 26. [Pont iOS f352eb9b](https://github.com/TarbleFR/RewindBox/actions/runs/49002285750) compilé pour arm64 avec contrôles de reprise. L’artefact moteur 16628298761 contient la fonction de changement de titre et les fonctions de reprise. Les empreintes des trois archives concordent. Les composants de préparation et de données système sont réutilisés. Aucun essai physique du correctif n’a été réalisé.
