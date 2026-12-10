#import "DolphinNetPlaySheet.h"
#import "DOLNetPlayIcon.h"
#import "DOLNetPlayPreferences.h"
#import "DOLOrientation.h"

static void DOLNetPlayOnMain(dispatch_block_t block) {
  if (NSThread.isMainThread) block();
  else dispatch_async(dispatch_get_main_queue(), block);
}

@interface DolphinNetPlaySheet ()
@property(nonatomic, strong) UISegmentedControl* tabControl;
@property(nonatomic, assign) NSInteger selectedTab;  // 0: Browse, 1: Join, 2: Host
@property(nonatomic, copy, nullable) NSDictionary* versionInfo;
@property(nonatomic, copy) NSArray<NSDictionary*>* localGames;
@property(nonatomic, copy) NSArray<NSDictionary*>* publicSessions;
@property(nonatomic, copy) NSString* localVersion;
@property(nonatomic, copy) NSString* browseError;
@property(nonatomic, assign) BOOL loadingSessions;
@property(nonatomic, assign) BOOL busy;
@property(nonatomic, copy, nullable) NSDictionary* roomState;
@property(nonatomic, strong, nullable) NSTimer* pollTimer;
@property(nonatomic, assign) BOOL pollInFlight;
// Browse filters
@property(nonatomic, copy) NSString* filterQuery;
@property(nonatomic, copy) NSString* filterRegion;
@property(nonatomic, assign) BOOL hideInGame;
@property(nonatomic, assign) BOOL hideIncompatible;
// Join & Host draft fields
@property(nonatomic, copy) NSString* nickname;
@property(nonatomic, assign) BOOL joinUseTraversal;
@property(nonatomic, copy) NSString* joinAddress;
@property(nonatomic, assign) NSInteger joinPort;
@property(nonatomic, copy) NSString* hostGamePath;
@property(nonatomic, copy) NSString* hostGameName;
@property(nonatomic, assign) BOOL hostUseTraversal;
@property(nonatomic, assign) NSInteger hostPort;
@property(nonatomic, assign) BOOL hostUseIndex;
@property(nonatomic, copy) NSString* hostIndexName;
@property(nonatomic, copy) NSString* hostIndexRegion;
@property(nonatomic, copy) NSString* hostIndexPassword;
@property(nonatomic, assign) NSInteger hostBuffer;
@property(nonatomic, copy) NSString* hostNetworkMode;
@property(nonatomic, assign) BOOL hostSyncSaves;
@property(nonatomic, assign) BOOL hostWriteSaves;
@property(nonatomic, assign) BOOL hostSyncCodes;
@property(nonatomic, assign) BOOL hostStrictSync;
@end

@implementation DolphinNetPlaySheet

- (instancetype)init {
  self = [super initWithStyle:UITableViewStyleInsetGrouped];
  if (self) {
    _localGames = @[];
    _publicSessions = @[];
    _localVersion = @"";
    _browseError = @"";
    _filterQuery = @"";
    _filterRegion = @"";
    _hideInGame = NO;
    _hideIncompatible = NO;
    NSDictionary* prefs = DOLNetPlayStoredPreferences();
    _nickname = prefs[@"nickname"] ?: @"Player";
    _joinUseTraversal = [prefs[@"useTraversal"] boolValue];
    _joinAddress = prefs[@"lastAddress"] ?: @"";
    _joinPort = [prefs[@"connectPort"] integerValue] ?: 2626;
    _hostUseTraversal = [prefs[@"useTraversal"] boolValue];
    _hostPort = [prefs[@"hostPort"] integerValue] ?: 2626;
    _hostUseIndex = [prefs[@"useIndex"] boolValue];
    _hostIndexName = prefs[@"indexName"] ?: @"";
    _hostIndexRegion = prefs[@"region"] ?: @"EU";
    _hostIndexPassword = @"";
    _hostBuffer = [prefs[@"buffer"] integerValue];
    _hostNetworkMode = prefs[@"networkMode"] ?: @"fixeddelay";
    _hostSyncSaves = [prefs[@"syncSaves"] boolValue];
    _hostWriteSaves = [prefs[@"writeSaves"] boolValue];
    _hostSyncCodes = [prefs[@"syncCodes"] boolValue];
    _hostStrictSync = [prefs[@"strictSettingsSync"] boolValue];
  }
  return self;
}

- (void)dealloc {
  [_pollTimer invalidate];
  _pollTimer = nil;
}

- (NSString*)text:(NSString*)key fallback:(NSString*)fallback {
  NSString* prefixed = [@"netplay." stringByAppendingString:key];
  NSString* v = self.labels[prefixed];
  if (v.length > 0) return v;
  v = self.labels[key];
  return v.length > 0 ? v : fallback;
}

- (BOOL)isRoomActive {
  return [self.roomState[@"active"] boolValue];
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
  const UIInterfaceOrientationMask session = DOLOrientationGameMask();
  return session != 0 ? session : UIInterfaceOrientationMaskLandscape;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
  self.view.backgroundColor = [UIColor colorWithRed:0.08 green:0.09 blue:0.12 alpha:1.0];
  self.tableView.backgroundColor = self.view.backgroundColor;
  self.tableView.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.12];

  UINavigationBarAppearance* app = [UINavigationBarAppearance new];
  [app configureWithOpaqueBackground];
  app.backgroundColor = [UIColor colorWithRed:0.10 green:0.11 blue:0.15 alpha:1.0];
  app.titleTextAttributes = @{NSForegroundColorAttributeName: UIColor.whiteColor};
  self.navigationController.navigationBar.standardAppearance = app;
  self.navigationController.navigationBar.scrollEdgeAppearance = app;
  self.navigationController.navigationBar.tintColor = UIColor.systemTealColor;

  self.title = [self text:@"title" fallback:@"Netplay"];
  self.navigationItem.rightBarButtonItem =
      [[UIBarButtonItem alloc] initWithTitle:[self text:@"close" fallback:@"Close"]
                                       style:UIBarButtonItemStyleDone
                                      target:self
                                      action:@selector(closePressed)];

  self.tabControl = [[UISegmentedControl alloc] initWithItems:@[
    [self text:@"tabBrowse" fallback:@"Parties"],
    [self text:@"tabJoin" fallback:@"Join"],
    [self text:@"tabHost" fallback:@"Host"],
  ]];
  self.tabControl.selectedSegmentIndex = 0;
  [self.tabControl addTarget:self action:@selector(tabChanged:) forControlEvents:UIControlEventValueChanged];
  self.navigationItem.titleView = self.tabControl;

  if (self.currentGamePath.length > 0) {
    self.hostGamePath = self.currentGamePath;
    self.hostGameName = self.currentGameTitle.length > 0
        ? self.currentGameTitle
        : self.currentGamePath.lastPathComponent.stringByDeletingPathExtension;
  } else {
    self.hostGamePath = @"";
    self.hostGameName = @"";
  }

  [self loadInitialData];
}

- (void)viewDidAppear:(BOOL)animated {
  [super viewDidAppear:animated];
  [self startPolling];
}

- (void)viewWillDisappear:(BOOL)animated {
  [super viewWillDisappear:animated];
  [self.pollTimer invalidate];
  self.pollTimer = nil;
}

