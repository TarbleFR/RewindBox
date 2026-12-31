import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';

import '../l10n/hinoki_locale.dart';
import '../screens/hinoki/hinoki_settings_screen.dart';
import '../services/hinoki_internal_service.dart';

/// Import button of the PS Vita playlist for the embedded Hinoki engine.
class HinokiInternalPlaylistActions extends StatefulWidget {
  const HinokiInternalPlaylistActions({
    super.key,
    required this.onLibraryChanged,
    this.onInteractionChanged,
    this.embedded = false,
  });

  final Future<void> Function() onLibraryChanged;
  final ValueChanged<bool>? onInteractionChanged;
  final bool embedded;

  @override
  State<HinokiInternalPlaylistActions> createState() =>
      _HinokiInternalPlaylistActionsState();
}

class _HinokiInternalPlaylistActionsState
    extends State<HinokiInternalPlaylistActions> {
  bool _busy = false;

  String _t(String key) => HinokiLocale.text(context, key);
  String _tf(String key, Map<String, Object?> values) =>
      HinokiLocale.textf(context, key, values);

  void _notice(String msg, {Duration duration = const Duration(seconds: 4)}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: duration),
    );
  }

  Future<void> _selected(String action) async {
    if (_busy) return;
    setState(() => _busy = true);
    widget.onInteractionChanged?.call(true);
    try {
      if (action == 'firmware') {
        final res = await HinokiInternalService.installFirmware();
        if (res != null) {
          if (res.ok) {
            final hasFonts = await HinokiInternalService.fontPackageInstalled();
            _notice(
              _t(hasFonts ? 'firmwareInstalled' : 'firmwareFontsMissing'),
              duration: hasFonts
                  ? const Duration(seconds: 4)
                  : const Duration(seconds: 7),
            );
          } else {
            _notice(_tf('failed', {'reason': res.message}));
          }
        }
      } else if (action == 'games') {
        final results = await HinokiInternalService.importGames();
        if (results != null && results.isNotEmpty) {
          final okCount = results.where((r) => r.ok).length;
          if (okCount > 0) await widget.onLibraryChanged();
          final hasVitamin = results.any(
            (r) => !r.ok && r.message == HinokiInternalService.vitaminDumpErrorCode,
          );
          if (okCount > 0) {
            _notice(_tf('imported', {'count': okCount}));
          } else if (!hasVitamin) {
            _notice(_tf('failed', {'reason': results.first.message}));
          }
          if (hasVitamin && mounted) {
            await showDialog<void>(
              context: context,
              builder: (dialogContext) => AlertDialog(
                title: Text(_t('vitaminDumpTitle')),
                content: Text(_t('vitaminDumpUnsupported')),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.of(dialogContext).pop(),
                    child: Text(_t('ok')),
                  ),
                ],
              ),
            );
          }
        }
      } else if (action == 'settings') {
        await HinokiSettingsScreen.open(context);
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        widget.onInteractionChanged?.call(false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (defaultTargetPlatform != TargetPlatform.iOS) {
      return const SizedBox.shrink();
    }
    final scheme = Theme.of(context).colorScheme;
    final button = SizedBox(
      width: 36.r,
      height: 36.r,
      child: PopupMenuButton<String>(
        key: const ValueKey('hinoki-internal-import-menu'),
        tooltip: _t('importMenu'),
        enabled: !_busy,
        padding: EdgeInsets.zero,
        onOpened: () => widget.onInteractionChanged?.call(true),
        onCanceled: () => widget.onInteractionChanged?.call(false),
        onSelected: _selected,
        icon: _busy
            ? SizedBox(
                width: 18.r,
                height: 18.r,
                child: const CircularProgressIndicator(strokeWidth: 2),
              )
            : Icon(
                Icons.file_upload_outlined,
                size: 18.r,
                color: widget.embedded ? scheme.onSurface : scheme.onTertiaryFixed,
              ),
        itemBuilder: (context) => [
          PopupMenuItem(
            key: const ValueKey('hinoki-import-firmware'),
            value: 'firmware',
            child: Text(_t('importFirmware')),
          ),
          PopupMenuItem(
            key: const ValueKey('hinoki-import-games'),
            value: 'games',
            child: Text(_t('importGames')),
          ),
          PopupMenuItem(
            key: const ValueKey('hinoki-global-settings'),
            value: 'settings',
            child: Text(_t('globalSettings')),
          ),
        ],
      ),
    );
    if (widget.embedded) return button;
    return Material(
      color: scheme.tertiaryFixedDim,
      shape: const CircleBorder(),
      child: button,
    );
  }
}
