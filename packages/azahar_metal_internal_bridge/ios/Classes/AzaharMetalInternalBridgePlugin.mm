// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Host bridge plugin for AzaharMetalCore.framework (Native Apple Metal Nintendo 3DS Engine).
// Loads Frameworks/AzaharMetalCore.framework lazily via dlopen, presents a full-screen iOS
// ViewController with direct bottom-screen touch input, virtual 3DS controls, MFi/GCController
// support, AirPlay secondary display support, live Metal performance HUD, and quick pause menu.

#import "AzaharMetalInternalBridgePlugin.h"
#import "AzaharMetalCoreABI.h"
#import "AzaharMetalJitArena.h"
#import "AzaharMetalJitSession.h"

#import <AVFoundation/AVFoundation.h>
#import <GameController/GameController.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <UIKit/UIKit.h>
#import <rewind_translation/RewindTranslation.h>
#import <objc/message.h>
#import <objc/runtime.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdlib>
#include <dlfcn.h>
#include <mach/mach.h>
#include <mutex>
#include <CommonCrypto/CommonDigest.h>

static std::mutex gCoreEventMutex;
static __weak AzaharMetalInternalBridgePlugin* gCoreEventPlugin = nil;
static std::atomic<bool> gCoreEventsMuted{false};

static void AzaharMetalNeutralizeCoreEvents(
    AzaharMetalInternalBridgePlugin* _Nullable onlyIfPlugin) {
    std::lock_guard<std::mutex> lk{gCoreEventMutex};
    if (!onlyIfPlugin || gCoreEventPlugin == onlyIfPlugin) {
        gCoreEventsMuted.store(true, std::memory_order_release);
        gCoreEventPlugin = nil;
    }
}

// Runtime-resolved C telemetry bridge (zero podspec dependency change on Azahar).
typedef bool (*RBLiveTelActiveFn)(const char*);
typedef uint64_t (*RBLiveTelBeginFn)(const char*, const char*, const char*, const char*, const char*, const char*);
typedef void (*RBLiveTelUpdateFn)(uint64_t, const char*, const char*, const char*, const char*);
typedef void (*RBLiveTelEmitFn)(uint64_t, const char*, const char*, const char*);
typedef void (*RBLiveTelEndFn)(uint64_t);

struct RBAzaharLiveTelemetryFns {
    RBLiveTelActiveFn isActive = nullptr;
    RBLiveTelBeginFn beginSession = nullptr;
    RBLiveTelUpdateFn updateContext = nullptr;
    RBLiveTelEmitFn emitEvent = nullptr;
    RBLiveTelEndFn endSession = nullptr;
};

static const RBAzaharLiveTelemetryFns& AzaharLiveTelemetryFns(void) {
    static RBAzaharLiveTelemetryFns fns;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fns.isActive = reinterpret_cast<RBLiveTelActiveFn>(dlsym(RTLD_DEFAULT, "RBLiveTelemetryC_IsCaptureActive"));
        fns.beginSession = reinterpret_cast<RBLiveTelBeginFn>(dlsym(RTLD_DEFAULT, "RBLiveTelemetryC_BeginSession"));
        fns.updateContext = reinterpret_cast<RBLiveTelUpdateFn>(dlsym(RTLD_DEFAULT, "RBLiveTelemetryC_UpdateContext"));
        fns.emitEvent = reinterpret_cast<RBLiveTelEmitFn>(dlsym(RTLD_DEFAULT, "RBLiveTelemetryC_EmitEvent"));
        fns.endSession = reinterpret_cast<RBLiveTelEndFn>(dlsym(RTLD_DEFAULT, "RBLiveTelemetryC_EndSession"));
    });
    return fns;
}

static NSDictionary<NSString*, NSString*>* AzaharExtractRomIdentity(NSString* romPath) {
    NSString* titleId = @"";
    NSString* productCode = @"";
    NSString* source = @"sha256_fallback";
    NSString* headerSha = @"";

    NSFileHandle* fh = romPath.length ? [NSFileHandle fileHandleForReadingAtPath:romPath] : nil;
    if (fh) {
        NSData* head = [fh readDataOfLength:65536];
        const unsigned long long fileSize = [[NSFileManager.defaultManager attributesOfItemAtPath:romPath error:nil] fileSize];
        if (head.length > 0) {
            unsigned char digest[CC_SHA256_DIGEST_LENGTH];
            CC_SHA256(head.bytes, (CC_LONG)head.length, digest);
            NSMutableString* hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
            for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; ++i) {
                [hex appendFormat:@"%02x", digest[i]];
            }
            headerSha = [hex copy];
        }

        const uint8_t* bytes = static_cast<const uint8_t*>(head.bytes);
        const NSUInteger len = head.length;
        auto readU32LE = [&](NSUInteger off) -> uint32_t {
            if (off + 4 > len) return 0;
            return (uint32_t)bytes[off] | ((uint32_t)bytes[off + 1] << 8) |
                   ((uint32_t)bytes[off + 2] << 16) | ((uint32_t)bytes[off + 3] << 24);
        };
        auto readU64LE = [&](const uint8_t* p) -> uint64_t {
            uint64_t v = 0;
            for (int i = 0; i < 8; ++i) v |= ((uint64_t)p[i] << (i * 8));
            return v;
        };
        auto readU64BE = [&](const uint8_t* p) -> uint64_t {
            uint64_t v = 0;
            for (int i = 0; i < 8; ++i) v = (v << 8) | (uint64_t)p[i];
            return v;
        };

        // 1. NCSD (.3ds / .cci) -> Partition 0 NCCH -> ProgramID & ProductCode
        if (len >= 0x200 && memcmp(bytes + 0x100, "NCSD", 4) == 0) {
            const uint64_t p0Offset = (uint64_t)readU32LE(0x120) * 0x200ULL;
            uint8_t ncchBuf[0x200] = {0};
            BOOL haveNcch = NO;
            if (p0Offset + 0x200 <= len) {
                memcpy(ncchBuf, bytes + p0Offset, 0x200);
                haveNcch = YES;
            } else if (p0Offset > 0) {
                @try {
                    [fh seekToFileOffset:p0Offset];
                    NSData* part = [fh readDataOfLength:0x200];
                    if (part.length >= 0x200) {
                        memcpy(ncchBuf, part.bytes, 0x200);
                        haveNcch = YES;
                    }
                } @catch (NSException*) {}
            }
            if (haveNcch && memcmp(ncchBuf + 0x100, "NCCH", 4) == 0) {
                const uint64_t progId = readU64LE(ncchBuf + 0x118);
                if (progId != 0) {
                    titleId = [NSString stringWithFormat:@"%016llX", (unsigned long long)progId];
                    source = @"ncsd_ncch";
                }
                char pc[17] = {0};
                memcpy(pc, ncchBuf + 0x150, 16);
                NSString* rawPc = [[NSString alloc] initWithBytes:pc length:strnlen(pc, 16) encoding:NSASCIIStringEncoding];
                if (rawPc.length > 0) productCode = [rawPc stringByTrimmingCharactersInSet:NSCharacterSet.controlCharacterSet];
            }
        }
        // 2. Direct NCCH (.cxi / .cfa / .app)
        else if (len >= 0x200 && memcmp(bytes + 0x100, "NCCH", 4) == 0) {
            const uint64_t progId = readU64LE(bytes + 0x118);
            if (progId != 0) {
                titleId = [NSString stringWithFormat:@"%016llX", (unsigned long long)progId];
                source = @"ncch";
            }
            char pc[17] = {0};
            memcpy(pc, bytes + 0x150, 16);
            NSString* rawPc = [[NSString alloc] initWithBytes:pc length:strnlen(pc, 16) encoding:NSASCIIStringEncoding];
            if (rawPc.length > 0) productCode = [rawPc stringByTrimmingCharactersInSet:NSCharacterSet.controlCharacterSet];
        }
        // 3. CIA header -> Cert -> Ticket -> TMD TitleID
        else if ([[romPath pathExtension].lowercaseString isEqualToString:@"cia"] && len >= 0x2040) {
            const uint32_t hdrSize = readU32LE(0x00);
            const uint32_t certSize = readU32LE(0x08);
            const uint32_t tikSize = readU32LE(0x0C);
            const uint32_t tmdSize = readU32LE(0x10);
            auto align64 = [](uint64_t v) -> uint64_t { return (v + 63ULL) & ~63ULL; };
            if (hdrSize == 0x2020 && tmdSize >= 0x18C) {
                const uint64_t tmdOff = align64(hdrSize) + align64(certSize) + align64(tikSize);
                uint8_t tmdBuf[0x200] = {0};
                BOOL haveTmd = NO;
                if (tmdOff + 0x200 <= len) {
                    memcpy(tmdBuf, bytes + tmdOff, 0x200);
                    haveTmd = YES;
                } else {
                    @try {
                        [fh seekToFileOffset:tmdOff];
                        NSData* tmdData = [fh readDataOfLength:0x200];
                        if (tmdData.length >= 0x190) {
                            memcpy(tmdBuf, tmdData.bytes, 0x200);
                            haveTmd = YES;
                        }
                    } @catch (NSException*) {}
                }
                if (haveTmd) {
                    const uint32_t sigType =
                        ((uint32_t)tmdBuf[0] << 24) | ((uint32_t)tmdBuf[1] << 16) |
                        ((uint32_t)tmdBuf[2] << 8) | (uint32_t)tmdBuf[3];
                    NSUInteger sigSize = 0;
                    if (sigType == 0x010004) sigSize = 0x140;      // RSA-2048 SHA256 (0x100 + 0x40 pad)
                    else if (sigType == 0x010003) sigSize = 0x240; // RSA-4096 SHA256
                    else if (sigType == 0x010005) sigSize = 0x80;  // ECDSA SHA256
                    if (sigSize > 0 && sigSize + 0x54 <= 0x200) {
                        const uint64_t tid = readU64BE(tmdBuf + sigSize + 0x4C);
                        if (tid != 0) {
                            titleId = [NSString stringWithFormat:@"%016llX", (unsigned long long)tid];
                            source = @"cia_tmd";
                        }
                    }
                }
            }
        }
        [fh closeFile];
        if (titleId.length == 0 && headerSha.length >= 16) {
            titleId = [NSString stringWithFormat:@"3DS-%@-%llu",
                       [[headerSha substringToIndex:12] uppercaseString], fileSize];
        }
    }
    return @{
        @"titleId": titleId ?: @"unknown",
        @"productCode": productCode ?: @"",
        @"source": source ?: @"unknown",
        @"headerSha256": headerSha ?: @"",
    };
}

// ============================================================================
// Lazy Framework Loader
// ============================================================================

static void* gCoreHandle = nullptr;
static const NeoAzaharMetalAPI* gCoreAPI = nullptr;
static NSString* gCoreLoadError = nil;

static NSString* AzaharMetalFrameworkPath(void) {
    NSString* frameworks = NSBundle.mainBundle.privateFrameworksPath;
    if (frameworks.length == 0) return nil;
    return [frameworks stringByAppendingPathComponent:
                           @"AzaharMetalCore.framework/AzaharMetalCore"];
}

static BOOL AzaharMetalLoadCore(NSString* _Nullable* outError) {
    if (gCoreAPI) return YES;
    NSString* path = AzaharMetalFrameworkPath();
    if (path.length == 0 || ![NSFileManager.defaultManager isReadableFileAtPath:path]) {
        gCoreLoadError = @"AzaharMetalCore.framework is not bundled in this build.";
        if (outError) *outError = gCoreLoadError;
        return NO;
    }
    gCoreHandle = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
    if (!gCoreHandle) {
        const char* err = dlerror();
        gCoreLoadError = [NSString stringWithFormat:@"dlopen failed: %s", err ? err : "unknown"];
        if (outError) *outError = gCoreLoadError;
        return NO;
    }
    auto get_api = reinterpret_cast<NeoAzaharMetalGetAPIFn>(
        dlsym(gCoreHandle, NEO_AZAHAR_METAL_GET_API_SYMBOL));
    if (!get_api) {
        gCoreLoadError = @"Missing NeoAzaharMetal_GetAPI symbol.";
        if (outError) *outError = gCoreLoadError;
        return NO;
    }
    const NeoAzaharMetalAPI* api = get_api(NEO_AZAHAR_METAL_ABI_VERSION);
    if (!api || api->version != NEO_AZAHAR_METAL_ABI_VERSION ||
        api->size < sizeof(NeoAzaharMetalAPI)) {
        gCoreLoadError = @"AzaharMetalCore ABI version mismatch.";
        if (outError) *outError = gCoreLoadError;
        return NO;
    }
    gCoreAPI = api;
    return YES;
}

// ============================================================================
// Chain-Safe iOS Portrait Orientation Hook (matches LibretroOrientation / DOLOrientation)
// ============================================================================

typedef UIInterfaceOrientationMask (*AzaharMetalOrientationIMP)(
    id, SEL, UIApplication*, UIWindow*);

static UIInterfaceOrientationMask gAzaharGameOrientationMask = 0;
static NSMutableSet<NSString*>* gAzaharOrientInstalledClasses = nil;
static NSMutableSet<NSValue*>* gAzaharOrientInstalledIMPs = nil;
static id<UIApplicationDelegate> gAzaharOrientRetainedDelegate = nil;

static SEL AzaharMetalOrientationSelector(void) {
    return @selector(application:supportedInterfaceOrientationsForWindow:);
}

static UIInterfaceOrientationMask AzaharMetalMaskFromNames(id names) {
    if (![names isKindOfClass:[NSArray class]]) return 0;
    UIInterfaceOrientationMask mask = 0;
    for (id name in (NSArray*)names) {
        if (![name isKindOfClass:[NSString class]]) continue;
        if ([name isEqualToString:@"UIInterfaceOrientationPortrait"]) {
            mask |= UIInterfaceOrientationMaskPortrait;
        } else if ([name isEqualToString:@"UIInterfaceOrientationPortraitUpsideDown"]) {
            mask |= UIInterfaceOrientationMaskPortraitUpsideDown;
        } else if ([name isEqualToString:@"UIInterfaceOrientationLandscapeLeft"]) {
            mask |= UIInterfaceOrientationMaskLandscapeLeft;
        } else if ([name isEqualToString:@"UIInterfaceOrientationLandscapeRight"]) {
            mask |= UIInterfaceOrientationMaskLandscapeRight;
        }
    }
    return mask;
}

static UIInterfaceOrientationMask AzaharMetalInfoPlistMask(void) {
    static UIInterfaceOrientationMask mask = 0;
    static BOOL resolved = NO;
    if (resolved) return mask;
    NSDictionary<NSString*, id>* info = NSBundle.mainBundle.infoDictionary;
    const BOOL iPad = (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad);
    UIInterfaceOrientationMask value = 0;
    if (iPad) value = AzaharMetalMaskFromNames(info[@"UISupportedInterfaceOrientations~ipad"]);
    if (value == 0) value = AzaharMetalMaskFromNames(info[@"UISupportedInterfaceOrientations"]);
    if (value == 0) {
        value = iPad ? UIInterfaceOrientationMaskAll
                     : UIInterfaceOrientationMaskAllButUpsideDown;
    }
    mask = value;
    resolved = YES;
    return mask;
}

static void AzaharMetalRememberOrientationIMP(IMP implementation) {
    if (implementation == NULL) return;
    if (gAzaharOrientInstalledIMPs == nil) {
        gAzaharOrientInstalledIMPs = [NSMutableSet set];
    }
    [gAzaharOrientInstalledIMPs addObject:[NSValue valueWithPointer:(const void*)implementation]];
}

static BOOL AzaharMetalIsOurOrientationIMP(IMP implementation) {
    if (implementation == NULL || gAzaharOrientInstalledIMPs == nil) return NO;
    return [gAzaharOrientInstalledIMPs
        containsObject:[NSValue valueWithPointer:(const void*)implementation]];
}

