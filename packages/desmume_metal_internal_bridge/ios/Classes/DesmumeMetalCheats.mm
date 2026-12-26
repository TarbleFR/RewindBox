// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

#import "DesmumeMetalCheats.h"

#import <CommonCrypto/CommonDigest.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <neo_cheat_catalog/NeoUnifiedCheatBrowser.h>
#import <neo_cheat_catalog/NeoUnifiedCheatCatalog.h>
#import <neo_cheat_catalog/NeoUnifiedCheatList.h>
#import <zlib.h>

#include <atomic>
#include <cstring>

static void* const kDesmumeCheatsQueueKey = (void*)&kDesmumeCheatsQueueKey;
static constexpr NSUInteger kDesmumeMaxArBytes = 1023u;
static constexpr NSUInteger kDesmumeMaxActiveCheats = 99u;
static constexpr NSUInteger kDesmumeMaxStoredCheats = 2048u;

#pragma mark - Helpers

static NSString* DMCStr(id value) {
    return [value isKindOfClass:NSString.class] ? (NSString*)value : @"";
}

static NSArray* DMCArr(id value) {
    return [value isKindOfClass:NSArray.class] ? (NSArray*)value : @[];
}

static BOOL DMCIsFrench(NSString* localeTag) {
    NSString* lower = (localeTag.length > 0 ? localeTag : @"en").lowercaseString;
    return [lower hasPrefix:@"fr"];
}

static NSString* DMCLoc(NSString* localeTag, NSString* fr, NSString* en) {
    return DMCIsFrench(localeTag) ? fr : en;
}

static NSString* DMCHex(const unsigned char* bytes, NSUInteger len) {
    NSMutableString* out = [NSMutableString stringWithCapacity:len * 2u];
    for (NSUInteger i = 0; i < len; ++i) {
        [out appendFormat:@"%02x", bytes[i]];
    }
    return out;
}

static NSString* DMCSha256Data(NSData* data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    return DMCHex(digest, sizeof(digest));
}

static NSString* DMCSha256String(NSString* text) {
    NSData* data = [text dataUsingEncoding:NSUTF8StringEncoding] ?: NSData.data;
    return DMCSha256Data(data);
}

static BOOL DMCMatches(NSString* text, NSString* pattern) {
    if (text.length == 0) return NO;
    return [text rangeOfString:pattern options:NSRegularExpressionSearch].location != NSNotFound;
}

static BOOL DMCSameFileAttrs(NSDictionary* a, NSDictionary* b) {
    return a && b &&
           [a[NSFileType] isEqual:b[NSFileType]] &&
           [a fileSize] == [b fileSize] &&
           [a[NSFileModificationDate] isEqual:b[NSFileModificationDate]] &&
           [a[NSFileSystemFileNumber] isEqual:b[NSFileSystemFileNumber]];
}

static NSString* DMCSanitizeFilename(NSString* stem) {
    if (stem.length == 0) return @"nds_game";
    NSCharacterSet* illegal = [NSCharacterSet characterSetWithCharactersInString:@"/\\:?%*|\"<>"];
    NSArray<NSString*>* parts = [stem componentsSeparatedByCharactersInSet:illegal];
    NSString* joined = [parts componentsJoinedByString:@"_"];
    if (joined.length == 0) return @"nds_game";
    if (joined.length > 180) joined = [joined substringToIndex:180];
    return joined;
}

static NSString* DMCDefaultCheatsDir(void) {
    NSString* docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject
                         ?: NSTemporaryDirectory();
    return [[docs stringByAppendingPathComponent:@"Libretro"] stringByAppendingPathComponent:@"Cheats"];
}

/// Locates the uncompressed `.nds` image for hashing and NDS header inspection.
/// When launched from a `.zip`, DesmumeMetalCore::create() extracts the inner
/// ROM into `<cacheDir>/Extracted/` before boot.
static NSString* DMCResolveRomPath(NSString* romPath, NSString* cacheDir) {
    if (romPath.length == 0) return @"";
    if (![romPath.pathExtension.lowercaseString isEqualToString:@"zip"]) {
        return romPath;
    }
    NSString* extractRoot = cacheDir.length > 0
        ? [cacheDir stringByAppendingPathComponent:@"Extracted"]
        : [NSTemporaryDirectory() stringByAppendingPathComponent:@"DesmumeMetalExtracted"];
    NSArray<NSString*>* entries = [NSFileManager.defaultManager contentsOfDirectoryAtPath:extractRoot error:nil];
    NSSet<NSString*>* romExts = [NSSet setWithObjects:@"nds", @"dsi", @"srl", @"ids", @"bin", nil];
    for (NSString* name in entries) {
        if ([romExts containsObject:name.pathExtension.lowercaseString]) {
            NSString* candidate = [extractRoot stringByAppendingPathComponent:name];
            if ([NSFileManager.defaultManager isReadableFileAtPath:candidate]) {
                return candidate;
            }
        }
    }
    return romPath;
}

static NSString* DMCHeaderAscii(const uint8_t* p, NSUInteger length) {
    NSUInteger count = 0;
    while (count < length && p[count] >= 0x20 && p[count] <= 0x7e) ++count;
    if (count == 0) return @"";
    NSString* s = [[NSString alloc] initWithBytes:p length:count encoding:NSASCIIStringEncoding];
    return [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] ?: @"";
}

/// Validates and normalizes a Nintendo DS Action Replay code program into
/// `XXXXXXXX YYYYYYYY+XXXXXXXX YYYYYYYY` format, bounded to <= 1023 ASCII bytes
/// so Core_AddArCheat (`char dsCode[1024]`) never truncates conditional opcodes.
static NSString* _Nullable DMCNormalizeDSActionReplayCode(NSString* rawCode) {
    if (![rawCode isKindOfClass:NSString.class]) return nil;
    NSString* upper = rawCode.uppercaseString;
    if (upper.length == 0 || upper.length > 8192 || ![upper canBeConvertedToEncoding:NSASCIIStringEncoding]) {
        return nil;
    }
    NSData* ascii = [upper dataUsingEncoding:NSASCIIStringEncoding];
    if (!ascii || std::memchr(ascii.bytes, 0, ascii.length) != nullptr) return nil;

    NSCharacterSet* sep = [NSCharacterSet characterSetWithCharactersInString:@"+ ;,\t\r\n"];
    NSMutableArray<NSString*>* words = [NSMutableArray array];
    for (NSString* tok in [upper componentsSeparatedByCharactersInSet:sep]) {
        if (tok.length > 0) [words addObject:tok];
    }
    if (words.count == 0) return nil;

    NSMutableArray<NSString*>* lines = [NSMutableArray array];
    for (NSUInteger i = 0; i < words.count; ++i) {
        NSString* w = words[i];
        NSString* pair = nil;
        if (DMCMatches(w, @"^[0-9A-F]{16}$")) {
            pair = w;
        } else if (DMCMatches(w, @"^[0-9A-F]{8}$") &&
                   i + 1 < words.count &&
                   DMCMatches(words[i + 1], @"^[0-9A-F]{8}$")) {
            pair = [w stringByAppendingString:words[++i]];
        }
        if (pair == nil) return nil;
        [lines addObject:[NSString stringWithFormat:@"%@ %@",
                          [pair substringToIndex:8],
                          [pair substringFromIndex:8]]];
    }
    if (lines.count == 0) return nil;
    NSString* program = [lines componentsJoinedByString:@"+"];
    return (program.length > 0 && program.length <= kDesmumeMaxArBytes) ? program : nil;
}

