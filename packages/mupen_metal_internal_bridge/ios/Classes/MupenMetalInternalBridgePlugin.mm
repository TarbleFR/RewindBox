// Copyright 2026 RewindBox
// Licensed under GPLv2 or any later version.
//
// Host bridge plugin for MupenMetalCore.framework (Standalone Native Apple Metal 4 Nintendo 64 Engine).
// Features:
//   - Lazy dlopen loader for Frameworks/MupenMetalCore.framework (single C ABI symbol)
//   - 32 MiB dual-mapped W^X AArch64 JIT via LibretroJITHelper.appex (+ Cached Interpreter fallback)
//   - Full-screen Nintendo 64 iOS ViewController with CAMetalLayer, AirPlay external display,
//     virtual N64 touch controls (Analog stick, D-Pad, A/B, C-buttons, Z, L/R, Start),
//     4-port MFi/GCController + CoreHaptics Rumble Pak feedback, memory-pressure & background handling
//   - Unified RBPerformanceHudView + LiveDebug telemetry + RewindTranslation + Video Recording
//   - Controller-friendly in-game pause menu with live Metal 4 & GLideN64 Graphics Settings

#import "MupenMetalInternalBridgePlugin.h"
#import "MupenMetalCoreABI.h"
#import "MupenMetalJitArena.h"
#import "MupenMetalJitSession.h"
#import "MupenMetalLocalizationTable.h"

#import <AVFoundation/AVFoundation.h>
#import <CoreHaptics/CoreHaptics.h>
#import <GameController/GameController.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <UIKit/UIKit.h>
#import <external_display/NeoExternalDisplayCoordinator.h>
#import <external_display/NeoExternalRenderHost.h>
#import <objc/runtime.h>
#import <retro_achievements_session/RBRASession.h>
#import <rewind_translation/RewindTranslation.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstddef>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <os/proc.h>

static inline NSString* MMLoc(NSString* _Nullable localeTag, NSString* fr, NSString* en) {
    return MupenMetalLocalized(localeTag, fr, en);
}

static void MupenMetalRelieveHostMemory(const char* stage) {
    [NSURLCache.sharedURLCache removeAllCachedResponses];
    const size_t relieved = malloc_zone_pressure_relief(NULL, 0);
    NSLog(@"[MupenMetal] host-memory(%s): available=%llu malloc_relief=%zu",
          stage ? stage : "",
          (unsigned long long)os_proc_available_memory(),
          relieved);
}

// ============================================================================
// Lazy Framework Loader
// ============================================================================

static void* gMmCoreHandle = nullptr;
static const NeoMupenMetalAPI* gMmCoreAPI = nullptr;
static NSString* gMmCoreLoadError = nil;

static NSString* MupenMetalFrameworkPath(void) {
    NSString* frameworks = NSBundle.mainBundle.privateFrameworksPath;
    if (frameworks.length == 0) return nil;
    return [frameworks stringByAppendingPathComponent:
                           @"MupenMetalCore.framework/MupenMetalCore"];
}

static BOOL MupenMetalLoadCore(NSString* _Nullable* outError) {
    if (gMmCoreAPI) return YES;
    NSString* path = MupenMetalFrameworkPath();
    if (path.length == 0 || ![NSFileManager.defaultManager isReadableFileAtPath:path]) {
        gMmCoreLoadError = @"MupenMetalCore.framework is not bundled in this build.";
        if (outError) *outError = gMmCoreLoadError;
        return NO;
    }
    gMmCoreHandle = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
    if (!gMmCoreHandle) {
        const char* err = dlerror();
        gMmCoreLoadError = [NSString stringWithFormat:@"dlopen failed: %s", err ? err : "unknown"];
        if (outError) *outError = gMmCoreLoadError;
        return NO;
    }
    auto get_api = reinterpret_cast<NeoMupenMetalGetAPIFn>(
        dlsym(gMmCoreHandle, NEO_MUPEN_METAL_GET_API_SYMBOL));
    if (!get_api) {
        gMmCoreLoadError = @"Missing NeoMupenMetal_GetAPI symbol.";
        if (outError) *outError = gMmCoreLoadError;
        return NO;
    }
    const NeoMupenMetalAPI* api = get_api(NEO_MUPEN_METAL_ABI_VERSION);
    const size_t minV1Size =
        offsetof(NeoMupenMetalAPI, notify_memory_pressure) + sizeof(api->notify_memory_pressure);
    if (!api || api->version != NEO_MUPEN_METAL_ABI_VERSION || api->size < minV1Size) {
        gMmCoreLoadError = @"MupenMetalCore ABI version mismatch.";
        if (outError) *outError = gMmCoreLoadError;
        return NO;
    }
    gMmCoreAPI = api;
    return YES;
}

// ============================================================================
// Chain-Safe iOS Portrait/Landscape Orientation Hook
// ============================================================================

typedef UIInterfaceOrientationMask (*MupenMetalOrientationIMP)(
    id, SEL, UIApplication*, UIWindow*);

static UIInterfaceOrientationMask gMupenGameOrientationMask = 0;
static NSMutableSet<NSString*>* gMupenOrientInstalledClasses = nil;
static NSMutableSet<NSValue*>* gMupenOrientInstalledIMPs = nil;
static id<UIApplicationDelegate> gMupenOrientRetainedDelegate = nil;

static SEL MupenMetalOrientationSelector(void) {
    return @selector(application:supportedInterfaceOrientationsForWindow:);
}

static UIInterfaceOrientationMask MupenMetalInfoPlistMask(void) {
    const BOOL iPad = (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad);
    return iPad ? UIInterfaceOrientationMaskAll : UIInterfaceOrientationMaskAllButUpsideDown;
}

static void MupenMetalRememberOrientationIMP(IMP implementation) {
    if (implementation == NULL) return;
    if (gMupenOrientInstalledIMPs == nil) gMupenOrientInstalledIMPs = [NSMutableSet set];
    [gMupenOrientInstalledIMPs addObject:[NSValue valueWithPointer:(const void*)implementation]];
}

static BOOL MupenMetalIsOurOrientationIMP(IMP implementation) {
    if (implementation == NULL || gMupenOrientInstalledIMPs == nil) return NO;
    return [gMupenOrientInstalledIMPs
        containsObject:[NSValue valueWithPointer:(const void*)implementation]];
}

static BOOL MupenMetalInstallOrientationOnClass(Class cls) {
    if (cls == Nil) return NO;
    NSString* name = NSStringFromClass(cls);
    if (gMupenOrientInstalledClasses == nil) gMupenOrientInstalledClasses = [NSMutableSet set];
    if ([gMupenOrientInstalledClasses containsObject:name]) return YES;
    SEL selector = MupenMetalOrientationSelector();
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
        MupenMetalOrientationIMP original =
            reinterpret_cast<MupenMetalOrientationIMP>(method_getImplementation(own));
        if (MupenMetalIsOurOrientationIMP(reinterpret_cast<IMP>(original))) {
            [gMupenOrientInstalledClasses addObject:name];
            return YES;
        }
        replacement = imp_implementationWithBlock(^UIInterfaceOrientationMask(
            id receiver, UIApplication* application, UIWindow* window) {
            const UIInterfaceOrientationMask game = gMupenGameOrientationMask;
            if (game != 0) return game;
            return original(receiver, selector, application, window);
        });
        method_setImplementation(own, replacement);
    } else {
        Method inherited = class_getInstanceMethod(cls, selector);
        MupenMetalOrientationIMP superImpl =
            inherited != NULL
                ? reinterpret_cast<MupenMetalOrientationIMP>(method_getImplementation(inherited))
                : NULL;
        if (superImpl != NULL && MupenMetalIsOurOrientationIMP(reinterpret_cast<IMP>(superImpl))) {
            [gMupenOrientInstalledClasses addObject:name];
            return YES;
        }
        if (inherited != NULL && method_getTypeEncoding(inherited) != NULL) {
            types = method_getTypeEncoding(inherited);
        }
        replacement = imp_implementationWithBlock(^UIInterfaceOrientationMask(
            id receiver, UIApplication* application, UIWindow* window) {
            const UIInterfaceOrientationMask game = gMupenGameOrientationMask;
            if (game != 0) return game;
            if (superImpl != NULL) return superImpl(receiver, selector, application, window);
            return MupenMetalInfoPlistMask();
        });
        if (!class_addMethod(cls, selector, replacement, types)) {
            imp_removeBlock(replacement);
            return NO;
        }
    }
    MupenMetalRememberOrientationIMP(replacement);
    [gMupenOrientInstalledClasses addObject:name];
    return YES;
}

@interface RBMupenMetalOrientationLoader : NSObject
@end

@implementation RBMupenMetalOrientationLoader
+ (void)load {
    Class flutterDelegate = NSClassFromString(@"FlutterAppDelegate");
    if (flutterDelegate != Nil) MupenMetalInstallOrientationOnClass(flutterDelegate);
}
@end

static void MupenMetalOrientationInstall(void) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ MupenMetalOrientationInstall(); });
        return;
    }
    UIApplication* app = UIApplication.sharedApplication;
    id<UIApplicationDelegate> del = app.delegate;
    if (del == nil) return;
    Class cls = [(NSObject*)del class];
    SEL sel = MupenMetalOrientationSelector();
    if ([(NSObject*)del respondsToSelector:sel] &&
        MupenMetalIsOurOrientationIMP(class_getMethodImplementation(cls, sel))) {
        return;
    }
    if (!MupenMetalInstallOrientationOnClass(cls)) return;
    gMupenOrientRetainedDelegate = del;
    app.delegate = nil;
    app.delegate = gMupenOrientRetainedDelegate;
}

static void MupenMetalRefreshOrientations(void) {
    if (@available(iOS 16.0, *)) {
        for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow* w in ((UIWindowScene*)scene).windows) {
                UIViewController* root = w.rootViewController;
                [root setNeedsUpdateOfSupportedInterfaceOrientations];
                UIViewController* p = root.presentedViewController;
                while (p) {
                    [p setNeedsUpdateOfSupportedInterfaceOrientations];
                    p = p.presentedViewController;
                }
            }
        }
    }
}

static void MupenMetalSetGameOrientationMask(UIInterfaceOrientationMask mask) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ MupenMetalSetGameOrientationMask(mask); });
        return;
    }
    if (gMupenGameOrientationMask == mask) return;
    gMupenGameOrientationMask = mask;
    MupenMetalRefreshOrientations();
}

// ============================================================================
// Native CAMetalLayer View
// ============================================================================

@interface RBMupenMetalView : UIView
@property(nonatomic, readonly) CAMetalLayer* metalLayer;
@end

@implementation RBMupenMetalView
+ (Class)layerClass {
    return [CAMetalLayer class];
}
- (CAMetalLayer*)metalLayer {
    return (CAMetalLayer*)self.layer;
}
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = UIColor.blackColor;
        self.opaque = YES;
        self.userInteractionEnabled = NO;
        CAMetalLayer* ml = self.metalLayer;
        ml.pixelFormat = MTLPixelFormatBGRA8Unorm;
        ml.framebufferOnly = NO;
        ml.opaque = YES;
    }
    return self;
}
@end

// ============================================================================
// Virtual Nintendo 64 Touch Overlay
// ============================================================================

@interface RBMupenMetalOverlayView : UIView
@property(nonatomic, copy) void (^onInputChanged)(uint32_t mask, int8_t stickX, int8_t stickY);
@property(nonatomic, copy) void (^onMenuPressed)(void);
@property(nonatomic, copy) void (^onPerformanceTogglePressed)(void);
@property(nonatomic, assign) BOOL controlsHidden;
@property(nonatomic, assign) BOOL hudActive;
- (void)releaseAllTouches;
@end

