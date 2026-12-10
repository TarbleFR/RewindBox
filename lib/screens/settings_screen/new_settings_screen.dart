import '../../widgets/glass/glass_surface.dart';
import '../../themes/corner_radii.dart';
import '../../widgets/neo_glass.dart';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:neostation/utils/adaptive_scroll.dart';
import 'new_settings_options/general_settings_content.dart';
import 'new_settings_options/secondary_settings_content.dart';
import 'new_settings_options/directories_settings_content.dart';
import 'new_settings_options/tools_settings_content.dart';
import 'new_settings_options/systems_settings_content.dart';
import 'new_settings_options/about_settings_content.dart';
import 'new_settings_options/themes_settings_content.dart';
import 'new_settings_options/system_art_settings_content.dart';
import 'package:provider/provider.dart';
import '../../providers/sqlite_config_provider.dart';

/// A unified Settings dashboard featuring a master-detail layout with category navigation and contextual content panels.
///
/// Implements a static delegation pattern to allow global input managers (e.g., GamepadNavigationManager)
/// to trigger navigation events across the menu and content sub-trees.
class NewSettingsScreen extends StatefulWidget {
  const NewSettingsScreen({super.key});

  @override
  State<NewSettingsScreen> createState() => _NewSettingsScreenState();

  // Static Bridge: Provides delegation targets for external input managers.
  /// Returns whether the selection moved (false when repeating at a list edge),
  /// so callers can gate the nav sound.
  static bool navigateUp() => _currentInstance?._navigateUp() ?? true;
  static bool navigateDown() => _currentInstance?._navigateDown() ?? true;
  static void navigateLeft() => _currentInstance?._navigateLeft();
  static void navigateRight() => _currentInstance?._navigateRight();
  static void selectCurrent() => _currentInstance?._selectItem();
  static void deleteCurrent() => _currentInstance?._deleteCurrentItem();

  static _NewSettingsScreenState? _currentInstance;
}

class _NewSettingsScreenState extends State<NewSettingsScreen> {
  int _selectedMenuIndex = 0;
  int _selectedContentIndex = 0;

  /// Focus State: [true] indicates navigation within the category menu; [false] indicates content interaction.
  bool _focusOnMenu = true;

  final List<SettingsMenuItem> _menuItems = [];

  /// Key attached to the currently-selected left-menu item, so it can be
  /// scrolled into view on small displays.
  final GlobalKey _selectedMenuItemKey = GlobalKey();

  /// Snaps during rapid D-pad navigation, animates on a single move.
  final AdaptiveScroller _menuScroller = AdaptiveScroller();

