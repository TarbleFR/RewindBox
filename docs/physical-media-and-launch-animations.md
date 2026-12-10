# Supports physiques d’origine et animations de lancement par console

Référence technique de la refonte inspirée de [Cartouche](https://github.com/Hakimba/cartouche) dans RewindBox iOS (`TarbleFR/RewindBox`, branche `Claude`).

## 1. Objectif et principes d’architecture

1. **Affichage sur le support physique d’origine dans la bibliothèque** : chaque jeu est représenté sur son support réel (cartouche, carte de jeu, CD-ROM noir PS1, CD-ROM bleu PS2, DVD-ROM, mini-DVD GameCube 80 mm, GD-ROM Dreamcast double anneau, disque Blu-ray PS3, UMD PSP, HuCard, disquette / Quick Disk, cassette, carte arcade JAMMA ou édition numérique), accessible via le style de carte **Support** (`gameCarouselCardStyle = 'support'`) dans le carrousel, la grille, la liste et la fiche détails, ainsi qu’en repli fidèle lorsqu’un jeu n’a pas de jaquette `box2d`.
2. **Identification par métadonnées et non par simple extension** (`lib/services/physical_media/physical_media_database.dart`) :
   - Ordre de priorité strict : **1. Empreinte / Hash** (`GameModel.raHash`) → **2. Numéro de série / Code produit / Title ID** (`GameModel.titleId`, `GameBoxRomId`, motifs Redump / No-Intro) → **3. Titre normalisé et région** (`GameBoxRegions`, manifeste `boxmeta`) → **4. Défaut matériel de la plateforme**.
   - Cas où l’extension seule est insuffisante :
     - **PS2** : `.iso` / `.chd` peut être un **CD-ROM à face bleue** (ex. *Tekken Tag Tournament* `SLES-50001`, *Ridge Racer V* `SLES-50000`, *ICO* `SCUS-97113`, *Crazy Taxi*, *Half-Life*, *Rez*…) ou un **DVD-ROM argenté**.
     - **PS3** : `.iso` / dossier / `.pkg` distingué par préfixe de série (`BL*`/`BC*` = **Blu-ray**, `NP*` = **édition numérique PSN**).
     - **PSP** : `.iso` / `.cso` / `.chd` distingué par série (`UL*`/`UC*` = **UMD 60 mm**, `NP*` ou `pspminis` = **édition numérique PSN**).
     - **Nintendo 3DS** : `.3ds` / `.cci` / `.cia` distingué par code produit (`CTR-P-*` / `KTR-P-*` = **carte blanche à ergot**, `CTR-N-*` / `CTR-W-*` = **eShop numérique**).
     - **Nintendo Switch / Switch 2** : `.nsp` / `.xci` peut être un dump de **carte de jeu physique** (carte anthracite Switch / carte rouge carmin Switch 2) ou une **édition numérique eShop**.
     - **Wii / Wii U / DS / Xbox 360 / Dreamcast** : distinction disque/carte physique vs WiiWare, eShop, DSiWare, XBLA et MIL-CD.
3. **Préservation des visuels personnalisés et repli générique fidèle** (`lib/services/physical_media/physical_media_resolver.dart`) :
   - Toute image importée ou choisie manuellement par l’utilisateur (`support2d`, `GameBoxFaceRecord.manual == true`) reste strictement prioritaire et n’est jamais écrasée automatiquement.
   - Si aucun visuel autorisé ne correspond localement, RewindBox dessine un **support générique fidèle à la console** (silhouette, couleur, anneaux/ergots, bandeau console, titre, série/région).
4. **Animation de lancement propre à chaque console** (`lib/widgets/physical_media/console_launch_stage.dart`, câblée dans `lib/widgets/game_launch_dialog.dart`) :
   - Configuration déclarative réutilisable par console (`ConsoleLaunchProfile` : support, `insertionPoint`, `movingParts`, `launchSteps`, `reducedMotionSteps`, `digitalSteps`) inspirée de `docs/adding-a-console.md` et `docs/adding-a-launch-animation.md` de Cartouche, avec respect de l’invariant de dégagement (ouverture du capot/volet/tiroir avant l’entrée du média).
   - Le moteur natif existant (`GameService.launchGame`) démarre **pendant** la transition ; la bascule vers le rendu du jeu se fait **sans délai artificiel** dès que le moteur est prêt (`GameLaunchPhase.playing`).
   - En cas d’échec de démarrage, l’erreur est affichée clairement avec retour propre à la bibliothèque (bouton dédié + raccourcis manette/clavier + `onLaunchFailed` sur les 4 points d’entrée).
   - Quand « **Réduire les animations** » est activé (`libraryReduceMotion`), la séquence mécanique longue est remplacée par une transition courte (~260 ms).
   - Les éditions exclusivement numériques disposent d’une **transition numérique dédiée** (`digitalActivation`).

---

## 2. Audit des sources, crédits et licences (vérifiés source par source)

| Source / Composant | Rôle dans RewindBox | Licence / Statut | Conditions de réutilisation appliquées |
|---|---|---|---|
| **RewindBox Procedural Media** (`physical_media_widget.dart`, `physical_media_catalog.dart`) | Modèles 2.5D/procéduraux des supports et consoles (incl. **cartouche N64 originale RewindBox**) | **GPL-3.0-or-later** | **100 % originaux.** Remplace explicitement les modèles `app/carousel/media/n64_cart/` (Devin Sidell) signalés non-GPL et non réutilisables dans le README de Cartouche. |
| **Cartouche** (Hakimba) | Inspiration de présentation sur support physique et machine à états des animations de lancement | **GPL-3.0-or-later** (code) ; modèles Sketchfab CC-BY-4.0 **non repris** ; `n64_cart` **exclu** | Aucun maillage tiers ni fichier `.glb` de Cartouche n’est copié dans RewindBox. Attribution ajoutée dans *Licences open source et crédits*. |
| **No-Intro & Redump** (`libretro-database`) | Règles factuelles d’identification (formats de numéros de série, régions, éditions CD vs DVD) | **CC BY-SA 4.0** (`libretro-database`) | Utilisé pour l’identification par hash/série/région ; attribution conservée dans la provenance et les crédits. |
| **ScreenScraper** (`screenscraper.fr`) | Scans `support-2D` téléchargés à la demande sur l’appareil | Données **CC BY-NC-SA 4.0** ; visuels propriété des ayants droit | Téléchargement local uniquement via le compte du joueur ; aucune image ni base CC BY-NC-SA redistribuée dans le dépôt. |
| **LaunchBox Games Database** (`gamesdb.launchbox-app.com`) | Référence de correspondance plateforme et médias (`Disc`, `Cart - Front`) | Base publique ; visuels propriété des ayants droit | Consultation à la demande sur l’appareil uniquement ; aucune image redistribuée dans le dépôt. |
| **PlayStation DataCenter** (`psxdatacenter.com`) | Recherche à la demande de scans de disques PS1/PS2 par numéro de série vérifié | Visuels propriété des ayants droit | Résolution ciblée par série sur l’appareil uniquement ; aucune redistribution ni aspiration en masse. |
| **GameTDB** (`gametdb.com`) | Scans `disc` / `label` par code produit Nintendo / PS3 (déjà intégré dans `GameBoxSources`) | Base communautaire ; visuels propriété des ayants droit | Téléchargement sur l’appareil à la demande uniquement ; provenance enregistrée dans `boxmeta/*.json`. |
| **Image utilisateur personnalisée** | Fichier local importé par le joueur (`support2d`, `manual: true`) | Fichier local de l’utilisateur | Priorité maximale ; préservé en permanence et jamais écrasé automatiquement. |

---

## 3. Plateformes couvertes : comparaison Cartouche (19) vs RewindBox (119 plateformes non virtuelles)

### A. Les 19 consoles présentes dans Cartouche (toutes couvertes et animées)

| ID(s) RewindBox | Console | Support(s) physique(s) | Geste réel de chargement | Modèle dans RewindBox |
|---|---|---|---|---|
| `nes`, `nes-hacks` | Nintendo Entertainment System | Cartouche NES | Trappe frontale → glissement horizontal → abaissement ZIF → fermeture | Procédural original RewindBox |
| `snes`, `sfc`, `snes-hacks`, `sfc-hacks` | Super Nintendo / Super Famicom | Cartouche SNES (NTSC-U carrée / PAL-JP bombée) | Insertion verticale dans la fente supérieure à volets | Procédural original RewindBox |
| `n64` | Nintendo 64 | Cartouche Game Pak N64 (+ éditions Or/Jaune/Rouge/Bleue/Noire) | Ouverture des 2 volets anti-poussière → insertion verticale | **Procédural original RewindBox (remplace `n64_cart` non réutilisable)** |
| `gc` | Nintendo GameCube | Mini-DVD 80 mm | Ouverture du capot supérieur → pose sur moyeu → fermeture | Procédural original RewindBox |
| `wii` | Nintendo Wii | Disque optique Wii / WiiWare numérique | Aspiration mange-disque frontal lumineux bleu (ou transition numérique) | Procédural original RewindBox |
| `switch` | Nintendo Switch | Carte de jeu Switch anthracite / eShop numérique | Relevage du cache supérieur → clic carte → fermeture (ou numérique) | Procédural original RewindBox |
| `gb`, `gb-hacks` | Game Boy | Cartouche coin biseauté | Glissement vertical dans la fente arrière | Procédural original RewindBox |
| `gbc`, `gbc-hacks` | Game Boy Color | Cartouche GBC (teintes officielles supportées) | Glissement vertical dans la fente arrière | Procédural original RewindBox |
| `gba`, `gba-hacks` | Game Boy Advance | Cartouche compacte GBA | Glissement dans la fente arrière supérieure | Procédural original RewindBox |
| `ds` | Nintendo DS | Carte de jeu DS / DSiWare numérique | Clic ressort dans le Slot-1 (ou numérique) | Procédural original RewindBox |
| `ps1` | PlayStation | CD-ROM noir PlayStation | Capot circulaire supérieur → pose CD → fermeture | Procédural original RewindBox |
| `ps2` | PlayStation 2 | **DVD-ROM argenté** et **CD-ROM bleu** (distingués par série/hash/titre) | Sortie du tiroir motorisé → pose disque → rétraction | Procédural original RewindBox |
| `psp` | PlayStation Portable | **UMD 60 mm** (coque translucide) / PSN numérique | Ouverture du capot arrière UMD → insertion → verrouillage (ou numérique) | Procédural original RewindBox |
| `vita` | PlayStation Vita *(« coming soon » dans Cartouche)* | Carte PS Vita / PSN numérique | Clapet supérieur → clic carte (ou numérique) | Procédural original RewindBox |
| `sms` | Sega Master System | Cartouche Master System | Insertion verticale fente supérieure | Procédural original RewindBox |
| `md`, `genesis`, `md-hacks`, `genesis-hacks` | Sega Mega Drive / Genesis | Cartouche bombée Mega Drive | Ouverture volets supérieurs → insertion verticale | Procédural original RewindBox |
| `dc` | Sega Dreamcast | **GD-ROM double anneau** / CD MIL-CD | Capot supérieur blanc → pose sur moyeu → fermeture | Procédural original RewindBox |
| `xbox` | Microsoft Xbox | DVD-ROM Xbox | Tiroir motorisé frontal → pose DVD → fermeture | Procédural original RewindBox |
| `xbox360` | Microsoft Xbox 360 | DVD-ROM Xbox 360 / XBLA numérique | Tiroir motorisé frontal → pose DVD → fermeture (ou numérique) | Procédural original RewindBox |

### B. Consoles RewindBox absentes de Cartouche (documentées, modélisées et animées)

| Famille | ID(s) RewindBox | Console(s) | Support physique d’origine | Geste réel de chargement |
|---|---|---|---|---|
| **Nintendo** | `switch2` | Nintendo Switch 2 (S2Arm) | **Carte de jeu Switch 2 rouge carmin** / eShop | Cache supérieur → clic carte rouge → fermeture (ou numérique) |
| **Nintendo** | `3ds` | Nintendo 3DS (Azahar) | **Carte 3DS blanche à ergot latéral** (`CTR-P-*`) / eShop (`CTR-N-*`) | Fente ressort arrière → clic carte (ou numérique) |
| **Nintendo** | `wiiu` | Nintendo Wii U | Disque optique haute densité à bords arrondis / eShop | Lecteur mange-disque frontal (ou numérique) |
| **Nintendo** | `fc` | Nintendo Famicom | Cartouche Famicom compacte | Insertion verticale au-dessus du levier d’éjection |
| **Nintendo** | `fds` | Famicom Disk System | **Quick Disk jaune double face** | Insertion frontale dans la fente du lecteur FDS |
| **Nintendo** | `vb` | Virtual Boy | Cartouche Virtual Boy noire | Insertion dans la fente inférieure de la visière |
| **Nintendo** | `mini` | Pokémon Mini | Mini-cartouche Pokémon Mini | Glissement dans la fente arrière |
| **Nintendo** | `gw`, `satellaview` | Game & Watch, Satellaview BS-X | Intégré LCD / Diffusion BS-X numérique | Transition numérique dédiée (`digitalActivation`) |
| **Sony** | `ps3` | PlayStation 3 (RPCS3) | **Disque Blu-ray BD-ROM** (`BL*`/`BC*`) / **PSN numérique** (`NP*`) | Lecteur mange-disque frontal (ou transition numérique PSN) |
| **Sony** | `pspminis` | PSP Minis | Édition numérique PlayStation Store | Transition numérique dédiée (`digitalActivation`) |
| **Sega** | `sat` | Sega Saturn | CD-ROM Sega Saturn | Capot circulaire supérieur → pose CD → fermeture |
| **Sega** | `gg`, `gg-hacks` | Sega Game Gear | Cartouche bombée Game Gear | Glissement vertical dans la fente arrière |
| **Sega** | `mcd`, `scd` | Mega-CD / Sega CD | CD-ROM Mega-CD | Capot CD supérieur → pose CD → fermeture |
| **Sega** | `32x` | Sega 32X | Cartouche 32X | Insertion verticale dans le module supérieur |
| **Sega** | `sg1k`, `mark3` | SG-1000 / Sega Mark III | Cartouche SG-1000 / Mark III | Insertion verticale fente supérieure |
| **Sega** | `pico` | Sega Pico | Cartouche-livre Storyware | Insertion verticale fente supérieure |
| **Sega / Arcade** | `naomigd`, `triforce` | Sega Naomi GD-ROM, Triforce | GD-ROM arcade | Capot lecteur GD-ROM supérieur → pose → fermeture |
| **NEC / Hudson** | `pce`, `tg16` | PC Engine / TurboGrafx-16 | **HuCard / TurboChip** (carte fine à contacts) | Glissement horizontal frontal (`frontHuCardSlide`) |
| **NEC / Hudson** | `pccd`, `tgcd` | PC Engine CD / TurboGrafx-CD | CD-ROM² | Capot CD supérieur → pose → fermeture |
| **NEC** | `pcfx` | NEC PC-FX | CD-ROM PC-FX | Lecteur CD frontal → pose → fermeture |
| **SNK** | `neogeo` | Neo Geo AES / MVS | Méga-cartouche Neo Geo | Double volet supérieur → insertion verticale |
| **SNK** | `ngcd` | Neo Geo CD | CD-ROM Neo Geo CD | Capot supérieur → pose CD → fermeture |
| **SNK** | `ngp`, `ngpc` | Neo Geo Pocket / Color | Cartouche Neo Geo Pocket | Glissement fente arrière portable |
| **Bandai** | `ws`, `wsc` | WonderSwan / Color | Cartouche WonderSwan | Glissement fente arrière portable |
| **Atari** | `2600`, `5200`, `7800`, `jag` | Atari 2600 / 5200 / 7800 / Jaguar | Cartouche Atari / Jaguar | Insertion verticale fente supérieure |
| **Atari** | `lynx` | Atari Lynx | Fine carte-cartouche Lynx | Glissement fente arrière portable |
| **Atari** | `jagcd` | Atari Jaguar CD | CD-ROM Jaguar CD | Capot supérieur → pose CD → fermeture |
| **Autres salon / portables** | `3do`, `cdi` | Panasonic 3DO, Philips CD-i | CD-ROM / CD-i | Tiroir motorisé frontal → pose → fermeture |
| **Autres salon / portables** | `cv`, `intv`, `chf`, `mo2`, `vect`, `a2001`, `vc4k` | ColecoVision, Intellivision, Channel F, Odyssey 2, Vectrex, Arcadia 2001, VC 4000 | Cartouche ROM dédiée | Insertion verticale fente supérieure |
| **Autres portables** | `duck`, `wsv` | Mega Duck, Watara Supervision | Cartouche portable | Glissement fente arrière portable |
| **Arcade** | `arc`, `mame`, `fbneo`, `cps1`, `cps2`, `cps3`, `naomi`, `naomi2`, `aw` | Arcade / MAME / FBNeo / CPS 1-3 / Naomi / Atomiswave | Carte mère / cartouche ROM JAMMA | Enfichage connecteur arcade (`arcadeBoardBoot`) |
| **Micro-ordinateurs** | `amiga`, `ast`, `a2`, `c64`, `cpc`, `bbcmicro`, `dos`, `msx`, `pc88`, `pc98`, `pet`, `plus4`, `sharpx68000`, `vic20` | Amiga, Atari ST, Apple II, C64, CPC, DOS, MSX, PC-88/98, X68000… | Disquette 3,5" / 5,25" | Fente lecteur disquette (`floppyDriveSlot`) |
| **Micro-ordinateurs** | `zxspectrum`, `zx81`, `x1` | ZX Spectrum, ZX81, Sharp X1 | Cassette magnétique | Trappe lecteur cassette (`cassetteDeck`) |
| **Numérique uniquement** | `pico8`, `tic80`, `wasm4`, `ard`, `uze`, `scummvm`, `rpgmaker`, `palm`, `steam`, `gog`, `epic`, `amazon`, `windows`, `android` | Plateformes dématérialisées / Fantasy consoles | Distribution numérique | Transition numérique dédiée (`digitalActivation`) |

*(Les 3 playlists virtuelles `all`, `favorites`, `music` résolvent dynamiquement le support de chaque jeu à partir de son `systemId` / `systemFolderName` d’origine.)*

---

## 4. Vérifications restantes à faire sur iPhone (validation physique après prochaine IPA autorisée)

Les tests unitaires/widget Flutter et l’analyse statique valident la logique, le rendu hors appareil et les contrats de routes, mais **ne remplacent pas une validation physique sur iPhone**. À contrôler dès qu’une prochaine IPA incluant ce commit sera compilée et installée :

1. **Cadence et fluidité réelle (ProMotion 120 Hz / 60 Hz)** :
   - Défilement de la bibliothèque en mode **Support** (carrousel, grille et liste) sur des playlists chargées (cartouches, disques, UMD, Switch 2) sans saccade ni `waiting`/`build` élevé dans Live Debug.
   - Fluidité de `ConsoleLaunchStage` pendant l’initialisation simultanée des moteurs natifs lourds (Dolphin, ARMSX2, RPCS3, MeloNX/RSwitch, S2Arm, Libretro) et bascule immédiate dès le premier rendu natif, sans flash ni délai résiduel.
2. **Vérification manuelle de bout en bout sur appareil** :
   - Cartouche (N64 / SNES / GBA), disque (GameCube mini-DVD, PS2 CD bleu vs DVD argenté, Dreamcast GD-ROM), UMD (PSP), consoles absentes de Cartouche (Switch 2, PS3 Blu-ray et PSN numérique, 3DS, PC Engine HuCard), jeu sans visuel (repli générique), et jeu avec image personnalisée utilisateur dans `support2d`.
   - Échec réel de démarrage (ex. BIOS/firmware manquant ou ROM absente) : message lisible, bouton « Retour à la bibliothèque » fonctionnel au tactile et à la manette, récupération complète du focus manette et de l’audio menu.
   - Option iOS **Réglages → Accessibilité → Animation → Réduire les animations** : vérifier que `libraryReduceMotion` active bien la transition courte sur appareil réel.
3. **Non-régression réglages, sauvegardes et reprise de partie sur iPhone** :
   - Persistance du style de carte (`Fanart` / `Boîte` / `Support`) après redémarrage de l’app.
   - Sauvegardes internes, save states, reprise de partie, temps de jeu et retour propre au menu depuis chaque moteur embarqué (Libretro, Dolphin, ARMSX2, RPCS3, RSwitch, XeniOS, S2Arm).