@implementation RBMupenMetalOverlayView {
    NSMutableArray<UIView*>* _controlViews;
    NSMutableDictionary<NSValue*, NSNumber*>* _buttonMasks;
    UIView* _stickBase;
    UIView* _stickThumb;
    UITouch* _stickTouch;
    int8_t _stickX;
    int8_t _stickY;
    uint32_t _touchButtons;
    UIButton* _menuBtn;
    UIButton* _perfBtn;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.backgroundColor = UIColor.clearColor;
    self.multipleTouchEnabled = YES;
    _controlViews = [NSMutableArray array];
    _buttonMasks = [NSMutableDictionary dictionary];

    _menuBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    if (@available(iOS 13.0, *)) {
        UIImageSymbolConfiguration* cfg =
            [UIImageSymbolConfiguration configurationWithPointSize:17 weight:UIImageSymbolWeightSemibold];
        [_menuBtn setImage:[UIImage systemImageNamed:@"line.3.horizontal" withConfiguration:cfg]
                  forState:UIControlStateNormal];
    } else {
        [_menuBtn setTitle:@"☰" forState:UIControlStateNormal];
    }
    _menuBtn.tintColor = UIColor.whiteColor;
    _menuBtn.accessibilityIdentifier = @"mupen-metal-menu-button";
    _menuBtn.accessibilityLabel = @"RewindBox Menu";
    _menuBtn.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.65];
    _menuBtn.layer.cornerRadius = 22.0;
    _menuBtn.layer.borderColor = [UIColor.whiteColor colorWithAlphaComponent:0.35].CGColor;
    _menuBtn.layer.borderWidth = 1.25;
    [_menuBtn addTarget:self action:@selector(menuTap) forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:_menuBtn];

    _perfBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    if (@available(iOS 13.0, *)) {
        UIImageSymbolConfiguration* cfg =
            [UIImageSymbolConfiguration configurationWithPointSize:17 weight:UIImageSymbolWeightSemibold];
        [_perfBtn setImage:[UIImage systemImageNamed:@"chart.xyaxis.line" withConfiguration:cfg]
                  forState:UIControlStateNormal];
    } else {
        [_perfBtn setTitle:@"FPS" forState:UIControlStateNormal];
    }
    _perfBtn.accessibilityIdentifier = @"mupen-metal-performance-button";
    _perfBtn.accessibilityLabel = @"Performance Graph";
    _perfBtn.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.65];
    _perfBtn.layer.cornerRadius = 22.0;
    _perfBtn.layer.borderWidth = 1.25;
    [_perfBtn addTarget:self action:@selector(perfTap) forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:_perfBtn];
    [self updatePerfButtonAppearance];

    // N64 Analog Control Stick
    _stickBase = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 108, 108)];
    _stickBase.backgroundColor = [UIColor.whiteColor colorWithAlphaComponent:0.12];
    _stickBase.layer.cornerRadius = 54.0;
    _stickBase.layer.borderWidth = 1.5;
    _stickBase.layer.borderColor = [UIColor.whiteColor colorWithAlphaComponent:0.30].CGColor;
    _stickBase.userInteractionEnabled = NO;
    _stickThumb = [[UIView alloc] initWithFrame:CGRectMake(32, 32, 44, 44)];
    _stickThumb.backgroundColor = [UIColor.whiteColor colorWithAlphaComponent:0.38];
    _stickThumb.layer.cornerRadius = 22.0;
    [_stickBase addSubview:_stickThumb];
    [self addSubview:_stickBase];
    [_controlViews addObject:_stickBase];

    auto addPad = ^(NSString* title, uint32_t bit, CGFloat radius, UIColor* accent) {
        UILabel* lbl = [[UILabel alloc] initWithFrame:CGRectZero];
        lbl.text = title;
        lbl.textAlignment = NSTextAlignmentCenter;
        lbl.textColor = [UIColor.whiteColor colorWithAlphaComponent:0.92];
        lbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
        lbl.backgroundColor = [accent colorWithAlphaComponent:0.24];
        lbl.layer.cornerRadius = radius;
        lbl.layer.masksToBounds = YES;
        lbl.layer.borderWidth = 1.1;
        lbl.layer.borderColor = [accent colorWithAlphaComponent:0.55].CGColor;
        lbl.userInteractionEnabled = NO;
        [self addSubview:lbl];
        [self->_controlViews addObject:lbl];
        self->_buttonMasks[[NSValue valueWithNonretainedObject:lbl]] = @(bit);
    };

    UIColor* cYellow = [UIColor colorWithRed:0.98 green:0.82 blue:0.22 alpha:1.0];
    UIColor* aBlue   = [UIColor colorWithRed:0.24 green:0.54 blue:0.98 alpha:1.0];
    UIColor* bGreen  = [UIColor colorWithRed:0.22 green:0.80 blue:0.42 alpha:1.0];
    UIColor* sRed    = [UIColor colorWithRed:0.94 green:0.28 blue:0.28 alpha:1.0];

    addPad(@"A", NEO_N64_BTN_A, 24, aBlue);
    addPad(@"B", NEO_N64_BTN_B, 24, bGreen);
    addPad(@"C▲", NEO_N64_BTN_C_UP, 17, cYellow);
    addPad(@"C▼", NEO_N64_BTN_C_DOWN, 17, cYellow);
    addPad(@"C◀", NEO_N64_BTN_C_LEFT, 17, cYellow);
    addPad(@"C▶", NEO_N64_BTN_C_RIGHT, 17, cYellow);
    addPad(@"▲", NEO_N64_BTN_UP, 12, UIColor.whiteColor);
    addPad(@"▼", NEO_N64_BTN_DOWN, 12, UIColor.whiteColor);
    addPad(@"◀", NEO_N64_BTN_LEFT, 12, UIColor.whiteColor);
    addPad(@"▶", NEO_N64_BTN_RIGHT, 12, UIColor.whiteColor);
    addPad(@"Z", NEO_N64_BTN_Z, 14, UIColor.whiteColor);
    addPad(@"L", NEO_N64_BTN_L, 14, UIColor.whiteColor);
    addPad(@"R", NEO_N64_BTN_R, 14, UIColor.whiteColor);
    addPad(@"START", NEO_N64_BTN_START, 14, sRed);
    return self;
}

- (void)menuTap { if (self.onMenuPressed) self.onMenuPressed(); }
- (void)perfTap { if (self.onPerformanceTogglePressed) self.onPerformanceTogglePressed(); }

- (void)updatePerfButtonAppearance {
    const BOOL on = _hudActive;
    UIColor* tint = on ? UIColor.systemGreenColor : [UIColor colorWithWhite:1.0 alpha:0.85];
    _perfBtn.tintColor = tint;
    _perfBtn.layer.borderColor =
        (on ? [UIColor.systemGreenColor colorWithAlphaComponent:0.65]
            : [UIColor.whiteColor colorWithAlphaComponent:0.35]).CGColor;
}

- (void)setHudActive:(BOOL)hudActive {
    _hudActive = hudActive;
    [self updatePerfButtonAppearance];
}

- (void)setControlsHidden:(BOOL)controlsHidden {
    _controlsHidden = controlsHidden;
    for (UIView* v in _controlViews) v.hidden = controlsHidden;
    if (controlsHidden) [self releaseAllTouches];
}

- (void)releaseAllTouches {
    const BOOL hadInput = (_touchButtons != 0 || _stickX != 0 || _stickY != 0);
    _stickTouch = nil;
    _stickX = 0;
    _stickY = 0;
    _touchButtons = 0;
    _stickThumb.center = CGPointMake(_stickBase.bounds.size.width * 0.5, _stickBase.bounds.size.height * 0.5);
    if (hadInput && self.onInputChanged) {
        self.onInputChanged(0, 0, 0);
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

    const CGFloat topBtnY = safe.top + 8.0;
    _menuBtn.frame = CGRectMake(safe.left + 12.0, topBtnY, 44.0, 44.0);
    _perfBtn.frame = CGRectMake(safe.left + 64.0, topBtnY, 44.0, 44.0);

    if (landscape) {
        const CGFloat leftX = safe.left + 22.0;
        const CGFloat rightX = w - safe.right - 22.0;
        const CGFloat baseY = h - safe.bottom - 148.0;

        _stickBase.frame = CGRectMake(leftX, baseY + 12.0, 108.0, 108.0);
        _stickBase.layer.cornerRadius = 54.0;
        if (!_stickTouch) _stickThumb.center = CGPointMake(54.0, 54.0);

        const CGFloat dpCx = leftX + 162.0;
        const CGFloat dpCy = baseY + 86.0;
        [self viewForBit:NEO_N64_BTN_UP].frame    = CGRectMake(dpCx - 15.0, dpCy - 44.0, 30.0, 30.0);
        [self viewForBit:NEO_N64_BTN_DOWN].frame  = CGRectMake(dpCx - 15.0, dpCy + 14.0, 30.0, 30.0);
        [self viewForBit:NEO_N64_BTN_LEFT].frame  = CGRectMake(dpCx - 44.0, dpCy - 15.0, 30.0, 30.0);
        [self viewForBit:NEO_N64_BTN_RIGHT].frame = CGRectMake(dpCx + 14.0, dpCy - 15.0, 30.0, 30.0);

        // Right cluster: A (bottom-right), B (bottom-left), C-diamond above
        const CGFloat cCx = rightX - 66.0;
        const CGFloat cCy = baseY + 26.0;
        [self viewForBit:NEO_N64_BTN_C_UP].frame    = CGRectMake(cCx - 17.0, cCy - 46.0, 34.0, 34.0);
        [self viewForBit:NEO_N64_BTN_C_DOWN].frame  = CGRectMake(cCx - 17.0, cCy + 12.0, 34.0, 34.0);
        [self viewForBit:NEO_N64_BTN_C_LEFT].frame  = CGRectMake(cCx - 48.0, cCy - 17.0, 34.0, 34.0);
        [self viewForBit:NEO_N64_BTN_C_RIGHT].frame = CGRectMake(cCx + 14.0, cCy - 17.0, 34.0, 34.0);

        [self viewForBit:NEO_N64_BTN_A].frame = CGRectMake(rightX - 56.0, baseY + 86.0, 48.0, 48.0);
        [self viewForBit:NEO_N64_BTN_B].frame = CGRectMake(rightX - 118.0, baseY + 74.0, 48.0, 48.0);

        const CGFloat shY = safe.top + 64.0;
        [self viewForBit:NEO_N64_BTN_Z].frame = CGRectMake(leftX, shY, 64.0, 34.0);
        [self viewForBit:NEO_N64_BTN_L].frame = CGRectMake(leftX + 74.0, shY, 54.0, 30.0);
        [self viewForBit:NEO_N64_BTN_R].frame = CGRectMake(rightX - 64.0, shY, 64.0, 34.0);

        [self viewForBit:NEO_N64_BTN_START].frame = CGRectMake(w * 0.5 - 36.0, h - safe.bottom - 34.0, 72.0, 28.0);
    } else {
        const CGFloat leftX = safe.left + 16.0;
        const CGFloat rightX = w - safe.right - 16.0;
        const CGFloat startY = h - safe.bottom - 34.0;
        const CGFloat deckCy = startY - 92.0;

        _stickBase.frame = CGRectMake(leftX + 6.0, deckCy - 48.0, 96.0, 96.0);
        _stickBase.layer.cornerRadius = 48.0;
        if (!_stickTouch) _stickThumb.center = CGPointMake(48.0, 48.0);

        const CGFloat dpCx = leftX + 54.0;
        const CGFloat dpCy = deckCy - 102.0;
        [self viewForBit:NEO_N64_BTN_UP].frame    = CGRectMake(dpCx - 13.0, dpCy - 36.0, 26.0, 26.0);
        [self viewForBit:NEO_N64_BTN_DOWN].frame  = CGRectMake(dpCx - 13.0, dpCy + 10.0, 26.0, 26.0);
        [self viewForBit:NEO_N64_BTN_LEFT].frame  = CGRectMake(dpCx - 36.0, dpCy - 13.0, 26.0, 26.0);
        [self viewForBit:NEO_N64_BTN_RIGHT].frame = CGRectMake(dpCx + 10.0, dpCy - 13.0, 26.0, 26.0);

        const CGFloat cCx = rightX - 58.0;
        const CGFloat cCy = deckCy - 86.0;
        [self viewForBit:NEO_N64_BTN_C_UP].frame    = CGRectMake(cCx - 15.0, cCy - 42.0, 30.0, 30.0);
        [self viewForBit:NEO_N64_BTN_C_DOWN].frame  = CGRectMake(cCx - 15.0, cCy + 12.0, 30.0, 30.0);
        [self viewForBit:NEO_N64_BTN_C_LEFT].frame  = CGRectMake(cCx - 42.0, cCy - 15.0, 30.0, 30.0);
        [self viewForBit:NEO_N64_BTN_C_RIGHT].frame = CGRectMake(cCx + 12.0, cCy - 15.0, 30.0, 30.0);

        [self viewForBit:NEO_N64_BTN_A].frame = CGRectMake(rightX - 52.0, deckCy + 6.0, 46.0, 46.0);
        [self viewForBit:NEO_N64_BTN_B].frame = CGRectMake(rightX - 108.0, deckCy - 6.0, 46.0, 46.0);

        const CGFloat shY = deckCy - 166.0;
        [self viewForBit:NEO_N64_BTN_Z].frame = CGRectMake(leftX, shY, 58.0, 30.0);
        [self viewForBit:NEO_N64_BTN_L].frame = CGRectMake(leftX + 66.0, shY, 50.0, 30.0);
        [self viewForBit:NEO_N64_BTN_R].frame = CGRectMake(rightX - 58.0, shY, 58.0, 30.0);

        [self viewForBit:NEO_N64_BTN_START].frame = CGRectMake(w * 0.5 - 36.0, startY, 72.0, 26.0);
    }
}

- (UIView*)hitTest:(CGPoint)point withEvent:(UIEvent*)event {
    (void)event;
    if (!_menuBtn.hidden && CGRectContainsPoint(CGRectInset(_menuBtn.frame, -6, -6), point)) return _menuBtn;
    if (!_perfBtn.hidden && CGRectContainsPoint(CGRectInset(_perfBtn.frame, -6, -6), point)) return _perfBtn;
    if (self.controlsHidden) return nil;
    if (CGRectContainsPoint(CGRectInset(_stickBase.frame, -14, -14), point)) return self;
    for (NSValue* key in _buttonMasks) {
        UIView* v = (UIView*)key.nonretainedObjectValue;
        if (!v.hidden && CGRectContainsPoint(CGRectInset(v.frame, -8, -8), point)) return self;
    }
    return nil;
}

- (void)recomputeTouches:(NSSet<UITouch*>*)allTouches {
    uint32_t mask = 0;
    BOOL stickAlive = NO;
    const CGPoint stickCenter = _stickBase.center;
    const CGFloat maxRadius = MAX(24.0, _stickBase.bounds.size.width * 0.46);

    for (UITouch* t in allTouches) {
        if (t.view != self) continue;
        if (t.phase == UITouchPhaseEnded || t.phase == UITouchPhaseCancelled) continue;
        const CGPoint pt = [t locationInView:self];

        if (_stickTouch == nil && CGRectContainsPoint(CGRectInset(_stickBase.frame, -14, -14), pt)) {
            _stickTouch = t;
        }
        if (t == _stickTouch) {
            stickAlive = YES;
            CGFloat dx = pt.x - stickCenter.x;
            CGFloat dy = pt.y - stickCenter.y;
            const CGFloat dist = hypot(dx, dy);
            if (dist > maxRadius) {
                dx = dx * maxRadius / dist;
                dy = dy * maxRadius / dist;
            }
            _stickThumb.center = CGPointMake(_stickBase.bounds.size.width * 0.5 + dx,
                                             _stickBase.bounds.size.height * 0.5 + dy);
            // N64 analog convention: X right positive (-127..127), Y up positive (-127..127)
            _stickX = (int8_t)std::clamp<int>((int)std::lround((dx / maxRadius) * 127.0), -127, 127);
            _stickY = (int8_t)std::clamp<int>((int)std::lround((-dy / maxRadius) * 127.0), -127, 127);
            continue;
        }

        for (NSValue* key in _buttonMasks) {
            UIView* v = (UIView*)key.nonretainedObjectValue;
            if (!v.hidden && CGRectContainsPoint(CGRectInset(v.frame, -8, -8), pt)) {
                mask |= _buttonMasks[key].unsignedIntValue;
            }
        }
    }

    if (!stickAlive && _stickTouch != nil) {
        _stickTouch = nil;
        _stickX = 0;
        _stickY = 0;
        _stickThumb.center = CGPointMake(_stickBase.bounds.size.width * 0.5,
                                         _stickBase.bounds.size.height * 0.5);
    }

    _touchButtons = mask;
    if (self.onInputChanged) {
        self.onInputChanged(_touchButtons, _stickX, _stickY);
    }
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event { [self recomputeTouches:event.allTouches]; }
- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event { [self recomputeTouches:event.allTouches]; }
- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event { [self recomputeTouches:event.allTouches]; }
- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event { [self recomputeTouches:event.allTouches]; }

@end

// ============================================================================
// Controller-Friendly Native In-Game Pause Menu
// ============================================================================

@interface RBMupenMetalMenuRow : NSObject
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

@implementation RBMupenMetalMenuRow
+ (instancetype)rowWithTitle:(NSString*)title
                      detail:(nullable NSString*)detail
                 destructive:(BOOL)destructive
                     handler:(void (^)(void))handler {
    RBMupenMetalMenuRow* r = [[RBMupenMetalMenuRow alloc] init];
    r.title = title;
    r.detail = detail;
    r.destructive = destructive;
    r.handler = handler;
    return r;
}
@end

@interface RBMupenMetalMenuViewController : UITableViewController
@property(nonatomic, copy) NSArray<NSDictionary*>* sections;
@property(nonatomic, copy) NSString* localeTag;
@property(nonatomic, copy) void (^onResume)(void);
@property(nonatomic, copy) void (^onQuit)(void);
@property(nonatomic, copy, nullable) void (^onWillAppear)(void);
@end

@implementation RBMupenMetalMenuViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    return self;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (self.onWillAppear) self.onWillAppear();
}

- (void)viewDidLoad {
    [super viewDidLoad];
    if (self.title.length == 0) self.title = @"Mupen64Plus Metal 4";
    if (self.navigationController == nil || self.navigationController.viewControllers.count <= 1) {
        self.navigationItem.leftBarButtonItem =
            [[UIBarButtonItem alloc] initWithTitle:MMLoc(self.localeTag, @"Quitter", @"Quit")
                                             style:UIBarButtonItemStylePlain
                                            target:self
                                            action:@selector(quitTapped)];
        self.navigationItem.leftBarButtonItem.tintColor = UIColor.systemRedColor;
    }
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:MMLoc(self.localeTag, @"Reprendre", @"Resume")
                                         style:UIBarButtonItemStyleDone
                                        target:self
                                        action:@selector(resumeTapped)];
    self.tableView.backgroundColor = [UIColor colorWithRed:0.08 green:0.08 blue:0.10 alpha:1.0];
    self.tableView.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.12];
}

