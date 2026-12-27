import 'package:flutter/widgets.dart';

/// Texts for Settings › Tools › "RewindBox Center" in RewindBox's twelve
/// supported languages.
abstract final class RewindBoxCenterLocale {
  static const toolTitle = 'toolTitle';
  static const toolSubtitleNotConfigured = 'toolSubtitleNotConfigured';
  static const toolSubtitleReady = 'toolSubtitleReady';
  static const toolSubtitleSyncOn = 'toolSubtitleSyncOn';
  static const screenTitle = 'screenTitle';
  static const destinationTitle = 'destinationTitle';
  static const destinationNotLinked = 'destinationNotLinked';
  static const destinationSubtitle = 'destinationSubtitle';
  static const providerICloud = 'providerICloud';
  static const providerGoogleDrive = 'providerGoogleDrive';
  static const providerFiles = 'providerFiles';
  static const linkICloud = 'linkICloud';
  static const linkGoogleDrive = 'linkGoogleDrive';
  static const unlinkFolder = 'unlinkFolder';
  static const pickerHintTitle = 'pickerHintTitle';
  static const pickerHintBody = 'pickerHintBody';
  static const continueToPicker = 'continueToPicker';
  static const cancel = 'cancel';
  static const keepLocalTitle = 'keepLocalTitle';
  static const keepLocalSubtitle = 'keepLocalSubtitle';
  static const keepLocalRequiresFolder = 'keepLocalRequiresFolder';
  static const includedTitle = 'includedTitle';
  static const includeSaves = 'includeSaves';
  static const includeSavesSubtitle = 'includeSavesSubtitle';
  static const includeSavestates = 'includeSavestates';
  static const includeSavestatesSubtitle = 'includeSavestatesSubtitle';
  static const includeConfig = 'includeConfig';
  static const includeConfigSubtitle = 'includeConfigSubtitle';
  static const backupSectionTitle = 'backupSectionTitle';
  static const noBackupFound = 'noBackupFound';
  static const backupSummaryLine = 'backupSummaryLine';
  static const backupNotDownloaded = 'backupNotDownloaded';
  static const createOrReplaceBackup = 'createOrReplaceBackup';
  static const createOrReplaceHint = 'createOrReplaceHint';
  static const restoreBackup = 'restoreBackup';
  static const restoreFromFile = 'restoreFromFile';
  static const restoreDialogTitle = 'restoreDialogTitle';
  static const restoreDialogBody = 'restoreDialogBody';
  static const restoreAll = 'restoreAll';
  static const restoreSavesOnly = 'restoreSavesOnly';
  static const restoreConfigOnly = 'restoreConfigOnly';
  static const lastSyncLabel = 'lastSyncLabel';
  static const lastSyncErrorLabel = 'lastSyncErrorLabel';
  static const phaseScanning = 'phaseScanning';
  static const phaseArchiving = 'phaseArchiving';
  static const phaseUploading = 'phaseUploading';
  static const phaseDownloading = 'phaseDownloading';
  static const phaseVerifying = 'phaseVerifying';
  static const phaseRestoring = 'phaseRestoring';
  static const backupDone = 'backupDone';
  static const backupReplaced = 'backupReplaced';
  static const restoreDone = 'restoreDone';
  static const restoreDoneRestartHint = 'restoreDoneRestartHint';
  static const folderLinked = 'folderLinked';
  static const folderUnlinked = 'folderUnlinked';
  static const errorNoFolder = 'errorNoFolder';
  static const errorNoCategories = 'errorNoCategories';
  static const errorAccessLost = 'errorAccessLost';
  static const errorBackupMissing = 'errorBackupMissing';
  static const errorInvalidArchive = 'errorInvalidArchive';
  static const errorChecksum = 'errorChecksum';
  static const errorBusy = 'errorBusy';
  static const errorGeneric = 'errorGeneric';
  static const refresh = 'refresh';
  static const exportBackup = 'exportBackup';
  static const exportDone = 'exportDone';
  static const googleConnected = 'googleConnected';
  static const googleClientIdTitle = 'googleClientIdTitle';
  static const googleClientIdBody = 'googleClientIdBody';
  static const googleClientIdHint = 'googleClientIdHint';
  static const saveAndConnect = 'saveAndConnect';
  static const errorGoogleClientId = 'errorGoogleClientId';
  static const errorGoogleClientIdInvalid = 'errorGoogleClientIdInvalid';
  static const errorGoogleDrive = 'errorGoogleDrive';
  static const signingSectionTitle = 'signingSectionTitle';
  static const signingExpiresInDays = 'signingExpiresInDays';
  static const signingExpiresInOneDay = 'signingExpiresInOneDay';
  static const signingExpiresInHours = 'signingExpiresInHours';
  static const signingExpiresInOneHour = 'signingExpiresInOneHour';
  static const signingExpiresSoon = 'signingExpiresSoon';
  static const signingExpired = 'signingExpired';
  static const signingExpirationDate = 'signingExpirationDate';
  static const signingSignedOn = 'signingSignedOn';
  static const signingResignHint = 'signingResignHint';
  static const signingUnavailable = 'signingUnavailable';

