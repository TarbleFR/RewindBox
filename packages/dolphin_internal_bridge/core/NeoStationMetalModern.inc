// NeoStation Apple Silicon Metal modernization (Metal 4 native on iOS 26 / A18 Pro + Metal 3 fallback):
// - Native Apple Metal 4 backend (MTL4CommandQueue, MTLResidencySet with GPU-tick deferred
//   unregistration, MTL4Compiler, MTL4ArgumentTable, pooled MTL4CommandAllocator/Buffer slots,
//   unified MTL4ComputeCommandEncoder for compute+blit, 4 MiB inline uniform ring, MTLSharedEvent)
// - Persistent per-game/OS MTLBinaryArchive pipeline cache (bounded, atomic save)
// - Safe CAMetalLayer configuration and nil-safe drawable acquisition
// - Apple MetalFX Spatial Upscaling (Metal 4 MTL4FXSpatialScaler + Metal 3 fallback)
// - Apple MetalFX Frame Interpolation (Metal 4 MTL4FXFrameInterpolator + Metal 3 fallback)
//   with clean-room MSL optical flow, GPU scene-cut fallback, and active-gameplay guardrails
// - Passive lock-free telemetry strictly separating native FPS from presented/interpolated FPS
// SPDX-License-Identifier: GPL-2.0-or-later

#ifndef NEOSTATION_METAL_MODERN_H
#define NEOSTATION_METAL_MODERN_H

#ifdef __OBJC__
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/QuartzCore.h>
#include <Availability.h>
#include <dispatch/dispatch.h>

#if (defined(__IPHONE_26_0) && (__IPHONE_OS_VERSION_MAX_ALLOWED >= __IPHONE_26_0)) || \
    (defined(__MAC_26_0) && (__MAC_OS_X_VERSION_MAX_ALLOWED >= __MAC_26_0))
#define DOL_HAS_METAL4_SDK 1
#else
#define DOL_HAS_METAL4_SDK 0
#endif

#include <atomic>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <functional>
#include <memory>
#include <mutex>
#include <shared_mutex>
#include <string>
#include <time.h>
#include <utility>
#include <vector>

#include "Common/CommonTypes.h"
#include "Common/MathUtil.h"
#include "VideoBackends/Metal/MRCHelpers.h"

namespace Metal
{
class Texture;

// ============================================================================
// Native Apple Metal 4 Core Runtime (iOS 26.0+ / MTLGPUFamilyMetal4)
// Automatically falls back to Metal 3 on older OS versions or non-Metal-4 GPUs.
// ============================================================================
bool Metal4Init(id<MTLDevice> device);
void Metal4Shutdown();
bool IsMetal4Active();

id Metal4CommandQueue();
id Metal4ResidencySet();
id Metal4Compiler();
id Metal4VsArgTable();
id Metal4FsArgTable();
id Metal4CsArgTable();
id Metal4TexCsArgTable();

// Native Metal 4 MSL shader compilation pool (3 async + 1 foreground MTL4Compiler slots)
// with 128-bit content-hash MTLLibrary deduplication cache and automatic Metal 3 fallback.
MRCOwned<id<MTLLibrary>> Metal4CompileLibraryFromMSL(id<MTLDevice> device,
                                                     const std::string& msl,
                                                     bool is_foreground,
                                                     NSError** out_error);
void Metal4RecordAotArchiveStats(bool hit, bool added, bool saved);
void Metal4RecordAotArchiveInit(u64 loaded_shards, u64 bytes, u64 failed_shards);
void Metal4ClearMslLibraryCache();
void Metal4TrimIdleCompilerResources();
bool Metal4ConsumeIdleTrimNeeded();

// Residency management: every buffer/texture used by Metal 4 encoders MUST be registered.
// Unregistration is deferred until the GPU signals completion of all in-flight command buffers,
// retaining the allocation alive in the meantime to prevent GPU page faults and UAFs.
void Metal4RegisterResource(id alloc);
void Metal4UnregisterResource(id alloc);
void Metal4AttachLayerResidencySet(CAMetalLayer* layer);
void Metal4CommitResidencyIfNeeded(bool force_removals = false, bool drain_all = false);

// Pooled (MTL4CommandAllocator, MTL4CommandBuffer) slot management and timeline sync.
int Metal4AcquireSlot(id* out_cb4, NSString* label);
void Metal4DiscardSlot(int slot_idx);
u64 Metal4CommitBatch(const int* slot_indices, size_t count, id<MTLDrawable> drawable,
                      std::function<void(bool had_error, double gpu_start, double gpu_end)> on_done,
                      id wait_shared_event = nil, u64 wait_value = 0,
                      id signal_extra_shared_event = nil, u64 signal_extra_value = 0,
                      bool sample_gpu = true);
u64 Metal4LastSubmittedTick();
u64 Metal4CompletedTick();
void Metal4WaitTick(u64 target_tick);
void Metal4WaitIdle();

// 4 MiB shared write-combined resident inline uniform ring replacing setVertexBytes/setFragmentBytes/setBytes.
std::pair<u64, void*> Metal4AllocateInline(u32 size, u32 align = 16);

// Converts a Metal 3 MTLRenderPassDescriptor into a reusable MTL4RenderPassDescriptor,
// creates a MTL4RenderCommandEncoder, and emits targeted pass-entry consumer barriers
// (preserving Vertex/Tiler overlap with prior Fragment shading when vertex_after_stages == 0).
MRCOwned<id> Metal4CreateRenderEncoder(id cb4, MTLRenderPassDescriptor* m3_desc,
                                       id<MTLBuffer> visibility_buffer, NSString* label = nil,
                                       u32 after_stages_for_vertex = 0,
                                       u32 after_stages_for_fragment = 0,
                                       u32 render_target_width = 0,
                                       u32 render_target_height = 0,
                                       bool fs_device_visibility = true);
// Fast-path encoder creation from a persistent Framebuffer-owned MTL4RenderPassDescriptor
// (zero per-pass descriptor copying).
MRCOwned<id> Metal4CreateRenderEncoderDirect(id cb4, id d4, id<MTLBuffer> visibility_buffer,
                                             NSString* label = nil,
                                             u32 after_stages_for_vertex = 0,
                                             u32 after_stages_for_fragment = 0,
                                             u32 render_target_width = 0,
                                             u32 render_target_height = 0,
                                             bool fs_device_visibility = true);

// Lock-free Metal 4 diagnostic counters (zero locks on hot path; sampled at 2 Hz).
enum class Metal4ComputeKind : u8
{
  BlitTexCopy = 0,
  BlitDownload = 1,
  BlitUpload = 2,
  ComputeDispatch = 3,
};

enum class Metal4RenderPassKind : u8
{
  Efb3D = 0,
  EfbCopy = 1,
  UtilityOther = 2,
  Present = 3,
};

enum class Metal4GpuPassStage : u8
{
  Efb3DDiscard = 0,
  Efb3DOpaque = 1,
  EfbCopy = 2,
  UtilityOther = 3,
  BlitCompute = 4,
  Present = 5,
  Count = 6,
};

int Metal4BeginPassTimestamp(int slot_idx, id cb4);
void Metal4EndPassTimestamp(int slot_idx, id cb4, int token, Metal4GpuPassStage stage);
void Metal4RecordComputePass(Metal4ComputeKind kind = Metal4ComputeKind::ComputeDispatch);
void Metal4RecordBarrier(bool device_vis = true);
void Metal4RecordDrawCall();
void Metal4RecordDrawCalls(u32 count);
void Metal4RecordRenderPassDetails(Metal4RenderPassKind kind, u32 fbfetch_draws,
                                   u32 alpha_discard_draws);
void Metal4RecordAlphaDiscardKind(u32 tex_draws, u32 ras_draws, u32 other_draws);
void Metal4RecordUberDraws(u32 uber_draws);
void Metal4RecordHalfTexShaderCompile(bool ok, bool had_warn);
void Metal4RecordHalfColorShaderCompile(bool ok, bool skipped);
void Metal4RecordHalfFbfetchShaderCompile(bool ok);
bool Metal4RaceTraceActive();
void Metal4RaceTraceLog(const char* fmt, ...) __attribute__((format(printf, 1, 2)));
void Metal4RaceTraceLogPass(int slot_idx, int ts_tok, const char* fmt, ...)
    __attribute__((format(printf, 3, 4)));
void Metal4RaceTraceOnFrameEnd(u32 rp_efb_3d, u32 rp_efb_copy, u32 dc_fbfetch,
                               u32 dc_alpha_discard);
void Metal4RecordEfbTextureInfo(bool is_depth, int compression_type, int gpu_opt, u64 usage,
                                u64 storage_mode, u64 tex_type);
void Metal4RecordCpuEncodeUs(u64 encode_us);
void Metal4RecordCpuGpuSyncWaitNs(u64 wait_ns);
u64 Metal4ThreadSyncWaitNs();
void Metal4RecordPassTraits(bool depth_free, bool is_clear, u32 rt_w, u32 rt_h, u32 fb_w,
                            u32 fb_h);
void Metal4RecordSelfHealSplit();

// Safe CAMetalLayer helpers: avoid redundant CoreAnimation surface reconfigurations
// when device, pixel format, and drawable size already match.
bool LayerMatchesConfiguration(CAMetalLayer* layer, id<MTLDevice> device, MTLPixelFormat format,
                               CGSize drawable_size);
void ConfigureLayer(CAMetalLayer* layer, id<MTLDevice> device, MTLPixelFormat format,
                    CGSize drawable_size);
MRCOwned<id<CAMetalDrawable>> NextDrawable(CAMetalLayer* layer);

// Thread-safe background submission gate & GPU drain: prevents iOS
// kIOGPUCommandBufferCallbackErrorBackgroundExecutionNotPermitted kills when
// the app transitions to the background (including during NetPlay or FrameGen).
bool IsBackgrounded();
bool CommitCommandBuffer(id<MTLCommandBuffer> cmdbuf, bool secondary_queue = false);
bool CommitCommandBufferWithActions(
    id<MTLCommandBuffer> cmdbuf, bool secondary_queue, id<MTLDrawable> drawable,
    bool use_present_drawable,
    const std::function<void(id<MTLCommandBuffer>)>& on_before_commit = {});
void SetBackgrounded(bool backgrounded);
void EnsureLifecycleObservers();
void ShutdownLifecycleObservers();

// Persistent MTLBinaryArchive backing ObjectCache pipeline compilation.
class PipelineBinaryArchive
{
public:
  PipelineBinaryArchive();
  ~PipelineBinaryArchive();

  void Initialize(id<MTLDevice> device, const std::string& game_id);
  void Shutdown();

  MRCOwned<id<MTLRenderPipelineState>>
  CreateRenderPipeline(id<MTLDevice> device, MTLRenderPipelineDescriptor* desc,
                       MTLRenderPipelineReflection** out_reflection, NSError** out_error);
  MRCOwned<id<MTLComputePipelineState>>
  CreateComputePipeline(id<MTLDevice> device, MTLComputePipelineDescriptor* desc,
                        MTLComputePipelineReflection** out_reflection, NSError** out_error);

private:
  struct ArchiveState;
  std::mutex m_state_mtx;
  std::shared_ptr<ArchiveState> m_state;
  id m_memory_observer = nullptr;
};

// Native Apple MetalFX Spatial Upscaler (iOS 16+, weak-linked).
class MetalFXSpatialUpscaler
{
public:
  MetalFXSpatialUpscaler();
  ~MetalFXSpatialUpscaler();

  static bool IsSupported(id<MTLDevice> device);

  // Encodes spatial upscaling from src_tex (src_rect on src_layer) into a reusable
  // private output texture sized for dst_rect (clamped to [1.05x, 3.0x] enlargement).
  // Returns a reusable Texture wrapping a 1-slice 2DArray view of the output texture,
  // or nullptr if upscaling does not apply / failed.
  const Texture* Encode(id<MTLDevice> device, id<MTLCommandBuffer> cmdbuf,
                        id<MTLTexture> src_mtl, const MathUtil::Rectangle<int>& src_rect,
                        u32 src_layer, const MathUtil::Rectangle<int>& dst_rect,
                        MathUtil::Rectangle<int>* out_src_rect);

  // Metal 4 path: encodes MTL4FXSpatialScaler directly into an active MTL4CommandBuffer.
  const Texture* Encode4(id<MTLDevice> device, id cb4, id<MTLTexture> src_mtl,
                         const MathUtil::Rectangle<int>& src_rect, u32 src_layer,
                         const MathUtil::Rectangle<int>& dst_rect,
                         MathUtil::Rectangle<int>* out_src_rect);

  void ReleaseResources();

private:
  bool EnsureScaler(id<MTLDevice> device, u32 in_w, u32 in_h, u32 out_w, u32 out_h,
                    MTLPixelFormat format, bool use_metal4);

  MRCOwned<id> m_scaler;
  MRCOwned<id<MTLFence>> m_fence;
  MRCOwned<id<MTLTexture>> m_in_tex;
  MRCOwned<id<MTLTexture>> m_out_tex;
  std::unique_ptr<Texture> m_out_wrapper;
  u32 m_in_w = 0;
  u32 m_in_h = 0;
  u32 m_out_w = 0;
  u32 m_out_h = 0;
  MTLPixelFormat m_format = MTLPixelFormatInvalid;
  bool m_is_metal4 = false;
  id m_memory_observer = nullptr;
  std::atomic<bool> m_memory_warning{false};
};

// Native Apple MetalFX Frame Interpolation (iOS 26.0+, Metal 3 MTLCommandBuffer)
// with lightweight 1/4-res GPU block-matching optical flow, scene-cut guard,
// fullscreen copy pipeline, and thermal/power/GPU-overload/memory backoffs.
class MetalFXFrameInterpolator
{
public:
  MetalFXFrameInterpolator();
  ~MetalFXFrameInterpolator();

  static bool IsSupported(id<MTLDevice> device);

  // Returns true if frame interpolation is enabled, supported, and within thermal/power/memory limits.
  bool ShouldUseOffscreenTarget(id<MTLDevice> device, bool enabled);

  // Ensures history/work textures for the current backbuffer size and returns the current
  // 2D history texture for Dolphin's final present render pass.
  id<MTLTexture> BeginFrame(id<MTLDevice> device, u32 width, u32 height, MTLPixelFormat format);

  // Encodes a GPU-only MTLEvent wait on Dolphin's PostProcessing command buffer so it never
  // overwrites m_history[m_slot] while the dedicated FrameGen queue is still reading it.
  // Dolphin's 4x EFB/XFB command buffer was already flushed earlier and overlaps freely.
  void EncodeWaitForSlotReady(id<MTLCommandBuffer> render_cb);

  // Encodes an MTLEvent signal on Dolphin's PostProcessing command buffer right before commit
  // so the dedicated FrameGen queue waits strictly for the finished m_history[m_slot] frame.
  u64 EncodeSignalForHandoff(id<MTLCommandBuffer> render_cb);

  // Metal 4 handoff helpers (MTLSharedEvent on queue4 <-> m_fg_queue4).
  bool IsUsingMetal4() const { return m_use_metal4; }
  bool GetWaitForSlotReady4(id* out_shared_event, u64* out_wait_value);
  bool GetSignalForHandoff4(id* out_shared_event, u64* out_signal_value);

  // Encodes presentation for the just-rendered native frame on a dedicated concurrent
  // command queue (Metal 4 m_fg_queue4 or Metal 3 m_fg_queue) synchronized with the render queue:
  // - Overlaps optical flow + MetalFX compute with Dolphin's next frame instead of
  //   serializing Dolphin's render queue.
  // - Gates activation on active native emulation speed headroom and exponential cooldown so
  //   FrameGen never steals GPU cycles during shader compilation or below-target gameplay.
  // - Acquires CAMetalDrawables completely outside layer_mtx so follow-ups never stall Dolphin.
  bool EncodePresentOnDedicatedCmdBuf(id<MTLDevice> device, CAMetalLayer* layer,
                                      bool use_present_drawable, bool metalfx_upscaled,
                                      u64 handoff_signal_value, bool* out_interpolated);

  void ResetHistory();
  void ReleaseResources();

private:
  bool EnsureShaders(id<MTLDevice> device, MTLPixelFormat format);
  bool EnsureResources(id<MTLDevice> device, u32 width, u32 height, MTLPixelFormat format);
  bool EncodeCopyToDrawable(id<MTLCommandBuffer> cmdbuf, id<MTLTexture> primary_tex,
                            id<MTLTexture> fallback_tex, id<MTLBuffer> cut_flag_buf,
                            id<MTLTexture> dst_drawable_tex);
  void EncodeLumaPyramid(id<MTLCommandBuffer> cmdbuf, u32 slot);
  void EncodeMotionSearch(id<MTLCommandBuffer> cmdbuf, u32 curr_slot, u32 prev_slot);
  void EnsureLayerResidency4(CAMetalLayer* layer);
  int AcquireFGSlot4(id* out_cb4, NSString* label);
  void EncodeLumaAndMotion4(id cb4, int slot_idx, u32 curr_slot, u32 prev_slot,
                            bool build_prev_luma, bool do_motion);
  bool EncodeCopyToDrawable4(id cb4, id fs_tbl, id<MTLTexture> primary_tex,
                             id<MTLTexture> fallback_tex, id<MTLBuffer> cut_flag_buf,
                             id<MTLTexture> dst_drawable_tex);
  bool EncodePresentOnDedicatedCmdBuf4(id<MTLDevice> device, CAMetalLayer* layer,
                                       bool metalfx_upscaled, u64 handoff_signal_value,
                                       bool* out_interpolated);
  struct SharedMetrics;
  struct FGWorkCompletedState
  {
    std::shared_ptr<SharedMetrics> metrics;
    MRCOwned<id<MTLBuffer>> cut_buf;
    bool measure_ema = false;
  };
  static void AttachFGWorkCompletedHandler(id<MTLCommandBuffer> cb,
                                           std::shared_ptr<FGWorkCompletedState> ccap);
  static void AttachFGWorkFeedbackHandler4(id opts4, std::shared_ptr<FGWorkCompletedState> ccap);

  void EnterBackoffCooldown(bool defer_release = false);

  MRCOwned<id> m_interpolator;
  MRCOwned<id<MTLFence>> m_fi_fence;
  MRCOwned<id<MTLCommandQueue>> m_fg_queue;
  MRCOwned<id<MTLEvent>> m_render_done_event;
  MRCOwned<id<MTLEvent>> m_fg_read_done_event;

  // Metal 4 dedicated FrameGen queue, pooled slots, argument tables, and shared events.
  static constexpr int kFGSlotCount4 = 3;
  struct FGSlot4
  {
    MRCOwned<id> allocator;
    MRCOwned<id> cmdbuf;
    u64 tick = 0;
  };
  bool m_use_metal4 = false;
  MRCOwned<id> m_fg_queue4;
  MRCOwned<id> m_fg_layer_rs4;
  MRCOwned<id> m_render_done_shared_event4;
  MRCOwned<id> m_fg_read_done_shared_event4;
  MRCOwned<id> m_fg_timeline_event4;
  FGSlot4 m_fg_slots4[kFGSlotCount4];
  int m_fg_slot_cursor4 = 0;
  MRCOwned<id> m_fg_followup_alloc4;
  MRCOwned<id> m_fg_followup_cb4;
  MRCOwned<id> m_fg_cs_tbl4;
  MRCOwned<id> m_fg_fs_tbl4;
  MRCOwned<id> m_fg_followup_fs_tbl4;
  MRCOwned<id<MTLBuffer>> m_fg_params_buf4;
  u8* m_fg_params_ptr4 = nullptr;

  u64 m_render_done_seq = 0;
  MRCOwned<id<MTLTexture>> m_history[2];
  MRCOwned<id<MTLTexture>> m_half_color[2];
  MRCOwned<id<MTLTexture>> m_mid_tex;
  MRCOwned<id<MTLTexture>> m_depth_tex;
  MRCOwned<id<MTLTexture>> m_motion_tex;
  MRCOwned<id<MTLTexture>> m_luma4[2];
  MRCOwned<id<MTLTexture>> m_luma16[2];
  MRCOwned<id<MTLBuffer>> m_coarse_mv;
  MRCOwned<id<MTLBuffer>> m_fine_mv;
  MRCOwned<id<MTLBuffer>> m_cut_counter;
  MRCOwned<id<MTLBuffer>> m_scene_cut_flag[2];

  MRCOwned<id<MTLComputePipelineState>> m_pso_luma;
  MRCOwned<id<MTLComputePipelineState>> m_pso_match_coarse;
  MRCOwned<id<MTLComputePipelineState>> m_pso_match_fine;
  MRCOwned<id<MTLComputePipelineState>> m_pso_upsample_mv;
  MRCOwned<id<MTLRenderPipelineState>> m_pso_copy;
  MRCOwned<id<MTLRenderPipelineState>> m_pso_copy_cut;
  MTLPixelFormat m_copy_format = MTLPixelFormatInvalid;
  bool m_shaders_failed = false;

  u32 m_width = 0;
  u32 m_height = 0;
  u32 m_interp_w = 0;
  u32 m_interp_h = 0;
  u32 m_mv_w = 0;
  u32 m_mv_h = 0;
  u32 m_coarse_bx = 0;
  u32 m_coarse_by = 0;
  u32 m_fine_bx = 0;
  u32 m_fine_by = 0;
  MTLPixelFormat m_format = MTLPixelFormatInvalid;

  u32 m_slot = 0;
  bool m_has_prev = false;
  bool m_luma_valid[2] = {false, false};
  bool m_reset_next = true;
  bool m_frame_active = false;
  double m_last_native_time = 0.0;
  u32 m_consec_overloads = 0;
  u32 m_consec_slow_native = 0;
  u32 m_consec_healthy = 0;
  u32 m_consec_nil_drawables = 0;
  u32 m_backoff_tier = 0;
  u32 m_backoff_frames = 0;
  bool m_pending_release = false;
  u64 m_last_seen_ema_gen = 0;

  struct SharedMetrics
  {
    std::atomic<int> inflight{0};
    std::atomic<double> ema_gpu_ms{0.0};
    std::atomic<u64> ema_gen{0};
    std::atomic<bool> last_cut{false};
    std::atomic<bool> gpu_failed{false};
    std::atomic<bool> background_release{false};
    std::atomic<u64> followup_gen{0};
    std::atomic<bool> shutdown{false};
    // Serializes CAMetalLayer nextDrawable calls between the video thread and m_present_queue
    // (m_present_queue uses try_to_lock so it never blocks the video thread).
    std::mutex drawable_mtx;
    // Guarded by layer_mtx (microsecond critical section around FG queue commits only;
    // NEVER held across blocking NextDrawable calls).
    u64 fg_read_done_seq = 0;
    u64 slot_busy_val[2] = {0, 0};
    u64 fg_timeline_seq4 = 0;
    u64 fg_followup_tick4 = 0;
    MRCOwned<id> fg_timeline_event4;
    std::mutex layer_mtx;
  };
  std::shared_ptr<SharedMetrics> m_metrics;
  dispatch_queue_t m_present_queue = nullptr;

  id m_memory_observer = nullptr;
  std::atomic<bool> m_memory_warning{false};
};

}  // namespace Metal

#endif  // __OBJC__

#pragma GCC visibility push(default)
extern "C" {
void neostation_dolphin_record_present_metrics(bool interpolated, bool metalfx_upscaling,
                                               bool frame_gen_active);
void neostation_dolphin_reset_present_metrics(void);
void neostation_dolphin_present_metrics_snapshot(double* presented_fps, double* interpolated_fps,
                                                 bool* metalfx_upscaling, bool* frame_gen_active);
void neostation_dolphin_metal_set_backgrounded(int32_t backgrounded);
bool neostation_dolphin_is_metal4_active(void);
}
#pragma GCC visibility pop

#endif  // NEOSTATION_METAL_MODERN_H

#ifdef NEOSTATION_METAL_MODERN_IMPLEMENTATION

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#if __has_include(<MetalFX/MetalFX.h>)
#import <MetalFX/MetalFX.h>
#endif
#import <TargetConditionals.h>

#include <dlfcn.h>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstring>
#include <deque>
#include <thread>
#include <unordered_map>
#include <vector>

#include "Common/FileUtil.h"
#include "Common/Logging/Log.h"
#include "Core/System.h"
#include "VideoBackends/Metal/MTLObjectCache.h"
#include "VideoBackends/Metal/MTLTexture.h"
#include "VideoBackends/Metal/MTLUtil.h"
#include "VideoCommon/PerformanceMetrics.h"

// ============================================================================
// Runtime MetalFX Protocol Declarations (compatible with Xcode 16.4 & 26.3 SDK)
// ============================================================================
#if __has_include(<MetalFX/MTLFXFrameInterpolator.h>)
using DOLFrameInterpolatorDescClass = MTLFXFrameInterpolatorDescriptor;
#define DOL_FI_PROTO id<MTLFXFrameInterpolator>
#else
@protocol DOLMTLFXFrameInterpolatorBase <NSObject>
@property(nonatomic, readonly) MTLTextureUsage colorTextureUsage;
@property(nonatomic, readonly) MTLTextureUsage outputTextureUsage;
@property(nonatomic, readonly) MTLTextureUsage depthTextureUsage;
@property(nonatomic, readonly) MTLTextureUsage motionTextureUsage;
@property(nonatomic, retain) id<MTLTexture> colorTexture;
@property(nonatomic, retain) id<MTLTexture> prevColorTexture;
@property(nonatomic, retain) id<MTLTexture> depthTexture;
@property(nonatomic, retain) id<MTLTexture> motionTexture;
@property(nonatomic, retain) id<MTLTexture> outputTexture;
@property(nonatomic) float motionVectorScaleX;
@property(nonatomic) float motionVectorScaleY;
@property(nonatomic) float deltaTime;
@property(nonatomic) float nearPlane;
@property(nonatomic) float farPlane;
@property(nonatomic) float fieldOfView;
@property(nonatomic) float aspectRatio;
@property(nonatomic) float jitterOffsetX;
@property(nonatomic) float jitterOffsetY;
@property(nonatomic, getter=isDepthReversed) BOOL depthReversed;
@property(nonatomic) BOOL shouldResetHistory;
@end

@protocol DOLMTLFXFrameInterpolator <DOLMTLFXFrameInterpolatorBase>
- (void)encodeToCommandBuffer:(id<MTLCommandBuffer>)commandBuffer;
@end

@interface DOLMTLFXFrameInterpolatorDescriptor : NSObject
@property(nonatomic) MTLPixelFormat colorTextureFormat;
@property(nonatomic) MTLPixelFormat outputTextureFormat;
@property(nonatomic) MTLPixelFormat depthTextureFormat;
@property(nonatomic) MTLPixelFormat motionTextureFormat;
@property(nonatomic) NSUInteger inputWidth;
@property(nonatomic) NSUInteger inputHeight;
@property(nonatomic) NSUInteger outputWidth;
@property(nonatomic) NSUInteger outputHeight;
+ (BOOL)supportsDevice:(id<MTLDevice>)device;
- (id<DOLMTLFXFrameInterpolator>)newFrameInterpolatorWithDevice:(id<MTLDevice>)device;
@end
using DOLFrameInterpolatorDescClass = DOLMTLFXFrameInterpolatorDescriptor;
#define DOL_FI_PROTO id<DOLMTLFXFrameInterpolator>
#endif

namespace
{
// Passive sliding-window presentation telemetry (lock-free read via spin/mutex-free window)
struct PresentMetricsState
{
  std::mutex mtx;
  double window_start_s = 0.0;
  u32 window_presented = 0;
  u32 window_interpolated = 0;
  std::atomic<double> presented_fps{0.0};
  std::atomic<double> interpolated_fps{0.0};
  std::atomic<bool> metalfx_upscaling{false};
  std::atomic<bool> frame_gen_active{false};
};

PresentMetricsState& GetPresentMetrics()
{
  static PresentMetricsState state;
  return state;
}

void EnsureMetalFXLoaded()
{
  static std::once_flag once;
  std::call_once(once, [] {
    dlopen("/System/Library/Frameworks/MetalFX.framework/MetalFX", RTLD_LAZY | RTLD_LOCAL);
  });
}

std::string SanitizeCacheToken(const std::string& raw)
{
  std::string out;
  out.reserve(raw.size());
  for (unsigned char c : raw)
  {
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' ||
        c == '-')
    {
      out.push_back(static_cast<char>(c));
    }
    else if (c == ' ' || c == '.')
    {
      out.push_back('_');
    }
  }
  return out.empty() ? "default" : out;
}

bool IsThermalOrPowerConstrained()
{
  NSProcessInfo* info = [NSProcessInfo processInfo];
  if ([info isLowPowerModeEnabled])
    return true;
  return [info thermalState] >= NSProcessInfoThermalStateSerious;
}

// Clean-room MSL shaders for lightweight 1/4-res optical flow + fullscreen copy
static constexpr const char* kFrameGenMSL = R"MSL(
#include <metal_stdlib>
using namespace metal;

struct FGMatchParams {
  uint2 cur_size;
  uint2 block_grid;
  uint2 pred_grid;
  uint pred_stride;
  uint pad0;
};

struct FGCopyOut {
  float4 pos [[position]];
  float2 uv;
};

vertex FGCopyOut dol_fg_copy_vertex(uint vid [[vertex_id]]) {
  FGCopyOut o;
  float2 p = float2((vid == 1u) ? 3.0f : -1.0f, (vid == 2u) ? 3.0f : -1.0f);
  o.pos = float4(p, 0.0f, 1.0f);
  o.uv = float2((p.x + 1.0f) * 0.5f, (1.0f - p.y) * 0.5f);
  return o;
}

fragment half4 dol_fg_copy_fragment(
    FGCopyOut in [[stage_in]],
    texture2d<half, access::sample> primary_tex [[texture(0)]]) {
  constexpr sampler pt(coord::normalized, address::clamp_to_edge, filter::nearest);
  return primary_tex.sample(pt, in.uv);
}

fragment half4 dol_fg_copy_cut_fragment(
    FGCopyOut in [[stage_in]],
    texture2d<half, access::sample> mid_tex [[texture(0)]],
    texture2d<half, access::sample> native_tex [[texture(1)]],
    constant uint* scene_cut [[buffer(0)]]) {
  constexpr sampler pt(coord::normalized, address::clamp_to_edge, filter::nearest);
  constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);
  if (scene_cut[0] != 0u) {
    return native_tex.sample(pt, in.uv);
  }
  return mid_tex.sample(lin, in.uv);
}

// Single-pass 1/2 color + 1/4 and 1/16 luminance pyramid using hardware bilinear 2x2 taps.
kernel void dol_fg_luma_pyramid(
    texture2d<half, access::sample> src [[texture(0)]],
    texture2d<half, access::write> dst4 [[texture(1)]],
    texture2d<half, access::write> dst16 [[texture(2)]],
    texture2d<half, access::write> dst_half [[texture(3)]],
    uint2 gid [[thread_position_in_grid]],
    uint2 tid [[thread_position_in_threadgroup]]) {
  threadgroup half sh[16][16];
  constexpr sampler lin(coord::pixel, address::clamp_to_edge, filter::linear);
  uint qw = dst4.get_width();
  uint qh = dst4.get_height();
  uint2 cg = min(gid, uint2(max(qw, 1u) - 1u, max(qh, 1u) - 1u));
  float2 base = float2(cg * 4u);
  half4 s00 = src.sample(lin, base + float2(1.0f, 1.0f));
  half4 s10 = src.sample(lin, base + float2(3.0f, 1.0f));
  half4 s01 = src.sample(lin, base + float2(1.0f, 3.0f));
  half4 s11 = src.sample(lin, base + float2(3.0f, 3.0f));
  uint hw = dst_half.get_width();
  uint hh = dst_half.get_height();
  uint2 hbase = gid * 2u;
  if (hbase.x < hw && hbase.y < hh) {
    dst_half.write(half4(s00.rgb, 1.0h), hbase);
    if (hbase.x + 1u < hw) dst_half.write(half4(s10.rgb, 1.0h), hbase + uint2(1u, 0u));
    if (hbase.y + 1u < hh) dst_half.write(half4(s01.rgb, 1.0h), hbase + uint2(0u, 1u));
    if (hbase.x + 1u < hw && hbase.y + 1u < hh) dst_half.write(half4(s11.rgb, 1.0h), hbase + uint2(1u, 1u));
  }
  half3 sum = s00.rgb + s10.rgb + s01.rgb + s11.rgb;
  half y = dot(sum, half3(0.07475h, 0.14675h, 0.0285h));
  if (gid.x < qw && gid.y < qh) {
    dst4.write(half4(y, 0.0h, 0.0h, 0.0h), gid);
  }
  sh[tid.y][tid.x] = y;
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if ((tid.x & 3u) == 0u && (tid.y & 3u) == 0u) {
    uint2 g16 = gid >> 2u;
    if (g16.x < dst16.get_width() && g16.y < dst16.get_height()) {
      half4 acc = half4(sh[tid.y][tid.x], sh[tid.y][tid.x + 1], sh[tid.y][tid.x + 2], sh[tid.y][tid.x + 3])
                + half4(sh[tid.y + 1][tid.x], sh[tid.y + 1][tid.x + 1], sh[tid.y + 1][tid.x + 2], sh[tid.y + 1][tid.x + 3])
                + half4(sh[tid.y + 2][tid.x], sh[tid.y + 2][tid.x + 1], sh[tid.y + 2][tid.x + 2], sh[tid.y + 2][tid.x + 3])
                + half4(sh[tid.y + 3][tid.x], sh[tid.y + 3][tid.x + 1], sh[tid.y + 3][tid.x + 2], sh[tid.y + 3][tid.x + 3]);
      half y16 = (acc.x + acc.y + acc.z + acc.w) * 0.0625h;
      dst16.write(half4(y16, 0.0h, 0.0h, 0.0h), g16);
    }
  }
}

// Coarse 8x8 block matcher at 1/16 res: 16x16 threads search [-8, +7] (= [-128, +112] full-res px).
kernel void dol_fg_block_match_coarse(
    texture2d<half, access::read> cur [[texture(0)]],
    texture2d<half, access::read> prev [[texture(1)]],
    constant FGMatchParams& p [[buffer(0)]],
    device float2* out_mv [[buffer(1)]],
    uint2 b [[threadgroup_position_in_grid]],
    uint2 t [[thread_position_in_threadgroup]],
    uint li [[thread_index_in_threadgroup]],
    uint sl [[thread_index_in_simdgroup]],
    uint sg [[simdgroup_index_in_threadgroup]],
    uint sg_count [[simdgroups_per_threadgroup]]) {
  if (b.x >= p.block_grid.x || b.y >= p.block_grid.y) return;

  threadgroup half blk[64];
  threadgroup half win[24 * 24];
  threadgroup uint sg_best[16];
  threadgroup float sg_zsad[16];

  int W = int(p.cur_size.x);
  int H = int(p.cur_size.y);
  int2 orig = int2(b) * 8;

  float zdiff = 0.0f;
  if (li < 64u) {
    int2 cpos = clamp(orig + int2(int(li & 7u), int(li >> 3u)), int2(0), int2(W - 1, H - 1));
    half cval = cur.read(uint2(cpos)).r;
    blk[li] = cval;
    zdiff = float(abs(cval - prev.read(uint2(cpos)).r));
  }
  float z_sg = simd_sum(zdiff);
  if (sl == 0u) sg_zsad[sg] = z_sg;

  for (uint k = li; k < 576u; k += 256u) {
    int wy = int(k / 24u);
    int wx = int(k - uint(wy) * 24u);
    int2 qpos = clamp(orig + int2(wx - 8, wy - 8), int2(0), int2(W - 1, H - 1));
    win[k] = prev.read(uint2(qpos)).r;
  }

  threadgroup_barrier(mem_flags::mem_threadgroup);

  half4 acc = half4(0.0h);
  int base = int(t.y) * 24 + int(t.x);
  for (int y = 0; y < 8; ++y) {
    int bi = y * 8;
    int wi = base + y * 24;
    acc += abs(half4(blk[bi], blk[bi + 1], blk[bi + 2], blk[bi + 3])
             - half4(win[wi], win[wi + 1], win[wi + 2], win[wi + 3]))
         + abs(half4(blk[bi + 4], blk[bi + 5], blk[bi + 6], blk[bi + 7])
             - half4(win[wi + 4], win[wi + 5], win[wi + 6], win[wi + 7]));
  }
  float sad = float(acc.x + acc.y + acc.z + acc.w);
  uint key = (as_type<uint>(sad) & ~0x3FFu) | (t.y << 5u) | t.x;
  key = simd_min(key);
  if (sl == 0u) sg_best[sg] = key;

  threadgroup_barrier(mem_flags::mem_threadgroup);

  if (sg == 0u) {
    uint k2 = simd_min(sl < sg_count ? sg_best[sl] : 0xFFFFFFFFu);
    float zsad = simd_sum(sl < sg_count ? sg_zsad[sl] : 0.0f);
    if (sl == 0u) {
      int dx = int(k2 & 31u) - 8;
      int dy = int((k2 >> 5u) & 31u) - 8;
      float best = as_type<float>(k2 & ~0x3FFu);
      int2 vec = int2(dx, dy);
      if (zsad <= best * 1.04f + 0.08f) {
        vec = int2(0);
      }
      out_mv[b.y * p.block_grid.x + b.x] = float2(vec);
    }
  }
}

