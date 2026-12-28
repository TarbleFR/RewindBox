// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Host bridge plugin for DesmumeMetalCore.framework (Standalone Native Apple Metal 4 Nintendo DS Engine).
// Features:
//   - Lazy dlopen loader for Frameworks/DesmumeMetalCore.framework (single C ABI symbol)
//   - 64 MiB dual-mapped W^X AArch64 JIT via LibretroJITHelper.appex (+ Cached Interpreter fallback)
//   - Full-screen dual-screen DS iOS ViewController with direct bottom-screen touch input,
//     virtual DS controls, MFi/GCController with left-analog-stick-as-D-pad mirroring by default,
//     AirPlay external display, memory-pressure & background lifecycle handling
//   - Unified RBPerformanceHudView + LiveDebug telemetry + RewindTranslation integration
//   - Controller-friendly in-game pause menu with live Graphics Options:
//     Resolution (1x..10x), 3D Renderer (Metal 4 HW / Software Ref), Screen Layout & Swap,
//     Post-Filter, MetalFX Spatial Upscaling, and Metal Frame Interpolation (iOS 26+)

#import "DesmumeMetalInternalBridgePlugin.h"
#import "DesmumeMetalAchievements.h"
#import "DesmumeMetalCheats.h"
#import "DesmumeMetalCoreABI.h"
#import "DesmumeMetalJitArena.h"
#import "DesmumeMetalJitSession.h"
#import "DesmumeMetalLocalizationTable.h"
#import "DesmumeMetalSkinOverlay.h"

#import <AVFoundation/AVFoundation.h>
#import <CommonCrypto/CommonDigest.h>
#import <GameController/GameController.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <UIKit/UIKit.h>
#import <achievement_translation/RBAchievementTranslation.h>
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
#include <dlfcn.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <os/proc.h>

static void DesmumeMetalRelieveHostMemory(const char* stage) {
    task_vm_info_data_t before = {0};
    mach_msg_type_number_t countBefore = TASK_VM_INFO_COUNT;
    const BOOL validBefore =
        task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&before, &countBefore) == KERN_SUCCESS;
    const uint64_t availableBefore = (uint64_t)os_proc_available_memory();
    [DesmumeMetalSkinOverlay clearImageCache];
    [NSURLCache.sharedURLCache removeAllCachedResponses];
    const size_t relieved = malloc_zone_pressure_relief(NULL, 0);
    task_vm_info_data_t after = {0};
    mach_msg_type_number_t countAfter = TASK_VM_INFO_COUNT;
    const BOOL validAfter =
        task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&after, &countAfter) == KERN_SUCCESS;
    const uint64_t availableAfter = (uint64_t)os_proc_available_memory();
    NSLog(@"[DesmumeMetal] host-memory(%s): valid=%d->%d footprint=%llu->%llu compressed=%llu->%llu available=%llu->%llu malloc_relief=%zu",
          stage ? stage : "", validBefore ? 1 : 0, validAfter ? 1 : 0,
          (unsigned long long)before.phys_footprint, (unsigned long long)after.phys_footprint,
          (unsigned long long)before.compressed, (unsigned long long)after.compressed,
          (unsigned long long)availableBefore, (unsigned long long)availableAfter, relieved);
}

// ============================================================================
// Lazy Framework Loader
// ============================================================================

static void* gDmCoreHandle = nullptr;
static const NeoDesmumeMetalAPI* gDmCoreAPI = nullptr;
static NSString* gDmCoreLoadError = nil;

static NSString* DesmumeMetalFrameworkPath(void) {
    NSString* frameworks = NSBundle.mainBundle.privateFrameworksPath;
    if (frameworks.length == 0) return nil;
    return [frameworks stringByAppendingPathComponent:
                           @"DesmumeMetalCore.framework/DesmumeMetalCore"];
}

static BOOL DesmumeMetalLoadCore(NSString* _Nullable* outError) {
    if (gDmCoreAPI) return YES;
    NSString* path = DesmumeMetalFrameworkPath();
    if (path.length == 0 || ![NSFileManager.defaultManager isReadableFileAtPath:path]) {
        gDmCoreLoadError = @"DesmumeMetalCore.framework is not bundled in this build.";
        if (outError) *outError = gDmCoreLoadError;
        return NO;
    }
    gDmCoreHandle = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
    if (!gDmCoreHandle) {
        const char* err = dlerror();
        gDmCoreLoadError = [NSString stringWithFormat:@"dlopen failed: %s", err ? err : "unknown"];
        if (outError) *outError = gDmCoreLoadError;
        return NO;
    }
    auto get_api = reinterpret_cast<NeoDesmumeMetalGetAPIFn>(
        dlsym(gDmCoreHandle, NEO_DESMUME_METAL_GET_API_SYMBOL));
    if (!get_api) {
        gDmCoreLoadError = @"Missing NeoDesmumeMetal_GetAPI symbol.";
        if (outError) *outError = gDmCoreLoadError;
        return NO;
    }
    const NeoDesmumeMetalAPI* api = get_api(NEO_DESMUME_METAL_ABI_VERSION);
    const size_t minV1Size =
        offsetof(NeoDesmumeMetalAPI, notify_memory_pressure) + sizeof(api->notify_memory_pressure);
    if (!api || api->version != NEO_DESMUME_METAL_ABI_VERSION || api->size < minV1Size) {
        gDmCoreLoadError = @"DesmumeMetalCore ABI version mismatch.";
        if (outError) *outError = gDmCoreLoadError;
        return NO;
    }
    gDmCoreAPI = api;
    return YES;
}

static inline void DesmumeMetalSetCustomScreenRectsSafe(const NeoDesmumeMetalAPI* api,
                                                        int enabled,
                                                        float tx, float ty, float tw, float th,
                                                        float bx, float by, float bw, float bh) {
    if (!api) return;
    const size_t reqSize =
        offsetof(NeoDesmumeMetalAPI, set_custom_screen_rects) + sizeof(api->set_custom_screen_rects);
    if (api->size >= reqSize && api->set_custom_screen_rects != nullptr) {
        api->set_custom_screen_rects(enabled, tx, ty, tw, th, bx, by, bw, bh);
    }
}

static inline void DesmumeMetalSetMicModeSafe(const NeoDesmumeMetalAPI* api, int mode) {
    if (!api) return;
    const size_t reqSize =
        offsetof(NeoDesmumeMetalAPI, set_mic_mode) + sizeof(api->set_mic_mode);
    if (api->size >= reqSize && api->set_mic_mode != nullptr) {
        api->set_mic_mode(mode);
    }
}

static inline void DesmumeMetalSetMsaaSamplesSafe(const NeoDesmumeMetalAPI* api, uint32_t samples) {
    if (!api) return;
    const size_t reqSize =
        offsetof(NeoDesmumeMetalAPI, set_msaa_samples) + sizeof(api->set_msaa_samples);
    if (api->size >= reqSize && api->set_msaa_samples != nullptr) {
        api->set_msaa_samples(samples);
    }
}

static inline void DesmumeMetalSetShadowModeSafe(const NeoDesmumeMetalAPI* api, uint32_t mode) {
    if (!api) return;
    const size_t reqSize =
        offsetof(NeoDesmumeMetalAPI, set_shadow_mode) + sizeof(api->set_shadow_mode);
    if (api->size >= reqSize && api->set_shadow_mode != nullptr) {
        api->set_shadow_mode(mode);
    }
}

static inline void DesmumeMetalSetSmaaPresetSafe(const NeoDesmumeMetalAPI* api, uint32_t preset) {
    if (!api) return;
    const size_t reqSize =
        offsetof(NeoDesmumeMetalAPI, set_smaa_preset) + sizeof(api->set_smaa_preset);
    if (api->size >= reqSize && api->set_smaa_preset != nullptr) {
        api->set_smaa_preset(preset);
    }
}

static inline void DesmumeMetalSetVisualThemeSafe(const NeoDesmumeMetalAPI* api, uint32_t theme) {
    if (!api) return;
    const size_t reqSize =
        offsetof(NeoDesmumeMetalAPI, set_visual_theme) + sizeof(api->set_visual_theme);
    if (api->size >= reqSize && api->set_visual_theme != nullptr) {
        api->set_visual_theme(theme);
    }
}

static inline uint32_t DesmumeMetalGetResolvedVisualThemeSafe(const NeoDesmumeMetalAPI* api) {
    if (!api) return 3u;
    const size_t reqSize =
        offsetof(NeoDesmumeMetalAPI, get_resolved_visual_theme) + sizeof(api->get_resolved_visual_theme);
    if (api->size >= reqSize && api->get_resolved_visual_theme != nullptr) {
        return api->get_resolved_visual_theme();
    }
    return 3u;
}

static inline void DesmumeMetalSetLightingConfigSafe(const NeoDesmumeMetalAPI* api,
                                                      const NeoDesmumeMetalLightingConfig* cfg) {
    if (!api || !cfg) return;
    const size_t reqSize =
        offsetof(NeoDesmumeMetalAPI, set_lighting_config) + sizeof(api->set_lighting_config);
    if (api->size >= reqSize && api->set_lighting_config != nullptr) {
        api->set_lighting_config(cfg);
    }
}

static inline NeoDesmumeMetalLightingConfig DesmumeMetalDefaultLightingForTheme(uint32_t resolvedTheme,
                                                                                 BOOL enabled,
                                                                                 uint32_t texFilterMode) {
    NeoDesmumeMetalLightingConfig cfg{};
    cfg.structSize = sizeof(cfg);
    cfg.aoDistance = (resolvedTheme == NEO_NDS_THEME_RPG_DARK) ? 1.1f : 1.2f;
    cfg.textureFilterMode = (texFilterMode <= NEO_NDS_TEX_FILTER_NATIVE)
                                ? texFilterMode
                                : NEO_NDS_TEX_FILTER_AUTO;
    if (!enabled || resolvedTheme == NEO_NDS_THEME_2D_HYBRID) {
        cfg.aoMode = NEO_NDS_AO_OFF;
        cfg.smoothedModels = 0u;
        cfg.billboardModels = 0u;
        cfg.sunShadows = 0u;
        cfg.rimLight = 0u;
        return cfg;
    }
    cfg.aoMode = (resolvedTheme == NEO_NDS_THEME_RACING_ARCADE) ? NEO_NDS_AO_OFF : NEO_NDS_AO_MXAO;
    cfg.smoothedModels = 1u;
    cfg.billboardModels = 1u;
    cfg.sunShadows = 1u;
    cfg.rimLight = 1u;
    return cfg;
}

static inline NeoDesmumeMetalLightingConfig DesmumeMetalParseLightingConfig(NSDictionary* dict,
                                                                            BOOL* outHasExplicit) {
    NeoDesmumeMetalLightingConfig cfg{};
    cfg.structSize = sizeof(cfg);
    cfg.aoDistance = 1.2f;
    cfg.textureFilterMode = NEO_NDS_TEX_FILTER_AUTO;
    if (outHasExplicit) *outHasExplicit = NO;
    if (![dict isKindOfClass:NSDictionary.class]) return cfg;
    if ([dict[@"aoMode"] respondsToSelector:@selector(unsignedIntValue)]) {
        cfg.aoMode = std::min<uint32_t>([dict[@"aoMode"] unsignedIntValue], NEO_NDS_AO_MXAO);
    }
    if ([dict[@"aoDistance"] respondsToSelector:@selector(floatValue)]) {
        cfg.aoDistance = std::clamp([dict[@"aoDistance"] floatValue], 0.4f, 3.0f);
    }
    if ([dict[@"smoothedModels"] respondsToSelector:@selector(boolValue)]) {
        cfg.smoothedModels = [dict[@"smoothedModels"] boolValue] ? 1u : 0u;
    }
    if ([dict[@"billboardModels"] respondsToSelector:@selector(boolValue)]) {
        cfg.billboardModels = [dict[@"billboardModels"] boolValue] ? 1u : 0u;
    }
    if ([dict[@"sunShadows"] respondsToSelector:@selector(boolValue)]) {
        cfg.sunShadows = [dict[@"sunShadows"] boolValue] ? 1u : 0u;
    }
    if ([dict[@"rimLight"] respondsToSelector:@selector(boolValue)]) {
        cfg.rimLight = [dict[@"rimLight"] boolValue] ? 1u : 0u;
    }
    if ([dict[@"textureFilterMode"] respondsToSelector:@selector(unsignedIntValue)]) {
        const uint32_t rawF = [dict[@"textureFilterMode"] unsignedIntValue];
        cfg.textureFilterMode = (rawF <= NEO_NDS_TEX_FILTER_NATIVE)
                                    ? rawF
                                    : NEO_NDS_TEX_FILTER_AUTO;
    }
    if (outHasExplicit && [dict[@"hasPerGameLightingOverride"] respondsToSelector:@selector(boolValue)]) {
        *outHasExplicit = [dict[@"hasPerGameLightingOverride"] boolValue];
    }
    return cfg;
}

// ============================================================================
// Chain-Safe iOS Portrait Orientation Hook
// ============================================================================

typedef UIInterfaceOrientationMask (*DesmumeMetalOrientationIMP)(
    id, SEL, UIApplication*, UIWindow*);

static UIInterfaceOrientationMask gDesmumeGameOrientationMask = 0;
static NSMutableSet<NSString*>* gDesmumeOrientInstalledClasses = nil;
static NSMutableSet<NSValue*>* gDesmumeOrientInstalledIMPs = nil;
static id<UIApplicationDelegate> gDesmumeOrientRetainedDelegate = nil;

static SEL DesmumeMetalOrientationSelector(void) {
    return @selector(application:supportedInterfaceOrientationsForWindow:);
}

static UIInterfaceOrientationMask DesmumeMetalInfoPlistMask(void) {
    const BOOL iPad = (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad);
    return iPad ? UIInterfaceOrientationMaskAll : UIInterfaceOrientationMaskAllButUpsideDown;
}

static void DesmumeMetalRememberOrientationIMP(IMP implementation) {
    if (implementation == NULL) return;
    if (gDesmumeOrientInstalledIMPs == nil) gDesmumeOrientInstalledIMPs = [NSMutableSet set];
    [gDesmumeOrientInstalledIMPs addObject:[NSValue valueWithPointer:(const void*)implementation]];
}

static BOOL DesmumeMetalIsOurOrientationIMP(IMP implementation) {
    if (implementation == NULL || gDesmumeOrientInstalledIMPs == nil) return NO;
    return [gDesmumeOrientInstalledIMPs
        containsObject:[NSValue valueWithPointer:(const void*)implementation]];
}

static BOOL DesmumeMetalInstallOrientationOnClass(Class cls) {
    if (cls == Nil) return NO;
    NSString* name = NSStringFromClass(cls);
    if (gDesmumeOrientInstalledClasses == nil) gDesmumeOrientInstalledClasses = [NSMutableSet set];
    if ([gDesmumeOrientInstalledClasses containsObject:name]) return YES;
    SEL selector = DesmumeMetalOrientationSelector();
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
        DesmumeMetalOrientationIMP original =
            reinterpret_cast<DesmumeMetalOrientationIMP>(method_getImplementation(own));
        if (DesmumeMetalIsOurOrientationIMP(reinterpret_cast<IMP>(original))) {
            [gDesmumeOrientInstalledClasses addObject:name];
            return YES;
        }
        replacement = imp_implementationWithBlock(^UIInterfaceOrientationMask(
            id receiver, UIApplication* application, UIWindow* window) {
            const UIInterfaceOrientationMask game = gDesmumeGameOrientationMask;
            if (game != 0) return game;
            return original(receiver, selector, application, window);
        });
        method_setImplementation(own, replacement);
    } else {
        Method inherited = class_getInstanceMethod(cls, selector);
        DesmumeMetalOrientationIMP superImpl =
            inherited != NULL
                ? reinterpret_cast<DesmumeMetalOrientationIMP>(method_getImplementation(inherited))
                : NULL;
        if (superImpl != NULL && DesmumeMetalIsOurOrientationIMP(reinterpret_cast<IMP>(superImpl))) {
            [gDesmumeOrientInstalledClasses addObject:name];
            return YES;
        }
        if (inherited != NULL && method_getTypeEncoding(inherited) != NULL) {
            types = method_getTypeEncoding(inherited);
        }
        replacement = imp_implementationWithBlock(^UIInterfaceOrientationMask(
            id receiver, UIApplication* application, UIWindow* window) {
            const UIInterfaceOrientationMask game = gDesmumeGameOrientationMask;
            if (game != 0) return game;
            if (superImpl != NULL) return superImpl(receiver, selector, application, window);
            return DesmumeMetalInfoPlistMask();
        });
        if (!class_addMethod(cls, selector, replacement, types)) {
            imp_removeBlock(replacement);
            return NO;
        }
    }
    DesmumeMetalRememberOrientationIMP(replacement);
    [gDesmumeOrientInstalledClasses addObject:name];
    return YES;
}

@interface RBDesmumeMetalOrientationLoader : NSObject
@end

@implementation RBDesmumeMetalOrientationLoader
+ (void)load {
    Class flutterDelegate = NSClassFromString(@"FlutterAppDelegate");
    if (flutterDelegate != Nil) DesmumeMetalInstallOrientationOnClass(flutterDelegate);
}
@end

static void DesmumeMetalOrientationInstall(void) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ DesmumeMetalOrientationInstall(); });
        return;
    }
    UIApplication* app = UIApplication.sharedApplication;
    id<UIApplicationDelegate> del = app.delegate;
    if (del == nil) return;
    Class cls = [(NSObject*)del class];
    SEL sel = DesmumeMetalOrientationSelector();
    if ([(NSObject*)del respondsToSelector:sel] &&
        DesmumeMetalIsOurOrientationIMP(class_getMethodImplementation(cls, sel))) {
        return;
    }
    if (!DesmumeMetalInstallOrientationOnClass(cls)) return;
    gDesmumeOrientRetainedDelegate = del;
    app.delegate = nil;
    app.delegate = gDesmumeOrientRetainedDelegate;
}

static void DesmumeMetalRefreshOrientations(void) {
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

static void DesmumeMetalSetGameOrientationMask(UIInterfaceOrientationMask mask) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ DesmumeMetalSetGameOrientationMask(mask); });
        return;
    }
    if (gDesmumeGameOrientationMask == mask) return;
    gDesmumeGameOrientationMask = mask;
    DesmumeMetalRefreshOrientations();
}

// ============================================================================
// Virtual Nintendo DS Touch Overlay (D-Pad, ABXY, L/R, Start/Select + Menu/HUD)
// ============================================================================

@interface RBDesmumeMetalOverlayView : UIView
@property(nonatomic, copy) void (^onButtonMaskChanged)(uint32_t mask);
@property(nonatomic, copy) void (^onMenuPressed)(void);
@property(nonatomic, copy) void (^onPerformanceTogglePressed)(void);
@property(nonatomic, assign) BOOL controlsHidden;
@property(nonatomic, assign) BOOL chromeButtonsHidden;
@property(nonatomic, assign) BOOL hudActive;
- (void)releaseAllTouches;
@end

@implementation RBDesmumeMetalOverlayView {
    NSMutableArray<UIView*>* _controlViews;
    NSMutableDictionary<NSValue*, NSNumber*>* _buttonMasks;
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
    _menuBtn.accessibilityIdentifier = @"desmume-metal-menu-button";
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
    _perfBtn.accessibilityIdentifier = @"desmume-metal-performance-button";
    _perfBtn.accessibilityLabel = @"Performance Graph";
    _perfBtn.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.65];
    _perfBtn.layer.cornerRadius = 22.0;
    _perfBtn.layer.borderWidth = 1.25;
    [_perfBtn addTarget:self action:@selector(perfTap) forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:_perfBtn];
    [self updatePerfButtonAppearance];

    auto addPad = ^(NSString* title, uint32_t bit, CGFloat radius) {
        UILabel* lbl = [[UILabel alloc] initWithFrame:CGRectZero];
        lbl.text = title;
        lbl.textAlignment = NSTextAlignmentCenter;
        lbl.textColor = [UIColor.whiteColor colorWithAlphaComponent:0.88];
        lbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
        lbl.backgroundColor = [UIColor.whiteColor colorWithAlphaComponent:0.16];
        lbl.layer.cornerRadius = radius;
        lbl.layer.masksToBounds = YES;
        lbl.layer.borderWidth = 1.0;
        lbl.layer.borderColor = [UIColor.whiteColor colorWithAlphaComponent:0.28].CGColor;
        lbl.userInteractionEnabled = NO;
        [self addSubview:lbl];
        [self->_controlViews addObject:lbl];
        self->_buttonMasks[[NSValue valueWithNonretainedObject:lbl]] = @(bit);
    };

    addPad(@"A", NEO_NDS_BTN_A, 24);
    addPad(@"B", NEO_NDS_BTN_B, 24);
    addPad(@"X", NEO_NDS_BTN_X, 24);
    addPad(@"Y", NEO_NDS_BTN_Y, 24);
    addPad(@"▲", NEO_NDS_BTN_UP, 14);
    addPad(@"▼", NEO_NDS_BTN_DOWN, 14);
    addPad(@"◀", NEO_NDS_BTN_LEFT, 14);
    addPad(@"▶", NEO_NDS_BTN_RIGHT, 14);
    addPad(@"L", NEO_NDS_BTN_L, 14);
    addPad(@"R", NEO_NDS_BTN_R, 14);
    addPad(@"SEL", NEO_NDS_BTN_SELECT, 11);
    addPad(@"STA", NEO_NDS_BTN_START, 11);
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

- (void)setChromeButtonsHidden:(BOOL)chromeButtonsHidden {
    _chromeButtonsHidden = chromeButtonsHidden;
    _menuBtn.hidden = chromeButtonsHidden;
    _perfBtn.hidden = chromeButtonsHidden;
}

