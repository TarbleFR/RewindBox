#import "LibretroMetalPresenter.h"

#import <rewind_translation/RewindTranslation.h>
#import "LibretroMetalFXPolicy.h"
#import "LibretroShaderLibrary.h"

#import <neo_shader_kit/NeoSlangRenderer.h>

// MetalFX classes are looked up by name at run time: a GPU or an SDK without
// them (Simulator, CI) simply reports the upscaler unsupported.
#if __has_include(<MetalFX/MetalFX.h>)
#import <MetalFX/MetalFX.h>
#define LIBRETRO_HAS_METALFX 1
#else
#define LIBRETRO_HAS_METALFX 0
#endif

#include <mach/mach_time.h>
#include <math.h>
#include <os/lock.h>
#include <simd/simd.h>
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
/// Largest 2D texture of the Apple GPUs NeoStation runs on.
#define LIBRETRO_MAX_TEXTURE_SIZE 16384
/// Buffers handed in turn to a core for its next RGB565 frame
/// (GET_CURRENT_SOFTWARE_FRAMEBUFFER).
#define LIBRETRO_FRAME_BUFFERS 2
/// Screens that can each have a MetalFX scaler (DS and 3DS use two).
#define LIBRETRO_METALFX_SCREENS 4
/// Consecutive frames asking a screen for the same sizes before its scaler is
/// built: a rotation animates through several drawable sizes.
#define LIBRETRO_METALFX_STABLE_FRAMES 2

/// Diagnostics only (session log); never shown to the user.
static NSString *const kLibretroPresenterErrorDomain = @"LibretroMetalPresenter";

typedef NS_ENUM(NSInteger, LibretroPresenterErrorCode) {
  LibretroPresenterErrorCompilation = 1,
  LibretroPresenterErrorMissingFunction = 2,
  LibretroPresenterErrorPipeline = 3,
};

static inline uint8_t Expand5(uint32_t value) { return (uint8_t)((value << 3) | (value >> 2)); }
static inline uint8_t Expand6(uint32_t value) { return (uint8_t)((value << 2) | (value >> 4)); }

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

/// Render pass on `target` cleared to black once (screens are drawn over it).
static MTLRenderPassDescriptor *ClearingPass(id<MTLTexture> target) {
  MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
  pass.colorAttachments[0].texture = target;
  pass.colorAttachments[0].loadAction = MTLLoadActionClear;
  pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
  pass.colorAttachments[0].storeAction = MTLStoreActionStore;
  return pass;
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
/// shared MSL prelude (NEO_SAMPLE): origin, extent and clamp limits half a
/// texel inside, `flipped` for bottom-left origin frames.
static void SetPartUniforms(LibretroShaderUniforms *uniforms, LibretroRect source, double frameWidth,
                            double frameHeight, double textureWidth, double textureHeight, BOOL flipped) {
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
  uniforms->uvOrigin = simd_make_float2((float)partU, (float)partV);
  uniforms->uvExtent = simd_make_float2((float)partWidth, (float)partHeight);
  uniforms->uvMin = simd_make_float2((float)minU, (float)minV);
  uniforms->uvMax = simd_make_float2((float)maxU, (float)maxV);
  uniforms->flipped = flipped ? 1u : 0u;
}

/// Triangle strip of a destination rectangle (pixels of a width x height
/// target), its corners showing picture corners turned by `rotation`
/// quarter turns counter-clockwise (as encodeScreens draws them).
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

#pragma mark - MetalFX spatial upscaling

/// The MetalFX spatial descriptor class when this GPU supports it.
static Class LibretroMetalFXDescriptorClass(id<MTLDevice> device) {
#if LIBRETRO_HAS_METALFX
  if (device == nil) return Nil;
  if (@available(iOS 16.0, macOS 13.0, *)) {
    Class descriptor = NSClassFromString(@"MTLFXSpatialScalerDescriptor");
    if (descriptor != Nil && [descriptor respondsToSelector:@selector(supportsDevice:)] &&
        [descriptor supportsDevice:device]) {
      return descriptor;
    }
  }
#endif
  return Nil;
}

/// One screen's scaler with its two private textures, built together off the
/// emulation thread and never changed afterwards (the scaler's per-frame
/// properties aside, set on the emulation thread). A command buffer that
/// encodes it keeps it until the GPU has finished with it.
@interface LibretroMetalFXScreen : NSObject
@property(nonatomic, strong) id scaler;  // id<MTLFXSpatialScaler>
@property(nonatomic, strong) id<MTLTexture> input;
@property(nonatomic, strong) id<MTLTexture> output;
@property(nonatomic, assign) LibretroMetalFXSize inputSize;
@property(nonatomic, assign) LibretroMetalFXSize outputSize;
@end

@implementation LibretroMetalFXScreen
@end

/// Scaler and textures enlarging `input` to `output`; nil with a METALFX_*
/// code in `failure`.
static LibretroMetalFXScreen *LibretroMetalFXBuildScreen(id<MTLDevice> device, Class descriptorClass,
                                                         LibretroMetalFXSize input, LibretroMetalFXSize output,
                                                         NSString **failure) {
#if LIBRETRO_HAS_METALFX
  if (@available(iOS 16.0, macOS 13.0, *)) {
    if (descriptorClass == Nil) {
      *failure = @"METALFX_UNSUPPORTED";
      return nil;
    }
    MTLFXSpatialScalerDescriptor *descriptor = [descriptorClass new];
    descriptor.colorTextureFormat = MTLPixelFormatBGRA8Unorm;
    descriptor.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
    descriptor.inputWidth = input.width;
    descriptor.inputHeight = input.height;
    descriptor.outputWidth = output.width;
    descriptor.outputHeight = output.height;
    // Gamma-encoded 8-bit pictures, like the drawable.
    descriptor.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
    id<MTLFXSpatialScaler> scaler = [descriptor newSpatialScalerWithDevice:device];
    if (scaler == nil) {
      *failure = @"METALFX_CREATE";
      return nil;
    }
    MTLTextureDescriptor *inputDescriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                             width:input.width
                                                                                            height:input.height
                                                                                         mipmapped:NO];
    inputDescriptor.usage = scaler.colorTextureUsage | MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    inputDescriptor.storageMode = MTLStorageModePrivate;
    MTLTextureDescriptor *outputDescriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                              width:output.width
                                                                                             height:output.height
                                                                                          mipmapped:NO];
    outputDescriptor.usage = scaler.outputTextureUsage | MTLTextureUsageShaderRead;
    outputDescriptor.storageMode = MTLStorageModePrivate;
    id<MTLTexture> inputTexture = [device newTextureWithDescriptor:inputDescriptor];
    id<MTLTexture> outputTexture = [device newTextureWithDescriptor:outputDescriptor];
    if (inputTexture == nil || outputTexture == nil) {
      *failure = @"METALFX_MEMORY";
      return nil;
    }
    inputTexture.label = @"Libretro MetalFX input";
    outputTexture.label = @"Libretro MetalFX output";
    LibretroMetalFXScreen *screen = [LibretroMetalFXScreen new];
    screen.scaler = scaler;
    screen.input = inputTexture;
    screen.output = outputTexture;
    screen.inputSize = input;
    screen.outputSize = output;
    return screen;
  }
#endif
  *failure = @"METALFX_UNSUPPORTED";
  return nil;
}

/// The MetalFX scalers of the presenter's screens. Each frame the emulation
/// thread asks for the screen states it needs; a missing one is built on a
/// serial queue once the same sizes were asked for
/// LIBRETRO_METALFX_STABLE_FRAMES frames in a row, so no frame waits for a
/// scaler (its screen shows the standard picture meanwhile). Sizes that
/// failed to build are not tried again until they change.
@interface LibretroMetalFXUpscaler : NSObject
- (instancetype)initWithDevice:(id<MTLDevice>)device descriptorClass:(Class)descriptorClass;
/// Read on the build queue: atomic.
@property(atomic, copy, nullable) void (^diagnosticHandler)(NSString *event);
/// Emulation thread. The state enlarging `content` texels to `output`
/// pixels for screen `index`; nil with a METALFX_* code while it is built,
/// could not be built or does not apply. `synchronous` builds it at once
/// (game paused).
- (nullable LibretroMetalFXScreen *)screenAtIndex:(NSUInteger)index
                                          content:(LibretroMetalFXSize)content
                                           output:(LibretroMetalFXSize)output
                                      synchronous:(BOOL)synchronous
                                          failure:(NSString *_Nullable *_Nonnull)failure;
/// Emulation thread: encodes `screen`'s scaler reading `content` texels of
/// its input texture; returns its output texture.
- (nullable id<MTLTexture>)encodeScreen:(LibretroMetalFXScreen *)screen
                                content:(LibretroMetalFXSize)content
                                 buffer:(id<MTLCommandBuffer>)buffer;
/// Releases the states of screens from `count` on.
- (void)keepScreens:(NSUInteger)count;
/// Releases every state; builds in flight are discarded.
- (void)reset;
@property(atomic, readonly) NSUInteger textureBytes;
@end

