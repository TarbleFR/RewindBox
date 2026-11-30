import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../l10n/wiimmfi_locale.dart';
import '../services/dolphin_internal_v2_service.dart';
import '../services/dolphin_system_files.dart';
import '../services/gamepad/gamepad_navigation_manager.dart';
import '../services/wiimmfi/wiimmfi_catalog.dart';
import '../services/wiimmfi/wiimmfi_service.dart';
import '../utils/gamepad_nav.dart';
import 'confirm_action_dialog.dart';
import 'online_service_widgets.dart';
import 'wiimmfi_dialog_controls.dart';

class WiimmfiPanel extends StatefulWidget {
  const WiimmfiPanel({
    super.key,
    this.gamePath,
    this.onLaunch,
    this.launchPreparation = false,
  });

  final String? gamePath;
  final Future<String?> Function(bool online)? onLaunch;

  /// Opened by a plain launch that would otherwise start offline: the panel
  /// closes itself once the player chose online or offline.
  final bool launchPreparation;

  /// A plain launch found online services enabled and the console prepared,
  /// but this image is not registered. Returns true to launch online (the
  /// image was registered here), false to launch offline (remembered for this
  /// game), or null when the player closed the panel: the launch is cancelled.
  static Future<bool?> prepareLaunch(
    BuildContext context,
    String gamePath,
  ) async {
    bool? choice;
    final route = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => WiimmfiPanel(
        gamePath: gamePath,
        launchPreparation: true,
        onLaunch: (online) async {
          choice = online;
          return null;
        },
      ),
    );
    await Navigator.of(context, rootNavigator: true).push(route);
    await route.completed;
    return choice;
  }

  static Future<void> open(
    BuildContext context, {
    String? gamePath,
    Future<String?> Function(bool online)? onLaunch,
  }) async {
    final route = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => WiimmfiPanel(gamePath: gamePath, onLaunch: onLaunch),
    );
    await Navigator.of(context, rootNavigator: true).push(route);
    await route.completed;
  }

  /// Three facts kept apart: the iPhone's Internet path, the service website
  /// and the steps the Core observed in the game's last online launch.
  static List<String> diagnosticLines(
    Map<String, dynamic> result,
    String Function(String key) t,
  ) {
    final path = result['networkPath'];
    final steps = WiimmfiService.gameSteps(result['gameNetwork']);
    const stepLabels = {
      'networkSettings': 'stepNetworkSettings',
      'dns': 'dns',
      'authentication': 'authentication',
      'profile': 'stepProfile',
      'matchmaking': 'matchmaking',
      'players': 'stepPlayers',
    };
    const stateLabels = {
      'notObserved': 'stateNotObserved',
      'waiting': 'stateWaiting',
      'replyReceived': 'stateReply',
      'failed': 'failed',
    };
    // Why the last launch stayed offline: the usual cause of error 50130.
    const offlineLabels = {
      'offline': 'wiimmfiOfflineServicesOff',
      'offlineNotDeclared': 'wiimmfiOfflineNotDeclared',
      'offlineUndeclaredCopy': 'wiimmfiOfflineCopy',
      'offlineChosen': 'wiimmfiOfflineChosen',
    };
    return [
      '${t('nand')}: ${t(result['nandRecognized'] == true ? 'recognized' : 'nandMissing')}',
      if (result['tlsFilesValid'] case final bool valid)
        t(valid ? 'tlsFilesAccepted' : 'tlsFilesRejected'),
      if (result['bootNand'] == 3) t('identityLoaded'),
      if (result['bootNand'] == -3 || result['bootNand'] == -4)
        t('identityNotLoaded'),
      if (result['supported'] != true) t('engineUnavailable'),
      '',
      t('internetSection'),
      if (path is Map) ...[
        '· ${t(path['status'] == 'satisfied' ? 'reachable' : path['status'] == 'unsatisfied' ? 'failed' : 'unknown')}',
        if (path['ipv4'] case final bool ipv4)
          '· ${t('ipv4')}: ${t(ipv4 ? 'present' : 'absent')}',
      ] else
        '· ${t('unknown')}',
      '',
      t('serviceSection'),
      for (final key in ['dns', 'website'])
        '· ${t(key)}: ${t(result[key]?.toString() ?? 'unknown')}',
      '· TLS: ${t(result['websiteTls']?.toString() ?? 'unknown')}',
      if (result['httpStatus'] != null) '· HTTP ${result['httpStatus']}',
      if (result['checkedAt'] != null) '· ${result['checkedAt']}',
      '',
      t('gameSection'),
      if (offlineLabels[result['lastLaunch']] case final String reason)
        '· ${t(reason)}',
      if (result['offlineNetworkRefusals'] case final int refused
          when refused > 0)
        '· ${t('offlineRefused')}',
      // RewindBox's own patch at the last online launch (Core ABI 8).
      if (result['patchState'] == 3) '· ${t('patchApplied')}',
      if (result['patchState'] case final int state when state < 0)
        '· ${t('patchRefused')}',
      if (WiimmfiService.imageDomain(result['gameNetwork']) ==
          'originalNintendo')
        '· ${t('wiimmfiStagePatch')}',
      if (steps == null)
        '· ${t('stateNotObserved')}'
      else
        for (final entry in steps.entries)
          '· ${t(stepLabels[entry.key]!)}: ${t(stateLabels[entry.value]!)}',
      '',
      t('stepsHelp'),
    ];
  }

  @override
  State<WiimmfiPanel> createState() => _WiimmfiPanelState();
}

