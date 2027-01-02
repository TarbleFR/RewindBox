#import "LibretroMetalPresenter.h"

#import <UIKit/UIKit.h>
#import <rewind_translation/RewindTranslation.h>
#import <neo_shader_kit/NeoSlangRenderer.h>

#import "LibretroMetal4Runtime.h"
#import "LibretroMetalFXPolicy.h"
#import "LibretroPostShaders.h"
#import "LibretroShaderLibrary.h"
#import "LibretroVTFrameInterpolator.h"

#include <mach/mach_time.h>
#include <math.h>
#include <os/lock.h>
#include <simd/simd.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

/// Command buffers kept in flight on the layer, and upload textures per
/// pixel format.
#define LIBRETRO_FRAMES_IN_FLIGHT 3
/// Pixel formats of uploaded frames: BGRA8Unorm (software frames, Vulkan),
/// RGBA8Unorm, RGB10A2Unorm and BGR10A2Unorm (Vulkan), B5G6R5Unorm
/// (RGB565 software frames, uploaded as they are: the GPU expands them) and
/// BGR5A1Unorm (Vulkan A1R5G5B5, copied as its own 2 bytes per pixel).
#define LIBRETRO_UPLOAD_FORMATS 6
#define LIBRETRO_UPLOAD_SLOTS (LIBRETRO_UPLOAD_FORMATS * LIBRETRO_FRAMES_IN_FLIGHT)
/// Window of the GPU time median, and cap of one measurement.
#define LIBRETRO_GPU_SAMPLES 120
/// LibretroShaderUniforms.parameters.
#define LIBRETRO_SHADER_SLOTS 16
/// Largest 2D texture of the Apple GPUs RewindBox runs on.
#define LIBRETRO_MAX_TEXTURE_SIZE 16384
/// Buffers handed in turn to a core for its next RGB565 frame
/// (GET_CURRENT_SOFTWARE_FRAMEBUFFER).
#define LIBRETRO_FRAME_BUFFERS 2
/// Screens that can each have a MetalFX scaler (DS and 3DS use two).
#define LIBRETRO_METALFX_SCREENS 4
/// Consecutive frames asking a screen for the same sizes before its scaler is
/// built: a rotation animates through several drawable sizes.
#define LIBRETRO_METALFX_STABLE_FRAMES 2
/// 3-slot luma ring for Nyquist 1-frame-on/1-frame-off 2D sprite flicker detection.
#define LIBRETRO_FI_LUMA_SLOTS 3

/// Diagnostics only (session log); never shown to the user.
static NSString *const kLibretroPresenterErrorDomain = @"LibretroMetalPresenter";

typedef NS_ENUM(NSInteger, LibretroPresenterErrorCode) {
  LibretroPresenterErrorCompilation = 1,
  LibretroPresenterErrorMissingFunction = 2,
  LibretroPresenterErrorPipeline = 3,
};

static inline uint8_t Expand5(uint32_t value) { return (uint8_t)((value << 3) | (value >> 2)); }
static inline uint8_t Expand6(uint32_t value) { return (uint8_t)((value << 2) | (value >> 4)); }

/// Fast strided FNV-1a fingerprint of a software frame (used only when Frame
/// Interpolation is enabled to bypass duplicate frames such as 30 FPS GBA games
/// inside a 59.73 Hz container, menus, and pauses).
static uint64_t SoftwareFrameFingerprint(const void *data, unsigned width, unsigned height, size_t pitch,
                                         size_t bytesPerPixel) {
  if (data == NULL || width == 0 || height == 0 || bytesPerPixel == 0) return 0;
  const uint8_t *bytes = (const uint8_t *)data;
  const size_t rowBytes = (size_t)width * bytesPerPixel;
  const unsigned rowStep = height > 32u ? (height / 32u) : 1u;
  const size_t colStep = rowBytes > 64u ? (rowBytes / 16u) : 4u;
  uint64_t hash = 14695981039346656037ull;
  hash ^= (uint64_t)width;
  hash *= 1099511628211ull;
  hash ^= (uint64_t)height;
  hash *= 1099511628211ull;
  for (unsigned row = 0; row < height; row += rowStep) {
    const uint8_t *line = bytes + (size_t)row * pitch;
    for (size_t col = 0; col + 4u <= rowBytes; col += colStep) {
      uint32_t word = 0;
      memcpy(&word, line + col, sizeof(word));
      hash ^= (uint64_t)word;
      hash *= 1099511628211ull;
    }
  }
  return hash;
}

/// Index of an upload pixel format, -1 when the presenter cannot sample it.
static NSInteger UploadFormatIndex(MTLPixelFormat format) {
  switch (format) {
    case MTLPixelFormatBGRA8Unorm:
      return 0;
    case MTLPixelFormatRGBA8Unorm:
      return 1;
    case MTLPixelFormatRGB10A2Unorm:
      return 2;
    case MTLPixelFormatBGR10A2Unorm:
      return 3;
    case MTLPixelFormatB5G6R5Unorm:
      return 4;
    case MTLPixelFormatBGR5A1Unorm:
      return 5;
    default:
      return -1;
  }
}

/// Bytes per pixel of an upload pixel format (UploadFormatIndex >= 0).
static size_t UploadBytesPerPixel(MTLPixelFormat format) {
  return format == MTLPixelFormatB5G6R5Unorm || format == MTLPixelFormatBGR5A1Unorm ? 2 : 4;
}

/// Non-empty rectangle with finite coordinates.
static BOOL RectIsUsable(LibretroRect rect) {
  return !LibretroRectIsEmpty(rect) && isfinite(rect.x) && isfinite(rect.y) && isfinite(rect.w) &&
         isfinite(rect.h);
}

/// A part of `texels` (along the picture's axes) drawn on fewer pixels along
/// both of them (a pixel of tolerance for the fitted, rounded output).
static BOOL MinifiedPart(LibretroSize texels, double outputAlongX, double outputAlongY) {
  return texels.w > outputAlongX + 1.0 && texels.h > outputAlongY + 1.0;
}

/// `size` (layer drawable size, possibly fractional) describes a texture of
/// width x height pixels.
static BOOL SizeMatches(CGSize size, NSUInteger width, NSUInteger height) {
  if (!(size.width >= 1.0) || !(size.height >= 1.0)) return NO;
  return fabs((double)size.width - (double)width) <= 1.0 && fabs((double)size.height - (double)height) <= 1.0;
}

static int CompareDoubles(const void *left, const void *right) {
  const double a = *(const double *)left;
  const double b = *(const double *)right;
  return (a > b) - (a < b);
}

/// Median of `count` values (sorted in place); 0 when empty.
static double MedianOf(double *values, NSUInteger count) {
  if (count == 0) return 0.0;
  qsort(values, count, sizeof(double), CompareDoubles);
  if (count % 2 == 1) return values[count / 2];
  return (values[count / 2 - 1] + values[count / 2]) / 2.0;
}

static NSValue *MappingValue(LibretroScreenMapping mapping) {
  return [NSValue valueWithBytes:&mapping objCType:@encode(LibretroScreenMapping)];
}

static NSArray<LibretroPresenterScreen *> *CopyScreens(NSArray *screens) {
  if (![screens isKindOfClass:[NSArray class]]) return @[];
  NSMutableArray<LibretroPresenterScreen *> *copies = [NSMutableArray arrayWithCapacity:screens.count];
  for (id screen in screens) {
    if ([screen isKindOfClass:[LibretroPresenterScreen class]]) [copies addObject:[screen copy]];
  }
  return [copies copy];
}

@implementation LibretroPresenterScreen

+ (instancetype)screenWithSource:(LibretroRect)source
                       container:(LibretroRect)container
                          format:(LibretroScreenFormat)format
                     touchScreen:(BOOL)touchScreen {
  LibretroPresenterScreen *screen = [[self alloc] init];
  screen.source = source;
  screen.container = container;
  screen.format = format;
  screen.touchScreen = touchScreen;
  return screen;
}

- (id)copyWithZone:(NSZone *)zone {
  LibretroPresenterScreen *duplicate = [[[self class] allocWithZone:zone] init];
  duplicate.source = _source;
  duplicate.container = _container;
  duplicate.format = _format;
  duplicate.touchScreen = _touchScreen;
  duplicate.nominalSize = _nominalSize;
  return duplicate;
}

@end

/// Texture coordinates of a screen's part inside the frame texture, for the
/// shared MSL prelude (NEO_SAMPLE) and LibretroPostUniforms.
static void ComputePartUVs(LibretroRect source, double frameWidth, double frameHeight, double textureWidth,
                           double textureHeight, BOOL flipped, simd_float2 *uvOrigin, simd_float2 *uvExtent,
                           simd_float2 *uvMin, simd_float2 *uvMax) {
  const double partU = source.x * frameWidth / textureWidth;
  const double partWidth = source.w * frameWidth / textureWidth;
  const double partHeight = source.h * frameHeight / textureHeight;
  const double partV = (flipped ? (1.0 - source.y - source.h) : source.y) * frameHeight / textureHeight;
  const double halfTexelU = 0.5 / textureWidth;
  const double halfTexelV = 0.5 / textureHeight;
  double minU = partU + halfTexelU;
  double maxU = partU + partWidth - halfTexelU;
  if (maxU < minU) minU = maxU = partU + partWidth / 2.0;
  double minV = partV + halfTexelV;
  double maxV = partV + partHeight - halfTexelV;
  if (maxV < minV) minV = maxV = partV + partHeight / 2.0;
  *uvOrigin = simd_make_float2((float)partU, (float)partV);
  *uvExtent = simd_make_float2((float)partWidth, (float)partHeight);
  *uvMin = simd_make_float2((float)minU, (float)minV);
  *uvMax = simd_make_float2((float)maxU, (float)maxV);
}

static void SetPartUniforms(LibretroShaderUniforms *uniforms, LibretroRect source, double frameWidth,
                            double frameHeight, double textureWidth, double textureHeight, BOOL flipped) {
  ComputePartUVs(source, frameWidth, frameHeight, textureWidth, textureHeight, flipped, &uniforms->uvOrigin,
                 &uniforms->uvExtent, &uniforms->uvMin, &uniforms->uvMax);
  uniforms->flipped = flipped ? 1u : 0u;
}

static void FillPostUniforms(LibretroPostUniforms *u, LibretroRect source, double frameWidth, double frameHeight,
                             double textureWidth, double textureHeight, BOOL flipped, LibretroSize sourceLogicalSize,
                             double outputAlongX, double outputAlongY, LibretroVideoSettings settings,
                             BOOL hdrOutput, BOOL sharp2D, BOOL fiFlickerGuard, float edrHeadroom,
                             uint32_t frameCount) {
  memset(u, 0, sizeof(*u));
  ComputePartUVs(source, frameWidth, frameHeight, textureWidth, textureHeight, flipped, &u->uvOrigin, &u->uvExtent,
                 &u->uvMin, &u->uvMax);
  const double sw = fmax(sourceLogicalSize.w, 1.0);
  const double sh = fmax(sourceLogicalSize.h, 1.0);
  const double ow = fmax(outputAlongX, 1.0);
  const double oh = fmax(outputAlongY, 1.0);
  u->sourceSize = simd_make_float4((float)sw, (float)sh, (float)(1.0 / sw), (float)(1.0 / sh));
  u->outputSize = simd_make_float4((float)ow, (float)oh, (float)(1.0 / ow), (float)(1.0 / oh));
  u->gradeA = simd_make_float4(settings.gamma, settings.contrast, settings.saturation, 0.0f);
  const float paperScale = fmaxf(0.5f, settings.hdrPaperWhiteNits / 100.0f);
  const float peakScale = fmaxf(paperScale, settings.hdrPeakNits / 100.0f);
  u->gradeB = simd_make_float4(paperScale, peakScale, fmaxf(edrHeadroom, 1.0f), (float)settings.colorProfile);
  uint32_t flags = 0u;
  if (flipped) flags |= LibretroPostFlagFlipped;
  if (hdrOutput) flags |= LibretroPostFlagHdrEnabled;
  if (sharp2D) flags |= LibretroPostFlagSharp2D;
  if (fiFlickerGuard) flags |= LibretroPostFlagFiFlickerGuard;
  u->flags = flags;
  u->frameCount = frameCount;
}

/// Triangle strip of a destination rectangle (pixels of a width x height
/// target), its corners showing picture corners turned by `rotation`
/// quarter turns counter-clockwise.
static void RotatedQuad(simd_float4 quad[4], LibretroRect output, double width, double height, unsigned rotation) {
  const simd_float2 corners[4] = {{0.0f, 0.0f}, {1.0f, 0.0f}, {1.0f, 1.0f}, {0.0f, 1.0f}};
  const simd_float2 topLeft = corners[(0 + rotation) % 4];
  const simd_float2 topRight = corners[(1 + rotation) % 4];
  const simd_float2 bottomRight = corners[(2 + rotation) % 4];
  const simd_float2 bottomLeft = corners[(3 + rotation) % 4];
  const float left = (float)(output.x / width * 2.0 - 1.0);
  const float right = (float)((output.x + output.w) / width * 2.0 - 1.0);
  const float top = (float)(1.0 - output.y / height * 2.0);
  const float bottom = (float)(1.0 - (output.y + output.h) / height * 2.0);
  quad[0] = simd_make_float4(left, top, topLeft.x, topLeft.y);
  quad[1] = simd_make_float4(left, bottom, bottomLeft.x, bottomLeft.y);
  quad[2] = simd_make_float4(right, top, topRight.x, topRight.y);
  quad[3] = simd_make_float4(right, bottom, bottomRight.x, bottomRight.y);
}

static const simd_float4 kFullUnitQuad[4] = {
    {-1.0f, 1.0f, 0.0f, 0.0f},
    {-1.0f, -1.0f, 0.0f, 1.0f},
    {1.0f, 1.0f, 1.0f, 0.0f},
    {1.0f, -1.0f, 1.0f, 1.0f},
};

/// Parameter values of `program` in its order from {identifier: value};
/// NSNull keeps the preset's value.
static NSArray *SlangValues(NeoSlangProgram *program, NSDictionary<NSString *, NSNumber *> *parameters) {
  NSMutableArray *values = [NSMutableArray arrayWithCapacity:program.parameters.count];
  for (NeoSlangParameterInfo *parameter in program.parameters) {
    id value = parameters[parameter.identifier];
    [values addObject:[value isKindOfClass:NSNumber.class] ? value : NSNull.null];
  }
  return values;
}

#pragma mark - MetalFX spatial upscaling (Metal 4 & Metal 3)

/// One screen's scaler (MTL4FXSpatialScaler on Metal 4 / MTLFXSpatialScaler on
/// Metal 3) with its private textures (plus optional lazy aux pair for FI),
/// built off the emulation thread.
@interface LibretroMetalFXScreen : NSObject
@property(nonatomic, strong) id scaler;
@property(nonatomic, strong) id<MTLTexture> input;
@property(nonatomic, strong) id<MTLTexture> output;
@property(nonatomic, strong, nullable) id<MTLTexture> auxInput;
@property(nonatomic, strong, nullable) id<MTLTexture> auxOutput;
@property(nonatomic, assign) LibretroMetalFXSize inputSize;
@property(nonatomic, assign) LibretroMetalFXSize outputSize;
@property(nonatomic, assign) LibretroMetalFXSize requestedOutputSize;
@property(nonatomic, assign) MTLPixelFormat pixelFormat;
@property(nonatomic, assign) MTLTextureUsage inputUsage;
@property(nonatomic, assign) MTLTextureUsage outputUsage;
@property(nonatomic, assign) BOOL hdr;
@property(nonatomic, assign) BOOL metal4;
@end

@implementation LibretroMetalFXScreen
@end

static LibretroMetalFXScreen *LibretroMetalFXBuildScreen(LibretroMetal4Runtime *runtime, LibretroMetalFXSize content,
                                                         LibretroMetalFXSize input, LibretroMetalFXSize requestedOutput,
                                                         MTLPixelFormat pixelFormat, BOOL hdr, NSString **failure) {
  if (runtime == nil || runtime.device == nil) {
    *failure = @"METALFX_UNSUPPORTED";
    return nil;
  }
  const BOOL isMetal4 = runtime.metal4Active;
  const BOOL aboveDefaultCap =
      (double)requestedOutput.width > floor((double)content.width * LIBRETRO_METALFX_MAX_FACTOR) ||
      (double)requestedOutput.height > floor((double)content.height * LIBRETRO_METALFX_MAX_FACTOR);

  // Try the requested output first (full screen resolution when unlocked for
  // GBA / mGBA). If MTLFXSpatialScaler rejects a high ratio or VRAM is tight,
  // step down cleanly through descending caps down to the proven 3x / 2x ratios.
  LibretroMetalFXSize candidates[6];
  NSUInteger candidateCount = 0;
  candidates[candidateCount++] = requestedOutput;
  if (aboveDefaultCap) {
    static const double kFallbackCaps[] = {6.0, 4.0, LIBRETRO_METALFX_MAX_FACTOR, 2.0};
    for (NSUInteger c = 0; c < sizeof(kFallbackCaps) / sizeof(kFallbackCaps[0]); c++) {
      const LibretroMetalFXSize cand = LibretroMetalFXOutputSizeWithMaxFactor(
          content, (double)requestedOutput.width, (double)requestedOutput.height, kFallbackCaps[c]);
      if (LibretroMetalFXSizeIsEmpty(cand) || cand.width < input.width || cand.height < input.height) continue;
      const LibretroMetalFXSize prev = candidates[candidateCount - 1];
      if (cand.width >= prev.width && cand.height >= prev.height) continue;
      candidates[candidateCount++] = cand;
    }
  }

  NSString *lastFailure = @"METALFX_CREATE";
  for (NSUInteger attempt = 0; attempt < candidateCount; attempt++) {
    const LibretroMetalFXSize outSize = candidates[attempt];
    MTLTextureUsage colorUsage = MTLTextureUsageShaderRead;
    MTLTextureUsage outputUsage = MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
    id scaler = [runtime createMetalFXSpatialScalerWithInputWidth:input.width
                                                      inputHeight:input.height
                                                      outputWidth:outSize.width
                                                     outputHeight:outSize.height
                                                      pixelFormat:pixelFormat
                                                              hdr:hdr
                                                    outColorUsage:&colorUsage
                                                   outOutputUsage:&outputUsage];
    if (scaler == nil) {
      lastFailure = @"METALFX_CREATE";
      continue;
    }
    MTLTextureDescriptor *inputDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pixelFormat
                                                                                         width:input.width
                                                                                        height:input.height
                                                                                     mipmapped:NO];
    inputDesc.usage = colorUsage | MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    inputDesc.storageMode = MTLStorageModePrivate;
    MTLTextureDescriptor *outputDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pixelFormat
                                                                                          width:outSize.width
                                                                                         height:outSize.height
                                                                                      mipmapped:NO];
    outputDesc.usage = outputUsage | MTLTextureUsageShaderRead;
    outputDesc.storageMode = MTLStorageModePrivate;
    id<MTLTexture> inputTexture = [runtime.device newTextureWithDescriptor:inputDesc];
    id<MTLTexture> outputTexture = [runtime.device newTextureWithDescriptor:outputDesc];
    if (inputTexture == nil || outputTexture == nil) {
      lastFailure = @"METALFX_MEMORY";
      continue;
    }
    inputTexture.label = @"Libretro MetalFX input";
    outputTexture.label = @"Libretro MetalFX output";
    [runtime trackAllocation:inputTexture];
    [runtime trackAllocation:outputTexture];

    LibretroMetalFXScreen *screen = [LibretroMetalFXScreen new];
    screen.scaler = scaler;
    screen.input = inputTexture;
    screen.output = outputTexture;
    screen.inputSize = input;
    screen.outputSize = outSize;
    screen.requestedOutputSize = requestedOutput;
    screen.pixelFormat = pixelFormat;
    screen.inputUsage = inputDesc.usage;
    screen.outputUsage = outputDesc.usage;
    screen.hdr = hdr;
    screen.metal4 = isMetal4;
    return screen;
  }
  *failure = lastFailure;
  return nil;
}

@interface LibretroMetalFXUpscaler : NSObject
- (instancetype)initWithRuntime:(LibretroMetal4Runtime *)runtime;
@property(atomic, copy, nullable) void (^diagnosticHandler)(NSString *event);
- (nullable LibretroMetalFXScreen *)screenAtIndex:(NSUInteger)index
                                          content:(LibretroMetalFXSize)content
                                           output:(LibretroMetalFXSize)output
                                      pixelFormat:(MTLPixelFormat)pixelFormat
                                              hdr:(BOOL)hdr
                                      synchronous:(BOOL)synchronous
                                          failure:(NSString *_Nullable *_Nonnull)failure;
- (nullable id<MTLTexture>)encodeScreen:(LibretroMetalFXScreen *)screen
                                content:(LibretroMetalFXSize)content
                                runtime:(LibretroMetal4Runtime *)runtime;
- (nullable id<MTLTexture>)encodeScreen:(LibretroMetalFXScreen *)screen
                                  input:(id<MTLTexture>)input
                                 output:(id<MTLTexture>)output
                                content:(LibretroMetalFXSize)content
                                runtime:(LibretroMetal4Runtime *)runtime;
- (BOOL)ensureAuxTexturesForScreen:(LibretroMetalFXScreen *)screen;
- (void)releaseAuxTextures;
- (void)keepScreens:(NSUInteger)count;
- (void)reset;
- (void)shutdown;
@property(atomic, readonly) NSUInteger textureBytes;
@end

@implementation LibretroMetalFXUpscaler {
  LibretroMetal4Runtime *_runtime;
  dispatch_queue_t _queue;
  os_unfair_lock _lock;
  // Under _lock.
  BOOL _shutDown;
  LibretroMetalFXScreen *_built[LIBRETRO_METALFX_SCREENS];
  BOOL _building[LIBRETRO_METALFX_SCREENS];
  LibretroMetalFXSize _failedInput[LIBRETRO_METALFX_SCREENS];
  LibretroMetalFXSize _failedOutput[LIBRETRO_METALFX_SCREENS];
  MTLPixelFormat _failedFormat[LIBRETRO_METALFX_SCREENS];
  BOOL _failedMetal4[LIBRETRO_METALFX_SCREENS];
  NSString *_failedCode[LIBRETRO_METALFX_SCREENS];
  uint64_t _generation;
  NSUInteger _bytes;
  // Emulation thread.
  LibretroMetalFXSize _askedInput[LIBRETRO_METALFX_SCREENS];
  LibretroMetalFXSize _askedOutput[LIBRETRO_METALFX_SCREENS];
  MTLPixelFormat _askedFormat[LIBRETRO_METALFX_SCREENS];
  NSUInteger _askedFrames[LIBRETRO_METALFX_SCREENS];
}

- (instancetype)initWithRuntime:(LibretroMetal4Runtime *)runtime {
  self = [super init];
  if (self == nil) return nil;
  _runtime = runtime;
  _lock = OS_UNFAIR_LOCK_INIT;
  _queue = dispatch_queue_create(
      "rewindbox.libretro.metalfx",
      dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
  return self;
}

- (NSUInteger)textureBytes {
  os_unfair_lock_lock(&_lock);
  const NSUInteger bytes = _bytes;
  os_unfair_lock_unlock(&_lock);
  return bytes;
}

- (void)retireScreen:(nullable LibretroMetalFXScreen *)screen {
  if (screen == nil) return;
  [_runtime retireAllocation:screen.input];
  [_runtime retireAllocation:screen.output];
  if (screen.auxInput != nil) [_runtime retireAllocation:screen.auxInput];
  if (screen.auxOutput != nil) [_runtime retireAllocation:screen.auxOutput];
}

- (void)recountLocked {
  NSUInteger bytes = 0;
  for (NSUInteger index = 0; index < LIBRETRO_METALFX_SCREENS; index++) {
    LibretroMetalFXScreen *screen = _built[index];
    if (screen == nil) continue;
    const NSUInteger bpp = (screen.pixelFormat == MTLPixelFormatRGBA16Float) ? 8u : 4u;
    bytes += (screen.inputSize.width * screen.inputSize.height + screen.outputSize.width * screen.outputSize.height) *
             bpp;
    if (screen.auxInput != nil) {
      bytes += screen.inputSize.width * screen.inputSize.height * bpp;
    }
    if (screen.auxOutput != nil) {
      bytes += screen.outputSize.width * screen.outputSize.height * bpp;
    }
  }
  _bytes = bytes;
}

- (BOOL)ensureAuxTexturesForScreen:(LibretroMetalFXScreen *)screen {
  if (screen == nil || _runtime == nil || _runtime.device == nil) return NO;
  if (screen.auxInput != nil && screen.auxOutput != nil) return YES;
  MTLTextureDescriptor *inDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:screen.pixelFormat
                                                                                    width:screen.inputSize.width
                                                                                   height:screen.inputSize.height
                                                                                mipmapped:NO];
  inDesc.usage = screen.inputUsage;
  inDesc.storageMode = MTLStorageModePrivate;
  MTLTextureDescriptor *outDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:screen.pixelFormat
                                                                                     width:screen.outputSize.width
                                                                                    height:screen.outputSize.height
                                                                                 mipmapped:NO];
  outDesc.usage = screen.outputUsage;
  outDesc.storageMode = MTLStorageModePrivate;
  id<MTLTexture> auxIn = [_runtime.device newTextureWithDescriptor:inDesc];
  id<MTLTexture> auxOut = [_runtime.device newTextureWithDescriptor:outDesc];
  if (auxIn == nil || auxOut == nil) return NO;
  auxIn.label = @"Libretro MetalFX aux input";
  auxOut.label = @"Libretro MetalFX aux output";
  [_runtime trackAllocation:auxIn];
  [_runtime trackAllocation:auxOut];
  os_unfair_lock_lock(&_lock);
  screen.auxInput = auxIn;
  screen.auxOutput = auxOut;
  [self recountLocked];
  os_unfair_lock_unlock(&_lock);
  return YES;
}

- (void)releaseAuxTextures {
  NSMutableArray<id<MTLTexture>> *toRetire = [NSMutableArray array];
  os_unfair_lock_lock(&_lock);
  for (NSUInteger index = 0; index < LIBRETRO_METALFX_SCREENS; index++) {
    LibretroMetalFXScreen *screen = _built[index];
    if (screen == nil) continue;
    if (screen.auxInput != nil) {
      [toRetire addObject:screen.auxInput];
      screen.auxInput = nil;
    }
    if (screen.auxOutput != nil) {
      [toRetire addObject:screen.auxOutput];
      screen.auxOutput = nil;
    }
  }
  [self recountLocked];
  os_unfair_lock_unlock(&_lock);
  for (id<MTLTexture> tex in toRetire) {
    [_runtime retireAllocation:tex];
  }
}

