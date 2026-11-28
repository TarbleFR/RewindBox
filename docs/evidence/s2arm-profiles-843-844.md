# Profils CPU et signatures d’image fournis (IPA 843–844, 21–26 novembre)

Archive `profiles.zip` fournie par l’utilisateur le 28 novembre : 84 captures `frames.txt` (signatures d’image, patch 0059) et 74 `cpuprof.txt` (4 s à 100 échantillons/s, patch 0054/0074). Les fichiers bruts ne sont pas versionnés ; seuls des agrégats sont repris ici. Les captures sont antérieures aux patchs `0418` et suivants : elles ne mesurent ni `0424` (sommeil sur événement des travailleurs) ni la série relue `0470`–`0533`.

Symbolisation : [`cpuprof_symbolize.py`](../../tools/s2arm_a18pro/profiles/cpuprof_symbolize.py) avec la carte `S2ArmEngine.map.gz` de la build épinglée (IPA 843 : run `45627949530`, IPA 844 : run `45672467487`).

## Charge réelle par image (Mario Kart World et autres titres NVN2)

| Mesure (médiane par capture de jeu) | Plage |
| --- | --- |
| Dessins | 900 – 3 100 |
| Passes | 100 – 132 |
| Dispatchs | 90 – 190 |
| Dessins task/mesh | 40 – 81 |
| Intervalle entre images (p50) | 21 – 54 ms ; 30 – 88 % des images au-delà de 34 ms |

Le rejeu synthétique actuel (7 passes, 372 dessins, 1 dispatch) est loin de cette forme : la prochaine charge synthétique doit approcher 120 passes et 150 dispatchs par image.

## CPU par thread (8 captures en course, IPA 843)

| Thread | Cœurs moyens | Commentaire |
| --- | ---: | --- |
| Travailleurs du jeu (`nx-*`) | 1,72 | dont 0,95 cœur dans `yield_bo` → `sched_yield` (attente active des travailleurs) |
| Fil de soumission (`nx-83`) | 0,24 | `draw` 72 %, `encode_args` 29 %, `objc_msgSend` 13 % en propre, traduction de shader en ligne 6,5 % |
| Fils sans nom (préparation) | 0,6 – 0,9 | traduction S2A.Dsh (interpréteur d’expressions régulières en tête), préchauffage |
| `S2A.AudioPace` | 0,15 – 0,29 | réveils très fréquents dans `GuardWait` |
| `S2A.HID`, `HLE.PreemptionThread` | 0,1 – 0,2 chacun | |

Lecture : à 30–45 images/s, le fil de soumission n’occupe qu’un quart de cœur ; la cadence est limitée ailleurs (GPU, ou chaleur liée aux ~1 cœur d’attente active et ~1 cœur de préparation). L’attente active a été visée après ces captures par `0424` ; son effet reste à mesurer sur un nouveau profil. Rien ici n’est une mesure de la série `0470`–`0540`.
