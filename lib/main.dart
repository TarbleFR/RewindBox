import 'package:achievement_translation/achievement_translation.dart';
import 'services/retro_achievements_session_service.dart';
import 'package:neostation/widgets/rewind_startup.dart';
import 'package:neostation/providers/menu_app_provider.dart';
import 'package:neostation/providers/sqlite_config_provider.dart';
import 'package:neostation/providers/sqlite_database_provider.dart';
import 'package:neostation/providers/file_provider.dart';
import 'package:neostation/providers/theme_provider.dart';
import 'package:neostation/services/glacier_preset.dart';
import 'package:neostation/services/catalogue_update_service.dart';
import 'package:neostation/services/nextendo/nextendo_online_play.dart';
import 'package:retro_achievements_session/retro_achievements_session.dart';
import 'package:neostation/themes/glacier_theme.dart';
import 'package:neostation/themes/interface_style.dart';
import 'package:neostation/providers/scraping_provider.dart';
import 'package:neostation/providers/retro_achievements_provider.dart';
import 'package:neostation/screens/main_screen.dart';
import 'package:neostation/services/game_service.dart';
import 'package:neostation/services/game_legend_visibility.dart';
import 'package:neostation/repositories/config_repository.dart';
import 'package:neostation/services/steam_scraper_service.dart';
import 'package:neostation/providers/system_background_provider.dart';
import 'package:neostation/providers/neo_assets_provider.dart';
import 'package:neostation/widgets/app_lifecycle_handler.dart';
import 'package:neostation/services/startup_theme_cache.dart';
import 'package:neostation/services/startup_timeline.dart';
import 'package:neostation/services/ui_refresh_rate_service.dart';
// Startup animation is owned by RewindStartupRoot.
import 'package:neostation/widgets/permission_check_wrapper.dart';
import 'package:neostation/utils/custom_scroll_behavior.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/l10n/app_widget_localizations.dart';
import 'package:neostation/services/config_service.dart';
import 'package:neostation/services/diagnostics_directory.dart';
import 'package:neostation/services/libretro_skin_catalogs.dart';
import 'package:neostation/services/libretro_skin_service.dart';
import 'package:neostation/services/logger_service.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';

import 'dart:async';
import 'package:neostation/widgets/neoplay_game_hud_host.dart';
import 'dart:io';

import 'package:fullscreen_window/fullscreen_window.dart';
import 'package:window_manager/window_manager.dart';
import 'package:neostation/screens/secondary_screen/secondary_screen.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:external_folder_access/external_folder_access.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as path;
import 'package:neostation/services/retroarch_library_service.dart';
// LIBRARY_RELOCATION_BEGIN: imports
import 'package:neostation/services/ios_library_root_relocation.dart';
import 'package:neostation/services/ios_linked_library_folders.dart';
// LIBRARY_RELOCATION_END: imports
import 'package:neostation/services/armsx2_library_service.dart';
import 'package:neostation/services/armsx2_internal_service.dart';
import 'package:neostation/services/xenia_internal_service.dart';
import 'package:neostation/l10n/switch2_library_locale.dart';
import 'package:neostation/services/s2arm_internal_service.dart';
import 'package:neostation/services/rpcs3_library_service.dart';
import 'package:neostation/services/rpcs3_internal_service.dart';
import 'package:neostation/services/rpcs3_launch_service.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'services/audio_policy_service.dart';

export 'l10n/app_widget_localizations.dart'
    show FallbackMaterialLocalizationsDelegate;

final _rewindStartup = RewindStartupController();

// Politica personalizada para deshabilitar navegacion por teclado
class NoFocusTraversalPolicy extends FocusTraversalPolicy {
  @override
  FocusNode? findFirstFocus(
    FocusNode currentNode, {
    bool ignoreCurrentFocus = false,
  }) => null;

  @override
  FocusNode? findFirstFocusInDirection(
    FocusNode currentNode,
    TraversalDirection direction,
  ) => null;

  @override
  FocusNode findLastFocus(
    FocusNode currentNode, {
    bool ignoreCurrentFocus = false,
  }) => currentNode;

  @override
  bool inDirection(FocusNode currentNode, TraversalDirection direction) =>
      false;

  @override
  Iterable<FocusNode> sortDescendants(
    Iterable<FocusNode> descendants,
    FocusNode currentNode,
  ) => [];
}

// Notifier global para cambios de fullscreen
class FullscreenNotifier extends ChangeNotifier {
  static final FullscreenNotifier _instance = FullscreenNotifier._internal();
  factory FullscreenNotifier() => _instance;
  FullscreenNotifier._internal();

  bool _isFullscreen = false;
  bool get isFullscreen => _isFullscreen;

  void notifyFullscreenChanged(bool isFullscreen) {
    if (_isFullscreen != isFullscreen) {
      _isFullscreen = isFullscreen;
      LoggerService.instance.i(
        'FullscreenNotifier: Fullscreen changed to $isFullscreen',
      );
      notifyListeners();
    }
  }
}

// Intent para toggle fullscreen
class ToggleFullscreenIntent extends Intent {
  const ToggleFullscreenIntent();
}

