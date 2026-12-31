// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

#include "rbx_metal_internal.h"
#include "spirv_msl.hpp"

#include <algorithm>
#include <array>
#include <cerrno>
#include <chrono>
#include <cstring>
#include <exception>
#include <fcntl.h>
#include <sys/stat.h>
#include <thread>
#include <unistd.h>

namespace rbx_metal {

StageDiskCache::~StageDiskCache() {
    if (readFd >= 0) {
        ::close(readFd);
        readFd = -1;
    }
}

} // namespace rbx_metal

namespace {

constexpr uint64_t kStageCacheMagic        = 0x3143534D58425255ull; // "URBXMSC1"
constexpr uint32_t kStageCacheVersion      = 1u;
constexpr uint32_t kStageBlobMagic         = 0x3142534Du;           // "MSB1"
constexpr size_t   kMaxStageCacheEntries   = 49152u;
constexpr size_t   kMaxStagePendingBytes   = 32u * 1024u * 1024u;
constexpr size_t   kStageAutoFlushBytes    = 8u * 1024u * 1024u;
constexpr uint64_t kMaxStageDataFileBytes  = 256ull * 1024ull * 1024ull;

struct StageDiskIndexHeader {
    uint64_t magic;
    uint32_t version;
    uint32_t count;
    uint64_t envHash;
    uint64_t dataFileSize;
};

struct StageBlobPayload {
    std::string mslSource;
    std::string entryName;
    std::vector<rbx_metal_shader_binding_t> bindings;
    uint32_t setArgBufSlot[8]{ UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX };
    uint32_t setBufferSizesArgId[4]{ UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX };
    uint8_t extraSetKind[4]{ 0u, 0u, 0u, 0u };
    uint32_t extraSetSamplerOffset[4]{ 0u, 0u, 0u, 0u };
    std::vector<rbx_metal::ArgSlotDefault> setDefaults[4];
    std::vector<rbx_metal::ArgDescriptorItem> setArgDescs[4];
    uint32_t firstVbSlot = 0u;
    uint32_t tgSizeX = 1u;
    uint32_t tgSizeY = 1u;
    uint32_t tgSizeZ = 1u;
    uint8_t needsBufferSizes = 0u;
    uint8_t hasDualSourceOutput = 0u;
    uint64_t mslHash = 0ull;
};

uint32_t ComputeBlobChecksum32(const uint8_t *data, size_t len) {
    uint32_t h = 2166136261u;
    for (size_t i = 0; i < len; ++i) {
        h ^= data[i];
        h *= 16777619u;
    }
    return h;
}

uint64_t ComputeStageCacheEnvHash(id<MTLDevice> mtlDev) {
    uint64_t h = 0x5354474356313031ull;
    NSString *devName = mtlDev ? [mtlDev name] : nil;
    if (devName) {
        const char *u = [devName UTF8String];
        if (u) {
            for (size_t i = 0; u[i] != '\0'; ++i) {
                h ^= static_cast<uint8_t>(u[i]);
                h *= 1099511628211ull;
            }
        }
    }
    const char *tag =
#if TARGET_OS_OSX
        "macos_msl32_spvc_6c09849fe88c_v1";
#else
        "ios_msl32_spvc_6c09849fe88c_v1";
#endif
    for (size_t i = 0; tag[i] != '\0'; ++i) {
        h ^= static_cast<uint8_t>(tag[i]);
        h *= 1099511628211ull;
    }
    return h;
}

bool SerializeStageBlob(const StageBlobPayload &in, std::vector<uint8_t> &out) {
    out.clear();
    if (in.mslSource.empty() || in.mslSource.size() > (2u * 1024u * 1024u) ||
        in.entryName.empty() || in.entryName.size() > 256u ||
        in.bindings.size() > 512u) {
        return false;
    }
    out.reserve(256u + in.mslSource.size() + in.bindings.size() * sizeof(rbx_metal_shader_binding_t));
    auto pushPod = [&](const auto &v) {
        const uint8_t *p = reinterpret_cast<const uint8_t *>(&v);
        out.insert(out.end(), p, p + sizeof(v));
    };
    pushPod(kStageBlobMagic);
    pushPod(in.firstVbSlot);
    pushPod(in.tgSizeX);
    pushPod(in.tgSizeY);
    pushPod(in.tgSizeZ);
    pushPod(in.needsBufferSizes);
    pushPod(in.hasDualSourceOutput);
    uint16_t pad16 = 0u;
    pushPod(pad16);
    pushPod(in.mslHash);
    for (uint32_t s = 0u; s < 8u; ++s) pushPod(in.setArgBufSlot[s]);
    for (uint32_t s = 0u; s < 4u; ++s) pushPod(in.setBufferSizesArgId[s]);
    for (uint32_t s = 0u; s < 4u; ++s) pushPod(in.extraSetKind[s]);
    for (uint32_t s = 0u; s < 4u; ++s) pushPod(in.extraSetSamplerOffset[s]);

    uint32_t epLen = static_cast<uint32_t>(in.entryName.size());
    pushPod(epLen);
    out.insert(out.end(),
               reinterpret_cast<const uint8_t *>(in.entryName.data()),
               reinterpret_cast<const uint8_t *>(in.entryName.data()) + epLen);

    uint32_t mslLen = static_cast<uint32_t>(in.mslSource.size());
    pushPod(mslLen);
    out.insert(out.end(),
               reinterpret_cast<const uint8_t *>(in.mslSource.data()),
               reinterpret_cast<const uint8_t *>(in.mslSource.data()) + mslLen);

    uint32_t bindCount = static_cast<uint32_t>(in.bindings.size());
    pushPod(bindCount);
    if (bindCount > 0u) {
        const uint8_t *bp = reinterpret_cast<const uint8_t *>(in.bindings.data());
        out.insert(out.end(), bp, bp + bindCount * sizeof(rbx_metal_shader_binding_t));
    }

    for (uint32_t s = 0u; s < 4u; ++s) {
        uint32_t dCount = static_cast<uint32_t>(in.setDefaults[s].size());
        if (dCount > 4096u) return false;
        pushPod(dCount);
        for (const auto &d : in.setDefaults[s]) {
            pushPod(d.argId);
            pushPod(d.kind);
            pushPod(d.texType);
            pushPod(d.isWritable);
            uint8_t z = 0u;
            pushPod(z);
        }
        uint32_t aCount = static_cast<uint32_t>(in.setArgDescs[s].size());
        if (aCount > 4096u) return false;
        pushPod(aCount);
        for (const auto &a : in.setArgDescs[s]) {
            pushPod(a.baseId);
            pushPod(a.count);
            pushPod(a.kind);
            pushPod(a.texType);
            pushPod(a.isWritable);
            uint8_t z = 0u;
            pushPod(z);
        }
    }
    return true;
}

void UpgradeLegacyStageBufferBindings(StageBlobPayload &payload) {
    auto isBufferTexSlot = [&](uint32_t set, uint32_t slot) -> bool {
        if (set >= 4u) return false;
        for (const auto &a : payload.setArgDescs[set]) {
            if (a.kind == 1u && a.texType == RBX_METAL_TEX_BUFFER &&
                slot >= a.baseId && slot < a.baseId + a.count) {
                return true;
            }
        }
        for (const auto &d : payload.setDefaults[set]) {
            if (d.argId == slot && d.kind == 1u && d.texType == RBX_METAL_TEX_BUFFER) {
                return true;
            }
        }
        return false;
    };

    for (auto &b : payload.bindings) {
        if (b.set < 4u &&
            (b.kind == RBX_METAL_BIND_IMAGE ||
             b.kind == RBX_METAL_BIND_TEXTURE ||
             b.kind == RBX_METAL_BIND_SAMPLED_IMAGE) &&
            isBufferTexSlot(b.set, b.msl_slot)) {
            b.kind = RBX_METAL_BIND_BUFFER_TEXTURE;
            b.msl_secondary_slot = 0u;
        } else if (b.set < 4u &&
                   b.msl_secondary_slot == 0u &&
                   (b.kind == RBX_METAL_BIND_SSBO || b.kind == RBX_METAL_BIND_IMAGE)) {
            uint8_t matchKind = (b.kind == RBX_METAL_BIND_SSBO) ? 0u : 1u;
            bool found = false;
            bool writable = false;
            for (const auto &d : payload.setDefaults[b.set]) {
                if (d.argId == b.msl_slot && d.kind == matchKind) {
                    found = true;
                    writable = writable || (d.isWritable != 0u);
                }
            }
            if (!found) {
                for (const auto &a : payload.setArgDescs[b.set]) {
                    if (a.kind == matchKind && b.msl_slot >= a.baseId && b.msl_slot < a.baseId + a.count) {
                        found = true;
                        writable = writable || (a.isWritable != 0u);
                    }
                }
            }
            if (found) {
                b.msl_secondary_slot = writable ? 2u : 1u;
            }
        }
    }

    if (payload.mslSource.empty()) return;
    for (uint32_t s = 4u; s < 8u; ++s) {
        uint32_t ei = s - 4u;
        if (payload.extraSetKind[ei] != 1u) continue;
        std::string hdr = "struct spvDescriptorSetBuffer" + std::to_string(s);
        size_t start = payload.mslSource.find(hdr);
        if (start == std::string::npos) continue;
        size_t end = payload.mslSource.find("};", start);
        if (end == std::string::npos) continue;
        std::string_view block(payload.mslSource.data() + start, end - start);
        bool hasWriteAccess = (block.find("access::write") != std::string_view::npos) ||
                              (block.find("access::read_write") != std::string_view::npos);
        bool hasSampler = (block.find("sampler ") != std::string_view::npos);
        if (hasWriteAccess && !hasSampler) {
            payload.extraSetKind[ei] = 4u;
            for (auto &b : payload.bindings) {
                if (b.kind == RBX_METAL_BIND_ARG_BUFFER && b.set == s) {
                    b.binding = 4u;
                }
            }
        }
    }
}

bool DeserializeStageBlob(const uint8_t *buf, size_t len, StageBlobPayload &out) {
    size_t pos = 0u;
    auto readPod = [&](auto &v) -> bool {
        if (pos + sizeof(v) > len) return false;
        std::memcpy(&v, buf + pos, sizeof(v));
        pos += sizeof(v);
        return true;
    };
    uint32_t magic = 0u;
    uint16_t pad16 = 0u;
    if (!readPod(magic) || magic != kStageBlobMagic) return false;
    if (!readPod(out.firstVbSlot) || !readPod(out.tgSizeX) || !readPod(out.tgSizeY) || !readPod(out.tgSizeZ) ||
        !readPod(out.needsBufferSizes) || !readPod(out.hasDualSourceOutput) || !readPod(pad16) ||
        !readPod(out.mslHash)) {
        return false;
    }
    for (uint32_t s = 0u; s < 8u; ++s) { if (!readPod(out.setArgBufSlot[s])) return false; }
    for (uint32_t s = 0u; s < 4u; ++s) { if (!readPod(out.setBufferSizesArgId[s])) return false; }
    for (uint32_t s = 0u; s < 4u; ++s) { if (!readPod(out.extraSetKind[s])) return false; }
    for (uint32_t s = 0u; s < 4u; ++s) { if (!readPod(out.extraSetSamplerOffset[s])) return false; }

    uint32_t epLen = 0u;
    if (!readPod(epLen) || epLen == 0u || epLen > 256u || pos + epLen > len) return false;
    out.entryName.assign(reinterpret_cast<const char *>(buf + pos), epLen);
    pos += epLen;

    uint32_t mslLen = 0u;
    if (!readPod(mslLen) || mslLen == 0u || mslLen > (2u * 1024u * 1024u) || pos + mslLen > len) return false;
    out.mslSource.assign(reinterpret_cast<const char *>(buf + pos), mslLen);
    pos += mslLen;

    uint32_t bindCount = 0u;
    if (!readPod(bindCount) || bindCount > 512u ||
        pos + static_cast<size_t>(bindCount) * sizeof(rbx_metal_shader_binding_t) > len) {
        return false;
    }
    out.bindings.resize(bindCount);
    if (bindCount > 0u) {
        std::memcpy(out.bindings.data(), buf + pos, static_cast<size_t>(bindCount) * sizeof(rbx_metal_shader_binding_t));
        pos += static_cast<size_t>(bindCount) * sizeof(rbx_metal_shader_binding_t);
    }

    for (uint32_t s = 0u; s < 4u; ++s) {
        uint32_t dCount = 0u;
        if (!readPod(dCount) || dCount > 4096u) return false;
        out.setDefaults[s].resize(dCount);
        for (uint32_t i = 0u; i < dCount; ++i) {
            uint8_t z = 0u;
            if (!readPod(out.setDefaults[s][i].argId) ||
                !readPod(out.setDefaults[s][i].kind) ||
                !readPod(out.setDefaults[s][i].texType) ||
                !readPod(out.setDefaults[s][i].isWritable) ||
                !readPod(z)) {
                return false;
            }
        }
        uint32_t aCount = 0u;
        if (!readPod(aCount) || aCount > 4096u) return false;
        out.setArgDescs[s].resize(aCount);
        for (uint32_t i = 0u; i < aCount; ++i) {
            uint8_t z = 0u;
            if (!readPod(out.setArgDescs[s][i].baseId) ||
                !readPod(out.setArgDescs[s][i].count) ||
                !readPod(out.setArgDescs[s][i].kind) ||
                !readPod(out.setArgDescs[s][i].texType) ||
                !readPod(out.setArgDescs[s][i].isWritable) ||
                !readPod(z)) {
                return false;
            }
        }
    }
    if (pos != len) return false;
    UpgradeLegacyStageBufferBindings(out);
    return true;
}

std::shared_ptr<rbx_metal::StageDiskCache> OpenStageDiskCache(
    NSString *baseArchivePath,
    id<MTLDevice> mtlDev,
    bool forceReset) {
    if (!baseArchivePath || baseArchivePath.length == 0 || !mtlDev) {
        return nullptr;
    }
    NSString *dataPathNs = [baseArchivePath stringByAppendingString:@".stages"];
    NSString *indexPathNs = [baseArchivePath stringByAppendingString:@".sidx"];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dirPath = [dataPathNs stringByDeletingLastPathComponent];
    if (dirPath.length > 0 && ![fm fileExistsAtPath:dirPath]) {
        [fm createDirectoryAtPath:dirPath withIntermediateDirectories:YES attributes:nil error:nil];
    }

    auto cache = std::make_shared<rbx_metal::StageDiskCache>();
    cache->dataPath = std::string([dataPathNs UTF8String]);
    cache->indexPath = std::string([indexPathNs UTF8String]);
    cache->envHash = ComputeStageCacheEnvHash(mtlDev);

    if (forceReset) {
        [fm removeItemAtPath:dataPathNs error:nil];
        [fm removeItemAtPath:indexPathNs error:nil];
    }

    bool validExisting = false;
    uint64_t existingFileSize = 0ull;
    struct stat st{};
    if (!forceReset && ::stat(cache->dataPath.c_str(), &st) == 0 && st.st_size > 0 &&
        static_cast<uint64_t>(st.st_size) <= kMaxStageDataFileBytes) {
        existingFileSize = static_cast<uint64_t>(st.st_size);
        NSData *idxData = [NSData dataWithContentsOfFile:indexPathNs options:NSDataReadingMappedIfSafe error:nil];
        if (idxData && idxData.length >= sizeof(StageDiskIndexHeader)) {
            StageDiskIndexHeader hdr{};
            std::memcpy(&hdr, idxData.bytes, sizeof(hdr));
            if (hdr.magic == kStageCacheMagic &&
                hdr.version == kStageCacheVersion &&
                hdr.envHash == cache->envHash &&
                hdr.dataFileSize <= existingFileSize) {
                size_t maxEntries = (idxData.length - sizeof(StageDiskIndexHeader)) / sizeof(rbx_metal::StageDiskIndexEntry);
                size_t count = std::min({static_cast<size_t>(hdr.count), maxEntries, kMaxStageCacheEntries});
                const uint8_t *raw = static_cast<const uint8_t *>(idxData.bytes) + sizeof(StageDiskIndexHeader);
                cache->index.reserve(count);
                for (size_t i = 0; i < count; ++i) {
                    rbx_metal::StageDiskIndexEntry e{};
                    std::memcpy(&e, raw + i * sizeof(e), sizeof(e));
                    if (e.blobLength > 0u && e.blobLength <= (2u * 1024u * 1024u) &&
                        e.fileOffset <= existingFileSize &&
                        static_cast<uint64_t>(e.blobLength) <= (existingFileSize - e.fileOffset)) {
                        rbx_metal::StageDiskIndexRecord irec;
                        irec.disk = e;
                        cache->index[e.spirvHashHi].push_back(std::move(irec));
                        cache->indexedFlagSizeKeys.insert(
                            (static_cast<uint64_t>(e.compileFlags) << 32) | static_cast<uint64_t>(e.spirvSize));
                    }
                }
                cache->fileEndOffset = existingFileSize;
                validExisting = true;
            }
        }
    }

    if (!validExisting) {
        [fm removeItemAtPath:dataPathNs error:nil];
        [fm removeItemAtPath:indexPathNs error:nil];
        cache->index.clear();
        cache->indexedFlagSizeKeys.clear();
        cache->fileEndOffset = 0ull;
    }

    int fd = ::open(cache->dataPath.c_str(), O_RDWR | O_CREAT, 0644);
    if (fd < 0) {
        return nullptr;
    }
#ifdef F_NOCACHE
    ::fcntl(fd, F_NOCACHE, 1);
#endif
    cache->readFd = fd;
    size_t loadedCount = 0u;
    for (const auto &kv : cache->index) loadedCount += kv.second.size();
    NSLog(@"[RewindBoxMetalRHI] Stage AOT SSD cache open (entries=%zu bytes=%llu reset=%u)",
          loadedCount,
          static_cast<unsigned long long>(cache->fileEndOffset),
          validExisting ? 0u : 1u);
    return cache;
}

bool TryReadStageDiskCache(
    const std::shared_ptr<rbx_metal::StageDiskCache> &cache,
    uint64_t hashHi,
    uint64_t hashLo,
    uint32_t spirvSize,
    uint32_t compileFlags,
    StageBlobPayload &outPayload) {
    if (!cache) return false;
    rbx_metal::StageDiskIndexEntry found{};
    int fd = -1;
    bool haveDiskEntry = false;
    {
        std::lock_guard<std::mutex> lk(cache->mutex);
        // Check pending & flushing in-memory writes first (not yet committed to SSD index).
        for (const auto &pw : cache->pendingWrites) {
            if (pw.meta.spirvHashHi == hashHi &&
                pw.meta.spirvHashLo == hashLo &&
                pw.meta.spirvSize == spirvSize &&
                pw.meta.compileFlags == compileFlags) {
                return DeserializeStageBlob(pw.blob.data(), pw.blob.size(), outPayload);
            }
        }
        for (const auto &fw : cache->flushingWrites) {
            if (fw.meta.spirvHashHi == hashHi &&
                fw.meta.spirvHashLo == hashLo &&
                fw.meta.spirvSize == spirvSize &&
                fw.meta.compileFlags == compileFlags) {
                return DeserializeStageBlob(fw.blob.data(), fw.blob.size(), outPayload);
            }
        }
        auto it = cache->index.find(hashHi);
        if (it != cache->index.end()) {
            for (const auto &irec : it->second) {
                const auto &e = irec.disk;
                if (e.spirvHashHi == hashHi &&
                    e.spirvHashLo == hashLo &&
                    e.spirvSize == spirvSize &&
                    e.compileFlags == compileFlags &&
                    e.blobLength > 0u) {
                    found = e;
                    fd = cache->readFd;
                    haveDiskEntry = (fd >= 0);
                    break;
                }
            }
        }
    }
    if (!haveDiskEntry || fd < 0) return false;

    std::vector<uint8_t> raw(found.blobLength);
    size_t got = 0u;
    while (got < found.blobLength) {
        ssize_t n = ::pread(fd, raw.data() + got, found.blobLength - got, static_cast<off_t>(found.fileOffset + got));
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        got += static_cast<size_t>(n);
    }
    if (ComputeBlobChecksum32(raw.data(), raw.size()) != found.blobChecksum) {
        return false;
    }
    return DeserializeStageBlob(raw.data(), raw.size(), outPayload);
}

bool DeserializeStageMetaHeader(
    const uint8_t *buf,
    size_t len,
    uint32_t &outFirstVbSlot,
    uint64_t &outMslHash,
    std::string &outEntryName) {
    size_t pos = 0u;
    auto readPod = [&](auto &v) -> bool {
        if (pos + sizeof(v) > len) return false;
        std::memcpy(&v, buf + pos, sizeof(v));
        pos += sizeof(v);
        return true;
    };
    uint32_t magic = 0u;
    uint32_t tgX = 0u, tgY = 0u, tgZ = 0u;
    uint8_t needsBuf = 0u, dualSrc = 0u;
    uint16_t pad16 = 0u;
    if (!readPod(magic) || magic != kStageBlobMagic) return false;
    if (!readPod(outFirstVbSlot) || !readPod(tgX) || !readPod(tgY) || !readPod(tgZ) ||
        !readPod(needsBuf) || !readPod(dualSrc) || !readPod(pad16) ||
        !readPod(outMslHash)) {
        return false;
    }
    uint32_t skipU32 = 0u;
    uint8_t skipU8 = 0u;
    for (uint32_t s = 0u; s < 8u; ++s) { if (!readPod(skipU32)) return false; }
    for (uint32_t s = 0u; s < 4u; ++s) { if (!readPod(skipU32)) return false; }
    for (uint32_t s = 0u; s < 4u; ++s) { if (!readPod(skipU8)) return false; }
    for (uint32_t s = 0u; s < 4u; ++s) { if (!readPod(skipU32)) return false; }
    uint32_t epLen = 0u;
    if (!readPod(epLen) || epLen == 0u || epLen > 256u || pos + epLen > len) return false;
    outEntryName.assign(reinterpret_cast<const char *>(buf + pos), epLen);
    return true;
}

bool TryReadStageDiskMeta(
    const std::shared_ptr<rbx_metal::StageDiskCache> &cache,
    uint64_t hashHi,
    uint64_t hashLo,
    uint32_t spirvSize,
    uint32_t compileFlags,
    uint32_t &outFirstVbSlot,
    uint64_t &outMslHash,
    std::string &outEntryName) {
    if (!cache) return false;
    rbx_metal::StageDiskIndexEntry found{};
    int fd = -1;
    bool haveDiskEntry = false;
    {
        std::lock_guard<std::mutex> lk(cache->mutex);
        for (const auto &pw : cache->pendingWrites) {
            if (pw.meta.spirvHashHi == hashHi &&
                pw.meta.spirvHashLo == hashLo &&
                pw.meta.spirvSize == spirvSize &&
                pw.meta.compileFlags == compileFlags) {
                return DeserializeStageMetaHeader(
                    pw.blob.data(), pw.blob.size(), outFirstVbSlot, outMslHash, outEntryName);
            }
        }
        for (const auto &fw : cache->flushingWrites) {
            if (fw.meta.spirvHashHi == hashHi &&
                fw.meta.spirvHashLo == hashLo &&
                fw.meta.spirvSize == spirvSize &&
                fw.meta.compileFlags == compileFlags) {
                return DeserializeStageMetaHeader(
                    fw.blob.data(), fw.blob.size(), outFirstVbSlot, outMslHash, outEntryName);
            }
        }
        auto it = cache->index.find(hashHi);
        if (it != cache->index.end()) {
            for (const auto &irec : it->second) {
                const auto &e = irec.disk;
                if (e.spirvHashHi == hashHi &&
                    e.spirvHashLo == hashLo &&
                    e.spirvSize == spirvSize &&
                    e.compileFlags == compileFlags &&
                    e.blobLength > 0u) {
                    if (irec.metaCached) {
                        outFirstVbSlot = irec.cachedFirstVbSlot;
                        outMslHash = irec.cachedMslHash;
                        outEntryName = irec.cachedEntryName;
                        return true;
                    }
                    found = e;
                    fd = cache->readFd;
                    haveDiskEntry = (fd >= 0);
                    break;
                }
            }
        }
    }
    if (!haveDiskEntry || fd < 0) return false;

    const size_t hdrBytes = std::min<size_t>(found.blobLength, 384u);
    uint8_t raw[384];
    size_t got = 0u;
    while (got < hdrBytes) {
        ssize_t n = ::pread(fd, raw + got, hdrBytes - got, static_cast<off_t>(found.fileOffset + got));
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        got += static_cast<size_t>(n);
    }
    if (!DeserializeStageMetaHeader(raw, got, outFirstVbSlot, outMslHash, outEntryName)) {
        return false;
    }
    {
        std::lock_guard<std::mutex> lk(cache->mutex);
        auto it = cache->index.find(hashHi);
        if (it != cache->index.end()) {
            for (auto &irec : it->second) {
                if (irec.disk.spirvHashHi == hashHi &&
                    irec.disk.spirvHashLo == hashLo &&
                    irec.disk.spirvSize == spirvSize &&
                    irec.disk.compileFlags == compileFlags) {
                    irec.cachedFirstVbSlot = outFirstVbSlot;
                    irec.cachedMslHash = outMslHash;
                    irec.cachedEntryName = outEntryName;
                    irec.metaCached = true;
                    break;
                }
            }
        }
    }
    return true;
}

void FlushStageDiskCache(const std::shared_ptr<rbx_metal::StageDiskCache> &cache);

void QueueStageDiskCacheWrite(
    const std::shared_ptr<rbx_metal::StageDiskCache> &cache,
    uint64_t hashHi,
    uint64_t hashLo,
    uint32_t spirvSize,
    uint32_t compileFlags,
    const StageBlobPayload &payload) {
    if (!cache) return;
    std::vector<uint8_t> blob;
    if (!SerializeStageBlob(payload, blob) || blob.empty()) return;
    uint32_t csum = ComputeBlobChecksum32(blob.data(), blob.size());

    bool triggerAutoFlush = false;
    {
        std::lock_guard<std::mutex> lk(cache->mutex);
        if (cache->fileEndOffset + cache->pendingBytes + blob.size() > kMaxStageDataFileBytes) {
            return;
        }
        if (cache->pendingBytes + blob.size() > kMaxStagePendingBytes) {
            return;
        }
        size_t totalIndexed = 0u;
        for (const auto &kv : cache->index) totalIndexed += kv.second.size();
        if (totalIndexed + cache->pendingWrites.size() >= kMaxStageCacheEntries) {
            return;
        }
        auto it = cache->index.find(hashHi);
        if (it != cache->index.end()) {
            for (const auto &irec : it->second) {
                const auto &e = irec.disk;
                if (e.spirvHashHi == hashHi && e.spirvHashLo == hashLo &&
                    e.spirvSize == spirvSize && e.compileFlags == compileFlags) {
                    return;
                }
            }
        }
        for (const auto &pw : cache->pendingWrites) {
            if (pw.meta.spirvHashHi == hashHi && pw.meta.spirvHashLo == hashLo &&
                pw.meta.spirvSize == spirvSize && pw.meta.compileFlags == compileFlags) {
                return;
            }
        }
        for (const auto &fw : cache->flushingWrites) {
            if (fw.meta.spirvHashHi == hashHi && fw.meta.spirvHashLo == hashLo &&
                fw.meta.spirvSize == spirvSize && fw.meta.compileFlags == compileFlags) {
                return;
            }
        }
        rbx_metal::PendingStageDiskRecord rec;
        rec.meta.spirvHashHi = hashHi;
        rec.meta.spirvHashLo = hashLo;
        rec.meta.spirvSize = spirvSize;
        rec.meta.compileFlags = compileFlags;
        rec.meta.fileOffset = 0ull;
        rec.meta.blobLength = static_cast<uint32_t>(blob.size());
        rec.meta.blobChecksum = csum;
        cache->pendingBytes += blob.size();
        rec.blob = std::move(blob);
        cache->pendingWrites.push_back(std::move(rec));
        cache->indexedFlagSizeKeys.insert(
            (static_cast<uint64_t>(compileFlags) << 32) | static_cast<uint64_t>(spirvSize));
        cache->pendingCount.store(static_cast<uint32_t>(cache->pendingWrites.size()), std::memory_order_release);
        if (cache->pendingBytes >= kStageAutoFlushBytes) {
            bool expected = false;
            if (cache->flushInFlight.compare_exchange_strong(expected, true, std::memory_order_acq_rel)) {
                triggerAutoFlush = true;
            }
        }
    }
    if (triggerAutoFlush) {
        std::shared_ptr<rbx_metal::StageDiskCache> cacheCopy = cache;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            FlushStageDiskCache(cacheCopy);
            cacheCopy->flushInFlight.store(false, std::memory_order_release);
        });
    }
}

void FlushStageDiskCache(const std::shared_ptr<rbx_metal::StageDiskCache> &cache) {
    if (!cache) return;
    std::lock_guard<std::mutex> flushLk(cache->flushMutex);
    std::vector<rbx_metal::PendingStageDiskRecord> batch;
    int fd = -1;
    uint64_t writeOffset = 0ull;
    std::string indexPath;
    uint64_t envHash = 0ull;
    {
        std::lock_guard<std::mutex> lk(cache->mutex);
        if (cache->pendingWrites.empty() || cache->readFd < 0) return;
        batch.swap(cache->pendingWrites);
        // Keep a read-only snapshot visible in flushingWrites during disk I/O so concurrent
        // lookups never suffer false misses or queue duplicate writes.
        cache->flushingWrites = batch;
        cache->pendingBytes = 0u;
        cache->pendingCount.store(0u, std::memory_order_release);
        fd = cache->readFd;
        writeOffset = cache->fileEndOffset;
        indexPath = cache->indexPath;
        envHash = cache->envHash;
    }

    std::vector<rbx_metal::StageDiskIndexRecord> committed;
    committed.reserve(batch.size());
    size_t failedIdx = batch.size();
    for (size_t bi = 0u; bi < batch.size(); ++bi) {
        auto &rec = batch[bi];
        if (writeOffset + rec.blob.size() > kMaxStageDataFileBytes) {
            failedIdx = bi;
            break;
        }
        size_t written = 0u;
        bool ok = true;
        while (written < rec.blob.size()) {
            ssize_t n = ::pwrite(fd, rec.blob.data() + written, rec.blob.size() - written,
                                 static_cast<off_t>(writeOffset + written));
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) {
                ok = false;
                break;
            }
            written += static_cast<size_t>(n);
        }
        if (!ok) {
            failedIdx = bi;
            break;
        }
        rec.meta.fileOffset = writeOffset;
        writeOffset += rec.blob.size();
        rbx_metal::StageDiskIndexRecord irec;
        irec.disk = rec.meta;
        if (DeserializeStageMetaHeader(
                rec.blob.data(),
                std::min<size_t>(rec.blob.size(), 384u),
                irec.cachedFirstVbSlot,
                irec.cachedMslHash,
                irec.cachedEntryName)) {
            irec.metaCached = true;
        }
        committed.push_back(std::move(irec));
    }
    if (committed.empty()) {
        std::lock_guard<std::mutex> lk(cache->mutex);
        // Restore failed batch back into pendingWrites so transient I/O errors never drop stages.
        for (size_t bi = 0u; bi < batch.size(); ++bi) {
            cache->pendingBytes += batch[bi].blob.size();
            cache->pendingWrites.push_back(std::move(batch[bi]));
        }
        cache->pendingCount.store(static_cast<uint32_t>(cache->pendingWrites.size()), std::memory_order_release);
        cache->flushingWrites.clear();
        return;
    }
    (void)::fsync(fd);

    std::vector<rbx_metal::StageDiskIndexEntry> allEntries;
    {
        std::lock_guard<std::mutex> lk(cache->mutex);
        cache->fileEndOffset = std::max(cache->fileEndOffset, writeOffset);
        for (auto &irec : committed) {
            uint64_t keyHi = irec.disk.spirvHashHi;
            cache->index[keyHi].push_back(std::move(irec));
        }
        if (failedIdx < batch.size()) {
            for (size_t bi = failedIdx; bi < batch.size(); ++bi) {
                cache->pendingBytes += batch[bi].blob.size();
                cache->pendingWrites.push_back(std::move(batch[bi]));
            }
            cache->pendingCount.store(static_cast<uint32_t>(cache->pendingWrites.size()), std::memory_order_release);
        }
        cache->flushingWrites.clear();
        size_t total = 0u;
        for (const auto &kv : cache->index) total += kv.second.size();
        allEntries.reserve(total);
        for (const auto &kv : cache->index) {
            for (const auto &irec : kv.second) allEntries.push_back(irec.disk);
        }
        writeOffset = cache->fileEndOffset;
    }

    @autoreleasepool {
        NSString *idxNs = [NSString stringWithUTF8String:indexPath.c_str()];
        if (!idxNs || allEntries.empty()) return;
        NSFileManager *fm = [NSFileManager defaultManager];
        StageDiskIndexHeader hdr{};
        hdr.magic = kStageCacheMagic;
        hdr.version = kStageCacheVersion;
        hdr.count = static_cast<uint32_t>(allEntries.size());
        hdr.envHash = envHash;
        hdr.dataFileSize = writeOffset;
        NSMutableData *buf = [NSMutableData dataWithCapacity:sizeof(hdr) + allEntries.size() * sizeof(rbx_metal::StageDiskIndexEntry)];
        [buf appendBytes:&hdr length:sizeof(hdr)];
        [buf appendBytes:allEntries.data() length:allEntries.size() * sizeof(rbx_metal::StageDiskIndexEntry)];
        NSString *tmpPath = [idxNs stringByAppendingString:@".tmp"];
        if (![buf writeToFile:tmpPath atomically:NO]) {
            [fm removeItemAtPath:tmpPath error:nil];
            return;
        }
        NSURL *tmpUrl = [NSURL fileURLWithPath:tmpPath isDirectory:NO];
        NSURL *dstUrl = [NSURL fileURLWithPath:idxNs isDirectory:NO];
        NSError *repErr = nil;
        if (![fm replaceItemAtURL:dstUrl
                    withItemAtURL:tmpUrl
                   backupItemName:nil
                          options:NSFileManagerItemReplacementUsingNewMetadataOnly
                 resultingItemURL:nil
                            error:&repErr]) {
            [fm removeItemAtPath:idxNs error:nil];
            if (![fm moveItemAtURL:tmpUrl toURL:dstUrl error:nil]) {
                [fm removeItemAtPath:tmpPath error:nil];
            }
        }
        NSLog(@"[RewindBoxMetalRHI] Stage AOT SSD cache flushed (added=%zu total=%zu bytes=%llu)",
              committed.size(), allEntries.size(), static_cast<unsigned long long>(writeOffset));
    }
}

struct ActiveCompileGuard {
    std::shared_ptr<rbx_metal::AsyncDeviceState> state;
    explicit ActiveCompileGuard(const std::shared_ptr<rbx_metal::AsyncDeviceState> &st) : state(st) {
        if (state) {
            state->activeCompiles.fetch_add(1u, std::memory_order_acq_rel);
        }
    }
    ~ActiveCompileGuard() {
        if (state) {
            uint64_t nowNs = static_cast<uint64_t>(
                std::chrono::duration_cast<std::chrono::nanoseconds>(
                    std::chrono::steady_clock::now().time_since_epoch()).count());
            state->lastCompileEndNs.store(nowNs, std::memory_order_release);
            state->activeCompiles.fetch_sub(1u, std::memory_order_acq_rel);
        }
    }
};

struct AtomicFlagGuard {
    std::shared_ptr<std::atomic<bool>> flag;
    explicit AtomicFlagGuard(const std::shared_ptr<std::atomic<bool>> &f) : flag(f) {
        if (flag) {
            flag->store(true, std::memory_order_release);
        }
    }
    ~AtomicFlagGuard() {
        if (flag) {
            flag->store(false, std::memory_order_release);
        }
    }
};

struct PendingArchiveAddGuard {
    std::shared_ptr<std::atomic<uint32_t>> counter;
    explicit PendingArchiveAddGuard(const std::shared_ptr<std::atomic<uint32_t>> &c) : counter(c) {}
    ~PendingArchiveAddGuard() {
        if (counter) {
            counter->fetch_sub(1u, std::memory_order_acq_rel);
        }
    }
};

