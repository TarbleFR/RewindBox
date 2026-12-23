#import "LibretroNetplayMenu.h"

#import "LibretroNetplayProtocol.h"

static NSString *const kDefaultsNickname = @"libretro.netplayNickname";
static NSString *const kDefaultsPublicRoom = @"libretro.netplayPublicRoom";
static NSString *const kDefaultsUseRelay = @"libretro.netplayUseRelay";
static NSString *const kDefaultsRelayServer = @"libretro.netplayRelayServer";
static NSString *const kDefaultsCustomRelay = @"libretro.netplayCustomRelay";
static NSString *const kDefaultsMaxPlayers = @"libretro.netplayMaxPlayers";
static NSString *const kDefaultsInputLatency = @"libretro.netplayInputLatency";

@implementation LibretroNetplayMenu {
  __weak LibretroNetplayEngine *_engine;
  NSString *_coreId;
  NSString *_coreName;
  NSString *_coreVersion;
  NSString *_gameName;
  uint32_t _contentCRC;
  NSString * (^_text)(NSString *key);
  BOOL (^_buttonHiddenState)(void);
  void (^_setButtonHidden)(BOOL hidden);
  void (^_showStatus)(NSString *message);

  // Draft host configuration (persisted in NSUserDefaults).
  NSString *_nickname;
  BOOL _publicRoom;
  BOOL _useRelay;
  NSString *_relayServer;
  NSString *_customRelayAddress;
  NSString *_password;
  NSInteger _maxPlayers;
  NSInteger _inputLatencyFrames;

  // Room browser snapshot (main thread).
  BOOL _loadingRooms;
  NSArray<LibretroNetplayRoom *> *_publicRooms;
  NSArray<LibretroNetplayRoom *> *_lanRooms;
  NSString *_roomsError;

  __weak LibretroMenuPage *_rootPage;
  __weak LibretroMenuPage *_roomsPage;
  __weak LibretroMenuPage *_chatPage;
}

- (instancetype)initWithEngine:(LibretroNetplayEngine *)engine
                        coreId:(NSString *)coreId
                      coreName:(NSString *)coreName
                   coreVersion:(NSString *)coreVersion
                      gameName:(NSString *)gameName
                    contentCRC:(uint32_t)contentCRC
                          text:(NSString * (^)(NSString *key))text
             buttonHiddenState:(BOOL (^)(void))buttonHiddenState
               setButtonHidden:(void (^)(BOOL hidden))setButtonHidden
                    showStatus:(void (^)(NSString *message))showStatus {
  self = [super init];
  if (self != nil) {
    _engine = engine;
    _coreId = [coreId copy] ?: @"";
    _coreName = [coreName copy] ?: @"";
    _coreVersion = [coreVersion copy] ?: @"";
    _gameName = [gameName copy] ?: @"";
    _contentCRC = contentCRC;
    _text = [text copy];
    _buttonHiddenState = [buttonHiddenState copy];
    _setButtonHidden = [setButtonHidden copy];
    _showStatus = [showStatus copy];

    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *savedNick = [defaults stringForKey:kDefaultsNickname];
    _nickname = savedNick.length > 0 ? savedNick : @"RewindBox";
    _publicRoom = [defaults objectForKey:kDefaultsPublicRoom] != nil ? [defaults boolForKey:kDefaultsPublicRoom] : YES;
    _useRelay = [defaults objectForKey:kDefaultsUseRelay] != nil ? [defaults boolForKey:kDefaultsUseRelay] : YES;
    NSString *savedRelay = [defaults stringForKey:kDefaultsRelayServer];
    _relayServer = savedRelay.length > 0 ? savedRelay : @"madrid";
    _customRelayAddress = [defaults stringForKey:kDefaultsCustomRelay] ?: @"";
    _password = @"";
    NSInteger savedPlayers = [defaults integerForKey:kDefaultsMaxPlayers];
    _maxPlayers = (savedPlayers >= 2 && savedPlayers <= 4) ? savedPlayers : 2;
    _inputLatencyFrames = [defaults objectForKey:kDefaultsInputLatency] != nil
                              ? MAX(0, MIN(6, [defaults integerForKey:kDefaultsInputLatency]))
                              : 1;

    _publicRooms = @[];
    _lanRooms = @[];
  }
  return self;
}

- (NSString *)t:(NSString *)key {
  if (_text != nil) {
    NSString *value = _text(key);
    if (value.length > 0) return value;
  }
  return key;
}

- (NSString *)t:(NSString *)key replacing:(NSString *)token with:(NSString *)value {
  return [[self t:key] stringByReplacingOccurrencesOfString:token withString:value ?: @""];
}

- (NSString *)formatEngineNotice:(NSString *)rawNotice {
  if (rawNotice.length == 0) return @"";
  if ([rawNotice hasPrefix:@"joined:"]) {
    return [self t:@"netplayJoinedNotice" replacing:@"{player}" with:[rawNotice substringFromIndex:7]];
  }
  if ([rawNotice hasPrefix:@"left:"]) {
    return [self t:@"netplayLeftNotice" replacing:@"{player}" with:[rawNotice substringFromIndex:5]];
  }
  if ([rawNotice hasPrefix:@"connected:"]) {
    return [self t:@"netplayConnectedNotice" replacing:@"{player}" with:[rawNotice substringFromIndex:10]];
  }
  if ([rawNotice isEqualToString:@"disconnected"]) {
    return [self t:@"netplayDisconnectedNotice"];
  }
  if ([rawNotice isEqualToString:@"spectator_only"]) {
    return [self t:@"netplaySpectatorOnlyNotice"];
  }
  if ([rawNotice hasPrefix:@"relay_fallback:"]) {
    return [self t:@"netplayRelayFallbackNotice" replacing:@"{port}" with:[rawNotice substringFromIndex:15]];
  }
  return rawNotice;
}

