// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Host bridge plugin for BeetleMetalCore.framework (Standalone Native Apple Metal PS1 Engine).
// Features:
//   - Lazy dlopen loader for Frameworks/BeetleMetalCore.framework (single C ABI symbol)
//   - 16 MiB dual-mapped W^X Lightrec JIT via LibretroJITHelper.appex (+ interpreter fallback)
//   - Full-screen PlayStation iOS ViewController with DualShock touch overlay, MFi/GCController,
//     CoreHaptics rumble, AirPlay external display, memory-pressure forwarding, and NeoSlangRenderer
//     Libretro Slang shader hook on Metal
//   - Live performance HUD showing STRICTLY SEPARATE Native FPS, Presented FPS, Dup, Interp,
//     p95, CPU/GPU ms, RAM, Thermal, JIT, and internal resolution
//   - Quick pause menu (Savestates, Multidisc M3U swap, Live Resolution/Filters/SMAA/HDR/Color,
//     HD texture reload, Reset, Quit)
//   - Offline Upscale Studio endpoints (MetalFX Spatial + Core ML .mlmodel/.mlmodelc/.mlpackage)

#import "BeetleMetalInternalBridgePlugin.h"
#import "BeetleMetalAchievements.h"
#import "BeetleMetalCheats.h"
#import "BeetleMetalCoreABI.h"
#import "BeetleMetalJitArena.h"
#import "BeetleMetalJitSession.h"
#import "BeetleMetalLocalizationTable.h"
#import "BeetleMetalSkinOverlay.h"
#import "BeetleMetalSlangHost.h"
#import "BeetleMetalUpscaleStudio.h"

#import <achievement_translation/RBAchievementTranslation.h>
#import <retro_achievements_session/RBRASession.h>
#import <rewind_translation/RewindTranslation.h>

#import <AVFoundation/AVFoundation.h>
#import <CoreHaptics/CoreHaptics.h>
#import <GameController/GameController.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

#if __has_include(<neo_shader_kit/NeoSlangRenderer.h>)
#import <neo_shader_kit/NeoSlangRenderer.h>
#define RB_BEETLE_METAL_HAVE_SLANG 1
#else
#define RB_BEETLE_METAL_HAVE_SLANG 0
#endif

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstddef>
#include <cstdlib>
#include <dlfcn.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <os/proc.h>

static void BeetleMetalRelieveHostMemory(const char* stage) {
    task_vm_info_data_t before = {0};
    mach_msg_type_number_t countBefore = TASK_VM_INFO_COUNT;
    const BOOL validBefore =
        task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&before, &countBefore) == KERN_SUCCESS;
    const uint64_t availableBefore = (uint64_t)os_proc_available_memory();
    [BeetleMetalSkinOverlay clearImageCache];
    [NSURLCache.sharedURLCache removeAllCachedResponses];
    const size_t relieved = malloc_zone_pressure_relief(NULL, 0);
    task_vm_info_data_t after = {0};
    mach_msg_type_number_t countAfter = TASK_VM_INFO_COUNT;
    const BOOL validAfter =
        task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&after, &countAfter) == KERN_SUCCESS;
    const uint64_t availableAfter = (uint64_t)os_proc_available_memory();
    NSLog(@"[BeetleMetal] host-memory(%s): valid=%d->%d footprint=%llu->%llu compressed=%llu->%llu available=%llu->%llu malloc_relief=%zu",
          stage ? stage : "", validBefore ? 1 : 0, validAfter ? 1 : 0,
          (unsigned long long)before.phys_footprint, (unsigned long long)after.phys_footprint,
          (unsigned long long)before.compressed, (unsigned long long)after.compressed,
          (unsigned long long)availableBefore, (unsigned long long)availableAfter, relieved);
}

// ============================================================================
// Lazy Framework Loader
// ============================================================================

static void* gBmCoreHandle = nullptr;
static const NeoBeetleMetalAPI* gBmCoreAPI = nullptr;
static NSString* gBmCoreLoadError = nil;

static NSString* BeetleMetalFrameworkPath(void) {
    NSString* frameworks = NSBundle.mainBundle.privateFrameworksPath;
    if (frameworks.length == 0) return nil;
    return [frameworks stringByAppendingPathComponent:
                           @"BeetleMetalCore.framework/BeetleMetalCore"];
}

static BOOL BeetleMetalLoadCore(NSString* _Nullable* outError) {
    if (gBmCoreAPI) return YES;
    NSString* path = BeetleMetalFrameworkPath();
    if (path.length == 0 || ![NSFileManager.defaultManager isReadableFileAtPath:path]) {
        gBmCoreLoadError = @"BeetleMetalCore.framework is not bundled in this build.";
        if (outError) *outError = gBmCoreLoadError;
        return NO;
    }
    gBmCoreHandle = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
    if (!gBmCoreHandle) {
        const char* err = dlerror();
        gBmCoreLoadError = [NSString stringWithFormat:@"dlopen failed: %s", err ? err : "unknown"];
        if (outError) *outError = gBmCoreLoadError;
        return NO;
    }
    auto get_api = reinterpret_cast<NeoBeetleMetalGetAPIFn>(
        dlsym(gBmCoreHandle, NEO_BEETLE_METAL_GET_API_SYMBOL));
    if (!get_api) {
        gBmCoreLoadError = @"Missing NeoBeetleMetal_GetAPI symbol.";
        if (outError) *outError = gBmCoreLoadError;
        return NO;
    }
    const NeoBeetleMetalAPI* api = get_api(NEO_BEETLE_METAL_ABI_VERSION);
    const size_t minV1Size = offsetof(NeoBeetleMetalAPI, notify_memory_pressure) + sizeof(api->notify_memory_pressure);
    if (!api || api->version != NEO_BEETLE_METAL_ABI_VERSION || api->size < minV1Size) {
        gBmCoreLoadError = @"BeetleMetalCore ABI version mismatch.";
        if (outError) *outError = gBmCoreLoadError;
        return NO;
    }
    gBmCoreAPI = api;
    return YES;
}

// ============================================================================
// Chain-Safe iOS Portrait Orientation Hook (matches Libretro/DOL/ARMSX2/Azahar)
// ============================================================================

typedef UIInterfaceOrientationMask (*BeetleMetalOrientationIMP)(
    id, SEL, UIApplication*, UIWindow*);

static UIInterfaceOrientationMask gBeetleGameOrientationMask = 0;
static NSMutableSet<NSString*>* gBeetleOrientInstalledClasses = nil;
static NSMutableSet<NSValue*>* gBeetleOrientInstalledIMPs = nil;
static id<UIApplicationDelegate> gBeetleOrientRetainedDelegate = nil;

static SEL BeetleMetalOrientationSelector(void) {
    return @selector(application:supportedInterfaceOrientationsForWindow:);
}

static UIInterfaceOrientationMask BeetleMetalMaskFromNames(id names) {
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

static UIInterfaceOrientationMask BeetleMetalInfoPlistMask(void) {
    static UIInterfaceOrientationMask mask = 0;
    static BOOL resolved = NO;
    if (resolved) return mask;
    NSDictionary<NSString*, id>* info = NSBundle.mainBundle.infoDictionary;
    const BOOL iPad = (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad);
    UIInterfaceOrientationMask value = 0;
    if (iPad) value = BeetleMetalMaskFromNames(info[@"UISupportedInterfaceOrientations~ipad"]);
    if (value == 0) value = BeetleMetalMaskFromNames(info[@"UISupportedInterfaceOrientations"]);
    if (value == 0) {
        value = iPad ? UIInterfaceOrientationMaskAll
                     : UIInterfaceOrientationMaskAllButUpsideDown;
    }
    mask = value;
    resolved = YES;
    return mask;
}

static void BeetleMetalRememberOrientationIMP(IMP implementation) {
    if (implementation == NULL) return;
    if (gBeetleOrientInstalledIMPs == nil) {
        gBeetleOrientInstalledIMPs = [NSMutableSet set];
    }
    [gBeetleOrientInstalledIMPs addObject:[NSValue valueWithPointer:(const void*)implementation]];
}

static BOOL BeetleMetalIsOurOrientationIMP(IMP implementation) {
    if (implementation == NULL || gBeetleOrientInstalledIMPs == nil) return NO;
    return [gBeetleOrientInstalledIMPs
        containsObject:[NSValue valueWithPointer:(const void*)implementation]];
}

/// Wraps `application:supportedInterfaceOrientationsForWindow:` on `cls` so Beetle Metal
/// sessions can unlock portrait (and portrait-only custom skins) on landscape-only RewindBox
/// without clobbering Libretro, Dolphin, ARMSX2, Azahar, or Flutter.
static BOOL BeetleMetalInstallOrientationOnClass(Class cls) {
    if (cls == Nil) return NO;
    NSString* name = NSStringFromClass(cls);
    if (gBeetleOrientInstalledClasses == nil) {
        gBeetleOrientInstalledClasses = [NSMutableSet set];
    }
    if ([gBeetleOrientInstalledClasses containsObject:name]) return YES;
    SEL selector = BeetleMetalOrientationSelector();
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
        BeetleMetalOrientationIMP original =
            reinterpret_cast<BeetleMetalOrientationIMP>(method_getImplementation(own));
        if (BeetleMetalIsOurOrientationIMP(reinterpret_cast<IMP>(original))) {
            [gBeetleOrientInstalledClasses addObject:name];
            return YES;
        }
        replacement = imp_implementationWithBlock(^UIInterfaceOrientationMask(
            id receiver, UIApplication* application, UIWindow* window) {
            const UIInterfaceOrientationMask game = gBeetleGameOrientationMask;
            if (game != 0) return game;
            return original(receiver, selector, application, window);
        });
        method_setImplementation(own, replacement);
    } else {
        Method inherited = class_getInstanceMethod(cls, selector);
        BeetleMetalOrientationIMP superImpl =
            inherited != NULL
                ? reinterpret_cast<BeetleMetalOrientationIMP>(method_getImplementation(inherited))
                : NULL;
        if (superImpl != NULL &&
            BeetleMetalIsOurOrientationIMP(reinterpret_cast<IMP>(superImpl))) {
            [gBeetleOrientInstalledClasses addObject:name];
            return YES;
        }
        if (inherited != NULL && method_getTypeEncoding(inherited) != NULL) {
            types = method_getTypeEncoding(inherited);
        }
        replacement = imp_implementationWithBlock(^UIInterfaceOrientationMask(
            id receiver, UIApplication* application, UIWindow* window) {
            const UIInterfaceOrientationMask game = gBeetleGameOrientationMask;
            if (game != 0) return game;
            if (superImpl != NULL) return superImpl(receiver, selector, application, window);
            return BeetleMetalInfoPlistMask();
        });
        if (!class_addMethod(cls, selector, replacement, types)) {
            imp_removeBlock(replacement);
            return NO;
        }
    }
    BeetleMetalRememberOrientationIMP(replacement);
    [gBeetleOrientInstalledClasses addObject:name];
    return YES;
}

@interface RBBeetleMetalOrientationLoader : NSObject
@end

@implementation RBBeetleMetalOrientationLoader
+ (void)load {
    Class flutterDelegate = NSClassFromString(@"FlutterAppDelegate");
    if (flutterDelegate != Nil) {
        BeetleMetalInstallOrientationOnClass(flutterDelegate);
    }
}
@end

static void BeetleMetalOrientationInstall(void) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            BeetleMetalOrientationInstall();
        });
        return;
    }
    UIApplication* application = UIApplication.sharedApplication;
    id<UIApplicationDelegate> delegate = application.delegate;
    if (delegate == nil) return;
    Class cls = [(NSObject*)delegate class];
    SEL selector = BeetleMetalOrientationSelector();
    IMP current = class_getMethodImplementation(cls, selector);
    const BOOL answers = [(NSObject*)delegate respondsToSelector:selector];
    if (answers && BeetleMetalIsOurOrientationIMP(current)) {
        return;
    }
    if (!BeetleMetalInstallOrientationOnClass(cls)) return;
    gBeetleOrientRetainedDelegate = delegate;
    application.delegate = nil;
    application.delegate = gBeetleOrientRetainedDelegate;
}

static void BeetleMetalRefreshSupportedOrientations(void) {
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

static void BeetleMetalOrientationSetGameMask(UIInterfaceOrientationMask mask) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            BeetleMetalOrientationSetGameMask(mask);
        });
        return;
    }
    if (gBeetleGameOrientationMask == mask) return;
    gBeetleGameOrientationMask = mask;
    BeetleMetalRefreshSupportedOrientations();
}

static UIInterfaceOrientationMask BeetleMetalOrientationGameMask(void) {
    return gBeetleGameOrientationMask;
}

static void BeetleMetalRestoreAppOrientations(UIViewController* _Nullable presenter) {
    BeetleMetalOrientationSetGameMask(0);
    if (@available(iOS 16.0, *)) {
        UIViewController* root = presenter.view.window.rootViewController;
        [root setNeedsUpdateOfSupportedInterfaceOrientations];
        if (presenter != nil && presenter != root) {
            [presenter setNeedsUpdateOfSupportedInterfaceOrientations];
        }
    }
}

// ============================================================================
// Right Analog Stick -> PS1 Camera Mapping (Spyro L2/R2, Silent Hill L1/R1...)
// ============================================================================

typedef NS_ENUM(uint32_t, RBBMRightStickMode) {
    RBBMRightStickAuto    = 0,
    RBBMRightStickL2R2    = 1,
    RBBMRightStickL2R2Inv = 2,
    RBBMRightStickL1R1    = 3,
    RBBMRightStickL1R1Inv = 4,
    RBBMRightStick4Axis   = 5,
    RBBMRightStickNative  = 6,
};

static uint32_t RBBMSanitizeRightStickMode(uint32_t mode) {
    return (mode <= RBBMRightStickNative) ? mode : RBBMRightStickAuto;
}

static BOOL RBBMContainsAnyToken(NSString* haystack, NSArray<NSString*>* tokens) {
    if (haystack.length == 0) return NO;
    for (NSString* tok in tokens) {
        if ([haystack rangeOfString:tok options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    return NO;
}

/// Resolves known PS1 games for `RBBMRightStickAuto`:
/// - Native DualShock right-stick games (Gran Turismo, Ape Escape, Alien Resurrection...) -> Native
/// - L1/R1 camera games (Silent Hill, Armored Core, King's Field, Tenchu...) -> L1/R1
/// - L2/R2 camera games (Spyro 1/2/3, MediEvil, Tomb Raider, RPGs...) -> L2/R2 (even in 0x73 DualShock!)
/// - Unknown games -> RBBMRightStickAuto (dynamically L2/R2 when port is digital 0x41, Native when 0x73)
static uint32_t RBBMResolveAutoRightStickProfile(NSString* _Nullable title,
                                                 NSString* _Nullable stem,
                                                 NSString* _Nullable romName,
                                                 NSString* _Nullable discSerial,
                                                 NSString* _Nullable discTitle) {
    NSString* combined = [NSString stringWithFormat:@"%@ %@ %@ %@ %@",
                          title ?: @"", stem ?: @"", romName ?: @"",
                          discSerial ?: @"", discTitle ?: @""];
    if (combined.length <= 4) return RBBMRightStickAuto;

    static NSArray<NSString*>* kNativeRightStickTokens;
    static NSArray<NSString*>* kL1R1CameraTokens;
    static NSArray<NSString*>* kL2R2CameraTokens;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        kNativeRightStickTokens = @[
            @"ape escape", @"saru get you",
            @"scus-94423", @"sces-01564", @"sces-02028", @"sces-02029", @"sces-02030", @"sces-02031", @"scps-10091",
            @"gran turismo",
            @"scus-94194", @"sces-00984", @"scps-10045", @"scus-94455", @"scus-94488", @"sces-02380", @"sces-12380", @"scps-10116",
            @"alien resurrection", @"quake ii", @"quake 2", @"medal of honor",
            @"rc stunt copter", @"robotron", @"tiny tank", @"omega boost",
        ];
        kL1R1CameraTokens = @[
            @"silent hill", @"slus-00707", @"sles-01514", @"slpm-86192",
            @"armored core", @"king's field", @"kings field", @"tenchu",
            @"mega man legends", @"rockman dash", @"echo night",
            @"nightmare creatures", @"jumping flash",
        ];
        kL2R2CameraTokens = @[
            @"spyro",
            @"scus-94228", @"scus-94425", @"scus-94467",
            @"sces-01438", @"sces-02104", @"sces-02835",
            @"scps-10085", @"scps-10128",
            @"medievil", @"tomb raider", @"croc", @"gex",
            @"soul reaver", @"legacy of kain", @"xenogears", @"vagrant story",
            @"breath of fire", @"chrono cross", @"dragon quest", @"dragon warrior",
            @"final fantasy", @"dino crisis", @"syphon filter", @"musashi",
            @"alundra 2", @"threads of fate", @"dewprism", @"grandia",
            @"wild arms", @"legend of dragoon", @"legaia", @"digimon world",
            @"harry potter", @"toy story 2", @"bugs bunny", @"donald duck",
            @"rayman 2", @"jersey devil", @"40 winks", @"frogger", @"rascal",
            @"crash bandicoot", @"crash bash", @"metal gear solid",
            @"resident evil", @"biohazard", @"parasite eve", @"klonoa",
        ];
    });

    if (RBBMContainsAnyToken(combined, kNativeRightStickTokens)) return RBBMRightStickNative;
    if (RBBMContainsAnyToken(combined, kL1R1CameraTokens))       return RBBMRightStickL1R1;
    if (RBBMContainsAnyToken(combined, kL2R2CameraTokens))       return RBBMRightStickL2R2;
    return RBBMRightStickAuto;
}

static NeoBeetleMetalGraphicsConfig ParseGraphicsConfig(NSDictionary* dict) {
    NeoBeetleMetalGraphicsConfig c{};
    c.struct_size = sizeof(c);
    auto u32 = [&](NSString* k, uint32_t def) -> uint32_t {
        id v = dict[k];
        return [v isKindOfClass:NSNumber.class] ? [v unsignedIntValue] : def;
    };
    auto u8 = [&](NSString* k, uint8_t def) -> uint8_t {
        id v = dict[k];
        return [v isKindOfClass:NSNumber.class] ? ([v boolValue] ? 1 : 0) : def;
    };
    auto flt = [&](NSString* k, float def) -> float {
        id v = dict[k];
        return [v isKindOfClass:NSNumber.class] ? [v floatValue] : def;
    };

    c.renderer_mode          = u32(@"rendererMode", NEO_PS1_RENDERER_METAL);
    c.resolution_scale_x100  = u32(@"resolutionScaleX100", 400);
    c.dither_mode            = u32(@"ditherMode", NEO_PS1_DITHER_NATIVE);
    c.deinterlace_mode       = u32(@"deinterlaceMode", 0);
    c.crop_overscan          = u32(@"cropOverscan", 2);
    c.aspect_mode            = u32(@"aspectMode", NEO_PS1_ASPECT_AUTO_4_3);
    c.widescreen_hack        = u8(@"widescreenHack", 0);
    c.mdec_yuv_filter        = u8(@"mdecYuvFilter", 1);
    c.adaptive_smoothing     = u8(@"adaptiveSmoothing", 0);
    c.memoryless_depth       = u8(@"memorylessDepth", 1);

    c.pgxp_mode              = u32(@"pgxpMode", NEO_PS1_PGXP_MEMORY);
    c.pgxp_vertex_cache      = u8(@"pgxpVertexCache", 0);
    c.pgxp_perspective_tex   = u8(@"pgxpPerspectiveTex", 1);
    c.pgxp_depth_buffer      = u8(@"pgxpDepthBuffer", 0);
    c.async_pso              = u8(@"asyncPso", 1);

    c.texture_filter         = u32(@"textureFilter", NEO_PS1_TEXFILTER_NEAREST);
    c.post_filter            = u32(@"postFilter", NEO_PS1_POST_NONE);
    c.sharpness              = flt(@"sharpness", 0.25f);

    c.smaa_preset            = u32(@"smaaPreset", NEO_PS1_SMAA_OFF);
    c.smaa_pixel_art_preserve= u8(@"smaaPixelArtPreserve", 1);
    c.smaa_adaptive_threshold= u8(@"smaaAdaptiveThreshold", 1);
    c.smaa_linear_space      = u8(@"smaaLinearSpace", 0);
    c.smaa_edge_threshold    = flt(@"smaaEdgeThreshold", 0.10f);

    c.metalfx_spatial        = u8(@"metalfxSpatial", 0);
    c.frame_interp_mode      = (uint8_t)u32(@"frameInterpMode", NEO_PS1_FI_OFF);
    c.frame_interp_target_hz = (uint8_t)u32(@"frameInterpTargetHz", 120);
    c.hdr_enabled            = u8(@"hdrEnabled", 0);
    c.hdr_peak_nits          = flt(@"hdrPeakNits", 1000.0f);
    c.hdr_paper_white_nits   = flt(@"hdrPaperWhiteNits", 200.0f);

    c.saturation             = flt(@"saturation", 1.0f);
    c.brightness             = flt(@"brightness", 0.0f);
    c.contrast               = flt(@"contrast", 1.0f);
    c.vibrance               = flt(@"vibrance", 0.0f);
    c.exposure               = flt(@"exposure", 0.0f);
    c.gamma                  = flt(@"gamma", 1.0f);
    c.color_temperature      = flt(@"colorTemperature", 0.0f);
    c.bloom_intensity        = flt(@"bloomIntensity", 0.0f);
    c.bloom_radius           = flt(@"bloomRadius", 1.5f);
    c.vignette_intensity     = flt(@"vignetteIntensity", 0.0f);
    c.vignette_radius        = flt(@"vignetteRadius", 0.75f);
    c.shadow_lift            = flt(@"shadowLift", 0.0f);
    c.highlight_rolloff      = flt(@"highlightRolloff", 0.0f);

    c.hd_textures_enabled    = u8(@"hdTexturesEnabled", 1);
    c.hd_dump_enabled        = u8(@"hdDumpEnabled", 0);
    c.hd_dump_pages          = u8(@"hdDumpPages", 0);
    c.hd_replace_pages       = u8(@"hdReplacePages", 0);
    c.hd_ram_budget_mb       = u32(@"hdRamBudgetMb", 512);
    c.hd_vram_budget_mb      = u32(@"hdVramBudgetMb", 512);

    c.cpu_overclock_pct      = u32(@"cpuOverclockPct", 100);
    c.cd_speedup             = u32(@"cdSpeedup", 1);
    c.gte_overclock          = u8(@"gteOverclock", 0);
    c.skip_bios              = u8(@"skipBios", 0);
    c.fast_pal               = u8(@"fastPal", 0);
    c.enable_memcard1        = u8(@"enableMemcard1", 0);
    c.multitap_p1            = u8(@"multitapP1", 0);
    c.multitap_p2            = u8(@"multitapP2", 0);
    c.show_hud               = u8(@"showHud", 1);
    c.left_stick_to_dpad     = (uint8_t)std::min<uint32_t>(u32(@"leftStickToDpad", 0), 2u);
    return c;
}

// ============================================================================
// PlayStation DualShock Touch Overlay
// ============================================================================

@interface RBBeetleMetalOverlayView : UIView
@property(nonatomic, copy) void (^onButtonMaskChanged)(uint32_t mask);
@property(nonatomic, copy) void (^onLeftStickChanged)(float x, float y);
@property(nonatomic, assign) BOOL controlsHidden;
- (CGFloat)portraitDeckTopYForBounds:(CGRect)bounds safeArea:(UIEdgeInsets)safe;
- (void)releaseAllTouches;
@end

@implementation RBBeetleMetalOverlayView {
    NSMutableArray<UIView*>* _controlViews;
    NSMutableDictionary<NSValue*, NSNumber*>* _buttonMasks;
    UIView* _stickBase;
    UIView* _stickThumb;
    UITouch* _stickTouch;
    uint32_t _touchButtons;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.backgroundColor = [UIColor clearColor];
    self.multipleTouchEnabled = YES;
    _controlViews = [NSMutableArray array];
    _buttonMasks = [NSMutableDictionary dictionary];

    _stickBase = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 106, 106)];
    _stickBase.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.12];
    _stickBase.layer.cornerRadius = 53;
    _stickBase.layer.borderWidth = 1.5;
    _stickBase.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.28].CGColor;
    _stickBase.userInteractionEnabled = NO;
    _stickThumb = [[UIView alloc] initWithFrame:CGRectMake(31, 31, 44, 44)];
    _stickThumb.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.32];
    _stickThumb.layer.cornerRadius = 22;
    [_stickBase addSubview:_stickThumb];
    [self addSubview:_stickBase];
    [_controlViews addObject:_stickBase];

    auto addPad = ^(NSString* title, uint32_t bit, CGFloat radius) {
        UILabel* lbl = [[UILabel alloc] initWithFrame:CGRectZero];
        lbl.text = title;
        lbl.textAlignment = NSTextAlignmentCenter;
        lbl.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.88];
        lbl.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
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

    addPad(@"✕", NEO_PS1_BTN_CROSS, 24);
    addPad(@"○", NEO_PS1_BTN_CIRCLE, 24);
    addPad(@"△", NEO_PS1_BTN_TRIANGLE, 24);
    addPad(@"□", NEO_PS1_BTN_SQUARE, 24);
    addPad(@"▲", NEO_PS1_BTN_UP, 14);
    addPad(@"▼", NEO_PS1_BTN_DOWN, 14);
    addPad(@"◀", NEO_PS1_BTN_LEFT, 14);
    addPad(@"▶", NEO_PS1_BTN_RIGHT, 14);
    addPad(@"L1", NEO_PS1_BTN_L1, 14);
    addPad(@"R1", NEO_PS1_BTN_R1, 14);
    addPad(@"L2", NEO_PS1_BTN_L2, 12);
    addPad(@"R2", NEO_PS1_BTN_R2, 12);
    addPad(@"SEL", NEO_PS1_BTN_SELECT, 11);
    addPad(@"STA", NEO_PS1_BTN_START, 11);
    return self;
}

