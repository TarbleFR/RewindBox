// rbharness (Beetle PSX HW): deterministic work harness for the Beetle PSX HW libretro core (RewindBox).
// Derived from tools/azahar_bench/rbharness.cpp (same Vulkan work counters and A18 Pro cost model).
// Additions for Beetle at high internal resolutions:
//   - live Vulkan device memory (vkAllocateMemory - vkFreeMemory): peak and end, in work.json;
//   - a model of RewindBox's Vulkan -> Metal hand-off (LibretroVulkanRenderer.m): two sync slots,
//     an image lent directly to Metal only when the core keeps one image per sync index for
//     --direct-streak frames and its format is in --direct-formats; otherwise a conversion blit
//     (format not in the list), a GPU copy into the slot's buffer and a Metal copy into an upload
//     texture, each counted in handoff_bytes; the host memory those copies keep (2 slot buffers,
//     2 conversion images, 3 upload textures per format) is modelled too, and released after
//     --trim-frames direct frames when --host-trim 1 (copyResourcesIdleHandler set for the core);
//   - frames.tsv keeps the raw image hash and an RGB888 hash of the decoded picture (rgb_xxh128),
//     so a change of the handed-over format with an identical picture is recognised.
// The rest of this header is the Azahar harness's.
//
// A minimal libretro frontend with a Vulkan context (lavapipe on Linux). It runs a 3DS program for
// a fixed number of frames at a given internal resolution and writes:
//   frames.tsv : per frame, a 128-bit hash of the image the core hands over and of the audio;
//   work.json  : per-frame work counted at the Vulkan level, independent of the host's speed
//                (averages over the frames from --warmup on);
//   work_frames.tsv: the same counters for each frame (report.py aligns windows on content);
//   frame_N.ppm: selected frames.
// D24S8 and X8_D24 are hidden from the core, as on an Apple GPU (MoltenVK serves them as D32F + S8
// and D32F): the core takes the iPhone's fallback formats. RBH_NATIVE_D24=1 keeps them (diagnosis),
// RBH_PASSLOG=1 prints one line per render pass (framebuffer, render area, scissor union, load
// operations: L load, C clear, D don't care, stencil after '/'),
// RBH_POISON=1 turns every DONT_CARE load into a CLEAR and replaces every CLEAR value by values no game
// draws (compare two cores both under it: what a pass does not load must be entirely overwritten),
// RBH_DRAWLOG=N[-M] the R, Z and shader size of every draw counted in frames N..M.
// CPU-side churn: descriptor writes (vkUpdateDescriptorSets), sets allocated and set binds.
// Known artefact: inside a long render pass, lavapipe can report a much larger R for one W-buffer
// draw than the same command stream split in two passes (Z unchanged, images identical).
// Work is counted by wrapping the Vulkan entry points the core loads through the frontend's
// vkGetInstanceProcAddr. Byte counts follow how MoltenVK runs the commands on an Apple GPU
// (tile load/store of whole attachments, combined depth-stencil stored as D32F + S8).
// Fragment work is counted with occlusion queries on two variants of every draw (trivial
// fragment shader, no writes): R = rasterised samples, Z = samples passing the depth/stencil
// tests at that point. A fragment shader that writes depth runs on R samples (no early
// depth test, no hidden-surface removal); otherwise on at most Z.
// Nothing here is timed: lavapipe speed is not a measurement of an A18 Pro.

#include <dlfcn.h>
#include <unistd.h>
#include <atomic>
#include <cassert>
#include <cinttypes>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <map>
#include <mutex>
#include <set>
#include <string>
#include <unordered_map>
#include <vector>

#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>
#include "libretro.h"
#include "libretro_vulkan.h"
#define XXH_INLINE_ALL
#include "xxhash.h"

// ---------------------------------------------------------------------------------------------
// Options
static std::map<std::string, std::string> g_vars;
// Defaults the core declares (SET_VARIABLES: first value; SET_CORE_OPTIONS(_V2): default_value),
// returned for every key not set with --opt, as a frontend does (RewindBox: LibretroCoreOptions).
static std::map<std::string, std::string> g_defaults;
// --opt-at F key=value: the option changes before frame F (GET_VARIABLE_UPDATE then reports it once).
struct OptAt { uint32_t frame; std::string key, value; };
static std::vector<OptAt> g_opt_at;
static bool g_vars_updated;
// --serialize-at F: after frame F, a save state round trip (retro_serialize then retro_unserialize).
static std::set<uint32_t> g_serialize_at;
static std::string g_sysdir, g_savedir, g_outdir;
static FILE* g_corelog;
static std::set<unsigned> g_dump;
static bool g_count_fragments = true;
static std::string g_spirv_dir; // --dump-spirv: every shader module written there

// ---------------------------------------------------------------------------------------------
// Real Vulkan entry points
static PFN_vkGetInstanceProcAddr real_gipa;
static PFN_vkGetDeviceProcAddr real_gdpa;
#define REAL(name) static PFN_##name real_##name
REAL(vkCreateDevice);
REAL(vkEnumerateDeviceExtensionProperties);
REAL(vkCreateImage);
REAL(vkDestroyImage);
REAL(vkAllocateMemory);
REAL(vkFreeMemory);
REAL(vkBindImageMemory);
REAL(vkCreateImageView);
REAL(vkCreateFramebuffer);
REAL(vkCreateRenderPass);
REAL(vkCreateShaderModule);
REAL(vkCreateGraphicsPipelines);
REAL(vkCreateComputePipelines);
REAL(vkBeginCommandBuffer);
REAL(vkCmdBeginRenderPass);
REAL(vkCmdEndRenderPass);
REAL(vkCmdBindPipeline);
REAL(vkCmdDraw);
REAL(vkCmdDrawIndexed);
REAL(vkCmdDispatch);
REAL(vkCmdPipelineBarrier);
REAL(vkCmdBlitImage);
REAL(vkCmdCopyImage);
REAL(vkCmdCopyBufferToImage);
REAL(vkCmdCopyImageToBuffer);
REAL(vkCmdCopyBuffer);
REAL(vkCmdClearColorImage);
REAL(vkCmdClearDepthStencilImage);
REAL(vkCmdClearAttachments);
REAL(vkQueueSubmit);
REAL(vkWaitForFences);
REAL(vkCreateDescriptorPool);
REAL(vkCreateQueryPool);
REAL(vkCmdResetQueryPool);
REAL(vkCmdBeginQuery);
REAL(vkCmdEndQuery);
REAL(vkGetQueryPoolResults);
REAL(vkQueueWaitIdle);
REAL(vkGetPhysicalDeviceFormatProperties);
REAL(vkCmdSetScissor);
REAL(vkUpdateDescriptorSets);
REAL(vkAllocateDescriptorSets);
REAL(vkCmdBindDescriptorSets);

// ---------------------------------------------------------------------------------------------
// Tracked objects
struct ImageInfo {
    VkFormat format;
    uint32_t w, h, layers, levels;
    VkImageUsageFlags usage;
};
struct ViewInfo {
    VkImage image;
    VkFormat format;
};
struct AttachmentDesc {
    VkFormat format;
    VkAttachmentLoadOp load, stencil_load;
    VkAttachmentStoreOp store, stencil_store;
};
struct RenderPassInfo {
    std::vector<AttachmentDesc> attachments;
};
struct FramebufferInfo {
    VkRenderPass rp;
    std::vector<VkImageView> views;
    uint32_t w, h;
};
struct ShaderStats {
    uint32_t words = 0, instructions = 0, arith = 0, samples = 0, fetches = 0, loads = 0,
             stores = 0, branches = 0, kills = 0, image_rw = 0, atomics = 0;
    // Executable instructions of the entry point and of the functions it calls (each call
    // expanded); declarations, types, constants, decorations and uncalled functions excluded.
    uint32_t executed = 0;
    bool depth_replacing = false, fragment = false;
};
struct PipelineInfo {
    VkPipeline count_raster = VK_NULL_HANDLE; // trivial FS, no depth/stencil test, no writes
    VkPipeline count_depth = VK_NULL_HANDLE;  // trivial FS, same depth/stencil tests, no writes
    ShaderStats fs;
    bool depth_test = false, depth_write = false, stencil_test = false, blend = false;
    bool color_write = false;
};

static std::mutex g_mu;
static std::unordered_map<VkImage, ImageInfo> g_images;
static std::unordered_map<VkImageView, ViewInfo> g_views;
static std::unordered_map<VkRenderPass, RenderPassInfo> g_rps;
// RBH_POISON=1 (adversarial check of passes that do not load an attachment): every DONT_CARE load
// becomes a CLEAR and every CLEAR value is replaced, to values no game draws. Two cores compared
// under it give the same images only if what such a pass does not load is entirely overwritten.
static const bool g_poison = getenv("RBH_POISON") != nullptr;
static std::unordered_map<VkRenderPass, VkRenderPass> g_poison_rps;
static std::unordered_map<VkFramebuffer, FramebufferInfo> g_fbs;
static std::unordered_map<VkShaderModule, ShaderStats> g_shaders;
static std::unordered_map<VkPipeline, PipelineInfo> g_pipes;
static VkDevice g_device;
static VkShaderModule g_trivial_fs;
static std::set<VkImage> g_frame_images; // images handed to the frontend (composition targets)

// ---------------------------------------------------------------------------------------------
// Work counters (per frame window)
struct Work {
    uint64_t passes = 0, pass_pixels = 0;
    uint64_t att_load_bytes = 0, att_store_bytes = 0;  // tile loads/stores of attachments
    uint64_t depth_load_bytes = 0, depth_store_bytes = 0, stencil_bytes = 0;
    uint64_t blits = 0, blit_bytes = 0, copies = 0, copy_bytes = 0, uploads = 0, upload_bytes = 0;
    uint64_t downloads = 0, download_bytes = 0, clears = 0, clear_bytes = 0, buffer_copy_bytes = 0;
    uint64_t barriers = 0, image_barriers = 0, submits = 0, fence_waits = 0;
    uint64_t draws = 0, dispatches = 0, dispatch_groups = 0;
    uint64_t images_created = 0, image_bytes_created = 0, allocations = 0, alloc_bytes = 0;
    uint64_t pipelines = 0, shader_modules = 0, descriptor_pools = 0;
    uint64_t raster_samples = 0, ztest_samples = 0;     // R and Z over all counted draws
    uint64_t shaded = 0;                                 // fragment shader runs, current shaders
    uint64_t shaded_ideal = 0;                           // same, if no shader wrote depth
    uint64_t draws_depth_replacing = 0, draws_kill = 0, draws_blend = 0, draws_uncounted = 0;
    uint64_t fs_instr_executed = 0, fs_samples_executed = 0; // static counts x runs
    uint64_t draws_stencil = 0;
    uint64_t comp_passes = 0, comp_bytes = 0;            // passes drawing the image handed over
    uint64_t pass_blit_draws = 0, pass_blit_read_bytes = 0; // full-screen copies drawn by a pass
    uint64_t desc_writes = 0, desc_sets_allocated = 0, desc_binds = 0; // CPU-side descriptor churn
    uint64_t fs_module_instr_executed = 0; // previous count: whole module x runs (overstated)
    uint64_t desc_binds_same = 0; // binds equal to the previous one of the command buffer
    uint64_t handoff_direct = 0, handoff_copied = 0;     // RewindBox hand-off model, per frame
    uint64_t handoff_bytes = 0, handoff_convert_bytes = 0; // copies the hand-off makes (bytes moved)
};
static Work g_work_frame;
static unsigned g_video_w, g_video_h; // size of the last frame the core reported (video_refresh)
// Live Vulkan device memory (harness read-back buffer excluded: allocated through real entry points).
static std::unordered_map<VkDeviceMemory, VkDeviceSize> g_mem;
// Memory bound at offset 0 to a TRANSIENT_ATTACHMENT image: on an iPhone the core gets a
// LAZILY_ALLOCATED type there, which MoltenVK serves as MTLStorageModeMemoryless (MVKDevice.mm,
// initMemoryProperties): no memory at all. Excluded from the live total.
static std::set<VkDeviceMemory> g_mem_memoryless;
static uint64_t g_mem_live = 0, g_mem_peak = 0, g_mem_window_peak = 0;
// Host memory the modelled RewindBox copy path keeps.
static uint64_t g_host_mem_live = 0, g_host_mem_peak = 0;
static bool g_host_trim = false; // --host-trim
static unsigned g_direct_run;      // frames lent directly in a row (hand-off model)
static const char* kWorkNames[] = {"passes", "pass_pixels", "att_load_bytes", "att_store_bytes", "depth_load_bytes", "depth_store_bytes", "stencil_bytes", "blits", "blit_bytes", "copies", "copy_bytes", "uploads", "upload_bytes", "downloads", "download_bytes", "clears", "clear_bytes", "buffer_copy_bytes", "barriers", "image_barriers", "submits", "fence_waits", "draws", "dispatches", "dispatch_groups", "images_created", "image_bytes_created", "allocations", "alloc_bytes", "pipelines", "shader_modules", "descriptor_pools", "raster_samples", "ztest_samples", "shaded", "shaded_ideal", "draws_depth_replacing", "draws_kill", "draws_blend", "draws_uncounted", "fs_instr_executed", "fs_samples_executed", "draws_stencil", "comp_passes", "comp_bytes", "pass_blit_draws", "pass_blit_read_bytes", "desc_writes", "desc_sets_allocated", "desc_binds", "fs_module_instr_executed", "desc_binds_same", "handoff_direct", "handoff_copied", "handoff_bytes", "handoff_convert_bytes"};

