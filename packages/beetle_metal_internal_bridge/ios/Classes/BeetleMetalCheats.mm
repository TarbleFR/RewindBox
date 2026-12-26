// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

#import "BeetleMetalCheats.h"

#import <CommonCrypto/CommonDigest.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <neo_cheat_catalog/NeoUnifiedCheatBrowser.h>
#import <neo_cheat_catalog/NeoUnifiedCheatCatalog.h>
#import <neo_cheat_catalog/NeoUnifiedCheatList.h>
#import <zlib.h>

#include <atomic>
#include <cstring>

static void* const kBeetleCheatsQueueKey = (void*)&kBeetleCheatsQueueKey;
static constexpr NSUInteger kBeetleMaxProgramBytes = 4096u;
static constexpr NSUInteger kBeetleMaxActiveBatches = 256u;
static constexpr NSUInteger kBeetleMaxStoredCheats = 2048u;

#pragma mark - Helpers

static NSString* BMCStr(id value) {
    return [value isKindOfClass:NSString.class] ? (NSString*)value : @"";
}

static NSArray* BMCArr(id value) {
    return [value isKindOfClass:NSArray.class] ? (NSArray*)value : @[];
}

static BOOL BMCIsFrench(NSString* localeTag) {
    NSString* lower = (localeTag.length > 0 ? localeTag : @"en").lowercaseString;
    return [lower hasPrefix:@"fr"];
}

static NSString* BMCLoc(NSString* localeTag, NSString* fr, NSString* en) {
    return BMCIsFrench(localeTag) ? fr : en;
}

static NSString* BMCHex(const unsigned char* bytes, NSUInteger len) {
    NSMutableString* out = [NSMutableString stringWithCapacity:len * 2u];
    for (NSUInteger i = 0; i < len; ++i) {
        [out appendFormat:@"%02x", bytes[i]];
    }
    return out;
}

static NSString* BMCSha256Data(NSData* data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    return BMCHex(digest, sizeof(digest));
}

static NSString* BMCSha256String(NSString* text) {
    NSData* data = [text dataUsingEncoding:NSUTF8StringEncoding] ?: NSData.data;
    return BMCSha256Data(data);
}

static BOOL BMCMatches(NSString* text, NSString* pattern) {
    if (text.length == 0) return NO;
    return [text rangeOfString:pattern options:NSRegularExpressionSearch].location != NSNotFound;
}

static BOOL BMCSameFileAttrs(NSDictionary* a, NSDictionary* b) {
    return a && b &&
           [a[NSFileType] isEqual:b[NSFileType]] &&
           [a fileSize] == [b fileSize] &&
           [a[NSFileModificationDate] isEqual:b[NSFileModificationDate]] &&
           [a[NSFileSystemFileNumber] isEqual:b[NSFileSystemFileNumber]];
}

static NSString* BMCSanitizeFilename(NSString* stem) {
    if (stem.length == 0) return @"ps1_game";
    NSCharacterSet* illegal = [NSCharacterSet characterSetWithCharactersInString:@"/\\:?%*|\"<>"];
    NSString* joined = [[stem componentsSeparatedByCharactersInSet:illegal] componentsJoinedByString:@"_"];
    if (joined.length == 0) return @"ps1_game";
    if (joined.length > 180) joined = [joined substringToIndex:180];
    return joined;
}

static NSString* BMCDefaultCheatsDir(void) {
    NSString* docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject
                         ?: NSTemporaryDirectory();
    return [[docs stringByAppendingPathComponent:@"Libretro"] stringByAppendingPathComponent:@"Cheats"];
}

