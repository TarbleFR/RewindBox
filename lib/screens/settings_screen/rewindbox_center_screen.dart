import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../../l10n/rewindbox_center_locale.dart';
import '../../services/app_signing_info_service.dart';
import '../../services/rewindbox_center_service.dart';
import '../../services/rewindbox_google_drive_service.dart';
import '../../services/storage/storage_import_activity.dart';
import '../../widgets/custom_notification.dart';
import '../libretro/libretro_skin_manager_screen.dart';

/// Settings › Tools › "RewindBox Center".
///
/// Centralizes Cloud backup and restore for RewindBox saves, save states, and
/// configuration using a browsable console-organized `.zip` archive (plus a
/// `.meta.json` summary) on iCloud Drive (security-scoped bookmark) or Google
/// Drive (native OAuth 2.0 PKCE, `drive.file` scope). No paid Apple entitlement
/// or backend server is required; compatible with SideStore/AltStore.
class RewindBoxCenterScreen extends StatefulWidget {
  const RewindBoxCenterScreen({super.key});

  @override
  State<RewindBoxCenterScreen> createState() => _RewindBoxCenterScreenState();
}

/// Same keyboard rules as [LibretroPageNavigation.libretroPage] for Flutter
/// dialogs shown above the page so Enter and D-pad arrows never double-fire.
Widget _dialogShell(Widget child) => Shortcuts(
  shortcuts: const <ShortcutActivator, Intent>{
    SingleActivator(LogicalKeyboardKey.enter):
        DoNothingAndStopPropagationIntent(),
    SingleActivator(LogicalKeyboardKey.numpadEnter):
        DoNothingAndStopPropagationIntent(),
  },
  child: Actions(
    actions: <Type, Action<Intent>>{DirectionalFocusIntent: DoNothingAction()},
    child: child,
  ),
);

/// High-visibility controller/keyboard focus ring that also scrolls the
/// focused control into view when navigating with a D-pad or analog stick.
class _CenterFocusBox extends StatefulWidget {
  const _CenterFocusBox({required this.child, this.radius = 22});

  final Widget child;
  final double radius;

  @override
  State<_CenterFocusBox> createState() => _CenterFocusBoxState();
}

class _CenterFocusBoxState extends State<_CenterFocusBox> {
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

class _RewindBoxCenterScreenState extends State<RewindBoxCenterScreen>
    with LibretroPageNavigation<RewindBoxCenterScreen> {
  RewindBoxCenterSettings _settings = const RewindBoxCenterSettings();
  AppSigningStatus? _signingStatus;
  RewindBoxBackupSummary? _cloudSummary;
  RewindBoxCenterProgress? _progress;
  bool _loaded = false;
  bool _inspecting = false;
  bool _working = false;

  String _t(String key) => RewindBoxCenterLocale.text(context, key);
  String _tf(String key, Map<String, Object?> params) =>
      RewindBoxCenterLocale.format(context, key, params);

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _loadSigningInfo() async {
    try {
      final status = await AppSigningInfoService.loadCurrent();
      if (!mounted) return;
      setState(() => _signingStatus = status);
    } catch (_) {
      // Keep signing card hidden if platform channel is unavailable.
    }
  }

  Future<void> _load() async {
    final settings = await RewindBoxCenterService.loadSettings();
    if (!mounted) return;
    setState(() {
      _settings = settings;
      _loaded = true;
    });
    unawaited(_loadSigningInfo());
    if (settings.hasLinkedFolder) {
      await _refreshCloudSummary();
    }
  }

  Future<void> _refreshCloudSummary() async {
    if (!_settings.hasLinkedFolder || _inspecting) return;
    setState(() => _inspecting = true);
    try {
      final summary = await RewindBoxCenterService.inspectCloudBackup();
      if (!mounted) return;
      setState(() => _cloudSummary = summary);
    } on RewindBoxCenterException catch (error) {
      if (!mounted) return;
      AppNotification.showNotification(
        context,
        _localizedError(error),
        type: NotificationType.error,
      );
    } catch (error) {
      if (!mounted) return;
      AppNotification.showNotification(
        context,
        _tf(RewindBoxCenterLocale.errorGeneric, {'detail': error}),
        type: NotificationType.error,
      );
    } finally {
      if (mounted) setState(() => _inspecting = false);
    }
  }

  String _providerLabel(CloudProviderHint provider) {
    switch (provider) {
      case CloudProviderHint.icloud:
        return _t(RewindBoxCenterLocale.providerICloud);
      case CloudProviderHint.googleDrive:
        return _t(RewindBoxCenterLocale.providerGoogleDrive);
      case CloudProviderHint.files:
        return _t(RewindBoxCenterLocale.providerFiles);
    }
  }

  String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    const units = <String>['B', 'KB', 'MB', 'GB'];
    var value = bytes.toDouble();
    var unit = 0;
    while (value >= 1024 && unit < units.length - 1) {
      value /= 1024;
      unit++;
    }
    return unit == 0
        ? '${value.round()} ${units[unit]}'
        : '${value.toStringAsFixed(value >= 10 ? 1 : 2)} ${units[unit]}';
  }

