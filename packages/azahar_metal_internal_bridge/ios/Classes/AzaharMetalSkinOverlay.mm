// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Custom Nintendo 3DS controller skin renderer (.deltaskin / .manicskin)
// compatible with RewindBox's shared Libretro skin library:
//   Documents/Libretro/Skins/<id>/info.json
//   Documents/Libretro/Config/Frontend/3ds.json

#import "AzaharMetalSkinOverlay.h"
#import "AzaharMetalCoreABI.h"

#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>
#include <algorithm>
#include <cmath>
#include <cstdlib>

#pragma mark - Canonical Nintendo 3DS Input Mapping

static NSString *AMSkinNormKey(NSString *raw) {
    NSString *lower = raw.lowercaseString;
    NSMutableString *out = [NSMutableString stringWithCapacity:lower.length];
    for (NSUInteger i = 0; i < lower.length; ++i) {
        const unichar c = [lower characterAtIndex:i];
        if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) {
            [out appendFormat:@"%C", c];
        }
    }
    return out;
}

static NSArray<NSString *> *AMSkinDirections(void) {
    return @[ @"Up", @"Down", @"Left", @"Right" ];
}

static BOOL AMSkinIsThreeDSGameType(id gameTypeIdentifier) {
    if (![gameTypeIdentifier isKindOfClass:NSString.class]) return NO;
    NSString *trimmed = [(NSString *)gameTypeIdentifier
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *key = AMSkinNormKey([trimmed componentsSeparatedByString:@"."].lastObject ?: @"");
    return [@[ @"3ds", @"threeds", @"n3ds", @"nintendo3ds", @"citra", @"azahar" ] containsObject:key];
}

static NSString *AMSkinCanonicalInput(id raw) {
    if (![raw isKindOfClass:NSString.class]) return nil;
    NSString *key = AMSkinNormKey((NSString *)raw);
    if (key.length == 0) return nil;

    if ([key isEqualToString:@"touchscreen"] || [key isEqualToString:@"touchscreenx"] ||
        [key isEqualToString:@"touchscreeny"]) {
        return @"touchScreen";
    }

    for (NSString *prefix in @[
             @"leftthumbstick", @"circlepad", @"analogstick", @"leftstick", @"leftanalog",
             @"analog", @"thumbstick"
         ]) {
        for (NSString *dir in AMSkinDirections()) {
            if ([key isEqualToString:[prefix stringByAppendingString:dir.lowercaseString]]) {
                return [@"leftStick" stringByAppendingString:dir];
            }
        }
    }
    for (NSString *prefix in @[ @"rightthumbstick", @"cstick", @"rightstick", @"rightanalog", @"c" ]) {
        for (NSString *dir in AMSkinDirections()) {
            if ([key isEqualToString:[prefix stringByAppendingString:dir.lowercaseString]]) {
                return [@"rightStick" stringByAppendingString:dir];
            }
        }
    }
    for (NSString *dir in AMSkinDirections()) {
        NSString *lower = dir.lowercaseString;
        if ([key isEqualToString:lower] || [key isEqualToString:[@"dpad" stringByAppendingString:lower]]) {
            return lower;
        }
    }

    static NSDictionary<NSString *, NSString *> *kAliases;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        kAliases = @{
            @"a" : @"a", @"circle" : @"a",
            @"b" : @"b", @"cross" : @"b",
            @"x" : @"x", @"triangle" : @"x",
            @"y" : @"y", @"square" : @"y",
            @"l" : @"l", @"l1" : @"l",
            @"r" : @"r", @"r1" : @"r",
            @"zl" : @"zl", @"l2" : @"zl",
            @"zr" : @"zr", @"r2" : @"zr",
            @"start" : @"start", @"run" : @"start", @"play" : @"start",
            @"select" : @"select",
            @"home" : @"home",
            @"upleft" : @"upLeft", @"leftup" : @"upLeft",
            @"upright" : @"upRight", @"rightup" : @"upRight",
            @"downleft" : @"downLeft", @"leftdown" : @"downLeft",
            @"downright" : @"downRight", @"rightdown" : @"downRight",
            @"menu" : @"menu", @"pause" : @"menu", @"options" : @"menu",
            @"quicksave" : @"quickSave",
            @"quickload" : @"quickLoad",
            @"swapscreens" : @"swapScreens", @"togglescreens" : @"swapScreens",
            @"swapscreen" : @"swapScreens",
        };
    });
    return kAliases[key];
}

static uint32_t AMSkinButtonMask(NSString *canonical) {
    static NSDictionary<NSString *, NSNumber *> *kBits;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        kBits = @{
            @"a" : @(NEO_N3DS_BTN_A),
            @"b" : @(NEO_N3DS_BTN_B),
            @"x" : @(NEO_N3DS_BTN_X),
            @"y" : @(NEO_N3DS_BTN_Y),
            @"up" : @(NEO_N3DS_BTN_UP),
            @"down" : @(NEO_N3DS_BTN_DOWN),
            @"left" : @(NEO_N3DS_BTN_LEFT),
            @"right" : @(NEO_N3DS_BTN_RIGHT),
            @"upLeft" : @(NEO_N3DS_BTN_UP | NEO_N3DS_BTN_LEFT),
            @"upRight" : @(NEO_N3DS_BTN_UP | NEO_N3DS_BTN_RIGHT),
            @"downLeft" : @(NEO_N3DS_BTN_DOWN | NEO_N3DS_BTN_LEFT),
            @"downRight" : @(NEO_N3DS_BTN_DOWN | NEO_N3DS_BTN_RIGHT),
            @"l" : @(NEO_N3DS_BTN_L),
            @"r" : @(NEO_N3DS_BTN_R),
            @"zl" : @(NEO_N3DS_BTN_ZL),
            @"zr" : @(NEO_N3DS_BTN_ZR),
            @"start" : @(NEO_N3DS_BTN_START),
            @"select" : @(NEO_N3DS_BTN_SELECT),
            @"home" : @(NEO_N3DS_BTN_HOME),
        };
    });
    return kBits[canonical].unsignedIntValue;
}

static NSString *AMSkinStickFamily(NSString *canonical, NSString **outDir) {
    for (NSString *family in @[ @"leftStick", @"rightStick" ]) {
        for (NSString *dir in AMSkinDirections()) {
            if ([canonical isEqualToString:[family stringByAppendingString:dir]]) {
                if (outDir) *outDir = dir.lowercaseString;
                return family;
            }
        }
    }
    return nil;
}

#pragma mark - Skin Model & 3DS Screen Parsing

typedef NS_ENUM(NSInteger, AMSkinItemKind) {
    AMSkinItemKindButtons     = 0,
    AMSkinItemKindDPad        = 1,
    AMSkinItemKindStick       = 2,
    AMSkinItemKindTouchScreen = 3,
};

@interface AMSkinItem : NSObject
@property(nonatomic, assign) AMSkinItemKind kind;
@property(nonatomic, assign) CGRect frame;
@property(nonatomic, assign) CGRect hitFrame;
@property(nonatomic, copy) NSArray<NSString *> *inputs;
@property(nonatomic, copy) NSDictionary<NSString *, NSString *> *directions;
@property(nonatomic, copy, nullable) NSString *family;
@property(nonatomic, copy, nullable) NSString *assetPath;
@property(nonatomic, copy, nullable) NSString *pressedAssetPath;
@property(nonatomic, copy, nullable) NSString *knobPath;
@property(nonatomic, assign) CGSize knobSize;
@property(nonatomic, strong, nullable) NSData *alphaMap;
@property(nonatomic, assign) CGSize alphaSize;
@end
@implementation AMSkinItem
@end

@interface AMSkinRepresentation : NSObject
@property(nonatomic, copy) NSString *skinId;
@property(nonatomic, copy) NSString *skinName;
@property(nonatomic, assign) BOOL portrait;
@property(nonatomic, assign) CGSize mappingSize;
@property(nonatomic, copy, nullable) NSString *backgroundPath;
@property(nonatomic, copy) NSArray<AMSkinItem *> *items;
@property(nonatomic, assign) BOOL hasTopScreen;
@property(nonatomic, assign) CGRect topScreen;
@property(nonatomic, assign) BOOL hasBottomScreen;
@property(nonatomic, assign) CGRect bottomScreen;
@property(nonatomic, assign) BOOL hasSingleFullScreen;
@property(nonatomic, assign) CGRect singleFullScreen;
@property(nonatomic, copy, nullable) NSString *cutoutPath;
@property(nonatomic, assign) BOOL translucent;
@end
@implementation AMSkinRepresentation
@end

