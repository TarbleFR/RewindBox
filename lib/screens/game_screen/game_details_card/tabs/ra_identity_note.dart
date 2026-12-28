import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../../l10n/app_locale.dart';
import '../../../../l10n/ra_recognition_locale.dart';
import '../../../../services/retro_achievements_identity.dart';
import '../../../../services/retro_achievements_service.dart';
import '../../../../widgets/custom_notification.dart';

/// How the game of the achievements tab was identified
/// (NEOSTATION_RA_IDENTIFICATION_V1): nothing when the file itself is known
/// to RetroAchievements; a warning when only the title matched (or manual
/// preview link); the file's hash, likely RA game, accepted hashes and manual
/// picker when not recognized.
class RetroAchievementsIdentityNote extends StatelessWidget {
  const RetroAchievementsIdentityNote({
    super.key,
    required this.identity,
    this.compact = false,
    this.apiKey,
    this.onPickManualMatch,
  });

  final RetroAchievementsIdentity identity;

  /// Inside the achievements header (title-only warning) rather than in the
  /// empty state.
  final bool compact;

  /// User's personal Web API key (optional) to inspect accepted hashes via
  /// `API_GetGameHashes.php`.
  final String? apiKey;

  /// Optional callback opening [RaMatchPickerDialog] to manually link/reset.
  final VoidCallback? onPickManualMatch;

  static Uri gamePage(int gameId) =>
      Uri.parse('https://retroachievements.org/game/$gameId');

  static Uri supportedHashesPage(int gameId) =>
      Uri.parse('https://retroachievements.org/game/$gameId/hashes');

  static bool hasContent(RetroAchievementsIdentity? identity) =>
      identity != null &&
      (identity.matchedByTitleOnly ||
          identity.nestopiaHint ||
          (identity.match == RetroAchievementsMatch.none &&
              ((identity.hash?.isNotEmpty ?? false) ||
                  identity.candidateGameId != null)));

