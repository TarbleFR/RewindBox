// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

#import "BeetleMetalSlangHost.h"

#if __has_include(<neo_shader_kit/NeoSlangRenderer.h>) && \
    __has_include(<neo_shader_kit/NeoShaderCatalog.h>) && \
    __has_include(<neo_shader_kit/NeoShaderStorage.h>)
#import <neo_shader_kit/NeoShaderCatalog.h>
#import <neo_shader_kit/NeoShaderStorage.h>
#import <neo_shader_kit/NeoSlangRenderer.h>
#define RB_BM_SLANG_KIT 1
#else
#define RB_BM_SLANG_KIT 0
#endif

#include <atomic>
#include <mutex>
#include <time.h>

static NSString* const kBMSlangPrefix = @"slang:";

static inline NSString* BMSlangLoc(NSString* _Nullable localeTag, NSString* fr, NSString* en) {
    return (localeTag.length > 0 && [localeTag.lowercaseString hasPrefix:@"fr"]) ? fr : en;
}

static NSString* BMSlangDefaultFrontendDir(NSString* frontendDir) {
    if (frontendDir.length > 0) return frontendDir;
    NSString* docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"";
    return [[docs stringByAppendingPathComponent:@"Libretro"] stringByAppendingPathComponent:@"Config/Frontend"];
}

static NSDictionary* _Nullable BMSlangReadJSON(NSString* path) {
    NSData* data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    if (!data || data.length == 0 || data.length > 4u * 1024u * 1024u) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [obj isKindOfClass:NSDictionary.class] ? obj : nil;
}