- (void)setControlsHidden:(BOOL)controlsHidden {
    _controlsHidden = controlsHidden;
    for (UIView* v in _controlViews) v.hidden = controlsHidden;
    if (controlsHidden) {
        [self releaseAllTouches];
    }
}

- (CGFloat)portraitDeckTopYForBounds:(CGRect)bounds safeArea:(UIEdgeInsets)safe {
    const CGFloat ssY = bounds.size.height - safe.bottom - 28.0;
    const CGFloat deckCy = ssY - 68.0;
    return deckCy - 94.0;
}

- (UIView*)viewForBit:(uint32_t)bit {
    for (NSValue* key in _buttonMasks) {
        if (_buttonMasks[key].unsignedIntValue == bit) return (UIView*)key.nonretainedObjectValue;
    }
    return nil;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    const UIEdgeInsets safe = self.safeAreaInsets;
    const CGFloat w = self.bounds.size.width;
    const CGFloat h = self.bounds.size.height;
    const BOOL landscape = (w > h);

    if (landscape) {
        const CGFloat baseY = h - safe.bottom - 156.0;
        const CGFloat leftX = safe.left + 20.0;
        const CGFloat rightX = w - safe.right - 20.0;

        _stickBase.frame = CGRectMake(leftX, baseY, 106.0, 106.0);
        _stickBase.layer.cornerRadius = 53.0;
        _stickThumb.bounds = CGRectMake(0.0, 0.0, 44.0, 44.0);
        _stickThumb.layer.cornerRadius = 22.0;
        if (!_stickTouch) _stickThumb.center = CGPointMake(53.0, 53.0);

        const CGFloat dpCx = leftX + 156.0;
        const CGFloat dpCy = baseY + 72.0;
        UIView* dpUp = [self viewForBit:NEO_PS1_BTN_UP];
        UIView* dpDown = [self viewForBit:NEO_PS1_BTN_DOWN];
        UIView* dpLeft = [self viewForBit:NEO_PS1_BTN_LEFT];
        UIView* dpRight = [self viewForBit:NEO_PS1_BTN_RIGHT];
        dpUp.frame    = CGRectMake(dpCx - 16.0, dpCy - 46.0, 32.0, 32.0);
        dpDown.frame  = CGRectMake(dpCx - 16.0, dpCy + 14.0, 32.0, 32.0);
        dpLeft.frame  = CGRectMake(dpCx - 46.0, dpCy - 16.0, 32.0, 32.0);
        dpRight.frame = CGRectMake(dpCx + 14.0, dpCy - 16.0, 32.0, 32.0);
        dpUp.layer.cornerRadius = dpDown.layer.cornerRadius =
            dpLeft.layer.cornerRadius = dpRight.layer.cornerRadius = 14.0;

        const CGFloat abCx = rightX - 64.0;
        const CGFloat abCy = baseY + 53.0;
        UIView* btnCircle = [self viewForBit:NEO_PS1_BTN_CIRCLE];
        UIView* btnCross = [self viewForBit:NEO_PS1_BTN_CROSS];
        UIView* btnTriangle = [self viewForBit:NEO_PS1_BTN_TRIANGLE];
        UIView* btnSquare = [self viewForBit:NEO_PS1_BTN_SQUARE];
        btnCircle.frame   = CGRectMake(abCx + 24.0, abCy - 24.0, 48.0, 48.0);
        btnCross.frame    = CGRectMake(abCx - 24.0, abCy + 24.0, 48.0, 48.0);
        btnTriangle.frame = CGRectMake(abCx - 24.0, abCy - 72.0, 48.0, 48.0);
        btnSquare.frame   = CGRectMake(abCx - 72.0, abCy - 24.0, 48.0, 48.0);
        btnCircle.layer.cornerRadius = btnCross.layer.cornerRadius =
            btnTriangle.layer.cornerRadius = btnSquare.layer.cornerRadius = 24.0;

        const CGFloat shY = safe.top + 64.0;
        [self viewForBit:NEO_PS1_BTN_L1].frame = CGRectMake(leftX, shY, 64.0, 32.0);
        [self viewForBit:NEO_PS1_BTN_L2].frame = CGRectMake(leftX + 72.0, shY, 48.0, 28.0);
        [self viewForBit:NEO_PS1_BTN_R1].frame = CGRectMake(rightX - 64.0, shY, 64.0, 32.0);
        [self viewForBit:NEO_PS1_BTN_R2].frame = CGRectMake(rightX - 120.0, shY, 48.0, 28.0);

        const CGFloat ssY = h - safe.bottom - 34.0;
        [self viewForBit:NEO_PS1_BTN_SELECT].frame = CGRectMake(w * 0.5 - 64.0, ssY, 54.0, 24.0);
        [self viewForBit:NEO_PS1_BTN_START].frame  = CGRectMake(w * 0.5 + 10.0, ssY, 54.0, 24.0);
    } else {
        // Ergonomic portrait handheld deck anchored below the PS1 screen (zero game overlap)
        const CGFloat leftX = safe.left + 14.0;
        const CGFloat rightX = w - safe.right - 14.0;
        const CGFloat ssY = h - safe.bottom - 28.0;
        const CGFloat deckCy = ssY - 68.0;
        const CGFloat shY = [self portraitDeckTopYForBounds:self.bounds safeArea:safe];

        // Primary PS1 D-Pad on outer left
        const CGFloat dpSize = 30.0;
        const CGFloat dpHalf = dpSize * 0.5;
        const CGFloat dpStep = 29.0;
        const CGFloat dpCx = leftX + 44.0;
        const CGFloat dpCy = deckCy;
        UIView* dpUp = [self viewForBit:NEO_PS1_BTN_UP];
        UIView* dpDown = [self viewForBit:NEO_PS1_BTN_DOWN];
        UIView* dpLeft = [self viewForBit:NEO_PS1_BTN_LEFT];
        UIView* dpRight = [self viewForBit:NEO_PS1_BTN_RIGHT];
        dpUp.frame    = CGRectMake(dpCx - dpHalf, dpCy - dpHalf - dpStep, dpSize, dpSize);
        dpDown.frame  = CGRectMake(dpCx - dpHalf, dpCy - dpHalf + dpStep, dpSize, dpSize);
        dpLeft.frame  = CGRectMake(dpCx - dpHalf - dpStep, dpCy - dpHalf, dpSize, dpSize);
        dpRight.frame = CGRectMake(dpCx - dpHalf + dpStep, dpCy - dpHalf, dpSize, dpSize);
        dpUp.layer.cornerRadius = dpDown.layer.cornerRadius =
            dpLeft.layer.cornerRadius = dpRight.layer.cornerRadius = 12.0;

        // Left Analog Stick directly beside D-Pad with clear gap before face buttons
        const CGFloat stickSize = 84.0;
        const CGFloat stickHalf = stickSize * 0.5;
        _stickBase.frame = CGRectMake(leftX + 98.0, deckCy - stickHalf, stickSize, stickSize);
        _stickBase.layer.cornerRadius = stickHalf;
        _stickThumb.bounds = CGRectMake(0.0, 0.0, 36.0, 36.0);
        _stickThumb.layer.cornerRadius = 18.0;
        if (!_stickTouch) _stickThumb.center = CGPointMake(stickHalf, stickHalf);

        // PlayStation face diamond on right
        const CGFloat abSize = 40.0;
        const CGFloat abHalf = abSize * 0.5;
        const CGFloat abStep = 38.0;
        const CGFloat abCx = rightX - 58.0;
        const CGFloat abCy = deckCy;
        UIView* btnCircle = [self viewForBit:NEO_PS1_BTN_CIRCLE];
        UIView* btnCross = [self viewForBit:NEO_PS1_BTN_CROSS];
        UIView* btnTriangle = [self viewForBit:NEO_PS1_BTN_TRIANGLE];
        UIView* btnSquare = [self viewForBit:NEO_PS1_BTN_SQUARE];
        btnCircle.frame   = CGRectMake(abCx + abStep - abHalf, abCy - abHalf, abSize, abSize);
        btnCross.frame    = CGRectMake(abCx - abHalf, abCy + abStep - abHalf, abSize, abSize);
        btnTriangle.frame = CGRectMake(abCx - abHalf, abCy - abStep - abHalf, abSize, abSize);
        btnSquare.frame   = CGRectMake(abCx - abStep - abHalf, abCy - abHalf, abSize, abSize);
        btnCircle.layer.cornerRadius = btnCross.layer.cornerRadius =
            btnTriangle.layer.cornerRadius = btnSquare.layer.cornerRadius = abHalf;

        // Shoulders directly above the portrait control deck (below the PS1 game viewport)
        [self viewForBit:NEO_PS1_BTN_L1].frame = CGRectMake(leftX, shY, 60.0, 28.0);
        [self viewForBit:NEO_PS1_BTN_L2].frame = CGRectMake(leftX + 66.0, shY + 1.0, 46.0, 26.0);
        [self viewForBit:NEO_PS1_BTN_R1].frame = CGRectMake(rightX - 60.0, shY, 60.0, 28.0);
        [self viewForBit:NEO_PS1_BTN_R2].frame = CGRectMake(rightX - 112.0, shY + 1.0, 46.0, 26.0);

        [self viewForBit:NEO_PS1_BTN_SELECT].frame = CGRectMake(w * 0.5 - 60.0, ssY, 54.0, 24.0);
        [self viewForBit:NEO_PS1_BTN_START].frame  = CGRectMake(w * 0.5 + 6.0, ssY, 54.0, 24.0);
    }
}

- (UIView*)hitTest:(CGPoint)point withEvent:(UIEvent*)event {
    if (self.controlsHidden) return nil;
    if (CGRectContainsPoint(CGRectInset(_stickBase.frame, -14, -14), point)) return self;
    for (NSValue* key in _buttonMasks) {
        UIView* v = (UIView*)key.nonretainedObjectValue;
        if (!v.hidden && CGRectContainsPoint(CGRectInset(v.frame, -8, -8), point)) return self;
    }
    return nil;
}

- (void)releaseAllTouches {
    _stickTouch = nil;
    const CGFloat stickHalf = _stickBase.bounds.size.width * 0.5;
    _stickThumb.center = CGPointMake(stickHalf > 0.0 ? stickHalf : 53.0, stickHalf > 0.0 ? stickHalf : 53.0);
    if (_touchButtons != 0) {
        _touchButtons = 0;
        if (self.onButtonMaskChanged) self.onButtonMaskChanged(0);
    }
    if (self.onLeftStickChanged) self.onLeftStickChanged(0.0f, 0.0f);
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
            CGFloat dx = pt.x - c.x, dy = pt.y - c.y;
            const CGFloat dist = std::hypot(dx, dy);
            if (dist > stickRadius) { dx *= (stickRadius / dist); dy *= (stickRadius / dist); }
            _stickThumb.center = CGPointMake(stickHalf + dx, stickHalf + dy);
            if (self.onLeftStickChanged) self.onLeftStickChanged(float(dx / stickRadius), float(dy / stickRadius));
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
        if (self.onLeftStickChanged) self.onLeftStickChanged(0.0f, 0.0f);
    }
    if (mask != _touchButtons) {
        _touchButtons = mask;
        if (self.onButtonMaskChanged) self.onButtonMaskChanged(mask);
    }
}

- (void)touchesBegan:(NSSet<UITouch*>*)t withEvent:(UIEvent*)e { [self recomputeTouches:e.allTouches]; }
- (void)touchesMoved:(NSSet<UITouch*>*)t withEvent:(UIEvent*)e { [self recomputeTouches:e.allTouches]; }
- (void)touchesEnded:(NSSet<UITouch*>*)t withEvent:(UIEvent*)e { [self recomputeTouches:e.allTouches]; }
- (void)touchesCancelled:(NSSet<UITouch*>*)t withEvent:(UIEvent*)e { [self recomputeTouches:e.allTouches]; }

@end

// ============================================================================
// Controller-Friendly Native In-Game Pause Menu (Beetle PSX Metal)
// ============================================================================

@interface RBBeetleMetalMenuRow : NSObject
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

@implementation RBBeetleMetalMenuRow
+ (instancetype)rowWithTitle:(NSString*)title
                      detail:(nullable NSString*)detail
                 destructive:(BOOL)destructive
                     handler:(void (^)(void))handler {
    RBBeetleMetalMenuRow* r = [[RBBeetleMetalMenuRow alloc] init];
    r.title = title;
    r.detail = detail;
    r.destructive = destructive;
    r.handler = handler;
    return r;
}
@end

static inline NSString* BMLoc(NSString* _Nullable localeTag, NSString* fr, NSString* en) {
    return BeetleMetalLocalized(localeTag, fr, en);
}

@interface RBBeetleMetalMenuViewController : UITableViewController
@property(nonatomic, copy) NSArray<NSDictionary*>* sections;
@property(nonatomic, copy, nullable) NSString* localeTag;
@property(nonatomic, copy, nullable) void (^onWillAppear)(void);
@property(nonatomic, copy) void (^onResume)(void);
@property(nonatomic, copy) void (^onQuit)(void);
- (void)moveSelectionBy:(NSInteger)delta;
- (void)activateSelection;
@end

@implementation RBBeetleMetalMenuViewController {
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
        self.title = @"Beetle PSX Metal";
    }
    if (self.navigationController == nil || self.navigationController.viewControllers.count <= 1) {
        self.navigationItem.leftBarButtonItem =
            [[UIBarButtonItem alloc] initWithTitle:BMLoc(self.localeTag, @"Quitter", @"Quit")
                                             style:UIBarButtonItemStylePlain
                                            target:self
                                            action:@selector(quitTapped)];
        self.navigationItem.leftBarButtonItem.tintColor = UIColor.systemRedColor;
    }
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:BMLoc(self.localeTag, @"Reprendre", @"Resume")
                                         style:UIBarButtonItemStyleDone
                                        target:self
                                        action:@selector(resumeTapped)];
    self.tableView.backgroundColor = [UIColor colorWithRed:0.08 green:0.08 blue:0.10 alpha:1.0];
    self.tableView.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.12];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (self.onWillAppear) self.onWillAppear();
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
    return (NSInteger)self.sections.count;
}

- (NSInteger)tableView:(UITableView*)tableView numberOfRowsInSection:(NSInteger)section {
    NSArray* rows = self.sections[(NSUInteger)section][@"rows"];
    return (NSInteger)rows.count;
}

- (NSString*)tableView:(UITableView*)tableView titleForHeaderInSection:(NSInteger)section {
    return self.sections[(NSUInteger)section][@"title"];
}

- (UITableViewCell*)tableView:(UITableView*)tableView cellForRowAtIndexPath:(NSIndexPath*)indexPath {
    static NSString* const kCellId = @"BMMenuCell";
    UITableViewCell* cell = [tableView dequeueReusableCellWithIdentifier:kCellId];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:kCellId];
        cell.backgroundColor = [UIColor colorWithRed:0.14 green:0.14 blue:0.17 alpha:1.0];
        UIView* selBg = [[UIView alloc] init];
        selBg.backgroundColor = [UIColor colorWithRed:0.25 green:0.45 blue:0.85 alpha:0.35];
        cell.selectedBackgroundView = selBg;
    }
    NSArray<RBBeetleMetalMenuRow*>* rows = self.sections[(NSUInteger)indexPath.section][@"rows"];
    RBBeetleMetalMenuRow* row = rows[(NSUInteger)indexPath.row];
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
    cell.accessoryType = (row.checked && !row.disabled) ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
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
    NSArray<RBBeetleMetalMenuRow*>* rows = self.sections[(NSUInteger)indexPath.section][@"rows"];
    return !rows[(NSUInteger)indexPath.row].disabled;
}

- (void)tableView:(UITableView*)tableView didSelectRowAtIndexPath:(NSIndexPath*)indexPath {
    _selectedPath = indexPath;
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSArray<RBBeetleMetalMenuRow*>* rows = self.sections[(NSUInteger)indexPath.section][@"rows"];
    RBBeetleMetalMenuRow* row = rows[(NSUInteger)indexPath.row];
    if (row.disabled) return;
    if (row.handler) row.handler();
}

- (BOOL)shouldAutorotate {
    return YES;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    const UIInterfaceOrientationMask session = BeetleMetalOrientationGameMask();
    return (session != 0) ? session : UIInterfaceOrientationMaskAllButUpsideDown;
}

@end

@interface RBBeetleMetalMenuNavigationController : UINavigationController
@end

@implementation RBBeetleMetalMenuNavigationController

- (BOOL)shouldAutorotate {
    return YES;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    const UIInterfaceOrientationMask session = BeetleMetalOrientationGameMask();
    return (session != 0) ? session : UIInterfaceOrientationMaskAllButUpsideDown;
}

@end

// ============================================================================
// Full-Screen PlayStation Metal Session ViewController
// ============================================================================

@interface RBBeetleMetalSessionViewController : UIViewController <UIAdaptivePresentationControllerDelegate>
@property(nonatomic, assign) const NeoBeetleMetalAPI* api;
@property(nonatomic, assign) NeoBeetleMetalInstance* instance;
@property(nonatomic, copy) NSString* romPath;
@property(nonatomic, copy) NSString* savesDir;
@property(nonatomic, copy, nullable) NSString* libretroSavesDir;
@property(nonatomic, copy, nullable) NSString* libretroConfigDir;
@property(nonatomic, copy) NSString* statesDir;
@property(nonatomic, copy) NSString* cheatsDir;
@property(nonatomic, copy, nullable) NSString* skinsDir;
@property(nonatomic, copy, nullable) NSString* frontendDir;
@property(nonatomic, copy, nullable) NSString* gameKey;
@property(nonatomic, copy) NSString* gameStem;
@property(nonatomic, copy, nullable) NSString* gameTitle;
@property(nonatomic, copy, nullable) NSString* uiLocale;
@property(nonatomic, copy, nullable) NSString* raGameHash;
@property(nonatomic, strong, nullable) NSDictionary* achievementConfiguration;
@property(nonatomic, assign) NeoBeetleMetalGraphicsConfig graphicsConfig;
@property(nonatomic, assign) uint32_t port1ControllerMode;
@property(nonatomic, assign) uint32_t port2ControllerMode;
@property(nonatomic, assign) uint32_t rightStickCameraMode;
@property(nonatomic, assign) BOOL rumbleEnabled;
@property(nonatomic, copy, nullable) void (^onGraphicsConfigChanged)(NSDictionary<NSString*, id>* payload);
@property(nonatomic, copy, nullable) void (^onControllerConfigChanged)(NSDictionary<NSString*, id>* payload);
@property(nonatomic, copy) void (^onSessionEnded)(void);
- (UIInterfaceOrientationMask)sessionOrientationMask;
- (void)restoreOrientationWithPresenter:(nullable UIViewController*)presenter;
- (void)refreshAutoRightStickProfileFromDisc;
- (void)applyLiveGraphicsConfig:(NeoBeetleMetalGraphicsConfig)cfg;
- (void)applyLiveGraphicsConfig:(NeoBeetleMetalGraphicsConfig)cfg persist:(BOOL)persist resolutionExplicit:(BOOL)resExplicit;
- (void)applyRumbleEnabled:(BOOL)enabled persist:(BOOL)persist;
- (void)loadAndApplyCheats;
- (void)startAchievementsIfConfigured;
- (void)openQuickMenu;
- (void)closeQuickMenuAndResume;
- (void)pushInputForPort:(uint32_t)port;
- (void)reloadMenuData;
- (NSArray<NSDictionary*>*)buildSlangPageSections;
- (void)pushSlangCategoryPage:(NSString*)category;
- (void)stopAndDismiss;
@end

