// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>

#include "common/logging/log.h"
#include "video_core/pica/regs_internal.h"
#include "video_core/shader/generator/shader_uniforms.h"
#include "video_core/renderer_metal/mtl_instance.h"
#include "video_core/renderer_metal/mtl_raytracer.h"
#include "video_core/renderer_metal/mtl_scheduler.h"

namespace Metal {

namespace {

struct RtAssembleParams {
    u32 batch_count;
    u32 total_tris;
    u32 pad0;
    u32 pad1;
};

struct RtTraceParams {
    u32 rt_mode;
    u32 full_w;
    u32 full_h;
    u32 half_w;
    u32 half_h;
    u32 frame_index;
    u32 ao_rays;
    u32 shadow_rays;
    u32 light_count;
    f32 ambient_ratio;
    f32 ao_radius_scale;
    f32 shadow_cone;
    f32 light0_dir[4];
    f32 light1_dir[4];
    f32 light0_color[4];
    f32 light1_color[4];
    f32 scene_radius;
    u32 trace_div;
    f32 pad1;
    f32 pad2;
};

struct RtDenoiseParams {
    u32 width;
    u32 height;
    u32 step;
    u32 trace_div;
};

struct RtCompositeParams {
    u32 full_w;
    u32 full_h;
    u32 rt_mode;
    u32 trace_div;
    f32 strength;
    f32 ambient_floor;
    f32 refl_strength;
    f32 scene_radius;
};

id<MTLComputePipelineState> BuildComputePso(const Instance& instance, const char* name,
                                            std::string* out_err = nullptr) {
    id<MTLDevice> dev = instance.GetDevice();
    id<MTLLibrary> lib = instance.GetDefaultLibrary();
    if (!dev || !lib) {
        if (out_err) *out_err = !dev ? "no_device" : "no_default_library";
        return nil;
    }
    NSString* fn_name = [NSString stringWithUTF8String:name];
    NSError* err = nil;
    id<MTLComputePipelineState> pso = nil;
    if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            id<MTL4Compiler> comp4 = (id<MTL4Compiler>)instance.GetCompiler4();
            if (comp4) {
                MTL4LibraryFunctionDescriptor* fd = [[MTL4LibraryFunctionDescriptor alloc] init];
                fd.library = lib;
                fd.name = fn_name;
                MTL4ComputePipelineDescriptor* desc4 =
                    [[MTL4ComputePipelineDescriptor alloc] init];
                desc4.computeFunctionDescriptor = fd;
                pso = [comp4 newComputePipelineStateWithDescriptor:desc4
                                               compilerTaskOptions:nil
                                                             error:&err];
            } else if (out_err) {
                *out_err = "no_compiler4";
            }
        }
#endif
    } else {
        id<MTLFunction> fn = [lib newFunctionWithName:fn_name];
        if (!fn) {
            LOG_WARNING(Render, "Metal RT: missing kernel {}", name);
            if (out_err) *out_err = "missing_kernel";
            return nil;
        }
        pso = [dev newComputePipelineStateWithFunction:fn error:&err];
    }
    if (!pso) {
        const char* msg = (err && err.localizedDescription)
                              ? err.localizedDescription.UTF8String
                              : "unknown";
        LOG_WARNING(Render, "Metal RT: failed building compute PSO {}: {}", name, msg);
        if (out_err && out_err->empty()) *out_err = msg;
    }
    return pso;
}

u64 EstimateTextureBytes(id<MTLTexture> tex) {
    if (!tex) return 0;
    const u64 bpp = (tex.pixelFormat == MTLPixelFormatRGBA8Unorm) ? 4ULL : 8ULL;
    return static_cast<u64>(tex.width) * static_cast<u64>(tex.height) * bpp;
}

} // namespace

RayTracer::RayTracer(const Instance& instance_, Scheduler& scheduler_)
    : instance{instance_}, scheduler{scheduler_} {}

RayTracer::~RayTracer() {
    ReleaseResources();
}

void RayTracer::SetMode(u32 mode) noexcept {
    desired_mode.store(std::min<u32>(mode, 3u), std::memory_order_release);
}

void RayTracer::SyncMode() {
    const u32 raw_desired = desired_mode.load(std::memory_order_acquire);
    const u32 effective = instance.SupportsRaytracing() ? raw_desired : 0u;
    if (effective == active_mode) {
        return;
    }
    if (effective == 0u) {
        ReleaseResources();
        pipelines_failed = false;
        active_mode = 0u;
        instance.Metrics().rt_mode.store(0u, std::memory_order_relaxed);
        instance.Metrics().rt_bvh_triangles.store(0u, std::memory_order_relaxed);
        instance.Metrics().rt_bvh_draws.store(0u, std::memory_order_relaxed);
        instance.Metrics().rt_bvh_build_us.store(0u, std::memory_order_relaxed);
        instance.Metrics().rt_trace_us.store(0u, std::memory_order_relaxed);
        instance.Metrics().rt_cap_hits.store(0u, std::memory_order_relaxed);
        instance.Metrics().rt_thermal_level.store(0u, std::memory_order_relaxed);
        return;
    }
    pipelines_failed = false;
    active_mode = effective;
    instance.Metrics().rt_mode.store(effective, std::memory_order_relaxed);
    if (effective != 2u && rt_refl_tex) {
        scheduler.Finish();
        instance.UnregisterAllocation(rt_refl_tex);
        instance.CommitResidencyIfNeeded();
        rt_refl_tex = nil;
        has_refl_tex = false;
        ComputeRamBytes();
    }
}

