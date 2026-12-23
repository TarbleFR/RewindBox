#import "LibretroVTFrameInterpolator.h"

#import <CoreVideo/CoreVideo.h>
#import <dlfcn.h>
#import <math.h>
#import <objc/message.h>

/// Binary-compatible CMTime layout (avoids linking CoreMedia.framework).
typedef struct {
  int64_t value;
  int32_t timescale;
  uint32_t flags;
  int64_t epoch;
} LibretroCMTime;

static inline LibretroCMTime LibretroCMTimeMake(int64_t value, int32_t timescale) {
  LibretroCMTime t;
  t.value = value;
  t.timescale = timescale;
  t.flags = 1u;  // kCMTimeFlags_Valid
  t.epoch = 0;
  return t;
}

static void LibretroEnsureVideoToolboxLoaded(void) {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    (void)dlopen("/System/Library/Frameworks/VideoToolbox.framework/VideoToolbox", RTLD_LAZY);
  });
}

@implementation LibretroVTFrameInterpolator {
  id<MTLDevice> _device;
  NSUInteger _width;
  NSUInteger _height;
  CVMetalTextureCacheRef _textureCache;
  CVPixelBufferRef _inputBuffers[2];
  CVMetalTextureRef _inputMetalRefs[2];
  id<MTLTexture> _inputTextures[2];
  CVPixelBufferRef _outputBuffer;
  CVMetalTextureRef _outputMetalRef;
  id<MTLTexture> _outputMidTexture;

  id _processor;
  id _configuration;
  uint32_t _slot;
  BOOL _hasPrev;
  int64_t _ptsCursorUs;
  int64_t _prevPtsUs;
}

+ (BOOL)isAvailable {
  if (@available(iOS 26.0, *)) {
    LibretroEnsureVideoToolboxLoaded();
    Class cfgCls = NSClassFromString(@"VTLowLatencyFrameInterpolationConfiguration");
    Class procCls = NSClassFromString(@"VTFrameProcessor");
    Class paramsCls = NSClassFromString(@"VTLowLatencyFrameInterpolationParameters");
    Class frameCls = NSClassFromString(@"VTFrameProcessorFrame");
    if (cfgCls == Nil || procCls == Nil || paramsCls == Nil || frameCls == Nil) return NO;
    SEL isSupportedSel = NSSelectorFromString(@"isSupported");
    if ([cfgCls respondsToSelector:isSupportedSel]) {
      BOOL (*fn)(id, SEL) = (BOOL (*)(id, SEL))objc_msgSend;
      if (!fn(cfgCls, isSupportedSel)) return NO;
    }
    return YES;
  }
  return NO;
}