- (void)quitTapped { if (self.onQuit) self.onQuit(); }
- (void)resumeTapped { if (self.onResume) self.onResume(); }

- (NSInteger)numberOfSectionsInTableView:(UITableView*)tableView {
    (void)tableView;
    return (NSInteger)self.sections.count;
}
- (NSInteger)tableView:(UITableView*)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    return (NSInteger)[self.sections[(NSUInteger)section][@"rows"] count];
}
- (NSString*)tableView:(UITableView*)tableView titleForHeaderInSection:(NSInteger)section {
    (void)tableView;
    return self.sections[(NSUInteger)section][@"title"];
}
- (NSString*)tableView:(UITableView*)tableView titleForFooterInSection:(NSInteger)section {
    (void)tableView;
    return self.sections[(NSUInteger)section][@"footer"];
}
- (UITableViewCell*)tableView:(UITableView*)tableView cellForRowAtIndexPath:(NSIndexPath*)indexPath {
    static NSString* const kCellId = @"MMMenuCell";
    UITableViewCell* cell = [tableView dequeueReusableCellWithIdentifier:kCellId];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:kCellId];
        cell.backgroundColor = [UIColor colorWithRed:0.13 green:0.13 blue:0.16 alpha:1.0];
        cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        cell.detailTextLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightRegular];
        cell.detailTextLabel.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
    }
    RBMupenMetalMenuRow* row = self.sections[(NSUInteger)indexPath.section][@"rows"][(NSUInteger)indexPath.row];
    cell.textLabel.text = row.title;
    cell.detailTextLabel.text = row.detail;
    if (row.disabled) {
        cell.textLabel.textColor = [UIColor colorWithWhite:0.45 alpha:1.0];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if (row.destructive) {
        cell.textLabel.textColor = UIColor.systemRedColor;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    } else {
        cell.textLabel.textColor = UIColor.whiteColor;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    }
    cell.accessoryType = row.checked ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    cell.tintColor = UIColor.systemBlueColor;
    return cell;
}
- (void)tableView:(UITableView*)tableView didSelectRowAtIndexPath:(NSIndexPath*)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    RBMupenMetalMenuRow* row = self.sections[(NSUInteger)indexPath.section][@"rows"][(NSUInteger)indexPath.row];
    if (row.disabled) return;
    if (row.handler) row.handler();
}
@end

// ============================================================================
// Main Native Nintendo 64 Session ViewController
// ============================================================================

@interface RBMupenMetalSessionViewController : UIViewController <NeoExternalRenderHost>
@property(nonatomic, assign, readonly) const NeoMupenMetalAPI* api;
@property(nonatomic, strong, readonly) RBMupenMetalView* metalView;
@property(nonatomic, copy) NSString* romPath;
@property(nonatomic, copy) NSString* contentName;
@property(nonatomic, copy) NSString* romTitle;
@property(nonatomic, copy) NSString* statesDir;
@property(nonatomic, copy) NSString* cacheDir;
@property(nonatomic, copy) NSString* logPath;
@property(nonatomic, copy) NSString* localeTag;
@property(nonatomic, copy, nullable) NSDictionary* achievementConfiguration;
@property(nonatomic, assign) NeoMupenMetalGraphicsConfig graphicsConfig;
@property(nonatomic, assign) BOOL showHud;
@property(nonatomic, assign) BOOL rumbleEnabled;
@property(nonatomic, assign) BOOL metalfxSpatialSupported;
@property(nonatomic, assign) BOOL metalfxFiSupported;
@property(nonatomic, copy, nullable) void (^onSettingsChanged)(NSDictionary<NSString*, id>* payload);
@property(nonatomic, copy, nullable) void (^onPrepareShutdown)(void (^completion)(void));
@property(nonatomic, copy, nullable) void (^onSessionEnded)(NSString* reason);

- (instancetype)initWithCoreAPI:(const NeoMupenMetalAPI*)api;
- (void)activateSessionInput;
- (void)applyExternalGraphicsConfig:(NeoMupenMetalGraphicsConfig)cfg;
- (void)closeSessionWithReason:(NSString*)reason;
@end

@implementation RBMupenMetalSessionViewController {
    UIView* _renderPlaceholder;
    RBMupenMetalOverlayView* _overlay;
    RBPerformanceHudView* _perfOverlay;
    RBGpuDvfsEstimator* _gpuDvfsEstimator;
    UILabel* _toastLabel;
    NSTimer* _hudTimer;
    CADisplayLink* _proMotionLink;
    double _observedDisplayHz;

    CHHapticEngine* _hapticEngine;
    RBTranslationSessionHandle* _translation;
    uint64_t _liveTelemetryGen;
    uint32_t _liveTelemetryTick;

    NSMutableArray* _assignedPads;
    NSMapTable<GCController*, id>* _savedHandlers;
    uint32_t _padButtons[4];
    int8_t _padStickX[4];
    int8_t _padStickY[4];
    uint32_t _touchButtons;
    int8_t _touchStickX;
    int8_t _touchStickY;

    BOOL _menuOpen;
    BOOL _menuChordHeld;
    BOOL _fastForward;
    BOOL _closing;
    BOOL _orientationRestored;
    BOOL _externalDisplayActive;
    NSUInteger _activeCheatsCount;
    int _virtualControlsMode; // 0=Auto, 1=Visible, 2=Hidden
    UINavigationController* _menuNav;
    RBMupenMetalMenuViewController* _menuRoot;
}

- (instancetype)initWithCoreAPI:(const NeoMupenMetalAPI*)api {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _api = api;
        _metalView = [[RBMupenMetalView alloc] initWithFrame:RBFoldableInitialBoundsForView(nil)];
        _rumbleEnabled = YES;
        _virtualControlsMode = 0;
        self.modalPresentationStyle = UIModalPresentationFullScreen;
    }
    return self;
}

- (UIView*)renderView { return _metalView; }
- (UIView*)placeholderView { return _renderPlaceholder; }
- (BOOL)fixedDrawable { return NO; }

- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskAllButUpsideDown;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;

    _renderPlaceholder = [[UIView alloc] initWithFrame:self.view.bounds];
    _renderPlaceholder.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _renderPlaceholder.backgroundColor = UIColor.blackColor;
    [self.view addSubview:_renderPlaceholder];

    _metalView.frame = _renderPlaceholder.bounds;
    _metalView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_renderPlaceholder addSubview:_metalView];

    _overlay = [[RBMupenMetalOverlayView alloc] initWithFrame:self.view.bounds];
    _overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _overlay.hudActive = self.showHud;
    __weak __typeof__(self) weakSelf = self;
    _overlay.onInputChanged = ^(uint32_t mask, int8_t sx, int8_t sy) {
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s || s->_closing) return;
        s->_touchButtons = mask;
        s->_touchStickX = sx;
        s->_touchStickY = sy;
        [s pushInputForPort:0];
    };
    _overlay.onMenuPressed = ^{ [weakSelf openQuickMenu]; };
    _overlay.onPerformanceTogglePressed = ^{ [weakSelf toggleHudVisibility]; };
    [self.view addSubview:_overlay];

    _perfOverlay = [[RBPerformanceHudView alloc] initWithFrame:CGRectZero];
    _perfOverlay.engineName = @"Mupen Metal 4";
    _perfOverlay.localeIdentifier = self.localeTag;
    _perfOverlay.hidden = !self.showHud;
    [self.view addSubview:_perfOverlay];
    _gpuDvfsEstimator = [[RBGpuDvfsEstimator alloc] init];

    _toastLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _toastLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    _toastLabel.textColor = UIColor.whiteColor;
    _toastLabel.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.78];
    _toastLabel.textAlignment = NSTextAlignmentCenter;
    _toastLabel.layer.cornerRadius = 10.0;
    _toastLabel.layer.masksToBounds = YES;
    _toastLabel.alpha = 0.0;
    _toastLabel.userInteractionEnabled = NO;
    [self.view addSubview:_toastLabel];

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(appWillResignActive)
                                                 name:UIApplicationWillResignActiveNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(appDidBecomeActive)
                                                 name:UIApplicationDidBecomeActiveNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(appDidReceiveMemoryWarning)
                                                 name:UIApplicationDidReceiveMemoryWarningNotification object:nil];

    [self updateSurfaceMetrics];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    const UIEdgeInsets safe = self.view.safeAreaInsets;
    const CGFloat hudW = MIN(264.0, self.view.bounds.size.width - safe.left - safe.right - 24.0);
    _perfOverlay.frame = CGRectMake(self.view.bounds.size.width - safe.right - hudW - 12.0,
                                    safe.top + 8.0, hudW, 84.0);
    _toastLabel.frame = CGRectMake(self.view.bounds.size.width * 0.5 - 140.0,
                                   safe.top + 56.0, 280.0, 32.0);
    if (!_externalDisplayActive) {
        [self updateSurfaceMetrics];
    }
    if (_translation) {
        [_translation setNeedsLayoutUpdate];
    }
}

- (void)updateSurfaceMetrics {
    if (_closing || !_api || !_api->resize_surface) return;
    const CGFloat scale = RBFoldableNativeScaleForView(self.view);
    _metalView.contentScaleFactor = scale;
    _metalView.metalLayer.contentsScale = scale;
    const CGSize pts = _metalView.bounds.size;
    if (pts.width < 1.0 || pts.height < 1.0) return;
    const uint32_t pxW = (uint32_t)std::lround(pts.width * scale);
    const uint32_t pxH = (uint32_t)std::lround(pts.height * scale);
    const uint32_t portrait = (pts.height > pts.width) ? 1u : 0u;
    const uint32_t maxHz = (uint32_t)std::max<NSInteger>(60, RBFoldableMaxRefreshRateForView(self.view));
    _metalView.metalLayer.drawableSize = CGSizeMake(pxW, pxH);
    _api->resize_surface(pxW, pxH, portrait, maxHz);
}

- (void)externalSurfaceDidChange:(CGSize)pointSize scale:(CGFloat)scale {
    if (_closing || !_api || !_api->resize_surface) return;
    if (pointSize.width > 1.0 && pointSize.height > 1.0) {
        _externalDisplayActive = YES;
        const CGFloat sc = (scale > 0.5) ? scale : 2.0;
        _metalView.contentScaleFactor = sc;
        _metalView.metalLayer.contentsScale = sc;
        const uint32_t pxW = (uint32_t)std::lround(pointSize.width * sc);
        const uint32_t pxH = (uint32_t)std::lround(pointSize.height * sc);
        _metalView.metalLayer.drawableSize = CGSizeMake(pxW, pxH);
        _api->resize_surface(pxW, pxH, 0u, 60u);
    } else {
        _externalDisplayActive = NO;
        [self updateSurfaceMetrics];
    }
}

- (void)externalDisplayDidChange:(BOOL)active {
    _externalDisplayActive = active;
    if (!active) [self updateSurfaceMetrics];
}

- (void)showToast:(NSString*)message {
    if (!message.length) return;
    _toastLabel.text = message;
    _toastLabel.alpha = 1.0;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(hideToast) object:nil];
    [self performSelector:@selector(hideToast) withObject:nil afterDelay:2.0];
}

- (void)hideToast {
    [UIView animateWithDuration:0.25 animations:^{ self->_toastLabel.alpha = 0.0; }];
}

- (void)activateSessionInput {
    [NeoExternalDisplayCoordinator.shared attachRenderHost:self];
    [self setupControllers];
    [self setupHaptics];
    [self updateProMotionLink];

    __weak __typeof__(self) weakSelf = self;
    _translation = [RBTranslationSessionHandle
        attachWithEngineId:@"mupen_metal"
                    gameId:self.contentName
                 gameTitle:self.romTitle
                    locale:self.localeTag
          overlayContainer:_overlay
        renderViewProvider:^UIView* {
            __strong __typeof__(weakSelf) s = weakSelf;
            return s ? s->_metalView : nil;
        }
        screenDescriptorsProvider:^NSArray<RBTranslationScreenDescriptor*>* {
            return @[ [RBTranslationScreenDescriptor screenWithIndex:0
                                                          sourceRect:CGRectMake(0, 0, 1, 1)
                                                          outputRect:CGRectMake(0, 0, 1, 1)
                                                       rotationSteps:0] ];
        }];

    _liveTelemetryGen = RBLiveTelemetryBeginSession(
        @"mupen_metal", @"metal4", self.contentName, self.romTitle,
        @"Diagnostics/N64/MupenMetal/session.log", @"fps,frametime,thermal,memory");

    _hudTimer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                 target:self
                                               selector:@selector(refreshHud)
                                               userInfo:nil
                                                repeats:YES];
}