static NSData *AMSkinExtractAlphaMap(NSString *path, CGSize *outSize) {
    if (path == nil || [path.pathExtension.lowercaseString isEqualToString:@"pdf"]) return nil;
    UIImage *img = [UIImage imageWithContentsOfFile:path];
    CGImageRef cg = img.CGImage;
    if (cg == NULL) return nil;
    const size_t sw = CGImageGetWidth(cg), sh = CGImageGetHeight(cg);
    if (sw == 0 || sh == 0) return nil;
    const double scale = std::min(1.0, 192.0 / (double)std::max(sw, sh));
    const size_t w = std::max<size_t>(1, (size_t)llround((double)sw * scale));
    const size_t h = std::max<size_t>(1, (size_t)llround((double)sh * scale));
    NSMutableData *data = [NSMutableData dataWithLength:w * h];
    CGContextRef ctx = CGBitmapContextCreate(data.mutableBytes, w, h, 8, w, NULL,
                                             (CGBitmapInfo)kCGImageAlphaOnly);
    if (ctx == NULL) return nil;
    CGContextSetInterpolationQuality(ctx, kCGInterpolationNone);
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), cg);
    CGContextRelease(ctx);
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    BOOL hasTransparent = NO;
    for (size_t i = 0; i < w * h; ++i) {
        if (bytes[i] < 128) {
            hasTransparent = YES;
            break;
        }
    }
    if (!hasTransparent) return nil;
    *outSize = CGSizeMake((CGFloat)w, (CGFloat)h);
    return data;
}

static BOOL AMSkinNumber(id value, CGFloat *out) {
    if ([value isKindOfClass:NSNumber.class]) {
        const double v = [(NSNumber *)value doubleValue];
        if (!std::isfinite(v)) return NO;
        *out = (CGFloat)v;
        return YES;
    }
    if ([value isKindOfClass:NSString.class]) {
        const char *s = [(NSString *)value UTF8String];
        if (s == NULL || s[0] == '\0') return NO;
        char *end = NULL;
        const double v = std::strtod(s, &end);
        if (end == s || *end != '\0' || !std::isfinite(v)) return NO;
        *out = (CGFloat)v;
        return YES;
    }
    return NO;
}

static BOOL AMSkinSize(id value, CGSize *out) {
    if (![value isKindOfClass:NSDictionary.class]) return NO;
    CGFloat w = 0, h = 0;
    if (!AMSkinNumber(value[@"width"], &w) && !AMSkinNumber(value[@"w"], &w)) return NO;
    if (!AMSkinNumber(value[@"height"], &h) && !AMSkinNumber(value[@"h"], &h)) return NO;
    if (!(w > 0) || !(h > 0)) return NO;
    *out = CGSizeMake(w, h);
    return YES;
}

static BOOL AMSkinRect(id value, CGRect *out) {
    if (![value isKindOfClass:NSDictionary.class]) return NO;
    CGFloat x = 0, y = 0;
    CGSize sz;
    if (!AMSkinNumber(value[@"x"], &x) || !AMSkinNumber(value[@"y"], &y) || !AMSkinSize(value, &sz))
        return NO;
    *out = CGRectMake(x, y, sz.width, sz.height);
    return YES;
}

static UIEdgeInsets AMSkinEdges(id value, UIEdgeInsets fallback) {
    if (![value isKindOfClass:NSDictionary.class]) return fallback;
    UIEdgeInsets e = fallback;
    CGFloat s = 0;
    if (AMSkinNumber(value[@"top"], &s) && s >= 0) e.top = s;
    if (AMSkinNumber(value[@"left"], &s) && s >= 0) e.left = s;
    if (AMSkinNumber(value[@"bottom"], &s) && s >= 0) e.bottom = s;
    if (AMSkinNumber(value[@"right"], &s) && s >= 0) e.right = s;
    return e;
}

static NSString *AMSkinSafeFile(NSString *root, id name) {
    if (![name isKindOfClass:NSString.class]) return nil;
    NSString *rel = (NSString *)name;
    if (rel.length == 0 || rel.length > 255 || [rel hasPrefix:@"/"] ||
        [rel.pathComponents containsObject:@".."])
        return nil;
    NSString *base = root.stringByStandardizingPath;
    NSString *full = [base stringByAppendingPathComponent:rel].stringByStandardizingPath;
    if (![full hasPrefix:[base stringByAppendingString:@"/"]]) return nil;
    BOOL isDir = NO;
    if (![NSFileManager.defaultManager fileExistsAtPath:full isDirectory:&isDir] || isDir)
        return nil;
    return full;
}

static NSString *AMSkinBackgroundAsset(NSString *root, id assets) {
    if ([assets isKindOfClass:NSString.class]) return AMSkinSafeFile(root, assets);
    if (![assets isKindOfClass:NSDictionary.class]) return nil;
    for (NSString *key in @[ @"resizable", @"large", @"medium", @"small", @"normal" ]) {
        NSString *p = AMSkinSafeFile(root, assets[key]);
        if (p != nil) return p;
    }
    return nil;
}

static NSDictionary *AMSkinReadJSON(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    if (data == nil || data.length == 0 || data.length > 4 * 1024 * 1024) return nil;
    if (data.length >= 3) {
        const uint8_t *b = (const uint8_t *)data.bytes;
        if (b[0] == 0xEF && b[1] == 0xBB && b[2] == 0xBF) {
            data = [data subdataWithRange:NSMakeRange(3, data.length - 3)];
        }
    }
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [obj isKindOfClass:NSDictionary.class] ? obj : nil;
}

