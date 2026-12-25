import 'package:flutter/widgets.dart';

/// Localized strings dedicated to the private iOS pairing-file flow.
class PairingFileLocale {
  PairingFileLocale._();

  static const title = 'title';
  static const configured = 'configured';
  static const notConfigured = 'notConfigured';
  static const configuredSubtitle = 'configuredSubtitle';
  static const notConfiguredSubtitle = 'notConfiguredSubtitle';
  static const importAction = 'importAction';
  static const replaceAction = 'replaceAction';
  static const pickerTitle = 'pickerTitle';
  static const imported = 'imported';
  static const replaced = 'replaced';
  static const invalidExtension = 'invalidExtension';
  static const invalidFile = 'invalidFile';
  static const remotePairingRequired = 'remotePairingRequired';
  static const importFailed = 'importFailed';
  static const setupTitle = 'setupTitle';
  static const setupBody = 'setupBody';
  static const chooseFile = 'chooseFile';
  static const later = 'later';
  static const checking = 'checking';
  static const jitRequired = 'jitRequired';
  static const screenSubtitle = 'screenSubtitle';
  static const statusInstalled = 'statusInstalled';
  static const statusMissing = 'statusMissing';
  static const privateOnlyNote = 'privateOnlyNote';
  static const createOnDeviceAction = 'createOnDeviceAction';
  static const renewOnDeviceAction = 'renewOnDeviceAction';
  static const createOnDeviceSubtitle = 'createOnDeviceSubtitle';
  static const ios27RequiredNote = 'ios27RequiredNote';
  static const stepPreparing = 'stepPreparing';
  static const stepWaitingForSettings = 'stepWaitingForSettings';
  static const stepPinReady = 'stepPinReady';
  static const stepCompleting = 'stepCompleting';
  static const createdAndInstalled = 'createdAndInstalled';
  static const cancelled = 'cancelled';
  static const cancelAction = 'cancelAction';
  static const retryAction = 'retryAction';
  static const pinNotificationBody = 'pinNotificationBody';
  static const doneNotificationBody = 'doneNotificationBody';
  static const testLocalDevVpnAction = 'testLocalDevVpnAction';
  static const localDevVpnReachable = 'localDevVpnReachable';
  static const localDevVpnUnreachable = 'localDevVpnUnreachable';
  static const manualImportSection = 'manualImportSection';
  static const troubleshootingExpiredNote = 'troubleshootingExpiredNote';