// Fine 8x8 block matcher at 1/4 res: 8x8 threads (64 = 2 SIMD groups on Apple GPU) refine [-4, +3]
// (= [-16, +12] full-res px, 2x coarse grid spacing) around upsampled coarse prediction.
// 4.0x fewer ALU candidates and 2.25x fewer window loads than a 16x16 fine search.
kernel void dol_fg_block_match_fine(
    texture2d<half, access::read> cur [[texture(0)]],
    texture2d<half, access::read> prev [[texture(1)]],
    constant FGMatchParams& p [[buffer(0)]],
    device const float2* pred [[buffer(1)]],
    device float2* out_mv [[buffer(2)]],
    device atomic_uint* cut_blocks [[buffer(3)]],
    uint2 b [[threadgroup_position_in_grid]],
    uint2 t [[thread_position_in_threadgroup]],
    uint li [[thread_index_in_threadgroup]],
    uint sl [[thread_index_in_simdgroup]],
    uint sg [[simdgroup_index_in_threadgroup]],
    uint sg_count [[simdgroups_per_threadgroup]]) {
  if (b.x >= p.block_grid.x || b.y >= p.block_grid.y) return;

  threadgroup half blk[64];
  threadgroup half win[16 * 16];
  threadgroup uint sg_best[4];
  threadgroup float sg_zsad[4];

  int W = int(p.cur_size.x);
  int H = int(p.cur_size.y);
  int2 orig = int2(b) * 8;
  int2 pred_off = int2(0);
  if (p.pred_grid.x > 0u && p.pred_grid.y > 0u) {
    uint2 pb = min(b / max(p.pred_stride, 1u), p.pred_grid - 1u);
    pred_off = int2(round(pred[pb.y * p.pred_grid.x + pb.x] * 4.0f));
  }

  int2 cpos = clamp(orig + int2(int(li & 7u), int(li >> 3u)), int2(0), int2(W - 1, H - 1));
  half cval = cur.read(uint2(cpos)).r;
  blk[li] = cval;
  float z_sg = simd_sum(float(abs(cval - prev.read(uint2(cpos)).r)));
  if (sl == 0u) sg_zsad[sg] = z_sg;

  for (uint k = li; k < 256u; k += 64u) {
    int wx = int(k & 15u);
    int wy = int(k >> 4u);
    int2 qpos = clamp(orig + pred_off + int2(wx - 4, wy - 4), int2(0), int2(W - 1, H - 1));
    win[k] = prev.read(uint2(qpos)).r;
  }

  threadgroup_barrier(mem_flags::mem_threadgroup);

  half4 acc = half4(0.0h);
  int base = int(t.y) * 16 + int(t.x);
  for (int y = 0; y < 8; ++y) {
    int bi = y * 8;
    int wi = base + y * 16;
    acc += abs(half4(blk[bi], blk[bi + 1], blk[bi + 2], blk[bi + 3])
             - half4(win[wi], win[wi + 1], win[wi + 2], win[wi + 3]))
         + abs(half4(blk[bi + 4], blk[bi + 5], blk[bi + 6], blk[bi + 7])
             - half4(win[wi + 4], win[wi + 5], win[wi + 6], win[wi + 7]));
  }
  float sad = float(acc.x + acc.y + acc.z + acc.w);
  uint key = (as_type<uint>(sad) & ~0x3FFu) | (t.y << 5u) | t.x;
  key = simd_min(key);
  if (sl == 0u) sg_best[sg] = key;

  threadgroup_barrier(mem_flags::mem_threadgroup);

  if (sg == 0u) {
    uint k2 = simd_min(sl < sg_count ? sg_best[sl] : 0xFFFFFFFFu);
    float zsad = simd_sum(sl < sg_count ? sg_zsad[sl] : 0.0f);
    if (sl == 0u) {
      int dx = int(k2 & 31u) - 4;
      int dy = int((k2 >> 5u) & 31u) - 4;
      float best = as_type<float>(k2 & ~0x3FFu);
      int2 vec = pred_off + int2(dx, dy);
      // Prefer zero motion on static/flat blocks to avoid HUD shimmer.
      if (zsad <= best * 1.04f + 0.08f) {
        vec = int2(0);
        best = zsad;
      }
      out_mv[b.y * p.block_grid.x + b.x] = float2(vec);
      if ((best * (1.0f / 64.0f)) > 0.16f) {
        atomic_fetch_add_explicit(cut_blocks, 1u, memory_order_relaxed);
      }
    }
  }
}

// Bilinearly writes block motion vectors to 1/4-res RG16Float motionTexture and sets scene_cut flag.
kernel void dol_fg_upsample_mv(
    device const float2* fine_mv [[buffer(0)]],
    device const uint* cut_blocks [[buffer(1)]],
    device uint* scene_cut [[buffer(2)]],
    constant uint4& dims [[buffer(3)]],
    texture2d<half, access::write> mv_tex [[texture(0)]],
    texture2d<half, access::read> cur_luma4 [[texture(1)]],
    texture2d<half, access::read> prev_luma4 [[texture(2)]],
    uint2 gid [[thread_position_in_grid]]) {
  uint mw = dims.x, mh = dims.y, bx = dims.z, by = dims.w;
  if (gid.x == 0u && gid.y == 0u) {
    uint total = max(bx * by, 1u);
    scene_cut[0] = (cut_blocks[0] * 100u >= total * 45u) ? 1u : 0u;
  }
  if (gid.x >= mw || gid.y >= mh) return;
  float2 fpos = (float2(gid) + 0.5f) * 0.125f - 0.5f;
  int2 p0 = clamp(int2(floor(fpos)), int2(0), int2(int(bx) - 1, int(by) - 1));
  int2 p1 = min(p0 + 1, int2(int(bx) - 1, int(by) - 1));
  float2 frac = clamp(fpos - float2(p0), 0.0f, 1.0f);
  float2 v00 = fine_mv[p0.y * int(bx) + p0.x];
  float2 v10 = fine_mv[p0.y * int(bx) + p1.x];
  float2 v01 = fine_mv[p1.y * int(bx) + p0.x];
  float2 v11 = fine_mv[p1.y * int(bx) + p1.x];
  float2 mv = mix(mix(v00, v10, frac.x), mix(v01, v11, frac.x), frac.y);
  // Zero motion on static texels (HUD text, menus) so static UI does not drift with camera pans.
  if (abs(cur_luma4.read(gid).r - prev_luma4.read(gid).r) < 0.006h) {
    mv = float2(0.0f);
  }
  mv_tex.write(half4(half(mv.x), half(mv.y), 0.0h, 0.0h), gid);
}
)MSL";
}  // namespace

extern "C" __attribute__((visibility("default")))
void neostation_dolphin_record_present_metrics(bool interpolated,
                                                          bool metalfx_upscaling,
                                                          bool frame_gen_active)
{
  auto& state = GetPresentMetrics();
  state.metalfx_upscaling.store(metalfx_upscaling, std::memory_order_relaxed);
  state.frame_gen_active.store(frame_gen_active, std::memory_order_relaxed);
  const double now = CACurrentMediaTime();
  std::lock_guard<std::mutex> lock(state.mtx);
  if (state.window_start_s <= 0.0)
  {
    state.window_start_s = now;
    state.window_presented = 0;
    state.window_interpolated = 0;
  }
  state.window_presented += 1;
  if (interpolated)
    state.window_interpolated += 1;
  const double elapsed = now - state.window_start_s;
  if (elapsed >= 0.5)
  {
    state.presented_fps.store(static_cast<double>(state.window_presented) / elapsed,
                              std::memory_order_relaxed);
    state.interpolated_fps.store(static_cast<double>(state.window_interpolated) / elapsed,
                                 std::memory_order_relaxed);
    state.window_start_s = now;
    state.window_presented = 0;
    state.window_interpolated = 0;
  }
}

extern "C" __attribute__((visibility("default")))
void neostation_dolphin_reset_present_metrics(void)
{
  auto& state = GetPresentMetrics();
  std::lock_guard<std::mutex> lock(state.mtx);
  state.window_start_s = 0.0;
  state.window_presented = 0;
  state.window_interpolated = 0;
  state.presented_fps.store(0.0, std::memory_order_relaxed);
  state.interpolated_fps.store(0.0, std::memory_order_relaxed);
  state.metalfx_upscaling.store(false, std::memory_order_relaxed);
  state.frame_gen_active.store(false, std::memory_order_relaxed);
}

extern "C" __attribute__((visibility("default")))
void neostation_dolphin_present_metrics_snapshot(double* presented_fps,
                                                            double* interpolated_fps,
                                                            bool* metalfx_upscaling,
                                                            bool* frame_gen_active)
{
  auto& state = GetPresentMetrics();
  if (presented_fps)
    *presented_fps = state.presented_fps.load(std::memory_order_relaxed);
  if (interpolated_fps)
    *interpolated_fps = state.interpolated_fps.load(std::memory_order_relaxed);
  if (metalfx_upscaling)
    *metalfx_upscaling = state.metalfx_upscaling.load(std::memory_order_relaxed);
  if (frame_gen_active)
    *frame_gen_active = state.frame_gen_active.load(std::memory_order_relaxed);
}

// ============================================================================
// Native Apple Metal 4 Core Runtime (iOS 26.0+ / MTLGPUFamilyMetal4)
// ============================================================================

namespace
{
#if DOL_HAS_METAL4_SDK
struct Metal4GpuFrameBucket
{
  std::atomic<u64> frame_id{0};
  std::atomic<u64> total_us{0};
  std::atomic<u64> offscreen_end_ns{0};
};

struct Metal4CommitFeedbackState
{
  std::function<void(bool had_error, double gpu_start, double gpu_end)> user_cb;
  std::atomic<int>* inflight_feedbacks = nullptr;
  std::atomic<u64>* completed_tick = nullptr;
  std::atomic<u64>* last_gpu_us = nullptr;
  std::atomic<u64>* gpu_offscreen_us = nullptr;
  std::atomic<u64>* gpu_present_us = nullptr;
  std::atomic<u64>* gpu_frames = nullptr;
  std::atomic<u64>* gpu_frame_max_us = nullptr;
  std::atomic<u64>* gpu_wall_us = nullptr;
  std::atomic<u64>* last_gpu_wall_end_ns = nullptr;
  Metal4GpuFrameBucket* frame_bucket = nullptr;
  std::mutex* wait_mtx = nullptr;
  std::condition_variable* wait_cv = nullptr;
  u64 tick = 0;
  u64 frame_id = 0;
  bool is_present = false;
  bool record_offscreen_end = true;
};

// Free function (NOT inside any [&] C++ lambda) so Clang ObjC++ ALWAYS generates
// ___copy_helper_block and ___destroy_helper_block for std::shared_ptr<Metal4CommitFeedbackState>.
API_AVAILABLE(ios(26.0), macos(26.0))
static void AttachMetal4CommitFeedback(MTL4CommitOptions* opts,
                                       std::shared_ptr<Metal4CommitFeedbackState> state)
{
  if (!opts || !state)
    return;
  if (state->inflight_feedbacks)
    state->inflight_feedbacks->fetch_add(1, std::memory_order_acq_rel);
  [opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
    const bool had_error = (fb && [fb error] != nil);
    const double g_start = fb ? [fb GPUStartTime] : 0.0;
    const double g_end = fb ? [fb GPUEndTime] : 0.0;
    if (g_end > g_start)
    {
      const double raw_ms = (g_end - g_start) * 1000.0;
      if (std::isfinite(raw_ms) && raw_ms > 0.0 && raw_ms < 500.0)
      {
        const bool has_bucket =
            state->frame_bucket && state->frame_id > 0 &&
            state->frame_bucket->frame_id.load(std::memory_order_acquire) == state->frame_id;
        u64 gpu_us = static_cast<u64>(raw_ms * 1000.0);
        if (state->is_present)
        {
          const u64 off_end_ns =
              has_bucket ? state->frame_bucket->offscreen_end_ns.load(std::memory_order_acquire)
                         : 0ULL;
          if (off_end_ns > 0)
          {
            // Split offscreen + present commits (FrameGen or upload pre-commit):
            // measure marginal non-overlapping Present GPU cost.
            const double eff_start = std::max(g_start, static_cast<double>(off_end_ns) * 1e-9);
            const double marginal_ms = (g_end > eff_start) ? ((g_end - eff_start) * 1000.0) : 0.0;
            gpu_us = (std::isfinite(marginal_ms) && marginal_ms > 0.0 && marginal_ms < 500.0)
                         ? static_cast<u64>(marginal_ms * 1000.0)
                         : 0ULL;
            if (state->gpu_present_us && gpu_us > 0)
              state->gpu_present_us->fetch_add(gpu_us, std::memory_order_relaxed);
          }
          else
          {
            // Unified single-commit native frame (EFB + XFB + Present in one commit):
            // attribute full frame GPU duration to gpuOffscreenMs so LiveDebug/HUD stay continuous
            // while gpuPresentPassMs (MTL4CounterHeap) reports the exact Present pass cost.
            if (state->gpu_offscreen_us && gpu_us > 0)
              state->gpu_offscreen_us->fetch_add(gpu_us, std::memory_order_relaxed);
          }
        }
        else
        {
          if (state->record_offscreen_end && has_bucket && std::isfinite(g_end) && g_end > 0.0)
          {
            const u64 end_ns = static_cast<u64>(g_end * 1e9);
            u64 cur_end = state->frame_bucket->offscreen_end_ns.load(std::memory_order_relaxed);
            while (cur_end < end_ns &&
                   !state->frame_bucket->offscreen_end_ns.compare_exchange_weak(
                       cur_end, end_ns, std::memory_order_release, std::memory_order_relaxed))
            {
            }
          }
          if (state->gpu_offscreen_us)
            state->gpu_offscreen_us->fetch_add(gpu_us, std::memory_order_relaxed);
        }
        if (state->gpu_wall_us && state->last_gpu_wall_end_ns && std::isfinite(g_start) &&
            std::isfinite(g_end) && g_start > 0.0 && g_end > g_start)
        {
          const u64 s_ns = static_cast<u64>(g_start * 1e9);
          const u64 e_ns = static_cast<u64>(g_end * 1e9);
          u64 prev_end = state->last_gpu_wall_end_ns->load(std::memory_order_acquire);
          while (e_ns > prev_end)
          {
            if (state->last_gpu_wall_end_ns->compare_exchange_weak(
                    prev_end, e_ns, std::memory_order_acq_rel, std::memory_order_acquire))
            {
              const u64 eff_s = (prev_end > s_ns) ? prev_end : s_ns;
              if (e_ns > eff_s)
              {
                const u64 wall_delta_us = (e_ns - eff_s) / 1000u;
                if (wall_delta_us < 500000u)
                  state->gpu_wall_us->fetch_add(wall_delta_us, std::memory_order_relaxed);
              }
              break;
            }
          }
        }
        if (has_bucket)
        {
          const u64 frame_total =
              state->frame_bucket->total_us.fetch_add(gpu_us, std::memory_order_acq_rel) + gpu_us;
          if (state->gpu_frame_max_us)
          {
            u64 cur_max = state->gpu_frame_max_us->load(std::memory_order_relaxed);
            while (cur_max < frame_total &&
                   !state->gpu_frame_max_us->compare_exchange_weak(
                       cur_max, frame_total, std::memory_order_relaxed,
                       std::memory_order_relaxed))
            {
            }
          }
          if (state->is_present && state->last_gpu_us)
            state->last_gpu_us->store(frame_total, std::memory_order_relaxed);
        }
        else if (state->last_gpu_us)
        {
          state->last_gpu_us->store(gpu_us, std::memory_order_relaxed);
        }
      }
    }
    if (state->is_present && state->gpu_frames)
      state->gpu_frames->fetch_add(1, std::memory_order_relaxed);
    if (state->user_cb)
      state->user_cb(had_error, g_start, g_end);
    if (state->completed_tick && state->tick > 0)
    {
      u64 cur = state->completed_tick->load(std::memory_order_relaxed);
      while (cur < state->tick &&
             !state->completed_tick->compare_exchange_weak(cur, state->tick,
                                                           std::memory_order_release,
                                                           std::memory_order_relaxed))
      {
      }
    }
    if (state->inflight_feedbacks)
      state->inflight_feedbacks->fetch_sub(1, std::memory_order_acq_rel);
    if (state->wait_mtx && state->wait_cv)
    {
      std::lock_guard<std::mutex> lk(*state->wait_mtx);
      state->wait_cv->notify_all();
    }
  }];
}
#endif

struct Metal4ContextState
{
  // 10 command-buffer slots accommodate 2 commits/frame (offscreen EFB/XFB + Present)
  // across triple-buffered CAMetalLayer frames with texture uploads without slot waits.
  static constexpr int kSlotCount = 12;
  static constexpr size_t kGpuFrameRingSize = 32;
  static constexpr u32 kMaxTsEntriesPerSlot = 256u;
  static constexpr u32 kMaxGpuSpansPerSlot = 128u;
  static constexpr u32 kTsSampleMask = 15u;  // Sample 1 out of every 16 frames (zero cost on 93.75%)
  static constexpr u32 kInlineRingSize = 4u * 1024u * 1024u;
  static constexpr size_t kRemovalCommitBytesThreshold = 8u * 1024u * 1024u;
  static constexpr u32 kRemovalCommitCountThreshold = 256u;
  static constexpr u32 kRemovalCommitCadence = 360u;

  struct GpuPassSpan
  {
    u8 stage = 0;
    u16 start_idx = 0;
    u16 end_idx = 0;
  };

  struct TsFrameBucket
  {
    u64 frame_id = 0;
    u64 stage_us[static_cast<size_t>(Metal::Metal4GpuPassStage::Count)]{};
  };

  struct Slot
  {
    MRCOwned<id> allocator;
    MRCOwned<id> cmdbuf;
    u64 tick = 0;
    u64 ts_frame_id = 0;
    bool in_use = false;
    bool ts_enabled = false;
    bool has_pending_ts = false;
    bool ts_is_present = false;
    u32 ts_cursor = 0;
    u32 span_count = 0;
    GpuPassSpan spans[kMaxGpuSpansPerSlot];
  };

  struct DeferredRemoval
  {
    MRCOwned<id> alloc;
    u64 retire_tick = 0;
    size_t alloc_bytes = 0;
  };

  std::atomic<bool> active{false};
  MRCOwned<id<MTLDevice>> device;
  MRCOwned<id> queue4;
  MRCOwned<id> residency_set;
  MRCOwned<id> attached_layer_rs;
  MRCOwned<id> compiler4;
  static constexpr size_t kCompileLib4AsyncSlots = 3;
  static constexpr size_t kCompileLib4TotalSlots = 4;  // slot 3 reserved for foreground
  static constexpr size_t kMaxCachedMslLibraries = 2048;
  MRCOwned<id> compiler4_libs[kCompileLib4TotalSlots];
  std::mutex compiler4_lib_mtx[kCompileLib4TotalSlots];
  std::atomic<u32> compiler4_lib_rr{0};

  struct MslLibKey
  {
    u64 h1 = 0;
    u64 h2 = 0;
    size_t len = 0;
    bool operator==(const MslLibKey& o) const { return h1 == o.h1 && h2 == o.h2 && len == o.len; }
  };
  struct MslLibKeyHash
  {
    size_t operator()(const MslLibKey& k) const
    {
      return static_cast<size_t>(k.h1 ^ (k.h2 * 0x9E3779B97F4A7C15ULL));
    }
  };
  std::shared_mutex msl_lib_mtx;
  std::unordered_map<MslLibKey, MRCOwned<id<MTLLibrary>>, MslLibKeyHash> msl_lib_cache;
  std::atomic<bool> msl_lib_cache_disabled{false};
  std::atomic<bool> compiler_idle_trim_needed{false};
  std::atomic<u64> stats_msl_lib_hits{0};
  std::atomic<u64> stats_msl_lib_compiles{0};
  std::atomic<u64> stats_aot_hits{0};
  std::atomic<u64> stats_aot_misses{0};
  std::atomic<u64> stats_aot_adds{0};
  std::atomic<u64> stats_aot_saves{0};
  std::atomic<u64> stats_aot_init_loaded{0};
  std::atomic<u64> stats_aot_init_bytes{0};
  std::atomic<u64> stats_aot_init_failed{0};
  MRCOwned<id> timeline_event4;
  MRCOwned<id> event_listener4;
  dispatch_queue_t event_queue4 = nullptr;
  MRCOwned<id> vs_arg_table;
  MRCOwned<id> fs_arg_table;
  MRCOwned<id> cs_arg_table;
  MRCOwned<id> tex_cs_arg_table;
  MRCOwned<id> cached_rp_desc;
  MRCOwned<id> ts_heap;
  u64 ts_freq = 0;
  TsFrameBucket ts_frame_buckets[16]{};

  Slot slots[kSlotCount];
  int slot_cursor = 0;

  // Lock-free Metal 4 telemetry counters (read passively at 2 Hz by NeoStationPerformance).
  std::atomic<u64> stats_render_passes{0};
  std::atomic<u64> stats_compute_passes{0};
  std::atomic<u64> stats_commits{0};
  std::atomic<u64> stats_barriers{0};
  std::atomic<u64> stats_barriers_dev_vis{0};
  std::atomic<u64> stats_slot_waits{0};
  std::atomic<u64> stats_residency_commits{0};
  std::atomic<u64> stats_draw_calls{0};
  std::atomic<u64> stats_depth_free_passes{0};
  std::atomic<u64> stats_subrect_passes{0};
  std::atomic<u64> stats_subrect_saved_bps{0};
  std::atomic<u64> stats_clear_passes{0};
  std::atomic<u64> stats_self_heal_splits{0};
  std::atomic<u64> stats_next_drawable_us{0};
  std::atomic<u64> stats_next_drawable_calls{0};
  std::atomic<u64> stats_last_gpu_us{0};
  u32 gpu_sample_counter = 0;
  // Passive breakdown telemetry (zero locks, zero hot-path allocations):
  std::atomic<u64> stats_gpu_offscreen_us{0};
  std::atomic<u64> stats_gpu_present_us{0};
  std::atomic<u64> stats_gpu_frames{0};
  std::atomic<u64> stats_gpu_frame_max_us{0};
  u64 gpu_frame_seq = 1;
#if DOL_HAS_METAL4_SDK
  Metal4GpuFrameBucket gpu_frame_ring[kGpuFrameRingSize];
#endif
  std::atomic<u64> stats_blit_tex_copies{0};
  std::atomic<u64> stats_blit_downloads{0};
  std::atomic<u64> stats_blit_uploads{0};
  std::atomic<u64> stats_compute_dispatches{0};
  std::atomic<u64> stats_rp_efb_3d{0};
  std::atomic<u64> stats_rp_efb_copy{0};
  std::atomic<u64> stats_rp_utility_other{0};
  std::atomic<u64> stats_rp_present{0};
  std::atomic<u64> stats_dc_fbfetch{0};
  std::atomic<u64> stats_dc_alpha_discard{0};
  std::atomic<u64> stats_cpu_encode_us{0};
  std::atomic<u64> stats_cpu_gpu_sync_wait_us{0};
  std::atomic<u64> stats_cpu_gpu_sync_count{0};
  std::atomic<u64> stats_gpu_wall_us{0};
  std::atomic<u64> last_gpu_wall_end_ns{0};
  std::atomic<u64> stats_ad_tex{0};
  std::atomic<u64> stats_ad_ras{0};
  std::atomic<u64> stats_ad_other{0};
  std::atomic<u64> stats_dc_uber{0};
  std::atomic<u64> stats_half_tex_ok{0};
  std::atomic<u64> stats_half_tex_warn{0};
  std::atomic<u64> stats_half_tex_fail{0};
  std::atomic<u64> stats_half_col_ok{0};
  std::atomic<u64> stats_half_col_skip{0};
  std::atomic<u64> stats_half_col_fail{0};
  std::atomic<u64> stats_half_fbf_ok{0};
  std::atomic<u64> stats_half_fbf_fail{0};
  std::atomic<u64> stats_gpu_stage_us[static_cast<size_t>(Metal::Metal4GpuPassStage::Count)]{};
  std::atomic<u64> stats_gpu_ts_frames{0};
  struct RaceTraceEntry
  {
    std::string text;
    int slot_idx = -1;
    int ts_tok = -1;
    double gpu_us = -1.0;
  };
  static constexpr size_t kMaxRaceTraceEntries = 160u;

  std::atomic<int> race_trace_state{0};  // 0=idle, 1=recording, 2=done, 3=awaiting_ts_resolve
  std::atomic<u32> race_trace_gen{1};
  u32 race_trace_consec = 0;
  u32 race_trace_wait_frames = 0;
  u32 race_trace_cooldown_frames = 0;
  u64 race_trace_frame_id = 0;
  std::mutex race_trace_mtx;
  std::vector<RaceTraceEntry> race_trace_entries;
  std::atomic<int> efb_tex_comp[2] = {{-1}, {-1}};
  std::atomic<int> efb_tex_opt[2] = {{-1}, {-1}};
  std::atomic<u64> efb_tex_usage[2] = {{0}, {0}};
  std::atomic<u64> efb_tex_storage[2] = {{0}, {0}};
  std::atomic<u64> efb_tex_type[2] = {{0}, {0}};

  // 4 MiB shared write-combined resident inline uniform ring (replaces set*Bytes).
  MRCOwned<id<MTLBuffer>> inline_ring_buf;
  u8* inline_ring_ptr = nullptr;
  u64 inline_ring_gpu_addr = 0;
  u32 inline_cursor = 0;
  u32 inline_dirty_halves = 0;
  u64 inline_half_ticks[2] = {0, 0};

  // Timeline and deferred residency removal tracking.
  std::atomic<u64> timeline_seq{0};
  std::atomic<u64> completed_tick{0};
  std::atomic<int> inflight_feedbacks{0};
  std::mutex wait_mtx;
  std::condition_variable wait_cv;

  std::mutex res_mtx;
  std::unordered_map<const void*, int> res_refcounts;
  std::deque<DeferredRemoval> deferred_removals;
  bool residency_add_dirty = false;
  bool residency_remove_dirty = false;
  size_t pending_removal_bytes = 0;
  u32 pending_removal_count = 0;
  u32 commits_since_removal_commit = 0;
  std::atomic<bool> residency_work_pending{false};
};

struct Metal4TickWaitState
{
  std::mutex mtx;
  std::condition_variable cv;
  bool signaled = false;
};

#if DOL_HAS_METAL4_SDK
static void AttachMetal4TickListener(id<MTLSharedEvent> ev, MTLSharedEventListener* listener,
                                     u64 target_tick, std::shared_ptr<Metal4TickWaitState> state)
{
  if (!ev || !listener || !state)
    return;
  [ev notifyListener:listener
             atValue:target_tick
               block:^(id<MTLSharedEvent>, uint64_t) {
                 {
                   std::lock_guard<std::mutex> lk(state->mtx);
                   state->signaled = true;
                 }
                 state->cv.notify_all();
               }];
}
#endif

Metal4ContextState& GetMetal4()
{
  static Metal4ContextState s_ctx;
  return s_ctx;
}

void DrainDeferredResidencyRemovalsLocked(Metal4ContextState& ctx, u64 done_tick)
{
#if DOL_HAS_METAL4_SDK
  if (@available(iOS 26.0, macOS 26.0, *))
  {
    id<MTLResidencySet> rset = static_cast<id<MTLResidencySet>>(ctx.residency_set.Get());
    while (!ctx.deferred_removals.empty() && ctx.deferred_removals.front().retire_tick <= done_tick)
    {
      auto item = std::move(ctx.deferred_removals.front());
      ctx.deferred_removals.pop_front();
      const void* key = static_cast<const void*>(item.alloc.Get());
      auto it = ctx.res_refcounts.find(key);
      if (it != ctx.res_refcounts.end())
      {
        if (--it->second <= 0)
        {
          ctx.res_refcounts.erase(it);
          if (rset && item.alloc)
          {
            [rset removeAllocation:static_cast<id<MTLAllocation>>(item.alloc.Get())];
            ctx.residency_remove_dirty = true;
            ctx.pending_removal_bytes += item.alloc_bytes;
            ++ctx.pending_removal_count;
          }
        }
      }
      // item.alloc released automatically here once GPU has passed retire_tick.
    }
  }
#else
  (void)ctx;
  (void)done_tick;
#endif
}
}  // namespace

extern "C" __attribute__((visibility("default")))
bool neostation_dolphin_is_metal4_active(void)
{
  return GetMetal4().active.load(std::memory_order_acquire);
}

extern "C" __attribute__((visibility("default")))
void neostation_dolphin_metal4_stats_snapshot(
    uint64_t* render_passes, uint64_t* compute_passes, uint64_t* commits,
    uint64_t* barriers, uint64_t* slot_waits, uint64_t* residency_commits,
    uint64_t* draw_calls)
{
  const auto& ctx = GetMetal4();
  if (render_passes) *render_passes = ctx.stats_render_passes.load(std::memory_order_relaxed);
  if (compute_passes) *compute_passes = ctx.stats_compute_passes.load(std::memory_order_relaxed);
  if (commits) *commits = ctx.stats_commits.load(std::memory_order_relaxed);
  if (barriers) *barriers = ctx.stats_barriers.load(std::memory_order_relaxed);
  if (slot_waits) *slot_waits = ctx.stats_slot_waits.load(std::memory_order_relaxed);
  if (residency_commits)
    *residency_commits = ctx.stats_residency_commits.load(std::memory_order_relaxed);
  if (draw_calls) *draw_calls = ctx.stats_draw_calls.load(std::memory_order_relaxed);
}

extern "C" __attribute__((visibility("default")))
void neostation_dolphin_metal4_xray_snapshot(
    uint64_t* depth_free_passes, uint64_t* subrect_passes, uint64_t* subrect_saved_bps,
    uint64_t* clear_passes, uint64_t* self_heal_splits, uint64_t* next_drawable_us,
    uint64_t* next_drawable_calls, uint64_t* last_gpu_us)
{
  const auto& ctx = GetMetal4();
  if (depth_free_passes)
    *depth_free_passes = ctx.stats_depth_free_passes.load(std::memory_order_relaxed);
  if (subrect_passes)
    *subrect_passes = ctx.stats_subrect_passes.load(std::memory_order_relaxed);
  if (subrect_saved_bps)
    *subrect_saved_bps = ctx.stats_subrect_saved_bps.load(std::memory_order_relaxed);
  if (clear_passes)
    *clear_passes = ctx.stats_clear_passes.load(std::memory_order_relaxed);
  if (self_heal_splits)
    *self_heal_splits = ctx.stats_self_heal_splits.load(std::memory_order_relaxed);
  if (next_drawable_us)
    *next_drawable_us = ctx.stats_next_drawable_us.load(std::memory_order_relaxed);
  if (next_drawable_calls)
    *next_drawable_calls = ctx.stats_next_drawable_calls.load(std::memory_order_relaxed);
  if (last_gpu_us)
    *last_gpu_us = ctx.stats_last_gpu_us.load(std::memory_order_relaxed);
}

extern "C" __attribute__((visibility("default")))
void neostation_dolphin_metal4_breakdown_snapshot(
    uint64_t* gpu_offscreen_us, uint64_t* gpu_present_us, uint64_t* gpu_frames,
    uint64_t* gpu_frame_max_us, uint64_t* blit_tex_copies, uint64_t* blit_downloads,
    uint64_t* blit_uploads, uint64_t* compute_dispatches, uint64_t* rp_efb_3d,
    uint64_t* rp_efb_copy, uint64_t* rp_utility_other, uint64_t* rp_present,
    uint64_t* dc_fbfetch, uint64_t* dc_alpha_discard, uint64_t* cpu_encode_us,
    uint64_t* cpu_gpu_sync_wait_us, uint64_t* cpu_gpu_sync_count, bool reset_window_max)
{
  auto& ctx = GetMetal4();
  if (gpu_offscreen_us)
    *gpu_offscreen_us = ctx.stats_gpu_offscreen_us.load(std::memory_order_relaxed);
  if (gpu_present_us)
    *gpu_present_us = ctx.stats_gpu_present_us.load(std::memory_order_relaxed);
  if (gpu_frames)
    *gpu_frames = ctx.stats_gpu_frames.load(std::memory_order_relaxed);
  if (gpu_frame_max_us)
  {
    *gpu_frame_max_us = reset_window_max
                            ? ctx.stats_gpu_frame_max_us.exchange(0, std::memory_order_relaxed)
                            : ctx.stats_gpu_frame_max_us.load(std::memory_order_relaxed);
  }
  if (blit_tex_copies)
    *blit_tex_copies = ctx.stats_blit_tex_copies.load(std::memory_order_relaxed);
  if (blit_downloads)
    *blit_downloads = ctx.stats_blit_downloads.load(std::memory_order_relaxed);
  if (blit_uploads)
    *blit_uploads = ctx.stats_blit_uploads.load(std::memory_order_relaxed);
  if (compute_dispatches)
    *compute_dispatches = ctx.stats_compute_dispatches.load(std::memory_order_relaxed);
  if (rp_efb_3d)
    *rp_efb_3d = ctx.stats_rp_efb_3d.load(std::memory_order_relaxed);
  if (rp_efb_copy)
    *rp_efb_copy = ctx.stats_rp_efb_copy.load(std::memory_order_relaxed);
  if (rp_utility_other)
    *rp_utility_other = ctx.stats_rp_utility_other.load(std::memory_order_relaxed);
  if (rp_present)
    *rp_present = ctx.stats_rp_present.load(std::memory_order_relaxed);
  if (dc_fbfetch)
    *dc_fbfetch = ctx.stats_dc_fbfetch.load(std::memory_order_relaxed);
  if (dc_alpha_discard)
    *dc_alpha_discard = ctx.stats_dc_alpha_discard.load(std::memory_order_relaxed);
  if (cpu_encode_us)
    *cpu_encode_us = ctx.stats_cpu_encode_us.load(std::memory_order_relaxed);
  if (cpu_gpu_sync_wait_us)
    *cpu_gpu_sync_wait_us = ctx.stats_cpu_gpu_sync_wait_us.load(std::memory_order_relaxed);
  if (cpu_gpu_sync_count)
    *cpu_gpu_sync_count = ctx.stats_cpu_gpu_sync_count.load(std::memory_order_relaxed);
}

extern "C" void neostation_dolphin_log_diagnostic(const char* stage, const char* message);

extern "C" __attribute__((visibility("default")))
void neostation_dolphin_metal4_prof_snapshot(
    bool* gpu_ts_avail, uint64_t* gpu_ts_frames, uint64_t* gpu_stage_us_out6,
    uint64_t* gpu_wall_us, uint64_t* ad_tex, uint64_t* ad_ras, uint64_t* ad_other,
    uint64_t* dc_uber, uint64_t* barriers_dev_vis)
{
  const auto& ctx = GetMetal4();
  if (gpu_ts_avail)
    *gpu_ts_avail = (ctx.ts_heap && ctx.ts_freq > 0);
  if (gpu_ts_frames)
    *gpu_ts_frames = ctx.stats_gpu_ts_frames.load(std::memory_order_relaxed);
  if (gpu_stage_us_out6)
  {
    for (size_t i = 0; i < static_cast<size_t>(Metal::Metal4GpuPassStage::Count); ++i)
      gpu_stage_us_out6[i] = ctx.stats_gpu_stage_us[i].load(std::memory_order_relaxed);
  }
  if (gpu_wall_us)
    *gpu_wall_us = ctx.stats_gpu_wall_us.load(std::memory_order_relaxed);
  if (ad_tex)
    *ad_tex = ctx.stats_ad_tex.load(std::memory_order_relaxed);
  if (ad_ras)
    *ad_ras = ctx.stats_ad_ras.load(std::memory_order_relaxed);
  if (ad_other)
    *ad_other = ctx.stats_ad_other.load(std::memory_order_relaxed);
  if (dc_uber)
    *dc_uber = ctx.stats_dc_uber.load(std::memory_order_relaxed);
  if (barriers_dev_vis)
    *barriers_dev_vis = ctx.stats_barriers_dev_vis.load(std::memory_order_relaxed);
}

extern "C" __attribute__((visibility("default")))
bool neostation_dolphin_race_trace_active(void)
{
  return GetMetal4().race_trace_state.load(std::memory_order_relaxed) == 1;
}

extern "C" __attribute__((visibility("default")))
uint32_t neostation_dolphin_race_trace_gen(void)
{
  return GetMetal4().race_trace_gen.load(std::memory_order_relaxed);
}

extern "C" __attribute__((visibility("default")))
void neostation_dolphin_metal4_summary_line(char* out_buf, size_t out_cap)
{
  if (!out_buf || out_cap == 0)
    return;
  const auto& ctx = GetMetal4();
  const u64 aot_hit = ctx.stats_aot_hits.load(std::memory_order_relaxed);
  const u64 aot_miss = ctx.stats_aot_misses.load(std::memory_order_relaxed);
  const u64 aot_add = ctx.stats_aot_adds.load(std::memory_order_relaxed);
  const u64 aot_save = ctx.stats_aot_saves.load(std::memory_order_relaxed);
  const u64 aot_init_ok = ctx.stats_aot_init_loaded.load(std::memory_order_relaxed);
  const u64 aot_init_kb = ctx.stats_aot_init_bytes.load(std::memory_order_relaxed) / 1024ULL;
  const u64 aot_init_fail = ctx.stats_aot_init_failed.load(std::memory_order_relaxed);
  const u64 lib_hit = ctx.stats_msl_lib_hits.load(std::memory_order_relaxed);
  const u64 lib_cmp = ctx.stats_msl_lib_compiles.load(std::memory_order_relaxed);
  std::snprintf(
      out_buf, out_cap,
      "aot[hit=%llu miss=%llu add=%llu save=%llu libH=%llu libC=%llu "
      "init[ok=%llu kb=%llu fail=%llu]]",
      static_cast<unsigned long long>(aot_hit), static_cast<unsigned long long>(aot_miss),
      static_cast<unsigned long long>(aot_add), static_cast<unsigned long long>(aot_save),
      static_cast<unsigned long long>(lib_hit), static_cast<unsigned long long>(lib_cmp),
      static_cast<unsigned long long>(aot_init_ok), static_cast<unsigned long long>(aot_init_kb),
      static_cast<unsigned long long>(aot_init_fail));
}

extern "C" __attribute__((visibility("default")))
void neostation_dolphin_race_trace_append(const char* line)
{
  if (!line)
    return;
  auto& ctx = GetMetal4();
  if (ctx.race_trace_state.load(std::memory_order_relaxed) != 1)
    return;
  std::lock_guard<std::mutex> lk(ctx.race_trace_mtx);
  if (ctx.race_trace_entries.size() < Metal4ContextState::kMaxRaceTraceEntries)
    ctx.race_trace_entries.push_back(Metal4ContextState::RaceTraceEntry{line, -1, -1, -1.0});
}

