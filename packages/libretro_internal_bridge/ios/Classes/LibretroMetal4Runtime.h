#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <simd/simd.h>

#import "LibretroPostShaders.h"

NS_ASSUME_NONNULL_BEGIN

/// Unified render pass draw helper abstracting Metal 4 (MTL4RenderCommandEncoder
/// + MTL4ArgumentTable + uniform ring) and Metal 3 (MTLRenderCommandEncoder).
@interface LibretroMetalRenderEncoder : NSObject

- (void)setViewport:(MTLViewport)viewport;
- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)pipeline;
- (void)drawQuad:(const simd_float4[_Nonnull 4])quad
        uniforms:(const void *)uniforms
    uniformBytes:(size_t)uniformBytes
        texture0:(nullable id<MTLTexture>)texture0
        texture1:(nullable id<MTLTexture>)texture1
        sampler0:(nullable id<MTLSamplerState>)sampler0
     fragBuffer1:(nullable id<MTLBuffer>)fragBuffer1;

@end

/// Shared Apple Metal 4 runtime (iOS 26+ / MTLGPUFamilyMetal4) with clean
/// automatic Metal 3 fallback (iOS 18-25, Simulator, or persistent MTL4 fault).
///
/// Mirrors the proven Metal 4 lifecycle of native/azahar_metal & native/desmume_metal:
/// - Default MTL4CommandQueue (no custom feedbackQueue) + MTLResidencySet
/// - Triple-buffered MTL4CommandAllocator / MTL4CommandBuffer (+ continuation CB)
/// - Triple-buffered 256B-aligned Uniform Ring Buffer
/// - Persistent MTL4ArgumentTable (vertex, fragment, compute)
/// - Explicit MTL4VisibilityOptionDevice stage barriers
/// - Deferred resource retirement on FIFO MTL4CommitFeedback completion
/// - Exact Metal 4 drawable lifecycle (waitForDrawable -> commit -> signalDrawable -> present)
/// - Cross-queue MTLSharedEvent bridge for Metal 3 NeoSlangRenderer chains
/// - Dynamic MetalFX Spatial (MTL4FX / MTLFX) and Frame Interpolator (MTL4FX / MTLFX)
@interface LibretroMetal4Runtime : NSObject

+ (BOOL)supportsMetal4OnDevice:(nullable id<MTLDevice>)device;
+ (BOOL)supportsMetalFXSpatialOnDevice:(nullable id<MTLDevice>)device;
+ (BOOL)supportsMetalFXFrameInterpolationOnDevice:(nullable id<MTLDevice>)device;

- (nullable instancetype)initWithDevice:(id<MTLDevice>)device;

@property(nonatomic, readonly) id<MTLDevice> device;
/// YES while encoding on Metal 4; NO on Metal 3 fallback or after fault recovery.
@property(atomic, readonly) BOOL metal4Active;
/// Metal 3 command queue (always available on fallback; created lazily for Slang bridge).
@property(nonatomic, readonly, nullable) id<MTLCommandQueue> queue3;
/// Optional diagnostic log callback (fault recovery, Metal 4 status).
@property(atomic, copy, nullable) void (^diagnosticHandler)(NSString *event);
/// Active Metal 3 command buffer while a Metal 3 frame is open (nil on Metal 4).
@property(nonatomic, readonly, nullable) id<MTLCommandBuffer> activeMetal3CommandBuffer;

#pragma mark - Explicit Residency & Lifetime

- (void)trackAllocation:(nullable id)allocation;
- (void)retireAllocation:(nullable id)allocation;
/// Ensures an externally owned texture (OpenGL IOSurface, NeoSlangChain output)
/// is resident in the Metal 4 residency set without per-frame churn.
- (void)ensureExternalAllocationResident:(nullable id)allocation;
/// Retires all externally tracked textures (call on shader reset / GL resize).
- (void)retireExternalAllocations;
/// Attaches (or re-verifies) CAMetalLayer.residencySet onto the Metal 4 queue.
/// Safe to call before every present (handles iPhone <-> external TV moves).
- (void)attachLayerResidency:(nullable CAMetalLayer *)layer;
- (void)detachLayerResidency;

#pragma mark - Frame Lifecycle (Emulation Thread)

- (void)beginFrameSlot:(uint32_t)slotIndex;
- (BOOL)ensureFrameCommandBuffer;
- (void)markConsumerBarrierNeeded;

/// Buffer -> Texture copy (MTL4ComputeCommandEncoder on Metal 4, blit on Metal 3).
- (void)encodeCopyFromBuffer:(id<MTLBuffer>)source
                sourceOffset:(NSUInteger)sourceOffset
           sourceBytesPerRow:(NSUInteger)sourceBytesPerRow
                  sourceSize:(MTLSize)sourceSize
                   toTexture:(id<MTLTexture>)destination;

/// Texture -> Texture copy (full 2D region at origin 0,0).
- (void)encodeCopyFromTexture:(id<MTLTexture>)source
                    toTexture:(id<MTLTexture>)destination
                         size:(MTLSize)size;

/// Clears `texture` to `color`.
- (void)encodeClearTexture:(id<MTLTexture>)texture
                     color:(MTLClearColor)color
         isDisplayDrawable:(BOOL)isDisplayDrawable;

