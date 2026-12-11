// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Offline HD Texture Upscale Studio (MetalFX Spatial + Core ML .mlmodel/.mlmodelc/.mlpackage).

#import "BeetleMetalUpscaleStudio.h"

#import <CoreGraphics/CoreGraphics.h>
#import <CoreImage/CoreImage.h>
#import <CoreML/CoreML.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <UIKit/UIKit.h>

#include <algorithm>
#include <atomic>

@implementation BeetleMetalUpscaleStudio {
    dispatch_queue_t _workQueue;
    std::atomic<bool> _running;
    std::atomic<bool> _cancelRequested;
    id<MTLDevice> _device;
    id<MTLCommandQueue> _cmdQueue;
    CIContext *_ciContext;
}

+ (instancetype)shared {
    static BeetleMetalUpscaleStudio *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [[BeetleMetalUpscaleStudio alloc] init]; });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _workQueue = dispatch_queue_create(
        "com.neogamelab.neostation.beetle_metal.upscale_studio",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    _running.store(false);
    _cancelRequested.store(false);
    _device = MTLCreateSystemDefaultDevice();
    if (_device) {
        _cmdQueue = [_device newCommandQueue];
        _ciContext = [CIContext contextWithMTLDevice:_device];
    } else {
        _ciContext = [CIContext context];
    }
    return self;
}

- (BOOL)isBatchRunning {
    return _running.load(std::memory_order_acquire);
}

- (void)cancelBatch {
    _cancelRequested.store(true, std::memory_order_release);
}

// ============================================================================
// Scanning Dumps & Imported Core ML Models
// ============================================================================

- (NSDictionary<NSString *, id> *)scanDirectory:(NSString *)savesDir
                                       modelsDir:(NSString *)modelsDir {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *beetleDir = [savesDir stringByAppendingPathComponent:@"Beetle PSX HW"];
    NSMutableArray<NSDictionary *> *dumpFolders = [NSMutableArray array];

    NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:beetleDir error:nil];
    for (NSString *name in entries) {
        if (![name hasSuffix:@"-texture-dump"] && ![name hasSuffix:@"-texture-dump-pages"]) continue;
        NSString *full = [beetleDir stringByAppendingPathComponent:name];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:full isDirectory:&isDir] || !isDir) continue;
        NSArray<NSString *> *files = [fm contentsOfDirectoryAtPath:full error:nil];
        NSInteger pngCount = 0;
        NSString *sampleFile = @"";
        for (NSString *f in files) {
            if ([f.pathExtension.lowercaseString isEqualToString:@"png"]) {
                if (sampleFile.length == 0) sampleFile = [full stringByAppendingPathComponent:f];
                pngCount++;
            }
        }
        NSString *repName = [name stringByReplacingOccurrencesOfString:@"-texture-dump"
                                                            withString:@"-texture-replacements"];
        NSString *repPath = [beetleDir stringByAppendingPathComponent:repName];
        NSInteger repCount = 0;
        NSArray<NSString *> *repFiles = [fm contentsOfDirectoryAtPath:repPath error:nil];
        for (NSString *f in repFiles) {
            if ([f.pathExtension.lowercaseString isEqualToString:@"png"]) repCount++;
        }
        [dumpFolders addObject:@{
            @"name" : name,
            @"dumpPath" : full,
            @"replacementsPath" : repPath,
            @"dumpedCount" : @(pngCount),
            @"upscaledCount" : @(repCount),
            @"sampleTexture" : sampleFile,
        }];
    }

    NSMutableArray<NSDictionary *> *models = [NSMutableArray array];
    if (modelsDir.length > 0) {
        [fm createDirectoryAtPath:modelsDir withIntermediateDirectories:YES attributes:nil error:nil];
        NSArray<NSString *> *mEntries = [fm contentsOfDirectoryAtPath:modelsDir error:nil];
        for (NSString *m in mEntries) {
            NSString *ext = m.pathExtension.lowercaseString;
            if (![ext isEqualToString:@"mlmodelc"] && ![ext isEqualToString:@"mlpackage"]) continue;
            NSString *mFull = [modelsDir stringByAppendingPathComponent:m];
            [models addObject:@{
                @"name" : m.stringByDeletingPathExtension,
                @"fileName" : m,
                @"path" : mFull,
            }];
        }
    }

    BOOL mfxAvail = NO;
    if (@available(iOS 16.0, *)) {
        mfxAvail = (_device != nil && [MTLFXSpatialScalerDescriptor supportsDevice:_device]);
    }

    return @{
        @"beetleDir" : beetleDir,
        @"metalfxAvailable" : @(mfxAvail),
        @"coremlAvailable" : @YES,
        @"batchRunning" : @(self.isBatchRunning),
        @"dumpFolders" : dumpFolders,
        @"models" : models,
    };
}