static id _Nullable BMSlangScopedValue(NSDictionary* doc, NSString* gameKey, NSString* settingKey) {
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

#if RB_BM_SLANG_KIT
static NSString* BMSlangStorageRoot(void) {
    NSString* support =
        NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
    return [[[support stringByAppendingPathComponent:@"NeoStation"] stringByAppendingPathComponent:@"Shaders"]
        stringByAppendingPathComponent:@"libretro"];
}

static NeoShaderStorage* BMSlangStorage(void) {
    return [NeoShaderStorage sharedStorageWithRoot:BMSlangStorageRoot() engine:@"libretro"];
}

static NeoShaderCatalog* _Nullable BMSlangCatalog(void) {
    return [[NeoShaderCatalogManager sharedManager] catalogForEngine:@"libretro"];
}

static NSString* const kBMSlangCopyMSL =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct VOut { float4 pos [[position]]; float2 uv; };\n"
     "vertex VOut bm_slang_copy_vert(uint vid [[vertex_id]]) {\n"
     "  const float2 p[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };\n"
     "  VOut o; o.pos = float4(p[vid], 0.0, 1.0);\n"
     "  o.uv = float2((p[vid].x + 1.0) * 0.5, (1.0 - p[vid].y) * 0.5);\n"
     "  return o;\n"
     "}\n"
     "fragment float4 bm_slang_copy_frag(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {\n"
     "  constexpr sampler s(filter::linear, address::clamp_to_edge);\n"
     "  return tex.sample(s, in.uv);\n"
     "}\n";
#endif

@implementation BeetleMetalSlangHost {
    const NeoBeetleMetalAPI* _api;
    NeoBeetleMetalInstance* _instance;
    NSString* _frontendDir;
    NSString* _gameKey;
    dispatch_queue_t _compileQueue;

    std::mutex _chainMutex;
#if RB_BM_SLANG_KIT
    NeoSlangChain* _activeChain;
    id<MTLDevice> _copyDevice;
    id<MTLLibrary> _copyLibrary;
    NSMutableDictionary<NSNumber*, id<MTLRenderPipelineState>>* _copyPSOs;
#endif
    NSString* _activePresetId;
    NSString* _activePresetName;
    NSString* _lastErrorMessage;
    std::atomic<uint64_t> _requestGen;
    std::atomic<bool> _compiling;
    std::atomic<bool> _invalidated;
    uint64_t _lastFrameTimeNs;
}

#if RB_BM_SLANG_KIT
- (nullable id<MTLRenderPipelineState>)copyPSOForDevice:(id<MTLDevice>)device
                                            pixelFormat:(MTLPixelFormat)fmt {
    if (!device) return nil;
    if (_copyDevice != device) {
        _copyDevice = device;
        _copyLibrary = nil;
        _copyPSOs = [NSMutableDictionary dictionary];
    }
    id<MTLRenderPipelineState> cached = _copyPSOs[@(fmt)];
    if (cached) return cached;

    if (!_copyLibrary) {
        NSError* err = nil;
        _copyLibrary = [device newLibraryWithSource:kBMSlangCopyMSL options:nil error:&err];
        if (!_copyLibrary) return nil;
    }
    id<MTLFunction> vf = [_copyLibrary newFunctionWithName:@"bm_slang_copy_vert"];
    id<MTLFunction> ff = [_copyLibrary newFunctionWithName:@"bm_slang_copy_frag"];
    if (!vf || !ff) return nil;

    MTLRenderPipelineDescriptor* desc = [[MTLRenderPipelineDescriptor alloc] init];
    desc.vertexFunction = vf;
    desc.fragmentFunction = ff;
    desc.colorAttachments[0].pixelFormat = fmt;
    NSError* err = nil;
    id<MTLRenderPipelineState> pso = [device newRenderPipelineStateWithDescriptor:desc error:&err];
    if (pso) {
        _copyPSOs[@(fmt)] = pso;
    }
    return pso;
}

- (BOOL)copyTexture:(id<MTLTexture>)src
          toTexture:(id<MTLTexture>)dst
      commandBuffer:(id<MTLCommandBuffer>)cb
             device:(id<MTLDevice>)device {
    if (!src || !dst || !cb) return NO;
    if (src.pixelFormat == dst.pixelFormat && src.width == dst.width && src.height == dst.height) {
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        if (!blit) return NO;
        [blit copyFromTexture:src
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(src.width, src.height, 1)
                    toTexture:dst
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
        return YES;
    }
    id<MTLRenderPipelineState> pso = [self copyPSOForDevice:device pixelFormat:dst.pixelFormat];
    if (!pso) return NO;
    MTLRenderPassDescriptor* rpd = [MTLRenderPassDescriptor renderPassDescriptor];
    rpd.colorAttachments[0].texture = dst;
    rpd.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
    if (!enc) return NO;
    [enc setViewport:(MTLViewport){0.0, 0.0, (double)dst.width, (double)dst.height, 0.0, 1.0}];
    [enc setRenderPipelineState:pso];
    [enc setFragmentTexture:src atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    return YES;
}

- (int)encodeSlangOnDevice:(id<MTLDevice>)device
             commandBuffer:(id<MTLCommandBuffer>)cb
                srcTexture:(id<MTLTexture>)src
                dstTexture:(id<MTLTexture>)dst
                frameCount:(uint32_t)frameCount {
    if (_invalidated.load(std::memory_order_acquire) || !device || !cb || !src || !dst) return 0;

    std::lock_guard<std::mutex> lk(_chainMutex);
    NeoSlangChain* chain = _activeChain;
    if (!chain) return 0;

    id<MTLTexture> orig = [chain originalTextureWithWidth:src.width height:src.height];
    if (!orig) return 0;
    if (![self copyTexture:src toTexture:orig commandBuffer:cb device:device]) return 0;

    const uint64_t nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint32_t deltaUs = 16667u;
    if (_lastFrameTimeNs != 0 && nowNs > _lastFrameTimeNs) {
        const uint64_t diffUs = (nowNs - _lastFrameTimeNs) / 1000ull;
        deltaUs = (uint32_t)(diffUs > 250000ull ? 250000ull : diffUs);
    }
    _lastFrameTimeNs = nowNs;

    NeoSlangFrameState fs{};
    fs.frameCount = frameCount;
    fs.frameDirection = 1;
    fs.rotation = 0;
    fs.coreAspect = (src.height > 0) ? ((float)src.width / (float)src.height) : (4.0f / 3.0f);
    fs.coreFPS = 60.0f;
    fs.frameTimeDelta = deltaUs;
    fs.swapCount = 1;

    const CGSize outSize = CGSizeMake((CGFloat)dst.width, (CGFloat)dst.height);
    id<MTLTexture> outTex = [chain encodeOnCommandBuffer:cb
                                              outputSize:outSize
                                            viewportSize:outSize
                                                   frame:fs
                                                  smooth:YES];
    if (!outTex) return 0;
    return [self copyTexture:outTex toTexture:dst commandBuffer:cb device:device] ? 1 : 0;
}

static int BeetleMetalSlangHookCallback(void* user_data,
                                        void* mtl_device,
                                        void* mtl_command_buffer,
                                        void* src_texture,
                                        void* dst_texture,
                                        uint32_t frame_count) {
    if (!user_data || !mtl_device || !mtl_command_buffer || !src_texture || !dst_texture) return 0;
    BeetleMetalSlangHost* host = (__bridge BeetleMetalSlangHost*)user_data;
    return [host encodeSlangOnDevice:(__bridge id<MTLDevice>)mtl_device
                       commandBuffer:(__bridge id<MTLCommandBuffer>)mtl_command_buffer
                          srcTexture:(__bridge id<MTLTexture>)src_texture
                          dstTexture:(__bridge id<MTLTexture>)dst_texture
                          frameCount:frame_count];
}
#endif

- (instancetype)initWithCoreAPI:(const NeoBeetleMetalAPI*)api
                       instance:(NeoBeetleMetalInstance*)instance
                    frontendDir:(nullable NSString*)frontendDir
                        gameKey:(nullable NSString*)gameKey {
    self = [super init];
    if (!self) return nil;
    _api = api;
    _instance = instance;
    _frontendDir = [BMSlangDefaultFrontendDir(frontendDir) copy];
    _gameKey = [gameKey copy];
    _requestGen.store(0, std::memory_order_relaxed);
    _compiling.store(false, std::memory_order_relaxed);
    _invalidated.store(false, std::memory_order_relaxed);
    _lastFrameTimeNs = 0;
    _compileQueue = dispatch_queue_create(
        "com.neogamelab.neostation.beetle_metal.slang",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    return self;
}

- (nullable NSString*)activePresetId {
    std::lock_guard<std::mutex> lk(_chainMutex);
    return _activePresetId;
}

- (nullable NSString*)activePresetName {
    std::lock_guard<std::mutex> lk(_chainMutex);
    return _activePresetName;
}

- (BOOL)compiling {
    return _compiling.load(std::memory_order_acquire);
}

- (nullable NSString*)lastErrorMessage {
    std::lock_guard<std::mutex> lk(_chainMutex);
    return _lastErrorMessage;
}

- (NSDictionary*)readFrontendDocument {
    NSString* psxJsonPath = [_frontendDir stringByAppendingPathComponent:@"psx.json"];
    NSDictionary* doc = BMSlangReadJSON(psxJsonPath);
    if (!doc) {
        doc = BMSlangReadJSON([_frontendDir stringByAppendingPathComponent:@"ps1.json"]);
    }
    return doc;
}

- (NSString*)effectiveGameKeyInDoc:(NSDictionary*)doc {
    if (_gameKey.length == 0) return nil;
    NSDictionary* games = [doc[@"games"] isKindOfClass:NSDictionary.class] ? doc[@"games"] : nil;
    if (games[_gameKey] != nil) return _gameKey;
    if ([_gameKey hasPrefix:@"ps1/"]) {
        NSString* alt = [@"psx/" stringByAppendingString:[_gameKey substringFromIndex:4]];
        if (games[alt] != nil) return alt;
    }
    return _gameKey;
}

- (BOOL)hasGameSpecificShader {
    if (_gameKey.length == 0) return NO;
    NSDictionary* doc = [self readFrontendDocument];
    NSDictionary* games = [doc[@"games"] isKindOfClass:NSDictionary.class] ? doc[@"games"] : nil;
    NSString* gk = [self effectiveGameKeyInDoc:doc];
    NSDictionary* entry = (gk != nil && [games[gk] isKindOfClass:NSDictionary.class]) ? games[gk] : nil;
    return entry[@"shader.preset"] != nil || entry[@"shader.enabled"] != nil;
}

- (void)persistPresetId:(nullable NSString*)catalogId enabled:(BOOL)enabled gameScope:(BOOL)gameScope {
    NSString* psxJsonPath = [_frontendDir stringByAppendingPathComponent:@"psx.json"];
    NSMutableDictionary* doc = [[self readFrontendDocument] mutableCopy] ?: [NSMutableDictionary dictionary];
    doc[@"version"] = @1;

    auto applyTo = ^(NSMutableDictionary* target) {
        if (enabled && catalogId.length > 0) {
            target[@"shader.enabled"] = @YES;
            target[@"shader.preset"] = [kBMSlangPrefix stringByAppendingString:catalogId];
        } else {
            target[@"shader.enabled"] = @NO;
            [target removeObjectForKey:@"shader.preset"];
        }
    };

    if (gameScope && _gameKey.length > 0) {
        NSMutableDictionary* games = [doc[@"games"] isKindOfClass:NSDictionary.class]
                                         ? [doc[@"games"] mutableCopy]
                                         : [NSMutableDictionary dictionary];
        NSString* gk = [self effectiveGameKeyInDoc:doc] ?: _gameKey;
        NSMutableDictionary* entry = [games[gk] isKindOfClass:NSDictionary.class]
                                         ? [games[gk] mutableCopy]
                                         : [NSMutableDictionary dictionary];
        applyTo(entry);
        games[gk] = entry;
        doc[@"games"] = games;
    } else {
        NSMutableDictionary* console = [doc[@"console"] isKindOfClass:NSDictionary.class]
                                           ? [doc[@"console"] mutableCopy]
                                           : [NSMutableDictionary dictionary];
        applyTo(console);
        doc[@"console"] = console;
    }
    [NSFileManager.defaultManager createDirectoryAtPath:_frontendDir
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
    NSData* encoded = [NSJSONSerialization dataWithJSONObject:doc options:NSJSONWritingPrettyPrinted error:nil];
    if (encoded) [encoded writeToFile:psxJsonPath atomically:YES];
}

- (void)notifyChangedOnMain {
    void (^cb)(void) = self.onStateChanged;
    if (!cb) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_invalidated.load(std::memory_order_acquire)) cb();
    });
}

- (void)restoreSavedShaderOnBoot {
#if RB_BM_SLANG_KIT
    NSDictionary* doc = [self readFrontendDocument];
    if (!doc) return;
    id enabledVal = BMSlangScopedValue(doc, _gameKey, @"shader.enabled");
    id presetVal = BMSlangScopedValue(doc, _gameKey, @"shader.preset");
    if ([enabledVal isKindOfClass:NSNumber.class] && ![enabledVal boolValue]) return;
    if (![presetVal isKindOfClass:NSString.class]) return;
    NSString* presetStr = (NSString*)presetVal;
    if (![presetStr hasPrefix:kBMSlangPrefix] || presetStr.length <= kBMSlangPrefix.length) return;
    NSString* catalogId = [presetStr substringFromIndex:kBMSlangPrefix.length];
    [self compileAndAttachCatalogId:catalogId persist:NO gameScope:NO];
#endif
}

- (void)disableShaderWithGameScope:(BOOL)gameScope {
    _requestGen.fetch_add(1u, std::memory_order_acq_rel);
    _compiling.store(false, std::memory_order_release);
    if (_api && _instance && !_invalidated.load(std::memory_order_acquire)) {
        _api->set_slang_hook(_instance, nullptr, nullptr);
    }
    {
        std::lock_guard<std::mutex> lk(_chainMutex);
#if RB_BM_SLANG_KIT
        _activeChain = nil;
#endif
        _activePresetId = nil;
        _activePresetName = nil;
        _lastErrorMessage = nil;
    }
    [self persistPresetId:nil enabled:NO gameScope:gameScope];
    [self notifyChangedOnMain];
}

- (void)compileAndAttachCatalogId:(NSString*)catalogId persist:(BOOL)persist gameScope:(BOOL)gameScope {
#if RB_BM_SLANG_KIT
    if (_invalidated.load(std::memory_order_acquire) || catalogId.length == 0) return;
    const uint64_t gen = _requestGen.fetch_add(1u, std::memory_order_acq_rel) + 1u;
    _compiling.store(true, std::memory_order_release);
    {
        std::lock_guard<std::mutex> lk(_chainMutex);
        _lastErrorMessage = nil;
    }
    [self notifyChangedOnMain];

    __weak __typeof__(self) weakSelf = self;
    dispatch_async(_compileQueue, ^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s || s->_invalidated.load(std::memory_order_acquire) ||
            s->_requestGen.load(std::memory_order_acquire) != gen) {
            return;
        }
        NeoShaderStorage* storage = BMSlangStorage();
        NeoShaderCatalog* catalog = BMSlangCatalog();
        NeoShaderInstallation* inst = [storage installationWithIdentifier:catalogId];
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        NSString* errMsg = nil;
        NeoSlangProgram* program = nil;

        if (!inst || ![storage installationIsComplete:inst]) {
            errMsg = BMSlangLoc(s.localeTag, @"Shader non installé.", @"Shader not installed.");
        } else if (!device) {
            errMsg = BMSlangLoc(s.localeTag, @"Appareil Metal indisponible.", @"Metal device unavailable.");
        } else {
            NeoShaderResult* val = catalog ? [storage validateInstallation:inst catalog:catalog] : nil;
            if (val && !val.success) {
                errMsg = val.code ?: BMSlangLoc(s.localeTag, @"Validation SHA-256 échouée.", @"SHA-256 validation failed.");
            } else {
                NSError* compErr = nil;
                program = [NeoSlangProgram programWithRoot:[storage filesDirectoryForRevision:inst.revision]
                                                    preset:catalogId
                                                    device:device
                                               iosPlatform:YES
                                                     error:&compErr];
                if (!program) {
                    errMsg = compErr.userInfo[NeoSlangErrorCodeKey]
                                 ?: BMSlangLoc(s.localeTag, @"Échec de compilation Metal Slang.", @"Metal Slang compilation failed.");
                }
            }
        }

        if (s->_invalidated.load(std::memory_order_acquire) ||
            s->_requestGen.load(std::memory_order_acquire) != gen) {
            return;
        }

        if (program) {
            NeoSlangChain* chain = [[NeoSlangChain alloc] initWithProgram:program];
            NeoShaderCatalogEntry* entry = [catalog entryWithIdentifier:catalogId];
            NSString* displayName = entry.name.length > 0
                                        ? entry.name
                                        : catalogId.lastPathComponent.stringByDeletingPathExtension;
            {
                std::lock_guard<std::mutex> lk(s->_chainMutex);
                s->_activeChain = chain;
                s->_activePresetId = [catalogId copy];
                s->_activePresetName = [displayName copy];
                s->_lastErrorMessage = nil;
            }
            if (persist) {
                [s persistPresetId:catalogId enabled:YES gameScope:gameScope];
            }
            if (s->_api && s->_instance && !s->_invalidated.load(std::memory_order_acquire)) {
                s->_api->set_slang_hook(s->_instance, &BeetleMetalSlangHookCallback, (__bridge void*)s);
            }
        } else {
            std::lock_guard<std::mutex> lk(s->_chainMutex);
            s->_lastErrorMessage = errMsg ?: BMSlangLoc(s.localeTag, @"Échec du chargement Slang.", @"Slang shader load failed.");
        }
        s->_compiling.store(false, std::memory_order_release);
        [s notifyChangedOnMain];
    });
#else
    (void)catalogId; (void)persist; (void)gameScope;
#endif
}