@implementation RBBeetleMetalSessionViewController {
    UIView* _renderView;
    RBBeetleMetalOverlayView* _overlay;
    BeetleMetalSkinOverlay* _skinOverlay;
    BeetleMetalAchievements* _achievements;
    BeetleMetalCheats* _cheatManager;
    BeetleMetalSlangHost* _slangHost;
    RBTranslationSessionHandle* _translationSession;
    UIButton* _menuButton;
    RBPerformanceHudView* _perfOverlay;
    RBGpuDvfsEstimator* _gpuDvfsEstimator;
    UILabel* _toastLabel;
    NSTimer* _hudTimer;
    CADisplayLink* _proMotionLink;
    double _observedDisplayHz;
    UINavigationController* _menuNav;
    __weak RBBeetleMetalMenuViewController* _menuVC;
    BOOL _menuOpen;
    BOOL _appBackgroundPaused;
    BOOL _closing;
    BOOL _skinOverlayLoaded;
    BOOL _skinScopeGame;
    BOOL _shaderScopeGame;
    BOOL _pendingHdReloadOnMenuReturn;
    BOOL _orientationRestored;
    BOOL _applyingOverlayLayout;
    BOOL _hasEnabledCheats;
    std::atomic<bool> _hdTexturesEnabledAtomic;
    BOOL _menuChordHeld;
    uint32_t _lastSurfacePxW;
    uint32_t _lastSurfacePxH;
    uint32_t _autoRightStickProfile;
    uint32_t _touchButtons;
    uint32_t _padButtons[8];
    float _touchLx, _touchLy, _touchRx, _touchRy;
    float _padLx[8], _padLy[8], _padRx[8], _padRy[8];
    uint32_t _suppressedButtons[8];
    NSMutableArray<id>* _assignedPads; // NSNull for free slot, GCController for assigned port 0..7
    NSMapTable<GCController*, id>* _savedHandlers;
    CHHapticEngine* _hapticEngine;
    uint64_t _liveTelemetryGen;
    NSUInteger _liveTelemetryTick;
    NSString* _discSerial;
    NSString* _discTitle;
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures { return UIRectEdgeAll; }
- (BOOL)shouldAutorotate { return YES; }

- (nullable BeetleMetalSkinOverlay*)ensureSkinOverlayLoaded {
    if (!_skinOverlayLoaded) {
        _skinOverlayLoaded = YES;
        BeetleMetalSkinOverlay* skin = [[BeetleMetalSkinOverlay alloc] initWithSkinsDir:self.skinsDir
                                                                            frontendDir:self.frontendDir
                                                                                gameKey:self.gameKey];
        skin.hapticsEnabled = self.rumbleEnabled;
        _skinOverlay = skin;
        _skinScopeGame = [skin hasGameSpecificSkinSelection];
    }
    return _skinOverlay;
}

- (UIInterfaceOrientationMask)sessionOrientationMask {
    if (_closing) return UIInterfaceOrientationMaskLandscape;
    // Physical controller hides touch/skin overlays -> rotate freely with the device.
    if (GCController.controllers.count > 0) return UIInterfaceOrientationMaskAllButUpsideDown;
    BeetleMetalSkinOverlay* skin = [self ensureSkinOverlayLoaded];
    if (skin != nil && skin.hasSkin) return skin.supportedOrientationMask;
    return UIInterfaceOrientationMaskAllButUpsideDown;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return [self sessionOrientationMask];
}

- (void)syncSessionOrientation {
    if (_closing || self.presentingViewController == nil || self.isBeingDismissed) return;
    const UIInterfaceOrientationMask mask = [self sessionOrientationMask];
    if (BeetleMetalOrientationGameMask() == mask) return;
    BeetleMetalOrientationSetGameMask(mask);
    if (@available(iOS 16.0, *)) {
        [self setNeedsUpdateOfSupportedInterfaceOrientations];
        UIViewController* root = self.view.window.rootViewController;
        if (root != nil && root != self) {
            [root setNeedsUpdateOfSupportedInterfaceOrientations];
        }
    }
}

- (void)restoreOrientationWithPresenter:(nullable UIViewController*)presenter {
    if (_orientationRestored) return;
    _orientationRestored = YES;
    BeetleMetalRestoreAppOrientations(presenter);
}

- (void)refreshAutoRightStickProfileFromDisc {
    NSString* discSerial = nil;
    NSString* discTitle = nil;
    if (self.api && self.instance &&
        self.api->size >= offsetof(NeoBeetleMetalAPI, get_disc_info) + sizeof(self.api->get_disc_info) &&
        self.api->get_disc_info) {
        char serialBuf[64] = {0};
        char titleBuf[256] = {0};
        const int discRc = self.api->get_disc_info(self.instance, serialBuf, sizeof(serialBuf),
                                                   titleBuf, sizeof(titleBuf), nullptr);
        if (discRc >= 0) {
            if (serialBuf[0] != '\0' && std::strcmp(serialBuf, "unknown") != 0) {
                discSerial = [NSString stringWithUTF8String:serialBuf];
            }
            if (titleBuf[0] != '\0') {
                discTitle = [NSString stringWithUTF8String:titleBuf];
            }
        }
    }
    if (discSerial.length > 0) {
        _discSerial = [discSerial copy];
        [_cheatManager updateDiscSerial:_discSerial];
    }
    if (discTitle.length > 0) _discTitle = [discTitle copy];
    _autoRightStickProfile = RBBMResolveAutoRightStickProfile(
        self.gameTitle, self.gameStem, self.romPath.lastPathComponent, discSerial, discTitle);
    NSString* backendName = @"metal3";
    if (self.api && self.api->core_version) {
        const char* cv = self.api->core_version();
        if (cv && std::strstr(cv, "Metal 4") != nullptr) {
            backendName = @"metal4";
        }
    }
    if (_liveTelemetryGen == 0) {
        _liveTelemetryGen = RBLiveTelemetryBeginSession(
            @"beetle_metal",
            backendName,
            discSerial.length ? discSerial : [self translationGameId],
            discTitle.length ? discTitle : [self translationGameTitle],
            @"PS1/BeetleMetal/livedebug-telemetry.jsonl",
            @"effective_scale,vram,duplicates,pad_err,pso,gpu_ms,cpu_ms");
    } else {
        RBLiveTelemetryUpdateContext(
            _liveTelemetryGen,
            backendName,
            discSerial.length ? discSerial : [self translationGameId],
            discTitle.length ? discTitle : [self translationGameTitle],
            @"effective_scale,vram,duplicates,pad_err,pso,gpu_ms,cpu_ms");
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    _autoRightStickProfile = RBBMResolveAutoRightStickProfile(
        self.gameTitle, self.gameStem, self.romPath.lastPathComponent, nil, nil);

    void* rvPtr = self.api->create_render_view(self.instance,
                                               (float)self.view.bounds.size.width,
                                               (float)self.view.bounds.size.height);
    _renderView = (__bridge UIView*)rvPtr;
    if (_renderView) {
        _renderView.frame = self.view.bounds;
        _renderView.autoresizingMask = UIViewAutoresizingNone;
        _renderView.userInteractionEnabled = NO;
        [self.view addSubview:_renderView];
    }

    _overlay = [[RBBeetleMetalOverlayView alloc] initWithFrame:self.view.bounds];
    _overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    __weak __typeof__(self) weakSelf = self;
    _overlay.onButtonMaskChanged = ^(uint32_t mask) {
        __typeof__(self) s = weakSelf;
        if (s) { s->_touchButtons = mask; [s pushInput]; }
    };
    _overlay.onLeftStickChanged = ^(float x, float y) {
        __typeof__(self) s = weakSelf;
        if (s) { s->_touchLx = x; s->_touchLy = y; [s pushInput]; }
    };
    [self.view addSubview:_overlay];

    // Custom PlayStation controller skin (.deltaskin / .manicskin) from shared RewindBox Skins library
    // Always attach the overlay so skins chosen in-game activate immediately without relaunching.
    BeetleMetalSkinOverlay* skin = [self ensureSkinOverlayLoaded];
    if (skin != nil) {
        _skinOverlay = skin;
        _skinOverlay.frame = self.view.bounds;
        _skinOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _skinOverlay.onButtonMaskChanged = ^(uint32_t mask) {
            __typeof__(self) s = weakSelf;
            if (s) { s->_touchButtons = mask; [s pushInput]; }
        };
        _skinOverlay.onLeftStickChanged = ^(float x, float y) {
            __typeof__(self) s = weakSelf;
            if (s) { s->_touchLx = x; s->_touchLy = y; [s pushInput]; }
        };
        _skinOverlay.onRightStickChanged = ^(float x, float y) {
            __typeof__(self) s = weakSelf;
            if (s) { s->_touchRx = x; s->_touchRy = y; [s pushInput]; }
        };
        _skinOverlay.onMenuAction = ^{
            __typeof__(self) s = weakSelf;
            if (s) [s openQuickMenu];
        };
        _skinOverlay.onQuickSaveAction = ^{
            __typeof__(self) s = weakSelf;
            if (s) [s performQuickSaveSlot1];
        };
        _skinOverlay.onQuickLoadAction = ^{
            __typeof__(self) s = weakSelf;
            if (s) [s performQuickLoadSlot1];
        };
        _skinOverlay.onLayoutChanged = ^{
            __typeof__(self) s = weakSelf;
            if (s) [s applyOverlayLayout];
        };
        [self.view addSubview:_skinOverlay];
    }

    // Live Performance HUD (unified RewindBox style via RBPerformanceHudView)
    _perfOverlay = [[RBPerformanceHudView alloc] initWithFrame:CGRectZero];
    _perfOverlay.engineName = @"Beetle Metal";
    _perfOverlay.accessibilityIdentifier = @"beetle-metal-perf-overlay";
    _perfOverlay.hidden = (self.graphicsConfig.show_hud == 0);
    [self.view addSubview:_perfOverlay];
    _gpuDvfsEstimator = [[RBGpuDvfsEstimator alloc] init];

    // Always-visible 44x44 RewindBox standard floating menu button (top-most in z-order!)
    _menuButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _menuButton.translatesAutoresizingMaskIntoConstraints = NO;
    [_menuButton setImage:[UIImage systemImageNamed:@"line.3.horizontal"] forState:UIControlStateNormal];
    _menuButton.tintColor = [UIColor colorWithWhite:1.0 alpha:0.95];
    _menuButton.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
    _menuButton.layer.cornerRadius = 22;
    _menuButton.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.28].CGColor;
    _menuButton.layer.borderWidth = 1;
    _menuButton.accessibilityIdentifier = @"beetle-metal-game-menu";
    _menuButton.accessibilityLabel = @"PlayStation Menu";
    [_menuButton addTarget:self action:@selector(openQuickMenu) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_menuButton];

    [NSLayoutConstraint activateConstraints:@[
        [_menuButton.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:12],
        [_menuButton.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:12],
        [_menuButton.widthAnchor constraintEqualToConstant:44],
        [_menuButton.heightAnchor constraintEqualToConstant:44],
    ]];

    _toastLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _toastLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    _toastLabel.textColor = UIColor.whiteColor;
    _toastLabel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.75];
    _toastLabel.textAlignment = NSTextAlignmentCenter;
    _toastLabel.layer.cornerRadius = 10;
    _toastLabel.layer.masksToBounds = YES;
    _toastLabel.alpha = 0;
    _toastLabel.userInteractionEnabled = NO;
    [self.view addSubview:_toastLabel];

    // Universal on-device real-time game translation (RewindTranslation — Apple Vision + Translation).
    // Captures strictly the isolated Metal _renderView below touch/HUD/translation overlays, with exact
    // normalized outputRect mapping for both full-screen and custom .deltaskin/.manicskin layouts.
    _translationSession = [RBTranslationSessionHandle
        attachWithEngineId:@"beetle_metal"
                    gameId:[self translationGameId]
                 gameTitle:[self translationGameTitle]
                    locale:[self translationLocale]
          overlayContainer:self.view
        renderViewProvider:^UIView* {
            __typeof__(self) s = weakSelf;
            return s ? s->_renderView : nil;
        }
        screenDescriptorsProvider:^NSArray<RBTranslationScreenDescriptor*>* {
            __typeof__(self) s = weakSelf;
            if (!s || !s->_renderView) return @[];
            const CGRect bounds = s.view.bounds;
            const CGRect rvFrame = s->_renderView.frame;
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
                                                    sourceRect:CGRectMake(0.0, 0.0, 1.0, 1.0)
                                                    outputRect:outRect
                                                 rotationSteps:0]
            ];
        }];

    [self setupControllers];
    [self setupHaptics];
    [self updateDisplayRefreshRateForConfig:self.graphicsConfig];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onMemoryWarning)
                                                 name:UIApplicationDidReceiveMemoryWarningNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onAppWillResignActive)
                                                 name:UIApplicationWillResignActiveNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onAppDidBecomeActive)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onAppDidEnterBackground)
                                                 name:UIApplicationDidEnterBackgroundNotification
                                               object:nil];

    _hudTimer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                 target:self
                                               selector:@selector(refreshHud)
                                               userInfo:nil
                                                repeats:YES];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self syncSessionOrientation];
    // Allow an iPhone already held upright (or a portrait-only skin) to rotate immediately.
    if (@available(iOS 16.0, *)) {
        [self setNeedsUpdateOfSupportedInterfaceOrientations];
        UIViewController* root = self.view.window.rootViewController;
        if (root != nil && root != self) {
            [root setNeedsUpdateOfSupportedInterfaceOrientations];
        }
    }
    [self.view setNeedsLayout];
    [self updateDisplayRefreshRateForConfig:self.graphicsConfig];
}

- (void)viewSafeAreaInsetsDidChange {
    [super viewSafeAreaInsetsDidChange];
    [self.view setNeedsLayout];
    [self updateDisplayRefreshRateForConfig:self.graphicsConfig];
}

- (void)viewWillTransitionToSize:(CGSize)size
       withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    [_overlay releaseAllTouches];
    [_skinOverlay releaseAllInputs];
    __weak __typeof__(self) weakSelf = self;
    [coordinator animateAlongsideTransition:nil
                                 completion:^(__unused id<UIViewControllerTransitionCoordinatorContext> ctx) {
                                     __typeof__(self) s = weakSelf;
                                     if (!s) return;
                                     [s.view setNeedsLayout];
                                     [s.view layoutIfNeeded];
                                     [s updateDisplayRefreshRateForConfig:s.graphicsConfig];
                                     [s->_translationSession setNeedsLayoutUpdate];
                                 }];
}

- (void)onAppWillResignActive {
    [_overlay releaseAllTouches];
    [_skinOverlay releaseAllInputs];
    _touchButtons = 0;
    _touchLx = _touchLy = _touchRx = _touchRy = 0.0f;
    [self pushInput];
    if (!_closing && self.api && self.instance) {
        if (self.api->flush_memcards) {
            self.api->flush_memcards(self.instance);
        }
        if (!_menuOpen) {
            _appBackgroundPaused = YES;
            [_achievements setPaused:YES];
            [_translationSession setPaused:YES];
            self.api->set_paused(self.instance, 1);
        }
    }
    if (_proMotionLink) {
        _proMotionLink.paused = YES;
    }
}

- (void)onAppDidEnterBackground {
    if (_closing || !self.api || !self.instance) return;
    __block UIBackgroundTaskIdentifier bgTask = UIBackgroundTaskInvalid;
    bgTask = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"BeetleMetal.BackgroundDrain"
                                                        expirationHandler:^{
        if (bgTask != UIBackgroundTaskInvalid) {
            [UIApplication.sharedApplication endBackgroundTask:bgTask];
            bgTask = UIBackgroundTaskInvalid;
        }
    }];
    _appBackgroundPaused = YES;
    [_achievements setPaused:YES];
    [_translationSession setPaused:YES];
    self.api->set_paused(self.instance, 1);
    if (self.api->flush_memcards) {
        self.api->flush_memcards(self.instance);
    }
    if (_proMotionLink) {
        _proMotionLink.paused = YES;
    }
    if (bgTask != UIBackgroundTaskInvalid) {
        [UIApplication.sharedApplication endBackgroundTask:bgTask];
        bgTask = UIBackgroundTaskInvalid;
    }
}

- (void)onAppDidBecomeActive {
    if (!_closing && _appBackgroundPaused && !_menuOpen && self.api && self.instance) {
        _appBackgroundPaused = NO;
        self.api->set_paused(self.instance, 0);
        [_achievements setPaused:NO];
        [_translationSession setPaused:NO];
    }
    [self updateDisplayRefreshRateForConfig:self.graphicsConfig];
    if (_proMotionLink) {
        _proMotionLink.paused = NO;
    }
}

- (void)applyOverlayLayout {
    if (_applyingOverlayLayout) return;
    _applyingOverlayLayout = YES;
    const BOOL padsConnected = (GCController.controllers.count > 0);
    if (_skinOverlay) {
        _skinOverlay.controlsHidden = padsConnected;
        if (!padsConnected) {
            [_skinOverlay layoutIfNeeded];
        }
    }
    const BOOL skinActive = (_skinOverlay != nil && _skinOverlay.layoutActive);
    _overlay.controlsHidden = (padsConnected || skinActive);
    _menuButton.hidden = (skinActive && _skinOverlay.hasMenuControl);
    if (_renderView) {
        const RBFoldableDisplayLayout fold = RBFoldableLayoutForView(self.view);
        const CGRect bounds = self.view.bounds;
        const UIEdgeInsets safe = fold.safeInsets;
        const BOOL portrait = (bounds.size.height > bounds.size.width);
        CGRect targetFrame = bounds;
        if (skinActive && !CGRectIsNull(_skinOverlay.screenFrame) &&
            _skinOverlay.screenFrame.size.width >= 16.0 &&
            _skinOverlay.screenFrame.size.height >= 16.0) {
            targetFrame = _skinOverlay.screenFrame;
        } else if (fold.divisionAxis == RBFoldableDivisionAxisHorizontal &&
                   fold.primarySegmentRect.size.width >= 64.0 &&
                   fold.primarySegmentRect.size.height >= 64.0) {
            // Clamshell / tabletop fold (e.g. iPhone Duo): render PS1 above the hinge.
            targetFrame = fold.primarySegmentRect;
        } else if (portrait && bounds.size.width >= 16.0 && bounds.size.height >= 16.0) {
            const CGFloat top = safe.top + 56.0;
            const CGFloat bottom = (!_overlay.controlsHidden)
                ? std::max<CGFloat>(top + 120.0,
                                    [_overlay portraitDeckTopYForBounds:bounds safeArea:safe] - 8.0)
                : std::max<CGFloat>(top + 120.0, bounds.size.height - safe.bottom);
            targetFrame = CGRectMake(0.0, top, std::max<CGFloat>(1.0, bounds.size.width),
                                     std::max<CGFloat>(1.0, bottom - top));
        }

        const CGFloat scale = fold.displayScale;
        const uint32_t pxW =
            (uint32_t)std::max<CGFloat>(1.0, std::round(targetFrame.size.width * scale));
        const uint32_t pxH =
            (uint32_t)std::max<CGFloat>(1.0, std::round(targetFrame.size.height * scale));
        const BOOL frameChanged = !CGRectEqualToRect(_renderView.frame, targetFrame);
        const BOOL sizeChanged = (pxW != _lastSurfacePxW || pxH != _lastSurfacePxH);
        if (frameChanged || sizeChanged) {
            _renderView.autoresizingMask = UIViewAutoresizingNone;
            if (frameChanged) {
                _renderView.frame = targetFrame;
            }
            _lastSurfacePxW = pxW;
            _lastSurfacePxH = pxH;
            if (self.api && self.instance) {
                self.api->resize_surface(self.instance, pxW, pxH);
            }
            [_translationSession setNeedsLayoutUpdate];
        }
    }
    _applyingOverlayLayout = NO;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self applyOverlayLayout];
    const RBFoldableDisplayLayout fold = RBFoldableLayoutForView(self.view);
    const UIEdgeInsets safe = fold.safeInsets;
    const BOOL portrait = (fold.viewSize.height > fold.viewSize.width);
    const CGRect safeBounds = CGRectMake(safe.left, safe.top,
                                         std::max<CGFloat>(1.0, fold.viewSize.width - safe.left - safe.right),
                                         std::max<CGFloat>(1.0, fold.viewSize.height - safe.top - safe.bottom));
    const CGFloat hudAvailW = std::max<CGFloat>(164.0, fold.viewSize.width - safe.left - safe.right - 76.0);
    const CGFloat hudW = std::min<CGFloat>(268.0, hudAvailW);
    const CGFloat hudH = portrait ? 96.0 : 102.0;
    CGRect hudFrame = CGRectMake(safe.left + 64.0, safe.top + 8.0, hudW, hudH);
    hudFrame = RBFoldableAvoidRect(hudFrame, fold.divisionRect, safeBounds);
    hudFrame = RBFoldableAvoidRect(hudFrame, fold.occlusionRect, safeBounds);
    _perfOverlay.frame = hudFrame;
    CGRect toastFrame = CGRectMake((fold.viewSize.width - 260) * 0.5, safe.top + 56, 260, 32);
    toastFrame = RBFoldableAvoidRect(toastFrame, fold.divisionRect, safeBounds);
    _toastLabel.frame = toastFrame;
    [_translationSession setNeedsLayoutUpdate];
}

- (NSString*)translationGameId {
    if (self.gameKey.length > 0) return self.gameKey;
    if (self.gameStem.length > 0) return self.gameStem;
    return self.gameTitle ?: @"";
}

- (NSString*)translationGameTitle {
    if (self.gameTitle.length > 0) return self.gameTitle;
    return self.gameStem ?: @"PlayStation";
}

- (NSString*)translationLocale {
    if (self.uiLocale.length > 0) return self.uiLocale;
    return NSLocale.preferredLanguages.firstObject ?: @"en";
}

static const int kBeetleMetalStateSlots = 5;

- (NSString*)stateFilenameForSlot:(int)slot {
    NSString* ext = (slot <= 0) ? @"state" : [NSString stringWithFormat:@"state%d", slot];
    return [self.gameStem stringByAppendingPathExtension:ext];
}

- (NSString*)statePathForSlot:(int)slot {
    return [self.statesDir stringByAppendingPathComponent:[self stateFilenameForSlot:slot]];
}

// Resolves an existing savestate across canonical Beetle PSX HW folder plus
// read-only fallbacks for Beetle PSX (SW) and legacy root States/ folder.
- (nullable NSString*)existingStatePathForSlot:(int)slot {
    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* fileName = [self stateFilenameForSlot:slot];
    NSString* primary = [self.statesDir stringByAppendingPathComponent:fileName];
    if ([fm isReadableFileAtPath:primary]) return primary;
    NSString* parent = self.statesDir.stringByDeletingLastPathComponent;
    if (parent.length > 0) {
        NSString* swFallback = [[parent stringByAppendingPathComponent:@"Beetle PSX"]
                                   stringByAppendingPathComponent:fileName];
        if ([fm isReadableFileAtPath:swFallback]) return swFallback;
        NSString* rootFallback = [parent stringByAppendingPathComponent:fileName];
        if ([fm isReadableFileAtPath:rootFallback]) return rootFallback;
    }
    return nil;
}

- (NSString*)slotLabel:(int)slot {
    NSString* loc = [self translationLocale];
    return (slot <= 0) ? BMLoc(loc, @"Rapide", @"Quick")
                       : [NSString stringWithFormat:BMLoc(loc, @"Slot %d", @"Slot %d"), slot];
}

- (NSString*)stateDateDetailForSlot:(int)slot {
    NSString* loc = [self translationLocale];
    NSString* path = [self existingStatePathForSlot:slot];
    if (!path) return BMLoc(loc, @"Vide", @"Empty");
    NSDictionary* attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
    NSDate* date = attrs.fileModificationDate;
    if (!date) return BMLoc(loc, @"Présente", @"Saved");
    NSDateFormatter* fmt = [[NSDateFormatter alloc] init];
    fmt.locale = [NSLocale localeWithLocaleIdentifier:loc];
    fmt.dateStyle = NSDateFormatterShortStyle;
    fmt.timeStyle = NSDateFormatterShortStyle;
    return [fmt stringFromDate:date] ?: BMLoc(loc, @"Présente", @"Saved");
}

- (void)performSaveStateSlot:(int)slot closeMenu:(BOOL)closeMenu {
    if (!self.api || !self.instance) return;
    NSString* loc = [self translationLocale];
    if (self.statesDir.length > 0) {
        [NSFileManager.defaultManager createDirectoryAtPath:self.statesDir
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
    }
    NSString* p = [self statePathForSlot:slot];
    const int rc = self.api->save_state_file(self.instance, p.fileSystemRepresentation);
    if (closeMenu) [self closeQuickMenuAndResume];
    NSString* label = [self slotLabel:slot];
    [self showToast:(rc == 0 ? [NSString stringWithFormat:BMLoc(loc, @"Sauvegarde %@ enregistrée", @"Saved state to %@"), label]
                             : [NSString stringWithFormat:BMLoc(loc, @"Échec sauvegarde %@", @"Failed to save %@"), label])];
}

- (void)performLoadStateSlot:(int)slot closeMenu:(BOOL)closeMenu {
    if (!self.api || !self.instance) return;
    NSString* loc = [self translationLocale];
    if (_achievements && _achievements.hardcoreRestrictionsActive) {
        if (closeMenu) [self closeQuickMenuAndResume];
        [self showToast:BMLoc(loc, @"Chargement bloqué (Mode Hardcore RA)", @"Loading blocked (RA Hardcore Mode)")];
        return;
    }
    NSString* p = [self existingStatePathForSlot:slot];
    NSString* label = [self slotLabel:slot];
    if (!p) {
        if (closeMenu) [self closeQuickMenuAndResume];
        [self showToast:[NSString stringWithFormat:BMLoc(loc, @"Aucune sauvegarde %@", @"No saved state in %@"), label]];
        return;
    }
    const int rc = self.api->load_state_file(self.instance, p.fileSystemRepresentation);
    if (closeMenu) [self closeQuickMenuAndResume];
    [self showToast:(rc == 0 ? [NSString stringWithFormat:BMLoc(loc, @"Sauvegarde %@ chargée", @"Loaded state from %@"), label]
                             : [NSString stringWithFormat:BMLoc(loc, @"Échec du chargement %@", @"Failed to load %@"), label])];
}

- (void)performQuickSaveSlot1 {
    [self performSaveStateSlot:0 closeMenu:NO];
}

- (void)performQuickLoadSlot1 {
    [self performLoadStateSlot:0 closeMenu:NO];
}

- (void)pushStateSlotsPageSaving:(BOOL)saving {
    if (!_menuNav) return;
    __weak __typeof__(self) weakSelf = self;
    NSString* loc = [self translationLocale];
    const BOOL hardcoreBlocked = !saving && (_achievements != nil && _achievements.hardcoreRestrictionsActive);
    NSMutableArray* rows = [NSMutableArray array];
    for (int slot = 1; slot <= kBeetleMetalStateSlots; ++slot) {
        NSString* title = [NSString stringWithFormat:BMLoc(loc, @"Slot %d", @"Slot %d"), slot];
        NSString* detail = hardcoreBlocked ? BMLoc(loc, @"Bloqué (Hardcore)", @"Blocked (Hardcore)") : [self stateDateDetailForSlot:slot];
        [rows addObject:[RBBeetleMetalMenuRow rowWithTitle:title detail:detail destructive:NO handler:^{
            __typeof__(self) s = weakSelf;
            if (!s) return;
            if (saving) {
                [s performSaveStateSlot:slot closeMenu:YES];
            } else {
                [s performLoadStateSlot:slot closeMenu:YES];
            }
        }]];
    }
    RBBeetleMetalMenuViewController* page = [[RBBeetleMetalMenuViewController alloc] init];
    page.localeTag = loc;
    page.title = saving ? BMLoc(loc, @"Sauvegarder (Slots)", @"Save State (Slots)")
                        : BMLoc(loc, @"Charger une sauvegarde", @"Load State");
    page.sections = @[ @{ @"title" : BMLoc(loc, @"Slots compatibles Libretro (1 à 5)", @"Libretro-compatible slots (1 to 5)"), @"rows" : rows } ];
    page.onResume = ^{ [weakSelf closeQuickMenuAndResume]; };
    page.onQuit = ^{ [weakSelf stopAndDismiss]; };
    [_menuNav pushViewController:page animated:YES];
}

- (void)startAchievementsIfConfigured {
    NSDictionary* cfg = self.achievementConfiguration;
    if (!cfg || !self.api || !self.instance || _closing) return;

    __weak __typeof__(self) weakSelf = self;
    RBRASetStatusPresenter(cfg, ^(NSString* key, NSString* title, NSString* message, NSTimeInterval duration) {
        (void)key;
        __typeof__(self) owner = weakSelf;
        if (!owner || owner->_closing || owner.achievementConfiguration != cfg) return;
        RBAchievementPresent(owner, 0, title, message, @"", duration, 3, ^UIView* {
            __typeof__(self) s = weakSelf;
            return s ? s.view : nil;
        }, ^BOOL {
            __typeof__(self) s = weakSelf;
            return s != nil && !s->_closing && s.achievementConfiguration == cfg;
        });
    });

    _achievements = [[BeetleMetalAchievements alloc] initWithConfiguration:cfg
                                                                       api:self.api
                                                                  instance:self.instance
                                                                   romPath:(self.romPath ?: @"")
                                                               preHashHint:self.raGameHash];
    _achievements.unlocked = ^(NSUInteger achievementID, NSString* title, NSString* description, NSUInteger points) {
        __typeof__(self) owner = weakSelf;
        if (!owner || owner->_closing || owner.achievementConfiguration != cfg) return;
        RBAchievementPresent(owner, (NSInteger)achievementID, title, description,
                             RBRAPointsText(cfg, points), 4.0, 1, ^UIView* {
            __typeof__(self) s = weakSelf;
            return s ? s.view : nil;
        }, ^BOOL {
            __typeof__(self) s = weakSelf;
            return s != nil && !s->_closing && s.achievementConfiguration == cfg &&
                   [cfg[@"notifications"] boolValue];
        });
    };
    _achievements.progress = ^(NSUInteger achievementID, NSString* title, NSString* description,
                               NSString* measuredProgress) {
        __typeof__(self) owner = weakSelf;
        if (!owner || owner->_closing || owner.achievementConfiguration != cfg ||
            ![cfg[@"notifications"] boolValue]) return;
        RBAchievementPresent(owner, (NSInteger)achievementID, title, description,
                             measuredProgress ?: @"", 2.2, 2, ^UIView* {
            __typeof__(self) s = weakSelf;
            return s ? s.view : nil;
        }, ^BOOL {
            __typeof__(self) s = weakSelf;
            return s != nil && !s->_closing && s.achievementConfiguration == cfg &&
                   [cfg[@"notifications"] boolValue];
        });
    };
    _achievements.challenge = ^(NSUInteger achievementID, BOOL active, NSString* title, NSString* description) {
        __typeof__(self) owner = weakSelf;
        if (!owner || owner->_closing || owner.achievementConfiguration != cfg) return;
        if (active && ![cfg[@"notifications"] boolValue]) return;
        RBAchievementChallenge(owner, (NSInteger)achievementID, active, title, description, ^UIView* {
            __typeof__(self) s = weakSelf;
            return s ? s.view : nil;
        }, ^BOOL {
            __typeof__(self) s = weakSelf;
            return s != nil && !s->_closing && s.achievementConfiguration == cfg &&
                   [cfg[@"notifications"] boolValue];
        });
    };
    [_achievements startWithCheatsEnabled:_hasEnabledCheats];
}

- (void)showToast:(NSString*)text {
    _toastLabel.text = text;
    _toastLabel.alpha = 1.0;
    __weak __typeof__(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __typeof__(self) s = weakSelf;
        if (!s) return;
        [UIView animateWithDuration:0.25 animations:^{ s->_toastLabel.alpha = 0.0; }];
    });
}

- (void)onMemoryWarning {
    if (self.api && self.instance) {
        self.api->notify_memory_pressure(self.instance, 2);
    }
}

- (void)applyLiveGraphicsConfig:(NeoBeetleMetalGraphicsConfig)cfg {
    [self applyLiveGraphicsConfig:cfg persist:NO resolutionExplicit:NO];
}