extern "C" __attribute__((visibility("default")))
void neostation_dolphin_efb_tex_info(int is_depth, int* out_comp, int* out_opt,
                                     uint64_t* out_usage, uint64_t* out_storage,
                                     uint64_t* out_type)
{
  const size_t idx = is_depth ? 1u : 0u;
  const auto& ctx = GetMetal4();
  if (out_comp)
    *out_comp = ctx.efb_tex_comp[idx].load(std::memory_order_relaxed);
  if (out_opt)
    *out_opt = ctx.efb_tex_opt[idx].load(std::memory_order_relaxed);
  if (out_usage)
    *out_usage = ctx.efb_tex_usage[idx].load(std::memory_order_relaxed);
  if (out_storage)
    *out_storage = ctx.efb_tex_storage[idx].load(std::memory_order_relaxed);
  if (out_type)
    *out_type = ctx.efb_tex_type[idx].load(std::memory_order_relaxed);
}

namespace
{
thread_local u64 t_m4_thread_sync_wait_ns = 0;
}

void Metal::Metal4RecordComputePass(Metal4ComputeKind kind)
{
  auto& ctx = GetMetal4();
  ctx.stats_compute_passes.fetch_add(1, std::memory_order_relaxed);
  switch (kind)
  {
  case Metal4ComputeKind::BlitTexCopy:
    ctx.stats_blit_tex_copies.fetch_add(1, std::memory_order_relaxed);
    break;
  case Metal4ComputeKind::BlitDownload:
    ctx.stats_blit_downloads.fetch_add(1, std::memory_order_relaxed);
    break;
  case Metal4ComputeKind::BlitUpload:
    ctx.stats_blit_uploads.fetch_add(1, std::memory_order_relaxed);
    break;
  case Metal4ComputeKind::ComputeDispatch:
  default:
    ctx.stats_compute_dispatches.fetch_add(1, std::memory_order_relaxed);
    break;
  }
}

void Metal::Metal4RecordRenderPassDetails(Metal4RenderPassKind kind, u32 fbfetch_draws,
                                          u32 alpha_discard_draws)
{
  auto& ctx = GetMetal4();
  switch (kind)
  {
  case Metal4RenderPassKind::Efb3D:
    ctx.stats_rp_efb_3d.fetch_add(1, std::memory_order_relaxed);
    break;
  case Metal4RenderPassKind::EfbCopy:
    ctx.stats_rp_efb_copy.fetch_add(1, std::memory_order_relaxed);
    break;
  case Metal4RenderPassKind::Present:
    ctx.stats_rp_present.fetch_add(1, std::memory_order_relaxed);
    break;
  case Metal4RenderPassKind::UtilityOther:
  default:
    ctx.stats_rp_utility_other.fetch_add(1, std::memory_order_relaxed);
    break;
  }
  if (fbfetch_draws != 0)
    ctx.stats_dc_fbfetch.fetch_add(fbfetch_draws, std::memory_order_relaxed);
  if (alpha_discard_draws != 0)
    ctx.stats_dc_alpha_discard.fetch_add(alpha_discard_draws, std::memory_order_relaxed);
}

void Metal::Metal4RecordAlphaDiscardKind(u32 tex_draws, u32 ras_draws, u32 other_draws)
{
  auto& ctx = GetMetal4();
  if (tex_draws != 0)
    ctx.stats_ad_tex.fetch_add(tex_draws, std::memory_order_relaxed);
  if (ras_draws != 0)
    ctx.stats_ad_ras.fetch_add(ras_draws, std::memory_order_relaxed);
  if (other_draws != 0)
    ctx.stats_ad_other.fetch_add(other_draws, std::memory_order_relaxed);
}

void Metal::Metal4RecordUberDraws(u32 uber_draws)
{
  if (uber_draws != 0)
    GetMetal4().stats_dc_uber.fetch_add(uber_draws, std::memory_order_relaxed);
}

void Metal::Metal4RecordHalfTexShaderCompile(bool ok, bool had_warn)
{
  auto& ctx = GetMetal4();
  if (ok)
  {
    ctx.stats_half_tex_ok.fetch_add(1, std::memory_order_relaxed);
    if (had_warn)
      ctx.stats_half_tex_warn.fetch_add(1, std::memory_order_relaxed);
  }
  else
  {
    ctx.stats_half_tex_fail.fetch_add(1, std::memory_order_relaxed);
  }
}

void Metal::Metal4RecordHalfColorShaderCompile(bool ok, bool skipped)
{
  auto& ctx = GetMetal4();
  if (ok)
    ctx.stats_half_col_ok.fetch_add(1, std::memory_order_relaxed);
  else if (skipped)
    ctx.stats_half_col_skip.fetch_add(1, std::memory_order_relaxed);
  else
    ctx.stats_half_col_fail.fetch_add(1, std::memory_order_relaxed);
}

void Metal::Metal4RecordHalfFbfetchShaderCompile(bool ok)
{
  auto& ctx = GetMetal4();
  if (ok)
    ctx.stats_half_fbf_ok.fetch_add(1, std::memory_order_relaxed);
  else
    ctx.stats_half_fbf_fail.fetch_add(1, std::memory_order_relaxed);
}

int Metal::Metal4BeginPassTimestamp(int slot_idx, id cb4)
{
#if DOL_HAS_METAL4_SDK
  auto& ctx = GetMetal4();
  if (slot_idx < 0 || slot_idx >= Metal4ContextState::kSlotCount)
    return -1;
  auto& slot = ctx.slots[slot_idx];
  if (!slot.ts_enabled || !ctx.ts_heap || ctx.ts_freq == 0 || !cb4)
    return -1;
  if (@available(iOS 26.0, macOS 26.0, *))
  {
    if (!slot.in_use || slot.span_count >= Metal4ContextState::kMaxGpuSpansPerSlot ||
        slot.ts_cursor + 2u > Metal4ContextState::kMaxTsEntriesPerSlot)
    {
      return -1;
    }
    const u16 start_idx = static_cast<u16>(slot.ts_cursor);
    slot.ts_cursor += 2u;
    const NSUInteger heap_idx =
        static_cast<NSUInteger>(slot_idx) * Metal4ContextState::kMaxTsEntriesPerSlot + start_idx;
    [static_cast<id<MTL4CommandBuffer>>(cb4)
        writeTimestampIntoHeap:static_cast<id<MTL4CounterHeap>>(ctx.ts_heap.Get())
                       atIndex:heap_idx];
    return static_cast<int>(start_idx);
  }
#else
  (void)slot_idx;
  (void)cb4;
#endif
  return -1;
}

void Metal::Metal4EndPassTimestamp(int slot_idx, id cb4, int token, Metal4GpuPassStage stage)
{
#if DOL_HAS_METAL4_SDK
  if (token < 0)
    return;
  auto& ctx = GetMetal4();
  if (!ctx.ts_heap || ctx.ts_freq == 0 || !cb4 || slot_idx < 0 ||
      slot_idx >= Metal4ContextState::kSlotCount)
  {
    return;
  }
  if (@available(iOS 26.0, macOS 26.0, *))
  {
    auto& slot = ctx.slots[slot_idx];
    const u16 start_idx = static_cast<u16>(token);
    const u16 end_idx = static_cast<u16>(start_idx + 1u);
    if (!slot.in_use || !slot.ts_enabled || end_idx >= Metal4ContextState::kMaxTsEntriesPerSlot ||
        slot.span_count >= Metal4ContextState::kMaxGpuSpansPerSlot)
    {
      return;
    }
    const NSUInteger heap_idx =
        static_cast<NSUInteger>(slot_idx) * Metal4ContextState::kMaxTsEntriesPerSlot + end_idx;
    [static_cast<id<MTL4CommandBuffer>>(cb4)
        writeTimestampIntoHeap:static_cast<id<MTL4CounterHeap>>(ctx.ts_heap.Get())
                       atIndex:heap_idx];
    const u8 st_idx = static_cast<u8>(stage);
    if (st_idx < static_cast<u8>(Metal4GpuPassStage::Count))
      slot.spans[slot.span_count++] = Metal4ContextState::GpuPassSpan{st_idx, start_idx, end_idx};
  }
#else
  (void)slot_idx;
  (void)cb4;
  (void)token;
  (void)stage;
#endif
}

namespace
{
void EmitRaceTraceAndClear(Metal4ContextState& ctx)
{
  std::vector<Metal4ContextState::RaceTraceEntry> entries;
  u64 frame_id = 0;
  {
    std::lock_guard<std::mutex> lk(ctx.race_trace_mtx);
    entries.swap(ctx.race_trace_entries);
    ctx.race_trace_entries.shrink_to_fit();
    frame_id = ctx.race_trace_frame_id;
  }
  if (entries.empty())
    return;
  double sum_us = 0.0;
  for (const auto& e : entries)
  {
    if (e.gpu_us > 0.0)
      sum_us += e.gpu_us;
  }
  const u64 ht_ok = ctx.stats_half_tex_ok.load(std::memory_order_relaxed);
  const u64 ht_warn = ctx.stats_half_tex_warn.load(std::memory_order_relaxed);
  const u64 ht_fail = ctx.stats_half_tex_fail.load(std::memory_order_relaxed);
  const u64 hc_ok = ctx.stats_half_col_ok.load(std::memory_order_relaxed);
  const u64 hc_skip = ctx.stats_half_col_skip.load(std::memory_order_relaxed);
  const u64 hc_fail = ctx.stats_half_col_fail.load(std::memory_order_relaxed);
  const u64 hf_ok = ctx.stats_half_fbf_ok.load(std::memory_order_relaxed);
  const u64 hf_fail = ctx.stats_half_fbf_fail.load(std::memory_order_relaxed);
  const u64 aot_hit = ctx.stats_aot_hits.load(std::memory_order_relaxed);
  const u64 aot_miss = ctx.stats_aot_misses.load(std::memory_order_relaxed);
  const u64 aot_add = ctx.stats_aot_adds.load(std::memory_order_relaxed);
  const u64 aot_save = ctx.stats_aot_saves.load(std::memory_order_relaxed);
  const u64 aot_init_ok = ctx.stats_aot_init_loaded.load(std::memory_order_relaxed);
  const u64 aot_init_kb = ctx.stats_aot_init_bytes.load(std::memory_order_relaxed) / 1024ULL;
  const u64 aot_init_fail = ctx.stats_aot_init_failed.load(std::memory_order_relaxed);
  const u64 lib_hit = ctx.stats_msl_lib_hits.load(std::memory_order_relaxed);
  const u64 lib_cmp = ctx.stats_msl_lib_compiles.load(std::memory_order_relaxed);
  std::string payload;
  payload.reserve(entries.size() * 144u + 512u);
  char hdr[512];
  const int hn = std::snprintf(
      hdr, sizeof(hdr),
      "META frame=%llu sum_ms=%.2f halfTex[ok=%llu warn=%llu fail=%llu] "
      "halfCol[ok=%llu skip=%llu fail=%llu] halfFbf[ok=%llu fail=%llu] "
      "aot[hit=%llu miss=%llu add=%llu save=%llu libH=%llu libC=%llu "
      "init[ok=%llu kb=%llu fail=%llu]]\n",
      static_cast<unsigned long long>(frame_id), sum_us / 1000.0,
      static_cast<unsigned long long>(ht_ok), static_cast<unsigned long long>(ht_warn),
      static_cast<unsigned long long>(ht_fail), static_cast<unsigned long long>(hc_ok),
      static_cast<unsigned long long>(hc_skip), static_cast<unsigned long long>(hc_fail),
      static_cast<unsigned long long>(hf_ok), static_cast<unsigned long long>(hf_fail),
      static_cast<unsigned long long>(aot_hit),
      static_cast<unsigned long long>(aot_miss), static_cast<unsigned long long>(aot_add),
      static_cast<unsigned long long>(aot_save), static_cast<unsigned long long>(lib_hit),
      static_cast<unsigned long long>(lib_cmp), static_cast<unsigned long long>(aot_init_ok),
      static_cast<unsigned long long>(aot_init_kb),
      static_cast<unsigned long long>(aot_init_fail));
  if (hn > 0)
    payload.append(hdr, static_cast<size_t>(std::min<int>(hn, static_cast<int>(sizeof(hdr) - 1))));
  char ms_buf[32];
  for (const auto& e : entries)
  {
    payload.append(e.text);
    if (e.ts_tok >= 0)
    {
      const int mn = (e.gpu_us >= 0.0)
                         ? std::snprintf(ms_buf, sizeof(ms_buf), " ms=%.2f", e.gpu_us / 1000.0)
                         : std::snprintf(ms_buf, sizeof(ms_buf), " ms=-1");
      if (mn > 0)
      {
        payload.append(ms_buf,
                       static_cast<size_t>(std::min<int>(mn, static_cast<int>(sizeof(ms_buf) - 1))));
      }
    }
    payload.push_back('\n');
  }
  neostation_dolphin_log_diagnostic("efb.race_frame_trace", payload.c_str());
}
}  // namespace

bool Metal::Metal4RaceTraceActive()
{
  return GetMetal4().race_trace_state.load(std::memory_order_relaxed) == 1;
}

void Metal::Metal4RaceTraceLog(const char* fmt, ...)
{
  auto& ctx = GetMetal4();
  if (ctx.race_trace_state.load(std::memory_order_relaxed) != 1 || !fmt)
    return;
  char buf[384];
  va_list ap;
  va_start(ap, fmt);
  const int n = std::vsnprintf(buf, sizeof(buf), fmt, ap);
  va_end(ap);
  if (n <= 0)
    return;
  const size_t len = static_cast<size_t>(std::min<int>(n, static_cast<int>(sizeof(buf) - 1)));
  std::lock_guard<std::mutex> lk(ctx.race_trace_mtx);
  if (ctx.race_trace_entries.size() < Metal4ContextState::kMaxRaceTraceEntries)
  {
    ctx.race_trace_entries.push_back(
        Metal4ContextState::RaceTraceEntry{std::string(buf, len), -1, -1, -1.0});
  }
}

void Metal::Metal4RaceTraceLogPass(int slot_idx, int ts_tok, const char* fmt, ...)
{
  auto& ctx = GetMetal4();
  if (ctx.race_trace_state.load(std::memory_order_relaxed) != 1 || !fmt)
    return;
  char buf[384];
  va_list ap;
  va_start(ap, fmt);
  const int n = std::vsnprintf(buf, sizeof(buf), fmt, ap);
  va_end(ap);
  if (n <= 0)
    return;
  const size_t len = static_cast<size_t>(std::min<int>(n, static_cast<int>(sizeof(buf) - 1)));
  std::lock_guard<std::mutex> lk(ctx.race_trace_mtx);
  if (ctx.race_trace_entries.size() < Metal4ContextState::kMaxRaceTraceEntries)
  {
    ctx.race_trace_entries.push_back(
        Metal4ContextState::RaceTraceEntry{std::string(buf, len), slot_idx, ts_tok, -1.0});
  }
}

void Metal::Metal4RaceTraceOnFrameEnd(u32 rp_efb_3d, u32 rp_efb_copy, u32 dc_fbfetch,
                                      u32 dc_alpha_discard)
{
  (void)rp_efb_copy;
  (void)dc_fbfetch;
  auto& ctx = GetMetal4();
  const int st = ctx.race_trace_state.load(std::memory_order_acquire);
  const bool is_active_race = (rp_efb_3d >= 8u && dc_alpha_discard >= 80u);
  if (st == 2)
  {
    if (is_active_race && ++ctx.race_trace_cooldown_frames >= 3600u)
    {
      ctx.race_trace_cooldown_frames = 0;
      ctx.race_trace_consec = 0;
      ctx.race_trace_gen.fetch_add(1u, std::memory_order_relaxed);
      ctx.race_trace_state.store(0, std::memory_order_release);
    }
    return;
  }
  if (st == 3)
  {
    if (++ctx.race_trace_wait_frames >= 8u)
    {
      int expected = 3;
      if (ctx.race_trace_state.compare_exchange_strong(expected, 2, std::memory_order_acq_rel))
        EmitRaceTraceAndClear(ctx);
    }
    return;
  }
  if (st == 1)
  {
    if (ctx.ts_heap && ctx.ts_freq > 0 && ctx.race_trace_frame_id != 0)
    {
      ctx.race_trace_wait_frames = 0;
      ctx.race_trace_state.store(3, std::memory_order_release);
    }
    else
    {
      int expected = 1;
      if (ctx.race_trace_state.compare_exchange_strong(expected, 2, std::memory_order_acq_rel))
        EmitRaceTraceAndClear(ctx);
    }
    return;
  }
  if (is_active_race)
  {
    if (++ctx.race_trace_consec >= 30u)
    {
      {
        std::lock_guard<std::mutex> lk(ctx.race_trace_mtx);
        ctx.race_trace_entries.clear();
        ctx.race_trace_entries.reserve(80u);
        ctx.race_trace_frame_id = 0;
      }
      ctx.race_trace_wait_frames = 0;
      ctx.race_trace_state.store(1, std::memory_order_release);
    }
  }
  else
  {
    ctx.race_trace_consec = 0;
  }
}

void Metal::Metal4RecordEfbTextureInfo(bool is_depth, int compression_type, int gpu_opt, u64 usage,
                                       u64 storage_mode, u64 tex_type)
{
  const size_t idx = is_depth ? 1u : 0u;
  auto& ctx = GetMetal4();
  ctx.efb_tex_comp[idx].store(compression_type, std::memory_order_relaxed);
  ctx.efb_tex_opt[idx].store(gpu_opt, std::memory_order_relaxed);
  ctx.efb_tex_usage[idx].store(usage, std::memory_order_relaxed);
  ctx.efb_tex_storage[idx].store(storage_mode, std::memory_order_relaxed);
  ctx.efb_tex_type[idx].store(tex_type, std::memory_order_relaxed);
}

void Metal::Metal4RecordCpuEncodeUs(u64 encode_us)
{
  if (encode_us != 0)
    GetMetal4().stats_cpu_encode_us.fetch_add(encode_us, std::memory_order_relaxed);
}

void Metal::Metal4RecordCpuGpuSyncWaitNs(u64 wait_ns)
{
  t_m4_thread_sync_wait_ns += wait_ns;
  auto& ctx = GetMetal4();
  ctx.stats_cpu_gpu_sync_wait_us.fetch_add(wait_ns / 1000u, std::memory_order_relaxed);
  ctx.stats_cpu_gpu_sync_count.fetch_add(1, std::memory_order_relaxed);
}

u64 Metal::Metal4ThreadSyncWaitNs()
{
  return t_m4_thread_sync_wait_ns;
}

void Metal::Metal4RecordBarrier(bool device_vis)
{
  auto& ctx = GetMetal4();
  ctx.stats_barriers.fetch_add(1, std::memory_order_relaxed);
  if (device_vis)
    ctx.stats_barriers_dev_vis.fetch_add(1, std::memory_order_relaxed);
}

void Metal::Metal4RecordDrawCall()
{
  GetMetal4().stats_draw_calls.fetch_add(1, std::memory_order_relaxed);
}

void Metal::Metal4RecordDrawCalls(u32 count)
{
  if (count != 0)
    GetMetal4().stats_draw_calls.fetch_add(count, std::memory_order_relaxed);
}

void Metal::Metal4RecordPassTraits(bool depth_free, bool is_clear, u32 rt_w, u32 rt_h, u32 fb_w,
                                   u32 fb_h)
{
  auto& ctx = GetMetal4();
  if (depth_free)
    ctx.stats_depth_free_passes.fetch_add(1, std::memory_order_relaxed);
  if (is_clear)
    ctx.stats_clear_passes.fetch_add(1, std::memory_order_relaxed);
  if (rt_w > 0 && rt_h > 0 && fb_w > 0 && fb_h > 0 && (rt_w < fb_w || rt_h < fb_h))
  {
    const u64 fb_area = static_cast<u64>(fb_w) * fb_h;
    const u64 rt_area = static_cast<u64>(rt_w) * rt_h;
    if (fb_area > rt_area)
    {
      const u64 saved_bps = ((fb_area - rt_area) * 10000ULL) / fb_area;
      ctx.stats_subrect_passes.fetch_add(1, std::memory_order_relaxed);
      ctx.stats_subrect_saved_bps.fetch_add(saved_bps, std::memory_order_relaxed);
    }
  }
}

void Metal::Metal4RecordSelfHealSplit()
{
  GetMetal4().stats_self_heal_splits.fetch_add(1, std::memory_order_relaxed);
}

bool Metal::IsMetal4Active()
{
  return GetMetal4().active.load(std::memory_order_acquire);
}