void RayTracer::ReleaseResources() {
    const bool had_any = resources_ready || pipelines_ready || gbuf_pos || rt_raw_tex ||
                         slots[0].vtx_pool || cs_arg_table4;
    if (!had_any) {
        return;
    }
    scheduler.Finish();
    @autoreleasepool {
        auto drop_alloc = [&](auto& obj) {
            if (obj) {
                instance.UnregisterAllocation(obj);
                obj = nil;
            }
        };
        for (auto& s : slots) {
            drop_alloc(s.vtx_pool);
            drop_alloc(s.idx_buf);
            drop_alloc(s.batch_buf);
            drop_alloc(s.tri_buf);
            drop_alloc(s.blas);
            drop_alloc(s.scratch_buf);
            s.gpu_tick = 0;
        }
        drop_alloc(gbuf_pos);
        drop_alloc(gbuf_norm);
        drop_alloc(rt_raw_tex);
        drop_alloc(rt_tmp_tex);
        drop_alloc(rt_refl_tex);
        pending_color_tex = nil;
        cs_arg_table4 = nil;
        fs_arg_table4 = nil;
        pso_assemble = nil;
        pso_trace = nil;
        pso_denoise = nil;
        pso_composite_render = nil;
        composite_render_fmt = MTLPixelFormatInvalid;
        instance.CommitResidencyIfNeeded();
    }
    pipelines_ready = false;
    pipelines_failed = false;
    resources_ready = false;
    logged_active = false;
    logged_failure = false;
    pending_work = false;
    gbuf_cleared_this_frame = false;
    tex_w = 0;
    tex_h = 0;
    trace_div = 2;
    trace_w = 0;
    trace_h = 0;
    has_refl_tex = false;
    cap_vtx_cursor = 0;
    cap_idx_cursor = 0;
    cap_tri_cursor = 0;
    cap_batch_count = 0;
    cap_hits_this_frame = 0;
    allocated_bytes = 0;
    instance.Metrics().rt_ram_bytes.store(0u, std::memory_order_relaxed);
}

void RayTracer::LogFailureOnce(const char* stage, const char* err) {
    if (logged_failure) {
        return;
    }
    logged_failure = true;
    char msg[256];
    std::snprintf(msg, sizeof(msg), "status=fail stage=%s err=%s", stage ? stage : "unknown",
                  err ? err : "unknown");
    instance.EmitDiagnostic("rb-metal-rt", msg);
}

bool RayTracer::PreparePipelines() {
    SyncMode();
    if (active_mode == 0u || !instance.SupportsRaytracing()) {
        return false;
    }
    return EnsurePipelines();
}

bool RayTracer::EnsurePipelines() {
    if (pipelines_ready) {
        return true;
    }
    if (pipelines_failed || !instance.SupportsRaytracing()) {
        return false;
    }
    @autoreleasepool {
        std::string err_str;
        pso_assemble = BuildComputePso(instance, "rt_assemble_triangles_comp", &err_str);
        if (!pso_assemble) {
            LogFailureOnce("pso_assemble", err_str.c_str());
        }
        err_str.clear();
        pso_trace = BuildComputePso(instance, "rt_trace_halfres_comp", &err_str);
        if (!pso_trace) {
            LogFailureOnce("pso_trace", err_str.c_str());
        }
        err_str.clear();
        pso_denoise = BuildComputePso(instance, "rt_atrous_denoise_comp", &err_str);
        if (!pso_denoise) {
            LogFailureOnce("pso_denoise", err_str.c_str());
        }
        if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
            if (@available(iOS 26.0, *)) {
                MTL4ArgumentTableDescriptor* desc = [[MTL4ArgumentTableDescriptor alloc] init];
                desc.maxBufferBindCount = 8;
                desc.maxTextureBindCount = 8;
                desc.maxSamplerStateBindCount = 2;
                NSError* err = nil;
                cs_arg_table4 = [instance.GetDevice() newArgumentTableWithDescriptor:desc error:&err];
                if (!cs_arg_table4) {
                    const char* emsg = (err && err.localizedDescription)
                                           ? err.localizedDescription.UTF8String
                                           : "unknown";
                    LOG_WARNING(Render, "Metal RT: failed creating argument table: {}", emsg);
                    LogFailureOnce("cs_arg_table4", emsg);
                    pipelines_failed = true;
                    return false;
                }
                MTL4ArgumentTableDescriptor* fdesc = [[MTL4ArgumentTableDescriptor alloc] init];
                fdesc.maxBufferBindCount = 2;
                fdesc.maxTextureBindCount = 4;
                fdesc.maxSamplerStateBindCount = 0;
                fs_arg_table4 =
                    [instance.GetDevice() newArgumentTableWithDescriptor:fdesc error:&err];
                if (!fs_arg_table4) {
                    const char* emsg = (err && err.localizedDescription)
                                           ? err.localizedDescription.UTF8String
                                           : "unknown";
                    LOG_WARNING(Render, "Metal RT: failed creating FS argument table: {}", emsg);
                    LogFailureOnce("fs_arg_table4", emsg);
                    pipelines_failed = true;
                    return false;
                }
            }
#endif
        }
        pipelines_ready = (pso_assemble && pso_trace && pso_denoise);
        if (!pipelines_ready) {
            pipelines_failed = true;
        }
    }
    return pipelines_ready;
}

bool RayTracer::EnsureCompositeRenderPipeline(MTLPixelFormat color_fmt) {
    if (color_fmt == MTLPixelFormatInvalid) {
        return false;
    }
    if (pso_composite_render && composite_render_fmt == color_fmt) {
        return true;
    }
    id<MTLDevice> dev = instance.GetDevice();
    id<MTLLibrary> lib = instance.GetDefaultLibrary();
    if (!dev || !lib) {
        return false;
    }
    NSError* err = nil;
    id<MTLRenderPipelineState> pso = nil;
    @autoreleasepool {
        if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
            if (@available(iOS 26.0, *)) {
                id<MTL4Compiler> comp4 = (id<MTL4Compiler>)instance.GetCompiler4();
                if (comp4) {
                    MTL4LibraryFunctionDescriptor* vfd =
                        [[MTL4LibraryFunctionDescriptor alloc] init];
                    vfd.library = lib;
                    vfd.name = @"rt_composite_vs_main";
                    MTL4LibraryFunctionDescriptor* ffd =
                        [[MTL4LibraryFunctionDescriptor alloc] init];
                    ffd.library = lib;
                    ffd.name = @"rt_composite_fs_main";
                    MTL4RenderPipelineDescriptor* rdesc4 =
                        [[MTL4RenderPipelineDescriptor alloc] init];
                    rdesc4.vertexFunctionDescriptor = vfd;
                    rdesc4.fragmentFunctionDescriptor = ffd;
                    rdesc4.colorAttachments[0].pixelFormat = color_fmt;
                    rdesc4.colorAttachments[0].writeMask = MTLColorWriteMaskAll;
                    rdesc4.colorAttachments[0].blendingState = MTL4BlendStateDisabled;
                    pso = [comp4 newRenderPipelineStateWithDescriptor:rdesc4
                                                  compilerTaskOptions:nil
                                                                error:&err];
                }
            }
#endif
        } else {
            id<MTLFunction> vfn = [lib newFunctionWithName:@"rt_composite_vs_main"];
            id<MTLFunction> ffn = [lib newFunctionWithName:@"rt_composite_fs_main"];
            if (vfn && ffn) {
                MTLRenderPipelineDescriptor* rdesc = [[MTLRenderPipelineDescriptor alloc] init];
                rdesc.vertexFunction = vfn;
                rdesc.fragmentFunction = ffn;
                rdesc.colorAttachments[0].pixelFormat = color_fmt;
                rdesc.colorAttachments[0].writeMask = MTLColorWriteMaskAll;
                rdesc.colorAttachments[0].blendingEnabled = NO;
                pso = [dev newRenderPipelineStateWithDescriptor:rdesc error:&err];
            }
        }
    }
    if (!pso) {
        const char* emsg = (err && err.localizedDescription)
                               ? err.localizedDescription.UTF8String
                               : "unknown";
        LOG_WARNING(Render, "Metal RT: failed building composite render PSO: {}", emsg);
        LogFailureOnce("pso_composite_render", emsg);
        return false;
    }
    pso_composite_render = pso;
    composite_render_fmt = color_fmt;
    return true;
}