- (void)activateInstalledPreset:(NSString*)catalogId gameScope:(BOOL)gameScope {
    [self compileAndAttachCatalogId:catalogId persist:YES gameScope:gameScope];
}

- (void)installAndActivateCatalogId:(NSString*)catalogId gameScope:(BOOL)gameScope {
#if RB_BM_SLANG_KIT
    if (_invalidated.load(std::memory_order_acquire) || catalogId.length == 0) return;
    NeoShaderStorage* storage = BMSlangStorage();
    NeoShaderCatalog* catalog = BMSlangCatalog();
    NeoShaderInstallation* existing = [storage installationWithIdentifier:catalogId];
    if (existing && [storage installationIsComplete:existing]) {
        [self activateInstalledPreset:catalogId gameScope:gameScope];
        return;
    }
    NeoShaderCatalogEntry* entry = [catalog entryWithIdentifier:catalogId];
    if (!entry || !catalog) {
        {
            std::lock_guard<std::mutex> lk(_chainMutex);
            _lastErrorMessage = BMSlangLoc(self.localeTag, @"Entrée introuvable dans le catalogue Slang.", @"Entry not found in Slang catalog.");
        }
        [self notifyChangedOnMain];
        return;
    }
    if ([storage isInstallingIdentifier:catalogId]) return;
    __weak __typeof__(self) weakSelf = self;
    [storage installEntry:entry
                  catalog:catalog
                 progress:^(__unused unsigned long long received, __unused unsigned long long expected) {
                     [weakSelf notifyChangedOnMain];
                 }
               completion:^(NeoShaderResult* result) {
                   __strong __typeof__(weakSelf) s = weakSelf;
                   if (!s || s->_invalidated.load(std::memory_order_acquire)) return;
                   if (result.success) {
                       [s activateInstalledPreset:catalogId gameScope:gameScope];
                   } else {
                       {
                           std::lock_guard<std::mutex> lk(s->_chainMutex);
                           s->_lastErrorMessage = result.code ?: BMSlangLoc(s.localeTag, @"Téléchargement échoué.", @"Download failed.");
                       }
                       [s notifyChangedOnMain];
                   }
               }];
    [self notifyChangedOnMain];
#else
    (void)catalogId; (void)gameScope;
#endif
}

