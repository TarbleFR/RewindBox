#import "S2ArmLiveTelemetry.h"
#import "S2ArmGuestABI.h"

#if __has_include(<rewind_translation/RewindTranslation.h>)
#import <rewind_translation/RewindTranslation.h>
#define RB_S2ARM_LIVE_HAS_TELEMETRY 1
#else
#define RB_S2ARM_LIVE_HAS_TELEMETRY 0
#endif

#include <dlfcn.h>
#include <mach/mach.h>
#include <os/proc.h>
#include <stdlib.h>

@implementation S2ArmLiveTelemetry {
  NSString *_gameId;
  NSString *_gameTitle;
  NSString *_initialScale;
  BOOL _frameGenOn;
  uint64_t _generation;
  dispatch_source_t _timer;
  dispatch_queue_t _queue;
  s2a_rb_guest_fg_status_fn _fgStatusFn;
}

- (instancetype)initWithGameId:(nullable NSString *)gameId
                     gameTitle:(nullable NSString *)gameTitle
                  initialScale:(nullable NSString *)initialScale
                    frameGenOn:(BOOL)frameGenOn {
  if ((self = [super init])) {
    const char *envTitle = getenv("S2A_TITLE_ID");
    NSString *resolvedId = gameId.length > 0 ? gameId
        : (envTitle && envTitle[0] != '\0' ? [NSString stringWithUTF8String:envTitle] : @"s2arm");
    _gameId = [resolvedId copy];
    _gameTitle = [gameTitle ?: @"" copy];
    _initialScale = [initialScale ?: @"" copy];
    _frameGenOn = frameGenOn;
    _queue = dispatch_queue_create("org.rewindbox.s2arm.livetelemetry", DISPATCH_QUEUE_SERIAL);
    _fgStatusFn = (s2a_rb_guest_fg_status_fn)dlsym(RTLD_DEFAULT, S2A_RB_GUEST_FG_STATUS);
  }
  return self;
}

- (void)dealloc {
  [self stop];
}

- (void)start {
#if RB_S2ARM_LIVE_HAS_TELEMETRY
  if (_generation != 0) return;
  _generation = RBLiveTelemetryBeginSession(
      @"s2arm",
      @"metal",
      _gameId,
      _gameTitle,
      @"S2Arm/S2Arm-telemetry.jsonl",
      @"s2arm_host_log_link,fg_status,thermal,memory,presentation_meta");

  NSDictionary<NSString *, id> *bootPayload = @{
    @"title_id": _gameId ?: @"",
    @"title_name": _gameTitle ?: @"",
    @"resolution_scale": _initialScale ?: @"",
    @"frame_generation": @(_frameGenOn),
    @"core_log_link": @"host.log (longframe,guest_wait,pso,msl,present)",
  };
  NSData *data = [NSJSONSerialization dataWithJSONObject:bootPayload options:NSJSONWritingSortedKeys error:nil];
  NSString *jsonStr = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"{}";
  RBLiveTelemetryEmitEvent(_generation, @"capture_context", jsonStr, nil);

  __weak S2ArmLiveTelemetry *weakSelf = self;
  dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
  _timer = t;
  dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                            NSEC_PER_SEC, (uint64_t)(0.1 * NSEC_PER_SEC));
  dispatch_source_set_event_handler(t, ^{
    [weakSelf sampleOnce];
  });
  dispatch_resume(t);
#endif
}

- (void)sampleOnce {
#if RB_S2ARM_LIVE_HAS_TELEMETRY
  if (_generation == 0) return;
  if (!RBLiveTelemetryIsCaptureActive(@"s2arm")) return;

  task_vm_info_data_t vmInfo = {0};
  mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
  double footprintMB = 0.0;
  if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmInfo, &count) == KERN_SUCCESS) {
    footprintMB = (double)vmInfo.phys_footprint / (1024.0 * 1024.0);
  }
  const double availMB = (double)os_proc_available_memory() / (1024.0 * 1024.0);

  id fgObj = [NSNull null];
  if (_fgStatusFn != NULL) {
    char buf[1024] = {0};
    if (_fgStatusFn(buf, sizeof(buf)) == 0 && buf[0] != '\0') {
      NSData *raw = [NSData dataWithBytes:buf length:strlen(buf)];
      id parsed = [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil];
      if (parsed) fgObj = parsed;
    }
  }

  const char *scaleEnv = getenv("S2A_RB_RES_SCALE");
  const char *fiEnv = getenv("S2A_RB_FI");
  const char *drsEnv = getenv("S2A_RB_DRS_NO_LOCK");

  NSMutableDictionary<NSString *, id> *payload = [NSMutableDictionary dictionaryWithDictionary:@{
    @"title_id": _gameId ?: @"",
    @"phys_footprint_mb": @(round(footprintMB * 10.0) / 10.0),
    @"available_mem_mb": @(round(availMB * 10.0) / 10.0),
    @"thermal_state": @(NSProcessInfo.processInfo.thermalState),
    @"low_power": @(NSProcessInfo.processInfo.isLowPowerModeEnabled),
    @"res_scale_env": scaleEnv ? @(scaleEnv) : (_initialScale ?: @""),
    @"fi_env": fiEnv ? @(fiEnv) : @"",
    @"drs_no_lock": (drsEnv && strcmp(drsEnv, "1") == 0) ? @YES : @NO,
    @"host_log_link": @"host.log",
  }];
  if (fgObj != [NSNull null]) {
    payload[@"fg_status"] = fgObj;
  }
  NSMutableArray<NSString *> *unavail = [NSMutableArray array];
  if (fgObj == [NSNull null]) [unavail addObject:@"fg_status"];

  NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:NSJSONWritingSortedKeys error:nil];
  NSString *jsonStr = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
  if (jsonStr.length > 0) {
    RBLiveTelemetryEmitEvent(_generation, @"telemetry_window", jsonStr, [unavail componentsJoinedByString:@","]);
  }
#endif
}

- (void)stop {
#if RB_S2ARM_LIVE_HAS_TELEMETRY
  if (_timer) {
    dispatch_source_cancel(_timer);
    _timer = nil;
  }
  if (_generation != 0) {
    RBLiveTelemetryEndSession(_generation);
    _generation = 0;
  }
#endif
}

@end