static BOOL AMSkinIsInstalledId(id value) {
    if (![value isKindOfClass:NSString.class]) return NO;
    NSString *ident = (NSString *)value;
    if (ident.length == 0 || ident.length > 128 || [ident isEqualToString:@"default"]) return NO;
    NSCharacterSet *allowed =
        [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz0123456789-"];
    return [ident rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound;
}

static NSString *AMSkinResolvedSkinsDir(NSString *skinsDir) {
    if (skinsDir.length > 0) return skinsDir;
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [docs stringByAppendingPathComponent:@"Libretro/Skins"];
}

static NSString *AMSkinResolvedFrontendDir(NSString *frontendDir) {
    if (frontendDir.length > 0) return frontendDir;
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [docs stringByAppendingPathComponent:@"Libretro/Config/Frontend"];
}

static NSDictionary *AMSkinReadFrontendDoc(NSString *frontendDir) {
    NSString *dir = AMSkinResolvedFrontendDir(frontendDir);
    NSDictionary *doc = AMSkinReadJSON([dir stringByAppendingPathComponent:@"3ds.json"]);
    if (doc == nil) {
        doc = AMSkinReadJSON([dir stringByAppendingPathComponent:@"n3ds.json"]);
    }
    return doc;
}

static id AMSkinScopedValue(NSDictionary *doc, NSString *gameKey, NSString *settingKey) {
    NSDictionary *games = [doc[@"games"] isKindOfClass:NSDictionary.class] ? doc[@"games"] : nil;
    if (gameKey.length > 0 && games != nil) {
        NSDictionary *scope = [games[gameKey] isKindOfClass:NSDictionary.class] ? games[gameKey] : nil;
        if (scope == nil && [gameKey hasPrefix:@"3ds/"]) {
            NSString *alt = [@"n3ds/" stringByAppendingString:[gameKey substringFromIndex:4]];
            scope = [games[alt] isKindOfClass:NSDictionary.class] ? games[alt] : nil;
        } else if (scope == nil && [gameKey hasPrefix:@"n3ds/"]) {
            NSString *alt = [@"3ds/" stringByAppendingString:[gameKey substringFromIndex:5]];
            scope = [games[alt] isKindOfClass:NSDictionary.class] ? games[alt] : nil;
        }
        if (scope[settingKey] != nil) return scope[settingKey];
    }
    NSDictionary *console = [doc[@"console"] isKindOfClass:NSDictionary.class] ? doc[@"console"] : nil;
    return console[settingKey];
}

static NSDictionary *AMSkinPickLayout(NSDictionary *info, NSString *orientation) {
    NSDictionary *reps = [info[@"representations"] isKindOfClass:NSDictionary.class]
                             ? info[@"representations"]
                             : nil;
    if (reps == nil) return nil;
    const BOOL pad = (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad);
    const CGSize native = UIScreen.mainScreen.nativeBounds.size;
    const CGFloat shortSide = MIN(native.width, native.height);
    const BOOL tall = (shortSide > 0 && MAX(native.width, native.height) / shortSide > 2.0);
    NSArray *devices = pad ? @[ @"ipad", @"iphone" ] : @[ @"iphone", @"ipad" ];
    NSArray *displays = (tall || pad) ? @[ @"edgeToEdge", @"standard", @"splitView" ]
                                      : @[ @"standard", @"edgeToEdge", @"splitView" ];
    for (NSString *dev in devices) {
        NSDictionary *byDisp = [reps[dev] isKindOfClass:NSDictionary.class] ? reps[dev] : nil;
        if (byDisp == nil) continue;
        for (NSString *disp in displays) {
            NSDictionary *byOrient = [byDisp[disp] isKindOfClass:NSDictionary.class] ? byDisp[disp] : nil;
            if (byOrient == nil && [disp isEqualToString:@"standard"] &&
                (byDisp[@"portrait"] != nil || byDisp[@"landscape"] != nil)) {
                byOrient = byDisp;
            }
            if (byOrient == nil) continue;
            NSDictionary *layout = [byOrient[orientation] isKindOfClass:NSDictionary.class]
                                       ? byOrient[orientation]
                                       : nil;
            if (layout != nil) return layout;
        }
    }
    return nil;
}

static CGFloat AMSkinOverlapArea(CGRect a, CGRect b) {
    const CGRect inter = CGRectIntersection(a, b);
    if (CGRectIsNull(inter) || CGRectIsEmpty(inter)) return 0.0;
    return inter.size.width * inter.size.height;
}

static AMSkinRepresentation *AMSkinParseLayout(NSDictionary *layout, NSString *root,
                                               NSString *skinId, NSString *skinName, BOOL portrait) {
    CGSize mapping;
    if (!AMSkinSize(layout[@"mappingSize"], &mapping)) return nil;
    const UIEdgeInsets defaultEdges = AMSkinEdges(layout[@"extendedEdges"], UIEdgeInsetsZero);
    NSArray *rawItems = [layout[@"items"] isKindOfClass:NSArray.class] ? layout[@"items"] : @[];
    NSMutableArray<AMSkinItem *> *items = [NSMutableArray array];
    NSUInteger usable = 0;

    for (id rawObj in rawItems) {
        if (![rawObj isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *obj = (NSDictionary *)rawObj;
        CGRect frame;
        if (!AMSkinRect(obj[@"frame"], &frame)) continue;

        AMSkinItem *item = [AMSkinItem new];
        item.frame = frame;
        const UIEdgeInsets e = AMSkinEdges(obj[@"extendedEdges"], defaultEdges);
        item.hitFrame = CGRectMake(frame.origin.x - e.left, frame.origin.y - e.top,
                                   frame.size.width + e.left + e.right,
                                   frame.size.height + e.top + e.bottom);
        item.inputs = @[];
        item.directions = @{};

        id inputs = obj[@"inputs"];
        if ([inputs isKindOfClass:NSDictionary.class]) {
            NSDictionary *dict = (NSDictionary *)inputs;
            if (dict[@"x"] != nil || dict[@"y"] != nil) {
                item.kind = AMSkinItemKindTouchScreen;
                item.inputs = @[ @"touchScreen" ];
                item.hitFrame = frame;
                usable++;
            } else {
                NSMutableDictionary<NSString *, NSString *> *dirs = [NSMutableDictionary dictionary];
                NSString *family = nil;
                BOOL isAnalog = YES;
                for (NSString *d in AMSkinDirections()) {
                    NSString *lower = d.lowercaseString;
                    NSString *canonical = AMSkinCanonicalInput(dict[lower]);
                    if (canonical == nil) continue;
                    dirs[lower] = canonical;
                    NSString *sDir = nil;
                    NSString *fam = AMSkinStickFamily(canonical, &sDir);
                    if (fam == nil || ![sDir isEqualToString:lower] ||
                        (family != nil && ![family isEqualToString:fam])) {
                        isAnalog = NO;
                    }
                    family = family ?: fam;
                }
                item.directions = dirs;
                item.kind = (isAnalog && family != nil) ? AMSkinItemKindStick : AMSkinItemKindDPad;
                if (item.kind == AMSkinItemKindStick) item.family = family;
                NSDictionary *ts = [obj[@"thumbstick"] isKindOfClass:NSDictionary.class]
                                       ? obj[@"thumbstick"]
                                       : nil;
                CGSize knob;
                if (ts != nil && AMSkinSize(ts, &knob)) {
                    item.knobPath = AMSkinSafeFile(root, ts[@"name"]);
                    item.knobSize = knob;
                }
                if (dirs.count > 0) usable++;
            }
        } else if ([inputs isKindOfClass:NSArray.class]) {
            NSMutableArray<NSString *> *list = [NSMutableArray array];
            BOOL isTouch = NO;
            for (id raw in (NSArray *)inputs) {
                NSString *canonical = AMSkinCanonicalInput(raw);
                if ([canonical isEqualToString:@"touchScreen"]) {
                    isTouch = YES;
                } else if (canonical != nil && ![list containsObject:canonical]) {
                    [list addObject:canonical];
                }
            }
            if (isTouch && list.count == 0) {
                item.kind = AMSkinItemKindTouchScreen;
                item.inputs = @[ @"touchScreen" ];
                item.hitFrame = frame;
                usable++;
            } else {
                item.kind = AMSkinItemKindButtons;
                item.inputs = list;
                if (list.count > 0) usable++;
            }
        } else if ([inputs isKindOfClass:NSString.class]) {
            NSString *canonical = AMSkinCanonicalInput(inputs);
            if ([canonical isEqualToString:@"touchScreen"]) {
                item.kind = AMSkinItemKindTouchScreen;
                item.inputs = @[ @"touchScreen" ];
                item.hitFrame = frame;
                usable++;
            } else if (canonical != nil) {
                item.kind = AMSkinItemKindButtons;
                item.inputs = @[ canonical ];
                usable++;
            }
        }

        id asset = obj[@"asset"];
        if ([asset isKindOfClass:NSString.class]) {
            item.assetPath = AMSkinSafeFile(root, asset);
        } else if ([asset isKindOfClass:NSDictionary.class]) {
            item.assetPath = AMSkinSafeFile(root, asset[@"normal"]);
            item.pressedAssetPath = AMSkinSafeFile(root, asset[@"pressed"]);
        }
        CGSize alphaSize = CGSizeZero;
        item.alphaMap = AMSkinExtractAlphaMap(item.assetPath, &alphaSize);
        item.alphaSize = alphaSize;

        if (item.inputs.count == 0 && item.directions.count == 0 && item.assetPath == nil) continue;
        [items addObject:item];
    }
    if (usable == 0) return nil;

    AMSkinRepresentation *rep = [AMSkinRepresentation new];
    rep.skinId = skinId ?: @"";
    rep.skinName = skinName ?: @"";
    rep.portrait = portrait;
    rep.mappingSize = mapping;
    rep.items = items;
    rep.backgroundPath = AMSkinBackgroundAsset(root, layout[@"assets"]);
    rep.translucent = [layout[@"translucent"] isKindOfClass:NSNumber.class] &&
                      [layout[@"translucent"] boolValue];

    // Parse 3DS screens matching LibretroSkin.m assignThreeDSScreens:
    // screen overlapped >= 50% by touchScreen item is the bottom screen; other is top screen.
    CGRect legacyFrame;
    if (AMSkinRect(layout[@"gameScreenFrame"], &legacyFrame)) {
        rep.hasSingleFullScreen = YES;
        rep.singleFullScreen = legacyFrame;
    } else if ([layout[@"screens"] isKindOfClass:NSArray.class]) {
        NSMutableArray<NSValue *> *frames = [NSMutableArray array];
        for (id entry in (NSArray *)layout[@"screens"]) {
            if (![entry isKindOfClass:NSDictionary.class]) continue;
            CGRect outRect;
            if (!AMSkinRect(entry[@"outputFrame"], &outRect)) continue;
            if (!rep.cutoutPath) {
                rep.cutoutPath = AMSkinSafeFile(root, entry[@"screenCutout"]);
            }
            [frames addObject:[NSValue valueWithCGRect:outRect]];
        }
        if (frames.count == 1) {
            rep.hasSingleFullScreen = YES;
            rep.singleFullScreen = frames[0].CGRectValue;
        } else if (frames.count >= 2) {
            NSInteger bottomIdx = -1;
            CGFloat bestCoverage = 0.0;
            for (NSUInteger i = 0; i < frames.count; ++i) {
                const CGRect scr = frames[i].CGRectValue;
                const CGFloat area = scr.size.width * scr.size.height;
                if (area <= 0) continue;
                CGFloat cov = 0.0;
                for (AMSkinItem *it in items) {
                    if (it.kind != AMSkinItemKindTouchScreen) continue;
                    cov = MAX(cov, AMSkinOverlapArea(it.frame, scr) / area);
                }
                if (cov >= 0.5 && cov > bestCoverage) {
                    bestCoverage = cov;
                    bottomIdx = (NSInteger)i;
                }
            }
            if (bottomIdx < 0) bottomIdx = 1;
            const NSUInteger topIdx = (bottomIdx == 0) ? 1 : 0;
            rep.hasTopScreen = YES;
            rep.topScreen = frames[topIdx].CGRectValue;
            rep.hasBottomScreen = YES;
            rep.bottomScreen = frames[(NSUInteger)bottomIdx].CGRectValue;
        }
    }

    return rep;
}

#pragma mark - Image Rendering & Dual-Screen Placement

static UIImage *AMSkinRenderPDF(NSString *path, CGSize points) {
    CGPDFDocumentRef doc = CGPDFDocumentCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path]);
    if (doc == NULL) return nil;
    CGPDFPageRef page = CGPDFDocumentGetPage(doc, 1);
    const CGRect box = (page != NULL) ? CGPDFPageGetBoxRect(page, kCGPDFCropBox) : CGRectZero;
    UIImage *img = nil;
    if (page != NULL && box.size.width > 0 && box.size.height > 0) {
        UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
        fmt.opaque = NO;
        img = [[[UIGraphicsImageRenderer alloc] initWithSize:points format:fmt]
            imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
                CGContextRef cg = ctx.CGContext;
                CGContextTranslateCTM(cg, 0, points.height);
                CGContextScaleCTM(cg, points.width / box.size.width, -points.height / box.size.height);
                CGContextTranslateCTM(cg, -box.origin.x, -box.origin.y);
                CGContextDrawPDFPage(cg, page);
            }];
    }
    CGPDFDocumentRelease(doc);
    return img;
}

static NSCache<NSString *, UIImage *> *AMSkinImageCache(void) {
    static NSCache<NSString *, UIImage *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.countLimit = 96;
        [NSNotificationCenter.defaultCenter
            addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                        object:nil
                         queue:nil
                    usingBlock:^(__unused NSNotification *note) {
                        [cache removeAllObjects];
                    }];
    });
    return cache;
}