- (nullable LibretroMetalFXScreen *)screenAtIndex:(NSUInteger)index
                                          content:(LibretroMetalFXSize)content
                                           output:(LibretroMetalFXSize)output
                                      pixelFormat:(MTLPixelFormat)pixelFormat
                                              hdr:(BOOL)hdr
                                      synchronous:(BOOL)synchronous
                                          failure:(NSString *_Nullable *_Nonnull)failure {
  *failure = nil;
  if (index >= LIBRETRO_METALFX_SCREENS) {
    *failure = @"METALFX_SCREENS";
    return nil;
  }
  const BOOL curM4 = _runtime.metal4Active;
  os_unfair_lock_lock(&_lock);
  if (_shutDown) {
    os_unfair_lock_unlock(&_lock);
    *failure = @"METALFX_UNSUPPORTED";
    return nil;
  }
  LibretroMetalFXScreen *current = _built[index];
  const BOOL building = _building[index];
  const uint64_t generation = _generation;
  const LibretroMetalFXSize failedInput = _failedInput[index];
  const LibretroMetalFXSize failedOutput = _failedOutput[index];
  const MTLPixelFormat failedFormat = _failedFormat[index];
  const BOOL failedMetal4 = _failedMetal4[index];
  NSString *failedCode = _failedCode[index];
  os_unfair_lock_unlock(&_lock);

  const LibretroMetalFXSize none = LibretroMetalFXSizeMake(0, 0);
  const LibretroMetalFXSize allocation =
      LibretroMetalFXInputAllocation(content, current != nil ? current.inputSize : none, output);
  if (LibretroMetalFXSizeIsEmpty(allocation)) {
    *failure = @"METALFX_RATIO";
    return nil;
  }
  if (current != nil && current.metal4 == curM4 && current.pixelFormat == pixelFormat && current.hdr == hdr &&
      LibretroMetalFXSizeEqual(current.inputSize, allocation) &&
      LibretroMetalFXSizeEqual(current.requestedOutputSize, output)) {
    return current;
  }
  if (failedCode != nil && failedMetal4 == curM4 && failedFormat == pixelFormat &&
      LibretroMetalFXSizeEqual(failedInput, allocation) && LibretroMetalFXSizeEqual(failedOutput, output)) {
    *failure = failedCode;
    return nil;
  }
  if (LibretroMetalFXSizeEqual(_askedInput[index], allocation) &&
      LibretroMetalFXSizeEqual(_askedOutput[index], output) && _askedFormat[index] == pixelFormat) {
    _askedFrames[index]++;
  } else {
    _askedInput[index] = allocation;
    _askedOutput[index] = output;
    _askedFormat[index] = pixelFormat;
    _askedFrames[index] = 1;
  }
  if (synchronous) {
    NSString *code = nil;
    LibretroMetalFXScreen *screen = [self buildScreenAtIndex:index
                                                     content:content
                                                       input:allocation
                                                      output:output
                                                 pixelFormat:pixelFormat
                                                         hdr:hdr
                                                  generation:generation
                                                asynchronous:NO
                                                     failure:&code];
    if (screen == nil) *failure = code ?: @"METALFX_CREATE";
    return screen;
  }
  if (!building && _askedFrames[index] >= LIBRETRO_METALFX_STABLE_FRAMES) {
    os_unfair_lock_lock(&_lock);
    const BOOL start = !_shutDown && !_building[index] && generation == _generation;
    if (start) _building[index] = YES;
    os_unfair_lock_unlock(&_lock);
    if (start) {
      __weak LibretroMetalFXUpscaler *weakSelf = self;
      dispatch_async(_queue, ^{
        NSString *code = nil;
        [weakSelf buildScreenAtIndex:index
                             content:content
                               input:allocation
                              output:output
                         pixelFormat:pixelFormat
                                 hdr:hdr
                          generation:generation
                        asynchronous:YES
                             failure:&code];
      });
    }
  }
  *failure = @"METALFX_PENDING";
  return nil;
}

- (nullable LibretroMetalFXScreen *)buildScreenAtIndex:(NSUInteger)index
                                               content:(LibretroMetalFXSize)content
                                                 input:(LibretroMetalFXSize)input
                                                output:(LibretroMetalFXSize)output
                                           pixelFormat:(MTLPixelFormat)pixelFormat
                                                   hdr:(BOOL)hdr
                                            generation:(uint64_t)generation
                                          asynchronous:(BOOL)asynchronous
                                               failure:(NSString *_Nullable *_Nonnull)failure {
  os_unfair_lock_lock(&_lock);
  const BOOL staleBeforeBuild = _shutDown || generation != _generation;
  if (staleBeforeBuild && asynchronous) _building[index] = NO;
  os_unfair_lock_unlock(&_lock);
  if (staleBeforeBuild) {
    *failure = nil;
    return nil;
  }
  const CFTimeInterval start = CACurrentMediaTime();
  NSString *code = nil;
  LibretroMetalFXScreen *screen = LibretroMetalFXBuildScreen(_runtime, content, input, output, pixelFormat, hdr, &code);
  const double milliseconds = (CACurrentMediaTime() - start) * 1000.0;
  BOOL installed = NO;
  NSUInteger bytes = 0;
  LibretroMetalFXScreen *replaced = nil;
  os_unfair_lock_lock(&_lock);
  if (asynchronous) _building[index] = NO;
  const BOOL discarded = _shutDown || generation != _generation;
  if (!discarded) {
    if (screen != nil) {
      replaced = _built[index];
      _built[index] = screen;
      _failedCode[index] = nil;
      installed = YES;
    } else {
      _failedInput[index] = input;
      _failedOutput[index] = output;
      _failedFormat[index] = pixelFormat;
      _failedMetal4[index] = _runtime.metal4Active;
      _failedCode[index] = code;
    }
    [self recountLocked];
    bytes = _bytes;
  }
  os_unfair_lock_unlock(&_lock);
  if (replaced != nil) [self retireScreen:replaced];
  if (discarded && screen != nil) [self retireScreen:screen];
  void (^diagnostic)(NSString *) = self.diagnosticHandler;
  if (diagnostic != nil) {
    const LibretroMetalFXSize builtOut = screen != nil ? screen.outputSize : output;
    NSString *fallbackNote =
        (screen != nil && !LibretroMetalFXSizeEqual(builtOut, output))
            ? [NSString stringWithFormat:@" (fallback_from=%lux%lu)", (unsigned long)output.width,
                                         (unsigned long)output.height]
            : @"";
    diagnostic([NSString stringWithFormat:@"[rb-metalfx] screen=%lu m4=%d hdr=%d in=%lux%lu out=%lux%lu%@ %@ "
                                          @"create_ms=%.1f texture_bytes=%lu%@",
                                          (unsigned long)index, _runtime.metal4Active ? 1 : 0, hdr ? 1 : 0,
                                          (unsigned long)input.width, (unsigned long)input.height,
                                          (unsigned long)builtOut.width, (unsigned long)builtOut.height, fallbackNote,
                                          screen != nil ? @"built" : [@"failed " stringByAppendingString:code ?: @""],
                                          milliseconds, (unsigned long)bytes, discarded ? @" discarded" : @""]);
  }
  *failure = code;
  return installed ? screen : nil;
}

- (nullable id<MTLTexture>)encodeScreen:(LibretroMetalFXScreen *)screen
                                  input:(id<MTLTexture>)input
                                 output:(id<MTLTexture>)output
                                content:(LibretroMetalFXSize)content
                                runtime:(LibretroMetal4Runtime *)runtime {
  if (screen == nil || input == nil || output == nil || runtime == nil) return nil;
  const BOOL ok = [runtime encodeMetalFXSpatialScaler:screen.scaler
                                                input:input
                                         contentWidth:content.width
                                        contentHeight:content.height
                                               output:output];
  return ok ? output : nil;
}

- (nullable id<MTLTexture>)encodeScreen:(LibretroMetalFXScreen *)screen
                                content:(LibretroMetalFXSize)content
                                runtime:(LibretroMetal4Runtime *)runtime {
  if (screen == nil) return nil;
  return [self encodeScreen:screen input:screen.input output:screen.output content:content runtime:runtime];
}

- (void)keepScreens:(NSUInteger)count {
  NSMutableArray<LibretroMetalFXScreen *> *retired = [NSMutableArray array];
  os_unfair_lock_lock(&_lock);
  for (NSUInteger index = count; index < LIBRETRO_METALFX_SCREENS; index++) {
    if (_built[index] != nil) [retired addObject:_built[index]];
    _built[index] = nil;
    _failedCode[index] = nil;
  }
  [self recountLocked];
  os_unfair_lock_unlock(&_lock);
  for (LibretroMetalFXScreen *old in retired) [self retireScreen:old];
  for (NSUInteger index = count; index < LIBRETRO_METALFX_SCREENS; index++) _askedFrames[index] = 0;
}

- (void)reset {
  NSMutableArray<LibretroMetalFXScreen *> *retired = [NSMutableArray array];
  os_unfair_lock_lock(&_lock);
  _generation++;
  for (NSUInteger index = 0; index < LIBRETRO_METALFX_SCREENS; index++) {
    if (_built[index] != nil) [retired addObject:_built[index]];
    _built[index] = nil;
    _failedCode[index] = nil;
  }
  _bytes = 0;
  os_unfair_lock_unlock(&_lock);
  for (LibretroMetalFXScreen *old in retired) [self retireScreen:old];
  for (NSUInteger index = 0; index < LIBRETRO_METALFX_SCREENS; index++) _askedFrames[index] = 0;
}

- (void)shutdown {
  NSMutableArray<LibretroMetalFXScreen *> *retired = [NSMutableArray array];
  os_unfair_lock_lock(&_lock);
  _shutDown = YES;
  _generation++;
  for (NSUInteger index = 0; index < LIBRETRO_METALFX_SCREENS; index++) {
    if (_built[index] != nil) [retired addObject:_built[index]];
    _built[index] = nil;
    _failedCode[index] = nil;
  }
  _bytes = 0;
  os_unfair_lock_unlock(&_lock);
  self.diagnosticHandler = nil;
  for (LibretroMetalFXScreen *old in retired) [self retireScreen:old];
  for (NSUInteger index = 0; index < LIBRETRO_METALFX_SCREENS; index++) _askedFrames[index] = 0;
  // Drain any in-flight asynchronous scaler creation before _runtime tears down.
  if (_queue != nil) {
    dispatch_sync(_queue, ^{});
  }
}

@end

@interface LibretroMetalPresenter ()
@property(atomic, copy, readwrite, nullable) NSString *slangFailureCode;
@property(atomic, readwrite) BOOL metalFXActive;
@property(atomic, copy, readwrite, nullable) NSString *metalFXFailureCode;
@property(atomic, readwrite) BOOL hdrActive;
@property(atomic, readwrite) BOOL frameInterpActive;
@property(atomic, copy, readwrite) NSString *frameInterpStatus;
@end

/// The preceding selection stays alive until a provisional slang frame has
/// really completed.
@interface LibretroPresenterShaderState : NSObject
@property(nonatomic, strong, nullable) LibretroShaderPreset *preset;
@property(nonatomic, assign) LibretroShaderFilter filter;
@property(nonatomic, strong, nullable) NeoSlangProgram *program;
@property(nonatomic, assign) CFTimeInterval lastEncode;
@property(nonatomic, copy, nullable) NSString *identifier;
@property(nonatomic, copy) NSDictionary *slots;
@property(nonatomic, copy) NSData *values;
@property(nonatomic, copy) NSData *minimums;
@property(nonatomic, copy) NSData *maximums;
@property(nonatomic, assign) uint32_t distortMask;
@property(nonatomic, strong, nullable) NSMutableArray<NeoSlangChain *> *chains;
@property(nonatomic, copy, nullable) NSDictionary *parameters;
@end

@implementation LibretroPresenterShaderState
@end

@implementation LibretroMetalPresenter {
  _Atomic bool _shutDown;
  CAMetalLayer *_layer;
  LibretroMetal4Runtime *_runtime;
  id<MTLLibrary> _postLibrary;
  NSMutableDictionary<NSString *, id<MTLRenderPipelineState>> *_formatPipelines;
  id<MTLSamplerState> _nearest;
  id<MTLSamplerState> _linear;
  dispatch_semaphore_t _inFlight;
  NSMutableData *_conversion;
  BOOL _packed565;
  os_unfair_lock _lock;

  // Video presentation settings & display EDR/ProMotion state (under _lock).
  LibretroVideoSettings _videoSettings;
  float _potentialEDRHeadroom;
  float _currentEDRHeadroom;
  NSInteger _displayMaxRefreshRate;
  BOOL _onExternalDisplay;
  BOOL _layerHdrConfigured;

  // Upload ring, emulation thread.
  id<MTLTexture> _uploads[LIBRETRO_UPLOAD_SLOTS];
  dispatch_group_t _uploadReaders[LIBRETRO_UPLOAD_SLOTS];
  NSUInteger _uploadIndex;
  BOOL _loggedUnsupportedFormat;
  uint32_t _frameCount;
  uint32_t _slotCounter;

  // Zero-copy software frames, emulation thread.
  id<MTLBuffer> _frameBuffers[LIBRETRO_FRAME_BUFFERS];
  dispatch_group_t _frameBufferReaders[LIBRETRO_FRAME_BUFFERS];
  NSUInteger _frameBufferNext;
  NSInteger _frameBufferGiven;
  size_t _frameBufferPitch;

  // Duplicate software frame detection for Frame Interpolation (emulation thread).
  uint64_t _lastSoftwareHash;
  unsigned _lastSoftwareWidth;
  unsigned _lastSoftwareHeight;
  enum retro_pixel_format _lastSoftwareFormat;
  BOOL _hasSoftwareHash;

  // Last frame, emulation thread (_lastShared under _lock).
  id<MTLTexture> _lastTexture;
  unsigned _lastWidth;
  unsigned _lastHeight;
  BOOL _lastFlipped;
  NSInteger _lastSlot;
  BOOL _lastShared;
  NSUInteger _lastDrawableWidth;
  NSUInteger _lastDrawableHeight;

  // Active preset, emulation thread.
  LibretroShaderPreset *_activePreset;
  LibretroShaderFilter _presetFilter;
  id<MTLTexture> _presetHdrIntermediate;
  NeoSlangProgram *_slangProgram;
  CFTimeInterval _slangLastEncode;

  // Under _lock.
  NSArray<LibretroPresenterScreen *> *_screens;
  CGSize _screensSize;
  NSArray<LibretroPresenterScreen *> *_previousScreens;
  CGSize _previousSize;
  NSArray<NSValue *> *_mappings;
  NSString *_presetIdentifier;
  NSDictionary<NSString *, NSNumber *> *_parameterSlots;
  float _parameterValues[LIBRETRO_SHADER_SLOTS];
  float _parameterMinimum[LIBRETRO_SHADER_SLOTS];
  float _parameterMaximum[LIBRETRO_SHADER_SLOTS];
  uint32_t _distortMask;
  NSMutableArray<NeoSlangChain *> *_slangChains;
  NSDictionary<NSString *, NSNumber *> *_slangParameters;
  void (^_slangActivationCompletion)(BOOL, NSString *);
  LibretroPresenterShaderState *_slangPreviousState;
  double _gpuSamples[LIBRETRO_GPU_SAMPLES];
  NSUInteger _gpuSampleCount;
  NSUInteger _gpuSampleNext;
  uint64_t _gpuGeneration;
  _Atomic double _emaGpuMs;
  _Atomic uint64_t _presentedDrawableCount;
  _Atomic uint64_t _fiEmittedFrameCount;
  _Atomic uint32_t _metalFXOutputWidth;
  _Atomic uint32_t _metalFXOutputHeight;

  // Immutable after init.
  NSArray<LibretroPresenterScreen *> *_defaultScreens;

  // MetalFX Spatial (emulation thread).
  LibretroMetalFXUpscaler *_metalFX;
  BOOL _metalFXHeld;
  BOOL _metalFXDrewLastFrame;
  NSInteger _metalFXOverride;
  BOOL _metalFXSynchronous;

  // Frame Interpolation (emulation thread).
  BOOL _fiPsosAttempted;
  id<MTLComputePipelineState> _fiPyramidPSO;
  id<MTLComputePipelineState> _fiCoarsePSO;
  id<MTLComputePipelineState> _fiFinePSO;
  id<MTLComputePipelineState> _fiUpsamplePSO;
  id _mfxInterpolator;
  id<MTLFence> _fiFence;
  id<MTLTexture> _fiSourceTex;
  id<MTLTexture> _fiColor[2];
  id<MTLTexture> _fiFine[LIBRETRO_FI_LUMA_SLOTS];
  id<MTLTexture> _fiCoarse[LIBRETRO_FI_LUMA_SLOTS];
  id<MTLTexture> _fiDepthTex;
  id<MTLTexture> _fiMotionTex;
  id<MTLTexture> _fiMidTex;
  id<MTLBuffer> _fiCoarseMvBuf;
  id<MTLBuffer> _fiFineMvBuf;
  id<MTLBuffer> _fiCountersBuf;
  id<MTLBuffer> _fiSceneCutBuf;
  uint32_t _fiSrcW;
  uint32_t _fiSrcH;
  uint32_t _fiColorW;
  uint32_t _fiColorH;
  uint32_t _fiFineW;
  uint32_t _fiFineH;
  uint32_t _fiCoarseW;
  uint32_t _fiCoarseH;
  uint32_t _fiCoarseBx;
  uint32_t _fiCoarseBy;
  uint32_t _fiFineBx;
  uint32_t _fiFineBy;
  BOOL _fiWasMetal4;
  BOOL _fiDepthCleared;
  uint32_t _fiColorSlot;
  uint32_t _fiLumaSlot;
  uint32_t _fiFramesSeen;
  BOOL _fiResetNext;
  uint32_t _fiDupCountSinceUnique;
  BOOL _fiSkipNextDupPresent;
  uint32_t _fiOverBudgetFrames;
  uint32_t _fiBudgetHoldoffFrames;
  uint32_t _mfxOverBudgetFrames;
  uint32_t _mfxBudgetHoldoffFrames;
  __weak LibretroMetalFXScreen *_fiMfxCacheScreen;
  LibretroVideoSettings _fiMfxCacheSettings;
  float _fiMfxCacheEdrHeadroom;
  uint32_t _fiMfxCachePartW;
  uint32_t _fiMfxCachePartH;
  BOOL _fiMfxCacheValid;

  // VideoToolbox Low-Latency FI (emulation thread).
  LibretroVTFrameInterpolator *_vtFi;
  uint32_t _vtFiW;
  uint32_t _vtFiH;

  // Self-calibrated DVFS clock-scale estimator fed by the final present CB,
  // plus a phase-locked 120-frame reference ring mirroring _gpuSamples.
  RBGpuDvfsEstimator *_gpuDvfsEstimator;
  double _dvfsRefSamples[LIBRETRO_GPU_SAMPLES];
  NSUInteger _dvfsRefCount;
  NSUInteger _dvfsRefNext;
  uint64_t _dvfsRefGeneration;
  uint64_t _dvfsRefConfigKey;
  BOOL _dvfsRefHasConfig;
}

- (nullable instancetype)initWithLayer:(CAMetalLayer *)layer {
  self = [super init];
  if (self == nil) return nil;
  _device = MTLCreateSystemDefaultDevice();
  if (_device == nil) return nil;
  _lock = OS_UNFAIR_LOCK_INIT;
  _gpuDvfsEstimator = [[RBGpuDvfsEstimator alloc] init];
  _layer = layer;
  _runtime = [[LibretroMetal4Runtime alloc] initWithDevice:_device];
  if (_runtime == nil) return nil;

  _videoSettings = LibretroVideoSettingsDefault();
  _potentialEDRHeadroom = 1.0f;
  _currentEDRHeadroom = 1.0f;
  _displayMaxRefreshRate = 60;
  _onExternalDisplay = NO;
  if ([NSThread isMainThread]) {
    UIScreen *mainScreen = UIScreen.mainScreen;
    if (mainScreen != nil) {
      _displayMaxRefreshRate = MAX((NSInteger)60, mainScreen.maximumFramesPerSecond);
      if (@available(iOS 16.0, *)) {
        _potentialEDRHeadroom = (float)fmax(1.0, mainScreen.potentialEDRHeadroom);
        _currentEDRHeadroom = (float)fmax(1.0, mainScreen.currentEDRHeadroom);
      }
    }
  }

  layer.device = _device;
  layer.framebufferOnly = YES;
  layer.maximumDrawableCount = 3;
  [self applyLayerPixelFormatOnCurrentThreadWantHdr:NO force:YES];
  [_runtime attachLayerResidency:layer];

  _formatPipelines = [NSMutableDictionary dictionary];
  NSError *error = nil;
  id<MTLRenderPipelineState> passthrough = [self pipelineForPreset:nil pixelFormat:MTLPixelFormatBGRA8Unorm error:&error];
  if (passthrough == nil) {
    NSLog(@"[Libretro] Metal pass-through pipeline failed: %@", error);
    return nil;
  }

  // Compile OLED HDR/EDR, GBA color correction, Sharp 2D & FI compute library.
  MTLCompileOptions *postOpts = [MTLCompileOptions new];
  postOpts.languageVersion = (MTLLanguageVersion)LibretroShaderLanguageVersion;
  NSError *postErr = nil;
  _postLibrary = [_device newLibraryWithSource:LibretroPostShadersSource() options:postOpts error:&postErr];
  if (_postLibrary == nil) {
    NSLog(@"[Libretro] post-processing MSL compilation failed: %@", postErr);
  }

  MTLSamplerDescriptor *sampler = [MTLSamplerDescriptor new];
  sampler.sAddressMode = MTLSamplerAddressModeClampToEdge;
  sampler.tAddressMode = MTLSamplerAddressModeClampToEdge;
  sampler.minFilter = MTLSamplerMinMagFilterNearest;
  sampler.magFilter = MTLSamplerMinMagFilterNearest;
  sampler.supportArgumentBuffers = YES;
  _nearest = [_device newSamplerStateWithDescriptor:sampler];
  sampler.minFilter = MTLSamplerMinMagFilterLinear;
  sampler.magFilter = MTLSamplerMinMagFilterLinear;
  _linear = [_device newSamplerStateWithDescriptor:sampler];
  if (_nearest == nil || _linear == nil) return nil;

  _inFlight = dispatch_semaphore_create(LIBRETRO_FRAMES_IN_FLIGHT);
  _conversion = [NSMutableData data];
  if (@available(iOS 13.0, *)) _packed565 = [_device supportsFamily:MTLGPUFamilyApple2];
  for (NSUInteger slot = 0; slot < LIBRETRO_UPLOAD_SLOTS; slot++) _uploadReaders[slot] = dispatch_group_create();
  for (NSUInteger index = 0; index < LIBRETRO_FRAME_BUFFERS; index++) {
    _frameBufferReaders[index] = dispatch_group_create();
  }
  _frameBufferGiven = -1;
  _lastSlot = -1;
  _aspectRatio = 4.0f / 3.0f;
  _presetFilter = LibretroShaderFilterFollowSmoothing;
  _parameterSlots = @{};
  _screens = @[];
  _previousScreens = @[];
  _mappings = @[];
  _defaultScreens = @[ [LibretroPresenterScreen screenWithSource:LibretroRectUnit
                                                         container:LibretroRectUnit
                                                            format:LibretroScreenFormatOriginal
                                                       touchScreen:NO] ];
  atomic_init(&_shutDown, false);
  atomic_init(&_emaGpuMs, 0.0);
  atomic_init(&_presentedDrawableCount, 0u);
  atomic_init(&_fiEmittedFrameCount, 0u);
  atomic_init(&_metalFXOutputWidth, 0u);
  atomic_init(&_metalFXOutputHeight, 0u);
  _metalFXSupported = [LibretroMetal4Runtime supportsMetalFXSpatialOnDevice:_device];
  if (_metalFXSupported) _metalFX = [[LibretroMetalFXUpscaler alloc] initWithRuntime:_runtime];
  _metalFXFrameInterpSupported = [LibretroMetal4Runtime supportsMetalFXFrameInterpolationOnDevice:_device];
  _videoToolboxFrameInterpSupported = [LibretroVTFrameInterpolator isAvailable];
  _frameInterpSupported = _metalFXFrameInterpSupported || _videoToolboxFrameInterpSupported;
  _frameInterpStatus = @"off";
  return self;
}

- (void)dealloc {
  [self shutdown];
}

- (uint64_t)presentedDrawableCount {
  return atomic_load(&_presentedDrawableCount);
}

- (uint64_t)fiEmittedFrameCount {
  return atomic_load(&_fiEmittedFrameCount);
}

- (uint32_t)metalFXOutputWidth {
  return atomic_load(&_metalFXOutputWidth);
}

- (uint32_t)metalFXOutputHeight {
  return atomic_load(&_metalFXOutputHeight);
}

- (void)shutdown {
  if (atomic_exchange(&_shutDown, true)) return;
  self.diagnosticHandler = nil;
  self.rawFrameTap = nil;
  [self cancelSlangActivation];

  // 1. Drain background MetalFX scaler build queue while _runtime is still alive.
  [_metalFX shutdown];
  _metalFX = nil;

  // 2. Drain GPU work, feedback/completion handlers, and detach all residency sets
  //    while CAMetalLayer is still valid.
  [_runtime shutdown];

  // 3. Ensure every upload/frame-buffer reader group is drained and _inFlight is
  //    restored to its initial count before ARC releases them (prevents libdispatch
  //    DISPATCH_CLIENT_CRASH / SIGTRAP if any callback was delayed or timed out).
  const dispatch_time_t drainTimeout = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC));
  for (NSUInteger slot = 0; slot < LIBRETRO_UPLOAD_SLOTS; slot++) {
    if (_uploadReaders[slot] != nil) dispatch_group_wait(_uploadReaders[slot], drainTimeout);
  }
  for (NSUInteger index = 0; index < LIBRETRO_FRAME_BUFFERS; index++) {
    if (_frameBufferReaders[index] != nil) dispatch_group_wait(_frameBufferReaders[index], drainTimeout);
  }
  if (_inFlight != nil) {
    NSInteger acquired = 0;
    while (acquired < LIBRETRO_FRAMES_IN_FLIGHT && dispatch_semaphore_wait(_inFlight, DISPATCH_TIME_NOW) == 0) {
      acquired++;
    }
    for (NSInteger i = 0; i < LIBRETRO_FRAMES_IN_FLIGHT; i++) {
      dispatch_semaphore_signal(_inFlight);
    }
  }

  // 4. Release Frame Interpolator, VideoToolbox session, shaders and textures.
  [self releaseFrameInterpolator];
  _lastTexture = nil;
  _lastWidth = 0;
  _lastHeight = 0;
  _lastSlot = -1;
  for (NSUInteger slot = 0; slot < LIBRETRO_UPLOAD_SLOTS; slot++) _uploads[slot] = nil;
  for (NSUInteger index = 0; index < LIBRETRO_FRAME_BUFFERS; index++) _frameBuffers[index] = nil;
  _presetHdrIntermediate = nil;
  _activePreset = nil;
  _slangProgram = nil;
  os_unfair_lock_lock(&_lock);
  _slangChains = nil;
  _slangParameters = nil;
  _slangPreviousState = nil;
  _lastShared = NO;
  os_unfair_lock_unlock(&_lock);
  [_formatPipelines removeAllObjects];
  _postLibrary = nil;
  _nearest = nil;
  _linear = nil;
  _runtime = nil;
  _layer = nil;
}

- (BOOL)metal4Active {
  return _runtime.metal4Active;
}

- (float)currentEDRHeadroom {
  os_unfair_lock_lock(&_lock);
  const float headroom = _currentEDRHeadroom;
  os_unfair_lock_unlock(&_lock);
  return headroom;
}

#pragma mark - Video Settings & HDR/EDR Layer Configuration

- (LibretroVideoSettings)videoSettings {
  os_unfair_lock_lock(&_lock);
  LibretroVideoSettings copy = _videoSettings;
  os_unfair_lock_unlock(&_lock);
  return copy;
}

- (void)setVideoSettings:(LibretroVideoSettings)videoSettings {
  if (atomic_load(&_shutDown)) return;
  LibretroVideoSettings clamped = LibretroVideoSettingsClamp(videoSettings);
  BOOL wantHdr = NO;
  BOOL changed = NO;
  os_unfair_lock_lock(&_lock);
  changed = !LibretroVideoSettingsEqual(_videoSettings, clamped);
  _videoSettings = clamped;
  wantHdr = clamped.hdrEnabled && (_potentialEDRHeadroom > 1.05f);
  if (changed) {
    _gpuGeneration++;
    _gpuSampleCount = 0;
    _gpuSampleNext = 0;
  }
  os_unfair_lock_unlock(&_lock);
  self.metalFXEnabled = (clamped.upscaleMode == LibretroVideoUpscaleModeMetalFX);
  [self scheduleLayerPixelFormatWantHdr:wantHdr];
}

