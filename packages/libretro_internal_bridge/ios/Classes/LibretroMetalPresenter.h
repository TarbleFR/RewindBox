#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>

#import "LibretroGeometry.h"
#import "LibretroVideoConfig.h"

#include "libretro.h"

@class LibretroShaderPreset;
@class NeoSlangProgram;

NS_ASSUME_NONNULL_BEGIN

/// One game screen drawn by the presenter.
@interface LibretroPresenterScreen : NSObject <NSCopying>
/// Normalized part of the core image (top-left origin, before rotation).
@property(nonatomic, assign) LibretroRect source;
/// Normalized rectangle of the drawable (0-1, top-left) the screen may use:
/// the skin's game area or output frame. The picture is fitted inside it
/// with `format`.
@property(nonatomic, assign) LibretroRect container;
@property(nonatomic, assign) LibretroScreenFormat format;
@property(nonatomic, assign) BOOL touchScreen;
/// Console pixels of this screen (PSP 480x272, 3DS top 400x240...) for the
/// shaders' SourceSize; {0,0} = the texels of the source part.
@property(nonatomic, assign) LibretroSize nominalSize;
+ (instancetype)screenWithSource:(LibretroRect)source
                       container:(LibretroRect)container
                          format:(LibretroScreenFormat)format
                     touchScreen:(BOOL)touchScreen;
@end

/// Draws core frames into the session's CAMetalLayer. Software frames are
/// converted to BGRA8 and uploaded; OpenGL ES frames arrive as a Metal
/// texture sharing the same IOSurface; Vulkan frames arrive as pixels copied
/// by LibretroVulkanRenderer. Every frame is drawn once per screen (DS/3DS
/// skins crop the top and bottom screens), fitted with the screen format and
/// optionally through a post-processing preset. Rendering happens on the
/// emulation thread; setters are called from the main thread and are
/// thread-safe.
@interface LibretroMetalPresenter : NSObject

/// Technical events; first frames and GPU failures only. Set before starting
/// the emulation thread, retained through outstanding command completions.
@property(nonatomic, copy, nullable) void (^diagnosticHandler)(NSString *event);

/// Optional raw pre-interpolation texture tap (used by RewindTranslation).
/// Nil when inactive; invoked without blocking the emulation thread.
@property(atomic, copy, nullable) void (^rawFrameTap)(id<MTLTexture> texture,
                                                      unsigned width,
                                                      unsigned height,
                                                      BOOL flipped,
                                                      NSArray<NSValue *> *mappings);

/// LiveDebug telemetry generation (0 when inactive). Enables non-blocking GPU & `presentedTime` capture
/// only while an authorized LiveDebug lease is active.
@property(atomic, assign) uint64_t telemetryGeneration;

- (nullable instancetype)initWithLayer:(CAMetalLayer *)layer;

@property(nonatomic, readonly) id<MTLDevice> device;
/// YES when the Metal 4 command path (iOS 26+ / MTLGPUFamilyMetal4) is active;
/// NO on Metal 3 fallback (iOS 18-25, Simulator, or after fault recovery).
@property(atomic, readonly) BOOL metal4Active;
/// Thread-safe video presentation settings (OLED HDR/EDR, GBA color profile,
/// color grading, 2D sharp scaling / MetalFX, opt-in Frame Interpolation).
@property(atomic, assign) LibretroVideoSettings videoSettings;
/// YES when the layer is currently configured for 16-bit RGBA16Float EDR.
@property(atomic, readonly) BOOL hdrActive;
/// Latest observed current EDR headroom of the active display (>= 1.0).
@property(atomic, readonly) float currentEDRHeadroom;
/// Main thread: updates active display EDR headroom and refresh capability
/// (called on launch, screen move to/from external TV, and brightness changes).
- (void)updateDisplayPotentialEDRHeadroom:(float)potentialHeadroom
                       currentEDRHeadroom:(float)currentHeadroom
                           maxRefreshRate:(NSInteger)maxRefreshRate
                        onExternalDisplay:(BOOL)onExternalDisplay;