static UIImage *AMSkinLoadImage(NSString *path, CGSize points) {
    if (path == nil || !(points.width >= 1) || !(points.height >= 1) ||
        points.width > 4096 || points.height > 4096)
        return nil;
    NSCache<NSString *, UIImage *> *cache = AMSkinImageCache();
    const BOOL isPdf = [path.pathExtension.lowercaseString isEqualToString:@"pdf"];
    NSString *key = isPdf ? [NSString stringWithFormat:@"%@|%.0fx%.0f", path, points.width, points.height]
                          : path;
    UIImage *img = [cache objectForKey:key];
    if (img == nil) {
        img = isPdf ? AMSkinRenderPDF(path, points) : [UIImage imageWithContentsOfFile:path];
        if (img != nil) [cache setObject:img forKey:key];
    }
    return img;
}

static CGRect AMSkinScaleRect(CGRect r, CGSize mapping, CGRect skinRect) {
    const CGFloat sx = skinRect.size.width / mapping.width;
    const CGFloat sy = skinRect.size.height / mapping.height;
    return CGRectMake(skinRect.origin.x + r.origin.x * sx,
                      skinRect.origin.y + r.origin.y * sy,
                      r.size.width * sx, r.size.height * sy);
}

static CGRect AMSkinAspectFit(CGRect bounds, CGFloat aspect) {
    if (!(aspect > 0) || !(bounds.size.width > 0) || !(bounds.size.height > 0)) return bounds;
    CGFloat w = bounds.size.width, h = w / aspect;
    if (h > bounds.size.height) {
        h = bounds.size.height;
        w = h * aspect;
    }
    return CGRectMake(bounds.origin.x + (bounds.size.width - w) * 0.5,
                      bounds.origin.y + (bounds.size.height - h) * 0.5, w, h);
}

static void AMSkinSplitStacked3DS(CGRect area, CGRect *outTop, CGRect *outBot) {
    // 3DS native stack: 400x240 top (5:3), 320x240 bottom (4:3), total 400x480 (5:6).
    const CGRect fit = AMSkinAspectFit(area, 400.0 / 480.0);
    const CGFloat topH = fit.size.height * 0.5;
    const CGFloat botW = fit.size.width * (320.0 / 400.0);
    *outTop = CGRectMake(fit.origin.x, fit.origin.y, fit.size.width, topH);
    *outBot = CGRectMake(fit.origin.x + (fit.size.width - botW) * 0.5,
                         fit.origin.y + topH, botW, fit.size.height - topH);
}

static void AMSkinPlace(AMSkinRepresentation *skin, CGRect bounds, UIEdgeInsets insets,
                        CGRect *outSkinRect, CGRect *outTop, CGRect *outBot) {
    const CGSize mapping = skin.mappingSize;
    const CGFloat w = bounds.size.width, h = bounds.size.height;
    const BOOL hasExplicitScreens = skin.hasTopScreen || skin.hasBottomScreen || skin.hasSingleFullScreen;
    const CGFloat pinnedH = w * mapping.height / mapping.width;

    if (skin.portrait && !hasExplicitScreens && pinnedH <= h) {
        *outSkinRect = CGRectMake(0, h - pinnedH, w, pinnedH);
        const CGFloat top = MIN(insets.top, outSkinRect->origin.y);
        const CGRect gameArea = CGRectMake(0, top, w, MAX(outSkinRect->origin.y - top, 1));
        AMSkinSplitStacked3DS(gameArea, outTop, outBot);
        return;
    }

    *outSkinRect = AMSkinAspectFit(bounds, mapping.width / mapping.height);
    if (skin.hasTopScreen || skin.hasBottomScreen) {
        *outTop = skin.hasTopScreen ? AMSkinScaleRect(skin.topScreen, mapping, *outSkinRect) : CGRectNull;
        *outBot = skin.hasBottomScreen ? AMSkinScaleRect(skin.bottomScreen, mapping, *outSkinRect) : CGRectNull;
    } else if (skin.hasSingleFullScreen) {
        const CGRect full = AMSkinScaleRect(skin.singleFullScreen, mapping, *outSkinRect);
        AMSkinSplitStacked3DS(full, outTop, outBot);
    } else {
        AMSkinSplitStacked3DS(bounds, outTop, outBot);
    }
}

#pragma mark - Overlay Implementation

@interface AMSkinTrack : NSObject
@property(nonatomic, assign) NSInteger itemIndex;
@property(nonatomic, assign) BOOL directBottomTouch;
@property(nonatomic, assign) CGPoint location;
@end
@implementation AMSkinTrack
@end

@implementation AzaharMetalSkinOverlay {
    NSString *_skinsDir;
    NSString *_frontendDir;
    NSString *_gameKey;
    AMSkinRepresentation *_portrait;
    AMSkinRepresentation *_landscape;
    AMSkinRepresentation *_current;
    CGFloat _userOpacity;
    BOOL _hasUserOpacity;
    CGSize _laidOutSize;
    UIEdgeInsets _laidOutInsets;
    CGRect _skinRect;
    UIImageView *_background;
    CAShapeLayer *_backgroundMask;
    CALayer *_cutoutMask;
    NSString *_cutoutPath;
    UIImage *_cutoutImage;
    NSMutableArray<UIImageView *> *_itemViews;
    NSMutableArray<UIImageView *> *_knobViews;
    NSMutableDictionary<NSNumber *, UIImageView *> *_armViews;
    NSMapTable<UITouch *, AMSkinTrack *> *_tracks;
    NSSet<NSString *> *_pressedCanonical;
    NSSet<NSNumber *> *_pressedItems;
    NSDictionary<NSNumber *, NSSet<NSString *> *> *_pressedArms;
    uint32_t _lastButtonMask;
    CGPoint _lastCirclePad;
    CGPoint _lastCStick;
    BOOL _lastTouchActive;
    CGPoint _lastTouchNorm;
    UIImpactFeedbackGenerator *_haptics;
}

