// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CABase.h>
#import <QuartzCore/CAMetalLayer.h>

#if __has_include(<MetalFX/MetalFX.h>)
#import <MetalFX/MetalFX.h>
#define AZAHAR_HAS_METALFX_SDK 1
#else
#define AZAHAR_HAS_METALFX_SDK 0
#endif

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>

#include "common/logging/log.h"
#include "video_core/renderer_metal/mtl_common.h"
#include "video_core/renderer_metal/mtl_frame_interpolator.h"
#include "video_core/renderer_metal/mtl_instance.h"
#include "video_core/renderer_metal/mtl_live_debug.h"
#include "video_core/renderer_metal/mtl_scheduler.h"

namespace Metal {

namespace {

struct AzaharFGMatchParams {
    u32 cur_w, cur_h;
    u32 bx, by;
    u32 pred_bx, pred_by;
    u32 pred_stride;
    u32 pad0;
};

static bool IsThermalOrPowerConstrained() {
    NSProcessInfo* info = [NSProcessInfo processInfo];
    if ([info isLowPowerModeEnabled]) {
        return true;
    }
    return [info thermalState] >= NSProcessInfoThermalStateSerious;
}

static id<MTLTexture> MakePrivateTex(const Instance& instance,
                                     MTLPixelFormat fmt,
                                     u32 w,
                                     u32 h,
                                     MTLTextureUsage usage,
                                     NSString* label) {
    id<MTLDevice> dev = instance.GetDevice();
    if (!dev) return nil;
    MTLTextureDescriptor* td =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                           width:std::max(1u, w)
                                                          height:std::max(1u, h)
                                                       mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = usage;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    if (tex) {
        if (label) tex.label = label;
        instance.RegisterAllocation(tex);
    }
    return tex;
}

} // namespace

PresentEnhancer::PresentEnhancer(Instance& instance_) : instance{instance_} {}

PresentEnhancer::~PresentEnhancer() {
    @autoreleasepool {
        bool need_commit = false;
        for (int i = 0; i < 3; ++i) {
            mfx_spatial[i] = nil;
            mfx_spatial_fence[i] = nil;
            mfx_in_tex[i] = nil;
            id obj = mfx_out_tex[i];
            ReleaseObjWithResidency(obj, need_commit);
            mfx_out_tex[i] = nil;
        }
        fg_interpolator = nil;
        fg_fence = nil;
        auto rel_tex = [&](id<MTLTexture> __strong& t) {
            id obj = t;
            ReleaseObjWithResidency(obj, need_commit);
            t = nil;
        };
        auto rel_buf = [&](id<MTLBuffer> __strong& b) {
            id obj = b;
            ReleaseObjWithResidency(obj, need_commit);
            b = nil;
        };
        rel_tex(fg_composed_tex);
        for (int i = 0; i < 2; ++i) {
            rel_tex(fg_half_color[i]);
            rel_tex(fg_luma4[i]);
            rel_tex(fg_luma16[i]);
        }
        rel_tex(fg_mid_tex);
        rel_tex(fg_depth_tex);
        rel_tex(fg_motion_tex);
        rel_buf(fg_coarse_mv);
        rel_buf(fg_fine_mv);
        rel_buf(fg_cut_counter);
        rel_buf(fg_scene_cut_flag);
        if (need_commit) {
            instance.CommitResidencyIfNeeded();
        }
    }
}

void PresentEnhancer::ReleaseObjWithResidency(id __strong& obj, bool& need_commit) {
    if (obj) {
        instance.UnregisterAllocation(obj);
        need_commit = true;
        obj = nil;
    }
}

void PresentEnhancer::SetFrameInterpolation(u32 mode, u32 target_hz, u32 max_hz) noexcept {
    const u32 clamped_mode = (mode != 0u) ? 1u : 0u;
    const u32 clamped_target = (target_hz >= 100u) ? 120u : 60u;
    const u32 clamped_max = std::max<u32>(60u, max_hz);
    if (fi_mode != clamped_mode || fi_target_hz != clamped_target) {
        fg_reset_next = true;
        fg_has_prev = false;
        fg_last_native_time_s = 0.0;
        last_unique_fi_active = false;
    }
    fi_mode = clamped_mode;
    fi_target_hz = clamped_target;
    max_display_hz = clamped_max;
}

void PresentEnhancer::OnPause() noexcept {
    fg_reset_next = true;
    fg_has_prev = false;
    fg_last_native_time_s = 0.0;
}

void PresentEnhancer::OnSurfaceChanged() noexcept {
    fg_reset_next = true;
    fg_has_prev = false;
    fg_last_native_time_s = 0.0;
}

void PresentEnhancer::HandleMemoryWarning(Scheduler& scheduler) {
    ReleaseFiResources(scheduler);
    ReleaseAllSpatial(scheduler);
}

void PresentEnhancer::Shutdown(Scheduler& scheduler) {
    ReleaseFiResources(scheduler);
    ReleaseAllSpatial(scheduler);
}

void PresentEnhancer::NoteSkippedDuplicate(u32 dups_since_unique) noexcept {
    if (fi_mode == 0u || dups_since_unique >= 10u) {
        last_unique_fi_active = false;
        instance.Metrics().fi_active.store(false, std::memory_order_relaxed);
    }
}

void PresentEnhancer::UpdateStatus(LiveDebugLogger& live_debug, const char* new_status) {
    if (!new_status) return;
    if (std::strncmp(last_status, new_status, sizeof(last_status)) != 0) {
        std::snprintf(last_status, sizeof(last_status), "%s", new_status);
        live_debug.LogEvent("rb-metal-fi", std::string("status=") + last_status);
    }
}

// ============================================================================
// MetalFX Spatial Upscaling
// ============================================================================

void PresentEnhancer::ReleaseSpatialSlot(Scheduler& scheduler, int slot) {
    if (slot < 0 || slot >= 3) return;
    if (!mfx_out_tex[slot] && !mfx_spatial[slot]) return;
    scheduler.Finish();
    @autoreleasepool {
        mfx_spatial[slot] = nil;
        mfx_spatial_fence[slot] = nil;
        mfx_in_tex[slot] = nil;
        if (mfx_out_tex[slot]) {
            instance.UnregisterAllocation(mfx_out_tex[slot]);
            mfx_out_tex[slot] = nil;
            instance.CommitResidencyIfNeeded();
        }
    }
    mfx_in_w[slot] = mfx_in_h[slot] = mfx_out_w[slot] = mfx_out_h[slot] = 0;
    mfx_fmt[slot] = 0;
    mfx_is_m4[slot] = false;
}

void PresentEnhancer::ReleaseAllSpatial(Scheduler& scheduler) {
    bool any = false;
    for (int i = 0; i < 3; ++i) {
        if (mfx_out_tex[i] || mfx_spatial[i]) any = true;
    }
    if (!any) {
        instance.Metrics().metalfx_spatial_active.store(false, std::memory_order_relaxed);
        return;
    }
    scheduler.Finish();
    @autoreleasepool {
        bool need_commit = false;
        for (int i = 0; i < 3; ++i) {
            mfx_spatial[i] = nil;
            mfx_spatial_fence[i] = nil;
            mfx_in_tex[i] = nil;
            if (mfx_out_tex[i]) {
                instance.UnregisterAllocation(mfx_out_tex[i]);
                mfx_out_tex[i] = nil;
                need_commit = true;
            }
            mfx_in_w[i] = mfx_in_h[i] = mfx_out_w[i] = mfx_out_h[i] = 0;
            mfx_fmt[i] = 0;
            mfx_is_m4[i] = false;
        }
        if (need_commit) {
            instance.CommitResidencyIfNeeded();
        }
    }
    instance.Metrics().metalfx_spatial_active.store(false, std::memory_order_relaxed);
}

id<MTLTexture> PresentEnhancer::PrepareSpatialSlot(Scheduler& scheduler,
                                                   int slot,
                                                   id<MTLTexture> in_tex,
                                                   u32 dst_w,
                                                   u32 dst_h,
                                                   bool& out_active) {
    out_active = false;
    if (slot < 0 || slot >= 3) return in_tex;
    if (!metalfx_spatial_enabled || !instance.SupportsMetalFXSpatial() || !in_tex) {
        ReleaseSpatialSlot(scheduler, slot);
        return in_tex;
    }

    const MTLPixelFormat fmt = in_tex.pixelFormat;
    if (fmt != MTLPixelFormatRGBA8Unorm && fmt != MTLPixelFormatBGRA8Unorm) {
        ReleaseSpatialSlot(scheduler, slot);
        return in_tex;
    }

    const u32 in_w = static_cast<u32>(in_tex.width);
    const u32 in_h = static_cast<u32>(in_tex.height);
    if (in_w < 32u || in_h < 32u || dst_w <= in_w || dst_h <= in_h) {
        // At 10x IR (or matching/downscaled output), skip MetalFX Spatial with zero allocs.
        ReleaseSpatialSlot(scheduler, slot);
        return in_tex;
    }

    const u32 out_w = std::min<u32>(std::min<u32>(dst_w, in_w * 4u), 3840u);
    const u32 out_h = std::min<u32>(std::min<u32>(dst_h, in_h * 4u), 3840u);
    if (out_w <= in_w || out_h <= in_h) {
        ReleaseSpatialSlot(scheduler, slot);
        return in_tex;
    }

    const bool want_m4 = instance.IsMetal4Active();
    if (mfx_spatial[slot] && mfx_out_tex[slot] &&
        mfx_in_w[slot] == in_w && mfx_in_h[slot] == in_h &&
        mfx_out_w[slot] == out_w && mfx_out_h[slot] == out_h &&
        mfx_fmt[slot] == static_cast<u64>(fmt) &&
        mfx_is_m4[slot] == want_m4) {
        mfx_in_tex[slot] = in_tex;
        out_active = true;
        return mfx_out_tex[slot];
    }

    ReleaseSpatialSlot(scheduler, slot);
    Instance::EnsureMetalFXLoaded();

#if AZAHAR_HAS_METALFX_SDK
    @autoreleasepool {
        id<MTLDevice> dev = instance.GetDevice();
        Class desc_cls = NSClassFromString(@"MTLFXSpatialScalerDescriptor");
        if (!dev || !desc_cls || ![desc_cls supportsDevice:dev]) {
            return in_tex;
        }
        MTLFXSpatialScalerDescriptor* desc = [[MTLFXSpatialScalerDescriptor alloc] init];
        desc.inputWidth = in_w;
        desc.inputHeight = in_h;
        desc.outputWidth = out_w;
        desc.outputHeight = out_h;
        desc.colorTextureFormat = fmt;
        desc.outputTextureFormat = fmt;
        desc.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;

        id scaler = nil;
        id<MTLFence> fence = nil;
        MTLTextureUsage out_usage =
            MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite;
        bool built_m4 = false;

#if RB_HAS_METAL4_SDK
        if (want_m4) {
            if (@available(iOS 26.0, *)) {
                id<MTL4Compiler> comp4 = (id<MTL4Compiler>)instance.GetCompiler4();
                if (comp4 &&
                    [desc_cls respondsToSelector:@selector(supportsMetal4FX:)] &&
                    [desc_cls supportsMetal4FX:dev] &&
                    [desc respondsToSelector:@selector(newSpatialScalerWithDevice:compiler:)]) {
                    id<MTL4FXSpatialScaler> s4 =
                        [desc newSpatialScalerWithDevice:dev compiler:comp4];
                    if (s4) {
                        fence = [dev newFence];
                        if (fence) s4.fence = fence;
                        out_usage |= s4.outputTextureUsage;
                        scaler = s4;
                        built_m4 = true;
                    }
                }
            }
        }
#endif
        if (!scaler) {
            if (@available(iOS 16.0, *)) {
                id<MTLFXSpatialScaler> s3 = [desc newSpatialScalerWithDevice:dev];
                if (!s3) return in_tex;
                out_usage |= s3.outputTextureUsage;
                scaler = s3;
                built_m4 = false;
            } else {
                return in_tex;
            }
        }

        NSString* label = (slot == 0) ? @"AzaharMetal.MFXSpatial.TopL"
                          : (slot == 1) ? @"AzaharMetal.MFXSpatial.TopR"
                                        : @"AzaharMetal.MFXSpatial.Bottom";
        id<MTLTexture> out_tex = MakePrivateTex(instance, fmt, out_w, out_h, out_usage, label);
        if (!out_tex) return in_tex;

        mfx_spatial[slot] = scaler;
        mfx_spatial_fence[slot] = fence;
        mfx_in_tex[slot] = in_tex;
        mfx_out_tex[slot] = out_tex;
        mfx_in_w[slot] = in_w;
        mfx_in_h[slot] = in_h;
        mfx_out_w[slot] = out_w;
        mfx_out_h[slot] = out_h;
        mfx_fmt[slot] = static_cast<u64>(fmt);
        mfx_is_m4[slot] = built_m4;
        out_active = true;
        return out_tex;
    }
#else
    return in_tex;
#endif
}

void PresentEnhancer::EncodeSpatial(id cmd_obj, bool is_m4, const std::array<bool, 3>& active_slots) {
#if AZAHAR_HAS_METALFX_SDK
    if (!cmd_obj) return;
    for (int s = 0; s < 3; ++s) {
        if (!active_slots[s] || !mfx_spatial[s] || !mfx_in_tex[s] || !mfx_out_tex[s]) {
            mfx_in_tex[s] = nil;
            continue;
        }
        id<MTLTexture> in_tex = mfx_in_tex[s];
        id<MTLTexture> out_tex = mfx_out_tex[s];
#if RB_HAS_METAL4_SDK
        if (is_m4 && mfx_is_m4[s]) {
            if (@available(iOS 26.0, *)) {
                id<MTL4FXSpatialScaler> s4 = mfx_spatial[s];
                s4.colorTexture = in_tex;
                s4.outputTexture = out_tex;
                [s4 encodeToCommandBuffer:(id<MTL4CommandBuffer>)cmd_obj];
                s4.colorTexture = nil;
                s4.outputTexture = nil;
                mfx_in_tex[s] = nil;
                continue;
            }
        }
#endif
        if (!is_m4 && !mfx_is_m4[s]) {
            if (@available(iOS 16.0, *)) {
                id<MTLFXSpatialScaler> s3 = mfx_spatial[s];
                s3.colorTexture = in_tex;
                s3.outputTexture = out_tex;
                [s3 encodeToCommandBuffer:(id<MTLCommandBuffer>)cmd_obj];
                s3.colorTexture = nil;
                s3.outputTexture = nil;
            }
        }
        mfx_in_tex[s] = nil;
    }
#else
    (void)cmd_obj;
    (void)is_m4;
    (void)active_slots;
#endif
}

// ============================================================================
// MetalFX Frame Interpolation (Opt-In, 3-CB Split)
// ============================================================================

bool PresentEnhancer::EnsureFiPipelines() {
    if (fg_pipelines_init) {
        return fg_copy_pso != nil && fg_copy_cut_pso != nil &&
               fg_luma_pso != nil && fg_coarse_pso != nil &&
               fg_fine_pso != nil && fg_upsample_pso != nil;
    }
    fg_pipelines_init = true;
    id<MTLDevice> dev = instance.GetDevice();
    id<MTLLibrary> lib = instance.GetDefaultLibrary();
    if (!dev || !lib) return false;

    @autoreleasepool {
        if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
            if (@available(iOS 26.0, *)) {
                id<MTL4Compiler> comp4 = (id<MTL4Compiler>)instance.GetCompiler4();
                auto make_r4 = [&](NSString* vname, NSString* fname) -> id<MTLRenderPipelineState> {
                    if (!comp4) return nil;
                    MTL4LibraryFunctionDescriptor* vfd = [[MTL4LibraryFunctionDescriptor alloc] init];
                    vfd.library = lib;
                    vfd.name = vname;
                    MTL4LibraryFunctionDescriptor* ffd = [[MTL4LibraryFunctionDescriptor alloc] init];
                    ffd.library = lib;
                    ffd.name = fname;
                    MTL4RenderPipelineDescriptor* desc = [[MTL4RenderPipelineDescriptor alloc] init];
                    desc.vertexFunctionDescriptor = vfd;
                    desc.fragmentFunctionDescriptor = ffd;
                    desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
                    NSError* err = nil;
                    return [comp4 newRenderPipelineStateWithDescriptor:desc
                                                   compilerTaskOptions:nil
                                                                 error:&err];
                };
                auto make_c4 = [&](NSString* name) -> id<MTLComputePipelineState> {
                    if (!comp4) return nil;
                    MTL4LibraryFunctionDescriptor* cfd = [[MTL4LibraryFunctionDescriptor alloc] init];
                    cfd.library = lib;
                    cfd.name = name;
                    MTL4ComputePipelineDescriptor* desc = [[MTL4ComputePipelineDescriptor alloc] init];
                    desc.computeFunctionDescriptor = cfd;
                    NSError* err = nil;
                    return [comp4 newComputePipelineStateWithDescriptor:desc
                                                    compilerTaskOptions:nil
                                                                  error:&err];
                };
                fg_copy_pso = make_r4(@"azahar_fg_copy_vert", @"azahar_fg_copy_frag");
                fg_copy_cut_pso = make_r4(@"azahar_fg_copy_vert", @"azahar_fg_copy_cut_frag");
                fg_luma_pso = make_c4(@"azahar_fg_luma_pyramid");
                fg_coarse_pso = make_c4(@"azahar_fg_block_match_coarse");
                fg_fine_pso = make_c4(@"azahar_fg_block_match_fine");
                fg_upsample_pso = make_c4(@"azahar_fg_upsample_mv");
            }
#endif
        } else {
            auto make_r3 = [&](NSString* vname, NSString* fname) -> id<MTLRenderPipelineState> {
                id<MTLFunction> vf = [lib newFunctionWithName:vname];
                id<MTLFunction> ff = [lib newFunctionWithName:fname];
                if (!vf || !ff) return nil;
                MTLRenderPipelineDescriptor* desc = [[MTLRenderPipelineDescriptor alloc] init];
                desc.vertexFunction = vf;
                desc.fragmentFunction = ff;
                desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
                NSError* err = nil;
                return [dev newRenderPipelineStateWithDescriptor:desc error:&err];
            };
            auto make_c3 = [&](NSString* name) -> id<MTLComputePipelineState> {
                id<MTLFunction> fn = [lib newFunctionWithName:name];
                if (!fn) return nil;
                NSError* err = nil;
                return [dev newComputePipelineStateWithFunction:fn error:&err];
            };
            fg_copy_pso = make_r3(@"azahar_fg_copy_vert", @"azahar_fg_copy_frag");
            fg_copy_cut_pso = make_r3(@"azahar_fg_copy_vert", @"azahar_fg_copy_cut_frag");
            fg_luma_pso = make_c3(@"azahar_fg_luma_pyramid");
            fg_coarse_pso = make_c3(@"azahar_fg_block_match_coarse");
            fg_fine_pso = make_c3(@"azahar_fg_block_match_fine");
            fg_upsample_pso = make_c3(@"azahar_fg_upsample_mv");
        }
    }

