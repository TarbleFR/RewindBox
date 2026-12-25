import 'package:flutter/widgets.dart';

/// Texts added by the skin pages of Build 448 (collapsible catalog filters,
/// preview orientation selector, details of a catalog skin) in RewindBox's
/// twelve languages. The other skin texts stay in LibretroLocale.
abstract final class SkinBrowserLocale {
  static const filters = 'filters';
  static const preview = 'preview';
  static const showDetails = 'showDetails';
  static const close = 'close';
  static const installedOnly = 'installedOnly';
  static const sortPopular = 'sortPopular';
  static const sortAlpha = 'sortAlpha';
  static const summaryCount = 'summaryCount';

  static const Map<String, Map<String, String>> values = {
    'en': {
      filters: 'Filters',
      preview: 'Preview',
      showDetails: 'Show the details',
      close: 'Close',
      installedOnly: 'Installed',
      sortPopular: 'Popular',
      sortAlpha: 'A–Z',
      summaryCount: '{skins} skins · {sources} sources',
    },
    'fr': {
      filters: 'Filtres',
      preview: 'Aperçu',
      showDetails: 'Afficher les détails',
      close: 'Fermer',
      installedOnly: 'Installés',
      sortPopular: 'Populaires',
      sortAlpha: 'A–Z',
      summaryCount: '{skins} skins · {sources} sources',
    },
    'de': {
      filters: 'Filter',
      preview: 'Vorschau',
      showDetails: 'Details anzeigen',
      close: 'Schließen',
      installedOnly: 'Installiert',
      sortPopular: 'Beliebt',
      sortAlpha: 'A–Z',
      summaryCount: '{skins} Skins · {sources} Quellen',
    },
    'es': {
      filters: 'Filtros',
      preview: 'Vista previa',
      showDetails: 'Mostrar los detalles',
      close: 'Cerrar',
      installedOnly: 'Instalados',
      sortPopular: 'Populares',
      sortAlpha: 'A–Z',
      summaryCount: '{skins} skins · {sources} fuentes',
    },
    'it': {
      filters: 'Filtri',
      preview: 'Anteprima',
      showDetails: 'Mostra i dettagli',
      close: 'Chiudi',
      installedOnly: 'Installati',
      sortPopular: 'Popolari',
      sortAlpha: 'A–Z',
      summaryCount: '{skins} skin · {sources} fonti',
    },
    'pt': {
      filters: 'Filtros',
      preview: 'Pré-visualização',
      showDetails: 'Mostrar os detalhes',
      close: 'Fechar',
      installedOnly: 'Instalados',
      sortPopular: 'Populares',
      sortAlpha: 'A–Z',
      summaryCount: '{skins} skins · {sources} fontes',
    },
    'ru': {
      filters: 'Фильтры',
      preview: 'Предпросмотр',
      showDetails: 'Показать подробности',
      close: 'Закрыть',
      installedOnly: 'Установленные',
      sortPopular: 'Популярные',
      sortAlpha: 'А–Я',
      summaryCount: '{skins} тем · {sources} источников',
    },
    'id': {
      filters: 'Saring',
      preview: 'Pratinjau',
      showDetails: 'Tampilkan detail',
      close: 'Tutup',
      installedOnly: 'Terpasang',
      sortPopular: 'Populer',
      sortAlpha: 'A–Z',
      summaryCount: '{skins} skin · {sources} sumber',
    },
    'ja': {
      filters: 'フィルター',
      preview: 'プレビュー',
      showDetails: '詳細を表示',
      close: '閉じる',
      installedOnly: 'インストール済み',
      sortPopular: '人気順',
      sortAlpha: 'A–Z',
      summaryCount: '{skins} スキン · {sources} ソース',
    },
    'ko': {
      filters: '필터',
      preview: '미리보기',
      showDetails: '자세히 보기',
      close: '닫기',
      installedOnly: '설치됨',
      sortPopular: '인기순',
      sortAlpha: 'A–Z',
      summaryCount: '스킨 {skins}개 · 출처 {sources}개',
    },
    'zh': {
      filters: '筛选',
      preview: '预览',
      showDetails: '显示详细信息',
      close: '关闭',
      installedOnly: '已安装',
      sortPopular: '热门',
      sortAlpha: 'A–Z',
      summaryCount: '{skins} 款皮肤 · {sources} 个来源',
    },
    'zh_Hant': {
      filters: '篩選',
      preview: '預覽',
      showDetails: '顯示詳細資訊',
      close: '關閉',
      installedOnly: '已安裝',
      sortPopular: '熱門',
      sortAlpha: 'A–Z',
      summaryCount: '{skins} 款外觀 · {sources} 個來源',
    },
  };

  /// Catalog code for [locale]: `zh_Hant` for Traditional Chinese (script
  /// Hant, or Taiwan, Hong Kong, Macao), English for unsupported languages.
  static String codeFor(Locale locale) {
    var code = locale.languageCode;
    if (code == 'zh_Hant') return 'zh_Hant';
    if (code == 'zh') {
      final script = locale.scriptCode?.toLowerCase();
      final country = locale.countryCode?.toUpperCase();
      if (script == 'hant' ||
          country == 'TW' ||
          country == 'HK' ||
          country == 'MO') {
        code = 'zh_Hant';
      }
    }
    return values.containsKey(code) ? code : 'en';
  }

  static String forLocale(Locale locale, String key) =>
      values[codeFor(locale)]?[key] ?? values['en']![key] ?? key;

  static String text(BuildContext context, String key) => forLocale(
    Localizations.maybeLocaleOf(context) ?? const Locale('en'),
    key,
  );
}