- (instancetype)initWithSkinsDir:(NSString *)skinsDir
                     frontendDir:(NSString *)frontendDir
                         gameKey:(NSString *)gameKey {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;

    _skinsDir = [skinsDir copy];
    _frontendDir = [frontendDir copy];
    _gameKey = [gameKey copy];
    _tracks = [NSMapTable strongToStrongObjectsMapTable];
    _pressedCanonical = [NSSet set];
    _pressedItems = [NSSet set];
    _pressedArms = @{};
    _itemViews = [NSMutableArray array];
    _knobViews = [NSMutableArray array];
    _armViews = [NSMutableDictionary dictionary];
    _skinRect = CGRectNull;
    _topScreenFrame = CGRectNull;
    _bottomScreenFrame = CGRectNull;
    _userOpacity = 1.0;
    _hapticsEnabled = NO;
    _haptics = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    self.backgroundColor = UIColor.clearColor;
    self.multipleTouchEnabled = YES;
    self.accessibilityIdentifier = @"azahar_metal.skin.overlay";

    _background = [UIImageView new];
    _background.contentMode = UIViewContentModeScaleToFill;
    _backgroundMask = [CAShapeLayer layer];
    _backgroundMask.fillRule = kCAFillRuleEvenOdd;
    _cutoutMask = [CALayer layer];
    _cutoutMask.contentsGravity = kCAGravityResize;
    [self addSubview:_background];

    [self loadSelectionsFromDisk];
    return self;
}

- (void)loadSelectionsFromDisk {
    _portrait = nil;
    _landscape = nil;
    _hasUserOpacity = NO;
    _userOpacity = 1.0;

    NSString *resolvedSkins = AMSkinResolvedSkinsDir(_skinsDir);
    NSDictionary *selection = AMSkinReadFrontendDoc(_frontendDir);
    if (selection == nil) return;

    id opVal = AMSkinScopedValue(selection, _gameKey, @"controls.opacity");
    CGFloat op = 1.0;
    if (AMSkinNumber(opVal, &op)) {
        _hasUserOpacity = YES;
        _userOpacity = MIN(MAX(op, 0.15), 1.0);
    }

    for (NSString *orientation in @[ @"portrait", @"landscape" ]) {
        id sel = AMSkinScopedValue(selection, _gameKey, [@"skin." stringByAppendingString:orientation]);
        if (!AMSkinIsInstalledId(sel)) continue;
        NSString *ident = (NSString *)sel;
        NSString *root = [resolvedSkins stringByAppendingPathComponent:ident];
        NSDictionary *info = AMSkinReadJSON([root stringByAppendingPathComponent:@"info.json"]);
        if (info == nil || !AMSkinIsThreeDSGameType(info[@"gameTypeIdentifier"])) continue;
        NSDictionary *layout = AMSkinPickLayout(info, orientation);
        NSString *name = [info[@"name"] isKindOfClass:NSString.class] ? info[@"name"] : ident;
        AMSkinRepresentation *rep =
            (layout != nil)
                ? AMSkinParseLayout(layout, root, ident, name, [orientation isEqualToString:@"portrait"])
                : nil;
        if (rep == nil) continue;
        if ([orientation isEqualToString:@"portrait"]) {
            _portrait = rep;
        } else {
            _landscape = rep;
        }
    }
}

- (void)reloadSelection {
    [self releaseAllInputs];
    [self loadSelectionsFromDisk];
    _current = nil;
    _laidOutSize = CGSizeZero;
    [self rebuildViews];
    [self setNeedsLayout];
    [self layoutIfNeeded];
    if (self.onLayoutChanged) self.onLayoutChanged();
}

- (BOOL)hasSkin {
    return _portrait != nil || _landscape != nil;
}

- (BOOL)portraitAvailable {
    return _portrait != nil;
}

- (BOOL)landscapeAvailable {
    return _landscape != nil;
}

- (UIInterfaceOrientationMask)supportedOrientationMask {
    if (_portrait != nil && _landscape == nil) return UIInterfaceOrientationMaskPortrait;
    if (_landscape != nil && _portrait == nil) return UIInterfaceOrientationMaskLandscape;
    return UIInterfaceOrientationMaskAllButUpsideDown;
}

- (BOOL)layoutActive {
    return !self.controlsHidden && _current != nil;
}

- (BOOL)hasMenuControl {
    if (!self.layoutActive) return NO;
    for (AMSkinItem *item in _current.items) {
        if ([item.inputs containsObject:@"menu"]) return YES;
    }
    return NO;
}

- (NSString *)activeSkinName {
    return self.layoutActive ? _current.skinName : nil;
}

- (void)setControlsHidden:(BOOL)controlsHidden {
    if (_controlsHidden == controlsHidden) return;
    _controlsHidden = controlsHidden;
    self.hidden = controlsHidden;
    if (controlsHidden) [self releaseAllInputs];
    if (self.onLayoutChanged) self.onLayoutChanged();
}

- (CGFloat)effectiveOpacity {
    if (_hasUserOpacity) return _userOpacity;
    return (_current && _current.translucent) ? 0.7 : 1.0;
}

- (void)rebuildViews {
    for (UIView *v in _itemViews) [v removeFromSuperview];
    for (UIView *v in _knobViews) [v removeFromSuperview];
    [_itemViews removeAllObjects];
    [_knobViews removeAllObjects];
    [_armViews removeAllObjects];
    _background.image = nil;
    if (_current == nil) return;

    const CGFloat opacity = [self effectiveOpacity];
    _background.alpha = opacity;
    for (AMSkinItem *item in _current.items) {
        UIImageView *iv = [UIImageView new];
        iv.contentMode = UIViewContentModeScaleToFill;
        iv.alpha = opacity;
        iv.hidden = (item.assetPath == nil);
        [self addSubview:iv];
        [_itemViews addObject:iv];

        UIImageView *knob = [UIImageView new];
        knob.contentMode = UIViewContentModeScaleToFill;
        knob.alpha = opacity;
        knob.hidden = (item.kind != AMSkinItemKindStick || item.knobPath == nil);
        [self addSubview:knob];
        [_knobViews addObject:knob];
    }
}

- (UIImage *)screenCutoutImage {
    NSString *p = _current.cutoutPath;
    if (p == nil) return nil;
    if (![p isEqualToString:_cutoutPath]) {
        _cutoutPath = [p copy];
        _cutoutImage = [UIImage imageWithContentsOfFile:p];
    }
    return (_cutoutImage.CGImage != NULL) ? _cutoutImage : nil;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    const CGRect bounds = self.bounds;
    const UIEdgeInsets insets = self.safeAreaInsets;
    AMSkinRepresentation *rep = (bounds.size.height > bounds.size.width) ? _portrait : _landscape;
    if (bounds.size.width < 1 || bounds.size.height < 1) rep = nil;

    const BOOL same = (rep == _current);
    if (same && CGSizeEqualToSize(bounds.size, _laidOutSize) &&
        UIEdgeInsetsEqualToEdgeInsets(insets, _laidOutInsets)) {
        return;
    }
    if (!same) {
        [self releaseAllInputs];
        _current = rep;
        [self rebuildViews];
    }
    _laidOutSize = bounds.size;
    _laidOutInsets = insets;

    if (_current == nil) {
        _skinRect = CGRectNull;
        _topScreenFrame = CGRectNull;
        _bottomScreenFrame = CGRectNull;
        _background.hidden = YES;
        if (self.onLayoutChanged) self.onLayoutChanged();
        return;
    }

    const CGSize mapping = _current.mappingSize;
    CGRect topF = CGRectNull, botF = CGRectNull;
    AMSkinPlace(_current, bounds, insets, &_skinRect, &topF, &botF);
    _topScreenFrame = topF;
    _bottomScreenFrame = botF;

    _background.hidden = (_current.backgroundPath == nil);
    _background.frame = _skinRect;
    _background.image = AMSkinLoadImage(_current.backgroundPath, _skinRect.size);

    const BOOL hasExplicitScreens =
        _current.hasTopScreen || _current.hasBottomScreen || _current.hasSingleFullScreen;
    UIImage *cutout = hasExplicitScreens ? [self screenCutoutImage] : nil;
    if (cutout != nil) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _cutoutMask.frame = _background.bounds;
        _cutoutMask.contents = (__bridge id)cutout.CGImage;
        [CATransaction commit];
        _background.layer.mask = _cutoutMask;
    } else if (hasExplicitScreens) {
        UIBezierPath *path = [UIBezierPath bezierPathWithRect:_background.bounds];
        if (!CGRectIsNull(_topScreenFrame) && !CGRectIsEmpty(_topScreenFrame)) {
            [path appendPath:[UIBezierPath
                                 bezierPathWithRect:[self convertRect:_topScreenFrame toView:_background]]];
        }
        if (!CGRectIsNull(_bottomScreenFrame) && !CGRectIsEmpty(_bottomScreenFrame)) {
            [path appendPath:[UIBezierPath
                                 bezierPathWithRect:[self convertRect:_bottomScreenFrame toView:_background]]];
        }
        _backgroundMask.frame = _background.bounds;
        _backgroundMask.path = path.CGPath;
        _background.layer.mask = _backgroundMask;
    } else {
        _background.layer.mask = nil;
    }

    [_current.items enumerateObjectsUsingBlock:^(AMSkinItem *item, NSUInteger idx, __unused BOOL *stop) {
        UIImageView *iv = self->_itemViews[idx];
        iv.frame = AMSkinScaleRect(item.frame, mapping, self->_skinRect);
        iv.image = AMSkinLoadImage(item.assetPath, iv.frame.size);
        iv.highlightedImage = AMSkinLoadImage(item.pressedAssetPath, iv.frame.size);
    }];
    [self refreshPressedViews];
    if (self.onLayoutChanged) self.onLayoutChanged();
}