static uint32_t BMCISO32(const uint8_t* p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static NSString* _Nullable BMCDescriptorMember(NSString* descriptor, NSString* relative) {
    if (relative.length == 0 || relative.isAbsolutePath ||
        [relative.pathComponents containsObject:@".."] || [relative containsString:@"\\"]) {
        return nil;
    }
    NSString* member = [descriptor.stringByDeletingLastPathComponent stringByAppendingPathComponent:relative];
    NSDictionary* attrs = [NSFileManager.defaultManager attributesOfItemAtPath:member error:nil];
    return [attrs[NSFileType] isEqual:NSFileTypeRegular] ? member : nil;
}

static NSString* BMCResolveIdentityContentPath(NSString* path) {
    if (path.length == 0) return @"";
    NSString* ext = path.pathExtension.lowercaseString;
    if ([ext isEqualToString:@"m3u"]) {
        NSDictionary* attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
        NSString* list = (attrs && [attrs fileSize] <= 65536)
                             ? [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil]
                             : nil;
        for (NSString* raw in [list componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
            NSString* line = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            if (line.length == 0 || [line hasPrefix:@"#"]) continue;
            NSString* disc = BMCDescriptorMember(path, line);
            if (!disc || [disc.pathExtension.lowercaseString isEqualToString:@"m3u"]) return path;
            NSString* img = BMCResolveIdentityContentPath(disc);
            return [@[@"bin", @"iso", @"img"] containsObject:img.pathExtension.lowercaseString] ? img : path;
        }
        return path;
    }
    if ([ext isEqualToString:@"ccd"]) {
        for (NSString* suffix in @[@"img", @"IMG"]) {
            NSString* candidate = BMCDescriptorMember(
                path, [path.lastPathComponent.stringByDeletingPathExtension stringByAppendingPathExtension:suffix]);
            if (candidate) return candidate;
        }
        return path;
    }
    if (![ext isEqualToString:@"cue"]) return path;
    NSDictionary* attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
    if (!attrs || [attrs fileSize] > 1024u * 1024u) return path;
    NSString* cue = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!cue) return path;
    NSRegularExpression* rx = [NSRegularExpression
        regularExpressionWithPattern:@"^\\s*FILE\\s+(?:\"([^\"]+)\"|([^\\s]+))\\s+BINARY\\s*$"
                             options:NSRegularExpressionCaseInsensitive | NSRegularExpressionAnchorsMatchLines
                               error:nil];
    NSTextCheckingResult* match = [rx firstMatchInString:cue options:0 range:NSMakeRange(0, cue.length)];
    if (!match) return path;
    NSRange cap = [match rangeAtIndex:1];
    if (cap.location == NSNotFound) cap = [match rangeAtIndex:2];
    return BMCDescriptorMember(path, [cue substringWithRange:cap]) ?: path;
}

static NSString* _Nullable BMCNormalizeSerial(NSString* raw) {
    NSString* trimmed = [BMCStr(raw) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0 || [trimmed.lowercaseString isEqualToString:@"unknown"]) return nil;
    NSRegularExpression* rx = [NSRegularExpression
        regularExpressionWithPattern:@"^([A-Za-z]{4})[_-]?([0-9]{3})\\.?([0-9]{2})$"
                             options:0
                               error:nil];
    NSTextCheckingResult* m = [rx firstMatchInString:trimmed options:0 range:NSMakeRange(0, trimmed.length)];
    if (!m) return nil;
    return [NSString stringWithFormat:@"%@-%@%@",
            [[trimmed substringWithRange:[m rangeAtIndex:1]] uppercaseString],
            [trimmed substringWithRange:[m rangeAtIndex:2]],
            [trimmed substringWithRange:[m rangeAtIndex:3]]];
}

static NSString* _Nullable BMCReadPlayStationSerialAtPath(NSString* path) {
    path = BMCResolveIdentityContentPath(path);
    if (![@[@"bin", @"iso", @"img"] containsObject:path.pathExtension.lowercaseString]) return nil;
    NSFileHandle* file = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!file) return nil;
    NSString* serial = nil;
    @try {
        for (NSArray<NSNumber*>* layout in @[ @[@2048, @0], @[@2352, @24], @[@2352, @16] ]) {
            const NSUInteger stride = layout[0].unsignedIntegerValue;
            const NSUInteger header = layout[1].unsignedIntegerValue;
            for (NSNumber* pregap in @[ @0, @150 ]) {
                const unsigned long long start = pregap.unsignedLongLongValue * stride;
                [file seekToFileOffset:start + 16ull * stride + header];
                NSData* pvd = [file readDataOfLength:2048];
                const uint8_t* p = (const uint8_t*)pvd.bytes;
                if (pvd.length != 2048 || p[0] != 1 || std::memcmp(p + 1, "CD001", 5) != 0 ||
                    p[6] != 1 || p[156] < 34) {
                    continue;
                }
                const uint32_t root = BMCISO32(p + 158);
                const uint32_t length = BMCISO32(p + 166);
                if (root == 0 || length == 0 || length > 65536) continue;
                NSMutableData* directory = [NSMutableData data];
                for (uint32_t offset = 0; offset < length; offset += 2048) {
                    [file seekToFileOffset:start + ((unsigned long long)root + offset / 2048u) * stride + header];
                    NSData* sector = [file readDataOfLength:MIN((uint32_t)2048, length - offset)];
                    if (sector.length == 0) break;
                    [directory appendData:sector];
                }
                const uint8_t* d = (const uint8_t*)directory.bytes;
                for (NSUInteger offset = 0; offset < directory.length;) {
                    const NSUInteger count = d[offset];
                    if (count == 0) {
                        offset = (offset / 2048 + 1) * 2048;
                        continue;
                    }
                    if (count < 34 || offset + count > directory.length || d[offset + 32] > count - 33) break;
                    NSString* name = [[NSString alloc] initWithBytes:d + offset + 33
                                                              length:d[offset + 32]
                                                            encoding:NSASCIIStringEncoding];
                    NSString* upperName = name.uppercaseString;
                    if ([upperName isEqualToString:@"SYSTEM.CNF;1"] || [upperName isEqualToString:@"SYSTEM.CNF"]) {
                        const uint32_t sector = BMCISO32(d + offset + 2);
                        const uint32_t bytes = BMCISO32(d + offset + 10);
                        if (sector != 0 && bytes != 0 && bytes <= 2048 && !(d[offset + 25] & 2)) {
                            [file seekToFileOffset:start + (unsigned long long)sector * stride + header];
                            NSData* data = [file readDataOfLength:bytes];
                            NSString* cnf = [[NSString alloc] initWithData:data encoding:NSASCIIStringEncoding];
                            NSRegularExpression* boot = [NSRegularExpression
                                regularExpressionWithPattern:@"(?im)^\\s*BOOT\\s*=\\s*cdrom:(?:[^\\r\\n]*[\\\\/])?([A-Z]{4})[_-]?([0-9]{3})\\.?([0-9]{2})(?:;1)?\\s*$"
                                                     options:0
                                                       error:nil];
                            NSTextCheckingResult* match =
                                cnf ? [boot firstMatchInString:cnf options:0 range:NSMakeRange(0, cnf.length)] : nil;
                            if (match) {
                                serial = [NSString stringWithFormat:@"%@-%@%@",
                                          [[cnf substringWithRange:[match rangeAtIndex:1]] uppercaseString],
                                          [cnf substringWithRange:[match rangeAtIndex:2]],
                                          [cnf substringWithRange:[match rangeAtIndex:3]]];
                            }
                        }
                        break;
                    }
                    offset += count;
                }
                if (serial) break;
            }
            if (serial) break;
        }
    } @catch (NSException* __unused ex) {
        serial = nil;
    } @finally {
        [file closeFile];
    }
    return serial;
}

