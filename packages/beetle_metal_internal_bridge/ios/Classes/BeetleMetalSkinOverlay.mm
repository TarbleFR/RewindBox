// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Custom PlayStation 1 controller skin renderer (.deltaskin / .manicskin)
// compatible with RewindBox's shared Libretro skin library:
//   Documents/Libretro/Skins/<id>/info.json
//   Documents/Libretro/Config/Frontend/psx.json

#import "BeetleMetalSkinOverlay.h"
#import "BeetleMetalCoreABI.h"

#import <CoreGraphics/CoreGraphics.h>
#include <cmath>
#include <vector>

#pragma mark - Canonical PS1 Input Mapping

static NSString* BMSkinNormKey(NSString* raw) {
    NSString* lower = raw.lowercaseString;
    NSMutableString* out = [NSMutableString stringWithCapacity:lower.length];
    for (NSUInteger i = 0; i < lower.length; ++i) {
        const unichar c = [lower characterAtIndex:i];
        if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) {
            [out appendFormat:@"%C", c];
        }
    }
    return out;
}

static NSArray<NSString*>* BMSkinDirections(void) {
    return @[ @"Up", @"Down", @"Left", @"Right" ];
}

static BOOL BMSkinIsPlayStationGameType(id gameTypeIdentifier) {
    if (![gameTypeIdentifier isKindOfClass:NSString.class]) return NO;
    NSString* trimmed =
        [(NSString*)gameTypeIdentifier stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString* key = BMSkinNormKey([trimmed componentsSeparatedByString:@"."].lastObject ?: @"");
    return [@[ @"psx", @"ps1", @"ps", @"playstation", @"playstation1", @"sonyplaystation", @"mednafenpsx" ]
        containsObject:key];
}

static NSString* BMSkinCanonicalInput(id raw) {
    if (![raw isKindOfClass:NSString.class]) return nil;
    NSString* key = BMSkinNormKey((NSString*)raw);
    if (key.length == 0) return nil;

    for (NSString* prefix in @[ @"leftthumbstick", @"analogstick", @"leftstick", @"leftanalog", @"analog", @"thumbstick" ]) {
        for (NSString* dir in BMSkinDirections()) {
            if ([key isEqualToString:[prefix stringByAppendingString:dir.lowercaseString]]) {
                return [@"leftStick" stringByAppendingString:dir];
            }
        }
    }
    for (NSString* prefix in @[ @"rightthumbstick", @"rightstick", @"rightanalog" ]) {
        for (NSString* dir in BMSkinDirections()) {
            if ([key isEqualToString:[prefix stringByAppendingString:dir.lowercaseString]]) {
                return [@"rightStick" stringByAppendingString:dir];
            }
        }
    }
    for (NSString* dir in BMSkinDirections()) {
        NSString* lower = dir.lowercaseString;
        if ([key isEqualToString:lower] || [key isEqualToString:[@"dpad" stringByAppendingString:lower]]) {
            return lower;
        }
    }

    static NSDictionary<NSString*, NSString*>* kAliases;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        kAliases = @{
            // PlayStation face buttons (SNES RetroPad positions + explicit PS1 names)
            @"cross"    : @"cross",    @"b"        : @"cross",
            @"circle"   : @"circle",   @"a"        : @"circle",
            @"square"   : @"square",   @"y"        : @"square",
            @"triangle" : @"triangle", @"x"        : @"triangle",
            // Shoulders & sticks
            @"l"  : @"l1", @"l1" : @"l1",
            @"r"  : @"r1", @"r1" : @"r1",
            @"l2" : @"l2", @"zl" : @"l2",
            @"r2" : @"r2", @"zr" : @"r2",
            @"l3" : @"l3", @"leftthumbstickbutton"  : @"l3",
            @"r3" : @"r3", @"rightthumbstickbutton" : @"r3",
            // System
            @"start"  : @"start",  @"run" : @"start", @"play" : @"start",
            @"select" : @"select",
            // Diagonals
            @"upleft"    : @"upLeft",    @"leftup"    : @"upLeft",
            @"upright"   : @"upRight",   @"rightup"   : @"upRight",
            @"downleft"  : @"downLeft",  @"leftdown"  : @"downLeft",
            @"downright" : @"downRight", @"rightdown" : @"downRight",
            // Frontend actions
            @"menu"      : @"menu", @"pause" : @"menu", @"options" : @"menu",
            @"quicksave" : @"quickSave",
            @"quickload" : @"quickLoad",
        };
    });
    return kAliases[key];
}

static uint32_t BMSkinButtonMask(NSString* canonical) {
    static NSDictionary<NSString*, NSNumber*>* kBits;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        kBits = @{
            @"cross"     : @(NEO_PS1_BTN_CROSS),
            @"circle"    : @(NEO_PS1_BTN_CIRCLE),
            @"square"    : @(NEO_PS1_BTN_SQUARE),
            @"triangle"  : @(NEO_PS1_BTN_TRIANGLE),
            @"up"        : @(NEO_PS1_BTN_UP),
            @"down"      : @(NEO_PS1_BTN_DOWN),
            @"left"      : @(NEO_PS1_BTN_LEFT),
            @"right"     : @(NEO_PS1_BTN_RIGHT),
            @"upLeft"    : @(NEO_PS1_BTN_UP | NEO_PS1_BTN_LEFT),
            @"upRight"   : @(NEO_PS1_BTN_UP | NEO_PS1_BTN_RIGHT),
            @"downLeft"  : @(NEO_PS1_BTN_DOWN | NEO_PS1_BTN_LEFT),
            @"downRight" : @(NEO_PS1_BTN_DOWN | NEO_PS1_BTN_RIGHT),
            @"l1"        : @(NEO_PS1_BTN_L1),
            @"r1"        : @(NEO_PS1_BTN_R1),
            @"l2"        : @(NEO_PS1_BTN_L2),
            @"r2"        : @(NEO_PS1_BTN_R2),
            @"l3"        : @(NEO_PS1_BTN_L3),
            @"r3"        : @(NEO_PS1_BTN_R3),
            @"start"     : @(NEO_PS1_BTN_START),
            @"select"    : @(NEO_PS1_BTN_SELECT),
        };
    });
    return kBits[canonical].unsignedIntValue;
}

static NSString* BMSkinStickFamily(NSString* canonical, NSString** outDir) {
    for (NSString* family in @[ @"leftStick", @"rightStick" ]) {
        for (NSString* dir in BMSkinDirections()) {
            if ([canonical isEqualToString:[family stringByAppendingString:dir]]) {
                if (outDir) *outDir = dir.lowercaseString;
                return family;
            }
        }
    }
    return nil;
}

#pragma mark - Skin Model & 3-Pass Alpha Hit Test

typedef NS_ENUM(NSInteger, BMSkinItemKind) {
    BMSkinItemKindButtons = 0,
    BMSkinItemKindDPad    = 1,
    BMSkinItemKindStick   = 2,
};