- (void)applyLiveGraphicsConfig:(NeoBeetleMetalGraphicsConfig)cfg persist:(BOOL)persist resolutionExplicit:(BOOL)resExplicit {
    self.graphicsConfig = cfg;
    _hdTexturesEnabledAtomic.store(cfg.hd_textures_enabled != 0, std::memory_order_release);
    [self updateDisplayRefreshRateForConfig:cfg];
    _perfOverlay.hidden = (cfg.show_hud == 0);
    if (cfg.show_hud != 0) {
        [self refreshHud];
    } else {
        [_perfOverlay reset];
        [_gpuDvfsEstimator reset];
    }
    if (self.api && self.instance) {
        self.api->update_graphics_config(self.instance, &cfg);
    }
    if (persist && self.onGraphicsConfigChanged) {
        NSMutableDictionary<NSString*, id>* payload = [@{
            @"event" : @"graphicsConfigChanged",
            @"resolutionScaleX100" : @(cfg.resolution_scale_x100),
            @"aspectMode" : @(cfg.aspect_mode),
            @"adaptiveSmoothing" : @(cfg.adaptive_smoothing != 0),
            @"textureFilter" : @(cfg.texture_filter),
            @"postFilter" : @(cfg.post_filter),
            @"smaaPreset" : @(cfg.smaa_preset),
            @"metalfxSpatial" : @(cfg.metalfx_spatial != 0),
            @"frameInterpMode" : @(cfg.frame_interp_mode),
            @"frameInterpTargetHz" : @(cfg.frame_interp_target_hz >= 100 ? 120 : 60),
            @"showHud" : @(cfg.show_hud != 0),
            @"leftStickToDpad" : @(cfg.left_stick_to_dpad),
            @"rumbleEnabled" : @(self.rumbleEnabled),
        } mutableCopy];
        if (resExplicit) {
            payload[@"resolutionExplicit"] = @YES;
        }
        self.onGraphicsConfigChanged(payload);
    }
}

- (void)onProMotionTick:(CADisplayLink*)link {
    const CFTimeInterval dt = link.targetTimestamp - link.timestamp;
    if (dt > 0.002 && dt < 0.1) {
        _observedDisplayHz = 1.0 / dt;
    }
}

- (void)updateDisplayRefreshRateForConfig:(NeoBeetleMetalGraphicsConfig)cfg {
    const NSInteger maxFps = RBFoldableMaxRefreshRateForView(self.isViewLoaded ? self.view : nil);
    const BOOL wantHighHz =
        !_closing &&
        (cfg.frame_interp_mode != NEO_PS1_FI_OFF) &&
        (cfg.frame_interp_target_hz >= 100) &&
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

- (void)loadAndApplyCheats {
    _hdTexturesEnabledAtomic.store(self.graphicsConfig.hd_textures_enabled != 0, std::memory_order_release);
    if (!self.api || !self.instance) return;
    _cheatManager = [[BeetleMetalCheats alloc] initWithCoreAPI:self.api
                                                      instance:self.instance
                                                       romPath:(self.romPath ?: @"")
                                                   contentName:(self.gameStem ?: @"ps1_game")
                                                      romTitle:[self translationGameTitle]
                                                    discSerial:_discSerial
                                                     cheatsDir:self.cheatsDir
                                                     localeTag:[self translationLocale]];
    __weak __typeof__(self) weakSelf = self;
    _cheatManager.hardcoreBlockedProvider = ^BOOL {
        __typeof__(self) s = weakSelf;
        return s != nil && s->_achievements != nil && s->_achievements.hardcoreRestrictionsActive;
    };
    _cheatManager.onStateChanged = ^{
        __typeof__(self) s = weakSelf;
        if (s) [s reloadMenuData];
    };
    const BOOL hardcoreConfigured =
        self.achievementConfiguration != nil &&
        [self.achievementConfiguration[@"enabled"] boolValue] &&
        [self.achievementConfiguration[@"hardcore"] boolValue];
    _hasEnabledCheats = [_cheatManager prepareOnBootAllowAutoEnable:!hardcoreConfigured];

    if (!_slangHost) {
        _slangHost = [[BeetleMetalSlangHost alloc] initWithCoreAPI:self.api
                                                          instance:self.instance
                                                       frontendDir:self.frontendDir
                                                           gameKey:self.gameKey];
        _slangHost.localeTag = [self translationLocale];
        _shaderScopeGame = _slangHost.hasGameSpecificShader;
        _slangHost.onStateChanged = ^{
            __typeof__(self) s = weakSelf;
            if (!s) return;
            [s reloadMenuData];
            UIViewController* top = s->_menuNav.topViewController;
            NSString* slangTitle = BMLoc([s translationLocale], @"Shaders Slang", @"Slang Shaders");
            if ([top isKindOfClass:RBBeetleMetalMenuViewController.class] &&
                [top.title isEqualToString:slangTitle]) {
                RBBeetleMetalMenuViewController* p = (RBBeetleMetalMenuViewController*)top;
                p.sections = [s buildSlangPageSections];
                [p.tableView reloadData];
            }
        };
        [_slangHost restoreSavedShaderOnBoot];
    }
}

- (void)setupHaptics {
    if (_skinOverlay) {
        _skinOverlay.hapticsEnabled = self.rumbleEnabled;
    }
    if (!self.rumbleEnabled) {
        if (_hapticEngine) {
            [_hapticEngine stopWithCompletionHandler:nil];
            _hapticEngine = nil;
        }
        if (self.api && self.instance) {
            self.api->set_rumble_callback(self.instance, nullptr, nullptr);
        }
        return;
    }
    if (!CHHapticEngine.capabilitiesForHardware.supportsHaptics) return;
    if (!_hapticEngine) {
        _hapticEngine = [[CHHapticEngine alloc] initAndReturnError:nil];
    }
    [_hapticEngine startAndReturnError:nil];
    if (self.api && self.instance) {
        self.api->set_rumble_callback(self.instance, [](void* ud, uint32_t port, uint16_t strong, uint16_t weak) {
            if (port != 0 || (strong == 0 && weak == 0)) return;
            RBBeetleMetalSessionViewController* vc = (__bridge RBBeetleMetalSessionViewController*)ud;
            if (!vc || vc->_closing || !vc.rumbleEnabled || !vc->_hapticEngine) return;
            @try {
                float intensity = std::min(1.0f, float(std::max(strong, weak)) / 65535.0f);
                CHHapticEventParameter* pInt = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:intensity];
                CHHapticEventParameter* pShp = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:0.4f];
                CHHapticEvent* ev = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticTransient parameters:@[pInt, pShp] relativeTime:0];
                CHHapticPattern* pat = [[CHHapticPattern alloc] initWithEvents:@[ev] parameters:@[] error:nil];
                id<CHHapticPatternPlayer> pl = [vc->_hapticEngine createPlayerWithPattern:pat error:nil];
                [pl startAtTime:CHHapticTimeImmediate error:nil];
            } @catch (NSException*) {
            }
        }, (__bridge void*)self);
    }
}

- (void)applyRumbleEnabled:(BOOL)enabled persist:(BOOL)persist {
    self.rumbleEnabled = enabled;
    [self setupHaptics];
    if (persist) {
        [self applyLiveGraphicsConfig:self.graphicsConfig persist:YES resolutionExplicit:NO];
    }
}

- (void)noteHostEventTag:(const char*)tag detail:(NSString*)detail {
    if (!self.api || !self.instance || !tag) return;
    if (self.api->size >= offsetof(NeoBeetleMetalAPI, note_host_event) + sizeof(self.api->note_host_event) &&
        self.api->note_host_event) {
        self.api->note_host_event(self.instance, tag, detail ? detail.UTF8String : "");
    }
}

- (BOOL)queryPortInfo:(uint32_t)port outInfo:(NeoBeetleMetalPortInfo*)outInfo {
    if (!self.api || !self.instance || !outInfo || port >= 8) return NO;
    if (self.api->size >= offsetof(NeoBeetleMetalAPI, get_port_info) + sizeof(self.api->get_port_info) &&
        self.api->get_port_info) {
        return self.api->get_port_info(self.instance, port, outInfo) == 0;
    }
    return NO;
}

- (void)setupControllers {
    if (!_assignedPads) {
        _assignedPads = [NSMutableArray arrayWithCapacity:8];
        for (uint32_t i = 0; i < 8; ++i) {
            [_assignedPads addObject:[NSNull null]];
            _padButtons[i] = 0;
            _padLx[i] = _padLy[i] = _padRx[i] = _padRy[i] = 0.0f;
            _suppressedButtons[i] = 0;
        }
    }
    if (!_savedHandlers) {
        _savedHandlers = [NSMapTable strongToStrongObjectsMapTable];
    }
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(controllersChanged)
                                                 name:GCControllerDidConnectNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(controllersChanged)
                                                 name:GCControllerDidDisconnectNotification object:nil];
    [self controllersChanged];
}

- (void)clearControllerHandlers {
    // Restore previous valueChangedHandler (e.g. gamepads_darwin for Flutter UI) and zero all ports.
    for (uint32_t p = 0; p < 8; ++p) {
        _padButtons[p] = 0;
        _padLx[p] = _padLy[p] = _padRx[p] = _padRy[p] = 0.0f;
        _suppressedButtons[p] = 0;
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
    for (uint32_t i = 0; i < _assignedPads.count; ++i) {
        _assignedPads[i] = [NSNull null];
    }
}

- (void)controllersChanged {
    NSArray<GCController*>* pads = GCController.controllers;
    NSSet<GCController*>* liveSet = [NSSet setWithArray:pads];

    // 1. Evict disconnected controllers and IMMEDIATELY zero their port (prevents stuck buttons!)
    for (uint32_t port = 0; port < 8 && port < _assignedPads.count; ++port) {
        id entry = _assignedPads[port];
        if ([entry isKindOfClass:GCController.class] && ![liveSet containsObject:(GCController*)entry]) {
            [_savedHandlers removeObjectForKey:(GCController*)entry];
            _assignedPads[port] = [NSNull null];
            _padButtons[port] = 0;
            _padLx[port] = _padLy[port] = _padRx[port] = _padRy[port] = 0.0f;
            _suppressedButtons[port] = 0;
            [self pushInputForPort:port];
        }
    }

    // 2. Assign newly connected extended gamepads to the lowest free port 0..7
    for (GCController* ctrl in pads) {
        if (!ctrl.extendedGamepad) continue;
        BOOL alreadyAssigned = NO;
        for (uint32_t port = 0; port < 8 && port < _assignedPads.count; ++port) {
            if (_assignedPads[port] == ctrl) {
                alreadyAssigned = YES;
                break;
            }
        }
        if (alreadyAssigned) continue;
        for (uint32_t port = 0; port < 8 && port < _assignedPads.count; ++port) {
            if (_assignedPads[port] == [NSNull null]) {
                _assignedPads[port] = ctrl;
                if (port < 4) {
                    ctrl.playerIndex = (GCControllerPlayerIndex)port;
                }
                break;
            }
        }
    }

    [self applyOverlayLayout];
    [self syncSessionOrientation];

    // 3. Attach per-port handlers preserving any prior Flutter/gamepads_darwin handler
    __weak __typeof__(self) weakSelf = self;
    uint32_t connectedCount = 0;
    NSMutableString* topo = [NSMutableString string];
    for (uint32_t port = 0; port < 8 && port < _assignedPads.count; ++port) {
        id entry = _assignedPads[port];
        if (![entry isKindOfClass:GCController.class]) continue;
        GCController* ctrl = (GCController*)entry;
        GCExtendedGamepad* gp = ctrl.extendedGamepad;
        if (!gp) continue;
        connectedCount++;
        if (port < 2) {
            NSString* vendor = ctrl.vendorName ?: @"gamepad";
            [topo appendFormat:@" p%u=\"%@\"", port + 1u, vendor];
        }
        if (![_savedHandlers objectForKey:ctrl]) {
            id prev = gp.valueChangedHandler ? (id)[gp.valueChangedHandler copy] : [NSNull null];
            [_savedHandlers setObject:prev forKey:ctrl];
        }
        gp.valueChangedHandler = ^(GCExtendedGamepad* g, GCControllerElement*) {
            __typeof__(self) s = weakSelf;
            if (!s || s->_closing) return;

            // User-configured RewindBox menu shortcut (default: Home or Select+Start)
            const BOOL menuChord = RBMenuGamepadShortcutMatchesPad(g);
            const BOOL menuEdge = menuChord && !s->_menuChordHeld;
            s->_menuChordHeld = menuChord;

            if (menuEdge) {
                for (uint32_t p = 0; p < 8; ++p) {
                    s->_padButtons[p] = 0;
                    s->_padLx[p] = s->_padLy[p] = s->_padRx[p] = s->_padRy[p] = 0.0f;
                    [s pushInputForPort:p];
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (s->_menuOpen) {
                        [s closeQuickMenuAndResume];
                    } else {
                        [s openQuickMenu];
                    }
                });
                return;
            }

            if (s->_menuOpen) {
                return;
            }

            uint32_t m = 0;
            if (g.buttonA.pressed)        m |= NEO_PS1_BTN_CROSS;
            if (g.buttonB.pressed)        m |= NEO_PS1_BTN_CIRCLE;
            if (g.buttonX.pressed)        m |= NEO_PS1_BTN_SQUARE;
            if (g.buttonY.pressed)        m |= NEO_PS1_BTN_TRIANGLE;
            if (g.dpad.up.pressed || g.dpad.yAxis.value > 0.35f)     m |= NEO_PS1_BTN_UP;
            if (g.dpad.down.pressed || g.dpad.yAxis.value < -0.35f)  m |= NEO_PS1_BTN_DOWN;
            if (g.dpad.left.pressed || g.dpad.xAxis.value < -0.35f)  m |= NEO_PS1_BTN_LEFT;
            if (g.dpad.right.pressed || g.dpad.xAxis.value > 0.35f)  m |= NEO_PS1_BTN_RIGHT;
            if (g.leftShoulder.pressed)   m |= NEO_PS1_BTN_L1;
            if (g.rightShoulder.pressed)  m |= NEO_PS1_BTN_R1;
            if (g.leftTrigger.value > 0.25f)  m |= NEO_PS1_BTN_L2;
            if (g.rightTrigger.value > 0.25f) m |= NEO_PS1_BTN_R2;
            if (g.leftThumbstickButton.pressed)  m |= NEO_PS1_BTN_L3;
            if (g.rightThumbstickButton.pressed) m |= NEO_PS1_BTN_R3;
            if (g.buttonMenu.pressed)     m |= NEO_PS1_BTN_START;
            if (g.buttonOptions.pressed)  m |= NEO_PS1_BTN_SELECT;

            // Suppress ONLY buttons that were already held across pause-menu exit until each is released,
            // so brand-new D-pad or action presses immediately after resume are never dropped.
            if (s->_suppressedButtons[port] != 0u) {
                s->_suppressedButtons[port] &= m;
                m &= ~s->_suppressedButtons[port];
            }

            s->_padButtons[port] = m;
            s->_padLx[port] = g.leftThumbstick.xAxis.value;
            s->_padLy[port] = -g.leftThumbstick.yAxis.value;
            s->_padRx[port] = g.rightThumbstick.xAxis.value;
            s->_padRy[port] = -g.rightThumbstick.yAxis.value;
            [s pushInputForPort:port];
        };
    }

    [self noteHostEventTag:"rb-input"
                    detail:[NSString stringWithFormat:@"event=host_controllers count=%u%@", connectedCount, topo]];
}

- (BOOL)portIsDigitalMode:(uint32_t)port {
    NeoBeetleMetalPortInfo pi{};
    if ([self queryPortInfo:port outInfo:&pi]) {
        return (pi.analog_active == 0);
    }
    return YES;
}

- (uint32_t)effectiveRightStickModeForPort:(uint32_t)port {
    const uint32_t mode = RBBMSanitizeRightStickMode(self.rightStickCameraMode);
    if (mode != RBBMRightStickAuto) return mode;
    if (_autoRightStickProfile != RBBMRightStickAuto) return _autoRightStickProfile;
    // Unknown PS1 title: when the port is in digital 0x41 mode, the game cannot read
    // DualShock right-stick axes at all, so map Right Stick Left/Right -> L2/R2 seamlessly.
    return [self portIsDigitalMode:port] ? RBBMRightStickL2R2 : RBBMRightStickNative;
}

- (void)pushInput {
    [self pushInputForPort:0];
}

- (void)pushInputForPort:(uint32_t)port {
    if (!self.api || !self.instance || port >= 8) return;
    uint32_t mask = 0;
    float lx = 0.0f, ly = 0.0f, rx = 0.0f, ry = 0.0f;
    if (port == 0) {
        mask = _touchButtons | _padButtons[0];
        lx = (std::fabs(_padLx[0]) > 0.05f) ? _padLx[0] : _touchLx;
        ly = (std::fabs(_padLy[0]) > 0.05f) ? _padLy[0] : _touchLy;
        rx = (std::fabs(_padRx[0]) > 0.05f) ? _padRx[0] : _touchRx;
        ry = (std::fabs(_padRy[0]) > 0.05f) ? _padRy[0] : _touchRy;
    } else {
        mask = _padButtons[port];
        lx = _padLx[port];
        ly = _padLy[port];
        rx = _padRx[port];
        ry = _padRy[port];
    }

    // Left Analog Stick -> D-Pad (0=Auto on digital 0x41 ports, 1=Forced everywhere, 2=Off).
    // Applied here at a responsive 28% deadzone so Forced mode works in every PS1 game and menu,
    // while still forwarding native lx/ly for DualShock analog games.
    const uint8_t lsMode = self.graphicsConfig.left_stick_to_dpad;
    if (lsMode == 1u || (lsMode == 0u && [self portIsDigitalMode:port])) {
        static constexpr float kLeftDeadzone = 0.28f;
        if (lx < -kLeftDeadzone && !(mask & NEO_PS1_BTN_RIGHT)) mask |= NEO_PS1_BTN_LEFT;
        else if (lx > kLeftDeadzone && !(mask & NEO_PS1_BTN_LEFT)) mask |= NEO_PS1_BTN_RIGHT;
        if (ly < -kLeftDeadzone && !(mask & NEO_PS1_BTN_DOWN)) mask |= NEO_PS1_BTN_UP;
        else if (ly > kLeftDeadzone && !(mask & NEO_PS1_BTN_UP)) mask |= NEO_PS1_BTN_DOWN;
    }

    // Right Analog Stick -> PS1 Camera buttons (Spyro L2/R2, Silent Hill L1/R1, 4-axis, or Native).
    const uint32_t rsMode = [self effectiveRightStickModeForPort:port];
    float outRx = rx;
    float outRy = ry;
    static constexpr float kRightDeadzone = 0.30f;
    switch (rsMode) {
        case RBBMRightStickL2R2:
            // PS1 orbital L2/R2 cameras (Spyro, MediEvil, Tomb Raider, RPGs):
            // R2 swings the view left, L2 swings the view right.
            if (rx < -kRightDeadzone)      mask |= NEO_PS1_BTN_R2;
            else if (rx > kRightDeadzone)  mask |= NEO_PS1_BTN_L2;
            outRx = 0.0f;
            break;
        case RBBMRightStickL2R2Inv:
            if (rx < -kRightDeadzone)      mask |= NEO_PS1_BTN_L2;
            else if (rx > kRightDeadzone)  mask |= NEO_PS1_BTN_R2;
            outRx = 0.0f;
            break;
        case RBBMRightStickL1R1:
            if (rx < -kRightDeadzone)      mask |= NEO_PS1_BTN_L1;
            else if (rx > kRightDeadzone)  mask |= NEO_PS1_BTN_R1;
            outRx = 0.0f;
            break;
        case RBBMRightStickL1R1Inv:
            if (rx < -kRightDeadzone)      mask |= NEO_PS1_BTN_R1;
            else if (rx > kRightDeadzone)  mask |= NEO_PS1_BTN_L1;
            outRx = 0.0f;
            break;
        case RBBMRightStick4Axis:
            if (rx < -kRightDeadzone)      mask |= NEO_PS1_BTN_L1;
            else if (rx > kRightDeadzone)  mask |= NEO_PS1_BTN_R1;
            if (ry < -kRightDeadzone)      mask |= NEO_PS1_BTN_L2;
            else if (ry > kRightDeadzone)  mask |= NEO_PS1_BTN_R2;
            outRx = 0.0f;
            outRy = 0.0f;
            break;
        case RBBMRightStickNative:
        default:
            break;
    }

    self.api->set_pad_state(self.instance, port, mask, lx, ly, outRx, outRy);
}

