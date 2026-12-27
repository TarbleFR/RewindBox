// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Native PlayStation 1 RetroAchievements client (rcheevos v12.5.0) for
// BeetleMetalCore.framework. Evaluates PlayStation MainRAM (0x000000..0x1FFFFF)
// through NeoBeetleMetalAPI::get_main_ram() on a private serial queue and
// synchronously drains before unload_game() so freed RAM is never accessed.

#import "BeetleMetalAchievements.h"
#import "BeetleMetalLocalization.h"

#import <achievement_translation/RBAchievementTranslation.h>
#import <retro_achievements_session/RBRASession.h>

#include <atomic>
#include <cctype>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dirent.h>
#include <limits.h>
#include <mutex>
#include <strings.h>
#include <zlib.h>

#include "rc_api_request.h"
#include "rc_client.h"
#include "rc_consoles.h"
#include "rc_error.h"
#include "rc_hash.h"

static void* const kBeetleMetalRAQueueKey = (void*)&kBeetleMetalRAQueueKey;

static NSString* BMRAString(const char* text) {
    if (text == NULL) return @"";
    return [NSString stringWithUTF8String:text] ?: @"";
}

static BOOL BMRAIsValidMd5Hex(NSString* hash) {
    if (![hash isKindOfClass:NSString.class] || hash.length != 32) return NO;
    const char* s = hash.UTF8String;
    if (s == NULL) return NO;
    for (int i = 0; i < 32; ++i) {
        const char c = s[i];
        const BOOL hex = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
        if (!hex) return NO;
    }
    return YES;
}

@interface BeetleMetalAchievements ()
- (void)beginIdentifyOnQueue;
- (void)tickOnQueue;
- (void)refreshSummaryLocked;
- (void)publishState;
- (void)failWithCode:(NSString*)code;
- (void)note:(NSString*)event detail:(NSString*)detail;
@end

@implementation BeetleMetalAchievements {
    NSDictionary* _configuration;
    const NeoBeetleMetalAPI* _api;
    NeoBeetleMetalInstance* _instance;
    NSString* _romPath;
    NSString* _preHashHint;
    dispatch_queue_t _queue;
    dispatch_source_t _tickTimer;
    std::mutex _clientMutex;
    rc_client_t* _client;
    NSLock* _responseLock;
    NSURLSession* _urlSession;
    NSString* _userAgent;
    NSString* _errorCode;
    BOOL _started;
    BOOL _loadStarted;
    BOOL _triedFileFallback;
    uint32_t _idleDivider;
    std::atomic<bool> _shutdown;
    std::atomic<bool> _failed;
    std::atomic<bool> _paused;
    std::atomic<bool> _loggedIn;
    std::atomic<bool> _gameReady;
    std::atomic<bool> _evaluated;
    std::atomic<bool> _active;
    std::atomic<bool> _hardcoreActive;
    std::atomic<bool> _restrictions;
    std::atomic<uint64_t> _generation;
    std::atomic<unsigned> _total;
    std::atomic<unsigned> _unlockedCount;
    std::atomic<unsigned> _gameId;
    std::atomic<uint64_t> _framesProcessed;
}

#pragma mark - Standalone PS1 Disc Hash Reader (M3U / APFS CI / PBP / CCD / renamed CUE)