/// Validates and normalizes a PlayStation 1 GameShark cheat program (matching LibretroCheats.m
/// Beetle PSX 10e4b0c rules). Returns one or more Beetle-safe program strings (each <= 4096 bytes)
/// or nil if invalid.
static NSArray<NSString*>* _Nullable BMCNormalizePS1GameSharkBatches(NSString* rawCode) {
    if (![rawCode isKindOfClass:NSString.class]) return nil;
    NSString* upper = rawCode.uppercaseString;
    if (upper.length == 0 || upper.length > 65536 || ![upper canBeConvertedToEncoding:NSASCIIStringEncoding]) {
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
    NSMutableArray<NSString*>* pairs = [NSMutableArray array];
    BOOL psxControl = NO;

    for (NSUInteger i = 0; i < words.count; ++i) {
        NSString* w = words[i];
        NSString* pair = nil;
        if (BMCMatches(w, @"^[0-9A-F]{12}$")) {
            pair = w;
        } else if (BMCMatches(w, @"^[0-9A-F]{8}$") &&
                   i + 1 < words.count &&
                   BMCMatches(words[i + 1], @"^[0-9A-F]{4}$")) {
            pair = [w stringByAppendingString:words[++i]];
        }
        if (pair == nil || !BMCMatches(pair, @"^(?:30|80|D[0-3]|E[0-3]|50)[0-9A-F]{10}$")) return nil;
        const uint64_t val = std::strtoull([[pair substringFromIndex:8] UTF8String], nullptr, 16);
        if (([pair hasPrefix:@"30"] || [pair hasPrefix:@"E"]) && val > 255) return nil;
        if (![pair hasPrefix:@"30"] && ![pair hasPrefix:@"80"]) psxControl = YES;
        [pairs addObject:pair];
        [lines addObject:[NSString stringWithFormat:@"%@ %@",
                          [pair substringToIndex:8],
                          [pair substringFromIndex:8]]];
    }
    if (lines.count == 0) return nil;

    if (psxControl) {
        NSUInteger pending = 0;
        for (NSString* pair in pairs) {
            if ([pair hasPrefix:@"30"] || [pair hasPrefix:@"80"]) {
                pending = 0;
                continue;
            }
            if ([pair hasPrefix:@"D"] || [pair hasPrefix:@"E"]) {
                if (pending != 0) return nil;
                pending = 1;
                continue;
            }
            if (pending == 2 || ![pair hasPrefix:@"5000"] ||
                std::strtoull([[pair substringWithRange:NSMakeRange(4, 2)] UTF8String], nullptr, 16) == 0 ||
                std::strtoull([[pair substringFromIndex:8] UTF8String], nullptr, 16) > 255) {
                return nil;
            }
            pending = 2;
        }
        if (pending != 0) return nil;
        NSString* atomic = [lines componentsJoinedByString:@"+"];
        return (atomic.length <= kBeetleMaxProgramBytes) ? @[ atomic ] : nil;
    }

    NSString* joined = [lines componentsJoinedByString:@"+"];
    if (joined.length <= kBeetleMaxProgramBytes) return @[ joined ];

    NSMutableArray<NSString*>* batches = [NSMutableArray array];
    NSMutableString* batch = [NSMutableString string];
    for (NSString* line in lines) {
        if (batch.length > 0 && batch.length + 1 + line.length > kBeetleMaxProgramBytes) {
            [batches addObject:[batch copy]];
            [batch setString:@""];
        }
        if (batch.length > 0) [batch appendString:@"+"];
        [batch appendString:line];
    }
    if (batch.length > 0) [batches addObject:[batch copy]];
    return batches.count > 0 ? batches : nil;
}

static NSString* _Nullable BMCNormalizePS1GameSharkCode(NSString* rawCode) {
    NSArray<NSString*>* batches = BMCNormalizePS1GameSharkBatches(rawCode);
    return batches.count > 0 ? [batches componentsJoinedByString:@"+"] : nil;
}

static NSArray<NSString*>* BMCExclusiveGroups(NSDictionary* record) {
    NSMutableOrderedSet<NSString*>* groups = [NSMutableOrderedSet orderedSet];
    NSString* single = BMCStr(record[@"exclusive_group"]);
    if (single.length > 0) [groups addObject:single];
    for (id g in BMCArr(record[@"exclusive_groups"])) {
        NSString* s = BMCStr(g);
        if (s.length > 0) [groups addObject:s];
    }
    return groups.array;
}

static BOOL BMCAcceptsUnifiedProgram(NSDictionary* program) {
    if (![program isKindOfClass:NSDictionary.class]) return NO;
    if (![BMCStr(program[@"status"]) isEqualToString:@"available"]) return NO;
    if (program[@"parameters"] != nil &&
        (![program[@"parameters"] isKindOfClass:NSArray.class] || [program[@"parameters"] count] > 0)) {
        return NO;
    }
    if (program[@"dependencies"] != nil && ![program[@"dependencies"] isKindOfClass:NSArray.class]) {
        return NO;
    }
    id profiles = program[@"activation_profiles"];
    if (profiles != nil) {
        if (![profiles isKindOfClass:NSArray.class] || [profiles count] == 0) return NO;
        BOOL hasBeetle = NO;
        for (id p in (NSArray*)profiles) {
            NSString* ps = BMCStr(p);
            if (ps.length == 0) return NO;
            if ([ps isEqualToString:@"mednafen_psx_hw"] || [ps isEqualToString:@"mednafen_psx"] ||
                [ps isEqualToString:@"beetle_psx_hw"] || [ps isEqualToString:@"beetle_metal"] ||
                [ps isEqualToString:@"libretro"]) {
                hasBeetle = YES;
            }
        }
        if (!hasBeetle) return NO;
    }
    if (![BMCStr(program[@"dialect"]) isEqualToString:@"ps1-gameshark"]) return NO;
    return BMCNormalizePS1GameSharkBatches(BMCStr(program[@"code"])) != nil;
}

static NSArray<NSDictionary*>* _Nullable BMCParseCHT(NSData* data) {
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
    if (!BMCMatches(countText, @"^[0-9]{1,4}$") || countText.integerValue > 4096) return nil;

    NSMutableArray<NSDictionary*>* out = [NSMutableArray array];
    for (NSInteger i = 0; i < countText.integerValue; ++i) {
        NSString* prefix = [NSString stringWithFormat:@"cheat%ld_", (long)i];
        NSString* code = values[[prefix stringByAppendingString:@"code"]] ?: @"";
        NSString* desc = values[[prefix stringByAppendingString:@"desc"]] ?: code;
        NSString* handler = values[[prefix stringByAppendingString:@"handler"]] ?: @"0";
        if (![handler isEqualToString:@"0"]) continue;
        if (code.length == 0 || desc.length == 0) continue;
        NSString* normalized = BMCNormalizePS1GameSharkCode(code);
        if (!normalized) continue;
        [out addObject:@{@"name": desc, @"code": normalized}];
    }
    return out;
}

/// Computes PlayStation 1 disc identity compatible with `NeoUnifiedCheatCatalog`:
/// `ps1-disc-serial` + first-track `md5`/`sha1`/`sha256`/`crc32` (for redump-disc matching).
static NSDictionary* _Nullable BMCComputePS1Identity(NSString* romPath,
                                                     NSString* romTitle,
                                                     NSString* _Nullable coreSerial,
                                                     NSString* cheatsDir) {
    NSString* resolved = BMCResolveIdentityContentPath(romPath);
    NSDictionary* before = [NSFileManager.defaultManager attributesOfItemAtPath:resolved error:nil];
    if (![before[NSFileType] isEqual:NSFileTypeRegular]) return nil;

    NSString* normCoreSerial = BMCNormalizeSerial(coreSerial);
    NSString* fingerprint = [NSString stringWithFormat:@"bmps1|%@|%@|%@|%@|%@",
                             resolved,
                             before[NSFileSize],
                             @([before[NSFileModificationDate] timeIntervalSince1970]),
                             before[NSFileSystemFileNumber],
                             normCoreSerial ?: @""];
    NSString* cacheKey = BMCSha256String(fingerprint);
    NSString* cacheFile = [[cheatsDir stringByAppendingPathComponent:@"Identity"]
        stringByAppendingPathComponent:[cacheKey stringByAppendingPathExtension:@"json"]];

    NSDictionary* cacheAttrs = [NSFileManager.defaultManager attributesOfItemAtPath:cacheFile error:nil];
    if (cacheAttrs && [cacheAttrs fileSize] <= 65536) {
        NSData* cachedData = [NSData dataWithContentsOfFile:cacheFile];
        id cachedObj = cachedData ? [NSJSONSerialization JSONObjectWithData:cachedData options:0 error:nil] : nil;
        if ([cachedObj isKindOfClass:NSDictionary.class] &&
            BMCStr(cachedObj[@"sha256"]).length == 64 &&
            [BMCStr(cachedObj[@"system"]) isEqualToString:@"psx"]) {
            NSMutableDictionary* res = [(NSDictionary*)cachedObj mutableCopy];
            if (romTitle.length > 0) res[@"title"] = romTitle;
            return res;
        }
    }

    NSString* serial = normCoreSerial ?: BMCReadPlayStationSerialAtPath(romPath) ?: @"";
    NSString* ext = resolved.pathExtension.lowercaseString;
    const BOOL isContainer = [@[@"zip", @"7z", @"chd", @"cso", @"pbp", @"m3u", @"cue"] containsObject:ext];

    NSInputStream* stream = [NSInputStream inputStreamWithFileAtPath:resolved];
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
        total += (unsigned long long)got;
    }
    const BOOL ok = (got == 0 && stream.streamError == nil && total > 0);
    [stream close];

    NSDictionary* after = [NSFileManager.defaultManager attributesOfItemAtPath:resolved error:nil];
    if (!ok || !BMCSameFileAttrs(before, after)) return nil;

    unsigned char md5Dig[CC_MD5_DIGEST_LENGTH];
    unsigned char sha1Dig[CC_SHA1_DIGEST_LENGTH];
    unsigned char sha256Dig[CC_SHA256_DIGEST_LENGTH];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CC_MD5_Final(md5Dig, &md5Ctx);
#pragma clang diagnostic pop
    CC_SHA1_Final(sha1Dig, &sha1Ctx);
    CC_SHA256_Final(sha256Dig, &sha256Ctx);

    NSString* md5Hex = BMCHex(md5Dig, sizeof(md5Dig));
    NSString* sha1Hex = BMCHex(sha1Dig, sizeof(sha1Dig));
    NSString* sha256Hex = BMCHex(sha256Dig, sizeof(sha256Dig));
    NSString* crcHex = [NSString stringWithFormat:@"%08lx", (unsigned long)crc];
    NSString* scope = isContainer ? @"container-file" : @"rom-full";

    NSMutableArray<NSDictionary*>* identities = [NSMutableArray arrayWithObjects:
        @{@"type": @"md5", @"value": md5Hex, @"scheme": scope},
        @{@"type": @"sha1", @"value": sha1Hex, @"scheme": scope},
        @{@"type": @"sha256", @"value": sha256Hex, @"scheme": scope},
        @{@"type": @"crc32", @"value": crcHex, @"scheme": scope},
        nil];
    if (serial.length > 0) {
        [identities addObject:@{@"type": @"serial", @"value": serial, @"scheme": @"ps1-disc-serial"}];
    }

    NSDictionary* identity = @{
        @"system": @"psx",
        @"console": @"psx",
        @"core": @"mednafen_psx_hw",
        @"title": romTitle.length > 0 ? romTitle : (romPath.lastPathComponent.stringByDeletingPathExtension ?: @"PlayStation"),
        @"serial": serial,
        @"md5": md5Hex,
        @"sha1": sha1Hex,
        @"sha256": sha256Hex,
        @"crc32": crcHex,
        @"identities": identities,
    };

    [NSFileManager.defaultManager createDirectoryAtPath:cacheFile.stringByDeletingLastPathComponent
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
    NSData* encoded = [NSJSONSerialization dataWithJSONObject:identity options:0 error:nil];
    if (encoded) [encoded writeToFile:cacheFile atomically:YES];
    return identity;
}

#pragma mark - Document Picker Helper

@interface BMCFileImportDelegate : NSObject <UIDocumentPickerDelegate>
@property(nonatomic, copy) void (^onPick)(NSArray<NSURL*>* urls);
@property(nonatomic, copy) void (^onFinish)(void);
@end

@implementation BMCFileImportDelegate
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

#pragma mark - BeetleMetalCheats

@interface BeetleMetalCheats ()
@property(nonatomic, strong, nullable) BMCFileImportDelegate* activePickerDelegate;
@end

@implementation BeetleMetalCheats {
    const NeoBeetleMetalAPI* _api;
    NeoBeetleMetalInstance* _instance;
    NSString* _romPath;
    NSString* _contentName;
    NSString* _romTitle;
    NSString* _discSerial;
    NSString* _cheatsDir;
    NSString* _localeTag;
    NSString* _storagePath;
    dispatch_queue_t _queue;

    NSMutableArray<NSMutableDictionary*>* _records;
    NSDictionary* _identity;
    BOOL _migratedLegacy;

    std::atomic<NSUInteger> _enabledCountAtomic;
    std::atomic<NSUInteger> _storedCountAtomic;
    std::atomic<bool> _invalidated;
    void (^_activeResumeHandler)(void);
}

- (instancetype)initWithCoreAPI:(const NeoBeetleMetalAPI*)api
                       instance:(NeoBeetleMetalInstance*)instance
                        romPath:(NSString*)romPath
                    contentName:(NSString*)contentName
                       romTitle:(NSString*)romTitle
                     discSerial:(nullable NSString*)discSerial
                      cheatsDir:(nullable NSString*)cheatsDir
                      localeTag:(nullable NSString*)localeTag {
    self = [super init];
    if (!self) return nil;
    _api = api;
    _instance = instance;
    _romPath = [romPath copy] ?: @"";
    _contentName = [contentName copy] ?: (_romPath.lastPathComponent.stringByDeletingPathExtension ?: @"ps1_game");
    _romTitle = [romTitle copy] ?: _contentName;
    _discSerial = [BMCNormalizeSerial(discSerial) copy] ?: @"";
    _cheatsDir = (cheatsDir.length > 0) ? [cheatsDir copy] : BMCDefaultCheatsDir();
    _localeTag = (localeTag.length > 0) ? [localeTag copy] : @"en";
    _storagePath = [[_cheatsDir stringByAppendingPathComponent:@"Beetle PSX HW"]
        stringByAppendingPathComponent:[BMCSanitizeFilename(_contentName) stringByAppendingPathExtension:@"json"]];
    _records = [NSMutableArray array];

    NSMutableArray<NSDictionary*>* initialIds = [NSMutableArray array];
    if (_discSerial.length > 0) {
        [initialIds addObject:@{@"type": @"serial", @"value": _discSerial, @"scheme": @"ps1-disc-serial"}];
    }
    _identity = @{
        @"system": @"psx",
        @"console": @"psx",
        @"core": @"mednafen_psx_hw",
        @"title": _romTitle,
        @"serial": _discSerial,
        @"identities": initialIds,
    };

    _enabledCountAtomic.store(0, std::memory_order_relaxed);
    _storedCountAtomic.store(0, std::memory_order_relaxed);
    _invalidated.store(false, std::memory_order_relaxed);

    _queue = dispatch_queue_create(
        "com.neogamelab.neostation.beetle_metal.cheats",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    dispatch_queue_set_specific(_queue, kBeetleCheatsQueueKey, kBeetleCheatsQueueKey, NULL);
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
    return [@"ps1gs:" stringByAppendingString:BMCSha256String(normalizedCode)];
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
        for (NSString* group in BMCExclusiveGroups(rec)) {
            if ([used containsObject:group]) return YES;
            [used addObject:group];
        }
    }
    return NO;
}

- (BOOL)applyEnabledCheatsLocked {
    if (_invalidated.load(std::memory_order_acquire) || !_api || !_instance) return NO;
    _api->cheat_reset(_instance);
    uint32_t idx = 0;
    for (NSDictionary* rec in _records) {
        if (![rec[@"enabled"] boolValue]) continue;
        NSArray<NSString*>* batches = BMCNormalizePS1GameSharkBatches(BMCStr(rec[@"code"]));
        if (batches.count == 0) return NO;
        for (NSString* prog in batches) {
            if (idx >= kBeetleMaxActiveBatches) return NO;
            _api->cheat_set(_instance, idx++, 1, prog.UTF8String);
        }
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
        if ([BMCStr(existing[@"key"]) isEqualToString:key]) {
            if (exclusiveGroups.count > 0) {
                NSMutableOrderedSet<NSString*>* merged = [NSMutableOrderedSet orderedSetWithArray:BMCExclusiveGroups(existing)];
                [merged addObjectsFromArray:exclusiveGroups];
                existing[@"exclusive_groups"] = merged.array;
            }
            if (detail.length > 0 && BMCStr(existing[@"detail"]).length == 0) {
                existing[@"detail"] = detail;
            }
            return existing;
        }
    }
    if (_records.count >= kBeetleMaxStoredCheats) return nil;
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
        NSArray* entries = nil;
        if ([parsed isKindOfClass:NSDictionary.class]) {
            _migratedLegacy = [parsed[@"migratedLegacy"] boolValue];
            entries = BMCArr(parsed[@"cheats"]);
        } else if ([parsed isKindOfClass:NSArray.class]) {
            // Backward compatibility with previous Beetle Metal / Libretro flat JSON array format.
            entries = (NSArray*)parsed;
        }
        for (id item in entries) {
            if (![item isKindOfClass:NSDictionary.class]) continue;
            NSString* norm = BMCNormalizePS1GameSharkCode(BMCStr(item[@"code"]));
            if (!norm) continue;
            const BOOL enabled = allowAutoEnable && [item[@"enabled"] boolValue];
            [self upsertRecordLockedWithName:BMCStr(item[@"name"])
                              normalizedCode:norm
                                      detail:BMCStr(item[@"detail"])
                             exclusiveGroups:BMCExclusiveGroups(item)
                                     enabled:enabled];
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
    NSString* sha256 = BMCStr(_identity[@"sha256"]);
    if (sha256.length != 64) {
        [self saveLocked];
        return;
    }
    BOOL addedAny = NO;
    for (NSString* coreId in @[@"mednafen_psx_hw", @"mednafen_psx"]) {
        NSString* key = BMCSha256String([NSString stringWithFormat:@"psx|%@|%@", coreId, sha256]);
        NSString* path = [[_cheatsDir stringByAppendingPathComponent:@"Games"]
            stringByAppendingPathComponent:[key stringByAppendingPathExtension:@"json"]];
        NSDictionary* attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
        if (!attrs || [attrs fileSize] > 8u * 1024u * 1024u) continue;
        NSData* data = [NSData dataWithContentsOfFile:path];
        id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (![parsed isKindOfClass:NSDictionary.class]) continue;
        for (id item in BMCArr(parsed[@"cheats"])) {
            if (![item isKindOfClass:NSDictionary.class]) continue;
            const BOOL isUnified = [BMCStr(item[@"source"]) isEqualToString:@"RewindBox Unified"] ||
                                   [item[@"programIDs"] isKindOfClass:NSArray.class];
            const BOOL wasSelected = [item[@"selected"] boolValue];
            if (isUnified && !wasSelected) continue;
            NSString* norm = BMCNormalizePS1GameSharkCode(BMCStr(item[@"code"]));
            if (!norm) continue;
            const NSUInteger before = _records.count;
            [self upsertRecordLockedWithName:BMCStr(item[@"name"])
                              normalizedCode:norm
                                      detail:BMCStr(item[@"source"]).length > 0 ? BMCStr(item[@"source"]) : @"Beetle PSX"
                             exclusiveGroups:BMCExclusiveGroups(item)
                                     enabled:NO];
            if (_records.count > before) addedAny = YES;
        }
    }
    [self syncCountsLocked];
    if (addedAny || _records.count > 0) {
        [self saveLocked];
    }
}

- (void)updateDiscSerial:(nullable NSString*)discSerial {
    NSString* norm = BMCNormalizeSerial(discSerial);
    if (norm.length == 0) return;
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(_queue, ^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s || s->_invalidated.load(std::memory_order_acquire)) return;
        if ([s->_discSerial isEqualToString:norm]) return;
        s->_discSerial = [norm copy];
        NSMutableDictionary* idCopy = [s->_identity mutableCopy] ?: [NSMutableDictionary dictionary];
        idCopy[@"serial"] = norm;
        NSMutableArray* ids = [BMCArr(idCopy[@"identities"]) mutableCopy];
        BOOL hasSerial = NO;
        for (NSDictionary* entry in ids) {
            if ([BMCStr(entry[@"scheme"]) isEqualToString:@"ps1-disc-serial"] &&
                [BMCStr(entry[@"value"]) isEqualToString:norm]) {
                hasSerial = YES;
                break;
            }
        }
        if (!hasSerial) {
            [ids addObject:@{@"type": @"serial", @"value": norm, @"scheme": @"ps1-disc-serial"}];
        }
        idCopy[@"identities"] = ids;
        s->_identity = idCopy;
        [s notifyChangedOnMain];
    });
}

