# Navigation dans les playlists : saccades et jeu sauté

## Signalement (14 novembre 2026)

Vidéo du mainteneur (17 s), playlist Nintendo DS en vue liste, manette :
la navigation saccade et saute parfois un jeu.

Mesures faites sur la vidéo, image par image :

- Au premier passage sur un jeu, l'écran se fige pendant 120 à 370 ms,
  environ 50 ms après le pas. Aucune image ne change pendant ce temps.
  Au retour sur des jeux déjà vus (5 à 7 s), chaque pas défile sans à-coup.
- En maintenant la croix, deux gels complets surviennent : 550 ms à 12,8 s,
  puis 890 ms à 13,9 s.
- Après le second gel, la liste avance de deux jeux d'un coup, sans
  animation. Le joueur remonte ensuite d'un jeu.
- La lettre « K » du saut alphabétique s'affiche aussitôt après ce gel. Le
  saut alphabétique démarrait après 1,2 s de maintien, même si l'écran
  figé n'avait presque pas avancé.

## Causes retenues

1. **Saut d'un jeu.** La répétition de la croix (`GamepadNavigation`) avançait
   même quand l'écran n'avait pas affiché le pas précédent. Elle se
   déclenchait aussi quand la boucle d'événements avait été bloquée, avant
   le relâchement resté en file derrière elle. Le saut alphabétique se
   fondait sur la seule durée du maintien.
2. **Saccades.** À chaque pas, l'écran lançait aussitôt tout le travail du
   jeu sélectionné, en pleine animation de la liste :
   - le fond d'écran (image de 1920 px décodée, fondu et zoom de 512 ms sous
     le panneau flouté), y compris pour chaque jeu traversé en défilement
     rapide ;
   - la recherche RetroAchievements (empreinte, base, réseau) ;
   - la description localisée ;
   - l'écran TV.

   Pour chaque nouvelle ligne de la liste, la taille des jaquettes recto et
   tranche se lisait aussi en synchrone : jusqu'à 1 Mo par fichier, sur le
   fil de l'interface.

La part exacte de chaque cause dans les gels n'a pas été mesurée sur
l'iPhone.

## Changements

- **Répétition** (`lib/utils/gamepad_nav.dart`) :
  - une répétition attend l'image qui montre le pas précédent : jamais plus
    d'un pas d'avance sur l'écran ;
  - une répétition exécutée avec plus de 100 ms de retard attend encore
    120 ms, le temps qu'un relâchement en file arrive ;
  - le saut alphabétique demande, en plus des 1,2 s, au moins 10 pas faits
    (3 avec la cadence des menus).

  Sans gel, la cadence est inchangée.
- **Playlist** (`lib/screens/game_screen/my_games_list*`) : tant que la
  sélection bouge, seuls la surbrillance, le défilement et la capture du
  panneau de détails changent. Le fond de l'écran reste celui du jeu
  quitté. Une fois la sélection posée depuis 300 ms (600 ms pendant un
  saut alphabétique), le reste arrive en une fois : fond, description,
  RetroAchievements, écran TV, aperçu vidéo. Les jeux traversés ne sont
  plus chargés. Une description arrivée après un changement de jeu est
  désormais ignorée (la vérification comparait le jeu à lui-même).
- **Taille des jaquettes** (`GameBoxImageSize.of`) : lit d'abord 64 Ko,
  puis 1 Mo seulement si la taille n'y figure pas (JPEG avec un gros bloc
  EXIF ou ICC).
- **Journal** (`UiRefreshRateService`, `app.log`) : hors jeu, chaque image
  de 250 ms ou plus ajoute une ligne `UI long frame` avec sa durée totale
  et la répartition entre attente du fil de l'interface, construction et
  rendu GPU. Au plus une ligne par seconde, avec le nombre d'images longues
  non écrites. C'est ce qui permettra de situer sur l'appareil les gels qui
  resteraient.

## Vérification