namespace {

constexpr uint32_t kBMRACdSectorBytes = 2352u;
constexpr uint32_t kBMRAPbpBlockSectors = 16u;
constexpr uint32_t kBMRAPbpBlockBytes = kBMRAPbpBlockSectors * kBMRACdSectorBytes;
constexpr uint32_t kBMRAPbpMaxBlocks = 22500u;
constexpr uint32_t kBMRAPbpIndexBase = 0x4000u;
constexpr uint32_t kBMRAPbpImageBase = 0x100000u;
constexpr uint32_t kBMRAPbpEntryBytes = 32u;

enum {
    kBMRATrackDefault = 1,
    kBMRATrackPbp = 2,
    kBMRATrackCcd = 3,
};

struct BMRADiscTrack {
    int kind = 0;
    void* inner = nullptr;
    rc_hash_cdreader_t fallback{};
    FILE* file = nullptr;
    uint32_t lba_start = 0;
    uint32_t units = 0;
    int audio = 0;
    int ccd_mode = 2;
    uint64_t pbp_image_base = 0;
    uint32_t block_count = 0;
    uint32_t cached_block = UINT32_MAX;
    uint32_t cached_length = 0;
    uint32_t* pbp_offsets = nullptr;
    uint16_t* pbp_sizes = nullptr;
    uint8_t* block = nullptr;
    uint8_t* packed = nullptr;
    uint32_t packed_capacity = 0;
};

static uint32_t BMRALe32(const uint8_t* b) {
    return (uint32_t)b[0] | ((uint32_t)b[1] << 8) | ((uint32_t)b[2] << 16) | ((uint32_t)b[3] << 24);
}

static uint16_t BMRALe16(const uint8_t* b) {
    return (uint16_t)((uint16_t)b[0] | ((uint16_t)b[1] << 8));
}

static bool BMRAHasExt(const char* path, const char* ext) {
    if (!path || !ext) return false;
    const size_t len = std::strlen(path);
    const size_t elen = std::strlen(ext);
    if (len <= elen + 1 || path[len - elen - 1] != '.') return false;
    return strcasecmp(path + len - elen, ext) == 0;
}

static bool BMRAIsSpecialOrFirstTrack(uint32_t track) {
    return track == 1 || track == RC_HASH_CDTRACK_FIRST_DATA ||
           track == RC_HASH_CDTRACK_LAST || track == RC_HASH_CDTRACK_LARGEST;
}

static bool BMRAResolvePathCI(const char* path, char* out, size_t outSize) {
    if (!path || !*path || !out || outSize == 0) return false;
    if (FILE* probe = std::fopen(path, "rb")) {
        std::fclose(probe);
        const size_t len = std::strlen(path);
        if (len + 1 > outSize) return false;
        std::memcpy(out, path, len + 1);
        return true;
    }
    const char* slash = std::strrchr(path, '/');
    char dirBuf[PATH_MAX];
    const char* targetName = nullptr;
    size_t dirLen = 0;
    if (slash) {
        dirLen = (size_t)(slash - path);
        if (dirLen == 0) {
            dirBuf[0] = '/';
            dirBuf[1] = '\0';
            dirLen = 1;
        } else if (dirLen >= sizeof(dirBuf)) {
            return false;
        } else {
            std::memcpy(dirBuf, path, dirLen);
            dirBuf[dirLen] = '\0';
        }
        targetName = slash + 1;
    } else {
        dirBuf[0] = '.';
        dirBuf[1] = '\0';
        targetName = path;
    }
    if (!*targetName) return false;
    DIR* dir = opendir(dirBuf);
    if (!dir) return false;
    struct dirent* entry = nullptr;
    while ((entry = readdir(dir)) != nullptr) {
        if (strcasecmp(entry->d_name, targetName) == 0) {
            const size_t nameLen = std::strlen(entry->d_name);
            bool ok = false;
            if (slash) {
                const size_t needSep = (dirLen == 1 && dirBuf[0] == '/') ? 0 : 1;
                if (dirLen + needSep + nameLen + 1 <= outSize) {
                    std::memcpy(out, dirBuf, dirLen);
                    if (needSep) out[dirLen] = '/';
                    std::memcpy(out + dirLen + needSep, entry->d_name, nameLen + 1);
                    ok = true;
                }
            } else if (nameLen + 1 <= outSize) {
                std::memcpy(out, entry->d_name, nameLen + 1);
                ok = true;
            }
            closedir(dir);
            return ok;
        }
    }
    closedir(dir);
    return false;
}

static FILE* BMRAFopenCI(const char* path) {
    if (!path || !*path) return nullptr;
    if (FILE* fp = std::fopen(path, "rb")) return fp;
    char resolved[PATH_MAX];
    if (!BMRAResolvePathCI(path, resolved, sizeof(resolved))) return nullptr;
    return std::fopen(resolved, "rb");
}

static bool BMRAResolvePlaylist(const char* path, char* out, size_t outSize) {
    if (!path || !out || outSize == 0 || !BMRAHasExt(path, "m3u")) return false;
    FILE* fp = BMRAFopenCI(path);
    if (!fp) return false;
    char buf[4096];
    const size_t n = std::fread(buf, 1, sizeof(buf) - 1, fp);
    std::fclose(fp);
    buf[n] = '\0';
    char* p = buf;
    if (n >= 3 && (uint8_t)p[0] == 0xEF && (uint8_t)p[1] == 0xBB && (uint8_t)p[2] == 0xBF) p += 3;
    char* line = nullptr;
    size_t len = 0;
    for (;;) {
        while (*p == '\r' || *p == '\n' || *p == ' ' || *p == '\t') ++p;
        if (!*p) return false;
        if (*p == '#') {
            while (*p && *p != '\n') ++p;
            continue;
        }
        line = p;
        while (*p && *p != '\n') ++p;
        char* next = p;
        *p = '\0';
        if (char* pipe = std::strchr(line, '|')) *pipe = '\0';
        len = std::strlen(line);
        while (len > 0 && std::isspace((unsigned char)line[len - 1])) line[--len] = '\0';
        if (len > 0) break;
        p = (next < buf + n) ? (next + 1) : next;
    }
    for (size_t i = 0; i < len; ++i) {
        if (line[i] == '\\') line[i] = '/';
    }
    char candidate[PATH_MAX];
    const bool isAbs = (line[0] == '/' || line[0] == '\\' ||
                        (std::isalpha((unsigned char)line[0]) && line[1] == ':' && (line[2] == '\\' || line[2] == '/')));
    if (isAbs) {
        if (len + 1 > sizeof(candidate)) return false;
        std::memcpy(candidate, line, len + 1);
    } else {
        const char* slash = std::strrchr(path, '/');
        const size_t dirLen = slash ? (size_t)(slash - path + 1) : 0;
        if (dirLen + len + 1 > sizeof(candidate)) return false;
        if (dirLen > 0) std::memcpy(candidate, path, dirLen);
        std::memcpy(candidate + dirLen, line, len + 1);
    }
    if (BMRAResolvePathCI(candidate, out, outSize)) return true;
    const size_t clen = std::strlen(candidate);
    if (clen + 1 > outSize) return false;
    std::memcpy(out, candidate, clen + 1);
    return true;
}

static void BMRACloseTrackStruct(BMRADiscTrack* track) {
    if (!track) return;
    if (track->kind == kBMRATrackDefault && track->inner && track->fallback.close_track) {
        track->fallback.close_track(track->inner);
    }
    if (track->file) std::fclose(track->file);
    std::free(track->pbp_offsets);
    std::free(track->pbp_sizes);
    std::free(track->block);
    std::free(track->packed);
    std::free(track);
}

static void* BMRAFileOpen(const char* path) { return BMRAFopenCI(path); }
static void BMRAFileSeek(void* handle, int64_t offset, int origin) {
    if (handle) fseeko((FILE*)handle, (off_t)offset, origin);
}
static int64_t BMRAFileTell(void* handle) {
    return handle ? (int64_t)ftello((FILE*)handle) : 0;
}
static size_t BMRAFileRead(void* handle, void* buffer, size_t bytes) {
    return (handle && buffer && bytes > 0) ? std::fread(buffer, 1, bytes, (FILE*)handle) : 0;
}
static void BMRAFileClose(void* handle) {
    if (handle) std::fclose((FILE*)handle);
}

static BMRADiscTrack* BMRAOpenPbp(const char* path, uint32_t trackNumber) {
    if (!BMRAIsSpecialOrFirstTrack(trackNumber)) return nullptr;
    auto* track = (BMRADiscTrack*)std::calloc(1, sizeof(BMRADiscTrack));
    if (!track) return nullptr;
    track->kind = kBMRATrackPbp;
    track->cached_block = UINT32_MAX;
    track->file = BMRAFopenCI(path);
    if (!track->file) { BMRACloseTrackStruct(track); return nullptr; }
    off_t endPos = 0;
    if (fseeko(track->file, 0, SEEK_END) != 0 || (endPos = ftello(track->file)) < 0) {
        BMRACloseTrackStruct(track);
        return nullptr;
    }
    const uint64_t fileSize = (uint64_t)endPos;
    uint8_t header[40], sig[12], check[4], entry[kBMRAPbpEntryBytes];
    if (fileSize < sizeof(header) || fseeko(track->file, 0, SEEK_SET) != 0 ||
        std::fread(header, 1, sizeof(header), track->file) != sizeof(header) ||
        std::memcmp(header, "\0PBP", 4) != 0) {
        BMRACloseTrackStruct(track);
        return nullptr;
    }
    const uint64_t psar = (uint64_t)BMRALe32(header + 0x24);
    uint64_t psiso = psar;
    if (fileSize <= psar || fileSize - psar < sizeof(sig) ||
        fseeko(track->file, (off_t)psar, SEEK_SET) != 0 ||
        std::fread(sig, 1, sizeof(sig), track->file) != sizeof(sig)) {
        BMRACloseTrackStruct(track);
        return nullptr;
    }
    if (std::memcmp(sig, "PSTITLEIMG00", 12) == 0) {
        if (fileSize - psar < 0x204 || fseeko(track->file, (off_t)(psar + 0x200), SEEK_SET) != 0 ||
            std::fread(check, 1, 4, track->file) != 4 || std::memcmp(check, "\0PGD", 4) == 0) {
            BMRACloseTrackStruct(track);
            return nullptr;
        }
        const uint32_t disc0 = BMRALe32(check);
        if (disc0 == 0 || (uint64_t)disc0 > fileSize - psar) { BMRACloseTrackStruct(track); return nullptr; }
        psiso = psar + (uint64_t)disc0;
        if (fileSize - psiso < sizeof(sig) || fseeko(track->file, (off_t)psiso, SEEK_SET) != 0 ||
            std::fread(sig, 1, sizeof(sig), track->file) != sizeof(sig)) {
            BMRACloseTrackStruct(track);
            return nullptr;
        }
    }
    if (std::memcmp(sig, "PSISOIMG0000", 12) != 0 || fileSize - psiso < (uint64_t)kBMRAPbpImageBase ||
        fseeko(track->file, (off_t)(psiso + 0x400), SEEK_SET) != 0 ||
        std::fread(check, 1, 4, track->file) != 4 || std::memcmp(check, "\0PGD", 4) == 0) {
        BMRACloseTrackStruct(track);
        return nullptr;
    }
    const uint64_t imageBase = psiso + (uint64_t)kBMRAPbpImageBase;
    const uint64_t avail = fileSize - imageBase;
    track->pbp_image_base = imageBase;
    track->pbp_offsets = (uint32_t*)std::malloc(kBMRAPbpMaxBlocks * sizeof(uint32_t));
    track->pbp_sizes = (uint16_t*)std::malloc(kBMRAPbpMaxBlocks * sizeof(uint16_t));
    track->block = (uint8_t*)std::malloc(kBMRAPbpBlockBytes);
    if (!track->pbp_offsets || !track->pbp_sizes || !track->block ||
        fseeko(track->file, (off_t)(psiso + (uint64_t)kBMRAPbpIndexBase), SEEK_SET) != 0) {
        BMRACloseTrackStruct(track);
        return nullptr;
    }
    uint32_t count = 0;
    for (uint32_t i = 0; i < kBMRAPbpMaxBlocks; ++i) {
        if (std::fread(entry, 1, sizeof(entry), track->file) != sizeof(entry)) break;
        const uint32_t off = BMRALe32(entry);
        const uint16_t sz = BMRALe16(entry + 4);
        if (sz == 0) break;
        if (sz > kBMRAPbpBlockBytes || (uint64_t)off > avail || (uint64_t)sz > avail - off) {
            BMRACloseTrackStruct(track);
            return nullptr;
        }
        track->pbp_offsets[count] = off;
        track->pbp_sizes[count] = sz;
        ++count;
    }
    if (count == 0) { BMRACloseTrackStruct(track); return nullptr; }
    track->block_count = count;
    track->units = count * kBMRAPbpBlockSectors;
    return track;
}

static size_t BMRAReadPbp(BMRADiscTrack* track, uint32_t sector, uint8_t* out, size_t requested) {
    static const uint8_t kSync[12] = {0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00};
    size_t total = 0;
    while (requested > 0 && sector < track->units) {
        const uint32_t blk = sector / kBMRAPbpBlockSectors;
        const uint32_t within = (sector % kBMRAPbpBlockSectors) * kBMRACdSectorBytes;
        if (blk != track->cached_block) {
            track->cached_block = UINT32_MAX;
            const uint32_t sz = track->pbp_sizes[blk];
            if (fseeko(track->file, (off_t)(track->pbp_image_base + track->pbp_offsets[blk]), SEEK_SET) != 0) break;
            if (sz == kBMRAPbpBlockBytes) {
                if (std::fread(track->block, 1, kBMRAPbpBlockBytes, track->file) != kBMRAPbpBlockBytes) break;
                track->cached_length = kBMRAPbpBlockBytes;
            } else {
                if (sz > track->packed_capacity) {
                    auto* p = (uint8_t*)std::realloc(track->packed, sz);
                    if (!p) break;
                    track->packed = p;
                    track->packed_capacity = sz;
                }
                if (std::fread(track->packed, 1, sz, track->file) != sz) break;
                z_stream strm{};
                if (inflateInit2(&strm, -15) != Z_OK) break;
                strm.next_in = track->packed;
                strm.avail_in = sz;
                strm.next_out = track->block;
                strm.avail_out = kBMRAPbpBlockBytes;
                const int rc = inflate(&strm, Z_FINISH);
                track->cached_length = kBMRAPbpBlockBytes - strm.avail_out;
                inflateEnd(&strm);
                if (rc != Z_STREAM_END || track->cached_length == 0) break;
            }
            track->cached_block = blk;
        }
        if (within + kBMRACdSectorBytes > track->cached_length) break;
        const uint8_t* raw = track->block + within;
        const size_t off = std::memcmp(raw, kSync, sizeof(kSync)) == 0 ? (raw[15] == 2 ? 24 : 16) : 24;
        const size_t chunk = requested < 2048 ? requested : 2048;
        std::memcpy(out, raw + off, chunk);
        out += chunk;
        total += chunk;
        requested -= chunk;
        ++sector;
    }
    return total;
}

static bool BMRACcdParseInt(const char* val, int* out) {
    if (!val || !*val) return false;
    while (std::isspace((unsigned char)*val)) ++val;
    char* end = nullptr;
    const long parsed = (val[0] == '0' && (val[1] == 'x' || val[1] == 'X'))
                            ? std::strtol(val + 2, &end, 16)
                            : std::strtol(val, &end, 10);
    if (end == val) return false;
    *out = (int)parsed;
    return true;
}

static BMRADiscTrack* BMRAOpenCcd(const char* path, uint32_t trackNumber) {
    struct Entry { int point = 0; bool has = false; bool isData = false; uint32_t lba = 0; int mode = 2; bool hasMode = false; };
    Entry entries[100];
    FILE* ccd = BMRAFopenCI(path);
    if (!ccd) return nullptr;
    char line[512];
    bool inEntry = false, inTrack = false;
    int ep = -1, ec = 0, elba = 0, curTrack = -1;
    auto flush = [&]() {
        if (inEntry && ep >= 1 && ep <= 99) {
            entries[ep].point = ep;
            entries[ep].has = true;
            entries[ep].isData = (ec & 0x04) != 0;
            entries[ep].lba = elba > 0 ? (uint32_t)elba : 0;
        }
    };
    while (std::fgets(line, sizeof(line), ccd)) {
        char* p = line;
        while (std::isspace((unsigned char)*p)) ++p;
        size_t len = std::strlen(p);
        while (len > 0 && std::isspace((unsigned char)p[len - 1])) p[--len] = '\0';
        if (len == 0) continue;
        if (p[0] == '[' && p[len - 1] == ']') {
            flush();
            inEntry = inTrack = false;
            ep = -1; ec = 0; elba = 0; curTrack = -1;
            p[len - 1] = '\0';
            if (strncasecmp(p + 1, "Entry ", 6) == 0) {
                inEntry = true;
            } else if (strncasecmp(p + 1, "TRACK ", 6) == 0) {
                int num = 0;
                if (BMRACcdParseInt(p + 7, &num) && num >= 1 && num <= 99) {
                    inTrack = true;
                    curTrack = num;
                }
            }
            continue;
        }
        char* eq = std::strchr(p, '=');
        if (!eq) continue;
        *eq = '\0';
        int n = 0;
        if (inEntry) {
            if (strcasecmp(p, "Point") == 0 && BMRACcdParseInt(eq + 1, &n)) ep = n;
            else if (strcasecmp(p, "Control") == 0 && BMRACcdParseInt(eq + 1, &n)) ec = n;
            else if (strcasecmp(p, "PLBA") == 0 && BMRACcdParseInt(eq + 1, &n)) elba = n;
        } else if (inTrack && curTrack >= 1 && curTrack <= 99) {
            if (strcasecmp(p, "MODE") == 0 && BMRACcdParseInt(eq + 1, &n)) {
                entries[curTrack].mode = n;
                entries[curTrack].hasMode = true;
            }
        }
    }
    flush();
    std::fclose(ccd);

    Entry list[99];
    int count = 0;
    for (int i = 1; i <= 99 && count < 99; ++i) {
        if (!entries[i].has) continue;
        Entry e = entries[i];
        if (!e.hasMode) e.mode = e.isData ? 2 : 0;
        if (e.mode == 0) e.isData = false;
        list[count++] = e;
    }
    if (count == 0) return nullptr;
    for (int i = 1; i < count; ++i) {
        Entry key = list[i];
        int j = i - 1;
        while (j >= 0 && (list[j].lba > key.lba || (list[j].lba == key.lba && list[j].point > key.point))) {
            list[j + 1] = list[j];
            --j;
        }
        list[j + 1] = key;
    }

    const char* dot = std::strrchr(path, '.');
    if (!dot) return nullptr;
    char imgPath[PATH_MAX];
    const size_t stemLen = (size_t)(dot - path);
    if (stemLen + 5 > sizeof(imgPath)) return nullptr;
    std::memcpy(imgPath, path, stemLen);
    std::memcpy(imgPath + stemLen, ".img", 5);
    FILE* img = BMRAFopenCI(imgPath);
    if (!img) return nullptr;
    off_t imgSize = 0;
    if (fseeko(img, 0, SEEK_END) != 0 || (imgSize = ftello(img)) < 0) { std::fclose(img); return nullptr; }
    const uint32_t totalSectors = (uint32_t)((uint64_t)imgSize / kBMRACdSectorBytes);
    if (totalSectors == 0) { std::fclose(img); return nullptr; }

    int sel = -1;
    if (trackNumber == RC_HASH_CDTRACK_FIRST_DATA) {
        for (int i = 0; i < count && sel < 0; ++i) if (list[i].isData) sel = i;
    } else if (trackNumber == RC_HASH_CDTRACK_LAST) {
        sel = count - 1;
    } else if (trackNumber == RC_HASH_CDTRACK_LARGEST) {
        uint32_t best = 0;
        for (int i = 0; i < count; ++i) {
            const uint32_t nextLba = (i + 1 < count) ? list[i + 1].lba : totalSectors;
            const uint32_t len = nextLba > list[i].lba ? (nextLba - list[i].lba) : 0;
            if (list[i].isData && (sel < 0 || len > best)) { sel = i; best = len; }
        }
        if (sel < 0) sel = 0;
    } else if (trackNumber != RC_HASH_CDTRACK_FIRST_OF_SECOND_SESSION) {
        for (int i = 0; i < count && sel < 0; ++i) if ((uint32_t)list[i].point == trackNumber) sel = i;
    }
    if (sel < 0 || list[sel].lba >= totalSectors) { std::fclose(img); return nullptr; }

    const uint32_t endLba = (sel + 1 < count && list[sel + 1].lba <= totalSectors) ? list[sel + 1].lba : totalSectors;
    if (endLba <= list[sel].lba) { std::fclose(img); return nullptr; }
    auto* track = (BMRADiscTrack*)std::calloc(1, sizeof(BMRADiscTrack));
    if (!track) { std::fclose(img); return nullptr; }
    track->kind = kBMRATrackCcd;
    track->file = img;
    track->lba_start = list[sel].lba;
    track->units = endLba - list[sel].lba;
    track->ccd_mode = list[sel].mode;
    track->audio = list[sel].isData ? 0 : 1;
    return track;
}

static size_t BMRAReadCcd(BMRADiscTrack* track, uint32_t sector, uint8_t* out, size_t requested) {
    static const uint8_t kSync[12] = {0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00};
    uint8_t raw[kBMRACdSectorBytes];
    size_t total = 0;
    if (sector < track->lba_start) return 0;
    while (requested > 0 && (sector - track->lba_start) < track->units) {
        if (fseeko(track->file, (off_t)((uint64_t)sector * kBMRACdSectorBytes), SEEK_SET) != 0 ||
            std::fread(raw, 1, sizeof(raw), track->file) != sizeof(raw)) break;
        size_t off = 0, avail = kBMRACdSectorBytes;
        if (!track->audio) {
            off = std::memcmp(raw, kSync, sizeof(kSync)) == 0 ? (raw[15] == 2 ? 24 : 16) : (track->ccd_mode == 1 ? 16 : 24);
            avail = 2048;
        }
        const size_t chunk = requested < avail ? requested : avail;
        std::memcpy(out, raw + off, chunk);
        out += chunk;
        total += chunk;
        requested -= chunk;
        ++sector;
    }
    return total;
}

static BMRADiscTrack* BMRAWrapDefault(void* inner, const rc_hash_cdreader_t& fb) {
    if (!inner) return nullptr;
    auto* wrapper = (BMRADiscTrack*)std::calloc(1, sizeof(BMRADiscTrack));
    if (!wrapper) {
        if (fb.close_track) fb.close_track(inner);
        return nullptr;
    }
    wrapper->kind = kBMRATrackDefault;
    wrapper->inner = inner;
    wrapper->fallback = fb;
    return wrapper;
}

static void* BMRAOpenTrackIterator(const char* path, uint32_t track, const rc_hash_iterator_t* iterator) {
    if (track == 0) track = RC_HASH_CDTRACK_LARGEST;
    if (BMRAHasExt(path, "pbp")) return BMRAOpenPbp(path, track);
    if (BMRAHasExt(path, "ccd")) return BMRAOpenCcd(path, track);
    if (!iterator) return nullptr;
    rc_hash_cdreader_t fb{};
    rc_hash_get_default_cdreader(&fb);
    if (!fb.open_track_iterator) return nullptr;
    if (void* inner = fb.open_track_iterator(path, track, iterator)) return BMRAWrapDefault(inner, fb);
    if (BMRAHasExt(path, "cue") && BMRAIsSpecialOrFirstTrack(track)) {
        if (const char* dot = std::strrchr(path, '.')) {
            static const char* const kExts[] = {".bin", ".img", ".iso"};
            const size_t stemLen = (size_t)(dot - path);
            char cand[PATH_MAX], resolved[PATH_MAX];
            for (const char* ext : kExts) {
                if (stemLen + 5 > sizeof(cand)) continue;
                std::memcpy(cand, path, stemLen);
                std::memcpy(cand + stemLen, ext, 5);
                if (BMRAResolvePathCI(cand, resolved, sizeof(resolved))) {
                    if (void* inner = fb.open_track_iterator(resolved, track, iterator)) {
                        return BMRAWrapDefault(inner, fb);
                    }
                }
            }
        }
    }
    return nullptr;
}

static void* BMRAOpenTrack(const char* path, uint32_t track) { return BMRAOpenTrackIterator(path, track, nullptr); }
static size_t BMRAReadSector(void* handle, uint32_t sector, void* buffer, size_t bytes) {
    auto* t = (BMRADiscTrack*)handle;
    if (!t || !buffer) return 0;
    if (t->kind == kBMRATrackPbp) return BMRAReadPbp(t, sector, (uint8_t*)buffer, bytes);
    if (t->kind == kBMRATrackCcd) return BMRAReadCcd(t, sector, (uint8_t*)buffer, bytes);
    return t->fallback.read_sector ? t->fallback.read_sector(t->inner, sector, buffer, bytes) : 0;
}
static uint32_t BMRAFirstTrackSector(void* handle) {
    auto* t = (BMRADiscTrack*)handle;
    if (!t) return 0;
    if (t->kind == kBMRATrackCcd) return t->lba_start;
    if (t->kind == kBMRATrackDefault && t->fallback.first_track_sector) return t->fallback.first_track_sector(t->inner);
    return 0;
}
static void BMRACloseTrack(void* handle) { BMRACloseTrackStruct((BMRADiscTrack*)handle); }

static void BMRAInstallDiscReader(rc_hash_callbacks_t* callbacks) {
    if (!callbacks) return;
    callbacks->filereader.open = BMRAFileOpen;
    callbacks->filereader.seek = BMRAFileSeek;
    callbacks->filereader.tell = BMRAFileTell;
    callbacks->filereader.read = BMRAFileRead;
    callbacks->filereader.close = BMRAFileClose;
    callbacks->cdreader.open_track = BMRAOpenTrack;
    callbacks->cdreader.read_sector = BMRAReadSector;
    callbacks->cdreader.close_track = BMRACloseTrack;
    callbacks->cdreader.first_track_sector = BMRAFirstTrackSector;
    callbacks->cdreader.open_track_iterator = BMRAOpenTrackIterator;
}

}  // namespace

