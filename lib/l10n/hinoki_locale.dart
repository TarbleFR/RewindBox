// Localized strings for the embedded Hinoki (PS Vita) engine (12 locales).
import 'package:flutter/widgets.dart';

abstract final class HinokiLocale {
  static const Map<String, Map<String, String>> values = <String, Map<String, String>>{
    'en': <String, String>{
      'importMenu': 'Hinoki / Import',
      'importFirmware': 'Install PS Vita firmware (.PUP)',
      'importGames': 'Import games (.vpk / .pkg / .zip)',
      'importFolder': 'Import a game folder (NoNpDrm)',
      'importLicense': 'Register zRIF license',
      'globalSettings': 'PS Vita settings',
      'settingsTitle': 'Hinoki (PS Vita) settings',
      'gameSettings': 'Hinoki settings for this game',
      'globalScope': 'All PS Vita games',
      'gameScope': 'This game',
      'appliesNextLaunch': 'Changes apply the next time a game starts.',
      'firmwareReady': 'PS Vita firmware installed',
      'firmwareMissing': 'PS Vita firmware missing — install official .PUP first.',
      'firmwareInstalled': 'PS Vita firmware installed successfully.',
      'imported': '{count} PS Vita item(s) installed.',
      'failed': 'Install failed: {reason}',
      'engineMissing': 'The Hinoki PS Vita engine is not included in this build of RewindBox.',
      'abiMismatch': 'The Hinoki engine in this build does not match RewindBox.',
      'unsupportedPlatform': 'Hinoki runs on iPhone and iPad only.',
      'coreLoadFailed': 'HinokiCore could not be loaded.',
      'jitUnavailable': 'Hinoki needs JIT, which is not available right now.',
      'bootFailed': 'Could not start this PS Vita title in Hinoki.',
      'prepareFailed': 'Could not prepare the Hinoki PS Vita runtime.',
      'missingTitleId': 'No PS Vita Title ID found for this entry.',
      'pairingRequired': 'A Pairing File is required to enable JIT for Hinoki. Create or import it in Settings → Tools → Pairing File.',
      'jitAttachFailed': 'The JIT helper could not attach to RewindBox. Check LocalDevVPN and your Pairing File.',
      'renderer': 'Renderer',
      'resolution': 'Resolution scale',
      'anisotropic': 'Anisotropic filtering',
      'vsync': 'V-Sync',
      'highAccuracy': 'High accuracy',
      'textureCache': 'Texture cache',
      'stretch': 'Stretch display',
      'ngs': 'NGS audio',
      'pstv': 'PS TV mode',
      'volume': 'Audio volume',
      'overlay': 'Performance overlay',
      'on': 'On',
      'off': 'Off',
      'simple': 'Simple',
      'detailed': 'Detailed',
      'resetGame': 'Use inherited values',
      'resetGlobal': 'Restore engine defaults',
      'resume': 'Resume',
      'quit': 'Quit game',
      'saveState': 'Save State (Slot 1)',
      'loadState': 'Load State (Slot 1)',
      'rearTouch': 'Rear Touchpad',
      'zrifPrompt': 'Enter zRIF license key (optional for .vpk)',
      'ok': 'OK',
      'cancel': 'Cancel',
    },
    'fr': <String, String>{
      'importMenu': 'Hinoki / Importer',
      'importFirmware': 'Installer le firmware PS Vita (.PUP)',
      'importGames': 'Importer des jeux (.vpk / .pkg / .zip)',
      'importFolder': 'Importer un dossier de jeu (NoNpDrm)',
      'importLicense': 'Enregistrer une licence zRIF',
      'globalSettings': 'Paramètres PS Vita',
      'settingsTitle': 'Paramètres Hinoki (PS Vita)',
      'gameSettings': 'Paramètres Hinoki pour ce jeu',
      'globalScope': 'Tous les jeux PS Vita',
      'gameScope': 'Ce jeu',
      'appliesNextLaunch': 'Les modifications s’appliquent au prochain lancement.',
      'firmwareReady': 'Firmware PS Vita installé',
      'firmwareMissing': 'Firmware PS Vita manquant — installez le fichier .PUP officiel.',
      'firmwareInstalled': 'Firmware PS Vita installé avec succès.',
      'imported': '{count} élément(s) PS Vita installé(s).',
      'failed': 'Échec de l’installation : {reason}',
      'engineMissing': 'Le moteur Hinoki PS Vita n’est pas inclus dans cette build de RewindBox.',
      'abiMismatch': 'Le moteur Hinoki de cette build ne correspond pas à RewindBox.',
      'unsupportedPlatform': 'Hinoki fonctionne uniquement sur iPhone et iPad.',
      'coreLoadFailed': 'Impossible de charger HinokiCore.',
      'jitUnavailable': 'Hinoki nécessite JIT, indisponible pour le moment.',
      'bootFailed': 'Impossible de lancer ce titre PS Vita dans Hinoki.',
      'prepareFailed': 'Impossible d’initialiser le runtime Hinoki PS Vita.',
      'missingTitleId': 'Aucun Title ID PS Vita trouvé pour cette entrée.',
      'pairingRequired': 'Un fichier d’appairage est requis pour activer JIT avec Hinoki (Réglages → Outils → Fichier d’appairage).',
      'jitAttachFailed': 'L’assistant JIT n’a pas pu s’attacher à RewindBox. Vérifiez LocalDevVPN et le fichier d’appairage.',
      'renderer': 'Moteur de rendu',
      'resolution': 'Échelle de résolution',
      'anisotropic': 'Filtrage anisotrope',
      'vsync': 'V-Sync',
      'highAccuracy': 'Haute précision',
      'textureCache': 'Cache de textures',
      'stretch': 'Étirer l’image',
      'ngs': 'Audio NGS',
      'pstv': 'Mode PS TV',
      'volume': 'Volume audio',
      'overlay': 'Overlay de performances',
      'on': 'Activé',
      'off': 'Désactivé',
      'simple': 'Simple',
      'detailed': 'Détaillé',
      'resetGame': 'Utiliser les valeurs héritées',
      'resetGlobal': 'Restaurer les réglages par défaut',
      'resume': 'Reprendre',
      'quit': 'Quitter le jeu',
      'saveState': 'Sauvegarde rapide (Emplacement 1)',
      'loadState': 'Charger la sauvegarde (Emplacement 1)',
      'rearTouch': 'Pavé tactile arrière',
      'zrifPrompt': 'Saisir la clé zRIF (optionnel pour .vpk)',
      'ok': 'OK',
      'cancel': 'Annuler',
    },
  };

  static const Set<String> supportedLocales = <String>{
    'en', 'fr', 'es', 'de', 'it', 'pt', 'ja', 'ko', 'zh', 'ru', 'nl', 'pl',
  };

  static String forLocale(Locale locale, String key) {
    final lang = locale.languageCode.toLowerCase();
    return values[lang]?[key] ?? values['en']![key] ?? key;
  }

  static String text(BuildContext context, String key) =>
      forLocale(Localizations.localeOf(context), key);

  static String textf(BuildContext context, String key, Map<String, Object?> args) {
    var s = text(context, key);
    for (final e in args.entries) {
      s = s.replaceAll('{${e.key}}', '${e.value ?? ''}');
    }
    return s;
  }
}