bool Metal::Metal4Init(id<MTLDevice> device)
{
  Metal4Shutdown();
#if DOL_HAS_METAL4_SDK
  if (!device)
    return false;
  if (@available(iOS 26.0, macOS 26.0, *))
  {
    if (![device supportsFamily:MTLGPUFamilyMetal4])
      return false;

    @autoreleasepool
    {
      auto& ctx = GetMetal4();
      NSError* err = nil;

      id<MTL4CommandQueue> q4 = [device newMTL4CommandQueue];
      if (!q4)
        return false;

      auto rdesc = MRCTransfer([MTLResidencySetDescriptor new]);
      [rdesc setInitialCapacity:512];
      [rdesc setLabel:@"Dolphin Metal4 Residency"];
      id<MTLResidencySet> rset = [device newResidencySetWithDescriptor:rdesc error:&err];
      if (!rset)
      {
        [q4 release];
        return false;
      }
      [rset commit];
      [q4 addResidencySet:rset];

      auto cdesc = MRCTransfer([MTL4CompilerDescriptor new]);
      [cdesc setLabel:@"Dolphin Metal4 Compiler"];
      id<MTL4Compiler> comp4 = [device newCompilerWithDescriptor:cdesc error:&err];
      if (!comp4)
      {
        [rset release];
        [q4 release];
        return false;
      }

      id<MTLSharedEvent> ev4 = [device newSharedEvent];
      if (!ev4)
      {
        [comp4 release];
        [rset release];
        [q4 release];
        return false;
      }
      [ev4 setLabel:@"Dolphin Metal4 Timeline"];

      auto make_arg_table = [&](NSUInteger max_bufs, NSUInteger max_texs,
                                NSUInteger max_samps) -> MRCOwned<id> {
        auto td = MRCTransfer([MTL4ArgumentTableDescriptor new]);
        [td setMaxBufferBindCount:max_bufs];
        [td setMaxTextureBindCount:max_texs];
        [td setMaxSamplerStateBindCount:max_samps];
        NSError* terr = nil;
        id<MTL4ArgumentTable> tbl = [device newArgumentTableWithDescriptor:td error:&terr];
        return tbl ? MRCTransfer(static_cast<id>(tbl)) : nullptr;
      };

      ctx.device = MRCRetain(device);
      ctx.queue4 = MRCTransfer(static_cast<id>(q4));
      ctx.residency_set = MRCTransfer(static_cast<id>(rset));
      ctx.compiler4 = MRCTransfer(static_cast<id>(comp4));
      // Allocate per-slot MTL4Compiler arenas lazily in Metal4CompileLibraryFromMSL()
      // and reclaim them via Metal4TrimIdleCompilerResources() once bursts settle.
      for (size_t i = 0; i < Metal4ContextState::kCompileLib4TotalSlots; ++i)
        ctx.compiler4_libs[i] = nullptr;
      ctx.compiler4_lib_rr.store(0, std::memory_order_relaxed);
      {
        std::unique_lock<std::shared_mutex> mlk(ctx.msl_lib_mtx);
        ctx.msl_lib_cache.clear();
      }
      ctx.msl_lib_cache_disabled.store(false, std::memory_order_release);
      ctx.compiler_idle_trim_needed.store(false, std::memory_order_relaxed);
      ctx.stats_msl_lib_hits.store(0, std::memory_order_relaxed);
      ctx.stats_msl_lib_compiles.store(0, std::memory_order_relaxed);
      ctx.stats_aot_hits.store(0, std::memory_order_relaxed);
      ctx.stats_aot_misses.store(0, std::memory_order_relaxed);
      ctx.stats_aot_adds.store(0, std::memory_order_relaxed);
      ctx.stats_aot_saves.store(0, std::memory_order_relaxed);
      ctx.stats_aot_init_loaded.store(0, std::memory_order_relaxed);
      ctx.stats_aot_init_bytes.store(0, std::memory_order_relaxed);
      ctx.stats_aot_init_failed.store(0, std::memory_order_relaxed);
      ctx.timeline_event4 = MRCTransfer(static_cast<id>(ev4));
      dispatch_queue_attr_t qattr = dispatch_queue_attr_make_with_qos_class(
          DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
      ctx.event_queue4 = dispatch_queue_create("dolphin.metal4.timeline", qattr);
      if (qattr)
        dispatch_release(qattr);
      if (ctx.event_queue4)
      {
        MTLSharedEventListener* listener =
            [[MTLSharedEventListener alloc] initWithDispatchQueue:ctx.event_queue4];
        if (listener)
          ctx.event_listener4 = MRCTransfer(static_cast<id>(listener));
      }
      ctx.vs_arg_table = make_arg_table(8, 0, 0);
      ctx.fs_arg_table = make_arg_table(8, 16, 16);
      ctx.cs_arg_table = make_arg_table(8, 16, 16);
      ctx.tex_cs_arg_table = make_arg_table(8, 16, 0);
      ctx.cached_rp_desc = MRCTransfer(static_cast<id>([MTL4RenderPassDescriptor new]));
      ctx.stats_render_passes.store(0, std::memory_order_relaxed);
      ctx.stats_compute_passes.store(0, std::memory_order_relaxed);
      ctx.stats_commits.store(0, std::memory_order_relaxed);
      ctx.stats_barriers.store(0, std::memory_order_relaxed);
      ctx.stats_barriers_dev_vis.store(0, std::memory_order_relaxed);
      ctx.stats_slot_waits.store(0, std::memory_order_relaxed);
      ctx.stats_residency_commits.store(0, std::memory_order_relaxed);
      ctx.stats_draw_calls.store(0, std::memory_order_relaxed);
      ctx.stats_depth_free_passes.store(0, std::memory_order_relaxed);
      ctx.stats_subrect_passes.store(0, std::memory_order_relaxed);
      ctx.stats_subrect_saved_bps.store(0, std::memory_order_relaxed);
      ctx.stats_clear_passes.store(0, std::memory_order_relaxed);
      ctx.stats_self_heal_splits.store(0, std::memory_order_relaxed);
      ctx.stats_next_drawable_us.store(0, std::memory_order_relaxed);
      ctx.stats_next_drawable_calls.store(0, std::memory_order_relaxed);
      ctx.stats_last_gpu_us.store(0, std::memory_order_relaxed);
      ctx.gpu_sample_counter = 0;
      ctx.stats_gpu_offscreen_us.store(0, std::memory_order_relaxed);
      ctx.stats_gpu_present_us.store(0, std::memory_order_relaxed);
      ctx.stats_gpu_frames.store(0, std::memory_order_relaxed);
      ctx.stats_gpu_frame_max_us.store(0, std::memory_order_relaxed);
      ctx.gpu_frame_seq = 1;
      for (size_t i = 0; i < Metal4ContextState::kGpuFrameRingSize; ++i)
      {
        ctx.gpu_frame_ring[i].frame_id.store(0, std::memory_order_relaxed);
        ctx.gpu_frame_ring[i].total_us.store(0, std::memory_order_relaxed);
      }
      ctx.stats_blit_tex_copies.store(0, std::memory_order_relaxed);
      ctx.stats_blit_downloads.store(0, std::memory_order_relaxed);
      ctx.stats_blit_uploads.store(0, std::memory_order_relaxed);
      ctx.stats_compute_dispatches.store(0, std::memory_order_relaxed);
      ctx.stats_rp_efb_3d.store(0, std::memory_order_relaxed);
      ctx.stats_rp_efb_copy.store(0, std::memory_order_relaxed);
      ctx.stats_rp_utility_other.store(0, std::memory_order_relaxed);
      ctx.stats_rp_present.store(0, std::memory_order_relaxed);
      ctx.stats_dc_fbfetch.store(0, std::memory_order_relaxed);
      ctx.stats_dc_alpha_discard.store(0, std::memory_order_relaxed);
      ctx.stats_cpu_encode_us.store(0, std::memory_order_relaxed);
      ctx.stats_cpu_gpu_sync_wait_us.store(0, std::memory_order_relaxed);
      ctx.stats_cpu_gpu_sync_count.store(0, std::memory_order_relaxed);
      ctx.stats_gpu_wall_us.store(0, std::memory_order_relaxed);
      ctx.last_gpu_wall_end_ns.store(0, std::memory_order_relaxed);
      ctx.stats_ad_tex.store(0, std::memory_order_relaxed);
      ctx.stats_ad_ras.store(0, std::memory_order_relaxed);
      ctx.stats_ad_other.store(0, std::memory_order_relaxed);
      ctx.stats_dc_uber.store(0, std::memory_order_relaxed);
      ctx.stats_half_tex_ok.store(0, std::memory_order_relaxed);
      ctx.stats_half_tex_warn.store(0, std::memory_order_relaxed);
      ctx.stats_half_tex_fail.store(0, std::memory_order_relaxed);
      ctx.stats_half_col_ok.store(0, std::memory_order_relaxed);
      ctx.stats_half_col_skip.store(0, std::memory_order_relaxed);
      ctx.stats_half_col_fail.store(0, std::memory_order_relaxed);
      ctx.stats_half_fbf_ok.store(0, std::memory_order_relaxed);
      ctx.stats_half_fbf_fail.store(0, std::memory_order_relaxed);
      for (size_t i = 0; i < static_cast<size_t>(Metal::Metal4GpuPassStage::Count); ++i)
        ctx.stats_gpu_stage_us[i].store(0, std::memory_order_relaxed);
      ctx.stats_gpu_ts_frames.store(0, std::memory_order_relaxed);
      for (auto& b : ctx.ts_frame_buckets)
        b = {};
      ctx.race_trace_state.store(0, std::memory_order_relaxed);
      ctx.race_trace_gen.fetch_add(1u, std::memory_order_relaxed);
      ctx.race_trace_consec = 0;
      ctx.race_trace_wait_frames = 0;
      ctx.race_trace_cooldown_frames = 0;
      {
        std::lock_guard<std::mutex> lk(ctx.race_trace_mtx);
        ctx.race_trace_entries.clear();
        ctx.race_trace_frame_id = 0;
      }
      ctx.ts_heap = nullptr;
      ctx.ts_freq = 0;
      if ([device respondsToSelector:@selector(queryTimestampFrequency)])
      {
        const u64 freq = [device queryTimestampFrequency];
        if (freq > 0)
        {
          auto chd = MRCTransfer([MTL4CounterHeapDescriptor new]);
          [chd setType:MTL4CounterHeapTypeTimestamp];
          const NSUInteger total_ts =
              static_cast<NSUInteger>(Metal4ContextState::kSlotCount) *
              Metal4ContextState::kMaxTsEntriesPerSlot;
          [chd setCount:total_ts];
          NSError* ch_err = nil;
          id<MTL4CounterHeap> heap = [device newCounterHeapWithDescriptor:chd error:&ch_err];
          if (heap)
          {
            [heap invalidateCounterRange:NSMakeRange(0, total_ts)];
            ctx.ts_heap = MRCTransfer(static_cast<id>(heap));
            ctx.ts_freq = freq;
          }
        }
      }

      bool slots_ok = true;
      for (int i = 0; i < Metal4ContextState::kSlotCount; ++i)
      {
        id<MTL4CommandAllocator> alloc = [device newCommandAllocator];
        id<MTL4CommandBuffer> cb = [device newCommandBuffer];
        if (!alloc || !cb)
        {
          [alloc release];
          [cb release];
          slots_ok = false;
          break;
        }
        ctx.slots[i].allocator = MRCTransfer(static_cast<id>(alloc));
        ctx.slots[i].cmdbuf = MRCTransfer(static_cast<id>(cb));
        ctx.slots[i].tick = 0;
        ctx.slots[i].ts_frame_id = 0;
        ctx.slots[i].in_use = false;
        ctx.slots[i].ts_enabled = false;
        ctx.slots[i].has_pending_ts = false;
        ctx.slots[i].ts_is_present = false;
        ctx.slots[i].ts_cursor = 0;
        ctx.slots[i].span_count = 0;
      }

      const MTLResourceOptions ring_opts = MTLResourceStorageModeShared |
                                           MTLResourceCPUCacheModeWriteCombined |
                                           MTLResourceHazardTrackingModeUntracked;
      ctx.inline_ring_buf = MRCTransfer([device
          newBufferWithLength:Metal4ContextState::kInlineRingSize
                      options:ring_opts]);
      if (ctx.inline_ring_buf)
      {
        [ctx.inline_ring_buf setLabel:@"Dolphin M4 Inline Uniform Ring"];
        ctx.inline_ring_ptr = static_cast<u8*>([ctx.inline_ring_buf contents]);
        ctx.inline_ring_gpu_addr = [ctx.inline_ring_buf gpuAddress];
      }

      if (!slots_ok || !ctx.vs_arg_table || !ctx.fs_arg_table || !ctx.cs_arg_table ||
          !ctx.tex_cs_arg_table || !ctx.inline_ring_buf || !ctx.inline_ring_ptr)
      {
        Metal4Shutdown();
        return false;
      }

      ctx.slot_cursor = 0;
      ctx.inline_cursor = 0;
      ctx.inline_dirty_halves = 0;
      ctx.inline_half_ticks[0] = 0;
      ctx.inline_half_ticks[1] = 0;
      ctx.timeline_seq.store(0, std::memory_order_release);
      ctx.completed_tick.store(0, std::memory_order_release);
      ctx.inflight_feedbacks.store(0, std::memory_order_release);
      ctx.active.store(true, std::memory_order_release);

      Metal4RegisterResource(ctx.inline_ring_buf.Get());
      if (ctx.ts_heap && [ctx.ts_heap.Get() conformsToProtocol:@protocol(MTLAllocation)])
        Metal4RegisterResource(ctx.ts_heap.Get());
      Metal4CommitResidencyIfNeeded();
      return true;
    }
  }
#else
  (void)device;
#endif
  return false;
}

void Metal::Metal4Shutdown()
{
  auto& ctx = GetMetal4();
  if (ctx.active.load(std::memory_order_acquire))
    Metal4WaitIdle();
  ctx.active.store(false, std::memory_order_release);

  @autoreleasepool
  {
#if DOL_HAS_METAL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *))
    {
      if (ctx.queue4 && ctx.attached_layer_rs)
      {
        [static_cast<id<MTL4CommandQueue>>(ctx.queue4.Get())
            removeResidencySet:static_cast<id<MTLResidencySet>>(ctx.attached_layer_rs.Get())];
      }
      if (ctx.queue4 && ctx.residency_set)
      {
        [static_cast<id<MTL4CommandQueue>>(ctx.queue4.Get())
            removeResidencySet:static_cast<id<MTLResidencySet>>(ctx.residency_set.Get())];
      }
    }
#endif
    {
      std::lock_guard<std::mutex> lk(ctx.res_mtx);
      ctx.deferred_removals.clear();
      ctx.res_refcounts.clear();
      ctx.residency_add_dirty = false;
      ctx.residency_remove_dirty = false;
      ctx.pending_removal_bytes = 0;
      ctx.pending_removal_count = 0;
      ctx.commits_since_removal_commit = 0;
      ctx.residency_work_pending.store(false, std::memory_order_release);
    }
    for (int i = 0; i < Metal4ContextState::kSlotCount; ++i)
    {
      ctx.slots[i].cmdbuf = nullptr;
      ctx.slots[i].allocator = nullptr;
      ctx.slots[i].tick = 0;
      ctx.slots[i].ts_frame_id = 0;
      ctx.slots[i].in_use = false;
      ctx.slots[i].ts_enabled = false;
      ctx.slots[i].has_pending_ts = false;
      ctx.slots[i].ts_is_present = false;
      ctx.slots[i].ts_cursor = 0;
      ctx.slots[i].span_count = 0;
    }
    for (auto& b : ctx.ts_frame_buckets)
      b = {};
    ctx.ts_heap = nullptr;
    ctx.ts_freq = 0;
    ctx.race_trace_state.store(0, std::memory_order_relaxed);
    ctx.race_trace_gen.fetch_add(1u, std::memory_order_relaxed);
    ctx.race_trace_consec = 0;
    ctx.race_trace_wait_frames = 0;
    ctx.race_trace_cooldown_frames = 0;
    {
      std::lock_guard<std::mutex> lk(ctx.race_trace_mtx);
      ctx.race_trace_entries.clear();
      ctx.race_trace_entries.shrink_to_fit();
      ctx.race_trace_frame_id = 0;
    }
    ctx.inline_ring_buf = nullptr;
    ctx.inline_ring_ptr = nullptr;
    ctx.inline_ring_gpu_addr = 0;
    ctx.inline_cursor = 0;
    ctx.inline_dirty_halves = 0;
    ctx.inline_half_ticks[0] = 0;
    ctx.inline_half_ticks[1] = 0;
    ctx.vs_arg_table = nullptr;
    ctx.fs_arg_table = nullptr;
    ctx.cs_arg_table = nullptr;
    ctx.tex_cs_arg_table = nullptr;
    ctx.cached_rp_desc = nullptr;
    ctx.event_listener4 = nullptr;
    ctx.timeline_event4 = nullptr;
    if (ctx.event_queue4)
    {
      dispatch_sync(ctx.event_queue4, ^{});
      dispatch_release(ctx.event_queue4);
      ctx.event_queue4 = nullptr;
    }
    {
      std::unique_lock<std::shared_mutex> mlk(ctx.msl_lib_mtx);
      ctx.msl_lib_cache.clear();
    }
    for (size_t i = 0; i < Metal4ContextState::kCompileLib4TotalSlots; ++i)
    {
      std::lock_guard<std::mutex> clk(ctx.compiler4_lib_mtx[i]);
      ctx.compiler4_libs[i] = nullptr;
    }
    ctx.compiler4 = nullptr;
    ctx.attached_layer_rs = nullptr;
    ctx.residency_set = nullptr;
    ctx.queue4 = nullptr;
    ctx.device = nullptr;
    ctx.timeline_seq.store(0, std::memory_order_release);
    ctx.completed_tick.store(0, std::memory_order_release);
    ctx.inflight_feedbacks.store(0, std::memory_order_release);
  }
}

id Metal::Metal4CommandQueue()
{
  return GetMetal4().queue4.Get();
}

id Metal::Metal4ResidencySet()
{
  return GetMetal4().residency_set.Get();
}

id Metal::Metal4Compiler()
{
  return GetMetal4().compiler4.Get();
}

id Metal::Metal4VsArgTable()
{
  return GetMetal4().vs_arg_table.Get();
}

id Metal::Metal4FsArgTable()
{
  return GetMetal4().fs_arg_table.Get();
}

id Metal::Metal4CsArgTable()
{
  return GetMetal4().cs_arg_table.Get();
}

id Metal::Metal4TexCsArgTable()
{
  return GetMetal4().tex_cs_arg_table.Get();
}

void Metal::Metal4RecordAotArchiveStats(bool hit, bool added, bool saved)
{
  auto& ctx = GetMetal4();
  if (hit)
    ctx.stats_aot_hits.fetch_add(1, std::memory_order_relaxed);
  else if (!added && !saved)
    ctx.stats_aot_misses.fetch_add(1, std::memory_order_relaxed);
  if (added)
    ctx.stats_aot_adds.fetch_add(1, std::memory_order_relaxed);
  if (saved)
    ctx.stats_aot_saves.fetch_add(1, std::memory_order_relaxed);
}

void Metal::Metal4RecordAotArchiveInit(u64 loaded_shards, u64 bytes, u64 failed_shards)
{
  auto& ctx = GetMetal4();
  ctx.stats_aot_init_loaded.store(loaded_shards, std::memory_order_relaxed);
  ctx.stats_aot_init_bytes.store(bytes, std::memory_order_relaxed);
  ctx.stats_aot_init_failed.store(failed_shards, std::memory_order_relaxed);
}

void Metal::Metal4ClearMslLibraryCache()
{
  auto& ctx = GetMetal4();
  ctx.msl_lib_cache_disabled.store(true, std::memory_order_release);
  std::unique_lock<std::shared_mutex> lk(ctx.msl_lib_mtx);
  ctx.msl_lib_cache.clear();
}

void Metal::Metal4TrimIdleCompilerResources()
{
  auto& ctx = GetMetal4();
#if DOL_HAS_METAL4_SDK
  if (@available(iOS 26.0, macOS 26.0, *))
  {
    for (size_t i = 0; i < Metal4ContextState::kCompileLib4TotalSlots; ++i)
    {
      std::unique_lock<std::mutex> lk(ctx.compiler4_lib_mtx[i], std::try_to_lock);
      if (lk.owns_lock())
      {
        @autoreleasepool
        {
          ctx.compiler4_libs[i] = nullptr;
        }
      }
    }
  }
#endif
  {
    std::unique_lock<std::shared_mutex> wlk(ctx.msl_lib_mtx);
    @autoreleasepool
    {
      ctx.msl_lib_cache.clear();
    }
  }
  ctx.compiler_idle_trim_needed.store(false, std::memory_order_release);
}

bool Metal::Metal4ConsumeIdleTrimNeeded()
{
  return GetMetal4().compiler_idle_trim_needed.exchange(false, std::memory_order_acq_rel);
}

MRCOwned<id<MTLLibrary>> Metal::Metal4CompileLibraryFromMSL(id<MTLDevice> device,
                                                            const std::string& msl,
                                                            bool is_foreground,
                                                            NSError** out_error)
{
  if (!device || msl.empty())
    return nullptr;

  auto& ctx = GetMetal4();
  // Dual 64-bit FNV-1a hash (forward + seeded reverse) for collision-free RAM dedup.
  u64 h1 = 14695981039346656037ULL;
  u64 h2 = 0xCBF29CE484222325ULL ^ 0x9E3779B97F4A7C15ULL;
  const u8* bytes = reinterpret_cast<const u8*>(msl.data());
  const size_t len = msl.size();
  for (size_t i = 0; i < len; ++i)
  {
    h1 = (h1 ^ bytes[i]) * 1099511628211ULL;
    h2 = (h2 ^ bytes[len - 1u - i]) * 1099511628211ULL;
  }
  const Metal4ContextState::MslLibKey key{h1, h2, len};
  {
    std::shared_lock<std::shared_mutex> rlk(ctx.msl_lib_mtx);
    if (auto it = ctx.msl_lib_cache.find(key); it != ctx.msl_lib_cache.end() && it->second)
    {
      ctx.stats_msl_lib_hits.fetch_add(1, std::memory_order_relaxed);
      if (out_error)
        *out_error = nil;
      return it->second;
    }
  }

  auto compile_opts = MRCTransfer([MTLCompileOptions new]);
#if TARGET_OS_IOS
  [compile_opts setLanguageVersion:MTLLanguageVersion3_1];
#endif
  if (@available(iOS 18.0, macOS 15.0, *))
  {
    [compile_opts setMathMode:MTLMathModeFast];
    [compile_opts setMathFloatingPointFunctions:MTLMathFloatingPointFunctionsFast];
  }
  else
  {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [compile_opts setFastMathEnabled:YES];
#pragma clang diagnostic pop
  }

  auto ns_src = MRCTransfer([[NSString alloc] initWithBytes:msl.data()
                                                     length:msl.size()
                                                   encoding:NSUTF8StringEncoding]);
  if (!ns_src)
    return nullptr;

  MRCOwned<id<MTLLibrary>> lib;
  NSError* local_err = nil;

#if DOL_HAS_METAL4_SDK
  if (ctx.active.load(std::memory_order_acquire))
  {
    if (@available(iOS 26.0, macOS 26.0, *))
    {
      size_t slot = Metal4ContextState::kCompileLib4AsyncSlots;  // slot 3: foreground
      std::unique_lock<std::mutex> clk;
      if (is_foreground)
      {
        clk = std::unique_lock<std::mutex>(ctx.compiler4_lib_mtx[slot]);
      }
      else
      {
        const size_t start =
            ctx.compiler4_lib_rr.fetch_add(1u, std::memory_order_relaxed) %
            Metal4ContextState::kCompileLib4AsyncSlots;
        bool acquired = false;
        for (size_t i = 0; i < Metal4ContextState::kCompileLib4AsyncSlots; ++i)
        {
          const size_t cand = (start + i) % Metal4ContextState::kCompileLib4AsyncSlots;
          std::unique_lock<std::mutex> try_lk(ctx.compiler4_lib_mtx[cand], std::try_to_lock);
          if (try_lk.owns_lock())
          {
            slot = cand;
            clk = std::move(try_lk);
            acquired = true;
            break;
          }
        }
        if (!acquired)
        {
          slot = start;
          clk = std::unique_lock<std::mutex>(ctx.compiler4_lib_mtx[slot]);
        }
      }
      if (!ctx.compiler4_libs[slot])
      {
        @autoreleasepool
        {
          auto cdesc = MRCTransfer([MTL4CompilerDescriptor new]);
          [cdesc setLabel:[NSString stringWithFormat:@"Dolphin.LibCompiler4.%zu", slot]];
          NSError* cerr = nil;
          id<MTL4Compiler> lcomp = [device newCompilerWithDescriptor:cdesc error:&cerr];
          if (lcomp)
            ctx.compiler4_libs[slot] = MRCTransfer(static_cast<id>(lcomp));
        }
      }
      id comp_obj = ctx.compiler4_libs[slot].Get() ? ctx.compiler4_libs[slot].Get()
                                                   : ctx.compiler4.Get();
      if (comp_obj)
      {
        auto ldesc = MRCTransfer([MTL4LibraryDescriptor new]);
        [ldesc.Get() setSource:ns_src.Get()];
        [ldesc.Get() setOptions:compile_opts.Get()];
        id<MTLLibrary> raw_lib = nil;
        @try
        {
          raw_lib = [static_cast<id<MTL4Compiler>>(comp_obj) newLibraryWithDescriptor:ldesc.Get()
                                                                                error:&local_err];
        }
        @catch (NSException*)
        {
          raw_lib = nil;
        }
        if (raw_lib)
          lib = MRCTransfer(raw_lib);
      }
    }
  }
#else
  (void)is_foreground;
#endif

  if (!lib)
  {
    local_err = nil;
    id<MTLLibrary> raw_lib = [device newLibraryWithSource:ns_src.Get()
                                                  options:compile_opts.Get()
                                                    error:&local_err];
    if (raw_lib)
      lib = MRCTransfer(raw_lib);
  }

  if (out_error)
    *out_error = local_err;

  if (lib)
  {
    ctx.stats_msl_lib_compiles.fetch_add(1, std::memory_order_relaxed);
    ctx.compiler_idle_trim_needed.store(true, std::memory_order_release);
    if (!ctx.msl_lib_cache_disabled.load(std::memory_order_acquire))
    {
      std::unique_lock<std::shared_mutex> wlk(ctx.msl_lib_mtx);
      if (ctx.msl_lib_cache.size() < Metal4ContextState::kMaxCachedMslLibraries)
        ctx.msl_lib_cache.try_emplace(key, lib);
    }
  }
  return lib;
}

void Metal::Metal4RegisterResource(id alloc)
{
#if DOL_HAS_METAL4_SDK
  auto& ctx = GetMetal4();
  if (!alloc || !ctx.active.load(std::memory_order_acquire) || !ctx.residency_set)
    return;
  if (@available(iOS 26.0, macOS 26.0, *))
  {
    std::lock_guard<std::mutex> lk(ctx.res_mtx);
    const void* key = static_cast<const void*>(alloc);
    int& count = ctx.res_refcounts[key];
    if (count == 0)
    {
      [static_cast<id<MTLResidencySet>>(ctx.residency_set.Get())
          addAllocation:static_cast<id<MTLAllocation>>(alloc)];
      ctx.residency_add_dirty = true;
      ctx.residency_work_pending.store(true, std::memory_order_release);
    }
    ++count;
  }
#else
  (void)alloc;
#endif
}

void Metal::Metal4UnregisterResource(id alloc)
{
#if DOL_HAS_METAL4_SDK
  auto& ctx = GetMetal4();
  if (!alloc || !ctx.active.load(std::memory_order_acquire) || !ctx.residency_set)
    return;
  if (@available(iOS 26.0, macOS 26.0, *))
  {
    // Guard across the current uncommitted batch plus follow-up offscreen/present commits so
    // transient textures/buffers can never be evicted from MTLResidencySet while
    // still referenced by an in-flight upload, render, or FrameGen handoff.
    const u64 retire_tick = ctx.timeline_seq.load(std::memory_order_acquire) + 3;
    const size_t bytes =
        static_cast<size_t>([static_cast<id<MTLAllocation>>(alloc) allocatedSize]);
    std::lock_guard<std::mutex> lk(ctx.res_mtx);
    ctx.deferred_removals.push_back({MRCRetain(alloc), retire_tick, bytes});
    ctx.residency_work_pending.store(true, std::memory_order_release);
  }
#else
  (void)alloc;
#endif
}

void Metal::Metal4AttachLayerResidencySet(CAMetalLayer* layer)
{
#if DOL_HAS_METAL4_SDK
  auto& ctx = GetMetal4();
  if (!layer || !ctx.active.load(std::memory_order_acquire) || !ctx.queue4)
    return;
  if (@available(iOS 26.0, macOS 26.0, *))
  {
    @autoreleasepool
    {
      id<MTLResidencySet> layer_rs = [layer residencySet];
      if (!layer_rs || layer_rs == ctx.attached_layer_rs.Get())
        return;
      id<MTL4CommandQueue> q4 = static_cast<id<MTL4CommandQueue>>(ctx.queue4.Get());
      if (ctx.attached_layer_rs)
        [q4 removeResidencySet:static_cast<id<MTLResidencySet>>(ctx.attached_layer_rs.Get())];
      [q4 addResidencySet:layer_rs];
      ctx.attached_layer_rs = MRCRetain(static_cast<id>(layer_rs));
    }
  }
#else
  (void)layer;
#endif
}

void Metal::Metal4CommitResidencyIfNeeded(bool force_removals, bool drain_all)
{
#if DOL_HAS_METAL4_SDK
  auto& ctx = GetMetal4();
  if (!ctx.active.load(std::memory_order_acquire) || !ctx.residency_set)
    return;
  if (!force_removals && !drain_all && !ctx.residency_work_pending.load(std::memory_order_acquire))
    return;
  if (@available(iOS 26.0, macOS 26.0, *))
  {
    const u64 done_tick = drain_all ? UINT64_MAX : Metal4CompletedTick();
    std::lock_guard<std::mutex> lk(ctx.res_mtx);
    DrainDeferredResidencyRemovalsLocked(ctx, done_tick);
    if (ctx.residency_remove_dirty)
      ++ctx.commits_since_removal_commit;
    // Additions MUST commit before GPU submission; small removals are batched so transient
    // textures never trigger 7-22 [MTLResidencySet commit]/s page-table rebuilds, while large
    // (>= 2 MiB, e.g. 4x EFB/XFB) retirements commit immediately to keep RAM low.
    const bool must_commit =
        ctx.residency_add_dirty ||
        (ctx.residency_remove_dirty &&
         (force_removals || drain_all ||
          ctx.pending_removal_bytes >= Metal4ContextState::kRemovalCommitBytesThreshold ||
          ctx.pending_removal_count >= Metal4ContextState::kRemovalCommitCountThreshold ||
          ctx.commits_since_removal_commit >= Metal4ContextState::kRemovalCommitCadence));
    if (must_commit)
    {
      [static_cast<id<MTLResidencySet>>(ctx.residency_set.Get()) commit];
      ctx.residency_add_dirty = false;
      ctx.residency_remove_dirty = false;
      ctx.pending_removal_bytes = 0;
      ctx.pending_removal_count = 0;
      ctx.commits_since_removal_commit = 0;
      ctx.stats_residency_commits.fetch_add(1, std::memory_order_relaxed);
    }
    ctx.residency_work_pending.store(
        ctx.residency_add_dirty || ctx.residency_remove_dirty || !ctx.deferred_removals.empty(),
        std::memory_order_release);
  }
#else
  (void)force_removals;
  (void)drain_all;
#endif
}

u64 Metal::Metal4LastSubmittedTick()
{
  return GetMetal4().timeline_seq.load(std::memory_order_acquire);
}

u64 Metal::Metal4CompletedTick()
{
  auto& ctx = GetMetal4();
  u64 done = ctx.completed_tick.load(std::memory_order_acquire);
#if DOL_HAS_METAL4_SDK
  if (ctx.timeline_event4)
  {
    if (@available(iOS 26.0, macOS 26.0, *))
    {
      const u64 ev_val = [static_cast<id<MTLSharedEvent>>(ctx.timeline_event4.Get()) signaledValue];
      if (ev_val > done)
        done = ev_val;
    }
  }
#endif
  return done;
}

void Metal::Metal4WaitTick(u64 target_tick)
{
  if (target_tick == 0)
    return;
  auto& ctx = GetMetal4();
  if (!ctx.active.load(std::memory_order_acquire))
    return;
  if (Metal4CompletedTick() >= target_tick)
    return;

  const u64 sync_t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
#if DOL_HAS_METAL4_SDK
  if (@available(iOS 26.0, macOS 26.0, *))
  {
    id<MTLSharedEvent> ev = static_cast<id<MTLSharedEvent>>(ctx.timeline_event4.Get());
    MTLSharedEventListener* listener =
        static_cast<MTLSharedEventListener*>(ctx.event_listener4.Get());
    if (ev && listener)
    {
      auto state = std::make_shared<Metal4TickWaitState>();
      AttachMetal4TickListener(ev, listener, target_tick, state);
      const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
      std::unique_lock<std::mutex> lk(state->mtx);
      state->cv.wait_until(lk, deadline, [&] {
        return state->signaled || Metal4CompletedTick() >= target_tick;
      });
      Metal4RecordCpuGpuSyncWaitNs(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - sync_t0);
      return;
    }
  }
#endif

  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
  std::unique_lock<std::mutex> lk(ctx.wait_mtx);
  while (Metal4CompletedTick() < target_tick)
  {
    if (std::chrono::steady_clock::now() >= deadline)
      break;
    ctx.wait_cv.wait_for(lk, std::chrono::microseconds(200));
  }
  Metal4RecordCpuGpuSyncWaitNs(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - sync_t0);
}

void Metal::Metal4WaitIdle()
{
  auto& ctx = GetMetal4();
  if (!ctx.active.load(std::memory_order_acquire))
    return;
  const u64 target = ctx.timeline_seq.load(std::memory_order_acquire);
  if (target > 0)
    Metal4WaitTick(target);

  // Also wait until all in-flight Metal 4 commit feedback handlers have returned
  // (mirrors [MTLCommandBuffer waitUntilCompleted] semantics for PrepareForShutdown).
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
  std::unique_lock<std::mutex> lk(ctx.wait_mtx);
  while (ctx.inflight_feedbacks.load(std::memory_order_acquire) > 0)
  {
    if (std::chrono::steady_clock::now() >= deadline)
      break;
    ctx.wait_cv.wait_for(lk, std::chrono::milliseconds(1));
  }
  lk.unlock();
  Metal4CommitResidencyIfNeeded(true, true);
}

int Metal::Metal4AcquireSlot(id* out_cb4, NSString* label)
{
  if (out_cb4)
    *out_cb4 = nil;
#if DOL_HAS_METAL4_SDK
  auto& ctx = GetMetal4();
  if (!ctx.active.load(std::memory_order_acquire))
    return -1;
  if (@available(iOS 26.0, macOS 26.0, *))
  {
    auto drain_completed_ts = [&](u64 done_t) {
      if (!ctx.ts_heap || ctx.ts_freq == 0)
        return;
      bool any_pending = false;
      for (int i = 0; i < Metal4ContextState::kSlotCount; ++i)
      {
        const auto& s = ctx.slots[i];
        if (!s.in_use && s.has_pending_ts && s.tick <= done_t)
        {
          any_pending = true;
          break;
        }
      }
      if (!any_pending)
        return;
      @autoreleasepool
      {
        id<MTL4CounterHeap> heap = static_cast<id<MTL4CounterHeap>>(ctx.ts_heap.Get());
        const double ticks_to_us = 1000000.0 / static_cast<double>(ctx.ts_freq);
        auto resolve_slot = [&](int idx, bool present_pass) {
          auto& s = ctx.slots[idx];
          if (s.in_use || !s.has_pending_ts || s.tick > done_t || s.ts_is_present != present_pass)
            return;
          auto& b = ctx.ts_frame_buckets[s.ts_frame_id & 15u];
          if (b.frame_id != s.ts_frame_id)
          {
            b = {};
            b.frame_id = s.ts_frame_id;
          }
          const int rstate = ctx.race_trace_state.load(std::memory_order_acquire);
          const bool match_race_trace =
              (rstate == 1 || rstate == 3) && ctx.race_trace_frame_id != 0 &&
              s.ts_frame_id == ctx.race_trace_frame_id;
          if (s.ts_cursor > 0)
          {
            const NSUInteger base =
                static_cast<NSUInteger>(idx) * Metal4ContextState::kMaxTsEntriesPerSlot;
            if (s.span_count > 0)
            {
              NSData* data = [heap resolveCounterRange:NSMakeRange(base, s.ts_cursor)];
              if (data && [data length] >=
                              static_cast<size_t>(s.ts_cursor) * sizeof(MTL4TimestampHeapEntry))
              {
                const auto* entries = static_cast<const MTL4TimestampHeapEntry*>([data bytes]);
                const u32 safe_spans =
                    std::min<u32>(s.span_count, Metal4ContextState::kMaxGpuSpansPerSlot);
                double trace_span_us[Metal4ContextState::kMaxGpuSpansPerSlot];
                if (match_race_trace)
                {
                  for (u32 si = 0; si < safe_spans; ++si)
                    trace_span_us[si] = -1.0;
                }
                for (u32 si = 0; si < safe_spans; ++si)
                {
                  const auto& sp = s.spans[si];
                  if (sp.start_idx < s.ts_cursor && sp.end_idx < s.ts_cursor &&
                      sp.stage < static_cast<u8>(Metal::Metal4GpuPassStage::Count))
                  {
                    const u64 t0 = entries[sp.start_idx].timestamp;
                    const u64 t1 = entries[sp.end_idx].timestamp;
                    if (t0 != 0 && t1 > t0)
                    {
                      const double dt_us = static_cast<double>(t1 - t0) * ticks_to_us;
                      if (std::isfinite(dt_us) && dt_us > 0.0 && dt_us < 500000.0)
                      {
                        b.stage_us[sp.stage] += static_cast<u64>(dt_us);
                        if (match_race_trace)
                          trace_span_us[si] = dt_us;
                      }
                    }
                  }
                }
                if (match_race_trace)
                {
                  std::lock_guard<std::mutex> rlk(ctx.race_trace_mtx);
                  for (u32 si = 0; si < safe_spans; ++si)
                  {
                    if (trace_span_us[si] < 0.0)
                      continue;
                    const int tok = static_cast<int>(s.spans[si].start_idx);
                    for (auto& re : ctx.race_trace_entries)
                    {
                      if (re.slot_idx == idx && re.ts_tok == tok && re.gpu_us < 0.0)
                      {
                        re.gpu_us = trace_span_us[si];
                        break;
                      }
                    }
                  }
                }
              }
            }
            [heap invalidateCounterRange:NSMakeRange(base, s.ts_cursor)];
          }
          if (present_pass)
          {
            for (size_t st = 0; st < static_cast<size_t>(Metal::Metal4GpuPassStage::Count); ++st)
            {
              if (b.stage_us[st] > 0)
                ctx.stats_gpu_stage_us[st].fetch_add(b.stage_us[st], std::memory_order_relaxed);
            }
            ctx.stats_gpu_ts_frames.fetch_add(1, std::memory_order_relaxed);
            b = {};
            if (match_race_trace)
            {
              int expected = 3;
              if (ctx.race_trace_state.compare_exchange_strong(expected, 2,
                                                               std::memory_order_acq_rel))
              {
                EmitRaceTraceAndClear(ctx);
              }
            }
          }
          s.has_pending_ts = false;
          s.ts_is_present = false;
          s.ts_cursor = 0;
          s.span_count = 0;
        };
        // Resolve offscreen/upload slots first, then present slots so offscreen + present spans
        // for the same sampled frame flush atomically with stats_gpu_ts_frames.
        for (int i = 0; i < Metal4ContextState::kSlotCount; ++i)
          resolve_slot(i, false);
        for (int i = 0; i < Metal4ContextState::kSlotCount; ++i)
          resolve_slot(i, true);
      }
    };

    u64 done_tick = Metal4CompletedTick();
    drain_completed_ts(done_tick);
    int chosen = -1;
    // Prefer an already-completed free slot before waiting.
    for (int k = 0; k < Metal4ContextState::kSlotCount; ++k)
    {
      const int idx = (ctx.slot_cursor + k) % Metal4ContextState::kSlotCount;
      auto& s = ctx.slots[idx];
      if (!s.in_use && s.tick <= done_tick)
      {
        chosen = idx;
        break;
      }
    }
    if (chosen < 0)
    {
      // All non-in-use slots are still in flight on GPU; wait for the oldest one.
      u64 oldest_tick = UINT64_MAX;
      for (int k = 0; k < Metal4ContextState::kSlotCount; ++k)
      {
        const int idx = (ctx.slot_cursor + k) % Metal4ContextState::kSlotCount;
        auto& s = ctx.slots[idx];
        if (!s.in_use && s.tick < oldest_tick)
        {
          oldest_tick = s.tick;
          chosen = idx;
        }
      }
      if (chosen < 0)
        return -1;
      if (oldest_tick > 0 && oldest_tick != UINT64_MAX)
      {
        ctx.stats_slot_waits.fetch_add(1, std::memory_order_relaxed);
        Metal4WaitTick(oldest_tick);
        done_tick = Metal4CompletedTick();
        drain_completed_ts(done_tick);
      }
    }

    auto& slot = ctx.slots[chosen];
    slot.in_use = true;
    slot.ts_frame_id = ctx.gpu_frame_seq;
    bool is_trace_frame = false;
    if (ctx.race_trace_state.load(std::memory_order_acquire) == 1)
    {
      std::lock_guard<std::mutex> rlk(ctx.race_trace_mtx);
      if (ctx.race_trace_frame_id == 0)
        ctx.race_trace_frame_id = ctx.gpu_frame_seq;
      is_trace_frame = (ctx.gpu_frame_seq == ctx.race_trace_frame_id);
    }
    slot.ts_enabled =
        (ctx.ts_heap && ctx.ts_freq > 0 &&
         (is_trace_frame || ((ctx.gpu_frame_seq & Metal4ContextState::kTsSampleMask) == 0u)));
    slot.has_pending_ts = false;
    slot.ts_is_present = false;
    slot.ts_cursor = 0;
    slot.span_count = 0;
    ctx.slot_cursor = (chosen + 1) % Metal4ContextState::kSlotCount;
    id<MTL4CommandAllocator> alloc = static_cast<id<MTL4CommandAllocator>>(slot.allocator.Get());
    id<MTL4CommandBuffer> cb = static_cast<id<MTL4CommandBuffer>>(slot.cmdbuf.Get());
    if (!alloc || !cb)
    {
      slot.in_use = false;
      return -1;
    }
    [alloc reset];
    [cb beginCommandBufferWithAllocator:alloc];
    if (label)
      [cb setLabel:label];
    if (out_cb4)
      *out_cb4 = static_cast<id>(cb);
    return chosen;
  }
#else
  (void)label;
#endif
  return -1;
}

void Metal::Metal4DiscardSlot(int slot_idx)
{
#if DOL_HAS_METAL4_SDK
  auto& ctx = GetMetal4();
  if (slot_idx < 0 || slot_idx >= Metal4ContextState::kSlotCount)
    return;
  auto& slot = ctx.slots[slot_idx];
  if (!slot.in_use)
    return;
  if (@available(iOS 26.0, macOS 26.0, *))
  {
    if (slot.cmdbuf)
      [static_cast<id<MTL4CommandBuffer>>(slot.cmdbuf.Get()) endCommandBuffer];
    if (slot.ts_cursor > 0 && ctx.ts_heap)
    {
      const NSUInteger base =
          static_cast<NSUInteger>(slot_idx) * Metal4ContextState::kMaxTsEntriesPerSlot;
      [static_cast<id<MTL4CounterHeap>>(ctx.ts_heap.Get())
          invalidateCounterRange:NSMakeRange(base, slot.ts_cursor)];
    }
  }
  slot.tick = 0;
  slot.ts_frame_id = 0;
  slot.in_use = false;
  slot.ts_enabled = false;
  slot.has_pending_ts = false;
  slot.ts_is_present = false;
  slot.ts_cursor = 0;
  slot.span_count = 0;
#else
  (void)slot_idx;
#endif
}

std::pair<u64, void*> Metal::Metal4AllocateInline(u32 size, u32 align)
{
  auto& ctx = GetMetal4();
  if (!ctx.inline_ring_buf || !ctx.inline_ring_ptr || size == 0 ||
      size > (Metal4ContextState::kInlineRingSize / 2u))
  {
    return {0, nullptr};
  }
  const u32 alignment = std::max<u32>(16u, align);
  u32 off = (ctx.inline_cursor + alignment - 1u) & ~(alignment - 1u);
  const u32 half = Metal4ContextState::kInlineRingSize / 2u;
  const u32 prev_half = (ctx.inline_cursor < half) ? 0u : 1u;
  // Never straddle the half-ring boundary so every allocation belongs to a single
  // GPU-tick-protected half and always waits before reusing the opposite half.
  if (off < half && off + size > half)
    off = half;
  if (off + size > Metal4ContextState::kInlineRingSize)
    off = 0;
  const u32 next_half = (off < half) ? 0u : 1u;
  if (next_half != prev_half || (off == 0 && ctx.inline_cursor > 0))
  {
    const u64 protect_tick = ctx.inline_half_ticks[next_half];
    if (protect_tick > 0)
      Metal4WaitTick(protect_tick);
  }
  ctx.inline_cursor = off + size;
  ctx.inline_dirty_halves |= (1u << next_half);
  const u64 conservative_tick = ctx.timeline_seq.load(std::memory_order_acquire) + 1;
  if (ctx.inline_half_ticks[next_half] < conservative_tick)
    ctx.inline_half_ticks[next_half] = conservative_tick;
  return {ctx.inline_ring_gpu_addr + off, ctx.inline_ring_ptr + off};
}

MRCOwned<id> Metal::Metal4CreateRenderEncoder(id cb4, MTLRenderPassDescriptor* m3_desc,
                                              id<MTLBuffer> visibility_buffer, NSString* label,
                                              u32 after_stages_for_vertex,
                                              u32 after_stages_for_fragment,
                                              u32 render_target_width,
                                              u32 render_target_height,
                                              bool fs_device_visibility)
{
#if DOL_HAS_METAL4_SDK
  if (!cb4 || !m3_desc)
    return nullptr;
  if (@available(iOS 26.0, macOS 26.0, *))
  {
    @autoreleasepool
    {
      auto& ctx = GetMetal4();
      MTL4RenderPassDescriptor* d4 =
          static_cast<MTL4RenderPassDescriptor*>(ctx.cached_rp_desc.Get());
      MRCOwned<id> temp_rp_desc;
      if (!d4)
      {
        temp_rp_desc = MRCTransfer(static_cast<id>([MTL4RenderPassDescriptor new]));
        d4 = static_cast<MTL4RenderPassDescriptor*>(temp_rp_desc.Get());
      }
      for (NSUInteger i = 0; i < 4; ++i)
      {
        MTLRenderPassColorAttachmentDescriptor* sc = m3_desc.colorAttachments[i];
        MTLRenderPassColorAttachmentDescriptor* dc = d4.colorAttachments[i];
        if (!sc || !sc.texture)
        {
          if (dc.texture != nil || dc.resolveTexture != nil)
          {
            dc.texture = nil;
            dc.resolveTexture = nil;
            dc.level = 0;
            dc.slice = 0;
            dc.depthPlane = 0;
            dc.loadAction = MTLLoadActionDontCare;
            dc.storeAction = MTLStoreActionDontCare;
          }
          continue;
        }
        dc.texture = sc.texture;
        dc.level = sc.level;
        dc.slice = sc.slice;
        dc.depthPlane = sc.depthPlane;
        dc.resolveTexture = sc.resolveTexture;
        dc.resolveLevel = sc.resolveLevel;
        dc.resolveSlice = sc.resolveSlice;
        dc.loadAction = sc.loadAction;
        dc.storeAction = sc.storeAction;
        dc.clearColor = sc.clearColor;
      }
      MTLRenderPassDepthAttachmentDescriptor* dd = d4.depthAttachment;
      if (m3_desc.depthAttachment && m3_desc.depthAttachment.texture)
      {
        MTLRenderPassDepthAttachmentDescriptor* sd = m3_desc.depthAttachment;
        dd.texture = sd.texture;
        dd.level = sd.level;
        dd.slice = sd.slice;
        dd.loadAction = sd.loadAction;
        dd.storeAction = sd.storeAction;
        dd.clearDepth = sd.clearDepth;
      }
      else if (dd.texture != nil)
      {
        dd.texture = nil;
        dd.level = 0;
        dd.slice = 0;
        dd.loadAction = MTLLoadActionDontCare;
        dd.storeAction = MTLStoreActionDontCare;
      }
      MTLRenderPassStencilAttachmentDescriptor* ds = d4.stencilAttachment;
      if (m3_desc.stencilAttachment && m3_desc.stencilAttachment.texture)
      {
        MTLRenderPassStencilAttachmentDescriptor* ss = m3_desc.stencilAttachment;
        ds.texture = ss.texture;
        ds.level = ss.level;
        ds.slice = ss.slice;
        ds.loadAction = ss.loadAction;
        ds.storeAction = ss.storeAction;
        ds.clearStencil = ss.clearStencil;
      }
      else if (ds.texture != nil)
      {
        ds.texture = nil;
        ds.level = 0;
        ds.slice = 0;
        ds.loadAction = MTLLoadActionDontCare;
        ds.storeAction = MTLStoreActionDontCare;
      }
      d4.visibilityResultBuffer = visibility_buffer;
      const bool constrained = (render_target_width > 0 && render_target_height > 0);
      d4.renderTargetWidth = constrained ? render_target_width : 0;
      d4.renderTargetHeight = constrained ? render_target_height : 0;

      id<MTL4RenderCommandEncoder> enc4 =
          [static_cast<id<MTL4CommandBuffer>>(cb4) renderCommandEncoderWithDescriptor:d4];
      // Immediately release texture/buffer references from the reusable descriptor so it never
      // retains a CAMetalDrawable texture or EFB attachment across passes or frame boundaries.
      d4.renderTargetWidth = 0;
      d4.renderTargetHeight = 0;
      for (NSUInteger i = 0; i < 4; ++i)
      {
        MTLRenderPassColorAttachmentDescriptor* dc = d4.colorAttachments[i];
        if (dc.texture != nil)
          dc.texture = nil;
        if (dc.resolveTexture != nil)
          dc.resolveTexture = nil;
      }
      if (dd.texture != nil)
        dd.texture = nil;
      if (ds.texture != nil)
        ds.texture = nil;
      if (d4.visibilityResultBuffer != nil)
        d4.visibilityResultBuffer = nil;
      if (!enc4)
        return nullptr;
      ctx.stats_render_passes.fetch_add(1, std::memory_order_relaxed);
      if (label)
        [enc4 setLabel:label];
      // Targeted consumer-only barriers: avoid blocking MTLStageVertex when only
      // Fragment consumers read prior Fragment/Blit/Dispatch writes so Apple Silicon
      // TBDR Geometry/Tiler runs in parallel with the previous pass's Fragment shading.
      const MTLStages vs_after = static_cast<MTLStages>(after_stages_for_vertex);
      const MTLStages fs_after = static_cast<MTLStages>(after_stages_for_fragment);
      if (vs_after != 0 && vs_after == fs_after)
      {
        [enc4 barrierAfterQueueStages:vs_after
                         beforeStages:(MTLStageVertex | MTLStageFragment)
                    visibilityOptions:MTL4VisibilityOptionDevice];
        ctx.stats_barriers.fetch_add(1, std::memory_order_relaxed);
        ctx.stats_barriers_dev_vis.fetch_add(1, std::memory_order_relaxed);
      }
      else
      {
        if (vs_after != 0)
        {
          [enc4 barrierAfterQueueStages:vs_after
                           beforeStages:MTLStageVertex
                      visibilityOptions:MTL4VisibilityOptionDevice];
          ctx.stats_barriers.fetch_add(1, std::memory_order_relaxed);
          ctx.stats_barriers_dev_vis.fetch_add(1, std::memory_order_relaxed);
        }
        if (fs_after != 0)
        {
          [enc4 barrierAfterQueueStages:fs_after
                           beforeStages:MTLStageFragment
                      visibilityOptions:fs_device_visibility ? MTL4VisibilityOptionDevice :
                                                               MTL4VisibilityOptionNone];
          ctx.stats_barriers.fetch_add(1, std::memory_order_relaxed);
          if (fs_device_visibility)
            ctx.stats_barriers_dev_vis.fetch_add(1, std::memory_order_relaxed);
        }
      }
      return MRCRetain(static_cast<id>(enc4));
    }
  }
#else
  (void)cb4;
  (void)m3_desc;
  (void)visibility_buffer;
  (void)label;
  (void)after_stages_for_vertex;
  (void)after_stages_for_fragment;
  (void)render_target_width;
  (void)render_target_height;
  (void)fs_device_visibility;
#endif
  return nullptr;
}

MRCOwned<id> Metal::Metal4CreateRenderEncoderDirect(id cb4, id d4_raw,
                                                    id<MTLBuffer> visibility_buffer,
                                                    NSString* label,
                                                    u32 after_stages_for_vertex,
                                                    u32 after_stages_for_fragment,
                                                    u32 render_target_width,
                                                    u32 render_target_height,
                                                    bool fs_device_visibility)
{
#if DOL_HAS_METAL4_SDK
  if (!cb4 || !d4_raw)
    return nullptr;
  if (@available(iOS 26.0, macOS 26.0, *))
  {
    auto& ctx = GetMetal4();
    MTL4RenderPassDescriptor* d4 = static_cast<MTL4RenderPassDescriptor*>(d4_raw);
    if (visibility_buffer)
      d4.visibilityResultBuffer = visibility_buffer;
    const bool constrained = (render_target_width > 0 && render_target_height > 0);
    if (constrained)
    {
      d4.renderTargetWidth = render_target_width;
      d4.renderTargetHeight = render_target_height;
    }
    id<MTL4RenderCommandEncoder> enc4 =
        [static_cast<id<MTL4CommandBuffer>>(cb4) renderCommandEncoderWithDescriptor:d4];
    if (constrained)
    {
      d4.renderTargetWidth = 0;
      d4.renderTargetHeight = 0;
    }
    if (visibility_buffer)
      d4.visibilityResultBuffer = nil;
    if (!enc4)
      return nullptr;
    ctx.stats_render_passes.fetch_add(1, std::memory_order_relaxed);
    if (label)
      [enc4 setLabel:label];
    const MTLStages vs_after = static_cast<MTLStages>(after_stages_for_vertex);
    const MTLStages fs_after = static_cast<MTLStages>(after_stages_for_fragment);
    if (vs_after != 0 && vs_after == fs_after)
    {
      [enc4 barrierAfterQueueStages:vs_after
                       beforeStages:(MTLStageVertex | MTLStageFragment)
                  visibilityOptions:MTL4VisibilityOptionDevice];
      ctx.stats_barriers.fetch_add(1, std::memory_order_relaxed);
      ctx.stats_barriers_dev_vis.fetch_add(1, std::memory_order_relaxed);
    }
    else
    {
      if (vs_after != 0)
      {
        [enc4 barrierAfterQueueStages:vs_after
                         beforeStages:MTLStageVertex
                    visibilityOptions:MTL4VisibilityOptionDevice];
        ctx.stats_barriers.fetch_add(1, std::memory_order_relaxed);
        ctx.stats_barriers_dev_vis.fetch_add(1, std::memory_order_relaxed);
      }
      if (fs_after != 0)
      {
        [enc4 barrierAfterQueueStages:fs_after
                         beforeStages:MTLStageFragment
                    visibilityOptions:fs_device_visibility ? MTL4VisibilityOptionDevice :
                                                             MTL4VisibilityOptionNone];
        ctx.stats_barriers.fetch_add(1, std::memory_order_relaxed);
        if (fs_device_visibility)
          ctx.stats_barriers_dev_vis.fetch_add(1, std::memory_order_relaxed);
      }
    }
    return MRCRetain(static_cast<id>(enc4));
  }
#else
  (void)cb4;
  (void)d4_raw;
  (void)visibility_buffer;
  (void)label;
  (void)after_stages_for_vertex;
  (void)after_stages_for_fragment;
  (void)render_target_width;
  (void)render_target_height;
  (void)fs_device_visibility;
#endif
  return nullptr;
}

bool Metal::LayerMatchesConfiguration(CAMetalLayer* layer, id<MTLDevice> device,
                                      MTLPixelFormat format, CGSize drawable_size)
{
  if (!layer)
    return true;
  const CGSize current = [layer drawableSize];
  const bool size_ok =
      drawable_size.width <= 0.0 || drawable_size.height <= 0.0 ||
      (std::fabs(current.width - drawable_size.width) < 0.5 &&
       std::fabs(current.height - drawable_size.height) < 0.5);
  return [layer device] == device && [layer framebufferOnly] &&
         (format == MTLPixelFormatInvalid || [layer pixelFormat] == format) && size_ok;
}

void Metal::ConfigureLayer(CAMetalLayer* layer, id<MTLDevice> device, MTLPixelFormat format,
                           CGSize drawable_size)
{
  if (!layer)
    return;
  if (LayerMatchesConfiguration(layer, device, format, drawable_size))
    return;
  @autoreleasepool
  {
    if (device && [layer device] != device)
      [layer setDevice:device];
    if (![layer framebufferOnly])
      [layer setFramebufferOnly:YES];
    if (format != MTLPixelFormatInvalid && [layer pixelFormat] != format)
      [layer setPixelFormat:format];
    if (drawable_size.width >= 1.0 && drawable_size.height >= 1.0)
    {
      const CGSize current = [layer drawableSize];
      if (std::fabs(current.width - drawable_size.width) >= 0.5 ||
          std::fabs(current.height - drawable_size.height) >= 0.5)
      {
        [layer setDrawableSize:drawable_size];
      }
    }
  }
}

MRCOwned<id<CAMetalDrawable>> Metal::NextDrawable(CAMetalLayer* layer)
{
  if (!layer || IsBackgrounded())
    return nullptr;
  @autoreleasepool
  {
    const double t0 = CACurrentMediaTime();
    id<CAMetalDrawable> drawable = [layer nextDrawable];
    const double dt = CACurrentMediaTime() - t0;
    auto& ctx = GetMetal4();
    if (dt >= 0.0 && dt < 1.0)
      ctx.stats_next_drawable_us.fetch_add(static_cast<u64>(dt * 1e6), std::memory_order_relaxed);
    ctx.stats_next_drawable_calls.fetch_add(1, std::memory_order_relaxed);
    return drawable ? MRCRetain(drawable) : nullptr;
  }
}

namespace
{
struct MetalLifecycleState
{
  std::atomic<bool> backgrounded{false};
  std::mutex submit_mtx;
  MRCOwned<id<MTLCommandBuffer>> last_submitted_cb;
  MRCOwned<id<MTLCommandBuffer>> last_submitted_fg_cb;
  std::mutex obs_mtx;
  id did_enter_bg_observer = nullptr;
  id will_enter_fg_observer = nullptr;
  id did_become_active_observer = nullptr;
};

MetalLifecycleState& GetMetalLifecycle()
{
  static MetalLifecycleState s_state;
  return s_state;
}

// Type-erased callback used by Metal::SetBackgrounded(true) to cancel any live
// MetalFXFrameInterpolator follow-ups without exposing private nested types.
using CancelFGCallback = void (*)(void*);
struct ActiveFGEntry
{
  std::weak_ptr<void> metrics;
  CancelFGCallback cancel = nullptr;
};

std::mutex& GetActiveFGListMutex()
{
  static std::mutex s_mtx;
  return s_mtx;
}

std::vector<ActiveFGEntry>& GetActiveFGList()
{
  static std::vector<ActiveFGEntry> s_list;
  return s_list;
}

void RegisterActiveFG(const std::shared_ptr<void>& metrics, CancelFGCallback cancel)
{
  std::lock_guard<std::mutex> lk(GetActiveFGListMutex());
  auto& list = GetActiveFGList();
  list.erase(std::remove_if(list.begin(), list.end(),
                            [](const ActiveFGEntry& e) { return e.metrics.expired(); }),
             list.end());
  list.push_back(ActiveFGEntry{metrics, cancel});
}

void CancelAllActiveFG()
{
  std::vector<std::pair<std::shared_ptr<void>, CancelFGCallback>> live;
  {
    std::lock_guard<std::mutex> lk(GetActiveFGListMutex());
    auto& list = GetActiveFGList();
    for (auto it = list.begin(); it != list.end();)
    {
      if (auto sp = it->metrics.lock())
      {
        live.emplace_back(std::move(sp), it->cancel);
        ++it;
      }
      else
      {
        it = list.erase(it);
      }
    }
  }
  for (auto& [sp, fn] : live)
  {
    if (fn)
      fn(sp.get());
  }
}
}  // namespace

bool Metal::IsBackgrounded()
{
  return GetMetalLifecycle().backgrounded.load(std::memory_order_acquire);
}

bool Metal::CommitCommandBuffer(id<MTLCommandBuffer> cmdbuf, bool secondary_queue)
{
  return CommitCommandBufferWithActions(cmdbuf, secondary_queue, nil, false, {});
}

bool Metal::CommitCommandBufferWithActions(
    id<MTLCommandBuffer> cmdbuf, bool secondary_queue, id<MTLDrawable> drawable,
    bool use_present_drawable, const std::function<void(id<MTLCommandBuffer>)>& on_before_commit)
{
  if (!cmdbuf)
    return false;
  auto& state = GetMetalLifecycle();
  std::lock_guard<std::mutex> lk(state.submit_mtx);
  if (state.backgrounded.load(std::memory_order_acquire))
    return false;
  if (on_before_commit)
    on_before_commit(cmdbuf);
  if (drawable)
  {
    if (use_present_drawable)
    {
      [cmdbuf presentDrawable:drawable];
    }
    else
    {
      struct DrawableHolder
      {
        MRCOwned<id<MTLDrawable>> d;
      };
      auto holder = std::make_shared<DrawableHolder>();
      holder->d = MRCRetain(drawable);
      [cmdbuf addScheduledHandler:^(id<MTLCommandBuffer>) {
        [holder->d present];
      }];
    }
  }
  [cmdbuf commit];
  if (secondary_queue)
    state.last_submitted_fg_cb = MRCRetain(cmdbuf);
  else
    state.last_submitted_cb = MRCRetain(cmdbuf);
  return true;
}

void Metal::SetBackgrounded(bool backgrounded)
{
  auto& state = GetMetalLifecycle();
  state.backgrounded.store(backgrounded, std::memory_order_release);
  if (!backgrounded)
    return;

  // Cancel any pending FrameGen follow-up timers and synchronize with the
  // follow-up queue so no background commit can race past this point.
  CancelAllActiveFG();

  // Snapshot the latest committed command buffers on both g_queue and m_fg_queue
  // under the short submit mutex, then drain outside the lock (zero deadlock risk).
  MRCOwned<id<MTLCommandBuffer>> last_cb;
  MRCOwned<id<MTLCommandBuffer>> last_fg_cb;
  {
    std::lock_guard<std::mutex> lk(state.submit_mtx);
    last_cb = state.last_submitted_cb;
    last_fg_cb = state.last_submitted_fg_cb;
    state.last_submitted_cb = nullptr;
    state.last_submitted_fg_cb = nullptr;
  }
  if (last_cb && [last_cb status] >= MTLCommandBufferStatusCommitted &&
      [last_cb status] < MTLCommandBufferStatusCompleted)
  {
    [last_cb waitUntilCompleted];
  }
  if (last_fg_cb && [last_fg_cb status] >= MTLCommandBufferStatusCommitted &&
      [last_fg_cb status] < MTLCommandBufferStatusCompleted)
  {
    [last_fg_cb waitUntilCompleted];
  }
  if (Metal::IsMetal4Active())
  {
    Metal::Metal4WaitIdle();
  }
}

u64 Metal::Metal4CommitBatch(
    const int* slot_indices, size_t count, id<MTLDrawable> drawable,
    std::function<void(bool had_error, double gpu_start, double gpu_end)> on_done,
    id wait_shared_event, u64 wait_value, id signal_extra_shared_event, u64 signal_extra_value,
    bool sample_gpu)
{
#if DOL_HAS_METAL4_SDK
  auto& ctx = GetMetal4();
  if (!ctx.active.load(std::memory_order_acquire) || !ctx.queue4 || !slot_indices || count == 0 ||
      count > 4)
  {
    return 0;
  }
  if (@available(iOS 26.0, macOS 26.0, *))
  {
    auto& life = GetMetalLifecycle();
    std::lock_guard<std::mutex> lk(life.submit_mtx);
    if (life.backgrounded.load(std::memory_order_acquire))
    {
      for (size_t i = 0; i < count; ++i)
        Metal4DiscardSlot(slot_indices[i]);
      return 0;
    }

    @autoreleasepool
    {
      id<MTL4CommandBuffer> cbs[4];
      size_t valid = 0;
      for (size_t i = 0; i < count; ++i)
      {
        const int idx = slot_indices[i];
        if (idx < 0 || idx >= Metal4ContextState::kSlotCount || !ctx.slots[idx].in_use)
          continue;
        id<MTL4CommandBuffer> cb =
            static_cast<id<MTL4CommandBuffer>>(ctx.slots[idx].cmdbuf.Get());
        if (!cb)
          continue;
        [cb endCommandBuffer];
        cbs[valid++] = cb;
      }
      if (valid == 0)
        return 0;

      Metal4CommitResidencyIfNeeded();

      const u64 tick = ctx.timeline_seq.fetch_add(1, std::memory_order_acq_rel) + 1;
      if (ctx.inline_dirty_halves & 1u)
        ctx.inline_half_ticks[0] = std::max(ctx.inline_half_ticks[0], tick);
      if (ctx.inline_dirty_halves & 2u)
        ctx.inline_half_ticks[1] = std::max(ctx.inline_half_ticks[1], tick);
      ctx.inline_dirty_halves = 0;
      (void)sample_gpu;
      const bool is_present = (drawable != nil) || (signal_extra_shared_event != nil);
      const u64 frame_id = ctx.gpu_frame_seq;
      Metal4GpuFrameBucket* bucket =
          &ctx.gpu_frame_ring[frame_id & (Metal4ContextState::kGpuFrameRingSize - 1)];
      if (bucket->frame_id.load(std::memory_order_relaxed) != frame_id)
      {
        bucket->total_us.store(0, std::memory_order_relaxed);
        bucket->offscreen_end_ns.store(0, std::memory_order_relaxed);
        bucket->frame_id.store(frame_id, std::memory_order_release);
      }
      if (is_present)
        ++ctx.gpu_frame_seq;

      auto make_opts = [&](bool commit_is_present, u64 commit_tick,
                           std::function<void(bool, double, double)> cb,
                           bool commit_record_offscreen_end = true) -> MRCOwned<MTL4CommitOptions*> {
        MRCOwned<MTL4CommitOptions*> o = MRCTransfer([MTL4CommitOptions new]);
        auto fb_state = std::make_shared<Metal4CommitFeedbackState>();
        fb_state->user_cb = std::move(cb);
        fb_state->inflight_feedbacks = &ctx.inflight_feedbacks;
        fb_state->completed_tick = (commit_tick > 0) ? &ctx.completed_tick : nullptr;
        fb_state->last_gpu_us = &ctx.stats_last_gpu_us;
        fb_state->gpu_offscreen_us = &ctx.stats_gpu_offscreen_us;
        fb_state->gpu_present_us = &ctx.stats_gpu_present_us;
        fb_state->gpu_frames = &ctx.stats_gpu_frames;
        fb_state->gpu_frame_max_us = &ctx.stats_gpu_frame_max_us;
        fb_state->gpu_wall_us = &ctx.stats_gpu_wall_us;
        fb_state->last_gpu_wall_end_ns = &ctx.last_gpu_wall_end_ns;
        fb_state->frame_bucket = bucket;
        fb_state->wait_mtx = &ctx.wait_mtx;
        fb_state->wait_cv = &ctx.wait_cv;
        fb_state->tick = commit_tick;
        fb_state->frame_id = frame_id;
        fb_state->is_present = commit_is_present;
        fb_state->record_offscreen_end = commit_record_offscreen_end;
        AttachMetal4CommitFeedback(o.Get(), fb_state);
        return o;
      };

      id<MTL4CommandQueue> q4 = static_cast<id<MTL4CommandQueue>>(ctx.queue4.Get());
      if (wait_shared_event && wait_value > 0)
      {
        [q4 waitForEvent:static_cast<id<MTLSharedEvent>>(wait_shared_event) value:wait_value];
      }
      if (drawable && valid > 1)
      {
        // Submit offscreen upload/decode command buffers before waiting for the display drawable.
        // Do NOT stamp offscreen_end_ns for upload pre-commits, otherwise the unified render+present
        // commit that follows gets misattributed to gpuPresentMs instead of gpuOffscreenMs.
        MRCOwned<MTL4CommitOptions*> opts_pre = make_opts(false, 0, nullptr, false);
        MRCOwned<MTL4CommitOptions*> opts = make_opts(true, tick, std::move(on_done), true);
        [q4 commit:cbs count:(valid - 1) options:opts_pre.Get()];
        [q4 waitForDrawable:drawable];
        [q4 commit:&cbs[valid - 1] count:1 options:opts.Get()];
      }
      else
      {
        MRCOwned<MTL4CommitOptions*> opts = make_opts(is_present, tick, std::move(on_done));
        if (drawable)
        {
          [q4 waitForDrawable:drawable];
        }
        [q4 commit:cbs count:valid options:opts.Get()];
      }
      ctx.stats_commits.fetch_add((drawable && valid > 1) ? 2 : 1, std::memory_order_relaxed);
      if (drawable)
      {
        [q4 signalDrawable:drawable];
        [drawable present];
      }
      if (ctx.timeline_event4.Get() != nil)
        [q4 signalEvent:static_cast<id<MTLSharedEvent>>(ctx.timeline_event4.Get()) value:tick];
      if (signal_extra_shared_event && signal_extra_value > 0)
      {
        [q4 signalEvent:static_cast<id<MTLSharedEvent>>(signal_extra_shared_event)
                  value:signal_extra_value];
      }

      for (size_t i = 0; i < count; ++i)
      {
        const int idx = slot_indices[i];
        if (idx >= 0 && idx < Metal4ContextState::kSlotCount)
        {
          const bool slot_is_present = is_present && (i + 1 == count);
          ctx.slots[idx].tick = tick;
          ctx.slots[idx].has_pending_ts =
              (ctx.slots[idx].ts_cursor > 0) || (ctx.slots[idx].ts_enabled && slot_is_present);
          ctx.slots[idx].ts_is_present = slot_is_present;
          ctx.slots[idx].in_use = false;
        }
      }
      return tick;
    }
  }
#else
  (void)slot_indices;
  (void)count;
  (void)drawable;
  (void)on_done;
  (void)wait_shared_event;
  (void)wait_value;
  (void)signal_extra_shared_event;
  (void)signal_extra_value;
#endif
  return 0;
}

extern "C" __attribute__((visibility("default")))
void neostation_dolphin_metal_set_backgrounded(int32_t backgrounded)
{
  Metal::SetBackgrounded(backgrounded != 0);
}

void Metal::EnsureLifecycleObservers()
{
#if TARGET_OS_IOS
  auto& state = GetMetalLifecycle();
  std::lock_guard<std::mutex> lk(state.obs_mtx);
  if (state.did_enter_bg_observer)
    return;
  @autoreleasepool
  {
    NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
    state.did_enter_bg_observer =
        [[nc addObserverForName:@"UIApplicationDidEnterBackgroundNotification"
                         object:nil
                          queue:nil
                     usingBlock:^(NSNotification*) {
                       Metal::SetBackgrounded(true);
                     }] retain];
    state.will_enter_fg_observer =
        [[nc addObserverForName:@"UIApplicationWillEnterForegroundNotification"
                         object:nil
                          queue:nil
                     usingBlock:^(NSNotification*) {
                       Metal::SetBackgrounded(false);
                     }] retain];
    state.did_become_active_observer =
        [[nc addObserverForName:@"UIApplicationDidBecomeActiveNotification"
                         object:nil
                          queue:nil
                     usingBlock:^(NSNotification*) {
                       Metal::SetBackgrounded(false);
                     }] retain];
  }
#endif
}

void Metal::ShutdownLifecycleObservers()
{
  auto& state = GetMetalLifecycle();
  {
    std::lock_guard<std::mutex> lk(state.submit_mtx);
    state.last_submitted_cb = nullptr;
    state.last_submitted_fg_cb = nullptr;
  }
#if TARGET_OS_IOS
  std::lock_guard<std::mutex> lk(state.obs_mtx);
  NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
  if (state.did_enter_bg_observer)
  {
    [nc removeObserver:state.did_enter_bg_observer];
    [state.did_enter_bg_observer release];
    state.did_enter_bg_observer = nullptr;
  }
  if (state.will_enter_fg_observer)
  {
    [nc removeObserver:state.will_enter_fg_observer];
    [state.will_enter_fg_observer release];
    state.will_enter_fg_observer = nullptr;
  }
  if (state.did_become_active_observer)
  {
    [nc removeObserver:state.did_become_active_observer];
    [state.did_become_active_observer release];
    state.did_become_active_observer = nullptr;
  }
#endif
}

// ============================================================================
// Persistent MTLBinaryArchive Pipeline Cache
// ============================================================================

namespace
{
dispatch_queue_t GetBinaryArchiveIoQueue()
{
  static dispatch_queue_t s_queue = nullptr;
  static dispatch_once_t s_once;
  dispatch_once(&s_once, ^{
    dispatch_queue_attr_t attr =
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_BACKGROUND, 0);
    s_queue = dispatch_queue_create("com.neostation.dolphin.metal.binarchive", attr);
    if (attr)
      dispatch_release(attr);
  });
  return s_queue;
}

std::atomic<u64>& BinaryArchiveTmpSeq()
{
  static std::atomic<u64> s_seq{1};
  return s_seq;
}

std::atomic<bool>& BinaryArchiveMemoryWarning()
{
  static std::atomic<bool> s_warn{false};
  return s_warn;
}
}  // namespace

