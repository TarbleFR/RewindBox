// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <pthread.h>
#include <thread>
#include <unordered_set>
#include <fmt/format.h>

#include "common/alignment.h"
#include "common/logging/log.h"
#include "common/scope_exit.h"
#include "video_core/pica/regs_internal.h"
#include "video_core/pica/shader_setup.h"
#include "video_core/renderer_metal/msl_fs_shader_gen.h"
#include "video_core/renderer_metal/msl_shader_gen.h"
#include "video_core/renderer_metal/mtl_common.h"
#include "video_core/renderer_metal/mtl_instance.h"
#include "video_core/renderer_metal/mtl_pipeline_cache.h"
#include "video_core/renderer_metal/mtl_render_manager.h"
#include "video_core/renderer_metal/mtl_scheduler.h"
#include "video_core/renderer_metal/pica_to_mtl.h"

namespace Metal {

namespace {

using Pica::Shader::FSConfig;
using Pica::Shader::Generator::AttribLoadFlags;
using Pica::Shader::Generator::ExtraVSConfig;
using Pica::Shader::Generator::PicaVSConfig;

u64 HashBytes(const void* data, std::size_t size, u64 seed = 14695981039346656037ULL) noexcept {
    const auto* bytes = static_cast<const u8*>(data);
    u64 h = seed;
    for (std::size_t i = 0; i < size; ++i) {
        h ^= static_cast<u64>(bytes[i]);
        h *= 1099511628211ULL;
    }
    return h;
}

void SetWorkerQoS(qos_class_t qos) noexcept {
    thread_local qos_class_t cur_qos = QOS_CLASS_UNSPECIFIED;
    if (cur_qos != qos) {
        pthread_set_qos_class_self_np(qos, 0);
        cur_qos = qos;
    }
}

u16 ComputeFsDiagBits(const FSConfig& config) noexcept {
    using TexturingRegs = Pica::TexturingRegs;
    using RasterizerRegs = Pica::RasterizerRegs;
    using Op = TexturingRegs::TevStageConfig::Operation;
    using Src = TexturingRegs::TevStageConfig::Source;
    using AMod = TexturingRegs::TevStageConfig::AlphaModifier;

    u16 bits = 0u;
    if (config.framebuffer.depthmap_enable == RasterizerRegs::DepthBuffering::WBuffering) {
        bits |= PicaFsDiagBit::WBuf;
    }
    if (config.texture.fog_mode == TexturingRegs::FogMode::Gas) {
        bits |= PicaFsDiagBit::Gas;
    }
    if (config.framebuffer.color_out_unused.Value() != 0) {
        return bits;
    }
    if (config.proctex.enable) {
        bits |= PicaFsDiagBit::ProcTex;
    }
    if (config.texture.fog_mode == TexturingRegs::FogMode::Fog) {
        bits |= PicaFsDiagBit::Fog;
    }
    if (config.lighting.enable) {
        const u32 light_count = std::min<u32>(
            static_cast<u32>(config.lighting.src_num),
            static_cast<u32>(std::size(config.lighting.lights)));
        for (u32 li = 0; li < light_count; ++li) {
            if (config.lighting.lights[li].two_sided_diffuse != 0) {
                bits |= PicaFsDiagBit::TwoSidedLit;
                break;
            }
        }
    }
    for (u32 i = 0; i < config.texture.tev_stages.size(); ++i) {
        const TexturingRegs::TevStageConfig stage = config.texture.tev_stages[i];
        if (stage.color_op == Op::Dot3_RGBA) {
            continue;
        }
        if (i > 0 && stage.alpha_op == Op::Replace && stage.alpha_source1 == Src::Previous &&
            stage.alpha_modifier1 == AMod::SourceAlpha && stage.GetAlphaMultiplier() == 1) {
            continue;
        }
        u32 n = 1u;
        const Op aop = stage.alpha_op;
        switch (aop) {
        case Op::Replace:
            n = 1u;
            break;
        case Op::Modulate:
        case Op::Add:
        case Op::AddSigned:
        case Op::Subtract:
        case Op::Dot3_RGB:
        case Op::Dot3_RGBA:
            n = 2u;
            break;
        case Op::Lerp:
        case Op::MultiplyThenAdd:
        case Op::AddThenMultiply:
            n = 3u;
            break;
        default:
            n = 1u;
            break;
        }
        const Src asrcs[3] = {stage.alpha_source1, stage.alpha_source2, stage.alpha_source3};
        const AMod amods[3] = {stage.alpha_modifier1, stage.alpha_modifier2, stage.alpha_modifier3};
        bool found = false;
        for (u32 k = 0; k < n; ++k) {
            const Src raw = asrcs[k];
            const Src eff = (i == 0 && raw == Src::Previous) ? stage.alpha_source3.Value() : raw;
            if ((eff == Src::Previous || eff == Src::PreviousBuffer) &&
                amods[k] != AMod::SourceAlpha && amods[k] != AMod::OneMinusSourceAlpha) {
                bits |= PicaFsDiagBit::TevPrevRgbToA;
                found = true;
                break;
            }
        }
        if (found) {
            break;
        }
    }
    return bits;
}

void EnsureWorkerUserInitiatedQoS() noexcept {
    SetWorkerQoS(QOS_CLASS_USER_INITIATED);
}

void EnsureWorkerUtilityQoS() noexcept {
    // Keep async shader builds and binary archive serialization on utility QoS so they
    // do not contend with AzaharMetal.Emu P-cores.
    SetWorkerQoS(QOS_CLASS_UTILITY);
}

constexpr bool IsRgbOnlyColorFormat(VideoCore::PixelFormat fmt) noexcept {
    return fmt == VideoCore::PixelFormat::RGB565 || fmt == VideoCore::PixelFormat::RGB8;
}

void CanonicalizePipelineState(StaticPipelineInfo& st) noexcept {
    if (st.is_shadow_rendering) {
        st.blending = BlendingState{};
        return;
    }
    using BF = Pica::FramebufferRegs::BlendFactor;
    using BE = Pica::FramebufferRegs::BlendEquation;
    using LO = Pica::FramebufferRegs::LogicOp;

    if (st.blending.blend_enable == 0 && st.blending.logic_op == LO::NoOp) {
        st.blending.color_write_mask = 0;
    }
    if (IsRgbOnlyColorFormat(st.attachments.color)) {
        st.blending.color_write_mask &= 0x7u;
    }
    if (st.blending.blend_enable != 0) {
        if (st.blending.rgb_blend_emulation == 0 &&
            (st.blending.color_blend_eq == BE::Add ||
             st.blending.color_blend_eq == BE::ReverseSubtract) &&
            st.blending.src_color_blend_factor == BF::Zero &&
            st.blending.dst_color_blend_factor == BF::One) {
            st.blending.color_write_mask &= ~0x7u;
        }
        if (st.blending.alpha_blend_emulation == 0 &&
            (st.blending.alpha_blend_eq == BE::Add ||
             st.blending.alpha_blend_eq == BE::ReverseSubtract) &&
            st.blending.src_alpha_blend_factor == BF::Zero &&
            st.blending.dst_alpha_blend_factor == BF::One) {
            st.blending.color_write_mask &= ~0x8u;
        }
    }
    if (st.blending.color_write_mask == 0) {
        st.blending.blend_enable = 0;
    } else if (st.blending.blend_enable != 0) {
        // Collapse hardware no-op blends on all written channels (Add/Subtract(One, Zero),
        // ignoring channels masked out by color_write_mask such as alpha on RGB8/RGB565 or pmask)
        // into blendingEnabled=NO so Apple Silicon TBDR HSR stays enabled on opaque draws and
        // identical opaque PSOs unify!
        const u16 mask = st.blending.color_write_mask;
        const bool rgb_written = (mask & 0x7u) != 0u;
        const bool alpha_written = (mask & 0x8u) != 0u;
        const bool rgb_noop =
            !rgb_written ||
            (st.blending.rgb_blend_emulation == 0 &&
             (st.blending.color_blend_eq == BE::Add ||
              st.blending.color_blend_eq == BE::Subtract) &&
             st.blending.src_color_blend_factor == BF::One &&
             st.blending.dst_color_blend_factor == BF::Zero);
        const bool alpha_noop =
            !alpha_written ||
            (st.blending.alpha_blend_emulation == 0 &&
             (st.blending.alpha_blend_eq == BE::Add ||
              st.blending.alpha_blend_eq == BE::Subtract) &&
             st.blending.src_alpha_blend_factor == BF::One &&
             st.blending.dst_alpha_blend_factor == BF::Zero);
        if (rgb_noop && alpha_noop) {
            st.blending.blend_enable = 0;
        }
    }

    if (st.blending.blend_enable != 0 &&
        (st.blending.rgb_blend_emulation != 0 || st.blending.alpha_blend_emulation != 0)) {
        // Min/Max framebuffer-fetch shaders emulate BOTH RGB & Alpha channels in MSL via
        // [[color(0)]]: disable fixed-function blending on the Metal PSO and unify keys.
        st.blending.blend_enable = 0;
    }

    // LogicOp is emulated inside the fragment shader (captured by fs_hash); only NoOp affects
    // color_write_mask above, so normalize it out of the PSO key.
    st.blending.logic_op = LO::Copy;
    if (st.blending.blend_enable == 0) {
        st.blending.value = 0;
    }
}

constexpr MTLBlendFactor SanitizeDestBlendFactor(MTLBlendFactor f) noexcept {
    // Metal validates/forbids MTLBlendFactorSourceAlphaSaturated as a destination blend factor.
    return (f == MTLBlendFactorSourceAlphaSaturated) ? MTLBlendFactorOne : f;
}

constexpr u32 kManifestMagic = 0x504D4252u; // "RBMP"
constexpr u32 kManifestVersion = 23u;
constexpr u32 kMaxManifestVs = 4096u;
constexpr u32 kMaxManifestFs = 8192u;
constexpr u32 kMaxManifestPso = 16384u;
constexpr u32 kMaxManifestMslBytes = 512u * 1024u;

// Runtime-compiled MSL 3.0 trivial vertex shader so pipelines pairing guest_trivial_vs_main with
// runtime-generated guest_fs_main can serialize cleanly into MTLBinaryArchive on iOS (mixing an
// offline default.metallib vertex stage with a runtime source fragment stage triggers iOS Metal
// binary archive error "missing 'vertex' stage in pipeline").
constexpr const char* kTrivialVertexShaderMSL = R"MSL(
#include <metal_stdlib>
using namespace metal;

struct MetalVSUniformData {
    uint32_t enable_clip1;
    uint32_t flip_viewport;
    float depth_scale;
    float depth_offset;
    float4 clip_coef;
    uint32_t depth_map;
    uint32_t pad0;
    uint32_t pad1;
    uint32_t pad2;
};

struct GuestTrivialVertexIn {
    float4 position [[attribute(0)]];
    float4 color [[attribute(1)]];
    float2 texcoord0 [[attribute(2)]];
    float2 texcoord1 [[attribute(3)]];
    float2 texcoord2 [[attribute(4)]];
    float texcoord0_w [[attribute(5)]];
    float4 normquat [[attribute(6)]];
    float3 view [[attribute(7)]];
};

struct GuestStageOut {
    float4 position [[position, invariant]];
    float clip_distance [[clip_distance]][3];
    half4 primary_color [[user(locn0)]];
    float2 texcoord0 [[user(locn1)]];
    float2 texcoord1 [[user(locn2)]];
    float2 texcoord2 [[user(locn3)]];
    float texcoord0_w [[user(locn4)]];
    float4 normquat [[user(locn5)]];
    float3 view [[user(locn6)]];
};

static inline float4 SanitizePicaVertex(float4 vtx_pos) {
    float ndc_z = vtx_pos.z / vtx_pos.w;
    if (ndc_z > 0.0f && ndc_z < 0.000001f) {
        vtx_pos.z = 0.0f;
    }
    if (ndc_z < -1.0f && ndc_z > -1.00001f) {
        vtx_pos.z = -vtx_pos.w;
    }
    return vtx_pos;
}

vertex GuestStageOut guest_trivial_vs_main(
    GuestTrivialVertexIn in [[stage_in]],
    constant MetalVSUniformData& vs_data [[buffer(1)]]) {
    GuestStageOut out;
    out.primary_color = half4(in.color);
    out.texcoord0 = in.texcoord0;
    out.texcoord1 = in.texcoord1;
    out.texcoord2 = in.texcoord2;
    out.texcoord0_w = in.texcoord0_w;
    out.normquat = in.normquat;
    out.view = in.view;

    float4 vtx_pos = SanitizePicaVertex(in.position);
    float out_y = vs_data.flip_viewport ? vtx_pos.y : -vtx_pos.y;
    float out_z = vs_data.depth_map
                      ? (vtx_pos.z * vs_data.depth_scale + vtx_pos.w * vs_data.depth_offset)
                      : -vtx_pos.z;
    out.position = float4(vtx_pos.x, out_y, out_z, vtx_pos.w);
    out.clip_distance[0] = -vtx_pos.z;
    out.clip_distance[1] = vs_data.enable_clip1 ? dot(vs_data.clip_coef, vtx_pos) : 0.0f;
    out.clip_distance[2] = vs_data.depth_map ? (vtx_pos.z + vtx_pos.w) : 1.0f;
    return out;
}
)MSL";

template <typename T>
void WritePod(std::ofstream& out, const T& value) {
    out.write(reinterpret_cast<const char*>(&value), sizeof(T));
}

template <typename T>
bool ReadPod(std::ifstream& in, T& value) {
    return static_cast<bool>(in.read(reinterpret_cast<char*>(&value), sizeof(T)));
}

void WriteString(std::ofstream& out, const std::string& s) {
    const u32 len = static_cast<u32>(s.size());
    WritePod(out, len);
    if (len > 0) {
        out.write(s.data(), len);
    }
}

bool ReadString(std::ifstream& in, std::string& s, u32 max_len) {
    u32 len = 0;
    if (!ReadPod(in, len) || len > max_len) {
        return false;
    }
    s.resize(len);
    if (len > 0 && !in.read(s.data(), len)) {
        return false;
    }
    return true;
}

} // namespace

// ============================================================================
// MetalWorkerPool (4 MiB iOS pthread stack + QOS_CLASS_UTILITY + exception isolation)
// ============================================================================

MetalWorkerPool::MetalWorkerPool(std::size_t num_workers, std::string name,
                                 std::size_t stack_bytes)
    : pool_name{std::move(name)} {
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    if (stack_bytes >= 64u * 1024u) {
        pthread_attr_setstacksize(&attr, stack_bytes);
    }
    threads.reserve(num_workers);
    for (std::size_t i = 0; i < num_workers; ++i) {
        pthread_t tid{};
        int rc = pthread_create(&tid, &attr, &MetalWorkerPool::WorkerEntry, this);
        if (rc != 0) {
            rc = pthread_create(&tid, nullptr, &MetalWorkerPool::WorkerEntry, this);
        }
        if (rc == 0) {
            threads.push_back(tid);
        } else {
            LOG_ERROR(Render, "MetalWorkerPool '{}': pthread_create failed ({})", pool_name, rc);
        }
    }
    pthread_attr_destroy(&attr);
}

MetalWorkerPool::~MetalWorkerPool() {
    {
        std::scoped_lock lk{queue_mutex};
        stop = true;
    }
    work_cv.notify_all();
    for (pthread_t tid : threads) {
        pthread_join(tid, nullptr);
    }
    threads.clear();
}

void MetalWorkerPool::EnqueueTask(std::deque<std::function<void()>>& target_queue,
                                  std::function<void()> task) {
    if (!task) return;
    if (threads.empty()) {
        @autoreleasepool {
            @try {
                try {
                    task();
                } catch (const std::exception& e) {
                    LOG_ERROR(Render, "MetalWorkerPool '{}' inline C++ exception: {}", pool_name,
                              e.what());
                } catch (...) {
                    LOG_ERROR(Render, "MetalWorkerPool '{}' inline unknown exception", pool_name);
                }
            } @catch (NSException* ex) {
                LOG_ERROR(Render, "MetalWorkerPool '{}' inline NSException {}: {}", pool_name,
                          ex.name ? ex.name.UTF8String : "unknown",
                          ex.reason ? ex.reason.UTF8String : "unknown");
            }
        }
        return;
    }
    {
        std::scoped_lock lk{queue_mutex};
        if (stop) return;
        target_queue.push_back(std::move(task));
    }
    work_cv.notify_one();
}

void MetalWorkerPool::QueueWork(std::function<void()> task) {
    EnqueueTask(high_queue, std::move(task));
}

void MetalWorkerPool::QueueLowPriority(std::function<void()> task) {
    EnqueueTask(low_queue, std::move(task));
}

void MetalWorkerPool::WaitForRequests() {
    std::unique_lock lk{queue_mutex};
    idle_cv.wait(lk, [this] {
        return high_queue.empty() && low_queue.empty() && active_tasks == 0;
    });
}

bool MetalWorkerPool::IsIdle() const {
    std::scoped_lock lk{queue_mutex};
    return high_queue.empty() && low_queue.empty() && active_tasks == 0;
}

void* MetalWorkerPool::WorkerEntry(void* arg) {
    static_cast<MetalWorkerPool*>(arg)->WorkerLoop();
    return nullptr;
}

void MetalWorkerPool::WorkerLoop() {
    pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    if (!pool_name.empty()) {
        pthread_setname_np(pool_name.c_str());
    }
    for (;;) {
        std::function<void()> task;
        bool is_low = false;
        {
            std::unique_lock lk{queue_mutex};
            work_cv.wait(lk, [this] {
                return stop || !high_queue.empty() ||
                       (!low_queue.empty() && active_low_tasks < 2);
            });
            if (!high_queue.empty()) {
                task = std::move(high_queue.front());
                high_queue.pop_front();
            } else if (!low_queue.empty() && active_low_tasks < 2) {
                task = std::move(low_queue.front());
                low_queue.pop_front();
                is_low = true;
                ++active_low_tasks;
            } else {
                if (stop) {
                    break;
                }
                continue;
            }
            ++active_tasks;
        }
        @autoreleasepool {
            @try {
                try {
                    if (task) {
                        task();
                    }
                } catch (const std::exception& e) {
                    LOG_ERROR(Render, "MetalWorkerPool '{}' C++ exception: {}", pool_name,
                              e.what());
                } catch (...) {
                    LOG_ERROR(Render, "MetalWorkerPool '{}' unknown C++ exception", pool_name);
                }
            } @catch (NSException* ex) {
                LOG_ERROR(Render, "MetalWorkerPool '{}' NSException {}: {}", pool_name,
                          ex.name ? ex.name.UTF8String : "unknown",
                          ex.reason ? ex.reason.UTF8String : "unknown");
            }
            // Release captured ObjC ARC objects before signaling idle to WaitForRequests().
            task = {};
        }
        {
            std::scoped_lock lk{queue_mutex};
            --active_tasks;
            if (is_low) {
                --active_low_tasks;
                if (!low_queue.empty()) {
                    work_cv.notify_one();
                }
            }
            if (high_queue.empty() && low_queue.empty() && active_tasks == 0) {
                idle_cv.notify_all();
            }
        }
    }
}

PipelineCache::PipelineCache(const Instance& instance_, Scheduler& scheduler_,
                             RenderManager& renderpass_cache_)
    : instance{instance_}, scheduler{scheduler_}, renderpass_cache{renderpass_cache_},
      archive_worker{1, "AzaharMetal.Archive", 4u * 1024u * 1024u},
      workers{3, "AzaharMetal.PSO", 4u * 1024u * 1024u} {
    profile.has_separable_shaders = false;
    profile.has_clip_planes = true;
    profile.has_geometry_shader = false;
    profile.has_custom_border_color = false;
    profile.has_fragment_shader_interlock = true;
    profile.has_fragment_shader_barycentric = false;
    profile.has_gl_ext_framebuffer_fetch = instance.SupportsFramebufferFetch();
    profile.has_blend_minmax_factor = false;
    profile.has_minus_one_to_one_range = false;
    profile.has_logic_op = false;
    profile.vk_depth_map_in_vs = true;
    profile.vk_shader_float16 = true;
    // Metal MTLBlendOperationMin/Max ignore blend factors identically to VK_BLEND_OP_MIN/MAX,
    // so (One, One) min/max blends run natively in hardware without framebuffer fetch.
    profile.is_vulkan = true;

    @autoreleasepool {
        if (instance.IsMetal4Active()) {
            NSString* src = [NSString stringWithUTF8String:kTrivialVertexShaderMSL];
            NSError* err = nil;
            trivial_vs_lib = CompileLibrary4(src, true, &err, false, true);
            if (trivial_vs_lib) {
                trivial_vs_archivable = true;
            } else if (err) {
                LOG_WARNING(Render, "Metal 4: runtime trivial VS compile failed, falling back: {}",
                            err.localizedDescription ? err.localizedDescription.UTF8String
                                                     : "unknown");
            }
        } else if (id<MTLDevice> dev = instance.GetDevice()) {
            MTLCompileOptions* opts = [[MTLCompileOptions alloc] init];
            opts.languageVersion = MTLLanguageVersion3_0;
            opts.fastMathEnabled = NO;
            opts.preserveInvariance = YES;
            NSString* src = [NSString stringWithUTF8String:kTrivialVertexShaderMSL];
            NSError* err = nil;
            @try {
                id<MTLLibrary> trivial_lib = [dev newLibraryWithSource:src options:opts error:&err];
                if (trivial_lib) {
                    trivial_vs_lib = trivial_lib;
                    trivial_vs_fn = [trivial_lib newFunctionWithName:@"guest_trivial_vs_main"];
                    trivial_vs_archivable = (trivial_vs_fn != nil);
                }
            } @catch (NSException* ex) {
                trivial_vs_lib = nil;
                trivial_vs_fn = nil;
                trivial_vs_archivable = false;
                instance.EmitDiagnostic(
                    "rb-metal",
                    std::string("metal_nsexception op=compile_trivial_vs name=") +
                        (ex.name ? ex.name.UTF8String : "unknown") + " reason=" +
                        (ex.reason ? ex.reason.UTF8String : "unknown"));
            }
            if (!trivial_vs_fn && err) {
                LOG_WARNING(Render, "Metal: runtime trivial VS compile failed, falling back: {}",
                            err.localizedDescription ? err.localizedDescription.UTF8String
                                                     : "unknown");
            }
        }
        id<MTLLibrary> lib = instance.GetDefaultLibrary();
        if (lib) {
            if (!trivial_vs_lib) {
                trivial_vs_lib = lib;
                trivial_vs_archivable = false;
            }
            if (!trivial_vs_fn && !instance.IsMetal4Active()) {
                trivial_vs_fn = [lib newFunctionWithName:@"guest_trivial_vs_main"];
                trivial_vs_archivable = false;
            }
            fallback_fs_fn = [lib newFunctionWithName:@"guest_fs_fallback_main"];
            fallback_fs_notex_fn = [lib newFunctionWithName:@"guest_fs_fallback_notex_main"];
            fallback_fs_opaque_fn = [lib newFunctionWithName:@"guest_fs_fallback_opaque_main"];
            fallback_fs_notex_opaque_fn =
                [lib newFunctionWithName:@"guest_fs_fallback_notex_opaque_main"];
            fallback_fs_lit_fn = [lib newFunctionWithName:@"guest_fs_fallback_lit_main"];
            fallback_fs_lit_opaque_fn =
                [lib newFunctionWithName:@"guest_fs_fallback_lit_opaque_main"];
            fallback_fs_lit_tex1_fn = [lib newFunctionWithName:@"guest_fs_fallback_lit_tex1_main"];
            fallback_fs_lit_tex1_opaque_fn =
                [lib newFunctionWithName:@"guest_fs_fallback_lit_tex1_opaque_main"];
            fallback_fs_lit_notex_fn =
                [lib newFunctionWithName:@"guest_fs_fallback_lit_notex_main"];
            fallback_fs_lit_notex_opaque_fn =
                [lib newFunctionWithName:@"guest_fs_fallback_lit_notex_opaque_main"];
        }
    }
}

PipelineCache::~PipelineCache() {
    stop_prewarm.store(true, std::memory_order_release);
    workers.WaitForRequests();
    SaveBinaryArchive();
    ClearMemoryCaches();
    @autoreleasepool {
        std::scoped_lock c4_lk{compile4_mutex, sync_compile4_mutex,
                               archive_lookup4_mutexes[0], archive_lookup4_mutexes[1],
                               archive_lookup4_mutexes[2], compile_lib4_mutexes[0],
                               compile_lib4_mutexes[1], compile_lib4_mutexes[2],
                               compile_lib4_mutexes[3]};
        std::unique_lock clk{serializer4_mutex};
        std::unique_lock lk{archive_mutex};
        read_archives4.clear();
        compiler4_capturing = nil;
        for (auto& c : compiler4_twins) {
            c = nil;
        }
        compiler4_sync = nil;
        for (auto& c : compiler4_libs) {
            c = nil;
        }
        serializer4 = nil;
        write_archive = nil;
        read_archives.clear();
        session_archive_descriptors.clear();
        trivial_vs_lib = nil;
        trivial_vs_fn = nil;
        fallback_fs_fn = nil;
        fallback_fs_notex_fn = nil;
        fallback_fs_opaque_fn = nil;
        fallback_fs_notex_opaque_fn = nil;
        fallback_fs_lit_fn = nil;
        fallback_fs_lit_opaque_fn = nil;
        fallback_fs_lit_tex1_fn = nil;
        fallback_fs_lit_tex1_opaque_fn = nil;
        fallback_fs_lit_notex_fn = nil;
        fallback_fs_lit_notex_opaque_fn = nil;
    }
}

