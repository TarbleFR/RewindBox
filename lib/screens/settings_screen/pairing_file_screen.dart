import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:stikjit_bridge/stikjit_bridge.dart';

import '../../l10n/pairing_file_locale.dart';
import '../../services/audio_policy_service.dart';
import '../../services/pairing_file_service.dart';
import '../../widgets/custom_notification.dart';
import '../libretro/libretro_skin_manager_screen.dart';

/// Settings › Tools › "Pairing File".
///
/// Manages this iPhone's private Remote Pairing file used exclusively by
/// RewindBox (`Application Support/StikJIT/pairing.mobiledevicepairing`).
/// On iOS 27+, creates and installs it automatically on-device via Settings.
/// Strictly NO export or share action exists anywhere on this screen.
class PairingFileScreen extends StatefulWidget {
  const PairingFileScreen({
    super.key,
    this.autoStartOnDevicePairing = false,
  });

  final bool autoStartOnDevicePairing;

  @override
  State<PairingFileScreen> createState() => _PairingFileScreenState();
}

/// High-visibility controller focus ring that scrolls the focused item into
/// view (matches RewindBoxCenterScreen).
class _PairingFocusBox extends StatefulWidget {
  const _PairingFocusBox({required this.child, this.radius = 22});

  final Widget child;
  final double radius;

  @override
  State<_PairingFocusBox> createState() => _PairingFocusBoxState();
}

class _PairingFocusBoxState extends State<_PairingFocusBox> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (focused) {
        if (!mounted || focused == _focused) return;
        setState(() => _focused = focused);
        if (focused) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            Scrollable.ensureVisible(
              context,
              alignment: 0.5,
              duration: const Duration(milliseconds: 140),
            );
          });
        }
      },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 120),
        padding: const EdgeInsets.all(2),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(widget.radius),
          color: _focused ? primary.withValues(alpha: 0.14) : Colors.transparent,
          border: Border.all(
            color: _focused ? primary : Colors.transparent,
            width: 2.5,
          ),
        ),
        child: widget.child,
      ),
    );
  }
}