#pragma mark - rcheevos C Callbacks

static uint32_t BMRAReadMemory(uint32_t address, uint8_t* buffer, uint32_t count, rc_client_t* client) {
    BeetleMetalAchievements* ra = (__bridge BeetleMetalAchievements*)rc_client_get_userdata(client);
    if (ra == nil || buffer == NULL || count == 0 || ra->_shutdown.load() ||
        ra->_api == NULL || ra->_instance == NULL || ra->_api->get_main_ram == NULL) {
        if (buffer != NULL && count > 0) std::memset(buffer, 0, count);
        return 0;
    }
    size_t ramSize = 0;
    const uint8_t* ram = static_cast<const uint8_t*>(ra->_api->get_main_ram(ra->_instance, &ramSize));
    if (ram == NULL || ramSize == 0) {
        std::memset(buffer, 0, count);
        return 0;
    }
    // PS1 rcheevos address map: 0x000000..0x1FFFFF = 2 MiB MainRAM (Kernel + System RAM).
    if (address >= ramSize) {
        std::memset(buffer, 0, count);
        return 0;
    }
    const size_t avail = ramSize - address;
    const uint32_t copyLen = (count <= avail) ? count : static_cast<uint32_t>(avail);
    std::memcpy(buffer, ram + address, copyLen);
    if (copyLen < count) {
        std::memset(buffer + copyLen, 0, count - copyLen);
    }
    return copyLen;
}

