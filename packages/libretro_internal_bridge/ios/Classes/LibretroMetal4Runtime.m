#import "LibretroMetal4Runtime.h"

#import <Availability.h>
#import <TargetConditionals.h>
#import <dlfcn.h>
#import <math.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <string.h>

#if !TARGET_OS_SIMULATOR && defined(__IPHONE_26_0) && (__IPHONE_OS_VERSION_MAX_ALLOWED >= __IPHONE_26_0)
#define LIBRETRO_HAVE_MTL4_SDK 1
#else
#define LIBRETRO_HAVE_MTL4_SDK 0
#endif

#if !TARGET_OS_SIMULATOR && __has_include(<MetalFX/MetalFX.h>)
#import <MetalFX/MetalFX.h>
#define LIBRETRO_HAS_METALFX_HEADER 1
#else
#define LIBRETRO_HAS_METALFX_HEADER 0
#endif

#if !TARGET_OS_SIMULATOR && __has_include(<MetalFX/MTLFXFrameInterpolator.h>)
#import <MetalFX/MTLFXFrameInterpolator.h>
#define LIBRETRO_HAS_METALFX_FI_HEADER 1
#else
#define LIBRETRO_HAS_METALFX_FI_HEADER 0
#endif

#define LIBRETRO_M4_IN_FLIGHT 3u
#define LIBRETRO_M4_MAX_CBS 4u
#define LIBRETRO_M4_UNIFORM_RING_BYTES (128u * 1024u)
#define LIBRETRO_M4_UNIFORM_ALIGN 256u
#define LIBRETRO_M4_MAX_PENDING_DRAWABLES 4u
#define LIBRETRO_M4_MAX_EXTERNAL_RESIDENT 24u

static void LibretroEnsureMetalFXLoaded(void) {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    (void)dlopen("/System/Library/Frameworks/MetalFX.framework/MetalFX", RTLD_LAZY);
  });
}

@interface LibretroMetalRenderEncoder ()
- (instancetype)initWithMetal3Encoder:(id<MTLRenderCommandEncoder>)encoder;
#if LIBRETRO_HAVE_MTL4_SDK
- (instancetype)initWithMetal4Encoder:(id)encoder
                         vertArgTable:(id)vertArgTable
                         fragArgTable:(id)fragArgTable
                        uniformBuffer:(id<MTLBuffer>)uniformBuffer
                        uniformCursor:(uint32_t *)uniformCursor;
#endif
@end

@implementation LibretroMetalRenderEncoder {
  BOOL _isMetal4;
  id<MTLRenderCommandEncoder> _enc3;
  id _enc4;
  id _vertArgTable;
  id _fragArgTable;
  id<MTLBuffer> _uniformBuffer;
  uint32_t *_uniformCursor;
}

- (instancetype)initWithMetal3Encoder:(id<MTLRenderCommandEncoder>)encoder {
  self = [super init];
  if (self == nil) return nil;
  _isMetal4 = NO;
  _enc3 = encoder;
  return self;
}

#if LIBRETRO_HAVE_MTL4_SDK
- (instancetype)initWithMetal4Encoder:(id)encoder
                         vertArgTable:(id)vertArgTable
                         fragArgTable:(id)fragArgTable
                        uniformBuffer:(id<MTLBuffer>)uniformBuffer
                        uniformCursor:(uint32_t *)uniformCursor {
  self = [super init];
  if (self == nil) return nil;
  _isMetal4 = YES;
  _enc4 = encoder;
  _vertArgTable = vertArgTable;
  _fragArgTable = fragArgTable;
  _uniformBuffer = uniformBuffer;
  _uniformCursor = uniformCursor;
  return self;
}
#endif

- (uint64_t)allocUniformData:(const void *)data bytes:(size_t)bytes {
  if (_uniformBuffer == nil || _uniformCursor == NULL || data == NULL || bytes == 0) return 0;
  const uint32_t aligned = (uint32_t)((bytes + (LIBRETRO_M4_UNIFORM_ALIGN - 1u)) & ~(LIBRETRO_M4_UNIFORM_ALIGN - 1u));
  if ((size_t)(*_uniformCursor) + aligned > LIBRETRO_M4_UNIFORM_RING_BYTES) {
    *_uniformCursor = 0;
  }
  const uint32_t offset = *_uniformCursor;
  memcpy((uint8_t *)_uniformBuffer.contents + offset, data, bytes);
  *_uniformCursor = offset + aligned;
  return _uniformBuffer.gpuAddress + (uint64_t)offset;
}

- (void)setViewport:(MTLViewport)viewport {
  if (!_isMetal4) {
    [_enc3 setViewport:viewport];
    return;
  }
#if LIBRETRO_HAVE_MTL4_SDK
  if (@available(iOS 26.0, *)) {
    [(id<MTL4RenderCommandEncoder>)_enc4 setViewport:viewport];
  }
#endif
}

- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)pipeline {
  if (pipeline == nil) return;
  if (!_isMetal4) {
    [_enc3 setRenderPipelineState:pipeline];
    return;
  }
#if LIBRETRO_HAVE_MTL4_SDK
  if (@available(iOS 26.0, *)) {
    [(id<MTL4RenderCommandEncoder>)_enc4 setRenderPipelineState:pipeline];
  }
#endif
}