- (void)refreshHud {
    if (!self.api || !self.instance) return;
    const BOOL wantOverlay = !_perfOverlay.hidden;
    const BOOL wantTelemetry = (_liveTelemetryGen != 0 && RBLiveTelemetryIsCaptureActive(@"beetle_metal") && ((++_liveTelemetryTick % 2) == 0));
    if (!wantOverlay && !wantTelemetry) return;

    NeoBeetleMetalMetrics m{};
    m.struct_size = sizeof(m);
    m.present_gpu_ms = -1.0f;
    self.api->get_metrics(self.instance, &m);
    const uint32_t reqScale = self.graphicsConfig.resolution_scale_x100;
    const uint32_t minPsxH = (m.is_interlaced != 0) ? 400u : 200u;
    const uint32_t maxPsxH = (m.is_interlaced != 0) ? 512u : 256u;
    const uint32_t baseH = (m.is_interlaced != 0) ? 480u : 240u;
    uint32_t effScale = 0u;
    BOOL exactIntMul = NO;
    if (m.is_24bpp != 0) {
        effScale = 100u;
    } else if (m.internal_height > 0u && m.internal_width > 0u) {
        if (reqScale >= 100u && (reqScale % 100u) == 0u) {
            const uint32_t reqMul = reqScale / 100u;
            if (reqMul >= 1u && reqMul <= 16u &&
                (m.internal_width % reqMul) == 0u && (m.internal_height % reqMul) == 0u) {
                const uint32_t baseW = m.internal_width / reqMul;
                const uint32_t rawH = m.internal_height / reqMul;
                if (baseW >= 240u && baseW <= 640u && rawH >= minPsxH && rawH <= maxPsxH) {
                    effScale = reqScale;
                    exactIntMul = YES;
                }
            }
        }
        if (!exactIntMul) {
            effScale = ((reqScale % 100u) != 0u)
                ? ((m.internal_height * 100u + (baseH / 2u)) / baseH)
                : (((m.internal_height + (baseH / 2u)) / baseH) * 100u);
            if (reqScale > 0u && effScale > reqScale) {
                effScale = reqScale;
            }
        }
    }
    const BOOL hasMetricsWindow =
        (m.frametime_p50_ms > 0.0f || m.emulation_speed_pct > 0.0f || m.resident_memory_mb > 0.0f);
    const BOOL fiWindowActive =
        (m.fi_active != 0) ||
        (std::isfinite(m.interpolated_fps) && m.interpolated_fps > 1.5f);
    const double displayHz =
        (_proMotionLink != nil && !_proMotionLink.paused && _observedDisplayHz > 1.0)
            ? _observedDisplayHz
            : 60.0;
    if (wantTelemetry && hasMetricsWindow) {
        NeoBeetleMetalPortInfo p0{};
        p0.struct_size = sizeof(p0);
        uint32_t padErr = 0;
        if ([self queryPortInfo:0 outInfo:&p0]) {
            padErr = p0.sio_unhandled_cmds;
        }
        const size_t fiStatusLen = strnlen(m.fi_status, sizeof(m.fi_status));
        NSString* fiStatusStr = (fiStatusLen > 0)
                                    ? [[NSString alloc] initWithBytes:m.fi_status
                                                               length:fiStatusLen
                                                             encoding:NSUTF8StringEncoding]
                                    : @"off";
        NSDictionary* payload = @{
            @"disc_serial": _discSerial ?: @"",
            @"disc_title": _discTitle ?: @"",
            @"requested_scale_x100": @(reqScale),
            @"effective_scale_x100": @(effScale),
            @"internal_width": @(m.internal_width),
            @"internal_height": @(m.internal_height),
            @"output_width": @(m.output_width),
            @"output_height": @(m.output_height),
            @"native_fps": @(round(m.native_fps * 100.0) / 100.0),
            @"presented_fps": @(round(m.presented_fps * 100.0) / 100.0),
            @"duplicated_fps": @(round(m.duplicated_fps * 100.0) / 100.0),
            @"interpolated_fps": @(round(m.interpolated_fps * 100.0) / 100.0),
            @"display_hz": @(round(displayHz * 100.0) / 100.0),
            @"fi_active": @(fiWindowActive),
            @"fi_status": fiStatusStr ?: @"off",
            @"target_fps": @(round(m.target_fps * 100.0) / 100.0),
            @"emulation_speed_pct": @(round(m.emulation_speed_pct * 10.0) / 10.0),
            @"frametime_p50_ms": @(round(m.frametime_p50_ms * 1000.0) / 1000.0),
            @"frametime_p95_ms": @(round(m.frametime_p95_ms * 1000.0) / 1000.0),
            @"frametime_p99_ms": @(round(m.frametime_p99_ms * 1000.0) / 1000.0),
            @"cpu_ms": @(round(m.cpu_ms * 1000.0) / 1000.0),
            @"gpu_ms": @(round(m.gpu_ms * 1000.0) / 1000.0),
            @"gpu_wait_ms": @(round(m.gpu_wait_ms * 1000.0) / 1000.0),
            @"vram_uploads_per_frame": @(m.vram_uploads_per_frame),
            @"vram_copies_per_frame": @(m.vram_copies_per_frame),
            @"vram_readbacks_total": @(m.vram_readbacks_total),
            @"vram_readbacks_skipped": @(m.vram_readbacks_skipped),
            @"pso_cached_count": @(m.pso_cached_count),
            @"pso_async_pending": @(m.pso_async_pending),
            @"hd_textures_active": @(m.hd_textures_active),
            @"pad_err": @(padErr),
            @"resident_memory_mb": @(round(m.resident_memory_mb * 10.0) / 10.0),
            @"thermal_state": @(m.thermal_state),
            @"jit_active": @(m.jit_active != 0),
        };
        NSData* d = [NSJSONSerialization dataWithJSONObject:payload options:NSJSONWritingSortedKeys error:nil];
        NSString* js = d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
        if (js.length > 0) {
            RBLiveTelemetryEmitEvent(_liveTelemetryGen, @"telemetry_window", js, @"moltenvk,libretro_perf");
        }
    }
    if (!wantOverlay) return;
    const BOOL isM4 = (std::strstr(m.gpu_name, "Metal 4") != nullptr);
    NSString* resLabel = nil;
    if (m.internal_height > 0 && m.internal_width > 0) {
        const uint32_t mul = (effScale >= 100u) ? (effScale / 100u) : ((m.internal_height + (baseH / 2u)) / baseH);
        if (m.is_24bpp != 0) {
            resLabel = @"24b";
        } else if (reqScale > 0 && (reqScale % 100u) == 0 && mul >= 1 && mul <= 16 &&
                   (exactIntMul || std::abs((int)m.internal_height - (int)(baseH * mul)) <= 16)) {
            resLabel = [NSString stringWithFormat:@"%u×%s", mul, m.metalfx_spatial_active ? " MFX" : ""];
        } else {
            resLabel = [NSString stringWithFormat:@"%u×%u%s",
                        m.internal_width, m.internal_height,
                        m.metalfx_spatial_active ? " MFX" : ""];
        }
    } else if (reqScale >= 100u && (reqScale % 100u) == 0u) {
        resLabel = [NSString stringWithFormat:@"%u×%s",
                    reqScale / 100u,
                    m.metalfx_spatial_active ? " MFX" : ""];
    }

    if (fiWindowActive) {
        resLabel = resLabel.length > 0 ? [resLabel stringByAppendingString:@" FI"] : @"FI";
    }

    RBPerformanceHudSnapshot* snap = [[RBPerformanceHudSnapshot alloc] init];
    snap.engineName = @"Beetle Metal";
    // When Frame Interpolation is actively synthesizing frames in the window, show true
    // native → presented FPS (e.g. 24.9→100, 30.0→120, 50.0→100, 60.0→120 FPS).
    // Otherwise display console video rate (50 Hz PAL / 60 Hz NTSC at 100%).
    const BOOL fiDoubling =
        (fiWindowActive && std::isfinite(m.presented_fps) &&
         std::isfinite(m.native_fps) && m.native_fps > 1.0f &&
         m.presented_fps > m.native_fps + 1.0f);
    if (fiDoubling) {
        snap.fps = (double)m.native_fps;
        snap.presentedFps = (double)m.presented_fps;
    } else {
        const double videoFps =
            (std::isfinite(m.target_fps) && m.target_fps > 1.0f &&
             std::isfinite(m.emulation_speed_pct) && m.emulation_speed_pct > 0.0f)
                ? ((double)m.target_fps * ((double)m.emulation_speed_pct / 100.0))
                : (double)std::max(0.0f, m.native_fps + m.duplicated_fps);
        snap.fps = (videoFps > 0.0) ? videoFps : (double)std::max(0.0f, m.native_fps);
    }
    if (std::isfinite(m.target_fps) && m.target_fps > 1.0f) {
        snap.targetFps = (double)m.target_fps;
    }
    snap.displayRefreshHz = displayHz;
    snap.speedPercent = std::max(0.0f, m.emulation_speed_pct);
    snap.resolutionText = resLabel;
    snap.cpuModeText = m.jit_active ? @"JIT" : @"INT";
    snap.graphicsApiText = (m.renderer_mode != 0) ? @"SW" : (isM4 ? @"M4" : @"M3");
    snap.gpuMs = (std::isfinite(m.gpu_ms) && m.gpu_ms > 0.0f) ? (double)m.gpu_ms : -1.0;
    const BOOL hasPresentProbe =
        (m.struct_size >= offsetof(NeoBeetleMetalMetrics, present_gpu_ms) + sizeof(m.present_gpu_ms)) &&
        std::isfinite(m.present_gpu_ms) && m.present_gpu_ms > 0.0f;
    if (hasPresentProbe && snap.gpuMs > 0.0 && (snap.fps >= 5.0 || m.presented_fps >= 5.0f)) {
        const uint64_t cfgKey =
            ((uint64_t)(m.output_width & 0xFFFFu)) |
            ((uint64_t)(m.output_height & 0xFFFFu) << 16) |
            ((uint64_t)(self.graphicsConfig.post_filter & 0xFu) << 32) |
            ((uint64_t)(self.graphicsConfig.smaa_preset & 0xFu) << 36) |
            ((uint64_t)(m.metalfx_spatial_active ? 1u : 0u) << 40) |
            ((uint64_t)(fiWindowActive ? 1u : 0u) << 41) |
            ((uint64_t)(m.hdr_active ? 1u : 0u) << 42) |
            ((uint64_t)(isM4 ? 1u : 0u) << 43) |
            ((uint64_t)(m.renderer_mode & 0x3u) << 44);
        [_gpuDvfsEstimator recordReferencePassMs:(double)m.present_gpu_ms configKey:cfgKey];
        snap.gpuEffectiveMaxClockMs =
            [_gpuDvfsEstimator effectiveGpuMsForRawGpuMs:snap.gpuMs referenceMs:(double)m.present_gpu_ms];
    }
    snap.frameMs = (std::isfinite(m.cpu_ms) && m.cpu_ms > 0.0f) ? (double)m.cpu_ms : -1.0;
    snap.p99Ms = (std::isfinite(m.frametime_p99_ms) && m.frametime_p99_ms > 0.0f) ? (double)m.frametime_p99_ms : -1.0;
    snap.ramMb = m.resident_memory_mb;
    snap.thermalState = std::clamp<int32_t>(m.thermal_state, 0, 3);
    snap.localeIdentifier = [self translationLocale];
    [_perfOverlay updateWithSnapshot:snap];
}

static NSString* ControllerModeShortLabel(uint32_t mode, NSString* loc) {
    switch (mode) {
        case NEO_PS1_CTRL_AUTO:              return BMLoc(loc, @"Automatique", @"Automatic");
        case NEO_PS1_CTRL_DIGITAL:           return BMLoc(loc, @"Numérique", @"Digital");
        case NEO_PS1_CTRL_DUALSHOCK_DIGITAL: return @"DualShock (0x41)";
        case NEO_PS1_CTRL_DUALSHOCK:         return BMLoc(loc, @"DualShock analog.", @"DualShock Analog");
        case NEO_PS1_CTRL_ANALOG:            return BMLoc(loc, @"Analogique compat.", @"Analog Compat.");
        case NEO_PS1_CTRL_NONE:              return BMLoc(loc, @"Aucun", @"None");
        default:                             return BMLoc(loc, @"Automatique", @"Automatic");
    }
}

static NSString* ControllerModeFullLabel(uint32_t mode, NSString* loc) {
    switch (mode) {
        case NEO_PS1_CTRL_AUTO:              return BMLoc(loc, @"Automatique", @"Automatic");
        case NEO_PS1_CTRL_DIGITAL:           return BMLoc(loc, @"Manette PlayStation numérique", @"PlayStation Digital Controller");
        case NEO_PS1_CTRL_DUALSHOCK_DIGITAL: return BMLoc(loc, @"DualShock avec démarrage numérique", @"DualShock (Digital Startup)");
        case NEO_PS1_CTRL_DUALSHOCK:         return BMLoc(loc, @"DualShock analogique", @"DualShock Analog");
        case NEO_PS1_CTRL_ANALOG:            return BMLoc(loc, @"Contrôleur analogique compatible", @"Compatible Analog Controller");
        case NEO_PS1_CTRL_NONE:              return BMLoc(loc, @"Aucun périphérique", @"No Device");
        default:                             return BMLoc(loc, @"Automatique", @"Automatic");
    }
}

static NSString* ControllerModeDetail(uint32_t mode, NSString* loc) {
    switch (mode) {
        case NEO_PS1_CTRL_AUTO:              return BMLoc(loc, @"Base PS1 + 0x41", @"PS1 Base + 0x41");
        case NEO_PS1_CTRL_DIGITAL:           return @"SCPH-1080 (0x41)";
        case NEO_PS1_CTRL_DUALSHOCK_DIGITAL: return @"0x41 → 0x73 auto";
        case NEO_PS1_CTRL_DUALSHOCK:         return BMLoc(loc, @"Analogique 0x73", @"Analog 0x73");
        case NEO_PS1_CTRL_ANALOG:            return @"DualAnalog 0x73";
        case NEO_PS1_CTRL_NONE:              return BMLoc(loc, @"Débranché", @"Unplugged");
        default:                             return nil;
    }
}

static NSString* LeftStickDpadLabel(uint8_t mode, NSString* loc) {
    switch (mode) {
        case 1:  return BMLoc(loc, @"Forcé (toujours)", @"Forced (always)");
        case 2:  return BMLoc(loc, @"Désactivé", @"Off");
        default: return BMLoc(loc, @"Auto (jeux numériques)", @"Auto (digital games)");
    }
}

static NSString* RightStickModeShortLabel(uint32_t mode, NSString* loc) {
    switch (mode) {
        case RBBMRightStickAuto:    return BMLoc(loc, @"Automatique", @"Automatic");
        case RBBMRightStickL2R2:    return @"L2 / R2";
        case RBBMRightStickL2R2Inv: return BMLoc(loc, @"L2 / R2 inv.", @"L2 / R2 inv.");
        case RBBMRightStickL1R1:    return @"L1 / R1";
        case RBBMRightStickL1R1Inv: return BMLoc(loc, @"L1 / R1 inv.", @"L1 / R1 inv.");
        case RBBMRightStick4Axis:   return BMLoc(loc, @"4 axes (L1/R1+L2/R2)", @"4-Axis (L1/R1+L2/R2)");
        case RBBMRightStickNative:  return BMLoc(loc, @"Natif DualShock", @"Native DualShock");
        default:                    return BMLoc(loc, @"Automatique", @"Automatic");
    }
}

static NSString* RightStickModeFullLabel(uint32_t mode, NSString* loc) {
    switch (mode) {
        case RBBMRightStickAuto:    return BMLoc(loc, @"Automatique (Caméra PS1)", @"Automatic (PS1 Camera)");
        case RBBMRightStickL2R2:    return BMLoc(loc, @"Caméra L2 / R2", @"L2 / R2 Camera");
        case RBBMRightStickL2R2Inv: return BMLoc(loc, @"Caméra L2 / R2 inversée", @"L2 / R2 Camera (Inverted)");
        case RBBMRightStickL1R1:    return BMLoc(loc, @"Caméra L1 / R1", @"L1 / R1 Camera");
        case RBBMRightStickL1R1Inv: return BMLoc(loc, @"Caméra L1 / R1 inversée", @"L1 / R1 Camera (Inverted)");
        case RBBMRightStick4Axis:   return BMLoc(loc, @"4 axes (L1/R1 + L2/R2)", @"4-Axis (L1/R1 + L2/R2)");
        case RBBMRightStickNative:  return BMLoc(loc, @"Natif (DualShock uniquement)", @"Native (DualShock only)");
        default:                    return BMLoc(loc, @"Automatique (Caméra PS1)", @"Automatic (PS1 Camera)");
    }
}

static NSString* RightStickModeDetail(uint32_t mode, NSString* loc) {
    switch (mode) {
        case RBBMRightStickAuto:    return BMLoc(loc, @"Spyro→L2/R2 · SH→L1/R1 · GT→Natif", @"Spyro→L2/R2 · SH→L1/R1 · GT→Native");
        case RBBMRightStickL2R2:    return BMLoc(loc, @"Gauche = R2 · Droite = L2", @"Left = R2 · Right = L2");
        case RBBMRightStickL2R2Inv: return BMLoc(loc, @"Gauche = L2 · Droite = R2", @"Left = L2 · Right = R2");
        case RBBMRightStickL1R1:    return BMLoc(loc, @"Gauche = L1 · Droite = R1", @"Left = L1 · Right = R1");
        case RBBMRightStickL1R1Inv: return BMLoc(loc, @"Gauche = R1 · Droite = L1", @"Left = R1 · Right = L1");
        case RBBMRightStick4Axis:   return @"X = L1/R1 · Y = L2/R2";
        case RBBMRightStickNative:  return BMLoc(loc, @"Axes analogiques droits bruts", @"Raw right analog axes");
        default:                    return nil;
    }
}

- (NSString*)rightStickStatusSummary {
    NSString* loc = [self translationLocale];
    const uint32_t mode = RBBMSanitizeRightStickMode(self.rightStickCameraMode);
    if (mode == RBBMRightStickAuto) {
        const uint32_t eff = [self effectiveRightStickModeForPort:0];
        return [NSString stringWithFormat:@"Auto (%@) ›", RightStickModeShortLabel(eff, loc)];
    }
    return [RightStickModeShortLabel(mode, loc) stringByAppendingString:@" ›"];
}

- (void)applyLeftStickMode:(uint8_t)mode persist:(BOOL)persist {
    const uint8_t clamped = (mode <= 2u) ? mode : 0u;
    NeoBeetleMetalGraphicsConfig cfg = self.graphicsConfig;
    cfg.left_stick_to_dpad = clamped;
    [self applyLiveGraphicsConfig:cfg persist:NO resolutionExplicit:NO];
    if (persist && self.onControllerConfigChanged) {
        self.onControllerConfigChanged(@{
            @"event" : @"controllerConfigChanged",
            @"gameKey" : self.gameKey ?: @"",
            @"leftStickToDpad" : @(clamped),
        });
    }
}

- (void)applyRightStickMode:(uint32_t)mode persist:(BOOL)persist {
    const uint32_t sanitized = RBBMSanitizeRightStickMode(mode);
    self.rightStickCameraMode = sanitized;
    [self pushInputForPort:0];
    if (persist && self.onControllerConfigChanged) {
        self.onControllerConfigChanged(@{
            @"event" : @"controllerConfigChanged",
            @"gameKey" : self.gameKey ?: @"",
            @"rightStickCameraMode" : @(sanitized),
        });
    }
}

- (void)pushLeftStickModePage {
    if (!_menuNav) return;
    __weak __typeof__(self) weakSelf = self;
    NSString* loc = [self translationLocale];
    const uint8_t current = self.graphicsConfig.left_stick_to_dpad;
    NSArray<NSDictionary*>* opts = @[
        @{ @"mode" : @0, @"title" : BMLoc(loc, @"Automatique", @"Automatic"), @"detail" : BMLoc(loc, @"Jeux numériques (0x41)", @"Digital games (0x41)") },
        @{ @"mode" : @1, @"title" : BMLoc(loc, @"Forcé (toujours actif)", @"Forced (always on)"), @"detail" : BMLoc(loc, @"Stick gauche → Croix partout", @"Left stick → D-Pad everywhere") },
        @{ @"mode" : @2, @"title" : BMLoc(loc, @"Désactivé", @"Off"), @"detail" : BMLoc(loc, @"Stick analogique natif uniquement", @"Native analog stick only") },
    ];
    NSMutableArray* rows = [NSMutableArray array];
    for (NSDictionary* opt in opts) {
        const uint8_t mode = (uint8_t)[opt[@"mode"] unsignedIntValue];
        RBBeetleMetalMenuRow* row = [RBBeetleMetalMenuRow rowWithTitle:opt[@"title"]
                                                                detail:opt[@"detail"]
                                                           destructive:NO
                                                               handler:^{
            __typeof__(self) s = weakSelf;
            if (!s) return;
            NSString* sLoc = [s translationLocale];
            [s applyLeftStickMode:mode persist:YES];
            [s reloadMenuData];
            [s->_menuNav popViewControllerAnimated:YES];
            [s showToast:[NSString stringWithFormat:BMLoc(sLoc, @"Stick gauche : %@", @"Left stick: %@"), LeftStickDpadLabel(mode, sLoc)]];
        }];
        row.checked = (mode == current);
        [rows addObject:row];
    }
    RBBeetleMetalMenuViewController* page = [[RBBeetleMetalMenuViewController alloc] init];
    page.localeTag = loc;
    page.title = BMLoc(loc, @"Stick gauche → Croix", @"Left Stick → D-Pad");
    page.sections = @[ @{ @"title" : BMLoc(loc, @"Déplacement au stick gauche (enregistré pour ce jeu)", @"Left stick movement (saved for this game)"), @"rows" : rows } ];
    page.onResume = ^{ [weakSelf closeQuickMenuAndResume]; };
    page.onQuit = ^{ [weakSelf stopAndDismiss]; };
    [_menuNav pushViewController:page animated:YES];
}

- (void)pushRightStickModePage {
    if (!_menuNav) return;
    __weak __typeof__(self) weakSelf = self;
    NSString* loc = [self translationLocale];
    static const uint32_t kModes[] = {
        RBBMRightStickAuto,
        RBBMRightStickL2R2,
        RBBMRightStickL2R2Inv,
        RBBMRightStickL1R1,
        RBBMRightStickL1R1Inv,
        RBBMRightStick4Axis,
        RBBMRightStickNative,
    };
    const uint32_t current = RBBMSanitizeRightStickMode(self.rightStickCameraMode);
    NSMutableArray* rows = [NSMutableArray array];
    for (size_t i = 0; i < sizeof(kModes) / sizeof(kModes[0]); ++i) {
        const uint32_t mode = kModes[i];
        RBBeetleMetalMenuRow* row = [RBBeetleMetalMenuRow rowWithTitle:RightStickModeFullLabel(mode, loc)
                                                                detail:RightStickModeDetail(mode, loc)
                                                           destructive:NO
                                                               handler:^{
            __typeof__(self) s = weakSelf;
            if (!s) return;
            NSString* sLoc = [s translationLocale];
            [s applyRightStickMode:mode persist:YES];
            [s reloadMenuData];
            [s->_menuNav popViewControllerAnimated:YES];
            [s showToast:[NSString stringWithFormat:BMLoc(sLoc, @"Stick droit : %@", @"Right stick: %@"), RightStickModeShortLabel(mode, sLoc)]];
        }];
        row.checked = (mode == current);
        [rows addObject:row];
    }
    const uint32_t eff = [self effectiveRightStickModeForPort:0];
    NSString* header = [NSString stringWithFormat:BMLoc(loc, @"Actif : %@ (enregistré pour ce jeu)", @"Active: %@ (saved for this game)"),
                        RightStickModeFullLabel(eff, loc)];
    RBBeetleMetalMenuViewController* page = [[RBBeetleMetalMenuViewController alloc] init];
    page.localeTag = loc;
    page.title = BMLoc(loc, @"Stick droit → Caméra", @"Right Stick → Camera");
    page.sections = @[ @{ @"title" : header, @"rows" : rows } ];
    page.onResume = ^{ [weakSelf closeQuickMenuAndResume]; };
    page.onQuit = ^{ [weakSelf stopAndDismiss]; };
    [_menuNav pushViewController:page animated:YES];
}

- (NSString*)portStatusSummary:(uint32_t)port {
    NSString* loc = [self translationLocale];
    const uint32_t mode = (port == 0) ? self.port1ControllerMode : self.port2ControllerMode;
    NSString* base = ControllerModeShortLabel(mode, loc);
    NeoBeetleMetalPortInfo pi{};
    if ([self queryPortInfo:port outInfo:&pi] && pi.last_reply_id != 0) {
        return [NSString stringWithFormat:@"%@ (0x%02X) ›", base, (unsigned)pi.last_reply_id];
    }
    return [base stringByAppendingString:@" ›"];
}

- (void)applyPort:(uint32_t)port controllerMode:(uint32_t)mode persist:(BOOL)persist {
    if (port == 0) self.port1ControllerMode = mode;
    else if (port == 1) self.port2ControllerMode = mode;
    if (self.api && self.instance) {
        self.api->set_controller_type(self.instance, port, mode);
    }
    if (persist && self.onControllerConfigChanged) {
        self.onControllerConfigChanged(@{
            @"event" : @"controllerConfigChanged",
            @"gameKey" : self.gameKey ?: @"",
            @"port" : @(port),
            @"mode" : @(mode),
            @"port1ControllerMode" : @(self.port1ControllerMode),
            @"port2ControllerMode" : @(self.port2ControllerMode),
        });
    }
}

- (void)pushControllerModePageForPort:(uint32_t)port {
    if (!_menuNav) return;
    __weak __typeof__(self) weakSelf = self;
    NSString* loc = [self translationLocale];
    static const uint32_t kCtrlModes[] = {
        NEO_PS1_CTRL_AUTO,
        NEO_PS1_CTRL_DIGITAL,
        NEO_PS1_CTRL_DUALSHOCK_DIGITAL,
        NEO_PS1_CTRL_DUALSHOCK,
        NEO_PS1_CTRL_ANALOG,
        NEO_PS1_CTRL_NONE,
    };
    const uint32_t current = (port == 0) ? self.port1ControllerMode : self.port2ControllerMode;
    NSMutableArray* rows = [NSMutableArray array];
    for (size_t i = 0; i < sizeof(kCtrlModes) / sizeof(kCtrlModes[0]); ++i) {
        const uint32_t mode = kCtrlModes[i];
        RBBeetleMetalMenuRow* row = [RBBeetleMetalMenuRow rowWithTitle:ControllerModeFullLabel(mode, loc)
                                                                detail:ControllerModeDetail(mode, loc)
                                                           destructive:NO
                                                               handler:^{
            __typeof__(self) s = weakSelf;
            if (!s) return;
            NSString* sLoc = [s translationLocale];
            [s applyPort:port controllerMode:mode persist:YES];
            [s reloadMenuData];
            [s->_menuNav popViewControllerAnimated:YES];
            [s showToast:[NSString stringWithFormat:BMLoc(sLoc, @"Port %u : %@", @"Port %u: %@"), port + 1u, ControllerModeShortLabel(mode, sLoc)]];
        }];
        row.checked = (mode == current);
        [rows addObject:row];
    }

    NSString* header = [NSString stringWithFormat:BMLoc(loc, @"Manette Port %u (enregistré pour ce jeu)", @"Port %u Controller (saved for this game)"), port + 1u];
    NeoBeetleMetalPortInfo pi{};
    if ([self queryPortInfo:port outInfo:&pi]) {
        header = [NSString stringWithFormat:BMLoc(loc, @"Port %u · actif : %s (0x%02X, %u lectures)", @"Port %u · active: %s (0x%02X, %u polls)"),
                  port + 1u, pi.effective_name, (unsigned)pi.last_reply_id, pi.sio_poll_count];
    }

    RBBeetleMetalMenuViewController* page = [[RBBeetleMetalMenuViewController alloc] init];
    page.localeTag = loc;
    page.title = [NSString stringWithFormat:BMLoc(loc, @"Manette Port %u", @"Port %u Controller"), port + 1u];
    page.sections = @[ @{ @"title" : header, @"rows" : rows } ];
    page.onResume = ^{ [weakSelf closeQuickMenuAndResume]; };
    page.onQuit = ^{ [weakSelf stopAndDismiss]; };
    [_menuNav pushViewController:page animated:YES];
}

static NSString* AspectModeLabel(uint32_t m, NSString* loc) {
    switch (m) {
        case NEO_PS1_ASPECT_16_9:   return @"16:9";
        case NEO_PS1_ASPECT_16_10:  return @"16:10";
        case NEO_PS1_ASPECT_19_5_9: return BMLoc(loc, @"19,5:9", @"19.5:9");
        case NEO_PS1_ASPECT_20_9:   return @"20:9";
        case NEO_PS1_ASPECT_21_9:   return @"21:9";
        case NEO_PS1_ASPECT_STRETCH:return BMLoc(loc, @"Étiré", @"Stretch");
        case NEO_PS1_ASPECT_INTEGER:return BMLoc(loc, @"Échelle entière", @"Integer Scale");
        case NEO_PS1_ASPECT_AUTO_4_3:
        default:                    return @"Auto (4:3)";
    }
}

- (void)pushAspectModePage {
    if (!_menuNav) return;
    __weak __typeof__(self) weakSelf = self;
    NSString* loc = [self translationLocale];
    static const uint32_t kModes[] = {
        NEO_PS1_ASPECT_AUTO_4_3,
        NEO_PS1_ASPECT_STRETCH,
        NEO_PS1_ASPECT_16_9,
        NEO_PS1_ASPECT_16_10,
        NEO_PS1_ASPECT_19_5_9,
        NEO_PS1_ASPECT_20_9,
        NEO_PS1_ASPECT_21_9,
        NEO_PS1_ASPECT_INTEGER,
    };
    const uint32_t current = self.graphicsConfig.aspect_mode;
    NSMutableArray* rows = [NSMutableArray array];
    for (size_t i = 0; i < sizeof(kModes) / sizeof(kModes[0]); ++i) {
        const uint32_t mode = kModes[i];
        NSString* detail = (mode == NEO_PS1_ASPECT_STRETCH)
            ? BMLoc(loc, @"Plein écran", @"Full screen")
            : ((mode == NEO_PS1_ASPECT_AUTO_4_3) ? BMLoc(loc, @"Rapport natif", @"Native ratio") : nil);
        RBBeetleMetalMenuRow* row = [RBBeetleMetalMenuRow rowWithTitle:AspectModeLabel(mode, loc)
                                                                detail:detail
                                                           destructive:NO
                                                               handler:^{
            __typeof__(self) s = weakSelf;
            if (!s) return;
            NeoBeetleMetalGraphicsConfig cfg = s.graphicsConfig;
            cfg.aspect_mode = mode;
            [s applyLiveGraphicsConfig:cfg persist:YES resolutionExplicit:NO];
            [s reloadMenuData];
            [s->_menuNav popViewControllerAnimated:YES];
        }];
        row.checked = (mode == current);
        [rows addObject:row];
    }
    RBBeetleMetalMenuViewController* page = [[RBBeetleMetalMenuViewController alloc] init];
    page.localeTag = loc;
    page.title = BMLoc(loc, @"Format d’écran", @"Aspect Ratio");
    page.sections = @[ @{ @"title" : BMLoc(loc, @"Rapport d’affichage", @"Display Ratio"), @"rows" : rows } ];
    page.onResume = ^{ [weakSelf closeQuickMenuAndResume]; };
    page.onQuit = ^{ [weakSelf stopAndDismiss]; };
    [_menuNav pushViewController:page animated:YES];
}