@implementation LibretroMetalFXUpscaler {
  id<MTLDevice> _device;
  Class _descriptorClass;
  dispatch_queue_t _queue;
  os_unfair_lock _lock;
  // Under _lock.
  LibretroMetalFXScreen *_built[LIBRETRO_METALFX_SCREENS];
  BOOL _building[LIBRETRO_METALFX_SCREENS];
  LibretroMetalFXSize _failedInput[LIBRETRO_METALFX_SCREENS];
  LibretroMetalFXSize _failedOutput[LIBRETRO_METALFX_SCREENS];
  NSString *_failedCode[LIBRETRO_METALFX_SCREENS];
  uint64_t _generation;
  NSUInteger _bytes;
  // Emulation thread: the sizes asked last and for how many frames in a row.
  LibretroMetalFXSize _askedInput[LIBRETRO_METALFX_SCREENS];
  LibretroMetalFXSize _askedOutput[LIBRETRO_METALFX_SCREENS];
  NSUInteger _askedFrames[LIBRETRO_METALFX_SCREENS];
}

- (instancetype)initWithDevice:(id<MTLDevice>)device descriptorClass:(Class)descriptorClass {
  self = [super init];
  if (self == nil) return nil;
  _device = device;
  _descriptorClass = descriptorClass;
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

/// Under _lock.
- (void)recountLocked {
  NSUInteger bytes = 0;
  for (NSUInteger index = 0; index < LIBRETRO_METALFX_SCREENS; index++) {
    LibretroMetalFXScreen *screen = _built[index];
    if (screen == nil) continue;
    bytes += (screen.inputSize.width * screen.inputSize.height + screen.outputSize.width * screen.outputSize.height) * 4;
  }
  _bytes = bytes;
}

- (nullable LibretroMetalFXScreen *)screenAtIndex:(NSUInteger)index
                                          content:(LibretroMetalFXSize)content
                                           output:(LibretroMetalFXSize)output
                                      synchronous:(BOOL)synchronous
                                          failure:(NSString *_Nullable *_Nonnull)failure {
  *failure = nil;
  if (index >= LIBRETRO_METALFX_SCREENS) {
    *failure = @"METALFX_SCREENS";
    return nil;
  }
  os_unfair_lock_lock(&_lock);
  LibretroMetalFXScreen *current = _built[index];
  const BOOL building = _building[index];
  const uint64_t generation = _generation;
  const LibretroMetalFXSize failedInput = _failedInput[index];
  const LibretroMetalFXSize failedOutput = _failedOutput[index];
  NSString *failedCode = _failedCode[index];
  os_unfair_lock_unlock(&_lock);

  const LibretroMetalFXSize none = LibretroMetalFXSizeMake(0, 0);
  const LibretroMetalFXSize allocation =
      LibretroMetalFXInputAllocation(content, current != nil ? current.inputSize : none, output);
  if (LibretroMetalFXSizeIsEmpty(allocation)) {
    *failure = @"METALFX_RATIO";
    return nil;
  }
  if (current != nil && LibretroMetalFXSizeEqual(current.inputSize, allocation) &&
      LibretroMetalFXSizeEqual(current.outputSize, output)) {
    return current;
  }
  if (failedCode != nil && LibretroMetalFXSizeEqual(failedInput, allocation) &&
      LibretroMetalFXSizeEqual(failedOutput, output)) {
    *failure = failedCode;
    return nil;
  }
  if (LibretroMetalFXSizeEqual(_askedInput[index], allocation) && LibretroMetalFXSizeEqual(_askedOutput[index], output)) {
    _askedFrames[index]++;
  } else {
    _askedInput[index] = allocation;
    _askedOutput[index] = output;
    _askedFrames[index] = 1;
  }
  if (synchronous) {
    NSString *code = nil;
    LibretroMetalFXScreen *screen = [self buildScreenAtIndex:index
                                                       input:allocation
                                                      output:output
                                                  generation:generation
                                                asynchronous:NO
                                                     failure:&code];
    if (screen == nil) *failure = code ?: @"METALFX_CREATE";
    return screen;
  }
  if (!building && _askedFrames[index] >= LIBRETRO_METALFX_STABLE_FRAMES) {
    os_unfair_lock_lock(&_lock);
    const BOOL start = !_building[index] && generation == _generation;
    if (start) _building[index] = YES;
    os_unfair_lock_unlock(&_lock);
    if (start) {
      __weak LibretroMetalFXUpscaler *weakSelf = self;
      dispatch_async(_queue, ^{
        NSString *code = nil;
        [weakSelf buildScreenAtIndex:index
                               input:allocation
                              output:output
                          generation:generation
                        asynchronous:YES
                             failure:&code];
      });
    }
  }
  *failure = @"METALFX_PENDING";
  return nil;
}

/// Builds and installs a screen state unless reset meanwhile.
- (nullable LibretroMetalFXScreen *)buildScreenAtIndex:(NSUInteger)index
                                                 input:(LibretroMetalFXSize)input
                                                output:(LibretroMetalFXSize)output
                                            generation:(uint64_t)generation
                                          asynchronous:(BOOL)asynchronous
                                               failure:(NSString *_Nullable *_Nonnull)failure {
  const CFTimeInterval start = CACurrentMediaTime();
  NSString *code = nil;
  LibretroMetalFXScreen *screen = LibretroMetalFXBuildScreen(_device, _descriptorClass, input, output, &code);
  const double milliseconds = (CACurrentMediaTime() - start) * 1000.0;
  BOOL installed = NO;
  NSUInteger bytes = 0;
  os_unfair_lock_lock(&_lock);
  if (asynchronous) _building[index] = NO;
  const BOOL discarded = generation != _generation;
  if (!discarded) {
    if (screen != nil) {
      _built[index] = screen;
      _failedCode[index] = nil;
      installed = YES;
    } else {
      _failedInput[index] = input;
      _failedOutput[index] = output;
      _failedCode[index] = code;
    }
    [self recountLocked];
    bytes = _bytes;
  }
  os_unfair_lock_unlock(&_lock);
  void (^diagnostic)(NSString *) = self.diagnosticHandler;
  if (diagnostic != nil) {
    diagnostic([NSString stringWithFormat:@"[rb-metalfx] screen=%lu in=%lux%lu out=%lux%lu %@ create_ms=%.1f "
                                          @"texture_bytes=%lu%@",
                                          (unsigned long)index, (unsigned long)input.width,
                                          (unsigned long)input.height, (unsigned long)output.width,
                                          (unsigned long)output.height,
                                          screen != nil ? @"built" : [@"failed " stringByAppendingString:code ?: @""],
                                          milliseconds, (unsigned long)bytes, discarded ? @" discarded" : @""]);
  }
  *failure = code;
  return installed ? screen : nil;
}

- (nullable id<MTLTexture>)encodeScreen:(LibretroMetalFXScreen *)screen
                                content:(LibretroMetalFXSize)content
                                 buffer:(id<MTLCommandBuffer>)buffer {
#if LIBRETRO_HAS_METALFX
  if (@available(iOS 16.0, macOS 13.0, *)) {
    id<MTLFXSpatialScaler> scaler = screen.scaler;
    scaler.colorTexture = screen.input;
    scaler.inputContentWidth = MIN(content.width, screen.inputSize.width);
    scaler.inputContentHeight = MIN(content.height, screen.inputSize.height);
    scaler.outputTexture = screen.output;
    [scaler encodeToCommandBuffer:buffer];
    // The scaler is not retained by the command buffer: keep it until done.
    [buffer addCompletedHandler:^(__unused id<MTLCommandBuffer> completed) {
      (void)screen;
    }];
    return screen.output;
  }
#endif
  return nil;
}

- (void)keepScreens:(NSUInteger)count {
  os_unfair_lock_lock(&_lock);
  for (NSUInteger index = count; index < LIBRETRO_METALFX_SCREENS; index++) {
    _built[index] = nil;
    _failedCode[index] = nil;
  }
  [self recountLocked];
  os_unfair_lock_unlock(&_lock);
  for (NSUInteger index = count; index < LIBRETRO_METALFX_SCREENS; index++) _askedFrames[index] = 0;
}

- (void)reset {
  os_unfair_lock_lock(&_lock);
  _generation++;
  for (NSUInteger index = 0; index < LIBRETRO_METALFX_SCREENS; index++) {
    _built[index] = nil;
    _failedCode[index] = nil;
  }
  _bytes = 0;
  os_unfair_lock_unlock(&_lock);
  for (NSUInteger index = 0; index < LIBRETRO_METALFX_SCREENS; index++) _askedFrames[index] = 0;
}

@end

@interface LibretroMetalPresenter ()
@property(atomic, copy, readwrite, nullable) NSString *slangFailureCode;
@property(atomic, readwrite) BOOL metalFXActive;
@property(atomic, copy, readwrite, nullable) NSString *metalFXFailureCode;
@end

/// The preceding selection stays alive until a provisional slang frame has
/// really completed. Metal command buffers also retain the resources they use.
@interface LibretroPresenterShaderState : NSObject
@property(nonatomic, strong) id<MTLRenderPipelineState> pipeline;
@property(nonatomic, assign) LibretroShaderFilter filter;
@property(nonatomic, strong) NeoSlangProgram *program;
@property(nonatomic, assign) CFTimeInterval lastEncode;
@property(nonatomic, copy) NSString *identifier;
@property(nonatomic, copy) NSDictionary *slots;
@property(nonatomic, copy) NSData *values;
@property(nonatomic, copy) NSData *minimums;
@property(nonatomic, copy) NSData *maximums;
@property(nonatomic, assign) uint32_t distortMask;
@property(nonatomic, strong) NSMutableArray<NeoSlangChain *> *chains;
@property(nonatomic, copy) NSDictionary *parameters;
@end

@implementation LibretroPresenterShaderState
@end

@implementation LibretroMetalPresenter {
  CAMetalLayer *_layer;
  id<MTLCommandQueue> _queue;
  id<MTLRenderPipelineState> _passthroughPipeline;
  id<MTLSamplerState> _nearest;
  id<MTLSamplerState> _linear;
  dispatch_semaphore_t _inFlight;
  NSMutableData *_conversion;
  // RGB565 frames go to a B5G6R5Unorm texture as they are (every Apple GPU
  // samples it); without that format they are converted to BGRA8 here.
  BOOL _packed565;
  os_unfair_lock _lock;

  // Upload ring, emulation thread. A slot's group counts the command
  // buffers still reading its texture; the slot waits for them before it is
  // written again (a frame without drawable leaves no command buffer, so the
  // in-flight semaphore alone does not protect the ring).
  id<MTLTexture> _uploads[LIBRETRO_UPLOAD_SLOTS];
  dispatch_group_t _uploadReaders[LIBRETRO_UPLOAD_SLOTS];
  NSUInteger _uploadIndex;
  BOOL _loggedUnsupportedFormat;
  uint32_t _frameCount;

  // Zero-copy software frames, emulation thread: the memory handed to the
  // core for its next RGB565 frame (softwareFramebufferWithWidth), the
  // buffers in turn. A buffer's group counts the command buffers still
  // copying it into an upload texture; _frameBufferGiven is the one handed
  // out for the frame being drawn (-1: none), of stride _frameBufferPitch.
  id<MTLBuffer> _frameBuffers[LIBRETRO_FRAME_BUFFERS];
  dispatch_group_t _frameBufferReaders[LIBRETRO_FRAME_BUFFERS];
  NSUInteger _frameBufferNext;
  NSInteger _frameBufferGiven;
  size_t _frameBufferPitch;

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
  NSMutableDictionary<NSString *, id<MTLRenderPipelineState>> *_pipelines;
  id<MTLRenderPipelineState> _presetPipeline;
  LibretroShaderFilter _presetFilter;
  // Active slang program (emulation thread) and the time of its last frame
  // (FrameTimeDelta).
  NeoSlangProgram *_slangProgram;
  CFTimeInterval _slangLastEncode;

  // Under _lock.
  NSArray<LibretroPresenterScreen *> *_screens;
  CGSize _screensSize;
  // Layout of the drawable size before the last change: a drawable taken
  // just before a resize keeps the screens computed for its size.
  NSArray<LibretroPresenterScreen *> *_previousScreens;
  CGSize _previousSize;
  NSArray<NSValue *> *_mappings;
  NSString *_presetIdentifier;
  NSDictionary<NSString *, NSNumber *> *_parameterSlots;
  float _parameterValues[LIBRETRO_SHADER_SLOTS];
  float _parameterMinimum[LIBRETRO_SHADER_SLOTS];
  float _parameterMaximum[LIBRETRO_SHADER_SLOTS];
  uint32_t _distortMask;
  // One chain per screen of the slang program in effect, and the parameter
  // values new chains start with (nil without a slang program).
  NSMutableArray<NeoSlangChain *> *_slangChains;
  NSDictionary<NSString *, NSNumber *> *_slangParameters;
  // Under _lock. Completion is taken by the first encoded frame; the
  // preceding state is retained until that buffer is known to have completed.
  void (^_slangActivationCompletion)(BOOL, NSString *);
  LibretroPresenterShaderState *_slangPreviousState;
  double _gpuSamples[LIBRETRO_GPU_SAMPLES];
  NSUInteger _gpuSampleCount;
  NSUInteger _gpuSampleNext;
  uint64_t _gpuGeneration;

  // Immutable after init.
  NSArray<LibretroPresenterScreen *> *_defaultScreens;
  // MetalFX: the upscaler exists only when the GPU supports it (immutable
  // after init); the rest is emulation-thread state.
  LibretroMetalFXUpscaler *_metalFX;
  // Its screens may hold textures (released once it is no longer wanted).
  BOOL _metalFXHeld;
  BOOL _metalFXDrewLastFrame;
  // measureMetalFXGPUTime: 1 forces MetalFX, -1 the standard picture.
  NSInteger _metalFXOverride;
  // measureMetalFXGPUTime: missing scalers are built at once.
  BOOL _metalFXSynchronous;
}

- (nullable instancetype)initWithLayer:(CAMetalLayer *)layer {
  self = [super init];
  if (self == nil) return nil;
  _device = MTLCreateSystemDefaultDevice();
  if (_device == nil) return nil;
  _lock = OS_UNFAIR_LOCK_INIT;
  _layer = layer;
  layer.device = _device;
  layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
  layer.framebufferOnly = YES;
  layer.maximumDrawableCount = 3;
  _queue = [_device newCommandQueue];
  if (_queue == nil) return nil;
  NSError *error = nil;
  _passthroughPipeline = [self compilePipelineForPreset:nil error:&error];
  if (_passthroughPipeline == nil) {
    NSLog(@"[Libretro] Metal pass-through pipeline failed: %@", error);
    return nil;
  }
  MTLSamplerDescriptor *sampler = [MTLSamplerDescriptor new];
  sampler.sAddressMode = MTLSamplerAddressModeClampToEdge;
  sampler.tAddressMode = MTLSamplerAddressModeClampToEdge;
  sampler.minFilter = MTLSamplerMinMagFilterNearest;
  sampler.magFilter = MTLSamplerMinMagFilterNearest;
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
  _pipelines = [NSMutableDictionary dictionary];
  _presetFilter = LibretroShaderFilterFollowSmoothing;
  _parameterSlots = @{};
  _screens = @[];
  _previousScreens = @[];
  _mappings = @[];
  _defaultScreens = @[ [LibretroPresenterScreen screenWithSource:LibretroRectUnit
                                                         container:LibretroRectUnit
                                                            format:LibretroScreenFormatOriginal
                                                       touchScreen:NO] ];
  Class metalFXDescriptor = LibretroMetalFXDescriptorClass(_device);
  _metalFXSupported = metalFXDescriptor != Nil;
  if (_metalFXSupported) _metalFX = [[LibretroMetalFXUpscaler alloc] initWithDevice:_device
                                                                     descriptorClass:metalFXDescriptor];
  return self;
}

#pragma mark - Pipelines

/// Prelude + preset fragment (pass-through when `preset` is nil), compiled
/// for the drawable's BGRA8 format.
- (nullable id<MTLRenderPipelineState>)compilePipelineForPreset:(nullable LibretroShaderPreset *)preset
                                                          error:(NSError *_Nullable *_Nullable)error {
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
  descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
  NSError *pipelineError = nil;
  id<MTLRenderPipelineState> pipeline = [_device newRenderPipelineStateWithDescriptor:descriptor
                                                                                error:&pipelineError];
  if (pipeline == nil && error != NULL) {
    *error = pipelineError != nil ? pipelineError
                                  : [NSError errorWithDomain:kLibretroPresenterErrorDomain
                                                        code:LibretroPresenterErrorPipeline
                                                    userInfo:nil];
  }
  return pipeline;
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
  id<MTLRenderPipelineState> pipeline = identifier != nil ? _pipelines[identifier] : nil;
  if (pipeline == nil) {
    NSError *compileError = nil;
    pipeline = [self compilePipelineForPreset:preset error:&compileError];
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
    if (identifier != nil) _pipelines[identifier] = pipeline;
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
  _presetPipeline = pipeline;
  _presetFilter = preset.filter;
  _slangProgram = nil;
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
    // Frames of the previous preset still in flight are not counted.
    _gpuGeneration++;
    _gpuSampleCount = 0;
    _gpuSampleNext = 0;
  }
  os_unfair_lock_unlock(&_lock);
  return YES;
}

/// Standard picture: pass-through pipeline, smoothing toggle.
- (void)deactivatePreset {
  [self cancelSlangActivation];
  _presetPipeline = nil;
  _presetFilter = LibretroShaderFilterFollowSmoothing;
  _slangProgram = nil;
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
    // Slang: every screen's chain, and the value new chains start with.
    NSMutableDictionary<NSString *, NSNumber *> *values = [_slangParameters mutableCopy] ?: [NSMutableDictionary dictionary];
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
  // A callback already attached to a buffer must also be superseded, even
  // when the next choice happens to have the same identifier.
  _gpuGeneration++;
  os_unfair_lock_unlock(&_lock);
  if (completion != nil) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, @"SHADER_SUPERSEDED"); });
}