    return fg_copy_pso != nil && fg_copy_cut_pso != nil &&
           fg_luma_pso != nil && fg_coarse_pso != nil &&
           fg_fine_pso != nil && fg_upsample_pso != nil;
}

void PresentEnhancer::ReleaseFiResources(Scheduler& scheduler) {
    const bool has_any =
        fg_interpolator != nil || fg_composed_tex != nil || fg_mid_tex != nil ||
        fg_depth_tex != nil || fg_motion_tex != nil ||
        fg_half_color[0] != nil || fg_half_color[1] != nil ||
        fg_luma4[0] != nil || fg_luma4[1] != nil ||
        fg_luma16[0] != nil || fg_luma16[1] != nil ||
        fg_coarse_mv != nil || fg_fine_mv != nil ||
        fg_cut_counter != nil || fg_scene_cut_flag != nil;
    if (!has_any) {
        instance.Metrics().fi_active.store(false, std::memory_order_relaxed);
        last_unique_fi_active = false;
        return;
    }

    scheduler.Finish();
    @autoreleasepool {
        bool need_commit = false;
        fg_interpolator = nil;
        fg_fence = nil;
        auto rel_tex = [&](id<MTLTexture> __strong& t) {
            id obj = t;
            ReleaseObjWithResidency(obj, need_commit);
            t = nil;
        };
        auto rel_buf = [&](id<MTLBuffer> __strong& b) {
            id obj = b;
            ReleaseObjWithResidency(obj, need_commit);
            b = nil;
        };
        rel_tex(fg_composed_tex);
        for (int i = 0; i < 2; ++i) {
            rel_tex(fg_half_color[i]);
            rel_tex(fg_luma4[i]);
            rel_tex(fg_luma16[i]);
        }
        rel_tex(fg_mid_tex);
        rel_tex(fg_depth_tex);
        rel_tex(fg_motion_tex);
        rel_buf(fg_coarse_mv);
        rel_buf(fg_fine_mv);
        rel_buf(fg_cut_counter);
        rel_buf(fg_scene_cut_flag);
        if (need_commit) {
            instance.CommitResidencyIfNeeded();
        }
    }
    fg_w = fg_h = 0;
    fg_mv_w = fg_mv_h = fg_interp_w = fg_interp_h = 0;
    fg_coarse_bx = fg_coarse_by = fg_fine_bx = fg_fine_by = 0;
    fg_has_prev = false;
    fg_depth_cleared = false;
    fg_reset_next = true;
    fg_slot = 0;
    last_unique_fi_active = false;
    instance.Metrics().fi_active.store(false, std::memory_order_relaxed);
}