void PipelineCache::SetCacheDirectory(std::string dir) {
    cache_dir = std::move(dir);
}

std::string PipelineCache::GetArchivePath() const {
    if (cache_dir.empty() || program_id == 0) {
        return {};
    }
    const NSOperatingSystemVersion os_ver = [[NSProcessInfo processInfo] operatingSystemVersion];
    if (instance.IsMetal4Active()) {
        return fmt::format("{}/{:016X}_{}_ios{}_{}_msl4_v12.mtl4archive", cache_dir, program_id,
                           instance.GetGPUFamilyName(), static_cast<long>(os_ver.majorVersion),
                           static_cast<long>(os_ver.minorVersion));
    }
    return fmt::format("{}/{:016X}_{}_ios{}_{}_msl3_v16.metallibarchive", cache_dir, program_id,
                       instance.GetGPUFamilyName(), static_cast<long>(os_ver.majorVersion),
                       static_cast<long>(os_ver.minorVersion));
}

std::string PipelineCache::GetDeltaArchivePath() const {
    const std::string arch = GetArchivePath();
    if (arch.empty()) {
        return {};
    }
    return arch + ".delta";
}

std::string PipelineCache::GetShardArchivePath(u32 shard_idx) const {
    const std::string arch = GetArchivePath();
    if (arch.empty()) {
        return {};
    }
    if (shard_idx == 0) {
        return arch;
    }
    return fmt::format("{}.s{}", arch, shard_idx);
}

std::string PipelineCache::GetManifestPath() const {
    const std::string arch = GetArchivePath();
    if (arch.empty()) {
        return {};
    }
    return arch + ".psomanifest";
}

NSArray<id<MTLBinaryArchive>>* PipelineCache::ActiveBinaryArchivesLocked() const {
    NSMutableArray<id<MTLBinaryArchive>>* list = [NSMutableArray array];
    if (write_archive) {
        [list addObject:write_archive];
    }
    for (id<MTLBinaryArchive> arch : read_archives) {
        if (arch) {
            [list addObject:arch];
        }
    }
    return list.count > 0 ? list : nil;
}

void PipelineCache::OpenBinaryArchive() {
    if (!instance.SupportsBinaryArchives()) return;
    const std::string base_path = GetArchivePath();
    if (base_path.empty()) return;

    stop_prewarm.store(true, std::memory_order_release);
    workers.WaitForRequests();
    archive_worker.WaitForRequests();
    stop_prewarm.store(false, std::memory_order_release);
    std::scoped_lock c4_lk{compile4_mutex, sync_compile4_mutex,
                           archive_lookup4_mutexes[0], archive_lookup4_mutexes[1],
                           archive_lookup4_mutexes[2], compile_lib4_mutexes[0],
                           compile_lib4_mutexes[1], compile_lib4_mutexes[2],
                           compile_lib4_mutexes[3]};
    std::unique_lock clk{serializer4_mutex};
    std::unique_lock lk{archive_mutex};
    @autoreleasepool {
        id<MTLDevice> dev = instance.GetDevice();
        if (!dev) return;

        std::error_code ec;
        std::filesystem::create_directories(cache_dir, ec);

        if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
            if (@available(iOS 26.0, *)) {
                const NSOperatingSystemVersion os_ver =
                    [[NSProcessInfo processInfo] operatingSystemVersion];
                for (u32 legacy_ver : {1u, 2u, 3u, 4u, 5u, 6u, 7u, 8u, 9u, 10u, 11u}) {
                    const std::string legacy_path = fmt::format(
                        "{}/{:016X}_{}_ios{}_{}_msl4_v{}.mtl4archive", cache_dir, program_id,
                        instance.GetGPUFamilyName(), static_cast<long>(os_ver.majorVersion),
                        static_cast<long>(os_ver.minorVersion), legacy_ver);
                    std::filesystem::remove(legacy_path, ec);
                    std::filesystem::remove(legacy_path + ".psomanifest", ec);
                    for (u32 idx = 1; idx < kMaxArchiveShards; ++idx) {
                        std::filesystem::remove(fmt::format("{}.s{}", legacy_path, idx), ec);
                    }
                }

                read_archives4.clear();
                archived_pso_keys.clear();
                session_captured_pso_keys4.clear();
                compiler4_capturing = nil;
                for (auto& c : compiler4_twins) {
                    c = nil;
                }
                compiler4_sync = nil;
                for (auto& c : compiler4_libs) {
                    c = nil;
                }
                serializer4 = nil;
                active_write_shard_path.clear();

                MTL4PipelineDataSetSerializerDescriptor* sdesc =
                    [[MTL4PipelineDataSetSerializerDescriptor alloc] init];
                sdesc.configuration = MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
                serializer4 = [dev newPipelineDataSetSerializerWithDescriptor:sdesc];

                // compiler4_twins, compiler4_sync, and compiler4_libs are allocated lazily on
                // first compile and reclaimed to nil once compilation bursts settle.
                NSError* cerr = nil;
                MTL4CompilerDescriptor* cap_desc = [[MTL4CompilerDescriptor alloc] init];
                cap_desc.label = @"AzaharMetal.PsoCaptureCompiler4";
                cap_desc.pipelineDataSetSerializer = (id<MTL4PipelineDataSetSerializer>)serializer4;
                compiler4_capturing = [dev newCompilerWithDescriptor:cap_desc error:&cerr];
                compiler4_arenas_dirty.store(false, std::memory_order_relaxed);
                idle_trim_frames = 0;

                u64 smallest_shard_bytes = ~u64{0};
                std::string smallest_shard_path = base_path;
                for (u32 idx = 0; idx < kMaxArchiveShards; ++idx) {
                    const std::string shard = GetShardArchivePath(idx);
                    NSString* nsPath = [NSString stringWithUTF8String:shard.c_str()];
                    if (![[NSFileManager defaultManager] fileExistsAtPath:nsPath]) {
                        if (active_write_shard_path.empty()) {
                            active_write_shard_path = shard;
                        }
                        continue;
                    }
                    u64 shard_bytes = 0;
                    const auto sz = std::filesystem::file_size(shard, ec);
                    if (!ec) {
                        shard_bytes = static_cast<u64>(sz);
                    }
                    NSURL* url = [NSURL fileURLWithPath:nsPath isDirectory:NO];
                    NSError* aerr = nil;
                    id<MTL4Archive> loaded = nil;
                    @try {
                        loaded = [dev newArchiveWithURL:url error:&aerr];
                    } @catch (NSException*) {
                        loaded = nil;
                    }
                    if (loaded) {
                        read_archives4.push_back(ReadArchive4Entry{shard, loaded});
                        if (shard_bytes < smallest_shard_bytes) {
                            smallest_shard_bytes = shard_bytes;
                            smallest_shard_path = shard;
                        }
                    } else {
                        std::filesystem::remove(shard, ec);
                        const char* emsg = aerr ? aerr.localizedDescription.UTF8String : "unknown";
                        LOG_WARNING(Render, "Metal 4: corrupted MTL4Archive removed ({}): {}",
                                    shard, emsg);
                        if (active_write_shard_path.empty()) {
                            active_write_shard_path = shard;
                        }
                    }
                }
                if (active_write_shard_path.empty()) {
                    active_write_shard_path = smallest_shard_path;
                }
                archive_dirty.store(false, std::memory_order_release);
                manifest_dirty.store(false, std::memory_order_release);
                archive_dirty_count.store(0, std::memory_order_release);
                last_observed_dirty_count = 0;
                last_saved_dirty_count = 0;
                frames_since_archive_add = 0;
                burst_frames_since_save = 0;
                LOG_INFO(Render, "Metal 4: MTL4Archive ready (read_shards={}, write_shard={})",
                         read_archives4.size(), active_write_shard_path);
                instance.EmitDiagnostic(
                    "rb-metal-cache",
                    fmt::format("open api=metal4 title={:016X} shards={}", program_id,
                                read_archives4.size()));
            }
#endif
            return;
        }

        read_archives.clear();
        write_archive = nil;
        session_archive_descriptors.clear();
        active_write_shard_path.clear();

        auto try_load_readonly = [&](const std::string& shard_path, u64& out_bytes) -> bool {
            out_bytes = 0;
            NSString* nsPath = [NSString stringWithUTF8String:shard_path.c_str()];
            if (![[NSFileManager defaultManager] fileExistsAtPath:nsPath]) {
                return false;
            }
            const auto sz = std::filesystem::file_size(shard_path, ec);
            if (!ec) {
                out_bytes = static_cast<u64>(sz);
            }
            MTLBinaryArchiveDescriptor* desc = [[MTLBinaryArchiveDescriptor alloc] init];
            desc.url = [NSURL fileURLWithPath:nsPath];
            NSError* err = nil;
            id<MTLBinaryArchive> loaded = nil;
            @try {
                loaded = [dev newBinaryArchiveWithDescriptor:desc error:&err];
            } @catch (NSException* ex) {
                loaded = nil;
                instance.EmitDiagnostic(
                    "rb-metal",
                    std::string("metal_nsexception op=open_archive name=") +
                        (ex.name ? ex.name.UTF8String : "unknown") + " reason=" +
                        (ex.reason ? ex.reason.UTF8String : "unknown"));
            }
            if (loaded) {
                read_archives.push_back(loaded);
                return true;
            }
            const char* err_desc = err ? err.localizedDescription.UTF8String : "unknown";
            LOG_WARNING(Render, "Metal: failed opening shard MTLBinaryArchive {}: {}", shard_path,
                        err_desc);
            instance.EmitDiagnostic("rb-metal",
                                    std::string("binary_archive open_failed err=") + err_desc);
            return false;
        };

        // Load all existing shard archives (0..kMaxArchiveShards-1) read-only so iOS
        // serializeToURL: never drops previously archived PSOs, plus legacy .delta if present.
        u64 smallest_shard_bytes = ~u64{0};
        std::string smallest_shard_path = base_path;
        for (u32 idx = 0; idx < kMaxArchiveShards; ++idx) {
            const std::string shard = GetShardArchivePath(idx);
            u64 shard_bytes = 0;
            if (try_load_readonly(shard, shard_bytes)) {
                if (shard_bytes < smallest_shard_bytes) {
                    smallest_shard_bytes = shard_bytes;
                    smallest_shard_path = shard;
                }
            } else if (active_write_shard_path.empty()) {
                active_write_shard_path = shard;
            }
        }
        if (active_write_shard_path.empty()) {
            active_write_shard_path = smallest_shard_path;
        }
        const std::string legacy_delta = GetDeltaArchivePath();
        if (!legacy_delta.empty()) {
            u64 unused_bytes = 0;
            try_load_readonly(legacy_delta, unused_bytes);
        }

        // Create a fresh empty session archive for new PSO compilations in this launch.
        MTLBinaryArchiveDescriptor* wdesc = [[MTLBinaryArchiveDescriptor alloc] init];
        NSError* werr = nil;
        @try {
            write_archive = [dev newBinaryArchiveWithDescriptor:wdesc error:&werr];
        } @catch (NSException*) {
            write_archive = nil;
        }

        archive_dirty.store(false, std::memory_order_release);
        manifest_dirty.store(false, std::memory_order_release);
        archive_dirty_count.store(0, std::memory_order_release);
        last_observed_dirty_count = 0;
        last_saved_dirty_count = 0;
        frames_since_archive_add = 0;
        LOG_INFO(Render, "Metal: MTLBinaryArchive ready (read_shards={}, write_shard={})",
                 read_archives.size(), active_write_shard_path);
        instance.EmitDiagnostic(
            "rb-metal-cache",
            fmt::format("open api=metal3 title={:016X} shards={}", program_id,
                        read_archives.size()));
    }
}

