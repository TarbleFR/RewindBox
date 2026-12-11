import 'package:flutter/material.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/l10n/game_box_locale.dart';
import 'package:neostation/l10n/physical_media_locale.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';

import '../../settings_screen/new_settings_options/settings_title.dart';

import 'package:neostation/widgets/custom_toggle_switch.dart';
import 'package:neostation/utils/adaptive_scroll.dart';
import '../../settings_screen/new_settings_options/widgets/setting_row.dart';

class MediaContent extends StatefulWidget {
  final bool isContentFocused;
  final int selectedContentIndex;
  final List<String> enabledTypes;
  final ValueChanged<List<String>> onEnabledTypesChanged;

  const MediaContent({
    super.key,
    required this.isContentFocused,
    required this.selectedContentIndex,
    required this.enabledTypes,
    required this.onEnabledTypesChanged,
  });

  @override
  State<MediaContent> createState() => MediaContentState();
}

class MediaContentState extends State<MediaContent> {
  static const _orderedKeys = [
    'fanart',
    'ss',
    'wheel',
    'box2D',
    'video',
    'manuel',
    // Back, spine and support of the 3D boxes (docs/game-box-3d.md § 5).
    'boxFaces',
    // Original physical media scan (cartridge, card, CD, DVD, mini-DVD,
    // GD-ROM, UMD) via ScreenScraper (`support-2D`).
    'support-2D',
  ];

  /// Number of media rows, for the screen's gamepad navigation.
  static int get itemCount => _orderedKeys.length;
  final AdaptiveScroller _scroller = AdaptiveScroller();
  final List<GlobalKey> _itemKeys = List.generate(
    _orderedKeys.length,
    (_) => GlobalKey(),
  );

  @override
  void didUpdateWidget(covariant MediaContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isContentFocused &&
        (!oldWidget.isContentFocused ||
            oldWidget.selectedContentIndex != widget.selectedContentIndex)) {
      ensureVisible(widget.selectedContentIndex);
    }
  }

  void ensureVisible(int index) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || index < 0 || index >= _itemKeys.length) return;
      final itemContext = _itemKeys[index].currentContext;
      if (itemContext != null) {
        _scroller.ensureVisible(itemContext);
      }
    });
  }

  void selectItem(int index) {
    if (index >= 0 && index < _orderedKeys.length) {
      final key = _orderedKeys[index];
      final types = List<String>.from(widget.enabledTypes);
      if (types.contains(key)) {
        types.remove(key);
      } else {
        types.add(key);
      }
      widget.onEnabledTypesChanged(types);
    }
  }

  String _title(String key, BuildContext context) {
    switch (key) {
      case 'fanart':
        return AppLocale.scrapeFanart.getString(context);
      case 'ss':
        return AppLocale.scrapeScreenshot.getString(context);
      case 'wheel':
        return AppLocale.scrapeWheel.getString(context);
      case 'box2D':
        return AppLocale.scrapeBox2D.getString(context);
      case 'video':
        return AppLocale.scrapeVideo.getString(context);
      case 'manuel':
        return AppLocale.manual.getString(context);
      case 'boxFaces':
        return GameBoxLocale.text(context, GameBoxLocale.scrapeBoxFaces);
      case 'support-2D':
        return PhysicalMediaLocale.text(
          context,
          PhysicalMediaLocale.scrapeSupport,
        );
      default:
        return key;
    }
  }

  String _description(String key, BuildContext context) {
    switch (key) {
      case 'fanart':
        return AppLocale.scrapeFanartDesc.getString(context);
      case 'ss':
        return AppLocale.scrapeScreenshotDesc.getString(context);
      case 'wheel':
        return AppLocale.scrapeWheelDesc.getString(context);
      case 'box2D':
        return AppLocale.scrapeBox2DDesc.getString(context);
      case 'video':
        return AppLocale.scrapeVideoDesc.getString(context);
      case 'manuel':
        return AppLocale.scrapeManualDesc.getString(context);
      case 'boxFaces':
        return GameBoxLocale.text(context, GameBoxLocale.scrapeBoxFacesDesc);
      case 'support-2D':
        return PhysicalMediaLocale.text(
          context,
          PhysicalMediaLocale.scrapeSupportDesc,
        );
      default:
        return '';
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SettingsTitle(
            title: AppLocale.media.getString(context),
            subtitle: AppLocale.mediaSub.getString(context),
          ),
          SizedBox(height: 12.h),
          ..._orderedKeys.asMap().entries.map((entry) {
            final index = entry.key;
            final key = entry.value;
            final isChecked = widget.enabledTypes.contains(key);
            final isFocused =
                widget.isContentFocused && widget.selectedContentIndex == index;

            return Padding(
              key: _itemKeys[index],
              padding: EdgeInsets.only(bottom: 8.r),
              child: SettingRow(
                focused: isFocused,
                title: _title(key, context),
                subtitle: _description(key, context),
                onTap: () => selectItem(index),
                trailing: CustomToggleSwitch(
                  value: isChecked,
                  onChanged: (value) {
                    final types = List<String>.from(widget.enabledTypes);
                    if (value) {
                      if (!types.contains(key)) types.add(key);
                    } else {
                      types.remove(key);
                    }
                    widget.onEnabledTypesChanged(types);
                  },
                  activeColor: theme.colorScheme.primary,
                ),
              ),
            );
          }),
        ],
      ),
    );
  }
}