/// Wraps `application:supportedInterfaceOrientationsForWindow:` on `cls` so Azahar Metal
/// sessions can unlock portrait on landscape-only RewindBox without clobbering other bridges.
static BOOL AzaharMetalInstallOrientationOnClass(Class cls) {
    if (cls == Nil) return NO;
    NSString* name = NSStringFromClass(cls);
    if (gAzaharOrientInstalledClasses == nil) {
        gAzaharOrientInstalledClasses = [NSMutableSet set];
    }
    if ([gAzaharOrientInstalledClasses containsObject:name]) return YES;
    SEL selector = AzaharMetalOrientationSelector();
    const char* types = "Q@:@@";
    Method own = NULL;
    unsigned int count = 0;
    Method* methods = class_copyMethodList(cls, &count);
    for (unsigned int i = 0; i < count; ++i) {
        if (method_getName(methods[i]) == selector) {
            own = methods[i];
            break;
        }
    }
    std::free(methods);

    IMP replacement = NULL;
    if (own != NULL) {
        AzaharMetalOrientationIMP original =
            reinterpret_cast<AzaharMetalOrientationIMP>(method_getImplementation(own));
        if (AzaharMetalIsOurOrientationIMP(reinterpret_cast<IMP>(original))) {
            [gAzaharOrientInstalledClasses addObject:name];
            return YES;
        }
        replacement = imp_implementationWithBlock(^UIInterfaceOrientationMask(
            id receiver, UIApplication* application, UIWindow* window) {
            const UIInterfaceOrientationMask game = gAzaharGameOrientationMask;
            if (game != 0) return game;
            return original(receiver, selector, application, window);
        });
        method_setImplementation(own, replacement);
    } else {
        Method inherited = class_getInstanceMethod(cls, selector);
        AzaharMetalOrientationIMP superImpl =
            inherited != NULL
                ? reinterpret_cast<AzaharMetalOrientationIMP>(method_getImplementation(inherited))
                : NULL;
        if (superImpl != NULL &&
            AzaharMetalIsOurOrientationIMP(reinterpret_cast<IMP>(superImpl))) {
            [gAzaharOrientInstalledClasses addObject:name];
            return YES;
        }
        if (inherited != NULL && method_getTypeEncoding(inherited) != NULL) {
            types = method_getTypeEncoding(inherited);
        }
        replacement = imp_implementationWithBlock(^UIInterfaceOrientationMask(
            id receiver, UIApplication* application, UIWindow* window) {
            const UIInterfaceOrientationMask game = gAzaharGameOrientationMask;
            if (game != 0) return game;
            if (superImpl != NULL) return superImpl(receiver, selector, application, window);
            return AzaharMetalInfoPlistMask();
        });
        if (!class_addMethod(cls, selector, replacement, types)) {
            imp_removeBlock(replacement);
            return NO;
        }
    }
    AzaharMetalRememberOrientationIMP(replacement);
    [gAzaharOrientInstalledClasses addObject:name];
    return YES;
}

@interface RBAzaharMetalOrientationLoader : NSObject
@end

@implementation RBAzaharMetalOrientationLoader
+ (void)load {
    Class flutterDelegate = NSClassFromString(@"FlutterAppDelegate");
    if (flutterDelegate != Nil) {
        AzaharMetalInstallOrientationOnClass(flutterDelegate);
    }
}
@end

static void AzaharMetalOrientationInstall(void) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            AzaharMetalOrientationInstall();
        });
        return;
    }
    UIApplication* application = UIApplication.sharedApplication;
    id<UIApplicationDelegate> delegate = application.delegate;
    if (delegate == nil) return;
    Class cls = [(NSObject*)delegate class];
    SEL selector = AzaharMetalOrientationSelector();
    IMP current = class_getMethodImplementation(cls, selector);
    const BOOL answers = [(NSObject*)delegate respondsToSelector:selector];
    if (answers && AzaharMetalIsOurOrientationIMP(current)) {
        return;
    }
    if (!AzaharMetalInstallOrientationOnClass(cls)) return;
    gAzaharOrientRetainedDelegate = delegate;
    application.delegate = nil;
    application.delegate = gAzaharOrientRetainedDelegate;
}

static void AzaharMetalRefreshSupportedOrientations(void) {
    if (@available(iOS 16.0, *)) {
        for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow* window in ((UIWindowScene*)scene).windows) {
                UIViewController* root = window.rootViewController;
                if (root == nil) continue;
                [root setNeedsUpdateOfSupportedInterfaceOrientations];
                UIViewController* presented = root.presentedViewController;
                while (presented != nil) {
                    [presented setNeedsUpdateOfSupportedInterfaceOrientations];
                    presented = presented.presentedViewController;
                }
            }
        }
    }
}

static void AzaharMetalOrientationSetGameMask(UIInterfaceOrientationMask mask) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            AzaharMetalOrientationSetGameMask(mask);
        });
        return;
    }
    if (gAzaharGameOrientationMask == mask) return;
    gAzaharGameOrientationMask = mask;
    AzaharMetalRefreshSupportedOrientations();
}

static void AzaharMetalRestoreAppOrientations(UIViewController* _Nullable presenter) {
    AzaharMetalOrientationSetGameMask(0);
    if (@available(iOS 16.0, *)) {
        UIViewController* root = presenter.view.window.rootViewController;
        [root setNeedsUpdateOfSupportedInterfaceOrientations];
        if (presenter != nil && presenter != root) {
            [presenter setNeedsUpdateOfSupportedInterfaceOrientations];
        }
    }
}

// ============================================================================
// Virtual 3DS Touch Overlay (D-Pad, Circle Pad, ABXY, L/R/ZL/ZR, Start/Select)
// ============================================================================

@interface RBAzaharMetalOverlayView : UIView
@property(nonatomic, copy) void (^onButtonMaskChanged)(uint32_t mask);
@property(nonatomic, copy) void (^onCirclePadChanged)(float x, float y);
@property(nonatomic, copy) void (^onMenuPressed)(void);
@property(nonatomic, copy) void (^onPerformanceTogglePressed)(void);
@property(nonatomic, assign) BOOL controlsHidden;
@property(nonatomic, assign) BOOL hudActive;
- (void)releaseAllTouches;
@end

@implementation RBAzaharMetalOverlayView {
    NSMutableArray<UIView*>* _controlViews;
    NSMutableDictionary<NSValue*, NSNumber*>* _buttonMasks;
    UIView* _stickBase;
    UIView* _stickThumb;
    UITouch* _stickTouch;
    uint32_t _touchButtons;
    UIButton* _menuBtn;
    UIButton* _perfBtn;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.backgroundColor = [UIColor clearColor];
    self.multipleTouchEnabled = YES;
    _controlViews = [NSMutableArray array];
    _buttonMasks = [NSMutableDictionary dictionary];

    // Clear floating RewindBox menu button (always visible & tappable even when a gamepad hides touch controls)
    _menuBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    if (@available(iOS 13.0, *)) {
        UIImageSymbolConfiguration* symCfg =
            [UIImageSymbolConfiguration configurationWithPointSize:17
                                                            weight:UIImageSymbolWeightSemibold];
        UIImage* icon = [UIImage systemImageNamed:@"line.3.horizontal" withConfiguration:symCfg];
        [_menuBtn setImage:icon forState:UIControlStateNormal];
    } else {
        [_menuBtn setTitle:@"☰" forState:UIControlStateNormal];
        _menuBtn.titleLabel.font = [UIFont systemFontOfSize:18 weight:UIFontWeightBold];
    }
    _menuBtn.tintColor = [UIColor whiteColor];
    [_menuBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _menuBtn.accessibilityIdentifier = @"azahar-metal-menu-button";
    _menuBtn.accessibilityLabel = @"Menu RewindBox";
    _menuBtn.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.65];
    _menuBtn.layer.cornerRadius = 22;
    _menuBtn.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.35].CGColor;
    _menuBtn.layer.borderWidth = 1.25;
    [_menuBtn addTarget:self action:@selector(menuTap) forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:_menuBtn];

    // Floating 1-tap performance HUD graph toggle button right beside _menuBtn (matches Libretro/Dolphin/RPCS3).
    // Always visible & tappable even when a hardware controller hides touch controls.
    _perfBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    if (@available(iOS 13.0, *)) {
        UIImageSymbolConfiguration* symCfg =
            [UIImageSymbolConfiguration configurationWithPointSize:17
                                                            weight:UIImageSymbolWeightSemibold];
        UIImage* icon = [UIImage systemImageNamed:@"chart.xyaxis.line" withConfiguration:symCfg];
        [_perfBtn setImage:icon forState:UIControlStateNormal];
    } else {
        [_perfBtn setTitle:@"FPS" forState:UIControlStateNormal];
        _perfBtn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
    }
    _perfBtn.accessibilityIdentifier = @"azahar-metal-performance-button";
    _perfBtn.accessibilityLabel = @"Graphique performances";
    _perfBtn.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.65];
    _perfBtn.layer.cornerRadius = 22;
    _perfBtn.layer.borderWidth = 1.25;
    [_perfBtn addTarget:self action:@selector(perfTap) forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:_perfBtn];
    [self updatePerfButtonAppearance];

    // Virtual Circle Pad
    _stickBase = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 110, 110)];
    _stickBase.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.12];
    _stickBase.layer.cornerRadius = 55;
    _stickBase.layer.borderWidth = 1.5;
    _stickBase.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.28].CGColor;
    _stickBase.userInteractionEnabled = NO;
    _stickThumb = [[UIView alloc] initWithFrame:CGRectMake(32, 32, 46, 46)];
    _stickThumb.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.32];
    _stickThumb.layer.cornerRadius = 23;
    [_stickBase addSubview:_stickThumb];
    [self addSubview:_stickBase];
    [_controlViews addObject:_stickBase];

    auto addPad = ^(NSString* title, uint32_t bit, CGFloat radius) {
        UILabel* lbl = [[UILabel alloc] initWithFrame:CGRectZero];
        lbl.text = title;
        lbl.textAlignment = NSTextAlignmentCenter;
        lbl.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.88];
        lbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
        lbl.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.16];
        lbl.layer.cornerRadius = radius;
        lbl.layer.masksToBounds = YES;
        lbl.layer.borderWidth = 1;
        lbl.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.28].CGColor;
        lbl.userInteractionEnabled = NO;
        [self addSubview:lbl];
        [self->_controlViews addObject:lbl];
        self->_buttonMasks[[NSValue valueWithNonretainedObject:lbl]] = @(bit);
    };

    addPad(@"A", NEO_N3DS_BTN_A, 24);
    addPad(@"B", NEO_N3DS_BTN_B, 24);
    addPad(@"X", NEO_N3DS_BTN_X, 24);
    addPad(@"Y", NEO_N3DS_BTN_Y, 24);
    addPad(@"▲", NEO_N3DS_BTN_UP, 14);
    addPad(@"▼", NEO_N3DS_BTN_DOWN, 14);
    addPad(@"◀", NEO_N3DS_BTN_LEFT, 14);
    addPad(@"▶", NEO_N3DS_BTN_RIGHT, 14);
    addPad(@"L", NEO_N3DS_BTN_L, 14);
    addPad(@"R", NEO_N3DS_BTN_R, 14);
    addPad(@"ZL", NEO_N3DS_BTN_ZL, 12);
    addPad(@"ZR", NEO_N3DS_BTN_ZR, 12);
    addPad(@"SEL", NEO_N3DS_BTN_SELECT, 11);
    addPad(@"STA", NEO_N3DS_BTN_START, 11);
    return self;
}

- (void)menuTap {
    if (self.onMenuPressed) self.onMenuPressed();
}

- (void)perfTap {
    if (self.onPerformanceTogglePressed) self.onPerformanceTogglePressed();
}

- (void)updatePerfButtonAppearance {
    const BOOL on = _hudActive;
    UIColor* tint = on ? UIColor.systemGreenColor : [UIColor colorWithWhite:1.0 alpha:0.85];
    _perfBtn.tintColor = tint;
    [_perfBtn setTitleColor:tint forState:UIControlStateNormal];
    _perfBtn.layer.borderColor =
        (on ? [UIColor.systemGreenColor colorWithAlphaComponent:0.65]
            : [[UIColor whiteColor] colorWithAlphaComponent:0.35])
            .CGColor;
    _perfBtn.accessibilityTraits =
        on ? (UIAccessibilityTraitButton | UIAccessibilityTraitSelected)
           : UIAccessibilityTraitButton;
    _perfBtn.accessibilityValue = on ? @"Activé" : @"Désactivé";
}

- (void)setHudActive:(BOOL)hudActive {
    _hudActive = hudActive;
    [self updatePerfButtonAppearance];
}

- (void)setControlsHidden:(BOOL)controlsHidden {
    _controlsHidden = controlsHidden;
    for (UIView* v in _controlViews) {
        v.hidden = controlsHidden;
    }
    if (controlsHidden) {
        [self releaseAllTouches];
    }
}

- (void)releaseAllTouches {
    const BOOL hadStick = (_stickTouch != nil);
    _stickTouch = nil;
    const CGFloat half = _stickBase.bounds.size.width * 0.5;
    _stickThumb.center = CGPointMake(half, half);
    if (hadStick && self.onCirclePadChanged) {
        self.onCirclePadChanged(0.0f, 0.0f);
    }
    if (_touchButtons != 0) {
        _touchButtons = 0;
        if (self.onButtonMaskChanged) self.onButtonMaskChanged(0);
    }
}