static NSArray<NSString*>* DMCExclusiveGroups(NSDictionary* record) {
    NSMutableOrderedSet<NSString*>* groups = [NSMutableOrderedSet orderedSet];
    NSString* single = DMCStr(record[@"exclusive_group"]);
    if (single.length > 0) [groups addObject:single];
    for (id g in DMCArr(record[@"exclusive_groups"])) {
        NSString* s = DMCStr(g);
        if (s.length > 0) [groups addObject:s];
    }
    return groups.array;
}

static BOOL DMCAcceptsUnifiedProgram(NSDictionary* program) {
    if (![program isKindOfClass:NSDictionary.class]) return NO;
    if (![DMCStr(program[@"status"]) isEqualToString:@"available"]) return NO;
    if (program[@"parameters"] != nil &&
        (![program[@"parameters"] isKindOfClass:NSArray.class] || [(NSArray*)program[@"parameters"] count] > 0)) {
        return NO;
    }
    if (program[@"dependencies"] != nil && ![program[@"dependencies"] isKindOfClass:NSArray.class]) {
        return NO;
    }
    id profiles = program[@"activation_profiles"];
    if (profiles != nil) {
        if (![profiles isKindOfClass:NSArray.class] || [(NSArray*)profiles count] == 0) return NO;
        BOOL hasDesmume = NO;
        for (id p in (NSArray*)profiles) {
            NSString* ps = DMCStr(p);
            if (ps.length == 0) return NO;
            if ([ps isEqualToString:@"desmume"] || [ps isEqualToString:@"desmume_metal"]) {
                hasDesmume = YES;
            }
        }
        if (!hasDesmume) return NO;
    }
    if (![DMCStr(program[@"dialect"]) isEqualToString:@"ds-actionreplay"]) return NO;
    return DMCNormalizeDSActionReplayCode(DMCStr(program[@"code"])) != nil;
}