- (void)updateDisplayPotentialEDRHeadroom:(float)potentialHeadroom
                       currentEDRHeadroom:(float)currentHeadroom
                           maxRefreshRate:(NSInteger)maxRefreshRate
                        onExternalDisplay:(BOOL)onExternalDisplay {
  if (atomic_load(&_shutDown)) return;
  BOOL wantHdr = NO;
  os_unfair_lock_lock(&_lock);
  _potentialEDRHeadroom = fmaxf(1.0f, isfinite(potentialHeadroom) ? potentialHeadroom : 1.0f);
  _currentEDRHeadroom = fmaxf(1.0f, isfinite(currentHeadroom) ? currentHeadroom : 1.0f);
  _displayMaxRefreshRate = MAX((NSInteger)60, maxRefreshRate);
  _onExternalDisplay = onExternalDisplay;
  wantHdr = _videoSettings.hdrEnabled && (_potentialEDRHeadroom > 1.05f);
  os_unfair_lock_unlock(&_lock);
  [self scheduleLayerPixelFormatWantHdr:wantHdr];
}

- (void)scheduleLayerPixelFormatWantHdr:(BOOL)wantHdr {
  if ([NSThread isMainThread]) {
    [self applyLayerPixelFormatOnCurrentThreadWantHdr:wantHdr force:NO];
    return;
  }
  __weak LibretroMetalPresenter *weakSelf = self;
  dispatch_async(dispatch_get_main_queue(), ^{
    [weakSelf applyLayerPixelFormatOnCurrentThreadWantHdr:wantHdr force:NO];
  });
}

- (void)applyLayerPixelFormatOnCurrentThreadWantHdr:(BOOL)wantHdr force:(BOOL)force {
  if (atomic_load(&_shutDown) || _layer == nil) return;
  if (!force && _layerHdrConfigured == wantHdr) {
    self.hdrActive = wantHdr;
    return;
  }
  _layerHdrConfigured = wantHdr;
  if (wantHdr) {
    _layer.pixelFormat = MTLPixelFormatRGBA16Float;
    _layer.wantsExtendedDynamicRangeContent = YES;
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearSRGB);
    if (cs != NULL) {
      _layer.colorspace = cs;
      CGColorSpaceRelease(cs);
    }
  } else {
    _layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    _layer.wantsExtendedDynamicRangeContent = NO;
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (cs != NULL) {
      _layer.colorspace = cs;
      CGColorSpaceRelease(cs);
    }
  }
  self.hdrActive = wantHdr;
}

#pragma mark - Pipelines

- (nullable id<MTLRenderPipelineState>)pipelineForPreset:(nullable LibretroShaderPreset *)preset
                                             pixelFormat:(MTLPixelFormat)pixelFormat
                                                   error:(NSError *_Nullable *_Nullable)error {
  NSString *key = [NSString stringWithFormat:@"preset:%@|%lu", preset.identifier ?: @"__passthrough__",
                                             (unsigned long)pixelFormat];
  id<MTLRenderPipelineState> cached = _formatPipelines[key];
  if (cached != nil) return cached;

  NSString *source = [LibretroShaderLibrary sourceForPreset:preset];
  MTLCompileOptions *options = [MTLCompileOptions new];
  options.languageVersion = (MTLLanguageVersion)LibretroShaderLanguageVersion;
  NSError *compileError = nil;
  id<MTLLibrary> library = [_device newLibraryWithSource:source options:options error:&compileError];
  if (library == nil) {
    if (error != NULL) {
      *error = compileError != nil ? compileError
                                   : [NSError errorWithDomain:kLibretroPresenterErrorDomain
                                                         code:LibretroPresenterErrorCompilation
                                                     userInfo:nil];
    }
    return nil;
  }
  id<MTLFunction> vertexFunction = [library newFunctionWithName:@"neostation_vertex"];
  id<MTLFunction> fragmentFunction = [library newFunctionWithName:@"neostation_fragment"];
  if (vertexFunction == nil || fragmentFunction == nil) {
    if (error != NULL) {
      NSString *missing = vertexFunction == nil ? @"neostation_vertex" : @"neostation_fragment";
      *error = [NSError errorWithDomain:kLibretroPresenterErrorDomain
                                   code:LibretroPresenterErrorMissingFunction
                               userInfo:@{@"function" : missing}];
    }
    return nil;
  }
  MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
  descriptor.vertexFunction = vertexFunction;
  descriptor.fragmentFunction = fragmentFunction;
  descriptor.colorAttachments[0].pixelFormat = pixelFormat;
  NSError *pipelineError = nil;
  id<MTLRenderPipelineState> pipeline = [_device newRenderPipelineStateWithDescriptor:descriptor error:&pipelineError];
  if (pipeline == nil) {
    if (error != NULL) {
      *error = pipelineError != nil ? pipelineError
                                    : [NSError errorWithDomain:kLibretroPresenterErrorDomain
                                                          code:LibretroPresenterErrorPipeline
                                                      userInfo:nil];
    }
    return nil;
  }
  _formatPipelines[key] = pipeline;
  return pipeline;
}

- (nullable id<MTLRenderPipelineState>)postPipelineNamed:(NSString *)fragmentName
                                             pixelFormat:(MTLPixelFormat)pixelFormat {
  if (_postLibrary == nil) return nil;
  NSString *key = [NSString stringWithFormat:@"post:%@|%lu", fragmentName, (unsigned long)pixelFormat];
  id<MTLRenderPipelineState> cached = _formatPipelines[key];
  if (cached != nil) return cached;
  id<MTLFunction> vf = [_postLibrary newFunctionWithName:@"libretro_post_vertex"];
  id<MTLFunction> ff = [_postLibrary newFunctionWithName:fragmentName];
  if (vf == nil || ff == nil) return nil;
  MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
  desc.vertexFunction = vf;
  desc.fragmentFunction = ff;
  desc.colorAttachments[0].pixelFormat = pixelFormat;
  NSError *err = nil;
  id<MTLRenderPipelineState> pso = [_device newRenderPipelineStateWithDescriptor:desc error:&err];
  if (pso != nil) _formatPipelines[key] = pso;
  return pso;
}

- (BOOL)setShaderPreset:(nullable LibretroShaderPreset *)preset
             parameters:(nullable NSDictionary<NSString *, NSNumber *> *)parameters
                  error:(NSError *_Nullable *_Nullable)error {
  [self cancelSlangActivation];
  if (preset != nil && ![preset isKindOfClass:[LibretroShaderPreset class]]) preset = nil;
  if (preset == nil) {
    [self deactivatePreset];
    return YES;
  }
  NSString *identifier = [preset.identifier copy];
  NSError *compileError = nil;
  id<MTLRenderPipelineState> pipeline = [self pipelineForPreset:preset
                                                    pixelFormat:MTLPixelFormatBGRA8Unorm
                                                          error:&compileError];
  if (pipeline == nil) {
    NSLog(@"[Libretro] shader preset %@ unavailable: %@", identifier, compileError);
    if (error != NULL) {
      *error = compileError != nil ? compileError
                                   : [NSError errorWithDomain:kLibretroPresenterErrorDomain
                                                         code:LibretroPresenterErrorCompilation
                                                     userInfo:nil];
    }
    return NO;
  }

  NSDictionary<NSString *, NSNumber *> *resolved = [preset resolvedParameters:parameters];
  float values[LIBRETRO_SHADER_SLOTS];
  float minimum[LIBRETRO_SHADER_SLOTS];
  float maximum[LIBRETRO_SHADER_SLOTS];
  memset(values, 0, sizeof(values));
  memset(minimum, 0, sizeof(minimum));
  memset(maximum, 0, sizeof(maximum));
  uint32_t distortMask = 0;
  NSMutableDictionary<NSString *, NSNumber *> *slots = [NSMutableDictionary dictionary];
  for (LibretroShaderParameter *parameter in preset.parameters) {
    const NSUInteger slot = parameter.slot;
    if (slot >= LIBRETRO_SHADER_SLOTS || parameter.identifier == nil) continue;
    NSNumber *value = resolved[parameter.identifier];
    values[slot] = value != nil ? value.floatValue : parameter.defaultValue;
    minimum[slot] = parameter.minimum;
    maximum[slot] = parameter.maximum;
    if (parameter.distortsGeometry) distortMask |= (uint32_t)1u << slot;
    slots[parameter.identifier] = @(slot);
  }

  NSDictionary<NSString *, NSNumber *> *frozenSlots = [slots copy];
  _activePreset = preset;
  _presetFilter = preset.filter;
  _slangProgram = nil;
  [_runtime retireExternalAllocations];
  os_unfair_lock_lock(&_lock);
  _slangChains = nil;
  _slangParameters = nil;
  const BOOL changed = ![_presetIdentifier isEqualToString:identifier];
  _presetIdentifier = identifier;
  _parameterSlots = frozenSlots;
  memcpy(_parameterValues, values, sizeof(values));
  memcpy(_parameterMinimum, minimum, sizeof(minimum));
  memcpy(_parameterMaximum, maximum, sizeof(maximum));
  _distortMask = distortMask;
  if (changed) {
    _gpuGeneration++;
    _gpuSampleCount = 0;
    _gpuSampleNext = 0;
  }
  os_unfair_lock_unlock(&_lock);
  return YES;
}

- (void)deactivatePreset {
  [self cancelSlangActivation];
  _activePreset = nil;
  _presetFilter = LibretroShaderFilterFollowSmoothing;
  _slangProgram = nil;
  if (_presetHdrIntermediate != nil) {
    [_runtime retireAllocation:_presetHdrIntermediate];
    _presetHdrIntermediate = nil;
  }
  [_runtime retireExternalAllocations];
  self.slangFailureCode = nil;
  os_unfair_lock_lock(&_lock);
  _slangChains = nil;
  _slangParameters = nil;
  const BOOL changed = _presetIdentifier != nil;
  _presetIdentifier = nil;
  _parameterSlots = @{};
  memset(_parameterValues, 0, sizeof(_parameterValues));
  memset(_parameterMinimum, 0, sizeof(_parameterMinimum));
  memset(_parameterMaximum, 0, sizeof(_parameterMaximum));
  _distortMask = 0;
  if (changed) {
    _gpuGeneration++;
    _gpuSampleCount = 0;
    _gpuSampleNext = 0;
  }
  os_unfair_lock_unlock(&_lock);
}

- (void)setShaderParameter:(NSString *)identifier value:(float)value {
  if (![identifier isKindOfClass:[NSString class]] || !isfinite(value)) return;
  os_unfair_lock_lock(&_lock);
  if (_slangChains != nil) {
    NSMutableDictionary<NSString *, NSNumber *> *values =
        [_slangParameters mutableCopy] ?: [NSMutableDictionary dictionary];
    values[identifier] = @(value);
    _slangParameters = [values copy];
    for (NeoSlangChain *chain in _slangChains) [chain setParameter:identifier value:value];
    os_unfair_lock_unlock(&_lock);
    return;
  }
  NSNumber *slot = _parameterSlots[identifier];
  if (slot != nil) {
    const NSUInteger index = slot.unsignedIntegerValue;
    if (index < LIBRETRO_SHADER_SLOTS) {
      _parameterValues[index] = fminf(fmaxf(value, _parameterMinimum[index]), _parameterMaximum[index]);
    }
  }
  os_unfair_lock_unlock(&_lock);
}

- (void)setSlangProgram:(nullable NeoSlangProgram *)program
             identifier:(nullable NSString *)identifier
             parameters:(nullable NSDictionary<NSString *, NSNumber *> *)parameters {
  [self setSlangProgram:program identifier:identifier parameters:parameters completion:nil];
}

- (void)cancelSlangActivation {
  os_unfair_lock_lock(&_lock);
  void (^completion)(BOOL, NSString *) = _slangActivationCompletion;
  _slangActivationCompletion = nil;
  _slangPreviousState = nil;
  _gpuGeneration++;
  os_unfair_lock_unlock(&_lock);
  if (completion != nil) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, @"SHADER_SUPERSEDED"); });
}

- (void)invalidatePendingSlangActivation {
  os_unfair_lock_lock(&_lock);
  void (^completion)(BOOL, NSString *) = _slangActivationCompletion;
  _slangActivationCompletion = nil;
  if (_slangPreviousState != nil || completion != nil) _gpuGeneration++;
  os_unfair_lock_unlock(&_lock);
  if (completion != nil) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, @"SHADER_SUPERSEDED"); });
}

- (LibretroPresenterShaderState *)currentShaderState {
  LibretroPresenterShaderState *state = [LibretroPresenterShaderState new];
  state.preset = _activePreset;
  state.filter = _presetFilter;
  state.program = _slangProgram;
  state.lastEncode = _slangLastEncode;
  os_unfair_lock_lock(&_lock);
  state.identifier = _presetIdentifier;
  state.slots = _parameterSlots;
  state.values = [NSData dataWithBytes:_parameterValues length:sizeof(_parameterValues)];
  state.minimums = [NSData dataWithBytes:_parameterMinimum length:sizeof(_parameterMinimum)];
  state.maximums = [NSData dataWithBytes:_parameterMaximum length:sizeof(_parameterMaximum)];
  state.distortMask = _distortMask;
  state.chains = _slangChains;
  state.parameters = _slangParameters;
  os_unfair_lock_unlock(&_lock);
  return state;
}

- (void)rollbackLastSlangActivation {
  os_unfair_lock_lock(&_lock);
  LibretroPresenterShaderState *state = _slangPreviousState;
  _slangPreviousState = nil;
  if (state != nil) {
    _presetIdentifier = state.identifier;
    _parameterSlots = state.slots;
    memcpy(_parameterValues, state.values.bytes, sizeof(_parameterValues));
    memcpy(_parameterMinimum, state.minimums.bytes, sizeof(_parameterMinimum));
    memcpy(_parameterMaximum, state.maximums.bytes, sizeof(_parameterMaximum));
    _distortMask = state.distortMask;
    _slangChains = state.chains;
    _slangParameters = state.parameters;
    _gpuGeneration++;
    _gpuSampleCount = _gpuSampleNext = 0;
  }
  os_unfair_lock_unlock(&_lock);
  if (state != nil) {
    _activePreset = state.preset;
    _presetFilter = state.filter;
    _slangProgram = state.program;
    _slangLastEncode = state.lastEncode;
  }
}

- (void)setSlangProgram:(nullable NeoSlangProgram *)program
             identifier:(nullable NSString *)identifier
             parameters:(nullable NSDictionary<NSString *, NSNumber *> *)parameters
             completion:(nullable void (^)(BOOL success, NSString *_Nullable failureCode))completion {
  if (program == nil) {
    [self deactivatePreset];
    if (completion != nil) dispatch_async(dispatch_get_main_queue(), ^{ completion(YES, nil); });
    return;
  }
  [self rollbackLastSlangActivation];
  [self cancelSlangActivation];
  LibretroPresenterShaderState *previous = completion != nil ? [self currentShaderState] : nil;
  _activePreset = nil;
  _presetFilter = LibretroShaderFilterFollowSmoothing;
  _slangProgram = program;
  _slangLastEncode = 0;
  [_runtime retireExternalAllocations];
  self.slangFailureCode = nil;
  NSString *name = [identifier copy] ?: program.presetPath;
  os_unfair_lock_lock(&_lock);
  _presetIdentifier = name;
  _parameterSlots = @{};
  memset(_parameterValues, 0, sizeof(_parameterValues));
  memset(_parameterMinimum, 0, sizeof(_parameterMinimum));
  memset(_parameterMaximum, 0, sizeof(_parameterMaximum));
  _distortMask = 0;
  _slangChains = [NSMutableArray array];
  _slangParameters = [parameters isKindOfClass:NSDictionary.class] ? [parameters copy] : @{};
  _slangActivationCompletion = [completion copy];
  _slangPreviousState = previous;
  _gpuGeneration++;
  _gpuSampleCount = 0;
  _gpuSampleNext = 0;
  os_unfair_lock_unlock(&_lock);
}

- (nullable void (^)(BOOL, NSString *_Nullable))takeSlangActivationCompletion {
  os_unfair_lock_lock(&_lock);
  void (^completion)(BOOL, NSString *) = _slangActivationCompletion;
  _slangActivationCompletion = nil;
  os_unfair_lock_unlock(&_lock);
  return completion;
}

- (void)completeSlangActivation:(nullable void (^)(BOOL, NSString *_Nullable))completion
                encodingFailure:(nullable NSString *)encodingFailure
                          gpuOk:(BOOL)gpuOk
                          error:(nullable NSError *)gpuError
                     generation:(uint64_t)generation {
  if (completion == nil) return;
  NSString *failure = encodingFailure;
  if (!gpuOk) {
    failure = @"SHADER_GPU_FAILED";
    NSLog(@"[Libretro] slang activation Metal error: %@", gpuError);
  }
  __weak LibretroMetalPresenter *weakSelf = self;
  dispatch_async(dispatch_get_main_queue(), ^{
    LibretroMetalPresenter *owner = weakSelf;
    BOOL current = NO;
    if (owner != nil) {
      os_unfair_lock_lock(&owner->_lock);
      current = generation == owner->_gpuGeneration;
      if (current && failure == nil) owner->_slangPreviousState = nil;
      os_unfair_lock_unlock(&owner->_lock);
    }
    if (!current) {
      completion(NO, @"SHADER_SUPERSEDED");
    } else {
      if (failure != nil) owner.slangFailureCode = failure;
      completion(failure == nil, failure);
    }
  });
}

- (NSUInteger)slangTextureBytes {
  os_unfair_lock_lock(&_lock);
  NSArray<NeoSlangChain *> *chains = [_slangChains copy];
  os_unfair_lock_unlock(&_lock);
  NSUInteger bytes = 0;
  for (NeoSlangChain *chain in chains) bytes += chain.textureBytes;
  return bytes;
}

- (nullable NSArray<NeoSlangChain *> *)slangChainsForCount:(NSUInteger)count {
  NeoSlangProgram *program = _slangProgram;
  if (program == nil) return nil;
  os_unfair_lock_lock(&_lock);
  NSMutableArray<NeoSlangChain *> *chains = _slangChains;
  if (chains == nil) {
    os_unfair_lock_unlock(&_lock);
    return nil;
  }
  while (chains.count > count) [chains removeLastObject];
  while (chains.count < count) {
    NeoSlangChain *chain = [[NeoSlangChain alloc] initWithProgram:program];
    [chain setParameterValues:SlangValues(program, _slangParameters)];
    [chains addObject:chain];
  }
  NSArray<NeoSlangChain *> *result = [chains copy];
  os_unfair_lock_unlock(&_lock);
  return result;
}

- (nullable NSString *)activePresetIdentifier {
  os_unfair_lock_lock(&_lock);
  NSString *identifier = _presetIdentifier;
  os_unfair_lock_unlock(&_lock);
  return identifier;
}

#pragma mark - Layout (main thread)

- (void)setDrawableSize:(CGSize)size {
  if (atomic_load(&_shutDown) || !(size.width >= 1.0) || !(size.height >= 1.0)) return;
  os_unfair_lock_lock(&_lock);
  if (size.width != _screensSize.width || size.height != _screensSize.height) {
    _previousScreens = _screens;
    _previousSize = _screensSize;
    _screensSize = size;
  }
  os_unfair_lock_unlock(&_lock);
  _layer.drawableSize = size;
}

- (void)setScreens:(NSArray<LibretroPresenterScreen *> *)screens {
  NSArray<LibretroPresenterScreen *> *copies = CopyScreens(screens);
  os_unfair_lock_lock(&_lock);
  _screens = copies;
  os_unfair_lock_unlock(&_lock);
}

- (void)setDrawableSize:(CGSize)size screens:(NSArray<LibretroPresenterScreen *> *)screens {
  if (atomic_load(&_shutDown)) return;
  NSArray<LibretroPresenterScreen *> *copies = CopyScreens(screens);
  const BOOL validSize = size.width >= 1.0 && size.height >= 1.0;
  os_unfair_lock_lock(&_lock);
  if (validSize && (size.width != _screensSize.width || size.height != _screensSize.height)) {
    _previousScreens = _screens;
    _previousSize = _screensSize;
    _screensSize = size;
  }
  _screens = copies;
  os_unfair_lock_unlock(&_lock);
  if (validSize) _layer.drawableSize = size;
}

- (unsigned)azaharCompositionScale {
  if (_activePreset != nil || _slangProgram != nil) return 0;
  os_unfair_lock_lock(&_lock);
  const CGSize size = _screensSize;
  NSArray<LibretroPresenterScreen *> *screens = _screens;
  os_unfair_lock_unlock(&_lock);
  if (!isfinite(size.width) || !isfinite(size.height) || size.width < 1.0 || size.height < 1.0 || screens.count == 0) {
    return 0;
  }
  const unsigned rotation = self.rotation % 4;
  const BOOL quarterTurn = (rotation % 2) != 0;
  double required = 0.0;
  for (LibretroPresenterScreen *screen in screens) {
    const LibretroRect source = LibretroRectIntersection(screen.source, LibretroRectUnit);
    const LibretroRect container = screen.container;
    if (!RectIsUsable(source) || !RectIsUsable(container)) return 0;
    const LibretroRect pixels = LibretroRectMake(container.x * size.width, container.y * size.height,
                                                 container.w * size.width, container.h * size.height);
    const LibretroRect output =
        LibretroFitScreen(pixels, LibretroSourceAspect(400.0 / 480.0, source, rotation), screen.format);
    if (!RectIsUsable(output)) return 0;
    const double outputX = quarterTurn ? output.h : output.w;
    const double outputY = quarterTurn ? output.w : output.h;
    const double need = fmax((outputX + 1.0) / (400.0 * source.w), (outputY + 1.0) / (480.0 * source.h));
    if (!isfinite(need) || need <= 0.0) return 0;
    required = fmax(required, need);
  }
  const double scale = ceil(required * 1.25);
  if (!isfinite(scale) || scale > 10.0) return 0;
  return (unsigned)fmax(4.0, scale);
}

- (NSArray<NSValue *> *)screenMappings {
  os_unfair_lock_lock(&_lock);
  NSArray<NSValue *> *mappings = _mappings;
  os_unfair_lock_unlock(&_lock);
  return mappings != nil ? mappings : @[];
}

- (NSArray<LibretroPresenterScreen *> *)screensForWidth:(NSUInteger)width
                                                 height:(NSUInteger)height
                                             generation:(uint64_t *)generation {
  os_unfair_lock_lock(&_lock);
  NSArray<LibretroPresenterScreen *> *screens = _screens;
  if (!SizeMatches(_screensSize, width, height) && SizeMatches(_previousSize, width, height)) {
    screens = _previousScreens;
  }
  if (generation != NULL) *generation = _gpuGeneration;
  os_unfair_lock_unlock(&_lock);
  return screens.count > 0 ? screens : _defaultScreens;
}

#pragma mark - Frames (emulation thread)

- (NSInteger)uploadSlotForFormat:(MTLPixelFormat)pixelFormat width:(unsigned)width height:(unsigned)height {
  const NSInteger formatIndex = UploadFormatIndex(pixelFormat);
  if (formatIndex < 0 || width > LIBRETRO_MAX_TEXTURE_SIZE || height > LIBRETRO_MAX_TEXTURE_SIZE) return -1;
  const NSInteger slot = formatIndex * LIBRETRO_FRAMES_IN_FLIGHT + (NSInteger)_uploadIndex;
  _uploadIndex = (_uploadIndex + 1) % LIBRETRO_FRAMES_IN_FLIGHT;
  dispatch_group_wait(_uploadReaders[slot], DISPATCH_TIME_FOREVER);
  id<MTLTexture> texture = _uploads[slot];
  if (texture == nil || texture.width < width || texture.height < height) {
    if (texture != nil) [_runtime retireAllocation:texture];
    const NSUInteger newWidth = MAX((NSUInteger)width, texture.width);
    const NSUInteger newHeight = MAX((NSUInteger)height, texture.height);
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pixelFormat
                                                                                          width:newWidth
                                                                                         height:newHeight
                                                                                      mipmapped:NO];
    descriptor.usage = MTLTextureUsageShaderRead;
    descriptor.storageMode = MTLStorageModeShared;
    texture = [_device newTextureWithDescriptor:descriptor];
    if (texture == nil) return -1;
    [_runtime trackAllocation:texture];
    _uploads[slot] = texture;
  }
  return slot;
}

- (void)keepLastFrame:(id<MTLTexture>)texture
                width:(unsigned)width
               height:(unsigned)height
              flipped:(BOOL)flipped
                 slot:(NSInteger)slot
               shared:(BOOL)shared {
  _lastTexture = texture;
  _lastWidth = width;
  _lastHeight = height;
  _lastFlipped = flipped;
  _lastSlot = slot;
  os_unfair_lock_lock(&_lock);
  _lastShared = shared;
  os_unfair_lock_unlock(&_lock);
}

- (nullable void *)softwareFramebufferWithWidth:(unsigned)width
                                         height:(unsigned)height
                                         format:(enum retro_pixel_format)format
                                          pitch:(size_t *)pitch {
  _frameBufferGiven = -1;
  if (atomic_load(&_shutDown) || format != RETRO_PIXEL_FORMAT_RGB565 || !_packed565 || pitch == NULL || width == 0 ||
      height == 0 || width > LIBRETRO_MAX_TEXTURE_SIZE || height > LIBRETRO_MAX_TEXTURE_SIZE) {
    return NULL;
  }
  const size_t rowBytes = ((size_t)width * 2u + 63u) & ~(size_t)63u;
  const size_t length = rowBytes * height;
  const NSUInteger index = _frameBufferNext;
  _frameBufferNext = (index + 1) % LIBRETRO_FRAME_BUFFERS;
  dispatch_group_wait(_frameBufferReaders[index], DISPATCH_TIME_FOREVER);
  id<MTLBuffer> buffer = _frameBuffers[index];
  if (buffer == nil || buffer.length < length) {
    if (buffer != nil) [_runtime retireAllocation:buffer];
    _frameBuffers[index] = nil;
    buffer = [_device newBufferWithLength:length options:MTLResourceStorageModeShared];
    if (buffer == nil) return NULL;
    [_runtime trackAllocation:buffer];
    _frameBuffers[index] = buffer;
  }
  _frameBufferGiven = (NSInteger)index;
  _frameBufferPitch = rowBytes;
  *pitch = rowBytes;
  return buffer.contents;
}

