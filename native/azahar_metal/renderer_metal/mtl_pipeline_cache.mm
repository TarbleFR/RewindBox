// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <filesystem>
#include <fmt/format.h>

#include "common/logging/log.h"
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
    if (st.blending.color_write_mask == 0) {
        st.blending.blend_enable = 0;
    } else if (st.blending.blend_enable != 0) {
        // Collapse hardware no-op blends (Add(One, Zero) on both RGB & Alpha) into opaque
        // blendingEnabled=NO so Apple Silicon TBDR HSR stays enabled on opaque draws!
        const bool rgb_noop =
            st.blending.rgb_blend_emulation == 0 &&
            st.blending.color_blend_eq == BE::Add &&
            st.blending.src_color_blend_factor == BF::One &&
            st.blending.dst_color_blend_factor == BF::Zero;
        const bool alpha_noop =
            st.blending.alpha_blend_emulation == 0 &&
            st.blending.alpha_blend_eq == BE::Add &&
            st.blending.src_alpha_blend_factor == BF::One &&
            st.blending.dst_alpha_blend_factor == BF::Zero;
        if (rgb_noop && alpha_noop) {
            st.blending.blend_enable = 0;
        }
    }

    // LogicOp is emulated inside the fragment shader (captured by fs_hash); only NoOp affects
    // color_write_mask above, so normalize it out of the PSO key.
    st.blending.logic_op = LO::Copy;
    if (st.blending.blend_enable == 0) {
        st.blending.value = 0;
    }
}

} // namespace

PipelineCache::PipelineCache(const Instance& instance_, Scheduler& scheduler_,
                             RenderManager& renderpass_cache_)
    : instance{instance_}, scheduler{scheduler_}, renderpass_cache{renderpass_cache_},
      archive_worker{1, "AzaharMetal.Archive"}, workers{3, "AzaharMetal.PSO"} {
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
    profile.is_vulkan = false;

    @autoreleasepool {
        id<MTLLibrary> lib = instance.GetDefaultLibrary();
        if (lib) {
            trivial_vs_fn = [lib newFunctionWithName:@"guest_trivial_vs_main"];
            fallback_fs_fn = [lib newFunctionWithName:@"guest_fs_fallback_main"];
            fallback_fs_notex_fn = [lib newFunctionWithName:@"guest_fs_fallback_notex_main"];
        }
    }
}

