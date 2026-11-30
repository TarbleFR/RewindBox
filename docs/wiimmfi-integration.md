# Wiimmfi dans Dolphin — 30 novembre 2026

[IPA 856 : arrêt en entrant dans Nintendo WFC et parcours simplifié](evidence/wiimmfi-session-diagnostic.md#ipa-856--arrêt-en-entrant-dans-nintendo-wfc-et-parcours-simplifié-30-novembre-2026) : le patch était appliqué, mais la session s’arrêtait sur un changement de route iOS et l’app était relancée. Le bridge ne l’arrête plus. L’import de la NAND active Wiimmfi et prépare les jeux ; un jeu importé est préparé ; « Jouer » ne pose plus de question. Source non livrée, Core ABI 8 inchangé.

[Patcher intégré pour Mario Kart Wii, ABI 8](evidence/wiimmfi-session-diagnostic.md#patcher-intégré-pour-mario-kart-wii-30-novembre-2026-abi-8) : **Préparer avec RewindBox** enregistre un Mario Kart Wii d’origine (4 régions) ; à chaque lancement en ligne, le Core applique en mémoire le patch de `wstrt patch --wiimmfi` (URL Wiimmfi, code de mise à jour Wiimmfi) dans un disque virtuel Dolphin. Fichier jamais écrit, tout ou rien sur l’original vérifié par SHA-1 de chaque section ; tables recoupées avec le patch Priiloader de Leseratte10. Core compilé ([run 46371102353](https://github.com/TarbleFR/RewindBox/actions/runs/46371102353), `b362061c…040c4a55`), non livré ; connexion réelle non testée.

[Code 50130 expliqué, ABI 7](evidence/wiimmfi-session-diagnostic.md#code-50130-expliqué--session-hors-ligne-29-novembre-2026-abi-7) : observé sur iPhone après la livraison 855, il vient d’une session hors ligne. « Jouer » sur un jeu non déclaré, services activés, démarrait sans réseau en silence. Le lancement propose désormais d’enregistrer le jeu, et la session affiche la raison quand le réseau Wii est refusé. Core ABI 7 compilé ([run 46310614914](https://github.com/TarbleFR/RewindBox/actions/runs/46310614914), `4ef7362e…2ce437`), non livré.

[Étapes observées dans le jeu, ABI 6](evidence/wiimmfi-session-diagnostic.md#abi-6--étapes-observées-dans-le-jeu-29-novembre-2026) : le Core classe le trafic du jeu (authentification, profil, recherche, autres joueurs) sans exporter d’hôte ni d’adresse. Une déclaration survit au déplacement du conteneur iOS ; une copie non déclarée est signalée hors ligne ; le diagnostic sépare Internet de l’iPhone, service et jeu. IPA 850 à 854 : Core ABI 5 `d65376e07`. Source ABI 6 `1be29a94`, Core compilé ([run 46286221261](https://github.com/TarbleFR/RewindBox/actions/runs/46286221261), `f43e3f25…ccddcb`), non livré.

[Revue supplémentaire de l’import et du diagnostic](evidence/wiimmfi-import-refresh-counteraudit.md) — contrôle TLS avant remplacement de NAND, invalidation des anciennes preuves de chargement et mesure réseau renouvelée à la demande.

[Diagnostic du lancement et parcours Mario Kart Wii, ABI 5](evidence/wiimmfi-session-diagnostic.md). Le réglage de dossier NAND et les nouvelles tentatives au repos sont contrôlés. La reconnaissance exige aussi la présence des signatures de l’identité Wii. Le diagnostic sépare les certificats TLS locaux, l’identité chargée par IOS et la connexion au serveur. Les preuves anciennes ci-dessous restent liées à leurs versions.

[Parcours visuel unifié avec Nextendo](evidence/wiimmfi-nextendo-interface-2026-11-27.md) : menu de la playlist Wii → Wiimmfi, préparation de la console, Services en ligne et état synthétique ; aide/détails repliés. Composants partagés avec Nextendo, authentifications distinctes et inchangées.

[Confirmation et défauts supplémentaires](evidence/wiimmfi-followup-audit-2026-11-27.md) : fusion des dossiers vides, cycle complet de lancement, fermetures et interruption pendant le boot corrigés ; [Core ABI 4 compilé et vérifié](https://github.com/TarbleFR/RewindBox/actions/runs/45979848094), source `e19a37ac`, empreinte `a8c4540d…fb4aee6`. [Navigation manette/clavier/toucher terminée et vérifiée sur widgets](evidence/wiimmfi-controller-completion-2026-11-27.md) ; commandes physiques sur iPhone non testées. Les builds ABI 2/3 décrits ci-dessous sont des candidats antérieurs.

[Contre-expertise et correctifs ABI 3](evidence/wiimmfi-counteraudit-2026-11-27.md) : source finale `a660c337`, identité/Mii, TMD, protections réseau/journaux et circuit de lancement revus. [Core final compilé et vérifié](https://github.com/TarbleFR/RewindBox/actions/runs/45977483996), SHA-256 `e4811001…3346250` ; [identité complète](evidence/wiimmfi-counteraudit-2026-11-27.json). Les preuves ABI 2 ci-dessous décrivent le premier candidat, remplacé avant toute livraison.

## Périmètre et identité

Branche `Claude`, DolphiniOS `7cac54161659421ed95c2cd1c0b0746539a4cd38` inchangé ; adaptation RewindBox du lecteur BootMii et du bridge. Le cœur livré jusqu’à l’IPA 847 reste celui de 608 (`640e4389…ddd6fc`). La nouvelle ABI Wiimmfi est optionnelle : une ancienne version refuse l’activation. Aucun autre moteur ni Nextendo modifié ; aucune IPA demandée ou produite.

| Fonction | Implémentation et preuve | Validation iPhone |
| --- | --- | --- |
| BootMii | Importeur Dolphin natif, tailles 0x21000000/0x21000400, clés séparées 0x400 ; progression pages/entrées, annulation | Non testée sur vraie NAND |
| Fichiers malformés | Lectures/écritures/flush contrôlés, FST/FAT bornées, cycles/traversées/collisions de casse refusés ; ASan/UBSan hôte | Non testée |
| Sauvegardes | Extraction dans un stage vide privé, sauvegardes des jeux et Mii actuels conservés ; identité/réglages console issus du dump ; SHA-256 de copie, ancien snapshot conservé et rollback testé | Non testée |
| Identité | ID Dolphin par défaut refusé, présence/tailles des credentials vérifiées, protection des fichiers iOS et exclusion des sauvegardes cloud | Authentification serveur non testée |
| Préparation jeu | Automatique : import de la NAND ou du jeu, ou au lancement. Mario Kart Wii d’origine patché en mémoire (wstrt), image déjà patchée reconnue ; autres jeux : déclaration d’une copie préparée officiellement (SHA-256 complet revérifié). ID/région/révision DiscIO vérifiés ; fichiers jamais écrits | Patch appliqué sur iPhone (IPA 856) ; serveur non validé |
| Session | JIT/Metal/ownership existants ; cheats/états/modifications du menu et captures de payload réseau bloqués, horloges nominales `CurrentRun`, vitesse réellement mesurée | Course non testée |
| Hors ligne | ABI 3 : réseau IP IOS Wii et requêtes WiiConnect24 bloqués hors ligne ; banc IP/IOCTL/IOCTLV/création de socket : 27 requêtes ×100 sans activité hôte ; gardes WiiConnect24 relus, non exécutés par ce banc | Non testé |
| Interruptions | Menu sans pause du guest, arrêt en arrière-plan ; un changement de réseau est consigné sans arrêter la session (le jeu gère la perte de connexion), aucune reconnexion automatique | Non testées |
| Interface | Menu d’import Wii → Wiimmfi, comme Nextendo sur Switch ; accès paramètres système et propriétés du jeu conservés ; 12 langues, désactivé par défaut | Non testée |
| Réseau | Diagnostic explicite DNS/site HTTPS avec TLS normal, cache 5 min, aucun poll réseau désactivé ; ABI 6 : Internet de l’iPhone (IPv4) et étapes observées du jeu | Ni auth ni matchmaking prouvés |

## Limites explicites

- ECC/HMAC du dump et authenticité cryptographique Nintendo non certifiées. « Structure reconnue » ne signifie jamais « authentifié ».
- Patch intégré limité à Mario Kart Wii d’origine : port de `wstrt patch --wiimmfi` 2.42a, code de mise à jour inclus (données GPL de Wiimm, [notice](../NOTICE.md)). WIT générique seul ne suffit pas pour ce jeu (erreur 23904). Aucune mise à jour envoyée par le serveur n’est stockée ni redistribuée ; acceptation par Wiimmfi non vérifiée sans iPhone.
- `wiimmfi.de/stat`, `/patcher`, `/error` refusés par HTTP 403 durant la recherche ; les neuf candidats restent non vérifiés, compteurs joueurs et serveurs inconnus, jamais zéro inventé.
- Le diagnostic ne lit pas le protocole Nintendo WFC : depuis l’ABI 6, il classe seulement les noms résolus et les ports du jeu, sans contenu. « Réponse reçue » ne signifie pas connexion acceptée. Les codes saisis restent visibles et renvoient à la documentation officielle ; le jeu demeure l’autorité pour ses erreurs.
- Aucune mesure comparative CPU/RAM/thermique ni preuve de salon public/privé sur iPhone 16 Pro Max. Un manque de vitesse est affiché, sans prétendre empêcher tout bannissement.
- Une session interrompue est arrêtée ; la reconnexion se fait depuis le jeu après relance. Le monitor détecte les interfaces/disponibilité, pas chaque changement de point d’accès Wi-Fi.

## Vérifications et compilation

Flutter 3.47.2 avec `pubspec.lock` inchangé ; analyse ciblée sans problème, 10 tests Wiimmfi et 14 tests historiques import/menu Wii réussis. Le banc NAND exécute le vrai corps du validateur avec une arborescence valide et 16 cas hostiles/annulation ; aucune donnée de console. LeakSanitizer indisponible sous le traceur Linux de cette session ; ASan/UBSan exécutés avec `detect_leaks=0` seulement en local. CI Apple garde ses options ordinaires.

Premier candidat cœur/bridge : `d473517b` (ABI 2), remplacé par la contre-expertise ABI 3. Producteur existant : [45972261314](https://github.com/TarbleFR/RewindBox/actions/runs/45972261314), source `b4ea094f` ; la première compilation ABI 1 a réussi mais ne valide pas le blocage hors ligne. [Résultats et empreintes](evidence/wiimmfi-2026-11-27.json). Compilation de ce premier candidat réussie : cœur arm64 et adaptateur d’import avec le SDK iPhoneOS, exports vérifiés et framework archivé ; 35 avertissements amont identiques, aucun nouveau. Le bridge UIKit complet et l’application ne sont pas compilés/livrés ici. Il ne fabrique aucune IPA. Le manifeste de livraison précédent reste intact ; le nouveau framework devra être sélectionné et authentifié dans la prochaine livraison autorisée.

## Protocole exact sur iPhone

1. Installer une future IPA autorisée contenant **à la fois** ce Flutter/bridge et le nouveau cœur ; la version déjà installée ne reçoit pas ces changements par un push Git.
2. Fermer toute session Dolphin. Ouvrir **Wii → menu d’import → Wiimmfi** (également accessible par Paramètres système → Émulateurs) ; choisir **Préparer ma Wii**, confirmer l’import puis choisir votre `nand.bin` BootMii, avec `keys.bin` si séparé.
3. Vérifier la fin de l’import et retrouver votre sauvegarde Wii actuelle. « Structure reconnue » ne valide pas l’identité côté Wiimmfi ; ne pas utiliser l’identité d’une autre console.
4. L’import de la NAND active les services en ligne et prépare la bibliothèque Wii. Importer votre Mario Kart Wii d’origine (ou déjà patché) puis appuyer sur **Jouer** : il démarre en ligne sans question, avec le patch appliqué en mémoire pour une image d’origine. Pour un autre jeu, une copie préparée par le patcher officiel actuel se déclare dans ses réglages Wiimmfi. **Paramètres du Jeu → Gérer → Wiimmfi** offre les mêmes actions. Le pairing/JIT et Local Dev VPN habituels restent nécessaires.
5. En Wi-Fi, sélectionner Nintendo WFC dans le jeu ; noter le code exact et respecter tout délai serveur. Avec l’ABI 6, la ligne « Wiimmfi · » montre l’étape restée en attente (…) ou en échec (✗) ; [interprétation](evidence/wiimmfi-session-diagnostic.md#validation-iphone-16-pro-max). Vérifier votre profil et code ami, rejoindre de vrais adversaires et terminer une course publique complète ; répéter en salon privé avec un ami.
6. Observer la vitesse réelle pendant les courses. Arrêter en cas de vitesse durablement insuffisante. Refaire le parcours après déconnexion/reconnexion, arrière-plan, relance et changement Wi-Fi/cellulaire ; vérifier le profil conservé et l’absence de boucle automatique.
7. Désactiver Wiimmfi, relancer hors ligne, vérifier sauvegarde/réglages/triches antérieurs, puis un jeu GameCube. Comparer deux séquences identiques (en ligne/hors ligne) pour CPU, mémoire et chauffe. Ne transmettre aucun dump, clé ni identité dans les journaux.

Sources : [NAND Dolphin](https://dolphin-emu.org/docs/guides/nand-usage-guide/), [importeur épinglé](https://github.com/OatmealDome/dolphin-ios/blob/7cac54161659421ed95c2cd1c0b0746539a4cd38/Source/Core/DiscIO/NANDImporter.cpp), [WSTRT 2.42a](https://github.com/Wiimm/wiimms-szs-tools/blob/246fdb38d7c2fb3054b8f8528e11dc8f17691750/project/src/lib-staticr.c), [patch Priiloader Wiimmfi](https://github.com/Leseratte10/priiloader-patch-wiimmfi/blob/e51a9d0b6ffd2e20b23e583d4dd17f0ca503dfa8/patch_wiimmfi.S), [Wiimmfi](https://wiimmfi.de/).