- (nullable instancetype)initWithDevice:(id<MTLDevice>)device
                                  width:(NSUInteger)width
                                 height:(NSUInteger)height {
  if (device == nil || width < 64 || height < 64 || ![LibretroVTFrameInterpolator isAvailable]) return nil;
  self = [super init];
  if (self == nil) return nil;
  _device = device;
  _width = width;
  _height = height;

  if (CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, device, NULL, &_textureCache) != kCVReturnSuccess ||
      _textureCache == NULL) {
    return nil;
  }

  Class cfgCls = NSClassFromString(@"VTLowLatencyFrameInterpolationConfiguration");
  Class procCls = NSClassFromString(@"VTFrameProcessor");
  SEL initCfgSel = NSSelectorFromString(@"initWithFrameWidth:frameHeight:numberOfInterpolatedFrames:");
  if (![cfgCls instancesRespondToSelector:initCfgSel]) {
    [self invalidate];
    return nil;
  }
  void *rawCfgAlloc = ((void *(*)(Class, SEL))objc_msgSend)(cfgCls, @selector(alloc));
  void *(*initCfgFn)(void *, SEL, NSInteger, NSInteger, NSInteger) =
      (void *(*)(void *, SEL, NSInteger, NSInteger, NSInteger))objc_msgSend;
  void *rawCfg = initCfgFn(rawCfgAlloc, initCfgSel, (NSInteger)width, (NSInteger)height, 1);
  _configuration = rawCfg != NULL ? CFBridgingRelease(rawCfg) : nil;
  if (_configuration == nil) {
    [self invalidate];
    return nil;
  }

  _processor = [procCls new];
  SEL startSel = NSSelectorFromString(@"startSessionWithConfiguration:error:");
  if (_processor == nil || ![_processor respondsToSelector:startSel]) {
    [self invalidate];
    return nil;
  }
  NSError *startErr = nil;
  BOOL (*startFn)(id, SEL, id, NSError *__autoreleasing *) =
      (BOOL (*)(id, SEL, id, NSError *__autoreleasing *))objc_msgSend;
  if (!startFn(_processor, startSel, _configuration, &startErr)) {
    [self invalidate];
    return nil;
  }

  NSDictionary *pbAttrs = @{
    (NSString *)kCVPixelBufferMetalCompatibilityKey : @YES,
    (NSString *)kCVPixelBufferIOSurfacePropertiesKey : @{},
  };
  NSDictionary *inputTexAttrs = @{
    (__bridge NSString *)kCVMetalTextureUsage : @(MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead),
  };
  NSDictionary *outputTexAttrs = @{
    (__bridge NSString *)kCVMetalTextureUsage : @(MTLTextureUsageShaderRead),
  };
  for (int i = 0; i < 2; ++i) {
    if (CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                            (__bridge CFDictionaryRef)pbAttrs, &_inputBuffers[i]) != kCVReturnSuccess ||
        _inputBuffers[i] == NULL) {
      [self invalidate];
      return nil;
    }
    if (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _textureCache, _inputBuffers[i],
                                                  (__bridge CFDictionaryRef)inputTexAttrs,
                                                  MTLPixelFormatBGRA8Unorm, width, height, 0,
                                                  &_inputMetalRefs[i]) != kCVReturnSuccess ||
        _inputMetalRefs[i] == NULL) {
      [self invalidate];
      return nil;
    }
    _inputTextures[i] = CVMetalTextureGetTexture(_inputMetalRefs[i]);
    if (_inputTextures[i] == nil) {
      [self invalidate];
      return nil;
    }
  }

  if (CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                          (__bridge CFDictionaryRef)pbAttrs, &_outputBuffer) != kCVReturnSuccess ||
      _outputBuffer == NULL) {
    [self invalidate];
    return nil;
  }
  if (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _textureCache, _outputBuffer,
                                                (__bridge CFDictionaryRef)outputTexAttrs,
                                                MTLPixelFormatBGRA8Unorm, width, height, 0,
                                                &_outputMetalRef) != kCVReturnSuccess ||
      _outputMetalRef == NULL) {
    [self invalidate];
    return nil;
  }
  _outputMidTexture = CVMetalTextureGetTexture(_outputMetalRef);
  if (_outputMidTexture == nil) {
    [self invalidate];
    return nil;
  }

  return self;
}

- (void)dealloc {
  [self invalidate];
}

- (void)invalidate {
  if (_processor != nil) {
    SEL endSel = NSSelectorFromString(@"endSession");
    if ([_processor respondsToSelector:endSel]) {
      void (*endFn)(id, SEL) = (void (*)(id, SEL))objc_msgSend;
      endFn(_processor, endSel);
    }
    _processor = nil;
  }
  _configuration = nil;
  for (int i = 0; i < 2; ++i) {
    _inputTextures[i] = nil;
    if (_inputMetalRefs[i] != NULL) {
      CFRelease(_inputMetalRefs[i]);
      _inputMetalRefs[i] = NULL;
    }
    if (_inputBuffers[i] != NULL) {
      CVPixelBufferRelease(_inputBuffers[i]);
      _inputBuffers[i] = NULL;
    }
  }
  _outputMidTexture = nil;
  if (_outputMetalRef != NULL) {
    CFRelease(_outputMetalRef);
    _outputMetalRef = NULL;
  }
  if (_outputBuffer != NULL) {
    CVPixelBufferRelease(_outputBuffer);
    _outputBuffer = NULL;
  }
  if (_textureCache != NULL) {
    CFRelease(_textureCache);
    _textureCache = NULL;
  }
  _hasPrev = NO;
  _slot = 0;
}

- (void)resetHistory {
  _hasPrev = NO;
  _slot = 0;
}

