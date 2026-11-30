// SPDX-License-Identifier: GPL-2.0-or-later
#import <Foundation/Foundation.h>
#import <Network/Network.h>
#include <dlfcn.h>

// Optional owned C ABI keeps the UI safe with the currently retained Core.
static inline int32_t DOLWiimmfiABI() {
  auto abi = reinterpret_cast<int32_t (*)()>(dlsym(RTLD_DEFAULT, "neostation_dolphin_wiimmfi_abi"));
  return abi ? abi() : 0;
}
static inline bool DOLWiimmfiSupported() {
  return DOLWiimmfiABI() == 8 &&
      dlsym(RTLD_DEFAULT, "neostation_dolphin_wiimmfi_import") &&
      dlsym(RTLD_DEFAULT, "neostation_dolphin_wiimmfi_nand_ready") &&
      dlsym(RTLD_DEFAULT, "neostation_dolphin_wiimmfi_tls_ready") &&
      dlsym(RTLD_DEFAULT, "neostation_dolphin_wiimmfi_diagnostic") &&
      dlsym(RTLD_DEFAULT, "neostation_dolphin_wiimmfi_core_revision") &&
      dlsym(RTLD_DEFAULT, "neostation_dolphin_wiimmfi_configure") &&
      dlsym(RTLD_DEFAULT, "neostation_dolphin_wiimmfi_import_progress") &&
      dlsym(RTLD_DEFAULT, "neostation_dolphin_wiimmfi_cancel_import") &&
      dlsym(RTLD_DEFAULT, "neostation_dolphin_wiimmfi_interrupt_boot") &&
      dlsym(RTLD_DEFAULT, "neostation_dolphin_wiimmfi_patch_probe") &&
      dlsym(RTLD_DEFAULT, "neostation_dolphin_wiimmfi_request_patch");
}
static inline int32_t DOLWiimmfiDiagnostic(int32_t field) {
  // The linked Core cannot change in a process; the in-game line polls this.
  static const auto fn = reinterpret_cast<int32_t (*)(int32_t)>(
      dlsym(RTLD_DEFAULT, "neostation_dolphin_wiimmfi_diagnostic"));
  return fn ? fn(field) : 0;
}
// ABI 7, field 12: Wii network requests refused because the session is
// offline (0 with an older Core). The game then reports a network start
// failure; the session line says why.
// ABI 6 steps of the game's own traffic, observed by the Core: 0 Wii network
// settings read, 1 Wiimmfi names resolved, 2 authentication server, 3 profile
// server, 4 matchmaking, 5 other players. States: 0 not observed, 1 waiting
// for a reply, 2 reply received, 3 latest attempt failed. A reply is never a
// login, matchmaking or race success. Names and addresses stay in the Core.
static inline NSArray<NSNumber*>* DOLWiimmfiSteps() {
  NSMutableArray<NSNumber*>* steps = [NSMutableArray arrayWithCapacity:6];
  for (int32_t step = 0; step < 6; ++step) [steps addObject:@(DOLWiimmfiDiagnostic(16 + step))];
  return steps;
}
// Lookups of the original Nintendo/GameSpy service names (connection test
// excluded): a Wiimmfi-patched image does not log in through them.
static inline int32_t DOLWiimmfiOriginalDomainLookups() {
  return DOLWiimmfiDiagnostic(26) + DOLWiimmfiDiagnostic(27);
}
// Compact in-game line, e.g. "DNS✓ Auth✓ Profile…": the step left waiting
// (…) or failed (✗) is where the game is blocked.
static inline NSString* DOLWiimmfiStageLine(NSDictionary<NSString*, NSString*>* labels) {
  if (DOLWiimmfiOriginalDomainLookups() > 0) return labels[@"wiimmfiStagePatch"] ?: @"Nintendo domain";
  NSArray<NSString*>* names = @[@"", labels[@"wiimmfiStageDns"] ?: @"DNS",
    labels[@"wiimmfiStageAuth"] ?: @"Auth", labels[@"wiimmfiStageProfile"] ?: @"Profile",
    labels[@"wiimmfiStageMatch"] ?: @"Match", labels[@"wiimmfiStagePlayers"] ?: @"Players"];
  NSArray<NSNumber*>* steps = DOLWiimmfiSteps();
  NSMutableArray<NSString*>* parts = [NSMutableArray arrayWithCapacity:5];
  for (NSUInteger step = 1; step < steps.count; ++step) {
    const int32_t state = steps[step].intValue;
    if (state == 0) continue;
    [parts addObject:[names[step] stringByAppendingString:state == 2 ? @"✓" : state == 3 ? @"✗" : @"…"]];
  }
  if (parts.count) return [parts componentsJoinedByString:@" "];
  return steps[0].intValue == 2 ? (labels[@"wiimmfiStageSettings"] ?: @"Wii network settings read")
                                : (labels[@"wiimmfiStageIdle"] ?: @"No game network activity yet");
}
// ABI 8, RewindBox's built-in Wiimmfi patch for Mario Kart Wii: 1 original
// image RewindBox can patch, 2 already patched for Wiimmfi, 0 another game,
// -1 unreadable, -2 Mario Kart Wii with modified files. Reads, never writes.
static inline int32_t DOLWiimmfiPatchProbe(NSString* path) {
  auto fn = reinterpret_cast<int32_t (*)(const char*)>(dlsym(RTLD_DEFAULT, "neostation_dolphin_wiimmfi_patch_probe"));
  return fn && path.length ? fn(path.fileSystemRepresentation) : -1;
}
// After a successful online configuration: boot the patched virtual disc.
static inline int32_t DOLWiimmfiRequestPatch(bool enabled) {
  auto fn = reinterpret_cast<int32_t (*)(int32_t)>(dlsym(RTLD_DEFAULT, "neostation_dolphin_wiimmfi_request_patch"));
  return fn ? fn(enabled ? 1 : 0) : 0;
}
static inline void DOLWiimmfiInterruptBoot() {
  auto fn = reinterpret_cast<void (*)()>(dlsym(RTLD_DEFAULT, "neostation_dolphin_wiimmfi_interrupt_boot"));
  if (fn) fn();
}
static inline int32_t DOLWiimmfiConfigure(bool enabled) {
  auto fn = reinterpret_cast<int32_t (*)(int32_t)>(dlsym(RTLD_DEFAULT, "neostation_dolphin_wiimmfi_configure"));
  return fn ? fn(enabled ? 1 : 0) : (enabled ? 0 : 1);
}
static inline bool DOLWiimmfiPrivateDirectory(NSString* path, bool empty) {
  if (!path.length) return false;
  NSString* home = NSHomeDirectory().stringByResolvingSymlinksInPath;
  NSString* normalized = path.stringByStandardizingPath;
  // Follows only the platform's /var -> /private/var alias, not player links.
  if (![normalized.stringByResolvingSymlinksInPath hasPrefix:[home stringByAppendingString:@"/Library/"]]) return false;
  for (NSString* cursor = normalized; cursor.length > 1; cursor = cursor.stringByDeletingLastPathComponent) {
    NSDictionary* attrs = [NSFileManager.defaultManager attributesOfItemAtPath:cursor error:nil];
    if (![attrs[NSFileType] isEqual:NSFileTypeDirectory]) return false;
    if ([cursor.stringByResolvingSymlinksInPath isEqual:home]) break;
  }
  NSError* error = nil;
  NSArray* contents = [NSFileManager.defaultManager contentsOfDirectoryAtPath:normalized error:&error];
  return contents && !error && (!empty || contents.count == 0);
}
static inline bool DOLWiimmfiProtectDirectory(NSString* root) {
  if (!DOLWiimmfiPrivateDirectory(root, false)) return false;
  NSFileManager* manager = NSFileManager.defaultManager;
  NSDictionary* protection = @{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication};
  if (![manager setAttributes:protection ofItemAtPath:root error:nil]) return false;
  NSDirectoryEnumerator* items = [manager enumeratorAtPath:root];
  for (NSString* relative in items) {
    NSString* file = [root stringByAppendingPathComponent:relative];
    NSDictionary* attrs = [manager attributesOfItemAtPath:file error:nil];
    if (![attrs[NSFileType] isEqual:NSFileTypeDirectory] && ![attrs[NSFileType] isEqual:NSFileTypeRegular]) return false;
    if (![manager setAttributes:protection ofItemAtPath:file error:nil]) return false;
  }
  NSURL* url = [NSURL fileURLWithPath:root isDirectory:YES];
  return [url setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
}
// The iPhone's current Internet path (not the service, not the game): coarse
// booleans only. The Wii network stack is IPv4-only. Bounded to 500 ms.
static inline NSDictionary<NSString*, id>* DOLWiimmfiNetworkPath(void) {
  dispatch_queue_t queue = dispatch_queue_create("rewindbox.wiimmfi.path", DISPATCH_QUEUE_SERIAL);
  dispatch_semaphore_t delivered = dispatch_semaphore_create(0);
  nw_path_monitor_t monitor = nw_path_monitor_create();
  __block NSDictionary<NSString*, id>* path = nil;
  nw_path_monitor_set_queue(monitor, queue);
  nw_path_monitor_set_update_handler(monitor, ^(nw_path_t current) {
    if (path) return;
    const BOOL satisfied = nw_path_get_status(current) == nw_path_status_satisfied;
    path = @{@"status": satisfied ? @"satisfied" : @"unsatisfied",
             @"ipv4": @(satisfied && nw_path_has_ipv4(current)),
             @"wifi": @(nw_path_uses_interface_type(current, nw_interface_type_wifi)),
             @"cellular": @(nw_path_uses_interface_type(current, nw_interface_type_cellular))};
    dispatch_semaphore_signal(delivered);
  });
  nw_path_monitor_start(monitor);
  dispatch_semaphore_wait(delivered, dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC));
  nw_path_monitor_cancel(monitor);
  __block NSDictionary<NSString*, id>* copy = nil;
  dispatch_sync(queue, ^{ copy = path; });  // The handler only runs on this queue.
  return copy ?: @{@"status": @"unknown"};
}
