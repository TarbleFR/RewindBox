import 'package:flutter/widgets.dart';

/// Twelve-language strings for the last-resort pre-launch memory and
/// cross-engine quarantine safety net. Never names internal engine codenames.
abstract final class MemorySafetyLocale {
  static const values = <String, Map<String, String>>{
    'en': {
      'highMemoryTitle': 'High residual memory',
      'highMemoryBody':
          'RewindBox is still using {usedGb} GB of memory ({availGb} GB available). Closing and reopening RewindBox is recommended before launching this game to avoid slowdowns or crashes.',
      'quarantinedTitle': 'Restart recommended',
      'quarantinedBody':
          'A previous game session did not stop cleanly and may still hold memory or resources. Closing and reopening RewindBox is recommended before launching another game.',
      'cancelRecommended': 'Cancel (recommended)',
      'launchAnyway': 'Launch anyway',
    },
    'fr': {
      'highMemoryTitle': 'Mémoire résiduelle élevée',
      'highMemoryBody':
          'RewindBox occupe encore {usedGb} Go de mémoire ({availGb} Go disponibles). Il est recommandé de fermer puis rouvrir RewindBox avant de lancer ce jeu pour éviter les ralentissements ou crashs.',
      'quarantinedTitle': 'Redémarrage recommandé',
      'quarantinedBody':
          'Une session précédente ne s’est pas arrêtée proprement et peut encore retenir de la mémoire ou des ressources. Il est recommandé de fermer puis rouvrir RewindBox avant de lancer un autre jeu.',
      'cancelRecommended': 'Annuler (recommandé)',
      'launchAnyway': 'Lancer quand même',
    },
    'es': {
      'highMemoryTitle': 'Memoria residual alta',
      'highMemoryBody':
          'RewindBox sigue usando {usedGb} GB de memoria ({availGb} GB disponibles). Se recomienda cerrar y volver a abrir RewindBox antes de iniciar este juego para evitar ralentizaciones o cierres.',
      'quarantinedTitle': 'Reinicio recomendado',
      'quarantinedBody':
          'Una sesión anterior no se detuvo correctamente y puede seguir reteniendo memoria o recursos. Se recomienda cerrar y volver a abrir RewindBox antes de iniciar otro juego.',
      'cancelRecommended': 'Cancelar (recomendado)',
      'launchAnyway': 'Iniciar de todos modos',
    },
    'de': {
      'highMemoryTitle': 'Hoher Restspeicher',
      'highMemoryBody':
          'RewindBox belegt noch {usedGb} GB Speicher ({availGb} GB verfügbar). Es wird empfohlen, RewindBox vor dem Start dieses Spiels zu schließen und erneut zu öffnen, um Ruckler oder Abstürze zu vermeiden.',
      'quarantinedTitle': 'Neustart empfohlen',
      'quarantinedBody':
          'Eine vorherige Sitzung wurde nicht sauber beendet und hält möglicherweise noch Speicher oder Ressourcen. Es wird empfohlen, RewindBox vor dem Start eines weiteren Spiels neu zu starten.',
      'cancelRecommended': 'Abbrechen (empfohlen)',
      'launchAnyway': 'Trotzdem starten',
    },
    'it': {
      'highMemoryTitle': 'Memoria residua elevata',
      'highMemoryBody':
          'RewindBox sta ancora utilizzando {usedGb} GB di memoria ({availGb} GB disponibili). Si consiglia di chiudere e riaprire RewindBox prima di avviare questo gioco per evitare rallentamenti o arresti anomali.',
      'quarantinedTitle': 'Riavvio consigliato',
      'quarantinedBody':
          'Una sessione precedente non si è chiusa correttamente e potrebbe trattenere memoria o risorse. Si consiglia di chiudere e riaprire RewindBox prima di avviare un altro gioco.',
      'cancelRecommended': 'Annulla (consigliato)',
      'launchAnyway': 'Avvia comunque',
    },
    'pt': {
      'highMemoryTitle': 'Memória residual elevada',
      'highMemoryBody':
          'O RewindBox ainda está usando {usedGb} GB de memória ({availGb} GB disponíveis). Recomenda-se fechar e reabrir o RewindBox antes de iniciar este jogo para evitar lentidão ou travamentos.',
      'quarantinedTitle': 'Reinício recomendado',
      'quarantinedBody':
          'Uma sessão anterior não foi encerrada corretamente e pode ainda reter memória ou recursos. Recomenda-se fechar e reabrir o RewindBox antes de iniciar outro jogo.',
      'cancelRecommended': 'Cancelar (recomendado)',
      'launchAnyway': 'Iniciar mesmo assim',
    },
    'ru': {
      'highMemoryTitle': 'Высокий остаток памяти',
      'highMemoryBody':
          'RewindBox всё ещё использует {usedGb} ГБ памяти (доступно {availGb} ГБ). Рекомендуется закрыть и снова открыть RewindBox перед запуском этой игры, чтобы избежать тормозов или вылетов.',
      'quarantinedTitle': 'Рекомендуется перезапуск',
      'quarantinedBody':
          'Предыдущая сессия завершилась некорректно и может удерживать память или ресурсы. Рекомендуется закрыть и снова открыть RewindBox перед запуском другой игры.',
      'cancelRecommended': 'Отмена (рекомендуется)',
      'launchAnyway': 'Всё равно запустить',
    },
    'id': {
      'highMemoryTitle': 'Memori tersisa tinggi',
      'highMemoryBody':
          'RewindBox masih menggunakan {usedGb} GB memori ({availGb} GB tersedia). Disarankan menutup lalu membuka kembali RewindBox sebelum menjalankan game ini untuk menghindari lag atau crash.',
      'quarantinedTitle': 'Disarankan memulai ulang',
      'quarantinedBody':
          'Sesi sebelumnya tidak berhenti dengan bersih dan mungkin masih menahan memori atau sumber daya. Disarankan menutup lalu membuka kembali RewindBox sebelum menjalankan game lain.',
      'cancelRecommended': 'Batal (disarankan)',
      'launchAnyway': 'Tetap jalankan',
    },
    'ja': {
      'highMemoryTitle': '残留メモリが高すぎます',
      'highMemoryBody':
          'RewindBox はまだ {usedGb} GB のメモリを使用しています（空き {availGb} GB）。遅延やクラッシュを防ぐため、このゲームを起動する前に RewindBox を閉じて開き直すことをおすすめします。',
      'quarantinedTitle': '再起動をおすすめします',
      'quarantinedBody':
          '前回のセッションが正常に終了せず、メモリやリソースが保持されたままの可能性があります。別のゲームを起動する前に RewindBox を閉じて開き直すことをおすすめします。',
      'cancelRecommended': 'キャンセル（推奨）',
      'launchAnyway': 'このまま起動',
    },
    'ko': {
      'highMemoryTitle': '잔여 메모리가 높습니다',
      'highMemoryBody':
          'RewindBox가 아직 {usedGb} GB의 메모리를 사용 중입니다(사용 가능 {availGb} GB). 속도 저하나 충돌을 피하려면 이 게임을 실행하기 전에 RewindBox를 닫았다가 다시 여는 것을 권장합니다.',
      'quarantinedTitle': '다시 시작 권장',
      'quarantinedBody':
          '이전 세션이 정상적으로 종료되지 않아 메모리나 리소스를 계속 점유하고 있을 수 있습니다. 다른 게임을 실행하기 전에 RewindBox를 닫았다가 다시 여는 것을 권장합니다.',
      'cancelRecommended': '취소(권장)',
      'launchAnyway': '그대로 실행',
    },
    'zh': {
      'highMemoryTitle': '残留内存偏高',
      'highMemoryBody':
          'RewindBox 仍占用 {usedGb} GB 内存（可用 {availGb} GB）。建议在启动此游戏前关闭并重新打开 RewindBox，以避免卡顿或闪退。',
      'quarantinedTitle': '建议重新启动',
      'quarantinedBody':
          '上一个会话未能正常结束，可能仍占用内存或资源。建议在启动其他游戏前关闭并重新打开 RewindBox。',
      'cancelRecommended': '取消（推荐）',
      'launchAnyway': '仍然启动',
    },
    'zh_Hant': {
      'highMemoryTitle': '殘留記憶體偏高',
      'highMemoryBody':
          'RewindBox 仍佔用 {usedGb} GB 記憶體（可用 {availGb} GB）。建議在啟動此遊戲前關閉並重新開啟 RewindBox，以避免卡頓或閃退。',
      'quarantinedTitle': '建議重新啟動',
      'quarantinedBody':
          '上一個工作階段未能正常結束，可能仍佔用記憶體或資源。建議在啟動其他遊戲前關閉並重新開啟 RewindBox。',
      'cancelRecommended': '取消（建議）',
      'launchAnyway': '仍然啟動',
    },
  };

  static String codeOf(Locale locale) {
    final language = locale.languageCode.toLowerCase();
    if (language == 'zh') {
      final script = locale.scriptCode?.toLowerCase();
      final country = locale.countryCode?.toUpperCase();
      if (script == 'hant' ||
          country == 'TW' ||
          country == 'HK' ||
          country == 'MO') {
        return 'zh_Hant';
      }
      return 'zh';
    }
    return values.containsKey(language) ? language : 'en';
  }

  static String text(
    Locale locale,
    String key, {
    String? usedGb,
    String? availGb,
  }) {
    final table = values[codeOf(locale)] ?? values['en']!;
    var out = table[key] ?? values['en']![key] ?? key;
    if (usedGb != null) out = out.replaceAll('{usedGb}', usedGb);
    if (availGb != null) out = out.replaceAll('{availGb}', availGb);
    return out;
  }
}