- (void)releaseAllTouches {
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
        const CGFloat baseY = h - safe.bottom - 148.0;
        const CGFloat leftX = safe.left + 22.0;
        const CGFloat rightX = w - safe.right - 22.0;

        const CGFloat dpCx = leftX + 64.0;
        const CGFloat dpCy = baseY + 60.0;
        [self viewForBit:NEO_NDS_BTN_UP].frame    = CGRectMake(dpCx - 20.0, dpCy - 56.0, 40.0, 40.0);
        [self viewForBit:NEO_NDS_BTN_DOWN].frame  = CGRectMake(dpCx - 20.0, dpCy + 16.0, 40.0, 40.0);
        [self viewForBit:NEO_NDS_BTN_LEFT].frame  = CGRectMake(dpCx - 56.0, dpCy - 20.0, 40.0, 40.0);
        [self viewForBit:NEO_NDS_BTN_RIGHT].frame = CGRectMake(dpCx + 16.0, dpCy - 20.0, 40.0, 40.0);

        const CGFloat abCx = rightX - 64.0;
        const CGFloat abCy = baseY + 60.0;
        [self viewForBit:NEO_NDS_BTN_A].frame = CGRectMake(abCx + 24.0, abCy - 24.0, 48.0, 48.0);
        [self viewForBit:NEO_NDS_BTN_B].frame = CGRectMake(abCx - 24.0, abCy + 24.0, 48.0, 48.0);
        [self viewForBit:NEO_NDS_BTN_X].frame = CGRectMake(abCx - 24.0, abCy - 72.0, 48.0, 48.0);
        [self viewForBit:NEO_NDS_BTN_Y].frame = CGRectMake(abCx - 72.0, abCy - 24.0, 48.0, 48.0);

        const CGFloat shY = safe.top + 60.0;
        [self viewForBit:NEO_NDS_BTN_L].frame = CGRectMake(leftX, shY, 68.0, 34.0);
        [self viewForBit:NEO_NDS_BTN_R].frame = CGRectMake(rightX - 68.0, shY, 68.0, 34.0);

        const CGFloat ssY = h - safe.bottom - 34.0;
        [self viewForBit:NEO_NDS_BTN_SELECT].frame = CGRectMake(w * 0.5 - 64.0, ssY, 54.0, 24.0);
        [self viewForBit:NEO_NDS_BTN_START].frame  = CGRectMake(w * 0.5 + 10.0, ssY, 54.0, 24.0);
    } else {
        const CGFloat leftX = safe.left + 18.0;
        const CGFloat rightX = w - safe.right - 18.0;
        const CGFloat ssY = h - safe.bottom - 28.0;
        const CGFloat deckCy = ssY - 72.0;

        const CGFloat dpCx = leftX + 58.0;
        [self viewForBit:NEO_NDS_BTN_UP].frame    = CGRectMake(dpCx - 18.0, deckCy - 52.0, 36.0, 36.0);
        [self viewForBit:NEO_NDS_BTN_DOWN].frame  = CGRectMake(dpCx - 18.0, deckCy + 16.0, 36.0, 36.0);
        [self viewForBit:NEO_NDS_BTN_LEFT].frame  = CGRectMake(dpCx - 52.0, deckCy - 18.0, 36.0, 36.0);
        [self viewForBit:NEO_NDS_BTN_RIGHT].frame = CGRectMake(dpCx + 16.0, deckCy - 18.0, 36.0, 36.0);

        const CGFloat abCx = rightX - 60.0;
        [self viewForBit:NEO_NDS_BTN_A].frame = CGRectMake(abCx + 20.0, deckCy - 21.0, 42.0, 42.0);
        [self viewForBit:NEO_NDS_BTN_B].frame = CGRectMake(abCx - 21.0, deckCy + 20.0, 42.0, 42.0);
        [self viewForBit:NEO_NDS_BTN_X].frame = CGRectMake(abCx - 21.0, deckCy - 62.0, 42.0, 42.0);
        [self viewForBit:NEO_NDS_BTN_Y].frame = CGRectMake(abCx - 62.0, deckCy - 21.0, 42.0, 42.0);

        const CGFloat shY = deckCy - 92.0;
        [self viewForBit:NEO_NDS_BTN_L].frame = CGRectMake(leftX, shY, 64.0, 30.0);
        [self viewForBit:NEO_NDS_BTN_R].frame = CGRectMake(rightX - 64.0, shY, 64.0, 30.0);

        [self viewForBit:NEO_NDS_BTN_SELECT].frame = CGRectMake(w * 0.5 - 60.0, ssY, 54.0, 24.0);
        [self viewForBit:NEO_NDS_BTN_START].frame  = CGRectMake(w * 0.5 + 6.0, ssY, 54.0, 24.0);
    }
}

// Pass through any touch NOT landing on a control so the underlying DS bottom touchscreen receives it!
- (UIView*)hitTest:(CGPoint)point withEvent:(UIEvent*)event {
    (void)event;
    if (!_menuBtn.hidden && CGRectContainsPoint(CGRectInset(_menuBtn.frame, -6, -6), point)) return _menuBtn;
    if (!_perfBtn.hidden && CGRectContainsPoint(CGRectInset(_perfBtn.frame, -6, -6), point)) return _perfBtn;
    if (self.controlsHidden) return nil;
    for (NSValue* key in _buttonMasks) {
        UIView* v = (UIView*)key.nonretainedObjectValue;
        if (!v.hidden && CGRectContainsPoint(CGRectInset(v.frame, -8, -8), point)) return self;
    }
    return nil;
}

- (void)recomputeTouches:(NSSet<UITouch*>*)allTouches {
    uint32_t mask = 0;
    for (UITouch* t in allTouches) {
        if (t.view != self) continue;
        if (t.phase == UITouchPhaseEnded || t.phase == UITouchPhaseCancelled) continue;
        const CGPoint pt = [t locationInView:self];
        for (NSValue* key in _buttonMasks) {
            UIView* v = (UIView*)key.nonretainedObjectValue;
            if (!v.hidden && CGRectContainsPoint(CGRectInset(v.frame, -8, -8), pt)) {
                mask |= _buttonMasks[key].unsignedIntValue;
            }
        }
    }
    if (mask != _touchButtons) {
        _touchButtons = mask;
        if (self.onButtonMaskChanged) self.onButtonMaskChanged(mask);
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

@interface RBDesmumeMetalMenuRow : NSObject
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

@implementation RBDesmumeMetalMenuRow
+ (instancetype)rowWithTitle:(NSString*)title
                      detail:(nullable NSString*)detail
                 destructive:(BOOL)destructive
                     handler:(void (^)(void))handler {
    RBDesmumeMetalMenuRow* r = [[RBDesmumeMetalMenuRow alloc] init];
    r.title = title;
    r.detail = detail;
    r.destructive = destructive;
    r.handler = handler;
    return r;
}
@end

static inline NSString* DMMLoc(NSString* localeTag, NSString* fr, NSString* en) {
    return DesmumeMetalLocalized(localeTag, fr, en);
}

@interface RBDesmumeMetalMenuViewController : UITableViewController
@property(nonatomic, copy) NSArray<NSDictionary*>* sections;
@property(nonatomic, copy) NSString* localeTag;
@property(nonatomic, copy) void (^onResume)(void);
@property(nonatomic, copy) void (^onQuit)(void);
@property(nonatomic, copy, nullable) void (^onWillAppear)(void);
- (void)moveSelectionBy:(NSInteger)delta;
- (void)activateSelection;
@end

@implementation RBDesmumeMetalMenuViewController {
    NSIndexPath* _selectedPath;
}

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
    if (self.title.length == 0) self.title = @"DeSmuME Metal 4";
    if (self.navigationController == nil || self.navigationController.viewControllers.count <= 1) {
        self.navigationItem.leftBarButtonItem =
            [[UIBarButtonItem alloc] initWithTitle:DMMLoc(self.localeTag, @"Quitter", @"Quit")
                                             style:UIBarButtonItemStylePlain
                                            target:self
                                            action:@selector(quitTapped)];
        self.navigationItem.leftBarButtonItem.tintColor = UIColor.systemRedColor;
    }
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:DMMLoc(self.localeTag, @"Reprendre", @"Resume")
                                         style:UIBarButtonItemStyleDone
                                        target:self
                                        action:@selector(resumeTapped)];
    self.tableView.backgroundColor = [UIColor colorWithRed:0.08 green:0.08 blue:0.10 alpha:1.0];
    self.tableView.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.12];
}

- (void)quitTapped { if (self.onQuit) self.onQuit(); }
- (void)resumeTapped { if (self.onResume) self.onResume(); }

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

- (void)moveSelectionBy:(NSInteger)delta {
    NSArray<NSIndexPath*>* all = [self allIndexPaths];
    if (all.count == 0) return;
    NSInteger idx = 0;
    if (_selectedPath) {
        NSUInteger found = [all indexOfObject:_selectedPath];
        if (found != NSNotFound) idx = ((NSInteger)found + delta + (NSInteger)all.count) % (NSInteger)all.count;
    }
    _selectedPath = all[(NSUInteger)idx];
    [self.tableView selectRowAtIndexPath:_selectedPath animated:YES scrollPosition:UITableViewScrollPositionMiddle];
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
    static NSString* const kCellId = @"DMMenuCell";
    UITableViewCell* cell = [tableView dequeueReusableCellWithIdentifier:kCellId];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:kCellId];
        cell.backgroundColor = [UIColor colorWithRed:0.13 green:0.13 blue:0.16 alpha:1.0];
        cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        cell.detailTextLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightRegular];
        cell.detailTextLabel.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
    }
    RBDesmumeMetalMenuRow* row = self.sections[(NSUInteger)indexPath.section][@"rows"][(NSUInteger)indexPath.row];
    cell.textLabel.text = row.title;
    cell.textLabel.textColor = row.disabled
                                   ? [UIColor colorWithWhite:0.46 alpha:1.0]
                                   : (row.destructive ? UIColor.systemRedColor : UIColor.whiteColor);
    cell.detailTextLabel.text = row.detail ?: @"";
    cell.detailTextLabel.textColor = row.disabled
                                         ? [UIColor colorWithWhite:0.42 alpha:1.0]
                                         : [UIColor colorWithWhite:0.78 alpha:1.0];
    cell.accessoryType = row.disabled
                             ? UITableViewCellAccessoryNone
                             : (row.checked ? UITableViewCellAccessoryCheckmark
                                            : UITableViewCellAccessoryDisclosureIndicator);
    cell.tintColor = UIColor.systemBlueColor;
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
    RBDesmumeMetalMenuRow* row = self.sections[(NSUInteger)indexPath.section][@"rows"][(NSUInteger)indexPath.row];
    return !row.disabled;
}
- (void)tableView:(UITableView*)tableView didSelectRowAtIndexPath:(NSIndexPath*)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    _selectedPath = indexPath;
    RBDesmumeMetalMenuRow* row = self.sections[(NSUInteger)indexPath.section][@"rows"][(NSUInteger)indexPath.row];
    if (row.disabled) return;
    if (row.handler) row.handler();
}
@end

// ============================================================================
// Per-Game Lighting Settings Panel (matching RewindBox Lighting design)
// ============================================================================

@interface RBDesmumeMetalLightingViewController : UITableViewController
@property(nonatomic, copy) NSString* localeTag;
@property(nonatomic, assign) NeoDesmumeMetalLightingConfig config;
@property(nonatomic, copy, nullable) void (^onChange)(NeoDesmumeMetalLightingConfig cfg);
@property(nonatomic, copy, nullable) void (^onReset)(void);
@property(nonatomic, copy, nullable) void (^onResume)(void);
@end

@implementation RBDesmumeMetalLightingViewController {
    UISegmentedControl* _aoControl;
    UILabel* _distTitleLabel;
    UILabel* _distValueLabel;
    UISlider* _distSlider;
}

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = DMMLoc(self.localeTag, @"Éclairage", @"Lighting");
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:DMMLoc(self.localeTag, @"Reprendre", @"Resume")
                                         style:UIBarButtonItemStyleDone
                                        target:self
                                        action:@selector(resumeTapped)];
    self.tableView.backgroundColor = [UIColor colorWithRed:0.08 green:0.08 blue:0.10 alpha:1.0];
    self.tableView.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 62.0;
}

- (void)resumeTapped {
    if (self.onResume) self.onResume();
}

- (void)updateDistanceStateAnimated:(BOOL)animated {
    const BOOL enabled = (_config.aoMode > NEO_NDS_AO_OFF);
    const CGFloat alpha = enabled ? 1.0 : 0.42;
    void (^apply)(void) = ^{
        self->_distTitleLabel.alpha = alpha;
        self->_distValueLabel.alpha = alpha;
        self->_distSlider.alpha = alpha;
        self->_distSlider.enabled = enabled;
    };
    if (animated) {
        [UIView animateWithDuration:0.18 animations:apply];
    } else {
        apply();
    }
}

- (void)aoSegmentChanged:(UISegmentedControl*)sender {
    _config.aoMode = std::min<uint32_t>(uint32_t(std::max<NSInteger>(0, sender.selectedSegmentIndex)), NEO_NDS_AO_MXAO);
    [self updateDistanceStateAnimated:YES];
    if (self.onChange) self.onChange(_config);
}

- (void)distanceSliderChanged:(UISlider*)sender {
    const float snapped = std::roundf(sender.value * 10.0f) / 10.0f;
    _config.aoDistance = std::clamp(snapped, 0.4f, 3.0f);
    if (_distValueLabel) {
        _distValueLabel.text = [NSString stringWithFormat:@"%.1f", _config.aoDistance];
    }
    if (self.onChange) self.onChange(_config);
}

- (void)toggleChanged:(UISwitch*)sender {
    const uint32_t val = sender.isOn ? 1u : 0u;
    switch (sender.tag) {
        case 2: _config.smoothedModels = val; break;
        case 3: _config.billboardModels = val; break;
        case 4: _config.sunShadows = val; break;
        case 5: _config.rimLight = val; break;
        default: break;
    }
    if (self.onChange) self.onChange(_config);
}

- (NSInteger)numberOfSectionsInTableView:(UITableView*)tableView {
    (void)tableView;
    return 2;
}

- (NSInteger)tableView:(UITableView*)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    return (section == 0) ? 6 : 1;
}

- (NSString*)tableView:(UITableView*)tableView titleForFooterInSection:(NSInteger)section {
    (void)tableView;
    if (section == 1) {
        return DMMLoc(self.localeTag, @"Réglages mémorisés pour ce jeu", @"Settings saved for this game");
    }
    return nil;
}

