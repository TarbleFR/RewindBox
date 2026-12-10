// In-game UIKit sheet for Dolphin NetPlay (browse public sessions, join, host room & lobby).
#pragma once
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface DolphinNetPlaySheet : UITableViewController
@property(nonatomic, copy) NSDictionary<NSString*, NSString*>* labels;
@property(nonatomic, copy, nullable) NSString* currentGamePath;
@property(nonatomic, copy, nullable) NSString* currentGameTitle;
@property(nonatomic, assign) BOOL currentWii;
@property(nonatomic, copy) void (^fetchVersion)(void (^completion)(NSDictionary* _Nullable));
@property(nonatomic, copy) void (^fetchLocalGames)(void (^completion)(NSArray<NSDictionary*>*));
@property(nonatomic, copy) void (^fetchPublicSessions)(NSDictionary* filters, void (^completion)(NSDictionary* _Nullable));
@property(nonatomic, copy) void (^decryptSessionId)(NSString* serverId, NSString* password, void (^completion)(NSString* _Nullable));
@property(nonatomic, copy) void (^hostRoom)(NSDictionary* config, void (^completion)(BOOL ok, NSString* error));
@property(nonatomic, copy) void (^joinRoom)(NSDictionary* config, void (^completion)(BOOL ok, NSString* error));
@property(nonatomic, copy) void (^readState)(void (^completion)(NSDictionary* _Nullable));
@property(nonatomic, copy) void (^sendCommand)(NSDictionary* command, void (^completion)(BOOL ok, NSString* error));
@property(nonatomic, copy) void (^leaveRoom)(void (^completion)(BOOL ok));
@property(nonatomic, copy, nullable) dispatch_block_t closeRequested;
@property(nonatomic, copy, nullable) void (^buttonHiddenChanged)(BOOL hidden);
@end

NS_ASSUME_NONNULL_END