- (CGRect)knobFrameForItem:(AMSkinItem *)item frame:(CGRect)frame vector:(CGPoint)v {
    const CGFloat factor = (item.frame.size.width > 0) ? (frame.size.width / item.frame.size.width) : 1.0;
    CGFloat w = item.knobSize.width * factor, h = item.knobSize.height * factor;
    if (!(w > 0) || !(h > 0)) {
        w = frame.size.width * 0.5;
        h = frame.size.height * 0.5;
    }
    const CGFloat tx = (frame.size.width - w > 0.001) ? (frame.size.width - w) * 0.5 : frame.size.width * 0.25;
    const CGFloat ty = (frame.size.height - h > 0.001) ? (frame.size.height - h) * 0.5 : frame.size.height * 0.25;
    const CGFloat x = CGRectGetMidX(frame) + MIN(MAX(v.x, -1.0), 1.0) * tx;
    const CGFloat y = CGRectGetMidY(frame) + MIN(MAX(-v.y, -1.0), 1.0) * ty;
    return CGRectMake(x - w * 0.5, y - h * 0.5, w, h);
}

- (void)showArms:(NSSet<NSString *> *)arms index:(NSUInteger)idx on:(UIImageView *)view {
    UIImageView *arm = _armViews[@(idx)];
    if (arms.count == 0) {
        arm.hidden = YES;
        return;
    }
    if (arm == nil || arm.superview != view) {
        arm = [[UIImageView alloc] initWithFrame:view.bounds];
        arm.contentMode = view.contentMode;
        arm.layer.mask = [CAShapeLayer layer];
        [view addSubview:arm];
        _armViews[@(idx)] = arm;
    }
    arm.frame = view.bounds;
    arm.image = view.highlightedImage;
    arm.hidden = NO;
    const CGFloat w = view.bounds.size.width, h = view.bounds.size.height;
    const CGPoint c = CGPointMake(w * 0.5, h * 0.5);
    UIBezierPath *path = [UIBezierPath bezierPath];
    auto tri = ^(CGPoint a, CGPoint b) {
        [path moveToPoint:c];
        [path addLineToPoint:a];
        [path addLineToPoint:b];
        [path closePath];
    };
    if ([arms containsObject:@"up"])    tri(CGPointMake(0, 0), CGPointMake(w, 0));
    if ([arms containsObject:@"down"])  tri(CGPointMake(0, h), CGPointMake(w, h));
    if ([arms containsObject:@"left"])  tri(CGPointMake(0, 0), CGPointMake(0, h));
    if ([arms containsObject:@"right"]) tri(CGPointMake(w, 0), CGPointMake(w, h));
    CAShapeLayer *mask = (CAShapeLayer *)arm.layer.mask;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    mask.frame = arm.bounds;
    mask.path = path.CGPath;
    [CATransaction commit];
}

- (void)refreshPressedViews {
    if (_current == nil) return;
    const CGSize mapping = _current.mappingSize;
    const CGFloat opacity = [self effectiveOpacity];
    [_current.items enumerateObjectsUsingBlock:^(AMSkinItem *item, NSUInteger idx, __unused BOOL *stop) {
        UIImageView *iv = self->_itemViews[idx];
        const BOOL pressed = [self->_pressedItems containsObject:@(idx)];
        iv.highlighted = pressed && iv.highlightedImage != nil;
        if (item.kind == AMSkinItemKindDPad && iv.highlightedImage != nil) {
            iv.highlighted = NO;
            [self showArms:(pressed ? self->_pressedArms[@(idx)] : nil) index:idx on:iv];
        }
        iv.alpha = (pressed && iv.highlightedImage == nil) ? opacity * 0.6 : opacity;
        UIImageView *knob = self->_knobViews[idx];
        if (knob.hidden) return;
        const CGRect f = AMSkinScaleRect(item.frame, mapping, self->_skinRect);
        const CGPoint vec =
            [item.family isEqualToString:@"rightStick"] ? self->_lastCStick : self->_lastCirclePad;
        knob.frame = [self knobFrameForItem:item frame:f vector:vec];
        if (knob.image == nil || !CGSizeEqualToSize(knob.image.size, knob.frame.size)) {
            knob.image = AMSkinLoadImage(item.knobPath, knob.frame.size);
        }
    }];
}

#pragma mark - Touch Hit Testing & Routing

- (void)setSwapScreens:(BOOL)swapScreens {
    if (_swapScreens == swapScreens) return;
    _swapScreens = swapScreens;
    [self releaseAllInputs];
}

- (CGRect)activeTouchScreenFrame {
    if (_swapScreens && !CGRectIsNull(_topScreenFrame) &&
        _topScreenFrame.size.width > 0 && _topScreenFrame.size.height > 0) {
        return _topScreenFrame;
    }
    return _bottomScreenFrame;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    (void)event;
    if (self.hidden || self.controlsHidden || !self.userInteractionEnabled ||
        self.alpha < 0.01 || _current == nil || CGRectIsNull(_skinRect)) {
        return nil;
    }
    if (CGRectContainsPoint(_skinRect, point)) return self;
    const CGRect touchFrame = [self activeTouchScreenFrame];
    if (!CGRectIsNull(touchFrame) && CGRectContainsPoint(touchFrame, point)) {
        return self;
    }
    return nil;
}

static BOOL AMSkinAlphaOpaqueAt(AMSkinItem *item, CGPoint local) {
    if (item.alphaMap == nil || item.alphaSize.width <= 0 || item.alphaSize.height <= 0) return YES;
    const long aw = (long)item.alphaSize.width, ah = (long)item.alphaSize.height;
    long u = (long)((local.x - item.frame.origin.x) / item.frame.size.width * (double)aw);
    long v = (long)((local.y - item.frame.origin.y) / item.frame.size.height * (double)ah);
    if (u < 0) u = 0; else if (u >= aw) u = aw - 1;
    if (v < 0) v = 0; else if (v >= ah) v = ah - 1;
    const uint8_t *bytes = (const uint8_t *)item.alphaMap.bytes;
    return bytes[v * aw + u] >= 128;
}