class _WiimmfiPanelState extends State<WiimmfiPanel>
    with WidgetsBindingObserver {
  final _scroll = ScrollController();
  final _focus = FocusNode();
  final _itemKeys = <String, GlobalKey>{};
  final _actions = <String, VoidCallback?>{};
  late final String _navigationId;
  late final GamepadNavigation _navigation;
  bool _registered = false;
  bool _layerActive = false;
  bool _busy = false;
  bool _importing = false;
  bool _cancelling = false;
  double? _imageProgress;
  String? _selected = 'console';
  bool _showAdvanced = false;
  bool _showGames = false;
  bool _loading = true;
  int _loadGeneration = 0;
  String _code = '';
  Map<String, dynamic>? _settings;
  Map<String, dynamic>? _status;
  Map<String, dynamic>? _progress;
  Map<String, dynamic>? _identity;
  // RewindBox's own patcher for this image: 'original' when it can patch it.
  String? _patchProbe;
  String? _message;
  bool _messageIsError = false;
  bool _gameStepShown = false;
  Timer? _timer;

  String t(String key) => WiimmfiLocale.text(context, key);
  bool get _nandReady => _status?['nandRecognized'] == true;
  bool get _tlsRejected => _status?['tlsFilesValid'] == false;
  bool get _declared {
    final path = widget.gamePath;
    return path != null && WiimmfiService.declarationFor(_settings, path) != null;
  }

  bool get _preparedByRewindBox {
    final path = widget.gamePath;
    return path != null &&
        WiimmfiService.preparedByRewindBox(
          WiimmfiService.declarationFor(_settings, path),
        );
  }

  bool get _rewindboxCanPatch => _patchProbe == 'original';

  bool get _current => mounted && ModalRoute.of(context)?.isCurrent == true;
  bool get _canCancel =>
      _importing &&
      !_cancelling &&
      WiimmfiService.importPhase.value != 'committing' &&
      WiimmfiService.importPhase.value != 'idle';

  @override
  void initState() {
    super.initState();
    _navigationId = 'wiimmfi_${identityHashCode(this)}';
    _navigation = GamepadNavigation(
      onNavigateUp: () => _move(-1),
      onNavigateDown: () => _move(1),
      onSelectItem: _select,
      onBack: _back,
      allowRepeat: false,
      isTextFieldFocused: () => false,
    );
    WidgetsBinding.instance.addObserver(this);
    WiimmfiService.importPhase.addListener(_phaseChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _navigation.initialize();
      _registered = true;
      GamepadNavigationManager.pushLayer(
        _navigationId,
        modal: true,
        onActivate: () {
          _layerActive = true;
          _refreshNavigation();
        },
        onDeactivate: () {
          _layerActive = false;
          _navigation.deactivate();
        },
      );
    });
    unawaited(_load());
  }

  void _refreshNavigation() {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (_layerActive &&
        _current &&
        (lifecycle == null || lifecycle == AppLifecycleState.resumed) &&
        !(_importing && WiimmfiService.importPhase.value == 'selecting')) {
      _navigation.activate();
      _focus.requestFocus();
    } else {
      _navigation.deactivate();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) =>
      _refreshNavigation();

  void _phaseChanged() {
    if (!mounted) return;
    setState(() {});
    _refreshNavigation();
  }

  @override
  void dispose() {
    _timer?.cancel();
    WiimmfiService.importPhase.removeListener(_phaseChanged);
    WidgetsBinding.instance.removeObserver(this);
    if (_registered) GamepadNavigationManager.popLayer(_navigationId);
    _navigation.dispose();
    _scroll.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _move(int delta) {
    if (!_current) return;
    final enabled = _actions.keys
        .where((key) => _actions[key] != null)
        .toList();
    if (enabled.isEmpty) return;
    final index = enabled.indexOf(_selected ?? '');
    setState(() {
      _selected = enabled[index < 0 ? 0 : (index + delta) % enabled.length];
    });
    _revealSelected();
  }

  void _revealSelected() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final itemContext = _itemKeys[_selected]?.currentContext;
      if (itemContext != null) {
        Scrollable.ensureVisible(
          itemContext,
          alignment: 0.5,
          duration: const Duration(milliseconds: 180),
        );
      }
    });
  }

  /// Console prepared and services enabled, but this image is not registered:
  /// the only missing step, and the one a small screen hides below the fold.
  bool _needsGame(Map<String, dynamic>? settings, Map<String, dynamic>? status) =>
      widget.gamePath != null &&
      settings?['enabled'] == true &&
      status?['supported'] == true &&
      status?['nandRecognized'] == true &&
      status?['tlsFilesValid'] != false &&
      WiimmfiService.declarationFor(settings, widget.gamePath!) == null;

  void _select() {
    if (_current) _actions[_selected]?.call();
  }

  void _back() {
    if (!_current) return;
    if (_busy) {
      if (_canCancel) unawaited(_cancelImport());
      return;
    }
    Navigator.of(context).maybePop();
  }

  Future<void> _load() async {
    final generation = ++_loadGeneration;
    try {
      await DolphinInternalV2Service.ensureLayout();
      final settings = await WiimmfiService.settings();
      final status = await WiimmfiService.status();
      Map<String, dynamic>? identity;
      String? probe;
      if (widget.gamePath != null && status['supported'] == true) {
        try {
          identity = await WiimmfiService.identity(widget.gamePath!);
        } catch (_) {
          // Remains unknown.
        }
        probe = await WiimmfiService.patchProbe(widget.gamePath!);
      }
      if (mounted && generation == _loadGeneration) {
        final showGameStep = !_gameStepShown && _needsGame(settings, status);
        setState(() {
          _settings = settings;
          _status = status;
          _identity = identity;
          _patchProbe = probe;
          if (showGameStep) {
            _gameStepShown = true;
            _selected = probe == 'original' ? 'rewindbox' : 'patch';
          }
        });
        if (showGameStep) _revealSelected();
      }
    } catch (error) {
      if (mounted && generation == _loadGeneration) {
        setState(() {
          _message = _error(error);
          _messageIsError = true;
        });
      }
    } finally {
      if (mounted && generation == _loadGeneration) {
        setState(() => _loading = false);
      }
    }
  }

  String _error(Object error) {
    final key = switch (error) {
      WiimmfiException e => e.code,
      DolphinSystemFilesException e => e.code,
      _ => 'error',
    };
    return WiimmfiLocale.labels(Localizations.localeOf(context))[key] ??
        t('error');
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy || !_current) return;
    setState(() {
      _busy = true;
      _message = null;
      _messageIsError = false;
    });
    try {
      await action();
    } catch (error) {
      if (mounted) {
        setState(() {
          _message = _error(error);
          _messageIsError =
              !(error is WiimmfiException && error.code == 'cancelled');
        });
      }
    } finally {
      await _load();
      if (mounted) {
        setState(() => _busy = false);
        _refreshNavigation();
      }
    }
  }

  Future<bool> _confirm(String key) => ConfirmActionDialog.show(
    context,
    title: 'Wiimmfi',
    body: t(key),
    confirmLabel: t('continue'),
    cancelLabel: t('cancel'),
    icon: Icons.public,
    accentColor: Theme.of(context).colorScheme.primary,
  );

  Future<void> _cancelImport() async {
    if (!_canCancel || !_current) return;
    setState(() => _cancelling = true);
    try {
      await WiimmfiService.cancelImport();
    } catch (error) {
      if (mounted) {
        setState(() {
          _message = _error(error);
          _messageIsError =
              !(error is WiimmfiException && error.code == 'cancelled');
        });
      }
    } finally {
      if (mounted) setState(() => _cancelling = false);
    }
  }

  Future<void> _import() => _run(() async {
    await _importConsole();
  });

  Future<bool> _importConsole() async {
    if (!await _confirm('importHelp') || !mounted) return false;
    setState(() {
      _importing = true;
      _progress = null;
    });
    var polling = false;
    _timer = Timer.periodic(const Duration(milliseconds: 400), (_) async {
      if (polling) return;
      polling = true;
      try {
        final progress = await WiimmfiService.importProgress();
        if (mounted && _importing) setState(() => _progress = progress);
      } catch (_) {
        // The import itself reports errors.
      } finally {
        polling = false;
      }
    });
    try {
      final imported = await WiimmfiService.importBootMii();
      if (imported && mounted) setState(() => _message = t('imported'));
      return imported;
    } finally {
      _timer?.cancel();
      _timer = null;
      if (mounted) setState(() => _importing = false);
      _refreshNavigation();
    }
  }

  /// Registers this image: patched by RewindBox at each online launch
  /// ([rewindbox], an original Mario Kart Wii), or declared by the player as
  /// prepared with the official patcher.
  Future<bool> _declareGame({bool rewindbox = false}) async {
    if (!await _confirm(rewindbox ? 'rewindboxPatchHelp' : 'patchHelp') ||
        !mounted) {
      return false;
    }
    try {
      final register = rewindbox
          ? WiimmfiService.registerRewindBoxPatch
          : WiimmfiService.registerPatchedImage;
      await register(
        widget.gamePath!,
        onProgress: (value) {
          if (mounted) setState(() => _imageProgress = value);
        },
      );
      return true;
    } finally {
      if (mounted) setState(() => _imageProgress = null);
    }
  }

  Future<void> _setOnline(bool value) => _run(() async {
    if (value) {
      if (_status?['supported'] != true) {
        throw const WiimmfiException('engineUnavailable');
      }
      // Like Nextendo's switch, complete the missing preparation first.
      if (!_nandReady && !await _importConsole()) return;
      if (!mounted) return;
      final readiness = await WiimmfiService.status();
      if (readiness['nandRecognized'] != true) {
        throw const WiimmfiException('nandMissing');
      }
      if (readiness['tlsFilesValid'] == false) {
        throw const WiimmfiException('tlsFilesRejected');
      }
      if (widget.gamePath != null &&
          !_declared &&
          !await _declareGame(rewindbox: _rewindboxCanPatch)) {
        return;
      }
    }
    await WiimmfiService.setEnabled(value);
  });

  String _servicesLine(bool enabled, bool supported) {
    if (_loading) return t('servicesChecking');
    if (_settings == null) return _message ?? t('error');
    if (!supported) return t('engineUnavailable');
    if (!_nandReady) return t('servicesPrepareConsole');
    if (_tlsRejected) return t('tlsFilesRejected');
    if (!enabled) return t('servicesOff');
    if (widget.gamePath == null) {
      // Not a connection state: without a registered game every Wii launch
      // stays offline, however ready the console looks.
      final games = WiimmfiService.registeredGames(_settings);
      return games == 0
          ? t('servicesNoGame')
          : t('servicesConsolePrepared').replaceFirst('{count}', '$games');
    }
    if (widget.gamePath != null && !_declared) return t('servicesPrepareGame');
    return t('servicesPrepared');
  }

  Future<void> _open(String url) async {
    // The system browser owns input while the app is inactive. An in-app
    // browser's Future ends at first load rather than at dismissal.
    if (!await launchUrl(
          Uri.parse(url),
          mode: LaunchMode.externalApplication,
        ) &&
        mounted) {
      setState(() {
        _message = t('error');
        _messageIsError = true;
      });
    }
  }

  Future<void> _launch(bool online) async {
    var chosen = false;
    await _run(() async {
      if (widget.launchPreparation && !online) {
        try {
          await WiimmfiService.rememberOffline(widget.gamePath!);
        } catch (_) {
          // The question is only asked again at the next plain launch.
        }
      }
      final message = await widget.onLaunch!(online);
      if (message == null) {
        chosen = true;
      } else if (mounted) {
        setState(() => _message = message);
      }
    });
    // The pending launch continues with this choice.
    if (chosen && widget.launchPreparation && mounted) {
      Navigator.of(context).pop();
    }
  }

  /// Registers the prepared image. A plain launch waiting for this answer
  /// then continues online without a second question.
  Future<void> _declare({bool rewindbox = false}) async {
    var declared = false;
    await _run(() async {
      declared = await _declareGame(rewindbox: rewindbox);
    });
    if (declared && widget.launchPreparation && mounted && _declared) {
      await _launch(true);
    }
  }

  Future<void> _showMessage(String title, String message) => showWiimmfiMessage(
    context,
    title: title,
    message: message,
    closeLabel: t('close'),
  );

  Future<void> _diagnose() => _run(() async {
    final result = await WiimmfiService.diagnose(refresh: true);
    if (!mounted) return;
    await _showMessage(
      t('diagnose'),
      WiimmfiPanel.diagnosticLines(result, t).join('\n'),
    );
  });

  Future<void> _exportDiagnostic() => _run(() async {
    final status = await WiimmfiService.diagnosticSnapshot();
    if (!mounted) return;
    final data = WiimmfiService.diagnosticReport(status, enteredCode: _code);
    final renderBox = context.findRenderObject() as RenderBox?;
    const name = 'rewindbox-wiimmfi-diagnostic.json';
    await SharePlus.instance.share(
      ShareParams(
        files: [
          XFile.fromData(
            Uint8List.fromList(
              utf8.encode(const JsonEncoder.withIndent('  ').convert(data)),
            ),
            mimeType: 'application/json',
          ),
        ],
        fileNameOverrides: const [name],
        sharePositionOrigin: renderBox == null || !renderBox.hasSize
            ? null
            : renderBox.localToGlobal(Offset.zero) & renderBox.size,
      ),
    );
  });

  Future<void> _prepareGameHelp() => _run(() async {
    if (await _confirm('prepareGameHelp') && mounted) {
      await _open('https://wiimmfi.de/patcher/iso');
    }
  });

  Future<void> _lookupCode() => _run(() async {
    final code = await editWiimmfiErrorCode(
      context,
      initialCode: _code,
      title: t('code'),
      confirmLabel: t('lookup'),
      cancelLabel: t('cancel'),
    );
    if (!mounted || code == null) return;
    setState(() {
      _code = code;
      _message = '$code: ${t(WiimmfiLocale.errorKey(code))}';
    });
    await _open('https://wiimmfi.de/error?e=$code');
  });

  Widget _control(
    String id,
    VoidCallback? action,
    Widget Function(VoidCallback? callback) build, {
    bool allowWhileBusy = false,
  }) {
    final callback = !_busy || allowWhileBusy ? action : null;
    _actions[id] = callback;
    return Builder(
      builder: (context) {
        final selected = _selected == id && callback != null;
        return Semantics(
          key: _itemKeys.putIfAbsent(id, () => GlobalKey()),
          selected: selected,
          child: Material(
            color: selected
                ? Theme.of(context).colorScheme.primaryContainer
                : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
            child: build(
              callback == null
                  ? null
                  : () {
                      if (!_current) return;
                      setState(() => _selected = id);
                      callback();
                    },
            ),
          ),
        );
      },
    );
  }

  Widget _button(
    String id,
    String label,
    IconData icon,
    VoidCallback? action, {
    bool allowWhileBusy = false,
    Widget? trailing,
    String? subtitle,
  }) => _control(
    id,
    action,
    (callback) => ListTile(
      contentPadding: EdgeInsets.zero,
      selected: _selected == id && callback != null,
      leading: Icon(icon),
      title: Text(label),
      subtitle: subtitle == null ? null : Text(subtitle),
      trailing: trailing,
      enabled: callback != null,
      onTap: callback,
    ),
    allowWhileBusy: allowWhileBusy,
  );

  @override
  Widget build(BuildContext context) {
    final enabled = _settings?['enabled'] == true;
    final supported = _status?['supported'] == true;
    final declared = _declared;
    _actions.clear();
    final controls = <Widget>[
      if (_needsGame(_settings, _status))
        DecoratedBox(
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.errorContainer,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Text(
              t('launchNeedsGame'),
              key: const ValueKey('wiimmfi-needs-game'),
              style: TextStyle(
                color: Theme.of(context).colorScheme.onErrorContainer,
              ),
            ),
          ),
        )
      else
        Text(t('simpleIntro')),
      const SizedBox(height: 12),
      if (_loading && _message == null)
        const Center(child: CircularProgressIndicator()),
      _control(
        'console',
        supported ? _import : null,
        (callback) => OnlineServiceIdentitySection(
          actionKey: const ValueKey('wiimmfi-console'),
          actionLabel: t(_nandReady ? 'changeConsole' : 'prepareConsole'),
          actionIcon: Icons.download_for_offline_outlined,
          onAction: callback,
          identityTitle: _nandReady ? t('consolePrepared') : null,
          identitySubtitle: _nandReady ? t('consolePreparedDetail') : null,
          identityIcon: Icons.videogame_asset,
        ),
      ),
      _control(
        'enabled',
        supported || enabled ? () => _setOnline(!enabled) : null,
        (callback) => OnlineServicesSwitch(
          key: const ValueKey('wiimmfi-online-services'),
          title: t('onlineServices'),
          status: _servicesLine(enabled, supported),
          value: enabled,
          checking: _loading,
          problem:
              enabled &&
              (!supported ||
                  !_nandReady ||
                  _tlsRejected ||
                  (widget.gamePath != null && !declared) ||
                  (widget.gamePath == null &&
                      WiimmfiService.registeredGames(_settings) == 0)),
          onChanged: callback == null ? null : (_) => callback(),
        ),
      ),
      if (_importing) ...[
        LinearProgressIndicator(
          value: _progress?['percent'] == null
              ? null
              : ((_progress!['percent'] as num).toDouble() / 100).clamp(0, 1),
        ),
        Text(
          '${t(_progress?['phase']?.toString() ?? 'importNand')}${_progress?['percent'] == null ? '' : ' · ${_progress!['percent']}%'}',
        ),
        _button(
          'cancel',
          t('cancel'),
          Icons.cancel_outlined,
          _canCancel ? () => unawaited(_cancelImport()) : null,
          allowWhileBusy: true,
        ),
      ],
      if (widget.gamePath != null) ...[
        const SizedBox(height: 8),
        if (_imageProgress case final double value) ...[
          LinearProgressIndicator(value: value, semanticsLabel: t('gameSetup')),
          Text('${t('gameSetup')} · ${(value * 100).round()}%'),
        ],
        // An original Mario Kart Wii: RewindBox patches it itself at each
        // online launch, so nothing is declared and no computer is needed.
        if (!declared && _rewindboxCanPatch)
          _button(
            'rewindbox',
            t('rewindboxPatch'),
            Icons.auto_fix_high,
            supported ? () => unawaited(_declare(rewindbox: true)) : null,
            subtitle: t('rewindboxPatchSubtitle'),
          ),
        if ((declared
                ? null
                : const {
                    'wiimmfi': 'patchAlreadyWiimmfi',
                    'modified': 'patchModified',
                    'unsupported': 'patchUnsupported',
                  }[_patchProbe])
            case final String key)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Text(t(key), key: const ValueKey('wiimmfi-patch-probe')),
          ),
        if (!declared && !_rewindboxCanPatch)
          _button(
            'patcher',
            t('officialPatcher'),
            Icons.open_in_new,
            _prepareGameHelp,
          ),
        if (declared)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.check_circle_outline),
            title: Text(t('gamePrepared')),
            subtitle: Text(
              t(_preparedByRewindBox ? 'rewindboxPrepared' : 'declared'),
            ),
          )
        else if (!_rewindboxCanPatch)
          _button(
            'patch',
            t('patch'),
            Icons.verified_user_outlined,
            supported ? () => unawaited(_declare()) : null,
            subtitle: t('gameSetup'),
          ),
        _button(
          'launch',
          t('launch'),
          Icons.public,
          supported &&
                  enabled &&
                  declared &&
                  _nandReady &&
                  !_tlsRejected &&
                  widget.onLaunch != null
              ? () => unawaited(_launch(true))
              : null,
        ),
        _button(
          'offline',
          t('offline'),
          Icons.videogame_asset,
          (supported || (_status?['abi'] is int && _status!['abi'] >= 4)) &&
                  widget.onLaunch != null
              ? () => unawaited(_launch(false))
              : null,
        ),
      ],
      const SizedBox(height: 8),
      _button(
        'games',
        t('games'),
        Icons.sports_esports,
        () => setState(() => _showGames = !_showGames),
        trailing: Icon(_showGames ? Icons.expand_less : Icons.expand_more),
      ),
      if (_showGames) ...[
        Text(t('catalogHelp')),
        for (final (index, game) in WiimmfiCatalog.candidates.indexed)
          _button(
            'candidate-$index',
            game.name,
            Icons.videogame_asset,
            () => _run(() => _showMessage(game.name, t('catalogHelp'))),
            subtitle: t('notTested'),
          ),
      ],
      _button(
        'advanced',
        t('advanced'),
        Icons.tune,
        () => setState(() => _showAdvanced = !_showAdvanced),
        trailing: Icon(_showAdvanced ? Icons.expand_less : Icons.expand_more),
      ),
      if (_showAdvanced) ...[
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.memory),
          title: Text(t('nand')),
          subtitle: Text(t(_nandReady ? 'recognized' : 'nandMissing')),
        ),
        if (_identity != null)
          Text(
            '${_identity!['gameId']} · ${_identity!['region']} · r${_identity!['revision']}',
          ),
        if (declared) ...[
          Text(t(_preparedByRewindBox ? 'rewindboxPrepared' : 'declared')),
          if (_preparedByRewindBox || _rewindboxCanPatch)
            _button(
              'rewindbox',
              t('rewindboxPatch'),
              Icons.auto_fix_high,
              supported && _rewindboxCanPatch
                  ? () => unawaited(_declare(rewindbox: true))
                  : null,
            )
          else
            _button(
              'patch',
              t('patch'),
              Icons.verified_user_outlined,
              supported ? () => unawaited(_declare()) : null,
            ),
        ],
        _button(
          'diagnose',
          t('diagnose'),
          Icons.network_check,
          enabled ? _diagnose : null,
        ),
        _button(
          'exportDiagnostic',
          t('exportDiagnostic'),
          Icons.ios_share,
          _exportDiagnostic,
        ),
        _button(
          'code',
          _code.isEmpty ? t('code') : '${t('code')}: $_code',
          Icons.pin,
          _lookupCode,
        ),
        _button(
          'officialStats',
          t('officialStats'),
          Icons.query_stats,
          () => _run(() => _open('https://wiimmfi.de/stat')),
        ),
        _button(
          'documentation',
          t('documentation'),
          Icons.help_outline,
          () => _run(() => _open('https://wiimmfi.de/patcher')),
        ),
        _button(
          'clear',
          t('clear'),
          Icons.settings_backup_restore,
          () => _run(() async {
            if (await _confirm('clearHelp') && mounted) {
              await WiimmfiService.clear();
            }
          }),
        ),
      ],
      if (_busy && !_importing) const LinearProgressIndicator(),
      if (_message != null)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            _message!,
            style: _messageIsError
                ? TextStyle(color: Theme.of(context).colorScheme.error)
                : null,
          ),
        ),
    ];
    final close = _control(
      'close',
      _back,
      (callback) => TextButton(onPressed: callback, child: Text(t('close'))),
    );
    final available = _actions.keys.where((id) => _actions[id] != null);
    if (_settings != null && _actions[_selected] == null) {
      _selected = available.firstOrNull;
    }
    return PopScope(
      canPop: !_busy,
      child: Focus(
        focusNode: _focus,
        autofocus: true,
        onKeyEvent: (_, _) =>
            _current ? KeyEventResult.handled : KeyEventResult.ignored,
        child: ExcludeFocus(
          child: AlertDialog(
            title: const Text('Wiimmfi'),
            content: SizedBox(
              width: 480,
              child: Scrollbar(
                controller: _scroll,
                thumbVisibility: true,
                child: SingleChildScrollView(
                  controller: _scroll,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: controls,
                  ),
                ),
              ),
            ),
            actions: [close],
          ),
        ),
      ),
    );
  }
}
