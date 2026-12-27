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

  @override
  Widget build(BuildContext context) {
    if (!hasContent(identity)) return const SizedBox.shrink();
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
    } else if (identity.match == RetroAchievementsMatch.none) {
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
            alignment: compact ? WrapAlignment.start : WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 6.r,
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
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                ),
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
            textAlign: compact ? TextAlign.start : TextAlign.center,
            style: TextStyle(
              color: theme.colorScheme.onSurface,
              fontSize: 9.r,
              fontWeight: FontWeight.w500,
            ),
          ),
        )
        ..add(
          Wrap(
            alignment: compact ? WrapAlignment.start : WrapAlignment.center,
            spacing: 8.r,
            children: [
              TextButton.icon(
                key: const ValueKey('ra-identity-compatible-files'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                ),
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
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                  ),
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
          alignment: compact ? Alignment.centerLeft : Alignment.center,
          child: TextButton.icon(
            key: const ValueKey('ra-identity-game-page'),
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
            ),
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

    if (onPickManualMatch != null &&
        (identity.match == RetroAchievementsMatch.none ||
            identity.match == RetroAchievementsMatch.manual)) {
      children.add(
        Align(
          alignment: compact ? Alignment.centerLeft : Alignment.center,
          child: TextButton.icon(
            key: const ValueKey('ra-identity-manual-match'),
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
            ),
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
      padding: EdgeInsets.only(
        top: compact ? 4.r : 12.r,
        left: 12.r,
        right: 12.r,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: compact
            ? CrossAxisAlignment.start
            : CrossAxisAlignment.center,
        children: children,
      ),
    );
  }
}
