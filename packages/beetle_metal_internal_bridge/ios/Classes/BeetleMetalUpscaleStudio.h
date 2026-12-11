// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Offline HD Texture Upscale Studio for BeetleMetalCore & Beetle PSX HW.
// Supports Apple MetalFX Spatial (2x / 4x) and Core ML (.mlmodel / .mlmodelc / .mlpackage)
// super-resolution models (e.g. MIT Fast-SRGAN, Real-ESRGAN, Nomos2), with before/after
// preview, resumable batch processing, persistent cache, and direct output to Beetle's
// canonical texture replacement directory (Documents/Libretro/Saves/Beetle PSX HW).

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^BeetleMetalUpscaleProgressBlock)(NSDictionary<NSString *, id> *progress);

@interface BeetleMetalUpscaleStudio : NSObject

+ (instancetype)shared;

// Scan available dumped/replacement texture sets & imported Core ML models
- (NSDictionary<NSString *, id> *)scanDirectory:(NSString *)savesDir
                                       modelsDir:(NSString *)modelsDir;

// Import and compile a user-supplied .mlmodel, .mlmodelc, or .mlpackage into modelsDir
- (NSDictionary<NSString *, id> *)importModelAtPath:(NSString *)sourcePath
                                          modelsDir:(NSString *)modelsDir;

// Generate a before/after preview for a single texture file
- (void)previewTextureAtPath:(NSString *)inputPngPath
                     backend:(NSString *)backend   // @"metalfx" or @"coreml"
                   modelPath:(nullable NSString *)modelPath
                 scaleFactor:(NSInteger)scaleFactor
                  previewDir:(NSString *)previewDir
                  completion:(void (^)(NSDictionary<NSString *, id> *result))completion;

// Start or resume an offline batch upscale from dumpDir -> replacementsDir
- (void)startBatchFromDumpDir:(NSString *)dumpDir
              replacementsDir:(NSString *)replacementsDir
                      backend:(NSString *)backend
                    modelPath:(nullable NSString *)modelPath
                  scaleFactor:(NSInteger)scaleFactor
                     progress:(nullable BeetleMetalUpscaleProgressBlock)progress
                   completion:(void (^)(NSDictionary<NSString *, id> *summary))completion;

- (void)cancelBatch;
- (BOOL)isBatchRunning;

@end

NS_ASSUME_NONNULL_END