bool RayTracer::EnsureRingSlots() {
    if (slots[0].vtx_pool != nil) {
        return true;
    }
    id<MTLDevice> dev = instance.GetDevice();
    if (!dev) return false;
    @autoreleasepool {
        NSUInteger blas_size = 0;
        NSUInteger scratch_size = 0;
#if RB_HAS_METAL4_SDK
        if (instance.IsMetal4Active()) {
            if (@available(iOS 26.0, *)) {
                MTL4AccelerationStructureTriangleGeometryDescriptor* gdesc =
                    [[MTL4AccelerationStructureTriangleGeometryDescriptor alloc] init];
                gdesc.vertexFormat = MTLAttributeFormatFloat3;
                gdesc.vertexStride = sizeof(f32) * 3u;
                gdesc.triangleCount = kMaxTriangles;
                gdesc.opaque = YES;
                MTL4PrimitiveAccelerationStructureDescriptor* pdesc =
                    [[MTL4PrimitiveAccelerationStructureDescriptor alloc] init];
                pdesc.geometryDescriptors = @[ gdesc ];
                pdesc.usage = MTLAccelerationStructureUsagePreferFastBuild;
                MTLAccelerationStructureSizes sz =
                    [dev accelerationStructureSizesWithDescriptor:pdesc];
                blas_size = std::max<NSUInteger>(sz.accelerationStructureSize, 4096u);
                scratch_size = std::max<NSUInteger>(sz.buildScratchBufferSize, 4096u);
            }
        }
#endif
        if (blas_size == 0) {
            MTLAccelerationStructureTriangleGeometryDescriptor* gdesc =
                [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
            gdesc.vertexStride = sizeof(f32) * 3u;
            gdesc.triangleCount = kMaxTriangles;
            gdesc.opaque = YES;
            MTLPrimitiveAccelerationStructureDescriptor* pdesc =
                [MTLPrimitiveAccelerationStructureDescriptor descriptor];
            pdesc.geometryDescriptors = @[ gdesc ];
            pdesc.usage = MTLAccelerationStructureUsagePreferFastBuild;
            MTLAccelerationStructureSizes sz =
                [dev accelerationStructureSizesWithDescriptor:pdesc];
            blas_size = std::max<NSUInteger>(sz.accelerationStructureSize, 4096u);
            scratch_size = std::max<NSUInteger>(sz.buildScratchBufferSize, 4096u);
        }

        const NSUInteger vtx_bytes = kMaxVertices * sizeof(f32) * 4u;
        const NSUInteger idx_bytes = kMaxIndices * sizeof(u16);
        const NSUInteger batch_bytes = kMaxBatches * sizeof(DrawBatchRecord);
        const NSUInteger tri_bytes = kMaxTriangles * 3u * sizeof(f32) * 3u;

        for (u32 i = 0; i < kRingSlots; ++i) {
            auto& s = slots[i];
            s.vtx_pool = [dev newBufferWithLength:vtx_bytes options:MTLResourceStorageModePrivate];
            s.idx_buf = [dev newBufferWithLength:idx_bytes
                                         options:MTLResourceStorageModeShared |
                                                 MTLResourceCPUCacheModeWriteCombined];
            s.batch_buf = [dev newBufferWithLength:batch_bytes
                                           options:MTLResourceStorageModeShared |
                                                   MTLResourceCPUCacheModeWriteCombined];
            s.tri_buf = [dev newBufferWithLength:tri_bytes options:MTLResourceStorageModePrivate];
            s.blas = [dev newAccelerationStructureWithSize:blas_size];
            s.scratch_buf =
                [dev newBufferWithLength:scratch_size options:MTLResourceStorageModePrivate];
            if (!s.vtx_pool || !s.idx_buf || !s.batch_buf || !s.tri_buf || !s.blas ||
                !s.scratch_buf) {
                LOG_WARNING(Render, "Metal RT: ring slot {} allocation failed", i);
                LogFailureOnce("ring_slot_alloc", "nil_buffer_or_blas");
                return false;
            }
            instance.RegisterAllocation(s.vtx_pool);
            instance.RegisterAllocation(s.idx_buf);
            instance.RegisterAllocation(s.batch_buf);
            instance.RegisterAllocation(s.tri_buf);
            instance.RegisterAllocation(s.blas);
            instance.RegisterAllocation(s.scratch_buf);
            s.gpu_tick = 0;
        }
        instance.CommitResidencyIfNeeded();
    }
    ComputeRamBytes();
    return true;
}

bool RayTracer::EnsureSharedTextures(u32 width, u32 height, bool need_refl) {
    if (width == 0 || height == 0) return false;
    const bool size_changed = (width != tex_w || height != tex_h || !gbuf_pos || !gbuf_norm ||
                               !rt_raw_tex || !rt_tmp_tex);
    const bool refl_needed_now = (need_refl && !rt_refl_tex);
    if (!size_changed && !refl_needed_now) {
        return true;
    }
    id<MTLDevice> dev = instance.GetDevice();
    if (!dev) return false;
    if (size_changed) {
        scheduler.Finish();
        @autoreleasepool {
            auto drop = [&](__strong id<MTLTexture>& t) {
                if (t) {
                    instance.UnregisterAllocation(t);
                    t = nil;
                }
            };
            drop(gbuf_pos);
            drop(gbuf_norm);
            drop(rt_raw_tex);
            drop(rt_tmp_tex);
            drop(rt_refl_tex);
            has_refl_tex = false;

            auto make_tex = [&](u32 w, u32 h, MTLPixelFormat fmt, MTLTextureUsage usage,
                                NSString* label) {
                MTLTextureDescriptor* d =
                    [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                       width:w
                                                                      height:h
                                                                   mipmapped:NO];
                d.storageMode = MTLStorageModePrivate;
                d.usage = usage;
                id<MTLTexture> t = [dev newTextureWithDescriptor:d];
                if (t) {
                    t.label = label;
                    instance.RegisterAllocation(t);
                }
                return t;
            };
            // Adaptive trace grid capped at <= 420 kpx (e.g. 2400x4000 -> div=5, 480x800 = 384 kpx)
            u32 tdiv = 2u;
            while (tdiv < 8u &&
                   static_cast<u64>((width + tdiv - 1u) / tdiv) *
                           static_cast<u64>((height + tdiv - 1u) / tdiv) >
                       420000ULL) {
                ++tdiv;
            }
            const u32 hw = std::max<u32>(1u, (width + tdiv - 1u) / tdiv);
            const u32 hh = std::max<u32>(1u, (height + tdiv - 1u) / tdiv);
            gbuf_pos = make_tex(width, height, MTLPixelFormatRGBA16Float,
                                MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead,
                                @"AzaharMetal.RT.GbufPos");
            gbuf_norm = make_tex(width, height, MTLPixelFormatRGBA8Unorm,
                                 MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead,
                                 @"AzaharMetal.RT.GbufNorm");
            rt_raw_tex = make_tex(hw, hh, MTLPixelFormatRGBA16Float,
                                  MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
                                  @"AzaharMetal.RT.Raw");
            rt_tmp_tex = make_tex(hw, hh, MTLPixelFormatRGBA16Float,
                                  MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
                                  @"AzaharMetal.RT.Tmp");
            if (!gbuf_pos || !gbuf_norm || !rt_raw_tex || !rt_tmp_tex) {
                LogFailureOnce("shared_textures", "nil_texture");
                return false;
            }
            tex_w = width;
            tex_h = height;
            trace_div = tdiv;
            trace_w = hw;
            trace_h = hh;
        }
    }
    if (need_refl && !rt_refl_tex) {
        @autoreleasepool {
            const u32 hw = std::max<u32>(1u, trace_w);
            const u32 hh = std::max<u32>(1u, trace_h);
            MTLTextureDescriptor* d =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                   width:hw
                                                                  height:hh
                                                               mipmapped:NO];
            d.storageMode = MTLStorageModePrivate;
            d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            rt_refl_tex = [dev newTextureWithDescriptor:d];
            if (rt_refl_tex) {
                rt_refl_tex.label = @"AzaharMetal.RT.Refl";
                instance.RegisterAllocation(rt_refl_tex);
                has_refl_tex = true;
            }
        }
    }
    instance.CommitResidencyIfNeeded();
    ComputeRamBytes();
    return true;
}

