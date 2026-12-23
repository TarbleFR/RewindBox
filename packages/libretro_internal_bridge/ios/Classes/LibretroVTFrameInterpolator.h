#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

NS_ASSUME_NONNULL_BEGIN

/// Runtime-discovered iOS 26+ VideoToolbox Low-Latency Frame Interpolation
/// wrapper (VTLowLatencyFrameInterpolationConfiguration + VTFrameProcessor).
///
/// Uses CoreVideo IOSurface-backed CVPixelBuffers mapped zero-copy via
/// CVMetalTextureCache, and resolves VideoToolbox classes dynamically via
/// dlopen/NSClassFromString so iOS 18.0 deployment targets and CI links remain
/// clean without requiring hard linkage to VideoToolbox or CoreMedia.
@interface LibretroVTFrameInterpolator : NSObject

+ (BOOL)isAvailable;

- (nullable instancetype)initWithDevice:(id<MTLDevice>)device
                                  width:(NSUInteger)width
                                 height:(NSUInteger)height;

@property(nonatomic, readonly) NSUInteger width;
@property(nonatomic, readonly) NSUInteger height;

/// Zero-copy BGRA8 Metal texture backing the next input slot (write current
/// SDR frame here before calling interpolateNextFrameWithDtSec:).
- (nullable id<MTLTexture>)nextInputTexture;
/// Synthesized midpoint BGRA8 Metal texture after a successful interpolate call.
@property(nonatomic, readonly, nullable) id<MTLTexture> outputMidTexture;

/// Commits the current input slot as the latest frame and synthesizes the
/// midpoint frame between previous and current when at least two frames exist.
/// Returns YES when `outputMidTexture` holds a freshly interpolated frame.
- (BOOL)interpolateAfterCurrentUploadWithDtSec:(double)dtSec;

/// Resets temporal history (call after scene-cut, pause, resize, or bypass).
- (void)resetHistory;
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