- (NSArray<NSDictionary<NSString*, NSString*>*>*)installedPresets {
    NSMutableArray<NSDictionary<NSString*, NSString*>*>* out = [NSMutableArray array];
#if RB_BM_SLANG_KIT
    NeoShaderStorage* storage = BMSlangStorage();
    NeoShaderCatalog* catalog = BMSlangCatalog();
    for (NeoShaderInstallation* inst in [storage installations]) {
        if (![storage installationIsComplete:inst]) continue;
        NeoShaderCatalogEntry* entry = [catalog entryWithIdentifier:inst.identifier];
        NSString* name = entry.name.length > 0
                             ? entry.name
                             : inst.identifier.lastPathComponent.stringByDeletingPathExtension;
        NSString* cat = entry.category.length > 0 ? entry.category : @"other";
        [out addObject:@{
            @"id": inst.identifier ?: @"",
            @"name": name ?: @"",
            @"category": cat,
        }];
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary* a, NSDictionary* b) {
        return [(NSString*)a[@"name"] localizedCaseInsensitiveCompare:(NSString*)b[@"name"]];
    }];
#endif
    return out;
}

- (NSArray<NSString*>*)catalogCategories {
#if RB_BM_SLANG_KIT
    return BMSlangCatalog().categories ?: @[];
#else
    return @[];
#endif
}

