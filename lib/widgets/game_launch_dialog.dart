import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:neostation/l10n/app_locale.dart';

import '../constants/system_folder_names.dart';
import '../l10n/melonx_launch_failure_locale.dart';
import '../models/game_model.dart';
import '../models/system_model.dart';
import '../providers/file_provider.dart';
import '../services/game_launch_manager.dart';
import '../services/game_service.dart';
import '../services/logger_service.dart';
import '../services/physical_media/physical_media_resolver.dart';
import '../utils/gamepad_nav.dart';
import 'physical_media/console_launch_stage.dart';

class GameLaunchDialog extends StatefulWidget {
  final GameModel game;
  final SystemModel system;
  final FileProvider fileProvider;
  final VoidCallback onGameClosed;

  /// Optional explicit launch error shown inline with a "Back to library"
  /// action (kept optional to preserve `launchGameWithDialog` callers and
  /// `test/game_launch_route_test.py` route contract).
  final String? initialErrorMessage;
  final String? initialErrorDetails;

  /// Optional test hook overriding system Reduce Motion detection.
  final bool? forceReducedMotion;

  const GameLaunchDialog({
    super.key,
    required this.game,
    required this.system,
    required this.fileProvider,
    required this.onGameClosed,
    this.initialErrorMessage,
    this.initialErrorDetails,
    this.forceReducedMotion,
  });

  @override
  State<GameLaunchDialog> createState() => _GameLaunchDialogState();
}

class _GameLaunchDialogState extends State<GameLaunchDialog> {
  late GamepadNavigation _dialogGamepadNav;
  late final FocusNode _focusNode = FocusNode();
  late PhysicalMediaIdentity _mediaIdentity;

