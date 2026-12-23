# S2Arm engine host bridge (Switch 2 playlist)

## Generic Switch 2 benchmark — patch 0171

The in-game menu exposes an optional `s2a_rb_guest_benchmark` C entry point without
changing the existing guest ABI struct. Commands are status (0), start (1), partial
end (2), and invalidate on menu opening (3). The engine observes a fixed 180-second
window; it never drives game input or changes emulation speed. See the
[reproducible protocol](s2arm-benchmark-protocol.md) and
[0090–0170 family audit](evidence/s2arm-fluidity-803/audit-803.md).

The host supplies the signed payload's `sourceIdentity.head_sha`, app build and
the prepared main NSO's complete 32-byte build ID. `S2ACommit` alone is insufficient:
it names the upstream checkout shared by different patch series. Launch preferences
remain distinct from the active environment and live frame-limit getter captured
by the engine when the benchmark starts. Resuming a parked game refreshes the
host preferences; a settings reload invalidates any running measurement.

The native menu requests confirmation of the cold, unplugged, warmed-route setup.
The collector checks initial thermal/power/capture/focus conditions and records
changes without stopping the game. Frame and display timestamp storage is bounded;
overflow, late samples and missing presentation callbacks stay visible. Actual
Metal timestamps, not CPU iterations, determine displayed FPS. GC and audio
snapshots do not consume existing diagnostic counters. A complete recursive VM
census runs after the score, on its own utility queue, with session-generation
cancellation. A walk is not an atomic or alias-deduplicated physical footprint.

`S2A_RB_BENCH=0` restores the behavior without these observations. Separate
`S2A_RB_VM_LEDGERS=0` and `S2A_RB_VM_FULL_AUDIT=0` switches suppress the extra
heartbeat ledgers and post-window census. `S2A_RB_NATIVE_CADENCE=0` provides an
explicit diagnostic rollback of 0170; the default retains native cadence.
No texture-cache budget, read-ahead budget, audio queue policy or shader identity
is changed by 0171. Its first delivered IPA is a baseline, not a measured gain.

## Existing host integration