  String _formatUtc(String? raw) {
    if (raw == null || raw.isEmpty) return '—';
    final parsed = DateTime.tryParse(raw)?.toLocal();
    if (parsed == null) return raw;
    String two(int v) => v.toString().padLeft(2, '0');
    return '${parsed.year}-${two(parsed.month)}-${two(parsed.day)} '
        '${two(parsed.hour)}:${two(parsed.minute)}';
  }

  String _phaseLabel(RewindBoxCenterPhase phase) {
    switch (phase) {
      case RewindBoxCenterPhase.scanning:
        return _t(RewindBoxCenterLocale.phaseScanning);
      case RewindBoxCenterPhase.archiving:
        return _t(RewindBoxCenterLocale.phaseArchiving);
      case RewindBoxCenterPhase.uploading:
        return _t(RewindBoxCenterLocale.phaseUploading);
      case RewindBoxCenterPhase.downloading:
        return _t(RewindBoxCenterLocale.phaseDownloading);
      case RewindBoxCenterPhase.verifying:
        return _t(RewindBoxCenterLocale.phaseVerifying);
      case RewindBoxCenterPhase.restoring:
        return _t(RewindBoxCenterLocale.phaseRestoring);
    }
  }

  String _localizedError(RewindBoxCenterException error) {
    switch (error.code) {
      case 'noFolder':
        return _t(RewindBoxCenterLocale.errorNoFolder);
      case 'noCategories':
        return _t(RewindBoxCenterLocale.errorNoCategories);
      case 'accessLost':
        return _t(RewindBoxCenterLocale.errorAccessLost);
      case 'backupMissing':
        return _t(RewindBoxCenterLocale.errorBackupMissing);
      case 'invalidArchive':
      case 'unsupportedVersion':
      case 'corruptArchive':
        return _t(RewindBoxCenterLocale.errorInvalidArchive);
      case 'checksumMismatch':
        return _t(RewindBoxCenterLocale.errorChecksum);
      case 'busy':
        return _t(RewindBoxCenterLocale.errorBusy);
      case 'googleClientIdMissing':
        return _t(RewindBoxCenterLocale.errorGoogleClientId);
      case 'googleClientIdInvalid':
        return _t(RewindBoxCenterLocale.errorGoogleClientIdInvalid);
      case 'googleDriveError':
        return _tf(RewindBoxCenterLocale.errorGoogleDrive, {
          'detail': error.detail.isEmpty ? error.code : error.detail,
        });
      default:
        return _tf(RewindBoxCenterLocale.errorGeneric, {
          'detail': error.detail.isEmpty ? error.code : error.detail,
        });
    }
  }