static std::atomic<uint32_t> g_frame{0};
static uint32_t g_window_begin = 0;

// Per command buffer recording state.
struct DrawRec {
    uint32_t q_raster, q_depth; // ~0u when absent
    VkPipeline pipe;
    uint32_t blit_bpp; // non-zero: a full-screen triangle into a lone colour attachment (a copy)
};
struct CmdState {
    VkQueryPool pool = VK_NULL_HANDLE;
    uint32_t used = 0;
    bool in_pass = false;
    // Last descriptor set bind (redundancy count).
    VkPipelineBindPoint bind_point{};
    VkPipelineLayout bind_layout = VK_NULL_HANDLE;
    uint32_t bind_first = 0;
    std::vector<VkDescriptorSet> bind_sets;
    std::vector<uint32_t> bind_dyn;
    uint32_t pass_color_bpp = 0;    // lone colour attachment of the open pass (0: depth or more)
    VkPipeline pipe = VK_NULL_HANDLE;
    std::vector<DrawRec> draws;
    Work work; // commands recorded, added at submit
};
static std::unordered_map<VkCommandBuffer, CmdState> g_cmds;
static constexpr uint32_t kQueries = 16384;
static const bool g_passlog = getenv("RBH_PASSLOG") != nullptr; // diagnosis: one line per pass
// Diagnosis: RBH_DRAWLOG=N[-M] prints R, Z and the shader size of every draw counted in frames N..M.
static const long g_drawlog = getenv("RBH_DRAWLOG") ? atol(getenv("RBH_DRAWLOG")) : -1;
static const long g_drawlog_end = getenv("RBH_DRAWLOG") && strchr(getenv("RBH_DRAWLOG"), '-')
                                      ? atol(strchr(getenv("RBH_DRAWLOG"), '-') + 1)
                                      : g_drawlog;
struct PassLog { uint32_t fbw, fbh, ax, ay, aw, ah, sx0 = ~0u, sy0 = ~0u, sx1 = 0, sy1 = 0, draws = 0;
                 char loads[8] = {}; };
static std::unordered_map<VkCommandBuffer, PassLog> g_passlogs;


// ---------------------------------------------------------------------------------------------
// Apple storage size of a Vulkan format (bytes per texel; depth and stencil split).
static void FormatBytes(VkFormat f, uint32_t& color, uint32_t& depth, uint32_t& stencil) {
    color = depth = stencil = 0;
    switch (f) {
    case VK_FORMAT_D16_UNORM: depth = 2; return;
    case VK_FORMAT_D32_SFLOAT: depth = 4; return;
    case VK_FORMAT_X8_D24_UNORM_PACK32: depth = 4; return;
    case VK_FORMAT_D24_UNORM_S8_UINT: depth = 4; stencil = 1; return; // Apple: D32F + S8
    case VK_FORMAT_D32_SFLOAT_S8_UINT: depth = 4; stencil = 1; return;
    case VK_FORMAT_D16_UNORM_S8_UINT: depth = 4; stencil = 1; return;
    case VK_FORMAT_S8_UINT: stencil = 1; return;
    case VK_FORMAT_R5G6B5_UNORM_PACK16:
    case VK_FORMAT_B5G6R5_UNORM_PACK16:
    case VK_FORMAT_R5G5B5A1_UNORM_PACK16:
    case VK_FORMAT_A1R5G5B5_UNORM_PACK16:
    case VK_FORMAT_R4G4B4A4_UNORM_PACK16:
    case VK_FORMAT_B4G4R4A4_UNORM_PACK16:
    case VK_FORMAT_A4R4G4B4_UNORM_PACK16:
    case VK_FORMAT_R8G8_UNORM:
    case VK_FORMAT_R16_UNORM:
    case VK_FORMAT_R16_SFLOAT: color = 2; return;
    case VK_FORMAT_R8_UNORM: color = 1; return;
    case VK_FORMAT_R16G16B16A16_SFLOAT: color = 8; return;
    default: color = 4; return;
    }
}

static uint64_t ImageLevelBytes(const ImageInfo& im, uint32_t level, VkImageAspectFlags aspect) {
    uint32_t c, d, s;
    FormatBytes(im.format, c, d, s);
    const uint64_t px = uint64_t(std::max(1u, im.w >> level)) * std::max(1u, im.h >> level);
    uint64_t b = 0;
    if (aspect & VK_IMAGE_ASPECT_COLOR_BIT) b += px * c;
    if (aspect & VK_IMAGE_ASPECT_DEPTH_BIT) b += px * d;
    if (aspect & VK_IMAGE_ASPECT_STENCIL_BIT) b += px * s;
    return b;
}

static uint64_t RegionBytes(VkImage image, const VkImageSubresourceLayers& sub, VkExtent3D ext) {
    auto it = g_images.find(image);
    if (it == g_images.end()) return 0;
    uint32_t c, d, s;
    FormatBytes(it->second.format, c, d, s);
    const uint64_t px = uint64_t(ext.width) * ext.height * std::max(1u, ext.depth) *
                        std::max(1u, sub.layerCount == VK_REMAINING_ARRAY_LAYERS ? 1u : sub.layerCount);
    uint64_t b = 0;
    if (sub.aspectMask & VK_IMAGE_ASPECT_COLOR_BIT) b += px * c;
    if (sub.aspectMask & VK_IMAGE_ASPECT_DEPTH_BIT) b += px * d;
    if (sub.aspectMask & VK_IMAGE_ASPECT_STENCIL_BIT) b += px * s;
    return b;
}

// ---------------------------------------------------------------------------------------------
// SPIR-V statistics (static counts).
static ShaderStats AnalyzeSpirv(const uint32_t* code, size_t words) {
    ShaderStats st;
    st.words = static_cast<uint32_t>(words);
    if (words < 5 || code[0] != 0x07230203) return st;
    struct Function {
        uint32_t executable = 0;
        std::vector<uint32_t> calls;
    };
    std::unordered_map<uint32_t, Function> functions;
    Function* current = nullptr;
    uint32_t entry = 0;
    for (size_t i = 5; i < words;) {
        const uint32_t op = code[i] & 0xFFFF, wc = code[i] >> 16;
        if (wc == 0) break;
        st.instructions++;
        if (op == 15 && entry == 0 && i + 2 < words) entry = code[i + 2]; // OpEntryPoint
        if (op == 54 && i + 2 < words) {                                   // OpFunction
            current = &functions[code[i + 2]];
        } else if (op == 56) {                                             // OpFunctionEnd
            current = nullptr;
        } else if (current) {
            if (op == 57 && i + 3 < words) current->calls.push_back(code[i + 3]); // OpFunctionCall
            // OpLabel, OpSelectionMerge, OpLoopMerge, OpFunctionParameter, OpVariable, OpLine,
            // OpNoLine: structure and declarations, not executed.
            const bool structural = op == 248 || op == 247 || op == 246 || op == 55 || op == 59 ||
                                    op == 8 || op == 317;
            if (!structural) current->executable++;
        }
        switch (op) {
        case 15: // OpEntryPoint
            if (i + 1 < words && code[i + 1] == 4) st.fragment = true;
            break;
        case 16: // OpExecutionMode
            if (i + 2 < words && code[i + 2] == 12) st.depth_replacing = true;
            break;
        case 61: st.loads++; break;
        case 62: st.stores++; break;
        case 87: case 88: case 89: case 90: case 91: case 92: case 93: case 94:
            st.samples++; break;
        case 95: st.fetches++; break;
        case 98: case 99: st.image_rw++; break;
        case 249: case 250: case 251: st.branches++; break; // OpBranch, BranchConditional, Switch
        case 252: case 5380: st.kills++; break;             // OpKill, OpDemoteToHelperInvocation
        default:
            if ((op >= 126 && op <= 205) || op == 12 /*ExtInst*/) st.arith++;
            if (op >= 227 && op <= 242) st.atomics++;
            break;
        }
        i += wc;
    }
    std::function<uint64_t(uint32_t, int)> expand = [&](uint32_t id, int depth) -> uint64_t {
        const auto it = functions.find(id);
        if (it == functions.end() || depth > 16) return 0;
        uint64_t n = it->second.executable;
        for (const uint32_t callee : it->second.calls) n += expand(callee, depth + 1);
        return n;
    };
    st.executed = entry ? static_cast<uint32_t>(expand(entry, 0)) : st.instructions;
    return st;
}

// Trivial fragment shader: OpCapability Shader; GLSL.std.450 memory model; void main() {}.
static const uint32_t kTrivialFs[] = {
    0x07230203, 0x00010000, 0x00000000, 0x00000005, 0x00000000,
    0x00020011, 0x00000001,                         // OpCapability Shader
    0x0003000e, 0x00000000, 0x00000001,             // OpMemoryModel Logical GLSL450
    0x0005000f, 0x00000004, 0x00000001, 0x6e69616d, 0x00000000, // OpEntryPoint Fragment %1 "main"
    0x00030010, 0x00000001, 0x00000007,             // OpExecutionMode %1 OriginUpperLeft
    0x00020013, 0x00000002,                         // %2 = OpTypeVoid
    0x00030021, 0x00000003, 0x00000002,             // %3 = OpTypeFunction %2
    0x00050036, 0x00000002, 0x00000001, 0x00000000, 0x00000003, // %1 = OpFunction %2 None %3
    0x000200f8, 0x00000004,                         // OpLabel %4
    0x000100fd,                                     // OpReturn
    0x00010038,                                     // OpFunctionEnd
};

// ---------------------------------------------------------------------------------------------
// Wrappers
static VKAPI_ATTR VkResult VKAPI_CALL w_vkEnumerateDeviceExtensionProperties(
    VkPhysicalDevice gpu, const char* layer, uint32_t* count, VkExtensionProperties* props) {
    // Hide the extended dynamic state extensions: depth/stencil state then lives in the
    // pipelines, which the counting variants replace.
    uint32_t n = 0;
    VkResult r = real_vkEnumerateDeviceExtensionProperties(gpu, layer, &n, nullptr);
    if (r != VK_SUCCESS) return r;
    std::vector<VkExtensionProperties> all(n);
    real_vkEnumerateDeviceExtensionProperties(gpu, layer, &n, all.data());
    std::vector<VkExtensionProperties> kept;
    for (auto& e : all) {
        if (strstr(e.extensionName, "extended_dynamic_state")) continue;
        kept.push_back(e);
    }
    if (!props) {
        *count = static_cast<uint32_t>(kept.size());
        return VK_SUCCESS;
    }
    const uint32_t w = std::min<uint32_t>(*count, kept.size());
    memcpy(props, kept.data(), w * sizeof(VkExtensionProperties));
    *count = w;
    return w < kept.size() ? VK_INCOMPLETE : VK_SUCCESS;
}

// Apple GPUs have no D24S8 / X8_D24 (MoltenVK maps them to D32F + S8 / D32F): hide them so the
// core takes the same fallback formats as on the iPhone.
static const bool g_native_d24 = getenv("RBH_NATIVE_D24") != nullptr; // diagnosis only
static bool HiddenFormat(VkFormat f) {
    return !g_native_d24 &&
           (f == VK_FORMAT_D24_UNORM_S8_UINT || f == VK_FORMAT_X8_D24_UNORM_PACK32);
}
static VKAPI_ATTR void VKAPI_CALL w_vkGetPhysicalDeviceFormatProperties(VkPhysicalDevice gpu,
                                                                        VkFormat f,
                                                                        VkFormatProperties* p) {
    real_vkGetPhysicalDeviceFormatProperties(gpu, f, p);
    if (HiddenFormat(f)) *p = VkFormatProperties{};
}