- (UIView*)viewForBit:(uint32_t)bit {
    for (NSValue* key in _buttonMasks) {
        if (_buttonMasks[key].unsignedIntValue == bit) {
            return (UIView*)key.nonretainedObjectValue;
        }
    }
    return nil;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    const UIEdgeInsets safe = self.safeAreaInsets;
    const CGFloat w = self.bounds.size.width;
    const CGFloat h = self.bounds.size.height;
    const BOOL landscape = (w > h);

    const CGFloat topBtnY = landscape ? (safe.top + 8.0) : (safe.top + 6.0);
    _menuBtn.frame = CGRectMake(safe.left + 12.0, topBtnY, 44.0, 44.0);
    _perfBtn.frame = CGRectMake(safe.left + 64.0, topBtnY, 44.0, 44.0);

    if (landscape) {
        const CGFloat baseY = h - safe.bottom - 156.0;
        const CGFloat leftX = safe.left + 20.0;
        const CGFloat rightX = w - safe.right - 20.0;

        _stickBase.frame = CGRectMake(leftX, baseY, 110.0, 110.0);
        _stickBase.layer.cornerRadius = 55.0;
        _stickThumb.bounds = CGRectMake(0.0, 0.0, 46.0, 46.0);
        _stickThumb.layer.cornerRadius = 23.0;
        if (!_stickTouch) {
            _stickThumb.center = CGPointMake(55.0, 55.0);
        }

        // D-Pad beside stick
        const CGFloat dpCx = leftX + 160.0;
        const CGFloat dpCy = baseY + 75.0;
        UIView* dpUp = [self viewForBit:NEO_N3DS_BTN_UP];
        UIView* dpDown = [self viewForBit:NEO_N3DS_BTN_DOWN];
        UIView* dpLeft = [self viewForBit:NEO_N3DS_BTN_LEFT];
        UIView* dpRight = [self viewForBit:NEO_N3DS_BTN_RIGHT];
        dpUp.frame = CGRectMake(dpCx - 16.0, dpCy - 46.0, 32.0, 32.0);
        dpDown.frame = CGRectMake(dpCx - 16.0, dpCy + 14.0, 32.0, 32.0);
        dpLeft.frame = CGRectMake(dpCx - 46.0, dpCy - 16.0, 32.0, 32.0);
        dpRight.frame = CGRectMake(dpCx + 14.0, dpCy - 16.0, 32.0, 32.0);
        dpUp.layer.cornerRadius = dpDown.layer.cornerRadius =
            dpLeft.layer.cornerRadius = dpRight.layer.cornerRadius = 14.0;

        // ABXY diamond on right
        const CGFloat abCx = rightX - 64.0;
        const CGFloat abCy = baseY + 55.0;
        UIView* btnA = [self viewForBit:NEO_N3DS_BTN_A];
        UIView* btnB = [self viewForBit:NEO_N3DS_BTN_B];
        UIView* btnX = [self viewForBit:NEO_N3DS_BTN_X];
        UIView* btnY = [self viewForBit:NEO_N3DS_BTN_Y];
        btnA.frame = CGRectMake(abCx + 24.0, abCy - 24.0, 48.0, 48.0);
        btnB.frame = CGRectMake(abCx - 24.0, abCy + 24.0, 48.0, 48.0);
        btnX.frame = CGRectMake(abCx - 24.0, abCy - 72.0, 48.0, 48.0);
        btnY.frame = CGRectMake(abCx - 72.0, abCy - 24.0, 48.0, 48.0);
        btnA.layer.cornerRadius = btnB.layer.cornerRadius =
            btnX.layer.cornerRadius = btnY.layer.cornerRadius = 24.0;

        // Shoulders top (below the 44x44 menu & performance buttons)
        const CGFloat shY = safe.top + 60.0;
        [self viewForBit:NEO_N3DS_BTN_L].frame = CGRectMake(leftX, shY, 64.0, 32.0);
        [self viewForBit:NEO_N3DS_BTN_ZL].frame = CGRectMake(leftX + 72.0, shY, 48.0, 28.0);
        [self viewForBit:NEO_N3DS_BTN_R].frame = CGRectMake(rightX - 64.0, shY, 64.0, 32.0);
        [self viewForBit:NEO_N3DS_BTN_ZR].frame = CGRectMake(rightX - 120.0, shY, 48.0, 28.0);

        // Select & Start bottom center
        const CGFloat ssY = h - safe.bottom - 34.0;
        [self viewForBit:NEO_N3DS_BTN_SELECT].frame = CGRectMake(w * 0.5 - 64.0, ssY, 54.0, 24.0);
        [self viewForBit:NEO_N3DS_BTN_START].frame = CGRectMake(w * 0.5 + 10.0, ssY, 54.0, 24.0);
    } else {
        // Portrait handheld deck below both stacked 3DS screens (never covering the top screen)
        const CGFloat leftX = safe.left + 14.0;
        const CGFloat rightX = w - safe.right - 14.0;
        const CGFloat ssY = h - safe.bottom - 28.0;
        const CGFloat deckCy = ssY - 68.0;

        const CGFloat stickSize = 96.0;
        const CGFloat stickHalf = stickSize * 0.5;
        _stickBase.frame = CGRectMake(leftX, deckCy - stickHalf, stickSize, stickSize);
        _stickBase.layer.cornerRadius = stickHalf;
        _stickThumb.bounds = CGRectMake(0.0, 0.0, 40.0, 40.0);
        _stickThumb.layer.cornerRadius = 20.0;
        if (!_stickTouch) {
            _stickThumb.center = CGPointMake(stickHalf, stickHalf);
        }

        // Compact D-Pad beside stick with clear horizontal gap before ABXY
        const CGFloat dpSize = 28.0;
        const CGFloat dpHalf = dpSize * 0.5;
        const CGFloat dpCx = leftX + stickSize + 48.0;
        const CGFloat dpCy = deckCy;
        UIView* dpUp = [self viewForBit:NEO_N3DS_BTN_UP];
        UIView* dpDown = [self viewForBit:NEO_N3DS_BTN_DOWN];
        UIView* dpLeft = [self viewForBit:NEO_N3DS_BTN_LEFT];
        UIView* dpRight = [self viewForBit:NEO_N3DS_BTN_RIGHT];
        dpUp.frame = CGRectMake(dpCx - dpHalf, dpCy - dpHalf - 27.0, dpSize, dpSize);
        dpDown.frame = CGRectMake(dpCx - dpHalf, dpCy - dpHalf + 27.0, dpSize, dpSize);
        dpLeft.frame = CGRectMake(dpCx - dpHalf - 27.0, dpCy - dpHalf, dpSize, dpSize);
        dpRight.frame = CGRectMake(dpCx - dpHalf + 27.0, dpCy - dpHalf, dpSize, dpSize);
        dpUp.layer.cornerRadius = dpDown.layer.cornerRadius =
            dpLeft.layer.cornerRadius = dpRight.layer.cornerRadius = 12.0;

        // ABXY diamond on right of portrait deck
        const CGFloat abSize = 40.0;
        const CGFloat abHalf = abSize * 0.5;
        const CGFloat abStep = 38.0;
        const CGFloat abCx = rightX - 60.0;
        const CGFloat abCy = deckCy;
        UIView* btnA = [self viewForBit:NEO_N3DS_BTN_A];
        UIView* btnB = [self viewForBit:NEO_N3DS_BTN_B];
        UIView* btnX = [self viewForBit:NEO_N3DS_BTN_X];
        UIView* btnY = [self viewForBit:NEO_N3DS_BTN_Y];
        btnA.frame = CGRectMake(abCx + abStep - abHalf, abCy - abHalf, abSize, abSize);
        btnB.frame = CGRectMake(abCx - abHalf, abCy + abStep - abHalf, abSize, abSize);
        btnX.frame = CGRectMake(abCx - abHalf, abCy - abStep - abHalf, abSize, abSize);
        btnY.frame = CGRectMake(abCx - abStep - abHalf, abCy - abHalf, abSize, abSize);
        btnA.layer.cornerRadius = btnB.layer.cornerRadius =
            btnX.layer.cornerRadius = btnY.layer.cornerRadius = abHalf;

        // Shoulders directly above the portrait control deck (below the 3DS screens)
        const CGFloat shY = deckCy - 96.0;
        [self viewForBit:NEO_N3DS_BTN_L].frame = CGRectMake(leftX, shY, 60.0, 28.0);
        [self viewForBit:NEO_N3DS_BTN_ZL].frame = CGRectMake(leftX + 66.0, shY + 1.0, 44.0, 26.0);
        [self viewForBit:NEO_N3DS_BTN_R].frame = CGRectMake(rightX - 60.0, shY, 60.0, 28.0);
        [self viewForBit:NEO_N3DS_BTN_ZR].frame = CGRectMake(rightX - 110.0, shY + 1.0, 44.0, 26.0);

        // Select & Start bottom center
        [self viewForBit:NEO_N3DS_BTN_SELECT].frame = CGRectMake(w * 0.5 - 60.0, ssY, 54.0, 24.0);
        [self viewForBit:NEO_N3DS_BTN_START].frame = CGRectMake(w * 0.5 + 6.0, ssY, 54.0, 24.0);
    }
}

// Pass through any touch NOT landing on a control so the underlying 3DS bottom screen receives it!
- (UIView*)hitTest:(CGPoint)point withEvent:(UIEvent*)event {
    if (CGRectContainsPoint(CGRectInset(_menuBtn.frame, -6, -6), point)) {
        return _menuBtn;
    }
    if (CGRectContainsPoint(CGRectInset(_perfBtn.frame, -6, -6), point)) {
        return _perfBtn;
    }
    if (self.controlsHidden) return nil;
    if (CGRectContainsPoint(CGRectInset(_stickBase.frame, -14, -14), point)) {
        return self;
    }
    for (NSValue* key in _buttonMasks) {
        UIView* v = (UIView*)key.nonretainedObjectValue;
        if (!v.hidden && CGRectContainsPoint(CGRectInset(v.frame, -8, -8), point)) {
            return self;
        }
    }
    return nil;
}

- (void)recomputeTouches:(NSSet<UITouch*>*)allTouches {
    uint32_t mask = 0;
    BOOL stickActive = NO;
    const CGFloat stickHalf = _stickBase.bounds.size.width * 0.5;
    const CGFloat stickRadius = std::max<CGFloat>(24.0, stickHalf - 13.0);
    for (UITouch* t in allTouches) {
        if (t.phase == UITouchPhaseEnded || t.phase == UITouchPhaseCancelled) {
            if (t == _stickTouch) _stickTouch = nil;
            continue;
        }
        const CGPoint pt = [t locationInView:self];
        if (t == _stickTouch ||
            (!_stickTouch && CGRectContainsPoint(CGRectInset(_stickBase.frame, -14, -14), pt))) {
            _stickTouch = t;
            stickActive = YES;
            const CGPoint c = _stickBase.center;
            CGFloat dx = pt.x - c.x;
            CGFloat dy = pt.y - c.y;
            const CGFloat dist = std::hypot(dx, dy);
            if (dist > stickRadius) {
                dx = dx * (stickRadius / dist);
                dy = dy * (stickRadius / dist);
            }
            _stickThumb.center = CGPointMake(stickHalf + dx, stickHalf + dy);
            if (self.onCirclePadChanged) {
                self.onCirclePadChanged(static_cast<float>(dx / stickRadius),
                                        static_cast<float>(-dy / stickRadius));
            }
            continue;
        }
        for (NSValue* key in _buttonMasks) {
            UIView* v = (UIView*)key.nonretainedObjectValue;
            if (!v.hidden && CGRectContainsPoint(CGRectInset(v.frame, -8, -8), pt)) {
                mask |= _buttonMasks[key].unsignedIntValue;
            }
        }
    }
    if (!stickActive) {
        _stickThumb.center = CGPointMake(stickHalf, stickHalf);
        if (self.onCirclePadChanged) self.onCirclePadChanged(0.0f, 0.0f);
    }
    if (mask != _touchButtons) {
        _touchButtons = mask;
        if (self.onButtonMaskChanged) self.onButtonMaskChanged(mask);
    }
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    [self recomputeTouches:event.allTouches];
}
- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    [self recomputeTouches:event.allTouches];
}
- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    [self recomputeTouches:event.allTouches];
}
- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    [self recomputeTouches:event.allTouches];
}

@end

// ============================================================================
// Controller-Friendly Native In-Game Pause Menu (Azahar Metal)
// ============================================================================

@interface RBAzaharMetalMenuRow : NSObject
@property(nonatomic, copy) NSString* title;
@property(nonatomic, copy, nullable) NSString* detail;
@property(nonatomic, assign) BOOL destructive;
@property(nonatomic, assign) BOOL checked;
@property(nonatomic, assign) BOOL disabled;
@property(nonatomic, copy) void (^handler)(void);
+ (instancetype)rowWithTitle:(NSString*)title
                      detail:(nullable NSString*)detail
                 destructive:(BOOL)destructive
                     handler:(void (^)(void))handler;
@end

@implementation RBAzaharMetalMenuRow
+ (instancetype)rowWithTitle:(NSString*)title
                      detail:(nullable NSString*)detail
                 destructive:(BOOL)destructive
                     handler:(void (^)(void))handler {
    RBAzaharMetalMenuRow* r = [[RBAzaharMetalMenuRow alloc] init];
    r.title = title;
    r.detail = detail;
    r.destructive = destructive;
    r.handler = handler;
    return r;
}
@end

@interface RBAzaharMetalMenuViewController : UITableViewController
@property(nonatomic, copy) NSArray<NSDictionary*>* sections;
@property(nonatomic, copy) void (^onResume)(void);
@property(nonatomic, copy) void (^onQuit)(void);
- (void)selectInitialRowIfNeeded;
- (void)moveSelectionBy:(NSInteger)delta;
- (void)activateSelection;
@end

@implementation RBAzaharMetalMenuViewController {
    NSIndexPath* _selectedPath;
}

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    if (self.title.length == 0) {
        self.title = @"Azahar Metal";
    }
    if (self.navigationController == nil || self.navigationController.viewControllers.count <= 1) {
        self.navigationItem.leftBarButtonItem =
            [[UIBarButtonItem alloc] initWithTitle:@"Quitter"
                                             style:UIBarButtonItemStylePlain
                                            target:self
                                            action:@selector(quitTapped)];
        self.navigationItem.leftBarButtonItem.tintColor = UIColor.systemRedColor;
    }
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"Reprendre"
                                         style:UIBarButtonItemStyleDone
                                        target:self
                                        action:@selector(resumeTapped)];
    self.tableView.backgroundColor = [UIColor colorWithRed:0.08 green:0.08 blue:0.10 alpha:1.0];
    self.tableView.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.12];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self selectInitialRowIfNeeded];
}

- (void)quitTapped {
    if (self.onQuit) self.onQuit();
}

- (void)resumeTapped {
    if (self.onResume) self.onResume();
}

- (NSArray<NSIndexPath*>*)allIndexPaths {
    NSMutableArray<NSIndexPath*>* list = [NSMutableArray array];
    for (NSInteger s = 0; s < (NSInteger)self.sections.count; ++s) {
        NSArray* rows = self.sections[(NSUInteger)s][@"rows"];
        for (NSInteger r = 0; r < (NSInteger)rows.count; ++r) {
            [list addObject:[NSIndexPath indexPathForRow:r inSection:s]];
        }
    }
    return list;
}

- (void)selectInitialRowIfNeeded {
    NSArray<NSIndexPath*>* all = [self allIndexPaths];
    if (all.count == 0) return;
    if (!_selectedPath || [all indexOfObject:_selectedPath] == NSNotFound) {
        _selectedPath = all[0];
    }
    [self.tableView selectRowAtIndexPath:_selectedPath
                                animated:NO
                          scrollPosition:UITableViewScrollPositionNone];
}

- (void)moveSelectionBy:(NSInteger)delta {
    NSArray<NSIndexPath*>* all = [self allIndexPaths];
    if (all.count == 0) return;
    NSInteger idx = 0;
    if (_selectedPath) {
        NSUInteger found = [all indexOfObject:_selectedPath];
        if (found != NSNotFound) {
            idx = ((NSInteger)found + delta + (NSInteger)all.count) % (NSInteger)all.count;
        }
    }
    _selectedPath = all[(NSUInteger)idx];
    [self.tableView selectRowAtIndexPath:_selectedPath
                                animated:YES
                          scrollPosition:UITableViewScrollPositionMiddle];
}

- (void)activateSelection {
    NSIndexPath* path = _selectedPath ?: self.tableView.indexPathForSelectedRow;
    if (!path) {
        NSArray<NSIndexPath*>* all = [self allIndexPaths];
        if (all.count == 0) return;
        path = all[0];
    }
    [self tableView:self.tableView didSelectRowAtIndexPath:path];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView*)tableView {
    (void)tableView;
    return (NSInteger)self.sections.count;
}

- (NSInteger)tableView:(UITableView*)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    NSArray* rows = self.sections[(NSUInteger)section][@"rows"];
    return (NSInteger)rows.count;
}

- (NSString*)tableView:(UITableView*)tableView titleForHeaderInSection:(NSInteger)section {
    (void)tableView;
    return self.sections[(NSUInteger)section][@"title"];
}

- (UITableViewCell*)tableView:(UITableView*)tableView cellForRowAtIndexPath:(NSIndexPath*)indexPath {
    static NSString* const kCellId = @"AMMenuCell";
    UITableViewCell* cell = [tableView dequeueReusableCellWithIdentifier:kCellId];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1
                                      reuseIdentifier:kCellId];
        cell.backgroundColor = [UIColor colorWithRed:0.14 green:0.14 blue:0.17 alpha:1.0];
        UIView* selBg = [[UIView alloc] init];
        selBg.backgroundColor = [UIColor colorWithRed:0.25 green:0.45 blue:0.85 alpha:0.38];
        cell.selectedBackgroundView = selBg;
    }
    NSArray<RBAzaharMetalMenuRow*>* rows = self.sections[(NSUInteger)indexPath.section][@"rows"];
    RBAzaharMetalMenuRow* row = rows[(NSUInteger)indexPath.row];
    cell.textLabel.text = row.title;
    cell.textLabel.textColor = row.disabled
                                   ? [UIColor colorWithWhite:0.46 alpha:1.0]
                                   : (row.destructive ? UIColor.systemRedColor : UIColor.whiteColor);
    cell.textLabel.font = row.destructive
                              ? [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold]
                              : [UIFont systemFontOfSize:16 weight:UIFontWeightRegular];
    cell.detailTextLabel.text = row.detail ?: @"";
    cell.detailTextLabel.textColor = row.disabled
                                         ? [UIColor colorWithWhite:0.42 alpha:1.0]
                                         : [UIColor colorWithWhite:0.72 alpha:1.0];
    cell.accessoryType =
        (row.checked && !row.disabled) ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    cell.selectionStyle = row.disabled ? UITableViewCellSelectionStyleNone : UITableViewCellSelectionStyleDefault;
    cell.userInteractionEnabled = !row.disabled;
    if (row.disabled) {
        cell.accessibilityTraits |= UIAccessibilityTraitNotEnabled;
    } else {
        cell.accessibilityTraits &= ~UIAccessibilityTraitNotEnabled;
    }
    return cell;
}

- (BOOL)tableView:(UITableView*)tableView shouldHighlightRowAtIndexPath:(NSIndexPath*)indexPath {
    (void)tableView;
    NSArray<RBAzaharMetalMenuRow*>* rows = self.sections[(NSUInteger)indexPath.section][@"rows"];
    return !rows[(NSUInteger)indexPath.row].disabled;
}

- (void)tableView:(UITableView*)tableView didSelectRowAtIndexPath:(NSIndexPath*)indexPath {
    _selectedPath = indexPath;
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSArray<RBAzaharMetalMenuRow*>* rows = self.sections[(NSUInteger)indexPath.section][@"rows"];
    RBAzaharMetalMenuRow* row = rows[(NSUInteger)indexPath.row];
    if (row.disabled) return;
    if (row.handler) row.handler();
}

- (BOOL)shouldAutorotate {
    return YES;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskAllButUpsideDown;
}

@end

@interface RBAzaharMetalMenuNavigationController : UINavigationController
@end

@implementation RBAzaharMetalMenuNavigationController