// Action para toggle fullscreen
class ToggleFullscreenAction extends Action<ToggleFullscreenIntent> {
  @override
  Future<void> invoke(ToggleFullscreenIntent intent) async {
    if (Platform.isWindows || Platform.isLinux) {
      final isFullscreen = FullscreenNotifier().isFullscreen;
      final newState = !isFullscreen;
      LoggerService.instance.i('Toggle fullscreen (Native): $newState');
      FullScreenWindow.setFullScreen(newState);

      // Notificar el cambio de fullscreen
      FullscreenNotifier().notifyFullscreenChanged(newState);
    } else if (Platform.isMacOS) {
      final isFullscreen = await windowManager.isFullScreen();
      LoggerService.instance.i(
        'Toggle fullscreen (macOS): current=$isFullscreen, setting=${!isFullscreen}',
      );
      await windowManager.setFullScreen(!isFullscreen);

      // Notificar el cambio de fullscreen
      await Future.delayed(const Duration(milliseconds: 100));
      final newState = await windowManager.isFullScreen();
      FullscreenNotifier().notifyFullscreenChanged(newState);
    }
    return;
  }
}

/// Configures the Flutter [ImageCache] based on platform and available RAM.
///
/// Android: reads total memory via [DeviceInfoPlugin] and applies tiered limits.
/// Desktop (Windows/macOS/Linux): applies generous defaults.
Future<void> _configureImageCache() async {
  try {
    if (Platform.isAndroid) {
      final info = await DeviceInfoPlugin().androidInfo;
      LoggerService.instance.i(
        'Android device detected: ${info.model}, RAM: ${info.physicalRamSize} MB',
      );
      final ramGb = info.physicalRamSize ~/ 1024;
      LoggerService.instance.i(
        'Configuring image cache for Android device with $ramGb GB RAM',
      );
      int maxBytes;
      int maxSize;

      if (ramGb <= 2) {
        maxBytes = 40 * 1024 * 1024;
        maxSize = 300;
      } else if (ramGb <= 4) {
        maxBytes = 80 * 1024 * 1024;
        maxSize = 600;
      } else if (ramGb <= 8) {
        maxBytes = 200 * 1024 * 1024;
        maxSize = 1000;
      } else {
        maxBytes = 400 * 1024 * 1024;
        maxSize = 1500;
      }

      LoggerService.instance.i(
        'Setting image cache limits: maxSize=$maxSize, maxBytes=${maxBytes ~/ (1024 * 1024)} MB',
      );

      PaintingBinding.instance.imageCache.maximumSize = maxSize;
      PaintingBinding.instance.imageCache.maximumSizeBytes = maxBytes;
    } else if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
      PaintingBinding.instance.imageCache.maximumSize = 2000;
      PaintingBinding.instance.imageCache.maximumSizeBytes = 400 * 1024 * 1024;
    } else {
      PaintingBinding.instance.imageCache.maximumSize = 1000;
      PaintingBinding.instance.imageCache.maximumSizeBytes = 100 * 1024 * 1024;
    }
  } catch (_) {
    PaintingBinding.instance.imageCache.maximumSize = 1000;
    PaintingBinding.instance.imageCache.maximumSizeBytes = 100 * 1024 * 1024;
  }
}

/// Global navigator key so overlay notifications can outlive the widget that
/// created them. Used by [AppNotification] for progress notifications.
final GlobalKey<NavigatorState> rootNavigatorKey = GlobalKey<NavigatorState>();

/// Removes packages downloaded by the retired presentation-layer importer.
///
/// This migration is intentionally data-only: the importer, its settings and
/// its runtime UI no longer ship. Keeping the cleanup here for one release
/// prevents an application upgrade from leaving large, unreachable archives in
/// the user's selected data directory.
Future<void> _cleanupRetiredThemePackages() async {
  const preferenceKey = 'neostation_full_theme_active_id';
  const directoryNames = ['full_themes', 'custom_themes'];

  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(preferenceKey);

    final dataPath = await ConfigService.getUserDataPath();
    for (final directoryName in directoryNames) {
      final retiredDirectory = Directory(path.join(dataPath, directoryName));
      // Never follow a link into other user data during an upgrade cleanup.
      final type = await FileSystemEntity.type(
        retiredDirectory.path,
        followLinks: false,
      );
      if (type == FileSystemEntityType.directory) {
        await retiredDirectory.delete(recursive: true);
      } else if (type == FileSystemEntityType.link) {
        await Link(retiredDirectory.path).delete();
      }
    }
  } catch (e) {
    // Cleanup must never block startup. Retry on the next launch if the
    // selected external storage is temporarily unavailable.
    LoggerService.instance.w('Could not remove retired theme packages: $e');
  }
}