- (void)invalidatePendingSlangActivation {
  os_unfair_lock_lock(&_lock);
  void (^completion)(BOOL, NSString *) = _slangActivationCompletion;
  _slangActivationCompletion = nil;
  // The first frame may have finished on the GPU while its main-queue
  // callback is still waiting. Keep the preceding state until the emulation
  // thread rolls back; merely discarding the callback would accept its image
  // implicitly if the next shader then failed to compile.
  if (_slangPreviousState != nil || completion != nil) _gpuGeneration++;
  os_unfair_lock_unlock(&_lock);
  if (completion != nil) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, @"SHADER_SUPERSEDED"); });
}

- (LibretroPresenterShaderState *)currentShaderState {
  LibretroPresenterShaderState *state = [LibretroPresenterShaderState new];
  state.pipeline = _presetPipeline;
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
    _presetPipeline = state.pipeline;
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
  // If the last attempt is still provisional, a second attempt starts from
  // the last accepted selection, not from the unvalidated candidate.
  [self rollbackLastSlangActivation];
  [self cancelSlangActivation];
  LibretroPresenterShaderState *previous = completion != nil ? [self currentShaderState] : nil;
  _presetPipeline = nil;
  _presetFilter = LibretroShaderFilterFollowSmoothing;
  _slangProgram = program;
  _slangLastEncode = 0;
  self.slangFailureCode = nil;
  NSString *name = [identifier copy] ?: program.presetPath;
  os_unfair_lock_lock(&_lock);
  _presetIdentifier = name;
  _parameterSlots = @{};
  memset(_parameterValues, 0, sizeof(_parameterValues));
  memset(_parameterMinimum, 0, sizeof(_parameterMinimum));
  memset(_parameterMaximum, 0, sizeof(_parameterMaximum));
  _distortMask = 0;
  // Chains are created for the screens at the next draw.
  _slangChains = [NSMutableArray array];
  _slangParameters = [parameters isKindOfClass:NSDictionary.class] ? [parameters copy] : @{};
  _slangActivationCompletion = [completion copy];
  _slangPreviousState = previous;
  _gpuGeneration++;
  _gpuSampleCount = 0;
  _gpuSampleNext = 0;
  os_unfair_lock_unlock(&_lock);
}