- (NSInteger)itemAtPoint:(CGPoint)point {
    if (_current == nil || CGRectIsNull(_skinRect)) return -1;
    const CGSize mapping = _current.mappingSize;
    const CGPoint local = CGPointMake((point.x - _skinRect.origin.x) * mapping.width / _skinRect.size.width,
                                      (point.y - _skinRect.origin.y) * mapping.height / _skinRect.size.height);
    NSArray<AMSkinItem *> *items = _current.items;
    const NSInteger count = (NSInteger)items.count;
    // Pass 1: non-touchscreen opaque drawn control (buttons/sticks above touchscreen win)
    for (NSInteger i = count - 1; i >= 0; --i) {
        AMSkinItem *item = items[(NSUInteger)i];
        if (item.kind == AMSkinItemKindTouchScreen) continue;
        if (item.inputs.count == 0 && item.directions.count == 0) continue;
        if (CGRectContainsPoint(item.frame, local) && AMSkinAlphaOpaqueAt(item, local)) return i;
    }
    // Pass 2 & 3: non-touchscreen nearest center in frame, then hitFrame
    for (int pass = 0; pass < 2; ++pass) {
        NSInteger best = -1;
        double bestD2 = 0.0;
        for (NSInteger i = count - 1; i >= 0; --i) {
            AMSkinItem *item = items[(NSUInteger)i];
            if (item.kind == AMSkinItemKindTouchScreen) continue;
            if (item.inputs.count == 0 && item.directions.count == 0) continue;
            const CGRect box = (pass == 0) ? item.frame : item.hitFrame;
            if (!CGRectContainsPoint(box, local)) continue;
            const double dx = local.x - CGRectGetMidX(item.frame);
            const double dy = local.y - CGRectGetMidY(item.frame);
            const double d2 = dx * dx + dy * dy;
            if (best < 0 || d2 < bestD2) {
                best = i;
                bestD2 = d2;
            }
        }
        if (best >= 0) return best;
    }
    // Pass 4: touchscreen item (when Swap Screens is active and split topScreenFrame exists,
    // skip the unswapped bottom touchscreen item so touches route to activeTouchScreenFrame)
    const BOOL swappedSplit = _swapScreens && !CGRectIsNull(_topScreenFrame) &&
                              _topScreenFrame.size.width > 0 && _topScreenFrame.size.height > 0;
    if (!swappedSplit) {
        for (NSInteger i = count - 1; i >= 0; --i) {
            AMSkinItem *item = items[(NSUInteger)i];
            if (item.kind == AMSkinItemKindTouchScreen && CGRectContainsPoint(item.frame, local)) {
                return i;
            }
        }
    }
    return -1;
}

- (NSArray<NSString *> *)dpadDirectionsAt:(CGPoint)loc frame:(CGRect)frame {
    const CGFloat x = (loc.x - CGRectGetMidX(frame)) / MAX(frame.size.width * 0.5, 1.0);
    const CGFloat y = (loc.y - CGRectGetMidY(frame)) / MAX(frame.size.height * 0.5, 1.0);
    if (std::hypot(x, y) < 0.2) return @[];
    const double angle = std::atan2((double)y, (double)x) * 180.0 / M_PI;
    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    if (angle > -67.5 && angle < 67.5)   [dirs addObject:@"right"];
    if (angle > 22.5 && angle < 157.5)   [dirs addObject:@"down"];
    if (angle > 112.5 || angle < -112.5) [dirs addObject:@"left"];
    if (angle > -157.5 && angle < -22.5) [dirs addObject:@"up"];
    return dirs;
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    for (UITouch *t in touches) {
        AMSkinTrack *tr = [AMSkinTrack new];
        tr.location = [t locationInView:self];
        tr.itemIndex = [self itemAtPoint:tr.location];
        const CGRect touchFrame = [self activeTouchScreenFrame];
        if (tr.itemIndex < 0 && !CGRectIsNull(touchFrame) &&
            CGRectContainsPoint(touchFrame, tr.location)) {
            tr.directBottomTouch = YES;
        }
        [_tracks setObject:tr forKey:t];
    }
    if (self.hapticsEnabled) [_haptics prepare];
    [self updateInputs];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    for (UITouch *t in touches) {
        AMSkinTrack *tr = [_tracks objectForKey:t];
        if (tr == nil) continue;
        tr.location = [t locationInView:self];
        if (tr.directBottomTouch) continue;
        const BOOL locked =
            (tr.itemIndex >= 0 && _current != nil &&
             tr.itemIndex < (NSInteger)_current.items.count &&
             (_current.items[(NSUInteger)tr.itemIndex].kind == AMSkinItemKindStick ||
              _current.items[(NSUInteger)tr.itemIndex].kind == AMSkinItemKindTouchScreen));
        if (!locked) tr.itemIndex = [self itemAtPoint:tr.location];
    }
    [self updateInputs];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    for (UITouch *t in touches) [_tracks removeObjectForKey:t];
    [self updateInputs];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self touchesEnded:touches withEvent:event];
}

- (void)releaseAllInputs {
    [_tracks removeAllObjects];
    [self updateInputs];
}

- (void)updateInputs {
    NSMutableSet<NSString *> *pressed = [NSMutableSet set];
    NSMutableSet<NSNumber *> *pressedItems = [NSMutableSet set];
    NSMutableDictionary<NSNumber *, NSSet<NSString *> *> *pressedArms = [NSMutableDictionary dictionary];
    CGPoint circlePad = CGPointZero;
    CGPoint cStick = CGPointZero;
    BOOL circleActive = NO, cStickActive = NO;
    BOOL touchActive = NO;
    CGPoint touchNorm = CGPointZero;

    const CGSize mapping = _current ? _current.mappingSize : CGSizeMake(1, 1);
    const CGRect activeTouchFrame = [self activeTouchScreenFrame];
    for (UITouch *t in _tracks) {
        AMSkinTrack *tr = [_tracks objectForKey:t];
        if (tr.directBottomTouch && !CGRectIsNull(activeTouchFrame) &&
            activeTouchFrame.size.width > 0 && activeTouchFrame.size.height > 0) {
            const CGFloat nx = std::clamp<CGFloat>(
                (tr.location.x - activeTouchFrame.origin.x) / activeTouchFrame.size.width, 0.0, 1.0);
            const CGFloat ny = std::clamp<CGFloat>(
                (tr.location.y - activeTouchFrame.origin.y) / activeTouchFrame.size.height, 0.0, 1.0);
            touchActive = YES;
            touchNorm = CGPointMake(nx, ny);
            continue;
        }
        if (tr.itemIndex < 0 || _current == nil || tr.itemIndex >= (NSInteger)_current.items.count)
            continue;
        AMSkinItem *item = _current.items[(NSUInteger)tr.itemIndex];
        const CGRect frame = AMSkinScaleRect(item.frame, mapping, _skinRect);
        switch (item.kind) {
            case AMSkinItemKindTouchScreen: {
                const CGRect ref = (!CGRectIsNull(activeTouchFrame) &&
                                    activeTouchFrame.size.width > 0 &&
                                    activeTouchFrame.size.height > 0)
                                       ? activeTouchFrame
                                       : frame;
                if (ref.size.width > 0 && ref.size.height > 0) {
                    const CGFloat nx =
                        std::clamp<CGFloat>((tr.location.x - ref.origin.x) / ref.size.width, 0.0, 1.0);
                    const CGFloat ny =
                        std::clamp<CGFloat>((tr.location.y - ref.origin.y) / ref.size.height, 0.0, 1.0);
                    touchActive = YES;
                    touchNorm = CGPointMake(nx, ny);
                }
                break;
            }
            case AMSkinItemKindButtons:
                [pressed addObjectsFromArray:item.inputs];
                if (item.inputs.count > 0) [pressedItems addObject:@(tr.itemIndex)];
                break;
            case AMSkinItemKindDPad: {
                NSArray<NSString *> *dirs = [self dpadDirectionsAt:tr.location frame:frame];
                for (NSString *d in dirs) {
                    NSString *canon = item.directions[d];
                    if (canon != nil) [pressed addObject:canon];
                }
                if (dirs.count > 0) {
                    [pressedItems addObject:@(tr.itemIndex)];
                    NSMutableSet<NSString *> *arms = [NSMutableSet setWithArray:dirs];
                    if (pressedArms[@(tr.itemIndex)] != nil) {
                        [arms unionSet:pressedArms[@(tr.itemIndex)]];
                    }
                    pressedArms[@(tr.itemIndex)] = arms;
                }
                break;
            }
            case AMSkinItemKindStick: {
                CGFloat x = (tr.location.x - CGRectGetMidX(frame)) / MAX(frame.size.width * 0.5, 1.0);
                // Azahar Circle Pad / C-Stick convention: +Y is UP, -Y is DOWN.
                CGFloat y = -(tr.location.y - CGRectGetMidY(frame)) / MAX(frame.size.height * 0.5, 1.0);
                const CGFloat len = std::hypot(x, y);
                if (len > 1.0) {
                    x /= len;
                    y /= len;
                }
                if ([item.family isEqualToString:@"rightStick"]) {
                    cStick = CGPointMake(x, y);
                    cStickActive = YES;
                } else {
                    circlePad = CGPointMake(x, y);
                    circleActive = YES;
                }
                [pressedItems addObject:@(tr.itemIndex)];
                break;
            }
        }
    }

    uint32_t mask = 0;
    BOOL newlyPressed = NO;
    BOOL triggerMenu = NO, triggerQuickSave = NO, triggerQuickLoad = NO, triggerSwap = NO;

    for (NSString *canon in pressed) {
        const BOOL isNew = ![_pressedCanonical containsObject:canon];
        if (isNew) newlyPressed = YES;

        NSString *sDir = nil;
        NSString *fam = AMSkinStickFamily(canon, &sDir);
        if (fam != nil) {
            CGPoint *dst = [fam isEqualToString:@"rightStick"]
                               ? (cStickActive ? NULL : &cStick)
                               : (circleActive ? NULL : &circlePad);
            if (dst != NULL) {
                if ([sDir isEqualToString:@"up"])    dst->y = 1.0;
                if ([sDir isEqualToString:@"down"])  dst->y = -1.0;
                if ([sDir isEqualToString:@"left"])  dst->x = -1.0;
                if ([sDir isEqualToString:@"right"]) dst->x = 1.0;
            }
            continue;
        }
        const uint32_t bit = AMSkinButtonMask(canon);
        if (bit != 0) {
            mask |= bit;
            continue;
        }
        if (isNew) {
            if ([canon isEqualToString:@"menu"])        triggerMenu = YES;
            if ([canon isEqualToString:@"quickSave"])   triggerQuickSave = YES;
            if ([canon isEqualToString:@"quickLoad"])   triggerQuickLoad = YES;
            if ([canon isEqualToString:@"swapScreens"]) triggerSwap = YES;
        }
    }

    if (self.hapticsEnabled && newlyPressed) [_haptics impactOccurred];
    _pressedCanonical = [pressed copy];
    _pressedItems = pressedItems;
    _pressedArms = pressedArms;

    if (mask != _lastButtonMask) {
        _lastButtonMask = mask;
        if (self.onButtonMaskChanged) self.onButtonMaskChanged(mask);
    }
    if (!CGPointEqualToPoint(circlePad, _lastCirclePad)) {
        _lastCirclePad = circlePad;
        if (self.onCirclePadChanged) self.onCirclePadChanged((float)circlePad.x, (float)circlePad.y);
    }
    if (!CGPointEqualToPoint(cStick, _lastCStick)) {
        _lastCStick = cStick;
        if (self.onCStickChanged) self.onCStickChanged((float)cStick.x, (float)cStick.y);
    }
    if (touchActive != _lastTouchActive ||
        (touchActive && !CGPointEqualToPoint(touchNorm, _lastTouchNorm))) {
        _lastTouchActive = touchActive;
        _lastTouchNorm = touchNorm;
        if (self.onTouchScreenChanged) {
            self.onTouchScreenChanged((float)touchNorm.x, (float)touchNorm.y, touchActive);
        }
    }

    [self refreshPressedViews];

    if (triggerMenu && self.onMenuAction) {
        dispatch_async(dispatch_get_main_queue(), self.onMenuAction);
    } else if (triggerQuickSave && self.onQuickSaveAction) {
        dispatch_async(dispatch_get_main_queue(), self.onQuickSaveAction);
    } else if (triggerQuickLoad && self.onQuickLoadAction) {
        dispatch_async(dispatch_get_main_queue(), self.onQuickLoadAction);
    } else if (triggerSwap && self.onSwapScreensAction) {
        dispatch_async(dispatch_get_main_queue(), self.onSwapScreensAction);
    }
}