bool PresentEnhancer::EnsureFiResources(Scheduler& scheduler, u32 surf_w, u32 surf_h) {
    if (surf_w < 128u || surf_h < 128u || surf_w > 4096u || surf_h > 4096u) {
        return false;
    }
    if (!EnsureFiPipelines()) {
        return false;
    }
    const bool want_m4 = instance.IsMetal4Active();
    if (fg_interpolator && fg_w == surf_w && fg_h == surf_h && fg_uses_metal4 == want_m4) {
        return true;
    }

    ReleaseFiResources(scheduler);
    Instance::EnsureMetalFXLoaded();

#if AZAHAR_HAS_METALFX_SDK
    if (@available(iOS 26.0, *)) {
        @autoreleasepool {
            id<MTLDevice> dev = instance.GetDevice();
            Class cls = NSClassFromString(@"MTLFXFrameInterpolatorDescriptor");
            if (!dev || !cls || ![cls supportsDevice:dev]) {
                return false;
            }

            const u32 mv_w = std::max<u32>(surf_w / 4u, 16u);
            const u32 mv_h = std::max<u32>(surf_h / 4u, 16u);
            const u32 interp_w = mv_w * 2u;
            const u32 interp_h = mv_h * 2u;
            const u32 l16_w = std::max<u32>(mv_w / 4u, 8u);
            const u32 l16_h = std::max<u32>(mv_h / 4u, 8u);

            MTLFXFrameInterpolatorDescriptor* desc =
                [[MTLFXFrameInterpolatorDescriptor alloc] init];
            desc.colorTextureFormat = MTLPixelFormatBGRA8Unorm;
            desc.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
            desc.depthTextureFormat = MTLPixelFormatR32Float;
            desc.motionTextureFormat = MTLPixelFormatRG16Float;
            desc.inputWidth = mv_w;
            desc.inputHeight = mv_h;
            desc.outputWidth = interp_w;
            desc.outputHeight = interp_h;

            id fi_obj = nil;
            id<MTLFence> fence = nil;
            MTLTextureUsage color_u = MTLTextureUsageShaderRead;
            MTLTextureUsage out_u = MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
            MTLTextureUsage depth_u = MTLTextureUsageShaderRead;
            MTLTextureUsage motion_u = MTLTextureUsageShaderRead;
            bool built_m4 = false;

#if RB_HAS_METAL4_SDK
            if (want_m4) {
                id<MTL4Compiler> comp4 = (id<MTL4Compiler>)instance.GetCompiler4();
                if (comp4 &&
                    [cls respondsToSelector:@selector(supportsMetal4FX:)] &&
                    [cls supportsMetal4FX:dev] &&
                    [desc respondsToSelector:@selector(newFrameInterpolatorWithDevice:compiler:)]) {
                    id<MTL4FXFrameInterpolator> fi4 =
                        [desc newFrameInterpolatorWithDevice:dev compiler:comp4];
                    if (fi4) {
                        fence = [dev newFence];
                        if (fence) fi4.fence = fence;
                        color_u = fi4.colorTextureUsage;
                        out_u = fi4.outputTextureUsage;
                        depth_u = fi4.depthTextureUsage;
                        motion_u = fi4.motionTextureUsage;
                        fi_obj = fi4;
                        built_m4 = true;
                    }
                }
            }
#endif
            if (!fi_obj) {
                id<MTLFXFrameInterpolator> fi3 = [desc newFrameInterpolatorWithDevice:dev];
                if (!fi3) return false;
                color_u = fi3.colorTextureUsage;
                out_u = fi3.outputTextureUsage;
                depth_u = fi3.depthTextureUsage;
                motion_u = fi3.motionTextureUsage;
                fi_obj = fi3;
                built_m4 = false;
            }

            const MTLTextureUsage native_u = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            const MTLTextureUsage half_u =
                color_u | MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
            const MTLTextureUsage mid_u = out_u | MTLTextureUsageShaderRead;
            const MTLTextureUsage depth_final_u = depth_u | MTLTextureUsageRenderTarget;
            const MTLTextureUsage motion_final_u = motion_u | MTLTextureUsageShaderWrite |
                                                   MTLTextureUsageShaderRead |
                                                   MTLTextureUsageRenderTarget;

            fg_composed_tex = MakePrivateTex(instance, MTLPixelFormatBGRA8Unorm, surf_w, surf_h,
                                             native_u, @"AzaharMetal.FG.Composed");
            for (int i = 0; i < 2; ++i) {
                fg_half_color[i] =
                    MakePrivateTex(instance, MTLPixelFormatBGRA8Unorm, interp_w, interp_h, half_u,
                                   i == 0 ? @"AzaharMetal.FG.Half0" : @"AzaharMetal.FG.Half1");
                fg_luma4[i] = MakePrivateTex(instance, MTLPixelFormatR8Unorm, mv_w, mv_h,
                                             MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
                                             @"AzaharMetal.FG.Luma4");
                fg_luma16[i] = MakePrivateTex(
                    instance, MTLPixelFormatR8Unorm, l16_w, l16_h,
                    MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
                    @"AzaharMetal.FG.Luma16");
            }
            fg_mid_tex = MakePrivateTex(instance, MTLPixelFormatBGRA8Unorm, interp_w, interp_h,
                                        mid_u, @"AzaharMetal.FG.Mid");
            fg_depth_tex = MakePrivateTex(instance, MTLPixelFormatR32Float, mv_w, mv_h,
                                          depth_final_u, @"AzaharMetal.FG.Depth");
            fg_motion_tex = MakePrivateTex(instance, MTLPixelFormatRG16Float, mv_w, mv_h,
                                           motion_final_u, @"AzaharMetal.FG.Motion");

            fg_coarse_bx = (l16_w + 7u) / 8u;
            fg_coarse_by = (l16_h + 7u) / 8u;
            fg_fine_bx = (mv_w + 7u) / 8u;
            fg_fine_by = (mv_h + 7u) / 8u;

            fg_coarse_mv = [dev
                newBufferWithLength:std::max<size_t>(size_t(fg_coarse_bx) * fg_coarse_by * 8u, 16u)
                            options:MTLResourceStorageModePrivate];
            fg_fine_mv = [dev
                newBufferWithLength:std::max<size_t>(size_t(fg_fine_bx) * fg_fine_by * 8u, 16u)
                            options:MTLResourceStorageModePrivate];
            fg_cut_counter = [dev newBufferWithLength:16 options:MTLResourceStorageModePrivate];
            fg_scene_cut_flag = [dev newBufferWithLength:16 options:MTLResourceStorageModePrivate];

            if (!fg_composed_tex || !fg_half_color[0] || !fg_half_color[1] ||
                !fg_luma4[0] || !fg_luma4[1] || !fg_luma16[0] || !fg_luma16[1] ||
                !fg_mid_tex || !fg_depth_tex || !fg_motion_tex ||
                !fg_coarse_mv || !fg_fine_mv || !fg_cut_counter || !fg_scene_cut_flag) {
                ReleaseFiResources(scheduler);
                return false;
            }

            instance.RegisterAllocation(fg_coarse_mv);
            instance.RegisterAllocation(fg_fine_mv);
            instance.RegisterAllocation(fg_cut_counter);
            instance.RegisterAllocation(fg_scene_cut_flag);

            fg_interpolator = fi_obj;
            fg_fence = fence;
            fg_uses_metal4 = built_m4;
            fg_w = surf_w;
            fg_h = surf_h;
            fg_mv_w = mv_w;
            fg_mv_h = mv_h;
            fg_interp_w = interp_w;
            fg_interp_h = interp_h;
            fg_depth_cleared = false;
            fg_has_prev = false;
            fg_reset_next = true;
            fg_slot = 0;
            return true;
        }
    }
#endif
    return false;
}