- (void)presentSoftwareFrame:(const void *)data
                       width:(unsigned)width
                      height:(unsigned)height
                       pitch:(size_t)pitch
                      format:(enum retro_pixel_format)format {
  const NSInteger given = _frameBufferGiven;
  _frameBufferGiven = -1;
  if (atomic_load(&_shutDown) || data == NULL || width == 0 || height == 0) return;
  const size_t bytesPerPixel = format == RETRO_PIXEL_FORMAT_XRGB8888
                                   ? 4u
                                   : (format == RETRO_PIXEL_FORMAT_RGB565 || format == RETRO_PIXEL_FORMAT_0RGB1555 ? 2u : 0u);
  if (bytesPerPixel == 0 || width > LIBRETRO_MAX_TEXTURE_SIZE || height > LIBRETRO_MAX_TEXTURE_SIZE ||
      width > SIZE_MAX / bytesPerPixel || pitch < (size_t)width * bytesPerPixel ||
      height > SIZE_MAX / ((size_t)width * 4u)) {
    return;
  }

  BOOL isDuplicate = NO;
  if (self.videoSettings.frameInterpMode != LibretroVideoFrameInterpModeOff) {
    const uint64_t hash = SoftwareFrameFingerprint(data, width, height, pitch, bytesPerPixel);
    isDuplicate = _hasSoftwareHash && hash == _lastSoftwareHash && width == _lastSoftwareWidth &&
                  height == _lastSoftwareHeight && format == _lastSoftwareFormat;
    _lastSoftwareHash = hash;
    _lastSoftwareWidth = width;
    _lastSoftwareHeight = height;
    _lastSoftwareFormat = format;
    _hasSoftwareHash = YES;
  } else {
    _hasSoftwareHash = NO;
  }

  dispatch_semaphore_wait(_inFlight, DISPATCH_TIME_FOREVER);
  MTLRegion region = MTLRegionMake2D(0, 0, width, height);
  if (format == RETRO_PIXEL_FORMAT_RGB565 && _packed565) {
    id<MTLBuffer> source = nil;
    dispatch_group_t sourceReaders = nil;
    if (given >= 0 && given < LIBRETRO_FRAME_BUFFERS) {
      id<MTLBuffer> buffer = _frameBuffers[given];
      if (buffer != nil && data == buffer.contents && pitch == _frameBufferPitch && pitch * height <= buffer.length) {
        source = buffer;
        sourceReaders = _frameBufferReaders[given];
      }
    }
    const NSInteger packedSlot = [self uploadSlotForFormat:MTLPixelFormatB5G6R5Unorm width:width height:height];
    if (packedSlot >= 0) {
      id<MTLTexture> packed = _uploads[packedSlot];
      if (source == nil) [packed replaceRegion:region mipmapLevel:0 withBytes:data bytesPerRow:pitch];
      _frameCount++;
      [self keepLastFrame:packed width:width height:height flipped:NO slot:packedSlot shared:NO];
      [self drawTexture:packed
                  width:width
                 height:height
                flipped:NO
             uploadSlot:packedSlot
             uploadFrom:source
      uploadBytesPerRow:pitch
          sourceReaders:sourceReaders
              duplicate:isDuplicate
              represent:NO
             completion:nil];
      return;
    }
    _packed565 = NO;
  }
  const NSInteger slot = [self uploadSlotForFormat:MTLPixelFormatBGRA8Unorm width:width height:height];
  if (slot < 0) {
    dispatch_semaphore_signal(_inFlight);
    return;
  }
  id<MTLTexture> texture = _uploads[slot];
  if (format == RETRO_PIXEL_FORMAT_XRGB8888) {
    [texture replaceRegion:region mipmapLevel:0 withBytes:data bytesPerRow:pitch];
  } else {
    size_t needed = (size_t)width * height * 4;
    if (_conversion.length < needed) _conversion.length = needed;
    uint32_t *output = _conversion.mutableBytes;
    for (unsigned row = 0; row < height; row++) {
      const uint16_t *source = (const uint16_t *)((const uint8_t *)data + row * pitch);
      uint32_t *target = output + (size_t)row * width;
      if (format == RETRO_PIXEL_FORMAT_RGB565) {
        for (unsigned column = 0; column < width; column++) {
          uint32_t pixel = source[column];
          uint32_t red = Expand5((pixel >> 11) & 0x1F);
          uint32_t green = Expand6((pixel >> 5) & 0x3F);
          uint32_t blue = Expand5(pixel & 0x1F);
          target[column] = 0xFF000000u | (red << 16) | (green << 8) | blue;
        }
      } else {
        for (unsigned column = 0; column < width; column++) {
          uint32_t pixel = source[column];
          uint32_t red = Expand5((pixel >> 10) & 0x1F);
          uint32_t green = Expand5((pixel >> 5) & 0x1F);
          uint32_t blue = Expand5(pixel & 0x1F);
          target[column] = 0xFF000000u | (red << 16) | (green << 8) | blue;
        }
      }
    }
    [texture replaceRegion:region mipmapLevel:0 withBytes:output bytesPerRow:(NSUInteger)width * 4];
  }
  _frameCount++;
  [self keepLastFrame:texture width:width height:height flipped:NO slot:slot shared:NO];
  [self drawTexture:texture
              width:width
             height:height
            flipped:NO
         uploadSlot:slot
         uploadFrom:nil
  uploadBytesPerRow:0
      sourceReaders:nil
          duplicate:isDuplicate
          represent:NO
         completion:nil];
}

- (void)presentTexture:(id<MTLTexture>)texture
                 width:(unsigned)width
                height:(unsigned)height
               flipped:(BOOL)flipped
            completion:(nullable dispatch_block_t)completion {
  if (atomic_load(&_shutDown)) {
    if (completion != nil) completion();
    return;
  }
  dispatch_semaphore_wait(_inFlight, DISPATCH_TIME_FOREVER);
  _frameCount++;
  if (texture != nil && width > 0 && height > 0) {
    [_runtime ensureExternalAllocationResident:texture];
    [self keepLastFrame:texture width:width height:height flipped:flipped slot:-1 shared:YES];
  }
  [self drawTexture:texture
              width:width
             height:height
            flipped:flipped
         uploadSlot:-1
         uploadFrom:nil
  uploadBytesPerRow:0
      sourceReaders:nil
          duplicate:NO
          represent:NO
         completion:completion];
}

- (void)presentPixels:(const void *)pixels
                width:(unsigned)width
               height:(unsigned)height
          bytesPerRow:(size_t)bytesPerRow
          pixelFormat:(MTLPixelFormat)pixelFormat {
  if (atomic_load(&_shutDown) || pixels == NULL || width == 0 || height == 0) return;
  if (UploadFormatIndex(pixelFormat) < 0 || pixelFormat == MTLPixelFormatB5G6R5Unorm) {
    if (!_loggedUnsupportedFormat) {
      _loggedUnsupportedFormat = YES;
      NSLog(@"[Libretro] presenter: unsupported pixel format %lu, frames dropped", (unsigned long)pixelFormat);
    }
    return;
  }
  if (bytesPerRow < (size_t)width * UploadBytesPerPixel(pixelFormat)) return;
  dispatch_semaphore_wait(_inFlight, DISPATCH_TIME_FOREVER);
  const NSInteger slot = [self uploadSlotForFormat:pixelFormat width:width height:height];
  if (slot < 0) {
    dispatch_semaphore_signal(_inFlight);
    return;
  }
  id<MTLTexture> texture = _uploads[slot];
  [texture replaceRegion:MTLRegionMake2D(0, 0, width, height)
             mipmapLevel:0
               withBytes:pixels
             bytesPerRow:bytesPerRow];
  _frameCount++;
  [self keepLastFrame:texture width:width height:height flipped:NO slot:slot shared:NO];
  [self drawTexture:texture
              width:width
             height:height
            flipped:NO
         uploadSlot:slot
         uploadFrom:nil
  uploadBytesPerRow:0
      sourceReaders:nil
          duplicate:NO
          represent:NO
         completion:nil];
}

- (void)presentBuffer:(id<MTLBuffer>)source
                width:(unsigned)width
               height:(unsigned)height
          bytesPerRow:(size_t)bytesPerRow
          pixelFormat:(MTLPixelFormat)pixelFormat
           completion:(dispatch_block_t)completion {
  if (atomic_load(&_shutDown) || source == nil || width == 0 || height == 0 || UploadFormatIndex(pixelFormat) < 0 ||
      pixelFormat == MTLPixelFormatB5G6R5Unorm || bytesPerRow < (size_t)width * UploadBytesPerPixel(pixelFormat) ||
      (NSUInteger)bytesPerRow * height > source.length) {
    completion();
    return;
  }
  dispatch_semaphore_wait(_inFlight, DISPATCH_TIME_FOREVER);
  const NSInteger slot = [self uploadSlotForFormat:pixelFormat width:width height:height];
  if (slot < 0) {
    dispatch_semaphore_signal(_inFlight);
    completion();
    return;
  }
  [_runtime ensureExternalAllocationResident:source];
  id<MTLTexture> texture = _uploads[slot];
  _frameCount++;
  [self keepLastFrame:texture width:width height:height flipped:NO slot:slot shared:NO];
  [self drawTexture:texture
              width:width
             height:height
            flipped:NO
         uploadSlot:slot
         uploadFrom:source
  uploadBytesPerRow:bytesPerRow
      sourceReaders:nil
          duplicate:NO
          represent:NO
         completion:completion];
}

- (BOOL)representLastFrameWithCompletion:(nullable dispatch_block_t)completion {
  if (atomic_load(&_shutDown)) {
    if (completion != nil) completion();
    return NO;
  }
  id<MTLTexture> texture = _lastTexture;
  if (texture == nil || _lastWidth == 0 || _lastHeight == 0) {
    if (completion != nil) completion();
    return NO;
  }
  dispatch_semaphore_wait(_inFlight, DISPATCH_TIME_FOREVER);
  [self drawTexture:texture
              width:_lastWidth
             height:_lastHeight
            flipped:_lastFlipped
         uploadSlot:_lastSlot
         uploadFrom:nil
  uploadBytesPerRow:0
      sourceReaders:nil
          duplicate:YES
          represent:YES
         completion:completion];
  return YES;
}

- (BOOL)lastFrameIsSharedTexture {
  os_unfair_lock_lock(&_lock);
  const BOOL shared = _lastShared;
  os_unfair_lock_unlock(&_lock);
  return shared;
}

- (NSUInteger)releaseIdleUploadTextures {
  NSUInteger released = 0;
  for (NSInteger slot = 0; slot < LIBRETRO_UPLOAD_SLOTS; slot++) {
    id<MTLTexture> texture = _uploads[slot];
    if (texture == nil || slot == _lastSlot || texture == _lastTexture) continue;
    released += texture.allocatedSize;
    [_runtime retireAllocation:texture];
    _uploads[slot] = nil;
  }
  return released;
}

- (void)invalidateLastFrame {
  _lastTexture = nil;
  _lastWidth = 0;
  _lastHeight = 0;
  _lastFlipped = NO;
  _lastSlot = -1;
  _hasSoftwareHash = NO;
  [_runtime retireExternalAllocations];
  [self resetFrameInterpolatorHistory];
  os_unfair_lock_lock(&_lock);
  _lastShared = NO;
  os_unfair_lock_unlock(&_lock);
}

- (void)presentBlack {
  if (atomic_load(&_shutDown)) return;
  dispatch_semaphore_wait(_inFlight, DISPATCH_TIME_FOREVER);
  [_runtime attachLayerResidency:_layer];
  id<CAMetalDrawable> drawable = [_layer nextDrawable];
  if (drawable == nil || drawable.texture == nil) {
    dispatch_semaphore_signal(_inFlight);
    return;
  }
  [_runtime beginFrameSlot:_slotCounter++];
  if (![_runtime ensureFrameCommandBuffer]) {
    dispatch_semaphore_signal(_inFlight);
    return;
  }
  [_runtime encodeClearTexture:drawable.texture color:MTLClearColorMake(0, 0, 0, 1) isDisplayDrawable:YES];
  [_runtime queueDrawable:drawable presentAtTime:0.0];
  dispatch_semaphore_t semaphore = _inFlight;
  [_runtime commitAsyncWithRetainedObjects:nil
                                completion:^(__unused BOOL ok, __unused double gpuMs, __unused NSError *err) {
                                  dispatch_semaphore_signal(semaphore);
                                }];
}

#pragma mark - Frame Interpolation (emulation thread, iOS 26+, OFF by default)

- (void)resetFrameInterpolatorHistory {
  _fiFramesSeen = 0;
  _fiResetNext = YES;
  _fiDupCountSinceUnique = 0;
  _fiSkipNextDupPresent = NO;
  _fiMfxCacheValid = NO;
  _fiMfxCacheScreen = nil;
  [_vtFi resetHistory];
}

- (void)releaseFrameInterpolator {
  if (_fiSourceTex != nil) [_runtime retireAllocation:_fiSourceTex];
  for (int i = 0; i < 2; ++i) {
    if (_fiColor[i] != nil) [_runtime retireAllocation:_fiColor[i]];
    _fiColor[i] = nil;
  }
  for (int i = 0; i < LIBRETRO_FI_LUMA_SLOTS; ++i) {
    if (_fiFine[i] != nil) [_runtime retireAllocation:_fiFine[i]];
    if (_fiCoarse[i] != nil) [_runtime retireAllocation:_fiCoarse[i]];
    _fiFine[i] = nil;
    _fiCoarse[i] = nil;
  }
  if (_fiDepthTex != nil) [_runtime retireAllocation:_fiDepthTex];
  if (_fiMotionTex != nil) [_runtime retireAllocation:_fiMotionTex];
  if (_fiMidTex != nil) [_runtime retireAllocation:_fiMidTex];
  if (_fiCoarseMvBuf != nil) [_runtime retireAllocation:_fiCoarseMvBuf];
  if (_fiFineMvBuf != nil) [_runtime retireAllocation:_fiFineMvBuf];
  if (_fiCountersBuf != nil) [_runtime retireAllocation:_fiCountersBuf];
  if (_fiSceneCutBuf != nil) [_runtime retireAllocation:_fiSceneCutBuf];
  _fiSourceTex = nil;
  _fiDepthTex = nil;
  _fiMotionTex = nil;
  _fiMidTex = nil;
  _fiCoarseMvBuf = nil;
  _fiFineMvBuf = nil;
  _fiCountersBuf = nil;
  _fiSceneCutBuf = nil;
  _mfxInterpolator = nil;
  _fiFence = nil;
  _fiSrcW = _fiSrcH = 0;
  _fiColorW = _fiColorH = _fiFineW = _fiFineH = _fiCoarseW = _fiCoarseH = 0;
  _fiCoarseBx = _fiCoarseBy = _fiFineBx = _fiFineBy = 0;
  _fiWasMetal4 = NO;
  _fiDepthCleared = NO;
  _fiColorSlot = 0;
  _fiLumaSlot = 0;
  _fiFramesSeen = 0;
  _fiResetNext = YES;
  _fiDupCountSinceUnique = 0;
  _fiSkipNextDupPresent = NO;
  _fiOverBudgetFrames = 0;
  _fiBudgetHoldoffFrames = 0;
  _mfxOverBudgetFrames = 0;
  _mfxBudgetHoldoffFrames = 0;
  _fiMfxCacheValid = NO;
  _fiMfxCacheScreen = nil;
  [_metalFX releaseAuxTextures];
  if (_vtFi != nil) {
    [_vtFi invalidate];
    _vtFi = nil;
    _vtFiW = _vtFiH = 0;
  }
}

- (nullable id<MTLTexture>)newFiTextureWithWidth:(uint32_t)w
                                          height:(uint32_t)h
                                     pixelFormat:(MTLPixelFormat)fmt
                                           usage:(MTLTextureUsage)usage {
  MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                  width:MAX(w, 1u)
                                                                                 height:MAX(h, 1u)
                                                                              mipmapped:NO];
  desc.storageMode = MTLStorageModePrivate;
  desc.usage = usage;
  id<MTLTexture> tex = [_device newTextureWithDescriptor:desc];
  if (tex != nil) [_runtime trackAllocation:tex];
  return tex;
}

- (BOOL)ensureMetalFXFrameInterpolatorForWidth:(uint32_t)w height:(uint32_t)h {
  if (w < 64u || h < 64u || _postLibrary == nil) return NO;
  const BOOL curM4 = _runtime.metal4Active;
  if (_mfxInterpolator != nil && _fiWasMetal4 == curM4 && _fiSrcW == w && _fiSrcH == h) {
    return YES;
  }
  if (!_fiPsosAttempted) {
    _fiPsosAttempted = YES;
    id<MTLFunction> fPyr = [_postLibrary newFunctionWithName:@"libretro_fi_luma_pyramid_comp"];
    id<MTLFunction> fCoarse = [_postLibrary newFunctionWithName:@"libretro_fi_block_match_coarse_comp"];
    id<MTLFunction> fFine = [_postLibrary newFunctionWithName:@"libretro_fi_block_match_fine_comp"];
    id<MTLFunction> fUp = [_postLibrary newFunctionWithName:@"libretro_fi_upsample_mv_comp"];
    NSError *err = nil;
    if (fPyr != nil) _fiPyramidPSO = [_device newComputePipelineStateWithFunction:fPyr error:&err];
    if (fCoarse != nil) _fiCoarsePSO = [_device newComputePipelineStateWithFunction:fCoarse error:&err];
    if (fFine != nil) _fiFinePSO = [_device newComputePipelineStateWithFunction:fFine error:&err];
    if (fUp != nil) _fiUpsamplePSO = [_device newComputePipelineStateWithFunction:fUp error:&err];
  }
  if (_fiPyramidPSO == nil || _fiCoarsePSO == nil || _fiFinePSO == nil || _fiUpsamplePSO == nil) {
    return NO;
  }

  [self releaseFrameInterpolator];

  // 2D-aware resolution selection:
  // - Low-res 2D (GBA 240x160, NES, SNES, GB/GBC, MD <= 512px): keep FULL native
  //   color/output resolution so 8x8 pixel-art sprites and fonts stay razor-sharp!
  // - Medium-res (513..1024px): half-res MV with native color/output.
  // - Hi-res (> 1024px): 1/4 MV with 1/2 color/output (same budget as BeetleMetal).
  const uint32_t maxDim = MAX(w, h);
  uint32_t mvW = 0, mvH = 0, colorW = 0, colorH = 0;
  MTLTextureUsage colorU = MTLTextureUsageShaderRead;
  MTLTextureUsage outU = MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
  MTLTextureUsage depthU = MTLTextureUsageShaderRead;
  MTLTextureUsage motionU = MTLTextureUsageShaderRead;
  id<MTLFence> fence = nil;
  id fiObj = nil;

  if (maxDim <= 512u) {
    mvW = w;
    mvH = h;
    colorW = w;
    colorH = h;
    fiObj = [_runtime createMetalFXFrameInterpolatorWithInputWidth:mvW
                                                       inputHeight:mvH
                                                       outputWidth:colorW
                                                      outputHeight:colorH
                                                       pixelFormat:MTLPixelFormatBGRA8Unorm
                                                     outColorUsage:&colorU
                                                    outOutputUsage:&outU
                                                     outDepthUsage:&depthU
                                                    outMotionUsage:&motionU
                                                          outFence:&fence];
    if (fiObj == nil) {
      // Fallback if GPU requires 2x output:input ratio: still preserve full native 2D output!
      mvW = MAX(w / 2u, 32u);
      mvH = MAX(h / 2u, 32u);
      colorW = mvW * 2u;
      colorH = mvH * 2u;
      fiObj = [_runtime createMetalFXFrameInterpolatorWithInputWidth:mvW
                                                         inputHeight:mvH
                                                         outputWidth:colorW
                                                        outputHeight:colorH
                                                         pixelFormat:MTLPixelFormatBGRA8Unorm
                                                       outColorUsage:&colorU
                                                      outOutputUsage:&outU
                                                       outDepthUsage:&depthU
                                                      outMotionUsage:&motionU
                                                            outFence:&fence];
    }
  } else if (maxDim <= 1024u) {
    mvW = MAX(w / 2u, 32u);
    mvH = MAX(h / 2u, 32u);
    colorW = mvW * 2u;
    colorH = mvH * 2u;
    fiObj = [_runtime createMetalFXFrameInterpolatorWithInputWidth:mvW
                                                       inputHeight:mvH
                                                       outputWidth:colorW
                                                      outputHeight:colorH
                                                       pixelFormat:MTLPixelFormatBGRA8Unorm
                                                     outColorUsage:&colorU
                                                    outOutputUsage:&outU
                                                     outDepthUsage:&depthU
                                                    outMotionUsage:&motionU
                                                          outFence:&fence];
  } else {
    mvW = MAX(w / 4u, 32u);
    mvH = MAX(h / 4u, 32u);
    colorW = mvW * 2u;
    colorH = mvH * 2u;
    fiObj = [_runtime createMetalFXFrameInterpolatorWithInputWidth:mvW
                                                       inputHeight:mvH
                                                       outputWidth:colorW
                                                      outputHeight:colorH
                                                       pixelFormat:MTLPixelFormatBGRA8Unorm
                                                     outColorUsage:&colorU
                                                    outOutputUsage:&outU
                                                     outDepthUsage:&depthU
                                                    outMotionUsage:&motionU
                                                          outFence:&fence];
  }
  if (fiObj == nil) return NO;

  const uint32_t coarseW = MAX(mvW / 4u, 8u);
  const uint32_t coarseH = MAX(mvH / 4u, 8u);
  const uint32_t coarseBx = (coarseW + 7u) / 8u;
  const uint32_t coarseBy = (coarseH + 7u) / 8u;
  const uint32_t fineBx = (mvW + 7u) / 8u;
  const uint32_t fineBy = (mvH + 7u) / 8u;

  _fiSourceTex = [self newFiTextureWithWidth:w
                                      height:h
                                 pixelFormat:MTLPixelFormatBGRA8Unorm
                                       usage:(MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead)];
  for (int i = 0; i < 2; ++i) {
    _fiColor[i] = [self newFiTextureWithWidth:colorW
                                       height:colorH
                                  pixelFormat:MTLPixelFormatBGRA8Unorm
                                        usage:(colorU | MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead)];
  }
  const MTLTextureUsage lumaUsage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
  for (int i = 0; i < LIBRETRO_FI_LUMA_SLOTS; ++i) {
    _fiFine[i] = [self newFiTextureWithWidth:mvW height:mvH pixelFormat:MTLPixelFormatR8Unorm usage:lumaUsage];
    _fiCoarse[i] = [self newFiTextureWithWidth:coarseW height:coarseH pixelFormat:MTLPixelFormatR8Unorm usage:lumaUsage];
  }
  _fiDepthTex = [self newFiTextureWithWidth:mvW
                                     height:mvH
                                pixelFormat:MTLPixelFormatR32Float
                                      usage:(depthU | MTLTextureUsageRenderTarget)];
  _fiMotionTex = [self newFiTextureWithWidth:mvW
                                      height:mvH
                                 pixelFormat:MTLPixelFormatRG16Float
                                       usage:(motionU | MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead)];
  _fiMidTex = [self newFiTextureWithWidth:colorW
                                   height:colorH
                              pixelFormat:MTLPixelFormatBGRA8Unorm
                                    usage:(outU | MTLTextureUsageShaderRead)];
  _fiCoarseMvBuf = [_device newBufferWithLength:MAX((size_t)coarseBx * coarseBy * 8u, 16u)
                                        options:MTLResourceStorageModePrivate];
  _fiFineMvBuf = [_device newBufferWithLength:MAX((size_t)fineBx * fineBy * 8u, 16u)
                                      options:MTLResourceStorageModePrivate];
  _fiCountersBuf = [_device newBufferWithLength:16 options:MTLResourceStorageModePrivate];
  _fiSceneCutBuf = [_device newBufferWithLength:16 options:MTLResourceStorageModePrivate];
  if (_fiCoarseMvBuf != nil) [_runtime trackAllocation:_fiCoarseMvBuf];
  if (_fiFineMvBuf != nil) [_runtime trackAllocation:_fiFineMvBuf];
  if (_fiCountersBuf != nil) [_runtime trackAllocation:_fiCountersBuf];
  if (_fiSceneCutBuf != nil) [_runtime trackAllocation:_fiSceneCutBuf];

  BOOL ok = (_fiSourceTex != nil && _fiColor[0] != nil && _fiColor[1] != nil && _fiDepthTex != nil &&
             _fiMotionTex != nil && _fiMidTex != nil && _fiCoarseMvBuf != nil && _fiFineMvBuf != nil &&
             _fiCountersBuf != nil && _fiSceneCutBuf != nil);
  for (int i = 0; i < LIBRETRO_FI_LUMA_SLOTS; ++i) {
    if (_fiFine[i] == nil || _fiCoarse[i] == nil) ok = NO;
  }
  if (!ok) {
    [self releaseFrameInterpolator];
    return NO;
  }

  _mfxInterpolator = fiObj;
  _fiFence = fence;
  _fiSrcW = w;
  _fiSrcH = h;
  _fiColorW = colorW;
  _fiColorH = colorH;
  _fiFineW = mvW;
  _fiFineH = mvH;
  _fiCoarseW = coarseW;
  _fiCoarseH = coarseH;
  _fiCoarseBx = coarseBx;
  _fiCoarseBy = coarseBy;
  _fiFineBx = fineBx;
  _fiFineBy = fineBy;
  _fiWasMetal4 = curM4;
  _fiDepthCleared = NO;
  _fiColorSlot = 0;
  _fiLumaSlot = 0;
  _fiFramesSeen = 0;
  _fiResetNext = YES;
  return YES;
}

#pragma mark - Drawing (emulation thread)