  /// Brings the selected category menu item into view after the next frame.
  void _scrollMenuToSelected() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = _selectedMenuItemKey.currentContext;
      if (ctx == null) return;
      _menuScroller.ensureVisible(ctx);
    });
  }

  // Content Keys: Used for cross-component communication and scrolling orchestration.
  final GlobalKey<GeneralSettingsContentState> _generalSettingsKey =
      GlobalKey<GeneralSettingsContentState>();
  final GlobalKey<SecondarySettingsContentState> _secondarySettingsKey =
      GlobalKey<SecondarySettingsContentState>();
  final GlobalKey<ThemesSettingsContentState> _themesSettingsKey =
      GlobalKey<ThemesSettingsContentState>();
  final GlobalKey<SystemArtSettingsContentState> _systemArtSettingsKey =
      GlobalKey<SystemArtSettingsContentState>();
  final GlobalKey<DirectoriesSettingsContentState> _directoriesSettingsKey =
      GlobalKey<DirectoriesSettingsContentState>();
  final GlobalKey<ToolsSettingsContentState> _toolsSettingsKey =
      GlobalKey<ToolsSettingsContentState>();
  final GlobalKey<SystemsSettingsContentState> _systemsSettingsKey =
      GlobalKey<SystemsSettingsContentState>();
  final GlobalKey<AboutSettingsContentState> _aboutSettingsKey =
      GlobalKey<AboutSettingsContentState>();

  @override
  void initState() {
    super.initState();
    NewSettingsScreen._currentInstance = this;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _initializeMenuItems();
  }

  @override
  void dispose() {
    NewSettingsScreen._currentInstance = null;
    super.dispose();
  }

  /// Tracks whether the menu currently includes the Secondary Display category,
  /// so [build] can rebuild the menu when the secondary connection changes.
  bool _menuIncludesSecondary = false;

  /// Populates the configuration categories for the side menu. The Secondary
  /// Display category is included only while a secondary display is active.
  void _initializeMenuItems() {
    _menuItems.clear();
    _menuIncludesSecondary = context
        .read<SqliteConfigProvider>()
        .isSecondaryActive;

    _menuItems.add(
      SettingsMenuItem(
        title: '',
        localeKey: AppLocale.general,
        icon: Symbols.settings_rounded,
        isVisible: true,
      ),
    );

    _menuItems.add(
      SettingsMenuItem(
        title: '',
        localeKey: AppLocale.directories,
        icon: Symbols.folder_rounded,
        isVisible: true,
      ),
    );

    _menuItems.add(
      SettingsMenuItem(
        title: '',
        localeKey: AppLocale.tools,
        icon: Symbols.build_rounded,
        isVisible: true,
      ),
    );

    if (_menuIncludesSecondary) {
      _menuItems.add(
        SettingsMenuItem(
          title: '',
          localeKey: AppLocale.secondaryDisplay,
          icon: Symbols.cast_rounded,
          isVisible: true,
        ),
      );
    }

    _menuItems.add(
      SettingsMenuItem(
        title: '',
        localeKey: AppLocale.systemsSettings,
        icon: Symbols.sports_esports_rounded,
        isVisible: true,
      ),
    );

    _menuItems.add(
      SettingsMenuItem(
        title: '',
        localeKey: AppLocale.themes,
        icon: Symbols.palette_rounded,
        isVisible: true,
      ),
    );

    _menuItems.add(
      SettingsMenuItem(
        title: '',
        localeKey: AppLocale.systemArt,
        icon: Symbols.image_rounded,
        isVisible: true,
      ),
    );

    _menuItems.add(
      SettingsMenuItem(
        title: '',
        localeKey: AppLocale.about,
        icon: Symbols.info_rounded,
        isVisible: true,
      ),
    );
  }

  /// Switches the active settings category and resets the content-level focus.
  void _onMenuItemSelected(int index) {
    setState(() {
      _selectedMenuIndex = index;
      _focusOnMenu = true;
      _selectedContentIndex = 0;
    });
  }

  /// Vertical Navigation Protocol: Handles wrap-around menu scrolling and content list progression.
  ///
  /// Returns whether the selection actually moved, so the caller can suppress
  /// the nav sound when repeating against the start/end of a list.
  bool _navigateUp() {
    if (_focusOnMenu) {
      setState(() {
        _selectedMenuIndex =
            (_selectedMenuIndex - 1 + _menuItems.length) % _menuItems.length;
      });
      _scrollMenuToSelected();
      return true;
    }

    // Content-Specific Navigation Overrides.
    final selectedKey = _menuItems[_selectedMenuIndex].localeKey;
    if (selectedKey == AppLocale.themes) {
      _themesSettingsKey.currentState?.navigateUp();
      return true;
    }
    if (selectedKey == AppLocale.systemArt) {
      _systemArtSettingsKey.currentState?.navigateUp();
      return true;
    }

    // Generic linear navigation within content lists.
    final previousIndex = _selectedContentIndex;
    setState(() {
      _selectedContentIndex = (_selectedContentIndex - 1).clamp(
        0,
        _getContentItemCount() - 1,
      );
    });
    _triggerContentScroll();
    return _selectedContentIndex != previousIndex;
  }

  /// Orchestrates visual alignment in content views to maintain visibility of the focused item.
  void _triggerContentScroll() {
    final selectedKey = _menuItems[_selectedMenuIndex].localeKey;
    if (selectedKey == AppLocale.general) {
      _generalSettingsKey.currentState?.scrollToIndex(_selectedContentIndex);
    } else if (selectedKey == AppLocale.secondaryDisplay) {
      _secondarySettingsKey.currentState?.scrollToIndex(_selectedContentIndex);
    } else if (selectedKey == AppLocale.directories) {
      _directoriesSettingsKey.currentState?.scrollToIndex(
        _selectedContentIndex,
      );
    } else if (selectedKey == AppLocale.tools) {
      _toolsSettingsKey.currentState?.scrollToIndex(_selectedContentIndex);
    } else if (selectedKey == AppLocale.systemsSettings) {
      _systemsSettingsKey.currentState?.scrollToIndex(_selectedContentIndex);
    } else if (selectedKey == AppLocale.about) {
      _aboutSettingsKey.currentState?.scrollToIndex(_selectedContentIndex);
    }
  }

  bool _navigateDown() {
    if (_focusOnMenu) {
      setState(() {
        _selectedMenuIndex = (_selectedMenuIndex + 1) % _menuItems.length;
      });
      _scrollMenuToSelected();
      return true;
    }

    final selectedKey = _menuItems[_selectedMenuIndex].localeKey;
    if (selectedKey == AppLocale.themes) {
      _themesSettingsKey.currentState?.navigateDown();
      return true;
    }
    if (selectedKey == AppLocale.systemArt) {
      _systemArtSettingsKey.currentState?.navigateDown();
      return true;
    }

    final previousIndex = _selectedContentIndex;
    setState(() {
      _selectedContentIndex = (_selectedContentIndex + 1).clamp(
        0,
        _getContentItemCount() - 1,
      );
    });
    _triggerContentScroll();
    return _selectedContentIndex != previousIndex;
  }

  /// Leftward Navigation Protocol: Returns focus to the master menu from the detail panel.
  void _navigateLeft() {
    if (_focusOnMenu) return;

    final selectedKey = _menuItems[_selectedMenuIndex].localeKey;
    if (selectedKey == AppLocale.themes) {
      final returnToMenu =
          _themesSettingsKey.currentState?.navigateLeft() ?? true;
      if (returnToMenu) {
        setState(() {
          _focusOnMenu = true;
          _selectedContentIndex = 0;
        });
      }
    } else if (selectedKey == AppLocale.systemArt) {
      final returnToMenu =
          _systemArtSettingsKey.currentState?.navigateLeft() ?? true;
      if (returnToMenu) {
        setState(() {
          _focusOnMenu = true;
          _selectedContentIndex = 0;
        });
      }
    } else {
      setState(() {
        _focusOnMenu = true;
        _selectedContentIndex = 0;
      });
    }
  }

  /// Rightward Navigation Protocol: Moves focus into the detail panel from the master menu.
  void _navigateRight() {
    if (_focusOnMenu && _getContentItemCount() > 0) {
      setState(() {
        _focusOnMenu = false;
        _selectedContentIndex = 0;
      });
      _triggerContentScroll();
      return;
    }

    final selectedKey = _menuItems[_selectedMenuIndex].localeKey;
    if (selectedKey == AppLocale.themes) {
      _themesSettingsKey.currentState?.navigateRight();
    } else if (selectedKey == AppLocale.systemArt) {
      _systemArtSettingsKey.currentState?.navigateRight();
    }
  }

  /// Execution Protocol: Triggers the action associated with the current focus point.
  void _selectItem() {
    if (_focusOnMenu) {
      _onMenuItemSelected(_selectedMenuIndex);
    } else {
      _selectContentItem();
    }
  }

  /// Delete Protocol: routes the X button to a delete action on the focused
  /// content item. Currently only the Themes category (imported themes) uses it.
  void _deleteCurrentItem() {
    if (_focusOnMenu) return;
    final selectedKey = _menuItems[_selectedMenuIndex].localeKey;
    if (selectedKey == AppLocale.themes) {
      _themesSettingsKey.currentState?.deleteFocusedTheme(
        _selectedContentIndex,
      );
    }
  }

  /// Resolves the total item count for the currently active category.
  int _getContentItemCount() {
    final selectedKey = _menuItems[_selectedMenuIndex].localeKey;
    if (selectedKey == AppLocale.general) {
      return _generalSettingsKey.currentState?.getItemCount() ?? 0;
    } else if (selectedKey == AppLocale.secondaryDisplay) {
      return _secondarySettingsKey.currentState?.getItemCount() ?? 0;
    } else if (selectedKey == AppLocale.themes) {
      return _themesSettingsKey.currentState?.getItemCount(context) ?? 0;
    } else if (selectedKey == AppLocale.systemArt) {
      return _systemArtSettingsKey.currentState?.getItemCount() ?? 0;
    } else if (selectedKey == AppLocale.directories) {
      return _directoriesSettingsKey.currentState?.getItemCount() ?? 0;
    } else if (selectedKey == AppLocale.tools) {
      return _toolsSettingsKey.currentState?.getItemCount() ?? 0;
    } else if (selectedKey == AppLocale.systemsSettings) {
      final provider = context.read<SqliteConfigProvider>();
      return _systemsSettingsKey.currentState?.getItemCount(provider) ?? 0;
    } else if (selectedKey == AppLocale.about) {
      return _aboutSettingsKey.currentState?.getItemCount() ?? 0;
    } else {
      return 0;
    }
  }

  /// Dispatches selection events to the specialized content controllers.
  void _selectContentItem() {
    final selectedKey = _menuItems[_selectedMenuIndex].localeKey;
    if (selectedKey == AppLocale.general) {
      _generalSettingsKey.currentState?.selectItem(_selectedContentIndex);
    } else if (selectedKey == AppLocale.themes) {
      _themesSettingsKey.currentState?.selectItem(_selectedContentIndex);
    } else if (selectedKey == AppLocale.systemArt) {
      _systemArtSettingsKey.currentState?.selectItem(_selectedContentIndex);
    } else if (selectedKey == AppLocale.directories) {
      _directoriesSettingsKey.currentState?.selectItem(_selectedContentIndex);
    } else if (selectedKey == AppLocale.tools) {
      _toolsSettingsKey.currentState?.selectItem(_selectedContentIndex);
    } else if (selectedKey == AppLocale.secondaryDisplay) {
      _secondarySettingsKey.currentState?.selectItem(_selectedContentIndex);
    } else if (selectedKey == AppLocale.systemsSettings) {
      final provider = context.read<SqliteConfigProvider>();
      _systemsSettingsKey.currentState?.selectItem(
        _selectedContentIndex,
        provider,
      );
    } else if (selectedKey == AppLocale.about) {
      _aboutSettingsKey.currentState?.selectItem(_selectedContentIndex);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final safePadding = MediaQuery.viewPaddingOf(context);
    // Keep the settings body clear of any iPhone notch / Dynamic Island in
    // landscape without moving the global header/tab strip. viewPadding tracks
    // whichever side owns the cutout after rotation, so this is device-agnostic.
    final iosSafeLeft = !kIsWeb && Platform.isIOS ? safePadding.left : 0.0;
    final iosSafeRight = !kIsWeb && Platform.isIOS ? safePadding.right : 0.0;

    // Rebuild the side menu when the secondary connection changes so the
    // Secondary Display category appears/disappears with it. Clamp the menu
    // cursor in case the list shrank under it.
    final secondaryActive = context.select<SqliteConfigProvider, bool>(
      (p) => p.isSecondaryActive,
    );
    if (secondaryActive != _menuIncludesSecondary) {
      _initializeMenuItems();
      _selectedMenuIndex = _selectedMenuIndex.clamp(0, _menuItems.length - 1);
    }

    return Container(
      color: Colors.transparent,
      padding: EdgeInsets.fromLTRB(iosSafeLeft, 46.r, iosSafeRight, 0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Left Navigation Master List (25% Width).
          _buildLeftMenu(theme),

          // Right Detail Panel (75% Width).
          _buildRightContent(theme),
        ],
      ),
    );
  }

  Widget _buildLeftMenu(ThemeData theme) {
    final glass = LiquidGlassTheme.of(context);
    final radii = theme.extension<CornerRadii>();
    final radiusPx = radii?.radiusExternalRadius ?? 14.r;
    final radius = radii?.radiusExternal ?? BorderRadius.circular(14.r);
    final rimWidth = NeoGlass.borderWidthOf(context);
    // Floating NeoStation bubbles by default: the rail's panel is only drawn
    // when the user asks for it (Settings › Themes › User interface).
    final panel = glass.settings.showSideMenuPanel;
    return GlassSurface(
      key: const ValueKey('side-menu-rail'),
      role: GlassRole.rail,
      radius: BorderRadius.zero,
      borderWidth: 0,
      rimColor: Colors.transparent,
      showSheen: false,
      fillColor: panel ? null : Colors.transparent,
      shadow: panel ? null : GlassShadow.none,
      width: MediaQuery.sizeOf(context).width * 0.25,
      child: ListView.builder(
        padding: EdgeInsets.fromLTRB(16.r, 0, 8.r, 24.r),
        itemCount: _menuItems.length,
        itemBuilder: (context, index) {
          final item = _menuItems[index];
          if (!item.isVisible) return const SizedBox.shrink();

          final isSelected = _selectedMenuIndex == index;
          // While focus lives in the content panel, keep the active category
          // visible but muted so the content's own selection reads as primary.
          final mutedSelection = Color.alphaBlend(
            theme.colorScheme.onSurface.withValues(alpha: 0.18),
            theme.colorScheme.surface,
          );
          final background = isSelected
              ? (_focusOnMenu ? theme.colorScheme.onSurface : mutedSelection)
              : theme.colorScheme.surface;
          final contentColor = isSelected && _focusOnMenu
              ? theme.colorScheme.surface
              : theme.colorScheme.onSurface;

          final button = Container(
            decoration: BoxDecoration(color: background, borderRadius: radius),
            child: Material(
              color: Colors.transparent,
              borderRadius: radius,
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () {
                  SfxService().playNavSound();
                  _onMenuItemSelected(index);
                },
                canRequestFocus: false,
                focusColor: Colors.transparent,
                hoverColor: Colors.transparent,
                highlightColor: Colors.transparent,
                splashColor: Colors.transparent,
                borderRadius: radius,
                child: Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: 12.r,
                    vertical: 8.r,
                  ),
                  child: Row(
                    children: [
                      Icon(item.icon, color: contentColor, size: 18.r),
                      SizedBox(width: 10.r),
                      Expanded(
                        child: Text(
                          item.localeKey.getString(context),
                          style: theme.textTheme.bodyLarge?.copyWith(
                            color: contentColor,
                            fontWeight: isSelected
                                ? FontWeight.w600
                                : FontWeight.normal,
                            fontSize: 12.r,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );

          return Padding(
            key: isSelected ? _selectedMenuItemKey : null,
            padding: EdgeInsets.only(bottom: 8.r),
            child: rimWidth > 0
                ? NeoGlassRim(
                    cornerRadius: radiusPx,
                    borderWidth: rimWidth,
                    child: button,
                  )
                : button,
          );
        },
      ),
    );
  }

  Widget _buildRightContent(ThemeData theme) {
    final glass = LiquidGlassTheme.of(context);
    return Expanded(
      child: Padding(
        padding: EdgeInsets.fromLTRB(glass.margin, glass.gap, glass.margin, 0),
        child: _buildContentForSelectedMenu(theme),
      ),
    );
  }

  /// Resolution Engine: Instantiates the appropriate detail content based on the master menu selection.
  Widget _buildContentForSelectedMenu(ThemeData theme) {
    final selectedKey = _menuItems[_selectedMenuIndex].localeKey;

    if (selectedKey == AppLocale.general) {
      return GeneralSettingsContent(
        key: _generalSettingsKey,
        isContentFocused: !_focusOnMenu,
        selectedContentIndex: _selectedContentIndex,
        onFullscreenToggle: (value) {},
      );
    } else if (selectedKey == AppLocale.directories) {
      return DirectoriesSettingsContent(
        key: _directoriesSettingsKey,
        isContentFocused: !_focusOnMenu,
        selectedContentIndex: _selectedContentIndex,
      );
    } else if (selectedKey == AppLocale.tools) {
      return ToolsSettingsContent(
        key: _toolsSettingsKey,
        isContentFocused: !_focusOnMenu,
        selectedContentIndex: _selectedContentIndex,
      );
    } else if (selectedKey == AppLocale.secondaryDisplay) {
      return SecondarySettingsContent(
        key: _secondarySettingsKey,
        isContentFocused: !_focusOnMenu,
        selectedContentIndex: _selectedContentIndex,
      );
    } else if (selectedKey == AppLocale.systemsSettings) {
      return SystemsSettingsContent(
        key: _systemsSettingsKey,
        isContentFocused: !_focusOnMenu,
        selectedContentIndex: _selectedContentIndex,
      );
    } else if (selectedKey == AppLocale.themes) {
      return ThemesSettingsContent(
        key: _themesSettingsKey,
        isContentFocused: !_focusOnMenu,
        selectedContentIndex: _selectedContentIndex,
        onSelectionChanged: (newIndex) {
          setState(() {
            _selectedContentIndex = newIndex;
          });
        },
      );
    } else if (selectedKey == AppLocale.systemArt) {
      return SystemArtSettingsContent(
        key: _systemArtSettingsKey,
        isContentFocused: !_focusOnMenu,
        selectedContentIndex: _selectedContentIndex,
        onSelectionChanged: (newIndex) {
          setState(() {
            _selectedContentIndex = newIndex;
          });
        },
      );
    } else if (selectedKey == AppLocale.about) {
      return AboutSettingsContent(
        key: _aboutSettingsKey,
        isContentFocused: !_focusOnMenu,
        selectedContentIndex: _selectedContentIndex,
      );
    } else {
      return Center(
        child: Text(
          'Category: ${_menuItems[_selectedMenuIndex].title}',
          style: theme.textTheme.titleLarge,
        ),
      );
    }
  }
}

/// Metadata model for configuration categories.
class SettingsMenuItem {
  final String title;
  final String localeKey;
  final IconData icon;
  final bool isVisible;

  SettingsMenuItem({
    required this.title,
    required this.localeKey,
    required this.icon,
    this.isVisible = true,
  });
}