// ============================================================================
// Import & On-Device Compilation of Core ML Models (.mlmodel / .mlmodelc / .mlpackage)
// ============================================================================

- (NSDictionary<NSString *, id> *)importModelAtPath:(NSString *)sourcePath
                                          modelsDir:(NSString *)modelsDir {
    NSFileManager *fm = NSFileManager.defaultManager;
    if (sourcePath.length == 0 || ![fm fileExistsAtPath:sourcePath]) {
        return @{@"success" : @NO, @"error" : @"Model file does not exist."};
    }
    [fm createDirectoryAtPath:modelsDir withIntermediateDirectories:YES attributes:nil error:nil];

    NSURL *srcURL = [NSURL fileURLWithPath:sourcePath];
    NSString *ext = srcURL.pathExtension.lowercaseString;
    NSString *baseName = srcURL.URLByDeletingPathExtension.lastPathComponent;
    NSString *dstName = [baseName stringByAppendingPathExtension:@"mlmodelc"];
    NSURL *dstURL = [NSURL fileURLWithPath:[modelsDir stringByAppendingPathComponent:dstName]];

    NSError *err = nil;
    if ([ext isEqualToString:@"mlmodel"] || [ext isEqualToString:@"mlpackage"]) {
        NSURL *compiled = [MLModel compileModelAtURL:srcURL error:&err];
        if (!compiled) {
            return @{
                @"success" : @NO,
                @"error" : err.localizedDescription ?: @"Failed to compile Core ML model on device.",
            };
        }
        [fm removeItemAtURL:dstURL error:nil];
        if (![fm moveItemAtURL:compiled toURL:dstURL error:&err]) {
            if (![fm copyItemAtURL:compiled toURL:dstURL error:&err]) {
                return @{@"success" : @NO, @"error" : err.localizedDescription ?: @"Failed to store compiled model."};
            }
            [fm removeItemAtURL:compiled error:nil];
        }
    } else if ([ext isEqualToString:@"mlmodelc"]) {
        [fm removeItemAtURL:dstURL error:nil];
        if (![fm copyItemAtURL:srcURL toURL:dstURL error:&err]) {
            return @{@"success" : @NO, @"error" : err.localizedDescription ?: @"Failed to copy .mlmodelc bundle."};
        }
    } else {
        return @{@"success" : @NO, @"error" : @"Unsupported model extension (expected .mlmodel, .mlmodelc, or .mlpackage)."};
    }

    // Validate model loads cleanly with Neural Engine + GPU enabled
    MLModelConfiguration *mlCfg = [MLModelConfiguration new];
    mlCfg.computeUnits = MLComputeUnitsAll;
    MLModel *probe = [MLModel modelWithContentsOfURL:dstURL configuration:mlCfg error:&err];
    if (!probe) {
        [fm removeItemAtURL:dstURL error:nil];
        return @{@"success" : @NO, @"error" : err.localizedDescription ?: @"Model validation failed."};
    }

    return @{
        @"success" : @YES,
        @"name" : baseName,
        @"path" : dstURL.path,
    };
}

// ============================================================================
// Single-Image Upscale Helpers (MetalFX Spatial & Core ML)
// ============================================================================

- (nullable CGImageRef)loadPNG:(NSString *)path CF_RETURNS_RETAINED {
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!src) return NULL;
    CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    CFRelease(src);
    return img;
}

- (BOOL)saveCGImage:(CGImageRef)img toPNG:(NSString *)path {
    if (!img) return NO;
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, CFSTR("public.png"), 1, NULL);
    if (!dst) return NO;
    CGImageDestinationAddImage(dst, img, NULL);
    BOOL ok = CGImageDestinationFinalize(dst);
    CFRelease(dst);
    return ok;
}