static void BMRAServerCall(const rc_api_request_t* request,
                           rc_client_server_callback_t callback,
                           void* callbackData,
                           rc_client_t* client) {
    BeetleMetalAchievements* ra = (__bridge BeetleMetalAchievements*)rc_client_get_userdata(client);
    NSURL* url = (request && request->url != NULL) ? [NSURL URLWithString:BMRAString(request->url)] : nil;
    if (ra == nil || url == nil) {
        rc_api_server_response_t failure = {NULL, 0, RC_API_SERVER_RESPONSE_CLIENT_ERROR};
        callback(&failure, callbackData);
        return;
    }
    const uint64_t generation = ra->_generation.load();
    NSMutableURLRequest* urlRequest = [NSMutableURLRequest requestWithURL:url];
    [urlRequest setValue:ra->_userAgent forHTTPHeaderField:@"User-Agent"];
    if (request->post_data != NULL) {
        urlRequest.HTTPMethod = @"POST";
        urlRequest.HTTPBody = [NSData dataWithBytes:request->post_data length:std::strlen(request->post_data)];
        NSString* type = request->content_type != NULL ? BMRAString(request->content_type)
                                                       : @"application/x-www-form-urlencoded";
        [urlRequest setValue:type forHTTPHeaderField:@"Content-Type"];
    }
    [ra->_responseLock lock];
    NSURLSession* session = ra->_shutdown.load() ? nil : ra->_urlSession;
    if (session == nil) {
        [ra->_responseLock unlock];
        rc_api_server_response_t failure = {NULL, 0, RC_API_SERVER_RESPONSE_CLIENT_ERROR};
        callback(&failure, callbackData);
        return;
    }
    NSURLSessionDataTask* task =
        [session dataTaskWithRequest:urlRequest
                   completionHandler:^(NSData* data, NSURLResponse* response, NSError* error) {
            NSData* body = [data copy];
            const NSInteger status =
                (error != nil) ? RC_API_SERVER_RESPONSE_RETRYABLE_CLIENT_ERROR
                : ([response isKindOfClass:NSHTTPURLResponse.class]
                       ? ((NSHTTPURLResponse*)response).statusCode
                       : RC_API_SERVER_RESPONSE_CLIENT_ERROR);
            dispatch_async(ra->_queue, ^{
                if (ra->_shutdown.load() || generation != ra->_generation.load()) return;
                std::lock_guard<std::mutex> lock(ra->_clientMutex);
                if (ra->_client == NULL) return;
                rc_api_server_response_t resp = {
                    (const char*)body.bytes, body.length, (int)status
                };
                callback(&resp, callbackData);
            });
        }];
    [task resume];
    [ra->_responseLock unlock];
}