/// Attach the provisional choice to the same command buffer that draws it,
/// including the core-image copy, shader passes and final screen copy.
- (void)observeSlangActivationOnBuffer:(id<MTLCommandBuffer>)buffer generation:(uint64_t)generation {
  os_unfair_lock_lock(&_lock);
  void (^completion)(BOOL, NSString *) = _slangActivationCompletion;
  _slangActivationCompletion = nil;
  os_unfair_lock_unlock(&_lock);
  if (completion == nil) return;
  NSString *encodingFailure = self.slangFailureCode;
  __weak LibretroMetalPresenter *weakSelf = self;
  [buffer addCompletedHandler:^(id<MTLCommandBuffer> completed) {
    NSString *failure = encodingFailure;
    if (completed.status != MTLCommandBufferStatusCompleted) {
      failure = @"SHADER_GPU_FAILED";
      NSLog(@"[Libretro] slang activation Metal status %lu: %@", (unsigned long)completed.status, completed.error);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      LibretroMetalPresenter *owner = weakSelf;
      BOOL current = NO;
      if (owner != nil) {
        os_unfair_lock_lock(&owner->_lock);
        current = generation == owner->_gpuGeneration;
        if (current && failure == nil) owner->_slangPreviousState = nil;
        os_unfair_lock_unlock(&owner->_lock);
      }
      if (!current) completion(NO, @"SHADER_SUPERSEDED");
      else {
        // A later frame may already have reported a size/allocation error;
        // a delayed successful callback must not clear that diagnostic.
        if (failure != nil) owner.slangFailureCode = failure;
        completion(failure == nil, failure);
      }
    });
  }];
}

- (NSUInteger)slangTextureBytes {
  os_unfair_lock_lock(&_lock);
  NSArray<NeoSlangChain *> *chains = [_slangChains copy];
  os_unfair_lock_unlock(&_lock);
  NSUInteger bytes = 0;
  for (NeoSlangChain *chain in chains) bytes += chain.textureBytes;
  return bytes;
}

/// Emulation thread: exactly one chain per screen (new ones start with the
/// parameter values in effect); nil without a slang program.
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

// The stored size and screens change under the lock BEFORE the layer gets
// the new drawable size (never inside the lock: nextDrawable may block in
// Core Animation). A drawable of the new size therefore always finds its
// screens, and a drawable taken just before the change finds the previous
// layout through _previousSize.