- (UITableViewCell*)makeToggleCellWithTitle:(NSString*)title
                                    subtitle:(NSString*)subtitle
                                          isOn:(BOOL)isOn
                                           tag:(NSInteger)tag {
    UITableViewCell* cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.backgroundColor = [UIColor colorWithRed:0.13 green:0.13 blue:0.16 alpha:1.0];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.text = title;
    cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    cell.textLabel.textColor = UIColor.whiteColor;
    cell.detailTextLabel.text = subtitle;
    cell.detailTextLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
    cell.detailTextLabel.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
    cell.detailTextLabel.numberOfLines = 2;

    UISwitch* sw = [[UISwitch alloc] init];
    sw.on = isOn;
    sw.tag = tag;
    sw.onTintColor = UIColor.systemBlueColor;
    [sw addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = sw;
    return cell;
}

- (UITableViewCell*)tableView:(UITableView*)tableView cellForRowAtIndexPath:(NSIndexPath*)indexPath {
    (void)tableView;
    if (indexPath.section == 1) {
        UITableViewCell* cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.backgroundColor = [UIColor colorWithRed:0.13 green:0.13 blue:0.16 alpha:1.0];
        cell.textLabel.text = DMMLoc(self.localeTag, @"Réinitialiser pour ce jeu", @"Reset for this game");
        cell.textLabel.textAlignment = NSTextAlignmentCenter;
        cell.textLabel.textColor = UIColor.systemBlueColor;
        cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
        return cell;
    }

    if (indexPath.row == 0) {
        UITableViewCell* cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.backgroundColor = [UIColor colorWithRed:0.13 green:0.13 blue:0.16 alpha:1.0];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;

        UILabel* lbl = [[UILabel alloc] init];
        lbl.translatesAutoresizingMaskIntoConstraints = NO;
        lbl.text = DMMLoc(self.localeTag, @"Occlusion ambiante", @"Ambient occlusion");
        lbl.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
        lbl.textColor = UIColor.whiteColor;

        UISegmentedControl* seg = [[UISegmentedControl alloc] initWithItems:@[
            DMMLoc(self.localeTag, @"Désactivé", @"Off"),
            @"SSAO",
            @"MXAO",
        ]];
        seg.translatesAutoresizingMaskIntoConstraints = NO;
        seg.selectedSegmentIndex = NSInteger(std::min<uint32_t>(_config.aoMode, NEO_NDS_AO_MXAO));
        seg.selectedSegmentTintColor = UIColor.systemBlueColor;
        [seg setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.whiteColor}
                           forState:UIControlStateSelected];
        [seg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1.0]}
                           forState:UIControlStateNormal];
        [seg addTarget:self action:@selector(aoSegmentChanged:) forControlEvents:UIControlEventValueChanged];
        _aoControl = seg;

        [cell.contentView addSubview:lbl];
        [cell.contentView addSubview:seg];
        [NSLayoutConstraint activateConstraints:@[
            [lbl.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:12],
            [lbl.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
            [lbl.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
            [seg.topAnchor constraintEqualToAnchor:lbl.bottomAnchor constant:10],
            [seg.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
            [seg.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
            [seg.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-14],
            [seg.heightAnchor constraintEqualToConstant:34],
        ]];
        return cell;
    }

    if (indexPath.row == 1) {
        UITableViewCell* cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.backgroundColor = [UIColor colorWithRed:0.13 green:0.13 blue:0.16 alpha:1.0];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;

        UILabel* titleLbl = [[UILabel alloc] init];
        titleLbl.translatesAutoresizingMaskIntoConstraints = NO;
        titleLbl.text = DMMLoc(self.localeTag, @"Distance d’occlusion", @"Occlusion distance");
        titleLbl.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
        titleLbl.textColor = UIColor.whiteColor;
        _distTitleLabel = titleLbl;

        UILabel* valLbl = [[UILabel alloc] init];
        valLbl.translatesAutoresizingMaskIntoConstraints = NO;
        valLbl.text = [NSString stringWithFormat:@"%.1f", std::clamp(_config.aoDistance, 0.4f, 3.0f)];
        valLbl.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightMedium];
        valLbl.textColor = [UIColor colorWithWhite:0.82 alpha:1.0];
        _distValueLabel = valLbl;

        UISlider* slider = [[UISlider alloc] init];
        slider.translatesAutoresizingMaskIntoConstraints = NO;
        slider.minimumValue = 0.4f;
        slider.maximumValue = 3.0f;
        slider.value = std::clamp(_config.aoDistance, 0.4f, 3.0f);
        slider.minimumTrackTintColor = UIColor.systemBlueColor;
        [slider addTarget:self action:@selector(distanceSliderChanged:) forControlEvents:UIControlEventValueChanged];
        _distSlider = slider;

        [cell.contentView addSubview:titleLbl];
        [cell.contentView addSubview:valLbl];
        [cell.contentView addSubview:slider];
        [NSLayoutConstraint activateConstraints:@[
            [titleLbl.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:12],
            [titleLbl.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
            [titleLbl.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
            [valLbl.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
            [valLbl.widthAnchor constraintEqualToConstant:34],
            [valLbl.centerYAnchor constraintEqualToAnchor:slider.centerYAnchor],
            [slider.topAnchor constraintEqualToAnchor:titleLbl.bottomAnchor constant:8],
            [slider.leadingAnchor constraintEqualToAnchor:valLbl.trailingAnchor constant:10],
            [slider.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
            [slider.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-12],
        ]];
        [self updateDistanceStateAnimated:NO];
        return cell;
    }

    switch (indexPath.row) {
        case 2:
            return [self makeToggleCellWithTitle:DMMLoc(self.localeTag, @"Modèles lissés", @"Smoothed models")
                                        subtitle:DMMLoc(self.localeTag, @"Versions plus lisses des modèles du jeu", @"Smoother versions of game models")
                                            isOn:(_config.smoothedModels != 0u)
                                             tag:2];
        case 3:
            return [self makeToggleCellWithTitle:DMMLoc(self.localeTag, @"Modèles en volume", @"Billboard models")
                                        subtitle:DMMLoc(self.localeTag, @"Donne du relief aux éléments plats en 3D", @"Replace flat pictures with 3D models")
                                            isOn:(_config.billboardModels != 0u)
                                             tag:3];
        case 4:
            return [self makeToggleCellWithTitle:DMMLoc(self.localeTag, @"Ombres solaires", @"Sun shadows")
                                        subtitle:DMMLoc(self.localeTag, @"Ombres projetées par le soleil", @"Shadows cast by the sun")
                                            isOn:(_config.sunShadows != 0u)
                                             tag:4];
        case 5:
        default:
            return [self makeToggleCellWithTitle:DMMLoc(self.localeTag, @"Lumière de contour", @"Rim light")
                                        subtitle:DMMLoc(self.localeTag, @"Éclairage subtil le long des bords des objets", @"Light along the edges of objects")
                                            isOn:(_config.rimLight != 0u)
                                             tag:5];
    }
}

- (void)tableView:(UITableView*)tableView didSelectRowAtIndexPath:(NSIndexPath*)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 1 && self.onReset) {
        self.onReset();
    }
}

@end

// ============================================================================
// Unified Performance HUD Adapter
// ============================================================================

static RBPerformanceHudSnapshot* DesmumeMetalMakeHudSnapshot(const NeoDesmumeMetalStats* st) {
    RBPerformanceHudSnapshot* snap = [[RBPerformanceHudSnapshot alloc] init];
    snap.engineName = @"DeSmuME Metal 4";
    snap.fps = std::max(0.0, st->nativeFps);
    snap.targetFps = 59.8261;
    snap.presentedFps = (st->fiActive && st->presentedFps > snap.fps + 1.0) ? st->presentedFps : -1.0;
    snap.speedPercent = (st->nativeFps > 0.0) ? (st->nativeFps / 59.8261 * 100.0) : 0.0;

    const uint32_t scale = std::max(1u, st->internalWidth / 256u);
    NSMutableString* res = [NSMutableString stringWithFormat:@"%u×", scale];
    if (st->metalfxSpatialActive) [res appendString:@" MFX"];
    if (st->fiActive) [res appendString:@" FI"];
    snap.resolutionText = res;

    snap.cpuModeText = (st->jitMode == 2) ? @"JIT" : ((st->jitMode == 1) ? @"CCH" : @"INT");
    snap.graphicsApiText =
        (st->rendererMode == NEO_NDS_RENDERER_SOFTWARE_REF)
            ? @"SW"
            : (st->metal4Active ? @"M4" : @"M3");
    snap.gpuMs = st->gpuFrameMs;
    snap.frameMs = st->cpuFrameMs;
    snap.p99Ms = st->p95FrameMs;
    return snap;
}

// ============================================================================
// Full-Screen Native Metal 4 DS Session View Controller
// ============================================================================

@interface RBDesmumeMetalSessionViewController
    : UIViewController <UIAdaptivePresentationControllerDelegate, NeoExternalRenderHost>
@property(nonatomic, copy, nullable) void (^onPrepareShutdown)(void (^completion)(void));
@property(nonatomic, copy) void (^onSessionEnded)(NSString* reason);
@property(nonatomic, copy, nullable) void (^onSettingsChanged)(NSDictionary<NSString*, id>* payload);
@property(nonatomic, copy, nullable) NSString* romPath;
@property(nonatomic, copy, nullable) NSString* contentName;
@property(nonatomic, copy, nullable) NSString* romTitle;
@property(nonatomic, copy, nullable) NSString* statesDir;
@property(nonatomic, copy, nullable) NSString* cacheDir;
@property(nonatomic, copy, nullable) NSString* cheatsDir;
@property(nonatomic, copy, nullable) NSString* skinsDir;
@property(nonatomic, copy, nullable) NSString* frontendDir;
@property(nonatomic, copy, nullable) NSString* gameKey;
@property(nonatomic, copy, nullable) NSString* localeTag;
@property(nonatomic, copy, nullable) NSString* raGameHash;
@property(nonatomic, strong, nullable) NSDictionary* achievementConfiguration;
@property(nonatomic, assign) NeoDesmumeMetalGraphicsConfig graphicsConfig;
@property(nonatomic, assign) BOOL metalfxSpatialSupported;
@property(nonatomic, assign) BOOL metalfxFiSupported;
@property(nonatomic, assign) BOOL showHud;
@property(nonatomic, assign) uint32_t micMode;
@property(nonatomic, assign) uint32_t msaaSamples;
@property(nonatomic, assign) uint32_t shadowMode;
@property(nonatomic, assign) uint32_t smaaPreset;
@property(nonatomic, assign) uint32_t visualTheme;
@property(nonatomic, assign) NeoDesmumeMetalLightingConfig lightingConfig;
@property(nonatomic, assign) BOOL hasPerGameLightingOverride;
- (instancetype)initWithCoreAPI:(const NeoDesmumeMetalAPI*)api renderView:(UIView*)renderView;
- (void)activateSessionInput;
- (void)prepareCheatsAndStartAchievements;
- (void)teardownAchievements;
- (void)teardownAchievementsIncludingChallengeUI:(BOOL)clearChallengeUI;
- (void)restoreGameControllersAndCleanup;
- (void)applyExternalGraphicsConfig:(NeoDesmumeMetalGraphicsConfig)cfg;
- (void)markClosed;
@end

@implementation RBDesmumeMetalSessionViewController {
    const NeoDesmumeMetalAPI* _api;
    UIView* _renderPlaceholderView;
    UIView* _renderView;
    DesmumeMetalSkinOverlay* _skinOverlay;
    RBDesmumeMetalOverlayView* _overlayView;
    RBPerformanceHudView* _perfOverlay;
    UILabel* _toastLabel;
    NSTimer* _hudTimer;
    CADisplayLink* _proMotionLink;
    double _observedDisplayHz;
    RBTranslationSessionHandle* _translationSession;
    DesmumeMetalAchievements* _achievements;
    DesmumeMetalCheats* _cheats;
    BOOL _externalDisplayAttached;
    BOOL _onExternalDisplay;
    BOOL _touchControlsForceHidden;
    BOOL _inLayoutSubviews;

    std::atomic<uint32_t> _touchButtons;
    std::atomic<uint32_t> _gamepadButtons;
    std::atomic<bool> _closed;
    std::atomic<bool> _menuOpen;
    BOOL _inputActivated;
    BOOL _orientationRestored;
    BOOL _appBackgroundPaused;
    BOOL _touchControlsForceShown;
    BOOL _lidClosed;
    BOOL _micHeld;

    BOOL _menuChordHeld;
    uint32_t _selectedSaveSlot;
    BOOL _stateOpInFlight;
    BOOL _pendingPerGameThemePersist;
    BOOL _pendingPerGameLightingPersist;
    BOOL _pendingPerGameLightingReset;

    UINavigationController* _menuNav;
    RBDesmumeMetalMenuViewController* _menuVC;
    NSMapTable<GCController*, id>* _savedExtendedHandlers;

    uint64_t _liveTelemetryGen;
    uint32_t _liveTelemetryTick;

    BOOL _hingeLayoutActive;
    uint32_t _hingeAppliedLayoutMode;
    uint32_t _hingeAppliedScreenGap;
}

- (instancetype)initWithCoreAPI:(const NeoDesmumeMetalAPI*)api renderView:(UIView*)renderView {
    self = [super initWithNibName:nil bundle:nil];
    if (!self) return nil;
    _api = api;
    _renderView = renderView;
    _touchButtons.store(0, std::memory_order_relaxed);
    _gamepadButtons.store(0, std::memory_order_relaxed);
    _closed.store(false, std::memory_order_relaxed);
    _menuOpen.store(false, std::memory_order_relaxed);
    _selectedSaveSlot = 1;
    _savedExtendedHandlers = [NSMapTable weakToStrongObjectsMapTable];
    self.modalPresentationStyle = UIModalPresentationFullScreen;
    return self;
}

- (void)dealloc {
    if (_menuNav) {
        [RBMenuGamepadNavigator detachFromMenuRoot:_menuNav];
        _menuNav = nil;
    }
    _menuVC = nil;
    if (_cheats) {
        [_cheats invalidate];
        _cheats = nil;
    }
    // Never pass `self` into RBAchievementClearChallenges(self) during -dealloc:
    // that helper dispatches an async block capturing `owner` strongly, which
    // resurrects a deallocating UIViewController under ARC and triggers a
    // guaranteed SIGSEGV (EXC_BAD_ACCESS) on the next main runloop turn.
    [self teardownAchievementsIncludingChallengeUI:NO];
    [self restoreGameControllersAndCleanup];
    if (!_orientationRestored) {
        _orientationRestored = YES;
        DesmumeMetalSetGameOrientationMask(0);
    }
}

- (void)prepareCheatsAndStartAchievements {
    if (!_api || _closed.load(std::memory_order_acquire)) return;
    NSDictionary* cfg = self.achievementConfiguration;
    const BOOL hardcoreRequested =
        (cfg != nil && [cfg[@"enabled"] boolValue] && [cfg[@"supported"] boolValue] && [cfg[@"hardcore"] boolValue]);

    __weak __typeof__(self) weakSelf = self;
    _cheats = [[DesmumeMetalCheats alloc] initWithCoreAPI:_api
                                                  romPath:(self.romPath ?: @"")
                                              contentName:[self effectiveContentStem]
                                                 romTitle:(self.romTitle ?: [self effectiveContentStem])
                                                 cacheDir:(self.cacheDir ?: @"")
                                                cheatsDir:(self.cheatsDir ?: @"")
                                                localeTag:(self.localeTag.length > 0 ? self.localeTag : @"en")];
    _cheats.hardcoreBlockedProvider = ^BOOL {
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s) return NO;
        if (s->_achievements != nil) {
            return s->_achievements.hardcoreRestrictionsActive;
        }
        return hardcoreRequested;
    };
    _cheats.onStateChanged = ^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (s) [s reloadMenuData];
    };

    const BOOL hasBootCheats = [_cheats prepareOnBootAllowAutoEnable:!hardcoreRequested];
    [self startAchievementsWithCheatsEnabled:hasBootCheats];
}

- (void)startAchievementsWithCheatsEnabled:(BOOL)cheatsEnabled {
    NSDictionary* cfg = self.achievementConfiguration;
    if (!cfg || !_api || _closed.load(std::memory_order_acquire)) return;

    __weak __typeof__(self) weakSelf = self;
    RBRASetStatusPresenter(cfg, ^(NSString* key, NSString* title, NSString* message, NSTimeInterval duration) {
        (void)key;
        __strong __typeof__(weakSelf) owner = weakSelf;
        if (!owner || owner->_closed.load(std::memory_order_acquire) || owner.achievementConfiguration != cfg) return;
        RBAchievementPresent(owner, 0, title, message, @"", duration, 3, ^UIView* {
            __strong __typeof__(weakSelf) s = weakSelf;
            return s ? s.view : nil;
        }, ^BOOL {
            __strong __typeof__(weakSelf) s = weakSelf;
            return s != nil && !s->_closed.load(std::memory_order_acquire) && s.achievementConfiguration == cfg;
        });
    });

    _achievements = [[DesmumeMetalAchievements alloc] initWithConfiguration:cfg
                                                                        api:_api
                                                                    romPath:(self.romPath ?: @"")
                                                                   cacheDir:(self.cacheDir ?: @"")
                                                                preHashHint:self.raGameHash];
    _achievements.unlocked = ^(NSUInteger achievementID, NSString* title, NSString* description, NSUInteger points) {
        __strong __typeof__(weakSelf) owner = weakSelf;
        if (!owner || owner->_closed.load(std::memory_order_acquire) || owner.achievementConfiguration != cfg ||
            ![cfg[@"notifications"] boolValue]) return;
        RBAchievementPresent(owner, (NSInteger)achievementID, title, description,
                             RBRAPointsText(cfg, points), 4.0, 1, ^UIView* {
            __strong __typeof__(weakSelf) s = weakSelf;
            return s ? s.view : nil;
        }, ^BOOL {
            __strong __typeof__(weakSelf) s = weakSelf;
            return s != nil && !s->_closed.load(std::memory_order_acquire) &&
                   s.achievementConfiguration == cfg && [cfg[@"notifications"] boolValue];
        });
    };
    _achievements.progress = ^(NSUInteger achievementID, NSString* title, NSString* description,
                               NSString* measuredProgress) {
        __strong __typeof__(weakSelf) owner = weakSelf;
        if (!owner || owner->_closed.load(std::memory_order_acquire) || owner.achievementConfiguration != cfg ||
            ![cfg[@"notifications"] boolValue]) return;
        RBAchievementPresent(owner, (NSInteger)achievementID, title, description,
                             measuredProgress ?: @"", 2.2, 2, ^UIView* {
            __strong __typeof__(weakSelf) s = weakSelf;
            return s ? s.view : nil;
        }, ^BOOL {
            __strong __typeof__(weakSelf) s = weakSelf;
            return s != nil && !s->_closed.load(std::memory_order_acquire) &&
                   s.achievementConfiguration == cfg && [cfg[@"notifications"] boolValue];
        });
    };
    _achievements.challenge = ^(NSUInteger achievementID, BOOL active, NSString* title, NSString* description) {
        __strong __typeof__(weakSelf) owner = weakSelf;
        if (!owner || owner->_closed.load(std::memory_order_acquire) || owner.achievementConfiguration != cfg) return;
        if (active && ![cfg[@"notifications"] boolValue]) return;
        RBAchievementChallenge(owner, (NSInteger)achievementID, active, title, description, ^UIView* {
            __strong __typeof__(weakSelf) s = weakSelf;
            return s ? s.view : nil;
        }, ^BOOL {
            __strong __typeof__(weakSelf) s = weakSelf;
            return s != nil && !s->_closed.load(std::memory_order_acquire) &&
                   s.achievementConfiguration == cfg && [cfg[@"notifications"] boolValue];
        });
    };
    [_achievements startWithCheatsEnabled:cheatsEnabled];
}

- (void)teardownAchievements {
    [self teardownAchievementsIncludingChallengeUI:YES];
}

- (void)teardownAchievementsIncludingChallengeUI:(BOOL)clearChallengeUI {
    NSDictionary* raConfig = _achievementConfiguration;
    _achievementConfiguration = nil;
    if (raConfig) RBRASetStatusPresenter(raConfig, nil);
    if (clearChallengeUI) {
        RBAchievementClearChallenges(self);
    }
    if (_achievements) {
        [_achievements shutdown];
        _achievements = nil;
    }
    if (raConfig) RBRAEndSession(raConfig);
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures { return UIRectEdgeAll; }
- (BOOL)shouldAutorotate { return YES; }

- (UIInterfaceOrientationMask)desiredOrientationMask {
    if (_skinOverlay && _skinOverlay.hasSkin && !_skinOverlay.controlsHidden) {
        return _skinOverlay.supportedOrientationMask;
    }
    return UIInterfaceOrientationMaskAllButUpsideDown;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return [self desiredOrientationMask];
}

- (void)refreshOrientationLock {
    if (_closed.load(std::memory_order_acquire)) return;
    DesmumeMetalSetGameOrientationMask([self desiredOrientationMask]);
    if (@available(iOS 16.0, *)) {
        [self setNeedsUpdateOfSupportedInterfaceOrientations];
        [self.view.window.rootViewController setNeedsUpdateOfSupportedInterfaceOrientations];
    }
}

#pragma mark - NeoExternalRenderHost (AirPlay / USB-C External Display)

- (UIView*)renderView {
    return _renderView;
}

- (UIView*)placeholderView {
    return _renderPlaceholderView;
}

- (BOOL)fixedDrawable {
    return NO;
}

- (void)externalSurfaceDidChange:(CGSize)pointSize scale:(CGFloat)scale {
    if (_closed.load(std::memory_order_acquire)) return;
    if (pointSize.width > 1.0 && pointSize.height > 1.0 && scale > 0.0) {
        _onExternalDisplay = YES;
        DesmumeMetalSetCustomScreenRectsSafe(_api, 0, 0, 0, 0, 0, 0, 0, 0, 0);
        const uint32_t pw = uint32_t(std::max(1.0, std::round(pointSize.width * scale)));
        const uint32_t ph = uint32_t(std::max(1.0, std::round(pointSize.height * scale)));
        if (_api && _api->resize) {
            _api->resize(pw, ph, (ph > pw) ? 1 : 0);
        }
    } else {
        _onExternalDisplay = NO;
        [self.view setNeedsLayout];
    }
}

- (void)externalDisplayDidChange:(BOOL)active {
    _onExternalDisplay = active;
    if (!_closed.load(std::memory_order_acquire)) {
        [self.view setNeedsLayout];
    }
}

- (BOOL)shouldHideTouchControls {
    if (_touchControlsForceHidden) return YES;
    if ([GCController controllers].count > 0 && !_touchControlsForceShown) return YES;
    return NO;
}

- (void)refreshTouchOverlayVisibility {
    const BOOL hideAll = [self shouldHideTouchControls];
    if (_skinOverlay) {
        _skinOverlay.controlsHidden = hideAll;
    }
    const BOOL customSkinActive = (_skinOverlay != nil && _skinOverlay.layoutActive);
    _overlayView.controlsHidden = hideAll || customSkinActive;
    _overlayView.chromeButtonsHidden = (customSkinActive && !hideAll && _skinOverlay.hasMenuControl);
    [self refreshOrientationLock];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    self.view.multipleTouchEnabled = YES;

    _renderPlaceholderView = [[UIView alloc] initWithFrame:self.view.bounds];
    _renderPlaceholderView.backgroundColor = UIColor.blackColor;
    _renderPlaceholderView.autoresizingMask = UIViewAutoresizingNone;
    [self.view addSubview:_renderPlaceholderView];

    _renderView.frame = _renderPlaceholderView.bounds;
    _renderView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_renderPlaceholderView addSubview:_renderView];

    __weak __typeof__(self) weakSelf = self;

    // Shared RewindBox Nintendo DS controller skins (.deltaskin / .manicskin)
    _skinOverlay = [[DesmumeMetalSkinOverlay alloc] initWithSkinsDir:self.skinsDir
                                                         frontendDir:self.frontendDir
                                                             gameKey:self.gameKey];
    _skinOverlay.swapScreens = (self.graphicsConfig.swapScreens != 0u);
    _skinOverlay.frame = self.view.bounds;
    _skinOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _skinOverlay.onButtonMaskChanged = ^(uint32_t mask) {
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s || s->_closed.load(std::memory_order_acquire) || s->_menuOpen.load(std::memory_order_acquire)) return;
        s->_touchButtons.store(mask, std::memory_order_relaxed);
        s->_api->set_buttons(mask | s->_gamepadButtons.load(std::memory_order_relaxed));
    };
    _skinOverlay.onTouchScreenChanged = ^(uint16_t dsX, uint16_t dsY, BOOL pressed) {
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s || s->_closed.load(std::memory_order_acquire) || s->_menuOpen.load(std::memory_order_acquire)) return;
        if (s->_api && s->_api->set_touch_raw) {
            s->_api->set_touch_raw(dsX, dsY, pressed ? 1 : 0);
        }
    };
    _skinOverlay.onMenuAction = ^{ [weakSelf presentQuickMenu]; };
    _skinOverlay.onQuickSaveAction = ^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (s) [s performStateOp:YES slot:0];
    };
    _skinOverlay.onQuickLoadAction = ^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (s) [s performStateOp:NO slot:0];
    };
    _skinOverlay.onFastForwardToggleAction = ^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s) return;
        NeoDesmumeMetalGraphicsConfig nc = s.graphicsConfig;
        nc.fastForward = nc.fastForward ? 0u : 1u;
        s.graphicsConfig = nc;
        [s commitGraphicsChange];
    };
    _skinOverlay.onLayoutChanged = ^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s) return;
        [s refreshTouchOverlayVisibility];
        if (!s->_inLayoutSubviews) {
            [s.view setNeedsLayout];
        }
    };
    [self.view addSubview:_skinOverlay];

    _overlayView = [[RBDesmumeMetalOverlayView alloc] initWithFrame:self.view.bounds];
    _overlayView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _overlayView.hudActive = self.showHud;
    _overlayView.onButtonMaskChanged = ^(uint32_t mask) {
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s || s->_closed.load(std::memory_order_acquire) || s->_menuOpen.load(std::memory_order_acquire)) return;
        s->_touchButtons.store(mask, std::memory_order_relaxed);
        s->_api->set_buttons(mask | s->_gamepadButtons.load(std::memory_order_relaxed));
    };
    _overlayView.onMenuPressed = ^{ [weakSelf presentQuickMenu]; };
    _overlayView.onPerformanceTogglePressed = ^{ [weakSelf togglePerformanceHud]; };
    [self.view addSubview:_overlayView];

    _perfOverlay = [[RBPerformanceHudView alloc] initWithFrame:CGRectZero];
    _perfOverlay.engineName = @"DeSmuME Metal 4";
    _perfOverlay.localeIdentifier = self.localeTag;
    _perfOverlay.hidden = !self.showHud;
    [self.view addSubview:_perfOverlay];

    _toastLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _toastLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    _toastLabel.textColor = UIColor.whiteColor;
    _toastLabel.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.82];
    _toastLabel.layer.cornerRadius = 10.0;
    _toastLabel.layer.masksToBounds = YES;
    _toastLabel.textAlignment = NSTextAlignmentCenter;
    _toastLabel.userInteractionEnabled = NO;
    _toastLabel.alpha = 0.0;
    [self.view addSubview:_toastLabel];

    [self refreshTouchOverlayVisibility];

    // Attach universal on-device RewindTranslation overlay session
    NSString* gameId = self.romPath.lastPathComponent.stringByDeletingPathExtension ?: @"nds";
    _translationSession = [RBTranslationSessionHandle
        attachWithEngineId:@"desmume_metal"
                    gameId:gameId
                 gameTitle:self.romTitle ?: gameId
                    locale:self.localeTag
          overlayContainer:self.view
        renderViewProvider:^UIView* _Nullable {
            __strong __typeof__(weakSelf) s = weakSelf;
            return s ? s->_renderView : nil;
        }
        screenDescriptorsProvider:^NSArray<RBTranslationScreenDescriptor*>* {
            __strong __typeof__(weakSelf) s = weakSelf;
            if (!s || !s->_renderPlaceholderView || s->_onExternalDisplay) return @[];
            const CGRect bounds = s.view.bounds;
            const CGRect rvFrame = s->_renderPlaceholderView.frame;
            if (bounds.size.width < 16.0 || bounds.size.height < 16.0 ||
                rvFrame.size.width < 16.0 || rvFrame.size.height < 16.0) {
                return @[];
            }
            const CGRect outRect = CGRectMake(
                rvFrame.origin.x / bounds.size.width,
                rvFrame.origin.y / bounds.size.height,
                rvFrame.size.width / bounds.size.width,
                rvFrame.size.height / bounds.size.height);
            return @[
                [RBTranslationScreenDescriptor screenWithIndex:0
                                                    sourceRect:CGRectMake(0, 0, 1, 1)
                                                    outputRect:outRect
                                                 rotationSteps:0]
            ];
        }];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (!_externalDisplayAttached && !_closed.load(std::memory_order_acquire)) {
        _externalDisplayAttached = YES;
        [NeoExternalDisplayCoordinator.shared attachRenderHost:self];
    }
    [self refreshOrientationLock];
    [self.view setNeedsLayout];
    [self updateDisplayRefreshRateForConfig:self.graphicsConfig];
}