- (BOOL)prepareOnBootAllowAutoEnable:(BOOL)allowAutoEnable {
    __block BOOL anyEnabled = NO;
    dispatch_sync(_queue, ^{
        if (self->_invalidated.load(std::memory_order_acquire)) return;
        [self loadOwnStoreLockedAllowAutoEnable:allowAutoEnable];
        if (!allowAutoEnable) {
            if (self->_api && self->_instance) self->_api->cheat_reset(self->_instance);
        } else if (self->_enabledCountAtomic.load(std::memory_order_relaxed) > 0) {
            if (![self applyEnabledCheatsLocked]) {
                for (NSMutableDictionary* rec in self->_records) rec[@"enabled"] = @NO;
                if (self->_api && self->_instance) self->_api->cheat_reset(self->_instance);
                [self syncCountsLocked];
                [self saveLocked];
            }
        }
        anyEnabled = (self->_enabledCountAtomic.load(std::memory_order_relaxed) > 0);
    });

    // Compute exact PS1 disc serial + track hashes asynchronously off the main thread.
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(_queue, ^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s || s->_invalidated.load(std::memory_order_acquire)) return;
        NSDictionary* computed = BMCComputePS1Identity(s->_romPath, s->_romTitle, s->_discSerial, s->_cheatsDir);
        if (computed) {
            NSMutableDictionary* merged = [computed mutableCopy];
            if (BMCStr(merged[@"serial"]).length == 0 && s->_discSerial.length > 0) {
                merged[@"serial"] = s->_discSerial;
                NSMutableArray* ids = [BMCArr(merged[@"identities"]) mutableCopy];
                [ids addObject:@{@"type": @"serial", @"value": s->_discSerial, @"scheme": @"ps1-disc-serial"}];
                merged[@"identities"] = ids;
            }
            s->_identity = merged;
        }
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
            if (s->_api && s->_instance) s->_api->cheat_reset(s->_instance);
            return;
        }
        [s applyEnabledCheatsLocked];
    });
}