- (BOOL)shouldAutorotate {
    return YES;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskAllButUpsideDown;
}

@end

// ============================================================================
// Live Metal Performance Graph HUD (shared RBPerformanceHudView adapter)
// ============================================================================

static void AzaharMetalEnsureMetalFXLoaded() {
    static std::once_flag once;
    std::call_once(once, [] {
        dlopen("/System/Library/Frameworks/MetalFX.framework/MetalFX", RTLD_LAZY | RTLD_LOCAL);
    });
}

static BOOL AzaharMetalDeviceSupportsMetal4(id<MTLDevice> dev) {
    if (!dev) return NO;
#if defined(__IPHONE_26_0) && (__IPHONE_OS_VERSION_MAX_ALLOWED >= __IPHONE_26_0)
    if (@available(iOS 26.0, *)) {
        return [dev supportsFamily:MTLGPUFamilyMetal4] &&
               [dev respondsToSelector:@selector(newMTL4CommandQueue)];
    }
#endif
    return NO;
}

static BOOL AzaharMetalDeviceSupportsSpatial(id<MTLDevice> dev) {
    if (!dev) return NO;
    AzaharMetalEnsureMetalFXLoaded();
    Class cls = NSClassFromString(@"MTLFXSpatialScalerDescriptor");
    if (cls && [cls respondsToSelector:@selector(supportsDevice:)]) {
        return reinterpret_cast<BOOL (*)(id, SEL, id)>(objc_msgSend)(
                   cls, @selector(supportsDevice:), dev) != NO;
    }
    return NO;
}

static BOOL AzaharMetalDeviceSupportsFI(id<MTLDevice> dev) {
    if (!dev) return NO;
    AzaharMetalEnsureMetalFXLoaded();
    if (@available(iOS 26.0, *)) {
        Class cls = NSClassFromString(@"MTLFXFrameInterpolatorDescriptor");
        if (cls && [cls respondsToSelector:@selector(supportsDevice:)]) {
            return reinterpret_cast<BOOL (*)(id, SEL, id)>(objc_msgSend)(
                       cls, @selector(supportsDevice:), dev) != NO;
        }
    }
    return NO;
}

static RBPerformanceHudSnapshot* AzaharMetalMakeHudSnapshot(const NeoAzaharMetalStats* stats,
                                                            double displayRefreshHz) {
    RBPerformanceHudSnapshot* snap = [[RBPerformanceHudSnapshot alloc] init];
    snap.engineName = @"Azahar Metal";
    const BOOL fiActive = (stats->flags & NEO_N3DS_STAT_FI_ACTIVE) != 0;
    const BOOL mfxActive = (stats->flags & NEO_N3DS_STAT_METALFX_SPATIAL_ACTIVE) != 0;
    const BOOL hasExtStats =
        stats->size >= offsetof(NeoAzaharMetalStats, jit_shader_blocks) +
                           sizeof(stats->jit_shader_blocks);
    const double baseFps =
        (hasExtStats && std::isfinite(stats->system_fps) && stats->system_fps > 0.0)
            ? stats->system_fps
            : std::max(0.0, stats->native_fps);
    const double presFps =
        (hasExtStats && std::isfinite(stats->presented_fps) && stats->presented_fps > 0.0)
            ? stats->presented_fps
            : 0.0;
    if (fiActive && std::isfinite(stats->native_fps) && stats->native_fps > 1.0 &&
        presFps > stats->native_fps + 1.0) {
        snap.fps = stats->native_fps;
        snap.presentedFps = presFps;
    } else {
        snap.fps = baseFps;
        if (fiActive && presFps > baseFps + 1.0) {
            snap.presentedFps = presFps;
        }
    }
    snap.targetFps = 60.0;
    snap.displayRefreshHz = (displayRefreshHz > 1.0) ? displayRefreshHz : 60.0;
    snap.speedPercent = std::max(0.0, stats->emu_speed_pct);
    NSMutableString* res = [NSMutableString stringWithFormat:@"%u×", stats->resolution_scale ?: 1u];
    if (mfxActive) [res appendString:@" MFX"];
    if (fiActive) [res appendString:@" FI"];
    snap.resolutionText = res;
    snap.cpuModeText = (stats->flags & NEO_N3DS_STAT_DYNARMIC_ACTIVE)
                           ? @"JIT"
                           : ((stats->flags & NEO_N3DS_STAT_FASTINTERP_ACTIVE) ? @"FI" : @"INT");
    snap.graphicsApiText = (stats->flags & NEO_N3DS_STAT_METAL4_ACTIVE) ? @"M4" : @"M3";
    snap.gpuMs = stats->gpu_ms;
    snap.p99Ms = stats->frame_p99_ms;
    if (stats->ram_mb > 0.0) {
        snap.ramMb = stats->ram_mb;
        snap.thermalState = std::clamp<int32_t>(stats->thermal_state, 0, 3);
    }
    return snap;
}

// ============================================================================
// Full-Screen Native Metal Session View Controller
// ============================================================================

@interface RBAzaharMetalSessionViewController
    : UIViewController <UIAdaptivePresentationControllerDelegate>
@property(nonatomic, copy) void (^onSessionEnded)(NSString* reason);
@property(nonatomic, copy, nullable) void (^onSettingsChanged)(NSDictionary<NSString*, id>* payload);
@property(nonatomic, copy, nullable) NSString* romPath;
@property(nonatomic, copy, nullable) NSString* romTitle;
@property(nonatomic, copy, nullable) NSString* verifiedTitleId;
@property(nonatomic, copy, nullable) NSString* verifiedProductCode;
@property(nonatomic, copy, nullable) NSString* verifiedTitleSource;
@property(nonatomic, copy, nullable) NSString* statesDir;
@property(nonatomic, assign) uint32_t resolutionScale;
@property(nonatomic, assign) uint32_t layoutMode;
@property(nonatomic, assign) BOOL swapScreens;
@property(nonatomic, assign) BOOL showHud;
@property(nonatomic, assign) BOOL metalfxSpatial;
@property(nonatomic, assign) BOOL metalfxSpatialSupported;
@property(nonatomic, assign) uint32_t frameInterpMode;
@property(nonatomic, assign) uint32_t frameInterpTargetHz;
@property(nonatomic, assign) BOOL metalfxFiSupported;
- (instancetype)initWithCoreAPI:(const NeoAzaharMetalAPI*)api renderView:(UIView*)renderView;
- (void)activateSessionInput;
- (void)restoreGameControllersAndCleanup;
- (void)restoreOrientationWithPresenter:(nullable UIViewController*)presenter;
- (void)notifyCoreEvent:(NSString*)name detail:(NSString*)detail;
- (void)markClosed;
@end

@implementation RBAzaharMetalSessionViewController {
    const NeoAzaharMetalAPI* _api;
    UIView* _renderView;
    RBAzaharMetalOverlayView* _overlayView;
    RBPerformanceHudView* _perfOverlay;
    UILabel* _toastLabel;
    NSTimer* _hudTimer;
    CADisplayLink* _proMotionLink;
    double _observedDisplayHz;
    std::atomic<uint32_t> _touchButtons;
    std::atomic<uint32_t> _gamepadButtons;
    std::atomic<float> _touchCircleX;
    std::atomic<float> _touchCircleY;
    std::atomic<float> _padCircleX;
    std::atomic<float> _padCircleY;
    std::atomic<bool> _closed;
    BOOL _inputActivated;
    BOOL _orientationRestored;
    std::atomic<bool> _menuOpen;
    BOOL _appBackgroundPaused;
    BOOL _touchControlsForceShown;
    BOOL _stateOpInFlight;
    uint32_t _selectedSaveSlot;
    BOOL _menuChordHeld;
    UINavigationController* _menuNav;
    RBAzaharMetalMenuViewController* _menuVC;
    NSMapTable<GCController*, id>* _savedExtendedHandlers;
    UIWindow* _externalWindow;
    CAMetalLayer* _externalLayer;
    uint64_t _liveTelemetryGen;
    NSUInteger _liveTelemetryTick;
    BOOL _hingeLayoutActive;
    uint32_t _hingeAppliedLayoutMode;
}

- (instancetype)initWithCoreAPI:(const NeoAzaharMetalAPI*)api renderView:(UIView*)renderView {
    self = [super initWithNibName:nil bundle:nil];
    if (!self) return nil;
    _api = api;
    _renderView = renderView;
    _touchButtons.store(0, std::memory_order_relaxed);
    _gamepadButtons.store(0, std::memory_order_relaxed);
    _touchCircleX.store(0.0f, std::memory_order_relaxed);
    _touchCircleY.store(0.0f, std::memory_order_relaxed);
    _padCircleX.store(0.0f, std::memory_order_relaxed);
    _padCircleY.store(0.0f, std::memory_order_relaxed);
    _closed.store(false, std::memory_order_relaxed);
    _menuOpen.store(false, std::memory_order_relaxed);
    _selectedSaveSlot = 1;
    _savedExtendedHandlers = [NSMapTable weakToStrongObjectsMapTable];
    self.modalPresentationStyle = UIModalPresentationFullScreen;
    return self;
}

- (void)dealloc {
    [self restoreGameControllersAndCleanup];
    if (!_orientationRestored) {
        _orientationRestored = YES;
        AzaharMetalOrientationSetGameMask(0);
    }
}

- (void)restoreOrientationWithPresenter:(nullable UIViewController*)presenter {
    if (_orientationRestored) return;
    _orientationRestored = YES;
    AzaharMetalRestoreAppOrientations(presenter);
}

- (BOOL)prefersStatusBarHidden {
    return YES;
}
- (BOOL)prefersHomeIndicatorAutoHidden {
    return YES;
}
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures {
    return UIRectEdgeAll;
}
- (BOOL)shouldAutorotate {
    return YES;
}
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskAllButUpsideDown;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    self.view.multipleTouchEnabled = YES;

    _renderView.frame = self.view.bounds;
    _renderView.autoresizingMask = UIViewAutoresizingNone;
    [self.view addSubview:_renderView];

    _overlayView = [[RBAzaharMetalOverlayView alloc] initWithFrame:self.view.bounds];
    _overlayView.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _overlayView.hudActive = self.showHud;
    __weak __typeof__(self) weakSelf = self;
    _overlayView.onButtonMaskChanged = ^(uint32_t mask) {
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s || s->_closed.load(std::memory_order_acquire) ||
            s->_menuOpen.load(std::memory_order_acquire))
            return;
        s->_touchButtons.store(mask, std::memory_order_relaxed);
        s->_api->set_buttons(mask | s->_gamepadButtons.load(std::memory_order_relaxed));
    };
    _overlayView.onCirclePadChanged = ^(float x, float y) {
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s || s->_closed.load(std::memory_order_acquire) ||
            s->_menuOpen.load(std::memory_order_acquire))
            return;
        s->_touchCircleX.store(x, std::memory_order_relaxed);
        s->_touchCircleY.store(y, std::memory_order_relaxed);
        s->_api->set_circle_pad(
            std::clamp(x + s->_padCircleX.load(std::memory_order_relaxed), -1.0f, 1.0f),
            std::clamp(y + s->_padCircleY.load(std::memory_order_relaxed), -1.0f, 1.0f));
    };
    _overlayView.onMenuPressed = ^{
        [weakSelf presentQuickMenu];
    };
    _overlayView.onPerformanceTogglePressed = ^{
        [weakSelf togglePerformanceHud];
    };
    [self.view addSubview:_overlayView];

    _perfOverlay = [[RBPerformanceHudView alloc] initWithFrame:CGRectZero];
    _perfOverlay.engineName = @"Azahar Metal";
    _perfOverlay.accessibilityIdentifier = @"azahar-metal-perf-overlay";
    _perfOverlay.hidden = !self.showHud;
    [self.view addSubview:_perfOverlay];

    _toastLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _toastLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    _toastLabel.textColor = [UIColor whiteColor];
    _toastLabel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.82];
    _toastLabel.layer.cornerRadius = 10.0;
    _toastLabel.layer.masksToBounds = YES;
    _toastLabel.textAlignment = NSTextAlignmentCenter;
    _toastLabel.userInteractionEnabled = NO;
    _toastLabel.alpha = 0.0;
    [self.view addSubview:_toastLabel];

    if ([self stateModificationDateForSlot:1] == nil &&
        [self stateModificationDateForSlot:0] != nil) {
        _selectedSaveSlot = 0;
    }

    // Hide virtual controls immediately when a hardware controller is already present,
    // without touching GCController.valueChangedHandler until Core_Boot succeeds.
    _overlayView.controlsHidden = ([GCController controllers].count > 0);
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    // Allow an iPhone already held upright to rotate into portrait immediately.
    if (@available(iOS 16.0, *)) {
        [self setNeedsUpdateOfSupportedInterfaceOrientations];
        UIViewController* root = self.view.window.rootViewController;
        if (root != nil && root != self) {
            [root setNeedsUpdateOfSupportedInterfaceOrientations];
        }
    }
    [self.view setNeedsLayout];
}

- (void)viewSafeAreaInsetsDidChange {
    [super viewSafeAreaInsetsDidChange];
    [self.view setNeedsLayout];
}

- (void)viewWillTransitionToSize:(CGSize)size
       withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    [_overlayView releaseAllTouches];
    if (!_closed.load(std::memory_order_acquire) && _api && _api->set_touch_view_point) {
        _api->set_touch_view_point(0, 0, 1, 1, 0);
    }
    __weak __typeof__(self) weakSelf = self;
    [coordinator animateAlongsideTransition:nil
                                 completion:^(__unused id<UIViewControllerTransitionCoordinatorContext> ctx) {
                                     __strong __typeof__(weakSelf) s = weakSelf;
                                     if (!s) return;
                                     [s.view setNeedsLayout];
                                     [s.view layoutIfNeeded];
                                     [s updateDisplayRefreshRate];
                                 }];
}

- (void)persistDisplaySettings {
    NSUserDefaults* defaults = NSUserDefaults.standardUserDefaults;
    [defaults setBool:self.showHud forKey:@"flutter.n3ds_metal_show_hud_v1"];
    [defaults setInteger:(NSInteger)self.resolutionScale
                  forKey:@"flutter.n3ds_metal_resolution_scale_v1"];
    [defaults setInteger:(NSInteger)self.layoutMode forKey:@"flutter.n3ds_metal_layout_mode_v1"];
    [defaults setBool:self.swapScreens forKey:@"flutter.n3ds_metal_swap_screens_v1"];
    [defaults setBool:self.metalfxSpatial forKey:@"flutter.n3ds_metal_metalfx_spatial_v1"];
    [defaults setInteger:(NSInteger)self.frameInterpMode forKey:@"flutter.n3ds_metal_fi_mode_v1"];
    [defaults setInteger:(NSInteger)self.frameInterpTargetHz
                  forKey:@"flutter.n3ds_metal_fi_target_hz_v1"];
    if (self.onSettingsChanged) {
        self.onSettingsChanged(@{
            @"event" : @"settingsChanged",
            @"showHud" : @(self.showHud),
            @"resolutionScale" : @(self.resolutionScale),
            @"layoutMode" : @(self.layoutMode),
            @"swapScreens" : @(self.swapScreens),
            @"metalfxSpatial" : @(self.metalfxSpatial),
            @"frameInterpMode" : @(self.frameInterpMode),
            @"frameInterpTargetHz" : @(self.frameInterpTargetHz),
        });
    }
}

- (void)setPerformanceHudVisible:(BOOL)visible persist:(BOOL)persist {
    self.showHud = visible;
    _perfOverlay.hidden = !visible;
    _overlayView.hudActive = visible;
    if (visible) {
        [self refreshHud];
    }
    if (persist) {
        [self persistDisplaySettings];
    }
    if (_menuOpen.load(std::memory_order_acquire)) {
        [self reloadMenuData];
    }
}

- (void)togglePerformanceHud {
    if (_closed.load(std::memory_order_acquire) || _menuOpen.load(std::memory_order_acquire))
        return;
    [self setPerformanceHudVisible:!self.showHud persist:YES];
}