void PipelineCache::PrewarmFromManifest() {
    const std::string path = GetManifestPath();
    if (path.empty()) return;

    std::ifstream in(path, std::ios::binary);
    if (!in.is_open()) return;

    u32 magic = 0;
    u32 version = 0;
    u32 vs_count = 0;
    u32 fs_count = 0;
    u32 pso_count = 0;
    if (!ReadPod(in, magic) || !ReadPod(in, version) || magic != kManifestMagic ||
        version != kManifestVersion || !ReadPod(in, vs_count) || !ReadPod(in, fs_count) ||
        !ReadPod(in, pso_count) || vs_count > kMaxManifestVs || fs_count > kMaxManifestFs ||
        pso_count > kMaxManifestPso) {
        instance.EmitDiagnostic(
            "rb-metal-cache",
            fmt::format("prewarm_skip title={:016X} ver={} expected={}", program_id, version,
                        kManifestVersion));
        return;
    }

    std::vector<ManifestVsRecord> loaded_vs;
    loaded_vs.reserve(vs_count);
    for (u32 i = 0; i < vs_count; ++i) {
        ManifestVsRecord r{};
        u8 sanitize = 1;
        if (!ReadPod(in, r.hash) || !ReadPod(in, sanitize) ||
            !ReadString(in, r.msl_source, kMaxManifestMslBytes)) {
            return;
        }
        r.sanitize_mul = (sanitize != 0);
        loaded_vs.push_back(std::move(r));
    }

    std::vector<ManifestFsRecord> loaded_fs;
    loaded_fs.reserve(fs_count);
    for (u32 i = 0; i < fs_count; ++i) {
        ManifestFsRecord r{};
        u8 flags = 0;
        if (!ReadPod(in, r.hash) || !ReadPod(in, flags) || !ReadPod(in, r.used_tex_mask) ||
            !ReadString(in, r.msl_source, kMaxManifestMslBytes)) {
            return;
        }
        r.writes_depth = (flags & 1u) != 0;
        r.uses_fb_fetch = (flags & 2u) != 0;
        r.is_shadow = (flags & 4u) != 0;
        r.alpha_test_never = (flags & 8u) != 0;
        r.depth_only_noop = (flags & 16u) != 0;
        r.gas_mode = (flags & 32u) != 0;
        r.uses_lighting = (flags & 64u) != 0;
        loaded_fs.push_back(std::move(r));
    }

    std::vector<ManifestPsoRecord> loaded_psos;
    loaded_psos.reserve(pso_count);
    for (u32 i = 0; i < pso_count; ++i) {
        ManifestPsoRecord r{};
        u8 logic_op = 0;
        u8 att_c = 0;
        u8 att_d = 0;
        u8 flags = 0;
        if (!ReadPod(in, r.key) || !ReadPod(in, r.st.blending.blend_enable) ||
            !ReadPod(in, r.st.blending.color_write_mask) || !ReadPod(in, logic_op) ||
            !ReadPod(in, r.st.blending.value) || !ReadPod(in, att_c) || !ReadPod(in, att_d) ||
            !ReadPod(in, r.st.attachments.sample_count) ||
            !ReadPod(in, r.st.vertex_layout.binding_count) ||
            !ReadPod(in, r.st.vertex_layout.attribute_count)) {
            return;
        }
        r.st.blending.logic_op = static_cast<Pica::FramebufferRegs::LogicOp>(logic_op);
        r.st.attachments.color = static_cast<VideoCore::PixelFormat>(att_c);
        r.st.attachments.depth = static_cast<VideoCore::PixelFormat>(att_d);
        if (r.st.vertex_layout.binding_count > MAX_VERTEX_BINDINGS ||
            r.st.vertex_layout.attribute_count > MAX_VERTEX_ATTRIBUTES) {
            return;
        }
        for (u32 b = 0; b < r.st.vertex_layout.binding_count; ++b) {
            if (!ReadPod(in, r.st.vertex_layout.bindings[b].value)) return;
        }
        for (u32 a = 0; a < r.st.vertex_layout.attribute_count; ++a) {
            if (!ReadPod(in, r.st.vertex_layout.attributes[a].value)) return;
        }
        if (!ReadPod(in, r.st.vs_hash) || !ReadPod(in, r.st.fs_hash) || !ReadPod(in, flags) ||
            !ReadPod(in, r.color_fmt) || !ReadPod(in, r.depth_fmt) ||
            !ReadPod(in, r.stencil_fmt)) {
            return;
        }
        r.st.is_trivial_vs = (flags & 1u) != 0;
        r.st.is_shadow_rendering = (flags & 2u) != 0;
        r.in_archive = (flags & 4u) != 0;
        if (!r.st.is_shadow_rendering &&
            r.st.attachments.color != VideoCore::PixelFormat::Invalid) {
            const u32 expected_color_fmt =
                static_cast<u32>(instance.GetTraits(r.st.attachments.color).native);
            if (expected_color_fmt != static_cast<u32>(MTLPixelFormatInvalid) &&
                r.color_fmt != expected_color_fmt) {
                continue;
            }
        }
        const bool is_m4 = instance.IsMetal4Active();
        if (is_m4) {
            r.st.attachments.depth = VideoCore::PixelFormat::Invalid;
        }
        CanonicalizePipelineState(r.st);
        const MTLPixelFormat key_depth =
            is_m4 ? MTLPixelFormatInvalid : static_cast<MTLPixelFormat>(r.depth_fmt);
        const MTLPixelFormat key_stencil =
            is_m4 ? MTLPixelFormatInvalid : static_cast<MTLPixelFormat>(r.stencil_fmt);
        const u64 fmt_sig = (static_cast<u64>(static_cast<MTLPixelFormat>(r.color_fmt)) << 32) ^
                            (static_cast<u64>(key_depth) << 16) ^ static_cast<u64>(key_stencil);
        u64 canon_key = HashBytes(&fmt_sig, sizeof(fmt_sig), HashPipelineKey(r.st));
        if (canon_key == 0) {
            canon_key = 1;
        }
        r.key = canon_key;
        loaded_psos.push_back(std::move(r));
    }

    // Record loaded manifest entries so future saves remain a strict superset.
    {
        std::scoped_lock mlk{manifest_mutex};
        for (const auto& r : loaded_vs) {
            manifest_vs.try_emplace(r.hash, r);
        }
        for (const auto& r : loaded_fs) {
            manifest_fs.try_emplace(r.hash, r);
        }
        for (const auto& r : loaded_psos) {
            auto [it, ins] = manifest_psos.try_emplace(r.key, r);
            if (!ins && r.in_archive) {
                it->second.in_archive = true;
            }
        }
    }

    // Populate caches and schedule non-blocking parallel pre-warm on background workers while
    // the emulated ARM11 CPU boots (~1-2s window with 0 draws before title screen).
    std::vector<std::shared_ptr<CompiledFunctionEntry>> vs_entries;
    std::vector<std::shared_ptr<CompiledFunctionEntry>> fs_entries;
    struct PsoPrewarmJob {
        ManifestPsoRecord rec;
        std::shared_ptr<CompiledPipelineEntry> pso_entry;
        std::shared_ptr<CompiledFunctionEntry> vs_ref;
        std::shared_ptr<CompiledFunctionEntry> fs_ref;
    };
    std::vector<PsoPrewarmJob> pso_jobs;

    std::unordered_set<u64> covered_fs;
    covered_fs.reserve(loaded_fs.size());
    {
        std::scoped_lock lk{mutex};
        vs_entries.reserve(loaded_vs.size());
        for (auto& r : loaded_vs) {
            if (vs_cache.find(r.hash) != vs_cache.end()) continue;
            auto entry = std::make_shared<CompiledFunctionEntry>();
            entry->sanitize_mul = r.sanitize_mul;
            entry->msl_source = std::move(r.msl_source);
            entry->has_source.store(!entry->msl_source.empty(), std::memory_order_relaxed);
            vs_cache.emplace(r.hash, entry);
            vs_entries.push_back(std::move(entry));
        }

        fs_entries.reserve(loaded_fs.size());
        for (auto& r : loaded_fs) {
            if (fs_cache.find(r.hash) != fs_cache.end()) continue;
            auto entry = std::make_shared<CompiledFunctionEntry>();
            entry->writes_depth = r.writes_depth;
            entry->uses_fb_fetch = r.uses_fb_fetch;
            entry->is_shadow = r.is_shadow;
            entry->alpha_test_never = r.alpha_test_never;
            entry->depth_only_noop = r.depth_only_noop;
            entry->gas_mode = r.gas_mode;
            entry->uses_lighting = r.uses_lighting;
            entry->used_tex_mask = r.used_tex_mask;
            entry->msl_source = std::move(r.msl_source);
            entry->has_source.store(!entry->msl_source.empty(), std::memory_order_relaxed);
            fs_cache.emplace(r.hash, entry);
            fs_entries.push_back(std::move(entry));
        }

        pso_jobs.reserve(loaded_psos.size());
        for (auto& r : loaded_psos) {
            if (pso_cache.find(r.key) != pso_cache.end()) continue;
            std::shared_ptr<CompiledFunctionEntry> vs_ref;
            if (!r.st.is_trivial_vs) {
                auto vit = vs_cache.find(r.st.vs_hash);
                if (vit == vs_cache.end()) continue;
                vs_ref = vit->second;
            }
            auto fit = fs_cache.find(r.st.fs_hash);
            if (fit == fs_cache.end()) continue;
            covered_fs.insert(r.st.fs_hash);
            auto pso_entry = std::make_shared<CompiledPipelineEntry>();
            pso_cache.emplace(r.key, pso_entry);
            pso_jobs.push_back(PsoPrewarmJob{
                .rec = r,
                .pso_entry = std::move(pso_entry),
                .vs_ref = std::move(vs_ref),
                .fs_ref = fit->second,
            });
        }
    }

    std::vector<std::shared_ptr<CompiledFunctionEntry>> standalone_fs;
    if (!loaded_fs.empty()) {
        std::scoped_lock lk{mutex};
        for (const auto& r : loaded_fs) {
            if (!covered_fs.contains(r.hash)) {
                if (auto it = fs_cache.find(r.hash); it != fs_cache.end()) {
                    standalone_fs.push_back(it->second);
                }
            }
        }
    }

    if (instance.IsMetal4Active() && !pso_jobs.empty()) {
        std::unique_lock alk{archive_mutex};
        if (!read_archives4.empty()) {
            for (const auto& job : pso_jobs) {
                const auto cfmt = static_cast<MTLPixelFormat>(job.rec.color_fmt);
                if (job.rec.in_archive && CanArchivePipeline(job.rec.st, cfmt, job.fs_ref.get())) {
                    archived_pso_keys.insert(job.rec.key);
                }
            }
        }
    }

    u32 archived_count = 0;
    for (const auto& job : pso_jobs) {
        if (job.rec.in_archive) {
            ++archived_count;
        }
    }
    const std::size_t prewarm_vs_count = vs_entries.size();
    const std::size_t prewarm_fs_count = fs_entries.size();
    const std::size_t prewarm_pso_count = pso_jobs.size();

    if (!pso_jobs.empty()) {
        std::stable_partition(pso_jobs.begin(), pso_jobs.end(),
                              [](const PsoPrewarmJob& j) { return j.rec.in_archive; });
    }

    auto set_prewarm_qos = [](bool archived) {
        if (archived) {
            EnsureWorkerUserInitiatedQoS();
        } else {
            EnsureWorkerUtilityQoS();
        }
    };

    auto yield_for_high_prio = [this]() {
        for (u32 spins = 0;
             spins < 8u && high_prio_compile4_waiters.load(std::memory_order_acquire) > 0 &&
             !stop_prewarm.load(std::memory_order_acquire);
             ++spins) {
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
    };

    // Compile all vertex shaders first at high priority so every VS library is ready immediately
    // for both specialized PSOs and AOT lit 3D fallbacks across boot and door transitions.
    for (auto& vs_e : vs_entries) {
        vs_e->queued.store(true, std::memory_order_release);
        workers.QueueWork([this, entry = std::move(vs_e)]() {
            EnsureWorkerUserInitiatedQoS();
            if (stop_prewarm.load(std::memory_order_acquire)) return;
            EnsureVertexCompiled(entry, true);
        });
    }
    for (auto& fs_e : standalone_fs) {
        workers.QueueLowPriority([this, entry = std::move(fs_e), set_prewarm_qos, yield_for_high_prio]() {
            set_prewarm_qos(false);
            if (stop_prewarm.load(std::memory_order_acquire)) return;
            yield_for_high_prio();
            if (stop_prewarm.load(std::memory_order_acquire)) return;
            EnsureFragmentCompiled(entry, true);
        });
    }
    for (auto& job : pso_jobs) {
        workers.QueueLowPriority([this, job = std::move(job), set_prewarm_qos, yield_for_high_prio]() {
            set_prewarm_qos(job.rec.in_archive);
            if (stop_prewarm.load(std::memory_order_acquire)) return;
            if (!job.rec.in_archive) {
                yield_for_high_prio();
                if (stop_prewarm.load(std::memory_order_acquire)) return;
                const u64 cur_passes = instance.Metrics().render_passes.load(std::memory_order_relaxed);
                const u64 prev_passes =
                    last_prewarm_render_passes.exchange(cur_passes, std::memory_order_relaxed);
                if (cur_passes != prev_passes) {
                    std::this_thread::sleep_for(std::chrono::milliseconds(2));
                    if (stop_prewarm.load(std::memory_order_acquire)) return;
                }
            }
            bool expected = false;
            if (!job.pso_entry->started.compare_exchange_strong(expected, true,
                                                                std::memory_order_acq_rel)) {
                return;
            }
            auto abort_prewarm = [&]() {
                job.pso_entry->failed.store(true, std::memory_order_release);
                {
                    std::scoped_lock lk{job.pso_entry->build_mutex};
                    job.pso_entry->ready.store(true, std::memory_order_release);
                }
                job.pso_entry->build_cv.notify_all();
            };
            if (job.vs_ref) {
                EnsureVertexCompiled(job.vs_ref, true);
            }
            if (stop_prewarm.load(std::memory_order_acquire)) {
                abort_prewarm();
                return;
            }
            if (job.fs_ref) {
                EnsureFragmentCompiled(job.fs_ref, true);
            }
            if (stop_prewarm.load(std::memory_order_acquire)) {
                abort_prewarm();
                return;
            }

            id<MTLRenderPipelineState> built = nil;
            if (instance.IsMetal4Active()) {
                id<MTLLibrary> vs_lib =
                    job.rec.st.is_trivial_vs ? trivial_vs_lib
                                             : (job.vs_ref ? job.vs_ref->library : nil);
                NSString* vs_name =
                    job.rec.st.is_trivial_vs ? @"guest_trivial_vs_main" : @"guest_vs_main";
                id<MTLLibrary> fs_lib = job.fs_ref ? job.fs_ref->library : nil;
                const auto cfmt = static_cast<MTLPixelFormat>(job.rec.color_fmt);
                const bool uses_fb_fetch = job.fs_ref ? job.fs_ref->uses_fb_fetch : false;
                const bool archivable = CanArchivePipeline(job.rec.st, cfmt, job.fs_ref.get());
                built = BuildRenderPipeline4(job.rec.st, vs_lib, vs_name, fs_lib,
                                             @"guest_fs_main", cfmt, archivable, true,
                                             uses_fb_fetch, job.rec.key);
            } else {
                id<MTLFunction> vs_fn = job.rec.st.is_trivial_vs
                                            ? trivial_vs_fn
                                            : (job.vs_ref ? job.vs_ref->function : nil);
                id<MTLFunction> fs_fn = job.fs_ref ? job.fs_ref->function : nil;
                const auto cfmt = static_cast<MTLPixelFormat>(job.rec.color_fmt);
                const bool uses_fb_fetch = job.fs_ref ? job.fs_ref->uses_fb_fetch : false;
                const bool archivable = CanArchivePipeline(job.rec.st, cfmt, job.fs_ref.get());
                built = BuildRenderPipelineSync(
                    job.rec.st, vs_fn, fs_fn, cfmt,
                    static_cast<MTLPixelFormat>(job.rec.depth_fmt),
                    static_cast<MTLPixelFormat>(job.rec.stencil_fmt), archivable, true,
                    uses_fb_fetch);
            }
            if (built) {
                job.pso_entry->pipeline = built;
            } else {
                job.pso_entry->failed.store(true, std::memory_order_release);
            }
            {
                std::scoped_lock lk{job.pso_entry->build_mutex};
                job.pso_entry->ready.store(true, std::memory_order_release);
            }
            job.pso_entry->build_cv.notify_all();
        });
    }

    LOG_INFO(Render, "Metal: queued async prewarm of {} VS, {} FS, {} PSOs from {}",
             prewarm_vs_count, prewarm_fs_count, prewarm_pso_count, path);
    instance.EmitDiagnostic(
        "rb-metal-cache",
        fmt::format("prewarm title={:016X} vs={} fs={} pso={} archived={}", program_id,
                    prewarm_vs_count, prewarm_fs_count, prewarm_pso_count, archived_count));
}

void PipelineCache::SaveManifestNow() {
    const std::string path = GetManifestPath();
    if (path.empty()) return;

    std::vector<ManifestVsRecord> vs_snap;
    std::vector<ManifestFsRecord> fs_snap;
    std::vector<ManifestPsoRecord> pso_snap;
    {
        std::scoped_lock mlk{manifest_mutex};
        if (manifest_psos.empty() && manifest_vs.empty() && manifest_fs.empty()) {
            return;
        }
        vs_snap.reserve(manifest_vs.size());
        for (const auto& [_, rec] : manifest_vs) {
            vs_snap.push_back(rec);
        }
        fs_snap.reserve(manifest_fs.size());
        for (const auto& [_, rec] : manifest_fs) {
            fs_snap.push_back(rec);
        }
        pso_snap.reserve(manifest_psos.size());
        for (const auto& [_, rec] : manifest_psos) {
            pso_snap.push_back(rec);
        }
    }

    std::error_code ec;
    std::filesystem::create_directories(cache_dir, ec);
    const std::string tmp_path = path + ".tmp";
    {
        std::ofstream out(tmp_path, std::ios::binary | std::ios::trunc);
        if (!out.is_open()) return;

        WritePod(out, kManifestMagic);
        WritePod(out, kManifestVersion);
        WritePod(out, static_cast<u32>(vs_snap.size()));
        WritePod(out, static_cast<u32>(fs_snap.size()));
        WritePod(out, static_cast<u32>(pso_snap.size()));

        for (const auto& r : vs_snap) {
            WritePod(out, r.hash);
            const u8 sanitize = r.sanitize_mul ? 1u : 0u;
            WritePod(out, sanitize);
            WriteString(out, r.msl_source);
        }
        for (const auto& r : fs_snap) {
            WritePod(out, r.hash);
            const u8 flags = static_cast<u8>((r.writes_depth ? 1u : 0u) |
                                             (r.uses_fb_fetch ? 2u : 0u) |
                                             (r.is_shadow ? 4u : 0u) |
                                             (r.alpha_test_never ? 8u : 0u) |
                                             (r.depth_only_noop ? 16u : 0u) |
                                             (r.gas_mode ? 32u : 0u) |
                                             (r.uses_lighting ? 64u : 0u));
            WritePod(out, flags);
            WritePod(out, r.used_tex_mask);
            WriteString(out, r.msl_source);
        }
        for (const auto& r : pso_snap) {
            WritePod(out, r.key);
            WritePod(out, r.st.blending.blend_enable);
            WritePod(out, r.st.blending.color_write_mask);
            WritePod(out, static_cast<u8>(r.st.blending.logic_op));
            WritePod(out, r.st.blending.value);
            WritePod(out, static_cast<u8>(r.st.attachments.color));
            WritePod(out, static_cast<u8>(r.st.attachments.depth));
            WritePod(out, r.st.attachments.sample_count);
            WritePod(out, r.st.vertex_layout.binding_count);
            WritePod(out, r.st.vertex_layout.attribute_count);
            for (u32 b = 0; b < r.st.vertex_layout.binding_count; ++b) {
                WritePod(out, r.st.vertex_layout.bindings[b].value);
            }
            for (u32 a = 0; a < r.st.vertex_layout.attribute_count; ++a) {
                WritePod(out, r.st.vertex_layout.attributes[a].value);
            }
            WritePod(out, r.st.vs_hash);
            WritePod(out, r.st.fs_hash);
            const u8 flags = static_cast<u8>((r.st.is_trivial_vs ? 1u : 0u) |
                                             (r.st.is_shadow_rendering ? 2u : 0u) |
                                             (r.in_archive ? 4u : 0u));
            WritePod(out, flags);
            WritePod(out, r.color_fmt);
            WritePod(out, r.depth_fmt);
            WritePod(out, r.stencil_fmt);
        }
        out.flush();
        if (!out.good()) {
            out.close();
            std::filesystem::remove(tmp_path, ec);
            return;
        }
    }

    std::filesystem::rename(tmp_path, path, ec);
    if (!ec) {
        manifest_dirty.store(false, std::memory_order_release);
    } else {
        std::filesystem::remove(tmp_path, ec);
    }
}

void PipelineCache::LoadCache(const std::atomic_bool&,
                              const VideoCore::DiskResourceLoadCallback& callback) {
    if (callback) {
        callback(VideoCore::LoadCallbackStage::Prepare, 0, 1, "MTLBinaryArchive");
    }
    OpenBinaryArchive();
    PrewarmFromManifest();
    if (callback) {
        callback(VideoCore::LoadCallbackStage::Complete, 1, 1, "MTLBinaryArchive");
    }
}

void PipelineCache::SaveBinaryArchiveNow() {
    const bool need_archive = archive_dirty.load(std::memory_order_acquire);
    const bool need_manifest = manifest_dirty.load(std::memory_order_acquire);
    if (!need_archive && !need_manifest) return;
    const std::string path =
        active_write_shard_path.empty() ? GetArchivePath() : active_write_shard_path;
    if (path.empty()) return;

    bool saved_archive = false;
    if (need_archive && instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            id loaded_shard = nil;
            {
                std::unique_lock cap_lk{serializer4_mutex};
                if (serializer4 && archive_dirty.load(std::memory_order_acquire)) {
                    @autoreleasepool {
                        id<MTLDevice> dev = instance.GetDevice();
                        std::error_code ec;
                        std::filesystem::create_directories(cache_dir, ec);
                        const std::string tmp_path = path + ".tmp";
                        std::filesystem::remove(tmp_path, ec);
                        NSURL* tmpUrl = [NSURL
                            fileURLWithPath:[NSString stringWithUTF8String:tmp_path.c_str()]
                                isDirectory:NO];
                        NSError* err = nil;
                        BOOL serialized = NO;
                        @try {
                            serialized = [(id<MTL4PipelineDataSetSerializer>)serializer4
                                serializeAsArchiveAndFlushToURL:tmpUrl
                                                          error:&err];
                        } @catch (NSException*) {
                            serialized = NO;
                        }
                        if (serialized && dev) {
                            NSError* verifyErr = nil;
                            id<MTL4Archive> probe = nil;
                            @try {
                                probe = [dev newArchiveWithURL:tmpUrl error:&verifyErr];
                            } @catch (NSException*) {
                                probe = nil;
                            }
                            if (probe) {
                                // Release verification probe and evict any existing read_archives4
                                // mapping of `path` before overwriting its backing file on disk.
                                probe = nil;
                                {
                                    std::unique_lock alk{archive_mutex};
                                    std::erase_if(read_archives4, [&path](const ReadArchive4Entry& e) {
                                        return e.path == path;
                                    });
                                }
                                std::filesystem::rename(tmp_path, path, ec);
                                if (!ec) {
                                    NSURL* permUrl = [NSURL
                                        fileURLWithPath:[NSString stringWithUTF8String:path.c_str()]
                                            isDirectory:NO];
                                    id<MTL4Archive> perm_arch = [dev newArchiveWithURL:permUrl
                                                                               error:&verifyErr];
                                    loaded_shard = perm_arch;
                                    archive_dirty.store(false, std::memory_order_release);
                                    saved_archive = (perm_arch != nil);
                                    if (saved_archive) {
                                        LOG_INFO(Render, "Metal 4: saved MTL4Archive shard to {}",
                                                 path);
                                    }
                                } else {
                                    std::filesystem::remove(tmp_path, ec);
                                }
                            } else {
                                std::filesystem::remove(tmp_path, ec);
                            }
                            // Reset capture serializer & compiler cleanly so serialized binary
                            // payloads are freed from RAM after each save!
                            MTL4PipelineDataSetSerializerDescriptor* sdesc =
                                [[MTL4PipelineDataSetSerializerDescriptor alloc] init];
                            sdesc.configuration =
                                MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
                            id fresh_ser =
                                [dev newPipelineDataSetSerializerWithDescriptor:sdesc];
                            if (fresh_ser) {
                                MTL4CompilerDescriptor* cap_desc =
                                    [[MTL4CompilerDescriptor alloc] init];
                                cap_desc.label = @"AzaharMetal.PsoCaptureCompiler4";
                                cap_desc.pipelineDataSetSerializer =
                                    (id<MTL4PipelineDataSetSerializer>)fresh_ser;
                                NSError* cerr = nil;
                                id fresh_comp = [dev newCompilerWithDescriptor:cap_desc error:&cerr];
                                if (fresh_comp) {
                                    serializer4 = fresh_ser;
                                    compiler4_capturing = fresh_comp;
                                }
                            }
                        } else {
                            std::filesystem::remove(tmp_path, ec);
                            const char* emsg = err ? err.localizedDescription.UTF8String : "unknown";
                            LOG_WARNING(Render, "Metal 4: MTL4Archive save failed: {}", emsg);
                            instance.EmitDiagnostic(
                                "rb-metal-cache",
                                fmt::format("save_m4_fail title={:016X} err={}", program_id, emsg));
                            archive_dirty.store(false, std::memory_order_release);
                        }
                    }
                }
            }
            if (loaded_shard) {
                std::vector<u64> confirmed_keys;
                {
                    std::unique_lock alk{archive_mutex};
                    confirmed_keys.assign(session_captured_pso_keys4.begin(),
                                          session_captured_pso_keys4.end());
                    archived_pso_keys.insert(session_captured_pso_keys4.begin(),
                                             session_captured_pso_keys4.end());
                    session_captured_pso_keys4.clear();
                    bool replaced_shard = false;
                    for (auto& existing : read_archives4) {
                        if (existing.path == path) {
                            existing.archive = loaded_shard;
                            replaced_shard = true;
                            break;
                        }
                    }
                    if (!replaced_shard) {
                        read_archives4.push_back(ReadArchive4Entry{path, loaded_shard});
                    }
                    std::error_code ec;
                    std::string next_shard;
                    u64 smallest_bytes = ~u64{0};
                    std::string smallest_other = path;
                    for (u32 idx = 0; idx < kMaxArchiveShards; ++idx) {
                        const std::string cand = GetShardArchivePath(idx);
                        NSString* nsCand = [NSString stringWithUTF8String:cand.c_str()];
                        if (![[NSFileManager defaultManager] fileExistsAtPath:nsCand]) {
                            next_shard = cand;
                            break;
                        }
                        if (cand != path) {
                            const auto sz = std::filesystem::file_size(cand, ec);
                            const u64 b = ec ? 0 : static_cast<u64>(sz);
                            if (b < smallest_bytes) {
                                smallest_bytes = b;
                                smallest_other = cand;
                            }
                        }
                    }
                    active_write_shard_path = next_shard.empty() ? smallest_other : next_shard;
                }
                if (!confirmed_keys.empty()) {
                    std::scoped_lock mlk{manifest_mutex};
                    for (const u64 key : confirmed_keys) {
                        if (auto it = manifest_psos.find(key); it != manifest_psos.end()) {
                            if (!it->second.in_archive) {
                                it->second.in_archive = true;
                                manifest_dirty.store(true, std::memory_order_release);
                            }
                        }
                    }
                }
            }
            {
                std::scoped_lock lk{mutex};
                if (vs_msl_lib_cache.size() > 256) {
                    vs_msl_lib_cache.clear();
                }
                if (vs_msl_fn_cache.size() > 256) {
                    vs_msl_fn_cache.clear();
                }
            }
        }
#endif
    } else if (need_archive) {
        std::unique_lock lk{archive_mutex};
        if (write_archive && archive_dirty.load(std::memory_order_acquire)) {
            @autoreleasepool {
                id<MTLDevice> dev = instance.GetDevice();
                std::error_code ec;
                std::filesystem::create_directories(cache_dir, ec);
                // Write ONLY to the dedicated session shard (`active_write_shard_path`) so
                // previously loaded shards remain untouched (iOS serializeToURL only exports
                // pipelines added during the current archive instance).
                const std::string tmp_path = path + ".tmp";
                std::filesystem::remove(tmp_path, ec);
                NSString* nsTmpPath = [NSString stringWithUTF8String:tmp_path.c_str()];
                NSURL* tmpUrl = [NSURL fileURLWithPath:nsTmpPath];
                NSError* err = nil;
                BOOL serialized = NO;
                @try {
                    serialized = [write_archive serializeToURL:tmpUrl error:&err];
                } @catch (NSException* ex) {
                    serialized = NO;
                    instance.EmitDiagnostic(
                        "rb-metal",
                        std::string("metal_nsexception op=serialize_archive name=") +
                            (ex.name ? ex.name.UTF8String : "unknown") + " reason=" +
                            (ex.reason ? ex.reason.UTF8String : "unknown"));
                }
                for (int attempt = 0;
                     attempt < 8 && !serialized && !session_archive_descriptors.empty() && dev != nil;
                     ++attempt) {
                    const char* emsg = err ? err.localizedDescription.UTF8String : "";
                    const char* marker = emsg ? std::strstr(emsg, "pipeline no. '") : nullptr;
                    if (!marker) {
                        break;
                    }
                    char* endptr = nullptr;
                    const unsigned long bad_idx = std::strtoul(marker + 14, &endptr, 10);
                    if (endptr == marker + 14 || bad_idx >= session_archive_descriptors.size()) {
                        break;
                    }
                    session_archive_descriptors.erase(session_archive_descriptors.begin() +
                                                      static_cast<std::ptrdiff_t>(bad_idx));
                    if (session_archive_descriptors.empty()) {
                        break;
                    }
                    MTLBinaryArchiveDescriptor* rebuildDesc =
                        [[MTLBinaryArchiveDescriptor alloc] init];
                    NSError* rebuildErr = nil;
                    id<MTLBinaryArchive> rebuilt = nil;
                    @try {
                        rebuilt = [dev newBinaryArchiveWithDescriptor:rebuildDesc error:&rebuildErr];
                    } @catch (NSException*) {
                        rebuilt = nil;
                    }
                    if (!rebuilt) {
                        break;
                    }
                    for (auto it = session_archive_descriptors.begin();
                         it != session_archive_descriptors.end();) {
                        NSError* addErr = nil;
                        BOOL added = NO;
                        @try {
                            added = [rebuilt addRenderPipelineFunctionsWithDescriptor:*it
                                                                                error:&addErr];
                        } @catch (NSException*) {
                            added = NO;
                        }
                        if (added) {
                            ++it;
                        } else {
                            it = session_archive_descriptors.erase(it);
                        }
                    }
                    write_archive = rebuilt;
                    if (session_archive_descriptors.empty()) {
                        break;
                    }
                    std::filesystem::remove(tmp_path, ec);
                    err = nil;
                    @try {
                        serialized = [write_archive serializeToURL:tmpUrl error:&err];
                    } @catch (NSException*) {
                        serialized = NO;
                    }
                    if (serialized) {
                        instance.EmitDiagnostic(
                            "rb-metal",
                            "binary_archive recovered dropped=" + std::to_string(attempt + 1) +
                                " remaining=" +
                                std::to_string(session_archive_descriptors.size()));
                    }
                }
                if (serialized) {
                    std::error_code sz_ec;
                    const auto raw_sz = std::filesystem::file_size(tmp_path, sz_ec);
                    const u64 tmp_size = sz_ec ? 0ULL : static_cast<u64>(raw_sz);
                    bool verified = (!sz_ec && tmp_size > 0 && dev != nil);
                    NSError* verifyErr = nil;
                    id<MTLBinaryArchive> probe = nil;
                    if (verified) {
                        MTLBinaryArchiveDescriptor* vdesc =
                            [[MTLBinaryArchiveDescriptor alloc] init];
                        vdesc.url = tmpUrl;
                        @try {
                            probe = [dev newBinaryArchiveWithDescriptor:vdesc error:&verifyErr];
                            verified = (probe != nil);
                        } @catch (NSException*) {
                            verified = false;
                            probe = nil;
                        }
                    }
                    if (!verified) {
                        std::filesystem::remove(tmp_path, ec);
                        const char* vmsg =
                            verifyErr ? verifyErr.localizedDescription.UTF8String : "empty";
                        LOG_WARNING(Render, "Metal: binary archive save verification failed: {}",
                                    vmsg);
                        instance.EmitDiagnostic(
                            "rb-metal",
                            std::string("binary_archive save_verify_failed err=") + vmsg);
                        archive_dirty.store(false, std::memory_order_release);
                    } else {
                        std::filesystem::rename(tmp_path, path, ec);
                        if (!ec) {
                            archive_dirty.store(false, std::memory_order_release);
                            saved_archive = true;
                            LOG_INFO(Render, "Metal: saved shard MTLBinaryArchive to {} ({} bytes)",
                                     path, tmp_size);
                        } else {
                            std::filesystem::remove(tmp_path, ec);
                            LOG_WARNING(Render, "Metal: failed renaming binary archive temp file: {}",
                                        ec.message());
                        }
                    }
                } else {
                    std::filesystem::remove(tmp_path, ec);
                    const char* emsg = err ? err.localizedDescription.UTF8String : "unknown";
                    LOG_WARNING(Render, "Metal: failed saving binary archive shard: {}", emsg);
                    instance.EmitDiagnostic("rb-metal",
                                            std::string("binary_archive save_failed err=") + emsg);
                    // Reset the poisoned in-memory write_archive to an empty archive so future
                    // valid PSO compilations in this session can still serialize cleanly, and
                    // advance to another shard if possible.
                    if (dev) {
                        if (id<MTLBinaryArchive> old_arch = write_archive) {
                            read_archives.push_back(old_arch);
                        }
                        session_archive_descriptors.clear();
                        MTLBinaryArchiveDescriptor* emptyDesc =
                            [[MTLBinaryArchiveDescriptor alloc] init];
                        @try {
                            write_archive = [dev newBinaryArchiveWithDescriptor:emptyDesc
                                                                          error:nil];
                        } @catch (NSException*) {
                            write_archive = nil;
                        }
                    } else {
                        session_archive_descriptors.clear();
                    }
                    archive_dirty.store(false, std::memory_order_release);
                }
            }
        }
    }
    if (saved_archive || need_manifest) {
        SaveManifestNow();
        std::size_t m_vs = 0;
        std::size_t m_fs = 0;
        std::size_t m_pso = 0;
        {
            std::scoped_lock mlk{manifest_mutex};
            m_vs = manifest_vs.size();
            m_fs = manifest_fs.size();
            m_pso = manifest_psos.size();
        }
        instance.EmitDiagnostic(
            "rb-metal-cache",
            fmt::format("save title={:016X} arch={} vs={} fs={} pso={}", program_id,
                        saved_archive ? 1u : 0u, m_vs, m_fs, m_pso));
    }
}

void PipelineCache::SaveBinaryArchive() {
    archive_worker.WaitForRequests();
    SaveBinaryArchiveNow();
}

void PipelineCache::SaveBinaryArchiveAsync() {
    if (!archive_dirty.load(std::memory_order_acquire) &&
        !manifest_dirty.load(std::memory_order_acquire)) {
        return;
    }
    bool expected = false;
    if (!archive_save_queued.compare_exchange_strong(expected, true, std::memory_order_acq_rel)) {
        return;
    }
    archive_worker.QueueWork([this]() {
        EnsureWorkerUtilityQoS();
        SaveBinaryArchiveNow();
        archive_save_queued.store(false, std::memory_order_release);
    });
}

void PipelineCache::TickFrame() {
    fallback_builds_this_frame = 0;
    if (!archive_dirty.load(std::memory_order_acquire) &&
        !manifest_dirty.load(std::memory_order_acquire)) {
        frames_since_archive_add = 0;
        burst_frames_since_save = 0;
        if (!archive_save_queued.load(std::memory_order_acquire) && workers.IsIdle() &&
            compiler4_arenas_dirty.load(std::memory_order_relaxed)) {
            if (++idle_trim_frames >= 180u) {
                idle_trim_frames = 0;
                compiler4_arenas_dirty.store(false, std::memory_order_relaxed);
                TrimTransientMemory();
            }
        } else {
            idle_trim_frames = 0;
        }
        return;
    }
    const u64 cur_count = archive_dirty_count.load(std::memory_order_acquire);
    const u64 unsaved_count =
        (cur_count >= last_saved_dirty_count) ? (cur_count - last_saved_dirty_count) : 0u;
    // During sustained compile bursts, flush & recycle serializer4/compiler4_capturing every
    // >=32 new PSOs (~4 s interval) even while workers stay busy so captured pipeline binaries
    // never pile up unboundedly in RAM.
    if (unsaved_count >= 32u && ++burst_frames_since_save >= 120u) {
        burst_frames_since_save = 0;
        frames_since_archive_add = 0;
        last_saved_dirty_count = cur_count;
        SaveBinaryArchiveAsync();
        return;
    }
    // Wait until background PSO compilation workers are idle so gpuarchiver never contends with
    // MTLCompilerService during a short cold boot or scene-transition compilation burst.
    if (!workers.IsIdle()) {
        frames_since_archive_add = 0;
        idle_trim_frames = 0;
        return;
    }
    if (cur_count != last_observed_dirty_count) {
        last_observed_dirty_count = cur_count;
        frames_since_archive_add = 0;
        idle_trim_frames = 0;
        return;
    }
    // Debounce ~2 seconds (120 idle frames) after the last new pipeline before persisting to disk.
    if (++frames_since_archive_add >= 120) {
        frames_since_archive_add = 0;
        burst_frames_since_save = 0;
        last_saved_dirty_count = cur_count;
        SaveBinaryArchiveAsync();
    }
}