static void BMRAEventHandler(const rc_client_event_t* event, rc_client_t* client) {
    BeetleMetalAchievements* ra = (__bridge BeetleMetalAchievements*)rc_client_get_userdata(client);
    if (ra == nil || event == NULL || ra->_shutdown.load()) return;
    const uint64_t generation = ra->_generation.load();
    switch (event->type) {
        case RC_CLIENT_EVENT_ACHIEVEMENT_TRIGGERED: {
            if (event->achievement == NULL) return;
            const NSUInteger achievementID = event->achievement->id;
            NSString* title = BMRAString(event->achievement->title);
            NSString* description = BMRAString(event->achievement->description);
            const NSUInteger points = event->achievement->points;
            dispatch_async(ra->_queue, ^{
                if (ra->_shutdown.load() || generation != ra->_generation.load()) return;
                {
                    std::lock_guard<std::mutex> lock(ra->_clientMutex);
                    if (ra->_client != NULL) [ra refreshSummaryLocked];
                }
                [ra note:@"ra.unlock"
                  detail:[NSString stringWithFormat:@"id=%lu unlocked=%u total=%u",
                          (unsigned long)achievementID, ra->_unlockedCount.load(), ra->_total.load()]];
                [ra publishState];
            });
            if (![ra->_configuration[@"notifications"] boolValue]) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (ra->_shutdown.load() || generation != ra->_generation.load()) return;
                if (ra.unlocked != nil) ra.unlocked(achievementID, title, description, points);
            });
            return;
        }
        case RC_CLIENT_EVENT_ACHIEVEMENT_PROGRESS_INDICATOR_SHOW:
        case RC_CLIENT_EVENT_ACHIEVEMENT_PROGRESS_INDICATOR_UPDATE: {
            if (event->achievement == NULL) return;
            if (![ra->_configuration[@"notifications"] boolValue]) return;
            NSString* measured = event->achievement->measured_progress[0] != '\0'
                ? BMRAString(event->achievement->measured_progress)
                : (event->achievement->measured_percent > 0.0f
                   ? [NSString stringWithFormat:@"%.0f%%", event->achievement->measured_percent] : @"");
            if (measured.length == 0) return;
            const NSUInteger achievementID = event->achievement->id;
            NSString* title = BMRAString(event->achievement->title);
            NSString* description = BMRAString(event->achievement->description);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (ra->_shutdown.load() || generation != ra->_generation.load()) return;
                if (ra.progress != nil) ra.progress(achievementID, title, description, measured);
            });
            return;
        }
        case RC_CLIENT_EVENT_ACHIEVEMENT_CHALLENGE_INDICATOR_SHOW:
        case RC_CLIENT_EVENT_ACHIEVEMENT_CHALLENGE_INDICATOR_HIDE: {
            if (event->achievement == NULL) return;
            const BOOL active = (event->type == RC_CLIENT_EVENT_ACHIEVEMENT_CHALLENGE_INDICATOR_SHOW);
            if (active && ![ra->_configuration[@"notifications"] boolValue]) return;
            const NSUInteger achievementID = event->achievement->id;
            NSString* title = active ? BMRAString(event->achievement->title) : @"";
            NSString* description = active ? BMRAString(event->achievement->description) : @"";
            dispatch_async(dispatch_get_main_queue(), ^{
                if (ra->_shutdown.load() || generation != ra->_generation.load()) return;
                if (ra.challenge != nil) ra.challenge(achievementID, active, title, description);
            });
            return;
        }
        case RC_CLIENT_EVENT_SERVER_ERROR:
        case RC_CLIENT_EVENT_DISCONNECTED:
        case RC_CLIENT_EVENT_RECONNECTED: {
            NSString* code = (event->type == RC_CLIENT_EVENT_SERVER_ERROR) ? @"RA_SERVER_ERROR"
                           : (event->type == RC_CLIENT_EVENT_DISCONNECTED) ? @"RA_SYNC_PENDING" : @"";
            dispatch_async(ra->_queue, ^{
                if (ra->_shutdown.load() || generation != ra->_generation.load() || ra->_failed.load()) return;
                ra->_errorCode = code;
                [ra publishState];
            });
            return;
        }
        case RC_CLIENT_EVENT_RESET: {
            dispatch_async(ra->_queue, ^{
                if (ra->_shutdown.load() || generation != ra->_generation.load()) return;
                [ra failWithCode:@"RA_HARDCORE_RESET_REQUIRED"];
            });
            return;
        }
        default:
            return;
    }
}