  Future<String?> _promptGoogleClientId() async {
    final controller = TextEditingController();
    pausePageNavigation();
    try {
      return await showDialog<String>(
        context: context,
        builder: (dialogContext) {
          String? validationError;
          return StatefulBuilder(
            builder: (context, setDialogState) => AlertDialog(
              backgroundColor: Theme.of(
                context,
              ).colorScheme.surfaceContainerHigh,
              title: Text(_t(RewindBoxCenterLocale.googleClientIdTitle)),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(_t(RewindBoxCenterLocale.googleClientIdBody)),
                  const SizedBox(height: 12),
                  TextField(
                    controller: controller,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      border: const OutlineInputBorder(),
                      hintText: _t(RewindBoxCenterLocale.googleClientIdHint),
                      errorText: validationError,
                    ),
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: Text(_t(RewindBoxCenterLocale.cancel)),
                ),
                FilledButton(
                  onPressed: () {
                    final raw = controller.text.trim();
                    if (!RewindBoxGoogleDriveService.isValidIosClientId(raw)) {
                      setDialogState(() {
                        validationError = _t(
                          RewindBoxCenterLocale.errorGoogleClientIdInvalid,
                        );
                      });
                      return;
                    }
                    Navigator.of(dialogContext).pop(raw);
                  },
                  child: Text(_t(RewindBoxCenterLocale.saveAndConnect)),
                ),
              ],
            ),
          );
        },
      );
    } finally {
      resumePageNavigation();
      controller.dispose();
    }
  }

  Future<void> _connectGoogleDrive() async {
    if (_working) return;
    try {
      var clientId = await RewindBoxGoogleDriveService.resolveClientId();
      if (clientId.isEmpty) {
        if (!mounted) return;
        final entered = await _promptGoogleClientId();
        if (entered == null || entered.isEmpty || !mounted) return;
        clientId = entered;
      }

      pausePageNavigation();
      RewindBoxCenterSettings? updated;
      try {
        updated = await RewindBoxCenterService.connectGoogleDrive(
          customClientId: clientId,
        );
      } finally {
        resumePageNavigation();
      }
      if (updated == null || !mounted) return;
      setState(() {
        _settings = updated!;
        _cloudSummary = null;
      });
      AppNotification.showNotification(
        context,
        _tf(RewindBoxCenterLocale.googleConnected, {
          'account': updated.googleAccountEmail.isNotEmpty
              ? updated.googleAccountEmail
              : _t(RewindBoxCenterLocale.providerGoogleDrive),
        }),
        type: NotificationType.success,
      );
      await _refreshCloudSummary();
    } on RewindBoxCenterException catch (error) {
      if (!mounted) return;
      AppNotification.showNotification(
        context,
        _localizedError(error),
        type: NotificationType.error,
      );
    } catch (error) {
      if (!mounted) return;
      AppNotification.showNotification(
        context,
        _tf(RewindBoxCenterLocale.errorGeneric, {'detail': error}),
        type: NotificationType.error,
      );
    }
  }

  Future<void> _exportBackupToFile() async {
    if (_working) return;
    setState(() {
      _working = true;
      _progress = const RewindBoxCenterProgress(
        phase: RewindBoxCenterPhase.scanning,
        completed: 0,
        total: 0,
      );
    });
    pausePageNavigation();
    try {
      final result = await RewindBoxCenterService.exportBackupToFile(
        onProgress: (p) {
          if (!mounted) return;
          setState(() => _progress = p);
        },
      );
      if (result == null || !mounted) return;
      AppNotification.showNotification(
        context,
        _tf(RewindBoxCenterLocale.exportDone, {
          'size': _formatBytes(result.bytesWritten),
        }),
        type: NotificationType.success,
      );
    } on RewindBoxCenterException catch (error) {
      if (!mounted) return;
      AppNotification.showNotification(
        context,
        _localizedError(error),
        type: NotificationType.error,
      );
    } catch (error) {
      if (!mounted) return;
      AppNotification.showNotification(
        context,
        _tf(RewindBoxCenterLocale.errorGeneric, {'detail': error}),
        type: NotificationType.error,
      );
    } finally {
      resumePageNavigation();
      if (mounted) {
        setState(() {
          _working = false;
          _progress = null;
        });
      }
    }
  }

  Future<void> _linkFolder(CloudProviderHint preferredProvider) async {
    if (_working) return;
    final providerName = _providerLabel(preferredProvider);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => _dialogShell(
        AlertDialog(
          backgroundColor: Theme.of(dialogContext)
              .colorScheme
              .surfaceContainerHigh,
          title: Text(
            _tf(RewindBoxCenterLocale.pickerHintTitle, {
              'provider': providerName,
            }),
          ),
          content: Text(
            _tf(RewindBoxCenterLocale.pickerHintBody, {
              'provider': providerName,
            }),
          ),
          actions: [
            _CenterFocusBox(
              radius: 20,
              child: TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: Text(_t(RewindBoxCenterLocale.cancel)),
              ),
            ),
            _CenterFocusBox(
              radius: 20,
              child: FilledButton.icon(
                autofocus: true,
                onPressed: () => Navigator.of(dialogContext).pop(true),
                icon: const Icon(Symbols.folder_open_rounded, size: 18),
                label: Text(_t(RewindBoxCenterLocale.continueToPicker)),
              ),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true || !mounted) return;

    pausePageNavigation();
    try {
      final updated = await RewindBoxCenterService.pickCloudFolder(
        preferredProvider: preferredProvider,
      );
      if (updated == null || !mounted) return;
      setState(() {
        _settings = updated;
        _cloudSummary = null;
      });
      AppNotification.showNotification(
        context,
        _tf(RewindBoxCenterLocale.folderLinked, {
          'folder': updated.folderDisplayName,
          'provider': _providerLabel(updated.providerHint),
        }),
        type: NotificationType.success,
      );
      await _refreshCloudSummary();
    } catch (error) {
      if (!mounted) return;
      AppNotification.showNotification(
        context,
        _tf(RewindBoxCenterLocale.errorGeneric, {'detail': error}),
        type: NotificationType.error,
      );
    } finally {
      resumePageNavigation();
    }
  }

  Future<void> _unlinkFolder() async {
    if (_working) return;
    final updated = await RewindBoxCenterService.unlinkCloudFolder();
    if (!mounted) return;
    setState(() {
      _settings = updated;
      _cloudSummary = null;
    });
    AppNotification.showNotification(
      context,
      _t(RewindBoxCenterLocale.folderUnlinked),
      type: NotificationType.info,
    );
  }

  Future<void> _toggleKeepLocalAndCloud(bool enabled) async {
    if (_working || !_settings.hasLinkedFolder) return;
    final updated = await RewindBoxCenterService.setKeepLocalAndCloud(enabled);
    if (!mounted) return;
    setState(() => _settings = updated);
  }

  Future<void> _toggleCategory({
    bool? includeSaves,
    bool? includeSavestates,
    bool? includeConfig,
  }) async {
    if (_working) return;
    final updated = await RewindBoxCenterService.setIncludedCategories(
      includeSaves: includeSaves,
      includeSavestates: includeSavestates,
      includeConfig: includeConfig,
    );
    if (!mounted) return;
    setState(() => _settings = updated);
  }

  Future<void> _createOrReplaceBackup() async {
    if (_working) return;
    setState(() {
      _working = true;
      _progress = const RewindBoxCenterProgress(
        phase: RewindBoxCenterPhase.scanning,
        completed: 0,
        total: 0,
      );
    });
    try {
      final result = await RewindBoxCenterService.createOrUpdateBackup(
        onProgress: (p) {
          if (!mounted) return;
          setState(() => _progress = p);
        },
      );
      final latest = await RewindBoxCenterService.loadSettings();
      if (!mounted) return;
      setState(() {
        _settings = latest;
        _cloudSummary = result.summary;
      });
      AppNotification.showNotification(
        context,
        _tf(
          result.replacedPrevious
              ? RewindBoxCenterLocale.backupReplaced
              : RewindBoxCenterLocale.backupDone,
          {'size': _formatBytes(result.bytesWritten)},
        ),
        type: NotificationType.success,
      );
    } on RewindBoxCenterException catch (error) {
      if (!mounted) return;
      AppNotification.showNotification(
        context,
        _localizedError(error),
        type: NotificationType.error,
      );
    } catch (error) {
      if (!mounted) return;
      AppNotification.showNotification(
        context,
        _tf(RewindBoxCenterLocale.errorGeneric, {'detail': error}),
        type: NotificationType.error,
      );
    } finally {
      if (mounted) {
        setState(() {
          _working = false;
          _progress = null;
        });
      }
    }
  }

  Future<Set<BackupCategory>?> _askRestoreCategories(
    String sourceLabel,
  ) {
    return showDialog<Set<BackupCategory>>(
      context: context,
      builder: (dialogContext) => _dialogShell(
        AlertDialog(
          backgroundColor: Theme.of(dialogContext)
              .colorScheme
              .surfaceContainerHigh,
          title: Text(_t(RewindBoxCenterLocale.restoreDialogTitle)),
          content: Text(
            _tf(RewindBoxCenterLocale.restoreDialogBody, {
              'source': sourceLabel,
            }),
          ),
          actions: [
            _CenterFocusBox(
              radius: 20,
              child: TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: Text(_t(RewindBoxCenterLocale.cancel)),
              ),
            ),
            _CenterFocusBox(
              radius: 20,
              child: TextButton(
                onPressed: () => Navigator.of(
                  dialogContext,
                ).pop(const <BackupCategory>{BackupCategory.config}),
                child: Text(_t(RewindBoxCenterLocale.restoreConfigOnly)),
              ),
            ),
            _CenterFocusBox(
              radius: 20,
              child: TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(
                  const <BackupCategory>{
                    BackupCategory.saves,
                    BackupCategory.savestates,
                  },
                ),
                child: Text(_t(RewindBoxCenterLocale.restoreSavesOnly)),
              ),
            ),
            _CenterFocusBox(
              radius: 20,
              child: FilledButton(
                autofocus: true,
                onPressed: () => Navigator.of(dialogContext).pop(
                  const <BackupCategory>{
                    BackupCategory.saves,
                    BackupCategory.savestates,
                    BackupCategory.config,
                  },
                ),
                child: Text(_t(RewindBoxCenterLocale.restoreAll)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _restoreFromCloud() async {
    if (_working || !_settings.hasLinkedFolder) return;
    final categories = await _askRestoreCategories(_settings.folderDisplayName);
    if (categories == null || !mounted) return;

    setState(() {
      _working = true;
      _progress = const RewindBoxCenterProgress(
        phase: RewindBoxCenterPhase.downloading,
        completed: 0,
        total: 1,
      );
    });
    try {
      final result = await RewindBoxCenterService.restoreFromCloud(
        categories: categories,
        onProgress: (p) {
          if (!mounted) return;
          setState(() => _progress = p);
        },
      );
      if (!mounted) return;
      _showRestoreSuccess(result);
    } on RewindBoxCenterException catch (error) {
      if (!mounted) return;
      AppNotification.showNotification(
        context,
        _localizedError(error),
        type: NotificationType.error,
      );
    } catch (error) {
      if (!mounted) return;
      AppNotification.showNotification(
        context,
        _tf(RewindBoxCenterLocale.errorGeneric, {'detail': error}),
        type: NotificationType.error,
      );
    } finally {
      if (mounted) {
        setState(() {
          _working = false;
          _progress = null;
        });
      }
    }
  }

  Future<void> _restoreFromFile() => StorageImportActivity.run(() async {
    if (_working) return;
    pausePageNavigation();
    FilePickerResult? picked;
    try {
      picked = await FilePicker.pickFiles(
        type: FileType.any,
        allowMultiple: false,
      );
    } finally {
      resumePageNavigation();
    }
    final selectedPath = picked?.files.singleOrNull?.path;
    if (selectedPath == null || selectedPath.isEmpty || !mounted) return;

    try {
      final summary = await RewindBoxCenterService.inspectLocalArchive(
        selectedPath,
      );
      if (!mounted) return;
      final categories = await _askRestoreCategories(summary.sourceLabel);
      if (categories == null || !mounted) return;

      setState(() {
        _working = true;
        _progress = const RewindBoxCenterProgress(
          phase: RewindBoxCenterPhase.verifying,
          completed: 0,
          total: 1,
        );
      });
      final result = await RewindBoxCenterService.restoreFromLocalFile(
        archivePath: selectedPath,
        categories: categories,
        onProgress: (p) {
          if (!mounted) return;
          setState(() => _progress = p);
        },
      );
      if (!mounted) return;
      _showRestoreSuccess(result);
    } on RewindBoxCenterException catch (error) {
      if (!mounted) return;
      AppNotification.showNotification(
        context,
        _localizedError(error),
        type: NotificationType.error,
      );
    } catch (error) {
      if (!mounted) return;
      AppNotification.showNotification(
        context,
        _tf(RewindBoxCenterLocale.errorGeneric, {'detail': error}),
        type: NotificationType.error,
      );
    } finally {
      if (mounted) {
        setState(() {
          _working = false;
          _progress = null;
        });
      }
    }
  });

  void _showRestoreSuccess(RewindBoxRestoreResult result) {
    final message = _tf(RewindBoxCenterLocale.restoreDone, {
      'files': result.restoredFiles,
    });
    final full = result.restoredDatabase || result.restoredPrefsKeys > 0
        ? '$message ${_t(RewindBoxCenterLocale.restoreDoneRestartHint)}'
        : message;
    AppNotification.showNotification(
      context,
      full,
      type: NotificationType.success,
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return libretroPage(
      Scaffold(
        appBar: AppBar(
          leading: (ModalRoute.of(context)?.impliesAppBarDismissal ?? false)
              ? const ExcludeFocus(child: BackButton())
              : null,
          title: Text(_t(RewindBoxCenterLocale.screenTitle)),
          actions: [
            if (_settings.hasLinkedFolder)
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: _CenterFocusBox(
                  radius: 22,
                  child: IconButton(
                    tooltip: _t(RewindBoxCenterLocale.refresh),
                    onPressed: (_working || _inspecting)
                        ? null
                        : () {
                            unawaited(_loadSigningInfo());
                            unawaited(_refreshCloudSummary());
                          },
                    icon: const Icon(Symbols.refresh_rounded),
                  ),
                ),
              ),
          ],
        ),
        body: !_loaded
            ? const Center(child: CircularProgressIndicator())
            : SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_progress != null) ...[
                      _buildProgressBanner(context, scheme, _progress!),
                      const SizedBox(height: 16),
                    ],
                    if (_signingStatus != null) ...[
                      _buildSigningCard(context, scheme, _signingStatus!),
                      const SizedBox(height: 16),
                    ],
                    _buildDestinationCard(context, scheme),
                    const SizedBox(height: 16),
                    _buildKeepLocalCard(context, scheme),
                    const SizedBox(height: 16),
                    _buildIncludedCategoriesCard(context, scheme),
                    const SizedBox(height: 16),
                    _buildBackupRestoreCard(context, scheme),
                  ],
                ),
              ),
      ),
    );
  }

  Widget _buildProgressBanner(
    BuildContext context,
    ColorScheme scheme,
    RewindBoxCenterProgress progress,
  ) {
    return Card(
      color: scheme.primaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _phaseLabel(progress.phase),
              style: Theme.of(context).textTheme.titleSmall?.copyWith(
                color: scheme.onPrimaryContainer,
                fontWeight: FontWeight.w600,
              ),
            ),
            if (progress.detail.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                progress.detail,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: scheme.onPrimaryContainer,
                ),
              ),
            ],
            const SizedBox(height: 10),
            LinearProgressIndicator(value: progress.fraction),
          ],
        ),
      ),
    );
  }

  String _signingBadgeLabel(AppSigningStatus status) {
    switch (status.urgency) {
      case AppSigningUrgency.expired:
        return _t(RewindBoxCenterLocale.signingExpired);
      case AppSigningUrgency.unavailable:
        return '—';
      case AppSigningUrgency.healthy:
      case AppSigningUrgency.warning:
      case AppSigningUrgency.critical:
        final days = status.remainingDays;
        if (days != null) {
          return days == 1
              ? _t(RewindBoxCenterLocale.signingExpiresInOneDay)
              : _tf(RewindBoxCenterLocale.signingExpiresInDays, {'days': days});
        }
        final hours = status.remainingHours ?? 0;
        if (hours <= 0) {
          return _t(RewindBoxCenterLocale.signingExpiresSoon);
        }
        return hours == 1
            ? _t(RewindBoxCenterLocale.signingExpiresInOneHour)
            : _tf(RewindBoxCenterLocale.signingExpiresInHours, {'hours': hours});
    }
  }

  Widget _buildSigningCard(
    BuildContext context,
    ColorScheme scheme,
    AppSigningStatus status,
  ) {
    final Color iconColor;
    final Color badgeBg;
    final Color badgeFg;
    final IconData iconData;
    switch (status.urgency) {
      case AppSigningUrgency.expired:
      case AppSigningUrgency.critical:
        iconData = Symbols.error_rounded;
        iconColor = scheme.error;
        badgeBg = scheme.errorContainer;
        badgeFg = scheme.onErrorContainer;
      case AppSigningUrgency.warning:
        iconData = Symbols.warning_rounded;
        iconColor = Colors.orange.shade700;
        badgeBg = Colors.orange.withValues(alpha: 0.18);
        badgeFg = Colors.orange.shade800;
      case AppSigningUrgency.healthy:
        iconData = Symbols.verified_user_rounded;
        iconColor = scheme.primary;
        badgeBg = scheme.primaryContainer;
        badgeFg = scheme.onPrimaryContainer;
      case AppSigningUrgency.unavailable:
        iconData = Symbols.verified_user_rounded;
        iconColor = scheme.onSurfaceVariant;
        badgeBg = scheme.surfaceContainerHighest;
        badgeFg = scheme.onSurfaceVariant;
    }

    final showHint = status.urgency == AppSigningUrgency.warning ||
        status.urgency == AppSigningUrgency.critical ||
        status.urgency == AppSigningUrgency.expired;

    final signedParts = <String>[];
    if (status.creationUtc != null) {
      signedParts.add(
        _tf(RewindBoxCenterLocale.signingSignedOn, {
          'date': _formatUtc(status.creationUtc!.toIso8601String()),
        }),
      );
    }
    if (status.teamName != null && status.teamName!.isNotEmpty) {
      signedParts.add(status.teamName!);
    }

    return Card(
      key: const ValueKey('rewindbox-center-signing-card'),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(iconData, color: iconColor),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _t(RewindBoxCenterLocale.signingSectionTitle),
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (status.hasExpiration)
                  Container(
                    key: const ValueKey('rewindbox-center-signing-badge'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: badgeBg,
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Text(
                      _signingBadgeLabel(status),
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(
                        color: badgeFg,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            if (status.hasExpiration) ...[
              Text(
                _tf(RewindBoxCenterLocale.signingExpirationDate, {
                  'date': _formatUtc(
                    status.effectiveExpirationUtc!.toIso8601String(),
                  ),
                }),
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w500,
                ),
              ),
              if (signedParts.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  signedParts.join(' · '),
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ] else ...[
              Text(
                _t(RewindBoxCenterLocale.signingUnavailable),
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
            if (showHint) ...[
              const SizedBox(height: 8),
              Text(
                _t(RewindBoxCenterLocale.signingResignHint),
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: status.urgency == AppSigningUrgency.warning
                      ? Colors.orange.shade800
                      : scheme.error,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildDestinationCard(BuildContext context, ColorScheme scheme) {
    final linked = _settings.hasLinkedFolder;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Symbols.cloud_rounded, color: scheme.primary),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _t(RewindBoxCenterLocale.destinationTitle),
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (linked)
                  Chip(
                    label: Text(_providerLabel(_settings.providerHint)),
                    visualDensity: VisualDensity.compact,
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              linked
                  ? (_settings.isGoogleDrive &&
                            _settings.googleAccountEmail.isNotEmpty
                        ? '${_settings.folderDisplayName} · ${_settings.googleAccountEmail}'
                        : _settings.folderDisplayName)
                  : _t(RewindBoxCenterLocale.destinationNotLinked),
              style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                fontWeight: FontWeight.w600,
                color: linked ? scheme.onSurface : scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              _t(RewindBoxCenterLocale.destinationSubtitle),
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              children: [
                _CenterFocusBox(
                  radius: 22,
                  child: FilledButton.tonalIcon(
                    autofocus: true,
                    onPressed: _working
                        ? null
                        : () => _linkFolder(CloudProviderHint.icloud),
                    icon: const Icon(Symbols.cloud_done_rounded, size: 18),
                    label: Text(_t(RewindBoxCenterLocale.linkICloud)),
                  ),
                ),
                _CenterFocusBox(
                  radius: 22,
                  child: FilledButton.tonalIcon(
                    onPressed: _working ? null : _connectGoogleDrive,
                    icon: const Icon(Symbols.add_to_drive_rounded, size: 18),
                    label: Text(_t(RewindBoxCenterLocale.linkGoogleDrive)),
                  ),
                ),
                if (linked)
                  _CenterFocusBox(
                    radius: 22,
                    child: TextButton.icon(
                      onPressed: _working ? null : _unlinkFolder,
                      icon: const Icon(Symbols.link_off_rounded, size: 18),
                      label: Text(_t(RewindBoxCenterLocale.unlinkFolder)),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildKeepLocalCard(BuildContext context, ColorScheme scheme) {
    final linked = _settings.hasLinkedFolder;
    return Card(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            child: _CenterFocusBox(
              radius: 12,
              child: CheckboxListTile(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
                value: _settings.keepLocalAndCloud,
                onChanged: (!linked || _working)
                    ? null
                    : (value) => _toggleKeepLocalAndCloud(value ?? false),
                secondary: Icon(
                  Symbols.sync_rounded,
                  color: linked ? scheme.primary : scheme.onSurfaceVariant,
                ),
                title: Text(_t(RewindBoxCenterLocale.keepLocalTitle)),
                subtitle: Text(
                  linked
                      ? _t(RewindBoxCenterLocale.keepLocalSubtitle)
                      : _t(RewindBoxCenterLocale.keepLocalRequiresFolder),
                ),
                controlAffinity: ListTileControlAffinity.trailing,
              ),
            ),
          ),
          if (_settings.lastSyncUtc != null &&
              _settings.lastSyncUtc!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  _tf(RewindBoxCenterLocale.lastSyncLabel, {
                    'date': _formatUtc(_settings.lastSyncUtc),
                  }),
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          if (_settings.lastSyncError != null &&
              _settings.lastSyncError!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  _tf(RewindBoxCenterLocale.lastSyncErrorLabel, {
                    'error': _settings.lastSyncError,
                  }),
                  style: Theme.of(
                    context,
                  ).textTheme.bodySmall?.copyWith(color: scheme.error),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildIncludedCategoriesCard(
    BuildContext context,
    ColorScheme scheme,
  ) {
    return Card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
            child: Text(
              _t(RewindBoxCenterLocale.includedTitle),
              style: Theme.of(
                context,
              ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            child: _CenterFocusBox(
              radius: 12,
              child: CheckboxListTile(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
                value: _settings.includeSaves,
                onChanged: _working
                    ? null
                    : (v) => _toggleCategory(includeSaves: v ?? true),
                title: Text(_t(RewindBoxCenterLocale.includeSaves)),
                subtitle: Text(_t(RewindBoxCenterLocale.includeSavesSubtitle)),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            child: _CenterFocusBox(
              radius: 12,
              child: CheckboxListTile(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
                value: _settings.includeSavestates,
                onChanged: _working
                    ? null
                    : (v) => _toggleCategory(includeSavestates: v ?? true),
                title: Text(_t(RewindBoxCenterLocale.includeSavestates)),
                subtitle: Text(
                  _t(RewindBoxCenterLocale.includeSavestatesSubtitle),
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 2, 6, 6),
            child: _CenterFocusBox(
              radius: 12,
              child: CheckboxListTile(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
                value: _settings.includeConfig,
                onChanged: _working
                    ? null
                    : (v) => _toggleCategory(includeConfig: v ?? true),
                title: Text(_t(RewindBoxCenterLocale.includeConfig)),
                subtitle: Text(_t(RewindBoxCenterLocale.includeConfigSubtitle)),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBackupRestoreCard(BuildContext context, ColorScheme scheme) {
    final linked = _settings.hasLinkedFolder;
    final summary = _cloudSummary;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Symbols.backup_rounded, color: scheme.primary),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _t(RewindBoxCenterLocale.backupSectionTitle),
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (_inspecting)
                  const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            if (summary != null) ...[
              Text(
                _tf(RewindBoxCenterLocale.backupSummaryLine, {
                  'date': _formatUtc(summary.createdAtUtc),
                  'size': _formatBytes(summary.archiveSizeBytes),
                  'files': summary.fileCount,
                  'saves': summary.savesCount,
                  'states': summary.savestatesCount,
                  'config': summary.configCount,
                }),
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              if (!summary.isDownloaded) ...[
                const SizedBox(height: 4),
                Text(
                  _t(RewindBoxCenterLocale.backupNotDownloaded),
                  style: Theme.of(
                    context,
                  ).textTheme.bodySmall?.copyWith(color: scheme.primary),
                ),
              ],
            ] else if (linked) ...[
              Text(
                _t(RewindBoxCenterLocale.noBackupFound),
                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
            const SizedBox(height: 6),
            Text(
              _t(RewindBoxCenterLocale.createOrReplaceHint),
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                _CenterFocusBox(
                  radius: 22,
                  child: FilledButton.icon(
                    onPressed:
                        (_working ||
                            !linked ||
                            !_settings.hasAnyCategorySelected)
                        ? null
                        : _createOrReplaceBackup,
                    icon: const Icon(Symbols.cloud_upload_rounded, size: 18),
                    label: Text(_t(RewindBoxCenterLocale.createOrReplaceBackup)),
                  ),
                ),
                _CenterFocusBox(
                  radius: 22,
                  child: FilledButton.tonalIcon(
                    onPressed: (_working || !linked || summary == null)
                        ? null
                        : _restoreFromCloud,
                    icon: const Icon(Symbols.cloud_download_rounded, size: 18),
                    label: Text(_t(RewindBoxCenterLocale.restoreBackup)),
                  ),
                ),
                _CenterFocusBox(
                  radius: 22,
                  child: OutlinedButton.icon(
                    onPressed:
                        (_working || !_settings.hasAnyCategorySelected)
                        ? null
                        : _exportBackupToFile,
                    icon: const Icon(Symbols.ios_share_rounded, size: 18),
                    label: Text(_t(RewindBoxCenterLocale.exportBackup)),
                  ),
                ),
                _CenterFocusBox(
                  radius: 22,
                  child: OutlinedButton.icon(
                    onPressed: _working ? null : _restoreFromFile,
                    icon: const Icon(Symbols.folder_open_rounded, size: 18),
                    label: Text(_t(RewindBoxCenterLocale.restoreFromFile)),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