void RayTracer::ComputeRamBytes() {
    u64 bytes = 0;
    for (const auto& s : slots) {
        if (s.vtx_pool) bytes += s.vtx_pool.length;
        if (s.idx_buf) bytes += s.idx_buf.length;
        if (s.batch_buf) bytes += s.batch_buf.length;
        if (s.tri_buf) bytes += s.tri_buf.length;
        if (s.blas) bytes += s.blas.size;
        if (s.scratch_buf) bytes += s.scratch_buf.length;
    }
    bytes += EstimateTextureBytes(gbuf_pos);
    bytes += EstimateTextureBytes(gbuf_norm);
    bytes += EstimateTextureBytes(rt_raw_tex);
    bytes += EstimateTextureBytes(rt_tmp_tex);
    bytes += EstimateTextureBytes(rt_refl_tex);
    allocated_bytes = bytes;
    instance.Metrics().rt_ram_bytes.store(bytes, std::memory_order_relaxed);
}

RtPassAttachments RayTracer::BeginTopScreenPass(id<MTLTexture> color_tex, u32 width, u32 height,
                                                bool clear_targets) {
    RtPassAttachments att{};
    SyncMode();
    if (active_mode == 0u || !instance.SupportsRaytracing() || !color_tex) {
        return att;
    }
    if (!EnsurePipelines() || !EnsureRingSlots() ||
        !EnsureSharedTextures(width, height, active_mode == 2u)) {
        resources_ready = false;
        return att;
    }
    resources_ready = true;
    if (!logged_active) {
        logged_active = true;
        char msg[192];
        std::snprintf(msg, sizeof(msg),
                      "status=active mode=%u tex=%ux%u trace=%ux%u div=%u ram_mb=%.1f",
                      active_mode, tex_w, tex_h, trace_w, trace_h, trace_div,
                      static_cast<double>(allocated_bytes) / (1024.0 * 1024.0));
        instance.EmitDiagnostic("rb-metal-rt", msg);
    }

    const bool starting_new_frame = !pending_work || (pending_color_tex != color_tex) ||
                                    (clear_targets && gbuf_cleared_this_frame);
    if (starting_new_frame) {
        cur_slot_idx = (cur_slot_idx + 1u) % kRingSlots;
        auto& s = slots[cur_slot_idx];
        if (s.gpu_tick != 0 && !scheduler.IsFree(s.gpu_tick)) {
            scheduler.Wait(s.gpu_tick, WaitReason::Other);
        }
        cap_vtx_cursor = 0;
        cap_idx_cursor = 0;
        cap_tri_cursor = 0;
        cap_batch_count = 0;
        cap_hits_this_frame = 0;
        light_state = {};
        pending_color_tex = color_tex;
        pending_work = true;
        gbuf_cleared_this_frame = false;
    }

    att.gbuf_pos = gbuf_pos;
    att.gbuf_norm = gbuf_norm;
    att.clear_gbuf = !gbuf_cleared_this_frame || clear_targets;
    gbuf_cleared_this_frame = true;
    return att;
}