void PipelineCache::ClearMemoryCaches() {
    stop_prewarm.store(true, std::memory_order_release);
    workers.WaitForRequests();
    archive_worker.WaitForRequests();
    {
        std::scoped_lock mlk{manifest_mutex};
        manifest_vs.clear();
        manifest_fs.clear();
        manifest_psos.clear();
    }
    {
        std::unique_lock alk{archive_mutex};
        session_archive_descriptors.clear();
    }
    std::scoped_lock lock{mutex};
    @autoreleasepool {
        for (auto& slot : pso_mru) {
            slot.key = 0;
            slot.pso = nil;
        }
        pso_mru_cursor = 0;
        pso_cache.clear();
        fallback_pso_cache.clear();
        fused_fbf_pso_cache.clear();
        vs_config_to_hash.clear();
        fs_config_to_hash.clear();
        vs_cache.clear();
        fs_cache.clear();
        vs_msl_fn_cache.clear();
        vs_msl_lib_cache.clear();
        depth_stencil_cache.clear();
        current_vs.reset();
        current_fs.reset();
        current_vs_hash = 0;
        current_fs_hash = 0;
        current_fs_writes_depth = false;
        current_fs_uses_fb_fetch = false;
        current_fs_used_tex_mask = 0x0Fu;
        current_fs_alpha_test_never = false;
        current_fs_uses_lighting = false;
        current_fs_diag_bits = 0;
        ResetBoundState();
    }
}

void PipelineCache::TrimTransientMemory() {
    {
        std::scoped_lock lock{mutex};
        @autoreleasepool {
            vs_msl_fn_cache.clear();
            vs_msl_lib_cache.clear();
        }
    }
    // When compilation workers and archive saves are completely idle, drop compiled
    // FS MTLLibrary/MTLFunction objects whose MSL source is preserved in the manifest (only when
    // fs_cache exceeds 64 entries). Keep vs_cache hot (~22 small VS < 2 MiB) so AOT lit 3D
    // fallbacks and door transitions never stall recompiling vertex shaders.
    if (workers.IsIdle() && !archive_save_queued.load(std::memory_order_acquire)) {
        std::vector<u64> cand_fs;
        {
            std::scoped_lock lock{mutex};
            if (fs_cache.size() > 64u) {
                for (const auto& [h, e] : fs_cache) {
                    if (e && e.use_count() == 1 &&
                        e->ready.load(std::memory_order_acquire) &&
                        e->ever_compiled.load(std::memory_order_acquire) &&
                        !e->failed.load(std::memory_order_acquire) &&
                        (e->library != nil || e->function != nil)) {
                        cand_fs.push_back(h);
                    }
                }
            }
        }
        std::vector<std::pair<u64, std::string>> fs_sources;
        if (!cand_fs.empty()) {
            std::scoped_lock mlk{manifest_mutex};
            for (u64 h : cand_fs) {
                if (auto it = manifest_fs.find(h);
                    it != manifest_fs.end() && !it->second.msl_source.empty()) {
                    fs_sources.emplace_back(h, it->second.msl_source);
                }
            }
        }
        if (!fs_sources.empty()) {
            std::scoped_lock lock{mutex};
            if (workers.IsIdle() && !archive_save_queued.load(std::memory_order_acquire)) {
                @autoreleasepool {
                    for (auto& [h, src] : fs_sources) {
                        auto it = fs_cache.find(h);
                        if (it == fs_cache.end()) continue;
                        auto& e = it->second;
                        if (e && e.use_count() == 1 &&
                            e->ready.load(std::memory_order_acquire) &&
                            e->ever_compiled.load(std::memory_order_acquire) &&
                            !e->failed.load(std::memory_order_acquire)) {
                            e->library = nil;
                            e->function = nil;
                            e->msl_source = std::move(src);
                            e->has_source.store(true, std::memory_order_release);
                            e->started.store(false, std::memory_order_release);
                            e->queued.store(false, std::memory_order_release);
                            e->ready.store(false, std::memory_order_release);
                        }
                    }
                }
            }
        }
    }
#if RB_HAS_METAL4_SDK
    // Release idle Metal 4 compiler arenas back to iOS (recreated lazily on next compile).
    // Every compiler is guarded by std::try_to_lock under its owning mutex.
    if (instance.IsMetal4Active()) {
        if (@available(iOS 26.0, *)) {
            for (std::size_t slot = 0; slot < kTwinCompile4Slots; ++slot) {
                std::unique_lock twin_lk{archive_lookup4_mutexes[slot], std::try_to_lock};
                if (twin_lk.owns_lock()) {
                    @autoreleasepool {
                        compiler4_twins[slot] = nil;
                    }
                }
            }
            {
                std::unique_lock sync_lk{sync_compile4_mutex, std::try_to_lock};
                if (sync_lk.owns_lock()) {
                    @autoreleasepool {
                        compiler4_sync = nil;
                    }
                }
            }
            for (std::size_t slot = 0; slot < kCompileLib4Slots; ++slot) {
                std::unique_lock lib_lk{compile_lib4_mutexes[slot], std::try_to_lock};
                if (lib_lk.owns_lock()) {
                    @autoreleasepool {
                        compiler4_libs[slot] = nil;
                    }
                }
            }
        }
    }
#endif
}

void PipelineCache::ResetBoundState() noexcept {
    last_encoder = nil;
    bound_pso = nil;
    bound_ds = nil;
    bound_viewport = {};
    bound_scissor = {};
    bound_stencil_ref = 0xFFFFFFFFu;
    bound_blend_color = 0xFFFFFFFFu;
    bound_cull_key = 0xFFu;
    bound_depth_clamp = -1;
}

ExtraVSConfig PipelineCache::CalcExtraConfig(const PicaVSConfig&) const {
    ExtraVSConfig extra{};
    extra.use_clip_planes = true;
    extra.sanitize_mul = profile.enable_accurate_mul;
    for (u32 i = 0; i < 16; ++i) {
        extra.load_flags[i] = AttribLoadFlags::Float;
    }
    return extra;
}

id<MTLLibrary> PipelineCache::CompileLibrary4(NSString* source, bool safe_math,
                                              NSError** error_out, bool is_async,
                                              bool preserve_invariance) {
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        if (!source) {
            return nil;
        }
        // Reserve slot kAsyncCompileLib4Slots exclusively for !is_async (EmuThread) so a
        // foreground library compile never stalls behind background workers; async workers
        // dispatch across [0, kAsyncCompileLib4Slots) independent non-capturing MTL4Compilers.
        std::size_t slot = 0;
        std::unique_lock<std::mutex> lib_lk;
        if (!is_async) {
            slot = kAsyncCompileLib4Slots;
            lib_lk = std::unique_lock<std::mutex>{compile_lib4_mutexes[slot]};
        } else {
            bool acquired = false;
            const std::size_t start_slot =
                compile_lib4_rr.fetch_add(1u, std::memory_order_relaxed) % kAsyncCompileLib4Slots;
            for (std::size_t i = 0; i < kAsyncCompileLib4Slots; ++i) {
                const std::size_t cand = (start_slot + i) % kAsyncCompileLib4Slots;
                std::unique_lock<std::mutex> try_lk{compile_lib4_mutexes[cand], std::try_to_lock};
                if (try_lk.owns_lock()) {
                    slot = cand;
                    lib_lk = std::move(try_lk);
                    acquired = true;
                    break;
                }
            }
            if (!acquired) {
                slot = start_slot;
                lib_lk = std::unique_lock<std::mutex>{compile_lib4_mutexes[slot]};
            }
        }
        if (!compiler4_libs[slot]) {
            if (id<MTLDevice> dev = instance.GetDevice()) {
                MTL4CompilerDescriptor* lib_desc = [[MTL4CompilerDescriptor alloc] init];
                lib_desc.label =
                    [NSString stringWithFormat:@"AzaharMetal.LibCompiler4.%zu", slot];
                NSError* cerr = nil;
                compiler4_libs[slot] = [dev newCompilerWithDescriptor:lib_desc error:&cerr];
            }
        }
        compiler4_arenas_dirty.store(true, std::memory_order_relaxed);
        id compiler_obj = compiler4_libs[slot] ? compiler4_libs[slot] : instance.GetCompiler4();
        id<MTL4Compiler> comp4 = (id<MTL4Compiler>)compiler_obj;
        if (!comp4) {
            return nil;
        }
        MTLCompileOptions* opts = [[MTLCompileOptions alloc] init];
        opts.mathMode = safe_math ? MTLMathModeSafe : MTLMathModeFast;
        opts.preserveInvariance = preserve_invariance ? YES : NO;
        MTL4LibraryDescriptor* ldesc = [[MTL4LibraryDescriptor alloc] init];
        ldesc.source = source;
        ldesc.options = opts;
        NSError* err = nil;
        id<MTLLibrary> lib = nil;
        @try {
            lib = [comp4 newLibraryWithDescriptor:ldesc error:&err];
        } @catch (NSException* ex) {
            lib = nil;
            instance.EmitDiagnostic(
                "rb-metal",
                std::string("metal_nsexception op=compile_lib4 name=") +
                    (ex.name ? ex.name.UTF8String : "unknown") + " reason=" +
                    (ex.reason ? ex.reason.UTF8String : "unknown"));
        }
        if (error_out) {
            *error_out = err;
        }
        return lib;
    }
#else
    (void)source;
    (void)safe_math;
    (void)error_out;
#endif
    (void)is_async;
    (void)preserve_invariance;
    return nil;
}

void PipelineCache::EnsureVertexCompiled(const std::shared_ptr<CompiledFunctionEntry>& entry,
                                         bool is_async) {
    if (!entry || entry->ready.load(std::memory_order_acquire)) {
        return;
    }
    bool expected = false;
    if (entry->started.compare_exchange_strong(expected, true, std::memory_order_acq_rel)) {
        if (entry->msl_source.empty()) {
            entry->failed.store(true, std::memory_order_release);
            {
                std::scoped_lock lk{entry->compile_mutex};
                entry->ready.store(true, std::memory_order_release);
            }
            entry->compile_cv.notify_all();
            return;
        }
        const u64 msl_hash =
            HashBytes(entry->msl_source.data(), entry->msl_source.size(),
                      entry->sanitize_mul ? 0x9E3779B97F4A7C15ULL : 14695981039346656037ULL);
        id<MTLFunction> cached_fn = nil;
        id<MTLLibrary> cached_lib = nil;
        {
            std::scoped_lock lk{mutex};
            if (auto it = vs_msl_fn_cache.find(msl_hash); it != vs_msl_fn_cache.end()) {
                cached_fn = it->second;
            }
            if (auto lit = vs_msl_lib_cache.find(msl_hash); lit != vs_msl_lib_cache.end()) {
                cached_lib = lit->second;
            }
        }
        if (instance.IsMetal4Active() ? (cached_lib != nil) : (cached_fn != nil)) {
            entry->library = cached_lib;
            entry->function = cached_fn;
            std::string().swap(entry->msl_source);
            {
                std::scoped_lock lk{entry->compile_mutex};
                entry->ready.store(true, std::memory_order_release);
            }
            entry->compile_cv.notify_all();
            return;
        }
        @autoreleasepool {
            NSString* src = [[NSString alloc] initWithBytes:entry->msl_source.data()
                                                     length:entry->msl_source.size()
                                                   encoding:NSUTF8StringEncoding];
            NSError* err = nil;
            id<MTLLibrary> lib = nil;
            if (instance.IsMetal4Active()) {
                lib = CompileLibrary4(src, entry->sanitize_mul, &err, is_async, true);
                entry->library = lib;
                if (lib) {
                    std::scoped_lock lk{mutex};
                    vs_msl_lib_cache.try_emplace(msl_hash, lib);
                } else {
                    LOG_WARNING(Render, "Metal 4 VS compile failed: {}",
                                err ? err.localizedDescription.UTF8String : "unknown");
                    entry->failed.store(true, std::memory_order_release);
                }
            } else {
                id<MTLDevice> dev = instance.GetDevice();
                MTLCompileOptions* opts = [[MTLCompileOptions alloc] init];
                opts.languageVersion = MTLLanguageVersion3_0;
                opts.fastMathEnabled = !entry->sanitize_mul;
                opts.preserveInvariance = YES;
                @try {
                    lib = [dev newLibraryWithSource:src options:opts error:&err];
                    if (lib) {
                        entry->library = lib;
                        entry->function = [lib newFunctionWithName:@"guest_vs_main"];
                    }
                } @catch (NSException* ex) {
                    entry->function = nil;
                    instance.EmitDiagnostic(
                        "rb-metal",
                        std::string("metal_nsexception op=compile_vs name=") +
                            (ex.name ? ex.name.UTF8String : "unknown") + " reason=" +
                            (ex.reason ? ex.reason.UTF8String : "unknown"));
                }
                if (entry->function) {
                    std::scoped_lock lk{mutex};
                    vs_msl_fn_cache.try_emplace(msl_hash, entry->function);
                    if (lib) {
                        vs_msl_lib_cache.try_emplace(msl_hash, lib);
                    }
                } else {
                    LOG_WARNING(Render, "Metal VS compile failed: {}",
                                err ? err.localizedDescription.UTF8String : "unknown");
                    entry->failed.store(true, std::memory_order_release);
                }
            }
            if (entry->library != nil || entry->function != nil) {
                entry->ever_compiled.store(true, std::memory_order_release);
                std::string().swap(entry->msl_source);
            }
            {
                std::scoped_lock lk{entry->compile_mutex};
                entry->ready.store(true, std::memory_order_release);
            }
            entry->compile_cv.notify_all();
        }
        return;
    }
    // Another worker (e.g. manifest pre-warm) claimed compilation; wait cleanly without duplicating.
    std::unique_lock lk{entry->compile_mutex};
    entry->compile_cv.wait(lk, [&] { return entry->ready.load(std::memory_order_acquire); });
}

namespace {

bool ValidateVertexAttribute(const VertexAttribute& a,
                             const std::array<u32, MAX_VERTEX_BINDINGS>& binding_strides,
                             u32& out_elem_count) noexcept {
    const u32 loc = a.location.Value();
    const u32 b_idx = a.binding.Value();
    if (loc >= MAX_VERTEX_ATTRIBUTES || b_idx >= MAX_VERTEX_BINDINGS ||
        binding_strides[b_idx] == 0) {
        return false;
    }
    const u32 raw_size = a.size.Value();
    if (raw_size == 0 || raw_size > 4u) {
        return false;
    }
    using Fmt = Pica::PipelineRegs::VertexAttributeFormat;
    const Fmt fmt = a.type.Value();
    const u32 elem_align = (fmt == Fmt::FLOAT) ? 4u : ((fmt == Fmt::SHORT) ? 2u : 1u);
    const u32 offset = a.offset.Value();
    const u32 elem_bytes = elem_align * raw_size;
    if ((offset % 4u) != 0 || (offset % elem_align) != 0 ||
        offset + elem_bytes > binding_strides[b_idx]) {
        return false;
    }
    out_elem_count = raw_size;
    return true;
}

} // namespace

bool PipelineCache::UseProgrammableVertexShader(const Pica::RegsInternal& regs,
                                                Pica::ShaderSetup& setup,
                                                const VertexLayout& layout) {
    setup.DoProgramCodeFixup();
    PicaVSConfig config{regs, setup};
    ExtraVSConfig extra = CalcExtraConfig(config);
    extra.use_clip_planes = (regs.rasterizer.clip_enable != 0) ||
                            Pica::Shader::FramebufferConfig::IsCustomDepthMap(regs);

    VSColorAlphaMap color_a_map{};
    {
        using Sem = Pica::RasterizerRegs::VSOutputAttributes::Semantic;
        const auto semantic_maps = config.state.gs_state.GetSemanticMaps();
        const u32 active_out_count =
            std::min<u32>(config.state.gs_state.gs_output_attributes_count, 16u);
        const u32 num_outputs = std::min<u32>(config.state.num_outputs, 16u);
        const auto& m = semantic_maps[static_cast<std::size_t>(Sem::COLOR_A)];
        const u8 comp = static_cast<u8>(m.component_index & 3u);
        if (m.attribute_index >= active_out_count) {
            color_a_map.mode = VSColorAlphaMap::Mode::ConstOne;
        } else {
            int src_out = -1;
            if (m.attribute_index < num_outputs) {
                for (u32 i = 0; i < 16u; ++i) {
                    if (config.state.output_map[i] == m.attribute_index) {
                        src_out = static_cast<int>(i);
                    }
                }
            }
            if (src_out >= 0) {
                color_a_map.mode = VSColorAlphaMap::Mode::MappedOut;
                color_a_map.out_reg = static_cast<u8>(src_out);
                color_a_map.out_comp = comp;
                color_a_map.main_offset = config.state.main_offset;
            } else {
                color_a_map.mode = (comp == 3u) ? VSColorAlphaMap::Mode::ConstOne
                                                : VSColorAlphaMap::Mode::ConstZero;
            }
        }
    }

    std::array<u32, MAX_VERTEX_BINDINGS> binding_strides{};
    const u32 bind_count = std::min<u32>(layout.binding_count, MAX_VERTEX_BINDINGS);
    for (u32 i = 0; i < bind_count; ++i) {
        const auto& b = layout.bindings[i];
        const u32 b_idx = b.binding.Value();
        if (b_idx >= MAX_VERTEX_BINDINGS) {
            continue;
        }
        binding_strides[b_idx] =
            Common::AlignUp<u32>(std::max<u32>(4u, b.byte_count.Value()), 4u);
    }

    // Annotate exact integer/float load flags strictly for attributes that survive
    // MakeVertexDescriptor validation so fallback !configured slots match float4 stage_in.
    for (u32 i = 0; i < layout.attribute_count && i < MAX_VERTEX_ATTRIBUTES; ++i) {
        const auto& attr = layout.attributes[i];
        u32 elem_count = 0;
        if (!ValidateVertexAttribute(attr, binding_strides, elem_count)) {
            continue;
        }
        const u32 loc = attr.location.Value();
        using Fmt = Pica::PipelineRegs::VertexAttributeFormat;
        AttribLoadFlags f = AttribLoadFlags::Float;
        if (attr.type.Value() == Fmt::BYTE || attr.type.Value() == Fmt::SHORT) {
            f = AttribLoadFlags::Sint;
        } else if (attr.type.Value() == Fmt::UBYTE) {
            f = AttribLoadFlags::Uint;
        }
        extra.load_flags[loc] = f;
    }

    u64 cfg_hash = config.Hash();
    cfg_hash = HashBytes(extra.load_flags.data(), sizeof(extra.load_flags), cfg_hash);
    cfg_hash ^= extra.sanitize_mul ? 0x9E3779B97F4A7C15ULL : 0ULL;
    cfg_hash ^= extra.use_clip_planes ? 0x517CC1B727220A95ULL : 0ULL;

    u64 hash = 0;
    std::shared_ptr<CompiledFunctionEntry> entry;
    bool inserted = false;
    if (auto map_it = vs_config_to_hash.find(cfg_hash); map_it != vs_config_to_hash.end()) {
        const u64 canonical_hash = map_it->second;
        if (canonical_hash == 0) {
            current_vs_color_alpha_map = {};
            return false;
        }
        if (!current_is_trivial_vs && canonical_hash == current_vs_hash && current_vs &&
            !current_vs->failed.load(std::memory_order_acquire) &&
            (async_shaders || current_vs->ready.load(std::memory_order_acquire) ||
             current_vs->ever_compiled.load(std::memory_order_acquire))) {
            current_vs_color_alpha_map = color_a_map;
            return true;
        }
        std::scoped_lock lock{mutex};
        if (auto it = vs_cache.find(canonical_hash); it != vs_cache.end()) {
            entry = it->second;
            hash = canonical_hash;
        }
    }

    if (!entry) {
        std::string msl_source = ShaderGen::GenerateVertexShaderMSL(setup, config, extra);
        if (msl_source.empty()) {
            vs_config_to_hash[cfg_hash] = 0;
            current_vs_color_alpha_map = {};
            return false;
        }
        u64 msl_hash = HashBytes(msl_source.data(), msl_source.size());
        msl_hash ^= extra.sanitize_mul ? 0x9E3779B97F4A7C15ULL : 0ULL;
        if (msl_hash == 0) {
            msl_hash = 1;
        }
        vs_config_to_hash[cfg_hash] = msl_hash;
        hash = msl_hash;
        {
            std::scoped_lock lock{mutex};
            if (auto it = vs_cache.find(msl_hash); it != vs_cache.end()) {
                entry = it->second;
            } else {
                entry = std::make_shared<CompiledFunctionEntry>();
                entry->sanitize_mul = extra.sanitize_mul;
                entry->msl_source = std::move(msl_source);
                entry->has_source.store(true, std::memory_order_release);
                vs_cache.emplace(msl_hash, entry);
                inserted = true;
            }
        }
    }

    if (entry->failed.load(std::memory_order_acquire) ||
        (!entry->ready.load(std::memory_order_acquire) &&
         !entry->has_source.load(std::memory_order_acquire))) {
        entry->failed.store(true, std::memory_order_release);
        current_vs_color_alpha_map = {};
        return false;
    }

    if (inserted) {
        std::scoped_lock mlk{manifest_mutex};
        if (manifest_vs.try_emplace(hash, ManifestVsRecord{
                                              .hash = hash,
                                              .sanitize_mul = entry->sanitize_mul,
                                              .msl_source = entry->msl_source,
                                          })
                .second) {
            manifest_dirty.store(true, std::memory_order_release);
        }
    }

    if (!entry->ready.load(std::memory_order_acquire)) {
        if (async_shaders) {
            // Queue cold VS Metal 4 library compilation asynchronously at USER_INITIATED QoS so
            // AzaharMetal.Emu never stalls 80-850 ms mid-gameplay on new vertex shaders.
            // Any must_wait PSO still compiles the VS synchronously inside BindPipeline(), and
            // warm manifest VS remain prewarmed at boot for AOT lit 3D fallbacks.
            if (!entry->started.load(std::memory_order_acquire) &&
                !entry->queued.exchange(true, std::memory_order_acq_rel)) {
                workers.QueueWork([this, vs_entry = entry]() {
                    EnsureWorkerUserInitiatedQoS();
                    if (stop_prewarm.load(std::memory_order_acquire)) return;
                    EnsureVertexCompiled(vs_entry, true);
                });
            }
        } else {
            EnsureVertexCompiled(entry, false);
        }
    }
    if (entry->failed.load(std::memory_order_acquire)) {
        current_vs_color_alpha_map = {};
        return false;
    }

    current_vs = entry;
    current_vs_hash = hash;
    current_is_trivial_vs = false;
    current_vs_color_alpha_map = color_a_map;
    return true;
}

void PipelineCache::UseTrivialVertexShader() {
    current_vs.reset();
    current_vs_hash = 0x5452495649414CULL; // "TRIVIAL"
    current_is_trivial_vs = true;
    current_vs_color_alpha_map = {};
}

void PipelineCache::EnsureFragmentCompiled(const std::shared_ptr<CompiledFunctionEntry>& entry,
                                           bool is_async) {
    if (!entry || entry->ready.load(std::memory_order_acquire)) {
        return;
    }
    bool expected = false;
    if (entry->started.compare_exchange_strong(expected, true, std::memory_order_acq_rel)) {
        @autoreleasepool {
            NSString* src = [[NSString alloc] initWithBytes:entry->msl_source.data()
                                                     length:entry->msl_source.size()
                                                   encoding:NSUTF8StringEncoding];
            NSError* err = nil;
            id<MTLLibrary> lib = nil;
            if (instance.IsMetal4Active()) {
                lib = CompileLibrary4(src, false, &err, is_async);
                entry->library = lib;
                if (!lib) {
                    LOG_WARNING(Render, "Metal 4 FS compile failed: {}",
                                err ? err.localizedDescription.UTF8String : "unknown");
                    entry->failed.store(true, std::memory_order_release);
                }
            } else {
                id<MTLDevice> dev = instance.GetDevice();
                MTLCompileOptions* opts = [[MTLCompileOptions alloc] init];
                opts.languageVersion = MTLLanguageVersion3_0;
                opts.fastMathEnabled = YES;
                @try {
                    lib = [dev newLibraryWithSource:src options:opts error:&err];
                    if (lib) {
                        entry->library = lib;
                        entry->function = [lib newFunctionWithName:@"guest_fs_main"];
                    }
                } @catch (NSException* ex) {
                    entry->function = nil;
                    instance.EmitDiagnostic(
                        "rb-metal",
                        std::string("metal_nsexception op=compile_fs name=") +
                            (ex.name ? ex.name.UTF8String : "unknown") + " reason=" +
                            (ex.reason ? ex.reason.UTF8String : "unknown"));
                }
                if (!entry->function) {
                    LOG_WARNING(Render, "Metal FS compile failed: {}",
                                err ? err.localizedDescription.UTF8String : "unknown");
                    entry->failed.store(true, std::memory_order_release);
                }
            }
            if (entry->library != nil || entry->function != nil) {
                entry->ever_compiled.store(true, std::memory_order_release);
                std::string().swap(entry->msl_source);
            }
            {
                std::scoped_lock lk{entry->compile_mutex};
                entry->ready.store(true, std::memory_order_release);
            }
            entry->compile_cv.notify_all();
        }
        return;
    }
    // Another thread claimed compilation; wait cleanly on its CV (never spin!).
    std::unique_lock lk{entry->compile_mutex};
    entry->compile_cv.wait(lk, [&] { return entry->ready.load(std::memory_order_acquire); });
}

