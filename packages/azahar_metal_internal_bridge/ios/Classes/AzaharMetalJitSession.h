// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Self-contained StikJIT helper session for AzaharMetalCore (communicates with the bundled
// NeoStationLibretroJITHelper share-services extension on iOS 17.4-26).

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

BOOL AzaharMetalJitHostHasGetTaskAllow(void);
BOOL AzaharMetalJitHostIsDebugged(void);
BOOL AzaharMetalJitHostHasLiveDebugger(void);
BOOL AzaharMetalJitRequiresCoreHandshake(void);
NSString *_Nullable AzaharMetalJitFindHelperBundleIdentifier(void);

#ifdef __cplusplus
}
#endif

@interface AzaharMetalJitSession : NSObject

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

@interface AzaharMetalJitCoordinator : NSObject
+ (instancetype)shared;
@property(atomic, readonly) BOOL busy;
- (void)prepareWithPairingFile:(NSString *)pairingFilePath
                         bytes:(uint64_t)bytes
                    completion:(void (^)(NSDictionary<NSString *, id> *facts))completion;
@end

NS_ASSUME_NONNULL_END