- (NSString *)relayLabelForKey:(NSString *)key {
  if ([key isEqualToString:@"nyc"]) return [self t:@"netplayRelayNyc"];
  if ([key isEqualToString:@"saopaulo"]) return [self t:@"netplayRelaySaoPaulo"];
  if ([key isEqualToString:@"singapore"]) return [self t:@"netplayRelaySingapore"];
  if ([key isEqualToString:@"custom"]) return [self t:@"netplayRelayCustom"];
  return [self t:@"netplayRelayMadrid"];
}

- (void)refreshVisiblePage {
  [_rootPage rebuild];
  [_chatPage rebuild];
}

#pragma mark - Root Page

- (LibretroMenuPage *)rootPage {
  __weak LibretroNetplayMenu *weakSelf = self;
  LibretroMenuPage *page = [[LibretroMenuPage alloc]
      initWithTitle:[self t:@"netplay"]
            builder:^NSArray<LibretroMenuSection *> * {
              return [weakSelf rootSections];
            }];
  _rootPage = page;
  return page;
}

- (NSArray<LibretroMenuSection *> *)rootSections {
  LibretroNetplayEngine *engine = _engine;
  LibretroNetplayStatus *status = engine != nil ? [engine statusSnapshot] : nil;
  BOOL active = (status != nil && (status.state == LibretroNetplayStateConnecting ||
                                   status.state == LibretroNetplayStateHosting ||
                                   status.state == LibretroNetplayStateConnected));
  if (active) {
    return [self activeRoomSectionsForStatus:status];
  }
  return [self idleSectionsForStatus:status];
}

- (LibretroMenuSection *)hudButtonToggleSection {
  __weak LibretroNetplayMenu *weakSelf = self;
  BOOL visible = _buttonHiddenState != nil ? !_buttonHiddenState() : YES;
  LibretroMenuRow *toggle = [LibretroMenuRow
      toggleWithTitle:[self t:@"netplayButton"]
                   on:visible
               toggle:^(__unused LibretroMenuPage *page, BOOL on) {
                 LibretroNetplayMenu *menu = weakSelf;
                 if (menu != nil && menu->_setButtonHidden != nil) {
                   menu->_setButtonHidden(!on);
                 }
               }];
  toggle.identifier = @"libretro-netplay-hud-toggle";
  LibretroMenuSection *section = [LibretroMenuSection sectionWithTitle:nil rows:@[ toggle ]];
  section.footer = [self t:@"netplayButtonFooter"];
  return section;
}

- (NSArray<LibretroMenuSection *> *)idleSectionsForStatus:(nullable LibretroNetplayStatus *)status {
  __weak LibretroNetplayMenu *weakSelf = self;
  NSMutableArray<LibretroMenuSection *> *sections = [NSMutableArray array];

  if (status.state == LibretroNetplayStateError && status.errorMessage.length > 0) {
    LibretroMenuRow *errRow = [LibretroMenuRow rowWithTitle:[self t:@"netplayStatusDisconnected"] action:nil];
    errRow.detail = status.errorMessage;
    errRow.enabled = NO;
    errRow.stackedText = YES;
    [sections addObject:[LibretroMenuSection sectionWithTitle:nil rows:@[ errRow ]]];
  }

  LibretroMenuRow *hostRow = [LibretroMenuRow rowWithTitle:[self t:@"netplayHostRoom"]
                                                    action:^(LibretroMenuPage *page) {
                                                      LibretroNetplayMenu *menu = weakSelf;
                                                      if (menu != nil) [page push:[menu hostSetupPage]];
                                                    }];
  hostRow.disclosure = YES;
  hostRow.identifier = @"libretro-netplay-host";

  LibretroMenuRow *roomsRow = [LibretroMenuRow rowWithTitle:[self t:@"netplayActiveRooms"]
                                                     action:^(LibretroMenuPage *page) {
                                                       LibretroNetplayMenu *menu = weakSelf;
                                                       if (menu != nil) [page push:[menu roomsBrowserPage]];
                                                     }];
  roomsRow.disclosure = YES;
  roomsRow.identifier = @"libretro-netplay-rooms";

  LibretroMenuRow *joinRow = [LibretroMenuRow rowWithTitle:[self t:@"netplayJoinCodeOrIp"]
                                                    action:^(LibretroMenuPage *page) {
                                                      [weakSelf promptJoinByCodeOrIPFromPage:page];
                                                    }];
  joinRow.identifier = @"libretro-netplay-join-code";

  [sections addObject:[LibretroMenuSection sectionWithTitle:nil rows:@[ hostRow, roomsRow, joinRow ]]];
  [sections addObject:[self hudButtonToggleSection]];
  return sections;
}

#pragma mark - Active Room Management

