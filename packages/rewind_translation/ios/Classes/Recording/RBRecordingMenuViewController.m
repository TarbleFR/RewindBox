// SPDX-License-Identifier: GPL-2.0-or-later
#import "../Public/RewindTranslation.h"

#import <UIKit/UIKit.h>

static NSString *RBRecLocaleCode(NSString * _Nullable raw) {
    NSString *tag = raw.length > 0 ? raw : (NSLocale.preferredLanguages.firstObject ?: @"en");
    NSString *norm = [[tag lowercaseString] stringByReplacingOccurrencesOfString:@"_" withString:@"-"];
    if ([norm hasPrefix:@"zh-hant"] || [norm hasPrefix:@"zh-tw"] ||
        [norm hasPrefix:@"zh-hk"] || [norm hasPrefix:@"zh-mo"]) {
        return @"zh_Hant";
    }
    if ([norm hasPrefix:@"zh"]) return @"zh";
    for (NSString *code in @[@"fr", @"de", @"es", @"it", @"pt", @"ru", @"id", @"ja", @"ko", @"en"]) {
        if ([norm hasPrefix:code]) return code;
    }
    return @"en";
}

static NSDictionary<NSString *, NSString *> *RBRecStrings(NSString * _Nullable locale) {
    static NSDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *tables;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        tables = @{
            @"en": @{
                @"title": @"Video recording",
                @"start": @"Start recording · 60 fps",
                @"stop": @"Stop recording",
                @"share": @"Share last video",
                @"busy": @"Preparing video…",
                @"noVideo": @"No finished video yet.",
                @"failed": @"Recording failed. Stop any other screen capture and check free storage.",
                @"active": @"● REC",
                @"fps": @"60 fps",
                @"help": @"Hardware zero-copy H.264 up to 60 fps on E-cores. Native internal resolution is kept (no downgrade). HUD shows live FPS & no-JIT mode. Files → RewindBox → Recordings → %@.",
                @"close": @"Resume",
            },
            @"fr": @{
                @"title": @"Enregistrement vidéo",
                @"start": @"Démarrer · 60 i/s",
                @"stop": @"Arrêter la vidéo",
                @"share": @"Partager la dernière vidéo",
                @"busy": @"Traitement de la vidéo…",
                @"noVideo": @"Aucune vidéo terminée.",
                @"failed": @"Impossible d’enregistrer. Arrêtez toute autre capture et vérifiez l’espace libre.",
                @"active": @"● REC",
                @"fps": @"60 i/s",
                @"help": @"Encodage matériel zéro-copie H.264 jusqu’à 60 i/s sur les E-cores. La résolution interne native est conservée (aucune baisse). Le HUD affiche les FPS et le mode sans JIT. Fichiers → RewindBox → Recordings → %@.",
                @"close": @"Reprendre",
            },
            @"de": @{
                @"title": @"Videoaufnahme",
                @"start": @"Starten · 60 fps",
                @"stop": @"Aufnahme stoppen",
                @"share": @"Letztes Video teilen",
                @"busy": @"Video wird vorbereitet…",
                @"noVideo": @"Noch kein fertiges Video.",
                @"failed": @"Aufnahme fehlgeschlagen. Beende andere Bildschirmaufnahmen und prüfe den Speicher.",
                @"active": @"● REC",
                @"fps": @"60 fps",
                @"help": @"Hardware-Zero-Copy-H.264 bis 60 fps auf E-Cores. Die native interne Auflösung bleibt erhalten. Das HUD zeigt FPS und den Modus ohne JIT. Dateien → RewindBox → Recordings → %@.",
                @"close": @"Fortsetzen",
            },
            @"es": @{
                @"title": @"Grabación de vídeo",
                @"start": @"Iniciar · 60 fps",
                @"stop": @"Detener grabación",
                @"share": @"Compartir último vídeo",
                @"busy": @"Preparando vídeo…",
                @"noVideo": @"Aún no hay ningún vídeo terminado.",
                @"failed": @"No se pudo grabar. Detén otras capturas y comprueba el espacio libre.",
                @"active": @"● REC",
                @"fps": @"60 fps",
                @"help": @"H.264 por hardware sin copia hasta 60 fps en E-cores. Se mantiene la resolución interna nativa. El HUD muestra FPS y modo sin JIT. Archivos → RewindBox → Recordings → %@.",
                @"close": @"Reanudar",
            },
            @"it": @{
                @"title": @"Registrazione video",
                @"start": @"Avvia · 60 fps",
                @"stop": @"Interrompi registrazione",
                @"share": @"Condividi ultimo video",
                @"busy": @"Preparazione video…",
                @"noVideo": @"Nessun video completato.",
                @"failed": @"Registrazione non riuscita. Interrompi altre catture e controlla lo spazio libero.",
                @"active": @"● REC",
                @"fps": @"60 fps",
                @"help": @"H.264 hardware zero-copy fino a 60 fps su E-core. Risoluzione interna nativa mantenuta. L’HUD mostra FPS e modalità senza JIT. File → RewindBox → Recordings → %@.",
                @"close": @"Riprendi",
            },
            @"pt": @{
                @"title": @"Gravação de vídeo",
                @"start": @"Iniciar · 60 fps",
                @"stop": @"Parar gravação",
                @"share": @"Partilhar último vídeo",
                @"busy": @"A preparar vídeo…",
                @"noVideo": @"Ainda não existe um vídeo concluído.",
                @"failed": @"Falha ao gravar. Pare outras capturas e verifique o espaço livre.",
                @"active": @"● REC",
                @"fps": @"60 fps",
                @"help": @"H.264 por hardware sem cópia até 60 fps em E-cores. Resolução interna nativa mantida. O HUD mostra FPS e modo sem JIT. Ficheiros → RewindBox → Recordings → %@.",
                @"close": @"Retomar",
            },
            @"ru": @{
                @"title": @"Запись видео",
                @"start": @"Начать · 60 кадр/с",
                @"stop": @"Остановить запись",
                @"share": @"Поделиться видео",
                @"busy": @"Подготовка видео…",
                @"noVideo": @"Готового видео пока нет.",
                @"failed": @"Ошибка записи. Остановите другие записи экрана и проверьте свободное место.",
                @"active": @"● REC",
                @"fps": @"60 кадр/с",
                @"help": @"Аппаратный H.264 zero-copy до 60 кадр/с на E-ядрах. Внутреннее разрешение не снижается. HUD показывает FPS и режим без JIT. Файлы → RewindBox → Recordings → %@.",
                @"close": @"Продолжить",
            },
            @"id": @{
                @"title": @"Perekaman video",
                @"start": @"Mulai · 60 fps",
                @"stop": @"Hentikan rekaman",
                @"share": @"Bagikan video terakhir",
                @"busy": @"Menyiapkan video…",
                @"noVideo": @"Belum ada video yang selesai.",
                @"failed": @"Gagal merekam. Hentikan tangkapan layar lain dan periksa ruang kosong.",
                @"active": @"● REC",
                @"fps": @"60 fps",
                @"help": @"H.264 perangkat keras zero-copy hingga 60 fps di E-core. Resolusi internal asli tetap terjaga. HUD menampilkan FPS & mode tanpa JIT. Files → RewindBox → Recordings → %@.",
                @"close": @"Lanjutkan",
            },
            @"ja": @{
                @"title": @"動画録画",
                @"start": @"録画開始 · 60 fps",
                @"stop": @"録画停止",
                @"share": @"最新の動画を共有",
                @"busy": @"動画を準備中…",
                @"noVideo": @"完了した動画はありません。",
                @"failed": @"録画に失敗しました。他の画面収録を停止し、空き容量を確認してください。",
                @"active": @"● REC",
                @"fps": @"60 fps",
                @"help": @"Eコア上で最大60 fpsのハードウェアH.264ゼロコピー録画。内部解像度は維持されます。HUDにFPSとJITなしモードを表示します。ファイル → RewindBox → Recordings → %@。",
                @"close": @"再開",
            },
            @"ko": @{
                @"title": @"동영상 녹화",
                @"start": @"녹화 시작 · 60 fps",
                @"stop": @"녹화 중지",
                @"share": @"최근 동영상 공유",
                @"busy": @"동영상 준비 중…",
                @"noVideo": @"완료된 동영상이 없습니다.",
                @"failed": @"녹화에 실패했습니다. 다른 화면 녹화를 중지하고 저장 공간을 확인하세요.",
                @"active": @"● REC",
                @"fps": @"60 fps",
                @"help": @"E코어에서 최대 60 fps 하드웨어 H.264 제로카피 녹화. 기본 내부 해상도를 유지합니다. HUD에 FPS 및 JIT 없음 모드가 표시됩니다. 파일 → RewindBox → Recordings → %@.",
                @"close": @"계속",
            },
            @"zh": @{
                @"title": @"视频录制",
                @"start": @"开始录制 · 60 fps",
                @"stop": @"停止录制",
                @"share": @"分享最新视频",
                @"busy": @"正在处理视频…",
                @"noVideo": @"暂无已完成的视频。",
                @"failed": @"录制失败。请停止其他录屏并检查可用空间。",
                @"active": @"● REC",
                @"fps": @"60 fps",
                @"help": @"在能效核上以硬件零拷贝 H.264 最高 60 fps 录制，保留原生内部分辨率。HUD 显示帧率与无 JIT 模式。文件 → RewindBox → Recordings → %@。",
                @"close": @"继续",
            },
            @"zh_Hant": @{
                @"title": @"影片錄製",
                @"start": @"開始錄製 · 60 fps",
                @"stop": @"停止錄製",
                @"share": @"分享最新影片",
                @"busy": @"正在處理影片…",
                @"noVideo": @"尚無已完成的影片。",
                @"failed": @"錄製失敗。請停止其他錄影並檢查可用空間。",
                @"active": @"● REC",
                @"fps": @"60 fps",
                @"help": @"在節能核心上以硬體零拷貝 H.264 最高 60 fps 錄製，保留原生內部分辨率。HUD 顯示幀率與無 JIT 模式。檔案 → RewindBox → Recordings → %@。",
                @"close": @"繼續",
            },
        };
    });
    NSString *code = RBRecLocaleCode(locale);
    return tables[code] ?: tables[@"en"];
}