+ (void)clearImageCache {
    [AMSkinImageCache() removeAllObjects];
}

#pragma mark - Shared 3DS Skin Catalog & Frontend Settings Helpers

+ (NSArray<NSDictionary<NSString *, id> *> *)installedThreeDSSkinsInDirectory:(NSString *)skinsDir {
    NSString *dir = AMSkinResolvedSkinsDir(skinsDir);
    NSArray<NSString *> *entries = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil];
    if (entries.count == 0) return @[];
    NSMutableArray<NSDictionary<NSString *, id> *> *out = [NSMutableArray array];
    for (NSString *ident in entries) {
        if (!AMSkinIsInstalledId(ident)) continue;
        NSString *root = [dir stringByAppendingPathComponent:ident];
        NSDictionary *info = AMSkinReadJSON([root stringByAppendingPathComponent:@"info.json"]);
        if (info == nil || !AMSkinIsThreeDSGameType(info[@"gameTypeIdentifier"])) continue;
        const BOOL hasP = (AMSkinPickLayout(info, @"portrait") != nil);
        const BOOL hasL = (AMSkinPickLayout(info, @"landscape") != nil);
        if (!hasP && !hasL) continue;
        NSString *name = [info[@"name"] isKindOfClass:NSString.class] && [info[@"name"] length] > 0
                             ? info[@"name"]
                             : ident;
        NSString *author = [info[@"author"] isKindOfClass:NSString.class] ? info[@"author"] : @"";
        [out addObject:@{
            @"id" : ident,
            @"name" : name,
            @"author" : author,
            @"portrait" : @(hasP),
            @"landscape" : @(hasL),
        }];
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [(NSString *)a[@"name"] localizedCaseInsensitiveCompare:(NSString *)b[@"name"]];
    }];
    return out;
}

+ (nullable NSString *)selectedSkinIdForOrientation:(NSString *)orientation
                                        frontendDir:(NSString *)frontendDir
                                            gameKey:(NSString *)gameKey {
    NSDictionary *doc = AMSkinReadFrontendDoc(frontendDir);
    if (!doc) return nil;
    id val = AMSkinScopedValue(doc, gameKey, [@"skin." stringByAppendingString:orientation]);
    return AMSkinIsInstalledId(val) ? (NSString *)val : nil;
}

static BOOL AMSkinWriteFrontendSetting(NSString *frontendDir, NSString *gameKey,
                                       NSString *settingKey, id value) {
    NSString *dir = AMSkinResolvedFrontendDir(frontendDir);
    [NSFileManager.defaultManager createDirectoryAtPath:dir
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
    NSString *path = [dir stringByAppendingPathComponent:@"3ds.json"];
    NSDictionary *existing = AMSkinReadJSON(path) ?: @{};
    NSMutableDictionary *console =
        [existing[@"console"] isKindOfClass:NSDictionary.class]
            ? [existing[@"console"] mutableCopy]
            : [NSMutableDictionary dictionary];
    NSMutableDictionary *games =
        [existing[@"games"] isKindOfClass:NSDictionary.class]
            ? [existing[@"games"] mutableCopy]
            : [NSMutableDictionary dictionary];

    if (gameKey.length > 0) {
        NSMutableDictionary *entry =
            [games[gameKey] isKindOfClass:NSDictionary.class]
                ? [games[gameKey] mutableCopy]
                : [NSMutableDictionary dictionary];
        if (value == nil) {
            [entry removeObjectForKey:settingKey];
        } else {
            entry[settingKey] = value;
        }
        if (entry.count > 0) {
            games[gameKey] = entry;
        } else {
            [games removeObjectForKey:gameKey];
        }
    } else {
        if (value == nil) {
            [console removeObjectForKey:settingKey];
        } else {
            console[settingKey] = value;
        }
    }

    NSDictionary *root = @{@"version" : @1, @"console" : console, @"games" : games};
    NSData *data = [NSJSONSerialization dataWithJSONObject:root
                                                   options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                     error:nil];
    if (!data) return NO;
    return [data writeToFile:path atomically:YES];
}

+ (BOOL)setSelectedSkinId:(nullable NSString *)skinId
           forOrientation:(NSString *)orientation
              frontendDir:(NSString *)frontendDir
                  gameKey:(NSString *)gameKey {
    NSString *key = [@"skin." stringByAppendingString:orientation];
    NSString *val = AMSkinIsInstalledId(skinId) ? skinId : @"default";
    return AMSkinWriteFrontendSetting(frontendDir, gameKey, key, val);
}

+ (CGFloat)savedOpacityInFrontendDir:(NSString *)frontendDir
                             gameKey:(NSString *)gameKey
                         hasExplicit:(BOOL *)hasExplicit {
    NSDictionary *doc = AMSkinReadFrontendDoc(frontendDir);
    id val = doc ? AMSkinScopedValue(doc, gameKey, @"controls.opacity") : nil;
    CGFloat op = 0.75;
    const BOOL ok = AMSkinNumber(val, &op);
    if (hasExplicit) *hasExplicit = ok;
    return ok ? MIN(MAX(op, 0.15), 1.0) : 0.75;
}

+ (BOOL)setOpacity:(CGFloat)opacity
     inFrontendDir:(NSString *)frontendDir
           gameKey:(NSString *)gameKey {
    const double clamped = round(MIN(MAX((double)opacity, 0.15), 1.0) * 100.0) / 100.0;
    return AMSkinWriteFrontendSetting(frontendDir, gameKey, @"controls.opacity", @(clamped));
}

@end