- (nullable CGImageRef)upscaleWithMetalFX:(CGImageRef)srcImg scale:(NSInteger)scale CF_RETURNS_RETAINED {
    if (!_device || !_cmdQueue || !srcImg) return NULL;
    const size_t inW = CGImageGetWidth(srcImg);
    const size_t inH = CGImageGetHeight(srcImg);
    if (inW == 0 || inH == 0) return NULL;
    const size_t factor = (size_t)std::clamp<NSInteger>(scale, 2, 4);
    const size_t outW = std::min<size_t>(inW * factor, 4096);
    const size_t outH = std::min<size_t>(inH * factor, 4096);

    // Render source CGImage into RGBA8 bytes
    const size_t inRow = inW * 4;
    NSMutableData *inBytes = [NSMutableData dataWithLength:inRow * inH];
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(inBytes.mutableBytes, inW, inH, 8, inRow, cs,
                                             (uint32_t)kCGImageAlphaPremultipliedLast | (uint32_t)kCGBitmapByteOrder32Big);
    CGContextDrawImage(ctx, CGRectMake(0, 0, inW, inH), srcImg);
    CGContextRelease(ctx);

    if (@available(iOS 16.0, *)) {
        if ([MTLFXSpatialScalerDescriptor supportsDevice:_device]) {
            MTLTextureDescriptor *inD = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                           width:inW height:inH mipmapped:NO];
            inD.storageMode = MTLStorageModeShared;
            inD.usage = MTLTextureUsageShaderRead;
            id<MTLTexture> inTex = [_device newTextureWithDescriptor:inD];
            [inTex replaceRegion:MTLRegionMake2D(0, 0, inW, inH) mipmapLevel:0 withBytes:inBytes.bytes bytesPerRow:inRow];

            MTLTextureDescriptor *outD = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                            width:outW height:outH mipmapped:NO];
            outD.storageMode = MTLStorageModeShared;
            outD.usage = MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            id<MTLTexture> outTex = [_device newTextureWithDescriptor:outD];

            MTLFXSpatialScalerDescriptor *mfxD = [MTLFXSpatialScalerDescriptor new];
            mfxD.inputWidth = inW;
            mfxD.inputHeight = inH;
            mfxD.outputWidth = outW;
            mfxD.outputHeight = outH;
            mfxD.colorTextureFormat = MTLPixelFormatRGBA8Unorm;
            mfxD.outputTextureFormat = MTLPixelFormatRGBA8Unorm;
            mfxD.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
            id<MTLFXSpatialScaler> scaler = [mfxD newSpatialScalerWithDevice:_device];
            if (scaler && inTex && outTex) {
                id<MTLCommandBuffer> cmd = [_cmdQueue commandBuffer];
                scaler.colorTexture = inTex;
                scaler.outputTexture = outTex;
                [scaler encodeToCommandBuffer:cmd];
                [cmd commit];
                [cmd waitUntilCompleted];

                const size_t outRow = outW * 4;
                NSMutableData *outBytes = [NSMutableData dataWithLength:outRow * outH];
                [outTex getBytes:outBytes.mutableBytes bytesPerRow:outRow fromRegion:MTLRegionMake2D(0, 0, outW, outH) mipmapLevel:0];
                CGContextRef outCtx = CGBitmapContextCreate(outBytes.mutableBytes, outW, outH, 8, outRow, cs,
                                                            (uint32_t)kCGImageAlphaPremultipliedLast | (uint32_t)kCGBitmapByteOrder32Big);
                CGImageRef res = CGBitmapContextCreateImage(outCtx);
                CGContextRelease(outCtx);
                CGColorSpaceRelease(cs);
                return res;
            }
        }
    }

    // Fallback high-quality CoreImage Lanczos upscale if MetalFX rejects tiny dimensions
    CIImage *ci = [CIImage imageWithCGImage:srcImg];
    CIFilter *lanczos = [CIFilter filterWithName:@"CILanczosScaleTransform"];
    [lanczos setValue:ci forKey:kCIInputImageKey];
    [lanczos setValue:@((double)factor) forKey:kCIInputScaleKey];
    [lanczos setValue:@1.0 forKey:kCIInputAspectRatioKey];
    CIImage *scaled = lanczos.outputImage;
    CGImageRef res = scaled ? [_ciContext createCGImage:scaled fromRect:scaled.extent] : NULL;
    CGColorSpaceRelease(cs);
    return res;
}