/// YES when either MetalFX Frame Interpolation or VideoToolbox Low-Latency FI
/// is available at runtime (iOS 26+).
@property(nonatomic, readonly) BOOL frameInterpSupported;
@property(nonatomic, readonly) BOOL metalFXFrameInterpSupported;
@property(nonatomic, readonly) BOOL videoToolboxFrameInterpSupported;
/// Any thread: bypasses Frame Interpolation during fast-forward or netplay.
@property(atomic, assign) BOOL frameInterpBypassed;
/// YES when the last presented frame emitted an interpolated midpoint frame.
@property(atomic, readonly) BOOL frameInterpActive;
/// Monotonic count of game drawables submitted for presentation (1 per frame
/// normally, 2 per frame while Frame Interpolation emits an intermediate frame).
@property(atomic, readonly) uint64_t presentedDrawableCount;
/// Monotonic count of native frames for which Frame Interpolation emitted a
/// paired 2-drawable presentation (real interpolated midpoint or 120 Hz hold).
@property(atomic, readonly) uint64_t fiEmittedFrameCount;
/// Diagnostic status of the last frame's interpolation path ("off",
/// "active:metalfx_ios26", "active:videotoolbox_ios26", "bypass:thermal", ...).
@property(atomic, copy, readonly) NSString *frameInterpStatus;
/// Linear (YES) or nearest (NO) sampling when no preset is active; a preset
/// uses its own filter.
@property(atomic, assign) BOOL smooth;
/// NO (the default): `smooth` decides for every screen. YES (Azahar and
/// DeSmuME): a screen of the standard picture drawn smaller than its texels
/// along both of its axes is sampled linearly whatever `smooth`, which then
/// decides enlargements only. Nearest sampling would keep one internal-resolution
/// pixel out of several and drop the others instead of averaging them.
@property(atomic, assign) BOOL linearMinification;
/// Display aspect of the whole core image (retro_game_geometry).
@property(atomic, assign) float aspectRatio;
@property(atomic, assign) unsigned rotation;

/// Main thread, from layout: size of the layer in pixels.
- (void)setDrawableSize:(CGSize)size;

/// Main thread. Empty array: one screen showing the whole picture in the
/// whole drawable with the Original format (the historical behaviour).
- (void)setScreens:(NSArray<LibretroPresenterScreen *> *)screens;

/// Main thread: drawable size and screens in one locked update, so no frame
/// mixes a new size with an old layout (rotation).
- (void)setDrawableSize:(CGSize)size screens:(NSArray<LibretroPresenterScreen *> *)screens;

/// Emulation thread, standard 3DS stacked 400x480 source. The smallest
/// integer composition scale with 25% headroom for every drawn screen.
/// Zero when layout is unknown or a shader needs the full-resolution source.
- (unsigned)azaharCompositionScale;

/// Where each screen was drawn for the last presented frame, normalized to
/// the drawable (output) with its source and the rotation: input for touch
/// mapping. Same order as the screens.
- (NSArray<NSValue *> *)screenMappings;  // NSValue of LibretroScreenMapping

/// Compiles (MTLCompileOptions.languageVersion =
/// LibretroShaderLanguageVersion, pipelines cached per preset) and activates
/// a preset (nil = none) with parameter values {identifier: value}. Call it
/// on the emulation thread (never the main thread). When the preset cannot
/// be compiled, NO preset is active afterwards (standard picture), NO is
/// returned and `error` gets the Metal message for the log; the caller must
/// not save that preset.
- (BOOL)setShaderPreset:(nullable LibretroShaderPreset *)preset
             parameters:(nullable NSDictionary<NSString *, NSNumber *> *)parameters
                  error:(NSError *_Nullable *_Nullable)error;
/// Thread-safe; takes effect at the next draw (built-in preset or slang
/// program, whichever is active).
- (void)setShaderParameter:(NSString *)identifier value:(float)value;
/// Built-in preset identifier, or the identifier given with the slang
/// program in effect; nil for the standard picture.
@property(atomic, copy, readonly, nullable) NSString *activePresetIdentifier;

/// Emulation thread. Activates a RetroArch slang preset compiled by the
/// shader kit (NeoSlangProgram, built off this thread) instead of any
/// built-in preset: each screen gets its own filter chain (history and
/// feedback per screen), fed with the screen's part of the frame at its
/// own texel size, and the last pass is drawn in the screen's place
/// (rotation and format as for the standard picture). nil returns to the
/// standard picture. `parameters` {identifier: value}: missing ones keep
/// the preset's values.
- (void)setSlangProgram:(nullable NeoSlangProgram *)program
             identifier:(nullable NSString *)identifier
             parameters:(nullable NSDictionary<NSString *, NSNumber *> *)parameters;