- (void)onProMotionTick:(CADisplayLink*)link {
    const CFTimeInterval dt = link.targetTimestamp - link.timestamp;
    if (dt > 0.002 && dt < 0.1) _observedDisplayHz = 1.0 / dt;
}

- (void)updateProMotionLink {
    const NSInteger maxFps = RBFoldableMaxRefreshRateForView(self.isViewLoaded ? self.view : nil);
    const BOOL wantHighHz = !_closing &&
                            (self.graphicsConfig.frame_interp_mode != NEO_N64_FI_OFF) &&
                            (self.graphicsConfig.frame_interp_target_hz >= 100) &&
                            (maxFps >= 100);
    if (wantHighHz) {
        if (!_proMotionLink) {
            _proMotionLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(onProMotionTick:)];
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

- (void)setupHaptics {
    if (!self.rumbleEnabled || !CHHapticEngine.capabilitiesForHardware.supportsHaptics) {
        if (_hapticEngine) {
            [_hapticEngine stopWithCompletionHandler:nil];
            _hapticEngine = nil;
        }
        if (_api && _api->set_rumble_callback) {
            _api->set_rumble_callback(nullptr, nullptr);
        }
        return;
    }
    if (!_hapticEngine) {
        _hapticEngine = [[CHHapticEngine alloc] initAndReturnError:nil];
    }
    [_hapticEngine startAndReturnError:nil];
    if (_api && _api->set_rumble_callback) {
        _api->set_rumble_callback([](void* ud, uint32_t port, uint8_t active) {
            if (port != 0 || active == 0) return;
            RBMupenMetalSessionViewController* vc = (__bridge RBMupenMetalSessionViewController*)ud;
            if (!vc || vc->_closing || !vc.rumbleEnabled || !vc->_hapticEngine) return;
            @try {
                CHHapticEventParameter* pInt = [[CHHapticEventParameter alloc]
                    initWithParameterID:CHHapticEventParameterIDHapticIntensity value:0.75f];
                CHHapticEventParameter* pShp = [[CHHapticEventParameter alloc]
                    initWithParameterID:CHHapticEventParameterIDHapticSharpness value:0.35f];
                CHHapticEvent* ev = [[CHHapticEvent alloc]
                    initWithEventType:CHHapticEventTypeHapticTransient parameters:@[pInt, pShp] relativeTime:0];
                CHHapticPattern* pat = [[CHHapticPattern alloc] initWithEvents:@[ev] parameters:@[] error:nil];
                id<CHHapticPatternPlayer> pl = [vc->_hapticEngine createPlayerWithPattern:pat error:nil];
                [pl startAtTime:CHHapticTimeImmediate error:nil];
            } @catch (NSException*) {
            }
        }, (__bridge void*)self);
    }
}

- (void)setupControllers {
    if (!_assignedPads) {
        _assignedPads = [NSMutableArray arrayWithCapacity:4];
        for (int i = 0; i < 4; ++i) {
            [_assignedPads addObject:[NSNull null]];
            _padButtons[i] = 0;
            _padStickX[i] = 0;
            _padStickY[i] = 0;
        }
    }
    if (!_savedHandlers) _savedHandlers = [NSMapTable strongToStrongObjectsMapTable];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(controllersChanged)
                                                 name:GCControllerDidConnectNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(controllersChanged)
                                                 name:GCControllerDidDisconnectNotification object:nil];
    [self controllersChanged];
}

- (void)restoreGameControllersAndCleanup {
    for (uint32_t p = 0; p < 4; ++p) {
        _padButtons[p] = 0;
        _padStickX[p] = 0;
        _padStickY[p] = 0;
        [self pushInputForPort:p];
    }
    for (GCController* ctrl in GCController.controllers) {
        if (ctrl.extendedGamepad) {
            id saved = [_savedHandlers objectForKey:ctrl];
            if (saved && saved != [NSNull null]) {
                ctrl.extendedGamepad.valueChangedHandler = (GCExtendedGamepadValueChangedHandler)saved;
            } else {
                ctrl.extendedGamepad.valueChangedHandler = nil;
            }
        }
    }
    [_savedHandlers removeAllObjects];
    for (NSUInteger i = 0; i < _assignedPads.count; ++i) _assignedPads[i] = [NSNull null];
}

- (void)updateOverlayControlsVisibility {
    BOOL hasPad = NO;
    for (id entry in _assignedPads) {
        if ([entry isKindOfClass:GCController.class]) { hasPad = YES; break; }
    }
    if (_virtualControlsMode == 1) {
        _overlay.controlsHidden = NO;
    } else if (_virtualControlsMode == 2) {
        _overlay.controlsHidden = YES;
    } else {
        _overlay.controlsHidden = hasPad;
    }
}

- (void)controllersChanged {
    NSArray<GCController*>* pads = GCController.controllers;
    NSSet<GCController*>* liveSet = [NSSet setWithArray:pads];

    for (uint32_t port = 0; port < 4; ++port) {
        id entry = _assignedPads[port];
        if ([entry isKindOfClass:GCController.class] && ![liveSet containsObject:(GCController*)entry]) {
            [_savedHandlers removeObjectForKey:(GCController*)entry];
            _assignedPads[port] = [NSNull null];
            _padButtons[port] = 0;
            _padStickX[port] = 0;
            _padStickY[port] = 0;
            [self pushInputForPort:port];
            if (port > 0 && _api && _api->set_controller_connected) {
                _api->set_controller_connected(port, 0);
            }
        }
    }

    for (GCController* ctrl in pads) {
        if (!ctrl.extendedGamepad) continue;
        BOOL exists = NO;
        for (uint32_t port = 0; port < 4; ++port) {
            if (_assignedPads[port] == ctrl) { exists = YES; break; }
        }
        if (exists) continue;
        for (uint32_t port = 0; port < 4; ++port) {
            if (_assignedPads[port] == [NSNull null]) {
                _assignedPads[port] = ctrl;
                ctrl.playerIndex = (GCControllerPlayerIndex)port;
                if (_api && _api->set_controller_connected) {
                    _api->set_controller_connected(port, 1);
                }
                break;
            }
        }
    }

    [self updateOverlayControlsVisibility];

    __weak __typeof__(self) weakSelf = self;
    for (uint32_t port = 0; port < 4; ++port) {
        id entry = _assignedPads[port];
        if (![entry isKindOfClass:GCController.class]) continue;
        GCController* ctrl = (GCController*)entry;
        GCExtendedGamepad* gp = ctrl.extendedGamepad;
        if (!gp) continue;
        if (![_savedHandlers objectForKey:ctrl]) {
            id prev = gp.valueChangedHandler ? (id)[gp.valueChangedHandler copy] : [NSNull null];
            [_savedHandlers setObject:prev forKey:ctrl];
        }
        gp.valueChangedHandler = ^(GCExtendedGamepad* g, GCControllerElement*) {
            __strong __typeof__(weakSelf) s = weakSelf;
            if (!s || s->_closing) return;

            const BOOL menuChord = RBMenuGamepadShortcutMatchesPad(g);
            const BOOL menuEdge = menuChord && !s->_menuChordHeld;
            s->_menuChordHeld = menuChord;
            if (menuEdge) {
                for (uint32_t p = 0; p < 4; ++p) {
                    s->_padButtons[p] = 0;
                    s->_padStickX[p] = 0;
                    s->_padStickY[p] = 0;
                    [s pushInputForPort:p];
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (s->_menuOpen) [s closeQuickMenuAndResume];
                    else [s openQuickMenu];
                });
                return;
            }
            if (s->_menuOpen) return;

            uint32_t m = 0;
            if (g.buttonA.pressed) m |= NEO_N64_BTN_A;
            if (g.buttonB.pressed || g.buttonX.pressed) m |= NEO_N64_BTN_B;
            if (g.buttonY.pressed) m |= NEO_N64_BTN_C_LEFT;
            if (g.dpad.up.pressed || g.dpad.yAxis.value > 0.35f)     m |= NEO_N64_BTN_UP;
            if (g.dpad.down.pressed || g.dpad.yAxis.value < -0.35f)  m |= NEO_N64_BTN_DOWN;
            if (g.dpad.left.pressed || g.dpad.xAxis.value < -0.35f)  m |= NEO_N64_BTN_LEFT;
            if (g.dpad.right.pressed || g.dpad.xAxis.value > 0.35f)  m |= NEO_N64_BTN_RIGHT;
            if (g.leftShoulder.pressed) m |= NEO_N64_BTN_L;
            if (g.rightShoulder.pressed || g.rightTrigger.value > 0.25f) m |= NEO_N64_BTN_R;
            if (g.leftTrigger.value > 0.25f) m |= NEO_N64_BTN_Z;
            if (g.buttonMenu.pressed) m |= NEO_N64_BTN_START;

            // Right analog stick -> N64 C-Buttons
            const float rx = g.rightThumbstick.xAxis.value;
            const float ry = g.rightThumbstick.yAxis.value;
            if (rx < -0.35f) m |= NEO_N64_BTN_C_LEFT;
            if (rx >  0.35f) m |= NEO_N64_BTN_C_RIGHT;
            if (ry >  0.35f) m |= NEO_N64_BTN_C_UP;
            if (ry < -0.35f) m |= NEO_N64_BTN_C_DOWN;

            s->_padButtons[port] = m;
            s->_padStickX[port] = (int8_t)std::clamp<int>((int)std::lround(g.leftThumbstick.xAxis.value * 127.0f), -127, 127);
            s->_padStickY[port] = (int8_t)std::clamp<int>((int)std::lround(g.leftThumbstick.yAxis.value * 127.0f), -127, 127);
            [s pushInputForPort:port];
        };
    }
}

- (void)pushInputForPort:(uint32_t)port {
    if (_closing || !_api || !_api->set_controller_state || port >= 4) return;
    uint32_t mask = _padButtons[port];
    int8_t sx = _padStickX[port];
    int8_t sy = _padStickY[port];
    if (port == 0) {
        mask |= _touchButtons;
        if (std::abs(int(sx)) < 8 && std::abs(int(sy)) < 8) {
            sx = _touchStickX;
            sy = _touchStickY;
        }
    }
    _api->set_controller_state(port, mask, sx, sy);
}

- (void)toggleHudVisibility {
    self.showHud = !self.showHud;
    _perfOverlay.hidden = !self.showHud;
    _overlay.hudActive = self.showHud;
    if (!self.showHud) {
        [_perfOverlay reset];
        [_gpuDvfsEstimator reset];
    }
    if (self.onSettingsChanged) {
        self.onSettingsChanged(@{@"event": @"settingsChanged", @"showHud": @(self.showHud)});
    }
}

- (void)refreshHud {
    if (_closing || !_api || !_api->get_stats) return;
    const BOOL wantOverlay = !_perfOverlay.hidden;
    const BOOL wantTelemetry =
        (_liveTelemetryGen != 0 && RBLiveTelemetryIsCaptureActive(@"mupen_metal") && ((++_liveTelemetryTick % 2) == 0));
    if (!wantOverlay && !wantTelemetry) return;

    NeoMupenMetalStats st{};
    st.struct_size = sizeof(st);
    st.gpu_ms = -1.0;
    st.present_gpu_ms = -1.0;
    _api->get_stats(&st);

    const BOOL hasGpuTiming =
        (st.struct_size >= offsetof(NeoMupenMetalStats, present_gpu_ms) + sizeof(st.present_gpu_ms));
    const double rawGpuMs = (hasGpuTiming && std::isfinite(st.gpu_ms) && st.gpu_ms > 0.0) ? st.gpu_ms : -1.0;
    const double refPresentMs =
        (hasGpuTiming && std::isfinite(st.present_gpu_ms) && st.present_gpu_ms > 0.0) ? st.present_gpu_ms : -1.0;

    const double targetFps = st.is_pal ? 50.0 : 60.0;
    const double speedPct = (targetFps > 1.0 && st.native_fps > 0.0)
                                ? std::min(999.0, (st.native_fps / targetFps) * 100.0)
                                : 0.0;

    if (wantTelemetry) {
        NSMutableDictionary* payload = [@{
            @"rom_name": st.rom_internal_name[0] ? @(st.rom_internal_name) : @"",
            @"rom_crc": st.rom_crc[0] ? @(st.rom_crc) : @"",
            @"native_fps": @(round(st.native_fps * 100.0) / 100.0),
            @"presented_fps": @(round(st.presented_fps * 100.0) / 100.0),
            @"interpolated_fps": @(round(st.interpolated_fps * 100.0) / 100.0),
            @"frame_time_ms": @(round(st.frame_time_ms * 1000.0) / 1000.0),
            @"frame_time_p95_ms": @(round(st.frame_time_p95_ms * 1000.0) / 1000.0),
            @"internal_width": @(st.internal_width),
            @"internal_height": @(st.internal_height),
            @"output_width": @(st.output_width),
            @"output_height": @(st.output_height),
            @"shader_count": @(st.shader_count),
            @"pipeline_count": @(st.pipeline_count),
            @"draw_calls_per_frame": @(st.draw_calls_per_frame),
            @"memory_footprint_mb": @(st.memory_footprint_mb),
            @"thermal_state": @(st.thermal_state),
            @"metal4_active": @(st.metal4_active != 0),
            @"metalfx_spatial_active": @(st.metalfx_spatial_active != 0),
            @"fi_active": @(st.fi_active != 0),
            @"jit_active": @(st.jit_active != 0),
            @"cpu_mode": st.cpu_mode_name[0] ? @(st.cpu_mode_name) : @"",
            @"rsp_mode": st.rsp_mode_name[0] ? @(st.rsp_mode_name) : @"",
        } mutableCopy];
        if (rawGpuMs > 0.0) {
            payload[@"gpu_ms"] = @(round(rawGpuMs * 1000.0) / 1000.0);
        }
        NSData* d = [NSJSONSerialization dataWithJSONObject:payload options:NSJSONWritingSortedKeys error:nil];
        if (d) {
            NSString* js = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
            RBLiveTelemetryEmitEvent(_liveTelemetryGen, @"telemetry_window", js, @"moltenvk");
        }
    }

    if (!wantOverlay) return;
    RBPerformanceHudSnapshot* snap = [[RBPerformanceHudSnapshot alloc] init];
    snap.engineName = @"Mupen Metal 4";
    snap.fps = st.native_fps;
    if (st.fi_active != 0 && st.presented_fps > st.native_fps + 1.0) {
        snap.presentedFps = st.presented_fps;
    }
    snap.targetFps = targetFps;
    snap.displayRefreshHz = (_proMotionLink && !_proMotionLink.paused && _observedDisplayHz > 1.0)
                                ? _observedDisplayHz : 60.0;
    snap.speedPercent = speedPct;
    NSString* res = [NSString stringWithFormat:@"%u×%s%s",
                     std::max<uint32_t>(1u, self.graphicsConfig.resolution_scale),
                     st.metalfx_spatial_active ? " MFX" : "",
                     st.fi_active ? " FI" : ""];
    snap.resolutionText = res;
    snap.cpuModeText = st.jit_active ? @"JIT"
                                     : (self.graphicsConfig.cpu_mode == NEO_N64_CPU_PURE_INTERP ? @"INT" : @"CINT");
    snap.graphicsApiText = st.metal4_active ? @"M4" : @"M3";
    snap.gpuMs = rawGpuMs;
    if (rawGpuMs > 0.0 && refPresentMs > 0.0 && st.native_fps >= 5.0) {
        const uint64_t cfgKey =
            ((uint64_t)(st.output_width & 0xFFFFu)) |
            ((uint64_t)(st.output_height & 0xFFFFu) << 16) |
            ((uint64_t)(self.graphicsConfig.post_filter & 0xFu) << 32) |
            ((uint64_t)(self.graphicsConfig.aspect_mode & 0xFu) << 36) |
            ((uint64_t)(st.metalfx_spatial_active ? 1u : 0u) << 40) |
            ((uint64_t)(st.fi_active ? 1u : 0u) << 41) |
            ((uint64_t)(st.metal4_active ? 1u : 0u) << 42);
        [_gpuDvfsEstimator recordReferencePassMs:refPresentMs configKey:cfgKey];
        snap.gpuEffectiveMaxClockMs =
            [_gpuDvfsEstimator effectiveGpuMsForRawGpuMs:rawGpuMs referenceMs:refPresentMs];
    }
    snap.frameMs = st.frame_time_ms > 0.0 ? st.frame_time_ms : -1.0;
    snap.p99Ms = st.frame_time_p95_ms > 0.0 ? st.frame_time_p95_ms : -1.0;
    snap.ramMb = st.memory_footprint_mb > 0 ? (double)st.memory_footprint_mb : [RBPerformanceHudView processFootprintMB];
    snap.thermalState = std::clamp<NSInteger>(st.thermal_state, 0, 3);
    snap.localeIdentifier = self.localeTag;
    [_perfOverlay updateWithSnapshot:snap];
}