/// Parses RetroArch/Libretro `.cht` cheat files into `{name, code}` entries.
static NSArray<NSDictionary*>* _Nullable DMCParseCHT(NSData* data) {
    if (!data || data.length == 0 || data.length > 4u * 1024u * 1024u) return nil;
    NSString* text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) return nil;
    if ([text hasPrefix:@"\uFEFF"]) text = [text substringFromIndex:1];

    NSMutableDictionary<NSString*, NSString*>* values = [NSMutableDictionary dictionary];
    for (NSString* raw in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString* line = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (line.length == 0 || [line hasPrefix:@"#"]) continue;
        NSRange eq = [line rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        NSString* key = [[line substringToIndex:eq.location]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        NSString* val = [[line substringFromIndex:eq.location + 1]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if ([val hasPrefix:@"\""]) {
            NSMutableString* decoded = [NSMutableString string];
            BOOL escaped = NO, closed = NO;
            for (NSUInteger i = 1; i < val.length; ++i) {
                unichar ch = [val characterAtIndex:i];
                if (!escaped && ch == '"') { closed = YES; break; }
                if (!escaped && ch == '\\') { escaped = YES; continue; }
                [decoded appendFormat:@"%C", ch];
                escaped = NO;
            }
            if (!closed) return nil;
            val = decoded;
        } else {
            val = [[[val componentsSeparatedByString:@"#"] firstObject]
                stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        }
        if (val.length > 65536 || values.count > 150000) return nil;
        if (values[key] != nil) return nil;
        values[key] = val;
    }

    NSString* countText = values[@"cheats"] ?: @"";
    if (!DMCMatches(countText, @"^[0-9]{1,4}$") || countText.integerValue > 4096) return nil;

    NSMutableArray<NSDictionary*>* out = [NSMutableArray array];
    for (NSInteger i = 0; i < countText.integerValue; ++i) {
        NSString* prefix = [NSString stringWithFormat:@"cheat%ld_", (long)i];
        NSString* code = values[[prefix stringByAppendingString:@"code"]] ?: @"";
        NSString* desc = values[[prefix stringByAppendingString:@"desc"]] ?: code;
        NSString* handler = values[[prefix stringByAppendingString:@"handler"]] ?: @"0";
        if (![handler isEqualToString:@"0"]) continue;
        if (code.length == 0 || desc.length == 0) continue;
        NSString* normalized = DMCNormalizeDSActionReplayCode(code);
        if (!normalized) continue;
        [out addObject:@{@"name": desc, @"code": normalized}];
    }
    return out;
}

/// Computes Nintendo DS ROM identity compatible with `NeoUnifiedCheatCatalog`:
/// `rom-full` md5/sha1/sha256/crc32 + `nds-header-gamecode` + `r4-header512-crc32-inverted` + `revision`.
static NSDictionary* _Nullable DMCComputeNdsIdentity(NSString* romPath,
                                                     NSString* romTitle,
                                                     NSString* cheatsDir) {
    NSDictionary* before = [NSFileManager.defaultManager attributesOfItemAtPath:romPath error:nil];
    if (![before[NSFileType] isEqual:NSFileTypeRegular]) return nil;

    NSString* fingerprint = [NSString stringWithFormat:@"dm1|%@|%@|%@|%@",
                             romPath,
                             before[NSFileSize],
                             @([before[NSFileModificationDate] timeIntervalSince1970]),
                             before[NSFileSystemFileNumber]];
    NSString* cacheKey = DMCSha256String(fingerprint);
    NSString* cacheFile = [[cheatsDir stringByAppendingPathComponent:@"Identity"]
        stringByAppendingPathComponent:[cacheKey stringByAppendingPathExtension:@"json"]];

    NSDictionary* cacheAttrs = [NSFileManager.defaultManager attributesOfItemAtPath:cacheFile error:nil];
    if (cacheAttrs && [cacheAttrs fileSize] <= 65536) {
        NSData* cachedData = [NSData dataWithContentsOfFile:cacheFile];
        id cachedObj = cachedData ? [NSJSONSerialization JSONObjectWithData:cachedData options:0 error:nil] : nil;
        if ([cachedObj isKindOfClass:NSDictionary.class] &&
            DMCStr(cachedObj[@"sha256"]).length == 64 &&
            [DMCStr(cachedObj[@"system"]) isEqualToString:@"nds"]) {
            NSMutableDictionary* res = [(NSDictionary*)cachedObj mutableCopy];
            if (romTitle.length > 0) res[@"title"] = romTitle;
            return res;
        }
    }

    NSInputStream* stream = [NSInputStream inputStreamWithFileAtPath:romPath];
    if (!stream) return nil;
    [stream open];

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CC_MD5_CTX md5Ctx;
    CC_MD5_Init(&md5Ctx);
#pragma clang diagnostic pop
    CC_SHA1_CTX sha1Ctx;
    CC_SHA256_CTX sha256Ctx;
    CC_SHA1_Init(&sha1Ctx);
    CC_SHA256_Init(&sha256Ctx);
    uLong crc = crc32(0L, Z_NULL, 0);

    uint8_t buf[65536];
    uint8_t header[512] = {0};
    NSUInteger headerGot = 0;
    unsigned long long total = 0;
    NSInteger got = 0;

    while ((got = [stream read:buf maxLength:sizeof(buf)]) > 0) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        CC_MD5_Update(&md5Ctx, buf, (CC_LONG)got);
#pragma clang diagnostic pop
        CC_SHA1_Update(&sha1Ctx, buf, (CC_LONG)got);
        CC_SHA256_Update(&sha256Ctx, buf, (CC_LONG)got);
        crc = crc32(crc, buf, (uInt)got);
        if (headerGot < sizeof(header)) {
            const NSUInteger take = MIN((NSUInteger)got, sizeof(header) - headerGot);
            std::memcpy(header + headerGot, buf, take);
            headerGot += take;
        }
        total += (unsigned long long)got;
    }
    const BOOL ok = (got == 0 && stream.streamError == nil && total > 0);
    [stream close];

    NSDictionary* after = [NSFileManager.defaultManager attributesOfItemAtPath:romPath error:nil];
    if (!ok || !DMCSameFileAttrs(before, after)) return nil;

    unsigned char md5Dig[CC_MD5_DIGEST_LENGTH];
    unsigned char sha1Dig[CC_SHA1_DIGEST_LENGTH];
    unsigned char sha256Dig[CC_SHA256_DIGEST_LENGTH];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CC_MD5_Final(md5Dig, &md5Ctx);
#pragma clang diagnostic pop
    CC_SHA1_Final(sha1Dig, &sha1Ctx);
    CC_SHA256_Final(sha256Dig, &sha256Ctx);

    NSString* md5Hex = DMCHex(md5Dig, sizeof(md5Dig));
    NSString* sha1Hex = DMCHex(sha1Dig, sizeof(sha1Dig));
    NSString* sha256Hex = DMCHex(sha256Dig, sizeof(sha256Dig));
    NSString* crcHex = [NSString stringWithFormat:@"%08lx", (unsigned long)crc];

    NSString* ext = romPath.pathExtension.lowercaseString;
    const BOOL isContainer = [@[@"zip", @"7z"] containsObject:ext];
    NSString* scope = isContainer ? @"container-file" : @"rom-full";

    NSMutableArray<NSDictionary*>* identities = [NSMutableArray arrayWithObjects:
        @{@"type": @"md5", @"value": md5Hex, @"scheme": scope},
        @{@"type": @"sha1", @"value": sha1Hex, @"scheme": scope},
        @{@"type": @"sha256", @"value": sha256Hex, @"scheme": scope},
        @{@"type": @"crc32", @"value": crcHex, @"scheme": scope},
        nil];

    NSMutableDictionary* identity = [@{
        @"system": @"nds",
        @"console": @"nds",
        @"core": @"desmume",
        @"title": romTitle.length > 0 ? romTitle : (romPath.lastPathComponent.stringByDeletingPathExtension ?: @"Nintendo DS"),
        @"md5": md5Hex,
        @"sha1": sha1Hex,
        @"sha256": sha256Hex,
        @"crc32": crcHex,
        @"identities": identities,
    } mutableCopy];

    if (!isContainer && headerGot >= 512) {
        NSString* gameCode = DMCHeaderAscii(header + 12, 4);
        if (DMCMatches(gameCode, @"^[A-Z0-9]{4}$")) {
            const uint32_t r4Inv = (uint32_t)~crc32(0L, header, 512);
            NSString* r4Hex = [NSString stringWithFormat:@"%08X", r4Inv];
            NSString* revStr = @(header[0x1e]).stringValue;
            identity[@"ndsGameCode"] = gameCode;
            identity[@"ndsR4CRC32"] = r4Hex;
            identity[@"gameRevision"] = @(header[0x1e]);
            identity[@"revision"] = revStr;
            [identities addObject:@{@"type": @"ds_game_code", @"value": gameCode, @"scheme": @"nds-header-gamecode"}];
            [identities addObject:@{@"type": @"ds_crc", @"value": r4Hex, @"scheme": @"r4-header512-crc32-inverted"}];
        }
    }

    [NSFileManager.defaultManager createDirectoryAtPath:cacheFile.stringByDeletingLastPathComponent
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
    NSData* encoded = [NSJSONSerialization dataWithJSONObject:identity options:0 error:nil];
    if (encoded) [encoded writeToFile:cacheFile atomically:YES];
    return identity;
}

#pragma mark - Document Picker Delegate Helper

@interface DMCFileImportDelegate : NSObject <UIDocumentPickerDelegate>
@property(nonatomic, copy) void (^onPick)(NSArray<NSURL*>* urls);
@property(nonatomic, copy) void (^onFinish)(void);
@end

@implementation DMCFileImportDelegate
- (void)documentPicker:(UIDocumentPickerViewController*)controller didPickDocumentsAtURLs:(NSArray<NSURL*>*)urls {
    (void)controller;
    void (^cb)(NSArray<NSURL*>*) = self.onPick;
    void (^fin)(void) = self.onFinish;
    self.onPick = nil;
    self.onFinish = nil;
    if (cb) cb(urls ?: @[]);
    if (fin) fin();
}
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController*)controller {
    (void)controller;
    void (^fin)(void) = self.onFinish;
    self.onPick = nil;
    self.onFinish = nil;
    if (fin) fin();
}
@end

#pragma mark - DesmumeMetalCheats

@interface DesmumeMetalCheats ()
@property(nonatomic, strong, nullable) DMCFileImportDelegate* activePickerDelegate;
@end

@implementation DesmumeMetalCheats {
    const NeoDesmumeMetalAPI* _api;
    NSString* _romPath;
    NSString* _contentName;
    NSString* _romTitle;
    NSString* _cacheDir;
    NSString* _cheatsDir;
    NSString* _localeTag;
    NSString* _storagePath;
    dispatch_queue_t _queue;

    NSMutableArray<NSMutableDictionary*>* _records;
    NSDictionary* _identity;
    BOOL _identityReady;
    BOOL _migratedLegacy;

    std::atomic<NSUInteger> _enabledCountAtomic;
    std::atomic<NSUInteger> _storedCountAtomic;
    std::atomic<bool> _invalidated;
    void (^_activeResumeHandler)(void);
}

- (instancetype)initWithCoreAPI:(const NeoDesmumeMetalAPI*)api
                        romPath:(NSString*)romPath
                    contentName:(NSString*)contentName
                       romTitle:(NSString*)romTitle
                       cacheDir:(NSString*)cacheDir
                      cheatsDir:(NSString*)cheatsDir
                      localeTag:(NSString*)localeTag {
    self = [super init];
    if (!self) return nil;
    _api = api;
    _romPath = [romPath copy] ?: @"";
    _contentName = [contentName copy] ?: (_romPath.lastPathComponent.stringByDeletingPathExtension ?: @"nds_game");
    _romTitle = [romTitle copy] ?: _contentName;
    _cacheDir = [cacheDir copy] ?: @"";
    _cheatsDir = (cheatsDir.length > 0) ? [cheatsDir copy] : DMCDefaultCheatsDir();
    _localeTag = (localeTag.length > 0) ? [localeTag copy] : @"en";
    _storagePath = [[_cheatsDir stringByAppendingPathComponent:@"DesmumeMetal"]
        stringByAppendingPathComponent:[DMCSanitizeFilename(_contentName) stringByAppendingPathExtension:@"json"]];
    _records = [NSMutableArray array];
    _identity = @{
        @"system": @"nds",
        @"console": @"nds",
        @"core": @"desmume",
        @"title": _romTitle,
        @"identities": @[],
    };
    _enabledCountAtomic.store(0, std::memory_order_relaxed);
    _storedCountAtomic.store(0, std::memory_order_relaxed);
    _invalidated.store(false, std::memory_order_relaxed);

    _queue = dispatch_queue_create(
        "com.neogamelab.neostation.desmume_metal.cheats",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    dispatch_queue_set_specific(_queue, kDesmumeCheatsQueueKey, kDesmumeCheatsQueueKey, NULL);
    return self;
}

- (NSUInteger)enabledCount {
    return _enabledCountAtomic.load(std::memory_order_relaxed);
}

- (NSUInteger)storedCount {
    return _storedCountAtomic.load(std::memory_order_relaxed);
}

- (BOOL)isHardcoreBlocked {
    BOOL (^provider)(void) = self.hardcoreBlockedProvider;
    return provider != nil ? provider() : NO;
}

- (NSString*)keyForNormalizedCode:(NSString*)normalizedCode {
    return [@"ar:" stringByAppendingString:DMCSha256String(normalizedCode)];
}

- (void)syncCountsLocked {
    NSUInteger en = 0;
    for (NSDictionary* rec in _records) {
        if ([rec[@"enabled"] boolValue]) ++en;
    }
    _enabledCountAtomic.store(en, std::memory_order_relaxed);
    _storedCountAtomic.store(_records.count, std::memory_order_relaxed);
}

- (void)notifyChangedOnMain {
    void (^cb)(void) = self.onStateChanged;
    if (!cb) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_invalidated.load(std::memory_order_acquire)) cb();
    });
}