/// As above, but the choice remains provisional until its first frame has
/// encoded without a fallback AND its actual Metal command buffer completed.
/// The callback runs once on the main queue. It reports a superseded choice
/// as SHADER_SUPERSEDED, never as a successful activation. With no drawable
/// it waits for a frame rather than claiming the shader was rendered.
- (void)setSlangProgram:(nullable NeoSlangProgram *)program
             identifier:(nullable NSString *)identifier
             parameters:(nullable NSDictionary<NSString *, NSNumber *> *)parameters
             completion:(nullable void (^)(BOOL success, NSString *_Nullable failureCode))completion;
/// Thread-safe, call immediately when the session receives a newer choice,
/// before that choice starts compiling. Invalidates a provisional candidate's
/// pending GPU callback while keeping the preceding accepted state alive.
/// Then enqueue rollbackLastSlangActivation on the emulation thread. A newer
/// choice that fails compilation must not leave the superseded candidate on
/// screen or accidentally accept it through a late successful GPU callback.
- (void)invalidatePendingSlangActivation;
/// Emulation thread, after a failed provisional activation: restores the
/// preceding shader and its chains/parameter values. No-op after success or
/// when a newer selection replaced that activation.
- (void)rollbackLastSlangActivation;
/// Frames per second of the core (OriginalFPS of slang presets).
@property(atomic, assign) float coreFPS;
/// Reason code of the last slang frame drawn as the standard picture
/// (NeoSlangChain.lastFailureCode, e.g. CHAIN_MEMORY), nil when the chain
/// drew. Log and status only.
@property(atomic, copy, readonly, nullable) NSString *slangFailureCode;
/// GPU memory held by the slang chains (diagnostics), bytes.
@property(atomic, readonly) NSUInteger slangTextureBytes;

/// MetalFX spatial upscaling (Build of 23 November 2026). Each screen's part
/// of the frame is copied into a private texture, enlarged by its own
/// MTLFXSpatialScaler towards the screen's place (LibretroMetalFXPolicy.h),
/// then composed like the standard picture (rotation, format, touch mapping
/// unchanged). Never combined with a shader: an active built-in preset or
/// slang program draws as before. Scalers are built off the emulation
/// thread; until one is ready its screen shows the standard picture.

/// YES when this GPU offers MetalFX spatial upscaling (never in the
/// Simulator or on the CI's paravirtual GPU).
@property(nonatomic, readonly) BOOL metalFXSupported;
/// Any thread; takes effect at the next draw. Ignored when unsupported.
@property(atomic, assign) BOOL metalFXEnabled;
/// Any thread. While YES (device hot, Low Power Mode) the standard picture is
/// drawn and the MetalFX textures are released; the choice is kept.
@property(atomic, assign) BOOL metalFXSuspended;
/// Any thread. When YES (enabled strictly for GBA / mGBA), unlocks MetalFX
/// Spatial output up to the actual screen viewport resolution (with automatic
/// step-down fallback if MTLFXSpatialScaler rejects a high scale ratio).
/// Default NO keeps the standard LIBRETRO_METALFX_MAX_FACTOR (3x) cap.
@property(atomic, assign) BOOL metalFXFullScreenResolution;
/// YES when the last frame drew at least one screen through MetalFX.
@property(atomic, readonly) BOOL metalFXActive;
/// Actual GPU output dimensions of the active MetalFX Spatial scaler for screen 0
/// (0 when MetalFX Spatial did not draw on the last frame).
@property(atomic, readonly) uint32_t metalFXOutputWidth;
@property(atomic, readonly) uint32_t metalFXOutputHeight;
/// Why the last frame with MetalFX enabled drew a screen without it
/// (METALFX_PENDING, METALFX_RATIO, METALFX_CREATE, METALFX_MEMORY,
/// METALFX_SCREENS); nil when every screen used it. Log and status only.
@property(atomic, copy, readonly, nullable) NSString *metalFXFailureCode;
/// GPU memory held by the MetalFX scalers' textures (diagnostics), bytes.
@property(atomic, readonly) NSUInteger metalFXTextureBytes;
/// Emulation thread, game paused: builds the scalers the last frame needs at
/// once, then returns the median GPU time of the last frame drawn
/// `iterations` times with MetalFX ("metalfx") and with the standard picture
/// ("standard"), in milliseconds. nil when there is no frame, MetalFX is
/// unsupported, a shader is active, or no screen can use it.
- (nullable NSDictionary<NSString *, NSNumber *> *)measureMetalFXGPUTime:(NSUInteger)iterations;