// ============================================================================
// Savestates (Shared Canonical Libretro Mupen64Plus-Next Path)
// ============================================================================

- (NSString*)statePathForSlot:(uint32_t)slot {
    NSString* dir = self.statesDir.length > 0 ? self.statesDir : NSTemporaryDirectory();
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString* stem = self.contentName.length > 0 ? self.contentName : @"n64_game";
    if (slot == 0) return [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.state", stem]];
    return [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.state%u", stem, slot]];
}

- (void)saveSlot:(uint32_t)slot {
    if (!_api || !_api->save_state_to_file) return;
    NSString* path = [self statePathForSlot:slot];
    const int rc = _api->save_state_to_file(path.fileSystemRepresentation);
    if (rc == 0) {
        [self showToast:[NSString stringWithFormat:MMLoc(self.localeTag,
            @"État sauvegardé dans l'emplacement %u", @"State saved to Slot %u"), slot]];
    } else {
        [self showToast:MMLoc(self.localeTag, @"Échec de la sauvegarde", @"Save failed")];
    }
}

- (void)loadSlot:(uint32_t)slot {
    if (!_api || !_api->load_state_from_file) return;
    NSString* path = [self statePathForSlot:slot];
    const int rc = _api->load_state_from_file(path.fileSystemRepresentation);
    if (rc == 0) {
        [self showToast:[NSString stringWithFormat:MMLoc(self.localeTag,
            @"État chargé depuis l'emplacement %u", @"State loaded from Slot %u"), slot]];
    } else {
        [self showToast:MMLoc(self.localeTag, @"Échec du chargement", @"Load failed")];
    }
}

// ============================================================================
// Live Graphics Config
// ============================================================================

- (void)applyExternalGraphicsConfig:(NeoMupenMetalGraphicsConfig)cfg {
    self.graphicsConfig = cfg;
    if (_api && _api->apply_graphics_config) {
        _api->apply_graphics_config(&cfg);
    }
    [self updateProMotionLink];
}

- (void)applyLiveGraphicsConfig:(NeoMupenMetalGraphicsConfig)cfg persist:(BOOL)persist {
    [self applyExternalGraphicsConfig:cfg];
    if (persist && self.onSettingsChanged) {
        self.onSettingsChanged(@{
            @"event": @"settingsChanged",
            @"resolutionScale": @(cfg.resolution_scale),
            @"aspectMode": @(cfg.aspect_mode),
            @"msaaSamples": @(cfg.msaa_samples),
            @"bilinearMode": @(cfg.bilinear_mode),
            @"postFilter": @(cfg.post_filter),
            @"metalfxSpatial": @(cfg.metalfx_spatial != 0),
            @"frameInterpMode": @(cfg.frame_interp_mode),
            @"frameInterpTargetHz": @(cfg.frame_interp_target_hz >= 100 ? 120 : 60),
            @"fbEmulation": @(cfg.fb_emulation != 0),
            @"hybridFilter": @(cfg.hybrid_filter != 0),
            @"ditheringPattern": @(cfg.dithering_pattern != 0),
            @"lodEmulation": @(cfg.lod_emulation != 0),
            @"nativeResTexrects": @(cfg.native_res_texrects),
        });
    }
}

// ============================================================================
// In-Game Pause Menu
// ============================================================================

- (NSString*)aspectLabel:(uint32_t)m {
    switch (m) {
        case NEO_N64_ASPECT_16_9_ADJUSTED: return MMLoc(self.localeTag, @"16:9 Large ajusté", @"16:9 Widescreen Adjusted");
        case NEO_N64_ASPECT_16_9_STRETCH:  return MMLoc(self.localeTag, @"16:9 Étiré", @"16:9 Stretched");
        case NEO_N64_ASPECT_FULL_STRETCH:  return MMLoc(self.localeTag, @"Plein écran", @"Full Screen");
        case NEO_N64_ASPECT_INTEGER:       return MMLoc(self.localeTag, @"Échelle entière", @"Integer Scale");
        default:                           return MMLoc(self.localeTag, @"4:3 Classique", @"4:3 Classic");
    }
}

- (NSString*)postFilterLabel:(uint32_t)f {
    switch (f) {
        case NEO_N64_POST_BILINEAR: return MMLoc(self.localeTag, @"Bilinéaire", @"Bilinear");
        case NEO_N64_POST_CAS:      return MMLoc(self.localeTag, @"Netteté CAS", @"CAS Sharpening");
        case NEO_N64_POST_CRT:      return MMLoc(self.localeTag, @"CRT Rétro", @"Retro CRT");
        case NEO_N64_POST_FXAA:     return MMLoc(self.localeTag, @"FXAA", @"FXAA");
        case NEO_N64_POST_ANIME4K:  return MMLoc(self.localeTag, @"Anime4K", @"Anime4K");
        default:                    return MMLoc(self.localeTag, @"Aucun", @"None");
    }
}

- (NSArray<NSDictionary*>*)buildMainMenuSections {
    __weak __typeof__(self) weakSelf = self;
    NSString* loc = self.localeTag;
    NSString* onStr = MMLoc(loc, @"Activé", @"On");
    NSString* offStr = MMLoc(loc, @"Désactivé", @"Off");

    RBMupenMetalMenuRow* rResume = [RBMupenMetalMenuRow
        rowWithTitle:MMLoc(loc, @"Reprendre", @"Resume") detail:nil destructive:NO
             handler:^{ [weakSelf closeQuickMenuAndResume]; }];
    RBMupenMetalMenuRow* rQSave = [RBMupenMetalMenuRow
        rowWithTitle:MMLoc(loc, @"Sauvegarde rapide", @"Quick Save") detail:@"Slot 0" destructive:NO
             handler:^{ [weakSelf saveSlot:0]; [weakSelf closeQuickMenuAndResume]; }];
    RBMupenMetalMenuRow* rQLoad = [RBMupenMetalMenuRow
        rowWithTitle:MMLoc(loc, @"Chargement rapide", @"Quick Load") detail:@"Slot 0" destructive:NO
             handler:^{ [weakSelf loadSlot:0]; [weakSelf closeQuickMenuAndResume]; }];
    RBMupenMetalMenuRow* rSlots = [RBMupenMetalMenuRow
        rowWithTitle:MMLoc(loc, @"Emplacements de sauvegarde (10)", @"Save States (10 Slots)") detail:@"›" destructive:NO
             handler:^{ [weakSelf pushSlotsPage]; }];
    RBMupenMetalMenuRow* rFF = [RBMupenMetalMenuRow
        rowWithTitle:MMLoc(loc, @"Avance rapide", @"Fast Forward") detail:(_fastForward ? onStr : offStr) destructive:NO
             handler:^{
                 __strong __typeof__(weakSelf) s = weakSelf;
                 if (!s) return;
                 s->_fastForward = !s->_fastForward;
                 if (s->_api && s->_api->set_fast_forward) s->_api->set_fast_forward(s->_fastForward ? 1 : 0);
                 [s reloadMenuRoot];
             }];

    NSString* gfxDetail = [NSString stringWithFormat:@"%u× · %@ ›",
                           std::max<uint32_t>(1u, self.graphicsConfig.resolution_scale),
                           [self aspectLabel:self.graphicsConfig.aspect_mode]];
    RBMupenMetalMenuRow* rGfx = [RBMupenMetalMenuRow
        rowWithTitle:MMLoc(loc, @"Graphismes & Metal 4", @"Graphics & Metal 4") detail:gfxDetail destructive:NO
             handler:^{ [weakSelf pushGraphicsPage]; }];

    RBMupenMetalMenuRow* rHud = [RBMupenMetalMenuRow
        rowWithTitle:MMLoc(loc, @"HUD de performances", @"Performance HUD") detail:(self.showHud ? onStr : offStr) destructive:NO
             handler:^{
                 __strong __typeof__(weakSelf) s = weakSelf;
                 if (!s) return;
                 [s toggleHudVisibility];
                 [s reloadMenuRoot];
             }];

    RBMupenMetalMenuRow* rRumble = [RBMupenMetalMenuRow
        rowWithTitle:MMLoc(loc, @"Vibrations manette (Rumble)", @"Controller Rumble")
              detail:(self.rumbleEnabled ? onStr : offStr)
         destructive:NO
             handler:^{
                 __strong __typeof__(weakSelf) s = weakSelf;
                 if (!s) return;
                 s.rumbleEnabled = !s.rumbleEnabled;
                 [s setupHaptics];
                 [s reloadMenuRoot];
             }];

    NSString* vCtrlDetail = (_virtualControlsMode == 1)
                                ? MMLoc(loc, @"Visibles", @"Visible")
                                : ((_virtualControlsMode == 2)
                                       ? MMLoc(loc, @"Masqués", @"Hidden")
                                       : MMLoc(loc, @"Auto (Masqués avec manette)", @"Auto (Hidden with Gamepad)"));
    RBMupenMetalMenuRow* rVCtrl = [RBMupenMetalMenuRow
        rowWithTitle:MMLoc(loc, @"Contrôles tactiles", @"Virtual Controls") detail:vCtrlDetail destructive:NO
             handler:^{
                 __strong __typeof__(weakSelf) s = weakSelf;
                 if (!s) return;
                 s->_virtualControlsMode = (s->_virtualControlsMode + 1) % 3;
                 [s updateOverlayControlsVisibility];
                 [s reloadMenuRoot];
             }];

    RBMupenMetalMenuRow* rCheats = [RBMupenMetalMenuRow
        rowWithTitle:MMLoc(loc, @"Codes de triche (GameShark)", @"Cheats (GameShark)")
              detail:[NSString stringWithFormat:MMLoc(loc, @"%lu code(s) actif(s)", @"%lu active cheat(s)"),
                      (unsigned long)_activeCheatsCount]
         destructive:NO
             handler:^{ [weakSelf pushCheatsPage]; }];

    RBMupenMetalMenuRow* rTranslate = [RBMupenMetalMenuRow
        rowWithTitle:RBTranslationMenuTitle(loc)
              detail:RBTranslationMenuSummary(self.contentName, loc)
         destructive:NO
             handler:^{
                 __strong __typeof__(weakSelf) s = weakSelf;
                 if (!s || !s->_translation || !s->_menuNav) return;
                 UIViewController* trVc = [s->_translation
                     makeSettingsViewControllerWithOnDismiss:^{ [weakSelf reloadMenuRoot]; }
                                            onCloseAndResume:^{ [weakSelf closeQuickMenuAndResume]; }];
                 [s->_menuNav pushViewController:trVc animated:YES];
             }];

    RBMupenMetalMenuRow* rRecord = [RBMupenMetalMenuRow
        rowWithTitle:RBRecordingMenuTitle(loc)
              detail:RBRecordingMenuSummary(loc)
         destructive:NO
             handler:^{
                 __strong __typeof__(weakSelf) s = weakSelf;
                 if (!s || !s->_menuNav) return;
                 RBRecordingMenuViewController* recVc = [RBRecordingMenuViewController
                     controllerForEngine:@"MupenMetal"
                                  locale:s.localeTag
                        onCloseAndResume:^{ [weakSelf closeQuickMenuAndResume]; }];
                 [s->_menuNav pushViewController:recVc animated:YES];
             }];

    RBMupenMetalMenuRow* rReset = [RBMupenMetalMenuRow
        rowWithTitle:MMLoc(loc, @"Réinitialiser la console", @"Reset Console") detail:nil destructive:YES
             handler:^{
                 __strong __typeof__(weakSelf) s = weakSelf;
                 if (!s) return;
                 if (s->_api && s->_api->reset) s->_api->reset();
                 [s closeQuickMenuAndResume];
             }];

    RBMupenMetalMenuRow* rQuit = [RBMupenMetalMenuRow
        rowWithTitle:MMLoc(loc, @"Quitter vers RewindBox", @"Quit to RewindBox") detail:nil destructive:YES
             handler:^{ [weakSelf closeSessionWithReason:@"user_quit"]; }];

    return @[
        @{@"title": MMLoc(loc, @"Session", @"Session"), @"rows": @[rResume, rQSave, rQLoad, rSlots, rFF]},
        @{@"title": MMLoc(loc, @"Graphismes & Metal 4", @"Graphics & Metal 4"), @"rows": @[rGfx]},
        @{@"title": MMLoc(loc, @"Outils", @"Tools"), @"rows": @[rHud, rRumble, rVCtrl, rCheats, rTranslate, rRecord]},
        @{@"title": @"", @"rows": @[rReset, rQuit]},
    ];
}

- (void)reloadMenuRoot {
    if (_menuRoot) {
        _menuRoot.sections = [self buildMainMenuSections];
        [_menuRoot.tableView reloadData];
    }
}

- (void)pushSlotsPage {
    __weak __typeof__(self) weakSelf = self;
    NSString* loc = self.localeTag;
    RBMupenMetalMenuViewController* page = [[RBMupenMetalMenuViewController alloc] init];
    page.localeTag = loc;
    page.title = MMLoc(loc, @"Emplacements de sauvegarde (10)", @"Save States (10 Slots)");
    page.onResume = ^{ [weakSelf closeQuickMenuAndResume]; };

    auto refreshPage = ^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s) return;
        NSMutableArray* rows = [NSMutableArray array];
        for (uint32_t i = 0; i < 10; ++i) {
            NSString* path = [s statePathForSlot:i];
            const BOOL exists = [NSFileManager.defaultManager isReadableFileAtPath:path];
            NSString* title = [NSString stringWithFormat:MMLoc(loc, @"Emplacement %u", @"Slot %u"), i];
            NSString* detail = exists ? MMLoc(loc, @"Sauvegardé", @"Saved") : MMLoc(loc, @"Vide", @"Empty");
            RBMupenMetalMenuRow* row = [RBMupenMetalMenuRow
                rowWithTitle:title detail:detail destructive:NO
                     handler:^{
                         UIAlertController* ac = [UIAlertController alertControllerWithTitle:title
                                                                                     message:nil
                                                                              preferredStyle:UIAlertControllerStyleActionSheet];
                         [ac addAction:[UIAlertAction actionWithTitle:MMLoc(loc, @"Sauvegarder", @"Save")
                                                                style:UIAlertActionStyleDefault
                                                              handler:^(UIAlertAction*) {
                             [weakSelf saveSlot:i];
                             [weakSelf closeQuickMenuAndResume];
                         }]];
                         if (exists) {
                             [ac addAction:[UIAlertAction actionWithTitle:MMLoc(loc, @"Charger", @"Load")
                                                                    style:UIAlertActionStyleDefault
                                                                  handler:^(UIAlertAction*) {
                                 [weakSelf loadSlot:i];
                                 [weakSelf closeQuickMenuAndResume];
                             }]];
                         }
                         [ac addAction:[UIAlertAction actionWithTitle:MMLoc(loc, @"Annuler", @"Cancel")
                                                                style:UIAlertActionStyleCancel handler:nil]];
                         ac.popoverPresentationController.sourceView = page.view;
                         ac.popoverPresentationController.sourceRect =
                             CGRectMake(page.view.bounds.size.width * 0.5, page.view.bounds.size.height * 0.5, 1, 1);
                         [page presentViewController:ac animated:YES completion:nil];
                     }];
            [rows addObject:row];
        }
        page.sections = @[@{@"title": MMLoc(loc, @"Emplacements de sauvegarde (10)", @"Save States (10 Slots)"), @"rows": rows}];
        [page.tableView reloadData];
    };
    refreshPage();
    [_menuNav pushViewController:page animated:YES];
}