u8 PipelineCache::PeekFSUsedTexMask(const Pica::RegsInternal& regs,
                                    u8 fs_overrides) const noexcept {
    u8 cfg_tex_mask = Pica::Shader::FSResource::AllTex;
    FSConfig config{regs, fs_overrides, &cfg_tex_mask};
    (void)config;
    return cfg_tex_mask;
}

void PipelineCache::UseFragmentShader(const Pica::RegsInternal& regs,
                                      const Pica::Shader::UserConfig& user, u8 fs_overrides,
                                      u8 metal_fs_flags) {
    u8 cfg_tex_mask = Pica::Shader::FSResource::AllTex;
    FSConfig config{regs, fs_overrides, &cfg_tex_mask};
    config.ApplyProfile(profile);
    const auto fb_color_fmt = regs.framebuffer.framebuffer.color_format.Value();
    const bool is_no_alpha_fb =
        fb_color_fmt == Pica::FramebufferRegs::ColorFormat::RGB565 ||
        fb_color_fmt == Pica::FramebufferRegs::ColorFormat::RGB8;
    if (config.framebuffer.alphablend_enable) {
        if (is_no_alpha_fb) {
            config.framebuffer.requested_alpha_blend.SetMinMaxEmulationDisabled();
        }
        const bool emul_rgb = config.framebuffer.requested_rgb_blend.RequiresMinMaxEmulation();
        const bool emul_alpha = config.framebuffer.requested_alpha_blend.RequiresMinMaxEmulation();
        if (!emul_rgb && !emul_alpha) {
            config.framebuffer.alphablend_enable.Assign(0);
        } else {
            // Metal disables fixed-function blending on BOTH RGB and Alpha when framebuffer-fetch
            // Min/Max emulation is active: populate any non-Min/Max companion channel with its real
            // PICA blend equation & factors instead of leaving it default-zeroed ({Add, Zero, Zero}).
            const auto& ab = regs.framebuffer.output_merger.alpha_blending;
            if (!emul_rgb) {
                config.framebuffer.requested_rgb_blend.eq = ab.blend_equation_rgb.Value();
                config.framebuffer.requested_rgb_blend.src_factor = ab.factor_source_rgb;
                config.framebuffer.requested_rgb_blend.dst_factor = ab.factor_dest_rgb;
            }
            if (!emul_alpha && !is_no_alpha_fb &&
                config.framebuffer.alpha_out_unused.Value() == 0) {
                config.framebuffer.requested_alpha_blend.eq = ab.blend_equation_a.Value();
                config.framebuffer.requested_alpha_blend.src_factor = ab.factor_source_a;
                config.framebuffer.requested_alpha_blend.dst_factor = ab.factor_dest_a;
            }
        }
    }
    // ScissorMode::Include is enforced dynamically via MTLScissorRect (no FS discard),
    // so merge Include and Disabled into one MSL shader & PSO!
    if (config.framebuffer.scissor_test_mode == Pica::RasterizerRegs::ScissorMode::Include) {
        config.framebuffer.scissor_test_mode.Assign(Pica::RasterizerRegs::ScissorMode::Disabled);
    }
    if (profile.vk_depth_map_in_vs) {
        config.framebuffer.custom_depth_map.Assign(0);
    }
    config.texture.lod_single_level.Assign(0);
    const u8 extra_lod_free = static_cast<u8>((metal_fs_flags >> 1u) & 0x7u);
    if (extra_lod_free != 0u) {
        config.texture.lod_free.Assign(
            config.texture.lod_free | (extra_lod_free & (cfg_tex_mask & 0x7u)));
    }
    const u8 extra_fs_flags = static_cast<u8>(
        metal_fs_flags & (ShaderGen::MetalFSFlag::Shadow2DUnshadowed |
                          ShaderGen::MetalFSFlag::Tex0FbFetch));
    u64 cfg_hash = config.Hash();
    cfg_hash = HashBytes(&user, sizeof(user), cfg_hash);
    cfg_hash = HashBytes(&extra_fs_flags, sizeof(extra_fs_flags), cfg_hash);

    if (auto map_it = fs_config_to_hash.find(cfg_hash); map_it != fs_config_to_hash.end()) {
        const u64 canonical_hash = map_it->second.canonical_hash;
        current_fs_diag_bits = map_it->second.diag_bits;
        if (canonical_hash == current_fs_hash && current_fs) {
            return;
        }
        std::shared_ptr<CompiledFunctionEntry> cached_entry;
        {
            std::scoped_lock lock{mutex};
            if (auto it = fs_cache.find(canonical_hash); it != fs_cache.end()) {
                cached_entry = it->second;
            }
        }
        if (cached_entry) {
            current_fs = std::move(cached_entry);
            current_fs_hash = canonical_hash;
            current_fs_writes_depth = current_fs->writes_depth;
            current_fs_uses_fb_fetch = current_fs->uses_fb_fetch;
            current_fs_used_tex_mask = current_fs->used_tex_mask;
            current_fs_alpha_test_never = current_fs->alpha_test_never;
            current_fs_uses_lighting = current_fs->uses_lighting;
            return;
        }
    }

    const u16 diag_bits = ComputeFsDiagBits(config);
    auto generated = ShaderGen::GenerateFragmentShaderMSL(config, user, profile, extra_fs_flags);
    const u8 meta_bits = (generated.writes_depth ? 0x01u : 0u) |
                         (generated.uses_framebuffer_fetch ? 0x02u : 0u) |
                         (generated.is_shadow_rendering ? 0x04u : 0u) |
                         (generated.alpha_test_never ? 0x08u : 0u) |
                         (generated.depth_only_noop ? 0x10u : 0u) |
                         (generated.gas_mode ? 0x20u : 0u) |
                         (generated.uses_lighting ? 0x40u : 0u);
    u64 msl_hash = HashBytes(generated.source.data(), generated.source.size());
    msl_hash = HashBytes(&meta_bits, sizeof(meta_bits), msl_hash);
    msl_hash = HashBytes(&generated.used_tex_mask, sizeof(generated.used_tex_mask), msl_hash);
    if (msl_hash == 0) {
        msl_hash = 1;
    }
    fs_config_to_hash[cfg_hash] = FsConfigCacheEntry{msl_hash, diag_bits};
    current_fs_diag_bits = diag_bits;
    if (msl_hash == current_fs_hash && current_fs) {
        return;
    }

    std::shared_ptr<CompiledFunctionEntry> entry;
    bool inserted_fs = false;
    {
        std::scoped_lock lock{mutex};
        if (auto it = fs_cache.find(msl_hash); it != fs_cache.end()) {
            entry = it->second;
        } else {
            entry = std::make_shared<CompiledFunctionEntry>();
            entry->writes_depth = generated.writes_depth;
            entry->uses_fb_fetch = generated.uses_framebuffer_fetch;
            entry->is_shadow = generated.is_shadow_rendering;
            entry->alpha_test_never = generated.alpha_test_never;
            entry->depth_only_noop = generated.depth_only_noop;
            entry->gas_mode = generated.gas_mode;
            entry->uses_lighting = generated.uses_lighting;
            entry->used_tex_mask = generated.used_tex_mask;
            entry->msl_source = std::move(generated.source);
            entry->has_source.store(!entry->msl_source.empty(), std::memory_order_release);
            fs_cache.emplace(msl_hash, entry);
            inserted_fs = true;
        }
    }
    if (inserted_fs && !entry->msl_source.empty()) {
        std::scoped_lock mlk{manifest_mutex};
        if (manifest_fs.try_emplace(msl_hash, ManifestFsRecord{
                                                  .hash = msl_hash,
                                                  .writes_depth = entry->writes_depth,
                                                  .uses_fb_fetch = entry->uses_fb_fetch,
                                                  .is_shadow = entry->is_shadow,
                                                  .alpha_test_never = entry->alpha_test_never,
                                                  .depth_only_noop = entry->depth_only_noop,
                                                  .gas_mode = entry->gas_mode,
                                                  .uses_lighting = entry->uses_lighting,
                                                  .used_tex_mask = entry->used_tex_mask,
                                                  .msl_source = entry->msl_source,
                                              })
                .second) {
            manifest_dirty.store(true, std::memory_order_release);
        }
    }

    // Do NOT queue a separate FS compile job on `workers`: BindPipeline compiles FS + PSO
    // inside a single atomic worker task via EnsureFragmentCompiled(), eliminating any
    // possibility of worker-pool starvation deadlock!
    current_fs = entry;
    current_fs_hash = msl_hash;
    current_fs_writes_depth = entry->writes_depth;
    current_fs_uses_fb_fetch = entry->uses_fb_fetch;
    current_fs_used_tex_mask = entry->used_tex_mask;
    current_fs_alpha_test_never = entry->alpha_test_never;
    current_fs_uses_lighting = entry->uses_lighting;
}

void PipelineCache::QueryBlendEmulation(const Pica::RegsInternal& regs, bool& rgb_emulation,
                                        bool& alpha_emulation) const {
    using Eq = Pica::FramebufferRegs::BlendEquation;
    using F = Pica::FramebufferRegs::BlendFactor;
    const auto& ab = regs.framebuffer.output_merger.alpha_blending;
    const bool enabled = regs.framebuffer.output_merger.alphablend_enable != 0;
    const auto fb_color_fmt = regs.framebuffer.framebuffer.color_format.Value();
    const bool is_no_alpha_fb =
        fb_color_fmt == Pica::FramebufferRegs::ColorFormat::RGB565 ||
        fb_color_fmt == Pica::FramebufferRegs::ColorFormat::RGB8;
    const u32 eff_mask = regs.framebuffer.framebuffer.allow_color_write != 0
                             ? (((regs.framebuffer.output_merger.depth_color_mask >> 8) & 0xFu) &
                                (is_no_alpha_fb ? 0x7u : 0xFu))
                             : 0u;
    const auto rgb_eq = ab.blend_equation_rgb.Value();
    const auto a_eq = ab.blend_equation_a.Value();
    rgb_emulation = enabled && (eff_mask & 0x7u) != 0 && (rgb_eq == Eq::Min || rgb_eq == Eq::Max) &&
                    (ab.factor_source_rgb != F::One || ab.factor_dest_rgb != F::One);
    alpha_emulation = enabled && (eff_mask & 0x8u) != 0 && (a_eq == Eq::Min || a_eq == Eq::Max) &&
                      (ab.factor_source_a != F::One || ab.factor_dest_a != F::One);
}

u64 PipelineCache::HashPipelineKey(const StaticPipelineInfo& st) const noexcept {
    u64 h = 14695981039346656037ULL;
    // Hash fields explicitly rather than raw sizeof(struct) so uninitialized C++ struct padding
    // in BlendingState / AttachmentInfo never varies across heap allocations (reset/reboot) and
    // breaks persistent .psomanifest / MTL4Archive pipeline cache keys.
    const u8 blend_bytes[9] = {
        static_cast<u8>(st.blending.blend_enable & 0xFFu),
        static_cast<u8>((st.blending.blend_enable >> 8) & 0xFFu),
        static_cast<u8>(st.blending.color_write_mask & 0xFFu),
        static_cast<u8>((st.blending.color_write_mask >> 8) & 0xFFu),
        static_cast<u8>(st.blending.logic_op),
        static_cast<u8>(st.blending.value & 0xFFu),
        static_cast<u8>((st.blending.value >> 8) & 0xFFu),
        static_cast<u8>((st.blending.value >> 16) & 0xFFu),
        static_cast<u8>((st.blending.value >> 24) & 0xFFu),
    };
    const u8 att_bytes[5] = {
        static_cast<u8>(st.attachments.color),
        static_cast<u8>(st.attachments.depth),
        st.attachments.sample_count,
        st.vertex_layout.binding_count,
        st.vertex_layout.attribute_count,
    };
    h = HashBytes(blend_bytes, sizeof(blend_bytes), h);
    h = HashBytes(att_bytes, sizeof(att_bytes), h);
    h = HashBytes(&st.vs_hash, sizeof(st.vs_hash), h);
    h = HashBytes(&st.fs_hash, sizeof(st.fs_hash), h);
    for (u32 b = 0; b < st.vertex_layout.binding_count && b < MAX_VERTEX_BINDINGS; ++b) {
        const u16 bv = st.vertex_layout.bindings[b].value;
        h = HashBytes(&bv, sizeof(bv), h);
    }
    for (u32 a = 0; a < st.vertex_layout.attribute_count && a < MAX_VERTEX_ATTRIBUTES; ++a) {
        const u32 av = st.vertex_layout.attributes[a].value;
        h = HashBytes(&av, sizeof(av), h);
    }
    h ^= st.is_trivial_vs ? 1ULL : 0ULL;
    h ^= st.is_shadow_rendering ? 2ULL : 0ULL;
    return h;
}

u64 PipelineCache::HashDepthStencilKey(const DepthStencilState& ds, u32 read_mask,
                                       u32 write_mask) const noexcept {
    return (static_cast<u64>(ds.value) << 16) | ((read_mask & 0xFFu) << 8) | (write_mask & 0xFFu);
}

id<MTLDepthStencilState> PipelineCache::GetOrCreateDepthStencil(const DepthStencilState& ds_in,
                                                                u32 read_mask, u32 write_mask) {
    DepthStencilState ds = ds_in;
    if (!ds.depth_test_enable) {
        ds.depth_write_enable.Assign(0);
        ds.depth_compare_op.Assign(Pica::FramebufferRegs::CompareFunc::Always);
    }
    if (!ds.stencil_test_enable) {
        ds.stencil_fail_op.Assign(Pica::FramebufferRegs::StencilAction::Keep);
        ds.stencil_pass_op.Assign(Pica::FramebufferRegs::StencilAction::Keep);
        ds.stencil_depth_fail_op.Assign(Pica::FramebufferRegs::StencilAction::Keep);
        ds.stencil_compare_op.Assign(Pica::FramebufferRegs::CompareFunc::Always);
        read_mask = 0xFFu;
        write_mask = 0xFFu;
    }
    const u64 key = HashDepthStencilKey(ds, read_mask, write_mask);
    if (auto it = depth_stencil_cache.find(key); it != depth_stencil_cache.end()) {
        return it->second;
    }

    @autoreleasepool {
        MTLDepthStencilDescriptor* desc = [[MTLDepthStencilDescriptor alloc] init];
        if (ds.depth_test_enable) {
            desc.depthCompareFunction = PicaToMTL::CompareFunc(ds.depth_compare_op);
            desc.depthWriteEnabled = ds.depth_write_enable ? YES : NO;
        } else {
            desc.depthCompareFunction = MTLCompareFunctionAlways;
            desc.depthWriteEnabled = NO;
        }

        if (ds.stencil_test_enable) {
            MTLStencilDescriptor* sd = [[MTLStencilDescriptor alloc] init];
            sd.stencilCompareFunction = PicaToMTL::CompareFunc(ds.stencil_compare_op);
            sd.stencilFailureOperation = PicaToMTL::StencilOp(ds.stencil_fail_op);
            sd.depthFailureOperation = PicaToMTL::StencilOp(ds.stencil_depth_fail_op);
            sd.depthStencilPassOperation = PicaToMTL::StencilOp(ds.stencil_pass_op);
            sd.readMask = read_mask;
            sd.writeMask = write_mask;
            desc.frontFaceStencil = sd;
            desc.backFaceStencil = sd;
        }

        id<MTLDepthStencilState> state =
            [instance.GetDevice() newDepthStencilStateWithDescriptor:desc];
        if (state) {
            depth_stencil_cache.emplace(key, state);
        }
        return state;
    }
}

MTLVertexDescriptor* PipelineCache::MakeVertexDescriptor(const VertexLayout& layout,
                                                           bool is_trivial_vs) const {
    MTLVertexDescriptor* vd = [MTLVertexDescriptor vertexDescriptor];
    std::array<u32, MAX_VERTEX_BINDINGS> binding_strides{};
    std::array<bool, MAX_VERTEX_BINDINGS> binding_fixed{};
    std::array<bool, MAX_VERTEX_BINDINGS> binding_used{};
    const u32 bind_count = std::min<u32>(layout.binding_count, MAX_VERTEX_BINDINGS);
    u32 first_b_idx = 0;
    u32 first_slot = 0;
    u32 first_stride = 0;
    for (u32 i = 0; i < bind_count; ++i) {
        const auto& b = layout.bindings[i];
        const u32 b_idx = b.binding.Value();
        if (b_idx >= MAX_VERTEX_BINDINGS) continue;
        const u32 slot = VERTEX_BUFFER_BASE_SLOT + b_idx;
        const u32 aligned_stride =
            Common::AlignUp<u32>(std::max<u32>(4u, b.byte_count.Value()), 4u);
        binding_strides[b_idx] = aligned_stride;
        binding_fixed[b_idx] = (b.fixed.Value() != 0);
        if (first_stride == 0) {
            first_b_idx = b_idx;
            first_slot = slot;
            first_stride = aligned_stride;
        }
    }
    std::array<bool, MAX_VERTEX_ATTRIBUTES> configured{};
    const u32 attr_count = std::min<u32>(layout.attribute_count, MAX_VERTEX_ATTRIBUTES);
    for (u32 i = 0; i < attr_count; ++i) {
        const auto& a = layout.attributes[i];
        u32 elem_count = 0;
        if (!ValidateVertexAttribute(a, binding_strides, elem_count)) {
            continue;
        }
        const u32 loc = a.location.Value();
        const u32 b_idx = a.binding.Value();
        vd.attributes[loc].bufferIndex = VERTEX_BUFFER_BASE_SLOT + b_idx;
        vd.attributes[loc].offset = a.offset.Value();
        vd.attributes[loc].format = PicaToMTL::VertexFormat(a.type.Value(), elem_count);
        configured[loc] = true;
        binding_used[b_idx] = true;
    }
    if (!is_trivial_vs && first_stride >= 4u) {
        for (u32 loc = 0; loc < MAX_VERTEX_ATTRIBUTES; ++loc) {
            if (!configured[loc]) {
                vd.attributes[loc].bufferIndex = first_slot;
                vd.attributes[loc].offset = 0;
                vd.attributes[loc].format =
                    (first_stride >= 16u) ? MTLVertexFormatFloat4 : MTLVertexFormatFloat;
            }
        }
    }
    binding_used.fill(false);
    for (u32 loc = 0; loc < MAX_VERTEX_ATTRIBUTES; ++loc) {
        if (vd.attributes[loc].format != MTLVertexFormatInvalid) {
            const NSUInteger slot = vd.attributes[loc].bufferIndex;
            if (slot >= VERTEX_BUFFER_BASE_SLOT &&
                slot < VERTEX_BUFFER_BASE_SLOT + MAX_VERTEX_BINDINGS) {
                binding_used[slot - VERTEX_BUFFER_BASE_SLOT] = true;
            }
        }
    }
    for (u32 b_idx = 0; b_idx < MAX_VERTEX_BINDINGS; ++b_idx) {
        if (!binding_used[b_idx] || binding_strides[b_idx] == 0) {
            continue;
        }
        const u32 slot = VERTEX_BUFFER_BASE_SLOT + b_idx;
        vd.layouts[slot].stride = binding_strides[b_idx];
        vd.layouts[slot].stepFunction =
            binding_fixed[b_idx] ? MTLVertexStepFunctionConstant : MTLVertexStepFunctionPerVertex;
        vd.layouts[slot].stepRate = binding_fixed[b_idx] ? 0 : 1;
    }
    return vd;
}

MTLRenderPipelineDescriptor* PipelineCache::MakeRenderPipelineDescriptor(
    const StaticPipelineInfo& st, id<MTLFunction> vs_fn, id<MTLFunction> fs_fn,
    MTLPixelFormat color_fmt, MTLPixelFormat depth_fmt, MTLPixelFormat stencil_fmt,
    bool uses_fb_fetch) const {
    MTLRenderPipelineDescriptor* desc = [[MTLRenderPipelineDescriptor alloc] init];
    desc.vertexFunction = vs_fn;
    desc.fragmentFunction = fs_fn;
    desc.vertexDescriptor = MakeVertexDescriptor(st.vertex_layout, st.is_trivial_vs);
    desc.rasterSampleCount = std::max<NSUInteger>(1u, st.attachments.sample_count);

    if (st.is_shadow_rendering) {
        MTLRenderPipelineColorAttachmentDescriptor* ca = desc.colorAttachments[0];
        ca.pixelFormat =
            (color_fmt != MTLPixelFormatInvalid) ? color_fmt : MTLPixelFormatR32Uint;
        ca.writeMask = MTLColorWriteMaskAll;
        ca.blendingEnabled = NO;
    } else if (color_fmt != MTLPixelFormatInvalid) {
        MTLRenderPipelineColorAttachmentDescriptor* ca = desc.colorAttachments[0];
        ca.pixelFormat = color_fmt;

        u32 mask = st.blending.color_write_mask;
        if (!st.blending.blend_enable &&
            st.blending.logic_op == Pica::FramebufferRegs::LogicOp::NoOp) {
            mask = 0;
        }
        if (IsRgbOnlyColorFormat(st.attachments.color)) {
            mask &= 0x7u;
        }
        ca.writeMask = PicaToMTL::ColorWriteMask(mask);

        const bool hw_blend = (st.blending.blend_enable != 0) &&
                              !st.blending.rgb_blend_emulation &&
                              !st.blending.alpha_blend_emulation;
        if (hw_blend) {
            ca.blendingEnabled = YES;
            ca.rgbBlendOperation = PicaToMTL::BlendEquation(st.blending.color_blend_eq);
            ca.sourceRGBBlendFactor = PicaToMTL::BlendFunc(st.blending.src_color_blend_factor);
            ca.destinationRGBBlendFactor =
                SanitizeDestBlendFactor(PicaToMTL::BlendFunc(st.blending.dst_color_blend_factor));
            ca.alphaBlendOperation = PicaToMTL::BlendEquation(st.blending.alpha_blend_eq);
            ca.sourceAlphaBlendFactor =
                PicaToMTL::BlendFunc(st.blending.src_alpha_blend_factor);
            ca.destinationAlphaBlendFactor = SanitizeDestBlendFactor(
                PicaToMTL::BlendFunc(st.blending.dst_alpha_blend_factor));
        }
    }

    if (!st.is_shadow_rendering && depth_fmt != MTLPixelFormatInvalid) {
        desc.depthAttachmentPixelFormat = depth_fmt;
        if (stencil_fmt != MTLPixelFormatInvalid) {
            desc.stencilAttachmentPixelFormat = stencil_fmt;
        }
    }
    return desc;
}

bool PipelineCache::CanArchivePipeline(const StaticPipelineInfo& st, MTLPixelFormat color_fmt,
                                       const CompiledFunctionEntry* fs_ref) const noexcept {
    // Exclude pipelines whose fragment stage Apple's AGX/LLVM compiler strips out as a no-op
    // (attachmentless shadow, no color target, zero color write mask, alpha_test_never, or
    // depth_only_noop), which otherwise causes gpuarchiver serializeToURL: to fail with
    // "expecting 'fragment' stage in pipeline no. 'N'".
    if (st.is_shadow_rendering || (st.is_trivial_vs && !trivial_vs_archivable)) {
        return false;
    }
    if (color_fmt == MTLPixelFormatInvalid) {
        return false;
    }
    u32 mask = st.blending.color_write_mask;
    if (!st.blending.blend_enable &&
        st.blending.logic_op == Pica::FramebufferRegs::LogicOp::NoOp) {
        mask = 0;
    }
    if (IsRgbOnlyColorFormat(st.attachments.color)) {
        mask &= 0x7u;
    }
    if (mask == 0) {
        return false;
    }
    // Exclude mathematically no-op destination-preserving blends on all active color/alpha
    // channels (Add(Zero, One)), which Apple's AGX compiler can strip down to a stub without a
    // fragment stage and fail gpuarchiver.
    if (st.blending.blend_enable != 0 && st.blending.rgb_blend_emulation == 0 &&
        st.blending.alpha_blend_emulation == 0) {
        using BF = Pica::FramebufferRegs::BlendFactor;
        using BE = Pica::FramebufferRegs::BlendEquation;
        const bool noop_rgb = st.blending.color_blend_eq == BE::Add &&
                              st.blending.src_color_blend_factor == BF::Zero &&
                              st.blending.dst_color_blend_factor == BF::One;
        const bool noop_a = st.blending.alpha_blend_eq == BE::Add &&
                            st.blending.src_alpha_blend_factor == BF::Zero &&
                            st.blending.dst_alpha_blend_factor == BF::One;
        const bool rgb_active = (mask & 0x7u) != 0;
        const bool alpha_active = (mask & 0x8u) != 0;
        if ((!rgb_active || noop_rgb) && (!alpha_active || noop_a)) {
            return false;
        }
    }
    if (fs_ref && (fs_ref->alpha_test_never || fs_ref->depth_only_noop || fs_ref->gas_mode ||
                   fs_ref->uses_fb_fetch)) {
        return false;
    }
    return true;
}

