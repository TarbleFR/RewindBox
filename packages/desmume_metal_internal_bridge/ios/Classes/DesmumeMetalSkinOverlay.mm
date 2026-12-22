// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Custom Nintendo DS controller skin renderer (.deltaskin / .manicskin)
// compatible with RewindBox's shared Libretro skin library:
//   Documents/Libretro/Skins/<id>/info.json
//   Documents/Libretro/Config/Frontend/nds.json

#import "DesmumeMetalSkinOverlay.h"
#import "DesmumeMetalCoreABI.h"

#import <CoreGraphics/CoreGraphics.h>
#include <algorithm>
#include <cmath>
#include <cstdlib>

#pragma mark - Canonical Nintendo DS Input Mapping

static NSString* DMSkinNormKey(NSString* raw) {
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

static NSArray<NSString*>* DMSkinDirections(void) {
    return @[ @"Up", @"Down", @"Left", @"Right" ];
}

static BOOL DMSkinIsNintendoDSGameType(id gameTypeIdentifier) {
    if (![gameTypeIdentifier isKindOfClass:NSString.class]) return NO;
    NSString* trimmed =
        [(NSString*)gameTypeIdentifier stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString* last = [trimmed componentsSeparatedByString:@"."].lastObject ?: @"";
    NSString* key = DMSkinNormKey(last);
    return [@[ @"ds", @"nds", @"nintendods", @"desmume", @"melonds", @"dsgame", @"ndsl" ] containsObject:key];
}

static NSString* DMSkinCanonicalInput(id raw) {
    if (![raw isKindOfClass:NSString.class]) return nil;
    NSString* key = DMSkinNormKey((NSString*)raw);
    if (key.length == 0) return nil;

    for (NSString* prefix in @[ @"leftthumbstick", @"analogstick", @"leftstick", @"leftanalog", @"analog", @"thumbstick" ]) {
        for (NSString* dir in DMSkinDirections()) {
            if ([key isEqualToString:[prefix stringByAppendingString:dir.lowercaseString]]) {
                return [@"stick" stringByAppendingString:dir];
            }
        }
    }
    for (NSString* dir in DMSkinDirections()) {
        NSString* lower = dir.lowercaseString;
        if ([key isEqualToString:lower] || [key isEqualToString:[@"dpad" stringByAppendingString:lower]]) {
            return lower;
        }
    }

    static NSDictionary<NSString*, NSString*>* kAliases;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        kAliases = @{
            @"a": @"a",
            @"b": @"b",
            @"x": @"x",
            @"y": @"y",
            @"l": @"l", @"l1": @"l", @"leftshoulder": @"l",
            @"r": @"r", @"r1": @"r", @"rightshoulder": @"r",
            @"start": @"start", @"run": @"start", @"play": @"start",
            @"select": @"select",
            @"lid": @"lid", @"closelid": @"lid",
            @"mic": @"mic", @"microphone": @"mic",
            @"upleft": @"upLeft", @"leftup": @"upLeft",
            @"upright": @"upRight", @"rightup": @"upRight",
            @"downleft": @"downLeft", @"leftdown": @"downLeft",
            @"downright": @"downRight", @"rightdown": @"downRight",
            @"menu": @"menu", @"pause": @"menu", @"options": @"menu",
            @"quicksave": @"quickSave",
            @"quickload": @"quickLoad",
            @"fastforward": @"fastForward", @"togglefastforward": @"fastForward",
        };
    });
    return kAliases[key];
}

static uint32_t DMSkinButtonMask(NSString* canonical) {
    static NSDictionary<NSString*, NSNumber*>* kBits;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        kBits = @{
            @"a": @(NEO_NDS_BTN_A),
            @"b": @(NEO_NDS_BTN_B),
            @"x": @(NEO_NDS_BTN_X),
            @"y": @(NEO_NDS_BTN_Y),
            @"up": @(NEO_NDS_BTN_UP),
            @"down": @(NEO_NDS_BTN_DOWN),
            @"left": @(NEO_NDS_BTN_LEFT),
            @"right": @(NEO_NDS_BTN_RIGHT),
            @"upLeft": @(NEO_NDS_BTN_UP | NEO_NDS_BTN_LEFT),
            @"upRight": @(NEO_NDS_BTN_UP | NEO_NDS_BTN_RIGHT),
            @"downLeft": @(NEO_NDS_BTN_DOWN | NEO_NDS_BTN_LEFT),
            @"downRight": @(NEO_NDS_BTN_DOWN | NEO_NDS_BTN_RIGHT),
            @"l": @(NEO_NDS_BTN_L),
            @"r": @(NEO_NDS_BTN_R),
            @"start": @(NEO_NDS_BTN_START),
            @"select": @(NEO_NDS_BTN_SELECT),
            @"lid": @(NEO_NDS_BTN_LID),
            @"mic": @(NEO_NDS_BTN_MIC),
            @"stickUp": @(NEO_NDS_BTN_UP),
            @"stickDown": @(NEO_NDS_BTN_DOWN),
            @"stickLeft": @(NEO_NDS_BTN_LEFT),
            @"stickRight": @(NEO_NDS_BTN_RIGHT),
        };
    });
    return kBits[canonical].unsignedIntValue;
}

static BOOL DMSkinIsStickCanonical(NSString* canonical, NSString** outDir) {
    for (NSString* dir in DMSkinDirections()) {
        if ([canonical isEqualToString:[@"stick" stringByAppendingString:dir]]) {
            if (outDir) *outDir = dir.lowercaseString;
            return YES;
        }
    }
    return NO;
}

#pragma mark - Skin Model

typedef NS_ENUM(NSInteger, DMSkinItemKind) {
    DMSkinItemKindButtons     = 0,
    DMSkinItemKindDPad        = 1,
    DMSkinItemKindStick       = 2,
    DMSkinItemKindTouchScreen = 3,
};

typedef NS_ENUM(NSInteger, DMSkinScreenRole) {
    DMSkinScreenRoleCombined = 0,
    DMSkinScreenRoleTop      = 1,
    DMSkinScreenRoleBottom   = 2,
};

@interface DMSkinScreen : NSObject
@property(nonatomic, assign) DMSkinScreenRole role;
@property(nonatomic, assign) CGRect outputFrame;
@property(nonatomic, assign) BOOL appPlacement;
@property(nonatomic, assign) BOOL hasInputFrame;
@property(nonatomic, assign) CGRect inputFrame;
@property(nonatomic, copy, nullable) NSString* cutoutPath;
@end
@implementation DMSkinScreen
@end