@interface BMSkinItem : NSObject
@property(nonatomic, assign) BMSkinItemKind kind;
@property(nonatomic, assign) CGRect frame;
@property(nonatomic, assign) CGRect hitFrame;
@property(nonatomic, copy) NSArray<NSString*>* inputs;
@property(nonatomic, copy) NSDictionary<NSString*, NSString*>* directions;
@property(nonatomic, copy, nullable) NSString* family;
@property(nonatomic, copy, nullable) NSString* assetPath;
@property(nonatomic, copy, nullable) NSString* pressedAssetPath;
@property(nonatomic, copy, nullable) NSString* knobPath;
@property(nonatomic, assign) CGSize knobSize;
@property(nonatomic, strong, nullable) NSData* alphaMap;
@property(nonatomic, assign) CGSize alphaSize;
@end
@implementation BMSkinItem
@end

@interface BMSkinRepresentation : NSObject
@property(nonatomic, copy) NSString* skinName;
@property(nonatomic, assign) BOOL portrait;
@property(nonatomic, assign) CGSize mappingSize;
@property(nonatomic, copy, nullable) NSString* backgroundPath;
@property(nonatomic, copy) NSArray<BMSkinItem*>* items;
@property(nonatomic, assign) BOOL hasScreen;
@property(nonatomic, assign) CGRect screen;
@property(nonatomic, copy, nullable) NSString* cutoutPath;
@property(nonatomic, assign) BOOL translucent;
@end
@implementation BMSkinRepresentation
@end

static NSData* BMSkinExtractAlphaMap(NSString* path, CGSize* outSize) {
    if (path == nil || [path.pathExtension.lowercaseString isEqualToString:@"pdf"]) return nil;
    UIImage* img = [UIImage imageWithContentsOfFile:path];
    CGImageRef cg = img.CGImage;
    if (cg == NULL) return nil;
    const size_t sw = CGImageGetWidth(cg), sh = CGImageGetHeight(cg);
    if (sw == 0 || sh == 0) return nil;
    const double scale = std::min(1.0, 192.0 / (double)std::max(sw, sh));
    const size_t w = std::max<size_t>(1, (size_t)llround((double)sw * scale));
    const size_t h = std::max<size_t>(1, (size_t)llround((double)sh * scale));
    NSMutableData* data = [NSMutableData dataWithLength:w * h];
    CGContextRef ctx = CGBitmapContextCreate(data.mutableBytes, w, h, 8, w, NULL,
                                             (CGBitmapInfo)kCGImageAlphaOnly);
    if (ctx == NULL) return nil;
    CGContextSetInterpolationQuality(ctx, kCGInterpolationNone);
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), cg);
    CGContextRelease(ctx);
    const uint8_t* bytes = (const uint8_t*)data.bytes;
    BOOL hasTransparent = NO;
    for (size_t i = 0; i < w * h; ++i) {
        if (bytes[i] < 128) { hasTransparent = YES; break; }
    }
    if (!hasTransparent) return nil;
    *outSize = CGSizeMake((CGFloat)w, (CGFloat)h);
    return data;
}

static BOOL BMSkinNumber(id value, CGFloat* out) {
    if ([value isKindOfClass:NSNumber.class]) {
        const double v = [(NSNumber*)value doubleValue];
        if (!std::isfinite(v)) return NO;
        *out = (CGFloat)v;
        return YES;
    }
    if ([value isKindOfClass:NSString.class]) {
        const char* s = [(NSString*)value UTF8String];
        if (s == NULL || s[0] == '\0') return NO;
        char* end = NULL;
        const double v = std::strtod(s, &end);
        if (end == s || *end != '\0' || !std::isfinite(v)) return NO;
        *out = (CGFloat)v;
        return YES;
    }
    return NO;
}

static BOOL BMSkinSize(id value, CGSize* out) {
    if (![value isKindOfClass:NSDictionary.class]) return NO;
    CGFloat w = 0, h = 0;
    if (!BMSkinNumber(value[@"width"], &w) && !BMSkinNumber(value[@"w"], &w)) return NO;
    if (!BMSkinNumber(value[@"height"], &h) && !BMSkinNumber(value[@"h"], &h)) return NO;
    if (!(w > 0) || !(h > 0)) return NO;
    *out = CGSizeMake(w, h);
    return YES;
}

static BOOL BMSkinRect(id value, CGRect* out) {
    if (![value isKindOfClass:NSDictionary.class]) return NO;
    CGFloat x = 0, y = 0;
    CGSize sz;
    if (!BMSkinNumber(value[@"x"], &x) || !BMSkinNumber(value[@"y"], &y) || !BMSkinSize(value, &sz)) return NO;
    *out = CGRectMake(x, y, sz.width, sz.height);
    return YES;
}

static UIEdgeInsets BMSkinEdges(id value, UIEdgeInsets fallback) {
    if (![value isKindOfClass:NSDictionary.class]) return fallback;
    UIEdgeInsets e = fallback;
    CGFloat s = 0;
    if (BMSkinNumber(value[@"top"], &s) && s >= 0) e.top = s;
    if (BMSkinNumber(value[@"left"], &s) && s >= 0) e.left = s;
    if (BMSkinNumber(value[@"bottom"], &s) && s >= 0) e.bottom = s;
    if (BMSkinNumber(value[@"right"], &s) && s >= 0) e.right = s;
    return e;
}

static NSString* BMSkinSafeFile(NSString* root, id name) {
    if (![name isKindOfClass:NSString.class]) return nil;
    NSString* rel = (NSString*)name;
    if (rel.length == 0 || rel.length > 255 || [rel hasPrefix:@"/"] ||
        [rel.pathComponents containsObject:@".."]) return nil;
    NSString* base = root.stringByStandardizingPath;
    NSString* full = [base stringByAppendingPathComponent:rel].stringByStandardizingPath;
    if (![full hasPrefix:[base stringByAppendingString:@"/"]]) return nil;
    BOOL isDir = NO;
    if (![NSFileManager.defaultManager fileExistsAtPath:full isDirectory:&isDir] || isDir) return nil;
    return full;
}

static NSString* BMSkinBackgroundAsset(NSString* root, id assets) {
    if ([assets isKindOfClass:NSString.class]) return BMSkinSafeFile(root, assets);
    if (![assets isKindOfClass:NSDictionary.class]) return nil;
    for (NSString* key in @[ @"resizable", @"large", @"medium", @"small", @"normal" ]) {
        NSString* p = BMSkinSafeFile(root, assets[key]);
        if (p != nil) return p;
    }
    return nil;
}

static NSDictionary* BMSkinReadJSON(NSString* path) {
    NSData* data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    if (data == nil || data.length == 0 || data.length > 4 * 1024 * 1024) return nil;
    if (data.length >= 3) {
        const uint8_t* b = (const uint8_t*)data.bytes;
        if (b[0] == 0xEF && b[1] == 0xBB && b[2] == 0xBF) {
            data = [data subdataWithRange:NSMakeRange(3, data.length - 3)];
        }
    }
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [obj isKindOfClass:NSDictionary.class] ? obj : nil;
}

