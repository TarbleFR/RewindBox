import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:hinoki_internal_bridge/hinoki_internal_bridge.dart';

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

  String _formatFailureReason(String raw) {
    if (raw.startsWith('UNSUPPORTED_FILE:')) {
      return _tf('unsupportedFile', {
        'file': raw.substring('UNSUPPORTED_FILE:'.length),
      });
    }
    if (raw.startsWith(HinokiInternalService.licenseRequiredPrefix)) {
      return _t('pkgLicenseTitle');
    }
    return raw;
  }

  Future<void> _showVitaminBlockedDialog() async {
    if (!mounted) return;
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

  Future<String?> _promptPasteZrif() async {
    if (!mounted) return null;
    final controller = TextEditingController();
    try {
      return await showDialog<String>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(_t('importLicensePaste')),
          content: TextField(
            controller: controller,
            minLines: 2,
            maxLines: 5,
            autofocus: true,
            decoration: InputDecoration(
              hintText: _t('pasteZrifHint'),
              border: const OutlineInputBorder(),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text(_t('cancel')),
            ),
            TextButton(
              onPressed: () =>
                  Navigator.of(dialogContext).pop(controller.text.trim()),
              child: Text(_t('installAction')),
            ),
          ],
        ),
      );
    } finally {
      controller.dispose();
    }
  }

  Future<HinokiPkgLicenseResolution?> _promptLicenseForPkg(
    HinokiPkgLicenseRequest req,
  ) async {
    if (!mounted) return null;
    final controller = TextEditingController();
    try {
      final choice = await showDialog<String>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(_t('pkgLicenseTitle')),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _tf('pkgLicensePrompt', {
                    'file': req.fileName,
                    'id': req.displayId.isNotEmpty ? req.displayId : 'PS Vita',
                  }),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: controller,
                  minLines: 2,
                  maxLines: 4,
                  decoration: InputDecoration(
                    hintText: _t('pasteZrifHint'),
                    border: const OutlineInputBorder(),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop('skip'),
              child: Text(_t('skipAction')),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop('files'),
              child: Text(_t('importLicenseFiles')),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop('zrif'),
              child: Text(_t('installAction')),
            ),
          ],
        ),
      );
      if (choice == 'zrif') {
        final key = controller.text.trim();
        if (key.isEmpty) return null;
        return HinokiPkgLicenseResolution.zrif(key);
      }
      if (choice == 'files') {
        final licResults = await HinokiInternalService.importLicenses();
        if (licResults != null && licResults.any((r) => r.ok)) {
          return const HinokiPkgLicenseResolution.importedFiles();
        }
      }
      return null;
    } finally {
      controller.dispose();
    }
  }

  Future<void> _handleLicenseImportFlow() async {
    if (!mounted) return;
    final mode = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(_t('importLicenseTitle')),
        content: Text(_t('importLicenseBody')),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(_t('cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop('paste'),
            child: Text(_t('importLicensePaste')),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop('files'),
            child: Text(_t('importLicenseFiles')),
          ),
        ],
      ),
    );
    if (mode == 'files') {
      final results = await HinokiInternalService.importLicenses();
      if (results != null && results.isNotEmpty) {
        await _reportImportResults(results, refreshLibrary: false);
      }
    } else if (mode == 'paste') {
      final pasted = await _promptPasteZrif();
      if (pasted != null && pasted.isNotEmpty) {
        final res = await HinokiInternalService.installZrif(pasted);
        await _reportImportResults(<HinokiInstallResult>[res], refreshLibrary: false);
      }
    }
  }

  Future<void> _reportImportResults(
    List<HinokiInstallResult> results, {
    required bool refreshLibrary,
  }) async {
    var contentCount = 0;
    var licenseCount = 0;
    for (final r in results) {
      if (!r.ok) continue;
      final lic = HinokiInternalService.parseLicensesInstalledCount(r.message);
      if (lic != null) {
        licenseCount += lic;
      } else {
        contentCount++;
      }
    }
    if (refreshLibrary && contentCount > 0) {
      await widget.onLibraryChanged();
    }
    final hasVitamin = results.any(
      (r) => !r.ok && r.message == HinokiInternalService.vitaminDumpErrorCode,
    );
    if (contentCount > 0 && licenseCount > 0) {
      _notice(
        '${_tf('imported', {'count': contentCount})} '
        '${_tf('licensesImported', {'count': licenseCount})}',
        duration: const Duration(seconds: 5),
      );
    } else if (contentCount > 0) {
      _notice(_tf('imported', {'count': contentCount}));
    } else if (licenseCount > 0) {
      _notice(_tf('licensesImported', {'count': licenseCount}));
    } else if (!hasVitamin) {
      _notice(_tf('failed', {'reason': _formatFailureReason(results.first.message)}));
    }
    if (hasVitamin) {
      await _showVitaminBlockedDialog();
    }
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
        final results = await HinokiInternalService.importGames(
          onPkgLicenseNeeded: _promptLicenseForPkg,
        );
        if (results != null && results.isNotEmpty) {
          await _reportImportResults(results, refreshLibrary: true);
        }
      } else if (action == 'license') {
        await _handleLicenseImportFlow();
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
            key: const ValueKey('hinoki-import-license'),
            value: 'license',
            child: Text(_t('importLicense')),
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