/// One-time cleanup for the removed iFly integration.
///
/// Earlier iOS builds could import Dreamcast rows directly from iFly's ROMs
/// folder. The integration has now been removed; this migration deletes only
/// the exact ROM paths that were previously recorded by that feature, clears
/// its security-scoped bookmark and removes its diagnostic files. After the
/// first successful cleanup the preference key is gone, so subsequent launches
/// are effectively a no-op.
Future<void> _cleanupRemovedIflyIntegration({
  required SqliteConfigProvider configProvider,
  required SqliteDatabaseProvider databaseProvider,
}) async {
  if (!Platform.isIOS) return;

  const prefsKey = 'ifly_library_paths_v1';
  const bookmarkKey = 'ifly';

  try {
    final prefs = await SharedPreferences.getInstance();
    final importedPaths = prefs.getStringList(prefsKey) ?? const <String>[];

    if (importedPaths.isNotEmpty) {
      final db = await SqliteService.getDatabase();
      const batchSize = 100;
      for (var i = 0; i < importedPaths.length; i += batchSize) {
        final end = (i + batchSize < importedPaths.length)
            ? i + batchSize
            : importedPaths.length;
        final batch = importedPaths.sublist(i, end);
        final placeholders = List.filled(batch.length, '?').join(',');
        await db.rawDelete(
          'DELETE FROM user_roms WHERE lower(rom_path) IN ($placeholders)',
          batch.map((value) => path.normalize(value).toLowerCase()).toList(),
        );
      }

      await databaseProvider.loadGamesForSystem('dc');
      await configProvider.refreshDetectedSystems();
    }

    await prefs.remove(prefsKey);
    await ExternalFolderAccess.clearBookmark(key: bookmarkKey);

    final docsDir = await getApplicationDocumentsDirectory();
    for (final name in const ['ifly_sync_debug.txt', 'ifly_launch_debug.txt']) {
      final file = File(path.join(docsDir.path, name));
      if (await file.exists()) {
        await file.delete();
      }
    }

    LoggerService.instance.i(
      'Removed legacy iFly integration data (${importedPaths.length} tracked path(s)).',
    );
  } catch (e) {
    // iFly is no longer part of NeoStation, so cleanup failure must never block
    // application startup. The migration will be attempted again next launch.
    LoggerService.instance.w(
      'Could not clean legacy iFly integration data: $e',
    );
  }
}

Future<void> _prepareIosFilesWorkspaceAfterStartup() async {
  if (!Platform.isIOS) return;
  final log = LoggerService.instance;
  try {
    final movedDiagnostics =
        await DiagnosticsDirectory.migrateLegacyRootFiles();
    final workspace = await Rpcs3InternalService.synchronizeFilesWorkspace();
    if (movedDiagnostics > 0) {
      log.i(
        'Moved $movedDiagnostics legacy diagnostic file(s) into '
        'Documents/Diagnostics.',
      );
    }
    log.i(
      'RPCS3 Files workspace ready in background: '
      'imported=${workspace.imported} exported=${workspace.exported}.',
    );
  } catch (error) {
    log.w('Deferred iOS Files housekeeping failed: $error');
  }
}

/// RewindBox's bundled controller skins follow the archives this build ships:
/// a pack installed by an earlier build is refreshed in place, its selections
/// kept (LibretroSkinCatalogs.refreshInstalledBundledSkins). Deferred like the
/// Files housekeeping; nothing is read when no installed pack is stale.
Future<void> _refreshBundledSkinsAfterStartup() async {
  if (!Platform.isIOS) return;
  final log = LoggerService.instance;
  try {
    final refreshed = await LibretroSkinCatalogs.refreshBundledSkins(
      await LibretroSkinService.create(),
    );
    if (refreshed.isNotEmpty) {
      log.i(
        'Bundled skins refreshed: '
        '${refreshed.map((skin) => '${skin.identifier}=${skin.id}').join(', ')}.',
      );
    }
  } catch (error) {
    log.w('Bundled skin refresh failed: $error');
  }
}