static BOOL BMSkinIsInstalledId(id value) {
    if (![value isKindOfClass:NSString.class]) return NO;
    NSString* ident = (NSString*)value;
    if (ident.length == 0 || ident.length > 128 || [ident isEqualToString:@"default"]) return NO;
    NSCharacterSet* allowed = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz0123456789-"];
    return [ident rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound;
}

static id BMSkinScopedValue(NSDictionary* doc, NSString* gameKey, NSString* settingKey) {
    NSDictionary* games = [doc[@"games"] isKindOfClass:NSDictionary.class] ? doc[@"games"] : nil;
    if (gameKey.length > 0 && games != nil) {
        NSDictionary* scope = [games[gameKey] isKindOfClass:NSDictionary.class] ? games[gameKey] : nil;
        if (scope == nil && [gameKey hasPrefix:@"ps1/"]) {
            NSString* alt = [@"psx/" stringByAppendingString:[gameKey substringFromIndex:4]];
            scope = [games[alt] isKindOfClass:NSDictionary.class] ? games[alt] : nil;
        }
        if (scope[settingKey] != nil) return scope[settingKey];
    }
    NSDictionary* console = [doc[@"console"] isKindOfClass:NSDictionary.class] ? doc[@"console"] : nil;
    return console[settingKey];
}

static NSDictionary* BMSkinPickLayout(NSDictionary* info, NSString* orientation) {
    NSDictionary* reps = [info[@"representations"] isKindOfClass:NSDictionary.class] ? info[@"representations"] : nil;
    if (reps == nil) return nil;
    const BOOL pad = (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad);
    const CGSize native = UIScreen.mainScreen.nativeBounds.size;
    const CGFloat shortSide = MIN(native.width, native.height);
    const BOOL tall = (shortSide > 0 && MAX(native.width, native.height) / shortSide > 2.0);
    NSArray* devices = pad ? @[ @"ipad", @"iphone" ] : @[ @"iphone", @"ipad" ];
    NSArray* displays = (tall || pad) ? @[ @"edgeToEdge", @"standard", @"splitView" ]
                                      : @[ @"standard", @"edgeToEdge", @"splitView" ];
    for (NSString* dev in devices) {
        NSDictionary* byDisp = [reps[dev] isKindOfClass:NSDictionary.class] ? reps[dev] : nil;
        if (byDisp == nil) continue;
        for (NSString* disp in displays) {
            NSDictionary* byOrient = [byDisp[disp] isKindOfClass:NSDictionary.class] ? byDisp[disp] : nil;
            if (byOrient == nil && [disp isEqualToString:@"standard"] &&
                (byDisp[@"portrait"] != nil || byDisp[@"landscape"] != nil)) {
                byOrient = byDisp;
            }
            if (byOrient == nil) continue;
            NSDictionary* layout = [byOrient[orientation] isKindOfClass:NSDictionary.class]
                                       ? byOrient[orientation]
                                       : nil;
            if (layout != nil) return layout;
        }
    }
    return nil;
}

static BMSkinRepresentation* BMSkinParseLayout(NSDictionary* layout, NSString* root,
                                               NSString* skinName, BOOL portrait) {
    CGSize mapping;
    if (!BMSkinSize(layout[@"mappingSize"], &mapping)) return nil;
    const UIEdgeInsets defaultEdges = BMSkinEdges(layout[@"extendedEdges"], UIEdgeInsetsZero);
    NSArray* rawItems = [layout[@"items"] isKindOfClass:NSArray.class] ? layout[@"items"] : @[];
    NSMutableArray<BMSkinItem*>* items = [NSMutableArray array];
    NSUInteger usable = 0;

    for (id rawObj in rawItems) {
        if (![rawObj isKindOfClass:NSDictionary.class]) continue;
        NSDictionary* obj = (NSDictionary*)rawObj;
        CGRect frame;
        if (!BMSkinRect(obj[@"frame"], &frame)) continue;

        BMSkinItem* item = [BMSkinItem new];
        item.frame = frame;
        const UIEdgeInsets e = BMSkinEdges(obj[@"extendedEdges"], defaultEdges);
        item.hitFrame = CGRectMake(frame.origin.x - e.left, frame.origin.y - e.top,
                                   frame.size.width + e.left + e.right,
                                   frame.size.height + e.top + e.bottom);
        item.inputs = @[];
        item.directions = @{};

        id inputs = obj[@"inputs"];
        if ([inputs isKindOfClass:NSDictionary.class]) {
            NSMutableDictionary<NSString*, NSString*>* dirs = [NSMutableDictionary dictionary];
            NSString* family = nil;
            BOOL isAnalog = YES;
            for (NSString* d in BMSkinDirections()) {
                NSString* lower = d.lowercaseString;
                NSString* canonical = BMSkinCanonicalInput([(NSDictionary*)inputs objectForKey:lower]);
                if (canonical == nil) continue;
                dirs[lower] = canonical;
                NSString* sDir = nil;
                NSString* fam = BMSkinStickFamily(canonical, &sDir);
                if (fam == nil || ![sDir isEqualToString:lower] ||
                    (family != nil && ![family isEqualToString:fam])) {
                    isAnalog = NO;
                }
                family = family ?: fam;
            }
            item.directions = dirs;
            item.kind = (isAnalog && family != nil) ? BMSkinItemKindStick : BMSkinItemKindDPad;
            if (item.kind == BMSkinItemKindStick) item.family = family;
            NSDictionary* ts = [obj[@"thumbstick"] isKindOfClass:NSDictionary.class] ? obj[@"thumbstick"] : nil;
            CGSize knob;
            if (ts != nil && BMSkinSize(ts, &knob)) {
                item.knobPath = BMSkinSafeFile(root, ts[@"name"]);
                item.knobSize = knob;
            }
            if (dirs.count > 0) usable++;
        } else if ([inputs isKindOfClass:NSArray.class]) {
            NSMutableArray<NSString*>* list = [NSMutableArray array];
            for (id raw in (NSArray*)inputs) {
                NSString* canonical = BMSkinCanonicalInput(raw);
                if (canonical != nil && ![list containsObject:canonical]) [list addObject:canonical];
            }
            item.kind = BMSkinItemKindButtons;
            item.inputs = list;
            if (list.count > 0) usable++;
        } else if ([inputs isKindOfClass:NSString.class]) {
            NSString* canonical = BMSkinCanonicalInput(inputs);
            if (canonical != nil) {
                item.kind = BMSkinItemKindButtons;
                item.inputs = @[ canonical ];
                usable++;
            }
        }

        id asset = obj[@"asset"];
        if ([asset isKindOfClass:NSString.class]) {
            item.assetPath = BMSkinSafeFile(root, asset);
        } else if ([asset isKindOfClass:NSDictionary.class]) {
            item.assetPath = BMSkinSafeFile(root, asset[@"normal"]);
            item.pressedAssetPath = BMSkinSafeFile(root, asset[@"pressed"]);
        }
        CGSize alphaSize = CGSizeZero;
        item.alphaMap = BMSkinExtractAlphaMap(item.assetPath, &alphaSize);
        item.alphaSize = alphaSize;

        if (item.inputs.count == 0 && item.directions.count == 0 && item.assetPath == nil) continue;
        [items addObject:item];
    }
    if (usable == 0) return nil;

    BMSkinRepresentation* rep = [BMSkinRepresentation new];
    rep.skinName = skinName ?: @"";
    rep.portrait = portrait;
    rep.mappingSize = mapping;
    rep.items = items;
    rep.backgroundPath = BMSkinBackgroundAsset(root, layout[@"assets"]);
    rep.translucent = [layout[@"translucent"] isKindOfClass:NSNumber.class] && [layout[@"translucent"] boolValue];

    CGRect screen;
    if (BMSkinRect(layout[@"gameScreenFrame"], &screen)) {
        rep.hasScreen = YES;
        rep.screen = screen;
    } else if ([layout[@"screens"] isKindOfClass:NSArray.class]) {
        for (id entry in (NSArray*)layout[@"screens"]) {
            if ([entry isKindOfClass:NSDictionary.class] && BMSkinRect(entry[@"outputFrame"], &screen)) {
                rep.hasScreen = YES;
                rep.screen = screen;
                rep.cutoutPath = BMSkinSafeFile(root, entry[@"screenCutout"]);
                break;
            }
        }
    }
    return rep;
}

#pragma mark - Image Rendering & Layout Math

static UIImage* BMSkinRenderPDF(NSString* path, CGSize points) {
    CGPDFDocumentRef doc = CGPDFDocumentCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path]);
    if (doc == NULL) return nil;
    CGPDFPageRef page = CGPDFDocumentGetPage(doc, 1);
    const CGRect box = (page != NULL) ? CGPDFPageGetBoxRect(page, kCGPDFCropBox) : CGRectZero;
    UIImage* img = nil;
    if (page != NULL && box.size.width > 0 && box.size.height > 0) {
        UIGraphicsImageRendererFormat* fmt = [UIGraphicsImageRendererFormat preferredFormat];
        fmt.opaque = NO;
        img = [[[UIGraphicsImageRenderer alloc] initWithSize:points format:fmt]
            imageWithActions:^(UIGraphicsImageRendererContext* ctx) {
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

static NSCache<NSString*, UIImage*>* BMSkinImageCache(void) {
    static NSCache<NSString*, UIImage*>* cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.countLimit = 96;
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                                                        object:nil
                                                         queue:nil
                                                    usingBlock:^(__unused NSNotification* note) {
            [cache removeAllObjects];
        }];
    });
    return cache;
}