- (NSArray<NSDictionary<NSString*, id>*>*)catalogEntriesInCategory:(NSString*)category {
    NSMutableArray<NSDictionary<NSString*, id>*>* out = [NSMutableArray array];
#if RB_BM_SLANG_KIT
    NeoShaderCatalog* catalog = BMSlangCatalog();
    NeoShaderStorage* storage = BMSlangStorage();
    for (NeoShaderCatalogEntry* entry in [catalog entriesInCategory:category]) {
        NeoShaderInstallation* inst = [storage installationWithIdentifier:entry.identifier];
        const BOOL installed = (inst != nil && [storage installationIsComplete:inst]);
        const BOOL installing = [storage isInstallingIdentifier:entry.identifier];
        [out addObject:@{
            @"id": entry.identifier ?: @"",
            @"name": entry.name ?: entry.identifier ?: @"",
            @"category": entry.category ?: category ?: @"",
            @"installed": @(installed),
            @"installing": @(installing),
            @"bytes": @(entry.downloadBytes),
        }];
    }
#else
    (void)category;
#endif
    return out;
}

- (void)invalidate {
    if (_invalidated.exchange(true, std::memory_order_acq_rel)) return;
    _requestGen.fetch_add(1u, std::memory_order_acq_rel);
    _compiling.store(false, std::memory_order_release);
    self.onStateChanged = nil;
    if (_api && _instance) {
        _api->set_slang_hook(_instance, nullptr, nullptr);
    }
    {
        std::lock_guard<std::mutex> lk(_chainMutex);
#if RB_BM_SLANG_KIT
        _activeChain = nil;
        _copyPSOs = nil;
        _copyLibrary = nil;
        _copyDevice = nil;
#endif
        _api = nullptr;
        _instance = nullptr;
    }
}

@end