- (void)activateSessionInput {
    if (_closed.load(std::memory_order_acquire) || _inputActivated) return;
    _inputActivated = YES;
    [self bindGameControllers];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onControllerChanged:)
                                                 name:GCControllerDidConnectNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onControllerChanged:)
                                                 name:GCControllerDidDisconnectNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(onMemoryWarning:)
               name:UIApplicationDidReceiveMemoryWarningNotification
             object:nil];
    [[NSNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(onAppWillResignActive:)
               name:UIApplicationWillResignActiveNotification
             object:nil];
    [[NSNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(onAppDidBecomeActive:)
               name:UIApplicationDidBecomeActiveNotification
             object:nil];
    [[NSNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(onAppDidEnterBackground:)
               name:UIApplicationDidEnterBackgroundNotification
             object:nil];
    [[NSNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(onAppWillTerminate:)
               name:UIApplicationWillTerminateNotification
             object:nil];

    _hudTimer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                 target:self
                                               selector:@selector(refreshHud)
                                               userInfo:nil
                                                repeats:YES];
    [self updateDisplayRefreshRate];
}

- (void)onProMotionTick:(CADisplayLink*)link {
    const CFTimeInterval dt = link.targetTimestamp - link.timestamp;
    if (dt > 0.002 && dt < 0.1) {
        _observedDisplayHz = 1.0 / dt;
    }
}

- (void)updateDisplayRefreshRate {
    if (!NSThread.isMainThread) {
        __weak __typeof__(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf updateDisplayRefreshRate];
        });
        return;
    }
    const NSInteger maxFps = RBFoldableMaxRefreshRateForView(self.isViewLoaded ? self.view : nil);
    const BOOL wantHighHz =
        !_closed.load(std::memory_order_acquire) &&
        !_appBackgroundPaused &&
        !_menuOpen.load(std::memory_order_acquire) &&
        (self.frameInterpMode != NEO_N3DS_FI_OFF) &&
        (self.frameInterpTargetHz >= 100u) &&
        (maxFps >= 100);
    if (wantHighHz) {
        if (!_proMotionLink) {
            _proMotionLink = [CADisplayLink displayLinkWithTarget:self
                                                         selector:@selector(onProMotionTick:)];
            if (@available(iOS 15.0, *)) {
                _proMotionLink.preferredFrameRateRange = CAFrameRateRangeMake(120.0f, 120.0f, 120.0f);
            }
            [_proMotionLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        }
        _proMotionLink.paused = NO;
    } else if (_proMotionLink) {
        [_proMotionLink invalidate];
        _proMotionLink = nil;
        _observedDisplayHz = 0.0;
    }
}

- (void)restoreGameControllersAndCleanup {
    [_hudTimer invalidate];
    _hudTimer = nil;
    [_proMotionLink invalidate];
    _proMotionLink = nil;
    _observedDisplayHz = 0.0;
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    _inputActivated = NO;
    if (_savedExtendedHandlers) {
        NSArray<GCController*>* controllers = [_savedExtendedHandlers.keyEnumerator allObjects];
        for (GCController* ctrl in controllers) {
            id saved = [_savedExtendedHandlers objectForKey:ctrl];
            GCExtendedGamepad* pad = ctrl.extendedGamepad;
            if (pad) {
                if (saved && saved != [NSNull null]) {
                    pad.valueChangedHandler = (GCExtendedGamepadValueChangedHandler)saved;
                } else {
                    pad.valueChangedHandler = nil;
                }
            }
        }
        [_savedExtendedHandlers removeAllObjects];
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    const RBFoldableDisplayLayout fold = RBFoldableLayoutForView(self.view);
    const UIEdgeInsets safe = fold.safeInsets;
    const CGFloat w = fold.viewSize.width;
    const CGFloat h = fold.viewSize.height;
    const BOOL portrait = (h > w);

    // In portrait, Azahar's PortraitTopFullFrameLayout starts top_screen flush at y=0 of the
    // render view. Offset _renderView below the Dynamic Island + 44pt floating buttons bar so
    // neither the notch nor the Menu/Graph buttons clip or cover the top 3DS screen.
    const CGFloat renderTop = portrait ? (safe.top + 54.0) : 0.0;
    const CGRect defaultRenderFrame = CGRectMake(0.0, renderTop, std::max<CGFloat>(1.0, w),
                                                 std::max<CGFloat>(1.0, h - renderTop));
    CGRect renderFrame = defaultRenderFrame;

    // Hinge-aware 3DS dual-screen split on foldable displays (e.g. iPhone Duo):
    // when user layout is DEFAULT and a physical crease is present, center the
    // render view across the crease and switch to side-by-side on a vertical fold
    // (or stacked on a horizontal fold) without overwriting saved user preferences.
    const BOOL canAutoHinge =
        (fold.divisionAxis != RBFoldableDivisionAxisNone) &&
        (self.layoutMode == NEO_N3DS_LAYOUT_DEFAULT);
    if (canAutoHinge) {
        renderFrame = RBFoldableHingeCenteredFrame(fold, portrait ? 54.0 : 0.0, defaultRenderFrame);
        const uint32_t targetLayout =
            (fold.divisionAxis == RBFoldableDivisionAxisVertical)
                ? NEO_N3DS_LAYOUT_SIDE_BY_SIDE
                : NEO_N3DS_LAYOUT_DEFAULT;
        if (!_hingeLayoutActive || _hingeAppliedLayoutMode != targetLayout) {
            _hingeLayoutActive = YES;
            _hingeAppliedLayoutMode = targetLayout;
            if (!_closed.load(std::memory_order_acquire) && _api && _api->set_layout_mode) {
                _api->set_layout_mode(targetLayout, self.swapScreens ? 1 : 0);
            }
        }
    } else if (_hingeLayoutActive) {
        _hingeLayoutActive = NO;
        _hingeAppliedLayoutMode = self.layoutMode;
        if (!_closed.load(std::memory_order_acquire) && _api && _api->set_layout_mode) {
            _api->set_layout_mode(self.layoutMode, self.swapScreens ? 1 : 0);
        }
    }

    if (!CGRectEqualToRect(_renderView.frame, renderFrame)) {
        _renderView.frame = renderFrame;
    }

    const CGRect safeBounds = CGRectMake(safe.left, safe.top,
                                         std::max<CGFloat>(1.0, w - safe.left - safe.right),
                                         std::max<CGFloat>(1.0, h - safe.top - safe.bottom));
    // Position the performance graph HUD card in the top-right safe area clear of _menuBtn & _perfBtn.
    const CGFloat topBtnY = portrait ? (safe.top + 6.0) : (safe.top + 8.0);
    const CGFloat minHudX = safe.left + 116.0;
    const CGFloat maxHudRight = w - safe.right - 12.0;
    const CGFloat availW = std::max<CGFloat>(164.0, maxHudRight - minHudX);
    const CGFloat cardW = std::min<CGFloat>(246.0, availW);
    const CGFloat cardH = portrait ? 96.0 : 102.0;
    CGRect hudFrame = CGRectMake(maxHudRight - cardW, topBtnY, cardW, cardH);
    hudFrame = RBFoldableAvoidRect(hudFrame, fold.divisionRect, safeBounds);
    hudFrame = RBFoldableAvoidRect(hudFrame, fold.occlusionRect, safeBounds);
    _perfOverlay.frame = hudFrame;

    const CGFloat toastW = std::min<CGFloat>(300.0, std::max<CGFloat>(180.0, w - 40.0));
    CGRect toastFrame = CGRectMake((w - toastW) * 0.5, h - safe.bottom - 52.0, toastW, 34.0);
    toastFrame = RBFoldableAvoidRect(toastFrame, fold.divisionRect, safeBounds);
    _toastLabel.frame = toastFrame;

    const CGFloat scale = fold.displayScale;
    const uint32_t pw =
        static_cast<uint32_t>(std::max(1.0, _renderView.bounds.size.width * scale));
    const uint32_t ph =
        static_cast<uint32_t>(std::max(1.0, _renderView.bounds.size.height * scale));
    const uint8_t effectivePortrait =
        (fold.divisionAxis == RBFoldableDivisionAxisHorizontal)
            ? 1
            : ((fold.divisionAxis == RBFoldableDivisionAxisVertical) ? 0 : (portrait ? 1 : 0));
    if (!_closed.load(std::memory_order_acquire) && _api && _api->resize) {
        _api->resize(pw, ph, effectivePortrait);
    }
}

// Direct 3DS bottom-screen touch mapping (for touches not consumed by overlay buttons)
- (void)forwardTouch:(UITouch*)touch pressed:(BOOL)pressed {
    if (_closed.load(std::memory_order_acquire) || _menuOpen.load(std::memory_order_acquire) ||
        !_api || !_api->set_touch_view_point) {
        return;
    }
    if (!pressed || !touch) {
        _api->set_touch_view_point(0, 0, 1, 1, 0);
        return;
    }
    const CGPoint pt = [touch locationInView:_renderView];
    _api->set_touch_view_point(static_cast<float>(pt.x), static_cast<float>(pt.y),
                               static_cast<float>(_renderView.bounds.size.width),
                               static_cast<float>(_renderView.bounds.size.height), 1);
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if (UITouch* t = touches.anyObject) [self forwardTouch:t pressed:YES];
}
- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if (UITouch* t = touches.anyObject) [self forwardTouch:t pressed:YES];
}
- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    [self forwardTouch:touches.anyObject pressed:NO];
}
- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    [self forwardTouch:touches.anyObject pressed:NO];
}

- (void)onControllerChanged:(NSNotification*)note {
    (void)note;
    [self bindGameControllers];
}

- (void)bindGameControllers {
    NSArray<GCController*>* controllers = [GCController controllers];
    _overlayView.controlsHidden = (controllers.count > 0) && !_touchControlsForceShown;
    __weak __typeof__(self) weakSelf = self;
    for (GCController* ctrl in controllers) {
        GCExtendedGamepad* pad = ctrl.extendedGamepad;
        if (!pad) continue;
        if (![_savedExtendedHandlers objectForKey:ctrl]) {
            GCExtendedGamepadValueChangedHandler prev = pad.valueChangedHandler;
            [_savedExtendedHandlers setObject:(prev ? (id)[prev copy] : [NSNull null])
                                       forKey:ctrl];
        }
        pad.valueChangedHandler = ^(GCExtendedGamepad* gp, GCControllerElement* el) {
            (void)el;
            __strong __typeof__(weakSelf) s = weakSelf;
            if (!s || s->_closed.load(std::memory_order_acquire)) return;

            // User-configured RewindBox menu shortcut (default: Home or Select+Start)
            const BOOL menuChord = RBMenuGamepadShortcutMatchesPad(gp);
            const BOOL menuEdge = menuChord && !s->_menuChordHeld;
            s->_menuChordHeld = menuChord;

            if (menuEdge) {
                s->_gamepadButtons.store(0, std::memory_order_relaxed);
                s->_padCircleX.store(0.0f, std::memory_order_relaxed);
                s->_padCircleY.store(0.0f, std::memory_order_relaxed);
                s->_api->set_buttons(s->_touchButtons.load(std::memory_order_relaxed));
                s->_api->set_circle_pad(s->_touchCircleX.load(std::memory_order_relaxed),
                                        s->_touchCircleY.load(std::memory_order_relaxed));
                s->_api->set_c_stick(0.0f, 0.0f);
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (s->_closed.load(std::memory_order_acquire)) return;
                    if (s->_menuOpen.load(std::memory_order_acquire)) {
                        [s closeQuickMenuAndResume];
                    } else {
                        [s presentQuickMenu];
                    }
                });
                return;
            }

            if (s->_menuOpen.load(std::memory_order_acquire)) {
                return;
            }

            uint32_t m = 0;
            // Nintendo layout: East=A, South=B, North=X, West=Y
            if (gp.buttonB.isPressed) m |= NEO_N3DS_BTN_A;
            if (gp.buttonA.isPressed) m |= NEO_N3DS_BTN_B;
            if (gp.buttonY.isPressed) m |= NEO_N3DS_BTN_X;
            if (gp.buttonX.isPressed) m |= NEO_N3DS_BTN_Y;
            if (gp.dpad.up.isPressed) m |= NEO_N3DS_BTN_UP;
            if (gp.dpad.down.isPressed) m |= NEO_N3DS_BTN_DOWN;
            if (gp.dpad.left.isPressed) m |= NEO_N3DS_BTN_LEFT;
            if (gp.dpad.right.isPressed) m |= NEO_N3DS_BTN_RIGHT;
            if (gp.leftShoulder.isPressed) m |= NEO_N3DS_BTN_L;
            if (gp.rightShoulder.isPressed) m |= NEO_N3DS_BTN_R;
            if (gp.leftTrigger.value > 0.35f) m |= NEO_N3DS_BTN_ZL;
            if (gp.rightTrigger.value > 0.35f) m |= NEO_N3DS_BTN_ZR;
            if (gp.buttonMenu.isPressed) m |= NEO_N3DS_BTN_START;
            if (gp.buttonOptions.isPressed) m |= NEO_N3DS_BTN_SELECT;
            s->_gamepadButtons.store(m, std::memory_order_relaxed);
            s->_api->set_buttons(s->_touchButtons.load(std::memory_order_relaxed) | m);

            const float px = gp.leftThumbstick.xAxis.value;
            const float py = gp.leftThumbstick.yAxis.value;
            s->_padCircleX.store(px, std::memory_order_relaxed);
            s->_padCircleY.store(py, std::memory_order_relaxed);
            s->_api->set_circle_pad(
                std::clamp(s->_touchCircleX.load(std::memory_order_relaxed) + px, -1.0f, 1.0f),
                std::clamp(s->_touchCircleY.load(std::memory_order_relaxed) + py, -1.0f, 1.0f));
            s->_api->set_c_stick(gp.rightThumbstick.xAxis.value, gp.rightThumbstick.yAxis.value);
        };
    }
}

- (void)onMemoryWarning:(NSNotification*)note {
    (void)note;
    if (_closed.load(std::memory_order_acquire) || !_api || !_api->handle_memory_warning) return;
    _api->handle_memory_warning();
}

- (void)onAppWillResignActive:(NSNotification*)note {
    (void)note;
    if (_closed.load(std::memory_order_acquire) || !_api) return;
    [_overlayView releaseAllTouches];
    if (_api->set_touch_view_point) {
        _api->set_touch_view_point(0, 0, 1, 1, 0);
    }
    if (!_menuOpen.load(std::memory_order_acquire)) {
        _appBackgroundPaused = YES;
        [self updateDisplayRefreshRate];
        // Core_SetPaused(1) also flushes MTLBinaryArchive to disk so force-quit never loses PSOs.
        _api->set_paused(1);
    }
}

- (void)onAppDidBecomeActive:(NSNotification*)note {
    (void)note;
    if (_closed.load(std::memory_order_acquire) || !_api) return;
    if (_appBackgroundPaused && !_menuOpen.load(std::memory_order_acquire)) {
        _appBackgroundPaused = NO;
        _api->set_paused(0);
        [self updateDisplayRefreshRate];
    }
}

- (void)onAppDidEnterBackground:(NSNotification*)note {
    (void)note;
    if (_closed.load(std::memory_order_acquire) || !_api) return;
    [_overlayView releaseAllTouches];
    if (_api->set_touch_view_point) {
        _api->set_touch_view_point(0, 0, 1, 1, 0);
    }
    if (!_menuOpen.load(std::memory_order_acquire)) {
        _appBackgroundPaused = YES;
    }
    [self updateDisplayRefreshRate];
    // Acquire a short UIBackgroundTask while Core_SetPaused(1) drains in-flight Metal command
    // buffers and persists MTLBinaryArchive so iOS never suspends the process mid-GPU-drain.
    UIApplication* app = [UIApplication sharedApplication];
    __block UIBackgroundTaskIdentifier bgTask = UIBackgroundTaskInvalid;
    bgTask = [app beginBackgroundTaskWithName:@"AzaharMetal.GPUDrain"
                            expirationHandler:^{
                                if (bgTask != UIBackgroundTaskInvalid) {
                                    [app endBackgroundTask:bgTask];
                                    bgTask = UIBackgroundTaskInvalid;
                                }
                            }];
    _api->set_paused(1);
    if (bgTask != UIBackgroundTaskInvalid) {
        [app endBackgroundTask:bgTask];
        bgTask = UIBackgroundTaskInvalid;
    }
}

- (void)onAppWillTerminate:(NSNotification*)note {
    (void)note;
    AzaharMetalNeutralizeCoreEvents(nil);
    [_hudTimer invalidate];
    _hudTimer = nil;
    [_proMotionLink invalidate];
    _proMotionLink = nil;
    _observedDisplayHz = 0.0;
    [NSNotificationCenter.defaultCenter removeObserver:self];
    if (_closed.exchange(true, std::memory_order_acq_rel) || !_api) return;
    if (_liveTelemetryGen != 0) {
        const auto& fns = AzaharLiveTelemetryFns();
        if (fns.endSession) fns.endSession(_liveTelemetryGen);
        _liveTelemetryGen = 0;
    }
    if (_api->set_paused) {
        _api->set_paused(1);
    }
    if (_api->request_stop) {
        _api->request_stop();
    }
    if (_api->shutdown) {
        char err[256] = {0};
        _api->shutdown(2000, err, sizeof(err));
    }
    if (_api->release_render_view) {
        _api->release_render_view();
    }
}