id<MTLRenderPipelineState> PipelineCache::TryLookupBinaryArchive(
    const StaticPipelineInfo& st, id<MTLFunction> vs_fn, id<MTLFunction> fs_fn,
    MTLPixelFormat color_fmt, MTLPixelFormat depth_fmt, MTLPixelFormat stencil_fmt) {
    if (!vs_fn || !fs_fn || !CanArchivePipeline(st, color_fmt, nullptr)) {
        return nil;
    }
    @autoreleasepool {
        // Non-blocking shared try_lock: AzaharMetal.Emu must NEVER stall behind archive_worker
        // while it adds new PSOs or serializes MTLBinaryArchive to disk during a cold burst!
        std::shared_lock lk{archive_mutex, std::try_to_lock};
        if (!lk.owns_lock()) return nil;
        NSArray<id<MTLBinaryArchive>>* archives = ActiveBinaryArchivesLocked();
        if (!archives) return nil;
        id<MTLRenderPipelineState> pso = nil;
        @try {
            MTLRenderPipelineDescriptor* desc =
                MakeRenderPipelineDescriptor(st, vs_fn, fs_fn, color_fmt, depth_fmt, stencil_fmt);
            desc.binaryArchives = archives;
            NSError* err = nil;
            pso = [instance.GetDevice()
                newRenderPipelineStateWithDescriptor:desc
                                             options:MTLPipelineOptionFailOnBinaryArchiveMiss
                                          reflection:nil
                                               error:&err];
        } @catch (NSException* ex) {
            pso = nil;
            instance.EmitDiagnostic(
                "rb-metal",
                std::string("metal_nsexception op=archive_try_lookup name=") +
                    (ex.name ? ex.name.UTF8String : "unknown") + " reason=" +
                    (ex.reason ? ex.reason.UTF8String : "unknown"));
        }
        if (pso) {
            instance.Metrics().binary_archive_hits.fetch_add(1, std::memory_order_relaxed);
        }
        return pso;
    }
}

id<MTLRenderPipelineState> PipelineCache::BuildRenderPipelineSync(const StaticPipelineInfo& st,
                                                                  id<MTLFunction> vs_fn,
                                                                  id<MTLFunction> fs_fn,
                                                                  MTLPixelFormat color_fmt,
                                                                  MTLPixelFormat depth_fmt,
                                                                  MTLPixelFormat stencil_fmt,
                                                                  bool add_to_archive,
                                                                  bool is_async,
                                                                  bool uses_fb_fetch) {
    if (!vs_fn || !fs_fn) return nil;

    // Attachmentless shadow, depth-only / zero-color-write, and non-archivable trivial-VS
    // pipelines can poison MTLBinaryArchive serialization on iOS drivers; keep them in memory only.
    const bool use_archive = add_to_archive && !uses_fb_fetch &&
                             CanArchivePipeline(st, color_fmt, nullptr);

    @autoreleasepool {
        id<MTLDevice> dev = instance.GetDevice();
        MTLRenderPipelineDescriptor* desc = MakeRenderPipelineDescriptor(
            st, vs_fn, fs_fn, color_fmt, depth_fmt, stencil_fmt, uses_fb_fetch);

        NSError* err = nil;
        id<MTLRenderPipelineState> pso = nil;
        id<MTLBinaryArchive> local_archive = nil;
        if (use_archive && instance.SupportsBinaryArchives()) {
            // Shared read lock allows parallel zero-compile archive lookups across PSO workers
            // while excluding concurrent archive mutation/serialization on archive_worker.
            // On synchronous emulation-thread builds (!is_async), use try_to_lock so emu never
            // stalls behind archive_worker disk serialization or archive adds!
            std::shared_lock lk{archive_mutex, std::defer_lock};
            const bool locked = is_async ? (lk.lock(), true) : lk.try_lock();
            if (locked) {
                local_archive = write_archive;
                NSArray<id<MTLBinaryArchive>>* archives = ActiveBinaryArchivesLocked();
                if (archives) {
                    @try {
                        desc.binaryArchives = archives;
                        pso = [dev newRenderPipelineStateWithDescriptor:desc
                                                                options:MTLPipelineOptionFailOnBinaryArchiveMiss
                                                             reflection:nil
                                                                  error:&err];
                    } @catch (NSException* ex) {
                        pso = nil;
                        instance.EmitDiagnostic(
                            "rb-metal",
                            std::string("metal_nsexception op=archive_lookup name=") +
                                (ex.name ? ex.name.UTF8String : "unknown") + " reason=" +
                                (ex.reason ? ex.reason.UTF8String : "unknown"));
                    }
                    if (pso) {
                        instance.Metrics().binary_archive_hits.fetch_add(1, std::memory_order_relaxed);
                        return pso;
                    }
                    err = nil;
                    desc.binaryArchives = nil;
                }
            }
        }

        // Only count true Metal backend compilations (binary archive misses) in pso_comp so
        // telemetry accurately separates archive hits from cold pipeline compilations.
        if (is_async) {
            instance.Metrics().pso_async_compiles.fetch_add(1, std::memory_order_relaxed);
        } else {
            instance.Metrics().pso_sync_compiles.fetch_add(1, std::memory_order_relaxed);
        }

        @try {
            pso = [dev newRenderPipelineStateWithDescriptor:desc error:&err];
        } @catch (NSException* ex) {
            pso = nil;
            instance.EmitDiagnostic(
                "rb-metal",
                std::string("metal_nsexception op=build_pso name=") +
                    (ex.name ? ex.name.UTF8String : "unknown") + " reason=" +
                    (ex.reason ? ex.reason.UTF8String : "unknown"));
        }
        if (!pso) {
            LOG_WARNING(Render, "Metal PSO creation failed: {}",
                        err ? err.localizedDescription.UTF8String : "unknown");
            return nil;
        }

        if (use_archive && instance.SupportsBinaryArchives()) {
            // Offload addRenderPipelineFunctionsWithDescriptor: to the background serial archive
            // writer with a decoupled descriptor copy so synchronous PSO builds never stall twice!
            MTLRenderPipelineDescriptor* archive_desc = [desc copy];
            archive_desc.binaryArchives = nil;
            archive_worker.QueueWork([this, archive_desc, local_archive]() {
                EnsureWorkerUtilityQoS();
                @autoreleasepool {
                    std::unique_lock lk{archive_mutex};
                    id<MTLBinaryArchive> target_archive =
                        local_archive ? local_archive : write_archive;
                    if (write_archive && write_archive == target_archive) {
                        NSError* archErr = nil;
                        @try {
                            if ([write_archive
                                    addRenderPipelineFunctionsWithDescriptor:archive_desc
                                                                       error:&archErr]) {
                                session_archive_descriptors.push_back(archive_desc);
                                archive_dirty.store(true, std::memory_order_release);
                                archive_dirty_count.fetch_add(1, std::memory_order_relaxed);
                            }
                        } @catch (NSException* ex) {
                            instance.EmitDiagnostic(
                                "rb-metal",
                                std::string("metal_nsexception op=archive_add name=") +
                                    (ex.name ? ex.name.UTF8String : "unknown") + " reason=" +
                                    (ex.reason ? ex.reason.UTF8String : "unknown"));
                        }
                    }
                }
            });
        }
        return pso;
    }
}

id<MTLRenderPipelineState> PipelineCache::TryLookupArchive4(
    const StaticPipelineInfo& st, id<MTLLibrary> vs_lib, NSString* vs_name, id<MTLLibrary> fs_lib,
    NSString* fs_name, MTLPixelFormat color_fmt, u64 pipeline_key, bool uses_fb_fetch) {
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        // Never invoke [MTL4Archive newRenderPipelineStateWithDescriptor:error:] directly on the
        // emulation thread (AGXMetalG17P can trigger uncatchable C-level MTLReportFailure).
        // Resolve warm AOT hits exclusively via non-capturing compiler4_twins + lookupArchives.
        if (!vs_lib || !vs_name || !fs_lib || !fs_name || st.is_shadow_rendering ||
            uses_fb_fetch || pipeline_key == 0 || color_fmt == MTLPixelFormatInvalid) {
            return nil;
        }
        NSMutableArray<id<MTL4Archive>>* arch_list = nil;
        {
            std::shared_lock alk{archive_mutex, std::try_to_lock};
            if (!alk.owns_lock() || !archived_pso_keys.contains(pipeline_key) ||
                read_archives4.empty()) {
                return nil;
            }
            arch_list = [NSMutableArray arrayWithCapacity:read_archives4.size()];
            for (const auto& entry : read_archives4) {
                if (entry.archive) {
                    [arch_list addObject:(id<MTL4Archive>)entry.archive];
                }
            }
        }
        if (!arch_list || arch_list.count == 0) {
            return nil;
        }

        // Acquire a free twin slot without blocking EmuThread.
        std::size_t slot = 0;
        std::unique_lock<std::mutex> twin_lk;
        const std::size_t start_slot =
            twin_compile4_rr.fetch_add(1u, std::memory_order_relaxed) % kTwinCompile4Slots;
        bool acquired = false;
        for (std::size_t i = 0; i < kTwinCompile4Slots; ++i) {
            const std::size_t cand = (start_slot + i) % kTwinCompile4Slots;
            std::unique_lock<std::mutex> try_lk{archive_lookup4_mutexes[cand], std::try_to_lock};
            if (try_lk.owns_lock()) {
                slot = cand;
                twin_lk = std::move(try_lk);
                acquired = true;
                break;
            }
        }
        if (!acquired) {
            return nil;
        }
        if (!compiler4_twins[slot]) {
            if (id<MTLDevice> dev = instance.GetDevice()) {
                MTL4CompilerDescriptor* twin_desc = [[MTL4CompilerDescriptor alloc] init];
                twin_desc.label =
                    [NSString stringWithFormat:@"AzaharMetal.PsoTwinCompiler4.%zu", slot];
                NSError* cerr = nil;
                compiler4_twins[slot] = [dev newCompilerWithDescriptor:twin_desc error:&cerr];
            }
        }
        id comp_obj = compiler4_twins[slot] ? compiler4_twins[slot] : instance.GetCompiler4();
        if (!comp_obj) {
            return nil;
        }
        compiler4_arenas_dirty.store(true, std::memory_order_relaxed);

        @autoreleasepool {
            MTL4LibraryFunctionDescriptor* vs_fd = [[MTL4LibraryFunctionDescriptor alloc] init];
            vs_fd.library = vs_lib;
            vs_fd.name = vs_name;
            MTL4LibraryFunctionDescriptor* fs_fd = [[MTL4LibraryFunctionDescriptor alloc] init];
            fs_fd.library = fs_lib;
            fs_fd.name = fs_name;

            MTL4RenderPipelineDescriptor* desc4 = [[MTL4RenderPipelineDescriptor alloc] init];
            desc4.vertexFunctionDescriptor = vs_fd;
            desc4.fragmentFunctionDescriptor = fs_fd;
            desc4.vertexDescriptor = MakeVertexDescriptor(st.vertex_layout, st.is_trivial_vs);
            desc4.rasterSampleCount = std::max<NSUInteger>(1u, st.attachments.sample_count);

            const bool hw_blend = (st.blending.blend_enable != 0) &&
                                  !st.blending.rgb_blend_emulation &&
                                  !st.blending.alpha_blend_emulation;
            MTL4RenderPipelineColorAttachmentDescriptor* ca = desc4.colorAttachments[0];
            ca.pixelFormat = color_fmt;
            u32 mask = st.blending.color_write_mask;
            if (!st.blending.blend_enable &&
                st.blending.logic_op == Pica::FramebufferRegs::LogicOp::NoOp) {
                mask = 0;
            }
            if (IsRgbOnlyColorFormat(st.attachments.color)) {
                mask &= 0x7u;
            }
            ca.writeMask = PicaToMTL::ColorWriteMask(mask);
            ca.blendingState = hw_blend ? MTL4BlendStateEnabled : MTL4BlendStateDisabled;
            if (hw_blend) {
                ca.rgbBlendOperation = PicaToMTL::BlendEquation(st.blending.color_blend_eq);
                ca.sourceRGBBlendFactor =
                    PicaToMTL::BlendFunc(st.blending.src_color_blend_factor);
                ca.destinationRGBBlendFactor = SanitizeDestBlendFactor(
                    PicaToMTL::BlendFunc(st.blending.dst_color_blend_factor));
                ca.alphaBlendOperation = PicaToMTL::BlendEquation(st.blending.alpha_blend_eq);
                ca.sourceAlphaBlendFactor =
                    PicaToMTL::BlendFunc(st.blending.src_alpha_blend_factor);
                ca.destinationAlphaBlendFactor = SanitizeDestBlendFactor(
                    PicaToMTL::BlendFunc(st.blending.dst_alpha_blend_factor));
            }

            MTL4CompilerTaskOptions* topts = [[MTL4CompilerTaskOptions alloc] init];
            topts.lookupArchives = arch_list;

            NSError* err = nil;
            id<MTLRenderPipelineState> pso = nil;
            const auto t0 = std::chrono::steady_clock::now();
            @try {
                pso = [(id<MTL4Compiler>)comp_obj
                    newRenderPipelineStateWithDescriptor:desc4
                                     compilerTaskOptions:topts
                                                   error:&err];
            } @catch (NSException* ex) {
                pso = nil;
                instance.EmitDiagnostic(
                    "rb-metal",
                    std::string("metal_nsexception op=archive_lookup4 name=") +
                        (ex.name ? ex.name.UTF8String : "unknown") + " reason=" +
                        (ex.reason ? ex.reason.UTF8String : "unknown"));
            }
            const auto elapsed_us = std::chrono::duration_cast<std::chrono::microseconds>(
                                        std::chrono::steady_clock::now() - t0)
                                        .count();
            if (pso) {
                if (elapsed_us < 15000) {
                    instance.Metrics().binary_archive_hits.fetch_add(1, std::memory_order_relaxed);
                } else {
                    instance.Metrics().pso_sync_compiles.fetch_add(1, std::memory_order_relaxed);
                }
            }
            return pso;
        }
    }
#else
    (void)st;
    (void)vs_lib;
    (void)vs_name;
    (void)fs_lib;
    (void)fs_name;
    (void)color_fmt;
    (void)pipeline_key;
    (void)uses_fb_fetch;
#endif
    return nil;
}

id<MTLRenderPipelineState> PipelineCache::BuildRenderPipeline4(
    const StaticPipelineInfo& st, id<MTLLibrary> vs_lib, NSString* vs_name, id<MTLLibrary> fs_lib,
    NSString* fs_name, MTLPixelFormat color_fmt, bool add_to_archive, bool is_async,
    bool uses_fb_fetch, u64 pipeline_key) {
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        if (!vs_lib || !vs_name || !fs_lib || !fs_name) {
            return nil;
        }
        @autoreleasepool {
            MTL4LibraryFunctionDescriptor* vs_fd = [[MTL4LibraryFunctionDescriptor alloc] init];
            vs_fd.library = vs_lib;
            vs_fd.name = vs_name;
            MTL4LibraryFunctionDescriptor* fs_fd = [[MTL4LibraryFunctionDescriptor alloc] init];
            fs_fd.library = fs_lib;
            fs_fd.name = fs_name;

            MTL4RenderPipelineDescriptor* desc4 = [[MTL4RenderPipelineDescriptor alloc] init];
            desc4.vertexFunctionDescriptor = vs_fd;
            desc4.fragmentFunctionDescriptor = fs_fd;
            desc4.vertexDescriptor = MakeVertexDescriptor(st.vertex_layout, st.is_trivial_vs);
            desc4.rasterSampleCount = std::max<NSUInteger>(1u, st.attachments.sample_count);

            const bool hw_blend = (st.blending.blend_enable != 0) &&
                                  !st.blending.rgb_blend_emulation &&
                                  !st.blending.alpha_blend_emulation;
            if (st.is_shadow_rendering) {
                MTL4RenderPipelineColorAttachmentDescriptor* ca = desc4.colorAttachments[0];
                ca.pixelFormat =
                    (color_fmt != MTLPixelFormatInvalid) ? color_fmt : MTLPixelFormatR32Uint;
                ca.writeMask = MTLColorWriteMaskAll;
                ca.blendingState = MTL4BlendStateDisabled;
            } else if (color_fmt != MTLPixelFormatInvalid) {
                MTL4RenderPipelineColorAttachmentDescriptor* ca = desc4.colorAttachments[0];
                ca.pixelFormat = color_fmt;
                u32 mask = st.blending.color_write_mask;
                if (!st.blending.blend_enable &&
                    st.blending.logic_op == Pica::FramebufferRegs::LogicOp::NoOp) {
                    mask = 0;
                }
                if (IsRgbOnlyColorFormat(st.attachments.color)) {
                    mask &= 0x7u;
                }
                ca.writeMask = PicaToMTL::ColorWriteMask(mask);
                ca.blendingState = hw_blend ? MTL4BlendStateEnabled : MTL4BlendStateDisabled;
                if (hw_blend) {
                    ca.rgbBlendOperation = PicaToMTL::BlendEquation(st.blending.color_blend_eq);
                    ca.sourceRGBBlendFactor =
                        PicaToMTL::BlendFunc(st.blending.src_color_blend_factor);
                    ca.destinationRGBBlendFactor = SanitizeDestBlendFactor(
                        PicaToMTL::BlendFunc(st.blending.dst_color_blend_factor));
                    ca.alphaBlendOperation = PicaToMTL::BlendEquation(st.blending.alpha_blend_eq);
                    ca.sourceAlphaBlendFactor =
                        PicaToMTL::BlendFunc(st.blending.src_alpha_blend_factor);
                    ca.destinationAlphaBlendFactor = SanitizeDestBlendFactor(
                        PicaToMTL::BlendFunc(st.blending.dst_alpha_blend_factor));
                }
            } else {
                MTL4RenderPipelineColorAttachmentDescriptor* ca = desc4.colorAttachments[0];
                ca.pixelFormat = MTLPixelFormatInvalid;
                ca.blendingState = MTL4BlendStateDisabled;
            }

            const bool use_archive = add_to_archive && !st.is_shadow_rendering && !uses_fb_fetch;
            bool already_archived = false;
            NSMutableArray<id<MTL4Archive>>* arch_list = nil;
            if (use_archive) {
                std::shared_lock alk{archive_mutex, std::defer_lock};
                if (is_async) {
                    alk.lock();
                } else {
                    alk.try_lock();
                }
                if (alk.owns_lock()) {
                    already_archived =
                        (pipeline_key != 0 && archived_pso_keys.contains(pipeline_key));
                    if (!read_archives4.empty()) {
                        arch_list = [NSMutableArray arrayWithCapacity:read_archives4.size()];
                        for (const auto& entry : read_archives4) {
                            if (entry.archive) {
                                [arch_list addObject:(id<MTL4Archive>)entry.archive];
                            }
                        }
                    }
                }
            }

            MTL4CompilerTaskOptions* topts = nil;
            if (arch_list && arch_list.count > 0) {
                topts = [[MTL4CompilerTaskOptions alloc] init];
                topts.lookupArchives = arch_list;
            }
            const bool should_capture =
                use_archive && !(already_archived && arch_list && arch_list.count > 0);

            if (!is_async) {
                high_prio_compile4_waiters.fetch_add(1, std::memory_order_acq_rel);
            }
            SCOPE_EXIT({
                if (!is_async) {
                    high_prio_compile4_waiters.fetch_sub(1, std::memory_order_acq_rel);
                }
            });

            id<MTLRenderPipelineState> pso = nil;
            bool captured_new = false;
            bool missed_archive = false;
            bool used_sync_fallback = false;
            const bool fast_twin_lookup = !should_capture && already_archived && topts != nil;
            if (is_async && !fast_twin_lookup) {
                for (u32 s = 0;
                     s < 8u && high_prio_compile4_waiters.load(std::memory_order_acquire) > 0;
                     ++s) {
                    std::this_thread::sleep_for(std::chrono::milliseconds(1));
                }
            }
            auto acquire_twin_slot = [&](std::size_t& out_slot,
                                         std::unique_lock<std::mutex>& out_lk) -> id {
                const std::size_t start_slot =
                    twin_compile4_rr.fetch_add(1u, std::memory_order_relaxed) % kTwinCompile4Slots;
                bool acquired = false;
                for (std::size_t i = 0; i < kTwinCompile4Slots; ++i) {
                    const std::size_t cand = (start_slot + i) % kTwinCompile4Slots;
                    std::unique_lock<std::mutex> try_lk{archive_lookup4_mutexes[cand],
                                                        std::try_to_lock};
                    if (try_lk.owns_lock()) {
                        out_slot = cand;
                        out_lk = std::move(try_lk);
                        acquired = true;
                        break;
                    }
                }
                if (!acquired) {
                    out_slot = start_slot;
                    out_lk = std::unique_lock<std::mutex>{archive_lookup4_mutexes[out_slot]};
                }
                if (!compiler4_twins[out_slot]) {
                    if (id<MTLDevice> dev = instance.GetDevice()) {
                        MTL4CompilerDescriptor* twin_desc = [[MTL4CompilerDescriptor alloc] init];
                        twin_desc.label = [NSString
                            stringWithFormat:@"AzaharMetal.PsoTwinCompiler4.%zu", out_slot];
                        NSError* cerr = nil;
                        compiler4_twins[out_slot] =
                            [dev newCompilerWithDescriptor:twin_desc error:&cerr];
                    }
                }
                return compiler4_twins[out_slot] ? compiler4_twins[out_slot]
                                                 : instance.GetCompiler4();
            };
            {
                // Serialize cold/capturing Metal 4 LLVM/AGX PSO compilations separately from warm
                // parallel compiler4_twins archive lookups so warm hits deserialize 3x in parallel
                // without stalling behind cold compiles. If a foreground !is_async compile finds
                // compile4_mutex held by a background worker, fall back immediately to
                // compiler4_sync and schedule a low-priority background capture so even sync UI/FX
                // pipelines enter the persistent AOT archive.
                // Lock order: compile4_mutex -> sync_compile4_mutex ->
                // archive_lookup4_mutexes[0..2] -> compile_lib4_mutexes[0..3] ->
                // serializer4_mutex -> archive_mutex.
                std::unique_lock<std::mutex> c4_lk;
                std::unique_lock<std::mutex> sync_lk;
                std::unique_lock<std::mutex> twin_lk;
                std::size_t twin_slot = 0;
                id twin_comp = nil;
                if (fast_twin_lookup) {
                    twin_comp = acquire_twin_slot(twin_slot, twin_lk);
                } else if (!is_async) {
                    c4_lk = std::unique_lock<std::mutex>{compile4_mutex, std::try_to_lock};
                    if (!c4_lk.owns_lock()) {
                        sync_lk = std::unique_lock<std::mutex>{sync_compile4_mutex};
                        used_sync_fallback = true;
                    }
                } else {
                    c4_lk = std::unique_lock<std::mutex>{compile4_mutex};
                }
                std::shared_lock cap_lk{serializer4_mutex, std::defer_lock};
                if (!used_sync_fallback && should_capture) {
                    if (is_async) {
                        cap_lk.lock();
                    } else {
                        cap_lk.try_lock();
                    }
                }
                const bool capturing = (!used_sync_fallback && should_capture &&
                                        cap_lk.owns_lock() && compiler4_capturing);
                id comp_obj = nil;
                if (used_sync_fallback) {
                    if (!compiler4_sync) {
                        if (id<MTLDevice> dev = instance.GetDevice()) {
                            MTL4CompilerDescriptor* sync_desc =
                                [[MTL4CompilerDescriptor alloc] init];
                            sync_desc.label = @"AzaharMetal.PsoSyncCompiler4";
                            NSError* cerr = nil;
                            compiler4_sync =
                                [dev newCompilerWithDescriptor:sync_desc error:&cerr];
                        }
                    }
                    comp_obj = compiler4_sync ? compiler4_sync : instance.GetCompiler4();
                } else if (capturing) {
                    comp_obj = compiler4_capturing;
                } else {
                    if (cap_lk.owns_lock()) {
                        cap_lk.unlock();
                    }
                    comp_obj = twin_lk.owns_lock() ? twin_comp : acquire_twin_slot(twin_slot, twin_lk);
                }
                if (!comp_obj) {
                    return nil;
                }
                compiler4_arenas_dirty.store(true, std::memory_order_relaxed);

                if (!fast_twin_lookup && !used_sync_fallback) {
                    u32 max_vtx_off = 0;
                    u32 unaligned_vtx = 0;
                    u32 max_vtx_stride = 0;
                    const u32 b_n = std::min<u32>(st.vertex_layout.binding_count, MAX_VERTEX_BINDINGS);
                    for (u32 bi = 0; bi < b_n; ++bi) {
                        max_vtx_stride = std::max<u32>(
                            max_vtx_stride, st.vertex_layout.bindings[bi].byte_count.Value());
                    }
                    const u32 a_n =
                        std::min<u32>(st.vertex_layout.attribute_count, MAX_VERTEX_ATTRIBUTES);
                    for (u32 ai = 0; ai < a_n; ++ai) {
                        const auto& attr = st.vertex_layout.attributes[ai];
                        if (attr.size.Value() == 0) continue;
                        const u32 off = attr.offset.Value();
                        max_vtx_off = std::max(max_vtx_off, off);
                        if ((off % 4u) != 0) ++unaligned_vtx;
                    }
                    char diag[384];
                    std::snprintf(
                        diag, sizeof(diag),
                        "m4_pso vs=%llx fs=%llx cfmt=%u blend=%u mask=%u b=%u a=%u maxs=%u maxo=%u unal=%u "
                        "sh=%u triv=%u arch=%u fb=%u emul=%u,%u eq=%u,%u sf=%u,%u df=%u,%u cap=%u",
                        static_cast<unsigned long long>(st.vs_hash),
                        static_cast<unsigned long long>(st.fs_hash),
                        static_cast<unsigned>(st.is_shadow_rendering ? MTLPixelFormatInvalid
                                                                     : color_fmt),
                        static_cast<unsigned>(hw_blend ? 1u : 0u),
                        static_cast<unsigned>(st.blending.color_write_mask),
                        static_cast<unsigned>(st.vertex_layout.binding_count),
                        static_cast<unsigned>(st.vertex_layout.attribute_count),
                        static_cast<unsigned>(max_vtx_stride),
                        static_cast<unsigned>(max_vtx_off),
                        static_cast<unsigned>(unaligned_vtx),
                        st.is_shadow_rendering ? 1u : 0u, st.is_trivial_vs ? 1u : 0u,
                        static_cast<unsigned>(arch_list ? arch_list.count : 0),
                        uses_fb_fetch ? 1u : 0u,
                        static_cast<unsigned>(st.blending.rgb_blend_emulation),
                        static_cast<unsigned>(st.blending.alpha_blend_emulation),
                        static_cast<unsigned>(st.blending.color_blend_eq.Value()),
                        static_cast<unsigned>(st.blending.alpha_blend_eq.Value()),
                        static_cast<unsigned>(st.blending.src_color_blend_factor.Value()),
                        static_cast<unsigned>(st.blending.src_alpha_blend_factor.Value()),
                        static_cast<unsigned>(st.blending.dst_color_blend_factor.Value()),
                        static_cast<unsigned>(st.blending.dst_alpha_blend_factor.Value()),
                        capturing ? 1u : 0u);
                    Metal::SetCrashBreadcrumb(diag);
                }

                NSError* err = nil;
                const auto compile_t0 = std::chrono::steady_clock::now();
                @try {
                    pso = [(id<MTL4Compiler>)comp_obj
                        newRenderPipelineStateWithDescriptor:desc4
                                         compilerTaskOptions:topts
                                                       error:&err];
                } @catch (NSException* ex) {
                    pso = nil;
                    instance.EmitDiagnostic(
                        "rb-metal",
                        std::string("metal_nsexception op=build_pso4 name=") +
                            (ex.name ? ex.name.UTF8String : "unknown") + " reason=" +
                            (ex.reason ? ex.reason.UTF8String : "unknown"));
                }
                const auto elapsed_us = std::chrono::duration_cast<std::chrono::microseconds>(
                                            std::chrono::steady_clock::now() - compile_t0)
                                            .count();
                if (!fast_twin_lookup && !used_sync_fallback) {
                    Metal::SetCrashBreadcrumb("idle");
                }
                if (!pso) {
                    if (is_async) {
                        instance.Metrics().pso_async_compiles.fetch_add(1,
                                                                        std::memory_order_relaxed);
                    } else {
                        instance.Metrics().pso_sync_compiles.fetch_add(1,
                                                                       std::memory_order_relaxed);
                    }
                    LOG_WARNING(Render, "Metal 4 PSO creation failed: {}",
                                err ? err.localizedDescription.UTF8String : "unknown");
                    return nil;
                }
                const bool fast_archive_hit =
                    already_archived && topts != nil && elapsed_us < 15000;
                missed_archive =
                    already_archived && topts != nil && elapsed_us >= 35000 && pipeline_key != 0;
                if (fast_archive_hit) {
                    instance.Metrics().binary_archive_hits.fetch_add(1, std::memory_order_relaxed);
                } else if (is_async) {
                    instance.Metrics().pso_async_compiles.fetch_add(1, std::memory_order_relaxed);
                } else {
                    instance.Metrics().pso_sync_compiles.fetch_add(1, std::memory_order_relaxed);
                }
                if (capturing) {
                    archive_dirty.store(true, std::memory_order_release);
                    archive_dirty_count.fetch_add(1, std::memory_order_relaxed);
                    captured_new = true;
                }
            }
            if (missed_archive) {
                std::unique_lock alk{archive_mutex, std::defer_lock};
                if (is_async ? (alk.lock(), true) : alk.try_lock()) {
                    archived_pso_keys.erase(pipeline_key);
                }
                std::unique_lock mlk{manifest_mutex, std::defer_lock};
                if (is_async ? (mlk.lock(), true) : mlk.try_lock()) {
                    if (auto it = manifest_psos.find(pipeline_key);
                        it != manifest_psos.end() && it->second.in_archive) {
                        it->second.in_archive = false;
                        manifest_dirty.store(true, std::memory_order_release);
                    }
                }
            }
            if (captured_new && pipeline_key != 0) {
                std::unique_lock alk{archive_mutex, std::defer_lock};
                if (is_async ? (alk.lock(), true) : alk.try_lock()) {
                    session_captured_pso_keys4.insert(pipeline_key);
                }
            } else if (!is_async && used_sync_fallback && should_capture && pso != nil &&
                       pipeline_key != 0) {
                workers.QueueLowPriority([this, st, vs_lib, vs_name, fs_lib, fs_name, color_fmt,
                                          uses_fb_fetch, pipeline_key]() {
                    EnsureWorkerUtilityQoS();
                    if (stop_prewarm.load(std::memory_order_acquire)) {
                        return;
                    }
                    {
                        std::shared_lock alk{archive_mutex};
                        if (archived_pso_keys.contains(pipeline_key) ||
                            session_captured_pso_keys4.contains(pipeline_key)) {
                            return;
                        }
                    }
                    (void)BuildRenderPipeline4(st, vs_lib, vs_name, fs_lib, fs_name, color_fmt,
                                               true, true, uses_fb_fetch, pipeline_key);
                });
            }
            return pso;
        }
    }