struct Metal::PipelineBinaryArchive::ArchiveState
{
  // Immutable sharded read archives + fresh write-once session shard writer:
  // On iOS AGXMetal, serializeToURL: only exports pipelines added to the current
  // MTLBinaryArchive instance and silently drops previously loaded entries if an
  // existing file is reopened and overwritten in place. Every shard is therefore
  // opened read-only forever, and new misses accumulate into a lazily created fresh
  // write_archive (url=nil) that is serialized ONCE to a shard file, verified,
  // promoted into read_archives_ns, and immediately released to nil.
  static constexpr u32 kMaxShards = 16;
  static constexpr u32 kShardBatchCount = 128;
  static constexpr u32 kMaxArchivedPipelines = 4096;
  static constexpr u32 kMinRecycleShardEntries = 32;
  static constexpr u64 kMaxShardBytes = 16ULL * 1024ULL * 1024ULL;

  std::shared_mutex read_mtx;
  MRCOwned<NSArray*> read_archives_ns;
  std::atomic<bool> has_read_archive{false};
  // read_archives, read_archive_slots, shard_occupied, shard_bytes are owned by
  // Initialize() and then exclusively by io_queue.
  std::vector<MRCOwned<id<MTLBinaryArchive>>> read_archives;
  std::vector<u32> read_archive_slots;
  bool shard_occupied[kMaxShards]{};
  u64 shard_bytes[kMaxShards]{};
  MRCOwned<id<MTLDevice>> device;
  MRCOwned<id<MTLBinaryArchive>> write_archive;
  std::string base_path;
  u32 added_count = 0;
  u32 write_entries = 0;
  u32 saved_count = 0;
  bool dirty = false;
  bool enabled = false;
  std::atomic<bool> shutting_down{false};
  std::atomic<u32> pending_adds{0};
  std::atomic<u64> checkpoint_gen{0};

  static std::string ShardPath(const std::string& base, u32 slot)
  {
    return (slot == 0u) ? base : (base + ".s" + std::to_string(slot));
  }

  static MRCOwned<NSArray*> BuildReadArchivesSnapshot(
      const std::vector<MRCOwned<id<MTLBinaryArchive>>>& list)
  {
    if (list.empty())
      return nullptr;
    std::vector<id> raw;
    raw.reserve(list.size());
    for (const auto& entry : list)
    {
      if (entry)
        raw.push_back(entry.Get());
    }
    if (raw.empty())
      return nullptr;
    return MRCTransfer([[NSArray alloc] initWithObjects:raw.data() count:raw.size()]);
  }

  static void PersistOnIoQueue(const std::shared_ptr<ArchiveState>& state,
                               bool refresh_read_archives)
  {
    if (!state)
      return;
    auto release_write = [&]() {
      state->write_archive = nullptr;
      state->write_entries = 0;
      state->dirty = false;
    };
    if (@available(iOS 14.0, macOS 11.0, *))
    {
      if (!state->enabled || !state->dirty || !state->write_archive ||
          state->write_entries == 0 || state->base_path.empty() ||
          BinaryArchiveMemoryWarning().load(std::memory_order_acquire))
      {
        release_write();
        return;
      }

      u32 target_slot = kMaxShards;
      for (u32 s = 0; s < kMaxShards; ++s)
      {
        if (!state->shard_occupied[s])
        {
          target_slot = s;
          break;
        }
      }
      if (target_slot == kMaxShards)
      {
        if (state->write_entries < kMinRecycleShardEntries)
        {
          release_write();
          return;
        }
        u64 min_bytes = UINT64_MAX;
        target_slot = 0u;
        for (u32 s = 0; s < kMaxShards; ++s)
        {
          if (state->shard_bytes[s] < min_bytes)
          {
            min_bytes = state->shard_bytes[s];
            target_slot = s;
          }
        }
      }

      const std::string target_path = ShardPath(state->base_path, target_slot);
      const u64 seq = BinaryArchiveTmpSeq().fetch_add(1, std::memory_order_relaxed);
      const std::string tmp_path = target_path + ".tmp." + std::to_string(seq);
      NSString* ns_tmp = [NSString stringWithUTF8String:tmp_path.c_str()];
      NSURL* tmp_url = ns_tmp ? [NSURL fileURLWithPath:ns_tmp] : nil;
      NSError* err = nil;
      if (tmp_url && [state->write_archive.Get() serializeToURL:tmp_url error:&err])
      {
        const u64 sz = File::GetSize(tmp_path);
        bool verified = (sz > 0 && sz <= kMaxShardBytes && state->device);
        if (verified)
        {
          auto vdesc = MRCTransfer([MTLBinaryArchiveDescriptor new]);
          [vdesc setUrl:tmp_url];
          NSError* verr = nil;
          id<MTLBinaryArchive> probe_raw =
              [state->device.Get() newBinaryArchiveWithDescriptor:vdesc error:&verr];
          MRCOwned<id<MTLBinaryArchive>> probe;
          if (probe_raw)
            probe = MRCTransfer(probe_raw);
          verified = static_cast<bool>(probe);
        }
        if (verified)
        {
          File::Rename(tmp_path, target_path);
          state->shard_occupied[target_slot] = true;
          state->shard_bytes[target_slot] = sz;
          if (refresh_read_archives && !state->shutting_down.load(std::memory_order_acquire))
          {
            // Reload the newly written shard read-only and swap the immutable NSArray snapshot.
            NSString* ns_perm = [NSString stringWithUTF8String:target_path.c_str()];
            NSURL* perm_url = ns_perm ? [NSURL fileURLWithPath:ns_perm] : nil;
            MRCOwned<id<MTLBinaryArchive>> reloaded;
            if (perm_url && state->device)
            {
              auto rdesc = MRCTransfer([MTLBinaryArchiveDescriptor new]);
              [rdesc setUrl:perm_url];
              NSError* rerr = nil;
              id<MTLBinaryArchive> raw =
                  [state->device.Get() newBinaryArchiveWithDescriptor:rdesc error:&rerr];
              if (raw)
                reloaded = MRCTransfer(raw);
            }
            if (reloaded)
            {
              bool replaced = false;
              for (size_t i = 0; i < state->read_archive_slots.size(); ++i)
              {
                if (state->read_archive_slots[i] == target_slot)
                {
                  state->read_archives[i] = std::move(reloaded);
                  replaced = true;
                  break;
                }
              }
              if (!replaced)
              {
                state->read_archives.push_back(std::move(reloaded));
                state->read_archive_slots.push_back(target_slot);
              }
              MRCOwned<NSArray*> new_ns = BuildReadArchivesSnapshot(state->read_archives);
              MRCOwned<NSArray*> old_ns;
              {
                std::unique_lock<std::shared_mutex> wlock(state->read_mtx);
                old_ns = std::move(state->read_archives_ns);
                state->read_archives_ns = std::move(new_ns);
                state->has_read_archive.store(static_cast<bool>(state->read_archives_ns),
                                              std::memory_order_release);
              }
              // old_ns releases outside read_mtx.
            }
          }
          state->saved_count = state->added_count;
          Metal::Metal4RecordAotArchiveStats(false, false, true);
        }
        else
        {
          File::Delete(tmp_path);
        }
      }
      else
      {
        File::Delete(tmp_path);
      }
      release_write();
    }
  }

  // Static member function (NOT inside a [&] lambda) so Clang ObjC++ always generates
  // ___copy_helper_block / ___destroy_helper_block for std::shared_ptr under MRC.
  static void ScheduleCheckpoint(dispatch_queue_t io_queue, std::shared_ptr<ArchiveState> state,
                                 u64 gen)
  {
    if (!io_queue || !state)
      return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5LL * NSEC_PER_SEC), io_queue, ^{
      @autoreleasepool
      {
        if (state->checkpoint_gen.load(std::memory_order_acquire) != gen ||
            state->shutting_down.load(std::memory_order_acquire) ||
            BinaryArchiveMemoryWarning().load(std::memory_order_acquire) ||
            Metal::IsBackgrounded() ||
            state->pending_adds.load(std::memory_order_relaxed) != 0)
        {
          return;
        }
        PersistOnIoQueue(state, true);
        Metal::Metal4TrimIdleCompilerResources();
      }
    });
  }

  static void MaybeCheckpoint(dispatch_queue_t io_queue,
                              const std::shared_ptr<ArchiveState>& state)
  {
    if (!state || state->shutting_down.load(std::memory_order_acquire) || Metal::IsBackgrounded())
      return;
    if (state->write_entries >= kShardBatchCount)
    {
      state->checkpoint_gen.fetch_add(1, std::memory_order_acq_rel);
      PersistOnIoQueue(state, true);
    }
    else if (state->pending_adds.load(std::memory_order_relaxed) <= 1)
    {
      const u64 gen = state->checkpoint_gen.fetch_add(1, std::memory_order_acq_rel) + 1;
      ScheduleCheckpoint(io_queue, state, gen);
    }
  }
};

Metal::PipelineBinaryArchive::PipelineBinaryArchive()
{
#if TARGET_OS_IOS
  @autoreleasepool
  {
    std::atomic<bool>* flag = &BinaryArchiveMemoryWarning();
    m_memory_observer = [[[NSNotificationCenter defaultCenter]
        addObserverForName:@"UIApplicationDidReceiveMemoryWarningNotification"
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification*) {
                  flag->store(true, std::memory_order_release);
                  Metal::Metal4ClearMslLibraryCache();
                  Metal::Metal4TrimIdleCompilerResources();
                }] retain];
  }
#endif
}

Metal::PipelineBinaryArchive::~PipelineBinaryArchive()
{
#if TARGET_OS_IOS
  if (m_memory_observer)
  {
    [[NSNotificationCenter defaultCenter] removeObserver:m_memory_observer];
    [m_memory_observer release];
    m_memory_observer = nullptr;
  }
#endif
  Shutdown();
}

void Metal::PipelineBinaryArchive::Initialize(id<MTLDevice> device, const std::string& game_id)
{
  Shutdown();
  BinaryArchiveMemoryWarning().store(false, std::memory_order_release);

  if (!device)
    return;

  @autoreleasepool
  {
    if (@available(iOS 14.0, macOS 11.0, *))
    {
      const std::string dir = File::GetUserPath(D_SHADERCACHE_IDX);
      if (dir.empty())
        return;
      if (!File::Exists(dir))
        File::CreateDir(dir);

      const NSOperatingSystemVersion os = [[NSProcessInfo processInfo] operatingSystemVersion];
      const std::string dev_tok = SanitizeCacheToken(
          [device name] ? std::string([[device name] UTF8String]) : std::string("apple"));
      const std::string game_tok = SanitizeCacheToken(game_id.empty() ? "shared" : game_id);
      const std::string suffix = dev_tok + "-iOS" + std::to_string(os.majorVersion) + "_" +
                                 std::to_string(os.minorVersion) + "_" +
                                 std::to_string(os.patchVersion) + "-" + game_tok + ".metallib";
      for (u32 ver = 1; ver <= 12; ++ver)
      {
        if (ver == 11)
          continue;
        const std::string legacy = dir + "Metal-BinArchive-v" + std::to_string(ver) + "-" + suffix;
        if (File::Exists(legacy))
          File::Delete(legacy);
        if (ver >= 7)
        {
          for (u32 s = 1; s < ArchiveState::kMaxShards; ++s)
          {
            const std::string legacy_shard = ArchiveState::ShardPath(legacy, s);
            if (File::Exists(legacy_shard))
              File::Delete(legacy_shard);
          }
        }
      }
      const std::string base_path = dir + "Metal-BinArchive-v11-" + suffix;

      auto state = std::make_shared<ArchiveState>();
      state->device = MRCRetain(device);
      state->base_path = base_path;
      state->enabled = true;

      u64 loaded_shards = 0;
      u64 total_bytes = 0;
      u64 failed_shards = 0;
      for (u32 slot = 0; slot < ArchiveState::kMaxShards; ++slot)
      {
        const std::string spath = ArchiveState::ShardPath(base_path, slot);
        if (!File::Exists(spath))
          continue;
        NSString* ns_path = [NSString stringWithUTF8String:spath.c_str()];
        NSURL* url = ns_path ? [NSURL fileURLWithPath:ns_path] : nil;
        if (!url)
          continue;
        const u64 sz = File::GetSize(spath);
        auto rdesc = MRCTransfer([MTLBinaryArchiveDescriptor new]);
        [rdesc setUrl:url];
        NSError* err = nil;
        id<MTLBinaryArchive> raw_read = [device newBinaryArchiveWithDescriptor:rdesc error:&err];
        if (raw_read)
        {
          state->read_archives.push_back(MRCTransfer(raw_read));
          state->read_archive_slots.push_back(slot);
          state->shard_occupied[slot] = true;
          state->shard_bytes[slot] = sz;
          total_bytes += sz;
          ++loaded_shards;
        }
        else
        {
          // Stale or incompatible shard (e.g., OS/driver update): discard cleanly.
          ++failed_shards;
          File::Delete(spath);
        }
      }
      Metal::Metal4RecordAotArchiveInit(loaded_shards, total_bytes, failed_shards);
      state->read_archives_ns = ArchiveState::BuildReadArchivesSnapshot(state->read_archives);
      state->has_read_archive.store(static_cast<bool>(state->read_archives_ns),
                                    std::memory_order_release);
      std::lock_guard<std::mutex> slock(m_state_mtx);
      m_state = std::move(state);
    }
  }
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
MRCOwned<id<MTLRenderPipelineState>> Metal::PipelineBinaryArchive::CreateRenderPipeline(
    id<MTLDevice> device, MTLRenderPipelineDescriptor* desc,
    MTLRenderPipelineReflection** out_reflection, NSError** out_error)
{
  static constexpr u32 kMaxPendingAdds = 512;

  if (@available(iOS 14.0, macOS 11.0, *))
  {
    std::shared_ptr<ArchiveState> state;
    {
      std::lock_guard<std::mutex> slock(m_state_mtx);
      state = m_state;
    }

    dispatch_queue_t io_queue = GetBinaryArchiveIoQueue();
    auto maybe_schedule_idle_trim = [&]() {
      if (state && io_queue &&
          !state->shutting_down.load(std::memory_order_acquire) &&
          state->pending_adds.load(std::memory_order_relaxed) == 0 &&
          Metal::Metal4ConsumeIdleTrimNeeded())
      {
        const u64 gen = state->checkpoint_gen.fetch_add(1, std::memory_order_acq_rel) + 1;
        ArchiveState::ScheduleCheckpoint(io_queue, state, gen);
      }
    };

    // Snapshot immutable NSArray of read-only shards under brief shared_lock,
    // then run the Metal archive lookup completely outside any lock.
    MRCOwned<NSArray*> archives;
    if (state && state->has_read_archive.load(std::memory_order_acquire) &&
        !state->shutting_down.load(std::memory_order_acquire))
    {
      std::shared_lock<std::shared_mutex> rlock(state->read_mtx);
      if (state->read_archives_ns)
        archives = MRCRetain(state->read_archives_ns.Get());
    }
    if (archives)
    {
      [desc setBinaryArchives:archives.Get()];
      NSError* miss_err = nil;
      MTLRenderPipelineReflection* hit_refl = nil;
      id<MTLRenderPipelineState> hit = [device
          newRenderPipelineStateWithDescriptor:desc
                                       options:MTLPipelineOptionArgumentInfo |
                                               MTLPipelineOptionFailOnBinaryArchiveMiss
                                    reflection:&hit_refl
                                         error:&miss_err];
      [desc setBinaryArchives:nil];
      if (hit)
      {
        Metal::Metal4RecordAotArchiveStats(true, false, false);
        if (out_reflection)
          *out_reflection = hit_refl;
        if (out_error)
          *out_error = nil;
        maybe_schedule_idle_trim();
        return MRCTransfer(hit);
      }
    }

    Metal::Metal4RecordAotArchiveStats(false, false, false);
    // Miss: compile fully unlocked in parallel across compiler threads.
    id<MTLRenderPipelineState> compiled =
        [device newRenderPipelineStateWithDescriptor:desc
                                             options:MTLPipelineOptionArgumentInfo
                                          reflection:out_reflection
                                               error:out_error];
    MTLRenderPipelineColorAttachmentDescriptor* c0 = desc.colorAttachments[0];
    const bool archivable =
        c0 && c0.pixelFormat != MTLPixelFormatInvalid && c0.writeMask != MTLColorWriteMaskNone;
    // Archive asynchronously on a process-lifetime background serial queue (E-cores).
    if (compiled && archivable && state && io_queue &&
        !BinaryArchiveMemoryWarning().load(std::memory_order_acquire) &&
        !state->shutting_down.load(std::memory_order_acquire) &&
        state->pending_adds.load(std::memory_order_relaxed) < kMaxPendingAdds)
    {
      if (MTLRenderPipelineDescriptor* desc_copy =
              static_cast<MTLRenderPipelineDescriptor*>([desc copy]))
      {
        [desc_copy setBinaryArchives:nil];
        void* raw_desc = static_cast<void*>(desc_copy);
        state->pending_adds.fetch_add(1, std::memory_order_relaxed);
        dispatch_async(io_queue, ^{
          @autoreleasepool
          {
            struct PendingGuard
            {
              std::atomic<u32>* counter;
              ~PendingGuard() { counter->fetch_sub(1, std::memory_order_relaxed); }
            } pending_guard{&state->pending_adds};
            auto owned_desc = MRCTransfer(static_cast<MTLRenderPipelineDescriptor*>(raw_desc));
            if (state->shutting_down.load(std::memory_order_acquire) ||
                BinaryArchiveMemoryWarning().load(std::memory_order_acquire) ||
                Metal::IsBackgrounded())
              return;
            if (@available(iOS 14.0, macOS 11.0, *))
            {
              if (state->enabled && state->device &&
                  state->added_count < ArchiveState::kMaxArchivedPipelines)
              {
                if (!state->write_archive)
                {
                  auto wdesc = MRCTransfer([MTLBinaryArchiveDescriptor new]);
                  NSError* werr = nil;
                  id<MTLBinaryArchive> raw_w =
                      [state->device.Get() newBinaryArchiveWithDescriptor:wdesc error:&werr];
                  if (raw_w)
                    state->write_archive = MRCTransfer(raw_w);
                }
                if (state->write_archive)
                {
                  NSError* add_err = nil;
                  if ([state->write_archive addRenderPipelineFunctionsWithDescriptor:owned_desc.Get()
                                                                               error:&add_err])
                  {
                    ++state->added_count;
                    ++state->write_entries;
                    state->dirty = true;
                    Metal::Metal4RecordAotArchiveStats(false, true, false);
                    ArchiveState::MaybeCheckpoint(io_queue, state);
                  }
                }
              }
            }
          }
        });
        return MRCTransfer(compiled);
      }
    }
    maybe_schedule_idle_trim();
    return MRCTransfer(compiled);
  }

  return MRCTransfer([device newRenderPipelineStateWithDescriptor:desc
                                                          options:MTLPipelineOptionArgumentInfo
                                                       reflection:out_reflection
                                                            error:out_error]);
}

MRCOwned<id<MTLComputePipelineState>> Metal::PipelineBinaryArchive::CreateComputePipeline(
    id<MTLDevice> device, MTLComputePipelineDescriptor* desc,
    MTLComputePipelineReflection** out_reflection, NSError** out_error)
{
  static constexpr u32 kMaxPendingAdds = 512;

  if (@available(iOS 14.0, macOS 11.0, *))
  {
    std::shared_ptr<ArchiveState> state;
    {
      std::lock_guard<std::mutex> slock(m_state_mtx);
      state = m_state;
    }

    dispatch_queue_t io_queue = GetBinaryArchiveIoQueue();
    auto maybe_schedule_idle_trim = [&]() {
      if (state && io_queue &&
          !state->shutting_down.load(std::memory_order_acquire) &&
          state->pending_adds.load(std::memory_order_relaxed) == 0 &&
          Metal::Metal4ConsumeIdleTrimNeeded())
      {
        const u64 gen = state->checkpoint_gen.fetch_add(1, std::memory_order_acq_rel) + 1;
        ArchiveState::ScheduleCheckpoint(io_queue, state, gen);
      }
    };

    MRCOwned<NSArray*> archives;
    if (state && state->has_read_archive.load(std::memory_order_acquire) &&
        !state->shutting_down.load(std::memory_order_acquire))
    {
      std::shared_lock<std::shared_mutex> rlock(state->read_mtx);
      if (state->read_archives_ns)
        archives = MRCRetain(state->read_archives_ns.Get());
    }
    if (archives)
    {
      [desc setBinaryArchives:archives.Get()];
      NSError* miss_err = nil;
      MTLComputePipelineReflection* hit_refl = nil;
      id<MTLComputePipelineState> hit = [device
          newComputePipelineStateWithDescriptor:desc
                                        options:MTLPipelineOptionArgumentInfo |
                                                MTLPipelineOptionFailOnBinaryArchiveMiss
                                     reflection:&hit_refl
                                          error:&miss_err];
      [desc setBinaryArchives:nil];
      if (hit)
      {
        Metal::Metal4RecordAotArchiveStats(true, false, false);
        if (out_reflection)
          *out_reflection = hit_refl;
        if (out_error)
          *out_error = nil;
        maybe_schedule_idle_trim();
        return MRCTransfer(hit);
      }
    }

    Metal::Metal4RecordAotArchiveStats(false, false, false);
    id<MTLComputePipelineState> compiled =
        [device newComputePipelineStateWithDescriptor:desc
                                              options:MTLPipelineOptionArgumentInfo
                                           reflection:out_reflection
                                                error:out_error];
    if (compiled && state && io_queue &&
        !BinaryArchiveMemoryWarning().load(std::memory_order_acquire) &&
        !state->shutting_down.load(std::memory_order_acquire) &&
        state->pending_adds.load(std::memory_order_relaxed) < kMaxPendingAdds)
    {
      if (MTLComputePipelineDescriptor* desc_copy =
              static_cast<MTLComputePipelineDescriptor*>([desc copy]))
      {
        [desc_copy setBinaryArchives:nil];
        void* raw_desc = static_cast<void*>(desc_copy);
        state->pending_adds.fetch_add(1, std::memory_order_relaxed);
        dispatch_async(io_queue, ^{
          @autoreleasepool
          {
            struct PendingGuard
            {
              std::atomic<u32>* counter;
              ~PendingGuard() { counter->fetch_sub(1, std::memory_order_relaxed); }
            } pending_guard{&state->pending_adds};
            auto owned_desc = MRCTransfer(static_cast<MTLComputePipelineDescriptor*>(raw_desc));
            if (state->shutting_down.load(std::memory_order_acquire) ||
                BinaryArchiveMemoryWarning().load(std::memory_order_acquire) ||
                Metal::IsBackgrounded())
              return;
            if (@available(iOS 14.0, macOS 11.0, *))
            {
              if (state->enabled && state->device &&
                  state->added_count < ArchiveState::kMaxArchivedPipelines)
              {
                if (!state->write_archive)
                {
                  auto wdesc = MRCTransfer([MTLBinaryArchiveDescriptor new]);
                  NSError* werr = nil;
                  id<MTLBinaryArchive> raw_w =
                      [state->device.Get() newBinaryArchiveWithDescriptor:wdesc error:&werr];
                  if (raw_w)
                    state->write_archive = MRCTransfer(raw_w);
                }
                if (state->write_archive)
                {
                  NSError* add_err = nil;
                  if ([state->write_archive addComputePipelineFunctionsWithDescriptor:owned_desc.Get()
                                                                                error:&add_err])
                  {
                    ++state->added_count;
                    ++state->write_entries;
                    state->dirty = true;
                    Metal::Metal4RecordAotArchiveStats(false, true, false);
                    ArchiveState::MaybeCheckpoint(io_queue, state);
                  }
                }
              }
            }
          }
        });
        return MRCTransfer(compiled);
      }
    }
    maybe_schedule_idle_trim();
    return MRCTransfer(compiled);
  }

  return MRCTransfer([device newComputePipelineStateWithDescriptor:desc
                                                           options:MTLPipelineOptionArgumentInfo
                                                        reflection:out_reflection
                                                             error:out_error]);
}
#pragma clang diagnostic pop

void Metal::PipelineBinaryArchive::Shutdown()
{
  std::shared_ptr<ArchiveState> state;
  {
    std::lock_guard<std::mutex> slock(m_state_mtx);
    state = std::move(m_state);
  }
  if (!state)
    return;

  // Signal all queued async adds and debounced checkpoints to bail out immediately,
  // detach read_archives_ns under unique_lock, and persist the final shard asynchronously on io_queue.
  state->shutting_down.store(true, std::memory_order_release);
  state->checkpoint_gen.fetch_add(1, std::memory_order_acq_rel);
  MRCOwned<NSArray*> old_ns;
  {
    std::unique_lock<std::shared_mutex> wlock(state->read_mtx);
    state->has_read_archive.store(false, std::memory_order_release);
    old_ns = std::move(state->read_archives_ns);
  }
  old_ns = nullptr;
  dispatch_queue_t io_queue = GetBinaryArchiveIoQueue();
  if (!io_queue)
    return;

  dispatch_async(io_queue, ^{
    @autoreleasepool
    {
      ArchiveState::PersistOnIoQueue(state, false);
      state->read_archives.clear();
      state->read_archive_slots.clear();
      state->write_archive = nullptr;
      state->device = nullptr;
      state->dirty = false;
      state->enabled = false;
      state->added_count = 0;
      state->write_entries = 0;
      state->saved_count = 0;
      state->base_path.clear();
      Metal::Metal4TrimIdleCompilerResources();
    }
  });
}

// ============================================================================
// Native Apple MetalFX Spatial Upscaler (iOS 16+)
// ============================================================================

Metal::MetalFXSpatialUpscaler::MetalFXSpatialUpscaler()
{
#if TARGET_OS_IOS
  @autoreleasepool
  {
    std::atomic<bool>* flag = &m_memory_warning;
    m_memory_observer = [[[NSNotificationCenter defaultCenter]
        addObserverForName:@"UIApplicationDidReceiveMemoryWarningNotification"
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification*) {
                  flag->store(true, std::memory_order_release);
                }] retain];
  }
#endif
}