- (NSArray<LibretroMenuSection *> *)activeRoomSectionsForStatus:(LibretroNetplayStatus *)status {
  __weak LibretroNetplayMenu *weakSelf = self;
  NSMutableArray<LibretroMenuSection *> *sections = [NSMutableArray array];

  NSString *stateTitle = [self t:@"netplayStatusConnecting"];
  if (status.state == LibretroNetplayStateHosting) {
    stateTitle = [self t:@"netplayStatusHosting"];
  } else if (status.state == LibretroNetplayStateConnected) {
    stateTitle = [self t:@"netplayStatusConnected"];
  }

  NSMutableArray<NSString *> *parts = [NSMutableArray array];
  [parts addObject:status.relayActive ? @"MITM" : @"Direct/LAN"];
  [parts addObject:status.rollbackActive ? @"Rollback" : @"Lockstep"];
  if (status.pingMs >= 0) [parts addObject:[NSString stringWithFormat:@"%ld ms", (long)status.pingMs]];

  LibretroMenuRow *stateRow = [LibretroMenuRow rowWithTitle:stateTitle action:nil];
  stateRow.detail = [parts componentsJoinedByString:@" · "];
  stateRow.enabled = NO;
  stateRow.identifier = @"libretro-netplay-active-status";
  NSMutableArray<LibretroMenuRow *> *statusRows = [NSMutableArray arrayWithObject:stateRow];

  if (status.inviteCode.length > 0) {
    NSString *inviteCode = [status.inviteCode copy];
    LibretroMenuRow *copyRow = [LibretroMenuRow rowWithTitle:[self t:@"netplayCopyInvite"]
                                                      action:^(__unused LibretroMenuPage *page) {
                                                        UIPasteboard.generalPasteboard.string = inviteCode;
                                                        LibretroNetplayMenu *menu = weakSelf;
                                                        if (menu != nil && menu->_showStatus != nil) {
                                                          menu->_showStatus([menu t:@"netplayInviteCopied"]);
                                                        }
                                                      }];
    copyRow.identifier = @"libretro-netplay-copy-invite";
    [statusRows addObject:copyRow];

    LibretroMenuRow *shareRow = [LibretroMenuRow rowWithTitle:[self t:@"netplayShareInvite"]
                                                       action:^(LibretroMenuPage *page) {
                                                         LibretroNetplayMenu *menu = weakSelf;
                                                         if (menu == nil) return;
                                                         NSString *shareText = [NSString
                                                             stringWithFormat:@"RewindBox Netplay — %@\n%@",
                                                                              menu->_gameName.length > 0
                                                                                  ? menu->_gameName
                                                                                  : menu->_coreName,
                                                                              inviteCode];
                                                         UIActivityViewController *sheet = [[UIActivityViewController alloc]
                                                             initWithActivityItems:@[ shareText ]
                                                             applicationActivities:nil];
                                                         sheet.popoverPresentationController.sourceView = page.view;
                                                         sheet.popoverPresentationController.sourceRect =
                                                             CGRectMake(CGRectGetMidX(page.view.bounds),
                                                                        CGRectGetMidY(page.view.bounds), 1, 1);
                                                         [page presentViewController:sheet animated:YES completion:nil];
                                                       }];
    shareRow.identifier = @"libretro-netplay-share-invite";
    [statusRows addObject:shareRow];
  }
  [sections addObject:[LibretroMenuSection sectionWithTitle:nil rows:statusRows]];

  // Connected peers list.
  NSMutableArray<LibretroMenuRow *> *peerRows = [NSMutableArray array];
  BOOL isHost = (status.role == LibretroNetplayRoleHost);
  for (LibretroNetplayPeerInfo *peer in status.peers) {
    NSString *roleLabel = peer.playing ? [self t:@"netplayPlayerRole"] : [self t:@"netplaySpectatorRole"];
    NSString *detail =
        (!peer.isSelf && peer.pingMs >= 0)
            ? [NSString stringWithFormat:@"%@ · %ld ms", roleLabel, (long)peer.pingMs]
            : roleLabel;
    uint32_t targetId = peer.clientId;
    NSString *targetNick = [peer.nickname copy] ?: @"";
    BOOL canKick = (isHost && !peer.isSelf && targetId > 0u);
    LibretroMenuRow *row = [LibretroMenuRow
        rowWithTitle:targetNick
              action:canKick
                         ? ^(LibretroMenuPage *page) {
                             LibretroNetplayMenu *menu = weakSelf;
                             if (menu == nil) return;
                             [page confirmWithTitle:[menu t:@"netplayKickPlayer"]
                                            message:targetNick
                                             action:[menu t:@"netplayKickPlayer"]
                                        cancelTitle:[menu t:@"cancel"]
                                        destructive:YES
                                            handler:^{
                                              [menu->_engine kickClient:targetId];
                                            }];
                           }
                         : nil];
    row.detail = detail;
    row.enabled = canKick;
    [peerRows addObject:row];
  }
  if (peerRows.count > 0) {
    [sections addObject:[LibretroMenuSection sectionWithTitle:[self t:@"netplayPlayers"] rows:peerRows]];
  }

  // Controls: toggle play/spectate, chat, disconnect.
  NSMutableArray<LibretroMenuRow *> *actionRows = [NSMutableArray array];
  BOOL currentlySpectating = status.spectating;
  LibretroMenuRow *modeRow =
      [LibretroMenuRow rowWithTitle:[self t:currentlySpectating ? @"netplaySwitchToPlay" : @"netplaySwitchToSpectate"]
                             action:^(__unused LibretroMenuPage *page) {
                               LibretroNetplayMenu *menu = weakSelf;
                               if (menu != nil) [menu->_engine requestSpectate:!currentlySpectating];
                             }];
  modeRow.identifier = @"libretro-netplay-toggle-spectate";
  [actionRows addObject:modeRow];

  LibretroMenuRow *chatRow = [LibretroMenuRow rowWithTitle:[self t:@"netplayChat"]
                                                    action:^(LibretroMenuPage *page) {
                                                      LibretroNetplayMenu *menu = weakSelf;
                                                      if (menu != nil) [page push:[menu chatPage]];
                                                    }];
  chatRow.disclosure = YES;
  if (status.chat.count > 0) chatRow.detail = @(status.chat.count).stringValue;
  chatRow.identifier = @"libretro-netplay-chat";
  [actionRows addObject:chatRow];

  [sections addObject:[LibretroMenuSection sectionWithTitle:nil rows:actionRows]];
  [sections addObject:[self hudButtonToggleSection]];

  NSString *leaveTitle = [self t:isHost ? @"netplayCloseRoom" : @"netplayLeaveRoom"];
  LibretroMenuRow *leaveRow = [LibretroMenuRow rowWithTitle:leaveTitle
                                                     action:^(LibretroMenuPage *page) {
                                                       LibretroNetplayMenu *menu = weakSelf;
                                                       if (menu == nil) return;
                                                       [page confirmWithTitle:leaveTitle
                                                                      message:nil
                                                                       action:leaveTitle
                                                                  cancelTitle:[menu t:@"cancel"]
                                                                  destructive:YES
                                                                      handler:^{
                                                                        [menu->_engine stop];
                                                                      }];
                                                     }];
  leaveRow.destructive = YES;
  leaveRow.identifier = @"libretro-netplay-leave";
  [sections addObject:[LibretroMenuSection sectionWithTitle:nil rows:@[ leaveRow ]]];

  return sections;
}