- (BOOL)hasExclusiveConflictLocked {
    NSMutableSet<NSString*>* used = [NSMutableSet set];
    for (NSDictionary* rec in _records) {
        if (![rec[@"enabled"] boolValue]) continue;
        for (NSString* group in DMCExclusiveGroups(rec)) {
            if ([used containsObject:group]) return YES;
            [used addObject:group];
        }
    }
    return NO;
}

- (BOOL)applyEnabledCheatsLocked {
    if (_invalidated.load(std::memory_order_acquire) || !_api) return NO;
    if (_api->clear_cheats) _api->clear_cheats();
    if (!_api->add_ar_cheat) return YES;

    NSUInteger applied = 0;
    for (NSDictionary* rec in _records) {
        if (![rec[@"enabled"] boolValue]) continue;
        NSString* code = DMCNormalizeDSActionReplayCode(DMCStr(rec[@"code"]));
        if (!code || applied >= kDesmumeMaxActiveCheats) return NO;
        NSString* name = DMCStr(rec[@"name"]);
        if (name.length == 0) name = @"Cheat";
        if (_api->add_ar_cheat(code.UTF8String, name.UTF8String) != 0) {
            return NO;
        }
        ++applied;
    }
    return YES;
}

- (void)saveLocked {
    if (_storagePath.length == 0) return;
    NSDictionary* payload = @{
        @"version": @1,
        @"migratedLegacy": @(_migratedLegacy),
        @"cheats": [_records copy],
    };
    NSData* data = [NSJSONSerialization dataWithJSONObject:payload options:NSJSONWritingPrettyPrinted error:nil];
    if (!data || data.length > 8u * 1024u * 1024u) return;
    [NSFileManager.defaultManager createDirectoryAtPath:_storagePath.stringByDeletingLastPathComponent
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
    [data writeToFile:_storagePath atomically:YES];
}

- (NSMutableDictionary* _Nullable)upsertRecordLockedWithName:(NSString*)name
                                              normalizedCode:(NSString*)normalizedCode
                                                      detail:(NSString*)detail
                                             exclusiveGroups:(NSArray<NSString*>*)exclusiveGroups
                                                     enabled:(BOOL)enabled {
    if (normalizedCode.length == 0) return nil;
    NSString* key = [self keyForNormalizedCode:normalizedCode];
    for (NSMutableDictionary* existing in _records) {
        if ([DMCStr(existing[@"key"]) isEqualToString:key]) {
            if (exclusiveGroups.count > 0) {
                NSMutableOrderedSet<NSString*>* merged = [NSMutableOrderedSet orderedSetWithArray:DMCExclusiveGroups(existing)];
                [merged addObjectsFromArray:exclusiveGroups];
                existing[@"exclusive_groups"] = merged.array;
            }
            if (detail.length > 0 && DMCStr(existing[@"detail"]).length == 0) {
                existing[@"detail"] = detail;
            }
            return existing;
        }
    }
    if (_records.count >= kDesmumeMaxStoredCheats) return nil;
    NSString* cleanName = (name.length > 0) ? name : normalizedCode;
    if (cleanName.length > 256) cleanName = [cleanName substringToIndex:256];
    NSMutableDictionary* rec = [@{
        @"key": key,
        @"name": cleanName,
        @"code": normalizedCode,
        @"detail": detail ?: @"",
        @"enabled": @(enabled),
        @"exclusive_groups": exclusiveGroups ?: @[],
    } mutableCopy];
    [_records addObject:rec];
    return rec;
}

- (void)loadOwnStoreLockedAllowAutoEnable:(BOOL)allowAutoEnable {
    [_records removeAllObjects];
    _migratedLegacy = NO;

    NSDictionary* attrs = [NSFileManager.defaultManager attributesOfItemAtPath:_storagePath error:nil];
    if (attrs && [attrs fileSize] <= 8u * 1024u * 1024u) {
        NSData* data = [NSData dataWithContentsOfFile:_storagePath];
        id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if ([parsed isKindOfClass:NSDictionary.class]) {
            _migratedLegacy = [parsed[@"migratedLegacy"] boolValue];
            for (id item in DMCArr(parsed[@"cheats"])) {
                if (![item isKindOfClass:NSDictionary.class]) continue;
                NSString* norm = DMCNormalizeDSActionReplayCode(DMCStr(item[@"code"]));
                if (!norm) continue;
                const BOOL enabled = allowAutoEnable && [item[@"enabled"] boolValue];
                [self upsertRecordLockedWithName:DMCStr(item[@"name"])
                                  normalizedCode:norm
                                          detail:DMCStr(item[@"detail"])
                                 exclusiveGroups:DMCExclusiveGroups(item)
                                         enabled:enabled];
            }
        }
    }

    // One-time read-only import of manual cheats from Libretro's per-stem file.
    if (!_migratedLegacy && _contentName.length > 0) {
        NSString* legacyStemPath = [[_cheatsDir stringByAppendingPathComponent:@"DeSmuME"]
            stringByAppendingPathComponent:[_contentName stringByAppendingPathExtension:@"json"]];
        NSDictionary* legAttrs = [NSFileManager.defaultManager attributesOfItemAtPath:legacyStemPath error:nil];
        if (legAttrs && [legAttrs fileSize] <= 4u * 1024u * 1024u) {
            NSData* data = [NSData dataWithContentsOfFile:legacyStemPath];
            id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            if ([parsed isKindOfClass:NSArray.class]) {
                for (id item in (NSArray*)parsed) {
                    if (![item isKindOfClass:NSDictionary.class]) continue;
                    NSString* norm = DMCNormalizeDSActionReplayCode(DMCStr(item[@"code"]));
                    if (!norm) continue;
                    [self upsertRecordLockedWithName:DMCStr(item[@"name"])
                                      normalizedCode:norm
                                              detail:@"Libretro DeSmuME"
                                     exclusiveGroups:@[]
                                             enabled:NO];
                }
            }
        }
    }

    if ([self hasExclusiveConflictLocked]) {
        for (NSMutableDictionary* rec in _records) rec[@"enabled"] = @NO;
    }
    [self syncCountsLocked];
}

- (void)migrateLegacyGamesStoreIfNeededLocked {
    if (_migratedLegacy) return;
    _migratedLegacy = YES;
    NSString* sha256 = DMCStr(_identity[@"sha256"]);
    if (sha256.length != 64) {
        [self saveLocked];
        return;
    }
    BOOL addedAny = NO;
    for (NSString* coreId in @[@"desmume", @"desmume_libretro"]) {
        NSString* key = DMCSha256String([NSString stringWithFormat:@"nds|%@|%@", coreId, sha256]);
        NSString* path = [[_cheatsDir stringByAppendingPathComponent:@"Games"]
            stringByAppendingPathComponent:[key stringByAppendingPathExtension:@"json"]];
        NSDictionary* attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
        if (!attrs || [attrs fileSize] > 8u * 1024u * 1024u) continue;
        NSData* data = [NSData dataWithContentsOfFile:path];
        id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (![parsed isKindOfClass:NSDictionary.class]) continue;
        for (id item in DMCArr(parsed[@"cheats"])) {
            if (![item isKindOfClass:NSDictionary.class]) continue;
            // Import user/custom cheats or previously selected cheats only;
            // unselected catalog items already appear natively via NeoUnifiedCheatList.
            const BOOL isUnified = [DMCStr(item[@"source"]) isEqualToString:@"RewindBox Unified"] ||
                                   [item[@"programIDs"] isKindOfClass:NSArray.class];
            const BOOL wasSelected = [item[@"selected"] boolValue];
            if (isUnified && !wasSelected) continue;
            NSString* norm = DMCNormalizeDSActionReplayCode(DMCStr(item[@"code"]));
            if (!norm) continue;
            NSUInteger before = _records.count;
            [self upsertRecordLockedWithName:DMCStr(item[@"name"])
                              normalizedCode:norm
                                      detail:DMCStr(item[@"source"]).length > 0 ? DMCStr(item[@"source"]) : @"DeSmuME"
                             exclusiveGroups:DMCExclusiveGroups(item)
                                     enabled:NO];
            if (_records.count > before) addedAny = YES;
        }
    }
    [self syncCountsLocked];
    if (addedAny || _records.count > 0) {
        [self saveLocked];
    }
}

- (BOOL)prepareOnBootAllowAutoEnable:(BOOL)allowAutoEnable {
    __block BOOL anyEnabled = NO;
    dispatch_sync(_queue, ^{
        if (self->_invalidated.load(std::memory_order_acquire)) return;
        [self loadOwnStoreLockedAllowAutoEnable:allowAutoEnable];
        if (!allowAutoEnable) {
            if (self->_api && self->_api->clear_cheats) self->_api->clear_cheats();
        } else if (self->_enabledCountAtomic.load(std::memory_order_relaxed) > 0) {
            if (![self applyEnabledCheatsLocked]) {
                for (NSMutableDictionary* rec in self->_records) rec[@"enabled"] = @NO;
                if (self->_api && self->_api->clear_cheats) self->_api->clear_cheats();
                [self syncCountsLocked];
                [self saveLocked];
            }
        }
        anyEnabled = (self->_enabledCountAtomic.load(std::memory_order_relaxed) > 0);
    });

    // Compute exact NDS ROM identity (md5/sha1/sha256/crc32 + ds_game_code + ds_crc)
    // asynchronously off the main thread so boot latency stays zero.
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(_queue, ^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s || s->_invalidated.load(std::memory_order_acquire)) return;
        NSString* resolved = DMCResolveRomPath(s->_romPath, s->_cacheDir);
        NSDictionary* computed = DMCComputeNdsIdentity(resolved, s->_romTitle, s->_cheatsDir);
        if (computed) {
            s->_identity = computed;
        }
        s->_identityReady = YES;
        [s migrateLegacyGamesStoreIfNeededLocked];
        [s notifyChangedOnMain];
    });
    return anyEnabled;
}