  bool _closeCalled = false;
  bool _onGameClosedFired = false;
  bool _cleanupStarted = false;
  String _gameStatus = '';

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_gameStatus.isEmpty) {
      _gameStatus = AppLocale.launchingGame.getString(context);
    }
  }

  @override
  void initState() {
    super.initState();
    _mediaIdentity = _resolveMediaIdentity();
    GameLaunchManager().addListener(_onManagerChanged);

    _dialogGamepadNav = GamepadNavigation(
      onBack: _handleDismissAction,
      onSelectItem: _handleDismissAction,
    );

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _dialogGamepadNav.initialize();
      GamepadNavigationManager.pushLayer(
        'game_launch_dialog',
        modal: true,
        onActivate: () => _dialogGamepadNav.activate(),
        onDeactivate: () => _dialogGamepadNav.deactivate(),
      );
    });
  }

  PhysicalMediaIdentity _resolveMediaIdentity() {
    final systemFolderName =
        (widget.system.folderName == 'all' ||
                    widget.system.folderName == SystemFolderNames.favorites) &&
                widget.game.systemFolderName != null
            ? widget.game.systemFolderName!
            : widget.system.primaryFolderName;
    final systemId =
        ((widget.system.folderName == 'all' ||
                    widget.system.folderName == SystemFolderNames.favorites)
                ? widget.game.systemId
                : null) ??
            widget.system.id ??
            widget.game.systemId ??
            systemFolderName;
    return PhysicalMediaResolver.resolve(
      game: widget.game,
      system: widget.system,
      systemId: systemId,
      systemFolder: systemFolderName,
      fileProvider: widget.fileProvider,
    );
  }

  void _handleDismissAction() {
    if (widget.initialErrorMessage != null &&
        widget.initialErrorMessage!.trim().isNotEmpty) {
      _closeDialog();
      return;
    }
    GameLaunchManager().userDismiss();
  }

  @override
  void dispose() {
    GameLaunchManager().removeListener(_onManagerChanged);
    GamepadNavigationManager.popLayer('game_launch_dialog');
    _dialogGamepadNav.dispose();
    _focusNode.dispose();
    // Route disposal owns final cleanup, including launch failure.
    GameService.clearLaunchPending();
    GameLaunchManager().onDialogDisposed();
    if (!_onGameClosedFired) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => widget.onGameClosed(),
      );
    }
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // Manager listener
  // ---------------------------------------------------------------------------

  void _onManagerChanged() {
    if (!mounted) return;
    final phase = GameLaunchManager().phase;

    if (phase == GameLaunchPhase.closing && !_cleanupStarted) {
      _cleanupStarted = true;
      _performCleanup();
    }

    // A quarantined native end stays on its explanation until acknowledged.
    if (phase == GameLaunchPhase.closed &&
        GameLaunchManager().closeFailureKey == null) {
      _closeDialog();
    }

    if (mounted) {
      setState(() {
        switch (phase) {
          case GameLaunchPhase.launching:
            _gameStatus = AppLocale.launchingGame.getString(context);
            break;
          case GameLaunchPhase.playing:
            // Embedded iOS games cover this route with their native view.
            // Prepare its return label now, before UIKit uncovers Flutter;
            // the native end event still owns cleanup and route removal.
            _gameStatus = (GameLaunchManager().closeRouteImmediately
                    ? AppLocale.closingGame
                    : AppLocale.gameExecuting)
                .getString(context);
            break;
          case GameLaunchPhase.closing:
          case GameLaunchPhase.closed:
            final failure = GameLaunchManager().closeFailureKey;
            _gameStatus = failure == null
                ? AppLocale.closingGame.getString(context)
                : MelonxLaunchFailureLocale.text(
                    Localizations.localeOf(context),
                    failure,
                  );
            break;
          default:
            break;
        }
      });
    }
  }

  // ---------------------------------------------------------------------------
  // Post-game cleanup
  // ---------------------------------------------------------------------------

  Future<void> _performCleanup() async {
    // End game session (saves playtime, unblocks Android native gamepad, clears state).
    await GameService.endGameSession();
    // Signal manager that everything is done → triggers closed phase → _closeDialog.
    GameLaunchManager().completeClose();
  }

  // ---------------------------------------------------------------------------
  // Close
  // ---------------------------------------------------------------------------

  void _closeDialog() {
    if (_closeCalled || !mounted) return;
    final route = ModalRoute.of(context);
    if (route == null) return;
    _closeCalled = true;
    void removeOwnedRoute() {
      if (mounted && route.isActive) {
        LoggerService.instance.i('[GameLaunchDialog] removing finished route at '
            '${DateTime.now().toUtc().toIso8601String()}.');
        _onGameClosedFired = true;
        route.navigator?.removeRoute(route);
        widget.onGameClosed();
      }
    }

    // The native iOS session has already fully returned before it emits its
    // end event. A delayed Dart timer can leave the closing route onscreen
    // until the app is backgrounded and its event loop wakes again.
    if (GameLaunchManager().closeRouteImmediately) {
      scheduleMicrotask(removeOwnedRoute);
    } else {
      Timer(const Duration(seconds: 1), removeOwnedRoute);
    }
  }

  // ---------------------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final failureKey = GameLaunchManager().closeFailureKey;
    final failureMessage = widget.initialErrorMessage ??
        (failureKey == null
            ? null
            : MelonxLaunchFailureLocale.text(
                Localizations.localeOf(context),
                failureKey,
              ));
    final gameTitle =
        widget.game.name.isNotEmpty ? widget.game.name : widget.game.romname;

    return KeyboardListener(
      focusNode: _focusNode,
      autofocus: true,
      onKeyEvent: (KeyEvent event) {
        if (event is KeyDownEvent) {
          final isCloseKey =
              event.logicalKey == LogicalKeyboardKey.enter ||
              event.logicalKey == LogicalKeyboardKey.space ||
              event.logicalKey == LogicalKeyboardKey.keyZ ||
              event.logicalKey == LogicalKeyboardKey.gameButtonA ||
              event.logicalKey == LogicalKeyboardKey.escape ||
              event.logicalKey == LogicalKeyboardKey.backspace ||
              event.logicalKey == LogicalKeyboardKey.keyX ||
              event.logicalKey == LogicalKeyboardKey.gameButtonB;
          if (isCloseKey) _handleDismissAction();
        }
      },
      child: Dialog(
        backgroundColor: Colors.transparent,
        elevation: 0,
        insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 20),
        child: ConsoleLaunchStage(
          identity: _mediaIdentity,
          gameTitle: gameTitle,
          statusText: _gameStatus,
          errorMessage: failureMessage,
          errorDetails: widget.initialErrorDetails,
          onBackToLibrary: failureMessage == null ? null : _handleDismissAction,
          forceReducedMotion: widget.forceReducedMotion,
        ),
      ),
    );
  }
}