  Future<void> _showAcceptedHashesDialog(
    BuildContext context,
    int gameId,
    String title,
  ) async {
    final key = apiKey?.trim() ?? '';
    if (key.isEmpty) {
      await launchUrl(
        supportedHashesPage(gameId),
        mode: LaunchMode.externalApplication,
      );
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          RaRecognitionLocale.format(
            ctx,
            RaRecognitionLocale.acceptedHashesTitle,
            {'title': title},
          ),
        ),
        content: SizedBox(
          width: 480,
          height: 300,
          child: FutureBuilder<List<RaSupportedHash>>(
            future: RetroAchievementsService.getGameHashes(gameId, apiKey: key),
            builder: (context, snapshot) {
              if (snapshot.connectionState != ConnectionState.done) {
                return Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const CircularProgressIndicator(),
                      const SizedBox(height: 12),
                      Text(
                        RaRecognitionLocale.text(
                          context,
                          RaRecognitionLocale.loadingHashes,
                        ),
                      ),
                    ],
                  ),
                );
              }
              final hashes = snapshot.data ?? const [];
              if (hashes.isEmpty) {
                return Center(
                  child: Text(
                    RaRecognitionLocale.text(
                      context,
                      RaRecognitionLocale.noHashesReturned,
                    ),
                    textAlign: TextAlign.center,
                  ),
                );
              }
              return ListView.separated(
                itemCount: hashes.length,
                separatorBuilder: (_, _) => const Divider(height: 1),
                itemBuilder: (context, index) {
                  final entry = hashes[index];
                  final labelText = entry.labels.isNotEmpty
                      ? ' [${entry.labels.join(', ')}]'
                      : '';
                  return ListTile(
                    dense: true,
                    title: Text(
                      '${entry.name.isNotEmpty ? entry.name : entry.md5}$labelText',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: SelectableText(
                      entry.md5,
                      style: const TextStyle(fontFamily: 'monospace'),
                    ),
                    trailing: IconButton(
                      icon: const Icon(Symbols.content_copy_rounded, size: 16),
                      onPressed: () async {
                        await Clipboard.setData(ClipboardData(text: entry.md5));
                        if (context.mounted) {
                          AppNotification.showNotification(
                            context,
                            AppLocale.raHashCopied.getString(context),
                            type: NotificationType.info,
                          );
                        }
                      },
                    ),
                  );
                },
              );
            },
          ),
        ),
        actions: [
          TextButton.icon(
            onPressed: () => launchUrl(
              supportedHashesPage(gameId),
              mode: LaunchMode.externalApplication,
            ),
            icon: const Icon(Symbols.open_in_new_rounded, size: 16),
            label: Text(
              RaRecognitionLocale.text(
                ctx,
                RaRecognitionLocale.compatibleFiles,
              ),
            ),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(
              RaRecognitionLocale.text(ctx, RaRecognitionLocale.close),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _showDetailsDialog(BuildContext context) async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(AppLocale.achievements.getString(ctx)),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: SingleChildScrollView(
            child: RetroAchievementsIdentityNote(
              identity: identity,
              compact: false,
              apiKey: apiKey,
              onPickManualMatch: onPickManualMatch == null
                  ? null
                  : () {
                      Navigator.of(ctx).pop();
                      onPickManualMatch!();
                    },
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(
              RaRecognitionLocale.text(ctx, RaRecognitionLocale.close),
            ),
          ),
        ],
      ),
    );
  }

  Widget _compactAction({
    Key? key,
    required IconData icon,
    required String tooltip,
    required VoidCallback onTap,
    Color? color,
  }) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        key: key,
        borderRadius: BorderRadius.circular(4.r),
        onTap: onTap,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 4.r, vertical: 2.r),
          child: Icon(icon, size: 12.r, color: color),
        ),
      ),
    );
  }

  bool get _canPickManual =>
      onPickManualMatch != null &&
      (identity.match == RetroAchievementsMatch.none ||
          identity.match == RetroAchievementsMatch.manual ||
          identity.match == RetroAchievementsMatch.name ||
          identity.match == RetroAchievementsMatch.history);

  Widget _buildCompactStrip(BuildContext context) {
    final theme = Theme.of(context);
    final hash = identity.hash;
    final gameId = identity.gameId;
    final isManual = identity.match == RetroAchievementsMatch.manual;
    final iconColor = identity.matchedByTitleOnly ? Colors.orange : Colors.amber;
    final label = identity.matchedByTitleOnly
        ? (isManual
              ? RaRecognitionLocale.text(
                  context,
                  RaRecognitionLocale.manualBadge,
                )
              : AppLocale.raTitleOnlyMatch.getString(context))
        : (identity.nestopiaHint
              ? RaRecognitionLocale.text(
                  context,
                  RaRecognitionLocale.nestopiaHint,
                )
              : AppLocale.raFileNotRecognized.getString(context));

    return Padding(
      key: const ValueKey('ra-identity-compact-strip'),
      padding: EdgeInsets.only(top: 3.r),
      child: Row(
        children: [
          Icon(
            identity.matchedByTitleOnly
                ? Symbols.warning_rounded
                : Symbols.info_rounded,
            size: 12.r,
            color: iconColor,
          ),
          SizedBox(width: 4.r),
          Expanded(
            child: Text(
              label,
              key: identity.matchedByTitleOnly
                  ? const ValueKey('ra-identity-title-only')
                  : (identity.nestopiaHint
                        ? const ValueKey('ra-identity-nestopia-hint')
                        : const ValueKey('ra-identity-not-recognized')),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: theme.colorScheme.onSurface.withValues(alpha: 0.9),
                fontSize: 8.5.r,
              ),
            ),
          ),
          if (hash != null && hash.isNotEmpty)
            _compactAction(
              key: const ValueKey('ra-identity-copy'),
              icon: Symbols.content_copy_rounded,
              tooltip: AppLocale.raCopyHash.getString(context),
              color: theme.colorScheme.primary,
              onTap: () async {
                await Clipboard.setData(ClipboardData(text: hash));
                if (context.mounted) {
                  AppNotification.showNotification(
                    context,
                    AppLocale.raHashCopied.getString(context),
                    type: NotificationType.info,
                  );
                }
              },
            ),
          if (gameId != null && gameId > 0)
            _compactAction(
              key: const ValueKey('ra-identity-game-page'),
              icon: Symbols.open_in_new_rounded,
              tooltip: AppLocale.raOpenGamePage.getString(context),
              color: theme.colorScheme.primary,
              onTap: () => launchUrl(
                gamePage(gameId),
                mode: LaunchMode.externalApplication,
              ),
            ),
          if (_canPickManual)
            _compactAction(
              key: const ValueKey('ra-identity-manual-match'),
              icon: Symbols.link_rounded,
              tooltip: RaRecognitionLocale.text(
                context,
                isManual
                    ? RaRecognitionLocale.changeOrReset
                    : RaRecognitionLocale.linkManually,
              ),
              color: theme.colorScheme.primary,
              onTap: onPickManualMatch!,
            ),
          _compactAction(
            key: const ValueKey('ra-identity-details'),
            icon: Symbols.info_rounded,
            tooltip: RaRecognitionLocale.text(
              context,
              RaRecognitionLocale.identityDetails,
            ),
            color: theme.colorScheme.onSurface.withValues(alpha: 0.75),
            onTap: () => _showDetailsDialog(context),
          ),
        ],
      ),
    );
  }

  ButtonStyle get _denseButtonStyle => TextButton.styleFrom(
    visualDensity: VisualDensity.compact,
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    minimumSize: Size.zero,
    padding: EdgeInsets.symmetric(horizontal: 6.r, vertical: 3.r),
  );

  @override
  Widget build(BuildContext context) {
    final showManualOnly =
        _canPickManual && identity.match == RetroAchievementsMatch.none;
    if (!hasContent(identity) && !showManualOnly) {
      return const SizedBox.shrink();
    }
    if (compact) {
      return _buildCompactStrip(context);
    }

    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurface.withValues(alpha: 0.75);
    final hash = identity.hash;
    final gameId = identity.gameId;
    final candidateId = identity.candidateGameId;
    final candidateTitle = identity.candidateTitle ?? '';
    final children = <Widget>[];

    if (identity.matchedByTitleOnly) {
      final isManual = identity.match == RetroAchievementsMatch.manual;
      children.add(
        Row(
          key: const ValueKey('ra-identity-title-only'),
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Symbols.warning_rounded, size: 13.r, color: Colors.orange),
            SizedBox(width: 4.r),
            Expanded(
              child: Text(
                isManual
                    ? RaRecognitionLocale.text(
                        context,
                        RaRecognitionLocale.manualBadge,
                      )
                    : AppLocale.raTitleOnlyMatch.getString(context),
                style: TextStyle(
                  color: theme.colorScheme.onSurface,
                  fontSize: 9.r,
                ),
              ),
            ),
          ],
        ),
      );
    } else if (identity.match == RetroAchievementsMatch.none &&
        hasContent(identity)) {
      children
        ..add(
          Text(
            AppLocale.raFileNotRecognized.getString(context),
            key: const ValueKey('ra-identity-not-recognized'),
            textAlign: TextAlign.center,
            style: TextStyle(
              color: theme.colorScheme.onSurface,
              fontSize: 11.r,
              fontWeight: FontWeight.w600,
            ),
          ),
        )
        ..add(SizedBox(height: 4.r))
        ..add(
          Text(
            AppLocale.raFileNotRecognizedHelp.getString(context),
            textAlign: TextAlign.center,
            style: TextStyle(color: muted, fontSize: 9.r),
          ),
        );
    }

    if (identity.nestopiaHint) {
      children
        ..add(SizedBox(height: 4.r))
        ..add(
          Row(
            key: const ValueKey('ra-identity-nestopia-hint'),
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Symbols.info_rounded, size: 13.r, color: Colors.amber),
              SizedBox(width: 4.r),
              Flexible(
                child: Text(
                  RaRecognitionLocale.text(
                    context,
                    RaRecognitionLocale.nestopiaHint,
                  ),
                  style: TextStyle(
                    color: theme.colorScheme.onSurface,
                    fontSize: 9.r,
                  ),
                ),
              ),
            ],
          ),
        );
    }

    if (hash != null && hash.isNotEmpty) {
      children
        ..add(SizedBox(height: 4.r))
        ..add(
          Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 6.r,
            runSpacing: 2.r,
            children: [
              Text(
                '${AppLocale.raFileHash.getString(context)}:',
                style: TextStyle(color: muted, fontSize: 9.r),
              ),
              SelectableText(
                hash,
                key: const ValueKey('ra-identity-hash'),
                style: TextStyle(
                  color: theme.colorScheme.onSurface,
                  fontSize: 9.r,
                  fontFamily: 'monospace',
                ),
              ),
              TextButton.icon(
                key: const ValueKey('ra-identity-copy'),
                style: _denseButtonStyle,
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: hash));
                  if (context.mounted) {
                    AppNotification.showNotification(
                      context,
                      AppLocale.raHashCopied.getString(context),
                      type: NotificationType.info,
                    );
                  }
                },
                icon: Icon(Symbols.content_copy_rounded, size: 12.r),
                label: Text(
                  AppLocale.raCopyHash.getString(context),
                  style: TextStyle(fontSize: 9.r),
                ),
              ),
            ],
          ),
        );
    }

    if (identity.match == RetroAchievementsMatch.none && candidateId != null) {
      children
        ..add(SizedBox(height: 4.r))
        ..add(
          Text(
            RaRecognitionLocale.format(
              context,
              RaRecognitionLocale.likelyGame,
              {'title': candidateTitle.isNotEmpty ? candidateTitle : '#$candidateId'},
            ),
            key: const ValueKey('ra-identity-candidate'),
            textAlign: TextAlign.center,
            style: TextStyle(
              color: theme.colorScheme.onSurface,
              fontSize: 9.r,
              fontWeight: FontWeight.w500,
            ),
          ),
        )
        ..add(
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 8.r,
            runSpacing: 2.r,
            children: [
              TextButton.icon(
                key: const ValueKey('ra-identity-compatible-files'),
                style: _denseButtonStyle,
                onPressed: () => launchUrl(
                  supportedHashesPage(candidateId),
                  mode: LaunchMode.externalApplication,
                ),
                icon: Icon(Symbols.open_in_new_rounded, size: 12.r),
                label: Text(
                  RaRecognitionLocale.text(
                    context,
                    RaRecognitionLocale.compatibleFiles,
                  ),
                  style: TextStyle(fontSize: 9.r),
                ),
              ),
              if ((apiKey?.trim().isNotEmpty ?? false))
                TextButton.icon(
                  key: const ValueKey('ra-identity-view-hashes'),
                  style: _denseButtonStyle,
                  onPressed: () => _showAcceptedHashesDialog(
                    context,
                    candidateId,
                    candidateTitle.isNotEmpty ? candidateTitle : '#$candidateId',
                  ),
                  icon: Icon(Symbols.list_alt_rounded, size: 12.r),
                  label: Text(
                    RaRecognitionLocale.text(
                      context,
                      RaRecognitionLocale.viewAcceptedHashes,
                    ),
                    style: TextStyle(fontSize: 9.r),
                  ),
                ),
            ],
          ),
        );
    }

    if (gameId != null && gameId > 0) {
      children.add(
        Align(
          alignment: Alignment.center,
          child: TextButton.icon(
            key: const ValueKey('ra-identity-game-page'),
            style: _denseButtonStyle,
            onPressed: () => launchUrl(
              gamePage(gameId),
              mode: LaunchMode.externalApplication,
            ),
            icon: Icon(Symbols.open_in_new_rounded, size: 12.r),
            label: Text(
              AppLocale.raOpenGamePage.getString(context),
              style: TextStyle(fontSize: 9.r),
            ),
          ),
        ),
      );
    }

    if (_canPickManual) {
      children.add(
        Align(
          alignment: Alignment.center,
          child: TextButton.icon(
            key: const ValueKey('ra-identity-manual-match'),
            style: _denseButtonStyle,
            onPressed: onPickManualMatch,
            icon: Icon(Symbols.link_rounded, size: 12.r),
            label: Text(
              RaRecognitionLocale.text(
                context,
                identity.match == RetroAchievementsMatch.manual
                    ? RaRecognitionLocale.changeOrReset
                    : RaRecognitionLocale.linkManually,
              ),
              style: TextStyle(fontSize: 9.r),
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: EdgeInsets.only(top: 8.r, left: 12.r, right: 12.r),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: children,
      ),
    );
  }
}