- (void)setDrawableSize:(CGSize)size {
  if (!(size.width >= 1.0) || !(size.height >= 1.0)) return;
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
  // Presets (including provisional slang) may depend on exact input texels.
  if (_presetPipeline != nil || _slangProgram != nil) return 0;
  os_unfair_lock_lock(&_lock);
  const CGSize size = _screensSize;
  NSArray<LibretroPresenterScreen *> *screens = _screens;
  os_unfair_lock_unlock(&_lock);
  if (!isfinite(size.width) || !isfinite(size.height) ||
      size.width < 1.0 || size.height < 1.0 || screens.count == 0) return 0;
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
    // A cropped source needs at least as many texels as its actual destination
    // along both axes. Preserve extra supersampling headroom; include a pixel
    // for the presenter's rounding. The same layout covers an external TV.
    const double outputX = quarterTurn ? output.h : output.w;
    const double outputY = quarterTurn ? output.w : output.h;
    const double need = fmax((outputX + 1.0) / (400.0 * source.w),
                             (outputY + 1.0) / (480.0 * source.h));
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

/// Screens laid out for a target of width x height pixels (the default
/// full screen when none is set), and the GPU sample generation.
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

/// Next upload texture of `pixelFormat` holding at least width x height,
/// once no command buffer reads it any more; -1 when unavailable.
- (NSInteger)uploadSlotForFormat:(MTLPixelFormat)pixelFormat width:(unsigned)width height:(unsigned)height {
  const NSInteger formatIndex = UploadFormatIndex(pixelFormat);
  if (formatIndex < 0 || width > LIBRETRO_MAX_TEXTURE_SIZE || height > LIBRETRO_MAX_TEXTURE_SIZE) return -1;
  const NSInteger slot = formatIndex * LIBRETRO_FRAMES_IN_FLIGHT + (NSInteger)_uploadIndex;
  _uploadIndex = (_uploadIndex + 1) % LIBRETRO_FRAMES_IN_FLIGHT;
  dispatch_group_wait(_uploadReaders[slot], DISPATCH_TIME_FOREVER);
  id<MTLTexture> texture = _uploads[slot];
  if (texture == nil || texture.width < width || texture.height < height) {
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
  if (format != RETRO_PIXEL_FORMAT_RGB565 || !_packed565 || pitch == NULL || width == 0 || height == 0 ||
      width > LIBRETRO_MAX_TEXTURE_SIZE || height > LIBRETRO_MAX_TEXTURE_SIZE) return NULL;
  const size_t rowBytes = ((size_t)width * 2u + 63u) & ~(size_t)63u;
  const size_t length = rowBytes * height;
  const NSUInteger index = _frameBufferNext;
  _frameBufferNext = (index + 1) % LIBRETRO_FRAME_BUFFERS;
  // The GPU has copied what this buffer held (two frames ago) before the
  // core writes it again.
  dispatch_group_wait(_frameBufferReaders[index], DISPATCH_TIME_FOREVER);
  id<MTLBuffer> buffer = _frameBuffers[index];
  if (buffer == nil || buffer.length < length) {
    _frameBuffers[index] = nil;
    buffer = [_device newBufferWithLength:length options:MTLResourceStorageModeShared];
    if (buffer == nil) return NULL;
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
  // The memory handed out for this frame (softwareFramebufferWithWidth), if
  // the core drew the frame there.
  const NSInteger given = _frameBufferGiven;
  _frameBufferGiven = -1;
  if (data == NULL || width == 0 || height == 0) return;
  // A software core may output a filtered NES frame (e.g. 602x224), which
  // is legal. Validate its actual stride, not an assumed 256x240 preset,
  // before uploading rows to Metal. Never read past the core's frame.
  const size_t bytesPerPixel = format == RETRO_PIXEL_FORMAT_XRGB8888 ? 4u :
      (format == RETRO_PIXEL_FORMAT_RGB565 || format == RETRO_PIXEL_FORMAT_0RGB1555 ? 2u : 0u);
  if (bytesPerPixel == 0 || width > LIBRETRO_MAX_TEXTURE_SIZE || height > LIBRETRO_MAX_TEXTURE_SIZE ||
      width > SIZE_MAX / bytesPerPixel || pitch < (size_t)width * bytesPerPixel ||
      height > SIZE_MAX / ((size_t)width * 4u)) return;
  dispatch_semaphore_wait(_inFlight, DISPATCH_TIME_FOREVER);
  MTLRegion region = MTLRegionMake2D(0, 0, width, height);
  // RGB565 (DeSmuME, most 16-bit cores) is copied as it is into a
  // B5G6R5Unorm texture: no conversion on the emulation thread and half the
  // bytes (a DS frame at 10x is 9.8 million pixels). The shaders sample it
  // like the BGRA8 texture; the GPU expands each channel (v / 31, v / 63).
  // A frame drawn into the memory handed out for it is copied into the
  // texture by the GPU, in the command buffer that draws it (zero copy).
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
             completion:nil];
      return;
    }
    // No B5G6R5 texture after all: convert, as without the format.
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
  [self drawTexture:texture width:width height:height flipped:NO uploadSlot:slot completion:nil];
}

- (void)presentTexture:(id<MTLTexture>)texture
                 width:(unsigned)width
                height:(unsigned)height
               flipped:(BOOL)flipped
            completion:(nullable dispatch_block_t)completion {
  dispatch_semaphore_wait(_inFlight, DISPATCH_TIME_FOREVER);
  _frameCount++;
  if (texture != nil && width > 0 && height > 0) {
    [self keepLastFrame:texture width:width height:height flipped:flipped slot:-1 shared:YES];
  }
  [self drawTexture:texture width:width height:height flipped:flipped uploadSlot:-1 completion:completion];
}

- (void)presentPixels:(const void *)pixels
                width:(unsigned)width
               height:(unsigned)height
          bytesPerRow:(size_t)bytesPerRow
          pixelFormat:(MTLPixelFormat)pixelFormat {
  if (pixels == NULL || width == 0 || height == 0) return;
  // B5G6R5Unorm is the software frames' own upload format, never a Vulkan one.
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
  [self drawTexture:texture width:width height:height flipped:NO uploadSlot:slot completion:nil];
}

- (void)presentBuffer:(id<MTLBuffer>)source
                width:(unsigned)width
               height:(unsigned)height
          bytesPerRow:(size_t)bytesPerRow
          pixelFormat:(MTLPixelFormat)pixelFormat
           completion:(dispatch_block_t)completion {
  if (source == nil || width == 0 || height == 0 || UploadFormatIndex(pixelFormat) < 0 ||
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
           completion:completion];
}

/// `completion` always runs exactly once, also when NO is returned.
- (BOOL)representLastFrameWithCompletion:(nullable dispatch_block_t)completion {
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
    // The kept frame stays for redraws; command buffers retain the others
    // until they complete.
    if (texture == nil || slot == _lastSlot || texture == _lastTexture) continue;
    released += texture.allocatedSize;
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
  os_unfair_lock_lock(&_lock);
  _lastShared = NO;
  os_unfair_lock_unlock(&_lock);
}

- (void)presentBlack {
  dispatch_semaphore_wait(_inFlight, DISPATCH_TIME_FOREVER);
  id<CAMetalDrawable> drawable = [_layer nextDrawable];
  if (drawable == nil) {
    dispatch_semaphore_signal(_inFlight);
    return;
  }
  MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
  pass.colorAttachments[0].texture = drawable.texture;
  pass.colorAttachments[0].loadAction = MTLLoadActionClear;
  pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
  pass.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTLCommandBuffer> buffer = [_queue commandBuffer];
  [[buffer renderCommandEncoderWithDescriptor:pass] endEncoding];
  [buffer presentDrawable:drawable];
  dispatch_semaphore_t semaphore = _inFlight;
  [buffer addCompletedHandler:^(__unused id<MTLCommandBuffer> completed) {
    dispatch_semaphore_signal(semaphore);
  }];
  [buffer commit];
}

#pragma mark - Drawing (emulation thread)

/// Draws `texture` on the next drawable. The caller holds one in-flight
/// slot; it is released when the GPU has finished (at once when nothing is
/// drawn), then `completion` runs.
- (void)drawTexture:(nullable id<MTLTexture>)texture
              width:(unsigned)width
             height:(unsigned)height
            flipped:(BOOL)flipped
         uploadSlot:(NSInteger)slot
         completion:(nullable dispatch_block_t)completion {
  [self drawTexture:texture
                width:width
               height:height
              flipped:flipped
           uploadSlot:slot
           uploadFrom:nil
    uploadBytesPerRow:0
        sourceReaders:nil
           completion:completion];
}

/// With `source`, the frame is first copied from it into `texture` on the
/// GPU, in the same command buffer (presentBuffer, zero-copy software
/// frames); `sourceReaders` (if any) counts that command buffer until it
/// has completed. A software frame (B5G6R5) drawn on no drawable is copied
/// into `texture` here, the last frame kept.
- (void)drawTexture:(nullable id<MTLTexture>)texture
                width:(unsigned)width
               height:(unsigned)height
              flipped:(BOOL)flipped
           uploadSlot:(NSInteger)slot
           uploadFrom:(nullable id<MTLBuffer>)source
    uploadBytesPerRow:(size_t)sourceBytesPerRow
        sourceReaders:(nullable dispatch_group_t)sourceReaders
           completion:(nullable dispatch_block_t)completion {
  dispatch_semaphore_t semaphore = _inFlight;
  id<CAMetalDrawable> drawable = nil;
  BOOL trace = _frameCount <= 3;
  void (^diagnostic)(NSString *) = self.diagnosticHandler;
  if (trace && diagnostic) diagnostic(@"metal: nextDrawable begin");
  const uint64_t acqStart = mach_absolute_time();
  if (texture != nil && width > 0 && height > 0) drawable = [_layer nextDrawable];
  const uint64_t acqEnd = mach_absolute_time();
  if (trace && diagnostic) diagnostic([NSString stringWithFormat:@"metal: nextDrawable end drawable=%p", drawable]);
  id<MTLTexture> target = drawable.texture;
  const NSUInteger targetWidth = target.width;
  const NSUInteger targetHeight = target.height;
  id<MTLCommandBuffer> buffer = (target != nil && targetWidth > 0 && targetHeight > 0) ? [_queue commandBuffer] : nil;
  if (buffer == nil) {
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
    id<MTLBlitCommandEncoder> blit = [buffer blitCommandEncoder];
    [blit copyFromBuffer:source
               sourceOffset:0
          sourceBytesPerRow:sourceBytesPerRow
        sourceBytesPerImage:sourceBytesPerRow * height
                 sourceSize:MTLSizeMake(width, height, 1)
                  toTexture:texture
           destinationSlice:0
           destinationLevel:0
          destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit endEncoding];
  }
  uint64_t generation = 0;
  NSArray<LibretroPresenterScreen *> *screens = [self screensForWidth:targetWidth
                                                               height:targetHeight
                                                           generation:&generation];
  NSArray<NSValue *> *mappings = [self encodeFrameOnBuffer:buffer
                                                    target:target
                                                   screens:screens
                                                   texture:texture
                                                     width:width
                                                    height:height
                                                   flipped:flipped];
  [self observeSlangActivationOnBuffer:buffer generation:generation];
  [buffer presentDrawable:drawable];
  const uint64_t telemetryGen = self.telemetryGeneration;
  if (telemetryGen != 0) {
    static mach_timebase_info_data_t tb;
    static dispatch_once_t tbOnce;
    dispatch_once(&tbOnce, ^{
      mach_timebase_info(&tb);
      if (tb.denom == 0) { tb.numer = 1; tb.denom = 1; }
    });
    const double acqMs = (double)(acqEnd - acqStart) * (double)tb.numer / (double)tb.denom / 1e6;
    const double submitMs = (double)(mach_absolute_time() - acqEnd) * (double)tb.numer / (double)tb.denom / 1e6;
    RBLiveTelemetryObserveMetalCommandBuffer(telemetryGen, buffer, drawable, acqMs, submitMs, NO, NO);
  }
  _lastDrawableWidth = targetWidth;
  _lastDrawableHeight = targetHeight;
  os_unfair_lock_lock(&_lock);
  _mappings = mappings;
  os_unfair_lock_unlock(&_lock);

  void (^rawFrameTap)(id<MTLTexture>, unsigned, unsigned, BOOL, NSArray<NSValue *> *) = self.rawFrameTap;
  if (rawFrameTap != nil && texture != nil && source == nil && width > 0 && height > 0) {
    rawFrameTap(texture, width, height, flipped, mappings);
  }

  dispatch_group_t readers = nil;
  if (slot >= 0 && slot < LIBRETRO_UPLOAD_SLOTS) {
    readers = _uploadReaders[slot];
    dispatch_group_enter(readers);
  }
  dispatch_group_t copied = (source != nil && texture != nil) ? sourceReaders : nil;
  __weak LibretroMetalPresenter *weakSelf = self;
  BOOL tapAfterBlit = (rawFrameTap != nil && texture != nil && source != nil && width > 0 && height > 0);
  [buffer addCompletedHandler:^(id<MTLCommandBuffer> completed) {
    if (tapAfterBlit && completed.status == MTLCommandBufferStatusCompleted) {
      rawFrameTap(texture, width, height, flipped, mappings);
    }
    if (readers != nil) dispatch_group_leave(readers);
    if (copied != nil) dispatch_group_leave(copied);
    dispatch_semaphore_signal(semaphore);
    [weakSelf recordGPUTimeOfBuffer:completed generation:generation];
    if ((trace || completed.status == MTLCommandBufferStatusError) && diagnostic)
      diagnostic([NSString stringWithFormat:@"metal: completed status=%lu error=%@ generation=%llu",
        (unsigned long)completed.status, completed.error, (unsigned long long)generation]);
    if (completion != nil) completion();
  }];
  [buffer commit];
}

/// The whole frame into `target` (cleared to black): the slang chains of
/// the screens then their results when a slang program is active, else one
/// draw per screen (built-in preset or standard picture). Returns where
/// each screen was drawn.
- (NSArray<NSValue *> *)encodeFrameOnBuffer:(id<MTLCommandBuffer>)buffer
                                     target:(id<MTLTexture>)target
                                    screens:(NSArray<LibretroPresenterScreen *> *)screens
                                    texture:(id<MTLTexture>)texture
                                      width:(unsigned)width
                                     height:(unsigned)height
                                    flipped:(BOOL)flipped {
  if (_slangProgram != nil) {
    [self noteMetalFXDrawn:NO failure:nil];
    return [self encodeSlangScreens:screens
                             buffer:buffer
                             target:target
                            texture:texture
                              width:width
                             height:height
                            flipped:flipped];
  }
  if ([self wantsMetalFX]) {
    NSString *failure = nil;
    NSArray<NSValue *> *upscaled = [self encodeMetalFXScreens:screens
                                                       buffer:buffer
                                                       target:target
                                                      texture:texture
                                                        width:width
                                                       height:height
                                                      flipped:flipped
                                                      failure:&failure];
    [self noteMetalFXDrawn:upscaled != nil failure:failure];
    if (upscaled != nil) return upscaled;
  } else {
    [self noteMetalFXDrawn:NO failure:nil];
  }
  id<MTLRenderCommandEncoder> encoder = [buffer renderCommandEncoderWithDescriptor:ClearingPass(target)];
  NSArray<NSValue *> *mappings = [self encodeScreens:screens
                                             encoder:encoder
                                             texture:texture
                                               width:width
                                              height:height
                                             flipped:flipped
                                         outputWidth:(double)target.width
                                        outputHeight:(double)target.height];
  [encoder endEncoding];
  return mappings;
}

/// Slang program: for each screen, its part of the frame is copied at its
/// own texel size into the chain's Original (nearest, upright), the chain
/// encodes its passes for the screen's place in whole pixels, and the last
/// pass is drawn there with the rotation (1:1 nearest when it already has
/// that size, else filtered by the smooth setting, as RetroArch's final
/// copy). A screen whose chain fails (e.g. too much memory at this size)
/// shows the standard picture; the reason is kept in slangFailureCode.
- (NSArray<NSValue *> *)encodeSlangScreens:(NSArray<LibretroPresenterScreen *> *)screens
                                    buffer:(id<MTLCommandBuffer>)buffer
                                    target:(id<MTLTexture>)target
                                   texture:(id<MTLTexture>)texture
                                     width:(unsigned)width
                                    height:(unsigned)height
                                   flipped:(BOOL)flipped {
  const double outputWidth = (double)target.width;
  const double outputHeight = (double)target.height;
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

  const NSUInteger count = screens.count;
  NSMutableArray<NSValue *> *mappings = [NSMutableArray arrayWithCapacity:count];
  NSMutableArray *results = [NSMutableArray arrayWithCapacity:count];  // id<MTLTexture> or NSNull
  NSMutableArray<NSValue *> *outputs = [NSMutableArray arrayWithCapacity:count];
  NSMutableArray<NSNumber *> *nearest = [NSMutableArray arrayWithCapacity:count];
  NSString *failure = nil;
  BOOL encodedScreen = NO;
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
      // Whole pixels: the last pass is drawn 1:1 when it has this size.
      const double left = round(output.x);
      const double top = round(output.y);
      output = LibretroRectMake(left, top, round(output.x + output.w) - left, round(output.y + output.h) - top);
    }
    id result = NSNull.null;
    BOOL oneToOne = NO;
    if (RectIsUsable(output) && output.w >= 1.0 && output.h >= 1.0) {
      mapping.output = LibretroRectMake(output.x / outputWidth, output.y / outputHeight, output.w / outputWidth,
                                        output.h / outputHeight);
      NeoSlangChain *chain = index < chains.count ? chains[index] : nil;
      const NSUInteger partWidth = (NSUInteger)MAX(1L, lround(source.w * frameWidth));
      const NSUInteger partHeight = (NSUInteger)MAX(1L, lround(source.h * frameHeight));
      id<MTLTexture> original = [chain originalTextureWithWidth:partWidth height:partHeight];
      if (original != nil) {
        MTLRenderPassDescriptor *copy = [MTLRenderPassDescriptor renderPassDescriptor];
        copy.colorAttachments[0].texture = original;
        copy.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        copy.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> encoder = [buffer renderCommandEncoderWithDescriptor:copy];
        [encoder setRenderPipelineState:_passthroughPipeline];
        [encoder setFragmentTexture:texture atIndex:0];
        [encoder setFragmentSamplerState:_nearest atIndex:0];
        const simd_float4 quad[4] = {
            {-1.0f, 1.0f, 0.0f, 0.0f}, {-1.0f, -1.0f, 0.0f, 1.0f}, {1.0f, 1.0f, 1.0f, 0.0f}, {1.0f, -1.0f, 1.0f, 1.0f}};
        LibretroShaderUniforms uniforms;
        memset(&uniforms, 0, sizeof(uniforms));
        SetPartUniforms(&uniforms, source, frameWidth, frameHeight, textureWidth, textureHeight, flipped);
        [encoder setVertexBytes:quad length:sizeof(quad) atIndex:0];
        [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [encoder endEncoding];
        // Along the picture's own axes: a quarter turn swaps the drawn sides.
        const CGSize along = quarterTurn ? CGSizeMake(output.h, output.w) : CGSizeMake(output.w, output.h);
        id<MTLTexture> last = [chain encodeOnCommandBuffer:buffer
                                                outputSize:along
                                              viewportSize:CGSizeMake(output.w, output.h)
                                                     frame:state
                                                    smooth:smooth];
        if (last != nil) {
          result = last;
          oneToOne = chain.lastPassMatchesOutput;
          encodedScreen = YES;
        } else if (failure == nil) {
          failure = chain.lastFailureCode ?: @"CHAIN_FAILED";
          NSLog(@"[Libretro] slang chain of screen %lu: %@ (%@), standard picture", (unsigned long)index, failure,
                chain.lastFailureDetail ?: @"");
        }
      } else if (failure == nil) {
        failure = @"CHAIN_ALLOCATION";
      }
    }
    [mappings addObject:MappingValue(mapping)];
    [results addObject:result];
    [outputs addObject:[NSValue valueWithBytes:&output objCType:@encode(LibretroRect)]];
    [nearest addObject:@(oneToOne)];
  }
  if (!encodedScreen && failure == nil) failure = @"CHAIN_NO_PICTURE";
  if (![self.slangFailureCode isEqualToString:failure] && (failure != nil || self.slangFailureCode != nil)) {
    self.slangFailureCode = failure;
  }

  id<MTLRenderCommandEncoder> encoder = [buffer renderCommandEncoderWithDescriptor:ClearingPass(target)];
  [encoder setRenderPipelineState:_passthroughPipeline];
  for (NSUInteger index = 0; index < count; index++) {
    LibretroRect output;
    [outputs[index] getValue:&output size:sizeof(output)];
    if (!RectIsUsable(output) || output.w < 1.0 || output.h < 1.0) continue;
    simd_float4 quad[4];
    RotatedQuad(quad, output, outputWidth, outputHeight, rotation);
    LibretroShaderUniforms uniforms;
    memset(&uniforms, 0, sizeof(uniforms));
    id result = results[index];
    if (result != NSNull.null) {
      id<MTLTexture> last = result;
      const LibretroRect whole = LibretroRectUnit;
      SetPartUniforms(&uniforms, whole, (double)last.width, (double)last.height, (double)last.width,
                      (double)last.height, NO);
      [encoder setFragmentTexture:last atIndex:0];
      [encoder setFragmentSamplerState:(nearest[index].boolValue || !smooth) ? _nearest : _linear atIndex:0];
    } else {
      const LibretroRect source = LibretroRectIntersection(screens[index].source, LibretroRectUnit);
      SetPartUniforms(&uniforms, source, frameWidth, frameHeight, textureWidth, textureHeight, flipped);
      [encoder setFragmentTexture:texture atIndex:0];
      [encoder setFragmentSamplerState:smooth ? _linear : _nearest atIndex:0];
    }
    [encoder setVertexBytes:quad length:sizeof(quad) atIndex:0];
    [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
  }
  [encoder endEncoding];
  return [mappings copy];
}

#pragma mark - MetalFX (emulation thread)

- (void)setDiagnosticHandler:(void (^)(NSString *))diagnosticHandler {
  _diagnosticHandler = [diagnosticHandler copy];
  _metalFX.diagnosticHandler = _diagnosticHandler;
}

- (NSUInteger)metalFXTextureBytes {
  return _metalFX.textureBytes;
}

/// MetalFX for this frame: supported, no built-in preset (a slang program is
/// handled before), enabled and not suspended, or forced by a measurement.
- (BOOL)wantsMetalFX {
  if (_metalFX == nil || _presetPipeline != nil || _metalFXOverride < 0) return NO;
  if (_metalFXOverride > 0) return YES;
  return self.metalFXEnabled && !self.metalFXSuspended;
}

/// After each frame: the GPU time median restarts when frames switch between
/// MetalFX and the standard picture; textures are released once MetalFX is
/// no longer wanted; the failure code is logged when it changes.
- (void)noteMetalFXDrawn:(BOOL)drawn failure:(nullable NSString *)failure {
  if (_metalFX == nil) return;
  if (drawn != _metalFXDrewLastFrame) {
    _metalFXDrewLastFrame = drawn;
    self.metalFXActive = drawn;
    os_unfair_lock_lock(&_lock);
    _gpuGeneration++;
    _gpuSampleCount = 0;
    _gpuSampleNext = 0;
    os_unfair_lock_unlock(&_lock);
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
      diagnostic([NSString stringWithFormat:@"[rb-metalfx] %@", code != nil ? [@"standard picture " stringByAppendingString:code]
                                                                     : (wanted ? @"every screen upscaled" : @"off")]);
    }
  }
}