Metal::MetalFXSpatialUpscaler::~MetalFXSpatialUpscaler()
{
#if TARGET_OS_IOS
  if (m_memory_observer)
  {
    [[NSNotificationCenter defaultCenter] removeObserver:m_memory_observer];
    [m_memory_observer release];
    m_memory_observer = nullptr;
  }
#endif
  ReleaseResources();
}

bool Metal::MetalFXSpatialUpscaler::IsSupported(id<MTLDevice> device)
{
  if (!device)
    return false;
  if (@available(iOS 16.0, macOS 13.0, *))
  {
    EnsureMetalFXLoaded();
    Class cls = NSClassFromString(@"MTLFXSpatialScalerDescriptor");
    return cls && [cls respondsToSelector:@selector(supportsDevice:)] &&
           [cls supportsDevice:device];
  }
  return false;
}

void Metal::MetalFXSpatialUpscaler::ReleaseResources()
{
  if (m_out_wrapper)
    Metal4UnregisterResource(m_out_wrapper->GetMTLTexture());
  if (m_out_tex)
    Metal4UnregisterResource(m_out_tex.Get());
  if (m_in_tex)
    Metal4UnregisterResource(m_in_tex.Get());
  m_out_wrapper.reset();
  m_out_tex = nullptr;
  m_in_tex = nullptr;
  m_fence = nullptr;
  m_scaler = nullptr;
  m_in_w = m_in_h = m_out_w = m_out_h = 0;
  m_format = MTLPixelFormatInvalid;
  m_is_metal4 = false;
}

bool Metal::MetalFXSpatialUpscaler::EnsureScaler(id<MTLDevice> device, u32 in_w, u32 in_h,
                                                 u32 out_w, u32 out_h, MTLPixelFormat format,
                                                 bool use_metal4)
{
  if (m_memory_warning.exchange(false, std::memory_order_acq_rel))
    ReleaseResources();

  if (m_scaler && m_in_w == in_w && m_in_h == in_h && m_out_w == out_w && m_out_h == out_h &&
      m_format == format && m_is_metal4 == use_metal4)
  {
    return true;
  }

  ReleaseResources();

  if (@available(iOS 16.0, macOS 13.0, *))
  {
    if (!IsSupported(device))
      return false;

    @autoreleasepool
    {
      Class cls = NSClassFromString(@"MTLFXSpatialScalerDescriptor");
      auto desc = MRCTransfer(static_cast<MTLFXSpatialScalerDescriptor*>([[cls alloc] init]));
      [desc setInputWidth:in_w];
      [desc setInputHeight:in_h];
      [desc setOutputWidth:out_w];
      [desc setOutputHeight:out_h];
      [desc setColorTextureFormat:format];
      [desc setOutputTextureFormat:format];
      [desc setColorProcessingMode:MTLFXSpatialScalerColorProcessingModePerceptual];

      id scaler_obj = nil;
      MRCOwned<id<MTLFence>> fence;
      MTLTextureUsage color_usage = MTLTextureUsageShaderRead;
      MTLTextureUsage output_usage = MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
      bool built_m4 = false;

#if DOL_HAS_METAL4_SDK
      if (use_metal4)
      {
        if (@available(iOS 26.0, macOS 26.0, *))
        {
          id<MTL4Compiler> comp4 = static_cast<id<MTL4Compiler>>(Metal4Compiler());
          const BOOL ok4 =
              comp4 && [cls respondsToSelector:@selector(supportsMetal4FX:)] &&
              [cls supportsMetal4FX:device];
          if (ok4)
          {
            id<MTL4FXSpatialScaler> s4 = [desc newSpatialScalerWithDevice:device compiler:comp4];
            if (s4)
            {
              fence = MRCTransfer([device newFence]);
              if (fence)
                [s4 setFence:fence.Get()];
              color_usage = [s4 colorTextureUsage];
              output_usage = [s4 outputTextureUsage];
              scaler_obj = static_cast<id>(s4);
              built_m4 = true;
            }
          }
        }
        if (!built_m4)
          return false;
      }
      else
#endif
      {
        id<MTLFXSpatialScaler> s3 = [desc newSpatialScalerWithDevice:device];
        if (!s3)
          return false;
        color_usage = [s3 colorTextureUsage];
        output_usage = [s3 outputTextureUsage];
        scaler_obj = static_cast<id>(s3);
      }

      MTLTextureDescriptor* in_desc =
          [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                             width:in_w
                                                            height:in_h
                                                         mipmapped:NO];
      [in_desc setStorageMode:MTLStorageModePrivate];
      [in_desc setUsage:color_usage | MTLTextureUsageShaderRead];
      id<MTLTexture> in_tex = [device newTextureWithDescriptor:in_desc];

      MTLTextureDescriptor* out_desc =
          [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                             width:out_w
                                                            height:out_h
                                                         mipmapped:NO];
      [out_desc setStorageMode:MTLStorageModePrivate];
      [out_desc setUsage:output_usage | MTLTextureUsageShaderRead];
      id<MTLTexture> out_tex = [device newTextureWithDescriptor:out_desc];
      id<MTLTexture> out_view =
          out_tex ? [out_tex newTextureViewWithPixelFormat:format
                                               textureType:MTLTextureType2DArray
                                                    levels:NSMakeRange(0, 1)
                                                    slices:NSMakeRange(0, 1)] :
                    nil;

      if (!in_tex || !out_tex || !out_view)
      {
        [out_view release];
        [out_tex release];
        [in_tex release];
        [scaler_obj release];
        return false;
      }

      [in_tex setLabel:@"NeoStation MetalFX Spatial In"];
      [out_tex setLabel:@"NeoStation MetalFX Spatial Out"];

      m_scaler = MRCTransfer(scaler_obj);
      m_fence = std::move(fence);
      m_in_tex = MRCTransfer(in_tex);
      m_out_tex = MRCTransfer(out_tex);
      auto owned_view = MRCTransfer(out_view);
      if (built_m4)
      {
        Metal4RegisterResource(m_in_tex.Get());
        Metal4RegisterResource(m_out_tex.Get());
        Metal4RegisterResource(owned_view.Get());
      }
      TextureConfig cfg(out_w, out_h, 1, 1, 1, Util::ToAbstract(format), 0,
                        AbstractTextureType::Texture_2DArray);
      m_out_wrapper = std::make_unique<Texture>(std::move(owned_view), cfg);
      m_in_w = in_w;
      m_in_h = in_h;
      m_out_w = out_w;
      m_out_h = out_h;
      m_format = format;
      m_is_metal4 = built_m4;
      return true;
    }
  }
  return false;
}

const Metal::Texture* Metal::MetalFXSpatialUpscaler::Encode(
    id<MTLDevice> device, id<MTLCommandBuffer> cmdbuf, id<MTLTexture> src_mtl,
    const MathUtil::Rectangle<int>& src_rect, u32 src_layer,
    const MathUtil::Rectangle<int>& dst_rect, MathUtil::Rectangle<int>* out_src_rect)
{
  if (!device || !cmdbuf || !src_mtl)
    return nullptr;

  const int sw = src_rect.GetWidth();
  const int sh = src_rect.GetHeight();
  const int dw = dst_rect.GetWidth();
  const int dh = dst_rect.GetHeight();
  if (sw < 16 || sh < 16 || dw < sw || dh < sh)
    return nullptr;
  // Require meaningful enlargement (>= 1.05x on at least one axis) to justify GPU cost.
  if (static_cast<double>(dw) < static_cast<double>(sw) * 1.05 &&
      static_cast<double>(dh) < static_cast<double>(sh) * 1.05)
  {
    return nullptr;
  }

  const MTLPixelFormat fmt = [src_mtl pixelFormat];
  if (fmt != MTLPixelFormatRGBA8Unorm && fmt != MTLPixelFormatBGRA8Unorm)
    return nullptr;

  const u32 in_w = static_cast<u32>(sw);
  const u32 in_h = static_cast<u32>(sh);
  const u32 out_w = std::min<u32>(std::min<u32>(static_cast<u32>(dw), in_w * 3u), 8192u);
  const u32 out_h = std::min<u32>(std::min<u32>(static_cast<u32>(dh), in_h * 3u), 8192u);

  if (!EnsureScaler(device, in_w, in_h, out_w, out_h, fmt, false))
    return nullptr;

  if (@available(iOS 16.0, macOS 13.0, *))
  {
    @autoreleasepool
    {
      id<MTLFXSpatialScaler> scaler = static_cast<id<MTLFXSpatialScaler>>(m_scaler.Get());
      id<MTLTexture> input_for_scaler = nil;
      MRCOwned<id<MTLTexture>> temp_view;

      const bool full_rect = src_rect.left == 0 && src_rect.top == 0 &&
                             in_w == [src_mtl width] && in_h == [src_mtl height];
      const MTLTextureUsage req = [scaler colorTextureUsage];
      if (full_rect && ([src_mtl usage] & req) == req)
      {
        if ([src_mtl textureType] == MTLTextureType2D)
        {
          input_for_scaler = src_mtl;
        }
        else if ([src_mtl textureType] == MTLTextureType2DArray)
        {
          temp_view = MRCTransfer([src_mtl newTextureViewWithPixelFormat:fmt
                                                             textureType:MTLTextureType2D
                                                                  levels:NSMakeRange(0, 1)
                                                                  slices:NSMakeRange(src_layer, 1)]);
          input_for_scaler = temp_view.Get();
        }
      }

      if (!input_for_scaler)
      {
        id<MTLBlitCommandEncoder> blit = [cmdbuf blitCommandEncoder];
        if (!blit)
          return nullptr;
        [blit setLabel:@"MetalFX Spatial Input Copy"];
        [blit copyFromTexture:src_mtl
                  sourceSlice:src_layer
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(static_cast<NSUInteger>(src_rect.left),
                                            static_cast<NSUInteger>(src_rect.top), 0)
                   sourceSize:MTLSizeMake(in_w, in_h, 1)
                    toTexture:m_in_tex
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
        input_for_scaler = m_in_tex.Get();
      }

      [scaler setColorTexture:input_for_scaler];
      [scaler setInputContentWidth:in_w];
      [scaler setInputContentHeight:in_h];
      [scaler setOutputTexture:m_out_tex];
      [scaler encodeToCommandBuffer:cmdbuf];
      [scaler setColorTexture:nil];
      [scaler setOutputTexture:nil];

      if (out_src_rect)
        *out_src_rect = MathUtil::Rectangle<int>(0, 0, static_cast<int>(out_w),
                                                 static_cast<int>(out_h));
      return m_out_wrapper.get();
    }
  }
  return nullptr;
}

const Metal::Texture* Metal::MetalFXSpatialUpscaler::Encode4(
    id<MTLDevice> device, id cb4, id<MTLTexture> src_mtl,
    const MathUtil::Rectangle<int>& src_rect, u32 src_layer,
    const MathUtil::Rectangle<int>& dst_rect, MathUtil::Rectangle<int>* out_src_rect)
{
#if DOL_HAS_METAL4_SDK
  if (!device || !cb4 || !src_mtl || !Metal::IsMetal4Active())
    return nullptr;

  const int sw = src_rect.GetWidth();
  const int sh = src_rect.GetHeight();
  const int dw = dst_rect.GetWidth();
  const int dh = dst_rect.GetHeight();
  if (sw < 16 || sh < 16 || dw < sw || dh < sh)
    return nullptr;
  if (static_cast<double>(dw) < static_cast<double>(sw) * 1.05 &&
      static_cast<double>(dh) < static_cast<double>(sh) * 1.05)
  {
    return nullptr;
  }

  const MTLPixelFormat fmt = [src_mtl pixelFormat];
  if (fmt != MTLPixelFormatRGBA8Unorm && fmt != MTLPixelFormatBGRA8Unorm)
    return nullptr;

  const u32 in_w = static_cast<u32>(sw);
  const u32 in_h = static_cast<u32>(sh);
  const u32 out_w = std::min<u32>(std::min<u32>(static_cast<u32>(dw), in_w * 3u), 8192u);
  const u32 out_h = std::min<u32>(std::min<u32>(static_cast<u32>(dh), in_h * 3u), 8192u);

  if (!EnsureScaler(device, in_w, in_h, out_w, out_h, fmt, true))
    return nullptr;

  if (@available(iOS 26.0, macOS 26.0, *))
  {
    @autoreleasepool
    {
      id<MTL4CommandBuffer> m4cb = static_cast<id<MTL4CommandBuffer>>(cb4);
      id<MTL4FXSpatialScaler> s4 = static_cast<id<MTL4FXSpatialScaler>>(m_scaler.Get());
      id<MTLTexture> input_for_scaler = nil;
      MRCOwned<id<MTLTexture>> temp_view;

      const bool full_rect = src_rect.left == 0 && src_rect.top == 0 &&
                             in_w == [src_mtl width] && in_h == [src_mtl height];
      const MTLTextureUsage req = [s4 colorTextureUsage];
      if (full_rect && ([src_mtl usage] & req) == req)
      {
        if ([src_mtl textureType] == MTLTextureType2D)
        {
          input_for_scaler = src_mtl;
        }
        else if ([src_mtl textureType] == MTLTextureType2DArray)
        {
          temp_view = MRCTransfer([src_mtl newTextureViewWithPixelFormat:fmt
                                                             textureType:MTLTextureType2D
                                                                  levels:NSMakeRange(0, 1)
                                                                  slices:NSMakeRange(src_layer, 1)]);
          if (temp_view)
          {
            Metal4RegisterResource(temp_view.Get());
            input_for_scaler = temp_view.Get();
          }
        }
      }

      if (!input_for_scaler)
      {
        id<MTL4ComputeCommandEncoder> cenc = [m4cb computeCommandEncoder];
        if (!cenc)
          return nullptr;
        [cenc setLabel:@"MetalFX4 Spatial Input Copy"];
        [cenc barrierAfterQueueStages:MTLStageAll
                         beforeStages:MTLStageBlit
                    visibilityOptions:MTL4VisibilityOptionDevice];
        [cenc copyFromTexture:src_mtl
                  sourceSlice:src_layer
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(static_cast<NSUInteger>(src_rect.left),
                                            static_cast<NSUInteger>(src_rect.top), 0)
                   sourceSize:MTLSizeMake(in_w, in_h, 1)
                    toTexture:m_in_tex
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        [cenc barrierAfterStages:MTLStageBlit
               beforeQueueStages:MTLStageAll
               visibilityOptions:MTL4VisibilityOptionDevice];
        [cenc endEncoding];
        input_for_scaler = m_in_tex.Get();
      }

      if (input_for_scaler && input_for_scaler != m_in_tex.Get())
      {
        id<MTL4ComputeCommandEncoder> bar_enc = [m4cb computeCommandEncoder];
        if (bar_enc)
        {
          [bar_enc setLabel:@"MetalFX4 Spatial Input Sync"];
          [bar_enc barrierAfterQueueStages:(MTLStageFragment | MTLStageDispatch | MTLStageBlit)
                              beforeStages:MTLStageDispatch
                         visibilityOptions:MTL4VisibilityOptionDevice];
          [bar_enc endEncoding];
        }
      }

      [s4 setColorTexture:input_for_scaler];
      [s4 setInputContentWidth:in_w];
      [s4 setInputContentHeight:in_h];
      [s4 setOutputTexture:m_out_tex];
      [s4 encodeToCommandBuffer:m4cb];
      [s4 setColorTexture:nil];
      [s4 setOutputTexture:nil];

      if (temp_view)
        Metal4UnregisterResource(temp_view.Get());

      if (out_src_rect)
        *out_src_rect = MathUtil::Rectangle<int>(0, 0, static_cast<int>(out_w),
                                                 static_cast<int>(out_h));
      return m_out_wrapper.get();
    }
  }
#else
  (void)device;
  (void)cb4;
  (void)src_mtl;
  (void)src_rect;
  (void)src_layer;
  (void)dst_rect;
  (void)out_src_rect;
#endif
  return nullptr;
}

// ============================================================================
// Native Apple MetalFX Frame Interpolation (iOS 26.0+) + Optical Flow & Copy
// ============================================================================

Metal::MetalFXFrameInterpolator::MetalFXFrameInterpolator()
    : m_metrics(std::make_shared<SharedMetrics>())
{
  RegisterActiveFG(std::static_pointer_cast<void>(m_metrics), [](void* raw) {
    auto* m = static_cast<SharedMetrics*>(raw);
    m->followup_gen.fetch_add(1, std::memory_order_acq_rel);
    m->background_release.store(true, std::memory_order_release);
    // Synchronize with any in-flight follow-up block holding layer_mtx and snapshot M4 timeline.
    MRCOwned<id> fg_ev4;
    u64 wait_tick4 = 0;
    {
      std::lock_guard<std::mutex> lk(m->layer_mtx);
      fg_ev4 = m->fg_timeline_event4;
      wait_tick4 = m->fg_timeline_seq4;
    }
#if DOL_HAS_METAL4_SDK
    if (fg_ev4 && wait_tick4 > 0)
    {
      if (@available(iOS 26.0, macOS 26.0, *))
      {
        id<MTLSharedEvent> ev = static_cast<id<MTLSharedEvent>>(fg_ev4.Get());
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
        while ([ev signaledValue] < wait_tick4 && std::chrono::steady_clock::now() < deadline)
          std::this_thread::sleep_for(std::chrono::milliseconds(1));
      }
    }
#else
    (void)fg_ev4;
    (void)wait_tick4;
#endif
  });
  dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
      DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
  m_present_queue = dispatch_queue_create("com.neostation.dolphin.fg.present", attr);
  if (attr)
    dispatch_release(attr);
#if TARGET_OS_IOS
  @autoreleasepool
  {
    std::atomic<bool>* flag = &m_memory_warning;
    m_memory_observer = [[[NSNotificationCenter defaultCenter]
        addObserverForName:@"UIApplicationDidReceiveMemoryWarningNotification"
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification*) {
                  flag->store(true, std::memory_order_release);
                }] retain];
  }
#endif
}

Metal::MetalFXFrameInterpolator::~MetalFXFrameInterpolator()
{
  m_metrics->shutdown.store(true, std::memory_order_release);
  m_metrics->followup_gen.fetch_add(1, std::memory_order_acq_rel);
  if (m_present_queue)
  {
    dispatch_sync(m_present_queue, ^{
    });
    dispatch_release(m_present_queue);
    m_present_queue = nullptr;
  }
#if TARGET_OS_IOS
  if (m_memory_observer)
  {
    [[NSNotificationCenter defaultCenter] removeObserver:m_memory_observer];
    [m_memory_observer release];
    m_memory_observer = nullptr;
  }
#endif
  ReleaseResources();
}

bool Metal::MetalFXFrameInterpolator::IsSupported(id<MTLDevice> device)
{
  if (!device)
    return false;
  if (@available(iOS 26.0, macOS 26.0, *))
  {
    EnsureMetalFXLoaded();
    Class cls = NSClassFromString(@"MTLFXFrameInterpolatorDescriptor");
    return cls && [cls respondsToSelector:@selector(supportsDevice:)] &&
           [cls supportsDevice:device];
  }
  return false;
}

void Metal::MetalFXFrameInterpolator::AttachFGWorkCompletedHandler(
    id<MTLCommandBuffer> cb, std::shared_ptr<FGWorkCompletedState> ccap)
{
  if (!cb || !ccap || !ccap->metrics)
    return;
  ccap->metrics->inflight.fetch_add(1, std::memory_order_acq_rel);
  // IMPORTANT: This Objective-C block MUST live outside any C++ [&] lambda so Clang generates
  // ___copy_helper_block / ___destroy_helper_block for std::shared_ptr<FGWorkCompletedState>.
  [cb addCompletedHandler:^(id<MTLCommandBuffer> done_cb) {
    ccap->metrics->inflight.fetch_sub(1, std::memory_order_acq_rel);
    if ([done_cb status] == MTLCommandBufferStatusError)
    {
      ccap->metrics->gpu_failed.store(true, std::memory_order_release);
    }
    else
    {
      if (ccap->measure_ema)
      {
        const double g_start = [done_cb GPUStartTime];
        const double g_end = [done_cb GPUEndTime];
        if (g_end > g_start)
        {
          const double ms = (g_end - g_start) * 1000.0;
          const double prev_ema = ccap->metrics->ema_gpu_ms.load(std::memory_order_relaxed);
          const double next_ema = prev_ema > 0.0 ? (prev_ema * 0.8 + ms * 0.2) : ms;
          ccap->metrics->ema_gpu_ms.store(next_ema, std::memory_order_relaxed);
          ccap->metrics->ema_gen.fetch_add(1, std::memory_order_release);
        }
      }
      if (ccap->cut_buf)
      {
        const u32 cut_flag = *static_cast<const volatile u32*>([ccap->cut_buf contents]);
        if (cut_flag != 0u)
          ccap->metrics->last_cut.store(true, std::memory_order_release);
      }
    }
  }];
}

void Metal::MetalFXFrameInterpolator::AttachFGWorkFeedbackHandler4(
    id opts4, std::shared_ptr<FGWorkCompletedState> ccap)
{
#if DOL_HAS_METAL4_SDK
  if (!opts4 || !ccap || !ccap->metrics)
    return;
  if (@available(iOS 26.0, macOS 26.0, *))
  {
    ccap->metrics->inflight.fetch_add(1, std::memory_order_acq_rel);
    MTL4CommitOptions* opts = static_cast<MTL4CommitOptions*>(opts4);
    [opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
      ccap->metrics->inflight.fetch_sub(1, std::memory_order_acq_rel);
      if (fb && [fb error] != nil)
      {
        ccap->metrics->gpu_failed.store(true, std::memory_order_release);
      }
      else
      {
        if (ccap->measure_ema && fb)
        {
          const double g_start = [fb GPUStartTime];
          const double g_end = [fb GPUEndTime];
          if (g_end > g_start)
          {
            const double ms = (g_end - g_start) * 1000.0;
            const double prev_ema = ccap->metrics->ema_gpu_ms.load(std::memory_order_relaxed);
            const double next_ema = prev_ema > 0.0 ? (prev_ema * 0.8 + ms * 0.2) : ms;
            ccap->metrics->ema_gpu_ms.store(next_ema, std::memory_order_relaxed);
            ccap->metrics->ema_gen.fetch_add(1, std::memory_order_release);
          }
        }
        if (ccap->cut_buf)
        {
          const u32 cut_flag = *static_cast<const volatile u32*>([ccap->cut_buf contents]);
          if (cut_flag != 0u)
            ccap->metrics->last_cut.store(true, std::memory_order_release);
        }
      }
    }];
  }
#else
  (void)opts4;
  (void)ccap;
#endif
}

void Metal::MetalFXFrameInterpolator::EnterBackoffCooldown(bool defer_release)
{
  m_backoff_tier = std::min<u32>(m_backoff_tier + 1u, 4u);
  static constexpr u32 kBackoffFrames[4] = {180u, 600u, 1800u, 3600u};  // ~3s -> 10s -> 30s -> 60s
  m_backoff_frames = kBackoffFrames[m_backoff_tier - 1u];
  m_consec_overloads = 0;
  m_consec_slow_native = 0;
  m_consec_healthy = 0;
  m_consec_nil_drawables = 0;
  m_metrics->ema_gpu_ms.store(0.0, std::memory_order_relaxed);
  if (m_backoff_tier >= 1u)
  {
    if (defer_release)
    {
      // Never tear down Metal 4/3 FrameGen queues, events, or history textures mid-present while
      // the just-flushed frame still needs fallback presentation; release cleanly next frame.
      m_pending_release = true;
    }
    else
    {
      // Release the ~45 MB offscreen history/pyramid/MetalFX allocation pool immediately on
      // slowdown backoff so native 4x emulation reclaims VRAM without menu/cut sawtooth spikes.
      ReleaseResources();
    }
  }
  else
  {
    ResetHistory();
  }
}

bool Metal::MetalFXFrameInterpolator::ShouldUseOffscreenTarget(id<MTLDevice> device, bool enabled)
{
  if (Metal::IsBackgrounded())
  {
    ResetHistory();
    return false;
  }

  if (m_metrics->background_release.exchange(false, std::memory_order_acq_rel) || m_pending_release)
  {
    m_pending_release = false;
    ReleaseResources();
  }

  if (m_memory_warning.exchange(false, std::memory_order_acq_rel))
  {
    ReleaseResources();
    m_backoff_tier = 1;
    m_backoff_frames = 180;
    return false;
  }

  if (!enabled)
  {
    m_backoff_frames = 0;
    m_backoff_tier = 0;
    m_consec_overloads = 0;
    m_consec_slow_native = 0;
    m_consec_healthy = 0;
    m_consec_nil_drawables = 0;
    m_last_seen_ema_gen = m_metrics->ema_gen.load(std::memory_order_acquire);
    if (m_interpolator || m_history[0])
      ReleaseResources();
    return false;
  }

  if (m_shaders_failed || m_metrics->gpu_failed.load(std::memory_order_acquire))
    return false;

  if (!IsSupported(device))
    return false;

  if (IsThermalOrPowerConstrained())
  {
    ResetHistory();
    return false;
  }

  // During GPU/native-headroom cooldown, render directly into CAMetalDrawable (zero offscreen
  // render, zero luma pyramid, zero copy pass, and zero secondary-queue traffic) so native
  // emulation receives 100% of A18 Pro GPU and memory bandwidth.
  if (m_backoff_frames > 0)
  {
    --m_backoff_frames;
    if (m_backoff_frames == 0)
      m_metrics->ema_gpu_ms.store(0.0, std::memory_order_relaxed);
    ResetHistory();
    return false;
  }

  // Native headroom gate: FrameGen must ONLY activate during live, smooth emulation with genuine
  // spare GPU/CPU headroom (speed in [96%, 125%], unconstrained max_speed >= 125%, real native
  // FPS >= 24, and positive frame time <= 45 ms).
  // Idle boot screens such as "Compiling shaders" report native_speed == 0 and native_fps == 0:
  // skip cleanly without allocating resources and without entering a slowdown backoff.
  const auto& perf = Core::System::GetInstance().GetPerfMetrics();
  const double native_speed = perf.GetSpeed();
  const double max_speed = perf.GetMaxSpeed();
  const double native_fps = perf.GetFPS();
  const double frame_ms = perf.GetFrameTimeMs();
  if (!std::isfinite(native_speed) || native_speed <= 0.05 || !std::isfinite(native_fps) ||
      native_fps <= 0.05)
  {
    m_consec_healthy = 0;
    m_consec_slow_native = 0;
    ResetHistory();
    return false;
  }
  const bool speed_ok = (native_speed >= 0.96 && native_speed <= 1.25);
  const bool headroom_ok = !std::isfinite(max_speed) || (max_speed <= 0.05) || (max_speed >= 1.25);
  const bool pacing_ok =
      (native_fps >= 24.0) && (std::isfinite(frame_ms) && frame_ms > 0.05 && frame_ms <= 45.0);
  if (!speed_ok || !headroom_ok || !pacing_ok)
  {
    m_consec_healthy = 0;
    ++m_consec_slow_native;
    if (m_consec_slow_native >= 4)
      EnterBackoffCooldown();
    else
      ResetHistory();
    return false;
  }

  m_consec_slow_native = 0;
  if (!m_has_prev)
  {
    // Require 60 consecutive frames (~1.0s) of sustained headroom before allocating the ~45 MB
    // offscreen history pool so brief menu/loading/pause transitions never churn VRAM or thermal.
    if (++m_consec_healthy < 60)
      return false;
    m_consec_healthy = 0;
  }

  return true;
}

void Metal::MetalFXFrameInterpolator::ResetHistory()
{
  m_metrics->followup_gen.fetch_add(1, std::memory_order_acq_rel);
  m_has_prev = false;
  m_luma_valid[0] = false;
  m_luma_valid[1] = false;
  m_reset_next = true;
  m_last_native_time = 0.0;
  m_frame_active = false;
}

void Metal::MetalFXFrameInterpolator::ReleaseResources()
{
  m_pending_release = false;
  ResetHistory();
  // Drain any in-flight follow-up block on m_present_queue outside layer_mtx/drawable_mtx
  // so no concurrent [fq commit:] can race with removeResidencySet: or resource teardown.
  if (m_present_queue)
  {
    dispatch_sync(m_present_queue, ^{
    });
  }
  // Ensure the primary Metal 4 render queue has finished writing m_history[] and signaling
  // m_render_done_shared_event4 before releasing shared events or removing residency sets.
  if (m_use_metal4 && Metal::IsMetal4Active())
  {
    const u64 main_tick = Metal::Metal4LastSubmittedTick();
    if (main_tick > 0)
      Metal::Metal4WaitTick(main_tick);
  }
  MRCOwned<id> fg_ev4;
  u64 wait_tick4 = 0;
  {
    std::lock_guard<std::mutex> lk(m_metrics->layer_mtx);
    fg_ev4 = m_metrics->fg_timeline_event4;
    wait_tick4 = m_metrics->fg_timeline_seq4;
    m_metrics->fg_read_done_seq = 0;
    m_metrics->slot_busy_val[0] = 0;
    m_metrics->slot_busy_val[1] = 0;
    m_metrics->fg_timeline_seq4 = 0;
    m_metrics->fg_followup_tick4 = 0;
    m_metrics->fg_timeline_event4 = nullptr;
  }
#if DOL_HAS_METAL4_SDK
  if (fg_ev4 && wait_tick4 > 0)
  {
    if (@available(iOS 26.0, macOS 26.0, *))
    {
      id<MTLSharedEvent> ev = static_cast<id<MTLSharedEvent>>(fg_ev4.Get());
      const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
      while ([ev signaledValue] < wait_tick4 && std::chrono::steady_clock::now() < deadline)
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }
  }
  if (@available(iOS 26.0, macOS 26.0, *))
  {
    std::lock_guard<std::mutex> lk(m_metrics->layer_mtx);
    if (m_fg_queue4)
    {
      id<MTL4CommandQueue> q4 = static_cast<id<MTL4CommandQueue>>(m_fg_queue4.Get());
      if (m_fg_layer_rs4)
        [q4 removeResidencySet:static_cast<id<MTLResidencySet>>(m_fg_layer_rs4.Get())];
      if (id rset = Metal4ResidencySet())
        [q4 removeResidencySet:static_cast<id<MTLResidencySet>>(rset)];
    }
  }
#else
  (void)fg_ev4;
  (void)wait_tick4;
#endif
  if (m_use_metal4)
  {
    for (int i = 0; i < 2; ++i)
    {
      Metal4UnregisterResource(m_history[i].Get());
      Metal4UnregisterResource(m_half_color[i].Get());
      Metal4UnregisterResource(m_luma4[i].Get());
      Metal4UnregisterResource(m_luma16[i].Get());
      Metal4UnregisterResource(m_scene_cut_flag[i].Get());
    }
    Metal4UnregisterResource(m_mid_tex.Get());
    Metal4UnregisterResource(m_depth_tex.Get());
    Metal4UnregisterResource(m_motion_tex.Get());
    Metal4UnregisterResource(m_coarse_mv.Get());
    Metal4UnregisterResource(m_fine_mv.Get());
    Metal4UnregisterResource(m_cut_counter.Get());
    Metal4UnregisterResource(m_fg_params_buf4.Get());
  }
  m_use_metal4 = false;
  m_fg_layer_rs4 = nullptr;
  m_fg_queue4 = nullptr;
  m_render_done_shared_event4 = nullptr;
  m_fg_read_done_shared_event4 = nullptr;
  m_fg_timeline_event4 = nullptr;
  for (int i = 0; i < kFGSlotCount4; ++i)
  {
    m_fg_slots4[i].cmdbuf = nullptr;
    m_fg_slots4[i].allocator = nullptr;
    m_fg_slots4[i].tick = 0;
  }
  m_fg_slot_cursor4 = 0;
  m_fg_followup_alloc4 = nullptr;
  m_fg_followup_cb4 = nullptr;
  m_fg_cs_tbl4 = nullptr;
  m_fg_fs_tbl4 = nullptr;
  m_fg_followup_fs_tbl4 = nullptr;
  m_fg_params_buf4 = nullptr;
  m_fg_params_ptr4 = nullptr;
  m_fi_fence = nullptr;

  m_render_done_seq = 0;
  m_fg_read_done_event = nullptr;
  m_render_done_event = nullptr;
  m_fg_queue = nullptr;
  m_interpolator = nullptr;
  m_history[0] = nullptr;
  m_history[1] = nullptr;
  m_half_color[0] = nullptr;
  m_half_color[1] = nullptr;
  m_mid_tex = nullptr;
  m_depth_tex = nullptr;
  m_motion_tex = nullptr;
  m_luma4[0] = nullptr;
  m_luma4[1] = nullptr;
  m_luma16[0] = nullptr;
  m_luma16[1] = nullptr;
  m_coarse_mv = nullptr;
  m_fine_mv = nullptr;
  m_cut_counter = nullptr;
  m_scene_cut_flag[0] = nullptr;
  m_scene_cut_flag[1] = nullptr;
  m_width = m_height = m_interp_w = m_interp_h = m_mv_w = m_mv_h = 0;
  m_coarse_bx = m_coarse_by = m_fine_bx = m_fine_by = 0;
  m_format = MTLPixelFormatInvalid;
}