- (void)pushGraphicsPage {
    __weak __typeof__(self) weakSelf = self;
    NSString* loc = self.localeTag;
    RBMupenMetalMenuViewController* page = [[RBMupenMetalMenuViewController alloc] init];
    page.localeTag = loc;
    page.title = MMLoc(loc, @"Graphismes & Metal 4", @"Graphics & Metal 4");
    page.onResume = ^{ [weakSelf closeQuickMenuAndResume]; };

    __block void (^rebuild)(void) = nil;
    __weak RBMupenMetalMenuViewController* weakPage = page;
    rebuild = ^{
        __strong __typeof__(weakSelf) s = weakSelf;
        __strong RBMupenMetalMenuViewController* p = weakPage;
        if (!s || !p) return;
        const NeoMupenMetalGraphicsConfig c = s.graphicsConfig;
        NSString* onStr = MMLoc(loc, @"Activé", @"On");
        NSString* offStr = MMLoc(loc, @"Désactivé", @"Off");

        RBMupenMetalMenuRow* rRes = [RBMupenMetalMenuRow
            rowWithTitle:MMLoc(loc, @"Résolution interne", @"Internal Resolution")
                  detail:[NSString stringWithFormat:@"%u× (%u×%u)",
                          c.resolution_scale, c.resolution_scale * 320u, c.resolution_scale * 240u]
             destructive:NO
                 handler:^{
                     NeoMupenMetalGraphicsConfig next = s.graphicsConfig;
                     static const uint32_t kScales[] = {1, 2, 3, 4, 6, 8, 10, 12};
                     uint32_t idx = 0;
                     for (uint32_t k = 0; k < 8; ++k) if (kScales[k] == next.resolution_scale) { idx = k; break; }
                     next.resolution_scale = kScales[(idx + 1) % 8];
                     [s applyLiveGraphicsConfig:next persist:YES];
                     rebuild();
                 }];

        RBMupenMetalMenuRow* rAspect = [RBMupenMetalMenuRow
            rowWithTitle:MMLoc(loc, @"Format d'image", @"Aspect Ratio")
                  detail:[s aspectLabel:c.aspect_mode]
             destructive:NO
                 handler:^{
                     NeoMupenMetalGraphicsConfig next = s.graphicsConfig;
                     next.aspect_mode = (next.aspect_mode + 1u) % 5u;
                     [s applyLiveGraphicsConfig:next persist:YES];
                     rebuild();
                 }];

        RBMupenMetalMenuRow* rMsaa = [RBMupenMetalMenuRow
            rowWithTitle:MMLoc(loc, @"Anticrénelage (MSAA)", @"Anti-Aliasing (MSAA)")
                  detail:(c.msaa_samples >= 2u ? [NSString stringWithFormat:@"%u×", c.msaa_samples] : offStr)
             destructive:NO
                 handler:^{
                     NeoMupenMetalGraphicsConfig next = s.graphicsConfig;
                     next.msaa_samples = (next.msaa_samples == 0u) ? 2u : ((next.msaa_samples == 2u) ? 4u : 0u);
                     [s applyLiveGraphicsConfig:next persist:YES];
                     rebuild();
                 }];

        RBMupenMetalMenuRow* rBilin = [RBMupenMetalMenuRow
            rowWithTitle:MMLoc(loc, @"Filtrage des textures", @"Texture Filtering")
                  detail:(c.bilinear_mode == NEO_N64_BILINEAR_3POINT
                              ? MMLoc(loc, @"N64 3-Point", @"N64 3-Point")
                              : MMLoc(loc, @"Bilinéaire standard", @"Standard Bilinear"))
             destructive:NO
                 handler:^{
                     NeoMupenMetalGraphicsConfig next = s.graphicsConfig;
                     next.bilinear_mode = (next.bilinear_mode == NEO_N64_BILINEAR_3POINT)
                                              ? NEO_N64_BILINEAR_STANDARD
                                              : NEO_N64_BILINEAR_3POINT;
                     [s applyLiveGraphicsConfig:next persist:YES];
                     rebuild();
                 }];

        RBMupenMetalMenuRow* rPost = [RBMupenMetalMenuRow
            rowWithTitle:MMLoc(loc, @"Filtre post-traitement", @"Post-Processing Filter")
                  detail:[s postFilterLabel:c.post_filter]
             destructive:NO
                 handler:^{
                     NeoMupenMetalGraphicsConfig next = s.graphicsConfig;
                     next.post_filter = (next.post_filter + 1u) % 6u;
                     [s applyLiveGraphicsConfig:next persist:YES];
                     rebuild();
                 }];

        RBMupenMetalMenuRow* rMfxSpatial = [RBMupenMetalMenuRow
            rowWithTitle:MMLoc(loc, @"MetalFX Spatial Upscaling", @"MetalFX Spatial Upscaling")
                  detail:(c.metalfx_spatial ? onStr : offStr)
             destructive:NO
                 handler:^{
                     NeoMupenMetalGraphicsConfig next = s.graphicsConfig;
                     next.metalfx_spatial = next.metalfx_spatial ? 0 : 1;
                     [s applyLiveGraphicsConfig:next persist:YES];
                     rebuild();
                 }];
        rMfxSpatial.disabled = !s.metalfxSpatialSupported;

        const BOOL fiAvail = s.metalfxFiSupported && RBFoldableSupportsProMotion120Hz(s.view);
        RBMupenMetalMenuRow* rMfxFi = [RBMupenMetalMenuRow
            rowWithTitle:MMLoc(loc, @"MetalFX Frame Interpolation", @"MetalFX Frame Interpolation")
                  detail:(fiAvail ? (c.frame_interp_mode != NEO_N64_FI_OFF ? @"120 Hz" : offStr)
                                  : MMLoc(loc, @"Nécessite iOS 26 + ProMotion 120 Hz", @"Requires iOS 26 + ProMotion 120 Hz"))
             destructive:NO
                 handler:^{
                     NeoMupenMetalGraphicsConfig next = s.graphicsConfig;
                     next.frame_interp_mode = (next.frame_interp_mode == NEO_N64_FI_OFF) ? NEO_N64_FI_METALFX : NEO_N64_FI_OFF;
                     next.frame_interp_target_hz = 120;
                     [s applyLiveGraphicsConfig:next persist:YES];
                     rebuild();
                 }];
        rMfxFi.disabled = !fiAvail;

        RBMupenMetalMenuRow* rFb = [RBMupenMetalMenuRow
            rowWithTitle:MMLoc(loc, @"Émulation Framebuffer", @"Framebuffer Emulation")
                  detail:(c.fb_emulation ? onStr : offStr)
             destructive:NO
                 handler:^{
                     NeoMupenMetalGraphicsConfig next = s.graphicsConfig;
                     next.fb_emulation = next.fb_emulation ? 0 : 1;
                     [s applyLiveGraphicsConfig:next persist:YES];
                     rebuild();
                 }];

        RBMupenMetalMenuRow* rHybrid = [RBMupenMetalMenuRow
            rowWithTitle:MMLoc(loc, @"Filtre de textures hybride", @"Hybrid Texture Filter")
                  detail:(c.hybrid_filter ? onStr : offStr)
             destructive:NO
                 handler:^{
                     NeoMupenMetalGraphicsConfig next = s.graphicsConfig;
                     next.hybrid_filter = next.hybrid_filter ? 0 : 1;
                     [s applyLiveGraphicsConfig:next persist:YES];
                     rebuild();
                 }];

        RBMupenMetalMenuRow* rDither = [RBMupenMetalMenuRow
            rowWithTitle:MMLoc(loc, @"Tramage N64 (Dithering)", @"N64 Dithering")
                  detail:(c.dithering_pattern ? onStr : offStr)
             destructive:NO
                 handler:^{
                     NeoMupenMetalGraphicsConfig next = s.graphicsConfig;
                     next.dithering_pattern = next.dithering_pattern ? 0 : 1;
                     [s applyLiveGraphicsConfig:next persist:YES];
                     rebuild();
                 }];

        RBMupenMetalMenuRow* rLod = [RBMupenMetalMenuRow
            rowWithTitle:MMLoc(loc, @"Émulation LOD", @"LOD Emulation")
                  detail:(c.lod_emulation ? onStr : offStr)
             destructive:NO
                 handler:^{
                     NeoMupenMetalGraphicsConfig next = s.graphicsConfig;
                     next.lod_emulation = next.lod_emulation ? 0 : 1;
                     [s applyLiveGraphicsConfig:next persist:YES];
                     rebuild();
                 }];

        NSString* texrectStr = (c.native_res_texrects == 0u)
                                   ? offStr
                                   : ((c.native_res_texrects == 1u)
                                          ? MMLoc(loc, @"Optimisé", @"Optimized")
                                          : MMLoc(loc, @"Non optimisé", @"Unoptimized"));
        RBMupenMetalMenuRow* rTexrect = [RBMupenMetalMenuRow
            rowWithTitle:MMLoc(loc, @"Texrects 2D en résolution native", @"Native-Res 2D Texrects")
                  detail:texrectStr
             destructive:NO
                 handler:^{
                     NeoMupenMetalGraphicsConfig next = s.graphicsConfig;
                     next.native_res_texrects = (next.native_res_texrects + 1u) % 3u;
                     [s applyLiveGraphicsConfig:next persist:YES];
                     rebuild();
                 }];

        p.sections = @[
            @{
                @"title": MMLoc(loc, @"Graphismes & Metal 4", @"Graphics & Metal 4"),
                @"footer": MMLoc(loc, @"Appliqué immédiatement sans redémarrer", @"Applied immediately without restarting"),
                @"rows": @[rRes, rAspect, rMsaa, rBilin, rPost, rMfxSpatial, rMfxFi],
            },
            @{
                @"title": @"GLideN64 Metal 4",
                @"rows": @[rFb, rHybrid, rDither, rLod, rTexrect],
            },
        ];
        [p.tableView reloadData];
    };
    rebuild();
    [_menuNav pushViewController:page animated:YES];
}