PipelineCache::~PipelineCache() {
    workers.WaitForRequests();
    SaveBinaryArchive();
    ClearMemoryCaches();
    @autoreleasepool {
        std::unique_lock lk{archive_mutex};
        binary_archive = nil;
        trivial_vs_fn = nil;
        fallback_fs_fn = nil;
        fallback_fs_notex_fn = nil;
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
    return fmt::format("{}/{:016X}_{}_ios{}_{}_msl3_v4.metallibarchive", cache_dir, program_id,
                       instance.GetGPUFamilyName(), static_cast<long>(os_ver.majorVersion),
                       static_cast<long>(os_ver.minorVersion));
}

void PipelineCache::OpenBinaryArchive() {
    if (!instance.SupportsBinaryArchives()) return;
    const std::string path = GetArchivePath();
    if (path.empty()) return;

    archive_worker.WaitForRequests();
    std::unique_lock lk{archive_mutex};
    @autoreleasepool {
        id<MTLDevice> dev = instance.GetDevice();
        if (!dev) return;

        std::error_code ec;
        std::filesystem::create_directories(cache_dir, ec);

        MTLBinaryArchiveDescriptor* desc = [[MTLBinaryArchiveDescriptor alloc] init];
        NSString* nsPath = [NSString stringWithUTF8String:path.c_str()];
        if ([[NSFileManager defaultManager] fileExistsAtPath:nsPath]) {
            desc.url = [NSURL fileURLWithPath:nsPath];
        }
        NSError* err = nil;
        binary_archive = [dev newBinaryArchiveWithDescriptor:desc error:&err];
        if (!binary_archive && desc.url != nil) {
            // Archive may be from an older iOS/Metal driver version; recreate cleanly
            desc.url = nil;
            err = nil;
            binary_archive = [dev newBinaryArchiveWithDescriptor:desc error:&err];
        }
        archive_dirty.store(false, std::memory_order_release);
        archive_dirty_count.store(0, std::memory_order_release);
        last_observed_dirty_count = 0;
        last_saved_dirty_count = 0;
        frames_since_archive_add = 0;
        if (binary_archive) {
            LOG_INFO(Render, "Metal: MTLBinaryArchive ready at {}", path);
        }
    }
}

void PipelineCache::LoadCache(const std::atomic_bool&,
                              const VideoCore::DiskResourceLoadCallback& callback) {
    if (callback) {
        callback(VideoCore::LoadCallbackStage::Prepare, 0, 1, "MTLBinaryArchive");
    }
    OpenBinaryArchive();
    if (callback) {
        callback(VideoCore::LoadCallbackStage::Complete, 1, 1, "MTLBinaryArchive");
    }
}

void PipelineCache::SaveBinaryArchiveNow() {
    if (!archive_dirty.load(std::memory_order_acquire)) return;
    const std::string path = GetArchivePath();
    if (path.empty()) return;

    std::unique_lock lk{archive_mutex};
    if (!binary_archive || !archive_dirty.load(std::memory_order_acquire)) return;

    @autoreleasepool {
        std::error_code ec;
        std::filesystem::create_directories(cache_dir, ec);
        // Atomic write via temporary sibling file + rename so an iOS force-quit or jetsam
        // mid-serialization can never corrupt the persistent MTLBinaryArchive.
        const std::string tmp_path = path + ".tmp";
        NSString* nsTmpPath = [NSString stringWithUTF8String:tmp_path.c_str()];
        NSURL* tmpUrl = [NSURL fileURLWithPath:nsTmpPath];
        NSError* err = nil;
        if ([binary_archive serializeToURL:tmpUrl error:&err]) {
            std::filesystem::rename(tmp_path, path, ec);
            if (!ec) {
                archive_dirty.store(false, std::memory_order_release);
                LOG_INFO(Render, "Metal: saved MTLBinaryArchive to {}", path);
            } else {
                std::filesystem::remove(tmp_path, ec);
                LOG_WARNING(Render, "Metal: failed renaming binary archive temp file: {}",
                            ec.message());
            }
        } else {
            std::filesystem::remove(tmp_path, ec);
            LOG_WARNING(Render, "Metal: failed saving binary archive: {}",
                        err ? err.localizedDescription.UTF8String : "unknown");
        }
    }
}

void PipelineCache::SaveBinaryArchive() {
    archive_worker.WaitForRequests();
    SaveBinaryArchiveNow();
}

void PipelineCache::SaveBinaryArchiveAsync() {
    if (!archive_dirty.load(std::memory_order_acquire)) return;
    bool expected = false;
    if (!archive_save_queued.compare_exchange_strong(expected, true, std::memory_order_acq_rel)) {
        return;
    }
    archive_worker.QueueWork([this]() {
        SaveBinaryArchiveNow();
        archive_save_queued.store(false, std::memory_order_release);
    });
}

void PipelineCache::TickFrame() {
    if (!archive_dirty.load(std::memory_order_acquire)) {
        frames_since_archive_add = 0;
        return;
    }
    const u64 cur_count = archive_dirty_count.load(std::memory_order_acquire);
    if (cur_count != last_observed_dirty_count) {
        last_observed_dirty_count = cur_count;
        frames_since_archive_add = 0;
        // Flush promptly during large initial PSO bursts so even a short session persists cache.
        if (cur_count - last_saved_dirty_count >= 16) {
            last_saved_dirty_count = cur_count;
            SaveBinaryArchiveAsync();
        }
        return;
    }
    // Debounce ~3 seconds (180 frames) after the last new pipeline before persisting to disk.
    if (++frames_since_archive_add >= 180) {
        frames_since_archive_add = 0;
        last_saved_dirty_count = cur_count;
        SaveBinaryArchiveAsync();
    }
}

void PipelineCache::ClearMemoryCaches() {
    workers.WaitForRequests();
    archive_worker.WaitForRequests();
    std::scoped_lock lock{mutex};
    @autoreleasepool {
        for (auto& slot : pso_mru) {
            slot.key = 0;
            slot.pso = nil;
        }
        pso_mru_cursor = 0;
        pso_cache.clear();
        fallback_pso_cache.clear();
        vs_cache.clear();
        fs_cache.clear();
        depth_stencil_cache.clear();
        current_vs.reset();
        current_fs.reset();
        current_vs_hash = 0;
        current_fs_hash = 0;
        current_fs_writes_depth = false;
        current_fs_uses_fb_fetch = false;
        current_fs_used_tex_mask = 0x0Fu;
        current_fs_alpha_test_never = false;
        ResetBoundState();
    }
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

bool PipelineCache::UseProgrammableVertexShader(const Pica::RegsInternal& regs,
                                                Pica::ShaderSetup& setup,
                                                const VertexLayout& layout) {
    PicaVSConfig config{regs, setup};
    ExtraVSConfig extra = CalcExtraConfig(config);

    // Annotate exact integer/float/zero-w load flags from VertexLayout
    for (u32 i = 0; i < layout.attribute_count && i < MAX_VERTEX_ATTRIBUTES; ++i) {
        const auto& attr = layout.attributes[i];
        const u32 loc = attr.location.Value();
        if (loc >= 16) continue;
        using Fmt = Pica::PipelineRegs::VertexAttributeFormat;
        AttribLoadFlags f = AttribLoadFlags::Float;
        if (attr.type.Value() == Fmt::BYTE || attr.type.Value() == Fmt::SHORT) {
            f = AttribLoadFlags::Sint;
        } else if (attr.type.Value() == Fmt::UBYTE) {
            f = AttribLoadFlags::Uint;
        }
        if (attr.size.Value() < 4 && attr.size.Value() > 0) {
            // Metal pads missing vector components to (0,0,0,1); PICA pads W to 0 only for fixed
            // non-float attributes when requested. Keep default float4(x,y,z,1) unless needed.
        }
        extra.load_flags[loc] = f;
    }

    u64 hash = config.Hash();
    hash = HashBytes(extra.load_flags.data(), sizeof(extra.load_flags), hash);
    hash ^= extra.sanitize_mul ? 0x9E3779B97F4A7C15ULL : 0ULL;

    if (!current_is_trivial_vs && hash == current_vs_hash && current_vs &&
        !current_vs->failed.load(std::memory_order_acquire)) {
        return true;
    }

    std::shared_ptr<CompiledFunctionEntry> entry;
    bool need_compile = false;
    {
        std::scoped_lock lock{mutex};
        if (auto it = vs_cache.find(hash); it != vs_cache.end()) {
            entry = it->second;
        } else {
            entry = std::make_shared<CompiledFunctionEntry>();
            vs_cache.emplace(hash, entry);
            need_compile = true;
        }
    }

    if (need_compile) {
        std::string msl = ShaderGen::GenerateVertexShaderMSL(setup, config, extra);
        if (msl.empty()) {
            entry->failed.store(true, std::memory_order_release);
            entry->ready.store(true, std::memory_order_release);
            return false;
        }
        entry->msl_source = std::move(msl);

        // Compile vertex shader synchronously or via Metal compiler (VS count is small and fast)
        @autoreleasepool {
            id<MTLDevice> dev = instance.GetDevice();
            MTLCompileOptions* opts = [[MTLCompileOptions alloc] init];
            opts.languageVersion = MTLLanguageVersion3_0;
            opts.fastMathEnabled = !extra.sanitize_mul;
            NSString* src = [[NSString alloc] initWithBytes:entry->msl_source.data()
                                                     length:entry->msl_source.size()
                                                   encoding:NSUTF8StringEncoding];
            NSError* err = nil;
            id<MTLLibrary> lib = [dev newLibraryWithSource:src options:opts error:&err];
            if (lib) {
                entry->function = [lib newFunctionWithName:@"guest_vs_main"];
            }
            if (!entry->function) {
                LOG_WARNING(Render, "Metal VS compile failed: {}",
                            err ? err.localizedDescription.UTF8String : "unknown");
                entry->failed.store(true, std::memory_order_release);
            }
            entry->ready.store(true, std::memory_order_release);
        }
    }

    if (entry->failed.load(std::memory_order_acquire)) {
        return false;
    }

    current_vs = entry;
    current_vs_hash = hash;
    current_is_trivial_vs = false;
    return true;
}

void PipelineCache::UseTrivialVertexShader() {
    current_vs.reset();
    current_vs_hash = 0x5452495649414CULL; // "TRIVIAL"
    current_is_trivial_vs = true;
}

void PipelineCache::EnsureFragmentCompiled(const std::shared_ptr<CompiledFunctionEntry>& entry) {
    if (!entry || entry->ready.load(std::memory_order_acquire)) {
        return;
    }
    bool expected = false;
    if (entry->started.compare_exchange_strong(expected, true, std::memory_order_acq_rel)) {
        @autoreleasepool {
            id<MTLDevice> dev = instance.GetDevice();
            MTLCompileOptions* opts = [[MTLCompileOptions alloc] init];
            opts.languageVersion = MTLLanguageVersion3_0;
            opts.fastMathEnabled = YES;
            NSString* src = [[NSString alloc] initWithBytes:entry->msl_source.data()
                                                     length:entry->msl_source.size()
                                                   encoding:NSUTF8StringEncoding];
            NSError* err = nil;
            id<MTLLibrary> lib = [dev newLibraryWithSource:src options:opts error:&err];
            if (lib) {
                entry->function = [lib newFunctionWithName:@"guest_fs_main"];
            }
            if (!entry->function) {
                LOG_WARNING(Render, "Metal FS compile failed: {}",
                            err ? err.localizedDescription.UTF8String : "unknown");
                entry->failed.store(true, std::memory_order_release);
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

void PipelineCache::UseFragmentShader(const Pica::RegsInternal& regs,
                                      const Pica::Shader::UserConfig& user, u8 fs_overrides) {
    u8 cfg_tex_mask = Pica::Shader::FSResource::AllTex;
    FSConfig config{regs, fs_overrides, &cfg_tex_mask};
    config.ApplyProfile(profile);
    // ScissorMode::Include is enforced dynamically via MTLScissorRect (no FS discard),
    // so merge Include and Disabled into one MSL shader & PSO!
    if (config.framebuffer.scissor_test_mode == Pica::RasterizerRegs::ScissorMode::Include) {
        config.framebuffer.scissor_test_mode.Assign(Pica::RasterizerRegs::ScissorMode::Disabled);
    }
    u64 hash = config.Hash();
    hash = HashBytes(&user, sizeof(user), hash);

    if (hash == current_fs_hash && current_fs) {
        return;
    }

    std::shared_ptr<CompiledFunctionEntry> entry;
    {
        std::scoped_lock lock{mutex};
        if (auto it = fs_cache.find(hash); it != fs_cache.end()) {
            entry = it->second;
        } else {
            entry = std::make_shared<CompiledFunctionEntry>();
            auto generated = ShaderGen::GenerateFragmentShaderMSL(config, user, profile);
            entry->writes_depth = generated.writes_depth;
            entry->uses_fb_fetch = generated.uses_framebuffer_fetch;
            entry->is_shadow = generated.is_shadow_rendering;
            entry->alpha_test_never = generated.alpha_test_never;
            entry->used_tex_mask = generated.used_tex_mask;
            entry->msl_source = std::move(generated.source);
            fs_cache.emplace(hash, entry);
        }
    }

    // Do NOT queue a separate FS compile job on `workers`: BindPipeline compiles FS + PSO
    // inside a single atomic worker task via EnsureFragmentCompiled(), eliminating any
    // possibility of worker-pool starvation deadlock!
    current_fs = entry;
    current_fs_hash = hash;
    current_fs_writes_depth = entry->writes_depth;
    current_fs_uses_fb_fetch = entry->uses_fb_fetch;
    current_fs_used_tex_mask = entry->used_tex_mask;
    current_fs_alpha_test_never = entry->alpha_test_never;
}

void PipelineCache::QueryBlendEmulation(const Pica::RegsInternal& regs, bool& rgb_emulation,
                                        bool& alpha_emulation) const {
    using Eq = Pica::FramebufferRegs::BlendEquation;
    using F = Pica::FramebufferRegs::BlendFactor;
    const auto& ab = regs.framebuffer.output_merger.alpha_blending;
    const bool enabled = regs.framebuffer.output_merger.alphablend_enable != 0;
    const auto rgb_eq = ab.blend_equation_rgb.Value();
    const auto a_eq = ab.blend_equation_a.Value();
    rgb_emulation = enabled && (rgb_eq == Eq::Min || rgb_eq == Eq::Max) &&
                    (ab.factor_source_rgb != F::One || ab.factor_dest_rgb != F::One);
    alpha_emulation = enabled && (a_eq == Eq::Min || a_eq == Eq::Max) &&
                      (ab.factor_source_a != F::One || ab.factor_dest_a != F::One);
}

u64 PipelineCache::HashPipelineKey(const StaticPipelineInfo& st) const noexcept {
    u64 h = 14695981039346656037ULL;
    h = HashBytes(&st.blending, sizeof(st.blending), h);
    h = HashBytes(&st.attachments, sizeof(st.attachments), h);
    h = HashBytes(&st.vs_hash, sizeof(st.vs_hash), h);
    h = HashBytes(&st.fs_hash, sizeof(st.fs_hash), h);
    h = HashBytes(&st.vertex_layout.binding_count, 2, h);
    if (st.vertex_layout.binding_count > 0) {
        h = HashBytes(st.vertex_layout.bindings.data(),
                      st.vertex_layout.binding_count * sizeof(VertexBinding), h);
    }
    if (st.vertex_layout.attribute_count > 0) {
        h = HashBytes(st.vertex_layout.attributes.data(),
                      st.vertex_layout.attribute_count * sizeof(VertexAttribute), h);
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

MTLVertexDescriptor* PipelineCache::MakeVertexDescriptor(const VertexLayout& layout) const {
    MTLVertexDescriptor* vd = [MTLVertexDescriptor vertexDescriptor];
    for (u32 i = 0; i < layout.binding_count && i < MAX_VERTEX_BINDINGS; ++i) {
        const auto& b = layout.bindings[i];
        const u32 slot = VERTEX_BUFFER_BASE_SLOT + b.binding.Value();
        vd.layouts[slot].stride = std::max<NSUInteger>(4u, b.byte_count.Value());
        vd.layouts[slot].stepFunction =
            b.fixed.Value() ? MTLVertexStepFunctionConstant : MTLVertexStepFunctionPerVertex;
        vd.layouts[slot].stepRate = b.fixed.Value() ? 0 : 1;
    }
    for (u32 i = 0; i < layout.attribute_count && i < MAX_VERTEX_ATTRIBUTES; ++i) {
        const auto& a = layout.attributes[i];
        const u32 loc = a.location.Value();
        if (loc >= MAX_VERTEX_ATTRIBUTES) continue;
        vd.attributes[loc].bufferIndex = VERTEX_BUFFER_BASE_SLOT + a.binding.Value();
        vd.attributes[loc].offset = a.offset.Value();
        vd.attributes[loc].format = PicaToMTL::VertexFormat(a.type.Value(), a.size.Value());
    }
    return vd;
}

id<MTLRenderPipelineState> PipelineCache::BuildRenderPipelineSync(const StaticPipelineInfo& st,
                                                                  id<MTLFunction> vs_fn,
                                                                  id<MTLFunction> fs_fn,
                                                                  MTLPixelFormat color_fmt,
                                                                  MTLPixelFormat depth_fmt,
                                                                  MTLPixelFormat stencil_fmt,
                                                                  bool add_to_archive) {
    if (!vs_fn || !fs_fn) return nil;

    @autoreleasepool {
        id<MTLDevice> dev = instance.GetDevice();
        MTLRenderPipelineDescriptor* desc = [[MTLRenderPipelineDescriptor alloc] init];
        desc.vertexFunction = vs_fn;
        desc.fragmentFunction = fs_fn;
        desc.vertexDescriptor = MakeVertexDescriptor(st.vertex_layout);
        desc.rasterSampleCount = std::max<NSUInteger>(1u, st.attachments.sample_count);

        if (!st.is_shadow_rendering && color_fmt != MTLPixelFormatInvalid) {
            MTLRenderPipelineColorAttachmentDescriptor* ca = desc.colorAttachments[0];
            ca.pixelFormat = color_fmt;

            u32 mask = st.blending.color_write_mask;
            if (!st.blending.blend_enable &&
                st.blending.logic_op == Pica::FramebufferRegs::LogicOp::NoOp) {
                mask = 0;
            }
            ca.writeMask = PicaToMTL::ColorWriteMask(mask);

            if (st.blending.blend_enable) {
                ca.blendingEnabled = YES;
                if (st.blending.rgb_blend_emulation) {
                    ca.rgbBlendOperation = MTLBlendOperationAdd;
                    ca.sourceRGBBlendFactor = MTLBlendFactorOne;
                    ca.destinationRGBBlendFactor = MTLBlendFactorZero;
                } else {
                    ca.rgbBlendOperation = PicaToMTL::BlendEquation(st.blending.color_blend_eq);
                    ca.sourceRGBBlendFactor =
                        PicaToMTL::BlendFunc(st.blending.src_color_blend_factor);
                    ca.destinationRGBBlendFactor =
                        PicaToMTL::BlendFunc(st.blending.dst_color_blend_factor);
                }

                if (st.blending.alpha_blend_emulation) {
                    ca.alphaBlendOperation = MTLBlendOperationAdd;
                    ca.sourceAlphaBlendFactor = MTLBlendFactorOne;
                    ca.destinationAlphaBlendFactor = MTLBlendFactorZero;
                } else {
                    ca.alphaBlendOperation = PicaToMTL::BlendEquation(st.blending.alpha_blend_eq);
                    ca.sourceAlphaBlendFactor =
                        PicaToMTL::BlendFunc(st.blending.src_alpha_blend_factor);
                    ca.destinationAlphaBlendFactor =
                        PicaToMTL::BlendFunc(st.blending.dst_alpha_blend_factor);
                }
            }
        }

        if (!st.is_shadow_rendering && depth_fmt != MTLPixelFormatInvalid) {
            desc.depthAttachmentPixelFormat = depth_fmt;
            if (stencil_fmt != MTLPixelFormatInvalid) {
                desc.stencilAttachmentPixelFormat = stencil_fmt;
            }
        }

        NSError* err = nil;
        id<MTLRenderPipelineState> pso = nil;
        id<MTLBinaryArchive> local_archive = nil;
        if (add_to_archive) {
            // Shared read lock allows parallel zero-compile archive lookups across PSO workers
            // while excluding concurrent archive mutation/serialization on archive_worker.
            std::shared_lock lk{archive_mutex};
            local_archive = binary_archive;
            if (local_archive) {
                desc.binaryArchives = @[ local_archive ];
                pso = [dev newRenderPipelineStateWithDescriptor:desc
                                                        options:MTLPipelineOptionFailOnBinaryArchiveMiss
                                                     reflection:nil
                                                          error:&err];
                if (pso) {
                    instance.Metrics().binary_archive_hits.fetch_add(1, std::memory_order_relaxed);
                    return pso;
                }
                err = nil;
                desc.binaryArchives = nil;
            }
        }

        pso = [dev newRenderPipelineStateWithDescriptor:desc error:&err];
        if (!pso) {
            LOG_WARNING(Render, "Metal PSO creation failed: {}",
                        err ? err.localizedDescription.UTF8String : "unknown");
            return nil;
        }

        if (add_to_archive && local_archive) {
            // Offload addRenderPipelineFunctionsWithDescriptor: to the background serial archive
            // writer so synchronous PSO builds never stall twice compiling the same pipeline!
            archive_worker.QueueWork([this, desc, local_archive]() {
                @autoreleasepool {
                    std::unique_lock lk{archive_mutex};
                    if (binary_archive == local_archive) {
                        NSError* archErr = nil;
                        if ([binary_archive addRenderPipelineFunctionsWithDescriptor:desc
                                                                               error:&archErr]) {
                            archive_dirty.store(true, std::memory_order_release);
                            archive_dirty_count.fetch_add(1, std::memory_order_relaxed);
                        }
                    }
                }
            });
        }
        return pso;
    }
}

id<MTLRenderPipelineState> PipelineCache::GetOrCreateFallbackPipeline(
    const StaticPipelineInfo& st, MTLPixelFormat color_fmt, MTLPixelFormat depth_fmt,
    MTLPixelFormat stencil_fmt, bool uses_tex0) {
    StaticPipelineInfo fb_st = st;
    const u64 tag = uses_tex0 ? 0xFA11BAC4ULL : 0xFA11BAC5ULL;
    fb_st.fs_hash = tag ^ (static_cast<u64>(color_fmt) << 32) ^
                    (static_cast<u64>(depth_fmt) << 16) ^ static_cast<u64>(stencil_fmt);
    const u64 key = HashPipelineKey(fb_st);
    {
        std::scoped_lock lock{mutex};
        if (auto it = fallback_pso_cache.find(key); it != fallback_pso_cache.end()) {
            return it->second->pipeline;
        }
    }

    id<MTLFunction> vs_fn = current_is_trivial_vs ? trivial_vs_fn
                                                  : (current_vs ? current_vs->function : trivial_vs_fn);
    id<MTLFunction> fb_fs =
        uses_tex0 ? fallback_fs_fn : (fallback_fs_notex_fn ? fallback_fs_notex_fn : fallback_fs_fn);
    id<MTLRenderPipelineState> pso =
        BuildRenderPipelineSync(fb_st, vs_fn, fb_fs, color_fmt, depth_fmt, stencil_fmt, false);
    if (pso) {
        auto entry = std::make_shared<CompiledPipelineEntry>();
        entry->pipeline = pso;
        entry->ready.store(true, std::memory_order_release);
        std::scoped_lock lock{mutex};
        fallback_pso_cache.emplace(key, entry);
    }
    return pso;
}

bool PipelineCache::BindPipeline(const PipelineInfo& info, bool wait_built) {
    id<MTLRenderCommandEncoder> enc = renderpass_cache.ActiveEncoder();
    if (!enc) return false;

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
    CanonicalizePipelineState(st);

    u64 key = HashPipelineKey(st);
    const u64 fmt_sig = (static_cast<u64>(color_fmt) << 32) ^
                        (static_cast<u64>(depth_fmt) << 16) ^ static_cast<u64>(stencil_fmt);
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

        if (need_build) {
            auto vs_ref = current_vs;
            auto fs_ref = current_fs;
            const bool is_trivial = current_is_trivial_vs;
            auto build_task = [this, st, pso_entry, vs_ref, fs_ref, is_trivial, color_fmt, depth_fmt,
                               stencil_fmt]() {
                if (fs_ref) {
                    EnsureFragmentCompiled(fs_ref);
                }
                id<MTLFunction> vs_fn =
                    is_trivial ? trivial_vs_fn : (vs_ref ? vs_ref->function : nil);
                id<MTLFunction> fs_fn = fs_ref ? fs_ref->function : nil;
                id<MTLRenderPipelineState> built =
                    BuildRenderPipelineSync(st, vs_fn, fs_fn, color_fmt, depth_fmt, stencil_fmt, true);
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

            // Fidelity rule: shaders that write custom depth (W-buffer), use Framebuffer Fetch
            // (LogicOp/MinMax blend), or render shadow maps cannot be approximated by a simple
            // fallback without visual/depth corruption, so compile them synchronously once (and
            // persist them in MTLBinaryArchive).
            const bool must_wait =
                wait_built || st.is_shadow_rendering || current_fs_writes_depth ||
                current_fs_uses_fb_fetch;
            if (async_shaders && !must_wait) {
                instance.Metrics().pso_async_compiles.fetch_add(1, std::memory_order_relaxed);
                workers.QueueWork(std::move(build_task));
            } else {
                instance.Metrics().pso_sync_compiles.fetch_add(1, std::memory_order_relaxed);
                build_task();
            }
        } else if (pso_entry->ready.load(std::memory_order_acquire)) {
            instance.Metrics().pso_cache_hits.fetch_add(1, std::memory_order_relaxed);
        }

        const bool must_wait_ready =
            wait_built || st.is_shadow_rendering || current_fs_writes_depth ||
            current_fs_uses_fb_fetch;
        const bool fallback_uses_tex0 = (current_fs_used_tex_mask & 0x01u) != 0;

        if (pso_entry->ready.load(std::memory_order_acquire)) {
            active_pso = pso_entry->pipeline;
            if (active_pso) {
                pso_mru[pso_mru_cursor] = PsoMruSlot{key, active_pso};
                pso_mru_cursor = (pso_mru_cursor + 1u) % PSO_MRU_SIZE;
            }
        } else if (must_wait_ready) {
            std::unique_lock lk{pso_entry->build_mutex};
            pso_entry->build_cv.wait(lk, [&] { return pso_entry->ready.load(std::memory_order_acquire); });
            active_pso = pso_entry->pipeline;
            if (active_pso) {
                pso_mru[pso_mru_cursor] = PsoMruSlot{key, active_pso};
                pso_mru_cursor = (pso_mru_cursor + 1u) % PSO_MRU_SIZE;
            }
        } else {
            // Zero-stutter fallback draw while specialized MSL compiles on background workers!
            active_pso = GetOrCreateFallbackPipeline(st, color_fmt, depth_fmt, stencil_fmt,
                                                     fallback_uses_tex0);
            instance.Metrics().pso_fallback_draws.fetch_add(1, std::memory_order_relaxed);
        }

        // If specialized shader compilation failed, fall back cleanly instead of dropping the draw
        if (!active_pso && !st.is_shadow_rendering) {
            active_pso = GetOrCreateFallbackPipeline(st, color_fmt, depth_fmt, stencil_fmt,
                                                     fallback_uses_tex0);
        }
    }

    if (!active_pso) {
        return false;
    }

    const bool new_enc = (enc != last_encoder) || scheduler.IsStateDirty(StateFlags::Pipeline);
    if (new_enc) {
        ResetBoundState();
        last_encoder = enc;
        scheduler.MarkStateNonDirty(StateFlags::Pipeline);
    }

    if (active_pso != bound_pso) {
        [enc setRenderPipelineState:active_pso];
        bound_pso = active_pso;
    }

    if (!st.is_shadow_rendering && depth_fmt != MTLPixelFormatInvalid) {
        id<MTLDepthStencilState> ds = GetOrCreateDepthStencil(
            st.depth_stencil, info.dynamic_info.stencil_compare_mask,
            info.dynamic_info.stencil_write_mask);
        if (ds && ds != bound_ds) {
            [enc setDepthStencilState:ds];
            bound_ds = ds;
        }
        if (stencil_fmt != MTLPixelFormatInvalid &&
            info.dynamic_info.stencil_reference != bound_stencil_ref) {
            [enc setStencilReferenceValue:info.dynamic_info.stencil_reference];
            bound_stencil_ref = info.dynamic_info.stencil_reference;
        }
    }

    const u8 cull_key = static_cast<u8>((static_cast<u8>(st.rasterization.cull_mode.Value()) << 1) |
                                        st.rasterization.flip_viewport.Value());
    if (new_enc || cull_key != bound_cull_key) {
        [enc setCullMode:PicaToMTL::CullMode(st.rasterization.cull_mode,
                                             st.rasterization.flip_viewport != 0)];
        [enc setFrontFacingWinding:PicaToMTL::FrontFace(st.rasterization.cull_mode)];
        bound_cull_key = cull_key;
    }

    // Series 16 Lot 4: dynamic Metal depth clip/clamp mode (zero PSO duplication!).
    // Custom Z-buffer depth map clamps depth to [0, 1] while clip_distance[2] clips z < -w.
    const s8 dc = info.dynamic_info.depth_clamp ? 1 : 0;
    if (new_enc || dc != bound_depth_clamp) {
        [enc setDepthClipMode:(dc ? MTLDepthClipModeClamp : MTLDepthClipModeClip)];
        bound_depth_clamp = dc;
    }

    const auto& vp = info.dynamic_info.viewport;
    if (new_enc || vp != bound_viewport) {
        const s32 vp_w = std::max<s32>(1, std::abs(vp.right - vp.left));
        const s32 vp_h = std::max<s32>(1, std::abs(vp.bottom - vp.top));
        const s32 vp_x = std::min(vp.left, vp.right);
        const s32 vp_y = std::min(vp.top, vp.bottom);
        [enc setViewport:MTLViewport{
                             static_cast<double>(vp_x),
                             static_cast<double>(vp_y),
                             static_cast<double>(vp_w),
                             static_cast<double>(vp_h),
                             0.0,
                             1.0,
                         }];
        bound_viewport = vp;
    }

    // Metal requires scissor.x + scissor.width <= fb_w and scissor.y + scissor.height <= fb_h!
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
        [enc setScissorRect:MTLScissorRect{sx, sy, sw, sh}];
        bound_scissor = sc;
    }

    if (new_enc || info.dynamic_info.blend_color != bound_blend_color) {
        const auto c = PicaToMTL::ColorRGBA8(info.dynamic_info.blend_color);
        [enc setBlendColorRed:c[0] green:c[1] blue:c[2] alpha:c[3]];
        bound_blend_color = info.dynamic_info.blend_color;
    }

    return true;
}

} // namespace Metal