- (void)beginLiveTelemetryWithIdentity:(NSDictionary<NSString*, NSString*>*)identity
                                  cpuMode:(NSString*)cpuMode {
    const auto& fns = AzaharLiveTelemetryFns();
    if (!fns.beginSession) return;
    NSString* tid = identity[@"titleId"] ?: @"";
    if (tid.length == 0) tid = @"unknown";
    self.verifiedTitleId = tid;
    self.verifiedProductCode = identity[@"productCode"] ?: @"";
    self.verifiedTitleSource = identity[@"source"] ?: @"";
    NSString* name = self.romTitle.length > 0 ? self.romTitle : (self.romPath.lastPathComponent ?: @"3DS");
    _liveTelemetryGen = fns.beginSession(
        "azahar",
        "metal",
        tid.UTF8String,
        name.UTF8String,
        "Nintendo3DS/AzaharMetal/livedebug-telemetry.jsonl",
        "title_id,cpu_mode,scale,pso,gpu_ms,cpu_ms,passes,draws");
    if (_liveTelemetryGen != 0 && fns.emitEvent) {
        NSDictionary* ctx = @{
            @"title_id": tid,
            @"product_code": self.verifiedProductCode ?: @"",
            @"title_source": self.verifiedTitleSource ?: @"",
            @"rom_header_sha256": identity[@"headerSha256"] ?: @"",
            @"title_name": name,
            @"cpu_mode": cpuMode ?: @"unknown",
            @"resolution_scale": @(self.resolutionScale),
        };
        NSData* d = [NSJSONSerialization dataWithJSONObject:ctx options:NSJSONWritingSortedKeys error:nil];
        NSString* js = d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : @"{}";
        fns.emitEvent(_liveTelemetryGen, "capture_context", js.UTF8String, "");
    }
}

- (void)refreshHud {
    if (_closed.load(std::memory_order_acquire) || !_api || !_api->get_stats)
        return;
    const auto& fns = AzaharLiveTelemetryFns();
    const BOOL captureActive = (_liveTelemetryGen != 0 && fns.isActive && fns.isActive("azahar"));
    const BOOL wantOverlay = !_perfOverlay.hidden;
    const BOOL wantTelemetry = captureActive && ((++_liveTelemetryTick % 2) == 0);
    if (!wantOverlay && !wantTelemetry) return;

    NeoAzaharMetalStats st{};
    st.size = sizeof(NeoAzaharMetalStats);
    if (!_api->get_stats(&st)) return;

    if (wantOverlay) {
        const double refreshHz =
            (_proMotionLink != nil && !_proMotionLink.paused && _observedDisplayHz > 1.0)
                ? _observedDisplayHz
                : 60.0;
        [_perfOverlay updateWithSnapshot:AzaharMetalMakeHudSnapshot(&st, refreshHz)];
    }
    if (wantTelemetry && fns.emitEvent && st.guest_frames > 0) {
        NSString* cpuMode = (st.flags & NEO_N3DS_STAT_DYNARMIC_ACTIVE) ? @"dynarmic"
            : ((st.flags & NEO_N3DS_STAT_FASTINTERP_ACTIVE) ? @"fastinterp" : @"interpreter");
        const BOOL hasInterpStats =
            st.size >= offsetof(NeoAzaharMetalStats, interpolated_fps) +
                           sizeof(st.interpolated_fps);
        const double interpFps = hasInterpStats ? st.interpolated_fps : 0.0;
        NSDictionary* payload = @{
            @"title_id": self.verifiedTitleId ?: @"",
            @"product_code": self.verifiedProductCode ?: @"",
            @"title_source": self.verifiedTitleSource ?: @"",
            @"native_fps": @(round(st.native_fps * 100.0) / 100.0),
            @"system_fps": @(round(st.system_fps * 100.0) / 100.0),
            @"presented_fps": @(round(st.presented_fps * 100.0) / 100.0),
            @"interpolated_fps": @(round(interpFps * 100.0) / 100.0),
            @"emu_speed_pct": @(round(st.emu_speed_pct * 10.0) / 10.0),
            @"frametime_p50_ms": @(round(st.frame_p50_ms * 1000.0) / 1000.0),
            @"frametime_p95_ms": @(round(st.frame_p95_ms * 1000.0) / 1000.0),
            @"frametime_p99_ms": @(round(st.frame_p99_ms * 1000.0) / 1000.0),
            @"cpu_ms": @(round(st.cpu_ms * 1000.0) / 1000.0),
            @"gpu_ms": @(round(st.gpu_ms * 1000.0) / 1000.0),
            @"ram_mb": @(round(st.ram_mb * 10.0) / 10.0),
            @"thermal_state": @(st.thermal_state),
            @"cpu_mode": cpuMode,
            @"resolution_scale": @(st.resolution_scale),
            @"metal4": @((st.flags & NEO_N3DS_STAT_METAL4_ACTIVE) != 0),
            @"metalfx_spatial": @((st.flags & NEO_N3DS_STAT_METALFX_SPATIAL_ACTIVE) != 0),
            @"fi_active": @((st.flags & NEO_N3DS_STAT_FI_ACTIVE) != 0),
            @"render_passes": @(st.render_passes),
            @"draw_calls": @(st.draw_calls),
            @"sync_waits": @(st.sync_waits),
            @"pso_hits": @(st.pso_hits),
            @"pso_compiles": @(st.pso_compiles),
            @"binary_archive_hits": @(st.binary_archive_hits),
            @"duplicate_frames": @(st.duplicate_frames),
            @"jit_cpu_blocks": @(st.jit_cpu_blocks),
            @"jit_shader_blocks": @(st.jit_shader_blocks),
        };
        NSData* d = [NSJSONSerialization dataWithJSONObject:payload options:NSJSONWritingSortedKeys error:nil];
        NSString* js = d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
        if (js.length > 0) {
            fns.emitEvent(_liveTelemetryGen, "telemetry_window", js.UTF8String, "moltenvk,libretro_perf");
        }
    }
}

- (void)notifyCoreEvent:(NSString*)name detail:(NSString*)detail {
    if ([name isEqualToString:@"stopped"] || [name isEqualToString:@"error"]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self closeSessionWithReason:detail.length > 0 ? detail : name];
        });
    }
}

- (void)markClosed {
    _closed.store(true, std::memory_order_release);
}

- (NSString*)layoutModeLabel:(uint32_t)mode {
    switch (mode) {
    case NEO_N3DS_LAYOUT_LARGE_TOP: return @"Grand écran haut";
    case NEO_N3DS_LAYOUT_SIDE_BY_SIDE: return @"Côte à côte";
    case NEO_N3DS_LAYOUT_SINGLE_TOP: return @"Écran haut seul";
    case NEO_N3DS_LAYOUT_SINGLE_BOTTOM: return @"Écran bas seul";
    case NEO_N3DS_LAYOUT_DEFAULT:
    default: return @"Auto";
    }
}

- (NSString*)slotTitle:(uint32_t)slot {
    return (slot == 0) ? @"Rapide (Slot 0)" : [NSString stringWithFormat:@"Slot %u", slot];
}

- (nullable NSDate*)stateModificationDateForSlot:(uint32_t)slot {
    if (self.statesDir.length == 0 || self.romPath.length == 0) return nil;
    NSString* romStem = self.romPath.lastPathComponent.stringByDeletingPathExtension;
    if (romStem.length == 0) return nil;
    NSArray<NSString*>* candidates =
        (slot == 0)
            ? @[
                [self.statesDir stringByAppendingPathComponent:
                                    [romStem stringByAppendingPathExtension:@"state"]],
                [self.statesDir stringByAppendingPathComponent:
                                    [romStem stringByAppendingPathExtension:@"state0"]],
            ]
            : @[ [self.statesDir
                  stringByAppendingPathComponent:
                      [romStem stringByAppendingPathExtension:
                                   [NSString stringWithFormat:@"state%u", slot]]] ];
    NSFileManager* fm = NSFileManager.defaultManager;
    for (NSString* path in candidates) {
        NSDictionary* attrs = [fm attributesOfItemAtPath:path error:nil];
        if (attrs.fileModificationDate != nil) {
            return attrs.fileModificationDate;
        }
    }
    return nil;
}

- (NSString*)formattedDateForSlot:(uint32_t)slot {
    NSDate* date = [self stateModificationDateForSlot:slot];
    if (!date) return @"Vide";
    static NSDateFormatter* formatter = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [[NSDateFormatter alloc] init];
        formatter.locale = [NSLocale localeWithLocaleIdentifier:@"fr_FR"];
        formatter.dateStyle = NSDateFormatterShortStyle;
        formatter.timeStyle = NSDateFormatterShortStyle;
    });
    return [formatter stringFromDate:date] ?: @"Disponible";
}

- (void)showToast:(NSString*)text isError:(BOOL)isError {
    if (!text.length || _closed.load(std::memory_order_acquire)) return;
    _toastLabel.text = text;
    _toastLabel.backgroundColor =
        isError ? [UIColor colorWithRed:0.62 green:0.12 blue:0.12 alpha:0.92]
                : [[UIColor blackColor] colorWithAlphaComponent:0.82];
    _toastLabel.alpha = 1.0;
    __weak __typeof__(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(2.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       __strong __typeof__(weakSelf) s = weakSelf;
                       if (!s) return;
                       [UIView animateWithDuration:0.25
                                        animations:^{
                                            s->_toastLabel.alpha = 0.0;
                                        }];
                   });
}

- (void)performSaveState:(BOOL)saving slot:(uint32_t)slot {
    if (_closed.load(std::memory_order_acquire) || _stateOpInFlight || !_api) return;
    _stateOpInFlight = YES;
    const auto fn = saving ? _api->save_state_slot : _api->load_state_slot;
    if (!fn) {
        _stateOpInFlight = NO;
        return;
    }
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char err[256] = {0};
        const int rc = fn(slot, err, sizeof(err));
        NSString* errStr = (rc != 0)
                               ? ([NSString stringWithUTF8String:err]
                                      ?: @"Échec de l'opération d'état")
                               : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong __typeof__(weakSelf) s = weakSelf;
            if (!s) return;
            s->_stateOpInFlight = NO;
            if (s->_closed.load(std::memory_order_acquire)) return;
            NSString* label = [s slotTitle:slot];
            if (rc == 0) {
                [s closeQuickMenuAndResume];
                [s showToast:[NSString
                                 stringWithFormat:@"%@ (%@)",
                                                  saving ? @"État sauvegardé" : @"État chargé",
                                                  label]
                     isError:NO];
            } else {
                [s reloadMenuData];
                UIViewController* anchor = s->_menuNav ?: s;
                UIAlertController* alert = [UIAlertController
                    alertControllerWithTitle:(saving ? @"Sauvegarde impossible"
                                                     : @"Chargement impossible")
                                     message:errStr
                              preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:@"OK"
                                                          style:UIAlertActionStyleDefault
                                                        handler:nil]];
                [anchor presentViewController:alert animated:YES completion:nil];
            }
        });
    });
}

- (BOOL)hasSetMetalFXSpatialABI {
    return _api != nullptr &&
           _api->size >= offsetof(NeoAzaharMetalAPI, set_metalfx_spatial) +
                             sizeof(_api->set_metalfx_spatial) &&
           _api->set_metalfx_spatial != nullptr;
}

- (BOOL)hasSetFrameInterpABI {
    return _api != nullptr &&
           _api->size >= offsetof(NeoAzaharMetalAPI, set_frame_interp) +
                             sizeof(_api->set_frame_interp) &&
           _api->set_frame_interp != nullptr;
}

- (NSString*)frameInterpDetail {
    if (!self.metalfxFiSupported) return @"Indisponible";
    if (self.frameInterpMode == NEO_N3DS_FI_OFF) return @"Désactivée";
    return (self.frameInterpTargetHz >= 100u) ? @"120 Hz (ProMotion)" : @"60 Hz (jeux 30 i/s)";
}

- (void)pushFrameInterpPicker {
    if (!_menuNav || ![self hasSetFrameInterpABI]) return;
    RBAzaharMetalMenuViewController* sub = [[RBAzaharMetalMenuViewController alloc] init];
    sub.title = @"Interpolation d’images";
    NSMutableArray<RBAzaharMetalMenuRow*>* rows = [NSMutableArray array];
    __weak __typeof__(self) weakSelf = self;
    const uint32_t maxHz = static_cast<uint32_t>(
        std::max<NSInteger>(60, RBFoldableMaxRefreshRateForView(self.isViewLoaded ? self.view : nil)));
    const BOOL supports120 = RBFoldableSupportsProMotion120Hz(self.isViewLoaded ? self.view : nil);

    auto addChoice = ^(NSString* title, NSString* detail, uint32_t mode, uint32_t hz, BOOL checked, BOOL disabled) {
        RBAzaharMetalMenuRow* r =
            [RBAzaharMetalMenuRow rowWithTitle:title
                                       detail:detail
                                  destructive:NO
                                      handler:^{
                                          __strong __typeof__(weakSelf) s = weakSelf;
                                          if (!s || s->_closed || disabled) return;
                                          s.frameInterpMode = mode;
                                          s.frameInterpTargetHz = hz;
                                          if ([s hasSetFrameInterpABI]) {
                                              s->_api->set_frame_interp(mode, hz, maxHz);
                                          }
                                          [s updateDisplayRefreshRate];
                                          [s persistDisplaySettings];
                                          [s reloadMenuData];
                                          [s->_menuNav popViewControllerAnimated:YES];
                                      }];
        r.checked = checked && !disabled;
        r.disabled = disabled;
        [rows addObject:r];
    };

    addChoice(@"Désactivée", @"Natif 60 Hz", NEO_N3DS_FI_OFF, self.frameInterpTargetHz,
              self.frameInterpMode == NEO_N3DS_FI_OFF, NO);
    if (self.metalfxFiSupported) {
        addChoice(@"MetalFX 120 Hz (ProMotion)",
                  supports120 ? @"60 → 120 i/s" : RBFoldableIncompatibleIPhoneLabel(nil),
                  NEO_N3DS_FI_METALFX, 120u,
                  self.frameInterpMode == NEO_N3DS_FI_METALFX && self.frameInterpTargetHz >= 100u,
                  !supports120);
        addChoice(@"MetalFX 60 Hz", @"Jeux 30 → 60 i/s", NEO_N3DS_FI_METALFX, 60u,
                  self.frameInterpMode == NEO_N3DS_FI_METALFX &&
                      (self.frameInterpTargetHz < 100u || !supports120),
                  NO);
    }

    sub.sections = @[ @{@"title" : @"Interpolation d’images (MetalFX)", @"rows" : rows} ];
    sub.onResume = ^{
        [weakSelf closeQuickMenuAndResume];
    };
    [_menuNav pushViewController:sub animated:YES];
}