- (void)reapplyEnabledCheats {
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(_queue, ^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s || s->_invalidated.load(std::memory_order_acquire)) return;
        if ([s isHardcoreBlocked]) {
            if (s->_api && s->_api->clear_cheats) s->_api->clear_cheats();
            return;
        }
        [s applyEnabledCheatsLocked];
    });
}

- (void)disableAllCheatsWithCompletion:(void (^)(void))completion {
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(_queue, ^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s || s->_invalidated.load(std::memory_order_acquire)) {
            if (completion) dispatch_async(dispatch_get_main_queue(), completion);
            return;
        }
        for (NSMutableDictionary* rec in s->_records) rec[@"enabled"] = @NO;
        if (s->_api && s->_api->clear_cheats) s->_api->clear_cheats();
        [s syncCountsLocked];
        [s saveLocked];
        [s notifyChangedOnMain];
        if (completion) dispatch_async(dispatch_get_main_queue(), completion);
    });
}

- (NSDictionary*)snapshotStateLocked {
    NSMutableArray<NSDictionary*>* items = [NSMutableArray arrayWithCapacity:_records.count];
    for (NSDictionary* rec in _records) {
        [items addObject:@{
            @"key": DMCStr(rec[@"key"]),
            @"name": DMCStr(rec[@"name"]),
            @"enabled": @([rec[@"enabled"] boolValue]),
            @"detail": DMCStr(rec[@"detail"]),
        }];
    }
    const BOOL hardcore = [self isHardcoreBlocked];
    NSString* help = hardcore
        ? DMCLoc(_localeTag,
                 @"Les codes de triche sont bloqués en mode RetroAchievements Hardcore.",
                 @"Cheats are blocked while RetroAchievements Hardcore mode is active.")
        : DMCLoc(_localeTag,
                 @"Codes Action Replay Nintendo DS appliqués immédiatement. Sauvegardez avant d'activer un code.",
                 @"Nintendo DS Action Replay codes apply immediately. Save your progress before enabling codes.");
    return @{
        @"identity": _identity ?: @{},
        @"items": items,
        @"available": @(!_invalidated.load(std::memory_order_acquire) && _api != nullptr),
        @"hardcore": @(hardcore),
        @"help": help,
    };
}