void main() async {
  StartupTimeline.start();
  WidgetsFlutterBinding.ensureInitialized();

  // Render immediately. Cold boots can wait for removable storage before the
  // database opens, and without this lightweight root Android shows only a
  // blank launch surface for that entire interval.
  runApp(RewindStartupRoot(controller: _rewindStartup));
  await WidgetsBinding.instance.endOfFrame;

  await _configureImageCache();

  final log = LoggerService.instance;
  await log.init();
  log.i('Starting RewindBox...');
  StartupTimeline.mark('first frame and logger');
  // Interface frames of 250 ms or more are logged from here on, so the
  // startup animation is measured too (AppScreen starts it again: idempotent).
  if (UiRefreshRateService.isSupportedPlatform) {
    UiRefreshRateService.instance.startProbe();
  }

  await AudioPolicyService().initialize();

  // Resolve the user-data location before anything reads it, so the cold-boot
  // wait happens once (behind the loading screen) rather than once per caller.
  if (Platform.isAndroid) {
    await _awaitUserDataStorage();
  }

  await _cleanupRetiredThemePackages();
  StartupTimeline.mark('audio session and storage');

  // iOS: re-activate access to any previously-linked external folder (e.g.
  // RetroArch's) before anything tries to scan it. Security-scoped bookmark
  // access doesn't survive a relaunch on its own — it has to be resolved
  // and re-started every cold boot. A no-op if nothing has been linked.
  if (Platform.isIOS) {
    ConfigService.linkedExternalFolderPath =
        await ExternalFolderAccess.resolveBookmarkedFolder();
    // LIBRARY_LINK_BEGIN: startup_folders
    // A linked folder iOS does not give back is said in the journal (it was
    // silent: the folder then just "did not exist"). Its games are kept.
    final linkFailure = ExternalFolderAccess.resolveFailure();
    if (linkFailure != null) {
      log.w(
        'Linked folder not given back by iOS at this launch: $linkFailure. '
        'Its games are kept; link the folder again in Settings > Directories.',
      );
    }
    // The folders added with "Add ROM folder", each with its own access.
    final linkedFolders = await IosLinkedLibraryFolders.activateAtStartup();
    // LIBRARY_LINK_END: startup_folders
    // LIBRARY_RELOCATION_BEGIN: startup_folders
    // iOS can move an app's container when it is reinstalled: find the saved
    // library folders at their new paths before the configuration reads them.
    await IosLibraryRootRelocation.run(
      linkedFolder: ConfigService.linkedExternalFolderPath,
      linkedFolders: linkedFolders,
      everyLinkGivenBack:
          linkFailure == null && IosLinkedLibraryFolders.unavailable.isEmpty,
    );
    // LIBRARY_RELOCATION_END: startup_folders
    StartupTimeline.mark('library folders');

    // ARMSX2 is embedded in NeoStation. Its canonical library/data root is
    // NeoStation's own Files-visible Documents/ARMSX2 directory.
    await Armsx2InternalService.ensureLayout();
    final armsx2Root = await Armsx2InternalService.rootDirectory();
    final armsx2Games = await Armsx2InternalService.gamesDirectory();
    ConfigService.linkedArmsx2FolderPath = armsx2Root.path;
    ConfigService.linkedArmsx2GameFolderPath = armsx2Games.path;
    log.i(
      'Embedded ARMSX2 storage ready: root=${armsx2Root.path} '
      'games=${armsx2Games.path}',
    );
    // Load the last exported emulator libraries so direct-launch matching
    // works immediately after a cold start without forcing a fresh sync.
    await RetroArchLibraryService.loadCachedLibrary();
    // Xbox 360 playlist storage (folders only; nothing is scanned here). A
    // console disabled by default never keeps RewindBox from starting: a
    // folder error is logged and the layout is retried by the playlist.
    try {
      await XeniaInternalService.ensureLayout();
    } on Object catch (error) {
      log.w('XeniOS layout not ready at startup: $error');
    }
    // Switch 2 playlist storage (folders only; nothing is scanned here), on the
    // same rule: off by default, a folder error is logged and never blocks
    // start-up (refreshS2ArmInternalLibrary sets the root again).
    if (Platform.isIOS) {
      try {
        await S2ArmInternalService.ensureLayout();
        ConfigService.linkedS2ArmGameFolderPath =
            (await S2ArmInternalService.gamesDirectory()).path;
      } on Object catch (error) {
        log.w('S2Arm layout not ready at startup: $error');
      }
    }
    await Rpcs3LibraryService.initialize();
    await Rpcs3LaunchService.initialize();
    StartupTimeline.mark('emulator storage');

    // External MeloNX synchronisation is retired. Existing cached metadata is
    // left untouched; Nintendo Switch games must be imported for the embedded
    // engine. RetroArch retains its own callback.
    ExternalFolderAccess.setIncomingUrlListener((uri) async {
      await RetroArchLibraryService.handleIncomingUri(uri);
    });
  }

  // Inicializar window_manager para desktop con tamano minimo 640x480
  if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
    await windowManager.ensureInitialized();

    WindowOptions windowOptions = WindowOptions(
      size: const Size(1280, 720),
      alwaysOnTop: false,
      skipTaskbar: false,
      minimumSize: const Size(640, 480),
    );

    await windowManager.waitUntilReadyToShow(windowOptions, () async {
      await windowManager.show();
      await windowManager.focus();
    });

    // Cargar configuracion de fullscreen
    bool isFullscreen = true;
    try {
      final config = await ConfigRepository.getUserConfig();
      if (config != null && config['is_fullscreen'] != null) {
        isFullscreen = config['is_fullscreen'] == 1;
      }
    } catch (e) {
      LoggerService.instance.w('Error loading fullscreen config: $e');
    }

    if (isFullscreen) {
      if (Platform.isWindows || Platform.isLinux) {
        FullScreenWindow.setFullScreen(true);
      } else if (Platform.isMacOS) {
        await windowManager.setFullScreen(true);
      }
      FullscreenNotifier().notifyFullscreenChanged(true);
    } else {
      if (Platform.isWindows || Platform.isLinux) {
        FullScreenWindow.setFullScreen(false);
      } else if (Platform.isMacOS) {
        await windowManager.setFullScreen(false);
      }
      FullscreenNotifier().notifyFullscreenChanged(false);
    }

    log.i('Window manager initialized');
  }

  // Configurar manejo global de errores para evitar crashes
  FlutterError.onError = (FlutterErrorDetails details) {
    // Para otros errores, usar el handler por defecto en debug
    if (details.stack != null) {
      FlutterError.dumpErrorToConsole(details);
    }
  };

  // Configure fullscreen for mobile platforms
  if (Platform.isAndroid || Platform.isIOS) {
    SystemChrome.setEnabledSystemUIMode(
      SystemUiMode.immersiveSticky,
      overlays: [],
    );
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
      //DeviceOrientation.portraitUp,
      //DeviceOrientation.portraitDown,
    ]);
  }

  // Inicializar FileProvider
  final fileProvider = FileProvider();
  try {
    await fileProvider.initialize();
  } catch (e) {
    log.e('Error initializing FileProvider: $e');
  }

  // Inicializar localizacion con idioma persistido
  String initLang = 'en';
  try {
    final rawConfig = await ConfigRepository.getUserConfig();
    if (rawConfig != null && rawConfig['app_language'] != null) {
      initLang = rawConfig['app_language'].toString();
    }
  } catch (e) {
    log.w('Could not load saved language, defaulting to en: $e');
  }
  await FlutterLocalization.instance.ensureInitialized();
  FlutterLocalization.instance.init(
    mapLocales: [
      MapLocale('en', AppLocale.en),
      MapLocale('es', AppLocale.es),
      MapLocale('pt', AppLocale.pt),
      MapLocale('ru', AppLocale.ru),
      MapLocale('zh', AppLocale.zh),
      MapLocale('zh_Hant', AppLocale.zhHant),
      MapLocale('fr', AppLocale.fr),
      MapLocale('de', AppLocale.de),
      MapLocale('it', AppLocale.it),
      MapLocale('id', AppLocale.id),
      MapLocale('ja', AppLocale.ja),
      MapLocale('ko', AppLocale.ko),
    ],
    initLanguageCode: initLang.isNotEmpty ? initLang : 'en',
  );
  await AchievementTranslationClient.shared.setLanguage(initLang.isNotEmpty ? initLang : 'en');
  // Where the saved in-game sign-in was found at each read (Keychain, the
  // private copy, or none): codes only, into the app log.
  RetroAchievementsNativeClient.diagnostics = log.i;
  await RetroAchievementsSessionService.shared.initialize();
  StartupTimeline.mark('files, language and RetroAchievements session');

  // Inicializar providers criticos
  final sqliteConfigProvider = SqliteConfigProvider();
  final sqliteDatabaseProvider = SqliteDatabaseProvider();

  try {
    // 1. Initialize SqliteConfigProvider first so system state is synchronized.
    await sqliteConfigProvider.initialize();
    StartupTimeline.mark('configuration');
    // LIBRARY_RELOCATION_BEGIN: startup_scan
    // Folders found at a new path are scanned now when no startup scan is due.
    if (IosLibraryRootRelocation.relocatedThisLaunch &&
        !sqliteConfigProvider.config.scanOnStartup) {
      unawaited(sqliteConfigProvider.scanSystems());
    }
    // LIBRARY_RELOCATION_END: startup_scan

    // Seed the game legend visibility from persisted config and wire its
    // persistence sink so the Select + B toggle survives restarts/upgrades.
    GameLegendVisibility.bind(
      initialHidden: sqliteConfigProvider.config.legendHidden,
      persist: sqliteConfigProvider.updateLegendHidden,
    );

    // 2. Inicializar DatabaseProvider (carga juegos basandose en sistemas sincronizados)
    await sqliteDatabaseProvider.initialize(
      romFolders: sqliteConfigProvider.config.romFolders,
      availableSystems: sqliteConfigProvider.availableSystems,
    );
    StartupTimeline.mark('game library');

    // Remove any Dreamcast rows/bookmarks left by the discontinued iFly
    // integration. This only targets paths recorded by that feature.
    await _cleanupRemovedIflyIntegration(
      configProvider: sqliteConfigProvider,
      databaseProvider: sqliteDatabaseProvider,
    );

    if (Platform.isIOS) {
      // The pre-bookmark ARMSX2 integration stored an exported library cache
      // and virtual armsx2:// rows. Remove them only once a physical ARMSX2
      // library is already indexed, so upgrades never lose their only PS2 rows.
      final removedLegacyArmsx2Rows =
          await Armsx2LibraryService.cleanupLegacyExportArtifacts();
      if (removedLegacyArmsx2Rows > 0) {
        await sqliteDatabaseProvider.loadGamesForSystem('ps2');
        await sqliteConfigProvider.refreshDetectedSystems();
      }

      await Rpcs3LibraryService.restoreAfterDatabaseReady(
        configProvider: sqliteConfigProvider,
        databaseProvider: sqliteDatabaseProvider,
      );
    }

    // Background scrape Windows games from Steam
    SteamScraperService.scrapeSteamGames(provider: sqliteDatabaseProvider);
  } catch (e) {
    log.e('Error initializing database providers: $e');
  }
  StartupTimeline.mark('library upkeep');

  // Inicializar listener de Android para tracking de tiempo de juego
  if (Platform.isAndroid) {
    try {
      GameService.initializeAndroidGameListener();
      // Verificar si hay una sesion de juego pendiente (app fue matada)
      await GameService.checkPendingGameSession();
    } catch (e) {
      log.e('Error initializing GameService: $e');
    }
  }

  // Resolve the saved theme before the first themed frame. Created lazily,
  // ThemeProvider would paint its platform-brightness fallback until the
  // database read returned — a white flash on any platform that reports a
  // light brightness (the Steam Deck does) for a user on a dark theme.
  // RewindBox Glacier is the first look of a new installation; an update
  // keeps every choice already made (Settings › Themes offers Glacier).
  await GlacierPreset.applyDefaultForNewInstall(sqliteConfigProvider.config);
  final themeProvider = await ThemeProvider.create();
  if (themeProvider.interfaceStyle.style == InterfaceStyle.glacier) {
    await warmGlacierBackground();
  }
  StartupTimeline.mark('theme');

  _rewindStartup.attach(
    MyApp(
      fileProvider: fileProvider,
      sqliteConfigProvider: sqliteConfigProvider,
      sqliteDatabaseProvider: sqliteDatabaseProvider,
      themeProvider: themeProvider,
    ),
  );
  StartupTimeline.mark('interface attached');

  // Files-visible diagnostics and RPCS3 save mirrors are maintenance work, not
  // launch prerequisites. Run them only after the real NeoStation UI has
  // rendered, so they never make StartupLoadingApp linger on iOS.
  if (Platform.isIOS) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 750), () {
          unawaited(_prepareIosFilesWorkspaceAfterStartup());
          unawaited(_refreshBundledSkinsAfterStartup());
        }),
      );
      unawaited(S2ArmInternalService.stageGraphicsAtStartup());
    });
  }

  // Newer catalogues (Cheats & Enhancements, HD textures) are announced in the
  // notification bell. Nothing is read before CatalogueUpdateService's first
  // delay, then at most once a day, with a conditional request.
  WidgetsBinding.instance.addPostFrameCallback(
    (_) => CatalogueUpdateService.instance.start(),
  );

  // Nextendo Network: the two game-server names are looked up once the UI is
  // up, for a signed-in player with online play on only (nobody else's start
  // contacts Nextendo). The answer is kept about ten minutes; a failed lookup
  // keeps the last good addresses.
  WidgetsBinding.instance.addPostFrameCallback(
    (_) => unawaited(NextendoOnlinePlay.prepareAtStartup()),
  );

  // Background music initialization removed

  // Apply the persisted enabled/disabled preference immediately, then warm up
  // SoLoud once the startup opening fade finishes so CoreAudio/FFI init cannot
  // block the opening animation frames on iOS.
  SfxService().setEnabled(sqliteConfigProvider.config.sfxEnabled);
  StartupTimeline.runAfterInteractive(() {
    unawaited(SfxService().init());
  });
}