- (void)closePressed {
  [self.pollTimer invalidate];
  self.pollTimer = nil;
  if (self.closeRequested) self.closeRequested();
  else [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)tabChanged:(UISegmentedControl*)sender {
  self.selectedTab = sender.selectedSegmentIndex;
  [self.tableView reloadData];
}

- (void)loadInitialData {
  __weak DolphinNetPlaySheet* weakSelf = self;
  if (self.fetchVersion) {
    self.fetchVersion(^(NSDictionary* info) {
      DOLNetPlayOnMain(^{
        DolphinNetPlaySheet* strongSelf = weakSelf;
        if (!strongSelf || !info) return;
        strongSelf.versionInfo = info;
        if ([info[@"version"] isKindOfClass:NSString.class]) strongSelf.localVersion = info[@"version"];
        [strongSelf.tableView reloadData];
      });
    });
  }
  if (self.fetchLocalGames) {
    self.fetchLocalGames(^(NSArray<NSDictionary*>* games) {
      DOLNetPlayOnMain(^{
        DolphinNetPlaySheet* strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.localGames = games ?: @[];
        if (strongSelf.hostGamePath.length == 0 && strongSelf.localGames.count > 0) {
          strongSelf.hostGamePath = strongSelf.localGames.firstObject[@"path"] ?: @"";
          strongSelf.hostGameName = strongSelf.localGames.firstObject[@"name"] ?: @"";
        }
        [strongSelf.tableView reloadData];
      });
    });
  }
  [self refreshRoomState];
  [self refreshPublicSessions];
}

- (void)startPolling {
  [self.pollTimer invalidate];
  __weak DolphinNetPlaySheet* weakSelf = self;
  self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:0.7 repeats:YES block:^(__unused NSTimer* timer) {
    [weakSelf refreshRoomState];
  }];
}

- (void)refreshRoomState {
  if (!self.readState || self.pollInFlight) return;
  self.pollInFlight = YES;
  __weak DolphinNetPlaySheet* weakSelf = self;
  self.readState(^(NSDictionary* state) {
    DOLNetPlayOnMain(^{
      DolphinNetPlaySheet* strongSelf = weakSelf;
      if (!strongSelf) return;
      strongSelf.pollInFlight = NO;
      const BOOL wasActive = strongSelf.isRoomActive;
      strongSelf.roomState = state;
      const BOOL nowActive = strongSelf.isRoomActive;
      strongSelf.navigationItem.titleView = nowActive ? nil : strongSelf.tabControl;
      if (nowActive) strongSelf.title = [strongSelf text:@"lobbyTitle" fallback:@"Netplay Room"];
      else strongSelf.title = [strongSelf text:@"title" fallback:@"Netplay"];
      if (wasActive != nowActive || nowActive) [strongSelf.tableView reloadData];
    });
  });
}

- (void)refreshPublicSessions {
  if (!self.fetchPublicSessions || self.loadingSessions) return;
  self.loadingSessions = YES;
  self.browseError = @"";
  [self.tableView reloadData];
  NSMutableDictionary* filters = [NSMutableDictionary dictionary];
  if (self.filterRegion.length > 0) filters[@"region"] = self.filterRegion;
  __weak DolphinNetPlaySheet* weakSelf = self;
  self.fetchPublicSessions(filters, ^(NSDictionary* response) {
    DOLNetPlayOnMain(^{
      DolphinNetPlaySheet* strongSelf = weakSelf;
      if (!strongSelf) return;
      strongSelf.loadingSessions = NO;
      if ([response[@"localVersion"] isKindOfClass:NSString.class])
        strongSelf.localVersion = response[@"localVersion"];
      if ([response[@"ok"] boolValue] && [response[@"sessions"] isKindOfClass:NSArray.class]) {
        strongSelf.publicSessions = response[@"sessions"];
        strongSelf.browseError = @"";
      } else {
        strongSelf.publicSessions = @[];
        strongSelf.browseError = [response[@"error"] isKindOfClass:NSString.class]
            ? response[@"error"] : @"NO_RESPONSE";
      }
      [strongSelf.tableView reloadData];
    });
  });
}