/// Median GPU time of the presenter's command buffers over the last 120
/// frames, in milliseconds; 0 until measured.
@property(atomic, readonly) double gpuMilliseconds;
/// Self-calibrated estimate of GPU time at maximum GPU clock in milliseconds
/// derived from the constant-work presentation command buffer; < 0 until calibrated.
@property(atomic, readonly) double gpuEffectiveMaxClockMilliseconds;

/// Emulation thread: draws the last frame `iterations` times into an
/// off-screen texture of the drawable's size with the current screens and
/// preset, and returns the median GPU time in milliseconds (0 when no frame
/// or no timing). Measures a preset right after it is chosen, while paused.
- (double)measureLastFrameGPUTime:(NSUInteger)iterations;

/// Releases the reference to the last frame's texture (call before the
/// OpenGL renderer reallocates its IOSurface).
- (void)invalidateLastFrame;

- (void)presentSoftwareFrame:(const void *)data
                       width:(unsigned)width
                      height:(unsigned)height
                       pitch:(size_t)pitch
                      format:(enum retro_pixel_format)format;

/// Emulation thread, GET_CURRENT_SOFTWARE_FRAMEBUFFER: memory for the next
/// RGB565 software frame of width x height (shared with the GPU, cached). A
/// core that draws its frame there and hands the same pointer and pitch to
/// presentSoftwareFrame has it copied into the upload texture by the GPU, in
/// the command buffer that draws it: no copy on the emulation thread. Two
/// buffers in turn; each is given again only once the GPU has read it.
/// NULL without B5G6R5 textures or for another format; `pitch` receives the
/// stride in bytes (the width's bytes rounded up to 64).
- (nullable void *)softwareFramebufferWithWidth:(unsigned)width
                                         height:(unsigned)height
                                         format:(enum retro_pixel_format)format
                                          pitch:(size_t *)pitch;

/// `flipped` is YES for OpenGL frames whose origin is the bottom-left.
/// `completion` runs once the GPU has finished reading the texture.
- (void)presentTexture:(id<MTLTexture>)texture
                 width:(unsigned)width
                height:(unsigned)height
               flipped:(BOOL)flipped
            completion:(nullable dispatch_block_t)completion;

/// Pixels read back from a Vulkan core (BGRA8Unorm, RGBA8Unorm or
/// RGB10A2Unorm, top-left origin). Copied before returning.
- (void)presentPixels:(const void *)pixels
                width:(unsigned)width
               height:(unsigned)height
          bytesPerRow:(size_t)bytesPerRow
          pixelFormat:(MTLPixelFormat)pixelFormat;

/// Same frame as presentPixels, in a Metal buffer that aliases the Vulkan
/// read-back memory: copied into the upload texture on the GPU, in the
/// command buffer that draws it (no CPU copy). `completion` runs exactly
/// once, after that command buffer has completed or at once when the frame
/// is dropped: the buffer may be written again from then on.
- (void)presentBuffer:(id<MTLBuffer>)source
                width:(unsigned)width
               height:(unsigned)height
          bytesPerRow:(size_t)bytesPerRow
          pixelFormat:(MTLPixelFormat)pixelFormat
           completion:(dispatch_block_t)completion;

/// Draws the last frame again with the current screens, format and preset
/// (paused game, rotation, menu changes). Emulation thread, only while the
/// application is active. Returns NO when no frame is kept. `completion` as
/// in presentTexture. The presenter keeps its own copy of the last software
/// / Vulkan frame (the upload ring is reused) and a reference to the last
/// OpenGL texture.
- (BOOL)representLastFrameWithCompletion:(nullable dispatch_block_t)completion;

/// YES when the last frame came from presentTexture (OpenGL IOSurface):
/// the session must hold its GL frame semaphore while re-presenting it.
@property(atomic, readonly) BOOL lastFrameIsSharedTexture;

/// Emulation thread. Releases the upload textures that do not hold the kept
/// frame (frames now arrive as the core's own textures); a later uploaded
/// frame recreates them. Returns the bytes released.
- (NSUInteger)releaseIdleUploadTextures;

/// Clears the layer, for instance while content is loading.
- (void)presentBlack;

/// Idempotent teardown: drains async MetalFX builds, waits for in-flight
/// Metal 4/Metal 3 frames and feedback handlers, restores dispatch semaphores
/// and releases residency sets & GPU objects before CAMetalLayer dismissal.
- (void)shutdown;

@end

NS_ASSUME_NONNULL_END