- (void)viewSafeAreaInsetsDidChange {
    [super viewSafeAreaInsetsDidChange];
    [self.view setNeedsLayout];
}

- (void)viewWillTransitionToSize:(CGSize)size
       withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    [_overlayView releaseAllTouches];
    [_skinOverlay releaseAllInputs];
    [self forwardTouch:nil pressed:NO];
    __weak __typeof__(self) weakSelf = self;
    [coordinator animateAlongsideTransition:nil
                                 completion:^(__unused id<UIViewControllerTransitionCoordinatorContext> ctx) {
                                     __strong __typeof__(weakSelf) s = weakSelf;
                                     if (!s) return;
                                     [s.view setNeedsLayout];
                                     [s.view layoutIfNeeded];
                                     [s updateDisplayRefreshRateForConfig:s.graphicsConfig];
                                 }];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    _inLayoutSubviews = YES;
    if (_skinOverlay) {
        if (!CGRectEqualToRect(_skinOverlay.frame, self.view.bounds)) {
            _skinOverlay.frame = self.view.bounds;
        }
        [_skinOverlay layoutIfNeeded];
    }
    _inLayoutSubviews = NO;

    const RBFoldableDisplayLayout fold = RBFoldableLayoutForView(self.view);
    const UIEdgeInsets safe = fold.safeInsets;
    const CGFloat w = fold.viewSize.width;
    const CGFloat h = fold.viewSize.height;
    const BOOL portrait = (h > w);

    const CGFloat renderTop = portrait ? (safe.top + 54.0) : 0.0;
    const CGRect defaultRenderFrame =
        CGRectMake(0.0, renderTop, std::max<CGFloat>(1.0, w), std::max<CGFloat>(1.0, h - renderTop));
    CGRect renderFrame = defaultRenderFrame;

    const BOOL skinLayoutActive = (!_onExternalDisplay && _skinOverlay != nil && _skinOverlay.layoutActive);
    BOOL usingCustomSplitRects = NO;

    if (skinLayoutActive) {
        if (_skinOverlay.hasSplitScreens) {
            renderFrame = self.view.bounds;
            usingCustomSplitRects = YES;
        } else if (!CGRectIsNull(_skinOverlay.combinedScreenFrame) &&
                   _skinOverlay.combinedScreenFrame.size.width > 16.0 &&
                   _skinOverlay.combinedScreenFrame.size.height > 16.0) {
            renderFrame = _skinOverlay.combinedScreenFrame;
        }
        if (_hingeLayoutActive) {
            _hingeLayoutActive = NO;
            _hingeAppliedLayoutMode = self.graphicsConfig.layoutMode;
            _hingeAppliedScreenGap = self.graphicsConfig.screenGap;
            if (!_closed.load(std::memory_order_acquire) && _api && _api->apply_graphics_config) {
                NeoDesmumeMetalGraphicsConfig restoredCfg = self.graphicsConfig;
                _api->apply_graphics_config(&restoredCfg);
            }
        }
    } else {
        // Hinge-aware DS dual-screen split on foldable displays (e.g. iPhone Duo):
        // when user layout is AUTO and a physical crease is present, center the
        // render view across the crease and match screenGap to the crease width
        // without overwriting the user's saved graphicsConfig.
        const BOOL canAutoHinge =
            !_onExternalDisplay &&
            (fold.divisionAxis != RBFoldableDivisionAxisNone) &&
            (self.graphicsConfig.layoutMode == NEO_NDS_LAYOUT_AUTO);
        if (canAutoHinge) {
            renderFrame = RBFoldableHingeCenteredFrame(fold, portrait ? 54.0 : 0.0, defaultRenderFrame);
            const uint32_t targetLayout =
                (fold.divisionAxis == RBFoldableDivisionAxisHorizontal)
                    ? NEO_NDS_LAYOUT_STACKED
                    : NEO_NDS_LAYOUT_SIDE_BY_SIDE;
            const CGFloat creasePt =
                (fold.divisionAxis == RBFoldableDivisionAxisHorizontal)
                    ? fold.divisionRect.size.height
                    : fold.divisionRect.size.width;
            const CGFloat spanPt =
                (fold.divisionAxis == RBFoldableDivisionAxisHorizontal)
                    ? std::max<CGFloat>(1.0, renderFrame.size.height)
                    : std::max<CGFloat>(1.0, renderFrame.size.width);
            const CGFloat virtualSpan =
                (fold.divisionAxis == RBFoldableDivisionAxisHorizontal) ? 384.0 : 512.0;
            const uint32_t hingeGap =
                static_cast<uint32_t>(std::clamp<double>(std::round((creasePt / spanPt) * virtualSpan), 0.0, 96.0));
            if (!_hingeLayoutActive || _hingeAppliedLayoutMode != targetLayout || _hingeAppliedScreenGap != hingeGap) {
                _hingeLayoutActive = YES;
                _hingeAppliedLayoutMode = targetLayout;
                _hingeAppliedScreenGap = hingeGap;
                if (!_closed.load(std::memory_order_acquire) && _api && _api->apply_graphics_config) {
                    NeoDesmumeMetalGraphicsConfig effectiveCfg = self.graphicsConfig;
                    effectiveCfg.layoutMode = targetLayout;
                    effectiveCfg.screenGap = std::max<uint32_t>(effectiveCfg.screenGap, hingeGap);
                    _api->apply_graphics_config(&effectiveCfg);
                }
            }
        } else if (_hingeLayoutActive) {
            _hingeLayoutActive = NO;
            _hingeAppliedLayoutMode = self.graphicsConfig.layoutMode;
            _hingeAppliedScreenGap = self.graphicsConfig.screenGap;
            if (!_closed.load(std::memory_order_acquire) && _api && _api->apply_graphics_config) {
                NeoDesmumeMetalGraphicsConfig restoredCfg = self.graphicsConfig;
                _api->apply_graphics_config(&restoredCfg);
            }
        }
    }

    if (!CGRectEqualToRect(_renderPlaceholderView.frame, renderFrame)) {
        _renderPlaceholderView.frame = renderFrame;
    }
    if (!_onExternalDisplay && _renderView.superview == _renderPlaceholderView &&
        !CGRectEqualToRect(_renderView.frame, _renderPlaceholderView.bounds)) {
        _renderView.frame = _renderPlaceholderView.bounds;
    }

    if (!_closed.load(std::memory_order_acquire)) {
        if (usingCustomSplitRects && renderFrame.size.width > 1.0 && renderFrame.size.height > 1.0) {
            auto normRect = [&](CGRect r, float out[4]) {
                if (CGRectIsNull(r) || r.size.width < 1.0 || r.size.height < 1.0) {
                    out[0] = out[1] = out[2] = out[3] = 0.0f;
                    return;
                }
                out[0] = float((r.origin.x - renderFrame.origin.x) / renderFrame.size.width);
                out[1] = float((r.origin.y - renderFrame.origin.y) / renderFrame.size.height);
                out[2] = float(r.size.width / renderFrame.size.width);
                out[3] = float(r.size.height / renderFrame.size.height);
            };
            float tn[4] = {0}, bn[4] = {0};
            normRect(_skinOverlay.topScreenFrame, tn);
            normRect(_skinOverlay.bottomScreenFrame, bn);
            DesmumeMetalSetCustomScreenRectsSafe(_api, 1,
                                                 tn[0], tn[1], tn[2], tn[3],
                                                 bn[0], bn[1], bn[2], bn[3]);
        } else {
            const uint32_t effectiveLayout =
                _hingeLayoutActive ? _hingeAppliedLayoutMode : self.graphicsConfig.layoutMode;
            const BOOL isStackedPortrait =
                !_onExternalDisplay && !skinLayoutActive && portrait &&
                (effectiveLayout == NEO_NDS_LAYOUT_AUTO || effectiveLayout == NEO_NDS_LAYOUT_STACKED);
            const BOOL widePortrait = (w / std::max<CGFloat>(1.0, h)) >= 0.58;
            const BOOL horizontalHinge =
                _hingeLayoutActive && (fold.divisionAxis == RBFoldableDivisionAxisHorizontal);
            const BOOL useFullPortraitRects =
                isStackedPortrait && ([self shouldHideTouchControls] || widePortrait || horizontalHinge);
            if (useFullPortraitRects && renderFrame.size.width > 1.0 && renderFrame.size.height > 1.0) {
                const CGFloat rfW = renderFrame.size.width;
                const CGFloat rfH = renderFrame.size.height;
                const uint32_t effectiveGap = _hingeLayoutActive
                    ? std::max<uint32_t>(self.graphicsConfig.screenGap, _hingeAppliedScreenGap)
                    : self.graphicsConfig.screenGap;
                const CGFloat gapPt =
                    std::clamp<CGFloat>(CGFloat(effectiveGap), 0.0, 96.0) * (std::min(rfW, rfH) / 384.0);
                const CGFloat bottomReserve = horizontalHinge
                    ? 0.0
                    : ([self shouldHideTouchControls] ? (safe.bottom + 4.0) : (safe.bottom + 40.0));
                const CGFloat usableH = std::max<CGFloat>(2.0, rfH - bottomReserve);
                const CGFloat availH = std::max<CGFloat>(2.0, usableH - gapPt);
                CGFloat sH = availH * 0.5;
                CGFloat sW = sH * (256.0 / 192.0);
                if (sW > rfW) {
                    sW = rfW;
                    sH = sW * (192.0 / 256.0);
                }
                const CGFloat totalH = sH * 2.0 + gapPt;
                const CGFloat startX = (rfW - sW) * 0.5;
                const CGFloat startY = std::max<CGFloat>(0.0, (usableH - totalH) * 0.5);
                const float nx = float(startX / rfW);
                const float nw = float(sW / rfW);
                const float nh = float(sH / rfH);
                const float tny = float(startY / rfH);
                const float bny = float((startY + sH + gapPt) / rfH);
                DesmumeMetalSetCustomScreenRectsSafe(_api, 1,
                                                     nx, tny, nw, nh,
                                                     nx, bny, nw, nh);
            } else {
                DesmumeMetalSetCustomScreenRectsSafe(_api, 0, 0, 0, 0, 0, 0, 0, 0, 0);
            }
        }
    }

    const CGRect safeBounds = CGRectMake(safe.left, safe.top,
                                         std::max<CGFloat>(1.0, w - safe.left - safe.right),
                                         std::max<CGFloat>(1.0, h - safe.top - safe.bottom));
    const CGFloat topBtnY = portrait ? (safe.top + 6.0) : (safe.top + 8.0);
    const CGFloat minHudX = safe.left + 116.0;
    const CGFloat maxHudRight = w - safe.right - 12.0;
    const CGFloat cardW = std::min<CGFloat>(252.0, std::max<CGFloat>(164.0, maxHudRight - minHudX));
    const CGFloat cardH = portrait ? 96.0 : 102.0;
    CGRect hudFrame = CGRectMake(maxHudRight - cardW, topBtnY, cardW, cardH);
    hudFrame = RBFoldableAvoidRect(hudFrame, fold.divisionRect, safeBounds);
    hudFrame = RBFoldableAvoidRect(hudFrame, fold.occlusionRect, safeBounds);
    _perfOverlay.frame = hudFrame;

    const CGFloat toastW = std::min<CGFloat>(300.0, std::max<CGFloat>(180.0, w - 40.0));
    CGRect toastFrame = CGRectMake((w - toastW) * 0.5, h - safe.bottom - 52.0, toastW, 34.0);
    toastFrame = RBFoldableAvoidRect(toastFrame, fold.divisionRect, safeBounds);
    _toastLabel.frame = toastFrame;

    if (!_onExternalDisplay) {
        const CGFloat scale = fold.displayScale;
        const uint32_t pw = uint32_t(std::max(1.0, _renderView.bounds.size.width * scale));
        const uint32_t ph = uint32_t(std::max(1.0, _renderView.bounds.size.height * scale));
        if (!_closed.load(std::memory_order_acquire) && _api && _api->resize) {
            _api->resize(pw, ph, portrait ? 1 : 0);
        }
    }
    [_translationSession setNeedsLayoutUpdate];
}

// Direct DS bottom-screen touch forwarding
- (void)forwardTouch:(UITouch*)touch pressed:(BOOL)pressed {
    if (_closed.load(std::memory_order_acquire) || _menuOpen.load(std::memory_order_acquire) ||
        !_api || !_api->set_touch_view_point) return;
    if (!pressed || !touch) {
        _api->set_touch_view_point(0, 0, 1, 1, 0);
        return;
    }
    const CGPoint pt = [touch locationInView:_renderView];
    _api->set_touch_view_point(float(pt.x), float(pt.y),
                               float(_renderView.bounds.size.width),
                               float(_renderView.bounds.size.height), 1);
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    if (UITouch* t = touches.anyObject) [self forwardTouch:t pressed:YES];
}
- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    if (UITouch* t = touches.anyObject) [self forwardTouch:t pressed:YES];
}
- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    [self forwardTouch:touches.anyObject pressed:NO];
}
- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    [self forwardTouch:touches.anyObject pressed:NO];
}

- (void)activateSessionInput {
    if (_closed.load(std::memory_order_acquire) || _inputActivated) return;
    _inputActivated = YES;
    [self bindGameControllers];

    NSNotificationCenter* nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(onControllerChanged:) name:GCControllerDidConnectNotification object:nil];
    [nc addObserver:self selector:@selector(onControllerChanged:) name:GCControllerDidDisconnectNotification object:nil];
    [nc addObserver:self selector:@selector(onMemoryWarning:) name:UIApplicationDidReceiveMemoryWarningNotification object:nil];
    [nc addObserver:self selector:@selector(onAppWillResignActive:) name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(onAppDidBecomeActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(onAppDidEnterBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];

    // LiveDebug telemetry hook (canonical Nintendo DS Libretro path so the DeSmuME lease matches)
    NSString* stem = self.romPath.lastPathComponent.stringByDeletingPathExtension ?: @"nds";
    NSString* backend =
        (self.graphicsConfig.rendererMode == NEO_NDS_RENDERER_SOFTWARE_REF)
            ? @"desmume_metal_sw"
            : @"metal4_hw";
    _liveTelemetryGen = RBLiveTelemetryBeginSession(
        @"libretro",
        backend,
        stem,
        self.romTitle ?: stem,
        @"NintendoDS/Libretro/livedebug-telemetry.jsonl",
        @"desmume_metal,native_fps,presented_fps,interpolated_fps,gpu_ms,cpu_ms,p95_ms,scale,metalfx,fi");

    _hudTimer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                 target:self
                                               selector:@selector(refreshHud)
                                               userInfo:nil
                                                repeats:YES];
    [self updateDisplayRefreshRateForConfig:self.graphicsConfig];
}

- (void)onProMotionTick:(CADisplayLink*)link {
    const CFTimeInterval dt = link.targetTimestamp - link.timestamp;
    if (dt > 0.002 && dt < 0.1) {
        _observedDisplayHz = 1.0 / dt;
    }
}

- (void)updateDisplayRefreshRateForConfig:(NeoDesmumeMetalGraphicsConfig)cfg {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self updateDisplayRefreshRateForConfig:cfg];
        });
        return;
    }
    const NSInteger maxFps = RBFoldableMaxRefreshRateForView(self.isViewLoaded ? self.view : nil);
    const BOOL wantHighHz =
        !_closed.load(std::memory_order_acquire) &&
        !_appBackgroundPaused &&
        (cfg.frameInterpMode != NEO_NDS_FI_OFF) &&
        (cfg.frameInterpTargetHz >= 100) &&
        (maxFps >= 100);
    if (wantHighHz) {
        if (!_proMotionLink) {
            _proMotionLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(onProMotionTick:)];
            if (@available(iOS 15.0, *)) {
                // Lock minimum = maximum = preferred = 120 Hz so iOS ProMotion never
                // steps down to 80/60 Hz and stalls paired 120 Hz interpolated presents.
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
    if (_inputActivated) {
        [NSNotificationCenter.defaultCenter removeObserver:self];
        _inputActivated = NO;
    }
    [RBVideoRecordingController.sharedController stopIfActiveForEngine:@"DeSmuME"];
    [_translationSession invalidate];
    _translationSession = nil;
    if (_liveTelemetryGen != 0) {
        RBLiveTelemetryEndSession(_liveTelemetryGen);
        _liveTelemetryGen = 0;
    }
    if (_savedExtendedHandlers && _savedExtendedHandlers.count > 0) {
        for (GCController* ctrl in [_savedExtendedHandlers.keyEnumerator allObjects]) {
            id saved = [_savedExtendedHandlers objectForKey:ctrl];
            if (ctrl.extendedGamepad) {
                if (saved && saved != [NSNull null]) {
                    ctrl.extendedGamepad.valueChangedHandler = (GCExtendedGamepadValueChangedHandler)saved;
                } else {
                    ctrl.extendedGamepad.valueChangedHandler = nil;
                }
            }
        }
        [_savedExtendedHandlers removeAllObjects];
    }
}

- (void)onControllerChanged:(NSNotification*)note {
    (void)note;
    [self bindGameControllers];
    if (self.isViewLoaded && !_closed.load(std::memory_order_acquire)) {
        [self.view setNeedsLayout];
    }
}

- (void)bindGameControllers {
    NSArray<GCController*>* controllers = [GCController controllers];
    [self refreshTouchOverlayVisibility];
    __weak __typeof__(self) weakSelf = self;
    for (GCController* ctrl in controllers) {
        GCExtendedGamepad* pad = ctrl.extendedGamepad;
        if (!pad) continue;
        if (![_savedExtendedHandlers objectForKey:ctrl]) {
            GCExtendedGamepadValueChangedHandler prev = pad.valueChangedHandler;
            [_savedExtendedHandlers setObject:(prev ? (id)[prev copy] : [NSNull null]) forKey:ctrl];
        }
        pad.valueChangedHandler = ^(GCExtendedGamepad* gp, GCControllerElement* el) {
            (void)el;
            __strong __typeof__(weakSelf) s = weakSelf;
            if (!s || s->_closed.load(std::memory_order_acquire)) return;

            const BOOL menuChord = RBMenuGamepadShortcutMatchesPad(gp);
            const BOOL menuEdge = menuChord && !s->_menuChordHeld;
            s->_menuChordHeld = menuChord;

            if (menuEdge) {
                s->_gamepadButtons.store(0, std::memory_order_relaxed);
                s->_api->set_buttons(s->_touchButtons.load(std::memory_order_relaxed));
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (s->_closed.load(std::memory_order_acquire)) return;
                    if (s->_menuOpen.load(std::memory_order_acquire)) [s closeQuickMenuAndResume];
                    else [s presentQuickMenu];
                });
                return;
            }

            if (s->_menuOpen.load(std::memory_order_acquire)) {
                return;
            }

            // Nintendo DS layout + left analog stick mirrored to D-Pad by default (deadzone 0.30)
            uint32_t m = 0;
            if (gp.buttonB.isPressed) m |= NEO_NDS_BTN_A;
            if (gp.buttonA.isPressed) m |= NEO_NDS_BTN_B;
            if (gp.buttonY.isPressed) m |= NEO_NDS_BTN_X;
            if (gp.buttonX.isPressed) m |= NEO_NDS_BTN_Y;

            const float lx = gp.leftThumbstick.xAxis.value;
            const float ly = gp.leftThumbstick.yAxis.value;
            constexpr float kStickDeadzone = 0.30f;
            if (gp.dpad.up.isPressed    || ly >  kStickDeadzone) m |= NEO_NDS_BTN_UP;
            if (gp.dpad.down.isPressed  || ly < -kStickDeadzone) m |= NEO_NDS_BTN_DOWN;
            if (gp.dpad.left.isPressed  || lx < -kStickDeadzone) m |= NEO_NDS_BTN_LEFT;
            if (gp.dpad.right.isPressed || lx >  kStickDeadzone) m |= NEO_NDS_BTN_RIGHT;

            if (gp.leftShoulder.isPressed) m |= NEO_NDS_BTN_L;
            if (gp.rightShoulder.isPressed) m |= NEO_NDS_BTN_R;
            if (gp.buttonMenu.isPressed) m |= NEO_NDS_BTN_START;
            if (gp.buttonOptions.isPressed) m |= NEO_NDS_BTN_SELECT;
            if (gp.leftTrigger.value > 0.5f) m |= NEO_NDS_BTN_MIC;
            s->_gamepadButtons.store(m, std::memory_order_relaxed);
            s->_api->set_buttons(s->_touchButtons.load(std::memory_order_relaxed) | m);
        };
    }
}

- (void)onMemoryWarning:(NSNotification*)note {
    (void)note;
    if (!_closed.load(std::memory_order_acquire) && _api && _api->notify_memory_pressure) {
        _api->notify_memory_pressure(1);
    }
}

