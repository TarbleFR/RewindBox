#import <Foundation/Foundation.h>
#include <simd/simd.h>

NS_ASSUME_NONNULL_BEGIN

/// Uniform block for Libretro's OLED HDR/EDR, GBA color correction, 2D sharp
/// scaling and Frame Interpolation presentation shaders (112 bytes).
typedef struct {
  simd_float4 sourceSize;   // w, h, 1/w, 1/h of logical picture texels
  simd_float4 outputSize;   // w, h, 1/w, 1/h of drawn viewport along picture axes
  simd_float2 uvOrigin;     // normalized source crop origin inside texture
  simd_float2 uvExtent;     // normalized source crop extent inside texture
  simd_float2 uvMin;        // half-texel clamp min
  simd_float2 uvMax;        // half-texel clamp max
  simd_float4 gradeA;       // x=gamma, y=contrast, z=saturation, w=unused
  simd_float4 gradeB;       // x=paperWhiteScale, y=peakScale, z=edrHeadroom, w=colorProfileId
  uint32_t flags;           // bit0=flipped, bit1=hdrEnabled, bit2=sharp2D, bit3=fiFlickerGuard, bit4=hd2dXbrz
  uint32_t frameCount;
  uint32_t pad[2];
} LibretroPostUniforms;

/// Parameters for the coarse/fine 8x8 optical flow block matchers (32 bytes).
typedef struct {
  uint32_t curW;
  uint32_t curH;
  uint32_t blockGridX;
  uint32_t blockGridY;
  uint32_t predGridX;
  uint32_t predGridY;
  uint32_t predStride;
  uint32_t flags;           // bit0=flickerGuard
} LibretroFiMatchParams;

/// Parameters for the MV upsample + scene-cut/flicker verdict kernel (32 bytes).
typedef struct {
  uint32_t mvW;
  uint32_t mvH;
  uint32_t blockGridX;
  uint32_t blockGridY;
  uint32_t flags;           // bit0=flickerGuard, bit1=hasPrev2
  uint32_t cutPercent;      // scene-cut threshold in percent (e.g. 35 for 2D, 45 standard)
  uint32_t pad[2];
} LibretroFiUpsampleParams;

/// Parameters for the adaptive luma pyramid kernel (32 bytes).
typedef struct {
  uint32_t srcW;
  uint32_t srcH;
  uint32_t colorW;
  uint32_t colorH;
  uint32_t fineW;
  uint32_t fineH;
  uint32_t coarseW;
  uint32_t coarseH;
} LibretroFiPyramidParams;

enum {
  LibretroPostFlagFlipped         = (1u << 0),
  LibretroPostFlagHdrEnabled      = (1u << 1),
  LibretroPostFlagSharp2D         = (1u << 2),
  LibretroPostFlagFiFlickerGuard  = (1u << 3),
  LibretroPostFlagHd2DXbrz        = (1u << 4),
};

/// Complete MSL 2.4 source containing:
/// - libretro_post_vertex
/// - libretro_post_present_frag (2D sharp-bilinear + GBA color profile + grading + HDR/EDR)
/// - libretro_fi_present_cut_frag (scene-cut / flicker fallback + grading + HDR/EDR)
/// - libretro_fi_luma_pyramid_comp (adaptive 1:1 / 1:2 / 1:4 pyramid for 2D & 3D)
/// - libretro_fi_block_match_coarse_comp
/// - libretro_fi_block_match_fine_comp
/// - libretro_fi_upsample_mv_comp (with 3-frame Nyquist 2D sprite flicker guard)
FOUNDATION_EXPORT NSString *LibretroPostShadersSource(void);

NS_ASSUME_NONNULL_END