- (nullable id<MTLTexture>)nextInputTexture {
  return _inputTextures[_slot];
}

- (BOOL)interpolateAfterCurrentUploadWithDtSec:(double)dtSec {
  if (_processor == nil || _outputBuffer == NULL) return NO;
  const int64_t stepUs = (int64_t)llround(fmax(8000.0, fmin(50000.0, dtSec * 1e6)));
  const uint32_t curr = _slot;
  const uint32_t prev = curr ^ 1u;
  _ptsCursorUs += stepUs;

  if (!_hasPrev) {
    _prevPtsUs = _ptsCursorUs;
    _hasPrev = YES;
    _slot ^= 1u;
    return NO;
  }

  Class frameCls = NSClassFromString(@"VTFrameProcessorFrame");
  Class paramsCls = NSClassFromString(@"VTLowLatencyFrameInterpolationParameters");
  SEL frameInitSel = NSSelectorFromString(@"initWithBuffer:presentationTimeStamp:");
  SEL paramsInitSel =
      NSSelectorFromString(@"initWithSourceFrame:previousFrame:interpolationPhase:destinationFrames:");
  SEL processSel = NSSelectorFromString(@"processWithParameters:error:");
  if (frameCls == Nil || paramsCls == Nil || ![frameCls instancesRespondToSelector:frameInitSel] ||
      ![paramsCls instancesRespondToSelector:paramsInitSel] || ![_processor respondsToSelector:processSel]) {
    _prevPtsUs = _ptsCursorUs;
    _slot ^= 1u;
    return NO;
  }

  void *(*allocFn)(Class, SEL) = (void *(*)(Class, SEL))objc_msgSend;
  void *(*makeFrameFn)(void *, SEL, CVPixelBufferRef, LibretroCMTime) =
      (void *(*)(void *, SEL, CVPixelBufferRef, LibretroCMTime))objc_msgSend;
  const LibretroCMTime prevPts = LibretroCMTimeMake(_prevPtsUs, 1000000);
  const LibretroCMTime curPts = LibretroCMTimeMake(_ptsCursorUs, 1000000);
  const LibretroCMTime midPts = LibretroCMTimeMake((_prevPtsUs + _ptsCursorUs) / 2, 1000000);

  void *rawPrev = makeFrameFn(allocFn(frameCls, @selector(alloc)), frameInitSel, _inputBuffers[prev], prevPts);
  void *rawCur = makeFrameFn(allocFn(frameCls, @selector(alloc)), frameInitSel, _inputBuffers[curr], curPts);
  void *rawDst = makeFrameFn(allocFn(frameCls, @selector(alloc)), frameInitSel, _outputBuffer, midPts);
  id prevFrame = rawPrev != NULL ? CFBridgingRelease(rawPrev) : nil;
  id curFrame = rawCur != NULL ? CFBridgingRelease(rawCur) : nil;
  id dstFrame = rawDst != NULL ? CFBridgingRelease(rawDst) : nil;
  if (prevFrame == nil || curFrame == nil || dstFrame == nil) {
    _prevPtsUs = _ptsCursorUs;
    _slot ^= 1u;
    return NO;
  }

  void *(*makeParamsFn)(void *, SEL, id, id, NSArray<NSNumber *> *, NSArray *) =
      (void *(*)(void *, SEL, id, id, NSArray<NSNumber *> *, NSArray *))objc_msgSend;
  void *rawParams =
      makeParamsFn(allocFn(paramsCls, @selector(alloc)), paramsInitSel, curFrame, prevFrame, @[ @(0.5f) ], @[ dstFrame ]);
  id params = rawParams != NULL ? CFBridgingRelease(rawParams) : nil;
  if (params == nil) {
    _prevPtsUs = _ptsCursorUs;
    _slot ^= 1u;
    return NO;
  }

  NSError *err = nil;
  BOOL (*processFn)(id, SEL, id, NSError *__autoreleasing *) =
      (BOOL (*)(id, SEL, id, NSError *__autoreleasing *))objc_msgSend;
  const BOOL ok = processFn(_processor, processSel, params, &err);
  _prevPtsUs = _ptsCursorUs;
  _slot ^= 1u;
  return ok;
}

@end