@interface DMSkinItem : NSObject
@property(nonatomic, assign) DMSkinItemKind kind;
@property(nonatomic, assign) CGRect frame;
@property(nonatomic, assign) CGRect hitFrame;
@property(nonatomic, copy) NSArray<NSString*>* inputs;
@property(nonatomic, copy) NSDictionary<NSString*, NSString*>* directions;
@property(nonatomic, copy, nullable) NSString* assetPath;
@property(nonatomic, copy, nullable) NSString* pressedAssetPath;
@property(nonatomic, copy, nullable) NSString* knobPath;
@property(nonatomic, assign) CGSize knobSize;
@property(nonatomic, strong, nullable) NSData* alphaMap;
@property(nonatomic, assign) CGSize alphaSize;
@end
@implementation DMSkinItem
@end

@interface DMSkinRepresentation : NSObject
@property(nonatomic, copy) NSString* skinId;
@property(nonatomic, copy) NSString* skinName;
@property(nonatomic, assign) BOOL portrait;
@property(nonatomic, assign) CGSize mappingSize;
@property(nonatomic, copy, nullable) NSString* backgroundPath;
@property(nonatomic, copy) NSArray<DMSkinItem*>* items;
@property(nonatomic, copy) NSArray<DMSkinScreen*>* screens;
@property(nonatomic, assign) BOOL hasAnyScreen;
@property(nonatomic, assign) BOOL hasSplitScreens;
@property(nonatomic, copy, nullable) NSString* cutoutPath;
@property(nonatomic, assign) BOOL translucent;
@end
@implementation DMSkinRepresentation
@end

#pragma mark - JSON / File / Geometry Helpers

static NSString* DMSkinResolveSkinsDir(NSString* _Nullable skinsDir) {
    if (skinsDir.length > 0) return skinsDir;
    NSString* docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject
                         ?: NSTemporaryDirectory();
    return [[docs stringByAppendingPathComponent:@"Libretro"] stringByAppendingPathComponent:@"Skins"];
}

static NSString* DMSkinResolveFrontendDir(NSString* _Nullable frontendDir) {
    if (frontendDir.length > 0) return frontendDir;
    NSString* docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject
                         ?: NSTemporaryDirectory();
    return [[[docs stringByAppendingPathComponent:@"Libretro"]
        stringByAppendingPathComponent:@"Config"]
        stringByAppendingPathComponent:@"Frontend"];
}

