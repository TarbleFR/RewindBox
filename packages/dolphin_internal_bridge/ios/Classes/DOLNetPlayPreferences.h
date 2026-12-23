// User-level Dolphin Netplay UI preferences (NSUserDefaults only, never a launch gate).
#pragma once
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

static NSString* const DOLNetPlayButtonHiddenKey = @"NeoStation.Dolphin.NetPlayButtonHidden";
static NSString* const DOLNetPlayButtonVisibilityChangedNotification =
    @"NeoStation.Dolphin.NetPlayButtonVisibilityChanged";

static NSString* const DOLNetPlayNicknameKey = @"NeoStation.Dolphin.NetPlay.Nickname";
static NSString* const DOLNetPlayRegionKey = @"NeoStation.Dolphin.NetPlay.Region";
static NSString* const DOLNetPlayUseTraversalKey = @"NeoStation.Dolphin.NetPlay.UseTraversal";
static NSString* const DOLNetPlayHostPortKey = @"NeoStation.Dolphin.NetPlay.HostPort";
static NSString* const DOLNetPlayConnectPortKey = @"NeoStation.Dolphin.NetPlay.ConnectPort";
static NSString* const DOLNetPlayLastAddressKey = @"NeoStation.Dolphin.NetPlay.LastAddress";
static NSString* const DOLNetPlayIndexNameKey = @"NeoStation.Dolphin.NetPlay.IndexName";
static NSString* const DOLNetPlayUseIndexKey = @"NeoStation.Dolphin.NetPlay.UseIndex";
static NSString* const DOLNetPlayBufferKey = @"NeoStation.Dolphin.NetPlay.Buffer";
static NSString* const DOLNetPlayNetworkModeKey = @"NeoStation.Dolphin.NetPlay.NetworkMode";
static NSString* const DOLNetPlaySyncSavesKey = @"NeoStation.Dolphin.NetPlay.SyncSaves";
static NSString* const DOLNetPlayWriteSavesKey = @"NeoStation.Dolphin.NetPlay.WriteSaves";
static NSString* const DOLNetPlaySyncCodesKey = @"NeoStation.Dolphin.NetPlay.SyncCodes";
static NSString* const DOLNetPlayStrictSyncKey = @"NeoStation.Dolphin.NetPlay.StrictSync";

static inline BOOL DOLNetPlayButtonHidden(void) {
  return [NSUserDefaults.standardUserDefaults boolForKey:DOLNetPlayButtonHiddenKey];
}

static inline void DOLSetNetPlayButtonHidden(BOOL hidden) {
  [NSUserDefaults.standardUserDefaults setBool:hidden forKey:DOLNetPlayButtonHiddenKey];
  [NSNotificationCenter.defaultCenter postNotificationName:DOLNetPlayButtonVisibilityChangedNotification
                                                    object:nil
                                                  userInfo:@{@"hidden": @(hidden)}];
}