static UIImage* BMSkinLoadImage(NSString* path, CGSize points) {
    if (path == nil || !(points.width >= 1) || !(points.height >= 1) ||
        points.width > 4096 || points.height > 4096) return nil;
    NSCache<NSString*, UIImage*>* cache = BMSkinImageCache();
    const BOOL isPdf = [path.pathExtension.lowercaseString isEqualToString:@"pdf"];
    NSString* key = isPdf ? [NSString stringWithFormat:@"%@|%.0fx%.0f", path, points.width, points.height] : path;
    UIImage* img = [cache objectForKey:key];
    if (img == nil) {
        img = isPdf ? BMSkinRenderPDF(path, points) : [UIImage imageWithContentsOfFile:path];
        if (img != nil) [cache setObject:img forKey:key];
    }
    return img;
}

static CGRect BMSkinScaleRect(CGRect r, CGSize mapping, CGRect skinRect) {
    const CGFloat sx = skinRect.size.width / mapping.width;
    const CGFloat sy = skinRect.size.height / mapping.height;
    return CGRectMake(skinRect.origin.x + r.origin.x * sx,
                      skinRect.origin.y + r.origin.y * sy,
                      r.size.width * sx, r.size.height * sy);
}

static CGRect BMSkinAspectFit(CGRect bounds, CGFloat aspect) {
    if (!(aspect > 0) || !(bounds.size.width > 0) || !(bounds.size.height > 0)) return bounds;
    CGFloat w = bounds.size.width, h = w / aspect;
    if (h > bounds.size.height) {
        h = bounds.size.height;
        w = h * aspect;
    }
    return CGRectMake(bounds.origin.x + (bounds.size.width - w) * 0.5,
                      bounds.origin.y + (bounds.size.height - h) * 0.5,
                      w, h);
}

static CGRect BMSkinPlace(BMSkinRepresentation* skin, CGRect bounds, UIEdgeInsets insets, CGRect* outSkinRect) {
    const CGSize mapping = skin.mappingSize;
    const CGFloat w = bounds.size.width, h = bounds.size.height;
    const CGFloat pinnedH = w * mapping.height / mapping.width;
    CGRect gameArea = bounds;
    if (skin.portrait && !skin.hasScreen && pinnedH <= h) {
        *outSkinRect = CGRectMake(0, h - pinnedH, w, pinnedH);
        const CGFloat top = MIN(insets.top, outSkinRect->origin.y);
        gameArea = CGRectMake(0, top, w, MAX(outSkinRect->origin.y - top, 1));
    } else {
        *outSkinRect = BMSkinAspectFit(bounds, mapping.width / mapping.height);
    }
    return skin.hasScreen ? BMSkinScaleRect(skin.screen, mapping, *outSkinRect) : gameArea;
}

#pragma mark - Overlay Implementation

@interface BMSkinTrack : NSObject
@property(nonatomic, assign) NSInteger itemIndex;
@property(nonatomic, assign) CGPoint location;
@end
@implementation BMSkinTrack
@end

@implementation BeetleMetalSkinOverlay {
    NSString* _resolvedSkinsDir;
    NSString* _resolvedFrontendDir;
    NSString* _gameKey;
    BMSkinRepresentation* _portrait;
    BMSkinRepresentation* _landscape;
    BMSkinRepresentation* _current;
    CGFloat _userOpacity;
    BOOL _hasUserOpacity;
    CGSize _laidOutSize;
    UIEdgeInsets _laidOutInsets;
    CGRect _skinRect;
    UIImageView* _background;
    CAShapeLayer* _backgroundMask;
    CALayer* _cutoutMask;
    NSString* _cutoutPath;
    UIImage* _cutoutImage;
    NSMutableArray<UIImageView*>* _itemViews;
    NSMutableArray<UIImageView*>* _knobViews;
    NSMutableDictionary<NSNumber*, UIImageView*>* _armViews;
    NSMapTable<UITouch*, BMSkinTrack*>* _tracks;
    NSSet<NSString*>* _pressedCanonical;
    NSSet<NSNumber*>* _pressedItems;
    NSDictionary<NSNumber*, NSSet<NSString*>*>* _pressedArms;
    uint32_t _lastButtonMask;
    CGPoint _lastLeftStick;
    CGPoint _lastRightStick;
    UIImpactFeedbackGenerator* _haptics;
}

