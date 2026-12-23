import 'dart:async';

import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../../l10n/in_game_menu_shortcut_locale.dart';
import '../../services/in_game_menu_shortcut_service.dart';
import '../../widgets/custom_notification.dart';
import '../libretro/libretro_skin_manager_screen.dart';

/// Settings › Tools › "In-Game Menu Shortcut".
///
/// Allows choosing a ready-made preset or building a custom 2-to-4-button
/// controller combination to open the native in-game pause menu across all
/// embedded iOS emulators, plus toggling whether the Home button remains
/// active alongside the chosen combination.
class InGameMenuShortcutScreen extends StatefulWidget {
  const InGameMenuShortcutScreen({super.key});

  @override
  State<InGameMenuShortcutScreen> createState() =>
      _InGameMenuShortcutScreenState();
}

class _InGameMenuShortcutScreenState extends State<InGameMenuShortcutScreen>
    with LibretroPageNavigation<InGameMenuShortcutScreen> {
  InGameMenuShortcutConfig _config = const InGameMenuShortcutConfig(
    buttons: InGameMenuShortcutService.defaultButtons,
    allowHome: true,
  );
  final Set<String> _draftCustom = <String>{'select', 'start'};
  bool _loaded = false;

  String _t(String key) => InGameMenuShortcutLocale.text(context, key);
  String _tf(String key, Map<String, Object?> params) =>
      InGameMenuShortcutLocale.format(context, key, params);

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final loaded = await InGameMenuShortcutService.load();
    if (!mounted) return;
    setState(() {
      _config = loaded;
      _draftCustom
        ..clear()
        ..addAll(loaded.buttons.where((tok) => tok != 'home'));
      _loaded = true;
    });
  }

  Future<void> _applyConfig(
    InGameMenuShortcutConfig next, {
    bool isReset = false,
  }) async {
    final saved = await InGameMenuShortcutService.save(next);
    if (!mounted) return;
    setState(() {
      _config = saved;
      _draftCustom
        ..clear()
        ..addAll(saved.buttons.where((tok) => tok != 'home'));
    });
    final combo = InGameMenuShortcutLocale.formatCombo(
      context,
      saved.buttons,
      includeOrHome: true,
      allowHome: saved.allowHome,
    );
    AppNotification.showNotification(
      context,
      isReset
          ? _t(InGameMenuShortcutLocale.resetNotice)
          : _tf(InGameMenuShortcutLocale.savedNotice, {'combo': combo}),
      type: NotificationType.success,
    );
  }

  void _toggleCustomToken(String token) {
    setState(() {
      if (_draftCustom.contains(token)) {
        _draftCustom.remove(token);
      } else if (_draftCustom.length < 4) {
        _draftCustom.add(token);
      }
    });
  }

  Future<void> _applyCustom() async {
    final normalized = InGameMenuShortcutService.normalizeTokens(_draftCustom);
    if (normalized == null) return;
    await _applyConfig(_config.copyWith(buttons: normalized));
  }

  Future<void> _resetDefault() async {
    await _applyConfig(
      const InGameMenuShortcutConfig(
        buttons: InGameMenuShortcutService.defaultButtons,
        allowHome: true,
      ),
      isReset: true,
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final activeCombo = InGameMenuShortcutLocale.formatCombo(
      context,
      _config.buttons,
      includeOrHome: true,
      allowHome: _config.allowHome,
    );
    final customNormalized = InGameMenuShortcutService.normalizeTokens(
      _draftCustom,
    );
    final canApplyCustom =
        customNormalized != null && customNormalized.join('+') != _config.spec;

    return libretroPage(
      Scaffold(
        appBar: AppBar(
          title: Text(_t(InGameMenuShortcutLocale.screenTitle)),
          actions: [
            if (!_config.isDefault)
              TextButton.icon(
                onPressed: _resetDefault,
                icon: const Icon(Symbols.restart_alt_rounded, size: 18),
                label: Text(_t(InGameMenuShortcutLocale.resetDefault)),
              ),
          ],
        ),
        body: !_loaded
            ? const Center(child: CircularProgressIndicator())
            : ListView(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
                children: [
                  _buildActiveSummaryCard(context, scheme, activeCombo),
                  const SizedBox(height: 16),
                  _buildAllowHomeCard(context, scheme),
                  const SizedBox(height: 20),
                  _sectionHeader(
                    context,
                    _t(InGameMenuShortcutLocale.presetsTitle),
                  ),
                  const SizedBox(height: 8),
                  ...InGameMenuShortcutService.presets.map(
                    (preset) => _buildPresetTile(context, scheme, preset),
                  ),
                  const SizedBox(height: 20),
                  _sectionHeader(
                    context,
                    _t(InGameMenuShortcutLocale.customTitle),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    _t(InGameMenuShortcutLocale.customSubtitle),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 12),
                  _buildCustomBuilderCard(
                    context,
                    scheme,
                    canApplyCustom: canApplyCustom,
                    customNormalized: customNormalized,
                  ),
                ],
              ),
      ),
    );
  }

  Widget _sectionHeader(BuildContext context, String label) {
    return Text(
      label,
      style: Theme.of(context).textTheme.titleMedium?.copyWith(
        fontWeight: FontWeight.w700,
      ),
    );
  }

  Widget _buildActiveSummaryCard(
    BuildContext context,
    ColorScheme scheme,
    String activeCombo,
  ) {
    return Card(
      elevation: 0,
      color: scheme.primaryContainer.withValues(alpha: 0.28),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: scheme.primary.withValues(alpha: 0.45)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Symbols.gamepad_rounded, color: scheme.primary, size: 22),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _t(InGameMenuShortcutLocale.activeTitle),
                    style: Theme.of(context).textTheme.labelLarge?.copyWith(
                      color: scheme.primary,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              activeCombo,
              style: Theme.of(context).textTheme.titleLarge?.copyWith(
                fontWeight: FontWeight.w800,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              _t(InGameMenuShortcutLocale.activeHint),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAllowHomeCard(BuildContext context, ColorScheme scheme) {
    final disabled = _config.isHomeOnly;
    return Card(
      elevation: 0,
      color: scheme.surfaceContainerHighest.withValues(alpha: 0.35),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: SwitchListTile(
        value: _config.allowHome,
        onChanged: disabled
            ? null
            : (value) => _applyConfig(_config.copyWith(allowHome: value)),
        title: Text(_t(InGameMenuShortcutLocale.allowHomeTitle)),
        subtitle: Text(_t(InGameMenuShortcutLocale.allowHomeSubtitle)),
        secondary: const Icon(Icons.home_rounded),
      ),
    );
  }

  Widget _buildPresetTile(
    BuildContext context,
    ColorScheme scheme,
    InGameMenuShortcutPreset preset,
  ) {
    final selected = _config.spec == preset.spec;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Card(
        elevation: 0,
        color: selected
            ? scheme.primaryContainer.withValues(alpha: 0.36)
            : scheme.surfaceContainerHighest.withValues(alpha: 0.28),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(
            color: selected
                ? scheme.primary
                : scheme.outlineVariant.withValues(alpha: 0.35),
            width: selected ? 1.5 : 1,
          ),
        ),
        child: ListTile(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          onTap: () => _applyConfig(
            InGameMenuShortcutConfig(
              buttons: preset.buttons,
              allowHome: preset.spec == 'home' ? true : _config.allowHome,
            ),
          ),
          title: Row(
            children: [
              Flexible(
                child: Text(
                  _t(preset.titleKey),
                  style: TextStyle(
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
              ),
              if (preset.badgeKey != null) ...[
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.secondaryContainer,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    _t(preset.badgeKey!),
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: scheme.onSecondaryContainer,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ],
          ),
          trailing: selected
              ? Icon(Symbols.check_circle_rounded, color: scheme.primary)
              : Icon(
                  Symbols.radio_button_unchecked_rounded,
                  color: scheme.onSurfaceVariant,
                ),
        ),
      ),
    );
  }

  Widget _buildCustomBuilderCard(
    BuildContext context,
    ColorScheme scheme, {
    required bool canApplyCustom,
    required List<String>? customNormalized,
  }) {
    final preview = customNormalized != null
        ? InGameMenuShortcutLocale.formatCombo(context, customNormalized)
        : _tf(InGameMenuShortcutLocale.customHintCount, {
            'count': _draftCustom.length,
          });
    return Card(
      elevation: 0,
      color: scheme.surfaceContainerHighest.withValues(alpha: 0.28),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.35)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final token
                    in InGameMenuShortcutService.customBuilderTokens)
                  FilterChip(
                    selected: _draftCustom.contains(token),
                    label: Text(
                      InGameMenuShortcutLocale.buttonLabel(context, token),
                    ),
                    onSelected: (_) => _toggleCustomToken(token),
                  ),
              ],
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                Expanded(
                  child: Text(
                    preview,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      fontWeight: customNormalized != null
                          ? FontWeight.w700
                          : FontWeight.w400,
                      color: customNormalized != null
                          ? scheme.onSurface
                          : scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                FilledButton.icon(
                  onPressed: canApplyCustom ? _applyCustom : null,
                  icon: const Icon(Symbols.check_rounded, size: 18),
                  label: Text(_t(InGameMenuShortcutLocale.applyCustom)),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