bool Metal::MetalFXFrameInterpolator::EnsureShaders(id<MTLDevice> device, MTLPixelFormat format)
{
  if (m_pso_luma && m_pso_match_coarse && m_pso_match_fine && m_pso_upsample_mv && m_pso_copy &&
      m_pso_copy_cut && m_copy_format == format)
  {
    return true;
  }
  if (m_shaders_failed)
    return false;

  @autoreleasepool
  {
    NSError* err = nil;
    NSString* src = [NSString stringWithUTF8String:kFrameGenMSL];
    auto lib = MRCTransfer([device newLibraryWithSource:src options:nil error:&err]);
    if (!lib)
    {
      m_shaders_failed = true;
      return false;
    }

    auto make_compute = [&](NSString* name) -> MRCOwned<id<MTLComputePipelineState>> {
      auto fn = MRCTransfer([lib newFunctionWithName:name]);
      if (!fn)
        return nullptr;
      NSError* p_err = nil;
      return MRCTransfer([device newComputePipelineStateWithFunction:fn error:&p_err]);
    };

    if (!m_pso_luma)
      m_pso_luma = make_compute(@"dol_fg_luma_pyramid");
    if (!m_pso_match_coarse)
      m_pso_match_coarse = make_compute(@"dol_fg_block_match_coarse");
    if (!m_pso_match_fine)
      m_pso_match_fine = make_compute(@"dol_fg_block_match_fine");
    if (!m_pso_upsample_mv)
      m_pso_upsample_mv = make_compute(@"dol_fg_upsample_mv");

    auto vfn = MRCTransfer([lib newFunctionWithName:@"dol_fg_copy_vertex"]);
    auto ffn = MRCTransfer([lib newFunctionWithName:@"dol_fg_copy_fragment"]);
    auto fcut = MRCTransfer([lib newFunctionWithName:@"dol_fg_copy_cut_fragment"]);
    if (!m_pso_luma || !m_pso_match_coarse || !m_pso_match_fine || !m_pso_upsample_mv || !vfn ||
        !ffn || !fcut)
    {
      m_shaders_failed = true;
      return false;
    }

    auto rdesc = MRCTransfer([MTLRenderPipelineDescriptor new]);
    [rdesc setVertexFunction:vfn];
    [rdesc setFragmentFunction:ffn];
    [[rdesc colorAttachments][0] setPixelFormat:format];
    m_pso_copy = MRCTransfer([device newRenderPipelineStateWithDescriptor:rdesc error:&err]);

    [rdesc setFragmentFunction:fcut];
    m_pso_copy_cut = MRCTransfer([device newRenderPipelineStateWithDescriptor:rdesc error:&err]);

    if (!m_pso_copy || !m_pso_copy_cut)
    {
      m_shaders_failed = true;
      return false;
    }
    m_copy_format = format;
    return true;
  }
}

bool Metal::MetalFXFrameInterpolator::EnsureResources(id<MTLDevice> device, u32 width, u32 height,
                                                      MTLPixelFormat format)
{
  if (width < 64 || height < 64 || width > 4096 || height > 4096)
    return false;
  if (format != MTLPixelFormatBGRA8Unorm && format != MTLPixelFormatRGBA8Unorm)
    return false;
  if (m_interpolator && m_width == width && m_height == height && m_format == format)
    return true;

  ReleaseResources();
  if (!EnsureShaders(device, format))
    return false;

  if (@available(iOS 26.0, macOS 26.0, *))
  {
    @autoreleasepool
    {
      Class cls = NSClassFromString(@"MTLFXFrameInterpolatorDescriptor");
      if (!cls || ![cls supportsDevice:device])
        return false;

      const u32 mv_w = std::max<u32>(width / 4u, 16u);
      const u32 mv_h = std::max<u32>(height / 4u, 16u);
      const u32 interp_w = mv_w * 2u;
      const u32 interp_h = mv_h * 2u;
      const u32 l16_w = std::max<u32>(mv_w / 4u, 8u);
      const u32 l16_h = std::max<u32>(mv_h / 4u, 8u);

      auto desc = MRCTransfer(static_cast<DOLFrameInterpolatorDescClass*>([[cls alloc] init]));
      [desc setColorTextureFormat:format];
      [desc setOutputTextureFormat:format];
      [desc setDepthTextureFormat:MTLPixelFormatR32Float];
      [desc setMotionTextureFormat:MTLPixelFormatRG16Float];
      [desc setInputWidth:mv_w];
      [desc setInputHeight:mv_h];
      // Run MetalFX synthesis at half linear resolution (4x fewer pixels than full Retina
      // drawable, e.g. 1434x660 vs 2868x1320) to keep fg_cb well under budget (~2.5-3.5 ms)
      // while native frames in m_history[0/1] remain full crisp Retina resolution.
      [desc setOutputWidth:interp_w];
      [desc setOutputHeight:interp_h];

      const bool want_m4 = Metal::IsMetal4Active();
      id fi_obj = nil;
      MRCOwned<id<MTLFence>> fi_fence;
      MTLTextureUsage color_u = MTLTextureUsageShaderRead;
      MTLTextureUsage out_u_base = MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
      MTLTextureUsage depth_u_base = MTLTextureUsageShaderRead;
      MTLTextureUsage motion_u_base = MTLTextureUsageShaderRead;
      bool built_m4 = false;

#if DOL_HAS_METAL4_SDK
      if (want_m4)
      {
        id<MTL4Compiler> comp4 = static_cast<id<MTL4Compiler>>(Metal4Compiler());
        const BOOL ok4 =
            comp4 && [cls respondsToSelector:@selector(supportsMetal4FX:)] &&
            [cls supportsMetal4FX:device];
        if (!ok4)
          return false;
        id<MTL4FXFrameInterpolator> fi4 =
            [desc newFrameInterpolatorWithDevice:device compiler:comp4];
        if (!fi4)
          return false;
        fi_fence = MRCTransfer([device newFence]);
        if (fi_fence)
          [fi4 setFence:fi_fence.Get()];
        color_u = [fi4 colorTextureUsage];
        out_u_base = [fi4 outputTextureUsage];
        depth_u_base = [fi4 depthTextureUsage];
        motion_u_base = [fi4 motionTextureUsage];
        fi_obj = static_cast<id>(fi4);
        built_m4 = true;
      }
      else
#endif
      {
        DOL_FI_PROTO fi3 = [desc newFrameInterpolatorWithDevice:device];
        if (!fi3)
          return false;
        color_u = [fi3 colorTextureUsage];
        out_u_base = [fi3 outputTextureUsage];
        depth_u_base = [fi3 depthTextureUsage];
        motion_u_base = [fi3 motionTextureUsage];
        fi_obj = static_cast<id>(fi3);
      }

      auto make_tex = [&](MTLPixelFormat pf, u32 tw, u32 th, MTLTextureUsage usage,
                          NSString* label) -> MRCOwned<id<MTLTexture>> {
        MTLTextureDescriptor* td =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf
                                                               width:tw
                                                              height:th
                                                           mipmapped:NO];
        [td setStorageMode:MTLStorageModePrivate];
        [td setUsage:usage];
        id<MTLTexture> t = [device newTextureWithDescriptor:td];
        if (t && label)
          [t setLabel:label];
        return MRCTransfer(t);
      };

      const MTLTextureUsage native_u = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
      const MTLTextureUsage half_color_u =
          color_u | MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
      const MTLTextureUsage out_u = out_u_base | MTLTextureUsageShaderRead;
      const MTLTextureUsage depth_u = depth_u_base | MTLTextureUsageRenderTarget;
      const MTLTextureUsage motion_u = motion_u_base | MTLTextureUsageShaderWrite |
                                       MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;

      m_interpolator = MRCTransfer(fi_obj);
      m_fi_fence = std::move(fi_fence);
      m_use_metal4 = built_m4;
      m_render_done_seq = 0;
      {
        std::lock_guard<std::mutex> lk(m_metrics->layer_mtx);
        m_metrics->fg_read_done_seq = 0;
        m_metrics->slot_busy_val[0] = 0;
        m_metrics->slot_busy_val[1] = 0;
        m_metrics->fg_timeline_seq4 = 0;
        m_metrics->fg_followup_tick4 = 0;
        m_metrics->fg_timeline_event4 = nullptr;
      }

      for (int i = 0; i < 2; ++i)
      {
        m_history[i] = make_tex(format, width, height, native_u,
                                i == 0 ? @"Dolphin FG History 0" : @"Dolphin FG History 1");
        m_half_color[i] = make_tex(format, interp_w, interp_h, half_color_u,
                                   i == 0 ? @"Dolphin FG Half Color 0" : @"Dolphin FG Half Color 1");
        m_luma4[i] = make_tex(MTLPixelFormatR8Unorm, mv_w, mv_h,
                              MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
                              @"Dolphin FG Luma 1/4");
        m_luma16[i] = make_tex(MTLPixelFormatR8Unorm, l16_w, l16_h,
                               MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
                               @"Dolphin FG Luma 1/16");
      }
      m_mid_tex = make_tex(format, interp_w, interp_h, out_u, @"Dolphin FG Midpoint");
      m_depth_tex = make_tex(MTLPixelFormatR32Float, mv_w, mv_h, depth_u, @"Dolphin FG Depth");
      m_motion_tex = make_tex(MTLPixelFormatRG16Float, mv_w, mv_h, motion_u, @"Dolphin FG Motion");

      m_coarse_bx = (l16_w + 7u) / 8u;
      m_coarse_by = (l16_h + 7u) / 8u;
      m_fine_bx = (mv_w + 7u) / 8u;
      m_fine_by = (mv_h + 7u) / 8u;

      const MTLResourceOptions priv_opts =
          MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeTracked;
      const MTLResourceOptions shared_opts = MTLResourceStorageModeShared;
      m_coarse_mv = MRCTransfer([device
          newBufferWithLength:std::max<size_t>(size_t(m_coarse_bx) * m_coarse_by * 8u, 16u)
                      options:priv_opts]);
      m_fine_mv = MRCTransfer([device
          newBufferWithLength:std::max<size_t>(size_t(m_fine_bx) * m_fine_by * 8u, 16u)
                      options:priv_opts]);
      m_cut_counter = MRCTransfer([device newBufferWithLength:16 options:priv_opts]);
      m_scene_cut_flag[0] = MRCTransfer([device newBufferWithLength:16 options:shared_opts]);
      m_scene_cut_flag[1] = MRCTransfer([device newBufferWithLength:16 options:shared_opts]);

      if (!m_history[0] || !m_history[1] || !m_half_color[0] || !m_half_color[1] || !m_mid_tex ||
          !m_depth_tex || !m_motion_tex || !m_luma4[0] || !m_luma4[1] || !m_luma16[0] ||
          !m_luma16[1] || !m_coarse_mv || !m_fine_mv || !m_cut_counter || !m_scene_cut_flag[0] ||
          !m_scene_cut_flag[1])
      {
        ReleaseResources();
        return false;
      }

#if DOL_HAS_METAL4_SDK
      if (built_m4)
      {
        id<MTL4CommandQueue> fq4 = [device newMTL4CommandQueue];
        if (fq4)
        {
          if (id rset = Metal4ResidencySet())
            [fq4 addResidencySet:static_cast<id<MTLResidencySet>>(rset)];
        }
        m_fg_queue4 = fq4 ? MRCTransfer(static_cast<id>(fq4)) : nullptr;
        m_render_done_shared_event4 = MRCTransfer(static_cast<id>([device newSharedEvent]));
        m_fg_read_done_shared_event4 = MRCTransfer(static_cast<id>([device newSharedEvent]));
        m_fg_timeline_event4 = MRCTransfer(static_cast<id>([device newSharedEvent]));

        bool slots_ok = true;
        for (int i = 0; i < kFGSlotCount4; ++i)
        {
          id<MTL4CommandAllocator> alloc = [device newCommandAllocator];
          id<MTL4CommandBuffer> cb = [device newCommandBuffer];
          if (!alloc || !cb)
          {
            [alloc release];
            [cb release];
            slots_ok = false;
            break;
          }
          m_fg_slots4[i].allocator = MRCTransfer(static_cast<id>(alloc));
          m_fg_slots4[i].cmdbuf = MRCTransfer(static_cast<id>(cb));
          m_fg_slots4[i].tick = 0;
        }
        m_fg_slot_cursor4 = 0;
        m_fg_followup_alloc4 = MRCTransfer(static_cast<id>([device newCommandAllocator]));
        m_fg_followup_cb4 = MRCTransfer(static_cast<id>([device newCommandBuffer]));

        auto make_fg_tbl = [&](NSUInteger bufs, NSUInteger texs) -> MRCOwned<id> {
          auto td = MRCTransfer([MTL4ArgumentTableDescriptor new]);
          [td setMaxBufferBindCount:bufs];
          [td setMaxTextureBindCount:texs];
          [td setMaxSamplerStateBindCount:0];
          NSError* terr = nil;
          id<MTL4ArgumentTable> tbl = [device newArgumentTableWithDescriptor:td error:&terr];
          return tbl ? MRCTransfer(static_cast<id>(tbl)) : nullptr;
        };
        m_fg_cs_tbl4 = make_fg_tbl(8, 8);
        m_fg_fs_tbl4 = make_fg_tbl(4, 4);
        m_fg_followup_fs_tbl4 = make_fg_tbl(4, 4);

        m_fg_params_buf4 = MRCTransfer([device
            newBufferWithLength:static_cast<NSUInteger>(kFGSlotCount4) * 256u
                        options:MTLResourceStorageModeShared |
                                MTLResourceCPUCacheModeWriteCombined |
                                MTLResourceHazardTrackingModeUntracked]);
        if (m_fg_params_buf4)
        {
          [m_fg_params_buf4 setLabel:@"Dolphin FG M4 Params"];
          m_fg_params_ptr4 = static_cast<u8*>([m_fg_params_buf4 contents]);
        }

        if (!m_fg_queue4 || !m_render_done_shared_event4 || !m_fg_read_done_shared_event4 ||
            !m_fg_timeline_event4 || !slots_ok || !m_fg_followup_alloc4 || !m_fg_followup_cb4 ||
            !m_fg_cs_tbl4 || !m_fg_fs_tbl4 || !m_fg_followup_fs_tbl4 || !m_fg_params_buf4 ||
            !m_fg_params_ptr4)
        {
          ReleaseResources();
          return false;
        }

        for (int i = 0; i < 2; ++i)
        {
          Metal4RegisterResource(m_history[i].Get());
          Metal4RegisterResource(m_half_color[i].Get());
          Metal4RegisterResource(m_luma4[i].Get());
          Metal4RegisterResource(m_luma16[i].Get());
          Metal4RegisterResource(m_scene_cut_flag[i].Get());
        }
        Metal4RegisterResource(m_mid_tex.Get());
        Metal4RegisterResource(m_depth_tex.Get());
        Metal4RegisterResource(m_motion_tex.Get());
        Metal4RegisterResource(m_coarse_mv.Get());
        Metal4RegisterResource(m_fine_mv.Get());
        Metal4RegisterResource(m_cut_counter.Get());
        Metal4RegisterResource(m_fg_params_buf4.Get());
        Metal4CommitResidencyIfNeeded();

        {
          std::lock_guard<std::mutex> lk(m_metrics->layer_mtx);
          m_metrics->fg_timeline_event4 = m_fg_timeline_event4;
        }

        // Initialize constant depth (1.0) and zero motion once on m_fg_queue4.
        id init_cb4 = nil;
        const int init_slot = AcquireFGSlot4(&init_cb4, @"Dolphin FG M4 Init");
        if (init_slot >= 0 && init_cb4)
        {
          auto rp4 = MRCTransfer([MTL4RenderPassDescriptor new]);
          rp4.Get().colorAttachments[0].texture = m_depth_tex;
          rp4.Get().colorAttachments[0].loadAction = MTLLoadActionClear;
          rp4.Get().colorAttachments[0].storeAction = MTLStoreActionStore;
          rp4.Get().colorAttachments[0].clearColor = MTLClearColorMake(1.0, 0.0, 0.0, 0.0);
          rp4.Get().colorAttachments[1].texture = m_motion_tex;
          rp4.Get().colorAttachments[1].loadAction = MTLLoadActionClear;
          rp4.Get().colorAttachments[1].storeAction = MTLStoreActionStore;
          rp4.Get().colorAttachments[1].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);
          id<MTL4RenderCommandEncoder> enc4 =
              [static_cast<id<MTL4CommandBuffer>>(init_cb4)
                  renderCommandEncoderWithDescriptor:rp4.Get()];
          [enc4 endEncoding];
          [static_cast<id<MTL4CommandBuffer>>(init_cb4) endCommandBuffer];
          if (!Metal::IsBackgrounded())
          {
            std::lock_guard<std::mutex> lk(m_metrics->layer_mtx);
            id<MTL4CommandBuffer> cbs[1] = {static_cast<id<MTL4CommandBuffer>>(init_cb4)};
            id<MTL4CommandQueue> q4 = static_cast<id<MTL4CommandQueue>>(m_fg_queue4.Get());
            [q4 commit:cbs count:1];
            const u64 tick = ++m_metrics->fg_timeline_seq4;
            [q4 signalEvent:static_cast<id<MTLSharedEvent>>(m_fg_timeline_event4.Get())
                      value:tick];
            m_fg_slots4[init_slot].tick = tick;
          }
        }
      }
      else
#endif
      {
        m_fg_queue = MRCTransfer([device newCommandQueue]);
        if (m_fg_queue)
          [m_fg_queue setLabel:@"Dolphin FrameGen Queue"];
        m_render_done_event = MRCTransfer([device newEvent]);
        m_fg_read_done_event = MRCTransfer([device newEvent]);
        if (!m_fg_queue || !m_render_done_event || !m_fg_read_done_event)
        {
          ReleaseResources();
          return false;
        }

        // Initialize constant depth (1.0) and zero motion once on the dedicated FrameGen queue.
        auto init_cb = MRCRetain([m_fg_queue commandBuffer]);
        if (init_cb)
        {
          auto rp = MRCTransfer([MTLRenderPassDescriptor new]);
          [rp colorAttachments][0].texture = m_depth_tex;
          [rp colorAttachments][0].loadAction = MTLLoadActionClear;
          [rp colorAttachments][0].storeAction = MTLStoreActionStore;
          [rp colorAttachments][0].clearColor = MTLClearColorMake(1.0, 0.0, 0.0, 0.0);
          [rp colorAttachments][1].texture = m_motion_tex;
          [rp colorAttachments][1].loadAction = MTLLoadActionClear;
          [rp colorAttachments][1].storeAction = MTLStoreActionStore;
          [rp colorAttachments][1].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);
          id<MTLRenderCommandEncoder> enc = [init_cb renderCommandEncoderWithDescriptor:rp];
          [enc endEncoding];
          Metal::CommitCommandBuffer(init_cb, true);
        }
      }

      m_width = width;
      m_height = height;
      m_interp_w = interp_w;
      m_interp_h = interp_h;
      m_mv_w = mv_w;
      m_mv_h = mv_h;
      m_format = format;
      m_slot = 0;
      m_has_prev = false;
      m_luma_valid[0] = false;
      m_luma_valid[1] = false;
      m_reset_next = true;
      return true;
    }
  }
  return false;
}

id<MTLTexture> Metal::MetalFXFrameInterpolator::BeginFrame(id<MTLDevice> device, u32 width,
                                                           u32 height, MTLPixelFormat format)
{
  if (!EnsureResources(device, width, height, format))
  {
    m_frame_active = false;
    return nil;
  }
  m_frame_active = true;
  return m_history[m_slot].Get();
}

void Metal::MetalFXFrameInterpolator::EncodeWaitForSlotReady(id<MTLCommandBuffer> render_cb)
{
  if (!m_frame_active || !render_cb || !m_fg_read_done_event)
    return;
  u64 wait_val = 0;
  {
    std::lock_guard<std::mutex> lk(m_metrics->layer_mtx);
    wait_val = m_metrics->slot_busy_val[m_slot];
  }
  if (wait_val > 0)
    [render_cb encodeWaitForEvent:m_fg_read_done_event value:wait_val];
}

u64 Metal::MetalFXFrameInterpolator::EncodeSignalForHandoff(id<MTLCommandBuffer> render_cb)
{
  if (!m_frame_active || !render_cb || !m_render_done_event)
    return 0;
  const u64 val = ++m_render_done_seq;
  [render_cb encodeSignalEvent:m_render_done_event value:val];
  return val;
}

bool Metal::MetalFXFrameInterpolator::GetWaitForSlotReady4(id* out_shared_event, u64* out_wait_value)
{
  if (!m_frame_active || !m_use_metal4 || !m_fg_read_done_shared_event4)
    return false;
  u64 wait_val = 0;
  {
    std::lock_guard<std::mutex> lk(m_metrics->layer_mtx);
    wait_val = m_metrics->slot_busy_val[m_slot];
  }
  if (wait_val == 0)
    return false;
  if (out_shared_event)
    *out_shared_event = m_fg_read_done_shared_event4.Get();
  if (out_wait_value)
    *out_wait_value = wait_val;
  return true;
}

bool Metal::MetalFXFrameInterpolator::GetSignalForHandoff4(id* out_shared_event,
                                                           u64* out_signal_value)
{
  if (!m_frame_active || !m_use_metal4 || !m_render_done_shared_event4)
    return false;
  const u64 val = ++m_render_done_seq;
  if (out_shared_event)
    *out_shared_event = m_render_done_shared_event4.Get();
  if (out_signal_value)
    *out_signal_value = val;
  return true;
}

void Metal::MetalFXFrameInterpolator::EnsureLayerResidency4(CAMetalLayer* layer)
{
#if DOL_HAS_METAL4_SDK
  if (!m_use_metal4 || !layer || !m_fg_queue4)
    return;
  if (@available(iOS 26.0, macOS 26.0, *))
  {
    id<MTLResidencySet> lrs = [layer residencySet];
    if (!lrs || lrs == m_fg_layer_rs4.Get())
      return;
    id<MTL4CommandQueue> q4 = static_cast<id<MTL4CommandQueue>>(m_fg_queue4.Get());
    if (m_fg_layer_rs4)
      [q4 removeResidencySet:static_cast<id<MTLResidencySet>>(m_fg_layer_rs4.Get())];
    [q4 addResidencySet:lrs];
    m_fg_layer_rs4 = MRCRetain(static_cast<id>(lrs));
  }
#else
  (void)layer;
#endif
}

int Metal::MetalFXFrameInterpolator::AcquireFGSlot4(id* out_cb4, NSString* label)
{
  if (out_cb4)
    *out_cb4 = nil;
#if DOL_HAS_METAL4_SDK
  if (!m_use_metal4 || !m_fg_timeline_event4)
    return -1;
  if (@available(iOS 26.0, macOS 26.0, *))
  {
    id<MTLSharedEvent> ev = static_cast<id<MTLSharedEvent>>(m_fg_timeline_event4.Get());
    const int idx = m_fg_slot_cursor4;
    m_fg_slot_cursor4 = (m_fg_slot_cursor4 + 1) % kFGSlotCount4;
    auto& slot = m_fg_slots4[idx];
    if (slot.tick > 0 && [ev signaledValue] < slot.tick)
    {
      const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(500);
      while ([ev signaledValue] < slot.tick && std::chrono::steady_clock::now() < deadline)
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }
    id<MTL4CommandAllocator> alloc = static_cast<id<MTL4CommandAllocator>>(slot.allocator.Get());
    id<MTL4CommandBuffer> cb = static_cast<id<MTL4CommandBuffer>>(slot.cmdbuf.Get());
    if (!alloc || !cb)
      return -1;
    [alloc reset];
    [cb beginCommandBufferWithAllocator:alloc];
    if (label)
      [cb setLabel:label];
    if (out_cb4)
      *out_cb4 = static_cast<id>(cb);
    return idx;
  }
#else
  (void)label;
#endif
  return -1;
}