MetalRtVertexCapture RayTracer::RecordDrawBatch(u32 vertex_count, u32 index_count, bool is_strip,
                                                bool is_indexed, const u16* cpu_indices,
                                                __strong id<MTLBuffer>& out_vtx_pool) {
    MetalRtVertexCapture cap{};
    out_vtx_pool = nil;
    if (!IsActive() || !pending_work) {
        return cap;
    }
    auto& s = slots[cur_slot_idx];
    out_vtx_pool = s.vtx_pool;

    const u32 elem_count = is_indexed ? index_count : vertex_count;
    if (vertex_count == 0 || elem_count < 3u) {
        return cap;
    }
    if (is_indexed && !cpu_indices) {
        return cap;
    }
    const u32 tri_count = is_strip ? (elem_count - 2u) : (elem_count / 3u);
    if (tri_count == 0) {
        return cap;
    }
    if (cap_batch_count >= kMaxBatches || cap_vtx_cursor + vertex_count > kMaxVertices ||
        cap_tri_cursor + tri_count > kMaxTriangles ||
        (is_indexed && cap_idx_cursor + elem_count > kMaxIndices)) {
        ++cap_hits_this_frame;
        return cap;
    }

    const u32 vtx_base = cap_vtx_cursor;
    const u32 idx_base = cap_idx_cursor;
    if (is_indexed) {
        auto* dst_idx = static_cast<u16*>(s.idx_buf.contents) + idx_base;
        std::memcpy(dst_idx, cpu_indices, static_cast<std::size_t>(elem_count) * sizeof(u16));
        cap_idx_cursor += elem_count;
    }

    auto* dst_batch = static_cast<DrawBatchRecord*>(s.batch_buf.contents) + cap_batch_count;
    *dst_batch = DrawBatchRecord{
        .vtx_base = vtx_base,
        .idx_base = idx_base,
        .tri_base = cap_tri_cursor,
        .tri_count = tri_count,
        .topology = is_strip ? 1u : 0u,
        .is_indexed = is_indexed ? 1u : 0u,
        .vtx_count = vertex_count,
        .pad0 = 0u,
    };

    cap_vtx_cursor += vertex_count;
    cap_tri_cursor += tri_count;
    ++cap_batch_count;

    cap.capture_enable = 1u;
    cap.vtx_base = vtx_base;
    cap.vtx_limit = vertex_count;
    cap.pad0 = 0u;
    return cap;
}

void RayTracer::RecordLightInfo(const Pica::RegsInternal& regs, const void* fs_uniform_data_ptr) {
    if (!IsActive() || !fs_uniform_data_ptr) {
        return;
    }
    const auto& l = regs.lighting;
    if (l.disable) {
        return;
    }
    const auto& fs_data =
        *static_cast<const Pica::Shader::Generator::FSUniformData*>(fs_uniform_data_ptr);
    const u32 max_idx = std::min<u32>(static_cast<u32>(l.max_light_index), 7u);

    f32 best_w[2] = {0.0f, 0.0f};
    s32 best_i[2] = {-1, -1};
    f32 amb_lum = 0.2126f * fs_data.lighting_global_ambient[0] +
                  0.7152f * fs_data.lighting_global_ambient[1] +
                  0.0722f * fs_data.lighting_global_ambient[2];
    f32 diff_lum_sum = 0.0f;

    for (u32 i = 0; i <= max_idx; ++i) {
        const u32 num = l.light_enable.GetNum(i);
        if (num >= 8u) continue;
        const auto& src = fs_data.light_src[num];
        const f32 lum = 0.2126f * src.diffuse[0] + 0.7152f * src.diffuse[1] +
                        0.0722f * src.diffuse[2];
        amb_lum += 0.2126f * src.ambient[0] + 0.7152f * src.ambient[1] + 0.0722f * src.ambient[2];
        diff_lum_sum += lum;
        if (lum <= 0.01f) continue;
        if (lum > best_w[0]) {
            best_w[1] = best_w[0];
            best_i[1] = best_i[0];
            best_w[0] = lum;
            best_i[0] = static_cast<s32>(num);
        } else if (lum > best_w[1]) {
            best_w[1] = lum;
            best_i[1] = static_cast<s32>(num);
        }
    }

    light_state.light_count = 0;
    for (u32 k = 0; k < 2; ++k) {
        if (best_i[k] < 0) continue;
        const auto& src = fs_data.light_src[static_cast<u32>(best_i[k])];
        f32 dx = src.position[0];
        f32 dy = src.position[1];
        f32 dz = src.position[2];
        const f32 len2 = dx * dx + dy * dy + dz * dz;
        if (len2 > 1e-8f) {
            const f32 inv = 1.0f / std::sqrt(len2);
            dx *= inv;
            dy *= inv;
            dz *= inv;
        } else {
            dx = 0.3f;
            dy = 0.7f;
            dz = 0.65f;
        }
        auto& out_dir = (k == 0) ? light_state.light0_dir : light_state.light1_dir;
        auto& out_col = (k == 0) ? light_state.light0_color : light_state.light1_color;
        out_dir = {dx, dy, dz, 1.0f};
        out_col = {src.diffuse[0], src.diffuse[1], src.diffuse[2], best_w[k]};
        ++light_state.light_count;
    }
    const f32 total_lum = amb_lum + diff_lum_sum;
    if (total_lum > 1e-4f) {
        light_state.ambient_ratio = std::clamp(amb_lum / total_lum, 0.35f, 0.90f);
    }
}