- (void)drawTexture:(nullable id<MTLTexture>)texture
              width:(unsigned)width
             height:(unsigned)height
            flipped:(BOOL)flipped
         uploadSlot:(NSInteger)slot
         uploadFrom:(nullable id<MTLBuffer>)source
  uploadBytesPerRow:(size_t)sourceBytesPerRow
      sourceReaders:(nullable dispatch_group_t)sourceReaders
          duplicate:(BOOL)isDuplicate
          represent:(BOOL)isRepresent
         completion:(nullable dispatch_block_t)completion {
  dispatch_semaphore_t semaphore = _inFlight;
  BOOL trace = _frameCount <= 3;
  void (^diagnostic)(NSString *) = self.diagnosticHandler;

  // Snapshot video settings & display metrics once for this frame (before nextDrawable).
  os_unfair_lock_lock(&_lock);
  const LibretroVideoSettings settings = _videoSettings;
  const float edrHeadroom = _currentEDRHeadroom;
  const NSInteger maxRefreshRate = _displayMaxRefreshRate;
  const BOOL onExternal = _onExternalDisplay;
  const CGSize knownSize = _screensSize;
  os_unfair_lock_unlock(&_lock);

  // In 60 Hz (30 -> 60) mode, the unique frame already emitted both mid (VSYNC 0)
  // and native (VSYNC 1). Skip presenting the immediately following redundant
  // duplicate slot so it does not acquire an extra drawable or stall pacing.
  if (!isRepresent && isDuplicate && _fiSkipNextDupPresent &&
      settings.frameInterpMode != LibretroVideoFrameInterpModeOff &&
      settings.frameInterpTargetHz < 100 && source == nil) {
    _fiSkipNextDupPresent = NO;
    _fiDupCountSinceUnique++;
    self.frameInterpActive = NO;
    self.frameInterpStatus = @"active:30to60_hold";
    dispatch_semaphore_signal(semaphore);
    if (completion != nil) completion();
    return;
  }

  const BOOL wantFiAttempt = !isRepresent && settings.frameInterpMode != LibretroVideoFrameInterpModeOff &&
                             _slangProgram == nil && _activePreset == nil && texture != nil && width > 0 && height > 0;
  if (!wantFiAttempt) {
    if (settings.frameInterpMode == LibretroVideoFrameInterpModeOff) {
      if (_mfxInterpolator != nil || _fiMidTex != nil || _vtFi != nil) {
        [self releaseFrameInterpolator];
      }
      self.frameInterpActive = NO;
      self.frameInterpStatus = @"off";
    } else if (_slangProgram != nil || _activePreset != nil) {
      [self resetFrameInterpolatorHistory];
      self.frameInterpActive = NO;
      self.frameInterpStatus = @"bypass:shader_active";
    }
  }

  [_runtime attachLayerResidency:_layer];

  id<CAMetalDrawable> drawable = nil;
  id<CAMetalDrawable> primaryDrawable = nil;
  NSUInteger targetWidth = 0;
  NSUInteger targetHeight = 0;
  uint64_t generation = 0;
  uint64_t acqStart = 0;
  uint64_t acqEnd = 0;
  NSMutableArray *retained = [NSMutableArray array];
  BOOL fiEmitted = NO;
  BOOL flushedIntermediate = NO;
  BOOL sourceCopiedOnGpu = NO;
  NSArray<NSValue *> *mappings = nil;

  if (wantFiAttempt) {
    // Split-CB FI path: open CB 1 BEFORE [layer nextDrawable] so optical flow,
    // MTL4FXFrameInterpolator and MetalFX Spatial #1 execute on the GPU while
    // waiting for display scanout, then present mid (CB 2) and native (CB 3)
    // in separate lightweight commits with relative presentAfterMinimumDuration:.
    [_runtime beginFrameSlot:_slotCounter++];
    if (![_runtime ensureFrameCommandBuffer]) {
      if (source != nil && texture.pixelFormat == MTLPixelFormatB5G6R5Unorm) {
        [texture replaceRegion:MTLRegionMake2D(0, 0, width, height)
                   mipmapLevel:0
                     withBytes:source.contents
                   bytesPerRow:sourceBytesPerRow];
      }
      dispatch_semaphore_signal(semaphore);
      if (completion != nil) completion();
      return;
    }
    if (source != nil) {
      if (sourceReaders != nil) dispatch_group_enter(sourceReaders);
      sourceCopiedOnGpu = YES;
      [_runtime encodeCopyFromBuffer:source
                        sourceOffset:0
                   sourceBytesPerRow:sourceBytesPerRow
                          sourceSize:MTLSizeMake(width, height, 1)
                           toTexture:texture];
    }

    NSUInteger estW = (knownSize.width >= 1.0) ? (NSUInteger)llround((double)knownSize.width) : _lastDrawableWidth;
    NSUInteger estH = (knownSize.height >= 1.0) ? (NSUInteger)llround((double)knownSize.height) : _lastDrawableHeight;
    mappings = [self tryEncodeFrameInterpolatedSplitWithEstimatedWidth:estW
                                                       estimatedHeight:estH
                                                               texture:texture
                                                                 width:width
                                                                height:height
                                                               flipped:flipped
                                                              settings:settings
                                                           edrHeadroom:edrHeadroom
                                                        maxRefreshRate:maxRefreshRate
                                                             duplicate:isDuplicate
                                                         generationOut:&generation
                                                        targetWidthOut:&targetWidth
                                                       targetHeightOut:&targetHeight
                                                           acqStartOut:&acqStart
                                                             acqEndOut:&acqEnd
                                                    primaryDrawableOut:&primaryDrawable
                                                              retained:retained
                                                flushedIntermediateOut:&flushedIntermediate
                                                            emittedOut:&fiEmitted];
    if (mappings == nil && !flushedIntermediate) {
      // FI bypassed or warmed up: acquire one drawable and encode into the open CB 1.
      acqStart = mach_absolute_time();
      drawable = [_layer nextDrawable];
      acqEnd = mach_absolute_time();
      id<MTLTexture> target = drawable.texture;
      targetWidth = target.width;
      targetHeight = target.height;
      if (target != nil && targetWidth > 0 && targetHeight > 0) {
        primaryDrawable = drawable;
        NSArray<LibretroPresenterScreen *> *screens =
            [self screensForWidth:targetWidth height:targetHeight generation:&generation];
        mappings = [self encodeFrameIntoTarget:target
                                       screens:screens
                                       texture:texture
                                         width:width
                                        height:height
                                       flipped:flipped
                                      settings:settings
                                   edrHeadroom:edrHeadroom
                                      retained:retained];
        [_runtime queueDrawable:drawable presentAtTime:0.0];
        atomic_fetch_add(&_presentedDrawableCount, 1u);
      }
    }
  } else {
    if (trace && diagnostic != nil) {
      diagnostic([NSString stringWithFormat:@"metal: nextDrawable begin m4=%d", _runtime.metal4Active ? 1 : 0]);
    }
    acqStart = mach_absolute_time();
    if (texture != nil && width > 0 && height > 0) drawable = [_layer nextDrawable];
    acqEnd = mach_absolute_time();
    if (trace && diagnostic != nil) {
      diagnostic([NSString stringWithFormat:@"metal: nextDrawable end drawable=%p fmt=%lu", drawable,
                                            (unsigned long)drawable.texture.pixelFormat]);
    }
    id<MTLTexture> target = drawable.texture;
    targetWidth = target.width;
    targetHeight = target.height;
    BOOL cmdReady = NO;
    if (target != nil && targetWidth > 0 && targetHeight > 0) {
      [_runtime beginFrameSlot:_slotCounter++];
      cmdReady = [_runtime ensureFrameCommandBuffer];
    }
    if (!cmdReady) {
      if (source != nil && texture != nil && texture.pixelFormat == MTLPixelFormatB5G6R5Unorm) {
        [texture replaceRegion:MTLRegionMake2D(0, 0, width, height)
                   mipmapLevel:0
                     withBytes:source.contents
                   bytesPerRow:sourceBytesPerRow];
      }
      dispatch_semaphore_signal(semaphore);
      if (completion != nil) completion();
      return;
    }
    if (source != nil && texture != nil) {
      if (sourceReaders != nil) dispatch_group_enter(sourceReaders);
      sourceCopiedOnGpu = YES;
      [_runtime encodeCopyFromBuffer:source
                        sourceOffset:0
                   sourceBytesPerRow:sourceBytesPerRow
                          sourceSize:MTLSizeMake(width, height, 1)
                           toTexture:texture];
    }
    primaryDrawable = drawable;
    NSArray<LibretroPresenterScreen *> *screens =
        [self screensForWidth:targetWidth height:targetHeight generation:&generation];
    if (trace && diagnostic != nil) {
      diagnostic([NSString stringWithFormat:@"metal: frame=%u m4=%d hdr=%d hz=%ld ext=%d", _frameCount,
                                            _runtime.metal4Active ? 1 : 0,
                                            target.pixelFormat == MTLPixelFormatRGBA16Float ? 1 : 0,
                                            (long)maxRefreshRate, onExternal ? 1 : 0]);
    }
    mappings = [self encodeFrameIntoTarget:target
                                   screens:screens
                                   texture:texture
                                     width:width
                                    height:height
                                   flipped:flipped
                                  settings:settings
                               edrHeadroom:edrHeadroom
                                  retained:retained];
    [_runtime queueDrawable:drawable presentAtTime:0.0];
    atomic_fetch_add(&_presentedDrawableCount, 1u);
  }

  // If CB 1/CB 2 were already flushed offscreen/mid but CB 3 was not opened (e.g.
  // drawable unavailable), open an empty fence CB so completion runs FIFO after them.
  if (flushedIntermediate) {
    (void)[_runtime ensureFrameCommandBuffer];
  }

  void (^slangCompletion)(BOOL, NSString *) = [self takeSlangActivationCompletion];
  NSString *slangEncodingFailure = self.slangFailureCode;

  const uint64_t telemetryGen = self.telemetryGeneration;
  if (telemetryGen != 0 && primaryDrawable != nil) {
    static mach_timebase_info_data_t tb;
    static dispatch_once_t tbOnce;
    dispatch_once(&tbOnce, ^{
      mach_timebase_info(&tb);
      if (tb.denom == 0) {
        tb.numer = 1;
        tb.denom = 1;
      }
    });
    const double acqMs = (acqEnd > acqStart)
                             ? (double)(acqEnd - acqStart) * (double)tb.numer / (double)tb.denom / 1e6
                             : 0.0;
    const double submitMs = (acqEnd > 0)
                                ? (double)(mach_absolute_time() - acqEnd) * (double)tb.numer / (double)tb.denom / 1e6
                                : 0.0;
    id<MTLCommandBuffer> cb3 = _runtime.activeMetal3CommandBuffer;
    if (cb3 != nil) {
      RBLiveTelemetryObserveMetalCommandBuffer(telemetryGen, cb3, primaryDrawable, acqMs, submitMs, isDuplicate,
                                               fiEmitted);
    }
  }

  if (mappings != nil && targetWidth > 0 && targetHeight > 0) {
    _lastDrawableWidth = targetWidth;
    _lastDrawableHeight = targetHeight;
    os_unfair_lock_lock(&_lock);
    _mappings = mappings;
    os_unfair_lock_unlock(&_lock);
  }

  void (^rawFrameTap)(id<MTLTexture>, unsigned, unsigned, BOOL, NSArray<NSValue *> *) = self.rawFrameTap;
  if (rawFrameTap != nil && mappings != nil && texture != nil && source == nil && width > 0 && height > 0) {
    rawFrameTap(texture, width, height, flipped, mappings);
  }

  dispatch_group_t readers = nil;
  if (slot >= 0 && slot < LIBRETRO_UPLOAD_SLOTS) {
    readers = _uploadReaders[slot];
    dispatch_group_enter(readers);
  }
  dispatch_group_t copied = sourceCopiedOnGpu ? sourceReaders : nil;
  __weak LibretroMetalPresenter *weakSelf = self;
  BOOL tapAfterBlit = (rawFrameTap != nil && mappings != nil && texture != nil && source != nil && width > 0 && height > 0);
  const BOOL canSampleDvfsRef = !isRepresent && !(flushedIntermediate && !fiEmitted);
  uint64_t dvfsConfigKey =
      ((uint64_t)(fiEmitted ? 1u : 0u)) |
      ((uint64_t)(flushedIntermediate ? 1u : 0u) << 1) |
      ((uint64_t)(self.metalFXActive ? 1u : 0u) << 2) |
      ((uint64_t)(self.hdrActive ? 1u : 0u) << 3) |
      ((uint64_t)(_runtime.metal4Active ? 1u : 0u) << 4) |
      ((uint64_t)(sourceCopiedOnGpu ? 1u : 0u) << 5) |
      ((uint64_t)((uint32_t)settings.upscaleMode & 0xFu) << 8) |
      ((uint64_t)((uint32_t)settings.frameInterpMode & 0xFu) << 12) |
      ((uint64_t)((uint32_t)settings.colorProfile & 0xFu) << 16);
  dvfsConfigKey = dvfsConfigKey * 1315423911ull ^ generation;
  dvfsConfigKey = dvfsConfigKey * 1315423911ull ^ (((uint64_t)targetWidth << 16) ^ (uint64_t)targetHeight);
  dvfsConfigKey = dvfsConfigKey * 1315423911ull ^ (((uint64_t)width << 16) ^ (uint64_t)height);
  [_runtime commitAsyncWithRetainedObjects:retained
                        detailedCompletion:^(BOOL ok, double totalGpuMs, double finalCbGpuMs, NSError *err) {
                          if (tapAfterBlit && ok) {
                            rawFrameTap(texture, width, height, flipped, mappings);
                          }
                          if (readers != nil) dispatch_group_leave(readers);
                          if (copied != nil) dispatch_group_leave(copied);
                          dispatch_semaphore_signal(semaphore);
                          LibretroMetalPresenter *owner = weakSelf;
                          if (ok && !isRepresent && totalGpuMs > 0.0) {
                            [owner recordGPUTimeMs:totalGpuMs generation:generation];
                          }
                          if (ok && canSampleDvfsRef && finalCbGpuMs > 0.0) {
                            [owner recordDvfsReferenceMs:finalCbGpuMs configKey:dvfsConfigKey generation:generation];
                          }
                          [owner completeSlangActivation:slangCompletion
                                         encodingFailure:slangEncodingFailure
                                                   gpuOk:ok
                                                   error:err
                                              generation:generation];
                          if ((trace || !ok) && diagnostic != nil) {
                            diagnostic([NSString
                                stringWithFormat:@"metal: completed ok=%d m4=%d gpu_ms=%.3f error=%@ gen=%llu",
                                                 ok ? 1 : 0, owner.metal4Active ? 1 : 0, totalGpuMs, err,
                                                 (unsigned long long)generation]);
                          }
                          if (completion != nil) completion();
                        }];
}