- (nullable CGImageRef)upscaleWithCoreML:(CGImageRef)srcImg model:(MLModel *)model CF_RETURNS_RETAINED {
    if (!srcImg || !model) return NULL;
    // Locate first image input & image output feature in the Core ML model description
    NSString *inputName = nil;
    MLImageConstraint *inConstraint = nil;
    for (NSString *k in model.modelDescription.inputDescriptionsByName) {
        MLFeatureDescription *fd = model.modelDescription.inputDescriptionsByName[k];
        if (fd.type == MLFeatureTypeImage) {
            inputName = k;
            inConstraint = fd.imageConstraint;
            break;
        }
    }
    if (!inputName || !inConstraint) return NULL;

    NSError *err = nil;
    MLFeatureValue *inVal = [MLFeatureValue featureValueWithCGImage:srcImg
                                                         constraint:inConstraint
                                                            options:nil
                                                              error:&err];
    if (!inVal) return NULL;

    MLDictionaryFeatureProvider *provider =
        [[MLDictionaryFeatureProvider alloc] initWithDictionary:@{inputName : inVal} error:&err];
    if (!provider) return NULL;

    id<MLFeatureProvider> outProv = [model predictionFromFeatures:provider error:&err];
    if (!outProv) return NULL;

    for (NSString *k in model.modelDescription.outputDescriptionsByName) {
        MLFeatureDescription *fd = model.modelDescription.outputDescriptionsByName[k];
        if (fd.type == MLFeatureTypeImage) {
            MLFeatureValue *ov = [outProv featureValueForName:k];
            if (ov && ov.imageBufferValue) {
                CIImage *ci = [CIImage imageWithCVPixelBuffer:ov.imageBufferValue];
                return [_ciContext createCGImage:ci fromRect:ci.extent];
            }
        }
    }
    return NULL;
}

// ============================================================================
// Preview & Resumable Offline Batch Execution
// ============================================================================

- (void)previewTextureAtPath:(NSString *)inputPngPath
                     backend:(NSString *)backend
                   modelPath:(nullable NSString *)modelPath
                 scaleFactor:(NSInteger)scaleFactor
                  previewDir:(NSString *)previewDir
                  completion:(void (^)(NSDictionary<NSString *, id> *result))completion {
    dispatch_async(_workQueue, ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm createDirectoryAtPath:previewDir withIntermediateDirectories:YES attributes:nil error:nil];

        CGImageRef src = [self loadPNG:inputPngPath];
        if (!src) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(@{@"success" : @NO, @"error" : @"Could not decode input PNG."});
            });
            return;
        }

        CGImageRef upscaled = NULL;
        NSString *errMsg = nil;
        if ([backend isEqualToString:@"coreml"] && modelPath.length > 0) {
            NSError *err = nil;
            MLModelConfiguration *mlCfg = [MLModelConfiguration new];
            mlCfg.computeUnits = MLComputeUnitsAll;
            MLModel *model = [MLModel modelWithContentsOfURL:[NSURL fileURLWithPath:modelPath]
                                               configuration:mlCfg
                                                       error:&err];
            if (model) {
                upscaled = [self upscaleWithCoreML:src model:model];
            } else {
                errMsg = err.localizedDescription ?: @"Failed to load Core ML model.";
            }
        } else {
            upscaled = [self upscaleWithMetalFX:src scale:scaleFactor];
        }

        NSString *outPath = [previewDir stringByAppendingPathComponent:@"preview_after.png"];
        const NSInteger inW = (NSInteger)CGImageGetWidth(src);
        const NSInteger inH = (NSInteger)CGImageGetHeight(src);
        NSInteger outW = 0, outH = 0;
        BOOL saved = NO;
        if (upscaled) {
            outW = (NSInteger)CGImageGetWidth(upscaled);
            outH = (NSInteger)CGImageGetHeight(upscaled);
            saved = [self saveCGImage:upscaled toPNG:outPath];
            CGImageRelease(upscaled);
        }
        CGImageRelease(src);

        dispatch_async(dispatch_get_main_queue(), ^{
            if (saved) {
                completion(@{
                    @"success" : @YES,
                    @"beforePath" : inputPngPath,
                    @"afterPath" : outPath,
                    @"beforeWidth" : @(inW),
                    @"beforeHeight" : @(inH),
                    @"afterWidth" : @(outW),
                    @"afterHeight" : @(outH),
                });
            } else {
                completion(@{
                    @"success" : @NO,
                    @"error" : errMsg ?: @"Upscale preview failed.",
                });
            }
        });
    });
}