static void BMRAGameLoaded(int result, const char* message, rc_client_t* client, void* userdata) {
    (void)message;
    BeetleMetalAchievements* ra = (__bridge BeetleMetalAchievements*)rc_client_get_userdata(client);
    if (ra == nil || ra->_shutdown.load() || ra->_failed.load() ||
        (uint64_t)(uintptr_t)userdata != ra->_generation.load()) {
        return;
    }
    ra->_loadStarted = NO;
    if (result != RC_OK) {
        if ((result == RC_NO_GAME_LOADED || result == RC_INVALID_STATE) &&
            ra->_preHashHint.length == 32 &&
            !ra->_triedFileFallback &&
            ra->_romPath.length > 0) {
            ra->_triedFileFallback = YES;
            [ra note:@"ra.identify" detail:@"source=file_fallback"];
            const uint64_t generation = ra->_generation.load();
            dispatch_async(ra->_queue, ^{
                if (ra->_shutdown.load() || ra->_failed.load() || ra->_gameReady.load() ||
                    generation != ra->_generation.load()) return;
                std::lock_guard<std::mutex> lock(ra->_clientMutex);
                if (ra->_client == NULL) return;
                char resolvedPlaylist[PATH_MAX];
                const char* rawPath = ra->_romPath.fileSystemRepresentation;
                const char* identifyPath = (rawPath && BMRAResolvePlaylist(rawPath, resolvedPlaylist, sizeof(resolvedPlaylist)))
                                               ? resolvedPlaylist
                                               : rawPath;
                if (identifyPath != NULL) {
                    ra->_loadStarted = YES;
                    rc_client_begin_identify_and_load_game(ra->_client, RC_CONSOLE_PLAYSTATION,
                                                           identifyPath, NULL, 0,
                                                           BMRAGameLoaded, (void*)(uintptr_t)generation);
                } else {
                    [ra failWithCode:@"RA_GAME_HASH_FAILED"];
                }
            });
            return;
        }
        NSString* detail = [NSString stringWithFormat:@"load_failed result=%d", result];
        if (result == RC_NO_GAME_LOADED) {
            const rc_client_game_t* unknown = rc_client_get_game_info(client);
            const char* md5 = unknown != NULL ? unknown->hash : NULL;
            if (md5 != NULL && std::strlen(md5) == 32) {
                detail = [detail stringByAppendingFormat:@" unknown_hash=%s", md5];
            }
        }
        [ra note:@"ra.game" detail:detail];
        NSString* code = (result == RC_NO_GAME_LOADED) ? @"RA_GAME_NOT_RECOGNIZED"
                       : (result == RC_INVALID_STATE) ? @"RA_GAME_HASH_FAILED"
                       : (result == RC_NO_RESPONSE) ? @"RA_NETWORK_UNAVAILABLE"
                       : @"RA_GAME_LOAD_FAILED";
        [ra failWithCode:code];
        return;
    }
    const rc_client_game_t* game = rc_client_get_game_info(client);
    if (game == NULL || game->id == 0 || !rc_client_is_game_loaded(client)) {
        [ra failWithCode:@"RA_GAME_NOT_RECOGNIZED"];
        return;
    }
    ra->_gameId.store(game->id);
    ra->_gameReady.store(true);
    ra->_evaluated.store(false);
    ra->_errorCode = @"";
    [ra refreshSummaryLocked];
    [ra note:@"ra.game"
      detail:[NSString stringWithFormat:@"loaded id=%u achievements=%u hardcore=%d",
              game->id, ra->_total.load(), rc_client_get_hardcore_enabled(client)]];

    rc_client_achievement_list_t* list = rc_client_create_achievement_list(
        client, RC_CLIENT_ACHIEVEMENT_CATEGORY_CORE_AND_UNOFFICIAL,
        RC_CLIENT_ACHIEVEMENT_LIST_GROUPING_LOCK_STATE);
    NSMutableArray* sources = [NSMutableArray array];
    if (list != NULL) {
        for (uint32_t b = 0; b < list->num_buckets; ++b) {
            const rc_client_achievement_bucket_t* bucket = &list->buckets[b];
            for (uint32_t i = 0; i < bucket->num_achievements; ++i) {
                const rc_client_achievement_t* item = bucket->achievements[i];
                if (item == NULL) continue;
                [sources addObject:@{
                    @"id" : @(item->id),
                    @"title" : BMRAString(item->title),
                    @"description" : BMRAString(item->description),
                }];
            }
        }
        rc_client_destroy_achievement_list(list);
    }
    if (sources.count > 0) {
        RBAchievementPrefetch(sources);
    }
    [ra publishState];
}

static void BMRATokenLogin(int result, const char* message, rc_client_t* client, void* userdata) {
    (void)message;
    BeetleMetalAchievements* ra = (__bridge BeetleMetalAchievements*)rc_client_get_userdata(client);
    if (ra == nil || ra->_shutdown.load() || ra->_failed.load() ||
        (uint64_t)(uintptr_t)userdata != ra->_generation.load()) {
        return;
    }
    if (result == RC_OK && rc_client_get_user_info(client) != NULL) {
        ra->_loggedIn.store(true);
        [ra note:@"ra.login" detail:@"result=0"];
        [ra publishState];
        dispatch_async(ra->_queue, ^{ [ra beginIdentifyOnQueue]; });
        return;
    }
    [ra note:@"ra.login" detail:[NSString stringWithFormat:@"result=%d", result]];
    const bool refused = (result == RC_INVALID_CREDENTIALS ||
                          result == RC_EXPIRED_TOKEN ||
                          result == RC_ACCESS_DENIED);
    const bool unreachable = (result == RC_NO_RESPONSE || result == RC_INVALID_JSON);
    [ra failWithCode:refused ? @"RA_AUTHENTICATION_FAILED"
                   : unreachable ? @"RA_NETWORK_UNAVAILABLE"
                   : @"RA_LOGIN_FAILED"];
}

#pragma mark - Lifecycle