/// Split-CB opt-in Frame Interpolation for single-screen cores:
/// - Unique motion frames:
///   - CB 1 (offscreen, BEFORE nextDrawable #1): copy + optical flow + MetalFX/VT FI +
///     optional MetalFX Spatial #1 (mid -> mfxScreen.output).
///   - CB 2 (lightweight): blits midpoint to firstDrawable (`[firstDrawable present]`).
///   - CB 3 (offscreen, BEFORE nextDrawable #2): optional MetalFX Spatial #2
///     (native -> mfxScreen.auxOutput, cached for subsequent 120 Hz hold frames) so GPU
///     upscaling overlaps with waiting for scanout to return nativeDrawable.
///   - CB 4 (lightweight): blits native to nativeDrawable with relative hardware pacing
///     (`presentAfterMinimumDuration:`).
/// - 120 Hz ProMotion duplicate hold frames (`targetHz >= 100`):
///   - Skips optical flow and FI completely (the exact midpoint of A and A is A) and
///     reuses cached `mfxScreen.auxOutput` with zero MetalFX passes (~0.6-0.8 ms GPU)
///     to keep continuous 60 -> 120 Hz ProMotion cadence without drops or motion artifacts.
- (nullable NSArray<NSValue *> *)tryEncodeFrameInterpolatedSplitWithEstimatedWidth:(NSUInteger)estW
                                                                   estimatedHeight:(NSUInteger)estH
                                                                           texture:(id<MTLTexture>)texture
                                                                             width:(unsigned)width
                                                                            height:(unsigned)height
                                                                           flipped:(BOOL)flipped
                                                                          settings:(LibretroVideoSettings)settings
                                                                       edrHeadroom:(float)edrHeadroom
                                                                    maxRefreshRate:(NSInteger)maxRefreshRate
                                                                         duplicate:(BOOL)isDuplicate
                                                                     generationOut:(uint64_t *)generationOut
                                                                    targetWidthOut:(NSUInteger *)targetWidthOut
                                                                   targetHeightOut:(NSUInteger *)targetHeightOut
                                                                       acqStartOut:(uint64_t *)acqStartOut
                                                                         acqEndOut:(uint64_t *)acqEndOut
                                                                primaryDrawableOut:(id<CAMetalDrawable> _Nullable *_Nonnull)primaryOut
                                                                          retained:(NSMutableArray *)retained
                                                            flushedIntermediateOut:(BOOL *)flushedOut
                                                                        emittedOut:(BOOL *)emittedOut {
  *emittedOut = NO;
  *flushedOut = NO;
  *primaryOut = nil;

  // Strict runtime safety guards.
  if (self.frameInterpBypassed) {
    [self resetFrameInterpolatorHistory];
    self.frameInterpActive = NO;
    self.frameInterpStatus = @"bypass:fast_forward";
    return nil;
  }
  NSProcessInfo *info = NSProcessInfo.processInfo;
  if (info.thermalState >= NSProcessInfoThermalStateSerious) {
    [self resetFrameInterpolatorHistory];
    self.frameInterpActive = NO;
    self.frameInterpStatus = @"bypass:thermal";
    return nil;
  }
  if (info.lowPowerModeEnabled) {
    [self resetFrameInterpolatorHistory];
    self.frameInterpActive = NO;
    self.frameInterpStatus = @"bypass:low_power";
    return nil;
  }
  if (settings.frameInterpTargetHz >= 100 && maxRefreshRate < 100) {
    [self resetFrameInterpolatorHistory];
    self.frameInterpActive = NO;
    self.frameInterpStatus = @"bypass:low_refresh";
    return nil;
  }

  // Wait until at least one drawable size is known before running offscreen FI.
  if (estW == 0 || estH == 0) {
    self.frameInterpActive = NO;
    self.frameInterpStatus = @"warming_up";
    return nil;
  }
  NSArray<LibretroPresenterScreen *> *estScreens = [self screensForWidth:estW height:estH generation:generationOut];
  if (estScreens.count != 1) {
    [self resetFrameInterpolatorHistory];
    self.frameInterpActive = NO;
    self.frameInterpStatus = @"bypass:multi_screen";
    return nil;
  }

  const BOOL wantVT = (settings.frameInterpMode == LibretroVideoFrameInterpModeVideoToolbox) ||
                      (settings.frameInterpMode == LibretroVideoFrameInterpModeAuto && !_metalFXFrameInterpSupported &&
                       _videoToolboxFrameInterpSupported);
  const BOOL wantMfxFI = (settings.frameInterpMode == LibretroVideoFrameInterpModeMetalFX) ||
                         (settings.frameInterpMode == LibretroVideoFrameInterpModeAuto && _metalFXFrameInterpSupported);
  if (!wantMfxFI && !wantVT) {
    self.frameInterpActive = NO;
    self.frameInterpStatus = @"unavailable:requires_ios26";
    return nil;
  }

  // In 60 Hz (30 -> 60) mode, duplicate slots are consumed by the previous unique
  // frame's paired present; keep the exact bypass path untouched.
  if (isDuplicate && settings.frameInterpTargetHz < 100) {
    _fiDupCountSinceUnique++;
    self.frameInterpActive = NO;
    self.frameInterpStatus = @"bypass:duplicate";
    return nil;
  }

  // In 120 Hz ProMotion mode, an identical consecutive frame (common on GBA RPGs/menus)
  // has exact midpoint A = A: maintain paired 120 Hz presentation with zero optical flow
  // and cached MetalFX output so the 120 Hz cadence stays continuous and artifact-free.
  const BOOL canHold120 = isDuplicate && settings.frameInterpTargetHz >= 100;
  uint32_t dupsBeforeUnique = 0u;
  if (!canHold120) {
    dupsBeforeUnique = _fiDupCountSinceUnique;
    _fiDupCountSinceUnique = 0u;
    _fiSkipNextDupPresent = NO;

    // In 60 Hz (30 -> 60) mode, a 50/60 Hz core emitting consecutive unique frames
    // (no duplicate slot between them) is already running at native 60 FPS: never
    // emit 2 drawables per 60 Hz frame on a 60 Hz cadence (which would throttle to 20-30 FPS).
    if (settings.frameInterpTargetHz < 100 && self.coreFPS >= 45.0f && dupsBeforeUnique == 0u) {
      self.frameInterpActive = NO;
      self.frameInterpStatus = @"bypass:native_at_60hz";
      return nil;
    }
  }

  // Anchor optical-flow deltaTime and GPU budget strictly to the core's native
  // period (or 2x period for 30 -> 60 Hz), using EMA-smoothed GPU time with
  // consecutive-frame hysteresis so transient spikes never cause bang-bang resets.
  const double nomDt = (self.coreFPS > 1.0f) ? (1.0 / (double)self.coreFPS) : (1.0 / 60.0);
  const double fiDt = (settings.frameInterpTargetHz < 100 && dupsBeforeUnique >= 1u) ? (nomDt * 2.0) : nomDt;
  const double nativePeriodMs = fmax(16.0, fmin(34.0, fiDt * 1000.0));
  const double emaGpuMs = atomic_load(&_emaGpuMs);
  if (_fiBudgetHoldoffFrames > 0u) {
    _fiBudgetHoldoffFrames--;
    _fiMfxCacheValid = NO;
    self.frameInterpActive = NO;
    self.frameInterpStatus = @"bypass:gpu_budget";
    return nil;
  }
  if (emaGpuMs > (nativePeriodMs - 1.5)) {
    _fiOverBudgetFrames++;
    if (_fiOverBudgetFrames >= 15u) {
      _fiOverBudgetFrames = 0u;
      _fiBudgetHoldoffFrames = 30u;
      [self resetFrameInterpolatorHistory];
      self.frameInterpActive = NO;
      self.frameInterpStatus = @"bypass:gpu_budget";
      return nil;
    }
  } else if (_fiOverBudgetFrames > 0u && emaGpuMs <= (nativePeriodMs - 2.5)) {
    _fiOverBudgetFrames = 0u;
  }

  LibretroPresenterScreen *screen = estScreens[0];
  const LibretroRect source = LibretroRectIntersection(screen.source, LibretroRectUnit);
  const LibretroRect container = screen.container;
  if (!RectIsUsable(source) || !RectIsUsable(container)) return nil;

  const double textureWidth = (double)MAX(texture.width, (NSUInteger)1);
  const double textureHeight = (double)MAX(texture.height, (NSUInteger)1);
  const double frameWidth = fmin((double)width, textureWidth);
  const double frameHeight = fmin((double)height, textureHeight);
  const uint32_t partW = (uint32_t)MAX(1L, lround(source.w * frameWidth));
  const uint32_t partH = (uint32_t)MAX(1L, lround(source.h * frameHeight));
  if (partW < 64u || partH < 64u) return nil;

  const unsigned rotation = self.rotation % 4;
  const BOOL quarterTurn = (rotation % 2) == 1;
  double coreAspect = (double)self.aspectRatio;
  if (!(coreAspect > 0.0) || isinf(coreAspect)) coreAspect = frameWidth / frameHeight;
  const double estOutW = (double)estW;
  const double estOutH = (double)estH;
  const LibretroRect estContainerPx = LibretroRectMake(container.x * estOutW, container.y * estOutH,
                                                       container.w * estOutW, container.h * estOutH);
  LibretroRect estOutput =
      LibretroFitScreen(estContainerPx, LibretroSourceAspect(coreAspect, source, rotation), screen.format);
  if (RectIsUsable(estOutput)) {
    const double estLeft = round(estOutput.x);
    const double estTop = round(estOutput.y);
    estOutput = LibretroRectMake(estLeft, estTop, round(estOutput.x + estOutput.w) - estLeft,
                                 round(estOutput.y + estOutput.h) - estTop);
  }
  if (!RectIsUsable(estOutput) || estOutput.w < 1.0 || estOutput.h < 1.0) return nil;

  id<MTLTexture> midTex = nil;
  id<MTLTexture> nativeSrcTex = nil;
  id<MTLBuffer> cutBuf = nil;
  NSString *activeTag = nil;
  NSMutableArray *cb1Retained = [NSMutableArray array];
  BOOL didOffscreenCb1Work = NO;

  // Ensure Metal 4 waits for any previous in-flight frame's read/write of persistent
  // FI/MetalFX textures before CB 1 (or CB 2 on cache-hit hold) accesses them.
  [_runtime markConsumerBarrierNeeded];

  if (canHold120) {
    midTex = texture;
    nativeSrcTex = texture;
    cutBuf = nil;
    activeTag = wantMfxFI ? @"active:metalfx_ios26_hold" : @"active:videotoolbox_ios26_hold";
  } else if (wantMfxFI) {
    id<MTLRenderPipelineState> copyPso = [self pipelineForPreset:nil pixelFormat:MTLPixelFormatBGRA8Unorm error:nil];
    if (copyPso == nil) return nil;
    if (![self ensureMetalFXFrameInterpolatorForWidth:partW height:partH]) {
      self.frameInterpActive = NO;
      self.frameInterpStatus = @"unavailable:metalfx_fi_init";
      return nil;
    }
    if (!_fiDepthCleared) {
      [_runtime encodeClearTexture:_fiDepthTex color:MTLClearColorMake(1.0, 0.0, 0.0, 0.0) isDisplayDrawable:NO];
      _fiDepthCleared = YES;
    }

    // Copy upright cropped source into BGRA8 _fiSourceTex.
    LibretroShaderUniforms copyU;
    memset(&copyU, 0, sizeof(copyU));
    SetPartUniforms(&copyU, source, frameWidth, frameHeight, textureWidth, textureHeight, flipped);
    [_runtime encodeRenderPassToTexture:_fiSourceTex
                             loadAction:MTLLoadActionDontCare
                             clearColor:MTLClearColorMake(0, 0, 0, 1)
                        isFinalDrawable:NO
                                  draws:^(LibretroMetalRenderEncoder *enc) {
                                    [enc setRenderPipelineState:copyPso];
                                    [enc drawQuad:kFullUnitQuad
                                         uniforms:&copyU
                                     uniformBytes:sizeof(copyU)
                                         texture0:texture
                                         texture1:nil
                                         sampler0:self->_nearest
                                      fragBuffer1:nil];
                                  }];

    const uint32_t currColor = _fiColorSlot;
    const uint32_t prevColor = currColor ^ 1u;
    const uint32_t currLuma = _fiLumaSlot;
    const uint32_t prevLuma = (currLuma + LIBRETRO_FI_LUMA_SLOTS - 1u) % LIBRETRO_FI_LUMA_SLOTS;
    const uint32_t prev2Luma = (currLuma + LIBRETRO_FI_LUMA_SLOTS - 2u) % LIBRETRO_FI_LUMA_SLOTS;

    LibretroFiPyramidParams pyrP = {_fiSrcW, _fiSrcH, _fiColorW, _fiColorH, _fiFineW, _fiFineH, _fiCoarseW, _fiCoarseH};
    LibretroFiMatchParams coarseP = {_fiCoarseW, _fiCoarseH, _fiCoarseBx, _fiCoarseBy, 0u, 0u, 1u,
                                     settings.frameInterpFlickerGuard ? 1u : 0u};
    LibretroFiMatchParams fineP = {_fiFineW, _fiFineH, _fiFineBx, _fiFineBy, _fiCoarseBx, _fiCoarseBy, 4u,
                                   settings.frameInterpFlickerGuard ? 1u : 0u};
    LibretroFiUpsampleParams upP = {_fiFineW,
                                    _fiFineH,
                                    _fiFineBx,
                                    _fiFineBy,
                                    (settings.frameInterpFlickerGuard ? 1u : 0u) | (_fiFramesSeen >= 2u ? 2u : 0u),
                                    settings.frameInterpFlickerGuard ? 35u : 45u,
                                    {0u, 0u}};

    if (_fiFramesSeen == 0u) {
      [_runtime encodeFiOpticalFlowWithPyramidPSO:_fiPyramidPSO
                                        coarsePSO:nil
                                          finePSO:nil
                                      upsamplePSO:nil
                                           curSrc:_fiSourceTex
                                         curColor:_fiColor[currColor]
                                          curFine:_fiFine[currLuma]
                                        curCoarse:_fiCoarse[currLuma]
                                         prevFine:nil
                                       prevCoarse:nil
                                        prev2Fine:nil
                                        motionTex:nil
                                      coarseMvBuf:nil
                                        fineMvBuf:nil
                                      countersBuf:nil
                                      sceneCutBuf:nil
                                    pyramidParams:pyrP
                                     coarseParams:coarseP
                                       fineParams:fineP
                                   upsampleParams:upP
                                         doMotion:NO];
      _fiFramesSeen = 1u;
      _fiResetNext = YES;
      _fiColorSlot ^= 1u;
      _fiLumaSlot = (_fiLumaSlot + 1u) % LIBRETRO_FI_LUMA_SLOTS;
      self.frameInterpActive = NO;
      self.frameInterpStatus = @"warming_up";
      return nil;
    }

    [_runtime encodeFiOpticalFlowWithPyramidPSO:_fiPyramidPSO
                                      coarsePSO:_fiCoarsePSO
                                        finePSO:_fiFinePSO
                                    upsamplePSO:_fiUpsamplePSO
                                         curSrc:_fiSourceTex
                                       curColor:_fiColor[currColor]
                                        curFine:_fiFine[currLuma]
                                      curCoarse:_fiCoarse[currLuma]
                                       prevFine:_fiFine[prevLuma]
                                     prevCoarse:_fiCoarse[prevLuma]
                                      prev2Fine:_fiFine[prev2Luma]
                                      motionTex:_fiMotionTex
                                    coarseMvBuf:_fiCoarseMvBuf
                                      fineMvBuf:_fiFineMvBuf
                                    countersBuf:_fiCountersBuf
                                    sceneCutBuf:_fiSceneCutBuf
                                  pyramidParams:pyrP
                                   coarseParams:coarseP
                                     fineParams:fineP
                                 upsampleParams:upP
                                       doMotion:YES];

    const float aspect = (float)_fiColorW / fmaxf((float)_fiColorH, 1.0f);
    const BOOL encoded = [_runtime encodeMetalFXFrameInterpolator:_mfxInterpolator
                                                         curColor:_fiColor[currColor]
                                                        prevColor:_fiColor[prevColor]
                                                         depthTex:_fiDepthTex
                                                        motionTex:_fiMotionTex
                                                           outMid:_fiMidTex
                                                            dtSec:(float)fiDt
                                                           aspect:aspect
                                                     resetHistory:_fiResetNext];
    _fiResetNext = NO;
    _fiFramesSeen = MIN(_fiFramesSeen + 1u, 1000u);
    _fiColorSlot ^= 1u;
    _fiLumaSlot = (_fiLumaSlot + 1u) % LIBRETRO_FI_LUMA_SLOTS;
    if (!encoded) {
      self.frameInterpActive = NO;
      self.frameInterpStatus = @"bypass:encode_failed";
      return nil;
    }
    if (_mfxInterpolator != nil) {
      [cb1Retained addObject:_mfxInterpolator];
      [retained addObject:_mfxInterpolator];
    }
    midTex = _fiMidTex;
    nativeSrcTex = _fiSourceTex;
    cutBuf = _fiSceneCutBuf;
    activeTag = @"active:metalfx_ios26";
    didOffscreenCb1Work = YES;
  } else {
    // VideoToolbox Low-Latency Frame Interpolation (iOS 26+).
    id<MTLRenderPipelineState> copyPso = [self pipelineForPreset:nil pixelFormat:MTLPixelFormatBGRA8Unorm error:nil];
    if (copyPso == nil) return nil;
    if (_vtFi == nil || _vtFiW != partW || _vtFiH != partH) {
      [_vtFi invalidate];
      _vtFi = [[LibretroVTFrameInterpolator alloc] initWithDevice:_device width:partW height:partH];
      _vtFiW = _vtFi != nil ? partW : 0u;
      _vtFiH = _vtFi != nil ? partH : 0u;
    }
    id<MTLTexture> vtDst = _vtFi.nextInputTexture;
    if (_vtFi == nil || vtDst == nil) {
      self.frameInterpActive = NO;
      self.frameInterpStatus = @"unavailable:vt_fi_init";
      return nil;
    }
    [_runtime ensureExternalAllocationResident:vtDst];
    LibretroShaderUniforms copyU;
    memset(&copyU, 0, sizeof(copyU));
    SetPartUniforms(&copyU, source, frameWidth, frameHeight, textureWidth, textureHeight, flipped);
    [_runtime encodeRenderPassToTexture:vtDst
                             loadAction:MTLLoadActionDontCare
                             clearColor:MTLClearColorMake(0, 0, 0, 1)
                        isFinalDrawable:NO
                                  draws:^(LibretroMetalRenderEncoder *enc) {
                                    [enc setRenderPipelineState:copyPso];
                                    [enc drawQuad:kFullUnitQuad
                                         uniforms:&copyU
                                     uniformBytes:sizeof(copyU)
                                         texture0:texture
                                         texture1:nil
                                         sampler0:self->_nearest
                                      fragBuffer1:nil];
                                  }];
    [_runtime commitSyncWithGpuMs:NULL];
    const BOOL vtOk = [_vtFi interpolateAfterCurrentUploadWithDtSec:fiDt];
    if (![_runtime ensureFrameCommandBuffer]) {
      self.frameInterpActive = NO;
      self.frameInterpStatus = @"bypass:vt_reopen_failed";
      return nil;
    }
    if (!vtOk || _vtFi.outputMidTexture == nil) {
      self.frameInterpActive = NO;
      self.frameInterpStatus = @"warming_up";
      return nil;
    }
    [_runtime ensureExternalAllocationResident:_vtFi.outputMidTexture];
    midTex = _vtFi.outputMidTexture;
    nativeSrcTex = texture;
    activeTag = @"active:videotoolbox_ios26";
    didOffscreenCb1Work = YES;
  }

  // Optional MetalFX Spatial + FI: reuse ONLY scaler slot 0 across CB 1 (mid) and
  // CB 3 (native -> auxOutput) with EMA hysteresis budget control and zero-cost
  // auxOutput reuse on 120 Hz hold frames.
  const BOOL estIsHdr = self.hdrActive;
  const MTLPixelFormat estFmt = estIsHdr ? MTLPixelFormatRGBA16Float : MTLPixelFormatBGRA8Unorm;
  const double estAlongX = fmax(quarterTurn ? estOutput.h : estOutput.w, 1.0);
  const double estAlongY = fmax(quarterTurn ? estOutput.w : estOutput.h, 1.0);
  const LibretroSize texels = {source.w * frameWidth, source.h * frameHeight};
  const LibretroSize logicalSize = LibretroShaderSourceSize(texels, screen.nominalSize);
  const LibretroMetalFXSize natContent = LibretroMetalFXSizeMake(partW, partH);
  const LibretroMetalFXSize midContent =
      canHold120 ? natContent : LibretroMetalFXSizeMake(midTex.width, midTex.height);
  const BOOL sameContentSize = (midContent.width == natContent.width && midContent.height == natContent.height);

  LibretroMetalFXScreen *mfxScreen = nil;
  id<MTLTexture> upscaledMid = nil;
  id<MTLTexture> upscaledNat = nil;
  NSString *mfxFailure = nil;
  const BOOL wantMfxWithFi = [self wantsMetalFX];
  if (wantMfxWithFi) {
    BOOL mfxBudgetBypass = NO;
    if (_mfxBudgetHoldoffFrames > 0u) {
      _mfxBudgetHoldoffFrames--;
      mfxBudgetBypass = YES;
    } else if (emaGpuMs > (nativePeriodMs - 2.0)) {
      _mfxOverBudgetFrames++;
      if (_mfxOverBudgetFrames >= 15u) {
        _mfxOverBudgetFrames = 0u;
        _mfxBudgetHoldoffFrames = 45u;
        _fiMfxCacheValid = NO;
        mfxBudgetBypass = YES;
      }
    } else if (_mfxOverBudgetFrames > 0u && emaGpuMs <= (nativePeriodMs - 3.0)) {
      _mfxOverBudgetFrames = 0u;
    }

    if (mfxBudgetBypass) {
      mfxFailure = @"METALFX_BUDGET";
    } else {
      const double mfxMaxFactor = [self metalFXMaxScaleFactorForSettings:settings];
      const LibretroMetalFXSize natScaled =
          LibretroMetalFXOutputSizeWithMaxFactor(natContent, estAlongX, estAlongY, mfxMaxFactor);
      if (LibretroMetalFXSizeIsEmpty(natScaled)) {
        mfxFailure = @"METALFX_RATIO";
      } else {
        [_metalFX keepScreens:1];
        NSString *natFail = nil;
        mfxScreen = [_metalFX screenAtIndex:0
                                    content:natContent
                                     output:natScaled
                                pixelFormat:estFmt
                                        hdr:estIsHdr
                                synchronous:_metalFXSynchronous
                                    failure:&natFail];
        if (mfxScreen == nil) {
          mfxFailure = natFail ?: @"METALFX_PENDING";
        }
      }
    }
  }

  if (canHold120) {
    // 120 Hz hold frame: reuse cached upscaled native auxOutput with zero MetalFX
    // passes; on cache miss, upscale once into auxOutput and cache for subsequent holds.
    if (mfxScreen != nil) {
      const BOOL cacheHit =
          _fiMfxCacheValid && _fiMfxCacheScreen == mfxScreen && mfxScreen.auxOutput != nil &&
          _fiMfxCachePartW == partW && _fiMfxCachePartH == partH &&
          fabsf(_fiMfxCacheEdrHeadroom - edrHeadroom) < 0.05f &&
          LibretroVideoSettingsEqual(_fiMfxCacheSettings, settings);
      if (cacheHit) {
        upscaledMid = mfxScreen.auxOutput;
        upscaledNat = mfxScreen.auxOutput;
      } else {
        id<MTLRenderPipelineState> holdInPso =
            [self postPipelineNamed:@"libretro_post_present_frag" pixelFormat:mfxScreen.pixelFormat];
        if (holdInPso != nil) {
          const BOOL hasAux = [_metalFX ensureAuxTexturesForScreen:mfxScreen];
          id<MTLTexture> holdIn = hasAux ? mfxScreen.auxInput : mfxScreen.input;
          id<MTLTexture> holdOut = hasAux ? mfxScreen.auxOutput : mfxScreen.output;
          LibretroPostUniforms holdInU;
          FillPostUniforms(&holdInU, source, frameWidth, frameHeight, textureWidth, textureHeight, flipped, logicalSize,
                           (double)natContent.width, (double)natContent.height, settings, estIsHdr, NO, NO,
                           edrHeadroom, _frameCount);
          [_runtime encodeRenderPassToTexture:holdIn
                                   loadAction:MTLLoadActionDontCare
                                   clearColor:MTLClearColorMake(0, 0, 0, 1)
                              isFinalDrawable:NO
                                        draws:^(LibretroMetalRenderEncoder *enc) {
                                          [enc setViewport:(MTLViewport){0.0, 0.0, (double)natContent.width,
                                                                         (double)natContent.height, 0.0, 1.0}];
                                          [enc setRenderPipelineState:holdInPso];
                                          [enc drawQuad:kFullUnitQuad
                                               uniforms:&holdInU
                                           uniformBytes:sizeof(holdInU)
                                               texture0:texture
                                               texture1:nil
                                               sampler0:self->_nearest
                                            fragBuffer1:nil];
                                        }];
          id<MTLTexture> upscaledHold = [_metalFX encodeScreen:mfxScreen
                                                         input:holdIn
                                                        output:holdOut
                                                       content:natContent
                                                       runtime:_runtime];
          if (upscaledHold != nil) {
            upscaledMid = upscaledHold;
            upscaledNat = upscaledHold;
            [cb1Retained addObject:mfxScreen];
            if (hasAux) {
              _fiMfxCacheScreen = mfxScreen;
              _fiMfxCacheSettings = settings;
              _fiMfxCacheEdrHeadroom = edrHeadroom;
              _fiMfxCachePartW = partW;
              _fiMfxCachePartH = partH;
              _fiMfxCacheValid = YES;
            } else {
              _fiMfxCacheValid = NO;
            }
            didOffscreenCb1Work = YES;
          } else {
            _fiMfxCacheValid = NO;
          }
        }
      }
    }
  } else if (mfxScreen != nil && sameContentSize) {
    // Unique motion frame: run MetalFX Spatial #1 (mid -> mfxScreen.output) inside CB 1
    // (offscreen, before nextDrawable #1) so CB 2 can present firstDrawable immediately.
    id<MTLRenderPipelineState> midInPso =
        (cutBuf != nil) ? [self postPipelineNamed:@"libretro_fi_present_cut_frag" pixelFormat:mfxScreen.pixelFormat]
                        : [self postPipelineNamed:@"libretro_post_present_frag" pixelFormat:mfxScreen.pixelFormat];
    if (midInPso != nil) {
      LibretroPostUniforms midInU;
      FillPostUniforms(&midInU, LibretroRectUnit, (double)midTex.width, (double)midTex.height, (double)midTex.width,
                       (double)midTex.height, NO, logicalSize, (double)midContent.width, (double)midContent.height,
                       settings, estIsHdr, NO, settings.frameInterpFlickerGuard, edrHeadroom, _frameCount);
      [_runtime encodeRenderPassToTexture:mfxScreen.input
                               loadAction:MTLLoadActionDontCare
                               clearColor:MTLClearColorMake(0, 0, 0, 1)
                          isFinalDrawable:NO
                                    draws:^(LibretroMetalRenderEncoder *enc) {
                                      [enc setViewport:(MTLViewport){0.0, 0.0, (double)midContent.width,
                                                                     (double)midContent.height, 0.0, 1.0}];
                                      [enc setRenderPipelineState:midInPso];
                                      [enc drawQuad:kFullUnitQuad
                                           uniforms:&midInU
                                       uniformBytes:sizeof(midInU)
                                           texture0:midTex
                                           texture1:(cutBuf != nil ? nativeSrcTex : nil)
                                           sampler0:self->_nearest
                                        fragBuffer1:cutBuf];
                                    }];
      upscaledMid = [_metalFX encodeScreen:mfxScreen
                                     input:mfxScreen.input
                                    output:mfxScreen.output
                                   content:midContent
                                   runtime:_runtime];
      if (upscaledMid != nil) {
        [cb1Retained addObject:mfxScreen];
      }
    }
  }

  // === FLUSH CB 1 OFFSCREEN NOW (only when CB 1 recorded FI / MetalFX work) ===
  // On cache-hit 120 Hz hold frames, skip this flush so CB 2 encodes straight into
  // the open command buffer with zero wasted commit overhead.
  if (didOffscreenCb1Work) {
    [_runtime flushIntermediateCommandBufferWithRetainedObjects:cb1Retained];
    *flushedOut = YES;
  }

  // === CB 2: Acquire firstDrawable and present midpoint IMMEDIATELY ===
  *acqStartOut = mach_absolute_time();
  id<CAMetalDrawable> firstDrawable = [_layer nextDrawable];
  *acqEndOut = mach_absolute_time();
  if (firstDrawable == nil || firstDrawable.texture == nil) {
    self.frameInterpActive = NO;
    self.frameInterpStatus = @"bypass:drawable_busy";
    return nil;
  }
  id<MTLTexture> target = firstDrawable.texture;
  const NSUInteger dstW = target.width;
  const NSUInteger dstH = target.height;
  *targetWidthOut = dstW;
  *targetHeightOut = dstH;
  const MTLPixelFormat dstFmt = target.pixelFormat;
  const BOOL targetIsHdr = (dstFmt == MTLPixelFormatRGBA16Float);

  NSArray<LibretroPresenterScreen *> *actualScreens = [self screensForWidth:dstW height:dstH generation:generationOut];
  LibretroPresenterScreen *actualScreen = actualScreens.count > 0 ? actualScreens[0] : screen;
  const double outputWidth = (double)dstW;
  const double outputHeight = (double)dstH;
  const LibretroRect containerPixels =
      LibretroRectMake(actualScreen.container.x * outputWidth, actualScreen.container.y * outputHeight,
                       actualScreen.container.w * outputWidth, actualScreen.container.h * outputHeight);
  LibretroRect output =
      LibretroFitScreen(containerPixels, LibretroSourceAspect(coreAspect, source, rotation), actualScreen.format);
  if (RectIsUsable(output)) {
    const double outLeft = round(output.x);
    const double outTop = round(output.y);
    output = LibretroRectMake(outLeft, outTop, round(output.x + output.w) - outLeft,
                              round(output.y + output.h) - outTop);
  }
  if (!RectIsUsable(output) || output.w < 1.0 || output.h < 1.0) {
    self.frameInterpActive = NO;
    self.frameInterpStatus = @"bypass:layout_empty";
    return nil;
  }
  const double outputAlongX = fmax(quarterTurn ? output.h : output.w, 1.0);
  const double outputAlongY = fmax(quarterTurn ? output.w : output.h, 1.0);
  const BOOL fullDrawableCover =
      (output.x <= 0.5 && output.y <= 0.5 && (output.x + output.w) >= (outputWidth - 0.5) &&
       (output.y + output.h) >= (outputHeight - 0.5));
  const MTLLoadAction drawableLoadAction = fullDrawableCover ? MTLLoadActionDontCare : MTLLoadActionClear;
  simd_float4 quad[4];
  RotatedQuad(quad, output, outputWidth, outputHeight, rotation);
  const simd_float4 *_Nonnull quadPtr = quad;

  const BOOL mfxMatchesActual =
      (mfxScreen != nil && dstFmt == mfxScreen.pixelFormat && dstW == estW && dstH == estH);
  const BOOL useSharp2DMid =
      !(upscaledMid != nil && mfxMatchesActual) &&
      (settings.upscaleMode == LibretroVideoUpscaleModeSharp2D ||
       (wantMfxWithFi && MAX(partW, partH) <= 512u));
  const BOOL hd2DInBounds =
      (texels.w >= 1.0 && texels.h >= 1.0 && texels.w <= 640.0 && texels.h <= 512.0);
  const BOOL useHd2DMid =
      !(upscaledMid != nil && mfxMatchesActual) &&
      (settings.upscaleMode == LibretroVideoUpscaleModeHD2D) && hd2DInBounds;
  id<MTLSamplerState> midFallbackSampler = (useSharp2DMid || useHd2DMid || self.smooth) ? _linear : _nearest;

  if (![_runtime ensureFrameCommandBuffer]) {
    self.frameInterpActive = NO;
    self.frameInterpStatus = @"bypass:cb2_failed";
    return nil;
  }

  BOOL mfxMidDrawn = NO;
  NSMutableArray *cb2Retained = [NSMutableArray array];
  if (upscaledMid != nil && mfxMatchesActual) {
    id<MTLRenderPipelineState> midPassPso = [self pipelineForPreset:nil pixelFormat:dstFmt error:nil];
    if (midPassPso != nil) {
      [cb2Retained addObject:mfxScreen];
      const BOOL oneToOne = (double)upscaledMid.width == outputAlongX && (double)upscaledMid.height == outputAlongY;
      LibretroShaderUniforms su;
      memset(&su, 0, sizeof(su));
      SetPartUniforms(&su, LibretroRectUnit, (double)upscaledMid.width, (double)upscaledMid.height,
                      (double)upscaledMid.width, (double)upscaledMid.height, NO);
      // isFinalDrawable:NO emits a post-fragment queue barrier so subsequent CBs wait
      // cleanly before reusing scaler or persistent textures.
      [_runtime encodeRenderPassToTexture:target
                               loadAction:drawableLoadAction
                               clearColor:MTLClearColorMake(0, 0, 0, 1)
                          isFinalDrawable:NO
                                    draws:^(LibretroMetalRenderEncoder *enc) {
                                      [enc setRenderPipelineState:midPassPso];
                                      [enc drawQuad:quadPtr
                                           uniforms:&su
                                       uniformBytes:sizeof(su)
                                           texture0:upscaledMid
                                           texture1:nil
                                           sampler0:(oneToOne ? self->_nearest : self->_linear)
                                        fragBuffer1:nil];
                                    }];
      mfxMidDrawn = YES;
    }
  }
  if (!mfxMidDrawn) {
    id<MTLRenderPipelineState> directMidPso =
        (cutBuf != nil) ? [self postPipelineNamed:@"libretro_fi_present_cut_frag" pixelFormat:dstFmt]
                        : [self postPipelineNamed:@"libretro_post_present_frag" pixelFormat:dstFmt];
    if (directMidPso == nil) {
      self.frameInterpActive = NO;
      self.frameInterpStatus = @"bypass:mid_pso_missing";
      return nil;
    }
    LibretroPostUniforms midU;
    const LibretroSize midSourceSize = useHd2DMid ? texels : logicalSize;
    if (midTex == texture) {
      FillPostUniforms(&midU, source, frameWidth, frameHeight, textureWidth, textureHeight, flipped, midSourceSize,
                       outputAlongX, outputAlongY, settings, targetIsHdr, useSharp2DMid, NO, edrHeadroom, _frameCount);
    } else {
      FillPostUniforms(&midU, LibretroRectUnit, (double)midTex.width, (double)midTex.height, (double)midTex.width,
                       (double)midTex.height, NO, midSourceSize, outputAlongX, outputAlongY, settings, targetIsHdr,
                       useSharp2DMid, settings.frameInterpFlickerGuard, edrHeadroom, _frameCount);
    }
    if (useHd2DMid) midU.flags |= LibretroPostFlagHd2DXbrz;
    // isFinalDrawable:NO emits a post-fragment queue barrier so Frame N+1 CB 1
    // cannot overwrite _fiMidTex/_fiSourceTex while CB 2 is still sampling them.
    [_runtime encodeRenderPassToTexture:target
                             loadAction:drawableLoadAction
                             clearColor:MTLClearColorMake(0, 0, 0, 1)
                        isFinalDrawable:NO
                                  draws:^(LibretroMetalRenderEncoder *enc) {
                                    [enc setRenderPipelineState:directMidPso];
                                    [enc drawQuad:quadPtr
                                         uniforms:&midU
                                     uniformBytes:sizeof(midU)
                                         texture0:midTex
                                         texture1:(cutBuf != nil ? nativeSrcTex : nil)
                                         sampler0:midFallbackSampler
                                      fragBuffer1:cutBuf];
                                  }];
  }
  [_runtime queueDrawable:firstDrawable presentAtTime:0.0];
  atomic_fetch_add(&_presentedDrawableCount, 1u);
  [_runtime flushIntermediateCommandBufferWithRetainedObjects:cb2Retained];
  *flushedOut = YES;

  // === CB 3 (offscreen, BEFORE nextDrawable #2): MetalFX Spatial #2 (native -> auxOutput) ===
  // Running MetalFX #2 offscreen right after submitting firstDrawable lets the GPU
  // finish upscaling the native frame while CPU awaits scanout to free nativeDrawable,
  // and caches auxOutput for zero-cost 120 Hz hold frames.
  if (!canHold120) {
    if (mfxScreen != nil && mfxMatchesActual && [_metalFX ensureAuxTexturesForScreen:mfxScreen]) {
      id<MTLRenderPipelineState> natInPso =
          [self postPipelineNamed:@"libretro_post_present_frag" pixelFormat:mfxScreen.pixelFormat];
      if (natInPso != nil && [_runtime ensureFrameCommandBuffer]) {
        LibretroPostUniforms natInU;
        if (nativeSrcTex == texture) {
          FillPostUniforms(&natInU, source, frameWidth, frameHeight, textureWidth, textureHeight, flipped, logicalSize,
                           (double)natContent.width, (double)natContent.height, settings, targetIsHdr, NO, NO,
                           edrHeadroom, _frameCount);
        } else {
          FillPostUniforms(&natInU, LibretroRectUnit, (double)nativeSrcTex.width, (double)nativeSrcTex.height,
                           (double)nativeSrcTex.width, (double)nativeSrcTex.height, NO, logicalSize,
                           (double)natContent.width, (double)natContent.height, settings, targetIsHdr, NO, NO,
                           edrHeadroom, _frameCount);
        }
        [_runtime encodeRenderPassToTexture:mfxScreen.auxInput
                                 loadAction:MTLLoadActionDontCare
                                 clearColor:MTLClearColorMake(0, 0, 0, 1)
                            isFinalDrawable:NO
                                      draws:^(LibretroMetalRenderEncoder *enc) {
                                        [enc setViewport:(MTLViewport){0.0, 0.0, (double)natContent.width,
                                                                       (double)natContent.height, 0.0, 1.0}];
                                        [enc setRenderPipelineState:natInPso];
                                        [enc drawQuad:kFullUnitQuad
                                             uniforms:&natInU
                                         uniformBytes:sizeof(natInU)
                                             texture0:nativeSrcTex
                                             texture1:nil
                                             sampler0:self->_nearest
                                          fragBuffer1:nil];
                                      }];
        upscaledNat = [_metalFX encodeScreen:mfxScreen
                                       input:mfxScreen.auxInput
                                      output:mfxScreen.auxOutput
                                     content:natContent
                                     runtime:_runtime];
        if (upscaledNat != nil) {
          _fiMfxCacheScreen = mfxScreen;
          _fiMfxCacheSettings = settings;
          _fiMfxCacheEdrHeadroom = edrHeadroom;
          _fiMfxCachePartW = partW;
          _fiMfxCachePartH = partH;
          _fiMfxCacheValid = YES;
          [_runtime flushIntermediateCommandBufferWithRetainedObjects:@[ mfxScreen ]];
        } else {
          _fiMfxCacheValid = NO;
          [_runtime flushIntermediateCommandBufferWithRetainedObjects:@[ mfxScreen ]];
        }
      } else {
        _fiMfxCacheValid = NO;
      }
    } else {
      _fiMfxCacheValid = NO;
    }
  }

  // === CB 4 (final): Acquire nativeDrawable and present with relative VSYNC pacing ===
  id<CAMetalDrawable> nativeDrawable = [_layer nextDrawable];
  LibretroScreenMapping mapping;
  memset(&mapping, 0, sizeof(mapping));
  mapping.rotation = rotation;
  mapping.source = source;
  mapping.output = LibretroRectMake(output.x / outputWidth, output.y / outputHeight, output.w / outputWidth,
                                    output.h / outputHeight);

  if (nativeDrawable == nil || nativeDrawable.texture == nil ||
      nativeDrawable.texture.width != dstW || nativeDrawable.texture.height != dstH) {
    *primaryOut = firstDrawable;
    self.frameInterpActive = NO;
    self.frameInterpStatus = @"bypass:drawable_busy";
    return @[ MappingValue(mapping) ];
  }

  if (![_runtime ensureFrameCommandBuffer]) {
    *primaryOut = firstDrawable;
    self.frameInterpActive = NO;
    self.frameInterpStatus = @"bypass:cb3_failed";
    return @[ MappingValue(mapping) ];
  }

  const MTLPixelFormat natDstFmt = nativeDrawable.texture.pixelFormat;
  const BOOL natIsHdr = (natDstFmt == MTLPixelFormatRGBA16Float);
  const BOOL canUseMfxNat = (mfxScreen != nil && natDstFmt == mfxScreen.pixelFormat && dstW == estW && dstH == estH);
  BOOL mfxNatDrawn = NO;

  if (canUseMfxNat && upscaledNat != nil) {
    // Fast path: native frame was already upscaled offscreen in CB 3 (or cached on hold).
    // Pure lightweight 1:1 blit into nativeDrawable (~0.3 ms GPU).
    id<MTLRenderPipelineState> natPassPso = [self pipelineForPreset:nil pixelFormat:natDstFmt error:nil];
    if (natPassPso != nil) {
      [retained addObject:mfxScreen];
      const BOOL oneToOne = (double)upscaledNat.width == outputAlongX && (double)upscaledNat.height == outputAlongY;
      LibretroShaderUniforms su;
      memset(&su, 0, sizeof(su));
      SetPartUniforms(&su, LibretroRectUnit, (double)upscaledNat.width, (double)upscaledNat.height,
                      (double)upscaledNat.width, (double)upscaledNat.height, NO);
      [_runtime encodeRenderPassToTexture:nativeDrawable.texture
                               loadAction:drawableLoadAction
                               clearColor:MTLClearColorMake(0, 0, 0, 1)
                          isFinalDrawable:NO
                                    draws:^(LibretroMetalRenderEncoder *enc) {
                                      [enc setRenderPipelineState:natPassPso];
                                      [enc drawQuad:quadPtr
                                           uniforms:&su
                                       uniformBytes:sizeof(su)
                                           texture0:upscaledNat
                                           texture1:nil
                                           sampler0:(oneToOne ? self->_nearest : self->_linear)
                                        fragBuffer1:nil];
                                    }];
      mfxNatDrawn = YES;
    }
  } else if (canUseMfxNat) {
    // Fallback if aux textures were unavailable (low VRAM): upscale native inline.
    id<MTLRenderPipelineState> natInPso =
        [self postPipelineNamed:@"libretro_post_present_frag" pixelFormat:mfxScreen.pixelFormat];
    id<MTLRenderPipelineState> natPassPso = [self pipelineForPreset:nil pixelFormat:natDstFmt error:nil];
    if (natInPso != nil && natPassPso != nil) {
      LibretroPostUniforms natInU;
      if (nativeSrcTex == texture) {
        FillPostUniforms(&natInU, source, frameWidth, frameHeight, textureWidth, textureHeight, flipped, logicalSize,
                         (double)natContent.width, (double)natContent.height, settings, natIsHdr, NO, NO, edrHeadroom,
                         _frameCount);
      } else {
        FillPostUniforms(&natInU, LibretroRectUnit, (double)nativeSrcTex.width, (double)nativeSrcTex.height,
                         (double)nativeSrcTex.width, (double)nativeSrcTex.height, NO, logicalSize,
                         (double)natContent.width, (double)natContent.height, settings, natIsHdr, NO, NO, edrHeadroom,
                         _frameCount);
      }
      [_runtime markConsumerBarrierNeeded];
      [_runtime encodeRenderPassToTexture:mfxScreen.input
                               loadAction:MTLLoadActionDontCare
                               clearColor:MTLClearColorMake(0, 0, 0, 1)
                          isFinalDrawable:NO
                                    draws:^(LibretroMetalRenderEncoder *enc) {
                                      [enc setViewport:(MTLViewport){0.0, 0.0, (double)natContent.width,
                                                                     (double)natContent.height, 0.0, 1.0}];
                                      [enc setRenderPipelineState:natInPso];
                                      [enc drawQuad:kFullUnitQuad
                                           uniforms:&natInU
                                       uniformBytes:sizeof(natInU)
                                           texture0:nativeSrcTex
                                           texture1:nil
                                           sampler0:self->_nearest
                                        fragBuffer1:nil];
                                    }];
      id<MTLTexture> inlineUpscaledNat = [_metalFX encodeScreen:mfxScreen content:natContent runtime:_runtime];
      if (inlineUpscaledNat != nil) {
        [retained addObject:mfxScreen];
        const BOOL oneToOne =
            (double)inlineUpscaledNat.width == outputAlongX && (double)inlineUpscaledNat.height == outputAlongY;
        LibretroShaderUniforms su;
        memset(&su, 0, sizeof(su));
        SetPartUniforms(&su, LibretroRectUnit, (double)inlineUpscaledNat.width, (double)inlineUpscaledNat.height,
                        (double)inlineUpscaledNat.width, (double)inlineUpscaledNat.height, NO);
        [_runtime encodeRenderPassToTexture:nativeDrawable.texture
                                 loadAction:drawableLoadAction
                                 clearColor:MTLClearColorMake(0, 0, 0, 1)
                            isFinalDrawable:NO
                                      draws:^(LibretroMetalRenderEncoder *enc) {
                                        [enc setRenderPipelineState:natPassPso];
                                        [enc drawQuad:quadPtr
                                             uniforms:&su
                                         uniformBytes:sizeof(su)
                                             texture0:inlineUpscaledNat
                                             texture1:nil
                                             sampler0:(oneToOne ? self->_nearest : self->_linear)
                                          fragBuffer1:nil];
                                      }];
        mfxNatDrawn = YES;
      }
    }
  }
  if (!mfxNatDrawn) {
    id<MTLRenderPipelineState> directNatPso = [self postPipelineNamed:@"libretro_post_present_frag" pixelFormat:natDstFmt];
    if (directNatPso != nil) {
      const BOOL useSharp2DNat =
          (settings.upscaleMode == LibretroVideoUpscaleModeSharp2D ||
           (wantMfxWithFi && MAX(partW, partH) <= 512u));
      const BOOL useHd2DNat = (settings.upscaleMode == LibretroVideoUpscaleModeHD2D) && hd2DInBounds;
      id<MTLSamplerState> natSampler = (useSharp2DNat || useHd2DNat || self.smooth) ? _linear : _nearest;
      LibretroPostUniforms natU;
      const LibretroSize natSourceSize = useHd2DNat ? texels : logicalSize;
      if (nativeSrcTex == texture) {
        FillPostUniforms(&natU, source, frameWidth, frameHeight, textureWidth, textureHeight, flipped, natSourceSize,
                         outputAlongX, outputAlongY, settings, natIsHdr, useSharp2DNat, NO, edrHeadroom, _frameCount);
      } else {
        FillPostUniforms(&natU, LibretroRectUnit, (double)nativeSrcTex.width, (double)nativeSrcTex.height,
                         (double)nativeSrcTex.width, (double)nativeSrcTex.height, NO, natSourceSize, outputAlongX,
                         outputAlongY, settings, natIsHdr, useSharp2DNat, NO, edrHeadroom, _frameCount);
      }
      if (useHd2DNat) natU.flags |= LibretroPostFlagHd2DXbrz;
      [_runtime encodeRenderPassToTexture:nativeDrawable.texture
                               loadAction:drawableLoadAction
                               clearColor:MTLClearColorMake(0, 0, 0, 1)
                          isFinalDrawable:NO
                                    draws:^(LibretroMetalRenderEncoder *enc) {
                                      [enc setRenderPipelineState:directNatPso];
                                      [enc drawQuad:quadPtr
                                           uniforms:&natU
                                       uniformBytes:sizeof(natU)
                                           texture0:nativeSrcTex
                                           texture1:nil
                                           sampler0:natSampler
                                        fragBuffer1:nil];
                                    }];
    }
  }

  // Relative VSYNC pacing (immune to encode jitter & measuredDt spikes):
  // - 120 Hz ProMotion (8.33 ms refresh): 5.0 ms (> half refresh, 3.3 ms margin)
  //   ensures nativeDrawable lands on EXACTLY VSYNC k+1 (never dropped on k, never k+2).
  // - 60 Hz (16.67 ms refresh, 30 -> 60 games): 10.0 ms lands on VSYNC k+1 and
  //   skips the redundant following duplicate present.
  const CFTimeInterval minDuration = (settings.frameInterpTargetHz >= 100) ? 0.005 : 0.010;
  [_runtime queueDrawable:nativeDrawable presentAfterMinimumDuration:minDuration];
  atomic_fetch_add(&_presentedDrawableCount, 1u);
  atomic_fetch_add(&_fiEmittedFrameCount, 1u);
  if (settings.frameInterpTargetHz < 100) {
    _fiSkipNextDupPresent = YES;
  }

  *primaryOut = nativeDrawable;
  *emittedOut = YES;
  self.frameInterpActive = YES;
  self.frameInterpStatus = activeTag;
  const BOOL mfxCombinedActive = mfxNatDrawn && (mfxMidDrawn || !sameContentSize);
  if (mfxCombinedActive && mfxScreen != nil) {
    atomic_store(&_metalFXOutputWidth, (uint32_t)mfxScreen.outputSize.width);
    atomic_store(&_metalFXOutputHeight, (uint32_t)mfxScreen.outputSize.height);
  }
  [self noteMetalFXDrawn:mfxCombinedActive
                 failure:(mfxCombinedActive ? nil : (wantMfxWithFi ? (mfxFailure ?: @"METALFX_UNSUPPORTED") : nil))];
  return @[ MappingValue(mapping) ];
}