- `test/gamepad_repeat_stall_test.dart` :
  - au plus un pas par image affichée, rien après le relâchement ;
  - la cadence est normale quand les images arrivent ;
  - un appui suivi d'un blocage de 500 ms, avec le relâchement en file, ne
    fait avancer que d'un jeu (2 avec l'ancien code) ;
  - un maintien long derrière un écran lent ne déclenche pas de saut
    alphabétique (2 avec l'ancien code).
- `test/playlist_settle_test.dart` : écran de playlist DS complet en vue
  liste. Pendant deux pas rapides, seul le fond du jeu quitté est présent.
  Une fois la sélection posée, c'est celui du jeu sélectionné, et le jeu
  traversé n'a jamais été chargé. Le test échoue avec l'ancien code.
- `test/game_box_image_size_header_test.dart` : taille lue au-delà de
  64 Ko, gros fichier à petit en-tête, PNG, JPEG sans en-tête de trame.
- `test/ui_long_frame_log_test.dart` : ligne écrite avec sa répartition,
  limitée à une par seconde.

Aucune mesure sur iPhone : l'effet sur les gels reste à observer sur
l'appareil, avec les lignes `UI long frame` du journal.

## Navigation tactile, carrousel et vidéo de fond (6 décembre 2026)

### Signalement

Vidéo du mainteneur (8,2 s, playlist DS de 331 jeux en vue liste) et
`app.log` de la session : aucune manette (`Gamepads found: 0`), sélection au
doigt. Le mainteneur demande aussi la vidéo de gameplay du jeu en fond du
carrousel, à la place du fond noir.

Mesures faites sur la vidéo, image par image (enregistrement à 60 i/s) :

- À chaque toucher, la liste commence à défiler, puis l'écran se fige 4 à
  7 images (70 à 120 ms). Il réapparaît d'un bloc dans son état final :
  fond, capture et temps de jeu du nouveau jeu. Le panneau de capture reste
  noir pendant le gel.
- Le journal ne contient aucune ligne `UI long frame` pendant la navigation :
  le seuil de 250 ms était trop haut pour ces gels.
- Le journal montre une recherche RetroAchievements à chaque jeu touché
  (`No game ID found in internal DB for RA hash`) et deux rechargements
  complets de la base (`Database loaded`) pendant la navigation.

### Causes retenues

1. **Toucher.** La correction du 14 novembre ne couvrait que la manette. Un
   toucher (`_selectGame`) chargeait tout dans l'image du toucher, en plein
   défilement :
   - fond 1920 px et son fondu ;
   - description et recherche RetroAchievements, en lectures SQLite
     synchrones sur le fil de l'interface (paquet `sqlite3`, FFI) ;
   - correction de jaquette, aperçu vidéo et écran TV.
2. **Carrousel et grille.** À chaque page, l'écran reconstruisait toute la
   playlist, carrousel compris, plusieurs fois : sélection, état de l'aperçu,
   description. La même charge partait aussitôt, au milieu de l'animation.
3. **Rechargement de la liste.** Toute notification de
   `SqliteDatabaseProvider` relit tous les jeux de la playlist sur le fil de
   l'interface, même pendant un défilement.

L'iPhone n'a pas mesuré la part de chaque cause dans les gels.

### Changements

- **Toucher en liste** : même chemin que la manette (`_updateSelectedGame`).
  La surbrillance et le défilement suivent aussitôt. Le reste arrive une fois
  la sélection posée depuis 300 ms.
- **Carrousel et grille** (`_followBrowsedGame`) : l'écran suit la sélection
  sans se reconstruire (la vue dessine elle-même son déplacement). Le reste
  attend aussi que la sélection soit posée. La description, que seule la
  liste affiche, n'est plus lue dans ces vues. Les états de l'aperçu ne
  reconstruisent plus que la liste (`_videoUi`).
- **Rechargement de la liste** : demandé pendant un déplacement, il attend que
  la sélection soit posée.
- **Vidéo de fond du carrousel** (`CarouselVideoBackdrop`,
  `CarouselVideoBackground`) :
  - une fois la sélection posée, plus 0,9 s, la vidéo du jeu, si elle existe,
    apparaît en fondu sur tout l'écran, sous un voile sombre ;
  - elle réutilise le lecteur de l'aperçu existant : un seul AVPlayer,
    générations, arrêt avant un jeu, coupure du son de la musique du menu ;
  - le son suit le réglage existant (pilule son du carrousel) ;
  - au déplacement, l'image s'efface en 180 ms avant que le lecteur soit
    libéré (260 ms, écourté avant un lancement) ;
  - interface au repos : la vidéo joue un passage, puis le fond revient ;
  - seule cette couche écoute la vidéo : le carrousel n'est jamais
    reconstruit par elle ;
  - réglage « Fond : Vidéo / Uni » dans le menu Mode d'affichage du
    carrousel, en 12 langues, activé par défaut ;
  - désactivée en mode économie d'énergie et avec l'animation réduite.
- **Journal** : seuil `UI long frame` abaissé à 50 ms
  (`UiRefreshRateService.longFrame`).

### Vérification

- `test/playlist_touch_carousel_test.dart` : écran de playlist DS complet.
  - Deux touchers rapides : le fond du jeu quitté reste seul, le jeu traversé
    n'est jamais chargé.
  - Une page du carrousel, puis la sélection posée : le widget du carrousel
    reste identique (aucune reconstruction autour de lui).
  - Avec un lecteur vidéo simulé : la vidéo apparaît derrière le carrousel une
    fois la sélection posée, puis disparaît au déplacement avec la
    libération du lecteur.
  - Réglage coupé : aucun lecteur créé.

  Avec l'ancien code, trois de ces quatre tests échouent.
- `test/playlist_settle_test.dart`, `test/video_preview_lifecycle_test.dart`
  (contrat complété), `test/grid_preview_audio_contract_test.dart`,
  `test/ui_long_frame_log_test.dart` (cas 88 ms ajouté), tests des écrans
  externes et de la politique audio : réussis (Flutter 3.47.2, hôte Linux).
- `test/localization_12_locale_coverage_test.py` réussi (12 langues).

Compilé dans l'IPA privée 892 ([run 47671205888](https://github.com/TarbleFR/RewindBox/actions/runs/47671205888)) ; aucune mesure
sur iPhone. Sur l'appareil, les lignes `UI long frame`
(50 ms) diront si des gels restent en parcourant une playlist.