static NSString* BMSkinDefaultSkinsDir(NSString* skinsDir) {
    if (skinsDir.length > 0) return skinsDir;
    NSString* docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"";
    return [[docs stringByAppendingPathComponent:@"Libretro"] stringByAppendingPathComponent:@"Skins"];
}

static NSString* BMSkinDefaultFrontendDir(NSString* frontendDir) {
    if (frontendDir.length > 0) return frontendDir;
    NSString* docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"";
    return [[docs stringByAppendingPathComponent:@"Libretro"] stringByAppendingPathComponent:@"Config/Frontend"];
}

+ (NSArray<NSDictionary<NSString*, id>*>*)installedPlayStationSkinsInDirectory:(nullable NSString*)skinsDir {
    NSString* resolvedSkins = BMSkinDefaultSkinsDir(skinsDir);
    NSFileManager* fm = NSFileManager.defaultManager;
    NSArray<NSString*>* entries = [fm contentsOfDirectoryAtPath:resolvedSkins error:nil];
    NSMutableArray<NSDictionary<NSString*, id>*>* out = [NSMutableArray array];
    for (NSString* ident in entries) {
        if (!BMSkinIsInstalledId(ident)) continue;
        NSString* root = [resolvedSkins stringByAppendingPathComponent:ident];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:root isDirectory:&isDir] || !isDir) continue;
        NSDictionary* info = BMSkinReadJSON([root stringByAppendingPathComponent:@"info.json"]);
        if (info == nil || !BMSkinIsPlayStationGameType(info[@"gameTypeIdentifier"])) continue;
        NSDictionary* portraitLayout = BMSkinPickLayout(info, @"portrait");
        NSDictionary* landscapeLayout = BMSkinPickLayout(info, @"landscape");
        if (portraitLayout == nil && landscapeLayout == nil) continue;
        NSString* name = [info[@"name"] isKindOfClass:NSString.class] && [info[@"name"] length] > 0
                             ? info[@"name"]
                             : ident;
        NSString* author = [info[@"author"] isKindOfClass:NSString.class] ? info[@"author"] : @"";
        [out addObject:@{
            @"id": ident,
            @"name": name,
            @"author": author,
            @"portrait": @(portraitLayout != nil),
            @"landscape": @(landscapeLayout != nil),
        }];
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary* a, NSDictionary* b) {
        return [(NSString*)a[@"name"] localizedCaseInsensitiveCompare:(NSString*)b[@"name"]];
    }];
    return out;
}

- (NSDictionary*)readSelectionDocument {
    NSString* psxJsonPath = [_resolvedFrontendDir stringByAppendingPathComponent:@"psx.json"];
    NSDictionary* selection = BMSkinReadJSON(psxJsonPath);
    if (selection == nil) {
        NSString* ps1JsonPath = [_resolvedFrontendDir stringByAppendingPathComponent:@"ps1.json"];
        selection = BMSkinReadJSON(ps1JsonPath);
    }
    return selection;
}

- (NSString*)effectiveStoredGameKeyInDoc:(NSDictionary*)doc {
    if (_gameKey.length == 0) return nil;
    NSDictionary* games = [doc[@"games"] isKindOfClass:NSDictionary.class] ? doc[@"games"] : nil;
    if (games[_gameKey] != nil) return _gameKey;
    if ([_gameKey hasPrefix:@"ps1/"]) {
        NSString* alt = [@"psx/" stringByAppendingString:[_gameKey substringFromIndex:4]];
        if (games[alt] != nil) return alt;
    }
    return _gameKey;
}

- (void)loadSelectionFromDisk {
    _portrait = nil;
    _landscape = nil;
    _hasUserOpacity = NO;
    _userOpacity = 1.0;

    NSDictionary* selection = [self readSelectionDocument];
    if (selection != nil) {
        id opVal = BMSkinScopedValue(selection, _gameKey, @"controls.opacity");
        CGFloat op = 1.0;
        if (BMSkinNumber(opVal, &op)) {
            _hasUserOpacity = YES;
            _userOpacity = MIN(MAX(op, 0.15), 1.0);
        }
        for (NSString* orientation in @[ @"portrait", @"landscape" ]) {
            id sel = BMSkinScopedValue(selection, _gameKey, [@"skin." stringByAppendingString:orientation]);
            if (!BMSkinIsInstalledId(sel)) continue;
            NSString* ident = (NSString*)sel;
            NSString* root = [_resolvedSkinsDir stringByAppendingPathComponent:ident];
            NSDictionary* info = BMSkinReadJSON([root stringByAppendingPathComponent:@"info.json"]);
            if (info == nil || !BMSkinIsPlayStationGameType(info[@"gameTypeIdentifier"])) continue;
            NSDictionary* layout = BMSkinPickLayout(info, orientation);
            NSString* name = [info[@"name"] isKindOfClass:NSString.class] ? info[@"name"] : ident;
            BMSkinRepresentation* rep =
                (layout != nil) ? BMSkinParseLayout(layout, root, name, [orientation isEqualToString:@"portrait"]) : nil;
            if (rep == nil) continue;
            if ([orientation isEqualToString:@"portrait"]) {
                _portrait = rep;
            } else {
                _landscape = rep;
            }
        }
    }
}

- (instancetype)initWithSkinsDir:(NSString*)skinsDir
                     frontendDir:(NSString*)frontendDir
                         gameKey:(NSString*)gameKey {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;

    _tracks = [NSMapTable strongToStrongObjectsMapTable];
    _pressedCanonical = [NSSet set];
    _pressedItems = [NSSet set];
    _pressedArms = @{};
    _itemViews = [NSMutableArray array];
    _knobViews = [NSMutableArray array];
    _armViews = [NSMutableDictionary dictionary];
    _skinRect = CGRectNull;
    _screenFrame = CGRectNull;
    _userOpacity = 1.0;
    _hapticsEnabled = NO;
    _haptics = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    self.backgroundColor = UIColor.clearColor;
    self.multipleTouchEnabled = YES;
    self.accessibilityIdentifier = @"beetle_metal.skin.overlay";

    _resolvedSkinsDir = [BMSkinDefaultSkinsDir(skinsDir) copy];
    _resolvedFrontendDir = [BMSkinDefaultFrontendDir(frontendDir) copy];
    _gameKey = [gameKey copy];
    [self loadSelectionFromDisk];

    _background = [UIImageView new];
    _background.contentMode = UIViewContentModeScaleToFill;
    _backgroundMask = [CAShapeLayer layer];
    _backgroundMask.fillRule = kCAFillRuleEvenOdd;
    _cutoutMask = [CALayer layer];
    _cutoutMask.contentsGravity = kCAGravityResize;
    [self addSubview:_background];
    return self;
}

- (CGFloat)configuredOpacity {
    return [self effectiveOpacity];
}

