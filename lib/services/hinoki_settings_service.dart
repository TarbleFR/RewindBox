import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Global and per-game settings for Hinoki (PS Vita), stored in
/// `Documents/Hinoki/Frontend/settings.json`.
class HinokiSettingsService {
  HinokiSettingsService({required Future<Directory> Function() frontendDirectory})
    : _frontendDirectory = frontendDirectory;

  final Future<Directory> Function() _frontendDirectory;

  static const Map<String, String> engineDefaults = <String, String>{
    'backend-renderer': 'Metal',
    'cpu-backend': 'auto',
    'resolution-multiplier': '1.0',
    'anisotropic-filtering': '1',
    'audio-volume': '100',
    'screen-filter': 'Bilinear',
    'v-sync': 'true',
    'cpu-opt': 'true',
    'ngs-enable': 'true',
    'high-accuracy': 'false',
    'texture-cache': 'true',
    'stretch-display': 'false',
    'pstv-mode': 'false',
    'async-pipeline-compilation': 'true',
    'fps-hack': 'false',
  };

  Future<File> _file() async {
    final dir = await _frontendDirectory();
    await dir.create(recursive: true);
    return File(p.join(dir.path, 'settings.json'));
  }

  Future<Map<String, dynamic>> _read() async {
    final file = await _file();
    if (!await file.exists()) {
      return <String, dynamic>{
        'version': 1,
        'global': <String, dynamic>{},
        'games': <String, dynamic>{},
        'frontend': <String, dynamic>{'performance_overlay': 'off'},
      };
    }
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {}
    return <String, dynamic>{
      'version': 1,
      'global': <String, dynamic>{},
      'games': <String, dynamic>{},
      'frontend': <String, dynamic>{'performance_overlay': 'off'},
    };
  }

  Future<void> _write(Map<String, dynamic> data) async {
    final file = await _file();
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(data), flush: true);
    await tmp.rename(file.path);
  }

  Future<Map<String, String>> resolveForGame(String gameKey) async {
    final data = await _read();
    final global = Map<String, dynamic>.from(data['global'] as Map? ?? const {});
    final games = data['games'] as Map? ?? const {};
    final game = Map<String, dynamic>.from(games[gameKey] as Map? ?? const {});
    final out = Map<String, String>.from(engineDefaults);
    for (final e in global.entries) {
      if (engineDefaults.containsKey(e.key) && e.value != null) {
        out[e.key] = e.value.toString();
      }
    }
    for (final e in game.entries) {
      if (engineDefaults.containsKey(e.key) && e.value != null) {
        out[e.key] = e.value.toString();
      }
    }
    return out;
  }

  Future<String> overlayLevel() async {
    final data = await _read();
    final frontend = data['frontend'] as Map? ?? const {};
    final v = frontend['performance_overlay']?.toString() ?? 'off';
    return const <String>{'off', 'simple', 'detailed'}.contains(v) ? v : 'off';
  }

  Future<void> setOverlayLevel(String level) async {
    final data = await _read();
    final frontend = Map<String, dynamic>.from(data['frontend'] as Map? ?? const {});
    frontend['performance_overlay'] = const <String>{'off', 'simple', 'detailed'}.contains(level) ? level : 'off';
    data['frontend'] = frontend;
    await _write(data);
  }

  Future<void> setValue({
    required String key,
    required String value,
    String? gameKey,
  }) async {
    if (!engineDefaults.containsKey(key)) return;
    final data = await _read();
    if (gameKey == null) {
      final global = Map<String, dynamic>.from(data['global'] as Map? ?? const {});
      global[key] = value;
      data['global'] = global;
    } else {
      final games = Map<String, dynamic>.from(data['games'] as Map? ?? const {});
      final game = Map<String, dynamic>.from(games[gameKey] as Map? ?? const {});
      game[key] = value;
      games[gameKey] = game;
      data['games'] = games;
    }
    await _write(data);
  }

  Future<void> reset({String? gameKey}) async {
    final data = await _read();
    if (gameKey == null) {
      data['global'] = <String, dynamic>{};
    } else {
      final games = Map<String, dynamic>.from(data['games'] as Map? ?? const {});
      games.remove(gameKey);
      data['games'] = games;
    }
    await _write(data);
  }
}
