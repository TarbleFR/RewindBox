import 'package:flutter/material.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';

import 'package:neostation/themes/corner_radii.dart';
import 'package:neostation/widgets/neo_glass.dart';
import '../../../../widgets/custom_toggle_switch.dart';
import 'settings_action_button.dart';

/// A single focus-highlighted settings row matching upstream NeoStation:
/// translucent surface background at rest, inverted `onSurface` fill with
/// `surface` ink on gamepad focus, and a subtle [NeoGlassRim] highlight.
class SettingRow extends StatelessWidget {
  /// Primary label text.
  final String title;

  /// Secondary description text shown beneath the title. Ignored when
  /// [subtitleWidget] is provided.
  final String subtitle;

  /// Optional custom widget rendered beneath the title in place of the plain
  /// [subtitle] text — for rows needing richer secondary content (e.g. a
  /// coloured permission-status line).
  final Widget? subtitleWidget;

  /// The control rendered at the trailing edge of the row.
  final Widget trailing;

  /// Whether this row currently owns gamepad focus (drives the inverted surface
  /// highlight and foreground colour).
  final bool focused;

  /// Whether the title/subtitle block is wrapped in an [Expanded]. Defaults to
  /// `true`; a small number of legacy rows lay out without it.
  final bool expandTitle;

  /// Optional touch handler for the entire row.
  final VoidCallback? onTap;

  const SettingRow({
    super.key,
    required this.title,
    required this.subtitle,
    this.subtitleWidget,
    required this.trailing,
    required this.focused,
    this.expandTitle = true,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final foreground = focused
        ? theme.colorScheme.surface
        : theme.colorScheme.onSurface;
    final subtitleForeground = focused
        ? theme.colorScheme.surface.withValues(alpha: 0.6)
        : theme.colorScheme.onSurface.withValues(alpha: 0.6);

    final titleColumn = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: theme.textTheme.bodyLarge?.copyWith(
            fontSize: 12.r,
            fontWeight: FontWeight.w500,
            color: foreground,
          ),
        ),
        SizedBox(height: 4.r),
        if (subtitleWidget != null)
          subtitleWidget!
        else
          Text(
            subtitle,
            style: theme.textTheme.bodyMedium?.copyWith(
              fontSize: 9.r,
              color: subtitleForeground,
            ),
          ),
      ],
    );

    final trailingTheme = _settingsTrailingTheme(context, focused: focused);
    final radius =
        (Theme.of(context).extension<CornerRadii>() ?? CornerRadii.m())
            .radiusInternalRadius;
    final row = ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: Container(
        decoration: BoxDecoration(
          color: focused
              ? theme.colorScheme.onSurface
              : theme.colorScheme.surface.withValues(alpha: 0.5),
          borderRadius: BorderRadius.circular(radius),
          border: Border.all(color: Colors.transparent, width: 2),
        ),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(radius),
            canRequestFocus: false,
            focusColor: Colors.transparent,
            hoverColor: Colors.transparent,
            highlightColor: Colors.transparent,
            splashColor: Colors.transparent,
            child: Padding(
              padding: EdgeInsets.only(
                left: 12.r,
                right: 12.r,
                top: 6.r,
                bottom: 6.r,
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  expandTitle ? Expanded(child: titleColumn) : titleColumn,
                  SizedBox(width: 12.r),
                  if (trailing is SettingsActionButton ||
                      trailing is CustomToggleSwitch)
                    trailing
                  else
                    Theme(data: trailingTheme, child: trailing),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    final rimWidth = NeoGlass.borderWidthOf(context);
    if (rimWidth <= 0) return row;
    return NeoGlassRim(
      cornerRadius: radius,
      borderWidth: rimWidth,
      child: row,
    );
  }
}

/// Themes the trailing control with the row's current text colour so chips and
/// glyphs stay visible on both normal and inverted focused rows.
ThemeData _settingsTrailingTheme(
  BuildContext context, {
  required bool focused,
}) {
  final theme = Theme.of(context);
  final scheme = theme.colorScheme;
  final foreground = focused ? scheme.surface : scheme.onSurface;
  final background = focused ? scheme.onSurface : scheme.surface;
  return theme.copyWith(
    colorScheme: scheme.copyWith(
      primary: foreground,
      onPrimary: background,
      onSurface: foreground,
    ),
    iconTheme: IconThemeData(color: foreground),
  );
}