/// Encodes one render pass on `target`, invoking `draws` with a unified encoder.
- (BOOL)encodeRenderPassToTexture:(id<MTLTexture>)target
                       loadAction:(MTLLoadAction)loadAction
                       clearColor:(MTLClearColor)clearColor
                  isFinalDrawable:(BOOL)isFinalDrawable
                            draws:(void (^)(LibretroMetalRenderEncoder *encoder))draws;

/// Encodes the 4-stage optical flow + 2D flicker/scene-cut compute pipeline
/// in a single Metal 4 compute encoder (with intra-encoder barriers) or Metal 3.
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
                                 doMotion:(BOOL)doMotion;

/// Bridges work that strictly requires a Metal 3 id<MTLCommandBuffer> (such as
/// NeoSlangChain) via MTLSharedEvent on Metal 4, or executes inline on Metal 3.
- (BOOL)runMetal3BridgeBlock:(BOOL (^)(id<MTLCommandBuffer> commandBuffer3))block;

#pragma mark - MetalFX Spatial & Frame Interpolation

- (nullable id)createMetalFXSpatialScalerWithInputWidth:(NSUInteger)inputWidth
                                            inputHeight:(NSUInteger)inputHeight
                                            outputWidth:(NSUInteger)outputWidth
                                           outputHeight:(NSUInteger)outputHeight
                                            pixelFormat:(MTLPixelFormat)pixelFormat
                                                    hdr:(BOOL)hdr
                                        outColorUsage:(MTLTextureUsage *_Nullable)outColorUsage
                                       outOutputUsage:(MTLTextureUsage *_Nullable)outOutputUsage;

- (BOOL)encodeMetalFXSpatialScaler:(id)scaler
                             input:(id<MTLTexture>)input
                      contentWidth:(NSUInteger)contentWidth
                     contentHeight:(NSUInteger)contentHeight
                            output:(id<MTLTexture>)output;

- (nullable id)createMetalFXFrameInterpolatorWithInputWidth:(NSUInteger)inputWidth
                                                inputHeight:(NSUInteger)inputHeight
                                                outputWidth:(NSUInteger)outputWidth
                                               outputHeight:(NSUInteger)outputHeight
                                                pixelFormat:(MTLPixelFormat)pixelFormat
                                              outColorUsage:(MTLTextureUsage *_Nullable)outColorUsage
                                             outOutputUsage:(MTLTextureUsage *_Nullable)outOutputUsage
                                              outDepthUsage:(MTLTextureUsage *_Nullable)outDepthUsage
                                             outMotionUsage:(MTLTextureUsage *_Nullable)outMotionUsage
                                                   outFence:(id<MTLFence> _Nullable *_Nullable)outFence;

- (BOOL)encodeMetalFXFrameInterpolator:(id)interpolator
                              curColor:(id<MTLTexture>)curColor
                             prevColor:(id<MTLTexture>)prevColor
                              depthTex:(id<MTLTexture>)depthTex
                             motionTex:(id<MTLTexture>)motionTex
                                outMid:(id<MTLTexture>)outMid
                                 dtSec:(float)dtSec
                                aspect:(float)aspect
                          resetHistory:(BOOL)resetHistory;

#pragma mark - Present & Commit

/// Queues a drawable for presentation with the current frame command buffer.
/// `presentAtTime` <= 0 presents immediately; > 0 schedules via presentAtTime:.
- (void)queueDrawable:(id<CAMetalDrawable>)drawable presentAtTime:(CFTimeInterval)presentAtTime;

/// Queues a drawable using CoreAnimation's relative pacing
/// (`presentAfterMinimumDuration:` / `presentDrawable:afterMinimumDuration:`).
/// `minDuration` <= 0 presents immediately.
- (void)queueDrawable:(id<CAMetalDrawable>)drawable presentAfterMinimumDuration:(CFTimeInterval)minDuration;

/// Flushes the currently open command buffer asynchronously (along with any
/// queued drawables for that CB) while keeping the current frame slot active
/// for subsequent CBs (split-CB offscreen flush and dual-drawable FI).
- (void)flushIntermediateCommandBufferWithRetainedObjects:(nullable NSArray *)retainedObjects;

/// Commits the open command buffer asynchronously and presents queued drawables.
/// `retainedObjects` (if any) stay alive until the GPU finishes executing.
- (void)commitAsyncWithRetainedObjects:(nullable NSArray *)retainedObjects
                            completion:(nullable void (^)(BOOL ok, double gpuMs, NSError *_Nullable error))completion;

/// Same as `commitAsyncWithRetainedObjects:completion:`, also reporting the GPU duration
/// of the final presentation command buffer alone (`finalCbGpuMs`, without prior split-CB
/// offscreen passes) for zero-overhead DVFS clock estimation.
- (void)commitAsyncWithRetainedObjects:(nullable NSArray *)retainedObjects
                    detailedCompletion:(nullable void (^)(BOOL ok,
                                                          double totalGpuMs,
                                                          double finalCbGpuMs,
                                                          NSError *_Nullable error))completion;

/// Commits the open command buffer synchronously (for GPU benchmark measurements).
- (BOOL)commitSyncWithGpuMs:(double *_Nullable)outGpuMs;

/// Drains any open work and waits for in-flight FIFO Metal 4 commits and
/// completion/feedback handlers to finish.
- (void)waitIdleSync;

/// Idempotent teardown: drains GPU work and feedback handlers, detaches all
/// residency sets (layer + internal) from the Metal 4 queue, and releases all
/// Metal 4/Metal 3 command objects before CAMetalLayer dismissal or dealloc.
- (void)shutdown;

@end

NS_ASSUME_NONNULL_END