- (void)disableAllCheatsWithCompletion:(nullable void (^)(void))completion {
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(_queue, ^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s || s->_invalidated.load(std::memory_order_acquire)) {
            if (completion) dispatch_async(dispatch_get_main_queue(), completion);
            return;
        }
        for (NSMutableDictionary* rec in s->_records) rec[@"enabled"] = @NO;
        if (s->_api && s->_instance) s->_api->cheat_reset(s->_instance);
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
            @"key": BMCStr(rec[@"key"]),
            @"name": BMCStr(rec[@"name"]),
            @"enabled": @([rec[@"enabled"] boolValue]),
            @"detail": BMCStr(rec[@"detail"]),
        }];
    }
    const BOOL hardcore = [self isHardcoreBlocked];
    NSString* help = hardcore
        ? BMCLoc(_localeTag,
                 @"Les codes de triche sont bloqués en mode RetroAchievements Hardcore.",
                 @"Cheats are blocked while RetroAchievements Hardcore mode is active.")
        : BMCLoc(_localeTag,
                 @"Codes GameShark PlayStation appliqués immédiatement. Sauvegardez avant d'activer un code.",
                 @"PlayStation GameShark codes apply immediately. Save your progress before enabling codes.");
    return @{
        @"identity": _identity ?: @{},
        @"items": items,
        @"available": @(!_invalidated.load(std::memory_order_acquire) && _api != nullptr && _instance != nullptr),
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
            return [NSError errorWithDomain:@"NeoStation.BeetleMetalCheats"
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
            if (!BMCAcceptsUnifiedProgram(rawProg)) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (completion) completion(nil, makeErr(@"Unsupported PS1 GameShark program"));
                });
                return;
            }
            NSString* norm = BMCNormalizePS1GameSharkCode(BMCStr(rawProg[@"code"]));
            if (!norm) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (completion) completion(nil, makeErr(@"Invalid PS1 GameShark code"));
                });
                return;
            }
            for (NSString* g in BMCExclusiveGroups(rawProg)) {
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

        NSString* combined = BMCNormalizePS1GameSharkCode([codeParts componentsJoinedByString:@"+"]);
        if (!combined) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(nil, makeErr(@"Combined PS1 GameShark program could not be validated"));
            });
            return;
        }

        NSDictionary* primary = programs.lastObject;
        NSString* name = BMCStr(primary[@"name"]);
        NSString* detail = BMCStr(game[@"revision"]).length > 0
            ? [NSString stringWithFormat:@"%@ · %@", BMCStr(game[@"title"]), BMCStr(game[@"revision"])]
            : BMCStr(game[@"title"]);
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
            @"key": BMCStr(rec[@"key"]),
            @"name": BMCStr(rec[@"name"]),
            @"enabled": @([rec[@"enabled"] boolValue]),
            @"detail": BMCStr(rec[@"detail"]),
        };
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(item, nil);
        });
    });
}