/// Startup strings for the current device locale.
///
/// The startup screens run before [FlutterLocalization] is initialized (the
/// saved app language lives in the database, which may still be on a mounting
/// SD card), so they read the raw locale maps directly. Unsupported device
/// locales fall back to English — the same default the app itself uses — and
/// missing keys degrade to an empty string rather than crashing the very
/// first frame.
Map<String, dynamic> _startupStrings() {
  final locale = WidgetsBinding.instance.platformDispatcher.locale;
  final languageTag = locale.toLanguageTag().replaceAll('-', '_');
  const translations = <String, Map<String, dynamic>>{
    'en': appLocaleEn,
    'es': appLocaleEs,
    'pt': appLocalePt,
    'ru': appLocaleRu,
    'zh': appLocaleZh,
    'zh_Hant': appLocaleZhHant,
    'fr': appLocaleFr,
    'de': appLocaleDe,
    'it': appLocaleIt,
    'id': appLocaleId,
    'ja': appLocaleJa,
    'ko': appLocaleKo,
  };
  return translations[languageTag] ??
      translations[locale.languageCode] ??
      appLocaleEn;
}

String _startupString(String key) {
  final value = _startupStrings()[key];
  return value is String ? value : '';
}

/// Recovery presentation only; loading lives in the single persistent root.
class _StartupScaffold extends StatelessWidget {
  const _StartupScaffold({required this.childrenBuilder, this.onKeyEvent});
  final List<Widget> Function(StartupThemeColors colors) childrenBuilder;
  final KeyEventResult Function(KeyEvent)? onKeyEvent;