#if RBX_HAS_METAL4_SDK
constexpr uint32_t kMaxMetal4ArchiveShards = 255u; // primary + .s1..s255 = 256 shards max
constexpr size_t   kMaxMetal4ArchiveKeys   = 65536u;
constexpr uint64_t kMetal4KeysMagic        = 0x314B344D58425255ull; // "URBX M4K1"
constexpr uint32_t kMetal4KeysVersionV1    = 1u;
constexpr uint32_t kMetal4KeysVersion      = 2u;
constexpr uint32_t kMetal4UnknownShardId   = UINT32_MAX;

struct Metal4KeysHeader {
    uint64_t magic;
    uint32_t version;
    uint32_t count;
    uint64_t envHash;
};

struct Metal4KeyShardDiskEntry {
    uint64_t key;
    uint32_t shardId;
    uint32_t reserved;
};

std::shared_ptr<rbx_metal::Metal4WorkerCompilerSlot> GetOrCreateWorkerCompilerSlot(
    rbx_metal::DeviceContext *ctx,
    id<MTLDevice> mtlDev) {
    if (!ctx || !mtlDev || !ctx->hasMetal4Compiler) {
        return nullptr;
    }
    if (@available(iOS 26.0, macOS 26.0, *)) {
        const uint64_t devInst = ctx->deviceInstanceId;
        if (devInst == 0ull) {
            return nullptr;
        }
        thread_local std::unordered_map<uint64_t, std::weak_ptr<rbx_metal::Metal4WorkerCompilerSlot>> tlsSlots;
        if (tlsSlots.size() > 8u) {
            for (auto it = tlsSlots.begin(); it != tlsSlots.end();) {
                if (it->second.expired()) it = tlsSlots.erase(it);
                else ++it;
            }
        }
        auto it = tlsSlots.find(devInst);
        if (it != tlsSlots.end()) {
            if (auto existing = it->second.lock()) {
                if (existing->libCompiler != nil) {
                    return existing;
                }
            }
        }

        auto slot = std::make_shared<rbx_metal::Metal4WorkerCompilerSlot>();
        slot->deviceInstanceId = devInst;
        @try {
            // Serializer-free per-worker compiler for MSL->MTLLibrary and warm lookupArchives hits.
            // Capturing compiler + MTL4PipelineDataSetSerializer are created lazily only on cold PSO misses.
            MTL4CompilerDescriptor *cdesc = [[MTL4CompilerDescriptor alloc] init];
            cdesc.label = @"RewindBoxMetal4WorkerLibCompiler";
            NSError *err = nil;
            id<MTL4Compiler> libComp = [mtlDev newCompilerWithDescriptor:cdesc error:&err];
            if (!libComp) {
                return nullptr;
            }
            slot->libCompiler = libComp;
        } @catch (NSException *) {
            return nullptr;
        }

        {
            std::lock_guard<std::mutex> regLk(ctx->m4CompilerRegistryMutex);
            if (ctx->asyncState && ctx->asyncState->destroyed.load(std::memory_order_acquire)) {
                slot->libCompiler = nil;
                return nullptr;
            }
            ctx->m4WorkerCompilers.push_back(slot);
        }
        tlsSlots[devInst] = slot;
        return slot;
    }
    return nullptr;
}

std::shared_ptr<rbx_metal::Metal4WorkerCompilerSlot> GetOrCreateSharedCaptureSlot(
    rbx_metal::DeviceContext *ctx,
    id<MTLDevice> mtlDev,
    size_t slotIndex = 0u) {
    if (!ctx || !mtlDev || !ctx->hasMetal4Compiler || slotIndex >= ctx->sharedM4CaptureSlots.size()) {
        return nullptr;
    }
    if (@available(iOS 26.0, macOS 26.0, *)) {
        std::lock_guard<std::mutex> regLk(ctx->m4CompilerRegistryMutex);
        if (ctx->asyncState && ctx->asyncState->destroyed.load(std::memory_order_acquire)) {
            return nullptr;
        }
        if (!ctx->sharedM4CaptureSlots[slotIndex]) {
            auto slot = std::make_shared<rbx_metal::Metal4WorkerCompilerSlot>();
            slot->deviceInstanceId = ctx->deviceInstanceId;
            ctx->sharedM4CaptureSlots[slotIndex] = std::move(slot);
        }
        return ctx->sharedM4CaptureSlots[slotIndex];
    }
    return nullptr;
}

id EnsureWorkerCaptureCompilerLocked(
    rbx_metal::Metal4WorkerCompilerSlot *slot,
    id<MTLDevice> mtlDev) {
    if (!slot || !mtlDev) {
        return nil;
    }
    if (@available(iOS 26.0, macOS 26.0, *)) {
        if (slot->captureCompiler != nil) {
            return slot->captureCompiler;
        }
        @try {
            MTL4PipelineDataSetSerializerDescriptor *sdesc = [[MTL4PipelineDataSetSerializerDescriptor alloc] init];
            sdesc.configuration = MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
            id<MTL4PipelineDataSetSerializer> serializer = [mtlDev newPipelineDataSetSerializerWithDescriptor:sdesc];

            MTL4CompilerDescriptor *cdesc = [[MTL4CompilerDescriptor alloc] init];
            cdesc.label = @"RewindBoxMetal4WorkerCaptureCompiler";
            if (serializer) {
                cdesc.pipelineDataSetSerializer = serializer;
            }
            NSError *err = nil;
            id<MTL4Compiler> comp = [mtlDev newCompilerWithDescriptor:cdesc error:&err];
            if (!comp && serializer) {
                cdesc.pipelineDataSetSerializer = nil;
                serializer = nil;
                err = nil;
                comp = [mtlDev newCompilerWithDescriptor:cdesc error:&err];
            }
            if (!comp) {
                return nil;
            }
            slot->captureCompiler = comp;
            slot->serializer = serializer;
            return comp;
        } @catch (NSException *) {
            return nil;
        }
    }
    return nil;
}
#endif

// Yield background MTLBinaryArchive population while foreground/demand shader or PSO compiles
// are using Apple's global MTLCompilerService XPC daemon, plus a short quiet cooldown so
// archive writes never contend with active shader bursts.
bool WaitForActiveCompilesToQuiet(
    const std::shared_ptr<rbx_metal::AsyncDeviceState> &st,
    const std::shared_ptr<std::atomic<bool>> &serializing) {
    constexpr uint64_t kQuietCooldownNs = 250ull * 1000ull * 1000ull; // 250 ms
    for (int i = 0; i < 80; ++i) {
        if (st && (st->destroyed.load(std::memory_order_acquire) ||
                   st->memoryWarningActive.load(std::memory_order_acquire) ||
                   st->backgrounded.load(std::memory_order_acquire))) {
            return false;
        }
        if (serializing && serializing->load(std::memory_order_acquire)) {
            return true;
        }
        if (!st) {
            return true;
        }
        if (st->activeCompiles.load(std::memory_order_acquire) == 0u) {
            uint64_t lastEnd = st->lastCompileEndNs.load(std::memory_order_acquire);
            if (lastEnd == 0ull) {
                return true;
            }
            uint64_t nowNs = static_cast<uint64_t>(
                std::chrono::duration_cast<std::chrono::nanoseconds>(
                    std::chrono::steady_clock::now().time_since_epoch()).count());
            if (nowNs >= lastEnd && (nowNs - lastEnd) >= kQuietCooldownNs) {
                return true;
            }
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(15));
    }
    return false;
}

inline uint64_t HashBytesFnv1aStep(uint64_t h, const void *data, size_t len) {
    const uint8_t *p = static_cast<const uint8_t *>(data);
    for (size_t i = 0; i < len; ++i) {
        h ^= p[i];
        h *= 1099511628211ull;
    }
    return h;
}

uint64_t HashBytesFnv1a(const void *data, size_t len, uint64_t seed = 14695981039346656037ull) {
    return HashBytesFnv1aStep(seed, data, len);
}

inline uint64_t HashBytesAlt64Step(uint64_t h, const void *data, size_t len) {
    const uint8_t *p = static_cast<const uint8_t *>(data);
    for (size_t i = 0; i < len; ++i) {
        h ^= static_cast<uint64_t>(p[i]) + 0x9e3779b97f4a7c15ull + (h << 6) + (h >> 2);
    }
    return h;
}

inline uint64_t HashBytesAlt64Finalize(uint64_t h) {
    h ^= h >> 30;
    h *= 0xbf58476d1ce4e5b9ull;
    h ^= h >> 27;
    h *= 0x94d049bb133111ebull;
    h ^= h >> 31;
    return h;
}

uint64_t HashBytesAlt64(const void *data, size_t len) {
    uint64_t h = 0x9e3779b97f4a7c15ull ^ static_cast<uint64_t>(len);
    return HashBytesAlt64Finalize(HashBytesAlt64Step(h, data, len));
}

void CopyErrorMsg(char *buf, int32_t cap, const char *msg) {
    if (!buf || cap <= 0) return;
    if (!msg) msg = "";
    size_t n = std::min(std::strlen(msg), static_cast<size_t>(cap - 1));
    std::memcpy(buf, msg, n);
    buf[n] = '\0';
}

spv::ExecutionModel ToSpvModel(uint32_t stage) {
    switch (stage) {
        case RBX_METAL_STAGE_VERTEX:   return spv::ExecutionModelVertex;
        case RBX_METAL_STAGE_FRAGMENT: return spv::ExecutionModelFragment;
        case RBX_METAL_STAGE_COMPUTE:  return spv::ExecutionModelGLCompute;
        default:                       return spv::ExecutionModelMax;
    }
}

MTLVertexFormat ToMetalVertexFormat(uint32_t fmt) {
    switch (fmt) {
        case RBX_METAL_VFMT_UCHAR:         return MTLVertexFormatUChar;
        case RBX_METAL_VFMT_CHAR:          return MTLVertexFormatChar;
        case RBX_METAL_VFMT_UCHAR_NORM:    return MTLVertexFormatUCharNormalized;
        case RBX_METAL_VFMT_CHAR_NORM:     return MTLVertexFormatCharNormalized;
        case RBX_METAL_VFMT_UCHAR2:        return MTLVertexFormatUChar2;
        case RBX_METAL_VFMT_CHAR2:         return MTLVertexFormatChar2;
        case RBX_METAL_VFMT_UCHAR2_NORM:   return MTLVertexFormatUChar2Normalized;
        case RBX_METAL_VFMT_CHAR2_NORM:    return MTLVertexFormatChar2Normalized;
        case RBX_METAL_VFMT_UCHAR3:        return MTLVertexFormatUChar3;
        case RBX_METAL_VFMT_CHAR3:         return MTLVertexFormatChar3;
        case RBX_METAL_VFMT_UCHAR3_NORM:   return MTLVertexFormatUChar3Normalized;
        case RBX_METAL_VFMT_CHAR3_NORM:    return MTLVertexFormatChar3Normalized;
        case RBX_METAL_VFMT_UCHAR4:        return MTLVertexFormatUChar4;
        case RBX_METAL_VFMT_CHAR4:         return MTLVertexFormatChar4;
        case RBX_METAL_VFMT_UCHAR4_NORM:   return MTLVertexFormatUChar4Normalized;
        case RBX_METAL_VFMT_CHAR4_NORM:    return MTLVertexFormatChar4Normalized;
        case RBX_METAL_VFMT_USHORT:        return MTLVertexFormatUShort;
        case RBX_METAL_VFMT_SHORT:         return MTLVertexFormatShort;
        case RBX_METAL_VFMT_USHORT_NORM:   return MTLVertexFormatUShortNormalized;
        case RBX_METAL_VFMT_SHORT_NORM:    return MTLVertexFormatShortNormalized;
        case RBX_METAL_VFMT_HALF:          return MTLVertexFormatHalf;
        case RBX_METAL_VFMT_USHORT2:       return MTLVertexFormatUShort2;
        case RBX_METAL_VFMT_SHORT2:        return MTLVertexFormatShort2;
        case RBX_METAL_VFMT_USHORT2_NORM:  return MTLVertexFormatUShort2Normalized;
        case RBX_METAL_VFMT_SHORT2_NORM:   return MTLVertexFormatShort2Normalized;
        case RBX_METAL_VFMT_HALF2:         return MTLVertexFormatHalf2;
        case RBX_METAL_VFMT_USHORT3:       return MTLVertexFormatUShort3;
        case RBX_METAL_VFMT_SHORT3:        return MTLVertexFormatShort3;
        case RBX_METAL_VFMT_USHORT3_NORM:  return MTLVertexFormatUShort3Normalized;
        case RBX_METAL_VFMT_SHORT3_NORM:   return MTLVertexFormatShort3Normalized;
        case RBX_METAL_VFMT_HALF3:         return MTLVertexFormatHalf3;
        case RBX_METAL_VFMT_USHORT4:       return MTLVertexFormatUShort4;
        case RBX_METAL_VFMT_SHORT4:        return MTLVertexFormatShort4;
        case RBX_METAL_VFMT_USHORT4_NORM:  return MTLVertexFormatUShort4Normalized;
        case RBX_METAL_VFMT_SHORT4_NORM:   return MTLVertexFormatShort4Normalized;
        case RBX_METAL_VFMT_HALF4:         return MTLVertexFormatHalf4;
        case RBX_METAL_VFMT_FLOAT:         return MTLVertexFormatFloat;
        case RBX_METAL_VFMT_FLOAT2:        return MTLVertexFormatFloat2;
        case RBX_METAL_VFMT_FLOAT3:        return MTLVertexFormatFloat3;
        case RBX_METAL_VFMT_FLOAT4:        return MTLVertexFormatFloat4;
        case RBX_METAL_VFMT_UINT:          return MTLVertexFormatUInt;
        case RBX_METAL_VFMT_INT:           return MTLVertexFormatInt;
        case RBX_METAL_VFMT_UINT2:         return MTLVertexFormatUInt2;
        case RBX_METAL_VFMT_INT2:          return MTLVertexFormatInt2;
        case RBX_METAL_VFMT_UINT3:         return MTLVertexFormatUInt3;
        case RBX_METAL_VFMT_INT3:          return MTLVertexFormatInt3;
        case RBX_METAL_VFMT_UINT4:         return MTLVertexFormatUInt4;
        case RBX_METAL_VFMT_INT4:          return MTLVertexFormatInt4;
        case RBX_METAL_VFMT_INT1010102_NORM:  return MTLVertexFormatInt1010102Normalized;
        case RBX_METAL_VFMT_UINT1010102_NORM: return MTLVertexFormatUInt1010102Normalized;
        case RBX_METAL_VFMT_BGRA8_NORM:       return MTLVertexFormatUChar4Normalized_BGRA;
        default:                              return MTLVertexFormatFloat4;
    }
}

uint32_t VertexFormatByteSize(uint32_t fmt) {
    switch (fmt) {
        case RBX_METAL_VFMT_UCHAR:
        case RBX_METAL_VFMT_CHAR:
        case RBX_METAL_VFMT_UCHAR_NORM:
        case RBX_METAL_VFMT_CHAR_NORM:
            return 1u;
        case RBX_METAL_VFMT_UCHAR2:
        case RBX_METAL_VFMT_CHAR2:
        case RBX_METAL_VFMT_UCHAR2_NORM:
        case RBX_METAL_VFMT_CHAR2_NORM:
        case RBX_METAL_VFMT_USHORT:
        case RBX_METAL_VFMT_SHORT:
        case RBX_METAL_VFMT_USHORT_NORM:
        case RBX_METAL_VFMT_SHORT_NORM:
        case RBX_METAL_VFMT_HALF:
            return 2u;
        case RBX_METAL_VFMT_UCHAR3:
        case RBX_METAL_VFMT_CHAR3:
        case RBX_METAL_VFMT_UCHAR3_NORM:
        case RBX_METAL_VFMT_CHAR3_NORM:
            return 3u;
        case RBX_METAL_VFMT_UCHAR4:
        case RBX_METAL_VFMT_CHAR4:
        case RBX_METAL_VFMT_UCHAR4_NORM:
        case RBX_METAL_VFMT_CHAR4_NORM:
        case RBX_METAL_VFMT_USHORT2:
        case RBX_METAL_VFMT_SHORT2:
        case RBX_METAL_VFMT_USHORT2_NORM:
        case RBX_METAL_VFMT_SHORT2_NORM:
        case RBX_METAL_VFMT_HALF2:
        case RBX_METAL_VFMT_FLOAT:
        case RBX_METAL_VFMT_UINT:
        case RBX_METAL_VFMT_INT:
        case RBX_METAL_VFMT_INT1010102_NORM:
        case RBX_METAL_VFMT_UINT1010102_NORM:
        case RBX_METAL_VFMT_BGRA8_NORM:
            return 4u;
        case RBX_METAL_VFMT_USHORT3:
        case RBX_METAL_VFMT_SHORT3:
        case RBX_METAL_VFMT_USHORT3_NORM:
        case RBX_METAL_VFMT_SHORT3_NORM:
        case RBX_METAL_VFMT_HALF3:
            return 6u;
        case RBX_METAL_VFMT_USHORT4:
        case RBX_METAL_VFMT_SHORT4:
        case RBX_METAL_VFMT_USHORT4_NORM:
        case RBX_METAL_VFMT_SHORT4_NORM:
        case RBX_METAL_VFMT_HALF4:
        case RBX_METAL_VFMT_FLOAT2:
        case RBX_METAL_VFMT_UINT2:
        case RBX_METAL_VFMT_INT2:
            return 8u;
        case RBX_METAL_VFMT_FLOAT3:
        case RBX_METAL_VFMT_UINT3:
        case RBX_METAL_VFMT_INT3:
            return 12u;
        case RBX_METAL_VFMT_FLOAT4:
        case RBX_METAL_VFMT_UINT4:
        case RBX_METAL_VFMT_INT4:
        default:
            return 16u;
    }
}

MTLBlendOperation ToMetalBlendOp(uint8_t op) {
    switch (op) {
        case 1: return MTLBlendOperationSubtract;
        case 2: return MTLBlendOperationReverseSubtract;
        case 3: return MTLBlendOperationMin;
        case 4: return MTLBlendOperationMax;
        case 0:
        default: return MTLBlendOperationAdd;
    }
}

MTLBlendFactor ToMetalBlendFactor(uint8_t f) {
    switch (f) {
        case 0:  return MTLBlendFactorZero;
        case 1:  return MTLBlendFactorOne;
        case 2:  return MTLBlendFactorSourceColor;
        case 3:  return MTLBlendFactorOneMinusSourceColor;
        case 4:  return MTLBlendFactorSourceAlpha;
        case 5:  return MTLBlendFactorOneMinusSourceAlpha;
        case 6:  return MTLBlendFactorDestinationColor;
        case 7:  return MTLBlendFactorOneMinusDestinationColor;
        case 8:  return MTLBlendFactorDestinationAlpha;
        case 9:  return MTLBlendFactorOneMinusDestinationAlpha;
        case 10: return MTLBlendFactorSourceAlphaSaturated;
        case 11: return MTLBlendFactorBlendColor;
        case 12: return MTLBlendFactorOneMinusBlendColor;
        case 13: return MTLBlendFactorBlendAlpha;
        case 14: return MTLBlendFactorOneMinusBlendAlpha;
        case 15: return MTLBlendFactorSource1Color;
        case 16: return MTLBlendFactorOneMinusSource1Color;
        case 17: return MTLBlendFactorSource1Alpha;
        case 18: return MTLBlendFactorOneMinusSource1Alpha;
        default: return MTLBlendFactorOne;
    }
}

MTLColorWriteMask ToMetalColorMask(uint8_t m) {
    MTLColorWriteMask out = MTLColorWriteMaskNone;
    if (m & 1u) out |= MTLColorWriteMaskRed;
    if (m & 2u) out |= MTLColorWriteMaskGreen;
    if (m & 4u) out |= MTLColorWriteMaskBlue;
    if (m & 8u) out |= MTLColorWriteMaskAlpha;
    return out;
}

MTLPrimitiveTopologyClass ToMetalTopologyClass(uint32_t cls) {
    switch (cls) {
        case RBX_METAL_TOPO_CLASS_POINT: return MTLPrimitiveTopologyClassPoint;
        case RBX_METAL_TOPO_CLASS_LINE:  return MTLPrimitiveTopologyClassLine;
        case RBX_METAL_TOPO_CLASS_TRIANGLE:
        default:
            return MTLPrimitiveTopologyClassTriangle;
    }
}

rbx_metal_render_pipeline_desc_t CanonicalizeRenderPipelineDesc(
    const rbx_metal_render_pipeline_desc_t &in,
    id<MTLDevice> mtlDev,
    bool fsHasDualSource) {
    rbx_metal_render_pipeline_desc_t out = in;
    const uint32_t colorCount = std::min(out.color_count, 8u);
    const uint32_t attribCount = std::min(out.attrib_count, 32u);
    const uint32_t vbCount = std::min(out.vb_layout_count, 32u);
    out.color_count = colorCount;
    out.attrib_count = attribCount;
    out.vb_layout_count = vbCount;

    uint32_t sampleCount = std::max(1u, out.sample_count);
#if !TARGET_OS_OSX
    if (sampleCount > 1u) {
        for (uint32_t i = 0u; i < colorCount; ++i) {
            if (out.color_formats[i] != RBX_METAL_FMT_INVALID &&
                rbx_metal::Is32BitPerChannelFormat(out.color_formats[i])) {
                sampleCount = 1u;
                break;
            }
        }
    }
#endif
    if (mtlDev && sampleCount > 1u && ![mtlDev supportsTextureSampleCount:sampleCount]) {
        if (sampleCount > 4u && [mtlDev supportsTextureSampleCount:4u]) sampleCount = 4u;
        else if (sampleCount > 2u && [mtlDev supportsTextureSampleCount:2u]) sampleCount = 2u;
        else sampleCount = 1u;
    }
    out.sample_count = sampleCount;

    uint32_t activeColors = 0u;
    for (uint32_t i = 0u; i < colorCount; ++i) {
        uint32_t rawCf = out.color_formats[i];
        if (rawCf == RBX_METAL_FMT_INVALID ||
            rbx_metal::IsCompressedPixelFormat(rawCf) ||
            rbx_metal::IsDepthOrStencilPixelFormat(rawCf) ||
            rbx_metal::ToMetalPixelFormat(rawCf) == MTLPixelFormatInvalid) {
            out.color_formats[i] = RBX_METAL_FMT_INVALID;
            continue;
        }
        activeColors++;
    }
    for (uint32_t i = colorCount; i < 8u; ++i) {
        out.color_formats[i] = RBX_METAL_FMT_INVALID;
        out.blends[i] = rbx_metal_blend_attachment_t{};
    }

    const bool allowDualSrc = (out.rasterization_enabled != 0u) && fsHasDualSource && activeColors <= 1u;
    auto sanitizeFactor = [allowDualSrc](uint8_t f) -> uint8_t {
        if (!allowDualSrc) {
            if (f == 15u) return 2u;
            if (f == 16u) return 3u;
            if (f == 17u) return 4u;
            if (f == 18u) return 5u;
        }
        return f;
    };

    for (uint32_t i = 0u; i < colorCount; ++i) {
        uint32_t rawCf = out.color_formats[i];
        auto &b = out.blends[i];
        if (rawCf == RBX_METAL_FMT_INVALID) {
            b = rbx_metal_blend_attachment_t{};
            continue;
        }
        bool allowBlend = !rbx_metal::IsIntegerPixelFormat(rawCf) &&
                          rawCf != RBX_METAL_FMT_RGB9E5_FLOAT;
#if !TARGET_OS_OSX
        if (rawCf == RBX_METAL_FMT_R32_FLOAT ||
            rawCf == RBX_METAL_FMT_RG32_FLOAT ||
            rawCf == RBX_METAL_FMT_RGBA32_FLOAT) {
            allowBlend = false;
        }
#endif
        if (b.enable && allowBlend) {
            uint8_t sr = sanitizeFactor(b.src_rgb);
            uint8_t dr = sanitizeFactor(b.dst_rgb);
            uint8_t sa = sanitizeFactor(b.src_alpha);
            uint8_t da = sanitizeFactor(b.dst_alpha);
            // Collapse mathematical no-op blend: Add(One, Zero) on both RGB and alpha.
            if (b.rgb_op == 0u && b.alpha_op == 0u &&
                sr == 1u && dr == 0u && sa == 1u && da == 0u) {
                b.enable = 0u;
                b.rgb_op = 0u;
                b.alpha_op = 0u;
                b.src_rgb = 0u;
                b.dst_rgb = 0u;
                b.src_alpha = 0u;
                b.dst_alpha = 0u;
            } else {
                b.enable = 1u;
                b.src_rgb = sr;
                b.dst_rgb = dr;
                b.src_alpha = sa;
                b.dst_alpha = da;
            }
        } else {
            b.enable = 0u;
            b.rgb_op = 0u;
            b.alpha_op = 0u;
            b.src_rgb = 0u;
            b.dst_rgb = 0u;
            b.src_alpha = 0u;
            b.dst_alpha = 0u;
        }
    }

    for (uint32_t i = attribCount; i < 32u; ++i) {
        out.attribs[i] = rbx_metal_vertex_attrib_t{};
    }
    for (uint32_t i = vbCount; i < 32u; ++i) {
        out.vb_layouts[i] = rbx_metal_vertex_buffer_layout_t{};
    }
    return out;
}

uint64_t ComputeRenderPsoHash(
    const rbx_metal_render_pipeline_desc_t &d,
    const rbx_metal::ShaderRecord &vs,
    const rbx_metal::ShaderRecord *fs,
    bool depthStencilAgnostic = false) {
    uint64_t h = 14695981039346656037ull;
    h = HashBytesFnv1a(&vs.mslHash, sizeof(vs.mslHash), h);
    h = HashBytesFnv1a(vs.entryName.data(), vs.entryName.size(), h);
    h = HashBytesFnv1a(&vs.preciseMath, sizeof(vs.preciseMath), h);
    if (fs) {
        h = HashBytesFnv1a(&fs->mslHash, sizeof(fs->mslHash), h);
        h = HashBytesFnv1a(fs->entryName.data(), fs->entryName.size(), h);
        h = HashBytesFnv1a(&fs->preciseMath, sizeof(fs->preciseMath), h);
    }
    const uint32_t colorCount = std::min(d.color_count, 8u);
    const uint32_t attribCount = std::min(d.attrib_count, 32u);
    const uint32_t vbCount = std::min(d.vb_layout_count, 32u);
    if (!depthStencilAgnostic) {
        h = HashBytesFnv1a(&d.depth_format, sizeof(d.depth_format), h);
        h = HashBytesFnv1a(&d.stencil_format, sizeof(d.stencil_format), h);
    }
    h = HashBytesFnv1a(&d.sample_count, sizeof(d.sample_count), h);
    h = HashBytesFnv1a(&colorCount, sizeof(colorCount), h);
    h = HashBytesFnv1a(&d.topology_class, sizeof(d.topology_class), h);
    h = HashBytesFnv1a(&attribCount, sizeof(attribCount), h);
    h = HashBytesFnv1a(&vbCount, sizeof(vbCount), h);
    h = HashBytesFnv1a(&d.alpha_to_coverage, sizeof(d.alpha_to_coverage), h);
    h = HashBytesFnv1a(&d.alpha_to_one, sizeof(d.alpha_to_one), h);
    h = HashBytesFnv1a(&d.rasterization_enabled, sizeof(d.rasterization_enabled), h);
    for (uint32_t i = 0u; i < colorCount; ++i) {
        h = HashBytesFnv1a(&d.color_formats[i], sizeof(d.color_formats[i]), h);
        const auto &b = d.blends[i];
        const uint8_t blendBytes[8] = {
            b.enable, b.write_mask, b.rgb_op, b.alpha_op,
            b.src_rgb, b.dst_rgb, b.src_alpha, b.dst_alpha
        };
        h = HashBytesFnv1a(blendBytes, sizeof(blendBytes), h);
    }
    for (uint32_t i = 0u; i < attribCount; ++i) {
        const auto &a = d.attribs[i];
        const uint32_t attribWords[4] = { a.location, a.buffer_slot, a.offset, a.vertex_format };
        h = HashBytesFnv1a(attribWords, sizeof(attribWords), h);
    }
    for (uint32_t i = 0u; i < vbCount; ++i) {
        const auto &v = d.vb_layouts[i];
        const uint32_t vbWords[4] = { v.slot, v.stride, v.step_function, v.step_rate };
        h = HashBytesFnv1a(vbWords, sizeof(vbWords), h);
    }
    return h;
}

#if RBX_HAS_METAL4_SDK
uint64_t ComputeMetal4EnvHash(id<MTLDevice> mtlDev) {
    uint64_t h = 0x454E564D34563130ull;
    NSString *osVer = [[NSProcessInfo processInfo] operatingSystemVersionString];
    if (osVer) {
        const char *u = [osVer UTF8String];
        if (u) h = HashBytesFnv1a(u, std::strlen(u), h);
    }
    NSString *devName = mtlDev ? [mtlDev name] : nil;
    if (devName) {
        const char *u = [devName UTF8String];
        if (u) h = HashBytesFnv1a(u, std::strlen(u), h);
    }
    const char *tag = "msl32_m4_v1";
    h = HashBytesFnv1a(tag, std::strlen(tag), h);
    return h;
}

uint64_t ComputeMetal4RenderArchiveKey(
    const rbx_metal_render_pipeline_desc_t &d,
    const rbx_metal::ShaderRecord &vs,
    const rbx_metal::ShaderRecord *fs) {
    // Metal 4 render pipelines are depth/stencil format agnostic, so omit depth_format/stencil_format.
    uint64_t h = 0x52454E444D344B31ull;
    h = HashBytesFnv1a(&vs.mslHash, sizeof(vs.mslHash), h);
    h = HashBytesFnv1a(vs.entryName.data(), vs.entryName.size(), h);
    h = HashBytesFnv1a(&vs.preciseMath, sizeof(vs.preciseMath), h);
    if (fs) {
        h = HashBytesFnv1a(&fs->mslHash, sizeof(fs->mslHash), h);
        h = HashBytesFnv1a(fs->entryName.data(), fs->entryName.size(), h);
        h = HashBytesFnv1a(&fs->preciseMath, sizeof(fs->preciseMath), h);
    }
    const uint32_t colorCount = std::min(d.color_count, 8u);
    const uint32_t attribCount = std::min(d.attrib_count, 32u);
    const uint32_t vbCount = std::min(d.vb_layout_count, 32u);
    h = HashBytesFnv1a(&d.sample_count, sizeof(d.sample_count), h);
    h = HashBytesFnv1a(&colorCount, sizeof(colorCount), h);
    h = HashBytesFnv1a(&d.topology_class, sizeof(d.topology_class), h);
    h = HashBytesFnv1a(&attribCount, sizeof(attribCount), h);
    h = HashBytesFnv1a(&vbCount, sizeof(vbCount), h);
    h = HashBytesFnv1a(&d.alpha_to_coverage, sizeof(d.alpha_to_coverage), h);
    h = HashBytesFnv1a(&d.alpha_to_one, sizeof(d.alpha_to_one), h);
    h = HashBytesFnv1a(&d.rasterization_enabled, sizeof(d.rasterization_enabled), h);
    for (uint32_t i = 0u; i < colorCount; ++i) {
        h = HashBytesFnv1a(&d.color_formats[i], sizeof(d.color_formats[i]), h);
        const auto &b = d.blends[i];
        const uint8_t blendBytes[8] = {
            b.enable, b.write_mask, b.rgb_op, b.alpha_op,
            b.src_rgb, b.dst_rgb, b.src_alpha, b.dst_alpha
        };
        h = HashBytesFnv1a(blendBytes, sizeof(blendBytes), h);
    }
    for (uint32_t i = 0u; i < attribCount; ++i) {
        const auto &a = d.attribs[i];
        const uint32_t attribWords[4] = { a.location, a.buffer_slot, a.offset, a.vertex_format };
        h = HashBytesFnv1a(attribWords, sizeof(attribWords), h);
    }
    for (uint32_t i = 0u; i < vbCount; ++i) {
        const auto &v = d.vb_layouts[i];
        const uint32_t vbWords[4] = { v.slot, v.stride, v.step_function, v.step_rate };
        h = HashBytesFnv1a(vbWords, sizeof(vbWords), h);
    }
    return h;
}

uint64_t ComputeMetal4ComputeArchiveKey(
    const rbx_metal::ShaderRecord &cs,
    uint64_t maxTgThreads) {
    uint64_t h = 0x434F4D504D344B31ull;
    h = HashBytesFnv1a(&cs.mslHash, sizeof(cs.mslHash), h);
    h = HashBytesFnv1a(cs.entryName.data(), cs.entryName.size(), h);
    h = HashBytesFnv1a(&cs.preciseMath, sizeof(cs.preciseMath), h);
    h = HashBytesFnv1a(&maxTgThreads, sizeof(maxTgThreads), h);
    return h;
}

bool LoadMetal4ArchiveKeys(
    NSString *keysPath,
    uint64_t expectedEnvHash,
    std::unordered_map<uint64_t, uint32_t> &outShards,
    bool *outEnvMismatch) {
    if (outEnvMismatch) *outEnvMismatch = false;
    if (!keysPath) return false;
    NSData *data = [NSData dataWithContentsOfFile:keysPath options:NSDataReadingMappedIfSafe error:nil];
    if (!data || data.length < sizeof(Metal4KeysHeader)) return false;
    Metal4KeysHeader hdr{};
    std::memcpy(&hdr, data.bytes, sizeof(hdr));
    if (hdr.magic != kMetal4KeysMagic ||
        (hdr.version != kMetal4KeysVersionV1 && hdr.version != kMetal4KeysVersion)) {
        return false;
    }
    if (hdr.envHash != expectedEnvHash) {
        if (outEnvMismatch) *outEnvMismatch = true;
        return false;
    }
    const uint8_t *raw = static_cast<const uint8_t *>(data.bytes) + sizeof(Metal4KeysHeader);
    const size_t payloadBytes = data.length - sizeof(Metal4KeysHeader);
    if (hdr.version == kMetal4KeysVersionV1) {
        size_t maxCount = payloadBytes / sizeof(uint64_t);
        size_t count = std::min({static_cast<size_t>(hdr.count), maxCount, kMaxMetal4ArchiveKeys});
        outShards.reserve(count);
        for (size_t i = 0; i < count; ++i) {
            uint64_t key = 0ull;
            std::memcpy(&key, raw + i * sizeof(uint64_t), sizeof(uint64_t));
            outShards[key] = kMetal4UnknownShardId;
        }
        return true;
    }
    size_t maxCount = payloadBytes / sizeof(Metal4KeyShardDiskEntry);
    size_t count = std::min({static_cast<size_t>(hdr.count), maxCount, kMaxMetal4ArchiveKeys});
    outShards.reserve(count);
    for (size_t i = 0; i < count; ++i) {
        Metal4KeyShardDiskEntry entry{};
        std::memcpy(&entry, raw + i * sizeof(Metal4KeyShardDiskEntry), sizeof(entry));
        outShards[entry.key] = entry.shardId;
    }
    return true;
}

void SaveMetal4ArchiveKeys(
    NSString *keysPath,
    uint64_t envHash,
    const std::vector<Metal4KeyShardDiskEntry> &entries) {
    if (!keysPath || entries.empty()) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dirPath = [keysPath stringByDeletingLastPathComponent];
    if (dirPath.length > 0 && ![fm fileExistsAtPath:dirPath]) {
        [fm createDirectoryAtPath:dirPath withIntermediateDirectories:YES attributes:nil error:nil];
    }
    size_t count = std::min(entries.size(), kMaxMetal4ArchiveKeys);
    Metal4KeysHeader hdr{};
    hdr.magic = kMetal4KeysMagic;
    hdr.version = kMetal4KeysVersion;
    hdr.count = static_cast<uint32_t>(count);
    hdr.envHash = envHash;
    NSMutableData *buf = [NSMutableData dataWithCapacity:sizeof(hdr) + count * sizeof(Metal4KeyShardDiskEntry)];
    [buf appendBytes:&hdr length:sizeof(hdr)];
    [buf appendBytes:entries.data() length:count * sizeof(Metal4KeyShardDiskEntry)];
    NSString *tmpPath = [keysPath stringByAppendingString:@".tmp"];
    if (![buf writeToFile:tmpPath atomically:NO]) {
        [fm removeItemAtPath:tmpPath error:nil];
        return;
    }
    NSURL *tmpUrl = [NSURL fileURLWithPath:tmpPath isDirectory:NO];
    NSURL *dstUrl = [NSURL fileURLWithPath:keysPath isDirectory:NO];
    NSError *repErr = nil;
    if (![fm replaceItemAtURL:dstUrl
                withItemAtURL:tmpUrl
               backupItemName:nil
                      options:NSFileManagerItemReplacementUsingNewMetadataOnly
             resultingItemURL:nil
                        error:&repErr]) {
        [fm removeItemAtPath:keysPath error:nil];
        if (![fm moveItemAtURL:tmpUrl toURL:dstUrl error:nil]) {
            [fm removeItemAtPath:tmpPath error:nil];
        }
    }
}
#endif