- (void)startBatchFromDumpDir:(NSString *)dumpDir
              replacementsDir:(NSString *)replacementsDir
                      backend:(NSString *)backend
                    modelPath:(nullable NSString *)modelPath
                  scaleFactor:(NSInteger)scaleFactor
                     progress:(nullable BeetleMetalUpscaleProgressBlock)progress
                   completion:(void (^)(NSDictionary<NSString *, id> *summary))completion {
    if (_running.exchange(true)) {
        completion(@{@"success" : @NO, @"error" : @"An Upscale Studio batch is already running."});
        return;
    }
    _cancelRequested.store(false);

    dispatch_async(_workQueue, ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm createDirectoryAtPath:replacementsDir withIntermediateDirectories:YES attributes:nil error:nil];

        // Load persistent resume cache manifest (so interrupted batches resume cleanly!)
        NSString *manifestPath = [replacementsDir stringByAppendingPathComponent:@".rewindbox_upscale_cache.json"];
        NSMutableDictionary<NSString *, NSString *> *cache = [NSMutableDictionary dictionary];
        NSData *mData = [NSData dataWithContentsOfFile:manifestPath];
        if (mData) {
            id parsed = [NSJSONSerialization JSONObjectWithData:mData options:0 error:nil];
            if ([parsed isKindOfClass:NSDictionary.class]) {
                [cache addEntriesFromDictionary:parsed];
            }
        }

        NSString *cacheSig = [NSString stringWithFormat:@"%@|%@|%ld",
                              backend ?: @"metalfx",
                              modelPath.lastPathComponent ?: @"",
                              (long)scaleFactor];

        MLModel *coremlModel = nil;
        if ([backend isEqualToString:@"coreml"] && modelPath.length > 0) {
            NSError *err = nil;
            MLModelConfiguration *mlCfg = [MLModelConfiguration new];
            mlCfg.computeUnits = MLComputeUnitsAll;
            coremlModel = [MLModel modelWithContentsOfURL:[NSURL fileURLWithPath:modelPath]
                                            configuration:mlCfg
                                                    error:&err];
            if (!coremlModel) {
                self->_running.store(false);
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(@{@"success" : @NO, @"error" : err.localizedDescription ?: @"Failed to load Core ML model."});
                });
                return;
            }
        }

        NSArray<NSString *> *allFiles = [fm contentsOfDirectoryAtPath:dumpDir error:nil];
        NSMutableArray<NSString *> *pngs = [NSMutableArray array];
        for (NSString *f in allFiles) {
            if ([f.pathExtension.lowercaseString isEqualToString:@"png"]) [pngs addObject:f];
        }
        [pngs sortUsingSelector:@selector(localizedStandardCompare:)];

        NSInteger total = (NSInteger)pngs.count;
        NSInteger processed = 0, skipped = 0, failed = 0;

        for (NSInteger i = 0; i < total; ++i) {
            if (self->_cancelRequested.load(std::memory_order_acquire)) break;
            NSString *fileName = pngs[i];
            NSString *inPath = [dumpDir stringByAppendingPathComponent:fileName];
            NSString *outPath = [replacementsDir stringByAppendingPathComponent:fileName];

            if ([cache[fileName] isEqualToString:cacheSig] && [fm fileExistsAtPath:outPath]) {
                skipped++;
            } else {
                @autoreleasepool {
                    CGImageRef src = [self loadPNG:inPath];
                    CGImageRef up = NULL;
                    if (src) {
                        up = coremlModel ? [self upscaleWithCoreML:src model:coremlModel]
                                         : [self upscaleWithMetalFX:src scale:scaleFactor];
                        CGImageRelease(src);
                    }
                    if (up && [self saveCGImage:up toPNG:outPath]) {
                        cache[fileName] = cacheSig;
                        processed++;
                    } else {
                        failed++;
                    }
                    if (up) CGImageRelease(up);
                }
            }

            // Persist resume checkpoint every 16 files
            if (((i + 1) % 16) == 0 || (i + 1) == total) {
                NSData *outJson = [NSJSONSerialization dataWithJSONObject:cache options:0 error:nil];
                if (outJson) [outJson writeToFile:manifestPath atomically:YES];
            }

            if (progress && (((i + 1) % 4) == 0 || (i + 1) == total)) {
                NSDictionary *ev = @{
                    @"event" : @"upscaleProgress",
                    @"done" : @(i + 1),
                    @"total" : @(total),
                    @"processed" : @(processed),
                    @"skipped" : @(skipped),
                    @"failed" : @(failed),
                    @"currentFile" : fileName,
                };
                dispatch_async(dispatch_get_main_queue(), ^{ progress(ev); });
            }
        }

        NSData *finalJson = [NSJSONSerialization dataWithJSONObject:cache options:0 error:nil];
        if (finalJson) [finalJson writeToFile:manifestPath atomically:YES];

        BOOL cancelled = self->_cancelRequested.load(std::memory_order_acquire);
        self->_running.store(false);
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(@{
                @"success" : @YES,
                @"cancelled" : @(cancelled),
                @"total" : @(total),
                @"processed" : @(processed),
                @"skipped" : @(skipped),
                @"failed" : @(failed),
            });
        });
    });
}

@end