- (BOOL)hasGameSpecificSkinSelection {
    if (_gameKey.length == 0) return NO;
    NSDictionary* doc = [self readSelectionDocument];
    NSDictionary* games = [doc[@"games"] isKindOfClass:NSDictionary.class] ? doc[@"games"] : nil;
    NSString* gk = [self effectiveStoredGameKeyInDoc:doc];
    NSDictionary* scope = (gk != nil && [games[gk] isKindOfClass:NSDictionary.class]) ? games[gk] : nil;
    if (scope == nil) return NO;
    return scope[@"skin.portrait"] != nil || scope[@"skin.landscape"] != nil || scope[@"controls.opacity"] != nil;
}

- (NSString*)selectedSkinIdForOrientation:(NSString*)orientation gameScope:(BOOL)gameScope {
    NSDictionary* doc = [self readSelectionDocument];
    NSString* key = [@"skin." stringByAppendingString:(orientation ?: @"landscape")];
    id val = nil;
    if (gameScope && _gameKey.length > 0) {
        val = BMSkinScopedValue(doc, _gameKey, key);
    } else {
        NSDictionary* console = [doc[@"console"] isKindOfClass:NSDictionary.class] ? doc[@"console"] : nil;
        val = console[key];
    }
    return BMSkinIsInstalledId(val) ? (NSString*)val : @"default";
}

- (BOOL)writeFrontendKey:(NSString*)settingKey value:(nullable id)value gameScope:(BOOL)gameScope {
    if (settingKey.length == 0) return NO;
    NSString* psxJsonPath = [_resolvedFrontendDir stringByAppendingPathComponent:@"psx.json"];
    NSMutableDictionary* doc = [[self readSelectionDocument] mutableCopy] ?: [NSMutableDictionary dictionary];
    doc[@"version"] = @1;
    if (gameScope && _gameKey.length > 0) {
        NSMutableDictionary* games = [doc[@"games"] isKindOfClass:NSDictionary.class]
                                         ? [doc[@"games"] mutableCopy]
                                         : [NSMutableDictionary dictionary];
        NSString* gk = [self effectiveStoredGameKeyInDoc:doc] ?: _gameKey;
        NSMutableDictionary* entry = [games[gk] isKindOfClass:NSDictionary.class]
                                         ? [games[gk] mutableCopy]
                                         : [NSMutableDictionary dictionary];
        if (value != nil) {
            entry[settingKey] = value;
        } else {
            [entry removeObjectForKey:settingKey];
        }
        if (entry.count > 0) {
            games[gk] = entry;
        } else {
            [games removeObjectForKey:gk];
        }
        doc[@"games"] = games;
    } else {
        NSMutableDictionary* console = [doc[@"console"] isKindOfClass:NSDictionary.class]
                                           ? [doc[@"console"] mutableCopy]
                                           : [NSMutableDictionary dictionary];
        if (value != nil) {
            console[settingKey] = value;
        } else {
            [console removeObjectForKey:settingKey];
        }
        doc[@"console"] = console;
    }
    [NSFileManager.defaultManager createDirectoryAtPath:_resolvedFrontendDir
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
    NSData* encoded = [NSJSONSerialization dataWithJSONObject:doc options:NSJSONWritingPrettyPrinted error:nil];
    if (!encoded) return NO;
    return [encoded writeToFile:psxJsonPath atomically:YES];
}

- (BOOL)setSkinId:(nullable NSString*)skinId
    forOrientation:(NSString*)orientation
         gameScope:(BOOL)gameScope {
    if (![orientation isEqualToString:@"portrait"] && ![orientation isEqualToString:@"landscape"]) return NO;
    NSString* key = [@"skin." stringByAppendingString:orientation];
    NSString* stored = BMSkinIsInstalledId(skinId) ? skinId : @"default";
    if (!gameScope && [stored isEqualToString:@"default"]) {
        // Console scope: "default" removes custom override.
        stored = nil;
    }
    const BOOL ok = [self writeFrontendKey:key value:stored gameScope:gameScope];
    if (ok) {
        [self reloadSelection];
    }
    return ok;
}

- (BOOL)setOpacity:(CGFloat)opacity gameScope:(BOOL)gameScope {
    const CGFloat clamped = MIN(MAX(opacity, 0.15), 1.0);
    const double rounded = std::round((double)clamped * 100.0) / 100.0;
    const BOOL ok = [self writeFrontendKey:@"controls.opacity" value:@(rounded) gameScope:gameScope];
    if (ok) {
        [self reloadSelection];
    }
    return ok;
}

- (void)reloadSelection {
    [self releaseAllInputs];
    [self loadSelectionFromDisk];
    _current = nil;
    _laidOutSize = CGSizeZero;
    _laidOutInsets = UIEdgeInsetsZero;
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
    for (BMSkinItem* item in _current.items) {
        if ([item.inputs containsObject:@"menu"]) return YES;
    }
    return NO;
}

- (NSString*)activeSkinName {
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
    for (UIView* v in _itemViews) [v removeFromSuperview];
    for (UIView* v in _knobViews) [v removeFromSuperview];
    [_itemViews removeAllObjects];
    [_knobViews removeAllObjects];
    [_armViews removeAllObjects];
    _background.image = nil;
    if (_current == nil) return;

    const CGFloat opacity = [self effectiveOpacity];
    _background.alpha = opacity;
    for (BMSkinItem* item in _current.items) {
        UIImageView* iv = [UIImageView new];
        iv.contentMode = UIViewContentModeScaleToFill;
        iv.alpha = opacity;
        iv.hidden = (item.assetPath == nil);
        [self addSubview:iv];
        [_itemViews addObject:iv];

        UIImageView* knob = [UIImageView new];
        knob.contentMode = UIViewContentModeScaleToFill;
        knob.alpha = opacity;
        knob.hidden = (item.kind != BMSkinItemKindStick || item.knobPath == nil);
        [self addSubview:knob];
        [_knobViews addObject:knob];
    }
}

- (UIImage*)screenCutoutImage {
    NSString* p = _current.cutoutPath;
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
    BMSkinRepresentation* rep = (bounds.size.height > bounds.size.width) ? _portrait : _landscape;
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
        _screenFrame = CGRectNull;
        _background.hidden = YES;
        if (self.onLayoutChanged) self.onLayoutChanged();
        return;
    }

    const CGSize mapping = _current.mappingSize;
    _screenFrame = BMSkinPlace(_current, bounds, insets, &_skinRect);

    _background.hidden = (_current.backgroundPath == nil);
    _background.frame = _skinRect;
    _background.image = BMSkinLoadImage(_current.backgroundPath, _skinRect.size);

    UIImage* cutout = _current.hasScreen ? [self screenCutoutImage] : nil;
    if (cutout != nil) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _cutoutMask.frame = _background.bounds;
        _cutoutMask.contents = (__bridge id)cutout.CGImage;
        [CATransaction commit];
        _background.layer.mask = _cutoutMask;
    } else if (_current.hasScreen) {
        UIBezierPath* path = [UIBezierPath bezierPathWithRect:_background.bounds];
        [path appendPath:[UIBezierPath bezierPathWithRect:[self convertRect:_screenFrame toView:_background]]];
        _backgroundMask.frame = _background.bounds;
        _backgroundMask.path = path.CGPath;
        _background.layer.mask = _backgroundMask;
    } else {
        _background.layer.mask = nil;
    }

    [_current.items enumerateObjectsUsingBlock:^(BMSkinItem* item, NSUInteger idx, __unused BOOL* stop) {
        UIImageView* iv = self->_itemViews[idx];
        iv.frame = BMSkinScaleRect(item.frame, mapping, self->_skinRect);
        iv.image = BMSkinLoadImage(item.assetPath, iv.frame.size);
        iv.highlightedImage = BMSkinLoadImage(item.pressedAssetPath, iv.frame.size);
    }];
    [self refreshPressedViews];
    if (self.onLayoutChanged) self.onLayoutChanged();
}