- (void)onAppWillResignActive:(NSNotification*)note {
    (void)note;
    if (_closed.load(std::memory_order_acquire) || !_api) return;
    [_overlayView releaseAllTouches];
    [_skinOverlay releaseAllInputs];
    if (_api->flush_saves) _api->flush_saves();
    if (!_menuOpen.load(std::memory_order_acquire)) {
        _appBackgroundPaused = YES;
        [_achievements setPaused:YES];
        _api->set_paused(1);
    }
    if (_proMotionLink) {
        _proMotionLink.paused = YES;
    }
}

- (void)onAppDidBecomeActive:(NSNotification*)note {
    (void)note;
    if (_closed.load(std::memory_order_acquire) || !_api) return;
    if (_appBackgroundPaused && !_menuOpen.load(std::memory_order_acquire)) {
        _appBackgroundPaused = NO;
        _api->set_paused(0);
        [_achievements setPaused:NO];
    }
    [self updateDisplayRefreshRateForConfig:self.graphicsConfig];
}

- (void)onAppDidEnterBackground:(NSNotification*)note {
    (void)note;
    if (_closed.load(std::memory_order_acquire) || !_api) return;
    if (_api->flush_saves) _api->flush_saves();
    _appBackgroundPaused = YES;
    [_achievements setPaused:YES];
    _api->set_paused(1);
    [self updateDisplayRefreshRateForConfig:self.graphicsConfig];
}

- (void)refreshHud {
    if (_closed.load(std::memory_order_acquire) || !_api || !_api->get_stats) return;
    const BOOL captureActive = (_liveTelemetryGen != 0 && RBLiveTelemetryIsCaptureActive(@"libretro"));
    const BOOL wantOverlay = !_perfOverlay.hidden;
    const BOOL wantTelemetry = captureActive && ((++_liveTelemetryTick % 2) == 0);
    if (!wantOverlay && !wantTelemetry) return;

    NeoDesmumeMetalStats st{};
    st.structSize = sizeof(st);
    _api->get_stats(&st);

    if (wantOverlay) {
        RBPerformanceHudSnapshot* hudSnap = DesmumeMetalMakeHudSnapshot(&st);
        hudSnap.displayRefreshHz =
            (_proMotionLink != nil && !_proMotionLink.paused && _observedDisplayHz > 1.0)
                ? _observedDisplayHz
                : 60.0;
        [_perfOverlay updateWithSnapshot:hudSnap];
    }
    if (wantTelemetry && st.totalFrames > 0) {
        const double fps = round(st.nativeFps * 100.0) / 100.0;
        const double cpuMs = round(st.cpuFrameMs * 1000.0) / 1000.0;
        const double gpuMs = round(st.gpuFrameMs * 1000.0) / 1000.0;
        const double p95Ms = round(st.p95FrameMs * 1000.0) / 1000.0;
        NSString* cpuTag = [NSString stringWithUTF8String:st.cpuEngineTag] ?: @"unknown";
        NSString* rendererTag = [NSString stringWithUTF8String:st.rendererTag] ?: @"unknown";
        NSString* fiStatus = [NSString stringWithUTF8String:st.fiStatus] ?: @"off";
        const double speedPct = round((st.nativeFps / 59.8261) * 1000.0) / 10.0;
        NSDictionary* payload = @{
            @"core_id": @"desmume",
            @"core_name": @"DeSmuME Metal 4",
            @"console": @"nds",
            @"metric_source": @"desmume_metal",
            @"target_fps": @(59.8261),
            @"fps": @(fps),
            @"native_fps": @(fps),
            @"speedPercent": @(speedPct),
            @"presented_fps": @(round(st.presentedFps * 100.0) / 100.0),
            @"interpolated_fps": @(round(st.interpolatedFps * 100.0) / 100.0),
            @"emu_busy_ms": @(cpuMs),
            @"cpu_ms": @(cpuMs),
            @"gpu_ms": @(gpuMs),
            @"p95_ms": @(p95Ms),
            @"internal_width": @(st.internalWidth),
            @"internal_height": @(st.internalHeight),
            @"metal4_active": @(st.metal4Active != 0),
            @"metal4": @(st.metal4Active != 0),
            @"metalfx_active": @(st.metalfxSpatialActive != 0),
            @"metalfx_spatial": @(st.metalfxSpatialActive != 0),
            @"fi_active": @(st.fiActive != 0),
            @"frame_interp": @(st.fiActive != 0),
            @"fi_status": fiStatus,
            @"jit_active": @(st.jitActive != 0),
            @"jit_engine": cpuTag,
            @"cpu_mode": cpuTag,
            @"renderer": rendererTag,
            @"polys": @(st.polyCount),
            @"thermal_state": @(NSProcessInfo.processInfo.thermalState),
        };
        NSData* d = [NSJSONSerialization dataWithJSONObject:payload options:NSJSONWritingSortedKeys error:nil];
        if (d) {
            NSString* js = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
            RBLiveTelemetryEmitEvent(_liveTelemetryGen, @"telemetry_window", js, @"");
        }
    }
}

- (void)togglePerformanceHud {
    if (_closed.load(std::memory_order_acquire) || _menuOpen.load(std::memory_order_acquire)) return;
    self.showHud = !self.showHud;
    _perfOverlay.hidden = !self.showHud;
    _overlayView.hudActive = self.showHud;
    [self emitSettingsChanged];
}

- (void)applyExternalGraphicsConfig:(NeoDesmumeMetalGraphicsConfig)cfg {
    self.graphicsConfig = cfg;
    if (_api && _api->apply_graphics_config) {
        _api->apply_graphics_config(&cfg);
    }
    [self updateDisplayRefreshRateForConfig:cfg];
    if (_liveTelemetryGen != 0) {
        NSString* backend =
            (cfg.rendererMode == NEO_NDS_RENDERER_SOFTWARE_REF) ? @"desmume_metal_sw" : @"metal4_hw";
        RBLiveTelemetryUpdateContext(_liveTelemetryGen, backend, nil, nil, nil);
    }
}

- (void)commitGraphicsChange {
    NeoDesmumeMetalGraphicsConfig cfg = self.graphicsConfig;
    if (_skinOverlay) {
        _skinOverlay.swapScreens = (cfg.swapScreens != 0u);
    }
    if (_api && _api->apply_graphics_config) {
        _api->apply_graphics_config(&cfg);
    }
    [self updateDisplayRefreshRateForConfig:cfg];
    if (_liveTelemetryGen != 0) {
        NSString* backend =
            (cfg.rendererMode == NEO_NDS_RENDERER_SOFTWARE_REF) ? @"desmume_metal_sw" : @"metal4_hw";
        RBLiveTelemetryUpdateContext(_liveTelemetryGen, backend, nil, nil, nil);
    }
    [self emitSettingsChanged];
    [self reloadMenuData];
}

- (void)emitSettingsChanged {
    if (!self.onSettingsChanged) return;
    const NeoDesmumeMetalGraphicsConfig c = self.graphicsConfig;
    self.onSettingsChanged(@{
        @"event": @"settingsChanged",
        @"resolutionScale": @(c.resolutionScale),
        @"rendererMode": @(c.rendererMode),
        @"layoutMode": @(c.layoutMode),
        @"swapScreens": @(c.swapScreens != 0),
        @"postFilter": @(c.postFilter),
        @"textureSmoothing": @(c.textureSmoothing != 0),
        @"textureScaling": @(c.textureScaling),
        @"edgeMarking": @(c.edgeMarking != 0),
        @"fogEnabled": @(c.fogEnabled != 0),
        @"metalfxSpatial": @(c.metalfxSpatial != 0),
        @"frameInterpMode": @(c.frameInterpMode),
        @"frameInterpTargetHz": @(c.frameInterpTargetHz >= 100u ? 120u : 60u),
        @"showHud": @(self.showHud),
        @"micMode": @(self.micMode),
        @"msaaSamples": @(self.msaaSamples),
        @"shadowMode": @(self.shadowMode),
        @"smaaPreset": @(self.smaaPreset),
        @"visualTheme": @(self.visualTheme),
        @"gameKey": self.gameKey ?: @"",
        @"visualThemePerGame": @(_pendingPerGameThemePersist),
        @"aoMode": @(self.lightingConfig.aoMode),
        @"aoDistance": @(self.lightingConfig.aoDistance),
        @"smoothedModels": @(self.lightingConfig.smoothedModels != 0u),
        @"billboardModels": @(self.lightingConfig.billboardModels != 0u),
        @"sunShadows": @(self.lightingConfig.sunShadows != 0u),
        @"rimLight": @(self.lightingConfig.rimLight != 0u),
        @"textureFilterMode": @(self.lightingConfig.textureFilterMode),
        @"lightingPerGame": @(_pendingPerGameLightingPersist),
        @"lightingPerGameReset": @(_pendingPerGameLightingReset),
    });
    _pendingPerGameThemePersist = NO;
    _pendingPerGameLightingPersist = NO;
    _pendingPerGameLightingReset = NO;
}

- (NSString*)effectiveContentStem {
    if (self.contentName.length > 0) return self.contentName;
    return self.romPath.lastPathComponent.stringByDeletingPathExtension ?: @"game";
}

- (NSString*)statePathForSlot:(uint32_t)slot {
    NSString* stem = [self effectiveContentStem];
    NSString* ext = (slot == 0) ? @"state" : [NSString stringWithFormat:@"state%u", slot];
    return [self.statesDir stringByAppendingPathComponent:[stem stringByAppendingPathExtension:ext]];
}

- (nullable NSString*)existingStatePathForSlot:(uint32_t)slot {
    if (self.statesDir.length == 0) return nil;
    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* primaryStem = [self effectiveContentStem];
    NSString* romStem = self.romPath.lastPathComponent.stringByDeletingPathExtension ?: primaryStem;
    NSString* parentDir = [self.statesDir stringByDeletingLastPathComponent];

    NSMutableArray<NSString*>* stems = [NSMutableArray arrayWithObject:primaryStem];
    if (romStem.length > 0 && ![romStem isEqualToString:primaryStem]) {
        [stems addObject:romStem];
    }
    NSMutableArray<NSString*>* dirs = [NSMutableArray arrayWithObject:self.statesDir];
    if (parentDir.length > 0 && ![parentDir isEqualToString:self.statesDir]) {
        [dirs addObject:parentDir];
    }
    NSArray<NSString*>* exts =
        (slot == 0)
            ? @[ @"state", @"dst" ]
            : @[ [NSString stringWithFormat:@"state%u", slot], [NSString stringWithFormat:@"ds%u", slot] ];

    for (NSString* dir in dirs) {
        for (NSString* stem in stems) {
            for (NSString* ext in exts) {
                NSString* cand = [dir stringByAppendingPathComponent:[stem stringByAppendingPathExtension:ext]];
                if ([fm isReadableFileAtPath:cand]) return cand;
            }
        }
    }
    return nil;
}

- (NSUInteger)availableSaveStateCount {
    NSUInteger count = 0;
    for (uint32_t slot = 0; slot <= 5; ++slot) {
        if ([self existingStatePathForSlot:slot] != nil) count++;
    }
    return count;
}

- (void)showToast:(NSString*)text isError:(BOOL)isError {
    if (!text.length || _closed.load(std::memory_order_acquire)) return;
    _toastLabel.text = text;
    _toastLabel.backgroundColor =
        isError ? [UIColor colorWithRed:0.62 green:0.12 blue:0.12 alpha:0.92]
                : [UIColor.blackColor colorWithAlphaComponent:0.82];
    _toastLabel.alpha = 1.0;
    __weak __typeof__(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s) return;
        [UIView animateWithDuration:0.25 animations:^{ s->_toastLabel.alpha = 0.0; }];
    });
}

- (void)performStateOp:(BOOL)saving slot:(uint32_t)slot {
    if (_closed.load(std::memory_order_acquire) || _stateOpInFlight || !_api) return;
    if (!saving && _achievements && _achievements.hardcoreRestrictionsActive) {
        NSString* msg = RBRALocalizedText(@"hardcoreBlocked", self.localeTag ?: @"en");
        if (_menuNav) {
            UIAlertController* alert = [UIAlertController alertControllerWithTitle:RBAchievementMenuTitle(self.localeTag)
                                                                           message:msg
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
            [_menuNav presentViewController:alert animated:YES completion:nil];
        } else {
            [self showToast:msg isError:YES];
        }
        return;
    }
    NSString* path = saving ? [self statePathForSlot:slot] : [self existingStatePathForSlot:slot];
    if (!saving && path.length == 0) {
        if (_menuNav) {
            UIAlertController* alert = [UIAlertController
                alertControllerWithTitle:DMMLoc(self.localeTag, @"Charger l'état", @"Load State")
                                 message:DMMLoc(self.localeTag,
                                                @"Aucune sauvegarde d'état trouvée dans ce slot.",
                                                @"No save state found in this slot.")
                          preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
            [_menuNav presentViewController:alert animated:YES completion:nil];
        } else {
            [self showToast:DMMLoc(self.localeTag, @"Slot vide", @"Empty Slot") isError:YES];
        }
        return;
    }
    _selectedSaveSlot = slot;
    _stateOpInFlight = YES;
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char err[256] = {0};
        const int rc = saving ? self->_api->save_state(path.fileSystemRepresentation, err, sizeof(err))
                              : self->_api->load_state(path.fileSystemRepresentation, err, sizeof(err));
        NSString* errMsg = err[0] ? [NSString stringWithUTF8String:err]
                                  : DMMLoc(self.localeTag, @"Opération impossible", @"Operation failed");
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong __typeof__(weakSelf) s = weakSelf;
            if (!s) return;
            s->_stateOpInFlight = NO;
            if (rc == 0) {
                NSString* slotLabel =
                    (slot == 0) ? DMMLoc(s.localeTag, @"Slot rapide", @"Quick Slot")
                                : [NSString stringWithFormat:@"Slot %u", slot];
                [s closeQuickMenuAndResume];
                [s showToast:[NSString stringWithFormat:@"%@ (%@)",
                                                        saving ? DMMLoc(s.localeTag, @"État sauvegardé", @"State Saved")
                                                               : DMMLoc(s.localeTag, @"État chargé", @"State Loaded"),
                                                        slotLabel]
                     isError:NO];
            } else if (s->_menuNav) {
                UIAlertController* alert = [UIAlertController
                    alertControllerWithTitle:(saving ? DMMLoc(s.localeTag, @"Échec sauvegarde", @"Save Failed")
                                                     : DMMLoc(s.localeTag, @"Échec chargement", @"Load Failed"))
                                     message:errMsg
                              preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [s->_menuNav presentViewController:alert animated:YES completion:nil];
            } else {
                [s showToast:errMsg isError:YES];
            }
        });
    });
}

- (void)presentStateSlotPicker:(BOOL)saving {
    if (!_menuNav) return;
    __weak __typeof__(self) weakSelf = self;
    NSDateFormatter* fmt = [[NSDateFormatter alloc] init];
    fmt.locale = [NSLocale localeWithLocaleIdentifier:self.localeTag.length > 0 ? self.localeTag : @"en"];
    fmt.dateStyle = NSDateFormatterShortStyle;
    fmt.timeStyle = NSDateFormatterShortStyle;

    NSMutableArray<RBDesmumeMetalMenuRow*>* rows = [NSMutableArray array];
    // List Slots 1..5 (matching RewindBox Libretro menu order) plus Quick Slot (0)
    static const uint32_t kOrder[] = {1, 2, 3, 4, 5, 0};
    for (size_t i = 0; i < sizeof(kOrder) / sizeof(kOrder[0]); ++i) {
        const uint32_t slot = kOrder[i];
        NSString* existing = [self existingStatePathForSlot:slot];
        NSDate* modDate = nil;
        if (existing.length > 0) {
            NSDictionary* attrs = [NSFileManager.defaultManager attributesOfItemAtPath:existing error:nil];
            modDate = attrs.fileModificationDate;
        }
        NSString* title = (slot == 0) ? DMMLoc(self.localeTag, @"Slot rapide (0)", @"Quick Slot (0)")
                                      : [NSString stringWithFormat:@"Slot %u", slot];
        NSString* detail = modDate ? [fmt stringFromDate:modDate]
                                   : (existing ? DMMLoc(self.localeTag, @"Présent", @"Present")
                                               : DMMLoc(self.localeTag, @"Vide", @"Empty"));
        RBDesmumeMetalMenuRow* row = [RBDesmumeMetalMenuRow rowWithTitle:title
                                                                  detail:detail
                                                             destructive:NO
                                                                 handler:^{
            [weakSelf performStateOp:saving slot:slot];
        }];
        row.checked = (existing != nil && slot == _selectedSaveSlot);
        [rows addObject:row];
    }

    RBDesmumeMetalMenuViewController* picker = [[RBDesmumeMetalMenuViewController alloc] init];
    picker.localeTag = self.localeTag;
    picker.title = saving ? DMMLoc(self.localeTag, @"Sauvegarder l'état", @"Save State")
                          : DMMLoc(self.localeTag, @"Charger l'état", @"Load State");
    picker.sections = @[ @{@"title": DMMLoc(self.localeTag,
                                            @"Emplacements (compatibles DeSmuME / Libretro)",
                                            @"Slots (compatible with DeSmuME / Libretro)"),
                           @"rows": rows} ];
    picker.onResume = ^{ [weakSelf closeQuickMenuAndResume]; };
    [_menuNav pushViewController:picker animated:YES];
}

- (NSString*)layoutLabel:(uint32_t)m {
    switch (m) {
        case NEO_NDS_LAYOUT_STACKED: return DMMLoc(self.localeTag, @"Empilé (Haut/Bas)", @"Stacked (Top/Bottom)");
        case NEO_NDS_LAYOUT_SIDE_BY_SIDE: return DMMLoc(self.localeTag, @"Côte à côte", @"Side-by-Side");
        case NEO_NDS_LAYOUT_LARGE_TOP: return DMMLoc(self.localeTag, @"Grand écran haut", @"Large Top Screen");
        case NEO_NDS_LAYOUT_TOP_ONLY: return DMMLoc(self.localeTag, @"Écran haut seul", @"Top Screen Only");
        case NEO_NDS_LAYOUT_BOTTOM_ONLY: return DMMLoc(self.localeTag, @"Écran bas seul", @"Bottom Screen Only");
        case NEO_NDS_LAYOUT_BOOK_LEFT: return DMMLoc(self.localeTag, @"Mode livre gauche (90°)", @"Book Mode Left (90°)");
        case NEO_NDS_LAYOUT_BOOK_RIGHT: return DMMLoc(self.localeTag, @"Mode livre droite (270°)", @"Book Mode Right (270°)");
        default: return @"Auto";
    }
}

- (NSString*)postFilterLabel:(uint32_t)f {
    switch (f) {
        case NEO_NDS_POST_NEAREST: return @"Nearest (Pixel)";
        case NEO_NDS_POST_LCD_GRID: return DMMLoc(self.localeTag, @"Grille LCD DS", @"DS LCD Grid");
        case NEO_NDS_POST_CAS: return DMMLoc(self.localeTag, @"Netteté CAS", @"CAS Sharpening");
        case NEO_NDS_POST_2D_SHARP: return DMMLoc(self.localeTag, @"2D Net (Sharp)", @"2D Sharp");
        case NEO_NDS_POST_2D_XBRZ: return DMMLoc(self.localeTag, @"2D xBRZ (Textes/Sprites)", @"2D xBRZ (Text/Sprites)");
        case NEO_NDS_POST_HD_SMOOTH: return DMMLoc(self.localeTag, @"Adoucissement HD (Textes)", @"HD Smooth (Text)");
        case NEO_NDS_POST_SMOOTH_TEXT: return DMMLoc(self.localeTag, @"Textes lisses (sans pixels)", @"Smooth Text (Anti-Pixel)");
        default: return DMMLoc(self.localeTag, @"Bilinéaire", @"Bilinear");
    }
}

- (BOOL)isRewindBoxPresetEnabled {
    const NeoDesmumeMetalGraphicsConfig c = self.graphicsConfig;
    const NeoDesmumeMetalLightingConfig l = self.lightingConfig;
    const BOOL anyLight = (l.aoMode > 0u) || (l.smoothedModels != 0u) ||
                          (l.billboardModels != 0u) || (l.sunShadows != 0u) ||
                          (l.rimLight != 0u);
    return (self.shadowMode > 0u) || (self.smaaPreset > 0u) ||
           (c.textureScaling > 1u) || (c.postFilter == NEO_NDS_POST_HD_SMOOTH) || anyLight;
}

- (void)setRewindBoxPresetEnabled:(BOOL)enabled {
    NeoDesmumeMetalGraphicsConfig nc = self.graphicsConfig;
    const uint32_t resolvedTheme = DesmumeMetalGetResolvedVisualThemeSafe(_api);
    const uint32_t curTexFilter =
        (self.lightingConfig.textureFilterMode <= NEO_NDS_TEX_FILTER_NATIVE)
            ? self.lightingConfig.textureFilterMode
            : NEO_NDS_TEX_FILTER_AUTO;
    NeoDesmumeMetalLightingConfig nl = DesmumeMetalDefaultLightingForTheme(resolvedTheme, enabled, curTexFilter);
    if (enabled) {
        const BOOL isNativeTex = (curTexFilter == NEO_NDS_TEX_FILTER_NATIVE);
        self.shadowMode = 2u;      // Auto theme lighting & shadows
        self.smaaPreset = 2u;      // High fused 3D anti-aliasing
        self.msaaSamples = 1u;     // Avoid redundant MSAA stacking over post-AA
        nc.textureScaling = isNativeTex ? 1u : 4u;
        nc.textureSmoothing = isNativeTex ? 0u : 1u;
        nc.postFilter = isNativeTex ? NEO_NDS_POST_NEAREST : NEO_NDS_POST_HD_SMOOTH;
    } else {
        self.shadowMode = 0u;
        self.smaaPreset = 0u;
        self.msaaSamples = 1u;
        nc.textureScaling = 1u;
        nc.textureSmoothing = 0u;
        nc.postFilter = NEO_NDS_POST_BILINEAR;
    }
    self.lightingConfig = nl;
    self.hasPerGameLightingOverride = NO;
    DesmumeMetalSetShadowModeSafe(_api, self.shadowMode);
    DesmumeMetalSetSmaaPresetSafe(_api, self.smaaPreset);
    DesmumeMetalSetMsaaSamplesSafe(_api, self.msaaSamples);
    DesmumeMetalSetLightingConfigSafe(_api, &nl);
    self.graphicsConfig = nc;
    [self commitGraphicsChange];
}