- (void)pushCheatsPage {
    __weak __typeof__(self) weakSelf = self;
    NSString* loc = self.localeTag;
    RBMupenMetalMenuViewController* page = [[RBMupenMetalMenuViewController alloc] init];
    page.localeTag = loc;
    page.title = MMLoc(loc, @"Codes de triche (GameShark)", @"Cheats (GameShark)");
    page.onResume = ^{ [weakSelf closeQuickMenuAndResume]; };

    __weak RBMupenMetalMenuViewController* weakPage = page;
    RBMupenMetalMenuRow* rAdd = [RBMupenMetalMenuRow
        rowWithTitle:MMLoc(loc, @"Ajouter un code GameShark", @"Add GameShark Code") detail:nil destructive:NO
             handler:^{
                 __strong __typeof__(weakSelf) s = weakSelf;
                 __strong RBMupenMetalMenuViewController* p = weakPage;
                 if (!s || !p) return;
                 UIAlertController* ac = [UIAlertController
                     alertControllerWithTitle:MMLoc(loc, @"Ajouter un code GameShark", @"Add GameShark Code")
                                      message:nil
                               preferredStyle:UIAlertControllerStyleAlert];
                 [ac addTextFieldWithConfigurationHandler:^(UITextField* tf) {
                     tf.placeholder = MMLoc(loc, @"Nom du code", @"Cheat Name");
                 }];
                 [ac addTextFieldWithConfigurationHandler:^(UITextField* tf) {
                     tf.placeholder = MMLoc(loc, @"Code GameShark (XXXXXXXX YYYY)", @"GameShark Code (XXXXXXXX YYYY)");
                     tf.autocapitalizationType = UITextAutocapitalizationTypeAllCharacters;
                 }];
                 [ac addAction:[UIAlertAction actionWithTitle:MMLoc(loc, @"Annuler", @"Cancel")
                                                        style:UIAlertActionStyleCancel handler:nil]];
                 [ac addAction:[UIAlertAction actionWithTitle:MMLoc(loc, @"Ajouter", @"Add")
                                                        style:UIAlertActionStyleDefault
                                                      handler:^(UIAlertAction*) {
                     NSString* name = ac.textFields.firstObject.text ?: @"Cheat";
                     NSString* code = ac.textFields.lastObject.text ?: @"";
                     if (code.length > 0 && s->_api && s->_api->add_cheat) {
                         if (s->_api->add_cheat(name.UTF8String, code.UTF8String, 1) == 0) {
                             s->_activeCheatsCount++;
                             [s reloadMenuRoot];
                         }
                     }
                 }]];
                 [p presentViewController:ac animated:YES completion:nil];
             }];

    RBMupenMetalMenuRow* rClear = [RBMupenMetalMenuRow
        rowWithTitle:MMLoc(loc, @"Effacer tous les codes", @"Clear All Cheats") detail:nil destructive:YES
             handler:^{
                 __strong __typeof__(weakSelf) s = weakSelf;
                 if (!s) return;
                 if (s->_api && s->_api->clear_cheats) s->_api->clear_cheats();
                 s->_activeCheatsCount = 0;
                 [s reloadMenuRoot];
             }];

    page.sections = @[@{@"title": MMLoc(loc, @"Codes de triche (GameShark)", @"Cheats (GameShark)"), @"rows": @[rAdd, rClear]}];
    [_menuNav pushViewController:page animated:YES];
}

- (void)openQuickMenu {
    if (_closing || _menuOpen) return;
    _menuOpen = YES;
    [_overlay releaseAllTouches];
    if (_translation) [_translation setPaused:YES];
    if (_api && _api->set_paused) _api->set_paused(1);

    __weak __typeof__(self) weakSelf = self;
    RBMupenMetalMenuViewController* root = [[RBMupenMetalMenuViewController alloc] init];
    root.localeTag = self.localeTag;
    root.title = self.romTitle.length > 0 ? self.romTitle : @"Mupen64Plus Metal 4";
    root.sections = [self buildMainMenuSections];
    root.onResume = ^{ [weakSelf closeQuickMenuAndResume]; };
    root.onQuit = ^{ [weakSelf closeSessionWithReason:@"user_quit"]; };
    root.onWillAppear = ^{ [weakSelf reloadMenuRoot]; };
    _menuRoot = root;

    UINavigationController* nav = [[UINavigationController alloc] initWithRootViewController:root];
    nav.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    _menuNav = nav;

    [self presentViewController:nav animated:YES completion:^{
        [RBMenuGamepadNavigator attachToMenuRoot:nav onRequestClose:^{
            [weakSelf closeQuickMenuAndResume];
        }];
    }];
}

- (void)closeQuickMenuAndResume {
    if (!_menuOpen) return;
    _menuOpen = NO;
    [RBMenuGamepadNavigator detachFromMenuRoot:_menuNav];
    UINavigationController* nav = _menuNav;
    _menuNav = nil;
    _menuRoot = nil;

    void (^resumeCore)(void) = ^{
        if (!self->_closing) {
            if (self->_translation) [self->_translation setPaused:NO];
            if (self->_api && self->_api->set_paused) self->_api->set_paused(0);
        }
    };
    if (nav && nav.presentingViewController) {
        [nav dismissViewControllerAnimated:YES completion:resumeCore];
    } else {
        resumeCore();
    }
}

// ============================================================================
// App Lifecycle & Teardown
// ============================================================================

- (void)appWillResignActive {
    if (_closing) return;
    if (_api && _api->set_paused) _api->set_paused(1);
    if (_api && _api->flush_save) _api->flush_save();
}

- (void)appDidBecomeActive {
    if (_closing || _menuOpen) return;
    if (_api && _api->set_paused) _api->set_paused(0);
}

- (void)appDidReceiveMemoryWarning {
    if (_closing) return;
    if (_api && _api->notify_memory_pressure) _api->notify_memory_pressure(1);
}

- (void)closeSessionWithReason:(NSString*)reason {
    if (_closing) return;
    _closing = YES;

    [NSNotificationCenter.defaultCenter removeObserver:self];
    [_hudTimer invalidate];
    _hudTimer = nil;
    [_proMotionLink invalidate];
    _proMotionLink = nil;
    [RBMenuGamepadNavigator detachFromMenuRoot:_menuNav];
    _menuOpen = NO;
    _menuNav = nil;
    _menuRoot = nil;

    [[RBVideoRecordingController sharedController] stopIfActiveForEngine:@"MupenMetal"];

    if (_translation) {
        [_translation invalidate];
        _translation = nil;
    }
    if (_liveTelemetryGen != 0) {
        RBLiveTelemetryEndSession(_liveTelemetryGen);
        _liveTelemetryGen = 0;
    }
    if (_hapticEngine) {
        [_hapticEngine stopWithCompletionHandler:nil];
        _hapticEngine = nil;
    }
    if (_api && _api->set_rumble_callback) {
        _api->set_rumble_callback(nullptr, nullptr);
    }
    if (self.achievementConfiguration) {
        RBRAEndSession(self.achievementConfiguration);
        self.achievementConfiguration = nil;
    }

    [NeoExternalDisplayCoordinator.shared detachRenderHost:self];
    [self restoreGameControllersAndCleanup];

    NSString* finalReason = reason ?: @"stopped";
    void (^notifyEnded)(void) = ^{
        [NeoExternalDisplayCoordinator.shared refresh];
        void (^ended)(NSString*) = self.onSessionEnded;
        self.onSessionEnded = nil;
        self.onPrepareShutdown = nil;
        self.onSettingsChanged = nil;
        if (ended) ended(finalReason);
    };
    void (^dismissAndNotify)(void) = ^{
        if (!self->_orientationRestored) {
            self->_orientationRestored = YES;
            MupenMetalSetGameOrientationMask(0);
        }
        UIViewController* presenter = self.presentingViewController;
        if (presenter) {
            [presenter dismissViewControllerAnimated:YES completion:notifyEnded];
        } else if (self.presentedViewController) {
            [self dismissViewControllerAnimated:NO completion:notifyEnded];
        } else {
            notifyEnded();
        }
    };

    if (self.onPrepareShutdown) {
        self.onPrepareShutdown(^{
            dispatch_async(dispatch_get_main_queue(), dismissAndNotify);
        });
    } else {
        if (_api && _api->flush_save) _api->flush_save();
        dismissAndNotify();
    }
}

@end

// ============================================================================
// Flutter Plugin Entrypoint
// ============================================================================

@implementation MupenMetalInternalBridgePlugin {
    FlutterEventSink _eventSink;
    RBMupenMetalSessionViewController* _activeVC;
    dispatch_queue_t _lifecycleQueue;
    BOOL _sessionActive;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lifecycleQueue = dispatch_queue_create(
            "com.neogamelab.neostation.mupen_metal.lifecycle",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    }
    return self;
}

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar>*)registrar {
    FlutterMethodChannel* channel =
        [FlutterMethodChannel methodChannelWithName:@"neostation/mupen_metal_internal"
                                    binaryMessenger:[registrar messenger]];
    FlutterEventChannel* events =
        [FlutterEventChannel eventChannelWithName:@"neostation/mupen_metal_internal/events"
                                  binaryMessenger:[registrar messenger]];
    MupenMetalInternalBridgePlugin* instance = [[MupenMetalInternalBridgePlugin alloc] init];
    [registrar addMethodCallDelegate:instance channel:channel];
    [events setStreamHandler:instance];
    MupenMetalOrientationInstall();
}

- (FlutterError*)onListenWithArguments:(id)arguments eventSink:(FlutterEventSink)events {
    (void)arguments;
    _eventSink = events;
    return nil;
}

- (FlutterError*)onCancelWithArguments:(id)arguments {
    (void)arguments;
    _eventSink = nil;
    return nil;
}

- (void)emitEvent:(NSDictionary<NSString*, id>*)payload {
    FlutterEventSink sink = _eventSink;
    if (!sink || !payload) return;
    if (NSThread.isMainThread) {
        sink(payload);
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_eventSink) self->_eventSink(payload);
        });
    }
}

static NeoMupenMetalGraphicsConfig ParseGraphicsConfig(NSDictionary* dict) {
    NeoMupenMetalGraphicsConfig c{};
    c.struct_size = sizeof(c);
    auto u32 = [&](NSString* k, uint32_t def) -> uint32_t {
        id v = dict[k];
        return [v respondsToSelector:@selector(unsignedIntValue)] ? [v unsignedIntValue] : def;
    };
    auto u8 = [&](NSString* k, uint8_t def) -> uint8_t {
        id v = dict[k];
        return [v respondsToSelector:@selector(boolValue)] ? ([v boolValue] ? 1u : 0u) : def;
    };
    auto f32 = [&](NSString* k, float def) -> float {
        id v = dict[k];
        return [v respondsToSelector:@selector(floatValue)] ? [v floatValue] : def;
    };

    c.resolution_scale      = std::clamp<uint32_t>(u32(@"resolutionScale", 4u), 1u, 12u);
    c.aspect_mode           = std::min<uint32_t>(u32(@"aspectMode", NEO_N64_ASPECT_4_3), NEO_N64_ASPECT_INTEGER);
    const uint32_t rawMsaa  = u32(@"msaaSamples", 0u);
    c.msaa_samples          = (rawMsaa >= 4u) ? 4u : ((rawMsaa >= 2u) ? 2u : 0u);
    c.bilinear_mode         = (u32(@"bilinearMode", NEO_N64_BILINEAR_STANDARD) == NEO_N64_BILINEAR_3POINT)
                                  ? NEO_N64_BILINEAR_3POINT : NEO_N64_BILINEAR_STANDARD;
    c.post_filter           = std::min<uint32_t>(u32(@"postFilter", NEO_N64_POST_NONE), NEO_N64_POST_ANIME4K);
    c.native_res_texrects   = std::min<uint32_t>(u32(@"nativeResTexrects", 1u), 2u);
    c.copy_color_to_rdram   = std::min<uint32_t>(u32(@"copyColorToRdram", 2u), 2u);
    c.copy_depth_to_rdram   = std::min<uint32_t>(u32(@"copyDepthToRdram", 2u), 2u);

    c.fb_emulation          = u8(@"fbEmulation", 1u);
    c.copy_color_from_rdram = u8(@"copyColorFromRdram", 0u);
    c.copy_aux_to_rdram     = u8(@"copyAuxToRdram", 0u);
    c.hw_lighting           = u8(@"hwLighting", 0u);
    c.lod_emulation         = u8(@"lodEmulation", 1u);
    c.hybrid_filter         = u8(@"hybridFilter", 1u);
    c.dithering_pattern     = u8(@"ditheringPattern", 1u);
    c.dithering_quantization= u8(@"ditheringQuantization", 1u);
    c.legacy_blending       = u8(@"legacyBlending", 0u);
    c.fragment_depth_write  = u8(@"fragmentDepthWrite", 1u);
    c.tex_coord_bounds      = u8(@"texCoordBounds", 1u);
    c.overscan_enabled      = u8(@"overscanEnabled", 0u);
    c.overscan_top          = (uint8_t)std::min<uint32_t>(u32(@"overscanTop", 0u), 50u);
    c.overscan_bottom       = (uint8_t)std::min<uint32_t>(u32(@"overscanBottom", 0u), 50u);
    c.overscan_left         = (uint8_t)std::min<uint32_t>(u32(@"overscanLeft", 0u), 50u);
    c.overscan_right        = (uint8_t)std::min<uint32_t>(u32(@"overscanRight", 0u), 50u);

    c.metalfx_spatial       = u8(@"metalfxSpatial", 0u);
    c.frame_interp_mode     = (uint8_t)std::min<uint32_t>(u32(@"frameInterpMode", NEO_N64_FI_OFF), NEO_N64_FI_METALFX);
    c.frame_interp_target_hz= (uint8_t)(u32(@"frameInterpTargetHz", 120u) >= 100u ? 120u : 60u);

    c.sharpness             = std::clamp(f32(@"sharpness", 0.35f), 0.0f, 1.0f);
    c.saturation            = std::clamp(f32(@"saturation", 1.0f), 0.0f, 2.0f);
    c.brightness            = std::clamp(f32(@"brightness", 0.0f), -0.5f, 0.5f);
    c.contrast              = std::clamp(f32(@"contrast", 1.0f), 0.5f, 2.0f);
    c.gamma                 = std::clamp(f32(@"gamma", 1.0f), 0.5f, 2.5f);

    c.cpu_mode              = std::min<uint32_t>(u32(@"cpuMode", NEO_N64_CPU_AUTO), NEO_N64_CPU_PURE_INTERP);
    c.rsp_mode              = std::min<uint32_t>(u32(@"rspMode", NEO_N64_RSP_HLE), NEO_N64_RSP_CXD4);
    c.count_per_op          = std::min<uint32_t>(u32(@"countPerOp", 0u), 4u);
    c.fullspeed_vi          = u8(@"fullspeedVi", 0u);
    c.expansion_pak         = u8(@"expansionPak", 1u);
    c.pak_type[0]           = (uint8_t)std::min<uint32_t>(u32(@"pak1Type", NEO_N64_PAK_MEMPAK), NEO_N64_PAK_TRANSFER);
    c.pak_type[1]           = NEO_N64_PAK_NONE;
    c.pak_type[2]           = NEO_N64_PAK_NONE;
    c.pak_type[3]           = NEO_N64_PAK_NONE;
    return c;
}

static UIViewController* TopPresenterViewController(void) {
    UIWindow* keyWin = nil;
    for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow* w in ((UIWindowScene*)scene).windows) {
            if (w.isKeyWindow) { keyWin = w; break; }
        }
        if (keyWin) break;
    }
    UIViewController* top = keyWin.rootViewController;
    while (top.presentedViewController) top = top.presentedViewController;
    return top;
}

