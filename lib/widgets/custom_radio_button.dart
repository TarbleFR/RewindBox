import 'package:flutter/material.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:neostation/services/sfx_service.dart';

import '../themes/corner_radii.dart';
import 'neo_glass.dart';

/// Radio option drawn as a NeoStation bubble: title, optional subtitle and a
/// round indicator. Gamepad focus inverts the surface just like [SettingRow].
class CustomRadioButton<T> extends StatelessWidget {
  final T value;
  final T groupValue;
  final ValueChanged<T?> onChanged;
  final String title;
  final String? subtitle;
  final bool isFocused;

  const CustomRadioButton({
    super.key,
    required this.value,
    required this.groupValue,
    required this.onChanged,
    required this.title,
    this.subtitle,
    this.isFocused = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final radii = theme.extension<CornerRadii>();
    final radiusPx = radii?.radiusInternalRadius ?? 8.r;
    final radius = radii?.radiusInternal ?? BorderRadius.circular(8.r);
    final rimWidth = NeoGlass.borderWidthOf(context);
    final isSelected = value == groupValue;
    final foreground = isFocused
        ? theme.colorScheme.surface
        : theme.colorScheme.onSurface;

    final body = ClipRRect(
      borderRadius: radius,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          canRequestFocus: false,
          focusColor: Colors.transparent,
          hoverColor: Colors.transparent,
          highlightColor: Colors.transparent,
          splashColor: Colors.transparent,
          onTap: () {
            SfxService().playNavSound();
            onChanged(value);
          },
          borderRadius: radius,
          child: Container(
            padding: EdgeInsets.only(
              left: 12.r,
              right: 12.r,
              top: 6.r,
              bottom: 6.r,
            ),
            decoration: BoxDecoration(
              color: isFocused
                  ? theme.colorScheme.onSurface
                  : theme.colorScheme.surface.withValues(alpha: 0.5),
              borderRadius: radius,
              border: Border.all(color: Colors.transparent),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        style: theme.textTheme.bodyLarge?.copyWith(
                          fontWeight: FontWeight.w500,
                          fontSize: 12.r,
                          color: foreground,
                        ),
                      ),
                      if (subtitle != null) ...[
                        SizedBox(height: 4.r),
                        Text(
                          subtitle!,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontSize: 9.r,
                            color: foreground.withValues(
                              alpha: isFocused ? 0.72 : 0.6,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                SizedBox(width: 16.r),
                _buildCustomIndicator(context, isSelected, theme),
              ],
            ),
          ),
        ),
      ),
    );

    if (rimWidth > 0) {
      return NeoGlassRim(
        cornerRadius: radiusPx,
        borderWidth: rimWidth,
        child: body,
      );
    }
    return body;
  }

  Widget _buildCustomIndicator(
    BuildContext context,
    bool isSelected,
    ThemeData theme,
  ) {
    final activeFill = isFocused
        ? theme.colorScheme.surface
        : theme.colorScheme.primary;
    final activeDot = isFocused
        ? theme.colorScheme.onSurface
        : theme.colorScheme.onPrimary;
    final inactiveBorder = isFocused
        ? theme.colorScheme.surface.withValues(alpha: 0.6)
        : theme.colorScheme.outline.withValues(alpha: 0.5);
    final inactiveFill = isFocused
        ? theme.colorScheme.surface.withValues(alpha: 0.12)
        : theme.scaffoldBackgroundColor.withValues(alpha: 0.2);

    return AnimatedContainer(
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOut,
      width: 24.r,
      height: 24.r,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(
          color: isSelected ? activeFill : inactiveBorder,
          width: 2.0,
        ),
        color: isSelected ? activeFill : inactiveFill,
      ),
      child: isSelected
          ? Center(
              child: Container(
                width: 10.r,
                height: 10.r,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: activeDot,
                ),
              ),
            )
          : null,
    );
  }
}