  @override
  Widget build(BuildContext context) {
    const colors = StartupThemeColors(
      background: Colors.black,
      foreground: Colors.white,
      primary: Colors.white,
    );
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: colors.themeData,
      home: Scaffold(
        backgroundColor: Colors.black,
        body: Focus(
          autofocus: onKeyEvent != null,
          onKeyEvent: onKeyEvent == null
              ? null
              : (_, event) => onKeyEvent!(event),
          child: SafeArea(
            child: SingleChildScrollView(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(
                  children: [
                    const SizedBox(height: 32),
                    const SizedBox.square(
                      dimension: 112,
                      child: CustomPaint(
                        painter: RewindMarkPainter(reduced: true),
                      ),
                    ),
                    const SizedBox(height: 24),
                    ...childrenBuilder(colors),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Shown when the configured user-data volume never appeared. Without this the
/// failure was swallowed by the catch-alls in `main()` and the app booted onto
/// an empty database, looking freshly installed.
class StartupStorageErrorApp extends StatelessWidget {
  const StartupStorageErrorApp({
    super.key,
    required this.storagePath,
    required this.onRetry,
    required this.onUseDefault,
  });

  final String? storagePath;
  final VoidCallback onRetry;
  final VoidCallback onUseDefault;

  KeyEventResult _handleKey(KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.gameButtonA ||
        key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.select ||
        key == LogicalKeyboardKey.space) {
      onRetry();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.gameButtonB ||
        key == LogicalKeyboardKey.escape) {
      onUseDefault();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    return _StartupScaffold(
      onKeyEvent: _handleKey,
      childrenBuilder: (colors) => [
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _startupString(AppLocale.startupStorageUnavailable),
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: colors.foreground.withValues(alpha: 0.8),
                  fontSize: 16,
                ),
              ),
              if (storagePath != null && storagePath!.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  storagePath!,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: colors.foreground.withValues(alpha: 0.55),
                    fontSize: 13,
                  ),
                ),
              ],
              const SizedBox(height: 24),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ElevatedButton(
                    onPressed: onRetry,
                    child: Text(_startupString(AppLocale.startupStorageRetry)),
                  ),
                  const SizedBox(width: 16),
                  TextButton(
                    onPressed: onUseDefault,
                    child: Text(
                      _startupString(AppLocale.startupStorageUseDefault),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Resolves the user-data location once, up front, while the loading screen is
/// on screen.
///
/// [ConfigService.getUserDataPath] has a dozen call sites; before this, each
/// one could serially block for the full cold-boot timeout. Doing it here means
/// the wait happens exactly once and its failure is visible to the user
/// instead of being degraded into an empty library by downstream catch-alls.
Future<void> _awaitUserDataStorage() async {
  while (!await ConfigService.ensureUserDataStorageReady()) {
    final decision = Completer<void>();
    var useDefault = false;
    _rewindStartup.showIssue(
      StartupStorageErrorApp(
        storagePath: ConfigService.unavailableStoragePath,
        onRetry: () {
          ConfigService.resetStorageAvailability();
          if (!decision.isCompleted) decision.complete();
        },
        onUseDefault: () {
          useDefault = true;
          if (!decision.isCompleted) decision.complete();
        },
      ),
    );
    await decision.future;
    _rewindStartup.showIssue(null);
    if (useDefault) {
      ConfigService.continueWithDefaultUserDataPath();
      return;
    }
  }
}

@pragma('vm:entry-point')
Future<void> subDisplay() async {
  WidgetsFlutterBinding.ensureInitialized();
  debugPrint('--- [SECONDARY ENGINE] subDisplay signal received ---');

  // The secondary display runs in its own engine/isolate, so it must set up
  // localization independently — otherwise AppLocale.getString() falls back to
  // raw keys here. Mirror the persisted-language init done in main().
  String initLang = 'en';
  // The main engine only pushes the theme name once it has state to share, so
  // without this the display would open on the brightness fallback (black)
  // even for a user on a light theme. Read it from the same config row.
  String? initThemeName;
  try {
    final rawConfig = await ConfigRepository.getUserConfig();
    if (rawConfig != null && rawConfig['app_language'] != null) {
      initLang = rawConfig['app_language'].toString();
    }
    initThemeName = rawConfig?['theme_name']?.toString();
  } catch (e) {
    debugPrint('Secondary display could not load saved config: $e');
  }
  await FlutterLocalization.instance.ensureInitialized();
  FlutterLocalization.instance.init(
    mapLocales: [
      MapLocale('en', AppLocale.en),
      MapLocale('es', AppLocale.es),
      MapLocale('pt', AppLocale.pt),
      MapLocale('ru', AppLocale.ru),
      MapLocale('zh', AppLocale.zh),
      MapLocale('zh_Hant', AppLocale.zhHant),
      MapLocale('fr', AppLocale.fr),
      MapLocale('de', AppLocale.de),
      MapLocale('it', AppLocale.it),
      MapLocale('id', AppLocale.id),
      MapLocale('ja', AppLocale.ja),
      MapLocale('ko', AppLocale.ko),
    ],
    initLanguageCode: initLang.isNotEmpty ? initLang : 'en',
  );
  await AchievementTranslationClient.shared.setLanguage(initLang.isNotEmpty ? initLang : 'en');

  runApp(SecondaryScreen(initialThemeName: initThemeName));
}

class MyApp extends StatefulWidget {
  final FileProvider fileProvider;
  final SqliteConfigProvider sqliteConfigProvider;
  final SqliteDatabaseProvider sqliteDatabaseProvider;

  /// Built in `main()` with the saved theme already resolved, so the first
  /// frame paints in the user's theme rather than the brightness fallback.
  final ThemeProvider themeProvider;

  const MyApp({
    super.key,
    required this.fileProvider,
    required this.sqliteConfigProvider,
    required this.sqliteDatabaseProvider,
    required this.themeProvider,
  });

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> {
  Locale? _locale;
  ThemeData? _cachedSourceTheme;
  ThemeData? _cachedAppTheme;

  static const PageTransitionsTheme _pageTransitionsTheme =
      PageTransitionsTheme(
        builders: {
          TargetPlatform.android: FadeUpwardsPageTransitionsBuilder(),
          TargetPlatform.iOS: FadeUpwardsPageTransitionsBuilder(),
          TargetPlatform.windows: FadeUpwardsPageTransitionsBuilder(),
          TargetPlatform.macOS: FadeUpwardsPageTransitionsBuilder(),
          TargetPlatform.linux: FadeUpwardsPageTransitionsBuilder(),
        },
      );

  ThemeData _resolveAppTheme(ThemeData sourceTheme) {
    final cached = _cachedAppTheme;
    if (cached != null && identical(_cachedSourceTheme, sourceTheme)) {
      return cached;
    }
    final resolved = sourceTheme.copyWith(
      textTheme: GoogleFonts.antaTextTheme(sourceTheme.textTheme),
      iconTheme: const IconThemeData(fill: 1.0),
      visualDensity: VisualDensity.adaptivePlatformDensity,
      materialTapTargetSize: MaterialTapTargetSize.padded,
      pageTransitionsTheme: _pageTransitionsTheme,
    );
    _cachedSourceTheme = sourceTheme;
    _cachedAppTheme = resolved;
    return resolved;
  }

  @override
  void initState() {
    super.initState();
    _locale = FlutterLocalization.instance.currentLocale;
    FlutterLocalization.instance.onTranslatedLanguage = (Locale? locale) {
      if (mounted) setState(() => _locale = locale);
    };
    // Once the main UI has painted its first frame, tell the secondary display
    // the app is ready so it can slide the app dock into place (rather than
    // showing it fully-formed while the app is still cold-starting).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.sqliteConfigProvider.markAppReady();
    });
  }

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (context) => MenuAppProvider()),
        ChangeNotifierProvider.value(value: widget.sqliteConfigProvider),
        ChangeNotifierProvider.value(value: widget.sqliteDatabaseProvider),
        ChangeNotifierProvider.value(value: widget.fileProvider),
        ChangeNotifierProvider.value(value: widget.themeProvider),
        ChangeNotifierProvider(create: (context) => ScrapingProvider()),
        ChangeNotifierProvider(
          // Eager (not lazy): auto-login must run at startup so RA is connected
          // regardless of which screen is shown first. Otherwise launching a
          // game straight from the systems/recent screen (which never reads the
          // provider) would find RA disconnected and skip the secondary panel.
          lazy: false,
          create: (context) => RetroAchievementsProvider(
            sessionService: RetroAchievementsSessionService.shared,
          )..initialize(),
        ),
        ChangeNotifierProvider(create: (context) => SystemBackgroundProvider()),
        ChangeNotifierProvider(
          // Eager: the theme manifest is a network fetch, and during first-run
          // setup the wizard's art-pack step is the ONLY consumer of this
          // provider. A lazy create would not start loadThemes() until that
          // final step renders, leaving `themes` empty if the user advances
          // before the fetch resolves — the art pack then silently fails to
          // apply. Starting at launch gives the fetch the whole wizard to
          // complete.
          lazy: false,
          create: (context) => NeoAssetsProvider()..init(),
        ),
      ],
      child: Consumer<ThemeProvider>(
        builder: (context, themeProvider, child) {
          return ScreenUtilInit(
            designSize: const Size(640, 480),
            minTextAdapt: true,
            splitScreenMode: true,
            builder: (_, child) {
              return FocusTraversalGroup(
                policy: NoFocusTraversalPolicy(),
                child: Shortcuts(
                  shortcuts: {
                    LogicalKeySet(
                      LogicalKeyboardKey.alt,
                      LogicalKeyboardKey.enter,
                    ): const ToggleFullscreenIntent(),
                  },
                  child: Actions(
                    actions: {ToggleFullscreenIntent: ToggleFullscreenAction()},
                    child: MaterialApp(
                      navigatorKey: rootNavigatorKey,
                      debugShowCheckedModeBanner: false,
                      title: 'RewindBox',
                      locale: _locale,
                      localizationsDelegates: [
                        ...FlutterLocalization.instance.localizationsDelegates,
                        ...appWidgetLocalizationsDelegates,
                      ],
                      supportedLocales:
                          FlutterLocalization.instance.supportedLocales,
                      scrollBehavior: CustomScrollBehavior(),
                      showPerformanceOverlay: false,
                      checkerboardRasterCacheImages: false,
                      checkerboardOffscreenLayers: false,
                      showSemanticsDebugger: false,
                      builder: (context, child) {
                        return MediaQuery(
                          data: MediaQuery.of(context).copyWith(
                            textScaler: MediaQuery.of(context).textScaler.clamp(
                              minScaleFactor: 0.6,
                              maxScaleFactor: 1.4,
                            ),
                          ),
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              NeoPlayGameHUDHost(child: child!),
                              if (Platform.isIOS)
                                Align(
                                  alignment: Alignment.topCenter,
                                  child: IgnorePointer(
                                    child: SafeArea(
                                      child: ValueListenableBuilder<int?>(
                                        valueListenable: S2ArmInternalService.startupGraphicsFiles,
                                        builder: (context, files, _) {
                                          if (files == null) return const SizedBox.shrink();
                                          final label = Switch2LibraryLocale.text(context, 'graphicsCacheCopy');
                                          final count = Switch2LibraryLocale.textf(context, 'prepCountEntries', {'count': files});
                                          return Card(
                                            child: Padding(
                                              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                                              child: Text('Mario Kart World · $label\n$count', textAlign: TextAlign.center),
                                            ),
                                          );
                                        },
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        );
                      },
                      theme: _resolveAppTheme(themeProvider.currentTheme),
                      home: PermissionCheckWrapper(
                        child: AppLifecycleHandler(child: MainScreen()),
                      ),
                    ),
                  ),
                ),
              );
            },
          );
        },
      ),
    );
  }
}