static NSData* DMSkinExtractAlphaMap(NSString* path, CGSize* outSize) {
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

static BOOL DMSkinNumber(id value, CGFloat* out) {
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

static BOOL DMSkinSize(id value, CGSize* out) {
    if (![value isKindOfClass:NSDictionary.class]) return NO;
    CGFloat w = 0, h = 0;
    if (!DMSkinNumber(value[@"width"], &w) && !DMSkinNumber(value[@"w"], &w)) return NO;
    if (!DMSkinNumber(value[@"height"], &h) && !DMSkinNumber(value[@"h"], &h)) return NO;
    if (!(w > 0) || !(h > 0)) return NO;
    *out = CGSizeMake(w, h);
    return YES;
}

static BOOL DMSkinRect(id value, CGRect* out) {
    if (![value isKindOfClass:NSDictionary.class]) return NO;
    CGFloat x = 0, y = 0;
    CGSize sz;
    if (!DMSkinNumber(value[@"x"], &x) || !DMSkinNumber(value[@"y"], &y) || !DMSkinSize(value, &sz)) return NO;
    *out = CGRectMake(x, y, sz.width, sz.height);
    return YES;
}

static UIEdgeInsets DMSkinEdges(id value, UIEdgeInsets fallback) {
    if (![value isKindOfClass:NSDictionary.class]) return fallback;
    UIEdgeInsets e = fallback;
    CGFloat s = 0;
    if (DMSkinNumber(value[@"top"], &s) && s >= 0) e.top = s;
    if (DMSkinNumber(value[@"left"], &s) && s >= 0) e.left = s;
    if (DMSkinNumber(value[@"bottom"], &s) && s >= 0) e.bottom = s;
    if (DMSkinNumber(value[@"right"], &s) && s >= 0) e.right = s;
    return e;
}

static NSString* DMSkinSafeFile(NSString* root, id name) {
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

static NSString* DMSkinBackgroundAsset(NSString* root, id assets) {
    if ([assets isKindOfClass:NSString.class]) return DMSkinSafeFile(root, assets);
    if (![assets isKindOfClass:NSDictionary.class]) return nil;
    for (NSString* key in @[ @"resizable", @"large", @"medium", @"small", @"normal" ]) {
        NSString* p = DMSkinSafeFile(root, assets[key]);
        if (p != nil) return p;
    }
    return nil;
}

static NSDictionary* DMSkinReadJSON(NSString* path) {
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

static BOOL DMSkinIsInstalledId(id value) {
    if (![value isKindOfClass:NSString.class]) return NO;
    NSString* ident = (NSString*)value;
    if (ident.length == 0 || ident.length > 128 || [ident isEqualToString:@"default"]) return NO;
    NSCharacterSet* allowed = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz0123456789-"];
    return [ident rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound;
}

static NSString* DMSkinAlternateGameKey(NSString* gameKey) {
    if ([gameKey hasPrefix:@"nds/"]) {
        return [@"ds/" stringByAppendingString:[gameKey substringFromIndex:4]];
    }
    if ([gameKey hasPrefix:@"ds/"]) {
        return [@"nds/" stringByAppendingString:[gameKey substringFromIndex:3]];
    }
    return nil;
}

static id DMSkinScopedValue(NSDictionary* doc, NSString* gameKey, NSString* settingKey) {
    NSDictionary* games = [doc[@"games"] isKindOfClass:NSDictionary.class] ? doc[@"games"] : nil;
    if (gameKey.length > 0 && games != nil) {
        NSDictionary* scope = [games[gameKey] isKindOfClass:NSDictionary.class] ? games[gameKey] : nil;
        if (scope[settingKey] != nil) return scope[settingKey];
        NSString* alt = DMSkinAlternateGameKey(gameKey);
        if (alt.length > 0) {
            NSDictionary* altScope = [games[alt] isKindOfClass:NSDictionary.class] ? games[alt] : nil;
            if (altScope[settingKey] != nil) return altScope[settingKey];
        }
    }
    NSDictionary* console = [doc[@"console"] isKindOfClass:NSDictionary.class] ? doc[@"console"] : nil;
    return console[settingKey];
}

static NSDictionary* DMSkinPickLayout(NSDictionary* info, NSString* orientation) {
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

static CGFloat DMSkinOverlapRatio(CGRect a, CGRect b) {
    const CGRect inter = CGRectIntersection(a, b);
    if (CGRectIsNull(inter) || CGRectIsEmpty(inter)) return 0.0;
    const CGFloat bArea = b.size.width * b.size.height;
    if (!(bArea > 0.0)) return 0.0;
    return (inter.size.width * inter.size.height) / bArea;
}

static DMSkinRepresentation* DMSkinParseLayout(NSDictionary* layout,
                                               NSString* root,
                                               NSString* skinId,
                                               NSString* skinName,
                                               BOOL portrait) {
    CGSize mapping;
    if (!DMSkinSize(layout[@"mappingSize"], &mapping)) return nil;
    const UIEdgeInsets defaultEdges = DMSkinEdges(layout[@"extendedEdges"], UIEdgeInsetsZero);
    NSArray* rawItems = [layout[@"items"] isKindOfClass:NSArray.class] ? layout[@"items"] : @[];
    NSMutableArray<DMSkinItem*>* items = [NSMutableArray array];
    NSUInteger usable = 0;

    for (id rawObj in rawItems) {
        if (![rawObj isKindOfClass:NSDictionary.class]) continue;
        NSDictionary* obj = (NSDictionary*)rawObj;
        CGRect frame;
        if (!DMSkinRect(obj[@"frame"], &frame)) continue;

        DMSkinItem* item = [DMSkinItem new];
        item.frame = frame;
        const UIEdgeInsets e = DMSkinEdges(obj[@"extendedEdges"], defaultEdges);
        item.hitFrame = CGRectMake(frame.origin.x - e.left, frame.origin.y - e.top,
                                   frame.size.width + e.left + e.right,
                                   frame.size.height + e.top + e.bottom);
        item.inputs = @[];
        item.directions = @{};

        id inputs = obj[@"inputs"];
        if ([inputs isKindOfClass:NSDictionary.class]) {
            NSDictionary* dict = (NSDictionary*)inputs;
            if (dict[@"x"] != nil && dict[@"y"] != nil) {
                item.kind = DMSkinItemKindTouchScreen;
                item.inputs = @[ @"touchScreen" ];
                usable++;
            } else {
                NSMutableDictionary<NSString*, NSString*>* dirs = [NSMutableDictionary dictionary];
                BOOL allStick = YES;
                for (NSString* d in DMSkinDirections()) {
                    NSString* lower = d.lowercaseString;
                    NSString* canonical = DMSkinCanonicalInput(dict[lower]);
                    if (canonical == nil) continue;
                    dirs[lower] = canonical;
                    NSString* sDir = nil;
                    if (!DMSkinIsStickCanonical(canonical, &sDir) || ![sDir isEqualToString:lower]) {
                        allStick = NO;
                    }
                }
                item.directions = dirs;
                NSDictionary* ts = [obj[@"thumbstick"] isKindOfClass:NSDictionary.class] ? obj[@"thumbstick"] : nil;
                CGSize knob;
                if (ts != nil && DMSkinSize(ts, &knob)) {
                    item.knobPath = DMSkinSafeFile(root, ts[@"name"]);
                    item.knobSize = knob;
                    item.kind = DMSkinItemKindStick;
                } else {
                    item.kind = (allStick && dirs.count > 0) ? DMSkinItemKindStick : DMSkinItemKindDPad;
                }
                if (dirs.count > 0) usable++;
            }
        } else if ([inputs isKindOfClass:NSArray.class]) {
            NSMutableArray<NSString*>* list = [NSMutableArray array];
            BOOL isTouchScreen = NO;
            for (id raw in (NSArray*)inputs) {
                if ([raw isKindOfClass:NSString.class] &&
                    [[(NSString*)raw lowercaseString] isEqualToString:@"touchscreen"]) {
                    isTouchScreen = YES;
                    continue;
                }
                NSString* canonical = DMSkinCanonicalInput(raw);
                if (canonical != nil && ![list containsObject:canonical]) [list addObject:canonical];
            }
            if (isTouchScreen && list.count == 0) {
                item.kind = DMSkinItemKindTouchScreen;
                item.inputs = @[ @"touchScreen" ];
                usable++;
            } else {
                item.kind = DMSkinItemKindButtons;
                item.inputs = list;
                if (list.count > 0) usable++;
            }
        } else if ([inputs isKindOfClass:NSString.class]) {
            if ([[(NSString*)inputs lowercaseString] isEqualToString:@"touchscreen"]) {
                item.kind = DMSkinItemKindTouchScreen;
                item.inputs = @[ @"touchScreen" ];
                usable++;
            } else {
                NSString* canonical = DMSkinCanonicalInput(inputs);
                if (canonical != nil) {
                    item.kind = DMSkinItemKindButtons;
                    item.inputs = @[ canonical ];
                    usable++;
                }
            }
        }

        id asset = obj[@"asset"];
        if ([asset isKindOfClass:NSString.class]) {
            item.assetPath = DMSkinSafeFile(root, asset);
        } else if ([asset isKindOfClass:NSDictionary.class]) {
            item.assetPath = DMSkinSafeFile(root, asset[@"normal"]);
            item.pressedAssetPath = DMSkinSafeFile(root, asset[@"pressed"]);
        }
        if (item.kind != DMSkinItemKindTouchScreen) {
            CGSize alphaSize = CGSizeZero;
            item.alphaMap = DMSkinExtractAlphaMap(item.assetPath, &alphaSize);
            item.alphaSize = alphaSize;
        }

        if (item.inputs.count == 0 && item.directions.count == 0 && item.assetPath == nil) continue;
        [items addObject:item];
    }
    if (usable == 0) return nil;

    // Parse dual Nintendo DS screens (Delta: 256x384 inputFrame, top=0..192, bottom=192..384)
    NSMutableArray<DMSkinScreen*>* screens = [NSMutableArray array];
    NSString* cutoutPath = nil;
    CGRect legacyScreen;
    if (DMSkinRect(layout[@"gameScreenFrame"], &legacyScreen)) {
        DMSkinScreen* s = [DMSkinScreen new];
        s.role = DMSkinScreenRoleCombined;
        s.outputFrame = legacyScreen;
        [screens addObject:s];
    } else if ([layout[@"screens"] isKindOfClass:NSArray.class]) {
        for (id entry in (NSArray*)layout[@"screens"]) {
            if (![entry isKindOfClass:NSDictionary.class]) continue;
            NSDictionary* sd = (NSDictionary*)entry;
            CGRect outF;
            if (!DMSkinRect(sd[@"outputFrame"], &outF)) continue;
            DMSkinScreen* s = [DMSkinScreen new];
            s.outputFrame = outF;
            s.appPlacement = [sd[@"placement"] isEqual:@"app"];
            CGRect inF;
            if (DMSkinRect(sd[@"inputFrame"], &inF)) {
                s.hasInputFrame = YES;
                s.inputFrame = inF;
                if (inF.origin.y + inF.size.height <= 194.0) {
                    s.role = DMSkinScreenRoleTop;
                } else if (inF.origin.y >= 190.0) {
                    s.role = DMSkinScreenRoleBottom;
                } else {
                    s.role = DMSkinScreenRoleCombined;
                }
            } else {
                s.role = DMSkinScreenRoleCombined;
            }
            NSString* cut = DMSkinSafeFile(root, sd[@"screenCutout"]);
            if (cut && !cutoutPath) cutoutPath = cut;
            s.cutoutPath = cut;
            [screens addObject:s];
        }
        // Fallback role assignment when 2 screens lack explicit inputFrame:
        // prefer touchScreen overlap for Bottom, else [0]=Top and [1]=Bottom.
        if (screens.count >= 2) {
            BOOL anySplit = NO;
            for (DMSkinScreen* s in screens) {
                if (s.role != DMSkinScreenRoleCombined) { anySplit = YES; break; }
            }
            if (!anySplit) {
                NSInteger botIdx = -1;
                CGFloat bestCov = 0.0;
                for (NSUInteger i = 0; i < screens.count; ++i) {
                    if (screens[i].appPlacement) continue;
                    for (DMSkinItem* it in items) {
                        if (it.kind != DMSkinItemKindTouchScreen) continue;
                        const CGFloat cov = DMSkinOverlapRatio(it.frame, screens[i].outputFrame);
                        if (cov >= 0.45 && cov > bestCov) {
                            bestCov = cov;
                            botIdx = (NSInteger)i;
                        }
                    }
                }
                if (botIdx < 0) botIdx = 1;
                for (NSUInteger i = 0; i < screens.count; ++i) {
                    screens[i].role = ((NSInteger)i == botIdx) ? DMSkinScreenRoleBottom : DMSkinScreenRoleTop;
                }
            }
        }
    }

    BOOL hasSplit = NO;
    for (DMSkinScreen* s in screens) {
        if (s.role == DMSkinScreenRoleTop || s.role == DMSkinScreenRoleBottom) {
            hasSplit = YES;
            break;
        }
    }

    DMSkinRepresentation* rep = [DMSkinRepresentation new];
    rep.skinId = skinId ?: @"";
    rep.skinName = skinName ?: @"";
    rep.portrait = portrait;
    rep.mappingSize = mapping;
    rep.items = items;
    rep.screens = screens;
    rep.hasAnyScreen = (screens.count > 0);
    rep.hasSplitScreens = hasSplit;
    rep.cutoutPath = cutoutPath;
    rep.backgroundPath = DMSkinBackgroundAsset(root, layout[@"assets"]);
    rep.translucent = [layout[@"translucent"] isKindOfClass:NSNumber.class] && [layout[@"translucent"] boolValue];
    return rep;
}

#pragma mark - Image Rendering & Layout Math

static UIImage* DMSkinRenderPDF(NSString* path, CGSize points) {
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

static NSCache<NSString*, UIImage*>* DMSkinImageCache(void) {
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

static UIImage* DMSkinLoadImage(NSString* path, CGSize points) {
    if (path == nil || !(points.width >= 1) || !(points.height >= 1) ||
        points.width > 4096 || points.height > 4096) return nil;
    NSCache<NSString*, UIImage*>* cache = DMSkinImageCache();
    const BOOL isPdf = [path.pathExtension.lowercaseString isEqualToString:@"pdf"];
    NSString* key = isPdf ? [NSString stringWithFormat:@"%@|%.0fx%.0f", path, points.width, points.height] : path;
    UIImage* img = [cache objectForKey:key];
    if (img == nil) {
        img = isPdf ? DMSkinRenderPDF(path, points) : [UIImage imageWithContentsOfFile:path];
        if (img != nil) [cache setObject:img forKey:key];
    }
    return img;
}

static CGRect DMSkinScaleRect(CGRect r, CGSize mapping, CGRect skinRect) {
    const CGFloat sx = skinRect.size.width / mapping.width;
    const CGFloat sy = skinRect.size.height / mapping.height;
    return CGRectMake(skinRect.origin.x + r.origin.x * sx,
                      skinRect.origin.y + r.origin.y * sy,
                      r.size.width * sx, r.size.height * sy);
}

static CGRect DMSkinAspectFit(CGRect bounds, CGFloat aspect) {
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

#pragma mark - Overlay Implementation

@interface DMSkinTrack : NSObject
@property(nonatomic, assign) NSInteger itemIndex;
@property(nonatomic, assign) BOOL isStylus;
@property(nonatomic, assign) CGRect stylusRect;
@property(nonatomic, assign) CGPoint location;
@end
@implementation DMSkinTrack
@end

@implementation DesmumeMetalSkinOverlay {
    NSString* _skinsDir;
    NSString* _frontendDir;
    NSString* _gameKey;
    NSString* _selectedPortraitSkinId;
    NSString* _selectedLandscapeSkinId;
    DMSkinRepresentation* _portrait;
    DMSkinRepresentation* _landscape;
    DMSkinRepresentation* _current;
    CGFloat _userOpacity;
    BOOL _hasUserOpacity;
    CGSize _laidOutSize;
    UIEdgeInsets _laidOutInsets;
    CGRect _skinRect;
    CGRect _topScreenFrame;
    CGRect _bottomScreenFrame;
    CGRect _combinedScreenFrame;
    UIImageView* _background;
    CAShapeLayer* _backgroundMask;
    CALayer* _cutoutMask;
    NSString* _cutoutPath;
    UIImage* _cutoutImage;
    NSMutableArray<UIImageView*>* _itemViews;
    NSMutableArray<UIImageView*>* _knobViews;
    NSMutableDictionary<NSNumber*, UIImageView*>* _armViews;
    NSMapTable<UITouch*, DMSkinTrack*>* _tracks;
    NSSet<NSString*>* _pressedCanonical;
    NSSet<NSNumber*>* _pressedItems;
    NSDictionary<NSNumber*, NSSet<NSString*>*>* _pressedArms;
    uint32_t _lastButtonMask;
    CGPoint _lastStick;
    BOOL _lastStylusPressed;
    uint16_t _lastStylusX;
    uint16_t _lastStylusY;
}

+ (NSArray<NSDictionary<NSString*, id>*>*)installedNdsSkinsInDir:(NSString*)skinsDir {
    NSString* rootDir = DMSkinResolveSkinsDir(skinsDir);
    NSArray<NSString*>* entries = [NSFileManager.defaultManager contentsOfDirectoryAtPath:rootDir error:nil];
    NSMutableArray<NSDictionary<NSString*, id>*>* list = [NSMutableArray array];
    for (NSString* ident in entries) {
        if (!DMSkinIsInstalledId(ident)) continue;
        NSString* dir = [rootDir stringByAppendingPathComponent:ident];
        NSDictionary* info = DMSkinReadJSON([dir stringByAppendingPathComponent:@"info.json"]);
        if (!info) continue;
        BOOL isNds = DMSkinIsNintendoDSGameType(info[@"gameTypeIdentifier"]);
        if (!isNds) {
            NSDictionary* meta = DMSkinReadJSON([dir stringByAppendingPathComponent:@"neostation-skin.json"]);
            NSArray* consoles = [meta[@"consoles"] isKindOfClass:NSArray.class] ? meta[@"consoles"] : nil;
            if ([consoles containsObject:@"nds"] || [consoles containsObject:@"ds"]) {
                isNds = YES;
            }
        }
        if (!isNds) continue;
        const BOOL hasP = (DMSkinPickLayout(info, @"portrait") != nil);
        const BOOL hasL = (DMSkinPickLayout(info, @"landscape") != nil);
        if (!hasP && !hasL) continue;
        NSString* name = ([info[@"name"] isKindOfClass:NSString.class] && [(NSString*)info[@"name"] length] > 0)
                             ? (NSString*)info[@"name"]
                             : ident;
        NSString* author = [info[@"author"] isKindOfClass:NSString.class] ? info[@"author"] : @"";
        [list addObject:@{
            @"id": ident,
            @"name": name,
            @"author": author,
            @"portrait": @(hasP),
            @"landscape": @(hasL),
        }];
    }
    [list sortUsingComparator:^NSComparisonResult(NSDictionary* a, NSDictionary* b) {
        return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
    }];
    return list;
}

- (instancetype)initWithSkinsDir:(NSString*)skinsDir
                     frontendDir:(NSString*)frontendDir
                         gameKey:(NSString*)gameKey {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;

    _skinsDir = [DMSkinResolveSkinsDir(skinsDir) copy];
    _frontendDir = [DMSkinResolveFrontendDir(frontendDir) copy];
    _gameKey = [gameKey copy] ?: @"";
    _selectedPortraitSkinId = @"default";
    _selectedLandscapeSkinId = @"default";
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
    _combinedScreenFrame = CGRectNull;
    _userOpacity = 1.0;

    self.backgroundColor = UIColor.clearColor;
    self.multipleTouchEnabled = YES;
    self.accessibilityIdentifier = @"desmume_metal.skin.overlay";

    _background = [UIImageView new];
    _background.contentMode = UIViewContentModeScaleToFill;
    _backgroundMask = [CAShapeLayer layer];
    _backgroundMask.fillRule = kCAFillRuleEvenOdd;
    _cutoutMask = [CALayer layer];
    _cutoutMask.contentsGravity = kCAGravityResize;
    [self addSubview:_background];

    [self reloadSelection];
    return self;
}

- (NSString*)frontendConfigPath {
    NSString* ndsPath = [_frontendDir stringByAppendingPathComponent:@"nds.json"];
    if ([NSFileManager.defaultManager isReadableFileAtPath:ndsPath]) return ndsPath;
    NSString* dsPath = [_frontendDir stringByAppendingPathComponent:@"ds.json"];
    if ([NSFileManager.defaultManager isReadableFileAtPath:dsPath]) return dsPath;
    return ndsPath;
}

- (void)reloadSelection {
    [self releaseAllInputs];
    _portrait = nil;
    _landscape = nil;
    _selectedPortraitSkinId = @"default";
    _selectedLandscapeSkinId = @"default";
    _hasUserOpacity = NO;
    _userOpacity = 1.0;

    NSDictionary* selection = DMSkinReadJSON([self frontendConfigPath]);
    if (selection != nil) {
        id opVal = DMSkinScopedValue(selection, _gameKey, @"controls.opacity");
        CGFloat op = 1.0;
        if (DMSkinNumber(opVal, &op)) {
            _hasUserOpacity = YES;
            _userOpacity = MIN(MAX(op, 0.15), 1.0);
        }
        for (NSString* orientation in @[ @"portrait", @"landscape" ]) {
            id sel = DMSkinScopedValue(selection, _gameKey, [@"skin." stringByAppendingString:orientation]);
            if (!DMSkinIsInstalledId(sel)) continue;
            NSString* ident = (NSString*)sel;
            NSString* root = [_skinsDir stringByAppendingPathComponent:ident];
            NSDictionary* info = DMSkinReadJSON([root stringByAppendingPathComponent:@"info.json"]);
            if (info == nil) continue;
            BOOL isNds = DMSkinIsNintendoDSGameType(info[@"gameTypeIdentifier"]);
            if (!isNds) {
                NSDictionary* meta = DMSkinReadJSON([root stringByAppendingPathComponent:@"neostation-skin.json"]);
                NSArray* consoles = [meta[@"consoles"] isKindOfClass:NSArray.class] ? meta[@"consoles"] : nil;
                isNds = ([consoles containsObject:@"nds"] || [consoles containsObject:@"ds"]);
            }
            if (!isNds) continue;
            NSDictionary* layout = DMSkinPickLayout(info, orientation);
            NSString* name = [info[@"name"] isKindOfClass:NSString.class] ? info[@"name"] : ident;
            DMSkinRepresentation* rep =
                (layout != nil) ? DMSkinParseLayout(layout, root, ident, name, [orientation isEqualToString:@"portrait"]) : nil;
            if (rep == nil) continue;
            if ([orientation isEqualToString:@"portrait"]) {
                _portrait = rep;
                _selectedPortraitSkinId = [ident copy];
            } else {
                _landscape = rep;
                _selectedLandscapeSkinId = [ident copy];
            }
        }
    }

    _laidOutSize = CGSizeZero;
    _current = nil;
    [self setNeedsLayout];
    [self layoutIfNeeded];
}

- (BOOL)writeFrontendSettingKey:(NSString*)key value:(id)value forThisGameOnly:(BOOL)gameOnly {
    if (key.length == 0 || value == nil) return NO;
    NSString* path = [_frontendDir stringByAppendingPathComponent:@"nds.json"];
    NSDictionary* existing = DMSkinReadJSON([self frontendConfigPath]) ?: @{};
    NSMutableDictionary* doc = [existing mutableCopy];
    if (doc[@"version"] == nil) doc[@"version"] = @1;
    NSMutableDictionary* console =
        [doc[@"console"] isKindOfClass:NSDictionary.class] ? [doc[@"console"] mutableCopy] : [NSMutableDictionary dictionary];
    NSMutableDictionary* games =
        [doc[@"games"] isKindOfClass:NSDictionary.class] ? [doc[@"games"] mutableCopy] : [NSMutableDictionary dictionary];

    NSString* altGameKey = DMSkinAlternateGameKey(_gameKey);
    if (gameOnly && _gameKey.length > 0) {
        NSMutableDictionary* g =
            [games[_gameKey] isKindOfClass:NSDictionary.class] ? [games[_gameKey] mutableCopy] : [NSMutableDictionary dictionary];
        g[key] = value;
        games[_gameKey] = g;
        // Keep any existing ds/ <-> nds/ alias entry synchronized so Flutter/Libretro reads match.
        if (altGameKey.length > 0 && [games[altGameKey] isKindOfClass:NSDictionary.class]) {
            NSMutableDictionary* gAlt = [games[altGameKey] mutableCopy];
            gAlt[key] = value;
            games[altGameKey] = gAlt;
        }
    } else {
        console[key] = value;
        // Clear any per-game override for this key (both nds/ and ds/ prefixes) so the console choice applies immediately.
        for (NSString* gKey in @[_gameKey ?: @"", altGameKey ?: @""]) {
            if (gKey.length > 0 && [games[gKey] isKindOfClass:NSDictionary.class]) {
                NSMutableDictionary* g = [games[gKey] mutableCopy];
                [g removeObjectForKey:key];
                games[gKey] = g;
            }
        }
    }
    doc[@"console"] = console;
    doc[@"games"] = games;

    NSData* data = [NSJSONSerialization dataWithJSONObject:doc options:NSJSONWritingPrettyPrinted error:nil];
    if (!data) return NO;
    [NSFileManager.defaultManager createDirectoryAtPath:_frontendDir
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
    return [data writeToFile:path atomically:YES];
}

- (BOOL)selectSkinId:(NSString*)skinId
      forOrientation:(NSString*)orientation
     forThisGameOnly:(BOOL)gameOnly {
    if (![@[ @"portrait", @"landscape" ] containsObject:orientation]) return NO;
    NSString* cleanId = DMSkinIsInstalledId(skinId) ? skinId : @"default";
    const BOOL ok = [self writeFrontendSettingKey:[@"skin." stringByAppendingString:orientation]
                                            value:cleanId
                                  forThisGameOnly:gameOnly];
    [self reloadSelection];
    return ok;
}

- (BOOL)setUserOpacity:(CGFloat)opacity forThisGameOnly:(BOOL)gameOnly {
    const CGFloat clamped = MIN(MAX(opacity, 0.15), 1.0);
    const double rounded = std::round(clamped * 20.0) / 20.0;
    const BOOL ok = [self writeFrontendSettingKey:@"controls.opacity"
                                            value:@(rounded)
                                  forThisGameOnly:gameOnly];
    [self reloadSelection];
    return ok;
}

- (BOOL)hasSkin { return _portrait != nil || _landscape != nil; }
- (BOOL)portraitAvailable { return _portrait != nil; }
- (BOOL)landscapeAvailable { return _landscape != nil; }
- (NSString*)selectedPortraitSkinId { return _selectedPortraitSkinId ?: @"default"; }
- (NSString*)selectedLandscapeSkinId { return _selectedLandscapeSkinId ?: @"default"; }
- (CGFloat)currentOpacity { return [self effectiveOpacity]; }
- (BOOL)hasSplitScreens { return self.layoutActive && _current != nil && _current.hasSplitScreens; }
- (CGRect)topScreenFrame { return _topScreenFrame; }
- (CGRect)bottomScreenFrame { return _bottomScreenFrame; }
- (CGRect)combinedScreenFrame { return _combinedScreenFrame; }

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
    for (DMSkinItem* item in _current.items) {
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
    for (DMSkinItem* item in _current.items) {
        UIImageView* iv = [UIImageView new];
        iv.contentMode = UIViewContentModeScaleToFill;
        iv.alpha = opacity;
        iv.hidden = (item.assetPath == nil);
        [self addSubview:iv];
        [_itemViews addObject:iv];

        UIImageView* knob = [UIImageView new];
        knob.contentMode = UIViewContentModeScaleToFill;
        knob.alpha = opacity;
        knob.hidden = (item.kind != DMSkinItemKindStick || item.knobPath == nil);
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
    DMSkinRepresentation* rep = (bounds.size.height > bounds.size.width) ? _portrait : _landscape;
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
        _combinedScreenFrame = CGRectNull;
        _background.hidden = YES;
        if (self.onLayoutChanged) self.onLayoutChanged();
        return;
    }

    const CGSize mapping = _current.mappingSize;
    const CGFloat w = bounds.size.width, h = bounds.size.height;
    const CGFloat pinnedH = w * mapping.height / mapping.width;
    CGRect gameArea = bounds;
    if (_current.portrait && !_current.hasAnyScreen && pinnedH <= h) {
        _skinRect = CGRectMake(0, h - pinnedH, w, pinnedH);
        const CGFloat top = MIN(insets.top, _skinRect.origin.y);
        gameArea = CGRectMake(0, top, w, MAX(_skinRect.origin.y - top, 1.0));
    } else {
        _skinRect = DMSkinAspectFit(bounds, mapping.width / mapping.height);
    }

    _topScreenFrame = CGRectNull;
    _bottomScreenFrame = CGRectNull;
    _combinedScreenFrame = CGRectNull;

    NSMutableArray<NSValue*>* holeRects = [NSMutableArray array];
    if (_current.hasAnyScreen) {
        for (DMSkinScreen* sc in _current.screens) {
            CGRect r;
            if (sc.appPlacement) {
                r = CGRectMake(gameArea.origin.x + sc.outputFrame.origin.x * gameArea.size.width,
                               gameArea.origin.y + sc.outputFrame.origin.y * gameArea.size.height,
                               sc.outputFrame.size.width * gameArea.size.width,
                               sc.outputFrame.size.height * gameArea.size.height);
            } else {
                r = DMSkinScaleRect(sc.outputFrame, mapping, _skinRect);
            }
            if (r.size.width < 1.0 || r.size.height < 1.0) continue;
            [holeRects addObject:[NSValue valueWithCGRect:r]];
            if (sc.role == DMSkinScreenRoleTop && CGRectIsNull(_topScreenFrame)) {
                _topScreenFrame = r;
            } else if (sc.role == DMSkinScreenRoleBottom && CGRectIsNull(_bottomScreenFrame)) {
                _bottomScreenFrame = r;
            } else if (sc.role == DMSkinScreenRoleCombined && CGRectIsNull(_combinedScreenFrame)) {
                _combinedScreenFrame = r;
            }
        }
    } else {
        _combinedScreenFrame = gameArea;
    }

    _background.hidden = (_current.backgroundPath == nil);
    _background.frame = _skinRect;
    _background.image = DMSkinLoadImage(_current.backgroundPath, _skinRect.size);

    UIImage* cutout = _current.hasAnyScreen ? [self screenCutoutImage] : nil;
    if (cutout != nil) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _cutoutMask.frame = _background.bounds;
        _cutoutMask.contents = (__bridge id)cutout.CGImage;
        [CATransaction commit];
        _background.layer.mask = _cutoutMask;
    } else if (holeRects.count > 0) {
        UIBezierPath* path = [UIBezierPath bezierPathWithRect:_background.bounds];
        for (NSValue* val in holeRects) {
            CGRect localHole = [self convertRect:val.CGRectValue toView:_background];
            [path appendPath:[UIBezierPath bezierPathWithRect:localHole]];
        }
        _backgroundMask.frame = _background.bounds;
        _backgroundMask.path = path.CGPath;
        _background.layer.mask = _backgroundMask;
    } else {
        _background.layer.mask = nil;
    }

    [_current.items enumerateObjectsUsingBlock:^(DMSkinItem* item, NSUInteger idx, __unused BOOL* stop) {
        UIImageView* iv = self->_itemViews[idx];
        iv.frame = DMSkinScaleRect(item.frame, mapping, self->_skinRect);
        iv.image = DMSkinLoadImage(item.assetPath, iv.frame.size);
        iv.highlightedImage = DMSkinLoadImage(item.pressedAssetPath, iv.frame.size);
    }];
    [self refreshPressedViews];
    if (self.onLayoutChanged) self.onLayoutChanged();
}

- (CGRect)knobFrameForItem:(DMSkinItem*)item frame:(CGRect)frame vector:(CGPoint)v {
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
    [_current.items enumerateObjectsUsingBlock:^(DMSkinItem* item, NSUInteger idx, __unused BOOL* stop) {
        UIImageView* iv = self->_itemViews[idx];
        const BOOL pressed = [self->_pressedItems containsObject:@(idx)];
        iv.highlighted = pressed && iv.highlightedImage != nil;
        if (item.kind == DMSkinItemKindDPad && iv.highlightedImage != nil) {
            iv.highlighted = NO;
            [self showArms:(pressed ? self->_pressedArms[@(idx)] : nil) index:idx on:iv];
        }
        iv.alpha = (pressed && iv.highlightedImage == nil) ? opacity * 0.6 : opacity;
        UIImageView* knob = self->_knobViews[idx];
        if (knob.hidden) return;
        const CGRect f = DMSkinScaleRect(item.frame, mapping, self->_skinRect);
        knob.frame = [self knobFrameForItem:item frame:f vector:self->_lastStick];
        if (knob.image == nil || !CGSizeEqualToSize(knob.image.size, knob.frame.size)) {
            knob.image = DMSkinLoadImage(item.knobPath, knob.frame.size);
        }
    }];
}

#pragma mark - Touch Hit Testing & Stylus Routing

static BOOL DMSkinAlphaOpaqueAt(DMSkinItem* item, CGPoint local) {
    if (item.alphaMap == nil || item.alphaSize.width <= 0 || item.alphaSize.height <= 0) return YES;
    const long aw = (long)item.alphaSize.width, ah = (long)item.alphaSize.height;
    long u = (long)((local.x - item.frame.origin.x) / item.frame.size.width * (double)aw);
    long v = (long)((local.y - item.frame.origin.y) / item.frame.size.height * (double)ah);
    if (u < 0) u = 0; else if (u >= aw) u = aw - 1;
    if (v < 0) v = 0; else if (v >= ah) v = ah - 1;
    const uint8_t* bytes = (const uint8_t*)item.alphaMap.bytes;
    return bytes[v * aw + u] >= 128;
}

- (NSInteger)buttonItemAtPoint:(CGPoint)point {
    if (_current == nil || CGRectIsNull(_skinRect)) return -1;
    const CGSize mapping = _current.mappingSize;
    const CGPoint local = CGPointMake((point.x - _skinRect.origin.x) * mapping.width / _skinRect.size.width,
                                      (point.y - _skinRect.origin.y) * mapping.height / _skinRect.size.height);
    NSArray<DMSkinItem*>* items = _current.items;
    const NSInteger count = (NSInteger)items.count;
    // Pass 1: opaque button/dpad/stick sprite
    for (NSInteger i = count - 1; i >= 0; --i) {
        DMSkinItem* item = items[(NSUInteger)i];
        if (item.kind == DMSkinItemKindTouchScreen) continue;
        if (item.inputs.count == 0 && item.directions.count == 0) continue;
        if (CGRectContainsPoint(item.frame, local) && DMSkinAlphaOpaqueAt(item, local)) return i;
    }
    // Pass 2 & 3: nearest centre in frame, then nearest centre in hitFrame
    for (int pass = 0; pass < 2; ++pass) {
        NSInteger best = -1;
        double bestD2 = 0.0;
        for (NSInteger i = count - 1; i >= 0; --i) {
            DMSkinItem* item = items[(NSUInteger)i];
            if (item.kind == DMSkinItemKindTouchScreen) continue;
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

- (void)setSwapScreens:(BOOL)swapScreens {
    if (_swapScreens == swapScreens) return;
    _swapScreens = swapScreens;
    [self releaseAllInputs];
}

- (CGRect)touchScreenRectAtPoint:(CGPoint)point {
    if (_current == nil || CGRectIsNull(_skinRect)) return CGRectNull;
    if (_swapScreens && !CGRectIsNull(_topScreenFrame) &&
        _topScreenFrame.size.width > 1.0 && _topScreenFrame.size.height > 1.0) {
        return CGRectContainsPoint(_topScreenFrame, point) ? _topScreenFrame : CGRectNull;
    }
    const CGSize mapping = _current.mappingSize;
    for (DMSkinItem* item in _current.items) {
        if (item.kind != DMSkinItemKindTouchScreen) continue;
        const CGRect r = DMSkinScaleRect(item.frame, mapping, _skinRect);
        if (CGRectContainsPoint(r, point)) return r;
    }
    if (!CGRectIsNull(_bottomScreenFrame) && CGRectContainsPoint(_bottomScreenFrame, point)) {
        return _bottomScreenFrame;
    }
    return CGRectNull;
}

- (UIView*)hitTest:(CGPoint)point withEvent:(UIEvent*)event {
    (void)event;
    if (self.hidden || self.controlsHidden || !self.userInteractionEnabled ||
        self.alpha < 0.01 || _current == nil || CGRectIsNull(_skinRect)) {
        return nil;
    }
    if ([self buttonItemAtPoint:point] >= 0) return self;
    if (!CGRectIsNull([self touchScreenRectAtPoint:point])) return self;
    // If the touch lands inside a combined screen without an explicit touchScreen item,
    // pass through to the session VC so MetalPresenter maps the bottom DS screen directly.
    if (!CGRectIsNull(_combinedScreenFrame) && CGRectContainsPoint(_combinedScreenFrame, point)) {
        return nil;
    }
    return CGRectContainsPoint(_skinRect, point) ? self : nil;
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
    (void)event;
    for (UITouch* t in touches) {
        DMSkinTrack* tr = [DMSkinTrack new];
        tr.location = [t locationInView:self];
        tr.itemIndex = [self buttonItemAtPoint:tr.location];
        if (tr.itemIndex < 0) {
            const CGRect touchRect = [self touchScreenRectAtPoint:tr.location];
            if (!CGRectIsNull(touchRect)) {
                tr.isStylus = YES;
                tr.stylusRect = touchRect;
            }
        }
        [_tracks setObject:tr forKey:t];
    }
    [self updateInputs];
}

- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    for (UITouch* t in touches) {
        DMSkinTrack* tr = [_tracks objectForKey:t];
        if (tr == nil) continue;
        tr.location = [t locationInView:self];
        if (tr.isStylus) continue;
        const BOOL isStick = (tr.itemIndex >= 0 && _current != nil &&
                              tr.itemIndex < (NSInteger)_current.items.count &&
                              _current.items[(NSUInteger)tr.itemIndex].kind == DMSkinItemKindStick);
        if (!isStick) tr.itemIndex = [self buttonItemAtPoint:tr.location];
    }
    [self updateInputs];
}

- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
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
    CGPoint stickVec = CGPointZero;
    BOOL stylusPressed = NO;
    uint16_t stylusX = 0, stylusY = 0;

    const CGSize mapping = _current ? _current.mappingSize : CGSizeMake(1, 1);
    for (UITouch* t in _tracks) {
        DMSkinTrack* tr = [_tracks objectForKey:t];
        if (tr.isStylus && tr.stylusRect.size.width > 1.0 && tr.stylusRect.size.height > 1.0) {
            const CGFloat nx = std::clamp<CGFloat>((tr.location.x - tr.stylusRect.origin.x) / tr.stylusRect.size.width, 0.0, 1.0);
            const CGFloat ny = std::clamp<CGFloat>((tr.location.y - tr.stylusRect.origin.y) / tr.stylusRect.size.height, 0.0, 1.0);
            stylusX = (uint16_t)std::clamp<int>((int)std::lround(nx * 255.0), 0, 255);
            stylusY = (uint16_t)std::clamp<int>((int)std::lround(ny * 191.0), 0, 191);
            stylusPressed = YES;
            continue;
        }
        if (tr.itemIndex < 0 || _current == nil || tr.itemIndex >= (NSInteger)_current.items.count) continue;
        DMSkinItem* item = _current.items[(NSUInteger)tr.itemIndex];
        const CGRect frame = DMSkinScaleRect(item.frame, mapping, _skinRect);
        switch (item.kind) {
            case DMSkinItemKindButtons:
                [pressed addObjectsFromArray:item.inputs];
                if (item.inputs.count > 0) [pressedItems addObject:@(tr.itemIndex)];
                break;
            case DMSkinItemKindDPad: {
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
            case DMSkinItemKindStick: {
                CGFloat x = (tr.location.x - CGRectGetMidX(frame)) / MAX(frame.size.width * 0.5, 1.0);
                CGFloat y = (tr.location.y - CGRectGetMidY(frame)) / MAX(frame.size.height * 0.5, 1.0);
                const CGFloat len = std::hypot(x, y);
                if (len > 1.0) { x /= len; y /= len; }
                stickVec = CGPointMake(x, y);
                constexpr CGFloat kDead = 0.30;
                if (y < -kDead && item.directions[@"up"])    [pressed addObject:item.directions[@"up"]];
                if (y >  kDead && item.directions[@"down"])  [pressed addObject:item.directions[@"down"]];
                if (x < -kDead && item.directions[@"left"])  [pressed addObject:item.directions[@"left"]];
                if (x >  kDead && item.directions[@"right"]) [pressed addObject:item.directions[@"right"]];
                [pressedItems addObject:@(tr.itemIndex)];
                break;
            }
            case DMSkinItemKindTouchScreen:
                break;
        }
    }

    uint32_t mask = 0;
    BOOL triggerMenu = NO, triggerQuickSave = NO, triggerQuickLoad = NO, triggerFastForward = NO;
    for (NSString* canon in pressed) {
        const BOOL isNew = ![_pressedCanonical containsObject:canon];
        const uint32_t bit = DMSkinButtonMask(canon);
        if (bit != 0) {
            mask |= bit;
            continue;
        }
        if (isNew) {
            if ([canon isEqualToString:@"menu"])        triggerMenu = YES;
            if ([canon isEqualToString:@"quickSave"])   triggerQuickSave = YES;
            if ([canon isEqualToString:@"quickLoad"])   triggerQuickLoad = YES;
            if ([canon isEqualToString:@"fastForward"]) triggerFastForward = YES;
        }
    }

    _pressedCanonical = [pressed copy];
    _pressedItems = pressedItems;
    _pressedArms = pressedArms;
    _lastStick = stickVec;

    if (mask != _lastButtonMask) {
        _lastButtonMask = mask;
        if (self.onButtonMaskChanged) self.onButtonMaskChanged(mask);
    }
    if (stylusPressed != _lastStylusPressed ||
        (stylusPressed && (stylusX != _lastStylusX || stylusY != _lastStylusY))) {
        _lastStylusPressed = stylusPressed;
        _lastStylusX = stylusX;
        _lastStylusY = stylusY;
        if (self.onTouchScreenChanged) self.onTouchScreenChanged(stylusX, stylusY, stylusPressed);
    }

    [self refreshPressedViews];

    if (triggerMenu && self.onMenuAction) {
        dispatch_async(dispatch_get_main_queue(), self.onMenuAction);
    } else if (triggerQuickSave && self.onQuickSaveAction) {
        dispatch_async(dispatch_get_main_queue(), self.onQuickSaveAction);
    } else if (triggerQuickLoad && self.onQuickLoadAction) {
        dispatch_async(dispatch_get_main_queue(), self.onQuickLoadAction);
    } else if (triggerFastForward && self.onFastForwardToggleAction) {
        dispatch_async(dispatch_get_main_queue(), self.onFastForwardToggleAction);
    }
}

+ (void)clearImageCache {
    [DMSkinImageCache() removeAllObjects];
}

@end