/// MetalFX: for each screen, its part of the frame is copied at its own texel
/// size into the scaler's private input (nearest, upright), enlarged by its
/// MTLFXSpatialScaler towards the screen's place in whole pixels (along the
/// picture's axes, capped, LibretroMetalFXPolicy.h), then drawn there with
/// the rotation: 1:1 nearest when the scaler reached the place's size,
/// linear for the rest. A screen without a ready scaler shows the standard
/// picture; nil (`failure` set) when no screen could use MetalFX, so the
/// caller draws the standard picture unchanged.
- (nullable NSArray<NSValue *> *)encodeMetalFXScreens:(NSArray<LibretroPresenterScreen *> *)screens
                                               buffer:(id<MTLCommandBuffer>)buffer
                                               target:(id<MTLTexture>)target
                                              texture:(id<MTLTexture>)texture
                                                width:(unsigned)width
                                               height:(unsigned)height
                                              flipped:(BOOL)flipped
                                              failure:(NSString *_Nullable *_Nonnull)failureOut {
  *failureOut = nil;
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

  const NSUInteger count = screens.count;
  [_metalFX keepScreens:count];
  NSMutableArray<NSValue *> *mappings = [NSMutableArray arrayWithCapacity:count];
  NSMutableArray *results = [NSMutableArray arrayWithCapacity:count];  // id<MTLTexture> or NSNull
  NSMutableArray<NSValue *> *outputs = [NSMutableArray arrayWithCapacity:count];
  NSMutableArray<NSNumber *> *nearest = [NSMutableArray arrayWithCapacity:count];
  NSString *failure = nil;
  BOOL upscaledScreen = NO;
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
      // Whole pixels: the scaler's output is drawn 1:1 when it has this size.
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
      // Along the picture's own axes: a quarter turn swaps the drawn sides.
      const double alongWidth = quarterTurn ? output.h : output.w;
      const double alongHeight = quarterTurn ? output.w : output.h;
      const LibretroMetalFXSize scaled = LibretroMetalFXOutputSize(content, alongWidth, alongHeight);
      NSString *screenFailure = nil;
      LibretroMetalFXScreen *state = nil;
      if (LibretroMetalFXSizeIsEmpty(scaled)) {
        screenFailure = @"METALFX_RATIO";
      } else {
        state = [_metalFX screenAtIndex:index
                                content:content
                                 output:scaled
                            synchronous:_metalFXSynchronous
                                failure:&screenFailure];
      }
      if (state != nil) {
        MTLRenderPassDescriptor *copy = [MTLRenderPassDescriptor renderPassDescriptor];
        copy.colorAttachments[0].texture = state.input;
        copy.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        copy.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> encoder = [buffer renderCommandEncoderWithDescriptor:copy];
        // The content at the texture's origin, where the scaler reads it.
        [encoder setViewport:(MTLViewport){0.0, 0.0, (double)content.width, (double)content.height, 0.0, 1.0}];
        [encoder setRenderPipelineState:_passthroughPipeline];
        [encoder setFragmentTexture:texture atIndex:0];
        [encoder setFragmentSamplerState:_nearest atIndex:0];
        const simd_float4 quad[4] = {
            {-1.0f, 1.0f, 0.0f, 0.0f}, {-1.0f, -1.0f, 0.0f, 1.0f}, {1.0f, 1.0f, 1.0f, 0.0f}, {1.0f, -1.0f, 1.0f, 1.0f}};
        LibretroShaderUniforms uniforms;
        memset(&uniforms, 0, sizeof(uniforms));
        SetPartUniforms(&uniforms, source, frameWidth, frameHeight, textureWidth, textureHeight, flipped);
        [encoder setVertexBytes:quad length:sizeof(quad) atIndex:0];
        [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [encoder endEncoding];
        id<MTLTexture> upscaled = [_metalFX encodeScreen:state content:content buffer:buffer];
        if (upscaled != nil) {
          result = upscaled;
          oneToOne = (double)upscaled.width == alongWidth && (double)upscaled.height == alongHeight;
          upscaledScreen = YES;
        } else {
          screenFailure = @"METALFX_UNSUPPORTED";
        }
      }
      if (result == NSNull.null && failure == nil) failure = screenFailure;
    }
    [mappings addObject:MappingValue(mapping)];
    [results addObject:result];
    [outputs addObject:[NSValue valueWithBytes:&output objCType:@encode(LibretroRect)]];
    [nearest addObject:@(oneToOne)];
  }
  *failureOut = failure;
  if (!upscaledScreen) return nil;

  id<MTLRenderCommandEncoder> encoder = [buffer renderCommandEncoderWithDescriptor:ClearingPass(target)];
  [encoder setRenderPipelineState:_passthroughPipeline];
  for (NSUInteger index = 0; index < count; index++) {
    LibretroRect output;
    [outputs[index] getValue:&output size:sizeof(output)];
    if (!RectIsUsable(output) || output.w < 1.0 || output.h < 1.0) continue;
    simd_float4 quad[4];
    RotatedQuad(quad, output, outputWidth, outputHeight, rotation);
    LibretroShaderUniforms uniforms;
    memset(&uniforms, 0, sizeof(uniforms));
    id result = results[index];
    if (result != NSNull.null) {
      id<MTLTexture> upscaled = result;
      SetPartUniforms(&uniforms, LibretroRectUnit, (double)upscaled.width, (double)upscaled.height,
                      (double)upscaled.width, (double)upscaled.height, NO);
      [encoder setFragmentTexture:upscaled atIndex:0];
      // Beyond the scaler's cap the rest of the enlargement is always linear.
      [encoder setFragmentSamplerState:nearest[index].boolValue ? _nearest : _linear atIndex:0];
    } else {
      const LibretroRect source = LibretroRectIntersection(screens[index].source, LibretroRectUnit);
      SetPartUniforms(&uniforms, source, frameWidth, frameHeight, textureWidth, textureHeight, flipped);
      [encoder setFragmentTexture:texture atIndex:0];
      // Azahar: a screen MetalFX refused because it is minified is averaged.
      const LibretroSize texels = {source.w * frameWidth, source.h * frameHeight};
      const BOOL minified = self.linearMinification &&
                            MinifiedPart(texels, quarterTurn ? output.h : output.w, quarterTurn ? output.w : output.h);
      [encoder setFragmentSamplerState:(smooth || minified) ? _linear : _nearest atIndex:0];
    }
    [encoder setVertexBytes:quad length:sizeof(quad) atIndex:0];
    [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
  }
  [encoder endEncoding];
  return [mappings copy];
}