- (NSString*)textureFilterLabel:(uint32_t)mode {
    switch (mode) {
        case NEO_NDS_TEX_FILTER_ANIME4K_HD:
            return DMMLoc(self.localeTag, @"Anime4K HD", @"Anime4K HD");
        case NEO_NDS_TEX_FILTER_REDS_REMASTER:
            return DMMLoc(self.localeTag, @"reDS Remaster", @"reDS Remaster");
        case NEO_NDS_TEX_FILTER_NATIVE:
            return DMMLoc(self.localeTag, @"Natif", @"Native");
        case NEO_NDS_TEX_FILTER_AUTO:
        default:
            return DMMLoc(self.localeTag, @"Automatique (RewindBox)", @"Automatic (RewindBox)");
    }
}

- (void)setTextureFilterMode:(uint32_t)mode {
    const uint32_t clamped = (mode <= NEO_NDS_TEX_FILTER_NATIVE) ? mode : NEO_NDS_TEX_FILTER_AUTO;
    const BOOL presetOn = [self isRewindBoxPresetEnabled];
    const uint32_t resolvedTheme = DesmumeMetalGetResolvedVisualThemeSafe(_api);
    NeoDesmumeMetalLightingConfig nl = DesmumeMetalDefaultLightingForTheme(resolvedTheme, presetOn, clamped);
    self.lightingConfig = nl;
    self.hasPerGameLightingOverride = NO;
    DesmumeMetalSetLightingConfigSafe(_api, &nl);
    if (presetOn) {
        NeoDesmumeMetalGraphicsConfig nc = self.graphicsConfig;
        const BOOL isNativeTex = (clamped == NEO_NDS_TEX_FILTER_NATIVE);
        nc.textureScaling = isNativeTex ? 1u : 4u;
        nc.textureSmoothing = isNativeTex ? 0u : 1u;
        nc.postFilter = isNativeTex ? NEO_NDS_POST_NEAREST : NEO_NDS_POST_HD_SMOOTH;
        self.graphicsConfig = nc;
        [self commitGraphicsChange];
    } else {
        [self emitSettingsChanged];
        [self reloadMenuData];
    }
}

- (void)presentTextureFilterPicker {
    if (!_menuNav) return;
    __weak __typeof__(self) weakSelf = self;
    const uint32_t curMode = self.lightingConfig.textureFilterMode;
    static const uint32_t kOrder[4] = {
        NEO_NDS_TEX_FILTER_AUTO,
        NEO_NDS_TEX_FILTER_ANIME4K_HD,
        NEO_NDS_TEX_FILTER_REDS_REMASTER,
        NEO_NDS_TEX_FILTER_NATIVE,
    };
    NSMutableArray<RBDesmumeMetalMenuRow*>* rows = [NSMutableArray arrayWithCapacity:4];
    for (size_t i = 0; i < 4; ++i) {
        const uint32_t m = kOrder[i];
        NSString* detail = @"";
        switch (m) {
            case NEO_NDS_TEX_FILTER_AUTO:
                detail = DMMLoc(self.localeTag,
                                @"Meilleur mode par jeu et contenu (2D/UI & 3D)",
                                @"Best mode per game and content (2D/UI & 3D)");
                break;
            case NEO_NDS_TEX_FILTER_ANIME4K_HD:
                detail = DMMLoc(self.localeTag,
                                @"Traits nets encrés, portraits & rendu cel-shaded remake",
                                @"Crisp inked lines, portraits & cel-shaded remake look");
                break;
            case NEO_NDS_TEX_FILTER_REDS_REMASTER:
                detail = DMMLoc(self.localeTag,
                                @"Surfaces 3D peintes lisses avec contours propres",
                                @"Smooth painted 3D surfaces with fitted edges");
                break;
            case NEO_NDS_TEX_FILTER_NATIVE:
            default:
                detail = DMMLoc(self.localeTag,
                                @"Pixel-art d'origine sans filtrage",
                                @"Original pixel-art without filtering");
                break;
        }
        RBDesmumeMetalMenuRow* row = [RBDesmumeMetalMenuRow
            rowWithTitle:[self textureFilterLabel:m]
                  detail:detail
             destructive:NO handler:^{
            __strong __typeof__(weakSelf) s = weakSelf;
            if (!s) return;
            [s setTextureFilterMode:m];
            [s->_menuNav popViewControllerAnimated:YES];
        }];
        row.checked = (curMode == m);
        [rows addObject:row];
    }
    RBDesmumeMetalMenuViewController* picker = [[RBDesmumeMetalMenuViewController alloc] init];
    picker.localeTag = self.localeTag;
    picker.title = DMMLoc(self.localeTag, @"Filtre de textures", @"Texture Filter");
    picker.sections = @[
        @{
            @"title": DMMLoc(self.localeTag,
                             @"Appliqué instantanément sans redémarrer",
                             @"Applied instantly without restarting"),
            @"rows": rows,
        }
    ];
    picker.onResume = ^{ [weakSelf closeQuickMenuAndResume]; };
    [_menuNav pushViewController:picker animated:YES];
}

- (NSString*)visualThemeName:(uint32_t)theme {
    switch (theme) {
        case NEO_NDS_THEME_RACING_ARCADE:
            return DMMLoc(self.localeTag, @"Course & Arcade", @"Racing & Arcade");
        case NEO_NDS_THEME_COZY_PASTEL:
            return DMMLoc(self.localeTag, @"Village & Pastel", @"Cozy & Pastel");
        case NEO_NDS_THEME_ADVENTURE_3D:
            return DMMLoc(self.localeTag, @"Aventure & Action 3D", @"3D Adventure & Action");
        case NEO_NDS_THEME_RPG_DARK:
            return DMMLoc(self.localeTag, @"RPG & Donjons", @"RPG & Dark Worlds");
        case NEO_NDS_THEME_2D_HYBRID:
            return DMMLoc(self.localeTag, @"2D & Hybride", @"2D & Pixel Art");
        case NEO_NDS_THEME_AUTO:
        default:
            return DMMLoc(self.localeTag, @"Automatique", @"Automatic");
    }
}

- (void)presentVisualThemePicker {
    if (!_menuNav) return;
    __weak __typeof__(self) weakSelf = self;
    const uint32_t resolved = DesmumeMetalGetResolvedVisualThemeSafe(_api);
    NSArray<NSString*>* details = @[
        [NSString stringWithFormat:DMMLoc(self.localeTag, @"Détecté : %@", @"Detected: %@"),
                                   [self visualThemeName:resolved]],
        DMMLoc(self.localeTag, @"Ombres nettes et lumineuses, piste toujours lisible",
               @"Crisp bright shadows, track always clear"),
        DMMLoc(self.localeTag, @"Ombres douces et allongées, lumière naturelle",
               @"Soft elongated shadows, natural light"),
        DMMLoc(self.localeTag, @"Contraste équilibré pour souligner les reliefs",
               @"Balanced contrast highlighting depth and shapes"),
        DMMLoc(self.localeTag, @"Zones sombres lisibles, ombres maîtrisées",
               @"Clear dark areas, controlled shadows"),
        DMMLoc(self.localeTag, @"Sans ombres 3D, contours et textes très nets",
               @"No 3D shadows, crisp edges and clean text"),
    ];

    NSMutableArray<RBDesmumeMetalMenuRow*>* rows = [NSMutableArray arrayWithCapacity:6];
    for (uint32_t t = 0; t <= 5u; ++t) {
        RBDesmumeMetalMenuRow* row = [RBDesmumeMetalMenuRow
            rowWithTitle:[self visualThemeName:t]
                  detail:details[t]
             destructive:NO handler:^{
            __strong __typeof__(weakSelf) s = weakSelf;
            if (!s) return;
            s.visualTheme = t;
            s->_pendingPerGameThemePersist = YES;
            DesmumeMetalSetVisualThemeSafe(s->_api, t);
            [s emitSettingsChanged];
            [s reloadMenuData];
            [s->_menuNav popViewControllerAnimated:YES];
        }];
        row.checked = (self.visualTheme == t);
        [rows addObject:row];
    }

    RBDesmumeMetalMenuViewController* picker = [[RBDesmumeMetalMenuViewController alloc] init];
    picker.localeTag = self.localeTag;
    picker.title = DMMLoc(self.localeTag, @"Thème visuel", @"Visual Theme");
    picker.sections = @[
        @{
            @"title": DMMLoc(self.localeTag, @"Thème mémorisé pour ce jeu", @"Per-game theme saved for this title"),
            @"rows": rows,
        }
    ];
    picker.onResume = ^{ [weakSelf closeQuickMenuAndResume]; };
    [_menuNav pushViewController:picker animated:YES];
}

- (void)presentSkinPickerForOrientation:(NSString*)orientation {
    if (!_menuNav || !_skinOverlay) return;
    __weak __typeof__(self) weakSelf = self;
    NSArray<NSDictionary<NSString*, id>*>* installed =
        [DesmumeMetalSkinOverlay installedNdsSkinsInDir:self.skinsDir];
    const BOOL isPortrait = [orientation isEqualToString:@"portrait"];
    NSString* currentId = isPortrait ? _skinOverlay.selectedPortraitSkinId : _skinOverlay.selectedLandscapeSkinId;

    NSMutableArray<RBDesmumeMetalMenuRow*>* rows = [NSMutableArray array];
    RBDesmumeMetalMenuRow* defRow = [RBDesmumeMetalMenuRow
        rowWithTitle:DMMLoc(self.localeTag, @"Par défaut (RewindBox)", @"Default (RewindBox)")
              detail:DMMLoc(self.localeTag, @"Contrôles tactiles natifs", @"Native touch controls")
         destructive:NO handler:^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s || !s->_skinOverlay) return;
        [s->_skinOverlay selectSkinId:@"default" forOrientation:orientation forThisGameOnly:NO];
        [s refreshTouchOverlayVisibility];
        [s.view setNeedsLayout];
        [s reloadMenuData];
        [s->_menuNav popViewControllerAnimated:YES];
    }];
    defRow.checked = [currentId isEqualToString:@"default"];
    [rows addObject:defRow];

    for (NSDictionary<NSString*, id>* skin in installed) {
        const BOOL supports = isPortrait ? [skin[@"portrait"] boolValue] : [skin[@"landscape"] boolValue];
        if (!supports) continue;
        NSString* sid = [skin[@"id"] isKindOfClass:NSString.class] ? skin[@"id"] : @"";
        NSString* name = [skin[@"name"] isKindOfClass:NSString.class] ? skin[@"name"] : sid;
        NSString* author = [skin[@"author"] isKindOfClass:NSString.class] ? skin[@"author"] : @"";
        RBDesmumeMetalMenuRow* row = [RBDesmumeMetalMenuRow
            rowWithTitle:name
                  detail:(author.length > 0 ? author : @"Skin DS (.deltaskin)")
             destructive:NO handler:^{
            __strong __typeof__(weakSelf) s = weakSelf;
            if (!s || !s->_skinOverlay) return;
            [s->_skinOverlay selectSkinId:sid forOrientation:orientation forThisGameOnly:NO];
            [s refreshTouchOverlayVisibility];
            [s.view setNeedsLayout];
            [s reloadMenuData];
            [s->_menuNav popViewControllerAnimated:YES];
        }];
        row.checked = [currentId isEqualToString:sid];
        [rows addObject:row];
    }

    RBDesmumeMetalMenuViewController* picker = [[RBDesmumeMetalMenuViewController alloc] init];
    picker.localeTag = self.localeTag;
    picker.title = isPortrait ? DMMLoc(self.localeTag, @"Skin Portrait (DS)", @"Portrait Skin (DS)")
                              : DMMLoc(self.localeTag, @"Skin Paysage (DS)", @"Landscape Skin (DS)");
    NSString* header = (rows.count <= 1)
        ? DMMLoc(self.localeTag,
                 @"Téléchargez des skins Nintendo DS depuis Réglages › Consoles › Skins",
                 @"Download Nintendo DS skins from Settings › Consoles › Skins")
        : DMMLoc(self.localeTag,
                 @"Skins Nintendo DS installés (partagés avec le catalogue)",
                 @"Installed Nintendo DS skins (shared with the catalog)");
    picker.sections = @[ @{@"title": header, @"rows": rows} ];
    picker.onResume = ^{ [weakSelf closeQuickMenuAndResume]; };
    [_menuNav pushViewController:picker animated:YES];
}

- (NSArray<NSDictionary*>*)buildSkinMenuSectionsForVC:(RBDesmumeMetalMenuViewController*)skinVC {
    if (!_skinOverlay) return @[];
    __weak __typeof__(self) weakSelf = self;
    __weak RBDesmumeMetalMenuViewController* weakSkinVC = skinVC;

    NSArray<NSDictionary<NSString*, id>*>* installed =
        [DesmumeMetalSkinOverlay installedNdsSkinsInDir:self.skinsDir];
    auto labelForId = ^NSString*(NSString* sid) {
        if (!sid.length || [sid isEqualToString:@"default"]) return DMMLoc(self.localeTag, @"Par défaut", @"Default");
        for (NSDictionary* item in installed) {
            if ([item[@"id"] isEqual:sid]) return item[@"name"] ?: sid;
        }
        return sid;
    };

    NSMutableArray<RBDesmumeMetalMenuRow*>* orientRows = [NSMutableArray array];
    [orientRows addObject:[RBDesmumeMetalMenuRow
        rowWithTitle:DMMLoc(self.localeTag, @"Skin Portrait", @"Portrait Skin")
              detail:labelForId(_skinOverlay.selectedPortraitSkinId)
         destructive:NO handler:^{
        [weakSelf presentSkinPickerForOrientation:@"portrait"];
    }]];
    [orientRows addObject:[RBDesmumeMetalMenuRow
        rowWithTitle:DMMLoc(self.localeTag, @"Skin Paysage", @"Landscape Skin")
              detail:labelForId(_skinOverlay.selectedLandscapeSkinId)
         destructive:NO handler:^{
        [weakSelf presentSkinPickerForOrientation:@"landscape"];
    }]];

    const int pct = (int)std::lround(_skinOverlay.currentOpacity * 100.0);
    NSMutableArray<RBDesmumeMetalMenuRow*>* optRows = [NSMutableArray array];
    [optRows addObject:[RBDesmumeMetalMenuRow
        rowWithTitle:DMMLoc(self.localeTag, @"Opacité du skin / contrôles", @"Skin / Controls Opacity")
              detail:[NSString stringWithFormat:@"%d%%", pct]
         destructive:NO handler:^{
        __strong __typeof__(weakSelf) st = weakSelf;
        if (!st || !st->_skinOverlay) return;
        static const CGFloat kOpacities[] = {0.25, 0.50, 0.70, 0.85, 1.00};
        CGFloat cur = st->_skinOverlay.currentOpacity;
        CGFloat next = 1.00;
        for (size_t i = 0; i < sizeof(kOpacities)/sizeof(kOpacities[0]); ++i) {
            if (std::fabs(cur - kOpacities[i]) < 0.06) {
                next = kOpacities[(i + 1) % (sizeof(kOpacities)/sizeof(kOpacities[0]))];
                break;
            }
        }
        [st->_skinOverlay setUserOpacity:next forThisGameOnly:NO];
        [st.view setNeedsLayout];
        [st reloadMenuData];
        RBDesmumeMetalMenuViewController* curVC = weakSkinVC;
        if (curVC) {
            curVC.sections = [st buildSkinMenuSectionsForVC:curVC];
            [curVC.tableView reloadData];
        }
    }]];

    NSString* countHeader = [NSString stringWithFormat:DMMLoc(self.localeTag,
                                                              @"Skins installés (%lu) · Catalogue unifié",
                                                              @"Installed Skins (%lu) · Unified Catalog"),
                             (unsigned long)installed.count];
    return @[
        @{@"title": countHeader, @"rows": orientRows},
        @{@"title": DMMLoc(self.localeTag, @"Apparence", @"Appearance"), @"rows": optRows},
    ];
}

- (void)presentSkinSettingsMenu {
    if (!_menuNav || !_skinOverlay) return;
    __weak __typeof__(self) weakSelf = self;
    RBDesmumeMetalMenuViewController* skinVC = [[RBDesmumeMetalMenuViewController alloc] init];
    skinVC.localeTag = self.localeTag;
    skinVC.title = DMMLoc(self.localeTag, @"Skins de manette DS", @"DS Controller Skins");
    skinVC.onResume = ^{ [weakSelf closeQuickMenuAndResume]; };
    skinVC.sections = [self buildSkinMenuSectionsForVC:skinVC];
    __weak RBDesmumeMetalMenuViewController* weakSkinVC = skinVC;
    skinVC.onWillAppear = ^{
        __strong __typeof__(weakSelf) s = weakSelf;
        RBDesmumeMetalMenuViewController* vc = weakSkinVC;
        if (!s || !vc) return;
        vc.sections = [s buildSkinMenuSectionsForVC:vc];
        [vc.tableView reloadData];
    };
    [_menuNav pushViewController:skinVC animated:YES];
}