- (void)setCheatItem:(NSDictionary*)item
             enabled:(BOOL)enabled
          completion:(void (^)(BOOL success))completion {
    NSString* key = BMCStr(item[@"key"]);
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
            if ([BMCStr(rec[@"key"]) isEqualToString:key]) {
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
        alertControllerWithTitle:BMCLoc(_localeTag, @"Ajouter un code GameShark PS1", @"Add PS1 GameShark Code")
                         message:BMCLoc(_localeTag,
                                        @"Format PlayStation : paires 8+4 hexadécimales (ex. 80012340 0063). Plusieurs lignes séparées par « + » ou retour à la ligne.",
                                        @"PlayStation format: 8+4 hex pairs (e.g. 80012340 0063). Separate multiple lines with '+' or spaces.")
                  preferredStyle:UIAlertControllerStyleAlert];
    alert.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;

    [alert addTextFieldWithConfigurationHandler:^(UITextField* tf) {
        tf.placeholder = BMCLoc(self->_localeTag, @"Nom du code (ex. Vies infinies)", @"Cheat name (e.g. Infinite Lives)");
        tf.autocapitalizationType = UITextAutocapitalizationTypeSentences;
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField* tf) {
        tf.placeholder = @"80012340 0063";
        tf.autocapitalizationType = UITextAutocapitalizationTypeAllCharacters;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.spellCheckingType = UITextSpellCheckingTypeNo;
        tf.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightRegular];
    }];

    __weak __typeof__(self) weakSelf = self;
    __weak NeoUnifiedCheatList* weakList = list;
    __weak UIAlertController* weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:BMCLoc(_localeTag, @"Annuler", @"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:BMCLoc(_localeTag, @"Ajouter", @"Add")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction* action) {
        (void)action;
        __strong __typeof__(weakSelf) s = weakSelf;
        __strong UIAlertController* a = weakAlert;
        if (!s || !a || s->_invalidated.load(std::memory_order_acquire)) return;
        NSString* name = [a.textFields[0].text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
        NSString* rawCode = a.textFields[1].text ?: @"";
        NSString* normalized = BMCNormalizePS1GameSharkCode(rawCode);
        if (!normalized) {
            UIAlertController* errAlert = [UIAlertController
                alertControllerWithTitle:BMCLoc(s->_localeTag, @"Code invalide", @"Invalid Code")
                                 message:BMCLoc(s->_localeTag,
                                                @"Le code doit contenir des paires GameShark PS1 valides (8 + 4 chiffres hexadécimaux : 30/80/D0-D3/E0-E3/50).",
                                                @"The code must consist of valid PS1 GameShark pairs (8 + 4 hex digits: 30/80/D0-D3/E0-E3/50).")
                          preferredStyle:UIAlertControllerStyleAlert];
            errAlert.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
            [errAlert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
            [presenter presentViewController:errAlert animated:YES completion:nil];
            return;
        }
        dispatch_async(s->_queue, ^{
            if (s->_invalidated.load(std::memory_order_acquire)) return;
            NSString* finalName = name.length > 0 ? name : BMCLoc(s->_localeTag, @"Code personnalisé", @"Custom Cheat");
            [s upsertRecordLockedWithName:finalName
                           normalizedCode:normalized
                                   detail:BMCLoc(s->_localeTag, @"GameShark personnalisé", @"Custom GameShark")
                          exclusiveGroups:@[]
                                  enabled:NO];
            [s syncCountsLocked];
            [s saveLocked];
            [s notifyChangedOnMain];
            dispatch_async(dispatch_get_main_queue(), ^{
                NeoUnifiedCheatList* curList = weakList;
                if (curList) {
                    curList.navigationItem.prompt = BMCLoc(s->_localeTag,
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
    BMCFileImportDelegate* del = [[BMCFileImportDelegate alloc] init];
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
                NSArray<NSDictionary*>* entries = data ? BMCParseCHT(data) : nil;
                if (!entries) {
                    parseFailed = YES;
                    continue;
                }
                NSString* srcName = url.lastPathComponent ?: @"CHT";
                for (NSDictionary* entry in entries) {
                    const NSUInteger before = s->_records.count;
                    [s upsertRecordLockedWithName:BMCStr(entry[@"name"])
                                   normalizedCode:BMCStr(entry[@"code"])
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
                        BMCLoc(s->_localeTag, @"%lu code(s) importé(s) (désactivés).", @"%lu cheat(s) imported (disabled)."),
                        (unsigned long)importedCount];
                } else {
                    curList.navigationItem.prompt = BMCLoc(s->_localeTag,
                        parseFailed ? @"Impossible de lire ce fichier .cht." : @"Aucun nouveau code GameShark PS1 trouvé.",
                        parseFailed ? @"Could not parse this .cht file." : @"No new PS1 GameShark codes found.");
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
        NSDictionary* identity = [s->_identity copy] ?: @{@"system": @"psx", @"title": s->_romTitle ?: @""};
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong __typeof__(weakSelf) strong = weakSelf;
            if (!strong || strong->_invalidated.load(std::memory_order_acquire)) return;
            [NeoUnifiedCheatBrowser presentFrom:presenter
                                       identity:identity
                                         engine:@"libretro"
                                         locale:strong->_localeTag
                                        accepts:^BOOL(NSDictionary* program) {
                return BMCAcceptsUnifiedProgram(program);
            }
                                  importHandler:^(NSDictionary* game, NSArray* programs, void (^completion)(NSError* _Nullable)) {
                __strong __typeof__(weakSelf) owner = weakSelf;
                if (!owner) {
                    completion([NSError errorWithDomain:@"NeoStation.BeetleMetalCheats" code:1 userInfo:nil]);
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
        alertControllerWithTitle:BMCLoc(_localeTag, @"Importer / gérer les codes", @"Import / Manage Cheats")
                         message:nil
                  preferredStyle:UIAlertControllerStyleActionSheet];
    sheet.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;

    __weak __typeof__(self) weakSelf = self;
    __weak NeoUnifiedCheatList* weakList = list;

    [sheet addAction:[UIAlertAction actionWithTitle:BMCLoc(_localeTag, @"Saisir un code GameShark PS1", @"Enter PS1 GameShark Code")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction* action) {
        (void)action;
        NeoUnifiedCheatList* cur = weakList;
        if (cur) [weakSelf presentManualEntryFrom:presenter list:cur];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:BMCLoc(_localeTag, @"Importer un fichier .cht", @"Import .cht File")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction* action) {
        (void)action;
        NeoUnifiedCheatList* cur = weakList;
        if (cur) [weakSelf presentCHTImporterFrom:presenter list:cur];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:BMCLoc(_localeTag, @"Parcourir tout le catalogue PS1", @"Browse Full PS1 Catalogue")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction* action) {
        (void)action;
        NeoUnifiedCheatList* cur = weakList;
        if (cur) [weakSelf presentCatalogBrowserFrom:presenter list:cur];
    }]];

    const NSUInteger active = self.enabledCount;
    if (active > 0) {
        NSString* disableTitle = [NSString stringWithFormat:
            BMCLoc(_localeTag, @"Désactiver tous les codes (%lu)", @"Disable All Cheats (%lu)"),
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

    [sheet addAction:[UIAlertAction actionWithTitle:BMCLoc(_localeTag, @"Annuler", @"Cancel")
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

- (UIViewController*)makeCheatListViewControllerWithResumeHandler:(nullable void (^)(void))onResume {
    _activeResumeHandler = [onResume copy];
    NeoUnifiedCheatList* list = [[NeoUnifiedCheatList alloc] init];
    list.locale = _localeTag;
    list.engine = @"libretro";
    list.title = BMCLoc(_localeTag, @"Codes de triche", @"Cheats");
    if (onResume) {
        list.navigationItem.rightBarButtonItem =
            [[UIBarButtonItem alloc] initWithTitle:BMCLoc(_localeTag, @"Reprendre", @"Resume")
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
        return BMCAcceptsUnifiedProgram(program);
    };

    list.install = ^(NSDictionary* game, NSArray* programs, void (^done)(NSDictionary* _Nullable, NSError* _Nullable)) {
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s) {
            done(nil, [NSError errorWithDomain:@"NeoStation.BeetleMetalCheats" code:1 userInfo:nil]);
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

    __unsafe_unretained BeetleMetalCheats* rawSelf = self;
    dispatch_block_t detach = ^{
        rawSelf->_api = nullptr;
        rawSelf->_instance = nullptr;
    };
    if (dispatch_get_specific(kBeetleCheatsQueueKey) == kBeetleCheatsQueueKey) {
        detach();
    } else if (_queue != nil) {
        dispatch_sync(_queue, detach);
    }
}

@end