- (NSArray<NSValue *> *)encodeFrameIntoTarget:(id<MTLTexture>)target
                                      screens:(NSArray<LibretroPresenterScreen *> *)screens
                                      texture:(id<MTLTexture>)texture
                                        width:(unsigned)width
                                       height:(unsigned)height
                                      flipped:(BOOL)flipped
                                     settings:(LibretroVideoSettings)settings
                                  edrHeadroom:(float)edrHeadroom
                                     retained:(NSMutableArray *)retained {
  _fiMfxCacheValid = NO;
  _fiMfxCacheScreen = nil;
  if (_slangProgram != nil) {
    [self noteMetalFXDrawn:NO failure:nil];
    return [self encodeSlangScreens:screens
                             target:target
                            texture:texture
                              width:width
                             height:height
                            flipped:flipped
                           settings:settings
                        edrHeadroom:edrHeadroom];
  }
  if ([self wantsMetalFX]) {
    NSString *failure = nil;
    NSArray<NSValue *> *upscaled = [self encodeMetalFXScreens:screens
                                                       target:target
                                                      texture:texture
                                                        width:width
                                                       height:height
                                                      flipped:flipped
                                                     settings:settings
                                                  edrHeadroom:edrHeadroom
                                                     retained:retained
                                                      failure:&failure];
    [self noteMetalFXDrawn:upscaled != nil failure:failure];
    if (upscaled != nil) return upscaled;
  } else {
    [self noteMetalFXDrawn:NO failure:nil];
  }

  return [self encodeStandardOrPresetScreens:screens
                                      target:target
                                     texture:texture
                                       width:width
                                      height:height
                                     flipped:flipped
                                    settings:settings
                                 edrHeadroom:edrHeadroom];
}

#pragma mark - Slang (cross-queue MTLSharedEvent bridged on Metal 4)

- (NSArray<NSValue *> *)encodeSlangScreens:(NSArray<LibretroPresenterScreen *> *)screens
                                    target:(id<MTLTexture>)target
                                   texture:(id<MTLTexture>)texture
                                     width:(unsigned)width
                                    height:(unsigned)height
                                   flipped:(BOOL)flipped
                                  settings:(LibretroVideoSettings)settings
                               edrHeadroom:(float)edrHeadroom {
  const double outputWidth = (double)target.width;
  const double outputHeight = (double)target.height;
  const MTLPixelFormat dstFmt = target.pixelFormat;
  const BOOL targetIsHdr = (dstFmt == MTLPixelFormatRGBA16Float);
  NSArray<NeoSlangChain *> *chains = [self slangChainsForCount:screens.count];
  const unsigned rotation = self.rotation % 4;
  const BOOL quarterTurn = (rotation % 2) == 1;
  const double textureWidth = (double)MAX(texture.width, (NSUInteger)1);
  const double textureHeight = (double)MAX(texture.height, (NSUInteger)1);
  const double frameWidth = fmin((double)width, textureWidth);
  const double frameHeight = fmin((double)height, textureHeight);
  double coreAspect = (double)self.aspectRatio;
  if (!(coreAspect > 0.0) || isinf(coreAspect)) coreAspect = frameWidth / frameHeight;
  const BOOL smooth = self.smooth;

  const CFTimeInterval now = CACurrentMediaTime();
  NeoSlangFrameState state;
  memset(&state, 0, sizeof(state));
  state.frameCount = _frameCount;
  state.frameDirection = 1;
  state.rotation = rotation;
  state.coreAspect = (float)coreAspect;
  state.coreFPS = self.coreFPS > 0.0f ? self.coreFPS : 60.0f;
  state.frameTimeDelta = _slangLastEncode > 0 ? (uint32_t)fmin(fmax((now - _slangLastEncode) * 1e6, 0.0), 1e7) : 0;
  state.swapCount = 1;
  _slangLastEncode = now;

  id<MTLRenderPipelineState> copyPso = [self pipelineForPreset:nil pixelFormat:MTLPixelFormatBGRA8Unorm error:nil];

  const NSUInteger count = screens.count;
  NSMutableArray<NSValue *> *mappings = [NSMutableArray arrayWithCapacity:count];
  NSMutableArray *originals = [NSMutableArray arrayWithCapacity:count];
  NSMutableArray<NSValue *> *outputs = [NSMutableArray arrayWithCapacity:count];
  NSMutableArray<NSValue *> *alongSizes = [NSMutableArray arrayWithCapacity:count];
  NSString *failure = nil;

  // Step 1: Copy each screen's part into its chain's BGRA8 Original texture.
  for (NSUInteger index = 0; index < count; index++) {
    LibretroPresenterScreen *screen = screens[index];
    LibretroScreenMapping mapping;
    memset(&mapping, 0, sizeof(mapping));
    mapping.rotation = rotation;
    const LibretroRect source = LibretroRectIntersection(screen.source, LibretroRectUnit);
    mapping.source = source;
    const LibretroRect container = screen.container;
    LibretroRect output = LibretroRectMake(0.0, 0.0, 0.0, 0.0);
    if (RectIsUsable(source) && RectIsUsable(container)) {
      const LibretroRect containerPixels = LibretroRectMake(container.x * outputWidth, container.y * outputHeight,
                                                            container.w * outputWidth, container.h * outputHeight);
      output = LibretroFitScreen(containerPixels, LibretroSourceAspect(coreAspect, source, rotation), screen.format);
      const double left = round(output.x);
      const double top = round(output.y);
      output = LibretroRectMake(left, top, round(output.x + output.w) - left, round(output.y + output.h) - top);
    }
    id original = NSNull.null;
    CGSize along = CGSizeZero;
    if (RectIsUsable(output) && output.w >= 1.0 && output.h >= 1.0) {
      mapping.output = LibretroRectMake(output.x / outputWidth, output.y / outputHeight, output.w / outputWidth,
                                        output.h / outputHeight);
      NeoSlangChain *chain = index < chains.count ? chains[index] : nil;
      const NSUInteger partWidth = (NSUInteger)MAX(1L, lround(source.w * frameWidth));
      const NSUInteger partHeight = (NSUInteger)MAX(1L, lround(source.h * frameHeight));
      id<MTLTexture> origTex = [chain originalTextureWithWidth:partWidth height:partHeight];
      if (origTex != nil && copyPso != nil) {
        [_runtime ensureExternalAllocationResident:origTex];
        LibretroShaderUniforms copyU;
        memset(&copyU, 0, sizeof(copyU));
        SetPartUniforms(&copyU, source, frameWidth, frameHeight, textureWidth, textureHeight, flipped);
        [_runtime encodeRenderPassToTexture:origTex
                                 loadAction:MTLLoadActionDontCare
                                 clearColor:MTLClearColorMake(0, 0, 0, 1)
                            isFinalDrawable:NO
                                      draws:^(LibretroMetalRenderEncoder *enc) {
                                        [enc setRenderPipelineState:copyPso];
                                        [enc drawQuad:kFullUnitQuad
                                             uniforms:&copyU
                                         uniformBytes:sizeof(copyU)
                                             texture0:texture
                                             texture1:nil
                                             sampler0:self->_nearest
                                          fragBuffer1:nil];
                                      }];
        original = origTex;
        along = quarterTurn ? CGSizeMake(output.h, output.w) : CGSizeMake(output.w, output.h);
      } else if (failure == nil) {
        failure = @"CHAIN_ALLOCATION";
      }
    }
    [mappings addObject:MappingValue(mapping)];
    [originals addObject:original];
    [outputs addObject:[NSValue valueWithBytes:&output objCType:@encode(LibretroRect)]];
    [alongSizes addObject:[NSValue valueWithCGSize:along]];
  }

  // Step 2: Run NeoSlangChain passes via Metal 3 bridge (MTLSharedEvent on Metal 4).
  NSMutableArray *results = [NSMutableArray arrayWithCapacity:count];
  NSMutableArray<NSNumber *> *nearestFlags = [NSMutableArray arrayWithCapacity:count];
  for (NSUInteger index = 0; index < count; index++) {
    [results addObject:NSNull.null];
    [nearestFlags addObject:@NO];
  }
  __block BOOL encodedScreen = NO;
  __block NSString *bridgeFailure = failure;
  [_runtime runMetal3BridgeBlock:^BOOL(id<MTLCommandBuffer> cb3) {
    for (NSUInteger index = 0; index < count; index++) {
      if (originals[index] == NSNull.null || index >= chains.count) continue;
      LibretroRect output;
      [outputs[index] getValue:&output size:sizeof(output)];
      const CGSize along = alongSizes[index].CGSizeValue;
      NeoSlangChain *chain = chains[index];
      id<MTLTexture> last = [chain encodeOnCommandBuffer:cb3
                                              outputSize:along
                                            viewportSize:CGSizeMake(output.w, output.h)
                                                   frame:state
                                                  smooth:smooth];
      if (last != nil) {
        results[index] = last;
        nearestFlags[index] = @(chain.lastPassMatchesOutput);
        encodedScreen = YES;
      } else if (bridgeFailure == nil) {
        bridgeFailure = chain.lastFailureCode ?: @"CHAIN_FAILED";
        NSLog(@"[Libretro] slang chain of screen %lu: %@ (%@), standard picture", (unsigned long)index, bridgeFailure,
              chain.lastFailureDetail ?: @"");
      }
    }
    return encodedScreen;
  }];
  failure = bridgeFailure;
  if (!encodedScreen && failure == nil) failure = @"CHAIN_NO_PICTURE";
  if (![self.slangFailureCode isEqualToString:failure] && (failure != nil || self.slangFailureCode != nil)) {
    self.slangFailureCode = failure;
  }

  for (id item in results) {
    if (item != NSNull.null) [_runtime ensureExternalAllocationResident:item];
  }

  // Step 3: Compose into target (applying HDR/EDR linear transfer + user grading when active).
  const BOOL usePost = targetIsHdr || LibretroVideoNeedsColorOrHdrPass(settings);
  id<MTLRenderPipelineState> composePso =
      usePost ? [self postPipelineNamed:@"libretro_post_present_frag" pixelFormat:dstFmt]
              : [self pipelineForPreset:nil pixelFormat:dstFmt error:nil];
  if (composePso == nil) composePso = [self pipelineForPreset:nil pixelFormat:dstFmt error:nil];

  [_runtime encodeRenderPassToTexture:target
                           loadAction:MTLLoadActionClear
                           clearColor:MTLClearColorMake(0, 0, 0, 1)
                      isFinalDrawable:YES
                                draws:^(LibretroMetalRenderEncoder *enc) {
                                  [enc setRenderPipelineState:composePso];
                                  for (NSUInteger index = 0; index < count; index++) {
                                    LibretroRect output;
                                    [outputs[index] getValue:&output size:sizeof(output)];
                                    if (!RectIsUsable(output) || output.w < 1.0 || output.h < 1.0) continue;
                                    simd_float4 quad[4];
                                    RotatedQuad(quad, output, outputWidth, outputHeight, rotation);
                                    id result = results[index];
                                    id<MTLTexture> drawTex = nil;
                                    id<MTLSamplerState> smp = nil;
                                    LibretroRect srcRect = LibretroRectUnit;
                                    double fw = 1.0, fh = 1.0, tw = 1.0, th = 1.0;
                                    BOOL drawFlipped = NO;
                                    if (result != NSNull.null) {
                                      id<MTLTexture> last = result;
                                      drawTex = last;
                                      fw = tw = (double)last.width;
                                      fh = th = (double)last.height;
                                      smp = (nearestFlags[index].boolValue || !smooth) ? self->_nearest : self->_linear;
                                    } else {
                                      drawTex = texture;
                                      srcRect = LibretroRectIntersection(screens[index].source, LibretroRectUnit);
                                      fw = frameWidth;
                                      fh = frameHeight;
                                      tw = textureWidth;
                                      th = textureHeight;
                                      drawFlipped = flipped;
                                      smp = smooth ? self->_linear : self->_nearest;
                                    }
                                    if (usePost) {
                                      LibretroPostUniforms pu;
                                      const double ox = fmax(quarterTurn ? output.h : output.w, 1.0);
                                      const double oy = fmax(quarterTurn ? output.w : output.h, 1.0);
                                      FillPostUniforms(&pu, srcRect, fw, fh, tw, th, drawFlipped,
                                                       (LibretroSize){srcRect.w * fw, srcRect.h * fh}, ox, oy, settings,
                                                       targetIsHdr, NO, NO, edrHeadroom, self->_frameCount);
                                      [enc drawQuad:quad
                                           uniforms:&pu
                                       uniformBytes:sizeof(pu)
                                           texture0:drawTex
                                           texture1:nil
                                           sampler0:smp
                                        fragBuffer1:nil];
                                    } else {
                                      LibretroShaderUniforms su;
                                      memset(&su, 0, sizeof(su));
                                      SetPartUniforms(&su, srcRect, fw, fh, tw, th, drawFlipped);
                                      [enc drawQuad:quad
                                           uniforms:&su
                                       uniformBytes:sizeof(su)
                                           texture0:drawTex
                                           texture1:nil
                                           sampler0:smp
                                        fragBuffer1:nil];
                                    }
                                  }
                                }];
  return [mappings copy];
}

#pragma mark - MetalFX Spatial (Metal 4 & Metal 3)

- (void)setDiagnosticHandler:(void (^)(NSString *))diagnosticHandler {
  _diagnosticHandler = [diagnosticHandler copy];
  _metalFX.diagnosticHandler = _diagnosticHandler;
  _runtime.diagnosticHandler = _diagnosticHandler;
}

- (NSUInteger)metalFXTextureBytes {
  return _metalFX.textureBytes;
}

- (double)metalFXMaxScaleFactorForSettings:(LibretroVideoSettings)settings {
  if (!self.metalFXFullScreenResolution) return LIBRETRO_METALFX_MAX_FACTOR;
  const NSInteger scale = LibretroVideoGbaRenderScaleClamp(settings.gbaRenderScale);
  if (scale == 1) return 1.0;
  if (scale >= 2) return (double)scale;
  return 0.0;
}

- (BOOL)wantsMetalFX {
  if (_metalFX == nil || _activePreset != nil || _metalFXOverride < 0) return NO;
  if (_metalFXOverride > 0) return YES;
  if (self.metalFXFullScreenResolution && self.videoSettings.gbaRenderScale == 1) return NO;
  return self.metalFXEnabled && !self.metalFXSuspended;
}

- (void)noteMetalFXDrawn:(BOOL)drawn failure:(nullable NSString *)failure {
  if (_metalFX == nil) return;
  if (!drawn) {
    atomic_store(&_metalFXOutputWidth, 0u);
    atomic_store(&_metalFXOutputHeight, 0u);
  }
  if (drawn != _metalFXDrewLastFrame) {
    _metalFXDrewLastFrame = drawn;
    self.metalFXActive = drawn;
  }
  const BOOL wanted = [self wantsMetalFX];
  if (wanted) {
    _metalFXHeld = YES;
  } else if (_metalFXHeld && _metalFXOverride == 0) {
    _metalFXHeld = NO;
    [_metalFX reset];
  }
  NSString *code = wanted ? failure : nil;
  NSString *previous = self.metalFXFailureCode;
  if (code != previous && ![code isEqualToString:previous]) {
    self.metalFXFailureCode = code;
    void (^diagnostic)(NSString *) = self.diagnosticHandler;
    if (diagnostic != nil && _metalFXOverride == 0) {
      diagnostic([NSString stringWithFormat:@"[rb-metalfx] %@",
                                            code != nil ? [@"standard picture " stringByAppendingString:code]
                                                        : (wanted ? @"every screen upscaled" : @"off")]);
    }
  }
}

- (nullable NSArray<NSValue *> *)encodeMetalFXScreens:(NSArray<LibretroPresenterScreen *> *)screens
                                               target:(id<MTLTexture>)target
                                              texture:(id<MTLTexture>)texture
                                                width:(unsigned)width
                                               height:(unsigned)height
                                              flipped:(BOOL)flipped
                                             settings:(LibretroVideoSettings)settings
                                          edrHeadroom:(float)edrHeadroom
                                             retained:(NSMutableArray *)retained
                                              failure:(NSString *_Nullable *_Nonnull)failureOut {
  *failureOut = nil;
  const double outputWidth = (double)target.width;
  const double outputHeight = (double)target.height;
  const MTLPixelFormat dstFmt = target.pixelFormat;
  const BOOL targetIsHdr = (dstFmt == MTLPixelFormatRGBA16Float);
  const MTLPixelFormat mfxFmt = targetIsHdr ? MTLPixelFormatRGBA16Float : MTLPixelFormatBGRA8Unorm;
  const unsigned rotation = self.rotation % 4;
  const BOOL quarterTurn = (rotation % 2) == 1;
  const double textureWidth = (double)MAX(texture.width, (NSUInteger)1);
  const double textureHeight = (double)MAX(texture.height, (NSUInteger)1);
  const double frameWidth = fmin((double)width, textureWidth);
  const double frameHeight = fmin((double)height, textureHeight);
  double coreAspect = (double)self.aspectRatio;
  if (!(coreAspect > 0.0) || isinf(coreAspect)) coreAspect = frameWidth / frameHeight;
  const BOOL smooth = self.smooth;

  id<MTLRenderPipelineState> hdrInputPso =
      targetIsHdr ? [self postPipelineNamed:@"libretro_post_present_frag" pixelFormat:MTLPixelFormatRGBA16Float] : nil;
  id<MTLRenderPipelineState> sdrCopyPso = [self pipelineForPreset:nil pixelFormat:MTLPixelFormatBGRA8Unorm error:nil];

  const NSUInteger count = screens.count;
  [_metalFX keepScreens:count];
  NSMutableArray<NSValue *> *mappings = [NSMutableArray arrayWithCapacity:count];
  NSMutableArray *results = [NSMutableArray arrayWithCapacity:count];
  NSMutableArray<NSValue *> *outputs = [NSMutableArray arrayWithCapacity:count];
  NSMutableArray<NSNumber *> *nearestFlags = [NSMutableArray arrayWithCapacity:count];
  NSString *failure = nil;
  BOOL upscaledScreen = NO;
  uint32_t primaryUpscaledW = 0u;
  uint32_t primaryUpscaledH = 0u;

  for (NSUInteger index = 0; index < count; index++) {
    LibretroPresenterScreen *screen = screens[index];
    LibretroScreenMapping mapping;
    memset(&mapping, 0, sizeof(mapping));
    mapping.rotation = rotation;
    const LibretroRect source = LibretroRectIntersection(screen.source, LibretroRectUnit);
    mapping.source = source;
    const LibretroRect container = screen.container;
    LibretroRect output = LibretroRectMake(0.0, 0.0, 0.0, 0.0);
    if (RectIsUsable(source) && RectIsUsable(container)) {
      const LibretroRect containerPixels = LibretroRectMake(container.x * outputWidth, container.y * outputHeight,
                                                            container.w * outputWidth, container.h * outputHeight);
      output = LibretroFitScreen(containerPixels, LibretroSourceAspect(coreAspect, source, rotation), screen.format);
      const double left = round(output.x);
      const double top = round(output.y);
      output = LibretroRectMake(left, top, round(output.x + output.w) - left, round(output.y + output.h) - top);
    }
    id result = NSNull.null;
    BOOL oneToOne = NO;
    if (RectIsUsable(output) && output.w >= 1.0 && output.h >= 1.0) {
      mapping.output = LibretroRectMake(output.x / outputWidth, output.y / outputHeight, output.w / outputWidth,
                                        output.h / outputHeight);
      const LibretroMetalFXSize content = LibretroMetalFXSizeMake((NSUInteger)MAX(1L, lround(source.w * frameWidth)),
                                                                  (NSUInteger)MAX(1L, lround(source.h * frameHeight)));
      const double alongWidth = quarterTurn ? output.h : output.w;
      const double alongHeight = quarterTurn ? output.w : output.h;
      const double mfxMaxFactor = [self metalFXMaxScaleFactorForSettings:settings];
      const LibretroMetalFXSize scaled =
          LibretroMetalFXOutputSizeWithMaxFactor(content, alongWidth, alongHeight, mfxMaxFactor);
      NSString *screenFailure = nil;
      LibretroMetalFXScreen *state = nil;
      if (LibretroMetalFXSizeIsEmpty(scaled)) {
        screenFailure = @"METALFX_RATIO";
      } else {
        state = [_metalFX screenAtIndex:index
                                content:content
                                 output:scaled
                            pixelFormat:mfxFmt
                                    hdr:targetIsHdr
                            synchronous:_metalFXSynchronous
                                failure:&screenFailure];
      }
      if (state != nil) {
        if (targetIsHdr && hdrInputPso != nil) {
          // Convert sRGB source -> GBA color profile + grading + linear EDR BEFORE 16-bit HDR MetalFX!
          LibretroPostUniforms pu;
          FillPostUniforms(&pu, source, frameWidth, frameHeight, textureWidth, textureHeight, flipped,
                           (LibretroSize){(double)content.width, (double)content.height}, (double)content.width,
                           (double)content.height, settings, YES, NO, NO, edrHeadroom, _frameCount);
          [_runtime encodeRenderPassToTexture:state.input
                                   loadAction:MTLLoadActionDontCare
                                   clearColor:MTLClearColorMake(0, 0, 0, 1)
                              isFinalDrawable:NO
                                        draws:^(LibretroMetalRenderEncoder *enc) {
                                          [enc setViewport:(MTLViewport){0.0, 0.0, (double)content.width,
                                                                         (double)content.height, 0.0, 1.0}];
                                          [enc setRenderPipelineState:hdrInputPso];
                                          [enc drawQuad:kFullUnitQuad
                                               uniforms:&pu
                                           uniformBytes:sizeof(pu)
                                               texture0:texture
                                               texture1:nil
                                               sampler0:self->_nearest
                                            fragBuffer1:nil];
                                        }];
        } else if (sdrCopyPso != nil) {
          LibretroShaderUniforms copyU;
          memset(&copyU, 0, sizeof(copyU));
          SetPartUniforms(&copyU, source, frameWidth, frameHeight, textureWidth, textureHeight, flipped);
          [_runtime encodeRenderPassToTexture:state.input
                                   loadAction:MTLLoadActionDontCare
                                   clearColor:MTLClearColorMake(0, 0, 0, 1)
                              isFinalDrawable:NO
                                        draws:^(LibretroMetalRenderEncoder *enc) {
                                          [enc setViewport:(MTLViewport){0.0, 0.0, (double)content.width,
                                                                         (double)content.height, 0.0, 1.0}];
                                          [enc setRenderPipelineState:sdrCopyPso];
                                          [enc drawQuad:kFullUnitQuad
                                               uniforms:&copyU
                                           uniformBytes:sizeof(copyU)
                                               texture0:texture
                                               texture1:nil
                                               sampler0:self->_nearest
                                            fragBuffer1:nil];
                                        }];
        }
        id<MTLTexture> upscaled = [_metalFX encodeScreen:state content:content runtime:_runtime];
        if (upscaled != nil) {
          [retained addObject:state];
          result = upscaled;
          oneToOne = (double)upscaled.width == alongWidth && (double)upscaled.height == alongHeight;
          upscaledScreen = YES;
          if (index == 0) {
            primaryUpscaledW = (uint32_t)upscaled.width;
            primaryUpscaledH = (uint32_t)upscaled.height;
          }
        } else {
          screenFailure = @"METALFX_UNSUPPORTED";
        }
      }
      if (result == NSNull.null && failure == nil) failure = screenFailure;
    }
    [mappings addObject:MappingValue(mapping)];
    [results addObject:result];
    [outputs addObject:[NSValue valueWithBytes:&output objCType:@encode(LibretroRect)]];
    [nearestFlags addObject:@(oneToOne)];
  }
  *failureOut = failure;
  if (!upscaledScreen) return nil;
  atomic_store(&_metalFXOutputWidth, primaryUpscaledW);
  atomic_store(&_metalFXOutputHeight, primaryUpscaledH);

  id<MTLRenderPipelineState> passPso = [self pipelineForPreset:nil pixelFormat:dstFmt error:nil];
  id<MTLRenderPipelineState> postPso = [self postPipelineNamed:@"libretro_post_present_frag" pixelFormat:dstFmt];
  const BOOL sdrNeedsGrade = !targetIsHdr && LibretroVideoNeedsColorOrHdrPass(settings);

  [_runtime encodeRenderPassToTexture:target
                           loadAction:MTLLoadActionClear
                           clearColor:MTLClearColorMake(0, 0, 0, 1)
                      isFinalDrawable:YES
                                draws:^(LibretroMetalRenderEncoder *enc) {
                                  for (NSUInteger index = 0; index < count; index++) {
                                    LibretroRect output;
                                    [outputs[index] getValue:&output size:sizeof(output)];
                                    if (!RectIsUsable(output) || output.w < 1.0 || output.h < 1.0) continue;
                                    simd_float4 quad[4];
                                    RotatedQuad(quad, output, outputWidth, outputHeight, rotation);
                                    id result = results[index];
                                    if (result != NSNull.null) {
                                      id<MTLTexture> upscaled = result;
                                      id<MTLSamplerState> smp = nearestFlags[index].boolValue ? self->_nearest : self->_linear;
                                      if (sdrNeedsGrade && postPso != nil) {
                                        LibretroPostUniforms pu;
                                        FillPostUniforms(&pu, LibretroRectUnit, (double)upscaled.width,
                                                         (double)upscaled.height, (double)upscaled.width,
                                                         (double)upscaled.height, NO,
                                                         (LibretroSize){(double)upscaled.width, (double)upscaled.height},
                                                         quarterTurn ? output.h : output.w,
                                                         quarterTurn ? output.w : output.h, settings, NO, NO, NO,
                                                         edrHeadroom, self->_frameCount);
                                        [enc setRenderPipelineState:postPso];
                                        [enc drawQuad:quad
                                             uniforms:&pu
                                         uniformBytes:sizeof(pu)
                                             texture0:upscaled
                                             texture1:nil
                                             sampler0:smp
                                          fragBuffer1:nil];
                                      } else if (passPso != nil) {
                                        // HDR MetalFX output is already graded + linear EDR: draw 1:1 without double transfer!
                                        LibretroShaderUniforms su;
                                        memset(&su, 0, sizeof(su));
                                        SetPartUniforms(&su, LibretroRectUnit, (double)upscaled.width,
                                                        (double)upscaled.height, (double)upscaled.width,
                                                        (double)upscaled.height, NO);
                                        [enc setRenderPipelineState:passPso];
                                        [enc drawQuad:quad
                                             uniforms:&su
                                         uniformBytes:sizeof(su)
                                             texture0:upscaled
                                             texture1:nil
                                             sampler0:smp
                                          fragBuffer1:nil];
                                      }
                                    } else {
                                      const LibretroRect source = LibretroRectIntersection(screens[index].source, LibretroRectUnit);
                                      const LibretroSize texels = {source.w * frameWidth, source.h * frameHeight};
                                      const double ox = quarterTurn ? output.h : output.w;
                                      const double oy = quarterTurn ? output.w : output.h;
                                      const BOOL minified = self.linearMinification && MinifiedPart(texels, ox, oy);
                                      id<MTLSamplerState> smp = (smooth || minified) ? self->_linear : self->_nearest;
                                      if ((targetIsHdr || sdrNeedsGrade) && postPso != nil) {
                                        LibretroPostUniforms pu;
                                        FillPostUniforms(&pu, source, frameWidth, frameHeight, textureWidth,
                                                         textureHeight, flipped, texels, ox, oy, settings, targetIsHdr,
                                                         NO, NO, edrHeadroom, self->_frameCount);
                                        [enc setRenderPipelineState:postPso];
                                        [enc drawQuad:quad
                                             uniforms:&pu
                                         uniformBytes:sizeof(pu)
                                             texture0:texture
                                             texture1:nil
                                             sampler0:smp
                                          fragBuffer1:nil];
                                      } else if (passPso != nil) {
                                        LibretroShaderUniforms su;
                                        memset(&su, 0, sizeof(su));
                                        SetPartUniforms(&su, source, frameWidth, frameHeight, textureWidth,
                                                        textureHeight, flipped);
                                        [enc setRenderPipelineState:passPso];
                                        [enc drawQuad:quad
                                             uniforms:&su
                                         uniformBytes:sizeof(su)
                                             texture0:texture
                                             texture1:nil
                                             sampler0:smp
                                          fragBuffer1:nil];
                                      }
                                    }
                                  }
                                }];
  return [mappings copy];
}