- (NSArray<NSDictionary*>*)buildMenuSections {
    __weak __typeof__(self) weakSelf = self;
    NSString* slotLabel = [self slotTitle:_selectedSaveSlot];
    NSString* slotStateDetail = [self formattedDateForSlot:_selectedSaveSlot];

    RBAzaharMetalMenuRow* resumeRow =
        [RBAzaharMetalMenuRow rowWithTitle:@"Reprendre la partie"
                                   detail:nil
                              destructive:NO
                                  handler:^{
                                      [weakSelf closeQuickMenuAndResume];
                                  }];
    RBAzaharMetalMenuRow* resetRow =
        [RBAzaharMetalMenuRow rowWithTitle:@"Redémarrer le jeu"
                                   detail:nil
                              destructive:NO
                                  handler:^{
                                      __strong __typeof__(weakSelf) s = weakSelf;
                                      if (!s || s->_closed) return;
                                      char err[128] = {0};
                                      s->_api->reset(err, sizeof(err));
                                      [s closeQuickMenuAndResume];
                                  }];
    RBAzaharMetalMenuRow* quitRow =
        [RBAzaharMetalMenuRow rowWithTitle:@"Quitter vers RewindBox"
                                   detail:nil
                              destructive:YES
                                  handler:^{
                                      [weakSelf closeSessionWithReason:@"userExit"];
                                  }];

    RBAzaharMetalMenuRow* slotRow =
        [RBAzaharMetalMenuRow rowWithTitle:@"Emplacement actif"
                                   detail:slotLabel
                              destructive:NO
                                  handler:^{
                                      [weakSelf pushSaveSlotPicker];
                                  }];
    RBAzaharMetalMenuRow* saveRow = [RBAzaharMetalMenuRow
        rowWithTitle:[NSString stringWithFormat:@"Sauvegarder (%@)", slotLabel]
              detail:nil
         destructive:NO
             handler:^{
                 __strong __typeof__(weakSelf) s = weakSelf;
                 if (!s) return;
                 [s performSaveState:YES slot:s->_selectedSaveSlot];
             }];
    RBAzaharMetalMenuRow* loadRow = [RBAzaharMetalMenuRow
        rowWithTitle:[NSString stringWithFormat:@"Charger (%@)", slotLabel]
              detail:slotStateDetail
         destructive:NO
             handler:^{
                 __strong __typeof__(weakSelf) s = weakSelf;
                 if (!s) return;
                 [s performSaveState:NO slot:s->_selectedSaveSlot];
             }];

    RBAzaharMetalMenuRow* resRow = [RBAzaharMetalMenuRow
        rowWithTitle:@"Résolution interne"
              detail:[NSString stringWithFormat:@"%u× natif", self.resolutionScale]
         destructive:NO
             handler:^{
                 [weakSelf pushResolutionPicker];
             }];
    RBAzaharMetalMenuRow* mfxRow = [RBAzaharMetalMenuRow
        rowWithTitle:@"MetalFX Spatial"
              detail:self.metalfxSpatialSupported
                         ? (self.metalfxSpatial ? @"Activé" : @"Désactivé")
                         : @"Indisponible"
         destructive:NO
             handler:^{
                 __strong __typeof__(weakSelf) s = weakSelf;
                 if (!s || s->_closed || !s.metalfxSpatialSupported) return;
                 s.metalfxSpatial = !s.metalfxSpatial;
                 if ([s hasSetMetalFXSpatialABI]) {
                     s->_api->set_metalfx_spatial(s.metalfxSpatial ? 1 : 0);
                 }
                 [s persistDisplaySettings];
                 [s reloadMenuData];
             }];
    RBAzaharMetalMenuRow* fiRow = [RBAzaharMetalMenuRow
        rowWithTitle:@"Interpolation d’images"
              detail:[self frameInterpDetail]
         destructive:NO
             handler:^{
                 [weakSelf pushFrameInterpPicker];
             }];
    RBAzaharMetalMenuRow* layoutRow =
        [RBAzaharMetalMenuRow rowWithTitle:@"Disposition des écrans"
                                   detail:[self layoutModeLabel:self.layoutMode]
                              destructive:NO
                                  handler:^{
                                      [weakSelf pushLayoutPicker];
                                  }];
    RBAzaharMetalMenuRow* swapRow =
        [RBAzaharMetalMenuRow rowWithTitle:@"Inverser haut / bas"
                                   detail:self.swapScreens ? @"Activé" : @"Désactivé"
                              destructive:NO
                                  handler:^{
                                      __strong __typeof__(weakSelf) s = weakSelf;
                                      if (!s || s->_closed) return;
                                      s.swapScreens = !s.swapScreens;
                                      s->_api->set_layout_mode(s.layoutMode,
                                                               s.swapScreens ? 1 : 0);
                                      [s persistDisplaySettings];
                                      [s reloadMenuData];
                                  }];
    RBAzaharMetalMenuRow* hudRow =
        [RBAzaharMetalMenuRow rowWithTitle:@"Graphique performances Metal"
                                   detail:self.showHud ? @"Activé" : @"Masqué"
                              destructive:NO
                                  handler:^{
                                      __strong __typeof__(weakSelf) s = weakSelf;
                                      if (!s || s->_closed) return;
                                      [s setPerformanceHudVisible:!s.showHud persist:YES];
                                  }];
    RBAzaharMetalMenuRow* touchRow = [RBAzaharMetalMenuRow
        rowWithTitle:@"Contrôles tactiles"
              detail:_overlayView.controlsHidden ? @"Masqués" : @"Affichés"
         destructive:NO
             handler:^{
                 __strong __typeof__(weakSelf) s = weakSelf;
                 if (!s || s->_closed) return;
                 const BOOL showNow = s->_overlayView.controlsHidden;
                 s->_touchControlsForceShown = showNow;
                 s->_overlayView.controlsHidden = !showNow;
                 [s reloadMenuData];
             }];

    return @[
        @{@"title" : @"Session", @"rows" : @[ resumeRow, resetRow, quitRow ]},
        @{@"title" : @"États de sauvegarde", @"rows" : @[ slotRow, saveRow, loadRow ]},
        @{
            @"title" : @"Affichage 3DS",
            @"rows" : @[ resRow, mfxRow, fiRow, layoutRow, swapRow, hudRow, touchRow ]
        },
    ];
}

- (void)reloadMenuData {
    if (!_menuVC) return;
    _menuVC.sections = [self buildMenuSections];
    [_menuVC.tableView reloadData];
    [_menuVC selectInitialRowIfNeeded];
}

- (void)presentQuickMenu {
    if (_closed.load(std::memory_order_acquire) || _menuOpen.load(std::memory_order_acquire))
        return;
    _menuOpen.store(true, std::memory_order_release);
    _appBackgroundPaused = NO;
    // Clear live input when pausing via touch or gamepad so no held button sticks during menu
    [_overlayView releaseAllTouches];
    _touchButtons.store(0, std::memory_order_relaxed);
    _gamepadButtons.store(0, std::memory_order_relaxed);
    _touchCircleX.store(0.0f, std::memory_order_relaxed);
    _touchCircleY.store(0.0f, std::memory_order_relaxed);
    _padCircleX.store(0.0f, std::memory_order_relaxed);
    _padCircleY.store(0.0f, std::memory_order_relaxed);
    _api->set_buttons(0);
    _api->set_circle_pad(0.0f, 0.0f);
    _api->set_c_stick(0.0f, 0.0f);
    _api->set_touch_view_point(0, 0, 1, 1, 0);
    _api->set_paused(1);
    [self updateDisplayRefreshRate];

    RBAzaharMetalMenuViewController* vc = [[RBAzaharMetalMenuViewController alloc] init];
    vc.title = [NSString stringWithFormat:@"Azahar Metal • %u×", self.resolutionScale];
    vc.sections = [self buildMenuSections];
    __weak __typeof__(self) weakSelf = self;
    vc.onResume = ^{
        [weakSelf closeQuickMenuAndResume];
    };
    vc.onQuit = ^{
        [weakSelf closeSessionWithReason:@"userExit"];
    };
    _menuVC = vc;

    RBAzaharMetalMenuNavigationController* nav =
        [[RBAzaharMetalMenuNavigationController alloc] initWithRootViewController:vc];
    nav.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    nav.presentationController.delegate = self;
    _menuNav = nav;

    [self presentViewController:nav animated:YES completion:nil];
    [RBMenuGamepadNavigator attachToMenuRoot:nav onRequestClose:^{
        [weakSelf closeQuickMenuAndResume];
    }];
}

- (void)closeQuickMenuAndResume {
    if (!_menuOpen.exchange(false, std::memory_order_acq_rel)) return;
    UINavigationController* nav = _menuNav;
    [RBMenuGamepadNavigator detachFromMenuRoot:nav];
    _menuNav = nil;
    _menuVC = nil;
    __weak __typeof__(self) weakSelf = self;
    void (^resumeBlock)(void) = ^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (s && !s->_closed.load(std::memory_order_acquire)) {
            s->_api->set_paused(0);
            [s updateDisplayRefreshRate];
        }
    };
    if (nav && nav.presentingViewController) {
        [nav dismissViewControllerAnimated:YES completion:resumeBlock];
    } else {
        resumeBlock();
    }
}

- (void)presentationControllerDidDismiss:(UIPresentationController*)presentationController {
    (void)presentationController;
    [RBMenuGamepadNavigator detachFromMenuRoot:_menuNav];
    _menuOpen.store(false, std::memory_order_release);
    _menuNav = nil;
    _menuVC = nil;
    if (!_closed.load(std::memory_order_acquire)) {
        _api->set_paused(0);
        [self updateDisplayRefreshRate];
    }
}

- (void)pushSaveSlotPicker {
    if (!_menuNav) return;
    RBAzaharMetalMenuViewController* sub = [[RBAzaharMetalMenuViewController alloc] init];
    sub.title = @"Emplacement de sauvegarde";
    NSMutableArray<RBAzaharMetalMenuRow*>* rows = [NSMutableArray array];
    __weak __typeof__(self) weakSelf = self;
    for (uint32_t slot = 0; slot <= 5; ++slot) {
        NSString* title =
            (slot == 0) ? @"Sauvegarde rapide (Slot 0)"
                        : [NSString stringWithFormat:@"Emplacement %u", slot];
        RBAzaharMetalMenuRow* r = [RBAzaharMetalMenuRow
            rowWithTitle:title
                  detail:[self formattedDateForSlot:slot]
             destructive:NO
                 handler:^{
                     __strong __typeof__(weakSelf) s = weakSelf;
                     if (!s) return;
                     s->_selectedSaveSlot = slot;
                     [s reloadMenuData];
                     [s->_menuNav popViewControllerAnimated:YES];
                 }];
        r.checked = (_selectedSaveSlot == slot);
        [rows addObject:r];
    }
    sub.sections = @[ @{@"title" : @"Emplacements", @"rows" : rows} ];
    sub.onResume = ^{
        [weakSelf closeQuickMenuAndResume];
    };
    [_menuNav pushViewController:sub animated:YES];
}

- (void)pushResolutionPicker {
    if (!_menuNav) return;
    RBAzaharMetalMenuViewController* sub = [[RBAzaharMetalMenuViewController alloc] init];
    sub.title = @"Résolution interne Metal";
    NSMutableArray<RBAzaharMetalMenuRow*>* rows = [NSMutableArray array];
    __weak __typeof__(self) weakSelf = self;
    for (NSNumber* scale in @[ @1, @2, @3, @4, @5, @6, @7, @8, @9, @10 ]) {
        const uint32_t sc = scale.unsignedIntValue;
        RBAzaharMetalMenuRow* r =
            [RBAzaharMetalMenuRow rowWithTitle:[NSString stringWithFormat:@"%u× natif", sc]
                                       detail:nil
                                  destructive:NO
                                      handler:^{
                                          __strong __typeof__(weakSelf) s = weakSelf;
                                          if (!s || s->_closed) return;
                                          s.resolutionScale = sc;
                                          s->_api->set_resolution_scale(sc);
                                          [s persistDisplaySettings];
                                          if (s->_menuVC) {
                                              s->_menuVC.title = [NSString
                                                  stringWithFormat:@"Azahar Metal • %u×", sc];
                                          }
                                          [s reloadMenuData];
                                          [s->_menuNav popViewControllerAnimated:YES];
                                      }];
        r.checked = (self.resolutionScale == sc);
        [rows addObject:r];
    }
    sub.sections = @[ @{@"title" : @"Échelle interne", @"rows" : rows} ];
    sub.onResume = ^{
        [weakSelf closeQuickMenuAndResume];
    };
    [_menuNav pushViewController:sub animated:YES];
}

- (void)pushLayoutPicker {
    if (!_menuNav) return;
    RBAzaharMetalMenuViewController* sub = [[RBAzaharMetalMenuViewController alloc] init];
    sub.title = @"Disposition des écrans";
    NSMutableArray<RBAzaharMetalMenuRow*>* rows = [NSMutableArray array];
    __weak __typeof__(self) weakSelf = self;
    const uint32_t modes[] = {
        NEO_N3DS_LAYOUT_DEFAULT,
        NEO_N3DS_LAYOUT_LARGE_TOP,
        NEO_N3DS_LAYOUT_SIDE_BY_SIDE,
        NEO_N3DS_LAYOUT_SINGLE_TOP,
        NEO_N3DS_LAYOUT_SINGLE_BOTTOM,
    };
    for (uint32_t mode : modes) {
        RBAzaharMetalMenuRow* r =
            [RBAzaharMetalMenuRow rowWithTitle:[self layoutModeLabel:mode]
                                       detail:nil
                                  destructive:NO
                                      handler:^{
                                          __strong __typeof__(weakSelf) s = weakSelf;
                                          if (!s || s->_closed) return;
                                          s.layoutMode = mode;
                                          s->_api->set_layout_mode(mode, s.swapScreens ? 1 : 0);
                                          [s persistDisplaySettings];
                                          [s reloadMenuData];
                                          [s->_menuNav popViewControllerAnimated:YES];
                                      }];
        r.checked = (self.layoutMode == mode);
        [rows addObject:r];
    }
    sub.sections = @[ @{@"title" : @"Disposition", @"rows" : rows} ];
    sub.onResume = ^{
        [weakSelf closeQuickMenuAndResume];
    };
    [_menuNav pushViewController:sub animated:YES];
}

- (void)closeSessionWithReason:(NSString*)reason {
    if (_closed.exchange(true, std::memory_order_acq_rel)) return;
    if (_liveTelemetryGen != 0) {
        const auto& fns = AzaharLiveTelemetryFns();
        if (fns.endSession) fns.endSession(_liveTelemetryGen);
        _liveTelemetryGen = 0;
    }
    _menuOpen.store(false, std::memory_order_release);
    _menuNav = nil;
    _menuVC = nil;
    [self restoreGameControllersAndCleanup];

    _api->request_stop();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char err[256] = {0};
        self->_api->shutdown(5000, err, sizeof(err));
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_api->release_render_view();
            azahar_metal_jit_arena_release();
            // Dismiss via presentingViewController so both _menuNav (if open) and self dismiss cleanly!
            UIViewController* presenter = self.presentingViewController;
            void (^finishDismiss)(void) = ^{
                [self restoreOrientationWithPresenter:presenter];
                if (self.onSessionEnded) self.onSessionEnded(reason);
            };
            if (presenter) {
                [presenter dismissViewControllerAnimated:YES completion:finishDismiss];
            } else {
                [self dismissViewControllerAnimated:YES completion:finishDismiss];
            }
        });
    });
}

@end

// ============================================================================
// Flutter Plugin Implementation
// ============================================================================

@implementation AzaharMetalInternalBridgePlugin {
    FlutterEventSink _eventSink;
    RBAzaharMetalSessionViewController* _activeVC;
    uint64_t _transaction;
}

static void CoreEventTrampoline(void* context, uint64_t tx, const char* name, const char* detail) {
    (void)context;
    if (!name || gCoreEventsMuted.load(std::memory_order_acquire)) return;
    __strong AzaharMetalInternalBridgePlugin* plugin = nil;
    {
        std::lock_guard<std::mutex> lk{gCoreEventMutex};
        if (gCoreEventsMuted.load(std::memory_order_acquire)) return;
        plugin = gCoreEventPlugin;
    }
    if (!plugin) return;
    NSString* nsName = [NSString stringWithUTF8String:name] ?: @"";
    NSString* nsDetail = detail ? ([NSString stringWithUTF8String:detail] ?: @"") : @"";
    [plugin handleCoreEvent:nsName detail:nsDetail transaction:tx];
}

- (void)dealloc {
    AzaharMetalNeutralizeCoreEvents(self);
}

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar>*)registrar {
    // Portrait for Azahar Metal sessions (normally already installed at +load on FlutterAppDelegate).
    AzaharMetalOrientationInstall();
    AzaharMetalInternalBridgePlugin* instance = [[AzaharMetalInternalBridgePlugin alloc] init];
    FlutterMethodChannel* methodChannel =
        [FlutterMethodChannel methodChannelWithName:@"neostation/azahar_metal_internal"
                                    binaryMessenger:[registrar messenger]];
    [registrar addMethodCallDelegate:instance channel:methodChannel];

    FlutterEventChannel* eventChannel =
        [FlutterEventChannel eventChannelWithName:@"neostation/azahar_metal_internal/events"
                                  binaryMessenger:[registrar messenger]];
    [eventChannel setStreamHandler:instance];
}

- (FlutterError* _Nullable)onListenWithArguments:(id _Nullable)arguments
                                       eventSink:(FlutterEventSink)events {
    (void)arguments;
    _eventSink = events;
    return nil;
}

- (FlutterError* _Nullable)onCancelWithArguments:(id _Nullable)arguments {
    (void)arguments;
    _eventSink = nil;
    return nil;
}

- (void)emitEvent:(NSDictionary<NSString*, id>*)payload {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_eventSink) self->_eventSink(payload);
    });
}