- (void)handleMethodCall:(FlutterMethodCall*)call result:(FlutterResult)result {
    NSString* method = call.method;

    if ([method isEqualToString:@"isAvailable"]) {
        NSString* fwPath = MupenMetalFrameworkPath();
        const BOOL fwPresent =
            (fwPath.length > 0 && [NSFileManager.defaultManager isReadableFileAtPath:fwPath]);
        const BOOL helperPresent = (MupenMetalJitFindHelperBundleIdentifier().length > 0);
        NSString* loadErr = nil;
        const BOOL loaded = fwPresent && MupenMetalLoadCore(&loadErr);

        NeoMupenMetalCapabilities caps{};
        if (loaded && gMmCoreAPI && gMmCoreAPI->query_capabilities) {
            gMmCoreAPI->query_capabilities(&caps);
        }
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        NSString* devName = caps.metal_device_name[0]
                                ? [NSString stringWithUTF8String:caps.metal_device_name]
                                : (dev.name ?: @"");
        result(@{
            @"available": @(loaded && dev != nil),
            @"frameworkPresent": @(fwPresent),
            @"metalDevice": devName ?: @"",
            @"metal4Supported": @(caps.metal4_supported != 0),
            @"jitHelperPresent": @(helperPresent),
            @"abiVersion": @(caps.abi_version),
            @"metalfxSpatialSupported": @(caps.metalfx_spatial_supported != 0),
            @"metalfxFiSupported": @(caps.metalfx_fi_supported != 0),
            @"maxMsaaSamples": @(caps.max_msaa_samples > 0 ? caps.max_msaa_samples : 4),
            @"coreVersion": caps.core_version[0] ? @(caps.core_version) : @"",
            @"error": loadErr ?: @"",
        });
        return;
    }

    if ([method isEqualToString:@"isSessionActive"]) {
        result(@(_sessionActive));
        return;
    }

    if ([method isEqualToString:@"prepareJit"]) {
        NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
        NSString* pairing = [args[@"pairingFilePath"] isKindOfClass:NSString.class] ? args[@"pairingFilePath"] : @"";
        uint64_t bytes = [args[@"bytes"] respondsToSelector:@selector(unsignedLongLongValue)]
                             ? [args[@"bytes"] unsignedLongLongValue]
                             : MUPEN_METAL_JIT_DEFAULT_CAPACITY;
        [[MupenMetalJitCoordinator shared] prepareWithPairingFile:pairing
                                                            bytes:bytes
                                                       completion:^(NSDictionary<NSString*, id>* facts) {
            result(facts);
        }];
        return;
    }

    if ([method isEqualToString:@"releaseJit"]) {
        if (!_sessionActive) {
            dispatch_async(_lifecycleQueue, ^{
                mupen_metal_jit_arena_release();
                dispatch_async(dispatch_get_main_queue(), ^{ result(nil); });
            });
        } else {
            result(nil);
        }
        return;
    }

    if ([method isEqualToString:@"updateGraphicsConfig"]) {
        NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
        NeoMupenMetalGraphicsConfig cfg = ParseGraphicsConfig(args);
        if (_activeVC) {
            [_activeVC applyExternalGraphicsConfig:cfg];
        } else if (gMmCoreAPI && gMmCoreAPI->apply_graphics_config) {
            gMmCoreAPI->apply_graphics_config(&cfg);
        }
        result(nil);
        return;
    }

    if ([method isEqualToString:@"flushSave"]) {
        if (_sessionActive && gMmCoreAPI && gMmCoreAPI->flush_save) {
            gMmCoreAPI->flush_save();
        }
        result(nil);
        return;
    }

    if ([method isEqualToString:@"getStats"]) {
        if (!_sessionActive || !gMmCoreAPI || !gMmCoreAPI->get_stats) {
            result(@{});
            return;
        }
        NeoMupenMetalStats st{};
        st.struct_size = sizeof(st);
        gMmCoreAPI->get_stats(&st);
        result(@{
            @"nativeFps": @(st.native_fps),
            @"presentedFps": @(st.presented_fps),
            @"interpolatedFps": @(st.interpolated_fps),
            @"frameTimeMs": @(st.frame_time_ms),
            @"frameTimeP95Ms": @(st.frame_time_p95_ms),
            @"internalWidth": @(st.internal_width),
            @"internalHeight": @(st.internal_height),
            @"metal4Active": @(st.metal4_active != 0),
            @"jitActive": @(st.jit_active != 0),
            @"cpuModeName": st.cpu_mode_name[0] ? @(st.cpu_mode_name) : @"",
            @"rspModeName": st.rsp_mode_name[0] ? @(st.rsp_mode_name) : @"",
        });
        return;
    }

    if ([method isEqualToString:@"stop"]) {
        if (_activeVC) {
            [_activeVC closeSessionWithReason:@"host_stop"];
        }
        result(nil);
        return;
    }

    if ([method isEqualToString:@"launch"]) {
        if (_sessionActive) {
            result(@{@"success": @NO, @"code": @"SESSION_ACTIVE", @"message": @"A Mupen64Plus Metal 4 session is already active."});
            return;
        }
        NSString* loadErr = nil;
        if (!MupenMetalLoadCore(&loadErr) || !gMmCoreAPI) {
            result(@{@"success": @NO, @"code": @"CORE_LOAD_FAILED", @"message": loadErr ?: @"Failed to load MupenMetalCore.framework."});
            return;
        }
        NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
        NSString* romPath = [args[@"romPath"] isKindOfClass:NSString.class] ? args[@"romPath"] : @"";
        if (romPath.length == 0) {
            result(@{@"success": @NO, @"code": @"MISSING_ROM", @"message": @"romPath is required."});
            return;
        }

        NSString* savesDir   = [args[@"savesDir"] isKindOfClass:NSString.class] ? args[@"savesDir"] : @"";
        NSString* statesDir  = [args[@"statesDir"] isKindOfClass:NSString.class] ? args[@"statesDir"] : @"";
        NSString* systemDir  = [args[@"systemDir"] isKindOfClass:NSString.class] ? args[@"systemDir"] : @"";
        NSString* cacheDir   = [args[@"cacheDir"] isKindOfClass:NSString.class] ? args[@"cacheDir"] : @"";
        NSString* logPath    = [args[@"logPath"] isKindOfClass:NSString.class] ? args[@"logPath"] : @"";
        NSString* contentName =
            [args[@"contentName"] isKindOfClass:NSString.class] && [args[@"contentName"] length] > 0
                ? args[@"contentName"]
                : (romPath.lastPathComponent.stringByDeletingPathExtension ?: @"n64_game");
        NSString* romTitle = [args[@"title"] isKindOfClass:NSString.class] ? args[@"title"] : romPath.lastPathComponent;
        NSString* localeTag = [args[@"locale"] isKindOfClass:NSString.class] && [args[@"locale"] length] > 0
                                  ? args[@"locale"]
                                  : ([args[@"uiLocale"] isKindOfClass:NSString.class] && [args[@"uiLocale"] length] > 0
                                         ? args[@"uiLocale"]
                                         : (NSLocale.preferredLanguages.firstObject ?: @"en"));
        NSDictionary* raConfig = RBRATakeLaunchConfiguration(args, @"mupen_metal");
        NSDictionary* gfxDict = [args[@"graphics"] isKindOfClass:NSDictionary.class] ? args[@"graphics"] : @{};
        NeoMupenMetalGraphicsConfig gfxCfg = ParseGraphicsConfig(gfxDict);
        const BOOL showHud = [gfxDict[@"showHud"] respondsToSelector:@selector(boolValue)]
                                 ? [gfxDict[@"showHud"] boolValue] : YES;

        UIViewController* presenter = TopPresenterViewController();
        if (!presenter) {
            if (raConfig) RBRAEndSession(raConfig);
            result(@{@"success": @NO, @"code": @"NO_PRESENTER", @"message": @"No active iOS view controller to present session."});
            return;
        }

        _sessionActive = YES;

        RBMupenMetalSessionViewController* vc = [[RBMupenMetalSessionViewController alloc] initWithCoreAPI:gMmCoreAPI];
        vc.romPath = romPath;
        vc.contentName = contentName;
        vc.romTitle = romTitle;
        vc.statesDir = statesDir;
        vc.cacheDir = cacheDir;
        vc.logPath = logPath;
        vc.localeTag = localeTag;
        vc.achievementConfiguration = raConfig;
        vc.graphicsConfig = gfxCfg;
        vc.showHud = showHud;

        const CGFloat scale = RBFoldableNativeScaleForView(presenter.view);
        const CGSize initPts = presenter.view.bounds.size;
        const uint32_t initW = (uint32_t)std::max<long>(320, std::lround(initPts.width * scale));
        const uint32_t initH = (uint32_t)std::max<long>(240, std::lround(initPts.height * scale));
        const uint32_t initPortrait = (initPts.height > initPts.width) ? 1u : 0u;
        const uint32_t maxHz = (uint32_t)std::max<NSInteger>(60, RBFoldableMaxRefreshRateForView(presenter.view));
        CAMetalLayer* metalLayer = vc.metalView.metalLayer;
        metalLayer.contentsScale = scale;
        metalLayer.drawableSize = CGSizeMake(initW, initH);

        __weak __typeof__(self) weakSelf = self;
        dispatch_async(_lifecycleQueue, ^{
            const NeoMupenMetalJitV1* jitPtr = nullptr;
            if (gfxCfg.cpu_mode != NEO_N64_CPU_CACHED_INTERP &&
                gfxCfg.cpu_mode != NEO_N64_CPU_PURE_INTERP &&
                mupen_metal_jit_arena_ready()) {
                mupen_metal_jit_arena_reset_for_reuse(0);
                jitPtr = mupen_metal_jit_arena_interface();
            }

            auto safePath = [](NSString* pathStr) -> const char* {
                return pathStr.length > 0 ? pathStr.fileSystemRepresentation : "";
            };

            NeoMupenMetalSessionConfig cfg{};
            cfg.struct_size = sizeof(cfg);
            cfg.rom_path = safePath(romPath);
            cfg.saves_dir = safePath(savesDir);
            cfg.states_dir = safePath(statesDir);
            cfg.system_dir = safePath(systemDir);
            cfg.cache_dir = safePath(cacheDir);
            cfg.log_path = safePath(logPath);
            cfg.game_name = contentName.UTF8String;
            cfg.metal_layer = (__bridge void*)metalLayer;
            cfg.surface_width = initW;
            cfg.surface_height = initH;
            cfg.is_portrait = initPortrait;
            cfg.max_display_hz = maxHz;
            cfg.jit = jitPtr;
            cfg.graphics = gfxCfg;

            MupenMetalRelieveHostMemory("before_launch");

            char errBuf[512] = {0};
            const int createRc = gMmCoreAPI->create(&cfg, errBuf, sizeof(errBuf));
            NSString* createErrMsg =
                errBuf[0] ? [NSString stringWithUTF8String:errBuf] : @"MupenMetalCore create failed.";
            if (createRc == 0 && jitPtr != nullptr) {
                mupen_metal_jit_arena_note_installed();
            }

            NeoMupenMetalCapabilities caps{};
            if (createRc == 0 && gMmCoreAPI->query_capabilities) {
                gMmCoreAPI->query_capabilities(&caps);
            }

            dispatch_async(dispatch_get_main_queue(), ^{
                __strong __typeof__(weakSelf) s = weakSelf;
                if (!s) {
                    if (raConfig) RBRAEndSession(raConfig);
                    if (createRc == 0 && gMmCoreAPI) gMmCoreAPI->destroy();
                    result(@{@"success": @NO, @"code": @"PLUGIN_RELEASED", @"message": @"Bridge plugin released."});
                    return;
                }
                if (createRc != 0) {
                    if (raConfig) RBRAEndSession(raConfig);
                    s->_sessionActive = NO;
                    result(@{@"success": @NO, @"code": @"CREATE_FAILED", @"message": createErrMsg});
                    return;
                }

                vc.metalfxSpatialSupported = (caps.metalfx_spatial_supported != 0);
                vc.metalfxFiSupported = (caps.metalfx_fi_supported != 0);

                vc.onSettingsChanged = ^(NSDictionary<NSString*, id>* payload) {
                    [weakSelf emitEvent:payload];
                };
                vc.onPrepareShutdown = ^(void (^completion)(void)) {
                    __strong __typeof__(weakSelf) strongPlugin = weakSelf;
                    if (!strongPlugin) { if (completion) completion(); return; }
                    dispatch_async(strongPlugin->_lifecycleQueue, ^{
                        if (gMmCoreAPI) {
                            if (gMmCoreAPI->flush_save) gMmCoreAPI->flush_save();
                            if (gMmCoreAPI->destroy) gMmCoreAPI->destroy();
                        }
                        if (completion) completion();
                    });
                };
                vc.onSessionEnded = ^(NSString* reason) {
                    __strong __typeof__(weakSelf) strongPlugin = weakSelf;
                    if (!strongPlugin) return;
                    strongPlugin->_activeVC = nil;
                    dispatch_async(strongPlugin->_lifecycleQueue, ^{
                        MupenMetalRelieveHostMemory("after_close");
                        dispatch_async(dispatch_get_main_queue(), ^{
                            strongPlugin->_sessionActive = NO;
                            [strongPlugin emitEvent:@{@"event": @"sessionEnded", @"reason": reason ?: @"stopped"}];
                        });
                    });
                };

                s->_activeVC = vc;
                MupenMetalSetGameOrientationMask(UIInterfaceOrientationMaskAllButUpsideDown);

                [presenter presentViewController:vc animated:YES completion:^{
                    char startErr[256] = {0};
                    if (gMmCoreAPI->start(startErr, sizeof(startErr)) != 0) {
                        NSString* msg = startErr[0] ? [NSString stringWithUTF8String:startErr] : @"MupenMetalCore start failed.";
                        [vc closeSessionWithReason:@"start_failed"];
                        result(@{@"success": @NO, @"code": @"START_FAILED", @"message": msg});
                        return;
                    }
                    [vc activateSessionInput];
                    result(@{
                        @"success": @YES,
                        @"metal4Supported": @(caps.metal4_supported != 0),
                        @"metalfxSpatialSupported": @(caps.metalfx_spatial_supported != 0),
                        @"metalfxFiSupported": @(caps.metalfx_fi_supported != 0),
                        @"jitReady": @(mupen_metal_jit_arena_ready() != 0),
                    });
                }];
            });
        });
        return;
    }

    result(FlutterMethodNotImplemented);
}

@end
