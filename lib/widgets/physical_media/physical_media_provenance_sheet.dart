import 'package:flutter/material.dart';
import 'package:neostation/l10n/physical_media_locale.dart';
import 'package:neostation/services/physical_media/physical_media_catalog.dart';
import 'package:neostation/services/physical_media/physical_media_resolver.dart';
import 'package:neostation/services/physical_media/physical_media_sources.dart';
import 'package:neostation/widgets/physical_media/physical_media_widget.dart';

/// Displays the resolved original physical medium, edition identification basis,
/// visual source attribution and reuse terms for a game.
class PhysicalMediaProvenanceSheet {
  PhysicalMediaProvenanceSheet._();

  static Future<void> show(
    BuildContext context, {
    required PhysicalMediaIdentity identity,
    required String title,
  }) {
    final p = identity.provenance;
    final policy = p.policy;
    return showDialog<void>(
      context: context,
      builder: (dialogContext) {
        final theme = Theme.of(dialogContext);
        final matchLabel = switch (p.matchedBy) {
          PhysicalMediaMatchBasis.userCustom =>
            PhysicalMediaLocale.text(dialogContext, PhysicalMediaLocale.matchUserCustom),
          PhysicalMediaMatchBasis.hash =>
            PhysicalMediaLocale.text(dialogContext, PhysicalMediaLocale.matchHash),
          PhysicalMediaMatchBasis.serial =>
            PhysicalMediaLocale.text(dialogContext, PhysicalMediaLocale.matchSerial),
          PhysicalMediaMatchBasis.titleAndRegion =>
            PhysicalMediaLocale.text(dialogContext, PhysicalMediaLocale.matchTitleRegion),
          PhysicalMediaMatchBasis.platformDefault =>
            PhysicalMediaLocale.text(dialogContext, PhysicalMediaLocale.matchPlatformDefault),
        };
        final mediumName = _localizedMediumName(dialogContext, identity.mediumKind);
        return AlertDialog(
          title: Text(
            PhysicalMediaLocale.text(
              dialogContext,
              PhysicalMediaLocale.provenanceTitle,
            ),
          ),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(
                    child: SizedBox(
                      height: 112,
                      child: PhysicalMediaWidget(
                        identity: identity,
                        title: title,
                        decodeWidth: 320,
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  _InfoRow(
                    label: PhysicalMediaLocale.text(
                      dialogContext,
                      PhysicalMediaLocale.provenanceMedium,
                    ),
                    value: '$mediumName (${identity.consoleDisplayName})',
                  ),
                  _InfoRow(
                    label: PhysicalMediaLocale.text(
                      dialogContext,
                      PhysicalMediaLocale.provenanceEdition,
                    ),
                    value: identity.editionLabel,
                  ),
                  _InfoRow(
                    label: PhysicalMediaLocale.text(
                      dialogContext,
                      PhysicalMediaLocale.provenanceMatch,
                    ),
                    value: p.identifierUsed == null
                        ? matchLabel
                        : '$matchLabel (${p.identifierUsed})',
                  ),
                  if (policy != null) ...[
                    _InfoRow(
                      label: PhysicalMediaLocale.text(
                        dialogContext,
                        PhysicalMediaLocale.provenanceSource,
                      ),
                      value: '${policy.displayName} — ${p.attribution}',
                    ),
                    _InfoRow(
                      label: PhysicalMediaLocale.text(
                        dialogContext,
                        PhysicalMediaLocale.provenanceLicense,
                      ),
                      value: '${policy.licenseSummary}. ${policy.reuseConditions}',
                    ),
                  ] else ...[
                    _InfoRow(
                      label: PhysicalMediaLocale.text(
                        dialogContext,
                        PhysicalMediaLocale.provenanceSource,
                      ),
                      value: PhysicalMediaLocale.text(
                        dialogContext,
                        PhysicalMediaLocale.notScrapedBadge,
                      ),
                    ),
                  ],
                  if (p.isCustomUserImage)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        PhysicalMediaLocale.text(
                          dialogContext,
                          PhysicalMediaLocale.provenanceCustomPreserved,
                        ),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.secondary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  if (!identity.hasVisualArt)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        PhysicalMediaLocale.text(
                          dialogContext,
                          PhysicalMediaLocale.provenanceNotScraped,
                        ),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurface.withValues(alpha: 0.72),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text(MaterialLocalizations.of(dialogContext).closeButtonLabel),
            ),
          ],
        );
      },
    );
  }

  static String _localizedMediumName(
    BuildContext context,
    PhysicalMediumKind kind,
  ) =>
      switch (kind) {
        PhysicalMediumKind.cartridge =>
          PhysicalMediaLocale.text(context, PhysicalMediaLocale.mediumCartridge),
        PhysicalMediumKind.gameCard =>
          PhysicalMediaLocale.text(context, PhysicalMediaLocale.mediumGameCard),
        PhysicalMediumKind.cd =>
          PhysicalMediaLocale.text(context, PhysicalMediaLocale.mediumCd),
        PhysicalMediumKind.dvd =>
          PhysicalMediaLocale.text(context, PhysicalMediaLocale.mediumDvd),
        PhysicalMediumKind.miniDvd =>
          PhysicalMediaLocale.text(context, PhysicalMediaLocale.mediumMiniDvd),
        PhysicalMediumKind.gdRom =>
          PhysicalMediaLocale.text(context, PhysicalMediaLocale.mediumGdRom),
        PhysicalMediumKind.bluRay =>
          PhysicalMediaLocale.text(context, PhysicalMediaLocale.mediumBluRay),
        PhysicalMediumKind.umd =>
          PhysicalMediaLocale.text(context, PhysicalMediaLocale.mediumUmd),
        PhysicalMediumKind.huCard =>
          PhysicalMediaLocale.text(context, PhysicalMediaLocale.mediumHuCard),
        PhysicalMediumKind.floppyDisk =>
          PhysicalMediaLocale.text(context, PhysicalMediaLocale.mediumFloppy),
        PhysicalMediumKind.cassette =>
          PhysicalMediaLocale.text(context, PhysicalMediaLocale.mediumCassette),
        PhysicalMediumKind.arcadeBoard =>
          PhysicalMediaLocale.text(context, PhysicalMediaLocale.mediumArcadeBoard),
        PhysicalMediumKind.digital =>
          PhysicalMediaLocale.text(context, PhysicalMediaLocale.mediumDigital),
      };
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({required this.label, required this.value});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Text.rich(
        TextSpan(
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurface,
            height: 1.35,
          ),
          children: [
            TextSpan(
              text: '$label: ',
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
            TextSpan(text: value),
          ],
        ),
      ),
    );
  }
}