- (NSArray<NSDictionary*>*)buildMenuSections {
    __weak __typeof__(self) weakSelf = self;
    const NeoDesmumeMetalGraphicsConfig c = self.graphicsConfig;
    NSString* gameId = self.romPath.lastPathComponent.stringByDeletingPathExtension ?: @"nds";

    NSMutableArray<RBDesmumeMetalMenuRow*>* gameRows = [NSMutableArray array];
    [gameRows addObject:[RBDesmumeMetalMenuRow rowWithTitle:DMMLoc(self.localeTag, @"Reprendre la partie", @"Resume Game") detail:nil destructive:NO handler:^{
        [weakSelf closeQuickMenuAndResume];
    }]];
    const NSUInteger stateCount = [self availableSaveStateCount];
    NSString* loadSummary =
        (stateCount == 0)
            ? DMMLoc(self.localeTag, @"Aucun état", @"No states")
            : [NSString stringWithFormat:@"%lu %@", (unsigned long)stateCount,
               (stateCount == 1 ? DMMLoc(self.localeTag, @"état", @"state")
                                : DMMLoc(self.localeTag, @"états", @"states"))];
    [gameRows addObject:[RBDesmumeMetalMenuRow rowWithTitle:DMMLoc(self.localeTag, @"Sauvegarder l'état", @"Save State")
                                                     detail:[NSString stringWithFormat:@"Slot %u", _selectedSaveSlot]
                                                destructive:NO handler:^{
        [weakSelf presentStateSlotPicker:YES];
    }]];
    const BOOL hardcoreBlocked = (_achievements != nil && _achievements.hardcoreRestrictionsActive);
    [gameRows addObject:[RBDesmumeMetalMenuRow rowWithTitle:DMMLoc(self.localeTag, @"Charger l'état", @"Load State")
                                                     detail:(hardcoreBlocked
                                                                 ? RBRALocalizedText(@"hardcoreBlocked", self.localeTag ?: @"en")
                                                                 : loadSummary)
                                                destructive:NO handler:^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s) return;
        if (s->_achievements && s->_achievements.hardcoreRestrictionsActive) {
            [s performStateOp:NO slot:s->_selectedSaveSlot];
            return;
        }
        [s presentStateSlotPicker:NO];
    }]];
    const NSUInteger activeCheats = _cheats ? _cheats.enabledCount : 0;
    NSString* cheatsDetail = hardcoreBlocked
        ? RBRALocalizedText(@"hardcoreBlocked", self.localeTag ?: @"en")
        : (activeCheats > 0
               ? [NSString stringWithFormat:@"%lu %@", (unsigned long)activeCheats,
                  (activeCheats == 1 ? DMMLoc(self.localeTag, @"actif", @"active")
                                     : DMMLoc(self.localeTag, @"actifs", @"active"))]
               : DMMLoc(self.localeTag, @"Catalogue unifié", @"Unified Catalog"));
    RBDesmumeMetalMenuRow* cheatsRow = [RBDesmumeMetalMenuRow
        rowWithTitle:DMMLoc(self.localeTag, @"Codes de triche", @"Cheats")
              detail:cheatsDetail
         destructive:NO handler:^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s || !s->_cheats || !s->_menuNav) return;
        if (s->_achievements && s->_achievements.hardcoreRestrictionsActive) {
            NSString* msg = RBRALocalizedText(@"hardcoreBlocked", s.localeTag ?: @"en");
            UIAlertController* alert = [UIAlertController alertControllerWithTitle:RBAchievementMenuTitle(s.localeTag)
                                                                           message:msg
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
            [s->_menuNav presentViewController:alert animated:YES completion:nil];
            return;
        }
        UIViewController* cheatVC = [s->_cheats makeCheatListViewControllerWithResumeHandler:^{
            __strong __typeof__(weakSelf) inner = weakSelf;
            if (inner) [inner closeQuickMenuAndResume];
        }];
        [s->_menuNav pushViewController:cheatVC animated:YES];
    }];
    cheatsRow.disabled = hardcoreBlocked;
    [gameRows addObject:cheatsRow];
    [gameRows addObject:[RBDesmumeMetalMenuRow rowWithTitle:DMMLoc(self.localeTag, @"Redémarrer le jeu", @"Restart Game") detail:nil destructive:NO handler:^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s) return;
        if (s->_api && s->_api->reset) s->_api->reset();
        [s->_cheats reapplyEnabledCheats];
        RBAchievementClearChallenges(s);
        [s->_achievements notifyReset];
        [s closeQuickMenuAndResume];
    }]];

    // Live Graphics Options (Single All-Max RewindBox Presets toggle, MetalFX & FI)
    NSMutableArray<RBDesmumeMetalMenuRow*>* gfxRows = [NSMutableArray array];
    const BOOL presetOn = [self isRewindBoxPresetEnabled];
    [gfxRows addObject:[RBDesmumeMetalMenuRow
        rowWithTitle:DMMLoc(self.localeTag, @"RewindBox Préréglages", @"RewindBox Presets")
              detail:(presetOn ? DMMLoc(self.localeTag, @"Activé", @"On")
                               : DMMLoc(self.localeTag, @"Désactivé", @"Off"))
         destructive:NO handler:^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s) return;
        [s setRewindBoxPresetEnabled:![s isRewindBoxPresetEnabled]];
    }]];

    if (presetOn) {
        [gfxRows addObject:[RBDesmumeMetalMenuRow
            rowWithTitle:DMMLoc(self.localeTag, @"Filtre de textures", @"Texture Filter")
                  detail:[self textureFilterLabel:self.lightingConfig.textureFilterMode]
             destructive:NO handler:^{
            [weakSelf presentTextureFilterPicker];
        }]];
    }

    [gfxRows addObject:[RBDesmumeMetalMenuRow
        rowWithTitle:DMMLoc(self.localeTag, @"Résolution interne", @"Internal Resolution")
              detail:[NSString stringWithFormat:@"%u× (%ux%u)", c.resolutionScale, 256u * c.resolutionScale, 192u * c.resolutionScale]
         destructive:NO handler:^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s) return;
        static const uint32_t kScales[] = {1, 2, 3, 4, 6, 8, 10};
        uint32_t next = 4;
        for (size_t i = 0; i < sizeof(kScales)/sizeof(kScales[0]); ++i) {
            if (kScales[i] == s.graphicsConfig.resolutionScale) {
                next = kScales[(i + 1) % (sizeof(kScales)/sizeof(kScales[0]))];
                break;
            }
        }
        NeoDesmumeMetalGraphicsConfig nc = s.graphicsConfig;
        nc.resolutionScale = next;
        s.graphicsConfig = nc;
        [s commitGraphicsChange];
    }]];

    [gfxRows addObject:[RBDesmumeMetalMenuRow
        rowWithTitle:DMMLoc(self.localeTag, @"Rendu 3D", @"3D Renderer")
              detail:(c.rendererMode == NEO_NDS_RENDERER_METAL_HW
                          ? DMMLoc(self.localeTag, @"Metal 4 Matériel", @"Metal 4 Hardware")
                          : DMMLoc(self.localeTag, @"Logiciel (Réf.)", @"Software (Ref.)"))
         destructive:NO handler:^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s) return;
        NeoDesmumeMetalGraphicsConfig nc = s.graphicsConfig;
        nc.rendererMode = (nc.rendererMode == NEO_NDS_RENDERER_METAL_HW)
                              ? NEO_NDS_RENDERER_SOFTWARE_REF : NEO_NDS_RENDERER_METAL_HW;
        s.graphicsConfig = nc;
        [s commitGraphicsChange];
    }]];

    [gfxRows addObject:[RBDesmumeMetalMenuRow
        rowWithTitle:@"MetalFX Spatial"
              detail:(self.metalfxSpatialSupported
                          ? (c.metalfxSpatial ? DMMLoc(self.localeTag, @"Activé", @"On")
                                              : DMMLoc(self.localeTag, @"Désactivé", @"Off"))
                          : DMMLoc(self.localeTag, @"Non supporté", @"Unsupported"))
         destructive:NO handler:^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s || !s.metalfxSpatialSupported) return;
        NeoDesmumeMetalGraphicsConfig nc = s.graphicsConfig;
        nc.metalfxSpatial = nc.metalfxSpatial ? 0u : 1u;
        s.graphicsConfig = nc;
        [s commitGraphicsChange];
    }]];

    const BOOL screen120 = RBFoldableSupportsProMotion120Hz(self.isViewLoaded ? self.view : nil);
    NSString* fiStateDetail = DMMLoc(self.localeTag, @"iOS 26+ requis", @"iOS 26+ required");
    if (self.metalfxFiSupported) {
        if (c.frameInterpMode == NEO_NDS_FI_METALFX) {
            fiStateDetail = (screen120 && c.frameInterpTargetHz >= 100u)
                                ? @"MetalFX FI (120 Hz)"
                                : @"MetalFX FI (60 Hz)";
        } else {
            fiStateDetail = DMMLoc(self.localeTag, @"Désactivé", @"Off");
        }
    }
    [gfxRows addObject:[RBDesmumeMetalMenuRow
        rowWithTitle:@"Metal Frame Interpolation"
              detail:fiStateDetail
         destructive:NO handler:^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s || !s.metalfxFiSupported) return;
        NeoDesmumeMetalGraphicsConfig nc = s.graphicsConfig;
        nc.frameInterpMode = (nc.frameInterpMode == NEO_NDS_FI_METALFX) ? NEO_NDS_FI_OFF : NEO_NDS_FI_METALFX;
        if (nc.frameInterpMode == NEO_NDS_FI_METALFX && !screen120) {
            nc.frameInterpTargetHz = 60u;
        }
        s.graphicsConfig = nc;
        [s commitGraphicsChange];
    }]];

    RBDesmumeMetalMenuRow* proMotionRow = [RBDesmumeMetalMenuRow
        rowWithTitle:@"ProMotion 120 Hz (FI)"
              detail:(screen120
                          ? (c.frameInterpTargetHz >= 100u ? @"120 Hz" : @"60 Hz")
                          : RBFoldableIncompatibleIPhoneLabel(self.localeTag))
         destructive:NO handler:^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s || !screen120) return;
        NeoDesmumeMetalGraphicsConfig nc = s.graphicsConfig;
        nc.frameInterpTargetHz = (nc.frameInterpTargetHz >= 100u) ? 60u : 120u;
        s.graphicsConfig = nc;
        [s commitGraphicsChange];
    }];
    proMotionRow.disabled = !screen120;
    [gfxRows addObject:proMotionRow];

    [gfxRows addObject:[RBDesmumeMetalMenuRow
        rowWithTitle:DMMLoc(self.localeTag, @"Disposition des écrans", @"Screen Layout")
              detail:[self layoutLabel:c.layoutMode]
         destructive:NO handler:^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s) return;
        NeoDesmumeMetalGraphicsConfig nc = s.graphicsConfig;
        nc.layoutMode = (nc.layoutMode + 1u) % 8u;
        s.graphicsConfig = nc;
        [s commitGraphicsChange];
    }]];

    [gfxRows addObject:[RBDesmumeMetalMenuRow
        rowWithTitle:DMMLoc(self.localeTag, @"Inverser les écrans", @"Swap Screens")
              detail:(c.swapScreens ? DMMLoc(self.localeTag, @"Oui", @"Yes") : DMMLoc(self.localeTag, @"Non", @"No"))
         destructive:NO handler:^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s) return;
        NeoDesmumeMetalGraphicsConfig nc = s.graphicsConfig;
        nc.swapScreens = nc.swapScreens ? 0u : 1u;
        s.graphicsConfig = nc;
        [s commitGraphicsChange];
    }]];

    // Tools, Skins & RewindTranslation
    NSMutableArray<RBDesmumeMetalMenuRow*>* toolRows = [NSMutableArray array];
    NSString* activeSkinLabel = _skinOverlay.activeSkinName.length > 0
        ? _skinOverlay.activeSkinName
        : (_skinOverlay.hasSkin ? DMMLoc(self.localeTag, @"Skin DS configuré", @"DS skin configured")
                                : DMMLoc(self.localeTag, @"Par défaut", @"Default"));
    [toolRows addObject:[RBDesmumeMetalMenuRow
        rowWithTitle:DMMLoc(self.localeTag, @"Skins de manette DS", @"DS Controller Skins")
              detail:activeSkinLabel
         destructive:NO handler:^{
        [weakSelf presentSkinSettingsMenu];
    }]];
    [toolRows addObject:[RBDesmumeMetalMenuRow
        rowWithTitle:RBTranslationMenuTitle(self.localeTag)
              detail:RBTranslationMenuSummary(gameId, self.localeTag)
         destructive:NO handler:^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s || !s->_translationSession) return;
        UIViewController* presenter = s->_menuNav ?: s;
        [s->_translationSession presentSettingsFromViewController:presenter
                                                        onDismiss:^{ [s reloadMenuData]; }
                                                 onCloseAndResume:^{ [s closeQuickMenuAndResume]; }];
    }]];
    [toolRows addObject:[RBDesmumeMetalMenuRow
        rowWithTitle:RBRecordingMenuTitle(self.localeTag)
              detail:RBRecordingMenuSummary(self.localeTag)
         destructive:NO handler:^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s || !s->_menuNav) return;
        UIViewController* recVC = [RBRecordingMenuViewController
            controllerForEngine:@"DeSmuME"
                         locale:s.localeTag
               onCloseAndResume:^{ [weakSelf closeQuickMenuAndResume]; }];
        [s->_menuNav pushViewController:recVC animated:YES];
    }]];
    NSString* raDetail = _achievements
        ? [(_achievements.statusSummary ?: @"") stringByAppendingString:@" ›"]
        : DMMLoc(self.localeTag, @"Désactivé", @"Disabled");
    [toolRows addObject:[RBDesmumeMetalMenuRow
        rowWithTitle:RBAchievementMenuTitle(self.localeTag)
              detail:raDetail
         destructive:NO handler:^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s || !s->_achievements || !s->_menuNav) return;
        NSArray<NSDictionary*>* items = [s->_achievements snapshotAchievementItems];
        UIViewController* raVC = RBAchievementCreateListController(
            s.romTitle ?: @"", s->_achievements.statusSummary, items, s.localeTag, ^{
                __strong __typeof__(weakSelf) inner = weakSelf;
                if (inner) [inner closeQuickMenuAndResume];
            });
        [s->_menuNav pushViewController:raVC animated:YES];
    }]];
    [toolRows addObject:[RBDesmumeMetalMenuRow
        rowWithTitle:DMMLoc(self.localeTag, @"Graphique performances (HUD)", @"Performance HUD")
              detail:(self.showHud ? DMMLoc(self.localeTag, @"Activé", @"On")
                                   : DMMLoc(self.localeTag, @"Désactivé", @"Off"))
         destructive:NO handler:^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s) return;
        s.showHud = !s.showHud;
        s->_perfOverlay.hidden = !s.showHud;
        s->_overlayView.hudActive = s.showHud;
        [s emitSettingsChanged];
        [s reloadMenuData];
    }]];
    [toolRows addObject:[RBDesmumeMetalMenuRow
        rowWithTitle:DMMLoc(self.localeTag, @"Avance rapide", @"Fast Forward")
              detail:(c.fastForward ? DMMLoc(self.localeTag, @"Activée", @"On")
                                    : DMMLoc(self.localeTag, @"Désactivée", @"Off"))
         destructive:NO handler:^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s) return;
        NeoDesmumeMetalGraphicsConfig nc = s.graphicsConfig;
        nc.fastForward = nc.fastForward ? 0u : 1u;
        s.graphicsConfig = nc;
        [s commitGraphicsChange];
    }]];
    [toolRows addObject:[RBDesmumeMetalMenuRow
        rowWithTitle:DMMLoc(self.localeTag, @"Micro Nintendo DS", @"Nintendo DS Microphone")
              detail:(self.micMode != 0u
                          ? DMMLoc(self.localeTag, @"Micro iPhone (réel)", @"iPhone Mic (Live)")
                          : DMMLoc(self.localeTag, @"Bruit simulé (L2)", @"Simulated Noise (L2)"))
         destructive:NO handler:^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s) return;
        s.micMode = (s.micMode != 0u) ? 0u : 1u;
        DesmumeMetalSetMicModeSafe(s->_api, int(s.micMode));
        [s emitSettingsChanged];
        [s reloadMenuData];
    }]];
    [toolRows addObject:[RBDesmumeMetalMenuRow
        rowWithTitle:DMMLoc(self.localeTag, @"Fermer / Ouvrir le clapet DS", @"Close / Open DS Lid")
              detail:(_lidClosed ? DMMLoc(self.localeTag, @"Fermé", @"Closed")
                                 : DMMLoc(self.localeTag, @"Ouvert", @"Open"))
         destructive:NO handler:^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s) return;
        s->_lidClosed = !s->_lidClosed;
        if (s->_api && s->_api->set_lid_closed) s->_api->set_lid_closed(s->_lidClosed ? 1 : 0);
        [s reloadMenuData];
    }]];
    const BOOL touchHiddenNow = [self shouldHideTouchControls];
    [toolRows addObject:[RBDesmumeMetalMenuRow
        rowWithTitle:DMMLoc(self.localeTag, @"Contrôles tactiles", @"Touch Controls")
              detail:(touchHiddenNow ? DMMLoc(self.localeTag, @"Masqués", @"Hidden")
                                     : DMMLoc(self.localeTag, @"Affichés", @"Visible"))
         destructive:NO handler:^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s) return;
        if ([s shouldHideTouchControls]) {
            s->_touchControlsForceHidden = NO;
            s->_touchControlsForceShown = YES;
        } else {
            s->_touchControlsForceShown = NO;
            s->_touchControlsForceHidden = YES;
        }
        [s refreshTouchOverlayVisibility];
        [s.view setNeedsLayout];
        [s reloadMenuData];
    }]];
    [toolRows addObject:[RBDesmumeMetalMenuRow
        rowWithTitle:DMMLoc(self.localeTag, @"Quitter la partie", @"Quit Game") detail:nil destructive:YES handler:^{
        [weakSelf closeSessionWithReason:@"user_quit"];
    }]];

    NSString* gfxFooter = DMMLoc(
        self.localeTag,
        @"RewindBox Préréglages pousse automatiquement le rendu au maximum en un seul geste : ombres et éclairages plus réalistes, textures plus fines, contours adoucis et écriture plus fluide.",
        @"RewindBox Presets automatically pushes visuals to the maximum in one tap: more realistic shadows and lighting, sharper textures, smoother edges, and cleaner text.");
    return @[
        @{@"title": DMMLoc(self.localeTag, @"Session Nintendo DS", @"Nintendo DS Session"), @"rows": gameRows},
        @{@"title": DMMLoc(self.localeTag, @"Graphismes & Metal 4", @"Graphics & Metal 4"), @"rows": gfxRows, @"footer": gfxFooter},
        @{@"title": DMMLoc(self.localeTag, @"Outils & Console", @"Tools & Console"), @"rows": toolRows},
    ];
}

- (void)reloadMenuData {
    if (_menuVC) {
        _menuVC.sections = [self buildMenuSections];
        [_menuVC.tableView reloadData];
    }
}

- (void)presentQuickMenu {
    if (_closed.load(std::memory_order_acquire) || _menuOpen.exchange(true, std::memory_order_acq_rel)) return;
    [_overlayView releaseAllTouches];
    [_skinOverlay releaseAllInputs];
    [_translationSession setPaused:YES];
    [_achievements setPaused:YES];
    if (_api && _api->set_paused) _api->set_paused(1);

    __weak __typeof__(self) weakSelf = self;
    _menuVC = [[RBDesmumeMetalMenuViewController alloc] init];
    _menuVC.localeTag = self.localeTag;
    _menuVC.title = self.romTitle.length > 0 ? self.romTitle : @"DeSmuME Metal 4";
    _menuVC.sections = [self buildMenuSections];
    _menuVC.onResume = ^{ [weakSelf closeQuickMenuAndResume]; };
    _menuVC.onQuit = ^{ [weakSelf closeSessionWithReason:@"user_quit"]; };
    _menuVC.onWillAppear = ^{ [weakSelf reloadMenuData]; };

    _menuNav = [[UINavigationController alloc] initWithRootViewController:_menuVC];
    _menuNav.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _menuNav.modalPresentationStyle = UIModalPresentationPageSheet;
    _menuNav.presentationController.delegate = self;
    [self presentViewController:_menuNav animated:YES completion:nil];
    [RBMenuGamepadNavigator attachToMenuRoot:_menuNav onRequestClose:^{
        [weakSelf closeQuickMenuAndResume];
    }];
}

- (void)presentationControllerDidDismiss:(UIPresentationController*)presentationController {
    (void)presentationController;
    [RBMenuGamepadNavigator detachFromMenuRoot:_menuNav];
    _menuNav = nil;
    _menuVC = nil;
    _menuOpen.store(false, std::memory_order_release);
    [_translationSession setPaused:NO];
    [_achievements setPaused:NO];
    if (!_closed.load(std::memory_order_acquire) && _api && _api->set_paused) {
        _api->set_paused(0);
    }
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
        if (!s || s->_closed.load(std::memory_order_acquire)) return;
        [s->_translationSession setPaused:NO];
        [s->_achievements setPaused:NO];
        if (s->_api && s->_api->set_paused) s->_api->set_paused(0);
    };
    if (nav) {
        [nav dismissViewControllerAnimated:YES completion:resumeBlock];
    } else {
        resumeBlock();
    }
}

- (void)markClosed {
    _closed.store(true, std::memory_order_release);
    if (_proMotionLink) {
        CADisplayLink* link = _proMotionLink;
        _proMotionLink = nil;
        if (NSThread.isMainThread) {
            [link invalidate];
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{ [link invalidate]; });
        }
    }
}

- (void)closeSessionWithReason:(NSString*)reason {
    if (_closed.exchange(true, std::memory_order_acq_rel)) return;
    _menuOpen.store(false, std::memory_order_release);
    if (_menuNav) {
        [RBMenuGamepadNavigator detachFromMenuRoot:_menuNav];
        _menuNav = nil;
    }
    _menuVC = nil;
    // Return renderView from external TV back to iPhone BEFORE stopping the core.
    if (_externalDisplayAttached) {
        _externalDisplayAttached = NO;
        _onExternalDisplay = NO;
        [NeoExternalDisplayCoordinator.shared detachRenderHost:self];
    }
    // Detach cheat manager synchronously before api->destroy().
    if (_cheats) {
        [_cheats invalidate];
        _cheats = nil;
    }
    // Stop RetroAchievements synchronously BEFORE onSessionEnded triggers api->destroy()
    // so rcheevos never reads freed DS Main RAM.
    [self teardownAchievements];
    [self restoreGameControllersAndCleanup];
    if (_api && _api->request_stop) {
        _api->request_stop();
    }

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
            DesmumeMetalSetGameOrientationMask(0);
        }
        UIViewController* presenter = self.presentingViewController;
        if (presenter) {
            // Single atomic dismissal closes both this session VC and any presented quick menu.
            [presenter dismissViewControllerAnimated:YES completion:notifyEnded];
        } else if (self.presentedViewController) {
            [self dismissViewControllerAnimated:NO completion:notifyEnded];
        } else {
            notifyEnded();
        }
    };

    // Drain emulation thread, CoreAudio, and Metal 4 command buffers/feedback handlers on
    // _lifecycleQueue while CAMetalLayer is still attached and alive, BEFORE UIKit dismissal.
    if (self.onPrepareShutdown) {
        self.onPrepareShutdown(^{
            dispatch_async(dispatch_get_main_queue(), dismissAndNotify);
        });
    } else {
        if (_api && _api->flush_saves) _api->flush_saves();
        dismissAndNotify();
    }
}

@end

// ============================================================================
// Flutter Plugin Entrypoint
// ============================================================================