- (void)installUnifiedGame:(NSDictionary*)game
                  programs:(NSArray*)programs
                completion:(void (^)(NSDictionary* _Nullable item, NSError* _Nullable error))completion {
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(_queue, ^{
        __strong __typeof__(weakSelf) s = weakSelf;
        NSError* (^makeErr)(NSString*) = ^NSError*(NSString* msg) {
            return [NSError errorWithDomain:@"NeoStation.DesmumeMetalCheats"
                                       code:10
                                   userInfo:@{NSLocalizedDescriptionKey: msg ?: @"Import failed"}];
        };
        if (!s || s->_invalidated.load(std::memory_order_acquire)) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(nil, makeErr(@"Session closed"));
            });
            return;
        }
        if (![programs isKindOfClass:NSArray.class] || programs.count == 0 ||
            [NeoUnifiedCheatCatalog gameHasConflict:game identity:s->_identity]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(nil, makeErr(@"Incompatible game edition"));
            });
            return;
        }

        NSMutableArray<NSString*>* codeParts = [NSMutableArray array];
        NSMutableOrderedSet<NSString*>* groups = [NSMutableOrderedSet orderedSet];
        for (id rawProg in programs) {
            if (!DMCAcceptsUnifiedProgram(rawProg)) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (completion) completion(nil, makeErr(@"Unsupported DS Action Replay program"));
                });
                return;
            }
            NSString* norm = DMCNormalizeDSActionReplayCode(DMCStr(rawProg[@"code"]));
            if (!norm) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (completion) completion(nil, makeErr(@"Invalid DS Action Replay code"));
                });
                return;
            }
            for (NSString* g in DMCExclusiveGroups(rawProg)) {
                if ([groups containsObject:g]) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (completion) completion(nil, makeErr(@"Conflicting exclusive cheat groups"));
                    });
                    return;
                }
                [groups addObject:g];
            }
            [codeParts addObject:norm];
        }

        NSString* combined = DMCNormalizeDSActionReplayCode([codeParts componentsJoinedByString:@"+"]);
        if (!combined) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(nil, makeErr(@"Combined DS Action Replay code exceeds 1023-byte limit"));
            });
            return;
        }

        NSDictionary* primary = programs.lastObject;
        NSString* name = DMCStr(primary[@"name"]);
        NSString* detail = DMCStr(game[@"revision"]).length > 0
            ? [NSString stringWithFormat:@"%@ · %@", DMCStr(game[@"title"]), DMCStr(game[@"revision"])]
            : DMCStr(game[@"title"]);
        NSMutableDictionary* rec = [s upsertRecordLockedWithName:name
                                                  normalizedCode:combined
                                                          detail:detail
                                                 exclusiveGroups:groups.array
                                                         enabled:NO];
        if (!rec) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(nil, makeErr(@"Cheat storage limit reached"));
            });
            return;
        }
        [s syncCountsLocked];
        [s saveLocked];
        NSDictionary* item = @{
            @"key": DMCStr(rec[@"key"]),
            @"name": DMCStr(rec[@"name"]),
            @"enabled": @([rec[@"enabled"] boolValue]),
            @"detail": DMCStr(rec[@"detail"]),
        };
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(item, nil);
        });
    });
}

- (void)setCheatItem:(NSDictionary*)item
             enabled:(BOOL)enabled
          completion:(void (^)(BOOL success))completion {
    NSString* key = DMCStr(item[@"key"]);
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(_queue, ^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s || s->_invalidated.load(std::memory_order_acquire) || key.length == 0) {
            dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(NO); });
            return;
        }
        if (enabled && [s isHardcoreBlocked]) {
            dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(NO); });
            return;
        }

        NSMutableDictionary* target = nil;
        for (NSMutableDictionary* rec in s->_records) {
            if ([DMCStr(rec[@"key"]) isEqualToString:key]) {
                target = rec;
                break;
            }
        }
        if (!target) {
            dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(NO); });
            return;
        }

        const BOOL prev = [target[@"enabled"] boolValue];
        target[@"enabled"] = @(enabled);

        BOOL ok = YES;
        if (enabled && ([s hasExclusiveConflictLocked] || ![s applyEnabledCheatsLocked])) {
            ok = NO;
            target[@"enabled"] = @(prev);
            [s applyEnabledCheatsLocked];
        } else if (!enabled) {
            [s applyEnabledCheatsLocked];
        }

        [s syncCountsLocked];
        if (ok) {
            [s saveLocked];
            [s notifyChangedOnMain];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(ok);
        });
    });
}

#pragma mark - Manual Entry, CHT Import & Full Catalog Browser