#pragma mark - Host Setup Page

- (LibretroMenuPage *)hostSetupPage {
  __weak LibretroNetplayMenu *weakSelf = self;
  return [[LibretroMenuPage alloc]
      initWithTitle:[self t:@"netplayHostRoom"]
            builder:^NSArray<LibretroMenuSection *> * {
              LibretroNetplayMenu *menu = weakSelf;
              if (menu == nil) return @[];
              NSMutableArray<LibretroMenuSection *> *sections = [NSMutableArray array];

              LibretroMenuRow *nickRow = [LibretroMenuRow
                  rowWithTitle:[menu t:@"netplayNickname"]
                        action:^(LibretroMenuPage *page) {
                          [page askWithTitle:[menu t:@"netplayNickname"]
                                      fields:@[ menu->_nickname ?: @"RewindBox" ]
                                      secure:@[ @NO ]
                                      action:[menu t:@"add"]
                                 cancelTitle:[menu t:@"cancel"]
                                     handler:^(NSArray<NSString *> *values) {
                                       NSString *v = [values.firstObject
                                           stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
                                       if (v.length > 0) {
                                         menu->_nickname = v;
                                         [NSUserDefaults.standardUserDefaults setObject:v forKey:kDefaultsNickname];
                                         [page rebuild];
                                       }
                                     }];
                        }];
              nickRow.detail = menu->_nickname;

              LibretroMenuRow *publicRow = [LibretroMenuRow
                  toggleWithTitle:[menu t:@"netplayPublicRoom"]
                               on:menu->_publicRoom
                           toggle:^(__unused LibretroMenuPage *page, BOOL on) {
                             menu->_publicRoom = on;
                             [NSUserDefaults.standardUserDefaults setBool:on forKey:kDefaultsPublicRoom];
                           }];

              LibretroMenuRow *relayRow = [LibretroMenuRow
                  toggleWithTitle:[menu t:@"netplayUseRelay"]
                               on:menu->_useRelay
                           toggle:^(LibretroMenuPage *page, BOOL on) {
                             menu->_useRelay = on;
                             [NSUserDefaults.standardUserDefaults setBool:on forKey:kDefaultsUseRelay];
                             [page rebuild];
                           }];

              NSMutableArray<LibretroMenuRow *> *configRows =
                  [NSMutableArray arrayWithObjects:nickRow, publicRow, relayRow, nil];

              if (menu->_useRelay) {
                LibretroMenuRow *regionRow = [LibretroMenuRow
                    rowWithTitle:[menu t:@"netplayRelayRegion"]
                          action:^(LibretroMenuPage *page) {
                            [page push:[menu relayRegionPickerPage]];
                          }];
                regionRow.detail = [menu relayLabelForKey:menu->_relayServer];
                regionRow.disclosure = YES;
                [configRows addObject:regionRow];
              }

              LibretroMenuRow *passRow = [LibretroMenuRow
                  rowWithTitle:[menu t:@"netplayPassword"]
                        action:^(LibretroMenuPage *page) {
                          [page askWithTitle:[menu t:@"netplayPassword"]
                                      fields:@[ [menu t:@"netplayPassword"] ]
                                      secure:@[ @YES ]
                                      action:[menu t:@"add"]
                                 cancelTitle:[menu t:@"cancel"]
                                     handler:^(NSArray<NSString *> *values) {
                                       menu->_password = values.firstObject ?: @"";
                                       [page rebuild];
                                     }];
                        }];
              passRow.detail = menu->_password.length > 0 ? @"••••" : @"—";
              [configRows addObject:passRow];

              LibretroMenuRow *playersRow = [LibretroMenuRow
                  rowWithTitle:[menu t:@"netplayMaxPlayers"]
                        action:^(LibretroMenuPage *page) {
                          [page push:[menu numberPickerWithTitle:[menu t:@"netplayMaxPlayers"]
                                                          values:@[ @2, @3, @4 ]
                                                         current:menu->_maxPlayers
                                                          select:^(NSInteger chosen) {
                                                            menu->_maxPlayers = chosen;
                                                            [NSUserDefaults.standardUserDefaults
                                                                setInteger:chosen
                                                                    forKey:kDefaultsMaxPlayers];
                                                          }]];
                        }];
              playersRow.detail = @(menu->_maxPlayers).stringValue;
              playersRow.disclosure = YES;
              [configRows addObject:playersRow];

              LibretroMenuRow *latRow = [LibretroMenuRow
                  rowWithTitle:[menu t:@"netplayInputLatency"]
                        action:^(LibretroMenuPage *page) {
                          [page push:[menu numberPickerWithTitle:[menu t:@"netplayInputLatency"]
                                                          values:@[ @0, @1, @2, @3, @4 ]
                                                         current:menu->_inputLatencyFrames
                                                          select:^(NSInteger chosen) {
                                                            menu->_inputLatencyFrames = chosen;
                                                            [NSUserDefaults.standardUserDefaults
                                                                setInteger:chosen
                                                                    forKey:kDefaultsInputLatency];
                                                          }]];
                        }];
              latRow.detail = @(menu->_inputLatencyFrames).stringValue;
              latRow.disclosure = YES;
              [configRows addObject:latRow];

              [sections addObject:[LibretroMenuSection sectionWithTitle:nil rows:configRows]];

              LibretroMenuRow *startRow = [LibretroMenuRow
                  rowWithTitle:[menu t:@"netplayStartRoom"]
                        action:^(LibretroMenuPage *page) {
                          [menu startHosting];
                          [page.navigationController popViewControllerAnimated:YES];
                        }];
              startRow.identifier = @"libretro-netplay-start-host";
              [sections addObject:[LibretroMenuSection sectionWithTitle:nil rows:@[ startRow ]]];
              return sections;
            }];
}

- (LibretroMenuPage *)relayRegionPickerPage {
  __weak LibretroNetplayMenu *weakSelf = self;
  NSArray<NSString *> *keys = @[ @"madrid", @"nyc", @"saopaulo", @"singapore", @"custom" ];
  return [[LibretroMenuPage alloc]
      initWithTitle:[self t:@"netplayRelayRegion"]
            builder:^NSArray<LibretroMenuSection *> * {
              LibretroNetplayMenu *menu = weakSelf;
              if (menu == nil) return @[];
              NSMutableArray<LibretroMenuRow *> *rows = [NSMutableArray array];
              for (NSString *key in keys) {
                LibretroMenuRow *row = [LibretroMenuRow
                    rowWithTitle:[menu relayLabelForKey:key]
                          action:^(LibretroMenuPage *page) {
                            if ([key isEqualToString:@"custom"]) {
                              [page askWithTitle:[menu t:@"netplayRelayCustom"]
                                          fields:@[ menu->_customRelayAddress.length > 0 ? menu->_customRelayAddress
                                                                                         : @"host:55435" ]
                                          secure:@[ @NO ]
                                          action:[menu t:@"add"]
                                     cancelTitle:[menu t:@"cancel"]
                                         handler:^(NSArray<NSString *> *values) {
                                           NSString *addr = [values.firstObject
                                               stringByTrimmingCharactersInSet:
                                                   NSCharacterSet.whitespaceAndNewlineCharacterSet];
                                           if (addr.length > 0) {
                                             menu->_relayServer = @"custom";
                                             menu->_customRelayAddress = addr;
                                             [NSUserDefaults.standardUserDefaults setObject:@"custom"
                                                                                     forKey:kDefaultsRelayServer];
                                             [NSUserDefaults.standardUserDefaults setObject:addr
                                                                                     forKey:kDefaultsCustomRelay];
                                             [page.navigationController popViewControllerAnimated:YES];
                                           }
                                         }];
                              return;
                            }
                            menu->_relayServer = key;
                            [NSUserDefaults.standardUserDefaults setObject:key forKey:kDefaultsRelayServer];
                            [page.navigationController popViewControllerAnimated:YES];
                          }];
                row.checked = [menu->_relayServer isEqualToString:key];
                if ([key isEqualToString:@"custom"] && menu->_customRelayAddress.length > 0) {
                  row.detail = menu->_customRelayAddress;
                }
                [rows addObject:row];
              }
              return @[ [LibretroMenuSection sectionWithTitle:nil rows:rows] ];
            }];
}

- (LibretroMenuPage *)numberPickerWithTitle:(NSString *)title
                                     values:(NSArray<NSNumber *> *)values
                                    current:(NSInteger)current
                                     select:(void (^)(NSInteger chosen))select {
  return [[LibretroMenuPage alloc]
      initWithTitle:title
            builder:^NSArray<LibretroMenuSection *> * {
              NSMutableArray<LibretroMenuRow *> *rows = [NSMutableArray array];
              for (NSNumber *num in values) {
                NSInteger v = num.integerValue;
                LibretroMenuRow *row = [LibretroMenuRow rowWithTitle:num.stringValue
                                                              action:^(LibretroMenuPage *page) {
                                                                select(v);
                                                                [page.navigationController popViewControllerAnimated:YES];
                                                              }];
                row.checked = (v == current);
                [rows addObject:row];
              }
              return @[ [LibretroMenuSection sectionWithTitle:nil rows:rows] ];
            }];
}

- (void)startHosting {
  LibretroNetplayConfig *cfg = [LibretroNetplayConfig new];
  cfg.role = LibretroNetplayRoleHost;
  cfg.nickname = _nickname.length > 0 ? _nickname : @"RewindBox";
  cfg.port = LIBRETRO_NETPLAY_DEFAULT_PORT;
  cfg.useRelay = _useRelay;
  cfg.relayServer = _relayServer.length > 0 ? _relayServer : @"madrid";
  cfg.customRelayAddress = _customRelayAddress ?: @"";
  cfg.password = _password ?: @"";
  cfg.publicRoom = _publicRoom;
  cfg.allowSpectators = YES;
  cfg.allowPausing = YES;
  cfg.maxPlayers = _maxPlayers;
  cfg.inputLatencyFrames = _inputLatencyFrames;
  cfg.coreId = _coreId;
  cfg.coreName = _coreName;
  cfg.coreVersion = _coreVersion;
  cfg.gameName = _gameName;
  cfg.contentCRC = _contentCRC;
  [_engine startWithConfig:cfg];
}

#pragma mark - Room Browser (Lobby + LAN)

- (LibretroMenuPage *)roomsBrowserPage {
  __weak LibretroNetplayMenu *weakSelf = self;
  LibretroMenuPage *page = [[LibretroMenuPage alloc]
      initWithTitle:[self t:@"netplayActiveRooms"]
            builder:^NSArray<LibretroMenuSection *> * {
              return [weakSelf roomsBrowserSections];
            }];
  _roomsPage = page;
  [self fetchRooms];
  return page;
}

- (void)fetchRooms {
  if (_loadingRooms) return;
  _loadingRooms = YES;
  _roomsError = nil;
  [_roomsPage rebuild];

  __weak LibretroNetplayMenu *weakSelf = self;
  dispatch_group_t group = dispatch_group_create();
  __block NSArray<LibretroNetplayRoom *> *fetchedPublic = @[];
  __block NSArray<LibretroNetplayRoom *> *fetchedLan = @[];
  __block NSString *fetchErr = nil;

  dispatch_group_enter(group);
  [LibretroNetplayEngine fetchPublicRoomsFromBaseURL:nil
                                          completion:^(NSArray<LibretroNetplayRoom *> *rooms, NSError *error) {
                                            fetchedPublic = rooms ?: @[];
                                            if (error != nil) fetchErr = error.localizedDescription;
                                            dispatch_group_leave(group);
                                          }];

  dispatch_group_enter(group);
  [LibretroNetplayEngine discoverLanRoomsWithTimeout:0.9
                                          completion:^(NSArray<LibretroNetplayRoom *> *rooms) {
                                            fetchedLan = rooms ?: @[];
                                            dispatch_group_leave(group);
                                          }];

  dispatch_group_notify(group, dispatch_get_main_queue(), ^{
    LibretroNetplayMenu *menu = weakSelf;
    if (menu == nil) return;
    menu->_loadingRooms = NO;
    menu->_publicRooms = fetchedPublic;
    menu->_lanRooms = fetchedLan;
    menu->_roomsError = fetchErr;
    [menu->_roomsPage rebuild];
  });
}

- (BOOL)roomMatchesCurrentGame:(LibretroNetplayRoom *)room {
  if (_contentCRC != 0u && room.gameCRC.length > 0) {
    NSString *myHex = [NSString stringWithFormat:@"%08X", _contentCRC];
    if ([room.gameCRC caseInsensitiveCompare:myHex] == NSOrderedSame) return YES;
  }
  if (_coreName.length > 0 && room.coreName.length > 0 &&
      [room.coreName caseInsensitiveCompare:_coreName] == NSOrderedSame) {
    return YES;
  }
  return NO;
}

- (LibretroMenuRow *)rowForRoom:(LibretroNetplayRoom *)room {
  __weak LibretroNetplayMenu *weakSelf = self;
  NSString *title = room.gameName.length > 0 ? room.gameName : room.coreName;
  NSMutableArray<NSString *> *meta = [NSMutableArray array];
  if (room.username.length > 0) [meta addObject:room.username];
  if (room.coreName.length > 0) [meta addObject:room.coreName];
  if (room.mitmSession.length > 0) [meta addObject:@"MITM"];
  else if (room.isLan) [meta addObject:@"LAN"];
  if (room.hasPassword) [meta addObject:@"🔒"];

  LibretroMenuRow *row = [LibretroMenuRow rowWithTitle:title
                                                action:^(LibretroMenuPage *page) {
                                                  [weakSelf confirmJoinRoom:room fromPage:page];
                                                }];
  row.detail = [meta componentsJoinedByString:@" · "];
  row.stackedText = YES;
  return row;
}

- (NSArray<LibretroMenuSection *> *)roomsBrowserSections {
  __weak LibretroNetplayMenu *weakSelf = self;
  NSMutableArray<LibretroMenuSection *> *sections = [NSMutableArray array];

  LibretroMenuRow *refresh = [LibretroMenuRow rowWithTitle:[self t:@"netplayRefresh"]
                                                    action:^(__unused LibretroMenuPage *page) {
                                                      [weakSelf fetchRooms];
                                                    }];
  refresh.enabled = !_loadingRooms;
  if (_loadingRooms) refresh.detail = @"…";
  [sections addObject:[LibretroMenuSection sectionWithTitle:nil rows:@[ refresh ]]];

  if (_lanRooms.count > 0) {
    NSMutableArray<LibretroMenuRow *> *rows = [NSMutableArray array];
    for (LibretroNetplayRoom *r in _lanRooms) [rows addObject:[self rowForRoom:r]];
    [sections addObject:[LibretroMenuSection sectionWithTitle:[self t:@"netplayLanRooms"] rows:rows]];
  }

  NSMutableArray<LibretroMenuRow *> *compatible = [NSMutableArray array];
  NSMutableArray<LibretroMenuRow *> *others = [NSMutableArray array];
  for (LibretroNetplayRoom *r in _publicRooms) {
    if ([self roomMatchesCurrentGame:r]) {
      [compatible addObject:[self rowForRoom:r]];
    } else if (others.count < 40) {
      [others addObject:[self rowForRoom:r]];
    }
  }
  if (compatible.count > 0) {
    [sections addObject:[LibretroMenuSection sectionWithTitle:[self t:@"netplayCompatibleRooms"] rows:compatible]];
  }
  if (others.count > 0) {
    [sections addObject:[LibretroMenuSection sectionWithTitle:[self t:@"netplayOtherRooms"] rows:others]];
  }

  if (_lanRooms.count == 0 && _publicRooms.count == 0 && !_loadingRooms) {
    LibretroMenuRow *empty = [LibretroMenuRow rowWithTitle:[self t:@"netplayNoRooms"] action:nil];
    empty.detail = _roomsError;
    empty.enabled = NO;
    empty.stackedText = YES;
    [sections addObject:[LibretroMenuSection sectionWithTitle:nil rows:@[ empty ]]];
  }
  return sections;
}

- (void)confirmJoinRoom:(LibretroNetplayRoom *)room fromPage:(LibretroMenuPage *)page {
  __weak LibretroNetplayMenu *weakSelf = self;
  UIAlertController *sheet = [UIAlertController alertControllerWithTitle:room.gameName.length > 0 ? room.gameName : room.coreName
                                                                 message:room.username
                                                          preferredStyle:UIAlertControllerStyleActionSheet];
  [sheet addAction:[UIAlertAction actionWithTitle:[self t:@"netplayJoinAsPlayer"]
                                            style:UIAlertActionStyleDefault
                                          handler:^(__unused UIAlertAction *action) {
                                            [weakSelf joinRoom:room spectate:NO fromPage:page];
                                          }]];
  [sheet addAction:[UIAlertAction actionWithTitle:[self t:@"netplayJoinAsSpectator"]
                                            style:UIAlertActionStyleDefault
                                          handler:^(__unused UIAlertAction *action) {
                                            [weakSelf joinRoom:room spectate:YES fromPage:page];
                                          }]];
  [sheet addAction:[UIAlertAction actionWithTitle:[self t:@"cancel"] style:UIAlertActionStyleCancel handler:nil]];
  sheet.popoverPresentationController.sourceView = page.view;
  sheet.popoverPresentationController.sourceRect =
      CGRectMake(CGRectGetMidX(page.view.bounds), CGRectGetMidY(page.view.bounds), 1, 1);
  [page presentViewController:sheet animated:YES completion:nil];
}

- (void)joinRoom:(LibretroNetplayRoom *)room spectate:(BOOL)spectate fromPage:(LibretroMenuPage *)page {
  BOOL needsPass = spectate ? room.hasSpectatePassword : room.hasPassword;
  if (needsPass) {
    __weak LibretroNetplayMenu *weakSelf = self;
    [page askWithTitle:[self t:@"netplayPassword"]
                fields:@[ [self t:@"netplayPassword"] ]
                secure:@[ @YES ]
                action:[self t:spectate ? @"netplayJoinAsSpectator" : @"netplayJoinAsPlayer"]
           cancelTitle:[self t:@"cancel"]
               handler:^(NSArray<NSString *> *values) {
                 [weakSelf connectToRoom:room spectate:spectate password:values.firstObject ?: @"" fromPage:page];
               }];
    return;
  }
  [self connectToRoom:room spectate:spectate password:@"" fromPage:page];
}

- (void)connectToRoom:(LibretroNetplayRoom *)room
             spectate:(BOOL)spectate
             password:(NSString *)password
             fromPage:(LibretroMenuPage *)page {
  LibretroNetplayConfig *cfg = [LibretroNetplayConfig new];
  cfg.role = spectate ? LibretroNetplayRoleSpectator : LibretroNetplayRoleClient;
  cfg.nickname = _nickname.length > 0 ? _nickname : @"RewindBox";
  BOOL useMitm = (room.mitmIP.length > 0 && room.mitmPort > 0 && room.mitmSession.length == 16);
  cfg.hostAddress = useMitm ? room.mitmIP : room.ip;
  cfg.port = (uint16_t)(useMitm ? room.mitmPort : (room.port > 0 ? room.port : LIBRETRO_NETPLAY_DEFAULT_PORT));
  cfg.mitmSession = useMitm ? room.mitmSession : @"";
  cfg.useRelay = useMitm;
  if (spectate) {
    cfg.spectatePassword = password ?: @"";
    cfg.password = password ?: @"";
  } else {
    cfg.password = password ?: @"";
  }
  cfg.inputLatencyFrames = _inputLatencyFrames;
  cfg.coreId = _coreId;
  cfg.coreName = _coreName;
  cfg.coreVersion = _coreVersion;
  cfg.gameName = _gameName;
  cfg.contentCRC = _contentCRC;
  [_engine startWithConfig:cfg];
  [page.navigationController popViewControllerAnimated:YES];
}

#pragma mark - Join by Invite Code or IP:Port

- (void)promptJoinByCodeOrIPFromPage:(LibretroMenuPage *)page {
  __weak LibretroNetplayMenu *weakSelf = self;
  [page askWithTitle:[self t:@"netplayJoinCodeOrIp"]
              fields:@[ [self t:@"netplayAddressPlaceholder"], [self t:@"netplayPassword"] ]
              secure:@[ @NO, @YES ]
              action:[self t:@"netplayJoinAsPlayer"]
         cancelTitle:[self t:@"cancel"]
             handler:^(NSArray<NSString *> *values) {
               LibretroNetplayMenu *menu = weakSelf;
               if (menu == nil) return;
               NSString *raw = [values.firstObject
                   stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
               NSString *pw = values.count > 1 ? (values[1] ?: @"") : @"";
               if (raw.length == 0) {
                 if (menu->_showStatus != nil) menu->_showStatus([menu t:@"netplayErrorInvalidTarget"]);
                 return;
               }
               LibretroNetplayConfig *cfg = [LibretroNetplayConfig new];
               cfg.role = LibretroNetplayRoleClient;
               cfg.nickname = menu->_nickname.length > 0 ? menu->_nickname : @"RewindBox";
               cfg.password = pw;
               cfg.inputLatencyFrames = menu->_inputLatencyFrames;
               cfg.coreId = menu->_coreId;
               cfg.coreName = menu->_coreName;
               cfg.coreVersion = menu->_coreVersion;
               cfg.gameName = menu->_gameName;
               cfg.contentCRC = menu->_contentCRC;

               NSDictionary<NSString *, id> *decoded = [LibretroNetplayEngine decodeInviteCode:raw];
               if (decoded != nil) {
                 NSString *host = [decoded[@"h"] isKindOfClass:[NSString class]] ? decoded[@"h"] : @"";
                 NSInteger port = [decoded[@"p"] respondsToSelector:@selector(integerValue)]
                                      ? [decoded[@"p"] integerValue]
                                      : (NSInteger)LIBRETRO_NETPLAY_DEFAULT_PORT;
                 NSString *mitm = [decoded[@"m"] isKindOfClass:[NSString class]] ? decoded[@"m"] : @"";
                 if (host.length == 0) {
                   if (menu->_showStatus != nil) menu->_showStatus([menu t:@"netplayErrorInvalidTarget"]);
                   return;
                 }
                 cfg.hostAddress = host;
                 cfg.port = (uint16_t)(port > 0 && port <= 65535 ? port : LIBRETRO_NETPLAY_DEFAULT_PORT);
                 cfg.mitmSession = mitm;
                 cfg.useRelay = (mitm.length == 16);
               } else {
                 NSString *host = raw;
                 uint16_t port = LIBRETRO_NETPLAY_DEFAULT_PORT;
                 NSRange colon = [raw rangeOfString:@":" options:NSBackwardsSearch];
                 if (colon.location != NSNotFound && colon.location > 0) {
                   NSString *portStr = [raw substringFromIndex:colon.location + 1];
                   NSInteger parsed = portStr.integerValue;
                   if (parsed > 0 && parsed <= 65535) {
                     host = [raw substringToIndex:colon.location];
                     port = (uint16_t)parsed;
                   }
                 }
                 cfg.hostAddress = host;
                 cfg.port = port;
                 cfg.useRelay = NO;
               }
               [menu->_engine startWithConfig:cfg];
             }];
}

#pragma mark - Room Chat Page

- (LibretroMenuPage *)chatPage {
  __weak LibretroNetplayMenu *weakSelf = self;
  LibretroMenuPage *page = [[LibretroMenuPage alloc]
      initWithTitle:[self t:@"netplayChat"]
            builder:^NSArray<LibretroMenuSection *> * {
              LibretroNetplayMenu *menu = weakSelf;
              if (menu == nil) return @[];
              LibretroNetplayStatus *status = [menu->_engine statusSnapshot];
              NSMutableArray<LibretroMenuSection *> *sections = [NSMutableArray array];

              LibretroMenuRow *sendRow = [LibretroMenuRow
                  rowWithTitle:[menu t:@"netplaySendMessage"]
                        action:^(LibretroMenuPage *p) {
                          [p askWithTitle:[menu t:@"netplaySendMessage"]
                                   fields:@[ [menu t:@"netplayMessagePlaceholder"] ]
                                   secure:@[ @NO ]
                                   action:[menu t:@"netplaySendMessage"]
                              cancelTitle:[menu t:@"cancel"]
                                  handler:^(NSArray<NSString *> *values) {
                                    NSString *msg = values.firstObject ?: @"";
                                    if (msg.length > 0) [menu->_engine sendChatMessage:msg];
                                  }];
                        }];
              sendRow.identifier = @"libretro-netplay-send-chat";
              [sections addObject:[LibretroMenuSection sectionWithTitle:nil rows:@[ sendRow ]]];

              NSMutableArray<LibretroMenuRow *> *msgRows = [NSMutableArray array];
              for (LibretroNetplayChatEntry *entry in status.chat.reverseObjectEnumerator) {
                LibretroMenuRow *r = [LibretroMenuRow rowWithTitle:entry.nickname ?: @"" action:nil];
                r.detail = entry.message ?: @"";
                r.enabled = NO;
                r.stackedText = YES;
                [msgRows addObject:r];
              }
              if (msgRows.count > 0) {
                [sections addObject:[LibretroMenuSection sectionWithTitle:nil rows:msgRows]];
              }
              return sections;
            }];
  _chatPage = page;
  return page;
}

@end