uint32_t ComputeArrayLength(const SPIRV_CROSS_NAMESPACE::SPIRType &t) {
    if (t.array.empty()) return 1u;
    uint32_t total = 1u;
    for (size_t i = 0; i < t.array.size(); ++i) {
        if (!t.array_size_literal[i] || t.array[i] == 0u) {
            return 1u;
        }
        total *= t.array[i];
    }
    return std::max(1u, total);
}

uint8_t InferMetalTextureType(const SPIRV_CROSS_NAMESPACE::SPIRType &t) {
    switch (t.image.dim) {
        case spv::Dim1D:
            return t.image.arrayed ? RBX_METAL_TEX_1D_ARRAY : RBX_METAL_TEX_1D;
        case spv::Dim2D:
            if (t.image.ms) return t.image.arrayed ? RBX_METAL_TEX_2D_MS_ARRAY : RBX_METAL_TEX_2D_MS;
            return t.image.arrayed ? RBX_METAL_TEX_2D_ARRAY : RBX_METAL_TEX_2D;
        case spv::Dim3D:
            return RBX_METAL_TEX_3D;
        case spv::DimCube:
            return t.image.arrayed ? RBX_METAL_TEX_CUBE_ARRAY : RBX_METAL_TEX_CUBE;
        case spv::DimBuffer:
            return RBX_METAL_TEX_BUFFER;
        default:
            return RBX_METAL_TEX_2D;
    }
}

void ComputeShaderCompileKey(
    const rbx_metal_shader_compile_desc_t *desc,
    uint64_t &outHashHi,
    uint64_t &outHashLo,
    uint32_t &outCompileFlags) {
    const bool enablePointSize =
        (desc->stage == RBX_METAL_STAGE_VERTEX) &&
        ((desc->reserved0 & RBX_METAL_SHADER_FLAG_ENABLE_POINT_SIZE) != 0u);
    outCompileFlags = (desc->stage & 0xFu) |
                      (desc->precise_math ? (1u << 4) : 0u) |
                      (desc->flip_vert_y ? (1u << 5) : 0u) |
                      (desc->allow_discrete_sets_0_to_3 ? (1u << 6) : 0u) |
                      (enablePointSize ? (1u << 7) : 0u);

    const char *ep = desc->entry_point ? desc->entry_point : "";
    const uint32_t epLen = static_cast<uint32_t>(std::strlen(ep));
    const uint8_t shaderFlags = desc->reserved0 & RBX_METAL_SHADER_FLAG_ENABLE_POINT_SIZE;
    const bool hasSpecs = (desc->spec_const_count > 0u && desc->spec_const_ids && desc->spec_const_values);
    const size_t totalLen =
        sizeof(desc->stage) +
        sizeof(desc->precise_math) +
        sizeof(desc->flip_vert_y) +
        sizeof(desc->allow_discrete_sets_0_to_3) +
        sizeof(shaderFlags) +
        sizeof(epLen) +
        epLen +
        sizeof(desc->spec_const_count) +
        (hasSpecs ? static_cast<size_t>(desc->spec_const_count) * (sizeof(uint32_t) * 2u) : 0u) +
        sizeof(desc->spirv_byte_length) +
        static_cast<size_t>(desc->spirv_byte_length);

    uint64_t fnv = 14695981039346656037ull;
    uint64_t alt = 0x9e3779b97f4a7c15ull ^ static_cast<uint64_t>(totalLen);
    auto feed = [&](const void *data, size_t len) {
        fnv = HashBytesFnv1aStep(fnv, data, len);
        alt = HashBytesAlt64Step(alt, data, len);
    };

    feed(&desc->stage, sizeof(desc->stage));
    feed(&desc->precise_math, sizeof(desc->precise_math));
    feed(&desc->flip_vert_y, sizeof(desc->flip_vert_y));
    feed(&desc->allow_discrete_sets_0_to_3, sizeof(desc->allow_discrete_sets_0_to_3));
    feed(&shaderFlags, sizeof(shaderFlags));
    feed(&epLen, sizeof(epLen));
    if (epLen > 0u) feed(ep, epLen);
    feed(&desc->spec_const_count, sizeof(desc->spec_const_count));
    if (hasSpecs) {
        for (uint32_t i = 0u; i < desc->spec_const_count; ++i) {
            feed(&desc->spec_const_ids[i], sizeof(uint32_t));
            feed(&desc->spec_const_values[i], sizeof(uint32_t));
        }
    }
    feed(&desc->spirv_byte_length, sizeof(desc->spirv_byte_length));
    if (desc->spirv_byte_length > 0u) {
        feed(desc->spirv_bytes, desc->spirv_byte_length);
    }
    outHashHi = fnv;
    outHashLo = HashBytesAlt64Finalize(alt);
}

struct InFlightShaderGuard {
    rbx_metal::DeviceContext *ctx = nullptr;
    rbx_metal::ShaderFlightKey key{};
    std::shared_ptr<rbx_metal::InFlightCompileWait> waiter;
    bool active = false;
    void finish() {
        if (!active || !ctx) return;
        active = false;
        {
            std::lock_guard<std::mutex> lk(ctx->inFlightShaderMutex);
            auto it = ctx->inFlightShaders.find(key);
            if (it != ctx->inFlightShaders.end() && it->second == waiter) {
                ctx->inFlightShaders.erase(it);
            }
        }
        {
            std::lock_guard<std::mutex> wl(waiter->m);
            waiter->done = true;
        }
        waiter->cv.notify_all();
    }
    ~InFlightShaderGuard() { finish(); }
};

struct InFlightPsoGuard {
    rbx_metal::DeviceContext *ctx = nullptr;
    uint64_t key = 0ull;
    std::shared_ptr<rbx_metal::InFlightCompileWait> waiter;
    bool active = false;
    void finish() {
        if (!active || !ctx) return;
        active = false;
        {
            std::lock_guard<std::mutex> lk(ctx->inFlightPsoMutex);
            auto it = ctx->inFlightPsos.find(key);
            if (it != ctx->inFlightPsos.end() && it->second == waiter) {
                ctx->inFlightPsos.erase(it);
            }
        }
        {
            std::lock_guard<std::mutex> wl(waiter->m);
            waiter->done = true;
        }
        waiter->cv.notify_all();
    }
    ~InFlightPsoGuard() { finish(); }
};

void IndexLiveShaderLocked(rbx_metal::DeviceContext *ctx, uint64_t handle, uint64_t hashHi) {
    if (!ctx || handle == 0ull) return;
    ctx->liveShaderIndex[hashHi].push_back(handle);
    auto sit = ctx->shaders.find(handle);
    if (sit != ctx->shaders.end()) {
        ctx->knownShaderFlagSizeKeys.insert(
            (static_cast<uint64_t>(sit->second.compileFlags) << 32) |
            static_cast<uint64_t>(sit->second.spirvSize));
    }
}

void UnindexLiveShaderLocked(rbx_metal::DeviceContext *ctx, uint64_t handle, uint64_t hashHi) {
    if (!ctx || handle == 0ull) return;
    auto it = ctx->liveShaderIndex.find(hashHi);
    if (it == ctx->liveShaderIndex.end()) return;
    auto &vec = it->second;
    for (size_t i = 0u; i < vec.size(); ++i) {
        if (vec[i] == handle) {
            vec[i] = vec.back();
            vec.pop_back();
            break;
        }
    }
    if (vec.empty()) {
        ctx->liveShaderIndex.erase(it);
    }
}

bool ResolveCachedStageMeta(
    rbx_metal::DeviceContext *ctx,
    const rbx_metal_shader_compile_desc_t *desc,
    uint32_t &outFirstVbSlot,
    uint64_t &outMslHash,
    std::string &outEntryName) {
    if (!ctx || !desc || !desc->spirv_bytes ||
        desc->spirv_byte_length < 20u || (desc->spirv_byte_length % 4u) != 0u) {
        return false;
    }
    const bool enablePointSize =
        (desc->stage == RBX_METAL_STAGE_VERTEX) &&
        ((desc->reserved0 & RBX_METAL_SHADER_FLAG_ENABLE_POINT_SIZE) != 0u);
    const uint32_t quickFlags =
        (desc->stage & 0xFu) |
        (desc->precise_math ? (1u << 4) : 0u) |
        (desc->flip_vert_y ? (1u << 5) : 0u) |
        (desc->allow_discrete_sets_0_to_3 ? (1u << 6) : 0u) |
        (enablePointSize ? (1u << 7) : 0u);
    const uint64_t flagSizeKey =
        (static_cast<uint64_t>(quickFlags) << 32) | static_cast<uint64_t>(desc->spirv_byte_length);

    bool inMemoryHint = false;
    std::shared_ptr<rbx_metal::StageDiskCache> stageDiskCache;
    {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        inMemoryHint = (ctx->knownShaderFlagSizeKeys.count(flagSizeKey) != 0u);
        stageDiskCache = ctx->stageDiskCache;
    }
    if (!inMemoryHint) {
        if (!stageDiskCache) return false;
        bool inDiskHint = false;
        {
            std::lock_guard<std::mutex> dlk(stageDiskCache->mutex);
            inDiskHint = (stageDiskCache->indexedFlagSizeKeys.count(flagSizeKey) != 0u);
        }
        if (!inDiskHint) return false;
    }

    uint64_t hashHi = 0ull;
    uint64_t hashLo = 0ull;
    uint32_t compileFlags = 0u;
    ComputeShaderCompileKey(desc, hashHi, hashLo, compileFlags);

    if (inMemoryHint) {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto lit = ctx->liveShaderIndex.find(hashHi);
        if (lit != ctx->liveShaderIndex.end()) {
            for (uint64_t sh : lit->second) {
                auto sit = ctx->shaders.find(sh);
                if (sit != ctx->shaders.end()) {
                    const auto &srec = sit->second;
                    if (srec.spirvHashHi == hashHi &&
                        srec.spirvHashLo == hashLo &&
                        srec.spirvSize == desc->spirv_byte_length &&
                        srec.compileFlags == compileFlags &&
                        srec.library && srec.function) {
                        outFirstVbSlot = srec.firstVbSlot;
                        outMslHash = srec.mslHash;
                        outEntryName = srec.entryName;
                        return true;
                    }
                }
            }
        }
        auto cit = ctx->compiledShaderCache.find(hashHi);
        if (cit != ctx->compiledShaderCache.end()) {
            for (const auto &entry : cit->second) {
                if (entry.spirvHashHi == hashHi &&
                    entry.spirvHashLo == hashLo &&
                    entry.spirvSize == desc->spirv_byte_length &&
                    entry.compileFlags == compileFlags &&
                    entry.library && entry.function) {
                    outFirstVbSlot = entry.firstVbSlot;
                    outMslHash = entry.mslHash;
                    outEntryName = entry.entryName;
                    return true;
                }
            }
        }
    }
    if (!stageDiskCache) return false;
    return TryReadStageDiskMeta(
        stageDiskCache,
        hashHi,
        hashLo,
        desc->spirv_byte_length,
        compileFlags,
        outFirstVbSlot,
        outMslHash,
        outEntryName);
}

std::vector<uint32_t> ExtractPresentArgIdsForSet(const std::string &mslSource, uint32_t descSet) {
    std::vector<uint32_t> presentIds;
    std::string needle = "struct spvDescriptorSetBuffer" + std::to_string(descSet) + "\n";
    size_t start = mslSource.find(needle);
    if (start == std::string::npos) {
        needle = "struct spvDescriptorSetBuffer" + std::to_string(descSet) + " ";
        start = mslSource.find(needle);
        if (start == std::string::npos) return presentIds;
    }
    size_t braceOpen = mslSource.find('{', start);
    if (braceOpen == std::string::npos) return presentIds;
    size_t braceClose = mslSource.find("};", braceOpen);
    if (braceClose == std::string::npos) return presentIds;

    std::string block = mslSource.substr(braceOpen, braceClose - braceOpen);
    size_t pos = 0;
    while ((pos = block.find("[[id(", pos)) != std::string::npos) {
        pos += 5;
        uint32_t val = 0;
        bool hasDigits = false;
        while (pos < block.size() && block[pos] >= '0' && block[pos] <= '9') {
            hasDigits = true;
            val = val * 10u + static_cast<uint32_t>(block[pos] - '0');
            pos++;
        }
        if (hasDigits) {
            presentIds.push_back(val);
        }
    }
    std::sort(presentIds.begin(), presentIds.end());
    presentIds.erase(std::unique(presentIds.begin(), presentIds.end()), presentIds.end());
    return presentIds;
}

bool SetStructHasBufferSizeConstants(const std::string &mslSource, uint32_t descSet) {
    std::string needle = "struct spvDescriptorSetBuffer" + std::to_string(descSet);
    size_t start = mslSource.find(needle);
    if (start == std::string::npos) return false;
    size_t braceOpen = mslSource.find('{', start);
    if (braceOpen == std::string::npos) return false;
    size_t braceClose = mslSource.find("};", braceOpen);
    if (braceClose == std::string::npos) return false;
    return mslSource.find("spvBufferSizeConstants", braceOpen) < braceClose;
}

bool HasArgBufferParamForSet(const std::string &mslSource, uint32_t descSet) {
    std::string needle = "spvDescriptorSet" + std::to_string(descSet);
    size_t pos = 0;
    while ((pos = mslSource.find(needle, pos)) != std::string::npos) {
        size_t after = pos + needle.size();
        if (after < mslSource.size()) {
            char c = mslSource[after];
            if (c == ' ' || c == '\t' || c == '[' || c == ',' || c == ')') {
                return true;
            }
        }
        pos = after;
    }
    return false;
}

MTLTextureType ToMetalArgTextureType(uint8_t texType) {
    switch (texType) {
        case RBX_METAL_TEX_1D:         return MTLTextureType1D;
        case RBX_METAL_TEX_1D_ARRAY:   return MTLTextureType1DArray;
        case RBX_METAL_TEX_2D_ARRAY:   return MTLTextureType2DArray;
        case RBX_METAL_TEX_2D_MS:       return MTLTextureType2DMultisample;
        case RBX_METAL_TEX_2D_MS_ARRAY: return MTLTextureType2DMultisampleArray;
        case RBX_METAL_TEX_3D:          return MTLTextureType3D;
        case RBX_METAL_TEX_CUBE:       return MTLTextureTypeCube;
        case RBX_METAL_TEX_CUBE_ARRAY: return MTLTextureTypeCubeArray;
        case RBX_METAL_TEX_BUFFER:     return MTLTextureTypeTextureBuffer;
        case RBX_METAL_TEX_2D:
        default:                       return MTLTextureType2D;
    }
}

void BuildArgEncodersForDevice(
    id<MTLDevice> mtlDev,
    const uint32_t setArgBufSlot[8],
    const std::vector<rbx_metal::ArgDescriptorItem> setArgDescs[4],
    std::array<id<MTLArgumentEncoder>, 4> &outEncoders,
    uint64_t outLengths[4],
    uint64_t outAlignments[4]) {
    for (uint32_t s = 0u; s < 4u; ++s) {
        outEncoders[s] = nil;
        outLengths[s] = 0;
        outAlignments[s] = 256u;
        if (!mtlDev || setArgBufSlot[s] == UINT32_MAX || setArgDescs[s].empty()) {
            continue;
        }
        NSMutableArray<MTLArgumentDescriptor *> *argDescs =
            [NSMutableArray arrayWithCapacity:setArgDescs[s].size()];
        uint32_t nextFreeId = 0u;
        for (const auto &item : setArgDescs[s]) {
            if (item.baseId < nextFreeId) {
                continue;
            }
            uint32_t cnt = std::max(1u, item.count);
            nextFreeId = item.baseId + cnt;
            bool canWrite = (item.isWritable != 0u) &&
                            (item.kind != 2u) &&
                            !(item.kind == 1u &&
                              (item.texType == RBX_METAL_TEX_2D_MS || item.texType == RBX_METAL_TEX_2D_MS_ARRAY));
            MTLArgumentDescriptor *ad = [MTLArgumentDescriptor argumentDescriptor];
            ad.index = item.baseId;
            ad.arrayLength = item.count > 1u ? item.count : 0u;
            ad.access = canWrite ? MTLBindingAccessReadWrite : MTLBindingAccessReadOnly;
            if (item.kind == 0u) {
                ad.dataType = MTLDataTypePointer;
            } else if (item.kind == 1u) {
                ad.dataType = MTLDataTypeTexture;
                ad.textureType = ToMetalArgTextureType(item.texType);
            } else {
                ad.dataType = MTLDataTypeSampler;
            }
            [argDescs addObject:ad];
        }
        if ([argDescs count] == 0u) {
            continue;
        }
        id<MTLArgumentEncoder> enc = nil;
        @try {
            enc = [mtlDev newArgumentEncoderWithArguments:argDescs];
        } @catch (NSException *) {
            enc = nil;
        }
        if (enc) {
            outEncoders[s] = enc;
            outLengths[s] = static_cast<uint64_t>(enc.encodedLength);
            outAlignments[s] = std::max<uint64_t>(static_cast<uint64_t>(enc.alignment), 256ull);
        }
    }
}

struct DefaultTemplateEnv {
    id<MTLDevice> device = nil;
    id<MTLBuffer> zeroBuffer = nil;
    uint64_t zeroBufferGpuAddr = 0ull;
    id<MTLSamplerState> dummySampler = nil;
    id<MTLSamplerState> altDummySampler = nil;
    id<MTLTexture> dummyTextures[10]{};
    id<MTLTexture> dummyFallback = nil;
    id<MTLTexture> altDummyTextures[10]{};
    id<MTLTexture> altDummyFallback = nil;
    bool directTier2BufVerified = false;
    bool directTier2TexVerified = false;
    bool directTier2SampVerified = false;
};

DefaultTemplateEnv SnapshotDefaultTemplateEnvLocked(rbx_metal::DeviceContext *ctx) {
    DefaultTemplateEnv env;
    if (!ctx) return env;
    env.device = ctx->device;
    env.zeroBuffer = ctx->zeroBuffer;
    env.zeroBufferGpuAddr = ctx->zeroBufferGpuAddr;
    env.dummySampler = ctx->dummySampler;
    env.altDummySampler = ctx->linearSampler;
    env.dummyFallback = ctx->dummyTexture;
    env.altDummyFallback = ctx->altDummyTexture;
    for (uint32_t t = 0u; t < 10u; ++t) {
        env.dummyTextures[t] = rbx_metal::GetDummyTextureForType(ctx, t);
        env.altDummyTextures[t] = rbx_metal::GetAltDummyTextureForType(ctx, t);
    }
    env.directTier2BufVerified = ctx->directTier2BufVerified;
    env.directTier2TexVerified = ctx->directTier2TexVerified;
    env.directTier2SampVerified = ctx->directTier2SampVerified;
    return env;
}

void BuildDefaultTemplates(
    rbx_metal::DeviceContext *ctx,
    const DefaultTemplateEnv &env,
    const id<MTLArgumentEncoder> encs[4],
    const uint64_t encLens[4],
    const uint32_t setBufferSizesArgId[4],
    const std::vector<rbx_metal::ArgSlotDefault> setDefaults[4],
    std::vector<uint8_t> outBytes[4],
    uint16_t outDummyBitmask[4],
    std::vector<uint32_t> outSlotByteOffset[4],
    bool outDirectOk[4]) {
    for (uint32_t s = 0u; s < 4u; ++s) {
        outBytes[s].clear();
        outDummyBitmask[s] = 0u;
        outSlotByteOffset[s].clear();
        outDirectOk[s] = false;
    }
    if (!ctx || !env.device) return;
    uint64_t maxLen = 0u;
    for (uint32_t s = 0u; s < 4u; ++s) {
        if (encs[s] && encLens[s] > 0u) {
            maxLen = std::max(maxLen, encLens[s]);
        }
    }
    if (maxLen == 0u) return;

    id<MTLBuffer> scratchBuf = nil;
    {
        std::lock_guard<std::mutex> scratchLk(ctx->argTemplateScratchMutex);
        if (!ctx->argTemplateScratchPool.empty()) {
            scratchBuf = ctx->argTemplateScratchPool.back();
            ctx->argTemplateScratchPool.pop_back();
        }
    }
    if (!scratchBuf || static_cast<uint64_t>([scratchBuf length]) < maxLen) {
        uint64_t allocLen = std::max<uint64_t>(maxLen, 4096ull);
        scratchBuf = [env.device newBufferWithLength:static_cast<NSUInteger>(allocLen)
                                             options:MTLResourceStorageModeShared];
        if (!scratchBuf) return;
    }
    struct ScratchReturnGuard {
        rbx_metal::DeviceContext *ctx;
        id<MTLBuffer> buf;
        ~ScratchReturnGuard() {
            if (!ctx || !buf) return;
            std::lock_guard<std::mutex> scratchLk(ctx->argTemplateScratchMutex);
            if (ctx->argTemplateScratchPool.size() < 8u) {
                ctx->argTemplateScratchPool.push_back(buf);
            }
        }
    } scratchGuard{ ctx, scratchBuf };

    void *contents = [scratchBuf contents];
    if (!contents) return;

    uint64_t dummySamplerWord = 0ull;
    if (env.dummySampler) {
        MTLResourceID rid = [env.dummySampler gpuResourceID];
        std::memcpy(&dummySamplerWord, &rid, sizeof(dummySamplerWord));
    }
    uint64_t altDummySamplerWord = 0ull;
    if (env.altDummySampler) {
        MTLResourceID rid = [env.altDummySampler gpuResourceID];
        std::memcpy(&altDummySamplerWord, &rid, sizeof(altDummySamplerWord));
    }
    auto getDummyTex = [&](uint32_t texType) -> id<MTLTexture> {
        return (texType < 10u) ? env.dummyTextures[texType] : env.dummyFallback;
    };
    auto getAltDummyTex = [&](uint32_t texType) -> id<MTLTexture> {
        return (texType < 10u) ? env.altDummyTextures[texType] : env.altDummyFallback;
    };

    for (uint32_t s = 0u; s < 4u; ++s) {
        id<MTLArgumentEncoder> enc = encs[s];
        uint64_t len = encLens[s];
        if (!enc || len == 0u) continue;
        std::memset(contents, 0, static_cast<size_t>(len));
        [enc setArgumentBuffer:scratchBuf offset:0];
        uint16_t dmask = 0u;
        uint32_t maxArgId = 0u;
        for (const auto &def : setDefaults[s]) {
            maxArgId = std::max(maxArgId, def.argId + 1u);
            if (def.kind == 0u) {
                if (env.zeroBuffer) {
                    [enc setBuffer:env.zeroBuffer offset:0 atIndex:def.argId];
                    dmask |= (1u << 0);
                }
            } else if (def.kind == 1u) {
                id<MTLTexture> dt = getDummyTex(def.texType);
                if (dt) {
                    [enc setTexture:dt atIndex:def.argId];
                    uint32_t bitIdx = (def.texType < 10u) ? (1u + static_cast<uint32_t>(def.texType)) : 11u;
                    dmask |= static_cast<uint16_t>(1u << bitIdx);
                }
            } else {
                if (env.dummySampler) {
                    [enc setSamplerState:env.dummySampler atIndex:def.argId];
                }
            }
        }
        outBytes[s].resize(static_cast<size_t>(len));
        std::memcpy(outBytes[s].data(), contents, static_cast<size_t>(len));
        outDummyBitmask[s] = dmask;

        // Per-slot verified 64-bit byte offset discovery for direct Tier-2 writes using
        // two distinct valid NON-NIL objects per kind (independent fallback per slot).
        if ((env.directTier2BufVerified || env.directTier2TexVerified || env.directTier2SampVerified) &&
            maxArgId > 0u &&
            maxArgId <= 4096u &&
            len >= 8u &&
            (len % 8u) == 0u &&
            len <= 65536u) {
            const size_t nWords = static_cast<size_t>(len / 8u);
            uint64_t *curW = static_cast<uint64_t *>(contents);
            const uint64_t *baseW = reinterpret_cast<const uint64_t *>(outBytes[s].data());
            std::vector<uint32_t> slotOff(maxArgId, UINT32_MAX);
            std::vector<uint8_t> wordUsed(nWords, 0u);
            uint32_t verifiedSlotCount = 0u;
            const bool canProbeBuf = env.directTier2BufVerified && env.zeroBuffer &&
                                     env.zeroBufferGpuAddr != 0ull && [env.zeroBuffer length] >= 512u;
            for (const auto &def : setDefaults[s]) {
                uint64_t expectedWord = 0ull;
                uint64_t altWord = 0ull;
                if (def.kind == 0u) {
                    if (!canProbeBuf) continue;
                    expectedWord = env.zeroBufferGpuAddr;
                    altWord = env.zeroBufferGpuAddr + 256ull;
                    [enc setBuffer:env.zeroBuffer offset:256 atIndex:def.argId];
                } else if (def.kind == 1u) {
                    if (!env.directTier2TexVerified) continue;
                    id<MTLTexture> dt = getDummyTex(def.texType);
                    id<MTLTexture> adt = getAltDummyTex(def.texType);
                    if (!dt || !adt) continue;
                    MTLResourceID rid1 = [dt gpuResourceID];
                    MTLResourceID rid2 = [adt gpuResourceID];
                    std::memcpy(&expectedWord, &rid1, sizeof(expectedWord));
                    std::memcpy(&altWord, &rid2, sizeof(altWord));
                    if (expectedWord == 0ull || altWord == 0ull || expectedWord == altWord) continue;
                    [enc setTexture:adt atIndex:def.argId];
                } else {
                    if (!env.directTier2SampVerified || !env.altDummySampler ||
                        dummySamplerWord == 0ull || altDummySamplerWord == 0ull ||
                        dummySamplerWord == altDummySamplerWord) {
                        continue;
                    }
                    expectedWord = dummySamplerWord;
                    altWord = altDummySamplerWord;
                    [enc setSamplerState:env.altDummySampler atIndex:def.argId];
                }
                size_t diffWord = SIZE_MAX;
                uint32_t diffCount = 0u;
                for (size_t w = 0u; w < nWords; ++w) {
                    if (curW[w] != baseW[w]) {
                        diffWord = w;
                        diffCount++;
                        if (diffCount > 1u) break;
                    }
                }
                if (diffCount != 1u ||
                    curW[diffWord] != altWord ||
                    baseW[diffWord] != expectedWord ||
                    wordUsed[diffWord] != 0u) {
                    // Restore scratch buffer before skipping this slot.
                    std::memcpy(contents, outBytes[s].data(), static_cast<size_t>(len));
                    continue;
                }
                curW[diffWord] = baseW[diffWord];
                wordUsed[diffWord] = 1u;
                slotOff[def.argId] = static_cast<uint32_t>(diffWord * 8u);
                verifiedSlotCount++;
            }
            if (verifiedSlotCount > 0u) {
                outSlotByteOffset[s] = std::move(slotOff);
                outDirectOk[s] = true;
            }
        }
    }
}

// Sound static write analysis over SPIR-V SSA instructions.
// Marks any candidate SSBO / atomic-counter / storage-image variable ID that can be
// written by OpStore, OpCopyMemory*, OpImageWrite, any OpAtomic* RMW/Store, or passed
// by pointer to OpFunctionCall / OpExtInst / OpConvertUToPtr. Never produces false
// negatives: on malformed SPIR-V or ambiguous pointer aliasing, marks affected variables written.
void AnalyzeSpirvWrittenVariables(
    const uint32_t *words,
    size_t wordCount,
    const std::unordered_set<uint32_t> &candidateVars,
    const std::unordered_set<uint32_t> &imageCandidateVars,
    std::unordered_set<uint32_t> &outWrittenVars) {
    outWrittenVars.clear();
    if (candidateVars.empty()) return;

    auto markAllWritten = [&]() {
        for (uint32_t v : candidateVars) outWrittenVars.insert(v);
    };

    if (!words || wordCount < 5u || words[0] != 0x07230203u) {
        markAllWritten();
        return;
    }

    constexpr uint32_t kAmbiguousVar = 0xFFFFFFFFu;
    std::unordered_map<uint32_t, uint32_t> ptrToVar;
    ptrToVar.reserve(candidateVars.size() * 8u);
    for (uint32_t v : candidateVars) {
        ptrToVar[v] = v;
    }

    auto bindAlias = [&](uint32_t dstId, uint32_t srcId) -> bool {
        auto sit = ptrToVar.find(srcId);
        if (sit == ptrToVar.end()) return false;
        auto dit = ptrToVar.find(dstId);
        if (dit == ptrToVar.end()) {
            ptrToVar.emplace(dstId, sit->second);
            return true;
        }
        if (dit->second != sit->second) {
            if (dit->second != kAmbiguousVar) outWrittenVars.insert(dit->second);
            if (sit->second != kAmbiguousVar) outWrittenVars.insert(sit->second);
            dit->second = kAmbiguousVar;
            return true;
        }
        return false;
    };

    auto markWritten = [&](uint32_t id) {
        auto it = ptrToVar.find(id);
        if (it == ptrToVar.end()) return;
        if (it->second == kAmbiguousVar) {
            markAllWritten();
        } else {
            outWrittenVars.insert(it->second);
        }
    };

    // Pass 1: propagate derived pointers / loaded storage-image handles to fixed point.
    for (int pass = 0; pass < 4; ++pass) {
        bool changed = false;
        size_t pos = 5u;
        while (pos < wordCount) {
            uint32_t hdr = words[pos];
            uint32_t wc = hdr >> 16;
            uint32_t op = hdr & 0xFFFFu;
            if (wc == 0u || pos + wc > wordCount) {
                markAllWritten();
                return;
            }
            switch (op) {
                case spv::OpAccessChain:
                case spv::OpInBoundsAccessChain:
                case spv::OpPtrAccessChain:
                case spv::OpInBoundsPtrAccessChain:
                case spv::OpCopyObject:
                case spv::OpBitcast:
                case spv::OpImageTexelPointer:
                    if (wc >= 4u && bindAlias(words[pos + 2u], words[pos + 3u])) {
                        changed = true;
                    }
                    break;
                case spv::OpLoad:
                    if (wc >= 4u) {
                        auto sit = ptrToVar.find(words[pos + 3u]);
                        if (sit != ptrToVar.end() &&
                            (sit->second == kAmbiguousVar || imageCandidateVars.count(sit->second) != 0u)) {
                            if (bindAlias(words[pos + 2u], words[pos + 3u])) {
                                changed = true;
                            }
                        }
                    }
                    break;
                case spv::OpSelect:
                    if (wc >= 6u) {
                        if (bindAlias(words[pos + 2u], words[pos + 4u])) changed = true;
                        if (bindAlias(words[pos + 2u], words[pos + 5u])) changed = true;
                    }
                    break;
                case spv::OpPhi:
                    if (wc >= 5u) {
                        for (uint32_t k = 3u; k + 1u < wc; k += 2u) {
                            if (bindAlias(words[pos + 2u], words[pos + k])) changed = true;
                        }
                    }
                    break;
                case spv::OpConvertUToPtr:
                    markAllWritten();
                    return;
                default:
                    break;
            }
            pos += wc;
        }
        if (!changed) break;
    }

    // Pass 2: detect any store, atomic RMW/store, image write, or pointer escape.
    size_t pos = 5u;
    while (pos < wordCount) {
        uint32_t hdr = words[pos];
        uint32_t wc = hdr >> 16;
        uint32_t op = hdr & 0xFFFFu;
        if (wc == 0u || pos + wc > wordCount) {
            markAllWritten();
            return;
        }
        switch (op) {
            case spv::OpStore:
                if (wc >= 3u) {
                    markWritten(words[pos + 1u]);
                    markWritten(words[pos + 2u]); // Conservatively treat escaping resource pointers as written
                }
                break;
            case spv::OpCopyMemory:
            case spv::OpCopyMemorySized:
            case spv::OpAtomicStore:
            case spv::OpImageWrite:
            case spv::OpAtomicFlagClear:
                if (wc >= 2u) {
                    markWritten(words[pos + 1u]);
                }
                break;
            case spv::OpAtomicExchange:
            case spv::OpAtomicCompareExchange:
            case spv::OpAtomicCompareExchangeWeak:
            case spv::OpAtomicIIncrement:
            case spv::OpAtomicIDecrement:
            case spv::OpAtomicIAdd:
            case spv::OpAtomicISub:
            case spv::OpAtomicSMin:
            case spv::OpAtomicUMin:
            case spv::OpAtomicSMax:
            case spv::OpAtomicUMax:
            case spv::OpAtomicAnd:
            case spv::OpAtomicOr:
            case spv::OpAtomicXor:
            case spv::OpAtomicFlagTestAndSet:
            case spv::OpAtomicFMinEXT:
            case spv::OpAtomicFMaxEXT:
            case spv::OpAtomicFAddEXT:
                if (wc >= 4u) {
                    markWritten(words[pos + 3u]);
                }
                break;
            case spv::OpFunctionCall:
                for (uint32_t k = 4u; k < wc; ++k) {
                    markWritten(words[pos + k]);
                }
                break;
            case spv::OpExtInst:
                for (uint32_t k = 5u; k < wc; ++k) {
                    markWritten(words[pos + k]);
                }
                break;
            default:
                break;
        }
        pos += wc;
    }
}

} // namespace

