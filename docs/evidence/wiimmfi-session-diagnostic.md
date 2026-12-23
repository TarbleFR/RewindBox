# Wiimmfi et Mario Kart Wii sur iPhone

## IPA 857 : code 20100, panne DNS de Wiimmfi (30 novembre 2026)

Observé sur iPhone avec l’IPA 857 (journaux Dolphin et application, capture) : Mario Kart Wii PAL (`RMCP01`), JIT et Metal validés, `wiimmfi.patch_applied` puis jeu soumis à 19:02:31 UTC. En entrant dans Nintendo WFC, `wiimmfi.network_path` passe de la route 3 (Wi-Fi) à 7 (Wi-Fi et cellulaire) à 19:03:04 et la session continue : la correction de la 857 fonctionne. Le jeu affiche « Impossible de se connecter à Internet », code **20100**, avec la ligne « Wiimmfi · DNS✗ Auth✗ Profil✗ Recherche✗ ». D’après le Core, toutes les résolutions de noms `*.wiimmfi.de` faites par le jeu ont échoué (authentification, profil, disponibilité ou recherche) ; aucune connexion n’a suivi.

Cause, externe à RewindBox : `wiimmfi.de` est servi par Cloudflare, mais `nas`, `naswii` et `gs.wiimmfi.de` sont délégués à `ns1a.wiimmfi.de` (`95.217.77.151`, `2a01:4f9:4a:1d28::2`). Vérifié depuis Internet à 19:11 UTC : ce serveur ne répond pas en UDP 53 et refuse TCP 53, comme les ports 29900 et 28910 ; Google et Cloudflare (1.1.1.1) rendent SERVFAIL (« No Reachable Authority ») pour `naswii.wiimmfi.de`, `gpcm.gs.wiimmfi.de` et `mariokartwii.available.gs.wiimmfi.de`, tandis que `wiimmfi.de` et `conntest.nintendowifi.net` se résolvent. Le même jour à 09:13 UTC, un utilisateur de Wii physique signale un 20100 malgré un test de connexion réussi ; l’équipe du projet répond que Wiimmfi est en panne ([ReviveMii/riivivetube#19](https://github.com/ReviveMii/riivivetube/issues/19)). Aucune annonce officielle de Wiimmfi trouvée ; durée et cause inconnues.

Conséquence : aucun correctif RewindBox. Le jeu, le patch, l’identité Wii et le réseau de l’iPhone ne sont pas mis en cause par ces traces ; l’authentification n’a simplement jamais été tentée. Réessayer quand les noms ci-dessus se résolvent de nouveau. L’arrêt en arrière-plan qui suit (19:03:42, `wiimmfi_background`) s’arrête sur `cleanup.core_join.begin` sans `cleanup.core_join.complete` ; l’app n’a pas été relancée dans le journal fourni, et ces traces ne permettent pas de distinguer une attente du thread d’émulation d’une suspension par iOS.

## IPA 856 : arrêt en entrant dans Nintendo WFC et parcours simplifié (30 novembre 2026)

Observé sur iPhone avec l’IPA 856 (journaux Dolphin et application fournis) : `wiimmfi.patch_applied` à 11:43:59, jeu soumis à 11:44:00. En validant l’écran Nintendo WFC, 26 s plus tard, le bridge demande l’arrêt (`session.stop_requested`, raison `wiimmfi_network_changed`). Le journal s’arrête ensuite sur `cleanup.core_join.begin` : l’attente du thread d’émulation ne se termine pas. Le journal de l’application montre un nouveau démarrage de RewindBox juste après « Game started » : l’application a été arrêtée puis relancée, et non mise en arrière-plan. Aucun rapport de plantage n’accompagne ces journaux.

Cause : le moniteur `nw_path` de la session en ligne arrêtait Dolphin dès qu’iOS signalait une autre route (bits Wi-Fi/cellulaire) ou une absence de réseau. iOS peut signaler une telle mise à jour quand le jeu commence à se connecter : VPN (LocalDevVPN), assistance Wi-Fi, changement d’interface. L’origine exacte n’est pas dans les journaux. Arrêter Dolphin pendant que le jeu est dans un appel réseau fait attendre le thread d’émulation, appel DNS bloquant par exemple.

Correction du bridge, non livrée : un changement de route est seulement consigné (`wiimmfi.network_path`, bits Wi-Fi, cellulaire, VPN/autre et filaire) ; la session continue et le jeu signale lui-même une perte de connexion. L’arrêt en arrière-plan est inchangé.

Parcours simplifié, demandé par l’utilisateur :

- sans NAND, Wiimmfi reste désactivé ; l’import de la NAND (**Préparer ma Wii**) active les services en ligne et prépare toute la bibliothèque Wii ;
- un jeu importé dans Dolphin est préparé à l’import ; **Jouer** prépare encore un jeu ajouté autrement, puis démarre en ligne sans aucune question ;
- préparation automatique : un Mario Kart Wii d’origine reçoit le patch RewindBox en mémoire à chaque lancement en ligne ; une image déjà patchée pour Wiimmfi est reconnue (`detectedWiimmfi`) et démarre telle quelle. Le choix suit le contenu du fichier à chaque lancement ; le Core revérifie l’original avant de patcher, sans empreinte SHA-256 de toute l’image ;
- les autres jeux démarrent hors ligne et la session en donne la raison ; une copie préparée avec le patcher officiel se déclare toujours dans les réglages Wiimmfi du jeu ;
- Core inchangé : l’ABI 8 de l’IPA 856 suffit ; la prochaine IPA doit embarquer ce bridge et ce Flutter.

Contrôles : analyse Flutter sans problème ; tests Wiimmfi (10) et menu Wii (4) réussis, réécrits pour la préparation automatique (import de NAND, lancement, bibliothèque, panneau). Échecs antérieurs inchangés, reproduits sans ces changements : `dolphin_import_ui_test` (2) et `storage_log_rotation_test` (2). Bridge : compilation et vérification de syntaxe avec le SDK iPhone réussies dans la CI ([run 46415404707](https://github.com/TarbleFR/RewindBox/actions/runs/46415404707), `touch_layout_ios_build`, `unified_native_ios_test`) ; le job échoue seulement sur `dolphin_external_display_test`, déjà en échec avant ces changements. Le blocage de l’attente du thread d’émulation n’est pas reproduit ici : quitter le jeu pendant une résolution DNS lente peut encore attendre sa fin.

## Patcher intégré pour Mario Kart Wii (30 novembre 2026, ABI 8)

Demande : installer le patcher dans RewindBox, sans ordinateur. **Préparer avec RewindBox** enregistre un Mario Kart Wii **d’origine** (PAL `RMCP01`, USA `RMCE01`, Japon `RMCJ01`, Corée `RMCK01`). À chaque lancement en ligne, le Core lit `main.dol` et `rel/StaticR.rel`, patche des copies en mémoire et démarre un disque virtuel construit par le `DirectoryBlob` de Dolphin, comme un démarrage Riivolution. Le fichier du joueur n’est jamais écrit ; hors ligne, le jeu reste l’original. Une image déjà patchée par le patcher officiel est reconnue et suit la déclaration existante.

Contenu du patch, celui de `wstrt patch --wiimmfi` ([Wiimms SZS Tools 2.42a](https://github.com/Wiimm/wiimms-szs-tools/blob/246fdb38d7c2fb3054b8f8528e11dc8f17691750/project/src/lib-staticr.c), GPL-2.0-or-later) :

- URL des serveurs aux offsets de la table de wstrt (54 à 55 par région, `main.dol` et `StaticR.rel`) : `https` → `http`, `nintendowifi.net` → `wiimmfi.de`, connexions `http://naswii.wiimmfi.de/ac`, `https://main.nas.wiimmfi.de/p<région>` et `http://ca.nas.wiimmfi.de/ca` ; adresses WC24 patchées comme wstrt sans `--wc24` ;
- appel au second hôte NAS remplacé par `nop` ; champ de 42 octets du patcheur : `RewindBox Wiimmfi patch r1`, une identification honnête plutôt que celle de wstrt ;
- code de mise à jour Wiimmfi de Wiimm par région (une écriture et deux blocs de 20 et 44 instructions, qui chargent la mise à jour envoyée par le serveur à la connexion). wstrt l’installe par son propre chargeur ; RewindBox place les deux blocs dans la section texte libre T2 à `0x80001000` et les relie par des branchements, l’effet des mêmes insertions Gecko. Le patch générique seul (`wit --wiimmfi`) aboutit à l’erreur 23904 « patcher obsolète » selon le patch Priiloader cité ci-dessous.

Garde-fous : tout ou rien. L’en-tête DOL et le SHA-1 des 10 sections doivent être ceux de l’original listé par wstrt, et chaque URL doit contenir la chaîne d’origine ; sinon rien n’est patché. Au lancement en ligne, un refus arrête le démarrage (code bridge `0x20`, message « Le patch Wiimmfi de RewindBox ne correspond pas à cette image ») au lieu de lancer le jeu non patché. L’empreinte SHA-256 de l’enregistrement reste vérifiée avant chaque lancement en ligne. Le diagnostic ajoute `lastPreparation`, `rewindboxPatch` (`applied`, `refused`, `notRequested`) et le champ Core 13.

Recoupement indépendant : les adresses de la table wstrt (URL de connexion, `https://` conservés, points d’accroche, écriture) et les mots de code propres à chaque région sont identiques à ceux du [patch Priiloader Wiimmfi de Leseratte10](https://github.com/Leseratte10/priiloader-patch-wiimmfi/blob/e51a9d0b6ffd2e20b23e583d4dd17f0ca503dfa8/patch_wiimmfi.S), développeur Wiimmfi, qui applique le même patch en mémoire. Ce dépôt sans licence sert seulement de vérification ; aucun code n’en est copié.

Contrôles exécutés (aucune donnée de jeu) : `test/wiimmfi_offline_test.py` exécute le moteur livré sur un `main.dol` et un `StaticR.rel` synthétiques des quatre régions (disposition livrée, octets de remplissage, chaînes d’origine) : patch complet, branchements et section, refus de toute section, URL ou en-tête modifiés, détection d’une image déjà patchée, y compris avec `--wc24`, recoupement des adresses ; propre sous ASan/UBSan (GCC 13). Moteur compilé contre les en-têtes Dolphin épinglés (`-fsyntax-only`, sans avertissement). Tests Flutter Wiimmfi (10) et menu Wii (4) réussis ; tests du cycle de vie (2) réussis. Producteur Dolphin : [run 46371102353](https://github.com/TarbleFR/RewindBox/actions/runs/46371102353) sur la source `2288c245`, Core ABI 8 SHA-256 `b362061ccefe4039aca04b25353280ccab314b7c7ac434c0b699d5f2040c4a55`, entrée `NeoStationWiimmfiPatch.inc` `b1eec63d…234e0`, artefact `15355221134` ; bancs natifs, compilation SDK iPhoneOS du bridge et exports `patch_probe`/`request_patch` vérifiés.

Limites : aucune image réelle de Mario Kart Wii n’a été patchée ici ; l’acceptation par le serveur de cette identification et de l’emplacement `0x80001000`, la mise à jour envoyée à la connexion et les courses restent à valider sur iPhone. Seuls les Mario Kart Wii d’origine sont pris en charge ; les autres jeux passent par le patcher officiel.

## Code 50130 expliqué : session hors ligne (29 novembre 2026, ABI 7)

**Observation sur iPhone**, reçue après la livraison de l’IPA 855 (Core ABI 6 `07e24de3`, `f43e3f25…ccddcb` ; version installée non précisée). Deux captures du mainteneur : le panneau Wiimmfi **global** affiche « Console Wii préparée » et l’interrupteur activé ; en jeu, Nintendo WFC affiche « Impossible de se connecter à Internet » avec le code 50130. La capture en jeu ne porte aucune ligne « Wiimmfi · … », que le bridge ajoute au-dessus du jeu et du skin dans toute session en ligne depuis l’IPA 850 : la session était hors ligne.

**Cause.** Services activés et console prête, mais image non déclarée : « Jouer » démarrait hors ligne sans rien dire. Hors ligne, la barrière réseau répond `-SO_ENETUNREACH` à toute requête de `/dev/net/ip/top`. Le démarrage réseau de Mario Kart Wii passe par ce périphérique : `SOStartupEx` → `SOiWaitForDHCPEx` → `SOGetInterfaceOpt(0xfffe, 0x1003)` ([décompilation publique `riidefi/mkw` `78572c95`, `lib/rvl/so/soCommon.c`](https://github.com/riidefi/mkw/blob/78572c95c41dbf6cbb7dd251a567e538560ce1d8/lib/rvl/so/soCommon.c)). Le refus fait donc échouer le démarrage, et le jeu affiche son erreur de démarrage réseau. En ligne, le Dolphin épinglé répond 0 à cette requête et renvoie une adresse d’hôte : cette étape ne peut pas échouer. La correspondance exacte entre l’erreur SO et le nombre 50130 n’est pas dans la décompilation ; la page Nintendo des codes 50100–50199 n’est plus accessible (404). Le profil réseau de session ajouté en ABI 5 n’était pas la cause.

| Défaut confirmé | Correction |
| --- | --- |
| « Jouer » sur un jeu Wii non déclaré, services activés et console prête : hors ligne silencieux, puis 50130 dans le jeu. | Le lancement ouvre le panneau du jeu sur l’étape manquante. Déclarer la copie préparée poursuit en ligne ; « Lancer hors ligne » est mémorisé pour ce jeu ; fermer annule le lancement. |
| Panneau global lu comme un état connecté alors qu’aucun jeu n’est déclaré. | La ligne compte les jeux enregistrés ; zéro est signalé comme incomplet, avec la marche à suivre. |
| Aucune explication en jeu quand le réseau est refusé. | Core ABI 7 : chaque requête refusée hors ligne est comptée. Le bridge affiche alors la raison (jeu non enregistré, services désactivés, lancé sans Wiimmfi, copie non déclarée) pendant que le jeu insiste, puis 20 s. |
| Empreinte SHA-256 de l’image lue deux fois de suite (déclaration puis lancement), sans progression la seconde fois. | Une empreinte complète calculée dans la même session de l’application est réutilisée tant que taille et dates du fichier sont inchangées ; sinon elle est recalculée. Rien n’est persisté. |

L’export ajoute `lastLaunch` (`offlineNotDeclared`, `offlineChosen`…), `registeredGames` et `offlineNetworkRefusals` : un 50130 avec des refus comptés désigne une session hors ligne, sans autre donnée. L’aide du code 501xx le dit dans les douze langues. Aucun contrôle d’authentification ni règle du service n’est modifié ; la déclaration reste une confirmation explicite du joueur.

**Contrôles sur hôte.** 10 tests Wiimmfi réussis, renforcés : question posée seulement si services activés, console prête et image non déclarée ; réponse hors ligne mémorisée par jeu ; panneau ouvert par « Jouer » (fermer annule, hors ligne, déclaration puis lancement en ligne) ; export sans champ privé. 78 tests de contrats Dolphin, navigation et menus, 7 parcours de lancement, 15 parcours MeloNX et le contrat des routes embarquées réussis ; analyse Dart ciblée sans problème, `pubspec.lock` inchangé. Natif sur le Dolphin épinglé patché : 27 requêtes ×100 refusées hors ligne, sans activité hôte et toutes comptées ; 20 alternances Wii/GameCube avec remise à zéro du compteur à chaque lancement ; sources réseau patchées valides (`-DIPHONEOS`, syntaxe). Bridge Objective-C++ non compilable sur cet hôte ; application iOS non compilée, aucune IPA demandée.

**Compilation.** Core ABI 7 iPhoneOS arm64 compilé par le producteur Dolphin, [run 46310614914](https://github.com/TarbleFR/RewindBox/actions/runs/46310614914), source `202b0b1d`, entrées identiques à la tête. SHA-256 du Core `4ef7362e3c62925f5c4bb9cd93ac120c2e10eb52875ee0825d8de4af4f2ce437`, `wiimmfi_abi` 7 ; artefact `15329812909`, 11 033 851 octets, archive `6f0587f0…8c8fe1`, conservé jusqu’au 13 décembre 2026. 35 avertissements comme les Core précédents, aucun dans les fichiers réseau patchés ni le bridge. Bancs du producteur réussis sur macOS, dont la barrière avec compteur, le lecteur BootMii sous ASan/UBSan et le canal Wiimmfi du bridge compilé avec le SDK iPhoneOS en `-Werror`.

Contrôles déclenchés par le push : le plugin Dolphin modifié passe le contrôle syntaxique du SDK iPhone ; contrôles de lancement MeloNX et protection IPA réussis. Échecs antérieurs et sans lien, non affaiblis : fixture RPCS3 à l’ancien nom de dépôt, release donneuse 0.0.1 introuvable, contrat d’affichage externe (`96b9278b`), ancien artefact de cores libretro, et deux tests de rotation des journaux Dolphin sur un ancien chemin, reproduits à l’identique sans ce lot. Aucune IPA produite ; la livraison standard est restée inactive.

## ABI 6 — étapes observées dans le jeu (29 novembre 2026)

**Identité livrée vérifiée.** Les IPA privées 850 à 854 embarquent le Core `d65376e07`, ABI 5 ([run 46042143656](https://github.com/TarbleFR/RewindBox/actions/runs/46042143656), archive `15221387049`, Core `34e322f6…c8ebb`). Ses neuf entrées source sont identiques octet pour octet à celles de `Claude` jusqu’à `912da80e`. Le bridge et le parcours Flutter Wiimmfi n’ont pas changé entre-temps. Le code 50130 reste une observation antérieure, non revérifiée.

| Défaut confirmé | Reproduction | Correction, source `1be29a94` |
| --- | --- | --- |
| Déclaration de l’image indexée par son chemin absolu. iOS peut déplacer le conteneur de l’application lors d’une mise à jour, cas déjà traité par `IosLibraryRootRelocation`. Le lancement normal repartait alors hors ligne sans le dire, services en ligne toujours activés. Hors ligne, le réseau Wii est bloqué et Nintendo WFC ne peut pas répondre. | Ancien code : image déclarée, clé déplacée dans un autre conteneur, `prepareLaunch` rend hors ligne au lieu d’en ligne. | Correspondance par le chemin relatif à la bibliothèque Wii privée. Empreinte SHA-256, ID, région et révision restent revérifiées avant le mode en ligne. |
| Lancement normal d’une copie non déclarée d’un jeu déclaré, souvent l’image d’origine : hors ligne silencieux. | Même ID disque, autre fichier : aucun signal. | Mention « Hors ligne : cette copie n’est pas déclarée pour Wiimmfi » pendant la session ; `lastLaunch` dans le diagnostic. |
| Diagnostic : authentification et recherche toujours « non observées », compteurs globaux, site Wiimmfi au même niveau que la connexion. La ligne « Wiimmfi · 100 % » n’indiquait que la vitesse. | Lecture du code ABI 5 livré. | Étapes observées par le Core, diagnostic en trois parties, ligne d’état en jeu. |

**Observation ABI 6.** Le Core classe le seul trafic du jeu. Étapes : réglages réseau Wii lus, noms Wiimmfi résolus, serveur d’authentification (`nas`/`naswii`, HTTP), serveur de profil (`gpcm`, TCP 29900, et recherche `gpsp`, 29901), recherche d’adversaires (QR2 UDP 27900, liste TCP 28910, NAT UDP 27901), autres joueurs (datagrammes vers une adresse qu’aucune résolution n’a produite). États : non observé, en attente de réponse, réponse reçue, échec ; une nouvelle tentative après un échec redevient « en attente ». Une réponse ne prouve ni l’authentification ni le matchmaking. Seuls ces états et des compteurs sortent du Core. Noms d’hôte, adresses et contenus restent en mémoire du processus, sans journal ni export. La résolution d’un domaine Nintendo ou GameSpy d’origine, test de connexion exclu, signale une image probablement non préparée pour Wiimmfi.

Cette topologie est celle du protocole WFC. Elle a été vérifiée dans une implémentation serveur ouverte, [WiiLink24/wfc-server `f0825bf8`](https://github.com/WiiLink24/wfc-server/tree/f0825bf89a28de560de99006802e065e17b9e038) : ports ci-dessus, et le serveur de profil n’accepte qu’un jeton émis par l’authentification et signé par la console. Les pages Wiimmfi refusent toujours l’accès automatisé (HTTP 403) ; le guide réseau Dolphin ne traite que les certificats.

Le diagnostic sépare l’Internet de l’iPhone (chemin réseau, IPv4 requis par la pile Wii), le service Wiimmfi (DNS et site HTTPS, sur demande) et les étapes du dernier lancement en ligne. L’export, schéma 2, ne contient que des états, des compteurs, l’ID disque, la région, la révision, le mode du dernier lancement et le code saisi.

**Contrôles sur hôte.**
- Flutter 3.47.2, `pubspec.lock` inchangé : 10 tests Wiimmfi réussis, dont déplacement de conteneur, copie non déclarée, export sans champ privé et 12 langues ; 66 tests de contrats Dolphin, 12 de navigation/menus, 7 parcours de lancement et 15 parcours MeloNX réussis. Analyse Dart ciblée sans problème.
- Natif, sur le Dolphin épinglé patché : classification réelle et étapes ×100, sans effet hors ligne ; 20 alternances Wii/GameCube avec réinitialisation à chaque tentative et conservation après l’arrêt ; 27 requêtes IP ×100 sans activité hôte hors ligne ; profil réseau de session ; contrôles cheats, HTTPS, mémoire, arrêt Metal, catalogue GameCube/Wii, succès, stockage et politique IPA réussis. `Top.cpp` et `Socket.cpp` patchés compilent (`-DIPHONEOS`, syntaxe seule).
- Non exécutés ici : lecteur BootMii sous ASan, runtime absent sur cet hôte et code inchangé ; compilation iPhoneOS du canal d’import, SDK Apple requis. Les deux tournent dans le producteur Dolphin. Application iOS complète non compilée, aucune IPA demandée.

**Compilation.** Core ABI 6 iPhoneOS arm64 compilé par le producteur Dolphin existant, [run 46286221261](https://github.com/TarbleFR/RewindBox/actions/runs/46286221261), source `07e24de3` aux entrées identiques à `1be29a94`. SHA-256 du Core `f43e3f25bb04aa9e9a4ddec0369bd7c90aa39c0601131a0fbea4d07b71ccddcb`, `wiimmfi_abi` 6 ; artefact `15320745101`, 11 033 258 octets, archive `5e021fb9…6df75d`, conservé jusqu’au 13 décembre 2026. Exports Wiimmfi et moteur vérifiés. 35 avertissements, total identique aux Core précédents, aucun dans les fichiers réseau patchés ni dans le bridge. Bancs du producteur réussis sur macOS : cycle de vie, classification réelle des rôles, barrières hors ligne, profil réseau, lecteur BootMii sous ASan/UBSan et canal Wiimmfi du bridge compilé avec le SDK iPhoneOS en `-Werror`.

Contrôles déclenchés par le push : protection IPA privée réussie ; plugins des trois moteurs, dont ce bridge, valides au contrôle syntaxique du SDK iPhone. Échecs antérieurs et sans lien, non affaiblis : contrat d’affichage externe déjà en échec sur la base (`96b9278b`), fixture RPCS3 à l’ancien nom de dépôt, release donneuse 0.0.1 introuvable, framework PPSSPP absent d’un ancien artefact libretro. Aucune IPA produite ; la livraison standard est restée inactive.

## Défauts confirmés

- ABI 4 contrôlait `User/Wii` mais l’amont peut modifier `D_WIIROOT_IDX` via `NANDRootPath`. IOS charge les clés depuis ce chemin, tandis que les certificats viennent de `D_SESSION_WIIROOT_IDX`. Le Core ABI 5 utilise la NAND importée pour toute la session Wiimmfi, vérifie les chemins avant la libération du jeu, observe l’identité réellement chargée par IOS et rétablit le chemin précédent après l’arrêt.
- L’ancien état « structure reconnue » acceptait des fichiers TLS à la bonne taille mais rejetés par IOS SSL. Le contrôle reprend les trois empreintes attendues par le Dolphin épinglé, sans écrire leurs valeurs dans le diagnostic. IOS conserve ses contrôles TLS. L’identité Wii et les fichiers TLS IOS sont des vérifications distinctes.
- Le relais DNS pouvait transmettre à `getaddrinfo` des champs de sortie non initialisés. Il initialise la structure et ne lit que les quatre champs d’entrée, conformément au [contrat iOS](https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man3/getaddrinfo.3.html). Darwin n’expose pas forcément d’adresse de diffusion ni de masque IPv4 sur les interfaces point à point. La détection d’interface protège ces lectures et n’utilise pas l’adresse du pair VPN comme adresse de diffusion.
- Le site public et le réseau du jeu donnent des signaux différents. Le diagnostic Oui/Non/Non testé est remplacé par les signaux observables. Le code `23934` désigne un paramètre de connexion invalide et ne désigne pas à lui seul une identité Wii refusée.

Le code **50130** a ensuite été communiqué pour Mario Kart Wii. Aucun dump réel fourni pour cette revue. Les défauts ci-dessus sont reproductibles dans l’intégration, mais leur présence sur l’iPhone de l’utilisateur et le point de refus du serveur restent à déterminer.

## Contre-expertise des nouvelles tentatives

Sur `40f4de0f`, une seconde activation alors que le Core reste au repos remplaçait le dossier à restaurer par la NAND temporaire de Wiimmfi. Désactiver sans lancer le jeu gardait aussi ce dossier. Si la seconde activation échouait au contrôle TLS, les drapeaux réseau de la première pouvaient rester actifs. La reproduction sur les vrais corps C++ échouait avant correction. Chaque nouvelle configuration idle ferme désormais son autorisation précédente et rétablit le dossier d’origine avant de vérifier et armer la tentative suivante.

Le contrôle structurel de `keys.bin` regardait l’ID et la clé privée NG, mais acceptait les deux composantes ECC de signature NG vides ainsi que les identifiants CA/MS manquants. Dolphin emploie ces champs pour constituer le certificat de la Wii. Ils sont maintenant requis avant de reconnaître la NAND, d’importer la copie et d’autoriser son lancement. Le contrôle vérifie la présence des champs. La chaîne cryptographique et l’acceptation du serveur restent des étapes distinctes. Aucun identifiant n’est exporté.

Les tests exécutent la fonction de reconnaissance sur des données entièrement synthétiques. Ils couvrent le cas structurel complet et dix refus pour clé, signature et émetteurs absents ou remplis de `FF`. Le cycle de vie vérifie vingt alternances Wii/GameCube, doubles activations, désactivation avant lancement, refus TLS et restauration après arrêt. Les deux tests réussissent. Le second est inclus dans le producteur Dolphin existant.

## Correctif ciblé après le code 50130

La NAND d’une Wii physique peut contenir un profil Wi-Fi, une adresse fixe, un proxy ou aucun profil sélectionné. Le Dolphin épinglé renvoie pourtant toujours `LINK_WIRED` dans `NetNCDManageDevice::IOCtlV`. Son `WiiNetConfig::WriteToMem` transmettait directement les anciens réglages au jeu. Cette incohérence est reproduite avec des profils synthétiques. Son rôle exact dans l’erreur 50130 de l’iPhone reste une hypothèse à vérifier après installation du nouveau Core.

Pendant Wiimmfi, GETCONFIG/READCONFIG fournissent maintenant un profil filaire automatique correspondant au réseau émulé de Dolphin. Les sockets et le DNS utilisent la connexion réelle de l’iPhone. La fonction construit une copie temporaire, conserve les métadonnées globales du profil et ne réécrit aucun fichier de la NAND. Hors ligne, elle rend exactement les octets du profil d’origine. Les règles de blocage réseau hors ligne et de validation TLS s’appliquent aux mêmes points d’entrée.

Le diagnostic exporte `networkProfiles`, le nombre de lectures ayant reçu ce profil de session. Ce compteur confirme l’exécution du chemin NCD. L’authentification et le matchmaking nécessitent leurs propres observations. Le code 50130 reçoit une aide traduite dans les douze langues.

Les écritures et réinitialisations réseau du jeu restent aussi en mémoire pendant Wiimmfi. Elles reprennent leur comportement Dolphin habituel hors ligne. Le banc compile le vrai header Dolphin et les corps de lecture, d’écriture et de réinitialisation du profil. Cent cycles vérifient le profil automatique, l’absence de proxy et de paramètres Wi-Fi dans sa copie, la conservation des métadonnées, puis l’égalité intégrale du profil d’origine après retour hors ligne. Il échouait avant correction et réussit après. Les 27 requêtes réseau répétées cent fois continuent de ne faire aucun appel hôte hors ligne.

Core ABI 5 pour iPhoneOS arm64 compilé au commit `e18f9e559`. Le contrôle du banc C++ et du bridge contre le SDK iPhoneOS passe dans le [run 46039681495](https://github.com/TarbleFR/RewindBox/actions/runs/46039681495). Archive `15218953877` et neuf entrées source vérifiées. SHA-256 du Core `68f49ab2444ceb801f34875a4b5c2acd9222ec0e5e5e7b34f8f9167a515d11ab`.

## Préparation guidée

Pour `RMCP01` (Europe), `RMCE01` (Amérique du Nord), `RMCJ01` (Japon) et `RMCK01` (Corée), DiscIO lit la région et la révision de l’image déclarée. L’application vérifie à nouveau ces éléments et l’empreinte complète avant de lancer cette copie. Aucun patchage ou réencodage du jeu n’est effectué sur iPhone.

Le format Riivolution est prévu dans le Core pour des modifications de disque sans réécriture, mais l’existence de cette API ne fournit ni un paquet de patch MKW vérifiable pour chaque révision, ni sa compatibilité actuelle avec le serveur. Le patcher de bureau et ses composants n’ont pas été qualifiés pour iOS. Le panneau Wiimmfi ouvre son parcours officiel et affiche la progression de la vérification de la copie. Appliquer l’outil sur une copie ISO/WBFS sur ordinateur. Pour un RVZ, convertir une copie en ISO dans Dolphin, puis importer et déclarer la sortie. Le diagnostic indique « déclaré » et ne déduit pas la version du patch de l’ID disque.

## Contrôles sur hôte

- Dix tests Flutter réussis, dont navigation simulée, stockage, annulation, progression et empreinte de l’image, refus TLS et export sans champs privés. Analyse Dart ciblée réussie.
- Vingt cycles natifs Wii/GameCube avec refus du mauvais chemin et de l’identité par défaut, restauration du dossier après arrêt et compteurs inactifs hors ligne. Les 27 requêtes IOS IP répétées 100 fois ne font aucun appel hôte hors ligne. Le banc de résolution contrôle les tailles 0, 8, 15, 16 et 32.
- UBSan sur les vrais corps du précontrôle TLS et de la lecture d’interface, avec entrées synthétiques : trois fichiers valides, neuf refus (absents, altérés ou trop grands), adresses nulle, IPv6 et IPv4.

## Validation iPhone 16 Pro Max

Une future IPA autorisée doit contenir le Core ABI 8 (celui de l’IPA 856) et ce bridge/Flutter ; un push Git ne modifie pas l’application installée. En entrant dans Nintendo WFC, la session ne doit plus se fermer ; un changement de réseau apparaît seulement dans le journal (`wiimmfi.network_path`).

1. Fermer Dolphin. Importer la NAND (**Wii → Wiimmfi → Préparer ma Wii**) : les services en ligne s’activent et Mario Kart Wii (d’origine ou déjà patché) est préparé ; un jeu importé ensuite l’est à l’import. Appuyer sur **Jouer** : le jeu démarre en ligne sans question, avec le patch appliqué en mémoire pour une image d’origine. **Paramètres du Jeu → Gérer → Wiimmfi** montre « Jeu préparé » ou, pour un autre jeu, permet de déclarer une copie préparée avec le patcher officiel.
2. En jeu, la ligne du haut commence par « Wiimmfi · ». Une ligne « Hors ligne : … » qui apparaît quand le jeu tente Nintendo WFC donne la raison ; le code du jeu est alors 50130.
3. Choisir Nintendo WFC et lire la ligne : chaque étape porte ✓ (réponse reçue), … (en attente) ou ✗ (échec). La première étape restée sur … ou ✗ est celle où le jeu bloque. « Domaine Nintendo d’origine contacté » : image non patchée pour Wiimmfi.
4. Noter le premier code d’erreur affiché. Après la fermeture du jeu : **Aide et réglages avancés → Lancer le diagnostic réseau**, puis saisir le code et **Exporter le diagnostic Wiimmfi**. Transmettre seulement le code et ce JSON, jamais un dump, une clé ou un journal.
5. Si l’authentification et le profil répondent, vérifier le profil et le code ami, une recherche mondiale et une course complète, puis un salon privé et plusieurs courses consécutives. Retourner au menu WFC, relancer et se reconnecter ; noter la vitesse affichée.
6. Désactiver Wiimmfi et relancer hors ligne : sauvegarde, profil, Mii, réglages et manette. Lancer ensuite un jeu GameCube, puis un second démarrage de Mario Kart Wii.

| Ligne en jeu | Étape bloquante | Information utile |
| --- | --- | --- |
| Hors ligne : jeu non enregistré, services désactivés ou lancé sans Wiimmfi | Session hors ligne, code 50130 | Enregistrer le jeu ou activer les services |
| Lancement refusé : « Le patch Wiimmfi de RewindBox ne correspond pas à cette image » | L’image enregistrée a changé ou n’est plus l’original | Préparer à nouveau avec RewindBox, export (`rewindboxPatch`) |
| Erreur 23904 du jeu | Code de mise à jour Wiimmfi absent ou refusé | Code, export, version de l’IPA |
| Aucune activité réseau du jeu | Le jeu n’a pas encore utilisé le réseau | Code éventuel |
| DNS✗ | Résolution des noms Wiimmfi | Internet de l’iPhone, IPv4 |
| Auth… ou Auth✗ | Serveur d’authentification sans réponse | Code, export |
| Auth✓ Profil… ou Profil✗ | Connexion au profil après l’authentification | Code, export |
| Recherche… | Recherche d’adversaires | Code, type de Wi-Fi |
| Joueurs… | Liaison directe avec les autres joueurs (NAT) | Code, type de Wi-Fi |

Le succès DNS ou TLS, y compris côté jeu, ne démontre ni le login Nintendo WFC ni l’accès à un salon. ECC/HMAC du dump, chaîne cryptographique de l’identité Wii, NAT et courses réelles restent à vérifier sur appareil. Un dossier reconstruit manuellement n’est pas la voie prise en charge par le guide Dolphin pour Wiimmfi.

Sources : [Guide NAND Dolphin](https://dolphin-emu.org/docs/guides/nand-usage-guide/) · [Guide Wi-Fi Dolphin](https://dolphin-emu.org/docs/guides/wii-network-guide/) · [Patcher Wiimmfi](https://wiimmfi.de/patcher/iso) · [Codes Wiimmfi](https://wiimmfi.de/error).