- (instancetype)initWithConfiguration:(NSDictionary*)configuration
                                  api:(const NeoBeetleMetalAPI*)api
                             instance:(NeoBeetleMetalInstance*)instance
                              romPath:(NSString*)romPath
                          preHashHint:(NSString*)preHashHint {
    self = [super init];
    if (self) {
        _configuration = [configuration isKindOfClass:NSDictionary.class] ? configuration : @{};
        _api = api;
        _instance = instance;
        _romPath = [romPath copy] ?: @"";
        _preHashHint = BMRAIsValidMd5Hex(preHashHint) ? [preHashHint.lowercaseString copy] : nil;
        _errorCode = @"";
        _responseLock = [NSLock new];
        _queue = dispatch_queue_create("com.rewindbox.beetlemetal.retroachievements", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(_queue, kBeetleMetalRAQueueKey, kBeetleMetalRAQueueKey, NULL);
        NSNumber* gen = [_configuration[@"generation"] isKindOfClass:NSNumber.class]
                            ? _configuration[@"generation"]
                            : nil;
        _generation.store(gen.unsignedLongLongValue);
    }
    return self;
}

- (void)dealloc {
    [self shutdown];
}

- (BOOL)hardcoreRestrictionsActive {
    return _restrictions.load() && !_failed.load() && !_shutdown.load();
}

- (BOOL)active {
    return _active.load();
}

- (BOOL)gameLoaded {
    return _gameReady.load();
}

- (BOOL)hardcoreActive {
    return _hardcoreActive.load();
}

- (NSUInteger)totalCount {
    return _total.load();
}

- (NSUInteger)unlockedCount {
    return _unlockedCount.load();
}

- (NSUInteger)gameId {
    return _gameId.load();
}

- (NSString*)statusSummary {
    NSString* lang = [_configuration[@"language"] isKindOfClass:NSString.class]
                         ? (NSString*)_configuration[@"language"]
                         : @"en";
    if (![_configuration[@"enabled"] boolValue]) return BeetleMetalLocalized(lang, @"Désactivé", @"Disabled");
    if (_active.load() || (_gameReady.load() && _total.load() > 0)) {
        const bool hc = _hardcoreActive.load() || (!_evaluated.load() && _restrictions.load());
        return [NSString stringWithFormat:@"%u/%u%@",
                _unlockedCount.load(), _total.load(),
                hc ? @" (Hardcore)" : @""];
    }
    if (_failed.load()) {
        if ([_errorCode isEqualToString:@"RA_GAME_NOT_RECOGNIZED"]) {
            return BeetleMetalLocalized(lang, @"Jeu non reconnu", @"Game not recognized");
        }
        if ([_errorCode isEqualToString:@"RA_NO_ACHIEVEMENTS"]) {
            return BeetleMetalLocalized(lang, @"Aucun succès", @"No achievements");
        }
        if ([_errorCode isEqualToString:@"RA_NETWORK_UNAVAILABLE"]) {
            return BeetleMetalLocalized(lang, @"Hors ligne", @"Offline");
        }
        return BeetleMetalLocalized(lang, @"Inactif", @"Inactive");
    }
    if (_loggedIn.load()) return BeetleMetalLocalized(lang, @"Identification…", @"Identifying…");
    return BeetleMetalLocalized(lang, @"Connexion…", @"Connecting…");
}

- (void)note:(NSString*)event detail:(NSString*)detail {
    void (^journal)(NSString*, NSString*) = self.journal;
    if (journal != nil) journal(event, detail ?: @"");
}

- (void)publishState {
    if (_shutdown.load()) return;
    RBRAPublishSessionState(_configuration, @{
        @"active" : @(_active.load()),
        @"loggedIn" : @(_loggedIn.load()),
        @"gameLoaded" : @(_gameReady.load()),
        @"hardcoreActive" : @(_hardcoreActive.load()),
        @"totalCount" : @(_total.load()),
        @"unlockedCount" : @(_unlockedCount.load()),
        @"gameId" : @(_gameReady.load() ? _gameId.load() : 0u),
        @"errorCode" : _errorCode ?: @"",
    });
}

- (void)failWithCode:(NSString*)code {
    _failed.store(true);
    _active.store(false);
    _errorCode = [code copy] ?: @"";
    _gameReady.store(false);
    _hardcoreActive.store(false);
    _restrictions.store(false);
    [self note:@"ra.failed" detail:_errorCode];
    [self publishState];
}

- (void)refreshSummaryLocked {
    if (_client == NULL) return;
    rc_client_user_game_summary_t summary{};
    rc_client_get_user_game_summary(_client, &summary);
    _total.store(summary.num_core_achievements);
    _unlockedCount.store(summary.num_unlocked_achievements);
    const bool evaluated = _evaluated.load();
    const bool isActive = evaluated && _gameReady.load() &&
                          summary.num_core_achievements > summary.num_unsupported_achievements;
    _active.store(isActive);
    _hardcoreActive.store(isActive && rc_client_get_hardcore_enabled(_client));
    if (evaluated && summary.num_core_achievements == 0) {
        _errorCode = @"RA_NO_ACHIEVEMENTS";
    } else if (evaluated && summary.num_core_achievements <= summary.num_unsupported_achievements) {
        _errorCode = @"RA_ACHIEVEMENTS_UNSUPPORTED";
    }
    if (evaluated && !isActive) {
        _failed.store(true);
        _restrictions.store(false);
    }
}

- (void)startWithCheatsEnabled:(BOOL)cheatsEnabled {
    dispatch_async(_queue, ^{
        if (self->_started || self->_shutdown.load()) return;
        self->_started = YES;
        NSString* sessionID = [self->_configuration[@"sessionId"] isKindOfClass:NSString.class]
                                  ? self->_configuration[@"sessionId"]
                                  : nil;
        if (![self->_configuration[@"enabled"] boolValue] || sessionID.length == 0) {
            return;
        }
        if (![self->_configuration[@"supported"] boolValue]) {
            [self failWithCode:@"RA_UNSUPPORTED"];
            return;
        }
        if (self->_api == NULL || self->_instance == NULL || self->_api->get_main_ram == NULL) {
            [self failWithCode:@"RA_CORE_UNSUPPORTED"];
            return;
        }
        NSString* username = [self->_configuration[@"username"] isKindOfClass:NSString.class]
                                 ? self->_configuration[@"username"]
                                 : nil;
        NSString* token = [self->_configuration[@"token"] isKindOfClass:NSString.class]
                              ? self->_configuration[@"token"]
                              : nil;
        if (username.length == 0 || token.length == 0) {
            [self failWithCode:@"RA_CREDENTIALS_MISSING"];
            return;
        }

        const BOOL requestedHardcore = [self->_configuration[@"hardcore"] boolValue];
        const BOOL applyHardcore = requestedHardcore && !cheatsEnabled;
        self->_restrictions.store(applyHardcore);

        rc_client_t* client = rc_client_create(BMRAReadMemory, BMRAServerCall);
        if (client == NULL) {
            [self failWithCode:@"RA_CLIENT_UNAVAILABLE"];
            return;
        }
        rc_hash_callbacks_t hashCallbacks{};
        BMRAInstallDiscReader(&hashCallbacks);
        rc_client_set_hash_callbacks(client, &hashCallbacks);
        rc_client_set_userdata(client, (__bridge void*)self);
        rc_client_set_event_handler(client, BMRAEventHandler);
        rc_client_set_allow_background_memory_reads(client, 0);
        rc_client_set_hardcore_enabled(client, applyHardcore ? 1 : 0);

        char clause[128] = {0};
        rc_client_get_user_agent_clause(client, clause, sizeof(clause));
        NSString* version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"0";
        self->_userAgent = [NSString stringWithFormat:@"RewindBox/%@ %s", version, clause];

        NSURLSessionConfiguration* netCfg = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        netCfg.timeoutIntervalForRequest = 30;
        [self->_responseLock lock];
        self->_urlSession = [NSURLSession sessionWithConfiguration:netCfg];
        [self->_responseLock unlock];

        {
            std::lock_guard<std::mutex> lock(self->_clientMutex);
            self->_client = client;
        }

        // 60 Hz non-blocking evaluation timer on _queue
        self->_tickTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self->_queue);
        dispatch_source_set_timer(self->_tickTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, 16666667LL),
                                  16666667ULL,
                                  2000000ULL);
        __weak BeetleMetalAchievements* weakSelf = self;
        dispatch_source_set_event_handler(self->_tickTimer, ^{
            [weakSelf tickOnQueue];
        });
        dispatch_resume(self->_tickTimer);

        [self publishState];
        const uint64_t generation = self->_generation.load();
        std::lock_guard<std::mutex> lock(self->_clientMutex);
        rc_client_begin_login_with_token(self->_client, username.UTF8String, token.UTF8String,
                                         BMRATokenLogin, (void*)(uintptr_t)generation);
    });
}

