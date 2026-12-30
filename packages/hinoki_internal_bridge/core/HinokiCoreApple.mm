// SPDX-License-Identifier: GPL-2.0-or-later
// Apple Objective-C++ helpers isolated from Vita3K headers so <MacTypes.h>
// (Ptr) never clashes with Vita3K's Ptr<T>.
#import "HinokiCoreApple.h"

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

namespace neo_hinoki_apple {

std::string default_resources_root() {
    @autoreleasepool {
        NSBundle *bundle = [NSBundle bundleWithIdentifier:@"com.neogamelab.neostation.HinokiCore"];
        if (!bundle) {
            NSString *fw = [NSBundle.mainBundle.privateFrameworksPath
                stringByAppendingPathComponent:@"HinokiCore.framework"];
            bundle = [NSBundle bundleWithPath:fw];
        }
        if (bundle && bundle.resourcePath.length > 0)
            return bundle.resourcePath.UTF8String;
        if (bundle && bundle.bundlePath.length > 0)
            return bundle.bundlePath.UTF8String;
    }
    return {};
}

std::string diagnostics_log_root() {
    @autoreleasepool {
        NSString *docs = NSSearchPathForDirectoriesInDomains(
            NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        if (!docs.length)
            return {};
        NSString *dir = [docs stringByAppendingPathComponent:@"Diagnostics/PSVita"];
        [NSFileManager.defaultManager createDirectoryAtPath:dir
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
        return dir.UTF8String ? std::string(dir.UTF8String) : std::string{};
    }
}

std::string os_version_string() {
    @autoreleasepool {
        return NSProcessInfo.processInfo.operatingSystemVersionString.UTF8String ?: "iOS";
    }
}

void set_screen_always_on(bool on) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIApplication.sharedApplication.idleTimerDisabled = on ? YES : NO;
    });
}

void run_on_main_sync(void (*fn)(void *), void *ctx) {
    if (!fn)
        return;
    if ([NSThread isMainThread]) {
        fn(ctx);
    } else {
        dispatch_sync(dispatch_get_main_queue(), ^{
            fn(ctx);
        });
    }
}

void log_line(const char *msg) {
    NSLog(@"%s", msg ? msg : "");
}

} // namespace neo_hinoki_apple