static inline NSString* DOLNetPlayStoredNickname(void) {
  NSString* saved = [NSUserDefaults.standardUserDefaults stringForKey:DOLNetPlayNicknameKey];
  saved = [saved stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  return saved.length > 0 ? saved : @"Player";
}

static inline NSDictionary<NSString*, id>* DOLNetPlayStoredPreferences(void) {
  NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
  NSString* region = [d stringForKey:DOLNetPlayRegionKey];
  if (region.length == 0) region = @"EU";
  NSString* mode = [d stringForKey:DOLNetPlayNetworkModeKey];
  if (![mode isEqualToString:@"fixeddelay"] && ![mode isEqualToString:@"hostinputauthority"] &&
      ![mode isEqualToString:@"golf"]) {
    mode = @"fixeddelay";
  }
  const BOOL hasTraversal = [d objectForKey:DOLNetPlayUseTraversalKey] != nil;
  const BOOL hasSyncSaves = [d objectForKey:DOLNetPlaySyncSavesKey] != nil;
  const BOOL hasSyncCodes = [d objectForKey:DOLNetPlaySyncCodesKey] != nil;
  const NSInteger hostPort = [d integerForKey:DOLNetPlayHostPortKey];
  const NSInteger connectPort = [d integerForKey:DOLNetPlayConnectPortKey];
  const NSInteger buffer = [d objectForKey:DOLNetPlayBufferKey] != nil ? [d integerForKey:DOLNetPlayBufferKey] : 5;
  return @{
    @"buttonHidden": @(DOLNetPlayButtonHidden()),
    @"nickname": DOLNetPlayStoredNickname(),
    @"region": region,
    @"useTraversal": @(hasTraversal ? [d boolForKey:DOLNetPlayUseTraversalKey] : YES),
    @"hostPort": @(hostPort > 0 && hostPort <= 65535 ? hostPort : 2626),
    @"connectPort": @(connectPort > 0 && connectPort <= 65535 ? connectPort : 2626),
    @"lastAddress": [d stringForKey:DOLNetPlayLastAddressKey] ?: @"",
    @"indexName": [d stringForKey:DOLNetPlayIndexNameKey] ?: @"",
    @"useIndex": @([d boolForKey:DOLNetPlayUseIndexKey]),
    @"buffer": @(MAX(0, MIN(100, buffer))),
    @"networkMode": mode,
    @"syncSaves": @(hasSyncSaves ? [d boolForKey:DOLNetPlaySyncSavesKey] : YES),
    @"writeSaves": @([d boolForKey:DOLNetPlayWriteSavesKey]),
    @"syncCodes": @(hasSyncCodes ? [d boolForKey:DOLNetPlaySyncCodesKey] : YES),
    @"strictSettingsSync": @([d boolForKey:DOLNetPlayStrictSyncKey]),
  };
}

static inline void DOLNetPlaySavePreferences(NSDictionary* values) {
  if (![values isKindOfClass:NSDictionary.class]) return;
  NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
  if ([values[@"nickname"] isKindOfClass:NSString.class]) {
    NSString* nick = [values[@"nickname"] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (nick.length > 30) nick = [nick substringToIndex:30];
    if (nick.length > 0) [d setObject:nick forKey:DOLNetPlayNicknameKey];
  }
  if ([values[@"region"] isKindOfClass:NSString.class]) [d setObject:values[@"region"] forKey:DOLNetPlayRegionKey];
  if ([values[@"useTraversal"] isKindOfClass:NSNumber.class])
    [d setBool:[values[@"useTraversal"] boolValue] forKey:DOLNetPlayUseTraversalKey];
  if ([values[@"hostPort"] isKindOfClass:NSNumber.class])
    [d setInteger:[values[@"hostPort"] integerValue] forKey:DOLNetPlayHostPortKey];
  if ([values[@"connectPort"] isKindOfClass:NSNumber.class])
    [d setInteger:[values[@"connectPort"] integerValue] forKey:DOLNetPlayConnectPortKey];
  if ([values[@"lastAddress"] isKindOfClass:NSString.class])
    [d setObject:values[@"lastAddress"] forKey:DOLNetPlayLastAddressKey];
  if ([values[@"indexName"] isKindOfClass:NSString.class])
    [d setObject:values[@"indexName"] forKey:DOLNetPlayIndexNameKey];
  if ([values[@"useIndex"] isKindOfClass:NSNumber.class])
    [d setBool:[values[@"useIndex"] boolValue] forKey:DOLNetPlayUseIndexKey];
  if ([values[@"buffer"] isKindOfClass:NSNumber.class])
    [d setInteger:[values[@"buffer"] integerValue] forKey:DOLNetPlayBufferKey];
  if ([values[@"networkMode"] isKindOfClass:NSString.class])
    [d setObject:values[@"networkMode"] forKey:DOLNetPlayNetworkModeKey];
  if ([values[@"syncSaves"] isKindOfClass:NSNumber.class])
    [d setBool:[values[@"syncSaves"] boolValue] forKey:DOLNetPlaySyncSavesKey];
  if ([values[@"writeSaves"] isKindOfClass:NSNumber.class])
    [d setBool:[values[@"writeSaves"] boolValue] forKey:DOLNetPlayWriteSavesKey];
  if ([values[@"syncCodes"] isKindOfClass:NSNumber.class])
    [d setBool:[values[@"syncCodes"] boolValue] forKey:DOLNetPlaySyncCodesKey];
  if ([values[@"strictSettingsSync"] isKindOfClass:NSNumber.class])
    [d setBool:[values[@"strictSettingsSync"] boolValue] forKey:DOLNetPlayStrictSyncKey];
}

NS_ASSUME_NONNULL_END