- (void)drawQuad:(const simd_float4[4])quad
        uniforms:(const void *)uniforms
    uniformBytes:(size_t)uniformBytes
        texture0:(nullable id<MTLTexture>)texture0
        texture1:(nullable id<MTLTexture>)texture1
        sampler0:(nullable id<MTLSamplerState>)sampler0
     fragBuffer1:(nullable id<MTLBuffer>)fragBuffer1 {
  if (!_isMetal4) {
    if (texture0 != nil) [_enc3 setFragmentTexture:texture0 atIndex:0];
    if (texture1 != nil) [_enc3 setFragmentTexture:texture1 atIndex:1];
    if (sampler0 != nil) [_enc3 setFragmentSamplerState:sampler0 atIndex:0];
    [_enc3 setVertexBytes:quad length:sizeof(simd_float4) * 4u atIndex:0];
    if (uniforms != NULL && uniformBytes > 0) {
      [_enc3 setFragmentBytes:uniforms length:uniformBytes atIndex:0];
    }
    if (fragBuffer1 != nil) {
      [_enc3 setFragmentBuffer:fragBuffer1 offset:0 atIndex:1];
    }
    [_enc3 drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    return;
  }
#if LIBRETRO_HAVE_MTL4_SDK
  if (@available(iOS 26.0, *)) {
    id<MTL4RenderCommandEncoder> enc4 = (id<MTL4RenderCommandEncoder>)_enc4;
    id<MTL4ArgumentTable> vt = (id<MTL4ArgumentTable>)_vertArgTable;
    id<MTL4ArgumentTable> ft = (id<MTL4ArgumentTable>)_fragArgTable;
    const uint64_t quadAddr = [self allocUniformData:quad bytes:sizeof(simd_float4) * 4u];
    const uint64_t uAddr = (uniforms != NULL && uniformBytes > 0)
                               ? [self allocUniformData:uniforms bytes:uniformBytes]
                               : 0ull;
    if (quadAddr != 0ull) {
      [vt setAddress:quadAddr atIndex:0];
      [enc4 setArgumentTable:vt atStages:MTLRenderStageVertex];
    }
    if (uAddr != 0ull) [ft setAddress:uAddr atIndex:0];
    if (fragBuffer1 != nil) [ft setAddress:fragBuffer1.gpuAddress atIndex:1];
    if (texture0 != nil) [ft setTexture:texture0.gpuResourceID atIndex:0];
    if (texture1 != nil) [ft setTexture:texture1.gpuResourceID atIndex:1];
    if (sampler0 != nil) [ft setSamplerState:sampler0.gpuResourceID atIndex:0];
    [enc4 setArgumentTable:ft atStages:MTLRenderStageFragment];
    [enc4 drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
  }
#endif
}

@end

@implementation LibretroMetal4Runtime {
  id<MTLDevice> _device;
  _Atomic bool _metal4Active;
  _Atomic bool _shutDown;

  os_unfair_lock _queue3Lock;
  id<MTLCommandQueue> _queue3;

  // Metal 4 objects (typed as id to keep iOS 18.0 deployment target warning-free).
  id _q4;
  id _compiler4;
  id _resSet;
  id _attachedLayerResSet;
  id _slotAlloc[LIBRETRO_M4_IN_FLIGHT][LIBRETRO_M4_MAX_CBS];
  id _slotCb[LIBRETRO_M4_IN_FLIGHT][LIBRETRO_M4_MAX_CBS];
  id _ephemeralAlloc;
  id _ephemeralCb;
  id _syncAlloc;
  id _syncCb;
  id _vertArgTable;
  id _fragArgTable;
  id _compArgTable;
  id<MTLBuffer> _uniformRing[LIBRETRO_M4_IN_FLIGHT];
  uint32_t _uniformCursor;

  dispatch_group_t _feedbackGroup;
  id<MTLSharedEvent> _bridgeEvent;
  _Atomic uint64_t _bridgeEventVal;

  os_unfair_lock _resLock;
  BOOL _resDirty;
  NSMutableArray *_pendingRetire;
  NSMutableArray *_externalResident;
  NSHashTable *_externalResidentSet;

  os_unfair_lock _commitLock;
  _Atomic uint32_t _consecutiveCommitErrors;
  _Atomic uint32_t _loggedCommitErrors;
  _Atomic bool _needResidencyRefresh;

  // Active frame recording state (emulation thread).
  uint32_t _activeSlot;
  uint32_t _frameCbIndex;
  BOOL _frameCmdOpen;
  BOOL _needConsumerBarrier;
  id _activeCb4;
  id<MTLCommandBuffer> _activeCb3;
  id<CAMetalDrawable> _pendingDrawables[LIBRETRO_M4_MAX_PENDING_DRAWABLES];
  CFTimeInterval _pendingDrawableTimes[LIBRETRO_M4_MAX_PENDING_DRAWABLES];
  CFTimeInterval _pendingDrawableMinDurations[LIBRETRO_M4_MAX_PENDING_DRAWABLES];
  uint32_t _pendingDrawableCount;
  _Atomic uint64_t _slotAccumGpuUs[LIBRETRO_M4_IN_FLIGHT];
}

+ (BOOL)supportsMetal4OnDevice:(nullable id<MTLDevice>)device {
  if (device == nil) return NO;
#if LIBRETRO_HAVE_MTL4_SDK
  if (@available(iOS 26.0, *)) {
    return device.hasUnifiedMemory && [device supportsFamily:MTLGPUFamilyMetal4];
  }
#endif
  return NO;
}

+ (BOOL)supportsMetalFXSpatialOnDevice:(nullable id<MTLDevice>)device {
  if (device == nil) return NO;
#if LIBRETRO_HAS_METALFX_HEADER
  if (@available(iOS 16.0, macOS 13.0, *)) {
    LibretroEnsureMetalFXLoaded();
    Class descriptor = NSClassFromString(@"MTLFXSpatialScalerDescriptor");
    return descriptor != Nil && [descriptor respondsToSelector:@selector(supportsDevice:)] &&
           [descriptor supportsDevice:device];
  }
#endif
  return NO;
}

+ (BOOL)supportsMetalFXFrameInterpolationOnDevice:(nullable id<MTLDevice>)device {
  if (device == nil) return NO;
#if LIBRETRO_HAVE_MTL4_SDK && LIBRETRO_HAS_METALFX_FI_HEADER
  if (@available(iOS 26.0, *)) {
    LibretroEnsureMetalFXLoaded();
    Class descriptor = NSClassFromString(@"MTLFXFrameInterpolatorDescriptor");
    return descriptor != Nil && [descriptor respondsToSelector:@selector(supportsDevice:)] &&
           [descriptor supportsDevice:device];
  }
#endif
  return NO;
}

- (nullable instancetype)initWithDevice:(id<MTLDevice>)device {
  if (device == nil) return nil;
  self = [super init];
  if (self == nil) return nil;
  _device = device;
  _queue3Lock = OS_UNFAIR_LOCK_INIT;
  _resLock = OS_UNFAIR_LOCK_INIT;
  _commitLock = OS_UNFAIR_LOCK_INIT;
  _pendingRetire = [NSMutableArray array];
  _externalResident = [NSMutableArray array];
  _externalResidentSet = [NSHashTable hashTableWithOptions:NSPointerFunctionsOpaqueMemory |
                                                           NSPointerFunctionsObjectPointerPersonality];
  atomic_init(&_metal4Active, false);
  atomic_init(&_shutDown, false);
  atomic_init(&_bridgeEventVal, 0);
  atomic_init(&_consecutiveCommitErrors, 0);
  atomic_init(&_loggedCommitErrors, 0);
  atomic_init(&_needResidencyRefresh, false);
  for (uint32_t i = 0; i < LIBRETRO_M4_IN_FLIGHT; ++i) {
    atomic_init(&_slotAccumGpuUs[i], 0ull);
  }
  _feedbackGroup = dispatch_group_create();

#if LIBRETRO_HAVE_MTL4_SDK
  if ([LibretroMetal4Runtime supportsMetal4OnDevice:device]) {
    if (@available(iOS 26.0, *)) {
      if ([self initMetal4Resources]) {
        atomic_store(&_metal4Active, true);
        return self;
      }
      [self cleanupMetal4Partial];
    }
  }
#endif

  _queue3 = [device newCommandQueue];
  if (_queue3 == nil) return nil;
  return self;
}

- (void)dealloc {
  [self shutdown];
}

- (void)shutdown {
  if (atomic_exchange(&_shutDown, true)) return;
  self.diagnosticHandler = nil;
  [self waitIdleSync];
  atomic_store(&_metal4Active, false);
#if LIBRETRO_HAVE_MTL4_SDK
  if (@available(iOS 26.0, *)) {
    os_unfair_lock_lock(&_commitLock);
    id<MTL4CommandQueue> q = (id<MTL4CommandQueue>)_q4;
    id<MTLResidencySet> layerRs = (id<MTLResidencySet>)_attachedLayerResSet;
    id<MTLResidencySet> rs = (id<MTLResidencySet>)_resSet;
    _attachedLayerResSet = nil;
    if (q != nil) {
      if (layerRs != nil) [q removeResidencySet:layerRs];
      if (rs != nil && rs != layerRs) [q removeResidencySet:rs];
    }
    _q4 = nil;
    os_unfair_lock_unlock(&_commitLock);
  }
#endif
  os_unfair_lock_lock(&_resLock);
  [_pendingRetire removeAllObjects];
  [_externalResident removeAllObjects];
  [_externalResidentSet removeAllObjects];
  _resDirty = NO;
  _resSet = nil;
  os_unfair_lock_unlock(&_resLock);

  _activeCb4 = nil;
  _activeCb3 = nil;
  _frameCmdOpen = NO;
  _frameCbIndex = 0;
  _needConsumerBarrier = NO;
  for (uint32_t i = 0; i < LIBRETRO_M4_MAX_PENDING_DRAWABLES; ++i) {
    _pendingDrawables[i] = nil;
    _pendingDrawableTimes[i] = 0.0;
    _pendingDrawableMinDurations[i] = 0.0;
  }
  _pendingDrawableCount = 0;
  _ephemeralAlloc = nil;
  _ephemeralCb = nil;
  _syncAlloc = nil;
  _syncCb = nil;
  for (uint32_t i = 0; i < LIBRETRO_M4_IN_FLIGHT; ++i) {
    for (uint32_t k = 0; k < LIBRETRO_M4_MAX_CBS; ++k) {
      _slotCb[i][k] = nil;
      _slotAlloc[i][k] = nil;
    }
    _uniformRing[i] = nil;
  }
  _vertArgTable = nil;
  _fragArgTable = nil;
  _compArgTable = nil;
  _compiler4 = nil;
  _bridgeEvent = nil;
  os_unfair_lock_lock(&_queue3Lock);
  _queue3 = nil;
  os_unfair_lock_unlock(&_queue3Lock);
}

- (BOOL)metal4Active {
  return atomic_load(&_metal4Active);
}

- (nullable id<MTLCommandQueue>)queue3 {
  os_unfair_lock_lock(&_queue3Lock);
  if (_queue3 == nil && _device != nil && !atomic_load(&_shutDown)) {
    _queue3 = [_device newCommandQueue];
  }
  id<MTLCommandQueue> q = _queue3;
  os_unfair_lock_unlock(&_queue3Lock);
  return q;
}

- (nullable id<MTLCommandBuffer>)activeMetal3CommandBuffer {
  return _activeCb3;
}

#if LIBRETRO_HAVE_MTL4_SDK
- (BOOL)initMetal4Resources API_AVAILABLE(ios(26.0)) {
  NSError *err = nil;
  // Use the default Metal 4 command queue (no custom MTL4CommandQueueDescriptor.feedbackQueue)
  // to avoid iOS 26/27 libdispatch SIGTRAP during per-session command queue lifecycle/teardown.
  id<MTL4CommandQueue> q = [_device newMTL4CommandQueue];
  if (q == nil) return NO;
  _q4 = q;

  MTLResidencySetDescriptor *rd = [MTLResidencySetDescriptor new];
  rd.initialCapacity = 256;
  id<MTLResidencySet> rs = [_device newResidencySetWithDescriptor:rd error:&err];
  if (rs == nil) return NO;
  _resSet = rs;
  [q addResidencySet:rs];

  _compiler4 = [_device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&err];
  if (_compiler4 == nil) return NO;

  for (uint32_t i = 0; i < LIBRETRO_M4_IN_FLIGHT; ++i) {
    NSError *ae = nil;
    // Only pre-allocate primary CB (k=0) per in-flight slot to minimize GPU/driver
    // RAM; extra CBs (k=1..3, used by split-CB FI and Slang bridges) allocate lazily.
    _slotAlloc[i][0] = [_device newCommandAllocatorWithDescriptor:[MTL4CommandAllocatorDescriptor new] error:&ae];
    _slotCb[i][0] = [_device newCommandBuffer];
    if (_slotAlloc[i][0] == nil || _slotCb[i][0] == nil) return NO;
    _uniformRing[i] = [_device newBufferWithLength:LIBRETRO_M4_UNIFORM_RING_BYTES options:MTLResourceStorageModeShared];
    if (_uniformRing[i] == nil) return NO;
    [rs addAllocation:_uniformRing[i]];
  }

  _syncAlloc = [_device newCommandAllocatorWithDescriptor:[MTL4CommandAllocatorDescriptor new] error:&err];
  _syncCb = [_device newCommandBuffer];
  if (_syncAlloc == nil || _syncCb == nil) return NO;

  MTL4ArgumentTableDescriptor *vtd = [MTL4ArgumentTableDescriptor new];
  vtd.maxBufferBindCount = 4;
  vtd.maxTextureBindCount = 0;
  vtd.maxSamplerStateBindCount = 0;
  vtd.initializeBindings = YES;
  _vertArgTable = [_device newArgumentTableWithDescriptor:vtd error:&err];

  MTL4ArgumentTableDescriptor *ftd = [MTL4ArgumentTableDescriptor new];
  ftd.maxBufferBindCount = 4;
  ftd.maxTextureBindCount = 4;
  ftd.maxSamplerStateBindCount = 2;
  ftd.initializeBindings = YES;
  _fragArgTable = [_device newArgumentTableWithDescriptor:ftd error:&err];

  MTL4ArgumentTableDescriptor *ctd = [MTL4ArgumentTableDescriptor new];
  ctd.maxBufferBindCount = 4;
  ctd.maxTextureBindCount = 4;
  ctd.maxSamplerStateBindCount = 0;
  ctd.initializeBindings = YES;
  _compArgTable = [_device newArgumentTableWithDescriptor:ctd error:&err];

  if (_vertArgTable == nil || _fragArgTable == nil || _compArgTable == nil) return NO;

  _bridgeEvent = [_device newSharedEvent];
  [rs commit];
  _resDirty = NO;
  return YES;
}

- (void)cleanupMetal4Partial {
  if (_q4 != nil && _resSet != nil) {
    if (@available(iOS 26.0, *)) {
      [(id<MTL4CommandQueue>)_q4 removeResidencySet:(id<MTLResidencySet>)_resSet];
    }
  }
  _q4 = nil;
  _compiler4 = nil;
  _resSet = nil;
  for (uint32_t i = 0; i < LIBRETRO_M4_IN_FLIGHT; ++i) {
    for (uint32_t k = 0; k < LIBRETRO_M4_MAX_CBS; ++k) {
      _slotAlloc[i][k] = nil;
      _slotCb[i][k] = nil;
    }
    _uniformRing[i] = nil;
  }
  _ephemeralAlloc = nil;
  _ephemeralCb = nil;
  _syncAlloc = nil;
  _syncCb = nil;
  _vertArgTable = nil;
  _fragArgTable = nil;
  _compArgTable = nil;
  _bridgeEvent = nil;
}
#endif

#pragma mark - Residency & Lifetime

- (void)trackAllocation:(nullable id)allocation {
  if (atomic_load(&_shutDown) || !atomic_load(&_metal4Active) || allocation == nil) return;
#if LIBRETRO_HAVE_MTL4_SDK
  if (@available(iOS 26.0, *)) {
    if ([allocation conformsToProtocol:@protocol(MTLTexture)]) {
      if ([(id<MTLTexture>)allocation storageMode] == MTLStorageModeMemoryless) return;
    }
    if ([allocation conformsToProtocol:@protocol(MTLAllocation)]) {
      os_unfair_lock_lock(&_resLock);
      if (_resSet != nil) {
        [(id<MTLResidencySet>)_resSet addAllocation:(id<MTLAllocation>)allocation];
        _resDirty = YES;
      }
      os_unfair_lock_unlock(&_resLock);
    }
  }
#endif
}

- (void)retireAllocation:(nullable id)allocation {
  if (atomic_load(&_shutDown) || !atomic_load(&_metal4Active) || allocation == nil) return;
  if ([allocation conformsToProtocol:@protocol(MTLTexture)]) {
    if ([(id<MTLTexture>)allocation storageMode] == MTLStorageModeMemoryless) return;
  }
  os_unfair_lock_lock(&_resLock);
  if (_resSet != nil) {
    [_pendingRetire addObject:allocation];
  }
  os_unfair_lock_unlock(&_resLock);
}

- (void)ensureExternalAllocationResident:(nullable id)allocation {
  if (atomic_load(&_shutDown) || !atomic_load(&_metal4Active) || allocation == nil) return;
#if LIBRETRO_HAVE_MTL4_SDK
  if (@available(iOS 26.0, *)) {
    if ([allocation conformsToProtocol:@protocol(MTLTexture)]) {
      if ([(id<MTLTexture>)allocation storageMode] == MTLStorageModeMemoryless) return;
    }
    if (![allocation conformsToProtocol:@protocol(MTLAllocation)]) return;
    os_unfair_lock_lock(&_resLock);
    if (_resSet != nil && ![_externalResidentSet containsObject:allocation]) {
      if (_externalResident.count >= LIBRETRO_M4_MAX_EXTERNAL_RESIDENT) {
        id oldest = _externalResident.firstObject;
        if (oldest != nil) {
          [_externalResident removeObjectAtIndex:0];
          [_externalResidentSet removeObject:oldest];
          [_pendingRetire addObject:oldest];
        }
      }
      [_externalResident addObject:allocation];
      [_externalResidentSet addObject:allocation];
      [(id<MTLResidencySet>)_resSet addAllocation:(id<MTLAllocation>)allocation];
      _resDirty = YES;
    }
    os_unfair_lock_unlock(&_resLock);
  }
#endif
}

- (void)retireExternalAllocations {
  if (atomic_load(&_shutDown) || !atomic_load(&_metal4Active)) return;
  os_unfair_lock_lock(&_resLock);
  if (_externalResident.count > 0) {
    [_pendingRetire addObjectsFromArray:_externalResident];
    [_externalResident removeAllObjects];
    [_externalResidentSet removeAllObjects];
  }
  os_unfair_lock_unlock(&_resLock);
}

- (void)attachLayerResidency:(nullable CAMetalLayer *)layer {
  if (atomic_load(&_shutDown) || !atomic_load(&_metal4Active)) return;
#if LIBRETRO_HAVE_MTL4_SDK
  if (@available(iOS 26.0, *)) {
    id<MTLResidencySet> newSet =
        (layer != nil && [layer respondsToSelector:@selector(residencySet)]) ? layer.residencySet : nil;
    os_unfair_lock_lock(&_commitLock);
    id<MTL4CommandQueue> q = (id<MTL4CommandQueue>)_q4;
    if (q != nil && newSet != _attachedLayerResSet) {
      if (_attachedLayerResSet != nil) {
        [q removeResidencySet:(id<MTLResidencySet>)_attachedLayerResSet];
      }
      if (newSet != nil) {
        [q addResidencySet:newSet];
      }
      _attachedLayerResSet = newSet;
    }
    os_unfair_lock_unlock(&_commitLock);
  }
#endif
}

- (void)detachLayerResidency {
#if LIBRETRO_HAVE_MTL4_SDK
  if (@available(iOS 26.0, *)) {
    os_unfair_lock_lock(&_commitLock);
    if (_q4 != nil && _attachedLayerResSet != nil) {
      [(id<MTL4CommandQueue>)_q4 removeResidencySet:(id<MTLResidencySet>)_attachedLayerResSet];
    }
    _attachedLayerResSet = nil;
    os_unfair_lock_unlock(&_commitLock);
  }
#endif
}

- (void)commitResidencyIfDirtyLocked {
#if LIBRETRO_HAVE_MTL4_SDK
  if (@available(iOS 26.0, *)) {
    os_unfair_lock_lock(&_resLock);
    if (_resDirty && _resSet != nil) {
      [(id<MTLResidencySet>)_resSet commit];
      _resDirty = NO;
    }
    os_unfair_lock_unlock(&_resLock);
  }
#endif
}

- (NSArray *)takePendingRetireBatch {
  os_unfair_lock_lock(&_resLock);
  NSArray *batch = _pendingRetire.count > 0 ? [_pendingRetire copy] : @[];
  if (_pendingRetire.count > 0) [_pendingRetire removeAllObjects];
  os_unfair_lock_unlock(&_resLock);
  return batch;
}

- (void)removeRetiredAllocations:(NSArray *)batch {
  if (!atomic_load(&_metal4Active) || batch.count == 0) return;
#if LIBRETRO_HAVE_MTL4_SDK
  if (@available(iOS 26.0, *)) {
    os_unfair_lock_lock(&_resLock);
    id<MTLResidencySet> rs = (id<MTLResidencySet>)_resSet;
    if (rs != nil) {
      for (id obj in batch) {
        if ([obj conformsToProtocol:@protocol(MTLAllocation)]) {
          [rs removeAllocation:(id<MTLAllocation>)obj];
          _resDirty = YES;
        }
      }
    }
    os_unfair_lock_unlock(&_resLock);
  }
#endif
}

- (void)noteMetal4FeedbackError:(NSString *)kind error:(NSError *)error {
  const uint32_t consec = atomic_fetch_add(&_consecutiveCommitErrors, 1u) + 1u;
  atomic_store(&_needResidencyRefresh, true);
  const uint32_t logged = atomic_fetch_add(&_loggedCommitErrors, 1u);
  if (logged < 5u) {
    void (^diag)(NSString *) = self.diagnosticHandler;
    if (diag != nil) {
      diag([NSString stringWithFormat:@"[rb-metal4][err] kind=%@ consec=%u domain=%@ code=%ld desc=%@",
                                      kind ?: @"commit", consec, error.domain ?: @"unknown", (long)error.code,
                                      error.localizedDescription ?: @"none"]);
    }
  }
}

- (void)recoverFromPersistentMetal4Fault {
  if (!atomic_load(&_metal4Active)) return;
  [self waitIdleSync];
  if ([self queue3] == nil) {
    atomic_store(&_consecutiveCommitErrors, 0u);
    return;
  }
  atomic_store(&_metal4Active, false);
  _activeCb4 = nil;
  _ephemeralAlloc = nil;
  _ephemeralCb = nil;
  _frameCmdOpen = NO;
  _frameCbIndex = 0;
  _needConsumerBarrier = NO;
  atomic_store(&_consecutiveCommitErrors, 0u);
  void (^diag)(NSString *) = self.diagnosticHandler;
  if (diag != nil) {
    diag(@"[rb-metal4][recovery] switched to metal3 fallback after repeated MTL4CommitFeedback errors");
  }
}

#pragma mark - Frame Lifecycle

- (uint64_t)allocUniform:(const void *)data bytes:(size_t)bytes {
  if (!atomic_load(&_metal4Active) || data == NULL || bytes == 0) return 0;
  id<MTLBuffer> buf = _uniformRing[_activeSlot];
  if (buf == nil) return 0;
  const uint32_t aligned = (uint32_t)((bytes + (LIBRETRO_M4_UNIFORM_ALIGN - 1u)) & ~(LIBRETRO_M4_UNIFORM_ALIGN - 1u));
  if ((size_t)_uniformCursor + aligned > LIBRETRO_M4_UNIFORM_RING_BYTES) {
    _uniformCursor = 0;
  }
  const uint32_t offset = _uniformCursor;
  memcpy((uint8_t *)buf.contents + offset, data, bytes);
  _uniformCursor = offset + aligned;
  return buf.gpuAddress + (uint64_t)offset;
}

- (void)beginFrameSlot:(uint32_t)slotIndex {
  if (atomic_load(&_shutDown)) return;
  if (atomic_load(&_metal4Active)) {
    if (atomic_exchange(&_needResidencyRefresh, false)) {
      os_unfair_lock_lock(&_resLock);
      _resDirty = YES;
      os_unfair_lock_unlock(&_resLock);
    }
    if (atomic_load(&_consecutiveCommitErrors) >= 3u) {
      [self recoverFromPersistentMetal4Fault];
    }
  }
  _activeSlot = slotIndex % LIBRETRO_M4_IN_FLIGHT;
  atomic_store(&_slotAccumGpuUs[_activeSlot], 0ull);
  _frameCbIndex = 0;
  _uniformCursor = 0;
  _pendingDrawableCount = 0;
  _needConsumerBarrier = NO;
}

- (BOOL)ensureFrameCommandBuffer {
  if (atomic_load(&_shutDown)) return NO;
  if (_frameCmdOpen) return YES;
  if (atomic_load(&_metal4Active)) {
#if LIBRETRO_HAVE_MTL4_SDK
    if (@available(iOS 26.0, *)) {
      id<MTL4CommandAllocator> alloc = nil;
      id<MTL4CommandBuffer> cb = nil;
      if (_frameCbIndex < LIBRETRO_M4_MAX_CBS) {
        if (_slotAlloc[_activeSlot][_frameCbIndex] == nil) {
          NSError *ae = nil;
          _slotAlloc[_activeSlot][_frameCbIndex] =
              [_device newCommandAllocatorWithDescriptor:[MTL4CommandAllocatorDescriptor new] error:&ae];
        }
        if (_slotCb[_activeSlot][_frameCbIndex] == nil) {
          _slotCb[_activeSlot][_frameCbIndex] = [_device newCommandBuffer];
        }
        alloc = (id<MTL4CommandAllocator>)_slotAlloc[_activeSlot][_frameCbIndex];
        cb = (id<MTL4CommandBuffer>)_slotCb[_activeSlot][_frameCbIndex];
        _ephemeralAlloc = nil;
        _ephemeralCb = nil;
      } else {
        NSError *ae = nil;
        alloc = [_device newCommandAllocatorWithDescriptor:[MTL4CommandAllocatorDescriptor new] error:&ae];
        cb = [_device newCommandBuffer];
        _ephemeralAlloc = alloc;
        _ephemeralCb = cb;
      }
      if (alloc == nil || cb == nil) return NO;
      [alloc reset];
      [cb beginCommandBufferWithAllocator:alloc];
      _activeCb4 = cb;
      _frameCmdOpen = YES;
      return YES;
    }
#endif
    return NO;
  }
  id<MTLCommandQueue> q3 = [self queue3];
  if (q3 == nil) return NO;
  _activeCb3 = [q3 commandBuffer];
  _frameCmdOpen = (_activeCb3 != nil);
  return _frameCmdOpen;
}

- (void)markConsumerBarrierNeeded {
  _needConsumerBarrier = YES;
}

#pragma mark - Unified Encoders

- (void)encodeCopyFromBuffer:(id<MTLBuffer>)source
                sourceOffset:(NSUInteger)sourceOffset
           sourceBytesPerRow:(NSUInteger)sourceBytesPerRow
                  sourceSize:(MTLSize)sourceSize
                   toTexture:(id<MTLTexture>)destination {
  if (source == nil || destination == nil || sourceSize.width == 0 || sourceSize.height == 0 ||
      ![self ensureFrameCommandBuffer]) {
    return;
  }
  if (atomic_load(&_metal4Active)) {
#if LIBRETRO_HAVE_MTL4_SDK
    if (@available(iOS 26.0, *)) {
      id<MTL4ComputeCommandEncoder> ce = [(id<MTL4CommandBuffer>)_activeCb4 computeCommandEncoder];
      if (_needConsumerBarrier) {
        [ce barrierAfterQueueStages:MTLStageAll
                       beforeStages:(MTLStageBlit | MTLStageDispatch)
                  visibilityOptions:MTL4VisibilityOptionDevice];
        _needConsumerBarrier = NO;
      }
      [ce copyFromBuffer:source
            sourceOffset:sourceOffset
       sourceBytesPerRow:sourceBytesPerRow
     sourceBytesPerImage:sourceBytesPerRow * sourceSize.height
              sourceSize:sourceSize
               toTexture:destination
        destinationSlice:0
        destinationLevel:0
       destinationOrigin:MTLOriginMake(0, 0, 0)];
      [ce barrierAfterStages:MTLStageBlit
           beforeQueueStages:(MTLStageVertex | MTLStageFragment | MTLStageDispatch | MTLStageBlit)
           visibilityOptions:MTL4VisibilityOptionDevice];
      [ce endEncoding];
      return;
    }
#endif
    return;
  }
  id<MTLBlitCommandEncoder> blit = [_activeCb3 blitCommandEncoder];
  [blit copyFromBuffer:source
          sourceOffset:sourceOffset
     sourceBytesPerRow:sourceBytesPerRow
   sourceBytesPerImage:sourceBytesPerRow * sourceSize.height
            sourceSize:sourceSize
             toTexture:destination
      destinationSlice:0
      destinationLevel:0
     destinationOrigin:MTLOriginMake(0, 0, 0)];
  [blit endEncoding];
}

- (void)encodeCopyFromTexture:(id<MTLTexture>)source
                    toTexture:(id<MTLTexture>)destination
                         size:(MTLSize)size {
  if (source == nil || destination == nil || size.width == 0 || size.height == 0 ||
      ![self ensureFrameCommandBuffer]) {
    return;
  }
  if (atomic_load(&_metal4Active)) {
#if LIBRETRO_HAVE_MTL4_SDK
    if (@available(iOS 26.0, *)) {
      id<MTL4ComputeCommandEncoder> ce = [(id<MTL4CommandBuffer>)_activeCb4 computeCommandEncoder];
      if (_needConsumerBarrier) {
        [ce barrierAfterQueueStages:MTLStageAll
                       beforeStages:(MTLStageBlit | MTLStageDispatch)
                  visibilityOptions:MTL4VisibilityOptionDevice];
        _needConsumerBarrier = NO;
      }
      [ce copyFromTexture:source
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:size
                toTexture:destination
         destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake(0, 0, 0)];
      [ce barrierAfterStages:MTLStageBlit
           beforeQueueStages:(MTLStageVertex | MTLStageFragment | MTLStageDispatch | MTLStageBlit)
           visibilityOptions:MTL4VisibilityOptionDevice];
      [ce endEncoding];
      return;
    }
#endif
    return;
  }
  id<MTLBlitCommandEncoder> blit = [_activeCb3 blitCommandEncoder];
  [blit copyFromTexture:source
            sourceSlice:0
            sourceLevel:0
           sourceOrigin:MTLOriginMake(0, 0, 0)
             sourceSize:size
              toTexture:destination
       destinationSlice:0
       destinationLevel:0
      destinationOrigin:MTLOriginMake(0, 0, 0)];
  [blit endEncoding];
}

- (void)encodeClearTexture:(id<MTLTexture>)texture
                     color:(MTLClearColor)color
         isDisplayDrawable:(BOOL)isDisplayDrawable {
  if (texture == nil || ![self ensureFrameCommandBuffer]) return;
  if (atomic_load(&_metal4Active)) {
#if LIBRETRO_HAVE_MTL4_SDK
    if (@available(iOS 26.0, *)) {
      MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
      rp.colorAttachments[0].texture = texture;
      rp.colorAttachments[0].loadAction = MTLLoadActionClear;
      rp.colorAttachments[0].clearColor = color;
      rp.colorAttachments[0].storeAction = MTLStoreActionStore;
      id<MTL4RenderCommandEncoder> enc = [(id<MTL4CommandBuffer>)_activeCb4 renderCommandEncoderWithDescriptor:rp];
      if (!isDisplayDrawable) {
        [enc barrierAfterStages:MTLStageFragment
              beforeQueueStages:(MTLStageVertex | MTLStageFragment | MTLStageDispatch | MTLStageBlit)
              visibilityOptions:MTL4VisibilityOptionDevice];
      }
      [enc endEncoding];
      return;
    }
#endif
    return;
  }
  MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
  rp.colorAttachments[0].texture = texture;
  rp.colorAttachments[0].loadAction = MTLLoadActionClear;
  rp.colorAttachments[0].clearColor = color;
  rp.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> enc = [_activeCb3 renderCommandEncoderWithDescriptor:rp];
  [enc endEncoding];
}

- (BOOL)encodeRenderPassToTexture:(id<MTLTexture>)target
                       loadAction:(MTLLoadAction)loadAction
                       clearColor:(MTLClearColor)clearColor
                  isFinalDrawable:(BOOL)isFinalDrawable
                            draws:(void (^)(LibretroMetalRenderEncoder *encoder))draws {
  if (target == nil || draws == nil || ![self ensureFrameCommandBuffer]) return NO;
  if (atomic_load(&_metal4Active)) {
#if LIBRETRO_HAVE_MTL4_SDK
    if (@available(iOS 26.0, *)) {
      MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
      rp.colorAttachments[0].texture = target;
      rp.colorAttachments[0].loadAction = loadAction;
      rp.colorAttachments[0].clearColor = clearColor;
      rp.colorAttachments[0].storeAction = MTLStoreActionStore;
      id<MTL4RenderCommandEncoder> enc4 = [(id<MTL4CommandBuffer>)_activeCb4 renderCommandEncoderWithDescriptor:rp];
      if (enc4 == nil) return NO;
      if (_needConsumerBarrier) {
        [enc4 barrierAfterQueueStages:MTLStageAll
                         beforeStages:(MTLStageVertex | MTLStageFragment)
                    visibilityOptions:MTL4VisibilityOptionDevice];
        _needConsumerBarrier = NO;
      }
      LibretroMetalRenderEncoder *wrapper =
          [[LibretroMetalRenderEncoder alloc] initWithMetal4Encoder:enc4
                                                       vertArgTable:_vertArgTable
                                                       fragArgTable:_fragArgTable
                                                      uniformBuffer:_uniformRing[_activeSlot]
                                                      uniformCursor:&_uniformCursor];
      draws(wrapper);
      if (!isFinalDrawable) {
        [enc4 barrierAfterStages:MTLStageFragment
               beforeQueueStages:(MTLStageVertex | MTLStageFragment | MTLStageDispatch | MTLStageBlit)
               visibilityOptions:MTL4VisibilityOptionDevice];
      }
      [enc4 endEncoding];
      return YES;
    }
#endif
    return NO;
  }
  MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
  rp.colorAttachments[0].texture = target;
  rp.colorAttachments[0].loadAction = loadAction;
  rp.colorAttachments[0].clearColor = clearColor;
  rp.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> enc3 = [_activeCb3 renderCommandEncoderWithDescriptor:rp];
  if (enc3 == nil) return NO;
  LibretroMetalRenderEncoder *wrapper = [[LibretroMetalRenderEncoder alloc] initWithMetal3Encoder:enc3];
  draws(wrapper);
  [enc3 endEncoding];
  return YES;
}

- (void)encodeFiOpticalFlowWithPyramidPSO:(id<MTLComputePipelineState>)pyramidPSO
                                coarsePSO:(nullable id<MTLComputePipelineState>)coarsePSO
                                  finePSO:(nullable id<MTLComputePipelineState>)finePSO
                              upsamplePSO:(nullable id<MTLComputePipelineState>)upsamplePSO
                                   curSrc:(id<MTLTexture>)curSrc
                                 curColor:(id<MTLTexture>)curColor
                                  curFine:(id<MTLTexture>)curFine
                                curCoarse:(id<MTLTexture>)curCoarse
                                 prevFine:(nullable id<MTLTexture>)prevFine
                               prevCoarse:(nullable id<MTLTexture>)prevCoarse
                                prev2Fine:(nullable id<MTLTexture>)prev2Fine
                                motionTex:(nullable id<MTLTexture>)motionTex
                              coarseMvBuf:(nullable id<MTLBuffer>)coarseMvBuf
                                fineMvBuf:(nullable id<MTLBuffer>)fineMvBuf
                              countersBuf:(nullable id<MTLBuffer>)countersBuf
                              sceneCutBuf:(nullable id<MTLBuffer>)sceneCutBuf
                            pyramidParams:(LibretroFiPyramidParams)pyramidParams
                             coarseParams:(LibretroFiMatchParams)coarseParams
                               fineParams:(LibretroFiMatchParams)fineParams
                           upsampleParams:(LibretroFiUpsampleParams)upsampleParams
                                 doMotion:(BOOL)doMotion {
  if (pyramidPSO == nil || curSrc == nil || curColor == nil || curFine == nil || curCoarse == nil ||
      ![self ensureFrameCommandBuffer]) {
    return;
  }
  const MTLSize fineGroups = MTLSizeMake((pyramidParams.fineW + 15u) / 16u, (pyramidParams.fineH + 15u) / 16u, 1u);
  const BOOL runMotion = doMotion && coarsePSO != nil && finePSO != nil && upsamplePSO != nil && prevFine != nil &&
                         prevCoarse != nil && motionTex != nil && coarseMvBuf != nil && fineMvBuf != nil &&
                         countersBuf != nil && sceneCutBuf != nil;
  id<MTLTexture> safePrev2 = prev2Fine ?: prevFine;

  if (atomic_load(&_metal4Active)) {
#if LIBRETRO_HAVE_MTL4_SDK
    if (@available(iOS 26.0, *)) {
      id<MTL4ComputeCommandEncoder> ce = [(id<MTL4CommandBuffer>)_activeCb4 computeCommandEncoder];
      if (_needConsumerBarrier) {
        [ce barrierAfterQueueStages:MTLStageAll
                       beforeStages:(MTLStageDispatch | MTLStageBlit)
                  visibilityOptions:MTL4VisibilityOptionDevice];
        _needConsumerBarrier = NO;
      }
      id<MTL4ArgumentTable> ct = (id<MTL4ArgumentTable>)_compArgTable;
      [ce setArgumentTable:ct];

      // Step 1: Adaptive color + fine/coarse luma pyramid.
      const uint64_t pyrAddr = [self allocUniform:&pyramidParams bytes:sizeof(pyramidParams)];
      [ce setComputePipelineState:pyramidPSO];
      [ct setTexture:curSrc.gpuResourceID atIndex:0];
      [ct setTexture:curFine.gpuResourceID atIndex:1];
      [ct setTexture:curCoarse.gpuResourceID atIndex:2];
      [ct setTexture:curColor.gpuResourceID atIndex:3];
      [ct setAddress:pyrAddr atIndex:0];
      [ce dispatchThreadgroups:fineGroups threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

      if (runMotion) {
        const uint64_t coarseAddr = [self allocUniform:&coarseParams bytes:sizeof(coarseParams)];
        const uint64_t fineAddr = [self allocUniform:&fineParams bytes:sizeof(fineParams)];
        const uint64_t upAddr = [self allocUniform:&upsampleParams bytes:sizeof(upsampleParams)];

        [ce fillBuffer:countersBuf range:NSMakeRange(0, 16) value:0];
        [ce barrierAfterEncoderStages:(MTLStageDispatch | MTLStageBlit)
                  beforeEncoderStages:MTLStageDispatch
                    visibilityOptions:MTL4VisibilityOptionDevice];

        // Step 2: Coarse 8x8 search.
        [ce setComputePipelineState:coarsePSO];
        [ct setTexture:curCoarse.gpuResourceID atIndex:0];
        [ct setTexture:prevCoarse.gpuResourceID atIndex:1];
        [ct setAddress:coarseAddr atIndex:0];
        [ct setAddress:coarseMvBuf.gpuAddress atIndex:1];
        [ce dispatchThreadgroups:MTLSizeMake(coarseParams.blockGridX, coarseParams.blockGridY, 1)
           threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch
                  beforeEncoderStages:MTLStageDispatch
                    visibilityOptions:MTL4VisibilityOptionDevice];

        // Step 3: Fine 8x8 refinement + scene-cut / flicker counters.
        [ce setComputePipelineState:finePSO];
        [ct setTexture:curFine.gpuResourceID atIndex:0];
        [ct setTexture:prevFine.gpuResourceID atIndex:1];
        [ct setAddress:fineAddr atIndex:0];
        [ct setAddress:coarseMvBuf.gpuAddress atIndex:1];
        [ct setAddress:fineMvBuf.gpuAddress atIndex:2];
        [ct setAddress:countersBuf.gpuAddress atIndex:3];
        [ce dispatchThreadgroups:MTLSizeMake(fineParams.blockGridX, fineParams.blockGridY, 1)
           threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch
                  beforeEncoderStages:MTLStageDispatch
                    visibilityOptions:MTL4VisibilityOptionDevice];

        // Step 4: Bilinear MV upsample + 3-frame 2D flicker guard + scene_cut verdict.
        [ce setComputePipelineState:upsamplePSO];
        [ct setAddress:fineMvBuf.gpuAddress atIndex:0];
        [ct setAddress:countersBuf.gpuAddress atIndex:1];
        [ct setAddress:sceneCutBuf.gpuAddress atIndex:2];
        [ct setAddress:upAddr atIndex:3];
        [ct setTexture:motionTex.gpuResourceID atIndex:0];
        [ct setTexture:curFine.gpuResourceID atIndex:1];
        [ct setTexture:prevFine.gpuResourceID atIndex:2];
        [ct setTexture:safePrev2.gpuResourceID atIndex:3];
        [ce dispatchThreadgroups:fineGroups threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
      }

      [ce barrierAfterStages:(MTLStageDispatch | MTLStageBlit)
           beforeQueueStages:(MTLStageVertex | MTLStageFragment | MTLStageDispatch | MTLStageBlit)
           visibilityOptions:MTL4VisibilityOptionDevice];
      [ce endEncoding];
      return;
    }
#endif
    return;
  }

  if (runMotion) {
    id<MTLBlitCommandEncoder> blit = [_activeCb3 blitCommandEncoder];
    [blit fillBuffer:countersBuf range:NSMakeRange(0, 16) value:0];
    [blit endEncoding];
  }
  id<MTLComputeCommandEncoder> ce = [_activeCb3 computeCommandEncoder];
  [ce setComputePipelineState:pyramidPSO];
  [ce setTexture:curSrc atIndex:0];
  [ce setTexture:curFine atIndex:1];
  [ce setTexture:curCoarse atIndex:2];
  [ce setTexture:curColor atIndex:3];
  [ce setBytes:&pyramidParams length:sizeof(pyramidParams) atIndex:0];
  [ce dispatchThreadgroups:fineGroups threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
  if (runMotion) {
    [ce setComputePipelineState:coarsePSO];
    [ce setTexture:curCoarse atIndex:0];
    [ce setTexture:prevCoarse atIndex:1];
    [ce setBytes:&coarseParams length:sizeof(coarseParams) atIndex:0];
    [ce setBuffer:coarseMvBuf offset:0 atIndex:1];
    [ce dispatchThreadgroups:MTLSizeMake(coarseParams.blockGridX, coarseParams.blockGridY, 1)
       threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

    [ce setComputePipelineState:finePSO];
    [ce setTexture:curFine atIndex:0];
    [ce setTexture:prevFine atIndex:1];
    [ce setBytes:&fineParams length:sizeof(fineParams) atIndex:0];
    [ce setBuffer:coarseMvBuf offset:0 atIndex:1];
    [ce setBuffer:fineMvBuf offset:0 atIndex:2];
    [ce setBuffer:countersBuf offset:0 atIndex:3];
    [ce dispatchThreadgroups:MTLSizeMake(fineParams.blockGridX, fineParams.blockGridY, 1)
       threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

    [ce setComputePipelineState:upsamplePSO];
    [ce setBuffer:fineMvBuf offset:0 atIndex:0];
    [ce setBuffer:countersBuf offset:0 atIndex:1];
    [ce setBuffer:sceneCutBuf offset:0 atIndex:2];
    [ce setBytes:&upsampleParams length:sizeof(upsampleParams) atIndex:3];
    [ce setTexture:motionTex atIndex:0];
    [ce setTexture:curFine atIndex:1];
    [ce setTexture:prevFine atIndex:2];
    [ce setTexture:safePrev2 atIndex:3];
    [ce dispatchThreadgroups:fineGroups threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
  }
  [ce endEncoding];
}

- (BOOL)runMetal3BridgeBlock:(BOOL (^)(id<MTLCommandBuffer> commandBuffer3))block {
  if (block == nil || ![self ensureFrameCommandBuffer]) return NO;
  if (!atomic_load(&_metal4Active)) {
    return block(_activeCb3);
  }
#if LIBRETRO_HAVE_MTL4_SDK
  if (@available(iOS 26.0, *)) {
    id<MTLCommandQueue> q3 = [self queue3];
    if (q3 == nil || _bridgeEvent == nil || _q4 == nil) return NO;

    id<MTL4CommandBuffer> primaryCb = (id<MTL4CommandBuffer>)_activeCb4;
    id keepAlloc = _ephemeralAlloc;
    id keepCb = _ephemeralCb;
    _activeCb4 = nil;
    _ephemeralAlloc = nil;
    _ephemeralCb = nil;
    _frameCmdOpen = NO;
    [primaryCb endCommandBuffer];

    const uint64_t v1 = atomic_fetch_add(&_bridgeEventVal, 2u) + 1u;
    const uint64_t v2 = v1 + 1u;
    NSArray *retireBatch = [self takePendingRetireBatch];
    dispatch_group_t fbGroup = _feedbackGroup;
    MTL4CommitOptions *opts = nil;
    if (retireBatch.count > 0 || keepAlloc != nil || keepCb != nil) {
      opts = [MTL4CommitOptions new];
      __weak LibretroMetal4Runtime *weakSelf = self;
      [opts addFeedbackHandler:^(__unused id<MTL4CommitFeedback> fb) {
        (void)keepAlloc;
        (void)keepCb;
        if (retireBatch.count > 0) [weakSelf removeRetiredAllocations:retireBatch];
        if (fbGroup != nil) dispatch_group_leave(fbGroup);
      }];
    }

    os_unfair_lock_lock(&_commitLock);
    id<MTL4CommandQueue> q = (id<MTL4CommandQueue>)_q4;
    if (q == nil) {
      os_unfair_lock_unlock(&_commitLock);
      return NO;
    }
    if (opts != nil && fbGroup != nil) dispatch_group_enter(fbGroup);
    [self commitResidencyIfDirtyLocked];
    id<MTL4CommandBuffer> cbs[1] = {primaryCb};
    [q commit:cbs count:1 options:opts];
    [q signalEvent:_bridgeEvent value:v1];
    os_unfair_lock_unlock(&_commitLock);

    id<MTLCommandBuffer> cb3 = [q3 commandBuffer];
    if (cb3 == nil) return NO;
    [cb3 encodeWaitForEvent:_bridgeEvent value:v1];
    const BOOL handled = block(cb3);
    [cb3 encodeSignalEvent:_bridgeEvent value:v2];
    if (fbGroup != nil) {
      dispatch_group_enter(fbGroup);
      [cb3 addCompletedHandler:^(__unused id<MTLCommandBuffer> completed) {
        dispatch_group_leave(fbGroup);
      }];
    }
    [cb3 commit];

    os_unfair_lock_lock(&_commitLock);
    if (_q4 != nil) {
      [(id<MTL4CommandQueue>)_q4 waitForEvent:_bridgeEvent value:v2];
    }
    os_unfair_lock_unlock(&_commitLock);

    _frameCbIndex++;
    _needConsumerBarrier = YES;
    [self ensureFrameCommandBuffer];
    return handled;
  }
#endif
  return NO;
}

#pragma mark - MetalFX Spatial & Frame Interpolation

- (nullable id)createMetalFXSpatialScalerWithInputWidth:(NSUInteger)inputWidth
                                            inputHeight:(NSUInteger)inputHeight
                                            outputWidth:(NSUInteger)outputWidth
                                           outputHeight:(NSUInteger)outputHeight
                                            pixelFormat:(MTLPixelFormat)pixelFormat
                                                    hdr:(BOOL)hdr
                                        outColorUsage:(MTLTextureUsage *_Nullable)outColorUsage
                                       outOutputUsage:(MTLTextureUsage *_Nullable)outOutputUsage {
  if (outColorUsage != NULL) *outColorUsage = MTLTextureUsageShaderRead;
  if (outOutputUsage != NULL) *outOutputUsage = MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
#if LIBRETRO_HAS_METALFX_HEADER
  if (@available(iOS 16.0, macOS 13.0, *)) {
    LibretroEnsureMetalFXLoaded();
    Class descriptorClass = NSClassFromString(@"MTLFXSpatialScalerDescriptor");
    if (descriptorClass == Nil || ![descriptorClass respondsToSelector:@selector(supportsDevice:)] ||
        ![descriptorClass supportsDevice:_device]) {
      return nil;
    }
    MTLFXSpatialScalerDescriptor *desc = [descriptorClass new];
    desc.inputWidth = inputWidth;
    desc.inputHeight = inputHeight;
    desc.outputWidth = outputWidth;
    desc.outputHeight = outputHeight;
    desc.colorTextureFormat = pixelFormat;
    desc.outputTextureFormat = pixelFormat;
    desc.colorProcessingMode =
        hdr ? MTLFXSpatialScalerColorProcessingModeHDR : MTLFXSpatialScalerColorProcessingModePerceptual;

    if (atomic_load(&_metal4Active)) {
#if LIBRETRO_HAVE_MTL4_SDK
      if (@available(iOS 26.0, *)) {
        if (_compiler4 == nil) return nil;
        if (![desc respondsToSelector:@selector(newSpatialScalerWithDevice:compiler:)]) return nil;
        id<MTL4FXSpatialScaler> sc4 =
            [desc newSpatialScalerWithDevice:_device compiler:(id<MTL4Compiler>)_compiler4];
        if (sc4 == nil) return nil;
        id<MTLFence> fence = [_device newFence];
        if (fence == nil) return nil;
        sc4.fence = fence;
        if (outColorUsage != NULL) *outColorUsage = sc4.colorTextureUsage;
        if (outOutputUsage != NULL) *outOutputUsage = sc4.outputTextureUsage;
        return sc4;
      }
#endif
      return nil;
    }
    id<MTLFXSpatialScaler> sc3 = [desc newSpatialScalerWithDevice:_device];
    if (sc3 == nil) return nil;
    if (outColorUsage != NULL) *outColorUsage = sc3.colorTextureUsage;
    if (outOutputUsage != NULL) *outOutputUsage = sc3.outputTextureUsage;
    return sc3;
  }
#endif
  return nil;
}

- (BOOL)encodeMetalFXSpatialScaler:(id)scaler
                             input:(id<MTLTexture>)input
                      contentWidth:(NSUInteger)contentWidth
                     contentHeight:(NSUInteger)contentHeight
                            output:(id<MTLTexture>)output {
  if (scaler == nil || input == nil || output == nil || ![self ensureFrameCommandBuffer]) return NO;
  const NSUInteger clampedW = MIN(contentWidth, input.width);
  const NSUInteger clampedH = MIN(contentHeight, input.height);
  if (atomic_load(&_metal4Active)) {
#if LIBRETRO_HAVE_MTL4_SDK && LIBRETRO_HAS_METALFX_HEADER
    if (@available(iOS 26.0, *)) {
      id<MTL4FXSpatialScaler> sc4 = (id<MTL4FXSpatialScaler>)scaler;
      sc4.colorTexture = input;
      sc4.inputContentWidth = clampedW;
      sc4.inputContentHeight = clampedH;
      sc4.outputTexture = output;
      [sc4 encodeToCommandBuffer:(id<MTL4CommandBuffer>)_activeCb4];
      sc4.colorTexture = nil;
      sc4.outputTexture = nil;
      _needConsumerBarrier = YES;
      return YES;
    }
#endif
    return NO;
  }
#if LIBRETRO_HAS_METALFX_HEADER
  if (@available(iOS 16.0, macOS 13.0, *)) {
    id<MTLFXSpatialScaler> sc3 = (id<MTLFXSpatialScaler>)scaler;
    sc3.colorTexture = input;
    sc3.inputContentWidth = clampedW;
    sc3.inputContentHeight = clampedH;
    sc3.outputTexture = output;
    [sc3 encodeToCommandBuffer:_activeCb3];
    sc3.colorTexture = nil;
    sc3.outputTexture = nil;
    return YES;
  }
#endif
  return NO;
}

- (nullable id)createMetalFXFrameInterpolatorWithInputWidth:(NSUInteger)inputWidth
                                                inputHeight:(NSUInteger)inputHeight
                                                outputWidth:(NSUInteger)outputWidth
                                               outputHeight:(NSUInteger)outputHeight
                                                pixelFormat:(MTLPixelFormat)pixelFormat
                                              outColorUsage:(MTLTextureUsage *_Nullable)outColorUsage
                                             outOutputUsage:(MTLTextureUsage *_Nullable)outOutputUsage
                                              outDepthUsage:(MTLTextureUsage *_Nullable)outDepthUsage
                                             outMotionUsage:(MTLTextureUsage *_Nullable)outMotionUsage
                                                   outFence:(id<MTLFence> _Nullable *_Nullable)outFence {
  if (outColorUsage != NULL) *outColorUsage = MTLTextureUsageShaderRead;
  if (outOutputUsage != NULL) *outOutputUsage = MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
  if (outDepthUsage != NULL) *outDepthUsage = MTLTextureUsageShaderRead;
  if (outMotionUsage != NULL) *outMotionUsage = MTLTextureUsageShaderRead;
  if (outFence != NULL) *outFence = nil;
#if LIBRETRO_HAVE_MTL4_SDK && LIBRETRO_HAS_METALFX_FI_HEADER
  if (@available(iOS 26.0, *)) {
    if (pixelFormat != MTLPixelFormatRGBA8Unorm && pixelFormat != MTLPixelFormatBGRA8Unorm) return nil;
    LibretroEnsureMetalFXLoaded();
    Class descriptorClass = NSClassFromString(@"MTLFXFrameInterpolatorDescriptor");
    if (descriptorClass == Nil || ![descriptorClass respondsToSelector:@selector(supportsDevice:)] ||
        ![descriptorClass supportsDevice:_device]) {
      return nil;
    }
    MTLFXFrameInterpolatorDescriptor *desc = [descriptorClass new];
    desc.colorTextureFormat = pixelFormat;
    desc.outputTextureFormat = pixelFormat;
    desc.depthTextureFormat = MTLPixelFormatR32Float;
    desc.motionTextureFormat = MTLPixelFormatRG16Float;
    desc.inputWidth = inputWidth;
    desc.inputHeight = inputHeight;
    desc.outputWidth = outputWidth;
    desc.outputHeight = outputHeight;

    if (atomic_load(&_metal4Active)) {
      if (_compiler4 == nil || ![descriptorClass respondsToSelector:@selector(supportsMetal4FX:)] ||
          ![descriptorClass supportsMetal4FX:_device]) {
        return nil;
      }
      id<MTL4FXFrameInterpolator> fi4 =
          [desc newFrameInterpolatorWithDevice:_device compiler:(id<MTL4Compiler>)_compiler4];
      if (fi4 == nil) return nil;
      id<MTLFence> fence = [_device newFence];
      if (fence == nil) return nil;
      fi4.fence = fence;
      if (outFence != NULL) *outFence = fence;
      if (outColorUsage != NULL) *outColorUsage = fi4.colorTextureUsage;
      if (outOutputUsage != NULL) *outOutputUsage = fi4.outputTextureUsage;
      if (outDepthUsage != NULL) *outDepthUsage = fi4.depthTextureUsage;
      if (outMotionUsage != NULL) *outMotionUsage = fi4.motionTextureUsage;
      return fi4;
    }
    id<MTLFXFrameInterpolator> fi3 = [desc newFrameInterpolatorWithDevice:_device];
    if (fi3 == nil) return nil;
    if (outColorUsage != NULL) *outColorUsage = fi3.colorTextureUsage;
    if (outOutputUsage != NULL) *outOutputUsage = fi3.outputTextureUsage;
    if (outDepthUsage != NULL) *outDepthUsage = fi3.depthTextureUsage;
    if (outMotionUsage != NULL) *outMotionUsage = fi3.motionTextureUsage;
    return fi3;
  }
#endif
  return nil;
}

- (BOOL)encodeMetalFXFrameInterpolator:(id)interpolator
                              curColor:(id<MTLTexture>)curColor
                             prevColor:(id<MTLTexture>)prevColor
                              depthTex:(id<MTLTexture>)depthTex
                             motionTex:(id<MTLTexture>)motionTex
                                outMid:(id<MTLTexture>)outMid
                                 dtSec:(float)dtSec
                                aspect:(float)aspect
                          resetHistory:(BOOL)resetHistory {
  if (interpolator == nil || curColor == nil || prevColor == nil || depthTex == nil || motionTex == nil ||
      outMid == nil || ![self ensureFrameCommandBuffer]) {
    return NO;
  }
#if LIBRETRO_HAVE_MTL4_SDK && LIBRETRO_HAS_METALFX_FI_HEADER
  if (@available(iOS 26.0, *)) {
    if (atomic_load(&_metal4Active)) {
      id<MTL4FXFrameInterpolator> fi4 = (id<MTL4FXFrameInterpolator>)interpolator;
      fi4.colorTexture = curColor;
      fi4.prevColorTexture = prevColor;
      fi4.depthTexture = depthTex;
      fi4.motionTexture = motionTex;
      fi4.outputTexture = outMid;
      fi4.motionVectorScaleX = 1.0f;
      fi4.motionVectorScaleY = 1.0f;
      fi4.deltaTime = dtSec;
      fi4.nearPlane = 0.1f;
      fi4.farPlane = 1000.0f;
      fi4.fieldOfView = 60.0f;
      fi4.aspectRatio = aspect;
      fi4.jitterOffsetX = 0.0f;
      fi4.jitterOffsetY = 0.0f;
      fi4.depthReversed = NO;
      fi4.shouldResetHistory = resetHistory;
      [fi4 encodeToCommandBuffer:(id<MTL4CommandBuffer>)_activeCb4];
      fi4.colorTexture = nil;
      fi4.prevColorTexture = nil;
      fi4.depthTexture = nil;
      fi4.motionTexture = nil;
      fi4.outputTexture = nil;
      _needConsumerBarrier = YES;
      return YES;
    }
    id<MTLFXFrameInterpolator> fi3 = (id<MTLFXFrameInterpolator>)interpolator;
    fi3.colorTexture = curColor;
    fi3.prevColorTexture = prevColor;
    fi3.depthTexture = depthTex;
    fi3.motionTexture = motionTex;
    fi3.outputTexture = outMid;
    fi3.motionVectorScaleX = 1.0f;
    fi3.motionVectorScaleY = 1.0f;
    fi3.deltaTime = dtSec;
    fi3.nearPlane = 0.1f;
    fi3.farPlane = 1000.0f;
    fi3.fieldOfView = 60.0f;
    fi3.aspectRatio = aspect;
    fi3.jitterOffsetX = 0.0f;
    fi3.jitterOffsetY = 0.0f;
    fi3.depthReversed = NO;
    fi3.shouldResetHistory = resetHistory;
    [fi3 encodeToCommandBuffer:_activeCb3];
    fi3.colorTexture = nil;
    fi3.prevColorTexture = nil;
    fi3.depthTexture = nil;
    fi3.motionTexture = nil;
    fi3.outputTexture = nil;
    return YES;
  }
#endif
  return NO;
}

#pragma mark - Present & Commit

- (void)queueDrawable:(id<CAMetalDrawable>)drawable presentAtTime:(CFTimeInterval)presentAtTime {
  if (drawable == nil) return;
  if (atomic_load(&_metal4Active)) {
    if (_pendingDrawableCount < LIBRETRO_M4_MAX_PENDING_DRAWABLES) {
      _pendingDrawables[_pendingDrawableCount] = drawable;
      _pendingDrawableTimes[_pendingDrawableCount] = presentAtTime;
      _pendingDrawableMinDurations[_pendingDrawableCount] = 0.0;
      _pendingDrawableCount++;
    }
    return;
  }
  if (_activeCb3 != nil) {
    if (presentAtTime > 0.0) {
      [_activeCb3 presentDrawable:drawable atTime:presentAtTime];
    } else {
      [_activeCb3 presentDrawable:drawable];
    }
  }
}

- (void)queueDrawable:(id<CAMetalDrawable>)drawable presentAfterMinimumDuration:(CFTimeInterval)minDuration {
  if (drawable == nil) return;
  if (atomic_load(&_metal4Active)) {
    if (_pendingDrawableCount < LIBRETRO_M4_MAX_PENDING_DRAWABLES) {
      _pendingDrawables[_pendingDrawableCount] = drawable;
      _pendingDrawableTimes[_pendingDrawableCount] = 0.0;
      _pendingDrawableMinDurations[_pendingDrawableCount] = minDuration;
      _pendingDrawableCount++;
    }
    return;
  }
  if (_activeCb3 != nil) {
    if (minDuration > 0.0) {
#if !TARGET_OS_SIMULATOR
      [_activeCb3 presentDrawable:drawable afterMinimumDuration:minDuration];
#else
      [_activeCb3 presentDrawable:drawable];
#endif
    } else {
      [_activeCb3 presentDrawable:drawable];
    }
  }
}

- (void)flushIntermediateCommandBufferWithRetainedObjects:(nullable NSArray *)retainedObjects {
  if (!_frameCmdOpen) return;
  const uint32_t slot = _activeSlot;
  if (atomic_load(&_metal4Active)) {
#if LIBRETRO_HAVE_MTL4_SDK
    if (@available(iOS 26.0, *)) {
      id<MTL4CommandBuffer> cb = (id<MTL4CommandBuffer>)_activeCb4;
      id keepAlloc = _ephemeralAlloc;
      id keepCb = _ephemeralCb;
      _activeCb4 = nil;
      _ephemeralAlloc = nil;
      _ephemeralCb = nil;
      _frameCmdOpen = NO;
      _frameCbIndex++;
      _needConsumerBarrier = YES;
      [cb endCommandBuffer];

      id<CAMetalDrawable> drawables[LIBRETRO_M4_MAX_PENDING_DRAWABLES] = {nil, nil, nil, nil};
      CFTimeInterval times[LIBRETRO_M4_MAX_PENDING_DRAWABLES] = {0, 0, 0, 0};
      CFTimeInterval minDurs[LIBRETRO_M4_MAX_PENDING_DRAWABLES] = {0, 0, 0, 0};
      const uint32_t count = _pendingDrawableCount;
      for (uint32_t i = 0; i < count; ++i) {
        drawables[i] = _pendingDrawables[i];
        times[i] = _pendingDrawableTimes[i];
        minDurs[i] = _pendingDrawableMinDurations[i];
        _pendingDrawables[i] = nil;
        _pendingDrawableTimes[i] = 0.0;
        _pendingDrawableMinDurations[i] = 0.0;
      }
      _pendingDrawableCount = 0;

      NSArray *retireBatch = [self takePendingRetireBatch];
      NSArray *keepAlive = [retainedObjects copy];
      dispatch_group_t fbGroup = _feedbackGroup;
      __weak LibretroMetal4Runtime *weakSelf = self;
      MTL4CommitOptions *opts = [MTL4CommitOptions new];
      [opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
        (void)keepAlive;
        (void)keepAlloc;
        (void)keepCb;
        LibretroMetal4Runtime *owner = weakSelf;
        NSError *fbErr = fb.error;
        if (fbErr != nil) {
          [owner noteMetal4FeedbackError:@"intermediate" error:fbErr];
        } else if (owner != nil) {
          atomic_store(&owner->_consecutiveCommitErrors, 0u);
          if (fb.GPUEndTime > fb.GPUStartTime) {
            const double ms = (fb.GPUEndTime - fb.GPUStartTime) * 1000.0;
            if (ms > 0.0 && isfinite(ms)) {
              atomic_fetch_add(&owner->_slotAccumGpuUs[slot], (uint64_t)llround(ms * 1000.0));
            }
          }
        }
        if (retireBatch.count > 0) {
          [owner removeRetiredAllocations:retireBatch];
        }
        if (fbGroup != nil) dispatch_group_leave(fbGroup);
      }];

      os_unfair_lock_lock(&_commitLock);
      id<MTL4CommandQueue> q = (id<MTL4CommandQueue>)_q4;
      if (q == nil || atomic_load(&_shutDown)) {
        os_unfair_lock_unlock(&_commitLock);
        for (uint32_t i = 0; i < count; ++i) drawables[i] = nil;
        return;
      }
      if (fbGroup != nil) dispatch_group_enter(fbGroup);
      [self commitResidencyIfDirtyLocked];
      for (uint32_t i = 0; i < count; ++i) {
        [q waitForDrawable:drawables[i]];
      }
      id<MTL4CommandBuffer> cbs[1] = {cb};
      [q commit:cbs count:1 options:opts];
      for (uint32_t i = 0; i < count; ++i) {
        [q signalDrawable:drawables[i]];
      }
      os_unfair_lock_unlock(&_commitLock);

      for (uint32_t i = 0; i < count; ++i) {
        if (minDurs[i] > 0.0) {
          [drawables[i] presentAfterMinimumDuration:minDurs[i]];
        } else if (times[i] > 0.0) {
          [drawables[i] presentAtTime:times[i]];
        } else {
          [drawables[i] present];
        }
        drawables[i] = nil;
      }
      return;
    }
#endif
    return;
  }

  id<MTLCommandBuffer> cb = _activeCb3;
  _activeCb3 = nil;
  _frameCmdOpen = NO;
  if (cb == nil) return;
  NSArray *keepAlive = [retainedObjects copy];
  dispatch_group_t fbGroup = _feedbackGroup;
  __weak LibretroMetal4Runtime *weakSelf = self;
  if (fbGroup != nil) dispatch_group_enter(fbGroup);
  [cb addCompletedHandler:^(id<MTLCommandBuffer> completed) {
    (void)keepAlive;
    LibretroMetal4Runtime *owner = weakSelf;
    if (owner != nil && completed.status == MTLCommandBufferStatusCompleted &&
        completed.GPUEndTime > completed.GPUStartTime) {
      const double ms = (completed.GPUEndTime - completed.GPUStartTime) * 1000.0;
      if (ms > 0.0 && isfinite(ms)) {
        atomic_fetch_add(&owner->_slotAccumGpuUs[slot], (uint64_t)llround(ms * 1000.0));
      }
    }
    if (fbGroup != nil) dispatch_group_leave(fbGroup);
  }];
  [cb commit];
}

- (void)commitAsyncWithRetainedObjects:(nullable NSArray *)retainedObjects
                            completion:(nullable void (^)(BOOL ok, double gpuMs, NSError *_Nullable error))completion {
  [self commitAsyncWithRetainedObjects:retainedObjects
                    detailedCompletion:(completion != nil
                                            ? ^(BOOL ok, double totalGpuMs, double finalCbGpuMs, NSError *error) {
                                                (void)finalCbGpuMs;
                                                completion(ok, totalGpuMs, error);
                                              }
                                            : nil)];
}

- (void)commitAsyncWithRetainedObjects:(nullable NSArray *)retainedObjects
                    detailedCompletion:(nullable void (^)(BOOL ok,
                                                          double totalGpuMs,
                                                          double finalCbGpuMs,
                                                          NSError *_Nullable error))completion {
  if (!_frameCmdOpen) {
    if (completion != nil) completion(NO, 0.0, 0.0, nil);
    return;
  }
  const uint32_t slot = _activeSlot;
  if (atomic_load(&_metal4Active)) {
#if LIBRETRO_HAVE_MTL4_SDK
    if (@available(iOS 26.0, *)) {
      id<MTL4CommandBuffer> cb = (id<MTL4CommandBuffer>)_activeCb4;
      id keepAlloc = _ephemeralAlloc;
      id keepCb = _ephemeralCb;
      _activeCb4 = nil;
      _ephemeralAlloc = nil;
      _ephemeralCb = nil;
      _frameCmdOpen = NO;
      _frameCbIndex = 0;
      _needConsumerBarrier = NO;
      [cb endCommandBuffer];

      id<CAMetalDrawable> drawables[LIBRETRO_M4_MAX_PENDING_DRAWABLES] = {nil, nil, nil, nil};
      CFTimeInterval times[LIBRETRO_M4_MAX_PENDING_DRAWABLES] = {0, 0, 0, 0};
      CFTimeInterval minDurs[LIBRETRO_M4_MAX_PENDING_DRAWABLES] = {0, 0, 0, 0};
      const uint32_t count = _pendingDrawableCount;
      for (uint32_t i = 0; i < count; ++i) {
        drawables[i] = _pendingDrawables[i];
        times[i] = _pendingDrawableTimes[i];
        minDurs[i] = _pendingDrawableMinDurations[i];
        _pendingDrawables[i] = nil;
        _pendingDrawableTimes[i] = 0.0;
        _pendingDrawableMinDurations[i] = 0.0;
      }
      _pendingDrawableCount = 0;

      NSArray *retireBatch = [self takePendingRetireBatch];
      NSArray *keepAlive = [retainedObjects copy];
      dispatch_group_t fbGroup = _feedbackGroup;
      __weak LibretroMetal4Runtime *weakSelf = self;
      MTL4CommitOptions *opts = [MTL4CommitOptions new];
      [opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
        (void)keepAlive;
        (void)keepAlloc;
        (void)keepCb;
        LibretroMetal4Runtime *owner = weakSelf;
        NSError *fbErr = fb.error;
        double finalCbGpuMs = 0.0;
        if (fbErr != nil) {
          [owner noteMetal4FeedbackError:@"async" error:fbErr];
        } else {
          if (owner != nil) atomic_store(&owner->_consecutiveCommitErrors, 0u);
          if (fb.GPUEndTime > fb.GPUStartTime) {
            finalCbGpuMs = (fb.GPUEndTime - fb.GPUStartTime) * 1000.0;
          }
        }
        double totalGpuMs = finalCbGpuMs;
        if (owner != nil) {
          const uint64_t priorUs = atomic_exchange(&owner->_slotAccumGpuUs[slot], 0ull);
          totalGpuMs += (double)priorUs / 1000.0;
        }
        if (retireBatch.count > 0) {
          [owner removeRetiredAllocations:retireBatch];
        }
        if (completion != nil) completion(fbErr == nil, totalGpuMs, finalCbGpuMs, fbErr);
        if (fbGroup != nil) dispatch_group_leave(fbGroup);
      }];

      os_unfair_lock_lock(&_commitLock);
      id<MTL4CommandQueue> q = (id<MTL4CommandQueue>)_q4;
      if (q == nil || atomic_load(&_shutDown)) {
        os_unfair_lock_unlock(&_commitLock);
        for (uint32_t i = 0; i < count; ++i) drawables[i] = nil;
        if (completion != nil) completion(NO, 0.0, 0.0, nil);
        return;
      }
      if (fbGroup != nil) dispatch_group_enter(fbGroup);
      [self commitResidencyIfDirtyLocked];
      for (uint32_t i = 0; i < count; ++i) {
        [q waitForDrawable:drawables[i]];
      }
      id<MTL4CommandBuffer> cbs[1] = {cb};
      [q commit:cbs count:1 options:opts];
      for (uint32_t i = 0; i < count; ++i) {
        [q signalDrawable:drawables[i]];
      }
      os_unfair_lock_unlock(&_commitLock);

      for (uint32_t i = 0; i < count; ++i) {
        if (minDurs[i] > 0.0) {
          [drawables[i] presentAfterMinimumDuration:minDurs[i]];
        } else if (times[i] > 0.0) {
          [drawables[i] presentAtTime:times[i]];
        } else {
          [drawables[i] present];
        }
        drawables[i] = nil;
      }
      return;
    }
#endif
    if (completion != nil) completion(NO, 0.0, 0.0, nil);
    return;
  }

  id<MTLCommandBuffer> cb = _activeCb3;
  _activeCb3 = nil;
  _frameCmdOpen = NO;
  if (cb == nil) {
    if (completion != nil) completion(NO, 0.0, 0.0, nil);
    return;
  }
  NSArray *keepAlive = [retainedObjects copy];
  dispatch_group_t fbGroup = _feedbackGroup;
  __weak LibretroMetal4Runtime *weakSelf = self;
  if (fbGroup != nil) dispatch_group_enter(fbGroup);
  [cb addCompletedHandler:^(id<MTLCommandBuffer> completed) {
    (void)keepAlive;
    LibretroMetal4Runtime *owner = weakSelf;
    const BOOL ok = completed.status == MTLCommandBufferStatusCompleted;
    double finalCbGpuMs = 0.0;
    if (ok && completed.GPUEndTime > completed.GPUStartTime) {
      finalCbGpuMs = (completed.GPUEndTime - completed.GPUStartTime) * 1000.0;
    }
    double totalGpuMs = finalCbGpuMs;
    if (owner != nil) {
      const uint64_t priorUs = atomic_exchange(&owner->_slotAccumGpuUs[slot], 0ull);
      totalGpuMs += (double)priorUs / 1000.0;
    }
    if (completion != nil) completion(ok, totalGpuMs, finalCbGpuMs, completed.error);
    if (fbGroup != nil) dispatch_group_leave(fbGroup);
  }];
  [cb commit];
}

- (BOOL)commitSyncWithGpuMs:(double *_Nullable)outGpuMs {
  if (outGpuMs != NULL) *outGpuMs = 0.0;
  if (!_frameCmdOpen) return NO;
  if (atomic_load(&_metal4Active)) {
#if LIBRETRO_HAVE_MTL4_SDK
    if (@available(iOS 26.0, *)) {
      id<MTL4CommandBuffer> cb = (id<MTL4CommandBuffer>)_activeCb4;
      id keepAlloc = _ephemeralAlloc;
      id keepCb = _ephemeralCb;
      _activeCb4 = nil;
      _ephemeralAlloc = nil;
      _ephemeralCb = nil;
      _frameCmdOpen = NO;
      _frameCbIndex = 0;
      _needConsumerBarrier = NO;
      for (uint32_t i = 0; i < _pendingDrawableCount; ++i) {
        _pendingDrawables[i] = nil;
        _pendingDrawableTimes[i] = 0.0;
        _pendingDrawableMinDurations[i] = 0.0;
      }
      _pendingDrawableCount = 0;
      [cb endCommandBuffer];

      const BOOL shuttingDown = atomic_load(&_shutDown);
      NSArray *retireBatch = shuttingDown ? @[] : [self takePendingRetireBatch];
      dispatch_semaphore_t doneSem = dispatch_semaphore_create(0);
      dispatch_group_t fbGroup = _feedbackGroup;
      __block double gpuMs = 0.0;
      __block BOOL ok = NO;
      __weak LibretroMetal4Runtime *weakSelf = shuttingDown ? nil : self;
      MTL4CommitOptions *opts = [MTL4CommitOptions new];
      [opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
        (void)keepAlloc;
        (void)keepCb;
        LibretroMetal4Runtime *owner = weakSelf;
        NSError *fbErr = fb.error;
        if (fbErr != nil) {
          [owner noteMetal4FeedbackError:@"sync" error:fbErr];
        } else {
          ok = YES;
          if (owner != nil) atomic_store(&owner->_consecutiveCommitErrors, 0u);
          if (fb.GPUEndTime > fb.GPUStartTime) {
            gpuMs = (fb.GPUEndTime - fb.GPUStartTime) * 1000.0;
          }
        }
        if (retireBatch.count > 0) {
          [owner removeRetiredAllocations:retireBatch];
        }
        dispatch_semaphore_signal(doneSem);
        if (fbGroup != nil) dispatch_group_leave(fbGroup);
      }];

      os_unfair_lock_lock(&_commitLock);
      id<MTL4CommandQueue> q = (id<MTL4CommandQueue>)_q4;
      if (q == nil) {
        os_unfair_lock_unlock(&_commitLock);
        return NO;
      }
      if (fbGroup != nil) dispatch_group_enter(fbGroup);
      [self commitResidencyIfDirtyLocked];
      id<MTL4CommandBuffer> cbs[1] = {cb};
      [q commit:cbs count:1 options:opts];
      os_unfair_lock_unlock(&_commitLock);

      dispatch_semaphore_wait(doneSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)));
      _uniformCursor = 0;
      if (outGpuMs != NULL) *outGpuMs = gpuMs;
      return ok;
    }
#endif
    return NO;
  }

  id<MTLCommandBuffer> cb = _activeCb3;
  _activeCb3 = nil;
  _frameCmdOpen = NO;
  if (cb == nil) return NO;
  [cb commit];
  [cb waitUntilCompleted];
  const BOOL ok = cb.status == MTLCommandBufferStatusCompleted;
  if (ok && cb.GPUEndTime > cb.GPUStartTime && outGpuMs != NULL) {
    *outGpuMs = (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
  }
  return ok;
}

- (void)waitIdleSync {
  if (_frameCmdOpen) {
    [self commitSyncWithGpuMs:NULL];
  }
  if (atomic_load(&_metal4Active)) {
#if LIBRETRO_HAVE_MTL4_SDK
    if (@available(iOS 26.0, *)) {
      if (_syncAlloc != nil && _syncCb != nil) {
        const BOOL shuttingDown = atomic_load(&_shutDown);
        NSArray *retireBatch = shuttingDown ? @[] : [self takePendingRetireBatch];
        dispatch_semaphore_t doneSem = dispatch_semaphore_create(0);
        dispatch_group_t fbGroup = _feedbackGroup;
        __weak LibretroMetal4Runtime *weakSelf = shuttingDown ? nil : self;
        MTL4CommitOptions *opts = [MTL4CommitOptions new];
        [opts addFeedbackHandler:^(__unused id<MTL4CommitFeedback> fb) {
          if (retireBatch.count > 0) {
            [weakSelf removeRetiredAllocations:retireBatch];
          }
          dispatch_semaphore_signal(doneSem);
          if (fbGroup != nil) dispatch_group_leave(fbGroup);
        }];
        BOOL committed = NO;
        os_unfair_lock_lock(&_commitLock);
        id<MTL4CommandQueue> q = (id<MTL4CommandQueue>)_q4;
        if (q != nil) {
          id<MTL4CommandAllocator> alloc = (id<MTL4CommandAllocator>)_syncAlloc;
          id<MTL4CommandBuffer> cb = (id<MTL4CommandBuffer>)_syncCb;
          [alloc reset];
          [cb beginCommandBufferWithAllocator:alloc];
          [cb endCommandBuffer];
          if (fbGroup != nil) dispatch_group_enter(fbGroup);
          [self commitResidencyIfDirtyLocked];
          id<MTL4CommandBuffer> cbs[1] = {cb};
          [q commit:cbs count:1 options:opts];
          committed = YES;
        }
        os_unfair_lock_unlock(&_commitLock);
        if (committed) {
          dispatch_semaphore_wait(doneSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)));
        }
      }
    }
#endif
  }
  // Ensure every in-flight Metal 4 feedback handler and Metal 3 completion
  // handler has completely returned before teardown releases queues/semaphores.
  if (_feedbackGroup != nil) {
    dispatch_group_wait(_feedbackGroup, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)));
  }
}

@end
