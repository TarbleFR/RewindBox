import 'package:flutter/material.dart';

import '../../l10n/hinoki_locale.dart';
import '../../services/hinoki_internal_service.dart';

class HinokiSettingsScreen extends StatefulWidget {
  const HinokiSettingsScreen({super.key, this.gameKey, this.title});

  final String? gameKey;
  final String? title;

  static Future<void> open(
    BuildContext context, {
    String? gameKey,
    String? title,
  }) => Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (_) => HinokiSettingsScreen(gameKey: gameKey, title: title),
    ),
  );

  @override
  State<HinokiSettingsScreen> createState() => _HinokiSettingsScreenState();
}

class _HinokiSettingsScreenState extends State<HinokiSettingsScreen> {
  Map<String, String> _values = const <String, String>{};
  String _overlay = 'off';
  bool _fwInstalled = false;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final values = await HinokiInternalService.settings.resolveForGame(
      widget.gameKey ?? '__global__',
    );
    final overlay = await HinokiInternalService.settings.overlayLevel();
    final fw = await HinokiInternalService.firmwareInstalled();
    if (!mounted) return;
    setState(() {
      _values = values;
      _overlay = overlay;
      _fwInstalled = fw;
      _loading = false;
    });
  }

  Future<void> _set(String key, String value) async {
    await HinokiInternalService.settings.setValue(
      key: key,
      value: value,
      gameKey: widget.gameKey,
    );
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    String t(String key) => HinokiLocale.text(context, key);
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title ?? t('settingsTitle')),
        actions: [
          IconButton(
            tooltip: widget.gameKey == null ? t('resetGlobal') : t('resetGame'),
            icon: const Icon(Icons.restore),
            onPressed: () async {
              await HinokiInternalService.settings.reset(gameKey: widget.gameKey);
              await _load();
            },
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              children: [
                ListTile(
                  leading: Icon(
                    _fwInstalled ? Icons.check_circle : Icons.warning_amber,
                    color: _fwInstalled ? Colors.green : Colors.orange,
                  ),
                  title: Text(_fwInstalled ? t('firmwareReady') : t('firmwareMissing')),
                  subtitle: Text(t('appliesNextLaunch')),
                ),
                const Divider(),
                ListTile(
                  title: Text(t('renderer')),
                  trailing: DropdownButton<String>(
                    value: _values['backend-renderer'] ?? 'Metal',
                    items: [
                      DropdownMenuItem(value: 'Metal', child: Text(t('rendererMetalNative'))),
                      DropdownMenuItem(value: 'Vulkan', child: Text(t('rendererVulkanMoltenVk'))),
                    ],
                    onChanged: (v) {
                      if (v != null) _set('backend-renderer', v);
                    },
                  ),
                ),
                ListTile(
                  title: Text(t('cpuBackend')),
                  trailing: DropdownButton<String>(
                    value: const <String>{'auto', 'jit', 'interpreter'}
                            .contains(_values['cpu-backend'])
                        ? _values['cpu-backend']
                        : 'auto',
                    items: [
                      DropdownMenuItem(value: 'auto', child: Text(t('cpuBackendAuto'))),
                      DropdownMenuItem(value: 'jit', child: Text(t('cpuBackendJit'))),
                      DropdownMenuItem(value: 'interpreter', child: Text(t('cpuBackendInterpreter'))),
                    ],
                    onChanged: (v) {
                      if (v != null) _set('cpu-backend', v);
                    },
                  ),
                ),
                ListTile(
                  title: Text(t('resolution')),
                  trailing: DropdownButton<String>(
                    value: const <String>{'0.5', '0.75', '1.0', '1.5', '2.0'}
                            .contains(_values['resolution-multiplier'])
                        ? _values['resolution-multiplier']
                        : '1.0',
                    items: const [
                      DropdownMenuItem(value: '0.5', child: Text('0.5×')),
                      DropdownMenuItem(value: '0.75', child: Text('0.75×')),
                      DropdownMenuItem(value: '1.0', child: Text('1×')),
                      DropdownMenuItem(value: '1.5', child: Text('1.5×')),
                      DropdownMenuItem(value: '2.0', child: Text('2×')),
                    ],
                    onChanged: (v) {
                      if (v != null) _set('resolution-multiplier', v);
                    },
                  ),
                ),
                SwitchListTile(
                  title: Text(t('vsync')),
                  value: _values['v-sync'] != 'false',
                  onChanged: (v) => _set('v-sync', v ? 'true' : 'false'),
                ),
                SwitchListTile(
                  title: Text(t('highAccuracy')),
                  value: _values['high-accuracy'] == 'true',
                  onChanged: (v) => _set('high-accuracy', v ? 'true' : 'false'),
                ),
                SwitchListTile(
                  title: Text(t('textureCache')),
                  value: _values['texture-cache'] != 'false',
                  onChanged: (v) => _set('texture-cache', v ? 'true' : 'false'),
                ),
                SwitchListTile(
                  title: Text(t('stretch')),
                  value: _values['stretch-display'] == 'true',
                  onChanged: (v) => _set('stretch-display', v ? 'true' : 'false'),
                ),
                SwitchListTile(
                  title: Text(t('ngs')),
                  value: _values['ngs-enable'] != 'false',
                  onChanged: (v) => _set('ngs-enable', v ? 'true' : 'false'),
                ),
                SwitchListTile(
                  title: Text(t('pstv')),
                  value: _values['pstv-mode'] == 'true',
                  onChanged: (v) => _set('pstv-mode', v ? 'true' : 'false'),
                ),
                ListTile(
                  title: Text(t('overlay')),
                  trailing: DropdownButton<String>(
                    value: _overlay,
                    items: [
                      DropdownMenuItem(value: 'off', child: Text(t('off'))),
                      DropdownMenuItem(value: 'simple', child: Text(t('simple'))),
                      DropdownMenuItem(value: 'detailed', child: Text(t('detailed'))),
                    ],
                    onChanged: (v) async {
                      if (v == null) return;
                      await HinokiInternalService.settings.setOverlayLevel(v);
                      await _load();
                    },
                  ),
                ),
              ],
            ),
    );
  }
}