- (CGRect)knobFrameForItem:(BMSkinItem*)item frame:(CGRect)frame vector:(CGPoint)v {
    const CGFloat factor = (item.frame.size.width > 0) ? (frame.size.width / item.frame.size.width) : 1.0;
    CGFloat w = item.knobSize.width * factor, h = item.knobSize.height * factor;
    if (!(w > 0) || !(h > 0)) { w = frame.size.width * 0.5; h = frame.size.height * 0.5; }
    const CGFloat tx = (frame.size.width - w > 0.001) ? (frame.size.width - w) * 0.5 : frame.size.width * 0.25;
    const CGFloat ty = (frame.size.height - h > 0.001) ? (frame.size.height - h) * 0.5 : frame.size.height * 0.25;
    const CGFloat x = CGRectGetMidX(frame) + MIN(MAX(v.x, -1.0), 1.0) * tx;
    const CGFloat y = CGRectGetMidY(frame) + MIN(MAX(v.y, -1.0), 1.0) * ty;
    return CGRectMake(x - w * 0.5, y - h * 0.5, w, h);
}

- (void)showArms:(NSSet<NSString*>*)arms index:(NSUInteger)idx on:(UIImageView*)view {
    UIImageView* arm = _armViews[@(idx)];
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
    UIBezierPath* path = [UIBezierPath bezierPath];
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
    CAShapeLayer* mask = (CAShapeLayer*)arm.layer.mask;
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
    [_current.items enumerateObjectsUsingBlock:^(BMSkinItem* item, NSUInteger idx, __unused BOOL* stop) {
        UIImageView* iv = self->_itemViews[idx];
        const BOOL pressed = [self->_pressedItems containsObject:@(idx)];
        iv.highlighted = pressed && iv.highlightedImage != nil;
        if (item.kind == BMSkinItemKindDPad && iv.highlightedImage != nil) {
            iv.highlighted = NO;
            [self showArms:(pressed ? self->_pressedArms[@(idx)] : nil) index:idx on:iv];
        }
        iv.alpha = (pressed && iv.highlightedImage == nil) ? opacity * 0.6 : opacity;
        UIImageView* knob = self->_knobViews[idx];
        if (knob.hidden) return;
        const CGRect f = BMSkinScaleRect(item.frame, mapping, self->_skinRect);
        const CGPoint vec = [item.family isEqualToString:@"rightStick"] ? self->_lastRightStick : self->_lastLeftStick;
        knob.frame = [self knobFrameForItem:item frame:f vector:vec];
        if (knob.image == nil || !CGSizeEqualToSize(knob.image.size, knob.frame.size)) {
            knob.image = BMSkinLoadImage(item.knobPath, knob.frame.size);
        }
    }];
}

#pragma mark - Touch Hit Testing & Routing

- (UIView*)hitTest:(CGPoint)point withEvent:(UIEvent*)event {
    if (self.hidden || self.controlsHidden || !self.userInteractionEnabled ||
        self.alpha < 0.01 || _current == nil || CGRectIsNull(_skinRect)) {
        return nil;
    }
    return CGRectContainsPoint(_skinRect, point) ? self : nil;
}

static BOOL BMSkinAlphaOpaqueAt(BMSkinItem* item, CGPoint local) {
    if (item.alphaMap == nil || item.alphaSize.width <= 0 || item.alphaSize.height <= 0) return YES;
    const long aw = (long)item.alphaSize.width, ah = (long)item.alphaSize.height;
    long u = (long)((local.x - item.frame.origin.x) / item.frame.size.width * (double)aw);
    long v = (long)((local.y - item.frame.origin.y) / item.frame.size.height * (double)ah);
    if (u < 0) u = 0; else if (u >= aw) u = aw - 1;
    if (v < 0) v = 0; else if (v >= ah) v = ah - 1;
    const uint8_t* bytes = (const uint8_t*)item.alphaMap.bytes;
    return bytes[v * aw + u] >= 128;
}

- (NSInteger)itemAtPoint:(CGPoint)point {
    if (_current == nil || CGRectIsNull(_skinRect)) return -1;
    const CGSize mapping = _current.mappingSize;
    const CGPoint local = CGPointMake((point.x - _skinRect.origin.x) * mapping.width / _skinRect.size.width,
                                      (point.y - _skinRect.origin.y) * mapping.height / _skinRect.size.height);
    NSArray<BMSkinItem*>* items = _current.items;
    const NSInteger count = (NSInteger)items.count;
    // Pass 1: drawn opaque sprite (topmost wins)
    for (NSInteger i = count - 1; i >= 0; --i) {
        BMSkinItem* item = items[(NSUInteger)i];
        if (item.inputs.count == 0 && item.directions.count == 0) continue;
        if (CGRectContainsPoint(item.frame, local) && BMSkinAlphaOpaqueAt(item, local)) return i;
    }
    // Pass 2 & 3: nearest centre in frame, then nearest centre in hitFrame
    for (int pass = 0; pass < 2; ++pass) {
        NSInteger best = -1;
        double bestD2 = 0.0;
        for (NSInteger i = count - 1; i >= 0; --i) {
            BMSkinItem* item = items[(NSUInteger)i];
            if (item.inputs.count == 0 && item.directions.count == 0) continue;
            const CGRect box = (pass == 0) ? item.frame : item.hitFrame;
            if (!CGRectContainsPoint(box, local)) continue;
            const double dx = local.x - CGRectGetMidX(item.frame);
            const double dy = local.y - CGRectGetMidY(item.frame);
            const double d2 = dx * dx + dy * dy;
            if (best < 0 || d2 < bestD2) { best = i; bestD2 = d2; }
        }
        if (best >= 0) return best;
    }
    return -1;
}