  static const Map<String, Map<String, String>> values = {
    'en': {
      toolTitle: 'RewindBox Center',
      toolSubtitleNotConfigured:
          'Back up and restore saves, save states & settings to iCloud Drive or Google Drive',
      toolSubtitleReady:
          'Linked to {folder} ({provider}) — Tap to back up or restore',
      toolSubtitleSyncOn:
          'Local + Cloud active on {folder} ({provider})',
      screenTitle: 'RewindBox Center',
      destinationTitle: 'Cloud destination',
      destinationNotLinked: 'No folder linked yet',
      destinationSubtitle:
          'Pick an iCloud Drive folder through Apple Files or sign in directly to Google Drive. Works with SideStore and AltStore without paid entitlements.',
      providerICloud: 'iCloud Drive',
      providerGoogleDrive: 'Google Drive',
      providerFiles: 'Files',
      linkICloud: 'iCloud Drive',
      linkGoogleDrive: 'Google Drive',
      unlinkFolder: 'Unlink',
      pickerHintTitle: 'Choose your {provider} folder',
      pickerHintBody:
          'In Apple Files, open {provider}, tap the new folder (+) button to create "RewindBox Backup", enter it, then tap Open.',
      continueToPicker: 'Open Files',
      cancel: 'Cancel',
      keepLocalTitle: 'Keep in RewindBox and in the Cloud',
      keepLocalSubtitle:
          'Saves always stay inside RewindBox for offline play and are mirrored to your single Cloud backup after each game session.',
      keepLocalRequiresFolder: 'Link a Cloud folder first to enable sync.',
      includedTitle: 'Backup contents',
      includeSaves: 'Game saves',
      includeSavesSubtitle:
          'All embedded consoles (Libretro, 3DS, PS1, DS, GC/Wii, PS2, PS3, Xbox 360, Switch 1 & 2)',
      includeSavestates: 'Save states',
      includeSavestatesSubtitle:
          'Quick snapshots where supported (may increase backup size)',
      includeConfig: 'RewindBox configuration',
      includeConfigSubtitle:
          'App settings, engine configs, shortcuts & library database (no ROMs, BIOS, keys or tokens)',
      backupSectionTitle: 'Single Backup & Restore',
      noBackupFound: 'No RewindBox backup found in this folder yet.',
      backupSummaryLine:
          '{date} · {size} · {files} files ({saves} saves, {states} states, {config} config)',
      backupNotDownloaded:
          'Stored in the Cloud — it will download automatically when restoring.',
      createOrReplaceBackup: 'Create / Update Backup',
      createOrReplaceHint:
          'Replaces the previous Cloud backup atomically so your Cloud storage never fills up.',
      restoreBackup: 'Restore Backup',
      restoreFromFile: 'Restore from file…',
      restoreDialogTitle: 'Restore backup',
      restoreDialogBody:
          'Existing local files are copied to a safety folder before replacement. Choose what to restore from {source}:',
      restoreAll: 'Restore everything',
      restoreSavesOnly: 'Saves & Save States only',
      restoreConfigOnly: 'Configuration only',
      lastSyncLabel: 'Last Cloud backup: {date}',
      lastSyncErrorLabel: 'Last sync error: {error}',
      phaseScanning: 'Scanning RewindBox data…',
      phaseArchiving: 'Creating verified backup…',
      phaseUploading: 'Replacing Cloud backup…',
      phaseDownloading: 'Downloading from Cloud…',
      phaseVerifying: 'Verifying SHA-256 checksums…',
      phaseRestoring: 'Restoring files…',
      backupDone: 'Cloud backup created ({size}).',
      backupReplaced: 'Cloud backup updated and previous backup replaced ({size}).',
      restoreDone: 'Restored {files} files cleanly.',
      restoreDoneRestartHint: 'Restart RewindBox to reload restored settings and database.',
      folderLinked: 'Linked to {folder} ({provider}).',
      folderUnlinked: 'Cloud folder unlinked. Local saves remain untouched.',
      errorNoFolder: 'Link an iCloud Drive or Google Drive folder first.',
      errorNoCategories: 'Select at least one category to back up or restore.',
      errorAccessLost:
          'Access to the Cloud folder was lost. Tap iCloud Drive or Google Drive to relink it.',
      errorBackupMissing: 'No backup archive was found in the linked folder.',
      errorInvalidArchive: 'This backup file is invalid or unsupported.',
      errorChecksum: 'Backup integrity check failed. No local file was changed.',
      errorBusy: 'Another backup or restore is already running.',
      errorGeneric: 'Operation failed: {detail}',
      refresh: 'Refresh',
      exportBackup: 'Export to file…',
      exportDone: 'Backup exported ({size}).',
      googleConnected: 'Connected to Google Drive ({account}).',
      googleClientIdTitle: 'Google Drive OAuth Client ID',
      googleClientIdBody:
          'Paste a free Google Cloud iOS OAuth Client ID (with Google Drive API and drive.file scope enabled) to sign in directly from sideloaded builds.',
      googleClientIdHint: '123456-abc.apps.googleusercontent.com',
      saveAndConnect: 'Save & Connect',
      errorGoogleClientId: 'No Google Drive iOS OAuth Client ID is configured yet.',
      errorGoogleClientIdInvalid:
          'Enter a valid Google iOS Client ID ending in .apps.googleusercontent.com.',
      errorGoogleDrive: 'Google Drive error: {detail}',
      signingSectionTitle: 'App signing',
      signingExpiresInDays: 'Expires in {days} days',
      signingExpiresInOneDay: 'Expires in 1 day',
      signingExpiresInHours: 'Expires in {hours} hours',
      signingExpiresInOneHour: 'Expires in 1 hour',
      signingExpiresSoon: 'Expires in less than 1 hour',
      signingExpired: 'Expired',
      signingExpirationDate: 'Expires on {date}',
      signingSignedOn: 'Signed on {date}',
      signingResignHint:
          'Remember to re-sign RewindBox before it expires (and back up your saves below).',
      signingUnavailable:
          'No expiration profile detected (App Store, TestFlight, or permanent install).',
    },
    'fr': {
      toolTitle: 'RewindBox Center',
      toolSubtitleNotConfigured:
          'Sauvegarder et restaurer sauvegardes, save states et réglages vers iCloud Drive ou Google Drive',
      toolSubtitleReady:
          'Lié à {folder} ({provider}) — Touchez pour sauvegarder ou restaurer',
      toolSubtitleSyncOn:
          'Local + Cloud actif sur {folder} ({provider})',
      screenTitle: 'RewindBox Center',
      destinationTitle: 'Destination Cloud',
      destinationNotLinked: 'Aucun dossier lié pour l’instant',
      destinationSubtitle:
          'Choisissez un dossier iCloud Drive via Apple Fichiers ou connectez-vous directement à Google Drive. Compatible SideStore et AltStore sans entitlement payant.',
      providerICloud: 'iCloud Drive',
      providerGoogleDrive: 'Google Drive',
      providerFiles: 'Fichiers',
      linkICloud: 'iCloud Drive',
      linkGoogleDrive: 'Google Drive',
      unlinkFolder: 'Délier',
      pickerHintTitle: 'Choisir votre dossier {provider}',
      pickerHintBody:
          'Dans Apple Fichiers, ouvrez {provider}, touchez l’icône Nouveau dossier (+) pour créer « RewindBox Backup », entrez dedans, puis touchez Ouvrir.',
      continueToPicker: 'Ouvrir Fichiers',
      cancel: 'Annuler',
      keepLocalTitle: 'Garder dans RewindBox et dans le Cloud',
      keepLocalSubtitle:
          'Vos sauvegardes restent toujours dans RewindBox (jeu hors ligne intact) et sont copiées vers votre backup unique Cloud à la fin de chaque session.',
      keepLocalRequiresFolder: 'Liez d’abord un dossier Cloud pour activer la synchro.',
      includedTitle: 'Contenu du Backup',
      includeSaves: 'Sauvegardes de jeux',
      includeSavesSubtitle:
          'Toutes les consoles embarquées (Libretro, 3DS, PS1, DS, GC/Wii, PS2, PS3, Xbox 360, Switch 1 & 2)',
      includeSavestates: 'Save states',
      includeSavestatesSubtitle:
          'États rapides quand supportés (peut alourdir le backup)',
      includeConfig: 'Configuration RewindBox',
      includeConfigSubtitle:
          'Réglages, configs moteurs, raccourcis et base de bibliothèque (sans ROM, BIOS, clés ni jetons)',
      backupSectionTitle: 'Backup unique & Restauration',
      noBackupFound: 'Aucun backup RewindBox trouvé dans ce dossier.',
      backupSummaryLine:
          '{date} · {size} · {files} fichiers ({saves} sauv., {states} states, {config} config)',
      backupNotDownloaded:
          'Stocké dans le Cloud — il sera téléchargé automatiquement lors de la restauration.',
      createOrReplaceBackup: 'Créer / Mettre à jour le Backup',
      createOrReplaceHint:
          'Remplace atomiquement l’ancien backup pour ne jamais surcharger votre Cloud.',
      restoreBackup: 'Recharger / Restaurer le Backup',
      restoreFromFile: 'Restaurer depuis un fichier…',
      restoreDialogTitle: 'Restaurer le backup',
      restoreDialogBody:
          'Les fichiers locaux existants sont copiés dans un dossier de sécurité avant remplacement. Que voulez-vous restaurer depuis {source} ?',
      restoreAll: 'Tout restaurer',
      restoreSavesOnly: 'Sauvegardes & Save States uniquement',
      restoreConfigOnly: 'Configuration uniquement',
      lastSyncLabel: 'Dernier backup Cloud : {date}',
      lastSyncErrorLabel: 'Dernière erreur de synchro : {error}',
      phaseScanning: 'Analyse des données RewindBox…',
      phaseArchiving: 'Création du backup vérifié…',
      phaseUploading: 'Remplacement du backup Cloud…',
      phaseDownloading: 'Téléchargement depuis le Cloud…',
      phaseVerifying: 'Vérification des empreintes SHA-256…',
      phaseRestoring: 'Restauration des fichiers…',
      backupDone: 'Backup Cloud créé ({size}).',
      backupReplaced: 'Backup Cloud mis à jour (ancien backup remplacé, {size}).',
      restoreDone: '{files} fichiers restaurés proprement.',
      restoreDoneRestartHint: 'Redémarrez RewindBox pour recharger les réglages et la bibliothèque.',
      folderLinked: 'Lié à {folder} ({provider}).',
      folderUnlinked: 'Dossier Cloud délié. Vos sauvegardes locales sont intactes.',
      errorNoFolder: 'Liez d’abord un dossier iCloud Drive ou Google Drive.',
      errorNoCategories: 'Cochez au moins une catégorie à sauvegarder ou restaurer.',
      errorAccessLost:
          'L’accès au dossier Cloud a été perdu. Touchez iCloud Drive ou Google Drive pour le relier.',
      errorBackupMissing: 'Aucun fichier de backup trouvé dans le dossier lié.',
      errorInvalidArchive: 'Ce fichier de backup est invalide ou non supporté.',
      errorChecksum: 'Vérification d’intégrité échouée. Aucun fichier local n’a été modifié.',
      errorBusy: 'Une autre sauvegarde ou restauration est déjà en cours.',
      errorGeneric: 'Échec : {detail}',
      refresh: 'Actualiser',
      exportBackup: 'Exporter en fichier…',
      exportDone: 'Backup exporté ({size}).',
      googleConnected: 'Connecté à Google Drive ({account}).',
      googleClientIdTitle: 'ID client OAuth Google Drive',
      googleClientIdBody:
          'Collez un ID client OAuth iOS Google Cloud gratuit (API Google Drive et scope drive.file activés) pour vous connecter directement en sideload.',
      googleClientIdHint: '123456-abc.apps.googleusercontent.com',
      saveAndConnect: 'Enregistrer et connecter',
      errorGoogleClientId: 'Aucun ID client OAuth iOS Google Drive n’est encore configuré.',
      errorGoogleClientIdInvalid:
          'Saisissez un ID client iOS valide se terminant par .apps.googleusercontent.com.',
      errorGoogleDrive: 'Erreur Google Drive : {detail}',
      signingSectionTitle: 'Signature de l’application',
      signingExpiresInDays: 'Expire dans {days} jours',
      signingExpiresInOneDay: 'Expire dans 1 jour',
      signingExpiresInHours: 'Expire dans {hours} heures',
      signingExpiresInOneHour: 'Expire dans 1 heure',
      signingExpiresSoon: 'Expire dans moins d’une heure',
      signingExpired: 'Expirée',
      signingExpirationDate: 'Expire le {date}',
      signingSignedOn: 'Signée le {date}',
      signingResignHint:
          'Pensez à resigner RewindBox avant expiration (et sauvegardez vos données ci-dessous).',
      signingUnavailable:
          'Aucune date d’expiration détectée (App Store, TestFlight ou installation permanente).',
    },
    'de': {
      toolTitle: 'RewindBox Center',
      toolSubtitleNotConfigured:
          'Spielstände, Save States & Einstellungen in iCloud Drive oder Google Drive sichern und wiederherstellen',
      toolSubtitleReady:
          'Mit {folder} ({provider}) verknüpft — Zum Sichern oder Wiederherstellen tippen',
      toolSubtitleSyncOn:
          'Lokal + Cloud aktiv auf {folder} ({provider})',
      screenTitle: 'RewindBox Center',
      destinationTitle: 'Cloud-Ziel',
      destinationNotLinked: 'Noch kein Ordner verknüpft',
      destinationSubtitle:
          'Wähle über Apple Dateien einen iCloud Drive-Ordner oder melde dich direkt bei Google Drive an. Funktioniert mit SideStore und AltStore.',
      providerICloud: 'iCloud Drive',
      providerGoogleDrive: 'Google Drive',
      providerFiles: 'Dateien',
      linkICloud: 'iCloud Drive',
      linkGoogleDrive: 'Google Drive',
      unlinkFolder: 'Trennen',
      pickerHintTitle: '{provider}-Ordner wählen',
      pickerHintBody:
          'Öffne in Apple Dateien {provider}, tippe auf Neuer Ordner (+) für „RewindBox Backup“, öffne den Ordner und tippe auf Öffnen.',
      continueToPicker: 'Dateien öffnen',
      cancel: 'Abbrechen',
      keepLocalTitle: 'In RewindBox und in der Cloud behalten',
      keepLocalSubtitle:
          'Spielstände bleiben immer lokal in RewindBox und werden nach jeder Spielsitzung in dein einzelnes Cloud-Backup gespiegelt.',
      keepLocalRequiresFolder: 'Verknüpfe zuerst einen Cloud-Ordner.',
      includedTitle: 'Backup-Inhalt',
      includeSaves: 'Spielstände',
      includeSavesSubtitle:
          'Alle integrierten Konsolen (Libretro, 3DS, PS1, DS, GC/Wii, PS2, PS3, Xbox 360, Switch 1 & 2)',
      includeSavestates: 'Save States',
      includeSavestatesSubtitle:
          'Schnellspeicherpunkte (kann das Backup vergrößern)',
      includeConfig: 'RewindBox-Konfiguration',
      includeConfigSubtitle:
          'Einstellungen, Engine-Configs, Kürzel & Datenbank (ohne ROMs, BIOS, Keys oder Tokens)',
      backupSectionTitle: 'Einzel-Backup & Wiederherstellung',
      noBackupFound: 'Noch kein RewindBox-Backup in diesem Ordner gefunden.',
      backupSummaryLine:
          '{date} · {size} · {files} Dateien ({saves} Saves, {states} States, {config} Config)',
      backupNotDownloaded:
          'In der Cloud gespeichert — wird beim Wiederherstellen automatisch geladen.',
      createOrReplaceBackup: 'Backup erstellen / aktualisieren',
      createOrReplaceHint:
          'Ersetzt das vorherige Cloud-Backup atomar, damit dein Speicher nicht überläuft.',
      restoreBackup: 'Backup wiederherstellen',
      restoreFromFile: 'Aus Datei wiederherstellen…',
      restoreDialogTitle: 'Backup wiederherstellen',
      restoreDialogBody:
          'Vorhandene lokale Dateien werden vorher gesichert. Wähle, was aus {source} wiederhergestellt werden soll:',
      restoreAll: 'Alles wiederherstellen',
      restoreSavesOnly: 'Nur Spielstände & Save States',
      restoreConfigOnly: 'Nur Konfiguration',
      lastSyncLabel: 'Letztes Cloud-Backup: {date}',
      lastSyncErrorLabel: 'Letzter Sync-Fehler: {error}',
      phaseScanning: 'RewindBox-Daten werden geprüft…',
      phaseArchiving: 'Backup wird erstellt…',
      phaseUploading: 'Cloud-Backup wird ersetzt…',
      phaseDownloading: 'Aus der Cloud wird geladen…',
      phaseVerifying: 'SHA-256-Prüfsummen werden geprüft…',
      phaseRestoring: 'Dateien werden wiederhergestellt…',
      backupDone: 'Cloud-Backup erstellt ({size}).',
      backupReplaced: 'Cloud-Backup aktualisiert und altes ersetzt ({size}).',
      restoreDone: '{files} Dateien wiederhergestellt.',
      restoreDoneRestartHint: 'Starte RewindBox neu, um Einstellungen und Datenbank neu zu laden.',
      folderLinked: 'Verknüpft mit {folder} ({provider}).',
      folderUnlinked: 'Cloud-Ordner getrennt. Lokale Spielstände bleiben erhalten.',
      errorNoFolder: 'Verknüpfe zuerst einen iCloud Drive- oder Google Drive-Ordner.',
      errorNoCategories: 'Wähle mindestens eine Kategorie aus.',
      errorAccessLost:
          'Zugriff auf den Cloud-Ordner verloren. Tippe auf iCloud Drive oder Google Drive, um ihn neu zu verknüpfen.',
      errorBackupMissing: 'Kein Backup in diesem Ordner gefunden.',
      errorInvalidArchive: 'Diese Backup-Datei ist ungültig oder nicht unterstützt.',
      errorChecksum: 'Integritätsprüfung fehlgeschlagen. Nichts wurde verändert.',
      errorBusy: 'Ein anderes Backup oder eine Wiederherstellung läuft bereits.',
      errorGeneric: 'Fehler: {detail}',
      refresh: 'Aktualisieren',
      exportBackup: 'In Datei exportieren…',
      exportDone: 'Backup exportiert ({size}).',
      googleConnected: 'Mit Google Drive verbunden ({account}).',
      googleClientIdTitle: 'Google Drive OAuth-Client-ID',
      googleClientIdBody:
          'Füge eine kostenlose Google Cloud iOS-OAuth-Client-ID (Google Drive API & Scope drive.file) ein, um dich direkt anzumelden.',
      googleClientIdHint: '123456-abc.apps.googleusercontent.com',
      saveAndConnect: 'Speichern & verbinden',
      errorGoogleClientId: 'Noch keine Google Drive iOS-Client-ID konfiguriert.',
      errorGoogleClientIdInvalid:
          'Gib eine gültige iOS-Client-ID ein (.apps.googleusercontent.com).',
      errorGoogleDrive: 'Google Drive-Fehler: {detail}',
      signingSectionTitle: 'App-Signatur',
      signingExpiresInDays: 'Läuft in {days} Tagen ab',
      signingExpiresInOneDay: 'Läuft in 1 Tag ab',
      signingExpiresInHours: 'Läuft in {hours} Stunden ab',
      signingExpiresInOneHour: 'Läuft in 1 Stunde ab',
      signingExpiresSoon: 'Läuft in weniger als 1 Stunde ab',
      signingExpired: 'Abgelaufen',
      signingExpirationDate: 'Läuft ab am {date}',
      signingSignedOn: 'Signiert am {date}',
      signingResignHint:
          'Denken Sie daran, RewindBox vor Ablauf neu zu signieren (und Ihre Spielstände unten zu sichern).',
      signingUnavailable:
          'Kein Ablaufprofil erkannt (App Store, TestFlight oder dauerhafte Installation).',
    },
    'es': {
      toolTitle: 'RewindBox Center',
      toolSubtitleNotConfigured:
          'Haz copia y restaura partidas, save states y ajustes en iCloud Drive o Google Drive',
      toolSubtitleReady:
          'Vinculado a {folder} ({provider}) — Toca para copiar o restaurar',
      toolSubtitleSyncOn:
          'Local + Nube activo en {folder} ({provider})',
      screenTitle: 'RewindBox Center',
      destinationTitle: 'Destino en la nube',
      destinationNotLinked: 'Ninguna carpeta vinculada',
      destinationSubtitle:
          'Elige una carpeta de iCloud Drive en Archivos de Apple o inicia sesión directamente en Google Drive. Compatible con SideStore y AltStore.',
      providerICloud: 'iCloud Drive',
      providerGoogleDrive: 'Google Drive',
      providerFiles: 'Archivos',
      linkICloud: 'iCloud Drive',
      linkGoogleDrive: 'Google Drive',
      unlinkFolder: 'Desvincular',
      pickerHintTitle: 'Elige tu carpeta de {provider}',
      pickerHintBody:
          'En Archivos de Apple abre {provider}, pulsa Nueva carpeta (+) para crear "RewindBox Backup", entra en ella y pulsa Abrir.',
      continueToPicker: 'Abrir Archivos',
      cancel: 'Cancelar',
      keepLocalTitle: 'Guardar en RewindBox y en la nube',
      keepLocalSubtitle:
          'Las partidas siempre siguen en RewindBox y se sincronizan con tu copia única en la nube al terminar cada sesión.',
      keepLocalRequiresFolder: 'Vincula primero una carpeta en la nube.',
      includedTitle: 'Contenido de la copia',
      includeSaves: 'Partidas guardadas',
      includeSavesSubtitle:
          'Todas las consolas integradas (Libretro, 3DS, PS1, DS, GC/Wii, PS2, PS3, Xbox 360, Switch 1 y 2)',
      includeSavestates: 'Save states',
      includeSavestatesSubtitle:
          'Guardados rápidos (puede aumentar el tamaño de la copia)',
      includeConfig: 'Configuración de RewindBox',
      includeConfigSubtitle:
          'Ajustes, emuladores, atajos y base de datos (sin ROMs, BIOS, claves ni tokens)',
      backupSectionTitle: 'Copia única y restauración',
      noBackupFound: 'Aún no hay copia de RewindBox en esta carpeta.',
      backupSummaryLine:
          '{date} · {size} · {files} archivos ({saves} partidas, {states} states, {config} config)',
      backupNotDownloaded:
          'Guardado en la nube — se descargará automáticamente al restaurar.',
      createOrReplaceBackup: 'Crear / Actualizar copia',
      createOrReplaceHint:
          'Reemplaza atómicamente la copia anterior para no llenar tu nube.',
      restoreBackup: 'Restaurar copia',
      restoreFromFile: 'Restaurar desde archivo…',
      restoreDialogTitle: 'Restaurar copia',
      restoreDialogBody:
          'Los archivos locales se guardan en una carpeta de seguridad antes de reemplazarlos. Elige qué restaurar desde {source}:',
      restoreAll: 'Restaurar todo',
      restoreSavesOnly: 'Solo partidas y save states',
      restoreConfigOnly: 'Solo configuración',
      lastSyncLabel: 'Última copia en la nube: {date}',
      lastSyncErrorLabel: 'Último error de sincronización: {error}',
      phaseScanning: 'Analizando datos de RewindBox…',
      phaseArchiving: 'Creando copia verificada…',
      phaseUploading: 'Reemplazando copia en la nube…',
      phaseDownloading: 'Descargando de la nube…',
      phaseVerifying: 'Verificando sumas SHA-256…',
      phaseRestoring: 'Restaurando archivos…',
      backupDone: 'Copia en la nube creada ({size}).',
      backupReplaced: 'Copia actualizada y anterior reemplazada ({size}).',
      restoreDone: '{files} archivos restaurados correctamente.',
      restoreDoneRestartHint: 'Reinicia RewindBox para cargar los ajustes y la biblioteca.',
      folderLinked: 'Vinculado a {folder} ({provider}).',
      folderUnlinked: 'Carpeta desvinculada. Tus partidas locales siguen intactas.',
      errorNoFolder: 'Vincula primero una carpeta de iCloud Drive o Google Drive.',
      errorNoCategories: 'Selecciona al menos una categoría.',
      errorAccessLost:
          'Se perdió el acceso a la carpeta. Pulsa iCloud Drive o Google Drive para revincular.',
      errorBackupMissing: 'No se encontró ninguna copia en la carpeta vinculada.',
      errorInvalidArchive: 'El archivo de copia no es válido o no es compatible.',
      errorChecksum: 'Falló la verificación de integridad. No se modificó ningún archivo.',
      errorBusy: 'Ya hay otra copia o restauración en curso.',
      errorGeneric: 'Error: {detail}',
      refresh: 'Actualizar',
      exportBackup: 'Exportar a archivo…',
      exportDone: 'Copia exportada ({size}).',
      googleConnected: 'Conectado a Google Drive ({account}).',
      googleClientIdTitle: 'ID de cliente OAuth de Google Drive',
      googleClientIdBody:
          'Pega un ID de cliente OAuth iOS gratuito de Google Cloud (con Google Drive API y scope drive.file) para iniciar sesión directamente.',
      googleClientIdHint: '123456-abc.apps.googleusercontent.com',
      saveAndConnect: 'Guardar y conectar',
      errorGoogleClientId: 'Aún no hay un ID de cliente OAuth iOS de Google Drive.',
      errorGoogleClientIdInvalid:
          'Introduce un ID de cliente iOS válido terminado en .apps.googleusercontent.com.',
      errorGoogleDrive: 'Error de Google Drive: {detail}',
      signingSectionTitle: 'Firma de la app',
      signingExpiresInDays: 'Caduca en {days} días',
      signingExpiresInOneDay: 'Caduca en 1 día',
      signingExpiresInHours: 'Caduca en {hours} horas',
      signingExpiresInOneHour: 'Caduca en 1 hora',
      signingExpiresSoon: 'Caduca en menos de 1 hora',
      signingExpired: 'Caducada',
      signingExpirationDate: 'Caduca el {date}',
      signingSignedOn: 'Firmada el {date}',
      signingResignHint:
          'Recuerda volver a firmar RewindBox antes de que caduque (y respalda tus partidas abajo).',
      signingUnavailable:
          'No se detectó perfil de caducidad (App Store, TestFlight o instalación permanente).',
    },
    'it': {
      toolTitle: 'RewindBox Center',
      toolSubtitleNotConfigured:
          'Esegui backup e ripristino di salvataggi, save state e impostazioni su iCloud Drive o Google Drive',
      toolSubtitleReady:
          'Collegato a {folder} ({provider}) — Tocca per backup o ripristino',
      toolSubtitleSyncOn:
          'Locale + Cloud attivo su {folder} ({provider})',
      screenTitle: 'RewindBox Center',
      destinationTitle: 'Destinazione Cloud',
      destinationNotLinked: 'Nessuna cartella collegata',
      destinationSubtitle:
          'Scegli una cartella iCloud Drive tramite File di Apple oppure accedi direttamente a Google Drive. Compatibile con SideStore e AltStore.',
      providerICloud: 'iCloud Drive',
      providerGoogleDrive: 'Google Drive',
      providerFiles: 'File',
      linkICloud: 'iCloud Drive',
      linkGoogleDrive: 'Google Drive',
      unlinkFolder: 'Scollega',
      pickerHintTitle: 'Scegli la cartella di {provider}',
      pickerHintBody:
          'In File di Apple apri {provider}, tocca Nuova cartella (+) per creare "RewindBox Backup", entraci e tocca Apri.',
      continueToPicker: 'Apri File',
      cancel: 'Annulla',
      keepLocalTitle: 'Mantieni in RewindBox e nel Cloud',
      keepLocalSubtitle:
          'I salvataggi restano sempre in RewindBox e vengono copiati nel backup unico Cloud al termine di ogni sessione.',
      keepLocalRequiresFolder: 'Collega prima una cartella Cloud.',
      includedTitle: 'Contenuto del backup',
      includeSaves: 'Salvataggi di gioco',
      includeSavesSubtitle:
          'Tutte le console integrate (Libretro, 3DS, PS1, DS, GC/Wii, PS2, PS3, Xbox 360, Switch 1 e 2)',
      includeSavestates: 'Save state',
      includeSavestatesSubtitle:
          'Salvataggi rapidi (può aumentare le dimensioni del backup)',
      includeConfig: 'Configurazione RewindBox',
      includeConfigSubtitle:
          'Impostazioni, configurazioni core, scorciatoie e database (senza ROM, BIOS, chiavi o token)',
      backupSectionTitle: 'Backup unico e ripristino',
      noBackupFound: 'Nessun backup RewindBox trovato in questa cartella.',
      backupSummaryLine:
          '{date} · {size} · {files} file ({saves} salvataggi, {states} state, {config} config)',
      backupNotDownloaded:
          'Nel Cloud — verrà scaricato automaticamente al ripristino.',
      createOrReplaceBackup: 'Crea / Aggiorna backup',
      createOrReplaceHint:
          'Sostituisce in modo atomico il backup precedente senza riempire il Cloud.',
      restoreBackup: 'Ripristina backup',
      restoreFromFile: 'Ripristina da file…',
      restoreDialogTitle: 'Ripristina backup',
      restoreDialogBody:
          'I file locali esistenti vengono salvati in una cartella di sicurezza. Scegli cosa ripristinare da {source}:',
      restoreAll: 'Ripristina tutto',
      restoreSavesOnly: 'Solo salvataggi e save state',
      restoreConfigOnly: 'Solo configurazione',
      lastSyncLabel: 'Ultimo backup Cloud: {date}',
      lastSyncErrorLabel: 'Ultimo errore di sincronizzazione: {error}',
      phaseScanning: 'Analisi dati RewindBox…',
      phaseArchiving: 'Creazione backup verificato…',
      phaseUploading: 'Sostituzione backup Cloud…',
      phaseDownloading: 'Download dal Cloud…',
      phaseVerifying: 'Verifica SHA-256…',
      phaseRestoring: 'Ripristino file…',
      backupDone: 'Backup Cloud creato ({size}).',
      backupReplaced: 'Backup aggiornato e precedente sostituito ({size}).',
      restoreDone: '{files} file ripristinati correttamente.',
      restoreDoneRestartHint: 'Riavvia RewindBox per ricaricare impostazioni e libreria.',
      folderLinked: 'Collegato a {folder} ({provider}).',
      folderUnlinked: 'Cartella scollegata. I salvataggi locali sono intatti.',
      errorNoFolder: 'Collega prima una cartella iCloud Drive o Google Drive.',
      errorNoCategories: 'Seleziona almeno una categoria.',
      errorAccessLost:
          'Accesso alla cartella perso. Tocca iCloud Drive o Google Drive per ricollegarla.',
      errorBackupMissing: 'Nessun backup trovato nella cartella collegata.',
      errorInvalidArchive: 'File di backup non valido o non supportato.',
      errorChecksum: 'Verifica di integrità fallita. Nessun file locale modificato.',
      errorBusy: 'Un altro backup o ripristino è già in corso.',
      errorGeneric: 'Errore: {detail}',
      refresh: 'Aggiorna',
      exportBackup: 'Esporta su file…',
      exportDone: 'Backup esportato ({size}).',
      googleConnected: 'Connesso a Google Drive ({account}).',
      googleClientIdTitle: 'Client ID OAuth Google Drive',
      googleClientIdBody:
          'Incolla un Client ID OAuth iOS gratuito di Google Cloud (con Google Drive API e scope drive.file) per accedere direttamente.',
      googleClientIdHint: '123456-abc.apps.googleusercontent.com',
      saveAndConnect: 'Salva e connetti',
      errorGoogleClientId: 'Nessun Client ID OAuth iOS Google Drive configurato.',
      errorGoogleClientIdInvalid:
          'Inserisci un Client ID iOS valido terminante in .apps.googleusercontent.com.',
      errorGoogleDrive: 'Errore Google Drive: {detail}',
      signingSectionTitle: 'Firma dell’app',
      signingExpiresInDays: 'Scade tra {days} giorni',
      signingExpiresInOneDay: 'Scade tra 1 giorno',
      signingExpiresInHours: 'Scade tra {hours} ore',
      signingExpiresInOneHour: 'Scade tra 1 ora',
      signingExpiresSoon: 'Scade tra meno di 1 ora',
      signingExpired: 'Scaduta',
      signingExpirationDate: 'Scade il {date}',
      signingSignedOn: 'Firmata il {date}',
      signingResignHint:
          'Ricorda di rifirmare RewindBox prima della scadenza (e di salvare i tuoi dati qui sotto).',
      signingUnavailable:
          'Nessun profilo di scadenza rilevato (App Store, TestFlight o installazione permanente).',
    },
    'pt': {
      toolTitle: 'RewindBox Center',
      toolSubtitleNotConfigured:
          'Faça backup e restaure saves, save states e ajustes no iCloud Drive ou Google Drive',
      toolSubtitleReady:
          'Vinculado a {folder} ({provider}) — Toque para backup ou restaurar',
      toolSubtitleSyncOn:
          'Local + Nuvem ativo em {folder} ({provider})',
      screenTitle: 'RewindBox Center',
      destinationTitle: 'Destino na nuvem',
      destinationNotLinked: 'Nenhuma pasta vinculada',
      destinationSubtitle:
          'Escolha uma pasta no iCloud Drive pelo app Arquivos ou entre diretamente no Google Drive. Compatível com SideStore e AltStore.',
      providerICloud: 'iCloud Drive',
      providerGoogleDrive: 'Google Drive',
      providerFiles: 'Arquivos',
      linkICloud: 'iCloud Drive',
      linkGoogleDrive: 'Google Drive',
      unlinkFolder: 'Desvincular',
      pickerHintTitle: 'Escolha sua pasta do {provider}',
      pickerHintBody:
          'No app Arquivos, abra {provider}, toque em Nova pasta (+) para criar "RewindBox Backup", entre nela e toque em Abrir.',
      continueToPicker: 'Abrir Arquivos',
      cancel: 'Cancelar',
      keepLocalTitle: 'Manter no RewindBox e na nuvem',
      keepLocalSubtitle:
          'Os saves sempre ficam no RewindBox e são copiados para o backup único na nuvem ao final de cada sessão.',
      keepLocalRequiresFolder: 'Vincule primeiro uma pasta na nuvem.',
      includedTitle: 'Conteúdo do backup',
      includeSaves: 'Saves de jogos',
      includeSavesSubtitle:
          'Todos os consoles integrados (Libretro, 3DS, PS1, DS, GC/Wii, PS2, PS3, Xbox 360, Switch 1 e 2)',
      includeSavestates: 'Save states',
      includeSavestatesSubtitle:
          'Estados rápidos (pode aumentar o tamanho do backup)',
      includeConfig: 'Configuração do RewindBox',
      includeConfigSubtitle:
          'Ajustes, configurações de núcleo, atalhos e banco de dados (sem ROMs, BIOS, chaves ou tokens)',
      backupSectionTitle: 'Backup único e restauração',
      noBackupFound: 'Nenhum backup do RewindBox encontrado nesta pasta.',
      backupSummaryLine:
          '{date} · {size} · {files} arquivos ({saves} saves, {states} states, {config} config)',
      backupNotDownloaded:
          'Na nuvem — será baixado automaticamente ao restaurar.',
      createOrReplaceBackup: 'Criar / Atualizar Backup',
      createOrReplaceHint:
          'Substitui o backup anterior de forma segura para não lotar sua nuvem.',
      restoreBackup: 'Restaurar Backup',
      restoreFromFile: 'Restaurar de arquivo…',
      restoreDialogTitle: 'Restaurar backup',
      restoreDialogBody:
          'Os arquivos locais são copiados para uma pasta de segurança antes da troca. Escolha o que restaurar de {source}:',
      restoreAll: 'Restaurar tudo',
      restoreSavesOnly: 'Apenas saves e save states',
      restoreConfigOnly: 'Apenas configuração',
      lastSyncLabel: 'Último backup na nuvem: {date}',
      lastSyncErrorLabel: 'Último erro de sincronização: {error}',
      phaseScanning: 'Verificando dados do RewindBox…',
      phaseArchiving: 'Criando backup verificado…',
      phaseUploading: 'Substituindo backup na nuvem…',
      phaseDownloading: 'Baixando da nuvem…',
      phaseVerifying: 'Verificando hashes SHA-256…',
      phaseRestoring: 'Restaurando arquivos…',
      backupDone: 'Backup na nuvem criado ({size}).',
      backupReplaced: 'Backup atualizado e anterior substituído ({size}).',
      restoreDone: '{files} arquivos restaurados com sucesso.',
      restoreDoneRestartHint: 'Reinicie o RewindBox para recarregar os ajustes e a biblioteca.',
      folderLinked: 'Vinculado a {folder} ({provider}).',
      folderUnlinked: 'Pasta desvinculada. Seus saves locais continuam intactos.',
      errorNoFolder: 'Vincule primeiro uma pasta do iCloud Drive ou Google Drive.',
      errorNoCategories: 'Selecione pelo menos uma categoria.',
      errorAccessLost:
          'O acesso à pasta foi perdido. Toque em iCloud Drive ou Google Drive para revincular.',
      errorBackupMissing: 'Nenhum backup encontrado na pasta vinculada.',
      errorInvalidArchive: 'Arquivo de backup inválido ou não suportado.',
      errorChecksum: 'A verificação de integridade falhou. Nada foi alterado.',
      errorBusy: 'Outro backup ou restauração já está em andamento.',
      errorGeneric: 'Erro: {detail}',
      refresh: 'Atualizar',
      exportBackup: 'Exportar arquivo…',
      exportDone: 'Backup exportado ({size}).',
      googleConnected: 'Conectado ao Google Drive ({account}).',
      googleClientIdTitle: 'Client ID OAuth do Google Drive',
      googleClientIdBody:
          'Cole um Client ID OAuth iOS gratuito do Google Cloud (com Google Drive API e escopo drive.file) para entrar diretamente.',
      googleClientIdHint: '123456-abc.apps.googleusercontent.com',
      saveAndConnect: 'Salvar e conectar',
      errorGoogleClientId: 'Nenhum Client ID OAuth iOS do Google Drive configurado.',
      errorGoogleClientIdInvalid:
          'Digite um Client ID iOS válido terminado em .apps.googleusercontent.com.',
      errorGoogleDrive: 'Erro no Google Drive: {detail}',
      signingSectionTitle: 'Assinatura do app',
      signingExpiresInDays: 'Expira em {days} dias',
      signingExpiresInOneDay: 'Expira em 1 dia',
      signingExpiresInHours: 'Expira em {hours} horas',
      signingExpiresInOneHour: 'Expira em 1 hora',
      signingExpiresSoon: 'Expira em menos de 1 hora',
      signingExpired: 'Expirada',
      signingExpirationDate: 'Expira em {date}',
      signingSignedOn: 'Assinado em {date}',
      signingResignHint:
          'Lembre-se de reassinar o RewindBox antes de expirar (e faça backup dos seus dados abaixo).',
      signingUnavailable:
          'Nenhum perfil de expiração detectado (App Store, TestFlight ou instalação permanente).',
    },
    'ru': {
      toolTitle: 'RewindBox Center',
      toolSubtitleNotConfigured:
          'Резервное копирование и восстановление сохранений, состояний и настроек в iCloud Drive или Google Drive',
      toolSubtitleReady:
          'Связано с {folder} ({provider}) — Нажмите для копирования или восстановления',
      toolSubtitleSyncOn:
          'Локально + Облако активно в {folder} ({provider})',
      screenTitle: 'RewindBox Center',
      destinationTitle: 'Облачная папка',
      destinationNotLinked: 'Папка ещё не выбрана',
      destinationSubtitle:
          'Выберите папку iCloud Drive через Apple Файлы или войдите напрямую в Google Drive. Совместимо с SideStore и AltStore.',
      providerICloud: 'iCloud Drive',
      providerGoogleDrive: 'Google Drive',
      providerFiles: 'Файлы',
      linkICloud: 'iCloud Drive',
      linkGoogleDrive: 'Google Drive',
      unlinkFolder: 'Отвязать',
      pickerHintTitle: 'Выберите папку {provider}',
      pickerHintBody:
          'В Apple Файлы откройте {provider}, нажмите «Новая папка» (+) и создайте «RewindBox Backup», войдите в неё и нажмите «Открыть».',
      continueToPicker: 'Открыть Файлы',
      cancel: 'Отмена',
      keepLocalTitle: 'Хранить в RewindBox и в облаке',
      keepLocalSubtitle:
          'Сохранения всегда остаются в RewindBox и автоматически копируются в единую облачную копию после каждой игры.',
      keepLocalRequiresFolder: 'Сначала выберите облачную папку.',
      includedTitle: 'Содержимое копии',
      includeSaves: 'Сохранения игр',
      includeSavesSubtitle:
          'Все встроенные консоли (Libretro, 3DS, PS1, DS, GC/Wii, PS2, PS3, Xbox 360, Switch 1 и 2)',
      includeSavestates: 'Состояния (Save States)',
      includeSavestatesSubtitle:
          'Быстрые снимки состояния (могут увеличить размер копии)',
      includeConfig: 'Конфигурация RewindBox',
      includeConfigSubtitle:
          'Настройки, конфиги ядер, сочетания клавиш и база библиотеки (без ROM, BIOS, ключей и токенов)',
      backupSectionTitle: 'Единая копия и восстановление',
      noBackupFound: 'В этой папке пока нет копии RewindBox.',
      backupSummaryLine:
          '{date} · {size} · {files} файлов ({saves} сохр., {states} сост., {config} конф.)',
      backupNotDownloaded:
          'Хранится в облаке — загрузится автоматически при восстановлении.',
      createOrReplaceBackup: 'Создать / Обновить копию',
      createOrReplaceHint:
          'Атомарно заменяет предыдущую копию, не переполняя облако.',
      restoreBackup: 'Восстановить копию',
      restoreFromFile: 'Восстановить из файла…',
      restoreDialogTitle: 'Восстановление копии',
      restoreDialogBody:
          'Текущие локальные файлы сохраняются в защитную папку перед заменой. Что восстановить из {source}?',
      restoreAll: 'Восстановить всё',
      restoreSavesOnly: 'Только сохранения и состояния',
      restoreConfigOnly: 'Только конфигурацию',
      lastSyncLabel: 'Последняя копия: {date}',
      lastSyncErrorLabel: 'Последняя ошибка: {error}',
      phaseScanning: 'Сканирование данных RewindBox…',
      phaseArchiving: 'Создание проверенной копии…',
      phaseUploading: 'Замена облачной копии…',
      phaseDownloading: 'Загрузка из облака…',
      phaseVerifying: 'Проверка контрольных сумм SHA-256…',
      phaseRestoring: 'Восстановление файлов…',
      backupDone: 'Облачная копия создана ({size}).',
      backupReplaced: 'Копия обновлена и старая заменена ({size}).',
      restoreDone: 'Восстановлено файлов: {files}.',
      restoreDoneRestartHint: 'Перезапустите RewindBox для применения настроек и базы.',
      folderLinked: 'Связано с {folder} ({provider}).',
      folderUnlinked: 'Папка отвязана. Локальные сохранения не затронуты.',
      errorNoFolder: 'Сначала свяжите папку iCloud Drive или Google Drive.',
      errorNoCategories: 'Выберите хотя бы одну категорию.',
      errorAccessLost:
          'Доступ к папке потерян. Нажмите iCloud Drive или Google Drive, чтобы привязать её снова.',
      errorBackupMissing: 'Файл копии не найден в выбранной папке.',
      errorInvalidArchive: 'Файл копии повреждён или не поддерживается.',
      errorChecksum: 'Ошибка проверки целостности. Локальные файлы не изменены.',
      errorBusy: 'Уже выполняется другая операция копирования или восстановления.',
      errorGeneric: 'Ошибка: {detail}',
      refresh: 'Обновить',
      exportBackup: 'Экспортировать в файл…',
      exportDone: 'Копия экспортирована ({size}).',
      googleConnected: 'Подключено к Google Drive ({account}).',
      googleClientIdTitle: 'OAuth Client ID Google Drive',
      googleClientIdBody:
          'Вставьте бесплатный iOS OAuth Client ID Google Cloud (с включённым Google Drive API и scope drive.file) для прямого входа.',
      googleClientIdHint: '123456-abc.apps.googleusercontent.com',
      saveAndConnect: 'Сохранить и войти',
      errorGoogleClientId: 'OAuth Client ID для Google Drive ещё не настроен.',
      errorGoogleClientIdInvalid:
          'Введите корректный iOS Client ID, заканчивающийся на .apps.googleusercontent.com.',
      errorGoogleDrive: 'Ошибка Google Drive: {detail}',
      signingSectionTitle: 'Подпись приложения',
      signingExpiresInDays: 'Истекает через {days} дн.',
      signingExpiresInOneDay: 'Истекает через 1 день',
      signingExpiresInHours: 'Истекает через {hours} ч.',
      signingExpiresInOneHour: 'Истекает через 1 час',
      signingExpiresSoon: 'Истекает менее чем через 1 час',
      signingExpired: 'Истекла',
      signingExpirationDate: 'Истекает {date}',
      signingSignedOn: 'Подписано {date}',
      signingResignHint:
          'Не забудьте переподписать RewindBox до истечения срока (и сделайте резервную копию ниже).',
      signingUnavailable:
          'Профиль со сроком действия не найден (App Store, TestFlight или постоянная установка).',
    },
    'id': {
      toolTitle: 'RewindBox Center',
      toolSubtitleNotConfigured:
          'Cadangkan dan pulihkan save, save state & pengaturan ke iCloud Drive atau Google Drive',
      toolSubtitleReady:
          'Terhubung ke {folder} ({provider}) — Ketuk untuk cadangkan atau pulihkan',
      toolSubtitleSyncOn:
          'Lokal + Cloud aktif di {folder} ({provider})',
      screenTitle: 'RewindBox Center',
      destinationTitle: 'Tujuan Cloud',
      destinationNotLinked: 'Belum ada folder terhubung',
      destinationSubtitle:
          'Pilih folder iCloud Drive melalui File Apple atau masuk langsung ke Google Drive. Kompatibel dengan SideStore dan AltStore.',
      providerICloud: 'iCloud Drive',
      providerGoogleDrive: 'Google Drive',
      providerFiles: 'File',
      linkICloud: 'iCloud Drive',
      linkGoogleDrive: 'Google Drive',
      unlinkFolder: 'Putuskan',
      pickerHintTitle: 'Pilih folder {provider}',
      pickerHintBody:
          'Di File Apple, buka {provider}, ketuk tombol folder baru (+) untuk membuat "RewindBox Backup", masuk ke dalamnya, lalu ketuk Buka.',
      continueToPicker: 'Buka File',
      cancel: 'Batal',
      keepLocalTitle: 'Simpan di RewindBox dan di Cloud',
      keepLocalSubtitle:
          'Save selalu disimpan di RewindBox dan disinkronkan ke satu backup Cloud setelah setiap sesi bermain.',
      keepLocalRequiresFolder: 'Hubungkan folder Cloud terlebih dahulu.',
      includedTitle: 'Isi backup',
      includeSaves: 'Save game',
      includeSavesSubtitle:
          'Semua konsol bawaan (Libretro, 3DS, PS1, DS, GC/Wii, PS2, PS3, Xbox 360, Switch 1 & 2)',
      includeSavestates: 'Save state',
      includeSavestatesSubtitle:
          'Snapshot cepat (dapat memperbesar ukuran backup)',
      includeConfig: 'Konfigurasi RewindBox',
      includeConfigSubtitle:
          'Pengaturan aplikasi, konfigurasi core, pintasan & database (tanpa ROM, BIOS, kunci, atau token)',
      backupSectionTitle: 'Backup Tunggal & Pemulihan',
      noBackupFound: 'Belum ada backup RewindBox di folder ini.',
      backupSummaryLine:
          '{date} · {size} · {files} file ({saves} save, {states} state, {config} konfigurasi)',
      backupNotDownloaded:
          'Disimpan di Cloud — akan diunduh otomatis saat pemulihan.',
      createOrReplaceBackup: 'Buat / Perbarui Backup',
      createOrReplaceHint:
          'Mengganti backup lama secara aman agar penyimpanan Cloud tidak penuh.',
      restoreBackup: 'Pulihkan Backup',
      restoreFromFile: 'Pulihkan dari file…',
      restoreDialogTitle: 'Pulihkan backup',
      restoreDialogBody:
          'File lokal yang ada disalin ke folder aman sebelum diganti. Pilih yang ingin dipulihkan dari {source}:',
      restoreAll: 'Pulihkan semua',
      restoreSavesOnly: 'Save & Save State saja',
      restoreConfigOnly: 'Konfigurasi saja',
      lastSyncLabel: 'Backup Cloud terakhir: {date}',
      lastSyncErrorLabel: 'Kesalahan sinkronisasi terakhir: {error}',
      phaseScanning: 'Memindai data RewindBox…',
      phaseArchiving: 'Membuat backup terverifikasi…',
      phaseUploading: 'Mengganti backup Cloud…',
      phaseDownloading: 'Mengunduh dari Cloud…',
      phaseVerifying: 'Memeriksa checksum SHA-256…',
      phaseRestoring: 'Memulihkan file…',
      backupDone: 'Backup Cloud dibuat ({size}).',
      backupReplaced: 'Backup diperbarui dan yang lama diganti ({size}).',
      restoreDone: '{files} file berhasil dipulihkan.',
      restoreDoneRestartHint: 'Mulai ulang RewindBox untuk memuat ulang pengaturan dan database.',
      folderLinked: 'Terhubung ke {folder} ({provider}).',
      folderUnlinked: 'Folder dilepas. Save lokal tetap aman.',
      errorNoFolder: 'Hubungkan folder iCloud Drive atau Google Drive terlebih dahulu.',
      errorNoCategories: 'Pilih minimal satu kategori.',
      errorAccessLost:
          'Akses folder hilang. Ketuk iCloud Drive atau Google Drive untuk menautkan ulang.',
      errorBackupMissing: 'File backup tidak ditemukan di folder ini.',
      errorInvalidArchive: 'File backup tidak valid atau tidak didukung.',
      errorChecksum: 'Pemeriksaan integritas gagal. Tidak ada file lokal yang diubah.',
      errorBusy: 'Backup atau pemulihan lain sedang berjalan.',
      errorGeneric: 'Gagal: {detail}',
      refresh: 'Segarkan',
      exportBackup: 'Ekspor ke file…',
      exportDone: 'Backup diekspor ({size}).',
      googleConnected: 'Terhubung ke Google Drive ({account}).',
      googleClientIdTitle: 'Client ID OAuth Google Drive',
      googleClientIdBody:
          'Tempel Client ID OAuth iOS Google Cloud gratis (Google Drive API & scope drive.file aktif) untuk masuk langsung.',
      googleClientIdHint: '123456-abc.apps.googleusercontent.com',
      saveAndConnect: 'Simpan & Hubungkan',
      errorGoogleClientId: 'Client ID OAuth iOS Google Drive belum dikonfigurasi.',
      errorGoogleClientIdInvalid:
          'Masukkan Client ID iOS yang valid berakhiran .apps.googleusercontent.com.',
      errorGoogleDrive: 'Kesalahan Google Drive: {detail}',
      signingSectionTitle: 'Tanda tangan aplikasi',
      signingExpiresInDays: 'Kedaluwarsa dalam {days} hari',
      signingExpiresInOneDay: 'Kedaluwarsa dalam 1 hari',
      signingExpiresInHours: 'Kedaluwarsa dalam {hours} jam',
      signingExpiresInOneHour: 'Kedaluwarsa dalam 1 jam',
      signingExpiresSoon: 'Kedaluwarsa dalam kurang dari 1 jam',
      signingExpired: 'Kedaluwarsa',
      signingExpirationDate: 'Kedaluwarsa pada {date}',
      signingSignedOn: 'Ditandatangani pada {date}',
      signingResignHint:
          'Ingat untuk menandatangani ulang RewindBox sebelum kedaluwarsa (dan cadangkan data Anda di bawah).',
      signingUnavailable:
          'Profil kedaluwarsa tidak terdeteksi (App Store, TestFlight, atau pemasangan permanen).',
    },
    'ja': {
      toolTitle: 'RewindBox Center',
      toolSubtitleNotConfigured:
          'セーブデータ・ステートセーブ・設定を iCloud Drive や Google Drive にバックアップ／復元',
      toolSubtitleReady:
          '{folder} ({provider}) にリンク済み — タップしてバックアップ／復元',
      toolSubtitleSyncOn:
          'ローカル + クラウド同期中：{folder} ({provider})',
      screenTitle: 'RewindBox Center',
      destinationTitle: 'クラウド保存先',
      destinationNotLinked: 'フォルダが未リンクです',
      destinationSubtitle:
          'Apple「ファイル」から iCloud Drive フォルダを選ぶか、Google Drive に直接サインインできます。SideStore / AltStore に対応。',
      providerICloud: 'iCloud Drive',
      providerGoogleDrive: 'Google Drive',
      providerFiles: 'ファイル',
      linkICloud: 'iCloud Drive',
      linkGoogleDrive: 'Google Drive',
      unlinkFolder: 'リンク解除',
      pickerHintTitle: '{provider} フォルダを選択',
      pickerHintBody:
          'Apple「ファイル」で {provider} を開き、新規フォルダ（＋）で「RewindBox Backup」を作成して中に入り、「開く」をタップしてください。',
      continueToPicker: 'ファイルを開く',
      cancel: 'キャンセル',
      keepLocalTitle: 'RewindBox とクラウドの両方に保持',
      keepLocalSubtitle:
          'セーブデータは常に RewindBox 内に残り、ゲーム終了ごとにクラウドの単一バックアップへ自動同期されます。',
      keepLocalRequiresFolder: '先にクラウドフォルダをリンクしてください。',
      includedTitle: 'バックアップ対象',
      includeSaves: 'ゲームセーブ',
      includeSavesSubtitle:
          '全内蔵エンジン（Libretro、3DS、PS1、DS、GC/Wii、PS2、PS3、Xbox 360、Switch 1 & 2）',
      includeSavestates: 'ステートセーブ',
      includeSavestatesSubtitle:
          'クイックスナップショット（容量が大きくなる場合があります）',
      includeConfig: 'RewindBox 設定',
      includeConfigSubtitle:
          'アプリ設定、コア設定、ショートカット、DB（ROM・BIOS・鍵・トークンは除外）',
      backupSectionTitle: '単一バックアップと復元',
      noBackupFound: 'このフォルダに RewindBox のバックアップはまだありません。',
      backupSummaryLine:
          '{date} · {size} · {files}件（セーブ {saves}、ステート {states}、設定 {config}）',
      backupNotDownloaded:
          'クラウド上に保存されています — 復元時に自動ダウンロードされます。',
      createOrReplaceBackup: 'バックアップを作成 / 更新',
      createOrReplaceHint:
          '容量を圧迫しないよう、以前のバックアップを安全に上書き置換します。',
      restoreBackup: 'バックアップを復元',
      restoreFromFile: 'ファイルから復元…',
      restoreDialogTitle: 'バックアップを復元',
      restoreDialogBody:
          '既存のローカルファイルは置換前に安全フォルダへ退避されます。{source} から復元する項目を選択：',
      restoreAll: 'すべて復元',
      restoreSavesOnly: 'セーブとステートのみ',
      restoreConfigOnly: '設定のみ',
      lastSyncLabel: '最終バックアップ：{date}',
      lastSyncErrorLabel: '前回の同期エラー：{error}',
      phaseScanning: 'RewindBox データをスキャン中…',
      phaseArchiving: 'バックアップを作成中…',
      phaseUploading: 'クラウドのバックアップを更新中…',
      phaseDownloading: 'クラウドからダウンロード中…',
      phaseVerifying: 'SHA-256 を検証中…',
      phaseRestoring: 'ファイルを復元中…',
      backupDone: 'クラウドバックアップを作成しました（{size}）。',
      backupReplaced: 'バックアップを更新しました（{size}）。',
      restoreDone: '{files}件のファイルを復元しました。',
      restoreDoneRestartHint: '復元した設定とデータベースを反映するには RewindBox を再起動してください。',
      folderLinked: '{folder} ({provider}) にリンクしました。',
      folderUnlinked: 'リンクを解除しました。ローカルデータは保持されます。',
      errorNoFolder: '先に iCloud Drive または Google Drive のフォルダをリンクしてください。',
      errorNoCategories: '1つ以上のカテゴリを選択してください。',
      errorAccessLost:
          'フォルダへのアクセスが失われました。iCloud Drive または Google Drive から再リンクしてください。',
      errorBackupMissing: 'リンク先にバックアップファイルが見つかりません。',
      errorInvalidArchive: 'バックアップファイルが無効か未対応です。',
      errorChecksum: '整合性チェックに失敗しました。ローカルファイルは変更されていません。',
      errorBusy: '別のバックアップまたは復元が実行中です。',
      errorGeneric: 'エラー：{detail}',
      refresh: '更新',
      exportBackup: 'ファイルに書き出し…',
      exportDone: 'バックアップを書き出しました（{size}）。',
      googleConnected: 'Google Drive に接続しました（{account}）。',
      googleClientIdTitle: 'Google Drive OAuth クライアント ID',
      googleClientIdBody:
          'Google Drive API と drive.file スコープを有効にした無料の Google Cloud iOS クライアント ID を入力してください。',
      googleClientIdHint: '123456-abc.apps.googleusercontent.com',
      saveAndConnect: '保存して接続',
      errorGoogleClientId: 'Google Drive iOS クライアント ID が未設定です。',
      errorGoogleClientIdInvalid:
          '.apps.googleusercontent.com で終わる有効な iOS クライアント ID を入力してください。',
      errorGoogleDrive: 'Google Drive エラー：{detail}',
      signingSectionTitle: 'アプリの署名',
      signingExpiresInDays: 'あと{days}日で期限切れ',
      signingExpiresInOneDay: 'あと1日で期限切れ',
      signingExpiresInHours: 'あと{hours}時間で期限切れ',
      signingExpiresInOneHour: 'あと1時間で期限切れ',
      signingExpiresSoon: '1時間以内に期限切れ',
      signingExpired: '期限切れ',
      signingExpirationDate: '有効期限：{date}',
      signingSignedOn: '署名日：{date}',
      signingResignHint:
          '期限切れ前に RewindBox を再署名してください（下のボタンでバックアップも推奨）。',
      signingUnavailable:
          '有効期限プロファイルが見つかりません（App Store・TestFlight・恒久インストール）。',
    },
    'ko': {
      toolTitle: 'RewindBox Center',
      toolSubtitleNotConfigured:
          '세이브, 세이브 스테이트 및 설정을 iCloud Drive 또는 Google Drive에 백업 및 복원',
      toolSubtitleReady:
          '{folder} ({provider}) 연결됨 — 탭하여 백업 또는 복원',
      toolSubtitleSyncOn:
          '로컬 + 클라우드 활성: {folder} ({provider})',
      screenTitle: 'RewindBox Center',
      destinationTitle: '클라우드 저장소',
      destinationNotLinked: '연결된 폴더 없음',
      destinationSubtitle:
          'Apple 파일 앱에서 iCloud Drive 폴더를 선택하거나 Google Drive에 직접 로그인하세요. SideStore / AltStore에서 작동합니다.',
      providerICloud: 'iCloud Drive',
      providerGoogleDrive: 'Google Drive',
      providerFiles: '파일',
      linkICloud: 'iCloud Drive',
      linkGoogleDrive: 'Google Drive',
      unlinkFolder: '연결 해제',
      pickerHintTitle: '{provider} 폴더 선택',
      pickerHintBody:
          'Apple 파일 앱에서 {provider}를 열고 새 폴더(+)로 "RewindBox Backup"을 만든 뒤 폴더 안으로 들어가 열기를 누르세요.',
      continueToPicker: '파일 열기',
      cancel: '취소',
      keepLocalTitle: 'RewindBox와 클라우드에 모두 유지',
      keepLocalSubtitle:
          '세이브는 항상 RewindBox 내부에 유지되며 게임 세션이 끝날 때마다 단일 클라우드 백업으로 자동 동기화됩니다.',
      keepLocalRequiresFolder: '먼저 클라우드 폴더를 연결하세요.',
      includedTitle: '백업 항목',
      includeSaves: '게임 세이브',
      includeSavesSubtitle:
          '모든 내장 콘솔 (Libretro, 3DS, PS1, DS, GC/Wii, PS2, PS3, Xbox 360, Switch 1 & 2)',
      includeSavestates: '세이브 스테이트',
      includeSavestatesSubtitle:
          '빠른 저장 스냅샷 (백업 크기가 커질 수 있음)',
      includeConfig: 'RewindBox 설정',
      includeConfigSubtitle:
          '앱 설정, 코어 설정, 단축키 및 DB (ROM, BIOS, 키, 토큰 제외)',
      backupSectionTitle: '단일 백업 및 복원',
      noBackupFound: '이 폴더에 RewindBox 백업이 아직 없습니다.',
      backupSummaryLine:
          '{date} · {size} · {files}개 파일 (세이브 {saves}, 스테이트 {states}, 설정 {config})',
      backupNotDownloaded:
          '클라우드에 보관됨 — 복원 시 자동으로 다운로드됩니다.',
      createOrReplaceBackup: '백업 생성 / 업데이트',
      createOrReplaceHint:
          '클라우드 용량이 쌓이지 않도록 이전 백업을 안전하게 교체합니다.',
      restoreBackup: '백업 복원',
      restoreFromFile: '파일에서 복원…',
      restoreDialogTitle: '백업 복원',
      restoreDialogBody:
          '기존 로컬 파일은 교체 전 안전 폴더에 복사됩니다. {source}에서 복원할 항목을 선택하세요:',
      restoreAll: '모두 복원',
      restoreSavesOnly: '세이브 및 세이브 스테이트만',
      restoreConfigOnly: '설정만',
      lastSyncLabel: '마지막 클라우드 백업: {date}',
      lastSyncErrorLabel: '마지막 동기화 오류: {error}',
      phaseScanning: 'RewindBox 데이터 확인 중…',
      phaseArchiving: '백업 생성 중…',
      phaseUploading: '클라우드 백업 교체 중…',
      phaseDownloading: '클라우드에서 다운로드 중…',
      phaseVerifying: 'SHA-256 검증 중…',
      phaseRestoring: '파일 복원 중…',
      backupDone: '클라우드 백업 생성 완료 ({size}).',
      backupReplaced: '백업 업데이트 및 기존 백업 교체 완료 ({size}).',
      restoreDone: '{files}개 파일을 복원했습니다.',
      restoreDoneRestartHint: '복원된 설정과 라이브러리를 적용하려면 RewindBox를 다시 시작하세요.',
      folderLinked: '{folder} ({provider}) 연결 완료.',
      folderUnlinked: '폴더 연결이 해제되었습니다. 로컬 세이브는 유지됩니다.',
      errorNoFolder: '먼저 iCloud Drive 또는 Google Drive 폴더를 연결하세요.',
      errorNoCategories: '하나 이상의 항목을 선택하세요.',
      errorAccessLost:
          '클라우드 폴더 접근 권한이 만료되었습니다. iCloud Drive 또는 Google Drive를 눌러 다시 연결하세요.',
      errorBackupMissing: '연결된 폴더에서 백업 파일을 찾을 수 없습니다.',
      errorInvalidArchive: '유효하지 않거나 지원되지 않는 백업 파일입니다.',
      errorChecksum: '무결성 검사 실패. 로컬 파일은 변경되지 않았습니다.',
      errorBusy: '다른 백업 또는 복원이 진행 중입니다.',
      errorGeneric: '오류: {detail}',
      refresh: '새로 고침',
      exportBackup: '파일로 내보내기…',
      exportDone: '백업을 내보냈습니다 ({size}).',
      googleConnected: 'Google Drive 연결됨 ({account}).',
      googleClientIdTitle: 'Google Drive OAuth 클라이언트 ID',
      googleClientIdBody:
          'Google Drive API 및 drive.file 범위가 활성화된 무료 Google Cloud iOS 클라이언트 ID를 붙여넣으세요.',
      googleClientIdHint: '123456-abc.apps.googleusercontent.com',
      saveAndConnect: '저장 및 연결',
      errorGoogleClientId: 'Google Drive iOS 클라이언트 ID가 아직 설정되지 않았습니다.',
      errorGoogleClientIdInvalid:
          '.apps.googleusercontent.com으로 끝나는 올바른 iOS 클라이언트 ID를 입력하세요.',
      errorGoogleDrive: 'Google Drive 오류: {detail}',
      signingSectionTitle: '앱 서명',
      signingExpiresInDays: '{days}일 후 만료',
      signingExpiresInOneDay: '1일 후 만료',
      signingExpiresInHours: '{hours}시간 후 만료',
      signingExpiresInOneHour: '1시간 후 만료',
      signingExpiresSoon: '1시간 미만 후 만료',
      signingExpired: '만료됨',
      signingExpirationDate: '만료일: {date}',
      signingSignedOn: '서명일: {date}',
      signingResignHint:
          '만료 전에 RewindBox를 다시 서명하세요 (아래에서 저장 데이터도 백업하세요).',
      signingUnavailable:
          '만료 프로필이 감지되지 않았습니다 (App Store, TestFlight 또는 영구 설치).',
    },
    'zh': {
      toolTitle: 'RewindBox Center',
      toolSubtitleNotConfigured:
          '将存档、即时存档和设置备份与恢复到 iCloud 云盘或 Google 云端硬盘',
      toolSubtitleReady:
          '已关联 {folder} ({provider}) — 点击备份或恢复',
      toolSubtitleSyncOn:
          '本地 + 云端双保存已开启：{folder} ({provider})',
      screenTitle: 'RewindBox Center',
      destinationTitle: '云端位置',
      destinationNotLinked: '尚未关联文件夹',
      destinationSubtitle:
          '通过 Apple“文件”选择 iCloud 云盘文件夹，或直接登录 Google 云端硬盘。兼容 SideStore 与 AltStore。',
      providerICloud: 'iCloud 云盘',
      providerGoogleDrive: 'Google 云端硬盘',
      providerFiles: '文件',
      linkICloud: 'iCloud 云盘',
      linkGoogleDrive: 'Google 云端硬盘',
      unlinkFolder: '取消关联',
      pickerHintTitle: '选择 {provider} 文件夹',
      pickerHintBody:
          '在 Apple“文件”中打开 {provider}，点按新建文件夹（＋）创建“RewindBox Backup”，进入该文件夹后再点按“打开”。',
      continueToPicker: '打开文件',
      cancel: '取消',
      keepLocalTitle: '同时保留在 RewindBox 和云端',
      keepLocalSubtitle:
          '存档始终保留在 RewindBox 本地，并在每次游玩结束后自动镜像到云端唯一备份。',
      keepLocalRequiresFolder: '请先关联云端文件夹以启用同步。',
      includedTitle: '备份内容',
      includeSaves: '游戏存档',
      includeSavesSubtitle:
          '所有内置主机（Libretro、3DS、PS1、DS、GC/Wii、PS2、PS3、Xbox 360、Switch 1 & 2）',
      includeSavestates: '即时存档',
      includeSavestatesSubtitle:
          '快速快照（可能会增加备份体积）',
      includeConfig: 'RewindBox 配置',
      includeConfigSubtitle:
          '应用设置、核心配置、快捷键与数据库（不含 ROM、BIOS、密钥与令牌）',
      backupSectionTitle: '单一备份与恢复',
      noBackupFound: '此文件夹中尚未找到 RewindBox 备份。',
      backupSummaryLine:
          '{date} · {size} · {files} 个文件（存档 {saves}，即时 {states}，配置 {config}）',
      backupNotDownloaded:
          '位于云端 — 恢复时将自动下载。',
      createOrReplaceBackup: '创建 / 更新备份',
      createOrReplaceHint:
          '以原子方式替换旧备份，避免占用过多云端空间。',
      restoreBackup: '恢复备份',
      restoreFromFile: '从文件恢复…',
      restoreDialogTitle: '恢复备份',
      restoreDialogBody:
          '现有本地文件会在替换前备份到安全目录。选择从 {source} 恢复的内容：',
      restoreAll: '全部恢复',
      restoreSavesOnly: '仅存档与即时存档',
      restoreConfigOnly: '仅配置',
      lastSyncLabel: '上次云端备份：{date}',
      lastSyncErrorLabel: '上次同步错误：{error}',
      phaseScanning: '正在扫描 RewindBox 数据…',
      phaseArchiving: '正在创建并校验备份…',
      phaseUploading: '正在替换云端备份…',
      phaseDownloading: '正在从云端下载…',
      phaseVerifying: '正在校验 SHA-256…',
      phaseRestoring: '正在恢复文件…',
      backupDone: '云端备份已创建（{size}）。',
      backupReplaced: '备份已更新并替换旧备份（{size}）。',
      restoreDone: '已恢复 {files} 个文件。',
      restoreDoneRestartHint: '请重启 RewindBox 以加载恢复的设置与游戏库。',
      folderLinked: '已关联 {folder} ({provider})。',
      folderUnlinked: '已取消关联。本地存档完好无损。',
      errorNoFolder: '请先关联 iCloud 云盘或 Google 云端硬盘文件夹。',
      errorNoCategories: '请至少选择一个类别。',
      errorAccessLost:
          '云端文件夹访问权限已失效，请点击 iCloud 云盘或 Google 云端硬盘重新关联。',
      errorBackupMissing: '在已关联的文件夹中未找到备份文件。',
      errorInvalidArchive: '此备份文件无效或不受支持。',
      errorChecksum: '完整性校验失败，未修改任何本地文件。',
      errorBusy: '另一个备份或恢复任务正在进行中。',
      errorGeneric: '操作失败：{detail}',
      refresh: '刷新',
      exportBackup: '导出到文件…',
      exportDone: '备份已导出（{size}）。',
      googleConnected: '已连接 Google 云端硬盘（{account}）。',
      googleClientIdTitle: 'Google 云端硬盘 OAuth 客户端 ID',
      googleClientIdBody:
          '粘贴已启用 Google Drive API 和 drive.file 权限的免费 Google Cloud iOS OAuth 客户端 ID 即可直接登录。',
      googleClientIdHint: '123456-abc.apps.googleusercontent.com',
      saveAndConnect: '保存并连接',
      errorGoogleClientId: '尚未配置 Google 云端硬盘 iOS 客户端 ID。',
      errorGoogleClientIdInvalid:
          '请输入以 .apps.googleusercontent.com 结尾的有效 iOS 客户端 ID。',
      errorGoogleDrive: 'Google 云端硬盘错误：{detail}',
      signingSectionTitle: '应用签名',
      signingExpiresInDays: '{days} 天后过期',
      signingExpiresInOneDay: '1 天后过期',
      signingExpiresInHours: '{hours} 小时后过期',
      signingExpiresInOneHour: '1 小时后过期',
      signingExpiresSoon: '不到 1 小时后过期',
      signingExpired: '已过期',
      signingExpirationDate: '过期时间：{date}',
      signingSignedOn: '签名时间：{date}',
      signingResignHint:
          '请在过期前重新签名 RewindBox（并建议在下方备份存档）。',
      signingUnavailable:
          '未检测到过期描述文件（App Store、TestFlight 或永久安装）。',
    },
    'zh_Hant': {
      toolTitle: 'RewindBox Center',
      toolSubtitleNotConfigured:
          '將存檔、即時存檔與設定備份並還原至 iCloud 雲碟或 Google 雲端硬碟',
      toolSubtitleReady:
          '已連結 {folder} ({provider}) — 點選以備份或還原',
      toolSubtitleSyncOn:
          '本機 + 雲端雙保存已開啟：{folder} ({provider})',
      screenTitle: 'RewindBox Center',
      destinationTitle: '雲端位置',
      destinationNotLinked: '尚未連結資料夾',
      destinationSubtitle:
          '透過 Apple「檔案」選擇 iCloud 雲碟資料夾，或直接登入 Google 雲端硬碟。相容 SideStore 與 AltStore。',
      providerICloud: 'iCloud 雲碟',
      providerGoogleDrive: 'Google 雲端硬碟',
      providerFiles: '檔案',
      linkICloud: 'iCloud 雲碟',
      linkGoogleDrive: 'Google 雲端硬碟',
      unlinkFolder: '取消連結',
      pickerHintTitle: '選擇 {provider} 資料夾',
      pickerHintBody:
          '在 Apple「檔案」中開啟 {provider}，點選新增資料夾（＋）建立「RewindBox Backup」，進入資料夾後再點選「開啟」。',
      continueToPicker: '開啟檔案',
      cancel: '取消',
      keepLocalTitle: '同時保留於 RewindBox 與雲端',
      keepLocalSubtitle:
          '存檔始終保留在 RewindBox 本機，並在每次遊玩結束後自動鏡像至雲端單一備份。',
      keepLocalRequiresFolder: '請先連結雲端資料夾以啟用同步。',
      includedTitle: '備份內容',
      includeSaves: '遊戲存檔',
      includeSavesSubtitle:
          '所有內建主機（Libretro、3DS、PS1、DS、GC/Wii、PS2、PS3、Xbox 360、Switch 1 & 2）',
      includeSavestates: '即時存檔',
      includeSavestatesSubtitle:
          '快速快照（可能會增加備份容量）',
      includeConfig: 'RewindBox 設定',
      includeConfigSubtitle:
          '應用程式設定、核心設定、快捷鍵與資料庫（不含 ROM、BIOS、金鑰與權杖）',
      backupSectionTitle: '單一備份與還原',
      noBackupFound: '此資料夾中尚未找到 RewindBox 備份。',
      backupSummaryLine:
          '{date} · {size} · {files} 個檔案（存檔 {saves}，即時 {states}，設定 {config}）',
      backupNotDownloaded:
          '位於雲端 — 還原時將自動下載。',
      createOrReplaceBackup: '建立 / 更新備份',
      createOrReplaceHint:
          '以原子方式取代舊備份，避免佔用過多雲端空間。',
      restoreBackup: '還原備份',
      restoreFromFile: '從檔案還原…',
      restoreDialogTitle: '還原備份',
      restoreDialogBody:
          '現有本機檔案會在取代前備份至安全目錄。選擇從 {source} 還原的項目：',
      restoreAll: '全部還原',
      restoreSavesOnly: '僅存檔與即時存檔',
      restoreConfigOnly: '僅設定',
      lastSyncLabel: '上次雲端備份：{date}',
      lastSyncErrorLabel: '上次同步錯誤：{error}',
      phaseScanning: '正在掃描 RewindBox 資料…',
      phaseArchiving: '正在建立並驗證備份…',
      phaseUploading: '正在取代雲端備份…',
      phaseDownloading: '正在從雲端下載…',
      phaseVerifying: '正在驗證 SHA-256…',
      phaseRestoring: '正在還原檔案…',
      backupDone: '雲端備份已建立（{size}）。',
      backupReplaced: '備份已更新並取代舊備份（{size}）。',
      restoreDone: '已還原 {files} 個檔案。',
      restoreDoneRestartHint: '請重新啟動 RewindBox 以載入還原的設定與遊戲庫。',
      folderLinked: '已連結 {folder} ({provider})。',
      folderUnlinked: '已取消連結。本機存檔完好無損。',
      errorNoFolder: '請先連結 iCloud 雲碟或 Google 雲端硬碟資料夾。',
      errorNoCategories: '請至少選擇一個類別。',
      errorAccessLost:
          '雲端資料夾存取權限已失效，請點選 iCloud 雲碟或 Google 雲端硬碟重新連結。',
      errorBackupMissing: '在已連結的資料夾中找不到備份檔案。',
      errorInvalidArchive: '此備份檔案無效或不支援。',
      errorChecksum: '完整性驗證失敗，未修改任何本機檔案。',
      errorBusy: '另一個備份或還原工作正在進行中。',
      errorGeneric: '操作失敗：{detail}',
      refresh: '重新整理',
      exportBackup: '匯出至檔案…',
      exportDone: '備份已匯出（{size}）。',
      googleConnected: '已連結 Google 雲端硬碟（{account}）。',
      googleClientIdTitle: 'Google 雲端硬碟 OAuth 用戶端 ID',
      googleClientIdBody:
          '貼上已啟用 Google Drive API 與 drive.file 權限的免費 Google Cloud iOS OAuth 用戶端 ID 即可直接登入。',
      googleClientIdHint: '123456-abc.apps.googleusercontent.com',
      saveAndConnect: '儲存並連結',
      errorGoogleClientId: '尚未設定 Google 雲端硬碟 iOS 用戶端 ID。',
      errorGoogleClientIdInvalid:
          '請輸入以 .apps.googleusercontent.com 結尾的有效 iOS 用戶端 ID。',
      errorGoogleDrive: 'Google 雲端硬碟錯誤：{detail}',
      signingSectionTitle: '應用程式簽章',
      signingExpiresInDays: '{days} 天後過期',
      signingExpiresInOneDay: '1 天後過期',
      signingExpiresInHours: '{hours} 小時後過期',
      signingExpiresInOneHour: '1 小時後過期',
      signingExpiresSoon: '不到 1 小時後過期',
      signingExpired: '已過期',
      signingExpirationDate: '過期時間：{date}',
      signingSignedOn: '簽章時間：{date}',
      signingResignHint:
          '請在過期前重新簽章 RewindBox（並建議在下方備份存檔）。',
      signingUnavailable:
          '未偵測到過期描述檔（App Store、TestFlight 或永久安裝）。',
    },
  };

  static String _resolveLang(Locale locale) {
    final code = locale.languageCode;
    final script = locale.scriptCode;
    final country = locale.countryCode;
    if (code == 'zh' && (script == 'Hant' || country == 'TW' || country == 'HK' || country == 'MO')) {
      return 'zh_Hant';
    }
    if (values.containsKey(code)) return code;
    return 'en';
  }

  static String text(BuildContext context, String key) {
    final locale = Localizations.maybeLocaleOf(context) ?? const Locale('en');
    final lang = _resolveLang(locale);
    return values[lang]?[key] ?? values['en']?[key] ?? key;
  }

  static String format(
    BuildContext context,
    String key,
    Map<String, Object?> params,
  ) {
    var out = text(context, key);
    for (final entry in params.entries) {
      out = out.replaceAll('{${entry.key}}', entry.value?.toString() ?? '');
    }
    return out;
  }
}