- (void)presentManualEntryFrom:(UIViewController*)presenter list:(NeoUnifiedCheatList*)list {
    UIAlertController* alert = [UIAlertController
        alertControllerWithTitle:DMCLoc(_localeTag, @"Ajouter un code Action Replay", @"Add Action Replay Code")
                         message:DMCLoc(_localeTag,
                                        @"Format Nintendo DS : paires hexadécimales 8+8 (ex. 02000000 00000001). Plusieurs lignes séparées par « + » ou retour à la ligne.",
                                        @"Nintendo DS format: 8+8 hex pairs (e.g. 02000000 00000001). Separate multiple lines with '+' or spaces.")
                  preferredStyle:UIAlertControllerStyleAlert];
    alert.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;

    [alert addTextFieldWithConfigurationHandler:^(UITextField* tf) {
        tf.placeholder = DMCLoc(self->_localeTag, @"Nom du code (ex. Pièces max)", @"Cheat name (e.g. Max Coins)");
        tf.autocapitalizationType = UITextAutocapitalizationTypeSentences;
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField* tf) {
        tf.placeholder = @"02000000 00000001";
        tf.autocapitalizationType = UITextAutocapitalizationTypeAllCharacters;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.spellCheckingType = UITextSpellCheckingTypeNo;
        tf.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightRegular];
    }];

    __weak __typeof__(self) weakSelf = self;
    __weak NeoUnifiedCheatList* weakList = list;
    __weak UIAlertController* weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:DMCLoc(_localeTag, @"Annuler", @"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:DMCLoc(_localeTag, @"Ajouter", @"Add")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction* action) {
        (void)action;
        __strong __typeof__(weakSelf) s = weakSelf;
        __strong UIAlertController* a = weakAlert;
        if (!s || !a || s->_invalidated.load(std::memory_order_acquire)) return;
        NSString* name = [a.textFields[0].text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
        NSString* rawCode = a.textFields[1].text ?: @"";
        NSString* normalized = DMCNormalizeDSActionReplayCode(rawCode);
        if (!normalized) {
            UIAlertController* errAlert = [UIAlertController
                alertControllerWithTitle:DMCLoc(s->_localeTag, @"Code invalide", @"Invalid Code")
                                 message:DMCLoc(s->_localeTag,
                                                @"Le code doit contenir des paires Action Replay DS valides (8 + 8 chiffres hexadécimaux, 1023 octets maximum).",
                                                @"The code must consist of valid Nintendo DS Action Replay pairs (8 + 8 hex digits, 1023 bytes max).")
                          preferredStyle:UIAlertControllerStyleAlert];
            errAlert.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
            [errAlert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
            [presenter presentViewController:errAlert animated:YES completion:nil];
            return;
        }
        dispatch_async(s->_queue, ^{
            if (s->_invalidated.load(std::memory_order_acquire)) return;
            NSString* finalName = name.length > 0 ? name : DMCLoc(s->_localeTag, @"Code personnalisé", @"Custom Cheat");
            [s upsertRecordLockedWithName:finalName
                           normalizedCode:normalized
                                   detail:DMCLoc(s->_localeTag, @"Action Replay personnalisé", @"Custom Action Replay")
                          exclusiveGroups:@[]
                                  enabled:NO];
            [s syncCountsLocked];
            [s saveLocked];
            [s notifyChangedOnMain];
            dispatch_async(dispatch_get_main_queue(), ^{
                NeoUnifiedCheatList* curList = weakList;
                if (curList) {
                    curList.navigationItem.prompt = DMCLoc(s->_localeTag,
                                                           @"Code ajouté (désactivé). Activez-le dans la liste.",
                                                           @"Cheat added (disabled). Toggle it on in the list.");
                    [curList reloadCheats];
                }
            });
        });
    }]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

- (void)presentCHTImporterFrom:(UIViewController*)presenter list:(NeoUnifiedCheatList*)list {
    UTType* chtType = [UTType typeWithFilenameExtension:@"cht"] ?: UTTypeData;
    NSMutableArray<UTType*>* types = [NSMutableArray arrayWithObject:chtType];
    if (![types containsObject:UTTypePlainText]) [types addObject:UTTypePlainText];
    UIDocumentPickerViewController* picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
    picker.allowsMultipleSelection = YES;

    __weak __typeof__(self) weakSelf = self;
    __weak NeoUnifiedCheatList* weakList = list;
    DMCFileImportDelegate* del = [[DMCFileImportDelegate alloc] init];
    del.onPick = ^(NSArray<NSURL*>* urls) {
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s || s->_invalidated.load(std::memory_order_acquire) || urls.count == 0) return;
        NSArray<NSURL*>* bounded = urls.count > 16 ? [urls subarrayWithRange:NSMakeRange(0, 16)] : urls;
        dispatch_async(s->_queue, ^{
            if (s->_invalidated.load(std::memory_order_acquire)) return;
            NSUInteger importedCount = 0;
            BOOL parseFailed = NO;
            for (NSURL* url in bounded) {
                const BOOL access = [url startAccessingSecurityScopedResource];
                NSDictionary* attrs = [NSFileManager.defaultManager attributesOfItemAtPath:url.path error:nil];
                NSData* data = (attrs && [attrs fileSize] <= 4u * 1024u * 1024u)
                                   ? [NSData dataWithContentsOfURL:url]
                                   : nil;
                if (access) [url stopAccessingSecurityScopedResource];
                NSArray<NSDictionary*>* entries = data ? DMCParseCHT(data) : nil;
                if (!entries) {
                    parseFailed = YES;
                    continue;
                }
                NSString* srcName = url.lastPathComponent ?: @"CHT";
                for (NSDictionary* entry in entries) {
                    NSUInteger before = s->_records.count;
                    [s upsertRecordLockedWithName:DMCStr(entry[@"name"])
                                   normalizedCode:DMCStr(entry[@"code"])
                                           detail:srcName
                                  exclusiveGroups:@[]
                                          enabled:NO];
                    if (s->_records.count > before) ++importedCount;
                }
            }
            [s syncCountsLocked];
            if (importedCount > 0) [s saveLocked];
            [s notifyChangedOnMain];
            dispatch_async(dispatch_get_main_queue(), ^{
                NeoUnifiedCheatList* curList = weakList;
                if (!curList) return;
                if (importedCount > 0) {
                    curList.navigationItem.prompt = [NSString stringWithFormat:
                        DMCLoc(s->_localeTag, @"%lu code(s) importé(s) (désactivés).", @"%lu cheat(s) imported (disabled)."),
                        (unsigned long)importedCount];
                } else {
                    curList.navigationItem.prompt = DMCLoc(s->_localeTag,
                        parseFailed ? @"Impossible de lire ce fichier .cht." : @"Aucun nouveau code DS Action Replay trouvé.",
                        parseFailed ? @"Could not parse this .cht file." : @"No new Nintendo DS Action Replay codes found.");
                }
                [curList reloadCheats];
            });
        });
    };
    del.onFinish = ^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (s) s.activePickerDelegate = nil;
    };
    self.activePickerDelegate = del;
    picker.delegate = del;
    [presenter presentViewController:picker animated:YES completion:nil];
}