NSString *RBRecordingMenuTitle(NSString * _Nullable locale) {
    return RBRecStrings(locale)[@"title"];
}

NSString *RBRecordingMenuSummary(NSString * _Nullable locale) {
    NSDictionary<NSString *, NSString *> *s = RBRecStrings(locale);
    return RBVideoRecordingController.sharedController.isActive ? s[@"active"] : s[@"fps"];
}

@interface RBRecordingMenuViewController ()
@property(nonatomic, copy) NSString *engineFolder;
@property(nonatomic, copy) NSString *localeTag;
@property(nonatomic, copy, nullable) dispatch_block_t onCloseAndResume;
@property(nonatomic, strong, nullable) NSError *lastError;
@end

@implementation RBRecordingMenuViewController

+ (instancetype)controllerForEngine:(NSString *)engineFolder
                             locale:(nullable NSString *)locale
                   onCloseAndResume:(nullable dispatch_block_t)onCloseAndResume {
    RBRecordingMenuViewController *vc = [[RBRecordingMenuViewController alloc]
        initWithStyle:UITableViewStyleInsetGrouped];
    vc.engineFolder = engineFolder.length > 0 ? engineFolder : @"RewindBox";
    vc.localeTag = locale ?: @"";
    vc.onCloseAndResume = onCloseAndResume;
    vc.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    return vc;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    NSDictionary<NSString *, NSString *> *s = RBRecStrings(self.localeTag);
    self.title = s[@"title"];
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.tableView.accessibilityIdentifier = @"rewindbox.recording.menu";
    if (self.onCloseAndResume) {
        __weak typeof(self) weakSelf = self;
        self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
            initWithPrimaryAction:[UIAction actionWithTitle:s[@"close"]
                                                      image:nil
                                                 identifier:nil
                                                    handler:^(__unused UIAction *a) {
                                                        if (weakSelf.onCloseAndResume) weakSelf.onCloseAndResume();
                                                    }]];
    }
    [NSNotificationCenter.defaultCenter addObserver:self
                                             selector:@selector(recordingStateChanged:)
                                                 name:RBVideoRecordingStateDidChangeNotification
                                               object:RBVideoRecordingController.sharedController];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)recordingStateChanged:(NSNotification *)note {
    NSError *err = note.userInfo[@"error"];
    if (err) self.lastError = err;
    [self refreshUI];
}