- (void)pushFrameInterpPage {
    if (!_menuNav) return;
    __weak __typeof__(self) weakSelf = self;
    NSString* loc = [self translationLocale];
    const BOOL fiSupported = (NSClassFromString(@"MTLFXFrameInterpolatorDescriptor") != nil);
    const NeoBeetleMetalGraphicsConfig g = self.graphicsConfig;
    const BOOL fiOn = (g.frame_interp_mode != NEO_PS1_FI_OFF);
    const BOOL hz120 = (g.frame_interp_target_hz >= 100);
    const BOOL screen120 = RBFoldableSupportsProMotion120Hz(self.isViewLoaded ? self.view : nil);

    NSString* liveStatus = BMLoc(loc, @"Désactivée", @"Off");
    if (self.api && self.instance) {
        NeoBeetleMetalMetrics mm{};
        self.api->get_metrics(self.instance, &mm);
        if (mm.fi_status[0] != '\0') {
            NSString* raw = [NSString stringWithUTF8String:mm.fi_status];
            if ([raw hasPrefix:@"active:"]) liveStatus = BMLoc(loc, @"Active (MetalFX iOS 26)", @"Active (MetalFX iOS 26)");
            else if ([raw isEqualToString:@"warming_up"]) liveStatus = BMLoc(loc, @"Préparation…", @"Warming up…");
            else if ([raw isEqualToString:@"bypass:thermal"]) liveStatus = BMLoc(loc, @"En pause (thermique)", @"Paused (thermal)");
            else if ([raw isEqualToString:@"bypass:low_power"]) liveStatus = BMLoc(loc, @"En pause (économie d'énergie)", @"Paused (Low Power Mode)");
            else if ([raw isEqualToString:@"bypass:airplay"]) liveStatus = BMLoc(loc, @"En pause (écran externe)", @"Paused (external display)");
            else if ([raw isEqualToString:@"bypass:low_refresh"]) liveStatus = BMLoc(loc, @"Écran 60 Hz détecté (choisir 60 Hz)", @"60 Hz display detected (select 60 Hz)");
            else if ([raw isEqualToString:@"bypass:gpu_budget"]) liveStatus = BMLoc(loc, @"En pause (charge GPU)", @"Paused (GPU load)");
            else if ([raw isEqualToString:@"bypass:drawable_busy"]) liveStatus = BMLoc(loc, @"En pause (affichage saturé)", @"Paused (display busy)");
            else if ([raw isEqualToString:@"bypass:fmv24bpp"]) liveStatus = BMLoc(loc, @"En pause (cinématique FMV)", @"Paused (FMV cutscene)");
            else if ([raw isEqualToString:@"bypass:hdr_format"]) liveStatus = BMLoc(loc, @"Indisponible en mode HDR", @"Unavailable in HDR mode");
            else if ([raw isEqualToString:@"bypass:native_at_60hz"]) liveStatus = BMLoc(loc, @"Jeu déjà à 50/60 FPS (choisir 120 Hz)", @"Game already at 50/60 FPS (select 120 Hz)");
            else if ([raw isEqualToString:@"bypass:duplicate"]) liveStatus = BMLoc(loc, @"Image fixe", @"Static frame");
            else if ([raw hasPrefix:@"unavailable:"]) liveStatus = BMLoc(loc, @"Nécessite iOS 26+ (MetalFX)", @"Requires iOS 26+ (MetalFX)");
            else if ([raw isEqualToString:@"off"]) liveStatus = BMLoc(loc, @"Désactivée", @"Off");
            else liveStatus = raw;
        }
    }

    RBBeetleMetalMenuRow* offRow = [RBBeetleMetalMenuRow
        rowWithTitle:BMLoc(loc, @"Désactivée", @"Off")
              detail:BMLoc(loc, @"Cadence native uniquement", @"Native frame rate only")
         destructive:NO
             handler:^{
        __typeof__(self) s = weakSelf;
        if (!s) return;
        NeoBeetleMetalGraphicsConfig cfg = s.graphicsConfig;
        cfg.frame_interp_mode = NEO_PS1_FI_OFF;
        [s applyLiveGraphicsConfig:cfg persist:YES resolutionExplicit:NO];
        [s reloadMenuData];
        [s->_menuNav popViewControllerAnimated:YES];
    }];
    offRow.checked = !fiOn;

    RBBeetleMetalMenuRow* mfxFiRow = [RBBeetleMetalMenuRow
        rowWithTitle:BMLoc(loc, @"Interpolation d’images MetalFX", @"MetalFX Frame Interpolation")
              detail:(fiSupported ? BMLoc(loc, @"iOS 26+ · flux optique GPU", @"iOS 26+ · GPU optical flow")
                                  : BMLoc(loc, @"Indisponible (iOS 26+)", @"Unavailable (iOS 26+)"))
         destructive:NO
             handler:^{
        __typeof__(self) s = weakSelf;
        if (!s) return;
        if (!fiSupported) {
            [s showToast:BMLoc([s translationLocale], @"Frame Interpolation nécessite iOS 26+", @"Frame Interpolation requires iOS 26+")];
            return;
        }
        NeoBeetleMetalGraphicsConfig cfg = s.graphicsConfig;
        cfg.frame_interp_mode = NEO_PS1_FI_METALFX;
        if (cfg.frame_interp_target_hz < 60) {
            cfg.frame_interp_target_hz = screen120 ? 120 : 60;
        }
        [s applyLiveGraphicsConfig:cfg persist:YES resolutionExplicit:NO];
        [s reloadMenuData];
        [s->_menuNav popViewControllerAnimated:YES];
    }];
    mfxFiRow.checked = fiOn;

    RBBeetleMetalMenuRow* hz60Row = [RBBeetleMetalMenuRow
        rowWithTitle:@"60 Hz"
              detail:BMLoc(loc, @"Jeux 25/30 FPS → 50/60 FPS", @"25/30 FPS games → 50/60 FPS")
         destructive:NO
             handler:^{
        __typeof__(self) s = weakSelf;
        if (!s) return;
        NeoBeetleMetalGraphicsConfig cfg = s.graphicsConfig;
        cfg.frame_interp_target_hz = 60;
        [s applyLiveGraphicsConfig:cfg persist:YES resolutionExplicit:NO];
        [s reloadMenuData];
        [s->_menuNav popViewControllerAnimated:YES];
    }];
    hz60Row.checked = !hz120 || !screen120;

    RBBeetleMetalMenuRow* hz120Row = [RBBeetleMetalMenuRow
        rowWithTitle:@"120 Hz (ProMotion)"
              detail:(screen120 ? @"30→60 · 50→100 · 60→120 FPS" : RBFoldableIncompatibleIPhoneLabel(loc))
         destructive:NO
             handler:^{
        __typeof__(self) s = weakSelf;
        if (!s || !screen120) return;
        NeoBeetleMetalGraphicsConfig cfg = s.graphicsConfig;
        cfg.frame_interp_target_hz = 120;
        [s applyLiveGraphicsConfig:cfg persist:YES resolutionExplicit:NO];
        [s reloadMenuData];
        [s->_menuNav popViewControllerAnimated:YES];
    }];
    hz120Row.checked = hz120 && screen120;
    hz120Row.disabled = !screen120;

    RBBeetleMetalMenuRow* statusRow = [RBBeetleMetalMenuRow
        rowWithTitle:BMLoc(loc, @"État en direct", @"Live Status")
              detail:liveStatus
         destructive:NO
             handler:^{}];

    RBBeetleMetalMenuViewController* page = [[RBBeetleMetalMenuViewController alloc] init];
    page.localeTag = loc;
    page.title = BMLoc(loc, @"Interpolation d’images", @"Frame Interpolation");
    page.sections = @[
        @{ @"title" : BMLoc(loc, @"Interpolation d’images", @"Frame Interpolation"), @"rows" : @[ offRow, mfxFiRow ] },
        @{ @"title" : BMLoc(loc, @"Fréquence cible", @"Target Refresh Rate"), @"rows" : @[ hz60Row, hz120Row ] },
        @{ @"title" : BMLoc(loc, @"Diagnostic", @"Diagnostics"), @"rows" : @[ statusRow ] },
    ];
    page.onResume = ^{ [weakSelf closeQuickMenuAndResume]; };
    page.onQuit = ^{ [weakSelf stopAndDismiss]; };
    [_menuNav pushViewController:page animated:YES];
}

- (NSString*)resolvedLibretroSavesDir {
    if (self.libretroSavesDir.length > 0) return self.libretroSavesDir;
    if (self.savesDir.length > 0) {
        NSString* last = self.savesDir.lastPathComponent;
        if ([last isEqualToString:@"Beetle PSX HW"]) {
            return self.savesDir.stringByDeletingLastPathComponent;
        }
        return self.savesDir;
    }
    NSString* docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"";
    return [[docs stringByAppendingPathComponent:@"Libretro"] stringByAppendingPathComponent:@"Saves"];
}

- (NSString*)resolvedLibretroConfigDir {
    if (self.libretroConfigDir.length > 0) return self.libretroConfigDir;
    if (self.frontendDir.length > 0) {
        return self.frontendDir.stringByDeletingLastPathComponent;
    }
    NSString* docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"";
    return [[docs stringByAppendingPathComponent:@"Libretro"] stringByAppendingPathComponent:@"Config"];
}

- (nullable Class)hdTexturesPageClass {
    Class page = NSClassFromString(@"NeoTextureHDPage");
    SEL sel = NSSelectorFromString(@"textureViewControllerWithOptions:");
    return (page != Nil && [page respondsToSelector:sel]) ? page : nil;
}

- (NSInteger)countRecognizedHdTextureFilesInFolder:(NSString*)folderPath {
    if (folderPath.length == 0) return 0;
    NSFileManager* fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:folderPath isDirectory:&isDir] || !isDir) return 0;
    NSDirectoryEnumerator<NSString*>* en = [fm enumeratorAtPath:folderPath];
    NSInteger count = 0;
    NSString* rel = nil;
    while ((rel = [en nextObject]) != nil) {
        NSString* ext = rel.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"png"] || [ext isEqualToString:@"dds"] || [ext isEqualToString:@"ktx2"]) {
            ++count;
        }
    }
    return count;
}

- (NSDictionary*)beetleTextureStatus {
    const NeoBeetleMetalGraphicsConfig g = self.graphicsConfig;
    uint32_t applied = 0;
    if (self.api && self.instance) {
        NeoBeetleMetalMetrics mm{};
        self.api->get_metrics(self.instance, &mm);
        applied = mm.hd_textures_active;
    }
    NSString* renderer = (g.renderer_mode == NEO_PS1_RENDERER_SOFTWARE) ? @"software" : @"metal";
    NSMutableDictionary* status = [@{
        @"renderer": renderer,
        @"replace": @(g.hd_textures_enabled != 0),
        @"applied": @(applied),
    } mutableCopy];
    NSString* stem = self.gameStem;
    if (stem.length > 0) {
        NSString* folderName = [stem stringByAppendingString:@"-texture-replacements"];
        status[@"folder"] = folderName;
        NSString* savesBase = self.savesDir.length > 0
                                  ? self.savesDir
                                  : [[self resolvedLibretroSavesDir] stringByAppendingPathComponent:@"Beetle PSX HW"];
        NSInteger count = [self countRecognizedHdTextureFilesInFolder:[savesBase stringByAppendingPathComponent:folderName]];
        if (count == 0) {
            NSString* pagesName = [stem stringByAppendingString:@"-texture-replacements-pages"];
            NSInteger pagesCount = [self countRecognizedHdTextureFilesInFolder:[savesBase stringByAppendingPathComponent:pagesName]];
            if (pagesCount > 0) {
                status[@"folder"] = pagesName;
                count = pagesCount;
            }
        }
        status[@"recognized"] = @(count);
    }
    return status;
}