- (void)presentCatalogBrowserFrom:(UIViewController*)presenter list:(NeoUnifiedCheatList*)list {
    __weak __typeof__(self) weakSelf = self;
    __weak NeoUnifiedCheatList* weakList = list;
    dispatch_async(_queue, ^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s || s->_invalidated.load(std::memory_order_acquire)) return;
        NSDictionary* identity = [s->_identity copy] ?: @{@"system": @"nds", @"title": s->_romTitle ?: @""};
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong __typeof__(weakSelf) strong = weakSelf;
            if (!strong || strong->_invalidated.load(std::memory_order_acquire)) return;
            [NeoUnifiedCheatBrowser presentFrom:presenter
                                       identity:identity
                                         engine:@"desmume"
                                         locale:strong->_localeTag
                                        accepts:^BOOL(NSDictionary* program) {
                return DMCAcceptsUnifiedProgram(program);
            }
                                  importHandler:^(NSDictionary* game, NSArray* programs, void (^completion)(NSError* _Nullable)) {
                __strong __typeof__(weakSelf) owner = weakSelf;
                if (!owner) {
                    completion([NSError errorWithDomain:@"NeoStation.DesmumeMetalCheats" code:1 userInfo:nil]);
                    return;
                }
                [owner installUnifiedGame:game programs:programs completion:^(NSDictionary* item, NSError* error) {
                    (void)item;
                    completion(error);
                    if (!error) {
                        [weakList reloadCheats];
                    }
                }];
            }];
        });
    });
}

- (void)presentImportOptionsFrom:(UIViewController*)presenter list:(NeoUnifiedCheatList*)list {
    if ([self isHardcoreBlocked]) return;

    UIAlertController* sheet = [UIAlertController
        alertControllerWithTitle:DMCLoc(_localeTag, @"Importer / gérer les cheats", @"Import / Manage Cheats")
                         message:nil
                  preferredStyle:UIAlertControllerStyleActionSheet];
    sheet.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;

    __weak __typeof__(self) weakSelf = self;
    __weak NeoUnifiedCheatList* weakList = list;

    [sheet addAction:[UIAlertAction actionWithTitle:DMCLoc(_localeTag, @"Saisir un code Action Replay DS", @"Enter DS Action Replay Code")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction* action) {
        (void)action;
        NeoUnifiedCheatList* cur = weakList;
        if (cur) [weakSelf presentManualEntryFrom:presenter list:cur];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:DMCLoc(_localeTag, @"Importer un fichier .cht", @"Import .cht File")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction* action) {
        (void)action;
        NeoUnifiedCheatList* cur = weakList;
        if (cur) [weakSelf presentCHTImporterFrom:presenter list:cur];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:DMCLoc(_localeTag, @"Parcourir tout le catalogue DS", @"Browse Full DS Catalogue")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction* action) {
        (void)action;
        NeoUnifiedCheatList* cur = weakList;
        if (cur) [weakSelf presentCatalogBrowserFrom:presenter list:cur];
    }]];

    const NSUInteger active = self.enabledCount;
    if (active > 0) {
        NSString* disableTitle = [NSString stringWithFormat:
            DMCLoc(_localeTag, @"Désactiver tous les codes (%lu)", @"Disable All Cheats (%lu)"),
            (unsigned long)active];
        [sheet addAction:[UIAlertAction actionWithTitle:disableTitle
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction* action) {
            (void)action;
            [weakSelf disableAllCheatsWithCompletion:^{
                [weakList reloadCheats];
            }];
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:DMCLoc(_localeTag, @"Annuler", @"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];

    UIPopoverPresentationController* pop = sheet.popoverPresentationController;
    if (pop && presenter.view) {
        pop.sourceView = presenter.view;
        pop.sourceRect = CGRectMake(CGRectGetMidX(presenter.view.bounds),
                                    CGRectGetMidY(presenter.view.bounds), 1.0, 1.0);
        pop.permittedArrowDirections = 0;
    }
    [presenter presentViewController:sheet animated:YES completion:nil];
}

- (void)resumeBarButtonTapped {
    void (^handler)(void) = _activeResumeHandler;
    if (handler) handler();
}

- (UIViewController*)makeCheatListViewControllerWithResumeHandler:(void (^)(void))onResume {
    _activeResumeHandler = [onResume copy];
    NeoUnifiedCheatList* list = [[NeoUnifiedCheatList alloc] init];
    list.locale = _localeTag;
    list.engine = @"desmume";
    list.title = DMCLoc(_localeTag, @"Codes de triche", @"Cheats");
    if (onResume) {
        list.navigationItem.rightBarButtonItem =
            [[UIBarButtonItem alloc] initWithTitle:DMCLoc(_localeTag, @"Reprendre", @"Resume")
                                             style:UIBarButtonItemStyleDone
                                            target:self
                                            action:@selector(resumeBarButtonTapped)];
    }

    __weak __typeof__(self) weakSelf = self;
    __weak NeoUnifiedCheatList* weakList = list;

    list.readState = ^(void (^done)(NSDictionary* state)) {
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s) {
            done(@{@"available": @NO, @"hardcore": @NO, @"items": @[], @"identity": @{}});
            return;
        }
        dispatch_async(s->_queue, ^{
            NSDictionary* snap = [s snapshotStateLocked];
            dispatch_async(dispatch_get_main_queue(), ^{
                done(snap);
            });
        });
    };

    list.accepts = ^BOOL(NSDictionary* program) {
        return DMCAcceptsUnifiedProgram(program);
    };

    list.install = ^(NSDictionary* game, NSArray* programs, void (^done)(NSDictionary* _Nullable, NSError* _Nullable)) {
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s) {
            done(nil, [NSError errorWithDomain:@"NeoStation.DesmumeMetalCheats" code:1 userInfo:nil]);
            return;
        }
        [s installUnifiedGame:game programs:programs completion:done];
    };

    list.setEnabled = ^(NSDictionary* item, BOOL enabled, void (^done)(BOOL success)) {
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s) {
            done(NO);
            return;
        }
        [s setCheatItem:item enabled:enabled completion:done];
    };

    list.importAction = ^(UIViewController* presenter) {
        __strong __typeof__(weakSelf) s = weakSelf;
        NeoUnifiedCheatList* cur = weakList;
        if (s && cur) {
            [s presentImportOptionsFrom:presenter list:cur];
        }
    };

    return list;
}

- (void)invalidate {
    if (_invalidated.exchange(true, std::memory_order_acq_rel)) return;
    _activeResumeHandler = nil;
    self.onStateChanged = nil;
    self.hardcoreBlockedProvider = nil;
    self.activePickerDelegate = nil;

    __unsafe_unretained DesmumeMetalCheats* rawSelf = self;
    dispatch_block_t detach = ^{
        rawSelf->_api = nullptr;
    };
    if (dispatch_get_specific(kDesmumeCheatsQueueKey) == kDesmumeCheatsQueueKey) {
        detach();
    } else if (_queue != nil) {
        dispatch_sync(_queue, detach);
    }
}

@end