- (void)beginIdentifyOnQueue {
    if (_shutdown.load() || _failed.load() || _loadStarted || _gameReady.load()) return;
    _loadStarted = YES;
    const uint64_t generation = _generation.load();
    std::lock_guard<std::mutex> lock(_clientMutex);
    if (_client == NULL) return;
    if (_preHashHint.length == 32) {
        [self note:@"ra.identify" detail:@"source=prehash"];
        rc_client_begin_load_game(_client, _preHashHint.UTF8String, BMRAGameLoaded,
                                  (void*)(uintptr_t)generation);
    } else if (_romPath.length > 0) {
        _triedFileFallback = YES;
        [self note:@"ra.identify" detail:@"source=file"];
        char resolvedPlaylist[PATH_MAX];
        const char* rawPath = _romPath.fileSystemRepresentation;
        const char* identifyPath = (rawPath && BMRAResolvePlaylist(rawPath, resolvedPlaylist, sizeof(resolvedPlaylist)))
                                       ? resolvedPlaylist
                                       : rawPath;
        if (identifyPath != NULL) {
            rc_client_begin_identify_and_load_game(_client, RC_CONSOLE_PLAYSTATION,
                                                   identifyPath,
                                                   NULL, 0, BMRAGameLoaded,
                                                   (void*)(uintptr_t)generation);
        } else {
            [self failWithCode:@"RA_GAME_HASH_FAILED"];
        }
    } else {
        [self failWithCode:@"RA_GAME_HASH_FAILED"];
    }
}

- (void)tickOnQueue {
    if (_shutdown.load() || _failed.load()) return;
    std::lock_guard<std::mutex> lock(_clientMutex);
    if (_client == NULL) return;

    if (!_paused.load() && _gameReady.load()) {
        rc_client_do_frame(_client);
        _framesProcessed.fetch_add(1);
        if (!_evaluated.exchange(true)) {
            [self refreshSummaryLocked];
            [self note:@"ra.active"
                detail:[NSString stringWithFormat:@"active=%d total=%u unlocked=%u hardcore=%d",
                        _active.load() ? 1 : 0, _total.load(), _unlockedCount.load(),
                        _hardcoreActive.load() ? 1 : 0]];
            [self publishState];
        }
    } else {
        if (++_idleDivider >= 60u) {
            _idleDivider = 0;
            rc_client_idle(_client);
        }
    }
}

- (void)setPaused:(BOOL)paused {
    _paused.store(paused != NO);
}

- (void)notifyReset {
    dispatch_async(_queue, ^{
        if (self->_shutdown.load() || self->_failed.load() || !self->_gameReady.load()) return;
        std::lock_guard<std::mutex> lock(self->_clientMutex);
        if (self->_client != NULL) {
            rc_client_reset(self->_client);
            [self refreshSummaryLocked];
        }
        [self publishState];
    });
}

- (NSArray<NSDictionary*>*)snapshotAchievementItems {
    if (_shutdown.load() || !_gameReady.load()) return @[];
    std::lock_guard<std::mutex> lock(_clientMutex);
    if (_client == NULL || _shutdown.load() || !_gameReady.load()) return @[];
    rc_client_achievement_list_t* list = rc_client_create_achievement_list(
        _client, RC_CLIENT_ACHIEVEMENT_CATEGORY_CORE_AND_UNOFFICIAL,
        RC_CLIENT_ACHIEVEMENT_LIST_GROUPING_PROGRESS);
    NSMutableArray<NSDictionary*>* items = [NSMutableArray array];
    if (list != NULL) {
        for (uint32_t b = 0; b < list->num_buckets; ++b) {
            const rc_client_achievement_bucket_t* bucket = &list->buckets[b];
            const BOOL bucketActiveChallenge =
                (bucket->bucket_type == RC_CLIENT_ACHIEVEMENT_BUCKET_ACTIVE_CHALLENGE);
            for (uint32_t i = 0; i < bucket->num_achievements; ++i) {
                const rc_client_achievement_t* item = bucket->achievements[i];
                if (item == NULL) continue;
                NSString* progress = item->measured_progress[0] != '\0'
                    ? BMRAString(item->measured_progress) : @"";
                const BOOL unlocked =
                    (item->unlocked != RC_CLIENT_ACHIEVEMENT_UNLOCKED_NONE ||
                     item->state == RC_CLIENT_ACHIEVEMENT_STATE_UNLOCKED);
                const BOOL activeChallenge = !unlocked &&
                    (bucketActiveChallenge || item->bucket == RC_CLIENT_ACHIEVEMENT_BUCKET_ACTIVE_CHALLENGE);
                [items addObject:@{
                    @"id": @(item->id),
                    @"title": BMRAString(item->title),
                    @"description": BMRAString(item->description),
                    @"points": @(item->points),
                    @"unlocked": @(unlocked),
                    @"activeChallenge": @(activeChallenge),
                    @"progress": progress,
                    @"progressPercent": @(item->measured_percent),
                    @"unofficial": @(item->category == RC_CLIENT_ACHIEVEMENT_CATEGORY_UNOFFICIAL),
                }];
            }
        }
        rc_client_destroy_achievement_list(list);
    }
    return items;
}

- (void)shutdown {
    if (_shutdown.exchange(true)) return;
    _generation.fetch_add(1);
    _restrictions.store(false);
    _gameReady.store(false);
    _loggedIn.store(false);
    _active.store(false);
    _hardcoreActive.store(false);

    [_responseLock lock];
    [_urlSession invalidateAndCancel];
    _urlSession = nil;
    [_responseLock unlock];

    // Drain _queue synchronously so no timer tick can read MainRAM after unload_game().
    dispatch_block_t teardown = ^{
        if (self->_tickTimer != nil) {
            dispatch_source_cancel(self->_tickTimer);
            self->_tickTimer = nil;
        }
        {
            std::lock_guard<std::mutex> lock(self->_clientMutex);
            if (self->_client != NULL) {
                rc_client_destroy(self->_client);
                self->_client = NULL;
            }
        }
        [self->_responseLock lock];
        [self->_urlSession invalidateAndCancel];
        self->_urlSession = nil;
        [self->_responseLock unlock];
    };

    if (dispatch_get_specific(kBeetleMetalRAQueueKey) == kBeetleMetalRAQueueKey) {
        teardown();
    } else if (_queue != nil) {
        dispatch_sync(_queue, teardown);
    }

    [self note:@"ra.session_end"
        detail:[NSString stringWithFormat:@"frames=%llu", (unsigned long long)_framesProcessed.load()]];
}

@end