- (nullable NSString*)readBeetlePerGameOption:(NSString*)optionKey forGameKey:(NSString*)gameKey {
    if (optionKey.length == 0 || gameKey.length == 0) return nil;
    NSString* path = [[[self resolvedLibretroConfigDir] stringByAppendingPathComponent:@"Games"]
        stringByAppendingPathComponent:@"Beetle PSX HW.json"];
    NSData* data = [NSData dataWithContentsOfFile:path];
    id doc = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![doc isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary* games = [doc[@"games"] isKindOfClass:NSDictionary.class] ? doc[@"games"] : nil;
    NSDictionary* entry = [games[gameKey] isKindOfClass:NSDictionary.class] ? games[gameKey] : nil;
    id val = entry[optionKey];
    return [val isKindOfClass:NSString.class] ? (NSString*)val : nil;
}

- (BOOL)writeBeetlePerGameOption:(NSString*)optionKey value:(NSString*)value forGameKey:(NSString*)gameKey {
    if (optionKey.length == 0 || value.length == 0 || gameKey.length == 0) return NO;
    NSString* gamesDir = [[self resolvedLibretroConfigDir] stringByAppendingPathComponent:@"Games"];
    NSString* path = [gamesDir stringByAppendingPathComponent:@"Beetle PSX HW.json"];
    NSData* data = [NSData dataWithContentsOfFile:path];
    id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    NSMutableDictionary* doc = [parsed isKindOfClass:NSDictionary.class] ? [parsed mutableCopy] : [NSMutableDictionary dictionary];
    NSMutableDictionary* games = [doc[@"games"] isKindOfClass:NSDictionary.class]
                                     ? [doc[@"games"] mutableCopy]
                                     : [NSMutableDictionary dictionary];
    NSMutableDictionary* entry = [games[gameKey] isKindOfClass:NSDictionary.class]
                                     ? [games[gameKey] mutableCopy]
                                     : [NSMutableDictionary dictionary];
    entry[optionKey] = value;
    games[gameKey] = entry;
    doc[@"games"] = games;
    if (doc[@"version"] == nil) doc[@"version"] = @1;
    [NSFileManager.defaultManager createDirectoryAtPath:gamesDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSData* encoded = [NSJSONSerialization dataWithJSONObject:doc options:NSJSONWritingPrettyPrinted error:nil];
    return encoded != nil && [encoded writeToFile:path atomically:YES];
}

- (void)openHDTexturesCatalog {
    if (!_menuNav) return;
    Class page = [self hdTexturesPageClass];
    if (page == Nil) return;

    NSString* gameKey = self.gameKey.length > 0 ? self.gameKey : [NSString stringWithFormat:@"ps1/%@", self.romPath.lastPathComponent ?: @""];
    __weak __typeof__(self) weakSelf = self;

    NSString* (^reader)(NSString*, NSString*) = ^NSString*(NSString* key, NSString* game) {
        __typeof__(self) s = weakSelf;
        if (!s || ![game isEqualToString:gameKey]) return nil;
        NSString* stored = [s readBeetlePerGameOption:key forGameKey:gameKey];
        if (stored.length > 0) return stored;
        if ([key isEqualToString:@"beetle_psx_hw_replace_textures"] ||
            [key isEqualToString:@"beetle_psx_hw_track_textures"]) {
            return s->_hdTexturesEnabledAtomic.load(std::memory_order_acquire) ? @"enabled" : @"disabled";
        }
        return nil;
    };

    BOOL (^writer)(NSString*, NSString*, NSString*) = ^BOOL(NSString* key, NSString* value, NSString* game) {
        __typeof__(self) s = weakSelf;
        if (!s || ![game isEqualToString:gameKey]) return NO;
        const BOOL ok = [s writeBeetlePerGameOption:key value:value forGameKey:gameKey];
        if ([key isEqualToString:@"beetle_psx_hw_replace_textures"]) {
            const uint8_t wantOn = [value isEqualToString:@"enabled"] ? 1 : 0;
            dispatch_async(dispatch_get_main_queue(), ^{
                __typeof__(self) strong = weakSelf;
                if (!strong || strong->_closing) return;
                NeoBeetleMetalGraphicsConfig cfg = strong.graphicsConfig;
                cfg.hd_textures_enabled = wantOn;
                [strong applyLiveGraphicsConfig:cfg persist:NO resolutionExplicit:NO];
                if (strong.api && strong.instance) {
                    strong.api->reload_hd_textures(strong.instance);
                }
            });
        }
        return ok;
    };

    NSMutableDictionary* arguments = [@{
        @"system": @"ps1",
        @"engine": @"beetle",
        @"libretroCore": @"mednafen_psx_hw",
        @"libretroSaves": [self resolvedLibretroSavesDir],
        @"libretroConfig": [self resolvedLibretroConfigDir],
        @"gamePath": self.romPath ?: @"",
        @"gameKey": gameKey,
        @"title": [self translationGameTitle],
        @"inGame": @YES,
        @"locale": [self translationLocale],
        @"sessionReader": reader,
        @"sessionWriter": writer,
        @"engineStatus": ^NSDictionary* {
            __typeof__(self) s = weakSelf;
            return s ? [s beetleTextureStatus] : nil;
        },
    } mutableCopy];
    if (_discSerial.length > 0) {
        arguments[@"gameID"] = _discSerial;
    }

    UIViewController* vc = ((UIViewController* (*)(id, SEL, NSDictionary*))objc_msgSend)(
        page, NSSelectorFromString(@"textureViewControllerWithOptions:"), arguments);
    if (vc != nil) {
        _pendingHdReloadOnMenuReturn = YES;
        [_menuNav pushViewController:vc animated:YES];
    }
}

- (NSArray<NSDictionary*>*)buildSkinPageSections {
    __weak __typeof__(self) weakSelf = self;
    NSString* loc = [self translationLocale];
    BeetleMetalSkinOverlay* overlay = [self ensureSkinOverlayLoaded];
    NSArray<NSDictionary<NSString*, id>*>* installed =
        [BeetleMetalSkinOverlay installedPlayStationSkinsInDirectory:self.skinsDir];
    const BOOL gameScope = _skinScopeGame && self.gameKey.length > 0;
    NSString* selPortrait = [overlay selectedSkinIdForOrientation:@"portrait" gameScope:gameScope];
    NSString* selLandscape = [overlay selectedSkinIdForOrientation:@"landscape" gameScope:gameScope];
    const CGFloat opacity = overlay.configuredOpacity;

    NSMutableArray* sections = [NSMutableArray array];
    if (self.gameKey.length > 0) {
        RBBeetleMetalMenuRow* scopeRow = [RBBeetleMetalMenuRow
            rowWithTitle:BMLoc(loc, @"Portée du réglage", @"Scope")
                  detail:(gameScope ? BMLoc(loc, @"Ce jeu uniquement", @"This game only")
                                    : BMLoc(loc, @"Toute la console PlayStation", @"All PlayStation games"))
             destructive:NO
                 handler:^{
            __typeof__(self) s = weakSelf;
            if (!s) return;
            s->_skinScopeGame = !s->_skinScopeGame;
            UIViewController* top = s->_menuNav.topViewController;
            if ([top isKindOfClass:RBBeetleMetalMenuViewController.class]) {
                RBBeetleMetalMenuViewController* p = (RBBeetleMetalMenuViewController*)top;
                p.sections = [s buildSkinPageSections];
                [p.tableView reloadData];
            }
        }];
        [sections addObject:@{ @"title" : BMLoc(loc, @"Application", @"Applies To"), @"rows" : @[ scopeRow ] }];
    }

    auto makeOrientationRows = ^NSArray*(NSString* orientation, NSString* selectedId) {
        NSMutableArray* rows = [NSMutableArray array];
        RBBeetleMetalMenuRow* defRow = [RBBeetleMetalMenuRow
            rowWithTitle:BMLoc(loc, @"Manette par défaut RewindBox", @"RewindBox Default Controller")
                  detail:BMLoc(loc, @"Contrôles tactiles intégrés", @"Built-in touch controls")
             destructive:NO
                 handler:^{
            __typeof__(self) s = weakSelf;
            if (!s) return;
            const BOOL gScope = s->_skinScopeGame && s.gameKey.length > 0;
            [[s ensureSkinOverlayLoaded] setSkinId:@"default" forOrientation:orientation gameScope:gScope];
            [s syncSessionOrientation];
            [s applyOverlayLayout];
            [s reloadMenuData];
            UIViewController* top = s->_menuNav.topViewController;
            if ([top isKindOfClass:RBBeetleMetalMenuViewController.class]) {
                RBBeetleMetalMenuViewController* p = (RBBeetleMetalMenuViewController*)top;
                p.sections = [s buildSkinPageSections];
                [p.tableView reloadData];
            }
        }];
        defRow.checked = [selectedId isEqualToString:@"default"];
        [rows addObject:defRow];

        for (NSDictionary<NSString*, id>* skin in installed) {
            if (![skin[orientation] boolValue]) continue;
            NSString* ident = skin[@"id"];
            NSString* name = skin[@"name"] ?: ident;
            NSString* author = skin[@"author"];
            RBBeetleMetalMenuRow* row = [RBBeetleMetalMenuRow
                rowWithTitle:name
                      detail:(author.length > 0 ? [NSString stringWithFormat:BMLoc(loc, @"Par %@", @"By %@"), author] : nil)
                 destructive:NO
                     handler:^{
                __typeof__(self) s = weakSelf;
                if (!s) return;
                const BOOL gScope = s->_skinScopeGame && s.gameKey.length > 0;
                [[s ensureSkinOverlayLoaded] setSkinId:ident forOrientation:orientation gameScope:gScope];
                [s syncSessionOrientation];
                [s applyOverlayLayout];
                [s reloadMenuData];
                UIViewController* top = s->_menuNav.topViewController;
                if ([top isKindOfClass:RBBeetleMetalMenuViewController.class]) {
                    RBBeetleMetalMenuViewController* p = (RBBeetleMetalMenuViewController*)top;
                    p.sections = [s buildSkinPageSections];
                    [p.tableView reloadData];
                }
            }];
            row.checked = [selectedId isEqualToString:ident];
            [rows addObject:row];
        }
        return rows;
    };

    [sections addObject:@{
        @"title" : BMLoc(loc, @"Skin Portrait", @"Portrait Skin"),
        @"rows" : makeOrientationRows(@"portrait", selPortrait),
    }];
    [sections addObject:@{
        @"title" : BMLoc(loc, @"Skin Paysage", @"Landscape Skin"),
        @"rows" : makeOrientationRows(@"landscape", selLandscape),
    }];

    static const double kOpacities[] = { 0.35, 0.55, 0.70, 0.85, 1.00 };
    NSMutableArray* opRows = [NSMutableArray array];
    for (size_t i = 0; i < sizeof(kOpacities) / sizeof(kOpacities[0]); ++i) {
        const double val = kOpacities[i];
        RBBeetleMetalMenuRow* row = [RBBeetleMetalMenuRow
            rowWithTitle:[NSString stringWithFormat:BMLoc(loc, @"%d %%", @"%d%%"), (int)std::lround(val * 100.0)]
                  detail:nil
             destructive:NO
                 handler:^{
            __typeof__(self) s = weakSelf;
            if (!s) return;
            const BOOL gScope = s->_skinScopeGame && s.gameKey.length > 0;
            [[s ensureSkinOverlayLoaded] setOpacity:(CGFloat)val gameScope:gScope];
            [s applyOverlayLayout];
            [s reloadMenuData];
            UIViewController* top = s->_menuNav.topViewController;
            if ([top isKindOfClass:RBBeetleMetalMenuViewController.class]) {
                RBBeetleMetalMenuViewController* p = (RBBeetleMetalMenuViewController*)top;
                p.sections = [s buildSkinPageSections];
                [p.tableView reloadData];
            }
        }];
        row.checked = (std::fabs((double)opacity - val) < 0.08);
        [opRows addObject:row];
    }
    [sections addObject:@{ @"title" : BMLoc(loc, @"Opacité des contrôles", @"Controls Opacity"), @"rows" : opRows }];

    if (installed.count == 0) {
        RBBeetleMetalMenuRow* hint = [RBBeetleMetalMenuRow
            rowWithTitle:BMLoc(loc, @"Installer d’autres skins", @"Install More Skins")
                  detail:BMLoc(loc, @"Consoles › PlayStation › Skins (catalogue unifié)", @"Consoles › PlayStation › Skins (unified catalog)")
             destructive:NO
                 handler:^{}];
        [sections addObject:@{ @"title" : BMLoc(loc, @"Catalogue de skins", @"Skin Catalog"), @"rows" : @[ hint ] }];
    }
    return sections;
}

- (void)pushSkinsPage {
    if (!_menuNav) return;
    __weak __typeof__(self) weakSelf = self;
    NSString* loc = [self translationLocale];
    RBBeetleMetalMenuViewController* page = [[RBBeetleMetalMenuViewController alloc] init];
    page.localeTag = loc;
    page.title = BMLoc(loc, @"Skins & Overlays", @"Skins & Overlays");
    page.sections = [self buildSkinPageSections];
    page.onResume = ^{ [weakSelf closeQuickMenuAndResume]; };
    page.onQuit = ^{ [weakSelf stopAndDismiss]; };
    [_menuNav pushViewController:page animated:YES];
}

- (NSArray<NSDictionary*>*)buildSlangPageSections {
    __weak __typeof__(self) weakSelf = self;
    NSString* loc = [self translationLocale];
    NSMutableArray* sections = [NSMutableArray array];
    const BOOL gameScope = _shaderScopeGame && self.gameKey.length > 0;
    NSString* activeId = _slangHost.activePresetId;

    NSMutableArray* statusRows = [NSMutableArray array];
    if (self.gameKey.length > 0) {
        [statusRows addObject:[RBBeetleMetalMenuRow
            rowWithTitle:BMLoc(loc, @"Portée du réglage", @"Scope")
                  detail:(gameScope ? BMLoc(loc, @"Ce jeu uniquement", @"This game only")
                                    : BMLoc(loc, @"Toute la console PlayStation", @"All PlayStation games"))
             destructive:NO
                 handler:^{
            __typeof__(self) s = weakSelf;
            if (!s) return;
            s->_shaderScopeGame = !s->_shaderScopeGame;
            UIViewController* top = s->_menuNav.topViewController;
            if ([top isKindOfClass:RBBeetleMetalMenuViewController.class]) {
                RBBeetleMetalMenuViewController* p = (RBBeetleMetalMenuViewController*)top;
                p.sections = [s buildSlangPageSections];
                [p.tableView reloadData];
            }
        }]];
    }
    RBBeetleMetalMenuRow* offRow = [RBBeetleMetalMenuRow
        rowWithTitle:BMLoc(loc, @"Aucun (shaders Metal natifs)", @"None (native Metal shaders)")
              detail:(_slangHost.compiling ? BMLoc(loc, @"Compilation Slang en cours…", @"Compiling Slang shader…") : _slangHost.lastErrorMessage)
         destructive:NO
             handler:^{
        __typeof__(self) s = weakSelf;
        if (!s || !s->_slangHost) return;
        const BOOL gScope = s->_shaderScopeGame && s.gameKey.length > 0;
        [s->_slangHost disableShaderWithGameScope:gScope];
    }];
    offRow.checked = (activeId.length == 0);
    [statusRows addObject:offRow];
    [sections addObject:@{ @"title" : BMLoc(loc, @"Shader Slang actif", @"Active Slang Shader"), @"rows" : statusRows }];

    NSArray<NSDictionary<NSString*, NSString*>*>* installed = [_slangHost installedPresets];
    if (installed.count > 0) {
        NSMutableArray* instRows = [NSMutableArray array];
        for (NSDictionary<NSString*, NSString*>* item in installed) {
            NSString* pid = item[@"id"];
            NSString* name = item[@"name"] ?: pid;
            NSString* cat = item[@"category"];
            RBBeetleMetalMenuRow* row = [RBBeetleMetalMenuRow
                rowWithTitle:name
                      detail:cat
                 destructive:NO
                     handler:^{
                __typeof__(self) s = weakSelf;
                if (!s || !s->_slangHost) return;
                const BOOL gScope = s->_shaderScopeGame && s.gameKey.length > 0;
                [s->_slangHost activateInstalledPreset:pid gameScope:gScope];
            }];
            row.checked = [activeId isEqualToString:pid];
            [instRows addObject:row];
        }
        [sections addObject:@{ @"title" : BMLoc(loc, @"Installés (partagés Libretro)", @"Installed (shared with Libretro)"), @"rows" : instRows }];
    }

    NSArray<NSString*>* categories = [_slangHost catalogCategories];
    if (categories.count > 0) {
        NSMutableArray* catRows = [NSMutableArray array];
        for (NSString* cat in categories) {
            [catRows addObject:[RBBeetleMetalMenuRow
                rowWithTitle:cat.capitalizedString
                      detail:BMLoc(loc, @"Catalogue unifié ›", @"Unified catalog ›")
                 destructive:NO
                     handler:^{
                [weakSelf pushSlangCategoryPage:cat];
            }]];
        }
        [sections addObject:@{ @"title" : BMLoc(loc, @"Catalogue unifié (slang-shaders)", @"Unified Catalog (slang-shaders)"), @"rows" : catRows }];
    }
    return sections;
}

- (void)pushSlangCategoryPage:(NSString*)category {
    if (!_menuNav || !_slangHost) return;
    __weak __typeof__(self) weakSelf = self;
    NSString* loc = [self translationLocale];
    NSArray<NSDictionary<NSString*, id>*>* entries = [_slangHost catalogEntriesInCategory:category];
    NSString* activeId = _slangHost.activePresetId;
    NSMutableArray* rows = [NSMutableArray array];
    const NSUInteger cap = std::min<NSUInteger>(entries.count, 120u);
    for (NSUInteger i = 0; i < cap; ++i) {
        NSDictionary<NSString*, id>* entry = entries[i];
        NSString* pid = entry[@"id"];
        NSString* name = entry[@"name"] ?: pid;
        const BOOL installed = [entry[@"installed"] boolValue];
        const BOOL installing = [entry[@"installing"] boolValue];
        NSString* detail = installing ? BMLoc(loc, @"Téléchargement…", @"Downloading…")
                                      : (installed ? BMLoc(loc, @"Installé", @"Installed")
                                                   : BMLoc(loc, @"Télécharger & activer", @"Download & enable"));
        RBBeetleMetalMenuRow* row = [RBBeetleMetalMenuRow
            rowWithTitle:name
                  detail:detail
             destructive:NO
                 handler:^{
            __typeof__(self) s = weakSelf;
            if (!s || !s->_slangHost) return;
            const BOOL gScope = s->_shaderScopeGame && s.gameKey.length > 0;
            [s->_slangHost installAndActivateCatalogId:pid gameScope:gScope];
            [s->_menuNav popViewControllerAnimated:YES];
        }];
        row.checked = [activeId isEqualToString:pid];
        [rows addObject:row];
    }
    RBBeetleMetalMenuViewController* page = [[RBBeetleMetalMenuViewController alloc] init];
    page.localeTag = loc;
    page.title = category.capitalizedString;
    page.sections = @[ @{ @"title" : BMLoc(loc, @"Presets Slang vérifiés", @"Verified Slang Presets"), @"rows" : rows } ];
    page.onResume = ^{ [weakSelf closeQuickMenuAndResume]; };
    page.onQuit = ^{ [weakSelf stopAndDismiss]; };
    [_menuNav pushViewController:page animated:YES];
}

- (void)pushSlangShadersPage {
    if (!_menuNav || !_slangHost) return;
    __weak __typeof__(self) weakSelf = self;
    NSString* loc = [self translationLocale];
    RBBeetleMetalMenuViewController* page = [[RBBeetleMetalMenuViewController alloc] init];
    page.localeTag = loc;
    page.title = BMLoc(loc, @"Shaders Slang", @"Slang Shaders");
    page.sections = [self buildSlangPageSections];
    page.onResume = ^{ [weakSelf closeQuickMenuAndResume]; };
    page.onQuit = ^{ [weakSelf stopAndDismiss]; };
    [_menuNav pushViewController:page animated:YES];
}

- (NSArray<NSDictionary*>*)buildMenuSections {
    __weak __typeof__(self) weakSelf = self;
    NSString* loc = [self translationLocale];

    auto scaleName = ^NSString*(uint32_t s) {
        if (s % 100 == 0) return [NSString stringWithFormat:@"%u×", s / 100u];
        return [NSString stringWithFormat:@"%.2f×", double(s) / 100.0];
    };
    auto texFilterName = ^NSString*(uint32_t f) {
        NSArray<NSString*>* names = @[ @"Nearest", BMLoc(loc, @"Bilinéaire", @"Bilinear"), @"3-Point", @"SABR", @"xBR", @"xBRZ", @"JINC2" ];
        return (f < names.count) ? names[f] : @"Nearest";
    };
    auto postFilterName = ^NSString*(uint32_t f) {
        NSArray<NSString*>* names = @[ BMLoc(loc, @"Aucun", @"None"), @"FSR 1", @"CAS", @"FXAA", @"Anime4K", @"CRT" ];
        return (f < names.count) ? names[f] : BMLoc(loc, @"Aucun", @"None");
    };
    auto smaaName = ^NSString*(uint32_t p) {
        NSArray<NSString*>* names = @[ BMLoc(loc, @"Désactivé", @"Off"), BMLoc(loc, @"Bas", @"Low"), BMLoc(loc, @"Moyen", @"Medium"), BMLoc(loc, @"Élevé", @"High"), @"Ultra" ];
        return (p < names.count) ? names[p] : BMLoc(loc, @"Désactivé", @"Off");
    };

    NSArray* sessionRows = @[
        [RBBeetleMetalMenuRow rowWithTitle:BMLoc(loc, @"Reprendre la partie", @"Resume Game") detail:nil destructive:NO handler:^{
            [weakSelf closeQuickMenuAndResume];
        }],
        [RBBeetleMetalMenuRow rowWithTitle:BMLoc(loc, @"Quitter le jeu", @"Quit Game") detail:nil destructive:YES handler:^{
            [weakSelf stopAndDismiss];
        }],
    ];

    const BOOL hardcoreBlocked = (_achievements != nil && _achievements.hardcoreRestrictionsActive);
    int occupiedSlots = 0;
    for (int slot = 1; slot <= kBeetleMetalStateSlots; ++slot) {
        if ([self existingStatePathForSlot:slot] != nil) ++occupiedSlots;
    }
    NSString* quickDetail = [self stateDateDetailForSlot:0];
    NSString* slotsDetail = [NSString stringWithFormat:@"%d / %d ›", occupiedSlots, kBeetleMetalStateSlots];
    NSArray* stateRows = @[
        [RBBeetleMetalMenuRow rowWithTitle:BMLoc(loc, @"Sauvegarde rapide", @"Quick Save")
                                    detail:quickDetail
                               destructive:NO
                                   handler:^{
            [weakSelf performSaveStateSlot:0 closeMenu:YES];
        }],
        [RBBeetleMetalMenuRow rowWithTitle:BMLoc(loc, @"Charger sauvegarde rapide", @"Load Quick Save")
                                    detail:(hardcoreBlocked ? BMLoc(loc, @"Bloqué (Hardcore)", @"Blocked (Hardcore)") : quickDetail)
                               destructive:NO
                                   handler:^{
            [weakSelf performLoadStateSlot:0 closeMenu:YES];
        }],
        [RBBeetleMetalMenuRow rowWithTitle:BMLoc(loc, @"Sauvegarder dans un slot", @"Save to Slot")
                                    detail:slotsDetail
                               destructive:NO
                                   handler:^{
            [weakSelf pushStateSlotsPageSaving:YES];
        }],
        [RBBeetleMetalMenuRow rowWithTitle:BMLoc(loc, @"Charger une sauvegarde", @"Load State")
                                    detail:(hardcoreBlocked ? BMLoc(loc, @"Bloqué (Hardcore)", @"Blocked (Hardcore)") : slotsDetail)
                               destructive:NO
                                   handler:^{
            [weakSelf pushStateSlotsPageSaving:NO];
        }],
    ];

    const NeoBeetleMetalGraphicsConfig g = self.graphicsConfig;
    NSArray* gfxRows = @[
        [RBBeetleMetalMenuRow rowWithTitle:BMLoc(loc, @"Résolution interne", @"Internal Resolution")
                                    detail:scaleName(g.resolution_scale_x100)
                               destructive:NO
                                   handler:^{
            __typeof__(self) s = weakSelf;
            if (!s) return;
            static const uint32_t kScales[] = { 100, 200, 400, 800, 1600 };
            NeoBeetleMetalGraphicsConfig cfg = s.graphicsConfig;
            uint32_t next = 400;
            for (size_t i = 0; i < 5; ++i) {
                if (cfg.resolution_scale_x100 <= kScales[i]) {
                    next = kScales[(i + 1) % 5];
                    break;
                }
            }
            cfg.resolution_scale_x100 = next;
            [s applyLiveGraphicsConfig:cfg persist:YES resolutionExplicit:YES];
            [s reloadMenuData];
        }],
        [RBBeetleMetalMenuRow rowWithTitle:BMLoc(loc, @"Format d’écran", @"Aspect Ratio")
                                    detail:[AspectModeLabel(g.aspect_mode, loc) stringByAppendingString:@" ›"]
                               destructive:NO
                                   handler:^{
            [weakSelf pushAspectModePage];
        }],
        [RBBeetleMetalMenuRow rowWithTitle:BMLoc(loc, @"Lissage adaptatif", @"Adaptive Smoothing")
                                    detail:(g.adaptive_smoothing ? BMLoc(loc, @"Activé", @"On") : BMLoc(loc, @"Désactivé", @"Off"))
                               destructive:NO
                                   handler:^{
            __typeof__(self) s = weakSelf;
            if (!s) return;
            NeoBeetleMetalGraphicsConfig cfg = s.graphicsConfig;
            cfg.adaptive_smoothing = cfg.adaptive_smoothing ? 0 : 1;
            [s applyLiveGraphicsConfig:cfg persist:YES resolutionExplicit:NO];
            [s reloadMenuData];
        }],
        [RBBeetleMetalMenuRow rowWithTitle:BMLoc(loc, @"Filtre textures", @"Texture Filter")
                                    detail:texFilterName(g.texture_filter)
                               destructive:NO
                                   handler:^{
            __typeof__(self) s = weakSelf;
            if (!s) return;
            NeoBeetleMetalGraphicsConfig cfg = s.graphicsConfig;
            cfg.texture_filter = (cfg.texture_filter + 1u) % 7u;
            [s applyLiveGraphicsConfig:cfg persist:YES resolutionExplicit:NO];
            [s reloadMenuData];
        }],
        [RBBeetleMetalMenuRow rowWithTitle:BMLoc(loc, @"Post-filtre Metal", @"Metal Post-Filter")
                                    detail:postFilterName(g.post_filter)
                               destructive:NO
                                   handler:^{
            __typeof__(self) s = weakSelf;
            if (!s) return;
            NeoBeetleMetalGraphicsConfig cfg = s.graphicsConfig;
            cfg.post_filter = (cfg.post_filter + 1u) % 6u;
            [s applyLiveGraphicsConfig:cfg persist:YES resolutionExplicit:NO];
            [s reloadMenuData];
        }],
        [RBBeetleMetalMenuRow rowWithTitle:BMLoc(loc, @"Shaders Slang (Catalogue)", @"Slang Shaders (Catalog)")
                                    detail:(_slangHost.compiling
                                                ? BMLoc(loc, @"Compilation… ›", @"Compiling… ›")
                                                : [(_slangHost.activePresetName ?: BMLoc(loc, @"Aucun", @"None")) stringByAppendingString:@" ›"])
                               destructive:NO
                                   handler:^{
            [weakSelf pushSlangShadersPage];
        }],
        [RBBeetleMetalMenuRow rowWithTitle:BMLoc(loc, @"Anti-aliasing SMAA", @"SMAA Anti-Aliasing")
                                    detail:smaaName(g.smaa_preset)
                               destructive:NO
                                   handler:^{
            __typeof__(self) s = weakSelf;
            if (!s) return;
            NeoBeetleMetalGraphicsConfig cfg = s.graphicsConfig;
            cfg.smaa_preset = (cfg.smaa_preset + 1u) % 5u;
            [s applyLiveGraphicsConfig:cfg persist:YES resolutionExplicit:NO];
            [s reloadMenuData];
        }],
        [RBBeetleMetalMenuRow rowWithTitle:@"MetalFX Spatial"
                                    detail:(g.metalfx_spatial ? BMLoc(loc, @"Activé", @"On") : BMLoc(loc, @"Désactivé", @"Off"))
                               destructive:NO
                                   handler:^{
            __typeof__(self) s = weakSelf;
            if (!s) return;
            BOOL mfxOk = NO;
            if (@available(iOS 16.0, *)) {
                id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
                mfxOk = (dev != nil && [MTLFXSpatialScalerDescriptor supportsDevice:dev]);
            }
            if (!mfxOk) {
                [s showToast:BMLoc([s translationLocale], @"MetalFX Spatial indisponible sur cet appareil", @"MetalFX Spatial is unavailable on this device")];
                return;
            }
            NeoBeetleMetalGraphicsConfig cfg = s.graphicsConfig;
            cfg.metalfx_spatial = cfg.metalfx_spatial ? 0 : 1;
            [s applyLiveGraphicsConfig:cfg persist:YES resolutionExplicit:NO];
            [s reloadMenuData];
        }],
        [RBBeetleMetalMenuRow rowWithTitle:BMLoc(loc, @"Interpolation d’images", @"Frame Interpolation")
                                    detail:(g.frame_interp_mode != NEO_PS1_FI_OFF
                                                ? [NSString stringWithFormat:@"MetalFX · %u Hz ›",
                                                   g.frame_interp_target_hz >= 100 ? 120u : 60u]
                                                : BMLoc(loc, @"Désactivée ›", @"Off ›"))
                               destructive:NO
                                   handler:^{
            [weakSelf pushFrameInterpPage];
        }],
        [RBBeetleMetalMenuRow rowWithTitle:BMLoc(loc, @"HUD Performance", @"Performance HUD")
                                    detail:(g.show_hud ? BMLoc(loc, @"Affiché", @"Visible") : BMLoc(loc, @"Masqué", @"Hidden"))
                               destructive:NO
                                   handler:^{
            __typeof__(self) s = weakSelf;
            if (!s) return;
            NeoBeetleMetalGraphicsConfig cfg = s.graphicsConfig;
            cfg.show_hud = cfg.show_hud ? 0 : 1;
            [s applyLiveGraphicsConfig:cfg persist:YES resolutionExplicit:NO];
            [s reloadMenuData];
        }],
    ];

    NSMutableArray* sysRows = [NSMutableArray array];
    if (self.api && self.instance) {
        const uint32_t discCount = self.api->disc_get_count(self.instance);
        if (discCount > 1) {
            const uint32_t curDisc = self.api->disc_get_index(self.instance);
            const uint32_t nextDisc = (curDisc + 1u) % discCount;
            [sysRows addObject:[RBBeetleMetalMenuRow
                rowWithTitle:BMLoc(loc, @"Changer de disque", @"Switch Disc")
                      detail:[NSString stringWithFormat:@"%u / %u", curDisc + 1u, discCount]
                 destructive:NO
                     handler:^{
                __typeof__(self) s = weakSelf;
                if (!s || !s.api || !s.instance) return;
                s.api->disc_set_index(s.instance, nextDisc);
                [s closeQuickMenuAndResume];
                [s showToast:[NSString stringWithFormat:BMLoc([s translationLocale], @"Disque %u / %u", @"Disc %u / %u"), nextDisc + 1u, discCount]];
            }]];
        }
    }
    NSString* trGameId = [self translationGameId];
    NSString* trSummary = RBTranslationMenuSummary(trGameId, loc);
    [sysRows addObject:[RBBeetleMetalMenuRow
        rowWithTitle:RBTranslationMenuTitle(loc)
              detail:(trSummary.length > 0 ? [trSummary stringByAppendingString:@" ›"] : @"›")
         destructive:NO
             handler:^{
        __typeof__(self) s = weakSelf;
        if (!s || !s->_translationSession || !s->_menuNav) return;
        UIViewController* trVC = [s->_translationSession
            makeSettingsViewControllerWithOnDismiss:^{
                __typeof__(self) inner = weakSelf;
                if (inner) [inner reloadMenuData];
            }
            onCloseAndResume:^{
                __typeof__(self) inner = weakSelf;
                if (inner) [inner closeQuickMenuAndResume];
            }];
        if (trVC) {
            [s->_menuNav pushViewController:trVC animated:YES];
        }
    }]];
    [sysRows addObject:[RBBeetleMetalMenuRow
        rowWithTitle:RBRecordingMenuTitle(loc)
              detail:[RBRecordingMenuSummary(loc) stringByAppendingString:@" ›"]
         destructive:NO
             handler:^{
        __typeof__(self) s = weakSelf;
        if (!s || !s->_menuNav) return;
        UIViewController* recVC = [RBRecordingMenuViewController
            controllerForEngine:@"Beetle"
                         locale:[s translationLocale]
               onCloseAndResume:^{
                   __typeof__(self) inner = weakSelf;
                   if (inner) [inner closeQuickMenuAndResume];
               }];
        [s->_menuNav pushViewController:recVC animated:YES];
    }]];
    NSString* raTitle = RBAchievementMenuTitle(loc);
    NSString* raDetail = _achievements
        ? [(_achievements.statusSummary ?: @"") stringByAppendingString:@" ›"]
        : BMLoc(loc, @"Désactivé", @"Disabled");
    [sysRows addObject:[RBBeetleMetalMenuRow rowWithTitle:raTitle
                                                   detail:raDetail
                                              destructive:NO
                                                  handler:^{
        __typeof__(self) s = weakSelf;
        if (!s || !s->_achievements || !s->_menuNav) return;
        NSArray<NSDictionary*>* items = [s->_achievements snapshotAchievementItems];
        UIViewController* raVC = RBAchievementCreateListController(
            s.gameTitle ?: @"", s->_achievements.statusSummary, items, [s translationLocale], ^{
                __typeof__(self) inner = weakSelf;
                if (inner) [inner closeQuickMenuAndResume];
            });
        [s->_menuNav pushViewController:raVC animated:YES];
    }]];
    NSString* activeSkinLabel = _skinOverlay.activeSkinName ?: BMLoc(loc, @"Par défaut", @"Default");
    [sysRows addObject:[RBBeetleMetalMenuRow rowWithTitle:BMLoc(loc, @"Skins & Overlays", @"Skins & Overlays")
                                                   detail:[activeSkinLabel stringByAppendingString:@" ›"]
                                              destructive:NO
                                                  handler:^{
        [weakSelf pushSkinsPage];
    }]];
    if ([self hdTexturesPageClass] != Nil) {
        NSString* hdTitle = BMLoc(loc, @"Textures HD", @"HD Textures");
        SEL textSel = NSSelectorFromString(@"text:locale:");
        Class hdPage = [self hdTexturesPageClass];
        if ([hdPage respondsToSelector:textSel]) {
            NSString* locTitle = ((NSString* (*)(id, SEL, NSString*, NSString*))objc_msgSend)(
                hdPage, textSel, @"title", loc);
            if (locTitle.length > 0) hdTitle = locTitle;
        }
        NSString* hdDetail = (g.hd_textures_enabled != 0)
            ? BMLoc(loc, @"Catalogue · Activé ›", @"Catalog · On ›")
            : BMLoc(loc, @"Catalogue · Désactivé ›", @"Catalog · Off ›");
        [sysRows addObject:[RBBeetleMetalMenuRow rowWithTitle:hdTitle
                                                       detail:hdDetail
                                                  destructive:NO
                                                      handler:^{
            [weakSelf openHDTexturesCatalog];
        }]];
    }
    [sysRows addObject:[RBBeetleMetalMenuRow rowWithTitle:BMLoc(loc, @"Recharger textures HD", @"Reload HD Textures") detail:nil destructive:NO handler:^{
        __typeof__(self) s = weakSelf;
        if (!s || !s.api || !s.instance) return;
        s.api->reload_hd_textures(s.instance);
        [s closeQuickMenuAndResume];
        [s showToast:BMLoc([s translationLocale], @"Textures HD rechargées", @"HD textures reloaded")];
    }]];
    NSString* cheatsDetail = hardcoreBlocked
        ? BMLoc(loc, @"Bloqué (Hardcore) ›", @"Blocked (Hardcore) ›")
        : (_cheatManager.enabledCount > 0
               ? [NSString stringWithFormat:BMLoc(loc, @"%lu actif(s) ›", @"%lu active ›"), (unsigned long)_cheatManager.enabledCount]
               : BMLoc(loc, @"Catalogue PS1 ›", @"PS1 Catalog ›"));
    [sysRows addObject:[RBBeetleMetalMenuRow rowWithTitle:BMLoc(loc, @"Codes de triche", @"Cheats")
                                                   detail:cheatsDetail
                                              destructive:NO
                                                  handler:^{
        __typeof__(self) s = weakSelf;
        if (!s || !s->_cheatManager || !s->_menuNav) return;
        UIViewController* vc = [s->_cheatManager makeCheatListViewControllerWithResumeHandler:^{
            __typeof__(self) inner = weakSelf;
            if (inner) [inner closeQuickMenuAndResume];
        }];
        if (vc) {
            [s->_menuNav pushViewController:vc animated:YES];
        }
    }]];
    [sysRows addObject:[RBBeetleMetalMenuRow rowWithTitle:BMLoc(loc, @"Réinitialiser la console", @"Reset Console") detail:nil destructive:NO handler:^{
        __typeof__(self) s = weakSelf;
        if (!s || !s.api || !s.instance) return;
        s.api->reset(s.instance);
        [s->_cheatManager reapplyEnabledCheats];
        [s->_achievements notifyReset];
        [s closeQuickMenuAndResume];
    }]];

    NSArray* ctrlRows = @[
        [RBBeetleMetalMenuRow rowWithTitle:BMLoc(loc, @"Manette Port 1", @"Port 1 Controller")
                                    detail:[self portStatusSummary:0]
                               destructive:NO
                                   handler:^{
            [weakSelf pushControllerModePageForPort:0];
        }],
        [RBBeetleMetalMenuRow rowWithTitle:BMLoc(loc, @"Manette Port 2", @"Port 2 Controller")
                                    detail:[self portStatusSummary:1]
                               destructive:NO
                                   handler:^{
            [weakSelf pushControllerModePageForPort:1];
        }],
        [RBBeetleMetalMenuRow rowWithTitle:BMLoc(loc, @"Stick gauche → Croix", @"Left Stick → D-Pad")
                                    detail:[LeftStickDpadLabel(g.left_stick_to_dpad, loc) stringByAppendingString:@" ›"]
                               destructive:NO
                                   handler:^{
            [weakSelf pushLeftStickModePage];
        }],
        [RBBeetleMetalMenuRow rowWithTitle:BMLoc(loc, @"Stick droit → Caméra", @"Right Stick → Camera")
                                    detail:[self rightStickStatusSummary]
                               destructive:NO
                                   handler:^{
            [weakSelf pushRightStickModePage];
        }],
        [RBBeetleMetalMenuRow rowWithTitle:BMLoc(loc, @"Vibrations (manette & téléphone)", @"Rumble (controller & phone)")
                                    detail:(self.rumbleEnabled ? BMLoc(loc, @"Activées", @"On") : BMLoc(loc, @"Désactivées", @"Off"))
                               destructive:NO
                                   handler:^{
            __typeof__(self) s = weakSelf;
            if (!s) return;
            [s applyRumbleEnabled:!s.rumbleEnabled persist:YES];
            [s reloadMenuData];
        }],
    ];

    BOOL isM4Menu = NO;
    if (self.api && self.instance) {
        NeoBeetleMetalMetrics mm{};
        self.api->get_metrics(self.instance, &mm);
        isM4Menu = (std::strstr(mm.gpu_name, "Metal 4") != nullptr);
    }
    NSMutableArray* sections = [@[
        @{ @"title" : @"Session", @"rows" : sessionRows },
        @{ @"title" : BMLoc(loc, @"Manettes (ce jeu)", @"Controllers (this game)"), @"rows" : ctrlRows },
        @{ @"title" : BMLoc(loc, @"Sauvegardes", @"Save States"), @"rows" : stateRows },
        @{ @"title" : (isM4Menu ? BMLoc(loc, @"Rendu Metal 4", @"Metal 4 Rendering")
                                : BMLoc(loc, @"Rendu Metal 3.0", @"Metal 3.0 Rendering")), @"rows" : gfxRows },
        @{ @"title" : BMLoc(loc, @"Système", @"System"), @"rows" : sysRows },
    ] mutableCopy];

    return sections;
}

- (void)reloadMenuData {
    RBBeetleMetalMenuViewController* menu = _menuVC;
    if (!menu) return;
    menu.sections = [self buildMenuSections];
    [menu.tableView reloadData];
}

- (void)openQuickMenu {
    if (_closing || _menuOpen || self.presentedViewController != nil) return;
    _menuOpen = YES;
    [_overlay releaseAllTouches];
    [_skinOverlay releaseAllInputs];
    _touchButtons = 0;
    _touchLx = _touchLy = _touchRx = _touchRy = 0.0f;
    for (uint32_t p = 0; p < 8; ++p) {
        _padButtons[p] = 0;
        _padLx[p] = _padLy[p] = _padRx[p] = _padRy[p] = 0.0f;
        [self pushInputForPort:p];
    }
    [self noteHostEventTag:"beetle-metal" detail:@"menu: opened"];
    [_achievements setPaused:YES];
    [_translationSession setPaused:YES];
    if (self.api && self.instance) self.api->set_paused(self.instance, 1);

    RBBeetleMetalMenuViewController* menu = [[RBBeetleMetalMenuViewController alloc] init];
    menu.localeTag = [self translationLocale];
    menu.sections = [self buildMenuSections];
    __weak __typeof__(self) weakSelf = self;
    menu.onWillAppear = ^{
        __typeof__(self) s = weakSelf;
        if (!s) return;
        if (s->_pendingHdReloadOnMenuReturn) {
            s->_pendingHdReloadOnMenuReturn = NO;
            if (s.api && s.instance) {
                s.api->reload_hd_textures(s.instance);
            }
        }
        [s reloadMenuData];
    };
    menu.onResume = ^{ [weakSelf closeQuickMenuAndResume]; };
    menu.onQuit = ^{ [weakSelf stopAndDismiss]; };
    _menuVC = menu;

    RBBeetleMetalMenuNavigationController* nav =
        [[RBBeetleMetalMenuNavigationController alloc] initWithRootViewController:menu];
    nav.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    nav.presentationController.delegate = self;
    _menuNav = nav;

    [self presentViewController:nav animated:YES completion:nil];
    [RBMenuGamepadNavigator attachToMenuRoot:nav onRequestClose:^{
        [weakSelf closeQuickMenuAndResume];
    }];
}

- (void)armPostMenuReleaseGuard {
    // Latch ONLY currently held physical buttons (e.g. Circle/B used to close menu) per-button until released
    for (uint32_t p = 0; p < 8 && p < _assignedPads.count; ++p) {
        uint32_t held = 0;
        id entry = _assignedPads[p];
        if ([entry isKindOfClass:GCController.class]) {
            GCExtendedGamepad* g = ((GCController*)entry).extendedGamepad;
            if (g) {
                if (g.buttonA.pressed)        held |= NEO_PS1_BTN_CROSS;
                if (g.buttonB.pressed)        held |= NEO_PS1_BTN_CIRCLE;
                if (g.buttonX.pressed)        held |= NEO_PS1_BTN_SQUARE;
                if (g.buttonY.pressed)        held |= NEO_PS1_BTN_TRIANGLE;
                if (g.buttonMenu.pressed)     held |= NEO_PS1_BTN_START;
                if (g.buttonOptions.pressed)  held |= NEO_PS1_BTN_SELECT;
                if (g.dpad.up.pressed || g.dpad.yAxis.value > 0.35f)     held |= NEO_PS1_BTN_UP;
                if (g.dpad.down.pressed || g.dpad.yAxis.value < -0.35f)  held |= NEO_PS1_BTN_DOWN;
                if (g.dpad.left.pressed || g.dpad.xAxis.value < -0.35f)  held |= NEO_PS1_BTN_LEFT;
                if (g.dpad.right.pressed || g.dpad.xAxis.value > 0.35f)  held |= NEO_PS1_BTN_RIGHT;
            }
        }
        _suppressedButtons[p] = held;
        _padButtons[p] = 0;
        [self pushInputForPort:p];
    }
}

- (void)closeQuickMenuAndResume {
    if (!_menuOpen) return;
    _menuOpen = NO;
    [self armPostMenuReleaseGuard];
    UINavigationController* nav = _menuNav;
    [RBMenuGamepadNavigator detachFromMenuRoot:nav];
    _menuNav = nil;
    _menuVC = nil;
    __weak __typeof__(self) weakSelf = self;
    void (^resumeBlock)(void) = ^{
        __typeof__(self) s = weakSelf;
        if (s && !s->_closing && !s->_appBackgroundPaused && s.api && s.instance) {
            [s noteHostEventTag:"beetle-metal" detail:@"menu: closed"];
            s.api->set_paused(s.instance, 0);
            [s->_achievements setPaused:NO];
            [s->_translationSession setPaused:NO];
        }
    };
    if (nav && nav.presentingViewController) {
        [nav dismissViewControllerAnimated:YES completion:resumeBlock];
    } else {
        resumeBlock();
    }
}

- (void)presentationControllerDidDismiss:(UIPresentationController*)presentationController {
    _menuOpen = NO;
    [self armPostMenuReleaseGuard];
    UINavigationController* nav = _menuNav;
    [RBMenuGamepadNavigator detachFromMenuRoot:nav];
    _menuNav = nil;
    _menuVC = nil;
    if (!_closing && !_appBackgroundPaused && self.api && self.instance) {
        [self noteHostEventTag:"beetle-metal" detail:@"menu: closed"];
        self.api->set_paused(self.instance, 0);
        [_achievements setPaused:NO];
        [_translationSession setPaused:NO];
    }
}

- (void)stopAndDismiss {
    if (_closing) return;
    _closing = YES;
    _menuOpen = NO;
    [RBMenuGamepadNavigator detachFromMenuRoot:_menuNav];
    [_hudTimer invalidate];
    _hudTimer = nil;
    [_proMotionLink invalidate];
    _proMotionLink = nil;
    if (_hapticEngine) {
        [_hapticEngine stopWithCompletionHandler:nil];
        _hapticEngine = nil;
    }
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self clearControllerHandlers];
    [_overlay releaseAllTouches];
    [_skinOverlay releaseAllInputs];
    [BeetleMetalSkinOverlay clearImageCache];
    [RBVideoRecordingController.sharedController stopIfActiveForEngine:@"Beetle"];
    [_translationSession invalidate];
    _translationSession = nil;
    [_slangHost invalidate];
    _slangHost = nil;
    [_cheatManager invalidate];
    _cheatManager = nil;

    // Stop RetroAchievements synchronously BEFORE unload_game() so rcheevos never reads freed RAM.
    NSDictionary* raConfig = self.achievementConfiguration;
    self.achievementConfiguration = nil;
    if (raConfig) RBRASetStatusPresenter(raConfig, nil);
    RBAchievementClearChallenges(self);
    [_achievements shutdown];
    _achievements = nil;
    if (raConfig) RBRAEndSession(raConfig);

    if (self.api && self.instance) {
        self.api->set_rumble_callback(self.instance, nullptr, nullptr);
        self.api->set_slang_hook(self.instance, nullptr, nullptr);
        self.api->flush_memcards(self.instance);
        self.api->unload_game(self.instance);
        self.api->release_render_view(self.instance);
        self.api->destroy(self.instance);
        self.instance = nullptr;
    }
    if (self.api) {
        self.api->install_jit(nullptr);
    }
    beetle_metal_jit_arena_release();
    BeetleMetalRelieveHostMemory("after_close");

    UIViewController* presenter = self.presentingViewController;
    _menuNav = nil;
    _menuVC = nil;
    __weak __typeof__(self) weakSelf = self;
    void (^finishDismiss)(void) = ^{
        __typeof__(self) s = weakSelf;
        if (s) {
            [s restoreOrientationWithPresenter:presenter];
            if (s.onSessionEnded) s.onSessionEnded();
        } else {
            BeetleMetalRestoreAppOrientations(presenter);
        }
    };

    if (presenter) {
        [presenter dismissViewControllerAnimated:YES completion:finishDismiss];
    } else if (self.presentedViewController) {
        [self.presentedViewController dismissViewControllerAnimated:NO completion:finishDismiss];
    } else {
        finishDismiss();
    }
}

- (void)dealloc {
    if (_liveTelemetryGen != 0) {
        RBLiveTelemetryEndSession(_liveTelemetryGen);
        _liveTelemetryGen = 0;
    }
    [_translationSession invalidate];
    _translationSession = nil;
    [_slangHost invalidate];
    _slangHost = nil;
    [_cheatManager invalidate];
    _cheatManager = nil;
    if (!_orientationRestored) {
        _orientationRestored = YES;
        BeetleMetalOrientationSetGameMask(0);
    }
}

@end

// ============================================================================
// Flutter Plugin
// ============================================================================

@interface BeetleMetalInternalBridgePlugin () <FlutterStreamHandler>
@property(nonatomic, strong, nullable) RBBeetleMetalSessionViewController* activeSession;
@property(nonatomic, copy, nullable) FlutterEventSink eventSink;
@end

@implementation BeetleMetalInternalBridgePlugin

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar>*)registrar {
    // Unlock portrait for Beetle Metal sessions (normally already installed at +load on FlutterAppDelegate).
    BeetleMetalOrientationInstall();
    BeetleMetalInternalBridgePlugin* instance = [[BeetleMetalInternalBridgePlugin alloc] init];
    FlutterMethodChannel* channel =
        [FlutterMethodChannel methodChannelWithName:@"neostation/beetle_metal_internal"
                                    binaryMessenger:[registrar messenger]];
    [registrar addMethodCallDelegate:instance channel:channel];

    FlutterEventChannel* events =
        [FlutterEventChannel eventChannelWithName:@"neostation/beetle_metal_internal/events"
                                  binaryMessenger:[registrar messenger]];
    [events setStreamHandler:instance];
}