Host side of the embedded Switch 2 engine: the Flutter plugin `packages/s2arm_engine_bridge` and the Dart service
`lib/services/s2arm_internal_service.dart`. It prepares a game on the phone, loads `S2ArmEngine.framework`, drives the
engine's guest sequence and the S2Arm JIT helper, and reports every step to a journal. Nothing of S2Arm or of any game is
stored here; the engine framework, `NS2Pro.framework`, `S2ArmPrepare.xcframework` and the system data are supplied by the
delivery from their pinned producer runs (`docs/s2arm-study-2026-11-11.md` §§ 6–9, `s2arm-engine.yml`, `s2arm-core.yml`,
`s2arm-prepare.yml`; [Delivery](#delivery-pinned-engine-component-s2arm) below). Nothing here has run on a device.

## Plugin `packages/s2arm_engine_bridge`

Method channel `neostation/s2arm_internal`. Files:

| File | Role |
| --- | --- |
| `S2ArmEngineLoaded.{h,c}` | exports `rb_s2arm_engine_loaded()` / `rb_s2arm_engine_mark_loading()` (atomic flag, set-only) |
| `S2ArmLaunchJournal.{h,c}` | one JSON object per line, `write(2)` + `fsync(2)` before the call returns; sizes/addresses/codes only |
| `S2ArmPackPlan.{h,c}` | reads the image pack's `S2AEMB01` index to know the boot vs later code blocks |
| `S2ArmJitSession.{h,m}` | the JIT helper transaction on the RPCS3 model (loopback, token, nonce, `NSExtension`) |
| `S2ArmCodePages.{h,c}` | the engine's `prepare_code` hook: command 1 while attached, a spare pool after the detach |
| `S2ArmGamePreparation.{h,m}` | the preparation chain through `S2ArmPrepare.xcframework`; `S2ArmGameInfo` (NACP) |
| `S2ArmGuestABI.h`, `S2ArmPrepareABI.h` | copies of the engine's `rb_guest.h` struct and the `rb_s2arm_*` entry points |
| `S2ArmEngineBridgePlugin.{h,m}` | the method channel: `status`, `detectExport`, `gameInfo`, `storageInfo`, `prepareGame`, `cancelPrepare`, `launchGame`, `configureLaunchJournal` |

**Booleans sent to Dart are BOOLs.** The bridge is Objective-C, not Objective-C++. A comparison, `!`, `&&` or `||` is a C
`int` there, and `@(x != nil)` is an ordinary `NSNumber` that Flutter's codec sends as `1`, not `true`. IPA 727 sent
`systemDataPresent`, `helperPresent`, `available`, `engineFloorMet` and `engineLoaded` that way. `_readAvailability`
compared them with `== true` and returned `systemDataMissing`, so the Consoles switch stayed off with every part present.
The maintainer forwarded that analysis. Each flag is now a `BOOL` local before it is boxed. Dart reads flags with
`S2ArmInternalService.flag` (true or a non-zero number), and `S2ArmSettings.fromMap` accepts a number too.
`test/s2arm_engine_bridge_test.py` fails on any boxed comparison in `Classes/*.m`; the 727 code fails it on six. The
libretro bridge hit the same trap in Build 454 (`test/libretro_channel_codec_test.py`). The XeniOS, RPCS3, Dolphin and
ARMSX2 bridges are `.mm`, where a comparison is a C++ `bool`. Not observed on a device.

### One engine per process

`S2ArmEngine` and MeloNXCore each carry a NativeAOT runtime. RewindBox enforces one of these runtimes per process:

- The plugin exports `rb_s2arm_engine_loaded()` (an atomic flag). It is set to 1 **before** the `dlopen` of the engine
  (even if the load then fails), so MeloNX's bridge, which reads it through `dlsym(RTLD_DEFAULT, "rb_s2arm_engine_loaded")`,
  refuses to load MeloNXCore afterwards (session 01, `a18490cb`).
- The Switch launch dialog reports this process conflict as `switch2EngineLoaded`.
  The read-only Consoles probe uses the installed framework flag so the Switch library remains visible.
  NativeAOT shared libraries stay loaded for the life of the process. [Microsoft NativeAOT library documentation](https://learn.microsoft.com/en-us/dotnet/core/deploying/native-aot/libraries)
- Before opening the engine the plugin reads MeloNX's `rb_melonx_core_loaded()` the same way; if it answers non-zero it
  refuses the launch with its own code, `switch1EngineLoaded` (same-named message: the Switch 1 engine was loaded in
  this session, close and reopen RewindBox). It answered `engineRestartRequired` before 12 Nov 2026. The status map
  keeps the flag as `melonxCoreLoaded` (diagnostics only).
- The plugin can resume the same Switch 2 title after session retirement (patch 0010). A second title requires a new
  process (`engineRestartRequired`). The pinned launch context and the executable pages belong to the original title.

### Host session handoff and passive discovery (29 Nov 2026)

Automatic Switch playlist discovery requests loaded-only metadata on MeloNX's owner queue; uncached titles are deferred
until explicit discovery or an already resident engine. Cached metadata and file fingerprints remain reusable, and a
deferred file is not marked invalid. Journal configuration no longer initializes MeloNXCore by itself. A manual discovery
still loads the Switch engine when necessary, and may therefore reserve the NativeAOT slot for the process.

The shared GameLaunchManager owns a session generation, cancels the initial polling delay and ignores stale callbacks
and poll replies. No overlapping periodic native checks. On a confirmed normal end, controller reclaim completes before
the next launch; the existing audio/quarantine handoff remains in place. Native engines and their safety gates are not
changed by this host update.

This does not implement switching between different Switch 2 titles or unloading/replacing either NativeAOT runtime.
Those require title-independent executable mappings, a resettable launch context and a proven compatible runtime
architecture. The same-title park/resume path and the one-runtime-per-process restrictions remain. No iPhone validation.

### Launch sequence (`launchGame`)

1. Refuse if MeloNX loaded or the active session is still closing. Resume the original title if parked, otherwise
   check whether this process can load the engine and read the image pack's boot plan (`S2ArmPackPlan`).
2. iOS 26+: start the JIT helper (`S2ArmJitSession`), wait for connect and attach. `s2arm_code_begin(universal)`.
3. Prove the debugger round-trip (command 3 with the session nonce) before the `dlopen`, as the RPCS3 loader does.
4. Prepare the spare pool: R|X pages for the code the game loads after the detach (later NROs), filled with command 1 in
   chunks of at most 16 MiB while the helper is attached.
5. Apply `Documents/env.txt` with the engine's reading rules (`KEY=VALUE`, `#` comments, no overwrite), then
   `setenv("DOTNET_GCSegmentSize","2000000",0)` (the engine's `main`, study § 9.1) and `setenv("MTL_SHADER_CACHE_SIZE","1073741824",0)`
   (the engine's `main` set 64 MiB; 1 GiB keeps a Mario Kart World session's stage libraries in the per-app Metal compiler cache
   between launches), select the workgroup default from `S2A_RB_PARK_COMPAT`, call `rb_s2arm_engine_mark_loading()`, then `dlopen(S2ArmEngine, RTLD_NOW | RTLD_GLOBAL)` (the engine looks up
   85 of its own functions with `dlsym(RTLD_DEFAULT)`, so it must be global). Its exports are restricted to the guest entry points and the names it looks up by string (`build-utils/s2arm/engine/export_list.py`), so its third-party symbols (glslang, whose weak definitions DolphinCore also carries) are not coalesced with another engine's.
6. `s2a_rb_guest_configure(&config, …)` with the prepared paths and `prepare_code = s2arm_code_prepare`.
7. Main thread: present `s2a_rb_guest_make_view_controller()` full screen; the start runs in the presentation completion.
8. `s2a_rb_guest_start(…)`. The engine maps the boot modules through `prepare_code`: each block is `mmap`-ed R|X at the
   engine's address, prepared with command 1, and returned as a read-write `vm_remap` alias the engine writes through.
9. **When the helper detaches.** Once the boot code blocks have been served (`S2ArmPackPlan`'s count and bytes) and the
   hook has been quiet for 2 s, the host issues command 0 and completes the JIT transaction. Code mapped after that comes
   from the spare pool: its pages are `vm_remap`-ed onto the engine's address and a writable alias is returned. New aliases
   after the detach are proved on device for the probe (802, `docs/s2arm-prototype-2026-11-10.md`) but not yet for the engine.
10. On `session_parked` or `session_ended`, dismiss the UIKit view. Its completion releases the active launch slot
    and sends the event to Dart (`sessionEvents`). An end event received during launch still closes the Flutter session.

Every step is one line in `Documents/Diagnostics/Switch2/S2Arm-launch.log`.

## Preparation (`prepareGame`)

`S2ArmGamePreparation` runs the chain of study § 8 on a background queue, with progress and cancel, into the app's private
`Library/S2Arm/<gid>/` (excluded from backup, never shared or exported): `ns2-dump --reference` (RomFS and DLC read in
place), code stage, caps, direct skeleton, module directory with the image pack, resource pack with the system data copied
(about 20 MB per game: a link into the app bundle would dangle after an app update, whose bundle path changes) and `--applied`. It reports sizes and durations by step and maps failures to codes; it never logs game content. The direct
chain version comes from `S2ArmEngine.framework/S2ArmDirectChain.txt` and the system data from `<app>/S2ArmSystemData/systemdata`
(the delivery ships the whole tree as `S2ArmSystemData`, its licences and provenance beside the data; the engine reads a
resource pack's `systemdata/` folder).

## Dart service `S2ArmInternalService`

Shaped like `XeniaInternalService` (PR #172) so the shared library layer calls both the same way:

- `systemFolder = 'switch2'`, `sessionExecutable = 'ios_s2arm_internal'`.
- Layout under `Documents/S2Arm`: `Games/` (one export folder per game), `.importing/` (staging). `ensureLayout()` creates
  them. The library layer owns `ConfigService.linkedS2ArmGameFolderPath`; this service does not touch shared files.
- `availability()` → `S2ArmRuntimeAvailability { state, detail }` with `ready`, `engineMissing`, `jitHelperMissing`,
  `systemDataMissing`, `requiresIOS26`, `unsupportedPlatform`; `availabilityForTesting` overrides it.
- Import: `importFolder({onProgress, control})` (picker) and `importFolderAt(path, …)` stage-copy into `Games/<safe title>`
  with a free-space check and cancel; a folder `detectExport` does not recognise is refused.
- `gameInfo(exportFolder)` → titleId, title (NACP, best language), publisher, display version, local `icon.jpg` path.
- `launch(exportFolder, pairingFilePath)` → `S2ArmLaunchOutcome`, preparing first when needed; `sessionEvents` is the
  native session-end stream.
- `messageKey` / `localizedError` map the native codes to `lib/l10n/s2arm_engine_locale.dart` (12 locales).

## Settings and in-game menu

The bridge selects a compatibility profile by title ID before loading the guest framework. Fast Fusion
gets patch 0090's NVN2 vertex-state fix. Mario Kart World gets patch 0091's earlier staging trim under
memory pressure, patch 0093's workgroup rest during stable cadence at a fair thermal state,
patch 0094's coalesced archive writes during gameplay, patch 0095's backoff for repeat worker polls,
patch 0096's thermal budget for the speculative pool queue, the shader cache and render
preparation changes in 0100–0103, and the demand texture probes, audio recovery and colour
snapshot changes in 0105–0107 and the pipeline priority, shader load and lookahead changes in
0109–0111. The default profile sets these switches to `0`.
The 0108 VM log samples apply to all titles.
Values supplied to the launch environment take
precedence for comparison runs. The `gameProfile` journal entry records the selected profile. The
graphics and language settings below are shared defaults.

No engine change: everything below uses what the pinned engine already reads in guest mode (S2Arm `ios/settings.m`,
`ios/hud.m`, services `Host.cs`, read at the pinned commit).

- **Settings** (`S2ArmSettings.m`; channel methods `getSettings` / `setSettings`): resolution scale 0.5× / 0.75× / 1×,
  anti-aliasing (none, SMAA medium, SMAA high), scaling filter (bilinear, nearest), frame-rate limit (30, 60, 120, none),
  console mode (handheld, docked), image format (widescreen, or 16:9 with black bars), performance overlay, game
  language. They are stored under the engine's own `NSUserDefaults` keys (`S2AResolutionScale`, `S2AAntiAliasing`,
  `S2AScalingFilter`, `S2AFrameRateLimit`, `S2ADockedMode`, `S2AWidescreen`), so the RewindBox screens and the engine's
  own settings page agree. The engine reads them once per process when a game starts, and a process runs one Switch 2
  game: a change applies to the next game, after RewindBox is restarted. The frame-rate limit is the exception from engine
  patch 0078 on: the in-game menu hands it to `s2a_rb_guest_set_fps_limit` and it is in effect from the next frame (a parked
  game that resumes takes the stored choice the same way). Scales above 1 are not offered: the engine's
  direct mode (the only one it ships) clamps them to 1. The game language is `S2A_SYSTEM_LANGUAGE` (a `SystemLanguage`
  name), set before the dlopen; "automatic" leaves it unset and the engine follows the iPhone's languages.
- **Performance overlay**: the engine's own brief overlay ("FPS · memory", top right). The bridge turns it on before the
  start (`S2APerfHUD`) and the in-game menu hides or shows it live; the RewindBox preference is
  `RewindBoxS2ArmPerformanceOverlay`.
- **In-game menu** (`S2ArmSessionMenu.m`, native UIKit like MeloNX and RPCS3): a ☰ button at the top right of the game,
  or − and + held together on a controller (state read by polling; the engine's input handlers are not touched). Rows:
  show / hide the performance overlay, settings (each value written at once, with the next-launch note), quit (confirmed,
  then `s2a_rb_guest_stop`: saves written, then `session_ended`), resume. The game keeps running behind the menu: the
  engine exports no pause. Strings come from Dart at launch (`menuStrings`, `lib/l10n/switch2_settings_locale.dart`,
  12 languages), English when a key is missing. The engine's own gear menu (top left, English or Chinese) stays for
  controls, cheats and saves.
- **Game view watch** (`watchGameView` / `checkGameView`, once a second while a game runs). In the IPA 771 test the game
  view left the screen while the engine kept running (no stop, park or crash in its log): RewindBox stayed on its launch
  dialog, which cannot be closed during a Switch 2 session, until the app was killed. The bridge now presents the view
  again on the visible normal-level window as soon as it is off screen with no stop asked (journal `gameView` `lost` /
  `restored`, with the class names of the presentation chain); with nowhere to present it for 5 checks in the foreground,
  it stops the game (`s2a_rb_guest_stop("rewindbox-view-lost")`, journal `gameView` `stopping`) so that `session_ended`
  takes RewindBox back to its menu. The game is always presented on the visible normal-level window of the foreground
  application scene (the key window first), never on a transparent window above it.
- **Saves** (`S2ArmPrepareSaveFolder`, `S2ArmInternalService.saveFolderFor` / `importSave` / `openSaveFolder`): each game
  has one folder, `Documents/S2Arm/Saves/<title> [<TITLE ID>]`, visible in the Files app (On My iPhone → RewindBox → S2Arm
  → Saves) and found again by its title id. The bridge gives it to the engine as `S2A_SAVE_FOLDER` before the dlopen (the
  engine's default, `<docs>/SaveData`, is in the private Library). The engine (S2Arm services `SaveFolder.cs`) reads it
  when the game starts if its content changed since the last write-back: JKSV, Checkpoint, Ryujinx, yuzu, NX2Apple or
  plain files; a save of another game is refused and the current save kept; an empty folder keeps the current save. A
  clean quit writes the progress back there. A save already in the old private folder is copied once into an empty new
  one. The playlist menu imports a save for the selected game (a folder picked in Files, copied in as one sub-folder,
  inside `StorageImportActivity.run`; refused while a game runs; the previous content kept as `<name> (backup)`) and
  opens the folder in Files (`shareddocuments:`). A save that names its game (Ryujinx `ExtraData0`, a yuzu path, a Checkpoint
  `0x<id> …` folder; `saveProgramId`, read as the engine's `Detect` reads them) goes to that game's folder when it is not
  the selected one: the library game's title names the folder, or `Switch 2 [<id>]` when the game is not imported yet.
  JKSV and plain files name no game and stay with the selected game; a save naming several games too (the engine decides).
  Both save items are always in the menu, second as in MeloNX's (IPA 727 showed them only with a game selected, and the
  maintainer looked for them without one). With no game selected, a save goes to the game it names. A save that names
  none goes to the game picked in a list of the Documents/S2Arm/Games games (`libraryGames`), or is refused with
  `saveNoGame` ("select the game in the list") when that list is empty. "Open the saves folder" then opens
  `Documents/S2Arm/Saves` itself. Checked by `test/s2arm_session_menu_test.py` (Saves),
  `test/s2arm_internal_service_test.dart` (saves) and `test/s2arm_playlist_menu_contract_test.dart`. Not observed on a device.
- **Sauvegardes classées par titre (IPA 787, 18 novembre 2026).** La vidéo montre une visite du
  dossier `04007EF01F8AE000/000`, puis un retour au dossier parent qui regroupe plusieurs jeux.
  Le bouton « Ouvrir » est pressé depuis ce parent vers 24 s. Les 26 fichiers copiés pour Mario
  Kart World correspondent à cette sélection. La capture situe la sauvegarde de Mario Kart World
  dans `0400C3F00006E000/Play`, avec `account.sav` (851 ko).
  L’import conserve l’identifiant du titre même si Fichiers renvoie le sous-dossier. Si le joueur
  choisit le dossier qui regroupe plusieurs titres, l’import prend le dossier du jeu sélectionné
  quand il n’y a qu’une sauvegarde pour ce jeu. En cas d’ambiguïté, il demande de choisir le dossier
  `Play` ou numéroté. Le correctif 0119 vérifie le titre lors de la restauration en attente et
  transmet les fichiers de ce dossier à la racine de la sauvegarde du jeu. Les copies en attente
  créées par la 787 dont le chemin contient encore le mauvais identifiant restent en attente.
  Avant cette nouvelle copie, le menu affiche le résultat de l’import précédent, « Sauvegarde
  installée par le moteur du jeu ». La vidéo s’arrête avant le lancement qui suit la nouvelle copie.
- **Dossier `save/Play` (retour IPA 788).** Mario Kart World a repris la progression après
  le remplacement manuel d’`account.sav` dans `save/Play`. Le correctif 0119 recevait le
  dossier `Play` comme racine de la sauvegarde et en retirait ainsi le premier niveau.
  L’import RewindBox prépare désormais la structure native `save/Play`, reprend la casse du
  dossier existant et remplace seulement les fichiers importés. Le reste de `save`, le
  profil de la sauvegarde existante, `save_device` et la copie de secours sont conservés.
- **Dossiers numérotés (retour IPA 788).** L’archive `000.zip` contient neuf fichiers
  sous `000/`, sans identifiant de jeu ou de profil. Si une sauvegarde locale contient déjà
  cet emplacement, l’import le réutilise dans `save` ou `save_device`. Si le jeu écrit
  directement dans une de ces zones et qu’un nom de fichier correspond, il remplace le
  fichier à cet endroit. Sans sauvegarde locale permettant de trancher, l’import conserve
  le dossier numéroté. Le retour signale que la copie manuelle n’a pas rétabli la progression.
  Le chargement des neuf fichiers en jeu reste à vérifier sur l’appareil.
- **End of session**: on `session_ended` (either menu's quit, or an engine stop) the bridge removes the menu and dismisses
  the game view controller before it tells Dart.
- Checked by `test/s2arm_session_menu_test.py` and compiled for iOS arm64 by `.github/workflows/s2arm-bridge-ios.yml`.
  Not observed on a device.

## Delivery (pinned-engine component `s2arm`)

The common delivery carries the bridge: `packages/s2arm_engine_bridge` is a workspace member and a path dependency of the
root `pubspec.yaml` (no `pubspec.lock` change), accepted by the legal gate through
`docs/evidence/s2arm-engine-declarations-2026-11-11.json`, chained after the XeniOS playlist review. Nothing of S2Arm is
committed: each piece comes from a successful run of its producer on this branch, pinned in
`build-utils/s2arm/engine-pin.json` (run, attempt, artifact id, size, digest, members), authenticated through the API by the
generic `pinned-engine` kind of `.github/diagnostics/standard_delivery.py` (`download-engine s2arm`, `verify-engine s2arm`,
`embed-engine s2arm`, with `build-utils/s2arm/engine_pin.py` as verifier and `build-utils/s2arm/check_app.py` as check) and
checked again in the application and the signed IPA. The pin job of `s2arm-engine.yml` (`[s2arm-pin engine=… prepare=…
sysdata=…]` in a commit message) writes and prints the pin; the producer artifacts expire after 30 days.

| Piece | Producer (pin entry) | Steps | Checked |
| --- | --- | --- | --- |
| `S2ArmEngine.framework` (with `S2ArmDirectChain.txt`), `NS2Pro.framework` | `s2arm-engine.yml` (`producers.engine`) | download, embed | archives against the manifest, identity against the pin and the patch series; byte for byte in the application, payload and signature in the IPA; the chain present, well formed, recorded |
| The engine's licence and notice texts (`licenses/` of the same artifact: `license-sources.json` and the texts it lists) | `s2arm-engine.yml` (`build-utils/s2arm/engine/collect_licenses.py`, from the pinned commit, the source archives the build fetched and the .NET packs it restored) | download, embed into `Runner.app/Legal/S2Arm` after the legal bundle | the legal gate's rule (every listed text with its digest and size, nothing else, the required texts, the statement that no Nintendo data ships), the record of the producer identity, the pin, the producer commit's RewindBox notice; again in the application, the signed IPA and offline, and by the legal gate itself (`embed_legal_bundle.py --validate-only --app`, right after `engine-check-app`) |
| `S2ArmPrepare.xcframework` (static `libS2ArmPrepare.a`, only `rb_s2arm_*` visible) | `s2arm-core.yml` (`S2ArmPrepare-<sha>`, `producers.prepare`) | download, `engine_pin.py install-prepare` into `ios/Frameworks/` of the package, before the first `pod install` | the zip against the manifest and `sha256.txt`; `S2ArmPrepare-identity.json` against the producer commit's pin (S2Arm commit, Capstone and LZ4 digests) and `sha256.txt`; one iOS arm64 device library, the bytes `sha256.txt` measured, and its headers; `undefined.txt` leaves no `rb_s2arm_*` undefined; the podspec vendors that path alone (`ios/Frameworks/` is ignored by the package `.gitignore`) |
| System data tree: `systemdata/` (open fonts, tz data, synthesised empty data), `licenses/`, `SOURCES.tsv`, `SHA256SUMS` | `s2arm-prepare.yml` (`s2arm-sysdata-macOS-<sha>`, `producers.sysdata`) | download, embed as `Runner.app/S2ArmSystemData` with the engine | every file against `SHA256SUMS` (missing, extra or changed refused), its digest against the manifest; the OFL and tz licence texts, the fonts; `SOURCES.tsv`'s S2Arm commit against the pin; no Mach-O, bundle, hidden or case-colliding path |
| The plugin itself | this build (CocoaPods, Xcode) | the compilation | the generated registrant registers `S2ArmEngineBridgePlugin` once; the Runner executable defines the plugin class, `rb_s2arm_engine_loaded`, `rb_s2arm_engine_mark_loading` and the seven `rb_s2arm_*` entry points it calls (nm -gU), leaves no `rb_s2arm_*` undefined (nm -u), and exports `rb_s2arm_engine_loaded` in its dyld export trie; no separate bridge or preparation image |

The embed step records the pieces in `S2Arm-native-identity.json`; `check_app.py`, the IPA checks and the offline verifier
check them. The texts of `Legal/S2Arm`, their origins and what could not be located are in
[the notices](s2arm-legal-notices.md#the-texts-in-the-test-ipa-legals2arm).

The common steps run unchanged: every closed extension set or count the application meets (the single-IPA validator,
the Dolphin packager's and seal's `verify_ipa.validate`, the structure step's `validate_rpcs3_ipa`, the version check of
the workflow, the offline verifier) and the legal gate carry their own conditional on `S2Arm-native-identity.json`
(handed to main), inert in an application without the S2Arm identity; nothing is patched in memory (`docs/s2arm-jit-helper.md`, Validators).
Only CI can verify that CocoaPods links the vendored static library into Runner and the real symbol table, and that the
producer finds the source archives and .NET packs where the collector reads them; only a device the rest.

## Tests

- `test/s2arm_engine_bridge_test.py`: static checks (the flag contract, the channel name, the MeloNX refusal before the
  load, the environment and flag before the `dlopen`, the renamed JIT identifiers, the guest and preparation ABIs against
  the engine patch and `native/s2arm/prepare/*.h`, no game content in the journal) and an executed check of the plain-C
  pieces (the flag, the journal, the `S2AEMB01` reader).
- `test/s2arm_internal_service_test.dart`: the error mapping across locales, the availability override, and the import
  through a fake channel.
- `test/s2arm_pinned_engine_test.py` (the S2Arm instance of the pinned-engine kind on synthetic producers, its refusals,
  the committed pin) and `test/s2arm_legal_review_test.py` (the chained declaration review; on the
  effective tree of a build, skipped elsewhere).
- `test/s2arm_engine_licenses_test.py` (the producer's collection of the texts; with `S2ARM_PINNED_TREE`, on the pinned
  commit), `test/s2arm_legal_bundle_test.py` (the legal gate's conditional), and the tests of the closed-set conditionals:
  `test/s2arm_validator_test.py`, `test/s2arm_dolphin_verify_ipa_test.py`, `test/s2arm_rpcs3_helpers_test.py`,
  `test/s2arm_version_check_test.py`, `test/s2arm_downloaded_delivery_test.py`.

Only CI and a device can verify: Swift/Objective-C compilation and linking against the real frameworks, the `dlopen` and
`dlsym` of the guest entry points, `prepare_code` on device, the detach timing, the spare pool after the detach, the
presentation, and the session end.

### IPA 728 on device: import space, preparation feedback and reuse, MeloNX

The maintainer's test of IPA 728, with app.log. The Consoles switch now turns on (`available: true`). Three problems
remained.
- **Import refused for space** with about 68 GB available in Settings. The check used statvfs (`freeBytes`), which counts
  no purgeable space.
  - `storageInfo` now also gives `importantFreeBytes` (`NSURLVolumeAvailableCapacityForImportantUsageKey`), and the
    import checks it (`availableBytes`).
  - The import first tries `cloneTree`, an APFS `clonefile(2)` of the whole export into staging. It accepts only a
    destination inside Documents, onto a free path, without following links. On the same volume it is instant and takes
    no space. Otherwise, after removing any partial clone, the byte copy runs as before.
- **"code · 0%" for minutes.** The code stage was given no progress callback, and every launch prepared the game again
  from scratch.
  - The code stage now reports each step: addr_need, nro, each module, tables. The resource pack reports bytes. Events
    are throttled to 1 % or 250 ms, and each carries `detail` (the module), shown as "code · main".
  - `<game>/prepared.json` keeps the result and a fingerprint of the inputs. The fingerprint covers the app build
    (since 13 Nov: what the preparation depends on instead, see "Preparation kept across deliveries" below), the
    direct chain, the system data list, the export folder, its parts, every ExeFS file by size and date, and the
    RomFS roots. A later launch with the same inputs and its outputs still present (image pack, `.applied`) reuses the
    result (`reused: true`). The stamp is removed before a new preparation and written after its last step.
  - Dart opens the native journal in `Documents/Diagnostics/S2Arm/s2arm-journal.jsonl`; it was never opened before. It
    logs one app.log line per step and module, the result with step durations and sizes, and the launch outcome.
- **MeloNX loaded by the Consoles tab.** Its `runtimeAvailable()` → `diagnostics` loads MeloNXCore and its NativeAOT
  runtime. After that, `melonxCoreLoaded` is true and an S2Arm launch is refused until RewindBox restarts. `launch()` now
  reads the status first and fails with `melonxCoreLoaded` (message `melonxLoaded`, 12 languages: close and reopen, then
  start the Switch 2 game) before any preparation. The MeloNX probe itself belongs to main and the MeloNX owner; reported.
Checked by `test/s2arm_engine_bridge_test.py` (137 checks), `test/s2arm_internal_service_test.dart` (clone, space,
early refusal, progress detail) and the iOS compile. Not observed on a device.

### No ambiguity between the two engines (12 Nov 2026)

The maintainer asked that the Switch 2 surfaces never mix in the Switch 1 engine. Every player-facing string names a
console, never an engine:

- The two "close and reopen" refusals are two codes and two messages in the 12 languages. A Switch 2 game already ran
  in this process: `engineRestartRequired` → `restartRequired`, which speaks of Switch 2 only (it used to say "a Switch 2
  or Nintendo Switch game"). The Switch 1 engine is loaded in this process: `switch1EngineLoaded` → `switch1EngineLoaded`
  ("the Switch 1 engine ... keeps the Switch 2 engine from starting"), from the Dart status check and now from the
  native refusal too, which answered `engineRestartRequired` before.
- The failure dialog shows `S2Arm: <code>` and the native diagnostic under "Technical details", so the code (formerly
  `melonxCoreLoaded`, message key `melonxLoaded`) and the diagnostic name the console, not the engine. Logs, the native
  journal and the status map may still name MeloNX: they are diagnostics, not player surfaces.
- The Switch 2 playlist menu (`docs/s2arm-switch2-library.md`) no longer offers prod.keys: S2Arm needs none, and it stays
  in the Switch 1 playlist.

Checked by `test/s2arm_engine_bridge_test.py` (139 checks: the native refusal has its own code; no error code or
diagnostic literal names MeloNX), `test/s2arm_internal_service_test.dart` (each message names one console and the two
differ; the native code reaches its message and its technical details name no engine),
`test/s2arm_playlist_menu_contract_test.dart` and `test/switch2_empty_hint_contract_test.py`.
Not observed on a device.

### Real progress during the preparation (12 Nov 2026)

The maintainer asked for a real progress bar: on IPA 728 the dialog showed "code · 0%" for minutes on Mario Kart World.
`4454bf54` (next IPA) only reported each part of the code stage, so the main module stayed one block.

- **Rewriter.** `build-utils/s2arm/prepare/patches/0001-rewriter-progress-report.patch` adds a per-thread callback,
  `s2a_rewrite_set_progress`, to S2Arm's `runtime/rewriter`. It reports the attempt number and each pass: load,
  prepass, boundaries, scan, data, analyze, generate, late, spins and outputs. Inside the long loops it adds counts:
  every 256 KiB of text for boundaries, scan and spins, every function for analyze, every 256 units for generate.
  - It only adds lines (67, none removed), and the code it adds reads only loop counters.
    `test/s2arm_rewriter_progress_test.py` (68 checks) refuses any added line that is not a report. It also refuses
    any assignment outside `rb_*`. Four bad variants of the patch fail it.
  - `s2arm-prepare.yml` builds the reference `s2a-rewrite` from the unpatched checkout and our library from a
    patched copy. Every existing comparison (rewrite, whole code stage, per-game files) therefore checks that the
    patched rewriter writes the same bytes.
  - `s2arm-core.yml` applies the series before it builds `S2ArmPrepare.xcframework` and records it in the identity
    (`patches`). Listed in `docs/s2arm-legal-notices.md`.
- **Code stage.** `rb_s2arm_code_request.work` (new last member; the pod's copy in `S2ArmPrepareABI.h` is checked
  member by member, in order) reports `part`, `phase`, `attempt`, `done`/`total` and one `fraction` for the whole code
  stage. That fraction never goes back.
  - Weights: a module's rewrite counts for its size, and the address-need table for 5 % of main.
  - Each RomFS walk counts for 1 % of the modules and reports its entries (`rb_s2arm_nro_to_nso_ex`,
    `rb_s2arm_nro_exports_ex`).
  - The ZBIC decoding of the ExeFS takes the first 5 %.
  - Inside a module the passes take fixed shares: analyze 40 %, generate 25 %, the rest 35 %.
  - A new layout (attempt 2 and later) continues from where the bar is.
  - The test CLI checks every event: in [0, 1], never back, ending at 1. `run_code_stage_test.py` reports it per case.
- **Bridge.** `prep_code_work` sends the fraction with `phase`, `attempt`, `done` and `total`. The step callback
  only writes `codeStep` to the journal, so two fractions of different meaning never alternate. Each phase is
  journaled (`codePhase`, with its duration and counts), so the pass shares can follow measured costs after the
  next device run.
- **Dialog.** One bar for the whole preparation. Its weights are unpack 4 %, code 80 %, caps 2 %, direct 2 %,
  module 6 % and pack 6 % (`S2ArmInternalService.preparationOverall`). Above the bar, the step and its part, then
  the phase and its counts: "Compilation du code du jeu · module principal · passe 2", then "Analyse des
  fonctions · 1234 / 5678 fonctions". Below it, the percentage and the elapsed time, which moves every second even
  when a pass reports nothing. The 26 new strings come in 12 languages (`prep*` keys of
  `lib/l10n/switch2_library_locale.dart`). Tests: `test/s2arm_prepare_dialog_test.dart` and
  `test/s2arm_internal_service_test.dart`.
- Limits: the pass shares are estimates until the journal of a real run gives the durations. Nothing has been
  observed on a device. The new library needs a new `prepare` pin (`build-utils/s2arm/engine-pin.json`); the engine
  and the system data are unchanged.

## Preparation speed (Mario Kart World, IPA 731 timings)

The S2Arm journal and app.log of IPA 731 give 427 s for a full preparation:

| Step | Time | Where it went |
| --- | --- | --- |
| clearing | 14 s | deleting the previous root, whose RomFS view of a delta update holds one link per file |
| unpack | 119 s | a `mkdir` for every path component from `/` before each of about 205 000 links, plus walks with a `stat` per entry |
| code | 60 s | two RomFS walks of 29 s each (NRO conversion, NRO exports), with an `lstat` and a `stat` per entry; the modules took 3 s |
| caps | 29 s | a third RomFS walk, for an engine rule that cannot match (main names neither Unity nor Unreal) |
| pack | 204 s | SHA-256 of the whole RomFS (22 GB) in portable C on one thread, about 110 MB/s |

What changed (outputs are the same byte for byte; CI compares them with S2Arm's tools on Linux and macOS):

- SHA-256 comes from CommonCrypto on Apple systems (`s2arm_sha256.c`), which uses the CPU's SHA-256 instructions.
- The resource pack hashes the RomFS and DLC files with up to four threads. Each thread has one 4 MiB buffer. The
  calling thread reports progress every 100 ms, and cancel is polled between chunks (`hash_linked` in `s2arm_pack.c`).
  Errors come out as they did with one thread. A failure stops the files after it, the files before it finish, and the
  earliest file's failure is the one reported.
- `makedirs` (ns2_dump) tries the path itself first and goes up only when a parent is missing. The in-place view
  remembers the directory of the previous link and makes the link before any `unlink`.
- The walks take the entry type from `readdir` (`s2arm_dirent.h`). They `stat` only links and entries of unknown type.
  The NRO walk stats only links named `*.nro`, and the pack walk stats files with `fstatat` relative to their directory.
- The caps engine rule skips the RomFS walk when main names neither Unity nor Unreal: the walk could only turn the
  answer to False, and it is already False.
- One difference from the old C walks remains, and the review accepted it. A folder that can be listed but not
  searched (read without execute permission) is now walked from its listing, as Python's `os.walk` does through
  `scandir`. Before, a stat of each entry failed. An export imported by the app has no such folder.
- The bridge moves the previous root aside (one `rename`) and deletes it at utility QoS once the preparation has
  ended (background QoS until IPA 778, see "Not enough free storage" below). Only `.discarded-*` entries are deleted
  there. The root holds about 150 MB until then.
- The journal adds `cleared`, `unpackLayout` / `unpackUpdates` / `unpackDone`, `packWalk` and `packDone` lines. They
  carry counts, fixed words and durations only. With them, the next device run shows where the remaining time goes.

Local check (scratch harness, Linux, not the phone): the old and new libraries gave identical outputs and errors on 17
case and mode combinations, including delta overlays, links to files and to folders, a dangling link, a FIFO, Unity, and
Unreal with `.pak`. ThreadSanitizer reported nothing on a full pack or on early and late cancels. On a 60 000-file delta
tree with a warm cache: unpack 1.42 → 0.85 s, caps 0.25 → 0.00 s, NRO walk 0.25 → 0.04 s, pack 0.95 → 0.46 s.
The phone's times are not measured yet. Its `stat` costs about 140 µs per RomFS entry in a walk, far more than on
this machine. The progress bar's step weights (unpack 4 %, code 80 %, pack 6 %...) still follow the old guesses, to
be set from the next journal.

## Preparation kept across deliveries (IPA 734 journal, 13 Nov 2026)

Journal of an iPhone17,2, first launch of Mario Kart World after IPA 734 was installed: the preparation ran again from
scratch, 92 s (RomFS view 25.2 s, code 3.1 s, pack walk 19.9 s, pack hashing 43.4 s). The pack folder went with it, so
the engine also wrote its RomFS index again and translated its shaders again at their first use. The fingerprint held
the app's build number, which changes with every delivery, whatever the delivery contains.

The fingerprint now holds what a preparation depends on (`preparationCodeIdentity` in `S2ArmGamePreparation.m`):

| Part | Value | Where it comes from |
|---|---|---|
| the preparation library | SHA-256 of its pinned archive (`prepare/S2ArmPrepare.xcframework.zip`) | `binaries` of `S2Arm-native-identity.json` |
| the bridge's own steps | `kPreparedSteps`, a number | `S2ArmGamePreparation.m` |
| the engine's formats | the S2Arm commit the engine is built from | `sourceIdentity.s2arm_commit` of the same record |

`S2Arm-native-identity.json` sits at the app root. The delivery writes it once it has proved the embedded pieces are the
pinned bytes (`engine_identity` in `standard_delivery.py`; `install-prepare` links the preparation archive only when it
is the pinned one). An app without that record, or with one that lacks either value, uses the build number as before.

What this changes: a delivery that brings only engine patches keeps the preparation, and with it the RomFS index and
the translated shaders. That is sound because what the engine itself writes into a prepared game carries its own key:
the shader library its chain (`b-<chain>`, and the chain is in the fingerprint), the RomFS index its stamp (engine patch
0014). A new preparation library, another S2Arm commit, another chain or system data list, a changed export, or a
raised `kPreparedSteps` prepares again.

The system data list was not part of the fingerprint in practice: it was looked for inside `systemdata/`, and the
shipped tree has it one level above (`S2ArmSystemData/SHA256SUMS`), so the line always read `systemdata -`. The build
number hid that. The list is now read where the delivery puts it, so a delivery that changes the system data prepares
again (each pack holds a copy of them).

A first form of this change took the identity from the linker UUID of the app's binary and of the engine's. The review
of 13 Nov showed it gave nothing: the app's binary gets a new UUID at every delivery (`docs/core-swap-delivery.md`: the
build number is compiled into it and the linker's order is not stable), and the recipe itself requires it to change.

`kPreparedSteps` is raised by hand when a change to the bridge's steps makes a game prepared before unfit to be reused.
`test/s2arm_prepare_identity_test.py` records the SHA-256 of `runSteps` and fails when `runSteps` changes, until the
digest is recorded again: that is the moment to decide.

The journal's `prepare begin` and `prepare reused` lines carry `identity` (`pin` or `build`) and `engineRun` (the CI run
of the engine in the app, 0 when unknown).

Not observed on a device. The first launch after the delivery that brings this prepares once more (the fingerprint's
form changed); `prepare reused` after the delivery that follows it is the gain to look for.

## Open findings of the second review (14 Nov 2026)

The corrections of `cd0841344` (patches 0014, 0016, 0018, 0019 and the preparation identity, delivered in IPA 737)
were read by five independent reviewers, each finding then checked against the code by a second agent; the checker of
patch 0014 did not run (usage limit), its reviewer reproduced each point on .NET 10.0.15. No compile error was found.
None of these is corrected yet; they wait for the device log of IPA 739 (engine with patch 0020). Device facts so
far: IPA 737 read five textures of the 0016 case from a copy instead of stopping, its second start read the RomFS index
in 41 ms and reused the preparation (`identity: pin`), first frame 62 s after the tap.

- **0016, texture read.** A write-tracked texture whose storage cannot all be read is uploaded whole at every page
  write, from a copy, and a GPU-written content (`pgpu`) is then replaced by guest bytes without a log line (judge on
  the copy instead). ReadTexels, the GPU-write ledger and the zero check fall back without a log line, and the zero
  check answers "all zero" when its malloc fails. After 8 red lines per case the running totals are no longer
  written. A GPU write made while the storage is unreadable marks no block for the ledger's other readers.
- **0014, RomFS index.** An index written on the device with the right length but damaged counts (negative or huge)
  throws `OverflowException` / `OutOfMemoryException`, outside `RbOpen`'s filter: every start would fail. The stamp
  holds only the index's length, and `Flush(true)` is `fsync`, not `F_FULLFSYNC`, on iOS: add a checksum of the index.
  Under a small-object heap limit of 80–88 MB the writer can run for minutes without an exception (the engine sets
  384 MB or more: not reached). The drop of an index by `RbMismatch` goes through `Red.Note`, silent after 256 notes
  and not a red line. An index written before a `ui_overlay` appears keeps being read.
- **0018, diagnostics marker.** A resume accepted between the end of a park and `park_result` leaves the marker at
  rest, so a crash of that resumed session would not be asked about; `s2a_sesmark_rest_home` does nothing, without a
  log line, when the marker's folder cannot be found.
- **0019, host room.** If `gclimit.c` does not find `s2a_rb_low_holes_less` by name while a room was given, the room is
  counted again without a log line (the symbol is exported: 110 exports in runs 43499689256 and 43539088851).
- **Bridge, preparation identity.** `kPreparedSteps` is guarded by the digest of `runSteps` only, not of the functions
  it depends on (`contentIdentity`, `S2ArmShippedSystemData`, `S2ArmPrepareABI.h`, …). `test/s2arm_prepare_identity_test.py`
  reads `engine_pin.py snippet`, not the delivery manifest. Files the engine writes into a prepared game (translated
  shaders, RomFS index) now survive engine patches; their keys (shader chain, `rb-romfs-tree 2`) must be raised by any
  patch that changes their format.

## Not enough free storage (IPA 778, 17 Nov 2026)

On IPA 778, Mario Kart World opened on the engine's "Not enough free storage" page (needs about 12 GB, 7 GB free), while
Settings showed about 50 GB available. The engine had found 7901 MB free in its temporary folder with `statfs`, which
counts none of the space iOS purges on demand (the import met the same gap on IPA 728), under its 12288 MB default, the
Switch 2's whole memory (S2Arm `vawin.c` `guest_file_map`, `S2A_GUEST_FILE_MIN_FREE_MB`). It then kept the guest memory
anonymous, though the game's pool (9216 MB) does not fit under the process limit (6133 MB left), so iOS would have
stopped it after a while. The page stays over the game for the whole session. Every earlier session in the logs had the
free space and put the guest memory in files.

- **Threshold.** The files are sparse. In 25 sessions on the phone (12–17 Nov) they held at most 5094 MB on disk. Before
  the dlopen of the first launch, the bridge (`S2ArmGuestFileSpace`) measures the temporary folder's volume with `statfs`
  and with `NSURLVolumeAvailableCapacityForImportantUsageKey`, which counts the purgeable space as Settings does. If either
  shows 6144 MB, it gives the engine `S2A_GUEST_FILE_MIN_FREE_MB=0`, and the files are used. Otherwise it gives 6144, and
  the engine keeps its check and its page (the phone is really full). A value already in the environment is kept (12288
  gives the engine's behaviour back). Journal: `guestFileSpace` `enough` / `short` with `statfsMB`, `importantMB` and
  `thresholdMB`. No engine change.
- **Old roots left on disk.** Each preparation moves the previous root aside (205 660 RomFS links and about 150 MB of
  modules for this game). Its deletion waits while a game or a preparation runs. At background QoS it needed 60–267 s
  per root, and the game starts right after a preparation. From 17 Nov 12:44 to 22:49, ten runs removed 116 315 entries
  (about half a root) while four preparations moved four roots aside (journal `discardedPaused`). The queue now runs at
  utility QoS and keeps the same pauses.
- Checked by `test/s2arm_session_menu_test.py` and `test/s2arm_engine_bridge_test.py`. Not observed on a device. The
  next journal's `discardedRemoved` / `discardedPaused` lines will show the speed, and the engine log's guest-file line
  whether the files were used.

## Frame workgroup and the IPA 779 slowdown (18 Nov 2026)

IPA 779 (Mario Kart World, races) ran slower than IPA 777 and stuttered more: race windows at 25-40 fps against 37-46.
- The guest's memory was read back from its files about twice as often a frame (100-290 page-ins against 46-139); 33 frames
  of 200 ms or more read 20 MB or more, against 19. Engine patch 0086's 48 MB texture pool took back 17-40 textures a
  600-frame window, against 1,400-1,900 with 192 MB. Engine patch 0088 makes the 192 MB pool the default again.
- The performance cores ran at 1.4-2.9 GHz with 1-1.5 cores busy. In IPA 783 the bridge set `S2A_WORKGROUP=1` before the dlopen
  (overwrite 0): the render thread, the game's main thread and the engine threads the frame waits for (patch 0073) join
  one os_workgroup interval a frame, so the system knows each frame's deadline (S2Arm measured 1.9 -> 3.5 GHz). Patch
  0088 takes no intervals while the thermal state is serious or critical.
- Shaders were not the main cost any more: the device's prewarm list built 2,872 pipelines at the start, and 24 first-use
  waits took 1.2 s in the session, against 37 and 3.0 s on IPA 777. 687 shader keys translated by an earlier translator
  have no kept stage bytes and are made again at their first draw.
- The audio backend's `[声]` lines (underruns, gaps) went to the host's stderr only; patch 0088 copies them to host.log.
- Checked by `test/s2arm_session_menu_test.py`. Not observed on a device.

### Returning to RewindBox and relaunching

On IPA 783, Mario Kart World refused the park with code -2 because the frame workgroup was active. The terminal
shutdown that followed reported code 0. Patch 0097 defaults to `S2A_WORKGROUP=0` for hosted sessions and drains the
two guest read-ahead queues before releasing the game window. An explicit workgroup value still wins for measurement,
and `S2A_RB_PARK_COMPAT=0` restores the earlier defaults. The journal records the selected mode, park and dismissal.
Patch 0098 hands the controller back before dismissal. Flutter completes controller recovery as part of session
finalization before another launch. `S2A_RB_PARK_INPUT=0` restores the previous ownership behavior. Patch 0099
keeps one Quit request during a resume and executes it when the rebuild completes. Relaunch, input
handoff and the thermal effect of this mode still need an iPhone check.

## Lower workgroup power before serious heat (18 November 2026)

IPA 781 reached a serious thermal state around frame 3048 in Mario Kart World. During the earlier
60 fps windows ending at frames 600 and 900, CPU power was 2.28 and 2.08 W while the GPU ran for
106 ms per second. Patch 0093 allows the CPU deadline hint to rest after 120 punctual intervals at a
fair thermal state. The first interval over 120% of the target, cadence change, or cooler sample
restores the hint. Serious and critical states use patch 0088. The game selects its own cadence.

Compare the same route and cache at similar starting thermal state and display brightness. Record
time to serious heat, seconds spent there, median CPU watts, CPU joules per presented frame, p95/p99
frame time and audible interruptions. Use `S2A_RB_WG_CADENCE_IDLE=0` for the comparison with patch 0088.
The first IPA 783 application job was canceled before compilation when the maintainer made the
thermal correction a condition of delivery. [Canceled run](https://github.com/TarbleFR/RewindBox/actions/runs/44230393977)


## Shader and pipeline caches: audit and heat-aware prewarm (19 November 2026)

Audit of the chain against the maintainer's "Adaptive Shader Pipeline Cache" request, on the engine of patches 0001-0120.

Already in place and kept:
- **Device translation kept across sessions.** The preparation writes an empty direct skeleton (`rb_s2arm_direct_skeleton`);
  stages are translated on the device at first use and kept with their stage bytes (patches 0056, 0069, 0100). A
  translator change makes them again from those bytes at the start (bounded pass, 0069). A preparation does not translate
  the game's whole shader archives ahead: for Mario Kart World that is thousands of stages, each a translation and an MSL
  compile of 0.2-2.4 s on the phone, so minutes of full load and heat. Not done.
- **Pipeline record and archive.** `pso_user.tsv` lists every pipeline in first-use order; the Metal binary archive
  (`pipelines/`, identity: OS version, GPU, translation chain) keeps each compiled pipeline, keyed by the full pipeline
  state; Metal checks functions and state, so a wrong file is a miss, never a wrong pipeline. Writes are batched (0094) and
  wait for a first-use stall (0094).
- **Prewarm and prediction.** Each start builds the record in the background on two workers. Rows of a program the game
  has just registered move to the front (`warm_bump`), pipelines that once stalled a frame for 50 ms or more come first
  (0109).
- **First uses.** Lookahead lanes guess the next pipelines (0069, 0081, 0085, 0111, 0117). Identical urgent loads are merged
  (0101, 0110). A draw that waits for a build in flight raises that builder's QoS (`par_flight`).
- **Metal 4.** The renderer already uses Metal 4 command queues where available. The pipeline archive stays a
  `MTLBinaryArchive`. An `MTL4Archive` or `MTL4Compiler` path was not added: nothing measured shows it would beat the
  archive, and the minimum iOS stays supported.

Added by engine patch 0121: optional work follows the phone's state. The prewarm's ordinary rows, the start's
retranslation pass and the archive writer's extra compile run on every worker, on one worker (fair thermal state or Low
Power Mode), or are held (serious or critical state, or less than 768 MB before the process limit). A draw's own
pipelines and the rows moved to the front are never held. The engine log says each change and sums the parked time at
the end of the prewarm. `S2A_RB_SPEC_GOVERN=0` restores the previous pace; `S2A_RB_SPEC_MIN_FREE_MB` sets the memory
floor. No cache format, key or identity changed.

To measure on the phone: same route, cold and warm cache, similar starting temperature. Compare the `[longframe]` lines
(pipelines and libraries), `first-use wait` lines, the prewarm end lines and the time to the serious thermal state.