- (nullable NSDictionary<NSString *, NSNumber *> *)measureMetalFXGPUTime:(NSUInteger)iterations {
  if (_metalFX == nil || _slangProgram != nil || _presetPipeline != nil || _lastTexture == nil || iterations == 0) {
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
  // Forced frames do not describe the frames to come.
  os_unfair_lock_lock(&_lock);
  _gpuGeneration++;
  _gpuSampleCount = 0;
  _gpuSampleNext = 0;
  os_unfair_lock_unlock(&_lock);
  [self noteMetalFXDrawn:NO failure:nil];
  if (!drawn || !(upscaled > 0.0) || !(standard > 0.0)) return nil;
  return @{@"metalfx" : @(upscaled), @"standard" : @(standard)};
}

/// One draw per screen into the current render pass of a target of
/// outputWidth x outputHeight pixels. Returns where each screen was drawn,
/// normalized to the target, in screen order (empty output for a screen
/// that cannot be drawn).
- (NSArray<NSValue *> *)encodeScreens:(NSArray<LibretroPresenterScreen *> *)screens
                              encoder:(id<MTLRenderCommandEncoder>)encoder
                              texture:(id<MTLTexture>)texture
                                width:(unsigned)width
                               height:(unsigned)height
                              flipped:(BOOL)flipped
                          outputWidth:(double)outputWidth
                         outputHeight:(double)outputHeight {
  float parameters[LIBRETRO_SHADER_SLOTS];
  os_unfair_lock_lock(&_lock);
  memcpy(parameters, _parameterValues, sizeof(parameters));
  const uint32_t distortMask = _distortMask;
  os_unfair_lock_unlock(&_lock);

  id<MTLRenderPipelineState> pipeline = _presetPipeline != nil ? _presetPipeline : _passthroughPipeline;
  BOOL linear = self.smooth;
  if (_presetPipeline != nil) {
    if (_presetFilter == LibretroShaderFilterNearest) {
      linear = NO;
    } else if (_presetFilter == LibretroShaderFilterLinear) {
      linear = YES;
    }
  }
  [encoder setRenderPipelineState:pipeline];
  [encoder setFragmentTexture:texture atIndex:0];
  [encoder setFragmentSamplerState:(linear ? _linear : _nearest) atIndex:0];
  // Azahar: per screen below, linear where the screen is minified.
  const BOOL minifyLinear = self.linearMinification && _presetPipeline == nil;

  const unsigned rotation = self.rotation % 4;
  const BOOL quarterTurn = (rotation % 2) == 1;
  const double textureWidth = (double)MAX(texture.width, (NSUInteger)1);
  const double textureHeight = (double)MAX(texture.height, (NSUInteger)1);
  // Valid frame region inside the (possibly larger) texture.
  const double frameWidth = fmin((double)width, textureWidth);
  const double frameHeight = fmin((double)height, textureHeight);
  double coreAspect = (double)self.aspectRatio;
  if (!(coreAspect > 0.0) || isinf(coreAspect)) coreAspect = frameWidth / frameHeight;

  // Picture corners clockwise from top-left, in the picture coordinate the
  // shaders receive ([0,1], top-left origin, flip handled by NEO_SAMPLE). A
  // rotation of N quarter turns counter-clockwise shows picture corner
  // (i + N) at screen corner i (LibretroPointerFromPoint undoes the same).
  const simd_float2 corners[4] = {{0.0f, 0.0f}, {1.0f, 0.0f}, {1.0f, 1.0f}, {0.0f, 1.0f}};
  const simd_float2 topLeft = corners[(0 + rotation) % 4];
  const simd_float2 topRight = corners[(1 + rotation) % 4];
  const simd_float2 bottomRight = corners[(2 + rotation) % 4];
  const simd_float2 bottomLeft = corners[(3 + rotation) % 4];
  const double halfTexelU = 0.5 / textureWidth;
  const double halfTexelV = 0.5 / textureHeight;

  NSMutableArray<NSValue *> *mappings = [NSMutableArray arrayWithCapacity:screens.count];
  for (LibretroPresenterScreen *screen in screens) {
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
    }
    if (!RectIsUsable(output)) {
      [mappings addObject:MappingValue(mapping)];
      continue;
    }
    mapping.output = LibretroRectMake(output.x / outputWidth, output.y / outputHeight, output.w / outputWidth,
                                      output.h / outputHeight);
    [mappings addObject:MappingValue(mapping)];

    const float left = (float)(output.x / outputWidth * 2.0 - 1.0);
    const float right = (float)((output.x + output.w) / outputWidth * 2.0 - 1.0);
    const float top = (float)(1.0 - output.y / outputHeight * 2.0);
    const float bottom = (float)(1.0 - (output.y + output.h) / outputHeight * 2.0);
    // Triangle strip: left-top, left-bottom, right-top, right-bottom.
    const simd_float4 quad[4] = {
        {left, top, topLeft.x, topLeft.y},
        {left, bottom, bottomLeft.x, bottomLeft.y},
        {right, top, topRight.x, topRight.y},
        {right, bottom, bottomRight.x, bottomRight.y},
    };

    LibretroShaderUniforms uniforms;
    memset(&uniforms, 0, sizeof(uniforms));
    // The part as stored in the texture (smallest corner and size): a
    // bottom-left origin frame keeps its picture rows upside down.
    const double partU = source.x * frameWidth / textureWidth;
    const double partWidth = source.w * frameWidth / textureWidth;
    const double partHeight = source.h * frameHeight / textureHeight;
    const double partV = (flipped ? (1.0 - source.y - source.h) : source.y) * frameHeight / textureHeight;
    double minU = partU + halfTexelU;
    double maxU = partU + partWidth - halfTexelU;
    if (maxU < minU) minU = maxU = partU + partWidth / 2.0;
    double minV = partV + halfTexelV;
    double maxV = partV + partHeight - halfTexelV;
    if (maxV < minV) minV = maxV = partV + partHeight / 2.0;
    uniforms.uvOrigin = simd_make_float2((float)partU, (float)partV);
    uniforms.uvExtent = simd_make_float2((float)partWidth, (float)partHeight);
    uniforms.uvMin = simd_make_float2((float)minU, (float)minV);
    uniforms.uvMax = simd_make_float2((float)maxU, (float)maxV);

    // The console's pixels only when this frame is a uniform upscale of them
    // (PSP 960x544 -> 480x272); otherwise the part's real texels, compared
    // with every frame (Nestopia crops the NES frame to 256x224, a Mega
    // Drive game switches between 256 and 320 wide).
    const LibretroSize texels = {source.w * frameWidth, source.h * frameHeight};
    const LibretroSize sourceSize = LibretroShaderSourceSize(texels, screen.nominalSize);
    uniforms.SourceSize = simd_make_float4((float)sourceSize.w, (float)sourceSize.h, (float)(1.0 / sourceSize.w),
                                           (float)(1.0 / sourceSize.h));
    uniforms.OriginalSize = uniforms.SourceSize;
    // Along the picture's own axes: a quarter turn swaps the drawn sides.
    const double outputAlongX = fmax(quarterTurn ? output.h : output.w, 1.0);
    const double outputAlongY = fmax(quarterTurn ? output.w : output.h, 1.0);
    uniforms.OutputSize = simd_make_float4((float)outputAlongX, (float)outputAlongY, (float)(1.0 / outputAlongX),
                                           (float)(1.0 / outputAlongY));
    uniforms.FrameCount = _frameCount;
    uniforms.flipped = flipped ? 1u : 0u;
    for (NSUInteger index = 0; index < LIBRETRO_SHADER_SLOTS; index++) {
      const BOOL flatten = screen.touchScreen && (distortMask & ((uint32_t)1u << index)) != 0;
      uniforms.parameters[index] = flatten ? 0.0f : parameters[index];
    }

    if (minifyLinear) {
      [encoder setFragmentSamplerState:(linear || MinifiedPart(texels, outputAlongX, outputAlongY)) ? _linear : _nearest
                                atIndex:0];
    }
    [encoder setVertexBytes:quad length:sizeof(quad) atIndex:0];
    [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
  }
  return [mappings copy];
}

#pragma mark - GPU time

- (void)recordGPUTimeOfBuffer:(id<MTLCommandBuffer>)buffer generation:(uint64_t)generation {
  if (buffer.status != MTLCommandBufferStatusCompleted) return;
  const double milliseconds = (buffer.GPUEndTime - buffer.GPUStartTime) * 1000.0;
  if (!(milliseconds > 0.0) || !isfinite(milliseconds)) return;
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
  // Until the window is full the samples are the first `count` entries.
  memcpy(samples, _gpuSamples, count * sizeof(double));
  os_unfair_lock_unlock(&_lock);
  return MedianOf(samples, count);
}

- (double)measureLastFrameGPUTime:(NSUInteger)iterations {
  id<MTLTexture> texture = _lastTexture;
  if (texture == nil || _lastWidth == 0 || _lastHeight == 0 || iterations == 0) return 0.0;
  const NSUInteger count = MIN(iterations, (NSUInteger)LIBRETRO_GPU_SAMPLES);

  os_unfair_lock_lock(&_lock);
  const CGSize size = _screensSize;
  const uint64_t generation = _gpuGeneration;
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

  MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                        width:targetWidth
                                                                                       height:targetHeight
                                                                                    mipmapped:NO];
  descriptor.usage = MTLTextureUsageRenderTarget;
  descriptor.storageMode = MTLStorageModePrivate;
  id<MTLTexture> target = [_device newTextureWithDescriptor:descriptor];
  if (target == nil) return 0.0;
  NSArray<LibretroPresenterScreen *> *screens = [self screensForWidth:targetWidth height:targetHeight generation:NULL];

  double samples[LIBRETRO_GPU_SAMPLES];
  NSUInteger measured = 0;
  for (NSUInteger iteration = 0; iteration < count; iteration++) {
    @autoreleasepool {
      id<MTLCommandBuffer> buffer = [_queue commandBuffer];
      if (buffer == nil) break;
      [self encodeFrameOnBuffer:buffer
                         target:target
                        screens:screens
                        texture:texture
                          width:_lastWidth
                         height:_lastHeight
                        flipped:_lastFlipped];
      [buffer commit];
      [buffer waitUntilCompleted];
      if (buffer.status != MTLCommandBufferStatusCompleted) continue;
      const double milliseconds = (buffer.GPUEndTime - buffer.GPUStartTime) * 1000.0;
      if (milliseconds > 0.0 && isfinite(milliseconds)) samples[measured++] = milliseconds;
    }
  }
  if (measured == 0) return 0.0;
  // The measured draws are presenter command buffers with the current
  // preset: they also feed gpuMilliseconds, so it is current while paused.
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