- (nullable NSDictionary<NSString *, NSNumber *> *)measureMetalFXGPUTime:(NSUInteger)iterations {
  if (atomic_load(&_shutDown) || _metalFX == nil || _slangProgram != nil || _activePreset != nil ||
      _lastTexture == nil || iterations == 0) {
    return nil;
  }
  _metalFXOverride = 1;
  _metalFXSynchronous = YES;
  const double upscaled = [self measureLastFrameGPUTime:iterations];
  const BOOL drawn = _metalFXDrewLastFrame;
  _metalFXSynchronous = NO;
  _metalFXOverride = -1;
  const double standard = drawn ? [self measureLastFrameGPUTime:iterations] : 0.0;
  _metalFXOverride = 0;
  os_unfair_lock_lock(&_lock);
  _gpuGeneration++;
  _gpuSampleCount = 0;
  _gpuSampleNext = 0;
  os_unfair_lock_unlock(&_lock);
  [self noteMetalFXDrawn:NO failure:nil];
  if (!drawn || !(upscaled > 0.0) || !(standard > 0.0)) return nil;
  return @{@"metalfx" : @(upscaled), @"standard" : @(standard)};
}

#pragma mark - Standard / Sharp 2D / Built-in Presets

- (NSArray<NSValue *> *)encodeStandardOrPresetScreens:(NSArray<LibretroPresenterScreen *> *)screens
                                               target:(id<MTLTexture>)target
                                              texture:(id<MTLTexture>)texture
                                                width:(unsigned)width
                                               height:(unsigned)height
                                              flipped:(BOOL)flipped
                                             settings:(LibretroVideoSettings)settings
                                          edrHeadroom:(float)edrHeadroom {
  const MTLPixelFormat dstFmt = target.pixelFormat;
  const BOOL targetIsHdr = (dstFmt == MTLPixelFormatRGBA16Float);

  // Built-in preset in HDR mode: render sRGB preset into BGRA8 intermediate,
  // then run post_present_frag into RGBA16Float for accurate linear EDR output.
  if (_activePreset != nil && targetIsHdr) {
    if (_presetHdrIntermediate == nil || _presetHdrIntermediate.width != target.width ||
        _presetHdrIntermediate.height != target.height) {
      if (_presetHdrIntermediate != nil) [_runtime retireAllocation:_presetHdrIntermediate];
      MTLTextureDescriptor *desc =
          [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                             width:target.width
                                                            height:target.height
                                                         mipmapped:NO];
      desc.storageMode = MTLStorageModePrivate;
      desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
      _presetHdrIntermediate = [_device newTextureWithDescriptor:desc];
      if (_presetHdrIntermediate != nil) [_runtime trackAllocation:_presetHdrIntermediate];
    }
    id<MTLRenderPipelineState> postPso = [self postPipelineNamed:@"libretro_post_present_frag" pixelFormat:dstFmt];
    if (_presetHdrIntermediate != nil && postPso != nil) {
      NSArray<NSValue *> *mappings = [self encodePresetPassIntoTarget:_presetHdrIntermediate
                                                              screens:screens
                                                              texture:texture
                                                                width:width
                                                               height:height
                                                              flipped:flipped
                                                      isFinalDrawable:NO];
      LibretroPostUniforms pu;
      FillPostUniforms(&pu, LibretroRectUnit, (double)target.width, (double)target.height, (double)target.width,
                       (double)target.height, NO, (LibretroSize){(double)target.width, (double)target.height},
                       (double)target.width, (double)target.height, settings, YES, NO, NO, edrHeadroom, _frameCount);
      [_runtime encodeRenderPassToTexture:target
                               loadAction:MTLLoadActionDontCare
                               clearColor:MTLClearColorMake(0, 0, 0, 1)
                          isFinalDrawable:YES
                                    draws:^(LibretroMetalRenderEncoder *enc) {
                                      [enc setRenderPipelineState:postPso];
                                      [enc drawQuad:kFullUnitQuad
                                           uniforms:&pu
                                       uniformBytes:sizeof(pu)
                                           texture0:self->_presetHdrIntermediate
                                           texture1:nil
                                           sampler0:self->_nearest
                                        fragBuffer1:nil];
                                    }];
      return mappings;
    }
  } else if (_presetHdrIntermediate != nil) {
    [_runtime retireAllocation:_presetHdrIntermediate];
    _presetHdrIntermediate = nil;
  }

  if (_activePreset != nil) {
    return [self encodePresetPassIntoTarget:target
                                    screens:screens
                                    texture:texture
                                      width:width
                                     height:height
                                    flipped:flipped
                            isFinalDrawable:YES];
  }

  // Standard or OLED/HDR/GBA/Sharp2D/HD2D single-pass draw directly to target.
  const BOOL useSharp2D = (settings.upscaleMode == LibretroVideoUpscaleModeSharp2D);
  const BOOL useHd2D = (settings.upscaleMode == LibretroVideoUpscaleModeHD2D);
  const BOOL usePost = targetIsHdr || LibretroVideoNeedsPostPass(settings);
  id<MTLRenderPipelineState> postPso = usePost ? [self postPipelineNamed:@"libretro_post_present_frag" pixelFormat:dstFmt] : nil;
  id<MTLRenderPipelineState> passPso = [self pipelineForPreset:nil pixelFormat:dstFmt error:nil];
  const BOOL drawWithPost = (usePost && postPso != nil);

  const double outputWidth = (double)target.width;
  const double outputHeight = (double)target.height;
  const unsigned rotation = self.rotation % 4;
  const BOOL quarterTurn = (rotation % 2) == 1;
  const double textureWidth = (double)MAX(texture.width, (NSUInteger)1);
  const double textureHeight = (double)MAX(texture.height, (NSUInteger)1);
  const double frameWidth = fmin((double)width, textureWidth);
  const double frameHeight = fmin((double)height, textureHeight);
  double coreAspect = (double)self.aspectRatio;
  if (!(coreAspect > 0.0) || isinf(coreAspect)) coreAspect = frameWidth / frameHeight;
  const BOOL smooth = self.smooth;
  const BOOL minifyLinear = self.linearMinification;

  NSMutableArray<NSValue *> *mappings = [NSMutableArray arrayWithCapacity:screens.count];
  [_runtime encodeRenderPassToTexture:target
                           loadAction:MTLLoadActionClear
                           clearColor:MTLClearColorMake(0, 0, 0, 1)
                      isFinalDrawable:YES
                                draws:^(LibretroMetalRenderEncoder *enc) {
                                  [enc setRenderPipelineState:drawWithPost ? postPso : passPso];
                                  for (LibretroPresenterScreen *screen in screens) {
                                    LibretroScreenMapping mapping;
                                    memset(&mapping, 0, sizeof(mapping));
                                    mapping.rotation = rotation;
                                    const LibretroRect source = LibretroRectIntersection(screen.source, LibretroRectUnit);
                                    mapping.source = source;
                                    const LibretroRect container = screen.container;
                                    LibretroRect output = LibretroRectMake(0.0, 0.0, 0.0, 0.0);
                                    if (RectIsUsable(source) && RectIsUsable(container)) {
                                      const LibretroRect containerPixels =
                                          LibretroRectMake(container.x * outputWidth, container.y * outputHeight,
                                                           container.w * outputWidth, container.h * outputHeight);
                                      output = LibretroFitScreen(containerPixels,
                                                                 LibretroSourceAspect(coreAspect, source, rotation),
                                                                 screen.format);
                                    }
                                    if (!RectIsUsable(output)) {
                                      [mappings addObject:MappingValue(mapping)];
                                      continue;
                                    }
                                    mapping.output = LibretroRectMake(output.x / outputWidth, output.y / outputHeight,
                                                                      output.w / outputWidth, output.h / outputHeight);
                                    [mappings addObject:MappingValue(mapping)];

                                    simd_float4 quad[4];
                                    RotatedQuad(quad, output, outputWidth, outputHeight, rotation);
                                    const LibretroSize texels = {source.w * frameWidth, source.h * frameHeight};
                                    const LibretroSize sourceSize = LibretroShaderSourceSize(texels, screen.nominalSize);
                                    const BOOL partHd2D = useHd2D && texels.w >= 1.0 && texels.h >= 1.0 &&
                                                          texels.w <= 640.0 && texels.h <= 512.0;
                                    const double outputAlongX = fmax(quarterTurn ? output.h : output.w, 1.0);
                                    const double outputAlongY = fmax(quarterTurn ? output.w : output.h, 1.0);
                                    const BOOL linear =
                                        useSharp2D || partHd2D || smooth ||
                                        (minifyLinear && MinifiedPart(texels, outputAlongX, outputAlongY));
                                    id<MTLSamplerState> smp = linear ? self->_linear : self->_nearest;
                                    if (drawWithPost) {
                                      LibretroPostUniforms pu;
                                      FillPostUniforms(&pu, source, frameWidth, frameHeight, textureWidth,
                                                       textureHeight, flipped, partHd2D ? texels : sourceSize,
                                                       outputAlongX, outputAlongY, settings, targetIsHdr, useSharp2D,
                                                       NO, edrHeadroom, self->_frameCount);
                                      if (partHd2D) pu.flags |= LibretroPostFlagHd2DXbrz;
                                      [enc drawQuad:quad
                                           uniforms:&pu
                                       uniformBytes:sizeof(pu)
                                           texture0:texture
                                           texture1:nil
                                           sampler0:smp
                                        fragBuffer1:nil];
                                    } else {
                                      LibretroShaderUniforms su;
                                      memset(&su, 0, sizeof(su));
                                      SetPartUniforms(&su, source, frameWidth, frameHeight, textureWidth,
                                                      textureHeight, flipped);
                                      su.SourceSize = simd_make_float4((float)sourceSize.w, (float)sourceSize.h,
                                                                       (float)(1.0 / sourceSize.w),
                                                                       (float)(1.0 / sourceSize.h));
                                      su.OriginalSize = su.SourceSize;
                                      su.OutputSize = simd_make_float4((float)outputAlongX, (float)outputAlongY,
                                                                       (float)(1.0 / outputAlongX),
                                                                       (float)(1.0 / outputAlongY));
                                      su.FrameCount = self->_frameCount;
                                      [enc drawQuad:quad
                                           uniforms:&su
                                       uniformBytes:sizeof(su)
                                           texture0:texture
                                           texture1:nil
                                           sampler0:smp
                                        fragBuffer1:nil];
                                    }
                                  }
                                }];
  return [mappings copy];
}

- (NSArray<NSValue *> *)encodePresetPassIntoTarget:(id<MTLTexture>)target
                                           screens:(NSArray<LibretroPresenterScreen *> *)screens
                                           texture:(id<MTLTexture>)texture
                                             width:(unsigned)width
                                            height:(unsigned)height
                                           flipped:(BOOL)flipped
                                   isFinalDrawable:(BOOL)isFinalDrawable {
  float parameters[LIBRETRO_SHADER_SLOTS];
  os_unfair_lock_lock(&_lock);
  memcpy(parameters, _parameterValues, sizeof(parameters));
  const uint32_t distortMask = _distortMask;
  os_unfair_lock_unlock(&_lock);
  const float *parametersPtr = parameters;

  id<MTLRenderPipelineState> pipeline = [self pipelineForPreset:_activePreset
                                                    pixelFormat:target.pixelFormat
                                                          error:nil];
  if (pipeline == nil) pipeline = [self pipelineForPreset:nil pixelFormat:target.pixelFormat error:nil];

  BOOL linear = self.smooth;
  if (_presetFilter == LibretroShaderFilterNearest) {
    linear = NO;
  } else if (_presetFilter == LibretroShaderFilterLinear) {
    linear = YES;
  }
  id<MTLSamplerState> smp = linear ? _linear : _nearest;

  const double outputWidth = (double)target.width;
  const double outputHeight = (double)target.height;
  const unsigned rotation = self.rotation % 4;
  const BOOL quarterTurn = (rotation % 2) == 1;
  const double textureWidth = (double)MAX(texture.width, (NSUInteger)1);
  const double textureHeight = (double)MAX(texture.height, (NSUInteger)1);
  const double frameWidth = fmin((double)width, textureWidth);
  const double frameHeight = fmin((double)height, textureHeight);
  double coreAspect = (double)self.aspectRatio;
  if (!(coreAspect > 0.0) || isinf(coreAspect)) coreAspect = frameWidth / frameHeight;

  NSMutableArray<NSValue *> *mappings = [NSMutableArray arrayWithCapacity:screens.count];
  [_runtime encodeRenderPassToTexture:target
                           loadAction:MTLLoadActionClear
                           clearColor:MTLClearColorMake(0, 0, 0, 1)
                      isFinalDrawable:isFinalDrawable
                                draws:^(LibretroMetalRenderEncoder *enc) {
                                  [enc setRenderPipelineState:pipeline];
                                  for (LibretroPresenterScreen *screen in screens) {
                                    LibretroScreenMapping mapping;
                                    memset(&mapping, 0, sizeof(mapping));
                                    mapping.rotation = rotation;
                                    const LibretroRect source = LibretroRectIntersection(screen.source, LibretroRectUnit);
                                    mapping.source = source;
                                    const LibretroRect container = screen.container;
                                    LibretroRect output = LibretroRectMake(0.0, 0.0, 0.0, 0.0);
                                    if (RectIsUsable(source) && RectIsUsable(container)) {
                                      const LibretroRect containerPixels =
                                          LibretroRectMake(container.x * outputWidth, container.y * outputHeight,
                                                           container.w * outputWidth, container.h * outputHeight);
                                      output = LibretroFitScreen(containerPixels,
                                                                 LibretroSourceAspect(coreAspect, source, rotation),
                                                                 screen.format);
                                    }
                                    if (!RectIsUsable(output)) {
                                      [mappings addObject:MappingValue(mapping)];
                                      continue;
                                    }
                                    mapping.output = LibretroRectMake(output.x / outputWidth, output.y / outputHeight,
                                                                      output.w / outputWidth, output.h / outputHeight);
                                    [mappings addObject:MappingValue(mapping)];

                                    simd_float4 quad[4];
                                    RotatedQuad(quad, output, outputWidth, outputHeight, rotation);
                                    LibretroShaderUniforms uniforms;
                                    memset(&uniforms, 0, sizeof(uniforms));
                                    SetPartUniforms(&uniforms, source, frameWidth, frameHeight, textureWidth,
                                                    textureHeight, flipped);
                                    const LibretroSize texels = {source.w * frameWidth, source.h * frameHeight};
                                    const LibretroSize sourceSize = LibretroShaderSourceSize(texels, screen.nominalSize);
                                    uniforms.SourceSize = simd_make_float4((float)sourceSize.w, (float)sourceSize.h,
                                                                           (float)(1.0 / sourceSize.w),
                                                                           (float)(1.0 / sourceSize.h));
                                    uniforms.OriginalSize = uniforms.SourceSize;
                                    const double outputAlongX = fmax(quarterTurn ? output.h : output.w, 1.0);
                                    const double outputAlongY = fmax(quarterTurn ? output.w : output.h, 1.0);
                                    uniforms.OutputSize = simd_make_float4((float)outputAlongX, (float)outputAlongY,
                                                                           (float)(1.0 / outputAlongX),
                                                                           (float)(1.0 / outputAlongY));
                                    uniforms.FrameCount = self->_frameCount;
                                    for (NSUInteger idx = 0; idx < LIBRETRO_SHADER_SLOTS; idx++) {
                                      const BOOL flatten = screen.touchScreen && (distortMask & ((uint32_t)1u << idx)) != 0;
                                      uniforms.parameters[idx] = flatten ? 0.0f : parametersPtr[idx];
                                    }
                                    [enc drawQuad:quad
                                         uniforms:&uniforms
                                     uniformBytes:sizeof(uniforms)
                                         texture0:texture
                                         texture1:nil
                                         sampler0:smp
                                      fragBuffer1:nil];
                                  }
                                }];
  return [mappings copy];
}

#pragma mark - GPU time

- (void)recordGPUTimeMs:(double)milliseconds generation:(uint64_t)generation {
  if (!(milliseconds > 0.0) || !isfinite(milliseconds)) return;
  const double prevEma = atomic_load(&_emaGpuMs);
  const double nextEma = (prevEma > 0.0) ? (prevEma * 0.85 + milliseconds * 0.15) : milliseconds;
  atomic_store(&_emaGpuMs, nextEma);
  os_unfair_lock_lock(&_lock);
  if (generation == _gpuGeneration) {
    _gpuSamples[_gpuSampleNext] = milliseconds;
    _gpuSampleNext = (_gpuSampleNext + 1) % LIBRETRO_GPU_SAMPLES;
    if (_gpuSampleCount < LIBRETRO_GPU_SAMPLES) _gpuSampleCount++;
  }
  os_unfair_lock_unlock(&_lock);
}

- (double)gpuMilliseconds {
  double samples[LIBRETRO_GPU_SAMPLES];
  os_unfair_lock_lock(&_lock);
  const NSUInteger count = _gpuSampleCount;
  memcpy(samples, _gpuSamples, count * sizeof(double));
  os_unfair_lock_unlock(&_lock);
  return MedianOf(samples, count);
}

- (void)recordDvfsReferenceMs:(double)milliseconds configKey:(uint64_t)configKey generation:(uint64_t)generation {
  if (!(milliseconds > 0.0) || !isfinite(milliseconds)) return;
  [_gpuDvfsEstimator recordReferencePassMs:milliseconds configKey:configKey];
  os_unfair_lock_lock(&_lock);
  if (generation == _gpuGeneration) {
    if (!_dvfsRefHasConfig || _dvfsRefGeneration != generation || _dvfsRefConfigKey != configKey) {
      _dvfsRefCount = 0;
      _dvfsRefNext = 0;
      _dvfsRefGeneration = generation;
      _dvfsRefConfigKey = configKey;
      _dvfsRefHasConfig = YES;
    }
    _dvfsRefSamples[_dvfsRefNext] = milliseconds;
    _dvfsRefNext = (_dvfsRefNext + 1) % LIBRETRO_GPU_SAMPLES;
    if (_dvfsRefCount < LIBRETRO_GPU_SAMPLES) _dvfsRefCount++;
  }
  os_unfair_lock_unlock(&_lock);
}

- (double)gpuEffectiveMaxClockMilliseconds {
  double rawSamples[LIBRETRO_GPU_SAMPLES];
  double refSamples[LIBRETRO_GPU_SAMPLES];
  os_unfair_lock_lock(&_lock);
  const NSUInteger rawCount = _gpuSampleCount;
  memcpy(rawSamples, _gpuSamples, rawCount * sizeof(double));
  const NSUInteger refCount = (_dvfsRefHasConfig && _dvfsRefGeneration == _gpuGeneration) ? _dvfsRefCount : 0u;
  if (refCount > 0u) {
    memcpy(refSamples, _dvfsRefSamples, refCount * sizeof(double));
  }
  os_unfair_lock_unlock(&_lock);
  const double rawGpuMs = MedianOf(rawSamples, rawCount);
  if (!(rawGpuMs > 0.0) || !isfinite(rawGpuMs)) return -1.0;
  const double refGpuMs = (refCount > 0u) ? MedianOf(refSamples, refCount) : -1.0;
  return [_gpuDvfsEstimator effectiveGpuMsForRawGpuMs:rawGpuMs referenceMs:refGpuMs];
}

- (double)measureLastFrameGPUTime:(NSUInteger)iterations {
  if (atomic_load(&_shutDown)) return 0.0;
  id<MTLTexture> texture = _lastTexture;
  if (texture == nil || _lastWidth == 0 || _lastHeight == 0 || iterations == 0) return 0.0;
  const NSUInteger count = MIN(iterations, (NSUInteger)LIBRETRO_GPU_SAMPLES);

  os_unfair_lock_lock(&_lock);
  const CGSize size = _screensSize;
  const uint64_t generation = _gpuGeneration;
  const LibretroVideoSettings settings = _videoSettings;
  const float edrHeadroom = _currentEDRHeadroom;
  os_unfair_lock_unlock(&_lock);

  NSUInteger targetWidth = _lastDrawableWidth;
  NSUInteger targetHeight = _lastDrawableHeight;
  if (size.width >= 1.0 && size.height >= 1.0) {
    targetWidth = (NSUInteger)llround((double)size.width);
    targetHeight = (NSUInteger)llround((double)size.height);
  }
  if (targetWidth == 0 || targetHeight == 0) return 0.0;
  targetWidth = MIN(targetWidth, (NSUInteger)LIBRETRO_MAX_TEXTURE_SIZE);
  targetHeight = MIN(targetHeight, (NSUInteger)LIBRETRO_MAX_TEXTURE_SIZE);

  const MTLPixelFormat targetFmt = self.hdrActive ? MTLPixelFormatRGBA16Float : MTLPixelFormatBGRA8Unorm;
  MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:targetFmt
                                                                                        width:targetWidth
                                                                                       height:targetHeight
                                                                                    mipmapped:NO];
  descriptor.usage = MTLTextureUsageRenderTarget;
  descriptor.storageMode = MTLStorageModePrivate;
  id<MTLTexture> target = [_device newTextureWithDescriptor:descriptor];
  if (target == nil) return 0.0;
  [_runtime trackAllocation:target];
  NSArray<LibretroPresenterScreen *> *screens =
      [self screensForWidth:targetWidth height:targetHeight generation:NULL];

  double samples[LIBRETRO_GPU_SAMPLES];
  NSUInteger measured = 0;
  for (NSUInteger iteration = 0; iteration < count; iteration++) {
    @autoreleasepool {
      [_runtime beginFrameSlot:_slotCounter++];
      if (![_runtime ensureFrameCommandBuffer]) break;
      NSMutableArray *retained = [NSMutableArray array];
      [self encodeFrameIntoTarget:target
                          screens:screens
                          texture:texture
                            width:_lastWidth
                           height:_lastHeight
                          flipped:_lastFlipped
                         settings:settings
                      edrHeadroom:edrHeadroom
                         retained:retained];
      double gpuMs = 0.0;
      if ([_runtime commitSyncWithGpuMs:&gpuMs] && gpuMs > 0.0 && isfinite(gpuMs)) {
        samples[measured++] = gpuMs;
      }
      (void)retained;
    }
  }
  [_runtime retireAllocation:target];
  if (measured == 0) return 0.0;
  os_unfair_lock_lock(&_lock);
  if (generation == _gpuGeneration) {
    for (NSUInteger index = 0; index < measured; index++) {
      _gpuSamples[_gpuSampleNext] = samples[index];
      _gpuSampleNext = (_gpuSampleNext + 1) % LIBRETRO_GPU_SAMPLES;
      if (_gpuSampleCount < LIBRETRO_GPU_SAMPLES) _gpuSampleCount++;
    }
  }
  os_unfair_lock_unlock(&_lock);
  return MedianOf(samples, measured);
}

@end
