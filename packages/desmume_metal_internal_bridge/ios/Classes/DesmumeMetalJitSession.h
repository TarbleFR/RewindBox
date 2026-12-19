// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Self-contained StikJIT helper session for DesmumeMetalCore (reuses NeoStationLibretroJITHelper).

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

BOOL DesmumeMetalJitHostHasGetTaskAllow(void);
BOOL DesmumeMetalJitHostIsDebugged(void);
BOOL DesmumeMetalJitHostHasLiveDebugger(void);
BOOL DesmumeMetalJitRequiresCoreHandshake(void);
NSString *_Nullable DesmumeMetalJitFindHelperBundleIdentifier(void);

#ifdef __cplusplus
}
#endif

@interface DesmumeMetalJitSession : NSObject
@property(nonatomic, readonly) uint16_t port;
@property(nonatomic, readonly) uint32_t probeNonce;
@property(nonatomic, readonly) BOOL requiresCoreHandshake;
@property(nonatomic, readonly) BOOL connected;
@property(nonatomic, readonly) BOOL attached;
@property(nonatomic, readonly) BOOL finished;
@property(nonatomic, readonly) BOOL success;
@property(nonatomic, readonly, copy) NSString *finalMessage;

- (nullable instancetype)initWithError:(NSError **)error;
- (void)startAcceptLoop;
- (BOOL)launchHelperWithPairingData:(NSData *)pairingData error:(NSError **)error;
- (BOOL)waitUntilConnected:(NSTimeInterval)timeout;
- (BOOL)waitUntilAttached:(NSTimeInterval)timeout;
- (BOOL)waitUntilFinished:(NSTimeInterval)timeout;
- (void)close;
@end

@interface DesmumeMetalJitCoordinator : NSObject
+ (instancetype)shared;
@property(atomic, readonly) BOOL busy;
- (void)prepareWithPairingFile:(NSString *)pairingFilePath
                         bytes:(uint64_t)bytes
                    completion:(void (^)(NSDictionary<NSString *, id> *facts))completion;
@end

NS_ASSUME_NONNULL_END