  static String get(BuildContext context, String key) {
    final locale = Localizations.localeOf(context);
    final localeKey = _localeKey(locale);
    return _values[localeKey]?[key] ?? _values['en']![key] ?? key;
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
      return 'zh';
    }
    return _values.containsKey(locale.languageCode)
        ? locale.languageCode
        : 'en';
  }

  static const Map<String, Map<String, String>> _values = {
    'en': {
      title: 'Pairing File',
      configured: 'Configured',
      notConfigured: 'Not configured',
      configuredSubtitle:
          'Ready for emulators that require JIT (RSwitch, ARMSX2, RPCS3, XeniOS and others). Open to test, renew or replace.',
      notConfiguredSubtitle:
          'Required for emulators that require JIT (RSwitch, ARMSX2, RPCS3, XeniOS and others). Open to create or import.',
      importAction: 'Import .mobiledevicepairing',
      replaceAction: 'Replace with .mobiledevicepairing',
      pickerTitle: 'Select your Pairing File',
      imported: 'Pairing File imported successfully.',
      replaced: 'Pairing File replaced successfully.',
      invalidExtension: 'Please select a .mobiledevicepairing file.',
      invalidFile: 'The selected Pairing File is empty or invalid.',
      remotePairingRequired:
          'This is a legacy Lockdown file. RewindBox needs a Remote Pairing file containing identifier, public_key and private_key. Create it on this iPhone (iOS 27+) or re-pair and import a fresh RPPairing file.',
      importFailed: 'The Pairing File could not be imported.',
      setupTitle: 'Pairing File',
      setupBody:
          'The Pairing File is required for emulators that need JIT (RSwitch, ARMSX2, RPCS3, XeniOS and others). Create it directly on this iPhone (iOS 27+) or import your .mobiledevicepairing file once. It stays private inside RewindBox and cannot be exported.',
      chooseFile: 'Choose Pairing File',
      later: 'Later',
      checking: 'Checking Pairing File…',
      jitRequired:
          'A Pairing File is required to launch compatible JIT emulators.',
      screenSubtitle:
          'Manage this iPhone’s private Remote Pairing file used exclusively by RewindBox for JIT.',
      statusInstalled: 'Installed and valid for RewindBox',
      statusMissing: 'Missing or invalid',
      privateOnlyNote:
          'Stored exclusively inside RewindBox and excluded from backups. Export is disabled.',
      createOnDeviceAction: 'Create on this iPhone',
      renewOnDeviceAction: 'Re-create on this iPhone',
      createOnDeviceSubtitle:
          'Generates and installs the Remote Pairing file automatically on this iPhone using iOS Settings.',
      ios27RequiredNote:
          'Direct on-device creation requires iOS 27 or later. On iOS 17.4 to 26, import your .mobiledevicepairing file below.',
      stepPreparing: 'Preparing local pairing service…',
      stepWaitingForSettings:
          '1. Open the Settings app from your iPhone Home Screen.\n2. Tap Privacy & Security → Developer Mode.\n3. Tap Pair with RewindBox, then choose “RewindBox”.',
      stepPinReady: 'Enter this 6-digit code in iOS Settings:',
      stepCompleting: 'Validating and installing Pairing File privately…',
      createdAndInstalled:
          'Pairing File created and installed automatically in RewindBox.',
      cancelled: 'Pairing cancelled.',
      cancelAction: 'Cancel',
      retryAction: 'Retry',
      pinNotificationBody: 'Pairing code: %@',
      doneNotificationBody:
          'Pairing File installed in RewindBox. You can return to the app.',
      testLocalDevVpnAction: 'Test LocalDevVPN',
      localDevVpnReachable: 'LocalDevVPN reachable (10.7.0.1:49152).',
      localDevVpnUnreachable:
          'LocalDevVPN not detected. Connect LocalDevVPN before launching a JIT game.',
      manualImportSection: 'Manual import',
      troubleshootingExpiredNote:
          'If JIT fails while LocalDevVPN is connected (for example after changing your passcode), re-create or re-import your Pairing File here.',
    },
    'fr': {
      title: 'Pairing File',
      configured: 'Configuré',
      notConfigured: 'Non configuré',
      configuredSubtitle:
          'Prêt pour les émulateurs nécessitant le JIT (RSwitch, ARMSX2, RPCS3, XeniOS et d’autres). Ouvrez pour tester, recréer ou remplacer.',
      notConfiguredSubtitle:
          'Essentiel pour les émulateurs nécessitant le JIT (RSwitch, ARMSX2, RPCS3, XeniOS et d’autres). Ouvrez pour créer ou importer.',
      importAction: 'Importer un .mobiledevicepairing',
      replaceAction: 'Remplacer par un .mobiledevicepairing',
      pickerTitle: 'Sélectionnez votre Pairing File',
      imported: 'Pairing File importé avec succès.',
      replaced: 'Pairing File remplacé avec succès.',
      invalidExtension: 'Veuillez sélectionner un fichier .mobiledevicepairing.',
      invalidFile: 'Le Pairing File sélectionné est vide ou invalide.',
      remotePairingRequired:
          'Ce fichier utilise l’ancien format Lockdown. RewindBox a besoin d’un fichier Remote Pairing récent contenant identifier, public_key et private_key. Créez-le sur cet iPhone (iOS 27+) ou refaites l’appairage puis importez le nouveau fichier.',
      importFailed: 'Le Pairing File n’a pas pu être importé.',
      setupTitle: 'Pairing File',
      setupBody:
          'Le Pairing File est requis pour les émulateurs nécessitant le JIT (RSwitch, ARMSX2, RPCS3, XeniOS et d’autres). Créez-le directement sur cet iPhone (iOS 27+) ou importez votre fichier .mobiledevicepairing une seule fois. Il reste privé dans RewindBox et ne peut pas être exporté.',
      chooseFile: 'Choisir le Pairing File',
      later: 'Plus tard',
      checking: 'Vérification du Pairing File…',
      jitRequired:
          'Un Pairing File est requis pour lancer les émulateurs compatibles nécessitant le JIT.',
      screenSubtitle:
          'Gérez le fichier Remote Pairing privé utilisé uniquement par RewindBox pour le JIT.',
      statusInstalled: 'Installé et valide pour RewindBox',
      statusMissing: 'Absent ou invalide',
      privateOnlyNote:
          'Stocké uniquement dans RewindBox et exclu des sauvegardes. Aucun export n’est possible.',
      createOnDeviceAction: 'Créer sur cet iPhone',
      renewOnDeviceAction: 'Recréer sur cet iPhone',
      createOnDeviceSubtitle:
          'Génère et installe automatiquement le Pairing File dans RewindBox via les Réglages iOS.',
      ios27RequiredNote:
          'La création directe sur cet iPhone nécessite iOS 27 ou plus. Sur iOS 17.4 à 26, importez votre fichier .mobiledevicepairing ci-dessous.',
      stepPreparing: 'Préparation du service de jumelage local…',
      stepWaitingForSettings:
          '1. Ouvrez l’app Réglages depuis l’écran d’accueil de l’iPhone.\n2. Touchez Confidentialité et sécurité → Mode développeur.\n3. Touchez Jumeler avec RewindBox, puis choisissez « RewindBox ».',
      stepPinReady: 'Saisissez ce code à 6 chiffres dans Réglages iOS :',
      stepCompleting: 'Validation et installation privée du Pairing File…',
      createdAndInstalled:
          'Pairing File créé et installé automatiquement dans RewindBox.',
      cancelled: 'Jumelage annulé.',
      cancelAction: 'Annuler',
      retryAction: 'Réessayer',
      pinNotificationBody: 'Code de jumelage : %@',
      doneNotificationBody:
          'Pairing File installé dans RewindBox. Vous pouvez revenir dans l’application.',
      testLocalDevVpnAction: 'Tester LocalDevVPN',
      localDevVpnReachable: 'LocalDevVPN joignable (10.7.0.1:49152).',
      localDevVpnUnreachable:
          'LocalDevVPN non détecté. Activez LocalDevVPN avant de lancer un jeu JIT.',
      manualImportSection: 'Import manuel',
      troubleshootingExpiredNote:
          'Si le JIT échoue alors que LocalDevVPN est actif (ex. après un changement de code de verrouillage), recréez ou réimportez votre Pairing File ici.',
    },
    'de': {
      title: 'Pairing-Datei',
      configured: 'Konfiguriert',
      notConfigured: 'Nicht konfiguriert',
      configuredSubtitle:
          'Bereit für JIT-Emulatoren (RSwitch, ARMSX2, RPCS3, XeniOS und weitere). Öffnen zum Testen, Erneuern oder Ersetzen.',
      notConfiguredSubtitle:
          'Erforderlich für JIT-Emulatoren (RSwitch, ARMSX2, RPCS3, XeniOS und weitere). Öffnen zum Erstellen oder Importieren.',
      importAction: '.mobiledevicepairing importieren',
      replaceAction: 'Durch .mobiledevicepairing ersetzen',
      pickerTitle: 'Pairing-Datei auswählen',
      imported: 'Pairing-Datei erfolgreich importiert.',
      replaced: 'Pairing-Datei erfolgreich ersetzt.',
      invalidExtension: 'Bitte wähle eine .mobiledevicepairing-Datei aus.',
      invalidFile: 'Die ausgewählte Pairing-Datei ist leer oder ungültig.',
      remotePairingRequired:
          'Dies ist eine veraltete Lockdown-Datei. RewindBox benötigt eine Remote-Pairing-Datei mit identifier, public_key und private_key.',
      importFailed: 'Die Pairing-Datei konnte nicht importiert werden.',
      setupTitle: 'Pairing-Datei',
      setupBody:
          'Die Pairing-Datei ist für JIT-Emulatoren erforderlich. Erstelle sie direkt auf diesem iPhone (iOS 27+) oder importiere einmal eine .mobiledevicepairing-Datei. Sie bleibt privat in RewindBox und kann nicht exportiert werden.',
      chooseFile: 'Pairing-Datei auswählen',
      later: 'Später',
      checking: 'Pairing-Datei wird geprüft…',
      jitRequired:
          'Zum Starten kompatibler JIT-Emulatoren ist eine Pairing-Datei erforderlich.',
      screenSubtitle:
          'Verwalte die private Remote-Pairing-Datei für JIT in RewindBox.',
      statusInstalled: 'Installiert und gültig für RewindBox',
      statusMissing: 'Fehlt oder ungültig',
      privateOnlyNote:
          'Ausschließlich in RewindBox gespeichert und von Backups ausgeschlossen. Kein Export möglich.',
      createOnDeviceAction: 'Auf diesem iPhone erstellen',
      renewOnDeviceAction: 'Auf diesem iPhone neu erstellen',
      createOnDeviceSubtitle:
          'Erstellt und installiert die Pairing-Datei automatisch über die iOS-Einstellungen.',
      ios27RequiredNote:
          'Die direkte Erstellung erfordert iOS 27 oder neuer. Importiere auf iOS 17.4–26 deine .mobiledevicepairing-Datei unten.',
      stepPreparing: 'Lokaler Pairing-Dienst wird vorbereitet…',
      stepWaitingForSettings:
          '1. Öffne die App „Einstellungen“ auf dem iPhone-Home-Bildschirm.\n2. Tippe auf Datenschutz & Sicherheit → Entwicklermodus.\n3. Tippe auf Mit RewindBox koppeln und wähle „RewindBox“.',
      stepPinReady: 'Gib diesen 6-stelligen Code in den iOS-Einstellungen ein:',
      stepCompleting: 'Pairing-Datei wird geprüft und privat installiert…',
      createdAndInstalled:
          'Pairing-Datei erstellt und automatisch in RewindBox installiert.',
      cancelled: 'Kopplung abgebrochen.',
      cancelAction: 'Abbrechen',
      retryAction: 'Erneut versuchen',
      pinNotificationBody: 'Pairing-Code: %@',
      doneNotificationBody: 'Pairing-Datei in RewindBox installiert.',
      testLocalDevVpnAction: 'LocalDevVPN testen',
      localDevVpnReachable: 'LocalDevVPN erreichbar (10.7.0.1:49152).',
      localDevVpnUnreachable:
          'LocalDevVPN nicht erkannt. Verbinde LocalDevVPN vor dem Start eines JIT-Spiels.',
      manualImportSection: 'Manueller Import',
      troubleshootingExpiredNote:
          'Wenn JIT bei aktivem LocalDevVPN fehlschlägt (z. B. nach Änderung des Gerätecodes), erstelle oder importiere die Pairing-Datei hier neu.',
    },
    'es': {
      title: 'Archivo de emparejamiento',
      configured: 'Configurado',
      notConfigured: 'Sin configurar',
      configuredSubtitle:
          'Listo para emuladores JIT (RSwitch, ARMSX2, RPCS3, XeniOS y otros). Abre para probar, renovar o reemplazar.',
      notConfiguredSubtitle:
          'Esencial para emuladores JIT (RSwitch, ARMSX2, RPCS3, XeniOS y otros). Abre para crear o importar.',
      importAction: 'Importar .mobiledevicepairing',
      replaceAction: 'Reemplazar por .mobiledevicepairing',
      pickerTitle: 'Selecciona el archivo de emparejamiento',
      imported: 'Archivo de emparejamiento importado correctamente.',
      replaced: 'Archivo de emparejamiento reemplazado correctamente.',
      invalidExtension: 'Selecciona un archivo .mobiledevicepairing.',
      invalidFile:
          'El archivo de emparejamiento seleccionado está vacío o no es válido.',
      remotePairingRequired:
          'Este archivo usa el formato Lockdown antiguo. RewindBox necesita un archivo Remote Pairing con identifier, public_key y private_key.',
      importFailed: 'No se pudo importar el archivo de emparejamiento.',
      setupTitle: 'Archivo de emparejamiento',
      setupBody:
          'El archivo de emparejamiento es necesario para emuladores JIT. Créalo en este iPhone (iOS 27+) o importa tu .mobiledevicepairing una vez. Es privado dentro de RewindBox y no se puede exportar.',
      chooseFile: 'Elegir archivo de emparejamiento',
      later: 'Más tarde',
      checking: 'Comprobando el archivo de emparejamiento…',
      jitRequired:
          'Se necesita un archivo de emparejamiento para iniciar emuladores JIT compatibles.',
      screenSubtitle:
          'Gestiona el archivo Remote Pairing privado de RewindBox para JIT.',
      statusInstalled: 'Instalado y válido para RewindBox',
      statusMissing: 'Falta o no es válido',
      privateOnlyNote:
          'Guardado solo en RewindBox y excluido de copias de seguridad. Exportación desactivada.',
      createOnDeviceAction: 'Crear en este iPhone',
      renewOnDeviceAction: 'Volver a crear en este iPhone',
      createOnDeviceSubtitle:
          'Genera e instala automáticamente el archivo usando Ajustes de iOS.',
      ios27RequiredNote:
          'La creación directa requiere iOS 27 o posterior. En iOS 17.4–26, importa tu archivo .mobiledevicepairing abajo.',
      stepPreparing: 'Preparando servicio de emparejamiento local…',
      stepWaitingForSettings:
          '1. Abre la app Ajustes desde la pantalla de inicio del iPhone.\n2. Toca Privacidad y seguridad → Modo de desarrollador.\n3. Toca Emparejar con RewindBox y elige «RewindBox».',
      stepPinReady: 'Introduce este código de 6 dígitos en Ajustes de iOS:',
      stepCompleting: 'Validando e instalando en privado…',
      createdAndInstalled:
          'Archivo de emparejamiento creado e instalado automáticamente en RewindBox.',
      cancelled: 'Emparejamiento cancelado.',
      cancelAction: 'Cancelar',
      retryAction: 'Reintentar',
      pinNotificationBody: 'Código de emparejamiento: %@',
      doneNotificationBody: 'Archivo de emparejamiento instalado en RewindBox.',
      testLocalDevVpnAction: 'Probar LocalDevVPN',
      localDevVpnReachable: 'LocalDevVPN accesible (10.7.0.1:49152).',
      localDevVpnUnreachable:
          'LocalDevVPN no detectado. Activa LocalDevVPN antes de iniciar un juego JIT.',
      manualImportSection: 'Importación manual',
      troubleshootingExpiredNote:
          'Si JIT falla con LocalDevVPN activo (p. ej. tras cambiar el código), vuelve a crear o importar el archivo aquí.',
    },
    'id': {
      title: 'File Pairing',
      configured: 'Dikonfigurasi',
      notConfigured: 'Belum dikonfigurasi',
      configuredSubtitle:
          'Siap untuk emulator JIT (RSwitch, ARMSX2, RPCS3, XeniOS, dan lainnya). Buka untuk uji, buat ulang, atau ganti.',
      notConfiguredSubtitle:
          'Wajib untuk emulator JIT (RSwitch, ARMSX2, RPCS3, XeniOS, dan lainnya). Buka untuk membuat atau mengimpor.',
      importAction: 'Impor .mobiledevicepairing',
      replaceAction: 'Ganti dengan .mobiledevicepairing',
      pickerTitle: 'Pilih File Pairing Anda',
      imported: 'File Pairing berhasil diimpor.',
      replaced: 'File Pairing berhasil diganti.',
      invalidExtension: 'Silakan pilih file .mobiledevicepairing.',
      invalidFile: 'File Pairing yang dipilih kosong atau tidak valid.',
      remotePairingRequired:
          'Ini adalah file Lockdown lama. RewindBox memerlukan file Remote Pairing dengan identifier, public_key, dan private_key.',
      importFailed: 'File Pairing tidak dapat diimpor.',
      setupTitle: 'File Pairing',
      setupBody:
          'File Pairing diperlukan untuk emulator JIT. Buat langsung di iPhone ini (iOS 27+) atau impor .mobiledevicepairing sekali. Tersimpan privat di RewindBox dan tidak dapat diekspor.',
      chooseFile: 'Pilih File Pairing',
      later: 'Nanti',
      checking: 'Memeriksa File Pairing…',
      jitRequired:
          'File Pairing diperlukan untuk menjalankan emulator JIT yang kompatibel.',
      screenSubtitle:
          'Kelola file Remote Pairing privat RewindBox untuk JIT.',
      statusInstalled: 'Terpasang dan valid untuk RewindBox',
      statusMissing: 'Hilang atau tidak valid',
      privateOnlyNote:
          'Hanya disimpan di RewindBox dan dikecualikan dari cadangan. Tidak dapat diekspor.',
      createOnDeviceAction: 'Buat di iPhone ini',
      renewOnDeviceAction: 'Buat ulang di iPhone ini',
      createOnDeviceSubtitle:
          'Membuat dan memasang otomatis melalui Pengaturan iOS.',
      ios27RequiredNote:
          'Pembuatan langsung memerlukan iOS 27 atau lebih baru. Di iOS 17.4–26, impor file .mobiledevicepairing di bawah.',
      stepPreparing: 'Menyiapkan layanan pairing lokal…',
      stepWaitingForSettings:
          '1. Buka aplikasi Pengaturan dari Layar Utama iPhone.\n2. Ketuk Privasi & Keamanan → Mode Pengembang.\n3. Ketuk Pasangkan dengan RewindBox, lalu pilih “RewindBox”.',
      stepPinReady: 'Masukkan kode 6 digit ini di Pengaturan iOS:',
      stepCompleting: 'Memvalidasi dan memasang secara privat…',
      createdAndInstalled:
          'File Pairing dibuat dan dipasang otomatis di RewindBox.',
      cancelled: 'Pairing dibatalkan.',
      cancelAction: 'Batal',
      retryAction: 'Coba lagi',
      pinNotificationBody: 'Kode pairing: %@',
      doneNotificationBody: 'File Pairing terpasang di RewindBox.',
      testLocalDevVpnAction: 'Uji LocalDevVPN',
      localDevVpnReachable: 'LocalDevVPN terjangkau (10.7.0.1:49152).',
      localDevVpnUnreachable:
          'LocalDevVPN tidak terdeteksi. Hubungkan LocalDevVPN sebelum menjalankan game JIT.',
      manualImportSection: 'Impor manual',
      troubleshootingExpiredNote:
          'Jika JIT gagal saat LocalDevVPN aktif (mis. setelah mengubah kode sandi), buat ulang atau impor ulang File Pairing di sini.',
    },
    'it': {
      title: 'File di abbinamento',
      configured: 'Configurato',
      notConfigured: 'Non configurato',
      configuredSubtitle:
          'Pronto per gli emulatori JIT (RSwitch, ARMSX2, RPCS3, XeniOS e altri). Apri per testare, rinnovare o sostituire.',
      notConfiguredSubtitle:
          'Essenziale per gli emulatori JIT (RSwitch, ARMSX2, RPCS3, XeniOS e altri). Apri per creare o importare.',
      importAction: 'Importa .mobiledevicepairing',
      replaceAction: 'Sostituisci con .mobiledevicepairing',
      pickerTitle: 'Seleziona il file di abbinamento',
      imported: 'File di abbinamento importato correttamente.',
      replaced: 'File di abbinamento sostituito correttamente.',
      invalidExtension: 'Seleziona un file .mobiledevicepairing.',
      invalidFile:
          'Il file di abbinamento selezionato è vuoto o non valido.',
      remotePairingRequired:
          'Questo è un vecchio file Lockdown. RewindBox richiede un file Remote Pairing con identifier, public_key e private_key.',
      importFailed: 'Impossibile importare il file di abbinamento.',
      setupTitle: 'File di abbinamento',
      setupBody:
          'Il file di abbinamento è richiesto per gli emulatori JIT. Crealo su questo iPhone (iOS 27+) o importa il tuo .mobiledevicepairing una volta. Resta privato in RewindBox e non può essere esportato.',
      chooseFile: 'Scegli file di abbinamento',
      later: 'Più tardi',
      checking: 'Verifica del file di abbinamento…',
      jitRequired:
          'È necessario un file di abbinamento per avviare emulatori JIT compatibili.',
      screenSubtitle:
          'Gestisci il file Remote Pairing privato di RewindBox per il JIT.',
      statusInstalled: 'Installato e valido per RewindBox',
      statusMissing: 'Mancante o non valido',
      privateOnlyNote:
          'Salvato solo in RewindBox ed escluso dai backup. Esportazione disabilitata.',
      createOnDeviceAction: 'Crea su questo iPhone',
      renewOnDeviceAction: 'Ricrea su questo iPhone',
      createOnDeviceSubtitle:
          'Genera e installa automaticamente tramite Impostazioni iOS.',
      ios27RequiredNote:
          'La creazione diretta richiede iOS 27 o successivo. Su iOS 17.4–26, importa il file .mobiledevicepairing qui sotto.',
      stepPreparing: 'Preparazione servizio di abbinamento locale…',
      stepWaitingForSettings:
          '1. Apri l’app Impostazioni dalla schermata Home dell’iPhone.\n2. Tocca Privacy e sicurezza → Modalità sviluppatore.\n3. Tocca Abbina con RewindBox, quindi scegli «RewindBox».',
      stepPinReady: 'Inserisci questo codice a 6 cifre in Impostazioni iOS:',
      stepCompleting: 'Validazione e installazione privata…',
      createdAndInstalled:
          'File di abbinamento creato e installato automaticamente in RewindBox.',
      cancelled: 'Abbinamento annullato.',
      cancelAction: 'Annulla',
      retryAction: 'Riprova',
      pinNotificationBody: 'Codice di abbinamento: %@',
      doneNotificationBody: 'File di abbinamento installato in RewindBox.',
      testLocalDevVpnAction: 'Testa LocalDevVPN',
      localDevVpnReachable: 'LocalDevVPN raggiungibile (10.7.0.1:49152).',
      localDevVpnUnreachable:
          'LocalDevVPN non rilevato. Attiva LocalDevVPN prima di avviare un gioco JIT.',
      manualImportSection: 'Importazione manuale',
      troubleshootingExpiredNote:
          'Se il JIT fallisce con LocalDevVPN attivo (es. dopo aver cambiato il codice), ricrea o reimporta il file qui.',
    },
    'ja': {
      title: 'ペアリングファイル',
      configured: '設定済み',
      notConfigured: '未設定',
      configuredSubtitle:
          'JIT が必要なエミュレーターで使用できます。開いてテスト・再作成・置換できます。',
      notConfiguredSubtitle:
          'JIT が必要なエミュレーターに不可欠です。開いて作成または読み込んでください。',
      importAction: '.mobiledevicepairing を読み込む',
      replaceAction: '.mobiledevicepairing で置き換える',
      pickerTitle: 'ペアリングファイルを選択',
      imported: 'ペアリングファイルを読み込みました。',
      replaced: 'ペアリングファイルを置き換えました。',
      invalidExtension: '.mobiledevicepairing ファイルを選択してください。',
      invalidFile: '選択したペアリングファイルが空か、無効です。',
      remotePairingRequired:
          'これは古い Lockdown ファイルです。RewindBox には identifier、public_key、private_key を含む Remote Pairing ファイルが必要です。',
      importFailed: 'ペアリングファイルを読み込めませんでした。',
      setupTitle: 'ペアリングファイル',
      setupBody:
          'JIT エミュレーターにはペアリングファイルが必要です。この iPhone で直接作成（iOS 27+）するか、.mobiledevicepairing を一度読み込んでください。RewindBox 内に非公開で保存され、書き出しはできません。',
      chooseFile: 'ペアリングファイルを選択',
      later: '後で',
      checking: 'ペアリングファイルを確認中…',
      jitRequired:
          '対応する JIT エミュレーターを起動するにはペアリングファイルが必要です。',
      screenSubtitle:
          'RewindBox が JIT に使う非公開の Remote Pairing ファイルを管理します。',
      statusInstalled: 'インストール済み・有効',
      statusMissing: '未設定または無効',
      privateOnlyNote:
          'RewindBox 内にのみ保存され、バックアップから除外されます。エクスポート不可。',
      createOnDeviceAction: 'この iPhone で作成',
      renewOnDeviceAction: 'この iPhone で再作成',
      createOnDeviceSubtitle: 'iOS の「設定」を使って自動作成・自動インストールします。',
      ios27RequiredNote:
          '端末内での直接作成には iOS 27 以降が必要です。iOS 17.4〜26 では下の .mobiledevicepairing 読み込みをご利用ください。',
      stepPreparing: 'ローカルペアリングサービスを準備中…',
      stepWaitingForSettings:
          '1. iPhone のホーム画面から「設定」アプリを開きます。\n2. 「プライバシーとセキュリティ」→「デベロッパモード」をタップします。\n3. 「RewindBox とペアリング」をタップし、「RewindBox」を選択します。',
      stepPinReady: 'iOS の「設定」にこの 6 桁のコードを入力してください：',
      stepCompleting: 'ペアリングファイルを検証して非公開でインストール中…',
      createdAndInstalled:
          'ペアリングファイルを作成し、RewindBox に自動インストールしました。',
      cancelled: 'ペアリングをキャンセルしました。',
      cancelAction: 'キャンセル',
      retryAction: '再試行',
      pinNotificationBody: 'ペアリングコード: %@',
      doneNotificationBody: 'RewindBox にペアリングファイルをインストールしました。',
      testLocalDevVpnAction: 'LocalDevVPN をテスト',
      localDevVpnReachable: 'LocalDevVPN に接続できます (10.7.0.1:49152)。',
      localDevVpnUnreachable:
          'LocalDevVPN が検出されません。JIT ゲーム起動前に接続してください。',
      manualImportSection: '手動インポート',
      troubleshootingExpiredNote:
          'LocalDevVPN が接続中なのに JIT が失敗する場合（パスコード変更後など）は、ここで再作成または再読み込みしてください。',
    },
    'ko': {
      title: '페어링 파일',
      configured: '설정됨',
      notConfigured: '설정되지 않음',
      configuredSubtitle:
          'JIT가 필요한 에뮬레이터에서 사용할 준비가 되었습니다. 열어 테스트·재생성·교체할 수 있습니다.',
      notConfiguredSubtitle:
          'JIT가 필요한 에뮬레이터에 필수입니다. 열어 생성하거나 가져오세요.',
      importAction: '.mobiledevicepairing 가져오기',
      replaceAction: '.mobiledevicepairing으로 교체',
      pickerTitle: '페어링 파일 선택',
      imported: '페어링 파일을 성공적으로 가져왔습니다.',
      replaced: '페어링 파일을 성공적으로 교체했습니다.',
      invalidExtension: '.mobiledevicepairing 파일을 선택하세요.',
      invalidFile: '선택한 페어링 파일이 비어 있거나 올바르지 않습니다.',
      remotePairingRequired:
          '이전 Lockdown 파일입니다. RewindBox에는 identifier, public_key, private_key가 포함된 Remote Pairing 파일이 필요합니다.',
      importFailed: '페어링 파일을 가져올 수 없습니다.',
      setupTitle: '페어링 파일',
      setupBody:
          'JIT 에뮬레이터에는 페어링 파일이 필요합니다. 이 iPhone에서 직접 만들거나(iOS 27+) .mobiledevicepairing 파일을 한 번 가져오세요. RewindBox 내부에 비공개로 저장되며 내보낼 수 없습니다.',
      chooseFile: '페어링 파일 선택',
      later: '나중에',
      checking: '페어링 파일 확인 중…',
      jitRequired:
          '호환되는 JIT 에뮬레이터를 실행하려면 페어링 파일이 필요합니다.',
      screenSubtitle:
          'RewindBox가 JIT에 사용하는 비공개 Remote Pairing 파일을 관리합니다.',
      statusInstalled: '설치됨 및 유효함',
      statusMissing: '없거나 유효하지 않음',
      privateOnlyNote:
          'RewindBox 내부에만 저장되며 백업에서 제외됩니다. 내보내기 불가.',
      createOnDeviceAction: '이 iPhone에서 만들기',
      renewOnDeviceAction: '이 iPhone에서 다시 만들기',
      createOnDeviceSubtitle: 'iOS 설정을 통해 자동으로 생성 및 설치합니다.',
      ios27RequiredNote:
          '기기 내 직접 생성은 iOS 27 이상이 필요합니다. iOS 17.4–26에서는 아래에서 .mobiledevicepairing 파일을 가져오세요.',
      stepPreparing: '로컬 페어링 서비스 준비 중…',
      stepWaitingForSettings:
          '1. iPhone 홈 화면에서 설정 앱을 엽니다.\n2. 개인정보 보호 및 보안 → 개발자 모드를 탭합니다.\n3. RewindBox와 페어링을 탭한 다음 “RewindBox”를 선택합니다.',
      stepPinReady: 'iOS 설정에 이 6자리 코드를 입력하세요:',
      stepCompleting: '검증 및 비공개 설치 중…',
      createdAndInstalled:
          '페어링 파일이 생성되어 RewindBox에 자동 설치되었습니다.',
      cancelled: '페어링이 취소되었습니다.',
      cancelAction: '취소',
      retryAction: '다시 시도',
      pinNotificationBody: '페어링 코드: %@',
      doneNotificationBody: 'RewindBox에 페어링 파일이 설치되었습니다.',
      testLocalDevVpnAction: 'LocalDevVPN 테스트',
      localDevVpnReachable: 'LocalDevVPN 연결됨 (10.7.0.1:49152).',
      localDevVpnUnreachable:
          'LocalDevVPN이 감지되지 않았습니다. JIT 게임 실행 전에 연결하세요.',
      manualImportSection: '수동 가져오기',
      troubleshootingExpiredNote:
          'LocalDevVPN이 켜져 있는데 JIT가 실패하면(예: 암호 변경 후) 여기서 다시 만들거나 가져오세요.',
    },
    'pt': {
      title: 'Arquivo de emparelhamento',
      configured: 'Configurado',
      notConfigured: 'Não configurado',
      configuredSubtitle:
          'Pronto para emuladores JIT (RSwitch, ARMSX2, RPCS3, XeniOS e outros). Abra para testar, recriar ou substituir.',
      notConfiguredSubtitle:
          'Essencial para emuladores JIT (RSwitch, ARMSX2, RPCS3, XeniOS e outros). Abra para criar ou importar.',
      importAction: 'Importar .mobiledevicepairing',
      replaceAction: 'Substituir por .mobiledevicepairing',
      pickerTitle: 'Selecione o arquivo de emparelhamento',
      imported: 'Arquivo de emparelhamento importado com sucesso.',
      replaced: 'Arquivo de emparelhamento substituído com sucesso.',
      invalidExtension: 'Selecione um arquivo .mobiledevicepairing.',
      invalidFile:
          'O arquivo de emparelhamento selecionado está vazio ou é inválido.',
      remotePairingRequired:
          'Este é um arquivo Lockdown antigo. O RewindBox precisa de um arquivo Remote Pairing com identifier, public_key e private_key.',
      importFailed: 'Não foi possível importar o arquivo de emparelhamento.',
      setupTitle: 'Arquivo de emparelhamento',
      setupBody:
          'O arquivo de emparelhamento é necessário para emuladores JIT. Crie diretamente neste iPhone (iOS 27+) ou importe seu .mobiledevicepairing uma vez. Fica privado no RewindBox e não pode ser exportado.',
      chooseFile: 'Escolher arquivo de emparelhamento',
      later: 'Mais tarde',
      checking: 'Verificando o arquivo de emparelhamento…',
      jitRequired:
          'É necessário um arquivo de emparelhamento para iniciar emuladores JIT compatíveis.',
      screenSubtitle:
          'Gerencie o arquivo Remote Pairing privado usado pelo RewindBox para JIT.',
      statusInstalled: 'Instalado e válido para o RewindBox',
      statusMissing: 'Ausente ou inválido',
      privateOnlyNote:
          'Armazenado apenas no RewindBox e excluído dos backups. Exportação desativada.',
      createOnDeviceAction: 'Criar neste iPhone',
      renewOnDeviceAction: 'Recriar neste iPhone',
      createOnDeviceSubtitle:
          'Gera e instala automaticamente usando os Ajustes do iOS.',
      ios27RequiredNote:
          'A criação direta requer iOS 27 ou posterior. No iOS 17.4–26, importe seu arquivo .mobiledevicepairing abaixo.',
      stepPreparing: 'Preparando serviço de emparelhamento local…',
      stepWaitingForSettings:
          '1. Abra o app Ajustes na Tela de Início do iPhone.\n2. Toque em Privacidade e Segurança → Modo de Desenvolvedor.\n3. Toque em Emparelhar com RewindBox e escolha «RewindBox».',
      stepPinReady: 'Digite este código de 6 dígitos nos Ajustes do iOS:',
      stepCompleting: 'Validando e instalando em privado…',
      createdAndInstalled:
          'Arquivo de emparelhamento criado e instalado automaticamente no RewindBox.',
      cancelled: 'Emparelhamento cancelado.',
      cancelAction: 'Cancelar',
      retryAction: 'Tentar novamente',
      pinNotificationBody: 'Código de emparelhamento: %@',
      doneNotificationBody: 'Arquivo de emparelhamento instalado no RewindBox.',
      testLocalDevVpnAction: 'Testar LocalDevVPN',
      localDevVpnReachable: 'LocalDevVPN acessível (10.7.0.1:49152).',
      localDevVpnUnreachable:
          'LocalDevVPN não detectado. Ative o LocalDevVPN antes de iniciar um jogo JIT.',
      manualImportSection: 'Importação manual',
      troubleshootingExpiredNote:
          'Se o JIT falhar com o LocalDevVPN ativo (ex.: após alterar a senha), recrie ou reimporte o arquivo aqui.',
    },
    'ru': {
      title: 'Файл сопряжения',
      configured: 'Настроен',
      notConfigured: 'Не настроен',
      configuredSubtitle:
          'Готов для эмуляторов с JIT (RSwitch, ARMSX2, RPCS3, XeniOS и др.). Откройте, чтобы проверить, пересоздать или заменить.',
      notConfiguredSubtitle:
          'Необходим для эмуляторов с JIT (RSwitch, ARMSX2, RPCS3, XeniOS и др.). Откройте, чтобы создать или импортировать.',
      importAction: 'Импортировать .mobiledevicepairing',
      replaceAction: 'Заменить на .mobiledevicepairing',
      pickerTitle: 'Выберите файл сопряжения',
      imported: 'Файл сопряжения успешно импортирован.',
      replaced: 'Файл сопряжения успешно заменён.',
      invalidExtension: 'Выберите файл .mobiledevicepairing.',
      invalidFile: 'Выбранный файл сопряжения пуст или недействителен.',
      remotePairingRequired:
          'Это устаревший файл Lockdown. RewindBox нужен файл Remote Pairing с полями identifier, public_key и private_key.',
      importFailed: 'Не удалось импортировать файл сопряжения.',
      setupTitle: 'Файл сопряжения',
      setupBody:
          'Файл сопряжения нужен для эмуляторов с JIT. Создайте его прямо на этом iPhone (iOS 27+) или один раз импортируйте .mobiledevicepairing. Он хранится приватно в RewindBox и не экспортируется.',
      chooseFile: 'Выбрать файл сопряжения',
      later: 'Позже',
      checking: 'Проверка файла сопряжения…',
      jitRequired:
          'Для запуска совместимых JIT-эмуляторов требуется файл сопряжения.',
      screenSubtitle:
          'Управление приватным файлом Remote Pairing для JIT в RewindBox.',
      statusInstalled: 'Установлен и действителен для RewindBox',
      statusMissing: 'Отсутствует или недействителен',
      privateOnlyNote:
          'Хранится только в RewindBox и исключён из резервных копий. Экспорт отключён.',
      createOnDeviceAction: 'Создать на этом iPhone',
      renewOnDeviceAction: 'Пересоздать на этом iPhone',
      createOnDeviceSubtitle:
          'Автоматически создаёт и устанавливает файл через Настройки iOS.',
      ios27RequiredNote:
          'Создание на устройстве требует iOS 27 или новее. На iOS 17.4–26 импортируйте файл .mobiledevicepairing ниже.',
      stepPreparing: 'Подготовка локальной службы сопряжения…',
      stepWaitingForSettings:
          '1. Откройте приложение «Настройки» на экране «Домой» iPhone.\n2. Нажмите «Конфиденциальность и безопасность» → «Режим разработчика».\n3. Нажмите «Сопряжение с RewindBox» и выберите «RewindBox».',
      stepPinReady: 'Введите этот 6-значный код в Настройках iOS:',
      stepCompleting: 'Проверка и приватная установка…',
      createdAndInstalled:
          'Файл сопряжения создан и автоматически установлен в RewindBox.',
      cancelled: 'Сопряжение отменено.',
      cancelAction: 'Отмена',
      retryAction: 'Повторить',
      pinNotificationBody: 'Код сопряжения: %@',
      doneNotificationBody: 'Файл сопряжения установлен в RewindBox.',
      testLocalDevVpnAction: 'Проверить LocalDevVPN',
      localDevVpnReachable: 'LocalDevVPN доступен (10.7.0.1:49152).',
      localDevVpnUnreachable:
          'LocalDevVPN не обнаружен. Подключите LocalDevVPN перед запуском JIT-игры.',
      manualImportSection: 'Ручной импорт',
      troubleshootingExpiredNote:
          'Если JIT не работает при активном LocalDevVPN (например, после смены код-пароля), пересоздайте или заново импортируйте файл здесь.',
    },
    'zh': {
      title: '配对文件',
      configured: '已配置',
      notConfigured: '未配置',
      configuredSubtitle:
          '可用于需要 JIT 的模拟器（RSwitch、ARMSX2、RPCS3、XeniOS 等）。打开以测试、重新创建或替换。',
      notConfiguredSubtitle:
          '启动需要 JIT 的模拟器所必需。打开以创建或导入。',
      importAction: '导入 .mobiledevicepairing',
      replaceAction: '替换为 .mobiledevicepairing',
      pickerTitle: '选择配对文件',
      imported: '配对文件导入成功。',
      replaced: '配对文件替换成功。',
      invalidExtension: '请选择 .mobiledevicepairing 文件。',
      invalidFile: '所选配对文件为空或无效。',
      remotePairingRequired:
          '这是旧版 Lockdown 文件。RewindBox 需要包含 identifier、public_key 和 private_key 的 Remote Pairing 文件。',
      importFailed: '无法导入配对文件。',
      setupTitle: '配对文件',
      setupBody:
          '需要 JIT 的模拟器必须使用配对文件。可在此 iPhone 上直接创建（iOS 27+），或导入一次 .mobiledevicepairing 文件。仅私密保存在 RewindBox 内，不可导出。',
      chooseFile: '选择配对文件',
      later: '稍后',
      checking: '正在检查配对文件…',
      jitRequired: '启动兼容的 JIT 模拟器需要配对文件。',
      screenSubtitle: '管理 RewindBox 专用的私有 Remote Pairing 配对文件。',
      statusInstalled: '已安装且对 RewindBox 有效',
      statusMissing: '缺失或无效',
      privateOnlyNote: '仅存储在 RewindBox 内，且不包含在备份中。无法导出。',
      createOnDeviceAction: '在此 iPhone 上创建',
      renewOnDeviceAction: '在此 iPhone 上重新创建',
      createOnDeviceSubtitle: '通过 iOS 设置自动生成并安装配对文件。',
      ios27RequiredNote:
          '设备端直接创建需要 iOS 27 或更高版本。在 iOS 17.4–26 上请在下方导入 .mobiledevicepairing 文件。',
      stepPreparing: '正在准备本地配对服务…',
      stepWaitingForSettings:
          '1. 从 iPhone 主屏幕打开“设置”应用。\n2. 轻点“隐私与安全性” → “开发者模式”。\n3. 轻点“与 RewindBox 配对”，然后选择“RewindBox”。',
      stepPinReady: '请在 iOS 设置中输入此 6 位代码：',
      stepCompleting: '正在验证并私密安装…',
      createdAndInstalled: '配对文件已创建并自动安装到 RewindBox。',
      cancelled: '已取消配对。',
      cancelAction: '取消',
      retryAction: '重试',
      pinNotificationBody: '配对码：%@',
      doneNotificationBody: '配对文件已安装到 RewindBox。',
      testLocalDevVpnAction: '测试 LocalDevVPN',
      localDevVpnReachable: 'LocalDevVPN 可连接 (10.7.0.1:49152)。',
      localDevVpnUnreachable:
          '未检测到 LocalDevVPN。启动 JIT 游戏前请先连接 LocalDevVPN。',
      manualImportSection: '手动导入',
      troubleshootingExpiredNote:
          '如果 LocalDevVPN 已连接但 JIT 失败（例如更改锁屏密码后），请在此重新创建或重新导入配对文件。',
    },
    'zh_Hant': {
      title: '配對檔案',
      configured: '已設定',
      notConfigured: '未設定',
      configuredSubtitle:
          '可用於需要 JIT 的模擬器（RSwitch、ARMSX2、RPCS3、XeniOS 等）。開啟以測試、重新建立或替換。',
      notConfiguredSubtitle:
          '啟動需要 JIT 的模擬器所必需。開啟以建立或匯入。',
      importAction: '匯入 .mobiledevicepairing',
      replaceAction: '替換為 .mobiledevicepairing',
      pickerTitle: '選擇配對檔案',
      imported: '配對檔案匯入成功。',
      replaced: '配對檔案替換成功。',
      invalidExtension: '請選擇 .mobiledevicepairing 檔案。',
      invalidFile: '所選配對檔案為空或無效。',
      remotePairingRequired:
          '這是舊版 Lockdown 檔案。RewindBox 需要包含 identifier、public_key 和 private_key 的 Remote Pairing 檔案。',
      importFailed: '無法匯入配對檔案。',
      setupTitle: '配對檔案',
      setupBody:
          '需要 JIT 的模擬器必須使用配對檔案。可在此 iPhone 上直接建立（iOS 27+），或匯入一次 .mobiledevicepairing 檔案。僅私密儲存在 RewindBox 內，無法匯出。',
      chooseFile: '選擇配對檔案',
      later: '稍後',
      checking: '正在檢查配對檔案…',
      jitRequired: '啟動相容的 JIT 模擬器需要配對檔案。',
      screenSubtitle: '管理 RewindBox 專用的私有 Remote Pairing 配對檔案。',
      statusInstalled: '已安裝且對 RewindBox 有效',
      statusMissing: '缺少或無效',
      privateOnlyNote: '僅儲存在 RewindBox 內，且不包含在備份中。無法匯出。',
      createOnDeviceAction: '在此 iPhone 上建立',
      renewOnDeviceAction: '在此 iPhone 上重新建立',
      createOnDeviceSubtitle: '透過 iOS 設定自動產生並安裝配對檔案。',
      ios27RequiredNote:
          '裝置端直接建立需要 iOS 27 或以上版本。在 iOS 17.4–26 上請在下方匯入 .mobiledevicepairing 檔案。',
      stepPreparing: '正在準備本機配對服務…',
      stepWaitingForSettings:
          '1. 從 iPhone 主畫面打開「設定」App。\n2. 點一下「隱私權與安全性」→「開發者模式」。\n3. 點一下「與 RewindBox 配對」，然後選擇「RewindBox」。',
      stepPinReady: '請在 iOS 設定中輸入此 6 位代碼：',
      stepCompleting: '正在驗證並私密安裝…',
      createdAndInstalled: '配對檔案已建立並自動安裝到 RewindBox。',
      cancelled: '已取消配對。',
      cancelAction: '取消',
      retryAction: '重試',
      pinNotificationBody: '配對碼：%@',
      doneNotificationBody: '配對檔案已安裝到 RewindBox。',
      testLocalDevVpnAction: '測試 LocalDevVPN',
      localDevVpnReachable: 'LocalDevVPN 可連線 (10.7.0.1:49152)。',
      localDevVpnUnreachable:
          '未偵測到 LocalDevVPN。啟動 JIT 遊戲前請先連接 LocalDevVPN。',
      manualImportSection: '手動匯入',
      troubleshootingExpiredNote:
          '如果 LocalDevVPN 已連線但 JIT 失敗（例如變更密碼後），請在此重新建立或重新匯入配對檔案。',
    },
  };
}