- (void)handleCoreEvent:(NSString*)name
                 detail:(NSString*)detail
            transaction:(uint64_t)tx {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (tx != 0 && tx != self->_transaction) return;
        if (self->_eventSink) self->_eventSink(@{@"event" : name, @"detail" : detail});
        if (self->_activeVC) {
            [self->_activeVC notifyCoreEvent:name detail:detail];
        }
    });
}

- (UIViewController*)topPresentingViewController {
    UIWindow* keyWindow = nil;
    for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene* ws = (UIWindowScene*)scene;
        for (UIWindow* w in ws.windows) {
            if (w.isKeyWindow) {
                keyWindow = w;
                break;
            }
        }
        if (keyWindow) break;
    }
    UIViewController* top = keyWindow.rootViewController;
    while (top.presentedViewController) {
        top = top.presentedViewController;
    }
    return top;
}

- (void)handleMethodCall:(FlutterMethodCall*)call result:(FlutterResult)result {
    NSString* method = call.method;

    if ([method isEqualToString:@"isAvailable"]) {
        NSString* path = AzaharMetalFrameworkPath();
        BOOL exists =
            (path.length > 0 && [NSFileManager.defaultManager isReadableFileAtPath:path]);
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        result(@{
            @"available" : @(exists && dev != nil),
            @"frameworkPresent" : @(exists),
            @"metalDevice" : dev ? dev.name : @"",
            @"metal4Supported" : @(AzaharMetalDeviceSupportsMetal4(dev)),
            @"metalfxSpatialSupported" : @(AzaharMetalDeviceSupportsSpatial(dev)),
            @"metalfxFiSupported" : @(AzaharMetalDeviceSupportsFI(dev)),
            @"jitHelperPresent" : @(AzaharMetalJitFindHelperBundleIdentifier() != nil),
            @"abiVersion" : @(NEO_AZAHAR_METAL_ABI_VERSION),
        });
        return;
    }

    if ([method isEqualToString:@"isSessionActive"]) {
        result(@(_activeVC != nil));
        return;
    }

    if ([method isEqualToString:@"prepareJit"]) {
        NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments
                                                                               : @{};
        NSString* pairing = args[@"pairingFilePath"] ?: @"";
        uint64_t bytes = [args[@"bytes"] unsignedLongLongValue];
        if (bytes == 0) bytes = AZAHAR_METAL_JIT_DEFAULT_CAPACITY;
        [[AzaharMetalJitCoordinator shared] prepareWithPairingFile:pairing
                                                             bytes:bytes
                                                        completion:^(NSDictionary* facts) {
                                                            result(facts);
                                                        }];
        return;
    }

    if ([method isEqualToString:@"releaseJit"]) {
        if (!_activeVC && ![AzaharMetalJitCoordinator shared].busy) {
            azahar_metal_jit_arena_release();
        }
        result(@{@"success" : @YES});
        return;
    }

    if ([method isEqualToString:@"launch"]) {
        if (_activeVC) {
            result(@{
                @"success" : @NO,
                @"code" : @"ALREADY_RUNNING",
                @"message" : @"An Azahar Metal session is already active."
            });
            return;
        }
        NSString* loadErr = nil;
        if (!AzaharMetalLoadCore(&loadErr)) {
            result(@{
                @"success" : @NO,
                @"code" : @"CORE_UNAVAILABLE",
                @"message" : loadErr ?: @"Failed to load AzaharMetalCore.framework"
            });
            return;
        }
        NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments
                                                                               : @{};
        NSString* romPath = args[@"romPath"] ?: @"";
        NSString* userDir = args[@"userDir"] ?: @"";
        NSString* cacheDir = args[@"cacheDir"] ?: @"";
        NSString* statesDir = args[@"statesDir"] ?: @"";
        NSString* logPath = args[@"logPath"] ?: @"";
        if (romPath.length == 0 ||
            ![NSFileManager.defaultManager isReadableFileAtPath:romPath]) {
            result(@{
                @"success" : @NO,
                @"code" : @"ROM_MISSING",
                @"message" : @"ROM file does not exist or is unreadable."
            });
            return;
        }

        // Install prepared W^X JIT arena into AzaharMetalCore when ready and user enabled JIT.
        const BOOL wantCpuJit = (args[@"useCpuJit"] == nil || [args[@"useCpuJit"] boolValue]);
        const BOOL wantShaderJit =
            (args[@"useShaderJit"] == nil || [args[@"useShaderJit"] boolValue]);
        const BOOL wantFastInterp =
            (args[@"useFastInterp"] == nil || [args[@"useFastInterp"] boolValue]);
        BOOL jitInstalled = NO;
        if ((wantCpuJit || wantShaderJit) && azahar_metal_jit_arena_ready()) {
            if (gCoreAPI->install_jit(azahar_metal_jit_arena_interface()) == 0) {
                azahar_metal_jit_arena_note_installed();
                jitInstalled = YES;
            }
        } else {
            // Ensure no stale external JIT allocator remains attached from a previous session.
            gCoreAPI->install_jit(nullptr);
        }

        char errBuf[512] = {0};
        void* rvPtr = gCoreAPI->create_render_view(errBuf, sizeof(errBuf));
        if (!rvPtr) {
            gCoreAPI->install_jit(nullptr);
            result(@{
                @"success" : @NO,
                @"code" : @"RENDER_VIEW_FAILED",
                @"message" : [NSString stringWithUTF8String:errBuf] ?: @"create_render_view failed"
            });
            return;
        }
        UIView* renderView = (__bridge UIView*)rvPtr;

        // Configure audio session for low-latency playback
        AVAudioSession* audio = [AVAudioSession sharedInstance];
        [audio setCategory:AVAudioSessionCategoryPlayback
               withOptions:AVAudioSessionCategoryOptionMixWithOthers
                     error:nil];
        [audio setPreferredIOBufferDuration:0.005 error:nil];
        [audio setActive:YES error:nil];

        _transaction++;
        NeoAzaharMetalConfig cfg{};
        cfg.size = sizeof(NeoAzaharMetalConfig);
        cfg.transaction = _transaction;
        cfg.user_dir = userDir.fileSystemRepresentation;
        cfg.cache_dir = cacheDir.fileSystemRepresentation;
        cfg.states_dir = statesDir.fileSystemRepresentation;
        cfg.log_path = logPath.fileSystemRepresentation;
        cfg.resolution_scale =
            static_cast<uint32_t>(std::clamp<int>([args[@"resolutionScale"] intValue] ?: 10, 1, 10));
        cfg.layout_mode = static_cast<uint32_t>([args[@"layoutMode"] intValue]);
        cfg.swap_screens = [args[@"swapScreens"] boolValue] ? 1 : 0;
        // Preserve user's exact console model (Old 3DS = 2 cores default matching citra_libretro).
        cfg.is_new_3ds = (args[@"isNew3ds"] != nil && [args[@"isNew3ds"] boolValue]) ? 1 : 0;
        cfg.use_cpu_jit = (jitInstalled && wantCpuJit) ? 1 : 0;
        cfg.use_shader_jit = (jitInstalled && wantShaderJit) ? 1 : 0;
        cfg.use_fastinterp = wantFastInterp ? 1 : 0;
        cfg.async_shaders =
            (args[@"asyncShaders"] == nil || [args[@"asyncShaders"] boolValue]) ? 1 : 0;
        cfg.memoryless_depth =
            (args[@"memorylessDepth"] == nil || [args[@"memorylessDepth"] boolValue]) ? 1 : 0;
        cfg.bicubic_present = [args[@"bicubicPresent"] boolValue] ? 1 : 0;
        cfg.frame_limit_pct =
            static_cast<uint32_t>(args[@"frameLimitPct"] ? [args[@"frameLimitPct"] intValue] : 100);
        cfg.language = args[@"language"] ? [args[@"language"] intValue] : -1;
        cfg.event = &CoreEventTrampoline;
        cfg.context = nullptr;
        {
            std::lock_guard<std::mutex> lk{gCoreEventMutex};
            gCoreEventPlugin = self;
            gCoreEventsMuted.store(false, std::memory_order_release);
        }
        cfg.region_value = args[@"regionValue"] ? [args[@"regionValue"] intValue] : -1;
        cfg.cpu_clock_pct = static_cast<uint32_t>(
            args[@"cpuClockPct"] ? std::clamp<int>([args[@"cpuClockPct"] intValue], 5, 400) : 100);
        cfg.shaders_accurate_mul =
            (args[@"shadersAccurateMul"] == nil || [args[@"shadersAccurateMul"] boolValue]) ? 1 : 0;
        cfg.custom_textures =
            (args[@"customTextures"] == nil || [args[@"customTextures"] boolValue]) ? 1 : 0;
        id<MTLDevice> capDev = MTLCreateSystemDefaultDevice();
        const BOOL supportsSpatial = AzaharMetalDeviceSupportsSpatial(capDev);
        const BOOL supportsFi = AzaharMetalDeviceSupportsFI(capDev);
        const uint32_t maxHz = static_cast<uint32_t>(
            std::max<NSInteger>(60, RBFoldableMaxRefreshRateForView(nil)));
        const BOOL reqSpatial =
            (args[@"metalfxSpatial"] == nil || [args[@"metalfxSpatial"] boolValue]);
        const uint32_t reqFiMode =
            (args[@"frameInterpMode"] != nil && [args[@"frameInterpMode"] intValue] != 0) ? 1u : 0u;
        const uint32_t reqFiHz =
            (args[@"frameInterpTargetHz"] != nil && [args[@"frameInterpTargetHz"] intValue] < 100)
                ? 60u
                : 120u;
        cfg.metalfx_spatial = reqSpatial ? 1 : 0;
        cfg.frame_interp_mode = static_cast<uint8_t>(reqFiMode);
        cfg.pad_fi = 0;
        cfg.frame_interp_target_hz = reqFiHz;
        cfg.max_display_hz = maxHz;

        RBAzaharMetalSessionViewController* vc =
            [[RBAzaharMetalSessionViewController alloc] initWithCoreAPI:gCoreAPI
                                                             renderView:renderView];
        vc.romPath = romPath;
        vc.romTitle = [args[@"gameTitle"] isKindOfClass:NSString.class] ? args[@"gameTitle"] : nil;
        vc.statesDir = statesDir;
        vc.resolutionScale = cfg.resolution_scale;
        vc.metalfxSpatial = (cfg.metalfx_spatial != 0);
        vc.metalfxSpatialSupported = supportsSpatial;
        vc.frameInterpMode = cfg.frame_interp_mode;
        vc.frameInterpTargetHz = cfg.frame_interp_target_hz;
        vc.metalfxFiSupported = supportsFi;
        vc.layoutMode = cfg.layout_mode;
        vc.swapScreens = (cfg.swap_screens != 0);
        vc.showHud = [args[@"showHud"] boolValue];
        __weak __typeof__(self) weakSelf = self;
        vc.onSessionEnded = ^(NSString* reason) {
            __strong __typeof__(weakSelf) s = weakSelf;
            if (!s) return;
            s->_activeVC = nil;
            [s emitEvent:@{@"event" : @"ended", @"reason" : reason ?: @"closed"}];
        };
        vc.onSettingsChanged = ^(NSDictionary<NSString*, id>* payload) {
            __strong __typeof__(weakSelf) s = weakSelf;
            if (s && payload) [s emitEvent:payload];
        };

        UIViewController* presenter = [self topPresentingViewController];
        if (!presenter) {
            AzaharMetalNeutralizeCoreEvents(self);
            gCoreAPI->install_jit(nullptr);
            gCoreAPI->release_render_view();
            result(@{
                @"success" : @NO,
                @"code" : @"NO_PRESENTER",
                @"message" : @"No active root view controller."
            });
            return;
        }
        _activeVC = vc;

        // Unlock portrait BEFORE presentation so a phone already held upright opens in portrait;
        // restored back to the app's own landscape mask strictly inside dismissal completion.
        AzaharMetalOrientationSetGameMask(UIInterfaceOrientationMaskAllButUpsideDown);

        [presenter presentViewController:vc
                                animated:YES
                              completion:^{
                                  // Ensure layoutSubviews has synchronized CAMetalLayer drawableSize
                                  // on the main thread before kicking off Core_Boot asynchronously.
                                  [vc.view layoutIfNeeded];
                                  NSString* romCopy = [romPath copy];
                                  NSString* userCopy = [userDir copy];
                                  NSString* cacheCopy = [cacheDir copy];
                                  NSString* statesCopy = [statesDir copy];
                                  NSString* logCopy = [logPath copy];
                                  NeoAzaharMetalConfig bootCfgCopy = cfg;

                                  dispatch_async(
                                      dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                                          NeoAzaharMetalConfig bootCfg = bootCfgCopy;
                                          bootCfg.user_dir = userCopy.fileSystemRepresentation;
                                          bootCfg.cache_dir = cacheCopy.fileSystemRepresentation;
                                          bootCfg.states_dir = statesCopy.fileSystemRepresentation;
                                          bootCfg.log_path = logCopy.fileSystemRepresentation;
                                          char bootErr[512] = {0};
                                          const int rc =
                                              gCoreAPI->boot(romCopy.fileSystemRepresentation,
                                                             &bootCfg, bootErr, sizeof(bootErr));
                                          NSString* errMsg =
                                              (rc != 0)
                                                  ? ([NSString stringWithUTF8String:bootErr]
                                                         ?: @"AzaharMetalCore boot failed")
                                                  : nil;
                                          // Query effective CPU/JIT state verified by the Core after Load()
                                          // instead of trusting host jitInstalled!
                                          NeoAzaharMetalStats bootStats{};
                                          bootStats.size = sizeof(NeoAzaharMetalStats);
                                          const BOOL haveStats =
                                              (rc == 0 && gCoreAPI->get_stats &&
                                               gCoreAPI->get_stats(&bootStats) != 0);
                                          const BOOL realJitActive =
                                              haveStats &&
                                              ((bootStats.flags & NEO_N3DS_STAT_DYNARMIC_ACTIVE) != 0);
                                          const BOOL realFastInterp =
                                              haveStats &&
                                              ((bootStats.flags & NEO_N3DS_STAT_FASTINTERP_ACTIVE) != 0);
                                          const BOOL realShaderJit =
                                              haveStats &&
                                              ((bootStats.flags & NEO_N3DS_STAT_SHADER_JIT_ACTIVE) != 0);
                                          NSString* cpuModeStr =
                                              realJitActive ? @"dynarmic"
                                                            : (realFastInterp ? @"fastinterp"
                                                                              : @"interpreter");
                                          if (rc != 0) {
                                              AzaharMetalNeutralizeCoreEvents(self);
                                              char shutErr[128] = {0};
                                              gCoreAPI->shutdown(2000, shutErr, sizeof(shutErr));
                                          }
                                          NSString* verStr =
                                              [NSString stringWithUTF8String:gCoreAPI->engine_version]
                                                  ?: @"Azahar-Metal";
                                          dispatch_async(dispatch_get_main_queue(), ^{
                                              if (rc != 0) {
                                                  [vc markClosed];
                                                  [vc restoreGameControllersAndCleanup];
                                                  UIViewController* failPresenter =
                                                      vc.presentingViewController;
                                                  [vc dismissViewControllerAnimated:YES
                                                                         completion:^{
                                                                             [vc restoreOrientationWithPresenter:
                                                                                     failPresenter];
                                                                             gCoreAPI->release_render_view();
                                                                             azahar_metal_jit_arena_release();
                                                                             self->_activeVC = nil;
                                                                             result(@{
                                                                                 @"success" : @NO,
                                                                                 @"code" : @"BOOT_FAILED",
                                                                                 @"message" : errMsg
                                                                             });
                                                                         }];
                                                  return;
                                              }
                                              [vc activateSessionInput];
                                              [vc beginLiveTelemetryWithIdentity:AzaharExtractRomIdentity(romCopy)
                                                                         cpuMode:cpuModeStr];
                                              result(@{
                                                  @"success" : @YES,
                                                  @"jitActive" : @(realJitActive),
                                                  @"shaderJitActive" : @(realShaderJit),
                                                  @"cpuMode" : cpuModeStr,
                                                  @"jitCpuBlocks" : @(bootStats.jit_cpu_blocks),
                                                  @"resolutionScale" : @(bootCfg.resolution_scale),
                                                  @"coreVersion" : verStr
                                              });
                                          });
                                      });
                              }];
        return;
    }

    if ([method isEqualToString:@"stop"]) {
        if (_activeVC) {
            [_activeVC closeSessionWithReason:@"hostStop"];
        }
        result(@{@"success" : @YES});
        return;
    }

    result(FlutterMethodNotImplemented);
}

@end