@implementation DesmumeMetalInternalBridgePlugin {
    FlutterEventSink _eventSink;
    RBDesmumeMetalSessionViewController* _activeVC;
    dispatch_queue_t _lifecycleQueue;
    BOOL _sessionActive;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lifecycleQueue = dispatch_queue_create(
            "com.neogamelab.neostation.desmume_metal.lifecycle",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    }
    return self;
}

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar>*)registrar {
    FlutterMethodChannel* channel =
        [FlutterMethodChannel methodChannelWithName:@"neostation/desmume_metal_internal"
                                    binaryMessenger:[registrar messenger]];
    FlutterEventChannel* events =
        [FlutterEventChannel eventChannelWithName:@"neostation/desmume_metal_internal/events"
                                  binaryMessenger:[registrar messenger]];
    DesmumeMetalInternalBridgePlugin* instance = [[DesmumeMetalInternalBridgePlugin alloc] init];
    [registrar addMethodCallDelegate:instance channel:channel];
    [events setStreamHandler:instance];
    DesmumeMetalOrientationInstall();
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

static NeoDesmumeMetalGraphicsConfig ParseGraphicsConfig(NSDictionary* dict) {
    NeoDesmumeMetalGraphicsConfig c{};
    c.structSize = sizeof(c);
    auto u32 = [&](NSString* k, uint32_t def) -> uint32_t {
        id v = dict[k];
        return [v respondsToSelector:@selector(unsignedIntValue)] ? [v unsignedIntValue] : def;
    };
    auto f32 = [&](NSString* k, float def) -> float {
        id v = dict[k];
        return [v respondsToSelector:@selector(floatValue)] ? [v floatValue] : def;
    };
    auto b32 = [&](NSString* k, uint32_t def) -> uint32_t {
        id v = dict[k];
        return [v respondsToSelector:@selector(boolValue)] ? ([v boolValue] ? 1u : 0u) : def;
    };
    c.rendererMode = u32(@"rendererMode", NEO_NDS_RENDERER_METAL_HW);
    c.resolutionScale = std::clamp<uint32_t>(u32(@"resolutionScale", 4u), 1u, 10u);
    c.layoutMode = u32(@"layoutMode", NEO_NDS_LAYOUT_AUTO);
    c.swapScreens = b32(@"swapScreens", 0u);
    c.screenGap = u32(@"screenGap", 0u);
    c.textureSmoothing = b32(@"textureSmoothing", 0u);
    c.edgeMarking = b32(@"edgeMarking", 1u);
    c.fogEnabled = b32(@"fogEnabled", 1u);
    c.textureScaling = u32(@"textureScaling", 1u);
    c.postFilter = u32(@"postFilter", NEO_NDS_POST_BILINEAR);
    c.sharpness = f32(@"sharpness", 0.25f);
    c.metalfxSpatial = b32(@"metalfxSpatial", 0u);
    c.frameInterpMode = u32(@"frameInterpMode", NEO_NDS_FI_OFF);
    c.frameInterpTargetHz = u32(@"frameInterpTargetHz", 120u);
    c.saturation = f32(@"saturation", 1.0f);
    c.brightness = f32(@"brightness", 0.0f);
    c.contrast = f32(@"contrast", 1.0f);
    c.gamma = f32(@"gamma", 1.0f);
    c.cpuMode = u32(@"cpuMode", NEO_NDS_CPU_AUTO);
    c.jitBlockSize = std::clamp<uint32_t>(u32(@"jitBlockSize", 100u), 1u, 100u);
    c.useExternalBios = b32(@"useExternalBios", 0u);
    c.firmwareLanguage = u32(@"firmwareLanguage", 1u); // Default EN
    c.fastForward = b32(@"fastForward", 0u);
    c.showHud = b32(@"showHud", 1u);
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
        NSString* fwPath = DesmumeMetalFrameworkPath();
        const BOOL fwPresent =
            (fwPath.length > 0 && [NSFileManager.defaultManager isReadableFileAtPath:fwPath]);
        const BOOL helperPresent = (DesmumeMetalJitFindHelperBundleIdentifier().length > 0);
        NSString* loadErr = nil;
        const BOOL loaded = fwPresent && DesmumeMetalLoadCore(&loadErr);

        NeoDesmumeMetalCapabilities caps{};
        caps.structSize = sizeof(caps);
        if (loaded && gDmCoreAPI && gDmCoreAPI->probe_capabilities) {
            gDmCoreAPI->probe_capabilities(&caps);
        }
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        NSString* devName = caps.metalDeviceName[0]
                                ? [NSString stringWithUTF8String:caps.metalDeviceName]
                                : (dev.name ?: @"");
        result(@{
            @"available": @(loaded && dev != nil),
            @"frameworkPresent": @(fwPresent),
            @"metalDevice": devName ?: @"",
            @"metal4Supported": @(caps.metal4Supported != 0),
            @"jitHelperPresent": @(helperPresent),
            @"abiVersion": @(caps.abiVersion),
            @"metalfxSpatialSupported": @(caps.metalfxSpatialSupported != 0),
            @"metalfxFiSupported": @(caps.metalfxFiSupported != 0),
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
                             : DESMUME_METAL_JIT_DEFAULT_CAPACITY;
        [[DesmumeMetalJitCoordinator shared] prepareWithPairingFile:pairing
                                                              bytes:bytes
                                                         completion:^(NSDictionary<NSString*, id>* facts) {
            result(facts);
        }];
        return;
    }

    if ([method isEqualToString:@"releaseJit"]) {
        if (!_sessionActive) {
            dispatch_async(_lifecycleQueue, ^{
                if (gDmCoreAPI && gDmCoreAPI->install_jit) {
                    gDmCoreAPI->install_jit(nullptr);
                }
                desmume_metal_jit_arena_release();
                dispatch_async(dispatch_get_main_queue(), ^{ result(nil); });
            });
        } else {
            result(nil);
        }
        return;
    }

    if ([method isEqualToString:@"updateGraphicsConfig"]) {
        NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
        NeoDesmumeMetalGraphicsConfig cfg = ParseGraphicsConfig(args);
        if (args[@"firmwareLanguage"] == nil && _activeVC != nil) {
            cfg.firmwareLanguage = _activeVC.graphicsConfig.firmwareLanguage;
        }
        if ([args[@"msaaSamples"] respondsToSelector:@selector(unsignedIntValue)]) {
            const uint32_t raw = [args[@"msaaSamples"] unsignedIntValue];
            const uint32_t msaa = (raw == 4u) ? 4u : ((raw == 2u) ? 2u : 1u);
            if (_activeVC) _activeVC.msaaSamples = msaa;
            DesmumeMetalSetMsaaSamplesSafe(gDmCoreAPI, msaa);
        }
        if ([args[@"shadowMode"] respondsToSelector:@selector(unsignedIntValue)]) {
            const uint32_t sh = std::min<uint32_t>([args[@"shadowMode"] unsignedIntValue], 2u);
            if (_activeVC) _activeVC.shadowMode = sh;
            DesmumeMetalSetShadowModeSafe(gDmCoreAPI, sh);
        }
        if ([args[@"smaaPreset"] respondsToSelector:@selector(unsignedIntValue)]) {
            const uint32_t sm = std::min<uint32_t>([args[@"smaaPreset"] unsignedIntValue], 2u);
            if (_activeVC) _activeVC.smaaPreset = sm;
            DesmumeMetalSetSmaaPresetSafe(gDmCoreAPI, sm);
        }
        if ([args[@"visualTheme"] respondsToSelector:@selector(unsignedIntValue)]) {
            const uint32_t rawTheme = [args[@"visualTheme"] unsignedIntValue];
            const uint32_t theme = (rawTheme <= 5u) ? rawTheme : 0u;
            if (_activeVC) _activeVC.visualTheme = theme;
            DesmumeMetalSetVisualThemeSafe(gDmCoreAPI, theme);
        }
        if ([args[@"aoMode"] respondsToSelector:@selector(unsignedIntValue)] ||
            [args[@"textureFilterMode"] respondsToSelector:@selector(unsignedIntValue)]) {
            BOOL hasOv = NO;
            NeoDesmumeMetalLightingConfig lCfg = DesmumeMetalParseLightingConfig(args, &hasOv);
            if (_activeVC) {
                _activeVC.lightingConfig = lCfg;
                _activeVC.hasPerGameLightingOverride = hasOv;
            }
            DesmumeMetalSetLightingConfigSafe(gDmCoreAPI, &lCfg);
        }
        if (_activeVC) {
            [_activeVC applyExternalGraphicsConfig:cfg];
        } else if (gDmCoreAPI && gDmCoreAPI->apply_graphics_config) {
            gDmCoreAPI->apply_graphics_config(&cfg);
        }
        result(nil);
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
            result(@{@"success": @NO, @"code": @"SESSION_ACTIVE", @"message": @"A DeSmuME Metal session is already active."});
            return;
        }
        NSString* loadErr = nil;
        if (!DesmumeMetalLoadCore(&loadErr) || !gDmCoreAPI) {
            result(@{@"success": @NO, @"code": @"CORE_LOAD_FAILED", @"message": loadErr ?: @"Failed to load DesmumeMetalCore.framework."});
            return;
        }
        NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
        NSString* romPath = [args[@"romPath"] isKindOfClass:NSString.class] ? args[@"romPath"] : @"";
        if (romPath.length == 0) {
            result(@{@"success": @NO, @"code": @"MISSING_ROM", @"message": @"romPath is required."});
            return;
        }

        NSString* systemDir = [args[@"systemDir"] isKindOfClass:NSString.class] ? args[@"systemDir"] : @"";
        NSString* savesDir  = [args[@"savesDir"] isKindOfClass:NSString.class] ? args[@"savesDir"] : @"";
        NSString* statesDir = [args[@"statesDir"] isKindOfClass:NSString.class] ? args[@"statesDir"] : @"";
        NSString* cacheDir  = [args[@"cacheDir"] isKindOfClass:NSString.class] ? args[@"cacheDir"] : @"";
        NSString* cheatsDir = [args[@"cheatsDir"] isKindOfClass:NSString.class] ? args[@"cheatsDir"] : @"";
        NSString* skinsDir  = [args[@"skinsDir"] isKindOfClass:NSString.class] ? args[@"skinsDir"] : @"";
        NSString* frontendDir = [args[@"frontendDir"] isKindOfClass:NSString.class] ? args[@"frontendDir"] : @"";
        NSString* gameKey   = [args[@"gameKey"] isKindOfClass:NSString.class] ? args[@"gameKey"] : @"";
        NSString* logPath   = [args[@"logPath"] isKindOfClass:NSString.class] ? args[@"logPath"] : @"";
        NSString* sessionId = [args[@"sessionId"] isKindOfClass:NSString.class] ? args[@"sessionId"] : @"dm1";
        NSString* contentName =
            [args[@"contentName"] isKindOfClass:NSString.class]
                ? args[@"contentName"]
                : (romPath.lastPathComponent.stringByDeletingPathExtension ?: @"game");
        NSString* romTitle  = [args[@"title"] isKindOfClass:NSString.class] ? args[@"title"] : romPath.lastPathComponent;
        NSString* localeTag = [args[@"locale"] isKindOfClass:NSString.class] && [args[@"locale"] length] > 0
                                  ? args[@"locale"]
                                  : ([args[@"uiLocale"] isKindOfClass:NSString.class] && [args[@"uiLocale"] length] > 0
                                         ? args[@"uiLocale"]
                                         : (NSLocale.preferredLanguages.firstObject ?: @"en"));
        NSDictionary* raConfig = RBRATakeLaunchConfiguration(args, @"desmume_metal");
        NSString* raGameHash = [args[@"raGameHash"] isKindOfClass:NSString.class] ? args[@"raGameHash"] : nil;
        NSDictionary* gfxDict = [args[@"graphics"] isKindOfClass:NSDictionary.class] ? args[@"graphics"] : @{};
        NeoDesmumeMetalGraphicsConfig gfxCfg = ParseGraphicsConfig(gfxDict);
        const uint32_t initialMicMode =
            ([gfxDict[@"micMode"] respondsToSelector:@selector(unsignedIntValue)] &&
             [gfxDict[@"micMode"] unsignedIntValue] != 0u) ? 1u : 0u;
        const uint32_t rawMsaa =
            [gfxDict[@"msaaSamples"] respondsToSelector:@selector(unsignedIntValue)]
                ? [gfxDict[@"msaaSamples"] unsignedIntValue] : 1u;
        const uint32_t initialMsaaSamples = (rawMsaa == 4u) ? 4u : ((rawMsaa == 2u) ? 2u : 1u);
        const uint32_t initialShadowMode =
            [gfxDict[@"shadowMode"] respondsToSelector:@selector(unsignedIntValue)]
                ? std::min<uint32_t>([gfxDict[@"shadowMode"] unsignedIntValue], 2u) : 0u;
        const uint32_t initialSmaaPreset =
            [gfxDict[@"smaaPreset"] respondsToSelector:@selector(unsignedIntValue)]
                ? std::min<uint32_t>([gfxDict[@"smaaPreset"] unsignedIntValue], 2u) : 0u;
        const uint32_t rawInitialTheme =
            [gfxDict[@"visualTheme"] respondsToSelector:@selector(unsignedIntValue)]
                ? [gfxDict[@"visualTheme"] unsignedIntValue] : 0u;
        const uint32_t initialVisualTheme = (rawInitialTheme <= 5u) ? rawInitialTheme : 0u;
        BOOL initialHasLightingOverride = NO;
        const NeoDesmumeMetalLightingConfig parsedInitialLighting =
            DesmumeMetalParseLightingConfig(gfxDict, &initialHasLightingOverride);

        // Hold session lock immediately so rapid double-taps cannot race Core_Create / Core_Destroy.
        _sessionActive = YES;
        __weak __typeof__(self) weakSelf = self;

        // Run ZIP extraction, Metal 4 runtime init, and NDS_LoadROM off the UI thread on the
        // serial lifecycle queue so large DS archives never hitch the main thread.
        dispatch_async(_lifecycleQueue, ^{
            // Rewind & install prepared 64 MiB W^X JIT arena if available
            if (desmume_metal_jit_arena_ready() && gDmCoreAPI->install_jit) {
                desmume_metal_jit_arena_reset_for_reuse(0);
                if (gDmCoreAPI->install_jit(desmume_metal_jit_arena_interface()) == 0) {
                    desmume_metal_jit_arena_note_installed();
                }
            }

            auto safePath = [](NSString* pathStr) -> const char* {
                return pathStr.length > 0 ? pathStr.fileSystemRepresentation : "";
            };
            NeoDesmumeMetalCreateParams params{};
            params.structSize = sizeof(params);
            params.romPath = safePath(romPath);
            params.systemDir = safePath(systemDir);
            params.savesDir = safePath(savesDir);
            params.statesDir = safePath(statesDir);
            params.cacheDir = safePath(cacheDir);
            params.logPath = safePath(logPath);
            params.sessionId = sessionId.UTF8String;
            params.nickname = "RewindBox";
            params.graphics = gfxCfg;

            DesmumeMetalRelieveHostMemory("before_launch");

            char errBuf[512] = {0};
            const int createRc = gDmCoreAPI->create(&params, errBuf, sizeof(errBuf));
            NSString* createErrMsg =
                errBuf[0] ? [NSString stringWithUTF8String:errBuf] : @"DesmumeMetalCore create failed.";

            NeoDesmumeMetalCapabilities caps{};
            caps.structSize = sizeof(caps);
            if (createRc == 0 && gDmCoreAPI->probe_capabilities) {
                gDmCoreAPI->probe_capabilities(&caps);
            }
            if (createRc == 0 && initialMicMode != 0u) {
                DesmumeMetalSetMicModeSafe(gDmCoreAPI, int(initialMicMode));
            }
            if (createRc == 0 && initialMsaaSamples > 1u) {
                DesmumeMetalSetMsaaSamplesSafe(gDmCoreAPI, initialMsaaSamples);
            }
            if (createRc == 0 && initialShadowMode > 0u) {
                DesmumeMetalSetShadowModeSafe(gDmCoreAPI, initialShadowMode);
            }
            if (createRc == 0 && initialSmaaPreset > 0u) {
                DesmumeMetalSetSmaaPresetSafe(gDmCoreAPI, initialSmaaPreset);
            }
            if (createRc == 0) {
                DesmumeMetalSetVisualThemeSafe(gDmCoreAPI, initialVisualTheme);
            }
            NeoDesmumeMetalLightingConfig effectiveInitialLighting = parsedInitialLighting;
            if (createRc == 0) {
                const uint32_t resolvedTheme = DesmumeMetalGetResolvedVisualThemeSafe(gDmCoreAPI);
                // Always orchestrate internal lighting & shadows automatically from Game ID / Theme.
                const BOOL initialPresetOn = (initialShadowMode > 0u) || (initialSmaaPreset > 0u) ||
                                             (gfxCfg.textureScaling > 1u) || (gfxCfg.postFilter == NEO_NDS_POST_HD_SMOOTH);
                effectiveInitialLighting = DesmumeMetalDefaultLightingForTheme(
                    resolvedTheme, initialPresetOn, parsedInitialLighting.textureFilterMode);
                initialHasLightingOverride = NO;
                DesmumeMetalSetLightingConfigSafe(gDmCoreAPI, &effectiveInitialLighting);
            }

            dispatch_async(dispatch_get_main_queue(), ^{
                __strong __typeof__(weakSelf) s = weakSelf;
                if (!s) {
                    if (raConfig) RBRAEndSession(raConfig);
                    if (createRc == 0) {
                        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                            if (gDmCoreAPI) gDmCoreAPI->destroy();
                        });
                    }
                    result(@{@"success": @NO, @"code": @"PLUGIN_RELEASED", @"message": @"Bridge plugin released."});
                    return;
                }

                if (createRc != 0) {
                    if (raConfig) RBRAEndSession(raConfig);
                    s->_sessionActive = NO;
                    result(@{@"success": @NO, @"code": @"CREATE_FAILED", @"message": createErrMsg});
                    return;
                }

                UIView* renderView = (__bridge UIView*)gDmCoreAPI->get_render_view();
                if (!renderView) {
                    if (raConfig) RBRAEndSession(raConfig);
                    dispatch_async(s->_lifecycleQueue, ^{
                        if (gDmCoreAPI) gDmCoreAPI->destroy();
                        DesmumeMetalRelieveHostMemory("after_close");
                        dispatch_async(dispatch_get_main_queue(), ^{
                            s->_sessionActive = NO;
                            result(@{@"success": @NO, @"code": @"NO_RENDER_VIEW", @"message": @"Core did not provide a Metal render view."});
                        });
                    });
                    return;
                }

                UIViewController* presenter = TopPresenterViewController();
                if (!presenter) {
                    if (raConfig) RBRAEndSession(raConfig);
                    dispatch_async(s->_lifecycleQueue, ^{
                        if (gDmCoreAPI) gDmCoreAPI->destroy();
                        DesmumeMetalRelieveHostMemory("after_close");
                        dispatch_async(dispatch_get_main_queue(), ^{
                            s->_sessionActive = NO;
                            result(@{@"success": @NO, @"code": @"NO_PRESENTER", @"message": @"No active iOS view controller to present session."});
                        });
                    });
                    return;
                }

                RBDesmumeMetalSessionViewController* vc =
                    [[RBDesmumeMetalSessionViewController alloc] initWithCoreAPI:gDmCoreAPI renderView:renderView];
                vc.romPath = romPath;
                vc.contentName = contentName;
                vc.romTitle = romTitle;
                vc.statesDir = statesDir;
                vc.cacheDir = cacheDir;
                vc.cheatsDir = cheatsDir;
                vc.skinsDir = skinsDir;
                vc.frontendDir = frontendDir;
                vc.gameKey = gameKey;
                vc.localeTag = localeTag;
                vc.raGameHash = raGameHash;
                vc.achievementConfiguration = raConfig;
                vc.graphicsConfig = gfxCfg;
                vc.showHud = (gfxCfg.showHud != 0);
                vc.micMode = initialMicMode;
                vc.msaaSamples = initialMsaaSamples;
                vc.shadowMode = initialShadowMode;
                vc.smaaPreset = initialSmaaPreset;
                vc.visualTheme = initialVisualTheme;
                vc.lightingConfig = effectiveInitialLighting;
                vc.hasPerGameLightingOverride = initialHasLightingOverride;
                vc.metalfxSpatialSupported = (caps.metalfxSpatialSupported != 0);
                vc.metalfxFiSupported = (caps.metalfxFiSupported != 0);

                vc.onSettingsChanged = ^(NSDictionary<NSString*, id>* payload) {
                    [weakSelf emitEvent:payload];
                };
                vc.onPrepareShutdown = ^(void (^completion)(void)) {
                    __strong __typeof__(weakSelf) strongPlugin = weakSelf;
                    if (!strongPlugin) {
                        if (completion) completion();
                        return;
                    }
                    dispatch_async(strongPlugin->_lifecycleQueue, ^{
                        if (gDmCoreAPI) {
                            if (gDmCoreAPI->flush_saves) gDmCoreAPI->flush_saves();
                            if (gDmCoreAPI->shutdown) gDmCoreAPI->shutdown(2000, nullptr, 0);
                        }
                        if (completion) completion();
                    });
                };
                vc.onSessionEnded = ^(NSString* reason) {
                    __strong __typeof__(weakSelf) strongPlugin = weakSelf;
                    if (!strongPlugin) return;
                    strongPlugin->_activeVC = nil;
                    // Keep _sessionActive = YES until destroy() completes on _lifecycleQueue so
                    // a subsequent launch can never race DeSmuME teardown.
                    dispatch_async(strongPlugin->_lifecycleQueue, ^{
                        if (gDmCoreAPI) gDmCoreAPI->destroy();
                        DesmumeMetalRelieveHostMemory("after_close");
                        dispatch_async(dispatch_get_main_queue(), ^{
                            strongPlugin->_sessionActive = NO;
                            [strongPlugin emitEvent:@{@"event": @"sessionEnded", @"reason": reason ?: @"stopped"}];
                        });
                    });
                };

                s->_activeVC = vc;
                DesmumeMetalSetGameOrientationMask(UIInterfaceOrientationMaskAllButUpsideDown);

                [presenter presentViewController:vc animated:YES completion:^{
                    char bootErr[256] = {0};
                    if (gDmCoreAPI->boot(bootErr, sizeof(bootErr)) != 0) {
                        NSString* msg = bootErr[0] ? [NSString stringWithUTF8String:bootErr] : @"DesmumeMetalCore boot failed.";
                        [vc closeSessionWithReason:@"boot_failed"];
                        result(@{@"success": @NO, @"code": @"BOOT_FAILED", @"message": msg});
                        return;
                    }
                    [vc activateSessionInput];
                    [vc prepareCheatsAndStartAchievements];
                    result(@{
                        @"success": @YES,
                        @"metal4Supported": @(caps.metal4Supported != 0),
                        @"metalfxSpatialSupported": @(caps.metalfxSpatialSupported != 0),
                        @"metalfxFiSupported": @(caps.metalfxFiSupported != 0),
                        @"jitReady": @(desmume_metal_jit_arena_ready() != 0),
                    });
                }];
            });
        });
        return;
    }

    result(FlutterMethodNotImplemented);
}

@end