- (NSArray<NSString*>*)dpadDirectionsAt:(CGPoint)loc frame:(CGRect)frame {
    const CGFloat x = (loc.x - CGRectGetMidX(frame)) / MAX(frame.size.width * 0.5, 1.0);
    const CGFloat y = (loc.y - CGRectGetMidY(frame)) / MAX(frame.size.height * 0.5, 1.0);
    if (std::hypot(x, y) < 0.2) return @[];
    const double angle = std::atan2((double)y, (double)x) * 180.0 / M_PI;
    NSMutableArray<NSString*>* dirs = [NSMutableArray array];
    if (angle > -67.5 && angle < 67.5)   [dirs addObject:@"right"];
    if (angle > 22.5 && angle < 157.5)   [dirs addObject:@"down"];
    if (angle > 112.5 || angle < -112.5) [dirs addObject:@"left"];
    if (angle > -157.5 && angle < -22.5) [dirs addObject:@"up"];
    return dirs;
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    for (UITouch* t in touches) {
        BMSkinTrack* tr = [BMSkinTrack new];
        tr.location = [t locationInView:self];
        tr.itemIndex = [self itemAtPoint:tr.location];
        [_tracks setObject:tr forKey:t];
    }
    if (self.hapticsEnabled) [_haptics prepare];
    [self updateInputs];
}

- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    for (UITouch* t in touches) {
        BMSkinTrack* tr = [_tracks objectForKey:t];
        if (tr == nil) continue;
        tr.location = [t locationInView:self];
        const BOOL isStick = (tr.itemIndex >= 0 && _current != nil &&
                              tr.itemIndex < (NSInteger)_current.items.count &&
                              _current.items[(NSUInteger)tr.itemIndex].kind == BMSkinItemKindStick);
        if (!isStick) tr.itemIndex = [self itemAtPoint:tr.location];
    }
    [self updateInputs];
}

- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    for (UITouch* t in touches) [_tracks removeObjectForKey:t];
    [self updateInputs];
}

- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    [self touchesEnded:touches withEvent:event];
}

- (void)releaseAllInputs {
    [_tracks removeAllObjects];
    [self updateInputs];
}

- (void)updateInputs {
    NSMutableSet<NSString*>* pressed = [NSMutableSet set];
    NSMutableSet<NSNumber*>* pressedItems = [NSMutableSet set];
    NSMutableDictionary<NSNumber*, NSSet<NSString*>*>* pressedArms = [NSMutableDictionary dictionary];
    CGPoint leftStick = CGPointZero;
    CGPoint rightStick = CGPointZero;
    BOOL leftActive = NO, rightActive = NO;

    const CGSize mapping = _current ? _current.mappingSize : CGSizeMake(1, 1);
    for (UITouch* t in _tracks) {
        BMSkinTrack* tr = [_tracks objectForKey:t];
        if (tr.itemIndex < 0 || _current == nil || tr.itemIndex >= (NSInteger)_current.items.count) continue;
        BMSkinItem* item = _current.items[(NSUInteger)tr.itemIndex];
        const CGRect frame = BMSkinScaleRect(item.frame, mapping, _skinRect);
        switch (item.kind) {
            case BMSkinItemKindButtons:
                [pressed addObjectsFromArray:item.inputs];
                if (item.inputs.count > 0) [pressedItems addObject:@(tr.itemIndex)];
                break;
            case BMSkinItemKindDPad: {
                NSArray<NSString*>* dirs = [self dpadDirectionsAt:tr.location frame:frame];
                for (NSString* d in dirs) {
                    NSString* canon = item.directions[d];
                    if (canon != nil) [pressed addObject:canon];
                }
                if (dirs.count > 0) {
                    [pressedItems addObject:@(tr.itemIndex)];
                    NSMutableSet<NSString*>* arms = [NSMutableSet setWithArray:dirs];
                    if (pressedArms[@(tr.itemIndex)] != nil) [arms unionSet:pressedArms[@(tr.itemIndex)]];
                    pressedArms[@(tr.itemIndex)] = arms;
                }
                break;
            }
            case BMSkinItemKindStick: {
                CGFloat x = (tr.location.x - CGRectGetMidX(frame)) / MAX(frame.size.width * 0.5, 1.0);
                CGFloat y = (tr.location.y - CGRectGetMidY(frame)) / MAX(frame.size.height * 0.5, 1.0);
                const CGFloat len = std::hypot(x, y);
                if (len > 1.0) { x /= len; y /= len; }
                if ([item.family isEqualToString:@"rightStick"]) {
                    rightStick = CGPointMake(x, y);
                    rightActive = YES;
                } else {
                    leftStick = CGPointMake(x, y);
                    leftActive = YES;
                }
                [pressedItems addObject:@(tr.itemIndex)];
                break;
            }
        }
    }

    uint32_t mask = 0;
    BOOL newlyPressed = NO;
    BOOL triggerMenu = NO, triggerQuickSave = NO, triggerQuickLoad = NO;

    for (NSString* canon in pressed) {
        const BOOL isNew = ![_pressedCanonical containsObject:canon];
        if (isNew) newlyPressed = YES;

        NSString* sDir = nil;
        NSString* fam = BMSkinStickFamily(canon, &sDir);
        if (fam != nil) {
            CGPoint* dst = [fam isEqualToString:@"rightStick"] ? (rightActive ? NULL : &rightStick)
                                                               : (leftActive ? NULL : &leftStick);
            if (dst != NULL) {
                if ([sDir isEqualToString:@"up"])    dst->y = -1.0;
                if ([sDir isEqualToString:@"down"])  dst->y = 1.0;
                if ([sDir isEqualToString:@"left"])  dst->x = -1.0;
                if ([sDir isEqualToString:@"right"]) dst->x = 1.0;
            }
            continue;
        }
        const uint32_t bit = BMSkinButtonMask(canon);
        if (bit != 0) {
            mask |= bit;
            continue;
        }
        if (isNew) {
            if ([canon isEqualToString:@"menu"])      triggerMenu = YES;
            if ([canon isEqualToString:@"quickSave"]) triggerQuickSave = YES;
            if ([canon isEqualToString:@"quickLoad"]) triggerQuickLoad = YES;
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
    if (!CGPointEqualToPoint(leftStick, _lastLeftStick)) {
        _lastLeftStick = leftStick;
        if (self.onLeftStickChanged) self.onLeftStickChanged((float)leftStick.x, (float)leftStick.y);
    }
    if (!CGPointEqualToPoint(rightStick, _lastRightStick)) {
        _lastRightStick = rightStick;
        if (self.onRightStickChanged) self.onRightStickChanged((float)rightStick.x, (float)rightStick.y);
    }

    [self refreshPressedViews];

    if (triggerMenu && self.onMenuAction) {
        dispatch_block_t action = self.onMenuAction;
        dispatch_async(dispatch_get_main_queue(), action);
    } else if (triggerQuickSave && self.onQuickSaveAction) {
        dispatch_block_t action = self.onQuickSaveAction;
        dispatch_async(dispatch_get_main_queue(), action);
    } else if (triggerQuickLoad && self.onQuickLoadAction) {
        dispatch_block_t action = self.onQuickLoadAction;
        dispatch_async(dispatch_get_main_queue(), action);
    }
}

+ (void)clearImageCache {
    [BMSkinImageCache() removeAllObjects];
}

@end