void Metal::MetalFXFrameInterpolator::EncodeLumaAndMotion4(id cb4, int slot_idx, u32 curr_slot,
                                                           u32 prev_slot, bool build_prev_luma,
                                                           bool do_motion)
{
#if DOL_HAS_METAL4_SDK
  if (!cb4 || slot_idx < 0 || !m_fg_cs_tbl4 || !m_fg_params_buf4 || !m_fg_params_ptr4)
    return;
  if (@available(iOS 26.0, macOS 26.0, *))
  {
    id<MTL4CommandBuffer> m4cb = static_cast<id<MTL4CommandBuffer>>(cb4);
    id<MTL4ComputeCommandEncoder> enc = [m4cb computeCommandEncoder];
    if (!enc)
      return;
    [enc setLabel:@"Dolphin FG M4 Luma + Flow"];
    [enc barrierAfterQueueStages:MTLStageAll
                    beforeStages:(MTLStageDispatch | MTLStageBlit)
               visibilityOptions:MTL4VisibilityOptionDevice];
    id<MTL4ArgumentTable> tbl = static_cast<id<MTL4ArgumentTable>>(m_fg_cs_tbl4.Get());
    [enc setArgumentTable:tbl];

    auto encode_luma = [&](u32 s) {
      [enc setComputePipelineState:m_pso_luma];
      [tbl setTexture:[m_history[s] gpuResourceID] atIndex:0];
      [tbl setTexture:[m_luma4[s] gpuResourceID] atIndex:1];
      [tbl setTexture:[m_luma16[s] gpuResourceID] atIndex:2];
      [tbl setTexture:[m_half_color[s] gpuResourceID] atIndex:3];
      const NSUInteger gx = (m_mv_w + 15u) / 16u;
      const NSUInteger gy = (m_mv_h + 15u) / 16u;
      [enc dispatchThreadgroups:MTLSizeMake(gx, gy, 1)
          threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
      m_luma_valid[s] = true;
    };

    if (build_prev_luma)
      encode_luma(prev_slot);
    encode_luma(curr_slot);

    if (do_motion)
    {
      struct FGMatchParams
      {
        u32 cur_w, cur_h;
        u32 bx, by;
        u32 pred_bx, pred_by;
        u32 pred_stride;
        u32 pad0;
      };
      const u64 base_off = static_cast<u64>(slot_idx) * 256u;
      u8* pbase = m_fg_params_ptr4 + base_off;
      const u64 paddr = [m_fg_params_buf4 gpuAddress] + base_off;

      FGMatchParams coarse_p = {
          static_cast<u32>([m_luma16[curr_slot] width]),
          static_cast<u32>([m_luma16[curr_slot] height]),
          m_coarse_bx, m_coarse_by, 0u, 0u, 1u, 0u,
      };
      FGMatchParams fine_p = {
          m_mv_w, m_mv_h, m_fine_bx, m_fine_by, m_coarse_bx, m_coarse_by, 4u, 0u,
      };
      u32 dims[4] = {m_mv_w, m_mv_h, m_fine_bx, m_fine_by};
      memcpy(pbase + 0, &coarse_p, sizeof(coarse_p));
      memcpy(pbase + 64, &fine_p, sizeof(fine_p));
      memcpy(pbase + 128, dims, sizeof(dims));

      [enc fillBuffer:m_cut_counter range:NSMakeRange(0, 16) value:0];
      [enc barrierAfterEncoderStages:(MTLStageDispatch | MTLStageBlit)
                 beforeEncoderStages:MTLStageDispatch
                   visibilityOptions:MTL4VisibilityOptionDevice];

      // Pass 1: Coarse 1/16 search
      [enc setComputePipelineState:m_pso_match_coarse];
      [tbl setTexture:[m_luma16[curr_slot] gpuResourceID] atIndex:0];
      [tbl setTexture:[m_luma16[prev_slot] gpuResourceID] atIndex:1];
      [tbl setAddress:(paddr + 0) atIndex:0];
      [tbl setAddress:[m_coarse_mv gpuAddress] atIndex:1];
      [enc dispatchThreadgroups:MTLSizeMake(m_coarse_bx, m_coarse_by, 1)
          threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
      [enc barrierAfterEncoderStages:MTLStageDispatch
                 beforeEncoderStages:MTLStageDispatch
                   visibilityOptions:MTL4VisibilityOptionDevice];

      // Pass 2: Fine 1/4 refinement
      [enc setComputePipelineState:m_pso_match_fine];
      [tbl setTexture:[m_luma4[curr_slot] gpuResourceID] atIndex:0];
      [tbl setTexture:[m_luma4[prev_slot] gpuResourceID] atIndex:1];
      [tbl setAddress:(paddr + 64) atIndex:0];
      [tbl setAddress:[m_coarse_mv gpuAddress] atIndex:1];
      [tbl setAddress:[m_fine_mv gpuAddress] atIndex:2];
      [tbl setAddress:[m_cut_counter gpuAddress] atIndex:3];
      [enc dispatchThreadgroups:MTLSizeMake(m_fine_bx, m_fine_by, 1)
          threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
      [enc barrierAfterEncoderStages:MTLStageDispatch
                 beforeEncoderStages:MTLStageDispatch
                   visibilityOptions:MTL4VisibilityOptionDevice];

      // Pass 3: Upsample MV + scene-cut flag
      [enc setComputePipelineState:m_pso_upsample_mv];
      [tbl setAddress:[m_fine_mv gpuAddress] atIndex:0];
      [tbl setAddress:[m_cut_counter gpuAddress] atIndex:1];
      [tbl setAddress:[m_scene_cut_flag[curr_slot] gpuAddress] atIndex:2];
      [tbl setAddress:(paddr + 128) atIndex:3];
      [tbl setTexture:[m_motion_tex gpuResourceID] atIndex:0];
      [tbl setTexture:[m_luma4[curr_slot] gpuResourceID] atIndex:1];
      [tbl setTexture:[m_luma4[prev_slot] gpuResourceID] atIndex:2];
      [enc dispatchThreadgroups:MTLSizeMake((m_mv_w + 15u) / 16u, (m_mv_h + 15u) / 16u, 1)
          threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    }

    [enc barrierAfterStages:(MTLStageDispatch | MTLStageBlit)
          beforeQueueStages:MTLStageAll
          visibilityOptions:MTL4VisibilityOptionDevice];
    [enc endEncoding];
  }
#else
  (void)cb4;
  (void)slot_idx;
  (void)curr_slot;
  (void)prev_slot;
  (void)build_prev_luma;
  (void)do_motion;
#endif
}

bool Metal::MetalFXFrameInterpolator::EncodeCopyToDrawable4(id cb4, id fs_tbl,
                                                            id<MTLTexture> primary_tex,
                                                            id<MTLTexture> fallback_tex,
                                                            id<MTLBuffer> cut_flag_buf,
                                                            id<MTLTexture> dst_drawable_tex)
{
#if DOL_HAS_METAL4_SDK
  if (!cb4 || !fs_tbl || !primary_tex || !dst_drawable_tex)
    return false;
  if (@available(iOS 26.0, macOS 26.0, *))
  {
    @autoreleasepool
    {
      auto rp4 = MRCTransfer([MTL4RenderPassDescriptor new]);
      rp4.Get().colorAttachments[0].texture = dst_drawable_tex;
      rp4.Get().colorAttachments[0].loadAction = MTLLoadActionDontCare;
      rp4.Get().colorAttachments[0].storeAction = MTLStoreActionStore;
      id<MTL4RenderCommandEncoder> enc =
          [static_cast<id<MTL4CommandBuffer>>(cb4)
              renderCommandEncoderWithDescriptor:rp4.Get()];
      if (!enc)
        return false;
      [enc setLabel:@"Dolphin FG M4 Copy"];
      [enc barrierAfterQueueStages:MTLStageAll
                      beforeStages:(MTLStageVertex | MTLStageFragment)
                 visibilityOptions:MTL4VisibilityOptionDevice];
      id<MTL4ArgumentTable> tbl = static_cast<id<MTL4ArgumentTable>>(fs_tbl);
      [enc setArgumentTable:tbl atStages:MTLRenderStageFragment];
      if (fallback_tex && cut_flag_buf)
      {
        [enc setRenderPipelineState:m_pso_copy_cut];
        [tbl setTexture:[primary_tex gpuResourceID] atIndex:0];
        [tbl setTexture:[fallback_tex gpuResourceID] atIndex:1];
        [tbl setAddress:[cut_flag_buf gpuAddress] atIndex:0];
      }
      else
      {
        [enc setRenderPipelineState:m_pso_copy];
        [tbl setTexture:[primary_tex gpuResourceID] atIndex:0];
      }
      [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
      [enc endEncoding];
      return true;
    }
  }
#else
  (void)cb4;
  (void)fs_tbl;
  (void)primary_tex;
  (void)fallback_tex;
  (void)cut_flag_buf;
  (void)dst_drawable_tex;
#endif
  return false;
}

void Metal::MetalFXFrameInterpolator::EncodeLumaPyramid(id<MTLCommandBuffer> cmdbuf, u32 slot)
{
  id<MTLComputeCommandEncoder> enc = [cmdbuf computeCommandEncoder];
  if (!enc)
    return;
  [enc setLabel:@"Dolphin FG Luma Pyramid"];
  [enc setComputePipelineState:m_pso_luma];
  [enc setTexture:m_history[slot] atIndex:0];
  [enc setTexture:m_luma4[slot] atIndex:1];
  [enc setTexture:m_luma16[slot] atIndex:2];
  [enc setTexture:m_half_color[slot] atIndex:3];
  const NSUInteger gx = (m_mv_w + 15u) / 16u;
  const NSUInteger gy = (m_mv_h + 15u) / 16u;
  [enc dispatchThreadgroups:MTLSizeMake(gx, gy, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
  [enc endEncoding];
  m_luma_valid[slot] = true;
}

void Metal::MetalFXFrameInterpolator::EncodeMotionSearch(id<MTLCommandBuffer> cmdbuf, u32 curr_slot,
                                                         u32 prev_slot)
{
  struct FGMatchParams
  {
    u32 cur_w, cur_h;
    u32 bx, by;
    u32 pred_bx, pred_by;
    u32 pred_stride;
    u32 pad0;
  };

  id<MTLBlitCommandEncoder> blit = [cmdbuf blitCommandEncoder];
  if (blit)
  {
    [blit fillBuffer:m_cut_counter range:NSMakeRange(0, 16) value:0];
    [blit endEncoding];
  }

  id<MTLComputeCommandEncoder> enc = [cmdbuf computeCommandEncoder];
  if (!enc)
    return;
  [enc setLabel:@"Dolphin FG Optical Flow"];

  // Pass 1: Coarse 1/16 search (16x16 threads/block, +-8 coarse = +-128 full-res px)
  FGMatchParams coarse_p = {
      static_cast<u32>([m_luma16[curr_slot] width]),
      static_cast<u32>([m_luma16[curr_slot] height]),
      m_coarse_bx,
      m_coarse_by,
      0u,
      0u,
      1u,
      0u,
  };
  [enc setComputePipelineState:m_pso_match_coarse];
  [enc setTexture:m_luma16[curr_slot] atIndex:0];
  [enc setTexture:m_luma16[prev_slot] atIndex:1];
  [enc setBytes:&coarse_p length:sizeof(coarse_p) atIndex:0];
  [enc setBuffer:m_coarse_mv offset:0 atIndex:1];
  [enc dispatchThreadgroups:MTLSizeMake(m_coarse_bx, m_coarse_by, 1)
      threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

  // Pass 2: Fine 1/4 refinement (8x8 threads/block = 64 threads, [-4..+3] around coarse prediction)
  FGMatchParams fine_p = {
      m_mv_w, m_mv_h, m_fine_bx, m_fine_by, m_coarse_bx, m_coarse_by, 4u, 0u,
  };
  [enc setComputePipelineState:m_pso_match_fine];
  [enc setTexture:m_luma4[curr_slot] atIndex:0];
  [enc setTexture:m_luma4[prev_slot] atIndex:1];
  [enc setBytes:&fine_p length:sizeof(fine_p) atIndex:0];
  [enc setBuffer:m_coarse_mv offset:0 atIndex:1];
  [enc setBuffer:m_fine_mv offset:0 atIndex:2];
  [enc setBuffer:m_cut_counter offset:0 atIndex:3];
  [enc dispatchThreadgroups:MTLSizeMake(m_fine_bx, m_fine_by, 1)
      threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

  // Pass 3: Bilinear upsample into RG16Float motionTexture + compute per-slot scene-cut flag
  u32 dims[4] = {m_mv_w, m_mv_h, m_fine_bx, m_fine_by};
  [enc setComputePipelineState:m_pso_upsample_mv];
  [enc setBuffer:m_fine_mv offset:0 atIndex:0];
  [enc setBuffer:m_cut_counter offset:0 atIndex:1];
  [enc setBuffer:m_scene_cut_flag[curr_slot] offset:0 atIndex:2];
  [enc setBytes:dims length:sizeof(dims) atIndex:3];
  [enc setTexture:m_motion_tex atIndex:0];
  [enc setTexture:m_luma4[curr_slot] atIndex:1];
  [enc setTexture:m_luma4[prev_slot] atIndex:2];
  [enc dispatchThreadgroups:MTLSizeMake((m_mv_w + 15u) / 16u, (m_mv_h + 15u) / 16u, 1)
      threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
  [enc endEncoding];
}

bool Metal::MetalFXFrameInterpolator::EncodeCopyToDrawable(id<MTLCommandBuffer> cmdbuf,
                                                           id<MTLTexture> primary_tex,
                                                           id<MTLTexture> fallback_tex,
                                                           id<MTLBuffer> cut_flag_buf,
                                                           id<MTLTexture> dst_drawable_tex)
{
  if (!cmdbuf || !primary_tex || !dst_drawable_tex)
    return false;
  @autoreleasepool
  {
    auto rp = MRCTransfer([MTLRenderPassDescriptor new]);
    [rp colorAttachments][0].texture = dst_drawable_tex;
    [rp colorAttachments][0].loadAction = MTLLoadActionDontCare;
    [rp colorAttachments][0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [cmdbuf renderCommandEncoderWithDescriptor:rp];
    if (!enc)
      return false;
    [enc setLabel:@"Dolphin FrameGen Copy"];
    if (fallback_tex && cut_flag_buf)
    {
      [enc setRenderPipelineState:m_pso_copy_cut];
      [enc setFragmentTexture:primary_tex atIndex:0];
      [enc setFragmentTexture:fallback_tex atIndex:1];
      [enc setFragmentBuffer:cut_flag_buf offset:0 atIndex:0];
    }
    else
    {
      [enc setRenderPipelineState:m_pso_copy];
      [enc setFragmentTexture:primary_tex atIndex:0];
    }
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    return true;
  }
}

bool Metal::MetalFXFrameInterpolator::EncodePresentOnDedicatedCmdBuf4(
    id<MTLDevice> device, CAMetalLayer* layer, bool metalfx_upscaled, u64 handoff_signal_value,
    bool* out_interpolated)
{
  (void)device;
  *out_interpolated = false;
#if DOL_HAS_METAL4_SDK
  if (!m_frame_active || !layer || !m_use_metal4 || !m_fg_queue4)
    return false;
  m_frame_active = false;

  const u64 my_gen = m_metrics->followup_gen.fetch_add(1, std::memory_order_acq_rel) + 1;
  if (Metal::IsBackgrounded())
  {
    m_has_prev = true;
    m_reset_next = true;
    m_slot ^= 1u;
    return false;
  }

  EnsureLayerResidency4(layer);

  const u32 curr = m_slot;
  const u32 prev = curr ^ 1u;
  const double now = CACurrentMediaTime();
  const double dt = (m_last_native_time > 0.0) ? (now - m_last_native_time) : 0.0;
  m_last_native_time = now;

  const auto& perf = Core::System::GetInstance().GetPerfMetrics();
  const double native_speed = perf.GetSpeed();
  const double max_speed = perf.GetMaxSpeed();
  const double native_fps = perf.GetFPS();
  const double frame_ms = perf.GetFrameTimeMs();
  const bool native_headroom_ok =
      std::isfinite(native_speed) && (native_speed >= 0.96 && native_speed <= 1.25) &&
      (!std::isfinite(max_speed) || (max_speed <= 0.05) || (max_speed >= 1.25)) &&
      std::isfinite(native_fps) && (native_fps >= 24.0) &&
      std::isfinite(frame_ms) && (frame_ms > 0.05 && frame_ms <= 45.0);
  const bool steady_dt = dt >= 0.012 && dt <= 0.042;
  const bool timing_ready = m_has_prev && steady_dt && native_headroom_ok;
  const bool thermal_ok = !IsThermalOrPowerConstrained();
  const int inflight = m_metrics->inflight.load(std::memory_order_acquire);
  const u64 cur_ema_gen = m_metrics->ema_gen.load(std::memory_order_acquire);
  const bool fresh_ema = (cur_ema_gen != m_last_seen_ema_gen);
  if (fresh_ema)
    m_last_seen_ema_gen = cur_ema_gen;
  const double ema_ms = m_metrics->ema_gpu_ms.load(std::memory_order_relaxed);
  const double max_fg_ms = timing_ready ? std::clamp(dt * 1000.0 * 0.30, 4.0, 6.5) : 5.5;
  const bool gpu_budget_ok = !timing_ready || ema_ms <= 0.0 || ema_ms < max_fg_ms;

  if (!native_headroom_ok)
  {
    if (std::isfinite(native_speed) && native_speed > 0.05)
    {
      ++m_consec_slow_native;
      m_consec_healthy = 0;
      if (m_consec_slow_native >= 4)
        EnterBackoffCooldown(true);
    }
  }
  else if (timing_ready && ((fresh_ema && !gpu_budget_ok) || inflight > 1))
  {
    ++m_consec_overloads;
    m_consec_healthy = 0;
    if (m_consec_overloads >= 3)
      EnterBackoffCooldown(true);
  }
  else if (fresh_ema && gpu_budget_ok)
  {
    m_consec_overloads = 0;
    m_consec_slow_native = 0;
    if (++m_consec_healthy >= 90 && m_backoff_tier > 0)
    {
      --m_backoff_tier;
      m_consec_healthy = 0;
    }
  }

  const bool want_interp = timing_ready && thermal_ok && inflight <= 1 && m_backoff_frames == 0 &&
                           !m_metrics->gpu_failed.load(std::memory_order_acquire);

  auto note_nil_drawable = [&]() {
    if (++m_consec_nil_drawables >= 2)
    {
      EnterBackoffCooldown(true);
      m_has_prev = false;
      m_reset_next = true;
      m_slot ^= 1u;
    }
    else
    {
      m_has_prev = false;
      m_reset_next = true;
      m_slot ^= 1u;
    }
  };

  if (@available(iOS 26.0, macOS 26.0, *))
  {
    @autoreleasepool
    {
      id<MTL4CommandQueue> q4 = static_cast<id<MTL4CommandQueue>>(m_fg_queue4.Get());
      id<MTLSharedEvent> rd_ev = static_cast<id<MTLSharedEvent>>(m_render_done_shared_event4.Get());
      id<MTLSharedEvent> fg_done_ev =
          static_cast<id<MTLSharedEvent>>(m_fg_read_done_shared_event4.Get());
      id<MTLSharedEvent> tl_ev = static_cast<id<MTLSharedEvent>>(m_fg_timeline_event4.Get());

      auto commit_fg_slot4 = [&](int slot_idx, id cb4, bool reads_curr, bool reads_prev,
                                 u64 wait_render_val, id<CAMetalDrawable> drawable,
                                 std::shared_ptr<FGWorkCompletedState> work_state) -> bool {
        [static_cast<id<MTL4CommandBuffer>>(cb4) endCommandBuffer];
        std::lock_guard<std::mutex> lk(m_metrics->layer_mtx);
        if (Metal::IsBackgrounded())
        {
          m_fg_slots4[slot_idx].tick = 0;
          return false;
        }
        Metal4CommitResidencyIfNeeded();
        if (wait_render_val > 0 && rd_ev)
          [q4 waitForEvent:rd_ev value:wait_render_val];
        if (drawable)
          [q4 waitForDrawable:drawable];
        id<MTL4CommandBuffer> cbs[1] = {static_cast<id<MTL4CommandBuffer>>(cb4)};
        if (work_state)
        {
          auto opts = MRCTransfer([MTL4CommitOptions new]);
          AttachFGWorkFeedbackHandler4(opts.Get(), std::move(work_state));
          [q4 commit:cbs count:1 options:opts.Get()];
        }
        else
        {
          [q4 commit:cbs count:1];
        }
        if (drawable)
        {
          [q4 signalDrawable:drawable];
          [drawable present];
        }
        if (fg_done_ev && (reads_curr || reads_prev))
        {
          const u64 done_val = ++m_metrics->fg_read_done_seq;
          [q4 signalEvent:fg_done_ev value:done_val];
          if (reads_curr)
            m_metrics->slot_busy_val[curr] = done_val;
          if (reads_prev)
            m_metrics->slot_busy_val[prev] = done_val;
        }
        const u64 tick = ++m_metrics->fg_timeline_seq4;
        [q4 signalEvent:tl_ev value:tick];
        m_fg_slots4[slot_idx].tick = tick;
        return true;
      };

      if (want_interp)
      {
        id work_cb4 = nil;
        const int work_slot = AcquireFGSlot4(&work_cb4, @"Dolphin FG M4 Work");
        if (work_slot >= 0 && work_cb4)
        {
          const bool reads_prev_history = !m_luma_valid[prev];
          EncodeLumaAndMotion4(work_cb4, work_slot, curr, prev, reads_prev_history, true);

          id<MTL4FXFrameInterpolator> fi4 =
              static_cast<id<MTL4FXFrameInterpolator>>(m_interpolator.Get());
          const bool reset =
              m_reset_next || m_metrics->last_cut.exchange(false, std::memory_order_acq_rel);
          [fi4 setColorTexture:m_half_color[curr]];
          [fi4 setPrevColorTexture:m_half_color[prev]];
          [fi4 setDepthTexture:m_depth_tex];
          [fi4 setMotionTexture:m_motion_tex];
          [fi4 setOutputTexture:m_mid_tex];
          [fi4 setMotionVectorScaleX:1.0f];
          [fi4 setMotionVectorScaleY:1.0f];
          [fi4 setDeltaTime:static_cast<float>(dt)];
          [fi4 setNearPlane:0.1f];
          [fi4 setFarPlane:1000.0f];
          [fi4 setFieldOfView:60.0f];
          [fi4 setAspectRatio:static_cast<float>(m_interp_w) / static_cast<float>(m_interp_h)];
          [fi4 setJitterOffsetX:0.0f];
          [fi4 setJitterOffsetY:0.0f];
          [fi4 setDepthReversed:NO];
          [fi4 setShouldResetHistory:reset];
          [fi4 encodeToCommandBuffer:static_cast<id<MTL4CommandBuffer>>(work_cb4)];
          [fi4 setColorTexture:nil];
          [fi4 setPrevColorTexture:nil];
          [fi4 setDepthTexture:nil];
          [fi4 setMotionTexture:nil];
          [fi4 setOutputTexture:nil];

          auto ccap = std::make_shared<FGWorkCompletedState>();
          ccap->metrics = m_metrics;
          ccap->cut_buf = m_scene_cut_flag[curr];
          ccap->measure_ema = !reset;

          if (!commit_fg_slot4(work_slot, work_cb4, true, reads_prev_history,
                               handoff_signal_value, nil, std::move(ccap)))
          {
            m_has_prev = true;
            m_reset_next = true;
            m_slot ^= 1u;
            return false;
          }

          MRCOwned<id<CAMetalDrawable>> mid_drawable;
          {
            std::lock_guard<std::mutex> dlk(m_metrics->drawable_mtx);
            mid_drawable = NextDrawable(layer);
          }
          if (!mid_drawable)
          {
            note_nil_drawable();
            return false;
          }
          m_consec_nil_drawables = 0;

          id pres_cb4 = nil;
          const int pres_slot = AcquireFGSlot4(&pres_cb4, @"Dolphin FG M4 Present Mid");
          if (pres_slot >= 0 && pres_cb4)
          {
            EncodeCopyToDrawable4(pres_cb4, m_fg_fs_tbl4.Get(), m_mid_tex, m_history[curr],
                                  m_scene_cut_flag[curr], [mid_drawable texture]);
            if (commit_fg_slot4(pres_slot, pres_cb4, true, false, 0, mid_drawable.Get(), nullptr))
            {
              if (m_present_queue)
              {
                struct FollowupCapture4
                {
                  std::shared_ptr<SharedMetrics> metrics;
                  MRCOwned<id<MTLTexture>> snap_tex;
                  MRCOwned<id<MTLRenderPipelineState>> copy_pso;
                  MRCOwned<id> fg_queue4;
                  MRCOwned<id> fg_alloc4;
                  MRCOwned<id> fg_cb4;
                  MRCOwned<id> fg_fs_tbl4;
                  MRCOwned<id> fg_read_done_ev4;
                  MRCOwned<id> fg_timeline_ev4;
                  MRCOwned<CAMetalLayer*> target_layer;
                  u64 gen = 0;
                  u32 slot = 0;
                  bool metalfx_upscaled = false;
                };
                auto fcap = std::make_shared<FollowupCapture4>();
                fcap->metrics = m_metrics;
                fcap->snap_tex = m_history[curr];
                fcap->copy_pso = m_pso_copy;
                fcap->fg_queue4 = m_fg_queue4;
                fcap->fg_alloc4 = m_fg_followup_alloc4;
                fcap->fg_cb4 = m_fg_followup_cb4;
                fcap->fg_fs_tbl4 = m_fg_followup_fs_tbl4;
                fcap->fg_read_done_ev4 = m_fg_read_done_shared_event4;
                fcap->fg_timeline_ev4 = m_fg_timeline_event4;
                fcap->target_layer = MRCRetain(layer);
                fcap->gen = my_gen;
                fcap->slot = curr;
                fcap->metalfx_upscaled = metalfx_upscaled;

                const double half_dt = std::clamp(dt * 0.45, 0.004, 0.016);
                const dispatch_time_t when =
                    dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(half_dt * 1e9));
                dispatch_after(when, m_present_queue, ^{
                  if (Metal::IsBackgrounded() ||
                      fcap->metrics->shutdown.load(std::memory_order_acquire) ||
                      fcap->metrics->followup_gen.load(std::memory_order_acquire) != fcap->gen)
                  {
                    return;
                  }
                  if (@available(iOS 26.0, macOS 26.0, *))
                  {
                    @autoreleasepool
                    {
                      MRCOwned<id<CAMetalDrawable>> native_drawable;
                      {
                        std::unique_lock<std::mutex> dlk(fcap->metrics->drawable_mtx,
                                                         std::try_to_lock);
                        if (!dlk.owns_lock())
                          return;
                        if (Metal::IsBackgrounded() ||
                            fcap->metrics->shutdown.load(std::memory_order_acquire) ||
                            fcap->metrics->followup_gen.load(std::memory_order_acquire) !=
                                fcap->gen)
                        {
                          return;
                        }
                        native_drawable = NextDrawable(fcap->target_layer.Get());
                      }
                      if (!native_drawable)
                        return;

                      bool committed = false;
                      {
                        std::lock_guard<std::mutex> lk(fcap->metrics->layer_mtx);
                        id<MTLSharedEvent> tev =
                            static_cast<id<MTLSharedEvent>>(fcap->fg_timeline_ev4.Get());
                        const bool prev_done =
                            fcap->metrics->fg_followup_tick4 == 0 ||
                            (tev && [tev signaledValue] >= fcap->metrics->fg_followup_tick4);
                        if (prev_done && !Metal::IsBackgrounded() &&
                            !fcap->metrics->shutdown.load(std::memory_order_acquire) &&
                            fcap->metrics->followup_gen.load(std::memory_order_acquire) ==
                                fcap->gen)
                        {
                          id<MTL4CommandAllocator> alloc =
                              static_cast<id<MTL4CommandAllocator>>(fcap->fg_alloc4.Get());
                          id<MTL4CommandBuffer> cb =
                              static_cast<id<MTL4CommandBuffer>>(fcap->fg_cb4.Get());
                          id<MTL4CommandQueue> fq =
                              static_cast<id<MTL4CommandQueue>>(fcap->fg_queue4.Get());
                          id<MTL4ArgumentTable> tbl =
                              static_cast<id<MTL4ArgumentTable>>(fcap->fg_fs_tbl4.Get());
                          if (alloc && cb && fq && tbl)
                          {
                            [alloc reset];
                            [cb beginCommandBufferWithAllocator:alloc];
                            [cb setLabel:@"Dolphin FG M4 Native Follow-Up"];
                            auto rp4 = MRCTransfer([MTL4RenderPassDescriptor new]);
                            rp4.Get().colorAttachments[0].texture = [native_drawable texture];
                            rp4.Get().colorAttachments[0].loadAction = MTLLoadActionDontCare;
                            rp4.Get().colorAttachments[0].storeAction = MTLStoreActionStore;
                            id<MTL4RenderCommandEncoder> enc =
                                [cb renderCommandEncoderWithDescriptor:rp4.Get()];
                            if (enc)
                            {
                              [enc setLabel:@"Dolphin FG M4 Copy"];
                              [enc barrierAfterQueueStages:MTLStageAll
                                              beforeStages:(MTLStageVertex | MTLStageFragment)
                                         visibilityOptions:MTL4VisibilityOptionDevice];
                              [enc setRenderPipelineState:fcap->copy_pso];
                              [enc setArgumentTable:tbl atStages:MTLRenderStageFragment];
                              [tbl setTexture:[fcap->snap_tex gpuResourceID] atIndex:0];
                              [enc drawPrimitives:MTLPrimitiveTypeTriangle
                                      vertexStart:0
                                      vertexCount:3];
                              [enc endEncoding];
                              [cb endCommandBuffer];
                              Metal4CommitResidencyIfNeeded();
                              [fq waitForDrawable:native_drawable.Get()];
                              id<MTL4CommandBuffer> cbs[1] = {cb};
                              [fq commit:cbs count:1];
                              [fq signalDrawable:native_drawable.Get()];
                              [native_drawable present];
                              if (fcap->fg_read_done_ev4)
                              {
                                const u64 done_val = ++fcap->metrics->fg_read_done_seq;
                                [fq signalEvent:static_cast<id<MTLSharedEvent>>(
                                                    fcap->fg_read_done_ev4.Get())
                                          value:done_val];
                                fcap->metrics->slot_busy_val[fcap->slot] = done_val;
                              }
                              const u64 tick = ++fcap->metrics->fg_timeline_seq4;
                              if (tev)
                                [fq signalEvent:tev value:tick];
                              fcap->metrics->fg_followup_tick4 = tick;
                              committed = true;
                            }
                            else
                            {
                              [cb endCommandBuffer];
                            }
                          }
                        }
                      }
                      if (committed)
                      {
                        neostation_dolphin_record_present_metrics(false, fcap->metalfx_upscaled,
                                                                  true);
                      }
                    }
                  }
                });
              }

              m_reset_next = false;
              m_has_prev = true;
              m_slot ^= 1u;
              *out_interpolated = true;
              return true;
            }
          }

          m_reset_next = true;
          m_has_prev = true;
          m_slot ^= 1u;
          return false;
        }
      }

      // Metal 4 fallback path: present native frame directly on m_fg_queue4.
      MRCOwned<id<CAMetalDrawable>> native_drawable;
      {
        std::lock_guard<std::mutex> dlk(m_metrics->drawable_mtx);
        native_drawable = NextDrawable(layer);
      }
      if (!native_drawable)
      {
        note_nil_drawable();
        return false;
      }
      m_consec_nil_drawables = 0;

      id fg_cb4 = nil;
      const int fg_slot = AcquireFGSlot4(&fg_cb4, @"Dolphin FG M4 Present");
      if (fg_slot < 0 || !fg_cb4)
      {
        m_has_prev = true;
        m_reset_next = true;
        m_slot ^= 1u;
        return false;
      }

      if (thermal_ok && m_backoff_frames == 0 && m_consec_overloads == 0 &&
          m_consec_slow_native == 0 && native_headroom_ok && steady_dt)
      {
        EncodeLumaAndMotion4(fg_cb4, fg_slot, curr, prev, false, false);
      }
      else
      {
        m_luma_valid[curr] = false;
      }

      EncodeCopyToDrawable4(fg_cb4, m_fg_fs_tbl4.Get(), m_history[curr], nil, nil,
                            [native_drawable texture]);
      const bool committed = commit_fg_slot4(fg_slot, fg_cb4, true, false, handoff_signal_value,
                                             native_drawable.Get(), nullptr);

      m_has_prev = true;
      m_reset_next = true;
      m_slot ^= 1u;
      return committed;
    }
  }
#else
  (void)layer;
  (void)metalfx_upscaled;
  (void)handoff_signal_value;
#endif
  return false;
}

bool Metal::MetalFXFrameInterpolator::EncodePresentOnDedicatedCmdBuf(
    id<MTLDevice> device, CAMetalLayer* layer, bool use_present_drawable, bool metalfx_upscaled,
    u64 handoff_signal_value, bool* out_interpolated)
{
  if (m_use_metal4)
  {
    return EncodePresentOnDedicatedCmdBuf4(device, layer, metalfx_upscaled, handoff_signal_value,
                                           out_interpolated);
  }
  *out_interpolated = false;

  if (!m_frame_active || !layer || !m_fg_queue)
    return false;
  m_frame_active = false;

  // Cancel any un-committed follow-up from the previous frame before proceeding so it can
  // never race with or present after the current frame.
  const u64 my_gen = m_metrics->followup_gen.fetch_add(1, std::memory_order_acq_rel) + 1;

  if (Metal::IsBackgrounded())
  {
    m_has_prev = true;
    m_reset_next = true;
    m_slot ^= 1u;
    return false;
  }

  const u32 curr = m_slot;
  const u32 prev = curr ^ 1u;
  const double now = CACurrentMediaTime();
  const double dt = (m_last_native_time > 0.0) ? (now - m_last_native_time) : 0.0;
  m_last_native_time = now;

  const auto& perf = Core::System::GetInstance().GetPerfMetrics();
  const double native_speed = perf.GetSpeed();
  const double max_speed = perf.GetMaxSpeed();
  const double native_fps = perf.GetFPS();
  const double frame_ms = perf.GetFrameTimeMs();
  const bool native_headroom_ok =
      std::isfinite(native_speed) && (native_speed >= 0.96 && native_speed <= 1.25) &&
      (!std::isfinite(max_speed) || (max_speed <= 0.05) || (max_speed >= 1.25)) &&
      std::isfinite(native_fps) && (native_fps >= 24.0) &&
      std::isfinite(frame_ms) && (frame_ms > 0.05 && frame_ms <= 45.0);
  const bool steady_dt = dt >= 0.012 && dt <= 0.042;
  const bool timing_ready = m_has_prev && steady_dt && native_headroom_ok;
  const bool thermal_ok = !IsThermalOrPowerConstrained();
  const int inflight = m_metrics->inflight.load(std::memory_order_acquire);
  const u64 cur_ema_gen = m_metrics->ema_gen.load(std::memory_order_acquire);
  const bool fresh_ema = (cur_ema_gen != m_last_seen_ema_gen);
  if (fresh_ema)
    m_last_seen_ema_gen = cur_ema_gen;
  const double ema_ms = m_metrics->ema_gpu_ms.load(std::memory_order_relaxed);
  // fg_work_cb is 100% offscreen on m_fg_queue (no drawable or presentDrawable attached), so
  // GPUEndTime - GPUStartTime measures pure FrameGen compute + MetalFX GPU work. Keep the
  // budget tight (<= 30% of native frame interval, clamped [4.0, 6.5] ms) so FrameGen never
  // pushes native 60 FPS emulation past 16.67 ms.
  const double max_fg_ms = timing_ready ? std::clamp(dt * 1000.0 * 0.30, 4.0, 6.5) : 5.5;
  const bool gpu_budget_ok = !timing_ready || ema_ms <= 0.0 || ema_ms < max_fg_ms;

  if (!native_headroom_ok)
  {
    if (std::isfinite(native_speed) && native_speed > 0.05)
    {
      ++m_consec_slow_native;
      m_consec_healthy = 0;
      if (m_consec_slow_native >= 4)
        EnterBackoffCooldown(true);
    }
  }
  else if (timing_ready && ((fresh_ema && !gpu_budget_ok) || inflight > 1))
  {
    ++m_consec_overloads;
    m_consec_healthy = 0;
    if (m_consec_overloads >= 3)
      EnterBackoffCooldown(true);
  }
  else if (fresh_ema && gpu_budget_ok)
  {
    m_consec_overloads = 0;
    m_consec_slow_native = 0;
    if (++m_consec_healthy >= 90 && m_backoff_tier > 0)
    {
      --m_backoff_tier;
      m_consec_healthy = 0;
    }
  }

  const bool want_interp = timing_ready && thermal_ok && inflight <= 1 && m_backoff_frames == 0 &&
                           !m_metrics->gpu_failed.load(std::memory_order_acquire);

  // Helper: atomically attach optional completion handler, presentDrawable/scheduled handler,
  // and m_fg_read_done_event signal right before [cb commit] under layer_mtx -> submit_mtx.
  // Guarantees no handler or CAMetalDrawable is EVER attached to an uncommitted MTLCommandBuffer.
  auto commit_fg_cb = [&](id<MTLCommandBuffer> cb, bool reads_curr, bool reads_prev,
                          id<MTLDrawable> drawable = nil,
                          const std::function<void(id<MTLCommandBuffer>)>& extra_before_commit = {}) -> bool {
    std::lock_guard<std::mutex> lk(m_metrics->layer_mtx);
    if (Metal::IsBackgrounded())
      return false;
    u64 done_val = 0;
    const bool committed = Metal::CommitCommandBufferWithActions(
        cb, true, drawable, use_present_drawable, [&](id<MTLCommandBuffer> c) {
          if (extra_before_commit)
            extra_before_commit(c);
          if (m_fg_read_done_event && (reads_curr || reads_prev))
          {
            done_val = ++m_metrics->fg_read_done_seq;
            [c encodeSignalEvent:m_fg_read_done_event value:done_val];
          }
        });
    if (!committed)
      return false;
    if (done_val > 0)
    {
      if (reads_curr)
        m_metrics->slot_busy_val[curr] = done_val;
      if (reads_prev)
        m_metrics->slot_busy_val[prev] = done_val;
    }
    return true;
  };

  auto note_nil_drawable = [&]() {
    if (++m_consec_nil_drawables >= 2)
    {
      EnterBackoffCooldown(true);
      m_has_prev = false;
      m_reset_next = true;
      m_slot ^= 1u;
    }
    else
    {
      m_has_prev = false;
      m_reset_next = true;
      m_slot ^= 1u;
    }
  };

  @autoreleasepool
  {
    if (@available(iOS 26.0, macOS 26.0, *))
    {
      if (want_interp)
      {
        // Command buffer 1 (m_fg_queue): 100% offscreen compute + MetalFX interpolation.
        // Waits on m_render_done_event so Dolphin's PostProcessing blit finishes first while
        // allowing Dolphin's next frame's 4x EFB/XFB work on g_queue to overlap concurrently.
        id<MTLCommandBuffer> fg_work_cb = [m_fg_queue commandBuffer];
        if (fg_work_cb)
        {
          [fg_work_cb setLabel:@"Dolphin FrameGen Work"];
          if (handoff_signal_value > 0 && m_render_done_event)
            [fg_work_cb encodeWaitForEvent:m_render_done_event value:handoff_signal_value];
          const bool reads_prev_history = !m_luma_valid[prev];
          if (reads_prev_history)
            EncodeLumaPyramid(fg_work_cb, prev);
          EncodeLumaPyramid(fg_work_cb, curr);
          EncodeMotionSearch(fg_work_cb, curr, prev);

          DOL_FI_PROTO fi = static_cast<DOL_FI_PROTO>(m_interpolator.Get());
          const bool reset =
              m_reset_next || m_metrics->last_cut.exchange(false, std::memory_order_acq_rel);
          [fi setColorTexture:m_half_color[curr]];
          [fi setPrevColorTexture:m_half_color[prev]];
          [fi setDepthTexture:m_depth_tex];
          [fi setMotionTexture:m_motion_tex];
          [fi setOutputTexture:m_mid_tex];
          [fi setMotionVectorScaleX:1.0f];
          [fi setMotionVectorScaleY:1.0f];
          [fi setDeltaTime:static_cast<float>(dt)];
          [fi setNearPlane:0.1f];
          [fi setFarPlane:1000.0f];
          [fi setFieldOfView:60.0f];
          [fi setAspectRatio:static_cast<float>(m_interp_w) / static_cast<float>(m_interp_h)];
          [fi setJitterOffsetX:0.0f];
          [fi setJitterOffsetY:0.0f];
          [fi setDepthReversed:NO];
          [fi setShouldResetHistory:reset];
          [fi encodeToCommandBuffer:fg_work_cb];
          [fi setColorTexture:nil];
          [fi setPrevColorTexture:nil];
          [fi setDepthTexture:nil];
          [fi setMotionTexture:nil];
          [fi setOutputTexture:nil];

          auto ccap = std::make_shared<FGWorkCompletedState>();
          ccap->metrics = m_metrics;
          ccap->cut_buf = m_scene_cut_flag[curr];
          ccap->measure_ema = !reset;

          if (!commit_fg_cb(fg_work_cb, true, reads_prev_history, nil,
                            [ccap](id<MTLCommandBuffer> c) {
                              AttachFGWorkCompletedHandler(c, ccap);
                            }))
          {
            m_has_prev = true;
            m_reset_next = true;
            m_slot ^= 1u;
            return false;
          }

          // Command buffer 2 (m_fg_queue): copy midpoint frame to drawable + present.
          // Serialized against m_present_queue via drawable_mtx (strictly outside layer_mtx).
          MRCOwned<id<CAMetalDrawable>> mid_drawable;
          {
            std::lock_guard<std::mutex> dlk(m_metrics->drawable_mtx);
            mid_drawable = NextDrawable(layer);
          }
          if (!mid_drawable)
          {
            note_nil_drawable();
            return false;
          }
          m_consec_nil_drawables = 0;
          id<MTLCommandBuffer> fg_present_cb = [m_fg_queue commandBuffer];
          if (fg_present_cb)
          {
            [fg_present_cb setLabel:@"Dolphin FrameGen Present Mid"];
            EncodeCopyToDrawable(fg_present_cb, m_mid_tex, m_history[curr], m_scene_cut_flag[curr],
                                 [mid_drawable texture]);
            if (commit_fg_cb(fg_present_cb, true, false, mid_drawable.Get()))
            {
              // Schedule the full-res native follow-up immediately from submission time.
              if (m_present_queue)
              {
                struct FollowupCapture
                {
                  std::shared_ptr<SharedMetrics> metrics;
                  MRCOwned<id<MTLTexture>> snap_tex;
                  MRCOwned<id<MTLRenderPipelineState>> copy_pso;
                  MRCOwned<id<MTLCommandQueue>> cmd_queue;
                  MRCOwned<id<MTLEvent>> read_done_event;
                  MRCOwned<CAMetalLayer*> target_layer;
                  u64 gen = 0;
                  u32 slot = 0;
                  bool use_present_drawable = false;
                  bool metalfx_upscaled = false;
                };
                auto fcap = std::make_shared<FollowupCapture>();
                fcap->metrics = m_metrics;
                fcap->snap_tex = m_history[curr];
                fcap->copy_pso = m_pso_copy;
                fcap->cmd_queue = m_fg_queue;
                fcap->read_done_event = m_fg_read_done_event;
                fcap->target_layer = MRCRetain(layer);
                fcap->gen = my_gen;
                fcap->slot = curr;
                fcap->use_present_drawable = use_present_drawable;
                fcap->metalfx_upscaled = metalfx_upscaled;

                const double half_dt = std::clamp(dt * 0.45, 0.004, 0.016);
                const dispatch_time_t when =
                    dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(half_dt * 1e9));
                dispatch_after(when, m_present_queue, ^{
                  if (Metal::IsBackgrounded() ||
                      fcap->metrics->shutdown.load(std::memory_order_acquire) ||
                      fcap->metrics->followup_gen.load(std::memory_order_acquire) != fcap->gen)
                  {
                    return;
                  }
                  @autoreleasepool
                  {
                    // Acquire drawable strictly serialized against the video thread using
                    // try_to_lock: if the next frame is already presenting, skip immediately.
                    MRCOwned<id<CAMetalDrawable>> native_drawable;
                    {
                      std::unique_lock<std::mutex> dlk(fcap->metrics->drawable_mtx, std::try_to_lock);
                      if (!dlk.owns_lock())
                        return;
                      if (Metal::IsBackgrounded() ||
                          fcap->metrics->shutdown.load(std::memory_order_acquire) ||
                          fcap->metrics->followup_gen.load(std::memory_order_acquire) != fcap->gen)
                      {
                        return;
                      }
                      native_drawable = NextDrawable(fcap->target_layer.Get());
                    }
                    if (!native_drawable)
                      return;

                    // Lock layer_mtx BEFORE creating the command buffer or attaching
                    // presentDrawable:/addScheduledHandler: so a cancelled follow-up NEVER
                    // creates an uncommitted command buffer with a retained CAMetalDrawable.
                    bool committed = false;
                    {
                      std::lock_guard<std::mutex> lk(fcap->metrics->layer_mtx);
                      if (!Metal::IsBackgrounded() &&
                          !fcap->metrics->shutdown.load(std::memory_order_acquire) &&
                          fcap->metrics->followup_gen.load(std::memory_order_acquire) == fcap->gen)
                      {
                        id<MTLCommandBuffer> cb = [fcap->cmd_queue commandBuffer];
                        if (cb)
                        {
                          [cb setLabel:@"Dolphin FrameGen Native Follow-Up"];
                          auto rp = MRCTransfer([MTLRenderPassDescriptor new]);
                          [rp colorAttachments][0].texture = [native_drawable texture];
                          [rp colorAttachments][0].loadAction = MTLLoadActionDontCare;
                          [rp colorAttachments][0].storeAction = MTLStoreActionStore;
                          id<MTLRenderCommandEncoder> enc =
                              [cb renderCommandEncoderWithDescriptor:rp];
                          if (enc)
                          {
                            [enc setLabel:@"Dolphin FrameGen Copy"];
                            [enc setRenderPipelineState:fcap->copy_pso];
                            [enc setFragmentTexture:fcap->snap_tex atIndex:0];
                            [enc drawPrimitives:MTLPrimitiveTypeTriangle
                                    vertexStart:0
                                    vertexCount:3];
                            [enc endEncoding];
                            u64 done_val = 0;
                            committed = Metal::CommitCommandBufferWithActions(
                                cb, true, native_drawable.Get(), fcap->use_present_drawable,
                                [&](id<MTLCommandBuffer> c) {
                                  if (fcap->read_done_event)
                                  {
                                    done_val = ++fcap->metrics->fg_read_done_seq;
                                    [c encodeSignalEvent:fcap->read_done_event value:done_val];
                                  }
                                });
                            if (committed && done_val > 0)
                              fcap->metrics->slot_busy_val[fcap->slot] = done_val;
                          }
                        }
                      }
                    }
                    if (committed)
                    {
                      neostation_dolphin_record_present_metrics(false, fcap->metalfx_upscaled, true);
                    }
                  }
                });
              }

              m_reset_next = false;
              m_has_prev = true;
              m_slot ^= 1u;
              *out_interpolated = true;
              return true;
            }
          }

          m_reset_next = true;
          m_has_prev = true;
          m_slot ^= 1u;
          return false;
        }
      }
    }

    // Fallback path: present native frame directly on m_fg_queue without stalling emulation.
    MRCOwned<id<CAMetalDrawable>> native_drawable;
    {
      std::lock_guard<std::mutex> dlk(m_metrics->drawable_mtx);
      native_drawable = NextDrawable(layer);
    }
    if (!native_drawable)
    {
      note_nil_drawable();
      return false;
    }
    m_consec_nil_drawables = 0;

    id<MTLCommandBuffer> fg_cb = [m_fg_queue commandBuffer];
    if (!fg_cb)
    {
      m_has_prev = true;
      m_reset_next = true;
      m_slot ^= 1u;
      return false;
    }

    [fg_cb setLabel:@"Dolphin FrameGen Present"];
    if (handoff_signal_value > 0 && m_render_done_event)
      [fg_cb encodeWaitForEvent:m_render_done_event value:handoff_signal_value];

    // Only pre-build the luma pyramid on healthy warmup frames; skip it during overloads,
    // native slowdowns, or unsteady frame intervals to avoid wasting ~20 MB/frame DRAM traffic.
    if (thermal_ok && m_backoff_frames == 0 && m_consec_overloads == 0 &&
        m_consec_slow_native == 0 && native_headroom_ok && steady_dt)
    {
      EncodeLumaPyramid(fg_cb, curr);
    }
    else
    {
      m_luma_valid[curr] = false;
    }

    EncodeCopyToDrawable(fg_cb, m_history[curr], nil, nil, [native_drawable texture]);
    const bool committed = commit_fg_cb(fg_cb, true, false, native_drawable.Get());

    m_has_prev = true;
    m_reset_next = true;
    m_slot ^= 1u;
    return committed;
  }
}

#endif  // NEOSTATION_METAL_MODERN_IMPLEMENTATION