FiFramePlan PresentEnhancer::EvaluateFiFrame(Scheduler& scheduler,
                                             u32 surf_w,
                                             u32 surf_h,
                                             bool has_external_display,
                                             double frame_limit_pct,
                                             u32 dups_before_unique,
                                             LiveDebugLogger& live_debug) {
    FiFramePlan plan{};
    if (fi_mode == 0u) {
        if (fg_interpolator || fg_composed_tex) {
            ReleaseFiResources(scheduler);
        }
        UpdateStatus(live_debug, "off");
        instance.Metrics().fi_active.store(false, std::memory_order_relaxed);
        last_unique_fi_active = false;
        return plan;
    }

    if (IsThermalOrPowerConstrained()) {
        ReleaseFiResources(scheduler);
        plan.status = "paused_thermal";
        UpdateStatus(live_debug, plan.status);
        return plan;
    }
    if (has_external_display) {
        ReleaseFiResources(scheduler);
        plan.status = "bypass:airplay";
        UpdateStatus(live_debug, plan.status);
        return plan;
    }
    if (frame_limit_pct <= 0.0 || frame_limit_pct > 105.0) {
        plan.status = "bypass:fast_forward";
        UpdateStatus(live_debug, plan.status);
        instance.Metrics().fi_active.store(false, std::memory_order_relaxed);
        last_unique_fi_active = false;
        return plan;
    }
    if (fi_target_hz >= 100u && max_display_hz < 100u) {
        ReleaseFiResources(scheduler);
        plan.status = "unsupported_60hz";
        UpdateStatus(live_debug, plan.status);
        return plan;
    }
    if (!instance.SupportsMetalFXFrameInterp()) {
        plan.status = "unsupported_ios";
        UpdateStatus(live_debug, plan.status);
        instance.Metrics().fi_active.store(false, std::memory_order_relaxed);
        last_unique_fi_active = false;
        return plan;
    }

    // Resuming from a static screen / pause (>100ms without unique frame): reset temporal history.
    if (dups_before_unique >= 6u) {
        fg_has_prev = false;
        fg_reset_next = true;
    }
    const u32 frame_step = (dups_before_unique >= 1u && dups_before_unique < 6u)
                               ? std::min<u32>(dups_before_unique + 1u, 3u)
                               : 1u;
    if (fi_target_hz < 100u && frame_step == 1u) {
        plan.status = "bypass:native_at_60hz";
        UpdateStatus(live_debug, plan.status);
        instance.Metrics().fi_active.store(false, std::memory_order_relaxed);
        last_unique_fi_active = false;
        return plan;
    }

    if (!EnsureFiResources(scheduler, surf_w, surf_h)) {
        plan.status = "init_failed";
        UpdateStatus(live_debug, plan.status);
        instance.Metrics().fi_active.store(false, std::memory_order_relaxed);
        last_unique_fi_active = false;
        return plan;
    }

    const double now_s = CACurrentMediaTime();
    const double dt_s = (fg_last_native_time_s > 0.0) ? (now_s - fg_last_native_time_s) : 0.0;
    fg_last_native_time_s = now_s;

    const bool steady_dt = (dt_s >= 0.001 && dt_s <= 0.140);
    if (!steady_dt) {
        fg_reset_next = true;
    }

    constexpr double kBasePeriodS = 1.0 / 59.831223;
    plan.run_fi = true;
    plan.frame_step = frame_step;
    plan.nom_dt_s = kBasePeriodS * static_cast<double>(frame_step);
    plan.min_duration_s = (frame_step >= 2u) ? 0.012 : 0.005;
    plan.do_interp = fg_has_prev && steady_dt;
    plan.reset_history = fg_reset_next;
    plan.status = fg_uses_metal4 ? "active_metal4" : "active_metal3";
    return plan;
}