class _PairingFileScreenState extends State<PairingFileScreen>
    with LibretroPageNavigation<PairingFileScreen> {
  StreamSubscription<OnDevicePairingEvent>? _pairingSub;

  bool _loaded = false;
  bool _hasPairingFile = false;
  bool _importing = false;
  bool _testingVpn = false;
  bool? _vpnReachable;

  OnDevicePairingCapabilities _capabilities = const OnDevicePairingCapabilities(
    supported: false,
    iosMajorVersion: 0,
    iosVersion: '',
    ffiBundled: false,
    active: false,
  );

  String _phase = 'idle';
  String? _pin;
  String? _errorMessage;

  bool get _isPairingActive =>
      _phase == 'preparing' ||
      _phase == 'waitingForSettings' ||
      _phase == 'pinReady' ||
      _phase == 'completing';

  String _t(String key) => PairingFileLocale.get(context, key);

  @override
  void initState() {
    super.initState();
    _pairingSub = StikjitBridge.onDevicePairingEvents.listen(_onPairingEvent);
    unawaited(_load());
  }

  @override
  void dispose() {
    unawaited(_pairingSub?.cancel());
    if (_isPairingActive) {
      unawaited(
        StikjitBridge.cancelOnDevicePairing().whenComplete(
          () => AudioPolicyService().restoreAfterOnDevicePairing(),
        ),
      );
    }
    super.dispose();
  }

  Future<void> _load() async {
    var hasFile = false;
    try {
      hasFile = await PairingFileService.hasStoredPairingFile();
    } catch (_) {
      hasFile = false;
    }
    final capabilities = defaultTargetPlatform == TargetPlatform.iOS
        ? await StikjitBridge.getOnDevicePairingCapabilities()
        : const OnDevicePairingCapabilities(
            supported: false,
            iosMajorVersion: 0,
            iosVersion: '',
            ffiBundled: false,
            active: false,
          );
    if (!mounted) return;
    setState(() {
      _hasPairingFile = hasFile;
      _capabilities = capabilities;
      _loaded = true;
    });
    if (widget.autoStartOnDevicePairing &&
        capabilities.supported &&
        !_isPairingActive) {
      unawaited(_startOnDevicePairing());
    }
  }

  Future<void> _refreshStatus() async {
    final hasFile = await PairingFileService.hasStoredPairingFile();
    if (!mounted) return;
    setState(() => _hasPairingFile = hasFile);
  }

  Future<void> _onPairingEvent(OnDevicePairingEvent event) async {
    if (!mounted) return;
    if (event.phase == 'completed') {
      unawaited(AudioPolicyService().restoreAfterOnDevicePairing());
      final verified = await PairingFileService.hasStoredPairingFile();
      if (!mounted) return;
      setState(() {
        _phase = 'completed';
        _pin = null;
        _errorMessage = null;
        _hasPairingFile = verified || event.installed;
      });
      AppNotification.showNotification(
        context,
        _t(PairingFileLocale.createdAndInstalled),
        type: NotificationType.success,
      );
      return;
    }
    if (event.phase == 'cancelled') {
      unawaited(AudioPolicyService().restoreAfterOnDevicePairing());
      setState(() {
        _phase = 'cancelled';
        _pin = null;
        _errorMessage = null;
      });
      return;
    }
    if (event.phase == 'failed') {
      unawaited(AudioPolicyService().restoreAfterOnDevicePairing());
      setState(() {
        _phase = 'failed';
        _pin = null;
        _errorMessage = event.errorMessage;
      });
      return;
    }
    setState(() {
      _phase = event.phase;
      if (event.pin != null && event.pin!.isNotEmpty) {
        _pin = event.pin;
      }
      _errorMessage = null;
    });
  }

  Future<void> _startOnDevicePairing() async {
    if (_isPairingActive || !_capabilities.supported) return;
    setState(() {
      _phase = 'preparing';
      _pin = null;
      _errorMessage = null;
    });
    try {
      await StikjitBridge.startOnDevicePairing(
        hostName: 'RewindBox',
        localizedPinTitle: _t(PairingFileLocale.title),
        localizedPinBody: _t(PairingFileLocale.pinNotificationBody),
        localizedDoneTitle: _t(PairingFileLocale.title),
        localizedDoneBody: _t(PairingFileLocale.doneNotificationBody),
        localizedLiveSubtitle: _t(PairingFileLocale.stepPreparing),
      );
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _phase = 'failed';
        _errorMessage = error.toString();
      });
    }
  }

  Future<void> _cancelOnDevicePairing() async {
    await StikjitBridge.cancelOnDevicePairing();
    unawaited(AudioPolicyService().restoreAfterOnDevicePairing());
    if (!mounted) return;
    setState(() {
      _phase = 'cancelled';
      _pin = null;
    });
  }

  Future<void> _testLocalDevVpn() async {
    if (_testingVpn) return;
    setState(() => _testingVpn = true);
    try {
      await StikjitBridge.probeLocalDevVpnRoute();
      if (!mounted) return;
      setState(() => _vpnReachable = true);
      AppNotification.showNotification(
        context,
        _t(PairingFileLocale.localDevVpnReachable),
        type: NotificationType.success,
      );
    } catch (_) {
      if (!mounted) return;
      setState(() => _vpnReachable = false);
      AppNotification.showNotification(
        context,
        _t(PairingFileLocale.localDevVpnUnreachable),
        type: NotificationType.info,
      );
    } finally {
      if (mounted) setState(() => _testingVpn = false);
    }
  }

  Future<void> _importManualFile() async {
    if (_importing || _isPairingActive) return;
    setState(() => _importing = true);
    try {
      final result = await PairingFileService.importFromPicker(
        dialogTitle: _t(PairingFileLocale.pickerTitle),
      );
      if (!mounted || result == null) return;
      await _refreshStatus();
      if (!mounted) return;
      AppNotification.showNotification(
        context,
        _t(
          result.replacedExisting
              ? PairingFileLocale.replaced
              : PairingFileLocale.imported,
        ),
        type: NotificationType.success,
      );
    } on PairingFileException catch (error) {
      if (!mounted) return;
      AppNotification.showNotification(
        context,
        _localizedPairingError(error.error),
        type: NotificationType.error,
      );
    } catch (_) {
      if (!mounted) return;
      AppNotification.showNotification(
        context,
        _t(PairingFileLocale.importFailed),
        type: NotificationType.error,
      );
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  String _localizedPairingError(PairingFileError error) {
    switch (error) {
      case PairingFileError.invalidExtension:
        return _t(PairingFileLocale.invalidExtension);
      case PairingFileError.invalidFile:
        return _t(PairingFileLocale.invalidFile);
      case PairingFileError.remotePairingRequired:
        return _t(PairingFileLocale.remotePairingRequired);
      case PairingFileError.unreadable:
        return _t(PairingFileLocale.importFailed);
    }
  }

  Widget _card(BuildContext context, Widget child) {
    final theme = Theme.of(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(
          color: theme.colorScheme.outline.withValues(alpha: 0.18),
        ),
      ),
      child: child,
    );
  }

  Widget _buildStatusCard(BuildContext context) {
    final theme = Theme.of(context);
    final statusColor = _hasPairingFile ? Colors.greenAccent : Colors.orangeAccent;
    return _card(
      context,
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                _hasPairingFile
                    ? Symbols.verified_rounded
                    : Symbols.warning_rounded,
                color: statusColor,
                size: 28,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _hasPairingFile
                          ? _t(PairingFileLocale.statusInstalled)
                          : _t(PairingFileLocale.statusMissing),
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _t(PairingFileLocale.privateOnlyNote),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurface.withValues(alpha: 0.72),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _PairingFocusBox(
                radius: 24,
                child: OutlinedButton.icon(
                  onPressed: _testingVpn ? null : _testLocalDevVpn,
                  icon: _testingVpn
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Symbols.vpn_lock_rounded),
                  label: Text(_t(PairingFileLocale.testLocalDevVpnAction)),
                ),
              ),
              if (_vpnReachable != null)
                Chip(
                  avatar: Icon(
                    _vpnReachable!
                        ? Symbols.check_circle_rounded
                        : Symbols.error_rounded,
                    size: 18,
                    color: _vpnReachable!
                        ? Colors.greenAccent
                        : Colors.orangeAccent,
                  ),
                  label: Text(
                    _vpnReachable!
                        ? _t(PairingFileLocale.localDevVpnReachable)
                        : _t(PairingFileLocale.localDevVpnUnreachable),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildOnDeviceCard(BuildContext context) {
    final theme = Theme.of(context);
    if (!_capabilities.supported) {
      return _card(
        context,
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              Symbols.info_rounded,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                _t(PairingFileLocale.ios27RequiredNote),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.8),
                ),
              ),
            ),
          ],
        ),
      );
    }

    return _card(
      context,
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            _hasPairingFile
                ? _t(PairingFileLocale.renewOnDeviceAction)
                : _t(PairingFileLocale.createOnDeviceAction),
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            _t(PairingFileLocale.createOnDeviceSubtitle),
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurface.withValues(alpha: 0.72),
            ),
          ),
          const SizedBox(height: 14),
          if (_isPairingActive) ...[
            if (_phase == 'preparing')
              Text(_t(PairingFileLocale.stepPreparing)),
            if (_phase == 'waitingForSettings')
              Text(_t(PairingFileLocale.stepWaitingForSettings)),
            if (_phase == 'completing')
              Text(_t(PairingFileLocale.stepCompleting)),
            if (_pin != null) ...[
              Text(_t(PairingFileLocale.stepPinReady)),
              const SizedBox(height: 10),
              Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 24,
                    vertical: 14,
                  ),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.primary.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: theme.colorScheme.primary,
                      width: 2,
                    ),
                  ),
                  child: Text(
                    _pin!,
                    style: theme.textTheme.headlineMedium?.copyWith(
                      fontWeight: FontWeight.w800,
                      letterSpacing: 8,
                    ),
                  ),
                ),
              ),
            ],
            const SizedBox(height: 14),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              children: [
                _PairingFocusBox(
                  radius: 24,
                  child: FilledButton.icon(
                    onPressed: StikjitBridge.openSystemSettings,
                    icon: const Icon(Symbols.settings_rounded),
                    label: Text(_t(PairingFileLocale.openSettingsAction)),
                  ),
                ),
                _PairingFocusBox(
                  radius: 24,
                  child: OutlinedButton.icon(
                    onPressed: _cancelOnDevicePairing,
                    icon: const Icon(Symbols.close_rounded),
                    label: Text(_t(PairingFileLocale.cancelAction)),
                  ),
                ),
              ],
            ),
          ] else ...[
            if (_phase == 'completed') ...[
              Text(
                _t(PairingFileLocale.createdAndInstalled),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: Colors.greenAccent,
                ),
              ),
              const SizedBox(height: 10),
            ],
            if (_phase == 'cancelled') ...[
              Text(
                _t(PairingFileLocale.cancelled),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.72),
                ),
              ),
              const SizedBox(height: 10),
            ],
            if (_phase == 'failed' && _errorMessage != null) ...[
              Text(
                _errorMessage!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
              const SizedBox(height: 10),
            ],
            _PairingFocusBox(
              radius: 24,
              child: FilledButton.icon(
                onPressed: _startOnDevicePairing,
                icon: const Icon(Symbols.phonelink_setup_rounded),
                label: Text(
                  _phase == 'failed'
                      ? _t(PairingFileLocale.retryAction)
                      : (_hasPairingFile
                            ? _t(PairingFileLocale.renewOnDeviceAction)
                            : _t(PairingFileLocale.createOnDeviceAction)),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildManualImportCard(BuildContext context) {
    final theme = Theme.of(context);
    return _card(
      context,
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            _t(PairingFileLocale.manualImportSection),
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            _t(PairingFileLocale.troubleshootingExpiredNote),
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurface.withValues(alpha: 0.72),
            ),
          ),
          const SizedBox(height: 14),
          _PairingFocusBox(
            radius: 24,
            child: OutlinedButton.icon(
              onPressed: (_importing || _isPairingActive)
                  ? null
                  : _importManualFile,
              icon: _importing
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Icon(
                      _hasPairingFile
                          ? Symbols.change_circle_rounded
                          : Symbols.upload_file_rounded,
                    ),
              label: Text(
                _hasPairingFile
                    ? _t(PairingFileLocale.replaceAction)
                    : _t(PairingFileLocale.importAction),
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return libretroPage(
      Scaffold(
        appBar: AppBar(
          leading: (ModalRoute.of(context)?.impliesAppBarDismissal ?? false)
              ? const ExcludeFocus(child: BackButton())
              : null,
          title: Text(_t(PairingFileLocale.title)),
        ),
        body: !_loaded
            ? const Center(child: CircularProgressIndicator())
            : SingleChildScrollView(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _t(PairingFileLocale.screenSubtitle),
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: Theme.of(context).colorScheme.onSurface.withValues(
                          alpha: 0.76,
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),
                    _buildStatusCard(context),
                    const SizedBox(height: 14),
                    _buildOnDeviceCard(context),
                    const SizedBox(height: 14),
                    _buildManualImportCard(context),
                  ],
                ),
              ),
      ),
    );
  }
}