static VKAPI_ATTR VkResult VKAPI_CALL w_vkCreateDevice(VkPhysicalDevice gpu,
                                                        const VkDeviceCreateInfo* ci,
                                                        const VkAllocationCallbacks* a,
                                                        VkDevice* dev) {
    VkDeviceCreateInfo copy = *ci;
    VkPhysicalDeviceFeatures feats{};
    // Enable precise occlusion queries wherever the core put its feature list.
    for (auto* p = (VkBaseOutStructure*)copy.pNext; p; p = p->pNext) {
        if (p->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2) {
            auto* f2 = (VkPhysicalDeviceFeatures2*)p;
            f2->features.occlusionQueryPrecise = VK_TRUE;
            f2->features.pipelineStatisticsQuery = VK_TRUE;
        }
    }
    if (copy.pEnabledFeatures) {
        feats = *copy.pEnabledFeatures;
        feats.occlusionQueryPrecise = VK_TRUE;
        copy.pEnabledFeatures = &feats;
    }
    VkResult r = real_vkCreateDevice(gpu, &copy, a, dev);
    if (r == VK_SUCCESS) g_device = *dev;
    else fprintf(stderr, "vkCreateDevice: %d (extensions %u)\n", r, copy.enabledExtensionCount);
    for (uint32_t i = 0; r != VK_SUCCESS && i < copy.enabledExtensionCount; i++)
        fprintf(stderr, "  ext %s\n", copy.ppEnabledExtensionNames[i]);
    return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL w_vkCreateImage(VkDevice d, const VkImageCreateInfo* ci,
                                                       const VkAllocationCallbacks* a, VkImage* img) {
    VkResult r = real_vkCreateImage(d, ci, a, img);
    if (r == VK_SUCCESS) {
        std::lock_guard lk{g_mu};
        g_images[*img] = ImageInfo{ci->format, ci->extent.width, ci->extent.height,
                                   ci->arrayLayers, ci->mipLevels, ci->usage};
        g_work_frame.images_created++;
        uint64_t b = 0;
        for (uint32_t l = 0; l < ci->mipLevels; l++)
            b += ImageLevelBytes(g_images[*img], l,
                                 VK_IMAGE_ASPECT_COLOR_BIT | VK_IMAGE_ASPECT_DEPTH_BIT |
                                     VK_IMAGE_ASPECT_STENCIL_BIT) * ci->arrayLayers;
        g_work_frame.image_bytes_created += b;
    }
    return r;
}

static VKAPI_ATTR void VKAPI_CALL w_vkDestroyImage(VkDevice d, VkImage img,
                                                    const VkAllocationCallbacks* a) {
    {
        std::lock_guard lk{g_mu};
        g_images.erase(img);
    }
    real_vkDestroyImage(d, img, a);
}

static VKAPI_ATTR VkResult VKAPI_CALL w_vkAllocateMemory(VkDevice d, const VkMemoryAllocateInfo* ai,
                                                          const VkAllocationCallbacks* a,
                                                          VkDeviceMemory* m) {
    VkResult r = real_vkAllocateMemory(d, ai, a, m);
    if (r == VK_SUCCESS) {
        std::lock_guard lk{g_mu};
        g_work_frame.allocations++;
        g_work_frame.alloc_bytes += ai->allocationSize;
        g_mem[*m] = ai->allocationSize;
        g_mem_live += ai->allocationSize;
    }
    return r;
}

static VKAPI_ATTR void VKAPI_CALL w_vkFreeMemory(VkDevice d, VkDeviceMemory m, const VkAllocationCallbacks* a) {
    {
        std::lock_guard lk{g_mu};
        auto it = g_mem.find(m);
        if (it != g_mem.end()) {
            if (!g_mem_memoryless.erase(m)) g_mem_live -= it->second;
            g_mem.erase(it);
        }
    }
    real_vkFreeMemory(d, m, a);
}

static VKAPI_ATTR VkResult VKAPI_CALL w_vkBindImageMemory(VkDevice d, VkImage img, VkDeviceMemory m,
                                                           VkDeviceSize off) {
    {
        std::lock_guard lk{g_mu};
        auto iit = g_images.find(img);
        auto mit = g_mem.find(m);
        if (iit != g_images.end() && (iit->second.usage & VK_IMAGE_USAGE_TRANSIENT_ATTACHMENT_BIT) &&
            mit != g_mem.end() && off == 0 && !g_mem_memoryless.count(m)) {
            uint64_t bytes = 0;
            for (uint32_t l = 0; l < iit->second.levels; l++)
                bytes += ImageLevelBytes(iit->second, l, VK_IMAGE_ASPECT_COLOR_BIT | VK_IMAGE_ASPECT_DEPTH_BIT |
                                                             VK_IMAGE_ASPECT_STENCIL_BIT) * iit->second.layers;
            // A block that holds this image essentially alone (the core's global allocation).
            if (mit->second <= bytes + bytes / 8 + (1u << 20)) {
                g_mem_memoryless.insert(m);
                g_mem_live -= mit->second;
            }
        }
    }
    return real_vkBindImageMemory(d, img, m, off);
}

static void SampleMemory() {
    std::lock_guard lk{g_mu};
    g_mem_peak = std::max(g_mem_peak, g_mem_live);
    g_mem_window_peak = std::max(g_mem_window_peak, g_mem_live);
}

static VKAPI_ATTR VkResult VKAPI_CALL w_vkCreateImageView(VkDevice d,
                                                           const VkImageViewCreateInfo* ci,
                                                           const VkAllocationCallbacks* a,
                                                           VkImageView* v) {
    VkResult r = real_vkCreateImageView(d, ci, a, v);
    if (r == VK_SUCCESS) {
        std::lock_guard lk{g_mu};
        g_views[*v] = ViewInfo{ci->image, ci->format};
    }
    return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL w_vkCreateRenderPass(VkDevice d,
                                                            const VkRenderPassCreateInfo* ci,
                                                            const VkAllocationCallbacks* a,
                                                            VkRenderPass* rp) {
    VkResult r = real_vkCreateRenderPass(d, ci, a, rp);
    if (r == VK_SUCCESS) {
        VkRenderPass twin = VK_NULL_HANDLE;
        if (g_poison) {
            std::vector<VkAttachmentDescription> atts(ci->pAttachments,
                                                      ci->pAttachments + ci->attachmentCount);
            bool dont_care = false;
            for (auto& at : atts) {
                if (at.loadOp == VK_ATTACHMENT_LOAD_OP_DONT_CARE) {
                    at.loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR;
                    dont_care = true;
                }
                if (at.stencilLoadOp == VK_ATTACHMENT_LOAD_OP_DONT_CARE) {
                    at.stencilLoadOp = VK_ATTACHMENT_LOAD_OP_CLEAR;
                    dont_care = true;
                }
            }
            if (dont_care) {
                VkRenderPassCreateInfo tci = *ci;
                tci.pAttachments = atts.data();
                if (real_vkCreateRenderPass(d, &tci, a, &twin) != VK_SUCCESS) twin = VK_NULL_HANDLE;
            }
        }
        std::lock_guard lk{g_mu};
        RenderPassInfo info;
        for (uint32_t i = 0; i < ci->attachmentCount; i++) {
            const auto& at = ci->pAttachments[i];
            info.attachments.push_back(AttachmentDesc{at.format, at.loadOp, at.stencilLoadOp,
                                                      at.storeOp, at.stencilStoreOp});
        }
        g_rps[*rp] = info;
        if (twin != VK_NULL_HANDLE) g_poison_rps[*rp] = twin;
    }
    return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL w_vkCreateFramebuffer(VkDevice d,
                                                             const VkFramebufferCreateInfo* ci,
                                                             const VkAllocationCallbacks* a,
                                                             VkFramebuffer* fb) {
    VkResult r = real_vkCreateFramebuffer(d, ci, a, fb);
    if (r == VK_SUCCESS) {
        std::lock_guard lk{g_mu};
        FramebufferInfo info{ci->renderPass, {}, ci->width, ci->height};
        for (uint32_t i = 0; i < ci->attachmentCount; i++) info.views.push_back(ci->pAttachments[i]);
        g_fbs[*fb] = info;
    }
    return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL w_vkCreateShaderModule(VkDevice d,
                                                              const VkShaderModuleCreateInfo* ci,
                                                              const VkAllocationCallbacks* a,
                                                              VkShaderModule* m) {
    VkResult r = real_vkCreateShaderModule(d, ci, a, m);
    if (r == VK_SUCCESS) {
        ShaderStats st = AnalyzeSpirv(ci->pCode, ci->codeSize / 4);
        if (!g_spirv_dir.empty()) {
            const XXH64_hash_t h = XXH3_64bits(ci->pCode, ci->codeSize);
            char name[64];
            snprintf(name, sizeof(name), "/%s_%016" PRIx64 ".spv", st.fragment ? "fs" : "xs", h);
            if (FILE* f = fopen((g_spirv_dir + name).c_str(), "wb")) {
                fwrite(ci->pCode, 1, ci->codeSize, f);
                fclose(f);
            }
        }
        std::lock_guard lk{g_mu};
        g_shaders[*m] = st;
        g_work_frame.shader_modules++;
    }
    return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL w_vkCreateGraphicsPipelines(
    VkDevice d, VkPipelineCache cache, uint32_t n, const VkGraphicsPipelineCreateInfo* cis,
    const VkAllocationCallbacks* a, VkPipeline* out) {
    VkResult r = real_vkCreateGraphicsPipelines(d, cache, n, cis, a, out);
    if (r != VK_SUCCESS) return r;
    if (g_count_fragments && !g_trivial_fs) {
        VkShaderModuleCreateInfo sci{VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO};
        sci.codeSize = sizeof(kTrivialFs);
        sci.pCode = kTrivialFs;
        real_vkCreateShaderModule(d, &sci, nullptr, &g_trivial_fs);
    }
    for (uint32_t i = 0; i < n; i++) {
        const auto& ci = cis[i];
        PipelineInfo info;
        int fs_index = -1;
        for (uint32_t s = 0; s < ci.stageCount; s++) {
            if (ci.pStages[s].stage == VK_SHADER_STAGE_FRAGMENT_BIT) {
                fs_index = static_cast<int>(s);
                std::lock_guard lk{g_mu};
                auto it = g_shaders.find(ci.pStages[s].module);
                if (it != g_shaders.end()) info.fs = it->second;
            }
        }
        if (ci.pDepthStencilState) {
            info.depth_test = ci.pDepthStencilState->depthTestEnable;
            info.depth_write = ci.pDepthStencilState->depthWriteEnable;
            info.stencil_test = ci.pDepthStencilState->stencilTestEnable;
        }
        if (ci.pColorBlendState) {
            for (uint32_t c = 0; c < ci.pColorBlendState->attachmentCount; c++) {
                info.blend |= ci.pColorBlendState->pAttachments[c].blendEnable != 0;
                info.color_write |= ci.pColorBlendState->pAttachments[c].colorWriteMask != 0;
            }
        }
        if (g_count_fragments && fs_index >= 0 && !ci.pRasterizationState->rasterizerDiscardEnable) {
            std::vector<VkPipelineShaderStageCreateInfo> stages(ci.pStages, ci.pStages + ci.stageCount);
            stages[fs_index].module = g_trivial_fs;
            stages[fs_index].pName = "main";
            stages[fs_index].pSpecializationInfo = nullptr;
            std::vector<VkPipelineColorBlendAttachmentState> blends;
            VkPipelineColorBlendStateCreateInfo cb{VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO};
            if (ci.pColorBlendState) {
                cb = *ci.pColorBlendState;
                blends.assign(ci.pColorBlendState->pAttachments,
                              ci.pColorBlendState->pAttachments + ci.pColorBlendState->attachmentCount);
                for (auto& b : blends) {
                    b.blendEnable = VK_FALSE;
                    b.colorWriteMask = 0;
                }
                cb.pAttachments = blends.data();
                cb.logicOpEnable = VK_FALSE;
            }
            VkPipelineDepthStencilStateCreateInfo ds_raster{VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO};
            VkPipelineDepthStencilStateCreateInfo ds_depth = ds_raster;
            if (ci.pDepthStencilState) {
                ds_raster = *ci.pDepthStencilState;
                ds_depth = *ci.pDepthStencilState;
            }
            ds_raster.depthTestEnable = VK_FALSE;
            ds_raster.depthWriteEnable = VK_FALSE;
            ds_raster.stencilTestEnable = VK_FALSE;
            ds_raster.depthBoundsTestEnable = VK_FALSE;
            ds_depth.depthWriteEnable = VK_FALSE;
            for (VkStencilOpState* s : {&ds_depth.front, &ds_depth.back}) {
                s->failOp = s->passOp = s->depthFailOp = VK_STENCIL_OP_KEEP;
                s->writeMask = 0;
            }
            VkGraphicsPipelineCreateInfo v = ci;
            v.stageCount = static_cast<uint32_t>(stages.size());
            v.pStages = stages.data();
            v.pColorBlendState = ci.pColorBlendState ? &cb : nullptr;
            v.flags &= ~VK_PIPELINE_CREATE_DERIVATIVE_BIT;
            v.basePipelineHandle = VK_NULL_HANDLE;
            v.basePipelineIndex = -1;
            if (ci.pDepthStencilState || true) {
                v.pDepthStencilState = &ds_raster;
                real_vkCreateGraphicsPipelines(d, VK_NULL_HANDLE, 1, &v, nullptr, &info.count_raster);
                if (info.depth_test || info.stencil_test) {
                    v.pDepthStencilState = &ds_depth;
                    real_vkCreateGraphicsPipelines(d, VK_NULL_HANDLE, 1, &v, nullptr, &info.count_depth);
                }
            }
        }
        std::lock_guard lk{g_mu};
        g_pipes[out[i]] = info;
        g_work_frame.pipelines++;
    }
    return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL w_vkCreateComputePipelines(
    VkDevice d, VkPipelineCache cache, uint32_t n, const VkComputePipelineCreateInfo* cis,
    const VkAllocationCallbacks* a, VkPipeline* out) {
    VkResult r = real_vkCreateComputePipelines(d, cache, n, cis, a, out);
    if (r == VK_SUCCESS) {
        std::lock_guard lk{g_mu};
        g_work_frame.pipelines += n;
    }
    return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL w_vkCreateDescriptorPool(VkDevice d,
                                                                const VkDescriptorPoolCreateInfo* ci,
                                                                const VkAllocationCallbacks* a,
                                                                VkDescriptorPool* p) {
    VkResult r = real_vkCreateDescriptorPool(d, ci, a, p);
    if (r == VK_SUCCESS) {
        std::lock_guard lk{g_mu};
        g_work_frame.descriptor_pools++;
    }
    return r;
}

static VKAPI_ATTR void VKAPI_CALL w_vkUpdateDescriptorSets(VkDevice d, uint32_t wc,
                                                           const VkWriteDescriptorSet* w,
                                                           uint32_t cc, const VkCopyDescriptorSet* c) {
    real_vkUpdateDescriptorSets(d, wc, w, cc, c);
    std::lock_guard lk{g_mu};
    for (uint32_t i = 0; i < wc; i++) g_work_frame.desc_writes += w[i].descriptorCount;
}

static VKAPI_ATTR VkResult VKAPI_CALL w_vkAllocateDescriptorSets(VkDevice d,
                                                                  const VkDescriptorSetAllocateInfo* ai,
                                                                  VkDescriptorSet* s) {
    VkResult r = real_vkAllocateDescriptorSets(d, ai, s);
    if (r == VK_SUCCESS) {
        std::lock_guard lk{g_mu};
        g_work_frame.desc_sets_allocated += ai->descriptorSetCount;
    }
    return r;
}

static VKAPI_ATTR void VKAPI_CALL w_vkCmdBindDescriptorSets(VkCommandBuffer cb, VkPipelineBindPoint bp,
                                                            VkPipelineLayout l, uint32_t first,
                                                            uint32_t n, const VkDescriptorSet* s,
                                                            uint32_t dn, const uint32_t* dyn) {
    real_vkCmdBindDescriptorSets(cb, bp, l, first, n, s, dn, dyn);
    std::lock_guard lk{g_mu};
    CmdState& st = g_cmds[cb];
    st.work.desc_binds++;
    const bool same = st.bind_layout == l && st.bind_point == bp && st.bind_first == first &&
                      st.bind_sets.size() == n && st.bind_dyn.size() == dn &&
                      std::equal(s, s + n, st.bind_sets.begin()) &&
                      (dn == 0 || std::equal(dyn, dyn + dn, st.bind_dyn.begin()));
    if (same) st.work.desc_binds_same++;
    st.bind_point = bp;
    st.bind_layout = l;
    st.bind_first = first;
    st.bind_sets.assign(s, s + n);
    st.bind_dyn.assign(dyn, dyn + dn);
}

static VKAPI_ATTR VkResult VKAPI_CALL w_vkBeginCommandBuffer(VkCommandBuffer cb,
                                                              const VkCommandBufferBeginInfo* bi) {
    VkResult r = real_vkBeginCommandBuffer(cb, bi);
    if (r != VK_SUCCESS) return r;
    std::lock_guard lk{g_mu};
    CmdState& st = g_cmds[cb];
    st.used = 0;
    st.in_pass = false;
    st.bind_layout = VK_NULL_HANDLE;
    st.bind_sets.clear();
    st.bind_dyn.clear();
    st.pipe = VK_NULL_HANDLE;
    st.draws.clear();
    st.work = Work{};
    if (g_count_fragments) {
        if (!st.pool) {
            VkQueryPoolCreateInfo qi{VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO};
            qi.queryType = VK_QUERY_TYPE_OCCLUSION;
            qi.queryCount = kQueries;
            real_vkCreateQueryPool(g_device, &qi, nullptr, &st.pool);
        }
        real_vkCmdResetQueryPool(cb, st.pool, 0, kQueries);
    }
    return r;
}

static VKAPI_ATTR void VKAPI_CALL w_vkCmdBeginRenderPass(VkCommandBuffer cb,
                                                          const VkRenderPassBeginInfo* bi,
                                                          VkSubpassContents c) {
    if (g_poison) {
        VkRenderPassBeginInfo pbi = *bi;
        std::vector<VkClearValue> clears;
        {
            std::lock_guard lk{g_mu};
            auto rit = g_rps.find(bi->renderPass);
            if (rit != g_rps.end()) {
                const auto& atts = rit->second.attachments;
                clears.resize(atts.size());
                bool any = false;
                for (size_t i = 0; i < atts.size(); i++) {
                    if (i < bi->clearValueCount && bi->pClearValues) clears[i] = bi->pClearValues[i];
                    uint32_t cbytes, dbytes, sbytes;
                    FormatBytes(atts[i].format, cbytes, dbytes, sbytes);
                    const bool loads_none = atts[i].load != VK_ATTACHMENT_LOAD_OP_LOAD ||
                                            (sbytes && atts[i].stencil_load != VK_ATTACHMENT_LOAD_OP_LOAD);
                    if (!loads_none) continue;
                    any = true;
                    if (dbytes || sbytes) {
                        clears[i].depthStencil = VkClearDepthStencilValue{0.37f, 0x5A};
                    } else {
                        clears[i].color = VkClearColorValue{{1.0f, 0.0f, 1.0f, 0.5f}};
                    }
                }
                auto tit = g_poison_rps.find(bi->renderPass);
                if (tit != g_poison_rps.end()) pbi.renderPass = tit->second;
                if (any) {
                    pbi.clearValueCount = static_cast<uint32_t>(clears.size());
                    pbi.pClearValues = clears.data();
                }
            }
        }
        real_vkCmdBeginRenderPass(cb, &pbi, c);
    } else {
        real_vkCmdBeginRenderPass(cb, bi, c);
    }
    std::lock_guard lk{g_mu};
    CmdState& st = g_cmds[cb];
    st.in_pass = true;
    st.work.passes++;
    auto fit = g_fbs.find(bi->framebuffer);
    auto rit = g_rps.find(bi->renderPass);
    if (fit == g_fbs.end() || rit == g_rps.end()) return;
    const auto& fb = fit->second;
    // MoltenVK: renderTargetWidth/Height = min(renderArea end, framebuffer extent); Metal loads
    // and stores the attachments over that whole region.
    const uint32_t rw = std::min<uint32_t>(bi->renderArea.offset.x + bi->renderArea.extent.width, fb.w);
    const uint32_t rh = std::min<uint32_t>(bi->renderArea.offset.y + bi->renderArea.extent.height, fb.h);
    const uint64_t px = uint64_t(rw) * rh;
    const bool whole = bi->renderArea.offset.x == 0 && bi->renderArea.offset.y == 0 &&
                       bi->renderArea.extent.width == fb.w && bi->renderArea.extent.height == fb.h;
    st.work.pass_pixels += px;
    if (g_passlog) {
        auto& pl = g_passlogs[cb];
        pl = PassLog{fb.w, fb.h, uint32_t(bi->renderArea.offset.x), uint32_t(bi->renderArea.offset.y),
                     bi->renderArea.extent.width, bi->renderArea.extent.height};
    }
    const auto& rp = rit->second;
    if (g_passlog) {
        // Load operations of each attachment (L load, C clear, D don't care; stencil after '/').
        auto& pl = g_passlogs[cb];
        size_t n = 0;
        const auto op = [](VkAttachmentLoadOp o) {
            return o == VK_ATTACHMENT_LOAD_OP_LOAD ? 'L' : o == VK_ATTACHMENT_LOAD_OP_CLEAR ? 'C' : 'D';
        };
        for (const auto& at : rp.attachments) {
            if (n + 4 >= sizeof(pl.loads)) break;
            pl.loads[n++] = op(at.load);
            uint32_t c_, d_, s_;
            FormatBytes(at.format, c_, d_, s_);
            if (s_) { pl.loads[n++] = '/'; pl.loads[n++] = op(at.stencil_load); }
        }
    }
    st.pass_color_bpp = 0;
    if (rp.attachments.size() == 1) {
        uint32_t c, d, s_;
        FormatBytes(rp.attachments[0].format, c, d, s_);
        if (!d && !s_) st.pass_color_bpp = c;
    }
    bool comp = false;
    for (VkImageView v : fb.views) {
        auto vit = g_views.find(v);
        if (vit != g_views.end() && g_frame_images.count(vit->second.image)) comp = true;
    }
    const uint64_t before = st.work.att_load_bytes + st.work.att_store_bytes;
    for (size_t i = 0; i < rp.attachments.size() && i < fb.views.size(); i++) {
        const auto& at = rp.attachments[i];
        uint32_t cbytes, dbytes, sbytes;
        FormatBytes(at.format, cbytes, dbytes, sbytes);
        // Memoryless on an Apple GPU (transient attachment, see g_mem_memoryless): MoltenVK turns a
        // load into DONT_CARE and never stores it (MVKRenderPass.mm, populateMTLRenderPass-
        // AttachmentDescriptor and getMTLStoreAction).
        {
            auto vit = g_views.find(fb.views[i]);
            if (vit != g_views.end()) {
                auto iit = g_images.find(vit->second.image);
                if (iit != g_images.end() && (iit->second.usage & VK_IMAGE_USAGE_TRANSIENT_ATTACHMENT_BIT)) continue;
            }
        }
        // MoltenVK honours a CLEAR or DONT_CARE load action only over the whole attachment
        // (MVKAttachmentDescription::populateMTLRenderPassAttachmentDescriptor); otherwise it
        // loads.
        const bool load = at.load == VK_ATTACHMENT_LOAD_OP_LOAD ||
                          (at.load != VK_ATTACHMENT_LOAD_OP_NONE_EXT && !whole);
        const bool sload = at.stencil_load == VK_ATTACHMENT_LOAD_OP_LOAD ||
                           (at.stencil_load != VK_ATTACHMENT_LOAD_OP_NONE_EXT && !whole);
        // MoltenVK stores whenever the pass does not cover the whole attachment, whatever the
        // store operation (getMTLStoreAction: !isRenderingEntireAttachment -> Store).
        const bool store = at.store == VK_ATTACHMENT_STORE_OP_STORE ||
                           (at.store != VK_ATTACHMENT_STORE_OP_NONE && !whole);
        const bool sstore = at.stencil_store == VK_ATTACHMENT_STORE_OP_STORE ||
                            (at.stencil_store != VK_ATTACHMENT_STORE_OP_NONE && !whole);
        const uint64_t cb_ = cbytes + dbytes;
        if (load) st.work.att_load_bytes += px * cb_;
        if (store) st.work.att_store_bytes += px * cb_;
        if (dbytes) {
            if (load) st.work.depth_load_bytes += px * dbytes;
            if (store) st.work.depth_store_bytes += px * dbytes;
        }
        if (sbytes) {
            if (sload) { st.work.att_load_bytes += px * sbytes; st.work.stencil_bytes += px * sbytes; }
            if (sstore) { st.work.att_store_bytes += px * sbytes; st.work.stencil_bytes += px * sbytes; }
        }
    }
    if (comp) {
        st.work.comp_passes++;
        st.work.comp_bytes += st.work.att_load_bytes + st.work.att_store_bytes - before;
    }
}

static VKAPI_ATTR void VKAPI_CALL w_vkCmdSetScissor(VkCommandBuffer cb, uint32_t first, uint32_t n,
                                                     const VkRect2D* r) {
    real_vkCmdSetScissor(cb, first, n, r);
    if (!g_passlog || !n) return;
    std::lock_guard lk{g_mu};
    auto& pl = g_passlogs[cb];
    pl.sx0 = std::min<uint32_t>(pl.sx0, r[0].offset.x);
    pl.sy0 = std::min<uint32_t>(pl.sy0, r[0].offset.y);
    pl.sx1 = std::max<uint32_t>(pl.sx1, r[0].offset.x + r[0].extent.width);
    pl.sy1 = std::max<uint32_t>(pl.sy1, r[0].offset.y + r[0].extent.height);
}

static VKAPI_ATTR void VKAPI_CALL w_vkCmdEndRenderPass(VkCommandBuffer cb) {
    real_vkCmdEndRenderPass(cb);
    if (g_passlog) {
        std::lock_guard lk{g_mu};
        auto& pl = g_passlogs[cb];
        fprintf(stderr, "pass frame=%u fb=%ux%u area=(%u,%u)+%ux%u scissor_union=(%u,%u)-(%u,%u) draws=%u loads=%s\n",
                g_frame.load(), pl.fbw, pl.fbh, pl.ax, pl.ay, pl.aw, pl.ah, pl.sx0, pl.sy0, pl.sx1, pl.sy1, pl.draws,
                pl.loads);
        pl = PassLog{};
    }
    std::lock_guard lk{g_mu};
    g_cmds[cb].in_pass = false;
}

static VKAPI_ATTR void VKAPI_CALL w_vkCmdBindPipeline(VkCommandBuffer cb, VkPipelineBindPoint bp,
                                                       VkPipeline p) {
    real_vkCmdBindPipeline(cb, bp, p);
    if (bp != VK_PIPELINE_BIND_POINT_GRAPHICS) return;
    std::lock_guard lk{g_mu};
    g_cmds[cb].pipe = p;
}

template <typename DrawFn>
static void CountedDraw(VkCommandBuffer cb, bool fullscreen_triangle, DrawFn&& draw) {
    VkPipeline pipe, cr = VK_NULL_HANDLE, cd = VK_NULL_HANDLE;
    VkQueryPool pool;
    uint32_t qr = ~0u, qd = ~0u;
    {
        std::lock_guard lk{g_mu};
        CmdState& st = g_cmds[cb];
        st.work.draws++;
        if (g_passlog) g_passlogs[cb].draws++;
        pipe = st.pipe;
        pool = st.pool;
        auto it = g_pipes.find(pipe);
        if (g_count_fragments && st.in_pass && it != g_pipes.end() && it->second.count_raster &&
            st.used + 2 <= kQueries) {
            cr = it->second.count_raster;
            cd = it->second.count_depth;
            qr = st.used++;
            if (cd) qd = st.used++;
            st.draws.push_back(DrawRec{qr, qd, pipe,
                                       fullscreen_triangle ? st.pass_color_bpp : 0u});
        } else if (st.in_pass) {
            st.work.draws_uncounted++;
        }
    }
    if (cr) {
        real_vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, cr);
        real_vkCmdBeginQuery(cb, pool, qr, VK_QUERY_CONTROL_PRECISE_BIT);
        draw();
        real_vkCmdEndQuery(cb, pool, qr);
        if (cd) {
            real_vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, cd);
            real_vkCmdBeginQuery(cb, pool, qd, VK_QUERY_CONTROL_PRECISE_BIT);
            draw();
            real_vkCmdEndQuery(cb, pool, qd);
        }
        real_vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, pipe);
    }
    draw();
}

static VKAPI_ATTR void VKAPI_CALL w_vkCmdDraw(VkCommandBuffer cb, uint32_t vc, uint32_t ic,
                                               uint32_t fv, uint32_t fi) {
    CountedDraw(cb, vc == 3 && ic == 1, [&] { real_vkCmdDraw(cb, vc, ic, fv, fi); });
}

static VKAPI_ATTR void VKAPI_CALL w_vkCmdDrawIndexed(VkCommandBuffer cb, uint32_t idx, uint32_t ic,
                                                      uint32_t fi, int32_t vo, uint32_t fin) {
    CountedDraw(cb, false, [&] { real_vkCmdDrawIndexed(cb, idx, ic, fi, vo, fin); });
}

static VKAPI_ATTR void VKAPI_CALL w_vkCmdDispatch(VkCommandBuffer cb, uint32_t x, uint32_t y,
                                                   uint32_t z) {
    real_vkCmdDispatch(cb, x, y, z);
    std::lock_guard lk{g_mu};
    auto& w = g_cmds[cb].work;
    w.dispatches++;
    w.dispatch_groups += uint64_t(x) * y * z;
}

static VKAPI_ATTR void VKAPI_CALL w_vkCmdPipelineBarrier(
    VkCommandBuffer cb, VkPipelineStageFlags s, VkPipelineStageFlags dst, VkDependencyFlags df,
    uint32_t mc, const VkMemoryBarrier* mb, uint32_t bc, const VkBufferMemoryBarrier* bb,
    uint32_t ic, const VkImageMemoryBarrier* ib) {
    real_vkCmdPipelineBarrier(cb, s, dst, df, mc, mb, bc, bb, ic, ib);
    std::lock_guard lk{g_mu};
    auto& w = g_cmds[cb].work;
    w.barriers++;
    w.image_barriers += ic;
}

static VKAPI_ATTR void VKAPI_CALL w_vkCmdBlitImage(VkCommandBuffer cb, VkImage src, VkImageLayout sl,
                                                    VkImage dst, VkImageLayout dl, uint32_t n,
                                                    const VkImageBlit* r, VkFilter f) {
    real_vkCmdBlitImage(cb, src, sl, dst, dl, n, r, f);
    std::lock_guard lk{g_mu};
    auto& w = g_cmds[cb].work;
    w.blits++;
    auto dit = g_images.find(dst);
    for (uint32_t i = 0; i < n; i++) {
        const auto& b = r[i];
        VkExtent3D se{uint32_t(std::abs(b.srcOffsets[1].x - b.srcOffsets[0].x)),
                      uint32_t(std::abs(b.srcOffsets[1].y - b.srcOffsets[0].y)), 1};
        w.blit_bytes += RegionBytes(src, b.srcSubresource, se); // sampled source
        // MoltenVK renders a scaling/flipping blit with a load+store pass of the whole level.
        if (dit != g_images.end())
            w.blit_bytes += 2 * ImageLevelBytes(dit->second, b.dstSubresource.mipLevel,
                                                b.dstSubresource.aspectMask);
    }
}

static VKAPI_ATTR void VKAPI_CALL w_vkCmdCopyImage(VkCommandBuffer cb, VkImage src, VkImageLayout sl,
                                                    VkImage dst, VkImageLayout dl, uint32_t n,
                                                    const VkImageCopy* r) {
    real_vkCmdCopyImage(cb, src, sl, dst, dl, n, r);
    std::lock_guard lk{g_mu};
    auto& w = g_cmds[cb].work;
    w.copies++;
    for (uint32_t i = 0; i < n; i++) {
        w.copy_bytes += RegionBytes(src, r[i].srcSubresource, r[i].extent);
        w.copy_bytes += RegionBytes(dst, r[i].dstSubresource, r[i].extent);
    }
}

static VKAPI_ATTR void VKAPI_CALL w_vkCmdCopyBufferToImage(VkCommandBuffer cb, VkBuffer src,
                                                            VkImage dst, VkImageLayout dl,
                                                            uint32_t n, const VkBufferImageCopy* r) {
    real_vkCmdCopyBufferToImage(cb, src, dst, dl, n, r);
    std::lock_guard lk{g_mu};
    auto& w = g_cmds[cb].work;
    w.uploads++;
    for (uint32_t i = 0; i < n; i++) w.upload_bytes += 2 * RegionBytes(dst, r[i].imageSubresource, r[i].imageExtent);
}

static VKAPI_ATTR void VKAPI_CALL w_vkCmdCopyImageToBuffer(VkCommandBuffer cb, VkImage src,
                                                            VkImageLayout sl, VkBuffer dst,
                                                            uint32_t n, const VkBufferImageCopy* r) {
    real_vkCmdCopyImageToBuffer(cb, src, sl, dst, n, r);
    std::lock_guard lk{g_mu};
    auto& w = g_cmds[cb].work;
    w.downloads++;
    for (uint32_t i = 0; i < n; i++) w.download_bytes += 2 * RegionBytes(src, r[i].imageSubresource, r[i].imageExtent);
}

static VKAPI_ATTR void VKAPI_CALL w_vkCmdCopyBuffer(VkCommandBuffer cb, VkBuffer s, VkBuffer d,
                                                     uint32_t n, const VkBufferCopy* r) {
    real_vkCmdCopyBuffer(cb, s, d, n, r);
    std::lock_guard lk{g_mu};
    auto& w = g_cmds[cb].work;
    for (uint32_t i = 0; i < n; i++) w.buffer_copy_bytes += 2 * r[i].size;
}

static VKAPI_ATTR void VKAPI_CALL w_vkCmdClearColorImage(VkCommandBuffer cb, VkImage img,
                                                          VkImageLayout l, const VkClearColorValue* c,
                                                          uint32_t n, const VkImageSubresourceRange* r) {
    real_vkCmdClearColorImage(cb, img, l, c, n, r);
    std::lock_guard lk{g_mu};
    auto& w = g_cmds[cb].work;
    w.clears++;
    auto it = g_images.find(img);
    if (it != g_images.end())
        for (uint32_t i = 0; i < n; i++) w.clear_bytes += ImageLevelBytes(it->second, r[i].baseMipLevel, r[i].aspectMask);
}

static VKAPI_ATTR void VKAPI_CALL w_vkCmdClearDepthStencilImage(
    VkCommandBuffer cb, VkImage img, VkImageLayout l, const VkClearDepthStencilValue* c, uint32_t n,
    const VkImageSubresourceRange* r) {
    real_vkCmdClearDepthStencilImage(cb, img, l, c, n, r);
    std::lock_guard lk{g_mu};
    auto& w = g_cmds[cb].work;
    w.clears++;
    auto it = g_images.find(img);
    if (it != g_images.end())
        for (uint32_t i = 0; i < n; i++) w.clear_bytes += ImageLevelBytes(it->second, r[i].baseMipLevel, r[i].aspectMask);
}

static VKAPI_ATTR void VKAPI_CALL w_vkCmdClearAttachments(VkCommandBuffer cb, uint32_t ac,
                                                           const VkClearAttachment* at, uint32_t rc,
                                                           const VkClearRect* rects) {
    real_vkCmdClearAttachments(cb, ac, at, rc, rects);
    std::lock_guard lk{g_mu};
    g_cmds[cb].work.clears++;
}

static void AddWork(Work& dst, const Work& s) {
    const uint64_t* a = reinterpret_cast<const uint64_t*>(&s);
    uint64_t* b = reinterpret_cast<uint64_t*>(&dst);
    for (size_t i = 0; i < sizeof(Work) / 8; i++) b[i] += a[i];
}

static VKAPI_ATTR VkResult VKAPI_CALL w_vkQueueSubmit(VkQueue q, uint32_t n, const VkSubmitInfo* si,
                                                       VkFence f) {
    VkResult r = real_vkQueueSubmit(q, n, si, f);
    if (r != VK_SUCCESS) return r;
    // Read the queries of these command buffers right away (harness only: serialises the GPU).
    if (g_count_fragments) real_vkQueueWaitIdle(q);
    std::lock_guard lk{g_mu};
    g_work_frame.submits++;
    for (uint32_t s = 0; s < n; s++) {
        for (uint32_t c = 0; c < si[s].commandBufferCount; c++) {
            auto it = g_cmds.find(si[s].pCommandBuffers[c]);
            if (it == g_cmds.end()) continue;
            CmdState& st = it->second;
            std::vector<uint64_t> res;
            if (g_count_fragments && st.used) {
                res.resize(st.used);
                real_vkGetQueryPoolResults(g_device, st.pool, 0, st.used, res.size() * 8,
                                           res.data(), 8, VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WAIT_BIT);
            }
            for (const DrawRec& d : st.draws) {
                const auto pit = g_pipes.find(d.pipe);
                if (pit == g_pipes.end()) continue;
                const PipelineInfo& p = pit->second;
                const uint64_t R = res[d.q_raster];
                const uint64_t Z = d.q_depth != ~0u ? res[d.q_depth] : R;
                st.work.raster_samples += R;
                st.work.ztest_samples += Z;
                const bool late = p.fs.depth_replacing; // no early test, no HSR
                const uint64_t runs = late ? R : Z;
                st.work.shaded += runs;
                st.work.shaded_ideal += Z;
                st.work.fs_instr_executed += runs * p.fs.executed;
                st.work.fs_module_instr_executed += runs * p.fs.instructions;
                st.work.fs_samples_executed += runs * (p.fs.samples + p.fs.fetches);
                if (late) st.work.draws_depth_replacing++;
                if (p.fs.kills) st.work.draws_kill++;
                if (p.blend) st.work.draws_blend++;
                if (p.stencil_test) st.work.draws_stencil++;
                if (g_drawlog >= 0 && long(g_frame.load()) >= g_drawlog &&
                    long(g_frame.load()) <= g_drawlog_end)
                    fprintf(stderr, "draw frame=%u pipe=%p R=%" PRIu64 " Z=%" PRIu64 " late=%d instr=%u\n",
                            g_frame.load(), (void*)d.pipe, R, Z, int(late), unsigned(p.fs.executed));
                if (d.blit_bpp) {
                    // The copy reads one source texel per written pixel (same-size copies).
                    st.work.pass_blit_draws++;
                    st.work.pass_blit_read_bytes += R * d.blit_bpp;
                }
            }
            AddWork(g_work_frame, st.work);
            st.work = Work{};
            st.draws.clear();
        }
    }
    return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL w_vkWaitForFences(VkDevice d, uint32_t n, const VkFence* f,
                                                         VkBool32 all, uint64_t to) {
    {
        std::lock_guard lk{g_mu};
        g_work_frame.fence_waits++;
    }
    return real_vkWaitForFences(d, n, f, all, to);
}

#define WRAP(name)                                                                              \
    if (!strcmp(pName, #name)) {                                                                \
        if (!real_##name) real_##name = (PFN_##name)real;                                       \
        return real ? (PFN_vkVoidFunction)w_##name : nullptr;                                   \
    }

static PFN_vkVoidFunction Intercept(const char* pName, PFN_vkVoidFunction real) {
    WRAP(vkCreateDevice);
    WRAP(vkEnumerateDeviceExtensionProperties);
    WRAP(vkGetPhysicalDeviceFormatProperties);
    WRAP(vkCmdSetScissor);
    WRAP(vkCreateImage);
    WRAP(vkDestroyImage);
    WRAP(vkAllocateMemory);
    WRAP(vkFreeMemory);
    WRAP(vkBindImageMemory);
    WRAP(vkCreateImageView);
    WRAP(vkCreateFramebuffer);
    WRAP(vkCreateRenderPass);
    WRAP(vkCreateShaderModule);
    WRAP(vkCreateGraphicsPipelines);
    WRAP(vkCreateComputePipelines);
    WRAP(vkCreateDescriptorPool);
    WRAP(vkUpdateDescriptorSets);
    WRAP(vkAllocateDescriptorSets);
    WRAP(vkCmdBindDescriptorSets);
    WRAP(vkBeginCommandBuffer);
    WRAP(vkCmdBeginRenderPass);
    WRAP(vkCmdEndRenderPass);
    WRAP(vkCmdBindPipeline);
    WRAP(vkCmdDraw);
    WRAP(vkCmdDrawIndexed);
    WRAP(vkCmdDispatch);
    WRAP(vkCmdPipelineBarrier);
    WRAP(vkCmdBlitImage);
    WRAP(vkCmdCopyImage);
    WRAP(vkCmdCopyBufferToImage);
    WRAP(vkCmdCopyImageToBuffer);
    WRAP(vkCmdCopyBuffer);
    WRAP(vkCmdClearColorImage);
    WRAP(vkCmdClearDepthStencilImage);
    WRAP(vkCmdClearAttachments);
    WRAP(vkQueueSubmit);
    WRAP(vkWaitForFences);
    return real;
}

static VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL w_gdpa(VkDevice d, const char* pName);
static bool g_trace = getenv("RBH_TRACE") != nullptr;
static VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL w_gipa(VkInstance inst, const char* pName) {
    if (g_trace) fprintf(stderr, "gipa %p %s\n", (void*)inst, pName);
    if (!strcmp(pName, "vkGetInstanceProcAddr")) return (PFN_vkVoidFunction)w_gipa;
    if (!strcmp(pName, "vkGetDeviceProcAddr")) {
        if (!real_gdpa) real_gdpa = (PFN_vkGetDeviceProcAddr)real_gipa(inst, pName);
        return (PFN_vkVoidFunction)w_gdpa;
    }
    return Intercept(pName, real_gipa(inst, pName));
}
static VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL w_gdpa(VkDevice d, const char* pName) {
    if (!strcmp(pName, "vkGetDeviceProcAddr")) return (PFN_vkVoidFunction)w_gdpa;
    return Intercept(pName, real_gdpa(d, pName));
}

// ---------------------------------------------------------------------------------------------
// Frontend Vulkan context
static VkInstance g_inst;
static VkPhysicalDevice g_gpu;
static VkQueue g_queue;
static uint32_t g_qfam;
static std::mutex g_queue_mu;
static retro_hw_render_interface_vulkan g_intf;
static const retro_hw_render_context_negotiation_interface_vulkan* g_neg;
static retro_hw_render_callback g_hw;
static retro_vulkan_image g_last_image;
static bool g_have_image;
static uint32_t g_sync_index;

static void intf_set_image(void*, const retro_vulkan_image* img, uint32_t, const VkSemaphore*, uint32_t) {
    g_last_image = *img;
    g_have_image = true;
    std::lock_guard lk{g_mu};
    g_frame_images.insert(img->create_info.image);
}
static uint32_t intf_get_sync_index(void*) { return g_sync_index; }
static uint32_t intf_get_sync_index_mask(void*) { return 0x3; }
static void intf_set_command_buffers(void*, uint32_t, const VkCommandBuffer*) {}
static void intf_wait_sync_index(void*) {}
static void intf_lock_queue(void*) { g_queue_mu.lock(); }
static void intf_unlock_queue(void*) { g_queue_mu.unlock(); }
static void intf_set_signal_semaphore(void*, VkSemaphore) {}

static bool CreateVulkan() {
    void* lib = dlopen("libvulkan.so.1", RTLD_NOW | RTLD_LOCAL);
    if (!lib) return false;
    real_gipa = (PFN_vkGetInstanceProcAddr)dlsym(lib, "vkGetInstanceProcAddr");
    auto vkCreateInstance = (PFN_vkCreateInstance)real_gipa(nullptr, "vkCreateInstance");
    VkApplicationInfo app{VK_STRUCTURE_TYPE_APPLICATION_INFO};
    app.apiVersion = VK_API_VERSION_1_1;
    if (g_neg && g_neg->get_application_info) app = *g_neg->get_application_info();
    VkInstanceCreateInfo ci{VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO};
    ci.pApplicationInfo = &app;
    if (vkCreateInstance(&ci, nullptr, &g_inst) != VK_SUCCESS) return false;
    auto vkEnumeratePhysicalDevices =
        (PFN_vkEnumeratePhysicalDevices)real_gipa(g_inst, "vkEnumeratePhysicalDevices");
    uint32_t n = 0;
    vkEnumeratePhysicalDevices(g_inst, &n, nullptr);
    std::vector<VkPhysicalDevice> gpus(n);
    vkEnumeratePhysicalDevices(g_inst, &n, gpus.data());
    if (gpus.empty()) return false;
    g_gpu = gpus[0];
    retro_vulkan_context ctx{};
    if (!g_neg || !g_neg->create_device ||
        !g_neg->create_device(&ctx, g_inst, g_gpu, VK_NULL_HANDLE, w_gipa, nullptr, 0, nullptr, 0,
                              nullptr)) {
        fprintf(stderr, "core create_device failed\n");
        sleep(1);
        return false;
    }
    g_device = ctx.device;
    g_queue = ctx.queue;
    g_qfam = ctx.queue_family_index;
    real_gdpa = (PFN_vkGetDeviceProcAddr)real_gipa(g_inst, "vkGetDeviceProcAddr");
    // Make sure the real entry points used internally are resolved.
#define RESOLVE(name) if (!real_##name) real_##name = (PFN_##name)real_gdpa(g_device, #name)
    RESOLVE(vkCreateQueryPool); RESOLVE(vkCmdResetQueryPool); RESOLVE(vkCmdBeginQuery);
    RESOLVE(vkCmdEndQuery); RESOLVE(vkGetQueryPoolResults); RESOLVE(vkQueueWaitIdle);
    RESOLVE(vkCreateShaderModule); RESOLVE(vkCreateGraphicsPipelines); RESOLVE(vkCmdBindPipeline);
    g_intf = retro_hw_render_interface_vulkan{};
    g_intf.interface_type = RETRO_HW_RENDER_INTERFACE_VULKAN;
    g_intf.interface_version = RETRO_HW_RENDER_INTERFACE_VULKAN_VERSION;
    g_intf.handle = &g_intf;
    g_intf.instance = g_inst;
    g_intf.gpu = g_gpu;
    g_intf.device = g_device;
    g_intf.get_device_proc_addr = w_gdpa;
    g_intf.get_instance_proc_addr = w_gipa;
    g_intf.queue = g_queue;
    g_intf.queue_index = g_qfam;
    g_intf.set_image = intf_set_image;
    g_intf.get_sync_index = intf_get_sync_index;
    g_intf.get_sync_index_mask = intf_get_sync_index_mask;
    g_intf.set_command_buffers = intf_set_command_buffers;
    g_intf.wait_sync_index = intf_wait_sync_index;
    g_intf.lock_queue = intf_lock_queue;
    g_intf.unlock_queue = intf_unlock_queue;
    g_intf.set_signal_semaphore = intf_set_signal_semaphore;
    return true;
}

// Copies the image the core handed over into host memory.
static bool ReadBack(std::vector<uint8_t>& out, uint32_t& w, uint32_t& h) {
    if (!g_have_image) return false;
    VkImage image = g_last_image.create_info.image;
    ImageInfo info;
    {
        std::lock_guard lk{g_mu};
        auto it = g_images.find(image);
        if (it == g_images.end()) return false;
        info = it->second;
    }
    w = info.w;
    h = info.h;
    // The picture the core reports (video_refresh), from the image's origin, as a frontend shows it.
    if (g_video_w && g_video_h && g_video_w <= w && g_video_h <= h) {
        w = g_video_w;
        h = g_video_h;
    }
    uint32_t cbytes = 4, dbytes_, sbytes_;
    FormatBytes(info.format, cbytes, dbytes_, sbytes_);
    if (!cbytes) cbytes = 4;
    const VkDeviceSize size = VkDeviceSize(w) * h * cbytes;
    auto gdpa = real_gdpa;
    auto vkCreateBuffer = (PFN_vkCreateBuffer)gdpa(g_device, "vkCreateBuffer");
    auto vkGetBufferMemoryRequirements = (PFN_vkGetBufferMemoryRequirements)gdpa(g_device, "vkGetBufferMemoryRequirements");
    auto vkAllocateMemory = (PFN_vkAllocateMemory)gdpa(g_device, "vkAllocateMemory");
    auto vkBindBufferMemory = (PFN_vkBindBufferMemory)gdpa(g_device, "vkBindBufferMemory");
    auto vkMapMemory = (PFN_vkMapMemory)gdpa(g_device, "vkMapMemory");
    auto vkCreateCommandPool = (PFN_vkCreateCommandPool)gdpa(g_device, "vkCreateCommandPool");
    auto vkAllocateCommandBuffers = (PFN_vkAllocateCommandBuffers)gdpa(g_device, "vkAllocateCommandBuffers");
    auto vkBeginCommandBuffer = (PFN_vkBeginCommandBuffer)gdpa(g_device, "vkBeginCommandBuffer");
    auto vkEndCommandBuffer = (PFN_vkEndCommandBuffer)gdpa(g_device, "vkEndCommandBuffer");
    auto vkCmdPipelineBarrier = (PFN_vkCmdPipelineBarrier)gdpa(g_device, "vkCmdPipelineBarrier");
    auto vkCmdCopyImageToBuffer = (PFN_vkCmdCopyImageToBuffer)gdpa(g_device, "vkCmdCopyImageToBuffer");
    auto vkQueueWaitIdle = (PFN_vkQueueWaitIdle)gdpa(g_device, "vkQueueWaitIdle");
    auto vkGetPhysicalDeviceMemoryProperties = (PFN_vkGetPhysicalDeviceMemoryProperties)real_gipa(g_inst, "vkGetPhysicalDeviceMemoryProperties");
    static VkBuffer buf;
    static VkDeviceMemory mem;
    static VkDeviceSize cap;
    static void* mapped;
    static VkCommandPool pool;
    static VkCommandBuffer cmd;
    if (cap < size) {
        VkBufferCreateInfo bi{VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO};
        bi.size = size;
        bi.usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        vkCreateBuffer(g_device, &bi, nullptr, &buf);
        VkMemoryRequirements req;
        vkGetBufferMemoryRequirements(g_device, buf, &req);
        VkPhysicalDeviceMemoryProperties mp;
        vkGetPhysicalDeviceMemoryProperties(g_gpu, &mp);
        uint32_t type = 0;
        for (uint32_t i = 0; i < mp.memoryTypeCount; i++)
            if ((req.memoryTypeBits & (1u << i)) &&
                (mp.memoryTypes[i].propertyFlags & (VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT)) ==
                    (VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT)) {
                type = i;
                break;
            }
        VkMemoryAllocateInfo ai{VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO};
        ai.allocationSize = req.size;
        ai.memoryTypeIndex = type;
        vkAllocateMemory(g_device, &ai, nullptr, &mem);
        vkBindBufferMemory(g_device, buf, mem, 0);
        vkMapMemory(g_device, mem, 0, VK_WHOLE_SIZE, 0, &mapped);
        cap = size;
    }
    if (!pool) {
        VkCommandPoolCreateInfo pi{VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO};
        pi.flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT;
        pi.queueFamilyIndex = g_qfam;
        vkCreateCommandPool(g_device, &pi, nullptr, &pool);
        VkCommandBufferAllocateInfo ai{VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO};
        ai.commandPool = pool;
        ai.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
        ai.commandBufferCount = 1;
        vkAllocateCommandBuffers(g_device, &ai, &cmd);
    }
    VkCommandBufferBeginInfo bi{VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO};
    bi.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
    vkBeginCommandBuffer(cmd, &bi);
    VkImageMemoryBarrier b{VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER};
    b.srcAccessMask = VK_ACCESS_MEMORY_WRITE_BIT;
    b.dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
    b.oldLayout = g_last_image.image_layout;
    b.newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
    b.srcQueueFamilyIndex = b.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
    b.image = image;
    b.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
    vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0,
                         0, nullptr, 0, nullptr, 1, &b);
    VkBufferImageCopy region{};
    region.imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
    region.imageExtent = {w, h, 1};
    vkCmdCopyImageToBuffer(cmd, image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, buf, 1, &region);
    b.srcAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
    b.dstAccessMask = VK_ACCESS_SHADER_READ_BIT;
    b.oldLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
    b.newLayout = g_last_image.image_layout;
    vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, 0,
                         0, nullptr, 0, nullptr, 1, &b);
    vkEndCommandBuffer(cmd);
    VkSubmitInfo si{VK_STRUCTURE_TYPE_SUBMIT_INFO};
    si.commandBufferCount = 1;
    si.pCommandBuffers = &cmd;
    {
        std::lock_guard lk{g_queue_mu};
        real_vkQueueSubmit(g_queue, 1, &si, VK_NULL_HANDLE); // not counted
        vkQueueWaitIdle(g_queue);
    }
    out.assign((uint8_t*)mapped, (uint8_t*)mapped + size);
    return true;
}

// ---------------------------------------------------------------------------------------------
// Libretro callbacks
static void core_log(enum retro_log_level, const char* fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    if (g_corelog) {
        vfprintf(g_corelog, fmt, ap);
        fflush(g_corelog);
    }
    va_end(ap);
}

static bool env_cb(unsigned cmd, void* data) {
    switch (cmd) {
    case RETRO_ENVIRONMENT_GET_LOG_INTERFACE:
        ((retro_log_callback*)data)->log = core_log;
        return true;
    case RETRO_ENVIRONMENT_GET_SYSTEM_DIRECTORY:
        *(const char**)data = g_sysdir.c_str();
        return true;
    case RETRO_ENVIRONMENT_GET_SAVE_DIRECTORY:
        *(const char**)data = g_savedir.c_str();
        return true;
    case RETRO_ENVIRONMENT_GET_VARIABLE: {
        auto* v = (retro_variable*)data;
        auto it = g_vars.find(v->key);
        if (it == g_vars.end()) {
            it = g_defaults.find(v->key);
            if (it == g_defaults.end()) {
                if (getenv("RBH_VARLOG")) fprintf(stderr, "variable %s: unknown\n", v->key);
                return false;
            }
        }
        v->value = it->second.c_str();
        return true;
    }
    case RETRO_ENVIRONMENT_SET_VARIABLES: {
        for (auto* v = (const retro_variable*)data; v && v->key; v++) {
            const char* semi = v->value ? strstr(v->value, "; ") : nullptr;
            if (!semi) continue;
            std::string first = semi + 2;
            const size_t bar = first.find('|');
            if (bar != std::string::npos) first.resize(bar);
            g_defaults.emplace(v->key, first);
        }
        return true;
    }
    case RETRO_ENVIRONMENT_SET_CORE_OPTIONS: {
        for (auto* d = (const retro_core_option_definition*)data; d && d->key; d++) {
            const char* def = d->default_value ? d->default_value : d->values[0].value;
            if (def) g_defaults.emplace(d->key, def);
        }
        return true;
    }
    case RETRO_ENVIRONMENT_SET_CORE_OPTIONS_V2: {
        const auto* o = (const retro_core_options_v2*)data;
        for (auto* d = o ? o->definitions : nullptr; d && d->key; d++) {
            const char* def = d->default_value ? d->default_value : d->values[0].value;
            if (def) g_defaults.emplace(d->key, def);
        }
        return true;
    }
    case RETRO_ENVIRONMENT_GET_VARIABLE_UPDATE:
        *(bool*)data = g_vars_updated;
        g_vars_updated = false;
        return true;
    case RETRO_ENVIRONMENT_SET_PIXEL_FORMAT:
        return true;
    case RETRO_ENVIRONMENT_SET_HW_RENDER:
        g_hw = *(retro_hw_render_callback*)data;
        return g_hw.context_type == RETRO_HW_CONTEXT_VULKAN;
    case RETRO_ENVIRONMENT_SET_HW_RENDER_CONTEXT_NEGOTIATION_INTERFACE:
        g_neg = (const retro_hw_render_context_negotiation_interface_vulkan*)data;
        return true;
    case RETRO_ENVIRONMENT_GET_HW_RENDER_INTERFACE:
        *(const retro_hw_render_interface_vulkan**)data = &g_intf;
        return true;
    case RETRO_ENVIRONMENT_GET_PREFERRED_HW_RENDER:
        *(unsigned*)data = RETRO_HW_CONTEXT_VULKAN;
        return true;
    case RETRO_ENVIRONMENT_GET_CORE_OPTIONS_VERSION:
        *(unsigned*)data = 0;
        return true;
    case RETRO_ENVIRONMENT_GET_JIT_CAPABLE:
        *(bool*)data = true;
        return true;
    case RETRO_ENVIRONMENT_SET_INPUT_DESCRIPTORS:
    case RETRO_ENVIRONMENT_SET_CONTROLLER_INFO:
    case RETRO_ENVIRONMENT_SET_MEMORY_MAPS:
    case RETRO_ENVIRONMENT_SET_GEOMETRY:
    case RETRO_ENVIRONMENT_SET_SERIALIZATION_QUIRKS:
    case RETRO_ENVIRONMENT_SET_MESSAGE:
    case RETRO_ENVIRONMENT_SET_SUPPORT_ACHIEVEMENTS:
        return true;
    default:
        return false;
    }
}

static XXH3_state_t* g_audio;
static void audio_sample(int16_t l, int16_t r) {
    int16_t s[2] = {l, r};
    XXH3_128bits_update(g_audio, s, sizeof(s));
}
static size_t audio_batch(const int16_t* d, size_t frames) {
    XXH3_128bits_update(g_audio, d, frames * 4);
    return frames;
}
static void input_poll() {}
static int16_t input_state(unsigned, unsigned, unsigned, unsigned) { return 0; }
static bool g_video_hw;
static void video_cb(const void* data, unsigned w, unsigned h, size_t) {
    g_video_w = w;
    g_video_h = h;
    g_video_hw = data == RETRO_HW_FRAME_BUFFER_VALID;
}

// ---------------------------------------------------------------------------------------------
static void WriteWorkJson(const char* path, const Work& w, uint32_t frames) {
    FILE* f = fopen(path, "w");
    if (!f) return;
    const double n = frames ? frames : 1;
#define F(field) fprintf(f, "  \"%s\": %.3f,\n", #field, double(w.field) / n)
    fprintf(f, "{\n  \"frames\": %u,\n", frames);
    F(passes); F(pass_pixels); F(att_load_bytes); F(att_store_bytes); F(depth_load_bytes);
    F(depth_store_bytes); F(stencil_bytes); F(blits); F(blit_bytes); F(copies); F(copy_bytes);
    F(uploads); F(upload_bytes); F(downloads); F(download_bytes); F(clears); F(clear_bytes);
    F(buffer_copy_bytes); F(barriers); F(image_barriers); F(submits); F(fence_waits); F(draws);
    F(dispatches); F(dispatch_groups); F(images_created); F(image_bytes_created); F(allocations);
    F(alloc_bytes); F(pipelines); F(shader_modules); F(descriptor_pools); F(raster_samples);
    F(ztest_samples); F(shaded); F(shaded_ideal); F(draws_depth_replacing); F(draws_kill);
    F(draws_blend); F(draws_uncounted); F(fs_instr_executed); F(fs_samples_executed);
    F(draws_stencil); F(comp_passes); F(comp_bytes); F(pass_blit_draws); F(pass_blit_read_bytes);
    F(desc_writes); F(desc_sets_allocated); F(desc_binds); F(fs_module_instr_executed);
    F(desc_binds_same); F(handoff_direct); F(handoff_copied); F(handoff_bytes);
    F(handoff_convert_bytes);
    fprintf(f, "  \"mem_peak_bytes\": %llu,\n  \"mem_end_bytes\": %llu,\n  \"mem_window_peak_bytes\": %llu,\n",
            (unsigned long long)g_mem_peak, (unsigned long long)g_mem_live, (unsigned long long)g_mem_window_peak);
    // Steady state of the copy path's host memory: released once frames are lent directly for
    // --trim-frames frames when the host trims (--host-trim 1). A run ends far sooner than
    // --trim-frames: frames still lent directly at its end (the last 4) are taken to stay so.
    const bool steady_direct = g_direct_run >= 4;
    const uint64_t host_steady = (g_host_trim && steady_direct) ? 0 : g_host_mem_live;
    fprintf(f, "  \"host_copy_mem_peak_bytes\": %llu,\n  \"host_copy_mem_end_bytes\": %llu,\n",
            (unsigned long long)g_host_mem_peak, (unsigned long long)host_steady);
    fprintf(f, "  \"end\": 0\n}\n");
    fclose(f);
}

static void WritePpm(const char* path, const std::vector<uint8_t>& rgb, uint32_t w, uint32_t h) {
    FILE* f = fopen(path, "wb");
    if (!f) return;
    fprintf(f, "P6\n%u %u\n255\n", w, h);
    fwrite(rgb.data(), 1, size_t(w) * h * 3, f);
    fclose(f);
}

// RGB888 of the picture (alpha and padding ignored), whatever the handed-over format.
static void DecodeRgb(const std::vector<uint8_t>& px, uint32_t w, uint32_t h, VkFormat fmt,
                      std::vector<uint8_t>& rgb) {
    rgb.resize(size_t(w) * h * 3);
    auto c5 = [](uint32_t c) { return uint8_t((c * 255 + 15) / 31); };
    for (size_t i = 0; i < size_t(w) * h; i++) {
        uint8_t* o = &rgb[i * 3];
        if (fmt == VK_FORMAT_A1R5G5B5_UNORM_PACK16) {
            const uint32_t v = px[i * 2] | (px[i * 2 + 1] << 8);
            o[0] = c5((v >> 10) & 31); o[1] = c5((v >> 5) & 31); o[2] = c5(v & 31);
        } else if (fmt == VK_FORMAT_R5G5B5A1_UNORM_PACK16) {
            const uint32_t v = px[i * 2] | (px[i * 2 + 1] << 8);
            o[0] = c5((v >> 11) & 31); o[1] = c5((v >> 6) & 31); o[2] = c5((v >> 1) & 31);
        } else if (fmt == VK_FORMAT_B8G8R8A8_UNORM || fmt == VK_FORMAT_B8G8R8A8_SRGB) {
            o[0] = px[i * 4 + 2]; o[1] = px[i * 4 + 1]; o[2] = px[i * 4];
        } else {
            o[0] = px[i * 4]; o[1] = px[i * 4 + 1]; o[2] = px[i * 4 + 2];
        }
    }
}

// RewindBox hand-off model (packages/libretro_internal_bridge/ios/Classes/LibretroVulkanRenderer.m,
// endHandOffFrameWithWidth:, captureDirectInSlot:, recordCopyInSlot:; LibretroMetalPresenter.m,
// presentBuffer:). Parameters come from the host source (host_model.py).
static std::set<int> g_direct_formats = {VK_FORMAT_R8G8B8A8_UNORM, VK_FORMAT_R8G8B8A8_SRGB,
                                         VK_FORMAT_B8G8R8A8_UNORM, VK_FORMAT_B8G8R8A8_SRGB,
                                         VK_FORMAT_A2B10G10R10_UNORM_PACK32,
                                         VK_FORMAT_A2R10G10B10_UNORM_PACK32};
// Formats recordCopyInSlot: copies as raw bytes (HandOffPixelFormat); any other is converted first.
static std::set<int> g_copy_formats = g_direct_formats;
// Formats copied as 2 bytes per pixel (--copy-2byte); every other raw copy is 4 bytes per pixel.
static std::set<int> g_copy_2byte;
static unsigned g_direct_streak_needed = 8, g_trim_frames = 120;
static VkImage g_slot_image[2];
static unsigned g_direct_streak;
static uint64_t g_host_slot_buf, g_host_convert, g_host_upload; // grown sizes (bytes, per item)
static void HandOffModel(uint32_t frame, bool valid, uint32_t fw, uint32_t fh) {
    const uint32_t index = frame & 1, other = index ^ 1;
    VkImage image = g_have_image ? g_last_image.create_info.image : VK_NULL_HANDLE;
    const bool per_sync = image != VK_NULL_HANDLE && image == g_slot_image[index] && image != g_slot_image[other];
    g_slot_image[index] = image;
    const VkFormat fmt = g_have_image ? g_last_image.create_info.format : VK_FORMAT_UNDEFINED;
    bool direct = false;
    if (!valid || !per_sync || fw == 0 || fh == 0) g_direct_streak = 0;
    else if (g_direct_streak < g_direct_streak_needed) g_direct_streak++;
    else direct = g_direct_formats.count(fmt) != 0;
    std::lock_guard lk{g_mu};
    if (direct) {
        g_work_frame.handoff_direct++;
        if (g_direct_run < UINT32_MAX) g_direct_run++;
        if (g_host_trim && g_direct_run >= g_trim_frames) g_host_slot_buf = g_host_convert = g_host_upload = 0;
    } else if (valid && image != VK_NULL_HANDLE && fw && fh) {
        g_direct_run = 0;
        uint32_t sb = 4, d_, s_;
        FormatBytes(fmt, sb, d_, s_);
        const uint64_t px = uint64_t(fw) * fh;
        const bool convert = g_copy_formats.count(fmt) == 0;
        uint64_t bytes = 0;
        if (convert) {
            // vkCmdBlitImage into the slot's B8G8R8A8 image: read the source, write 4 bytes.
            bytes += px * (sb + 4);
            g_work_frame.handoff_convert_bytes += px * (sb + 4);
            g_host_convert = std::max<uint64_t>(g_host_convert, px * 4);
        }
        const uint64_t cb = (!convert && g_copy_2byte.count(fmt)) ? 2 : 4; // bytes per copied pixel
        bytes += px * cb * 2; // vkCmdCopyImageToBuffer into the slot's buffer
        bytes += px * cb * 2; // Metal blit of the buffer into the presenter's upload texture
        g_host_slot_buf = std::max<uint64_t>(g_host_slot_buf, px * cb);
        g_host_upload = std::max<uint64_t>(g_host_upload, px * cb);
        g_work_frame.handoff_copied++;
        g_work_frame.handoff_bytes += bytes;
    }
    g_host_mem_live = 2 * g_host_slot_buf + 2 * g_host_convert + 3 * g_host_upload;
    g_host_mem_peak = std::max(g_host_mem_peak, g_host_mem_live);
}

int main(int argc, char** argv) {
    if (argc < 3) {
        fprintf(stderr,
                "usage: %s core.so content [--frames N] [--warmup W] [--out DIR] [--dump a,b,c]\n"
                "          [--no-fragments] [--opt key=value]...\n", argv[0]);
        return 2;
    }
    const char* core_path = argv[1];
    const char* content = argv[2];
    uint32_t frames = 120, warmup = 60;
    g_outdir = ".";
    for (int i = 3; i < argc; i++) {
        std::string a = argv[i];
        if (a == "--frames" && i + 1 < argc) frames = atoi(argv[++i]);
        else if (a == "--warmup" && i + 1 < argc) warmup = atoi(argv[++i]);
        else if (a == "--out" && i + 1 < argc) g_outdir = argv[++i];
        else if (a == "--no-fragments") g_count_fragments = false;
        else if (a == "--dump-spirv" && i + 1 < argc) g_spirv_dir = argv[++i];
        else if (a == "--dump" && i + 1 < argc) {
            std::string s = argv[++i];
            size_t p = 0;
            while (p < s.size()) {
                size_t q = s.find(',', p);
                g_dump.insert(atoi(s.substr(p, q - p).c_str()));
                if (q == std::string::npos) break;
                p = q + 1;
            }
        } else if (a == "--direct-formats" && i + 1 < argc) {
            g_direct_formats.clear();
            std::string s = argv[++i];
            size_t p = 0;
            while (p < s.size()) {
                size_t q = s.find(',', p);
                if (q == std::string::npos) q = s.size();
                if (q > p) g_direct_formats.insert(atoi(s.substr(p, q - p).c_str()));
                p = q + 1;
            }
        } else if (a == "--serialize-at" && i + 1 < argc) {
            g_serialize_at.insert(atoi(argv[++i]));
        } else if (a == "--opt-at" && i + 2 < argc) {
            const uint32_t at = atoi(argv[++i]);
            std::string kv = argv[++i];
            const size_t eq = kv.find('=');
            if (eq != std::string::npos) g_opt_at.push_back(OptAt{at, kv.substr(0, eq), kv.substr(eq + 1)});
        } else if (a == "--copy-formats" && i + 1 < argc) {
            g_copy_formats.clear();
            std::string s = argv[++i];
            size_t p = 0;
            while (p < s.size()) {
                size_t q = s.find(',', p);
                if (q == std::string::npos) q = s.size();
                if (q > p) g_copy_formats.insert(atoi(s.substr(p, q - p).c_str()));
                p = q + 1;
            }
        } else if (a == "--copy-2byte" && i + 1 < argc) {
            std::string s = argv[++i];
            size_t p = 0;
            while (p < s.size()) {
                size_t q = s.find(',', p);
                if (q == std::string::npos) q = s.size();
                if (q > p) g_copy_2byte.insert(atoi(s.substr(p, q - p).c_str()));
                p = q + 1;
            }
        } else if (a == "--direct-streak" && i + 1 < argc) {
            g_direct_streak_needed = atoi(argv[++i]);
        } else if (a == "--trim-frames" && i + 1 < argc) {
            g_trim_frames = atoi(argv[++i]);
        } else if (a == "--host-trim" && i + 1 < argc) {
            g_host_trim = atoi(argv[++i]) != 0;
        } else if (a == "--opt" && i + 1 < argc) {
            std::string kv = argv[++i];
            size_t eq = kv.find('=');
            g_vars[kv.substr(0, eq)] = kv.substr(eq + 1);
        }
    }
    g_sysdir = g_outdir + "/system";
    g_savedir = g_outdir + "/save";
    std::string mk = "mkdir -p '" + g_sysdir + "' '" + g_savedir + "'";
    if (system(mk.c_str()) != 0) return 2;
    g_corelog = fopen((g_outdir + "/core.txt").c_str(), "w");

    void* core = dlopen(core_path, RTLD_NOW | RTLD_LOCAL);
    if (!core) {
        fprintf(stderr, "dlopen: %s\n", dlerror());
        return 1;
    }
#define SYM(name) auto p_##name = (decltype(&name))dlsym(core, #name)
    SYM(retro_set_environment); SYM(retro_set_video_refresh); SYM(retro_set_audio_sample);
    SYM(retro_set_audio_sample_batch); SYM(retro_set_input_poll); SYM(retro_set_input_state);
    SYM(retro_init); SYM(retro_load_game); SYM(retro_run); SYM(retro_unload_game);
    SYM(retro_deinit); SYM(retro_get_system_av_info);
    SYM(retro_serialize_size); SYM(retro_serialize); SYM(retro_unserialize);
    g_audio = XXH3_createState();
    XXH3_128bits_reset(g_audio);
    p_retro_set_environment(env_cb);
    p_retro_set_video_refresh(video_cb);
    p_retro_set_audio_sample(audio_sample);
    p_retro_set_audio_sample_batch(audio_batch);
    p_retro_set_input_poll(input_poll);
    p_retro_set_input_state(input_state);
    p_retro_init();
    retro_game_info gi{content, nullptr, 0, nullptr};
    if (!p_retro_load_game(&gi)) {
        fprintf(stderr, "load_game failed\n");
        return 1;
    }
    // As frontends do after loading (RetroArch, RewindBox): Beetle reads its renderer options here.
    retro_system_av_info av{};
    p_retro_get_system_av_info(&av);
    if (!CreateVulkan()) {
        fprintf(stderr, "vulkan init failed\n");
        return 1;
    }
    if (g_hw.context_reset) g_hw.context_reset();
    SampleMemory();

    FILE* fw = fopen((g_outdir + "/work_frames.tsv").c_str(), "w");
    fprintf(fw, "frame");
    for (const char* n : kWorkNames) fprintf(fw, "\t%s", n);
    fprintf(fw, "\n");
    Work cumulative{};
    FILE* ft = fopen((g_outdir + "/frames.tsv").c_str(), "w");
    fprintf(ft, "frame\twidth\theight\timage_xxh128\taudio_xxh128\trgb_xxh128\tformat\n");
    std::vector<uint8_t> px;
    for (uint32_t f = 0; f < frames; f++) {
        g_frame = f;
        g_sync_index = f & 1;
        g_have_image = false;
        for (const auto& o : g_opt_at)
            if (o.frame == f) {
                g_vars[o.key] = o.value;
                g_vars_updated = true;
            }
        Work before;
        {
            std::lock_guard lk{g_mu};
            if (f == warmup) {
                AddWork(cumulative, g_work_frame);
                g_work_frame = Work{};
                g_window_begin = f;
                g_mem_window_peak = g_mem_live;
            }
            before = g_work_frame;
        }
        p_retro_run();
        {
            // Work of this frame alone (all counters are totals since the window began).
            std::lock_guard lk{g_mu};
            const uint64_t* a = reinterpret_cast<const uint64_t*>(&g_work_frame);
            const uint64_t* b = reinterpret_cast<const uint64_t*>(&before);
            fprintf(fw, "%u", f);
            for (size_t i = 0; i < sizeof(Work) / 8; i++) fprintf(fw, "\t%" PRIu64, a[i] - b[i]);
            fprintf(fw, "\n");
        }
        if (g_serialize_at.count(f)) {
            std::vector<uint8_t> state(p_retro_serialize_size());
            const bool saved = p_retro_serialize(state.data(), state.size());
            const bool loaded = saved && p_retro_unserialize(state.data(), state.size());
            fprintf(stderr, "serialize frame=%u bytes=%zu saved=%d loaded=%d\n", f, state.size(), saved, loaded);
        }
        SampleMemory();
        HandOffModel(f, g_video_hw, g_video_w, g_video_h);
        uint32_t w = 0, h = 0;
        char hash[40] = "-", rgbhash[40] = "-";
        std::vector<uint8_t> rgb;
        if (g_video_hw && ReadBack(px, w, h)) {
            const XXH128_hash_t hh = XXH3_128bits(px.data(), px.size());
            snprintf(hash, sizeof(hash), "%016" PRIx64 "%016" PRIx64, hh.high64, hh.low64);
            DecodeRgb(px, w, h, g_last_image.create_info.format, rgb);
            const XXH128_hash_t rh = XXH3_128bits(rgb.data(), rgb.size());
            snprintf(rgbhash, sizeof(rgbhash), "%016" PRIx64 "%016" PRIx64, rh.high64, rh.low64);
            if (g_dump.count(f)) {
                char name[64];
                snprintf(name, sizeof(name), "/frame_%04u.ppm", f);
                WritePpm((g_outdir + name).c_str(), rgb, w, h);
            }
        }
        const XXH128_hash_t ah = XXH3_128bits_digest(g_audio);
        fprintf(ft, "%u\t%u\t%u\t%s\t%016" PRIx64 "%016" PRIx64 "\t%s\t%d\n", f, w, h, hash, ah.high64,
                ah.low64, rgbhash, g_have_image ? int(g_last_image.create_info.format) : 0);
    }
    fclose(ft);
    fclose(fw);
    {
        std::lock_guard lk{g_mu};
        WriteWorkJson((g_outdir + "/work.json").c_str(), g_work_frame, frames - g_window_begin);
    }
    p_retro_unload_game();
    p_retro_deinit();
    if (g_corelog) fclose(g_corelog);
    _exit(0);
}