- (NSArray<NSDictionary*>*)filteredSessions {
  NSMutableArray* out = [NSMutableArray array];
  NSString* q = [self.filterQuery stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;
  for (NSDictionary* s in self.publicSessions) {
    if (self.hideInGame && [s[@"inGame"] boolValue]) continue;
    if (self.hideIncompatible && ![s[@"versionCompatible"] boolValue]) continue;
    if (self.filterRegion.length > 0 && ![s[@"region"] isEqualToString:self.filterRegion]) continue;
    if (q.length > 0) {
      NSString* name = [s[@"name"] isKindOfClass:NSString.class] ? [s[@"name"] lowercaseString] : @"";
      NSString* game = [s[@"gameId"] isKindOfClass:NSString.class] ? [s[@"gameId"] lowercaseString] : @"";
      if (![name containsString:q] && ![game containsString:q]) continue;
    }
    [out addObject:s];
  }
  return out;
}

- (void)showAlert:(NSString*)title message:(NSString*)message {
  UIAlertController* alert = [UIAlertController alertControllerWithTitle:title
                                                                 message:message
                                                          preferredStyle:UIAlertControllerStyleAlert];
  [alert addAction:[UIAlertAction actionWithTitle:[self text:@"close" fallback:@"OK"]
                                            style:UIAlertActionStyleDefault handler:nil]];
  [self presentViewController:alert animated:YES completion:nil];
}

- (void)promptText:(NSString*)title current:(NSString*)current placeholder:(NSString*)placeholder
            secure:(BOOL)secure numeric:(BOOL)numeric done:(void (^)(NSString*))done {
  UIAlertController* alert = [UIAlertController alertControllerWithTitle:title
                                                                 message:nil
                                                          preferredStyle:UIAlertControllerStyleAlert];
  [alert addTextFieldWithConfigurationHandler:^(UITextField* tf) {
    tf.text = current;
    tf.placeholder = placeholder;
    tf.secureTextEntry = secure;
    tf.autocorrectionType = UITextAutocorrectionTypeNo;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    tf.keyboardType = numeric ? UIKeyboardTypeNumberPad : UIKeyboardTypeDefault;
  }];
  [alert addAction:[UIAlertAction actionWithTitle:[self text:@"cancel" fallback:@"Cancel"]
                                            style:UIAlertActionStyleCancel handler:nil]];
  [alert addAction:[UIAlertAction actionWithTitle:[self text:@"apply" fallback:@"OK"]
                                            style:UIAlertActionStyleDefault
                                          handler:^(__unused UIAlertAction* a) {
    done(alert.textFields.firstObject.text ?: @"");
  }]];
  [self presentViewController:alert animated:YES completion:nil];
}

- (void)toggleButtonHidden {
  const BOOL next = !DOLNetPlayButtonHidden();
  DOLSetNetPlayButtonHidden(next);
  if (self.buttonHiddenChanged) self.buttonHiddenChanged(next);
  [self.tableView reloadData];
}

- (void)persistPrefs {
  DOLNetPlaySavePreferences(@{
    @"nickname": self.nickname ?: @"Player",
    @"region": self.hostIndexRegion ?: @"EU",
    @"useTraversal": @(self.selectedTab == 1 ? self.joinUseTraversal : self.hostUseTraversal),
    @"hostPort": @(self.hostPort),
    @"connectPort": @(self.joinPort),
    @"lastAddress": self.joinAddress ?: @"",
    @"indexName": self.hostIndexName ?: @"",
    @"useIndex": @(self.hostUseIndex),
    @"buffer": @(self.hostBuffer),
    @"networkMode": self.hostNetworkMode ?: @"fixeddelay",
    @"syncSaves": @(self.hostSyncSaves),
    @"writeSaves": @(self.hostWriteSaves),
    @"syncCodes": @(self.hostSyncCodes),
    @"strictSettingsSync": @(self.hostStrictSync),
  });
}

- (NSString*)networkModeLabel:(NSString*)mode {
  if ([mode isEqualToString:@"hostinputauthority"]) return [self text:@"modeHostAuth" fallback:@"Host Input Authority"];
  if ([mode isEqualToString:@"golf"]) return [self text:@"modeGolf" fallback:@"Golf Mode"];
  return [self text:@"modeFixed" fallback:@"Fixed Delay"];
}

- (NSString*)gameStatusLabel:(NSString*)status {
  if ([status isEqualToString:@"sameGame"]) return [self text:@"statusSameGame" fallback:@"Exact match ✓"];
  if ([status isEqualToString:@"differentHash"]) return [self text:@"statusDiffHash" fallback:@"Different dump"];
  if ([status isEqualToString:@"differentRevision"]) return [self text:@"statusDiffRev" fallback:@"Different revision"];
  if ([status isEqualToString:@"differentRegion"]) return [self text:@"statusDiffRegion" fallback:@"Different region"];
  if ([status isEqualToString:@"missing"] || [status isEqualToString:@"differentGame"])
    return [self text:@"statusMissing" fallback:@"Not in library"];
  return [self text:@"statusUnknown" fallback:@"Checking…"];
}

#pragma mark - Table Data Source

- (NSInteger)numberOfSectionsInTableView:(UITableView*)tableView {
  if (self.isRoomActive) return 6;
  if (self.selectedTab == 0) return 3;  // Filters, Sessions, Display
  if (self.selectedTab == 1) return 3;  // Fields, Join button, Display
  return 5;                             // Room, Public Index, Sync, Create button, Display
}

- (NSString*)tableView:(UITableView*)tableView titleForHeaderInSection:(NSInteger)section {
  if (self.isRoomActive) {
    switch (section) {
      case 0: return [self text:@"sectionInvite" fallback:@"Invitation & Game"];
      case 1: return [self text:@"sectionMatch" fallback:@"Match Controls"];
      case 2: return [self text:@"sectionPlayers" fallback:@"Players"];
      case 3: return [self text:@"sectionSettings" fallback:@"Controllers & Sync"];
      case 4: return [self text:@"sectionChat" fallback:@"Room Chat"];
      case 5: return [self text:@"sectionHud" fallback:@"In-game Button"];
      default: return nil;
    }
  }
  if (self.selectedTab == 0) {
    if (section == 0) return [self text:@"sectionFilters" fallback:@"Filters"];
    if (section == 1) return [self text:@"sectionPublicRooms" fallback:@"Live Public Parties"];
    return [self text:@"sectionHud" fallback:@"In-game Button"];
  }
  if (self.selectedTab == 1) {
    if (section == 0) return [self text:@"sectionJoin" fallback:@"Join a Room"];
    if (section == 2) return [self text:@"sectionHud" fallback:@"In-game Button"];
    return nil;
  }
  switch (section) {
    case 0: return [self text:@"sectionHost" fallback:@"Create a Room"];
    case 1: return [self text:@"sectionIndex" fallback:@"Public Directory (Optional)"];
    case 2: return [self text:@"sectionSync" fallback:@"Synchronization"];
    case 4: return [self text:@"sectionHud" fallback:@"In-game Button"];
    default: return nil;
  }
}

- (NSInteger)tableView:(UITableView*)tableView numberOfRowsInSection:(NSInteger)section {
  if (self.isRoomActive) {
    const BOOL hosting = [self.roomState[@"hosting"] boolValue];
    const BOOL inGame = [self.roomState[@"inGame"] boolValue];
    const BOOL golf = [self.roomState[@"golfMode"] boolValue];
    NSArray* players = [self.roomState[@"players"] isKindOfClass:NSArray.class] ? self.roomState[@"players"] : @[];
    NSArray* chat = [self.roomState[@"chat"] isKindOfClass:NSArray.class] ? self.roomState[@"chat"] : @[];
    switch (section) {
      case 0: return 4;  // Code/Address, Copy+Share, Game, Index/Status
      case 1: return 1 + (hosting || inGame ? 1 : 0) + (golf && inGame ? 1 : 0);
      case 2: return MAX((NSInteger)players.count, 1);
      case 3: return hosting ? 4 : 1;  // Buffer, Pad mapping, Host Input Auth, Verify MD5
      case 4: return 1 + MIN((NSInteger)chat.count, 12);
      case 5: return 1;
      default: return 0;
    }
  }
  if (self.selectedTab == 0) {
    if (section == 0) return 5;  // Search, Region, Hide in-game, Hide incompatible, Refresh
    if (section == 1) return MAX((NSInteger)self.filteredSessions.count, 1);
    return 1;
  }
  if (self.selectedTab == 1) {
    if (section == 0) return self.joinUseTraversal ? 3 : 4;  // Nickname, Method, Code/IP, [Port]
    return 1;
  }
  switch (section) {
    case 0: return self.hostUseTraversal ? 3 : 4;  // Game, Nickname, Method, [Port]
    case 1: return self.hostUseIndex ? 4 : 1;      // Public switch, [Name, Region, Password]
    case 2: return 5;                              // Buffer, Network mode, Sync saves, Sync codes, Strict sync
    case 3: return 1;
    case 4: return 1;
    default: return 0;
  }
}

- (UITableViewCell*)tableView:(UITableView*)tableView cellForRowAtIndexPath:(NSIndexPath*)indexPath {
  UITableViewCell* cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
  cell.backgroundColor = [UIColor colorWithRed:0.13 green:0.14 blue:0.19 alpha:1.0];
  cell.textLabel.textColor = UIColor.whiteColor;
  cell.detailTextLabel.textColor = [UIColor colorWithWhite:0.75 alpha:1.0];
  cell.detailTextLabel.numberOfLines = 2;
  cell.textLabel.numberOfLines = 2;

  const NSInteger sec = indexPath.section;
  const NSInteger row = indexPath.row;

  // Shared HUD toggle section
  if ((self.isRoomActive && sec == 5) ||
      (!self.isRoomActive && ((self.selectedTab <= 1 && sec == 2) || (self.selectedTab == 2 && sec == 4)))) {
    const BOOL hidden = DOLNetPlayButtonHidden();
    cell.textLabel.text = [self text:@"hudButtonToggle" fallback:@"In-game Netplay button"];
    cell.detailTextLabel.text = hidden
        ? [self text:@"hudButtonHidden" fallback:@"Hidden (still accessible in Dolphin menu)"]
        : [self text:@"hudButtonShown" fallback:@"Visible next to the in-game menu button"];
    cell.imageView.image = DOLNetPlayIconImage(CGSizeMake(24, 24));
    cell.imageView.tintColor = hidden ? UIColor.systemGrayColor : UIColor.systemTealColor;
    cell.accessoryType = hidden ? UITableViewCellAccessoryNone : UITableViewCellAccessoryCheckmark;
    return cell;
  }

  if (self.isRoomActive) {
    NSDictionary* s = self.roomState ?: @{};
    const BOOL hosting = [s[@"hosting"] boolValue];
    const BOOL inGame = [s[@"inGame"] boolValue];
    const BOOL golf = [s[@"golfMode"] boolValue];
    const BOOL useTraversal = [s[@"useTraversal"] boolValue];
    NSString* hostCode = [s[@"hostCode"] isKindOfClass:NSString.class] ? s[@"hostCode"] : @"";
    NSString* extAddr = [s[@"externalAddress"] isKindOfClass:NSString.class] ? s[@"externalAddress"] : @"";
    NSString* tState = [s[@"traversalState"] isKindOfClass:NSString.class] ? s[@"traversalState"] : @"";
    if (sec == 0) {
      if (row == 0) {
        cell.textLabel.text = useTraversal
            ? [self text:@"hostCode" fallback:@"Host Code (Traversal)"]
            : [self text:@"directPort" fallback:@"Direct Port"];
        if (useTraversal) {
          cell.detailTextLabel.text = hostCode.length > 0
              ? (extAddr.length > 0 ? [NSString stringWithFormat:@"%@  (%@)", hostCode, extAddr] : hostCode)
              : ([tState isEqualToString:@"failure"]
                 ? [self text:@"traversalFailed" fallback:@"Traversal failed — tap to retry"]
                 : [self text:@"connecting" fallback:@"Connecting to Traversal Server…"]);
        } else {
          cell.detailTextLabel.text = [NSString stringWithFormat:@"UDP %ld", (long)[s[@"listenPort"] integerValue]];
        }
        cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
        cell.detailTextLabel.textColor = hostCode.length > 0 ? UIColor.systemGreenColor : UIColor.systemOrangeColor;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
      } else if (row == 1) {
        cell.textLabel.text = [self text:@"copyAndShare" fallback:@"Copy / Share Invite"];
        cell.detailTextLabel.text = hostCode.length > 0 ? hostCode : [self text:@"copyHint" fallback:@"Share code with friends"];
        cell.imageView.image = [UIImage systemImageNamed:@"square.and.arrow.up"];
        cell.imageView.tintColor = UIColor.systemTealColor;
      } else if (row == 2) {
        cell.textLabel.text = [s[@"selectedGameName"] length] ? s[@"selectedGameName"] : [self text:@"noGame" fallback:@"No game selected"];
        cell.detailTextLabel.text = [self gameStatusLabel:s[@"selectedGameStatus"] ?: @"unknown"];
        cell.accessoryType = (hosting && !inGame) ? UITableViewCellAccessoryDisclosureIndicator : UITableViewCellAccessoryNone;
      } else {
        cell.textLabel.text = [self text:@"roomStatus" fallback:@"Session Status"];
        NSString* idx = [s[@"indexAdded"] boolValue]
            ? [self text:@"listedPublic" fallback:@"Listed in public directory"]
            : ([s[@"indexError"] length] ? [NSString stringWithFormat:@"Index: %@", s[@"indexError"]]
                                         : [self text:@"privateRoom" fallback:@"Private room"]);
        NSString* err = [s[@"lastError"] length] ? [NSString stringWithFormat:@" · %@", s[@"lastError"]] : @"";
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@%@",
            inGame ? [self text:@"statusInGame" fallback:@"In game"] : [self text:@"statusWaiting" fallback:@"In lobby"],
            idx, err];
      }
      return cell;
    }
    if (sec == 1) {
      NSInteger idx = 0;
      if (hosting && !inGame) {
        if (row == idx) {
          cell.textLabel.text = [self text:@"startGame" fallback:@"Start Netplay Game"];
          cell.textLabel.textColor = UIColor.systemGreenColor;
          cell.textLabel.font = [UIFont boldSystemFontOfSize:16];
          cell.imageView.image = [UIImage systemImageNamed:@"play.fill"];
          cell.imageView.tintColor = UIColor.systemGreenColor;
          return cell;
        }
        idx++;
      } else if (inGame) {
        if (row == idx) {
          cell.textLabel.text = [self text:@"stopGame" fallback:@"Stop Netplay Game"];
          cell.textLabel.textColor = UIColor.systemOrangeColor;
          cell.imageView.image = [UIImage systemImageNamed:@"stop.fill"];
          cell.imageView.tintColor = UIColor.systemOrangeColor;
          return cell;
        }
        idx++;
      }
      if (golf && inGame) {
        if (row == idx) {
          cell.textLabel.text = [self text:@"requestGolf" fallback:@"Take Golf Control"];
          cell.detailTextLabel.text = [s[@"golferName"] length] ? s[@"golferName"] : @"";
          cell.imageView.image = [UIImage systemImageNamed:@"flag.fill"];
          cell.imageView.tintColor = UIColor.systemYellowColor;
          return cell;
        }
        idx++;
      }
      cell.textLabel.text = [self text:@"leaveRoom" fallback:@"Leave Netplay Room"];
      cell.textLabel.textColor = UIColor.systemRedColor;
      cell.imageView.image = [UIImage systemImageNamed:@"rectangle.portrait.and.arrow.right"];
      cell.imageView.tintColor = UIColor.systemRedColor;
      return cell;
    }
    if (sec == 2) {
      NSArray* players = [s[@"players"] isKindOfClass:NSArray.class] ? s[@"players"] : @[];
      if (players.count == 0) {
        cell.textLabel.text = [self text:@"noPlayers" fallback:@"Waiting for players…"];
        return cell;
      }
      NSDictionary* p = players[row];
      NSString* role = [p[@"isHost"] boolValue] ? @" ★" : ([p[@"isLocal"] boolValue] ? @" (You)" : @"");
      cell.textLabel.text = [NSString stringWithFormat:@"%ld. %@%@",
          (long)[p[@"pid"] integerValue], p[@"name"] ?: @"Player", role];
      cell.detailTextLabel.text = [NSString stringWithFormat:@"%ld ms · %@ · %@",
          (long)[p[@"ping"] integerValue],
          [p[@"mapping"] length] ? p[@"mapping"] : @"—",
          [self gameStatusLabel:p[@"gameStatus"] ?: @"unknown"]];
      if (hosting && ![p[@"isHost"] boolValue]) cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
      return cell;
    }
    if (sec == 3) {
      if (row == 0) {
        cell.textLabel.text = [self text:@"buffer" fallback:@"Input Buffer"];
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%ld", (long)[s[@"padBuffer"] integerValue]];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
      } else if (row == 1) {
        cell.textLabel.text = [self text:@"padMapping" fallback:@"Assign Controllers (GC / Wii)"];
        cell.detailTextLabel.text = [self text:@"padMappingHint" fallback:@"Assign ports 1–4 to players"];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
      } else if (row == 2) {
        const BOOL hia = [s[@"hostInputAuthority"] boolValue];
        cell.textLabel.text = [self text:@"modeHostAuth" fallback:@"Host Input Authority"];
        cell.detailTextLabel.text = hia ? [self text:@"on" fallback:@"On"] : [self text:@"off" fallback:@"Off"];
        cell.accessoryType = hia ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
      } else {
        cell.textLabel.text = [s[@"digestRunning"] boolValue]
            ? [self text:@"abortMd5" fallback:@"Abort MD5 Check"]
            : [self text:@"verifyMd5" fallback:@"Verify Game MD5"];
        NSDictionary* res = [s[@"digestResults"] isKindOfClass:NSDictionary.class] ? s[@"digestResults"] : @{};
        cell.detailTextLabel.text = res.count > 0
            ? [NSString stringWithFormat:@"%lu / %lu", (unsigned long)res.count, (unsigned long)[s[@"players"] count]]
            : [self text:@"md5Hint" fallback:@"Compare disc checksums to prevent desyncs"];
      }
      return cell;
    }
    if (sec == 4) {
      if (row == 0) {
        cell.textLabel.text = [self text:@"sendChat" fallback:@"Send Chat Message…"];
        cell.textLabel.textColor = UIColor.systemTealColor;
        cell.imageView.image = [UIImage systemImageNamed:@"bubble.left.fill"];
        cell.imageView.tintColor = UIColor.systemTealColor;
        return cell;
      }
      NSArray* chat = [s[@"chat"] isKindOfClass:NSArray.class] ? s[@"chat"] : @[];
      NSInteger idx = (NSInteger)chat.count - row;
      NSDictionary* entry = (idx >= 0 && idx < (NSInteger)chat.count) ? chat[idx] : @{};
      cell.textLabel.text = entry[@"text"] ?: @"";
      cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
      if ([entry[@"kind"] isEqualToString:@"error"]) cell.textLabel.textColor = UIColor.systemRedColor;
      else if ([entry[@"kind"] isEqualToString:@"system"]) cell.textLabel.textColor = [UIColor colorWithWhite:0.7 alpha:1.0];
      return cell;
    }
    return cell;
  }

  // ---- NOT IN ROOM ----
  if (self.selectedTab == 0) {
    if (sec == 0) {
      if (row == 0) {
        cell.textLabel.text = [self text:@"search" fallback:@"Search"];
        cell.detailTextLabel.text = self.filterQuery.length ? self.filterQuery : [self text:@"all" fallback:@"All"];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
      } else if (row == 1) {
        cell.textLabel.text = [self text:@"region" fallback:@"Region"];
        cell.detailTextLabel.text = self.filterRegion.length ? self.filterRegion : [self text:@"allRegions" fallback:@"All regions"];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
      } else if (row == 2) {
        cell.textLabel.text = [self text:@"hideInGame" fallback:@"Hide in-game sessions"];
        cell.accessoryType = self.hideInGame ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
      } else if (row == 3) {
        cell.textLabel.text = [self text:@"hideIncompatible" fallback:@"Compatible version only"];
        cell.detailTextLabel.text = self.localVersion;
        cell.accessoryType = self.hideIncompatible ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
      } else {
        cell.textLabel.text = self.loadingSessions
            ? [self text:@"refreshing" fallback:@"Refreshing…"]
            : [self text:@"refresh" fallback:@"Refresh Public Parties"];
        cell.textLabel.textColor = UIColor.systemTealColor;
        cell.imageView.image = [UIImage systemImageNamed:@"arrow.clockwise"];
        cell.imageView.tintColor = UIColor.systemTealColor;
      }
      return cell;
    }
    NSArray* filtered = self.filteredSessions;
    if (filtered.count == 0) {
      cell.textLabel.text = self.loadingSessions
          ? [self text:@"loadingSessions" fallback:@"Loading public parties…"]
          : (self.browseError.length
             ? [NSString stringWithFormat:@"%@ (%@)", [self text:@"indexFailed" fallback:@"Directory unavailable"], self.browseError]
             : [self text:@"noPublicSessions" fallback:@"No public parties found"]);
      cell.detailTextLabel.text = self.localVersion.length
          ? [NSString stringWithFormat:@"Dolphin %@", self.localVersion] : nil;
      return cell;
    }
    NSDictionary* s = filtered[row];
    const BOOL locked = [s[@"hasPassword"] boolValue];
    const BOOL compat = [s[@"versionCompatible"] boolValue];
    const BOOL inGame = [s[@"inGame"] boolValue];
    cell.textLabel.text = [NSString stringWithFormat:@"%@%@", locked ? @"🔒 " : @"", s[@"name"] ?: @""];
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@ · %ld %@ · %@ · %@",
        s[@"gameId"] ?: @"", s[@"region"] ?: @"",
        (long)[s[@"playerCount"] integerValue], [self text:@"playersShort" fallback:@"pl."],
        inGame ? [self text:@"statusInGame" fallback:@"In game"] : [self text:@"statusWaiting" fallback:@"Waiting"],
        compat ? @"✓" : (s[@"version"] ?: @"")];
    cell.detailTextLabel.textColor = compat ? [UIColor colorWithWhite:0.78 alpha:1.0] : UIColor.systemOrangeColor;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
  }

  if (self.selectedTab == 1) {
    if (sec == 0) {
      if (row == 0) {
        cell.textLabel.text = [self text:@"nickname" fallback:@"Nickname"];
        cell.detailTextLabel.text = self.nickname;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
      } else if (row == 1) {
        cell.textLabel.text = [self text:@"connectionType" fallback:@"Connection Type"];
        cell.detailTextLabel.text = self.joinUseTraversal
            ? [self text:@"traversalRecommended" fallback:@"Traversal Server (Recommended)"]
            : [self text:@"directConnection" fallback:@"Direct Connection (IP)"];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
      } else if (row == 2) {
        cell.textLabel.text = self.joinUseTraversal
            ? [self text:@"hostCode" fallback:@"Host Code"]
            : [self text:@"hostAddress" fallback:@"IP / Hostname"];
        cell.detailTextLabel.text = self.joinAddress.length ? self.joinAddress
            : (self.joinUseTraversal ? @"8 characters" : @"192.168.1.10");
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
      } else {
        cell.textLabel.text = [self text:@"port" fallback:@"Port"];
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%ld", (long)self.joinPort];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
      }
      return cell;
    }
    cell.textLabel.text = self.busy ? [self text:@"connecting" fallback:@"Connecting…"]
                                    : [self text:@"joinButton" fallback:@"Join Room"];
    cell.textLabel.textColor = UIColor.systemTealColor;
    cell.textLabel.font = [UIFont boldSystemFontOfSize:16];
    return cell;
  }

  // Host tab (tab == 2)
  if (sec == 0) {
    if (row == 0) {
      cell.textLabel.text = [self text:@"game" fallback:@"Game"];
      cell.detailTextLabel.text = self.hostGameName.length ? self.hostGameName : [self text:@"selectGame" fallback:@"Select a Wii / GameCube game"];
      cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if (row == 1) {
      cell.textLabel.text = [self text:@"nickname" fallback:@"Nickname"];
      cell.detailTextLabel.text = self.nickname;
      cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if (row == 2) {
      cell.textLabel.text = [self text:@"connectionType" fallback:@"Connection Type"];
      cell.detailTextLabel.text = self.hostUseTraversal
          ? [self text:@"traversalRecommended" fallback:@"Traversal Server (Recommended)"]
          : [self text:@"directConnection" fallback:@"Direct Connection (IP)"];
      cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else {
      cell.textLabel.text = [self text:@"port" fallback:@"Port"];
      cell.detailTextLabel.text = [NSString stringWithFormat:@"%ld", (long)self.hostPort];
      cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    return cell;
  }
  if (sec == 1) {
    if (row == 0) {
      cell.textLabel.text = [self text:@"publishPublic" fallback:@"Show in Public Parties"];
      cell.accessoryType = self.hostUseIndex ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    } else if (row == 1) {
      cell.textLabel.text = [self text:@"roomName" fallback:@"Room Name"];
      cell.detailTextLabel.text = self.hostIndexName.length ? self.hostIndexName : (self.hostGameName.length ? self.hostGameName : @"RewindBox");
      cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if (row == 2) {
      cell.textLabel.text = [self text:@"region" fallback:@"Region"];
      cell.detailTextLabel.text = self.hostIndexRegion;
      cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else {
      cell.textLabel.text = [self text:@"passwordOptional" fallback:@"Password (Optional)"];
      cell.detailTextLabel.text = self.hostIndexPassword.length ? @"••••••••" : [self text:@"none" fallback:@"None"];
      cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    return cell;
  }
  if (sec == 2) {
    if (row == 0) {
      cell.textLabel.text = [self text:@"buffer" fallback:@"Input Buffer"];
      cell.detailTextLabel.text = [NSString stringWithFormat:@"%ld", (long)self.hostBuffer];
      cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if (row == 1) {
      cell.textLabel.text = [self text:@"networkMode" fallback:@"Network Mode"];
      cell.detailTextLabel.text = [self networkModeLabel:self.hostNetworkMode];
      cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if (row == 2) {
      cell.textLabel.text = [self text:@"syncSaves" fallback:@"Sync Saves"];
      cell.accessoryType = self.hostSyncSaves ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    } else if (row == 3) {
      cell.textLabel.text = [self text:@"syncCodes" fallback:@"Sync Cheat Codes"];
      cell.accessoryType = self.hostSyncCodes ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    } else {
      cell.textLabel.text = [self text:@"strictSync" fallback:@"Strict Settings Sync"];
      cell.accessoryType = self.hostStrictSync ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    }
    return cell;
  }
  cell.textLabel.text = self.busy ? [self text:@"creatingRoom" fallback:@"Creating room…"]
                                  : [self text:@"hostButton" fallback:@"Create Netplay Room"];
  cell.textLabel.textColor = UIColor.systemGreenColor;
  cell.textLabel.font = [UIFont boldSystemFontOfSize:16];
  return cell;
}

#pragma mark - Selection Handling

- (void)pickRegionAllowAll:(BOOL)allowAll current:(NSString*)current done:(void (^)(NSString*))done {
  UIAlertController* sheet = [UIAlertController alertControllerWithTitle:[self text:@"region" fallback:@"Region"]
                                                                 message:nil
                                                          preferredStyle:UIAlertControllerStyleActionSheet];
  if (allowAll) {
    [sheet addAction:[UIAlertAction actionWithTitle:[self text:@"allRegions" fallback:@"All regions"]
                                              style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction* a) { done(@""); }]];
  }
  NSArray* regions = [self.versionInfo[@"regions"] isKindOfClass:NSArray.class]
      ? self.versionInfo[@"regions"]
      : @[@{@"code": @"EU", @"name": @"Europe"}, @{@"code": @"NA", @"name": @"North America"},
          @{@"code": @"SA", @"name": @"South America"}, @{@"code": @"EA", @"name": @"East Asia"},
          @{@"code": @"CN", @"name": @"China"}, @{@"code": @"OC", @"name": @"Oceania"}, @{@"code": @"AF", @"name": @"Africa"}];
  for (NSDictionary* r in regions) {
    NSString* code = r[@"code"] ?: @"";
    NSString* title = [NSString stringWithFormat:@"%@ (%@)%@", r[@"name"] ?: code, code, [code isEqualToString:current] ? @" ✓" : @""];
    [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction* a) { done(code); }]];
  }
  [sheet addAction:[UIAlertAction actionWithTitle:[self text:@"cancel" fallback:@"Cancel"] style:UIAlertActionStyleCancel handler:nil]];
  sheet.popoverPresentationController.sourceView = self.view;
  sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
  [self presentViewController:sheet animated:YES completion:nil];
}

- (void)pickGameDone:(void (^)(NSString* path, NSString* name))done {
  if (self.localGames.count == 0) {
    [self showAlert:[self text:@"game" fallback:@"Game"]
            message:[self text:@"noLocalGames" fallback:@"Import a GameCube or Wii game first."]];
    return;
  }
  UIAlertController* sheet = [UIAlertController alertControllerWithTitle:[self text:@"selectGame" fallback:@"Select Game"]
                                                                 message:nil
                                                          preferredStyle:UIAlertControllerStyleActionSheet];
  for (NSDictionary* g in self.localGames) {
    NSString* p = g[@"path"] ?: @"";
    NSString* n = g[@"name"] ?: p.lastPathComponent;
    NSString* label = [NSString stringWithFormat:@"[%@] %@", [g[@"system"] uppercaseString] ?: @"", n];
    [sheet addAction:[UIAlertAction actionWithTitle:label style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction* a) { done(p, n); }]];
  }
  [sheet addAction:[UIAlertAction actionWithTitle:[self text:@"cancel" fallback:@"Cancel"] style:UIAlertActionStyleCancel handler:nil]];
  sheet.popoverPresentationController.sourceView = self.view;
  sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
  [self presentViewController:sheet animated:YES completion:nil];
}

- (void)presentPadMappingPicker {
  NSDictionary* s = self.roomState ?: @{};
  NSArray* players = [s[@"players"] isKindOfClass:NSArray.class] ? s[@"players"] : @[];
  NSArray* gc = [s[@"padMapping"] isKindOfClass:NSArray.class] ? s[@"padMapping"] : @[@0, @0, @0, @0];
  NSArray* wii = [s[@"wiimoteMapping"] isKindOfClass:NSArray.class] ? s[@"wiimoteMapping"] : @[@0, @0, @0, @0];
  const BOOL isWii = [s[@"selectedGameSystem"] isEqualToString:@"wii"] || self.currentWii;
  NSArray* current = isWii ? wii : gc;

  UIAlertController* portSheet = [UIAlertController alertControllerWithTitle:[self text:@"padMapping" fallback:@"Assign Controllers"]
                                                                   message:isWii ? @"Wii Remotes 1–4" : @"GameCube Ports 1–4"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
  for (NSInteger port = 0; port < 4; ++port) {
    NSInteger assignedPid = port < (NSInteger)current.count ? [current[port] integerValue] : 0;
    NSString* owner = [self text:@"none" fallback:@"None"];
    for (NSDictionary* p in players) {
      if ([p[@"pid"] integerValue] == assignedPid) { owner = p[@"name"] ?: owner; break; }
    }
    NSString* title = [NSString stringWithFormat:@"%@ %ld → %@",
        isWii ? @"Wii" : @"GC", (long)(port + 1), owner];
    __weak DolphinNetPlaySheet* weakSelf = self;
    [portSheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault
                                                handler:^(__unused UIAlertAction* a) {
      UIAlertController* playerSheet = [UIAlertController alertControllerWithTitle:title message:nil
                                                                    preferredStyle:UIAlertControllerStyleActionSheet];
      void (^assignPid)(NSInteger) = ^(NSInteger pid) {
        NSMutableArray* next = [current mutableCopy];
        while (next.count < 4) [next addObject:@0];
        next[port] = @(pid);
        if (weakSelf.sendCommand) {
          weakSelf.sendCommand(@{@"kind": @"setPadMapping", isWii ? @"wii" : @"gc": next},
                               ^(__unused BOOL ok, __unused NSString* err) {
            DOLNetPlayOnMain(^{ [weakSelf refreshRoomState]; });
          });
        }
      };
      [playerSheet addAction:[UIAlertAction actionWithTitle:[weakSelf text:@"none" fallback:@"None"]
                                                      style:UIAlertActionStyleDefault
                                                    handler:^(__unused UIAlertAction* x) { assignPid(0); }]];
      for (NSDictionary* p in players) {
        NSInteger pid = [p[@"pid"] integerValue];
        NSString* pname = [NSString stringWithFormat:@"%ld. %@", (long)pid, p[@"name"] ?: @"Player"];
        [playerSheet addAction:[UIAlertAction actionWithTitle:pname style:UIAlertActionStyleDefault
                                                      handler:^(__unused UIAlertAction* x) { assignPid(pid); }]];
      }
      [playerSheet addAction:[UIAlertAction actionWithTitle:[weakSelf text:@"cancel" fallback:@"Cancel"]
                                                      style:UIAlertActionStyleCancel handler:nil]];
      playerSheet.popoverPresentationController.sourceView = weakSelf.view;
      playerSheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(weakSelf.view.bounds), CGRectGetMidY(weakSelf.view.bounds), 1, 1);
      [weakSelf presentViewController:playerSheet animated:YES completion:nil];
    }]];
  }
  [portSheet addAction:[UIAlertAction actionWithTitle:[self text:@"cancel" fallback:@"Cancel"] style:UIAlertActionStyleCancel handler:nil]];
  portSheet.popoverPresentationController.sourceView = self.view;
  portSheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
  [self presentViewController:portSheet animated:YES completion:nil];
}

- (void)performJoinAddress:(NSString*)address port:(NSInteger)port useTraversal:(BOOL)traversal {
  if (self.busy || !self.joinRoom) return;
  NSString* trimmed = [address stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  if (trimmed.length == 0) {
    [self showAlert:[self text:@"tabJoin" fallback:@"Join"]
            message:[self text:@"missingAddress" fallback:@"Enter a host code or IP address."]];
    return;
  }
  self.busy = YES;
  [self persistPrefs];
  [self.tableView reloadData];
  __weak DolphinNetPlaySheet* weakSelf = self;
  self.joinRoom(@{
    @"useTraversal": @(traversal),
    @"address": trimmed,
    @"port": @(port > 0 ? port : 2626),
    @"nickname": self.nickname.length ? self.nickname : @"Player",
  }, ^(BOOL ok, NSString* error) {
    DOLNetPlayOnMain(^{
      DolphinNetPlaySheet* strongSelf = weakSelf;
      if (!strongSelf) return;
      strongSelf.busy = NO;
      if (!ok) {
        [strongSelf showAlert:[strongSelf text:@"joinFailed" fallback:@"Could not join room"]
                      message:error.length ? error : @"Connection failed."];
      }
      [strongSelf refreshRoomState];
    });
  });
}

- (void)performHostRoom {
  if (self.busy || !self.hostRoom) return;
  if (self.hostGamePath.length == 0) {
    [self showAlert:[self text:@"tabHost" fallback:@"Host"]
            message:[self text:@"selectGame" fallback:@"Select a Wii / GameCube game first."]];
    return;
  }
  self.busy = YES;
  [self persistPrefs];
  [self.tableView reloadData];
  NSString* indexName = self.hostIndexName.length ? self.hostIndexName
      : (self.hostGameName.length ? self.hostGameName : @"RewindBox");
  __weak DolphinNetPlaySheet* weakSelf = self;
  self.hostRoom(@{
    @"gamePath": self.hostGamePath,
    @"nickname": self.nickname.length ? self.nickname : @"Player",
    @"useTraversal": @(self.hostUseTraversal),
    @"port": @(self.hostPort),
    @"useIndex": @(self.hostUseIndex),
    @"indexName": indexName,
    @"indexRegion": self.hostIndexRegion.length ? self.hostIndexRegion : @"EU",
    @"indexPassword": self.hostIndexPassword ?: @"",
    @"buffer": @(self.hostBuffer),
    @"networkMode": self.hostNetworkMode ?: @"fixeddelay",
    @"syncSaves": @(self.hostSyncSaves),
    @"writeSaves": @(self.hostWriteSaves),
    @"syncCodes": @(self.hostSyncCodes),
    @"strictSettingsSync": @(self.hostStrictSync),
  }, ^(BOOL ok, NSString* error) {
    DOLNetPlayOnMain(^{
      DolphinNetPlaySheet* strongSelf = weakSelf;
      if (!strongSelf) return;
      strongSelf.busy = NO;
      if (!ok) {
        [strongSelf showAlert:[strongSelf text:@"hostFailed" fallback:@"Could not create room"]
                      message:error.length ? error : @"Host failed."];
      }
      [strongSelf refreshRoomState];
    });
  });
}

- (void)tableView:(UITableView*)tableView didSelectRowAtIndexPath:(NSIndexPath*)indexPath {
  [tableView deselectRowAtIndexPath:indexPath animated:YES];
  const NSInteger sec = indexPath.section;
  const NSInteger row = indexPath.row;

  if ((self.isRoomActive && sec == 5) ||
      (!self.isRoomActive && ((self.selectedTab <= 1 && sec == 2) || (self.selectedTab == 2 && sec == 4)))) {
    [self toggleButtonHidden];
    return;
  }

  __weak DolphinNetPlaySheet* weakSelf = self;

  if (self.isRoomActive) {
    NSDictionary* s = self.roomState ?: @{};
    const BOOL hosting = [s[@"hosting"] boolValue];
    const BOOL inGame = [s[@"inGame"] boolValue];
    const BOOL golf = [s[@"golfMode"] boolValue];
    NSString* hostCode = [s[@"hostCode"] isKindOfClass:NSString.class] ? s[@"hostCode"] : @"";
    if (sec == 0) {
      if (row == 0) {
        if ([s[@"traversalState"] isEqualToString:@"failure"] && self.sendCommand) {
          self.sendCommand(@{@"kind": @"reconnectTraversal"}, ^(__unused BOOL ok, __unused NSString* e) {
            DOLNetPlayOnMain(^{ [weakSelf refreshRoomState]; });
          });
        } else if (hostCode.length > 0) {
          UIPasteboard.generalPasteboard.string = hostCode;
          [self showAlert:[self text:@"copied" fallback:@"Copied"] message:hostCode];
        }
      } else if (row == 1) {
        NSString* shareValue = hostCode.length > 0 ? hostCode
            : [NSString stringWithFormat:@"UDP %ld", (long)[s[@"listenPort"] integerValue]];
        UIPasteboard.generalPasteboard.string = shareValue;
        NSString* invite = [NSString stringWithFormat:@"Dolphin Netplay (%@): %@",
            s[@"selectedGameName"] ?: @"RewindBox", shareValue];
        UIActivityViewController* act = [[UIActivityViewController alloc] initWithActivityItems:@[invite]
                                                                          applicationActivities:nil];
        act.popoverPresentationController.sourceView = self.view;
        act.popoverPresentationController.sourceRect = [tableView rectForRowAtIndexPath:indexPath];
        [self presentViewController:act animated:YES completion:nil];
      } else if (row == 2 && hosting && !inGame) {
        [self pickGameDone:^(NSString* path, __unused NSString* name) {
          if (weakSelf.sendCommand) {
            weakSelf.sendCommand(@{@"kind": @"changeGame", @"gamePath": path}, ^(__unused BOOL ok, __unused NSString* e) {
              DOLNetPlayOnMain(^{ [weakSelf refreshRoomState]; });
            });
          }
        }];
      }
      return;
    }
    if (sec == 1) {
      NSInteger idx = 0;
      if (hosting && !inGame) {
        if (row == idx) {
          if (self.sendCommand) {
            self.sendCommand(@{@"kind": @"startGame"}, ^(BOOL ok, NSString* err) {
              DOLNetPlayOnMain(^{
                if (!ok) [weakSelf showAlert:[weakSelf text:@"startGame" fallback:@"Start"] message:err ?: @"Failed"];
                [weakSelf refreshRoomState];
              });
            });
          }
          return;
        }
        idx++;
      } else if (inGame) {
        if (row == idx) {
          if (self.sendCommand) {
            self.sendCommand(@{@"kind": @"stopGame"}, ^(__unused BOOL ok, __unused NSString* err) {
              DOLNetPlayOnMain(^{ [weakSelf refreshRoomState]; });
            });
          }
          return;
        }
        idx++;
      }
      if (golf && inGame) {
        if (row == idx) {
          if (self.sendCommand) self.sendCommand(@{@"kind": @"requestGolfControl"}, ^(__unused BOOL ok, __unused NSString* err) {});
          return;
        }
        idx++;
      }
      if (self.leaveRoom) {
        self.leaveRoom(^(__unused BOOL ok) {
          DOLNetPlayOnMain(^{ [weakSelf refreshRoomState]; });
        });
      }
      return;
    }
    if (sec == 2 && hosting) {
      NSArray* players = [s[@"players"] isKindOfClass:NSArray.class] ? s[@"players"] : @[];
      if (row < (NSInteger)players.count && ![players[row][@"isHost"] boolValue]) {
        NSDictionary* p = players[row];
        UIAlertController* alert = [UIAlertController alertControllerWithTitle:p[@"name"] ?: @"Player"
                                                                       message:[self text:@"kickConfirm" fallback:@"Kick this player from the room?"]
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:[self text:@"cancel" fallback:@"Cancel"] style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:[self text:@"kick" fallback:@"Kick"] style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction* a) {
          if (weakSelf.sendCommand) {
            weakSelf.sendCommand(@{@"kind": @"kickPlayer", @"pid": p[@"pid"] ?: @0}, ^(__unused BOOL ok, __unused NSString* e) {
              DOLNetPlayOnMain(^{ [weakSelf refreshRoomState]; });
            });
          }
        }]];
        [self presentViewController:alert animated:YES completion:nil];
      }
      return;
    }
    if (sec == 3) {
      if (row == 0) {
        [self promptText:[self text:@"buffer" fallback:@"Input Buffer"]
                 current:[NSString stringWithFormat:@"%ld", (long)[s[@"padBuffer"] integerValue]]
             placeholder:@"5" secure:NO numeric:YES done:^(NSString* val) {
          if (weakSelf.sendCommand) {
            weakSelf.sendCommand(@{@"kind": @"setBuffer", @"buffer": @(val.integerValue)}, ^(__unused BOOL ok, __unused NSString* e) {
              DOLNetPlayOnMain(^{ [weakSelf refreshRoomState]; });
            });
          }
        }];
      } else if (row == 1 && hosting) {
        [self presentPadMappingPicker];
      } else if (row == 2 && hosting && self.sendCommand) {
        self.sendCommand(@{@"kind": @"setHostInputAuthority", @"enabled": @(![s[@"hostInputAuthority"] boolValue])},
                         ^(__unused BOOL ok, __unused NSString* e) {
          DOLNetPlayOnMain(^{ [weakSelf refreshRoomState]; });
        });
      } else if (row == 3 && hosting && self.sendCommand) {
        NSString* cmd = [s[@"digestRunning"] boolValue] ? @"abortDigest" : @"computeDigest";
        self.sendCommand(@{@"kind": cmd}, ^(__unused BOOL ok, __unused NSString* e) {
          DOLNetPlayOnMain(^{ [weakSelf refreshRoomState]; });
        });
      }
      return;
    }
    if (sec == 4 && row == 0) {
      [self promptText:[self text:@"sendChat" fallback:@"Send Chat Message"] current:@"" placeholder:@"Message…"
                secure:NO numeric:NO done:^(NSString* msg) {
        if (msg.length > 0 && weakSelf.sendCommand) {
          weakSelf.sendCommand(@{@"kind": @"chat", @"message": msg}, ^(__unused BOOL ok, __unused NSString* e) {
            DOLNetPlayOnMain(^{ [weakSelf refreshRoomState]; });
          });
        }
      }];
    }
    return;
  }

  // ---- NOT IN ROOM ----
  if (self.selectedTab == 0) {
    if (sec == 0) {
      if (row == 0) {
        [self promptText:[self text:@"search" fallback:@"Search"] current:self.filterQuery placeholder:@""
                  secure:NO numeric:NO done:^(NSString* q) {
          weakSelf.filterQuery = q;
          [weakSelf.tableView reloadData];
        }];
      } else if (row == 1) {
        [self pickRegionAllowAll:YES current:self.filterRegion done:^(NSString* r) {
          weakSelf.filterRegion = r;
          [weakSelf refreshPublicSessions];
        }];
      } else if (row == 2) {
        self.hideInGame = !self.hideInGame;
        [tableView reloadData];
      } else if (row == 3) {
        self.hideIncompatible = !self.hideIncompatible;
        [tableView reloadData];
      } else if (row == 4) {
        [self refreshPublicSessions];
      }
      return;
    }
    NSArray* filtered = self.filteredSessions;
    if (row >= (NSInteger)filtered.count) return;
    NSDictionary* s = filtered[row];
    const BOOL useTraversal = ![s[@"method"] isEqualToString:@"direct"];
    const NSInteger port = [s[@"port"] integerValue] ?: 2626;
    NSString* serverId = s[@"serverId"] ?: @"";
    if ([s[@"hasPassword"] boolValue]) {
      [self promptText:[self text:@"enterPassword" fallback:@"Room Password"] current:@"" placeholder:@""
                secure:YES numeric:NO done:^(NSString* pw) {
        if (!weakSelf.decryptSessionId) return;
        weakSelf.decryptSessionId(serverId, pw, ^(NSString* decrypted) {
          DOLNetPlayOnMain(^{
            if (decrypted.length == 0) {
              [weakSelf showAlert:[weakSelf text:@"wrongPassword" fallback:@"Invalid password"]
                          message:[weakSelf text:@"wrongPasswordHelp" fallback:@"Could not unlock this session."]];
              return;
            }
            [weakSelf performJoinAddress:decrypted port:port useTraversal:useTraversal];
          });
        });
      }];
    } else {
      [self performJoinAddress:serverId port:port useTraversal:useTraversal];
    }
    return;
  }

  if (self.selectedTab == 1) {
    if (sec == 0) {
      if (row == 0) {
        [self promptText:[self text:@"nickname" fallback:@"Nickname"] current:self.nickname placeholder:@"Player"
                  secure:NO numeric:NO done:^(NSString* v) {
          if (v.length) weakSelf.nickname = v;
          [weakSelf persistPrefs];
          [weakSelf.tableView reloadData];
        }];
      } else if (row == 1) {
        self.joinUseTraversal = !self.joinUseTraversal;
        [self persistPrefs];
        [tableView reloadData];
      } else if (row == 2) {
        [self promptText:self.joinUseTraversal ? [self text:@"hostCode" fallback:@"Host Code"] : [self text:@"hostAddress" fallback:@"IP / Hostname"]
                 current:self.joinAddress placeholder:self.joinUseTraversal ? @"a1b2c3d4" : @"192.168.1.10"
                  secure:NO numeric:NO done:^(NSString* v) {
          weakSelf.joinAddress = v;
          [weakSelf persistPrefs];
          [weakSelf.tableView reloadData];
        }];
      } else if (row == 3) {
        [self promptText:[self text:@"port" fallback:@"Port"] current:[NSString stringWithFormat:@"%ld", (long)self.joinPort]
             placeholder:@"2626" secure:NO numeric:YES done:^(NSString* v) {
          if (v.integerValue > 0 && v.integerValue <= 65535) weakSelf.joinPort = v.integerValue;
          [weakSelf persistPrefs];
          [weakSelf.tableView reloadData];
        }];
      }
      return;
    }
    [self performJoinAddress:self.joinAddress port:self.joinPort useTraversal:self.joinUseTraversal];
    return;
  }

  // Host tab (tab == 2)
  if (sec == 0) {
    if (row == 0) {
      [self pickGameDone:^(NSString* p, NSString* n) {
        weakSelf.hostGamePath = p;
        weakSelf.hostGameName = n;
        [weakSelf.tableView reloadData];
      }];
    } else if (row == 1) {
      [self promptText:[self text:@"nickname" fallback:@"Nickname"] current:self.nickname placeholder:@"Player"
                secure:NO numeric:NO done:^(NSString* v) {
        if (v.length) weakSelf.nickname = v;
        [weakSelf persistPrefs];
        [weakSelf.tableView reloadData];
      }];
    } else if (row == 2) {
      self.hostUseTraversal = !self.hostUseTraversal;
      [self persistPrefs];
      [tableView reloadData];
    } else if (row == 3) {
      [self promptText:[self text:@"port" fallback:@"Port"] current:[NSString stringWithFormat:@"%ld", (long)self.hostPort]
           placeholder:@"2626" secure:NO numeric:YES done:^(NSString* v) {
        if (v.integerValue > 0 && v.integerValue <= 65535) weakSelf.hostPort = v.integerValue;
        [weakSelf persistPrefs];
        [weakSelf.tableView reloadData];
      }];
    }
    return;
  }
  if (sec == 1) {
    if (row == 0) {
      self.hostUseIndex = !self.hostUseIndex;
      [self persistPrefs];
      [tableView reloadData];
    } else if (row == 1) {
      [self promptText:[self text:@"roomName" fallback:@"Room Name"] current:self.hostIndexName placeholder:@"RewindBox"
                secure:NO numeric:NO done:^(NSString* v) {
        weakSelf.hostIndexName = v;
        [weakSelf persistPrefs];
        [weakSelf.tableView reloadData];
      }];
    } else if (row == 2) {
      [self pickRegionAllowAll:NO current:self.hostIndexRegion done:^(NSString* r) {
        if (r.length) weakSelf.hostIndexRegion = r;
        [weakSelf persistPrefs];
        [weakSelf.tableView reloadData];
      }];
    } else if (row == 3) {
      [self promptText:[self text:@"passwordOptional" fallback:@"Password (Optional)"] current:self.hostIndexPassword
           placeholder:@"" secure:YES numeric:NO done:^(NSString* v) {
        weakSelf.hostIndexPassword = v;
        [weakSelf.tableView reloadData];
      }];
    }
    return;
  }
  if (sec == 2) {
    if (row == 0) {
      [self promptText:[self text:@"buffer" fallback:@"Input Buffer"]
               current:[NSString stringWithFormat:@"%ld", (long)self.hostBuffer]
           placeholder:@"5" secure:NO numeric:YES done:^(NSString* v) {
        weakSelf.hostBuffer = MAX(0, MIN(100, v.integerValue));
        [weakSelf persistPrefs];
        [weakSelf.tableView reloadData];
      }];
    } else if (row == 1) {
      if ([self.hostNetworkMode isEqualToString:@"fixeddelay"]) self.hostNetworkMode = @"hostinputauthority";
      else if ([self.hostNetworkMode isEqualToString:@"hostinputauthority"]) self.hostNetworkMode = @"golf";
      else self.hostNetworkMode = @"fixeddelay";
      [self persistPrefs];
      [tableView reloadData];
    } else if (row == 2) {
      self.hostSyncSaves = !self.hostSyncSaves;
      [self persistPrefs];
      [tableView reloadData];
    } else if (row == 3) {
      self.hostSyncCodes = !self.hostSyncCodes;
      [self persistPrefs];
      [tableView reloadData];
    } else if (row == 4) {
      self.hostStrictSync = !self.hostStrictSync;
      [self persistPrefs];
      [tableView reloadData];
    }
    return;
  }
  if (sec == 3) [self performHostRoom];
}

@end
