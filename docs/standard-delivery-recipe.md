# Recette de livraison standard : la même recette à chaque build

**Lecture ciblée :** sections 1 à 3 pour la procédure courante ; [état et reçu de la dernière IPA](AI_TASK_BOARD.md#dernière-livraison-vérifiée). Sections 4 et suivantes : index des anciens reçus, conservés intégralement dans un [instantané Git immuable](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/standard-delivery-recipe.md). Aucune opération n'est autorisée par un ancien reçu.

Règle du maintainer, 1er novembre 2026 : « améliore la recette pour la prochaine compilation et
enregistre qu'il faut la même recette à chaque fois, qui ne rajoute que ce qui a été modifié ».
La règle permanente et l'autorisation courante figurent dans le
[consignes uniques](../AGENTS.md).

## 1. La règle

Chaque IPA privée est produite par **la même recette**, à partir de la dernière IPA livrée et
vérifiée. Elle n'ajoute que ce qui a changé depuis cette base.

- **Composants** (Cores RPCS3, MeloNX, Dolphin et ARMSX2, cœurs libretro, dépendances natives) :
  - un composant dont les entrées ont changé est recompilé par sa propre route productrice, puis
    remplacé ;
  - les autres sont conservés avec leur identité authentifiée : run, job, empreinte d'artefact,
    empreinte de charge utile.
- **Sources produit** : seul le delta revu depuis la base entre dans la build ; le travail concurrent
  est déclaré « source seulement » et n'est jamais compilé en silence.
- **Compilation courante (13 novembre 2026)** : comme les Cores, l’IPA compile les derniers ajouts
  sans suites approfondies automatiques. Déclarer les groupes Flutter et natifs `mode: not-run`,
  `commands: []` et une raison ; aucune preuve réussie ou réutilisée n’est inventée.
- **Contrôles indispensables** : sources et composants authentifiés, compilation réelle, ABI,
  signatures, structure de l’IPA finale et transport privé chiffré. Le contrat de livraison reste actif.
- **Aucun nouveau test** ne doit être ajouté. Les suites approfondies restent hors du parcours normal.
  Les modes historiques `fresh` et `reuse` restent lisibles ; `reuse` exige les
  mêmes entrées et des preuves authentifiées. Les anciens résultats gardent leur portée historique.
- **Recette** : un seul workflow, les paramètres de chaque livraison dans son manifeste.
- **Enchaînement** : préparer le manifeste pendant la compilation du Core, puis déclencher l’IPA
  dès que le nouveau moteur est compilé et authentifié. Réutiliser les moteurs inchangés.
- **Relance** : GitHub rejoue un job, pas une étape isolée. Les caches compatibles évitent certains
  recalculs ; la reprise d’un binaire après un échec ultérieur exige un artefact authentifié.
  La recette actuelle ne restaure pas automatiquement un Core partiellement validé.

## Coordination et relances après incident (12–13 novembre 2026)

Suivre [AGENTS.md](../AGENTS.md) : travailler directement sur `Claude`, préserver
les changements concurrents et garder un seul responsable par livraison.
Une courte mise à jour de la tâche suffit ; aucune issue, archive Backup, branche
supplémentaire ou réponse ACK n'est requise. Avant de demander un moteur, consulter
les runs de la source exacte et suivre le producteur existant plutôt que doubler
sa demande. Les compilations XeniOS/S2Arm restent isolées des vérifications
annulables. Les contrôles techniques et de provenance ci-dessous restent requis.

Après un échec, distinguer compilation, test, contrat et téléchargement. Le run
`43312487102` a d'abord échoué sur un HTTP 503, puis sur un seuil de CPU dépendant de
la charge du runner, tandis que la compilation de l'application avait abouti.
`43322868775` a rencontré le cache Flutter puis son calcul `hashFiles`. Le correctif
préexistant `b12dc220` couvre les téléchargements transitoires et désactive ce cache.
Le fichier de test complet de `c5541fe0`, validé par le run hôte `43329316902`, doit
inclure le contrôle spinner relatif : fusionner seulement ses derniers hunks laisse
le vieux seuil de 200 ms présent et reproduit l'échec.

Après consolidation des branches, les producteurs XeniOS et S2Arm utilisent `Claude`.
Un push ordinaire ne lance aucun job de ces quatre workflows. Le commit de demande
porte le marqueur et touche un chemin couvert par le workflow correspondant :

| Route | Marqueur de demande |
| --- | --- |
| Core MeloNX courant | `[melonx-dma-core]` |
| Vérifications XeniOS | `[xenia-checks]` |
| XeniaCore | `[xenia-core]` |
| Contrôle du pin XeniOS | `[xenia-pin run=…]` |
| S2Arm bibliothèque de préparation | `[s2arm-core]` |
| S2Arm moteur | `[s2arm-engine]` |
| S2Arm données système et tests de préparation | `[s2arm-prepare]` |
| Contrôle du pin S2Arm | `[s2arm-pin …]` |

Le dispatch existant reste disponible lorsqu'il est enregistré sur la branche par
défaut ; le push marqué sur Claude est la route de repli sans branche de composant.
Ne pas mettre ces marqueurs dans le message d'un commit de documentation ordinaire.
MeloNX applique aussi cette demande explicite : une modification ordinaire ou une
demande d'IPA ne recompile pas le moteur. Ses autres marqueurs historiques restent
reconnus par le workflow existant.
Les nouvelles métadonnées S2Arm enregistrent `headBranch` depuis le run authentifié ;
les pins historiques gardent leur provenance et peuvent être conservés dans une
livraison mêlant un producteur récent et des composants historiques.

Les reçus de livraison sont liés au **run et à sa tentative exacte** : « relancer les
jobs échoués » ne dispense pas du preflight et des autres preuves de cette tentative.
Préparer une nouvelle demande avec `tests.<groupe>.mode=reuse` uniquement si
`reuse_guard` authentifie l'arbre effectif, les commandes, les entrées lues et les
artefacts identiques. Un changement de test invalide sa preuve antérieure.
Une compilation Release réussie avant `await-tests` ne constitue ni une IPA livrée
ni un artefact de reprise exploitable par la recette actuelle.

Les [caches des producteurs](engine-build-caches.md) réutilisent les archives de
dépendances authentifiées de MeloNX, les objets C/C++ de XeniOS compatibles avec
la chaîne d'outils et les sources de codecs S2Arm dont l'empreinte est vérifiée.
RPCS3 conserve son chemin Ninja/ccache. Les sorties finales et leurs preuves sont
toujours reconstruites ou authentifiées par les contrôles existants.

Le [cache chiffré de l'hôte](ipa-incremental-build.md) est une accélération
facultative de cette même recette. Son activation nécessite le secret dédié
`REWINDBOX_BUILD_CACHE_KEY`. Sans clé, sans cache compatible ou après un refus de
validation, la compilation complète reste disponible. Xcode, l'intégration des
Cores courants, la signature et tous les validateurs finaux restent obligatoires.
Les gains de durée doivent être mesurés sur les producteurs macOS.

## Forks : pas d'IPA de test hors du dépôt officiel (16 novembre 2026)

Décision du mainteneur (« Mets tout en oeuvre pour leur barrer la route tout en respectant les règles ») :
les IPA de test ne se compilent que dans `TarbleFR/RewindBox` ; ailleurs, seule une release publiée peut
être reconstruite. La politique publique est [BRANDING.md](../BRANDING.md).

- **Recette standard** : `standard_delivery.fork_gate`, appelé par `materialize` (première étape de
  chaque job), avant toute restauration ou compilation. Dans le dépôt officiel
  (`GITHUB_REPOSITORY_ID` 1329032710 ou `GITHUB_REPOSITORY` = `TarbleFR/RewindBox`) et en local, rien
  ne change : simple comparaison de l'environnement, sans git, réseau ni exception. Dans un fork, la
  demande n'est acceptée que si la tête descend, en première parenté et sans fusion, du commit pointé par
  l'étiquette d'une release publiée (ni brouillon ni préversion, lue dans l'API du dépôt officiel), si le
  sujet de ce commit demande la même build, si le manifeste gelé est identique hormis `recipient`, et si
  le seul autre fichier changé est la clé destinataire (`build-utils/delivery-*-recipient.pem`, fichier
  ordinaire). Toute erreur de lecture refuse le run. Le workflow lui-même n'est pas modifié (son empreinte
  est figée par `test/ipa_build_cache_test.py`) ; la ligne S2Arm passe par le même `materialize`.
- **Releases** : étiqueter chaque release sur son commit déclencheur `[ipa-delivery:N]` (comme 0.0.11 sur
  `cfb56420`), sinon un fork ne pourra pas la reconstruire avec la recette. Ne jamais déplacer une
  étiquette publiée ni modifier la release 0.0.9 (son IPA est le donneur épinglé de chaque livraison).
- **Anciens workflows IPA** : 70 workflows (129 jobs) portent
  `if: ${{ github.repository == 'TarbleFR/RewindBox' && (<condition précédente>) }}` ; leurs tests
  produits donnent le même résultat qu'avant. Gardent leur texte : `rewind608`, `rewind609` et
  `rewind610` (leurs tests produits exigent la transformation exacte relue) et `publish-fix-009.yml`,
  `rename-fix-009-ipa.yml` (déclenchés par un push sur `main` touchant leur propre fichier : toute
  modification les relancerait à la prochaine mise à jour de `main`) ; liste et raisons dans `EXEMPT` de
  `.github/ipa-protection/check_official_guard.py`. Les deux routes appelées par
  `rpcs3-core.yml` et `hd-textures.yml` sont gardées côté appelé. La simulation `trigger-paths` évalue
  désormais `github.repository` comme le dépôt officiel.
- **Contrôle** : `check_official_guard.py` (lancé par `private-ipa-policy.yml` quand un workflow change)
  exige la garde en premier terme de chaque job d'un workflow qui chiffre, empaquette ou publie une IPA
  (le reste de la condition entre une seule paire de parenthèses, sans `||` ni second `${{ }}` dehors),
  et vérifie que `materialize` appelle `fork_gate` avant de charger le manifeste. Tests locaux, hors du
  parcours de livraison : `python3 -B .github/diagnostics/fork_gate_test.py`.
- **Reconstruction d'une release dans un fork** : le verrou accepte la reconstruction exacte d'une
  release étiquetée sur son commit déclencheur tant que l'API officielle répond (sinon il refuse), mais la suite de la
  recette authentifie son propre run via l'API du dépôt officiel (`REPOSITORY`) : elle n'aboutit hors de
  `TarbleFR/RewindBox` qu'en adaptant ces appels (permis par la GPL), et seulement tant que les artefacts
  épinglés de la release existent. Le moyen fiable reste l'IPA publiée de la release.
- **Pull requests** : un run de pull request porte le nom du dépôt officiel même venant d'un fork ;
  `run_repository` le traite comme un fork (aucune livraison ne tourne sur pull request). Les gardes de
  job ne voient pas la différence : le réglage GitHub « Require approval for all external contributors »
  (Settings › Actions › General) reste la protection ; ne jamais approuver un run de pull request externe
  qui touche `.github/`, `build-utils/`, `test/` ou une clé `.pem`.
- **Limites** : un fork peut modifier ces scripts (GPL) ; ce sont des défauts du projet, pas une clause de
  licence ni une mesure technique de protection. Les artefacts d'Actions d'un dépôt public restent
  téléchargeables par tout compte GitHub connecté (règle GitHub), y compris les Cores de test.

## 2. Ce qui est en place (première cible : 611)

| Élément | Fichier |
| --- | --- |
| Workflow unique, sans constante de build | `.github/workflows/standard-delivery.yml` |
| Script unique d'opérations (fusion des 610 `rewind610_delivery`, `_baseline`, `_checks`) | `.github/diagnostics/standard_delivery.py` |
| Core RPCS3 remplacé (constantes dans le pin) | `.github/diagnostics/rpcs3_core_component.py`, `build-utils/rpcs3/core-pin.json` |
| Core MeloNX actuel | `.github/diagnostics/melonx_dma_core_component.py`, `build-utils/melonx/dma-core-pin.json` ; les anciens manifestes conservent leur vérificateur épinglé |
| Composants conservés (Dolphin/ARMSX2 608, archives libretro et dépendances MeloNX) et republication | `.github/diagnostics/retained_components.py` |
| Manifeste de build (brouillon, puis gelé localement) | `build-utils/delivery/<N>.json` |
| Contrat hors ligne (Linux) | `test/standard_delivery_contract_test.py` |
| Vérification du fichier téléchargé | `build-utils/verify_downloaded_delivery.py` |

- **Manifeste** : base (reçus 610 liés par empreinte, 16 fichiers de preuve, 90 images), composants
  (remplacer, conserver, archive conservée, source épinglée, release épinglée), produit (commits revus
  et « source seulement »), images (doivent changer, remplacées = empreinte du pin, conservées =
  empreinte de la base, autres écarts signalés), tests (frais ou réutilisés, commandes figées),
  destinataire, archives à republier.
- **Arbre effectif** : le gel rejoue `base..HEAD` depuis l'arbre que la base a réellement compilé et
  n'applique que les chemins produit des commits revus. Pour une base livrée par cette recette, c'est
  son arbre source auquel on applique les restaurations de son manifeste gelé (lu au commit source de
  la base). Il est reconstruit depuis les objets git et lié à son `effectiveDigest`. Pour une base
  livrée par une recette antérieure (610), c'est son arbre source. Ainsi, un travail que la base avait
  différé reste différé (hérité) tant qu'une build ne le classe pas. Le manifeste gelé enregistre
  `baseEffectiveDigest` et `inheritedDeferredPaths` ; en CI, les chemins de la base sont recalculés
  de la même façon. Un commit revu doit partir des octets déjà présents dans l'arbre
  effectif (sinon refus) ; un commit « source seulement » est différé ; un commit non classé qui
  touche le produit est refusé. Le manifeste enregistre les écarts avec la base, la liste à restaurer
  par rapport au HEAD gelé et `effectiveDigest`. En CI, l'opération `materialize` est la première
  étape après le checkout de chaque job : elle vérifie que les commits postérieurs au gel ne touchent
  que des chemins de recette, restaure les chemins (modes, liens, suppressions) depuis les objets git
  et recalcule l'empreinte depuis les fichiers. Aucun checkout ultérieur.
- **Travail différé promu** (614) : `product.promotedCommits` liste, dans l'ordre de l'historique, des
  commits antérieurs à la base dont la livraison de base avait différé les chemins produit (ils figurent
  dans ses enregistrements de restauration). Le gel les applique à l'arbre effectif de la base avant de
  rejouer `base..HEAD`, avec la règle d'un commit revu (chaque changement part des octets déjà dans
  l'arbre effectif) ; `paths` limite un commit à certains de ses chemins, les autres restent différés.
  Exemple 614 : les 13 fichiers de traduction de `b06888a9` (sur lesquels `35afb4c9` a été écrit), puis
  `35afb4c9`, `d7f069b8` et les commits MeloNX que 613 avait différés.
- **Vérificateur MeloNX nommé par le manifeste** (614) : `components.melonx.verifier` choisit, dans une
  liste fermée ; la route courante utilise `melonx_dma_core_component.py` et
  `dma-core-pin.json`. Les anciennes routes reads/arrays restent liées à leurs
  manifestes historiques. Dans tous les cas, le pin doit être celui du manifeste.
- **Composant épinglé inchangé** : une build qui garde le Core RPCS3 ou MeloNX de sa base déclare
  `components.<rpcs3|melonx>.unchangedFromBase: true` avec le même pin que la base. Le Core est
  réinstallé depuis son pin. Son image est déclarée sous `images.retained.<clé>` et non sous
  `images.replaced`. Le gel exige que l'empreinte du pin soit celle de l'image de la base et que le
  fichier pin soit celui du manifeste de base ; `expected()` exige l'égalité au lieu de la différence.
- **Remplacement d'un moteur déjà embarqué** : pour un composant `pinned-engine`, déclarer son image
  principale dans `images.mustChange` quand elle figure dans l'inventaire signé de la base. Le gel
  compare l'empreinte du nouveau pin à celle de la base, puis la CI authentifie le nouveau moteur
  jusque dans l'IPA signée. `images.added` sert à l'ajout d'une image.
- **Entrées conservées modifiées et déclarées** : un composant conservé (`retain`, `retain-archive`,
  `pinned-source` avec `inputs`) peut déclarer `changedInputs: [{path, baseBlob, newBlob, commit}]`
  pour un fichier de ses entrées qu'un commit revu de la ligne first-parent a changé sans toucher au
  Core compilé (ex. le conditionnel d'identité de `verify_ipa.py` de Dolphin). Le gel et le contrat
  source acceptent exactement les octets `newBlob` de ce chemin. Restent refusés : tout autre
  changement d'octets, un changement non déclaré, un `baseBlob` qui n'est pas celui de la base, une
  entrée dont le fichier n'a pas changé, un chemin hors des entrées du composant, un commit absent de
  `product.reviewedCommits`, hors de la ligne first-parent ou dont l'arbre ne contient pas `newBlob`.
  Sans le champ, la règle est inchangée octet pour octet.
- **Chemins de recette** (jamais compilés) : `.github/**`, `docs/**`, `*.md` à la racine,
  `.claude/**`, `build-utils/delivery/**`, `build-utils/delivery-*-recipient.pem`, les deux pins de
  Core, le contrat et le vérificateur. Exception liée par le gel : les fichiers de ce type que l'IPA
  embarque (notices légales, déclarations de sources, `LICENSE.md`, `NOTICE.md`).
- **Parallélisme** : le job application ne dépend que du preflight ; il compile tout de suite et,
  juste avant d'embarquer l'identité de test, l'opération `await-tests` attend les jobs `flutter` et
  `native` du même run, authentifie leurs étapes requises, leur artefact (empreinte API et ligne
  d'upload du journal du job) et leurs reçus. Le contrat rejoué par le preflight est authentifié par
  l'empreinte de son journal. L'IPA n'est scellée et chiffrée qu'ensuite.
- **Réutilisation** : même `effectiveDigest`, mêmes commandes, et mêmes octets pour chaque fichier de
  recette que les commandes lisent réellement (scripts, modules importés, chemins cités) ; les deux
  manifestes sont lus depuis les commits.
- **Republication** : après la livraison chiffrée, les archives de composants authentifiées sont
  republiées une par une (rétention 90 jours) avec `republication.json` qui les lie au producteur
  d'origine ; une build suivante les accepte comme origine si l'enregistrement et l'empreinte du
  contenu sont ceux de l'original.
- **Contrôles conservés de la 610** : base authentifiée, contrat source, composants, installation et
  ABI du Core RPCS3, Dolphin/ARMSX2, libretro, MeloNX, signature, inventaire des images, validateurs,
  chiffrement, 4 pièces, rétention 14 jours ; dépendances Pods de `rpcs3_internal_bridge`,
  `DELIVERY_RECIPIENT` obligatoire (sinon repli silencieux sur la clé 422).
- **Allégement et alignement des moteurs (15 décembre 2026)** :
  - Suppression des vérifications héritées de composants définitivement absents de l'application (`validate_no_kartpad_ipa.py`, `validate_no_dusklight_ipa.py`, `game_content_gate.py` sur le donneur déjà authentifié par SHA-256, contrôle inline `NeoStationLocalTunnel` dans `Configure release host`).
  - Extraction sélective du donneur (`build-utils/prepare_release527_native_runtime.py`) limitée aux seules ressources utiles (`Info.plist`, `Sys/`, `cacert.pem`, `TouchResources`) sans décompresser ni copier les anciens binaires écrasés ensuite ; contrôle `test -s "$CORE"` RPCS3 déplacé après `install-rpcs3`.
  - Unification des moteurs épinglés (`mode: pinned-engine`) via les opérations génériques `prepare-engines` (téléchargement/vérification en parallèle) et `embed-engines` dans `.github/diagnostics/standard_delivery.py`, parallélisation de `republish-prepare`, fusion de la configuration des extensions `S2ArmJITHelper`/`LibretroJITHelper` dans `Configure release host` (un seul `pod install` final), détection Mach-O directe par en-tête dans `build-utils/embed_rpcs3_core_lazy.py`, parallélisation `app_payloads`/`zip_payloads` (`rewind607_delivery.py`, `delivery_benchmark.py` sans double hachage avant signature), et archive intermédiaire non compressée avant `seal` (`standard_delivery.py package` en mode `-0qry`).
- **Simplification et accélération complémentaires (16 décembre 2026)** :
  - Garde locale `./.github/actions/upload-protected-artifact` dans `standard-delivery.yml` (empreintes `action.yml`/`scan.py` verrouillées par `.github/ipa-protection/check_workflows.py`, `check_official_guard.py` inchangé) évitant le double clonage réseau par job (~2 min 45 s gagnées).
  - Unification et parallélisation de la préparation des composants dans `standard_delivery.py prepare-components` (remplaçant 15 étapes séquentielles par 2 étapes, avec file séquentielle dédiée pour les écritures sur `build/fast-native/identity.json`), parallélisation d'`api_checks` et d'`expected`.
  - Checkout avec `fetch-tags: false` (tous les jobs) et `filter: blob:none` (`application`, `republish`), cache `~/.pub-cache` sur `pubspec.lock`, exclusion de `cmake_build`/`xcuserdata` + hachage parallèle dans `build-utils/ipa_build_cache.py` (débloquant le snapshot/restauration cassé par `flutter_soloud`), court-circuit `miss` si `state.enc` est absent, clones APFS (`cp -cR`) dans `package`/`install_patched_stikjit`, compression `zip -1qry` et vérifications `codesign`/`otool -L` parallèles sans appels `file` en série dans `sign_delivery.py` / `validate_rpcs3_ipa.py`, et suppression des 5 étapes redondantes `recovery-part*` et de l'upload monolithique pré-split.
  - Garde-fou dans `standard_delivery.py freeze` refusant tout framework de plugin inchangé resté dans `images.mustChange`.

## 3. Mode d'emploi

1. **Brouillon** : `build-utils/delivery/<N>.json` (`status: draft`) déclare base, composants,
   commits revus et « source seulement », images, tests et destinataire.
2. **Contrôle** : `python3 -B test/standard_delivery_contract_test.py`, puis
   `python3 -B .github/diagnostics/standard_delivery.py contract <N>` (ajoute les contrôles API ;
   `--offline` pour s'en passer).
3. **Gel** (local, checkout `Claude` propre et à jour) :
   `python3 -B .github/diagnostics/standard_delivery.py freeze <N> --dry-run` liste ce qui bloque,
   la restauration et `effectiveDigest` ; sans `--dry-run`, le manifeste gelé est écrit. Le gel refuse
   un pin en attente, un commit non classé et un arbre effectif que le contrôle légal de
   l'application (`embed_legal_bundle.py --validate-only`) refuse.
4. **Commit déclencheur** : vérifier ses chemins avec
   `python3 -B .github/diagnostics/standard_delivery.py trigger-paths <N> build-utils/delivery/<N>.json`
   (refuse tout chemin produit et tout autre workflow qui lancerait un job), puis committer le
   manifeste gelé avec le sujet `[ipa-delivery:<N>] …` (la balise ouvre le sujet) (pas de `[skip ci]`). Un sujet sans balise ne
   lance rien.
5. **Après le run** : télécharger les 4 pièces et les métadonnées API, lancer
   `build-utils/verify_downloaded_delivery.py` (clé privée hors Git). Après vérification, copier
   depuis le dossier déchiffré vers `docs/evidence/rewind<N>/` les huit reçus `signed-payload-identity.json`,
   `signature.json`, `standard-embedded.json`, `standard-ipa-validation.json`, `standard-tests.json`,
   `version-validation.json`, `environment.json` et `observed-timings.json`. Puis
   `standard_delivery.py record <N> --run <ID> --verification … --api …` écrit
   `docs/evidence/rewind<N>/delivery.json` au schéma 610 ; depuis la 719 il refuse d'écrire un reçu sans
   l'inventaire signé des images (règle § 3.8). Pour les IPA de test du mainteneur à partir de la relivraison 805, réutiliser le destinataire public `build-utils/delivery-rewindbox-recipient.pem`. Le mainteneur autorise le déchiffrement des livraisons suivantes avec sa clé permanente conservée dans ses fichiers privés. Vérifier la correspondance des clés et ne supprimer que les copies temporaires. Les clés jetables des autres destinataires suivent leur procédure de suppression.
6. **Relance** : ne changer que la recette ; pour réutiliser un groupe, passer `tests.<groupe>.mode`
   à `reuse` avec ses épingles (source, run, job, artefact, empreinte) et regeler.
7. **Commandes des groupes** (depuis la 718) : une commande n'est exécutée qu'une fois par groupe
   (`expand_commands` refuse un argv identique, de base ou ajouté) ; ne pas ajouter au groupe natif
   une commande que le groupe Flutter exécute déjà, sauf pour une vraie différence de plate-forme ou de
   chaîne d'outils ; une commande native fraîche n'importe pas PIL (le job natif ne fournit pas Pillow,
   garde du contrat). Le job natif démarre une fois le simulateur des XCTests avant l'installation de
   Flutter et l'attend juste avant le groupe (mesures : `docs/delivery-speed.md` § 5).

8. **Un reçu sans inventaire signé n'est pas une base** (718). `verify_base` authentifie la base par son
   `signed-payload-identity.json` (90 images, lié à l'IPA par son empreinte). Ce fichier n'existe que dans la
   livraison chiffrée ; une fois la clé du destinataire supprimée, il n'est plus récupérable. Le reçu de la 718
   n'en a pas (quatre fichiers de preuve) : la build suivante repart de la 694, dernière base complète, et rejoue
   les commits de la 718 avec la même classification.
9. **Ligne de livraison après une synchronisation de `main`.** Le gel et le contrat rejouent `base..HEAD` sur la
   ligne « premier parent » de `Claude`. Une fusion « Claude dans main » dont le premier parent est `main`, suivie
   de l'avancement de `Claude` sur cette fusion, fait passer cette ligne par l'historique de `main` : la base n'y
   est plus et un brouillon échoue sur « The base is not on the first-parent line of HEAD ». Remède sans réécriture
   ni push forcé : un commit de fusion dont l'arbre est celui de la tête, le premier parent la tête de `Claude`
   d'avant la synchronisation et le second parent la tête actuelle
   (`git commit-tree <arbre> -p <tête d'avant> -p HEAD`, puis avance rapide). Il est classé comme un seul
   changement revu, avec dans sa note la liste de ce qu'il apporte (719 : `d506a8ed`).
10. **Une image changée sans être déclarée s'explique avant l'enregistrement** (719). Le rapport de vérification
   liste sous `undeclaredImageChanges` les images ni retenues ni remplacées ni « doit changer » dont la charge
   diffère de la base. Ce n'est pas un échec : une extension Flutter est reliée à chaque build. Avant d'écrire le
   reçu, comparer l'image à celle de la build précédente section par section : une différence dans le code compilé
   ou les données se classe (commit revu, image déclarée) ; une différence limitée à ce que l'éditeur de liens
   fabrique se note dans l'état de la build.
11. **Le Swift d'un pont n'est compilé en entier que par le job application** (720). Les runs des Cores exécutent
   leurs gates, le run simulateur des skins compile les tests Objective-C des ponts et le groupe natif ne compile
   que des extraits ou des fichiers isolés (arbitrage des sticks, parité autonome) ; aucun ne compile les fichiers
   Swift d'un pont contre l'interface que Swift tire de ses en-têtes Objective-C. Une remise qui ajoute ou modifie
   un appel Swift vers un sélecteur Objective-C (Swift renomme `+syncNowAndWhenUncovered:stillWanted:sync:` en
   `syncNowAnd(whenUncovered:stillWanted:sync:)`) arrive avec la preuve d'une compilation du pont sur macOS ;
   sinon c'est la première demande de livraison qui la compile, et un échec y coûte un correctif revu, un regel
   et les deux groupes de tests (§ 21).

12. **Un changement de pin de moteur différé fait échouer le contrat en CI** (754, 16 novembre 2026). Si un commit
   qui change `build-utils/<moteur>/*-pin.json` est classé « source seulement », le gel inscrit dans
   `components.<moteur>.pinSha256` l'empreinte du pin de HEAD, alors que l'arbre effectif matérialisé en CI restaure le
   pin de la base ; le contrat s'arrête sur « The pinned engine pin changed after the freeze » (run `43785102981`). Le
   contrat hors ligne ne le voit pas. Remède sans changer la recette : partir de la livraison qui contient ce pin
   (754 refaite sur la 753), ou classer le commit du pin comme revu.

13. **Le gel vérifie le contrat du Core livré.** Quand un commit MeloNX différé change son contrat,
   le gel et le test de contrat lisent le fichier de l'arbre effectif restauré. La vérification de
   l'empreinte du contrat et du pin du Core retenu reste obligatoire en CI.

Les sections suivantes conservent leurs titres et leurs ancres pour les références existantes. Leurs contenus complets sont conservés au commit épinglé, y compris les résultats, échecs et décisions. Ne pas appliquer leurs anciennes consignes à une nouvelle IPA.

## 4. État de la 611 (1er novembre 2026)

[Reçu et analyse historique complets](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/standard-delivery-recipe.md#4-%C3%A9tat-de-la-611-1er-novembre-2026).

## 5. État de la 612 (2 novembre 2026)

[Reçu et analyse historique complets](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/standard-delivery-recipe.md#5-%C3%A9tat-de-la-612-2-novembre-2026).

## 6. État de la 613 (2 novembre 2026)

[Reçu et analyse historique complets](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/standard-delivery-recipe.md#6-%C3%A9tat-de-la-613-2-novembre-2026).

## 6. État de la 614 (2 novembre 2026)

[Reçu et analyse historique complets](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/standard-delivery-recipe.md#6-%C3%A9tat-de-la-614-2-novembre-2026).

## 7. État de la 615 (2 novembre 2026)

[Reçu et analyse historique complets](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/standard-delivery-recipe.md#7-%C3%A9tat-de-la-615-2-novembre-2026).

## 8. État de la 617 (2 novembre 2026)

[Reçu et analyse historique complets](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/standard-delivery-recipe.md#8-%C3%A9tat-de-la-617-2-novembre-2026).

## 9. État de la 618 (2 novembre 2026)

[Reçu et analyse historique complets](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/standard-delivery-recipe.md#9-%C3%A9tat-de-la-618-2-novembre-2026).

## 10. État de la 619 (2 novembre 2026)

[Reçu et analyse historique complets](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/standard-delivery-recipe.md#10-%C3%A9tat-de-la-619-2-novembre-2026).

## 11. État de la 620 (2 novembre 2026)

[Reçu et analyse historique complets](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/standard-delivery-recipe.md#11-%C3%A9tat-de-la-620-2-novembre-2026).

## 12. État de la 621 (3 novembre 2026)

[Reçu et analyse historique complets](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/standard-delivery-recipe.md#12-%C3%A9tat-de-la-621-3-novembre-2026).

## 13. État de la 622 (3 novembre 2026)

[Reçu et analyse historique complets](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/standard-delivery-recipe.md#13-%C3%A9tat-de-la-622-3-novembre-2026).

## 14. État de la 623 (3 novembre 2026)

[Reçu et analyse historique complets](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/standard-delivery-recipe.md#14-%C3%A9tat-de-la-623-3-novembre-2026).

## 15. État de la 624 (3 novembre 2026)

[Reçu et analyse historique complets](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/standard-delivery-recipe.md#15-%C3%A9tat-de-la-624-3-novembre-2026).

## 16. État de la 625 (3 novembre 2026)

[Reçu et analyse historique complets](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/standard-delivery-recipe.md#16-%C3%A9tat-de-la-625-3-novembre-2026).

## 17. État de la 626 (3 novembre 2026)

[Reçu et analyse historique complets](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/standard-delivery-recipe.md#17-%C3%A9tat-de-la-626-3-novembre-2026).

## 18. État de la 629 (3 novembre 2026)

[Reçu et analyse historique complets](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/standard-delivery-recipe.md#18-%C3%A9tat-de-la-629-3-novembre-2026).

## 19. État de la 718 (10 novembre 2026)

[Reçu et analyse historique complets](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/standard-delivery-recipe.md#19-%C3%A9tat-de-la-718-10-novembre-2026).

## 20. État de la 719 (10 novembre 2026)

[Reçu et analyse historique complets](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/standard-delivery-recipe.md#20-%C3%A9tat-de-la-719-10-novembre-2026).

## 21. État de la 720 (10 novembre 2026)

[Reçu et analyse historique complets](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/standard-delivery-recipe.md#21-%C3%A9tat-de-la-720-10-novembre-2026).

## 22. État de la 721 (10 novembre 2026)

[Reçu et analyse historique complets](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/standard-delivery-recipe.md#22-%C3%A9tat-de-la-721-10-novembre-2026).

## 23. État de la 722 (10 novembre 2026)

[Reçu et analyse historique complets](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/standard-delivery-recipe.md#23-%C3%A9tat-de-la-722-10-novembre-2026).

## 24. État de la 726 (11 novembre 2026)

[Reçu et analyse historique complets](https://github.com/TarbleFR/RewindBox/blob/dfd6197cd3c22d8542a39f3e9dd57f4b1a914bb6/docs/standard-delivery-recipe.md#24-%C3%A9tat-de-la-726-11-novembre-2026).