void PresentEnhancer::ClearDepthOnce(id cmd_obj, bool is_m4) {
    if (fg_depth_cleared || !fg_depth_tex || !cmd_obj) return;
#if RB_HAS_METAL4_SDK
    if (is_m4) {
        if (@available(iOS 26.0, *)) {
            MTL4RenderPassDescriptor* drp = [[MTL4RenderPassDescriptor alloc] init];
            drp.colorAttachments[0].texture = fg_depth_tex;
            drp.colorAttachments[0].loadAction = MTLLoadActionClear;
            drp.colorAttachments[0].storeAction = MTLStoreActionStore;
            drp.colorAttachments[0].clearColor = MTLClearColorMake(1.0, 0.0, 0.0, 1.0);
            id<MTL4RenderCommandEncoder> denc =
                [(id<MTL4CommandBuffer>)cmd_obj renderCommandEncoderWithDescriptor:drp];
            [denc endEncoding];
        }
    } else
#endif
    {
        MTLRenderPassDescriptor* drp = [MTLRenderPassDescriptor renderPassDescriptor];
        drp.colorAttachments[0].texture = fg_depth_tex;
        drp.colorAttachments[0].loadAction = MTLLoadActionClear;
        drp.colorAttachments[0].storeAction = MTLStoreActionStore;
        drp.colorAttachments[0].clearColor = MTLClearColorMake(1.0, 0.0, 0.0, 1.0);
        id<MTLRenderCommandEncoder> denc =
            [(id<MTLCommandBuffer>)cmd_obj renderCommandEncoderWithDescriptor:drp];
        [denc endEncoding];
    }
    fg_depth_cleared = true;
}

