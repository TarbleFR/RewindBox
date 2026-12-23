import 'package:flutter/widgets.dart';

/// Fork-specific labels for the About page.
///
/// Covers the RewindBox community Discord link in all supported languages.
abstract final class ForkAboutLocale {
  static const Map<String, String> _discordTitles = {
    'de': 'RewindBox Discord',
    'en': 'RewindBox Discord',
    'es': 'Discord de RewindBox',
    'fr': 'Discord de RewindBox',
    'id': 'Discord RewindBox',
    'it': 'Discord di RewindBox',
    'ja': 'RewindBox Discord',
    'ko': 'RewindBox Discord',
    'pt': 'Discord do RewindBox',
    'ru': 'Discord RewindBox',
    'zh': 'RewindBox Discord',
    'zh_Hant': 'RewindBox Discord',
  };

  static const Map<String, String> _discordDescriptions = {
    'de': 'Tritt der RewindBox-Community auf Discord bei',
    'en': 'Join the RewindBox community on Discord',
    'es': 'Únete a la comunidad de RewindBox en Discord',
    'fr': 'Rejoindre la communauté RewindBox sur Discord',
    'id': 'Bergabung dengan komunitas RewindBox di Discord',
    'it': 'Unisciti alla community di RewindBox su Discord',
    'ja': 'DiscordでRewindBoxコミュニティに参加する',
    'ko': 'Discord에서 RewindBox 커뮤니티에 참여하세요',
    'pt': 'Entre na comunidade RewindBox no Discord',
    'ru': 'Присоединяйтесь к сообществу RewindBox в Discord',
    'zh': '在 Discord 上加入 RewindBox 社区',
    'zh_Hant': '在 Discord 上加入 RewindBox 社群',
  };

  static String discordTitle(BuildContext context) =>
      _lookup(_discordTitles, context);
  static String discordDescription(BuildContext context) =>
      _lookup(_discordDescriptions, context);

  static String _lookup(Map<String, String> values, BuildContext context) {
    final locale = Localizations.localeOf(context);
    final key = _localeKey(locale);
    return values[key] ?? values['en']!;
  }

  static String _localeKey(Locale locale) {
    if (locale.languageCode == 'zh') {
      final script = locale.scriptCode?.toLowerCase();
      final country = locale.countryCode?.toUpperCase();
      if (script == 'hant' ||
          country == 'TW' ||
          country == 'HK' ||
          country == 'MO') {
        return 'zh_Hant';
      }
    }
    return locale.languageCode;
  }
}
