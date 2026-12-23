#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// LiveDebug v2 telemetry bridge for S2Arm (`S2ArmSessionMenu`).
/// Reads host environment identity (`S2A_TITLE_ID`), optional frame-generation
/// status (`s2a_rb_guest_fg_status`), process memory, and thermal state, and
/// correlates them with the pinned Core's `host.log` (`longframe`, `guest_wait`,
/// PSO, MSL, and per-frame presentation) without modifying `S2ArmEngineBridgePlugin.m`.
@interface S2ArmLiveTelemetry : NSObject

- (instancetype)initWithGameId:(nullable NSString *)gameId
                     gameTitle:(nullable NSString *)gameTitle
                  initialScale:(nullable NSString *)initialScale
                    frameGenOn:(BOOL)frameGenOn;

- (void)start;
- (void)stop;

@end

NS_ASSUME_NONNULL_END