- (FlutterError* _Nullable)onListenWithArguments:(id _Nullable)arguments eventSink:(FlutterEventSink)events {
    self.eventSink = events;
    return nil;
}

- (FlutterError* _Nullable)onCancelWithArguments:(id _Nullable)arguments {
    self.eventSink = nil;
    return nil;
}

- (void)emitEvent:(NSDictionary<NSString*, id>*)payload {
    FlutterEventSink sink = self.eventSink;
    if (sink) {
        dispatch_async(dispatch_get_main_queue(), ^{ sink(payload); });
    }
}

- (UIViewController*)topPresenter {
    UIWindow* keyWin = nil;
    for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene* ws = (UIWindowScene*)scene;
        for (UIWindow* w in ws.windows) {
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
    NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};

    if ([method isEqualToString:@"isAvailable"]) {
        NSString* fwPath = BeetleMetalFrameworkPath();
        BOOL fwPresent = (fwPath.length > 0 && [NSFileManager.defaultManager isReadableFileAtPath:fwPath]);
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        BOOL metal4Supported = NO;
#if defined(__IPHONE_26_0) && (__IPHONE_OS_VERSION_MAX_ALLOWED >= __IPHONE_26_0)
        if (@available(iOS 26.0, *)) {
            metal4Supported = (dev != nil && dev.hasUnifiedMemory && [dev supportsFamily:MTLGPUFamilyMetal4]);
        }
#endif
        BOOL mfxSpatial = NO;
        if (@available(iOS 16.0, *)) {
            mfxSpatial = (dev != nil && [MTLFXSpatialScalerDescriptor supportsDevice:dev]);
        }
        BOOL fiMetalFX = (NSClassFromString(@"MTLFXFrameInterpolatorDescriptor") != nil);
        BOOL fiVT = (NSClassFromString(@"VTLowLatencyFrameInterpolationConfiguration") != nil &&
                     NSClassFromString(@"VTFrameProcessor") != nil);
        result(@{
            @"available" : @(fwPresent && dev != nil),
            @"frameworkPresent" : @(fwPresent),
            @"metalDevice" : dev.name ?: @"",
            @"metal4Supported" : @(metal4Supported),
            @"jitHelperPresent" : @(BeetleMetalJitFindHelperBundleIdentifier().length > 0),
            @"abiVersion" : @(NEO_BEETLE_METAL_ABI_VERSION),
            @"metalfxSpatialSupported" : @(mfxSpatial),
            @"metalfxFiSupported" : @(fiMetalFX),
            @"vtFiSupported" : @(fiVT),
            @"slangSupported" : @(RB_BEETLE_METAL_HAVE_SLANG != 0),
        });
        return;
    }

    if ([method isEqualToString:@"isSessionActive"]) {
        result(@(self.activeSession != nil));
        return;
    }

    if ([method isEqualToString:@"prepareJit"]) {
        NSString* pairing = args[@"pairingFilePath"] ?: @"";
        uint64_t bytes = [args[@"bytes"] unsignedLongLongValue] ?: BEETLE_METAL_JIT_DEFAULT_CAPACITY;
        [[BeetleMetalJitCoordinator shared] prepareWithPairingFile:pairing bytes:bytes completion:^(NSDictionary* facts) {
            result(facts);
        }];
        return;
    }

    if ([method isEqualToString:@"releaseJit"]) {
        beetle_metal_jit_arena_release();
        result(@YES);
        return;
    }

    if ([method isEqualToString:@"launch"]) {
        NSDictionary* raConfig = RBRATakeLaunchConfiguration(args, @"beetle_metal");
        if (self.activeSession) {
            if (raConfig) RBRAEndSession(raConfig);
            result(@{@"success" : @NO, @"code" : @"SESSION_ACTIVE", @"message" : @"A PS1 Metal session is already active."});
            return;
        }
        NSString* loadErr = nil;
        if (!BeetleMetalLoadCore(&loadErr)) {
            if (raConfig) RBRAEndSession(raConfig);
            result(@{@"success" : @NO, @"code" : @"CORE_LOAD_FAILED", @"message" : loadErr ?: @"Failed to load BeetleMetalCore."});
            return;
        }

        BOOL jitInstalled = NO;
        if (beetle_metal_jit_arena_ready()) {
            const NeoBeetleMetalJitV1* jitIface = beetle_metal_jit_arena_interface();
            if (gBmCoreAPI->install_jit(jitIface) == 0) {
                beetle_metal_jit_arena_note_installed();
                jitInstalled = YES;
            }
        } else {
            // Clear any stale JIT arena pointer from a previous session so interpreter relaunch is safe
            gBmCoreAPI->install_jit(nullptr);
        }

        BeetleMetalRelieveHostMemory("before_launch");

        NeoBeetleMetalInstance* inst = gBmCoreAPI->create();
        if (!inst) {
            if (raConfig) RBRAEndSession(raConfig);
            result(@{@"success" : @NO, @"code" : @"CREATE_FAILED", @"message" : @"Failed to allocate BeetleMetalCore instance."});
            return;
        }

        NeoBeetleMetalLaunchConfig baseCfg{};
        baseCfg.struct_size = sizeof(baseCfg);
        NSString* romPath           = args[@"romPath"] ?: @"";
        NSString* systemDir         = args[@"systemDir"] ?: @"";
        NSString* savesDir          = args[@"savesDir"] ?: @"";
        NSString* libretroSavesDir  = [args[@"libretroSavesDir"] isKindOfClass:NSString.class] ? args[@"libretroSavesDir"] : nil;
        NSString* libretroConfigDir = [args[@"libretroConfigDir"] isKindOfClass:NSString.class] ? args[@"libretroConfigDir"] : nil;
        NSString* statesDir         = args[@"statesDir"] ?: @"";
        NSString* cheatsDir  = args[@"cheatsDir"] ?: @"";
        NSString* skinsDir   = [args[@"skinsDir"] isKindOfClass:NSString.class] ? args[@"skinsDir"] : nil;
        NSString* frontendDir= [args[@"frontendDir"] isKindOfClass:NSString.class] ? args[@"frontendDir"] : nil;
        NSString* gameKey    = [args[@"gameKey"] isKindOfClass:NSString.class] ? args[@"gameKey"] : nil;
        NSString* gameTitle  = [args[@"gameTitle"] isKindOfClass:NSString.class] ? args[@"gameTitle"] : nil;
        NSString* uiLocale   = [args[@"uiLocale"] isKindOfClass:NSString.class] && [args[@"uiLocale"] length] > 0
                                   ? args[@"uiLocale"]
                                   : ([args[@"locale"] isKindOfClass:NSString.class] && [args[@"locale"] length] > 0
                                          ? args[@"locale"]
                                          : (NSLocale.preferredLanguages.firstObject ?: @"en"));
        NSString* raGameHash = [args[@"raGameHash"] isKindOfClass:NSString.class] ? args[@"raGameHash"] : nil;
        NSString* cacheDir   = args[@"cacheDir"] ?: @"";
        NSString* logPath    = args[@"logPath"] ?: @"";
        baseCfg.enable_jit = ([args[@"enableJit"] isKindOfClass:NSNumber.class] ? [args[@"enableJit"] boolValue] : YES) ? 1 : 0;
        NSDictionary* gfxDict = [args[@"graphics"] isKindOfClass:NSDictionary.class] ? args[@"graphics"] : args;
        baseCfg.graphics   = ParseGraphicsConfig(gfxDict);
        auto parseCtrl = [&](NSString* key, uint32_t def) -> uint32_t {
            id v = args[key] ?: gfxDict[key];
            return [v isKindOfClass:NSNumber.class] ? [v unsignedIntValue] : def;
        };
        const uint32_t p1CtrlMode = parseCtrl(@"port1ControllerMode", NEO_PS1_CTRL_AUTO);
        const uint32_t p2CtrlMode = parseCtrl(@"port2ControllerMode", NEO_PS1_CTRL_AUTO);
        const uint32_t rsCamMode  = RBBMSanitizeRightStickMode(parseCtrl(@"rightStickCameraMode", RBBMRightStickAuto));
        id rumbleVal = args[@"rumbleEnabled"] ?: gfxDict[@"rumbleEnabled"];
        const BOOL rumbleEnabled = [rumbleVal isKindOfClass:NSNumber.class] ? [rumbleVal boolValue] : NO;
        // Set initial per-port controller modes BEFORE load_game so Frame 0 uses the exact device!
        gBmCoreAPI->set_controller_type(inst, 0, p1CtrlMode);
        gBmCoreAPI->set_controller_type(inst, 1, p2CtrlMode);

        RBBeetleMetalSessionViewController* vc = [[RBBeetleMetalSessionViewController alloc] init];
        vc.modalPresentationStyle = UIModalPresentationFullScreen;
        vc.api = gBmCoreAPI;
        vc.instance = inst;
        vc.romPath = romPath;
        vc.savesDir = savesDir;
        vc.libretroSavesDir = libretroSavesDir;
        vc.libretroConfigDir = libretroConfigDir;
        vc.statesDir = statesDir;
        vc.cheatsDir = cheatsDir;
        vc.skinsDir = skinsDir;
        vc.frontendDir = frontendDir;
        vc.gameKey = gameKey;
        vc.gameStem = romPath.lastPathComponent.stringByDeletingPathExtension;
        vc.gameTitle = gameTitle;
        vc.uiLocale = uiLocale;
        vc.raGameHash = raGameHash;
        vc.achievementConfiguration = raConfig;
        vc.graphicsConfig = baseCfg.graphics;
        vc.port1ControllerMode = p1CtrlMode;
        vc.port2ControllerMode = p2CtrlMode;
        vc.rightStickCameraMode = rsCamMode;
        vc.rumbleEnabled = rumbleEnabled;

        __weak __typeof__(self) weakSelf = self;
        vc.onGraphicsConfigChanged = ^(NSDictionary<NSString*, id>* payload) {
            __typeof__(self) s = weakSelf;
            if (s && payload) [s emitEvent:payload];
        };
        vc.onControllerConfigChanged = ^(NSDictionary<NSString*, id>* payload) {
            __typeof__(self) s = weakSelf;
            if (s && payload) [s emitEvent:payload];
        };
        vc.onSessionEnded = ^{
            __typeof__(self) s = weakSelf;
            if (!s) return;
            s.activeSession = nil;
            [s emitEvent:@{@"event" : @"sessionEnded"}];
        };

        UIViewController* presenter = [self topPresenter];
        if (!presenter) {
            if (raConfig) RBRAEndSession(raConfig);
            gBmCoreAPI->destroy(inst);
            result(@{@"success" : @NO, @"code" : @"NO_PRESENTER", @"message" : @"No active iOS view controller."});
            return;
        }

        self.activeSession = vc;
        // Unlock portrait / portrait-only skin mask BEFORE presentation so an upright iPhone
        // or portrait-only overlay opens cleanly in portrait; restored on dismissal completion.
        BeetleMetalOrientationSetGameMask([vc sessionOrientationMask]);
        [presenter presentViewController:vc animated:YES completion:^{
            NeoBeetleMetalLaunchConfig cfg = baseCfg;
            cfg.rom_path   = romPath.fileSystemRepresentation;
            cfg.system_dir = systemDir.fileSystemRepresentation;
            cfg.saves_dir  = savesDir.fileSystemRepresentation;
            cfg.states_dir = statesDir.fileSystemRepresentation;
            cfg.cache_dir  = cacheDir.fileSystemRepresentation;
            cfg.log_path   = logPath.fileSystemRepresentation;
            char errBuf[512] = {0};
            const int rc = gBmCoreAPI->load_game(inst, &cfg, errBuf, sizeof(errBuf));
            if (rc != 0) {
                NSString* errMsg = errBuf[0] ? [NSString stringWithUTF8String:errBuf] : @"Failed to start PS1 game.";
                [vc stopAndDismiss];
                result(@{@"success" : @NO, @"code" : @"LOAD_FAILED", @"message" : errMsg});
                return;
            }
            [vc refreshAutoRightStickProfileFromDisc];
            [vc loadAndApplyCheats];
            [vc startAchievementsIfConfigured];
            NeoBeetleMetalMetrics metrics{};
            gBmCoreAPI->get_metrics(inst, &metrics);
            const char* ver = gBmCoreAPI->core_version();
            result(@{
                @"success" : @YES,
                @"jitInstalled" : @(jitInstalled && cfg.enable_jit != 0),
                @"jitActive" : @(metrics.jit_active != 0),
                @"resolutionScaleX100" : @(cfg.graphics.resolution_scale_x100),
                @"coreVersion" : ver ? [NSString stringWithUTF8String:ver] : @"BeetleMetalCore",
            });
        }];
        return;
    }

    if ([method isEqualToString:@"updateGraphicsConfig"]) {
        if (self.activeSession) {
            if ([args[@"rumbleEnabled"] isKindOfClass:NSNumber.class]) {
                [self.activeSession applyRumbleEnabled:[args[@"rumbleEnabled"] boolValue] persist:NO];
            }
            [self.activeSession applyLiveGraphicsConfig:ParseGraphicsConfig(args)];
        }
        result(@YES);
        return;
    }

    if ([method isEqualToString:@"stop"]) {
        if (self.activeSession) {
            [self.activeSession stopAndDismiss];
        }
        result(@YES);
        return;
    }

    // ---- Offline Upscale Studio (MetalFX Spatial + Core ML) ----
    if ([method isEqualToString:@"upscaleStudioScan"]) {
        result([[BeetleMetalUpscaleStudio shared] scanDirectory:(args[@"savesDir"] ?: @"")
                                                      modelsDir:(args[@"modelsDir"] ?: @"")]);
        return;
    }

    if ([method isEqualToString:@"upscaleStudioImportModel"]) {
        result([[BeetleMetalUpscaleStudio shared] importModelAtPath:(args[@"sourcePath"] ?: @"")
                                                          modelsDir:(args[@"modelsDir"] ?: @"")]);
        return;
    }

    if ([method isEqualToString:@"upscaleStudioPreview"]) {
        [[BeetleMetalUpscaleStudio shared] previewTextureAtPath:(args[@"inputPngPath"] ?: @"")
                                                        backend:(args[@"backend"] ?: @"metalfx")
                                                      modelPath:args[@"modelPath"]
                                                    scaleFactor:([args[@"scaleFactor"] integerValue] ?: 2)
                                                     previewDir:(args[@"previewDir"] ?: NSTemporaryDirectory())
                                                     completion:^(NSDictionary* res) { result(res); }];
        return;
    }

    if ([method isEqualToString:@"upscaleStudioStartBatch"]) {
        __weak __typeof__(self) weakSelf = self;
        [[BeetleMetalUpscaleStudio shared] startBatchFromDumpDir:(args[@"dumpDir"] ?: @"")
                                                 replacementsDir:(args[@"replacementsDir"] ?: @"")
                                                         backend:(args[@"backend"] ?: @"metalfx")
                                                       modelPath:args[@"modelPath"]
                                                     scaleFactor:([args[@"scaleFactor"] integerValue] ?: 2)
                                                        progress:^(NSDictionary* p) { [weakSelf emitEvent:p]; }
                                                      completion:^(NSDictionary* summary) { result(summary); }];
        return;
    }

    if ([method isEqualToString:@"upscaleStudioCancelBatch"]) {
        [[BeetleMetalUpscaleStudio shared] cancelBatch];
        result(@YES);
        return;
    }

    result(FlutterMethodNotImplemented);
}

@end