extern "C" {

rbx_metal_status_t rbx_metal_archive_open(
    rbx_metal_device_t device,
    const char *utf8_path,
    rbx_metal_archive_t *out_archive) {
    if (!out_archive) return RBX_METAL_ERR_INVALID_ARG;
    *out_archive = 0;

    std::shared_ptr<rbx_metal::DeviceContext> ctxSp = rbx_metal::AcquireDevice(device);
    rbx_metal::DeviceContext *ctx = ctxSp.get();
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    @autoreleasepool {
        id<MTLDevice> mtlDev = nil;
        bool useM4Archive = false;
        {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            mtlDev = ctx->device;
            useM4Archive = ctx->useMetal4Commands && ctx->hasMetal4Compiler;
        }
        if (!mtlDev) return RBX_METAL_ERR_NO_DEVICE;

        NSString *basePathStr = (utf8_path && utf8_path[0] != '\0')
            ? [NSString stringWithUTF8String:utf8_path]
            : nil;
        NSFileManager *fm = [NSFileManager defaultManager];

#if RBX_HAS_METAL4_SDK
        if (useM4Archive) {
            if (@available(iOS 26.0, macOS 26.0, *)) {
                const uint64_t envHash = ComputeMetal4EnvHash(mtlDev);
                std::vector<rbx_metal::ReadArchive4Entry> readArchives4;
                std::unordered_map<uint64_t, uint32_t> archivedPsoShards;
                bool hasWrittenPrimary = false;
                uint32_t nextShardIndex = 1u;

                NSString *keysPath = basePathStr ? [basePathStr stringByAppendingString:@".keys"] : nil;
                bool envMismatch = false;
                if (keysPath && [fm fileExistsAtPath:keysPath]) {
                    LoadMetal4ArchiveKeys(keysPath, envHash, archivedPsoShards, &envMismatch);
                    if (envMismatch) {
                        NSLog(@"[RewindBoxMetalRHI] Archive env changed (OS/GPU update); clearing stale Metal 4 archive shards");
                        [fm removeItemAtPath:basePathStr error:nil];
                        [fm removeItemAtPath:keysPath error:nil];
                        for (uint32_t s = 1u; s <= kMaxMetal4ArchiveShards; ++s) {
                            NSString *sp = [NSString stringWithFormat:@"%@.s%u", basePathStr, s];
                            [fm removeItemAtPath:sp error:nil];
                        }
                        archivedPsoShards.clear();
                    }
                }

                bool anyShardDropped = false;
                auto openArchive4AtPath = [&](NSString *path, bool removeIfCorrupt, uint64_t *outBytes) -> id {
                    if (outBytes) *outBytes = 0ull;
                    if (!path || ![fm fileExistsAtPath:path]) return nil;
                    NSURL *url = [NSURL fileURLWithPath:path isDirectory:NO];
                    NSError *err = nil;
                    id<MTL4Archive> loaded = nil;
                    @try {
                        loaded = [mtlDev newArchiveWithURL:url error:&err];
                    } @catch (NSException *) {
                        loaded = nil;
                    }
                    if (!loaded && removeIfCorrupt) {
                        [fm removeItemAtPath:path error:nil];
                        anyShardDropped = true;
                    } else if (loaded && outBytes) {
                        NSDictionary<NSFileAttributeKey, id> *attrs = [fm attributesOfItemAtPath:path error:nil];
                        NSNumber *sz = attrs[NSFileSize];
                        if (sz) *outBytes = [sz unsignedLongLongValue];
                    }
                    return loaded;
                };

                if (basePathStr) {
                    std::unordered_set<uint32_t> loadedShardIds;
                    uint64_t primaryBytes = 0ull;
                    if (id primary = openArchive4AtPath(basePathStr, true, &primaryBytes)) {
                        readArchives4.push_back(rbx_metal::ReadArchive4Entry{
                            std::string([basePathStr UTF8String]),
                            primary,
                            primaryBytes,
                            0u
                        });
                        loadedShardIds.insert(0u);
                        hasWrittenPrimary = true;
                    }
                    uint32_t freeShard = 0u;
                    uint64_t smallestBytes = UINT64_MAX;
                    uint32_t smallestShard = 1u;
                    for (uint32_t s = 1u; s <= kMaxMetal4ArchiveShards; ++s) {
                        NSString *shardPath = [NSString stringWithFormat:@"%@.s%u", basePathStr, s];
                        if (![fm fileExistsAtPath:shardPath]) {
                            if (freeShard == 0u) freeShard = s;
                            continue;
                        }
                        uint64_t shardBytes = 0ull;
                        if (id shard = openArchive4AtPath(shardPath, true, &shardBytes)) {
                            readArchives4.push_back(rbx_metal::ReadArchive4Entry{
                                std::string([shardPath UTF8String]),
                                shard,
                                shardBytes,
                                s
                            });
                            loadedShardIds.insert(s);
                            if (shardBytes < smallestBytes) {
                                smallestBytes = shardBytes;
                                smallestShard = s;
                            }
                        } else if (freeShard == 0u) {
                            freeShard = s;
                        }
                    }
                    nextShardIndex = (freeShard != 0u) ? freeShard : smallestShard;
                    if (readArchives4.empty()) {
                        archivedPsoShards.clear();
                    } else if (!archivedPsoShards.empty()) {
                        for (auto it = archivedPsoShards.begin(); it != archivedPsoShards.end();) {
                            const uint32_t sid = it->second;
                            const bool missingIndexed = (sid != kMetal4UnknownShardId && loadedShardIds.count(sid) == 0u);
                            const bool staleLegacy = (anyShardDropped && sid == kMetal4UnknownShardId);
                            if (missingIndexed || staleLegacy) {
                                it = archivedPsoShards.erase(it);
                            } else {
                                ++it;
                            }
                        }
                    }
                }

                // Preserve SPIRV-Cross MSL stage cache across iOS OS updates (MSL is OS-independent);
                // OpenStageDiskCache still validates its own magic/version/SPIRV-Cross envHash.
                std::shared_ptr<rbx_metal::StageDiskCache> stageCache =
                    OpenStageDiskCache(basePathStr, mtlDev, /*forceReset=*/false);

                std::lock_guard<std::mutex> lock(ctx->mutex);
                ctx->m4FastLookupConsecutiveSlow.store(0u, std::memory_order_relaxed);
                ctx->m4FastLookupDisabled.store(false, std::memory_order_release);
                if (stageCache) {
                    ctx->stageDiskCache = std::move(stageCache);
                }
                size_t loadedShards = readArchives4.size();
                size_t loadedKeys = archivedPsoShards.size();
                rbx_metal::ArchiveRecord rec;
                rec.readArchives4 = std::move(readArchives4);
                rec.archivedPsoShards = std::move(archivedPsoShards);
                rec.basePath = (utf8_path && utf8_path[0] != '\0') ? std::string(utf8_path) : std::string();
                rec.envHash = envHash;
                rec.nextShardIndex = nextShardIndex;
                rec.hasWrittenPrimary = hasWrittenPrimary;
                rec.writeArchiveTargetsPrimary = !hasWrittenPrimary;
                rec.useMetal4Archive = true;
                rec.lastSerializedCount = 0u;
                ctx->archiveShardsLoaded = static_cast<uint32_t>(loadedShards);
                ctx->archiveKeysLoaded = static_cast<uint32_t>(loadedKeys);
                NSLog(@"[RewindBoxMetalRHI] Archive open (metal4=1 shards=%zu keys=%zu primary=%u nextShard=%u)",
                      loadedShards, loadedKeys, hasWrittenPrimary ? 1u : 0u, nextShardIndex);
                uint64_t handle = ctx->archives.insert(std::move(rec));
                *out_archive = handle;
                return RBX_METAL_OK;
            }
        }
#endif

        std::vector<id<MTLBinaryArchive>> readArchives;
        bool hasWrittenPrimary = false;
        uint32_t nextShardIndex = 1u;

        auto openArchiveAtPath = [&](NSString *path, bool removeIfCorrupt) -> id<MTLBinaryArchive> {
            if (!path || ![fm fileExistsAtPath:path]) return nil;
            MTLBinaryArchiveDescriptor *bdesc = [[MTLBinaryArchiveDescriptor alloc] init];
            bdesc.url = [NSURL fileURLWithPath:path];
            NSError *err = nil;
            id<MTLBinaryArchive> loaded = nil;
            @try {
                loaded = [mtlDev newBinaryArchiveWithDescriptor:bdesc error:&err];
            } @catch (NSException *) {
                loaded = nil;
            }
            if (!loaded && removeIfCorrupt) {
                [fm removeItemAtPath:path error:nil];
            }
            return loaded;
        };

        if (basePathStr) {
            if (id<MTLBinaryArchive> primary = openArchiveAtPath(basePathStr, true)) {
                readArchives.push_back(primary);
                hasWrittenPrimary = true;
            }
            uint32_t freeShard = 0u;
            NSDate *oldestDate = nil;
            uint32_t oldestShard = 1u;
            for (uint32_t s = 1u; s <= 15u; ++s) {
                NSString *shardPath = [NSString stringWithFormat:@"%@.s%u", basePathStr, s];
                if (![fm fileExistsAtPath:shardPath]) {
                    if (freeShard == 0u) freeShard = s;
                    continue;
                }
                if (id<MTLBinaryArchive> shard = openArchiveAtPath(shardPath, true)) {
                    readArchives.push_back(shard);
                    NSDictionary<NSFileAttributeKey, id> *attrs = [fm attributesOfItemAtPath:shardPath error:nil];
                    NSDate *modDate = attrs[NSFileModificationDate];
                    if (modDate && (!oldestDate || [modDate compare:oldestDate] == NSOrderedAscending)) {
                        oldestDate = modDate;
                        oldestShard = s;
                    }
                } else if (freeShard == 0u) {
                    freeShard = s;
                }
            }
            nextShardIndex = (freeShard != 0u) ? freeShard : oldestShard;
        }

        MTLBinaryArchiveDescriptor *writeDesc = [[MTLBinaryArchiveDescriptor alloc] init];
        NSError *err = nil;
        id<MTLBinaryArchive> writeArchive = nil;
        @try {
            writeArchive = [mtlDev newBinaryArchiveWithDescriptor:writeDesc error:&err];
        } @catch (NSException *) {
            writeArchive = nil;
        }
        if (!writeArchive) {
            return RBX_METAL_ERR_ARCHIVE;
        }
        // Keep readArchives strictly immutable (loaded on-disk primary + shards only).
        // Never append the mutable writeArchive to readArchives: archiveWriteQueue mutates
        // writeArchive at QOS_CLASS_BACKGROUND via add*PipelineFunctionsWithDescriptor, and
        // probing it concurrently from RenderThread triggers libCoreFSCache lock contention.
        // In-session PSOs are already deduplicated in O(1) via ctx->sharedRenderPsos.

        std::shared_ptr<rbx_metal::StageDiskCache> stageCacheM3 =
            OpenStageDiskCache(basePathStr, mtlDev, false);

        std::lock_guard<std::mutex> lock(ctx->mutex);
        if (stageCacheM3) {
            ctx->stageDiskCache = std::move(stageCacheM3);
        }
        size_t loadedShards = readArchives.size();
        rbx_metal::ArchiveRecord rec;
        rec.archive = writeArchive;
        rec.writeArchive = writeArchive;
        rec.readArchives = std::move(readArchives);
        rec.basePath = (utf8_path && utf8_path[0] != '\0') ? std::string(utf8_path) : std::string();
        rec.nextShardIndex = nextShardIndex;
        rec.hasWrittenPrimary = hasWrittenPrimary;
        rec.writeArchiveTargetsPrimary = !hasWrittenPrimary;
        rec.lastSerializedCount = 0u;
        ctx->archiveShardsLoaded = static_cast<uint32_t>(loadedShards);
        NSLog(@"[RewindBoxMetalRHI] Archive open (metal4=0 shards=%zu primary=%u nextShard=%u)",
              loadedShards, hasWrittenPrimary ? 1u : 0u, nextShardIndex);
        dispatch_queue_attr_t archiveQueueAttr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_BACKGROUND, 0);
        rec.writeQueue = dispatch_queue_create("com.rewindbox.metal.archive", archiveQueueAttr);
        uint64_t handle = ctx->archives.insert(std::move(rec));
        *out_archive = handle;
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_archive_serialize(
    rbx_metal_device_t device,
    rbx_metal_archive_t archive,
    const char *utf8_path) {
    if (!utf8_path || utf8_path[0] == '\0' || archive == 0) return RBX_METAL_ERR_INVALID_ARG;
    std::shared_ptr<rbx_metal::DeviceContext> ctxSp = rbx_metal::AcquireDevice(device);
    rbx_metal::DeviceContext *ctx = ctxSp.get();
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    @autoreleasepool {
        id<MTLDevice> mtlDev = nil;
        id<MTLBinaryArchive> mtlArchive = nil;
        std::shared_ptr<std::mutex> archiveMutex;
        std::shared_ptr<std::atomic<uint32_t>> archivedCount;
        std::shared_ptr<std::atomic<bool>> serializingFlag;
        dispatch_queue_t writeQueue = nil;
        std::string basePath;
        bool hasWrittenPrimary = false;
        bool writeArchiveTargetsPrimary = true;
        bool useMetal4Archive = false;
        uint32_t lastSerializedCount = 0u;
        uint32_t shardIdx = 1u;
        std::shared_ptr<rbx_metal::StageDiskCache> stageDiskCache;
        {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            mtlDev = ctx->device;
            stageDiskCache = ctx->stageDiskCache;
            auto it = ctx->archives.find(archive);
            if (it == ctx->archives.end()) return RBX_METAL_ERR_INVALID_ARG;
            mtlArchive = it->second.writeArchive ? it->second.writeArchive : it->second.archive;
            archiveMutex = it->second.archiveMutex;
            archivedCount = it->second.archivedCount;
            serializingFlag = it->second.serializing;
            writeQueue = it->second.writeQueue;
            basePath = it->second.basePath;
            hasWrittenPrimary = it->second.hasWrittenPrimary;
            writeArchiveTargetsPrimary = it->second.writeArchiveTargetsPrimary;
            useMetal4Archive = it->second.useMetal4Archive;
            lastSerializedCount = it->second.lastSerializedCount;
            shardIdx = it->second.nextShardIndex;
        }
        if (!mtlDev) return RBX_METAL_ERR_ARCHIVE;
        AtomicFlagGuard serializeGuard(serializingFlag);

#if RBX_HAS_METAL4_SDK
        if (useMetal4Archive) {
            if (@available(iOS 26.0, macOS 26.0, *)) {
                // Serialize concurrent calls on this archive handle without holding ctx->mutex or worker locks.
                std::unique_ptr<std::lock_guard<std::mutex>> serFileLk;
                if (archiveMutex) {
                    serFileLk = std::make_unique<std::lock_guard<std::mutex>>(*archiveMutex);
                }

                std::vector<std::shared_ptr<rbx_metal::Metal4WorkerCompilerSlot>> slots;
                {
                    std::lock_guard<std::mutex> regLk(ctx->m4CompilerRegistryMutex);
                    for (auto &capSlot : ctx->sharedM4CaptureSlots) {
                        if (capSlot) slots.push_back(capSlot);
                    }
                    for (auto &ws : ctx->m4WorkerCompilers) {
                        if (ws) slots.push_back(ws);
                    }
                }

                // Detach dirty serializers under a brief (<0.5 ms) per-slot lock and reset each slot so
                // workers never stall behind disk I/O and captured binary RAM is reclaimed immediately.
                struct DetachedSerializerBatch {
                    std::shared_ptr<rbx_metal::Metal4WorkerCompilerSlot> originSlot;
                    id serializer = nil;
                    std::vector<uint64_t> capturedHashes;
                    uint32_t harvestedCount = 0u;
                };
                std::vector<DetachedSerializerBatch> batches;
                batches.reserve(slots.size());
                for (auto &slot : slots) {
                    if (!slot) continue;
                    std::lock_guard<std::mutex> capLk(slot->captureMutex);
                    uint32_t count = slot->harvestedCount.load(std::memory_order_acquire);
                    if (!slot->serializer || count == 0u) {
                        continue;
                    }
                    DetachedSerializerBatch b;
                    b.originSlot = slot;
                    b.serializer = slot->serializer;
                    b.capturedHashes = std::move(slot->capturedPsoHashes);
                    b.harvestedCount = count;
                    slot->serializer = nil;
                    slot->captureCompiler = nil;
                    slot->capturedPsoHashes.clear();
                    slot->harvestedCount.store(0u, std::memory_order_release);
                    batches.push_back(std::move(b));
                }

                NSString *reqBasePath = [NSString stringWithUTF8String:utf8_path];
                if (!reqBasePath) return RBX_METAL_ERR_INVALID_ARG;
                NSFileManager *fm = [NSFileManager defaultManager];
                std::string reqPath(utf8_path);
                bool sameAsBase = (!basePath.empty() && reqPath == basePath);
                uint64_t envHash = 0ull;
                std::array<bool, kMaxMetal4ArchiveShards + 1> shardPresent{};
                std::array<uint64_t, kMaxMetal4ArchiveShards + 1> shardSizeBytes{};
                {
                    std::lock_guard<std::mutex> lock(ctx->mutex);
                    auto it = ctx->archives.find(archive);
                    if (it != ctx->archives.end()) {
                        hasWrittenPrimary = it->second.hasWrittenPrimary;
                        shardIdx = it->second.nextShardIndex;
                        envHash = it->second.envHash;
                        if (sameAsBase) {
                            for (const auto &e : it->second.readArchives4) {
                                if (e.shardId >= 1u && e.shardId <= kMaxMetal4ArchiveShards) {
                                    shardPresent[e.shardId] = true;
                                    shardSizeBytes[e.shardId] = e.bytes;
                                }
                            }
                        }
                    }
                }
                if (envHash == 0ull) {
                    envHash = ComputeMetal4EnvHash(mtlDev);
                }

                bool localPrimaryWritten = sameAsBase ? hasWrittenPrimary : false;
                uint32_t localShardIdx = (sameAsBase && shardIdx >= 1u && shardIdx <= kMaxMetal4ArchiveShards) ? shardIdx : 1u;
                const bool anyDirty = !batches.empty();
                bool anySucceeded = false;
                bool hadDeferredSmallBatch = false;
                uint32_t okSlots = 0u;
                uint32_t failSlots = 0u;
                uint32_t totalHarvested = 0u;
                for (const auto &b : batches) totalHarvested += b.harvestedCount;
                NSError *lastFailErr = nil;

                auto pickNextShardIndex = [&](bool *outAllFull) -> uint32_t {
                    uint32_t freeShard = 0u;
                    uint64_t smallestBytes = UINT64_MAX;
                    uint32_t smallestShard = localShardIdx;
                    if (sameAsBase) {
                        for (uint32_t s = 1u; s <= kMaxMetal4ArchiveShards; ++s) {
                            if (!shardPresent[s]) {
                                freeShard = s;
                                break;
                            }
                            if (shardSizeBytes[s] < smallestBytes) {
                                smallestBytes = shardSizeBytes[s];
                                smallestShard = s;
                            }
                        }
                        if (outAllFull) *outAllFull = (freeShard == 0u);
                        return (freeShard != 0u) ? freeShard : smallestShard;
                    }
                    for (uint32_t s = 1u; s <= kMaxMetal4ArchiveShards; ++s) {
                        NSString *cand = [NSString stringWithFormat:@"%@.s%u", reqBasePath, s];
                        if (![fm fileExistsAtPath:cand]) {
                            freeShard = s;
                            break;
                        }
                        NSDictionary<NSFileAttributeKey, id> *attrs = [fm attributesOfItemAtPath:cand error:nil];
                        NSNumber *sz = attrs[NSFileSize];
                        uint64_t b = sz ? [sz unsignedLongLongValue] : 0ull;
                        if (b < smallestBytes) {
                            smallestBytes = b;
                            smallestShard = s;
                        }
                    }
                    if (outAllFull) *outAllFull = (freeShard == 0u);
                    return (freeShard != 0u) ? freeShard : smallestShard;
                };

                auto restoreBatchToSlot = [&](DetachedSerializerBatch &failed) {
                    if (!failed.serializer || !failed.originSlot) return;
                    std::lock_guard<std::mutex> capLk(failed.originSlot->captureMutex);
                    if (!failed.originSlot->serializer) {
                        failed.originSlot->serializer = failed.serializer;
                        failed.originSlot->capturedPsoHashes = std::move(failed.capturedHashes);
                        failed.originSlot->harvestedCount.store(failed.harvestedCount, std::memory_order_release);
                    }
                    failed.serializer = nil;
                };

                for (auto &batch : batches) {
                    bool writingPrimary = !localPrimaryWritten;
                    bool allShardsFull = false;
                    uint32_t targetShard = writingPrimary ? 0u : pickNextShardIndex(&allShardsFull);
                    if (!writingPrimary && allShardsFull && batch.harvestedCount < 32u) {
                        hadDeferredSmallBatch = true;
                        restoreBatchToSlot(batch);
                        continue;
                    }
                    NSString *dstPath = writingPrimary
                        ? reqBasePath
                        : [NSString stringWithFormat:@"%@.s%u", reqBasePath, targetShard];
                    NSString *dirPath = [dstPath stringByDeletingLastPathComponent];
                    if (dirPath.length > 0 && ![fm fileExistsAtPath:dirPath]) {
                        [fm createDirectoryAtPath:dirPath withIntermediateDirectories:YES attributes:nil error:nil];
                    }
                    NSString *tmpPath = [dstPath stringByAppendingString:@".tmp"];
                    NSURL *tmpUrl = [NSURL fileURLWithPath:tmpPath isDirectory:NO];
                    [fm removeItemAtPath:tmpPath error:nil];

                    BOOL serialized = NO;
                    NSError *serErr = nil;
                    id<MTL4PipelineDataSetSerializer> ser = (id<MTL4PipelineDataSetSerializer>)batch.serializer;
                    @try {
                        serialized = [ser serializeAsArchiveAndFlushToURL:tmpUrl error:&serErr];
                    } @catch (NSException *) {
                        serialized = NO;
                    }
                    batch.serializer = nil;
                    if (!serialized) {
                        failSlots++;
                        if (serErr) lastFailErr = serErr;
                        [fm removeItemAtPath:tmpPath error:nil];
                        batch.serializer = ser;
                        restoreBatchToSlot(batch);
                        continue;
                    }

                    // Verify written Metal 4 archive before atomic replace, then drop probe before overwrite.
                    BOOL verified = NO;
                    NSError *verifyErr = nil;
                    @try {
                        id<MTL4Archive> probe = [mtlDev newArchiveWithURL:tmpUrl error:&verifyErr];
                        verified = (probe != nil);
                        probe = nil;
                    } @catch (NSException *) {
                        verified = NO;
                    }
                    if (!verified) {
                        failSlots++;
                        if (verifyErr) lastFailErr = verifyErr;
                        [fm removeItemAtPath:tmpPath error:nil];
                        batch.serializer = ser;
                        restoreBatchToSlot(batch);
                        continue;
                    }

                    std::string dstPathStr([dstPath UTF8String]);
                    if (sameAsBase) {
                        // Evict any open MTL4Archive mapping and key index entries of targetShard before replacing its file.
                        std::lock_guard<std::mutex> lock(ctx->mutex);
                        auto it = ctx->archives.find(archive);
                        if (it != ctx->archives.end()) {
                            auto &ra = it->second.readArchives4;
                            ra.erase(
                                std::remove_if(ra.begin(), ra.end(), [&](const rbx_metal::ReadArchive4Entry &e) {
                                    return e.path == dstPathStr || e.shardId == targetShard;
                                }),
                                ra.end());
                            auto &shardsMap = it->second.archivedPsoShards;
                            for (auto mit = shardsMap.begin(); mit != shardsMap.end();) {
                                if (mit->second == targetShard) mit = shardsMap.erase(mit);
                                else ++mit;
                            }
                            ctx->archiveShardsLoaded = static_cast<uint32_t>(ra.size());
                            ctx->archiveKeysLoaded = static_cast<uint32_t>(shardsMap.size());
                        }
                    }

                    NSURL *dstUrl = [NSURL fileURLWithPath:dstPath isDirectory:NO];
                    NSError *repErr = nil;
                    if (![fm replaceItemAtURL:dstUrl
                                withItemAtURL:tmpUrl
                               backupItemName:nil
                                      options:NSFileManagerItemReplacementUsingNewMetadataOnly
                             resultingItemURL:nil
                                        error:&repErr]) {
                        [fm removeItemAtPath:dstPath error:nil];
                        if (![fm moveItemAtURL:tmpUrl toURL:dstUrl error:nil]) {
                            failSlots++;
                            if (repErr) lastFailErr = repErr;
                            [fm removeItemAtPath:tmpPath error:nil];
                            continue;
                        }
                    }

                    anySucceeded = true;
                    okSlots++;
                    if (writingPrimary) {
                        localPrimaryWritten = true;
                    } else {
                        localShardIdx = (targetShard % kMaxMetal4ArchiveShards) + 1u;
                    }

                    id<MTL4Archive> reloaded = nil;
                    uint64_t dstBytes = 0ull;
                    @try {
                        NSError *reopenErr = nil;
                        reloaded = [mtlDev newArchiveWithURL:dstUrl error:&reopenErr];
                        if (reloaded) {
                            NSDictionary<NSFileAttributeKey, id> *attrs = [fm attributesOfItemAtPath:dstPath error:nil];
                            NSNumber *sz = attrs[NSFileSize];
                            if (sz) dstBytes = [sz unsignedLongLongValue];
                        }
                    } @catch (NSException *) {
                        reloaded = nil;
                    }
                    if (sameAsBase) {
                        if (!writingPrimary && targetShard >= 1u && targetShard <= kMaxMetal4ArchiveShards) {
                            shardPresent[targetShard] = true;
                            shardSizeBytes[targetShard] = dstBytes;
                        }
                        std::lock_guard<std::mutex> lock(ctx->mutex);
                        auto it = ctx->archives.find(archive);
                        if (it != ctx->archives.end()) {
                            it->second.hasWrittenPrimary = localPrimaryWritten;
                            it->second.writeArchiveTargetsPrimary = !localPrimaryWritten;
                            it->second.nextShardIndex = localShardIdx;
                            if (reloaded) {
                                it->second.readArchives4.push_back(rbx_metal::ReadArchive4Entry{
                                    dstPathStr,
                                    reloaded,
                                    dstBytes,
                                    targetShard
                                });
                                ctx->archiveShardsLoaded = static_cast<uint32_t>(it->second.readArchives4.size());
                                for (uint64_t hk : batch.capturedHashes) {
                                    if (it->second.archivedPsoShards.size() < kMaxMetal4ArchiveKeys ||
                                        it->second.archivedPsoShards.count(hk) != 0u) {
                                        it->second.archivedPsoShards[hk] = targetShard;
                                    }
                                }
                            }
                            ctx->archiveKeysLoaded = static_cast<uint32_t>(it->second.archivedPsoShards.size());
                        }
                    }
                }

                size_t totalKeys = 0u;
                uint32_t totalShards = 0u;
                if (anySucceeded && sameAsBase) {
                    std::vector<Metal4KeyShardDiskEntry> keysSnap;
                    {
                        std::lock_guard<std::mutex> lock(ctx->mutex);
                        auto it = ctx->archives.find(archive);
                        if (it != ctx->archives.end()) {
                            keysSnap.reserve(it->second.archivedPsoShards.size());
                            for (const auto &kv : it->second.archivedPsoShards) {
                                keysSnap.push_back(Metal4KeyShardDiskEntry{ kv.first, kv.second, 0u });
                            }
                            totalKeys = keysSnap.size();
                            totalShards = static_cast<uint32_t>(it->second.readArchives4.size());
                        }
                    }
                    if (!keysSnap.empty()) {
                        SaveMetal4ArchiveKeys([reqBasePath stringByAppendingString:@".keys"], envHash, keysSnap);
                    }
                }

                if (stageDiskCache) {
                    FlushStageDiskCache(stageDiskCache);
                }

                NSLog(@"[RewindBoxMetalRHI] Archive serialize (metal4=1 slots=%zu dirty=%zu harvested=%u ok=%u fail=%u shards=%u keys=%zu err=%@)",
                      slots.size(), batches.size(), totalHarvested, okSlots, failSlots, totalShards, totalKeys,
                      lastFailErr ? lastFailErr.localizedDescription : @"none");
                return (failSlots == 0u && (!anyDirty || anySucceeded || hadDeferredSmallBatch))
                    ? RBX_METAL_OK
                    : (anySucceeded ? RBX_METAL_OK : RBX_METAL_ERR_ARCHIVE);
            }
        }
#endif

        if (!mtlArchive) return RBX_METAL_ERR_ARCHIVE;
        if (writeQueue) {
            dispatch_sync(writeQueue, ^{});
        }

        std::string reqPath(utf8_path);
        bool sameAsBase = (!basePath.empty() && reqPath == basePath);
        uint32_t newEntries = archivedCount ? archivedCount->load(std::memory_order_acquire) : 0u;
        if (sameAsBase && newEntries == 0u) {
            if (stageDiskCache) FlushStageDiskCache(stageDiskCache);
            return RBX_METAL_OK;
        }

        NSString *dstPath = [NSString stringWithUTF8String:utf8_path];
        if (!dstPath) return RBX_METAL_ERR_INVALID_ARG;
        if (sameAsBase && !writeArchiveTargetsPrimary) {
            if (shardIdx < 1u || shardIdx > 15u) shardIdx = 1u;
            dstPath = [NSString stringWithFormat:@"%@.s%u", dstPath, shardIdx];
        }
        NSFileManager *fm = [NSFileManager defaultManager];
        if (sameAsBase && hasWrittenPrimary && lastSerializedCount == newEntries && [fm fileExistsAtPath:dstPath]) {
            if (stageDiskCache) FlushStageDiskCache(stageDiskCache);
            return RBX_METAL_OK;
        }
        NSString *dirPath = [dstPath stringByDeletingLastPathComponent];
        if (dirPath.length > 0 && ![fm fileExistsAtPath:dirPath]) {
            [fm createDirectoryAtPath:dirPath withIntermediateDirectories:YES attributes:nil error:nil];
        }
        NSString *tmpPath = [dstPath stringByAppendingString:@".tmp"];
        NSURL *tmpUrl = [NSURL fileURLWithPath:tmpPath];
        __block BOOL serialized = NO;
        __block NSError *m3SerErr = nil;
        void (^doSerialize)(void) = ^{
            std::unique_ptr<std::lock_guard<std::mutex>> archLk;
            if (archiveMutex) archLk = std::make_unique<std::lock_guard<std::mutex>>(*archiveMutex);
            NSError *serErr = nil;
            @try {
                serialized = [mtlArchive serializeToURL:tmpUrl error:&serErr];
            } @catch (NSException *) {
                serialized = NO;
            }
            m3SerErr = serErr;
        };
        if (writeQueue) {
            dispatch_sync(writeQueue, doSerialize);
        } else {
            doSerialize();
        }
        if (!serialized) {
            if (stageDiskCache) FlushStageDiskCache(stageDiskCache);
            NSLog(@"[RewindBoxMetalRHI] Archive serialize (metal4=0 ok=0 stage=write entries=%u err=%@)",
                  newEntries, m3SerErr ? m3SerErr.localizedDescription : @"none");
            [fm removeItemAtPath:tmpPath error:nil];
            return RBX_METAL_ERR_ARCHIVE;
        }

        // Verify written temp archive before replacing the durable file.
        BOOL verified = NO;
        NSError *verifyErr = nil;
        @try {
            MTLBinaryArchiveDescriptor *verifyDesc = [[MTLBinaryArchiveDescriptor alloc] init];
            verifyDesc.url = tmpUrl;
            id<MTLBinaryArchive> probe = [mtlDev newBinaryArchiveWithDescriptor:verifyDesc error:&verifyErr];
            verified = (probe != nil);
        } @catch (NSException *) {
            verified = NO;
        }
        if (!verified) {
            if (stageDiskCache) FlushStageDiskCache(stageDiskCache);
            NSLog(@"[RewindBoxMetalRHI] Archive serialize (metal4=0 ok=0 stage=verify entries=%u err=%@)",
                  newEntries, verifyErr ? verifyErr.localizedDescription : @"none");
            [fm removeItemAtPath:tmpPath error:nil];
            return RBX_METAL_ERR_ARCHIVE;
        }

        NSURL *dstUrl = [NSURL fileURLWithPath:dstPath];
        NSError *repErr = nil;
        if (![fm replaceItemAtURL:dstUrl
                    withItemAtURL:tmpUrl
                   backupItemName:nil
                          options:NSFileManagerItemReplacementUsingNewMetadataOnly
                 resultingItemURL:nil
                            error:&repErr]) {
            [fm removeItemAtPath:dstPath error:nil];
            if (![fm moveItemAtURL:tmpUrl toURL:dstUrl error:nil]) {
                NSLog(@"[RewindBoxMetalRHI] Archive serialize (metal4=0 ok=0 stage=replace entries=%u err=%@)",
                      newEntries, repErr ? repErr.localizedDescription : @"none");
                [fm removeItemAtPath:tmpPath error:nil];
                return RBX_METAL_ERR_ARCHIVE;
            }
        }
        {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            auto it = ctx->archives.find(archive);
            if (it != ctx->archives.end() && sameAsBase) {
                it->second.hasWrittenPrimary = true;
                it->second.lastSerializedCount = newEntries;
            }
        }
        if (stageDiskCache) {
            FlushStageDiskCache(stageDiskCache);
        }
        NSLog(@"[RewindBoxMetalRHI] Archive serialize (metal4=0 ok=1 entries=%u err=none)", newEntries);
        return RBX_METAL_OK;
    }
}

void rbx_metal_archive_destroy(rbx_metal_device_t device, rbx_metal_archive_t archive) {
    if (archive == 0) return;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return;
    dispatch_queue_t writeQueue = nil;
    {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto it = ctx->archives.find(archive);
        if (it == ctx->archives.end()) return;
        writeQueue = it->second.writeQueue;
        ctx->archives.erase(it);
    }
    if (writeQueue) {
        dispatch_sync(writeQueue, ^{});
    }
}

rbx_metal_status_t rbx_metal_stage_cache_probe(
    rbx_metal_device_t device,
    const rbx_metal_shader_compile_desc_t *desc,
    uint32_t *out_first_vb_slot) {
    if (!desc || !out_first_vb_slot) return RBX_METAL_ERR_INVALID_ARG;
    *out_first_vb_slot = 0u;
    std::shared_ptr<rbx_metal::DeviceContext> ctxSp = rbx_metal::AcquireDevice(device);
    rbx_metal::DeviceContext *ctx = ctxSp.get();
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    uint32_t firstVb = 0u;
    uint64_t mslHash = 0ull;
    std::string entryName;
    if (!ResolveCachedStageMeta(ctx, desc, firstVb, mslHash, entryName)) {
        return RBX_METAL_ERR_SHADER_COMPILE;
    }
    *out_first_vb_slot = firstVb;
    return RBX_METAL_OK;
}

rbx_metal_status_t rbx_metal_archive_probe_render(
    rbx_metal_device_t device,
    rbx_metal_archive_t archive,
    const rbx_metal_shader_compile_desc_t *vs_desc,
    const rbx_metal_shader_compile_desc_t *fs_desc,
    const rbx_metal_render_pipeline_desc_t *pso_desc,
    uint8_t *out_in_archive) {
    if (!out_in_archive || !vs_desc || !pso_desc || archive == 0) {
        return RBX_METAL_ERR_INVALID_ARG;
    }
    *out_in_archive = 0u;
    std::shared_ptr<rbx_metal::DeviceContext> ctxSp = rbx_metal::AcquireDevice(device);
    rbx_metal::DeviceContext *ctx = ctxSp.get();
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
#if RBX_HAS_METAL4_SDK
    {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        if (!ctx->useMetal4Commands || !ctx->hasMetal4Compiler ||
            ctx->m4FastLookupDisabled.load(std::memory_order_acquire)) {
            return RBX_METAL_OK;
        }
        auto ait = ctx->archives.find(archive);
        if (ait == ctx->archives.end() ||
            ait->second.readArchives4.empty() ||
            ait->second.archivedPsoShards.empty()) {
            return RBX_METAL_OK;
        }
    }

    uint32_t vsFirstVb = 0u;
    uint64_t vsMslHash = 0ull;
    std::string vsEntryName;
    if (!ResolveCachedStageMeta(ctx, vs_desc, vsFirstVb, vsMslHash, vsEntryName)) {
        return RBX_METAL_OK;
    }
    rbx_metal::ShaderRecord vsStub;
    vsStub.mslHash = vsMslHash;
    vsStub.entryName = std::move(vsEntryName);
    vsStub.preciseMath = vs_desc->precise_math;

    rbx_metal::ShaderRecord fsStub;
    const rbx_metal::ShaderRecord *fsStubPtr = nullptr;
    if (fs_desc && fs_desc->spirv_bytes && fs_desc->spirv_byte_length >= 20u) {
        uint32_t fsFirstVb = 0u;
        uint64_t fsMslHash = 0ull;
        std::string fsEntryName;
        if (!ResolveCachedStageMeta(ctx, fs_desc, fsFirstVb, fsMslHash, fsEntryName)) {
            return RBX_METAL_OK;
        }
        fsStub.mslHash = fsMslHash;
        fsStub.entryName = std::move(fsEntryName);
        fsStub.preciseMath = fs_desc->precise_math;
        fsStubPtr = &fsStub;
    }

    const uint64_t m4LegacyKey = ComputeMetal4RenderArchiveKey(*pso_desc, vsStub, fsStubPtr);
    id<MTLDevice> mtlDev = nil;
    {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        mtlDev = ctx->device;
    }
    bool hasDualBlend = false;
    uint32_t probeCC = std::min<uint32_t>(pso_desc->color_count, 8u);
    for (uint32_t i = 0u; i < probeCC; ++i) {
        const auto &b = pso_desc->blends[i];
        if (!b.enable) continue;
        auto isDual = [](uint8_t f) { return f >= 15u && f <= 18u; };
        if (isDual(b.src_rgb) || isDual(b.dst_rgb) || isDual(b.src_alpha) || isDual(b.dst_alpha)) {
            hasDualBlend = true;
            break;
        }
    }
    rbx_metal_render_pipeline_desc_t canonProbeDesc = CanonicalizeRenderPipelineDesc(*pso_desc, mtlDev, /*fsHasDualSource=*/true);
    const uint64_t m4CanonKey = ComputeMetal4RenderArchiveKey(canonProbeDesc, vsStub, fsStubPtr);
    uint64_t m4CanonNoDualKey = 0ull;
    if (hasDualBlend) {
        rbx_metal_render_pipeline_desc_t canonNoDualDesc = CanonicalizeRenderPipelineDesc(*pso_desc, mtlDev, /*fsHasDualSource=*/false);
        m4CanonNoDualKey = ComputeMetal4RenderArchiveKey(canonNoDualDesc, vsStub, fsStubPtr);
    }
    if (m4CanonKey != 0ull || m4CanonNoDualKey != 0ull || m4LegacyKey != 0ull) {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto ait = ctx->archives.find(archive);
        if (ait != ctx->archives.end() && !ait->second.readArchives4.empty()) {
            if (m4CanonKey != 0ull && ait->second.archivedPsoShards.count(m4CanonKey) != 0u) {
                *out_in_archive = 1u;
            } else if (m4CanonNoDualKey != 0ull && ait->second.archivedPsoShards.count(m4CanonNoDualKey) != 0u) {
                *out_in_archive = 1u;
            } else if (m4LegacyKey != 0ull && m4LegacyKey != m4CanonKey) {
                auto lit = ait->second.archivedPsoShards.find(m4LegacyKey);
                if (lit != ait->second.archivedPsoShards.end()) {
                    *out_in_archive = 1u;
                    if (m4CanonKey != 0ull && ait->second.archivedPsoShards.size() < kMaxMetal4ArchiveKeys) {
                        ait->second.archivedPsoShards[m4CanonKey] = lit->second;
                    }
                }
            }
        }
    }
    return RBX_METAL_OK;
#else
    (void)archive;
    (void)fs_desc;
    return RBX_METAL_OK;
#endif
}

rbx_metal_status_t rbx_metal_shader_create_spirv(
    rbx_metal_device_t device,
    const rbx_metal_shader_compile_desc_t *desc,
    rbx_metal_shader_t *out_shader,
    char *out_error_buf,
    int32_t err_cap) {
    CopyErrorMsg(out_error_buf, err_cap, "");
    if (!desc || !out_shader || !desc->spirv_bytes || desc->spirv_byte_length < 20u || (desc->spirv_byte_length % 4u) != 0u) {
        CopyErrorMsg(out_error_buf, err_cap, "Invalid SPIR-V input");
        return RBX_METAL_ERR_INVALID_ARG;
    }
    *out_shader = 0;

    std::shared_ptr<rbx_metal::DeviceContext> ctxSp = rbx_metal::AcquireDevice(device);
    rbx_metal::DeviceContext *ctx = ctxSp.get();
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    uint32_t epochStart = ctx->compileCancelEpoch.load(std::memory_order_acquire);
    id<MTLDevice> mtlDev = nil;
    const bool enablePointSize =
        (desc->stage == RBX_METAL_STAGE_VERTEX) &&
        ((desc->reserved0 & RBX_METAL_SHADER_FLAG_ENABLE_POINT_SIZE) != 0u);
    uint64_t cacheHash = 0;
    uint64_t cacheHashLo = 0;
    uint32_t compileFlags = 0;
    ComputeShaderCompileKey(desc, cacheHash, cacheHashLo, compileFlags);
    std::shared_ptr<rbx_metal::StageDiskCache> stageDiskCache;
    DefaultTemplateEnv tplEnv;
    {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        mtlDev = ctx->device;
        stageDiskCache = ctx->stageDiskCache;
        auto lit = ctx->liveShaderIndex.find(cacheHash);
        if (lit != ctx->liveShaderIndex.end()) {
            for (uint64_t sh : lit->second) {
                auto sit = ctx->shaders.find(sh);
                if (sit != ctx->shaders.end()) {
                    const auto &existing = sit->second;
                    if (existing.spirvHashHi == cacheHash &&
                        existing.spirvHashLo == cacheHashLo &&
                        existing.spirvSize == desc->spirv_byte_length &&
                        existing.compileFlags == compileFlags &&
                        existing.library && existing.function) {
                        // Copy before insert: SlotMap::insert may reallocate slots_ and invalidate references.
                        rbx_metal::ShaderRecord rec = existing;
                        uint64_t handle = ctx->shaders.insert(std::move(rec));
                        IndexLiveShaderLocked(ctx, handle, cacheHash);
                        *out_shader = handle;
                        return RBX_METAL_OK;
                    }
                }
            }
        }
        auto cit = ctx->compiledShaderCache.find(cacheHash);
        if (cit != ctx->compiledShaderCache.end()) {
            for (auto &entry : cit->second) {
                if (entry.spirvHashHi == cacheHash &&
                    entry.spirvHashLo == cacheHashLo &&
                    entry.spirvSize == desc->spirv_byte_length &&
                    entry.compileFlags == compileFlags &&
                    entry.library && entry.function) {
                    entry.lastUseTick = ++ctx->shaderCacheUseCounter;

                    rbx_metal::ShaderRecord rec;
                    rec.library = entry.library;
                    rec.function = entry.function;
                    rec.stage = entry.stage;
                    rec.firstVbSlot = entry.firstVbSlot;
                    rec.tgSizeX = entry.tgSizeX;
                    rec.tgSizeY = entry.tgSizeY;
                    rec.tgSizeZ = entry.tgSizeZ;
                    rec.needsBufferSizes = entry.needsBufferSizes;
                    rec.preciseMath = entry.preciseMath;
                    rec.hasDualSourceOutput = entry.hasDualSourceOutput;
                    rec.mslHash = entry.mslHash;
                    rec.entryName = entry.entryName;
                    rec.bindings = entry.bindings;
                    for (uint32_t s = 0u; s < 8u; ++s) rec.setArgBufSlot[s] = entry.setArgBufSlot[s];
                    rec.usedSetsMask = rbx_metal::ComputeShaderUsedSetsMask(rec);
                    for (uint32_t s = 0u; s < 4u; ++s) {
                        rec.extraSetKind[s] = entry.extraSetKind[s];
                        rec.extraSetSamplerOffset[s] = entry.extraSetSamplerOffset[s];
                        rec.setBufferSizesArgId[s] = entry.setBufferSizesArgId[s];
                        rec.setArgEncoders[s] = entry.setArgEncoders[s];
                        rec.setArgEncodedLength[s] = entry.setArgEncodedLength[s];
                        rec.setArgAlignment[s] = entry.setArgAlignment[s];
                        rec.setDefaults[s] = entry.setDefaults[s];
                        rec.setArgDescs[s] = entry.setArgDescs[s];
                        rec.setSlotKind[s] = entry.setSlotKind[s];
                        rec.setSlotTexType[s] = entry.setSlotTexType[s];
                        rec.setSlotWritable[s] = entry.setSlotWritable[s];
                        rec.setDefaultBytes[s] = entry.setDefaultBytes[s];
                        rec.setDefaultDummyBitmask[s] = entry.setDefaultDummyBitmask[s];
                        rec.setSlotByteOffset[s] = entry.setSlotByteOffset[s];
                        rec.setDirectArgWriteOk[s] = entry.setDirectArgWriteOk[s];
                    }
                    rec.readsTextures = rbx_metal::ComputeShaderReadsTextures(rec);
                    for (uint32_t s = 0u; s < 4u; ++s) {
                        rec.setArgDescs[s].clear();
                        rec.setArgDescs[s].shrink_to_fit();
                    }
                    rec.spirvHashHi = cacheHash;
                    rec.spirvHashLo = cacheHashLo;
                    rec.spirvSize = desc->spirv_byte_length;
                    rec.compileFlags = compileFlags;
                    uint64_t handle = ctx->shaders.insert(std::move(rec));
                    IndexLiveShaderLocked(ctx, handle, cacheHash);
                    *out_shader = handle;
                    return RBX_METAL_OK;
                }
            }
        }
        tplEnv = SnapshotDefaultTemplateEnvLocked(ctx);
    }
    if (!mtlDev) return RBX_METAL_ERR_NO_DEVICE;

    // Single-flight deduplication: if another worker is already translating/compiling this exact
    // stage (29,728 refs for 12,988 unique stages on SSBU), wait and reuse its MTLLibrary/ShaderRecord
    // instead of running SPIRV-Cross + MTL4Compiler twice.
    const rbx_metal::ShaderFlightKey flightKey{ cacheHash, cacheHashLo, desc->spirv_byte_length, compileFlags };
    InFlightShaderGuard flightGuard;
    while (true) {
        std::shared_ptr<rbx_metal::InFlightCompileWait> waitTarget;
        {
            std::lock_guard<std::mutex> flk(ctx->inFlightShaderMutex);
            auto fit = ctx->inFlightShaders.find(flightKey);
            if (fit != ctx->inFlightShaders.end()) {
                waitTarget = fit->second;
            } else {
                auto mine = std::make_shared<rbx_metal::InFlightCompileWait>();
                ctx->inFlightShaders.emplace(flightKey, mine);
                flightGuard.ctx = ctx;
                flightGuard.key = flightKey;
                flightGuard.waiter = std::move(mine);
                flightGuard.active = true;
                break;
            }
        }
        {
            std::unique_lock<std::mutex> wl(waitTarget->m);
            while (!waitTarget->done) {
                waitTarget->cv.wait_for(wl, std::chrono::milliseconds(20));
                if (ctx->compileCancelEpoch.load(std::memory_order_acquire) != epochStart) {
                    return RBX_METAL_ERR_CANCELLED;
                }
                if (ctx->asyncState && ctx->asyncState->destroyed.load(std::memory_order_acquire)) {
                    return RBX_METAL_ERR_NO_DEVICE;
                }
            }
        }
        {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            auto lit = ctx->liveShaderIndex.find(cacheHash);
            if (lit != ctx->liveShaderIndex.end()) {
                for (uint64_t sh : lit->second) {
                    auto sit = ctx->shaders.find(sh);
                    if (sit != ctx->shaders.end()) {
                        const auto &existing = sit->second;
                        if (existing.spirvHashHi == cacheHash &&
                            existing.spirvHashLo == cacheHashLo &&
                            existing.spirvSize == desc->spirv_byte_length &&
                            existing.compileFlags == compileFlags &&
                            existing.library && existing.function) {
                            rbx_metal::ShaderRecord rec = existing;
                            uint64_t handle = ctx->shaders.insert(std::move(rec));
                            IndexLiveShaderLocked(ctx, handle, cacheHash);
                            *out_shader = handle;
                            return RBX_METAL_OK;
                        }
                    }
                }
            }
            auto cit = ctx->compiledShaderCache.find(cacheHash);
            if (cit != ctx->compiledShaderCache.end()) {
                for (auto &entry : cit->second) {
                    if (entry.spirvHashHi == cacheHash &&
                        entry.spirvHashLo == cacheHashLo &&
                        entry.spirvSize == desc->spirv_byte_length &&
                        entry.compileFlags == compileFlags &&
                        entry.library && entry.function) {
                        entry.lastUseTick = ++ctx->shaderCacheUseCounter;
                        rbx_metal::ShaderRecord rec;
                        rec.library = entry.library;
                        rec.function = entry.function;
                        rec.stage = entry.stage;
                        rec.firstVbSlot = entry.firstVbSlot;
                        rec.tgSizeX = entry.tgSizeX;
                        rec.tgSizeY = entry.tgSizeY;
                        rec.tgSizeZ = entry.tgSizeZ;
                        rec.needsBufferSizes = entry.needsBufferSizes;
                        rec.preciseMath = entry.preciseMath;
                        rec.hasDualSourceOutput = entry.hasDualSourceOutput;
                        rec.mslHash = entry.mslHash;
                        rec.entryName = entry.entryName;
                        rec.bindings = entry.bindings;
                        for (uint32_t s = 0u; s < 8u; ++s) rec.setArgBufSlot[s] = entry.setArgBufSlot[s];
                        rec.usedSetsMask = rbx_metal::ComputeShaderUsedSetsMask(rec);
                        for (uint32_t s = 0u; s < 4u; ++s) {
                            rec.extraSetKind[s] = entry.extraSetKind[s];
                            rec.extraSetSamplerOffset[s] = entry.extraSetSamplerOffset[s];
                            rec.setBufferSizesArgId[s] = entry.setBufferSizesArgId[s];
                            rec.setArgEncoders[s] = entry.setArgEncoders[s];
                            rec.setArgEncodedLength[s] = entry.setArgEncodedLength[s];
                            rec.setArgAlignment[s] = entry.setArgAlignment[s];
                            rec.setDefaults[s] = entry.setDefaults[s];
                            rec.setArgDescs[s] = entry.setArgDescs[s];
                            rec.setSlotKind[s] = entry.setSlotKind[s];
                            rec.setSlotTexType[s] = entry.setSlotTexType[s];
                            rec.setSlotWritable[s] = entry.setSlotWritable[s];
                            rec.setDefaultBytes[s] = entry.setDefaultBytes[s];
                            rec.setDefaultDummyBitmask[s] = entry.setDefaultDummyBitmask[s];
                            rec.setSlotByteOffset[s] = entry.setSlotByteOffset[s];
                            rec.setDirectArgWriteOk[s] = entry.setDirectArgWriteOk[s];
                        }
                        rec.readsTextures = rbx_metal::ComputeShaderReadsTextures(rec);
                        for (uint32_t s = 0u; s < 4u; ++s) {
                            rec.setArgDescs[s].clear();
                            rec.setArgDescs[s].shrink_to_fit();
                        }
                        rec.spirvHashHi = cacheHash;
                        rec.spirvHashLo = cacheHashLo;
                        rec.spirvSize = desc->spirv_byte_length;
                        rec.compileFlags = compileFlags;
                        uint64_t handle = ctx->shaders.insert(std::move(rec));
                        IndexLiveShaderLocked(ctx, handle, cacheHash);
                        *out_shader = handle;
                        return RBX_METAL_OK;
                    }
                }
            }
        }
    }

    std::string mslSource;
    std::string entryName = "main0";
    std::vector<rbx_metal_shader_binding_t> bindings;
    uint32_t setArgBufSlot[8]{ UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX };
    uint32_t setBufferSizesArgId[4]{ UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX };
    uint32_t candidateBufSizesId[4]{ UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX };
    uint8_t extraSetKind[4]{ 0u, 0u, 0u, 0u };
    uint32_t extraSetSamplerOffset[4]{ 0u, 0u, 0u, 0u };
    std::vector<rbx_metal::ArgSlotDefault> setDefaults[4];
    std::vector<rbx_metal::ArgDescriptorItem> setArgDescs[4];
    uint32_t firstVbSlot = 0u;
    uint32_t tgX = 1u, tgY = 1u, tgZ = 1u;
    uint8_t needsBufSizes = 0u;
    uint8_t cachedDualSrc = 0u;
    uint64_t cachedMslHash = 0ull;
    bool loadedFromStageDiskCache = false;

    if (stageDiskCache) {
        StageBlobPayload cachedStage;
        if (TryReadStageDiskCache(stageDiskCache, cacheHash, cacheHashLo, desc->spirv_byte_length, compileFlags, cachedStage)) {
            mslSource = std::move(cachedStage.mslSource);
            entryName = std::move(cachedStage.entryName);
            bindings = std::move(cachedStage.bindings);
            for (uint32_t s = 0u; s < 8u; ++s) setArgBufSlot[s] = cachedStage.setArgBufSlot[s];
            for (uint32_t s = 0u; s < 4u; ++s) {
                setBufferSizesArgId[s] = cachedStage.setBufferSizesArgId[s];
                extraSetKind[s] = cachedStage.extraSetKind[s];
                extraSetSamplerOffset[s] = cachedStage.extraSetSamplerOffset[s];
                setDefaults[s] = std::move(cachedStage.setDefaults[s]);
                setArgDescs[s] = std::move(cachedStage.setArgDescs[s]);
            }
            firstVbSlot = cachedStage.firstVbSlot;
            tgX = cachedStage.tgSizeX;
            tgY = cachedStage.tgSizeY;
            tgZ = cachedStage.tgSizeZ;
            needsBufSizes = cachedStage.needsBufferSizes;
            cachedDualSrc = cachedStage.hasDualSourceOutput;
            cachedMslHash = cachedStage.mslHash;
            loadedFromStageDiskCache = true;
            ctx->stageCacheHits.fetch_add(1u, std::memory_order_relaxed);
        } else {
            ctx->stageCacheMisses.fetch_add(1u, std::memory_order_relaxed);
        }
    }

    if (!loadedFromStageDiskCache) try {
        class RbxCompilerMSL final : public SPIRV_CROSS_NAMESPACE::CompilerMSL {
        public:
            using SPIRV_CROSS_NAMESPACE::CompilerMSL::CompilerMSL;
            void set_spec_const_u32(uint32_t id, uint32_t value) {
                get<SPIRV_CROSS_NAMESPACE::SPIRConstant>(id).m.c[0].r[0].u32 = value;
            }
            const SPIRV_CROSS_NAMESPACE::SPIREntryPoint &entry_point() const {
                return get_entry_point();
            }
        };

        const uint32_t *words = static_cast<const uint32_t *>(desc->spirv_bytes);
        size_t wordCount = desc->spirv_byte_length / sizeof(uint32_t);
        RbxCompilerMSL compiler(words, wordCount);

        auto glslOpts = compiler.get_common_options();
        glslOpts.vertex.flip_vert_y = (desc->flip_vert_y != 0);
        glslOpts.vertex.fixup_clipspace = false;
        compiler.set_common_options(glslOpts);

        SPIRV_CROSS_NAMESPACE::CompilerMSL::Options mslOpts;
#if TARGET_OS_OSX
        mslOpts.platform = SPIRV_CROSS_NAMESPACE::CompilerMSL::Options::macOS;
#else
        mslOpts.platform = SPIRV_CROSS_NAMESPACE::CompilerMSL::Options::iOS;
#endif
        mslOpts.set_msl_version(3, 2, 0);
        mslOpts.argument_buffers = true;
        mslOpts.argument_buffers_tier =
            SPIRV_CROSS_NAMESPACE::CompilerMSL::Options::ArgumentBuffersTier::Tier2;
        mslOpts.texture_buffer_native = true;
        mslOpts.force_native_arrays = false;
        mslOpts.pad_fragment_output_components = true;
        mslOpts.ios_support_base_vertex_instance = true;
        mslOpts.enable_decoration_binding = false;
        mslOpts.enable_point_size_builtin = enablePointSize;
        mslOpts.enable_point_size_default = enablePointSize;
        mslOpts.default_point_size = 1.0f;
        mslOpts.replace_recursive_inputs = true;
        mslOpts.sample_dref_lod_array_as_grad = true;
        mslOpts.ios_use_simdgroup_functions = true;
        mslOpts.agx_manual_cube_grad_fixup = true;
        mslOpts.check_discarded_frag_stores = true;
        mslOpts.buffer_size_buffer_index = rbx_metal::kBufferSizeSlot;
        mslOpts.swizzle_buffer_index = 30u;
        compiler.set_msl_options(mslOpts);

        const spv::ExecutionModel execModel = ToSpvModel(desc->stage);
        auto eps = compiler.get_entry_points_and_stages();
        bool matchedEp = false;
        if (desc->entry_point && desc->entry_point[0] != '\0' && execModel != spv::ExecutionModelMax) {
            for (const auto &epInfo : eps) {
                if (epInfo.execution_model == execModel && epInfo.name == desc->entry_point) {
                    compiler.set_entry_point(epInfo.name, epInfo.execution_model);
                    matchedEp = true;
                    break;
                }
            }
            if (!matchedEp) {
                for (const auto &epInfo : eps) {
                    if (epInfo.execution_model == execModel) {
                        compiler.set_entry_point(epInfo.name, epInfo.execution_model);
                        matchedEp = true;
                        break;
                    }
                }
            }
        } else if (execModel != spv::ExecutionModelMax) {
            for (const auto &epInfo : eps) {
                if (epInfo.execution_model == execModel) {
                    compiler.set_entry_point(epInfo.name, epInfo.execution_model);
                    matchedEp = true;
                    break;
                }
            }
        }
        if (!matchedEp) {
            std::string diag = "SPIR-V entry point not found (eps=" + std::to_string(eps.size());
            for (const auto &epInfo : eps) {
                diag += ", [" + epInfo.name + ":" + std::to_string(static_cast<int>(epInfo.execution_model)) + "]";
            }
            diag += ")";
            CopyErrorMsg(out_error_buf, err_cap, diag.c_str());
            return RBX_METAL_ERR_SHADER_COMPILE;
        }

        if (desc->allow_discrete_sets_0_to_3) {
            for (uint32_t s = 0u; s < 4u; ++s) {
                compiler.add_discrete_descriptor_set(s);
            }
            for (uint32_t s = 4u; s < 8u; ++s) {
                compiler.set_argument_buffer_device_address_space(s, true);
            }
        } else {
            for (uint32_t s = 0u; s < 8u; ++s) {
                compiler.set_argument_buffer_device_address_space(s, true);
            }
        }

        // Apply optional SPIR-V specialization constants if provided.
        if (desc->spec_const_count > 0 && desc->spec_const_ids && desc->spec_const_values) {
            auto specConsts = compiler.get_specialization_constants();
            for (const auto &sc : specConsts) {
                for (uint32_t k = 0; k < desc->spec_const_count; ++k) {
                    if (sc.constant_id == desc->spec_const_ids[k]) {
                        compiler.set_spec_const_u32(sc.id, desc->spec_const_values[k]);
                    }
                }
            }
        }

        auto activeVars = compiler.get_active_interface_variables();
        compiler.set_enabled_interface_variables(activeVars);
        auto res = compiler.get_shader_resources(activeVars);

        if (desc->allow_discrete_sets_0_to_3) {
            bool extraSetUsed[8]{};
            auto markExtra = [&](const SPIRV_CROSS_NAMESPACE::SmallVector<SPIRV_CROSS_NAMESPACE::Resource> &list) {
                for (const auto &r : list) {
                    uint32_t s = compiler.get_decoration(r.id, spv::DecorationDescriptorSet);
                    if (s >= 4u && s < 8u) extraSetUsed[s] = true;
                }
            };
            markExtra(res.sampled_images);
            markExtra(res.separate_images);
            markExtra(res.separate_samplers);
            markExtra(res.storage_images);
            markExtra(res.uniform_buffers);
            markExtra(res.storage_buffers);
            markExtra(res.atomic_counters);

            uint32_t nextArgBufSlot = 0u;
            size_t discreteExtraIdx[8]{
                SIZE_MAX, SIZE_MAX, SIZE_MAX, SIZE_MAX, SIZE_MAX, SIZE_MAX, SIZE_MAX, SIZE_MAX
            };
            for (uint32_t s = 4u; s < 8u; ++s) {
                if (!extraSetUsed[s]) continue;
                setArgBufSlot[s] = nextArgBufSlot++;
                SPIRV_CROSS_NAMESPACE::MSLResourceBinding abBind{};
                abBind.stage = execModel;
                abBind.desc_set = s;
                abBind.binding = SPIRV_CROSS_NAMESPACE::kArgumentBufferBinding;
                abBind.count = 1u;
                abBind.msl_buffer = setArgBufSlot[s];
                compiler.add_msl_resource_binding(abBind);

                rbx_metal_shader_binding_t rb{};
                rb.set = s;
                rb.binding = 0u;
                rb.kind = RBX_METAL_BIND_ARG_BUFFER;
                rb.msl_slot = setArgBufSlot[s];
                rb.msl_secondary_slot = 0u;
                rb.array_size = 1u;
                discreteExtraIdx[s] = bindings.size();
                bindings.push_back(rb);
            }

            uint32_t nextIdInSet[8]{};
            bool dHasImg[4]{};
            bool dHasTex[4]{};
            bool dHasSamp[4]{};
            bool dHasSepSamp[4]{};
            bool dHasFixed[4]{};
            uint32_t dSampBase[4]{};
            auto assignExtraArgIds = [&](const SPIRV_CROSS_NAMESPACE::SmallVector<SPIRV_CROSS_NAMESPACE::Resource> &list, uint8_t itemClass) {
                // itemClass: 0=sampled_image, 1=separate_image, 2=separate_sampler, 3=storage_image
                for (const auto &r : list) {
                    uint32_t s = compiler.get_decoration(r.id, spv::DecorationDescriptorSet);
                    if (s < 4u || s >= 8u) continue;
                    uint32_t b = compiler.get_decoration(r.id, spv::DecorationBinding);
                    const auto &t = compiler.get_type(r.type_id);
                    uint32_t arrLen = ComputeArrayLength(t);
                    bool isFixedArr = !t.array.empty() && t.array_size_literal[0] && t.array[0] > 0u;
                    uint32_t ei = s - 4u;
                    SPIRV_CROSS_NAMESPACE::MSLResourceBinding rb{};
                    rb.stage = execModel;
                    rb.desc_set = s;
                    rb.binding = b;
                    rb.count = arrLen;
                    if (itemClass == 2u) {
                        rb.msl_sampler = nextIdInSet[s];
                        if (!dHasSamp[ei]) {
                            dSampBase[ei] = rb.msl_sampler;
                        }
                        dHasSepSamp[ei] = true;
                        nextIdInSet[s] += arrLen;
                        dHasSamp[ei] = true;
                    } else {
                        rb.msl_texture = nextIdInSet[s];
                        nextIdInSet[s] += arrLen;
                        if (itemClass == 3u) {
                            dHasImg[ei] = true;
                        } else {
                            dHasTex[ei] = true;
                        }
                        if (itemClass == 0u && t.image.dim != spv::DimBuffer) {
                            rb.msl_sampler = nextIdInSet[s];
                            if (!dHasSamp[ei]) {
                                dSampBase[ei] = rb.msl_sampler;
                            }
                            dHasSamp[ei] = true;
                            if (isFixedArr) dHasFixed[ei] = true;
                            nextIdInSet[s] += arrLen;
                        }
                    }
                    compiler.add_msl_resource_binding(rb);
                }
            };
            assignExtraArgIds(res.sampled_images, 0u);
            assignExtraArgIds(res.separate_images, 1u);
            assignExtraArgIds(res.separate_samplers, 2u);
            assignExtraArgIds(res.storage_images, 3u);
            for (uint32_t s = 4u; s < 8u; ++s) {
                uint32_t ei = s - 4u;
                uint8_t k = 0u;
                if (dHasImg[ei] && !dHasSamp[ei]) k = 4u;
                else if (dHasSamp[ei] && !dHasTex[ei] && !dHasImg[ei]) k = 2u;
                else if (dHasTex[ei] && dHasSamp[ei]) k = 3u;
                else if (dHasTex[ei]) k = 1u;
                extraSetKind[ei] = k;
                extraSetSamplerOffset[ei] = (k == 3u && (dHasFixed[ei] || dHasSepSamp[ei])) ? dSampBase[ei] : 0u;
                if (discreteExtraIdx[s] != SIZE_MAX) {
                    bindings[discreteExtraIdx[s]].binding = k;
                }
            }

            if (ctx->compileCancelEpoch.load(std::memory_order_acquire) != epochStart) {
                return RBX_METAL_ERR_CANCELLED;
            }

            mslSource = compiler.compile();
            const auto &ep = compiler.entry_point();
            entryName = !ep.name.empty()
                ? ep.name
                : compiler.get_cleansed_entry_point_name(ep.orig_name, ep.model);
            if (entryName.empty()) entryName = "main0";

            needsBufSizes = compiler.needs_buffer_size_buffer() ? 1u : 0u;
            tgX = std::max(1u, ep.workgroup_size.x);
            tgY = std::max(1u, ep.workgroup_size.y);
            tgZ = std::max(1u, ep.workgroup_size.z);

            uint32_t maxUsedBufSlotPlusOne = nextArgBufSlot;
            auto collect = [&](const SPIRV_CROSS_NAMESPACE::SmallVector<SPIRV_CROSS_NAMESPACE::Resource> &list, uint32_t kind, bool checkDimBuffer) {
                for (const auto &r : list) {
                    uint32_t s = compiler.get_decoration(r.id, spv::DecorationDescriptorSet);
                    if (s >= 4u) continue;
                    uint32_t mslSlot = compiler.get_automatic_msl_resource_binding(r.id);
                    if (mslSlot == ~0u) continue;

                    const auto &t = compiler.get_type(r.type_id);
                    uint32_t effKind = kind;
                    if (checkDimBuffer && t.image.dim == spv::DimBuffer) {
                        effKind = RBX_METAL_BIND_BUFFER_TEXTURE;
                    }
                    uint32_t secSlot = 0u;
                    if (kind == RBX_METAL_BIND_SAMPLED_IMAGE && effKind == RBX_METAL_BIND_SAMPLED_IMAGE) {
                        uint32_t sSlot = compiler.get_automatic_msl_resource_binding_secondary(r.id);
                        if (sSlot != ~0u) secSlot = sSlot;
                    }
                    uint32_t arrLen = ComputeArrayLength(t);
                    rbx_metal_shader_binding_t rb{};
                    rb.set = s;
                    rb.binding = compiler.get_decoration(r.id, spv::DecorationBinding);
                    rb.kind = effKind;
                    rb.msl_slot = mslSlot;
                    rb.msl_secondary_slot = secSlot;
                    rb.array_size = arrLen;
                    bindings.push_back(rb);

                    if ((effKind == RBX_METAL_BIND_UBO || effKind == RBX_METAL_BIND_SSBO) && mslSlot < 29u) {
                        maxUsedBufSlotPlusOne = std::max(maxUsedBufSlotPlusOne, mslSlot + arrLen);
                    }
                }
            };

            collect(res.uniform_buffers, RBX_METAL_BIND_UBO, false);
            collect(res.storage_buffers, RBX_METAL_BIND_SSBO, false);
            collect(res.atomic_counters, RBX_METAL_BIND_SSBO, false);
            collect(res.sampled_images, RBX_METAL_BIND_SAMPLED_IMAGE, true);
            collect(res.separate_images, RBX_METAL_BIND_TEXTURE, true);
            collect(res.separate_samplers, RBX_METAL_BIND_SAMPLER, false);
            collect(res.storage_images, RBX_METAL_BIND_IMAGE, true);

            for (uint32_t s = 4u; s < 8u; ++s) {
                if (setArgBufSlot[s] != UINT32_MAX && !HasArgBufferParamForSet(mslSource, s)) {
                    setArgBufSlot[s] = UINT32_MAX;
                    extraSetKind[s - 4u] = 0u;
                    extraSetSamplerOffset[s - 4u] = 0u;
                }
            }
            bindings.erase(
                std::remove_if(bindings.begin(), bindings.end(), [&](const rbx_metal_shader_binding_t &b) {
                    return b.kind == RBX_METAL_BIND_ARG_BUFFER && b.set >= 4u && b.set < 8u &&
                           setArgBufSlot[b.set] == UINT32_MAX;
                }),
                bindings.end());

            maxUsedBufSlotPlusOne += static_cast<uint32_t>(res.push_constant_buffers.size());
            firstVbSlot = std::min(maxUsedBufSlotPlusOne, 28u);
        } else {
            // Tier 2 Argument Buffers for ALL descriptor sets 0..7:
            // Eliminates Metal discrete limits (sampler 0..15, texture 0..127) and guarantees firstVbSlot <= 8.
            struct RawBindingItem {
                uint32_t set;
                uint32_t binding;
                uint32_t kind;
                uint32_t arrLen;
                uint8_t texType;
                uint8_t isWritable;
                uint8_t runtimeWritable;
                uint8_t isStorageImage;
                uint8_t isFixedArray;
                uint32_t id;
            };
            std::vector<RawBindingItem> rawItems;
            bool setUsed[8]{};

            std::unordered_set<uint32_t> writeCandidateVars;
            std::unordered_set<uint32_t> imageCandidateVars;
            for (const auto &r : res.storage_buffers) writeCandidateVars.insert(r.id);
            for (const auto &r : res.atomic_counters) writeCandidateVars.insert(r.id);
            for (const auto &r : res.storage_images) {
                writeCandidateVars.insert(r.id);
                imageCandidateVars.insert(r.id);
            }
            std::unordered_set<uint32_t> writtenVars;
            AnalyzeSpirvWrittenVariables(words, wordCount, writeCandidateVars, imageCandidateVars, writtenVars);

            auto pushItems = [&](const SPIRV_CROSS_NAMESPACE::SmallVector<SPIRV_CROSS_NAMESPACE::Resource> &list, uint32_t kind, bool checkDimBuffer) {
                for (const auto &r : list) {
                    uint32_t s = compiler.get_decoration(r.id, spv::DecorationDescriptorSet);
                    if (s >= 8u) continue;
                    setUsed[s] = true;
                    const auto &t = compiler.get_type(r.type_id);
                    uint32_t effKind = kind;
                    if (checkDimBuffer && t.image.dim == spv::DimBuffer) {
                        effKind = RBX_METAL_BIND_BUFFER_TEXTURE;
                    }
                    RawBindingItem item{};
                    item.set = s;
                    item.binding = compiler.get_decoration(r.id, spv::DecorationBinding);
                    item.kind = effKind;
                    item.arrLen = ComputeArrayLength(t);
                    item.texType = (kind == RBX_METAL_BIND_UBO || kind == RBX_METAL_BIND_SSBO || kind == RBX_METAL_BIND_SAMPLER)
                        ? RBX_METAL_TEX_2D
                        : InferMetalTextureType(t);
                    item.isStorageImage = (kind == RBX_METAL_BIND_IMAGE) ? 1u : 0u;
                    item.isWritable = (effKind == RBX_METAL_BIND_SSBO || item.isStorageImage != 0u) ? 1u : 0u;
                    item.runtimeWritable = (item.isWritable != 0u && writtenVars.count(r.id) != 0u) ? 1u : 0u;
                    item.isFixedArray = (!t.array.empty() && t.array_size_literal[0] && t.array[0] > 0u) ? 1u : 0u;
                    item.id = r.id;
                    rawItems.push_back(item);
                }
            };

            pushItems(res.uniform_buffers, RBX_METAL_BIND_UBO, false);
            pushItems(res.storage_buffers, RBX_METAL_BIND_SSBO, false);
            pushItems(res.atomic_counters, RBX_METAL_BIND_SSBO, false);
            pushItems(res.sampled_images, RBX_METAL_BIND_SAMPLED_IMAGE, true);
            pushItems(res.separate_images, RBX_METAL_BIND_TEXTURE, true);
            pushItems(res.separate_samplers, RBX_METAL_BIND_SAMPLER, false);
            pushItems(res.storage_images, RBX_METAL_BIND_IMAGE, true);

            uint32_t nextArgBufSlot = 0u;
            size_t extraSetBindingIdx[8]{
                SIZE_MAX, SIZE_MAX, SIZE_MAX, SIZE_MAX, SIZE_MAX, SIZE_MAX, SIZE_MAX, SIZE_MAX
            };
            uint32_t extraSetItemCount[8]{};
            for (uint32_t s = 0u; s < 8u; ++s) {
                if (!setUsed[s]) continue;
                setArgBufSlot[s] = nextArgBufSlot++;
                SPIRV_CROSS_NAMESPACE::MSLResourceBinding abBind{};
                abBind.stage = execModel;
                abBind.desc_set = s;
                abBind.binding = SPIRV_CROSS_NAMESPACE::kArgumentBufferBinding;
                abBind.count = 1u;
                abBind.msl_buffer = setArgBufSlot[s];
                compiler.add_msl_resource_binding(abBind);

                if (s >= 4u) {
                    rbx_metal_shader_binding_t rb{};
                    rb.set = s;
                    rb.binding = 0u;
                    rb.kind = RBX_METAL_BIND_ARG_BUFFER;
                    rb.msl_slot = setArgBufSlot[s];
                    rb.msl_secondary_slot = 0u;
                    rb.array_size = 1u;
                    extraSetBindingIdx[s] = bindings.size();
                    bindings.push_back(rb);
                }
            }

            std::sort(rawItems.begin(), rawItems.end(), [](const RawBindingItem &a, const RawBindingItem &b) {
                if (a.set != b.set) return a.set < b.set;
                if (a.binding != b.binding) return a.binding < b.binding;
                if (a.kind != b.kind) return a.kind < b.kind;
                return a.id < b.id;
            });

            uint32_t nextIdInSet[8]{};
            struct PendingDefaultItem {
                uint32_t set;
                uint32_t baseId;
                uint32_t count;
                uint8_t kind;
                uint8_t texType;
                uint8_t isWritable;
                uint8_t runtimeWritable;
            };
            std::vector<PendingDefaultItem> pendingDefaults;

            uint32_t extraFirstSampId[4]{ UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX };
            bool extraHasFixedArr[4]{};
            // Process sets 0..7 grouped by (set, binding) so MSLResourceBinding keys never collide.
            for (size_t idx = 0; idx < rawItems.size();) {
                uint32_t s = rawItems[idx].set;
                uint32_t b = rawItems[idx].binding;
                size_t end = idx + 1;
                while (end < rawItems.size() && rawItems[end].set == s && rawItems[end].binding == b) {
                    end++;
                }

                bool needBuf = false, needTex = false, needSamp = false;
                uint32_t maxBufArr = 0u, maxTexArr = 0u, maxSampArr = 0u;
                uint8_t bufWritable = 0u, texWritable = 0u;
                uint8_t bufRuntimeWritable = 0u, texRuntimeWritable = 0u;
                uint8_t firstTexType = RBX_METAL_TEX_2D;
                bool hasTexType = false;
                for (size_t j = idx; j < end; ++j) {
                    const auto &it = rawItems[j];
                    if (it.kind == RBX_METAL_BIND_UBO || it.kind == RBX_METAL_BIND_SSBO) {
                        needBuf = true;
                        maxBufArr = std::max(maxBufArr, it.arrLen);
                        if (it.isWritable) bufWritable = 1u;
                        if (it.runtimeWritable) bufRuntimeWritable = 1u;
                    } else if (it.kind == RBX_METAL_BIND_SAMPLED_IMAGE) {
                        needTex = true;
                        needSamp = true;
                        maxTexArr = std::max(maxTexArr, it.arrLen);
                        maxSampArr = std::max(maxSampArr, it.arrLen);
                        if (!hasTexType) { firstTexType = it.texType; hasTexType = true; }
                    } else if (it.kind == RBX_METAL_BIND_SAMPLER) {
                        needSamp = true;
                        maxSampArr = std::max(maxSampArr, it.arrLen);
                    } else {
                        needTex = true;
                        maxTexArr = std::max(maxTexArr, it.arrLen);
                        if (it.isWritable) texWritable = 1u;
                        if (it.runtimeWritable) texRuntimeWritable = 1u;
                        if (!hasTexType) { firstTexType = it.texType; hasTexType = true; }
                    }
                }

                if (s >= 4u) {
                    uint32_t ei = s - 4u;
                    SPIRV_CROSS_NAMESPACE::MSLResourceBinding rb{};
                    rb.stage = execModel;
                    rb.desc_set = s;
                    rb.binding = b;
                    rb.count = std::max({1u, maxBufArr, maxTexArr, maxSampArr});
                    bool grpHasImg = false;
                    bool grpHasFixed = false;
                    for (size_t j = idx; j < end; ++j) {
                        if (rawItems[j].isStorageImage != 0u) grpHasImg = true;
                        if (rawItems[j].isFixedArray) grpHasFixed = true;
                    }
                    if (needBuf) {
                        rb.msl_buffer = nextIdInSet[s];
                        nextIdInSet[s] += maxBufArr;
                    }
                    if (needTex) {
                        rb.msl_texture = nextIdInSet[s];
                        nextIdInSet[s] += maxTexArr;
                    }
                    if (needSamp) {
                        rb.msl_sampler = nextIdInSet[s];
                        if (extraFirstSampId[ei] == UINT32_MAX) {
                            extraFirstSampId[ei] = rb.msl_sampler;
                        }
                        nextIdInSet[s] += maxSampArr;
                    }
                    if (grpHasFixed) extraHasFixedArr[ei] = true;
                    compiler.add_msl_resource_binding(rb);
                    extraSetItemCount[s]++;
                    uint8_t nextKind = 0u;
                    if (grpHasImg && !needSamp) nextKind = 4u;
                    else if (needSamp && !needTex && !grpHasImg) nextKind = 2u;
                    else if ((needTex || grpHasImg) && needSamp) nextKind = 3u;
                    else if (needTex) nextKind = 1u;
                    if (extraSetKind[ei] == 0u) {
                        extraSetKind[ei] = nextKind;
                        extraSetSamplerOffset[ei] = (nextKind == 3u && grpHasFixed && extraFirstSampId[ei] != UINT32_MAX) ? extraFirstSampId[ei] : 0u;
                    } else if (extraSetKind[ei] != nextKind &&
                               ((extraSetKind[ei] == 1u && nextKind == 2u) || (extraSetKind[ei] == 2u && nextKind == 1u) ||
                                (extraSetKind[ei] != 3u && nextKind == 3u) || (extraSetKind[ei] == 3u && nextKind != 0u))) {
                        extraSetKind[ei] = 3u;
                        extraSetSamplerOffset[ei] = ((extraHasFixedArr[ei] || extraSetItemCount[s] > 1u) && extraFirstSampId[ei] != UINT32_MAX)
                            ? extraFirstSampId[ei]
                            : 0u;
                    } else if (extraSetKind[ei] == 3u && extraSetItemCount[s] > 1u && extraFirstSampId[ei] != UINT32_MAX) {
                        extraSetSamplerOffset[ei] = extraFirstSampId[ei];
                    }
                    if (extraSetBindingIdx[s] != SIZE_MAX) {
                        bindings[extraSetBindingIdx[s]].binding = extraSetKind[ei];
                        bindings[extraSetBindingIdx[s]].msl_secondary_slot = nextIdInSet[s];
                        bindings[extraSetBindingIdx[s]].array_size = std::max(1u, extraSetItemCount[s]);
                    }
                    idx = end;
                    continue;
                }

                uint32_t grpBufBase = 0u, grpTexBase = 0u, grpSampBase = 0u;
                SPIRV_CROSS_NAMESPACE::MSLResourceBinding mslRb{};
                mslRb.stage = execModel;
                mslRb.desc_set = s;
                mslRb.binding = b;
                mslRb.count = std::max({1u, maxBufArr, maxTexArr, maxSampArr});

                if (needBuf) {
                    grpBufBase = nextIdInSet[s];
                    nextIdInSet[s] += maxBufArr;
                    mslRb.msl_buffer = grpBufBase;
                    pendingDefaults.push_back({s, grpBufBase, maxBufArr, 0u, RBX_METAL_TEX_2D, bufWritable, bufRuntimeWritable});
                }
                if (needTex) {
                    grpTexBase = nextIdInSet[s];
                    nextIdInSet[s] += maxTexArr;
                    mslRb.msl_texture = grpTexBase;
                    pendingDefaults.push_back({s, grpTexBase, maxTexArr, 1u, firstTexType, texWritable, texRuntimeWritable});
                }
                if (needSamp) {
                    grpSampBase = nextIdInSet[s];
                    nextIdInSet[s] += maxSampArr;
                    mslRb.msl_sampler = grpSampBase;
                    pendingDefaults.push_back({s, grpSampBase, maxSampArr, 2u, RBX_METAL_TEX_2D, 0u, 0u});
                }

                for (size_t j = idx; j < end; ++j) {
                    const auto &it = rawItems[j];
                    bool dupKind = false;
                    for (size_t p = idx; p < j; ++p) {
                        if (rawItems[p].kind == it.kind) {
                            dupKind = true;
                            break;
                        }
                    }
                    if (dupKind) continue;

                    rbx_metal_shader_binding_t rb{};
                    rb.set = s;
                    rb.binding = b;
                    rb.kind = it.kind;
                    rb.array_size = it.arrLen;
                    if (it.kind == RBX_METAL_BIND_UBO || it.kind == RBX_METAL_BIND_SSBO) {
                        rb.msl_slot = grpBufBase;
                        // For SSBOs: 2 = runtime-writable, 1 = read-only, 0 = legacy/unknown (conservative writable).
                        rb.msl_secondary_slot = (it.kind == RBX_METAL_BIND_SSBO)
                            ? (bufRuntimeWritable ? 2u : 1u)
                            : 0u;
                    } else if (it.kind == RBX_METAL_BIND_SAMPLED_IMAGE) {
                        rb.msl_slot = grpTexBase;
                        rb.msl_secondary_slot = grpSampBase;
                    } else if (it.kind == RBX_METAL_BIND_SAMPLER) {
                        rb.msl_slot = grpSampBase;
                        rb.msl_secondary_slot = 0u;
                    } else {
                        rb.msl_slot = grpTexBase;
                        // For storage Images: 2 = runtime-writable, 1 = read-only, 0 = legacy/unknown.
                        rb.msl_secondary_slot = (it.kind == RBX_METAL_BIND_IMAGE)
                            ? (texRuntimeWritable ? 2u : 1u)
                            : 0u;
                    }
                    bindings.push_back(rb);
                }

                compiler.add_msl_resource_binding(mslRb);
                idx = end;
            }

            // Reserve kBufferSizeBufferBinding inside used sets 0..3 (specifically SSBO set 1)
            // in case OpArrayLength emits `spvBufferSizeConstants` inside spvDescriptorSetBufferS.
            for (uint32_t s = 0u; s < 4u; ++s) {
                if (!setUsed[s]) continue;
                uint32_t szId = nextIdInSet[s]++;
                candidateBufSizesId[s] = szId;
                SPIRV_CROSS_NAMESPACE::MSLResourceBinding szBind{};
                szBind.stage = execModel;
                szBind.desc_set = s;
                szBind.binding = SPIRV_CROSS_NAMESPACE::kBufferSizeBufferBinding;
                szBind.count = 1u;
                szBind.msl_buffer = szId;
                compiler.add_msl_resource_binding(szBind);
            }

            if (ctx->compileCancelEpoch.load(std::memory_order_acquire) != epochStart) {
                return RBX_METAL_ERR_CANCELLED;
            }

            mslSource = compiler.compile();
            const auto &ep = compiler.entry_point();
            entryName = !ep.name.empty()
                ? ep.name
                : compiler.get_cleansed_entry_point_name(ep.orig_name, ep.model);
            if (entryName.empty()) entryName = "main0";

            needsBufSizes = compiler.needs_buffer_size_buffer() ? 1u : 0u;
            tgX = std::max(1u, ep.workgroup_size.x);
            tgY = std::max(1u, ep.workgroup_size.y);
            tgZ = std::max(1u, ep.workgroup_size.z);

            std::vector<uint32_t> presentIdsBySet[4];
            for (uint32_t s = 0u; s < 4u; ++s) {
                if (!setUsed[s]) continue;
                presentIdsBySet[s] = ExtractPresentArgIdsForSet(mslSource, s);
                if (presentIdsBySet[s].empty() || !HasArgBufferParamForSet(mslSource, s)) {
                    setUsed[s] = false;
                    setArgBufSlot[s] = UINT32_MAX;
                    setBufferSizesArgId[s] = UINT32_MAX;
                    presentIdsBySet[s].clear();
                    continue;
                }
                if (needsBufSizes && SetStructHasBufferSizeConstants(mslSource, s)) {
                    setBufferSizesArgId[s] = candidateBufSizesId[s];
                    if (std::binary_search(presentIdsBySet[s].begin(), presentIdsBySet[s].end(), candidateBufSizesId[s])) {
                        setDefaults[s].push_back({candidateBufSizesId[s], 0u, RBX_METAL_TEX_2D, 0u});
                        setArgDescs[s].push_back({candidateBufSizesId[s], 1u, 0u, RBX_METAL_TEX_2D, 0u});
                    }
                }
            }
            for (uint32_t s = 4u; s < 8u; ++s) {
                if (setArgBufSlot[s] != UINT32_MAX && !HasArgBufferParamForSet(mslSource, s)) {
                    setArgBufSlot[s] = UINT32_MAX;
                    extraSetKind[s - 4u] = 0u;
                    extraSetSamplerOffset[s - 4u] = 0u;
                }
            }
            for (const auto &pd : pendingDefaults) {
                if (!setUsed[pd.set]) continue;
                const auto &pids = presentIdsBySet[pd.set];
                if (!std::binary_search(pids.begin(), pids.end(), pd.baseId)) {
                    continue; // Dead-stripped by SPIRV-Cross from spvDescriptorSetBufferS
                }
                setArgDescs[pd.set].push_back({pd.baseId, pd.count, pd.kind, pd.texType, pd.isWritable});
                for (uint32_t k = 0u; k < pd.count; ++k) {
                    setDefaults[pd.set].push_back({pd.baseId + k, pd.kind, pd.texType, pd.runtimeWritable});
                }
            }
            for (uint32_t s = 0u; s < 4u; ++s) {
                if (!setArgDescs[s].empty()) {
                    std::sort(setArgDescs[s].begin(), setArgDescs[s].end(), [](const auto &a, const auto &b) {
                        return a.baseId < b.baseId;
                    });
                    setArgDescs[s].erase(
                        std::unique(setArgDescs[s].begin(), setArgDescs[s].end(), [](const auto &a, const auto &b) {
                            return a.baseId == b.baseId;
                        }),
                        setArgDescs[s].end());
                }
                if (setArgDescs[s].empty()) {
                    setArgBufSlot[s] = UINT32_MAX;
                    setBufferSizesArgId[s] = UINT32_MAX;
                    setDefaults[s].clear();
                }
            }

            // Filter reflected bindings against actual [[id(N)]] members emitted in spvDescriptorSetBufferS.
            std::vector<rbx_metal_shader_binding_t> liveBindings;
            liveBindings.reserve(bindings.size());
            for (auto b : bindings) {
                if (b.set >= 4u) {
                    if (b.set < 8u && setArgBufSlot[b.set] == UINT32_MAX) {
                        continue;
                    }
                    liveBindings.push_back(b);
                    continue;
                }
                if (setArgBufSlot[b.set] == UINT32_MAX) {
                    continue;
                }
                const auto &pids = presentIdsBySet[b.set];
                if (!std::binary_search(pids.begin(), pids.end(), b.msl_slot)) {
                    continue;
                }
                if (b.kind == RBX_METAL_BIND_SAMPLED_IMAGE &&
                    !std::binary_search(pids.begin(), pids.end(), b.msl_secondary_slot)) {
                    b.kind = RBX_METAL_BIND_TEXTURE;
                    b.msl_secondary_slot = 0u;
                }
                liveBindings.push_back(b);
            }
            bindings = std::move(liveBindings);

            firstVbSlot = std::min(nextArgBufSlot + static_cast<uint32_t>(res.push_constant_buffers.size()), 28u);
        }
    } catch (const std::exception &e) {
        CopyErrorMsg(out_error_buf, err_cap, e.what());
        return RBX_METAL_ERR_SHADER_COMPILE;
    } catch (...) {
        CopyErrorMsg(out_error_buf, err_cap, "Unknown SPIRV-Cross translation failure");
        return RBX_METAL_ERR_SHADER_COMPILE;
    }

    if (ctx->compileCancelEpoch.load(std::memory_order_acquire) != epochStart) {
        return RBX_METAL_ERR_CANCELLED;
    }

    @autoreleasepool {
        NSString *nsSource = [[NSString alloc] initWithBytes:mslSource.data()
                                                      length:mslSource.size()
                                                    encoding:NSUTF8StringEncoding];
        NSString *nsEntry = [NSString stringWithUTF8String:entryName.c_str()];
        if (!nsSource || !nsEntry) {
            CopyErrorMsg(out_error_buf, err_cap, "UTF-8 MSL string construction failed");
            return RBX_METAL_ERR_SHADER_COMPILE;
        }

        MTLCompileOptions *opts = [[MTLCompileOptions alloc] init];
        if (@available(iOS 18.0, macOS 15.0, *)) {
            opts.languageVersion = MTLLanguageVersion3_2;
            if ([opts respondsToSelector:@selector(setMathMode:)]) {
                opts.mathMode = desc->precise_math ? MTLMathModeSafe : MTLMathModeRelaxed;
            }
        }

        NSError *err = nil;
        id<MTLLibrary> library = nil;
        NSException *libEx = nil;
        {
            ActiveCompileGuard compileGuard(ctx->asyncState);
            // Compile MSL using 1 dedicated per-worker MTL4Compiler (never shared across threads)
            // so worker threads compile in parallel with zero internal dispatch-queue serialization,
            // with clean fallback to [MTLDevice newLibraryWithSource:options:error:].
#if RBX_HAS_METAL4_SDK
            if (@available(iOS 26.0, macOS 26.0, *)) {
                if (ctx->hasMetal4Compiler) {
                    auto slot = GetOrCreateWorkerCompilerSlot(ctx, mtlDev);
                    if (slot) {
                        std::lock_guard<std::mutex> libLk(slot->libMutex);
                        id<MTL4Compiler> libComp4 = (id<MTL4Compiler>)slot->libCompiler;
                        if (libComp4) {
                            MTL4LibraryDescriptor *ldesc = [[MTL4LibraryDescriptor alloc] init];
                            ldesc.source = nsSource;
                            ldesc.options = opts;
                            @try {
                                library = [libComp4 newLibraryWithDescriptor:ldesc error:&err];
                            } @catch (NSException *ex) {
                                libEx = ex;
                                library = nil;
                            }
                        }
                    }
                }
            }
#endif
            if (!library) {
                err = nil;
                libEx = nil;
                @try {
                    library = [mtlDev newLibraryWithSource:nsSource options:opts error:&err];
                } @catch (NSException *ex) {
                    libEx = ex;
                    library = nil;
                }
            }
        }
        nsSource = nil;
        uint64_t mslHashVal = loadedFromStageDiskCache
            ? cachedMslHash
            : HashBytesFnv1a(mslSource.data(), mslSource.size());
        uint8_t hasDualSrc = loadedFromStageDiskCache
            ? cachedDualSrc
            : ((desc->stage == RBX_METAL_STAGE_FRAGMENT &&
                mslSource.find("index(1)") != std::string::npos) ? 1u : 0u);
        if (library && !loadedFromStageDiskCache && stageDiskCache) {
            StageBlobPayload savePayload;
            savePayload.mslSource = mslSource;
            savePayload.entryName = entryName;
            savePayload.bindings = bindings;
            for (uint32_t s = 0u; s < 8u; ++s) savePayload.setArgBufSlot[s] = setArgBufSlot[s];
            for (uint32_t s = 0u; s < 4u; ++s) {
                savePayload.setBufferSizesArgId[s] = setBufferSizesArgId[s];
                savePayload.extraSetKind[s] = extraSetKind[s];
                savePayload.extraSetSamplerOffset[s] = extraSetSamplerOffset[s];
                savePayload.setDefaults[s] = setDefaults[s];
                savePayload.setArgDescs[s] = setArgDescs[s];
            }
            savePayload.firstVbSlot = firstVbSlot;
            savePayload.tgSizeX = tgX;
            savePayload.tgSizeY = tgY;
            savePayload.tgSizeZ = tgZ;
            savePayload.needsBufferSizes = needsBufSizes;
            savePayload.hasDualSourceOutput = hasDualSrc;
            savePayload.mslHash = mslHashVal;
            QueueStageDiskCacheWrite(stageDiskCache, cacheHash, cacheHashLo, desc->spirv_byte_length, compileFlags, savePayload);
        }
        mslSource.clear();
        mslSource.shrink_to_fit();
        if (!library) {
            const char *msg = err
                ? [[err localizedDescription] UTF8String]
                : (libEx ? [[libEx reason] UTF8String] : "newLibraryWithSource failed");
            CopyErrorMsg(out_error_buf, err_cap, msg);
            return RBX_METAL_ERR_SHADER_COMPILE;
        }

        if (ctx->compileCancelEpoch.load(std::memory_order_acquire) != epochStart) {
            return RBX_METAL_ERR_CANCELLED;
        }

        id<MTLFunction> fn = nil;
        NSException *fnEx = nil;
        @try {
            fn = [library newFunctionWithName:nsEntry];
        } @catch (NSException *ex) {
            fnEx = ex;
            fn = nil;
        }
        if (!fn) {
            const char *msg = fnEx ? [[fnEx reason] UTF8String] : "MTLFunction entry point not found";
            CopyErrorMsg(out_error_buf, err_cap, msg);
            return RBX_METAL_ERR_SHADER_COMPILE;
        }

        std::array<id<MTLArgumentEncoder>, 4> encs{ nil, nil, nil, nil };
        uint64_t encLens[4]{ 0, 0, 0, 0 };
        uint64_t encAligns[4]{ 256, 256, 256, 256 };
        if (!desc->allow_discrete_sets_0_to_3) {
            BuildArgEncodersForDevice(mtlDev, setArgBufSlot, setArgDescs, encs, encLens, encAligns);
        }

        std::vector<uint8_t> defaultBytes[4];
        uint16_t defaultDummyMask[4]{};
        std::vector<uint32_t> slotByteOffset[4];
        bool directArgWriteOk[4]{ false, false, false, false };
        if (!desc->allow_discrete_sets_0_to_3) {
            BuildDefaultTemplates(
                ctx,
                tplEnv,
                encs.data(),
                encLens,
                setBufferSizesArgId,
                setDefaults,
                defaultBytes,
                defaultDummyMask,
                slotByteOffset,
                directArgWriteOk);
        }

        std::lock_guard<std::mutex> lock(ctx->mutex);
        if (!ctx->device || (ctx->asyncState && ctx->asyncState->destroyed.load(std::memory_order_acquire))) {
            return RBX_METAL_ERR_NO_DEVICE;
        }
        if (ctx->compileCancelEpoch.load(std::memory_order_acquire) != epochStart) {
            return RBX_METAL_ERR_CANCELLED;
        }
        auto raceIt = ctx->liveShaderIndex.find(cacheHash);
        if (raceIt != ctx->liveShaderIndex.end()) {
            for (uint64_t sh : raceIt->second) {
                auto sit = ctx->shaders.find(sh);
                if (sit != ctx->shaders.end()) {
                    const auto &existing = sit->second;
                    if (existing.spirvHashHi == cacheHash &&
                        existing.spirvHashLo == cacheHashLo &&
                        existing.spirvSize == desc->spirv_byte_length &&
                        existing.compileFlags == compileFlags &&
                        existing.library && existing.function) {
                        rbx_metal::ShaderRecord dupRec = existing;
                        uint64_t handle = ctx->shaders.insert(std::move(dupRec));
                        IndexLiveShaderLocked(ctx, handle, cacheHash);
                        *out_shader = handle;
                        return RBX_METAL_OK;
                    }
                }
            }
        }

        rbx_metal::ShaderRecord rec;
        rec.library = library;
        rec.function = fn;
        rec.stage = desc->stage;
        rec.firstVbSlot = firstVbSlot;
        rec.tgSizeX = tgX;
        rec.tgSizeY = tgY;
        rec.tgSizeZ = tgZ;
        rec.needsBufferSizes = needsBufSizes;
        rec.preciseMath = desc->precise_math;
        rec.hasDualSourceOutput = hasDualSrc;
        rec.mslHash = mslHashVal;
        rec.entryName = entryName;
        rec.bindings = bindings;
        for (uint32_t s = 0u; s < 8u; ++s) rec.setArgBufSlot[s] = setArgBufSlot[s];
        rec.usedSetsMask = rbx_metal::ComputeShaderUsedSetsMask(rec);
        std::vector<uint8_t> slotKind[4];
        std::vector<uint8_t> slotTexType[4];
        std::vector<uint8_t> slotWritable[4];
        for (uint32_t s = 0u; s < 4u; ++s) {
            uint32_t maxArgId = 0u;
            for (const auto &sd : setDefaults[s]) {
                maxArgId = std::max(maxArgId, sd.argId + 1u);
            }
            if (maxArgId > 0u) {
                slotKind[s].assign(maxArgId, 0xFFu);
                slotTexType[s].assign(maxArgId, RBX_METAL_TEX_2D);
                slotWritable[s].assign(maxArgId, 0u);
                for (const auto &sd : setDefaults[s]) {
                    slotKind[s][sd.argId] = sd.kind;
                    slotTexType[s][sd.argId] = sd.texType;
                    slotWritable[s][sd.argId] |= sd.isWritable;
                }
            }
            rec.extraSetKind[s] = extraSetKind[s];
            rec.extraSetSamplerOffset[s] = extraSetSamplerOffset[s];
            rec.setBufferSizesArgId[s] = setBufferSizesArgId[s];
            rec.setArgEncoders[s] = encs[s];
            rec.setArgEncodedLength[s] = encLens[s];
            rec.setArgAlignment[s] = encAligns[s];
            rec.setDefaults[s] = setDefaults[s];
            rec.setArgDescs[s] = setArgDescs[s];
            rec.setSlotKind[s] = slotKind[s];
            rec.setSlotTexType[s] = slotTexType[s];
            rec.setSlotWritable[s] = slotWritable[s];
            rec.setDefaultBytes[s] = defaultBytes[s];
            rec.setDefaultDummyBitmask[s] = defaultDummyMask[s];
            rec.setSlotByteOffset[s] = slotByteOffset[s];
            rec.setDirectArgWriteOk[s] = directArgWriteOk[s];
        }
        rec.readsTextures = rbx_metal::ComputeShaderReadsTextures(rec);
        for (uint32_t s = 0u; s < 4u; ++s) {
            rec.setArgDescs[s].clear();
            rec.setArgDescs[s].shrink_to_fit();
        }
        rec.spirvHashHi = cacheHash;
        rec.spirvHashLo = cacheHashLo;
        rec.spirvSize = desc->spirv_byte_length;
        rec.compileFlags = compileFlags;

        // Victim cache policy: live shaders are already indexed in liveShaderIndex;
        // promote only destroyed shaders into compiledShaderCache inside rbx_metal_shader_destroy.
        uint64_t handle = ctx->shaders.insert(std::move(rec));
        IndexLiveShaderLocked(ctx, handle, cacheHash);
        ctx->shadersCompiled.fetch_add(1u, std::memory_order_relaxed);
        *out_shader = handle;
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_shader_get_bindings(
    rbx_metal_device_t device,
    rbx_metal_shader_t shader,
    rbx_metal_shader_binding_t *out_bindings,
    uint32_t max_bindings,
    uint32_t *out_count,
    uint32_t *out_first_vb_slot,
    uint8_t *out_needs_buffer_sizes) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    std::lock_guard<std::mutex> lock(ctx->mutex);
    auto it = ctx->shaders.find(shader);
    if (it == ctx->shaders.end()) return RBX_METAL_ERR_INVALID_ARG;
    const auto &rec = it->second;
    uint32_t total = static_cast<uint32_t>(rec.bindings.size());
    if (out_count) *out_count = total;
    if (out_first_vb_slot) *out_first_vb_slot = rec.firstVbSlot;
    if (out_needs_buffer_sizes) *out_needs_buffer_sizes = rec.needsBufferSizes;
    if (out_bindings && max_bindings > 0) {
        uint32_t copyN = std::min(total, max_bindings);
        std::memcpy(out_bindings, rec.bindings.data(), copyN * sizeof(rbx_metal_shader_binding_t));
    }
    return RBX_METAL_OK;
}

void rbx_metal_shader_destroy(rbx_metal_device_t device, rbx_metal_shader_t shader) {
    if (shader == 0) return;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return;
    // Declare evictedCacheEntry before ctx->mutex so released Obj-C objects drop outside the lock.
    rbx_metal::CompiledShaderCacheEntry evictedCacheEntry;
    (void)evictedCacheEntry;
    std::lock_guard<std::mutex> lock(ctx->mutex);
    auto it = ctx->shaders.find(shader);
    if (it == ctx->shaders.end()) return;
    uint64_t hashHi = it->second.spirvHashHi;
    UnindexLiveShaderLocked(ctx, shader, hashHi);
    auto &rec = it->second;
    if (rec.library && rec.function && hashHi != 0ull) {
        auto dupIt = ctx->compiledShaderCache.find(hashHi);
        if (dupIt != ctx->compiledShaderCache.end()) {
            for (auto &existing : dupIt->second) {
                if (existing.spirvHashHi == rec.spirvHashHi &&
                    existing.spirvHashLo == rec.spirvHashLo &&
                    existing.spirvSize == rec.spirvSize &&
                    existing.compileFlags == rec.compileFlags) {
                    existing.lastUseTick = ++ctx->shaderCacheUseCounter;
                    ctx->shaders.erase(it);
                    return;
                }
            }
        }
        size_t totalCachedShaders = 0u;
        for (const auto &[ck, cvec] : ctx->compiledShaderCache) {
            (void)ck;
            totalCachedShaders += cvec.size();
        }
        if (totalCachedShaders >= rbx_metal::kMaxCompiledShaderCache) {
            uint64_t lruKey = 0ull;
            size_t lruIdx = SIZE_MAX;
            uint64_t bestTick = UINT64_MAX;
            for (const auto &[ck, cvec] : ctx->compiledShaderCache) {
                for (size_t i = 0; i < cvec.size(); ++i) {
                    if (cvec[i].lastUseTick < bestTick) {
                        bestTick = cvec[i].lastUseTick;
                        lruKey = ck;
                        lruIdx = i;
                    }
                }
            }
            if (lruIdx != SIZE_MAX) {
                auto evIt = ctx->compiledShaderCache.find(lruKey);
                if (evIt != ctx->compiledShaderCache.end() && lruIdx < evIt->second.size()) {
                    evictedCacheEntry = std::move(evIt->second[lruIdx]);
                    evIt->second.erase(evIt->second.begin() + static_cast<ptrdiff_t>(lruIdx));
                    if (evIt->second.empty()) {
                        ctx->compiledShaderCache.erase(evIt);
                    }
                    totalCachedShaders--;
                }
            }
        }
        if (totalCachedShaders < rbx_metal::kMaxCompiledShaderCache) {
            rbx_metal::CompiledShaderCacheEntry ce;
            ce.library = std::move(rec.library);
            ce.function = std::move(rec.function);
            ce.stage = rec.stage;
            ce.firstVbSlot = rec.firstVbSlot;
            ce.tgSizeX = rec.tgSizeX;
            ce.tgSizeY = rec.tgSizeY;
            ce.tgSizeZ = rec.tgSizeZ;
            ce.needsBufferSizes = rec.needsBufferSizes;
            ce.preciseMath = rec.preciseMath;
            ce.hasDualSourceOutput = rec.hasDualSourceOutput;
            ce.mslHash = rec.mslHash;
            ce.entryName = std::move(rec.entryName);
            ce.bindings = std::move(rec.bindings);
            for (uint32_t s = 0u; s < 8u; ++s) ce.setArgBufSlot[s] = rec.setArgBufSlot[s];
            for (uint32_t s = 0u; s < 4u; ++s) {
                ce.extraSetKind[s] = rec.extraSetKind[s];
                ce.extraSetSamplerOffset[s] = rec.extraSetSamplerOffset[s];
                ce.setBufferSizesArgId[s] = rec.setBufferSizesArgId[s];
                ce.setArgEncoders[s] = std::move(rec.setArgEncoders[s]);
                ce.setArgEncodedLength[s] = rec.setArgEncodedLength[s];
                ce.setArgAlignment[s] = rec.setArgAlignment[s];
                ce.setDefaults[s] = std::move(rec.setDefaults[s]);
                ce.setSlotKind[s] = std::move(rec.setSlotKind[s]);
                ce.setSlotTexType[s] = std::move(rec.setSlotTexType[s]);
                ce.setSlotWritable[s] = std::move(rec.setSlotWritable[s]);
                ce.setDefaultBytes[s] = std::move(rec.setDefaultBytes[s]);
                ce.setDefaultDummyBitmask[s] = rec.setDefaultDummyBitmask[s];
                ce.setSlotByteOffset[s] = std::move(rec.setSlotByteOffset[s]);
                ce.setDirectArgWriteOk[s] = rec.setDirectArgWriteOk[s];
            }
            ce.spirvHashHi = rec.spirvHashHi;
            ce.spirvHashLo = rec.spirvHashLo;
            ce.spirvSize = rec.spirvSize;
            ce.compileFlags = rec.compileFlags;
            ce.lastUseTick = ++ctx->shaderCacheUseCounter;
            ctx->knownShaderFlagSizeKeys.insert(
                (static_cast<uint64_t>(ce.compileFlags) << 32) | static_cast<uint64_t>(ce.spirvSize));
            ctx->compiledShaderCache[hashHi].push_back(std::move(ce));
        }
    }
    ctx->shaders.erase(it);
}

rbx_metal_status_t rbx_metal_render_pipeline_create(
    rbx_metal_device_t device,
    const rbx_metal_render_pipeline_desc_t *desc,
    rbx_metal_pipeline_t *out_pipeline,
    char *out_error_buf,
    int32_t err_cap) {
    CopyErrorMsg(out_error_buf, err_cap, "");
    if (!desc || !out_pipeline || desc->vertex_shader == 0) {
        return RBX_METAL_ERR_INVALID_ARG;
    }
    *out_pipeline = 0;

    std::shared_ptr<rbx_metal::DeviceContext> ctxSp = rbx_metal::AcquireDevice(device);
    rbx_metal::DeviceContext *ctx = ctxSp.get();
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    uint32_t epochStart = ctx->compileCancelEpoch.load(std::memory_order_acquire);
    id<MTLDevice> mtlDev = nil;
    id<MTLLibrary> vsLib = nil;
    id<MTLLibrary> fsLib = nil;
    std::string vsEntryName = "main0";
    std::string fsEntryName = "main0";
    id<MTLFunction> vsFn = nil;
    id<MTLFunction> fsFn = nil;
    id<MTLBinaryArchive> writeArchive = nil;
    std::vector<id<MTLBinaryArchive>> readArchives;
    std::vector<id> readArchives4;
    id targetArchive4 = nil;
    bool archive4KeysExhaustive = false;
    std::shared_ptr<std::mutex> archiveMutex;
    std::shared_ptr<std::atomic<uint32_t>> archivedCount;
    std::shared_ptr<std::atomic<uint32_t>> pendingArchiveAdds;
    std::shared_ptr<std::atomic<bool>> serializingFlag;
    dispatch_queue_t archiveWriteQueue = nil;
    bool useM4Pipelines = false;
    bool knownInArchive4 = false;
    uint64_t m4ArchiveKey = 0ull;
    uint32_t vsFirstVbSlot = 16u;
    uint32_t vsSetArgBufSlot[8]{ UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX };
    uint32_t fsSetArgBufSlot[8]{ UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX };
    bool vsNeedsBufSizes = false;
    bool vsHasSetBufSizes = false;
    bool fsNeedsBufSizes = false;
    bool fsHasSetBufSizes = false;
    bool fsHasDualSource = false;
    bool skipRedundantArchiveProbe = false;
    uint64_t psoHash = 0;
    rbx_metal_render_pipeline_desc_t canonDesc = *desc;

    {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto vit = ctx->shaders.find(desc->vertex_shader);
        if (vit == ctx->shaders.end()) return RBX_METAL_ERR_INVALID_ARG;
        vsLib = vit->second.library;
        vsEntryName = vit->second.entryName;
        vsFn = vit->second.function;
        vsFirstVbSlot = vit->second.firstVbSlot;
        vsNeedsBufSizes = (vit->second.needsBufferSizes != 0u);
        for (uint32_t s = 0u; s < 8u; ++s) {
            vsSetArgBufSlot[s] = vit->second.setArgBufSlot[s];
            if (s < 4u && vit->second.setBufferSizesArgId[s] != UINT32_MAX) {
                vsHasSetBufSizes = true;
            }
        }
        const rbx_metal::ShaderRecord *fsRec = nullptr;
        if (desc->fragment_shader != 0) {
            auto fit = ctx->shaders.find(desc->fragment_shader);
            if (fit == ctx->shaders.end()) return RBX_METAL_ERR_INVALID_ARG;
            fsRec = &fit->second;
            fsLib = fsRec->library;
            fsEntryName = fsRec->entryName;
            fsFn = fsRec->function;
            fsNeedsBufSizes = (fsRec->needsBufferSizes != 0u);
            fsHasDualSource = (fsRec->hasDualSourceOutput != 0u);
            for (uint32_t s = 0u; s < 8u; ++s) {
                fsSetArgBufSlot[s] = fsRec->setArgBufSlot[s];
                if (s < 4u && fsRec->setBufferSizesArgId[s] != UINT32_MAX) {
                    fsHasSetBufSizes = true;
                }
            }
        }
        useM4Pipelines = ctx->useMetal4Commands && ctx->hasMetal4Compiler;
        mtlDev = ctx->device;
        canonDesc = CanonicalizeRenderPipelineDesc(*desc, mtlDev, fsHasDualSource);
#if RBX_HAS_METAL4_SDK
        uint64_t m4LegacyKey = 0ull;
        if (useM4Pipelines) {
            m4ArchiveKey = ComputeMetal4RenderArchiveKey(canonDesc, vit->second, fsRec);
            m4LegacyKey = ComputeMetal4RenderArchiveKey(*desc, vit->second, fsRec);
        }
#endif
        if (desc->binary_archive != 0) {
            auto ait = ctx->archives.find(desc->binary_archive);
            if (ait != ctx->archives.end()) {
                writeArchive = ait->second.writeArchive ? ait->second.writeArchive : ait->second.archive;
                readArchives = ait->second.readArchives;
#if RBX_HAS_METAL4_SDK
                archive4KeysExhaustive = (!ait->second.archivedPsoShards.empty() &&
                                          ait->second.archivedPsoShards.size() < kMaxMetal4ArchiveKeys);
                if (useM4Pipelines && (m4ArchiveKey != 0ull || m4LegacyKey != 0ull) && !ait->second.readArchives4.empty()) {
                    auto kit = (m4ArchiveKey != 0ull)
                        ? ait->second.archivedPsoShards.find(m4ArchiveKey)
                        : ait->second.archivedPsoShards.end();
                    if (kit == ait->second.archivedPsoShards.end() &&
                        m4LegacyKey != 0ull && m4LegacyKey != m4ArchiveKey) {
                        kit = ait->second.archivedPsoShards.find(m4LegacyKey);
                        if (kit != ait->second.archivedPsoShards.end() &&
                            m4ArchiveKey != 0ull &&
                            ait->second.archivedPsoShards.size() < kMaxMetal4ArchiveKeys) {
                            ait->second.archivedPsoShards[m4ArchiveKey] = kit->second;
                        }
                    }
                    if (kit != ait->second.archivedPsoShards.end()) {
                        const uint32_t hintShard = kit->second;
                        if (hintShard != kMetal4UnknownShardId) {
                            for (const auto &entry : ait->second.readArchives4) {
                                if (entry.shardId == hintShard && entry.archive) {
                                    targetArchive4 = entry.archive;
                                    break;
                                }
                            }
                            knownInArchive4 = (targetArchive4 != nil);
                        } else {
                            knownInArchive4 = true;
                        }
                    }
                }
                if (targetArchive4 == nil && (knownInArchive4 || !archive4KeysExhaustive)) {
                    readArchives4.reserve(ait->second.readArchives4.size());
                    for (const auto &entry : ait->second.readArchives4) {
                        if (entry.archive) readArchives4.push_back(entry.archive);
                    }
                    if (knownInArchive4 && readArchives4.empty()) {
                        knownInArchive4 = false;
                    }
                }
#else
                (void)archive4KeysExhaustive;
                (void)targetArchive4;
#endif
                archiveMutex = ait->second.archiveMutex;
                archivedCount = ait->second.archivedCount;
                pendingArchiveAdds = ait->second.pendingArchiveAdds;
                serializingFlag = ait->second.serializing;
                archiveWriteQueue = ait->second.writeQueue;
            }
        }
        const MTLPixelFormat reqDepthFmt =
            (canonDesc.depth_format != RBX_METAL_FMT_INVALID && rbx_metal::HasDepthAspect(canonDesc.depth_format))
                ? rbx_metal::ToMetalPixelFormat(canonDesc.depth_format)
                : MTLPixelFormatInvalid;
        const MTLPixelFormat reqStencilFmt =
            (canonDesc.stencil_format != RBX_METAL_FMT_INVALID && rbx_metal::HasStencilAspect(canonDesc.stencil_format))
                ? rbx_metal::ToMetalPixelFormat(canonDesc.stencil_format)
                : MTLPixelFormatInvalid;
        psoHash = ComputeRenderPsoHash(canonDesc, vit->second, fsRec, /*depthStencilAgnostic=*/useM4Pipelines);
        auto sit = ctx->sharedRenderPsos.find(psoHash);
        if (sit != ctx->sharedRenderPsos.end() && sit->second.pso &&
            (sit->second.depthStencilAgnostic != 0u ||
             (sit->second.depthFormat == reqDepthFmt && sit->second.stencilFormat == reqStencilFmt))) {
            sit->second.refCount++;
            const auto &cs = sit->second;
            rbx_metal::PipelineRecord rec;
            rec.renderPso = cs.pso;
            rec.psoKeyHash = psoHash;
            rec.isCompute = 0;
            rec.sharedKey = 1;
            for (uint32_t i = 0u; i < 8u; ++i) rec.colorFormats[i] = cs.colorFormats[i];
            rec.depthFormat = cs.depthFormat;
            rec.stencilFormat = cs.stencilFormat;
            rec.sampleCount = cs.sampleCount;
            rec.depthStencilAgnostic = cs.depthStencilAgnostic;
            rec.requiredVertexBufMask = cs.requiredVertexBufMask;
            rec.requiredFragmentBufMask = cs.requiredFragmentBufMask;
            std::memcpy(rec.vbLayouts, cs.vbLayouts, sizeof(rec.vbLayouts));
            rec.vsReadsTextures = vit->second.readsTextures;
            uint64_t handle = ctx->pipelines.insert(std::move(rec));
            ctx->pipelinesShared.fetch_add(1u, std::memory_order_relaxed);
            *out_pipeline = handle;
            return RBX_METAL_OK;
        }
        if (!desc->archive_only_fast_lookup && !ctx->archiveMissedPsoHashes.empty()) {
            skipRedundantArchiveProbe = (ctx->archiveMissedPsoHashes.erase(psoHash) > 0u);
        }
    }

    if (!mtlDev || !vsFn) return RBX_METAL_ERR_INVALID_ARG;
    desc = &canonDesc;

    if (ctx->compileCancelEpoch.load(std::memory_order_acquire) != epochStart) {
        return RBX_METAL_ERR_CANCELLED;
    }

    InFlightPsoGuard psoFlightGuard;
    if (!desc->archive_only_fast_lookup && psoHash != 0ull) {
        while (true) {
            std::shared_ptr<rbx_metal::InFlightCompileWait> waitTarget;
            {
                std::lock_guard<std::mutex> flk(ctx->inFlightPsoMutex);
                auto fit = ctx->inFlightPsos.find(psoHash);
                if (fit != ctx->inFlightPsos.end()) {
                    waitTarget = fit->second;
                } else {
                    auto mine = std::make_shared<rbx_metal::InFlightCompileWait>();
                    ctx->inFlightPsos.emplace(psoHash, mine);
                    psoFlightGuard.ctx = ctx;
                    psoFlightGuard.key = psoHash;
                    psoFlightGuard.waiter = std::move(mine);
                    psoFlightGuard.active = true;
                    break;
                }
            }
            {
                std::unique_lock<std::mutex> wl(waitTarget->m);
                while (!waitTarget->done) {
                    waitTarget->cv.wait_for(wl, std::chrono::milliseconds(20));
                    if (ctx->compileCancelEpoch.load(std::memory_order_acquire) != epochStart) {
                        return RBX_METAL_ERR_CANCELLED;
                    }
                    if (ctx->asyncState && ctx->asyncState->destroyed.load(std::memory_order_acquire)) {
                        return RBX_METAL_ERR_NO_DEVICE;
                    }
                }
            }
            {
                std::lock_guard<std::mutex> lock(ctx->mutex);
                auto sit = ctx->sharedRenderPsos.find(psoHash);
                const MTLPixelFormat waitReqDepthFmt =
                    (desc->depth_format != RBX_METAL_FMT_INVALID && rbx_metal::HasDepthAspect(desc->depth_format))
                        ? rbx_metal::ToMetalPixelFormat(desc->depth_format)
                        : MTLPixelFormatInvalid;
                const MTLPixelFormat waitReqStencilFmt =
                    (desc->stencil_format != RBX_METAL_FMT_INVALID && rbx_metal::HasStencilAspect(desc->stencil_format))
                        ? rbx_metal::ToMetalPixelFormat(desc->stencil_format)
                        : MTLPixelFormatInvalid;
                if (sit != ctx->sharedRenderPsos.end() && sit->second.pso &&
                    (sit->second.depthStencilAgnostic != 0u ||
                     (sit->second.depthFormat == waitReqDepthFmt && sit->second.stencilFormat == waitReqStencilFmt))) {
                    sit->second.refCount++;
                    const auto &cs = sit->second;
                    rbx_metal::PipelineRecord rec;
                    rec.renderPso = cs.pso;
                    rec.psoKeyHash = psoHash;
                    rec.isCompute = 0;
                    rec.sharedKey = 1;
                    for (uint32_t i = 0u; i < 8u; ++i) rec.colorFormats[i] = cs.colorFormats[i];
                    rec.depthFormat = cs.depthFormat;
                    rec.stencilFormat = cs.stencilFormat;
                    rec.sampleCount = cs.sampleCount;
                    rec.depthStencilAgnostic = cs.depthStencilAgnostic;
                    rec.requiredVertexBufMask = cs.requiredVertexBufMask;
                    rec.requiredFragmentBufMask = cs.requiredFragmentBufMask;
                    std::memcpy(rec.vbLayouts, cs.vbLayouts, sizeof(rec.vbLayouts));
                    auto vitH = ctx->shaders.find(desc->vertex_shader);
                    rec.vsReadsTextures = (vitH != ctx->shaders.end()) ? vitH->second.readsTextures : true;
                    uint64_t handle = ctx->pipelines.insert(std::move(rec));
                    ctx->pipelinesShared.fetch_add(1u, std::memory_order_relaxed);
                    *out_pipeline = handle;
                    return RBX_METAL_OK;
                }
            }
        }
    }

    @autoreleasepool {
        MTLRenderPipelineDescriptor *rp = [[MTLRenderPipelineDescriptor alloc] init];
        rp.vertexFunction = vsFn;
        rp.fragmentFunction = desc->rasterization_enabled ? fsFn : nil;
        rp.rasterizationEnabled = desc->rasterization_enabled ? YES : NO;
        uint32_t colorCount = std::min(desc->color_count, 8u);
        NSUInteger sampleCount = std::max(1u, desc->sample_count);
#if !TARGET_OS_OSX
        if (sampleCount > 1u) {
            for (uint32_t i = 0u; i < colorCount; ++i) {
                if (desc->color_formats[i] != RBX_METAL_FMT_INVALID &&
                    rbx_metal::Is32BitPerChannelFormat(desc->color_formats[i])) {
                    sampleCount = 1u;
                    break;
                }
            }
        }
#endif
        if (sampleCount > 1u && ![mtlDev supportsTextureSampleCount:sampleCount]) {
            if (sampleCount > 4u && [mtlDev supportsTextureSampleCount:4u]) sampleCount = 4u;
            else if (sampleCount > 2u && [mtlDev supportsTextureSampleCount:2u]) sampleCount = 2u;
            else sampleCount = 1u;
        }
        rp.rasterSampleCount = sampleCount;
        rp.alphaToCoverageEnabled = desc->alpha_to_coverage ? YES : NO;
        rp.alphaToOneEnabled = desc->alpha_to_one ? YES : NO;
        rp.inputPrimitiveTopology = ToMetalTopologyClass(desc->topology_class);

        uint32_t activeColors = 0u;
        for (uint32_t i = 0u; i < colorCount; ++i) {
            uint32_t rawCf = desc->color_formats[i];
            if (rawCf == RBX_METAL_FMT_INVALID ||
                rbx_metal::IsCompressedPixelFormat(rawCf) ||
                rbx_metal::IsDepthOrStencilPixelFormat(rawCf)) {
                continue;
            }
            if (rbx_metal::ToMetalPixelFormat(rawCf) != MTLPixelFormatInvalid) {
                activeColors++;
            }
        }
        bool allowDualSrc = (desc->rasterization_enabled != 0u) && fsHasDualSource && activeColors <= 1u;
        auto sanitizeBlendFactor = [allowDualSrc](uint8_t f) -> MTLBlendFactor {
            if (!allowDualSrc) {
                if (f == 15u) f = 2u;
                else if (f == 16u) f = 3u;
                else if (f == 17u) f = 4u;
                else if (f == 18u) f = 5u;
            }
            return ToMetalBlendFactor(f);
        };

        MTLPixelFormat psoColorFormats[8]{};
        for (uint32_t i = 0; i < colorCount; ++i) {
            uint32_t rawCf = desc->color_formats[i];
            if (rbx_metal::IsCompressedPixelFormat(rawCf) || rbx_metal::IsDepthOrStencilPixelFormat(rawCf)) {
                continue;
            }
            MTLPixelFormat cf = rbx_metal::ToMetalPixelFormat(rawCf);
            if (cf == MTLPixelFormatInvalid) continue;
            MTLRenderPipelineColorAttachmentDescriptor *ca = rp.colorAttachments[i];
            ca.pixelFormat = cf;
            psoColorFormats[i] = cf;
            const auto &b = desc->blends[i];
            ca.writeMask = ToMetalColorMask(b.write_mask);
            bool allowBlend = !rbx_metal::IsIntegerPixelFormat(rawCf) &&
                              rawCf != RBX_METAL_FMT_RGB9E5_FLOAT;
#if !TARGET_OS_OSX
            if (rawCf == RBX_METAL_FMT_R32_FLOAT ||
                rawCf == RBX_METAL_FMT_RG32_FLOAT ||
                rawCf == RBX_METAL_FMT_RGBA32_FLOAT) {
                allowBlend = false;
            }
#endif
            ca.blendingEnabled = (b.enable && allowBlend) ? YES : NO;
            if (ca.blendingEnabled) {
                ca.rgbBlendOperation = ToMetalBlendOp(b.rgb_op);
                ca.alphaBlendOperation = ToMetalBlendOp(b.alpha_op);
                ca.sourceRGBBlendFactor = sanitizeBlendFactor(b.src_rgb);
                ca.destinationRGBBlendFactor = sanitizeBlendFactor(b.dst_rgb);
                ca.sourceAlphaBlendFactor = sanitizeBlendFactor(b.src_alpha);
                ca.destinationAlphaBlendFactor = sanitizeBlendFactor(b.dst_alpha);
            }
        }

        MTLPixelFormat psoDepthFormat = MTLPixelFormatInvalid;
        if (desc->depth_format != RBX_METAL_FMT_INVALID && rbx_metal::HasDepthAspect(desc->depth_format)) {
            MTLPixelFormat df = rbx_metal::ToMetalPixelFormat(desc->depth_format);
            if (df != MTLPixelFormatInvalid) {
                rp.depthAttachmentPixelFormat = df;
                psoDepthFormat = df;
            }
        }
        MTLPixelFormat psoStencilFormat = MTLPixelFormatInvalid;
        if (desc->stencil_format != RBX_METAL_FMT_INVALID && rbx_metal::HasStencilAspect(desc->stencil_format)) {
            MTLPixelFormat sf = rbx_metal::ToMetalPixelFormat(desc->stencil_format);
            if (sf != MTLPixelFormatInvalid) {
                rp.stencilAttachmentPixelFormat = sf;
                psoStencilFormat = sf;
            }
        }

        MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
        uint32_t attribCount = std::min(desc->attrib_count, 32u);
        uint32_t vbCount = std::min(desc->vb_layout_count, 32u);

        bool usedVertBufSlots[31]{};
        for (uint32_t s = 0u; s < 8u; ++s) {
            if (vsSetArgBufSlot[s] <= 30u) usedVertBufSlots[vsSetArgBufSlot[s]] = true;
        }
        if (rbx_metal::kBufferSizeSlot <= 30u) usedVertBufSlots[rbx_metal::kBufferSizeSlot] = true;
        for (uint32_t i = 0u; i < attribCount; ++i) {
            if (desc->attribs[i].buffer_slot < 31u) usedVertBufSlots[desc->attribs[i].buffer_slot] = true;
        }
        for (uint32_t i = 0u; i < vbCount; ++i) {
            if (desc->vb_layouts[i].slot < 31u) usedVertBufSlots[desc->vb_layouts[i].slot] = true;
        }

        uint32_t minSlotStride[31]{};
        bool attribWritten[31]{};
        bool slotHasAttrib[31]{};
        bool layoutWritten[31]{};
        for (uint32_t i = 0; i < attribCount; ++i) {
            const auto &a = desc->attribs[i];
            if (a.location >= 31u || a.buffer_slot >= 31u) continue;
            uint32_t effOffset = std::min(a.offset, 32752u);
            MTLVertexAttributeDescriptor *ad = vd.attributes[a.location];
            ad.format = ToMetalVertexFormat(a.vertex_format);
            ad.offset = effOffset;
            ad.bufferIndex = a.buffer_slot;
            attribWritten[a.location] = true;
            slotHasAttrib[a.buffer_slot] = true;
            uint32_t need = effOffset + VertexFormatByteSize(a.vertex_format);
            uint32_t alignedNeed = (need + 3u) & ~3u;
            minSlotStride[a.buffer_slot] = std::max(minSlotStride[a.buffer_slot], alignedNeed);
        }

        uint32_t zeroFallbackSlot = std::min(vsFirstVbSlot, 28u);
        bool foundFallbackSlot = false;
        for (int32_t cand = 28; cand >= 0; --cand) {
            if (!usedVertBufSlots[cand]) {
                zeroFallbackSlot = static_cast<uint32_t>(cand);
                foundFallbackSlot = true;
                break;
            }
        }
        if (!foundFallbackSlot) {
            for (int32_t cand = 30; cand >= 29; --cand) {
                if (!usedVertBufSlots[cand]) {
                    zeroFallbackSlot = static_cast<uint32_t>(cand);
                    break;
                }
            }
        }
        for (MTLVertexAttribute *va in [vsFn vertexAttributes]) {
            if (!va.active) continue;
            NSUInteger loc = va.attributeIndex;
            if (loc >= 31u || attribWritten[loc]) continue;
            MTLVertexFormat fallbackFmt = MTLVertexFormatFloat4;
            switch (va.attributeType) {
                case MTLDataTypeInt:
                case MTLDataTypeInt2:
                case MTLDataTypeInt3:
                case MTLDataTypeInt4:    fallbackFmt = MTLVertexFormatInt4; break;
                case MTLDataTypeUInt:
                case MTLDataTypeUInt2:
                case MTLDataTypeUInt3:
                case MTLDataTypeUInt4:   fallbackFmt = MTLVertexFormatUInt4; break;
                case MTLDataTypeShort:
                case MTLDataTypeShort2:
                case MTLDataTypeShort3:
                case MTLDataTypeShort4:  fallbackFmt = MTLVertexFormatShort4; break;
                case MTLDataTypeUShort:
                case MTLDataTypeUShort2:
                case MTLDataTypeUShort3:
                case MTLDataTypeUShort4: fallbackFmt = MTLVertexFormatUShort4; break;
                case MTLDataTypeChar:
                case MTLDataTypeChar2:
                case MTLDataTypeChar3:
                case MTLDataTypeChar4:   fallbackFmt = MTLVertexFormatChar4; break;
                case MTLDataTypeUChar:
                case MTLDataTypeUChar2:
                case MTLDataTypeUChar3:
                case MTLDataTypeUChar4:  fallbackFmt = MTLVertexFormatUChar4; break;
                case MTLDataTypeHalf:
                case MTLDataTypeHalf2:
                case MTLDataTypeHalf3:
                case MTLDataTypeHalf4:   fallbackFmt = MTLVertexFormatHalf4; break;
                default:                 fallbackFmt = MTLVertexFormatFloat4; break;
            }
            MTLVertexAttributeDescriptor *ad = vd.attributes[loc];
            ad.format = fallbackFmt;
            ad.offset = 0u;
            ad.bufferIndex = zeroFallbackSlot;
            attribWritten[loc] = true;
            slotHasAttrib[zeroFallbackSlot] = true;
            minSlotStride[zeroFallbackSlot] = std::max(minSlotStride[zeroFallbackSlot], 16u);
        }

        bool supportsUnalignedStride = [mtlDev supportsFamily:MTLGPUFamilyApple4];
        rbx_metal::RenderPipelineVbLayoutInfo vbLayoutInfo[31]{};
        for (uint32_t i = 0; i < vbCount; ++i) {
            const auto &l = desc->vb_layouts[i];
            if (l.slot >= 31u) continue;
            layoutWritten[l.slot] = true;
            MTLVertexBufferLayoutDescriptor *ld = vd.layouts[l.slot];
            uint32_t minReq = std::max(16u, minSlotStride[l.slot]);
            if (l.stride == 0u || l.step_function == 2u) {
                uint32_t effStride = (std::max(l.stride, minReq) + 3u) & ~3u;
                ld.stride = std::min(effStride, 32768u);
                ld.stepFunction = MTLVertexStepFunctionConstant;
                ld.stepRate = 0;
                vbLayoutInfo[l.slot] = rbx_metal::RenderPipelineVbLayoutInfo{
                    static_cast<uint32_t>(ld.stride), minReq, 0u, 2u, 1u};
            } else {
                uint32_t rawStride = supportsUnalignedStride ? l.stride : ((l.stride + 3u) & ~3u);
                uint32_t effStride = std::min(rawStride, 32768u);
                if (effStride == 0u) effStride = supportsUnalignedStride ? 1u : 4u;
                ld.stride = effStride;
                if (l.step_function == 1u) {
                    ld.stepFunction = MTLVertexStepFunctionPerInstance;
                    ld.stepRate = std::max(1u, l.step_rate);
                    vbLayoutInfo[l.slot] = rbx_metal::RenderPipelineVbLayoutInfo{
                        effStride, minReq, static_cast<uint32_t>(ld.stepRate), 1u, 1u};
                } else {
                    ld.stepFunction = MTLVertexStepFunctionPerVertex;
                    ld.stepRate = 1u;
                    vbLayoutInfo[l.slot] = rbx_metal::RenderPipelineVbLayoutInfo{
                        effStride, minReq, 1u, 0u, 1u};
                }
            }
        }
        for (uint32_t s = 0u; s < 31u; ++s) {
            if (slotHasAttrib[s] && !layoutWritten[s]) {
                layoutWritten[s] = true;
                MTLVertexBufferLayoutDescriptor *ld = vd.layouts[s];
                uint32_t minReq = std::max(16u, minSlotStride[s]);
                uint32_t effStride = std::min((minReq + 3u) & ~3u, 32768u);
                ld.stride = effStride;
                ld.stepFunction = MTLVertexStepFunctionConstant;
                ld.stepRate = 0u;
                vbLayoutInfo[s] = rbx_metal::RenderPipelineVbLayoutInfo{
                    effStride, minReq, 0u, 2u, 1u};
            }
        }
        rp.vertexDescriptor = vd;

        uint32_t reqVertMask = 0u;
        for (uint32_t s = 0u; s < 8u; ++s) {
            if (vsSetArgBufSlot[s] <= 30u) reqVertMask |= (1u << vsSetArgBufSlot[s]);
        }
        for (uint32_t s = 0u; s < 31u; ++s) {
            if (layoutWritten[s]) reqVertMask |= (1u << s);
        }
        if (vsNeedsBufSizes && !vsHasSetBufSizes) {
            reqVertMask |= (1u << rbx_metal::kBufferSizeSlot);
        }

        uint32_t reqFragMask = 0u;
        if (desc->rasterization_enabled && fsFn) {
            for (uint32_t s = 0u; s < 8u; ++s) {
                if (fsSetArgBufSlot[s] <= 30u) reqFragMask |= (1u << fsSetArgBufSlot[s]);
            }
            if (fsNeedsBufSizes && !fsHasSetBufSizes) {
                reqFragMask |= (1u << rbx_metal::kBufferSizeSlot);
            }
        }

        id<MTLRenderPipelineState> pso = nil;
        NSError *err = nil;
        bool handledByMetal4 = false;
        (void)knownInArchive4;
        (void)m4ArchiveKey;

#if RBX_HAS_METAL4_SDK
        if (useM4Pipelines && vsLib && (!desc->rasterization_enabled || !fsFn || fsLib)) {
            if (@available(iOS 26.0, macOS 26.0, *)) {
                MTL4RenderPipelineDescriptor *rp4 = [[MTL4RenderPipelineDescriptor alloc] init];
                MTL4LibraryFunctionDescriptor *vsDesc4 = [[MTL4LibraryFunctionDescriptor alloc] init];
                vsDesc4.library = vsLib;
                vsDesc4.name = [NSString stringWithUTF8String:vsEntryName.c_str()];
                rp4.vertexFunctionDescriptor = vsDesc4;
                if (desc->rasterization_enabled && fsLib) {
                    MTL4LibraryFunctionDescriptor *fsDesc4 = [[MTL4LibraryFunctionDescriptor alloc] init];
                    fsDesc4.library = fsLib;
                    fsDesc4.name = [NSString stringWithUTF8String:fsEntryName.c_str()];
                    rp4.fragmentFunctionDescriptor = fsDesc4;
                } else {
                    rp4.fragmentFunctionDescriptor = nil;
                }
                rp4.rasterizationEnabled = desc->rasterization_enabled ? YES : NO;
                rp4.rasterSampleCount = sampleCount;
                rp4.alphaToCoverageState = desc->alpha_to_coverage
                    ? MTL4AlphaToCoverageStateEnabled
                    : MTL4AlphaToCoverageStateDisabled;
                rp4.alphaToOneState = desc->alpha_to_one
                    ? MTL4AlphaToOneStateEnabled
                    : MTL4AlphaToOneStateDisabled;
                rp4.inputPrimitiveTopology = ToMetalTopologyClass(desc->topology_class);
                rp4.vertexDescriptor = vd;

                for (uint32_t i = 0; i < colorCount; ++i) {
                    MTLPixelFormat cf = psoColorFormats[i];
                    if (cf == MTLPixelFormatInvalid) continue;
                    uint32_t rawCf = desc->color_formats[i];
                    MTL4RenderPipelineColorAttachmentDescriptor *ca4 = rp4.colorAttachments[i];
                    ca4.pixelFormat = cf;
                    const auto &b = desc->blends[i];
                    ca4.writeMask = ToMetalColorMask(b.write_mask);
                    bool allowBlend = !rbx_metal::IsIntegerPixelFormat(rawCf) &&
                                      rawCf != RBX_METAL_FMT_RGB9E5_FLOAT;
#if !TARGET_OS_OSX
                    if (rawCf == RBX_METAL_FMT_R32_FLOAT ||
                        rawCf == RBX_METAL_FMT_RG32_FLOAT ||
                        rawCf == RBX_METAL_FMT_RGBA32_FLOAT) {
                        allowBlend = false;
                    }
#endif
                    bool blendOn = (b.enable && allowBlend);
                    ca4.blendingState = blendOn ? MTL4BlendStateEnabled : MTL4BlendStateDisabled;
                    if (blendOn) {
                        ca4.rgbBlendOperation = ToMetalBlendOp(b.rgb_op);
                        ca4.alphaBlendOperation = ToMetalBlendOp(b.alpha_op);
                        ca4.sourceRGBBlendFactor = sanitizeBlendFactor(b.src_rgb);
                        ca4.destinationRGBBlendFactor = sanitizeBlendFactor(b.dst_rgb);
                        ca4.sourceAlphaBlendFactor = sanitizeBlendFactor(b.src_alpha);
                        ca4.destinationAlphaBlendFactor = sanitizeBlendFactor(b.dst_alpha);
                    }
                }

                // Use Apple's official Metal 4 lookupArchives path via MTL4CompilerTaskOptions
                // instead of direct [MTL4Archive newRenderPipelineStateWithDescriptor:error:]
                // (which misses stage binaries and can abort on AGXMetalG17P).
                // When the v2 shard index identifies the exact owning shard, pass ONLY that 1
                // MTL4Archive instead of scanning all 50-60 shards; on cold misses with an active
                // key index, omit lookupArchives completely so cold compiles skip O(shards) scans.
                NSMutableArray<id<MTL4Archive>> *archList4 = nil;
                if (targetArchive4 != nil) {
                    archList4 = [NSMutableArray arrayWithObject:(id<MTL4Archive>)targetArchive4];
                } else if (!readArchives4.empty()) {
                    archList4 = [NSMutableArray arrayWithCapacity:readArchives4.size()];
                    for (id aObj : readArchives4) {
                        if (aObj) [archList4 addObject:(id<MTL4Archive>)aObj];
                    }
                }
                MTL4CompilerTaskOptions *topts4 = nil;
                if (archList4 && archList4.count > 0) {
                    topts4 = [[MTL4CompilerTaskOptions alloc] init];
                    topts4.lookupArchives = archList4;
                }

                auto evictStaleArchiveKey4 = [&]() {
                    if (desc->binary_archive == 0 || m4ArchiveKey == 0ull) return;
                    std::lock_guard<std::mutex> lk(ctx->mutex);
                    auto ait = ctx->archives.find(desc->binary_archive);
                    if (ait != ctx->archives.end()) {
                        ait->second.archivedPsoShards.erase(m4ArchiveKey);
                        ctx->archiveKeysLoaded = static_cast<uint32_t>(ait->second.archivedPsoShards.size());
                    }
                };

                if (desc->archive_only_fast_lookup) {
                    bool attemptedFastLookup4 = false;
                    int64_t fastLookupUs = 0;
                    if (knownInArchive4 && topts4 != nil &&
                        !ctx->m4FastLookupDisabled.load(std::memory_order_acquire)) {
                        auto slot = GetOrCreateWorkerCompilerSlot(ctx, mtlDev);
                        if (slot) {
                            bool needEvictArchiveKey4 = false;
                            {
                                std::lock_guard<std::mutex> libLk(slot->libMutex);
                                id<MTL4Compiler> libComp4 = (id<MTL4Compiler>)slot->libCompiler;
                                if (libComp4) {
                                    attemptedFastLookup4 = true;
                                    err = nil;
                                    auto t0 = std::chrono::steady_clock::now();
                                    @try {
                                        pso = [libComp4 newRenderPipelineStateWithDescriptor:rp4
                                                                         compilerTaskOptions:topts4
                                                                                       error:&err];
                                    } @catch (NSException *) {
                                        pso = nil;
                                    }
                                    fastLookupUs = std::chrono::duration_cast<std::chrono::microseconds>(
                                        std::chrono::steady_clock::now() - t0).count();
                                    if (pso && fastLookupUs < 150000) {
                                        ctx->m4FastLookupConsecutiveSlow.store(0u, std::memory_order_relaxed);
                                    } else {
                                        if (!pso || fastLookupUs >= 150000) {
                                            needEvictArchiveKey4 = true;
                                        }
                                        if (fastLookupUs >= 180000) {
                                            uint32_t slowStreak =
                                                ctx->m4FastLookupConsecutiveSlow.fetch_add(1u, std::memory_order_acq_rel) + 1u;
                                            if (slowStreak >= 32u) {
                                                ctx->m4FastLookupDisabled.store(true, std::memory_order_release);
                                                NSLog(@"[RewindBoxMetalRHI] Disabled synchronous Metal 4 archive_only_fast_lookup after %u consecutive slow misses (last=%lld us)",
                                                      slowStreak,
                                                      static_cast<long long>(fastLookupUs));
                                            }
                                        }
                                    }
                                }
                            }
                            // Evict outside slot->libMutex to preserve ctx->mutex -> slot mutex lock order.
                            if (needEvictArchiveKey4) {
                                evictStaleArchiveKey4();
                            }
                        }
                    }
                    if (pso) {
                        if (fastLookupUs < 150000) {
                            ctx->binaryArchiveHits.fetch_add(1u, std::memory_order_relaxed);
                            ctx->renderArchiveHits.fetch_add(1u, std::memory_order_relaxed);
                        } else {
                            ctx->binaryArchiveMisses.fetch_add(1u, std::memory_order_relaxed);
                            ctx->renderArchiveMisses.fetch_add(1u, std::memory_order_relaxed);
                        }
                        handledByMetal4 = true;
                    } else {
                        if (attemptedFastLookup4 && knownInArchive4) {
                            evictStaleArchiveKey4();
                        }
                        if (attemptedFastLookup4 || !knownInArchive4) {
                            bool firstMissForHash = true;
                            if (psoHash != 0ull) {
                                std::lock_guard<std::mutex> missLk(ctx->mutex);
                                if (ctx->archiveMissedPsoHashes.size() < 4096u) {
                                    firstMissForHash = ctx->archiveMissedPsoHashes.insert(psoHash).second;
                                } else {
                                    firstMissForHash = (ctx->archiveMissedPsoHashes.find(psoHash) == ctx->archiveMissedPsoHashes.end());
                                }
                            }
                            if (firstMissForHash) {
                                ctx->binaryArchiveMisses.fetch_add(1u, std::memory_order_relaxed);
                                ctx->renderArchiveMisses.fetch_add(1u, std::memory_order_relaxed);
                            }
                        }
                        return RBX_METAL_ERR_PIPELINE;
                    }
                } else {
                    auto slot = GetOrCreateWorkerCompilerSlot(ctx, mtlDev);
                    NSString *m4CompileEx = nil;
                    int64_t compileElapsedUs = 0;
                    if (slot) {
                        if (knownInArchive4 && topts4 != nil) {
                            // Fast warm hit via serializer-free compiler + lookupArchives (zero capture lock / zero dup).
                            bool needEvictArchiveKey4 = false;
                            {
                                std::lock_guard<std::mutex> libLk(slot->libMutex);
                                id<MTL4Compiler> libComp4 = (id<MTL4Compiler>)slot->libCompiler;
                                if (libComp4) {
                                    err = nil;
                                    auto t0 = std::chrono::steady_clock::now();
                                    @try {
                                        pso = [libComp4 newRenderPipelineStateWithDescriptor:rp4
                                                                         compilerTaskOptions:topts4
                                                                                       error:&err];
                                    } @catch (NSException *ex) {
                                        m4CompileEx = ex.reason ?: ex.name;
                                        pso = nil;
                                    }
                                    compileElapsedUs = std::chrono::duration_cast<std::chrono::microseconds>(
                                        std::chrono::steady_clock::now() - t0).count();
                                }
                                if (pso) {
                                    // A genuine single-shard Metal 4 binary hit takes <2-15 ms; >=40 ms
                                    // indicates a stale shard hint that ran cold AGX codegen and must be
                                    // evicted so future compiles re-capture into a live serializer shard.
                                    const int64_t staleMissThresholdUs = (targetArchive4 != nil) ? 40000 : 150000;
                                    if (compileElapsedUs < staleMissThresholdUs) {
                                        ctx->binaryArchiveHits.fetch_add(1u, std::memory_order_relaxed);
                                        ctx->renderArchiveHits.fetch_add(1u, std::memory_order_relaxed);
                                    } else {
                                        needEvictArchiveKey4 = true;
                                        if (!skipRedundantArchiveProbe) {
                                            ctx->binaryArchiveMisses.fetch_add(1u, std::memory_order_relaxed);
                                            ctx->renderArchiveMisses.fetch_add(1u, std::memory_order_relaxed);
                                        }
                                    }
                                } else {
                                    needEvictArchiveKey4 = true;
                                }
                            }
                            if (needEvictArchiveKey4) {
                                evictStaleArchiveKey4();
                            }
                        } else {
                            // Cold PSO: capture into a 2-slot shared Metal 4 serializer pool so both
                            // DemandCompile workers persist cold PSOs in parallel (zero silent dropped captures).
                            ActiveCompileGuard compileGuard(ctx->asyncState);
                            std::unique_lock<std::mutex> capLk;
                            std::shared_ptr<rbx_metal::Metal4WorkerCompilerSlot> capSlot;
                            bool capturedOnShared = false;
                            for (size_t si = 0u; si < ctx->sharedM4CaptureSlots.size() && !capLk.owns_lock(); ++si) {
                                auto cand = GetOrCreateSharedCaptureSlot(ctx, mtlDev, si);
                                if (!cand) continue;
                                std::unique_lock<std::mutex> tryLk(cand->captureMutex, std::try_to_lock);
                                if (tryLk.owns_lock()) {
                                    capSlot = std::move(cand);
                                    capLk = std::move(tryLk);
                                }
                            }
                            if (capSlot && capLk.owns_lock()) {
                                {
                                    id<MTL4Compiler> capComp4 = (id<MTL4Compiler>)EnsureWorkerCaptureCompilerLocked(capSlot.get(), mtlDev);
                                    if (capComp4) {
                                        capturedOnShared = true;
                                        err = nil;
                                        auto t0 = std::chrono::steady_clock::now();
                                        @try {
                                            pso = [capComp4 newRenderPipelineStateWithDescriptor:rp4
                                                                             compilerTaskOptions:topts4
                                                                                           error:&err];
                                        } @catch (NSException *ex) {
                                            m4CompileEx = ex.reason ?: ex.name;
                                            pso = nil;
                                        }
                                        compileElapsedUs = std::chrono::duration_cast<std::chrono::microseconds>(
                                            std::chrono::steady_clock::now() - t0).count();
                                        if (pso && desc->binary_archive != 0 && capSlot->serializer) {
                                            capSlot->harvestedCount.fetch_add(1u, std::memory_order_relaxed);
                                            if (m4ArchiveKey != 0ull) {
                                                capSlot->capturedPsoHashes.push_back(m4ArchiveKey);
                                            }
                                            if (archivedCount) {
                                                archivedCount->fetch_add(1u, std::memory_order_relaxed);
                                            }
                                        }
                                    }
                                    capLk.unlock();
                                }
                            }
                            if (!capturedOnShared) {
                                std::lock_guard<std::mutex> libLk(slot->libMutex);
                                id<MTL4Compiler> twinComp4 = (id<MTL4Compiler>)slot->libCompiler;
                                if (twinComp4) {
                                    err = nil;
                                    auto t0 = std::chrono::steady_clock::now();
                                    @try {
                                        pso = [twinComp4 newRenderPipelineStateWithDescriptor:rp4
                                                                          compilerTaskOptions:topts4
                                                                                        error:&err];
                                    } @catch (NSException *ex) {
                                        m4CompileEx = ex.reason ?: ex.name;
                                        pso = nil;
                                    }
                                    compileElapsedUs = std::chrono::duration_cast<std::chrono::microseconds>(
                                        std::chrono::steady_clock::now() - t0).count();
                                }
                            }
                            if (pso) {
                                if (topts4 != nil && compileElapsedUs < 2500) {
                                    ctx->binaryArchiveHits.fetch_add(1u, std::memory_order_relaxed);
                                    ctx->renderArchiveHits.fetch_add(1u, std::memory_order_relaxed);
                                } else if (desc->binary_archive != 0 && !skipRedundantArchiveProbe) {
                                    ctx->binaryArchiveMisses.fetch_add(1u, std::memory_order_relaxed);
                                    ctx->renderArchiveMisses.fetch_add(1u, std::memory_order_relaxed);
                                }
                            }
                        }
                    }

                    if (pso) {
                        handledByMetal4 = true;
                    } else {
                        ctx->m4PipelineCompileFallbacks.fetch_add(1u, std::memory_order_relaxed);
                        uint32_t logIdx = ctx->m4RenderCompileErrLogged.fetch_add(1u, std::memory_order_relaxed);
                        if (logIdx < 8u) {
                            NSLog(@"[RewindBoxMetalRHI] M4 render compile fallback #%u (colors=%u depth=%u raster=%u fs=%u domain=%@ code=%ld err=%@ ex=%@)",
                                  logIdx + 1u,
                                  colorCount,
                                  desc->depth_format,
                                  desc->rasterization_enabled,
                                  fsLib ? 1u : 0u,
                                  err ? err.domain : @"none",
                                  err ? static_cast<long>(err.code) : 0L,
                                  err ? err.localizedDescription : @"nil",
                                  m4CompileEx ?: @"none");
                        }
                    }
                }
            }
        }
#endif

        if (!handledByMetal4) {
            NSMutableArray<id<MTLBinaryArchive>> *nsReadArchives = nil;
            if (!readArchives.empty()) {
                nsReadArchives = [NSMutableArray arrayWithCapacity:readArchives.size()];
                for (id<MTLBinaryArchive> a : readArchives) {
                    if (a) [nsReadArchives addObject:a];
                }
                if (nsReadArchives.count > 0) {
                    rp.binaryArchives = nsReadArchives;
                }
            }

            if (desc->archive_only_fast_lookup) {
                if (nsReadArchives.count > 0) {
                    MTLPipelineOption opt = MTLPipelineOptionFailOnBinaryArchiveMiss;
                    @try {
                        pso = [mtlDev newRenderPipelineStateWithDescriptor:rp options:opt reflection:nil error:&err];
                    } @catch (NSException *) {
                        pso = nil;
                    }
                }
                if (pso) {
                    ctx->binaryArchiveHits.fetch_add(1u, std::memory_order_relaxed);
                    ctx->renderArchiveHits.fetch_add(1u, std::memory_order_relaxed);
                } else {
                    ctx->binaryArchiveMisses.fetch_add(1u, std::memory_order_relaxed);
                    ctx->renderArchiveMisses.fetch_add(1u, std::memory_order_relaxed);
                    {
                        std::lock_guard<std::mutex> missLk(ctx->mutex);
                        if (ctx->archiveMissedPsoHashes.size() < 4096u) {
                            ctx->archiveMissedPsoHashes.insert(psoHash);
                        }
                    }
                    return RBX_METAL_ERR_PIPELINE;
                }
            } else {
                bool loadedFromArchive = false;
                if (nsReadArchives.count > 0 && !skipRedundantArchiveProbe) {
                    @try {
                        pso = [mtlDev newRenderPipelineStateWithDescriptor:rp
                                                                   options:MTLPipelineOptionFailOnBinaryArchiveMiss
                                                                reflection:nil
                                                                     error:&err];
                    } @catch (NSException *) {
                        pso = nil;
                    }
                    if (pso) {
                        loadedFromArchive = true;
                        ctx->binaryArchiveHits.fetch_add(1u, std::memory_order_relaxed);
                        ctx->renderArchiveHits.fetch_add(1u, std::memory_order_relaxed);
                    } else {
                        ctx->binaryArchiveMisses.fetch_add(1u, std::memory_order_relaxed);
                        ctx->renderArchiveMisses.fetch_add(1u, std::memory_order_relaxed);
                    }
                } else if (!useM4Pipelines && desc->binary_archive != 0 && !skipRedundantArchiveProbe) {
                    ctx->binaryArchiveMisses.fetch_add(1u, std::memory_order_relaxed);
                    ctx->renderArchiveMisses.fetch_add(1u, std::memory_order_relaxed);
                }
                NSException *psoEx = nil;
                if (!pso) {
                    ActiveCompileGuard compileGuard(ctx->asyncState);
                    rp.binaryArchives = nil;
                    err = nil;
                    @try {
                        pso = [mtlDev newRenderPipelineStateWithDescriptor:rp error:&err];
                    } @catch (NSException *ex) {
                        psoEx = ex;
                        pso = nil;
                    }
                }
                if (!pso) {
                    const char *msg = err
                        ? [[err localizedDescription] UTF8String]
                        : (psoEx ? [[psoEx reason] UTF8String] : "newRenderPipelineState failed");
                    CopyErrorMsg(out_error_buf, err_cap, msg);
                    return RBX_METAL_ERR_PIPELINE;
                }
                constexpr uint32_t kMaxPendingArchiveAdds = 32u;
                if (!loadedFromArchive && writeArchive && archiveMutex &&
                    (!ctx->asyncState ||
                     (!ctx->asyncState->memoryWarningActive.load(std::memory_order_acquire) &&
                      !ctx->asyncState->backgrounded.load(std::memory_order_acquire) &&
                      !ctx->asyncState->destroyed.load(std::memory_order_acquire))) &&
                    (!archivedCount || archivedCount->load(std::memory_order_relaxed) < 12288u) &&
                    (!pendingArchiveAdds || pendingArchiveAdds->load(std::memory_order_relaxed) < kMaxPendingArchiveAdds)) {
                    MTLRenderPipelineDescriptor *archRp = [rp copy];
                    archRp.binaryArchives = nil;
                    std::shared_ptr<rbx_metal::AsyncDeviceState> st = ctx->asyncState;
                    if (pendingArchiveAdds) {
                        pendingArchiveAdds->fetch_add(1u, std::memory_order_acq_rel);
                    }
                    void (^enqueueAdd)(void) = ^{
                        PendingArchiveAddGuard pendingGuard(pendingArchiveAdds);
                        if (!WaitForActiveCompilesToQuiet(st, serializingFlag)) {
                            return;
                        }
                        std::lock_guard<std::mutex> archLk(*archiveMutex);
                        NSError *addErr = nil;
                        @try {
                            if ([writeArchive addRenderPipelineFunctionsWithDescriptor:archRp error:&addErr] && archivedCount) {
                                archivedCount->fetch_add(1u, std::memory_order_relaxed);
                            }
                        } @catch (NSException *) {
                        }
                    };
                    if (archiveWriteQueue) {
                        dispatch_async(archiveWriteQueue, enqueueAdd);
                    } else {
                        enqueueAdd();
                    }
                }
            }
        }

        std::lock_guard<std::mutex> lock(ctx->mutex);
        if (!ctx->device || (ctx->asyncState && ctx->asyncState->destroyed.load(std::memory_order_acquire))) {
            return RBX_METAL_ERR_NO_DEVICE;
        }
        auto &sharedEntry = ctx->sharedRenderPsos[psoHash];
        const bool compiledDepthStencilAgnostic = handledByMetal4;
        bool useSharedEntry = false;
        if (!sharedEntry.pso) {
            sharedEntry.pso = pso;
            for (uint32_t i = 0u; i < 8u; ++i) sharedEntry.colorFormats[i] = psoColorFormats[i];
            sharedEntry.depthFormat = psoDepthFormat;
            sharedEntry.stencilFormat = psoStencilFormat;
            sharedEntry.sampleCount = static_cast<uint32_t>(sampleCount);
            sharedEntry.depthStencilAgnostic = compiledDepthStencilAgnostic ? 1u : 0u;
            sharedEntry.requiredVertexBufMask = reqVertMask;
            sharedEntry.requiredFragmentBufMask = reqFragMask;
            std::memcpy(sharedEntry.vbLayouts, vbLayoutInfo, sizeof(sharedEntry.vbLayouts));
            useSharedEntry = true;
        } else if (sharedEntry.depthStencilAgnostic != 0u ||
                   (sharedEntry.depthFormat == psoDepthFormat &&
                    sharedEntry.stencilFormat == psoStencilFormat)) {
            pso = sharedEntry.pso;
            useSharedEntry = true;
        }
        if (useSharedEntry) {
            sharedEntry.refCount++;
        }

        rbx_metal::PipelineRecord rec;
        rec.renderPso = pso;
        rec.psoKeyHash = psoHash;
        rec.isCompute = 0;
        rec.sharedKey = useSharedEntry ? 1 : 0;
        if (useSharedEntry) {
            for (uint32_t i = 0u; i < 8u; ++i) rec.colorFormats[i] = sharedEntry.colorFormats[i];
            rec.depthFormat = sharedEntry.depthFormat;
            rec.stencilFormat = sharedEntry.stencilFormat;
            rec.sampleCount = sharedEntry.sampleCount;
            rec.depthStencilAgnostic = sharedEntry.depthStencilAgnostic;
            rec.requiredVertexBufMask = sharedEntry.requiredVertexBufMask;
            rec.requiredFragmentBufMask = sharedEntry.requiredFragmentBufMask;
            std::memcpy(rec.vbLayouts, sharedEntry.vbLayouts, sizeof(rec.vbLayouts));
        } else {
            for (uint32_t i = 0u; i < 8u; ++i) rec.colorFormats[i] = psoColorFormats[i];
            rec.depthFormat = psoDepthFormat;
            rec.stencilFormat = psoStencilFormat;
            rec.sampleCount = static_cast<uint32_t>(sampleCount);
            rec.depthStencilAgnostic = compiledDepthStencilAgnostic ? 1u : 0u;
            rec.requiredVertexBufMask = reqVertMask;
            rec.requiredFragmentBufMask = reqFragMask;
            std::memcpy(rec.vbLayouts, vbLayoutInfo, sizeof(rec.vbLayouts));
        }
        auto vit2 = ctx->shaders.find(desc->vertex_shader);
        rec.vsReadsTextures = (vit2 != ctx->shaders.end()) ? vit2->second.readsTextures : true;
        uint64_t handle = ctx->pipelines.insert(std::move(rec));
        ctx->pipelinesCompiled.fetch_add(1u, std::memory_order_relaxed);
        *out_pipeline = handle;
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_compute_pipeline_create(
    rbx_metal_device_t device,
    rbx_metal_shader_t compute_shader,
    rbx_metal_archive_t archive_handle,
    rbx_metal_pipeline_t *out_pipeline,
    char *out_error_buf,
    int32_t err_cap) {
    CopyErrorMsg(out_error_buf, err_cap, "");
    if (!out_pipeline || compute_shader == 0) return RBX_METAL_ERR_INVALID_ARG;
    *out_pipeline = 0;

    std::shared_ptr<rbx_metal::DeviceContext> ctxSp = rbx_metal::AcquireDevice(device);
    rbx_metal::DeviceContext *ctx = ctxSp.get();
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    uint32_t epochStart = ctx->compileCancelEpoch.load(std::memory_order_acquire);
    id<MTLDevice> mtlDev = nil;
    id<MTLLibrary> csLib = nil;
    std::string csEntryName = "main0";
    id<MTLFunction> csFn = nil;
    id<MTLBinaryArchive> writeArchive = nil;
    std::vector<id<MTLBinaryArchive>> readArchives;
    std::vector<id> readArchives4;
    id targetArchive4 = nil;
    std::shared_ptr<std::mutex> archiveMutex;
    std::shared_ptr<std::atomic<uint32_t>> archivedCount;
    std::shared_ptr<std::atomic<uint32_t>> pendingArchiveAdds;
    std::shared_ptr<std::atomic<bool>> serializingFlag;
    dispatch_queue_t archiveWriteQueue = nil;
    bool useM4Pipelines = false;
    bool knownInArchive4 = false;
    uint64_t csMslHash = 0ull;
    uint8_t csPreciseMath = 0u;
    uint32_t tgX = 1u, tgY = 1u, tgZ = 1u;
    uint32_t reqCompMask = 0u;
    {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto sit = ctx->shaders.find(compute_shader);
        if (sit == ctx->shaders.end() || !sit->second.function) return RBX_METAL_ERR_INVALID_ARG;
        csLib = sit->second.library;
        csEntryName = sit->second.entryName;
        csFn = sit->second.function;
        csMslHash = sit->second.mslHash;
        csPreciseMath = sit->second.preciseMath;
        tgX = sit->second.tgSizeX;
        tgY = sit->second.tgSizeY;
        tgZ = sit->second.tgSizeZ;
        bool hasSetBufSizes = false;
        for (uint32_t s = 0u; s < 8u; ++s) {
            if (sit->second.setArgBufSlot[s] <= 30u) {
                reqCompMask |= (1u << sit->second.setArgBufSlot[s]);
            }
            if (s < 4u && sit->second.setBufferSizesArgId[s] != UINT32_MAX) {
                hasSetBufSizes = true;
            }
        }
        if (sit->second.needsBufferSizes && !hasSetBufSizes) {
            reqCompMask |= (1u << rbx_metal::kBufferSizeSlot);
        }
        useM4Pipelines = ctx->useMetal4Commands && ctx->hasMetal4Compiler;
        if (archive_handle != 0) {
            auto ait = ctx->archives.find(archive_handle);
            if (ait != ctx->archives.end()) {
                writeArchive = ait->second.writeArchive ? ait->second.writeArchive : ait->second.archive;
                readArchives = ait->second.readArchives;
                archiveMutex = ait->second.archiveMutex;
                archivedCount = ait->second.archivedCount;
                pendingArchiveAdds = ait->second.pendingArchiveAdds;
                serializingFlag = ait->second.serializing;
                archiveWriteQueue = ait->second.writeQueue;
            }
        }
        mtlDev = ctx->device;
    }

    if (ctx->compileCancelEpoch.load(std::memory_order_acquire) != epochStart) {
        return RBX_METAL_ERR_CANCELLED;
    }

    uint64_t tgTotalInit = static_cast<uint64_t>(std::max(1u, tgX)) *
                           static_cast<uint64_t>(std::max(1u, tgY)) *
                           static_cast<uint64_t>(std::max(1u, tgZ));
    NSUInteger maxDevThreadsInit = std::max<NSUInteger>(1u, [mtlDev maxThreadsPerThreadgroup].width);
    NSUInteger maxTgThreadsInit = std::min<NSUInteger>(static_cast<NSUInteger>(tgTotalInit), maxDevThreadsInit);
    uint64_t computePsoHash = 0ull;
#if RBX_HAS_METAL4_SDK
    {
        rbx_metal::ShaderRecord keyStub;
        keyStub.mslHash = csMslHash;
        keyStub.entryName = csEntryName;
        keyStub.preciseMath = csPreciseMath;
        computePsoHash = ComputeMetal4ComputeArchiveKey(keyStub, static_cast<uint64_t>(maxTgThreadsInit));
    }
#else
    computePsoHash = HashBytesFnv1a(&csMslHash, sizeof(csMslHash), 0x434F4D504D334B31ull);
    computePsoHash = HashBytesFnv1a(csEntryName.data(), csEntryName.size(), computePsoHash);
    computePsoHash = HashBytesFnv1a(&csPreciseMath, sizeof(csPreciseMath), computePsoHash);
    uint64_t tgKeyVal = static_cast<uint64_t>(maxTgThreadsInit);
    computePsoHash = HashBytesFnv1a(&tgKeyVal, sizeof(tgKeyVal), computePsoHash);
#endif
    {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto csit = ctx->sharedComputePsos.find(computePsoHash);
        if (csit != ctx->sharedComputePsos.end() && csit->second.pso) {
            csit->second.refCount++;
            rbx_metal::PipelineRecord rec;
            rec.computePso = csit->second.pso;
            rec.psoKeyHash = computePsoHash;
            rec.tgSizeX = tgX;
            rec.tgSizeY = tgY;
            rec.tgSizeZ = tgZ;
            rec.isCompute = 1;
            rec.sharedKey = 1;
            rec.requiredComputeBufMask = csit->second.requiredComputeBufMask;
            uint64_t handle = ctx->pipelines.insert(std::move(rec));
            ctx->pipelinesShared.fetch_add(1u, std::memory_order_relaxed);
            *out_pipeline = handle;
            return RBX_METAL_OK;
        }
    }

    InFlightPsoGuard compFlightGuard;
    const uint64_t compFlightKey = computePsoHash ^ 0x434F4D50ull;
    while (true) {
        std::shared_ptr<rbx_metal::InFlightCompileWait> waitTarget;
        {
            std::lock_guard<std::mutex> flk(ctx->inFlightPsoMutex);
            auto fit = ctx->inFlightPsos.find(compFlightKey);
            if (fit != ctx->inFlightPsos.end()) {
                waitTarget = fit->second;
            } else {
                auto mine = std::make_shared<rbx_metal::InFlightCompileWait>();
                ctx->inFlightPsos.emplace(compFlightKey, mine);
                compFlightGuard.ctx = ctx;
                compFlightGuard.key = compFlightKey;
                compFlightGuard.waiter = std::move(mine);
                compFlightGuard.active = true;
                break;
            }
        }
        {
            std::unique_lock<std::mutex> wl(waitTarget->m);
            while (!waitTarget->done) {
                waitTarget->cv.wait_for(wl, std::chrono::milliseconds(20));
                if (ctx->compileCancelEpoch.load(std::memory_order_acquire) != epochStart) {
                    return RBX_METAL_ERR_CANCELLED;
                }
                if (ctx->asyncState && ctx->asyncState->destroyed.load(std::memory_order_acquire)) {
                    return RBX_METAL_ERR_NO_DEVICE;
                }
            }
        }
        {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            auto csit = ctx->sharedComputePsos.find(computePsoHash);
            if (csit != ctx->sharedComputePsos.end() && csit->second.pso) {
                csit->second.refCount++;
                rbx_metal::PipelineRecord rec;
                rec.computePso = csit->second.pso;
                rec.psoKeyHash = computePsoHash;
                rec.tgSizeX = tgX;
                rec.tgSizeY = tgY;
                rec.tgSizeZ = tgZ;
                rec.isCompute = 1;
                rec.sharedKey = 1;
                rec.requiredComputeBufMask = csit->second.requiredComputeBufMask;
                uint64_t handle = ctx->pipelines.insert(std::move(rec));
                ctx->pipelinesShared.fetch_add(1u, std::memory_order_relaxed);
                *out_pipeline = handle;
                return RBX_METAL_OK;
            }
        }
    }

    @autoreleasepool {
        NSUInteger maxTgThreads = maxTgThreadsInit;

        NSError *err = nil;
        id<MTLComputePipelineState> pso = nil;
        bool handledByMetal4 = false;
        (void)csMslHash;
        (void)csPreciseMath;
        (void)knownInArchive4;
        (void)targetArchive4;

#if RBX_HAS_METAL4_SDK
        if (useM4Pipelines && csLib) {
            if (@available(iOS 26.0, macOS 26.0, *)) {
                rbx_metal::ShaderRecord keyStub;
                keyStub.mslHash = csMslHash;
                keyStub.entryName = csEntryName;
                keyStub.preciseMath = csPreciseMath;
                const uint64_t m4ComputeKey = ComputeMetal4ComputeArchiveKey(keyStub, static_cast<uint64_t>(maxTgThreads));
                if (archive_handle != 0) {
                    std::lock_guard<std::mutex> lk(ctx->mutex);
                    auto ait = ctx->archives.find(archive_handle);
                    if (ait != ctx->archives.end() && !ait->second.readArchives4.empty()) {
                        const bool keysExhaustive = (!ait->second.archivedPsoShards.empty() &&
                                                     ait->second.archivedPsoShards.size() < kMaxMetal4ArchiveKeys);
                        auto kit = ait->second.archivedPsoShards.find(m4ComputeKey);
                        if (kit != ait->second.archivedPsoShards.end()) {
                            const uint32_t hintShard = kit->second;
                            if (hintShard != kMetal4UnknownShardId) {
                                for (const auto &entry : ait->second.readArchives4) {
                                    if (entry.shardId == hintShard && entry.archive) {
                                        targetArchive4 = entry.archive;
                                        break;
                                    }
                                }
                                knownInArchive4 = (targetArchive4 != nil);
                            } else {
                                knownInArchive4 = true;
                            }
                        }
                        if (targetArchive4 == nil && (knownInArchive4 || !keysExhaustive)) {
                            readArchives4.reserve(ait->second.readArchives4.size());
                            for (const auto &entry : ait->second.readArchives4) {
                                if (entry.archive) readArchives4.push_back(entry.archive);
                            }
                            if (knownInArchive4 && readArchives4.empty()) {
                                knownInArchive4 = false;
                            }
                        }
                    }
                }

                MTL4ComputePipelineDescriptor *cp4 = [[MTL4ComputePipelineDescriptor alloc] init];
                MTL4LibraryFunctionDescriptor *csDesc4 = [[MTL4LibraryFunctionDescriptor alloc] init];
                csDesc4.library = csLib;
                csDesc4.name = [NSString stringWithUTF8String:csEntryName.c_str()];
                cp4.computeFunctionDescriptor = csDesc4;
                cp4.maxTotalThreadsPerThreadgroup = maxTgThreads;

                NSMutableArray<id<MTL4Archive>> *archList4 = nil;
                if (targetArchive4 != nil) {
                    archList4 = [NSMutableArray arrayWithObject:(id<MTL4Archive>)targetArchive4];
                } else if (!readArchives4.empty()) {
                    archList4 = [NSMutableArray arrayWithCapacity:readArchives4.size()];
                    for (id aObj : readArchives4) {
                        if (aObj) [archList4 addObject:(id<MTL4Archive>)aObj];
                    }
                }
                MTL4CompilerTaskOptions *topts4 = nil;
                if (archList4 && archList4.count > 0) {
                    topts4 = [[MTL4CompilerTaskOptions alloc] init];
                    topts4.lookupArchives = archList4;
                }

                auto evictStaleComputeKey4 = [&]() {
                    if (archive_handle == 0 || m4ComputeKey == 0ull) return;
                    std::lock_guard<std::mutex> lk(ctx->mutex);
                    auto ait = ctx->archives.find(archive_handle);
                    if (ait != ctx->archives.end()) {
                        ait->second.archivedPsoShards.erase(m4ComputeKey);
                        ctx->archiveKeysLoaded = static_cast<uint32_t>(ait->second.archivedPsoShards.size());
                    }
                };

                auto slot = GetOrCreateWorkerCompilerSlot(ctx, mtlDev);
                NSString *m4CompileEx = nil;
                int64_t compileElapsedUs = 0;
                if (slot) {
                    if (knownInArchive4 && topts4 != nil) {
                        bool needEvictComputeKey4 = false;
                        {
                            std::lock_guard<std::mutex> libLk(slot->libMutex);
                            id<MTL4Compiler> libComp4 = (id<MTL4Compiler>)slot->libCompiler;
                            if (libComp4) {
                                err = nil;
                                auto t0 = std::chrono::steady_clock::now();
                                @try {
                                    pso = [libComp4 newComputePipelineStateWithDescriptor:cp4
                                                                      compilerTaskOptions:topts4
                                                                                    error:&err];
                                } @catch (NSException *ex) {
                                    m4CompileEx = ex.reason ?: ex.name;
                                    pso = nil;
                                }
                                compileElapsedUs = std::chrono::duration_cast<std::chrono::microseconds>(
                                    std::chrono::steady_clock::now() - t0).count();
                            }
                            if (pso) {
                                if (compileElapsedUs < 50000) {
                                    ctx->binaryArchiveHits.fetch_add(1u, std::memory_order_relaxed);
                                    ctx->computeArchiveHits.fetch_add(1u, std::memory_order_relaxed);
                                } else {
                                    needEvictComputeKey4 = true;
                                    ctx->binaryArchiveMisses.fetch_add(1u, std::memory_order_relaxed);
                                    ctx->computeArchiveMisses.fetch_add(1u, std::memory_order_relaxed);
                                }
                            } else {
                                needEvictComputeKey4 = true;
                            }
                        }
                        if (needEvictComputeKey4) {
                            evictStaleComputeKey4();
                        }
                    } else {
                        ActiveCompileGuard compileGuard(ctx->asyncState);
                        std::unique_lock<std::mutex> capLk;
                        std::shared_ptr<rbx_metal::Metal4WorkerCompilerSlot> capSlot;
                        bool capturedOnShared = false;
                        for (size_t si = 0u; si < ctx->sharedM4CaptureSlots.size() && !capLk.owns_lock(); ++si) {
                            auto cand = GetOrCreateSharedCaptureSlot(ctx, mtlDev, si);
                            if (!cand) continue;
                            std::unique_lock<std::mutex> tryLk(cand->captureMutex, std::try_to_lock);
                            if (tryLk.owns_lock()) {
                                capSlot = std::move(cand);
                                capLk = std::move(tryLk);
                            }
                        }
                        if (capSlot && capLk.owns_lock()) {
                            {
                                id<MTL4Compiler> capComp4 = (id<MTL4Compiler>)EnsureWorkerCaptureCompilerLocked(capSlot.get(), mtlDev);
                                if (capComp4) {
                                    capturedOnShared = true;
                                    err = nil;
                                    auto t0 = std::chrono::steady_clock::now();
                                    @try {
                                        pso = [capComp4 newComputePipelineStateWithDescriptor:cp4
                                                                          compilerTaskOptions:topts4
                                                                                        error:&err];
                                    } @catch (NSException *ex) {
                                        m4CompileEx = ex.reason ?: ex.name;
                                        pso = nil;
                                    }
                                    compileElapsedUs = std::chrono::duration_cast<std::chrono::microseconds>(
                                        std::chrono::steady_clock::now() - t0).count();
                                    if (pso && archive_handle != 0 && capSlot->serializer) {
                                        capSlot->harvestedCount.fetch_add(1u, std::memory_order_relaxed);
                                        if (m4ComputeKey != 0ull) {
                                            capSlot->capturedPsoHashes.push_back(m4ComputeKey);
                                        }
                                        if (archivedCount) {
                                            archivedCount->fetch_add(1u, std::memory_order_relaxed);
                                        }
                                    }
                                }
                                capLk.unlock();
                            }
                        }
                        if (!capturedOnShared) {
                            std::lock_guard<std::mutex> libLk(slot->libMutex);
                            id<MTL4Compiler> twinComp4 = (id<MTL4Compiler>)slot->libCompiler;
                            if (twinComp4) {
                                err = nil;
                                auto t0 = std::chrono::steady_clock::now();
                                @try {
                                    pso = [twinComp4 newComputePipelineStateWithDescriptor:cp4
                                                                      compilerTaskOptions:topts4
                                                                                    error:&err];
                                } @catch (NSException *ex) {
                                    m4CompileEx = ex.reason ?: ex.name;
                                    pso = nil;
                                }
                                compileElapsedUs = std::chrono::duration_cast<std::chrono::microseconds>(
                                    std::chrono::steady_clock::now() - t0).count();
                            }
                        }
                        if (pso) {
                            if (topts4 != nil && compileElapsedUs < 2500) {
                                ctx->binaryArchiveHits.fetch_add(1u, std::memory_order_relaxed);
                                ctx->computeArchiveHits.fetch_add(1u, std::memory_order_relaxed);
                            } else if (archive_handle != 0) {
                                ctx->binaryArchiveMisses.fetch_add(1u, std::memory_order_relaxed);
                                ctx->computeArchiveMisses.fetch_add(1u, std::memory_order_relaxed);
                            }
                        }
                    }
                }
                if (pso) {
                    handledByMetal4 = true;
                } else {
                    ctx->m4PipelineCompileFallbacks.fetch_add(1u, std::memory_order_relaxed);
                    uint32_t logIdx = ctx->m4ComputeCompileErrLogged.fetch_add(1u, std::memory_order_relaxed);
                    if (logIdx < 8u) {
                        NSLog(@"[RewindBoxMetalRHI] M4 compute compile fallback #%u (tg=%lu domain=%@ code=%ld err=%@ ex=%@)",
                              logIdx + 1u,
                              static_cast<unsigned long>(maxTgThreads),
                              err ? err.domain : @"none",
                              err ? static_cast<long>(err.code) : 0L,
                              err ? err.localizedDescription : @"nil",
                              m4CompileEx ?: @"none");
                    }
                }
            }
        }
#endif

        if (!handledByMetal4) {
            MTLComputePipelineDescriptor *cp = [[MTLComputePipelineDescriptor alloc] init];
            cp.computeFunction = csFn;
            cp.maxTotalThreadsPerThreadgroup = maxTgThreads;
            NSMutableArray<id<MTLBinaryArchive>> *nsReadArchives = nil;
            if (!readArchives.empty()) {
                nsReadArchives = [NSMutableArray arrayWithCapacity:readArchives.size()];
                for (id<MTLBinaryArchive> a : readArchives) {
                    if (a) [nsReadArchives addObject:a];
                }
                if (nsReadArchives.count > 0) {
                    cp.binaryArchives = nsReadArchives;
                }
            }
            NSException *cpsoEx = nil;
            bool loadedFromArchive = false;
            if (nsReadArchives.count > 0) {
                @try {
                    pso = [mtlDev newComputePipelineStateWithDescriptor:cp
                                                                options:MTLPipelineOptionFailOnBinaryArchiveMiss
                                                             reflection:nil
                                                                  error:&err];
                } @catch (NSException *) {
                    pso = nil;
                }
                if (pso) {
                    loadedFromArchive = true;
                    ctx->binaryArchiveHits.fetch_add(1u, std::memory_order_relaxed);
                    ctx->computeArchiveHits.fetch_add(1u, std::memory_order_relaxed);
                } else {
                    ctx->binaryArchiveMisses.fetch_add(1u, std::memory_order_relaxed);
                    ctx->computeArchiveMisses.fetch_add(1u, std::memory_order_relaxed);
                }
            } else if (!useM4Pipelines && archive_handle != 0) {
                ctx->binaryArchiveMisses.fetch_add(1u, std::memory_order_relaxed);
                ctx->computeArchiveMisses.fetch_add(1u, std::memory_order_relaxed);
            }
            if (!pso) {
                ActiveCompileGuard compileGuard(ctx->asyncState);
                cp.binaryArchives = nil;
                err = nil;
                cpsoEx = nil;
                @try {
                    pso = [mtlDev newComputePipelineStateWithDescriptor:cp
                                                                options:MTLPipelineOptionNone
                                                             reflection:nil
                                                                  error:&err];
                } @catch (NSException *ex) {
                    cpsoEx = ex;
                    pso = nil;
                }
            }
            if (!pso) {
                const char *msg = err
                    ? [[err localizedDescription] UTF8String]
                    : (cpsoEx ? [[cpsoEx reason] UTF8String] : "newComputePipelineState failed");
                CopyErrorMsg(out_error_buf, err_cap, msg);
                return RBX_METAL_ERR_PIPELINE;
            }
            if (ctx->compileCancelEpoch.load(std::memory_order_acquire) != epochStart) {
                return RBX_METAL_ERR_CANCELLED;
            }
            constexpr uint32_t kMaxPendingArchiveAdds = 32u;
            if (!loadedFromArchive && writeArchive && archiveMutex &&
                (!ctx->asyncState ||
                 (!ctx->asyncState->memoryWarningActive.load(std::memory_order_acquire) &&
                  !ctx->asyncState->backgrounded.load(std::memory_order_acquire) &&
                  !ctx->asyncState->destroyed.load(std::memory_order_acquire))) &&
                (!archivedCount || archivedCount->load(std::memory_order_relaxed) < 12288u) &&
                (!pendingArchiveAdds || pendingArchiveAdds->load(std::memory_order_relaxed) < kMaxPendingArchiveAdds)) {
                MTLComputePipelineDescriptor *archCp = [cp copy];
                archCp.binaryArchives = nil;
                std::shared_ptr<rbx_metal::AsyncDeviceState> st = ctx->asyncState;
                if (pendingArchiveAdds) {
                    pendingArchiveAdds->fetch_add(1u, std::memory_order_acq_rel);
                }
                void (^enqueueAdd)(void) = ^{
                    PendingArchiveAddGuard pendingGuard(pendingArchiveAdds);
                    if (!WaitForActiveCompilesToQuiet(st, serializingFlag)) {
                        return;
                    }
                    std::lock_guard<std::mutex> archLk(*archiveMutex);
                    NSError *addErr = nil;
                    @try {
                        if ([writeArchive addComputePipelineFunctionsWithDescriptor:archCp error:&addErr] && archivedCount) {
                            archivedCount->fetch_add(1u, std::memory_order_relaxed);
                        }
                    } @catch (NSException *) {
                    }
                };
                if (archiveWriteQueue) {
                    dispatch_async(archiveWriteQueue, enqueueAdd);
                } else {
                    enqueueAdd();
                }
            }
        }
        if (ctx->compileCancelEpoch.load(std::memory_order_acquire) != epochStart) {
            return RBX_METAL_ERR_CANCELLED;
        }

        std::lock_guard<std::mutex> lock(ctx->mutex);
        if (!ctx->device || (ctx->asyncState && ctx->asyncState->destroyed.load(std::memory_order_acquire))) {
            return RBX_METAL_ERR_NO_DEVICE;
        }
        auto &sharedComp = ctx->sharedComputePsos[computePsoHash];
        if (!sharedComp.pso) {
            sharedComp.pso = pso;
            sharedComp.requiredComputeBufMask = reqCompMask;
        } else {
            pso = sharedComp.pso;
        }
        sharedComp.refCount++;
        rbx_metal::PipelineRecord rec;
        rec.computePso = pso;
        rec.psoKeyHash = computePsoHash;
        rec.tgSizeX = tgX;
        rec.tgSizeY = tgY;
        rec.tgSizeZ = tgZ;
        rec.isCompute = 1;
        rec.sharedKey = 1;
        rec.requiredComputeBufMask = sharedComp.requiredComputeBufMask;
        uint64_t handle = ctx->pipelines.insert(std::move(rec));
        ctx->pipelinesCompiled.fetch_add(1u, std::memory_order_relaxed);
        *out_pipeline = handle;
        return RBX_METAL_OK;
    }
}

void rbx_metal_pipeline_destroy(rbx_metal_device_t device, rbx_metal_pipeline_t pipeline) {
    if (pipeline == 0) return;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto it = ctx->pipelines.find(pipeline);
        if (it == ctx->pipelines.end()) return;
        if (it->second.renderPso) {
            rbx_metal::DeferObjectRetirementLocked(ctx, it->second.renderPso);
        }
        if (it->second.computePso) {
            rbx_metal::DeferObjectRetirementLocked(ctx, it->second.computePso);
        }
        if (it->second.sharedKey && it->second.psoKeyHash != 0) {
            if (it->second.isCompute) {
                auto csit = ctx->sharedComputePsos.find(it->second.psoKeyHash);
                if (csit != ctx->sharedComputePsos.end()) {
                    if (csit->second.refCount > 1) {
                        csit->second.refCount--;
                    } else {
                        ctx->sharedComputePsos.erase(csit);
                    }
                }
            } else {
                auto sit = ctx->sharedRenderPsos.find(it->second.psoKeyHash);
                if (sit != ctx->sharedRenderPsos.end()) {
                    if (sit->second.refCount > 1) {
                        sit->second.refCount--;
                    } else {
                        ctx->sharedRenderPsos.erase(sit);
                    }
                }
            }
        }
        ctx->pipelines.erase(it);
    }
}

rbx_metal_status_t rbx_metal_cancel_pending_compiles(
    rbx_metal_device_t device,
    uint32_t *out_epoch) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    uint32_t nextEpoch = ctx->compileCancelEpoch.fetch_add(1u, std::memory_order_acq_rel) + 1u;
    if (out_epoch) *out_epoch = nextEpoch;
    return RBX_METAL_OK;
}

} // extern "C"