void PresentEnhancer::EncodeFlowAndInterpolate(Scheduler& scheduler,
                                               id cmd_obj,
                                               bool is_m4,
                                               u32 curr,
                                               u32 prev,
                                               const FiFramePlan& plan) {
    if (!cmd_obj) return;
#if RB_HAS_METAL4_SDK
    if (is_m4) {
        if (@available(iOS 26.0, *)) {
            id<MTL4CommandBuffer> cb4 = (id<MTL4CommandBuffer>)cmd_obj;
            id<MTL4ComputeCommandEncoder> enc = [cb4 computeCommandEncoder];
            if (enc) {
                enc.label = @"AzaharMetal.FG.LumaFlow4";
                [enc barrierAfterQueueStages:MTLStageAll
                                beforeStages:(MTLStageDispatch | MTLStageBlit)
                           visibilityOptions:MTL4VisibilityOptionDevice];
                id<MTL4ArgumentTable> tc = (id<MTL4ArgumentTable>)scheduler.PresentCsArgTable();
                [enc setArgumentTable:tc];

                [enc setComputePipelineState:fg_luma_pso];
                [tc setTexture:fg_composed_tex.gpuResourceID atIndex:0];
                [tc setTexture:fg_luma4[curr].gpuResourceID atIndex:1];
                [tc setTexture:fg_luma16[curr].gpuResourceID atIndex:2];
                [tc setTexture:fg_half_color[curr].gpuResourceID atIndex:3];
                [enc dispatchThreadgroups:MTLSizeMake((fg_mv_w + 15u) / 16u, (fg_mv_h + 15u) / 16u, 1)
                    threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

                if (plan.do_interp) {
                    auto [u_gpu, u_cpu] = scheduler.AllocateInline4(256u, 16u);
                    if (u_cpu) {
                        u8* pbase = static_cast<u8*>(u_cpu);
                        AzaharFGMatchParams coarse_p = {
                            static_cast<u32>(fg_luma16[curr].width),
                            static_cast<u32>(fg_luma16[curr].height),
                            fg_coarse_bx, fg_coarse_by, 0u, 0u, 1u, 0u};
                        AzaharFGMatchParams fine_p = {
                            fg_mv_w, fg_mv_h, fg_fine_bx, fg_fine_by,
                            fg_coarse_bx, fg_coarse_by, 4u, 0u};
                        u32 dims[4] = {fg_mv_w, fg_mv_h, fg_fine_bx, fg_fine_by};
                        std::memcpy(pbase + 0, &coarse_p, sizeof(coarse_p));
                        std::memcpy(pbase + 64, &fine_p, sizeof(fine_p));
                        std::memcpy(pbase + 128, dims, sizeof(dims));

                        [enc fillBuffer:fg_cut_counter range:NSMakeRange(0, 16) value:0];
                        [enc barrierAfterEncoderStages:(MTLStageDispatch | MTLStageBlit)
                                   beforeEncoderStages:MTLStageDispatch
                                     visibilityOptions:MTL4VisibilityOptionDevice];

                        [enc setComputePipelineState:fg_coarse_pso];
                        [tc setTexture:fg_luma16[curr].gpuResourceID atIndex:0];
                        [tc setTexture:fg_luma16[prev].gpuResourceID atIndex:1];
                        [tc setAddress:(u_gpu + 0) atIndex:0];
                        [tc setAddress:fg_coarse_mv.gpuAddress atIndex:1];
                        [enc dispatchThreadgroups:MTLSizeMake(fg_coarse_bx, fg_coarse_by, 1)
                            threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                        [enc barrierAfterEncoderStages:MTLStageDispatch
                                   beforeEncoderStages:MTLStageDispatch
                                     visibilityOptions:MTL4VisibilityOptionDevice];

                        [enc setComputePipelineState:fg_fine_pso];
                        [tc setTexture:fg_luma4[curr].gpuResourceID atIndex:0];
                        [tc setTexture:fg_luma4[prev].gpuResourceID atIndex:1];
                        [tc setAddress:(u_gpu + 64) atIndex:0];
                        [tc setAddress:fg_coarse_mv.gpuAddress atIndex:1];
                        [tc setAddress:fg_fine_mv.gpuAddress atIndex:2];
                        [tc setAddress:fg_cut_counter.gpuAddress atIndex:3];
                        [enc dispatchThreadgroups:MTLSizeMake(fg_fine_bx, fg_fine_by, 1)
                            threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                        [enc barrierAfterEncoderStages:MTLStageDispatch
                                   beforeEncoderStages:MTLStageDispatch
                                     visibilityOptions:MTL4VisibilityOptionDevice];

                        [enc setComputePipelineState:fg_upsample_pso];
                        [tc setAddress:fg_fine_mv.gpuAddress atIndex:0];
                        [tc setAddress:fg_cut_counter.gpuAddress atIndex:1];
                        [tc setAddress:fg_scene_cut_flag.gpuAddress atIndex:2];
                        [tc setAddress:(u_gpu + 128) atIndex:3];
                        [tc setTexture:fg_motion_tex.gpuResourceID atIndex:0];
                        [tc setTexture:fg_luma4[curr].gpuResourceID atIndex:1];
                        [tc setTexture:fg_luma4[prev].gpuResourceID atIndex:2];
                        [enc dispatchThreadgroups:MTLSizeMake((fg_mv_w + 15u) / 16u,
                                                              (fg_mv_h + 15u) / 16u, 1)
                            threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                    }
                }
                [enc barrierAfterStages:(MTLStageDispatch | MTLStageBlit)
                      beforeQueueStages:MTLStageAll
                      visibilityOptions:MTL4VisibilityOptionDevice];
                [enc endEncoding];
            }

            if (plan.do_interp) {
#if AZAHAR_HAS_METALFX_SDK
                if (fg_uses_metal4 && fg_interpolator) {
                    id<MTL4FXFrameInterpolator> fi4 = fg_interpolator;
                    fi4.colorTexture = fg_half_color[curr];
                    fi4.prevColorTexture = fg_half_color[prev];
                    fi4.depthTexture = fg_depth_tex;
                    fi4.motionTexture = fg_motion_tex;
                    fi4.outputTexture = fg_mid_tex;
                    fi4.motionVectorScaleX = 1.0f;
                    fi4.motionVectorScaleY = 1.0f;
                    fi4.deltaTime = static_cast<float>(plan.nom_dt_s);
                    fi4.nearPlane = 0.1f;
                    fi4.farPlane = 1000.0f;
                    fi4.fieldOfView = 60.0f;
                    fi4.aspectRatio =
                        static_cast<float>(fg_interp_w) / static_cast<float>(std::max(1u, fg_interp_h));
                    fi4.jitterOffsetX = 0.0f;
                    fi4.jitterOffsetY = 0.0f;
                    fi4.depthReversed = NO;
                    fi4.shouldResetHistory = plan.reset_history;
                    [fi4 encodeToCommandBuffer:cb4];
                    fi4.colorTexture = nil;
                    fi4.prevColorTexture = nil;
                    fi4.depthTexture = nil;
                    fi4.motionTexture = nil;
                    fi4.outputTexture = nil;
                }
#endif
                fg_reset_next = false;
            }
        }
        return;
    }
#endif

    // Metal 3 path
    id<MTLCommandBuffer> cb3 = (id<MTLCommandBuffer>)cmd_obj;
    {
        id<MTLComputeCommandEncoder> enc = [cb3 computeCommandEncoder];
        [enc setComputePipelineState:fg_luma_pso];
        [enc setTexture:fg_composed_tex atIndex:0];
        [enc setTexture:fg_luma4[curr] atIndex:1];
        [enc setTexture:fg_luma16[curr] atIndex:2];
        [enc setTexture:fg_half_color[curr] atIndex:3];
        [enc dispatchThreadgroups:MTLSizeMake((fg_mv_w + 15u) / 16u, (fg_mv_h + 15u) / 16u, 1)
            threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [enc endEncoding];
    }

    if (plan.do_interp) {
        id<MTLBlitCommandEncoder> blit = [cb3 blitCommandEncoder];
        [blit fillBuffer:fg_cut_counter range:NSMakeRange(0, 16) value:0];
        [blit endEncoding];

        id<MTLComputeCommandEncoder> enc = [cb3 computeCommandEncoder];
        AzaharFGMatchParams coarse_p = {
            static_cast<u32>(fg_luma16[curr].width),
            static_cast<u32>(fg_luma16[curr].height),
            fg_coarse_bx, fg_coarse_by, 0u, 0u, 1u, 0u};
        [enc setComputePipelineState:fg_coarse_pso];
        [enc setTexture:fg_luma16[curr] atIndex:0];
        [enc setTexture:fg_luma16[prev] atIndex:1];
        [enc setBytes:&coarse_p length:sizeof(coarse_p) atIndex:0];
        [enc setBuffer:fg_coarse_mv offset:0 atIndex:1];
        [enc dispatchThreadgroups:MTLSizeMake(fg_coarse_bx, fg_coarse_by, 1)
            threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

        AzaharFGMatchParams fine_p = {
            fg_mv_w, fg_mv_h, fg_fine_bx, fg_fine_by,
            fg_coarse_bx, fg_coarse_by, 4u, 0u};
        [enc setComputePipelineState:fg_fine_pso];
        [enc setTexture:fg_luma4[curr] atIndex:0];
        [enc setTexture:fg_luma4[prev] atIndex:1];
        [enc setBytes:&fine_p length:sizeof(fine_p) atIndex:0];
        [enc setBuffer:fg_coarse_mv offset:0 atIndex:1];
        [enc setBuffer:fg_fine_mv offset:0 atIndex:2];
        [enc setBuffer:fg_cut_counter offset:0 atIndex:3];
        [enc dispatchThreadgroups:MTLSizeMake(fg_fine_bx, fg_fine_by, 1)
            threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

        u32 dims[4] = {fg_mv_w, fg_mv_h, fg_fine_bx, fg_fine_by};
        [enc setComputePipelineState:fg_upsample_pso];
        [enc setBuffer:fg_fine_mv offset:0 atIndex:0];
        [enc setBuffer:fg_cut_counter offset:0 atIndex:1];
        [enc setBuffer:fg_scene_cut_flag offset:0 atIndex:2];
        [enc setBytes:dims length:sizeof(dims) atIndex:3];
        [enc setTexture:fg_motion_tex atIndex:0];
        [enc setTexture:fg_luma4[curr] atIndex:1];
        [enc setTexture:fg_luma4[prev] atIndex:2];
        [enc dispatchThreadgroups:MTLSizeMake((fg_mv_w + 15u) / 16u, (fg_mv_h + 15u) / 16u, 1)
            threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [enc endEncoding];

#if AZAHAR_HAS_METALFX_SDK
        if (@available(iOS 26.0, *)) {
            if (!fg_uses_metal4 && fg_interpolator) {
                id<MTLFXFrameInterpolator> fi3 = fg_interpolator;
                fi3.colorTexture = fg_half_color[curr];
                fi3.prevColorTexture = fg_half_color[prev];
                fi3.depthTexture = fg_depth_tex;
                fi3.motionTexture = fg_motion_tex;
                fi3.outputTexture = fg_mid_tex;
                fi3.motionVectorScaleX = 1.0f;
                fi3.motionVectorScaleY = 1.0f;
                fi3.deltaTime = static_cast<float>(plan.nom_dt_s);
                fi3.nearPlane = 0.1f;
                fi3.farPlane = 1000.0f;
                fi3.fieldOfView = 60.0f;
                fi3.aspectRatio =
                    static_cast<float>(fg_interp_w) / static_cast<float>(std::max(1u, fg_interp_h));
                fi3.jitterOffsetX = 0.0f;
                fi3.jitterOffsetY = 0.0f;
                fi3.depthReversed = NO;
                fi3.shouldResetHistory = plan.reset_history;
                [fi3 encodeToCommandBuffer:cb3];
                fi3.colorTexture = nil;
                fi3.prevColorTexture = nil;
                fi3.depthTexture = nil;
                fi3.motionTexture = nil;
                fi3.outputTexture = nil;
            }
        }
#endif
        fg_reset_next = false;
    }
}

void PresentEnhancer::EncodeCopyPass(Scheduler& scheduler,
                                     id cmd_obj,
                                     bool is_m4,
                                     id<MTLTexture> dst_tex,
                                     bool use_cut_mid) {
    if (!cmd_obj || !dst_tex) return;
    const u32 dw = static_cast<u32>(dst_tex.width);
    const u32 dh = static_cast<u32>(dst_tex.height);
    if (dw == 0u || dh == 0u) return;

#if RB_HAS_METAL4_SDK
    if (is_m4) {
        if (@available(iOS 26.0, *)) {
            MTL4RenderPassDescriptor* crp = [[MTL4RenderPassDescriptor alloc] init];
            crp.colorAttachments[0].texture = dst_tex;
            crp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            crp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTL4RenderCommandEncoder> enc =
                [(id<MTL4CommandBuffer>)cmd_obj renderCommandEncoderWithDescriptor:crp];
            if (enc) {
                [enc barrierAfterQueueStages:MTLStageAll
                                beforeStages:(MTLStageVertex | MTLStageFragment)
                           visibilityOptions:MTL4VisibilityOptionDevice];
                [enc setViewport:MTLViewport{0.0, 0.0, static_cast<double>(dw),
                                             static_cast<double>(dh), 0.0, 1.0}];
                [enc setScissorRect:MTLScissorRect{0, 0, dw, dh}];
                id<MTL4ArgumentTable> tf =
                    (id<MTL4ArgumentTable>)scheduler.PresentFsArgTable();
                [enc setArgumentTable:tf atStages:MTLRenderStageFragment];
                if (use_cut_mid) {
                    [enc setRenderPipelineState:fg_copy_cut_pso];
                    [tf setTexture:fg_mid_tex.gpuResourceID atIndex:0];
                    [tf setTexture:fg_composed_tex.gpuResourceID atIndex:1];
                    [tf setAddress:fg_scene_cut_flag.gpuAddress atIndex:0];
                } else {
                    [enc setRenderPipelineState:fg_copy_pso];
                    [tf setTexture:fg_composed_tex.gpuResourceID atIndex:0];
                }
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [enc barrierAfterStages:MTLStageFragment
                      beforeQueueStages:(MTLStageVertex | MTLStageFragment |
                                         MTLStageDispatch | MTLStageBlit)
                      visibilityOptions:MTL4VisibilityOptionDevice];
                [enc endEncoding];
            }
        }
        return;
    }
#endif
    (void)scheduler;
    MTLRenderPassDescriptor* crp = [MTLRenderPassDescriptor renderPassDescriptor];
    crp.colorAttachments[0].texture = dst_tex;
    crp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    crp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc =
        [(id<MTLCommandBuffer>)cmd_obj renderCommandEncoderWithDescriptor:crp];
    if (enc) {
        [enc setViewport:MTLViewport{0.0, 0.0, static_cast<double>(dw),
                                     static_cast<double>(dh), 0.0, 1.0}];
        [enc setScissorRect:MTLScissorRect{0, 0, dw, dh}];
        if (use_cut_mid) {
            [enc setRenderPipelineState:fg_copy_cut_pso];
            [enc setFragmentTexture:fg_mid_tex atIndex:0];
            [enc setFragmentTexture:fg_composed_tex atIndex:1];
            [enc setFragmentBuffer:fg_scene_cut_flag offset:0 atIndex:0];
        } else {
            [enc setRenderPipelineState:fg_copy_pso];
            [enc setFragmentTexture:fg_composed_tex atIndex:0];
        }
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
    }
}

bool PresentEnhancer::ExecuteSplitFiPresent(
    Scheduler& scheduler,
    CAMetalLayer* layer,
    const FiFramePlan& plan,
    bool any_spatial_active,
    const std::array<bool, 3>& spatial_active_slots,
    const std::function<void(id, id<MTLTexture>, u32, u32)>& encode_compose,
    u32 surf_w,
    u32 surf_h,
    LiveDebugLogger& live_debug,
    u64& out_source_read_ptick,
    double& drawable_wait_ms) {
    out_source_read_ptick = 0u;
    if (!plan.run_fi || !layer || !fg_composed_tex || !fg_interpolator) {
        return false;
    }

    const bool is_m4 = instance.IsMetal4Active();
    const u32 curr = fg_slot;
    const u32 prev = curr ^ 1u;

    // CB 1 (Offscreen): Spatial + Compose into fg_composed_tex + Luma/OpticalFlow + MetalFX FI.
    // Submitted BEFORE [CAMetalLayer nextDrawable] so GPU runs immediately without swapchain stall!
    // This is the ONLY command buffer reading the 3DS source textures (`present_tex[0..2]`).
    scheduler.PresentSubBuffer(
        nil,
        [&](id cmd_obj) {
            if (any_spatial_active) {
                EncodeSpatial(cmd_obj, is_m4, spatial_active_slots);
            }
            if (encode_compose) {
                encode_compose(cmd_obj, fg_composed_tex, surf_w, surf_h);
            }
            ClearDepthOnce(cmd_obj, is_m4);
            EncodeFlowAndInterpolate(scheduler, cmd_obj, is_m4, curr, prev, plan);
        },
        0.0, @"AzaharMetal.FG.Offscreen");
    if (is_m4) {
        out_source_read_ptick = scheduler.LastPresentTick4();
    }

    auto encode_copy = [&](id cmd_obj, id<MTLTexture> dst_tex, bool use_cut_mid) {
        EncodeCopyPass(scheduler, cmd_obj, is_m4, dst_tex, use_cut_mid);
    };

    // CB 2: Acquire drawable 1 and present IMMEDIATELY (never stalled behind drawable 2).
    const auto d1_start = std::chrono::steady_clock::now();
    id<CAMetalDrawable> drawable1 = [layer nextDrawable];
    drawable_wait_ms +=
        std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - d1_start)
            .count();
    if (!drawable1 || !drawable1.texture) {
        UpdateStatus(live_debug, "bypass:drawable_busy");
        instance.Metrics().fi_active.store(false, std::memory_order_relaxed);
        last_unique_fi_active = false;
    } else if (plan.do_interp) {
        scheduler.PresentSubBuffer(
            drawable1,
            [&](id cmd_obj) { encode_copy(cmd_obj, drawable1.texture, true); },
            0.0, @"AzaharMetal.FG.Mid");

        // CB 3: Acquire drawable 2 AFTER CB 2 is in flight; pace relatively via
        // presentAfterMinimumDuration: (5 ms @ 120 Hz, 12 ms @ 60 Hz for 30->60 FPS).
        const auto d2_start = std::chrono::steady_clock::now();
        id<CAMetalDrawable> drawable2 = [layer nextDrawable];
        drawable_wait_ms +=
            std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - d2_start)
                .count();
        if (drawable2 && drawable2.texture) {
            scheduler.PresentSubBuffer(
                drawable2,
                [&](id cmd_obj) { encode_copy(cmd_obj, drawable2.texture, false); },
                plan.min_duration_s, @"AzaharMetal.FG.Native");
            instance.Metrics().presented_frames.fetch_add(2, std::memory_order_relaxed);
            instance.Metrics().interpolated_frames.fetch_add(1, std::memory_order_relaxed);
            instance.Metrics().fi_active.store(true, std::memory_order_relaxed);
            last_unique_fi_active = true;
            UpdateStatus(live_debug, plan.status);
        } else {
            instance.Metrics().presented_frames.fetch_add(1, std::memory_order_relaxed);
            instance.Metrics().fi_active.store(false, std::memory_order_relaxed);
            last_unique_fi_active = false;
            UpdateStatus(live_debug, "bypass:drawable_busy");
        }
    } else {
        scheduler.PresentSubBuffer(
            drawable1,
            [&](id cmd_obj) { encode_copy(cmd_obj, drawable1.texture, false); },
            0.0, @"AzaharMetal.FG.Warmup");
        instance.Metrics().presented_frames.fetch_add(1, std::memory_order_relaxed);
        instance.Metrics().fi_active.store(false, std::memory_order_relaxed);
        last_unique_fi_active = false;
        UpdateStatus(live_debug, "warming_up");
    }

    fg_has_prev = true;
    fg_slot ^= 1u;
    return true;
}

} // namespace Metal