void RayTracer::PublishMetrics(u32 tris, u32 draws, u32 build_us, u32 trace_us,
                               u32 thermal_level) {
    auto& m = instance.Metrics();
    m.rt_mode.store(active_mode, std::memory_order_relaxed);
    m.rt_bvh_triangles.store(tris, std::memory_order_relaxed);
    m.rt_bvh_draws.store(draws, std::memory_order_relaxed);
    m.rt_bvh_build_us.store(build_us, std::memory_order_relaxed);
    m.rt_trace_us.store(trace_us, std::memory_order_relaxed);
    m.rt_cap_hits.store(cap_hits_this_frame, std::memory_order_relaxed);
    m.rt_thermal_level.store(thermal_level, std::memory_order_relaxed);
}

void RayTracer::ExecuteAndComposite(id<MTLTexture> target_color_tex) {
    if (!pending_work) {
        return;
    }
    const bool ok_target =
        target_color_tex != nil && target_color_tex == pending_color_tex &&
        (target_color_tex.usage & MTLTextureUsageRenderTarget) != 0 && IsActive();
    const u32 tris = cap_tri_cursor;
    const u32 batches = cap_batch_count;
    pending_work = false;
    pending_color_tex = nil;
    gbuf_cleared_this_frame = false;

    const int thermal = instance.Metrics().last_thermal_state.load(std::memory_order_relaxed);
    u32 thermal_level = 0u;
    if (thermal >= 3) {
        thermal_level = 2u; // Critical: soft pause
    } else if (thermal >= 2) {
        thermal_level = 1u; // Serious: reduced rays, reflections paused
    }

    if (!ok_target || tris == 0 || batches == 0 || thermal_level == 2u ||
        !EnsureCompositeRenderPipeline(target_color_tex.pixelFormat)) {
        PublishMetrics(tris, batches, 0u, 0u, thermal_level);
        return;
    }

    auto& s = slots[cur_slot_idx];
    const u32 hw = std::max<u32>(1u, trace_w);
    const u32 hh = std::max<u32>(1u, trace_h);
    const u32 tdiv = std::max<u32>(1u, trace_div);
    const u32 eff_mode = (active_mode == 2u && thermal_level == 1u) ? 1u : active_mode;
    const u32 ao_rays = (thermal_level == 1u) ? 1u : 2u;
    const u32 shadow_rays = 1u;

    RtAssembleParams asm_p{batches, tris, 0u, 0u};
    RtTraceParams tr_p{};
    tr_p.rt_mode = eff_mode;
    tr_p.full_w = tex_w;
    tr_p.full_h = tex_h;
    tr_p.half_w = hw;
    tr_p.half_h = hh;
    tr_p.frame_index = frame_index++;
    tr_p.ao_rays = ao_rays;
    tr_p.shadow_rays = shadow_rays;
    tr_p.light_count = light_state.light_count;
    tr_p.ambient_ratio = light_state.ambient_ratio;
    tr_p.ao_radius_scale = 0.08f;
    tr_p.shadow_cone = 0.045f;
    for (u32 k = 0; k < 4; ++k) {
        tr_p.light0_dir[k] = light_state.light0_dir[k];
        tr_p.light1_dir[k] = light_state.light1_dir[k];
        tr_p.light0_color[k] = light_state.light0_color[k];
        tr_p.light1_color[k] = light_state.light1_color[k];
    }
    tr_p.scene_radius = 120.0f;
    tr_p.trace_div = tdiv;

    RtDenoiseParams dn1{hw, hh, 1u, tdiv};
    RtDenoiseParams dn2{hw, hh, 2u, tdiv};
    RtCompositeParams cp{tex_w, tex_h, eff_mode, tdiv, 0.72f, 0.38f, 0.22f, 120.0f};

    id<MTLTexture> refl_tex = rt_refl_tex ? rt_refl_tex : rt_tmp_tex;
    u32 build_us = 0;
    u32 trace_us = 0;

    @autoreleasepool {
        if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
            if (@available(iOS 26.0, *)) {
                const auto t0 = std::chrono::steady_clock::now();
                id<MTL4ComputeCommandEncoder> enc4 =
                    (id<MTL4ComputeCommandEncoder>)scheduler.BeginComputeOrBlit4(
                        @"AzaharMetal.RT4");
                id<MTL4ArgumentTable> tbl = (id<MTL4ArgumentTable>)cs_arg_table4;
                if (!enc4 || !tbl) {
                    return;
                }
                [enc4 barrierAfterQueueStages:(MTLStageVertex | MTLStageFragment)
                                 beforeStages:(MTLStageDispatch | MTLStageAccelerationStructure)
                            visibilityOptions:MTL4VisibilityOptionDevice];

                auto [asm_addr, asm_ptr] = scheduler.AllocateInline4(sizeof(asm_p));
                auto [tr_addr, tr_ptr] = scheduler.AllocateInline4(sizeof(tr_p));
                auto [dn1_addr, dn1_ptr] = scheduler.AllocateInline4(sizeof(dn1));
                auto [dn2_addr, dn2_ptr] = scheduler.AllocateInline4(sizeof(dn2));
                auto [cp_addr, cp_ptr] = scheduler.AllocateInline4(sizeof(cp));
                if (asm_ptr && tr_ptr && dn1_ptr && dn2_ptr && cp_ptr) {
                    std::memcpy(asm_ptr, &asm_p, sizeof(asm_p));
                    std::memcpy(tr_ptr, &tr_p, sizeof(tr_p));
                    std::memcpy(dn1_ptr, &dn1, sizeof(dn1));
                    std::memcpy(dn2_ptr, &dn2, sizeof(dn2));
                    std::memcpy(cp_ptr, &cp, sizeof(cp));

                    // 1. Assemble view-space triangles on GPU
                    [tbl setAddress:s.vtx_pool.gpuAddress atIndex:0];
                    [tbl setAddress:s.idx_buf.gpuAddress atIndex:1];
                    [tbl setAddress:s.batch_buf.gpuAddress atIndex:2];
                    [tbl setAddress:s.tri_buf.gpuAddress atIndex:3];
                    [tbl setAddress:asm_addr atIndex:4];
                    [enc4 setComputePipelineState:pso_assemble];
                    [enc4 setArgumentTable:tbl];
                    [enc4 dispatchThreadgroups:MTLSizeMake((tris + 63u) / 64u, 1, 1)
                         threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];

                    // 2. Build BLAS on GPU
                    [enc4 barrierAfterEncoderStages:MTLStageDispatch
                                beforeEncoderStages:MTLStageAccelerationStructure
                                  visibilityOptions:MTL4VisibilityOptionDevice];
                    MTL4AccelerationStructureTriangleGeometryDescriptor* gdesc =
                        [[MTL4AccelerationStructureTriangleGeometryDescriptor alloc] init];
                    gdesc.vertexBuffer =
                        MTL4BufferRangeMake(s.tri_buf.gpuAddress,
                                            static_cast<u64>(tris) * 3ULL * sizeof(f32) * 3ULL);
                    gdesc.vertexStride = sizeof(f32) * 3u;
                    gdesc.vertexFormat = MTLAttributeFormatFloat3;
                    gdesc.triangleCount = tris;
                    gdesc.opaque = YES;
                    MTL4PrimitiveAccelerationStructureDescriptor* pdesc =
                        [[MTL4PrimitiveAccelerationStructureDescriptor alloc] init];
                    pdesc.geometryDescriptors = @[ gdesc ];
                    pdesc.usage = MTLAccelerationStructureUsagePreferFastBuild;
                    [enc4 buildAccelerationStructure:s.blas
                                          descriptor:pdesc
                                       scratchBuffer:MTL4BufferRangeMake(s.scratch_buf.gpuAddress,
                                                                         s.scratch_buf.length)];
                    const auto t1 = std::chrono::steady_clock::now();
                    build_us = static_cast<u32>(
                        std::chrono::duration_cast<std::chrono::microseconds>(t1 - t0).count());

                    // 3. Half-res hardware ray trace
                    [enc4 barrierAfterEncoderStages:MTLStageAccelerationStructure
                                beforeEncoderStages:MTLStageDispatch
                                  visibilityOptions:MTL4VisibilityOptionDevice];
                    [tbl setAddress:tr_addr atIndex:0];
                    [tbl setResource:s.blas.gpuResourceID atBufferIndex:1];
                    [tbl setTexture:gbuf_pos.gpuResourceID atIndex:0];
                    [tbl setTexture:gbuf_norm.gpuResourceID atIndex:1];
                    [tbl setTexture:target_color_tex.gpuResourceID atIndex:2];
                    [tbl setTexture:rt_raw_tex.gpuResourceID atIndex:3];
                    [tbl setTexture:refl_tex.gpuResourceID atIndex:4];
                    [enc4 setComputePipelineState:pso_trace];
                    [enc4 setArgumentTable:tbl];
                    [enc4 dispatchThreadgroups:MTLSizeMake((hw + 7u) / 8u, (hh + 7u) / 8u, 1)
                         threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

                    // 4. 2-pass A-Trous bilateral denoise (skipped in Debug mode 3)
                    id<MTLTexture> final_rt_tex = rt_raw_tex;
                    if (eff_mode != 3u) {
                        [enc4 barrierAfterEncoderStages:MTLStageDispatch
                                    beforeEncoderStages:MTLStageDispatch
                                      visibilityOptions:MTL4VisibilityOptionDevice];
                        [tbl setAddress:dn1_addr atIndex:0];
                        [tbl setTexture:rt_raw_tex.gpuResourceID atIndex:0];
                        [tbl setTexture:gbuf_pos.gpuResourceID atIndex:1];
                        [tbl setTexture:gbuf_norm.gpuResourceID atIndex:2];
                        [tbl setTexture:rt_tmp_tex.gpuResourceID atIndex:3];
                        [enc4 setComputePipelineState:pso_denoise];
                        [enc4 dispatchThreadgroups:MTLSizeMake((hw + 7u) / 8u, (hh + 7u) / 8u, 1)
                             threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

                        [enc4 barrierAfterEncoderStages:MTLStageDispatch
                                    beforeEncoderStages:MTLStageDispatch
                                      visibilityOptions:MTL4VisibilityOptionDevice];
                        [tbl setAddress:dn2_addr atIndex:0];
                        [tbl setTexture:rt_tmp_tex.gpuResourceID atIndex:0];
                        [tbl setTexture:rt_raw_tex.gpuResourceID atIndex:3];
                        [enc4 dispatchThreadgroups:MTLSizeMake((hw + 7u) / 8u, (hh + 7u) / 8u, 1)
                             threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                        final_rt_tex = rt_raw_tex;
                    }
                    scheduler.EndComputeOrBlit4(enc4);

                    // 5. Full-res TBDR framebuffer-fetch composite (no ShaderWrite required)
                    id cb4 = scheduler.CommandBuffer4();
                    id<MTL4ArgumentTable> ftbl = (id<MTL4ArgumentTable>)fs_arg_table4;
                    if (cb4 && ftbl && pso_composite_render) {
                        MTL4RenderPassDescriptor* rdesc4 = [[MTL4RenderPassDescriptor alloc] init];
                        rdesc4.colorAttachments[0].texture = target_color_tex;
                        rdesc4.colorAttachments[0].level = 0;
                        rdesc4.colorAttachments[0].slice = 0;
                        rdesc4.colorAttachments[0].loadAction = MTLLoadActionLoad;
                        rdesc4.colorAttachments[0].storeAction = MTLStoreActionStore;
                        id<MTL4RenderCommandEncoder> renc4 =
                            [(id<MTL4CommandBuffer>)cb4 renderCommandEncoderWithDescriptor:rdesc4];
                        if (renc4) {
                            renc4.label = @"AzaharMetal.RT.Composite4";
                            [renc4 barrierAfterQueueStages:(MTLStageDispatch |
                                                            MTLStageAccelerationStructure)
                                              beforeStages:MTLStageFragment
                                         visibilityOptions:MTL4VisibilityOptionDevice];
                            [ftbl setAddress:cp_addr atIndex:0];
                            [ftbl setTexture:gbuf_pos.gpuResourceID atIndex:0];
                            [ftbl setTexture:gbuf_norm.gpuResourceID atIndex:1];
                            [ftbl setTexture:final_rt_tex.gpuResourceID atIndex:2];
                            [ftbl setTexture:refl_tex.gpuResourceID atIndex:3];
                            [renc4 setArgumentTable:ftbl atStages:MTLRenderStageFragment];
                            [renc4 setRenderPipelineState:pso_composite_render];
                            [renc4 drawPrimitives:MTLPrimitiveTypeTriangle
                                      vertexStart:0
                                      vertexCount:3
                                    instanceCount:1];
                            [renc4 endEncoding];
                            scheduler.MarkRenderWrite4();
                        }
                    }
                    const auto t2 = std::chrono::steady_clock::now();
                    trace_us = static_cast<u32>(
                        std::chrono::duration_cast<std::chrono::microseconds>(t2 - t1).count());
                    s.gpu_tick = scheduler.CurrentTick();
                } else {
                    scheduler.EndComputeOrBlit4(enc4);
                }
            }
#endif
        } else {
            id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
            if (!cmd) return;
            const auto t0 = std::chrono::steady_clock::now();
            // 1. Assemble triangles
            id<MTLComputeCommandEncoder> cenc = [cmd computeCommandEncoder];
            cenc.label = @"AzaharMetal.RT.Assemble";
            [cenc setComputePipelineState:pso_assemble];
            [cenc setBuffer:s.vtx_pool offset:0 atIndex:0];
            [cenc setBuffer:s.idx_buf offset:0 atIndex:1];
            [cenc setBuffer:s.batch_buf offset:0 atIndex:2];
            [cenc setBuffer:s.tri_buf offset:0 atIndex:3];
            [cenc setBytes:&asm_p length:sizeof(asm_p) atIndex:4];
            [cenc dispatchThreadgroups:MTLSizeMake((tris + 63u) / 64u, 1, 1)
                 threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
            [cenc endEncoding];

            // 2. Build BLAS (Metal 3 encoder fallback)
            id<MTLAccelerationStructureCommandEncoder> aenc =
                [cmd accelerationStructureCommandEncoder];
            aenc.label = @"AzaharMetal.RT.BuildBLAS";
            MTLAccelerationStructureTriangleGeometryDescriptor* gdesc =
                [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
            gdesc.vertexBuffer = s.tri_buf;
            gdesc.vertexBufferOffset = 0;
            gdesc.vertexStride = sizeof(f32) * 3u;
            gdesc.triangleCount = tris;
            gdesc.opaque = YES;
            MTLPrimitiveAccelerationStructureDescriptor* pdesc =
                [MTLPrimitiveAccelerationStructureDescriptor descriptor];
            pdesc.geometryDescriptors = @[ gdesc ];
            pdesc.usage = MTLAccelerationStructureUsagePreferFastBuild;
            [aenc buildAccelerationStructure:s.blas
                                  descriptor:pdesc
                               scratchBuffer:s.scratch_buf
                         scratchBufferOffset:0];
            [aenc endEncoding];
            const auto t1 = std::chrono::steady_clock::now();
            build_us = static_cast<u32>(
                std::chrono::duration_cast<std::chrono::microseconds>(t1 - t0).count());

            // 3. Trace + Denoise + Composite
            id<MTLComputeCommandEncoder> tenc = [cmd computeCommandEncoder];
            tenc.label = @"AzaharMetal.RT.TraceComposite";
            [tenc setComputePipelineState:pso_trace];
            [tenc setBytes:&tr_p length:sizeof(tr_p) atIndex:0];
            [tenc setAccelerationStructure:s.blas atBufferIndex:1];
            [tenc setTexture:gbuf_pos atIndex:0];
            [tenc setTexture:gbuf_norm atIndex:1];
            [tenc setTexture:target_color_tex atIndex:2];
            [tenc setTexture:rt_raw_tex atIndex:3];
            [tenc setTexture:refl_tex atIndex:4];
            [tenc dispatchThreadgroups:MTLSizeMake((hw + 7u) / 8u, (hh + 7u) / 8u, 1)
                 threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

            id<MTLTexture> final_rt_tex = rt_raw_tex;
            if (eff_mode != 3u) {
                [tenc setComputePipelineState:pso_denoise];
                [tenc setBytes:&dn1 length:sizeof(dn1) atIndex:0];
                [tenc setTexture:rt_raw_tex atIndex:0];
                [tenc setTexture:gbuf_pos atIndex:1];
                [tenc setTexture:gbuf_norm atIndex:2];
                [tenc setTexture:rt_tmp_tex atIndex:3];
                [tenc dispatchThreadgroups:MTLSizeMake((hw + 7u) / 8u, (hh + 7u) / 8u, 1)
                     threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

                [tenc setBytes:&dn2 length:sizeof(dn2) atIndex:0];
                [tenc setTexture:rt_tmp_tex atIndex:0];
                [tenc setTexture:rt_raw_tex atIndex:3];
                [tenc dispatchThreadgroups:MTLSizeMake((hw + 7u) / 8u, (hh + 7u) / 8u, 1)
                     threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                final_rt_tex = rt_raw_tex;
            }
            [tenc endEncoding];

            // 4. Full-res TBDR framebuffer-fetch composite (no ShaderWrite required)
            if (pso_composite_render) {
                MTLRenderPassDescriptor* rdesc = [MTLRenderPassDescriptor renderPassDescriptor];
                rdesc.colorAttachments[0].texture = target_color_tex;
                rdesc.colorAttachments[0].level = 0;
                rdesc.colorAttachments[0].slice = 0;
                rdesc.colorAttachments[0].loadAction = MTLLoadActionLoad;
                rdesc.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> renc = [cmd renderCommandEncoderWithDescriptor:rdesc];
                if (renc) {
                    renc.label = @"AzaharMetal.RT.Composite";
                    [renc setRenderPipelineState:pso_composite_render];
                    [renc setFragmentBytes:&cp length:sizeof(cp) atIndex:0];
                    [renc setFragmentTexture:gbuf_pos atIndex:0];
                    [renc setFragmentTexture:gbuf_norm atIndex:1];
                    [renc setFragmentTexture:final_rt_tex atIndex:2];
                    [renc setFragmentTexture:refl_tex atIndex:3];
                    [renc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    [renc endEncoding];
                }
            }
            const auto t2 = std::chrono::steady_clock::now();
            trace_us = static_cast<u32>(
                std::chrono::duration_cast<std::chrono::microseconds>(t2 - t1).count());
            scheduler.NoteNonPassCommand();
            s.gpu_tick = scheduler.CurrentTick();
        }
    }

    PublishMetrics(tris, batches, build_us, trace_us, thermal_level);
}

} // namespace Metal