#else
    (void)st;
    (void)vs_lib;
    (void)vs_name;
    (void)fs_lib;
    (void)fs_name;
    (void)color_fmt;
    (void)add_to_archive;
    (void)is_async;
    (void)uses_fb_fetch;
    (void)pipeline_key;
#endif
    return nil;
}

id<MTLRenderPipelineState> PipelineCache::BuildFallbackPipeline4(
    const StaticPipelineInfo& st, id<MTLLibrary> vs_lib, NSString* vs_name, id<MTLLibrary> def_lib,
    NSString* fs_name, MTLPixelFormat color_fmt, bool blocking) {
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        if (!vs_lib || !vs_name || !def_lib || !fs_name || st.is_shadow_rendering ||
            color_fmt == MTLPixelFormatInvalid) {
            return nil;
        }
        std::size_t slot = 0;
        std::unique_lock<std::mutex> lk;
        const std::size_t start_slot =
            twin_compile4_rr.fetch_add(1u, std::memory_order_relaxed) % kTwinCompile4Slots;
        bool acquired = false;
        for (std::size_t i = 0; i < kTwinCompile4Slots; ++i) {
            const std::size_t cand = (start_slot + i) % kTwinCompile4Slots;
            std::unique_lock<std::mutex> try_lk{archive_lookup4_mutexes[cand], std::try_to_lock};
            if (try_lk.owns_lock()) {
                slot = cand;
                lk = std::move(try_lk);
                acquired = true;
                break;
            }
        }
        if (!acquired) {
            if (!blocking) {
                return nil;
            }
            slot = start_slot;
            lk = std::unique_lock<std::mutex>{archive_lookup4_mutexes[slot]};
        }
        if (!compiler4_twins[slot]) {
            if (id<MTLDevice> dev = instance.GetDevice()) {
                MTL4CompilerDescriptor* twin_desc = [[MTL4CompilerDescriptor alloc] init];
                twin_desc.label =
                    [NSString stringWithFormat:@"AzaharMetal.PsoTwinCompiler4.%zu", slot];
                NSError* cerr = nil;
                compiler4_twins[slot] = [dev newCompilerWithDescriptor:twin_desc error:&cerr];
            }
        }
        id comp_obj = compiler4_twins[slot] ? compiler4_twins[slot] : instance.GetCompiler4();
        if (!comp_obj) {
            return nil;
        }
        compiler4_arenas_dirty.store(true, std::memory_order_relaxed);
        @autoreleasepool {
            MTL4LibraryFunctionDescriptor* vs_fd = [[MTL4LibraryFunctionDescriptor alloc] init];
            vs_fd.library = vs_lib;
            vs_fd.name = vs_name;
            MTL4LibraryFunctionDescriptor* fs_fd = [[MTL4LibraryFunctionDescriptor alloc] init];
            fs_fd.library = def_lib;
            fs_fd.name = fs_name;

            MTL4RenderPipelineDescriptor* desc4 = [[MTL4RenderPipelineDescriptor alloc] init];
            desc4.vertexFunctionDescriptor = vs_fd;
            desc4.fragmentFunctionDescriptor = fs_fd;
            desc4.vertexDescriptor = MakeVertexDescriptor(st.vertex_layout, st.is_trivial_vs);
            desc4.rasterSampleCount = std::max<NSUInteger>(1u, st.attachments.sample_count);

            const bool hw_blend = (st.blending.blend_enable != 0) &&
                                  !st.blending.rgb_blend_emulation &&
                                  !st.blending.alpha_blend_emulation;
            MTL4RenderPipelineColorAttachmentDescriptor* ca = desc4.colorAttachments[0];
            ca.pixelFormat = color_fmt;
            u32 mask = st.blending.color_write_mask;
            if (!st.blending.blend_enable &&
                st.blending.logic_op == Pica::FramebufferRegs::LogicOp::NoOp) {
                mask = 0;
            }
            if (IsRgbOnlyColorFormat(st.attachments.color)) {
                mask &= 0x7u;
            }
            ca.writeMask = PicaToMTL::ColorWriteMask(mask);
            ca.blendingState = hw_blend ? MTL4BlendStateEnabled : MTL4BlendStateDisabled;
            if (hw_blend) {
                ca.rgbBlendOperation = PicaToMTL::BlendEquation(st.blending.color_blend_eq);
                ca.sourceRGBBlendFactor =
                    PicaToMTL::BlendFunc(st.blending.src_color_blend_factor);
                ca.destinationRGBBlendFactor = SanitizeDestBlendFactor(
                    PicaToMTL::BlendFunc(st.blending.dst_color_blend_factor));
                ca.alphaBlendOperation = PicaToMTL::BlendEquation(st.blending.alpha_blend_eq);
                ca.sourceAlphaBlendFactor =
                    PicaToMTL::BlendFunc(st.blending.src_alpha_blend_factor);
                ca.destinationAlphaBlendFactor = SanitizeDestBlendFactor(
                    PicaToMTL::BlendFunc(st.blending.dst_alpha_blend_factor));
            }

            NSError* err = nil;
            id<MTLRenderPipelineState> pso = nil;
            @try {
                pso = [(id<MTL4Compiler>)comp_obj
                    newRenderPipelineStateWithDescriptor:desc4
                                     compilerTaskOptions:nil
                                                   error:&err];
            } @catch (NSException* ex) {
                pso = nil;
                instance.EmitDiagnostic(
                    "rb-metal",
                    std::string("metal_nsexception op=build_fallback_pso4 name=") +
                        (ex.name ? ex.name.UTF8String : "unknown") + " reason=" +
                        (ex.reason ? ex.reason.UTF8String : "unknown"));
            }
            return pso;
        }
    }
#else
    (void)st;
    (void)vs_lib;
    (void)vs_name;
    (void)def_lib;
    (void)fs_name;
    (void)color_fmt;
    (void)blocking;
#endif
    return nil;
}

id<MTLRenderPipelineState> PipelineCache::GetOrCreateFallbackPipeline(
    const StaticPipelineInfo& st, MTLPixelFormat color_fmt, MTLPixelFormat depth_fmt,
    MTLPixelFormat stencil_fmt, FallbackMode mode, bool alpha_test, bool allow_sync_compile) {
    if (st.is_shadow_rendering || color_fmt == MTLPixelFormatInvalid) {
        return nil;
    }
    const bool is_m4 = instance.IsMetal4Active();
    StaticPipelineInfo fb_st = st;
    const u64 tag = 0xFA11BAC4ULL + (static_cast<u64>(mode) << 2u) + (alpha_test ? 1ULL : 0ULL);
    const MTLPixelFormat key_depth = is_m4 ? MTLPixelFormatInvalid : depth_fmt;
    const MTLPixelFormat key_stencil = is_m4 ? MTLPixelFormatInvalid : stencil_fmt;
    fb_st.fs_hash = tag ^ (static_cast<u64>(color_fmt) << 32) ^
                    (static_cast<u64>(key_depth) << 16) ^ static_cast<u64>(key_stencil);
    const u64 key = HashPipelineKey(fb_st);

    const bool is_trivial = current_is_trivial_vs;
    auto vs_ref = current_vs;
    id<MTLLibrary> triv_lib = trivial_vs_lib;
    id<MTLFunction> triv_fn = trivial_vs_fn;
    id<MTLLibrary> def_lib = nil;
    NSString* fb_name = nil;
    id<MTLFunction> fb_fs = nil;

    std::shared_ptr<CompiledPipelineEntry> entry;
    bool need_build = false;
    {
        std::scoped_lock lock{mutex};
        if (auto it = fallback_pso_cache.find(key); it != fallback_pso_cache.end()) {
            entry = it->second;
            if (entry->ready.load(std::memory_order_acquire)) {
                return entry->pipeline;
            }
        } else {
            if (!allow_sync_compile && fallback_builds_this_frame >= 12u) {
                return nil;
            }
            if (is_m4) {
                const bool vs_ok = is_trivial ? (triv_lib != nil) : (vs_ref != nullptr);
                def_lib = instance.GetDefaultLibrary();
                switch (mode) {
                case FallbackMode::UnlitTex0:
                    fb_name = alpha_test ? @"guest_fs_fallback_main"
                                         : @"guest_fs_fallback_opaque_main";
                    break;
                case FallbackMode::UnlitNotex:
                    fb_name = alpha_test ? @"guest_fs_fallback_notex_main"
                                         : @"guest_fs_fallback_notex_opaque_main";
                    break;
                case FallbackMode::LitTex0:
                    fb_name = alpha_test ? @"guest_fs_fallback_lit_main"
                                         : @"guest_fs_fallback_lit_opaque_main";
                    break;
                case FallbackMode::LitTex1:
                    fb_name = alpha_test ? @"guest_fs_fallback_lit_tex1_main"
                                         : @"guest_fs_fallback_lit_tex1_opaque_main";
                    break;
                case FallbackMode::LitNotex:
                    fb_name = alpha_test ? @"guest_fs_fallback_lit_notex_main"
                                         : @"guest_fs_fallback_lit_notex_opaque_main";
                    break;
                }
                if (!vs_ok || !def_lib || !fb_name) {
                    return nil;
                }
            } else {
                const bool vs_ok = is_trivial ? (triv_fn != nil) : (vs_ref != nullptr);
                switch (mode) {
                case FallbackMode::UnlitTex0:
                    fb_fs = alpha_test
                                ? fallback_fs_fn
                                : (fallback_fs_opaque_fn ? fallback_fs_opaque_fn : fallback_fs_fn);
                    break;
                case FallbackMode::UnlitNotex:
                    fb_fs = alpha_test
                                ? (fallback_fs_notex_fn ? fallback_fs_notex_fn : fallback_fs_fn)
                                : (fallback_fs_notex_opaque_fn
                                       ? fallback_fs_notex_opaque_fn
                                       : (fallback_fs_notex_fn ? fallback_fs_notex_fn
                                                               : fallback_fs_fn));
                    break;
                case FallbackMode::LitTex0:
                    fb_fs = alpha_test ? (fallback_fs_lit_fn ? fallback_fs_lit_fn : fallback_fs_fn)
                                       : (fallback_fs_lit_opaque_fn ? fallback_fs_lit_opaque_fn
                                                                    : fallback_fs_opaque_fn);
                    break;
                case FallbackMode::LitTex1:
                    fb_fs = alpha_test
                                ? (fallback_fs_lit_tex1_fn ? fallback_fs_lit_tex1_fn
                                                           : fallback_fs_lit_fn)
                                : (fallback_fs_lit_tex1_opaque_fn ? fallback_fs_lit_tex1_opaque_fn
                                                                  : fallback_fs_lit_opaque_fn);
                    break;
                case FallbackMode::LitNotex:
                    fb_fs = alpha_test
                                ? (fallback_fs_lit_notex_fn ? fallback_fs_lit_notex_fn
                                                            : fallback_fs_notex_fn)
                                : (fallback_fs_lit_notex_opaque_fn ? fallback_fs_lit_notex_opaque_fn
                                                                   : fallback_fs_notex_opaque_fn);
                    break;
                }
                if (!vs_ok || !fb_fs) {
                    return nil;
                }
            }
            entry = std::make_shared<CompiledPipelineEntry>();
            fallback_pso_cache.emplace(key, entry);
            need_build = true;
        }
    }

    auto finish_fb_build = [this, is_m4, fb_st, color_fmt, depth_fmt, stencil_fmt, is_trivial,
                            vs_ref, triv_lib, triv_fn, def_lib, fb_name, fb_fs,
                            entry](bool is_async) {
        id<MTLRenderPipelineState> pso = nil;
        if (!stop_prewarm.load(std::memory_order_acquire)) {
            if (!is_trivial && vs_ref && !vs_ref->ready.load(std::memory_order_acquire)) {
                EnsureVertexCompiled(vs_ref, is_async);
            }
            if (is_m4) {
                id<MTLLibrary> vs_lib = is_trivial ? triv_lib : (vs_ref ? vs_ref->library : nil);
                NSString* vs_name = is_trivial ? @"guest_trivial_vs_main" : @"guest_vs_main";
                if (vs_lib && def_lib && fb_name) {
                    // Use blocking=true on worker threads so a transient twin-slot contention
                    // never caches a spurious fallback failure; EmuThread never calls this when
                    // async_shaders && !allow_sync_compile.
                    pso = BuildFallbackPipeline4(fb_st, vs_lib, vs_name, def_lib, fb_name,
                                                 color_fmt, true);
                }
            } else {
                // Keep disposable fallback PSOs (backed by offline default.metallib fragment
                // shaders) in memory only so they never enter or poison MTLBinaryArchive
                // serialization on iOS.
                id<MTLFunction> vs_fn = is_trivial ? triv_fn : (vs_ref ? vs_ref->function : nil);
                if (vs_fn && fb_fs) {
                    pso = BuildRenderPipelineSync(fb_st, vs_fn, fb_fs, color_fmt, depth_fmt,
                                                  stencil_fmt, false, is_async);
                }
            }
        }
        if (pso) {
            entry->pipeline = pso;
        } else {
            entry->failed.store(true, std::memory_order_release);
        }
        {
            std::scoped_lock lk{entry->build_mutex};
            entry->ready.store(true, std::memory_order_release);
        }
        entry->build_cv.notify_all();
    };

    if (need_build) {
        if (async_shaders && !allow_sync_compile) {
            ++fallback_builds_this_frame;
            workers.QueueWork([entry, finish_fb_build = std::move(finish_fb_build)]() {
                EnsureWorkerUserInitiatedQoS();
                bool expected = false;
                if (!entry->started.compare_exchange_strong(expected, true,
                                                            std::memory_order_acq_rel)) {
                    return;
                }
                finish_fb_build(true);
            });
            return nil;
        }
        entry->started.store(true, std::memory_order_release);
        finish_fb_build(false);
        return entry->pipeline;
    }

    if (!allow_sync_compile) {
        return nil;
    }

    bool expected = false;
    if (entry->started.compare_exchange_strong(expected, true, std::memory_order_acq_rel)) {
        finish_fb_build(false);
    } else {
        std::unique_lock lk{entry->build_mutex};
        entry->build_cv.wait(lk, [&] { return entry->ready.load(std::memory_order_acquire); });
    }
    return entry->pipeline;
}