- (void)refreshUI {
    RBVideoRecordingState st = RBVideoRecordingController.sharedController.state;
    BOOL busy = (st == RBVideoRecordingStateStarting || st == RBVideoRecordingStateStopping);
    self.navigationItem.rightBarButtonItem.enabled = !busy;
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(__unused UITableView *)tv {
    return 1;
}

- (NSInteger)tableView:(__unused UITableView *)tv numberOfRowsInSection:(__unused NSInteger)section {
    return 2;
}

- (nullable NSString *)tableView:(__unused UITableView *)tv
         titleForFooterInSection:(__unused NSInteger)section {
    NSDictionary<NSString *, NSString *> *s = RBRecStrings(self.localeTag);
    NSString *help = [NSString stringWithFormat:s[@"help"], self.engineFolder];
    if (self.lastError) {
        return [NSString stringWithFormat:@"%@\n\n%@", s[@"failed"], help];
    }
    return help;
}

- (UITableViewCell *)tableView:(__unused UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                                    reuseIdentifier:nil];
    NSDictionary<NSString *, NSString *> *s = RBRecStrings(self.localeTag);
    RBVideoRecordingController *rec = RBVideoRecordingController.sharedController;
    RBVideoRecordingState st = rec.state;
    BOOL busy = (st == RBVideoRecordingStateStarting || st == RBVideoRecordingStateStopping);
    BOOL active = (st == RBVideoRecordingStateRecording);
    NSURL *videoURL = [rec lastRecordingURLForEngine:self.engineFolder];

    if (indexPath.row == 0) {
        cell.textLabel.text = active ? s[@"stop"] : s[@"start"];
        cell.textLabel.textColor = active ? UIColor.systemRedColor : UIColor.systemIndigoColor;
        cell.imageView.image = [UIImage systemImageNamed:(active ? @"stop.circle.fill" : @"record.circle")];
        cell.imageView.tintColor = active ? UIColor.systemRedColor : UIColor.systemIndigoColor;
        cell.detailTextLabel.text = busy ? s[@"busy"] : nil;
        cell.accessibilityIdentifier = @"rewindbox.recording.toggle";
        cell.userInteractionEnabled = !busy;
        cell.textLabel.alpha = busy ? 0.5 : 1.0;
    } else {
        BOOL canShare = (!rec.isActive && videoURL != nil);
        cell.textLabel.text = s[@"share"];
        cell.imageView.image = [UIImage systemImageNamed:@"square.and.arrow.up"];
        cell.imageView.tintColor = canShare ? UIColor.systemIndigoColor : UIColor.secondaryLabelColor;
        cell.textLabel.textColor = canShare ? UIColor.labelColor : UIColor.secondaryLabelColor;
        cell.detailTextLabel.text = videoURL ? videoURL.lastPathComponent : s[@"noVideo"];
        cell.accessibilityIdentifier = @"rewindbox.recording.share";
        cell.userInteractionEnabled = canShare;
    }
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tv deselectRowAtIndexPath:indexPath animated:YES];
    RBVideoRecordingController *rec = RBVideoRecordingController.sharedController;
    if (rec.state == RBVideoRecordingStateStarting || rec.state == RBVideoRecordingStateStopping) return;

    __weak typeof(self) weakSelf = self;
    if (indexPath.row == 0) {
        self.lastError = nil;
        if (rec.isActive) {
            [rec stopWithCompletion:^(__unused NSURL *url, NSError *error) {
                typeof(self) s = weakSelf;
                if (!s) return;
                s.lastError = error;
                [s refreshUI];
            }];
        } else {
            [rec startForEngine:self.engineFolder completion:^(NSError *error) {
                typeof(self) s = weakSelf;
                if (!s) return;
                if (error) {
                    s.lastError = error;
                    [s refreshUI];
                } else if (s.onCloseAndResume) {
                    s.onCloseAndResume();
                } else {
                    [s refreshUI];
                }
            }];
        }
        [self refreshUI];
    } else {
        NSURL *videoURL = [rec lastRecordingURLForEngine:self.engineFolder];
        if (!videoURL || rec.isActive || self.presentedViewController) return;
        UIActivityViewController *share = [[UIActivityViewController alloc]
            initWithActivityItems:@[videoURL] applicationActivities:nil];
        share.popoverPresentationController.sourceView = self.view;
        share.popoverPresentationController.sourceRect = CGRectMake(
            CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
        [self presentViewController:share animated:YES completion:nil];
    }
}

@end