bool PipelineCache::BindPipeline(const PipelineInfo& info, bool wait_built, bool fallback_tex0_is_2d,
                                 bool fallback_alpha_test) {
    const bool is_m4 = instance.IsMetal4Active();
    id<MTLRenderCommandEncoder> enc = is_m4 ? nil : renderpass_cache.ActiveEncoder();
    id enc4_obj = is_m4 ? renderpass_cache.ActiveEncoder4() : nil;
    if (!enc && !enc4_obj) return false;
    id any_enc = enc4_obj ? enc4_obj : static_cast<id>(enc);

    const MTLPixelFormat color_fmt = renderpass_cache.ActiveColorFormat();
    const MTLPixelFormat depth_fmt = renderpass_cache.ActiveDepthFormat();
    const MTLPixelFormat stencil_fmt = renderpass_cache.ActiveStencilFormat();
    const u32 fb_w = std::max<u32>(1u, renderpass_cache.CurrentWidth());
    const u32 fb_h = std::max<u32>(1u, renderpass_cache.CurrentHeight());

    StaticPipelineInfo st = info.state;
    st.vs_hash = current_vs_hash;
    st.fs_hash = current_fs_hash;
    st.is_trivial_vs = current_is_trivial_vs;
    st.is_shadow_rendering = renderpass_cache.IsShadowPass();
    if (is_m4) {
        // Metal 4 render pipelines omit depth/stencil pixel formats, unlocking cross-depth reuse.
        st.attachments.depth = VideoCore::PixelFormat::Invalid;
    }
    CanonicalizePipelineState(st);

    u64 key = HashPipelineKey(st);
    const MTLPixelFormat key_depth = is_m4 ? MTLPixelFormatInvalid : depth_fmt;
    const MTLPixelFormat key_stencil = is_m4 ? MTLPixelFormatInvalid : stencil_fmt;
    const u64 fmt_sig = (static_cast<u64>(color_fmt) << 32) ^
                        (static_cast<u64>(key_depth) << 16) ^ static_cast<u64>(key_stencil);
    key = HashBytes(&fmt_sig, sizeof(fmt_sig), key);
    if (key == 0) {
        key = 1;
    }

    // Lock-free 32-entry MRU lookup on the emulation thread (eliminates mutex + robin_map
    // overhead on >95% of draw calls).
    id<MTLRenderPipelineState> active_pso = nil;
    for (const auto& slot : pso_mru) {
        if (slot.key == key && slot.pso != nil) {
            active_pso = slot.pso;
            instance.Metrics().pso_cache_hits.fetch_add(1, std::memory_order_relaxed);
            break;
        }
    }

    if (!active_pso) {
        std::shared_ptr<CompiledPipelineEntry> pso_entry;
        bool need_build = false;
        {
            std::scoped_lock lock{mutex};
            if (auto it = pso_cache.find(key); it != pso_cache.end()) {
                pso_entry = it->second;
            } else {
                pso_entry = std::make_shared<CompiledPipelineEntry>();
                pso_cache.emplace(key, pso_entry);
                need_build = true;
            }
        }

        auto vs_ref = current_vs;
        auto fs_ref = current_fs;
        const bool is_trivial = current_is_trivial_vs;
        const bool must_wait = wait_built || (!async_shaders && st.is_shadow_rendering);

        const bool uses_fb_fetch = fs_ref ? fs_ref->uses_fb_fetch : false;
        const bool archivable = CanArchivePipeline(st, color_fmt, fs_ref.get());
        auto finish_pso_build = [this, key, is_m4, st, pso_entry, vs_ref, fs_ref, is_trivial,
                                 color_fmt, depth_fmt, stencil_fmt, archivable,
                                 uses_fb_fetch](bool is_async) {
            const bool defer_vs_wait =
                vs_ref && !is_trivial && fs_ref &&
                !vs_ref->ready.load(std::memory_order_acquire) &&
                (vs_ref->started.load(std::memory_order_acquire) ||
                 vs_ref->queued.load(std::memory_order_acquire)) &&
                !fs_ref->ready.load(std::memory_order_acquire);
            if (defer_vs_wait) {
                // Overlap FS compilation with the in-flight VS compile on a peer worker instead
                // of sleeping idle on vs_ref->compile_cv before starting FS codegen.
                EnsureFragmentCompiled(fs_ref, is_async);
                EnsureVertexCompiled(vs_ref, is_async);
            } else {
                if (vs_ref && !is_trivial) {
                    EnsureVertexCompiled(vs_ref, is_async);
                }
                if (fs_ref) {
                    EnsureFragmentCompiled(fs_ref, is_async);
                }
            }
            id<MTLRenderPipelineState> built = nil;
            if (is_m4) {
                id<MTLLibrary> vs_lib =
                    is_trivial ? trivial_vs_lib : (vs_ref ? vs_ref->library : nil);
                NSString* vs_name = is_trivial ? @"guest_trivial_vs_main" : @"guest_vs_main";
                id<MTLLibrary> fs_lib = fs_ref ? fs_ref->library : nil;
                built = BuildRenderPipeline4(st, vs_lib, vs_name, fs_lib, @"guest_fs_main",
                                             color_fmt, archivable, is_async, uses_fb_fetch, key);
            } else {
                id<MTLFunction> vs_fn =
                    is_trivial ? trivial_vs_fn : (vs_ref ? vs_ref->function : nil);
                id<MTLFunction> fs_fn = fs_ref ? fs_ref->function : nil;
                built = BuildRenderPipelineSync(st, vs_fn, fs_fn, color_fmt, depth_fmt,
                                                stencil_fmt, archivable, is_async, uses_fb_fetch);
            }
            if (built) {
                pso_entry->pipeline = built;
            } else {
                pso_entry->failed.store(true, std::memory_order_release);
            }
            {
                std::scoped_lock lk{pso_entry->build_mutex};
                pso_entry->ready.store(true, std::memory_order_release);
            }
            pso_entry->build_cv.notify_all();
        };

        auto try_probe_ready_archive = [&]() -> id<MTLRenderPipelineState> {
            if (!archivable) return nil;
            if (is_m4) {
                id<MTLLibrary> ready_vs_lib =
                    is_trivial ? trivial_vs_lib
                               : ((vs_ref && vs_ref->ready.load(std::memory_order_acquire))
                                      ? vs_ref->library
                                      : nil);
                NSString* vs_name = is_trivial ? @"guest_trivial_vs_main" : @"guest_vs_main";
                id<MTLLibrary> ready_fs_lib =
                    (fs_ref && fs_ref->ready.load(std::memory_order_acquire)) ? fs_ref->library
                                                                              : nil;
                if (ready_vs_lib && ready_fs_lib) {
                    return TryLookupArchive4(st, ready_vs_lib, vs_name, ready_fs_lib,
                                             @"guest_fs_main", color_fmt, key, uses_fb_fetch);
                }
                return nil;
            }
            id<MTLFunction> ready_vs =
                is_trivial ? trivial_vs_fn
                           : ((vs_ref && vs_ref->ready.load(std::memory_order_acquire))
                                  ? vs_ref->function
                                  : nil);
            id<MTLFunction> ready_fs =
                (fs_ref && fs_ref->ready.load(std::memory_order_acquire)) ? fs_ref->function : nil;
            if (ready_vs && ready_fs) {
                return TryLookupBinaryArchive(st, ready_vs, ready_fs, color_fmt, depth_fmt,
                                              stencil_fmt);
            }
            return nil;
        };

        if (need_build) {
            {
                std::scoped_lock mlk{manifest_mutex};
                if (manifest_psos.try_emplace(key, ManifestPsoRecord{
                                                       .key = key,
                                                       .st = st,
                                                       .color_fmt = static_cast<u32>(color_fmt),
                                                       .depth_fmt = static_cast<u32>(key_depth),
                                                       .stencil_fmt = static_cast<u32>(key_stencil),
                                                   })
                        .second) {
                    manifest_dirty.store(true, std::memory_order_release);
                }
            }

            bool archive_resolved = false;
            if (id<MTLRenderPipelineState> archived = try_probe_ready_archive()) {
                pso_entry->started.store(true, std::memory_order_release);
                pso_entry->pipeline = archived;
                {
                    std::scoped_lock lk{pso_entry->build_mutex};
                    pso_entry->ready.store(true, std::memory_order_release);
                }
                pso_entry->build_cv.notify_all();
                archive_resolved = true;
            }

            if (!archive_resolved) {
                if (async_shaders && !must_wait) {
                    pso_entry->queued_high.store(true, std::memory_order_release);
                    workers.QueueWork([pso_entry, finish_pso_build = std::move(finish_pso_build)]() {
                        EnsureWorkerUserInitiatedQoS();
                        bool expected = false;
                        if (!pso_entry->started.compare_exchange_strong(
                                expected, true, std::memory_order_acq_rel)) {
                            return;
                        }
                        finish_pso_build(true);
                    });
                } else {
                    pso_entry->queued_high.store(true, std::memory_order_release);
                    pso_entry->started.store(true, std::memory_order_release);
                    finish_pso_build(false);
                }
            }
        } else if (pso_entry->ready.load(std::memory_order_acquire)) {
            instance.Metrics().pso_cache_hits.fetch_add(1, std::memory_order_relaxed);
        }

        const bool fallback_uses_tex0 =
            fallback_tex0_is_2d && ((current_fs_used_tex_mask & 0x01u) != 0);
        const bool fallback_uses_tex1 =
            !fallback_uses_tex0 && ((current_fs_used_tex_mask & 0x02u) != 0);
        const bool uses_lighting = fs_ref ? fs_ref->uses_lighting : false;
        const FallbackMode fb_mode =
            uses_lighting
                ? (fallback_uses_tex0
                       ? FallbackMode::LitTex0
                       : (fallback_uses_tex1 ? FallbackMode::LitTex1 : FallbackMode::LitNotex))
                : (fallback_uses_tex0 ? FallbackMode::UnlitTex0 : FallbackMode::UnlitNotex);

        if (pso_entry->ready.load(std::memory_order_acquire)) {
            active_pso = pso_entry->pipeline;
            if (active_pso) {
                pso_mru[pso_mru_cursor] = PsoMruSlot{key, active_pso};
                pso_mru_cursor = (pso_mru_cursor + 1u) % PSO_MRU_SIZE;
            }
        } else if (must_wait) {
            bool expected = false;
            if (!need_build && pso_entry->started.compare_exchange_strong(
                                   expected, true, std::memory_order_acq_rel)) {
                finish_pso_build(false);
            } else {
                std::unique_lock lk{pso_entry->build_mutex};
                pso_entry->build_cv.wait(
                    lk, [&] { return pso_entry->ready.load(std::memory_order_acquire); });
            }
            active_pso = pso_entry->pipeline;
            if (active_pso) {
                pso_mru[pso_mru_cursor] = PsoMruSlot{key, active_pso};
                pso_mru_cursor = (pso_mru_cursor + 1u) % PSO_MRU_SIZE;
            }
        } else {
            if (!need_build && !pso_entry->queued_high.exchange(true, std::memory_order_acq_rel)) {
                bool expected = false;
                if (pso_entry->started.compare_exchange_strong(expected, true,
                                                               std::memory_order_acq_rel)) {
                    if (id<MTLRenderPipelineState> archived = try_probe_ready_archive()) {
                        pso_entry->pipeline = archived;
                        {
                            std::scoped_lock lk{pso_entry->build_mutex};
                            pso_entry->ready.store(true, std::memory_order_release);
                        }
                        pso_entry->build_cv.notify_all();
                        active_pso = archived;
                        pso_mru[pso_mru_cursor] = PsoMruSlot{key, active_pso};
                        pso_mru_cursor = (pso_mru_cursor + 1u) % PSO_MRU_SIZE;
                    } else {
                        workers.QueueWork([finish_pso_build = std::move(finish_pso_build)]() {
                            EnsureWorkerUserInitiatedQoS();
                            finish_pso_build(true);
                        });
                    }
                }
            }
            const bool is_single_or_notex = ((current_fs_used_tex_mask & ~0x01u) == 0);
            const bool fallback_has_albedo =
                fallback_uses_tex0 || (uses_lighting && fallback_uses_tex1) ||
                (current_fs_used_tex_mask == 0);
            // Never render unlit fallback on blended particles/effects (e.g. gunshots, muzzle
            // flashes, additive glows): fallback ignores TEV const_color/alpha attenuation and
            // produces bright flashes. Opaque lit 3D geometry uses the AOT bloom-safe lit fallback
            // (supporting tex0, tex1 when tex0=Shadow2D, or untextured) so characters, rooms, and
            // door transitions never go pitch black while the exact PSO compiles.
            const bool vs_ready =
                is_trivial || (vs_ref && vs_ref->ready.load(std::memory_order_acquire));
            const bool allow_async_fallback =
                vs_ready && !st.is_shadow_rendering && !uses_fb_fetch &&
                !st.blending.blend_enable && fallback_has_albedo &&
                (uses_lighting || !fallback_alpha_test || is_single_or_notex);
            if (!active_pso && allow_async_fallback) {
                active_pso = GetOrCreateFallbackPipeline(st, color_fmt, depth_fmt, stencil_fmt,
                                                         fb_mode, fallback_alpha_test, false);
                if (active_pso) {
                    instance.Metrics().pso_fallback_draws.fetch_add(1, std::memory_order_relaxed);
                }
            }
        }

        if (!active_pso && pso_entry->ready.load(std::memory_order_acquire) &&
            pso_entry->failed.load(std::memory_order_acquire) && !st.is_shadow_rendering) {
            active_pso = GetOrCreateFallbackPipeline(st, color_fmt, depth_fmt, stencil_fmt, fb_mode,
                                                     fallback_alpha_test, true);
        }
    }

    if (!active_pso) {
        return false;
    }

    const bool new_enc = (any_enc != last_encoder) || scheduler.IsStateDirty(StateFlags::Pipeline);
    if (new_enc) {
        ResetBoundState();
        last_encoder = any_enc;
        scheduler.MarkStateNonDirty(StateFlags::Pipeline);
    }

    const auto apply_dynamic_state = [&](auto encoder_ref) {
        if (active_pso != bound_pso) {
            [encoder_ref setRenderPipelineState:active_pso];
            bound_pso = active_pso;
        }

        if (!st.is_shadow_rendering && depth_fmt != MTLPixelFormatInvalid) {
            id<MTLDepthStencilState> ds = GetOrCreateDepthStencil(
                st.depth_stencil, info.dynamic_info.stencil_compare_mask,
                info.dynamic_info.stencil_write_mask);
            if (ds && ds != bound_ds) {
                [encoder_ref setDepthStencilState:ds];
                bound_ds = ds;
            }
            if (stencil_fmt != MTLPixelFormatInvalid &&
                info.dynamic_info.stencil_reference != bound_stencil_ref) {
                if (is_m4) {
#if RB_HAS_METAL4_SDK
                    if (@available(iOS 26.0, *)) {
                        [(id<MTL4RenderCommandEncoder>)encoder_ref
                            setStencilFrontReferenceValue:info.dynamic_info.stencil_reference
                                       backReferenceValue:info.dynamic_info.stencil_reference];
                    }
#endif
                } else {
                    [(id<MTLRenderCommandEncoder>)encoder_ref
                        setStencilReferenceValue:info.dynamic_info.stencil_reference];
                }
                bound_stencil_ref = info.dynamic_info.stencil_reference;
            }
        }

        const u8 cull_key =
            static_cast<u8>((static_cast<u8>(st.rasterization.cull_mode.Value()) << 1) |
                            st.rasterization.flip_viewport.Value());
        if (new_enc || cull_key != bound_cull_key) {
            [encoder_ref setCullMode:PicaToMTL::CullMode(st.rasterization.cull_mode,
                                                         st.rasterization.flip_viewport != 0)];
            [encoder_ref setFrontFacingWinding:PicaToMTL::FrontFace(st.rasterization.cull_mode)];
            bound_cull_key = cull_key;
        }

        const s8 dc = info.dynamic_info.depth_clamp ? 1 : 0;
        if (new_enc || dc != bound_depth_clamp) {
            [encoder_ref setDepthClipMode:(dc ? MTLDepthClipModeClamp : MTLDepthClipModeClip)];
            bound_depth_clamp = dc;
        }

        const auto& vp = info.dynamic_info.viewport;
        if (new_enc || vp != bound_viewport) {
            const s32 vp_w = std::max<s32>(1, std::abs(vp.right - vp.left));
            const s32 vp_h = std::max<s32>(1, std::abs(vp.bottom - vp.top));
            const s32 vp_x = std::min(vp.left, vp.right);
            const s32 vp_y = std::min(vp.top, vp.bottom);
            [encoder_ref setViewport:MTLViewport{
                                         static_cast<double>(vp_x),
                                         static_cast<double>(vp_y),
                                         static_cast<double>(vp_w),
                                         static_cast<double>(vp_h),
                                         0.0,
                                         1.0,
                                     }];
            bound_viewport = vp;
        }

        const auto& sc = info.dynamic_info.scissor;
        if (new_enc || sc != bound_scissor) {
            const u32 raw_x = std::min(sc.left, sc.right);
            const u32 raw_y = std::min(sc.bottom, sc.top);
            const u32 raw_r = std::max(sc.left, sc.right);
            const u32 raw_t = std::max(sc.bottom, sc.top);
            const u32 sx = std::min<u32>(raw_x, fb_w - 1u);
            const u32 sy = std::min<u32>(raw_y, fb_h - 1u);
            const u32 sw = std::clamp<u32>(raw_r > sx ? (raw_r - sx) : 1u, 1u, fb_w - sx);
            const u32 sh = std::clamp<u32>(raw_t > sy ? (raw_t - sy) : 1u, 1u, fb_h - sy);
            [encoder_ref setScissorRect:MTLScissorRect{sx, sy, sw, sh}];
            bound_scissor = sc;
        }

        if (new_enc || info.dynamic_info.blend_color != bound_blend_color) {
            const auto c = PicaToMTL::ColorRGBA8(info.dynamic_info.blend_color);
            [encoder_ref setBlendColorRed:c[0] green:c[1] blue:c[2] alpha:c[3]];
            bound_blend_color = info.dynamic_info.blend_color;
        }
    };

    if (enc4_obj) {
#if RB_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            apply_dynamic_state((id<MTL4RenderCommandEncoder>)enc4_obj);
        }
#endif
    } else {
        apply_dynamic_state(enc);
    }

    return true;
}

u64 PipelineCache::PrecompileFusedFbfPost(const Pica::Shader::FSConfig* configs, u32 count,
                                          const u64* link_hashes, u32 color_fmt_raw,
                                          u32 depth_fmt_raw, u32 stencil_fmt_raw,
                                          u32 sample_count) {
    if (!configs || !link_hashes || count == 0u || count > kMaxFusedFbfLinks) {
        return 0u;
    }
    const bool is_m4 = instance.IsMetal4Active();
    const MTLPixelFormat color_fmt = static_cast<MTLPixelFormat>(color_fmt_raw);
    const MTLPixelFormat depth_fmt =
        is_m4 ? MTLPixelFormatInvalid : static_cast<MTLPixelFormat>(depth_fmt_raw);
    const MTLPixelFormat stencil_fmt =
        is_m4 ? MTLPixelFormatInvalid : static_cast<MTLPixelFormat>(stencil_fmt_raw);
    const u32 samples = std::max<u32>(1u, sample_count);

    u64 key = 0xF5EBF057A11C0DE1ULL ^ static_cast<u64>(count);
    key = HashBytes(link_hashes, static_cast<std::size_t>(count) * sizeof(u64), key);
    const u64 fmt_sig = (static_cast<u64>(color_fmt) << 32) ^
                        (static_cast<u64>(depth_fmt) << 16) ^ static_cast<u64>(stencil_fmt) ^
                        (static_cast<u64>(samples) << 48);
    key = HashBytes(&fmt_sig, sizeof(fmt_sig), key);
    if (key == 0u) {
        key = 1u;
    }

    std::shared_ptr<CompiledPipelineEntry> entry;
    bool need_build = false;
    {
        std::scoped_lock lock{mutex};
        if (auto it = fused_fbf_pso_cache.find(key); it != fused_fbf_pso_cache.end()) {
            return key;
        }
        entry = std::make_shared<CompiledPipelineEntry>();
        entry->queued_high.store(true, std::memory_order_release);
        fused_fbf_pso_cache.emplace(key, entry);
        need_build = true;
    }
    if (!need_build) {
        return key;
    }

    std::string msl_source = ShaderGen::GenerateFusedFbfPostMSL(configs, count);
    if (msl_source.empty()) {
        entry->failed.store(true, std::memory_order_release);
        entry->ready.store(true, std::memory_order_release);
        return key;
    }

    workers.QueueWork([this, entry, msl_source = std::move(msl_source), is_m4, color_fmt,
                       depth_fmt, stencil_fmt, samples]() {
        EnsureWorkerUserInitiatedQoS();
        bool expected = false;
        if (!entry->started.compare_exchange_strong(expected, true, std::memory_order_acq_rel)) {
            return;
        }
        @autoreleasepool {
            id<MTLRenderPipelineState> built = nil;
            NSString* src = [[NSString alloc] initWithBytes:msl_source.data()
                                                     length:msl_source.size()
                                                   encoding:NSUTF8StringEncoding];
            NSError* err = nil;
            if (is_m4) {
#if RB_HAS_METAL4_SDK
                if (@available(iOS 26.0, *)) {
                    id<MTLLibrary> lib = CompileLibrary4(src, false, &err, true, false);
                    if (lib) {
                        MTL4LibraryFunctionDescriptor* vs_fd =
                            [[MTL4LibraryFunctionDescriptor alloc] init];
                        vs_fd.library = lib;
                        vs_fd.name = @"fused_fbf_post_vert";
                        MTL4LibraryFunctionDescriptor* fs_fd =
                            [[MTL4LibraryFunctionDescriptor alloc] init];
                        fs_fd.library = lib;
                        fs_fd.name = @"fused_fbf_post_frag";

                        MTL4RenderPipelineDescriptor* desc4 =
                            [[MTL4RenderPipelineDescriptor alloc] init];
                        desc4.vertexFunctionDescriptor = vs_fd;
                        desc4.fragmentFunctionDescriptor = fs_fd;
                        desc4.vertexDescriptor = nil;
                        desc4.rasterSampleCount = samples;
                        MTL4RenderPipelineColorAttachmentDescriptor* ca = desc4.colorAttachments[0];
                        ca.pixelFormat = color_fmt;
                        ca.writeMask = MTLColorWriteMaskAll;
                        ca.blendingState = MTL4BlendStateDisabled;

                        for (u32 s = 0;
                             s < 8u &&
                             high_prio_compile4_waiters.load(std::memory_order_acquire) > 0;
                             ++s) {
                            std::this_thread::sleep_for(std::chrono::milliseconds(1));
                        }
                        std::unique_lock<std::mutex> c4_lk{compile4_mutex};
                        std::size_t twin_slot = 0;
                        std::unique_lock<std::mutex> twin_lk;
                        const std::size_t start_slot =
                            twin_compile4_rr.fetch_add(1u, std::memory_order_relaxed) %
                            kTwinCompile4Slots;
                        bool acquired = false;
                        for (std::size_t i = 0; i < kTwinCompile4Slots; ++i) {
                            const std::size_t cand = (start_slot + i) % kTwinCompile4Slots;
                            std::unique_lock<std::mutex> try_lk{archive_lookup4_mutexes[cand],
                                                                std::try_to_lock};
                            if (try_lk.owns_lock()) {
                                twin_slot = cand;
                                twin_lk = std::move(try_lk);
                                acquired = true;
                                break;
                            }
                        }
                        if (!acquired) {
                            twin_slot = start_slot;
                            twin_lk =
                                std::unique_lock<std::mutex>{archive_lookup4_mutexes[twin_slot]};
                        }
                        if (!compiler4_twins[twin_slot]) {
                            if (id<MTLDevice> dev = instance.GetDevice()) {
                                MTL4CompilerDescriptor* tdesc =
                                    [[MTL4CompilerDescriptor alloc] init];
                                tdesc.label = [NSString
                                    stringWithFormat:@"AzaharMetal.PsoTwinCompiler4.%zu",
                                                     twin_slot];
                                NSError* cerr = nil;
                                compiler4_twins[twin_slot] =
                                    [dev newCompilerWithDescriptor:tdesc error:&cerr];
                            }
                        }
                        id comp_obj = compiler4_twins[twin_slot] ? compiler4_twins[twin_slot]
                                                                 : instance.GetCompiler4();
                        if (comp_obj) {
                            compiler4_arenas_dirty.store(true, std::memory_order_relaxed);
                            @try {
                                built = [(id<MTL4Compiler>)comp_obj
                                    newRenderPipelineStateWithDescriptor:desc4
                                                     compilerTaskOptions:nil
                                                                   error:&err];
                            } @catch (NSException* ex) {
                                built = nil;
                            }
                        }
                    }
                }
#endif
            } else {
                id<MTLDevice> dev = instance.GetDevice();
                if (dev) {
                    MTLCompileOptions* opts = [[MTLCompileOptions alloc] init];
                    opts.languageVersion = MTLLanguageVersion3_0;
                    opts.fastMathEnabled = YES;
                    id<MTLLibrary> lib = nil;
                    @try {
                        lib = [dev newLibraryWithSource:src options:opts error:&err];
                    } @catch (NSException* ex) {
                        lib = nil;
                    }
                    if (lib) {
                        id<MTLFunction> vs_fn = [lib newFunctionWithName:@"fused_fbf_post_vert"];
                        id<MTLFunction> fs_fn = [lib newFunctionWithName:@"fused_fbf_post_frag"];
                        if (vs_fn && fs_fn) {
                            MTLRenderPipelineDescriptor* desc =
                                [[MTLRenderPipelineDescriptor alloc] init];
                            desc.vertexFunction = vs_fn;
                            desc.fragmentFunction = fs_fn;
                            desc.rasterSampleCount = samples;
                            desc.colorAttachments[0].pixelFormat = color_fmt;
                            desc.colorAttachments[0].writeMask = MTLColorWriteMaskAll;
                            desc.colorAttachments[0].blendingEnabled = NO;
                            desc.depthAttachmentPixelFormat = depth_fmt;
                            desc.stencilAttachmentPixelFormat = stencil_fmt;
                            @try {
                                built = [dev newRenderPipelineStateWithDescriptor:desc error:&err];
                            } @catch (NSException* ex) {
                                built = nil;
                            }
                        }
                    }
                }
            }
            if (built) {
                entry->pipeline = built;
                instance.Metrics().pso_async_compiles.fetch_add(1, std::memory_order_relaxed);
            } else {
                entry->failed.store(true, std::memory_order_release);
            }
            {
                std::scoped_lock lk{entry->build_mutex};
                entry->ready.store(true, std::memory_order_release);
            }
            entry->build_cv.notify_all();
        }
    });

    return key;
}

bool PipelineCache::IsFusedFbfPostReady(u64 key) const noexcept {
    if (key == 0u) {
        return false;
    }
    std::scoped_lock lock{mutex};
    const auto it = fused_fbf_pso_cache.find(key);
    if (it == fused_fbf_pso_cache.end() || !it->second) {
        return false;
    }
    return it->second->ready.load(std::memory_order_acquire) &&
           !it->second->failed.load(std::memory_order_acquire) &&
           it->second->pipeline != nil;
}

bool PipelineCache::BindFusedFbfPostPipeline(u64 key, Common::Rectangle<u32> scissor) {
    if (key == 0u) {
        return false;
    }
    id<MTLRenderPipelineState> active_pso = nil;
    {
        std::scoped_lock lock{mutex};
        const auto it = fused_fbf_pso_cache.find(key);
        if (it != fused_fbf_pso_cache.end() && it->second &&
            it->second->ready.load(std::memory_order_acquire) &&
            !it->second->failed.load(std::memory_order_acquire)) {
            active_pso = it->second->pipeline;
        }
    }
    if (!active_pso) {
        return false;
    }

    const bool is_m4 = instance.IsMetal4Active();
    id<MTLRenderCommandEncoder> enc = is_m4 ? nil : renderpass_cache.ActiveEncoder();
    id enc4_obj = is_m4 ? renderpass_cache.ActiveEncoder4() : nil;
    if (!enc && !enc4_obj) {
        return false;
    }

    const MTLPixelFormat depth_fmt = renderpass_cache.ActiveDepthFormat();
    const u32 fb_w = std::max<u32>(1u, renderpass_cache.CurrentWidth());
    const u32 fb_h = std::max<u32>(1u, renderpass_cache.CurrentHeight());
    const u32 raw_x = std::min(scissor.left, scissor.right);
    const u32 raw_y = std::min(scissor.bottom, scissor.top);
    const u32 raw_r = std::max(scissor.left, scissor.right);
    const u32 raw_t = std::max(scissor.bottom, scissor.top);
    const u32 sx = std::min<u32>(raw_x, fb_w - 1u);
    const u32 sy = std::min<u32>(raw_y, fb_h - 1u);
    const u32 sw = std::clamp<u32>(raw_r > sx ? (raw_r - sx) : 1u, 1u, fb_w - sx);
    const u32 sh = std::clamp<u32>(raw_t > sy ? (raw_t - sy) : 1u, 1u, fb_h - sy);

    id<MTLDepthStencilState> noop_ds = nil;
    if (depth_fmt != MTLPixelFormatInvalid) {
        DepthStencilState ds_noop{};
        ds_noop.depth_test_enable.Assign(0);
        ds_noop.depth_write_enable.Assign(0);
        ds_noop.stencil_test_enable.Assign(0);
        noop_ds = GetOrCreateDepthStencil(ds_noop, 0u, 0u);
    }

    const auto apply = [&](auto encoder_ref) {
        [encoder_ref setRenderPipelineState:active_pso];
        if (noop_ds) {
            [encoder_ref setDepthStencilState:noop_ds];
        }
        [encoder_ref setCullMode:MTLCullModeNone];
        [encoder_ref setDepthClipMode:MTLDepthClipModeClip];
        [encoder_ref setViewport:MTLViewport{
                                     0.0,
                                     0.0,
                                     static_cast<double>(fb_w),
                                     static_cast<double>(fb_h),
                                     0.0,
                                     1.0,
                                 }];
        [encoder_ref setScissorRect:MTLScissorRect{sx, sy, sw, sh}];
    };

    if (enc4_obj) {
#if RB_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            apply((id<MTL4RenderCommandEncoder>)enc4_obj);
        }
#endif
    } else {
        apply(enc);
    }

    ResetBoundState();
    return true;
}

} // namespace Metal
